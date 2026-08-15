import { Logger } from './Logger';
import { TDLibService } from '../network/TDLibService';
import { AccountManager } from '../data/AccountManager';
import { Notifier } from './Notifier';
import { NotificationCenter, TGEvent } from '../service/NotificationCenter';
import { DeepLinkService } from './DeepLinkService';
import { CallController } from './CallController';
import { UiStore } from '../state/UiStore';
import { rs } from '../service/ResText';

const L: Logger = Logger.module('WantDispatcher');

/**
 * Want 分发服务 (system/ 职责: 外部入口路由, R16 拆分)
 *
 * // 自 R16 拆分 (P4-1b): 原 EntryAbility.processWant / handleShareWant /
 * handleQuickReply / openCallUi 整体下沉本服务, 业务逻辑逐字保留, 零行为变更。
 * EntryAbility 保留生命周期+窗口适配: onNewWant 直调 processWant, 冷启动暂存
 * Want 在 onWindowStageCreate 恢复后经 processWant 消费。
 * 深链路由委托 DeepLinkService (P4-1a 拆分); 卡片新卡检测轮询并入
 * FormCardUpdater.startWatch (P4-1b, 见 FormCardUpdater 注释)。
 */
export class WantDispatcher {
  private static instance: WantDispatcher;

  static getInstance(): WantDispatcher {
    if (!WantDispatcher.instance) {
      WantDispatcher.instance = new WantDispatcher();
    }
    return WantDispatcher.instance;
  }

  /** 统一 Want 处理 (热启动 onNewWant / 冷启动 pendingWant 复用) */
  processWant(want: object): void {
    // 系统分享接收优先处理 (ohos.want.action.sendData, 无 chatId)
    this.handleShareWant(want);
    try {
      const w = want as Record<string, Object>;
      // tg:// Deep Linking (resolve 用户名 / join 邀请链接)
      const uri = w['uri'] as string | undefined;
      if (uri !== undefined && uri.startsWith('tg://')) {
        // 深链路由下沉 core (R16 拆分): EntryAbility 仅注入 toast 回调, 不再持有路由实现
        DeepLinkService.getInstance().handleTgDeepLink(uri);
        return;
      }
      const params = w['parameters'] as Record<string, Object> | undefined;
      // 来电通知动作 (callAction=accept/reject) 与打开通话页 (callOpen, 含实况窗 1:1 点击 R41 A11)
      if (params) {
        const callAction = params['callAction'] as string | undefined;
        // R53 同类遗留 (第4波 P2 销项): peerId 原为硬断言 as number, 与下方 chatId 同险 —
        // 跨应用 Want / 系统恢复 (onSaveState) 的 parameters 值可能为 string, 字符串 "123"
        // 经隐式比较 peerId > 0 判 true 后原样进入 CallOpen 载荷, 污染 MainWindow.callPeerId
        // 等消费方 (期望 number)。统一 Number() 转换 + Number.isFinite 校验 (与下方 chatId /
        // Notifier.ets:713 / ChatThemeStore.ets:96 惯例一致): 空 / 非数字 / NaN / ≤0 一律拒绝。
        const peerId: number = Number(params['peerId'] ?? 0);
        const peerIdValid: boolean = Number.isFinite(peerId) && peerId > 0;
        if (callAction === 'accept' && peerIdValid) {
          CallController.getInstance().accept().catch(() => {});
          this.openCallUi(peerId, (params['peerName'] as string) ?? '', (params['isVideo'] as boolean) ?? false);
          return;
        }
        if (callAction === 'reject' && peerIdValid) {
          CallController.getInstance().hangUp(rs('call_rejected', '已拒绝')).catch(() => {});
          return;
        }
        if (params['callOpen'] === true && peerIdValid) {
          this.openCallUi(peerId, (params['peerName'] as string) ?? '', (params['isVideo'] as boolean) ?? false);
          return;
        }
      }
      // R53 (第3波遗留): params['chatId'] 硬断言 (as number) 不做运行时转换 — 跨应用 Want / 系统恢复
      // (onSaveState 把 wantParam 并入 onCreate) 的 parameters 值可能为 string, 字符串直入 openChat
      // 会污染 selectedChatId 并打穿 HistoryStore。统一 Number() 转换 + 校验 (与 Notifier.ets:713 /
      // ChatThemeStore.ets:96 惯例一致): 空 / 非数字 / NaN / 0 一律拒绝, 防异常入打开链入口。
      const chatId: number = params ? Number(params['chatId'] ?? 0) : 0;
      // !params 语义冗余 (P3 19-system-misc.md:107): params 为空时 chatId 已解为 0, 由下方判空兜住;
      // 显式保留用于 ArkTS 类型收窄 (R52 B01: 消除 :80/90/98/99/107 处 'params' is possibly 'undefined')
      if (!params || !Number.isFinite(chatId) || chatId === 0) return;
      // R52 (status-F004 新增发现 1): 崩溃恢复链消费 wantParam['accountIndex'] — onSaveState
      // 写入 {chatId, accountIndex}, 恢复时系统把 wantParam 并入 onCreate 的 want.parameters
      // 带回 (官方 ability-recover-guideline.md: "The restored Want data can be obtained from
      // the onCreate lifecycle")。多账号场景必须先切回归属账号再打开会话, 否则 chatId 在
      // 错误账号上下文打开 (原"恢复注册表首个账号会话页"缺陷) — accountIndex 优先于 chatId
      // 生效 (先切号后开聊)。校验: 注册表存在该账号才切 — 已登出/未登记账号不切, 防切到
      // 无客户端账号后 Dialogs/History 数据错乱 (此时降级为当前账号直接打开 chatId)
      const accIdx = params['accountIndex'] as number;
      if (typeof accIdx === 'number' && accIdx >= 0
        && accIdx !== TDLibService.getInstance().getActiveIndex()
        && AccountManager.getInstance().getAccount(accIdx) !== undefined) {
        L.info('恢复链: 按 wantParam.accountIndex=%{public}d 切换账号', accIdx);
        AccountManager.getInstance().switchTo(accIdx);
      }
      // 实况窗群语音聊天点击 (R41 A11): 打开群通话面板 — 载荷同 MainWindow.openHeaderVoiceChat
      // {chatId, start}; 实况窗发布时必已 Joined → start=false 加入进行中通话; postSticky
      // 防冷启动时 HistoryPanel 尚未订阅 (MainWindow 正常入口用 post, 冷启动不可达)
      if (params['openGroupCall'] === true) {
        NotificationCenter.getInstance().postSticky(TGEvent.OpenGroupCall, {
          'chatId': chatId,
          'start': false,
        } as Record<string, Object>);
        return;
      }
      // 通知栏快捷回复 (用户输入文字 → 发送到对应会话)
      if (params['quickReply'] === true) {
        const replyText = (params['reply_text'] as string) ?? '';
        if (replyText.length > 0) {
          this.handleQuickReply(chatId, replyText);
        }
        return;
      }
      // 通知栏"已读"按钮 → 标记会话已读
      if (params['markRead'] === true) {
        TDLibService.getInstance().markChatAsRead(chatId).catch(() => {});
        Notifier.getInstance().cancelForChat(chatId);   // 已读后清通知
        return;
      }
      // 普通点击: 跳转会话 — 收敛到 UiStore.openChat 唯一入口 (契约 REFACTOR §4.2):
      // UiStore 为 singleton @Trace 存储, 冷启动不依赖订阅即生效, 取代 sticky fanout;
      // MainWindow/HistoryPanel 只读 UiStore.selectedChatId + generation。
      // 原 postSticky(OpenChat) 有粘性单槽覆盖 + 扇出两缺陷, 此处直调入口一并消除。
      // 同类容错 (R53): messageId 与 chatId 同源, 字符串型经 Number() 转换后 0/NaN 由
      // openChat 内部 messageId > 0 判定自然滤掉, 不再以字符串形态污染 jumpMessageId。
      const messageId: number = params ? Number(params['messageId'] ?? 0) : 0;
      UiStore.getInstance().openChat(chatId, messageId, 'want-notification');
    } catch (e) {
      // 参数解析失败忽略
    }
  }

  /** 处理系统分享 Want: 提取 uri/mimeType → 广播 ShareReceived → MainWindow 弹转发面板 */
  private handleShareWant(want: object): void {
    try {
      const w = want as Record<string, Object>;
      const action = (w['action'] as string) ?? '';
      if (action !== 'ohos.want.action.sendData') return;
      // 分享数据可能在 w['uris'] (文件) 或 w['parameters']['content'] (文本)
      const uris = w['uris'] as string[] | undefined;
      const params = w['parameters'] as Record<string, Object> | undefined;
      const textContent = params ? ((params['content'] as string) ?? '') : '';
      if (uris && uris.length > 0) {
        // 文件/图片/视频分享: 广播第一个 uri — 已知限制 (R52 登记, R53 复查确认存在, 第 5 波 P2 复核):
        // ShareReceived 载荷为单 string (NotificationCenter.ets:14 定义), 消费链 MainWindow.shareReceivedCb
        // (MainWindow.ets:733, 单槽 @Local shareContent 覆盖写) → SharePickPanel.shareContent
        // (@Param 单字符串, SharePickPanel.ets:31) → copyAndSendFile 单文件发送, 多文件批量分享被截断为 uris[0]。
        // 已评估本文件内"逐 uri 循环 postSticky"方案: 消费方为单字符串覆盖写, N 次投递只会让面板预览
        // 在 N 个文件间闪变且末次生效, 前 N-1 个文件仍丢失 — 不能达成多文件转发, 反引入面板刷新抖动;
        // 完整修复必须跨文件 (方案见 status-F055.md, 第二轮): 载荷扩展 string[] + SharePickPanel 循环批量发送。
        // 本轮不改载荷语义 (防单字符串消费方 String() 拼串破坏 uri), 全量 uri 落日志辅助排查,
        // 面板行为保持单文件不变。
        const shareUriList: string = uris.join(', ');
        L.info('收到分享 uris: 共 %{public}d 个, 全量: %{public}s', uris.length, shareUriList);
        NotificationCenter.getInstance().postSticky(TGEvent.ShareReceived, uris[0]);
      } else if (textContent.length > 0) {
        // 纯文本分享: 广播文本
        L.info('收到分享文本: %{public}d 字', textContent.length);
        NotificationCenter.getInstance().postSticky(TGEvent.ShareReceived, textContent);
      }
    } catch (e) {
      // 分享解析失败忽略
    }
  }

  /** 处理通知栏快捷回复: 打开会话并发送消息 */
  private async handleQuickReply(chatId: number, text: string): Promise<void> {
    try {
      await TDLibService.getInstance().sendMessage(chatId, text);
      L.info('快捷回复已发送: chatId=%{public}d', chatId);
      // 已回复的通知清除 (与 markRead 分支一致, 防通知栏残留)
      Notifier.getInstance().cancelForChat(chatId);
    } catch (e) {
      L.warn('快捷回复失败: %{public}s', JSON.stringify(e));
    }
  }

  /** 来电/接听 → 打开通话覆盖层 (MainWindow 订阅 CallOpen 弹 CallScreen) */
  private openCallUi(peerId: number, peerName: string, isVideo: boolean): void {
    const callCtx: Record<string, Object> = {
      'peerId': peerId,
      'peerName': peerName,
      'isVideo': isVideo,
    };
    NotificationCenter.getInstance().postSticky(TGEvent.CallOpen, callCtx);
  }
}

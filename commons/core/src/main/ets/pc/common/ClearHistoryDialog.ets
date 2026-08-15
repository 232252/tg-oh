// 清空历史确认弹窗 (R49 F54: A40-P2-1「同时为对方删除」勾选收敛)
// 背景: 三入口 (PC 顶栏 ChatActions / 触屏菜单 DialogActions / 信息面板 InfoPanelActions)
// 原 promptAction.showDialog 系统弹窗无勾选能力, clearChatHistory 恒 revoke=false (仅清我的消息);
// PC (tdesktop boxes/delete_messages_box.cpp DeleteMessagesBox) 清空历史有「同时为对方删除」勾选。
// 本文件收敛为共享自定义弹窗 (openCustomDialog + 模块级状态 + 全局 @Builder,
// 范式对齐 ReportFlow.reportTextDialogContent / HistoryActions.reportConfirmDialogContent,
// 参数类单对象收敛: @Builder 按引用传递要求恰好一个参数)。
// 勾选可见性/默认值按 tdesktop 行为 (delete_messages_box.cpp revokeText/canRevokeFullHistory):
//   私聊 (非自己/非机器人): 勾选恒可见, 默认不勾
//     (tdesktop 用户分支: 非 self/非 bot/非不可访问 + 服务器 revokePrivate* 配置;
//      TGOH 简化: 非自己私聊恒可见, bot 隐藏, 权限细节服务端兜底)
//   群 (普通群+超群): 勾选仅群主可见 (tdesktop amCreator; TGOH 经 refreshMyMemberStatus
//     回写 chat.isCreator), 默认不勾
//   频道 (广播): 无勾选, 恒 revoke=true (tdesktop _revokeJustClearForChannel: 频道清空历史
//     即对所有人删除, 无勾选语义)
//   自己 (收藏夹, chatId===myId): 无勾选, revoke=false (tdesktop isSelf 分支)
import { Dialogs } from '../../data/Dialogs';
import { TGDialog } from '../../model/Models';
import { AppConfig } from '../../service/AppConfig';
import { rs } from '../../service/ResText';
import { promptAction, UIContext } from '@kit.ArkUI';

/** 当前清空历史弹窗 id (一次仅一个; openCustomDialog 异步返回后写入, 供 closeCustomDialog 关闭) */
let clearHistoryDialogId: number = 0;
/** 弹窗内「同时为对方删除」勾选态 (Toggle onChange 实时写入; 开窗前按会话复位) */
let clearHistoryRevokeChecked: boolean = false;

/** 清空历史弹窗参数 (单对象收敛; 文案均经调用方提前解析成串传入, @Builder 内纯展示不做资源查询) */
class ClearHistoryDialogParams {
  title: string = '';
  message: string = '';
  /** 「同时为对方删除」勾选文案 */
  revokeLabel: string = '';
  /** 是否展示勾选 (私聊/群主可见; 频道/自己恒隐藏 — 见文件头语义注释) */
  showRevoke: boolean = false;
  onOk: (revoke: boolean) => void = () => {};
  onCancel: () => void = () => {};
}

/** 清空历史「同时为对方删除」勾选可见性 (tdesktop revokeText/canRevokeFullHistory 语义):
 *  私聊非自己/非机器人 → 可见; 群 → 仅群主 (chat.isCreator, refreshMyMemberStatus 回写);
 *  频道 → 不可见 (恒 revoke=true)。
 *  兜底说明 (R52 P3): 群主可见性依赖 isCreator 回写时效 — refreshMyMemberStatus 未刷新/
 *  失败时回写滞后, 群主可能看不到勾选; 默认不勾 (clearHistoryRevokeDefault=false),
 *  漏勾方向安全 (仅清己方消息, 不会误删对方消息), 故不做开窗前强制刷新。 */
export function clearHistoryRevokeVisible(d: TGDialog): boolean {
  if (d.isChannel) return false;
  if (d.isGroup) {
    const chat = d.__tdChat;
    return chat !== undefined && chat !== null && chat.isCreator;
  }
  // 私聊: 机器人/自己 (收藏夹) 不可对对方删除; 自己判定 24-1 纪律统一 dialogId===myId
  const u = d.__tdUser;
  if (u !== undefined && u !== null && (u.isBot || u.isSelf)) return false;
  const myId: number = AppConfig.getInstance().currentUserId;
  return !(myId > 0 && d.id === myId);
}

/** 清空历史 revoke 默认值 (频道恒 true=对所有人删除, 与 tdesktop _revokeJustClearForChannel
 *  净效果一致; 其余默认 false, 同 tdesktop 勾选默认不勾) */
export function clearHistoryRevokeDefault(d: TGDialog): boolean {
  return d.isChannel;
}

/** 关闭清空历史弹窗 (openCustomDialog 异步返回前 id=0 静默跳过; 关闭后置 0 防重复关闭报错。
 *  点遮罩关闭 (autoCancel) 后弹窗已销毁但 id 残留 — 下次打开被新 id 覆盖, 无副作用) */
function closeClearHistoryDialog(ui: UIContext): void {
  if (clearHistoryDialogId > 0) {
    try {
      ui.getPromptAction().closeCustomDialog(clearHistoryDialogId); // 12+: 同步关闭自定义弹窗 (兼容基线 API 22)
    } catch (e) {
      // 弹窗已销毁/关闭: 静默
    }
    clearHistoryDialogId = 0;
  }
}

/**
 * 清空历史确认弹窗内容 (标题 + 确认文案 + 勾选 + 取消/清空)。
 * 颜色经 pc_* 模块色板 (双主题自适应, 同 TGDialogMenu.muteCustomDialogContent 约定)。
 */
@Builder
function clearHistoryDialogContent(p: ClearHistoryDialogParams) {
  Column() {
    Text(p.title)
      .fontSize(16)
      .fontWeight(FontWeight.Bold)
      .fontColor($r('app.color.pc_text'))
      .margin({ bottom: 8 })

    Text(p.message)
      .fontSize(13)
      .fontColor($r('app.color.pc_text_hint'))
      .width('100%')

    if (p.showRevoke) {
      Row() {
        Toggle({ type: ToggleType.Checkbox, isOn: clearHistoryRevokeChecked })
          .selectedColor($r('app.color.pc_accent'))
          .onChange((v: boolean) => { clearHistoryRevokeChecked = v; })
        Text(p.revokeLabel)
          .fontSize(14)
          .fontColor($r('app.color.pc_text'))
          .margin({ left: 8 })
      }
      .width('100%')
      .margin({ top: 12 })
    }

    Row() {
      Text(rs('cancel', '取消'))
        .fontSize(14)
        .fontColor($r('app.color.pc_text_secondary'))
        .padding({ left: 20, right: 20, top: 10, bottom: 10 })
        .onClick(() => { p.onCancel(); })
      Text(rs('clear', '清空'))
        .fontSize(14)
        .fontColor($r('app.color.pc_red'))
        .padding({ left: 20, right: 20, top: 10, bottom: 10 })
        .onClick(() => { p.onOk(clearHistoryRevokeChecked); })
    }
    .width('100%')
    .justifyContent(FlexAlign.End)
    .margin({ top: 12 })
  }
  .width('80%')
  .constraintSize({ maxWidth: 360 })
  .padding(16)
  .borderRadius(12)
  .backgroundColor($r('app.color.pc_bg'))
}

/**
 * 打开清空历史确认弹窗 (三入口共用; chatId 由调用方弹窗前快照 — 弹窗期间切会话不误清新会话,
 *  与原 showDialog 捕获语义一致)。确认后回调 onOk(revoke), 调用方负责 clearChatHistory(chatId, revoke)。
 */
export function showClearHistoryDialog(ui: UIContext, chatId: number, title: string, message: string,
  onOk: (revoke: boolean) => void): void {
  const d = Dialogs.getInstance().getById(chatId);
  if (!d) return;
  closeClearHistoryDialog(ui); // 防残留 (上次 autoCancel 关闭后 id 残留; 已销毁时静默)
  clearHistoryRevokeChecked = clearHistoryRevokeDefault(d);
  const p = new ClearHistoryDialogParams();
  p.title = title;
  p.message = message;
  p.showRevoke = clearHistoryRevokeVisible(d);
  // 群/频道「同时为所有成员删除」(tdesktop lng_delete_for_everyone_check), 私聊「同时为对方删除」
  p.revokeLabel = d.isGroup
    ? rs('clear_history_revoke_group', '同时为所有成员删除')
    : rs('clear_history_revoke_user', '同时为对方删除');
  p.onOk = (revoke: boolean): void => {
    closeClearHistoryDialog(ui);
    onOk(revoke);
  };
  p.onCancel = (): void => { closeClearHistoryDialog(ui); };
  ui.getPromptAction().openCustomDialog({ // 12+: 自定义弹窗 (官方示例 builder 箭头内调全局 @Builder 模式)
    builder: (): void => { clearHistoryDialogContent(p) },
    autoCancel: true,
    width: 360,
    cornerRadius: 12,
  }).then((id: number) => {
    // resolve 弹窗 id (官方语义: 自定义弹窗显示完成后异步返回, 供 closeCustomDialog 关闭)
    clearHistoryDialogId = id;
  }).catch(() => {
    // 打开失败 (极少): 静默
  });
}

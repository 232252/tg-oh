/**
 * 消息菜单动作执行 (从 HistoryPanel.ets 抽出)
 *
 * 职责: handleMenuAction 及翻译/分享/保存/复制/举报流程。
 * 纯逻辑类, 组件上下文 (toast/浮层开关/UI 上下文) 经 HistoryActionsHost 回调注入,
 * 不直接读写组件状态 (举报补充说明上下文为流程私有状态)。
 */
import { TGMessage, TGMessageEntity, ChatType, rs, IntentRouter, WantHost } from '@tgoh/core';
import { ThemeManager } from '@tgoh/uicomponents'; // R65-G3: 弹窗色走主题令牌 (深色适配)
import { History } from '@tgoh/core';
import { Dialogs, showSavedToast, UiStore } from '@tgoh/core';
import { TDLibService } from '@tgoh/core';
import { AppConfig } from '@tgoh/core';
import { MediaStore, FileSaver } from '@tgoh/core'; // R6-2: 菜单级媒体导出 (相册/另存为, 未下载先 p16)
import { UpdateHub } from '@tgoh/core';
import { handleReportResult, ReportFlowHooks } from '@tgoh/core';
import { formatDialogTime, rsPlural } from '@tgoh/utils';
import { textToHtml } from '../../message/row/HistoryHtml';
import { MenuActionType } from '../../message/row/MessageMenuItems';
import { contextOpenGame, contextCopyGameLink, rsText } from '../../message/row/MessageRowMenus';
import { pasteboard } from '@kit.BasicServicesKit';
import { promptAction } from '@kit.ArkUI';
import { common } from '@kit.AbilityKit';

/** 全量菜单动作字面量 (MenuActionType 基础动作 + 本文件扩展动作 'clearSelection'/'readTime'/'export':
 *  未收录语义在联合中补齐, handleMenuAction 分支判断不再 string 断言, 调用点类型安全) */
export type FullMenuActionType = MenuActionType | 'clearSelection' | 'readTime' | 'export';

/** "清除选择"菜单动作 (MenuActionType 未收录"退出多选"语义, 由 FullMenuActionType 联合补齐;
 *  常量保留 string 标注以兼容 MessageMenu 侧既有断言, 判断字面量与本常量保持一致) */
export const MENU_ACTION_CLEAR_SELECTION: string = 'clearSelection';

/** "已读时间"菜单动作 (MenuActionType 未收录, 由 FullMenuActionType 联合补齐; 判断字面量与本常量保持一致) */
export const MENU_ACTION_READ_TIME: string = 'readTime';

/** 12-3 (R34): 选区引用文本截断上限 (字符数; tdesktop 引用块显示折叠约 4 行, 防超长
 *  quote 拖垮发送/显示)。截断取原文前缀不附加省略号 — 省略号破坏与原文的连续子串
 *  关系, findQuotePosition 匹配失败会降级普通回复 (quote 块丢失, 更糟) */
export const QUOTE_SEL_MAX_LEN: number = 200;

/** 12-3 (R34): 选区片段超长截断 (返回原文前缀子串, 匹配恒成功; 显示层引用块自带折叠) */
export function truncateQuoteText(text: string): string {
  return text.length > QUOTE_SEL_MAX_LEN ? text.substring(0, QUOTE_SEL_MAX_LEN) : text;
}

// ==================== 33c: 语音转写试用状态 + Premium 限制弹窗 ====================
// 试用数据源核对: 本版 TDLib 的 premiumFeatureVoiceRecognition (td_api.h:25106) 无 trial
// 字段 (survey feature-33 §7.6 预判修正), 试用状态仅由服务端推送 updateSpeechRecognitionTrial
// (td_api.h:38657: max_media_duration 试用单条上限秒 / weekly_count 每周配额 / left_count
// 剩余次数 / next_reset_date 重置时间戳) 下发 — 非 premium 用户转写时服务端下发该 update,
// 模块级订阅后实时同步, 供限制弹窗说明与气泡按钮剩余提示消费。未知态 = -1 (未收到 update)。
let speechTrialLeft: number = -1;
let speechTrialWeekly: number = 0;
let speechTrialMaxDuration: number = 0;
let speechTrialResetDate: number = 0;
let speechTrialReady: boolean = false;
const speechTrialCbs: Array<(left: number) => void> = [];

function emitSpeechTrial(): void {
  for (const cb of speechTrialCbs) {
    try { cb(speechTrialLeft); } catch (e) { /* 忽略单个监听者异常 */ }
  }
}

/** 懒注册 updateSpeechRecognitionTrial 监听 (服务级单例订阅, 仅注册一次; 文档 §3.2 经 UpdateHub 按类型订阅) */
function ensureSpeechTrialListener(): void {
  if (speechTrialReady) return;
  speechTrialReady = true;
  UpdateHub.get().register('updateSpeechRecognitionTrial', (u: Record<string, Object>) => {
    if (u['@type'] === 'updateSpeechRecognitionTrial') {
      speechTrialLeft = Number(u['left_count'] ?? -1);
      speechTrialWeekly = Number(u['weekly_count'] ?? 0);
      speechTrialMaxDuration = Number(u['max_media_duration'] ?? 0);
      speechTrialResetDate = Number(u['next_reset_date'] ?? 0);
      emitSpeechTrial();
    }
  });
}

/** 语音转写试用状态快照 (left/每周配额/单条上限秒/重置时间戳; 未收到 update 返回 null) */
export function getSpeechTrialState(): Record<string, number> | null {
  ensureSpeechTrialListener();
  return speechTrialLeft >= 0 ? {
    'left': speechTrialLeft,
    'weekly': speechTrialWeekly,
    'max_duration': speechTrialMaxDuration,
    'reset_date': speechTrialResetDate,
  } : null;
}

/** 订阅试用余量变化 (组件 @State 同步用; 已有状态立即回推一次; 返回注销函数) */
export function onSpeechTrialChange(cb: (left: number) => void): () => void {
  ensureSpeechTrialListener();
  speechTrialCbs.push(cb);
  if (speechTrialLeft >= 0) cb(speechTrialLeft);
  return () => {
    const i = speechTrialCbs.indexOf(cb);
    if (i >= 0) speechTrialCbs.splice(i, 1);
  };
}

/**
 * Premium 限制弹窗 (33c): 特性名 + 限制说明 + 「升级 Premium」按钮。
 * 升级 = openLink 站内 t.me Premium 落地页 — 33-1 支付红线: getPaymentForm 链路未实现前
 * 严禁直发 sendPaymentForm (误用已保存凭证真实扣款), 仅做站内跳转, 订阅状态变化由服务端
 * updateUser (is_premium) 驱动刷新; 33b PremiumPanel/订阅页落地后升级动作可改站内跳转 (联动待办)。
 */
export function showPremiumRestrictDialog(ui: () => UIContext, featureName: string, reason: string): void {
  // showDialog (官方语义): 按钮回调取 res.index (0 起); 点遮罩/返回键关闭走 reject → catch 静默
  ui().getPromptAction().showDialog({
    title: featureName,
    message: reason + '\n\n' + rsText(ui(), 'premium_unlock_hint', '升级 Telegram Premium 即可解锁'),
    buttons: [
      { text: rsText(ui(), 'cancel', '取消'), color: $r('app.color.pc_text_secondary') },
      { text: rsText(ui(), 'upgrade_premium', '升级 Premium'), color: $r('app.color.pc_accent') },
    ],
  }).then(async (res: promptAction.ShowDialogSuccessResponse) => {
    if (res.index === 1) {
      // t.me 链接经 IntentRouter 内部跳转 (不送浏览器); 失败时 toast 提示
      const ctx = ui().getHostContext() as common.UIAbilityContext;
      const r = await IntentRouter.getInstance().route('https://t.me/premium', { context: ctx, from: 'bubble' });
      if (!r.handled) {
        ui().getPromptAction().showToast({ message: rsText(ui(), 'open_premium_failed', '打开 Premium 页面失败') });
      }
    }
  }).catch(() => {
    // 对话框取消/关闭 (点遮罩或返回键): 静默
  });
}

// ==================== 39-6: 举报确认框「同时屏蔽」勾选 (屏蔽+举报组合, 对标安卓
// createBlockDialogAlert; 确认后先按会话类型分派屏蔽/封禁, 再进入 reportChat 向导) ====================
/** 当前举报确认弹窗 id (一次仅一个; openCustomDialog 异步返回后写入, 供 closeCustomDialog 关闭) */
let reportConfirmDialogId: number = 0;
/** 弹窗内「同时屏蔽」勾选态 (Toggle onChange 实时写入; 开窗前复位 false, 关闭后由下次开窗复位) */
let reportConfirmAlsoBlock: boolean = false;

/** 举报确认弹窗参数 (单对象收敛: @Builder 按引用传递要求恰好一个参数, 对齐 ReportFlow 弹窗模式;
 *  文案均经调用方提前解析成串传入, @Builder 内纯展示不做资源查询) */
class ReportConfirmParams {
  title: string = '';
  message: string = '';
  /** 「同时屏蔽」勾选文案 */
  blockLabel: string = '';
  cancelLabel: string = '';
  reportLabel: string = '';
  /** 是否展示「同时屏蔽」勾选 (频道/广播无可屏蔽发送者 → 隐藏) */
  canBlock: boolean = true;
  onConfirm: (alsoBlock: boolean) => void = () => {};
  onCancel: () => void = () => {};
}

/** 关闭举报确认弹窗 (openCustomDialog 异步返回前 id=0 静默跳过; 关闭后置 0 防重复关闭报错。
 *  点遮罩关闭 (autoCancel) 后弹窗已销毁但 id 残留 — 下次打开被新 id 覆盖, 无副作用) */
function closeReportConfirmDialog(ui: UIContext): void {
  if (reportConfirmDialogId > 0) {
    try {
      ui.getPromptAction().closeCustomDialog(reportConfirmDialogId); // 12+: 同步关闭自定义弹窗 (兼容基线 API 22)
    } catch (e) {
      // 弹窗已销毁/关闭: 静默
    }
    reportConfirmDialogId = 0;
  }
}

/**
 * 举报确认弹窗内容 (标题 + 确认文案 + 「同时屏蔽」勾选 + 取消/举报)。
 * 颜色说明: R65-G3 改走 ThemeManager 令牌 (深色模式随主题切换; 原固定浅色夜间白底刺眼),
 * 按钮 red/accent 经模块色板 pc_red/pc_accent, history 模块 color.json 已含。
 */
@Builder
function reportConfirmDialogContent(p: ReportConfirmParams) {
  Column() {
    Text(p.title)
      .fontSize(16)
      .fontWeight(FontWeight.Bold)
      .fontColor(ThemeManager.instance.colors.textPrimary)
      .margin({ bottom: 12 })

    Text(p.message)
      .fontSize(14)
      .fontColor(ThemeManager.instance.colors.textSecondary)
      .width('100%')
      .margin({ bottom: 12 })

    if (p.canBlock) {
      Row() {
        Toggle({ type: ToggleType.Checkbox, isOn: reportConfirmAlsoBlock })
          .selectedColor($r('app.color.pc_accent'))
          .onChange((v: boolean) => { reportConfirmAlsoBlock = v; })
        Text(p.blockLabel)
          .fontSize(14)
          .fontColor(ThemeManager.instance.colors.textPrimary)
          .margin({ left: 8 })
      }
      .width('100%')
      .margin({ bottom: 12 })
    }

    Row({ space: 12 }) {
      Button(p.cancelLabel)
        .fontSize(14)
        .height(36)
        .layoutWeight(1)
        .backgroundColor(ThemeManager.instance.colors.surfaceHover)
        .fontColor(ThemeManager.instance.colors.textPrimary)
        .onClick(() => { p.onCancel(); })
      Button(p.reportLabel)
        .fontSize(14)
        .height(36)
        .layoutWeight(1)
        .backgroundColor($r('app.color.pc_red'))
        .fontColor(Color.White)
        .onClick(() => { p.onConfirm(reportConfirmAlsoBlock); })
    }
    .width('100%')
  }
  .width(300)
  // 分屏/折叠外屏 (<320vp) 兜底不溢出
  .constraintSize({ maxWidth: '90%' })
  .padding(20)
  .borderRadius(12)
  .backgroundColor(ThemeManager.instance.colors.surfaceElevated)
  .shadow({ radius: 16, color: 0x40000000, offsetX: 0, offsetY: 4 })
}

/** HistoryPanel → HistoryActions 上下文注入 (组件能力边界) */
export interface HistoryActionsHost {
  /** 轻提示 */
  toast: (message: string) => void;
  /** 打开整页浮层 ('forward' | 'reportText') 并上报浮层状态 */
  openOverlay: (page: string) => void;
  /** 关闭整页浮层并上报浮层状态 */
  closeOverlay: () => void;
  /** 关闭消息上下文菜单并上报浮层状态 */
  closeMenu: () => void;
  /** 打开已读者列表浮层 (消息"谁已读") */
  openReaders: (chatId: number, messageId: number) => void;
  /** 进入多选模式并选中该消息 */
  enterSelect: (msgId: number) => void;
  /** 多选模式是否激活 (可选: HistoryPanel 注入后, 多选态下菜单操作切换为批量语义; 未注入回退单条) */
  inSelectMode?: () => boolean;
  /** 批量删除所选消息 (可选: 复用 HistoryPanel.batchDelete 链路, 完成后自动退出多选) */
  batchDeleteSelected?: () => Promise<void>;
  /** 复制所选消息文本 (可选: 多选态"复制所选"使用; 宿主按 selectedIds 收集文本并跳过服务消息
   *  (serviceAction 非空), 返回合并文本, 本类负责写剪贴板; 未注入时该动作提示不可用) */
  copySelectedText?: () => Promise<string>;
  /** 批量下载所选消息媒体 (可选: 多选态"下载所选"使用; 宿主按 selectedIds 收集媒体消息,
   *  MediaStore 下载链批量保存, 非媒体跳过; 未注入时该动作提示不可用) */
  downloadSelected?: () => Promise<void>;
  /** 退出多选模式 (可选: 多选态"清除选择"菜单项使用) */
  exitSelectMode?: () => void;
  /** 当前多选选中的消息 id 列表 (可选: 多选态"举报所选"使用; 未注入时该动作提示不可用) */
  selectedIds?: () => number[];
  /** 举报补充说明提交后清空输入框 */
  clearReportTextInput: () => void;
  /** 当前 UI 上下文 (showDialog/showActionMenu 用) */
  ui: () => UIContext;
  /** 24c: 转发到收藏夹成功后弹出标签选择器 (SavedTagsPicker; 宿主按 savedChatId/messageIds
   *  挂载浮层; 未注入时仅 toast 反馈, 不弹标签选择) */
  showSavedTagsPicker?: (savedChatId: number, messageIds: number[]) => void;
  /** 39-2: MessagesRequired → 进入多选并预选原举报消息 (preselectId>0), 供用户补选后
   *  经 TGSelectBar「举报」提交整个选中集; 未注入时回退 toast 提示 */
  startReportSelect?: (chatId: number, preselectId: number) => void;
  /** 39-2: 当前选中消息 id 列表 (多选举报提交用; 未注入回退空数组) */
  getSelectedIds?: () => number[];
  /** 39-2: 结束多选举报 (提交后退出多选并清除挂起举报状态) */
  clearReportPending?: () => void;
  /** 12-3 选区引用: 返回消息当前活跃文本选区 (原文连续子串); 无选区/未知返回 null。
   *  宿主经消息文本 onTextSelectionChange 维护; 菜单「引用」优先消费选区片段 */
  quoteSelectionOf?: (msgId: number) => string | null;
}

/** 消息菜单动作执行器 (组件上下文经 host 回调注入) */
export class HistoryActions {
  private host: HistoryActionsHost;
  /** 举报补充说明弹窗上下文 (reportChatResultTextRequired → 带文字二次提交) */
  private reportTextChatId: number = 0;
  private reportTextMessageIds: number[] = [];
  private reportTextOptionId: string = '';
  /** 补充说明是否可选填 (reportChatResultTextRequired.is_optional, td_api.h:28072; true 时空文本也可提交) */
  private reportTextIsOptional: boolean = false;

  constructor(host: HistoryActionsHost) {
    this.host = host;
  }

  /** i18n: 复数文案取词 (rsPlural 三级回退; host 空守卫防 getHostContext()! 非空断言, 与 rs 同款模式) */
  private rsPluralText(key: string, n: number, fallback: string): string {
    const host = this.host.ui().getHostContext();
    if (host) {
      return rsPlural(host.resourceManager, key, n, fallback);
    }
    return fallback;
  }


  /** 14-3 删除弹窗「记住我的选择」二次确认 (PC delete_messages_box.cpp _revokeRemember:
   *  选择与记忆不同时询问; 「记住」→ 写入 AppConfig, 下次删除弹窗默认走记忆) */
  private async askRememberDeleteChoice(revoke: boolean): Promise<void> {
    try {
      const res: promptAction.ShowDialogSuccessResponse =
        await this.host.ui().getPromptAction().showDialog({
          title: rs('delete_remember_ask', '记住我的选择？'),
          message: rs('delete_remember_hint', '下次删除消息时将默认选择「%1$s」',
            revoke ? rs('revoke_btn', '撤回') : rs('delete_local_btn', '仅本端')),
          buttons: [
            { text: rs('delete_remember_no', '仅此一次'), color: $r('app.color.pc_text_secondary') },
            { text: rs('delete_remember_yes', '记住'), color: $r('app.color.pc_text') },
          ],
        });
      if (res.index === 1) {
        await AppConfig.getInstance().setDeleteRevokeRememberedOnlyForYou(!revoke);
      }
    } catch (e) {
      // 对话框取消/关闭, 静默
    }
  }


  /** 处理菜单动作 */
  async handleMenuAction(type: FullMenuActionType, emoji: string, msg: TGMessage): Promise<void> {
    this.host.closeMenu();
    if (type === 'reply') {
      // 菜单回复与滑回复共用入口 (setReplyTo: 异步取发送者名 → startReply, 回复条显示)
      this.setReplyTo(msg);
    } else if (type === 'quote') {
      // 引用回复: 原消息文本作 quote 块 (tdesktop Quote; 媒体消息兜底 caption→文件名)
      // 12-3: 消息文本有活跃选区 (宿主 quoteSelectionOf) 时优先用选区片段作 quote —
      // 选区为原文连续子串, findQuotePosition 定位恒成功, 与 PC 双击选词→引用的行为对齐;
      // 无选区回退整条 (历史行为)
      // R34: 选区片段超长截断 (QUOTE_SEL_MAX_LEN, 原文前缀 — 省略号破坏子串匹配)
      const selText: string | null = (this.host.quoteSelectionOf !== undefined) ? this.host.quoteSelectionOf(msg.id) : null;
      History.getInstance().getUserName(msg.fromId, (name: string) => {
        const qtext: string = msg.text.length > 0 ? msg.text :
          (msg.mediaCaption.length > 0 ? msg.mediaCaption : msg.mediaFileName);
        const selQuote: string = selText !== null ? truncateQuoteText(selText) : '';
        if (selQuote.length > 0 && selQuote.length < qtext.length) {
          History.getInstance().startReply(msg.id, qtext, name, true, selQuote);
        } else {
          History.getInstance().startReply(msg.id, qtext, name, true);
        }
      });
    } else if (type === 'copy') {
      // 受限消息复制拦截 (has_protected_content, F02a 映射): 受保护会话消息文本不可复制 —
      // 点击提示『消息受保护不可复制』且剪贴板文本回退为该提示文案 (B12; 菜单项已在
      // buildMessageMenuItems 隐藏, 此处兜底右键菜单/多选等未隐藏路径, 防受保护文本外泄;
      // chat 缺失 (未入缓存) 时保守放行, 与菜单判定 chat 缺省语义一致)
      const chat = Dialogs.getInstance().getById(msg.dialogId)?.__tdChat;
      if (chat !== undefined && chat.hasProtectedContent) {
        const noCopy: string = rs('protected_no_copy', '消息受保护不可复制');
        this.host.toast(noCopy);
        await this.copyText(noCopy);
        return;
      }
      // 多选态: 复制所选消息 (文本收集经 host.copySelectedText 注入: 按 selectedIds 合并并跳过服务消息,
      // 本类负责写剪贴板; 未注入时提示, 不回退单条复制以免误导所选范围)
      const inSelect: boolean = this.host.inSelectMode !== undefined && this.host.inSelectMode();
      const copySel = this.host.copySelectedText;
      if (inSelect && copySel !== undefined) {
        try {
          const text = await copySel();
          if (text.length > 0) {
            await this.copyText(text);
            this.host.toast(rs('copied_selected', '已复制所选消息'));
          } else {
            this.host.toast(rs('selected_no_text', '所选消息无可复制文本'));
          }
        } catch (e) {
          this.host.toast(rs('copy_failed', '复制失败'));
        }
        return;
      }
      if (inSelect) {
        // 多选态但宿主未注入收集回调 (接线缺口): 显式提示而非误复制单条
        this.host.toast(rs('copy_selected_unavailable', '复制所选暂不可用'));
        return;
      }
      // 复制时传递实体 (保留富文本格式)
      await this.copyText(msg.text.length > 0 ? msg.text : msg.mediaCaption, msg.entities);
    } else if (type === 'edit') {
      // 异步取发送者名 (媒体消息无正文时用 caption 兜底)
      History.getInstance().getUserName(msg.fromId, (name: string) => {
        // 03-3: 消息行直接携带 caption+entities (startEdit 第四参), 编辑预填不再反查消息列表,
        // 列表未加载时编辑框不空白、格式可还原
        History.getInstance().startEdit(msg.id, msg.text.length > 0 ? msg.text : msg.mediaCaption, name,
          msg.isMedia ? (msg.mediaEntities ?? []) : msg.entities);
      });
    } else if (type === 'readers') {
      // 谁已读 (复用 ✓✓ 点击的已读者面板)
      this.host.openReaders(msg.dialogId, msg.id);
    } else if (type === MENU_ACTION_READ_TIME) {
      // 已读时间 (私聊双勾消息菜单项): 复用 getMessageReadDate 直取并 toast
      // (tl:11447, 与 MessageReadersPanel 私聊分支同款调用; 面板已接线; network/ 未封装, send 直调)
      await this.showReadTime(msg);
    } else if (type === 'pin') {
      // 置顶/取消置顶失败提示 (静默失败易被误以为成功)
      // 14-2 置顶选项弹窗 (PC PinMessagesBox 语义): 群/频道置顶弹三选 —
      // 「仅本端」(only_for_self=true, 不通知) / 「置顶并通知成员」(disable_notification=false);
      // 取消置顶与私聊/收藏夹等双端置顶语义直接执行 (私聊置顶双方可见, 无通知/仅本端选项)
      try {
        if (msg.isPinned) {
          await History.getInstance().togglePin(msg.id);
          return;
        }
        const chat = Dialogs.getInstance().getById(msg.dialogId)?.__tdChat;
        const isGroupChat: boolean = chat !== undefined
          && (chat.type === ChatType.BasicGroup || chat.type === ChatType.Supergroup);
        if (!isGroupChat) {
          await History.getInstance().togglePin(msg.id);
          return;
        }
        await this.host.ui().getPromptAction().showDialog({
          title: rs('pin_msg_title', '置顶消息'),
          message: rs('pin_msg_confirm', '「置顶并通知」将对所有成员可见并发送通知；「仅本端」只有你能看到'),
          buttons: [
            { text: rs('cancel', '取消'), color: $r('app.color.pc_text_secondary') },
            { text: rs('pin_only_self', '仅本端'), color: $r('app.color.pc_text') },
            { text: rs('pin_notify_members', '置顶并通知成员'), color: $r('app.color.pc_accent') },
          ],
        }).then(async (res: promptAction.ShowDialogSuccessResponse) => {
          if (res.index === 1) {
            await History.getInstance().togglePin(msg.id, { onlyForSelf: true, disableNotification: true });
          } else if (res.index === 2) {
            await History.getInstance().togglePin(msg.id, { onlyForSelf: false, disableNotification: false });
          }
        }).catch(() => {
          // 对话框取消/关闭, 静默
        });
      } catch (e) {
        this.host.toast(rs('pin_failed', '置顶失败'));
      }
    } else if (type === 'delete') {
      // 多选态: 右键/菜单删除 = 批量删除所选 (复用 HistoryPanel.batchDelete 链路, 弹窗标题
      // 带条数且完成后自动退出多选; 避免单删后 selectedIds 残留已删 id 导致选择态计数错乱)
      const inSelect: boolean = this.host.inSelectMode !== undefined && this.host.inSelectMode();
      const batchDel = this.host.batchDeleteSelected;
      if (inSelect && batchDel !== undefined) {
        try {
          await batchDel();
        } catch (e) {
          this.host.toast(rs('delete_failed', '删除失败'));
        }
        return;
      }
      // 删除/撤回二选一 (tdesktop: 删除弹窗带"撤回对所有人"选项; 撤回由 TDLib 判定权限,
      // 非本人消息/超时消息撤回会失败, 失败时提示用户改用仅本端)
      // 14-3 删除弹窗三细节: ① 纯频道 (PC _revokeJustClearForChannel, delete_messages_box.cpp:116)
      //  删除弹窗无「仅本端/撤回」区分 — 频道消息删除即对所有人 (revoke=true), 两按钮;
      //  ② 群/超群管理员删除他人消息 = 「删除并清除已读」(安卓语义: revoke 对他人消息
      //  服务端同步清除已读回执), 弹窗文案区分;
      //  ③ 「记住我的选择」— 本次选择与记忆 (AppConfig.deleteRevokeRememberedOnlyForYou)
      //  不同时二次询问, 勾选后持久化, 下次弹窗默认走记忆 (PC _revokeRemember)
      const chatDel = Dialogs.getInstance().getById(msg.dialogId)?.__tdChat;
      const isChannel: boolean = chatDel !== undefined && chatDel.isBroadcast;
      const isGroupManageDel: boolean = chatDel !== undefined && !msg.isOutgoing
        && (chatDel.type === ChatType.BasicGroup || chatDel.type === ChatType.Supergroup)
        && chatDel.canDeleteMessages;
      const doDelete = async (revoke: boolean): Promise<void> => {
        try {
          await History.getInstance().deleteMessages([msg.id], revoke);
          // 记住我的选择: 仅当选择与记忆不同才询问 (相同则无需打扰)
          const remembered: boolean = AppConfig.getInstance().getDeleteRevokeRememberedOnlyForYou();
          if (remembered !== revoke) {
            await this.askRememberDeleteChoice(revoke);
          }
        } catch (e) {
          this.host.toast(revoke ? rs('revoke_failed', '撤回失败, 消息可能已超时或无权限')
            : rs('delete_failed', '删除失败'));
        }
      };
      if (isChannel) {
        this.host.ui().getPromptAction().showDialog({
          title: rs('delete_msg_title', '删除消息'),
          message: rs('delete_channel_msg_confirm', '删除后将从所有设备移除该消息，且无法恢复'),
          buttons: [
            { text: rs('cancel', '取消'), color: $r('app.color.pc_text_secondary') },
            { text: rs('delete_channel_btn', '删除'), color: $r('app.color.pc_red') },
          ],
        }).then(async (res: promptAction.ShowDialogSuccessResponse) => {
          if (res.index === 1) {
            await doDelete(true);
          }
        }).catch(() => {
          // 对话框取消/关闭 (点遮罩或返回键), 静默
        });
      } else {
        this.host.ui().getPromptAction().showDialog({
          title: rs('delete_msg_title', '删除消息'),
          message: isGroupManageDel ? rs('delete_clear_read_hint', '「删除并清除已读」将从所有成员移除该消息，并清除消息已读状态')
            : rs('delete_msg_confirm', '「撤回」将对所有会话成员可见并删除;「仅本端」只影响本地显示'),
          buttons: [
            { text: rs('cancel', '取消'), color: $r('app.color.pc_text_secondary') },
            { text: rs('delete_local_btn', '仅本端'), color: $r('app.color.pc_text') },
            { text: rs('revoke_btn', '撤回'), color: $r('app.color.pc_red') },
          ],
        }).then(async (res: promptAction.ShowDialogSuccessResponse) => {
          if (res.index === 1) {
            await doDelete(false);
          } else if (res.index === 2) {
            await doDelete(true);
          }
        }).catch(() => {
          // 对话框取消/关闭 (点遮罩或返回键), 静默
        });
      }
    } else if (type === 'react') {
      // 反应切换 (toggleReaction 失败上抛, 此处兜底提示; 当前菜单未挂 'react' 项,
      // 该分支为预留类型守卫, 防未来接线后静默失败)
      try {
        await History.getInstance().toggleReaction(msg.id, emoji);
      } catch (e) {
        this.host.toast(rs('react_failed', '反应失败，请重试'));
      }
    } else if (type === 'translate') {
      await this.toggleTranslate(msg);
    } else if (type === 'resend') {
      await History.getInstance().resendMessage(msg);
    } else if (type === 'copylink') {
      await this.copyMessageLink(msg);
    } else if (type === 'report') {
      // 39-2: 多选态举报 = 批量举报所选消息 (reportChat 带 message_ids 数组; 适配
      // reportChatResultMessagesRequired 场景)。未注入 selectedIds 回调时回退单条举报。
      const inSelect: boolean = this.host.inSelectMode !== undefined && this.host.inSelectMode();
      const getSel = this.host.selectedIds;
      if (inSelect && getSel !== undefined) {
        const ids: number[] = getSel();
        if (ids.length === 0) {
          this.host.toast(rs('select_messages_first', '请先选择消息'));
          return;
        }
        await this.reportMessages(ids);
        return;
      }
      if (inSelect) {
        this.host.toast(rs('report_selected_unavailable', '举报所选暂不可用'));
        return;
      }
      await this.reportMessage(msg.id);
    } else if (type === 'export') {
      // 多选「下载所选」(F19, tdesktop AddDownloadFilesAction / 安卓 save_to): 宿主按
      // selectedIds 批量下载媒体消息 (MediaStore 下载链 + FileSaver 保存到公共 Downloads,
      // 进度经下载任务列表反馈; 非媒体跳过计数 toast)。未注入 selectedIds 宿主时提示不可用
      const inExport: boolean = this.host.inSelectMode !== undefined && this.host.inSelectMode();
      const dlSel = this.host.downloadSelected;
      if (inExport && dlSel !== undefined) {
        try {
          await dlSel();
        } catch (e) {
          this.host.toast(rs('download_failed', '下载失败'));
        }
        return;
      }
      this.host.toast(rs('download_selected_unavailable', '下载所选暂不可用'));
    } else if (type === 'speech') {
      // 语音转文字 (recognizeSpeech, 结果经 updateMessageContent 回填)
      await this.transcribeVoice(msg);
    } else if (type === 'forward') {
      // 转发: 弹出目标选择面板
      this.host.openOverlay('forward');
    } else if (type === 'sharegame') {
      // 38-3 分享游戏: 弹出目标选择面板 (ShareGamePanel, 权限过滤 + inputMessageGame 发送;
      // 面板数据源 = host.menuMsg 的 bot id/gameShortName/title)
      this.host.openOverlay('sharegame');
    } else if (type === 'opengame') {
      // 38-4b 打开游戏: B8 确认链 → TGEvent.WebAppOpen (应用内 WebAppPanel;
      // 与 PC 右键菜单同源实现, MessageRowMenus.contextOpenGame)
      await contextOpenGame(msg);
    } else if (type === 'copygamelink') {
      // 38-4b 复制游戏链接: 深链写入系统剪贴板 (与 PC 右键菜单同源实现,
      // MessageRowMenus.contextCopyGameLink; 受保护内容会话菜单项已隐藏, 此处兜底)
      await contextCopyGameLink(msg);
    } else if (type === 'select') {
      // 进入多选模式, 选中当前消息
      this.host.enterSelect(msg.id);
    } else if (type === MENU_ACTION_CLEAR_SELECTION) {
      // 清除选择: 退出多选模式 (回调经 host 注入; 未注入静默 — 多选菜单仅在注入环境可达)
      if (this.host.exitSelectMode !== undefined) {
        this.host.exitSelectMode();
      }
    } else if (type === 'share') {
      // 系统分享 (ohos.want.action.sendData → 系统分享面板)
      await this.shareToSystem(msg);
    } else if (type === 'save') {
      // 保存消息 (转发到 Saved Messages)
      await this.saveToSavedMessages(msg);
    } else if (type === 'savegallery') {
      // R6-2: 保存到系统相册 (Photo/Video; 未下载先显式档下载) — 系统弹窗确认后入库
      await this.saveMediaToGallery(msg);
    } else if (type === 'saveas') {
      // R6-2: 另存为… (任意媒体文件; 未下载先显式档下载) — 系统保存框自选位置
      await this.saveMediaAs(msg);
    } else if (type === 'tag') {
      // F35 (24-A24-01): 已收藏消息标签操作 — 弹 SavedTagsPicker 复用 (选择已有/新建
      // 标签; 打标 = addMessageReaction 应用到该消息, 命名 = setSavedMessagesTagLabel,
      // 与转发入收藏后打标同链路, messageIds=[msg.id])。仅收藏夹会话菜单可达
      // (菜单项门控 canTagSavedMessage: dialogId === myId), savedChatId 直接取 msg.dialogId
      const picker = this.host.showSavedTagsPicker;
      if (picker !== undefined) {
        picker(msg.dialogId, [msg.id]);
      }
    } else if (type === 'startsecret') {
      // 开始密聊 (R39 FIX-02, 密聊创建入口; 仅私聊菜单可达 — 私聊 chat.id == user_id,
      // 与 blockSenderForReport 私聊分支取 user_id 语义一致, 故 userId 直接取 dialogId)
      await this.startSecretChat(msg.dialogId);
    }
  }

  /** R6-2: 媒体消息的本地完整路径 — 未下载时先显式档下载 (p16, 下载面板可见进度;
   *  任务登记真实文件名/大小, 与 TGVideoBubble.startBubbleDownload 同款)。
   *  返回空串 = 无文件引用/下载失败 (调用方 toast)。 */
  private async ensureMediaPath(msg: TGMessage): Promise<string> {
    const ref = msg.mediaFileRef;
    const fid: number = ref !== undefined && ref !== null ? ref.tdFileId : 0;
    if (fid <= 0) {
      return '';
    }
    MediaStore.getInstance().recordTask(fid, msg.mediaFileName, msg.mediaSize);
    try {
      return await MediaStore.getInstance().download(fid, 16);
    } catch (e) {
      return '';
    }
  }

  /** R6-2: 保存到系统相册 (Photo/Video) — showAssetsCreationDialog 零权限 (系统弹窗确认);
   *  saved/cancel 由 FileSaver 自弹 toast, fail 仅 toast 不降级 (菜单语义非播放链)。 */
  private async saveMediaToGallery(msg: TGMessage): Promise<void> {
    const path: string = await this.ensureMediaPath(msg);
    if (path.length === 0) {
      this.host.toast(rs('download_failed', '下载失败'));
      return;
    }
    const res = await FileSaver.saveToGallery(path);
    if (res === 'fail') {
      this.host.toast(rs('save_failed_short', '保存失败'));
    }
  }

  /** R6-2: 另存为… — DocumentViewPicker 系统保存框 (用户自选位置, newFileNames 生效);
   *  成功/失败 toast 由 FileSaver 自弹, 用户取消静默。 */
  private async saveMediaAs(msg: TGMessage): Promise<void> {
    const path: string = await this.ensureMediaPath(msg);
    if (path.length === 0) {
      this.host.toast(rs('download_failed', '下载失败'));
      return;
    }
    await FileSaver.saveAsWithPicker(path, msg.mediaFileName);
  }

  /** 滑回复入口 (契约 §2.5 / UI §3.3): 进入回复态, 供 MessageRow 滑回复手势调用。
   *  与菜单 'reply' 动作同链路 — 异步取发送者名后 startReply (composeState mode=1),
   *  Composer 回复条经 composeListeners 自动同步 (Composer.ets draftMgr 只读快照);
   *  发送由 sendTextEx/sendMediaPath 等读 composeState 自动携带 reply_to (R40 FIX-02),
   *  无需新做回复条 UI。门控 (服务消息/频道只读/禁言/多选态) 由手势绑定侧执行,
   *  本方法不重复拦截, 与菜单项显隐语义一致 */
  setReplyTo(msg: TGMessage): void {
    History.getInstance().getUserName(msg.fromId, (name: string) => {
      History.getInstance().startReply(msg.id, msg.text.length > 0 ? msg.text : msg.mediaFileName, name);
    });
  }

  /** 语音/视频消息转文字 (recognizeSpeech + 33c 错误分类, 结果经 updateMessageContent 回填)。
   *  09-3: 视频消息 (videonote) 复用同链路 — TDLib recognizeSpeech 对 VoiceNote/VideoNote
   *  通用 (can_recognize_message_speech, MessagesManager.cpp), 文案按消息类型二选一:
   *  - 403/PREMIUM: 从 toast 升级为 Premium 限制弹窗 (特性名+限制说明+升级按钮,
   *    showPremiumRestrictDialog; 语音带试用余量说明 (试用经 updateSpeechRecognitionTrial
   *    订阅 — td_api.h:38657); 视频不带试用文案 (试用提示语音气泡已承载, 服务端试用为账号级)
   *  - MSG_VOICE_TOO_LONG: 带试用单条时长上限提示 (试用场景消息超长; 视频走视频文案)
   *  - FLOOD_WAIT: 文案带等待秒数 (错误文案内解析, 解析失败回退通用文案)
   *  - 其他: 通用失败文案 (R1-O171 保留: 避免弱网失败被统一误导为「可能需 Premium」) */
  private async transcribeVoice(msg: TGMessage): Promise<void> {
    // 视频消息判定 (mapper fillVideoNote 置 stickerFormat='videonote')
    const isVideoNote: boolean = msg.stickerFormat === 'videonote';
    // R35 A8: 识别中防重复触发 — 气泡转写按钮在 pending 时已隐藏 (TGVoiceBubble/TGVideoBubble),
    // 但行级菜单项 (长按/右键, MessageMenuItems/MessageRowMenus) 在 pending 时仍显示
    // "识别中…"且可点击; 此处统一拦截, 避免识别进行中重复 recognizeSpeech (与按钮语义一致)
    if (msg.speechState === 'pending') return;
    try {
      await TDLibService.getInstance().recognizeSpeech(msg.dialogId, msg.id);
      this.host.toast(rs(isVideoNote ? 'speech_recognizing_video_toast' : 'speech_recognizing_toast',
        isVideoNote ? '正在识别视频消息…' : '正在识别语音…'));
    } catch (e) {
      let code: number = 0;
      let emsg: string = '';
      if (e !== null && typeof e === 'object') {
        const err = e as Record<string, Object>;
        code = Number(err['code'] ?? 0);
        emsg = String(err['message'] ?? '');
      }
      if (code === 403 || emsg.indexOf('PREMIUM') >= 0) {
        if (isVideoNote) {
          // 视频消息: 专用特性名/说明文案 (试用提示语音气泡已承载, 不在此重复)
          showPremiumRestrictDialog(this.host.ui,
            rs('video_speech_transcribe_name', '视频消息转文字'),
            rs('video_speech_premium_required', '视频消息转文字需 Telegram Premium 订阅'));
        } else {
          const trialNote: string = this.speechTrialNote();
          showPremiumRestrictDialog(this.host.ui, rs('speech_transcribe_name', '语音转文字'),
            trialNote.length > 0 ? trialNote : rs('speech_premium_required', '语音转文字需 Telegram Premium 订阅'));
        }
      } else if (emsg.indexOf('MSG_VOICE_TOO_LONG') >= 0) {
        this.host.toast(isVideoNote ? rs('video_speech_too_long', '视频消息过长，无法转写') : this.speechTooLongNote());
      } else if (emsg.indexOf('FLOOD_WAIT') >= 0) {
        this.host.toast(rs('too_frequent', '操作过于频繁，') + this.floodWaitNote(emsg));
      } else {
        this.host.toast(rs('speech_failed', '识别失败，请稍后重试'));
      }
    }
  }

  /** 试用余量说明文案 (限制弹窗用; 试用状态未知返回空串, 调用方回退通用文案) */
  private speechTrialNote(): string {
    if (speechTrialLeft < 0) return '';
    if (speechTrialLeft > 0) {
      const durNote: string = speechTrialMaxDuration > 0 ?
        rs('trial_duration_suffix', '（单条最长 %1$d 秒）', speechTrialMaxDuration) : '';
      return rs('trial_left_full', '你本周还有 %1$d 次免费语音转写试用%2$s，升级 Premium 可无限转写',
        speechTrialLeft, durNote);
    }
    return rs('trial_exhausted', '你本周的免费语音转写试用次数已用完，升级 Premium 可无限转写');
  }

  /** 语音过长文案 (试用场景带单条时长上限提示) */
  private speechTooLongNote(): string {
    if (speechTrialMaxDuration > 0) {
      return rs('speech_too_long_with_limit', '语音过长，无法转写（试用版单条最长 %1$d 秒）', speechTrialMaxDuration);
    }
    return rs('speech_too_long', '语音过长，无法转写');
  }

  /** FLOOD_WAIT 等待秒数解析 (错误文案形如 "Too Many Requests: retry after 7" 或
   *  "FLOOD_WAIT_7"; 解析失败回退通用文案) */
  private floodWaitNote(emsg: string): string {
    const m = emsg.match(/FLOOD_WAIT_?(\d+)/) ?? emsg.match(/retry after (\d+)/);
    if (m !== null) {
      const secs = Number(m[1]);
      if (secs > 0) return rs('retry_in_secs', '请 %1$d 秒后重试', secs);
    }
    return rs('retry_later', '请稍后再试');
  }

  /** 已读时间 (getMessageReadDate tl:11447 → MessageReadDate 多态 tl:2842-2854):
   *  与 MessageReadersPanel 私聊分支同款调用与文案; 直取结果 toast, 不弹面板。
   *  messageReadDateMyPrivacyRestricted (tl:2854) → 前往设置开启引导 (展示层提示, 不做实际设置切换)
   *  R53 Y02b: 收敛至 TDLibService.getMessageReadDate 封装 */
  private async showReadTime(msg: TGMessage): Promise<void> {
    try {
      const res = await TDLibService.getInstance().getMessageReadDate(msg.dialogId, msg.id);
      const st = String(res['@type'] ?? '');
      if (st === 'messageReadDateRead') {
        this.host.toast(rs('read_at', '已读于 %1$s', formatDialogTime(Number(res['read_date'] ?? 0))));
      } else if (st === 'messageReadDateUnread') {
        this.host.toast(rs('read_time_unread', '对方尚未阅读'));
      } else if (st === 'messageReadDateTooOld') {
        this.host.toast(rs('read_time_too_old', '该消息过久，无法获取已读时间'));
      } else if (st === 'messageReadDateUserPrivacyRestricted') {
        this.host.toast(rs('read_time_privacy', '对方隐私设置不允许查看已读时间'));
      } else {
        // messageReadDateMyPrivacyRestricted (tl:2854): 我方隐私设置隐藏已读时间 → [Show] 引导
        this.host.toast(rs('read_time_my_privacy', '前往设置开启显示已读时间'));
      }
    } catch (e) {
      this.host.toast(rs('read_time_failed', '获取已读时间失败'));
    }
  }

  /** 翻译/显示原文切换 (translateText, 结果写入 translationText 由气泡渲染) */
  private async toggleTranslate(msg: TGMessage): Promise<void> {
    try {
      if (msg.translationText.length > 0) {
        msg.translationText = '';
        History.getInstance().refreshOne(msg.id);
        return;
      }
      // 翻译目标语言可选 (B12): 弹语言选择 (选项与 LanguageSelectPanel 可用集一致:
      // 简体中文/English; 取消选择则不翻译), 不再固定跟随应用语言
      const target: string = await this.pickTranslateLanguage();
      if (target.length === 0) return;
      // 媒体消息无正文时用 caption 兜底 (对齐菜单 edit/quote 文案来源)
      const src: string = msg.text.length > 0 ? msg.text : msg.mediaCaption;
      if (src.length === 0) {
        this.host.toast(rs('translate_no_text', '该消息无可翻译文本'));
        return;
      }
      const translated = await TDLibService.getInstance().translateText(src, '', target);
      if (translated.length > 0) {
        msg.translationText = translated;
        History.getInstance().refreshOne(msg.id);
      } else {
        this.host.toast(rs('translate_failed_no_support', '翻译失败或该消息不支持翻译'));
      }
    } catch (e) {
      this.host.toast(rs('translate_failed_service', '翻译失败 (可能需要可用的翻译服务)'));
    }
  }

  /** 翻译目标语言选择 (showActionMenu; 选项与 LanguageSelectPanel 可用集一致:
   *  简体中文 → zh / English → en, to_language_code 用 TDLib 语言码; 用户取消返回空串) */
  private pickTranslateLanguage(): Promise<string> {
    return new Promise<string>((resolve: (v: string) => void) => {
      // showActionMenu (官方语义): 操作选单弹层, 点击按钮经 sel.index (0 起) 回调,
      // 取消/关闭走 reject → resolve('') 视为放弃翻译
      this.host.ui().getPromptAction().showActionMenu({
        title: rs('translate_lang_title', '选择翻译语言'),
        buttons: [
          { text: rs('lang_zh_hans', '简体中文'), color: $r('app.color.pc_text') },
          { text: 'English', color: $r('app.color.pc_text') },
        ],
      }).then((sel: promptAction.ActionMenuSuccessResponse) => {
        if (sel.index === 0) resolve('zh');
        else if (sel.index === 1) resolve('en');
        else resolve('');
      }).catch(() => {
        // 对话框取消/关闭 (点遮罩或返回键), 视为放弃翻译
        resolve('');
      });
    });
  }

  /** 保存消息到Saved Messages (获取/创建Saved Messages chat → 转发)。
   *  R13 24c/24-5: 转发成功 (send_copy=true) 后取新消息 id → host.showSavedTagsPicker 弹
   *  标签选择器 (PC SelfForwardsTagger 语义); 宿主未注入时保持原 toast 反馈 */
  private async saveToSavedMessages(msg: TGMessage): Promise<void> {
    try {
      // R2-C01: createSavedMessagesChat 现为两步封装 (getOption("my_id") → createPrivateChat,
      // 见 TDLibService.ets), 返回 Chat 对象语义不变; my_id 缺失/未登录抛错走下方 catch 兜底
      const chat = await TDLibService.getInstance().createSavedMessagesChat();
      const savedChatId = Number(chat?.['id'] ?? 0);
      if (savedChatId !== 0) {
        const res = await TDLibService.getInstance().forwardMessages(msg.dialogId, [msg.id], savedChatId, true);
        // 24-5: 可点击完成提示 (AppStorage 驱动 MainWindow 自绘浮层, 点击跳收藏夹)
        showSavedToast();
        // forwardMessages 返回 messages 对象 (td_api.h:46876): send_copy=true 时 messages
        // 为收藏夹内新消息数组, 取首个新消息 id 作标签应用目标; 载荷缺失/空列表仅 toast 反馈
        const newMsgs = (res?.['messages'] ?? []) as Record<string, Object>[];
        const newMsgId = newMsgs.length > 0 ? Number(newMsgs[0]['id'] ?? 0) : 0;
        const picker = this.host.showSavedTagsPicker;
        if (picker !== undefined && newMsgId > 0) {
          picker(savedChatId, [newMsgId]);
        }
      }
    } catch (e) {
      this.host.toast(rs('save_failed_short', '保存失败'));
    }
  }

  /** 系统分享消息文本/链接 (ohos.want.action.sendData 触发系统分享面板) */
  private async shareToSystem(msg: TGMessage): Promise<void> {
    let text = msg.text.length > 0 ? msg.text : msg.mediaFileName;
    if (text.length === 0) text = msg.mediaCaption;
    if (text.length === 0) return;
    try {
      const ctx = this.host.ui().getHostContext() as common.UIAbilityContext;
      // 先尝试获取公开链接 (公开会话才有, 失败则纯文本分享)
      let shareContent = text;
      try {
        const link = await TDLibService.getInstance().getMessageLink(msg.dialogId, msg.id);
        if (link.length > 0) {
          shareContent = text + '\n' + link;
        }
      } catch (e) {
        // 非公开会话无链接, 纯文本分享
      }
      // WantHost.shareText 单入口 (文档 §3.19: 所有 startAbility 从 WantHost 发出)
      const ok = await WantHost.getInstance().shareText(shareContent);
      if (!ok) {
        this.host.toast(rs('share_failed', '分享失败'));
      }
    } catch (e) {
      this.host.toast(rs('share_failed', '分享失败'));
    }
  }

  /** 开始密聊 (R39 FIX-02): 防重复 — 先扫 Dialogs 缓存找该用户既有密聊
   *  (chatType===Secret 且 __tdUser.id 匹配; mapper Chat.ets:83-88 密聊分支已挂 user.id,
   *  :246 统一挂载 __tdUser, 零 RPC), 命中则提示并直调 UiStore.openChat 打开既有会话;
   *  未命中调 createNewSecretChat (td_api.tl:13139) 成功后同样走 UiStore.openChat
   *  打开新会话 (打开链唯一入口, 契约 §4.2; generation++ 保证重复打开同一会话也生效) */
  private async startSecretChat(userId: number): Promise<void> {
    if (userId <= 0) return;
    const list = Dialogs.getInstance().getList();
    for (const d of list) {
      if (d.chatType === ChatType.Secret && d.__tdUser !== undefined && d.__tdUser.id === userId) {
        this.host.toast(rs('secret_chat_exists', '该用户已有密聊会话，已为你打开'));
        UiStore.getInstance().openChat(d.id, undefined, 'startSecretChat:existing');
        return;
      }
    }
    try {
      const chatId = await TDLibService.getInstance().createNewSecretChat(userId);
      // 密聊 chat.id 为负 (ZERO_SECRET_CHAT_ID=-2e12 + secretId, DialogId.h:26), 只拒绝 0
      // (原 > 0 把新建密聊恒负 id 过滤掉 → 创建成功却永远打不开, 误报失败; 与
      // InfoPanel.startSecretChat 同款修复对齐, 契约 §4.2 打开链只拒绝 0)
      if (chatId !== 0) {
        this.host.toast(rs('secret_chat_created', '密聊会话已创建'));
        UiStore.getInstance().openChat(chatId, undefined, 'startSecretChat:created');
      } else {
        this.host.toast(rs('secret_chat_create_failed', '创建密聊失败'));
      }
    } catch (e) {
      this.host.toast(rs('secret_chat_create_failed', '创建密聊失败'));
    }
  }

  /** 复制文本到剪贴板 (同时写入纯文本+HTML, 保留富文本格式) */
  private async copyText(text: string, entities: TGMessageEntity[] = []): Promise<void> {
    if (text.length === 0) return;
    try {
      const html = textToHtml(text, entities);
      // pasteboard 多记录 (官方语义): createData 建主记录, createRecord/addRecord
      // 追加附加 MIME 记录 (纯文本+HTML 双格式), setData 一次写入系统剪贴板
      const data = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, text);
      // 同时添加 HTML 记录 (支持粘贴到富文本编辑器保留格式)
      const htmlRecord = pasteboard.createRecord(pasteboard.MIMETYPE_TEXT_HTML, html);
      data.addRecord(htmlRecord);
      await pasteboard.getSystemPasteboard().setData(data);
    } catch (e) {
      // 复制失败: 降级为纯文本
      try {
        const data = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, text);
        await pasteboard.getSystemPasteboard().setData(data);
      } catch (e2) {
        // 静默
      }
    }
  }

  /** 复制消息链接 (getMessageLink, 仅公开会话; 失败提示) */
  private async copyMessageLink(msg: TGMessage): Promise<void> {
    try {
      const link = await TDLibService.getInstance().getMessageLink(msg.dialogId, msg.id);
      if (link.length > 0) {
        await this.copyText(link);
        this.host.toast(rs('message_link_copied', '消息链接已复制'));
      } else {
        this.host.toast(rs('no_link', '该消息不支持生成链接'));
      }
    } catch (e) {
      this.host.toast(rs('link_public_only', '仅公开会话支持复制链接'));
    }
  }

  /** 举报消息 (reportChat 多步流程, tl:15489/9108-9117; 多选态下改报整个选中集) */
  private async reportMessage(messageId: number): Promise<void> {
    const chatId = History.getInstance().getDialogId();
    if (chatId === 0) return;
    // 39-2: 多选态举报 = 提交整个选中集 (与 复制/删除 多选分支语义一致, 防单条误报;
    // 未注入 selectedIds 时回退单条)
    if (this.host.inSelectMode !== undefined && this.host.inSelectMode()
      && this.host.selectedIds !== undefined) {
      await this.reportMessages(this.host.selectedIds());
      return;
    }
    // 39-6: 确认框带「同时屏蔽」勾选 (openCustomDialog 承载, 勾选后先屏蔽发送者再举报)
    this.openReportConfirmDialog(
      rs('report_message_title', '举报消息'),
      rs('report_message_confirm', '确定举报这条消息？'),
      this.canBlockForReport(chatId),
      (alsoBlock: boolean) => {
        closeReportConfirmDialog(this.host.ui());
        this.runReportFlow(chatId, [messageId], alsoBlock);
      });
  }

  /** 多选批量举报 (39-2: reportChat 带 message_ids 数组, 适配 MessagesRequired 场景;
   *  确认框带条数; 提交成功后退出多选, 结果继续走四态分派) */
  private async reportMessages(messageIds: number[]): Promise<void> {
    const chatId = History.getInstance().getDialogId();
    if (chatId === 0) return;
    if (messageIds.length === 0) {
      this.host.toast(rs('select_messages_first', '请先选择消息'));
      return;
    }
    // 39-6: 批量确认框同样带「同时屏蔽」勾选 (封禁首个选中消息的用户发送者)
    this.openReportConfirmDialog(
      rs('report_selected_title', '举报所选消息'),
      this.rsPluralText('report_messages_confirm', messageIds.length,
        '确定举报选中的 ' + messageIds.length + ' 条消息？'),
      this.canBlockForReport(chatId),
      (alsoBlock: boolean) => {
        closeReportConfirmDialog(this.host.ui());
        this.runReportFlow(chatId, messageIds, alsoBlock);
      });
  }

  /** 39-6: 打开举报确认弹窗 (文案经 this.rs 提前解析成串传入, @Builder 纯展示;
   *  范式同 core ReportFlow.openReportTextDialog) */
  private openReportConfirmDialog(title: string, message: string, canBlock: boolean,
    onConfirm: (alsoBlock: boolean) => void): void {
    reportConfirmAlsoBlock = false;
    const p = new ReportConfirmParams();
    p.title = title;
    p.message = message;
    p.blockLabel = rs('report_block_also', '同时屏蔽');
    p.cancelLabel = rs('cancel', '取消');
    p.reportLabel = rs('report', '举报');
    p.canBlock = canBlock;
    p.onConfirm = onConfirm;
    p.onCancel = (): void => { closeReportConfirmDialog(this.host.ui()); };
    this.host.ui().getPromptAction().openCustomDialog({ // 12+: 自定义弹窗 (官方示例 builder 箭头内调全局 @Builder 模式)
      builder: (): void => { reportConfirmDialogContent(p) },
      autoCancel: true,
      width: 340,
      cornerRadius: 14,
    }).then((id: number) => {
      reportConfirmDialogId = id;
    }).catch(() => {
      // 打开失败 (极少): 静默
    });
  }

  /** 39-6: 举报执行 — 先按勾选屏蔽/封禁发送者, 再进入 reportChat 向导; 两段独立容错
   *  (屏蔽失败不阻断举报, 举报失败单独提示) */
  private async runReportFlow(chatId: number, messageIds: number[], alsoBlock: boolean): Promise<void> {
    if (alsoBlock) {
      try {
        await this.blockSenderForReport(chatId, messageIds);
      } catch (e) {
        this.host.toast(rs('report_block_failed', '屏蔽失败'));
      }
    }
    try {
      const r = await TDLibService.getInstance().reportChat(chatId, '', messageIds, '');
      await this.handleReportResult(r, chatId, messageIds);
      // 39-2: 多选批量举报成功后退出多选 (与批量删除同范式; reportMessages 仅多选态可达,
      // 按 inSelectMode 判定与旧实现无条件退出的语义一致)
      if (this.host.inSelectMode !== undefined && this.host.inSelectMode()
        && this.host.exitSelectMode !== undefined) {
        this.host.exitSelectMode();
      }
    } catch (e) {
      this.host.toast(rs('report_failed', '举报失败'));
    }
  }

  /** 39-6: 会话是否可「同时屏蔽」 (频道/广播无可屏蔽发送者 → 隐藏勾选; 会话缓存未就绪时保守显示) */
  private canBlockForReport(chatId: number): boolean {
    const dlg = Dialogs.getInstance().getById(chatId);
    const chat = dlg?.__tdChat;
    if (chat === undefined) return true;
    return chat.type !== ChatType.Supergroup || !chat.isChannel;
  }

  /** 39-6: 「同时屏蔽」执行 — 按会话类型分派 (菜单仅他人消息可达此路径):
   *  基础群/超级群 → setChatMemberStatus chatMemberStatusBanned (banChatMember, td_api.h:2499,
   *  banned_until_date=0 永久封禁发送者); 私聊/机器人 → setMessageSenderBlockList blockListMain
   *  (TDLib 对非群会话无 setChatMemberStatus 语义, 屏蔽用户=拉黑, 私聊 chat.id==user_id);
   *  密聊 → 同拉黑, 但 user_id 经 getChat RPC 取 chat.type.user_id (密聊 chat.id != user_id);
   *  频道/广播 (fromId 恒为负频道 id, 无用户发送者) → 静默跳过 */
  private async blockSenderForReport(chatId: number, messageIds: number[]): Promise<void> {
    const msgs = History.getInstance().getMessages();
    let senderId = 0;
    for (const m of msgs) {
      if (m.fromId > 0 && messageIds.indexOf(m.id) >= 0) {
        senderId = m.fromId;
        break;
      }
    }
    if (senderId <= 0) return; // 无用户发送者: 跳过
    const dlg = Dialogs.getInstance().getById(chatId);
    const chat = dlg?.__tdChat;
    const t: ChatType = chat ? chat.type : ChatType.Private;
    if (t === ChatType.BasicGroup || t === ChatType.Supergroup) {
      await TDLibService.getInstance().banChatMember(chatId, senderId, 0);
      return;
    }
    let userId: number = chatId;
    if (t === ChatType.Secret) {
      const raw = await TDLibService.getInstance().getChat(chatId);
      const ty = raw['type'] as Record<string, Object> | undefined;
      userId = (ty?.['user_id'] as number) ?? 0;
    }
    if (userId > 0) {
      await TDLibService.getInstance().setMessageSenderBlocked(userId, true, true);
    }
  }

  /** 处理举报结果 (39-7 收敛: 四态分派唯一实现下沉 commons/core ReportFlow.handleReportResult,
   *  Text/Messages 分支经 hooks 回到本文件流程; 本方法保留原签名供消息级调用点) */
  private async handleReportResult(r: Record<string, Object>, chatId: number, messageIds: number[]): Promise<void> {
    const hooks: ReportFlowHooks = {
      // TextRequired: 弹历史面板补充说明浮层 (TGReportTextModal), 提交经 submitReportText
      onTextRequired: (optionId: string, isOptional: boolean) => {
        this.reportTextChatId = chatId;
        this.reportTextMessageIds = messageIds;
        this.reportTextOptionId = optionId;
        this.reportTextIsOptional = isOptional;
        this.host.openOverlay('reportText');
      },
      // MessagesRequired: 进入多选 (预选原举报消息) → TGSelectBar「举报」提交选中集
      onMessagesRequired: () => {
        if (this.host.startReportSelect !== undefined) {
          this.host.startReportSelect(chatId, messageIds.length > 0 ? messageIds[0] : 0);
        } else {
          this.host.toast(rs('report_multi_required', '该会话需要选择多条消息一起举报'));
        }
      },
    };
    await handleReportResult(TDLibService.getInstance(), chatId, messageIds, this.host.ui(), r, hooks);
  }

  /** 提交举报补充说明 (text 由面板输入框实时传入, 提交后经 host 清空;
   *  is_optional=true 时允许空文本提交, td_api.h:28072) */
  async submitReportText(text: string): Promise<void> {
    const t = text.trim();
    if (t.length === 0 && !this.reportTextIsOptional) {
      this.host.toast(rs('report_text_required', '请输入补充说明'));
      return;
    }
    this.host.closeOverlay();
    try {
      const r = await TDLibService.getInstance().reportChat(
        this.reportTextChatId, this.reportTextOptionId, this.reportTextMessageIds, t);
      await this.handleReportResult(r, this.reportTextChatId, this.reportTextMessageIds);
    } catch (e) {
      this.host.toast(rs('report_failed', '举报失败'));
    }
    this.host.clearReportTextInput();
  }
}

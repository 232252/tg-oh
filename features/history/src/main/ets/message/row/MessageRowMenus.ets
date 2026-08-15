// R64-2a: 自 pc/history/MessageRowMenus.ets 迁入 (纯移动)
/**
 * MessageRow 右键/长按菜单与动作门控 (拆分自 pc/history/MessageRow.ets)。
 * 职责: PC 右键上下文菜单 / 服务消息菜单 (文件级 @Builder + MessageRowMenuParams 单对象传参),
 * 菜单显示条件判定 (menuCan* 系列纯函数, 与 MessageMenuItems.buildMessageMenuItems 同步),
 * 以及 ✓✓ 已读点击门控 (showReadersGate, 与 MessageReadersPanel 内同款门控 F20 对齐)。
 * onMenuAction 语义与 MessageMenu / HistoryPanel.handleMenuAction 同链路。
 * 14-1b: 右键菜单编辑项消费 canEditMedia (与 MessageMenuItems.isReplaceableMedia 同源),
 * 数据源 = 调用方注入 (MessageRowMenuParams.canEditMedia, 联动待办) > 文件级缓存 (菜单
 * onAppear 预热查询写回, 下次打开命中)。
 * R13 03-6: 右键菜单编辑项同时消费 can_be_edited 预判 (MessageRowMenuParams.canBeEdited,
 * 同一次 getMessageProperties 查询取回, 缓存同款) — 服务端判定不可编辑时隐藏编辑项
 * R22 45-2: 多选态 (selectMode=true) 右键/长按批量菜单 — MessageRowContextMenu/
 * MessageRowServiceMenu 整体切换为 MessageRowSelectMenu (转发所选/下载所选/复制所选/举报所选/
 * 删除所选/清空选择), 动作类型与 MessageMenu 多选变体一致, HistoryActions 按
 * inSelectMode 路由到批量实现; 相册行右键入口由 HistoryPanel 挂载同款菜单
 * FIX-16c2: 投票消息右键菜单补「查看统计」(PollVotersPanel 统计 tab) 与「撤回投票」
 * (与气泡内收回投票同源); 翻译项已由通用项覆盖 (mapper 将投票预览写入 msg.text)
 */
import { TGMessage, MessageStatus, MessageType, ChatType, TGChat, createBlankMessage } from '@tgoh/core';
import { ChatFacade } from '@tgoh/core';
import { Dialogs } from '@tgoh/core';
import { AppConfig } from '@tgoh/core';
import { TDLibService } from '@tgoh/core';
import { NotificationCenter, TGEvent } from '@tgoh/core';
import { showConfirmDialog } from '@tgoh/uicomponents';
import { pasteboard } from '@kit.BasicServicesKit';
import { AppContext, rs } from '@tgoh/core';
import { window } from '@kit.ArkUI';
import { isPrivateChat } from './MessageRowResolver';
import { isReplaceableMedia, canEditMediaCaption, canTagSavedMessage, canSaveToGallery, hasExportableMedia } from './MessageMenuItems';
import { openPollVotersDialog } from './MediaBubblePollSection';
import { TGPollController } from '../../pc/history/TGPollController';

/** i18n: 按资源名取文案 (统一走 core ResText.rs: AppContext 注入上下文, 资源缺失回退中文字面量;
 *  uiContext 参数保留仅为兼容既有调用方 (HistoryPanel/KeyboardButtonHandler 注入)) */
export function rsText(uiContext: UIContext, key: string, fallback: string,
  ...args: Array<string | number>): string {
  return rs(key, fallback, ...args);
}

/** 语音转文字菜单文案 (识别中/已有文本/失败时显示对应状态; @Builder 内不允许赋值语句, 故抽函数) */
export function speechLabel(rs: (key: string, fallback: string) => string, msg: TGMessage): string {
  if (msg.speechState === 'pending') return rs('speech_recognizing', '识别中…');
  if (msg.speechState === 'text') return rs('speech_re_recognize', '重新识别');
  if (msg.speechState === 'error') return rs('speech_retry', '转文字(重试)');
  return rs('speech_transcribe', '转文字');
}

/** 保存菜单项是否显示 (转发到 Saved Messages; 收藏夹内隐藏)。
 *  条件与 buildMessageMenuItems 同步: currentUserId 未就绪 (<=0) 时保守显示, 避免收藏夹判定误判
 *  (@Builder 内不允许赋值语句, 故抽函数)。
 *  R13 24-2: 消息级 can_be_saved 门控 (mapper message.can_be_saved → TGMessage.canBeSaved,
 *  受保护内容恒 false; undefined=未知保守显示) — 与 buildMessageMenuItems.canSaveToSavedMessages
 *  同源 (会话级 has_protected_content 判定见 menuChat 消费方) */
export function canShowSave(msg: TGMessage): boolean {
  const myId: number = AppConfig.getInstance().currentUserId;
  if (myId > 0 && msg.dialogId === myId) {
    return false;
  }
  return msg.canBeSaved !== false;
}

/** 菜单权限判定用的会话对象 (chat 缺失时按 undefined 保守放行 — 与 buildMessageMenuItems 的 chat 缺省语义一致) */
export function menuChat(msg: TGMessage): TGChat | undefined {
  return Dialogs.getInstance().getById(msg.dialogId)?.__tdChat;
}

/** 密聊判定 (22-6): TGChat.type === ChatType.Secret (mapper tdChatToTGDialog 密聊分支
 *  chatObj.type = ChatType.Secret, Chat.ets:83-92)。
 *  密聊无编辑/反应能力 — 编辑: TDLib 对密聊消息 can_be_edited 恒 false, 点击 editMessageText
 *  必失败 (R10~R14 持续待办); 反应: 对齐安卓 fork isSecretChat() 禁 reactions
 *  (ChatActivity:1890/:30787)。chat 未入缓存 (undefined) 时保守判定非密聊,
 *  与 menuCan* 系列缺省语义一致 (不误伤缓存未就绪的普通会话) */
export function menuIsSecretChat(msg: TGMessage): boolean {
  const chat = menuChat(msg);
  return chat !== undefined && chat.type === ChatType.Secret;
}

/** 通话消息判定 (messageCall 映射的四种终态, 与 MessageMenuItems.isCallMessage 同源; M21 转发排除) */
export function isCallMessage(msg: TGMessage): boolean {
  return msg.mediaType === MessageType.Call
    || msg.mediaType === MessageType.VideoCall
    || msg.mediaType === MessageType.MissedCall
    || msg.mediaType === MessageType.DeclinedCall;
}

/** 转发菜单项是否显示: 受保护内容会话 (has_protected_content) 或密聊 (Secret, R-1: TDLib
 *  对密聊 has_protected_content 恒 false 需显式特判) 不可转发; 通话消息 (M21: tdesktop
 *  HistoryItem::allowsForward 对 call 媒体恒 false) 不可转发 (与 buildMessageMenuItems 同步) */
export function menuCanForward(msg: TGMessage): boolean {
  const chat = menuChat(msg);
  return !isCallMessage(msg)
    && (chat === undefined || (chat.type !== ChatType.Secret && !chat.hasProtectedContent));
}

/** 置顶菜单项是否显示: secret chat 不置顶; 无 can_pin_messages 权限的会话隐藏 (与 buildMessageMenuItems 同步) */
export function menuCanPin(msg: TGMessage): boolean {
  const chat = menuChat(msg);
  return chat === undefined || (chat.type !== ChatType.Secret && chat.canPinMessages);
}

/** 删除菜单项是否显示: 出站消息始终可删; 非出站需 can_delete_messages 权限 (与 buildMessageMenuItems 同步) */
export function menuCanDelete(msg: TGMessage): boolean {
  const chat = menuChat(msg);
  return chat === undefined || msg.isOutgoing || chat.canDeleteMessages;
}

/** 复制链接菜单项是否显示: 受保护内容会话不提供链接 (与 buildMessageMenuItems 同步) */
export function menuCanCopyLink(msg: TGMessage): boolean {
  const chat = menuChat(msg);
  return chat === undefined || !chat.hasProtectedContent;
}

/** 多选「下载所选」菜单项是否显示 (F19, tdesktop AddDownloadFilesAction / 安卓 save_to):
 *  受保护内容会话 (has_protected_content) 隐藏 — 与复制/转发项同源会话级判定 (chat 缺失时
 *  保守显示, 下载动作侧 MediaStore 失败兜底); 与 MessageMenu 多选变体 selectChatProtected 同源 */
export function menuCanExport(msg: TGMessage): boolean {
  const chat = menuChat(msg);
  return chat === undefined || !chat.hasProtectedContent;
}

/** 编辑菜单项是否显示: 密聊 (ChatType.Secret) 不可编辑 (22-6: TDLib 密聊消息 can_be_edited
 *  恒 false, 点击 editMessageText 必失败 — R10~R14 持续待办收口, 与 MessageMenuItems 编辑
 *  分支同门); 无 can_send_messages 权限的会话隐藏 (与 buildMessageMenuItems 同步, chat 缺失保守放行)。
 *  14-1b: 纯媒体消息 (无文本无 caption) 需 canEditMedia 授权, 授权判定见 menuCanEditMedia */
export function menuCanEdit(msg: TGMessage): boolean {
  if (menuIsSecretChat(msg)) return false;
  const chat = menuChat(msg);
  return chat === undefined || chat.canSendMessages;
}

/** canEditMedia 会话级缓存 (14-1b): 键 = dialogId_messageId。
 *  右键菜单每次打开新建 MessageRowMenuParams 对象, onAppear 预热查询写回的参数字段仅本次
 *  可见; 缓存使查询结果在后续打开时直接命中 (getMessageProperties 本地计算无网络往返,
 *  每次打开仍重新查询刷新, 防编辑时限过期后授权残留)。量级 = 右键过的纯媒体消息数, 同键覆盖。
 *  P3 30-2 (遗留 #30): 有界缓存 — 写入后超 EDIT_CACHE_MAX 逐出最旧 (Map 插入序即时间序);
 *  查询失败即删该键 (与「不落缓存」同语义, 见 refreshCanEditMedia catch) */
const editMediaCache: Map<string, boolean> = new Map();

/** can_be_edited 缓存 (R13 03-6): 键 = dialogId_messageId, 语义与 editMediaCache 同款
 *  (含容量逐出与失败即删, P3 30-2)。
 *  出站文本/caption 消息编辑项门控: false=服务端判定不可编辑 (编辑时限已过等) 隐藏编辑项;
 *  undefined=未知 (缓存未命中) 保守放行 — 防菜单打开瞬间编辑项闪烁 */
const editBeCache: Map<string, boolean> = new Map();

/** 编辑授权缓存容量上限 (P3 30-2): 超限逐出最旧条目, 保证两条缓存 Map 有界 —
 *  契约 P2「Map 每条有删除路径」/ REFERENCE §6.3 #32「完成/失败/取消即删」/ §8「Map 不涨」。
 *  逐出后仅本次「下次打开命中」退化, 查询为本地计算 (无网络往返), 重查成本可忽略 */
const EDIT_CACHE_MAX = 128;

/** 逐出最旧条目直至不超上限 (Map 保持插入序, forEach 首键即最旧; 删除在遍历后执行,
 *  避免遍历中改结构)。每条缓存因此都有删除路径, Map 有界 */
function pruneEditCache(cache: Map<string, boolean>): void {
  while (cache.size > EDIT_CACHE_MAX) {
    let oldest: string = '';
    cache.forEach((v: boolean, k: string): void => {
      if (oldest.length === 0) oldest = k;
    });
    if (oldest.length === 0) return;
    cache.delete(oldest);
  }
}

/** 菜单项 canEditMedia 取值 (14-1b): 参数显式注入优先 (调用方注入点, 联动待办), 未注入时
 *  回退文件级缓存 (菜单 onAppear 预热); undefined=未知 → 纯媒体编辑项隐藏 (保守,
 *  与 MessageMenu.canEditMedia 的 undefined 语义一致) */
export function menuCanEditMedia(p: MessageRowMenuParams): boolean | undefined {
  if (p.canEditMedia !== undefined) return p.canEditMedia;
  return editMediaCache.get(p.msg.dialogId + '_' + p.msg.id);
}

/** 菜单项 can_be_edited 取值 (R13 03-6): 参数显式注入优先, 未注入时回退文件级缓存;
 *  undefined=未知 → 编辑项保守放行 (与 MessageMenu 的 undefined 语义一致, 防闪烁) */
export function menuCanBeEdited(p: MessageRowMenuParams): boolean | undefined {
  if (p.canBeEdited !== undefined) return p.canBeEdited;
  return editBeCache.get(p.msg.dialogId + '_' + p.msg.id);
}

/** 右键菜单打开时预热编辑授权 (14-1b + R13 03-6, Menu.onAppear 触发): 与 MessageMenu.aboutToAppear
 *  同款守卫与调用 — getMessageProperties (tl:11433 本地计算) 一次查询取两字段:
 *  - can_edit_media (td_api.h:20978): 纯媒体消息 (无文本无 caption) 的媒体替换授权
 *  - can_be_edited (td_api.h:20969): 出站文本/caption 消息的可编辑预判 (编辑时限门控)
 *  文本/caption 消息沿用本地启发式, 无需属性判定; 回包写回参数对象 + 文件级缓存
 *  (参数对象每次新建, 写回仅本次可见; 缓存供下次打开命中, 写入后 pruneEditCache 逐出最旧)。
 *  失败 (离线/未初始化) 仅写参数 false (can_be_edited 保持 undefined 放行) 并删除该键缓存
 *  — 与「不落缓存」同语义: 瞬时失败不固化为持续隐藏, 同时清除旧成功残留
 *  (编辑时限过期后查询失败的场景), 下次打开重新查询 */
function refreshCanEditMedia(p: MessageRowMenuParams): void {
  const m = p.msg;
  const needEditMedia: boolean = m.isMedia && m.text.length === 0 && m.mediaCaption.length === 0;
  const needBeEdited: boolean = m.isOutgoing && (m.text.length > 0 || m.mediaCaption.length > 0);
  if (!needEditMedia && !needBeEdited) return;
  TDLibService.getInstance().getMessageProperties(m.dialogId, m.id).then((props: Record<string, Object>) => {
    if (p.msg.id !== m.id || p.msg.dialogId !== m.dialogId) return;
    if (needEditMedia) {
      const v = props['can_edit_media'] === true;
      p.canEditMedia = v;
      editMediaCache.set(m.dialogId + '_' + m.id, v);
      pruneEditCache(editMediaCache);
    }
    if (needBeEdited) {
      const v = props['can_be_edited'] === true;
      p.canBeEdited = v;
      editBeCache.set(m.dialogId + '_' + m.id, v);
      pruneEditCache(editBeCache);
    }
  }).catch(() => {
    if (p.msg.id !== m.id || p.msg.dialogId !== m.dialogId) return;
    if (needEditMedia) {
      p.canEditMedia = false;
    }
    // 失败即删 (P3 30-2): 同一次属性查询失败, 两个缓存条目一并失效 —
    // 不清则旧成功值残留 (瞬时失败被固化), 与上方「不落缓存」注释矛盾
    editMediaCache.delete(m.dialogId + '_' + m.id);
    editBeCache.delete(m.dialogId + '_' + m.id);
  });
}

/** hover 回复按钮是否显示: 仅群聊 (非私聊, 含频道) 入站消息且会话可发送消息 (canSendMessages) 时显示
 *  (tdesktop 对照: 只读频道/无权限不显示回复; 私聊无需权限故不显示按钮);
 *  会话未入缓存时保守放行 (与 menuCan* 系列 chat 缺省语义一致) */
export function canShowHoverReply(msg: TGMessage): boolean {
  if (msg.isOutgoing) return false;
  // 服务消息不可回复 (与双击/三击/行点击守卫同门: serviceAction 或 Service 类型;
  // 回复条指向服务消息 id, TDLib 发送必拒)
  if (msg.serviceAction.length > 0 || msg.mediaType === MessageType.Service) return false;
  if (isPrivateChat(msg.dialogId)) return false;
  const chat = menuChat(msg);
  return chat === undefined || chat.canSendMessages;
}

/** ✓✓ 已读点击门控 (WhoReadExists 预检): 先查 getMessageProperties (tl:11433 离线方法),
 *  can_get_viewers (群组/频道) 或 can_get_read_date (私聊) 可用才开已读面板, 均不可用 toast。
 *  与 MessageReadersPanel 内同款门控 (F20) 对齐, 入口侧提前拦截免开空面板 */
export async function showReadersGate(uiContext: UIContext, chatId: number, messageId: number,
  onShowReaders: (chatId: number, messageId: number) => void): Promise<void> {
  try {
    const props = await TDLibService.getInstance().getMessageProperties(chatId, messageId);
    if (props['can_get_viewers'] !== true && props['can_get_read_date'] !== true) {
      uiContext.getPromptAction().showToast({ message: rsText(uiContext, 'readers_unsupported', '该消息不支持查看已读详情') });
      return;
    }
  } catch (e) {
    // 预检失败 (离线/超时): 放行交由面板自身失败态兜底, 入口不静默
  }
  onShowReaders(chatId, messageId);
}

// ==================== 38-4b: 游戏消息右键菜单 (打开/复制链接) 支撑 ====================
// 与 GameBubble.openGame 同源链路 (域 38): 深链构造 viaBotId 兜底 fromId → getUser →
// https://t.me/<bot>?game=<short_name>; 菜单项不新增动作类型, 本文件内自闭环
// (打开走 B8 确认链 → TGEvent.WebAppOpen, 复制走系统剪贴板 — 不动 HistoryActions 分派)

/** 非组件场景取 UIContext (kit-arkui.md:55 先例: PiPService.ets:104 — AppContext.get →
 *  window.getLastWindow → Window.getUIContext, API 12+); 失败/窗口不可用返回 null
 *  (菜单点击时窗口必然存在, null 仅为防御性兜底, 调用方静默) */
async function resolveUiContext(): Promise<UIContext | null> {
  try {
    // R33 FIX-W1: getContext() → AppContext (EntryAbility 注入; 异常由 catch 返回 null)
    const ctx = AppContext.get();
    // window.getLastWindow (官方语义): 异步取应用最后一个窗口 (API 9+), 经
    // Window.getUIContext 转 UIContext; 无窗口/窗口销毁抛异常 → catch 返回 null
    const win: window.Window = await window.getLastWindow(ctx);
    return win.getUIContext();
  } catch (e) {
    return null;
  }
}

/** 游戏标题 (mapper 拼接 text='🎮 '+title, 剥离角标前缀; 同 GameBubble.gameTitle:
 *  '🎮 ' 为 3 个 UTF-16 码元 — 代理对 2 码元 + 空格 1 码元, substring 按码元切) */
function gameTitleOf(msg: TGMessage): string {
  const t: string = msg.text;
  return t.startsWith('🎮 ') ? t.substring(3) : t;
}

/** 游戏深链构造 (38-4b, GameBubble.openGame 同源): bot id 优先 viaBotId (inline 模式消息),
 *  兜底 fromId (bot 直发时 via_bot_user_id=0, mapper 回填的 fromId 才是 bot) →
 *  getUser 取 username → https://t.me/<bot>?game=<short_name> (tdesktop share_box 同款);
 *  返回空串 = 不可构造 (字段缺失 / username 不可得 / 拉取失败) */
async function resolveGameUrl(msg: TGMessage): Promise<string> {
  const shortName: string = msg.gameShortName ?? '';
  const botId: number = msg.viaBotId > 0 ? msg.viaBotId : (msg.fromId > 0 ? msg.fromId : 0);
  if (shortName.length === 0 || botId <= 0) return '';
  try {
    const u: Record<string, Object> = await ChatFacade.get().getUser(botId);
    const un: string = (u['username'] as string) ?? '';
    return un.length > 0 ? 'https://t.me/' + un + '?game=' + shortName : '';
  } catch (e) {
    return '';
  }
}

/** 打开游戏 (38-4b 右键菜单项): 与 GameBubble.openGame 同链路 — B8 确认链
 *  (showConfirmDialog, bot 提供的游戏入口一律先经用户确认 — 与键盘 game 按钮同规范)
 *  → TGEvent.WebAppOpen (应用内 WebAppPanel 打开, HistoryPanel 挂载)。
 *  R20 导出: 长按菜单 (HistoryActions 'opengame') 复用同一实现, 双菜单动作同源 */
export async function contextOpenGame(msg: TGMessage): Promise<void> {
  const ui: UIContext | null = await resolveUiContext();
  if (ui === null) return;
  const url: string = await resolveGameUrl(msg);
  if (url.length === 0) {
    ui.getPromptAction().showToast({ message: rsText(ui, 'game_unsupported', 'TGOH 暂不支持游戏，请在其他客户端打开') });
    return;
  }
  try {
    const ok: boolean = await showConfirmDialog(ui, {
      title: rsText(ui, 'open_game_confirm_title', '打开游戏?'),
      message: rsText(ui, 'open_game_confirm_msg', '「%1$s」将打开游戏页面:\n%2$s', gameTitleOf(msg), url),
      confirmText: rsText(ui, 'open_btn', '打开'),
      danger: false
    });
    if (ok) {
      NotificationCenter.getInstance().post(TGEvent.WebAppOpen, url);
    }
  } catch (e) {
    ui.getPromptAction().showToast({ message: rsText(ui, 'game_unsupported', 'TGOH 暂不支持游戏，请在其他客户端打开') });
  }
}

/** 复制游戏链接 (38-4b 右键菜单项, tdesktop "Copy game link"): 游戏深链写入系统剪贴板
 *  (纯文本; 与 HistoryActions 复制链路同款 pasteboard 范式)。
 *  R20 导出: 长按菜单 (HistoryActions 'copygamelink') 复用同一实现, 双菜单动作同源 */
export async function contextCopyGameLink(msg: TGMessage): Promise<void> {
  const ui: UIContext | null = await resolveUiContext();
  if (ui === null) return;
  const url: string = await resolveGameUrl(msg);
  if (url.length === 0) {
    ui.getPromptAction().showToast({ message: rsText(ui, 'game_unsupported', 'TGOH 暂不支持游戏，请在其他客户端打开') });
    return;
  }
  try {
    // pasteboard (官方语义): createData 构造剪贴板数据 + setData 异步写系统剪贴板
    // (与 HistoryActions 复制链路同款范式; 失败走 catch 提示)
    const data = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, url);
    await pasteboard.getSystemPasteboard().setData(data);
    ui.getPromptAction().showToast({ message: rsText(ui, 'game_link_copied', '已复制游戏链接') });
  } catch (e) {
    ui.getPromptAction().showToast({ message: rsText(ui, 'copy_failed', '复制失败') });
  }
}

// ==================== FIX-16c2: 投票消息右键菜单 (查看统计/撤回投票) 支撑 ====================
// 与游戏菜单 (38-4b) 同模式: 投票专属动作本文件内自闭环, 不动 HistoryActions 分派。
// - 翻译: 通用翻译项已覆盖投票消息 (mapper 将投票预览写入 msg.text, 非空恒显示, 见菜单处注释)
// - 查看统计: openPollVotersDialog (MediaBubblePollSection.ets 导出) → PollVotersPanel 统计 tab
// - 撤回投票: 复用 TGPollController.retract (setPollAnswer 空数组 + 乐观回退 + refreshOne),
//   与气泡内「收回投票」(TGPollBubble) 同源; 每次调用新建控制器实例 (submitting 锁不跨
//   实例, 连点幂等 — 第二次 setPollAnswer 空数组服务端 no-op, 乐观回退 isChosen 已 false 不再双扣)

/** 「撤回投票」菜单项显示条件: 与 TGPollBubble.pollRetractable 同源 — 已投过 (任一选项
 *  isChosen) 且未关闭的普通投票 (测验不可撤回: TDLib setPollAnswer 空数组仅对普通投票
 *  有效, quiz 服务端拒绝) */
export function pollRetractable(msg: TGMessage): boolean {
  const p = msg.poll;
  if (p === undefined || p.isQuiz || p.isClosed) return false;
  for (const opt of p.options) {
    if (opt.isChosen) return true;
  }
  return false;
}

/** 右键「查看统计」: 打开 PollVotersPanel 统计 tab (openCustomDialog 承载, 与气泡
 *  「查看投票者」共用 openPollVotersDialog 入口; 匿名投票统计图同样可用, 面板内
 *  无数据/error 图分支自带兜底文案) */
export async function contextOpenPollStats(msg: TGMessage): Promise<void> {
  const ui: UIContext | null = await resolveUiContext();
  if (ui === null) return;
  openPollVotersDialog(ui, msg.dialogId, msg.id, msg.poll, 0, 'stats');
}

/** 右键「撤回投票」: 与气泡内「收回投票」同链路 — 新建 TGPollController 实例注入 toast
 *  回调后调用 retract (乐观回退 + History.refreshOne, 失败 toast '操作失败' 经注入回调)。
 *  UIContext 取不到 (窗口不可用, 理论不发生) 时动作仍执行, 仅失败提示静默 */
export async function contextRetractPollVote(msg: TGMessage): Promise<void> {
  if (!pollRetractable(msg)) return;
  const ui: UIContext | null = await resolveUiContext();
  const ctl = new TGPollController();
  ctl.bind(
    (m: string): void => {
      if (ui !== null) {
        ui.getPromptAction().showToast({ message: m });
      }
    },
    (): void => {},
    (): void => {}
  );
  ctl.retract(msg.poll, msg.dialogId, msg.id);
}

/** 菜单参数 (单对象收敛: @Builder 按引用传递要求恰好一个参数) */
export class MessageRowMenuParams {
  msg: TGMessage = createBlankMessage();
  /** 多选模式已生效时隐藏"选择"项 (单条右键菜单; 长按菜单多选态整体切换为批量件) */
  selectMode: boolean = false;
  /** 媒体替换编辑授权 (14-1b): 与 MessageMenu.canEditMedia 同语义 — getMessageProperties
   *  can_edit_media (td_api.h:20978)。true=纯媒体消息 (无文本无 caption) 显示编辑项;
   *  false/undefined=隐藏 (保守维持旧行为)。调用方未注入 (undefined) 时回退菜单 onAppear
   *  预热缓存, 见 menuCanEditMedia */
  canEditMedia: boolean | undefined = undefined;
  /** 消息可编辑预判 (R13 03-6): getMessageProperties can_be_edited (td_api.h:20969)。
   *  false=服务端判定不可编辑 (编辑时限已过等, 隐藏编辑项); undefined=未知 (保守放行,
   *  防菜单打开瞬间编辑项闪烁)。调用方未注入时回退菜单 onAppear 预热缓存, 见 menuCanBeEdited */
  canBeEdited: boolean | undefined = undefined;
  /** i18n 取文案回调 (菜单打开渲染时经 getUIContext 解析, 资源缺失回退中文字面量) */
  rs: (key: string, fallback: string) => string = (k: string, f: string): string => f;
  /** 菜单动作 (与长按菜单共用 HistoryPanel.handleMenuAction) */
  onMenuAction: (type: string) => void = () => {};
}

/** 服务消息右键/长按菜单: 仅复制文案 (服务消息无操作类条目, 复制走 HistoryActions 'copy' 同链路)。
 *  R22 45-2: 多选态切换为批量菜单 (与普通行右键同语义 — tdesktop 多选时对任意消息
 *  右键均为批量操作菜单; 服务消息不可选中, 批量动作作用于整个选中集) */
@Builder
export function MessageRowServiceMenu(p: MessageRowMenuParams) {
  if (p.selectMode) {
    MessageRowSelectMenu(p)
  } else {
    Menu() {
      MenuItem({ content: p.rs('copy', '复制') })
        .onClick(() => { p.onMenuAction('copy'); })
    }
  }
}

/** 45-2: 多选态右键批量菜单 (tdesktop 多选模式右键语义; 与长按菜单 MessageMenu 多选变体
 *  buildMenuItems 6 件同步 — 转发所选/下载所选/复制所选/举报所选/删除所选/清除选择, label 与
 *  资源 key 同源)。动作类型复用单条语义, HistoryActions.handleMenuAction 按 inSelectMode
 *  路由到批量链路:
 *  forward → openOverlay('forward') (ForwardPanel 读 selectedIds, HistoryPanel:2903) /
 *  export → host.downloadSelected (F19: MediaStore 批量下载所选媒体, 受保护会话隐藏) /
 *  copy → copySelectedText / report → reportMessages(selectedIds) / delete → batchDeleteSelected /
 *  clearSelection → exitSelectMode (字面量 'clearSelection' 与 HistoryActions.MENU_ACTION_CLEAR_SELECTION
 *  同值, 此处不 import 以避免 HistoryActions↔MessageRowMenus 循环依赖 — HistoryActions:16 已反向 import 本文件) */
@Builder
export function MessageRowSelectMenu(p: MessageRowMenuParams) {
  Menu() {
    MenuItem({ content: '↪ ' + p.rs('forward_selected', '转发所选') })
      .onClick(() => { p.onMenuAction('forward'); })
    if (menuCanExport(p.msg)) {
      MenuItem({ content: '⬇ ' + p.rs('download_selected', '下载所选') })
        .onClick(() => { p.onMenuAction('export'); })
    }
    MenuItem({ content: '⧉ ' + p.rs('copy_selected', '复制所选') })
      .onClick(() => { p.onMenuAction('copy'); })
    MenuItem({ content: '⚠ ' + p.rs('report_selected', '举报所选') })
      .onClick(() => { p.onMenuAction('report'); })
    MenuItem({ content: '🗑 ' + p.rs('delete_selected', '删除所选') })
      .onClick(() => { p.onMenuAction('delete'); })
    MenuItem({ content: '✕ ' + p.rs('clear_selection', '清除选择') })
      .onClick(() => { p.onMenuAction('clearSelection'); })
  }
}

/** PC 右键上下文菜单 (跟随鼠标, tdesktop 行为; 条目与长按菜单 MessageMenu.buildMenuItems 对齐)。
 *  R22 45-2: 多选态整体切换为批量菜单 (转发所选/复制所选/举报所选/删除所选/清除选择,
 *  tdesktop 多选时对任意消息右键均为批量操作菜单; 动作类型复用单条语义, HistoryActions
 *  按 inSelectMode 路由到批量链路), 单条菜单仅保留常规态 */
@Builder
export function MessageRowContextMenu(p: MessageRowMenuParams) {
  if (p.selectMode) {
    MessageRowSelectMenu(p)
  } else {
    Menu() {
      MenuItem({ content: '↩ ' + p.rs('reply', '回复') })
      .onClick(() => { p.onMenuAction('reply'); })
    // 引用 (❝ 无 sys.symbol 等价物, 保留文本图标, 同 MessageMenu; 条件与 buildMessageMenuItems 对齐)
    if (p.msg.text.length > 0 || p.msg.mediaCaption.length > 0 || p.msg.mediaFileName.length > 0) {
      MenuItem({ content: '❝ ' + p.rs('quote', '引用') })
        .onClick(() => { p.onMenuAction('quote'); })
    }
    MenuItem({ content: p.rs('copy', '复制') })
      .onClick(() => { p.onMenuAction('copy'); })
    // 翻译 (文本或媒体 caption 均可翻译, 与 MessageMenu.buildMessageMenuItems 对齐; 已翻译显示"显示原文")
    if (p.msg.text.length > 0 || p.msg.mediaCaption.length > 0) {
      MenuItem({ content: p.msg.translationText.length > 0 ? p.rs('show_original', '显示原文') : '🌐 ' + p.rs('translate', '翻译') })
        .onClick(() => { p.onMenuAction('translate'); })
    }
    // 投票消息菜单 (FIX-16c2): 翻译已由上方通用项覆盖 (mapper 把投票问题+选项预览写入
    // msg.text, 非空恒显示) — 此处补「查看统计」(打开 PollVotersPanel 统计 tab, 与气泡
    // 「查看投票者」共用 openPollVotersDialog 入口) 与「撤回投票」(与气泡内收回投票同源,
    // 已投未关闭的普通投票才显示); 多选态让位给批量菜单 (45-2 批量件整体接管右键)
    if (p.msg.poll !== undefined && !p.selectMode) {
      MenuItem({ content: '📈 ' + p.rs('poll_stats', '查看统计') })
        .onClick(() => { contextOpenPollStats(p.msg); })
      if (pollRetractable(p.msg)) {
        MenuItem({ content: '↩ ' + p.rs('retract_vote', '撤回投票') })
          .onClick(() => { contextRetractPollVote(p.msg); })
      }
    }
    // 选择 (多选模式已生效时不再提供; 长按菜单 MessageMenu 多选态整体切换为批量件, 此处单条右键菜单仅隐藏该项)
    if (!p.selectMode) {
      MenuItem({ content: p.rs('select', '选择') })
        .onClick(() => { p.onMenuAction('select'); })
    }
    // 转发 (受保护内容会话不可转发; 判定与 buildMessageMenuItems 同步, 见 menuCanForward)
    if (menuCanForward(p.msg)) {
      MenuItem({ content: p.rs('forward', '转发') })
        .onClick(() => { p.onMenuAction('forward'); })
    }
    // 开始密聊 (R39 FIX-02, 密聊创建入口; 仅私聊会话显示, 判定与 buildMessageMenuItems 同步)
    if (menuChat(p.msg)?.type === ChatType.Private) {
      MenuItem({ content: '🔒 ' + p.rs('start_secret_chat', '开始密聊') })
        .onClick(() => { p.onMenuAction('startsecret'); })
    }
    // 游戏消息三件套 (38-4b, tdesktop HistoryMenu: Open game / Share game / Copy game link):
    // 分享走既有动作链 (ShareGamePanel, 条件与 buildMessageMenuItems 同步);
    // 打开/复制链接本文件内闭环 — 深链构造与 GameBubble.openGame 同源 (viaBotId 兜底
    // fromId → getUser → t.me/<bot>?game=), 打开走 B8 确认链 → TGEvent.WebAppOpen
    if (p.msg.mediaType === MessageType.Game) {
      MenuItem({ content: '▶ ' + p.rs('open_game', '打开游戏') })
        .onClick(() => { contextOpenGame(p.msg); })
      MenuItem({ content: '🎮 ' + p.rs('share_game', '分享游戏') })
        .onClick(() => { p.onMenuAction('sharegame'); })
      // 复制游戏链接 (受保护内容会话不提供链接, 与消息链接项 menuCanCopyLink 同门控)
      if (menuCanCopyLink(p.msg)) {
        MenuItem({ content: '🔗 ' + p.rs('copy_game_link', '复制游戏链接') })
          .onClick(() => { contextCopyGameLink(p.msg); })
      }
    }
    // 保存消息 (转发到 Saved Messages; 收藏夹内隐藏; 条件与 MessageMenuItems.buildMessageMenuItems 同步, 见 canShowSave)
    if (canShowSave(p.msg)) {
      MenuItem({ content: '🔖 ' + p.rs('save', '保存') })
        .onClick(() => { p.onMenuAction('save'); })
    }
    // R6-2: 媒体导出到用户可见位置 (零权限链, 动作侧未下载先 p16 下载; 判定与
    // buildMessageMenuItems.canSaveToGallery/hasExportableMedia 同步)
    if (canSaveToGallery(p.msg)) {
      MenuItem({ content: '🖼 ' + p.rs('menu_save_gallery', '保存到相册') })
        .onClick(() => { p.onMenuAction('savegallery'); })
    }
    if (hasExportableMedia(p.msg)) {
      MenuItem({ content: '⬇ ' + p.rs('menu_save_as', '另存为…') })
        .onClick(() => { p.onMenuAction('saveas'); })
    }
    // 标签 (F35 24-A24-01, 已收藏消息标签管理入口): 仅收藏夹会话显示 — 弹 SavedTagsPicker
    // 选择已有/新建标签 (打标=addMessageReaction, 命名=setSavedMessagesTagLabel);
    // 条件与 buildMessageMenuItems.canTagSavedMessage 同步
    if (canTagSavedMessage(p.msg)) {
      MenuItem({ content: '🏷 ' + p.rs('tag_label', '标签') })
        .onClick(() => { p.onMenuAction('tag'); })
    }
    // 自己发的文本/媒体 caption 可编辑 (tdesktop 两者皆可; 14-1b: 纯媒体消息 (无文本无
    // caption) 在 canEditMedia 授权下同样显示, 分支与 buildMessageMenuItems 同构;
    // F10 A03-02: 媒体 caption 分支并入 tdFileId 守卫 (canEditMediaCaption) — 引用缺失/
    // 已清理时保存必失败, 入口一并隐藏, 与 buildMessageMenuItems 同源;
    // R13 03-6: can_be_edited 预判 — 服务端判定不可编辑 (编辑时限已过等) 时隐藏编辑项,
    // undefined (查询未返回) 保守放行防闪烁; 无 canSendMessages 权限的会话隐藏,
    // 密聊 (Secret) 恒隐藏 (22-6: TDLib 密聊 can_be_edited 恒 false), 判定见 menuCanEdit)
    if (p.msg.isOutgoing && menuCanBeEdited(p) !== false
      && (p.msg.text.length > 0 || canEditMediaCaption(p.msg)
      || (isReplaceableMedia(p.msg) && menuCanEditMedia(p) === true)) && menuCanEdit(p.msg)) {
      MenuItem({ content: p.rs('edit', '编辑') })
        .onClick(() => { p.onMenuAction('edit'); })
    }
    // 谁已读 (仅出站消息)
    if (p.msg.isOutgoing) {
      MenuItem({ content: '👁 ' + p.rs('readers', '谁已读') })
        .onClick(() => { p.onMenuAction('readers'); })
    }
    // 置顶 (secret chat 不显示置顶; 无 can_pin_messages 权限的会话隐藏; 判定与 buildMessageMenuItems 同步, 见 menuCanPin)
    if (menuCanPin(p.msg)) {
      MenuItem({ content: p.msg.isPinned ? p.rs('unpin', '取消置顶') : p.rs('pin', '置顶') })
        .onClick(() => { p.onMenuAction('pin'); })
    }
    // 语音/视频消息转文字 (09-3: 与 buildMessageMenuItems 同门控 — recognizeSpeech 对
    // VoiceNote/VideoNote 通用; 识别中/已有文本时显示对应状态, 点击重新识别)
    if (p.msg.mediaType === MessageType.Voice
      || (p.msg.mediaType === MessageType.Video && p.msg.stickerFormat === 'videonote')) {
      MenuItem({ content: '🎙 ' + speechLabel(p.rs, p.msg) })
        .onClick(() => { p.onMenuAction('speech'); })
    }
    // 举报 (仅他人消息)
    if (!p.msg.isOutgoing) {
      MenuItem({ content: '⚠️ ' + p.rs('report', '举报') })
        .onClick(() => { p.onMenuAction('report'); })
    }
    // 删除 (非出站消息需 can_delete_messages 权限; 判定与 buildMessageMenuItems 同步, 见 menuCanDelete)
    if (menuCanDelete(p.msg)) {
      MenuItem({ content: p.rs('delete', '删除') })
        .onClick(() => { p.onMenuAction('delete'); })
    }
    // 发送失败: 重发 (tdesktop: 点击红圈重发)
    if (p.msg.status === MessageStatus.Failed) {
      MenuItem({ content: '↻ ' + p.rs('resend', '重发') })
        .onClick(() => { p.onMenuAction('resend'); })
    }
    // 复制消息链接 (仅群/频道公开会话可生成链接, 私聊隐藏; 受保护内容会话不提供链接;
    // 游戏消息排除 — 游戏专属「复制游戏链接」项 (38-4b) 已覆盖, 消息链接无 tdesktop 对应;
    // 注: 长按菜单 buildMessageMenuItems 的对应条件已同步排除 (R20 38-4b 补全))
    if (!isPrivateChat(p.msg.dialogId) && p.msg.mediaType !== MessageType.Game
      && (p.msg.isMedia || p.msg.text.length > 0) && menuCanCopyLink(p.msg)) {
      MenuItem({ content: '🔗 ' + p.rs('copy_link', '复制链接') })
        .onClick(() => { p.onMenuAction('copylink'); })
    }
    // 9D: 系统分享 (分享文本/链接到其他应用)
    if (p.msg.text.length > 0 || p.msg.isMedia) {
      MenuItem({ content: '📤 ' + p.rs('share', '分享') })
        .onClick(() => { p.onMenuAction('share'); })
    }
    }
    // 14-1b: 菜单打开时预热媒体替换授权 (getMessageProperties 本地计算; 回包晚于构建,
    // 本次打开保持保守隐藏, 结果写参数+缓存供下次打开命中; 调用方注入 canEditMedia 时参数优先)
    .onAppear(() => { refreshCanEditMedia(p); })
  }
}

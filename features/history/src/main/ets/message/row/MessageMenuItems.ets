// R64-2a: 自 pc/history/MessageMenuItems.ets 迁入 (纯移动)
import { TGMessage, MessageStatus, MessageType, TGChat, ChatType } from '@tgoh/core';
import { AppConfig } from '@tgoh/core';
import { isPrivateChat } from './MessageRowResolver';
import {
  SYM_BOOKMARK, SYM_EDIT, SYM_EXCLAMATION, SYM_EYE, SYM_FORWARD,
  SYM_LINK, SYM_LOCK, SYM_PAPERPLANE, SYM_PIN, SYM_REFRESH, SYM_REPLY,
  SYM_SPEAKER_WAVE, SYM_STAR, SYM_TRASH
} from '@tgoh/uicomponents';

export type MenuActionType = 'reply' | 'quote' | 'copy' | 'forward' | 'edit' | 'pin' | 'delete' | 'react' | 'select' | 'translate' | 'resend' | 'copylink' | 'report' | 'speech' | 'share' | 'save' | 'savegif' | 'savegallery' | 'saveas' | 'readers' | 'sharegame' | 'opengame' | 'copygamelink' | 'startsecret' | 'tag';

/** 菜单项 (导出供 MessageRow 右键菜单复用) */
export interface MenuItemDef {
  type: MenuActionType;
  icon: Resource | string;
  label: string;
  danger: boolean;     // 红色文字 (删除)
}

/** 通话消息判定 (messageCall 映射的四种终态, 与 MediaBubble/MessageBubble 通话分支同源; M21 转发排除) */
function isCallMessage(msg: TGMessage): boolean {
  return msg.mediaType === MessageType.Call
    || msg.mediaType === MessageType.VideoCall
    || msg.mediaType === MessageType.MissedCall
    || msg.mediaType === MessageType.DeclinedCall;
}

/** 可替换媒体判定 (14-1 G1): 出站 + Photo/Video/Document + 有 TDLib 文件引用。
 *  类型范围与 History.editMessage 媒体分支 (data/History.ets:2514-2516) 对齐:
 *  Audio/Sticker(GIF) 不在该分支支持列表, 纯媒体编辑入口 → 保存必失败, 故不纳入;
 *  mediaFileRef.tdFileId 守卫 (03-11): caption 链路编辑需原文件 inputFileId 引用,
 *  引用缺失时即使服务端可编辑, 本地保存也会失败, 一并隐藏。
 *  导出供 MessageRowMenus.ets 右键菜单同步 (与 menuCan* 系列同源, 两处需一致) */
export function isReplaceableMedia(msg: TGMessage): boolean {
  return msg.isMedia
    && (msg.mediaType === MessageType.Photo || msg.mediaType === MessageType.Video
      || msg.mediaType === MessageType.Document)
    && msg.mediaFileRef !== undefined && msg.mediaFileRef.tdFileId > 0;
}

/** 媒体 caption 编辑可保存判定 (F10 A03-02): 带 caption 的媒体消息保存走 History.editMessage
 *  媒体分支 (editMessageMedia 以原文件 inputFileId 引用, 不重新上传), 引用缺失/已清理
 *  (列表未缓存 mediaFileRef, tdFileId<=0) 时保存必失败 (isMedia=false → editMessageText 400)
 *  — 编辑入口同步隐藏。tdFileId 守卫与 isReplaceableMedia:34-39 同源 (03-11 未收口面);
 *  仅做引用存在性校验, 不做媒体类型白名单 (Audio/GIF 等类型缺口属 A03-01/A03-03 范围)。
 *  导出供 MessageRowMenus.ets 右键菜单同步 (与 isReplaceableMedia 同款双处一致约定) */
export function canEditMediaCaption(msg: TGMessage): boolean {
  return msg.isMedia && msg.mediaCaption.length > 0
    && msg.mediaFileRef !== undefined && msg.mediaFileRef.tdFileId > 0;
}

/** 保存菜单项是否显示 (转发到 Saved Messages; 收藏夹内隐藏)。
 *  24-2: can_be_saved 校验 — 受保护内容会话 (has_protected_content) 的消息 TDLib
 *  message.can_be_saved (td_api.h:18436, tl:3103) 恒 false, tdesktop 同款隐藏保存项
 *  (与复制/转发项同源判定); 消息级 can_be_saved 由调用方注入 (msgCanBeSaved,
 *  数据层映射联动待办): ===false 隐藏 (受保护/付费内容消息不可保存), undefined 保守显示。
 *  条件与 MessageRowMenus.canShowSave (MessageRowMenus.ets:42) 同源, 改动需两处一致 */
export function canSaveToSavedMessages(msg: TGMessage, chat?: TGChat, msgCanBeSaved?: boolean): boolean {
  const myId: number = AppConfig.getInstance().currentUserId;
  // 收藏夹内再"保存到收藏夹"无意义 (Saved Messages 会话 id == 自己的用户 id)
  if (myId > 0 && msg.dialogId === myId) {
    return false;
  }
  if (chat !== undefined && chat.hasProtectedContent) {
    return false;
  }
  if (msgCanBeSaved === false) {
    return false;
  }
  return true;
}

/** 标签菜单项是否显示 (F35 24-A24-01: 已收藏消息的标签管理入口 — 加标签/新建标签,
 *  弹 SavedTagsPicker 对当前消息打 reaction 即加标签, 命名走 setSavedMessagesTagLabel)。
 *  仅收藏夹会话 (Saved Messages 会话 id == 自己的用户 id) 显示; 与 canSaveToSavedMessages
 *  同源判定 (收藏夹内保存项隐藏、标签项显示), 条件与 MessageRowMenus.canTagSavedMessage
 *  同源, 改动需两处一致 */
export function canTagSavedMessage(msg: TGMessage): boolean {
  const myId: number = AppConfig.getInstance().currentUserId;
  return myId > 0 && msg.dialogId === myId;
}

/** R6-2: 媒体文件可导出判定 (另存为…): 媒体消息且有 TDLib 文件引用 — 未下载时
 *  动作侧先显式档下载再弹系统保存框 (HistoryActions.saveMediaAs)。
 *  条件与 MessageRowMenus 右键菜单同步 (两处一致约定) */
export function hasExportableMedia(msg: TGMessage): boolean {
  return msg.isMedia && msg.mediaFileRef !== undefined && msg.mediaFileRef.tdFileId > 0;
}

/** R6-2: 保存到相册判定 — 仅图片/视频 (相册媒体库只收 Images/Videos 两类; 文档/音频
 *  走另存为/分享)。含 GIF(mp4)/videonote (同为 Video 类型, 按扩展名入 Videos)。
 *  条件与 MessageRowMenus 右键菜单同步 */
export function canSaveToGallery(msg: TGMessage): boolean {
  return hasExportableMedia(msg)
    && (msg.mediaType === MessageType.Photo || msg.mediaType === MessageType.Video);
}

/**
 * 构建消息上下文菜单项 (纯函数, 供 MessageMenu 渲染; 本文件经 isPrivateChat 与
 * MessageRow 右键菜单共用同一套判定来源, 条件改动需两处一致)
 * labelResolver: 按资源名取 i18n 文案, 失败回退中文字面量 (组件内传 this.rs)
 * chat: 当前会话 __tdChat (PC_15-9 菜单权限位前置判定, G03 方案;
 *       缺省 undefined 时跳过权限判定保守显示)。权限位由 F02a 映射补齐:
 *       canSendMessages 由 Dialogs updateChatPermissions 同步 (见 Dialogs.ets:1544),
 *       canPinMessages/canDeleteMessages/hasProtectedContent 随 chat 权限字段映射填充;
 *       各判定条件与 MessageRow 右键菜单 (contextMenu) 完全一致, 改动需两处同步
 * canEditMedia: 消息媒体可替换授权 (14-1, messageProperties.can_edit_media td_api.h:20978;
 *       MessageMenu 打开时异步 getMessageProperties 注入)。仅纯媒体消息的编辑项消费:
 *       true=显示 (可补 caption/替换媒体), false/undefined=隐藏 (保守维持旧行为);
 *       文本/caption 非空消息沿用本地启发式, 不受该位影响
 * msgCanBeSaved: 消息级 can_be_saved (td_api.h:18436, tl:3103) 注入位 (24-2):
 *       false=不可保存 (隐藏保存项), undefined=未知保守显示; 会话级 has_protected_content
 *       判定内置于 canSaveToSavedMessages, 调用方无需重复注入
 * canBeEdited: 消息可编辑预判 (R13 03-6, messageProperties.can_be_edited td_api.h:20969;
 *       MessageMenu 打开时异步 getMessageProperties 注入)。仅出站文本/caption 消息消费
 *       (纯媒体走 canEditMedia 位): false=服务端判定不可编辑 (编辑时限已过/非本人等,
 *       隐藏编辑项 — tdesktop HistoryItem::canBeEdited 同语义), undefined=未知保守显示
 *       (防菜单打开瞬间编辑项闪烁), true=可编辑
 */
export function buildMessageMenuItems(msg: TGMessage, labelResolver: (key: string, fallback: string) => string,
  chat?: TGChat, canEditMedia?: boolean, msgCanBeSaved?: boolean, canBeEdited?: boolean): MenuItemDef[] {
  const items: MenuItemDef[] = [];
  items.push({ type: 'reply', icon: SYM_REPLY, label: labelResolver('reply', '回复'), danger: false });
  // 引用 (仅当消息有可引用内容: 文本/caption/媒体文件名, 有值才显示)
  if (msg.text.length > 0 || msg.mediaCaption.length > 0 || msg.mediaFileName.length > 0) {
    // 图标: ❝ 引用 无 sys.symbol 等价物, 保留文本图标
    items.push({ type: 'quote', icon: '❝', label: labelResolver('quote', '引用'), danger: false });
  }
  // 复制 (受保护内容会话 (has_protected_content, F02a 映射) 不可复制, tdesktop 隐藏复制项;
  // chat 缺失时保守显示; 右键菜单等未隐藏路径由 HistoryActions 'copy' 兜底拦截:
  // 点击提示『消息受保护不可复制』且剪贴板文本回退为该提示文案, 不泄露受保护内容)
  if (chat === undefined || !chat.hasProtectedContent) {
    // 图标: ⧉ 复制 无 sys.symbol 等价物, 保留文本图标
    items.push({ type: 'copy', icon: '⧉', label: labelResolver('copy', '复制'), danger: false });
  }
  // 翻译 (文本或媒体 caption 非空即可; 放宽为允许媒体 caption, tdesktop 行为: 显示"翻译"在复制之后)
  if (msg.text.length > 0 || msg.mediaCaption.length > 0) {
    // 🌐 翻译 → SYM_LINK (globe 无等价物, 用链接符号)
    items.push({ type: 'translate', icon: SYM_LINK, label: msg.translationText.length > 0 ? labelResolver('show_original', '显示原文') : labelResolver('translate', '翻译'), danger: false });
  }
  // 图标: ☑ 选择 为复选框字符, 保留文本
  items.push({ type: 'select', icon: '☑', label: labelResolver('select', '选择'), danger: false });
  // 转发 (受保护内容会话 (has_protected_content, F02a 映射) 不可转发, tdesktop 隐藏转发;
  // 密聊 (ChatType.Secret) 无转发语义 (TDLib has_protected_content 对密聊恒 false, 需显式特判, R-1);
  // 通话消息不可转发 (M21: tdesktop HistoryItem::allowsForward 对 call 媒体恒 false;
  //   消息级条件, chat 缺失时同样生效, 与 has_protected_content 会话级判定相互独立);
  // chat 缺失时保守显示)
  if (!isCallMessage(msg) && (chat === undefined || (chat.type !== ChatType.Secret && !chat.hasProtectedContent))) {
    items.push({ type: 'forward', icon: SYM_FORWARD, label: labelResolver('forward', '转发'), danger: false });
  }
  // 开始密聊 (R39 FIX-02, 密聊创建入口; 密聊域最大前置缺口 R38 FIX-30 G1 落地):
  // 仅私聊 (chatTypePrivate, chat.id==user_id) 显示 — 机器人同属 chatTypePrivate 但不支持
  // 密聊, 创建失败由 HistoryActions 兜底 toast; chat 缺失时保守隐藏防群会话误入
  if (chat !== undefined && chat.type === ChatType.Private) {
    items.push({ type: 'startsecret', icon: SYM_LOCK, label: labelResolver('start_secret_chat', '开始密聊'), danger: false });
  }
  // 游戏消息三件套 (38-4b, tdesktop HistoryMenu: Open game / Share game / Copy game link;
  // 与 MessageRowMenus 右键菜单 :346-356 同步): 打开走 HistoryActions → contextOpenGame
  // (B8 确认链 → TGEvent.WebAppOpen, 深链构造 viaBotId 兜底 fromId → getUser → t.me/<bot>?game=),
  // 分享走既有 ShareGamePanel 链路 (38-3, inputMessageGame 发送), 复制游戏链接走系统剪贴板
  // (受保护内容会话不提供链接, 与复制消息链接同门控; 动作 HistoryActions → contextCopyGameLink)
  if (msg.mediaType === MessageType.Game) {
    items.push({ type: 'opengame', icon: '▶', label: labelResolver('open_game', '打开游戏'), danger: false });
    items.push({ type: 'sharegame', icon: '🎮', label: labelResolver('share_game', '分享游戏'), danger: false });
    if (chat === undefined || !chat.hasProtectedContent) {
      items.push({ type: 'copygamelink', icon: '🔗', label: labelResolver('copy_game_link', '复制游戏链接'), danger: false });
    }
  }
  // 保存消息 (转发到 Saved Messages); 24-2: 收藏夹内隐藏 + can_be_saved 门控
  // (受保护内容会话隐藏, 消息级 can_be_saved 注入位见 canSaveToSavedMessages)
  if (canSaveToSavedMessages(msg, chat, msgCanBeSaved)) {
    items.push({ type: 'save', icon: SYM_BOOKMARK, label: labelResolver('save', '保存'), danger: false });
  }
  // R6-2: 媒体导出到用户可见位置 (鸿蒙零权限链) — 保存到相册 (Photo/Video, 系统弹窗确认
  // 后入库) + 另存为… (任意媒体文件, 系统保存框自选位置)。未下载时动作侧先 p16 下载。
  // 图标: 🖼/⬇ 无 sys.symbol 等价物, 保留文本图标 (同 ❝/⧉ 惯例)
  if (canSaveToGallery(msg)) {
    items.push({ type: 'savegallery', icon: '🖼', label: labelResolver('menu_save_gallery', '保存到相册'), danger: false });
  }
  if (hasExportableMedia(msg)) {
    items.push({ type: 'saveas', icon: '⬇', label: labelResolver('menu_save_as', '另存为…'), danger: false });
  }
  // 标签 (F35 24-A24-01, 已收藏消息标签管理入口): 仅收藏夹会话显示 — 弹 SavedTagsPicker
  // 对当前消息选择已有标签/新建标签 (打标 = addMessageReaction, 命名 = setSavedMessagesTagLabel,
  // 与转发入收藏后打标同链路, messageIds=[msg.id]); 动作经 HistoryActions 'tag' 路由
  if (canTagSavedMessage(msg)) {
    // 图标: 🏷 标签 无 sys.symbol 等价物, 保留文本图标
    items.push({ type: 'tag', icon: '🏷', label: labelResolver('tag_label', '标签'), danger: false });
  }
  // 保存 GIF (收藏到 GIF 收藏库; 仅 GIF 动画消息且有 TDLib 文件引用 —
  // addSavedAnimation (tl:14568) 以 inputFileId 引用动画文件, 封装见 TDLibService.ets:1968)
  if (msg.stickerFormat === 'gif' && msg.mediaFileRef !== undefined && msg.mediaFileRef.tdFileId > 0) {
    items.push({ type: 'savegif', icon: SYM_STAR, label: labelResolver('msgmenu_save_gif', '保存 GIF'), danger: false });
  }
  // 编辑 (仅自己发的文本或媒体 caption 非空, tdesktop 两者皆可; 14-1 G1: 纯媒体消息
  // (无文本无 caption) 在 canEditMedia 授权 (messageProperties.can_edit_media) 下同样显示 —
  // 点击进入既有编辑态复用 caption 链路 (补 caption; 替换媒体为 History.replaceMedia 联动分支);
  // F10 A03-02: 媒体 caption 分支并入 tdFileId 守卫 (canEditMediaCaption) — 引用缺失/已清理
  // (列表未缓存 mediaFileRef) 时保存必失败 (editMessageMedia 需原文件 inputFileId), 入口一并隐藏;
  // PC_15-9: 聊天明确禁止发消息 (只读会话 canSendMessages=false) 时隐藏, 会话数据缺失时保守显示;
  // R13 03-6: canBeEdited 预判 — 服务端判定不可编辑 (编辑时限已过等) 时隐藏编辑项,
  // undefined (查询未返回) 保守放行, 防菜单打开瞬间编辑项闪烁)
  if (msg.isOutgoing && canBeEdited !== false
    && (msg.text.length > 0 || canEditMediaCaption(msg)
      || (isReplaceableMedia(msg) && canEditMedia === true))
    && (chat === undefined || chat.canSendMessages)) {
    items.push({ type: 'edit', icon: SYM_EDIT, label: labelResolver('edit', '编辑'), danger: false });
  }
  // 谁已读 (仅出站消息, tdesktop WhoReadThisMessage)
  if (msg.isOutgoing) {
    items.push({ type: 'readers', icon: SYM_EYE, label: labelResolver('readers', '谁已读'), danger: false });
  }
  // 置顶 (secret chat 不提供置顶; 无 can_pin_messages 权限的会话 (如群/频道普通成员) 隐藏置顶,
  // 权限位由 F02a 映射填充; chat 缺失时保守显示)
  if (chat === undefined || (chat.type !== ChatType.Secret && chat.canPinMessages)) {
    items.push({ type: 'pin', icon: SYM_PIN, label: msg.isPinned ? labelResolver('unpin', '取消置顶') : labelResolver('pin', '置顶'), danger: false });
  }
  // 语音/视频消息转文字 (09-3: recognizeSpeech 对 VoiceNote/VideoNote 通用 —
  // TDLib can_recognize_message_speech 两者都放行, 见 MessagesManager.cpp;
  // 视频消息转录为 Premium 能力, 服务端拒绝时 HistoryActions 弹 Premium 引导;
  // 识别中/已有文本时显示对应状态, 点击重新识别)
  if (msg.mediaType === MessageType.Voice
    || (msg.mediaType === MessageType.Video && msg.stickerFormat === 'videonote')) {
    let label: string = labelResolver('speech_transcribe', '转文字');
    if (msg.speechState === 'pending') {
      label = labelResolver('speech_recognizing', '识别中…');
    } else if (msg.speechState === 'text') {
      label = labelResolver('speech_re_recognize', '重新识别');
    } else if (msg.speechState === 'error') {
      label = labelResolver('speech_retry', '转文字(重试)');
    }
    // 图标: PCSymbols 无专门"语音转文字"符号 (transcript/waveform 未收录),
    // 取扬声器波形符号 speaker_wave_2 表达语音语义 (该符号另用于音量, 此处复用无歧义)
    items.push({ type: 'speech', icon: SYM_SPEAKER_WAVE, label: label, danger: false });
  }
  // 举报 (仅他人消息, tdesktop 对照 report_messages_box)
  if (!msg.isOutgoing) {
    items.push({ type: 'report', icon: SYM_EXCLAMATION, label: labelResolver('report', '举报'), danger: true });
  }
  // 删除 (非出站消息需 can_delete_messages 权限 (群/频道普通成员不可删他人消息, F02a 映射),
  // 出站消息始终可删; chat 缺失时保守显示)
  if (chat === undefined || msg.isOutgoing || chat.canDeleteMessages) {
    items.push({ type: 'delete', icon: SYM_TRASH, label: labelResolver('delete', '删除'), danger: true });
  }
  // 发送失败: 重发 (tdesktop: 点击红圈重发)
  if (msg.status === MessageStatus.Failed) {
    items.push({ type: 'resend', icon: SYM_REFRESH, label: labelResolver('resend', '重发'), danger: false });
  }
  // 复制消息链接 (仅群/频道公开会话可生成链接, 私聊隐藏; 受保护内容会话不提供链接 (tdesktop 同);
  // 游戏消息排除 — 游戏专属「复制游戏链接」项 (38-4b) 已覆盖, 与 MessageRowMenus 右键菜单 :404 同步;
  // 条件与 MessageRow 右键菜单同步)
  if (!isPrivateChat(msg.dialogId) && msg.mediaType !== MessageType.Game
    && (msg.isMedia || msg.text.length > 0) && (chat === undefined || !chat.hasProtectedContent)) {
    items.push({ type: 'copylink', icon: SYM_LINK, label: labelResolver('copy_link', '复制链接'), danger: false });
  }
  // 9D: 系统分享 (ohos.want.action.sendData → 系统分享面板, 分享文本/链接到其他应用)
  if (msg.text.length > 0 || msg.isMedia) {
    items.push({ type: 'share', icon: SYM_PAPERPLANE, label: labelResolver('share', '分享'), danger: false });
  }
  return items;
}

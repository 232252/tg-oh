// 数据模型 - 对应源码 MessageObject.java, TLRPC.java, UserObject.java, ChatObject.java
// 1:1 复刻 Android Telegram 数据结构
// FIX-42a-4c: 展示文案经 rs() 解析 (key 缺失回退中文字面量; 供 UI 层 format* 函数使用)
import { rs } from '../service/ResText';

// ==================== 枚举 ====================

export enum MessageType {
  Text = 0,
  Photo = 1,
  Video = 2,
  Audio = 3,
  Voice = 4,
  Document = 5,
  Sticker = 6,
  AnimatedSticker = 7,
  Location = 8,
  Contact = 9,
  Poll = 10,
  Quiz = 11,
  Game = 12,
  Invoice = 13,
  WebPage = 14,
  Service = 15,
  Call = 16,
  VideoCall = 17,
  MissedCall = 18,
  ChatChange = 19,
  PhoneCall = 20,
  /** 已拒接 (messageCall.discard_reason=callDiscardReasonDeclined, tl:5203; mapper content/Other.ets:372-409
   *  messageCall 分支已产生"已拒接"文案) */
  DeclinedCall = 21,
}

export enum MessageStatus {
  Sending = 0,
  Sent = 1,
  /** 已送达 — TDLib 无此中间态, 全仓无生产者; 仅 TGBubbleStatusRow.ets:24 防御性读取
   *  (Sent || Delivered → '✓') 兼容旧数据, 故枚举值保留 (R52 F005) */
  Delivered = 2,
  Read = 3,
  Failed = 4,
}

// R55 refactor: 枚举值改为字符串, 与 TDLib ChatType @type 1:1 对齐 (td_api.tl ChatType 类型)。
//  TDLib 中 Channel 是 Supergroup 的子类型 (supergroup.is_channel=true 区分广播频道),
//  不是独立 ChatType — 原 Channel/Broadcast 枚举值错误, 已移除; 原 Group 重命名为 BasicGroup
//  对齐 TDLib chatTypeBasicGroup; 原 SavedMessages/Bot 死枚举 (24-4 / R52 F005 已注释) 不再恢复。
//  影响面: 全仓所有 ChatType.X === <number> 比较失效, 由后续编译校验批量修复 (本任务仅改本文件)。
export enum ChatType {
  /** td_api.tl: chatTypePrivate — 一对一私聊 (含 bot/自身/收藏夹会话) */
  Private = 'chatTypePrivate',
  /** td_api.tl: chatTypeSecret — 密聊 (端到端加密) */
  Secret = 'chatTypeSecret',
  /** td_api.tl: chatTypeBasicGroup — 普通群 (成员上限 200, 无管理员/历史完整度等高级特性) */
  BasicGroup = 'chatTypeBasicGroup',
  /** td_api.tl: chatTypeSupergroup — 超级群/频道 (is_channel 区分: false=超级群, true=广播频道) */
  Supergroup = 'chatTypeSupergroup',
}

export enum CallType {
  Incoming = 0,
  Outgoing = 1,
  Missed = 2,
  IncomingVideo = 3,
  OutgoingVideo = 4,
  MissedVideo = 5,
}

// R55 refactor: 枚举值改为字符串, 与 TDLib UserStatus @type 1:1 对齐 (td_api.tl UserStatus 类型)。
//  影响面: 全仓所有 UserStatus.X === <number> 比较失效, 由后续编译校验批量修复 (本任务仅改本文件)。
//  formatLastSeen 内 switch case 仍以枚举常量书写, 自动随枚举值字符串化生效, 无需改动。
export enum UserStatus {
  /** td_api.tl: userStatusEmpty — 状态未知 (bot/未上线用户等) */
  Empty = 'userStatusEmpty',
  /** td_api.tl: userStatusOnline — 在线 (含 expires_in 倒计时, 由 updateUserStatus 驱动翻转) */
  Online = 'userStatusOnline',
  /** td_api.tl: userStatusOffline — 离线 (含 was_online 时间戳, 用于"最后上线"格式化) */
  Offline = 'userStatusOffline',
  /** td_api.tl: userStatusRecently — 最近上线 (隐私模糊化, 服务端不暴露精确时间) */
  Recently = 'userStatusRecently',
  /** td_api.tl: userStatusLastWeek — 一周内上线 (隐私模糊化) */
  LastWeek = 'userStatusLastWeek',
  /** td_api.tl: userStatusLastMonth — 一月内上线 (隐私模糊化) */
  LastMonth = 'userStatusLastMonth',
}

export enum DialogFolderType {
  All = 0,
  Unread = 1,
  Private = 2,
  Group = 3,
  Channel = 4,
  Bot = 5,
  Custom = 6,
}

// ==================== 实体接口 ====================

/** 状态表情 (user.emoji_status / chat.emoji_status, td_api.tl:2340 emojiStatus type + expiration_date)。
 *  字段为 null/缺省 表示无状态表情 (默认显示 Telegram Premium 徽章, tl:2370 注释)。
 *  本仓库 TDLib 版本 EmojiStatusType 仅两种变体 (tl:2325/2334):
 *    emojiStatusTypeCustomEmoji custom_emoji_id:int64        → 普通自定义表情
 *    emojiStatusTypeUpgradedGift (upgraded_gift_id/gift_title/gift_name/
 *      model_custom_emoji_id/symbol_custom_emoji_id/backdrop_colors) → 升级礼物状态
 *  expiration_date 到期后应清除展示 (PC registerAutomaticClear 等价, 见 30-profile.md §1)。 */
export interface TGEmojiStatus {
  /** EmojiStatusType 变体名 ('emojiStatusTypeCustomEmoji' / 'emojiStatusTypeUpgradedGift') */
  type: string;
  /** 自定义表情 ID (type=emojiStatusTypeCustomEmoji 时; 渲染动画贴纸用, 同 TGEmojiLoader 的 customEmojiId) */
  customEmojiId: string;
  /** 到期时间 (Unix 秒, 0=永不过期) */
  expirationDate: number;
}

export interface TGUser {
  id: number;
  firstName: string;
  lastName: string;
  username: string;
  phone: string;
  photoUrl: string;
  photoBigUrl: string;
  status: UserStatus;
  lastSeen: number;
  isOnline: boolean;
  isBot: boolean;
  isVerified: boolean;
  isPremium: boolean;
  isContact: boolean;
  isMutualContact: boolean;
  isDeleted: boolean;
  isSelf: boolean;
  isSupport: boolean;
  bio: string;
  restrictionReason: string;
  /** 视频头像标志 (user.profile_photo.has_animation, tl:754; 动画文件经 getUserProfilePhotos) */
  hasVideoAvatar: boolean;
  /** 状态表情 (user.emoji_status, tl:2385; null/缺省=无, 显示默认 Premium 徽章; 可选字段, 未映射处为 undefined) */
  emojiStatus?: TGEmojiStatus;
}

export interface TGChat {
  id: number;
  title: string;
  username: string;
  photoUrl: string;
  photoBigUrl: string;
  participantsCount: number;
  type: ChatType;
  isChannel: boolean;
  isBroadcast: boolean;
  isSupergroup: boolean;
  isGroup: boolean;
  isVerified: boolean;
  isCreator: boolean;
  isLeft: boolean;
  isKicked: boolean;
  description: string;
  inviteLink: string;
  canSendMessages: boolean;
  canSendMedia: boolean;
  canSendStickers: boolean;
  canSendPolls: boolean;
  canEdit: boolean;
  canDelete: boolean;
  canBanUsers: boolean;
  canInviteUsers: boolean;
  canPinMessages: boolean;
  /** 禁转发保护 (chat.has_protected_content, tl:3596; 防截图/转发提示用) */
  hasProtectedContent: boolean;
  /** 当前用户可否删除他人消息 (chat.my_chat_member_status 解析, tl:1318/1257; 仅创建者/管理员/受限成员为 true) */
  canDeleteMessages: boolean;
  /** 我可管理视频通话 (chatMemberStatusAdministrator.rights.can_manage_video_chats 解析,
   *  tl:1318/1257; 会话头部"开始语音聊天"入口门控, R15-37g; 创建者恒 true) */
  canManageVideoChats: boolean;
  canChangeInfo: boolean;
  canAddAdmins: boolean;
  memberCount: number;
  /** 群在线成员数 (updateChatOnlineMemberCount 驱动, 0=未知) */
  onlineMemberCount: number;
  /** 慢速模式延时 (秒, 0=关闭; TDLib supergroupFullInfo.slow_mode_delay, tl:2774) */
  slowModeDelay: number;
  /** 消息自动删除时间 (秒, 0=关闭; TDLib chat.message_auto_delete_time) */
  messageAutoDeleteTime: number;
  restrictionReason: string;
  /** 状态表情 (chat.emoji_status, tl:3596; null/缺省=无; 可选字段, 未映射处为 undefined) */
  emojiStatus?: TGEmojiStatus;
}

/**
 * 会话操作条 (R31-21-5: 对话内「添加到联系人」状态条)。
 *  TDLib 概念 = chat.action_bar / updateChatActionBar (td_api.tl:3634-3659 / 10420-10421),
 *  即 tdesktop PeerBarSetting 的本版本映射 (老 MTProto peer_bar_settings 在 TDLib 已抽象为
 *  ChatActionBar 各具体类型); type 与 ChatActionBar 具体类型 @type 同名:
 *  chatActionBarAddContact(非联系人可添加) / chatActionBarSharePhoneNumber(互相关注可共享手机号) /
 *  chatActionBarReportAddBlock(可举报/拉黑/添加) / chatActionBarReportSpam(群/频道可举报) /
 *  chatActionBarInviteMembers(新群可邀请) / chatActionBarJoinRequest(入群申请待办)。
 *  undefined = 无状态条 (updateChatActionBar 载荷 action_bar 为 null 时)。
 */
export interface TGChatActionBar {
  /** ChatActionBar 具体类型 @type (chatActionBarAddContact 等) */
  type: string;
  /** ReportSpam/ReportAddBlock: 会话曾被自动归档、可移回主列表 */
  canUnarchive: boolean;
  /** JoinRequest: 申请加入的会话标题 (td_api.tl:3659) */
  title: string;
  /** JoinRequest: 是否频道 (其余为群组) */
  isChannel: boolean;
  /** JoinRequest: 申请时间 (Unix 秒) */
  requestDate: number;
}

export interface TGMessageEntity {
  type: string;      // 'bold', 'italic', 'code', 'pre', 'text_link', 'mention', 'text_mention', 'hashtag', 'url', 'bot_command', 'email', 'phone_number', 'cashtag', 'underline', 'strikethrough', 'spoiler', 'blockquote', 'expandable_blockquote', 'custom_emoji', 'media_timestamp'
  offset: number;
  length: number;
  url: string;
  language: string;
  userId: number;
  /** custom_emoji 的贴纸 ID (customEmojiId, 用于查找动画贴纸数据) */
  customEmojiStickerId: string;
  /** media_timestamp 实体的秒数 (tl:5701 textEntityTypeMediaTimestamp; 06-3 视频章节跳章数据,
   *  非 media_timestamp 实体恒 0。原映射仅落类型名丢数值, R29-FIX-A4 补齐) */
  mediaTimestamp: number;
}

export interface TGReaction {
  emoji: string;
  count: number;
  chosen: boolean;
  isCustom: boolean;
  customEmojiId: string;
}

export interface TGReplyInfo {
  /** 预留: 被回复源消息 id (HistoryReply.fill 等构造点写入, 当前无读取方 —
   *  后续"引用条点击直达源消息"接线后消费) */
  msgId: number;
  /** 预留: 被回复源消息发送者 user_id (当前无读取方 — 后续来源类型图标用) */
  userId: number;
  userName: string;
  text: string;
  /** R63 N-1: 被回复源消息媒体类型 — 回复条媒体类型图标/缩略图渲染消费 (TGSenderBlock) */
  mediaType: MessageType;
  /** R63 N-1: 源消息内嵌微缩图 data URI (minithumbnail, Photo/Video 有; 空=回退类型图标)。
   *  同步可得 (fill 时随源消息就绪), 无需下载链 — 28×28 回复条小图即官方通知栏同款用法 */
  thumbUri?: string;
}

/** 内联键盘按钮 (replyMarkupInlineKeyboard) */
export interface TGKeyboardButton {
  text: string;
  kind: string;   // 'callback' | 'callback_pwd' | 'url' | 'login' | 'switch' | 'other'
  data: string;   // callback_data(base64) 或 url
  /** R31 23-4: LoginUrl 按钮唯一标识 (inlineKeyboardButtonTypeLoginUrl.id, tl:3743;
   *   getLoginUrlInfo 需 button_id 参数; 普通按钮不设) */
  id?: number;
}

/** 内联键盘 (bot 消息底部按钮组) */
export interface TGReplyMarkup {
  rows: TGKeyboardButton[][];
  /** R11 收尾 (REG-23 P0): 键盘类型 — 'keyboard'=回复键盘 / 'forceReply'=强制回复 (rows 为空) */
  kind?: string;
  /** forceReply 输入区占位文案 (replyMarkupForceReply.input_field_placeholder, td_api.h:27970) */
  placeholder?: string;
  /** R52 X17: 回复键盘 one_time 旗标 (replyMarkupShowKeyboard.one_time, td_api.h:27988) —
   *  true=键盘使用一次后须随消息附 replyMarkupRemoveKeyboard 清除 (KeyboardButtonHandler
   *  text 分支按此分支附清除载荷); 非 showKeyboard 不设 */
  oneTime?: boolean;
  /** R52 X17: 回复键盘 is_persistent 旗标 (replyMarkupShowKeyboard.is_persistent, td_api.h:27988) —
   *  true=常驻键盘 (用户不可主动隐藏, 按钮点击后保持); 非 showKeyboard 不设 */
  isPersistent?: boolean;
  /** R52 X17: 回复键盘 resize_keyboard 旗标 (replyMarkupShowKeyboard.resize_keyboard, td_api.h:27988) —
   *  true=键盘按按钮行自适应收窄; 非 showKeyboard 不设 */
  resize?: boolean;
  /** R52 X17: 回复键盘输入区占位文案 (replyMarkupShowKeyboard.input_field_placeholder,
   *  td_api.h:27988; 区别于 placeholder — 后者为 forceReply 专用) */
  inputPlaceholder?: string;
}

/** 链接预览 (messageText.web_page / link_preview)。 */
export interface TGWebPage {
  url: string;           // 原始链接
  displayUrl: string;    // 展示用链接
  siteName: string;      // 站点名 (Twitter/YouTube/Instagram...)
  title: string;         // 标题
  description: string;   // 描述
  thumbFileId: number;   // 缩略图 file.id (0=无图)
  thumbPath: string;     // 缩略图本地路径 (分级下载后填充)
  /** 作者 (link_preview.author, 空=无) */
  author?: string;
  /** Instant View 版本 (>0 表示支持 Instant View) */
  instantViewVersion?: number;
  /** minithumbnail base64 数据 (空=无; 缩略图下载前占位) */
  minithumb?: string;
  /** 预览媒体尺寸是否可变化 (link_preview.has_large_media, tl:4496; 缺省 false) */
  hasLargeMedia?: boolean;
  /** linkPreviewType 名 (tl:4318-4479, 如 linkPreviewTypeVideo/linkPreviewTypeAudio;
   *  R29-17-3 分型渲染: 视频徽章/媒体形态判定用; 旧版 webPage 对象无 type 字段 → 空串) */
  type?: string;
}

/** Inline bot 结果项 (发送只需 id=result_id, 预览用 thumbFileId) */
export interface InlineBotItem {
  type: string;          // 'article'|'photo'|'sticker'|'animation'|'document'|...
  id: string;            // result_id, 原样保留 (不 Number())
  title: string;
  description: string;
  thumbFileId: number;   // 内嵌对象 thumbnail.file.id (0=无缩略图)
  thumbUrl: string;      // article 等 URL 缩略图 (可空)
  thumbPath: string;     // 缩略图本地路径 (MediaStore 下载后回填, 空=未就绪)
}

/** Inline bot 查询响应视图 (queryId 为 string, int64 精度约束) */
export interface InlineQueryResultsView {
  queryId: string;       // String(inline_query_id), 原样回传 sendInlineQueryResultMessage
  buttonText: string;    // 浮层顶部可选按钮文案 (MVP 仅展示)
  items: InlineBotItem[];
  nextOffset: string;    // 分页游标, 空串=无更多
}

export interface TGForwardInfo {
  fromId: number;
  fromName: string;
  fromChatTitle: string;
  date: number;
  channelPost: string;
  forwardedMessageId: number;
  isImported: boolean;
  /** 转发来源用户 id (messageOriginUser.sender_user_id; 供异步 getUser 回填 fromName) */
  fromUserId?: number;
  /** 转发来源聊天 id (messageOriginChat.sender_chat_id / messageOriginChannel.chat_id) */
  fromChatId?: number;
  /** 频道帖子作者签名 (messageOriginChannel.author_signature, 与聊天标题区分存储) */
  signature?: string;
}

/** 老虎机五贴纸之一 (diceStickersSlotMachine{background,lever,left_reel,center_reel,right_reel},
 *  tl:7271): 每部件在 initial_state(滚动)/final_state(结果) 各一动画贴纸 (sticker 对象内嵌 sticker:file) */
export interface TGDiceSlotPart {
  /** 滚动动画贴纸本地路径 (initial_state 部件; 未下载=空串) */
  initialPath: string;
  /** 滚动动画贴纸 TDLib file.id (下载用; 0=无) */
  initialFileId: number;
  /** 结果动画贴纸本地路径 (final_state 部件; 未下载=空串) */
  finalPath: string;
  /** 结果动画贴纸 TDLib file.id (下载用; 0=无) */
  finalFileId: number;
}

/** 骰子/彩蛋表情数据 (messageDice tl:5157 / messageStakeDice tl:5158)。
 *  TDLib 已内嵌完整 DiceStickers: initial_state=滚动动画贴纸, final_state=结果动画贴纸。
 *  DiceStickers 两变体: diceStickersRegular{sticker} (tl:7263) / diceStickersSlotMachine
 *  {background,lever,left_reel,center_reel,right_reel} (tl:7271)。
 *  两个动画的本地路径随 payload 下发; 未下载时为空串, 下载链路: UI 按 initialFileId/finalFileId
 *  经 MediaStore.download 取文件 (同时 mediaFileRef.tdFileId=滚动动画, thumbFileId=结果动画 兼容旧约定)。
 *  R18B 38-5: 老虎机完整五贴纸 (slotMachine=true 时 slotXxx 就绪, DiceBubble 组合渲染);
 *  stake dice 附押注/奖金金额 (nanoTON)。 */
export interface TGDice {
  /** 骰子点数 (0=仍在滚动/结果未出, 1-6=结果) */
  value: number;
  /** 骰子 emoji (🎲🎯🎳🎰🎡🏀⚽🎰 等, 标识骰子种类; stake dice 无 emoji 字段, 映射层填 🎰) */
  emoji: string;
  /** 滚动动画贴纸本地路径 (initial_state.sticker.sticker.local.path; 未下载=空串) */
  initialState: string;
  /** 结果动画贴纸本地路径 (final_state.sticker.sticker.local.path; 未下载=空串) */
  finalState: string;
  /** 结果动画中"中奖"定格帧号 (success_animation_frame_number, 结果定格展示用) */
  successFrame: number;
  /** 滚动动画贴纸 TDLib file.id (下载用: MediaStore.download(fileId); 0=无; 可选: 未填充时按路径兜底) */
  initialFileId?: number;
  /** 结果动画贴纸 TDLib file.id (下载用; 0=无; 可选) */
  finalFileId?: number;
  /** 老虎机五贴纸动画 (DiceStickers 变体为 diceStickersSlotMachine 时置 true; 部件缺失时降级单贴纸渲染) */
  slotMachine?: boolean;
  /** 老虎机背景贴纸 (机身) */
  slotBackground?: TGDiceSlotPart;
  /** 老虎机拉杆贴纸 (右上角) */
  slotLever?: TGDiceSlotPart;
  /** 老虎机左转轮贴纸 */
  slotLeft?: TGDiceSlotPart;
  /** 老虎机中转轮贴纸 */
  slotCenter?: TGDiceSlotPart;
  /** 老虎机右转轮贴纸 */
  slotRight?: TGDiceSlotPart;
  /** stake dice: 押注金额 (stake_gram_amount, nanoTON; 1 TON=1e9; 0/缺省=非 stake) */
  stakeAmount?: number;
  /** stake dice: 奖金金额 (prize_gram_amount, nanoTON; 0/缺省=未出奖) */
  prizeAmount?: number;
}

/** stake dice 全局状态 (getStakeDiceState 返回 tl:52512 / updateStakeDiceState 推送 tl:38711;
 *  stakeDiceState tl:30718)。金额单位 nanoTON (1 TON=1e9)。 */
export interface TGStakeDiceState {
  /** 当前状态哈希 (发送 inputMessageStakeDice 时必须透传, 过期后 TDLib 报错需重拉) */
  stateHash: string;
  /** 当前默认押注金额 (nanoTON) */
  stakeGramAmount: number;
  /** 建议押注金额列表 (nanoTON; UI 金额选择器用) */
  suggestedStakeGramAmounts: number[];
  /** 当前连胜数 */
  currentStreak: number;
  /** 各点数赔率 (千分比数组, 下标=点数-1) */
  prizePerMille: number[];
  /** 连胜加赔 (千分比) */
  streakPrizePerMille: number;
}

/** 服务消息文本模板段 (R49 F90): key 非空=渲染时按当前语言 rs() 取词 (literal 为资源缺失
 *  回退字面量, 与 rs 回退语义一致; args 为 %1$s/%1$d 格式参数); key 空串=字面量段 (拼接
 *  服务端数据, 如话题名/管理员评论)。mapper 烘入到达时文本的同时保存模板到 msg.serviceText,
 *  渲染路径 (serviceText/通话状态) 按当前语言重取词 — 语言切换后历史区不滞留旧语言 (R48 B20-1) */
export interface TGServiceTextSeg {
  key: string;
  literal: string;
  args: Array<string | number>;
}

/**
 * 消息 (TDLib message, td_api.h:18430) — 历史区/消息气泡共用快照。
 *
 * R55 refactor: 从 interface 改为 @ObservedV2 class, 关键 UI 显示字段加 @Trace 实现
 *  字段级精确刷新 (消息状态/已读回执/反应/编辑标记等高频变化字段独立刷新, 避免
 *  整体对象替换触发全量重绘; ArkUI V2 状态管理规范 docs/ARKUI_API_USAGE.md §3)。
 *  内部缓存/基本不变字段 (groupedId/fromId/dialogId/mediaFileRef 等) 不加 @Trace。
 *  实例化方式: 必须用 new TGMessage() (ArkTS class 不支持对象字面量赋值;
 *  工厂函数 createDefaultMessage/createBlankMessage 已同步改造, 其他构造点由后续
 *  编译校验修复)。注: @ObservedV2/@Trace 为 ArkUI 内置装饰器, 无需 import。 */
@ObservedV2
export class TGMessage {
  @Trace id: number = 0;
  // R55: dialogId/messageThreadId 基本不变 (消息所属会话/线程), 不加 @Trace。
  dialogId: number = 0;
  /** 论坛话题消息线程 id (TDLib message.message_thread_id, 非论坛会话为 0) */
  messageThreadId: number = 0;
  /** 已保存消息子区 id (TDLib message.topic_id.messageTopicSavedMessages.saved_messages_topic_id,
   *  td_api.h:21695-21710; 非收藏夹会话/未归属为 undefined)。域24 子区视图过滤维度 —
   *  mapper/Media.ets tdMessageToTGMessage 已解析该变体, History.enrichSavedTopicId 兜底双保险。
   *  R55: 子区 id 基本不变, 不加 @Trace。 */
  savedMessagesTopicId?: number;
  /** 是否可保存到收藏夹 (TDLib message.can_be_saved, td_api.h:18436; 受保护/付费内容恒 false)。
   *  24-2: 可选字段, 旧构造点不填 = 未知, 菜单侧 undefined 保守显示 (canSaveToSavedMessages);
   *  mapper 从 TDLib 载荷解析 (Media.ets), 本地乐观消息默认不构造。
   *  R55: 菜单门控字段, 不加 @Trace。 */
  canBeSaved?: boolean;
  // R55: fromId 内部用 (UI 显示用 sender block 解析), 不加 @Trace。
  fromId: number = 0;
  @Trace text: string = '';
  @Trace date: number = 0;
  @Trace editDate: number = 0;
  @Trace isOutgoing: boolean = false;
  @Trace isRead: boolean = false;
  @Trace isEdited: boolean = false;
  @Trace isDeleted: boolean = false;
  @Trace isPinned: boolean = false;
  @Trace isMedia: boolean = false;
  @Trace replyToMsgId: number = 0;
  /** 回复源消息所属会话 (messageReplyToMessage.chat_id, 02-2/12-1 联动字段)。
   *  同会话回复 === dialogId; 跨会话回复指向异会话 (负值为群/频道 dialog-id, 原样保留);
   *  0=无回复。mapper/Media.ets:355-361 解析, 消费方约定 replyToChatId !== 0 且 != dialogId
   *  时按 replyToChatId 跨会话 getMessage / open + jumpToMessage (R52-F010: 负 id 群/频道
   *  同样跨会话, 旧 `> 0` 判据把负 id 当同会话处理, 全仓判据统一为 !== 0)。 */
  @Trace replyToChatId: number = 0;
  /** 引用块文本 (messageReplyToMessage.quote.textQuote.text.text; 空串=无引用块, 12-2)。
   *  mapper/Media.ets:345-354 解析; 消费方: 引用条渲染 + 跳转源消息后按偏移高亮该段。 */
  @Trace replyQuoteText: string = '';
  /** 引用文本在源消息文本中的偏移 (textQuote.position, UTF-16 code units; 0=无/未解析) */
  @Trace replyQuotePosition: number = 0;
  /** 故事消息引用 (messageStory, R12 收口: mapper 填 posterChatId/storyId/viaMention, 卡片补全其余) */
  @Trace storyRef: TGStoryMessageRef | undefined = undefined;
  /** 回复故事引用 (messageReplyToStory, R49 F07: 与 storyRef 分离 — storyRef 仅用于
   *  messageStory 真实故事消息; 本字段由 mapper/Media.ets 填 posterChatId/storyId,
   *  消费方为 TGSenderBlock 回复条「📱 Story」chip, 点击打开故事查看器) */
  @Trace replyStoryRef: TGStoryMessageRef | undefined = undefined;
  @Trace replyInfo: TGReplyInfo | undefined = undefined;
  @Trace fwdFrom: TGForwardInfo | undefined = undefined;
  @Trace mediaType: MessageType = MessageType.Text;
  @Trace mediaUrl: string = '';
  @Trace mediaCaption: string = '';
  @Trace mediaWidth: number = 0;
  @Trace mediaHeight: number = 0;
  @Trace mediaDuration: number = 0;
  @Trace mediaSize: number = 0;
  @Trace mediaFileName: string = '';
  @Trace mediaMimeType: string = '';
  /** 媒体 spoiler 标志 (messagePhoto/messageVideo/messageAnimation.has_spoiler; 缺省 false=非敏感媒体)。
   *  可选字段: 解析未落地前不构造, 读取用 ?? false。
   *  消费方: TGPhotoBubble/TGVideoBubble/AlbumBubble 遮罩揭示 + MediaViewer 查看器揭示 (M7) */
  mediaSpoiler?: boolean;
  /** 音乐标题 (messageAudio.audio.title; 空=无标题) */
  @Trace mediaTitle: string = '';
  /** 音乐歌手 (messageAudio.audio.performer; 空=无歌手) */
  @Trace mediaArtist: string = '';
  /** 音乐封面缩略图本地路径 (messageAudio.audio.album_cover_thumbnail 最大尺寸 local.path; 空=无封面) */
  @Trace mediaThumbPath: string = '';
  /** 位置纬度 (messageLocation/messageVenue.location.latitude; 可选: 非位置消息不构造) */
  mediaLatitude?: number;
  /** 位置经度 (messageLocation/messageVenue.location.longitude; 可选: 非位置消息不构造) */
  mediaLongitude?: number;
  /** 地点标题 (messageVenue.venue.title; 可选: 非地点消息不构造) */
  mediaVenueTitle?: string;
  /** 地点地址 (messageVenue.venue.address; 可选: 非地点消息不构造) */
  mediaVenueAddress?: string;
  /** 联系人 user_id (messageContact.contact.user_id; 可选: 非联系人消息不构造, 0=未注册用户) */
  mediaContactUserId?: number;
  /** 联系人手机号 (messageContact.contact.phone_number; 可选: 非联系人消息不构造) */
  mediaContactPhone?: string;
  /** 联系人 vCard (messageContact.contact.vcard; 可选: 非联系人消息不构造) */
  mediaContactVcard?: string;
  /** 是否实时位置共享消息 (messageLiveLocation; 可选: 非直播位置不构造) */
  isLiveLocation?: boolean;
  /** 直播位置可更新时长 (liveLocation.live_period, 相对消息发送日期, 秒; 0x7FFFFFFF=永久; 可选) */
  mediaLivePeriod?: number;
  /** 直播位置移动方向 (liveLocation.heading, 1-360; 0=未知; 可选) */
  mediaLiveHeading?: number;
  /** 直播位置下发时刻剩余可更新秒数快照 (messageLiveLocation.expires_in; 0=不再更新; 可选。
   *  过期判断 UI 层用 date + live_period - now 计算, 该快照仅供参考) */
  mediaLiveExpiresIn?: number;
  @Trace stickerEmoji: string = '';
  /** 大 emoji 消息 (messageBigEmoji): 无贴纸纯 emoji 文本, UI 按 140vp 大字号渲染 (M2) */
  @Trace isBigEmoji: boolean = false;
  @Trace views: number = 0;
  @Trace forwards: number = 0;
  @Trace replies: number = 0;
  @Trace ttl: number = 0;
  /** 逐条自毁时长 (message.self_destruct_type.messageSelfDestructTypeTimer.self_destruct_time, 秒;
   *  R34-FIX-O2 语音重发保留 self_destruct_type 的数据源)。可选字段: mapper/Media.ets 解析,
   *  旧构造点不填 = 无逐条自毁配置, 读取用 ?? 0。与 ttl (self_destruct_in 剩余时间, 未读恒 0,
   *  td_api.tl:3122) 互补: 失败重发用本字段还原完整自毁时长。 */
  mediaSelfDestructSecs?: number;
  @Trace status: MessageStatus = MessageStatus.Sent;
  @Trace entities: TGMessageEntity[] = [];
  /** 引用块折叠显示 (消息级汇总; 可选: 无折叠引用块不构造)。
   *  undefined=未标注, 渲染侧按实体类型 expandable_blockquote 兜底折叠显示。
   *  注: 当前 TDLib 1.8.66 的 textEntityTypeExpandableBlockQuote 无 is_collapsed 字段 (tl:5689),
   *  映射层不填充此字段, 恒走实体兜底; 字段保留供未来 schema 升级。 */
  @Trace quoteCollapsed?: boolean;
  @Trace reactions: TGReaction[] = [];
  /** 未读反应数 (15-1; message 顶层 unread_reactions 长度 / updateMessageUnreadReactions
   *  unread_reaction_count 回灌)。可选字段: 旧构造点不填 = 无未读, 读侧用 ?? 0。 */
  @Trace unreadReactionCount?: number;
  /** 消息是否含未读投票 (16-7 消息级; message 顶层 contains_unread_poll_votes td_api.tl:3109 /
   *  updateMessageContainsUnreadPollVotes.contains_unread_poll_votes 回灌)。
   *  可选字段: 旧构造点不填 = 无未读, 读侧用 ?? false (缺省不渲染 NEW 徽标)。 */
  @Trace containsUnreadPollVotes?: boolean;
  /** 消息是否含当前用户的未读提及 (message.contains_unread_mention, td_api.tl:3108; 本 schema
   *  无 contains_mention 字段, TDLib 仅下发未读提及语义 — 恰为通知所需: 非当前会话的新消息必为
   *  未读)。R49 F92 (B06-02): 静音会话 @提及放行通知的信号源。可选字段: 旧构造点不填 = 非提及,
   *  读侧用 ?? false。 */
  @Trace containsMention?: boolean;
  // R55: viaBotId 内部用 (UI 显示用其他字段), 不加 @Trace。
  viaBotId: number = 0;
  /** 游戏短名 (messageGame.game.short_name; 游戏 WebView 入口 https://t.me/<bot>?game=<short_name>)。
   *  可选字段: 部分内联字面量不构造此字段, 读取用 ?? '' */
  @Trace gameShortName?: string;
  // R55: groupedId 相册分组 id (内部用, UI 通过 attachPrev/Next 判定), 不加 @Trace。
  groupedId: number = 0;
  // R55: restrictionReason 限制文本 (罕见, UI 通过其他字段渲染), 不加 @Trace。
  restrictionReason: string = '';
  // R55: translationText 翻译文本 (按需展示, 翻译面板独立刷新), 不加 @Trace。
  translationText: string = '';
  // R55: factCheckText 事实核查文本 (按需展示), 不加 @Trace。
  factCheckText: string = '';
  /** 媒体文件的服务端引用 (下载用)。undefined 表示无媒体或引用未保存。
   *  R55: 内部缓存, 不加 @Trace。 */
  mediaFileRef: TGMediaFileRef | undefined = undefined;
  /** 媒体 caption 的富文本实体 (caption.entities; 与 text 消息 entities 同构, 空=无样式) */
  @Trace mediaEntities?: TGMessageEntity[];
  /** TDLib 缩略图 file.id (图片分级: 列表用缩略图, 查看器用原图) */
  @Trace thumbFileId: number = 0;
  /** minithumbnail data URI (base64 内嵌微型图, 缩略图下载完成前即时占位, tl:343; 空=无) */
  @Trace miniThumbUri: string = '';
  /** 语音消息波形 (voiceNote.waveform, 每个值 0-31, 空=无波形数据) */
  @Trace voiceWaveform: number[] = [];
  /** 语音识别状态: ''=未识别/无结果, 'pending'=识别中, 'text'=有文本, 'error'=失败 */
  @Trace speechState: string = '';
  /** 语音识别文本 (speechRecognitionResultText.text) */
  @Trace speechText: string = '';
  /** 服务端已听标记 (messageVoiceNote.is_listened tl:5120; 已播放过=true; 本地播放历史为补充) */
  @Trace voiceListened: boolean = false;
  /** 服务端已看标记 (messageVideoNote.is_viewed tl:5117; 至少一名接收者已查看; 密聊域联动,
   *  非密聊恒 false)。可选字段: 旧构造点不填 = 未映射, 读侧用 ?? false。 */
  videoNoteViewed?: boolean;
  /** 密聊视频消息保密标记 (messageVideoNote.is_secret tl:5117; 缩略图模糊 + 仅按住查看,
   *  与 spoiler 点击揭示语义不同)。可选字段: 读侧用 ?? false。 */
  videoNoteSecret?: boolean;
  /** 连续消息合并标记 (02-1): 与上一条消息同组 — 组内小圆角、无组首名字/头像。
   *  可选字段: 由数据层 History.rebuildAttachFlags 在每次扇出前成对写入, 渲染层只读;
   *  undefined=未计算, 读取用 ?? false (默认不合并)。 */
  @Trace attachPrev?: boolean;
  /** 连续消息合并标记 (02-1): 与下一条消息同组 — 组尾不显示头像/时间 (头像仅组首显示)。
   *  与 attachPrev 同源成对写入 (相邻两条成组时前条 attachNext=true 且后条 attachPrev=true)。 */
  @Trace attachNext?: boolean;
  /** 贴纸/动画格式: 'tgs' | 'webm' | 'webp' | 'gif' | '' (WebM 不再误交给 rlottie) */
  @Trace stickerFormat: string = '';
  /** 通话状态文案 (messageCall: 出站且 discard_reason=Missed → '已取消', 其余按 discard_reason 派生; 空=非通话消息) */
  @Trace callStatusText: string = '';
  /** 通话状态文案模板 key (R49 F90: 渲染时按当前语言重取词, 语言切换后不滞留旧语言 R48 B20-1;
   *  空=非通话/无模板; 资源缺失回退 = callStatusText 到达时烘入文本) */
  @Trace callStatusKey: string = '';
  /** 通话状态文案模板格式参数 (与 callStatusKey 配对; 当前各 key 无参数) */
  @Trace callStatusArgs: Array<string | number> = [];
  /** 服务消息动作类型 (messageService.action)。空串=非服务消息 */
  @Trace serviceAction: string = '';
  /** 服务消息涉及的目标用户 id (如被加/被踢的人) */
  @Trace serviceActors: number[] = [];
  /** 服务消息附加文本 (如群名/标题) */
  @Trace serviceTitle: string = '';
  /** 服务消息文本模板段 (R49 F90: 渲染时按当前语言重取词, 语言切换后历史区不滞留旧语言
   *  R48 B20-1; 空=非服务消息/无模板)。mapper 仍烘入到达时文本到 text (通知/复制/会话预览
   *  等非渲染路径兜底), 渲染路径经 resolveServiceText 按当前语言重取词 */
  @Trace serviceText: TGServiceTextSeg[] = [];
  /** 被置顶消息 id (messagePinMessage.message_id, int64; 0=非 pin 服务消息) */
  @Trace pinnedMessageId: number = 0;
  /** 群组通话 id (messageVideoChatStarted/Scheduled.group_call_id, td_api.h:19202/19184; 0=非群通话服务消息)。
   *  FIX-37c 服务消息点击加入的数据链: mapper 填充 → MessageRow.onGroupCallClick → HistoryPanel 打开 GroupCallPanel。
   *  注意: messageGroupCall 无 group_call_id 字段 (仅 unique_id), 加入需经 chat.video_chat 解析 (控制器负责), 该分支不填。 */
  @Trace groupCallId?: number;
  /** 群组通话预约时间 (messageVideoChatScheduled.start_date, unix 秒; 0=非定时)。面板倒计时展示 (37f) */
  @Trace groupCallScheduledDate?: number;
  /** 链接预览 (messageText.web_page)。undefined=无预览 */
  @Trace webPage: TGWebPage | undefined = undefined;
  /** 投票数据 (messagePoll)。undefined=非投票消息 */
  @Trace poll: TGPoll | undefined = undefined;
  /** 骰子/彩蛋表情数据 (messageDice)。null=非骰子消息。
   *  R52 F005: 与 poll/webPage/replyMarkup 的 undefined 风格不一致 — 构造点
   *  History.ets:3137/4343、MessageBubble.ets:298 及本工厂均填 null, UI 侧
   *  DiceBubble/MessageRowContent 已双检查兼容; 统一为 undefined 需同步改上述
   *  构造点 (跨文件轮), 本轮保持 null 不动。 */
  @Trace dice: TGDice | null = null;
  /** 内联键盘 (bot 消息 reply_markup)。undefined=无键盘 */
  @Trace replyMarkup: TGReplyMarkup | undefined = undefined;
}

/**
 * 媒体文件的服务端引用，下载链路: TDLib downloadFile + tdFileId (MediaStore/TDLibService)。
 * 自研 MTProto 分片下载已拆除 (FileTransferManager 类全仓已不存在, R52 F005 核实),
 * photoId/documentId 等 Android ImageLocation 遗留字段无任何读取方, 构造点恒填 0/空 —
 * 字段定义暂留 (删除需同步改 mapper content/{Video,Photo,Other,Audio,Document}.ets
 * 构造点字面量, 跨文件轮处理); 实际消费字段仅 size/tdFileId。
 */
export interface TGMediaFileRef {
  photoId: bigint;       // Android ImageLocation 遗留 (死字段, 无读取方)
  documentId: bigint;    // Android ImageLocation 遗留 (死字段, 无读取方)
  accessHash: bigint;    // Android ImageLocation 遗留 (死字段, 无读取方)
  fileReference: Uint8Array; // Android ImageLocation 遗留 (死字段, 无读取方)
  dcId: number;          // Android ImageLocation 遗留 (死字段, 无读取方)
  size: number;          // 已知总字节 (document.size / expected_size; 自动下载大小阈值用, History.ets:1520/1525)
  mimeType: string;      // document.mime_type；photo 固定 image/jpeg (死字段, 无读取方 — 删除需跨文件轮同步 mapper 构造点字面量)
  thumbSize: string;     // Android ImageLocation 遗留 (死字段, 无读取方)
  fileName: string;      // Android ImageLocation 遗留 (死字段, 无读取方)
  width: number;         // Android ImageLocation 遗留 (死字段, 无读取方)
  height: number;        // Android ImageLocation 遗留 (死字段, 无读取方)
  /** TDLib file.id (downloadFile 用)。>0 表示走 TDLib 下载体系, 全仓唯一实际消费字段 */
  tdFileId: number;
}

/** 会话可用消息发送者 (SendAs; chatMessageSender, tl:12048/12049) */
export interface ChatMessageSender {
  senderId: number;        // 正=用户 user_id / 负=频道 chat_id
  senderName: string;      // 显示名 (用户姓名/频道名)
  isChannel: boolean;      // messageSenderChat
  needsPremium: boolean;
}

/** 视频头像文件信息 (chatPhoto.small_animation/animation, tl:1019) */
export interface VideoAvatarInfo {
  fileId: number;
  length: number;
}

/**
 * 会话 (TDLib chat, td_api.h:1318) — 会话列表/历史面板共用快照。
 *
 * R55 refactor: 从 interface 改为 @ObservedV2 class, 关键 UI 显示字段加 @Trace 实现
 *  字段级精确刷新 (避免整体对象替换触发全量重绘; ArkUI V2 状态管理规范
 *  docs/ARKUI_API_USAGE.md §3 "arkts-new-observedV2-and-trace.md")。
 *  派生字段 (isChannel/isGroup, 由 chatType 派生) 不加 @Trace — 避免双源真相;
 *  未来可由 chatType getter 替代, 当前保留以兼容现有读取方 (跨文件轮处理)。
 *  实例化方式: 必须用 new TGDialog() (ArkTS class 不支持对象字面量赋值;
 *  工厂函数 createDefaultDialog 已同步改造, 其他构造点由后续编译校验修复)。
 *  注: @ObservedV2/@Trace 为 ArkUI 内置装饰器, 无需 import (同 ThemeManager.ets 范式)。 */
@ObservedV2
export class TGDialog {
  @Trace id: number = 0;
  @Trace title: string = '';
  @Trace photoUrl: string = '';
  @Trace lastMessage: string = '';
  @Trace lastMessageDate: number = 0;
  @Trace lastMessageFromId: number = 0;
  @Trace lastMessageFromName: string = '';
  @Trace unreadCount: number = 0;
  @Trace unreadMentionsCount: number = 0;
  @Trace unreadReactionsCount: number = 0;
  @Trace isPinned: boolean = false;
  @Trace isMuted: boolean = false;
  /** 静音剩余秒数 (chat.notification_settings.mute_for / updateChatNotificationSettings 回流;
   *  R23 FIX-30-3b: 供「取消静音」菜单展示剩余时长; 0=未静音, >=MUTE_FOREVER=永久) */
  @Trace muteFor: number = 0;
  /** 会话级「关闭@提及通知」显式值 (chatNotificationSettings.disable_mention_notifications;
   *  仅 useDefaultDisableMentionNotifications=false 时生效, 见其注释)。R49 F92 (B06-02) 消费:
   *  静音会话 @提及是否放行通知的会话级覆盖。可选字段: 未映射 = false。
   *  R55: 设置层字段, 非 UI 关键显示, 不加 @Trace (设置面板独立刷新)。 */
  disableMentionNotifications?: boolean;
  /** 会话级@提及通知是否沿用域默认 (chatNotificationSettings.use_default_disable_mention_notifications;
   *  true=域级 disable_mention_notifications 生效, 本端只认 Notifier 分域缓存; TDLib 侧合并语义
   *  见 MessagesManager.cpp is_dialog_mention_notifications_disabled)。可选字段: 未映射 = true (域默认)。
   *  R55: 设置层字段, 不加 @Trace。 */
  useDefaultDisableMentionNotifications?: boolean;
  // R55 refactor: isChannel/isGroup 由 chatType 派生 (Supergroup+is_channel=true → 频道;
  // BasicGroup → 普通群; Private → 私聊)。保留字段不加 @Trace 避免双源真相 (chatType 已 @Trace),
  // 未来由 getter 替代; 当前保留兼容现有读取方 (跨文件轮处理)。
  isChannel: boolean = false;
  isGroup: boolean = false;
  @Trace isVerified: boolean = false;
  @Trace isForum: boolean = false;
  @Trace isDraft: boolean = false;
  @Trace draft: string = '';
  /** 草稿回复引用 message_id (draftMessage.reply_to.inputMessageReplyToMessage, tl:13876;
   *  FIX-49-1b R20: 服务端草稿 reply_to 解析侧, 0=无回复引用) */
  @Trace draftReplyToId: number = 0;
  @Trace typingUsers: string[] = [];
  @Trace lastMessageMediaType: MessageType = MessageType.Text;
  @Trace lastMessageIsOutgoing: boolean = false;
  @Trace lastMessageIsRead: boolean = true;
  @Trace markAsUnread: boolean = false;
  // R55: folderId 基本不变 (文件夹归属), 不加 @Trace。
  folderId: number = 0;
  @Trace chatType: ChatType = ChatType.Private;
  /** F31 (R49): 密聊建立状态 (updateSecretChat 驱动, td_api.h:37367; state @type →
   *  'pending'|'ready'|'closed' 归一化)。'' = 非密聊/未知 — 会话行/密聊面板顶部状态条消费:
   *  pending 显示「正在建立密聊」, closed 显示「已关闭」, ready 为正常可用态不提示。 */
  @Trace secretChatState: string = '';
  // R55: 读指针/消息 id 内部游标, 不参与 UI 直接显示, 不加 @Trace。
  topMessageId: number = 0;
  readInboxMaxId: number = 0;
  readOutboxMaxId: number = 0;
  unreadReactions: number = 0;
  /** 置顶消息ID (TDLib getChatPinnedMessage 获取, tl:11421; HistoryPanel顶部横幅) */
  @Trace pinnedMessageId: number = 0;
  /** 待审批入群申请数 (updateChatPendingJoinRequests 驱动, tl:10450) */
  @Trace pendingJoinRequests: number = 0;
  /** 当前消息发送者 id (SendAs; 正=用户/负=频道; 0=默认) */
  @Trace messageSenderId: number = 0;
  /** 可用发送者列表 (getChatAvailableMessageSenders, 空=不可切换)。
   *  R55: 不常变, 不加 @Trace (切换面板独立刷新)。 */
  availableSenders: ChatMessageSender[] = [];
  /** TDLib 迁移附加: chat 派生出的用户信息。持有代价: 每行会话挂完整 TGUser 对象
   *  (R52 判定内存增量有限, 保持现状可接受); 仅 TDLib 数据源填充, 非 TDLib 路径不设。
   *  R55: 内部缓存, 不加 @Trace。 */
  __tdUser?: TGUser;
  /** TDLib 迁移附加: chat 派生出的群组信息。持有代价同上 (每行会话挂完整 TGChat 对象);
   *  仅 TDLib 数据源填充。R55: 内部缓存, 不加 @Trace。 */
  __tdChat?: TGChat;
  /** TDLib 迁移附加: 头像小图 file.id (下载后回填 photoUrl)。R55: 内部缓存, 不加 @Trace。 */
  __tdPhotoFileId?: number;
  /** TDLib chat.order (chatListMain 位置游标, 会话分页用) */
  @Trace tdOrder: string = '';
  /** 行签名缓存 (DialogsDataSource.update 预计算写入, keyGenerator O(1) 拼接 —
   *  键含签名 → 内容变键变 → 行重建, 修复"同键 onDataChange 不刷新" (B04 终核)。
   *  可选: 构造点可不填, ds.update 统一计算写入)。
   *  R55: 缓存字段, 不加 @Trace (Ds.update 计算写入, 非数据真相源)。 */
  sig?: string;
}

/** 通话记录条目 (31-5 记录页行模型; R29 FIX-A6 启用 — 由 searchCallMessages 返回的
 *  messageCall 消息派生, 与 tdesktop calls_box_controller 行模型同构) */
export interface TGCallLog {
  /** 通话消息 id (message.id; 行定位/续拉游标基准) */
  id: number;
  /** 通话对端 user id (回拨 peerId / 头像 seed; 解析链: Dialogs 缓存 __tdUser.id
   *  → getChat chatTypePrivate.user_id, 与 HistoryPanel.startCallBack 同款) */
  userId: number;
  /** 通话对端显示名 (缓存 title 或 getUser 拼接) */
  userName: string;
  /** 通话方向+结果 (CallType: Incoming/Outgoing/Missed + 视频变体; 由 is_outgoing
   *  + discard_reason + is_video 派生, 判定同 mapper content/Other.ets messageCall) */
  type: CallType;
  /** 通话消息日期 (unix 秒) */
  date: number;
  /** 通话时长 (秒; 未接通为 0) */
  duration: number;
  /** 视频通话 (messageCall.is_video) */
  isVideo: boolean;
  /** 未接通 (discard_reason=Missed/Declined; 红色未接仅呼入且非拒接, 细分在行内派生) */
  isReasonMissed: boolean;
  /** 通话所在会话 chat_id (行点击打开会话 / 记录行删除用; TDLib chat id ≠ user id) */
  chatId: number;
}

// ==================== 域37 语音聊天与直播: 群组通话模型 (R14-37b) ====================
// 结构对照 TDLib groupCall/groupCallParticipant/videoChat (td_api.h:11380/11569/40868)。
// 术语: 语音聊天与视频聊天同载体 (群组发起的 video chat), 频道发起的为直播 (RTMP)。

/** 群组通话参与者 (groupCallParticipant, td_api.h:11569) — 37c UI 网格/静音管理消费 */
export interface TGGcParticipant {
  /** 参与者 id: 正=用户 user_id / 负=频道 chat_id (messageSenderUser/Chat; 与 TDLibService
   *  messageSender 序列化约定一致, 参照 TDLibService.ets:1125) */
  participantId: number;
  /** 发送者类型 ('messageSenderUser' | 'messageSenderChat'; 渲染名解析与再序列化用) */
  senderType: string;
  /** 音频源标识 (audio_source_id; 媒体层 SSRC 关联/发言上报用) */
  audioSourceId: number;
  /** 是否本人 (is_current_user; 我的静音/举手/音量状态以本人条目为准) */
  isCurrentUser: boolean;
  /** 正在说话 (is_speaking; 由 updateGroupCallParticipant 驱动, UI 音浪/置顶排序) */
  isSpeaking: boolean;
  /** 是否举手 (is_hand_raised) */
  isHandRaised: boolean;
  /** 全员静音 (is_muted_for_all_users; 管理员全员静音/自静音都会落到此位) */
  isMutedForAllUsers: boolean;
  /** 对我静音 (is_muted_for_current_user; "为我静音"为本人视角的收听静音) */
  isMutedForCurrentUser: boolean;
  /** 可自行解除静音 (can_unmute_self; 发言者链接核心权限) */
  canUnmuteSelf: boolean;
  /** 可被管理员全员静音/解除 (can_be_muted_for_all_users / can_be_unmuted_for_all_users) */
  canBeMutedForAllUsers: boolean;
  canBeUnmutedForAllUsers: boolean;
  /** 可被"为我静音"/解除 (can_be_muted_for_current_user / can_be_unmuted_for_current_user) */
  canBeMutedForCurrentUser: boolean;
  canBeUnmutedForCurrentUser: boolean;
  /** 音量 (volume_level 1..20000 units「hundreds of percents」, 10000=100% 默认; 0=未设置, td_api.tl:7080) */
  volumeLevel: number;
  /** 排序 (order; 大=靠前, 空串=已被 TDLib 从列表移除 — 移除信号, 参照 TDLib
   *  GroupCallManager.cpp process_group_call_participants "needs to be deleted") */
  order: string;
  /** 渲染名 (控制器异步 getUser/getChat 解析回填; 未解析时 UI 显示 id 兜底) */
  name: string;
}

/** 群组通话 (语音聊天/视频聊天/直播; groupCall, td_api.h:11380) — 37c UI 与状态机共用快照 */
export interface TGGcInfo {
  /** group_call_id (int32) */
  groupCallId: number;
  /** unique_id (int64 JSON 序列化为 string, 字符串兜底存储) */
  uniqueId: string;
  /** 标题 (title; 空=未设置) */
  title: string;
  /** 服务端邀请链接 (invite_link; 视频聊天通常为空, 需 getVideoChatInviteLink 拉取) */
  inviteLink: string;
  /** 定时开始时间 (scheduled_start_date unix; 0=立即开始) */
  scheduledStartDate: number;
  /** 订阅开始提醒 (enabled_start_notification; 仅定时通话) */
  enabledStartNotification: boolean;
  /** 是否活跃 (is_active; false=已结束 — updateGroupCall 回灌为假即收口) */
  isActive: boolean;
  /** 视频聊天载体 (is_video_chat; 群组语音聊天=视频聊天协议) */
  isVideoChat: boolean;
  /** 直播故事 (is_live_story) */
  isLiveStory: boolean;
  /** RTMP 直播 (is_rtmp_stream; 频道直播/主播推流标识) */
  isRtmpStream: boolean;
  /** 我已加入 (is_joined) */
  isJoined: boolean;
  /** 需重新加入 (need_rejoin; TDLib 要求重新 joinVideoChat 恢复) */
  needRejoin: boolean;
  /** 我是否组织者 (is_owned; 组织者/发起人才可 endGroupCall) */
  isOwned: boolean;
  /** 我可管理 (can_be_managed; 全员静音/踢人/结束的管理员权限) */
  canBeManaged: boolean;
  /** 参与者总数 (participant_count; 含隐藏听众, 与列表已加载数不同) */
  participantCount: number;
  /** 已加载全部参与者 (loaded_all_participants; 分页终止条件) */
  loadedAllParticipants: boolean;
  /** 我的发送者 id (message_sender_id; 正=用户/负=频道; 静音/举手信令的目标) */
  messageSenderId: number;
  /** 我的视频开关/暂停/可开启 (is_my_video_enabled/is_my_video_paused/can_enable_video) */
  isMyVideoEnabled: boolean;
  isMyVideoPaused: boolean;
  canEnableVideo: boolean;
  /** 新参与者默认静音 (mute_new_participants + 我可切换) */
  muteNewParticipants: boolean;
  canToggleMuteNewParticipants: boolean;
  /** 通话内消息 (can_send_messages/are_messages_allowed/can_toggle_are_messages_allowed) */
  canSendMessages: boolean;
  areMessagesAllowed: boolean;
  canToggleAreMessagesAllowed: boolean;
  /** 我可删除通话内消息 (can_delete_messages) */
  canDeleteMessages: boolean;
  /** 服务端录制时长 (record_duration 秒; 0=未录制; 仅视频聊天支持服务端录制) */
  recordDuration: number;
  /** 视频录制 (is_video_recorded) */
  isVideoRecorded: boolean;
  /** 通话时长 (duration 秒) */
  duration: number;
}

/** 论坛话题 (TDLib forumTopic, tl:3926) — 顶部切换条与话题管理用 */
export interface ForumTopicInfo {
  /** forum_topic_id (int32) */
  topicId: number;
  /** 话题名 (0-128 字符) */
  name: string;
  /** General 话题 (默认全部) 不可关闭/删除 */
  isGeneral: boolean;
  isClosed: boolean;
  isHidden: boolean;
  /** 话题未读数 */
  unreadCount: number;
}

/** 已保存消息子区类型 (savedMessagesTopicType*, td_api.h:29264/29278/29292) */
export enum SavedMessagesTopicType {
  /** savedMessagesTopicTypeMyNotes: 我的笔记 */
  MyNotes = 0,
  /** savedMessagesTopicTypeAuthorHidden: 隐藏作者 */
  AuthorHidden = 1,
  /** savedMessagesTopicTypeSavedFromChat: 来自某会话 (含 chat_id) */
  SavedFromChat = 2,
  /** 未知/未识别 (兜底) */
  Unknown = 3,
}

/** 已保存消息子区 (TDLib savedMessagesTopic, td_api.h:29238) — 收藏夹会话二级结构, 域24。
 *  列表由 loadSavedMessagesTopics (tl:11641) 触发、updateSavedMessagesTopic (tl:36927) 回灌,
 *  History 数据层维护 (History.ets savedTopics), 子区列表页 (24b) 消费 */
export interface SavedMessagesTopic {
  /** saved_messages_topic_id (int53) */
  topicId: number;
  /** 子区类型 (MyNotes/AuthorHidden/SavedFromChat) */
  type: SavedMessagesTopicType;
  /** SavedFromChat 子区的源会话 id (chat_id; 其他类型为 0, 渲染名由 UI 层 getById 解析) */
  sourceChatId: number;
  /** 是否置顶 (is_pinned) */
  isPinned: boolean;
  /** 排序值 (order; 大=新) */
  order: number;
  /** 最近消息摘要 (last_message 的 text/媒体标签; ''=无) */
  lastMessageText: string;
  /** 最近消息时间 (last_message.date, unix 秒; 0=无) */
  lastMessageDate: number;
  /** 最近消息 id (last_message.id; >0 时供"标为已读"上报 viewMessages —
   *  TDLib 无 readSavedHistory 等价封装, 按消息 id 推进读指针, 域24 24b 已读) */
  lastMessageId: number;
}

/** 统计数值 (TDLib statisticalValue, tl:10037) — 当前值 + 上期值 + 增长率 */
export interface StatsValue {
  /** 当前值 */
  value: number;
  /** 上期值 */
  previous: number;
  /** 增长率百分比 */
  growth: number;
}

/** 超级群统计概览 (TDLib chatStatisticsSupergroup, tl:10106, 简化版) */
export interface ChatStatsView {
  memberCount: StatsValue;
  messageCount: StatsValue;
  viewerCount: StatsValue;
  senderCount: StatsValue;
  /** Top 发送者 (user_id + 消息数, 名字由 UI 层 getUser 补充) */
  topSenders: StatsSender[];
}

export interface StatsSender {
  userId: number;
  sentCount: number;
  avgChars: number;
}

/** 频道 Boost 状态 (TDLib chatBoostStatus, tl:13716 前) */
export interface BoostStatusView {
  level: number;
  boostCount: number;
  currentLevelCount: number;
  nextLevelCount: number;
  premiumMemberCount: number;
  premiumMemberPercent: number;
}

export interface TGFolder {
  id: number;
  name: string;
  emoji: string;
  type: DialogFolderType;
  hasUnread: boolean;
  unreadCount: number;
  dialogCount: number;
  includeType: number;
  excludeType: number;
  pinnedDialogs: number[];
}

/** 文件夹标签 (横条 chips / 侧边栏条目用; 由 mapper tdFoldersToTabs 从 TDLib chatFolder 解析,
 *  契约 §4.3: UI 列表只消费类型模型, 不持原始 TDLib JSON) */
export interface TGFolderTab {
  id: number;
  /** 显示名 (chatFolderInfo.name.text.text; 解析失败回落默认名, 恒非空) */
  name: string;
  /** 图标名 (chatFolderInfo.icon.name; 空=无图标, 消费方按 FOLDER_ICON_PRESETS 映射 emoji) */
  icon: string;
}

// ==================== 故事 Stories (域 34, TDLib story 结构对齐) ====================

/** 故事内容类型 (storyContent*, td_api.h:32905/32922/32940/32958) */
export enum TGStoryContentType {
  Photo = 0,
  Video = 1,
  Live = 2,
  Unsupported = 3,
}

/** 故事媒体引用 (列表缩略图 + 查看器原图/视频; tdFileId 供 TDLib downloadFile) */
export interface TGStoryMedia {
  /** 缩略图 TDLib file.id (圆环/列表封面; 0=无; photo 取 sizes 按 s<m<x<y<w 优先, 视频取 thumbnail.file) */
  thumbFileId: number;
  /** 缩略图本地路径 (已下载完成; ''=未下载) */
  thumbPath: string;
  /** 主体文件 TDLib file.id (照片=最大尺寸 / 视频=video.file; 0=无) */
  fileId: number;
  /** 主体本地路径 (已下载; ''=未下载, 查看器经 TDLibMedia.downloadFile 取) */
  path: string;
  width: number;
  height: number;
  /** minithumbnail base64 (tl:343; ''=无, 渲染侧即时占位) */
  miniThumbData: string;
}

/** 故事互动统计 (storyInteractionInfo, td_api.h:33096) */
export interface TGStoryInteraction {
  viewCount: number;
  forwardCount: number;
  reactionCount: number;
  /** 最近观看者 user_id 列表 (recent_viewer_user_ids; 非空时查看器"已观看"区渲染) */
  recentViewerUserIds: number[];
  /** 当前用户所选反应摘要 (story.chosen_reaction_type; ''=未选; 自定义反应时 emoji 为空、见 customId) */
  chosenReaction: string;
  chosenReactionIsCustom: boolean;
  /** 自定义反应 ID (reactionTypeCustomEmoji.custom_emoji_id, int64 以 string 传防精度丢失; ''=非自定义) */
  chosenReactionCustomId: string;
}

/** 故事互动类型 (storyInteraction.type; R54 F08 新增, 本版 td_api.h 仅三变体:
 *  storyInteractionTypeView tl:33126 / storyInteractionTypeForward tl:33143 /
 *  storyInteractionTypeRepost tl:33160 — 无独立 reaction 变体, 反应并入 View 的
 *  chosen_reaction_type) */
export enum TGStoryInteractionKind {
  View = 0,
  Forward = 1,
  Repost = 2,
  Unknown = 3,
}

/** 故事互动条目 (storyInteraction, td_api.h:33076 — 观看者/转发列表项;
 *  R54 F08 新增, getStoryInteractions → mapper 填充) */
export interface TGStoryViewer {
  /** actor_id → user_id (messageSenderUser) 或 chat_id (messageSenderChat); 0=未知 */
  senderUserId: number;
  /** actor_id 为 messageSenderChat (频道/群组转发来源) */
  senderIsChat: boolean;
  /** interaction_date (Unix 秒) */
  date: number;
  kind: TGStoryInteractionKind;
  /** 反应 emoji (View 变体 chosen_reaction_type=reactionTypeEmoji; ''=无反应) */
  reactionEmoji: string;
  /** 自定义反应 ID (reactionTypeCustomEmoji.custom_emoji_id, int64 以 string 传防精度丢失) */
  reactionCustomId: string;
}

/** getStoryInteractions 分页结果 (storyInteractions, td_api.h:33179; R54 F08 新增) */
export interface TGStoryViewerPage {
  totalCount: number;
  totalForwardCount: number;
  totalReactionCount: number;
  viewers: TGStoryViewer[];
  /** 不透明分页游标 (''=已到末页) */
  nextOffset: string;
}

/** 故事摘要 (chatActiveStories.stories[] 内 storyInfo, td_api.h:33050; 列表圆环计数/未读判断, 详情经 getStory/updateStory 补全) */
export interface TGStoryInfo {
  storyId: number;
  date: number;
  isForCloseFriends: boolean;
  isLive: boolean;
}

/** 消息内故事引用 (messageStory 的 poster/story/via_mention, R12 收口: 自 MessageRowContent 上移共用;
 *  缩略图/标题等由卡片或查看器异步补全, mapper 仅填 posterChatId/storyId/viaMention) */
export interface TGStoryMessageRef {
  posterChatId: number;
  storyId: number;
  viaMention: boolean;
  thumbPath: string;
  thumbFileId: number;
  isUnread: boolean;
  title: string;
  avatarUrl: string;
  caption: string;
}

/** 会话故事源 (chatActiveStories, td_api.h:4326; 顶部 Stories 横条数据单元) */
export interface TGStorySource {
  chatId: number;
  /** chatActiveStories.order (int64 字符串, 横条排序用; 空=无排序权, 回退最后故事 date) */
  order: string;
  canBeArchived: boolean;
  /** 已读游标 (max_read_story_id; storyId > 此值视为未读) */
  maxReadStoryId: number;
  /** 活跃故事摘要 (服务端顺序, 首=最新) */
  storyInfos: TGStoryInfo[];
  /** 是否当前账号自己 (poster_chat_id=自身 user id; 横条首项"我的故事") */
  isMine: boolean;
}

/** 故事本体 (TDLib story, td_api.h:32629; 由 StoriesStore 从 updateStory/getStory 载荷映射。
 *  字段与 TDLib 对齐: id/poster_chat_id/poster_id/date/权限矩阵/内容/互动/caption;
 *  isUnread 由 StoriesStore 按来源 maxReadStoryId 派生维护) */
export interface TGStory {
  /** story.id (int32, poster_chat 内唯一) */
  id: number;
  /** story.poster_chat_id (int53; storyFullId 语义, 定位/上报/评论入口用) */
  posterChatId: number;
  /** story.poster_id 摘要 (messageSenderUser.user_id / messageSenderChat.chat_id; 0=未知) */
  posterId: number;
  /** story.date (Unix 秒) */
  date: number;
  /** 过期时间戳 (Unix 秒; TDLib story 无显式过期字段, 按 date+24h 推算 — 故事 24h 过期 (安卓
   *  StoriesStorage.EXPIRE_AFTER=1天同语义), StoriesStore 过期清理用) */
  expireDate: number;
  /** 发布中 (is_being_posted; 上传中临时故事, 失败经 updateStoryPostFailed 保留为失败态) */
  isBeingPosted: boolean;
  /** R49 F46 (R48 A34 F1): 发布失败错误信息 (updateStoryPostFailed error.message, tl:10783;
   *  仅失败保留条目上有值, 正常故事缺省) — 发布面板失败态文案消费 */
  postError?: string;
  /** R49 F46 (R48 A34 F1): 发布失败错误类型 (updateStoryPostFailed error_type.@type,
   *  CanPostStoryResult 变体 tl:8433-8451, 如 canPostStoryResultPremiumNeeded) — 面板按类型映射文案 */
  postErrorType?: string;
  isBeingEdited: boolean;
  isEdited: boolean;
  /** 已发布到会话主页 (is_posted_to_chat_page; 个人主页故事区) */
  isPostedToChatPage: boolean;
  /** 仅自己可见 (is_visible_only_for_self) */
  isVisibleOnlyForSelf: boolean;
  canBeDeleted: boolean;
  canBeEdited: boolean;
  canBeForwarded: boolean;
  canBeReplied: boolean;
  canGetInteractions: boolean;
  canToggleIsPostedToChatPage: boolean;
  /** 内容类型 (storyContent* 判别) */
  contentType: TGStoryContentType;
  /** 内容媒体 (照片: photo.sizes 缩略图+最大尺寸; 视频: storyVideo.video.file + thumbnail) */
  media: TGStoryMedia;
  /** 视频时长 (秒; 照片=0, 查看器图片进度固定 5s) */
  videoDuration: number;
  /** storyVideo.is_animation (动图/无声视频) */
  isAnimation: boolean;
  /** story.caption.text */
  caption: string;
  /** caption 实体 (story.caption.formattedText.entities → TGMessageEntity, 复用富文本渲染) */
  captionEntities: TGMessageEntity[];
  interaction: TGStoryInteraction;
  /** 直播故事 (storyContentLive; 首期不支持播放, 查看器降级封面+标记) */
  isLive: boolean;
  /** 未读标记 (id > 来源 maxReadStoryId; StoriesStore.openStory 上报后置 false) */
  isUnread: boolean;
}

export interface TGSticker {
  id: string;
  emoji: string;
  setId: string;
  setName: string;
  isAnimated: boolean;
  isVideo: boolean;
  isCustomEmoji: boolean;
  width: number;
  height: number;
  fileSize: number;
  thumbnailUrl: string;
  fileUrl: string;
}

export interface TGStickerSet {
  id: string;
  title: string;
  name: string;
  isAnimated: boolean;
  isVideo: boolean;
  isInstalled: boolean;
  isArchived: boolean;
  isOfficial: boolean;
  isMasks: boolean;
  isEmojis: boolean;
  count: number;
  stickers: TGSticker[];
  thumbnailUrl: string;
}

export interface TGPoll {
  id: string;
  question: string;
  options: TGPollOption[];
  totalVoters: number;
  isClosed: boolean;
  isPublic: boolean;
  isMultipleChoice: boolean;
  isQuiz: boolean;
  /** quiz 正确选项索引数组 (pollTypeQuiz.correct_option_ids; 16-16 支持多正确项, 空数组=非 quiz 或未揭晓) */
  correctOptionIds: number[];
  explanation: string;
  chosenOptionIds: number[];
  /** 自动关闭时间戳 (Unix 秒, poll.close_date; 0=未设自动关闭) */
  closeDate: number;
  /** 当前用户能否查看结果 (poll.can_see_results, tl:711): 隐藏结果投票
   *  (hide_results_until_closes) 封口前仅创建者为 true, 其余用户 false 且 TDLib
   *  同时清零选项票数 (PollManager.cpp:782-787); 普通投票投票后服务端翻 true */
  canSeeResults: boolean;
  /** 最近投票者引用摘要 (poll.recent_voter_ids; 与 TGPollOption.recentVoterIds 同构, 结构 {senderType,senderId} (senderType: 'messageSenderUser'|'messageSenderChat'); 当前消费方 TGPollBubble 仅计数不读结构, PC_12 #8 头像行消费方落地前无影响) */
  recentVoterIds: Object[];
  /** 仅会员可投票白名单 (poll.members_only, tl:711) */
  membersOnly: boolean;
  /** 仅指定国家可投票白名单 (poll.country_codes, tl:711) */
  countryCodes: string[];
  /** 投票限制原因 (poll.vote_restriction_reason.@type; ''=当前用户可投票) */
  restrictionReason: string;
  /** 国家限制的国家代码 (pollVoteRestrictionReasonCountryRestricted.country_code, tl:504) */
  restrictionCountry: string;
  /** 会员限制的目标会话 id (pollVoteRestrictionReasonMembershipRequired.chat_id, tl:507; 0=无) */
  restrictionChatId: number;
  /** 投票描述 (messagePoll.description, tl:5167; formattedText 纯文本, 创建侧 TGPollComposer 描述输入) */
  description: string;
  /** 附媒体类型 (messagePoll.media.@type, tl:5167; 当前仅 'pollMediaPhoto' 有渲染分支, 对齐创建侧 inputPollMediaPhoto) */
  mediaKind: string;
  /** 附媒体缩略图本地路径 (pollMediaPhoto.photo 缩略图, 仅已下载完成; ''=未下载, 经 mediaFileId 走 MediaStore) */
  mediaUrl: string;
  /** 附媒体缩略图 TDLib file id (下载链路; 0=无媒体) */
  mediaFileId: number;
  /** 附媒体缩略图尺寸 (px; 渲染占位宽高比, 缺失时 16:9 兜底) */
  mediaWidth: number;
  mediaHeight: number;
}

export interface TGPollOption {
  text: string;
  voterCount: number;
  isChosen: boolean;
  isCorrect: boolean;
  /** 投票者引用摘要 (仅非匿名且结果可见时有值; senderRefsOf (service/mapper/Media.ets) 产出, 结构 {senderType,senderId} (senderType: 'messageSenderUser'|'messageSenderChat'); 当前消费方 TGPollBubble 仅计数不读结构, PC_12 #8 头像行消费方落地前无影响) */
  recentVoterIds: Object[];
  /** 选项唯一标识 (pollOption.id, tl:456; 创建即分配的字符串, deletePollOption/getPollOptionProperties 载荷; ''=未分配) */
  id: string;
  /** 添加者引用摘要 (pollOption.author, tl:454; 结构同 recentVoterIds 单元素; 创建即存在的选项为 null → 空数组; 16-9b 选项菜单「由 X 添加」信息行消费) */
  authorRefs: Object[];
}

export interface TGSession {
  id: number;
  deviceModel: string;
  platform: string;
  systemVersion: string;
  appName: string;
  appVersion: string;
  dateCreated: number;
  dateActive: number;
  ip: string;
  country: string;
  isCurrent: boolean;
  isOfficialApp: boolean;
  canAcceptSecretChats: boolean;
  canAcceptCalls: boolean;
  passwordPending: boolean;
  hash: string;
}

export interface TGProxy {
  id: number;
  server: string;
  port: number;
  type: string;
  username: string;
  password: string;
  secret: string;
  isDefault: boolean;
  isPromo: boolean;
  isEnabled: boolean;
  ping: number;
}

export interface TGNotificationSettings {
  isEnabled: boolean;
  soundEnabled: boolean;
  previewEnabled: boolean;
  vibrateEnabled: boolean;
  muteFor: number;
  showSender: boolean;
  importance: number;
  soundPath: string;
}

export interface TGPrivacySettings {
  phoneVisibility: number;
  lastSeenVisibility: number;
  profilePhotoVisibility: number;
  callsVisibility: number;
  phoneForwardingVisibility: number;
  voiceMessagesVisibility: number;
  bioVisibility: number;
  birthdayVisibility: number;
  allowAddByPhone: boolean;
}

export interface TGWallpaper {
  id: string;
  type: string;
  url: string;
  pattern: boolean;
  isDark: boolean;
  isDefault: boolean;
  isBlurred: boolean;
  isMotion: boolean;
  backgroundColor: number;
  intensity: number;
  slug: string;
}

// ==================== Premium (域 33, FIX-33a; TDLib premiumState/premiumFeatures/premiumLimit 结构对齐) ====================

/** Premium 订阅档位 (premiumStatePaymentOption, td_api.h:26126; 内含 premiumPaymentOption tl:25963)。
 *  monthCount 1/6/12/24 档; amount 为最小货币单位整数 (分), currency 为 ISO 4217 代码 */
export interface TGPremiumPaymentOption {
  /** 档期月数 (premiumPaymentOption.month_count) */
  monthCount: number;
  /** 金额 (premiumPaymentOption.amount, 最小货币单位) */
  amount: number;
  /** 货币代码 (premiumPaymentOption.currency, 如 USD) */
  currency: string;
  /** 折扣百分比 (premiumPaymentOption.discount_percentage, 0-100; 0=无折扣) */
  discountPercentage: number;
  /** 当前生效档位 (premiumStatePaymentOption.is_current) */
  isCurrent: boolean;
  /** 是否升级档位 (premiumStatePaymentOption.is_upgrade) */
  isUpgrade: boolean;
  /** 最近一次交易 id (premiumStatePaymentOption.last_transaction_id; 空=无交易记录) */
  lastTransactionId: string;
}

/** Premium 特性推广动画 (premiumFeaturePromotionAnimation, td_api.h:25474;
 *  33b 订阅页特性行 icon/文案占位用; animation 为 animation 对象, 取 file.id 惰性下载) */
export interface TGPremiumFeaturePromotion {
  /** PremiumFeature 变体名 (td_api.h 29 个, 如 'premiumFeatureVoiceRecognition'/'premiumFeatureIncreasedLimits') */
  featureType: string;
  /** 动画文件 id (promotion.animation.file.id; 0=无动画, 用静态渐变占位) */
  animationFileId: number;
}

/** 当前账号 Premium 订阅状态 (域33; getPremiumState → premiumState td_api.h:26104)。
 *  isPremium 由 user.is_premium (td_api.h:10558, updateUser 驱动翻转) 填充;
 *  本版 TDLib user 无 premium_expiration_date 字段 (构造器核对), 到期时间服务端判定,
 *  客户端以 paymentOptions[].is_current 判断当前档位; 订阅变化刷新时机见 TDLibService.onPremiumUserUpdate */
export interface TGPremiumState {
  /** 是否 Premium 订阅 (user.is_premium; 未收到 updateUser 前为 false) */
  isPremium: boolean;
  /** 订阅档位列表 (premiumState.payment_options, 33b 档位渲染) */
  paymentOptions: TGPremiumPaymentOption[];
  /** 特性推广动画列表 (premiumState.animations) */
  animations: TGPremiumFeaturePromotion[];
}

/** Premium 限制项 (getPremiumLimit → premiumLimit, td_api.h:25630; 33c 限制弹窗数据源)。
 *  limitType 为 PremiumLimitType 变体名 (td_api.h 22 个, 如
 *  'premiumLimitTypePinnedChatCount'/'premiumLimitTypeMessageTextLength'/'premiumLimitTypeBioLength') */
export interface TGPremiumLimit {
  /** PremiumLimitType 变体名 (premiumLimit.type 的 @type) */
  limitType: string;
  /** 免费档限制值 (premiumLimit.default_value) */
  defaultValue: number;
  /** Premium 档限制值 (premiumLimit.premium_value) */
  premiumValue: number;
}

/** 空白 TGPremiumState (订阅页/限制弹窗未加载完成前的默认值) */
export function createDefaultPremiumState(): TGPremiumState {
  return { isPremium: false, paymentOptions: [], animations: [] };
}

// ==================== 辅助函数 ====================

/**
 * 文件大小格式化, 语义对齐 Android AndroidUtilities.formatFileSize(size) 默认变体 (R39 FIX-12):
 * 1024 进制; 0 → '0 KB'; B 整数; KB/MB 恒 1 位小数; MB 上限 1000 MiB;
 * GB = 整数 MB / 1000 (十进制口径), 恒 2 位小数 (负数走 B 分支, 与 Android 一致)。
 * (R40 FIX-07: 全仓字节格式化单源权威实现; settings FormatUtil.formatSize 与各面板内联均改为调用本函数) */
export function formatFileSize(bytes: number): string {
  if (bytes === 0) {
    return '0 KB';
  } else if (bytes < 1024) {
    return `${Math.trunc(bytes)} B`;
  } else if (bytes < 1024 * 1024) {
    return `${(bytes / 1024).toFixed(1)} KB`;
  } else if (bytes < 1000 * 1024 * 1024) {
    return `${(bytes / (1024 * 1024)).toFixed(1)} MB`;
  } else {
    return `${(Math.trunc(bytes / (1024 * 1024)) / 1000).toFixed(2)} GB`;
  }
}

export function formatLastSeen(status: UserStatus, lastSeen: number): string {
  switch (status) {
    case UserStatus.Online:
      return rs('online', '在线');
    case UserStatus.Recently:
      return rs('last_seen', '最近上线');
    case UserStatus.LastWeek:
      return rs('last_seen_week', '一周内上线');
    case UserStatus.LastMonth:
      return rs('last_seen_month', '一月内上线');
    case UserStatus.Empty:
      return rs('last_seen_long', '很长时间没有上线');
    case UserStatus.Offline:
    default: {
      if (lastSeen > 0) {
        const now = Math.floor(Date.now() / 1000);
        const diff = now - lastSeen;
        if (diff < 60) {
          return rs('last_seen_just', '刚刚上线');
        } else if (diff < 3600) {
          return rs('last_seen_min', '%1$d 分钟前上线', Math.floor(diff / 60));
        } else if (diff < 86400) {
          return rs('last_seen_hour', '%1$d 小时前上线', Math.floor(diff / 3600));
        } else if (diff < 604800) {
          return rs('last_seen_day', '%1$d 天前上线', Math.floor(diff / 86400));
        } else {
          return rs('offline', '离线');
        }
      }
      return rs('offline', '离线');
    }
  }
}

export function getUserDisplayName(user: TGUser): string {
  if (user.firstName && user.lastName) {
    return `${user.firstName} ${user.lastName}`;
  }
  if (user.firstName) {
    return user.firstName;
  }
  if (user.lastName) {
    return user.lastName;
  }
  if (user.username) {
    return `@${user.username}`;
  }
  return user.phone || rs('unknown_user', '未知用户');
}

// ==================== 工厂函数 ====================

export function createDefaultDialog(id: number, title: string): TGDialog {
  // R55 refactor: TGDialog 已改为 @ObservedV2 class, 必须用 new 实例化 (对象字面量赋值
  //  在 ArkTS 严格模式下不适用于 class 类型); class 字段已带默认值, 仅覆盖入参字段。
  const dialog = new TGDialog();
  dialog.id = id;
  dialog.title = title;
  return dialog;
}

export function createDefaultMessage(dialogId: number, text: string, isOutgoing: boolean): TGMessage {
  // R55 refactor: TGMessage 已改为 @ObservedV2 class, 必须用 new 实例化 (对象字面量赋值
  //  在 ArkTS 严格模式下不适用于 class 类型); class 字段已带默认值, 仅覆盖入参与非默认字段。
  const message = new TGMessage();
  message.dialogId = dialogId;
  message.text = text;
  message.date = Math.floor(Date.now() / 1000);
  message.isOutgoing = isOutgoing;
  // isRead 默认 false (class 已设); lastMessageIsRead 默认 true 仅 TGDialog 字段, 与 TGMessage 无关。
  return message;
}

/** 空白 TGMessage 占位 (组件 msg 属性默认值 / menuMsg 等未选中态;
 *  收敛自 HistoryPanel/MessageRow/气泡组件内重复的默认对象字面量) */
export function createBlankMessage(): TGMessage {
  return createDefaultMessage(0, '', false);
}

export function createDefaultUser(id: number): TGUser {
  const user: TGUser = {
    id: id,
    firstName: '',
    lastName: '',
    username: '',
    phone: '',
    photoUrl: '',
    photoBigUrl: '',
    status: UserStatus.Empty,
    lastSeen: 0,
    isOnline: false,
    isBot: false,
    isVerified: false,
    isPremium: false,
    isContact: false,
    isMutualContact: false,
    isDeleted: false,
    isSelf: false,
    isSupport: false,
    bio: '',
    restrictionReason: '',
    hasVideoAvatar: false,
  };
  return user;
}

export function createDefaultChat(id: number): TGChat {
  const chat: TGChat = {
    id: id,
    title: '',
    username: '',
    photoUrl: '',
    photoBigUrl: '',
    participantsCount: 0,
    type: ChatType.BasicGroup,
    isChannel: false,
    isBroadcast: false,
    isSupergroup: false,
    isGroup: false,
    isVerified: false,
    isCreator: false,
    isLeft: false,
    isKicked: false,
    description: '',
    inviteLink: '',
    canSendMessages: true,
    canSendMedia: true,
    canSendStickers: true,
    canSendPolls: false,
    canEdit: false,
    canDelete: false,
    canBanUsers: false,
    canInviteUsers: false,
    canPinMessages: false,
    hasProtectedContent: false,
    canDeleteMessages: false,
    canManageVideoChats: false,
    canChangeInfo: false,
    canAddAdmins: false,
    memberCount: 0,
    onlineMemberCount: 0,
    slowModeDelay: 0,
    messageAutoDeleteTime: 0,
    restrictionReason: '',
  };
  return chat;
}

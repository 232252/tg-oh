// R64-2a: 自 pc/history/MessageRow.ets 迁入 (纯移动)
import { TGMessage, MessageType, TGKeyboardButton, createBlankMessage, AppConfig } from '@tgoh/core';
import { NotificationCenter, TGEvent } from '@tgoh/core';
import { TDLibService } from '@tgoh/core';
import { History } from '@tgoh/core';
import { UiStore } from '@tgoh/core';
import { ChatFacade, Dialogs } from '@tgoh/core';
import { PCAvatar } from '@tgoh/uicomponents';
import { toFileUri } from '@tgoh/utils';
import { Haptics } from '@tgoh/core';
import { TGSenderBlock } from '../meta/TGSenderBlock';
import { formatClock } from '@tgoh/utils';
import { avatarColor } from '@tgoh/uicomponents';
import { resolveViaBot, resolveSender, resolveSenderAvatar, resolveForwardName, backfillForwardName, isPrivateChat } from './MessageRowResolver';
import { MessageRowContent, MessageRowContentParams, handleKeyboardButton } from './MessageRowContent';
import { MessageRowHoverBar } from './MessageRowHoverBar';
import { serviceText, resolveServiceActors, resolvePinSummary } from './MessageRowService';
import { MessageRowContextMenu, MessageRowServiceMenu, MessageRowMenuParams, canShowHoverReply, showReadersGate, rsText, menuIsSecretChat, menuCanForward, menuChat } from './MessageRowMenus';
// R54 F11: 消息拖拽转发载荷 (UDMF 自定义记录; onDragStart 发布 → DialogsScreen 会话行 onDrop 消费)
import { MessageDragData } from '@tgoh/core';

/**
 * PC 风消息行 (参照 tdesktop history/history_message)
 * - 入站: 左侧发送者照片头像 (私聊取会话头像, 群聊按发送者 user id; 未就绪首字母占位)
 *    + 群聊显示发送者名 (02-20: 7 色板 senderNameColor)
 * - 出站: 右对齐, 无头像 (PC 版出站不显示自己头像)
 * - 媒体消息 (图片/视频/语音) 渲染 MediaBubble
 * - 加 @ReusableV2 进复用池 (千条群滑动不掉帧核心), 复用换消息时新 @Param 已先赋值,
 *   aboutToReuse 重置行内状态 (isHover/异步解析字段), 防止复用前的悬停态串到新消息。
 * 拆分说明: 气泡内容区/内联键盘 → MessageRowContent (文件级 @Builder);
 * 右键/长按菜单 → MessageRowMenus; hover 反应条 → MessageRowHoverBar;
 * 服务消息解析/文案 → MessageRowService。
 */

/** 滑回复触发阈值 (vp; 契约 §2.5 手势路由表: 消息行左滑(入站)/右滑(出站)回复, 72vp 触发) */
const REPLY_SWIPE_TRIGGER: number = 72;
/** 滑回复起点守卫 (坑#19: 左缘 24vp 是返回列表专区, 滑回复起点必须 x>24vp) */
const REPLY_SWIPE_START_X: number = 24;

/**
 * 02-20 发送者名 7 色板 (PC senderNameColor 算法):
 * tdesktop historyPeer1~7NameFg 7 色 (style_chat.style 经典 kNameColors),
 * 索引 = 发送者 user id % 7 (tdesktop Ui::DecideColorIndex = id % kSimpleColorIndexCount(7),
 * ui/chat/chat_style.cpp:1350-1351; data_peer.cpp:96-98 同门)。
 * 2024+ colorIndex/profileAccentColorId 服务端自定义色未映射 (TGUser 无该字段), 属 P3 增强。
 * 消费方: TGSenderBlock 发送者名 (senderNameColor 参数, 空串回退 pc_accent)。
 */
export function senderNameColor(fromId: number): string {
  const palette: string[] = [
    '#CC4851', // red    (historyPeer1NameFg)
    '#516FBD', // blue   (historyPeer2NameFg)
    '#299C87', // green  (historyPeer3NameFg)
    '#7A592F', // brown  (historyPeer4NameFg)
    '#A46DBB', // purple (historyPeer5NameFg)
    '#C96D23', // orange (historyPeer6NameFg)
    '#A6296E', // pink   (historyPeer7NameFg)
  ];
  const s = fromId > 0 ? fromId : 0;
  return palette[s % palette.length];
}
@ReusableV2
@ComponentV2
export struct MessageRow {
  @Param msg: TGMessage = createBlankMessage();
  @Local isHover: boolean = false;
  /** 异步解析的发送者名 (senderName 传空时按 fromId 查询填充) */
  @Local resolvedSender: string = '';
  /** 解析守卫序号: 复用换消息后旧回调失效 */
  private senderSeq: number = 0;
  /** 内联机器人名 (via @bot, tdesktop 标记) */
  @Local viaBotName: string = '';
  /** viaBot 解析守卫序号 */
  private viaBotSeq: number = 0;
  /** 群聊发送者照片头像本地路径 (空=首字母占位; 私聊走 PCAvatar 会话头像, 不占用) */
  @Local senderAvatarSrc: string = '';
  /** 群聊发送者头像解析守卫序号: 复用换消息后旧回调失效 */
  private senderAvatarSeq: number = 0;
  /** R63 N-3: 发送者 Verified ✓ (user>0 走 getUser; 频道发送者 fromId<0 走 Dialogs 缓存) */
  @Local senderVerified: boolean = false;
  /** R63 N-3: 发送者 Premium ★ (仅 user>0; Dialogs 缓存 TGDialog 无此字段) */
  @Local senderPremium: boolean = false;
  /** 徽标解析守卫序号: 复用换消息后旧回调失效 (模式同 senderSeq) */
  private senderBadgeSeq: number = 0;
  /** 转发来源名解析守卫序号: 复用换消息后旧回调失效 */
  private fwdSeq: number = 0;
  /** 转发来源名异步解析结果 (@Local 触发 TGSenderBlock 刷新; msg.fwdFrom 为普通成员, 写回不驱动重渲染) */
  @Local resolvedFwdName: string = '';
  /** 转发来源会话标题异步解析结果 */
  @Local resolvedFwdTitle: string = '';
  /** pin 服务消息: 被钉消息摘要 (异步解析; 空=未加载, 服务文案走 mapper 基础文本兜底) */
  @Local pinSummary: string = '';
  /** pin 摘要解析守卫序号: 复用换消息后旧回调失效 (模式同 senderSeq) */
  private pinSeq: number = 0;
  /** 服务消息成员名解析结果 (serviceActors 成员 id 异步 getUser 回填, '、' 连接; 空=未就绪/无成员/全失败) */
  @Local resolvedServiceNames: string = '';
  /** 服务消息成员名解析守卫序号: 复用换消息后旧回调失效 */
  private serviceActorSeq: number = 0;
  /** 消息行可用宽度 (onAreaChange 实测; 透传给 StickerBubble 作贴纸/大 emoji 尺寸上限。
   *  行宽由列表列宽决定、不随贴纸尺寸变化, 可稳定作为外部可用宽度) */
  @Local rowW: number = 0;
  /** 滑回复位移 (vp, 仅有效方向, ≥0): 驱动气泡 offset + ↩ 指示 opacity (坑#27: 参与渲染必 @Local) */
  @Local swipeOffset: number = 0;
  /** 滑回复起点是否通过 x>24vp 守卫 (坑#19; 每次起势复位) */
  private swipeValid: boolean = false;
  /** 72vp 阈值触达 haptic 已触发标记 (每次起势复位, 防重复振动) */
  private swipeArmed: boolean = false;
  /** 消息行左缘全局 x (onAreaChange Area.globalPosition 记录; 与 fingerList.globalX 同坐标系) */
  private rowGlobalX: number = 0;
  /** 按下位置全局 x (坑#19 F1: 内容列 onTouch TouchType.Down 记录; 与 rowGlobalX 同窗口坐标系,
   *  差值即行内按下起点 x — 滑回复起点守卫用按下位置而非识别时位置, 见 onActionStart) */
  private swipeDownGlobalX: number = 0;

  /** @ReusableV2 复用钩子: 重置本地状态 (isHover/异步解析字段), 避免旧消息的悬停态与头像串到新行。
   *  V2 语义: 复用时新 @Param 已先赋值, 此刻 this.msg/senderName 即新消息值 →
   *  下方重置与异步解析均按新消息执行; seq 守卫使旧行在途回调失效, 旧消息结果不得串入新行 */
  aboutToReuse(): void {
    // 坑#28: 复用行必须清零滑回复位移/手势状态, 否则复用行「歪着」/触达态残留到新消息
    this.swipeOffset = 0;
    this.swipeValid = false;
    this.swipeArmed = false;
    // 坑#19 F1: 按下位置守卫值随复用清零 (与 swipeValid/Armed 同门, 防旧行按下位置残留)
    this.swipeDownGlobalX = 0;
    this.isHover = false;
    // 复用换消息 → 重置异步解析的发送者名 (HistoryPanel 传空时自行解析)
    this.resolvedSender = '';
    this.senderSeq++;
    this.resolveSender();
    // 重置 via @bot 名
    this.viaBotName = '';
    this.viaBotSeq++;
    this.resolveViaBot();
    // 复用换消息 → 重置群聊发送者照片头像 (旧头像串到新行)
    this.senderAvatarSrc = '';
    this.senderAvatarSeq++;
    this.resolveSenderAvatar();
    // R63 N-3: 复用换消息 → 重置发送者徽标并重新解析
    this.senderVerified = false;
    this.senderPremium = false;
    this.senderBadgeSeq++;
    this.resolveSenderBadges();
    // 复用换消息 → 重新解析转发来源名 (新消息 fwdFrom 未回填时)
    this.fwdSeq++;
    this.resolvedFwdName = '';
    this.resolvedFwdTitle = '';
    this.resolveForwardName();
    // 复用换消息 → 重置服务消息成员名并重新解析 (新消息 serviceActors 未回填时)
    this.serviceActorSeq++;
    this.resolvedServiceNames = '';
    resolveServiceActors(this.msg, this.serviceActorSeq,
      (s: number): boolean => s === this.serviceActorSeq,
      (names: string): void => { this.resolvedServiceNames = names; });
    // 复用换消息 → 重置 pin 被钉消息摘要并重新解析 (仅 pin 服务消息触发; seq 守卫防旧回调串台)
    this.pinSummary = '';
    this.pinSeq++;
    resolvePinSummary(this.msg, this.pinSeq,
      (s: number): boolean => s === this.pinSeq,
      (text: string): void => { this.pinSummary = text; });
  }

  aboutToAppear(): void {
    this.resolveSender();
    this.resolveViaBot();
    this.resolveSenderAvatar();
    this.resolveSenderBadges();
    this.resolveForwardName();
    resolveServiceActors(this.msg, this.serviceActorSeq,
      (s: number): boolean => s === this.serviceActorSeq,
      (names: string): void => { this.resolvedServiceNames = names; });
    resolvePinSummary(this.msg, this.pinSeq,
      (s: number): boolean => s === this.pinSeq,
      (text: string): void => { this.pinSummary = text; });
  }

  /** via @bot 名解析 (tdesktop: 内联机器人消息显示 "via @BotName"); 实现见 MessageRowResolver */
  private resolveViaBot(): void {
    resolveViaBot(this.msg.viaBotId, this.viaBotSeq,
      (s: number): boolean => s === this.viaBotSeq,
      (name: string): void => { this.viaBotName = name; });
  }

  /** 发送者名解析: 父传 senderName 为空时按 fromId 异步解析 (HistoryPanel 缓存/去重);
   *  同处懒加载触发群成员角色请求; 实现见 MessageRowResolver */
  private resolveSender(): void {
    resolveSender(this.msg.isOutgoing, this.msg.fromId, this.senderName, this.senderSeq,
      (s: number): boolean => s === this.senderSeq,
      (name: string): void => { this.resolvedSender = name; },
      (userId: number): void => { this.onRequestSenderRole(userId); });
  }

  /** R63 N-3: 发送者徽标解析 — 出向消息不渲染发送者块直接跳过; 频道发送者 (fromId<0)
   *  同步查 Dialogs 缓存 isVerified; 用户发送者异步 getUser 读 verification_status.is_verified
   *  (Chat.ets:19 同款口径) + is_premium。失败静默不渲染 (徽标属增强信息) */
  private resolveSenderBadges(): void {
    if (this.msg.isOutgoing || this.msg.fromId === 0) return;
    const seq = this.senderBadgeSeq;
    if (this.msg.fromId < 0) {
      const dlg = Dialogs.getInstance().getById(this.msg.fromId);
      if (dlg !== undefined && dlg.isVerified) {
        this.senderVerified = true;
      }
      return;
    }
    ChatFacade.get().getUser(this.msg.fromId).then((u: Record<string, Object>): void => {
      if (seq !== this.senderBadgeSeq) return;
      const vs = u['verification_status'] as Record<string, Object> | undefined;
      const verified = vs !== undefined ? vs['is_verified'] === true : u['is_verified'] === true;
      if (verified) this.senderVerified = true;
      if (u['is_premium'] === true) this.senderPremium = true;
    }).catch(() => {});
  }

  /** 显示用发送者名 (解析结果优先于外部传入) */
  private displaySender(): string {
    return this.resolvedSender.length > 0 ? this.resolvedSender : this.senderName;
  }

  /** 02-1 组内行上间距: 组内 (attachPrev=true) 收至 1vp 与上一条气泡贴近, 组首/单条保持 3vp */
  private rowPadTop(): number {
    return this.msg.attachPrev === true ? 1 : 3;
  }

  /** 02-1 组内行下间距: 组内 (attachNext=true) 收至 1vp, 组尾/单条保持 3vp */
  private rowPadBottom(): number {
    return this.msg.attachNext === true ? 1 : 3;
  }

  /** 群聊发送者照片头像解析 (缓存/后台加载/seq 守卫); 实现见 MessageRowResolver */
  private resolveSenderAvatar(): void {
    resolveSenderAvatar(this.msg.isOutgoing, this.msg.fromId, isPrivateChat(this.msg.dialogId),
      this.displaySender(), this.senderAvatarSeq,
      (s: number): boolean => s === this.senderAvatarSeq,
      (path: string): void => { this.senderAvatarSrc = path; });
  }

  /** 转发来源名解析 (fwdFrom 未回填时按来源 id 异步回填); 实现见 MessageRowResolver */
  private resolveForwardName(): void {
    resolveForwardName(this.msg.fwdFrom, this.fwdSeq,
      (s: number): boolean => s === this.fwdSeq,
      (name: string, toChatTitle: boolean): void => { this.backfillForwardName(name, toChatTitle); });
  }

  /** 转发名回填: 写入 @Local 触发刷新 (msg.fwdFrom 为普通成员, 写回不驱动重渲染); 数据侧也写回供未来签名差分使用 */
  private backfillForwardName(name: string, toChatTitle: boolean): void {
    const old = this.msg.fwdFrom;
    if (old === undefined || old === null) return;
    if (toChatTitle) {
      this.resolvedFwdTitle = name;
    } else {
      this.resolvedFwdName = name;
    }
    this.msg.fwdFrom = backfillForwardName(old, name, toChatTitle);
  }

  @Param senderName: string = '';
  /** 群成员角色标识 ('owner'|'admin'|rank文本|''), 由 HistoryPanel 缓存解析后传入 */
  @Param senderRole: string = '';
  /** 文件消息『打开』回调 (父级按 Document 类型打开查看器文档预览) */
  @Param onOpenDocument: () => void = () => {};
  @Param onLongPress: (msg: TGMessage) => void = () => {};
  // R56 修复: 普通变量 → @Param (V2 语义, @Prop 仅 V1 有效) — MessageRow 是 @ReusableV2 组件,
  // 复用路径下普通变量不随父级更新 → 多选模式切换后行 UI 不刷新 (勾选框不显示/选中态不更新 = 无效反应)
  @Param selectMode: boolean = false;
  @Param isSelected: boolean = false;
  @Param onSelectToggle: (id: number) => void = () => {};
  /** 右键菜单动作 (与长按菜单共用 HistoryPanel.handleMenuAction) */
  @Param onMenuAction: (type: string) => void = () => {};
  /** 打开完整菜单 (⋯ 按钮 → 居中 MessageMenu) */
  @Param onOpenFullMenu: (msg: TGMessage) => void = () => {};
  /** 点击回复引用条 → 跳转到原消息 */
  @Param onReplyJump: (msg: TGMessage) => void = () => {};
  /** 点击发送者名字 → 查看资料 (userId) */
  @Param onOpenSenderProfile: (userId: number) => void = () => {};
  /** 点击某 reaction emoji (打开反应者列表)。参数: messageId, emoji, customEmojiId (自定义反应 id, 普通反应为空串) */
  @Param onReactionClick: (messageId: number, emoji: string, customEmojiId: string) => void = () => {};
  /** 快速添加 reaction (hover 快捷条)。参数: messageId, emoji */
  @Param onAddReaction: (messageId: number, emoji: string) => void = () => {};
  /** 实体动作路由透传 (mention/hashtag/bot_command → HistoryPanel) */
  @Param onEntityAction: (kind: string, value: string) => void = () => {};
  /** 12-3: 文本选区变化上抛 (全文偏移 → HistoryPanel 记录, 供菜单「引用」优先消费) */
  @Param onSelChange: (start: number, end: number) => void = () => {};
  /** 12-3: 选择菜单「引用所选」(全文偏移 → HistoryPanel 按选区截取原文作 quote) */
  @Param onQuoteSel: (start: number, end: number) => void = () => {};
  /** 点击转发来源 → 跳转到原始聊天/消息 (fwdFrom) */
  @Param onForwardJump: (msg: TGMessage) => void = () => {};
  /** 点击✓✓已读标记 → 查看已读者列表 */
  @Param onShowReaders: (chatId: number, messageId: number) => void = () => {};
  /** F07: 点击「已编辑」标记 → 编辑历史面板 (透传给 MessageBubble; HistoryPanel 路由) */
  @Param onEditHistory: (chatId: number, messageId: number) => void = () => {};
  /** 通话记录气泡点击 → 回拨 (透传给 MessageBubble → TGCallBubble onClick; 回拨路由由 HistoryPanel handleCallClick 接入) */
  @Param onCallClick: (msg: TGMessage) => void = () => {};
  /** 通话气泡右键菜单「视频通话」→ 视频回拨 (R28 FIX-J3: 透传给 TGCallBubble onCallVideo; 路由由 HistoryPanel 接入) */
  @Param onCallVideoClick: (msg: TGMessage) => void = () => {};
  /** 群通话服务消息点击 → 加入/查看面板 (video_chat_started/scheduled、group_call、video_chat_invite;
   *  FIX-37c: 由 HistoryPanel handleGroupCallClick 接入 GroupCallPanel) */
  @Param onGroupCallClick: (msg: TGMessage) => void = () => {};
  /** 跳转高亮目标消息 id (搜索/回复跳转后短暂高亮, 0=不高亮) */
  @Param highlightId: number = 0;
  /** 请求发送者角色 (HistoryPanel 缓存/去重; 懒加载 — 仅可见行触发) */
  @Param onRequestSenderRole: (userId: number) => void = () => {};

  /** 服务消息右键/长按菜单: 仅复制文案 (服务消息无操作类条目, 复制走 HistoryActions 'copy' 同链路) */
  @Builder
  serviceMenu() {
    // 对象字面量直传 (按引用 — arkts-builder.md:119): 字段直接引用本组件状态/回调
    MessageRowServiceMenu({
      msg: this.msg,
      selectMode: this.selectMode,
      canEditMedia: undefined,  // 未注入 → 菜单 onAppear 预热查询 (menuCanEditMedia)
      canBeEdited: undefined,   // 未注入 → 菜单 onAppear 预热查询 (menuCanBeEdited)
      rs: (key: string, fallback: string): string => rsText(this.getUIContext(), key, fallback),
      onMenuAction: (type: string): void => {
        this.onMenuAction(type);
      }
    })
  }

  /** PC 右键上下文菜单 (跟随鼠标, tdesktop 行为; 条目与长按菜单 MessageMenu.buildMenuItems 对齐) */
  @Builder
  contextMenu() {
    // 对象字面量直传 (按引用 — arkts-builder.md:119): 字段直接引用本组件状态/回调
    MessageRowContextMenu({
      msg: this.msg,
      selectMode: this.selectMode,
      canEditMedia: undefined,  // 未注入 → 菜单 onAppear 预热查询 (menuCanEditMedia)
      canBeEdited: undefined,   // 未注入 → 菜单 onAppear 预热查询 (menuCanBeEdited)
      rs: (key: string, fallback: string): string => rsText(this.getUIContext(), key, fallback),
      onMenuAction: (type: string): void => {
        this.onMenuAction(type);
      }
    })
  }

  /** F11 (R54): 消息拖拽转发预览 (ui-design-spec 19.3「消息 → 会话行」转发; tdesktop
   *  拖拽气泡语义: 消息摘要小气泡)。摘要取 文本 > 媒体标题 > 文件名, 空则仅箭头符号
   *  (贴纸/骰子等无文本媒体); 单行省略由 maxLines+Ellipsis 承担, 无需截断。
   *  命名 dragPreviewBuilder 避开 CustomComponent 内置 dragPreview 属性 (R54 编译实测) */
  @Builder
  dragPreviewBuilder(msg: TGMessage) {
    Column() {
      Row() {
        Text('↩')
          .fontSize(13)
          .fontColor(Color.White)
          .margin({ right: 5 })
        Text(msg.text.length > 0 ? msg.text
          : (msg.mediaCaption.length > 0 ? msg.mediaCaption
            : (msg.mediaFileName.length > 0 ? msg.mediaFileName : '')))
          .fontSize(13)
          .fontColor(Color.White)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .padding({ left: 12, right: 12, top: 7, bottom: 7 })
      .backgroundColor($r('app.color.pc_accent'))
      .borderRadius(12)
      .constraintSize({ maxWidth: 260 })
    }
    .padding(8)
  }

  /** 滑回复可用性 (契约 §2.5 边界): 多选态 / 服务消息 / 频道只读或禁言 (canSendMessages=false)
   *  → 手势 direction 置 PanDirection.None 真禁用; 会话未入缓存 (undefined) 保守放行 (menuCan* 同语义) */
  private swipeEnabled(): boolean {
    if (this.selectMode) return false;
    if (this.msg.serviceAction.length > 0 || this.msg.mediaType === MessageType.Service) return false;
    const chat = menuChat(this.msg);
    return chat === undefined || chat.canSendMessages;
  }

  /** 滑回复气泡位移 (vp): 入站左滑气泡右移 / 出站右滑气泡左移 (UI §3.1 跟手图) */
  private swipeBubbleX(): number {
    return this.msg.isOutgoing ? -this.swipeOffset : this.swipeOffset;
  }

  /** ↩ 指示透明度: 由 offset 驱动, 72vp 触达时 =1 (UI §3.1) */
  private swipeIndicatorOpacity(): number {
    return Math.min(this.swipeOffset / REPLY_SWIPE_TRIGGER, 1);
  }

  build() {
    Stack() {
      // 跳转高亮 (搜索/回复跳转后 1.8s 淡出, tdesktop 行为)
      if (this.highlightId > 0 && this.msg.id === this.highlightId) {
        Column()
          .width('100%')
          .height('100%')
          .backgroundColor($r('app.color.pc_selected_bg'))
          .opacity(0.5)
      }
      if (this.msg.serviceAction.length > 0 || this.msg.mediaType === MessageType.Service) {
        // 服务消息: 居中灰字 (tdesktop service message, 入群/建群/置顶等)
        // 双条件: serviceAction 带图标文案; 仅 Service 无 action 的类型 (~30 处, 过期/支付/礼物等)
        // 由 serviceText() default 分支兜底显示 mapper 填写的 text
        Text(serviceText(this.msg, this.resolvedServiceNames, this.pinSummary, (key: string, fallback: string, ...args: Array<string | number>): string => rsText(this.getUIContext(), key, fallback, ...args)))
          .fontSize(12)
          .fontColor($r('app.color.pc_text_hint'))
          .backgroundColor($r('app.color.pc_bg'))
          .borderRadius(8)
          .padding({ left: 10, right: 10, top: 3, bottom: 3 })
          .alignSelf(ItemAlign.Center)
          .margin({ top: 4, bottom: 4 })
          // 服务消息点击: pin 跳转被钉消息; 群通话服务消息 → 打开群通话面板 (FIX-37c)
          .onClick(() => {
            // 多选模式: 与其余内容动作同门让位给行 onClick 切换选中
            if (this.selectMode) return;
            // M24: pin 服务消息点击 → 跳转到被钉消息 (jumpToMessage 内部处理锚点重载/失败 toast; 非 pin 消息不响应)
            if (this.msg.serviceAction === 'pin_message') {
              const targetId: number = this.msg.pinnedMessageId ?? 0;
              if (targetId <= 0) return;
              History.getInstance().jumpToMessage(targetId);
              return;
            }
            // FIX-37c: 语音聊天/直播服务消息 → 打开 GroupCallPanel (加入/倒计时);
            // 结束消息 (video_chat_ended) 无加入语义, 不响应
            const a: string = this.msg.serviceAction;
            if (a === 'video_chat_started' || a === 'video_chat_scheduled' ||
              a === 'group_call' || a === 'video_chat_invite') {
              this.onGroupCallClick(this.msg);
            }
          })
          // 服务消息长按 → 复制文本菜单 (右键同款 serviceMenu; 绑定在服务分支内, 普通消息不受影响)
          .bindContextMenu(this.serviceMenu, ResponseType.LongPress)
      } else {
        Row() {
        // 02-1 连续消息合并: 头像仅组尾显示 (attachNext=true=非组尾 → 隐藏;
        // tdesktop 组内头像只画一次, 位于组内最后一条消息旁)
        if (!this.msg.isOutgoing && this.msg.attachNext !== true) {
          // 发送者头像 (照片头像, PC 对照清单; 出站无头像)
          // - 私聊/密聊: PCAvatar 按会话 chatId 取 (AvatarLoader 会话头像缓存, 未就绪首字母占位)
          // - 群聊/频道: 按发送者 user id 取 (AvatarLoader 用户头像缓存, 未就绪/失败回退首字母)。
          //   PCAvatar 仅支持 chat 键控, 群聊发送者头像此处内联渲染 (复用父不能嵌 @ReusableV2 子组件)
          // 组尾 (attachPrev=true) 头像下沉到底部对齐最后一条消息底边 — 组内多行时顶部对齐会悬空;
          // 单条消息保持既有顶部对齐 (视觉与旧版一致, 不做无关改动)
          if (isPrivateChat(this.msg.dialogId)) {
            PCAvatar({ dialogId: this.msg.dialogId, title: this.displaySender(), avatarSize: 36 })
              .margin({ right: 8 })
              .alignSelf(this.msg.attachPrev === true ? ItemAlign.End : ItemAlign.Start)
          } else {
            Stack() {
              if (this.senderAvatarSrc.length > 0) {
                Image(toFileUri(this.senderAvatarSrc))
                  .width(36)
                  .height(36)
                  .borderRadius(18)
                  .objectFit(ImageFit.Cover)
                  // 按显示尺寸 2x 解码 (与 PCAvatar 一致, 高 DPI 清晰且省内存)
                  .sourceSize({ width: 72, height: 72 })
              } else {
                Text(this.displaySender().length > 0
                  ? String.fromCodePoint(this.displaySender().codePointAt(0) ?? 0x3F).toUpperCase()
                  : '?')
                  .width(36)
                  .height(36)
                  .fontSize(15)
                  .fontColor(Color.White)
                  .fontWeight(FontWeight.Medium)
                  .textAlign(TextAlign.Center)
                  .backgroundColor(avatarColor(this.msg.fromId))
                  .borderRadius(18)
              }
            }
            .width(36)
            .height(36)
            .margin({ right: 8 })
            .alignSelf(this.msg.attachPrev === true ? ItemAlign.End : ItemAlign.Start)
          }
        }

        Column() {
          // 滑回复层 (UI §3.4: 手势绑气泡内容容器非整行 — 整行含头像, 滑头像不应回复):
          // Stack 先声明 ↩ 指示 (底层, 不占布局, 气泡平移让位后露出); 内层 Column 承载平移
          Stack({ alignContent: this.msg.isOutgoing ? Alignment.End : Alignment.Start }) {
            if (this.swipeOffset > 0) {
              Text('↩')
                .fontSize(18)
                .fontWeight(FontWeight.Medium)
                .fontColor($r('app.color.pc_accent'))
                .opacity(this.swipeIndicatorOpacity())
                .margin({ left: this.msg.isOutgoing ? 0 : 8, right: this.msg.isOutgoing ? 8 : 0 })
            }
            Column() {
          // 多选模式复选框
          if (this.selectMode) {
            Text(this.isSelected ? '☑' : '☐')
              .fontSize(20)
              .fontColor(this.isSelected ? $r('app.color.pc_accent') : $r('app.color.pc_text_hint'))
              .margin({ right: 6 })
              // 复选框贴行端 (tdesktop 多选语义: 出站贴行尾 / 入站贴行首);
              // 此前 alignSelf(Center) 在 Column 交叉轴 = 水平居中, 复选框悬于气泡上方中部
              .alignSelf(this.msg.isOutgoing ? ItemAlign.End : ItemAlign.Start)
          }
          // 发送者块 (发送者名/回复引用/转发/via; 组件化拆分 → TGSenderBlock)
          // 02-1 连续消息合并: 名字仅组首显示 (attachPrev=true=组内非首条 → 传空隐藏名字行;
          // 回复/转发/via 块不受影响 — tdesktop 组内每条消息的引用头独立保留)
          TGSenderBlock({
            senderName: this.msg.attachPrev === true ? '' : this.displaySender(),
            // 02-20 发送者名 7 色板 (PC senderNameColor 算法): 按 fromId 定色, 空串由组件回退 pc_accent
            senderNameColor: senderNameColor(this.msg.fromId),
            // 群成员角色徽标 (owner→👑 / admin→⚙ / rank 文本→灰标签)
            senderRole: this.senderRole ?? '',
            // R63 N-3: 发送者徽标 (Verified ✓ 同 TGDialogRow 蓝勾; Premium ★ 同资料页)
            senderVerified: this.senderVerified,
            senderPremium: this.senderPremium,
            fromId: this.msg.fromId,
            isOutgoing: this.msg.isOutgoing,
            hasReply: this.msg.replyInfo !== undefined && this.msg.replyInfo !== null,
            replyUserName: (this.msg.replyInfo !== undefined && this.msg.replyInfo !== null) ? this.msg.replyInfo.userName : '',
            replyText: (this.msg.replyInfo !== undefined && this.msg.replyInfo !== null) ? this.msg.replyInfo.text : '',
            replyToMsgId: this.msg.replyToMsgId,
            // R63 N-1: 回复条媒体缩略图/类型图标数据 (HistoryReply.fill 同步填充 minithumb)
            replyMediaType: (this.msg.replyInfo !== undefined && this.msg.replyInfo !== null)
              ? this.msg.replyInfo.mediaType : MessageType.Text,
            replyThumbUri: (this.msg.replyInfo !== undefined && this.msg.replyInfo !== null)
              ? (this.msg.replyInfo.thumbUri ?? '') : '',
            // F07 (R49): 回复故事 (messageReplyToStory) — mapper 分离到 replyStoryRef
            // (Media.ets:385), 不写 storyRef; 回复条渲染「📱 Story」chip (replyInfo=
            // undefined → hasReply=false, 普通引用条不渲染, 两条互斥不重叠)
            hasReplyStory: this.msg.replyStoryRef !== undefined && this.msg.replyStoryRef !== null,
            replyStoryPosterChatId: (this.msg.replyStoryRef !== undefined && this.msg.replyStoryRef !== null)
              ? this.msg.replyStoryRef.posterChatId : 0,
            replyStoryId: (this.msg.replyStoryRef !== undefined && this.msg.replyStoryRef !== null)
              ? this.msg.replyStoryRef.storyId : 0,
            // F06 (R48 A02 Q1/A12 Q1): R22 12-2b 接线 — 引用块片段优先显示 + match/stale
            // 原文匹配高亮 (服务端 textQuote; Media.ets:372-377 已映射, 此前断传恒走 'none' 分支)
            quoteText: this.msg.replyQuoteText ?? '',
            quotePosition: this.msg.replyQuotePosition ?? 0,
            hasForward: this.msg.fwdFrom !== undefined && this.msg.fwdFrom !== null,
            fwdFromName: (this.msg.fwdFrom !== undefined && this.msg.fwdFrom !== null)
              ? (this.resolvedFwdName.length > 0 ? this.resolvedFwdName :
                (this.resolvedFwdTitle.length > 0 ? this.resolvedFwdTitle :
                  (this.msg.fwdFrom.fromName.length > 0 ? this.msg.fwdFrom.fromName :
                    (this.msg.fwdFrom.fromChatTitle.length > 0 ? this.msg.fwdFrom.fromChatTitle : rsText(this.getUIContext(), 'unknown', '未知'))))) : '',
            fwdSignature: (this.msg.fwdFrom !== undefined && this.msg.fwdFrom !== null) ? (this.msg.fwdFrom.signature ?? '') : '',
            hasViaBot: this.msg.viaBotId > 0,
            viaBotName: this.viaBotName,
            // 多选模式: 发送者资料/回复跳转/转发跳转让位给切换选中
            onSenderClick: (userId: number): void => {
              if (this.selectMode) return;
              this.onOpenSenderProfile(userId);
            },
            onReplyJump: (): void => {
              if (this.selectMode) return;
              this.onReplyJump(this.msg);
            },
            onForwardJump: (): void => {
              if (this.selectMode) return;
              this.onForwardJump(this.msg);
            },
            // F07 (R49): 回复故事 chip 点击 → 打开故事查看器 (故事无消息 id, 不可 getMessage
            // 跳转; 复用 MessageRowContent.onOpenStory 同款 OpenStories 事件路由)
            onReplyStoryJump: (): void => {
              if (this.selectMode) return;
              const ref = this.msg.replyStoryRef;
              if (ref === undefined || ref === null) return;
              const storyPayload: Record<string, Object> = {
                'chatId': ref.posterChatId, 'storyId': ref.storyId, 'isSelf': false,
              };
              NotificationCenter.getInstance().post(TGEvent.OpenStories, storyPayload);
            }
          })
          // 消息内容区 (骰子/贴纸/媒体/文本气泡 + 内联键盘 + 置顶/受限标记; 文件级 @Builder → MessageRowContent)
          // 对象字面量直传 (按引用 — arkts-builder.md:119): 方法返回值属按值传递不刷新 (:210),
          // 字面量字段直接引用本组件状态/回调, 消息更新/复用后 @Builder 内 UI 跟随最新值
          MessageRowContent({
            msg: this.msg,
            selectMode: this.selectMode,
            rs: (key: string, fallback: string, ...args: Array<string | number>): string =>
              rsText(this.getUIContext(), key, fallback, ...args),
            showTime: this.isHover,
            maxWidth: this.rowW,
            // R14 收口 (34-2): 故事消息卡片数据链 (mapper 已填 storyRef) + 点击路由查看器 (318 事件)
            storyRef: this.msg.storyRef,
            onOpenStory: (posterChatId: number, storyId: number): void => {
              // ArkTS: 嵌套字面量需显式类型 (Record 引号键; 消费方按索引读 chatId/storyId/isSelf)
              const storyPayload: Record<string, Object> = {
                'chatId': posterChatId, 'storyId': storyId, 'isSelf': false,
              };
              NotificationCenter.getInstance().post(TGEvent.OpenStories, storyPayload);
            },
            // 12-3: 文本选区变化/「引用所选」透传 (→ HistoryPanel)
            onSelChange: (start: number, end: number): void => {
              this.onSelChange(start, end);
            },
            onQuoteSel: (start: number, end: number): void => {
              this.onQuoteSel(start, end);
            },
            onOpenDocument: (): void => {
              this.onOpenDocument();
            },
            onReactionClick: (messageId: number, emoji: string, customEmojiId: string): void => {
              this.onReactionClick(messageId, emoji, customEmojiId);
            },
            onResend: (): void => {
              this.onMenuAction('resend');
            },
            onShowReaders: (chatId: number, messageId: number): void => {
              showReadersGate(this.getUIContext(), chatId, messageId, this.onShowReaders);
            },
            // F07: 已编辑标记 → 编辑历史面板 (HistoryPanel 路由)
            onEditHistory: (chatId: number, messageId: number): void => {
              this.onEditHistory(chatId, messageId);
            },
            // R56 H1: 频道帖评论入口 (与 MediaBubble.openComments 同链: getSupergroupFullInfo
            // 取 linked_chat_id → UiStore.openChat 跳转讨论群线程根消息; MediaBubble 内部自处理,
            // 文本消息经本回调路由)
            onOpenComments: (msg: TGMessage): void => {
              TDLibService.getInstance().getSupergroupFullInfo(msg.dialogId).then((full: Record<string, Object>): void => {
                const linked: number = (full['linked_chat_id'] as number) ?? 0;
                // chat_id 群/频道为负 (TDLib supergroupFullInfo.linked_chat_id 即讨论群 chat id),
                // 只拒绝 0 (未关联); <=0 会把恒为负的合法讨论群链接全部拦掉 → 评论入口必 toast
                if (linked === 0) {
                  this.getUIContext().getPromptAction().showToast(
                    { message: rsText(this.getUIContext(), 'media_no_discussion', '该频道未关联讨论群组') });
                  return;
                }
                // P0 打开链收敛 (契约 REFACTOR §4.2): 直调 UiStore.openChat 唯一入口, 不再 post(OpenChat) 扇出;
                // UiStore @Trace 真源 + generation, 冷启动/窗口期不丢 (取代 sticky fanout 语义);
                // messageId 附带跳转讨论群线程根消息
                UiStore.getInstance().openChat(linked, msg.id, 'comments:open');
              }).catch((): void => {
                this.getUIContext().getPromptAction().showToast(
                  { message: rsText(this.getUIContext(), 'media_comments_failed', '无法打开评论') });
              });
            },
            onCallClick: (msg: TGMessage): void => {
              this.onCallClick(msg);
            },
            onCallVideoClick: (msg: TGMessage): void => {
              this.onCallVideoClick(msg);
            },
            onEntityAction: (kind: string, value: string): void => {
              this.onEntityAction(kind, value);
            },
            onMenuAction: (type: string): void => {
              this.onMenuAction(type);
            },
            onKeyboardButton: (btn: TGKeyboardButton): void => {
              handleKeyboardButton(this.getUIContext(), this.msg, btn);
            }
          })
          // 多选模式: 行尾补消息时间戳 (tdesktop 多选时显示时间; 与 hover 时间同款 formatClock)
          // 出站/入站统一右对齐到内容列右缘 (= 气泡右缘; 出站行整体 End 对齐即行尾)。
          // 原入站分支的 Row+layoutWeight(1)+justifyContent(End) 在 Column 内 layoutWeight 是
          // 垂直权重、推不到行尾, 两分支 alignSelf(Center) 反把时间戳水平居中于气泡上方 —
          // 收敛为单分支右对齐
          if (this.selectMode) {
            Text(formatClock(this.msg.date))
              .fontSize(11)
              .fontColor($r('app.color.pc_text_hint'))
              .margin({ left: 6 })
              .alignSelf(ItemAlign.End)
          }
            }
            .alignItems(HorizontalAlign.Start)
            // 滑回复平移: 无 .animation — 手势逐帧必须跟手 (隐式动画滞后发飘, TGDialogRow 同款约束);
            // 回弹由 onActionEnd 的 animateTo 显式处理
            .offset({ x: this.swipeBubbleX() })
          }
        }
        // 滑回复起点守卫 (坑#19 F1): 按下位置全局 x — 与 rowGlobalX 同窗口坐标系 (差值即行内按下
        // 起点 x)。必须 Down 时记录: PanGesture 识别需 48vp 位移, 识别时 finger 已离开起点, 用识别时
        // 位置判 x>24vp 守卫会让出站长文本左缘 (气泡左缘 x<24vp) 按下右滑误越守卫触发回复。
        // 绑手势同列 (内容列), 每次起势必有 Down 先到, 值恒新鲜; 子级触控无 stopPropagation (项目
        // 惯例), 气泡内任意按下均能记录; 记录本身不消费事件, 不影响手势识别
        .onTouch((event: TouchEvent) => {
          if (event.type === TouchType.Down && event.touches.length > 0) {
            this.swipeDownGlobalX = event.touches[0].windowX;
          }
        })
        // 手势单树 (坑#17: 连续 .gesture 后写覆盖前写, 双击/长按会被三击手势吃掉; 现全部收进
        // 一棵 Exclusive GestureGroup): LongPress 优先于 Pan 起势, Pan 起势后长按自动失败 (UI §3.4);
        // build 内联构造 — 生命周期回调中构造手势对象返回 undefined 闪退, 且 @ReusableV2
        // 复用路径下字段初始化器不重跑
        .gesture(
          GestureGroup(GestureMode.Exclusive,
            LongPressGesture({ repeat: false, duration: 400 })
              .onAction(() => {
                if (this.selectMode) return;
                // 服务消息长按由子级服务分支独占 (bindContextMenu LongPress), 行级长按让位
                if (this.msg.serviceAction.length > 0 || this.msg.mediaType === MessageType.Service) return;
                // 长按弹出菜单触觉反馈
                Haptics.getInstance().heavy();
                this.onLongPress(this.msg);
              }),
            // 滑回复 (契约 §2.5 / UI §3.4): distance≥48vp 让位 List 竖滑 (坑#18);
            // 多选态/服务消息/频道只读/禁言 → PanDirection.None 真禁用 (TGDialogRow 同款)
            this.swipeEnabled()
              ? PanGesture({ fingers: 1, direction: PanDirection.Horizontal, distance: 48 })
                .onActionStart(() => {
                  // 坑#19 (F1): 起点守卫用按下位置 (swipeDownGlobalX, 内容列 onTouch Down 记录)
                  // 而非识别时位置 — PanGesture 识别需 48vp 位移, 识别时 finger 已离开起点: 出站
                  // 长文本气泡左缘 (x<24vp) 按下右滑, 识别时位置已越守卫, 误触发回复并抢左缘
                  // 返回手势。swipeDownGlobalX 与 rowGlobalX 同窗口坐标系, 差值即行内按下起点 x;
                  // 入站内容列起始 x≈56vp (头像列后) 恒 >24 不拦; 出站/组内行 (attachNext 无头像,
                  // 内容列起始 x=12) 左缘 12vp 按下 → 守卫拦截, 回复不触发、左缘热区不抢
                  this.swipeArmed = false;
                  this.swipeValid = (this.swipeDownGlobalX - this.rowGlobalX) > REPLY_SWIPE_START_X;
                  if (this.swipeValid) this.swipeOffset = 0;
                })
                .onActionUpdate((event: GestureEvent) => {
                  if (!this.swipeValid) return;
                  // 入站左滑 / 出站右滑: 有效方向位移钳 ≥0, 反向滑动不跟手不触发
                  const p: number = this.msg.isOutgoing ? event.offsetX : -event.offsetX;
                  this.swipeOffset = p > 0 ? p : 0;
                  // 72vp 触达: 锁存 swipeArmed (F2: haptic 不再随触达即时振动 — 触达后回退
                  // <72vp 松手不命中却已振动 = 反馈与动作错位; 振动延至 onActionEnd 命中判定后,
                  // 锁存与命中判定对齐; ↩ 指示 opacity 仍由 offset 驱动, 触达即满显)
                  if (!this.swipeArmed && this.swipeOffset >= REPLY_SWIPE_TRIGGER) {
                    this.swipeArmed = true;
                  }
                })
                .onActionEnd(() => {
                  if (!this.swipeValid) {
                    this.swipeOffset = 0;
                    return;
                  }
                  const hit: boolean = this.swipeOffset >= REPLY_SWIPE_TRIGGER;
                  // 坑#18: 未达阈值回弹不进回复; 达阈值归位同时进入回复
                  this.getUIContext().animateTo({ duration: 180, curve: Curve.EaseOut }, () => {
                    this.swipeOffset = 0;
                  });
                  if (hit) {
                    // F2: haptic 延至命中判定后 — 松手时仍 ≥72vp 才振动 (振动次数=命中次数;
                    // 触达后回退 <72vp 松手 → hit=false → 不振动, 与契约 §2.5 振动语义对齐)
                    Haptics.getInstance().medium();
                    // 松手进入回复: 与菜单 'reply' 同链路 (HistoryPanel: onMenuAction → menuMsg
                    // → HistoryActions.setReplyTo → History.startReply; UI §3.3 复用回复条, 不新做)
                    this.onMenuAction('reply');
                  }
                })
                .onActionCancel(() => {
                  // 被 List 竖滑抢占中断: 立即复位 (TGDialogRow 同款)
                  this.swipeOffset = 0;
                  // F2③ 防御: 触达锁存一并复位, 防中断后残留 (下一起势 onActionStart 也会复位, 双保险)
                  this.swipeArmed = false;
                })
              : PanGesture({ fingers: 1, direction: PanDirection.None, distance: 1000 }),
            // 三击选中消息 (声明在双击前: 三击时优先于 count:2 识别)
            TapGesture({ count: 3 })
              .onAction(() => {
                // 多选模式: 行点击已负责切换选中, 三击不重复处理
                if (this.selectMode) return;
                // 服务消息不可选中 (与勾选框/全选语义对齐, HistoryPanel.allSelectableIds 同门)
                if (this.msg.serviceAction.length > 0 || this.msg.mediaType === MessageType.Service) return;
                // 进入多选模式并选中本条 ('select' 菜单动作同链路 → HistoryActions.enterSelect)
                this.onMenuAction('select');
              }),
            // 双击快捷动作 (15-2, PC chatQuickAction 三选 — 动作实时读 AppConfig 不缓存 @Local:
            // 'reply' 打开回复 / 'react' 切换收藏反应 / 'none' 无动作; R13: 自己的文本消息=编辑优先;
            // 22-6: 密聊不可编辑/无反应 → 落入快捷动作分支)
            TapGesture({ count: 2 })
              .onAction(() => {
                if (this.selectMode || this.msg.isMedia) return;
                // 服务消息不可回复 (与三击选中/右键菜单守卫同门)
                if (this.msg.serviceAction.length > 0 || this.msg.mediaType === MessageType.Service) return;
                // R13 03-6 双击编辑: 自己的文本消息 → 编辑 (PC 语义, 优先于快捷动作;
                // 与菜单「编辑」动作同链路 onMenuAction('edit'); 22-6: 密聊不可编辑 → 排除)
                if (this.msg.isOutgoing && this.msg.text.length > 0 && !menuIsSecretChat(this.msg)) {
                  this.onMenuAction('edit');
                  return;
                }
                const action = AppConfig.getInstance().doubleClickAction;
                if (action === 'react') {
                  // 22-6: 密聊无反应能力 → react 动作排除, 双击不响应 (密聊内仅回复有效)
                  if (menuIsSecretChat(this.msg)) return;
                  const fav = AppConfig.getInstance().favoriteReaction;
                  this.onAddReaction(this.msg.id, fav.length > 0 ? fav : '❤');
                } else if (action === 'reply') {
                  this.onMenuAction('reply');
                }
                // 'none': 无动作
              })
          )
        )
        // B11: 选中气泡染色 (tdesktop 多选高亮: 内容块圆角底色 + 1.5vp 强调描边;
        // 描边宽度恒定仅换色, 防 0↔1.5 切换致布局抖动)。
        // 不挂 .animation — 本内容列是滑回复 offset (内层气泡列 :621) 的祖先, 隐式动画会按
        // 180ms 插值逐帧 offset 变化 → 手势跟手发飘 (坑: 属性动画刷新标脏队列全部节点,
        // 父级 animation 作用于子组件属性变化; TGDialogRow 445-446 / TGSwipeActionIndicator
        // 同款约束「动画仅限指示器, 整行 offset 必须跟手」); 选中高亮即时切换, 行为同 TGDialogRow)
        .backgroundColor(this.selectMode && this.isSelected ? $r('app.color.pc_selected_bg') : Color.Transparent)
        .borderRadius(12)
        .border({ width: 1.5, color: this.selectMode && this.isSelected ? $r('app.color.pc_accent') : Color.Transparent })
        }
        .width('100%')
        .justifyContent(this.msg.isOutgoing ? FlexAlign.End : FlexAlign.Start)
        // 02-1 连续消息合并: 组内行收紧垂直间距 (组内气泡间距 2vp, 组间保持 6vp;
        // 服务消息/日期分隔行无 attach 标记 → 恒 3/3, 与旧行为一致)
        .padding({ left: 12, right: 12, top: this.rowPadTop(), bottom: this.rowPadBottom() })
        // 实测行宽 (消息可用宽度; 透传给 StickerBubble 作贴纸尺寸上限; Length→number 兜底转换)
        .onAreaChange((oldValue: Area, newValue: Area) => {
          const w = newValue.width;
          this.rowW = typeof w === 'number' ? w : (Number.parseFloat(w as string) || 0);
          // 坑#19 起点守卫: 记录行左缘全局 x (Area.globalPosition 相对窗口, 与 fingerList.globalX 同源)
          const gp = newValue.globalPosition;
          this.rowGlobalX = (gp !== undefined && typeof gp.x === 'number') ? gp.x : 0;
        })
        .onClick((event: ClickEvent) => {
          if (this.selectMode) {
            // 多选模式: 行内任意点击切换选中 (子元素内容动作已在各回调入口让位)
            // 服务消息不可选中 (与勾选框/全选语义对齐, HistoryPanel.allSelectableIds 同门;
            // 否则无勾选框的服务行可被点选入 selectedIds → 批量计数虚高/批量删除带服务消息失败)
            if (this.msg.serviceAction.length > 0 || this.msg.mediaType === MessageType.Service) return;
            this.onSelectToggle(this.msg.id);
          }
        })

        // hover 快速反应条 (tdesktop 悬停 emoji 快捷反应; 末尾➕打开完整反应选择器; 组件化拆分 → MessageRowHoverBar)
        // 22-6: 密聊 (ChatType.Secret) 无反应能力, 整条快捷条隐藏 (tdesktop 密聊悬停无反应条;
        // 回复仍可由双击/右键菜单进入, 不损失语义)
        if (this.isHover && !this.selectMode && !menuIsSecretChat(this.msg)) {
          MessageRowHoverBar({
            msg: this.msg,
            // 回复按钮仅群聊入站消息且会话可发送消息时显示 (M19, tdesktop 对照; 判定见 canShowHoverReply)
            canShowReply: canShowHoverReply(this.msg),
            onAddReaction: (messageId: number, emoji: string): void => {
              this.onAddReaction(messageId, emoji);
            },
            onOpenFullMenu: (msg: TGMessage): void => {
              this.onOpenFullMenu(msg);
            },
            onMenuAction: (type: string): void => {
              this.onMenuAction(type);
            }
          })
        }
      }
    }
    .width('100%')
    .onHover((isHover: boolean) => {
      this.isHover = isHover;
    })
    // F11 (R54): 消息拖拽转发源 (ui-design-spec 19.1/19.3「拖拽(消息)→转发到其他会话」;
    // onDragStart 发布 UDMF ApplicationDefinedRecord (MessageDragData 载荷含源会话 id + 消息 id),
    // 目标 = DialogsScreen 会话行 onDrop (同契约消费)。守卫与交互语义对齐:
    // - 服务消息不可转发 (与右键菜单 forward 项同门, 服务分支无可转发内容)
    // - 多选态让位 (行点击切换选中, 批量拖拽语义未接 — 简化子集, 见 status-F11.md)
    // - menuCanForward 同门 (密聊/受保护内容/通话记录消息不可转发, 与菜单项一致)
    // 预览: 返回本组件 @Builder (摘要小气泡); 拖拽期间原行保持可见 (不启用
    // autoHideComponentUniqueIds, 消息列表逐行隐藏会让列表留白抖动)
    .onDragStart((event: DragEvent): CustomBuilder | void => {
      if (this.selectMode) return;
      if (this.msg.serviceAction.length > 0 || this.msg.mediaType === MessageType.Service) return;
      if (!menuCanForward(this.msg)) return;
      // setData (官方语义): 仅接受 UDMF UnifiedData; 载荷构造见 MessageDragData.build
      event.setData(MessageDragData.build(this.msg.dialogId, this.msg.id));
      return this.dragPreviewBuilder(this.msg);
    })
    // 服务消息分支右键菜单: 仅复制文本 (条件与上方服务渲染分支一致: serviceAction 或 Service 类型;
    // 长按菜单在服务 Text 分支内单独绑定, 两分支共用 serviceMenu; 多选态切换由菜单内部
    // selectMode 分支完成 (R22 45-2), 绑定层不感知)
    .bindContextMenu((this.msg.serviceAction.length > 0 || this.msg.mediaType === MessageType.Service) ? this.serviceMenu : this.contextMenu, ResponseType.RightClick)
    // 双击/三击/长按/滑回复已收进气泡内容列的单棵 GestureGroup (坑#17), 见上方 build 内容区
  }
}

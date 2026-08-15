// R64-2a: 自 pc/history/MessageRowContent.ets 迁入 (纯移动)
/**
 * MessageRow 消息内容区 (拆分自 pc/history/MessageRow.ets)。
 * 职责: 气泡区渲染 (骰子/贴纸/大 emoji/媒体/文本, 按消息类型分发到各 Bubble 组件)
 * + 键盘区 (内联键盘/回复键盘/请求回复提示) + 置顶/受限提示标记。
 * R37 FIX-18: 键盘按钮动作处理 (handleKeyboardButton) 与 23-3 Request* 弹窗选择器已
 * 拆分至 KeyboardButtonHandler.ets, 本文件 re-export handleKeyboardButton 保持外部
 * import 路径不变; openBotUrl 从该文件导入 (SponsorCard 赞助消息行动按钮消费)。
 * 全部渲染状态/回调经 MessageRowContentParams 单对象传参 (文件级 @Builder), 不读写组件状态。
 */
import { TGMessage, MessageType, TGKeyboardButton, createBlankMessage, Dialogs, ChatType, rs } from '@tgoh/core';
import { TGSponsoredRef, sponsoredRefOf } from '@tgoh/core';
import { DiceBubble } from './DiceBubble';
import { GameBubble } from './GameBubble';
import { StickerBubble } from '../../pc/history/StickerBubble';
import { MediaBubble } from './MediaBubble';
import { MessageBubble, bubbleBgColorOf } from './MessageBubble';
import { TGInlineKeyboard, callbackLockHas, callbackLockAdd, callbackLockDelete } from '../../ui/panels/TGInlineKeyboard';
import { rsText } from './MessageRowMenus';
import { TGLinkRouter } from '@tgoh/core';
import { ChatThemeStore } from '@tgoh/core';
import { NotificationCenter, TGEvent } from '@tgoh/core';
import { TDLibService } from '@tgoh/core';
import { common } from '@kit.AbilityKit';
import { promptAction, UIContext } from '@kit.ArkUI';
import { toFileUri } from '@tgoh/utils';
import { showConfirmDialog, SYM_PIN, SYM_LOCK, TGAvatar, TGVAvatar } from '@tgoh/uicomponents';
// R32 FIX-C5: 40 行 TGStoryMessageRef import 上移至此 (arkts-no-misplaced-imports: import 不得位于其他语句之后)
import { TGStoryMessageRef } from '@tgoh/core';
// R37 FIX-18: 键盘按钮动作处理已拆分至 KeyboardButtonHandler.ets (handleKeyboardButton
// 保持本文件导出面 — 外部 import 路径不变; openBotUrl 供下方 SponsorCard 行动按钮使用)
import { handleKeyboardButton, openBotUrl } from '../../pc/history/KeyboardButtonHandler';
export { handleKeyboardButton };

/** 骰子气泡最大展示宽度 (vp; DiceBubble 内部按骰子动画尺寸自适应, 此值为宽度上限) */
const DICE_MAX_WIDTH: number = 240;

/** 气泡组圆角常量 (02-1 连续消息合并): 组外角保持气泡既有半径, 组内相邻角收小 */
const BUBBLE_RADIUS_OUTER: number = 12;
const BUBBLE_RADIUS_INNER: number = 6;

/** 02-19 独立气泡小尾巴边长 (vp): 旋转 45° 方块, 对角突出 ≈0.21×边长 (tdesktop bubble_tail 图标近似) */
const BUBBLE_TAIL_SIZE: number = 14;

/**
 * 消息流 story 卡片数据 (34-2 消息流 messageStory 卡片渲染)。
 * 由数据层 (mapper/Media.ets messageStory 分支) 填充 TGMessage 上的 story 引用后,
 * MessageRow 透传本结构; 渲染: 缩略图 + 未读圆环 + 发布者名, 点击打开查看器。
 * R12 收口: 接口已上移 commons/core Models.ets (mapper 填充/卡片共用), 此处从 @tgoh/core 导入。
 */

/**
 * 23-2b: callback 按钮 in-flight 锁已上移 TGInlineKeyboard 共享注册表
 * (callbackLockHas/Add/Delete; R11 §4.1 决策落地 — 组件订阅锁变更驱动按钮 loading 视觉)。
 * key = dialogId:messageId:data (同一按钮唯一); 请求完成/失败即释放,
 * 锁存在期间同按钮重复点击直接忽略, 不重复发 getCallbackQueryAnswer。
 */

/**
 * 02-1 连续消息合并: 组圆角计算 (组首大圆角/组内小圆角/组尾大圆角, tdesktop 语义)。
 * attachPrev/attachNext 由数据层 (HistoryItemsBuilder/History.ets) 计算写入 TGMessage:
 * - attachPrev=true: 上一条与本条同组 → 本条非组首, 上两角收小
 * - attachNext=true: 下一条与本条同组 → 本条非组尾, 下两角收小
 * 未标注 (undefined) 视作单条消息 → 四角全 12, 与旧行为逐像素一致 (数据层未就绪时零影响)。
 * 消费方: MessageRowContent 文本气泡裁剪容器 — 仅文本气泡底色满铺且内容有内边距,
 * 裁剪只削背景角不伤内容; 贴纸/骰子透明底与媒体全宽状态行不入容器 (见调用点注释)。
 */
function groupBubbleRadius(msg: TGMessage): BorderRadiuses {
  const prev: boolean = msg.attachPrev === true;
  const next: boolean = msg.attachNext === true;
  return {
    topLeft: prev ? BUBBLE_RADIUS_INNER : BUBBLE_RADIUS_OUTER,
    topRight: prev ? BUBBLE_RADIUS_INNER : BUBBLE_RADIUS_OUTER,
    bottomLeft: next ? BUBBLE_RADIUS_INNER : BUBBLE_RADIUS_OUTER,
    bottomRight: next ? BUBBLE_RADIUS_INNER : BUBBLE_RADIUS_OUTER
  };
}

/**
 * R41 A9: 密聊判定 (chatType Secret)。判定链对齐原 MessageBubble.isSecretChat (R40 FIX-13,
 * 统一上移分发层后单点判定 — 文本/媒体/贴纸/骰子/游戏气泡共用):
 * Dialogs 会话缓存 chatType === ChatType.Secret (mapper Chat.ets:83-92 tdChatToTGDialog
 * 密聊分支写入); 按消息 dialogId 精确查, 会话未入缓存 (undefined) 时保守判定非密聊 —
 * 不误伤缓存未就绪的普通会话。与 TGDialogRow 锁标识/Composer isSecretChat 同源判定链。
 */
function isSecretChatOf(msg: TGMessage): boolean {
  const dlg = Dialogs.getInstance().getById(msg.dialogId);
  return dlg !== undefined && dlg.chatType === ChatType.Secret;
}

/**
 * R41 A9: 密聊气泡锁形角标 (tdesktop/Android 密聊气泡右上角锁标识; 样式复用
 * TGDialogRow.ets:275-278 锁标识: SYM_LOCK 11vp + 提示色, 与 R40 FIX-13 原
 * MessageBubble.lockBadge 逐属性一致)。
 * 分发层统一 overlay: 各气泡分支 (.overlay 附着气泡右上角) — 不参与布局
 * (气泡尺寸/文本换行零变化); 非密聊不渲染任何内容 (普通消息零影响); 无交互绑定。
 */
@Builder
function SecretLockBadge(msg: TGMessage) {
  if (isSecretChatOf(msg)) {
    SymbolGlyph(SYM_LOCK)
      .fontSize(11)
      .fontColor([$r('app.color.pc_text_hint')])
      .margin({ top: 6, right: 12 })
  }
}

/**
 * R41 A9: 独立气泡小尾巴主题化组件 (替换原内联尾巴 Column) — 旋转 45° 方块叠于底角
 * (tdesktop bubble_tail 图标近似; 尾巴色必须恒等于气泡底色 — 覆盖 12vp 圆角成尖角,
 * 色差即成接缝)。
 * 主题跟随: 订阅 ChatThemeStore.onChange 自增 themeTick (同 MessageBubble.themeTick
 * 范式), 经 MessageBubble 导出的 bubbleBgColorOf 取色 — 主题变更即时重渲染, 与气泡
 * 底色同步 (分发层 @Builder 无状态, 不自订阅则主题切换后尾巴色残留旧色)。
 */
@ComponentV2
struct BubbleTail {
  @Param msg: TGMessage = createBlankMessage();
  /** 会话表情主题变更 tick (ChatThemeStore.onChange 驱动; 仅本消息所属会话变更时自增,
   *  经 bubbleBgColorOf 的 @State 依赖 → 尾巴色重渲染; 切会话/换消息查表回落默认, 无残留) */
  @Local themeTick: number = 0;
  /** 主题变更回调 — 事件会话 == 本消息会话才自增 (归属判断读最新 this.msg) */
  private themeCb: (chatId: number) => void = (chatId: number) => {
    if (chatId === this.msg.dialogId) {
      this.themeTick++;
    }
  };

  aboutToAppear(): void {
    ChatThemeStore.instance.onChange(this.themeCb);
  }

  aboutToDisappear(): void {
    ChatThemeStore.instance.removeChangeListener(this.themeCb);
  }

  build() {
    Column()
      .width(BUBBLE_TAIL_SIZE)
      .height(BUBBLE_TAIL_SIZE)
      .backgroundColor(bubbleBgColorOf(this.msg))
      .rotate({ angle: 45 })
  }
}

/** 消息内容区参数 (单对象收敛: @Builder 按引用传递要求恰好一个参数) */
export class MessageRowContentParams {
  /** i18n 取文案回调 (父级注入; 资源缺失回退中文字面量, 同 MessageRowMenuParams.rs) */
  rs: (key: string, fallback: string, ...args: Array<string | number>) => string =
    (k: string, f: string, ...a: Array<string | number>): string => f;
  msg: TGMessage = createBlankMessage();
  /** 多选模式: 内容动作让位给切换选中 (行 onClick 负责 toggle) */
  selectMode: boolean = false;
  /** 文本气泡是否显示时间戳 (hover 时 true) */
  showTime: boolean = false;
  /** 消息可用宽度 (实测行宽): 贴纸/大 emoji 尺寸自适应上限 (外部宽度, 防自测反馈环) */
  maxWidth: number = 0;
  /** 文件消息『打开』回调 (父级按 Document 类型打开查看器文档预览) */
  onOpenDocument: () => void = () => {};
  /** 反应点击 → 打开反应者列表 (三参透传: messageId, emoji, customEmojiId) */
  onReactionClick: (messageId: number, emoji: string, customEmojiId: string) => void = () => {};
  /** 失败消息点击重发 (语义同行级菜单 'resend') */
  onResend: () => void = () => {};
  /** ✓✓ 已读 → 查看已读者列表 (父级已完成 getMessageProperties 门控) */
  onShowReaders: (chatId: number, messageId: number) => void = () => {};
  /** 通话记录气泡点击回拨 (透传 TGCallBubble onClick → HistoryPanel 路由) */
  onCallClick: (msg: TGMessage) => void = () => {};
  /** 通话气泡右键菜单「视频通话」→ 视频回拨 (R28 FIX-J3: 透传 TGCallBubble onCallVideo → HistoryPanel 路由) */
  onCallVideoClick: (msg: TGMessage) => void = () => {};
  /** 实体动作路由透传 (mention/hashtag/bot_command → HistoryPanel) */
  onEntityAction: (kind: string, value: string) => void = () => {};
  /** 12-3: 文本选区变化透传 (全文偏移 → HistoryPanel 记录, 供菜单「引用」优先消费) */
  onSelChange: (start: number, end: number) => void = () => {};
  /** 12-3: 选择菜单「引用所选」透传 (全文偏移 → HistoryPanel 按选区截取原文作 quote) */
  onQuoteSel: (start: number, end: number) => void = () => {};
  /** 气泡专属菜单动作 (转发/保存/删除等; 语义同行级菜单动作) */
  onMenuAction: (type: string) => void = () => {};
  /** 键盘按钮点击 (内联回调路由 / 回复键盘 text 按钮 → handleKeyboardButton 发送文本) */
  onKeyboardButton: (btn: TGKeyboardButton) => void = () => {};
  /** 消息流 story 卡片数据 (messageStory 消息; undefined=非故事消息, 走原文本占位渲染) */
  storyRef: TGStoryMessageRef | undefined = undefined;
  /** story 卡片点击 → 打开查看器 (透传 posterChatId/storyId; 查看器打开与已读上报由上层路由) */
  onOpenStory: (posterChatId: number, storyId: number) => void = () => {};
  /** F07: 已编辑标记 → 编辑历史面板 (透传 chatId/messageId → HistoryPanel 路由) */
  onEditHistory: (chatId: number, messageId: number) => void = () => {};
  /** R56 H1: 频道帖评论入口 (文本消息 replies>0 时点击; 父级按 getSupergroupFullInfo
   *  linked_chat_id 路由跳转讨论群线程, MediaBubble 同链) */
  onOpenComments: (msg: TGMessage) => void = () => {};
}

/** 消息内容区: 按类型分发气泡 + 内联键盘 + 置顶/受限标记 (外层 Column 对齐保持与拆分前一致) */
@Builder
export function MessageRowContent(p: MessageRowContentParams) {
  Column() {
    // 15-1: 未读反应高亮点 (消息内容区顶部左对齐; 对标 tdesktop 列表未读反应 mark 的语义简化版:
    // 未读反应消息显示 accent 圆点 + "新反应"标签)。点击 = 清除本会话未读反应
    // (readAllChatReactions, td_api.h:55164); 成功后 TDLib 推送 updateMessageUnreadReactions
    // 空载荷 (History.ets 分支) 驱动本消息高亮消失, 会话徽标由 updateChatUnreadReactionCount=0
    // 同步 (Dialogs.ets:1208); 失败静默, 可再次点击重试
    if ((p.msg.unreadReactionCount ?? 0) > 0) {
      Row({ space: 4 }) {
        // R33-W3: Circle().fill 标注 @since 26 (compatible 22 真机不渲染) → 等轴 Ellipse 兼容 (fill/stroke since 7, 渲染等价)
        Ellipse({ width: 6, height: 6 })
          .fill($r('app.color.pc_accent'))
        Text(p.rs('msground_new_reaction', '新反应'))
          .fontSize(11)
          .fontColor($r('app.color.pc_accent'))
      }
      .padding({ left: 8, right: 8, top: 2, bottom: 2 })
      .backgroundColor($r('app.color.pc_selected_bg'))
      .borderRadius(8)
      .margin({ top: 4 })
      .onClick(() => {
        if (p.selectMode) return;
        TDLibService.getInstance().readAllChatReactions(p.msg.dialogId).catch(() => {
          // 失败静默: 高亮保持, 可再次点击重试
        });
      })
    }
    // 16-7 未读投票 NEW 徽标 (对标 tdesktop: 消息含未读投票时气泡顶部显示
    // NEW 徽标; 样式复用上方未读反应高亮点)。点击 = 清除本会话未读投票
    // (readAllChatPollVotes, td_api.h:55143; 与 History.open 清零同通道); 成功后 TDLib
    // 推送 updateMessageContainsUnreadPollVotes contains=false (History.ets 分支)
    // 驱动本消息徽标消失, 会话徽标由 updateChatUnreadPollVoteCount=0 同步
    // (Dialogs.ets:1292); 失败静默, 可再次点击重试
    if ((p.msg.containsUnreadPollVotes ?? false)) {
      Row({ space: 4 }) {
        // R33-W3: Circle().fill 标注 @since 26 (compatible 22 真机不渲染) → 等轴 Ellipse 兼容 (fill/stroke since 7, 渲染等价)
        Ellipse({ width: 6, height: 6 })
          .fill($r('app.color.pc_accent'))
        Text(p.rs('msground_new_poll_votes', 'NEW'))
          .fontSize(11)
          .fontColor($r('app.color.pc_accent'))
      }
      .padding({ left: 8, right: 8, top: 2, bottom: 2 })
      .backgroundColor($r('app.color.pc_selected_bg'))
      .borderRadius(8)
      .margin({ top: 4 })
      .onClick(() => {
        if (p.selectMode) return;
        TDLibService.getInstance().readAllChatPollVotes(p.msg.dialogId).catch(() => {
          // 失败静默: 徽标保持, 可再次点击重试
        });
      })
    }
    if (p.storyRef !== undefined) {
      // 34-2 消息流 messageStory 卡片: 缩略图 + 未读圆环 + 发布者名 + caption 摘要,
      // 点击 → onOpenStory (上层路由到故事查看器; 已读上报 openStory 由查看器负责)。
      // 数据契约 TGStoryMessageRef: mapper/content/Other.ets messageStory 分支填充 TGMessage
      // storyRef 后由 MessageRow 透传; R49 F07: storyRef 仅用于真实故事消息 — messageReplyToStory
      // 已分离到独立字段 replyStoryRef (回复条 chip, TGSenderBlock), 不再污染本分支
      // (此前回复故事的普通消息整条被渲染成故事卡、正文丢失)。storyRef 未就绪 (undefined)
      // 时回退原文本占位。
      StoryMessageCard({
        ref: p.storyRef,
        selectMode: p.selectMode,
        rs: p.rs,
        onOpen: (): void => {
          if (p.selectMode) return;
          // K6: storyRef 局部引用 + 空守卫 (外层 if 已判非空; 闭包内不窄化属性, 替代非空断言)
          const ref = p.storyRef;
          if (ref === undefined) return;
          p.onOpenStory(ref.posterChatId, ref.storyId);
        }
      })
    } else if (sponsoredRefOf(p.msg) !== undefined) {
      // FIX-39c: 消息流赞助卡片 (数据契约 TGSponsoredRef: mapper/Media.ets
      // tdSponsoredMessageToTGMessage 映射 sponsoredMessage 后在 TGMessage 上附加
      // sponsoredRef, 经 sponsoredRefOf 读取; 普通消息无此属性 → 走原分支零影响)。
      // 卡片自含头部 (Sponsored 徽标 + 标题 + ⋯ 菜单)、内容摘要、行动按钮与
      // 「举报广告」入口, 不参与时间戳/回复条/合并组等普通消息语义。
      SponsoredMessageCard({
        msg: p.msg,
        selectMode: p.selectMode,
      })
    } else if (p.msg.dice !== null && p.msg.dice !== undefined) {
      // M1: 骰子/彩蛋动画消息 → DiceBubble (rlottie 渲染; 贴纸/大 emoji 仍走下方 StickerBubble 分支)
      // file id 透传: 路径未下载时 DiceBubble 经 StickerAnimView 走 MediaStore 下载 (贴纸同款链路)
      DiceBubble({
        dice: p.msg.dice,
        isOutgoing: p.msg.isOutgoing,
        maxWidth: DICE_MAX_WIDTH,
        initialFileId: p.msg.mediaFileRef !== undefined ? p.msg.mediaFileRef.tdFileId : 0,
        finalFileId: p.msg.thumbFileId,
        selectMode: p.selectMode,
      })
      // R41 A9: 密聊锁角标 (分发层统一 overlay, 见 SecretLockBadge; 非密聊不渲染)
      .overlay(SecretLockBadge(p.msg), { align: Alignment.TopEnd })
    } else if (p.msg.mediaType === MessageType.Game) {
      // 38-1/2: 游戏消息 → GameBubble 专用卡片 (角标/标题/短名/附件缩略图/开始按钮;
      // 整卡点击走 B8 确认链打开 https://t.me/<bot>?game=<short_name> 应用内 WebView)。
      // 注意必须置于 isMedia 分支之前: mapper messageGame 分支标 isMedia=true,
      // 而 MediaBubbleContent 无 Game 分支 → 原实现落入 TGFileBubble 文件气泡 (38-1 P1 根因)
      GameBubble({
        msg: p.msg,
        selectMode: p.selectMode,
        // 反应点击 → 打开反应者列表 (三参透传, 与媒体/文本气泡同路由)
        onReactionClick: (messageId: number, emoji: string, customEmojiId: string): void => {
          if (p.selectMode) return;
          p.onReactionClick(messageId, emoji, customEmojiId);
        },
        // 失败消息点击重发
        onResend: (msgId: number): void => {
          if (p.selectMode) return;
          p.onResend();
        },
        // ✓✓ 已读 → 查看已读者列表
        onShowReaders: (chatId: number, messageId: number): void => {
          if (p.selectMode) return;
          p.onShowReaders(chatId, messageId);
        }
      })
      // R41 A9: 密聊锁角标 (分发层统一 overlay, 见 SecretLockBadge; 非密聊不渲染)
      .overlay(SecretLockBadge(p.msg), { align: Alignment.TopEnd })
    } else if (p.msg.mediaType === MessageType.Sticker || p.msg.mediaType === MessageType.AnimatedSticker
      || p.msg.isBigEmoji === true) {
      // M2: 大 emoji 消息 (messageBigEmoji, 仅文本) 也走 StickerBubble 按 BIG_EMOJI_SIZE 自适应渲染
      StickerBubble({
        msg: p.msg,
        // 消息可用宽度 (实测行宽): 贴纸/大 emoji 尺寸自适应上限 (外部宽度, 防自测反馈环)
        maxWidth: p.maxWidth,
        // 多选模式: 内容动作让位给切换选中 (行 onClick 负责 toggle), 不打开贴纸集详情
        selectMode: p.selectMode,
        // 贴纸反应点击 → 打开反应者列表 (三参透传, 与媒体/文本气泡同路由)
        onReactionClick: (messageId: number, emoji: string, customEmojiId: string): void => {
          if (p.selectMode) return;
          p.onReactionClick(messageId, emoji, customEmojiId);
        },
        // 失败贴纸消息点击重发
        onResend: (msgId: number): void => {
          if (p.selectMode) return;
          p.onResend();
        },
        // 出站贴纸 ✓✓ 已读 → 查看已读者列表
        onShowReaders: (chatId: number, messageId: number): void => {
          if (p.selectMode) return;
          p.onShowReaders(chatId, messageId);
        }
      })
      // R41 A9: 密聊锁角标 (分发层统一 overlay, 见 SecretLockBadge; 非密聊不渲染)
      .overlay(SecretLockBadge(p.msg), { align: Alignment.TopEnd })
    } else if (p.msg.isMedia) {
      MediaBubble({
        msg: p.msg,
        // 多选模式: 内容动作让位给切换选中 (行 onClick 负责 toggle), 防止动作+选中叠加触发
        selectMode: p.selectMode,
        // 文件消息『打开』→ 查看器文档预览
        onOpenDocument: () => {
          if (p.selectMode) return;
          p.onOpenDocument();
        },
        // 媒体消息反应点击 → 打开反应者列表 (三参透传, 自定义反应 customEmojiId 一并上送)
        onReactionClick: (messageId: number, emoji: string, customEmojiId: string): void => {
          if (p.selectMode) return;
          p.onReactionClick(messageId, emoji, customEmojiId);
        },
        // 失败消息点击重发
        onResend: (msgId: number): void => {
          if (p.selectMode) return;
          p.onResend();
        },
        // ✓✓ 已读 → 查看已读者列表
        onShowReaders: (chatId: number, messageId: number): void => {
          if (p.selectMode) return;
          p.onShowReaders(chatId, messageId);
        },
        // 通话记录气泡点击回拨 (透传 TGCallBubble onClick → HistoryPanel 路由, 同 MessageBubble 分支)
        onCallClick: (msg: TGMessage): void => {
          if (p.selectMode) return;
          p.onCallClick(msg);
        },
        // 通话气泡右键菜单「视频通话」→ 视频回拨 (R28 FIX-J3, 同 MessageBubble 分支)
        onCallVideoClick: (msg: TGMessage): void => {
          if (p.selectMode) return;
          p.onCallVideoClick(msg);
        },
        // F10 接线: 媒体气泡专属菜单动作 (语音 转发/保存/删除, 音乐 删除/转发/另存为) —
        // 与行级菜单重合的动作 ('forward'/'save'/'delete' 语义同 MenuActionType) 直连行级菜单动作
        // (转发面板/下载保存/删除对话框); 音乐『另存为』(保存到文件) 行级菜单无对应动作,
        // 由 MediaBubble 内部走下载保存链路 (同 TGFileBubble.saveDocument)
        onMenuAction: (type: string): void => {
          if (p.selectMode) return;
          p.onMenuAction(type);
        },
      })
      // R41 A9: 密聊锁角标 (分发层统一 overlay, 见 SecretLockBadge; 非密聊不渲染)
      .overlay(SecretLockBadge(p.msg), { align: Alignment.TopEnd })
    } else if (giftRefOf(p.msg) !== undefined) {
      // FIX-33e-b: 礼物消息卡片 (数据契约 TGGiftRef — mapper 在 messagePremiumGiftCode
      // (td_api.tl:5407) / messageGiveaway* 分支附加 giftRef; 未附加时本分支不触发,
      // 原文本渲染零回归)。点击/「领取」按钮 → 打开 GiftPanel (载荷含 gift code /
      // chatId+messageId, 经 TGEvent.OpenGiftPanel=323 事件契约发布, MainWindow 订阅消费)
      GiftMessageCard({
        msg: p.msg,
        selectMode: p.selectMode,
        rs: p.rs,
        onOpenGift: (): void => {
          if (p.selectMode) return;
          const g = giftRefOf(p.msg);
          if (g === undefined) return;
          const payload: Record<string, Object> = {};
          if (g.code.length > 0) {
            payload['code'] = g.code;
          }
          if (g.chatId !== 0) {
            payload['chatId'] = g.chatId;
          }
          if (g.messageId !== 0) {
            payload['messageId'] = g.messageId;
          }
          // 经 TGEvent.OpenGiftPanel 事件契约打开 GiftPanel; 无订阅者时静默 no-op
          NotificationCenter.getInstance().post(TGEvent.OpenGiftPanel, payload);
        }
      })
    } else {
      // 02-1 连续消息合并: 文本气泡外包一层组圆角裁剪容器。
      // 仅文本气泡走容器: 气泡底色满铺且内容 ≥7vp 内边距 → 裁剪只削背景角不伤文本/链接;
      // 贴纸/骰子/大 emoji 为透明底 (裁剪会切图形), 媒体气泡自带圆角且含全宽状态行
      // (底部裁剪会切状态行文字), 均不入容器 — 组圆角由各自面板按 P3 细化
      // 02-19 独立气泡小尾巴: Stack 承载裁剪容器 + 尾巴覆盖层 (尾巴在 clip 容器外, 防组圆角裁剪;
      // 组内消息不显示尾巴 — tdesktop countMessageRounding skipTail = attachedToNext || keyboard,
      // 组尾巴圆角已由 groupBubbleRadius 覆盖 (02-1); 尾巴色 = 气泡底色, 无接缝)
      Stack({ alignContent: p.msg.isOutgoing ? Alignment.BottomEnd : Alignment.BottomStart }) {
        Column() {
          MessageBubble({
          msg: p.msg,
          // 多选模式: 文本链接/实体/反应点击让位给切换选中
          selectMode: p.selectMode,
          showTime: p.showTime,
          // 通话记录气泡点击回拨 (透传到 TGCallBubble onClick)
          onCallClick: (msg: TGMessage): void => {
            if (p.selectMode) return;
            p.onCallClick(msg);
          },
          // 通话气泡右键菜单「视频通话」→ 视频回拨 (R28 FIX-J3, 透传到 TGCallBubble onCallVideo)
          onCallVideoClick: (msg: TGMessage): void => {
            if (p.selectMode) return;
            p.onCallVideoClick(msg);
          },
          onReactionClick: (messageId: number, emoji: string, customEmojiId: string): void => {
            if (p.selectMode) return;
            p.onReactionClick(messageId, emoji, customEmojiId);
          },
          onEntityAction: (kind: string, value: string): void => {
            if (p.selectMode) return;
            p.onEntityAction(kind, value);
          },
          // 12-3: 文本选区变化透传 (宿主记录供菜单「引用」优先消费)
          onSelChange: (start: number, end: number): void => {
            p.onSelChange(start, end);
          },
          // 12-3: 选择菜单「引用所选」透传 (父级按选区截取原文作 quote)
          onQuoteSel: (start: number, end: number): void => {
            if (p.selectMode) return;
            p.onQuoteSel(start, end);
          },
          // 失败消息点击重发
          onResend: (msgId: number): void => {
            if (p.selectMode) return;
            p.onResend();
          },
          // ✓✓ 已读 → 查看已读者列表
          onShowReaders: (chatId: number, messageId: number): void => {
            if (p.selectMode) return;
            p.onShowReaders(chatId, messageId);
          },
          // F07: 已编辑标记 → 编辑历史面板 (透传 → HistoryPanel 路由)
          onEditHistory: (chatId: number, messageId: number): void => {
            if (p.selectMode) return;
            p.onEditHistory(chatId, messageId);
          },
          // R56 H1: 频道帖评论入口 (透传 → MessageRow 路由, 同 MediaBubble.openComments 链)
          onOpenComments: (msg: TGMessage): void => {
            if (p.selectMode) return;
            p.onOpenComments(msg);
          },
        })
        }
        // 组圆角: 组内相邻角 6vp / 组外角 12vp (组首大圆角/组内小圆角/组尾大圆角)
        // clip(true) 按容器圆角裁切子渲染 — 气泡自身 12 角被容器角二次裁切, 视觉角收小;
        // 容器尺寸==气泡尺寸 (无宽高/背景), 布局与裁剪前逐像素一致
        .borderRadius(groupBubbleRadius(p.msg))
        .clip(true)
        // 02-19 独立气泡小尾巴: 仅独立文本气泡 (非组内且无内联键盘) —
        // 旋转 45° 方块叠于底角: 覆盖 12vp 圆角成尖角, 对角突出形成小尾巴
        // (tdesktop bubble_tail 图标按 msgInBg/msgOutBg 着色, chat_style.style:216-219 同源;
        // hover 时间/反应区均有 ≥5vp 底部内边距, 尾巴不与其重叠; 出站右下/入站左下)
        // R41 A9: 尾巴色随会话主题 (BubbleTail 组件订阅 ChatThemeStore, 取色与气泡本体
        // 同源 bubbleBgColorOf — 主题切换即时同步, 无接缝)
        if (p.msg.attachPrev !== true && p.msg.attachNext !== true && p.msg.replyMarkup === undefined) {
          BubbleTail({ msg: p.msg })
        }
      }
      // R41 A9: 密聊锁角标 (分发层统一 overlay, 见 SecretLockBadge; 非密聊不渲染)
      .overlay(SecretLockBadge(p.msg), { align: Alignment.TopEnd })
    }
    // 键盘区 (bot 消息 reply_markup; 组件化拆分到 TGInlineKeyboard):
    // - rows 非空: 内联键盘 (kind=callback/url/...) 与回复键盘按钮 (kind='text') 由组件按 kind 分流样式,
    //   点击统一经 onKeyboardButton → handleKeyboardButton 路由 (text 按钮=发送按钮文本)。
    // - rows 空: replyMarkupForceReply 无按钮行 (td_api.h:27970), 渲染"请求回复"提示条。
    //   23-1 闭环: 数据层 placeholder 扩展已落地 (Models.ets TGReplyMarkup.placeholder?;
    //   mapper replyMarkupForceReply.input_field_placeholder 写入, 见 Media.ets:608-616;
    //   R49 F85 销项) — 提示条优先展示机器人指定占位文案, 空回退通用文案; 输入区占位
    //   同源闭环 (History.getForceReplyPlaceholder ← updateChatReplyMarkup → Composer)。
    if (p.msg.replyMarkup !== undefined) {
      if (p.msg.replyMarkup.rows.length > 0) {
        TGInlineKeyboard({
          rows: p.msg.replyMarkup.rows,
          // 23-2b: 锁前缀 (dialogId:messageId:) — 组件内与按钮 data 拼 in-flight 键, 驱动按钮 loading 视觉
          lockPrefix: String(p.msg.dialogId) + ':' + String(p.msg.id) + ':',
          onButtonClick: (btn: TGKeyboardButton): void => {
            // 多选模式: 按钮动作让位给切换选中 (点击仍冒泡到行 onClick)
            if (p.selectMode) return;
            p.onKeyboardButton(btn);
          }
        })
      } else {
        // 请求回复提示条: forceReply 键盘 (bot 要求回复后附带键盘语义), 浅灰小字提示;
        // 23-1: 占位文案优先取消息自带 placeholder (bot 指定输入提示, 与 Composer 输入区
        // 占位同源), 空则回退通用文案 (showKeyboard 空 rows 亦落此分支, placeholder 缺省)
        Text(p.msg.replyMarkup.placeholder !== undefined && p.msg.replyMarkup.placeholder.length > 0
          ? p.msg.replyMarkup.placeholder
          : p.rs('msground_bot_reply_req', '🤖 机器人请求回复'))
          .fontSize(11)
          .fontColor($r('app.color.pc_text_hint'))
          .backgroundColor($r('app.color.pc_hover'))
          .borderRadius(6)
          .padding({ top: 4, bottom: 4, left: 8, right: 8 })
          .margin({ top: 4 })
      }
    }
    // 置顶标记 (02-7 R11: 📌 文字 → SYM_PIN 系统符号图标, 与置顶横幅/PCSymbols 同源)
    if (p.msg.isPinned) {
      Row() {
        SymbolGlyph(SYM_PIN)
          .fontSize(10)
          .fontColor([$r('app.color.pc_text_hint')])
        Text(p.rs('pinned_header', '置顶'))
          .fontSize(10)
          .fontColor($r('app.color.pc_text_hint'))
      }
      .margin({ top: 2 })
    }
    // 受限消息提示层 (message.restriction_info.restriction_reason 原文; tl:2319 语义: reason 为空即内容可访问,
    // 故此处非空即受限, 直接显示服务端原文, tdesktop 同款灰字提示)
    if (p.msg.restrictionReason.length > 0) {
      Text(p.msg.restrictionReason)
        .fontSize(10)
        .fontColor($r('app.color.pc_text_hint'))
        .margin({ top: 2 })
    }
  }
  .alignItems(HorizontalAlign.Start)
}

/** StoryMessageCard 参数 (单对象收敛) */
class StoryMessageCardParams {
  /** i18n 取文案回调 (上层 MessageRowContent.rs 透传) */
  rs: (key: string, fallback: string) => string = (k: string, f: string): string => f;
  ref: TGStoryMessageRef = {
    posterChatId: 0, storyId: 0, viaMention: false, thumbPath: '', thumbFileId: 0,
    isUnread: false, title: '', avatarUrl: '', caption: ''
  };
  selectMode: boolean = false;
  onOpen: () => void = () => {};
}

/**
 * 34-2 消息流 story 卡片 (对标 PC history_view_story_mention 的极简卡片):
 * 缩略图 (thumbPath 未下载时头像占位) + 未读彩色圆环描边 + 发布者名 + viaMention 徽标
 * + caption 单行摘要; 点击 → onOpen (上层路由故事查看器)。媒体下载复用查看器链路
 * (查看器负责主体文件下载, 卡片仅消费已就绪缩略图, 空路径不阻塞渲染)。
 */
@Builder
function StoryMessageCard(p: StoryMessageCardParams) {
  Row({ space: 10 }) {
    // 未读圆环 + 缩略图 (Telegram 故事环: 未读渐变描边 / 已读灰环; 无缩略图用头像)
    Stack({ alignContent: Alignment.Center }) {
      if (p.ref.thumbPath.length > 0) {
        Image(toFileUri(p.ref.thumbPath))
          .width(52)
          .height(52)
          // sourceSize: 官方语义 — 解码分辨率上限, 内存按解码尺寸计; 故事缩略图按显示 2x 解码
          .sourceSize({ width: 104, height: 104 })
          .borderRadius(26)
          .objectFit(ImageFit.Cover)
      } else {
        TGAvatar({
          name: p.ref.title,
          uri: p.ref.avatarUrl,
          seed: p.ref.posterChatId,
          avatarSize: 52
        })
      }
    }
    .padding(2)
    .border({
      width: 2,
      color: p.ref.isUnread ? '#FF2295E8' : '#33808080'
    })
    .borderRadius(29)

    Column({ space: 2 }) {
      Row({ space: 6 }) {
        Text(p.ref.title.length > 0 ? p.ref.title : p.rs('msground_story', '故事'))
          .fontSize(14)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.pc_text'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        if (p.ref.viaMention) {
          Text(p.rs('msground_mentioned', '提到你'))
            .fontSize(10)
            .fontColor($r('app.color.pc_accent'))
            .padding({ left: 5, right: 5, top: 1, bottom: 1 })
            .backgroundColor($r('app.color.pc_selected_bg'))
            .borderRadius(6)
        }
      }
      Text(p.ref.caption.length > 0 ? p.ref.caption : p.rs('msground_view_story', '查看故事'))
        .fontSize(12)
        .fontColor($r('app.color.pc_text_hint'))
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
    }
    .alignItems(HorizontalAlign.Start)
    .layoutWeight(1)
  }
  .width('100%')
  .padding({ left: 10, right: 10, top: 8, bottom: 8 })
  .backgroundColor($r('app.color.pc_hover'))
  .borderRadius(10)
  .onClick(() => {
    p.onOpen();
  })
}

// ==================== FIX-39c: 赞助消息举报 (reportChatSponsoredMessage) ====================

/** 赞助消息举报向导 in-flight 锁 (防连点: 一次仅一个向导, 全终态释放) */
let sponsoredReportBusy: boolean = false;

/**
 * FIX-39c reportChatSponsoredMessage 封装 (载荷 td_api.h:56549-56566:
 * chat_id(int53)/message_id(int53)/option_id(bytes) → ReportSponsoredResult;
 * 结果五态 td_api.h:28265-28337: Ok / Failed / OptionRequired(title+options) /
 * AdsHidden / PremiumRequired)。
 * 向导范式复刻 39b 故事举报 (StoryViewer reportStory 同构): 首调 option_id='' →
 * 五态分派; OptionRequired → 原因分页选单 (showActionMenu 上限 6: 每页 5 项 + '更多…'
 * 翻页) → 带 option_id 二次提交 → 递归分派。消息级 MessagesRequired/TextRequired 态
 * 对赞助举报不存在 (结果族无此类型), 故无补充说明弹窗。
 */
export async function reportChatSponsoredMessage(uiContext: UIContext, chatId: number, messageId: number): Promise<void> {
  if (sponsoredReportBusy) return;
  sponsoredReportBusy = true;
  try {
    // R53 Y02b: 收敛至 TDLibService.reportChatSponsoredMessage (载荷收口 network 层)
    const r = await TDLibService.getInstance().reportChatSponsoredMessage(chatId, messageId, '');
    await dispatchSponsoredReport(uiContext, chatId, messageId, r);
  } catch (e) {
    sponsoredReportBusy = false;
    uiContext.getPromptAction().showToast({ message: rsText(uiContext, 'report_failed', '举报失败') });
  }
}

/** 赞助举报结果五态分派 (Ok → toast; OptionRequired → 原因分页选单; Failed/AdsHidden/
 *  PremiumRequired → 终态 toast; 未知 @type 保守按成功提示) */
async function dispatchSponsoredReport(uiContext: UIContext, chatId: number, messageId: number,
  r: Record<string, Object>): Promise<void> {
  const t = (r['@type'] as string) ?? '';
  if (t === 'reportSponsoredResultOk') {
    sponsoredReportBusy = false;
    uiContext.getPromptAction().showToast({ message: rsText(uiContext, 'reported', '已举报') });
  } else if (t === 'reportSponsoredResultFailed') {
    sponsoredReportBusy = false;
    uiContext.getPromptAction().showToast({ message: rsText(uiContext, 'report_failed', '举报失败') });
  } else if (t === 'reportSponsoredResultOptionRequired') {
    const options = (r['options'] as Object[]) ?? [];
    const labels: string[] = [];
    for (const o of options) {
      labels.push(String((o as Record<string, Object>)['text'] ?? ''));
    }
    if (labels.length === 0) {
      sponsoredReportBusy = false;
      uiContext.getPromptAction().showToast({ message: rsText(uiContext, 'report_failed', '举报失败') });
      return;
    }
    showSponsoredOptionsMenu(uiContext, chatId, messageId, options, labels,
      String(r['title'] ?? rsText(uiContext, 'report_reason_title', '选择举报原因')), 0);
  } else if (t === 'reportSponsoredResultAdsHidden') {
    sponsoredReportBusy = false;
    uiContext.getPromptAction().showToast({ message: rsText(uiContext, 'ad_hidden', '广告已隐藏') });
  } else if (t === 'reportSponsoredResultPremiumRequired') {
    // Premium 门槛 (td_api.h:28325): 隐藏广告/部分举报结果需 Premium — 文案引导而非静默
    sponsoredReportBusy = false;
    uiContext.getPromptAction().showToast({ message: rsText(uiContext, 'ad_hide_premium', '隐藏广告需开通 Telegram Premium') });
  } else {
    sponsoredReportBusy = false;
    uiContext.getPromptAction().showToast({ message: rsText(uiContext, 'reported', '已举报') });
  }
}

/** 赞助举报原因分页选单 (showActionMenu 按钮上限 6: 每页 5 项 + '更多…' 翻页, 与 39b
 *  故事举报/ReportFlow 同范式; 选中后带 option_id (reportOption.id, td_api.h:28097,
 *  base64 字符串原样直传) 二次提交, 结果递归分派; 取消/关闭释放 busy) */
function showSponsoredOptionsMenu(uiContext: UIContext, chatId: number, messageId: number,
  options: Object[], labels: string[], title: string, pageStart: number): void {
  const maxPerPage: number = 5;
  const pageCount: number = Math.min(labels.length - pageStart, maxPerPage);
  const hasMore: boolean = labels.length - pageStart > maxPerPage;
  const reasonBtns: [promptAction.Button, promptAction.Button?, promptAction.Button?, promptAction.Button?, promptAction.Button?, promptAction.Button?] = [
    { text: labels[pageStart], color: $r('app.color.pc_text') },
    pageCount > 1 ? { text: labels[pageStart + 1], color: $r('app.color.pc_text') } : undefined,
    pageCount > 2 ? { text: labels[pageStart + 2], color: $r('app.color.pc_text') } : undefined,
    pageCount > 3 ? { text: labels[pageStart + 3], color: $r('app.color.pc_text') } : undefined,
    pageCount > 4 ? { text: labels[pageStart + 4], color: $r('app.color.pc_text') } : undefined,
    hasMore ? { text: rsText(uiContext, 'more_dots', '更多…'), color: $r('app.color.pc_accent') } : undefined
  ];
  uiContext.getPromptAction().showActionMenu({
    title: title,
    buttons: reasonBtns,
  }).then(async (sel: promptAction.ActionMenuSuccessResponse) => {
    if (sel.index >= 0 && sel.index < pageCount) {
      const opt = options[pageStart + sel.index] as Record<string, Object> | undefined;
      if (opt === undefined) {
        sponsoredReportBusy = false;
        return;
      }
      try {
        const r2 = await TDLibService.getInstance().reportChatSponsoredMessage(chatId, messageId,
          String(opt['id'] ?? ''));
        await dispatchSponsoredReport(uiContext, chatId, messageId, r2);
      } catch (e) {
        sponsoredReportBusy = false;
        uiContext.getPromptAction().showToast({ message: rsText(uiContext, 'report_failed', '举报失败') });
      }
    } else if (sel.index === 5 && hasMore) {
      // 翻到下一页 (末页无 '更多…' 项)
      showSponsoredOptionsMenu(uiContext, chatId, messageId, options, labels, title, pageStart + maxPerPage);
    } else {
      // 取消 (index=-1 点外关闭)
      sponsoredReportBusy = false;
    }
  }).catch(() => {
    sponsoredReportBusy = false;
  });
}

// ==================== FIX-39c: 消息流赞助卡片 ====================

/**
 * FIX-39c 消息流赞助卡片 (对标 PC 端赞助消息: Sponsored 徽标 + 广告标题 + 内容摘要 +
 * 行动按钮 + 举报/关于入口):
 * - 头部 ⋯ 按钮 → showActionMenu (举报广告 / 关于广告), 卡片右键同款菜单 (bindContextMenu);
 * - 行动按钮 → sponsor.url (td_api.h:321) 经 openBotUrl 打开 (站内 tg:// 应用内跳转,
 *   普通链接系统浏览器, 与 bot 按钮/链接同链);
 * - 举报广告 → reportChatSponsoredMessage 五态向导 (can_be_reported=false 时隐藏入口)。
 * 多选模式: 全部动作让位给切换选中。
 */
@ComponentV2
struct SponsoredMessageCard {
  @Param msg: TGMessage = createBlankMessage();
  @Param selectMode: boolean = false;

  /** 赞助引用 (映射器附加; 本组件仅在 sponsoredRef 存在时被渲染) */
  private sponsoredRef(): TGSponsoredRef | undefined {
    return sponsoredRefOf(this.msg);
  }

  // R32 FIX-C5: build/@Builder 内不允许 const 局部声明 (Only UI component syntax) —
  // 原 K6『局部快照』const sp 改由以下方法封装 (纯读、无副作用, 空守卫语义逐项不变):
  /** 卡片标题 (sponsoredRef 空守卫; 标题空回退 '广告' 取词) */
  private sponsorTitle(): string {
    const sp = this.sponsoredRef();
    return sp !== undefined && sp.title.length > 0 ? sp.title : rs('ad', '广告');
  }

  /** 行动按钮文案 (空=无按钮; sponsoredRef 空守卫) */
  private sponsorButtonText(): string {
    const sp = this.sponsoredRef();
    return sp !== undefined ? sp.buttonText : '';
  }

  /** 附加信息文案 (空=无; sponsoredRef 空守卫) */
  private sponsorExtraInfo(): string {
    const sp = this.sponsoredRef();
    return sp !== undefined ? sp.additionalInfo : '';
  }

  /** 是否可举报广告 (sponsoredRef 空守卫) */
  private canReportAd(): boolean {
    const sp = this.sponsoredRef();
    return sp !== undefined && sp.canBeReported;
  }

  /** 是否有『关于广告』附加信息 (sponsoredRef 空守卫) */
  private hasAboutInfo(): boolean {
    const sp = this.sponsoredRef();
    return sp !== undefined && sp.additionalInfo.length > 0;
  }

  /** ⋯ 按钮/菜单是否可展示 (举报或关于任一入口存在) */
  private hasCardActions(): boolean {
    const sp = this.sponsoredRef();
    if (sp === undefined) return false;
    return sp.canBeReported || sp.additionalInfo.length > 0;
  }

  /** 举报广告 (入口: ⋯ 菜单/右键菜单; busy 锁与向导在 reportChatSponsoredMessage 内) */
  private reportSponsored(): void {
    if (this.selectMode) return;
    const sp = this.sponsoredRef();
    if (sp === undefined || !sp.canBeReported) return;
    reportChatSponsoredMessage(this.getUIContext(), this.msg.dialogId, sp.messageId);
  }

  /** 关于广告: showDialog 展示 additional_info (td_api.h:30687; 空则回退标题) */
  private showAboutAd(): void {
    if (this.selectMode) return;
    const sp = this.sponsoredRef();
    if (sp === undefined) return;
    this.getUIContext().getPromptAction().showDialog({
      title: rs('about_ad', '关于广告'),
      message: sp.additionalInfo.length > 0 ? sp.additionalInfo : sp.title,
      buttons: [{ text: rs('ok', '确定'), color: $r('app.color.pc_accent') }],
    }).catch(() => {});
  }

  /** 行动按钮: 打开 sponsor.url (空 → toast 提示) */
  private openSponsorUrl(): void {
    const sp = this.sponsoredRef();
    if (sp === undefined) return;
    if (sp.sponsorUrl.length === 0) {
      this.getUIContext().getPromptAction().showToast({ message: rs('no_available_link', '无可用链接') });
      return;
    }
    openBotUrl(this.getUIContext(), sp.sponsorUrl);
  }

  /** ⋯ 按钮菜单 (showActionMenu; 与右键菜单同动作集; canBeReported 优先占首项) */
  private showSponsoredActions(): void {
    if (this.selectMode) return;
    const sp = this.sponsoredRef();
    if (sp === undefined || !this.hasCardActions()) return;
    const canReport: boolean = sp.canBeReported;
    const hasAbout: boolean = sp.additionalInfo.length > 0;
    const btns: [promptAction.Button, promptAction.Button?, promptAction.Button?, promptAction.Button?, promptAction.Button?, promptAction.Button?] = [
      canReport ? { text: rs('report_ad', '举报广告'), color: $r('app.color.pc_red') }
        : { text: rs('about_ad', '关于广告'), color: $r('app.color.pc_text') },
      canReport && hasAbout ? { text: rs('about_ad', '关于广告'), color: $r('app.color.pc_text') } : undefined,
      undefined, undefined, undefined, undefined,
    ];
    this.getUIContext().getPromptAction().showActionMenu({
      title: sp.title.length > 0 ? sp.title : 'Sponsored',
      buttons: btns,
    }).then((sel: promptAction.ActionMenuSuccessResponse) => {
      if (sel.index === 0) {
        if (canReport) {
          this.reportSponsored();
        } else {
          this.showAboutAd();
        }
      } else if (sel.index === 1 && hasAbout) {
        this.showAboutAd();
      }
      // 取消 (index=-1): 无动作
    }).catch(() => {});
  }

  /** 右键菜单 (PC 1:1 语义: 右击广告卡片 → 举报广告/关于广告) */
  @Builder
  sponsoredCtxMenu() {
    Menu() {
      // R32 FIX-C5: 原 K6 局部快照 const sp 在 @Builder 内被禁 (Only UI component syntax)
      // → 条件改用 canReportAd/hasAboutInfo 方法 (先判空后取字段, 与旧局部守卫语义一致)
      if (this.canReportAd()) {
        MenuItem({ content: rs('report_ad', '举报广告') })
          .onClick(() => { this.reportSponsored(); })
      }
      if (this.hasAboutInfo()) {
        MenuItem({ content: rs('about_ad', '关于广告') })
          .onClick(() => { this.showAboutAd(); })
      }
    }
  }

  build() {
    Column({ space: 6 }) {
      // R32 FIX-C5: 原 K6 局部快照 const sp 在 build 内被禁 (Only UI component syntax)
      // → 字段读取改 sponsorTitle/sponsorButtonText/sponsorExtraInfo 方法, 守卫语义不变
      // 头部: Sponsored 徽标 + 广告标题 + ⋯ 菜单
      Row({ space: 6 }) {
        Text('Sponsored')
          .fontSize(11)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.pc_accent'))
        Text(this.sponsorTitle())
          .fontSize(14)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.pc_text'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .layoutWeight(1)
        if (!this.selectMode && this.hasCardActions()) {
          Text('⋯')
            .fontSize(16)
            .fontColor($r('app.color.pc_text_hint'))
            .padding({ left: 4, right: 4 })
            .onClick(() => { this.showSponsoredActions(); })
        }
      }
      .width('100%')

      // 内容摘要 (媒体缩略图 + 文本/caption; 无缩略图仅文本)
      Row({ space: 8 }) {
        if (this.msg.mediaUrl.length > 0) {
          Image(toFileUri(this.msg.mediaUrl))
            .width(40)
            .height(40)
            // sourceSize: 官方语义 — 解码分辨率上限, 内存按解码尺寸计; 赞助消息媒体缩略图按显示 2x 解码
            .sourceSize({ width: 80, height: 80 })
            .borderRadius(8)
            .objectFit(ImageFit.Cover)
        }
        Text(this.msg.text.length > 0 ? this.msg.text : (this.msg.mediaCaption.length > 0 ? this.msg.mediaCaption : ''))
          .fontSize(12)
          .fontColor($r('app.color.pc_text_secondary'))
          .maxLines(2)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .layoutWeight(1)
      }
      .width('100%')
      .alignItems(VerticalAlign.Top)

      // 行动按钮 + 附加信息
      Row({ space: 8 }) {
        if (this.sponsorButtonText().length > 0) {
          Text(this.sponsorButtonText())
            .fontSize(13)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.pc_accent'))
            .onClick(() => {
              if (this.selectMode) return;
              this.openSponsorUrl();
            })
        }
        if (this.sponsorExtraInfo().length > 0) {
          Text(this.sponsorExtraInfo())
            .fontSize(11)
            .fontColor($r('app.color.pc_text_hint'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .layoutWeight(1)
        }
      }
      .width('100%')
    }
    .width('100%')
    .padding({ left: 10, right: 10, top: 8, bottom: 8 })
    .backgroundColor($r('app.color.pc_hover'))
    .borderRadius(10)
    .bindContextMenu(this.sponsoredCtxMenu, ResponseType.RightClick)
    .bindContextMenu(this.sponsoredCtxMenu, ResponseType.LongPress)
  }
}

// ==================== FIX-33e-b: 礼物消息卡片 → GiftPanel 接线 ====================

/**
 * FIX-33e-b 礼物消息引用 (mapper 附加到 TGMessage 的轻量标记; 消费方经 giftRefOf
 * Record 断言读取, 与 sponsoredRefOf 同范式 — 接口定义在消费方, mapper 按契约附加):
 *  - messagePremiumGiftCode (td_api.tl:5407): code = code_ 字段 (领取载荷)
 *  - messageGiveaway / messageGiveawayCompleted / messageGiveawayWinners (tl:5418/5425/5439):
 *    chatId + messageId = 抽奖消息所在会话与消息 (getGiveawayInfo 载荷)
 *  - 其余礼物类消息 (messageGift/messageGiftedPremium/messageGiftedStars 等) 无领取语义,
 *    不附加 giftRef → 保持原服务消息渲染零影响。
 * 契约: 附加字段名为 'giftRef' (Record 键), 结构即本接口; mapper 侧赋值示例:
 *    (msg as Record<string, Object>)['giftRef'] = { code: code_, chatId: 0, messageId: 0 };
 */
export interface TGGiftRef {
  /** Premium 礼物码 (messagePremiumGiftCode.code_, td_api.tl:5407; 空=无码, 如抽奖消息) */
  code: string;
  /** 抽奖消息所在会话 (messageGiveaway* 分支附加; 0=无) */
  chatId: number;
  /** 抽奖消息 id (getGiveawayInfo 载荷, td_api.h:49853; 0=无) */
  messageId: number;
}

/**
 * FIX-33e-b 礼物引用读取: 从 TGMessage 提取映射器附加的礼物引用 (无则 undefined;
 * Record 断言读取, 与 sponsoredRefOf (mapper/Media.ets) 同范式)。
 */
export function giftRefOf(m: TGMessage): TGGiftRef | undefined {
  // R32 FIX-C5: TGMessage 与 Record 无充分重叠, 直接强转被拒; unknown 中间态亦被
  // arkts-no-any-unknown 禁止 → 先上转 Object (类→根类型恒安全) 再转 Record 断言
  // (与文件内 1286/1329 行 Object→Record 断言同款, 读取行为不变)
  const v = (m as Object as Record<string, Object>)['giftRef'];
  return v === undefined ? undefined : (v as TGGiftRef);
}

/**
 * FIX-33e-b 礼物消息卡片 (对标 PC 礼物服务卡简化版: 🎁 徽标 + 文案摘要 +
 * 「领取 Premium」按钮; tdesktop 点击礼物码消息打开 GiftCode box 同语义):
 *  - 整卡与按钮点击均 → onOpenGift (上层 post TGEvent.OpenGiftPanel, GiftPanel
 *    initCode 预填后 checkPremiumGiftCode → applyPremiumGiftCode);
 *  - 抽奖类消息 (无 code, 有 chatId+messageId) 按钮文案切「查看抽奖」,
 *    面板内 getGiveawayInfo 展示参与/中奖状态;
 *  - 多选模式: 动作让位给行 onClick 切换选中。
 * 数据契约: 仅当 mapper 附加 giftRef 时本组件被渲染 (giftRefOf 分支门控)。
 */
@ComponentV2
struct GiftMessageCard {
  @Param msg: TGMessage = createBlankMessage();
  @Param selectMode: boolean = false;
  @Param rs: (key: string, fallback: string) => string = (k: string, f: string): string => f;
  @Param onOpenGift: () => void = () => {};

  /** 礼物引用 (mapper 附加; 分支门控保证非 undefined) */
  private giftRef(): TGGiftRef | undefined {
    return giftRefOf(this.msg);
  }

  /** 是否礼物码类 (有 code → 领取语义; 无 → 抽奖查看语义) */
  private hasCode(): boolean {
    const g = this.giftRef();
    return g !== undefined && g.code.length > 0;
  }

  build() {
    Row({ space: 12 }) {
      Text('🎁')
        .fontSize(28)
      Column({ space: 4 }) {
        Text(this.hasCode()
          ? rs('msground_gift_claim_title', '🎁 收到 Telegram Premium 礼物')
          : rs('msground_gift_giveaway_title', '🎁 礼物活动'))
          .fontSize(14)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.pc_text'))
        // 文案摘要: mapper 填写的服务端原文 (messagePremiumGiftCode.text_ 或本地化文案),
        // 多行展示不裁剪 (卡片高度随内容自适应)
        Text(this.msg.text)
          .fontSize(12)
          .fontColor($r('app.color.pc_text_secondary'))
        Row({ space: 8 }) {
          Text(this.hasCode()
            ? rs('msground_gift_claim_btn', '领取 Premium')
            : rs('msground_gift_open_btn', '查看详情'))
            .fontSize(13)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.pc_accent'))
            .margin({ top: 2 })
        }
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)
    }
    .width('100%')
    .padding({ left: 12, right: 12, top: 10, bottom: 10 })
    .backgroundColor($r('app.color.pc_hover'))
    .borderRadius(10)
    // 整卡点击 → 打开 GiftPanel (多选让位给行 onClick)
    .onClick(() => {
      if (this.selectMode) return;
      this.onOpenGift();
    })
  }
}

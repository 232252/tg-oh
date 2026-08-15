// R64-2a: 自 pc/history/MessageMetaBuilder.ets 迁入 (纯移动)
/**
 * 消息气泡底部元信息区块 (从 MessageBubble.ets 拆出, 文件级 @Builder)
 * - 通话记录气泡 / 媒体占位 (CallMediaBlockBuilder)
 * - 翻译文本 (TranslationBlockBuilder) / fact check 校验标注 (FactCheckBlockBuilder)
 * - 链接预览卡片 (WebPreviewBlockBuilder) / Reactions 行 (ReactionsBlockBuilder)
 * - 时间/状态行 + 日期点击热区 (StatusBlockBuilder, PC_02 #40)
 * 全部数据经 MessageMetaParams 单对象注入 (全局 @Builder 只接受一个参数, 按引用传递),
 * 状态与动作经 params 上抛, 不读写组件状态。
 */
import { TGMessage, MessageStatus, MessageType } from '@tgoh/core';
import { createBlankMessage } from '@tgoh/core';
import { TGCallBubble } from '../bubbles/TGCallBubble';
import { TGReactionsRow } from '../meta/TGReactionsRow';
import { TGWebPagePreview } from './TGWebPagePreview';
import { TGBubbleStatusRow, computeMessageStatusText } from '../meta/TGBubbleStatusRow';

/** 元信息区块共享参数 (单对象收敛: 全局 @Builder 只接受一个参数, 按引用传递) */
export class MessageMetaParams {
  msg: TGMessage = createBlankMessage();
  /** i18n 取文案回调 (父级注入; 资源缺失回退中文字面量, 同 MessageRowContentParams.rs) */
  rs: (key: string, fallback: string, ...args: Array<string | number>) => string =
    (k: string, f: string, ...a: Array<string | number>): string => f;
  /** hover 时显示完整时间 (tdesktop: 状态✓✓ → hover 显示时间) */
  showTime: boolean = false;
  /** 会话类型门控 (F62/R49): true=私聊 (出站显示 ✓/✓✓), false=群聊/频道 (出站仅时间戳, 对标 PC/安卓) */
  isPrivate: boolean = true;
  /** 多选模式 (行内点击让位给切换选中, 文本链接/实体/spoiler 点击不响应) */
  selectMode: boolean = false;
  /** 链接预览缩略图本地路径 (mapper 只填 thumbFileId, 懒下载后回填) */
  webThumbPath: string = '';
  /** 状态行日期点击高亮提示 (父级未接线时日期文本短暂变 accent 色; 400ms 后自动复位) */
  dateFlash: boolean = false;
  /** 通话记录气泡点击回拨 (透传 TGCallBubble onClick) */
  onCallClick: () => void = () => {};
  /** 通话气泡右键菜单「视频通话」→ 视频回拨 (R28 FIX-J3: 透传 TGCallBubble onCallVideo → 父级路由) */
  onCallVideoClick: () => void = () => {};
  /** 点击某 reaction emoji 时触发 (打开反应者列表)。
   *  参数: messageId, emoji, customEmojiId (自定义反应贴纸 id, 普通 emoji 为空串) */
  onReactionClick: (messageId: number, emoji: string, customEmojiId: string) => void = () => {};
  /** 状态行点击: 失败重发 / ✓✓已读看读者 (由调用方按 msg 状态路由) */
  onStatusClick: () => void = () => {};
  /** 状态行日期点击 (选中该日期所有消息; 父级未接线时仅内部高亮提示) */
  onDateTap: () => void = () => {};
  /** F07: 「已编辑」标记点击 → 编辑历史面板 (仅已编辑消息生效; 未接线时保持纯展示) */
  onEditHistoryClick: () => void = () => {};
}

/** 通话记录消息判定 (通话消息常规经 MessageRow isMedia → MediaBubble 渲染, 此处兜底文本路径
 *  命中通话类型的场景; onClick 回拨事件透传, TGCallBubble 侧 onCallClick prop 已支持) */
function isCallMsg(msg: TGMessage): boolean {
  return msg.mediaType === MessageType.Call
    || msg.mediaType === MessageType.VideoCall
    || msg.mediaType === MessageType.MissedCall
    || msg.mediaType === MessageType.DeclinedCall;
}

/** 媒体占位文案 (媒体消息常规走 MediaBubble, 此处兜底文本占位) */
function mediaLabel(msg: TGMessage, rs: (key: string, fallback: string) => string = (k: string, f: string): string => f): string {
  switch (msg.mediaType) {
    case 1: return rs('placeholder_image_full', '[图片]');
    case 2: return rs('placeholder_video', '[视频]');
    case 3: return rs('placeholder_audio', '[音频]');
    case 4: return rs('placeholder_voice', '[语音]');
    case 5: return rs('placeholder_file', '[文件]') + ' ' + msg.mediaFileName;
    default: return rs('placeholder_media', '[媒体]');
  }
}

/** 状态行日期是否可点击 (PC_02 #40): 仅当状态行显示日期 (入站恒为时间, 出站 hover 显时间)
 *  且非失败重发/已读看读者等已占用点击语义时挂热区; 多选模式让位行级切换选中 */
function dateClickable(msg: TGMessage, showTime: boolean, selectMode: boolean): boolean {
  if (selectMode) return false;
  if (msg.isOutgoing && !showTime) return false;
  if (msg.status === MessageStatus.Failed) return false;
  if (msg.isOutgoing && (msg.isRead || msg.status === MessageStatus.Read)) return false;
  return true;
}

/** 通话记录气泡 / 媒体占位 (媒体消息常规经 MessageRow isMedia → MediaBubble 渲染, 此处兜底) */
@Builder
export function CallMediaBlockBuilder(p: MessageMetaParams) {
  if (isCallMsg(p.msg)) {
    TGCallBubble({
      isMissed: p.msg.mediaType === MessageType.MissedCall,
      isDeclined: p.msg.mediaType === MessageType.DeclinedCall,
      isVideo: p.msg.mediaType === MessageType.VideoCall,
      duration: p.msg.mediaDuration,
      onCallClick: (): void => { p.onCallClick(); },
      // R28 FIX-J3: 右键菜单「视频通话」→ 视频回拨 (透传同 onCallClick)
      onCallVideo: (): void => { p.onCallVideoClick(); }
    })
  } else if (p.msg.isMedia) {
    // 媒体占位
    Text(mediaLabel(p.msg, p.rs))
      .fontSize(12)
      .fontColor($r('app.color.pc_text_secondary'))
      .padding(8)
      .margin({ bottom: 4 })
  }
}

/** 翻译文本 (译文以灰字追加在原文下方, 分隔线区隔; 无「翻译」前缀 — R1-O175 注释与实现对齐, 交互对齐 PC 待 R2-5) */
@Builder
export function TranslationBlockBuilder(p: MessageMetaParams) {
  if (p.msg.translationText.length > 0) {
    Column() {
      Divider().color($r('app.color.pc_divider')).margin({ top: 6, bottom: 6 })
      Text(p.msg.translationText)
        .fontSize(14)
        .fontColor($r('app.color.pc_text_secondary'))
        .textAlign(TextAlign.Start)
        .width('100%')
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
    .margin({ top: 4 })
  }
}

/** fact check 校验标注 (tdesktop: 消息下方 ⓘ 提示条, 政治/健康类内容校验说明) */
@Builder
export function FactCheckBlockBuilder(p: MessageMetaParams) {
  if (p.msg.factCheckText.length > 0) {
    Column() {
      Divider().color($r('app.color.pc_divider')).margin({ top: 6, bottom: 6 })
      Row() {
        Text('ⓘ')
          .fontSize(11)
          .fontColor($r('app.color.pc_text_hint'))
          .margin({ right: 6 })
        Text(p.msg.factCheckText)
          .fontSize(11)
          .fontColor($r('app.color.pc_text_hint'))
          .layoutWeight(1)
          .textAlign(TextAlign.Start)
      }
      .width('100%')
      .alignItems(VerticalAlign.Top)
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
    .margin({ top: 4 })
  }
}

/** 链接预览卡片 (TGWebPagePreview 组件; 点击打开 URL 逻辑同组件内; 多选模式短路) */
@Builder
export function WebPreviewBlockBuilder(p: MessageMetaParams) {
  if (p.msg.webPage) {
    TGWebPagePreview({
      webPage: p.msg.webPage,
      thumbPath: p.webThumbPath,
      selectMode: p.selectMode
    })
  }
}

/** Reactions 行 (消息底部反应 emoji + 计数, tdesktop messageReactions; 组件化拆分 → TGReactionsRow) */
@Builder
export function ReactionsBlockBuilder(p: MessageMetaParams) {
  if (p.msg.reactions.length > 0) {
    TGReactionsRow({
      messageId: p.msg.id,
      reactions: p.msg.reactions,
      // R35 FIX-A1: 多选模式让位切换选中 (反应点击/长按均不响应, 与气泡级守卫同门)
      selectMode: p.selectMode,
      // customEmojiId 一并透传 (自定义反应贴纸 id, 普通 emoji 为空串; 长按路由反应者列表)
      onReactionClick: (messageId: number, emoji: string, customEmojiId: string): void => {
        p.onReactionClick(messageId, emoji, customEmojiId);
      }
    })
  }
}

/** 时间/状态行 (组件化拆分 → TGBubbleStatusRow) + PC_02 #40 日期点击热区:
 *  同源同字号的透明文本叠放于日期文本之上 (TGBubbleStatusRow 未暴露日期点击),
 *  点击 → onDateTap; 仅覆盖日期文本自身宽度, 不遮挡已编辑/views/TTL 等前置元素;
 *  高亮提示时日期文本临时显示为 accent 色 */
@Builder
export function StatusBlockBuilder(p: MessageMetaParams) {
  Stack({ alignContent: Alignment.BottomEnd }) {
    TGBubbleStatusRow({
      edited: p.msg.isEdited,
      views: p.msg.views,
      forwards: p.msg.forwards,
      replies: p.msg.replies,
      ttl: p.msg.ttl,
      statusText: computeMessageStatusText(p.msg, p.showTime, p.isPrivate),
      isOutgoing: p.msg.isOutgoing,
      isRead: p.msg.isOutgoing && (p.msg.isRead || p.msg.status === MessageStatus.Read),
      isFailed: p.msg.status === MessageStatus.Failed,
      // R56: 文本气泡状态行内容自适应 (不撑满) — 否则短文本气泡被撑到 maxWidth,
      // 时间戳被挤到气泡最右远离文本 (视觉错位)。媒体/贴纸/相册走各自调用点默认 true。
      fillWidth: false,
      onStatusClick: (): void => { p.onStatusClick(); },
      // F07: 编辑历史入口 — 仅已编辑消息挂可点击 (TGBubbleStatusRow 内部按回调非空门控)
      onEditHistoryClick: p.msg.isEdited ? ((): void => { p.onEditHistoryClick(); }) : undefined
    })
    if (dateClickable(p.msg, p.showTime, p.selectMode)) {
      // 日期热区文本与状态行日期同源同字号 (computeMessageStatusText), 保证热区与日期文本同宽对齐
      Text(computeMessageStatusText(p.msg, p.showTime, p.isPrivate))
        .fontSize(11)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .fontColor(p.dateFlash ? $r('app.color.pc_accent') : Color.Transparent)
        .onClick(() => { p.onDateTap(); })
    }
  }
}

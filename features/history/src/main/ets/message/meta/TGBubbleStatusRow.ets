// R64-2a: 自 ui/panels/TGBubbleStatusRow.ets 迁入 (纯移动)
/**
 * 消息气泡底部时间/状态行 (已编辑/浏览量/转发数/TTL/发送状态/时间)。
 * 从 MessageBubble 抽出, 纯展示 + 状态点击回调。
 * props: edited/views/forwards/replies/ttl/statusText/isOutgoing/isRead/isFailed/fillWidth
 * + onStatusClick (失败重发/已读看读者由调用方处理)
 * + onEditHistoryClick (已编辑 → 编辑历史面板, 未注入时纯展示)。
 * 样式与 MessageBubble 原实现逐像素一致。
 */
import { SYM_HOURGLASS, SYM_EYE } from '@tgoh/uicomponents';
import { TGMessage, MessageStatus, rs } from '@tgoh/core';
import { formatClock } from '@tgoh/utils';

/** 消息状态/时间文案 (从 MessageBubble.statusText 抽出, 供文本/媒体/贴纸/相册气泡共用)
 *  isPrivate: 会话类型门控 (F62/R49) — TDLib 仅私聊推送 updateChatReadOutbox,
 *  群聊/频道出站无回执语义 (PC/安卓对标: 群/频道出站仅时间戳), 故非私聊出站不显示 ✓/✓✓,
 *  仅保留发送中/失败文案; 默认 true 保持私聊既有行为 (渲染层调用点均显式传入) */
export function computeMessageStatusText(msg: TGMessage, showTime: boolean = false,
  isPrivate: boolean = true,
  rs: (key: string, fallback: string) => string = (k: string, f: string): string => f): string {
  if (!msg.isOutgoing) return formatClock(msg.date);
  if (showTime) return formatClock(msg.date);
  if (msg.status === MessageStatus.Sending) return rs('sending', '发送中…');
  if (msg.status === MessageStatus.Failed) return rs('send_failed', '发送失败');
  if (!isPrivate) return formatClock(msg.date);
  if (msg.isRead || msg.status === MessageStatus.Read) return '✓✓';
  if (msg.status === MessageStatus.Sent || msg.status === MessageStatus.Delivered) return '✓';
  return formatClock(msg.date);
}

@ReusableV2
@ComponentV2
export struct TGBubbleStatusRow {

  @Param edited: boolean = false;
  @Param views: number = 0;
  @Param forwards: number = 0;
  @Param replies: number = 0;
  @Param ttl: number = 0;
  @Param statusText: string = '';
  @Param isOutgoing: boolean = false;
  /** 出站已读 (父级按消息状态显式传入; 已读 ✓✓ 才挂点击看读者) */
  @Param isRead: boolean = false;
  @Param isFailed: boolean = false;
  @Param onStatusClick: () => void = () => {};
  /** F07: 「已编辑」标记点击 → 编辑历史面板 (未注入时保持纯展示, 无点击语义)。
   *  TDLib 无 getMessageEditHistory (服务端废弃), 面板展示 EditHistoryStore 本地快照 */
  @Param onEditHistoryClick: (() => void) | undefined = undefined;
  /** views 悬停 tooltip 显示 (『N 次查看』; bindPopup 同 MessageBubble.linkPopup 模式) */
  @Local hoverViews: boolean = false;
  /** forwards 悬停 tooltip 显示 (『N 次转发』) */
  @Local hoverForwards: boolean = false;
  /** F07: 「已编辑」悬停高亮 (有编辑历史入口时 hover 变 accent, 提示可点击) */
  @Local hoverEdited: boolean = false;

  /** 复用钩子 (父行 MessageBubble/MediaBubble/StickerBubble/AlbumBubble/GameBubble 均 @ReusableV2,
   *  @ReusableV2 子组件随父行一起进出复用池, 同 TGPhotoBubble/TGFileBubble 惯例):
   *  全量复位悬停 tooltip 态 (§6.1#10), 防复用后旧弹层残留 — 未装饰 @ReusableV2 时本钩子不触发,
   *  三个 @Local 会串到下一行复用实例 */
  aboutToReuse(): void {
    this.hoverViews = false;
    this.hoverForwards = false;
    this.hoverEdited = false;
  }

  /** R56 修复: 状态行是否撑满气泡宽 (时间戳右对齐到气泡右缘)。
   *  true (默认): 媒体/贴纸/相册/游戏气泡 — 气泡有固定宽 (媒体宽/贴纸尺寸),
   *  状态行 100% 撑满, 时间戳右下角 (tdesktop 媒体消息语义);
   *  false: 文本气泡 — 气泡宽度由内容决定 (min(内容, 430vp)),
   *  若状态行 100% 会把气泡 Column 撑到 maxWidth (短文本右侧大片空白,
   *  时间戳被挤到气泡最右远离文本, 视觉错位)。文本气泡传 false 使状态行
   *  跟随内容宽, 时间戳紧跟文本 (tdesktop 短消息语义)。 */
  @Param fillWidth: boolean = true;

  /** 数字简写 (1.2K / 3.4M, 与 tdesktop 频道统计一致) */
  private fmtCount(n: number): string {
    if (n < 1000) return String(n);
    if (n < 1000000) {
      const k: number = n / 1000;
      return (k >= 100 ? String(Math.round(k)) : (Math.floor(k * 10) / 10).toString()) + 'K';
    }
    const m: number = n / 1000000;
    return (m >= 100 ? String(Math.round(m)) : (Math.floor(m * 10) / 10).toString()) + 'M';
  }

  /** views/forwards tooltip 参数 (与 MessageBubble.linkPopup 同款: 悬停驱动, 不随外部点击/ESC 关闭) */
  private countPopup(message: string): PopupOptions {
    return {
      message: message,
      placement: Placement.Top,
      mask: false,
      autoCancel: false,
      onWillDismiss: false
    };
  }

  build() {
    // R56: fillWidth=false (文本气泡) 时状态行内容自适应 (不撑满), 气泡宽度随之由内容决定
    Row() {
      if (this.edited) {
        // F07: 已编辑标记 = 编辑历史入口 (onEditHistoryClick 注入时 hover 高亮 + 可点击;
        // 未注入保持原纯展示样式 — MediaBubble/AlbumBubble 等未接线调用方不受影响)
        Text(rs('scheduled_edited', '已编辑'))
          .fontSize(11)
          .fontColor(this.hoverEdited && this.onEditHistoryClick !== undefined ? $r('app.color.pc_accent')
            : (this.isOutgoing ? $r('app.color.pc_online') : $r('app.color.pc_text_hint')))
          // 与 views/forwards/replies 行距一致 (资源值无尾随空格, 原靠 fallback 尾空格分隔, 实际渲染粘连)
          .margin({ right: 6 })
          .onHover((h: boolean): void => { this.hoverEdited = h; })
          .onClick(() => {
            if (this.onEditHistoryClick !== undefined) {
              this.onEditHistoryClick();
            }
          })
          // 注: ArkUI Text 无 cursor 属性 (编译实测 R54), hover 高亮已足
      }
      // 浏览量 (频道消息, tdesktop: 眼睛图标 N; hover tooltip 『N 次查看』)
      if (this.views > 0) {
        Row() {
          SymbolGlyph(SYM_EYE)
            .fontSize(11)
            .fontColor([$r('app.color.pc_text_hint')])
            .margin({ right: 3 })
          Text(this.fmtCount(this.views))
            .fontSize(11)
            .fontColor($r('app.color.pc_text_hint'))
        }
        .margin({ right: 6 })
        .onHover((h: boolean): void => { this.hoverViews = h; })
        .bindPopup(this.hoverViews, this.countPopup(String(this.views) + rs('status_views_suffix', ' 次查看')))
      }
      // 转发数 (频道帖子, tdesktop: ↗ N; hover tooltip 『N 次转发』)
      if (this.forwards > 0) {
        Row() {
          Text('↗')
            .fontSize(11)
            .fontColor($r('app.color.pc_text_hint'))
            .margin({ right: 3 })
          Text(this.fmtCount(this.forwards))
            .fontSize(11)
            .fontColor($r('app.color.pc_text_hint'))
        }
        .margin({ right: 6 })
        .onHover((h: boolean): void => { this.hoverForwards = h; })
        .bindPopup(this.hoverForwards, this.countPopup(String(this.forwards) + rs('status_forwards_suffix', ' 次转发')))
      }
      // 回复数 (tdesktop: 💬 N, 无图标时用文字)
      if (this.replies > 0) {
        Row() {
          Text('↩')
            .fontSize(11)
            .fontColor($r('app.color.pc_text_hint'))
            .margin({ right: 3 })
          Text(this.fmtCount(this.replies))
            .fontSize(11)
            .fontColor($r('app.color.pc_text_hint'))
        }
        .margin({ right: 6 })
      }
      // 消息自动删除指示 (⏳ 图标, ttl > 0 时显示)
      if (this.ttl > 0) {
        SymbolGlyph(SYM_HOURGLASS)
          .fontSize(11)
          .fontColor([$r('app.color.pc_text_hint')])
          .margin({ right: 4 })
      }
      // 状态/时间 (失败红色可点击重发; 出站已读 ✓✓ 点击看读者, 由调用方路由)
      // onClick 条件化: 仅失败重发 / 出站已读 ✓✓ (看读者) 语义时挂, 避免入站时间戳/出站未读"假可点"
      // 已读判定用显式 isRead prop (父级按消息状态传入), 不再解析 statusText 字符串
      if (this.isFailed || (this.isOutgoing && this.isRead)) {
        Text(this.statusText)
          .fontSize(11)
          .fontColor(this.isFailed ? $r('app.color.pc_red') : $r('app.color.pc_online'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .onClick(() => { this.onStatusClick(); })
      } else {
        Text(this.statusText)
          .fontSize(11)
          .fontColor(this.isOutgoing ? $r('app.color.pc_online') : $r('app.color.pc_text_hint'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
    }
    // fillWidth=false → 'auto' (内容自适应, 不撑满气泡); true → '100%' (撑满, 时间戳右对齐)
    .width(this.fillWidth ? '100%' : 'auto')
    .justifyContent(FlexAlign.End)
    .margin({ top: 4 })
  }
}

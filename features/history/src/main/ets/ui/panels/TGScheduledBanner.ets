import { SYM_CLOCK } from '@tgoh/uicomponents';
import { rs } from '@tgoh/core';

/**
 * 定时消息入口条 (tdesktop: 置顶横幅上方, 🕐 + 文案 + 查看 › + ✕, 30 高)。
 * 从 HistoryPanel 抽出, 纯展示 + 2 个回调。
 * props: onView() (点击横幅主体 🕐/文案 或「查看 ›」展开定时消息列表) / onClose() (点击 ✕ 关闭入口条)。
 * 样式与 HistoryPanel 原实现逐像素一致。
 * 注: 展开点击挂在主体子组件而非父 Row — ClickEvent 无 stopPropagation,
 * 子组件 onClick 冒泡到父 Row 会让 ✕/查看 双触发 (同 TGArchiveBar 惯例)。
 */
@ComponentV2
export struct TGScheduledBanner {

  @Param onView: () => void = () => {};
  @Param onClose: () => void = () => {};

  build() {
    Row() {
      SymbolGlyph(SYM_CLOCK).fontSize(13).width(24).fontColor([$r('app.color.pc_text_secondary')])
        .onClick(() => {
          this.onView();
        })
      Text(rs('schedbanner_hint', '有定时消息待发送'))
        .fontSize(12)
        .fontColor($r('app.color.pc_text_secondary'))
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .layoutWeight(1)
        .onClick(() => {
          this.onView();
        })
        .accessibilityText(rs('schedbanner_view', '查看定时消息'))
      Text(rs('schedbanner_view_arrow', '查看 ›'))
        .fontSize(12)
        .fontColor($r('app.color.pc_accent'))
        .onClick(() => {
          this.onView();
        })
      Text('✕')
        .fontSize(13)
        .fontColor($r('app.color.pc_text_hint'))
        .width(24)
        .textAlign(TextAlign.Center)
        .onClick(() => { this.onClose(); })
        .accessibilityText(rs('close', '关闭'))
    }
    .width('100%')
    .height(30)
    .padding({ left: 14, right: 8 })
    .backgroundColor($r('app.color.pc_header'))
    .border({ width: { bottom: 1 }, color: $r('app.color.pc_divider') })
    .position({ x: 0, y: 0 })
  }
}

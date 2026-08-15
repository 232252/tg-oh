import { ThemeManager, ThemeMetrics } from '../theme/Theme';

/**
 * 空状态 (@ReusableV2)
 * - emoji + 标题 + 副标题 (居中, 手机/PC 通用)
 */
@ComponentV2
@ReusableV2
export struct TGEmptyState {
  @Param emoji: string = '💬';
  @Param title: string = '';
  @Param subtitle: string = '';
  @Param compact: boolean = false;

  build() {
    Column() {
      Text(this.emoji)
        .fontSize(this.compact ? 36 : 56)
        .margin({ bottom: ThemeMetrics.SPACE_12 })
      if (this.title.length > 0) {
        Text(this.title)
          .fontSize(ThemeMetrics.FONT_17)
          .fontWeight(FontWeight.Medium)
          .fontColor(ThemeManager.instance.colors.textPrimary)
          .textAlign(TextAlign.Center)
      }
      if (this.subtitle.length > 0) {
        Text(this.subtitle)
          .fontSize(ThemeMetrics.FONT_14)
          .fontColor(ThemeManager.instance.colors.textSecondary)
          .textAlign(TextAlign.Center)
          .margin({ top: ThemeMetrics.SPACE_4 })
      }
    }
    .width('100%')
    .justifyContent(FlexAlign.Center)
    // accessibilityText: 官方语义 — 无障碍朗读文本 (屏幕阅读器替代子组件逐个朗读,
    // 空态应朗读标题而非 emoji; title 空时回退 emoji 避免空标签读屏盲区, 同 PCIconButton R49 F82 兜底)
    .accessibilityText(this.title.length > 0 ? this.title : this.emoji)
  }
}

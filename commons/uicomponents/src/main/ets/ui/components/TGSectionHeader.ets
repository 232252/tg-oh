import { ThemeManager, ThemeMetrics } from '../theme/Theme';

/**
 * 分组标题 (设置/列表分组)
 */
@ComponentV2
@ReusableV2
export struct TGSectionHeader {
  @Param @Require title: string = '';

  build() {
    Text(this.title)
      .fontSize(ThemeMetrics.FONT_13)
      .fontWeight(FontWeight.Medium)
      .fontColor(ThemeManager.instance.colors.textSecondary)
      .maxLines(1)
      .textOverflow({ overflow: TextOverflow.Ellipsis })
      .width('100%')
      .padding({
        left: ThemeMetrics.SPACE_16,
        right: ThemeMetrics.SPACE_16,
        top: ThemeMetrics.SPACE_12,
        bottom: ThemeMetrics.SPACE_4,
      })
  }
}

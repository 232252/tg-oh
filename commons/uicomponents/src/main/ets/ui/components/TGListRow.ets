import { ThemeManager, ThemeMetrics } from '../theme/Theme';

/**
 * 通用列表行 (@ReusableV2, 设置/会话/联系人通用)
 * - 布局: [图标] 标题/副标题(左列) ... 尾随文本/箭头(右列)
 * - 字段名避开基类内置属性 (height→rowHeight, onClick→onTap)
 */
@ComponentV2
@ReusableV2
export struct TGListRow {
  @Param @Require title: string = '';
  @Param subtitle: string = '';
  @Param icon: string = '';         // emoji 或单字符图标
  @Param trailing: string = '';     // 尾随文本 (如 "已开启")
  @Param showArrow: boolean = true;
  @Param isDanger: boolean = false; // 红色标题 (删除类)
  @Param rowHeight: number = ThemeMetrics.LIST_ROW_HEIGHT;
  @Event onTap: () => void = () => {};

  /** 无障碍朗读文本: 标题 + 副标题 + 尾随文本 (忽略空段) */
  private accessLabel(): string {
    const parts: string[] = [];
    if (this.title.length > 0) {
      parts.push(this.title);
    }
    if (this.subtitle.length > 0) {
      parts.push(this.subtitle);
    }
    if (this.trailing.length > 0) {
      parts.push(this.trailing);
    }
    return parts.join(' ');
  }

  build() {
    Row() {
      if (this.icon.length > 0) {
        Text(this.icon)
          .fontSize(20)
          .width(36)
          .textAlign(TextAlign.Center)
      }
      Column() {
        Text(this.title)
          .fontSize(ThemeMetrics.FONT_15)
          .fontColor(this.isDanger ? ThemeManager.instance.colors.danger : ThemeManager.instance.colors.textPrimary)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        if (this.subtitle.length > 0) {
          Text(this.subtitle)
            .fontSize(ThemeMetrics.FONT_13)
            .fontColor(ThemeManager.instance.colors.textSecondary)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .margin({ top: 2 })
        }
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)
      .margin({ left: ThemeMetrics.SPACE_4 })
      if (this.trailing.length > 0) {
        Text(this.trailing)
          .fontSize(ThemeMetrics.FONT_14)
          .fontColor(ThemeManager.instance.colors.textSecondary)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      if (this.showArrow) {
        Text('›')
          .fontSize(22)
          .fontColor(ThemeManager.instance.colors.textTertiary)
          .margin({ left: ThemeMetrics.SPACE_8 })
      }
    }
    .width('100%')
    .height(this.rowHeight)
    .padding({ left: ThemeMetrics.SPACE_16, right: ThemeMetrics.SPACE_16 })
    .onClick(() => this.onTap())
    // 无障碍: 整行合并朗读 (标题/副标题/尾随)
    .accessibilityText(this.accessLabel())
  }
}

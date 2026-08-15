import { ThemeManager, ThemeMetrics } from '../theme/Theme';

/**
 * 未读角标 (@ReusableV2)
 * - count <= 0 不显示; > 99 显示 99+
 * - dot=true 时只显示小圆点 (dock 模式)
 */
@ComponentV2
@ReusableV2
export struct TGBadge {
  @Param @Require count: number = 0;
  @Param dot: boolean = false;
  @Param max: number = 99;
  /** 静音会话灰角标变体 (tdesktop muted badge; 背景灰, 文字不变) */
  @Param muted: boolean = false;

  build() {
    if (this.count <= 0) {
      // 0 尺寸占位替代 Blank(): Blank() 在父容器主轴有剩余空间时会弹性扩展, 若本组件非末位
      // 子节点将挤压相邻布局 (当前 TGDialogRow/TGArchiveBar 消费点恰好无此场景, 但组件为
      // 通用导出, 未来消费方可能踩坑); 0 尺寸容器不参与主轴弹性分配
      Row()
        .width(0)
        .height(0)
    } else {
      Text(this.dot ? '' : (this.count > this.max ? this.max + '+' : this.count.toString()))
        .fontSize(ThemeMetrics.FONT_12)
        .fontWeight(FontWeight.Bold)
        .fontColor(ThemeManager.instance.colors.badgeText)
        .textAlign(TextAlign.Center)
        .padding({
          left: this.dot ? 0 : 6,
          right: this.dot ? 0 : 6,
        })
        .width(this.dot ? 8 : undefined)
        .height(this.dot ? 8 : 18)
        .constraintSize({ minWidth: this.dot ? 8 : 18 })
        .borderRadius(this.dot ? 4 : 9)
        .backgroundColor(this.muted ? ThemeManager.instance.colors.textTertiary : ThemeManager.instance.colors.badgeBg)
    }
  }
}

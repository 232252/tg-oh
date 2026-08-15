import { ThemeManager, ThemeMetrics } from '../theme/Theme';

/** 按钮类型 */
export enum TGButtonType {
  Primary = 0,   // 品牌主色底
  Secondary = 1, // 浅底
  Danger = 2,    // 红色底
  Text = 3,      // 纯文字
  Outline = 4,   // 描边
}

/**
 * 主题按钮 (@ReusableV2)
 * 五型: primary/secondary/danger/text/outline
 * 注意: 字段名避开 CustomComponent 基类内置属性 (width→btnWidth, onClick→onTap, disabled→isDisabled)
 */
@ComponentV2
@ReusableV2
export struct TGButton {
  @Param @Require label: string = '';
  @Param btnType: TGButtonType = TGButtonType.Primary;
  @Param isDisabled: boolean = false;
  @Param isLoading: boolean = false;
  @Param btnWidth: number | string = '100%';
  @Event onTap: () => void = () => {};
  /** 按压态 (scale 反馈, 同 PCIconButton 先例; V2 局部状态必须 @Local, @State 仅限 @Component) */
  @Local pressed: boolean = false;

  /** @ReusableV2: 复用前复位瞬态按压态, 防上一实例残留 pressed=true 致按钮常驻缩放 */
  aboutToReuse(): void {
    this.pressed = false;
  }

  private bgColor(): ResourceColor {
    const c = ThemeManager.instance.colors;
    switch (this.btnType) {
      case TGButtonType.Danger:
        return c.danger;
      case TGButtonType.Secondary:
        return c.surfaceHover;
      case TGButtonType.Text:
        return Color.Transparent;
      case TGButtonType.Outline:
        return Color.Transparent;
      default:
        return c.primary;
    }
  }

  private fgColor(): ResourceColor {
    const c = ThemeManager.instance.colors;
    switch (this.btnType) {
      case TGButtonType.Secondary:
        return c.textPrimary;
      case TGButtonType.Text:
        return c.primary;
      case TGButtonType.Outline:
        return c.primary;
      default:
        return c.onPrimary;
    }
  }

  build() {
    Row() {
      if (this.isLoading) {
        // LoadingProgress: 官方语义 — 系统加载指示组件 (内置转圈动画, 自动循环;
        // 尺寸由 width/height 控制, color 设置指示色, 不可自定义动画速率)
        LoadingProgress()
          .width(18)
          .height(18)
          .color(this.fgColor())
          .margin({ right: ThemeMetrics.SPACE_8 })
      }
      Text(this.label)
        .fontSize(ThemeMetrics.FONT_15)
        .fontWeight(FontWeight.Medium)
        .fontColor(this.fgColor())
        // 长标签防溢出: 单行省略, 否则 Text 按完整宽度测量会把内容挤出定高按钮 (同 PCModal 标题栏做法)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
    }
    .justifyContent(FlexAlign.Center)
    .width(this.btnWidth)
    // 48vp: ≥ 规范 15.7 最小触控目标 (原 44vp 在登录/表单手机端偏小)
    .height(48)
    .borderRadius(ThemeMetrics.RADIUS_M)
    .backgroundColor(this.bgColor())
    .border({
      width: this.btnType === TGButtonType.Outline ? 1 : 0,
      color: this.btnType === TGButtonType.Outline ? ThemeManager.instance.colors.primary : Color.Transparent,
    })
    .opacity(this.isDisabled ? 0.5 : 1)
    .scale(this.pressed ? { x: 0.95, y: 0.95 } : { x: 1, y: 1 })
    .onTouch((e: TouchEvent) => {
      // F35: Up/Cancel 均复位 pressed, 防手势被系统打断 (滑动取消等) 后按钮卡死按压态;
      // disabled/loading 期间不触发按压反馈 (与 onClick 门控同条件)
      if (!this.isDisabled && !this.isLoading && e.type === TouchType.Down) {
        this.pressed = true;
      } else if (e.type === TouchType.Up || e.type === TouchType.Cancel) {
        this.pressed = false;
      }
    })
    .onClick(() => {
      if (!this.isDisabled && !this.isLoading) {
        this.onTap();
      }
    })
    // 无障碍: 朗读按钮文案 (含加载中场景, label 恒有值)
    // accessibilityText: 官方语义 — 无障碍标签 (系统无障碍能力读出, 属 ArkUI 无障碍属性;
    // 来源: harmonyos-docs/zh-cn/application-dev/ui/arkts-universal-attributes-accessibility.md)
    .accessibilityText(this.label)
    // accessibilityLevel: disabled/loading 时置 Disabled — 组件从读屏焦点树移除 (与置灰视觉一致,
    // 供屏幕阅读器跳读, 禁点不读屏; 其余场景保持 Auto 由系统按组件类型决定)
    .accessibilityLevel(this.isDisabled || this.isLoading ? 'Disabled' : 'Auto')
    .animation({ duration: 120, curve: Curve.EaseOut })
  }
}

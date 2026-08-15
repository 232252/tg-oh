import { ThemeManager, ThemeMetrics } from '../theme/Theme';

/**
 * 主题输入框 (设置/登录通用)
 * - 单向 @Param value + @Event onValueChange (父组件持有状态)
 * - 注意: TextInput options 无 type 字段 (type 是属性方法); disabled 冲突基类 → isDisabled
 */
@ComponentV2
@ReusableV2
export struct TGInput {
  @Param placeholder: string = '';
  @Param value: string = '';
  @Param inputType: InputType = InputType.Normal;
  @Param isPassword: boolean = false;
  @Param maxLength: number = 128;
  @Param isDisabled: boolean = false;
  @Event onValueChange: (v: string) => void = () => {};
  @Event onSubmitText: () => void = () => {};

  build() {
    TextInput({
      placeholder: this.placeholder,
      text: this.value,
    })
      .maxLength(this.maxLength)
      .enabled(!this.isDisabled)
      .fontSize(ThemeMetrics.FONT_15)
      .fontColor(ThemeManager.instance.colors.textPrimary)
      .placeholderColor(ThemeManager.instance.colors.textTertiary)
      .backgroundColor(ThemeManager.instance.colors.inputBg)
      .height(48)
      .borderRadius(ThemeMetrics.RADIUS_M)
      .padding({ left: ThemeMetrics.SPACE_16, right: ThemeMetrics.SPACE_16 })
      .type(this.isPassword ? InputType.Password : this.inputType)
      .onChange((v: string) => this.onValueChange(v))
      .onSubmit(() => this.onSubmitText())
      // 无障碍: 朗读输入框用途 (placeholder 为空则走默认文本)
      .accessibilityText(this.placeholder)
  }
}

import { rs } from '@tgoh/core';
import { ThemeManager, ThemeMetrics } from '@tgoh/uicomponents';
import { TGButton, TGButtonType } from '@tgoh/uicomponents';
import { TGInput } from '@tgoh/uicomponents';

/**
 * 登录步骤 2 — 两步验证密码 (从 LoginScreen.ets 拆出)
 * 纯 props+回调: 密码由父组件持有, 提交走 onSubmit。
 */
@ComponentV2
export struct LoginPasswordStep {
  @Param password: string = '';
  @Param busy: boolean = false;
  @Event onPasswordChange: (v: string) => void = () => {};
  @Event onSubmit: () => void = () => {};

  build() {
    Column() {
      Text(rs('two_step_password', '两步验证密码'))
        .fontSize(14)
        .fontWeight(FontWeight.Medium)
        .fontColor(ThemeManager.instance.colors.textPrimary)
        .width('100%')
        .margin({ bottom: 8 })
      TGInput({
        placeholder: rs('lock_pin_placeholder', '输入密码'),
        value: this.password,
        isPassword: true,
        onValueChange: (v: string) => { this.onPasswordChange(v); },
        onSubmitText: () => { this.onSubmit(); },
      })
        .margin({ bottom: 12 })
      TGButton({
        label: this.busy ? rs('please_wait', '请稍候…') : rs('lock_unlock', '解锁'),
        btnType: TGButtonType.Primary,
        isDisabled: this.busy,
        onTap: () => { this.onSubmit(); },
      })
    }
    .width('100%')
  }
}

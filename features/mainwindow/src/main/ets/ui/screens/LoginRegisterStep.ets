import { rs } from '@tgoh/core';
import { ThemeManager, ThemeMetrics } from '@tgoh/uicomponents';
import { TGButton, TGButtonType } from '@tgoh/uicomponents';
import { TGInput } from '@tgoh/uicomponents';

/**
 * 登录步骤 4 — 新号注册 (从 LoginScreen.ets 拆出)
 * 纯 props+回调: 名字/姓氏由父组件持有, 提交走 onSubmit。
 */
@ComponentV2
export struct LoginRegisterStep {
  @Param firstName: string = '';
  @Param lastName: string = '';
  @Param busy: boolean = false;
  @Event onFirstNameChange: (v: string) => void = () => {};
  @Event onLastNameChange: (v: string) => void = () => {};
  @Event onSubmit: () => void = () => {};

  build() {
    Column() {
      Text(rs('login_register', '注册'))
        .fontSize(14)
        .fontWeight(FontWeight.Medium)
        .fontColor(ThemeManager.instance.colors.textPrimary)
        .width('100%')
        .margin({ bottom: 8 })
      Text(rs('register_new_number_hint', '这是新号码，请填写名字完成注册'))
        .fontSize(11)
        .fontColor(ThemeManager.instance.colors.textSecondary)
        .width('100%')
        .margin({ bottom: 8 })
      TGInput({
        placeholder: rs('contact_first_name', '名字'),
        value: this.firstName,
        onValueChange: (v: string) => { this.onFirstNameChange(v); },
        onSubmitText: () => { this.onSubmit(); },
      })
        .margin({ bottom: 8 })
      TGInput({
        placeholder: rs('register_last_name_optional', '姓氏 (可选)'),
        value: this.lastName,
        onValueChange: (v: string) => { this.onLastNameChange(v); },
        onSubmitText: () => { this.onSubmit(); },
      })
        .margin({ bottom: 12 })
      TGButton({
        label: this.busy ? rs('please_wait', '请稍候…') : rs('register_done', '完成注册'),
        btnType: TGButtonType.Primary,
        isDisabled: this.busy,
        onTap: () => { this.onSubmit(); },
      })
    }
    .width('100%')
  }
}

import { rs } from '@tgoh/core';
import { ThemeManager, ThemeMetrics } from '@tgoh/uicomponents';
import { TGButton, TGButtonType } from '@tgoh/uicomponents';
import { TGInput } from '@tgoh/uicomponents';

/**
 * 登录步骤 1 — 验证码 (从 LoginScreen.ets 拆出)
 * 纯 props+回调: 验证码与类型提示由父组件持有, 提交走 onSubmit。
 * 重发验证码 (resendAuthenticationCode) 走 onResend; 父组件持有倒计时与重发中状态。
 */
@ComponentV2
export struct LoginCodeStep {
  @Param code: string = '';
  @Param busy: boolean = false;
  @Param codeTypeHint: string = '';
  // 重发验证码状态: resending=请求进行中, resendCooldown=倒计时剩余秒数 (0=可重发)
  @Param resending: boolean = false;
  @Param resendCooldown: number = 0;
  @Event onCodeChange: (v: string) => void = () => {};
  @Event onSubmit: () => void = () => {};
  @Event onResend: () => void = () => {};

  build() {
    Column() {
      Text(rs('verification_code', '验证码'))
        .fontSize(14)
        .fontWeight(FontWeight.Medium)
        .fontColor(ThemeManager.instance.colors.textPrimary)
        .width('100%')
        .margin({ bottom: 4 })
      if (this.codeTypeHint.length > 0) {
        Text(this.codeTypeHint)
          .fontSize(11)
          .fontColor(ThemeManager.instance.colors.textSecondary)
          .width('100%')
          .margin({ bottom: 8 })
      } else {
        Text(rs('login_code_sent_device', '验证码已发送到您的设备'))
          .fontSize(11)
          .fontColor(ThemeManager.instance.colors.textSecondary)
          .width('100%')
          .margin({ bottom: 8 })
      }
      TGInput({
        placeholder: rs('verification_code', '验证码'),
        value: this.code,
        inputType: InputType.Number,
        onValueChange: (v: string) => { this.onCodeChange(v); },
        onSubmitText: () => { this.onSubmit(); },
      })
        .margin({ bottom: 12 })
      TGButton({
        label: this.busy ? rs('please_wait', '请稍候…') : rs('login', '登录'),
        btnType: TGButtonType.Primary,
        isDisabled: this.busy,
        onTap: () => { this.onSubmit(); },
      })
      // 重发验证码按钮: 倒计时 >0 显示倒计时禁用, resending 显示"请稍候"禁用, 否则可点
      TGButton({
        label: this.resendLabel(),
        btnType: TGButtonType.Secondary,
        isDisabled: this.resending || this.resendCooldown > 0,
        onTap: () => { this.onResend(); },
      })
        .width('100%')
        .margin({ top: 8 })
    }
    .width('100%')
  }

  /** 重发按钮文案: 重发中→请稍候, 倒计时中→X秒后可重发, 否则→重新发送 */
  private resendLabel(): string {
    if (this.resending) return rs('please_wait', '请稍候…');
    if (this.resendCooldown > 0) {
      return rs('login_code_resend_in', String(this.resendCooldown) + 's 后可重发', String(this.resendCooldown));
    }
    return rs('login_code_resend', '重新发送');
  }
}

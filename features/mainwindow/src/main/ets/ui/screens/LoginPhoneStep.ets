import { rs } from '@tgoh/core';
import { ThemeManager, ThemeMetrics } from '@tgoh/uicomponents';
import { TGButton, TGButtonType } from '@tgoh/uicomponents';
import { TGInput } from '@tgoh/uicomponents';
import { CountryInfo } from '../../pc/intro/CountrySelect';

/**
 * 登录步骤 0 — 手机号 (从 LoginScreen.ets 拆出)
 * 纯 props+回调: 手机号/国家选择/条款链接/扫码入口的状态与逻辑均由父组件持有,
 * 本组件只负责渲染与上抛事件。
 */
@ComponentV2
export struct LoginPhoneStep {
  @Param phone: string = '';
  @Param busy: boolean = false;
  @Param selectedCountry: CountryInfo | null = null;
  @Event onPhoneChange: (v: string) => void = () => {};
  @Event onSelectCountry: () => void = () => {};
  @Event onSubmit: () => void = () => {};
  @Event onQrLogin: () => void = () => {};
  @Event onOpenUrl: (url: string) => void = () => {};

  build() {
    Column() {
      Text(rs('login_phone_title', '手机号登录'))
        .fontSize(14)
        .fontWeight(FontWeight.Medium)
        .fontColor(ThemeManager.instance.colors.textPrimary)
        .width('100%')
        .margin({ bottom: 8 })
      Row() {
        // 国家选择按钮
        Column() {
          if (this.selectedCountry !== null) {
            Text(this.selectedCountry.name)
              .fontSize(11)
              .fontColor(ThemeManager.instance.colors.textSecondary)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
          Row() {
            Text(this.selectedCountry !== null ? this.selectedCountry.fullCode : '+')
              .fontSize(15)
              .fontColor(ThemeManager.instance.colors.textPrimary)
              .fontWeight(FontWeight.Medium)
            Text(' ▾')
              .fontSize(12)
              .fontColor(ThemeManager.instance.colors.textSecondary)
          }
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(0.35)
        .height(48)
        .justifyContent(FlexAlign.Center)
        .borderRadius(ThemeMetrics.RADIUS_M)
        .backgroundColor(ThemeManager.instance.colors.inputBg)
        .padding({ left: 12 })
        .onClick(() => { this.onSelectCountry(); })

        TGInput({
          placeholder: rs('contact_phone_hint', '手机号'),
          value: this.phone,
          inputType: InputType.PhoneNumber,
          onValueChange: (v: string) => { this.onPhoneChange(v); },
          // busy 期间提交必须惰性 (与继续按钮 isDisabled 同语义): 键盘回车不再重复触发
          // onSubmit, 防在途 sendPhoneNumber 未返回时二次提交
          onSubmitText: () => { if (!this.busy) { this.onSubmit(); } },
        })
          .layoutWeight(0.65)
          .margin({ left: 8 })
      }
      .width('100%')
      .margin({ bottom: 12 })
      TGButton({
        label: this.busy ? rs('please_wait', '请稍候…') : rs('login_continue', '继续'),
        btnType: TGButtonType.Primary,
        isDisabled: this.busy,
        onTap: () => { this.onSubmit(); },
      })
      Text(rs('login_tos_agree', '登录即代表同意 Telegram 服务条款与隐私政策'))
        .fontSize(11)
        .fontColor(ThemeManager.instance.colors.link)
        .textAlign(TextAlign.Center)
        .margin({ top: 10 })
        .onClick(() => { this.onOpenUrl('https://telegram.org/tos'); })
      Text(rs('privacy_policy', '隐私政策'))
        .fontSize(11)
        .fontColor(ThemeManager.instance.colors.textTertiary)
        .margin({ top: 4 })
        .onClick(() => { this.onOpenUrl('https://telegram.org/privacy'); })
      Text(rs('login_qr', '扫码登录'))
        .fontSize(13)
        .fontColor(ThemeManager.instance.colors.link)
        .width('100%')
        .textAlign(TextAlign.Center)
        .padding(12)
        .onClick(() => {
          this.onQrLogin();
        })
    }
    .width('100%')
  }
}

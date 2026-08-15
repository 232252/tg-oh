import { rs } from '@tgoh/core';
import { ThemeManager, ThemeMetrics } from '@tgoh/uicomponents';
import { TGButton, TGButtonType } from '@tgoh/uicomponents';
import { SYM_EXCLAMATION } from '@tgoh/uicomponents';

/**
 * 登录步骤 3 — 扫码登录 (从 LoginScreen.ets 拆出)
 * 三态: 二维码可用 / 获取中(加载) / 获取失败(重试);
 * 纯 props+回调: 刷新与返回手机号的行为由父组件决定。
 */
@ComponentV2
export struct LoginQrStep {
  @Param qrLink: string = '';
  @Param qrRequesting: boolean = false;
  @Event onRefresh: () => void = () => {};
  @Event onBackToPhone: () => void = () => {};

  build() {
    Column() {
      Text(rs('login_qr', '扫码登录'))
        .fontSize(14)
        .fontWeight(FontWeight.Medium)
        .fontColor(ThemeManager.instance.colors.textPrimary)
        .width('100%')
        .margin({ bottom: 8 })
      if (this.qrLink.length > 0) {
        QRCode(this.qrLink)
          .width(200)
          .height(200)
          .backgroundColor(Color.White)
          .margin({ bottom: 10 })
        Text(rs('qr_scan_phone', '使用手机 Telegram 扫描二维码登录'))
          .fontSize(12)
          .fontColor(ThemeManager.instance.colors.textSecondary)
          .width('100%')
          .textAlign(TextAlign.Center)
          .margin({ bottom: 4 })
        Text(rs('qr_expire_refresh', '二维码过期后会自动刷新，请用最新二维码扫码'))
          .fontSize(10)
          .fontColor(ThemeManager.instance.colors.textTertiary)
          .width('100%')
          .textAlign(TextAlign.Center)
          .margin({ bottom: 10 })
        Row() {
          Text(rs('qr_refresh_btn', '刷新二维码'))
            .fontSize(12)
            .fontColor(ThemeManager.instance.colors.link)
            .padding({ left: 12, right: 12, top: 6, bottom: 6 })
            .borderRadius(8)
            .onClick(() => {
              this.onRefresh();
            })
          Text(rs('login_by_phone_arrow', '用手机号登录 ›'))
            .fontSize(12)
            .fontColor(ThemeManager.instance.colors.textSecondary)
            .padding({ left: 12, right: 12, top: 6, bottom: 6 })
            .borderRadius(8)
            .onClick(() => {
              this.onBackToPhone();
            })
        }
        .width('100%')
        .justifyContent(FlexAlign.Center)
      } else if (this.qrRequesting) {
        Column() {
          LoadingProgress()
            .width(28)
            .height(28)
            .color(ThemeManager.instance.colors.primary)
            .margin({ bottom: 8 })
          Text(rs('qr_fetching', '正在获取二维码…'))
            .fontSize(13)
            .fontColor(ThemeManager.instance.colors.textTertiary)
        }
        .width('100%')
        .padding(20)
        .justifyContent(FlexAlign.Center)
        .alignItems(HorizontalAlign.Center)
      } else {
        Column() {
          SymbolGlyph(SYM_EXCLAMATION)
            .fontSize(28)
            .margin({ bottom: 8 })
          Text(rs('qr_fetch_failed', '二维码获取失败，请检查网络连接后重试'))
            .fontSize(13)
            .fontColor(ThemeManager.instance.colors.textSecondary)
            .width('100%')
            .textAlign(TextAlign.Center)
            .margin({ bottom: 10 })
          TGButton({
            label: rs('qr_refetch_btn', '重新获取'),
            btnType: TGButtonType.Primary,
            onTap: () => {
              this.onRefresh();
            },
          })
            .constraintSize({ maxWidth: 160 })
          Text(rs('login_by_phone_arrow', '用手机号登录 ›'))
            .fontSize(12)
            .fontColor(ThemeManager.instance.colors.textSecondary)
            .padding({ left: 12, right: 12, top: 6, bottom: 6 })
            .borderRadius(8)
            .onClick(() => {
              this.onBackToPhone();
            })
        }
        .width('100%')
        .padding(20)
        .justifyContent(FlexAlign.Center)
        .alignItems(HorizontalAlign.Center)
      }
    }
    .width('100%')
  }
}

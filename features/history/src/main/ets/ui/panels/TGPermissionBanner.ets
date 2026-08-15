import { SYM_STOP } from '@tgoh/uicomponents';

/**
 * 写权限受限提示条 (⛔ 仅管理员可发言 / 您已被禁言, tdesktop WriteRestriction 语义)。
 * 从 Composer build() 抽出, 纯展示: 图标 + 提示文本。
 * props: text (受限提示文案); 可见性由调用方 if (writeRestricted) 控制。
 * 样式与 Composer 原实现逐像素一致。
 */
@ComponentV2
export struct TGPermissionBanner {
  @Param text: string = '';

  build() {
    Row() {
      // 已替换 SYM_STOP (禁止; stop_circle 近似)
      SymbolGlyph(SYM_STOP)
        .fontSize(14)
        .fontColor([$r('app.color.pc_text_hint')])
        .margin({ right: 6 })
      Text(this.text)
        .fontSize(13)
        .fontColor($r('app.color.pc_text_hint'))
    }
    .width('100%')
    .height(44)
    .justifyContent(FlexAlign.Center)
    .backgroundColor($r('app.color.pc_bg'))
  }
}

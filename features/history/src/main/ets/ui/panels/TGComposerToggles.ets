/**
 * 编辑框右侧开关组 (无声发送 🔕/🔔 + 链接预览 🔗/🚫🔗)。
 * 从 Composer build() 抽出,
 * 纯展示: 开关状态 + 点击回调; 开关状态与 Toast 提示逻辑留在 Composer。
 * props: showSilent (是否显示无声发送, 仅频道/广播, PC 行为) / silentOn / linkOn /
 *        onToggleSilent / onToggleLink。
 * 样式与 Composer 原实现逐像素一致。
 * 图标: 🔕/🔔 → SYM_BELL_SLASH/SYM_BELL 矢量; 🚫🔗 → SYM_LINK 禁用态灰显。
 */
import { SYM_BELL, SYM_BELL_SLASH, SYM_LINK } from '@tgoh/uicomponents';
import { rs } from '@tgoh/core';

@ComponentV2
export struct TGComposerToggles {

  @Param showSilent: boolean = false;
  @Param silentOn: boolean = false;
  @Param linkOn: boolean = false;
  @Param onToggleSilent: () => void = () => {};
  @Param onToggleLink: () => void = () => {};

  build() {
    Row() {
      // 无声发送切换 (仅频道/广播显示, PC 行为)
      if (this.showSilent) {
        Row() {
          SymbolGlyph(this.silentOn ? SYM_BELL_SLASH : SYM_BELL)
            .fontSize(16)
            .fontColor([$r('app.color.pc_text_secondary')])
        }
        .width(36)
        .height(36)
        .justifyContent(FlexAlign.Center)
        .borderRadius(18)
        .backgroundColor(this.silentOn ? $r('app.color.pc_selected_bg') : Color.Transparent)
        .onClick(() => { this.onToggleSilent(); })
        .accessibilityText(rs('send_silently', '无声发送'))
      }

      // 链接预览开关 (勾选=启用预览 → 醒目色; 未勾选 → 灰显; R29 修正 17-6 勾选语义反转,
      // 状态经 linkOn=!disableLinkPreview 映射, 点击回调翻转内部禁用语义)
      Row() {
        SymbolGlyph(SYM_LINK)
          .fontSize(16)
          .fontColor([this.linkOn ? $r('app.color.pc_accent') : $r('app.color.pc_text_hint')])
      }
      .width(36)
      .height(36)
      .justifyContent(FlexAlign.Center)
      .borderRadius(18)
      .backgroundColor(this.linkOn ? $r('app.color.pc_selected_bg') : Color.Transparent)
      .margin({ left: 4 })
      .onClick(() => { this.onToggleLink(); })
      .accessibilityText(rs('link_preview', '链接预览'))
    }
    // 首开关距输入框的 8vp 前距提至容器级: 仅链接开关显示 (非频道, showSilent=false) 时
    // 仍保持 8vp, 与频道双开关布局一致 (前距 8 + 开关间 4, 逐像素不变)
    .margin({ left: 8 })
  }
}

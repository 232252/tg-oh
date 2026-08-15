/**
 * 编辑框工具条按钮组 (emoji 😊 / 贴纸 🖼️ / GIF 面板切换)。
 * 从 Composer build() 抽出,
 * 纯展示: 各按钮激活态 + 点击回调; 面板开关状态与 PerfMonitor 逻辑留在 Composer。
 * props: showEmoji/showStickers/showGifs (激活态) / onEmoji/onSticker/onGif。
 * 样式与 Composer 原实现逐像素一致。
 * 图标: 😊 → SYM_SMILE 矢量; 🖼️ → SYM_CAMERA 矢量 (photo 无等价物, camera 近似)。
 */
import { SYM_SMILE, SYM_CAMERA } from '@tgoh/uicomponents';
import { rs } from '@tgoh/core';

@ComponentV2
export struct TGComposerToolbar {

  /** 面板开关一律 @Param 单向同步 (契约 §7 装饰器矩阵: V2 面板开关不得用普通字段 —
   *  普通字段仅初始化赋值一次, 父级 @Local 变化不传导 → 点击后按钮高亮不刷新,
   *  面板实际已开但无视觉反馈); @Param 随父级 @Local 变化即时刷新, 激活态高亮同步更新 */
  @Param showEmoji: boolean = false;
  @Param showStickers: boolean = false;
  @Param showGifs: boolean = false;
  @Param onEmoji: () => void = () => {};
  @Param onSticker: () => void = () => {};
  @Param onGif: () => void = () => {};

  build() {
    Row() {
      // emoji 按钮 (tdesktop: 编辑框左侧 emoji 面板; 激活态 pc_accent 高亮, 同 GIF 按钮)
      Row() {
        SymbolGlyph(SYM_SMILE)
          .fontSize(18)
          .fontColor([this.showEmoji ? $r('app.color.pc_accent') : $r('app.color.pc_text_secondary')])
      }
      .width(36)
      .height(44)
      .justifyContent(FlexAlign.Center)
      .accessibilityText(rs('emoji', '表情'))
      .onClick(() => { this.onEmoji(); })
      // 贴纸按钮 (StickerPanel 此前无入口, 贴纸功能不可达)
      // 已替换 SYM_CAMERA (photo 无等价物, camera 近似)
      Row() {
        SymbolGlyph(SYM_CAMERA)
          .fontSize(18)
          .fontColor([this.showStickers ? $r('app.color.pc_accent') : $r('app.color.pc_text_secondary')])
      }
      .width(36)
      .height(44)
      .justifyContent(FlexAlign.Center)
      .accessibilityText(rs('stickers', '贴纸'))
      .onClick(() => { this.onSticker(); })
      // GIF 按钮 (已收藏 GIF 面板)
      Text('GIF')
        .fontSize(12)
        .fontWeight(FontWeight.Medium)
        .fontColor(this.showGifs ? $r('app.color.pc_accent') : $r('app.color.pc_text_secondary'))
        .width(36)
        .height(44)
        .textAlign(TextAlign.Center)
        .onClick(() => { this.onGif(); })
    }
  }
}

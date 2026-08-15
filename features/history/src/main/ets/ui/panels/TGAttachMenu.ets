/**
 * 附件菜单 (相册/文件/拍摄/投票/联系人/位置/格式排版)。
 * 从 Composer 抽出。PasteButton 与位置输入区为 Composer 特有, 保留在调用方。
 * props: onPick(type) — type: 'album'|'file'|'camera'|'poll'|'contact'|'location'|'format'。
 * 样式与 Composer 原实现逐像素一致。
 * 图标: 有 sys.symbol 等价物用矢量 (📄→doc/📷→camera/👤→person),
 *       无等价物 (🖼️/📊/📍) 保留 emoji。
 */
import { SYM_CAMERA, SYM_DOC, SYM_PERSON, SYM_TEXTFORMAT } from '@tgoh/uicomponents';
import { rs } from '@tgoh/core';

@ComponentV2
export struct TGAttachMenu {

  @Param onPick: (type: string) => void = () => {};

  @Builder
  item(icon: Resource | string, label: string, type: string) {
    Row() {
      if (typeof icon !== 'string') {
        SymbolGlyph(icon)
          .fontSize(18)
          .width(28)
      } else {
        Text(icon as string).fontSize(18).width(28).textAlign(TextAlign.Center)
      }
      Text(label).fontSize(14).fontColor($r('app.color.pc_text'))
    }
    .width('100%')
    // R61 (00-VERIFY P2): 项高 40→36 + 2vp 项距 — 7 项合计 266vp (原 280) 更紧凑,
    // 末项与下方 PasteButton 间距由 TGAttachMenuLayer 底部内边距兜底
    .height(36)
    .padding({ left: 12 })
    // R61 (00-VERIFY P2): 项距 — 每项 40vp 零间距偏高, 收至 36vp + 2vp 呼吸感
    .margin({ bottom: 2 })
    .onClick(() => {
      this.onPick(type);
    })
  }

  build() {
    Column() {
      // 图标: 🖼️ 相册 无 sys.symbol 等价物 (photo 无效), 保留 emoji
      this.item('🖼️', rs('attach_album', '相册'), 'album')
      // 移除『编辑图片』菜单项 (原实现为选图直发的欺骗桩, 无编辑行为)
      this.item(SYM_DOC, rs('file', '文件'), 'file')
      this.item(SYM_CAMERA, rs('attach_capture', '拍摄'), 'camera')
      // 图标: 📊 投票 无 sys.symbol 等价物 (chart_bar 无效), 保留 emoji
      this.item('📊', rs('poll', '投票'), 'poll')
      // 分享联系人 / 位置 (tdesktop 附件菜单)
      this.item(SYM_PERSON, rs('contacts_title', '联系人'), 'contact')
      // 图标: 📍 位置 无 sys.symbol 等价物 (location 无效), 保留 emoji
      this.item('📍', rs('location', '位置'), 'location')
      // 富文本格式排版入口 (展开/收起格式条; 用户要求格式工具收进扩展而非常驻输入区)
      this.item(SYM_TEXTFORMAT, rs('attach_format', '格式排版'), 'format')
    }
    .width('100%')
  }
}

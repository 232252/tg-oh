/**
 * PC 矢量图标: SymbolGlyph (鸿蒙6 系统符号库) 优先, emoji/文本回退
 *
 * - icon: $r('sys.symbol.xxx') 资源 → SymbolGlyph 矢量渲染
 *   (随主题变色、无损缩放、与系统风格一致; 符号名需编译期有效, 见 docs/ui/03)
 * - icon: 字符串 → Text emoji 回退 (渐进迁移期, 与既有视觉逐像素一致)
 *
 * 用法:
 *   PCIcon({ icon: $r('sys.symbol.bell'), iconSize: 18 })   // 矢量
 *   PCIcon({ icon: '🔔', iconSize: 18 })                     // emoji 回退
 *   PCIcon({ icon: icon, iconSize: 18 })                     // 组件参数透传 (Resource | string)
 *
 * - iconSize: 字号/符号尺寸 (命名避开 ArkUI 内置 size 通用属性)
 * - slotWidth: 槽位宽度 (对齐既有行组件 28 图标槽; 命名避开内置 width)
 * - color: SymbolGlyph 符号颜色 (emoji 形态忽略, 保持原生彩色)
 */
@ComponentV2
export struct PCIcon {
  @Param icon: Resource | string = '';
  @Param iconSize: number = 18;
  @Param slotWidth: number = 28;
  @Param color: ResourceColor = $r('app.color.pc_text');

  build() {
    if (typeof this.icon !== 'string') {
      // SymbolGlyph: 官方语义 — 参数须为 $r('sys.symbol.*') 系统符号资源 (字符串不合法);
      // fontSize 控制符号渲染尺寸, fontColor 传数组按图层着色 (单元素 = 整体单色随主题);
      // 符号名编译期校验, 无效名 BUILD FAILED (见 PCSymbols.ets 头注)
      SymbolGlyph(this.icon)
        .fontSize(this.iconSize)
        .fontColor([this.color])
        .width(this.slotWidth)
    } else {
      Text(this.icon as string)
        .fontSize(this.iconSize)
        .width(this.slotWidth)
        .textAlign(TextAlign.Center)
    }
  }
}

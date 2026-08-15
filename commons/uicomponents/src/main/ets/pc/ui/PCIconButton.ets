import { rs } from '@tgoh/core';

/**
 * PC 风图标按钮 (tdesktop 顶栏按钮: 悬停圆底 + 点击反馈)
 * 统一所有顶栏/列表操作按钮的 hover 视觉, 替代散落的 Text 按钮
 */
@ComponentV2
export struct PCIconButton {
  /** 图标 ($r('sys.symbol.xxx') 矢量 或 emoji 字符串) */
  @Param icon: Resource | string = '';
  /** 提示文案 (当前作为无障碍描述供读屏朗读; 简化: 尚未实现 hover tooltip) */
  @Param tip: string = '';
  /** 图标颜色 (缺省用 pc_text_secondary) */
  @Param color: ResourceColor = $r('app.color.pc_text_secondary');
  /** 尺寸 (直径) */
  @Param btnSize: number = 36;
  @Param action: () => void = () => {};
  @Local hovered: boolean = false;
  @Local pressed: boolean = false;

  build() {
    if (typeof this.icon === 'string' && (this.icon as string).length === 0) {
      // icon 缺省 (默认 ''): 整行不渲染 — 调用方漏传 icon 时不产生空白可点击区域
    } else {
      Row() {
        if (typeof this.icon !== 'string') {
          // SymbolGlyph 矢量图标: 系统符号随 hover 经 fontColor 数组切换强调色 (矢量形态颜色可编程,
          // 与 emoji 分支不同), 无需按色维护多套像素图; 符号名编译期校验 (见 PCSymbols.ets)
          // 官方文档: harmonyos-docs/zh-cn/application-dev/reference/apis-arkui/arkui-ts/
          //   ts-universal-attributes-attribute-symbolglyphmodifier.md (SymbolGlyph 组件文档
          //   ts-basic-components-symbolglyph.md 本地快照未收录, 在线见 gitee openharmony/docs master)
          SymbolGlyph(this.icon)
            .fontSize(this.btnSize >= 40 ? 20 : 17)
            .fontColor([this.hovered ? $r('app.color.pc_accent') : this.color])
        } else {
          Text(this.icon as string)
            .fontSize(this.btnSize >= 40 ? 20 : 17)
            .fontColor(this.hovered ? $r('app.color.pc_accent') : this.color)
        }
      }
      .width(this.btnSize)
      .height(this.btnSize)
      .justifyContent(FlexAlign.Center)
      .borderRadius(this.btnSize / 2)
      .backgroundColor(this.hovered ? $r('app.color.pc_hover') : Color.Transparent)
      .scale(this.pressed ? { x: 0.96, y: 0.96 } : { x: 1, y: 1 }) // spec 19.4 按钮点击: scale 0.96 (原 0.88)
      .onHover((h: boolean) => {
        this.hovered = h;
      })
      .onTouch((e: TouchEvent) => {
        // F35: Up/Cancel 均复位 pressed, 防手势被系统打断 (滑动取消等) 后按钮卡死按压态
        if (e.type === TouchType.Down) {
          this.pressed = true;
        } else if (e.type === TouchType.Up || e.type === TouchType.Cancel) {
          this.pressed = false;
        }
      })
      .onClick(() => {
        this.action();
      })
      // R52 F007: PC 键盘可达性 (tdesktop 全键盘可达) — Row 配 onClick 虽可隐式获焦
      // (ts-universal-focus-event.md), 仍显式 focusable(true) 声明意图; onKeyEvent 消费
      // Enter/Space 触发 action, 返回 true 表示按键已处理 (API15+ boolean 形),
      // 防框架默认行为重复触发, 且不冒泡给上层快捷键链路
      // 官方: harmonyos-docs/zh-cn/application-dev/ui/arkts-common-events-focus-event.md +
      //   reference/apis-arkui/arkui-ts/ts-universal-events-key.md
      .focusable(true)
      .onKeyEvent((event: KeyEvent): boolean => {
        if (event.type === KeyType.Down && (event.keyCode === 2054 || event.keyCode === 2050)) { // 2054=KeyCode.KEYCODE_ENTER, 2050=KeyCode.KEYCODE_SPACE
          this.action();
          return true;
        }
        return false;
      })
      // 无障碍描述 (屏幕阅读器朗读图标按钮用途; R49 F82: tip 为空回退默认「按钮」,
      // 杜绝空标签读屏盲区 — 调用方应尽量传 tip 承载具体语义; 文案走 rs() i18n,
      // key 未入库时回退中文字面量, 见 @tgoh/core ResText)
      .accessibilityText(this.tip.length > 0 ? this.tip : rs('button', '按钮'))
      .animation({ duration: 120, curve: Curve.EaseOut })
    }
  }
}

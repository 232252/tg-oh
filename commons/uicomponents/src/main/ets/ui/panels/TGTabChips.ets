import { ThemeManager } from '../theme/Theme';

/** Tab 定义 (key=切换值, label=显示文本) */
interface TabDef {
  key: string;
  label: string;
}

/**
 * 通用 Tab 切换条 (chips 样式, 激活项高亮)。
 * 从 SharedMediaPanel tabChip 提炼, 供共享媒体/设置等 Tab 面板复用。
 * props: tabs (TabDef[]) / active (当前 key) / onSelect(key)。
 */
@ComponentV2
export struct TGTabChips {
  @Param tabs: TabDef[] = [];
  @Param active: string = '';
  @Param onSelect: (key: string) => void = () => {};
  /** hover 中的 chip key (桌面端悬停反馈) */
  @Local hoveredKey: string = '';
  /** 按压中的 chip key (按压反馈; Up/Cancel 复位防卡死, 同 PCIconButton F35) */
  @Local pressedKey: string = '';

  build() {
    Row() {
      ForEach(this.tabs, (t: TabDef, index: number) => {
        Text(t.label)
          .fontSize(13)
          // R52: hover 反馈 — 非激活 chip 文字加深 (textSecondary → textPrimary token), 与主题联动
          // R53: 激活 chip 文字改走 onPrimary token (原硬编码 Color.White) — 浅色 #FFFFFF 行为不变;
          // 深色 accent #5EB5F7 (浅蓝) 配白字对比仅 ≈2.2:1 不达 WCAG AA 4.5 (13px 文本), onPrimary
          // 深色值 #111111 对比 ≈8.6:1 达标且随主题联动 (同 TGButton 色块底文字先例, 色块上文字语义)
          .fontColor(this.active === t.key ? ThemeManager.instance.colors.onPrimary :
            (this.hoveredKey === t.key ? ThemeManager.instance.colors.textPrimary : ThemeManager.instance.colors.textSecondary))
          .backgroundColor(this.active === t.key ? ThemeManager.instance.colors.accent : ThemeManager.instance.colors.surfaceHover)
          // R52: 320vp 扩展列 5 tab 总宽超可用宽 (296vp) 时末 tab 被右缘裁切不可点 —
          // 调小内边距/间距 (14→10, 8→6) 使 5 tab 完整容纳; 超长文案 (未来 en_US 补齐后
          // 的 6~9 字符单词) 由 flexShrink+maxLines+Ellipsis 收缩省略兜底, 不裁切、保持可点
          .padding({ left: 10, right: 10, top: 5, bottom: 5 })
          .borderRadius(12)
          // 末个 chip 不追加右间距: 原固定 right:6 使行尾多出 6vp, 整组相对容器右缘不对称 (视觉左偏)
          .margin({ right: index === this.tabs.length - 1 ? 0 : 6 })
          // Flex 布局收缩 (容器超宽时按比例压缩 Text; 官方建议溢出文本配 maxLines+Ellipsis 省略,
          // 参见 harmonyos-docs/zh-cn/application-dev/reference/apis-arkui/arkui-ts/ts-universal-attributes-layout-constraints.md)
          .flexShrink(1)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .onHover((h: boolean) => {
            this.hoveredKey = h ? t.key : '';
          })
          .onTouch((e: TouchEvent) => {
            // F35 同款: Up/Cancel 均复位 pressed, 防手势被系统打断 (滑动取消等) 后按钮卡死按压态
            if (e.type === TouchType.Down) {
              this.pressedKey = t.key;
            } else if (e.type === TouchType.Up || e.type === TouchType.Cancel) {
              this.pressedKey = '';
            }
          })
          .scale(this.pressedKey === t.key ? { x: 0.95, y: 0.95 } : { x: 1, y: 1 })
          .onClick(() => { this.onSelect(t.key); })
          // R52: 无障碍选中态播报 (API 12+, minAPIVersion 22 兼容; Text 自带文本朗读, 选中态由
          // 系统读屏播报「已选中」, 读屏可区分激活 tab; 未加 accessibilityGroup 聚合 —
          // 整条 tab 一次读完体验差, 逐 chip 播报更符合读屏导航习惯)
          .accessibilitySelected(this.active === t.key)
          // 属性动画 120ms (同 PCIconButton 反馈节奏; 覆盖 hover 文字色/按压 scale/
          // 激活切换背景过渡, 对应 ui-design-spec 16.5 tab 选中过渡最低档)
          .animation({ duration: 120, curve: Curve.EaseOut })
      }, (t: TabDef) => t.key)
    }
    .width('100%')
    .height(40)
    .padding({ left: 12, right: 12 })
    .alignItems(VerticalAlign.Center)
  }
}

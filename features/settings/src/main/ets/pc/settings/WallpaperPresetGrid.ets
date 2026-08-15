import { colorToHex } from './WallpaperItem';

/**
 * 预设色块网格 (自 WallpaperPanel 拆出)。
 * 纯展示: 色块渐变渲染 + 选中描边; 数据与选中动作经 props/回调注入。
 */

/**
 * 预设色块单项 (H-09 hover 放大预览, StickerGrid 同款模式)
 * 独立组件: ForEach 项内自持 hover 态 (hover 放大随项局部更新, 防整网格重渲染),
 * hover → 1.15x 放大 + 120ms 隐式动画, zIndex 提升浮层不被相邻项遮盖。
 */
@ComponentV2
struct WallpaperPresetGridItem {
  /** 单组渐变颜色 (两色) */
  @Param colors: number[] = [0, 0];
  /** 是否选中 (选中描边) */
  @Param isSelected: boolean = false;
  /** 点击色块 (回传下标由父级闭包绑定) */
  @Param onTap: () => void = () => {};
  @Local hovered: boolean = false;

  build() {
    Column() {
      Column()
        .width(44)
        .height(44)
        .borderRadius(22)
        .linearGradient({
          direction: GradientDirection.Bottom,
          colors: [[colorToHex(this.colors[0]), 0.0], [colorToHex(this.colors[1]), 1.0]],
        })
        .border({
          width: this.isSelected ? 3 : 1,
          color: this.isSelected ? $r('app.color.pc_accent') : $r('app.color.pc_divider'),
        })
    }
    .margin(6)
    // H-09: hover 放大预览 (120ms 隐式动画; zIndex 保证浮于相邻项上层)
    .scale(this.hovered ? { x: 1.15, y: 1.15 } : { x: 1, y: 1 })
    .zIndex(this.hovered ? 1 : 0)
    .onHover((h: boolean) => {
      this.hovered = h;
    })
    .animation({ duration: 120, curve: Curve.EaseOut })
    .onClick(() => { this.onTap(); })
  }
}

@ComponentV2
export struct WallpaperPresetGrid {
  /** 预设色块 (对应 3 色渐变 + 额外扩展) */
  @Param colors: number[][] = [];
  /** 当前选中的预设色块下标 (-1/越界 = 无选中) */
  @Param selectedIndex: number = -1;
  /** 点击色块 (回传下标) */
  @Param onSelect: (idx: number) => void = () => {};

  build() {
    Flex({ wrap: FlexWrap.Wrap, justifyContent: FlexAlign.Start }) {
      ForEach(this.colors, (colors: number[], idx: number) => {
        WallpaperPresetGridItem({
          colors: colors,
          isSelected: this.selectedIndex === idx,
          onTap: () => { this.onSelect(idx); },
        })
      }, (colors: number[], idx: number) => String(idx))
    }
    .width('100%')
    .padding({ left: 10, right: 10 })
  }
}

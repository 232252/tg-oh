/**
 * PC 全屏覆盖层: 统一 遮罩+子面板 的堆叠骨架
 *
 * 收敛 MainWindow / HistoryPanel / SettingsPanel / AdvancedPanel 中手写的
 * "Stack{ 全屏遮罩 Column + 子面板 }" 重复块 (约 12 行/块, 全仓 78 处 pc_overlay)。
 * 根节点统一 220ms 淡入淡出过渡 (父遮罩 ≥ 子面板最大动画 220ms, 避免转场撕裂)。
 *
 * 用法:
 *   if (this.showX) {
 *     PCOverlay({ onClose: () => { this.showX = false; } }) {
 *       ChildPanel({ onClose: () => { this.showX = false; } })
 *     }
 *   }
 *
 * - onClose: 点击遮罩时回调 (由调用方负责置 false)
 * - content: 子面板内容 (@BuilderParam; 面板自身过渡动画在内容内声明)
 */
@ComponentV2
export struct PCOverlay {
  @Param onClose: () => void = () => {};
  @BuilderParam content: () => void = this.emptyBuilder;

  @Builder
  emptyBuilder() {
  }

  build() {
    Stack() {
      Column()
        .width('100%')
        .height('100%')
        // 弹窗遮罩景深模糊 (COMPONENT_THICK 模糊背景区分前后层级)
        .backgroundColor($r('app.color.pc_overlay'))
        // backgroundBlurStyle: 官方语义 — 背景模糊样式; BlurStyle 数值越小模糊越重、
        // GPU 开销越大 (BACKGROUND_REGULAR=1 重模糊, COMPONENT_THICK=6 轻模糊);
        // 全屏遮罩大面积常驻模糊原用 BACKGROUND_REGULAR 开销过高, 改轻量级
        // COMPONENT_THICK (组件级模糊) 兼顾层级区分与渲染性能 (kit-arkui.md §5 渲染性能)
        .backgroundBlurStyle(BlurStyle.COMPONENT_THICK)
        .onClick(() => { this.onClose(); })
      this.content()
    }
    .width('100%')
    .height('100%')
    // transition: 官方语义 — 组件挂载/卸载转场动画 (if 条件重建时执行, 常驻组件不触发);
    // 陷阱: 浮层转场时长需父≥子, 面板动画原为 220ms (SharePickPanel/EmojiPanel 等),
    // 180ms 会造成"父已走完、子还在动"的视觉撕裂; 现统一 220ms 对齐最大子面板时长,
    // 短于 220ms 的子面板 (HistoryPanel 200ms) 先淡出、遮罩殿后, 层级消退顺序自然
    .transition(TransitionEffect.OPACITY.animation({ duration: 220, curve: Curve.EaseOut }))
  }
}

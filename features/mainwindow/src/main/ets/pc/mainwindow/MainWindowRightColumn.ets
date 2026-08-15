import { SharedMediaPanel } from '@tgoh/history';
import { EXT_W } from './WindowLayout';

/**
 * 最右扩展列 (4栏, 共享媒体, 可收起; 自带容器: 左边框 + 左滑收起手势)。
 * 由文件级 @Builder 重建为 V2 @ComponentV2 (根因修复: 文件级 @Builder 传 class 实例
 * 属按值传递, 状态变量改变不引起 @Builder 内 UI 刷新 — 官方 arkts-builder.md:119/210;
 * 组件化后宽度 @Param 直传, 回调 @Event 上抛, 与 InfoColumn 同款)。
 */
@ComponentV2
export struct RightColumn {
  @Param columnWidth: number = EXT_W;
  // ===== 回调 (@Event: 父组件重渲染时重新赋值, 不参与依赖追踪) =====
  @Event onClose: () => void = () => {};

  build() {
    Column() {
      SharedMediaPanel({
        onClose: () => {
          this.onClose();
        }
      })
    }
    .width(this.columnWidth)
    .height('100%')
    .backgroundColor($r('app.color.pc_bg'))
    .border({ width: { left: 1 }, color: $r('app.color.pc_divider') })
    // 向左滑出 → 收起 (与 ✕ 等效)
    .gesture(
      PanGesture({ direction: PanDirection.Horizontal, distance: 60 })
        .onActionEnd((event: GestureEvent) => {
          if (event.offsetX < -60) {
            this.onClose();
          }
        })
    )
  }
}

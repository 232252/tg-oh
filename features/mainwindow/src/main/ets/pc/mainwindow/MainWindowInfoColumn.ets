import { InfoScreen } from '@tgoh/settings';
import { INFO_W } from './WindowLayout';

/**
 * 详情列 (3栏) — 含 PanGesture 左滑收起手势。
 * V2 化 (R59): @Prop → @Param, 回调 → @Event。V2 父组件 (MainWindowColumns)
 * 重渲染时 @Param 直传, 子组件内部状态 @Local 独立追踪。
 */
@ComponentV2
export struct InfoColumn {
  @Param columnWidth: number = INFO_W;
  // ===== 回调 (@Event: 父组件重渲染时重新赋值, 不参与依赖追踪) =====
  @Event onClose: () => void = () => {};
  @Event onOpenSharedMedia: () => void = () => {};
  @Event onOpenChatSearch: () => void = () => {};

  build() {
    Column() {
      InfoScreen({
        onClose: () => {
          this.onClose();
        },
        // 共享媒体入口 → 打开 4 栏扩展列 (tdesktop 行为)
        onOpenSharedMedia: () => {
          this.onOpenSharedMedia();
        },
        // 搜索消息入口 → 打开会话内搜索浮层
        onOpenChatSearch: () => {
          this.onOpenChatSearch();
        }
      })
    }
    .width(this.columnWidth)
    .height('100%')
    .backgroundColor($r('app.color.pc_bg'))
    .border({ width: { left: 1 }, color: $r('app.color.pc_divider') })
    // tdesktop 行为: 把详情列向左滑出 → 收起 (等价点右上角 ‹)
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

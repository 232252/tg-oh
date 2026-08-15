import { rs } from '@tgoh/core';

/**
 * PC 风媒体查看器 — 左右导航箭头 + N/M 计数 (从 MediaViewer.ets 移出, R64-1c)
 * 来源: MediaViewer.ets L2590-2619 (左右箭头) + L2639-2651 ('N of M' 计数)
 * - 左右导航 (多图/多视频); 首/末张边界停止 (canPrev/canNext 由父组件经 ctl 计算下行,
 *   禁用样式 pc_text_hint + enabled 拦截点击); 左右箭头对称内缩 16vp
 * - 'N of M' 计数: 多张且非图片模式显示 (图片模式已由 ViewerImageControls 顶栏 [N/M]
 *   计数承载, 防双份计数叠显) — showCount = 父组件 paths.length>1 && (isVideo||isDocument)
 * - 根 Stack 全窗尺寸 (位置百分比相对本组件解析, 与 MediaViewer 媒体 Stack 同几何) +
 *   HitTestMode.Transparent (R63 控制层同款 — 空白区触摸穿透给下层媒体手势树)
 * - 箭头/计数 Text 加 HitTestMode.Block: 源实现为媒体 Stack 直接子节点 (Default 阻塞
 *   被其遮挡的兄弟节点=媒体), 移入 Transparent 根后以 Block 复刻同语义 — 自身命中
 *   (点击正常) + 遮挡区拦截媒体 (点 ‹ 不会同时触发下层单击关/播放暂停)
 */
@ComponentV2
export struct ViewerNavArrows {

  /** 媒体总项数 (<=1 不渲染箭头与计数) */
  @Param total: number = 0;
  /** 当前项索引 (0 基; 计数显示 [index+1/total]) */
  @Param curIndex: number = 0;
  /** N/M 计数显示开关 (父组件: 图片模式由顶栏计数承载, 仅视频/文档模式显示) */
  @Param showCount: boolean = false;
  /** 上一张可用 (父组件 ctl.canGoPrev(curIndex); false = 禁用样式 + enabled 拦截) */
  @Param canPrev: boolean = false;
  /** 下一张可用 (父组件 ctl.canGoNext(curIndex, total); false = 禁用样式 + enabled 拦截) */
  @Param canNext: boolean = false;
  /** 导航回调 (父组件 nav: 首/末张边界停止, 事件仍消费不冒泡) */
  @Param onNav: (delta: number) => void = (delta: number): void => {};

  build() {
    Stack() {
      // 左右导航 (多图/多视频); 首/末张边界停止 (禁用样式 pc_text_hint + enabled 拦截点击);
      // 左右箭头对称内缩 16vp (右箭头 position '100%' + translate 负偏移, 防 88% 随窗口加宽漂移)
      if (this.total > 1) {
        Text('‹')
          .fontSize(28)
          .fontColor(this.canPrev ? Color.White : $r('app.color.pc_text_hint'))
          .width(44)
          .height(44)
          .textAlign(TextAlign.Center)
          .backgroundColor($r('app.color.pc_overlay'))
          .borderRadius(22)
          .position({ x: 16, y: '50%' })
          .translate({ y: '-50%' })
          .enabled(this.canPrev)
          .onClick(() => { this.onNav(-1); })
          .accessibilityText(rs('viewer_prev', '上一张'))
          // R64-1c: Block 复刻源实现"直接子节点 Default 阻塞媒体"的命中语义
          // (根 Stack Transparent 透传空区, 箭头自身遮挡区仍拦截下层媒体手势)
          .hitTestBehavior(HitTestMode.Block)
        Text('›')
          .fontSize(28)
          .fontColor(this.canNext ? Color.White : $r('app.color.pc_text_hint'))
          .width(44)
          .height(44)
          .textAlign(TextAlign.Center)
          .backgroundColor($r('app.color.pc_overlay'))
          .borderRadius(22)
          .position({ x: '100%', y: '50%' })
          .translate({ x: -60, y: '-50%' })
          .enabled(this.canNext)
          .onClick(() => { this.onNav(1); })
          .accessibilityText(rs('viewer_next', '下一张'))
          // R64-1c: Block 复刻源实现"直接子节点 Default 阻塞媒体"的命中语义
          .hitTestBehavior(HitTestMode.Block)
      }

      // 标题 'N of M' (多张时显示; 左上角, 避开右上角控制条; 图片模式已由 ViewerImageControls
      // 顶栏 [N/M] 计数承载 (UI§4.1), 本指示仅视频/文档模式保留 — 防双份计数叠显)
      if (this.total > 1 && this.showCount) {
        Text((this.curIndex + 1) + ' of ' + this.total)
          .fontSize(13)
          .fontColor(Color.White)
          .height(28)
          .padding({ left: 14, right: 14 })
          .textAlign(TextAlign.Center)
          .backgroundColor($r('app.color.pc_overlay'))
          .borderRadius(14)
          .position({ x: 16, y: 64 })
          // R64-1c: Block 复刻源实现"直接子节点 Default 阻塞媒体"的命中语义 (纯展示, 不拦下层手势)
          .hitTestBehavior(HitTestMode.Block)
      }
    }
    .width('100%')
    .height('100%')
    // R63 控制层同款: Transparent — 箭头遮挡区外触摸穿透给下层媒体手势树
    .hitTestBehavior(HitTestMode.Transparent)
  }
}

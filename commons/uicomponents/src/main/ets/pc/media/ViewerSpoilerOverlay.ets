import { rs } from '@tgoh/core';
import { SYM_LOCK } from '../common/PCSymbols';

/**
 * PC 风媒体查看器 — spoiler 遮罩 (从 MediaViewer.ets viewerSpoilerOverlay 移出, R64-1c)
 * 来源: MediaViewer.ets L2117-2140 — 单一职责
 * - M7 语义逐字保留: 深色半透明层 + 锁 + 『点击揭示』; 全屏覆盖媒体 (位于舞台之上、
 *   控制条之下 — 控制条保持可达, 播放已由父组件 curSpoilerBlocked 门控);
 *   点击仅揭示不关闭 — 未揭示时单击关闭/缩放手势让位 (本层自带手势拦截)
 * - 根 Column 自带背景 + TapGesture (与源 builder 相同属性链, 无 hitTestBehavior):
 *   全屏命中区盖住下层媒体 — 未揭示时媒体手势不触达 (原语义, 揭示后组件卸载让位)
 * - 纯 props/回调驱动: 是否遮盖由父组件按当前索引判定下行, 揭示逻辑保留在 MediaViewer
 */
@ComponentV2
export struct ViewerSpoilerOverlay {

  /** 当前媒体是否 spoiler 遮盖中 (父组件 curSpoilerBlocked; false = 不渲染本层) */
  @Param blocked: boolean = false;
  /** 揭示回调 (父组件 revealSpoiler: 只揭示不回退, 视频揭示后若 surface 就绪且未开播 → 立即开播) */
  @Param onReveal: () => void = () => {};

  build() {
    if (this.blocked) {
      Column({ space: 10 }) {
        SymbolGlyph(SYM_LOCK)
          .fontSize(44)
          .fontColor([Color.White])
        Text(rs('click_to_reveal', '点击揭示'))
          .fontSize(15)
          .fontColor(Color.White)
      }
      .width('100%')
      .height('100%')
      .justifyContent(FlexAlign.Center)
      .backgroundColor('#66000000')
      .gesture(TapGesture().onAction(() => {
        // 手势消费点击 — 揭示层自带手势拦截, 未揭示时点击仅揭示 (不落入下层媒体手势树)
        this.onReveal();
      }))
      .accessibilityText(rs('click_to_reveal', '点击揭示'))
    }
  }
}

// R64-D1: 自 ui/screens/DialogsScreen.ets 拆出 — sectionHeader(title) @Builder (原 910-919 行区间)
// 纯移动+组件化, 行为零变化: 文案经 @Param title 传入, 样式逐字保留。
import { ThemeMetrics } from '@tgoh/uicomponents';

/** 分区头 (仿 tdesktop『置顶』/『全部会话』: 小号灰字, pc_text_hint);
 * 加 pc_bg 底色 → 头吸顶时行从底下滑过不透过文字。
 *  R64-D1: 原 DialogsScreen.sectionHeader(title) @Builder 组件化 — @Param title 单入参。 */
@ComponentV2
export struct SectionHeader {
  @Param title: string = '';

  build() {
    Text(this.title)
      .fontSize(ThemeMetrics.FONT_12)
      .fontWeight(FontWeight.Medium)
      .fontColor($r('app.color.pc_text_hint'))
      .backgroundColor($r('app.color.pc_bg'))
      .width('100%')
      .padding({ left: ThemeMetrics.SPACE_16, right: ThemeMetrics.SPACE_16, top: 10, bottom: 4 })
  }
}

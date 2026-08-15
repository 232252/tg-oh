// R65-G4: 自 HistoryPanel.ets 拆出 (纯移动; 原注释随迁)
// 职责: 收藏夹内搜索输入条 (子区条下方; TextInput + 搜索按钮; 回车/按钮 → 打开 'savedsearch' 结果浮层)。
import { rs } from '@tgoh/core';

/**
 * 收藏夹内搜索栏 (R65-G4: 自 HistoryPanel.renderMessageStack 拆出, 行为零变化)
 *
 * props: query 为宿主 savedSearchQuery 下行 (输入经 onChange 上抛写回);
 * topOffset 为纵向偏移 (话题条存在时置于其下方 36, 否则 0 — 与 ChatBanners y 累加口径一致)。
 */
@ComponentV2
export struct SavedSearchInputBar {
  /** 24e: 搜索栏输入 (宿主 savedSearchQuery) */
  @Param query: string = '';
  /** 纵向偏移 (vp; 话题条存在时 36, 否则 0) */
  @Param topOffset: number = 0;
  /** 输入变化 → 宿主写回 savedSearchQuery */
  @Param onChange: (v: string) => void = () => {};
  /** 回车/搜索按钮 → 宿主 openSavedSearch (结果浮层 'savedsearch') */
  @Param onSubmit: () => void = () => {};

  build() {
    Row() {
      TextInput({ placeholder: rs('history_saved_search_hint', '搜索已保存的消息…'), text: this.query })
        .height(30)
        .fontSize(14)
        .borderRadius(15)
        .backgroundColor($r('app.color.pc_bg'))
        .layoutWeight(1)
        .onChange((v: string) => { this.onChange(v); })
        .onSubmit(() => { this.onSubmit(); })
        .accessibilityText(rs('history_saved_search_label', '搜索已保存的消息'))
      Text(rs('search_hint', '搜索'))
        .fontSize(13)
        .fontColor(Color.White)
        .height(30)
        .padding({ left: 14, right: 14 })
        .borderRadius(15)
        .backgroundColor($r('app.color.pc_accent'))
        .margin({ left: 8 })
        .onClick(() => { this.onSubmit(); })
        .accessibilityText(rs('search_hint', '搜索'))
    }
    .width('100%')
    .height(36)
    .padding({ left: 10, right: 10 })
    .backgroundColor($r('app.color.pc_header'))
    .border({ width: { bottom: 1 }, color: $r('app.color.pc_divider') })
    .position({ x: 0, y: this.topOffset })
  }
}

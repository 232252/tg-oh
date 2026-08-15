import { formatHistoryDate } from '@tgoh/utils';

/**
 * 日期分隔条 (tdesktop: 消息列表居中圆角灰字胶囊, 相邻消息跨日时插入)。
 * 从 HistoryPanel 抽出, 纯展示。
 * props: date (消息时间戳, 秒; 组件内经 formatHistoryDate 渲染)。
 * 调用方仍包 ListItem; 样式与 HistoryPanel 原实现逐像素一致。
 */
@ComponentV2
export struct TGDateDivider {
  @Param date: number = 0;

  build() {
    Text(formatHistoryDate(this.date))
      .fontSize(12)
      .fontColor($r('app.color.pc_text_hint'))
      .backgroundColor($r('app.color.pc_bg'))
      .borderRadius(8)
      .padding({ left: 10, right: 10, top: 3, bottom: 3 })
      .margin({ top: 8, bottom: 8 })
      .alignSelf(ItemAlign.Center)
  }
}

/**
 * 未读消息分隔线 (tdesktop: 居中灰底白字「未读消息」横条, 未读边界插入)。
 * 从 HistoryPanel 抽出, 纯展示, 文案走 app.string 资源 (双语)。
 * 调用方仍包 ListItem; 样式与 HistoryPanel 原实现逐像素一致 (底色 pc_unread_badge)。
 */
@ComponentV2
export struct TGUnreadDivider {
  build() {
    Column() {
      Text($r('app.string.unread_messages'))
        .fontSize(12)
        .fontColor(Color.White)
        .padding({ left: 10, right: 10, top: 2, bottom: 2 })
        .backgroundColor($r('app.color.pc_unread_badge'))
        .borderRadius(8)
      // 底部 1px 强调边框线 (tdesktop historyUnreadBarBorder 细节: 整宽贴底)
      Divider()
        .color($r('app.color.pc_accent'))
        .width('100%')
    }
    .width('100%')
    .alignItems(HorizontalAlign.Center)
    .padding({ top: 6, bottom: 6 })
  }
}

/**
 * 慢速模式倒计时指示 (倒计时中: 🐢 n s 胶囊; 群开启慢速: 🐢 提示)。
 * 从 Composer build() 抽出,
 * 纯展示: countdown/delay 由调用方传入, 两条件均不满足时渲染空容器 (0 尺寸, 不影响布局)。
 * props: countdown (剩余秒数, >0 显示倒计时) / delay (群慢速延时, >0 显示 🐢)。
 * 样式与 Composer 原实现逐像素一致。
 */
@ComponentV2
export struct TGSlowModeIndicator {
  @Param countdown: number = 0;
  @Param delay: number = 0;

  build() {
    Row() {
      // 慢速模式倒计时指示
      // 图标: 🐢 慢速模式 无 sys.symbol 等价物, 保留 emoji
      if (this.countdown > 0) {
        Text('🐢 ' + this.countdown + 's')
          .fontSize(12)
          .fontColor($r('app.color.pc_text_secondary'))
          .backgroundColor($r('app.color.pc_selected_bg'))
          .borderRadius(12)
          .padding({ left: 8, right: 8, top: 4, bottom: 4 })
          .margin({ left: 4 })
      } else if (this.delay > 0) {
        Text('🐢')
          .fontSize(14)
          .fontColor($r('app.color.pc_text_hint'))
          .margin({ left: 4 })
      }
    }
  }
}

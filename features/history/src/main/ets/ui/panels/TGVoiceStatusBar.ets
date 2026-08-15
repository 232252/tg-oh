import { rs } from '@tgoh/core';
/**
 * 录音态提示浮层 (从 Composer 抽出)
 * 计时 + 上滑锁定/点击发送提示; 纯展示, 录音状态由 Composer 持有。
 *
 * - timeLabel: 已录音时长文本 (如 "0:12")
 * - locked: 是否已上滑锁定 (锁定 → 点击发送, 边框高亮)
 */
@ComponentV2
export struct TGVoiceStatusBar {

  @Param timeLabel: string = '0:00';
  @Param locked: boolean = false;

  build() {
    // 外层 132vp 固定宽槽位居中: position(x:-48) = (132-36)/2, 与 TGRecordButton 内
    // 切换菜单 (140vp@-52)/视频预览 (96vp@-30) 同居中公式 (x = -(w-36)/2), 精确居中于
    // 36vp 录音按钮; 旧实现胶囊宽度随文案/时长自撑, 固定 -48 左缘锚定导致约 10vp 左偏,
    // 且计时增长/文案变化时中心持续偏移
    Row() {
      Row() {
        Text('●')
          .fontSize(10)
          .fontColor($r('app.color.pc_red'))
        Text(this.timeLabel)
          .fontSize(12)
          .fontColor($r('app.color.pc_text'))
          .margin({ left: 4 })
        Text(this.locked ? rs('record_tap_send', '点击发送') : rs('record_lock_hint', '上滑锁定'))
          .fontSize(12)
          .fontColor(this.locked ? $r('app.color.pc_accent') : $r('app.color.pc_text_secondary'))
          .margin({ left: 6 })
      }
      .height(26)
      .padding({ left: 10, right: 10 })
      .backgroundColor($r('app.color.pc_header'))
      .borderRadius(13)
      .border({ width: 1, color: this.locked ? $r('app.color.pc_accent') : $r('app.color.pc_divider') })
      .shadow({ radius: 8, color: $r('app.color.pc_shadow'), offsetY: 2 })
    }
    .width(132)
    .justifyContent(FlexAlign.Center)
    .position({ x: -48, y: -34 })
  }
}

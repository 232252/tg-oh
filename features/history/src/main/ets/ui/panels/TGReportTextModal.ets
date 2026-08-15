import { rs } from '@tgoh/core';
/**
 * 举报补充说明浮层 (从 HistoryPanel 抽出)
 *
 * 职责: 举报消息时的补充说明文本输入模态 (遮罩 + 居中卡片)。
 * 纯展示组件, 无业务状态 —— 文本由父级持有 (text/onChange),
 * 提交/取消由回调上抛, 与 HistoryPanel.submitReportText 解耦。
 *
 * props:
 * - show: 是否显示 (父级条件渲染时传 true 即可)
 * - text: 当前输入文本 (受控)
 * - onChange: 文本变化回调
 * - onSubmit: 提交按钮回调 (父级负责校验/提交)
 * - onCancel: 取消/遮罩点击回调 (父级负责置 false 并清空)
 *
 * 缩放行为: 卡片宽 300vp 固定, 居中于遮罩, 内容区高度自适应。
 * 性能: 无列表/动画, 遮罩点击即关。
 */
@ComponentV2
export struct TGReportTextModal {

  @Param show: boolean = false;
  @Param text: string = '';
  @Param onChange: (v: string) => void = () => {};
  @Param onSubmit: () => void = () => {};
  @Param onCancel: () => void = () => {};

  build() {
    if (this.show) {
      Stack() {
        Column()
          .width('100%')
          .height('100%')
          .backgroundColor($r('app.color.pc_overlay'))
          .onClick(() => { this.onCancel(); })

        Column() {
          Text(rs('report_text_title', '举报补充说明'))
            .fontSize(16)
            .fontWeight(FontWeight.Bold)
            .fontColor($r('app.color.pc_text'))
            .margin({ bottom: 12 })

          TextArea({ text: this.text, placeholder: rs('report_text_hint', '请描述举报原因...') })
            .fontSize(14)
            .width('100%')
            .height(120)
            .borderRadius(8)
            .backgroundColor($r('app.color.pc_bg'))
            .onChange((v: string) => { this.onChange(v); })

          Row({ space: 12 }) {
            Button(rs('cancel', '取消'))
              .fontSize(14)
              .height(36)
              .layoutWeight(1)
              .backgroundColor($r('app.color.pc_divider'))
              .fontColor($r('app.color.pc_text'))
              .onClick(() => { this.onCancel(); })
            Button(rs('report_text_submit', '提交'))
              .fontSize(14)
              .height(36)
              .layoutWeight(1)
              .backgroundColor($r('app.color.pc_accent'))
              .fontColor(Color.White)
              .onClick(() => { this.onSubmit(); })
          }
          .width('100%')
          .margin({ top: 12 })
        }
        .width(300)
        // 分屏/折叠外屏 (<320vp) 兜底不溢出
        .constraintSize({ maxWidth: '90%' })
        .padding(20)
        .borderRadius(12)
        .backgroundColor($r('app.color.pc_bg'))
        .shadow({ radius: 16, color: 0x40000000, offsetX: 0, offsetY: 4 })
        // 卡片区域点击消费掉, 不穿透到遮罩 onClick (防误触关闭; TGStickerSetDetail 同款)
        .onClick(() => {})
      }
      .width('100%')
      .height('100%')
      // 阻止点击穿透到下层, 但保留子节点触摸 (Block 会阻塞子节点 → 遮罩/取消/提交全不可点; TGStickerSetDetail 同款修复)
      .hitTestBehavior(HitTestMode.BLOCK_HIERARCHY)
    }
  }
}

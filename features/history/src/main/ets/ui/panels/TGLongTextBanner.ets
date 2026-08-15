import { rs } from '@tgoh/core';
/**
 * 超长消息提示行 (从 Composer 抽出)
 *
 * 职责: 输入文本超过 4096 字符时显示提示条 (『消息超过 4096 字符，可发送为文件』
 * + 『发送为文件』操作, PC tdesktop 语义)。纯展示组件 —— 显隐由父级持有,
 * 点击『发送为文件』经回调上抛。
 *
 * props:
 * - show: 是否显示 (父级条件渲染传 true)
 * - onSendAsFile: 点击『发送为文件』回调 (父级执行全文写入临时文件并发送)
 *
 * 缩放行为: 全宽单行, 主文案省略号截断; 操作按钮右侧对齐。
 * 性能: 无列表/动画。
 */
@ComponentV2
export struct TGLongTextBanner {

  @Param show: boolean = false;
  @Param onSendAsFile: () => void = () => {};

  build() {
    if (this.show) {
      Row() {
        Text(rs('composer_msg_too_long', '消息超过 4096 字符，可发送为文件'))
          .fontSize(12)
          .fontColor($r('app.color.pc_text_hint'))
          .layoutWeight(1)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        Text(rs('longtext_send_as_file', '发送为文件'))
          .fontSize(12)
          .fontColor($r('app.color.pc_accent'))
          // 扩大点击热区 (此前仅文字本身, 手指易落空)
          .padding({ left: 8, right: 8, top: 4, bottom: 4 })
          .onClick(() => { this.onSendAsFile(); })
      }
      .width('100%')
      .constraintSize({ minHeight: 30 })
      .padding({ left: 12, right: 12 })
      // 背景+底分隔线, 与同组 TGReplyPreviewBar 提示条风格统一
      .backgroundColor($r('app.color.pc_input_bg'))
      .border({ width: { bottom: 1 }, color: $r('app.color.pc_divider') })
    }
  }
}

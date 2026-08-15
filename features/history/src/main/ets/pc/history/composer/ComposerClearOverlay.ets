/**
 * R65-G4: 自 Composer.ets 拆出 (纯移动; 原注释随迁)
 * 职责: ✕ 清空输入按钮覆盖层 (透明覆盖输入行, 右侧占位复刻输入行元素宽度序列)。
 *
 * 来源: Composer.ets 原 build 内联块 (行区间 3702-3762)
 *
 * 说明: TextArea 位于 TGComposePanel 组件内 (禁改), 无法直接挂按钮, 故以透明覆盖层
 * (HitTestMode.Transparent: 自身不拦截触摸, 子组件正常响应) 叠在输入行上; 右侧占位区
 * 与 TGComposePanel 输入行右侧同序同宽 (SendAs 32 / 开关 84|40 / 计数 / 慢速 / 发送 72)。
 * 全部输入行侧状态 (文本长度/窄屏判定/SendAs 存在/频道/慢速/Stack 尺寸) 由宿主 Composer
 * 经 @Param 下行, ✕ 点击经 onClear 上抛 (宿主 clearInput: 清文本 + 收联想面板 + 光标归位 + 草稿作废)。
 */

import { rs } from '@tgoh/core';

@ComponentV2
export struct ComposerClearOverlay {
  /** 输入框文本长度 (宿主 text.length; ✕ 显隐与计数占位) */
  @Param textLength: number = 0;
  /** 输入行窄屏判定 (宿主 inputNarrow: stackW>0 且 <600; 窄屏右侧占位收起) */
  @Param narrow: boolean = false;
  /** 是否存在 SendAs 发送者 (宿主 sendAsSenders.length > 0; 32vp 占位) */
  @Param hasSendAs: boolean = false;
  /** 当前会话是否频道 (宿主 isChannelChat; 开关占位宽 84|40) */
  @Param channel: boolean = false;
  /** 慢速模式倒计时 (秒, 0=可发送; 慢速占位文案显示) */
  @Param slowModeCountdown: number = 0;
  /** 当前群慢速模式延时 (秒; 慢速占位图标显示) */
  @Param slowModeDelay: number = 0;
  /** 慢速等待文案 (宿主 options.slowModeLabel(countdown) 预算, 仅倒计时中消费) */
  @Param slowModeLabel: string = '';
  /** 输入区 Stack 实测高 (vp; 覆盖层 y 锚定 = stackH - inputRowHeight) */
  @Param stackH: number = 0;
  /** 输入行实测高度 (vp; 覆盖层高度与 y 锚定) */
  @Param inputRowHeight: number = 64;
  /** ✕ 点击 → 清空输入 (宿主 clearInput) */
  @Event onClear: () => void = () => {};

  build() {
    // ✕ 清空输入按钮 (PC_23, tdesktop 输入框内部右侧清除按钮; 文本非空时显示, 点击清空并聚焦输入框)。
    // TextArea 位于 TGComposePanel 组件内 (禁改), 无法直接挂按钮, 故以透明覆盖层
    // (HitTestMode.Transparent: 自身不拦截触摸, 子组件正常响应) 叠在输入行上。
    // 定位: 右侧占位区复刻输入行右侧元素宽度序列 (SendAs 32 / 开关 84|40 / 计数 / 慢速 / 发送 72,
    // 计数与慢速用同文本透明渲染保证宽度一致), 使弹性占位右缘精确 = TextArea 右缘,
    // ✕ 右对齐即落在 TextArea 内部右侧 (内缩 8, 处于其 right padding 12 区内)。
    // ⚠️ TGComposePanel 右侧布局变更时需同步本占位区
    Row() {
      Row() {
        if (this.textLength > 0) {
          Text('✕')
            .fontSize(13)
            .fontColor($r('app.color.pc_text_hint'))
            .width(28)
            .height(28)
            .textAlign(TextAlign.Center)
            .margin({ right: 8 })
            // accessibilityText (无障碍): 读屏朗读文本; 图标类无文字控件官方建议必配 (✕ 无可见文字)
            .onClick(() => { this.onClear(); })
            .accessibilityText(rs('composer_clear_input', '清空输入'))
        }
      }
      .layoutWeight(1)
      .justifyContent(FlexAlign.End)
      // ---- 右侧占位 (透明, 仅撑宽度, 与 TGComposePanel 输入行右侧同序同宽) ----
      if (!this.narrow && this.hasSendAs) {
        Row().width(32)
      }
      if (!this.narrow) {
        Row().width(this.channel ? 84 : 40)
      }
      if (!this.narrow && this.textLength > 0) {
        Text(this.textLength + '/4096')
          .fontSize(11)
          .fontColor(Color.Transparent)
          .margin({ left: 4 })
      }
      if (!this.narrow) {
        if (this.slowModeCountdown > 0) {
          Text('🐢 ' + this.slowModeLabel)
            .fontSize(12)
            .fontColor(Color.Transparent)
            .backgroundColor(Color.Transparent)
            .borderRadius(12)
            .padding({ left: 8, right: 8, top: 4, bottom: 4 })
            .margin({ left: 4 })
        } else if (this.slowModeDelay > 0) {
          Text('🐢')
            .fontSize(14)
            .fontColor(Color.Transparent)
            .margin({ left: 4 })
        }
      }
      Row().width(72)
    }
    .width('100%')
    .padding({ right: 12 })
    .height(this.inputRowHeight)
    .position({ x: 0, y: Math.max(0, this.stackH - this.inputRowHeight) })
    .hitTestBehavior(HitTestMode.Transparent)
    .zIndex(5)
  }
}

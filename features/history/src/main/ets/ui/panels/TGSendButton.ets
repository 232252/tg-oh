/**
 * 发送按钮 (发送/保存/慢速倒计时标签, 空文本或倒计时中禁用, 长按定时发送)。
 * 从 Composer build() 抽出,
 * 纯展示: label/isEnabled/canSchedule + 回调; 标签与启用条件计算留在 Composer。
 * props: label (按钮文案) / isEnabled (是否可点) / canSchedule (是否允许长按定时, 编辑态禁止) /
 *        onSend / onSchedule / onLongPressMenu (可选: 窄屏折叠菜单, 传入时长按弹菜单
 *        取代默认的定时发送, 定时发送移入菜单项)。
 * 样式与 Composer 原实现逐像素一致。
 *
 * R23 FIX-02-22 (P3-27): 图标状态机 —— 对齐 tdesktop SendButton 多态图标:
 * 可发送=纸飞机 / 录音=麦克风 / 视频=摄像机 / 编辑=对勾 / 定时=时钟;
 * 慢速倒计时保留文本 'Ns' (数字宽度稳定, 防按钮抖动, 原行为)。
 * icon='auto' (默认) 由现有 props 推导, 现有调用方零改动:
 *   - 倒计时标签 (/^\d+s$/) → 文本态
 *   - 编辑态 (label 与 contact_save 资源同源, 本地化安全) → 对勾
 *   - 其余 (含空文本禁用态) → 纸飞机
 * 显式 'record'/'video'/'schedule'/'text' 供后续调用方 (录音/视频/定时视图) 直接指定。
 */
import { SYM_PAPERPLANE, SYM_MIC, SYM_VIDEO, SYM_CHECKMARK, SYM_CLOCK } from '@tgoh/uicomponents';
import { rs } from '@tgoh/core';

/** 发送按钮图标状态 (02-22/P3-27, 对齐 tdesktop SendButton 多态图标) */
export type TGSendButtonIcon =
  'auto' |     // 自动推导: 倒计时→文本; 保存→对勾; 其余→纸飞机 (默认, 兼容现有调用方)
  'send' |     // 可发送: 纸飞机
  'record' |   // 录音: 麦克风
  'video' |    // 视频: 摄像机
  'edit' |     // 编辑: 对勾
  'schedule' | // 定时: 时钟
  'text';      // 纯文本: 恒显示 label (不使用图标)

@ComponentV2
export struct TGSendButton {
  @Param label: string = '';
  @Param isEnabled: boolean = false;
  @Param canSchedule: boolean = false;
  /** 窄屏折叠菜单回调 (默认 undefined=保持长按定时发送; 传入则长按由父级接管) */
  @Param onLongPressMenu: (() => void) | undefined = undefined;
  @Param onSend: () => void = () => {};
  @Param onSchedule: () => void = () => {};
  /** 图标状态机模式 (02-22: 默认 'auto' 由 label 推导; 显式模式供录音/视频/定时视图指定) */
  @Param icon: TGSendButtonIcon = 'auto';

  /** 慢速倒计时标签形态 ('Ns', 与 ComposerOptions.slowModeLabel 同构; 恒走文本, 图标不覆盖) */
  private static readonly COUNTDOWN_RE: RegExp = /^\d+s$/;

  /** 实际图标状态: 显式模式优先; 'auto' 由 label 推导 (倒计时→文本, 保存→对勾, 其余→纸飞机) */
  private resolveIcon(): TGSendButtonIcon {
    if (this.icon !== 'auto') {
      return this.icon;
    }
    // 慢速倒计时: 保留 'Ns' 文本 (原行为; 数字宽度稳定, 防按钮抖动)
    if (TGSendButton.COUNTDOWN_RE.test(this.label)) {
      return 'text';
    }
    // 编辑态: 与 ComposerOptions.sendButtonLabel 同源 rs key 比对 (不硬编码中文;
    // 空文本禁用态 label 为"发送" → 纸飞机, 不做对勾误判)
    if (this.label === rs('contact_save', '保存')) {
      return 'edit';
    }
    return 'send';
  }

  /** 状态 → 图标资源 (SymbolGlyph; 符号名经 PCSymbols 编译期核验, 无效名会 BUILD FAILED) */
  private iconRes(state: TGSendButtonIcon): Resource {
    switch (state) {
      case 'record':
        return SYM_MIC;
      case 'video':
        return SYM_VIDEO;
      case 'edit':
        return SYM_CHECKMARK;
      case 'schedule':
        return SYM_CLOCK;
      default:
        return SYM_PAPERPLANE;
    }
  }

  build() {
    Button() {
      if (this.resolveIcon() === 'text') {
        Text(this.label)
          .fontSize(14)
          .fontColor(Color.White)
      } else {
        SymbolGlyph(this.iconRes(this.resolveIcon()))
          .fontSize(18)
          .fontColor([Color.White])
      }
    }
    .height(44)
    .margin({ left: 8 })
    // 最小宽度: 文本态"发送/保存"与倒计时"Ns"切换时按钮宽度稳定, 不抖动
    .constraintSize({ minWidth: 64 })
    .backgroundColor($r('app.color.pc_accent'))
    .enabled(this.isEnabled)
    .onClick(() => {
      this.onSend();
    })
    // 长按发送按钮 → 定时发送 (tdesktop 行为); 窄屏折叠菜单接管时改弹父级菜单
    .gesture(
      LongPressGesture({ repeat: false, duration: 400 })
        .onAction(() => {
          if (this.onLongPressMenu !== undefined) {
            this.onLongPressMenu();
          } else if (this.canSchedule) {
            this.onSchedule();
          }
        })
    )
    .accessibilityText(this.label)
  }
}

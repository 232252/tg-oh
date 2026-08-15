// R65-G4: 自 HistoryPanel.ets 拆出 (纯移动; 原注释随迁)
// 职责: 输入区 — Composer 接线 + 投票创建面板/位置发送面板条件挂载。
import { Composer } from './Composer';
import { TGPollComposer } from '../../ui/panels/TGPollComposer';
import { SendLocationPanel } from '../../ui/panels/SendLocationPanel';

/**
 * 输入区 (R65-G4: 自 HistoryPanel.renderInputArea 拆出, 行为零变化)
 *
 * props: bottomInset/showPollPanel/showLocationPanel/writeRestricted 为宿主状态下行;
 * 全部交互经回调上抛宿主 (显隐开关写回 + sendText 发送链路)。
 */
@ComponentV2
export struct ComposerArea {
  /** Y21: 键盘避让垫高 (宿主 keyboardInset; 0=键盘收起 → 输入区贴底) */
  @Param bottomInset: number = 0;
  /** 投票创建面板显隐 (宿主 showPollPanel) */
  @Param showPollPanel: boolean = false;
  /** 位置发送面板显隐 (宿主 showLocationPanel) */
  @Param showLocationPanel: boolean = false;
  /** 当前会话写权限受限 (宿主 locationWriteRestricted; 面板内发送守卫数据源) */
  @Param writeRestricted: boolean = false;
  /** 投票面板打开 (宿主 showPollPanel=true) */
  @Param onPollOpen: () => void = () => {};
  /** 投票面板关闭 (宿主 showPollPanel=false) */
  @Param onPollClose: () => void = () => {};
  /** 位置面板打开 (宿主写权限守卫 + showLocationPanel=true) */
  @Param onLocationPanelOpen: () => void = () => {};
  /** 位置面板关闭 (宿主 showLocationPanel=false) */
  @Param onLocationPanelClose: () => void = () => {};
  /** 发送文本 (宿主 sendTextEx 链路 + 12-3 选区清理) */
  @Param sendText: (t: string, silent: boolean, disableLinkPreview: boolean, linkPreviewUrl: string, remindAt: number) => void = () => {};

  build() {
    Column() {
      Composer({
        // R57: 投票面板显隐回调 (面板内部 bindSheet 窗口级 Sheet, 本处仅条件挂载/卸载)
        onPollOpen: () => { this.onPollOpen(); },
        onPollClose: () => { this.onPollClose(); },
        onLocationPanelOpen: () => {
          this.onLocationPanelOpen();
        },
        onLocationPanelClose: () => { this.onLocationPanelClose(); },
        // Y21: 键盘避让垫高下传 (父级订阅 keyboardHeightChange 计算; 0=键盘收起 → 输入区贴底)
        bottomInset: this.bottomInset,
        sendText: (t: string, silent: boolean, disableLinkPreview: boolean, linkPreviewUrl: string, remindAt: number) => {
          this.sendText(t, silent, disableLinkPreview, linkPreviewUrl, remindAt);
        }
      })

      // 投票创建面板 — TGPollComposer 内部 bindSheet 窗口级 Sheet (0 高透明锚, 契约 §2.1.A,
      // 全屏窗口实测可用; 原 R57 自绘遮罩/卡片与挂本树 bindContentCover 均不可见而弃用),
      // 本处仅条件挂载, onClose → showPollPanel=false 卸载
      if (this.showPollPanel) {
        TGPollComposer({
          onClose: () => { this.onPollClose(); }
        })
      }

      // 位置发送面板 — SendLocationPanel 内部 bindSheet 窗口级 Sheet (同投票面板, 0 高透明锚,
      // 契约 §2.1.A), 本处仅条件挂载;
      // R57 TODO 回填: 写权限守卫注入面板 @Param (防被禁言用户在面板内绕过发送;
      // 与入口回调同判据 locationWriteRestricted; slowModeBlocked 依赖 Composer 私有
      // 倒计时, 宿主不可精确注入 — 见报告依赖缺口))
      if (this.showLocationPanel) {
        SendLocationPanel({
          onClose: () => { this.onLocationPanelClose(); },
          writeRestricted: this.writeRestricted
        })
      }
    }
    .width('100%')
  }
}

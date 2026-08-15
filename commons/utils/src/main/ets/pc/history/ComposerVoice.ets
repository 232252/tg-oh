/**
 * Composer 输入栏语音录制纯逻辑 (从 Composer.ets 抽出)
 *
 * 职责: 无状态纯函数/小工具类 —— 录音最短时长阈值与结束动作决策、上滑锁定判定、
 * 计时器骨架 (VoiceTimer)。无 UI 无状态, 供 Composer 调用。
 * 原实现逐字迁移 (仅把 this.* 接收者改为参数/模块函数), 行为零变化。
 * 时长格式化见 ComposerUtils.voiceTimeLabel; VoiceRecorder 调用与 @State 读写仍留在 Composer。
 */

/** 录音最短有效时长 (ms, 不足视为太短) */
export const VOICE_MIN_MS: number = 1000;
/** 上滑锁定位移阈值 (vp, 位移小于该值视为锁定) */
export const VOICE_LOCK_OFFSET: number = -60;

/** 录制类型 (语音消息/视频消息; 与 Composer 录音互斥状态机联动 — 同刻仅一种录制,
 *  mode 决定录音/发送分支与按钮图标; 类型由父级持久化, 切会话保留) */
export type TGRecordMode = 'voice' | 'video';

/** 按住录制按钮弹出"语音/视频切换菜单"的长按阈值 (ms)。
 *  PC 交互对齐 (survey 09-9: tdesktop 按住语音按钮切换视频消息):
 *  短按 = 开始录音 (onToggle), 按住 ≥ 该阈值 = 弹切换菜单 (空闲态);
 *  与 TGRecordButton 手势并行组共用。 */
export const RECORD_MODE_HOLD_MS: number = 500;

/** 录音太短判定 (未锁定松手且时长不足 → 取消并提示) */
export function isVoiceTooShort(durationMs: number): boolean {
  return durationMs < VOICE_MIN_MS;
}

/** 上滑位移 → 滑动锁定判定 (位移超过阈值 → 锁定, 松开不结束) */
export function isVoiceLockPan(offsetY: number): boolean {
  return offsetY < VOICE_LOCK_OFFSET;
}

/** 录音结束动作决策: 输入 (是否发送 + 录音文件是否有效) → 动作
 *  'send'=发送并清理 / 'short'=提示太短 / 'discard'=丢弃清理 / 'none'=无动作;
 *  返回字面量联合 (同 TGRecordMode 范式), 编译期防 Composer 分支拼写漂移 */
export function voiceFinishAction(send: boolean, hasPath: boolean): 'send' | 'short' | 'discard' | 'none' {
  if (send && hasPath) return 'send';
  if (send) return 'short';
  if (hasPath) return 'discard';
  return 'none';
}

/** 录音计时器骨架 (setInterval/clearInterval 封装; 回调由 Composer 传入, 不持有组件状态) */
export class VoiceTimer {
  private timer: number = -1;

  /** 启动计时 (先停旧计时器; 幂等) */
  start(intervalMs: number, cb: () => void): void {
    this.stop();
    this.timer = setInterval(cb, intervalMs) as number;
  }

  /** 停止计时 (未启动时无操作) */
  stop(): void {
    if (this.timer >= 0) {
      clearInterval(this.timer);
      this.timer = -1;
    }
  }
}

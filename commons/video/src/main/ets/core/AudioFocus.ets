/**
 * AudioFocus — 音频焦点事件处理 (R64 自 core/data/MediaPlayer.ets 重建)
 *
 * 迁移来源: commons/core/src/main/ets/data/MediaPlayer.ets handleAudioInterrupt
 * (原 L1755-1804), FIX-36-4 (对齐 PC pauseOnCall)。
 *
 * 语义 (红线 8 保留): 来电铃声/VoIP 通话/导航等其他应用申请焦点时, 系统按焦点策略
 * 暂停/降音本流并派发 InterruptEvent — 本流默认 SHARE_MODE 焦点模型
 * (av 属性 audioInterruptMode 默认值, 跨应用并发即触发, 无需显式设置)。
 * 处理依据 (harmonyos-docs/zh-cn/application-dev/media/audio/audio-playback-concurrency.md
 * "处理音频焦点变化"): FORCE 类型系统已强制执行 (暂停/降音), 应用只需同步自身状态,
 * **不得再调用 player.pause()** (官方 pause 仅 playing 态可调, 系统已暂停后调用报
 * 5400102 Operation not allowed); RESUME 无法由系统强制 (必为 SHARE 类型), 需应用
 * 主动 play。因此仅按 hintType 分支, 对 PAUSE/RESUME 双事件与 stateChange 'paused'
 * 的先后不做假设 (双 emit 幂等)。
 *
 * 与门面的状态隔离: 焦点状态 (focusLost/pendingPause/state) 与动作 (stop/resume/emitState)
 * 经 AudioFocusHost 回调注入 (门面以闭包捕获私有字段实现), 判定式与旧内联逐条一致;
 * 事件绑定仍在门面 bindEvents (av.on('audioInterrupt'), 代数守卫 this.player !== av)。
 */
import { audio } from '@kit.AudioKit';
import { PlayerState } from './PlayerEvents';

/**
 * 焦点处理访问门面的回调面:
 * - hasPlayer(): 本链 AVPlayer 是否仍为当前共享引用 (对应旧 `if (!this.player) return`);
 * - getState/setFocusLost/setPendingPause: 播放状态与焦点标记;
 * - emitState: 状态广播 (Paused 'audio-interrupt' 等);
 * - stop/resume: 门面公开方法 (stop 返回 Promise, 调用侧 .catch 兜底)。
 * 注: 成员用函数类型属性声明 (arkts-no-untyped-obj-literals, 见 StreamSource.DataSrcContext 注释)。
 */
export interface AudioFocusHost {
  hasPlayer: () => boolean;
  getState: () => PlayerState;
  getFocusLost: () => boolean;
  setFocusLost: (v: boolean) => void;
  setPendingPause: (v: boolean) => void;
  emitState: (s: PlayerState, detail: string) => void;
  stop: () => Promise<void>;
  resume: () => void;
}

export class AudioFocus {
  private constructor() {}   // 纯静态处理器, 禁止实例化

  /**
   * 音频焦点事件处理 (FIX-36-4, 对齐 PC pauseOnCall): 语义逐条同旧
   * MediaPlayer.handleAudioInterrupt (原 L1767-1804)。
   * 调用方 (门面 bindEvents audioInterrupt 回调) 已做代数守卫 (this.player === av)。
   */
  static handle(ev: audio.InterruptEvent, host: AudioFocusHost): void {
    // 本事件绑定在链内 AVPlayer 上 (bindEvents), 链已释放则忽略
    if (!host.hasPlayer()) {
      return;
    }
    if (ev.forceType === audio.InterruptForceType.INTERRUPT_FORCE) {
      switch (ev.hintType) {
        case audio.InterruptHint.INTERRUPT_HINT_PAUSE:
          // 临时失焦 (来电铃声/VoIP/闹钟): 收到本事件即说明本流在播且已被系统暂停
          // (未播放/不占焦点的流不会再收到 PAUSE), 无条件置自动续播标记 — 与
          // stateChange 'paused' 的先后不定, 不能依赖内部状态判定
          host.setFocusLost(true);
          const st: PlayerState = host.getState();
          if (st === PlayerState.Playing || st === PlayerState.Loading) {
            // Loading 期未进入 playing 无法直接暂停: 记待执行暂停, playing 事件时立即停
            host.setPendingPause(st === PlayerState.Loading);
            host.emitState(PlayerState.Paused, 'audio-interrupt');
          }
          break;
        case audio.InterruptHint.INTERRUPT_HINT_STOP:
          // 永久失焦 (另一应用独占焦点): 系统已停止本流且不再派发 RESUME —
          // 完整停止释放播放器 (stop 对已停止 AVPlayer 的 stop 调用异常已捕获), 恢复需
          // 用户主动点击播放; 位置记忆 (voicePos/videoPos) 随 timeUpdate 落盘, 重播自动续位
          host.setFocusLost(false);
          host.stop().catch(() => {});
          break;
        case audio.InterruptHint.INTERRUPT_HINT_DUCK:
        case audio.InterruptHint.INTERRUPT_HINT_UNDUCK:
          // 降/恢复音量已由系统执行 (导航场景), 无需应用侧动作
          break;
        default:
          break;
      }
    } else if (ev.forceType === audio.InterruptForceType.INTERRUPT_SHARE) {
      if (ev.hintType === audio.InterruptHint.INTERRUPT_HINT_RESUME && host.getFocusLost()) {
        // 焦点回归 (通话挂断/闹铃结束): 恢复播放; 用户手动暂停与 STOP 失焦不在此列
        host.setFocusLost(false);
        host.resume();
      }
    }
  }
}

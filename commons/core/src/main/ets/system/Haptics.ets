import { vibrator } from '@kit.SensorServiceKit';
import { Logger } from './Logger';
import { AppConfig } from '../service/AppConfig';

const L: Logger = Logger.module('Haptics');

/**
 * 触觉反馈适配层 (system/ 职责: 鸿蒙 API 只允许出现在本层)
 * 在关键交互节点提供振动反馈, 提升"类原生"质感。
 *
 * 触发点 (由调用方决定):
 * - light(): 发送消息成功 / 切换会话 / 点赞 reaction
 * - medium(): 收到新消息 / 长按弹出菜单
 * - heavy(): 录音开始 / 删除消息确认
 * - startCallVibration()/stopCallVibration(): 来电持续振动 (前台响铃期, tdesktop 语义)
 *
 * 全部受 AppConfig.vibrateEnabled 总开关控制; 振动失败静默降级 (老设备无该 effectId)。
 */
export class Haptics {
  private static instance: Haptics;
  /** 来电持续振动定时器句柄 (-1=未启动) */
  private callVibTimer: number = -1;
  /** 来电振动节拍: 每 1.5s 振 400ms (tdesktop 来电持续振动语义; 单次 startVibration
   *  count=1 不循环, 用定时器模拟持续振动直至 stopCallVibration) */
  private static readonly CALL_VIB_INTERVAL_MS: number = 1500;
  private static readonly CALL_VIB_DURATION_MS: number = 400;

  static getInstance(): Haptics {
    if (!Haptics.instance) {
      Haptics.instance = new Haptics();
    }
    return Haptics.instance;
  }

  /** 来电持续振动启动 (前台来电响铃期; 幂等 — 已启动不重复; 受 vibrateEnabled 总开关控制) */
  startCallVibration(): void {
    if (this.callVibTimer >= 0) return;
    if (!AppConfig.getInstance().vibrateEnabled) return;
    this.callVibTimer = setInterval(() => {
      // 振动中开关被关闭 → 跳过本拍 (定时器保留, 重新开启后自动恢复振动)
      if (!AppConfig.getInstance().vibrateEnabled) return;
      try {
        vibrator.startVibration({
          type: 'time',
          duration: Haptics.CALL_VIB_DURATION_MS,
        }, {
          id: 0,
          usage: 'notification',
        }).catch(() => {});
      } catch (e) {
        // 同步异常 (API 不存在) → 静默
      }
    }, Haptics.CALL_VIB_INTERVAL_MS) as number;
  }

  /** 停止来电持续振动 (接听/挂断/通话结束; 幂等) */
  stopCallVibration(): void {
    if (this.callVibTimer >= 0) {
      clearInterval(this.callVibTimer);
      this.callVibTimer = -1;
    }
    try {
      // 官方语义: vibrator.stopVibration(VibratorStopMode.VIBRATOR_STOP_MODE_TIME) 停止
      // 时长振动 — 防上一拍未振完与下一拍叠加/残留; ArkTS 禁字符串字面量直传枚举,
      // 必须经 VibratorStopMode 枚举成员 (与 startVibration type:'time' 对称);
      // 无振动时停止亦正常返回, 静默即可
      vibrator.stopVibration(vibrator.VibratorStopMode.VIBRATOR_STOP_MODE_TIME).catch(() => {});
    } catch (e) {
      // 同步异常 → 静默
    }
  }

  /** 轻微反馈 (发送成功/切换/点赞)。标准预置: haptic.effect.soft (5.0.3 文档) */
  light(): void {
    this.trigger('haptic.effect.soft', 20);
  }

  /** 中等反馈 (收到消息/长按菜单)。标准预置: haptic.effect.hard */
  medium(): void {
    this.trigger('haptic.effect.hard', 35);
  }

  /** 强烈反馈 (录音开始/删除确认)。标准预置: haptic.notice.warning */
  heavy(): void {
    this.trigger('haptic.notice.warning', 60);
  }

  /**
   * 通用触发: 受总开关控制。原 haptic.light/medium/heavy 在 5.0.3 文档中不存在,
   * 靠 catch 静默降级导致从未振动; 现先 isSupportEffectSync 探测标准预置,
   * 不支持时降级为时长振动 (type:'time')。
   */
  private trigger(effectId: string, durationMs: number): void {
    if (!AppConfig.getInstance().vibrateEnabled) return;
    try {
      let supported = false;
      try {
        supported = vibrator.isSupportEffectSync(effectId);
      } catch (e) {
        supported = false;
      }
      if (supported) {
        vibrator.startVibration({
          type: 'preset',
          count: 1,
          effectId: effectId,
        }, {
          id: 0,
          usage: 'notification',   // vibrator.Usage 为字符串联合类型 (无枚举对象)
        }).catch((e: Object) => {
          L.debug('haptics 降级: %{public}s', JSON.stringify(e));
        });
      } else {
        // 预置不支持 → 时长振动兜底
        vibrator.startVibration({
          type: 'time',
          duration: durationMs,
        }, {
          id: 0,
          usage: 'notification',
        }).catch(() => {});
      }
    } catch (e) {
      // 同步异常 (如 API 不存在) → 静默
    }
  }
}

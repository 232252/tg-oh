/**
 * SizeTracker — prepared 后视频宽高快照 (R64 自 core/data/MediaPlayer.ets 重建)
 *
 * 迁移来源: commons/core/src/main/ets/data/MediaPlayer.ets play() 内 R6-7 宽高快照段
 * (原 L1208-1220) 与 getVideoSize (原 L1987-1990)。
 *
 * 红线 5 (R63-B2 修复): 宽高快照必须在 prepare 成功后 (prepared 态) — av.width/height
 * 仅 prepared 态有效, 原实现起播前 (initialized) 读恒 0 → getVideoSize 死代码
 * (aspectOverride 永不生效)。正确示范见 StoryPlayerSink stateChange 'prepared' 分支。
 * 门面在 prepareWithWatchdog 成功且代数校验通过后调用 snapshotFrom(av)。
 */
import { media } from '@kit.MediaKit';

export class SizeTracker {
  /** R6-7: 最近一次 prepared 的视频真实宽高 (0=未知; 气泡 aspect 修正用) */
  private videoW: number = 0;
  private videoH: number = 0;

  /**
   * prepared 后宽高快照 (调用时机: prepare 成功, 代数校验通过, av 引用可达且属本代链)。
   * 读取出错 (竞态/实例失效) 置 0 — 与旧 try/catch 兜底一致。
   */
  snapshotFrom(av: media.AVPlayer): void {
    try {
      this.videoW = av.width > 0 ? av.width : 0;
      this.videoH = av.height > 0 ? av.height : 0;
    } catch (e) {
      this.videoW = 0;
      this.videoH = 0;
    }
  }

  /** R6-7: 最近一次 prepared 读到的视频真实宽高 (0=未知; UI 用以修正气泡 aspect 塌陷) */
  get(): number[] {
    return [this.videoW, this.videoH];
  }
}

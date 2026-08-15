/**
 * WatermarkPolicy — 流式起播水位策略 (R64 自 core/data/MediaPlayer.ets 重建)
 *
 * 迁移来源: commons/core/src/main/ets/data/MediaPlayer.ets playStreaming (L694-774) 的
 * 水位决策侧, 以及 core/data/MediaStore.ets awaitStreamPrefix (L1064-) 的档位语义
 * (R63-B2: 视频档 12%/3MB/64MB/30s; 音频/通用档 5%/256KB/1MB/12s)。
 *
 * 红线 3 (R63-B2): 视频起播水位 = 文件大小 12%, 字节下限 3MB 上限 64MB, 超时 30s;
 * 音频链保持旧 5%/256KB/1MB/12s 档完全不变 — 实际阈值/超时计算权威在
 * core MediaStore.awaitStreamPrefix (core 不改), 本类负责:
 *  - 档位常量与本模块侧镜像计算 (computeVideoThreshold/computeAudioThreshold,
 *    与 core 公式逐条一致, 供本模块内部参考/测试);
 *  - awaitStreamPrefix 薄封装: 与旧调用完全同参 (fileId, minBytes, isVideo,
 *    timeoutMs 省略=0 → MediaStore 按档位默认 30s/12s), 行为零偏差。
 *
 * 注: R64 红线文档称音频档上限 2MB, 而 core 实际常量 STREAM_PREFIX_MAX=1MB
 * (R6-9: 2MB→1MB, 对齐 DATASRC_HEAD_CHUNK); 本类镜像以 core 实际值 1MB 为准,
 * 与运行行为保持一致 (偏差见 R64 报告)。
 */
import { MediaStore, StreamPrefix } from '@tgoh/core';

export class WatermarkPolicy {
  private constructor() {}   // 纯静态策略类, 禁止实例化

  // ===== 视频档 (R63-B2, 与 core MediaStore.VIDEO_PREFIX_* 一致) =====
  /** 视频流式起播阈值比例 (size 的 12%) */
  static readonly VIDEO_PREFIX_RATIO: number = 0.12;
  /** 视频档阈值下限 (3MB; 慢网 250KB/s 下约需 12s) */
  static readonly VIDEO_PREFIX_MIN: number = 3 * 1024 * 1024;
  /** 视频档阈值上限 (64MB; 超大视频不用等 12% 起播) */
  static readonly VIDEO_PREFIX_MAX: number = 64 * 1024 * 1024;
  /** 视频档等待超时 (30s; 3MB 下限慢网余量) */
  static readonly VIDEO_PREFIX_TIMEOUT_MS: number = 30000;

  // ===== 音频/通用档 (旧档完全不变, 与 core MediaStore.STREAM_PREFIX_* 一致) =====
  /** 音频档阈值: size 的 5% (size/20) */
  static readonly AUDIO_PREFIX_DIVISOR: number = 20;
  /** 音频档阈值下限 (256KB, 契约"前缀 256KB 即播") */
  static readonly AUDIO_PREFIX_MIN: number = 256 * 1024;
  /** 音频档阈值上限 (1MB — core STREAM_PREFIX_MAX 实际值, R6-9 由 2MB 下调) */
  static readonly AUDIO_PREFIX_MAX: number = 1024 * 1024;
  /** 音频档等待超时 (12s, core STREAM_PREFIX_TIMEOUT_MS) */
  static readonly AUDIO_PREFIX_TIMEOUT_MS: number = 12000;

  /** 视频档起播阈值 (镜像 core computeVideoStreamThreshold; size<=0 用下限) */
  static computeVideoThreshold(size: number): number {
    if (size <= 0) {
      return WatermarkPolicy.VIDEO_PREFIX_MIN;
    }
    const pct: number = Math.floor(size * WatermarkPolicy.VIDEO_PREFIX_RATIO);
    return Math.max(WatermarkPolicy.VIDEO_PREFIX_MIN,
      Math.min(WatermarkPolicy.VIDEO_PREFIX_MAX, pct));
  }

  /** 音频/通用档起播阈值 (镜像 core computeStreamThreshold; size<=0 用下限) */
  static computeAudioThreshold(size: number): number {
    if (size <= 0) {
      return WatermarkPolicy.AUDIO_PREFIX_MIN;
    }
    const pct: number = Math.floor(size / WatermarkPolicy.AUDIO_PREFIX_DIVISOR);
    return Math.max(WatermarkPolicy.AUDIO_PREFIX_MIN,
      Math.min(WatermarkPolicy.AUDIO_PREFIX_MAX, pct));
  }

  /**
   * 等待流式前缀就绪 (与旧 MediaPlayer.playStreaming 同参同行为):
   * @param fileId   TDLib 文件 id (需已关联可下载文件)
   * @param minBytes 前缀阈值覆盖 (0=按档位计算: 音频/通用 size×5% 封顶 1MB; 视频见 isVideo)
   * @param isVideo  视频流式档 (R63-B2): 阈值 size×12% 下限 3MB 上限 64MB, 默认超时 30s
   * @returns StreamPrefix (path 可空 = TDLib 未暴露局部路径, 调用方 readFilePart 落盘)
   * @throws 超时/无效 (DownloadError) — 调用方降级现有"等全量"语义
   */
  static awaitStreamPrefix(fileId: number, minBytes: number, isVideo: boolean): Promise<StreamPrefix> {
    // timeoutMs 省略 (0) → core MediaStore 按档位默认 (视频 30s / 其他 12s), 与旧调用一致
    return MediaStore.getInstance().awaitStreamPrefix(fileId, minBytes, isVideo);
  }
}

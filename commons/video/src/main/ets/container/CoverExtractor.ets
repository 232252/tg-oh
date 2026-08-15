/**
 * CoverExtractor — 视频封面帧提取 (R64 自 core/platform/CoverExtractor.ets 重建)
 * 文档 §7.8, §15.1, §16。
 *
 * 迁移来源: commons/core/src/main/ets/platform/CoverExtractor.ets (全文件逐字迁移,
 * 仅 Logger import 改为 '@tgoh/core')。
 *
 * 职责: 用 AVImageGenerator 从视频文件提取封面帧 PixelMap (独立 fd, 不与播放器共享句柄)。
 *
 * 文档 §7.8: 「封面提取用另一个 AVImageGenerator + 另一个 fd」; 封面选取顺序:
 *   1. minithumbnail  2. thumbnail  3. 独立 fd + AVImageGenerator  4. 纯色 + 时长
 * 本工具对应第 3 档 (前两档失败/无缩略图时由调用方降级进入)。
 *
 * 与 ImageUtil 互补: 本工具专做视频封面抽帧 (media.AVImageGenerator),
 * 不缓存, 调用方负责 release 返回的 PixelMap。
 *
 * 文档 §15.1/§16: ets/ui 不引用 media; 封面抽帧经本平台层抽象 (TGVideoBubble/MediaViewer)。
 * 数据源 fdSrc 与 MediaPlayer 同款 (fs.openSync READ_ONLY → fdSrc 移交生成器);
 * 官方注: fd 移交 AVImageGenerator 后不得并发转交其他实例 — 每次调用独立 open/close,
 * 无共享句柄, 不存在竞争。
 *
 * 线程: fetchFrameByTime 异步, 不阻塞主线程同步段。
 */
import { image } from '@kit.ImageKit';
import { media } from '@kit.MediaKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { Logger } from '@tgoh/core';

const L: Logger = Logger.module('CoverExtractor');

/** 封面帧目标宽度 (px; 缩略图/预览不追求逐帧精确, 320px 限解码内存) */
const COVER_TARGET_W: number = 320;

/**
 * 视频封面帧提取器。单例。不缓存, 调用方负责 release 返回的 PixelMap。
 */
export class CoverExtractor {
  private static inst: CoverExtractor | null = null;

  private constructor() {}

  static get(): CoverExtractor {
    if (CoverExtractor.inst === null) {
      CoverExtractor.inst = new CoverExtractor();
    }
    return CoverExtractor.inst;
  }

  /**
   * 从视频文件提取封面帧 (AVImageGenerator, 独立 fd)。
   *
   * @param path  视频文件本地路径 (必须 isDownloadingCompleted)
   * @param atMs  提取时间点 (毫秒), 默认 0
   * @returns PixelMap (调用方负责 release) 或 undefined (提取失败)
   */
  async extractCover(path: string, atMs: number = 0): Promise<image.PixelMap | undefined> {
    let gen: media.AVImageGenerator | undefined = undefined;
    let fd: number = -1;
    try {
      gen = await media.createAVImageGenerator();
      fd = fs.openSync(path, fs.OpenMode.READ_ONLY).fd;
      gen.fdSrc = { fd: fd, offset: 0, length: -1 };
      // AV_IMAGE_QUERY_CLOSEST_SYNC: 取指定时间处或之前的最近关键帧 (缩略图/预览不追求逐帧精确)
      const pm: image.PixelMap = await gen.fetchFrameByTime(atMs * 1000,
        media.AVImageQueryOptions.AV_IMAGE_QUERY_CLOSEST_SYNC, { width: COVER_TARGET_W });
      L.info('extractCover path=%{public}s at=%{public}d', path, atMs);
      return pm;
    } catch (e) {
      L.warn('extractCover failed path=%{public}s: %{public}s', path, String(e));
      return undefined;
    } finally {
      // 释放顺序: 先 release 生成器再关 fd (解码句柄释放后 fd 才可安全关闭)
      if (gen !== undefined) {
        try {
          await gen.release();
        } catch (e) {
          // AVImageGenerator release 失败忽略
        }
      }
      if (fd >= 0) {
        try {
          fs.closeSync(fd);
        } catch (e) {
          // fd close 失败忽略 (fd 泄漏由系统回收)
        }
      }
    }
  }
}

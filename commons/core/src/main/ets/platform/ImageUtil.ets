/**
 * ImageUtil — 非展示用途的图片操作工具 (文档 §3.18, §15.1, §16)
 *
 * 职责: 承载 UI 层非展示场景的 ImageSource/PixelMap 直接调用 (剪贴板复制、尺寸检测、
 * 图片编辑解码入口、RGBA buffer → PixelMap), 使 ets/ui 不再为这些场景直接解码。
 * 与展示解码 (MediaStore.ImageDecodeCache) 互补: 本工具不缓存, 用完即 release,
 * 返回的 PixelMap/ImageSource 由调用方负责释放。
 *
 * 文档 §3.18: 展示解码唯一真源 = MediaStore.ImageDecodeCache; 非展示场景 (复制/编辑/尺寸)
 * 走本工具 — 复制需全尺寸原图, 编辑需直接 ImageSource, 尺寸检测只需 getImageInfo
 * 不上 PixelMap, 均与展示解码语义不同。
 *
 * 文档 §15.1/§16: ets/ui 不引用 ImageSource/media/Want; 编辑场景需直接 ImageSource
 * (旋转/裁剪/滤镜), 故 createImageSourceForEdit 暴露 ImageSource
 * 给编辑器 (PhotoEditor/EditProfilePanel) 由其自管生命周期 (多次重解码 + aboutToDisappear release)。
 *
 * 鸿蒙 PixelMap/ImageSource 不走 ArkTS GC, 必须显式 release (文档 §3.18):
 * - createPixelMapForCopy / getImageSize: ImageSource 内部创建并 release, 调用方只拿 PixelMap/尺寸。
 * - createImageSourceForEdit: 返回 ImageSource, 调用方负责 release (编辑器多次重解码复用同一 source)。
 * - createPixelMapFromBuffer: 返回 PixelMap, 调用方负责 release (贴纸帧移交剪贴板时不释放)。
 *
 * 线程: createPixelMap 本身异步, 不阻塞主线程同步段; createPixelMapSync 同步 (贴纸帧小, 可接受)。
 */
import { image } from '@kit.ImageKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { Logger } from '../system/Logger';

const L: Logger = Logger.module('ImageUtil');

/** 图片尺寸 (ArkTS 禁止对象字面量类型, 显式声明) */
export interface ImageSize {
  width: number;
  height: number;
}

/**
 * 非展示用途图片操作工具。单例。不缓存, 用完即 release。
 */
export class ImageUtil {
  private static inst: ImageUtil | null = null;

  private constructor() {}

  static get(): ImageUtil {
    if (ImageUtil.inst === null) {
      ImageUtil.inst = new ImageUtil();
    }
    return ImageUtil.inst;
  }

  /**
   * RGBA_8888 像素格式常量。
   * 供 UI 层构造 InitializationOptions 时引用, 避免直接 import @kit.ImageKit
   * (文档 §15.1/§16: ets/ui 不引用 ImageKit 解码 API)。
   */
  static readonly FORMAT_RGBA_8888: image.PixelMapFormat = image.PixelMapFormat.RGBA_8888;

  /**
   * 从文件路径创建 PixelMap (剪贴板复制用; 不缓存, 调用方负责 release)。
   * 全尺寸解码 (剪贴板需要原图); ImageSource 内部创建并 release, 调用方只拿 PixelMap。
   * 失败返回 undefined。
   */
  async createPixelMapForCopy(path: string): Promise<image.PixelMap | undefined> {
    let src: image.ImageSource | undefined = undefined;
    try {
      src = image.createImageSource(path);
      const pm: image.PixelMap = await src.createPixelMap();
      L.info('createPixelMapForCopy path=%{public}s', path);
      return pm;
    } catch (e) {
      L.warn('createPixelMapForCopy failed path=%{public}s: %{public}s', path, String(e));
      return undefined;
    } finally {
      if (src !== undefined) {
        try {
          await src.release();
        } catch (e) {
          // ImageSource release 失败忽略
        }
      }
    }
  }

  /**
   * 获取图片尺寸 (不上 PixelMap, 轻量)。失败返回 undefined。
   * ImageSource 内部创建并 release。
   */
  async getImageSize(path: string): Promise<ImageSize | undefined> {
    let src: image.ImageSource | undefined = undefined;
    try {
      src = image.createImageSource(path);
      const info: image.ImageInfo = await src.getImageInfo();
      const size: ImageSize = { width: info.size.width, height: info.size.height };
      return size;
    } catch (e) {
      L.warn('getImageSize failed path=%{public}s: %{public}s', path, String(e));
      return undefined;
    } finally {
      if (src !== undefined) {
        try {
          await src.release();
        } catch (e) {
          // ImageSource release 失败忽略
        }
      }
    }
  }

  /**
   * 从文件创建 ImageSource 用于编辑 (PhotoEditor/EditProfilePanel 用; 调用方负责 release)。
   * 文档允许: 编辑场景需直接 ImageSource (旋转/裁剪/滤镜)。
   * 返回 undefined 表示创建失败 (调用方按解码失败处理)。
   */
  createImageSourceForEdit(path: string): image.ImageSource | undefined {
    try {
      return image.createImageSource(path);
    } catch (e) {
      L.warn('createImageSourceForEdit failed path=%{public}s: %{public}s', path, String(e));
      return undefined;
    }
  }

  /**
   * 从 RGBA buffer 同步创建 PixelMap (贴纸动画帧用; 调用方负责 release)。
   * opts 由调用方提供 (size + pixelFormat); 贴纸帧用 ImageUtil.FORMAT_RGBA_8888。
   */
  createPixelMapFromBuffer(buffer: ArrayBuffer, opts: image.InitializationOptions): image.PixelMap {
    return image.createPixelMapSync(buffer, opts);
  }

  /**
   * 从编辑用 ImageSource 解码 PixelMap (PhotoEditor/EditProfilePanel 用)。
   * 包装 ImageSource.createPixelMap, 使 UI 层不直接调用 image.* 工厂/方法。
   * opts: desiredSize / rotate 等解码选项 (编辑器按旋转/裁剪参数构造)。
   * 失败返回 undefined。
   */
  async decodeFromEditSource(src: image.ImageSource, opts?: image.DecodingOptions): Promise<image.PixelMap | undefined> {
    try {
      return await src.createPixelMap(opts ?? {});
    } catch (e) {
      L.warn('decodeFromEditSource failed: %{public}s', String(e));
      return undefined;
    }
  }

  /**
   * 将 PixelMap 打包为图片文件 (封面落盘/编辑结果保存/二维码导出用)。
   * 包装 image.createImagePacker().packToFile, 使 UI 层不直接调用 image.* 工厂。
   * format: 'image/jpeg' | 'image/png', 默认 jpeg。quality: 1-100, 默认 90。返回 true=成功。
   */
  async packToFile(pm: image.PixelMap, path: string, format: string = 'image/jpeg', quality: number = 90): Promise<boolean> {
    let packer: image.ImagePacker | undefined = undefined;
    let fd: number = -1;
    try {
      // SDK packToFile 只接受 fd (无 path 重载): 打开/创建文件再打包
      const file = fs.openSync(path, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE);
      fd = file.fd;
      packer = image.createImagePacker();
      const opts: image.PackingOption = { format, quality };
      await packer.packToFile(pm, fd, opts);
      L.info('packToFile path=%{public}s format=%{public}s quality=%{public}d', path, format, quality);
      return true;
    } catch (e) {
      L.warn('packToFile failed path=%{public}s: %{public}s', path, String(e));
      return false;
    } finally {
      if (fd >= 0) {
        try {
          fs.closeSync(fd);
        } catch (e) {
          // close 失败忽略
        }
      }
      if (packer !== undefined) {
        try {
          packer.release();
        } catch (e) {
          // ImagePacker release 失败忽略
        }
      }
    }
  }

  /**
   * 将 PixelMap 打包为 ArrayBuffer (粘贴板中间态/封面缓冲用)。
   * 包装 image.createImagePacker().packing / packToData, 使 UI 层不直接调用 image.* 工厂。
   * format: 'image/jpeg' | 'image/png', 默认 jpeg。quality: 1-100, 默认 90。失败返回 undefined。
   */
  async packToBuffer(pm: image.PixelMap, format: string = 'image/jpeg', quality: number = 90): Promise<ArrayBuffer | undefined> {
    let packer: image.ImagePacker | undefined = undefined;
    try {
      packer = image.createImagePacker();
      const opts: image.PackingOption = { format, quality };
      const buf: ArrayBuffer = await packer.packing(pm, opts);
      return buf;
    } catch (e) {
      L.warn('packToBuffer failed: %{public}s', String(e));
      return undefined;
    } finally {
      if (packer !== undefined) {
        try {
          packer.release();
        } catch (e) {
          // ImagePacker release 失败忽略
        }
      }
    }
  }

  /**
   * 从 XComponent surface 抓取当前帧为 PixelMap (视频帧复制到剪贴板用)。
   * 包装 image.createPixelMapFromSurface, 使 UI 层不直接调用 image.* 工厂。
   * 失败返回 undefined (surface 未就绪/不支持)。
   */
  async captureSurface(surfaceId: string): Promise<image.PixelMap | undefined> {
    try {
      return await image.createPixelMapFromSurface(surfaceId);
    } catch (e) {
      L.warn('captureSurface failed sid=%{public}s: %{public}s', surfaceId, String(e));
      return undefined;
    }
  }

  /**
   * 从图片格式 ArrayBuffer (PNG/JPEG 等) 解码 PixelMap (通知图标/资源解码用)。
   * 内部创建 ImageSource 并 release, 调用方只拿 PixelMap。
   * opts 可选 (desiredSize/desiredPixelFormat 等); 失败返回 undefined。
   */
  async decodeFromBuffer(buf: ArrayBuffer, opts?: image.DecodingOptions): Promise<image.PixelMap | undefined> {
    let src: image.ImageSource | undefined = undefined;
    try {
      src = image.createImageSource(buf);
      const pm: image.PixelMap = await src.createPixelMap(opts ?? {});
      L.info('decodeFromBuffer ok');
      return pm;
    } catch (e) {
      L.warn('decodeFromBuffer failed: %{public}s', String(e));
      return undefined;
    } finally {
      if (src !== undefined) {
        try {
          await src.release();
        } catch (e) {
          // ImageSource release 失败忽略
        }
      }
    }
  }

  /** 释放 ImageSource (编辑场景用; 幂等, 异常忽略, fire-and-forget)。 */
  releaseSource(src: image.ImageSource): void {
    try {
      src.release().catch((): void => {
        // release 异步失败忽略 (已释放/无效)
      });
    } catch (e) {
      // release 同步异常忽略
    }
  }
}

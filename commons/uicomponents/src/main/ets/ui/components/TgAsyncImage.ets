/**
 * TgAsyncImage — 统一异步图片组件 (文档 UI-TDLIB-REBUILD §3.20/§9.2)
 *
 * 职责: UI 层展示图片的唯一统一入口之一。输入「已 complete 的本地路径 + fileId + 显示尺寸」,
 * 内部:
 * 1. 先查 ImageDecodeCache (解码级 LRU, desiredSize×2 解码, 分区配额, 淘汰/销毁 release)
 * 2. 未命中 → decode(path, fileId, size) 异步解码入缓存 → @Local PixelMap 渲染
 * 3. 解码期间显示占位 (可选传入 placeholder 内容; 默认透明)
 *
 * 对齐文档:
 * - §9.2: createImageSource(path) 仅当该档 isDownloadingCompleted — 调用方必须传
 *   complete 后的路径 (MediaStore.download / AvatarLoader 完成路径); 本组件不做下载,
 *   不绑下载中的空洞 temp 路径 (禁令 3)。
 * - §3.18: 解码带 desiredSize (size×2), 禁止解原图在组件里缩小; PixelMap 由
 *   ImageDecodeCache 统一 release (淘汰/账号切换), 组件不自行持有长生命周期引用。
 * - §3.20: 纯展示 — 本组件不 import TdLib / 不下载 / 不发 Intent。
 *
 * 用法:
 *   TgAsyncImage({ path: p, fileId: fid, displaySize: 200 })
 *     .width(200).height(200).borderRadius(8)
 */
import { ImageDecodeCache } from '@tgoh/core';
import { image } from '@kit.ImageKit';

/** 显示尺寸 (vp) → 解码尺寸 ×2 (R55 fix-43: 保证缩放质量) */
@ComponentV2
export struct TgAsyncImage {
  /** 本地完整文件路径 (必须 complete, 文档 §9.2) */
  @Param path: string = '';
  /** TDLib fileId (ImageDecodeCache 缓存键主部; 同 fileId 恒同内容) */
  @Param fileId: number = 0;
  /** 显示尺寸 (vp; 解码尺寸 = ×2, 按档位缓存) */
  @Param displaySize: number = 100;
  /** 占位内容是否显示 (解码中/无路径时); 默认 true */
  @Param showPlaceholder: boolean = true;
  /** 组件挂载后是否立即触发解码 (默认 true; 列表场景可由父级控制) */
  @Param lazyDecode: boolean = false;

  /** 解码结果 PixelMap (缓存命中/解码完成后赋值, 触发重渲染) */
  @Local pixelMap: image.PixelMap | undefined = undefined;
  /** 解码中标志 (占位显示) */
  @Local decoding: boolean = false;
  /** 本次解码的 path/fileId (变化时重新解码) */
  private decodedKey: string = '';

  aboutToAppear(): void {
    if (!this.lazyDecode) {
      this.tryDecode();
    }
  }

  /** 触发解码 (lazyDecode 场景由父级在可见时调用) */
  tryDecode(): void {
    if (this.path.length === 0 || this.fileId <= 0) {
      return;
    }
    const key: string = this.path + '@' + String(this.fileId) + '@' + String(this.displaySize);
    if (key === this.decodedKey && this.pixelMap !== undefined) {
      return; // 已解码同一路径, 不重复
    }
    this.decodedKey = key;
    // 缓存命中: 直接渲染
    const cached: image.PixelMap | undefined = ImageDecodeCache.getInstance().get(this.fileId);
    if (cached !== undefined) {
      this.pixelMap = cached;
      return;
    }
    // 未命中: 异步解码 (desiredSize×2, 文档 §3.18)
    this.decoding = true;
    ImageDecodeCache.getInstance().decode(this.path, this.fileId, Math.max(16, this.displaySize))
      .then((pm: image.PixelMap | undefined): void => {
        if (pm !== undefined) {
          this.pixelMap = pm;
        }
        this.decoding = false;
      });
  }

  build() {
    Stack() {
      if (this.pixelMap !== undefined) {
        Image(this.pixelMap)
          .width('100%')
          .height('100%')
          .objectFit(ImageFit.Cover)
      } else if (this.showPlaceholder && (this.decoding || this.path.length === 0)) {
        // 解码中/无路径占位 (透明, 由父级背景色兜底)
        Blank()
      }
    }
  }
}

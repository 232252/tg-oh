/**
 * GIF 数据模型 (自 GifPanel 拆出, 纯接口无逻辑)。
 * GifItem 被 Composer/TGMediaPanels 引用 (发送参数); GifPreviewPath 为面板内部缩略图索引。
 */
export interface GifItem {
  fileId: number;       // animation.animation.id (File.id, 供 History.sendGif 内联 inputFileId 引用)
  width: number;
  height: number;
  duration: number;
  mimeType: string;
  thumbFileId: number;  // animation.thumbnail.file.id (缩略图预览)
}

/** 缩略图下载结果 (thumbFileId → 本地路径) */
export interface GifPreviewPath {
  fileId: number;
  path: string;
}

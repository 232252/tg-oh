/**
 * 贴纸管理设置页数据模型 (从 StickerManagerPanel.ets 抽出, 拆分轮 C4)
 *
 * 职责: StickerSetInfo/StickerItem/StickerPreview 接口。
 * 与 pc/history/StickerModels.ets (贴纸面板数据模型) 相互独立, 两目录类型互不引用。
 */

/** 贴纸集摘要 */
export interface StickerSetInfo {
  id: string;
  title: string;
  name: string;
  isInstalled: boolean;
  isOwned: boolean;
  stickerCount: number;
}

/** 单个贴纸 */
export interface StickerItem {
  id: number;
  fileId: number;
  emoji: string;
  width: number;
  height: number;
}

/** 贴纸缩略图下载完成记录 (id=贴纸 id; @State 数组整组替换驱动网格刷新) */
export interface StickerPreview {
  id: string;
  path: string;
}

/**
 * StickerPanel 贴纸面板数据模型 (从 StickerPanel.ets 抽出)
 *
 * 职责: StickerItem/StickerSetInfo/SearchSetResult/PreviewPath 接口 + 贴纸网格
 * LazyForEach 数据源。无 UI 无状态, 供 StickerPanel/StickerPanelUtil/网格与搜索组件共用。
 * 原实现逐字迁移 (仅补 export), 行为零变化。
 */

/** 贴纸项 (TDLib sticker 提取, format 三态路由) */
export interface StickerItem {
  id: string;        // sticker.id (int64, 字符串透传)
  fileId: number;    // sticker.sticker.id (File.id, 供 History.sendSticker 内联 inputSticker 引用)
  thumbFileId: number; // 缩略图 file id (webm 预览用)
  /** 所属贴纸集 id (sticker.set_id, int64 字符串透传; 空/0 = 未知, 右键"打开贴纸集"兜底提示) */
  setId: string;
  emoji: string;
  width: number;
  height: number;
  format: string;    // 'tgs' | 'webm' | 'webp'
}

export interface StickerSetInfo {
  id: string;
  title: string;
  /** 集图标 (set.thumbnail.file.id, 图标条 tab 用; 0 = 无缩略图) */
  thumbFileId: number;
}

/** 贴纸搜索结果显示项 */
export interface SearchSetResult {
  id: string;
  title: string;
  installed: boolean;
  official: boolean;
}

/** 已下载文件路径条目 (id→path 数组形态, @State 驱动重渲染) */
export interface PreviewPath {
  id: string;
  path: string;
}

/** 贴纸网格 LazyForEach 数据源 (配合懒加载, 原全量 ForEach 卡顿) */
export class StickerDataSource implements IDataSource {
  private items: StickerItem[] = [];
  private listeners: DataChangeListener[] = [];

  totalCount(): number {
    return this.items.length;
  }

  getData(index: number): StickerItem {
    return this.items[index];
  }

  registerDataChangeListener(listener: DataChangeListener): void {
    // 重复注册去重 (if/else 重建窗口期 LazyForEach 可能对同一实例重复注册, 对齐 HistoryDataSource)
    if (this.listeners.indexOf(listener) >= 0) {
      return;
    }
    this.listeners.push(listener);
  }

  unregisterDataChangeListener(listener: DataChangeListener): void {
    const idx = this.listeners.indexOf(listener);
    if (idx >= 0) {
      this.listeners.splice(idx, 1);
    }
  }

  update(items: StickerItem[]): void {
    this.items = items;
    for (const l of this.listeners) {
      l.onDataReloaded();
    }
  }
}

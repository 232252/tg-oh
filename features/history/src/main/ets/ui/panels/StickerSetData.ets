/**
 * 贴纸集详情数据模型 (从 TGStickerSetDetail.ets 抽出)
 *
 * 职责: SetStickerItem/SetPreviewPath 接口 + 贴纸集网格 LazyForEach 数据源
 * + TDLib getStickerSet 响应解析纯函数。无 UI 无状态, 供 TGStickerSetDetail/
 * TGStickerSetGrid 共用。原实现逐字迁移 (仅补 export), 行为零变化。
 */

/** 贴纸集详情网格项 (与 StickerPanel.StickerItem 同构, 独立定义避免耦合) */
export interface SetStickerItem {
  id: string;        // sticker.id (int64, 字符串透传)
  fileId: number;    // sticker.sticker.id (File.id, 供 History.sendSticker 内联 inputSticker 引用)
  thumbFileId: number; // 缩略图 file id (webm 预览用)
  emoji: string;
  width: number;
  height: number;
  format: string;    // 'tgs' | 'webm' | 'webp'
}

/** 预览路径缓存项 */
export interface SetPreviewPath {
  id: string;
  path: string;
}

/** 贴纸集详情网格 LazyForEach 数据源 (懒加载, 参照 StickerPanel 独立实现) */
export class SetStickerDataSource implements IDataSource {
  private items: SetStickerItem[] = [];
  private listeners: DataChangeListener[] = [];

  totalCount(): number {
    return this.items.length;
  }

  getData(index: number): SetStickerItem {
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

  update(items: SetStickerItem[]): void {
    this.items = items;
    for (const l of this.listeners) {
      l.onDataReloaded();
    }
  }
}

/** TDLib Sticker 对象数组 → SetStickerItem[] (getStickerSet 响应解析) */
export function parseStickers(raw: Record<string, Object>[]): SetStickerItem[] {
  const list: SetStickerItem[] = [];
  for (const s of raw) {
    const st = s['sticker'] as Record<string, Object> | undefined;
    const fileId = st ? (st['id'] as number) : 0;
    const format = s['format'] as Record<string, Object> | undefined;
    const fType = format ? (format['@type'] as string) : '';
    const fmt = fType === 'stickerFormatTgs' ? 'tgs'
      : (fType === 'stickerFormatWebm' ? 'webm' : 'webp');
    // 缩略图 (webm 贴纸预览用: Image 不能直接显示 webm)
    const thumb = s['thumbnail'] as Record<string, Object> | undefined;
    const thumbFile = thumb ? (thumb['file'] as Record<string, Object> | undefined) : undefined;
    const thumbFileId = thumbFile ? (thumbFile['id'] as number) : 0;
    list.push({
      id: String(s['id']),
      fileId: fileId,
      thumbFileId: thumbFileId,
      emoji: String(s['emoji'] ?? ''),
      width: s['width'] as number,
      height: s['height'] as number,
      format: fmt,
    });
  }
  return list;
}

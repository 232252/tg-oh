import { MediaStore } from '@tgoh/core';
import { WallpaperItem } from './WallpaperItem';

/**
 * 云端壁纸缩略图缓存 (自 WallpaperPanel 拆出, 纯类不持 UI):
 * - prepare/preload: 从 TDLib Background 解析缩略图文件 id → MediaStore 下载
 * - 下载完成入预览缓存 (id → 路径), 200ms 节流合并经 onMerged 回调上抛
 * - 面板关闭守卫 isClosed / 列表快照 getList / 合并提交 onMerged 均经构造回调注入
 */
export class WallpaperThumbnailCache {
  /** 面板是否已关闭 (注入; 异步下载/定时器回调不再触发合并, 防写已销毁 @State) */
  private isClosed: () => boolean;
  /** 面板当前壁纸列表快照 (注入; 节流定时器触发时取最新列表做整组替换) */
  private getList: () => WallpaperItem[];
  /** 合并结果上抛 (注入; 面板整体赋值 @State wallpapers 触发重渲染) */
  private onMerged: (next: WallpaperItem[]) => void;
  /** 缩略图路径缓存 (id → 路径, O(1) 去重索引) */
  private previewMap: Map<string, string> = new Map<string, string>();
  /** 待合并的缩略图路径 (下载完成先入此表, 节流定时器批量并入列表) */
  private pendingPreviews: Map<string, string> = new Map<string, string>();
  /** 缩略图批量合并定时器 (防下载并发完成时逐张整组替换数组) */
  private flushTimer: number = -1;
  /** 壁纸条目 id → 缩略图文件 id (parseBackground 现已保留 documentFileId (S16); 本表仍旁路记录: 供 preload 批量下载 + 存在性兼作在途下载守卫) */
  private thumbFileIds: Map<string, number> = new Map<string, number>();

  constructor(isClosed: () => boolean, getList: () => WallpaperItem[], onMerged: (next: WallpaperItem[]) => void) {
    this.isClosed = isClosed;
    this.getList = getList;
    this.onMerged = onMerged;
  }

  /** 面板消失: 停节流定时器 (aboutToDisappear 调用; 防面板关闭后回调写 @State) */
  dispose(): void {
    if (this.flushTimer >= 0) {
      clearTimeout(this.flushTimer);
      this.flushTimer = -1;
    }
  }

  /** 已下载缩略图路径 (id → 路径; 无 = ''), 重拉列表后回填网格 (重置/重拉后网格不退回渐变) */
  cachedPath(id: string): string {
    const p = this.previewMap.get(id);
    return p !== undefined && p.length > 0 ? p : '';
  }

  /** 重拉列表后旧缩略图文件 id 记录作废 (重置/刷新场景) */
  clearThumbFileIds(): void {
    this.thumbFileIds.clear();
  }

  /** 移除条目时清理关联记录 (缩略图文件 id / 已下载路径 / 待合并路径) */
  removeEntry(id: string): void {
    this.thumbFileIds.delete(id);
    this.previewMap.delete(id);
    this.pendingPreviews.delete(id);
  }

  /** 补全壁纸预览来源: 原图已下载 (document.document.local.path) 直接回填本地路径;
   *  否则记录缩略图文件 id 供 preload 下载。parseBackground 读 document.local
   *  (document 类型无 local 字段, 恒空), 面板侧旁路补全 (G10 #10 / B38)。 */
  preparePreview(bg: Record<string, Object>, item: WallpaperItem): void {
    const fullPath = this.extractLocalPath(bg);
    if (fullPath.length > 0) {
      item.documentPath = fullPath;
      return;
    }
    const fid = this.extractThumbFileId(bg);
    if (fid > 0) {
      this.thumbFileIds.set(item.id, fid);
    }
  }

  /** 预下载云端壁纸缩略图 (MediaStore 全局队列自限流; 完成先入 previewMap/pendingPreviews, 节流批量刷列表) */
  preload(list: WallpaperItem[]): void {
    for (const w of list) {
      if (w.documentPath.length > 0) continue; // 本地已有 (原图/回填)
      const fid = this.thumbFileIds.get(w.id);
      if (!fid || fid <= 0) continue;
      if (this.previewMap.has(w.id)) continue; // 本面板会话内已下载
      MediaStore.getInstance().download(fid, 3).then((p: string) => {
        if (p.length === 0 || this.isClosed()) return; // 面板已关闭, 不再触发合并
        // 在途下载期间条目可能已被移除/列表重拉 (removeEntry/clearThumbFileIds 均清 thumbFileIds 记录):
        // 合并前复查记录仍存在, 防已删条目被在途下载重写回 previewMap/pendingPreviews (缓存脏残留)
        if (!this.thumbFileIds.has(w.id)) return;
        this.previewMap.set(w.id, p);
        this.pendingPreviews.set(w.id, p);
        this.scheduleFlush();
      }).catch(() => {});
    }
  }

  /** 节流合并缩略图路径 (200ms 窗口内完成的下载合并为一次数组替换, 防逐张整组替换列表;
   *  原图已回填 documentPath 的条目跳过, 防缩略图路径覆盖原图路径) */
  private scheduleFlush(): void {
    if (this.flushTimer >= 0) return;
    this.flushTimer = setTimeout(() => {
      this.flushTimer = -1;
      if (this.isClosed() || this.pendingPreviews.size === 0) return;
      const next: WallpaperItem[] = [];
      for (const w of this.getList()) {
        const p = this.pendingPreviews.get(w.id);
        // 原图已回填 documentPath (ensureOriginalDownload/preparePreview 并发完成) 时跳过缩略图合并:
        // 否则缩略图路径覆盖原图路径, 面板 stripThumbMerges 按 cachedPath 命中后清空 → 列表原图路径丢失
        // (浮层持拷贝不受影响, 但列表需重下载自愈; 若此后原图路径被清空, 缩略图仍在 previewMap 可回填)
        if (p !== undefined && p.length > 0 && w.documentPath.length === 0) {
          // 拷贝新对象: 整组替换数组才触发 @State 重渲染 (普通对象属性变更不可观察);
          // documentFileId 必须随拷贝保留 — 缺失时删除壁纸后重搜场景, 网格项 aboutToAppear 取
          // 不到文件 id, 缩略图不再自动下载 (38-entry-pc-settings.md:133)
          const copy: WallpaperItem = {
            id: w.id, name: w.name, type: w.type,
            primaryColor: w.primaryColor, secondaryColor: w.secondaryColor, rotationAngle: w.rotationAngle,
            documentPath: p, rawType: w.rawType, isBlurred: w.isBlurred, isMoving: w.isMoving,
            documentFileId: w.documentFileId,
          };
          next.push(copy);
        } else {
          next.push(w);
        }
      }
      this.pendingPreviews.clear();
      this.onMerged(next);
    }, 200) as number;
  }

  /** document.document.local.path — 壁纸原图本地路径 (已下载时 TDLib 已填充; 空 = 未下载) */
  private extractLocalPath(bg: Record<string, Object>): string {
    try {
      const doc = bg['document'] as Record<string, Object> | undefined;
      const docFile = doc ? (doc['document'] as Record<string, Object> | undefined) : undefined;
      const local = docFile ? (docFile['local'] as Record<string, Object> | undefined) : undefined;
      return local ? String(local['path'] || '') : '';
    } catch (e) {
      return '';
    }
  }

  /** 壁纸缩略图文件 id: 优先 document.thumbnail.file.id (小图), 无则回落 document.document.id (原图);
   *  两处皆无 → 0 (跳过下载, 网格回退渐变渲染) */
  private extractThumbFileId(bg: Record<string, Object>): number {
    try {
      const doc = bg['document'] as Record<string, Object> | undefined;
      if (!doc) return 0;
      const thumb = doc['thumbnail'] as Record<string, Object> | undefined;
      const thumbFile = thumb ? (thumb['file'] as Record<string, Object> | undefined) : undefined;
      const tid = thumbFile ? ((thumbFile['id'] as number) ?? 0) : 0;
      if (tid > 0) return tid;
      const docFile = doc['document'] as Record<string, Object> | undefined;
      const did = docFile ? ((docFile['id'] as number) ?? 0) : 0;
      return did > 0 ? did : 0;
    } catch (e) {
      return 0;
    }
  }
}

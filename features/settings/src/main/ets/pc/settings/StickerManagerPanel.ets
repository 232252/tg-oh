import { TDLibService } from '@tgoh/core';
import { MediaStore } from '@tgoh/core';
import { PCPageShell } from '@tgoh/uicomponents';
import { StickerSetRow } from './StickerSetRow';
import { StickerItem, StickerPreview, StickerSetInfo } from './StickerTypes';

/**
 * 贴纸集列表数据源 (契约 §2.1.D: 数据量可能 >50 的列表必须 LazyForEach —
 *  getInstalledStickerSets / searchStickerSets 均未传 limit, TDLib 默认返回 100 条,
 *  全量 ForEach 渲染违规)。已安装/搜索结果共用 (整表替换经 update 同步;
 *  onDataReloaded 重建可视区行, 行数少无感知)。
 */
class StickerSetListDS implements IDataSource {
  private items: StickerSetInfo[] = [];
  private listeners: DataChangeListener[] = [];

  totalCount(): number {
    return this.items.length;
  }

  getData(index: number): StickerSetInfo {
    return this.items[index];
  }

  registerDataChangeListener(listener: DataChangeListener): void {
    if (this.listeners.indexOf(listener) >= 0) {
      return;
    }
    this.listeners.push(listener);
  }

  unregisterDataChangeListener(listener: DataChangeListener): void {
    const i: number = this.listeners.indexOf(listener);
    if (i >= 0) {
      this.listeners.splice(i, 1);
    }
  }

  /** 整表替换 (所有写路径收敛于此, 保证 LazyForEach 与当前模式视图同步) */
  update(list: StickerSetInfo[]): void {
    this.items = list;
    for (const l of this.listeners) {
      l.onDataReloaded();
    }
  }
}


 /**
 * 贴纸管理设置页 (tdesktop Settings > Stickers)
 * - 已安装贴纸集列表 (getInstalledStickerSets)
 * - 点击展开贴纸集内容 (getStickerSet)
 * - 卸载贴纸集 (changeStickerSet is_installed=false)
 * - 搜索贴纸集 (searchStickerSets)
 * - 数据模型见 StickerTypes.ets, 行/网格渲染见 StickerSetRow.ets + StickerGrid.ets
 */

@ComponentV2
export struct StickerManagerPanel {
  /** i18n: 按资源名取文案 (entry 资源库 base 中文/en_US 英文; 缺失回退中文字面量,
   *  动态占位经 %1$d/%1$s 由资源系统替换, 与 SettingsPanel.rs 同款) */
  private rs(key: string, fallback: string, ...args: Array<string | number>): string {
    try {
      const host = this.getUIContext().getHostContext();
      if (host) {
        return host.resourceManager.getStringByNameSync(key, ...args);
      }
    } catch (e) {
      // 资源缺失回退中文字面量
    }
    return fallback;
  }
  @Param onClose: () => void = () => {};
  @Local sets: StickerSetInfo[] = [];
  /** 贴纸集 LazyForEach 数据源 (已安装/搜索结果共用; 与 @Local sets/searchResults 双写同步) */
  private listDs: StickerSetListDS = new StickerSetListDS();
  @Local loading: boolean = false;
  @Local expandedSetId: string = '';
  @Local stickers: StickerItem[] = [];
  @Local stickersLoading: boolean = false;
  @Local query: string = '';
  @Local searchMode: boolean = false;
  @Local searchResults: StickerSetInfo[] = [];
  
  @Local previewPaths: StickerPreview[] = [];
  
  private previewMap: Map<string, string> = new Map();
  
  private pendingPreviews: Map<string, string> = new Map();
  
  private previewFlushTimer: number = -1;
  
  private destroyed: boolean = false;
  
  private searchTimer: number = -1;
  
  private searchSeq: number = 0;

  aboutToAppear(): void {
    this.loadInstalledSets();
  }

  aboutToDisappear(): void {
    this.destroyed = true;
    if (this.searchTimer >= 0) {
      clearTimeout(this.searchTimer);
      this.searchTimer = -1;
    }
    if (this.previewFlushTimer >= 0) {
      clearTimeout(this.previewFlushTimer);
      this.previewFlushTimer = -1;
    }
  }

  private async loadInstalledSets(): Promise<void> {
    this.loading = true;
    try {
      const res = await TDLibService.getInstance().getInstalledStickerSets();
      const rawSets = res['sets'] as Record<string, Object>[] | undefined;
      const list: StickerSetInfo[] = [];
      if (rawSets) {
        for (const s of rawSets) {
          list.push({
            id: String(s['id'] ?? ''),
            title: String(s['title'] ?? ''),
            name: String(s['name'] ?? ''),
            isInstalled: (s['is_installed'] as boolean) ?? true,
            isOwned: (s['is_owned'] as boolean) ?? false,
            stickerCount: (s['size'] as number) ?? 0,
          });
        }
      }
      this.sets = list;
      this.listDs.update(list);
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: this.rs('sticker_load_failed', '加载贴纸集失败') });
    } finally {
      this.loading = false;
    }
  }

  private async openSet(setId: string): Promise<void> {
    if (this.expandedSetId === setId) {
      this.expandedSetId = '';
      this.stickers = [];
      return;
    }
    this.expandedSetId = setId;
    this.stickersLoading = true;
    this.stickers = [];
    try {
      const res = await TDLibService.getInstance().getStickerSet(setId);
      // 迟到响应守卫: 等待期间已收起/切到其他集 → 丢弃旧集数据 (防填错集/死灰复燃)
      if (this.expandedSetId !== setId) {
        return;
      }
      const rawStickers = res['stickers'] as Record<string, Object>[] | undefined;
      const list: StickerItem[] = [];
      if (rawStickers) {
        for (const s of rawStickers) {
          // getStickerSet 的 stickers 元素即 sticker 对象 (td_api.tl:593):
          // sticker.id=int64 贴纸 id, 文件 id 在 s['sticker']['id'] (file.id, int32)
          const st = s['sticker'] as Record<string, Object> | undefined;
          let fileId = st ? ((st['id'] as number) ?? 0) : 0;
          // 动画贴纸 (tgs/webm) Image 无法渲染其本体, 降级取静态缩略图 (thumbnail.file.id)
          const format = s['format'] as Record<string, Object> | undefined;
          const fType = format ? (format['@type'] as string) : '';
          if (fileId > 0 && (fType === 'stickerFormatTgs' || fType === 'stickerFormatWebm')) {
            const thumb = s['thumbnail'] as Record<string, Object> | undefined;
            const thumbFile = thumb ? (thumb['file'] as Record<string, Object> | undefined) : undefined;
            if (thumbFile) {
              fileId = (thumbFile['id'] as number) ?? 0;
            }
          }
          list.push({
            id: (s['id'] as number) ?? 0,
            fileId: fileId,
            emoji: String(s['emoji'] ?? ''),
            width: (s['width'] as number) ?? 100,
            height: (s['height'] as number) ?? 100,
          });
        }
      }
      this.stickers = list;
      this.preloadPreviews(list, setId);
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: this.rs('sticker_set_load_failed', '贴纸集加载失败') });
    } finally {
      // 仅当仍是本集时清加载态 (迟到响应提前 return 不误清新集 loading)
      if (this.expandedSetId === setId) {
        this.stickersLoading = false;
      }
    }
  }

  private async uninstallSet(set: StickerSetInfo): Promise<void> {
    try {
      await TDLibService.getInstance().changeStickerSet(set.id, false);
      this.getUIContext().getPromptAction().showToast({ message: this.rs('sticker_uninstalled_tpl', '已卸载「') + set.title + '」' });
      // 从已安装列表移除 (原 set.isInstalled=false 原地改不触发 @State 重渲染属死代码,
      // 整组替换才生效 — 26-feature-settings.md:165; 搜索模式整组替换见下方)
      this.sets = this.sets.filter((s: StickerSetInfo): boolean => s.id !== set.id);
      this.listDs.update(this.sets);
      // 卸载的是当前展开集: 同步清展开态, 防重装后再点被判为「收起」 (38-entry-pc-settings.md:134)
      if (this.expandedSetId === set.id) {
        this.expandedSetId = '';
        this.stickers = [];
      }
      // 搜索模式: 同步搜索结果 (仅改 sets 时搜索行按钮态滞后; 原地改 isInstalled 不触发重渲染 → 整组替换)
      if (this.searchMode) {
        const next: StickerSetInfo[] = [];
        for (const s of this.searchResults) {
          if (s.id === set.id) {
            next.push({ id: s.id, title: s.title, name: s.name, isInstalled: false, isOwned: s.isOwned, stickerCount: s.stickerCount });
          } else {
            next.push(s);
          }
        }
        this.searchResults = next;
        this.listDs.update(next);
      }
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: this.rs('sticker_uninstall_failed', '卸载失败') });
    }
  }

  private async installSet(set: StickerSetInfo): Promise<void> {
    try {
      await TDLibService.getInstance().changeStickerSet(set.id, true);
      set.isInstalled = true;
      this.getUIContext().getPromptAction().showToast({ message: this.rs('sticker_installed_tpl', '已安装「') + set.title + '」' });
      // 刷新已安装列表
      this.loadInstalledSets();
      this.searchMode = false;
      this.query = '';
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: this.rs('sticker_install_failed', '安装失败') });
    }
  }

  private async searchSets(): Promise<void> {
    const q = this.query.trim();
    if (q.length === 0) {
      this.searchSeq++;   // 使在途搜索响应过期 (清空结果时不落地)
      this.searchMode = false;
      this.searchResults = [];
      this.listDs.update(this.sets);   // 退出搜索模式: 列表回退到已安装贴纸集
      return;
    }
    const seq = ++this.searchSeq;   // 过期守卫: 连续搜索时旧响应晚到直接丢弃
    this.searchMode = true;
    this.loading = true;
    try {
      const res = await TDLibService.getInstance().searchStickerSets(q);
      if (seq !== this.searchSeq) return; // 旧响应丢弃
      const rawSets = res['sets'] as Record<string, Object>[] | undefined;
      const list: StickerSetInfo[] = [];
      if (rawSets) {
        for (const s of rawSets) {
          list.push({
            id: String(s['id'] ?? ''),
            title: String(s['title'] ?? ''),
            name: String(s['name'] ?? ''),
            isInstalled: (s['is_installed'] as boolean) ?? false,
            isOwned: (s['is_owned'] as boolean) ?? false,
            stickerCount: (s['size'] as number) ?? 0,
          });
        }
      }
      this.searchResults = list;
      this.listDs.update(list);
    } catch (e) {
      // 搜索失败忽略
    } finally {
      if (seq === this.searchSeq) this.loading = false; // 仅最新请求清加载态
    }
  }

  /**
   * 分批预载贴纸缩略图: 大贴纸集 (数百张) 不一次性全量并发入队 (全量入队会积压
   * MediaStore 下载队列且回调对象长期不释放), 每批最多 maxInFlight 个在途, 完成一个补一个
   * (26-feature-settings.md:165; 分批行为等价, 缩略图最终全部下载)
   */
  private preloadPreviews(list: StickerItem[], setId: string): void {
    const maxInFlight = 8;
    let idx: number = 0;
    let inFlight: number = 0;
    const pump = (): void => {
      while (inFlight < maxInFlight && idx < list.length) {
        const st = list[idx++];
        if (st.fileId <= 0) continue;
        inFlight++;
        MediaStore.getInstance().download(st.fileId, 3).then((p: string) => {
          inFlight--;
          if (p.length === 0 || this.destroyed || this.expandedSetId !== setId) {
            pump();
            return;
          }
          const key = String(st.id);
          // Map 索引同步 (上限 500, 同款淘汰) — previewOf 立即生效
          if (this.previewMap.size >= 500) {
            const firstKey = this.previewMap.keys().next();
            if (!firstKey.done) this.previewMap.delete(firstKey.value);
          }
          this.previewMap.set(key, p);
          // @State 数组批量合并: 并发完成不再逐次整组替换 previewPaths
          this.pendingPreviews.set(key, p);
          this.schedulePreviewFlush();
          pump();
        }).catch(() => {
          inFlight--;
          pump();
        });
      }
    };
    pump();
  }

  
  private schedulePreviewFlush(): void {
    if (this.previewFlushTimer >= 0) return;
    this.previewFlushTimer = setTimeout(() => {
      this.previewFlushTimer = -1;
      if (this.destroyed || this.pendingPreviews.size === 0) return;
      let next: StickerPreview[] = this.previewPaths;
      this.pendingPreviews.forEach((p: string, key: string) => {
        next = next.filter((pp: StickerPreview): boolean => pp.id !== key);
        next.push({ id: key, path: p });
      });
      this.pendingPreviews.clear();
      this.previewPaths = next;
    }, 200) as number;
  }

  
  private previewOf(id: number): string {
    const p = this.previewMap.get(String(id));
    return p !== undefined ? p : '';
  }

  build() {
    PCPageShell({
      mode: 'back',
      title: this.rs('sticker_manager', '贴纸管理'),
      onBack: () => { this.onClose(); },
      contentContainer: 'plain'
    }) {
      // 搜索框 (全宽 + 16 边距, 与下方列表行内容 (StickerSetRow 12) 对齐;
      // 原 94% 居中随面板宽度 (全窗) 放大偏移, 圆角端与行文本错位 — WallpaperPanel 搜索行同款 16)
      TextInput({ placeholder: this.rs('sticker_search_hint', '搜索贴纸集…'), text: this.query })
        .height(36)
        .fontSize(14)
        .backgroundColor($r('app.color.pc_header'))
        .borderRadius(18)
        .margin({ left: 16, right: 16, top: 8, bottom: 4 })
        .onChange((v: string) => {
          this.query = v;
          // 300ms 防抖 (原每字符一次 searchStickerSets RPC, 停止输入后再查询)
          if (this.searchTimer >= 0) {
            clearTimeout(this.searchTimer);
          }
          this.searchTimer = setTimeout(() => {
            this.searchTimer = -1;
            this.searchSets();
          }, 300) as number;
        })

      if (this.loading && (this.sets.length === 0 || this.searchMode)) {
        Column() {
          Text(this.searchMode ? this.rs('searching', '搜索中…') : this.rs('loading', '加载中…')).fontSize(13).fontColor($r('app.color.pc_text_hint'))
        }
        .width('100%')
        .layoutWeight(1)
        .justifyContent(FlexAlign.Center)
      } else {
        // 列表
        List() {
          LazyForEach(this.listDs, (set: StickerSetInfo) => {
            ListItem() {
              StickerSetRow({
                set: set,
                expanded: this.expandedSetId === set.id,
                stickersLoading: this.stickersLoading,
                stickers: this.stickers,
                previewOf: (id: number): string => { return this.previewOf(id); },
                onUninstall: (s: StickerSetInfo): void => { this.uninstallSet(s); },
                onInstall: (s: StickerSetInfo): void => { this.installSet(s); },
                onOpen: (id: string): void => { this.openSet(id); }
              })
            }
          }, (set: StickerSetInfo) => set.id)
        }
        .layoutWeight(1)
        .scrollBar(BarState.Off)
      }
    }
  }
}
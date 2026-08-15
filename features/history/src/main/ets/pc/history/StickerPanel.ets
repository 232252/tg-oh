import { TDLibService, rs } from '@tgoh/core';
import { UpdateHub } from '@tgoh/core';
import { MediaStore, ImageUtil } from '@tgoh/core';
import { AppConfig } from '@tgoh/core';
import { toFileUri } from '@tgoh/utils';
import { SYM_REFRESH, SYM_STORAGE } from '@tgoh/uicomponents';
import { tryShowPremiumLimitDialog } from '@tgoh/uicomponents';
import { promptAction } from '@kit.ArkUI';
import { pasteboard } from '@kit.BasicServicesKit';
import {
  parseArchivedSets, parseStickers, parseSetInfos, parseSearchSetResults, hasEmoji,
  emptyStateTitle, emptyStateHint, STICKER_TAB_RECENT, STICKER_TAB_FAVORITE, STICKER_TAB_ARCHIVED,
} from './StickerPanelUtil';
import { PreviewPath, SearchSetResult, StickerDataSource, StickerItem, StickerSetInfo } from '@tgoh/core';
import { StickerPanelCache } from './StickerPanelCache';
import { StickerAnimView } from './StickerAnimView';
import { StickerWebmPlayer } from './StickerWebmPlayer';
import { StickerGrid } from './StickerGrid';
import { StickerSetTabs } from './StickerSetTabs';
import { StickerSearchSection, SearchSetDS } from './StickerSearchSection';

// lottie_napi (rlottie 引擎桥, liblottie.so; 同 StickerAnimView.ets:9)
// 接口: loadFromPath(path)->handle / renderFrame(handle,frame,w,h)->RGBA ArrayBuffer / release(handle)
// (tgs 动画复制渲染第 0 帧用)
import lottie from 'liblottie.so';

/**
 * 面板级缓存单例 (原模块级 let 缓存抽入 StickerPanelCache; 职责与账号维度隔离策略见该文件头注释):
 * - 已安装贴纸集 / 最近贴纸: 首次加载成功后写入, 重进面板直接恢复 (发送贴纸后作废最近缓存)
 * - 收藏贴纸: 进入收藏 tab 时按需加载, 成功后写入, 重进面板切收藏 tab 直接恢复
 *   (收藏/取消收藏发起时即作废, 防在途/销毁后残留旧列表; 与最近贴纸同模式)
 * - 已归档贴纸集 / 搜索 / 大 emoji 缓存同库 (作废时机见各写入点)
 * 安装/卸载/归档/重排等变更经 commitSets 同步, 外部变更 (其他面板/跨设备) 经 onUpdate 订阅
 * (updateInstalledStickerSets/updateFavoriteStickers/updateRecentStickers) 重拉同步; 刷新失败置 null 作废 (下次进入重新拉取)。
 * 上次 tab 选择经 AppConfig 轻量偏好持久化 (key sticker_last_tab): 面板重开/进程重启后恢复, 校验失败回退最近 tab。
 */
const panelCache = StickerPanelCache.getInstance();
/** 最近一次打开面板时的账号序号 (aboutToAppear 检测账号切换 → clearForAccount 清理旧账号缓存) */
let lastCacheAccount: number = -1;

/** 最近使用大 emoji 动画行单元格渲染状态 (format='' = 未拉取/无匹配 → 静态文本兜底) */
interface BigEmojiCell {
  emoji: string;   // 查询串 (AppConfig.recentEmojis 项)
  id: string;      // 贴纸 id (预览路径查询键; 未就绪为空)
  format: string;  // '' = 未拉取/无匹配
  fileId: number;  // 贴纸本体 file id (tgs 由 StickerAnimView 内部下载)
  width: number;
  height: number;
}

/** 贴纸网格加载骨架屏占位块 (4 列 × 4 行, 与贴纸 grid 同列布局; loading 期间替代空白/文字) */
const SKELETON_CELLS: number[] = [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15];

/**
 * 已归档贴纸集列表数据源 (契约 §2.1.D: 数据量可能 >50 的列表必须 LazyForEach —
 *  getArchivedStickerSets 本次拉满 100 条, 全量 ForEach 渲染违规)。
 * 整表替换经 update 同步 (加载/缓存恢复/失败清空), onDataReloaded 重建可视区行。
 */
class ArchivedSetDS implements IDataSource {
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

  /** 整表替换 (所有写路径收敛于此, 保证 LazyForEach 与 @Local archivedSets 视图同步) */
  update(list: StickerSetInfo[]): void {
    this.items = list;
    for (const l of this.listeners) {
      l.onDataReloaded();
    }
  }
}

/**
 * PC 风贴纸面板 (简化版)
 * - 已安装贴纸集横滚图标条 tab (set.thumbnail 图标, 点击切集高亮) + 当前集 grid
 * - webp 贴纸: 下载后 Image 预览; tgs 动画: rlottie 循环播放预览
 * - webm 动画: 网格内惰性下载本体 Video 静音循环 (视野外暂停/切集暂停)
 * - 点击发送 (私有 sendSticker 上抛 → 父级 History.sendSticker, 内联 inputMessageSticker)
 * - 拆分子件: StickerGrid/StickerSetTabs/StickerSearchSection (纯 props + 回调上抛),
 *   数据模型 StickerModels, webm 播放控制 StickerWebmPlayer
 */
@ComponentV2
export struct StickerPanel {
  @Param onSend: (item: StickerItem) => void = () => {};
  @Local sets: StickerSetInfo[] = [];
  /** 已归档贴纸集 (归档 tab 列表源; 缓存命中直接恢复, 归档/取消归档/删除后作废重拉) */
  @Local archivedSets: StickerSetInfo[] = [];
  /** 已归档贴纸集 LazyForEach 数据源 (与 @Local archivedSets 双写同步: archivedSets 驱动空态, ds 驱动行渲染) */
  private archivedDs: ArchivedSetDS = new ArchivedSetDS();
  @Local stickers: StickerItem[] = [];
  @Local currentSet: string = '';
  @Local previewPaths: PreviewPath[] = [];
  /** id→path 索引 (原 previewOf 每格线性扫描, 渲染 O(n²)) */
  private previewMap: Map<string, string> = new Map<string, string>();
  /** 已安装集 tab 图标路径 (set.thumbnail → 本地文件, 图标条 tab) */
  @Local setThumbPaths: PreviewPath[] = [];
  /** 集图标 id→path 索引 */
  private setThumbMap: Map<string, string> = new Map<string, string>();
  /** webm 惰性下载 + 播放控制 (下载完成经 onPathsChange 回调驱动网格重渲染; 控制器/请求标记/上限淘汰均在播放器内) */
  private webmPlayer: StickerWebmPlayer = new StickerWebmPlayer();
  /** 贴纸网格懒加载数据源 */
  private stickerDs: StickerDataSource = new StickerDataSource();
  /** 收藏贴纸 id 集合 (菜单 收藏/取消收藏 判断) */
  @Local favoriteIds: string[] = [];
  @Local loading: boolean = false;
  /** 贴纸搜索模式 */
  @Local showSearch: boolean = false;
  @Local searchQuery: string = '';
  @Local searchResults: SearchSetResult[] = [];
  /** 贴纸包搜索结果 LazyForEach 数据源 (与 @Local searchResults 双写同步: searchResults 驱动空态, ds 驱动行渲染) */
  private searchResultsDs: SearchSetDS = new SearchSetDS();
  @Local searching: boolean = false;
  private searchTimer: number = -1;
  /** 预览路径到达节流合并重载定时器 (防逐条 onDataReloaded 抖动) */
  private dsReloadTimer: number = -1;
  /** 加载过期守卫 (loadSet/loadRecent/loadFavorite 共享, 快速切集时旧响应不落地) */
  private loadSeq: number = 0;
  /** 搜索过期守卫 (仅 doSearch/onSearchInput 使用, 连续输入/面板销毁时旧搜索响应不落地; loadTrending 不共享, 仅 disposed 守卫) */
  private searchSeq: number = 0;
  /** 用户已手动切集标记 (loadSets 刷新不重置其选择, 防 toggleInstall 竞态) */
  private userNavigated: boolean = false;
  /** 无集缓存首开: 待恢复的上次 tab 原始值 (loadSets 首查成功后校验落地并清空; 进程重启后恢复用) */
  private pendingInitialTab: string = '';
  /** 面板销毁标记 (防在途下载回调写已销毁组件状态) */
  private disposed: boolean = false;
  /** 贴纸复制进行中 (防连点重复触发; 复制完成/失败后复位) */
  private copyingSticker: boolean = false;
  /** TDLib update 监听 (贴纸数据外部变更 → 重拉同步; 经 UpdateHub 按类型订阅, 不订 raw 流) */
  private updateCb: (update: Record<string, Object>) => void = () => {};
  /** UpdateHub 取消函数集合 (aboutToDisappear 统一退订) */
  private updateUnsubs: Array<() => void> = [];
  /** emoji 搜索结果贴纸 (getStickers → Stickers.stickers, 独立数据源避免覆盖已安装集网格) */
  @Local emojiResults: StickerItem[] = [];
  private emojiDs: StickerDataSource = new StickerDataSource();
  /** 热门贴纸列表 (搜索模式空关键词时展示, 贴纸市场) */
  @Local trendingSets: SearchSetResult[] = [];
  @Local trendingLoading: boolean = false;
  /** 最近使用大 emoji 动画行状态 (整体赋值触发重渲染; format='' 静态文本兜底) */
  @Local bigEmojiCells: BigEmojiCell[] = [];
  /** 最近使用大 emoji → 已拉取贴纸 (点击发送用; 模块级缓存同步) */
  private bigEmojiItems: Map<string, StickerItem> = new Map<string, StickerItem>();
  /** 最近使用大 emoji 拉取进行中 (防重复请求) */
  private bigEmojiFetching: Set<string> = new Set<string>();
  /** 面板容器高 (vp): R57 起由父级 TGMediaPanels 统一计算下发 (锚点偏移与面板高度一致)。
   *  R61 (00-VERIFY P2): 回落默认 280→320 — 测量失败时贴纸面板不再明显矮于 GIF (370),
   *  大格网格少铺 1 行留白; 测量成功时仍走 clampPanelHeight (P0-2 防侵入标题栏) */
  @Param panelHeight: number = 320;

  aboutToAppear(): void {
    // 账号切换缓存清理: AccountManager.switchTo 在数据层 (network/ 禁改) 无法接线 →
    // 面板打开时检测活跃账号变化, 清理旧账号缓存 (缓存本身已按账号隔离 key 保证不串号, 此为内存兜底)
    const accIdx = TDLibService.getInstance().getActiveIndex();
    if (lastCacheAccount >= 0 && lastCacheAccount !== accIdx) {
      panelCache.clearForAccount(lastCacheAccount);
    }
    lastCacheAccount = accIdx;
    // 贴纸数据外部变更订阅 (其他面板/跨设备 安装卸载/收藏/最近变更 → 重拉同步; 同 GifPanel :44-54 模式)
    this.updateCb = (update: Record<string, Object>): void => {
      const t = update['@type'];
      if (t === 'updateInstalledStickerSets') {
        // 已安装集变更 (安装/卸载/归档/重排; 本面板操作或外部变更均触发) → 重拉集列表
        // R6-06: 外部变更同样作废搜索缓存 (installed 标志随安装态变化, 防缓存结果按钮态反语义)
        panelCache.searchResults.clear();
        // 归档/取消归档/彻底删除均走该 update → 归档缓存作废 (切归档 tab 重新拉取; 当前即在归档 tab 则直接重拉)
        panelCache.archivedSets = null;
        this.loadSets();
        if (this.currentSet === STICKER_TAB_ARCHIVED) {
          this.loadArchived();
        }
      } else if (t === 'updateFavoriteStickers') {
        panelCache.favoriteStickers = null;   // 收藏列表已变化 → 缓存作废 (下次进收藏 tab 重新拉取)
        if (this.currentSet === STICKER_TAB_FAVORITE) {
          this.loadFavorite();
        }
      } else if (t === 'updateRecentStickers') {
        panelCache.recentStickers = null;   // 最近贴纸已变化 → 缓存作废 (重开面板重新拉取)
        if (this.currentSet === STICKER_TAB_RECENT) {
          this.loadRecent();
        }
      }
    };
    // 文档 §3.2: UI 不订 raw update 流 — 经 UpdateHub 按类型订阅 (返回取消函数, 销毁时统一退订)
    this.updateUnsubs.push(UpdateHub.get().register('updateInstalledStickerSets', this.updateCb));
    this.updateUnsubs.push(UpdateHub.get().register('updateFavoriteStickers', this.updateCb));
    this.updateUnsubs.push(UpdateHub.get().register('updateRecentStickers', this.updateCb));
    this.updateUnsubs.push(UpdateHub.get().register('updateTrendingStickerSets', this.updateCb));
    // 绑定 webm 下载完成回调 (网格项惰性读取路径, 需重载数据源才可见; 面板销毁后 dispose 使在途回调失效)
    this.webmPlayer.onPathsChange = (): void => {
      this.scheduleDsReload();   // 网格项惰性读取路径, 需重载数据源才可见
    };
    // 恢复缓存 (面板重开不重复拉取: 已安装集/最近贴纸/预览路径; 与单例 store 同引用)
    this.previewPaths = panelCache.previewPaths;
    this.previewMap = panelCache.previewMap;
    this.setThumbPaths = panelCache.setThumbPaths;
    this.setThumbMap = panelCache.setThumbMap;
    if (panelCache.sets !== null && panelCache.recentStickers !== null) {
      // 全缓存命中: 直接恢复 (零 TDLib 请求; 预下载幂等跳过已缓存路径), tab 按上次选择恢复
      this.sets = panelCache.sets;
      const restored = this.restoreLastSet();
      if (restored === STICKER_TAB_FAVORITE) {
        this.loadFavorite();   // 收藏缓存命中直接恢复, 缺失则拉取
      } else if (restored === STICKER_TAB_ARCHIVED) {
        this.loadArchived();   // 归档缓存命中直接恢复, 缺失则拉取
      } else if (restored !== STICKER_TAB_RECENT) {
        this.loadSet(restored);   // 上次为已安装贴纸集: 拉取该集内容
      } else {
        this.currentSet = STICKER_TAB_RECENT;
        this.stickers = panelCache.recentStickers;
        this.stickerDs.update(panelCache.recentStickers);
        this.preloadPreviews(panelCache.recentStickers);
      }
    } else if (panelCache.sets !== null) {
      // 集缓存命中但最近贴纸缺失 (发送后作废/上次未加载成功): 按上次 tab 补拉对应内容
      this.sets = panelCache.sets;
      const restored = this.restoreLastSet();
      if (restored === STICKER_TAB_FAVORITE) {
        this.loadFavorite();
      } else if (restored === STICKER_TAB_ARCHIVED) {
        this.loadArchived();
      } else if (restored !== STICKER_TAB_RECENT) {
        this.loadSet(restored);
      } else {
        this.loadRecent();
      }
    } else {
      // 无集缓存 (进程重启后首次打开): 首查后按上次 tab 恢复 (pendingInitialTab 在 loadSets 首查块校验)
      this.pendingInitialTab = this.savedTabOf();
      this.loadSets();
    }
    // 最近使用大 emoji 动画行: 恢复面板级缓存 + 补拉缺失动画贴纸 (面板重开不重复拉取)
    this.initBigEmojis();
  }

  // ==================== 上次 tab 持久化与恢复 (PC_27) ====================
  // 面板每次开关全量重建, 但 AppConfig 轻量偏好跨会话/进程持久 → currentSet 写入
  // sticker_last_tab, 打开时恢复并校验 (与 WallpaperPanel 选中壁纸持久化同模式)。

  /** 上次 tab 原始值 (AppConfig 轻量偏好 key sticker_last_tab; '' = 无记录) */
  private savedTabOf(): string {
    return AppConfig.getInstance().getPreference('sticker_last_tab', '') as string;
  }

  /** 校验并恢复上次 tab (特殊 tab 恒合法; 集 id 需在已安装列表 this.sets; 无效回退最近 tab) */
  private restoreLastSet(): string {
    const saved = this.savedTabOf();
    if (saved === STICKER_TAB_RECENT || saved === STICKER_TAB_FAVORITE
      || saved === STICKER_TAB_ARCHIVED) return saved;
    if (saved.length > 0 && this.sets.some((s: StickerSetInfo): boolean => s.id === saved)) return saved;
    return STICKER_TAB_RECENT;
  }

  /** 持久化当前 tab (loadSet/loadRecent/loadFavorite 切换时调用; 写失败静默) */
  private persistCurrentSet(): void {
    AppConfig.getInstance().setPreference('sticker_last_tab', this.currentSet);
  }

  /** 进入搜索模式 → 加载热门贴纸 (贴纸市场) */
  private openSearch(): void {
    // 切到搜索视图前停掉集网格 webm 播放
    this.webmPlayer.pauseAll();
    this.showSearch = true;
    this.loadTrending();
  }

  /** 加载热门贴纸 (getTrendingStickerSets tl:14468) */
  private async loadTrending(): Promise<void> {
    if (this.trendingLoading) return;
    this.trendingLoading = true;
    try {
      const res = await TDLibService.getInstance().getTrendingStickerSets(0, 20);
      if (this.disposed) return;   // 面板已销毁: 不落地
      const rawSets: Record<string, Object>[] = (res['sets'] as Record<string, Object>[]) ?? [];
      const list = parseSearchSetResults(rawSets);
      this.trendingSets = list;
    } catch (e) {
      if (this.disposed) return;
      this.trendingSets = [];
    } finally {
      if (!this.disposed) this.trendingLoading = false;
    }
  }

  // 面板销毁清理搜索防抖
  aboutToDisappear(): void {
    // 退订 UpdateHub 类型订阅 (防面板销毁后外部变更回调写已销毁组件状态)
    for (const unsub of this.updateUnsubs) {
      unsub();
    }
    this.updateUnsubs = [];
    // 面板销毁停止 webm 播放 (防切面板后后台继续渲染)
    this.webmPlayer.pauseAll();
    this.webmPlayer.dispose();
    // 过期守卫递增 + 销毁标记: 使在途加载/搜索/下载回调全部失效 (防写已销毁组件状态)
    this.disposed = true;
    this.loadSeq++;
    this.searchSeq++;
    if (this.searchTimer >= 0) {
      clearTimeout(this.searchTimer);
      this.searchTimer = -1;
    }
    if (this.dsReloadTimer >= 0) {
      clearTimeout(this.dsReloadTimer);
      this.dsReloadTimer = -1;
    }
  }

  private async loadSets(): Promise<void> {
    // 已有集列表时静默刷新 (订阅触发的重拉不清 loading, 防网格闪"加载中…"丢滚动位置; 同 GifPanel.loadGifs)
    const hasData = this.sets.length > 0;
    if (!hasData) {
      this.loading = true;
    }
    // 集列表重载 → 清空旧图标 (防卸载后残留)
    this.setThumbPaths = [];
    this.setThumbMap.clear();
    try {
      const res = await TDLibService.getInstance().getInstalledStickerSets();
      if (this.disposed) return;   // 面板已销毁: 不落地
      // 返回字段为 sets (tl:6378 stickerSets{sets}), 原 sticker_sets 读不到导致面板永远为空
      const rawSets: Record<string, Object>[] = (res['sets'] as Record<string, Object>[]) ?? [];
      const list = parseSetInfos(rawSets);
      this.commitSets(list);
      this.preloadSetThumbs(list);
      // 刷新后当前集已不在已安装列表 (外部卸载/归档) → 切到第一个集 (同 uninstallSet 处理; 用户刚切集则保留其选择)
      if (!this.userNavigated && this.currentSet.length > 0
        && this.currentSet !== STICKER_TAB_RECENT && this.currentSet !== STICKER_TAB_FAVORITE
        && this.currentSet !== STICKER_TAB_ARCHIVED
        && !list.some((s: StickerSetInfo): boolean => s.id === this.currentSet)) {
        if (list.length > 0) {
          await this.loadSet(list[0].id);
        } else {
          this.stickers = [];
          this.stickerDs.update([]);
        }
      }
      // 刷新期间用户已手动切集 → 保留其选择 (防 toggleInstall 竞态把用户选择静默重置)
      if (this.userNavigated) return;
      if (this.currentSet.length === 0) {
        // 首次进入面板: 恢复上次 tab (sticker_last_tab; 校验: 集 id 需在已安装列表, 无效回退最近 tab)
        const saved = this.pendingInitialTab;
        this.pendingInitialTab = '';
        if (saved === STICKER_TAB_FAVORITE) {
          this.currentSet = STICKER_TAB_FAVORITE;
          await this.loadFavorite();
        } else if (saved === STICKER_TAB_ARCHIVED) {
          this.currentSet = STICKER_TAB_ARCHIVED;
          await this.loadArchived();
        } else if (saved.length > 0 && saved !== STICKER_TAB_RECENT
          && list.some((s: StickerSetInfo): boolean => s.id === saved)) {
          await this.loadSet(saved);   // loadSet 内部赋值 currentSet 并持久化
        } else {
          // 无记录/无效: 最近 tab 插入为首 tab 并默认展示 (无已安装集也加载最近贴纸)
          this.currentSet = STICKER_TAB_RECENT;
          await this.loadRecent();
        }
      }
      // 安装/卸载后刷新: 保留用户当前 tab (不强制切回"最近"; 当前 tab 内容不受集变更影响)
    } catch (e) {
      if (this.disposed) return;
      panelCache.sets = null;   // 刷新失败 → 集缓存作废 (下次进入重新拉取)
      if (!hasData) {
        this.sets = [];
        if (!this.userNavigated) {
          // 集列表加载失败 → 同步清空网格 (防旧集内容与 tab 指针错位残留; 用户已切集则保留其网格)
          this.stickers = [];
          this.stickerDs.update([]);
        }
      }
      // 已有集列表时失败保留旧列表 (订阅重拉失败不清空, 同 GifPanel.loadGifs)
    } finally {
      if (this.disposed) return;
      const nav = this.userNavigated;
      this.userNavigated = false;
      if (!nav && !hasData) this.loading = false;
    }
  }

  /** 搜索输入 (400ms 防抖) */
  private onSearchInput(v: string): void {
    this.searchQuery = v;
    this.searchSeq++;   // 使在途旧搜索响应过期 (防旧结果晚到覆盖新结果)
    if (this.searchTimer >= 0) {
      clearTimeout(this.searchTimer);
    }
    const q = v.trim();
    if (q.length === 0) {
      this.searchResults = [];
      this.searchResultsDs.update([]);
      this.emojiResults = [];
      this.emojiDs.update([]);
      this.searching = false;
      return;
    }
    // 防抖期立即置 searching → 不误显"未找到"
    this.searching = true;
    this.searchTimer = setTimeout(() => {
      this.doSearch(q);
    }, 400) as number;
  }

  private async doSearch(q: string): Promise<void> {
    const seq = ++this.searchSeq;   // 过期守卫: 连续输入时旧响应不落地
    this.searching = true;
    try {
      // 搜索缓存命中: 直接落地结果 (零 TDLib 请求; 预下载幂等跳过已缓存路径, 同 loadFavorite 缓存命中模式)
      const cached = panelCache.searchResults.get(q);
      if (cached !== undefined) {
        this.searchResults = cached.searchResults;
        this.searchResultsDs.update(cached.searchResults);
        this.emojiResults = cached.emojiResults;
        this.emojiDs.update(cached.emojiResults);
        this.preloadPreviews(cached.emojiResults);
        return;
      }
      if (hasEmoji(q)) {
        // 按 emoji 搜贴纸 (getStickers → Stickers.stickers, 结构与 parseStickers 一致)
        const res = await TDLibService.getInstance().searchStickersByEmoji(q, 100);
        if (seq !== this.searchSeq) return;
        const raw: Record<string, Object>[] = (res['stickers'] as Record<string, Object>[]) ?? [];
        const list = parseStickers(raw);
        this.searchResults = [];
        this.searchResultsDs.update([]);
        this.emojiResults = list;
        this.emojiDs.update(list);
        this.preloadPreviews(list);
        this.cacheSearch(q, [], list);
      } else {
        const res = await TDLibService.getInstance().searchStickerSets(q);
        if (seq !== this.searchSeq) return;
        const rawSets: Record<string, Object>[] = (res['sets'] as Record<string, Object>[]) ?? [];
        const list = parseSearchSetResults(rawSets);
        this.searchResults = list;
        this.searchResultsDs.update(list);
        this.emojiResults = [];
        this.emojiDs.update([]);
        this.cacheSearch(q, list, []);
      }
    } catch (e) {
      if (seq !== this.searchSeq) return;
      this.searchResults = [];
      this.searchResultsDs.update([]);
      this.emojiResults = [];
      this.emojiDs.update([]);
    } finally {
      if (seq === this.searchSeq) this.searching = false;
    }
  }

  /** 搜索缓存写入: query → 结果 (上限 50, 超出删最旧; 同 panelCache.bigEmojiItems/previewMap 淘汰模式) */
  private cacheSearch(q: string, searchResults: SearchSetResult[], emojiResults: StickerItem[]): void {
    panelCache.searchResults.set(q, { searchResults: searchResults, emojiResults: emojiResults });
    if (panelCache.searchResults.size > 50) {
      const firstKey = panelCache.searchResults.keys().next();
      if (!firstKey.done) {
        panelCache.searchResults.delete(firstKey.value);
      }
    }
  }

  /** 安装/卸载贴纸包 (changeStickerSet, tl:14491) */
  private async toggleInstall(set: SearchSetResult): Promise<void> {
    // 卸载已安装贴纸包 → 先弹确认框 (红字移除按钮; 未确认不执行, 同 uninstallSet 确认模式)
    if (set.installed) {
      const res: promptAction.ShowDialogSuccessResponse = await this.getUIContext().getPromptAction().showDialog({
        title: rs('sticker_remove_pack', '移除贴纸包'),
        message: rs('sticker_remove_confirm_tpl', '确定移除「') + set.title + rs('sticker_remove_confirm_close', '」？'),
        buttons: [
          { text: rs('cancel', '取消'), color: $r('app.color.pc_text_secondary') },
          { text: rs('remove', '移除'), color: $r('app.color.pc_red') },
        ],
      });
      if (res.index !== 1) return;   // 取消/关闭 → 不执行卸载
    }
    // 变更前同步作废缓存 (防在途期间/面板销毁后残留旧集列表与旧 installed 标志; 重进面板/重搜同 query 重新拉取)
    panelCache.sets = null;
    panelCache.searchResults.clear();
    try {
      await TDLibService.getInstance().changeStickerSet(set.id, !set.installed);
      if (this.disposed) return;   // 面板已销毁: 在途响应不落地 (不再写 @State 与模块级缓存)
      const installed = !set.installed;
      // @State 整数组替换 (原地改 set.installed 不触发重渲染, 搜索结果/热门列表同步)
      const flip = (list: SearchSetResult[]): SearchSetResult[] => {
        const next: SearchSetResult[] = [];
        for (const s of list) {
          if (s.id === set.id) {
            next.push({ id: s.id, title: s.title, installed: installed, official: s.official });
          } else {
            next.push(s);
          }
        }
        return next;
      };
      this.searchResults = flip(this.searchResults);
      this.trendingSets = flip(this.trendingSets);
      this.getUIContext().getPromptAction().showToast({ message: installed ? rs('added', '已添加') : rs('removed', '已移除') });
      // 刷新已安装列表 (await 防与用户切集竞态; loadSets 内 userNavigated 守卫保留用户选择)
      this.sets = [];
      await this.loadSets();
    } catch (e) {
      if (this.disposed) return;   // 面板已销毁: 不弹提示
      this.getUIContext().getPromptAction().showToast({ message: rs('action_failed', '操作失败') });
    }
  }

  /** 长按已安装集 → 卸载 */
  private uninstallSet(item: StickerSetInfo): void {
    this.getUIContext().getPromptAction().showDialog({
      title: rs('sticker_remove_pack', '移除贴纸包'),
      message: rs('sticker_remove_confirm_tpl', '确定移除「') + item.title + rs('sticker_remove_confirm_close', '」？'),
      buttons: [
        { text: rs('cancel', '取消'), color: $r('app.color.pc_text_secondary') },
        { text: rs('remove', '移除'), color: $r('app.color.pc_red') },
      ],
    }).then(async (res: promptAction.ShowDialogSuccessResponse) => {
      if (res.index === 1) {
        try {
          await TDLibService.getInstance().changeStickerSet(item.id, false);
          this.getUIContext().getPromptAction().showToast({ message: rs('removed', '已移除') });
          this.commitSets(this.sets.filter((s: StickerSetInfo): boolean => s.id !== item.id));
          if (this.currentSet === item.id) {
            if (this.sets.length > 0) {
              this.loadSet(this.sets[0].id);
            } else {
              // 移除的是最后一个集 → 清空网格 (防残留已卸载集贴纸错显)
              this.stickers = [];
              this.stickerDs.update([]);
            }
          }
        } catch (e) {
          this.getUIContext().getPromptAction().showToast({ message: rs('action_failed', '操作失败') });
        }
      }
    });
  }

  /**
   * 归档已安装贴纸集 (archiveStickerSet tl:14473)。
   * 归档后 TDLib 自动从已安装列表移除; 归档列表在"归档" tab 展示 (loadArchived 直调
   * getArchivedStickerSets, network 无封装故直调 send)。
   */
  private async archiveSet(item: StickerSetInfo): Promise<void> {
    try {
      await TDLibService.getInstance().archiveStickerSet(item.id, true);
      if (this.disposed) return;   // 面板已销毁: 在途响应不落地 (不再写 @State 与缓存)
      this.getUIContext().getPromptAction().showToast({ message: rs('archived', '已归档') });
      // 操作后作废归档缓存重拉 (集进入归档列表 → 列表变化; updateInstalledStickerSets 订阅同样作废, 双保险)
      panelCache.archivedSets = null;
      // 刷新已安装集列表 (本地同步移除, 与 uninstallSet 同款刷新链路)
      this.commitSets(this.sets.filter((s: StickerSetInfo): boolean => s.id !== item.id));
      if (this.currentSet === item.id) {
        if (this.sets.length > 0) {
          this.loadSet(this.sets[0].id);
        } else {
          // 归档的是最后一个集 → 清空网格 (防残留已归档集贴纸错显)
          this.stickers = [];
          this.stickerDs.update([]);
        }
      }
    } catch (e) {
      if (this.disposed) return;   // 面板已销毁: 不弹提示
      this.getUIContext().getPromptAction().showToast({ message: rs('action_failed', '操作失败') });
    }
  }

  /** 取消归档 (archiveStickerSet tl:14473; 归档集回到已安装列表, TDLib 会触发 updateInstalledStickerSets 再刷已安装集) */
  private async unarchiveSet(item: StickerSetInfo): Promise<void> {
    try {
      await TDLibService.getInstance().archiveStickerSet(item.id, false);
      if (this.disposed) return;   // 面板已销毁: 在途响应不落地 (不再写 @State 与缓存)
      this.getUIContext().getPromptAction().showToast({ message: rs('unarchived', '已取消归档') });
      // 操作后作废归档缓存重拉 (集回已安装列表 → 归档列表变化; updateInstalledStickerSets 订阅同样作废, 双保险)
      panelCache.archivedSets = null;
      await this.loadArchived();
    } catch (e) {
      if (this.disposed) return;   // 面板已销毁: 不弹提示
      this.getUIContext().getPromptAction().showToast({ message: rs('action_failed', '操作失败') });
    }
  }

  /** 彻底删除已归档贴纸集 (changeStickerSet is_installed=false + is_archived=false → 卸载即永久删除, tl:14491)
   *  踩坑: 不能传 is_archived=true — TDLib 内部归档集 is_installed_ 恒为 true (is_archived 强制,
   *  StickersManager.cpp:5152-5154), 参数与当前状态一致命中 no-op 分支 (:5156-5158) 弹「已删除」实际没删。 */
  private async deleteArchivedSet(item: StickerSetInfo): Promise<void> {
    // 永久删除不可恢复 → 先弹确认框 (红字删除按钮; 未确认不执行, 同 uninstallSet 确认模式)
    const res: promptAction.ShowDialogSuccessResponse = await this.getUIContext().getPromptAction().showDialog({
      title: rs('sticker_delete_set', '删除贴纸集'),
      message: rs('sticker_delete_confirm_tpl', '确定彻底删除「') + item.title + rs('sticker_delete_confirm_suffix', '」？删除后不可恢复。'),
      buttons: [
        { text: rs('cancel', '取消'), color: $r('app.color.pc_text_secondary') },
        { text: rs('delete', '删除'), color: $r('app.color.pc_red') },
      ],
    });
    if (res.index !== 1) return;   // 取消/关闭 → 不执行删除
    try {
      // 卸载语义 (is_installed=false, is_archived=false): TDLib 对已归档集 (内部 is_installed_=true) 走
      // UninstallStickerSetQuery 即永久删除 (StickersManager.cpp:5165-5169); (false,true) 命中 no-op 不删
      await TDLibService.getInstance().changeStickerSet(item.id, false, false);
      if (this.disposed) return;   // 面板已销毁: 在途响应不落地 (不再写 @State 与缓存)
      this.getUIContext().getPromptAction().showToast({ message: rs('deleted', '已删除') });
      // 操作后作废归档缓存重拉 (删除 → 归档列表变化; updateInstalledStickerSets 订阅同样作废, 双保险)
      panelCache.archivedSets = null;
      await this.loadArchived();
    } catch (e) {
      if (this.disposed) return;   // 面板已销毁: 不弹提示
      this.getUIContext().getPromptAction().showToast({ message: rs('action_failed', '操作失败') });
    }
  }

  /** 上移/下移已安装贴纸集 (reorderInstalledStickerSets tl:14476; 边界守卫, 成功本地同步顺序) */
  private async moveSet(item: StickerSetInfo, delta: number): Promise<void> {
    const idx = this.sets.findIndex((s: StickerSetInfo): boolean => s.id === item.id);
    if (idx < 0) return;
    const target = idx + delta;
    if (target < 0 || target >= this.sets.length) return;
    // 组新顺序数组 (与服务端同序, is_archived 缺省 false → 未归档集重排)
    const ids: string[] = this.sets.map((s: StickerSetInfo): string => s.id);
    const tmp = ids[idx];
    ids[idx] = ids[target];
    ids[target] = tmp;
    // 本地同步重排 (成功即与 TDLib 顺序一致, 无需整表重载)
    const next: StickerSetInfo[] = this.sets.slice();
    const it = next[idx];
    next[idx] = next[target];
    next[target] = it;
    try {
      await TDLibService.getInstance().reorderInstalledStickerSets(ids);
      this.commitSets(next);
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: rs('action_failed', '操作失败') });
    }
  }

  private async loadSet(setId: string): Promise<void> {
    const seq = ++this.loadSeq;   // 过期守卫: 快速切集时旧响应不落地
    this.currentSet = setId;
    this.persistCurrentSet();   // 上次 tab 持久化 (sticker_last_tab, 面板重开恢复)
    // 切集先停旧网格 webm 播放
    this.webmPlayer.pauseAll();
    this.loading = true;   // 切集加载中统一走 loading 态 (防网格闪空态)
    this.stickers = [];
    this.stickerDs.update([]);   // 懒加载数据源同步
    try {
      const res = await TDLibService.getInstance().getStickerSet(setId);
      if (seq !== this.loadSeq) return;   // 已切走/面板销毁: 旧集数据不落地
      const raw: Record<string, Object>[] = (res['stickers'] as Record<string, Object>[]) ?? [];
      const list = parseStickers(raw);
      this.stickers = list;
      this.stickerDs.update(list);   // 懒加载数据源同步
      this.preloadPreviews(list);
    } catch (e) {
      if (seq !== this.loadSeq) return;
      this.stickers = [];
      this.stickerDs.update([]);
    } finally {
      if (seq === this.loadSeq) this.loading = false;
    }
  }

  /** 最近使用贴纸 (getRecentStickers → Stickers.stickers) */
  private async loadRecent(): Promise<void> {
    const seq = ++this.loadSeq;   // 过期守卫: 快速切 tab 时旧响应不落地
    // 已有数据时静默刷新 (订阅触发的重拉不清 loading/不清网格, 防闪"加载中…"丢滚动位置; 同 GifPanel.loadGifs)
    const hasData = this.currentSet === STICKER_TAB_RECENT && this.stickers.length > 0;
    this.currentSet = STICKER_TAB_RECENT;
    this.persistCurrentSet();   // 上次 tab 持久化 (sticker_last_tab, 面板重开恢复)
    // 切 tab 先停旧网格 webm 播放
    this.webmPlayer.pauseAll();
    // 切回最近 tab: 补拉大 emoji 行缺失项 (fetching 守卫防重复)
    this.ensureBigEmojis();
    if (!hasData) {
      this.loading = true;   // 切 tab 加载中统一走 loading 态 (防网格闪空态)
      this.stickers = [];
      this.stickerDs.update([]);
    }
    try {
      const res = await TDLibService.getInstance().getRecentStickers();
      if (seq !== this.loadSeq) return;   // 已切走/面板销毁: 旧响应不落地
      const raw: Record<string, Object>[] = (res['stickers'] as Record<string, Object>[]) ?? [];
      const list = parseStickers(raw);
      this.stickers = list;
      this.stickerDs.update(list);
      panelCache.recentStickers = list;   // 面板级缓存 (重进面板跳过本次拉取; 发送后作废)
      this.preloadPreviews(list);
    } catch (e) {
      if (seq !== this.loadSeq) return;
      if (!hasData) {
        this.stickers = [];
        this.stickerDs.update([]);
      }
      // 已有数据时失败保留旧列表 (订阅重拉失败不清空)
    } finally {
      if (seq === this.loadSeq && !hasData) this.loading = false;
    }
  }

  /** 收藏贴纸 (getFavoriteStickers → Stickers.stickers, 同步收藏 id 集合; 缓存命中直接恢复) */
  private async loadFavorite(): Promise<void> {
    const seq = ++this.loadSeq;   // 过期守卫: 快速切 tab 时旧响应不落地
    // 已有数据时静默刷新 (订阅触发的重拉不清 loading/不清网格, 防闪"加载中…"丢滚动位置; 同 GifPanel.loadGifs)
    const hasData = this.currentSet === STICKER_TAB_FAVORITE && this.stickers.length > 0;
    this.currentSet = STICKER_TAB_FAVORITE;
    this.persistCurrentSet();   // 上次 tab 持久化 (sticker_last_tab, 面板重开恢复)
    // 切 tab 先停旧网格 webm 播放
    this.webmPlayer.pauseAll();
    if (panelCache.favoriteStickers !== null) {
      // 缓存命中: 直接恢复 (零 TDLib 请求; 预下载幂等跳过已缓存路径)
      const list = panelCache.favoriteStickers;
      this.favoriteIds = list.map((i: StickerItem): string => i.id);
      this.stickers = list;
      this.stickerDs.update(list);
      this.preloadPreviews(list);
      // R5-09: 命中分支已 ++loadSeq 使在途 loadSet/loadSets 的 finally 失效 → 手动复位 loading,
      // 防"加载中…"永久卡死 (仅当仍是本次加载的 loading 才清)
      if (seq === this.loadSeq) {
        this.loading = false;
      }
      return;
    }
    if (!hasData) {
      this.loading = true;   // 切 tab 加载中统一走 loading 态 (防网格闪空态)
      this.stickers = [];
      this.stickerDs.update([]);
    }
    try {
      const res = await TDLibService.getInstance().getFavoriteStickers();
      if (seq !== this.loadSeq) return;   // 已切走/面板销毁: 旧响应不落地
      const raw: Record<string, Object>[] = (res['stickers'] as Record<string, Object>[]) ?? [];
      const list = parseStickers(raw);
      this.favoriteIds = list.map((i: StickerItem): string => i.id);
      this.stickers = list;
      this.stickerDs.update(list);
      panelCache.favoriteStickers = list;   // 面板级缓存 (重进面板切收藏 tab 跳过拉取; 收藏变更后作废)
      this.preloadPreviews(list);
    } catch (e) {
      if (seq !== this.loadSeq) return;
      if (!hasData) {
        this.stickers = [];
        this.stickerDs.update([]);
      }
      // 已有数据时失败保留旧列表 (订阅重拉失败不清空)
    } finally {
      if (seq === this.loadSeq && !hasData) this.loading = false;
    }
  }

  /** 已归档贴纸集 (getArchivedStickerSets tl:14477; network 无封装/禁改故直调 send; 缓存命中直接恢复) */
  private async loadArchived(): Promise<void> {
    const seq = ++this.loadSeq;   // 过期守卫: 快速切 tab 时旧响应不落地
    // 已有数据时静默刷新 (订阅触发的重拉不清 loading/不清列表, 防闪"加载中…"丢滚动位置; 同 GifPanel.loadGifs)
    const hasData = this.currentSet === STICKER_TAB_ARCHIVED && this.archivedSets.length > 0;
    this.currentSet = STICKER_TAB_ARCHIVED;
    this.persistCurrentSet();   // 上次 tab 持久化 (sticker_last_tab, 面板重开恢复)
    // 切 tab 先停旧网格 webm 播放
    this.webmPlayer.pauseAll();
    if (panelCache.archivedSets !== null) {
      // 缓存命中: 直接恢复 (零 TDLib 请求; 同 loadFavorite 缓存命中模式)
      this.archivedSets = panelCache.archivedSets;
      this.archivedDs.update(panelCache.archivedSets);
      // R5-09: 命中分支已 ++loadSeq 使在途 loadSet/loadSets 的 finally 失效 → 手动复位 loading,
      // 防"加载中…"永久卡死 (仅当仍是本次加载的 loading 才清)
      if (seq === this.loadSeq) {
        this.loading = false;
      }
      return;
    }
    if (!hasData) {
      this.loading = true;   // 切 tab 加载中统一走 loading 态 (防网格闪空态)
    }
    try {
      // R53 Y02b: 收敛至 TDLibService.getArchivedStickerSets (stickerTypeRegular + offset/limit
      // 分页, 本次拉满 100; 载荷构造收口 network 层)
      const res = await TDLibService.getInstance().getArchivedStickerSets(0, 100);
      if (seq !== this.loadSeq) return;   // 已切走/面板销毁: 旧响应不落地
      const list = parseArchivedSets(res);
      this.archivedSets = list;
      this.archivedDs.update(list);
      panelCache.archivedSets = list;   // 面板级缓存 (重进面板切归档 tab 跳过拉取; 归档/取消归档/删除后作废)
    } catch (e) {
      if (seq !== this.loadSeq) return;
      if (!hasData) {
        this.archivedSets = [];
        this.archivedDs.update([]);
      }
      // 已有数据时失败保留旧列表 (订阅重拉失败不清空)
    } finally {
      if (seq === this.loadSeq && !hasData) this.loading = false;
    }
  }

  /** 该贴纸是否已在收藏夹 (按 sticker id) */
  private isFavorite(item: StickerItem): boolean {
    return this.favoriteIds.includes(item.id);
  }

  /** 当前收藏数 (33-1 上限对比): 本地收藏集合已加载直接用; 未加载 (未进过收藏 tab) 按需拉取计数;
   *  拉取失败返回 -1 (计数未知 → 不拦截收藏, 服务端仍校验) */
  private async favoriteCount(): Promise<number> {
    if (this.favoriteIds.length > 0) return this.favoriteIds.length;
    try {
      const res = await TDLibService.getInstance().getFavoriteStickers();
      const raw: Record<string, Object>[] = (res['stickers'] as Record<string, Object>[]) ?? [];
      return raw.length;
    } catch (e) {
      return -1;
    }
  }

  /** 收藏/取消收藏 (长按/右键贴纸项) */
  private async toggleFavorite(item: StickerItem): Promise<void> {
    const tdl = TDLibService.getInstance();
    // 变更前同步作废收藏缓存 (防在途期间/面板销毁后残留旧收藏列表; 下次进收藏 tab 重新拉取)
    panelCache.favoriteStickers = null;
    try {
      if (this.isFavorite(item)) {
        await tdl.removeFavoriteSticker(item.fileId);
        if (this.disposed) return;   // 面板已销毁: 在途响应不落地 (不再写 @State 与模块级缓存)
        this.favoriteIds = this.favoriteIds.filter((id: string): boolean => id !== item.id);
        // 收藏 tab 内取消 → 立即从网格移除
        if (this.currentSet === STICKER_TAB_FAVORITE) {
          this.stickers = this.stickers.filter((s: StickerItem): boolean => s.id !== item.id);
          this.stickerDs.update(this.stickers);
        }
        this.getUIContext().getPromptAction().showToast({ message: rs('gif_unfavorited', '已取消收藏') });
      } else {
        // R49 F45 (33-1): 收藏超限 → getPremiumLimit 数值对比弹窗 (免费 N / Premium M
        // 两档 + 升级引导); 未超限 (或计数未知) 才发起收藏
        const favCount: number = await this.favoriteCount();
        if (favCount >= 0 && await tryShowPremiumLimitDialog(this.getUIContext(),
          'premiumLimitTypeFavoriteStickerCount', rs('sticker_favorites', '收藏贴纸'), favCount)) {
          return;   // 已达上限: 中止收藏
        }
        await tdl.addFavoriteSticker(item.fileId);
        if (this.disposed) return;   // 面板已销毁: 在途响应不落地 (不再写 @State 与模块级缓存)
        this.favoriteIds = this.favoriteIds.concat([item.id]);
        this.getUIContext().getPromptAction().showToast({ message: rs('favorited', '已收藏') });
      }
    } catch (e) {
      if (this.disposed) return;   // 面板已销毁: 不弹提示
      this.getUIContext().getPromptAction().showToast({ message: rs('action_failed', '操作失败') });
    }
  }

  /** 复制贴纸到系统剪贴板
   *  - webp: 读本地文件 → PixelMap → pasteboard (与 MediaViewer.copyImage 同链路)
   *  - webm: 本体动画非图像格式, 降级复制缩略图 (thumbFileId, 与 webp 同链路; 无缩略图 → 原提示)
   *  - tgs: liblottie.so 渲染第 0 帧 RGBA → PixelMap → pasteboard (需真机验证)
   *  复制进行中防连点重复触发 (copyingSticker 标志) */
  private async copySticker(item: StickerItem): Promise<void> {
    if (this.copyingSticker) return;   // 复制进行中: 防连点重复触发
    this.copyingSticker = true;
    try {
      if (item.format === 'tgs') {
        await this.copyTgsFrame(item);
      } else if (item.format === 'webm') {
        if (item.thumbFileId === 0) {
          // 无缩略图可降级 → 保留原提示 (动画贴纸本体非图像格式, createImageSource 无法解码)
          this.getUIContext().getPromptAction().showToast({ message: rs('sticker_animated_copy_unsupported', '动画贴纸暂不支持复制') });
          return;
        }
        await this.copyStaticImage(item, item.thumbFileId);
      } else {
        await this.copyStaticImage(item, item.fileId);
      }
    } finally {
      this.copyingSticker = false;
    }
  }

  /** 静态图复制链路 (webp 本体 / webm 缩略图共用; 预览未就绪 → 现场下载, MediaStore 已缓存时同步返回) */
  private async copyStaticImage(item: StickerItem, fileId: number): Promise<void> {
    let path: string = this.previewOf(item.id);
    if (path.length === 0) {
      try {
        path = await MediaStore.getInstance().download(fileId, 2);
      } catch (e) {
        path = '';
      }
    }
    if (path.length === 0) {
      this.getUIContext().getPromptAction().showToast({ message: rs('copy_failed', '复制失败') });
      return;
    }
    try {
      // 经平台层 ImageUtil 全尺寸解码 PixelMap (剪贴板复制用; ImageSource 由 ImageUtil 内部
      // release, PixelMap 移交系统剪贴板持有, 应用不释放 — 与 MediaViewer.copyImage 同款)
      const pm = await ImageUtil.get().createPixelMapForCopy(path);
      if (pm === undefined) {
        this.getUIContext().getPromptAction().showToast({ message: rs('copy_failed', '复制失败') });
        return;
      }
      // MIMETYPE_PIXELMAP (官方语义): 剪贴板像素图记录; setData 后 PixelMap 由系统剪贴板持有
      const data = pasteboard.createData(pasteboard.MIMETYPE_PIXELMAP, pm);
      await pasteboard.getSystemPasteboard().setData(data);
      this.getUIContext().getPromptAction().showToast({ message: rs('sticker_copied', '已复制贴纸') });
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: rs('copy_failed', '复制失败') });
    }
  }

  /** tgs 动画复制: rlottie 渲染第 0 帧 → RGBA PixelMap → 剪贴板 (liblottie.so 直调, 同 StickerAnimView 渲染链路) */
  private async copyTgsFrame(item: StickerItem): Promise<void> {
    let path: string = '';
    try {
      path = await MediaStore.getInstance().download(item.fileId, 2);
    } catch (e) {
      path = '';
    }
    if (path.length === 0) {
      this.getUIContext().getPromptAction().showToast({ message: rs('copy_failed', '复制失败') });
      return;
    }
    let handle: number = -1;
    try {
      handle = lottie.loadFromPath(path) as number;
      // native 契约: LoadFromPath 失败返回 null (非 -1) → 统一按 <= 0 判定 (null 参与比较视为 0; 失败路径下游 !buf 同样兜底)
      if (handle <= 0) {
        this.getUIContext().getPromptAction().showToast({ message: rs('copy_failed', '复制失败') });
        return;
      }
      // 渲染尺寸: 保持原始比例, 上限 256 (与 StickerAnimView.startTgs 同款缩放)
      const w: number = item.width > 0 ? item.width : 512;
      const h: number = item.height > 0 ? item.height : 512;
      const scale = Math.min(1, 256 / Math.max(w, h));
      const renderW = Math.max(64, Math.round(w * scale));
      const renderH = Math.max(64, Math.round(h * scale));
      const buf = lottie.renderFrame(handle, 0, renderW, renderH) as ArrayBuffer;
      if (!buf || buf.byteLength === 0) {
        this.getUIContext().getPromptAction().showToast({ message: rs('copy_failed', '复制失败') });
        return;
      }
      // 经平台层 ImageUtil 由 RGBA buffer 同步构造 PixelMap (非文件解码, 尺寸/像素格式由 opts
      // 指定); 帧尺寸已限 256, 控复制场景内存。createPixelMapSync 同步 — 贴纸帧小, 主线程阻塞
      // 可接受 (大图应走异步); 帧 PixelMap 所有权移交系统剪贴板, 不手动释放
      const pm = ImageUtil.get().createPixelMapFromBuffer(buf, {
        size: { width: renderW, height: renderH },
        pixelFormat: ImageUtil.FORMAT_RGBA_8888,
      });
      const data = pasteboard.createData(pasteboard.MIMETYPE_PIXELMAP, pm);
      await pasteboard.getSystemPasteboard().setData(data);
      this.getUIContext().getPromptAction().showToast({ message: rs('sticker_copied', '已复制贴纸') });
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: rs('copy_failed', '复制失败') });
    } finally {
      // 帧 PixelMap 由系统剪贴板持有, 不手动释放; 仅释放 rlottie native 句柄 (防句柄泄漏)
      if (handle >= 0) {
        try {
          lottie.release(handle);
        } catch (e) {
          // 释放失败忽略
        }
      }
    }
  }

  /** 打开贴纸所属贴纸集 (set_id 有效 → 复用 switchSet 定位; 搜索模式先退出; 未知/空 → 提示) */
  private openStickerSet(item: StickerItem): void {
    const setId = item.setId;
    if (setId.length === 0 || setId === '0') {
      this.getUIContext().getPromptAction().showToast({ message: rs('sticker_set_not_found', '未找到所属贴纸集') });
      return;
    }
    if (this.showSearch) {
      // 搜索模式下打开贴纸集 → 先退出搜索视图再切集 (与搜索返回键同款清理)
      this.closeSearch();
    }
    if (setId === this.currentSet) return;
    this.switchSet(setId);
  }

  /** 退出搜索模式 (返回键/打开贴纸集共用; 先停 emoji 结果网格 webm 播放) */
  private closeSearch(): void {
    this.webmPlayer.pauseAll();
    this.showSearch = false;
    this.searchResults = [];
    this.searchQuery = '';
    this.emojiResults = [];
    this.emojiDs.update([]);
  }

  // ==================== 最近使用大 emoji 动画行 ====================
  // 最近使用 tab 顶部横滚行: 每个最近使用 emoji 用既有 getStickers 封装
  // (TDLibService.searchStickersByEmoji → getStickers tl:14431) 拉动画贴纸,
  // tgs → StickerAnimView 动画, webp/webm → 预览图, 未就绪/无匹配 → 静态文本兜底。
  // 纯显示层, 不发请求以外的任何副作用。

  /** 面板打开: 恢复模块级缓存构建行状态, 缺失项异步拉取 (预览路径经既有 previewMap 缓存恢复) */
  private initBigEmojis(): void {
    const recent = AppConfig.getInstance().recentEmojis.slice(0, 12);
    const cells: BigEmojiCell[] = [];
    for (const e of recent) {
      const cached = panelCache.bigEmojiItems.get(e);
      if (cached !== undefined) {
        this.bigEmojiItems.set(e, cached);
      }
      cells.push(this.cellOf(e, cached));
    }
    this.bigEmojiCells = cells;
    this.ensureBigEmojis();
  }

  /** emoji 的渲染状态 (贴纸已拉取 → 动画/图片; 否则静态文本) */
  private cellOf(e: string, item: StickerItem | undefined): BigEmojiCell {
    if (item === undefined) {
      return { emoji: e, id: '', format: '', fileId: 0, width: 0, height: 0 };
    }
    return { emoji: e, id: item.id, format: item.format, fileId: item.fileId, width: item.width, height: item.height };
  }

  /** 补拉缺失 emoji 的动画贴纸 (fetching 守卫防重复; 失败静默保持静态兜底) */
  private ensureBigEmojis(): void {
    const recent = AppConfig.getInstance().recentEmojis.slice(0, 12);
    for (const e of recent) {
      if (this.bigEmojiItems.has(e)) continue;
      this.fetchBigEmoji(e);
    }
  }

  /** 单 emoji 拉取: searchStickersByEmoji (getStickers 封装) → 首个贴纸, 动画格式优先 */
  private async fetchBigEmoji(e: string): Promise<void> {
    if (this.bigEmojiFetching.has(e)) return;
    this.bigEmojiFetching.add(e);
    try {
      const res = await TDLibService.getInstance().searchStickersByEmoji(e, 3);
      if (this.disposed) return;   // 面板已销毁: 不落地
      const raw: Record<string, Object>[] = (res['stickers'] as Record<string, Object>[]) ?? [];
      const list = parseStickers(raw);
      if (list.length === 0) return;   // 无匹配贴纸: 保留静态兜底
      // 动画贴纸优先 (tgs/webm), 避免命中静态 webp 占位
      let item = list[0];
      for (const it of list) {
        if (it.format === 'tgs' || it.format === 'webm') {
          item = it;
          break;
        }
      }
      this.bigEmojiItems.set(e, item);
      panelCache.bigEmojiItems.set(e, item);
      if (panelCache.bigEmojiItems.size > 100) {
        const firstKey = panelCache.bigEmojiItems.keys().next();
        if (!firstKey.done) {
          panelCache.bigEmojiItems.delete(firstKey.value);
        }
      }
      // 非 tgs: 走既有预览下载链路 (webp 本体 / webm 缩略图, 幂等)
      if (item.format !== 'tgs') {
        this.preloadPreviews([item]);
      }
      this.refreshBigEmojiCells();
    } catch (err) {
      // 拉取失败: 保留静态文本兜底
    } finally {
      this.bigEmojiFetching.delete(e);
    }
  }

  /** 行状态整体赋值 (触发重渲染; 与 TGEmojiLoader onPathsChange 同款"整体赋值"刷新模式) */
  private refreshBigEmojiCells(): void {
    const next: BigEmojiCell[] = [];
    for (const c of this.bigEmojiCells) {
      const item = this.bigEmojiItems.get(c.emoji);
      next.push(item !== undefined ? this.cellOf(c.emoji, item) : c);
    }
    this.bigEmojiCells = next;
  }

  /** 预下载静态贴纸预览 (tgs 跳过; webp 下本体, webm 下缩略图; 失败静默) */
  private preloadPreviews(list: StickerItem[]): void {
    for (const item of list) {
      if (item.format === 'tgs') continue;
      if (this.previewMap.has(item.id)) continue;   // 幂等: 已缓存不重复下载/整表重建
      const fid = item.format === 'webm' ? item.thumbFileId : item.fileId;
      if (fid <= 0) continue;
      MediaStore.getInstance().download(fid, 3).then((p: string) => {
        if (this.disposed) return;   // 面板已销毁: 不再写状态
        if (p.length > 0) {
          // Map 索引同步 (上限 500; 淘汰时数组同步剔除, 防失效条目累积)
          if (this.previewMap.size >= 500) {
            const firstKey = this.previewMap.keys().next();
            if (!firstKey.done) {
              this.previewMap.delete(firstKey.value);
              this.commitPreviewPaths(this.previewPaths.filter((pp: PreviewPath) => pp.id !== firstKey.value));
            }
          }
          const next: PreviewPath[] = this.previewPaths.filter((pp: PreviewPath) => pp.id !== item.id);
          next.push({ id: item.id, path: p });
          this.previewMap.set(item.id, p);
          this.commitPreviewPaths(next);
          this.scheduleDsReload();   // 路径就绪 → 节流重载数据源 (网格项惰性读路径才可见)
        }
      }).catch(() => {});
    }
  }

  private previewOf(id: string): string {
    const p = this.previewMap.get(id);   // Map O(1)
    return p !== undefined ? p : '';
  }

  // ==================== 面板级缓存与网格刷新 ====================

  /** sets 写入辅助: @State 与面板级缓存同步 (整表重载/卸载/归档/重排共用) */
  private commitSets(list: StickerSetInfo[]): void {
    this.sets = list;
    panelCache.sets = list;
  }

  /** 预览路径写入辅助: @State 与面板级缓存同步 (共享引用在重进面板时恢复) */
  private commitPreviewPaths(next: PreviewPath[]): void {
    this.previewPaths = next;
    panelCache.previewPaths = next;
  }

  /** 集图标路径写入辅助: 同上 */
  private commitSetThumbPaths(next: PreviewPath[]): void {
    this.setThumbPaths = next;
    panelCache.setThumbPaths = next;
  }

  /** 预览/webm 路径到达 → 节流合并重载数据源 (LazyForEach 网格项惰性读取路径,
   *  @State 变化不刷新项; 120ms 窗口内多次下载完成合并为一次 onDataReloaded, 防逐条抖动) */
  private scheduleDsReload(): void {
    if (this.dsReloadTimer >= 0) return;
    this.dsReloadTimer = setTimeout(() => {
      this.dsReloadTimer = -1;
      if (this.disposed) return;
      this.stickerDs.update(this.stickers);
      this.emojiDs.update(this.emojiResults);
    }, 120) as number;
  }

  /** 点击贴纸发送 (透传父级; 发送后最近贴纸已变化 → 作废最近缓存, 重开面板重新拉取) */
  private sendSticker(item: StickerItem): void {
    panelCache.recentStickers = null;
    this.onSend(item);
  }

  // ==================== 已安装集图标条 ====================

  /** 预下载已安装集 tab 图标 (set.thumbnail; 失败静默留占位) */
  private preloadSetThumbs(list: StickerSetInfo[]): void {
    for (const set of list) {
      if (set.thumbFileId <= 0 || this.setThumbMap.has(set.id)) continue;
      MediaStore.getInstance().download(set.thumbFileId, 3).then((p: string) => {
        if (this.disposed) return;   // 面板已销毁: 不再写状态
        if (p.length > 0) {
          const next: PreviewPath[] = this.setThumbPaths.filter((pp: PreviewPath) => pp.id !== set.id);
          next.push({ id: set.id, path: p });
          this.setThumbMap.set(set.id, p);
          this.commitSetThumbPaths(next);
        }
      }).catch(() => {});
    }
  }

  private setThumbOf(id: string): string {
    const p = this.setThumbMap.get(id);
    return p !== undefined ? p : '';
  }

  private switchSet(id: string): void {
    if (id === this.currentSet) return;
    this.userNavigated = true;   // 用户主动切集 → loadSets 刷新不重置其选择
    // 固定 tab (最近/收藏/归档) 走独立加载, 其余为贴纸集
    if (id === STICKER_TAB_RECENT) {
      this.loadRecent();
    } else if (id === STICKER_TAB_FAVORITE) {
      this.loadFavorite();
    } else if (id === STICKER_TAB_ARCHIVED) {
      this.loadArchived();
    } else {
      this.loadSet(id);
    }
  }

  /** 归档 tab 行: 集标题 + 取消归档/彻底删除 (操作后作废缓存重拉, 见 unarchiveSet/deleteArchivedSet) */
  @Builder
  archivedSetRow(set: StickerSetInfo) {
    Row() {
      // 集图标占位 (归档集缩略图未预载, 与 StickerSetTabs.setIconTab 占位同款)
      Row() {
        SymbolGlyph(SYM_STORAGE)
          .fontSize(13)
          .fontColor([$r('app.color.pc_text_secondary')])
      }
      .width(30)
      .height(30)
      .borderRadius(8)
      .backgroundColor($r('app.color.pc_hover'))
      .justifyContent(FlexAlign.Center)
      Text(set.title)
        .fontSize(13)
        .fontColor($r('app.color.pc_text'))
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .margin({ left: 10 })
        .layoutWeight(1)
      Text(rs('unarchive', '取消归档'))
        .fontSize(12)
        .fontColor($r('app.color.pc_accent'))
        .padding({ left: 10, right: 10, top: 5, bottom: 5 })
        .borderRadius(10)
        .backgroundColor($r('app.color.pc_hover'))
        .onClick(() => {
          this.unarchiveSet(set);
        })
      Text(rs('delete', '删除'))
        .fontSize(12)
        .fontColor($r('app.color.pc_red'))
        .padding({ left: 10, right: 10, top: 5, bottom: 5 })
        .borderRadius(10)
        .backgroundColor($r('app.color.pc_hover'))
        .margin({ left: 6 })
        .onClick(() => {
          this.deleteArchivedSet(set);
        })
    }
    .width('100%')
    .padding({ left: 12, right: 12, top: 7, bottom: 7 })
    .alignItems(VerticalAlign.Center)
  }

  build() {
    Column() {
      if (this.showSearch) {
        // ===== 贴纸包搜索模式 =====
        StickerSearchSection({
          searchQuery: this.searchQuery,
          searching: this.searching,
          trendingLoading: this.trendingLoading,
          trendingSets: this.trendingSets,
          searchResults: this.searchResults,
          searchResultsDs: this.searchResultsDs,
          emojiResults: this.emojiResults,
          emojiDs: this.emojiDs,
          webmPlayer: this.webmPlayer,
          previewOf: (id: string): string => this.previewOf(id),
          isFavorite: (item: StickerItem): boolean => this.isFavorite(item),
          onSearchInput: (v: string): void => { this.onSearchInput(v); },
          onBack: (): void => { this.closeSearch(); },
          onToggleInstall: (set: SearchSetResult): void => { this.toggleInstall(set); },
          onSend: (item: StickerItem): void => { this.sendSticker(item); },
          onToggleFavorite: (item: StickerItem): void => { this.toggleFavorite(item); },
          onCopySticker: (item: StickerItem): void => { this.copySticker(item); },
          onOpenSet: (item: StickerItem): void => { this.openStickerSet(item); },
        })
        // 热门贴纸市场手动刷新 (仅空关键词市场态显示: 列表/失败空态均可点击重新拉取 trendingSets,
        // 加载中隐藏; 悬浮于"🔥 热门"标题行右端 — position 相对面板容器绝对定位, 不占布局不遮列表项;
        // y=38 与 StickerSearchSection 搜索行高 (padding top 6 + TextInput 32) 耦合, 布局调整需同步)
        if (this.searchQuery.trim().length === 0 && !this.trendingLoading) {
          Row() {
            SymbolGlyph(SYM_REFRESH)
              .fontSize(13)
              .fontColor([$r('app.color.pc_text_secondary')])
          }
          .width(26)
          .height(26)
          .borderRadius(13)
          .backgroundColor($r('app.color.pc_hover'))
          .justifyContent(FlexAlign.Center)
          .position({ x: 'calc(100% - 38vp)', y: 38 })
          .onClick(() => {
            this.loadTrending();
          })
          .accessibilityText(rs('sticker_refresh_trending', '刷新热门贴纸'))
        }
      } else {
        // 集合 tab (固定 tab 最近/收藏 + 已安装集图标条)
        StickerSetTabs({
          sets: this.sets,
          currentSet: this.currentSet,
          thumbOf: (id: string): string => this.setThumbOf(id),
          onSwitchSet: (id: string): void => { this.switchSet(id); },
          onAddSet: (): void => { this.openSearch(); },
          onArchive: (item: StickerSetInfo): void => { this.archiveSet(item); },
          onMove: (item: StickerSetInfo, delta: number): void => { this.moveSet(item, delta); },
          onUninstall: (item: StickerSetInfo): void => { this.uninstallSet(item); },
        })

        // 最近使用 tab: 顶部最近使用大 emoji 动画行 (searchStickersByEmoji 拉取动画贴纸;
        // tgs → StickerAnimView 动画, webp/webm → 预览图, 未就绪/无匹配 → 静态文本兜底)
        if (this.currentSet === STICKER_TAB_RECENT && this.bigEmojiCells.length > 0) {
          Scroll() {
            Row({ space: 6 }) {
              ForEach(this.bigEmojiCells, (b: BigEmojiCell) => {
                Column() {
                  if (b.format === 'tgs' && b.fileId > 0) {
                    StickerAnimView({
                      fileId: b.fileId,
                      mediaWidth: b.width,
                      mediaHeight: b.height,
                      displaySize: 40,
                    })
                  } else if (b.format.length > 0 && this.previewOf(b.id).length > 0) {
                    Image(toFileUri(this.previewOf(b.id)))
                      .width(40)
                      .height(40)
                      // sourceSize: 官方语义 — 解码分辨率上限, 内存按解码尺寸计; 大表情预览按显示 2x 解码
                      .sourceSize({ width: 80, height: 80 })
                      .objectFit(ImageFit.Contain)
                  } else {
                    Text(b.emoji)
                      .fontSize(24)
                      .width(40)
                      .height(40)
                      .textAlign(TextAlign.Center)
                  }
                }
                .width(40)
                .height(40)
                .borderRadius(8)
                .justifyContent(FlexAlign.Center)
                .onClick(() => {
                  // 贴纸已就绪 → 与网格同款发送链路; 静态兜底未就绪 → 无操作
                  const it = this.bigEmojiItems.get(b.emoji);
                  if (it !== undefined) {
                    this.sendSticker(it);
                  }
                })
              }, (b: BigEmojiCell) => b.emoji)
            }
            .height(40)
          }
          .scrollable(ScrollDirection.Horizontal)
          .scrollBar(BarState.Off)
          .width('100%')
          .height(52)
          .padding({ left: 8, right: 8, top: 6, bottom: 6 })
        }

        // 贴纸 grid (LazyForEach 懒加载, 原全量 ForEach 导致 100+ tgs 同屏并发渲染)
        if (this.loading) {
          // 加载中 → 骨架屏 (灰块行占位, 与贴纸 grid 同 4 列布局; 替代空白/文字防闪烁)
          Grid() {
            ForEach(SKELETON_CELLS, (idx: number) => {
              GridItem() {
                // R11-01: 与真实贴纸项 (StickerGrid) 同款自适应 — 100% 随格宽收缩
                // (消息栏最窄 260vp 格宽 ~58vp 不溢出), constraintSize maxWidth 72 保
                // 正常宽度下与贴纸项同宽 (原固定 72 窄窗溢出 / 更早 100% 撑满整格灰条)
                Column()
                  .width('100%')
                  .constraintSize({ maxWidth: 72 })
                  .height(72)
                  .borderRadius(8)
                  .backgroundColor($r('app.color.pc_input_bg'))
              }
            }, (idx: number) => idx.toString())
          }
          .columnsTemplate('1fr 1fr 1fr 1fr')
          .columnsGap(4)
          .rowsGap(4)
          .width('100%')
          .layoutWeight(1)
          .padding(8)
          .scrollBar(BarState.Off)
        } else if (this.currentSet === STICKER_TAB_ARCHIVED) {
          // 归档 tab: 已归档贴纸集列表 (列表源 archivedSets 而非 stickers; 每行 取消归档/彻底删除)
          if (this.archivedSets.length === 0) {
            // 无已归档贴纸集 → 空态引导 (与最近/收藏空态同布局)
            Column() {
              Text(emptyStateTitle(this.currentSet))
                .fontSize(12)
                .fontColor($r('app.color.pc_text_hint'))
              // 归档无引导文案 (emptyStateHint 返回 '') → 不渲染该 Text, 防 ~11vp 空行
              // R44 A4: 传 rs 接线真实资源 (sticker_fav_hint/sticker_recent_hint; 缺失回退中文字面量)
              if (emptyStateHint(this.currentSet, (key: string, fallback: string): string => rs(key, fallback)).length > 0) {
                Text(emptyStateHint(this.currentSet, (key: string, fallback: string): string => rs(key, fallback)))
                  .fontSize(11)
                  .fontColor($r('app.color.pc_text_hint'))
                  .margin({ top: 4 })
              }
            }
            .width('100%')
            .layoutWeight(1)
            .justifyContent(FlexAlign.Center)
          } else {
            List() {
              LazyForEach(this.archivedDs, (set: StickerSetInfo) => {
                ListItem() {
                  this.archivedSetRow(set)
                }
              }, (set: StickerSetInfo) => set.id)
            }
            .width('100%')
            .layoutWeight(1)
            .scrollBar(BarState.Off)
            .divider({ strokeWidth: 0.5, color: $r('app.color.pc_divider') })
          }
        } else if (this.stickers.length === 0) {
          // 最近/收藏 tab 空态引导文案
          Column() {
            Text(emptyStateTitle(this.currentSet))
              .fontSize(12)
              .fontColor($r('app.color.pc_text_hint'))
            // R44 A4: 传 rs 接线真实资源 (sticker_fav_hint/sticker_recent_hint; 缺失回退中文字面量)
            Text(emptyStateHint(this.currentSet, (key: string, fallback: string): string => rs(key, fallback)))
              .fontSize(11)
              .fontColor($r('app.color.pc_text_hint'))
              .margin({ top: 4 })
          }
          .width('100%')
          .layoutWeight(1)
          .justifyContent(FlexAlign.Center)
        } else {
          // 贴纸 grid (LazyForEach 懒加载, 原全量 ForEach 导致 100+ tgs 同屏并发渲染)
          StickerGrid({
            ds: this.stickerDs,
            webmPlayer: this.webmPlayer,
            previewOf: (id: string): string => this.previewOf(id),
            isFavorite: (item: StickerItem): boolean => this.isFavorite(item),
            onSend: (item: StickerItem): void => { this.sendSticker(item); },
            onToggleFavorite: (item: StickerItem): void => { this.toggleFavorite(item); },
            onCopySticker: (item: StickerItem): void => { this.copySticker(item); },
            onOpenSet: (item: StickerItem): void => { this.openStickerSet(item); },
            // A5: 仅收藏 tab 显示 ✕ 删除角标 (搜索网格/其他 tab 不显示)
            inFavoriteTab: this.currentSet === STICKER_TAB_FAVORITE,
          })
        }
      }
    }
    .width('100%')
    .height(this.panelHeight)
    .backgroundColor($r('app.color.pc_bg'))
    .borderRadius(8)
    .shadow({ radius: 16, color: $r('app.color.pc_shadow') })
    .clip(true)
    .border({ width: { top: 1 }, color: $r('app.color.pc_divider') })
    .transition(TransitionEffect.translate({ y: 16 }).combine(TransitionEffect.OPACITY).animation({ duration: 220, curve: Curve.EaseOut }))
  }
}

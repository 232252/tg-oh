/**
 * StickerPanel 模块级缓存单例 (原 StickerPanel.ets 顶部 9 个模块级 let 变量抽入, F15b 增补归档缓存)
 *
 * 职责: 面板每次开关全量重建 → 重进面板不重复拉取 TDLib:
 * - 已安装贴纸集 / 最近贴纸: 首次加载成功后写入, 重进面板直接恢复 (发送贴纸后作废最近缓存)
 * - 收藏贴纸: 进入收藏 tab 时按需加载, 成功后写入, 重进面板切收藏 tab 直接恢复
 *   (收藏/取消收藏发起时即作废, 防在途/销毁后残留旧列表; 与最近贴纸同模式)
 * - 已归档贴纸集: 归档/取消归档/彻底删除后作废重拉 (updateInstalledStickerSets 外部变更同样作废)
 * - 预览路径 id→path 索引与数组: 与面板 @State 同引用, 预下载结果跨面板生命周期复用
 * - 最近使用大 emoji / doSearch 结果: 按需拉取后写入, 上限淘汰
 *
 * 账号维度隔离: 每账号一份缓存单元 (key = TDLibService.getActiveIndex)。多账号的 fileId/
 * 贴纸集 id 空间独立, 缓存必须按账号隔离防串号; AccountManager.switchTo 在数据层
 * (network/ 禁改) 无法接线 → 由 StickerPanel.aboutToAppear 检测账号变化时调
 * clearForAccount 清理旧账号缓存 (内存兜底, 隔离本身已由 key 保证)。
 */
import { TDLibService } from '@tgoh/core';
import { PreviewPath, SearchSetResult, StickerItem, StickerSetInfo } from '@tgoh/core';

/** doSearch 搜索结果缓存条目 (emoji 搜贴纸 → emojiResults; 文本搜贴纸包 → searchResults; 由 hasEmoji 区分, 另一侧为 []) */
export interface SearchCacheEntry {
  searchResults: SearchSetResult[];
  emojiResults: StickerItem[];
}

/** 单账号缓存单元 (字段与原 StickerPanel 模块级 let 一一对应) */
class StickerPanelCacheStore {
  /** 已安装贴纸集 (首次加载成功后写入; 安装/卸载/归档/重排经 commitSets 同步, 外部变更经 onUpdate 重拉; 刷新失败置 null 作废) */
  sets: StickerSetInfo[] | null = null;
  /** 最近贴纸 (发送贴纸后作废, 重开面板重新拉取) */
  recentStickers: StickerItem[] | null = null;
  /** 收藏贴纸 (进入收藏 tab 时按需加载, 收藏/取消收藏发起时即作废) */
  favoriteStickers: StickerItem[] | null = null;
  /** 已归档贴纸集 (归档/取消归档/彻底删除后作废重拉) */
  archivedSets: StickerSetInfo[] | null = null;
  /** 预览路径 id→path 索引 (与面板 @State 同引用, 预下载结果跨面板生命周期复用; 上限 500, 超出删最旧) */
  previewMap: Map<string, string> = new Map<string, string>();
  /** 预览路径数组 (@State 驱动重渲染, 与 previewMap 同引用模式) */
  previewPaths: PreviewPath[] = [];
  /** 已安装集 tab 图标 id→path 索引 */
  setThumbMap: Map<string, string> = new Map<string, string>();
  /** 集图标路径数组 (与 setThumbMap 同引用模式) */
  setThumbPaths: PreviewPath[] = [];
  /** 最近使用大 emoji 动画行: emoji → 已拉取贴纸 (上限 100, 超出删最旧) */
  bigEmojiItems: Map<string, StickerItem> = new Map<string, StickerItem>();
  /** doSearch 结果缓存: query → 结果 (重搜同 query 零 TDLib 请求; 上限 50, 超出删最旧; 安装/卸载成功后作废防 installed 过期) */
  searchResults: Map<string, SearchCacheEntry> = new Map<string, SearchCacheEntry>();
}

/** 面板级缓存单例 (见文件头注释: 职责与账号维度隔离策略) */
export class StickerPanelCache {
  private static instance: StickerPanelCache | undefined;
  /** 账号序号 → 缓存单元 (账号维度隔离; 单元数量 = 曾用账号数, 各单元内部字段均有上限淘汰) */
  private stores: Map<number, StickerPanelCacheStore> = new Map<number, StickerPanelCacheStore>();

  static getInstance(): StickerPanelCache {
    if (!StickerPanelCache.instance) {
      StickerPanelCache.instance = new StickerPanelCache();
    }
    return StickerPanelCache.instance;
  }

  /** 当前活跃账号的缓存单元 (按 getActiveIndex 路由; 首次访问该账号时创建) */
  private storeOf(): StickerPanelCacheStore {
    const idx = TDLibService.getInstance().getActiveIndex();
    let s = this.stores.get(idx);
    if (s === undefined) {
      s = new StickerPanelCacheStore();
      this.stores.set(idx, s);
    }
    return s;
  }

  /** 清理指定账号的缓存单元 (账号切换/登出后旧账号数据不再需要, 防跨账号残留) */
  clearForAccount(index: number): void {
    this.stores.delete(index);
  }

  get sets(): StickerSetInfo[] | null { return this.storeOf().sets; }
  set sets(v: StickerSetInfo[] | null) { this.storeOf().sets = v; }
  get recentStickers(): StickerItem[] | null { return this.storeOf().recentStickers; }
  set recentStickers(v: StickerItem[] | null) { this.storeOf().recentStickers = v; }
  get favoriteStickers(): StickerItem[] | null { return this.storeOf().favoriteStickers; }
  set favoriteStickers(v: StickerItem[] | null) { this.storeOf().favoriteStickers = v; }
  get archivedSets(): StickerSetInfo[] | null { return this.storeOf().archivedSets; }
  set archivedSets(v: StickerSetInfo[] | null) { this.storeOf().archivedSets = v; }
  get previewMap(): Map<string, string> { return this.storeOf().previewMap; }
  set previewMap(v: Map<string, string>) { this.storeOf().previewMap = v; }
  get previewPaths(): PreviewPath[] { return this.storeOf().previewPaths; }
  set previewPaths(v: PreviewPath[]) { this.storeOf().previewPaths = v; }
  get setThumbMap(): Map<string, string> { return this.storeOf().setThumbMap; }
  set setThumbMap(v: Map<string, string>) { this.storeOf().setThumbMap = v; }
  get setThumbPaths(): PreviewPath[] { return this.storeOf().setThumbPaths; }
  set setThumbPaths(v: PreviewPath[]) { this.storeOf().setThumbPaths = v; }
  get bigEmojiItems(): Map<string, StickerItem> { return this.storeOf().bigEmojiItems; }
  set bigEmojiItems(v: Map<string, StickerItem>) { this.storeOf().bigEmojiItems = v; }
  get searchResults(): Map<string, SearchCacheEntry> { return this.storeOf().searchResults; }
  set searchResults(v: Map<string, SearchCacheEntry>) { this.storeOf().searchResults = v; }
}

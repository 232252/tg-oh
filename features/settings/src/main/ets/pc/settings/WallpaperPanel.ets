import { TDLibService } from '@tgoh/core';
import { AppConfig } from '@tgoh/core';
import { NotificationCenter, TGEvent } from '@tgoh/core';
import { Dialogs } from '@tgoh/core';
import { MediaStore } from '@tgoh/core';
import { Logger } from '@tgoh/utils';
import { picker } from '@kit.CoreFileKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { photoAccessHelper } from '@kit.MediaLibraryKit';
import { PCPageShell } from '@tgoh/uicomponents';
import { toFileUri, copyPickerUriToCache } from '@tgoh/utils';
import { PCSwitchRow } from '@tgoh/uicomponents';
import { showConfirmDialog } from '@tgoh/uicomponents';
import { chatWallpaperKey, chatWallpaperDimKey, ChatBgChangedPayload } from '@tgoh/core';
import { WallpaperItem, parseBackground } from './WallpaperItem';
import { WallpaperPresetGrid } from './WallpaperPresetGrid';

import { WallpaperCloudGrid, WallpaperCloudDataSource } from './WallpaperCloudGrid';
import { WallpaperThumbnailCache } from './WallpaperThumbnailCache';
import { WallpaperPreviewOverlay } from './WallpaperPreviewOverlay';

const L: Logger = Logger.module('WallpaperPanel');


 /**
 * 壁纸库浏览面板 (V126, tdesktop 壁纸库)
 * - 从 TDLib getInstalledBackgrounds 获取壁纸列表
 * - 支持: 纯色填充 / 渐变填充 / 图片壁纸
 * - 选中壁纸 → setDefaultBackground → 通知 HistoryPanel 刷新
 * - 点击云端壁纸项 → 全屏大图预览浮层 (与选中解耦: 预览不应用, 应用走浮层「应用壁纸」按钮, N-19)
 * - 预设色块 (快捷选择) + 云端壁纸 (网格浏览)
 * - 从相册/文件选择本地图片 → setChatBackground 应用为当前会话背景
 * - 选中态持久化: 预设/云端/自定义选中写入 AppConfig (chatBgIndex / wallpaper 系列 / chatWallpaperKey / wallpaperSelectedId), 重进面板恢复
 * - 云端壁纸缩略图自动下载 (MediaStore + 200ms 节流合并), 网格预览不再恒为渐变
 * 骨架收敛: 顶栏 → PCPageShell (mode back, 15 Medium 标题), loading 指示移入内容区顶部
 * 会话级壁纸 key 与 ChatBgChanged 载荷已下沉 commons/core (pc/settings/ChatWallpaper.ets, 三层架构 B3)
 * R54 F30: 云端壁纸渲染面分页 (TDLib 无 offset 分页 → Grid + LazyForEach 虚拟化 + 可见窗口递增,
 * onReachEnd 触底续页 + 首屏填充; 选中/缩略图合并经 cloudDs.notify 驱动重建) + 纯黑 falsy 修复复核
 */


const WALLPAPER_SELECTED_ID_KEY: string = 'wallpaperSelectedId';

@ComponentV2
export struct WallpaperPanel {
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
  @Local wallpapers: WallpaperItem[] = [];
  @Local loading: boolean = false;
  
  @Local searching: boolean = false;
  
  @Local selectedId: string = '';
  
  @Local previewing: WallpaperItem | null = null;
  @Local searchQuery: string = '';
  @Local bgIndex: number = 0;
  
  @Local customWallpaperPath: string = '';
  
  @Local customBlurred: boolean = false;
  
  @Local customDarkDim: number = 0;
  
  private appliedDimChatId: number = 0;
  
  @Local applyingCustom: boolean = false;
  
  private selectingBusy: boolean = false;
  
  @Local restoreBusy: boolean = false;
  
  @Local resetBusy: boolean = false;
  
  private disappeared: boolean = false;
  
   /**
   *  关闭守卫 isClosed / 列表快照 getList / 合并提交 onMerged 经构造回调注入, 主文件只委托;
   *  onMerged 经 stripThumbMerges 剔除缩略图冒充原图, F18) */
  private thumbCache: WallpaperThumbnailCache = new WallpaperThumbnailCache(
    () => this.disappeared,
    () => this.wallpapers,
    (next: WallpaperItem[]) => {
      this.wallpapers = this.stripThumbMerges(next);
      // 就地突变 (item 对象属性被改) → ds.notify 驱动 LazyForEach 重建 (props 直推不触发重建)
      this.cloudDs.notify();
    },
  );
  
   /**
   *  替代原"缩略图路径回填 documentPath"导致的低清背景/预览且原图永不下载) */
  private originalFileIds: Map<string, number> = new Map<string, number>();

  
   /**
   *  R54 F30 渲染面分页: TDLib getInstalledBackgrounds (tl:15352) 一次性全量返回、无 offset 分页,
   *  服务端无法分页 → 降级为渲染面分页 (Grid + LazyForEach 虚拟化, 见 WallpaperCloudDataSource)。
   *  初始仅一页可见, onReachEnd 触底递增; 全量数据已在本端, 续页无网络开销 */
  private static readonly CLOUD_PAGE_SIZE: number = 24;
  /** 网格项纵向间距估算 (项高 120 + 名称 12 + margin 8 + 行距 4 ≈ 144vp), 首屏填充行数计算用 */
  private static readonly CLOUD_ITEM_STEP: number = 144;
  /** 云端壁纸 LazyForEach 数据源 (面板持有; 窗口/替换/选中与合并刷新均经 ds API 驱动) */
  private cloudDs: WallpaperCloudDataSource = new WallpaperCloudDataSource();
  /** 云端网格实测宽/高 (onArea 上报; 0=未测量, 首帧 onAreaChange 后参与首屏填充) */
  private cloudGridW: number = 0;
  private cloudGridH: number = 0;

  
  private presetColors: number[][] = [
    [0xF3F6FA, 0xE8ECF4],  // 默认蓝灰
    [0xE8F5E9, 0xC8E6C9],  // 青绿
    [0xF3E5F5, 0xE1BEE7],  // 浅紫
    [0xFFF3E0, 0xFFE0B2],  // 暖橙
    [0xE3F2FD, 0xBBDEFB],  // 天蓝
    [0xFCE4EC, 0xF8BBD0],  // 粉红
    [0xECEFF1, 0xCFD8DC],  // 灰
    [0x1A1A2E, 0x16213E],  // 深夜蓝
    [0x263238, 0x263238],  // 深灰蓝 (纯色)
    [0xFFFFFF, 0xFFFFFF],  // 纯白
  ];

  aboutToAppear(): void {
    this.disappeared = false;
    this.restoreSelection(); // 恢复选中态 (预设/扩展色/自定义; 云端 id 待列表加载后反查)
    this.loadWallpapers();
  }

  aboutToDisappear(): void {
    this.disappeared = true;
    this.thumbCache.dispose(); // 停节流定时器, 防面板关闭后异步回调写 @State
  }

  
   /**
   *  (原图语义) —— 原回填/合并使应用后聊天背景与全屏预览显示低清小图且原图永不下载;
   *  命中已知缩略图路径的条目还原为未下载 (''), 网格缩略图展示由网格项自持下载 (WallpaperCloudGridItem) */
  private stripThumbMerges(next: WallpaperItem[]): WallpaperItem[] {
    for (const w of next) {
      const thumb = this.thumbCache.cachedPath(w.id);
      if (thumb.length > 0 && w.documentPath === thumb) {
        w.documentPath = '';
      }
    }
    return next;
  }

  
   /**
   *  应用/预览在 documentPath 为空 (原图未下载) 时按原图 id 触发下载 */
  private recordOriginalFileId(bg: Record<string, Object>, item: WallpaperItem): void {
    const bgDoc = bg['document'] as Record<string, Object> || {};
    const origFile = bgDoc['document'] as Record<string, Object> || {};
    const origId = (origFile['id'] as number) ?? 0;
    if (origId > 0) {
      this.originalFileIds.set(item.id, origId);
    }
  }

  
  private async loadWallpapers(): Promise<void> {
    if (this.disappeared) return; // 面板已关闭, 不再置位 loading / 写 @State
    this.loading = true;
    try {
      const isDark = AppConfig.getInstance().darkMode;
      const result = await TDLibService.getInstance().getInstalledBackgrounds(isDark);
      if (this.disappeared) return; // 面板已关闭, 不再写 @State
      const backgrounds = result['backgrounds'] as Record<string, Object>[] || [];
      this.thumbCache.clearThumbFileIds(); // 重拉后旧记录作废 (重置/刷新场景)
      this.originalFileIds.clear(); // 原图文件 id 同维度作废
      const items: WallpaperItem[] = [];
      for (let i = 0; i < backgrounds.length; i++) {
        const bg = backgrounds[i];
        const item = parseBackground(bg);
        if (item) {
          this.thumbCache.preparePreview(bg, item); // 补全预览来源 (本地原图/缩略图文件 id)
          this.recordOriginalFileId(bg, item); // 记录原图文件 id (应用/预览按原图下载, F18)
          items.push(item);
        }
      }
      // F18: 原"已下载缩略图路径回填 documentPath"已移除——缩略图冒充原图致应用后聊天背景/
      // 全屏预览显示低清小图且原图永不下载; 缩略图展示由网格项按 documentFileId 自持下载,
      // documentPath 仅承载原图本地路径
      this.wallpapers = items;
      // R54 F30 渲染面分页: 仅前 1 页进入渲染, 触底续页; 首屏填充防"列表不足视口无法触发 onReachEnd"
      this.cloudDs.setItems(items, WallpaperPanel.CLOUD_PAGE_SIZE);
      this.fillCloudViewport();
      this.restoreCloudSelection(); // 列表就绪后恢复云端壁纸选中态
      this.thumbCache.preload(items);
    } catch (e) {
      L.warn('加载壁纸列表失败: %{public}s', JSON.stringify(e));
    }
    if (!this.disappeared) this.loading = false;
  }

  
   /**
   *  G10 #9 (B-48) 选中态持久化: bgIndex=chatBgIndex / 扩展色=wallpaper* / customPath=chatWallpaperKey / id=wallpaperSelectedId 偏好 */
  private restoreSelection(): void {
    const cfg = AppConfig.getInstance();
    // 1) 会话级自定义壁纸优先 (路径以磁盘存在性为准, cacheDir 可能被系统清理)
    let custom = '';
    const chatId = Dialogs.getInstance().getSelectedId();
    // 群/频道 chat_id 为负, 仅 0 为无选中会话 (契约 §4 执行规则 3)
    if (chatId !== 0) {
      const v = cfg.getPreference(chatWallpaperKey(chatId), '');
      if (typeof v === 'string') {
        custom = v;
      }
    }
    if (custom.length > 0) {
      try {
        // 鸿蒙 API: fileIo.accessSync(path) — 同步检查路径是否存在 (存在返回 true, 不存在/异常
        // 返回 false 或抛错; 此处用于自选壁纸文件失效兜底, 官方语义)
        if (!fs.accessSync(custom)) {
          custom = '';
        }
      } catch (e) {
        custom = '';
      }
    }
    if (custom.length > 0) {
      this.customWallpaperPath = custom;
      this.bgIndex = -1;
      this.setSelectedId(''); // 取消云端壁纸选中 (含 ds 通知; 面板打开早期 ds 未填充, 通知无害)
      // 暗色减光随会话偏好恢复 (0-100; 缺失/非法回落 0)
      const dimV = cfg.getPreference(chatWallpaperDimKey(chatId), '');
      const dim = typeof dimV === 'string' && dimV.length > 0 ? Number(dimV) : 0;
      this.customDarkDim = (dim > 0 && dim <= 100) ? dim : 0;
      return;
    }
    this.customWallpaperPath = '';
    this.customDarkDim = 0;
    // 2) 预设色块: chatBgIndex>=0 直读; 扩展色 (chatBgIndex=-1 + fill) 按颜色反查下标
    if (cfg.chatBgIndex >= 0 && cfg.chatBgIndex < this.presetColors.length) {
      this.bgIndex = cfg.chatBgIndex;
      return;
    }
    // 契约比较: wallpaperName 为本地持久化字面量 ('预设颜色' 写侧不资源化, 见 applyPreset),
    // 勿改为 rs() 取值, 否则 en 模式下比对不命中导致预设色恢复降级
    if (cfg.chatBgIndex === -1 && cfg.wallpaperType === 'fill' && cfg.wallpaperName === '预设颜色') {
      const idx = this.presetColors.findIndex((c: number[]): boolean =>
        c[0] === cfg.wallpaperPrimaryColor && c[1] === cfg.wallpaperSecondaryColor);
      this.bgIndex = idx >= 0 ? idx : -1;
      return;
    }
    // 3) 云端壁纸: 反查依赖已加载列表, 由 loadWallpapers 完成后 restoreCloudSelection 恢复
    this.bgIndex = -1;
  }

  
  private restoreCloudSelection(): void {
    const cfg = AppConfig.getInstance();
    if (this.customWallpaperPath.length > 0 || cfg.chatBgIndex !== -1) return;
    const isCloud = cfg.wallpaperType === 'backgroundTypeWallpaper' || cfg.wallpaperType === 'backgroundTypePattern' ||
      (cfg.wallpaperType === 'backgroundTypeFill' && cfg.wallpaperName !== '预设颜色');
    if (!isCloud) return;
    const v = cfg.getPreference(WALLPAPER_SELECTED_ID_KEY, '');
    const storedId = typeof v === 'string' ? v : '';
    if (storedId.length > 0) {
      const hit = this.wallpapers.find((w: WallpaperItem): boolean => w.id === storedId);
      if (hit) {
        this.setSelectedId(storedId);
        return;
      }
    }
    if (cfg.wallpaperName.length > 0) {
      const byName = this.wallpapers.find((w: WallpaperItem): boolean => w.name === cfg.wallpaperName);
      if (byName) {
        this.setSelectedId(byName.id);
        return;
      }
    }
    this.setSelectedId('');
    cfg.setPreference(WALLPAPER_SELECTED_ID_KEY, '');
  }

  
   /**
   *  云端选中态写入 + LazyForEach 重渲染通知 (LazyForEach 项仅在数据通知时重建,
   *  @State props 直推不触发重建 → 选中描边必须经 cloudDs.notify 驱动, SharedMediaGrid
   *  thumbTick 同向经验; 所有 selectedId 写点统一走本方法) */
  private setSelectedId(id: string): void {
    this.selectedId = id;
    this.cloudDs.notify();
  }

  
   /**
   *  R54 F30 首屏填充: 列表不足以撑满网格视口时递增窗口直至溢出 (Grid 高=视口高, 由 onArea 上报;
   *  宽/高未测量时跳过, 首帧 onAreaChange 后触发; 大窗口多页一次 setVisible 补齐, 单次通知) */
  private fillCloudViewport(): void {
    if (this.cloudGridW <= 0 || this.cloudGridH <= 0) return;
    const cols = Math.max(1, Math.floor(this.cloudGridW / 88));
    const rows = Math.max(1, Math.ceil(this.cloudGridH / WallpaperPanel.CLOUD_ITEM_STEP));
    const needed = cols * rows + WallpaperPanel.CLOUD_PAGE_SIZE;
    if (this.cloudDs.visibleCount() < needed) {
      this.cloudDs.setVisible(needed);
    }
  }

  
  /** onReachEnd 触底续页 (渲染面分页: 数据已在本端, 仅窗口递增; 封顶由 ds 短路) */
  private loadMoreCloud(): void {
    this.cloudDs.increaseVisible(WallpaperPanel.CLOUD_PAGE_SIZE);
  }

  
  /** 云端网格视口尺寸上报 (首屏填充用; 尺寸未变不重复写字段, 防布局循环) */
  private onCloudArea(w: number, h: number): void {
    if (w > 0 && w !== this.cloudGridW) this.cloudGridW = w;
    if (h > 0 && h !== this.cloudGridH) this.cloudGridH = h;
    this.fillCloudViewport();
  }

  
   /**
   *  前 3 色 (0/1/2) 是 HistoryPanel 特判色 → 写 chatBgIndex;
   *  扩展色 (3-9) 消费端只认 idx<0 的颜色字段 → 写 wallpaperPrimary/SecondaryColor 走同一渲染路径。
   *  本地立即生效 (post 通知刷新), 并追加云端同步 (setDefaultBackground):
   *  旧注释的 inputBackgroundLocal 仅允许 wallpaper/pattern 类型且 path 非空, 原调用必然失败;
   *  现改 background=null + backgroundTypeFill (add_local_background 分支), 纯色预设 (idx 8/9) 复用封装。 */
  private async selectPreset(idx: number): Promise<void> {
    // 快照旧选中态/配置, 云端同步失败时完整回滚 (仿 selectWallpaper 失败回滚)
    const prevBg = this.bgIndex;
    const prevSelected = this.selectedId;
    const prevCustom = this.customWallpaperPath;
    const cfg = AppConfig.getInstance();
    const prevChatBg = cfg.chatBgIndex;
    const prevName = cfg.wallpaperName;
    const prevType = cfg.wallpaperType;
    const prevPrimary = cfg.wallpaperPrimaryColor;
    const prevSecondary = cfg.wallpaperSecondaryColor;
    const prevRotation = cfg.wallpaperRotationAngle;
    const prevDoc = cfg.wallpaperDocumentPath;
    const prevSelIdPref = cfg.getPreference(WALLPAPER_SELECTED_ID_KEY, '');
    this.bgIndex = idx;
    this.setSelectedId(''); // 取消云端壁纸选中 (含 ds 通知)
    this.customWallpaperPath = ''; // 取消自定义壁纸选中
    const colors = this.presetColors[idx];
    if (idx <= 2) {
      cfg.chatBgIndex = idx;
      // 清除云端/自定义壁纸残留字段 (HistoryPanel idx>=0 分支不读, 保持状态干净)
      cfg.wallpaperName = '';
      cfg.wallpaperType = '';
      cfg.wallpaperPrimaryColor = 0;
      cfg.wallpaperSecondaryColor = 0;
      cfg.wallpaperRotationAngle = 0;
      cfg.wallpaperDocumentPath = '';
    } else {
      cfg.chatBgIndex = -1;
      // 本地持久化契约值（非 UI 文案）: 不随语言资源化, 保证任意语言下与
      // 读取侧 wallpaperName === '预设颜色' 比对一致 (en 模式不降级)
      cfg.wallpaperName = '预设颜色';
      cfg.wallpaperType = 'fill';
      cfg.wallpaperPrimaryColor = colors[0];
      cfg.wallpaperSecondaryColor = colors[1];
      cfg.wallpaperRotationAngle = 135;
      cfg.wallpaperDocumentPath = '';
    }
    cfg.save();
    cfg.setPreference(WALLPAPER_SELECTED_ID_KEY, ''); // 取消云端壁纸选中持久化
    NotificationCenter.getInstance().post(TGEvent.ChatBgChanged, idx);
    // 追加云端同步: 本地已生效, 同步失败回滚选中态并提示 (渐变在 TDLib 侧渲染, 需真机验证)
    try {
      const isDark = AppConfig.getInstance().darkMode;
      if (colors[0] === colors[1]) {
        // 两色相同 (idx 8/9 纯色预设) → 降级 backgroundFillSolid, 复用现成封装
        await TDLibService.getInstance().setDefaultFillBackground(colors[0], isDark);
      } else {
        // 渐变: 现成封装 setDefaultFillBackground 仅支持纯色 (backgroundFillSolid),
        // Y02a 收敛: setDefaultBackgroundByType 封装 (background=null + 任意 backgroundType*
        // 变体, BackgroundManager.cpp:694 add_local_background 分支语义)
        const fill: Record<string, Object> = {
          '@type': 'backgroundFillGradient',
          'top_color': colors[0],
          'bottom_color': colors[1],
          'rotation_angle': 135,
        };
        const bgType: Record<string, Object> = { '@type': 'backgroundTypeFill', 'fill': fill };
        await TDLibService.getInstance().setDefaultBackgroundByType(bgType, isDark);
      }
    } catch (e) {
      L.error('设置壁纸失败: %{public}s', JSON.stringify(e));
      this.getUIContext().getPromptAction().showToast({ message: this.rs('wallpaper_set_failed', '设置壁纸失败') });
      // 回滚选中态与配置 (防 UI 显示已选中而云端未同步, 仿 selectWallpaper 失败回滚)
      this.bgIndex = prevBg;
      this.setSelectedId(prevSelected); // 含 ds 通知
      this.customWallpaperPath = prevCustom;
      cfg.chatBgIndex = prevChatBg;
      cfg.wallpaperName = prevName;
      cfg.wallpaperType = prevType;
      cfg.wallpaperPrimaryColor = prevPrimary;
      cfg.wallpaperSecondaryColor = prevSecondary;
      cfg.wallpaperRotationAngle = prevRotation;
      cfg.wallpaperDocumentPath = prevDoc;
      cfg.save();
      cfg.setPreference(WALLPAPER_SELECTED_ID_KEY, typeof prevSelIdPref === 'string' ? prevSelIdPref : '');
      NotificationCenter.getInstance().post(TGEvent.ChatBgChanged, prevBg);
    }
  }

  
   /**
   *  返回 true=应用成功 (调用方关闭预览浮层); false=在途被忽略或失败 (失败已回滚选中态并弹错误提示) */
  private async selectWallpaper(item: WallpaperItem): Promise<boolean> {
    if (this.selectingBusy) return false; // 在途互斥
    this.selectingBusy = true;
    // 记录旧选中态, setDefaultBackground 失败时回滚
    const prevSelected = this.selectedId;
    const prevBg = this.bgIndex;
    const prevCustom = this.customWallpaperPath;
    this.setSelectedId(item.id); // 含 ds 通知
    this.bgIndex = -1; // 取消预设色块选中
    this.customWallpaperPath = ''; // 取消自定义壁纸选中
    try {
      // F18: 应用前确保原图已下载 (原缩略图冒充原图回填 → 聊天背景低清且原图永不下载);
      // documentPath 仅承载原图路径, 未下载时按原图文件 id 拉取 (MediaStore 已完成缓存去重)
      if (item.documentPath.length === 0) {
        const fid = this.originalFileIds.get(item.id) ?? 0;
        if (fid > 0) {
          try {
            const orig = await MediaStore.getInstance().download(fid, 3);
            if (orig.length > 0) {
              item.documentPath = orig;
            }
          } catch (e) {
            // 原图下载失败: 不阻断应用, 聊天背景回落默认 (不再误用低清缩略图)
          }
        }
      }
      const isDark = AppConfig.getInstance().darkMode;
      await TDLibService.getInstance().setDefaultBackground(item.id, item.rawType, isDark);
      // 存储壁纸信息
      AppConfig.getInstance().chatBgIndex = -1;
      AppConfig.getInstance().wallpaperName = item.name;
      AppConfig.getInstance().wallpaperType = item.type;
      AppConfig.getInstance().wallpaperPrimaryColor = item.primaryColor;
      AppConfig.getInstance().wallpaperSecondaryColor = item.secondaryColor;
      AppConfig.getInstance().wallpaperRotationAngle = item.rotationAngle;
      AppConfig.getInstance().wallpaperDocumentPath = item.documentPath;
      AppConfig.getInstance().save();
      AppConfig.getInstance().setPreference(WALLPAPER_SELECTED_ID_KEY, item.id); // 选中 id 持久化 (重进面板恢复)
      NotificationCenter.getInstance().post(TGEvent.ChatBgChanged, -1);
      return true;
    } catch (e) {
      L.error('设置壁纸失败: %{public}s', JSON.stringify(e));
      // 失败回滚选中态, 避免 UI 显示已选中而实际未生效 (R10-09: 补失败提示, 注释与实现一致)
      this.getUIContext().getPromptAction().showToast({ message: this.rs('wallpaper_set_failed', '设置壁纸失败') });
      this.setSelectedId(prevSelected); // 失败回滚选中态 (含 ds 通知)
      this.bgIndex = prevBg;
      this.customWallpaperPath = prevCustom;
      return false;
    } finally {
      this.selectingBusy = false;
    }
  }

  
   /**
   *  F18: 预览同时触发原图下载 (原缩略图冒充原图 → 浮层显示低清小图), 下载完成自动刷新浮层 */
  private openPreview(item: WallpaperItem): void {
    this.previewing = item;
    this.ensureOriginalDownload(item);
  }

  
   /**
   *  下载完成回填 item 并刷新预览浮层, 失败保持渐变回退) */
  private ensureOriginalDownload(item: WallpaperItem): void {
    if (item.documentPath.length > 0) return; // 原图已下载
    const fid = this.originalFileIds.get(item.id) ?? 0;
    if (fid <= 0) return;
    MediaStore.getInstance().download(fid, 3).then((p: string) => {
      if (this.disappeared) return; // 面板已关闭, 不再写 @State (同文件其他异步回调守卫一致, R52-11)
      if (p.length === 0) return;
      item.documentPath = p;
      // 浮层持有同一对象: 同引用替换不触发 @State 重渲染, 拷贝新对象刷新 (与缩略图合并拷贝同式)
      if (this.previewing === item) {
        const copy: WallpaperItem = {
          id: item.id, name: item.name, type: item.type,
          primaryColor: item.primaryColor, secondaryColor: item.secondaryColor, rotationAngle: item.rotationAngle,
          documentPath: item.documentPath, documentFileId: item.documentFileId,
          rawType: item.rawType, isBlurred: item.isBlurred, isMoving: item.isMoving,
        };
        this.previewing = copy;
      }
    }).catch(() => { /* 忽略 */ }); 
  }

  
  private async applyPreview(): Promise<void> {
    const it = this.previewing;
    if (!it) return;
    const ok: boolean = await this.selectWallpaper(it);
    if (ok) this.previewing = null;
  }

  
   /**
   *  清除全部壁纸字段 + save + 清云端选中持久化 + 通知刷新 (恢复默认的公共状态落点;
   *  由「删除使用中壁纸」与「恢复默认壁纸」按钮共用, 消除两处同型重复;
   *  selectPreset 的 idx 变体 (chatBgIndex=idx, post idx) 语义不同不并入, R52-14) */
  private resetToDefaultWallpaperState(): void {
    this.bgIndex = 0;
    this.setSelectedId(''); // 恢复默认 → 清云端选中 id (含 ds 通知)
    this.customWallpaperPath = ''; // 取消自定义壁纸选中
    AppConfig.getInstance().chatBgIndex = 0;
    AppConfig.getInstance().wallpaperName = '';
    AppConfig.getInstance().wallpaperType = '';
    AppConfig.getInstance().wallpaperPrimaryColor = 0;
    AppConfig.getInstance().wallpaperSecondaryColor = 0;
    AppConfig.getInstance().wallpaperRotationAngle = 0;
    AppConfig.getInstance().wallpaperDocumentPath = '';
    AppConfig.getInstance().save();
    AppConfig.getInstance().setPreference(WALLPAPER_SELECTED_ID_KEY, ''); // 恢复默认 → 清云端选中 id
    NotificationCenter.getInstance().post(TGEvent.ChatBgChanged, 0);
  }

  
  private async removeWallpaper(item: WallpaperItem): Promise<void> {
    const ok: boolean = await showConfirmDialog(this.getUIContext(), {
      title: this.rs('wallpaper_delete', '删除壁纸'),
      message: this.rs('wallpaper_delete_confirm_tpl', '确定删除壁纸「') + item.name + this.rs('wallpaper_delete_confirm_suffix', '」？删除后需重新搜索或下载才能恢复。'),
      confirmText: this.rs('infoact_dialog_delete', '删除'),
      danger: true,
    });
    if (!ok) return;
    try {
      if (this.selectedId === item.id) {
        // 正在使用 → 先恢复默认再移除: TDLib 对「当前设为默认」的壁纸 unsave 会被服务端拒绝
        // (UnsaveBackgroundQuery 报错), 原「先 remove 后 delete」顺序使该分支永远走不到 (R52-10)
        const isDark = AppConfig.getInstance().darkMode;
        await TDLibService.getInstance().deleteDefaultBackground(isDark);
        this.resetToDefaultWallpaperState();
      }
      await TDLibService.getInstance().removeInstalledBackground(item.id);
      // 从列表移除 (选中态按 id 比较, 不受删除/搜索插入的下标位移影响); ds 同步全量替换 (窗口不变)
      this.wallpapers = this.wallpapers.filter((w: WallpaperItem) => w.id !== item.id);
      this.cloudDs.setItems(this.wallpapers, this.cloudDs.visibleCount());
      this.thumbCache.removeEntry(item.id);
      this.originalFileIds.delete(item.id); // 原图文件 id 同维度清理
      this.getUIContext().getPromptAction().showToast({ message: this.rs('wallpaper_removed', '已移除壁纸') });
    } catch (e) {
      L.error('移除壁纸失败: %{public}s', JSON.stringify(e));
      this.getUIContext().getPromptAction().showToast({ message: this.rs('wallpaper_remove_failed', '移除壁纸失败') });
    }
  }

  
  private async pickFromAlbum(): Promise<void> {
    try {
      // 鸿蒙 API: photoAccessHelper.PhotoViewPicker — 系统相册选择器 (免相册权限, 系统弹窗授权;
      // 用法同 EditProfilePanel; 返回 photoUris, 空=用户取消)
      const options: photoAccessHelper.PhotoSelectOptions = new photoAccessHelper.PhotoSelectOptions();
      options.maxSelectNumber = 1;
      options.MIMEType = photoAccessHelper.PhotoViewMIMETypes.IMAGE_TYPE;
      const photoPicker: photoAccessHelper.PhotoViewPicker = new photoAccessHelper.PhotoViewPicker();
      const result: photoAccessHelper.PhotoSelectResult = await photoPicker.select(options);
      if (result.photoUris && result.photoUris.length > 0) {
        await this.applyCustomWallpaper(result.photoUris[0]);
      }
    } catch (e) {
      // 选择取消或失败: 静默
    }
  }

  
  private async pickFromFile(): Promise<void> {
    try {
      // 鸿蒙 API: picker.DocumentViewPicker (@kit.CoreFileKit) — 系统文件选择器 (免存储权限;
      // DocumentSelectOptions.maxSelectNumber 限单选; select 返回 uri 字符串数组,
      // 空数组=用户取消; uri 为 file:// 沙箱外临时只读路径, 经 copyPickerUriToCache 拷贝后使用)
      const options: picker.DocumentSelectOptions = new picker.DocumentSelectOptions();
      options.maxSelectNumber = 1;
      const docPicker: picker.DocumentViewPicker = new picker.DocumentViewPicker();
      const result: string[] = await docPicker.select(options);
      if (result && result.length > 0) {
        await this.applyCustomWallpaper(result[0]);
      }
    } catch (e) {
      // 选择取消或失败: 静默
    }
  }

  
   /**
   *  chatId 取当前选中会话 (Dialogs.getSelectedId); 无会话时提示先行打开
   *  picker 返回的 URI (file://media|docs/...) TDLib 无法 fopen → 先拷入 cacheDir 得真实路径
   *  会话级存储: 路径按 chatId 维度持久化 (chatWallpaperKey), 不写全局壁纸字段 */
  private async applyCustomWallpaper(uri: string): Promise<void> {
    const chatId: number = Dialogs.getInstance().getSelectedId();
    // 群/频道 chat_id 为负, 仅 0 为无选中会话 (契约 §4 执行规则 3)
    if (chatId === 0) {
      this.getUIContext().getPromptAction().showToast({ message: this.rs('wallpaper_open_chat_first', '请先打开一个会话') });
      return;
    }
    this.applyingCustom = true;
    try {
      const realPath = await copyPickerUriToCache(uri, 'wallpaper_');
      // 面板模糊/暗色减光开关状态透传 setChatBackground isBlurred / dark_theme_dimming (isMoving 保持默认 false)
      await TDLibService.getInstance().setChatBackground(chatId, realPath, this.customBlurred, false, this.customDarkDim);
      // 记录应用目标会话 (R6-09: reapplyCustomDim 校验用, 防面板打开期间切会话把旧壁纸误应用到新会话)
      this.appliedDimChatId = chatId;
      // 刷新预览/选中态: 本地壁纸选中, 取消预设色块与云端壁纸选中
      this.customWallpaperPath = realPath;
      this.setSelectedId(''); // 含 ds 通知
      this.bgIndex = -1;
      // 会话级存储: setChatBackground 仅作用于当前会话 → 不再写全局 wallpaper* 字段,
      // 路径按会话维度持久化 (chatId → path); HistoryPanel 已按会话渲染 (refreshWallpaperImg 读同 key, F33)
      AppConfig.getInstance().setPreference(chatWallpaperKey(chatId), realPath);
      AppConfig.getInstance().setPreference(chatWallpaperDimKey(chatId), String(this.customDarkDim));
      // 事件载荷带 chatId (对象形式, 与索引数值区分): 通知 HistoryPanel 刷新对应会话背景
      const payload: ChatBgChangedPayload = { chatId: chatId };
      NotificationCenter.getInstance().post(TGEvent.ChatBgChanged, payload);
      this.getUIContext().getPromptAction().showToast({ message: this.rs('wallpaper_custom_applied', '已应用自定义壁纸') });
    } catch (e) {
      L.error('设置自定义壁纸失败: %{public}s', JSON.stringify(e));
      this.getUIContext().getPromptAction().showToast({ message: this.rs('wallpaper_set_failed', '设置壁纸失败') });
    } finally {
      this.applyingCustom = false;
    }
  }

  
   /**
   *  chatId 取当前会话; 自定义壁纸未应用、会话已切走 (与 appliedDimChatId 不符) 时静默跳过 (R6-09) */
  private async reapplyCustomDim(): Promise<void> {
    if (this.customWallpaperPath.length === 0) return;
    const chatId: number = Dialogs.getInstance().getSelectedId();
    if (chatId === 0 || chatId !== this.appliedDimChatId) return;   // 会话已切走: 不误应用旧壁纸
    try {
      await TDLibService.getInstance().setChatBackground(chatId, this.customWallpaperPath, this.customBlurred, false, this.customDarkDim);
      AppConfig.getInstance().setPreference(chatWallpaperDimKey(chatId), String(this.customDarkDim));
    } catch (e) {
      L.error('更新暗色减光失败: %{public}s', JSON.stringify(e));
      this.getUIContext().getPromptAction().showToast({ message: this.rs('wallpaper_dim_failed', '设置暗色减光失败') });
    }
  }

  
  private async searchWallpaper(): Promise<void> {
    if (this.searchQuery.trim().length === 0) return;
    if (this.searching) return; // 防重入
    this.searching = true;
    try {
      const result = await TDLibService.getInstance().searchBackground(this.searchQuery.trim());
      if (this.disappeared) return; // 面板已关闭, 不再写 @State
      const item = parseBackground(result);
      if (item) {
        // 添加到列表顶部 (避免重复)
        const exists = this.wallpapers.findIndex(w => w.id === item.id);
        if (exists < 0) {
          this.thumbCache.preparePreview(result, item); // 补全预览来源 (与 loadWallpapers 一致)
          this.recordOriginalFileId(result, item); // 记录原图文件 id (应用/预览按原图下载, F18)
          const newWalls = [item, ...this.wallpapers];
          this.wallpapers = newWalls;
          // ds 同步: 新条目在列表顶 (窗口 +1 保可见; 底部队列收缩 1 条, 触底续页自然补齐)
          this.cloudDs.setItems(newWalls, this.cloudDs.visibleCount() + 1);
          this.thumbCache.preload([item]);
        }
      }
    } catch (e) {
      L.warn('搜索壁纸失败: %{public}s', JSON.stringify(e));
    }
    if (!this.disappeared) this.searching = false; // 面板已关闭, 不再写 @State
  }

  build() {
    Stack() {
      PCPageShell({
        mode: 'back',
        title: this.rs('wallpapers', '壁纸库'),
        onBack: () => { this.onClose(); },
        // R54 F30 渲染面分页: 云端网格为 Grid + LazyForEach (自带滚动), 切 plain 容器防 Scroll 嵌套破坏懒加载
        // (PCPageShell contentContainer 文档语义: List/Grid 结构面板不包 Scroll)
        contentContainer: 'plain',
        contentTopPadding: 0
      }) {
      Column() {
        // 固定头部 (plain 模式下不再随网格滚动; StickerManagerPanel/TransferOwnershipPanel 同构):
        // 加载指示 (原顶栏 LoadingProgress) + 分割线 + 搜索栏 + 选图按钮 + 自定义壁纸区 + 预设色块
        if (this.loading || this.searching) {
          LoadingProgress().width(20).height(20).margin({ left: 16 })
        }

        Divider().color($r('app.color.pc_divider'))

        // 搜索栏
        Row() {
          TextInput({ placeholder: this.rs('wallpaper_search_hint', '按名称搜索壁纸...'), text: this.searchQuery })
            .fontSize(14)
            .layoutWeight(1)
            .onChange((v: string) => { this.searchQuery = v; })
            .onSubmit(() => { this.searchWallpaper(); })
          Button(this.rs('search_hint', '搜索'))
            .fontSize(13)
            .height(36)
            .margin({ left: 8 })
            .onClick(() => { this.searchWallpaper(); })
        }
        .width('100%')
        .padding({ left: 16, right: 16, top: 8, bottom: 8 })

        // 从相册/文件选择本地图片作为聊天背景
        Row() {
          Button(this.rs('wallpaper_pick_album', '从相册选择'))
            .fontSize(13)
            .height(36)
            .layoutWeight(1)
            .margin({ right: 8 })
            .enabled(!this.applyingCustom)
            .onClick(() => { this.pickFromAlbum(); })
          Button(this.rs('wallpaper_pick_file', '从文件选择'))
            .fontSize(13)
            .height(36)
            .layoutWeight(1)
            .enabled(!this.applyingCustom)
            .onClick(() => { this.pickFromFile(); })
        }
        .width('100%')
        .padding({ left: 16, right: 16, top: 8, bottom: 8 })

        // 自定义壁纸预览 (相册/文件选择成功后显示选中态)
        if (this.customWallpaperPath.length > 0) {
          Text(this.rs('wallpaper_custom', '自定义壁纸'))
            .fontSize(13)
            .fontColor($r('app.color.pc_text_secondary'))
            .width('100%')
            .padding({ left: 16, top: 8, bottom: 4 })

          Flex({ wrap: FlexWrap.Wrap, justifyContent: FlexAlign.Start }) {
            Column() {
              Image(toFileUri(this.customWallpaperPath))
                .width(80)
                .height(120)
                // sourceSize: 官方语义 — 解码分辨率上限, 内存按解码尺寸计; 壁纸预览按显示 2x 解码 (壁纸原图整屏分辨率)
                .sourceSize({ width: 160, height: 240 })
                .borderRadius(8)
                .objectFit(ImageFit.Cover)
                .border({ width: 3, color: $r('app.color.pc_accent') })
              Text(this.rs('wallpaper_current', '当前壁纸'))
                .fontSize(10)
                .fontColor($r('app.color.pc_text_hint'))
                .margin({ top: 4 })
                .maxLines(1)
            }
            .margin(4)
          }
          .width('100%')
          .padding({ left: 10, right: 10 })

          PCSwitchRow({
            label: this.rs('wallpaper_blur', '模糊'),
            desc: this.rs('wallpaper_blur_desc', '应用自定义壁纸时启用模糊效果'),
            isOn: this.customBlurred,
            onChange: (v: boolean) => { this.customBlurred = v; },
          })

          // 暗色减光滑杆 (setChatBackground dark_theme_dimming 0-100; 仅作用于自定义壁纸的当前会话)
          Column() {
            Row() {
              Text(this.rs('wallpaper_dim', '暗色减光'))
                .fontSize(14)
                .fontColor($r('app.color.pc_text'))
                .layoutWeight(1)
              Text(String(this.customDarkDim) + '%')
                .fontSize(13)
                .fontColor($r('app.color.pc_accent'))
            }
            .width('100%')

            Slider({
              value: this.customDarkDim,
              min: 0,
              max: 100,
              step: 1,
              style: SliderStyle.InSet,
            })
              .blockColor(Color.White)
              .trackColor($r('app.color.pc_divider'))
              .selectedColor($r('app.color.pc_accent'))
              .margin({ top: 8 })
              .onChange((v: number, mode: SliderChangeMode) => {
                this.customDarkDim = Math.round(v);
                // 拖动(Moving)仅更新数值预览; 松手(End)/点击(Click)才重新应用
                if (mode !== SliderChangeMode.Moving) {
                  this.reapplyCustomDim();
                }
              })
          }
          .width('100%')
          .padding({ left: 20, right: 20, top: 10, bottom: 12 })
        }

        // 预设色块
        Text(this.rs('preset_colors', '预设颜色'))
          .fontSize(13)
          .fontColor($r('app.color.pc_text_secondary'))
          .width('100%')
          .padding({ left: 16, top: 8, bottom: 4 })

        WallpaperPresetGrid({
          colors: this.presetColors,
          selectedIndex: this.bgIndex,
          onSelect: (idx: number) => { this.selectPreset(idx); },
        })

        // 云端壁纸 (网格区独占剩余高度; Grid + LazyForEach 虚拟化滚动, onReachEnd 触底续页 —
        // 分页窗口/选中刷新经 cloudDs API 驱动, 见 WallpaperCloudDataSource)
        if (this.wallpapers.length > 0) {
          Text(this.rs('wallpaper_cloud', '云端壁纸'))
            .fontSize(13)
            .fontColor($r('app.color.pc_text_secondary'))
            .width('100%')
            .padding({ left: 16, top: 16, bottom: 4 })

          WallpaperCloudGrid({
            ds: this.cloudDs,
            selectedId: this.selectedId,
            // 点击网格项 → 大图预览浮层 (与选中区分; 应用走浮层「应用壁纸」按钮, 同 tdesktop B-51 语义)
            onSelect: (item: WallpaperItem) => { this.openPreview(item); },
            onRemove: (item: WallpaperItem) => { this.removeWallpaper(item); },
            // 触底续页 (渲染面分页: 数据已在本端, 仅窗口递增) + 视口尺寸上报 (首屏填充)
            onLoadMore: () => { this.loadMoreCloud(); },
            onArea: (w: number, h: number) => { this.onCloudArea(w, h); },
          })
        } else if (!this.loading && !this.searching) {
          // 空状态 (垂直居中于网格区剩余空间)
          Column() {
            Text(this.rs('wallpaper_cloud_none', '暂无云端壁纸')).fontSize(14).fontColor($r('app.color.pc_text_hint'))
            Text(this.rs('wallpaper_cloud_none_hint', '试试搜索热门壁纸名称')).fontSize(12).fontColor($r('app.color.pc_text_hint')).margin({ top: 4 })
          }
          .width('100%')
          .layoutWeight(1)
          .justifyContent(FlexAlign.Center)
          .alignItems(HorizontalAlign.Center)
        }

        // 重置默认 (固定底部, plain 模式下不再随网格滚动; 操作常驻可达, TransferOwnershipPanel 固定底部同构)
        Row() {
          Button(this.restoreBusy ? this.rs('wallpaper_restoring', '恢复中…') : this.rs('wallpaper_restore_default', '恢复默认壁纸'))
            .fontSize(13)
            .height(36)
            .backgroundColor($r('app.color.pc_divider'))
            .fontColor($r('app.color.pc_text'))
            .enabled(!this.restoreBusy)
            .onClick(async () => {
              if (this.restoreBusy) return;
              const okRestore: boolean = await showConfirmDialog(this.getUIContext(), {
                title: this.rs('wallpaper_restore_default', '恢复默认壁纸'),
                message: this.rs('wallpaper_restore_confirm', '将删除当前背景并恢复为默认壁纸，确定继续？'),
                confirmText: this.rs('wallpaper_restore_btn', '恢复默认'),
                danger: true,
              });
              if (!okRestore) return;
              this.restoreBusy = true;
              try {
                const isDark = AppConfig.getInstance().darkMode;
                await TDLibService.getInstance().deleteDefaultBackground(isDark);
                this.resetToDefaultWallpaperState();
              } catch (e) {
                // 忽略
              } finally {
                this.restoreBusy = false;
              }
            })
          Button(this.resetBusy ? this.rs('wallpaper_resetting', '重置中…') : this.rs('wallpaper_reset_all', '重置全部已安装壁纸'))
            .fontSize(13)
            .height(36)
            .margin({ left: 8 })
            .backgroundColor($r('app.color.pc_divider'))
            .fontColor($r('app.color.pc_text'))
            .enabled(!this.resetBusy)
            .onClick(async () => {
              if (this.resetBusy) return;
              const okReset: boolean = await showConfirmDialog(this.getUIContext(), {
                title: this.rs('wallpaper_reset_all', '重置全部已安装壁纸'),
                message: this.rs('wallpaper_reset_confirm', '将移除全部已安装壁纸并恢复默认，确定继续？'),
                confirmText: this.rs('wallpaper_reset_btn', '重置'),
                danger: true,
              });
              if (!okReset) return;
              this.resetBusy = true;
              try {
                await TDLibService.getInstance().resetInstalledBackgrounds();
                await this.loadWallpapers();
                this.getUIContext().getPromptAction().showToast({ message: this.rs('wallpaper_reset_done', '已重置全部已安装壁纸') });
              } catch (e) {
                L.error('重置已安装壁纸失败: %{public}s', JSON.stringify(e));
                this.getUIContext().getPromptAction().showToast({ message: this.rs('wallpaper_reset_failed', '重置已安装壁纸失败') });
              } finally {
                this.resetBusy = false;
              }
            })
        }
        .width('100%')
        .padding({ top: 16, bottom: 16 })
        .justifyContent(FlexAlign.Center)
      }
      .width('100%')
      .height('100%')
      }

      // 壁纸大图预览浮层 (点击网格项打开; 全屏深色遮罩 + 大图/渐变回退 + 名称 + 关闭/应用;
      // 浮层组件仅收 item + 回调, 应用/关闭动作上抛面板处理 — 与选中解耦, N-19)
      if (this.previewing) {
        WallpaperPreviewOverlay({
          item: this.previewing,
          onClose: () => { this.previewing = null; },
          onApply: () => { this.applyPreview(); },
        })
      }
    }
    .width('100%')
    .height('100%')
  }
}
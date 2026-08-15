/**
 * StickerPanel 贴纸面板纯逻辑 (从 StickerPanel.ets 抽出)
 *
 * 职责: 无状态纯函数/常量 —— TDLib Sticker/贴纸集对象映射 (parseStickers 系列)、
 * emoji 检测、面板高度/贴纸尺寸兜底、tab 文案与固定 tab 常量。
 * 无 UI 无状态, 供 StickerPanel 调用。原实现逐字迁移 (仅把 this.* 接收者改为参数/模块函数),
 * 行为零变化。TDLibService 调用与 @State 读写仍留在 StickerPanel。
 */
import { StickerItem, StickerSetInfo, SearchSetResult } from '@tgoh/core';
import { rs } from '@tgoh/core';

/** 固定 tab: 最近使用 */
export const STICKER_TAB_RECENT: string = 'recent';
/** 固定 tab: 收藏 */
export const STICKER_TAB_FAVORITE: string = 'favorite';
/** 固定 tab: 归档 (空串 → StickerSetTabs 隐藏该 tab; 当前恒非空, 数据接入后始终显示) */
export const STICKER_TAB_ARCHIVED: string = 'archived';

/** TDLib Sticker 对象数组 → StickerItem[] (getStickerSet/getRecentStickers/getFavoriteStickers/
 *  searchStickersByEmoji 共用映射; set_id 兼容两处取值位置: 嵌套 sticker.set_id 优先, 空则回退顶层 set_id) */
export function parseStickers(raw: Record<string, Object>[]): StickerItem[] {
  const list: StickerItem[] = [];
  for (const s of raw) {
    const st = s['sticker'] as Record<string, Object> | undefined;
    const fileId = st ? (st['id'] as number) : 0;
    // 所属贴纸集 id (sticker.set_id int64, 字符串透传; 空/0 = 未知)
    const nestedSetId = st ? String(st['set_id'] ?? '') : '';
    const setId = nestedSetId.length > 0 ? nestedSetId : String(s['set_id'] ?? '');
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
      setId: setId,
      thumbFileId: thumbFileId,
      emoji: String(s['emoji'] ?? ''),
      width: s['width'] as number,
      height: s['height'] as number,
      format: fmt,
    });
  }
  return list;
}

/** TDLib stickerSet 对象数组 → StickerSetInfo[] (getInstalledStickerSets 映射) */
export function parseSetInfos(rawSets: Record<string, Object>[]): StickerSetInfo[] {
  const list: StickerSetInfo[] = [];
  for (const s of rawSets) {
    // 集图标取 set.thumbnail.file.id (缩略图未提供则 0 → 占位图标)
    const thumb = s['thumbnail'] as Record<string, Object> | undefined;
    const thumbFile = thumb ? (thumb['file'] as Record<string, Object> | undefined) : undefined;
    list.push({
      id: String(s['id']),
      title: String(s['title'] ?? rs('stickers', '贴纸')),
      thumbFileId: thumbFile ? (thumbFile['id'] as number) : 0,
    });
  }
  return list;
}

/**
 * getArchivedStickerSets 响应 → StickerSetInfo[] (响应 sets 字段与 getInstalledStickerSets 同构,
 * 故复用 parseSetInfos 映射; TDLibService 无 getArchivedStickerSets 封装/禁改 network,
 * 由调用方 send('getArchivedStickerSets') 直调后传整个响应)
 */
export function parseArchivedSets(res: Record<string, Object>): StickerSetInfo[] {
  const rawSets: Record<string, Object>[] = (res['sets'] as Record<string, Object>[]) ?? [];
  return parseSetInfos(rawSets);
}

/** TDLib 贴纸集搜索结果对象数组 → SearchSetResult[] (热门/搜索共用映射) */
export function parseSearchSetResults(rawSets: Record<string, Object>[]): SearchSetResult[] {
  const list: SearchSetResult[] = [];
  for (const s of rawSets) {
    list.push({
      id: String(s['id']),
      title: String(s['title'] ?? rs('stickers', '贴纸')),
      installed: (s['is_installed'] as boolean) === true,
      official: (s['is_official'] as boolean) === true,
    });
  }
  return list;
}

/** 输入是否含 emoji (UTF-16 码点范围判定; 不依赖正则避免 ArkTS 编译差异; ComposerSuggest.isEmojiText 复用) */
export function hasEmoji(q: string): boolean {
  for (let i = 0; i < q.length; i++) {
    const hi = q.charCodeAt(i);
    if (hi >= 0xD800 && hi <= 0xDBFF && i + 1 < q.length) {
      // 代理对 → 补平面码点 (U+1F000 表情/装饰/补充符号等)
      const lo = q.charCodeAt(i + 1);
      const cp = ((hi - 0xD800) << 10) + (lo - 0xDC00) + 0x10000;
      if (cp >= 0x1F000 && cp <= 0x1FAFF) return true;
      i++;
    } else if (hi >= 0x2300 && hi <= 0x23FF) {
      return true;   // 杂项技术符号 (⌚⌛⏰⏳ 时钟/沙漏等 emoji 呈现)
    } else if (hi >= 0x2600 && hi <= 0x27BF) {
      return true;   // 杂项符号/装饰符号 (☀✂✈❤)
    } else if (hi >= 0x2B00 && hi <= 0x2BFF) {
      return true;   // 杂项符号和箭头 (⬆⭐)
    } else if (hi >= 0xFE00 && hi <= 0xFE0F) {
      return true;   // 变体选择符 (VS16 等)
    } else if (hi === 0x20E3) {
      return true;   // 围圈组合符 (keycap 数字 emoji 末位)
    }
  }
  return false;
}

/** 面板高 clamp (窗口 vp 高 × 0.4, 范围 [240, 360]; 打开时测量, 失败保留默认 280)
 *  R59 P0-2 修复: 原 0.5 上限 480vp 过大 — 真机 800vp 窗口时面板 400vp 高 (~56% 窗口),
 *  顶端侵入聊天标题栏, 遮挡标题/历史; tdesktop emoji 面板 ~320vp 高, 现 0.4 系数在
 *  800vp 窗口产出 320vp, 顶端落在消息区中上部, 不再越界标题栏 */
export function clampPanelHeight(vpHeight: number): number {
  return Math.min(360, Math.max(240, Math.round(vpHeight * 0.4)));
}

/** tgs 动画显示尺寸兜底 (原始宽/高为 0 → 512) */
export function stickerAnimSize(v: number): number {
  return v > 0 ? v : 512;
}

/** 空态主文案 (按当前 tab: 收藏/最近/归档/贴纸集) */
export function emptyStateTitle(tab: string,
  rs: (key: string, fallback: string) => string = (k: string, f: string): string => f): string {
  return tab === STICKER_TAB_FAVORITE ? rs('sticker_no_favorites', '暂无收藏贴纸')
    : (tab === STICKER_TAB_RECENT ? rs('sticker_no_recent', '暂无最近使用贴纸')
      : (tab === STICKER_TAB_ARCHIVED ? rs('sticker_no_archived', '暂无已归档贴纸') : rs('sticker_none', '暂无贴纸')));
}

/** 空态引导文案 (收藏/最近 tab 各自引导; 贴纸集无引导) */
export function emptyStateHint(tab: string,
  rs: (key: string, fallback: string) => string = (k: string, f: string): string => f): string {
  return tab === STICKER_TAB_FAVORITE ? rs('sticker_fav_hint', '右键/长按贴纸可收藏到此处')
    : (tab === STICKER_TAB_RECENT ? rs('sticker_recent_hint', '发送贴纸后会自动记录在这里') : '');
}

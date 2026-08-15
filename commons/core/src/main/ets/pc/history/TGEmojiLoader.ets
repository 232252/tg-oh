import { TDLibService } from '../../network/TDLibService';
import { MediaStore } from '../../data/MediaStore';
import { AppConfig } from '../../service/AppConfig';
import { TextSegment } from './TGTextSegments';

/** 自定义 emoji 贴纸元数据 (getCustomEmojiStickers 解析 Stickers.stickers[]) */
export interface EmojiSticker {
  fileId: number;      // 贴纸本体 file id (tgs/webp; TDLib file id 随账号变化, 缓存键须带账号前缀)
  thumbFileId: number; // 缩略图 file id (0 = 无; webm 显示用; 同账号维度)
  width: number;
  height: number;
  format: string;      // 'tgs' | 'webm' | 'webp'
}

/** 行内自定义 emoji 渲染状态 (渲染前从缓存解析, 避免 @Builder 内多次 Map 查询) */
export interface EmojiCellState {
  format: string;   // '' = 未拉取/未知
  fileId: number;
  width: number;
  height: number;
  path: string;     // 已下载本地路径 (webp 本体 / webm 缩略图)
}

/** 自定义 emoji 贴纸加载器: 元数据批量拉取 + 下载路径缓存 (纯逻辑不持 UI;
 *  下载结果经 onPathsChange 回调上抛, 调用方整体赋值触发 UI 刷新; 复用即清) */

/** 模块级自定义 emoji 元数据全局缓存 (跨实例共享 getCustomEmojiStickers 结果, 避免池化实例重复拉取;
 *  键=账号前缀+emoji id — TDLib file id 随账号变化, 多账号共享须防串号 (同 MessageRowResolver.accountKey);
 *  上限 200, 超出删除最旧; 实例 reset 不清全局缓存) */
const GLOBAL_STICKER_MAX = 200;
const GLOBAL_STICKERS: Map<string, EmojiSticker> = new Map<string, EmojiSticker>();

/** 账号维度缓存键前缀: 当前账号 user id (TDLib file id/emoji 语义随账号变化, 防多账号串号; 同 MessageRowResolver.accountKey) */
function accountPrefix(): string {
  return String(AppConfig.getInstance().currentUserId) + '|';
}

export class TGEmojiLoader {
  private onPathsChange: (paths: Map<string, string>) => void;
  private getPaths: () => Map<string, string>;
  /** 自定义 emoji 贴纸元数据 (getCustomEmojiStickers 解析结果; 键=账号前缀+emoji id, 防跨账号串号) */
  private stickers: Map<string, EmojiSticker> = new Map<string, EmojiSticker>();
  /** 批量拉取进行中 (账号前缀+ids 集合 key → Promise), 防重复请求 */
  private fetching: Map<string, Promise<void>> = new Map<string, Promise<void>>();
  /** 复用过期守卫 (下载回调不覆写新消息) */
  private seq: number = 0;

  constructor(onPathsChange: (paths: Map<string, string>) => void, getPaths: () => Map<string, string>) {
    this.onPathsChange = onPathsChange;
    this.getPaths = getPaths;
  }

  /** 复用即清自定义 emoji 缓存引用 (池化实例长期持有多份旧消息贴纸缓存, 复用作废) */
  reset(): void {
    this.seq++;
    this.stickers.clear();
    this.fetching.clear();
  }

  /** 收集消息内自定义 emoji 贴纸 id (去重, 批量拉取入口) */
  private collectCustomEmojiIds(segs: TextSegment[]): string[] {
    const ids: string[] = [];
    const seen: Set<string> = new Set<string>();
    for (const s of segs) {
      if (s.isCustomEmoji && s.customEmojiId.length > 0 && !seen.has(s.customEmojiId)) {
        seen.add(s.customEmojiId);
        ids.push(s.customEmojiId);
      }
    }
    return ids;
  }

  /** 批量拉取自定义 emoji 贴纸 (getCustomEmojiStickers → Stickers.stickers[])
   *  → 缓存 Map<账号前缀+customEmojiId, EmojiSticker> 并触发下载; 拉取失败保留占位 (段文本回退) */
  loadCustomEmojis(segs: TextSegment[]): void {
    this.fetchIds(this.collectCustomEmojiIds(segs));
  }

  /** R63 N-2: 按 id 列表批量拉取 (caption 富文本等非 TextSegment 场景入口; 语义同 loadCustomEmojis) */
  loadCustomEmojiIds(ids: string[]): void {
    if (ids.length > 0) {
      this.fetchIds(ids);
    }
  }

  /** id 集合 → 元数据拉取/缓存/触发下载 (loadCustomEmojis/loadCustomEmojiIds 共用主体) */
  private fetchIds(ids: string[]): void {
    // 账号前缀快照: 请求期间切账号, 回调/下载仍落回请求时账号的缓存槽, 不污染新账号
    const acc = accountPrefix();
    const missing: number[] = [];
    for (const idStr of ids) {
      if (this.stickers.has(acc + idStr)) continue;
      // 全局缓存命中: 复制到实例缓存并触发下载 (跨实例去重, 不再重复 getCustomEmojiStickers)
      const cached = GLOBAL_STICKERS.get(acc + idStr);
      if (cached !== undefined) {
        this.stickers.set(acc + idStr, cached);
        if (cached.format !== 'tgs' && !this.getPaths().has(idStr)) {
          this.downloadEmoji(idStr, cached, this.seq);
        }
        continue;
      }
      const n = Number(idStr);
      if (Number.isFinite(n) && n > 0) missing.push(n);
    }
    if (missing.length === 0) return;
    const key = acc + missing.join(',');
    if (this.fetching.has(key)) return;
    const seq = this.seq;   // 复用过期守卫: 回调不覆写新消息
    const p = TDLibService.getInstance().getCustomEmojiStickers(missing).then((res: Record<string, Object>) => {
      if (seq !== this.seq) return;
      const raw = (res['stickers'] as Record<string, Object>[]) ?? [];
      for (const s of raw) {
        // custom_emoji_id 在 sticker.full_type (stickerFullTypeCustomEmoji) 内, 非顶层 (StickersManager.cpp:2214)
        const fullType = s['full_type'] as Record<string, Object> | undefined;
        const ceId = fullType ? String(fullType['custom_emoji_id'] ?? '') : '';
        if (ceId.length === 0) continue;
        const st = s['sticker'] as Record<string, Object> | undefined;
        const fmt = s['format'] as Record<string, Object> | undefined;
        const fType = fmt ? (fmt['@type'] as string) : '';
        const thumb = s['thumbnail'] as Record<string, Object> | undefined;
        const thumbFile = thumb ? (thumb['file'] as Record<string, Object> | undefined) : undefined;
        const stObj: EmojiSticker = {
          fileId: st ? (st['id'] as number) : 0,
          thumbFileId: thumbFile ? (thumbFile['id'] as number) : 0,
          width: (s['width'] as number) || 512,
          height: (s['height'] as number) || 512,
          format: fType === 'stickerFormatTgs' ? 'tgs' : (fType === 'stickerFormatWebm' ? 'webm' : 'webp')
        };
        this.stickers.set(acc + ceId, stObj);
        // 写入全局缓存 (跨实例共享; 上限 200, 超出删最旧; 键含账号前缀, 防跨账号串号)
        GLOBAL_STICKERS.set(acc + ceId, stObj);
        if (GLOBAL_STICKERS.size > GLOBAL_STICKER_MAX) {
          for (const k of GLOBAL_STICKERS.keys()) {
            GLOBAL_STICKERS.delete(k);
            break;
          }
        }
      }
      // 触发下载 (tgs 由 StickerAnimView 内部下载, 不入路径缓存)
      for (const idStr of ids) {
        // 幂等守卫: 拉取元数据期间路径可能已被并发下载写入 (全局缓存命中分支/其他调用方), 复查已含则跳过
        if (this.getPaths().has(idStr)) continue;
        const st = this.stickers.get(acc + idStr);
        if (st && st.format !== 'tgs') {
          this.downloadEmoji(idStr, st, seq);
        }
      }
    }).catch(() => {
      // 拉取失败: 保留占位 (段文本回退)
    }).finally(() => {
      this.fetching.delete(key);
    });
    this.fetching.set(key, p);
  }

  /** 下载自定义 emoji 贴纸 → 缓存路径 (webm 本体 Image 不支持, 走缩略图) */
  private async downloadEmoji(idStr: string, st: EmojiSticker, seq: number): Promise<void> {
    const fid = st.format === 'webm' ? st.thumbFileId : st.fileId;
    if (fid <= 0) return;
    // 账号快照: 下载期间切账号 → 旧账号 file id 路径不得写入新账号上下文 (同 seq 复用守卫语义)
    const acc = accountPrefix();
    try {
      const path = await MediaStore.getInstance().download(fid, 2);
      if (seq !== this.seq) return;
      if (acc !== accountPrefix()) return;
      if (path.length > 0) {
        const next = new Map<string, string>(this.getPaths());
        next.set(idStr, path);
        this.onPathsChange(next);
      }
    } catch (e) {
      // 下载失败: 保留占位
    }
  }

  /** 解析行内渲染状态 (缓存查询集中在渲染前, 避免 @Builder 内多次 Map 访问) */
  cellState(seg: TextSegment, paths: Map<string, string>): EmojiCellState {
    return this.cellStateById(seg.customEmojiId, paths);
  }

  /** R63 N-2: 按 emoji id 解析渲染状态 (caption 等非 TextSegment 场景入口) */
  cellStateById(id: string, paths: Map<string, string>): EmojiCellState {
    const st = this.stickers.get(accountPrefix() + id);
    return {
      format: st ? st.format : '',
      fileId: st ? st.fileId : 0,
      width: st ? st.width : 0,
      height: st ? st.height : 0,
      path: paths.get(id) ?? ''
    };
  }
}

/**
 * caption 富文本分段纯函数 (从 TGCaptionText.ets 抽出)
 *
 * 职责: text + entities → 带样式片段数组 (bold/italic/underline/strikethrough/
 * code/text_link/url + R63 N-2 增补 spoiler/mention/text_mention/custom_emoji 共
 * 十一种; 按字符样式位图叠加, 重叠实体样式合并, 相邻同样式归并)。无 UI 无状态,
 * 供 TGCaptionText 渲染与链接收集共用。
 */
import { TGMessageEntity } from '@tgoh/core';

/** caption 富文本片段 (实体分段渲染结果; 简化实现: 实体样式 + 链接) */
export interface CaptionSegment {
  text: string;
  bold: boolean;
  italic: boolean;
  underline: boolean;
  strike: boolean;
  code: boolean;
  /** 非空 = 链接段 (text_link/url), 点击打开 */
  link: string;
  /** R63 N-2: 剧透段 (遮盖渲染, caption 点击整体揭示) */
  spoiler: boolean;
  /** R63 N-2: @提及段 (mention/text_mention, 链接色无下划线 — 同正文 PC_01 口径) */
  mention: boolean;
  /** R63 N-2: 自定义 emoji 段 (custom_emoji_id, 空=普通文本; webp/webm 缩略图 ImageSpan 渲染, tgs 回退原文) */
  customEmojiId: string;
}

/** caption 分段缓存 (模块级; 键 = 文本 + 实体指纹, 上限 64 条, 超限逐最旧) */
const CAPTION_SEG_CACHE_MAX = 64;
const captionSegCache: Map<string, CaptionSegment[]> = new Map<string, CaptionSegment[]>();

/**
 * text + entities → 带样式片段数组 (十一类实体: 七种基础样式 + spoiler/mention/
 * text_mention/custom_emoji; 按字符样式位图叠加, 重叠实体样式合并, 相邻同样式归并)
 */
export function buildCaptionSegments(text: string, entities: TGMessageEntity[]): CaptionSegment[] {
  // 缓存键: 文本 + 实体序列指纹 (同长 caption 编辑后实体序列可能不变, 但 offset/length/type/url
  // 组合变化必须失效缓存, 修: 编辑 caption 长度不变时显示旧文本、text_link 换目标后仍命中旧链接)
  let entFp = '';
  for (const e of entities) {
    entFp += e.offset + ':' + e.length + ':' + e.type + ':' + e.url + ':' + e.customEmojiStickerId + ';';
  }
  const key = text + '|' + entFp;
  const cached = captionSegCache.get(key);
  if (cached !== undefined) {
    return cached;
  }
  const segs: CaptionSegment[] = [];
  const n = text.length;
  if (n > 0) {
    // 每字符样式位图 (实体区间叠加; caption 文本短, 开销可忽略)
    const bold: boolean[] = new Array<boolean>(n).fill(false);
    const italic: boolean[] = new Array<boolean>(n).fill(false);
    const underline: boolean[] = new Array<boolean>(n).fill(false);
    const strike: boolean[] = new Array<boolean>(n).fill(false);
    const code: boolean[] = new Array<boolean>(n).fill(false);
    const spoiler: boolean[] = new Array<boolean>(n).fill(false);
    const mention: boolean[] = new Array<boolean>(n).fill(false);
    const links: string[] = new Array<string>(n).fill('');
    const emojiIds: string[] = new Array<string>(n).fill('');
    for (const e of entities) {
      // R63 N-2: 十一类支持实体 (七种基础 + spoiler/mention/text_mention/custom_emoji);
      // 其余 (hashtag/bot_command/blockquote 等) 仍忽略 — 正文链有完整实现, caption 保持精简
      if (e.type !== 'bold' && e.type !== 'italic' && e.type !== 'underline'
        && e.type !== 'strikethrough' && e.type !== 'code'
        && e.type !== 'text_link' && e.type !== 'url'
        && e.type !== 'spoiler' && e.type !== 'mention'
        && e.type !== 'text_mention' && e.type !== 'custom_emoji') {
        continue;
      }
      if (e.length <= 0) continue;
      const start = Math.max(0, e.offset);
      const end = Math.min(n, e.offset + e.length);
      if (start >= end) continue;
      const isBold = e.type === 'bold';
      const isItalic = e.type === 'italic';
      const isUnderline = e.type === 'underline';
      const isStrike = e.type === 'strikethrough';
      const isCode = e.type === 'code';
      const isSpoiler = e.type === 'spoiler';
      const isMention = e.type === 'mention' || e.type === 'text_mention';
      // url 实体无独立 url 字段, 以实体区间文本为链接目标
      const link = e.type === 'text_link' ? e.url : (e.type === 'url' ? text.substring(start, end) : '');
      const emojiId = e.type === 'custom_emoji' ? e.customEmojiStickerId : '';
      for (let i = start; i < end; i++) {
        if (isBold) bold[i] = true;
        if (isItalic) italic[i] = true;
        if (isUnderline) underline[i] = true;
        if (isStrike) strike[i] = true;
        if (isCode) code[i] = true;
        if (isSpoiler) spoiler[i] = true;
        if (isMention) mention[i] = true;
        if (link.length > 0) links[i] = link;
        if (emojiId.length > 0) emojiIds[i] = emojiId;
      }
    }
    // 相邻同样式字符合并为段
    let i = 0;
    while (i < n) {
      let j = i + 1;
      while (j < n && bold[j] === bold[i] && italic[j] === italic[i] && underline[j] === underline[i]
        && strike[j] === strike[i] && code[j] === code[i] && spoiler[j] === spoiler[i]
        && mention[j] === mention[i] && links[j] === links[i] && emojiIds[j] === emojiIds[i]) {
        j++;
      }
      segs.push({
        text: text.substring(i, j),
        bold: bold[i],
        italic: italic[i],
        underline: underline[i],
        strike: strike[i],
        code: code[i],
        link: links[i],
        spoiler: spoiler[i],
        mention: mention[i],
        customEmojiId: emojiIds[i]
      });
      i = j;
    }
  }
  if (captionSegCache.size >= CAPTION_SEG_CACHE_MAX) {
    const firstKey = captionSegCache.keys().next();
    if (!firstKey.done) {
      captionSegCache.delete(firstKey.value);
    }
  }
  captionSegCache.set(key, segs);
  return segs;
}

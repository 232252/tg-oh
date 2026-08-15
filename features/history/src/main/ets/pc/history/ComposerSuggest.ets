/**
 * Composer 输入栏联想/补全纯逻辑 (从 Composer.ets 抽出)
 *
 * 职责: 无状态纯函数 —— emoji 短码联想过滤、hashtag 文本采集与过滤、最近贴纸匹配、
 * @ 提及检测/成员过滤、inline bot username 解析、贴纸建议文本门槛判定。
 * 无 UI 无状态, 供 Composer 调用。原实现逐字迁移 (仅把 this.* 接收者改为参数/模块函数),
 * 行为零变化。定时器防抖与 @State 读写仍留在 Composer。
 */
import { EMOJI_SUGGEST } from './EmojiSuggestData';
import { isHashtagChar, isUsernameChar, normalizeEmoji } from './ComposerUtils';
import { hasEmoji } from './StickerPanelUtil';
import { StickerItem } from '@tgoh/core';
import { TGUser, TGMessage } from '@tgoh/core';

/** emoji 短码联想: 按查询词包含过滤内置表 (前 8 个去重; 无匹配返回空列表) */
export function computeEmojiSuggest(query: string): string[] {
  const q: string = query.toLowerCase();
  const out: string[] = [];
  const visited: Set<string> = new Set<string>();
  const keys: string[] = Object.keys(EMOJI_SUGGEST);
  for (const k of keys) {
    if (k.indexOf(q) >= 0) {
      const e: string = EMOJI_SUGGEST[k];
      if (visited.has(e)) continue;
      visited.add(e);
      out.push(e);
      if (out.length >= 8) break;
    }
  }
  return out;
}

/** hashtag 联想: 从会话最近消息提取 (text+mediaCaption, 最近优先去重取前 8; 无匹配返回空列表) */
export function scanHashtagSuggestions(msgs: TGMessage[], query: string): string[] {
  const q: string = query.toLowerCase();
  const out: string[] = [];
  const visited: Set<string> = new Set<string>();
  // 消息列表尾部为最新, 从新到旧扫描 (历史消息已达 8 个即停)
  for (let i = msgs.length - 1; i >= 0; i--) {
    collectHashtags(msgs[i].text, q, visited, out);
    collectHashtags(msgs[i].mediaCaption, q, visited, out);
    if (out.length >= 8) break;
  }
  return out;
}

/** 从单条文本提取 hashtag 并过滤查询词 (大小写不敏感包含匹配, 去重; 结果累积到 out) */
export function collectHashtags(src: string, q: string, visited: Set<string>, out: string[]): void {
  if (src.length === 0) return;
  let idx: number = 0;
  while (out.length < 8) {
    const at: number = src.indexOf('#', idx);
    if (at < 0) break;
    idx = at + 1;
    let end: number = idx;
    while (end < src.length && isHashtagChar(src.charAt(end))) {
      end++;
    }
    const tag: string = src.substring(idx, end);
    if (tag.length === 0) continue;
    const key: string = tag.toLowerCase();
    if (visited.has(key)) continue;
    if (q.length > 0 && key.indexOf(q) < 0) continue;
    visited.add(key);
    out.push(tag);
  }
}

/** 贴纸建议匹配: 最近贴纸中 emoji 精确匹配 (VS16 归一化; tdesktop getListByEmoji 语义; 前 8 个) */
export function matchRecentStickers(recent: StickerItem[], key: string): StickerItem[] {
  const out: StickerItem[] = [];
  for (const it of recent) {
    if (it.emoji.length > 0 && normalizeEmoji(it.emoji) === key) {
      out.push(it);
      if (out.length >= 8) break;
    }
  }
  return out;
}

/** @ 提及检测: 返回文本中可触发的 @ 位置 (-1 = 不触发; 仅当 @ 是当前词开头且其后无空格/换行) */
export function findMentionAt(v: string): number {
  const at: number = v.lastIndexOf('@');
  if (at < 0) return -1;
  // @ 前面不能是邮箱等场景: 仅当 @ 是当前"词"的开头 (前面是空格或开头)
  if (at > 0 && v.charAt(at - 1) !== ' ' && v.charAt(at - 1) !== '\n') return -1;
  // 如果 @ 之后已输入到空格, 关闭
  const after: string = v.substring(at + 1);
  if (after.indexOf(' ') >= 0 || after.indexOf('\n') >= 0) return -1;
  return at;
}

/** 群成员过滤 (大小写不敏感包含匹配 名+姓; 空查询全量返回) */
export function filterMentionMembers(members: TGUser[], query: string): TGUser[] {
  const q: string = query.toLowerCase();
  const filtered: TGUser[] = [];
  for (const u of members) {
    const full: string = (u.firstName + ' ' + u.lastName).trim().toLowerCase();
    if (q.length === 0 || full.indexOf(q) >= 0) {
      filtered.push(u);
    }
  }
  return filtered;
}

/** emoji ':' 前缀检测: 返回可触发的 ':' 位置 (-1 = 不触发; 词首 ':' 且其后无空格/换行, 与词首 '#' 互斥) */
export function findEmojiColonAt(v: string): number {
  const at: number = v.lastIndexOf(':');
  if (at < 0) return -1;
  // ':' 须为当前词开头 (前面是空格/换行/开头), 避免 12:30 / ::smile 触发
  if (at > 0 && v.charAt(at - 1) !== ' ' && v.charAt(at - 1) !== '\n') return -1;
  // 互斥 — ':' 之后出现词首 '#' → hashtag 联想优先, emoji 不弹
  const hashAfter: number = v.indexOf('#', at + 1);
  if (hashAfter >= 0 && (v.charAt(hashAfter - 1) === ' ' || v.charAt(hashAfter - 1) === '\n')) return -1;
  // 短码后不能有空格/换行
  const after: string = v.substring(at + 1);
  if (after.indexOf(' ') >= 0 || after.indexOf('\n') >= 0) return -1;
  return at;
}

/** hashtag '#' 前缀检测: 返回可触发的 '#' 位置 (-1 = 不触发; 词首 '#' 且其后无空格/换行, 与词首 ':' 互斥) */
export function findHashtagAt(v: string): number {
  const at: number = v.lastIndexOf('#');
  if (at < 0) return -1;
  // '#' 须为当前词开头 (前面是空格/换行/开头), 避免 #a#b / 网址 hash 片段触发
  if (at > 0 && v.charAt(at - 1) !== ' ' && v.charAt(at - 1) !== '\n') return -1;
  // 互斥: '#' 之后出现词首 ':' → emoji 联想优先, hashtag 不弹
  const colonAfter: number = v.indexOf(':', at + 1);
  if (colonAfter >= 0 && (v.charAt(colonAfter - 1) === ' ' || v.charAt(colonAfter - 1) === '\n')) return -1;
  // 查询词后不能有空格/换行
  const after: string = v.substring(at + 1);
  if (after.indexOf(' ') >= 0 || after.indexOf('\n') >= 0) return -1;
  return at;
}

/** inline bot username 解析: 文本首字符 @ 且 token 合法 → 返回 @ 后首词, 否则空串 (含字符校验) */
export function parseInlineUsername(v: string): string {
  // 仅首字符 @ 激活 (tdesktop: inline 模式只在文本开头)
  if (!v.startsWith('@')) return '';
  // 提取首个 token (@username 到空格/换行前)
  const rest: string = v.substring(1);
  const sp: number = rest.indexOf(' ');
  const nl: number = rest.indexOf('\n');
  let sep: number = -1;
  if (sp >= 0 && nl >= 0) sep = Math.min(sp, nl);
  else sep = sp >= 0 ? sp : nl;
  const username: string = sep >= 0 ? rest.substring(0, sep) : rest;
  if (username.length === 0) return '';
  // 校验 username 合法
  for (let i = 0; i < username.length; i++) {
    if (!isUsernameChar(username.charAt(i))) return '';
  }
  return username;
}

/** 贴纸建议文本门槛: 非空且不含空格/换行 (整段文本为单个 emoji 的可能性) */
export function isStickerSuggestText(v: string): boolean {
  // 快速排除: 空/含空格或换行 (非单 emoji 段) 不必起定时器
  return v.length > 0 && v.indexOf(' ') < 0 && v.indexOf('\n') < 0;
}

/** 文本是否含 emoji (复用 StickerPanelUtil.hasEmoji 统一逐码点判定, 不依赖正则避免 ArkTS 编译差异;
 *  服务端贴纸建议分支门槛) */
export function isEmojiText(v: string): boolean {
  return hasEmoji(v);
}

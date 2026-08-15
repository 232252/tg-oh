// R64-2a: 自 pc/history/HistoryHtml.ets 迁入 (纯移动)
/**
 * 消息文本 → HTML 纯函数 (从 HistoryPanel.ets 抽出)
 *
 * 职责: Telegram 消息实体 (entities) → HTML 标签转换 + HTML 特殊字符转义。
 * 无 UI 无状态, 供 HistoryPanel 复制消息到剪贴板时生成富文本 HTML。
 *
 * 实现要点:
 * 1. 在**原文**上按实体边界切分为原子段, 每段 inner 单独 escapeHtml 后拼接
 *    (不做"先全文转义再按原文偏移切片", 避免 & < > " 转义导致偏移错位);
 * 2. 重叠/同区间实体: 被多个实体覆盖的段按固定顺序 (bold→italic→underline→
 *    strikethrough→code→pre→text_link→spoiler→blockquote) 由内向外包裹,
 *    保证标签合法嵌套、不交叉闭合。
 * 3. 换行保真: 非 pre/code 段的 \n → <br> (多行消息粘贴到富文本编辑器不折叠成一行);
 *    pre/code 段内换行由 HTML 语义天然保留, 不插 <br> (否则双行距)。
 */
import { TGMessageEntity } from '@tgoh/core';

/** HTML 特殊字符转义 */
export function escapeHtml(s: string): string {
  return s.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;').replace(/"/g, '&quot;');
}

/** 同区间/重叠实体固定包裹顺序 (先出现者在内层) */
const WRAP_ORDER: string[] = ['bold', 'italic', 'underline', 'strikethrough', 'code', 'pre', 'text_link', 'spoiler', 'blockquote'];

/** 纯文本 + 实体 → HTML (Telegram entities → HTML tags) */
export function textToHtml(text: string, entities: TGMessageEntity[]): string {
  if (entities.length === 0) return escapeHtml(text).replace(/\n/g, '<br>');
  // 过滤非法实体: 越界或空区间直接丢弃
  const valid: TGMessageEntity[] = [];
  for (const e of entities) {
    if (e.offset >= 0 && e.length > 0 && e.offset + e.length <= text.length) {
      valid.push(e);
    }
  }
  if (valid.length === 0) return escapeHtml(text).replace(/\n/g, '<br>');
  // 收集所有实体边界点 (含 0 与 text.length, 保证实体外的文本段也进入输出),
  // 排序去重后把原文切成互不重叠的原子段
  const bounds: number[] = [0, text.length];
  for (const e of valid) {
    bounds.push(e.offset);
    bounds.push(e.offset + e.length);
  }
  bounds.sort((a: number, b: number): number => a - b);
  const pts: number[] = [];
  for (const b of bounds) {
    if (pts.length === 0 || pts[pts.length - 1] !== b) {
      pts.push(b);
    }
  }
  // 逐段输出: 段文本单独转义, 再按固定顺序套上覆盖本段的所有实体标签
  let html = '';
  for (let i = 0; i < pts.length - 1; i++) {
    const segStart = pts[i];
    const segEnd = pts[i + 1];
    if (segEnd <= segStart) continue;
    const seg = text.substring(segStart, segEnd);
    if (seg.length === 0) continue;
    let inner = escapeHtml(seg);
    // 换行保真: pre/code 段内换行由 HTML 语义保留, 其余段 \n → <br>
    if (seg.indexOf('\n') >= 0) {
      let inPreCode = false;
      for (const ent of valid) {
        if ((ent.type === 'pre' || ent.type === 'code') && ent.offset <= segStart && segEnd <= ent.offset + ent.length) {
          inPreCode = true;
          break;
        }
      }
      if (!inPreCode) {
        inner = inner.replace(/\n/g, '<br>');
      }
    }
    for (const type of WRAP_ORDER) {
      for (const ent of valid) {
        if (ent.type === type && ent.offset <= segStart && segEnd <= ent.offset + ent.length) {
          switch (type) {
            case 'bold': inner = '<b>' + inner + '</b>'; break;
            case 'italic': inner = '<i>' + inner + '</i>'; break;
            case 'underline': inner = '<u>' + inner + '</u>'; break;
            case 'strikethrough': inner = '<s>' + inner + '</s>'; break;
            case 'code': inner = '<code>' + inner + '</code>'; break;
            case 'pre': inner = '<pre>' + inner + '</pre>'; break;
            case 'text_link': inner = '<a href="' + escapeHtml(ent.url) + '">' + inner + '</a>'; break;
            case 'spoiler': inner = '<span class="spoiler">' + inner + '</span>'; break;
            case 'blockquote': inner = '<blockquote>' + inner + '</blockquote>'; break;
          }
        }
      }
    }
    html += inner;
  }
  return html;
}

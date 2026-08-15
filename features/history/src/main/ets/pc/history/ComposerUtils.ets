/**
 * Composer 输入栏纯工具函数 (从 Composer.ets 抽出)
 *
 * 职责: 无状态纯函数 —— emoji/hashtag/username 字符判定、贴纸解析、格式化 (时长/标签)、
 * 会话类型判定。无 UI 无状态, 供 Composer 及其子组件 (TGComposePanel 等) 调用。
 * 原实现逐字迁移 (仅把 this.* 接收者改为参数/模块函数), 行为零变化。
 */
import { StickerItem } from '@tgoh/core';
import { parseStickers } from './StickerPanelUtil';
import { Dialogs } from '@tgoh/core';
import { ComposeState } from '@tgoh/core';

/** emoji 归一化: 去掉 VS16 变体选择符 (U+FE0F), 兼容 ❤ vs ❤️ 等写法差异 */
export function normalizeEmoji(s: string): string {
  let out: string = '';
  for (let i = 0; i < s.length; i++) {
    if (s.charCodeAt(i) !== 0xFE0F) {
      out += s.charAt(i);
    }
  }
  return out;
}

/** TDLib Sticker 对象数组 → StickerItem[] (getRecentStickers/searchStickersByEmoji 响应;
 *  统一映射 → StickerPanelUtil.parseStickers, 仅 set_id 取值位置合并: 嵌套优先、顶层回退) */
export function parseRecentStickers(raw: Record<string, Object>[]): StickerItem[] {
  return parseStickers(raw);
}

/** 话题字符: 数字/ASCII 字母/下划线/非 ASCII 字符 (含中文等非拉丁字母) */
export function isHashtagChar(c: string): boolean {
  const code: number = c.charCodeAt(0);
  if (code >= 48 && code <= 57) return true;   // 0-9
  if (code >= 65 && code <= 90) return true;   // A-Z
  if (code >= 97 && code <= 122) return true;  // a-z
  if (c === '_') return true;
  return code > 127;
}

/** 用户名合法字符 (对照 isHashtagChar 的同构判断, tdesktop username 规则) */
export function isUsernameChar(c: string): boolean {
  const code: number = c.charCodeAt(0);
  if (code >= 48 && code <= 57) return true;   // 0-9
  if (code >= 65 && code <= 90) return true;   // A-Z
  if (code >= 97 && code <= 122) return true;  // a-z
  return c === '_';
}

/** 录音时长格式化 (mm:ss / ss) */
export function voiceTimeLabel(durationMs: number): string {
  const total: number = Math.floor(durationMs / 1000);
  const m: number = Math.floor(total / 60);
  const s: number = total % 60;
  return m > 0 ? m + ':' + (s < 10 ? '0' : '') + s : s + 's';
}

/** 回复/编辑预览条标签 ('回复' / '编辑' / 空) */
export function composeLabel(state: ComposeState, rs: (key: string, fallback: string) => string = (k: string, f: string): string => f): string {
  if (state.mode === 1) return state.quoteMode ? rs('quote', '引用') : rs('reply', '回复');
  if (state.mode === 2) return rs('edit', '编辑');
  return '';
}

/** 当前会话是否为频道 (无声发送开关仅频道显示, PC 行为) */
export function isChannelChat(): boolean {
  const dlg = Dialogs.getInstance().getSelected();
  return dlg !== undefined && dlg.isChannel;
}

/** 判断当前会话是否为Bot私聊 */
export function isBotChat(): boolean {
  const dlg = Dialogs.getInstance().getSelected();
  return dlg !== undefined && dlg.__tdUser !== undefined && dlg.__tdUser.isBot;
}

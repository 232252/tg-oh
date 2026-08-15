/**
 * PC 风时间/数量格式化 (对齐 tdesktop lang 语义)
 * 双语化 — zh 保持手写格式零回归, en 日期字段经 EN_MONTHS 手写缩写 (替代弃用的
 *   i18n.DateTimeFormat; 混合方案, 相对日/计数/时长无 i18n 等价物保留手写)。
 *   签名不变, 调用方零改动。
 *
 * 【R25 FIX-comments 决策: 双语代码豁免, 不资源化】
 * relDay/fmtMonthDay/fmtFullDateSlash/fmtFullDateCn 等经 isEnglish() 分支在代码内按语言
 * 直接输出 zh/en 文案 ('昨天'/'今天'/'月'/'日'/'年' 等), 属"运行时按语言计算的格式串"而非
 * 静态 UI 文案, 不转 $r()/rs() 资源:
 * 1. 日期格式 (顺序/分隔符/月份缩写) 是格式规则而非翻译句, 资源化无法表达 zh 零回归
 *    + en EN_MONTHS 的混合语义 — 资源系统面向 UI 展示文案, 不承载格式化规则;
 * 2. 相对日 (昨天/今天/Today/Yesterday) 无 i18n API 等价物 (见 relDay 注释), 双语硬编码
 *    是贴近 tdesktop lang 语义的取舍;
 * 3. 计数/时长/进度 ('999+'/'m:ss'/'h:mm:ss') 为数字格式串, 语言无关。
 * 复扫工具命中本文件的中文字面量均属此"设计性跳过"类别, 非资源化缺口。
 */
import { AppConfig } from '@tgoh/core';

/** 是否英文界面 (AppConfig.language === 'en'; 资源语言由 setAppPreferredLanguage 同步) */
function isEnglish(): boolean {
  return AppConfig.getInstance().language === 'en';
}

/** 相对日文案 (i18n 无相对日 API, 双语硬编码) */
function relDay(yesterday: boolean): string {
  if (isEnglish()) return yesterday ? 'Yesterday' : 'Today';
  return yesterday ? '昨天' : '今天';
}

/** en 月份缩写 (替代弃用的 intl.DateTimeFormat; 与 en-US short month 输出一致) */
const EN_MONTHS: string[] = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];

/** 月日: zh '6月5日' / en 'Jun 5' */
function fmtMonthDay(d: Date): string {
  if (!isEnglish()) return (d.getMonth() + 1) + '月' + d.getDate() + '日';
  return EN_MONTHS[d.getMonth()] + ' ' + d.getDate();
}

/** 完整日期(斜杠): zh 'yyyy/M/d' / en 'Jun 5, 2026' (会话列更早日期) */
function fmtFullDateSlash(d: Date): string {
  if (!isEnglish()) return d.getFullYear() + '/' + (d.getMonth() + 1) + '/' + d.getDate();
  return EN_MONTHS[d.getMonth()] + ' ' + d.getDate() + ', ' + d.getFullYear();
}

/** 完整日期(年, 中文式): zh 'yyyy年M月d日' / en 'Jun 5, 2026' (消息区日期分隔更早日期) */
function fmtFullDateCn(d: Date): string {
  if (!isEnglish()) return d.getFullYear() + '年' + (d.getMonth() + 1) + '月' + d.getDate() + '日';
  return EN_MONTHS[d.getMonth()] + ' ' + d.getDate() + ', ' + d.getFullYear();
}

/** 会话列时间: 今天→HH:mm, 昨天→'昨天/Yesterday', 今年→M月d日(Jun 5), 更早→yyyy/M/d(Jun 5, 2026) */
export function formatDialogTime(ts: number): string {
  if (ts <= 0) return '';
  const d = new Date(ts * 1000);
  const now = new Date();
  const sameDay = d.getFullYear() === now.getFullYear() && d.getMonth() === now.getMonth() && d.getDate() === now.getDate();
  if (sameDay) {
    return pad(d.getHours()) + ':' + pad(d.getMinutes());
  }
  const yesterday = new Date(now.getTime() - 86400000);
  const isYest = d.getFullYear() === yesterday.getFullYear() && d.getMonth() === yesterday.getMonth() && d.getDate() === yesterday.getDate();
  if (isYest) return relDay(true);
  if (d.getFullYear() === now.getFullYear()) {
    return fmtMonthDay(d);
  }
  return fmtFullDateSlash(d);
}

/** 消息区日期分隔: 今天/昨天/M月d日/yyyy年M月d日 (en: Today/Yesterday/Jun 5/Jun 5, 2026) */
export function formatHistoryDate(ts: number): string {
  if (ts <= 0) return '';
  const d = new Date(ts * 1000);
  const now = new Date();
  const sameDay = d.getFullYear() === now.getFullYear() && d.getMonth() === now.getMonth() && d.getDate() === now.getDate();
  if (sameDay) return relDay(false);
  const yesterday = new Date(now.getTime() - 86400000);
  const isYest = d.getFullYear() === yesterday.getFullYear() && d.getMonth() === yesterday.getMonth() && d.getDate() === yesterday.getDate();
  if (isYest) return relDay(true);
  if (d.getFullYear() === now.getFullYear()) {
    return fmtMonthDay(d);
  }
  return fmtFullDateCn(d);
}

/** 消息气泡时间: HH:mm */
export function formatClock(ts: number): string {
  if (ts <= 0) return '';
  const d = new Date(ts * 1000);
  return pad(d.getHours()) + ':' + pad(d.getMinutes());
}

/** 未读数: >999 显示 999+ */
export function formatCount(n: number): string {
  if (n <= 0) return '';
  if (n > 999) return '999+';
  return String(n);
}

/** 时长: 秒 → m:ss (>=1h: h:mm:ss) */
export function formatDuration(seconds: number): string {
  if (seconds <= 0) return '0:00';
  const s = Math.floor(seconds);
  const h = Math.floor(s / 3600);
  const m = Math.floor((s % 3600) / 60);
  const sec = s % 60;
  if (h > 0) {
    return h + ':' + pad(m) + ':' + pad(sec);
  }
  return m + ':' + pad(sec);
}

/** 播放进度位置: ms → m:ss */
export function formatPosMs(ms: number): string {
  return formatDuration(Math.floor(ms / 1000));
}

/** 双段播放时间 (已播 / 总时长, tdesktop FormatPlayedText 语义): 语音/音乐暂停态 '0:12 / 0:32' */
export function formatPlayed(playedMs: number, totalMs: number): string {
  return formatPosMs(playedMs) + ' / ' + formatPosMs(totalMs);
}

function pad(n: number): string {
  return n < 10 ? '0' + n : String(n);
}

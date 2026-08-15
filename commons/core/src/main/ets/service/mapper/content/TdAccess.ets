// TDLib JSON 访问器 / 文件工具 — 自 R16 拆分 (FIX-P4-2)
// 原 mapper/Media.ets 私有工具 (str/num64/num/obj/bool/arr/tdType、TDSizeInfo/
// sizeFromSizes/thumbSizeFromSizes、TDSenderRef/senderRefsOf、fileToLocalPath/
// fileIdOf/diceStickerOf/thumbFromSizes、formatAmount/currencyLabel; 原 Media.ets
// :16-223/:1414-1439) 迁出为共享纯函数模块。fillContent 按媒体类型拆分至
// service/mapper/content/{Photo,Video,Document,Audio,Other}.ets 后, 各 content 文件
// 与本文件共用访问器 (避免各文件自包含副本与 content 回引 Media.ets 成环)。
// 行为与原文件逐字节一致 (零行为变更)。

export function str(v: Object | undefined): string {
  return v === undefined ? '' : (v as string);
}

/** int64 数值解析: TDLib JSON 中 int64 为字符串 (如 media_album_id/custom_emoji_id), int53 为数字 */
export function num64(v: Object | undefined): number {
  if (v === undefined) return 0;
  if (typeof v === 'number') return isNaN(v) ? 0 : v;
  if (typeof v === 'string') {
    const n = Number(v);
    return Number.isFinite(n) ? n : 0;
  }
  return 0;
}

export function num(v: Object | undefined): number {
  if (v === undefined) return 0;
  const n = v as number;
  return typeof n === 'number' && !isNaN(n) ? n : 0;
}

export function bool(v: Object | undefined): boolean {
  if (v === undefined) return false;
  return v as boolean === true;
}

export function obj(v: Object | undefined): Record<string, Object> | undefined {
  if (v === undefined) return undefined;
  return v as Record<string, Object>;
}

export function arr(v: Object | undefined): Record<string, Object>[] {
  if (v === undefined) return [];
  const a = v as Record<string, Object>[];
  return Array.isArray(a) ? a : [];
}

export function tdType(v: Object | undefined): string {
  const o = obj(v);
  return o ? str(o['@type']) : '';
}
/** 投票最近投票者 sender 摘要 (MessageSender tl:2813/2816: user/chat 二选一; J-04 PC_12 新增) */
export interface TDSenderRef {
  senderType: string;   // 'messageSenderUser' | 'messageSenderChat'
  senderId: number;
}

/** vector<MessageSender> → TDSenderRef[] (tl:711/456 recent_voter_ids; 匿名投票 TDLib 返回空) */
export function senderRefsOf(v: Object | undefined): TDSenderRef[] {
  const out: TDSenderRef[] = [];
  const a = arr(v);
  for (let i = 0; i < a.length; i++) {
    const rec = a[i];
    const t = str(rec['@type']);
    if (t === 'messageSenderUser') {
      out.push({ senderType: t, senderId: num(rec['user_id']) });
    } else if (t === 'messageSenderChat') {
      out.push({ senderType: t, senderId: num(rec['chat_id']) });
    }
  }
  return out;
}

/**
 * TDLib file → 本地路径 (仅已下载完成的本地文件有效)。
 * TDLib 的文件下载走 downloadFile + remote.id, 与自研 MTProto 分片下载不兼容,
 * 故此处只提取 local.path (已下载的本地文件) 与尺寸信息。
 * F08-b: 补 is_downloading_completed 校验 — 下载中/未开始的文件 local.path 已占位但不可用,
 * 返回空串, 防下载中文件被当作已完成使用 (UI 按 fileId 走 MediaStore 下载后回填路径)。
 */
export function fileToLocalPath(f: Record<string, Object> | undefined): string {
  if (!f) return '';
  const local = obj(f['local']);
  if (!local || !bool(local['is_downloading_completed'])) return '';
  return str(local['path']);
}

/** TDLib photoSize 提取结果 */
export interface TDSizeInfo {
  width: number;
  height: number;
  size: number;
  path: string;
  fileId: number;
}

export function sizeFromSizes(sizes: Record<string, Object>[]): TDSizeInfo {
  const out: TDSizeInfo = { width: 0, height: 0, size: 0, path: '', fileId: 0 };
  for (const sz of sizes) {
    const ww = num(sz['width']), hh = num(sz['height']);
    if (ww > out.width && hh > out.height) {
      out.width = ww; out.height = hh;
      out.size = num(sz['size']);
      const photo = obj(sz['photo']);
      if (photo) {
        const lp = fileToLocalPath(photo);
        if (lp !== '') out.path = lp;
        out.fileId = num(photo['id']);
      }
    }
  }
  return out;
}

/** 从 file 对象提取 TDLib file.id (下载用) */
export function fileIdOf(f: Record<string, Object> | undefined): number {
  return f ? num(f['id']) : 0;
}

/** 语音/视频消息转录结果 (speechRecognitionResult* 解析输出, 供 Audio/Video mapper 共用) */
export interface SpeechResult {
  /** ''=无结果 | 'pending'=识别中 | 'text'=有文本 | 'error'=失败 */
  state: string;
  /** 识别文本 (pending 为 partial_text, error/无结果为空串) */
  text: string;
}

/** 转录结果解析 (tl:7291-7297 speechRecognitionResultPending{partial_text}/Text{text}/Error{error};
 *  voiceNote/videoNote 的 speech_recognition_result 通用, recognizeSpeech 触发后经
 *  updateMessageContent 回填 — 解析为空态 (state='') 表示未转写/无结果) */
export function speechResultOf(sr: Record<string, Object> | undefined): SpeechResult {
  const out: SpeechResult = { state: '', text: '' };
  if (!sr) return out;
  const st = str(sr['@type']);
  if (st === 'speechRecognitionResultText') {
    out.state = 'text';
    out.text = str(sr['text']);
  } else if (st === 'speechRecognitionResultPending') {
    out.state = 'pending';
    out.text = str(sr['partial_text']);
  } else if (st === 'speechRecognitionResultError') {
    out.state = 'error';
  }
  return out;
}

/** DiceStickers 多态 → 动画 sticker 对象 (tl:7263 diceStickersRegular{sticker} / tl:7271 diceStickersSlotMachine{background,lever,left_reel,center_reel,right_reel})。
 *  老虎机无 sticker 字段, 取 left_reel (转轮动画) 作滚动/结果动画源 (完整五贴纸组合由 diceSlotPartsOf 供
 *  R18B 38-5 组合渲染); 未知变体=undefined。 */
export function diceStickerOf(ds: Record<string, Object>): Record<string, Object> | undefined {
  if (str(ds['@type']) === 'diceStickersSlotMachine') {
    return obj(ds['left_reel']);
  }
  return obj(ds['sticker']);
}

/** DiceStickers 是否为老虎机变体 (diceStickersSlotMachine tl:7271; 普通骰子 diceStickersRegular tl:7263)。
 *  调用方 (mapper) 据此取五贴纸部件做组合渲染; 非老虎机返回 false。 */
export function isSlotMachineDice(ds: Record<string, Object> | undefined): boolean {
  return !!ds && str(ds['@type']) === 'diceStickersSlotMachine';
}

/** 取缩略图 file.id (列表显示用小图省流量, 查看器再下原图)。
 *  TDLib photo.sizes[].type 优先级: s(最小) < m < x < y < w。 */
export function thumbFromSizes(sizes: Record<string, Object>[]): number {
  const order: string[] = ['s', 'm', 'x', 'y', 'w'];
  let best: number = 0;
  let bestIdx: number = -1;
  for (const sz of sizes) {
    const t = str(sz['type']);
    const idx = order.indexOf(t);
    if (idx >= 0 && (bestIdx < 0 || idx < bestIdx)) {
      const photo = obj(sz['photo']);
      if (photo) {
        const fid = num(photo['id']);
        if (fid > 0) {
          best = fid;
          bestIdx = idx;
        }
      }
    }
  }
  return best;
}

/** 取缩略图 size 信息 (列表 mediaUrl 用; 与 thumbFromSizes 同优先级 s<m<x<y<w):
 *  fileId 供下载链路, path 仅已下载完成时非空 (F08-b), 尺寸供占位宽高比。 */
export function thumbSizeFromSizes(sizes: Record<string, Object>[]): TDSizeInfo {
  const out: TDSizeInfo = { width: 0, height: 0, size: 0, path: '', fileId: 0 };
  const order: string[] = ['s', 'm', 'x', 'y', 'w'];
  let bestIdx: number = -1;
  for (const sz of sizes) {
    const t = str(sz['type']);
    const idx = order.indexOf(t);
    if (idx >= 0 && (bestIdx < 0 || idx < bestIdx)) {
      const photo = obj(sz['photo']);
      if (!photo) continue;
      const fid = num(photo['id']);
      if (fid <= 0) continue;
      out.fileId = fid;
      out.path = fileToLocalPath(photo);
      out.width = num(sz['width']);
      out.height = num(sz['height']);
      bestIdx = idx;
    }
  }
  return out;
}
/** 金额显示: TDLib 金额为最小单位 (分), 转可读格式 (tl: labeledPricePart.amount)。
 *  XTR (Telegram Stars) 以整星计量无小数位 (tl:5090 star_count), 需跳过 /100。 */
export function formatAmount(amount: number, isXtr: boolean = false): string {
  if (isXtr) return String(amount);
  if (amount <= 0) return '0';
  const major = Math.floor(amount / 100);
  const minor = amount % 100;
  if (minor === 0) return String(major);
  const minorStr = minor < 10 ? '0' + String(minor) : String(minor);
  return major + '.' + minorStr;
}

/** 货币代码 → 符号 (Telegram 常用货币 ISO 4217 → 可读符号) */
export function currencyLabel(code: string): string {
  switch (code) {
    case 'USD': return '$';
    case 'EUR': return '€';
    case 'RUB': return '₽';
    case 'GBP': return '£';
    case 'CNY': case 'RMB': return '¥';
    case 'JPY': return '¥';
    case 'KRW': return '₩';
    case 'INR': return '₹';
    case 'XTR': return '⭐';  // Telegram Stars
    case 'TON': return '💎';
    default: return code.length > 0 ? code : '';
  }
}

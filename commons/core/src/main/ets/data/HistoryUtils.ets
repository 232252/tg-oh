/**
 * History 数据层纯函数工具 (从 History.ets 尾部拆出, S 系列拆分延续)
 *
 * 职责: 无 this 依赖的纯函数 — 编辑预填格式还原 (entities→markdown)、
 * 估算语音波形生成 (5-bit base64)。供 History 单例与未来调用方复用。
 */
import { TGMessageEntity } from '../model/Models';

/** 实体类型 → markdown 成对标记 (仅 parseRichText 可往返的类型; 其余类型不还原, 编辑时保持纯文本) */
function markdownPairOf(type: string): string[] | undefined {
  if (type === 'bold') return ['**', '**'];
  if (type === 'italic') return ['__', '__'];
  if (type === 'underline') return ['<u>', '</u>'];
  if (type === 'strikethrough') return ['~~', '~~'];
  if (type === 'spoiler') return ['||', '||'];
  if (type === 'code') return ['`', '`'];
  if (type === 'pre') return ['```', '```'];
  return undefined;
}

/** 编辑预填格式还原 (parseRichText 逆函数, PC_25 B3):
 *  按实体区间递归插入 markdown 标记, 嵌套实体由外层向内层逐层包裹 (与 parseRichText 解析次序兼容) */
export function entitiesToMarkdown(text: string, ents: TGMessageEntity[]): string {
  return entitiesToMarkdownRange(text, 0, text.length, ents);
}

function entitiesToMarkdownRange(text: string, from: number, to: number, ents: TGMessageEntity[]): string {
  // 段内取起点最早、区间最长的可还原实体 (外层优先, 嵌套由递归逐层包裹)
  let best: TGMessageEntity | undefined = undefined;
  for (const e of ents) {
    if (e.offset >= from && e.offset + e.length <= to && e.length > 0
      && markdownPairOf(e.type) !== undefined) {
      if (best === undefined || e.offset < best.offset || (e.offset === best.offset && e.length > best.length)) {
        best = e;
      }
    }
  }
  if (best === undefined) {
    return text.substring(from, to);
  }
  const pair = markdownPairOf(best.type);
  if (pair === undefined) {
    return text.substring(from, to);
  }
  // 前/实体/后 三段递归 (区间严格缩小, 保证终止);
  // inner 段剔除已选实体 (防同一实体被 inner 段再次选中导致无限递归)
  const before = entitiesToMarkdownRange(text, from, best.offset, ents);
  const innerEnts: TGMessageEntity[] = ents.filter((e: TGMessageEntity): boolean => e !== best);
  const inner = entitiesToMarkdownRange(text, best.offset, best.offset + best.length, innerEnts);
  const after = entitiesToMarkdownRange(text, best.offset + best.length, to, ents);
  return before + pair[0] + inner + pair[1] + after;
}

/**
 * 生成估算语音波形 (5-bit 打包 base64)
 * 已知限制 (估算, R52 P3 标注): AVRecorder 不提供 PCM 回调, 无法精确计算波形 —
 * PC 端 (tdesktop) 为真实波形, 本实现仅视觉近似。
 * 采用随机+衰减模拟: 开头较响、中间平稳、结尾渐弱, 视觉效果接近真人语音。
 * 后续 AVRecorder 能力增强 (提供 PCM 回调) 时, 替换本函数为真实波形计算即可。
 * 参数: durationMs 录音时长 (ms)
 */
export function generateEstimatedWaveform(durationMs: number): string {
  // 每 100ms 一段, 至少 1 段, 最多 64 段 (Telegram 标准)
  const segCount = Math.max(1, Math.min(64, Math.round(durationMs / 100)));
  const samples: number[] = [];
  // 简单伪随机种子 (基于时长)
  let seed = durationMs & 0xFFFF;
  const nextRand = (): number => {
    seed = (seed * 1103515245 + 12345) & 0x7FFFFFFF;
    return (seed >> 16) & 0x1F; // 0-31
  };
  for (let i = 0; i < segCount; i++) {
    const progress = i / segCount;
    // 包络: 开始渐强, 中间平稳, 结尾渐弱
    let envelope = 1.0;
    if (progress < 0.1) {
      envelope = progress / 0.1;
    } else if (progress > 0.85) {
      envelope = (1.0 - progress) / 0.15;
    }
    envelope = Math.max(0.1, Math.min(1.0, envelope));
    const raw = nextRand();
    // 混合: 70% 包络缩放 + 30% 随机
    const value = Math.min(31, Math.round(raw * envelope * 0.7 + nextRand() * 0.3));
    samples.push(Math.max(2, value)); // 最小 2 避免静音感
  }
  // 5-bit 打包 (用 number[] 避免 ArkTS 索引赋值限制)
  const totalBits = samples.length * 5;
  const byteCount = Math.ceil(totalBits / 8);
  const byteArr: number[] = new Array(byteCount).fill(0);
  let bitIndex = 0;
  for (const s of samples) {
    for (let b = 4; b >= 0; b--) {
      const bit = (s >> b) & 1;
      const byteIdx = Math.floor(bitIndex / 8);
      const bitOffset = 7 - (bitIndex % 8);
      if (bit) {
        byteArr[byteIdx] = byteArr[byteIdx] | (1 << bitOffset);
      }
      bitIndex++;
    }
  }
  // Base64
  return numArrToBase64(byteArr);
}

/** number[] → Base64 (纯 ArkTS, 避免 Uint8Array/字符串索引访问) */
function numArrToBase64(byteArr: number[]): string {
  const lookup = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
  const len = byteArr.length;
  const outLen = Math.ceil(len / 3) * 4;
  const parts: string[] = new Array(outLen);
  let outIdx = 0;
  for (let i = 0; i < len; i += 3) {
    const b0 = byteArr[i] & 0xFF;
    const b1 = (i + 1 < len) ? byteArr[i + 1] & 0xFF : 0;
    const b2 = (i + 2 < len) ? byteArr[i + 2] & 0xFF : 0;
    parts[outIdx] = lookup.charAt((b0 >> 2) & 0x3F);
    outIdx++;
    parts[outIdx] = lookup.charAt(((b0 & 0x03) << 4) | ((b1 >> 4) & 0x0F));
    outIdx++;
    if (i + 1 < len) {
      parts[outIdx] = lookup.charAt(((b1 & 0x0F) << 2) | ((b2 >> 6) & 0x03));
    } else {
      parts[outIdx] = '=';
    }
    outIdx++;
    if (i + 2 < len) {
      parts[outIdx] = lookup.charAt(b2 & 0x3F);
    } else {
      parts[outIdx] = '=';
    }
    outIdx++;
  }
  return parts.join('');
}

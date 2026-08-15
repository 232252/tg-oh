// R38 FIX-03 (A3 档文本净化迁移): 消息文本 RTL 控制符 / 多重变音符净化
// Android 出处 (仅逻辑迁移, 非代码搬运):
//   Telegram/TMessagesProj/src/main/java/org/telegram/messenger/AndroidUtilities.java
//     :333-339  removeDiacritics       — REMOVE_MULTIPLE_DIACRITICS 折叠连续变音符 (保留 1-2 个)
//     :341-349  removeRTL              — [\u200E\u200F\u202A-\u202E] 删除
//     :351-353  escape                 — removeRTL(removeDiacritics(str))
//     :360-362  BAD_CHARS_MESSAGE_LONG_PATTERN / BAD_CHARS_MESSAGE_PATTERN /
//               REMOVE_MULTIPLE_DIACRITICS 定义
//     :429-435  getSafeString          — [\u2066-\u2067]+ 折叠为单个 \u200C
//   Telegram/TMessagesProj/src/main/java/org/telegram/messenger/MessageObject.java
//     :6040-6054 updateMessageText     — 消息文本净化分支 (长文本逐字符替换, 短文本折叠)
import { snapOffsetsToEmojiSegments } from './EmojiParser'; // R52 P3: 截断点 emoji 段吸附 (防 ZWJ 家族被劈开)

/** U+200C 零宽非连接符 (ZWNJ): Android 对 RTL 嵌入控制符 (U+2066/2067) 的替换物 */
const ZWNJ = '\u200C';

/** RTL 嵌入控制符 LRI/RLI (U+2066/U+2067): 连续串折叠为单个 ZWNJ
 *  (Android BAD_CHARS_MESSAGE_PATTERN = [\u2066-\u2067]+ → \u200C, AndroidUtilities.java:361/429-435) */
const RE_RTL_EMBED = /[\u2066-\u2067]+/g;

/** RTL 其他控制符 LRM/RLM/LRE/RLE/PDF/LRO/RLO (U+200E/U+200F/U+202A-\u202E): 直接删除
 *  (Android removeRTL, AndroidUtilities.java:341-349) */
const RE_RTL_STRIP = /[\u200E\u200F\u202A-\u202E]/g;

/** 多重组合变音符 (Combining Diacritical Marks U+0300-U+036F): 连续 2 个及以上折叠, 至多保留 2 个
 *  (Android REMOVE_MULTIPLE_DIACRITICS = ([\u0300-\u036f]{1,2})[\u0300-\u036f]+, AndroidUtilities.java:362;
 *  贪婪回溯语义与 Java 一致: 运行长度 2 → 保留 1, ≥3 → 保留 2) */
const RE_MULTI_DIACRITIC = /([\u0300-\u036f]{1,2})[\u0300-\u036f]+/g;

/**
 * 消息文本净化 (发送侧), 语义对齐 Android:
 *  1. RTL 嵌入控制符 U+2066/2067 (LRI/RLI) 折叠为单个 ZWNJ U+200C — 不删除以保留结构
 *     (Android BAD_CHARS_MESSAGE_PATTERN/getSafeString; MessageObject 短文本分支同语义)
 *  2. RTL 其他控制符 U+200E/U+200F/U+202A-\u202E 直接删除 (Android removeRTL)
 *  3. 组合变音符 U+0300-U+036F 连续 2 个及以上折叠 (运行长度 2 → 保留 1, ≥3 → 保留 2,
 *     Android removeDiacritics/REMOVE_MULTIPLE_DIACRITICS 贪婪回溯语义与 Java 引擎一致;
 *     NFC 预组合字符 (如 U+1ED3 ồ) 不受影响, 仅 NFD 分解序列被折叠)
 *     — 选择「折叠」而非 MessageObject 长文本分支的「逐字符替换为 ZWNJ」: 发送路径不得过度改写
 *     合法文本, 折叠保留最少 1 个变音符且最多 2 个, 在保留渲染可读性的同时达成多重变音符
 *     防滥用目标; Android 发送路径本身不净化 (净化仅在 updateMessageText 预览文本构建处),
 *     本函数为鸿蒙发送侧加固, 行为为 Android 语义超集。
 *  4. maxLength: 可选超长截断 (UTF-16 code unit, 与 ArkTS/Java substring 语义一致),
 *     截断边界不劈开代理对 (防 lone surrogate 被编码为 U+FFFD), 且截断点吸附到
 *     emoji 段尾 (R52 P3 加固: 防 ZWJ 家族/emoji 序列被劈开成断链字形; 结果可能
 *     比 maxLength 略长一个 emoji 段)。当前 History 三调用点均不传 maxLength,
 *     本分支属 API 预留防护, 无现网行为影响。
 * @param text 原始文本
 * @param maxLength 可选上限; 传入时超长截断, 缺省/负数不截断
 * @returns 净化后文本
 */
export function cleanMessageText(text: string, maxLength?: number): string {
  if (text === undefined || text === null) return '';
  let out = text.replace(RE_RTL_EMBED, ZWNJ);
  out = out.replace(RE_RTL_STRIP, '');
  out = out.replace(RE_MULTI_DIACRITIC, '$1');
  if (maxLength !== undefined && maxLength >= 0 && out.length > maxLength) {
    let cut = maxLength;
    // 截断不得劈开代理对 (0xD800-0xDBFF 为高代理位)
    if (cut > 0) {
      const last = out.charCodeAt(cut - 1);
      if (last >= 0xD800 && last <= 0xDBFF) {
        cut -= 1;
      }
    }
    // 截断点吸附到 emoji 段尾 (R52 P3): 截断点落在 emoji 段内部时推到段尾,
    // 保证 ZWJ 家族/emoji 序列完整保留 (结果可略超 maxLength, 至多一个段)
    cut = snapOffsetsToEmojiSegments(out, [cut])[0];
    out = out.substring(0, cut);
  }
  return out;
}

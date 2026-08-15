// R39 FIX-01 (R38-L3 补跑): Emoji 解析与规范化 — Android Emoji.parseEmojis 扫描算法迁移
// Android 出处 (仅逻辑迁移, 非代码搬运):
//   Telegram/TMessagesProj/src/main/java/org/telegram/messenger/Emoji.java
//     :454-463  EmojiSpanRange             — 输出段结构 (start/end/code)
//     :475-638  parseEmojis(CharSequence, int[]) — 扫描主循环 (本次移植主体)
//       :495-506   分支1 高代理 0xD83C-0xD83E / 国旗第二字母 0xDDE6-0xDDFF (buf 续段)
//       :507-511   分支2 低代理续段 / ♀♂⚕ (0x2640/0x2642/0x2695) 续段 → doneEmoji
//       :512-523   分支3 键帽 0x20E3 (前缀 0-9/#/*, 取 previousGoodIndex)
//       :524-534   分支4 BMP 单字符 emoji (©/® 或 0x203C-0x3299 命中 dataCharsMap)
//       :535-540   分支5 段中断重置 (不清空 buf — 与 Android buf 生命周期一致)
//       :544-570   Post-A: 肤色修饰符 0x1F3FB-0x1F3FF (D83C DFB-DFF) / 🏴 tag 序列 (0xDB40 对)
//       :571-604   前瞻 3 格: a==1 处 ZWJ 0x200D 续段; 键帽后/段内 VS15-16 (FE00-FE0F)
//       :609-616   Post-B: 肤色修饰符第二通道
//       :617-629   段落定: 输出 EmojiSpanRange + 全状态复位
//   Telegram/TMessagesProj/src/main/java/org/telegram/messenger/EmojiData.java
//     :30-48     dataChars                 — BMP 单字符 emoji 表 (内嵌副本, 167 项)
// 语义差异登记 (详见 report-R39-fix-01.md §3):
//   1. 高代理判定 = Android 0xD83C-0xD83E (U+1F000-U+1FBFF, 即全部平面一 emoji 区段)。
//      R39 初版按任务书「合法代理对即 emoji 段」放宽为 0xD800-0xDBFF, R52 依审计
//      10-data-text-tools 收窄回 Android 区间: 宽区间把非 emoji 补充平面字符 (如数学字母
//      数字 U+1D400-U+1D7FF, 高代理 0xD835) 误判为 emoji 段, 经 snapOffsetsToEmojiSegments
//      吸附链把 TDLib 实体边界吸附到段尾, 造成片段样式/链接边界偏移 (P2 修复, 见任务卡 036)。
//   2. 不依赖 EmojiData.ets 分类表 (R38 FIX-17 并行数据对照; 且 core -> features 受 R4
//      禁止, 本文件自包含零 import)。
//   3. emoji 字段 = 段全原文 text.substring(offset, offset+length); Android code 字段省略
//      段尾 VS16 (渲染查找键), 段界 start/end 语义与 Android 完全一致。
//   4. emojiOnly 参数 (fullyConsistsOfEmojis) 不移植 — 任务书 API 仅 parseEmojis;
//      R40 FIX-12 追加 isBigEmojiMessage 提供其 1-2 段子集语义 (大 emoji 本地判定, 见文件尾)。
//   5. R41 D2 追加 snapOffsetsToEmojiSegments (emoji 段边界吸附, 见文件尾) — 消费方
//      pc/history/TGTextSegments.ets (实体边界切分 ZWJ 家族 emoji 的兜底, 接入见其 R41 D2 注释)。
// 本文件为纯函数 + 无 import, 可被 Node type-stripping 直接加载做行为断言
// (Temp/_r52_f036/test.mjs, 复制本文件为 .ts 后动态 import; 前代脚本 Temp/_r39_fix01_test.mjs 已移除)。

/** Emoji 段 (UTF-16 code unit 计, 对齐 TDLib/Java 字符串下标语义) */
export interface EmojiSegment {
  /** 段起点 (UTF-16 code unit 偏移, 对齐 Android EmojiSpanRange.start) */
  offset: number;
  /** 段长 (UTF-16 code unit 数, 含肤色/ZWJ/VS16/键帽/tag 序列) */
  length: number;
  /** 段全原文 (text.substring(offset, offset+length); 与 length 恒等长) */
  emoji: string;
}

/** BMP 单字符 emoji 码点表 — Android EmojiData.java:30-48 dataChars 全量内嵌 (167 项,
 *  逐字提取, 无增删)。判定: ©/® 或 U+203C-U+3299 且命中本表 (Android Emoji.java:524-534)。
 *  0x2640 ♀ / 0x2642 ♂ / 0x2695 ⚕ 不在表中 — Android 语义下仅作既有段续段符 (分支2),
 *  不可单独成段; ⚕ 必须经 ZWJ (如 👨‍⚕) 才并入段。
 *  与 features/.../EmojiData.ets 为刻意双份 (R38 FIX-17 并行对照, core→features 禁止依赖);
 *  数据源同出 Android EmojiData.java, 后续可考虑由构建脚本生成以消除手工双份维护。 */
const BMP_EMOJI: Set<number> = new Set<number>([
  0x262E, 0x271D, 0x262A, 0x2638, 0x2721, 0x262F, 0x2626, 0x26CE, 0x2648, 0x2649,
  0x264A, 0x264B, 0x264C, 0x264D, 0x264E, 0x264F, 0x2650, 0x2651, 0x2652, 0x2653,
  0x269B, 0x2622, 0x2623, 0x2734, 0x3299, 0x3297, 0x26D4, 0x274C, 0x2B55, 0x2668,
  0x2757, 0x2755, 0x2753, 0x2754, 0x203C, 0x2049, 0x269C, 0x303D, 0x26A0, 0x267B,
  0x2747, 0x2733, 0x274E, 0x2705, 0x27BF, 0x24C2, 0x267F, 0x25B6, 0x23F8, 0x23EF,
  0x23F9, 0x23FA, 0x23ED, 0x23EE, 0x23E9, 0x23EA, 0x25C0, 0x23EB, 0x23EC, 0x27A1,
  0x2B05, 0x2B06, 0x2B07, 0x2197, 0x2198, 0x2199, 0x2196, 0x2195, 0x2194, 0x21AA,
  0x21A9, 0x2934, 0x2935, 0x2139, 0x3030, 0x27B0, 0x2714, 0x2795, 0x2796, 0x2797,
  0x2716, 0x00A9, 0x00AE, 0x2122, 0x2611, 0x26AA, 0x26AB, 0x25AA, 0x25AB, 0x2B1B,
  0x2B1C, 0x25FC, 0x25FB, 0x25FE, 0x25FD, 0x2660, 0x2663, 0x2665, 0x2666, 0x263A,
  0x2639, 0x270A, 0x270C, 0x270B, 0x261D, 0x270D, 0x26D1, 0x2764, 0x2763, 0x2615,
  0x26BD, 0x26BE, 0x26F3, 0x26F7, 0x26F8, 0x26F9, 0x231A, 0x2328, 0x260E, 0x23F1,
  0x23F2, 0x23F0, 0x23F3, 0x231B, 0x2696, 0x2692, 0x26CF, 0x2699, 0x26D3, 0x2694,
  0x2620, 0x26B0, 0x26B1, 0x2697, 0x26F1, 0x2709, 0x2702, 0x2712, 0x270F, 0x2708,
  0x26F5, 0x26F4, 0x2693, 0x26FD, 0x26F2, 0x26F0, 0x26FA, 0x26EA, 0x26E9, 0x2618,
  0x2B50, 0x2728, 0x2604, 0x2600, 0x26C5, 0x2601, 0x26C8, 0x26A1, 0x2744, 0x2603,
  0x26C4, 0x2602, 0x2614, 0x26A7, 0x23CF, 0x267E, 0x265F,
]);

/**
 * 扫描文本中的 emoji 段 (Android Emoji.parseEmojis 语义移植)。
 * 纯函数, 不依赖分类表; 单遍 O(n) 扫描, 每字符至多 3 格前瞻 (Android :573-604 同构)。
 * 判定规则: 高代理 0xD83C-0xD83E (U+1F000-U+1FBFF, 与 Android Emoji.java:495 一致) 即
 * emoji 段; 键帽 U+20E3 (前缀 0-9/#/*)、肤色修饰符 U+1F3FB-U+1F3FF、ZWJ U+200D、
 * 变体选择符 U+FE00-U+FE0F、tag 序列并入同段。
 * @param text 输入文本 (可为空串; null/undefined 按空串处理)
 * @returns EmojiSegment[] 按文本序排列; 无 emoji 时返回空数组
 */
export function parseEmojis(text: string): EmojiSegment[] {
  const segments: EmojiSegment[] = [];
  if (text === undefined || text === null || text.length === 0) {
    return segments;
  }
  const length: number = text.length;
  // buf 语义 (Android :480,505-506): 最近经分支1累积的字符 (最多 2 个, 分支2 清零)。
  // 用于国旗第二字母 (U+DDE6-U+DDFF) 续段判定: buf 恰含 ≤2 个字符且末位为 0xD83C。
  // 注意分支5 (段重置) 不清零 — 与 Android buf 生命周期一致 (Android :535-540 不动 buf)。
  let buf1: number = 0;   // 最近一个分支1字符
  let bufLen: number = 0; // 自上次分支2清零起分支1字符数 (封顶 3, 3 表示 ≥3)
  let startIndex: number = -1;       // 当前段起点 (UTF-16 偏移); -1 = 无开放段
  let startLength: number = 0;       // 当前段长
  let previousGoodIndex: number = 0; // 上一轮已处理下标 (键帽取前缀 / 键帽后 VS 用)
  let emojiCode: string = '';        // 段内字符累积 (Android StringBuilder 等价)
  let doneEmoji: boolean = false;    // 段已闭合, 待 Post-A/B + 前瞻后输出
  let resetStartIndex: boolean = false; // 键帽后 VS 路径: 下个段起符处重启段

  for (let i = 0; i < length; i++) {
    const c: number = text.charCodeAt(i);
    // ── 分支1: 高代理 / 国旗第二字母 (Android :495-506) ──
    // 高代理 0xD83C-0xD83E (U+1F000-U+1FBFF) — 与 Android Emoji.java:495 逐字一致。R52 由
    // 0xD800-0xDBFF 收窄 (R39 曾按任务书「合法代理对即 emoji 段」放宽): 宽区间会把非 emoji
    // 补充平面字符 (如数学字母数字 U+1D400, 高代理 0xD835) 误判为 emoji 段, 详见头注释 §1。
    // 国旗第二字母: buf 恰存 1 个 0xD83C 时, U+DDE6-U+DDFF 续段 (Android buf 条件等价:
    //   buf != 0 && (buf & 0xFFFFFFFF00000000L) == 0 && (buf & 0xFFFF) == 0xD83C)
    if ((c >= 0xD83C && c <= 0xD83E) || (bufLen > 0 && bufLen <= 2 && buf1 === 0xD83C && c >= 0xDDE6 && c <= 0xDDFF)) {
      if (startIndex === -1) {
        startIndex = i;
      } else if (resetStartIndex) {
        startIndex = i;
        startLength = 0;
        resetStartIndex = false;
      }
      emojiCode += String.fromCharCode(c);
      startLength++;
      buf1 = c;
      if (bufLen < 3) {
        bufLen++;
      }
    }
    // ── 分支2: 低代理续段 / ♀♂⚕ 续段 → 段闭合 (Android :507-511) ──
    else if ((emojiCode.length > 0 && (c === 0x2640 || c === 0x2642 || c === 0x2695)) || (bufLen > 0 && (c & 0xF000) === 0xD000)) {
      emojiCode += String.fromCharCode(c);
      startLength++;
      buf1 = 0;
      bufLen = 0;
      doneEmoji = true;
    }
    // ── 分支3: 键帽 U+20E3 (Android :512-523) ──
    else if (c === 0x20E3) {
      if (i > 0) {
        const c2: number = text.charCodeAt(previousGoodIndex);
        if ((c2 >= 0x30 && c2 <= 0x39) || c2 === 0x23 || c2 === 0x2A) {
          startIndex = previousGoodIndex;
          startLength = i - previousGoodIndex + 1;
          emojiCode = String.fromCharCode(c2) + String.fromCharCode(c);
          doneEmoji = true;
          resetStartIndex = false;
        }
      }
    }
    // ── 分支4: BMP 单字符 emoji (Android :524-534) ──
    else if ((c === 0x00A9 || c === 0x00AE || (c >= 0x203C && c <= 0x3299)) && BMP_EMOJI.has(c)) {
      if (startIndex === -1) {
        startIndex = i;
      } else if (resetStartIndex) {
        startIndex = i;
        startLength = 0;
        resetStartIndex = false;
      }
      startLength++;
      emojiCode += String.fromCharCode(c);
      doneEmoji = true;
    }
    // ── 分支5: 段中断重置 (Android :535-540; buf 不清零, 见头注释) ──
    else if (startIndex !== -1) {
      emojiCode = '';
      startIndex = -1;
      startLength = 0;
      doneEmoji = false;
      resetStartIndex = false;
    }
    // 分支6 (Android :541-543, notOnlyEmoji 仅服务 emojiOnly 参数) — 本移植省略

    // ── Post-A: 肤色修饰符 / 🏴 tag 序列 (Android :544-570) ──
    if (doneEmoji && i + 2 < length) {
      const next: number = text.charCodeAt(i + 1);
      if (next === 0xD83C) {
        const next2: number = text.charCodeAt(i + 2);
        if (next2 >= 0xDFFB && next2 <= 0xDFFF) {
          emojiCode += text.substring(i + 1, i + 3);
          startLength += 2;
          i += 2;
        }
      } else if (emojiCode.length >= 2 && emojiCode.charCodeAt(0) === 0xD83C
        && emojiCode.charCodeAt(1) === 0xDFF4 && next === 0xDB40) {
        // 旗帜 tag 序列 (🏴 U+1F3F4 + U+E0000 区 tag 字符, UTF-16 为 0xDB40 高代理对):
        // 消费到非 0xDB40 开头为止 (Android :553-568)
        i++;
        while (true) {
          if (i < length) {
            emojiCode += text.charAt(i);
          }
          if (i + 1 < length) {
            emojiCode += text.charAt(i + 1);
          }
          startLength += 2;
          i += 2;
          if (i >= length || text.charCodeAt(i) !== 0xDB40) {
            i--;
            break;
          }
        }
      }
    }
    previousGoodIndex = i;
    const prevCh: number = c;
    // ── 前瞻 3 格 (Android :573-604): a==1 查 ZWJ 续段; 键帽后 VS / 段内 VS15-16 ──
    for (let a = 0; a < 3; a++) {
      if (i + 1 < length) {
        const nc: number = text.charCodeAt(i + 1);
        if (a === 1) {
          if (nc === 0x200D && emojiCode.length > 0) {
            emojiCode += String.fromCharCode(nc);
            i++;
            startLength++;
            doneEmoji = false;
          }
        } else if (prevCh === 0x2A || prevCh === 0x23 || (prevCh >= 0x30 && prevCh <= 0x39)) {
          if (nc >= 0xFE00 && nc <= 0xFE0F) {
            startIndex = previousGoodIndex;
            resetStartIndex = true;
            i++;
            startLength++;
            if (!doneEmoji) {
              doneEmoji = i + 1 >= length;
            }
          }
        } else if (startIndex !== -1) {
          if (nc >= 0xFE00 && nc <= 0xFE0F) {
            i++;
            startLength++;
            if (!doneEmoji) {
              doneEmoji = i + 1 >= length;
            }
          }
        }
      }
    }
    // ── Post-B: 肤色修饰符第二通道 (Android :609-616) ──
    if (doneEmoji && i + 2 < length && text.charCodeAt(i + 1) === 0xD83C) {
      const next2: number = text.charCodeAt(i + 2);
      if (next2 >= 0xDFFB && next2 <= 0xDFFF) {
        emojiCode += text.substring(i + 1, i + 3);
        startLength += 2;
        i += 2;
      }
    }
    // ── 段落定: 输出 + 全状态复位 (Android :617-629) ──
    if (doneEmoji) {
      if (startIndex >= 0 && startIndex + startLength <= length) {
        const seg: EmojiSegment = {
          offset: startIndex,
          length: startLength,
          emoji: text.substring(startIndex, startIndex + startLength),
        };
        segments.push(seg);
      }
      startLength = 0;
      startIndex = -1;
      emojiCode = '';
      doneEmoji = false;
      resetStartIndex = false;
    }
  }
  return segments;
}

/**
 * 大 emoji 消息本地判定 (R40 FIX-12 追加; 对齐 TDLib messageBigEmoji 语义)。
 * 语义: 全文本仅含 1-2 个 emoji 段且无其他字符 — 段间无缝、首段起于 0、末段止于文本尾,
 * 空白/标点/字母/数字等任何非 emoji 字符均不通过; 空串/无 emoji/3 段及以上 → false。
 * 背景: 本地 TDLib 1.8.66 及官方 TDLib 各版本 (v1.4.0-master) 的 td_api.tl 均无
 * messageBigEmoji 内容类型 (R40 FIX-12 核对), 纯 emoji 文本以 messageText 到达 → 渲染链
 * isBigEmoji 置位依赖本函数兜底 (接入点 mapper/content/Other.ets messageText 分支)。
 * 与 Android 客户端 (MessageObject.java:6587 emojiOnlyCount>=1 && !hasNonEmojiEntities)
 * 的差异登记 (详见 report-R40-fix-12.md): ① Android 容忍段间空白 (非实体不计数), 本实现
 * 按任务书「无其他字符」拒绝; ② Android 对 3-4 个 emoji 仍中号升格渲染, 本实现 ≥3 段按
 * 普通文本; ③ 实体维度不参与判定 (custom emoji 字符天然即 emoji 段)。
 * @param text 输入文本 (可为空串; null/undefined 按空串处理)
 * @returns 1-2 个 emoji 段且无缝全覆盖文本 → true; 否则 false
 */
export function isBigEmojiMessage(text: string): boolean {
  if (text === undefined || text === null || text.length === 0) {
    return false;
  }
  const segments = parseEmojis(text);
  if (segments.length === 0 || segments.length > 2) {
    return false;
  }
  let end = 0;
  for (const seg of segments) {
    if (seg.offset !== end) {
      return false;
    }
    end = seg.offset + seg.length;
  }
  return end === text.length;
}

/**
 * emoji 段边界吸附 (R41 D2 追加): 将严格落在 emoji 段内部 (offset < o < offset+length,
 * UTF-16 code unit) 的偏移吸附到所在段尾 — emoji 原子化 (对齐 PC 文本语义: 实体/选区/
 * 截断等程序化边界不得切分 emoji, 防止代理对 / ZWJ 家族被拆断)。已在段界上 (含 emoji
 * 首尾) 或段外的偏移原样返回。
 * 接入用途: TGTextSegments.computeSegments 的实体边界可落在 emoji 段内部 (markdown
 * 实体包住 ZWJ 家族部分字符), 拆段渲染会把家族 emoji 切成独立字形 — 经本函数把边界
 * 吸附到段尾, 保证每个 emoji 保留在单一渲染片段。
 * 纯函数零 import; 内部复用 parseEmojis 单遍扫描; O(m×n) (m=emoji 段数, n=偏移数),
 * 消息级文本量级 (段数×偏移数均为小常数) 可忽略。
 * @param text 输入文本 (可为空串; null/undefined 按空串处理)
 * @param offsets 待吸附偏移数组 (UTF-16 code unit; 不要求有序, 结果与输入同序)
 * @returns 吸附后的偏移数组 (与输入等长同序)
 */
export function snapOffsetsToEmojiSegments(text: string, offsets: number[]): number[] {
  const out: number[] = new Array<number>(offsets.length);
  if (offsets.length === 0) {
    return out;
  }
  const segments = parseEmojis(text);
  if (segments.length === 0) {
    for (let i = 0; i < offsets.length; i++) {
      out[i] = offsets[i];
    }
    return out;
  }
  for (let i = 0; i < offsets.length; i++) {
    const o: number = offsets[i];
    let snapped: number = o;
    for (let k = 0; k < segments.length; k++) {
      const s = segments[k];
      if (o > s.offset && o < s.offset + s.length) {
        snapped = s.offset + s.length;
        break;
      }
    }
    out[i] = snapped;
  }
  return out;
}

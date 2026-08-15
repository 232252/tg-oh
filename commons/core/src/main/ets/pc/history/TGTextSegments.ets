import { TGMessageEntity } from '../../model/Models';
// R38 FIX-04 (A4): 无实体文本兜底检测 (TDLib 未下发实体时本地检测 URL/@mention/#hashtag/$cashtag//bot_command)
import { detectEntities, Entity } from '../../data/EntityDetector';
// R41 D2: emoji 段边界吸附 (实体边界落在 emoji 段内部时吸附到段尾, 见 computeSegments 接入注释)
import { snapOffsetsToEmojiSegments } from '../../data/EmojiParser';

/** 文本片段 (含样式标记) */
export interface TextSegment {
  text: string;
  bold: boolean;
  italic: boolean;
  code: boolean;
  strikethrough: boolean;
  underline: boolean;
  spoiler: boolean;
  isLink: boolean;
  url: string;
  isBlockquote: boolean;
  /** 自定义 emoji 段 (custom_emoji 实体), 行内渲染贴纸 */
  isCustomEmoji: boolean;
  customEmojiId: string;
  /** 段级点击实体类型: ''=不可点 / 'url' / 'mention' / 'hashtag' / 'bot_command' / 'email' / 'phone' / 'bank_card' / 'code' / 'media_timestamp' */
  kind: string;
  /** 段级点击动作值 (url=链接; mention=userId 或 @文本; media_timestamp=秒数; 其余=实体文本) */
  value: string;
  /** R55 fix-37: pre 块标记 (实体类型 pre / 含换行的 code 段 → true, 消费方渲染独立块容器用;
   *  可选=兼容既有外部构造点, 本管线内恒显式赋值, 读侧按 false 兜底即可) */
  isPreBlock?: boolean;
  /** R55 fix-37: pre 块语言 (TDLib textEntityTypePreCode.language 经 mapper → TGMessageEntity.language
   *  → 本字段; ''=无语言, CodeBlockView 不显示语言标签; 仅 pre 实体携带) */
  language?: string;
}

/** 渲染行 —— 引用块连续片段分组为整行 (TDLib blockquote 实体按整行归一化), 其余为普通行。
 *  baseIdx: 行内首片段在 buildSegments 结果中的绝对索引 (spoiler 揭示状态按绝对片段索引记) */
export interface RenderRow {
  isBlockquote: boolean;
  segs: TextSegment[];
  baseIdx: number;
}

/** segments 记忆化缓存 (原每帧 build 重算 O(文本长×实体数), 长富文本行最重计算;
 *  键 = 消息身份, 复用到新消息/文本编辑后 key 变化自动失效; 复用即清) */
export class TGTextSegments {
  private segCacheKey: string = '';
  private segCache: TextSegment[] = [];

  /**
   * 将纯文本 + entities 切分为带样式的片段数组 (记忆化入口)
   * 算法: 每字符样式集合 → 合并相邻同样式片段
   * (正确处理重叠实体, 1:1 参照 Android TextEntitiesTextView)
   */
  buildSegments(dialogId: number, msgId: number, text: string, entities: TGMessageEntity[], editDate: number): TextSegment[] {
    // 按消息身份命中缓存 (复用到新消息/文本编辑后 key 变化自动失效)
    // 键为启发式 (dialogId|msgId|text.length|entities.length|editDate, 非内容哈希):
    // 理论上有「同会话同 id 同 editDate 且文本/实体数同长不同内容」的撞键风险, 实践中
    // 内容变化必伴随长度或 editDate 变化, 概率极低; 未纳入全文哈希是为避免长文本每帧
    // O(n) 哈希开销 (R52 P3 注释说明)
    const key = dialogId + '|' + msgId + '|' + text.length + '|'
      + entities.length + '|' + editDate;
    if (key === this.segCacheKey) {
      return this.segCache;
    }
    const segments = computeSegments(text, entities);
    this.segCacheKey = key;
    this.segCache = segments;
    return segments;
  }

  /** 复用池实例缓存按消息身份作废 (segCache 键含 msg id 本可命中, 但池化实例
   *  长期持有多份旧缓存, 千条群滚动时内存累积; 复用即清) */
  reset(): void {
    this.segCacheKey = '';
    this.segCache = [];
  }
}

/** 将纯文本 + entities 切分为带样式的片段数组 (无缓存; 高频调用走 TGTextSegments.buildSegments) */
export function computeSegments(fullText: string, entities: TGMessageEntity[]): TextSegment[] {
  if (fullText.length === 0) return [];

  // R38 FIX-04 (A4): 无实体文本兜底检测 — 消息无 TDLib 实体时 (老消息/离线缓存/本地消息) 本地检测
  // URL/@mention/#hashtag/$cashtag//bot_command (对齐 Android 渲染链 addLinksSafe + addUrlsByPattern,
  // 见 data/EntityDetector.ets; 检测命中的实体与 TDLib 实体同管线渲染)
  let ents: TGMessageEntity[] = entities;
  if (ents.length === 0) {
    const detected: Entity[] = detectEntities(fullText);
    if (detected.length > 0) {
      ents = new Array<TGMessageEntity>(detected.length);
      for (let i = 0; i < detected.length; i++) {
        const d: Entity = detected[i];
        ents[i] = {
          type: d.type, offset: d.offset, length: d.length, url: d.url,
          language: '', userId: 0, customEmojiStickerId: '', mediaTimestamp: 0
        };
      }
    }
  }

  // 无实体 (含兜底检测无命中): 返回单个普通片段
  if (ents.length === 0) {
    return [{
      text: fullText,
      bold: false, italic: false, code: false, strikethrough: false,
      underline: false, spoiler: false, isLink: false, url: '', isBlockquote: false,
      isCustomEmoji: false, customEmojiId: '', kind: '', value: '',
      isPreBlock: false, language: ''
    }];
  }

  // 1. 每字符样式集合 (累加所有实体的样式)
  const charStyles: TextSegment[] = [];
  for (let i = 0; i < fullText.length; i++) {
    charStyles.push({
      text: fullText.charAt(i),
      bold: false, italic: false, code: false, strikethrough: false,
      underline: false, spoiler: false, isLink: false, url: '', isBlockquote: false,
      isCustomEmoji: false, customEmojiId: '', kind: '', value: '',
      isPreBlock: false, language: ''
    });
  }

  // 2. 应用每个实体到对应字符范围
  for (let e = 0; e < ents.length; e++) {
    const ent: TGMessageEntity = ents[e];
    const start: number = Math.max(0, Math.min(fullText.length, ent.offset));
    const end: number = Math.max(0, Math.min(fullText.length, ent.offset + ent.length));
    // 实体整段文本: 裸 url/phone_number 等实体 TDLib 不携带 url 字段, 片段 url 需取全文
    // (逐字符打标时 seg.text 仅 1 字符, 直接取会在合并后只剩首字符)
    const entText: string = fullText.substring(start, end);
    for (let i = start; i < end; i++) {
      applyStyle(charStyles[i], ent.type, ent.url, entText, ent.customEmojiStickerId, ent.userId, ent.language);
    }
  }

  // 3. 合并相邻同样式字符为片段
  let segments: TextSegment[] = [];
  let current: TextSegment | null = null;
  for (let i = 0; i < charStyles.length; i++) {
    const cs: TextSegment = charStyles[i];
    if (current === null) {
      current = { text: cs.text, bold: cs.bold, italic: cs.italic, code: cs.code,
        strikethrough: cs.strikethrough, underline: cs.underline, spoiler: cs.spoiler,
        isLink: cs.isLink, url: cs.url, isBlockquote: cs.isBlockquote,
        isCustomEmoji: cs.isCustomEmoji, customEmojiId: cs.customEmojiId,
        kind: cs.kind, value: cs.value,
        isPreBlock: cs.isPreBlock, language: cs.language };
    } else if (sameStyle(current, cs)) {
      current.text += cs.text;
    } else {
      segments.push(current);
      current = { text: cs.text, bold: cs.bold, italic: cs.italic, code: cs.code,
        strikethrough: cs.strikethrough, underline: cs.underline, spoiler: cs.spoiler,
        isLink: cs.isLink, url: cs.url, isBlockquote: cs.isBlockquote,
        isCustomEmoji: cs.isCustomEmoji, customEmojiId: cs.customEmojiId,
        kind: cs.kind, value: cs.value,
        isPreBlock: cs.isPreBlock, language: cs.language };
    }
  }
  if (current !== null) {
    segments.push(current);
  }

  // R41 D2: 实体边界 emoji 段吸附 — TDLib 实体范围 (markdown 加粗/斜体/链接/spoiler 等)
  // 可严格落在 emoji 段内部 (如 **👨**👩👧 包住 ZWJ 家族的首个字符), 拆段后家族 emoji
  // 被切成两个渲染单元 → 字形断链。经 EmojiParser 段界把此类边界吸附到 emoji 段尾,
  // 保证每个 emoji 保留在单一片段 (原子化, 对齐 PC); 自定义 emoji 贴纸段两侧不吸附
  // (贴纸单元格边界实体驱动, 吞并/割让文本会丢字)。
  segments = snapSegmentBoundariesToEmoji(fullText, segments);

  // J-07: code/pre 段点击复制 — 纯 code 段置 isLink (仅作段级 onClick 绑定开关, MessageBubble
  // code 分支渲染优先, 等宽/次级色视觉不变); 与 bold/italic 叠加的 code 段经 bold/italic 分支
  // 渲染且颜色随 isLink 变化, 不置 isLink 保持原视觉 (此类叠加段不参与复制)
  for (let i = 0; i < segments.length; i++) {
    const s: TextSegment = segments[i];
    if (s.kind === 'code' && !s.bold && !s.italic) {
      s.isLink = true;
    }
  }

  return segments;
}

/** 比较两个片段样式是否相同 */
function sameStyle(a: TextSegment, b: TextSegment): boolean {
  return a.bold === b.bold && a.italic === b.italic && a.code === b.code &&
    a.strikethrough === b.strikethrough && a.underline === b.underline &&
    a.spoiler === b.spoiler && a.isLink === b.isLink && a.isBlockquote === b.isBlockquote &&
    // 链接目标也参与合并判定: 不同 url 的相邻片段不合并, 保证每个片段的 url 完整可点击
    a.url === b.url &&
    // 自定义 emoji 身份参与合并判定 (相邻不同 emoji 不合并)
    a.isCustomEmoji === b.isCustomEmoji && a.customEmojiId === b.customEmojiId &&
    // 点击动作参与合并判定: 不同 kind/value 的相邻片段不合并, 保证每段独立可点
    a.kind === b.kind && a.value === b.value &&
    // R55 fix-37: pre 块身份/语言参与合并判定 — 相邻 pre/非 pre 或不同语言的段不合并,
    // 保证块边界完整 (语言标签按块归属; 管线内恒显式赋值, 外部构造点缺省 undefined 与
    // false/'' 不相等 → 保守不合并, 仅影响外部构造的段, 无回归)
    a.isPreBlock === b.isPreBlock && a.language === b.language;
}

/** 根据实体类型应用样式到片段 (entText: 实体整段文本, 用于裸 url 等无 url 字段的实体;
 *  userId: mention/text_mention 实体的目标用户 id, 段级点击优先 userId 路由;
 *  language: pre 实体语言 (TDLib textEntityTypePreCode.language, R55 fix-37 透传到 TextSegment)) */
function applyStyle(seg: TextSegment, type: string, url: string, entText: string = '',
  customEmojiId: string = '', userId: number = 0, language: string = ''): void {
  switch (type) {
    case 'bold':
      seg.bold = true;
      break;
    case 'italic':
      seg.italic = true;
      break;
    case 'code':
    case 'pre':
      seg.code = true;
      // J-07: 标记 code/pre 段点击动作 (复制); isLink 绑定由 computeSegments 合并后统一处理
      seg.kind = 'code';
      seg.value = entText;
      // R55 fix-37: pre 块标记 + 语言透传 — TDLib pre/preCode 实体均映射 type='pre'
      // (RichText.ets:49-50), 单行 ``` 块 (type=pre 文本无换行) 亦按 pre 块标记
      // (fix-13 P1a: 换行启发式会将其误归行内 code); 含换行的 code 段同标记
      // (TDLib 行内 code 可含换行, tdesktop 按块渲染); 语言仅 pre 实体携带
      // (textEntityTypeCode 无 language 字段, 恒 '')
      if (type === 'pre' || entText.indexOf('\n') >= 0) {
        seg.isPreBlock = true;
        seg.language = language;
      }
      break;
    case 'strikethrough':
      seg.strikethrough = true;
      break;
    case 'underline':
      seg.underline = true;
      break;
    case 'spoiler':
      seg.spoiler = true;
      break;
    case 'text_link':
      seg.isLink = true;
      seg.url = url;
      seg.kind = 'url';
      seg.value = url;
      break;
    case 'url':
      seg.isLink = true;
      // 裸 URL 实体 (TDLib 无 url 字段): url 取实体整段文本, 点击打开完整链接
      seg.url = url.length > 0 ? url : entText;
      seg.kind = 'url';
      seg.value = seg.url;
      break;
    case 'mention':
    case 'text_mention':
      seg.isLink = true;
      seg.url = '';
      seg.bold = true;
      seg.kind = 'mention';
      // 段级点击 value: text_mention 带 userId 优先 (与 collectActions 语义一致), 普通 @username 走搜索
      seg.value = userId > 0 ? String(userId) : entText;
      break;
    case 'hashtag':
    case 'cashtag':
      seg.isLink = true;
      seg.url = '';
      seg.kind = 'hashtag';
      seg.value = entText;
      break;
    case 'bot_command':
      seg.isLink = true;
      seg.url = '';
      seg.kind = 'bot_command';
      seg.value = entText;
      break;
    case 'email':
    case 'phone_number':
      // email 段级点击直开 mailto:; phone 段级点击弹菜单 (复制/tel: 直拨);
      // 兜底路径由 collectActions 实体分支路由
      seg.isLink = true;
      seg.url = '';
      seg.kind = type === 'email' ? 'email' : 'phone';
      seg.value = entText;
      break;
    case 'bank_card':
      // J-07: 银行卡号段 (textEntityTypeBankCardNumber → 'bank_card') 链接样式 + 段级点击菜单 (复制/查卡)
      seg.isLink = true;
      seg.url = '';
      seg.kind = 'bank_card';
      seg.value = entText;
      break;
    case 'media_timestamp':
      // M15: 视频时间戳段 (textEntityTypeMediaTimestamp → 'media_timestamp', 秒值文本 "m:ss"/"h:mm:ss")
      // 链接样式 + 段级点击 → 外层路由打开目标媒体并定位; 值=解析出的秒数 (TDLib 仅在
      // 消息自身或回复目标有媒体时下发该实体, 见 MessagesManager get_message_max_media_timestamp)
      seg.isLink = true;
      seg.url = '';
      seg.kind = 'media_timestamp';
      seg.value = parseMediaTimestampSeconds(entText);
      break;
    case 'blockquote':
    // M4: expandable_blockquote (TDLib ExpandableBlockQuote, 可展开引用块) 与普通引用块同渲染,
    // 折叠态由 MessageBubble 按 quoteCollapsed/实体类型控制
    case 'expandable_blockquote':
      seg.isBlockquote = true;
      // 不再叠加斜体占位 —— 竖线 + 浅底色容器已在渲染层实现 (tdesktop 引用块非斜体)
      break;
    case 'custom_emoji':
      // 行内贴纸渲染 (customEmojiStickerId 由 mapper 从 textEntityTypeCustomEmoji.custom_emoji_id 映射)
      seg.isCustomEmoji = true;
      seg.customEmojiId = customEmojiId;
      break;
    default:
      break;
  }
}

/** 片段按 isBlockquote 连续分组为渲染行 (引用块独占一行容器, 竖线/底色整行贯通) */
export function buildRenderRows(segs: TextSegment[]): RenderRow[] {
  const rows: RenderRow[] = [];
  let cur: RenderRow | null = null;
  for (let i = 0; i < segs.length; i++) {
    const s: TextSegment = segs[i];
    if (cur === null || cur.isBlockquote !== s.isBlockquote) {
      cur = { isBlockquote: s.isBlockquote, segs: [s], baseIdx: i };
      rows.push(cur);
    } else {
      cur.segs.push(s);
    }
  }
  return rows;
}

/** M15: media_timestamp 实体文本 → 秒数 (TDLib 时间戳格式 "m:ss" / "h:mm:ss" / "ss";
 *  解析失败返回 '' (调用方按无效时间戳提示)) */
export function parseMediaTimestampSeconds(text: string): string {
  const parts: string[] = text.split(':');
  if (parts.length === 0 || parts.length > 3) return '';
  let total = 0;
  for (const p of parts) {
    if (!/^\d+$/.test(p)) return '';
    total = total * 60 + parseInt(p);
  }
  return String(total);
}

/** R41 D2: 片段边界 emoji 吸附 (computeSegments 接入注释见上) — 段界严格落在 emoji 段内时
 *  吸附到该段尾; 自定义 emoji 贴纸段两侧边界跳过。吸附后按新边界重建片段: 被前段吞并的
 *  空段丢弃, 相邻同样式段再合并 (维持 sameStyle 不变量)。段界未切分任何 emoji 时逐段原样
 *  (输出与输入等价, 零回归)。 */
function snapSegmentBoundariesToEmoji(fullText: string, segments: TextSegment[]): TextSegment[] {
  if (segments.length <= 1) return segments;
  // 各段起点累计偏移 (UTF-16; 段尾 = 下一段起点, 末段段尾 = 文本尾)
  const ends: number[] = new Array<number>(segments.length);
  let acc: number = 0;
  for (let i = 0; i < segments.length; i++) {
    acc += segments[i].text.length;
    ends[i] = acc;
  }
  // 可吸附边界: 段间边界 (边界 i = 段 i 与段 i+1 之间 = ends[i])。末段尾 (= 文本尾) 不在
  // 任何 emoji 段内部, 无需吸附。自定义 emoji 贴纸段两侧跳过。
  const boundaries: number[] = [];
  const boundaryIdx: number[] = [];
  for (let i = 0; i + 1 < segments.length; i++) {
    if (!segments[i].isCustomEmoji && !segments[i + 1].isCustomEmoji) {
      boundaries.push(ends[i]);
      boundaryIdx.push(i);
    }
  }
  if (boundaries.length === 0) return segments;
  const snappedB: number[] = snapOffsetsToEmojiSegments(fullText, boundaries);
  for (let j = 0; j < boundaryIdx.length; j++) {
    ends[boundaryIdx[j]] = snappedB[j];
  }
  // 重建: 段 i 取 [上一段吸附后段尾, 本段吸附后段尾]; 整段被吞并 (end <= prev) 则丢弃
  const out: TextSegment[] = [];
  let prev: number = 0;
  for (let i = 0; i < segments.length; i++) {
    const end: number = ends[i];
    if (end <= prev) continue;
    const t: string = fullText.substring(prev, end);
    if (t.length === 0) continue;
    const s: TextSegment = segments[i];
    out.push({
      text: t,
      bold: s.bold, italic: s.italic, code: s.code, strikethrough: s.strikethrough,
      underline: s.underline, spoiler: s.spoiler, isLink: s.isLink, url: s.url,
      isBlockquote: s.isBlockquote, isCustomEmoji: s.isCustomEmoji, customEmojiId: s.customEmojiId,
      kind: s.kind, value: s.value,
      // R55 fix-37: pre 块身份/语言随重建复制 (sameStyle 已纳入比较, 丢失会破坏块边界)
      isPreBlock: s.isPreBlock, language: s.language
    });
    prev = end;
  }
  // 吸附吞并整段后可能产生相邻同样式段 (前段吞并中间段, 与隔段同样式相邻) → 再合并
  const merged: TextSegment[] = [];
  for (let i = 0; i < out.length; i++) {
    const s: TextSegment = out[i];
    const last: TextSegment | null = merged.length > 0 ? merged[merged.length - 1] : null;
    if (last !== null && sameStyle(last, s)) {
      last.text += s.text;
    } else {
      merged.push(s);
    }
  }
  return merged;
}

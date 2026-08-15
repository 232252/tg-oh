// 富文本/实体域纯函数 (调研-30: mapper 可拆, 建 service/mapper/ 子目录; 从 TDLibMappers 拆分)
// 只放无跨 mapper 内部状态依赖的纯函数: TDLib textEntity → TGMessageEntity 解析 (textEntityType* 分支)、
// 发送侧 markdown → entities 解析 (parseRichText, 含 spoiler/custom_emoji 等实体构造)。
// str/num/obj/tdType 为 TDLibMappers 同款私有工具的精简副本: TDLibMappers 反向依赖本文件 (parseRichText 转发),
// 回引会成环, 故本文件自包含, 行为与 TDLibMappers 内同名工具逐字节一致。
import { TGMessageEntity } from '../../model/Models';

function str(v: Object | undefined): string {
  return v === undefined ? '' : (v as string);
}

function num(v: Object | undefined): number {
  if (v === undefined) return 0;
  const n = v as number;
  return typeof n === 'number' && !isNaN(n) ? n : 0;
}

function obj(v: Object | undefined): Record<string, Object> | undefined {
  if (v === undefined) return undefined;
  return v as Record<string, Object>;
}

function tdType(v: Object | undefined): string {
  const o = obj(v);
  return o ? str(o['@type']) : '';
}

/** TDLib textEntity → TGMessageEntity */
export function tdEntitiesToTGEntities(ents: Record<string, Object>[]): TGMessageEntity[] {
  const out: TGMessageEntity[] = [];
  for (const e of ents) {
    const type = tdType(e['type']);
    let mappedType = type.replace('textEntityType', '');
    // TDLib 类型名 → TG 类型名 (小写驼峰)
    if (mappedType === 'Mention') mappedType = 'mention';
    else if (mappedType === 'Hashtag') mappedType = 'hashtag';
    else if (mappedType === 'Cashtag') mappedType = 'cashtag';
    else if (mappedType === 'BotCommand') mappedType = 'bot_command';
    else if (mappedType === 'Url') mappedType = 'url';
    else if (mappedType === 'EmailAddress') mappedType = 'email';
    else if (mappedType === 'PhoneNumber') mappedType = 'phone_number';
    else if (mappedType === 'BankCardNumber') mappedType = 'bank_card';
    else if (mappedType === 'Bold') mappedType = 'bold';
    else if (mappedType === 'Italic') mappedType = 'italic';
    else if (mappedType === 'Underline') mappedType = 'underline';
    else if (mappedType === 'Strikethrough') mappedType = 'strikethrough';
    else if (mappedType === 'Spoiler') mappedType = 'spoiler';
    else if (mappedType === 'Code') mappedType = 'code';
    else if (mappedType === 'Pre') mappedType = 'pre';
    else if (mappedType === 'PreCode') mappedType = 'pre';
    else if (mappedType === 'BlockQuote') mappedType = 'blockquote';
    // M4: 不再归一化 ExpandableBlockQuote → blockquote (原始类型/结构保留, is_collapsed 语义由
    // 消费端按 expandable_blockquote 识别: 引用块默认折叠显示 + 展开按钮; TGTextSegments 同步识别)
    else if (mappedType === 'ExpandableBlockQuote') mappedType = 'expandable_blockquote';
    else if (mappedType === 'TextUrl') mappedType = 'text_link';
    else if (mappedType === 'MentionName') mappedType = 'text_mention';
    else if (mappedType === 'CustomEmoji') mappedType = 'custom_emoji';
    else if (mappedType === 'MediaTimestamp') mappedType = 'media_timestamp';
    else mappedType = mappedType.toLowerCase();
    // 06-3: media_timestamp 实体值 (秒) 提取 — 视频章节跳章数据面 (tdesktop 依赖 caption 内
    // media_timestamp 链接实体生成章节, 数值即链接 t= 参数; 非该实体恒 0, 不串到其他类型)
    const typeObj: Record<string, Object> | undefined = obj(e['type']);
    const mediaTs: number = (mappedType === 'media_timestamp' && typeObj !== undefined)
      ? num(typeObj['media_timestamp']) : 0;
    const entity: TGMessageEntity = {
      type: mappedType,
      offset: num(e['offset']),
      length: num(e['length']),
      url: str(typeObj ? typeObj['url'] : ''),
      language: str(typeObj ? typeObj['language'] : ''),
      userId: num(typeObj ? typeObj['user_id'] : 0),
      // custom_emoji_id 为 int64 (JSON 字符串), 原样保留 (String(num()) 恒得 "0" → 贴纸查找失效);
      // RT-2 回归修复: String(...) 包裹兼容 JSON number 边界 (int53 小 id 时 str() 不做运行时转换),
      // ?? '' 防字段缺失时 String(undefined) 产出 "undefined"
      customEmojiStickerId: mappedType === 'custom_emoji'
        ? String((typeObj ? typeObj['custom_emoji_id'] : '') ?? '') : '',
      mediaTimestamp: mediaTs,
    };
    out.push(entity);
  }
  return out;
}

/** 富文本解析结果 (发送侧) */
export interface RichParseResult {
  plain: string;
  entities: TGMessageEntity[];
}

/** 消息级引用块折叠态汇总 (M4): 取首个 textEntityTypeExpandableBlockQuote 的 is_collapsed;
 *  无可展开引用块返回 undefined (渲染侧 MessageBubble.quoteCollapsed 按实体类型兜底折叠)。
 *  注意: TGMessage.quoteCollapsed 为消息级单布尔, 多条引用块各异折叠态时按首个实体优先 (TDLib 字段为实体级) */
export function firstQuoteCollapsed(ents: Record<string, Object>[]): boolean | undefined {
  for (const e of ents) {
    const t = obj(e['type']);
    if (t && tdType(e['type']) === 'textEntityTypeExpandableBlockQuote') {
      return t['is_collapsed'] === true;
    }
  }
  return undefined;
}

function mkEntity(type: string, offset: number, length: number): TGMessageEntity {
  return { type: type, offset: offset, length: length, url: '', language: '', userId: 0, customEmojiStickerId: '', mediaTimestamp: 0 };
}

/**
 * 发送侧富文本解析: 识别成对标记并转为 entities。
 * 支持: ```段落``` → pre, **粗体** → bold, __斜体__ → italic,
 *       ~~删除线~~ → strikethrough, `代码` → code, [文本](url) → text_link (03-4)。
 * 标记内的嵌套标记按纯文本处理 (避免歧义); offset/length 按 UTF-16 码元计 (与 Telegram 一致)。
 */
export function parseRichText(src: string): RichParseResult {
  const chunks: string[] = [];
  const entities: TGMessageEntity[] = [];
  let plainLen = 0;
  let i = 0;

  const pushPlain = (s: string): void => {
    if (s.length === 0) return;
    chunks.push(s);
    plainLen += s.length;
  };

  while (i < src.length) {
    // ```pre``` (三反引号优先于单反引号)
    if (src.startsWith('```', i)) {
      const end = src.indexOf('```', i + 3);
      if (end > i + 3) {
        const inner = src.substring(i + 3, end);
        entities.push(mkEntity('pre', plainLen, inner.length));
        pushPlain(inner);
        i = end + 3;
        continue;
      }
    }
    // **bold**
    if (src.startsWith('**', i)) {
      const end = src.indexOf('**', i + 2);
      if (end > i + 2) {
        const inner = src.substring(i + 2, end);
        entities.push(mkEntity('bold', plainLen, inner.length));
        pushPlain(inner);
        i = end + 2;
        continue;
      }
    }
    // __italic__
    if (src.startsWith('__', i)) {
      const end = src.indexOf('__', i + 2);
      if (end > i + 2) {
        const inner = src.substring(i + 2, end);
        entities.push(mkEntity('italic', plainLen, inner.length));
        pushPlain(inner);
        i = end + 2;
        continue;
      }
    }
    // ~~strikethrough~~
    if (src.startsWith('~~', i)) {
      const end = src.indexOf('~~', i + 2);
      if (end > i + 2) {
        const inner = src.substring(i + 2, end);
        entities.push(mkEntity('strikethrough', plainLen, inner.length));
        pushPlain(inner);
        i = end + 2;
        continue;
      }
    }
    // <u>underline</u> (HTML 标记)
    if (src.startsWith('<u>', i)) {
      const end = src.indexOf('</u>', i + 3);
      if (end > i + 3) {
        const inner = src.substring(i + 3, end);
        entities.push(mkEntity('underline', plainLen, inner.length));
        pushPlain(inner);
        i = end + 4;
        continue;
      }
    }
    // ||spoiler|| (双竖线)
    if (src.startsWith('||', i)) {
      const end = src.indexOf('||', i + 2);
      if (end > i + 2) {
        const inner = src.substring(i + 2, end);
        entities.push(mkEntity('spoiler', plainLen, inner.length));
        pushPlain(inner);
        i = end + 2;
        continue;
      }
    }
    // [text](url) → text_link (03-4): 括号平衡扫描 ')' (URL 可含括号, 如维基链接);
    // 文本/URL 任一为空不匹配 (TDLib 零长实体非法, 保持字面文本)
    if (src.charAt(i) === '[') {
      const linkStart = src.indexOf('](', i + 1);
      if (linkStart > i + 1) {
        let depth = 1;
        let end = linkStart + 2;
        while (end < src.length && depth > 0) {
          const c = src.charAt(end);
          if (c === '(') depth += 1;
          else if (c === ')') depth -= 1;
          end += 1;
        }
        const inner = src.substring(i + 1, linkStart);
        if (depth === 0 && inner.length > 0) {
          const url = src.substring(linkStart + 2, end - 1).trim();
          if (url.length > 0) {
            const ent = mkEntity('text_link', plainLen, inner.length);
            ent.url = url;
            entities.push(ent);
            pushPlain(inner);
            i = end;
            continue;
          }
        }
      }
    }
    // `code`
    if (src.charAt(i) === '`') {
      const end = src.indexOf('`', i + 1);
      if (end > i + 1) {
        const inner = src.substring(i + 1, end);
        entities.push(mkEntity('code', plainLen, inner.length));
        pushPlain(inner);
        i = end + 1;
        continue;
      }
    }
    pushPlain(src.charAt(i));
    i += 1;
  }

  return { plain: chunks.join(''), entities: entities };
}

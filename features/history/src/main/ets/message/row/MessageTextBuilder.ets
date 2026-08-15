// R64-2a: 自 pc/history/MessageTextBuilder.ets 迁入 (纯移动)
/**
 * 消息气泡富文本渲染 (从 MessageBubble.ets 拆出, 文件级 @Builder)
 * - TextContent/RichText/TextRow/SegText/EmojiCell 富文本渲染链 (实体样式/spoiler/自定义 emoji)
 * - 引用块折叠 (M4) / 长文本折叠 (M3) 展示; 链接悬停 tooltip (K-05) / 右键+触屏长按复制链接菜单 (K-09)
 * 数据经 MessageTextParams 单对象注入 (全局 @Builder 只接受一个参数, 按引用传递),
 * 状态与动作经 params 上抛, 不读写组件状态。
 */
import { TGMessage } from '@tgoh/core';
import { toFileUri } from '@tgoh/utils';
import { RenderRow, TextSegment } from '@tgoh/core';
import { EmojiCellState } from '@tgoh/core';
// R55 fix-13/fix-38: pre 块渲染集成 fix-14 CodeBlockView (契约 CodeBlockView({ code, language }),
// 见 PreBlockBuilder 注释; fix-38: 语言经 MessageTextParams.preLanguageOf 默认消费
// TextSegment.language — fix-37 扩展字段, commons/core 透传后即显示语言标签)
import { CodeBlockView } from './CodeBlockView';
import { StickerAnimView } from '../../pc/history/StickerAnimView';
import { SpoilerOverlay } from './SpoilerOverlay';
import { SYM_DOC_TEXT } from '@tgoh/uicomponents';

/** 长文本折叠阈值 (字符数): 超过则折叠为前 N 行 + 展开按钮 (M3, tdesktop: 超长消息折叠) */
const TEXT_COLLAPSE_LEN = 600;
/** 长文本折叠显示行数 (行高 = 正文字号 + 6) */
const TEXT_COLLAPSE_LINES = 6;
/** 空白 TextSegment (params 默认值)
 *  R55 fix-38: 补 fix-37 扩展字段默认值 (isPreBlock/language, 契约见 preLanguageOf/isPreSeg 注释;
 *  fix-37 字段落盘前不构成编译依赖的写法为可选字段 + 空值兜底, 见 fix-38 报告 §3) */
const BLANK_SEG: TextSegment = { text: '', bold: false, italic: false, code: false, strikethrough: false, underline: false, spoiler: false, isLink: false, url: '', isBlockquote: false, isCustomEmoji: false, customEmojiId: '', kind: '', value: '', isPreBlock: false, language: '' };
/** 空白 EmojiCellState (params 默认值) */
const BLANK_CELL: EmojiCellState = { format: '', fileId: 0, width: 0, height: 0, path: '' };

/** 文本渲染共享参数 (单对象收敛: 全局 @Builder 只接受一个参数, 按引用传递;
 *  数据由 MessageBubble build 预计算, 交互动作经回调上抛) */
export class MessageTextParams {
  /** 渲染行 (buildRenderRows 结果; 引用块连续片段整行分组) */
  renderRows: RenderRow[] = [];
  /** i18n 取文案回调 (父级注入; 资源缺失回退中文字面量, 同 MessageRowContentParams.rs) */
  rs: (key: string, fallback: string, ...args: Array<string | number>) => string =
    (k: string, f: string, ...a: Array<string | number>): string => f;
  /** 消息文本是否含引用块片段 (hasBlockquote 结果) */
  hasBlockquote: boolean = false;
  /** 无引用块时单 Text 路径片段 (buildSegments 结果, 与 renderRows 同帧同源) */
  fallbackSegs: TextSegment[] = [];
  /** 引用块是否折叠显示 (初始=quoteCollapsed, 用户展开后保持展开) */
  quoteFolded: boolean = false;
  /** 引用块折叠高度: 前 3 行文本 + 容器边距 (截断处由渐隐遮罩盖住) */
  quoteFoldedHeight: number = 0;
  /** 长文本是否折叠 (超过阈值且未展开; 展开后不折叠) */
  textCollapsed: boolean = false;
  /** 长文本折叠高度: 前 N 行文本 + 余量 (引用块行边距缓冲, 截断处由渐隐遮罩盖住) */
  foldedTextHeight: number = 0;
  /** 气泡底色 (长文本折叠渐隐遮罩终点色, 与气泡背景一致) */
  bubbleBgColor: ResourceColor = $r('app.color.pc_bubble_in');
  /** 已揭示的 spoiler 片段绝对索引集 (点击遮盖文本切换明文/遮盖) */
  revealedSpans: Set<number> = new Set<number>();
  /** 揭示动画中的 spoiler 片段绝对索引集 (动画中由 SpoilerOverlay 渲染粒子遮罩) */
  animatingSpans: Set<number> = new Set<number>();
  /** 当前悬停链接段的绝对片段索引 (-1 = 无) */
  hoveredLinkIdx: number = -1;
  /** 当前悬停链接段 URL (未悬停/非 url 段返回 '') */
  hoveredLinkUrl: string = '';
  /** 右键复制链接目标快照 (悬停态在菜单弹起/指针移向菜单项时可能复位, 以进入悬停瞬间的 URL 为准) */
  linkCtxUrl: string = '';
  /** 触屏长按命中的链接段绝对索引 (undefined = 无; Span/段级 onTouch Down 写入, Up/Cancel 复位 —
   *  触屏无悬停态, LongPress 菜单条件不能复用 hoveredLinkIdx, 见 touchLinkHit 注释;
   *  可选字段: 宿主装配字面量不传 (构建器内部划痕态), 读取一律 undefined 兜底) */
  touchLinkIdx?: number;
  /** 触屏命中链接 URL 快照 (undefined = 无; LongPress 菜单项点击时读取, 语义同 linkCtxUrl 悬停快照;
   *  经 LinkCtxMenuBuilderForUrl 闭包捕获, rebuild 不丢) */
  touchLinkUrl?: string;
  /** 消息正文字号 (聊天设置页可调, 非法值回退 14) */
  msgFontSize: () => number = () => 14;
  /** 行内渲染状态解析 (缓存查询集中在渲染前, 避免 @Builder 内多次 Map 访问) */
  emojiCellState: (seg: TextSegment) => EmojiCellState = (seg: TextSegment): EmojiCellState => BLANK_CELL;
  /** R55 fix-38: pre 块语言 (代码语言标签 — CodeBlockView 显示用)。默认直读
   *  TextSegment.language (fix-37 扩展字段, 默认 ''), commons/core 透传 TDLib
   *  pre.language 后即显示标签; 上游注入优先 (MessageBubble 装配处仍覆写 '' —
   *  属文件边界外, 见 fix-38 报告 §4-P1, 移除覆写即回落到本默认) */
  preLanguageOf: (seg: TextSegment) => string = (seg: TextSegment): string => seg.language ?? '';
  /** 点击 spoiler 片段切换揭示/遮盖 (多选模式让位切换选中; 未揭示文本段走粒子动画) */
  toggleSpoiler: (segIdx: number) => void = () => {};
  /** 粒子动画结束回调 (幂等): 移出动画集 + 真正揭示并持久化 */
  onSpoilerAnimFinished: (segIdx: number) => void = () => {};
  /** 点击展开折叠引用块 (会话级持久: 滚动往返不重置, 换消息/文本编辑自然失效) */
  expandQuote: () => void = () => {};
  /** 点击展开长文本 (会话级持久: 滚动往返不重置, 换消息/文本编辑自然失效) */
  expandText: () => void = () => {};
  /** 链接段 onHover 回调: 记录悬停段绝对索引 ('' 无 url 的链接段悬停仅记索引, 不变色不弹层) */
  setLinkHover: (absIdx: number, hover: boolean) => void = () => {};
  /** 链接段字体色: 悬停中且带 URL → 悬停色, 否则 accent (tdesktop: 悬停链接加深/提亮 accent) */
  linkFontColor: (seg: TextSegment, absIdx: number) => ResourceColor = (seg: TextSegment, absIdx: number): ResourceColor => {
    return $r('app.color.pc_accent');
  };
  /** 悬停链接段是否属于本行 (多行渲染时 bindPopup 只在该行弹, 防同消息多弹层) */
  rowHasHoveredLink: (row: RenderRow) => boolean = (): boolean => false;
  /** 复制链接到系统剪贴板 + toast (K-09; 复制目标取悬停快照 linkCtxUrl) */
  copyLink: (url: string) => void = () => {};
  /** 实体点击兜底 —— 链接段已由 Span onClick 直开; P1-18: 正文空白点击不再兜底打开链接
   *  (tdesktop 一致: 正文空白无副作用); 非 url 实体单个直执/多个弹菜单 */
  onEntityClick: () => void = () => {};
  /** 段级实体点击路由 (url/mention/hashtag/bot_command/email/phone 按 kind 路由;
   *  Span 与 Text onClick 同帧互斥由 linkSpanPending 兜底) */
  onSegmentClick: (seg: TextSegment) => void = () => {};
  /** 12-3 选区引用: 本消息最新文本选区全文偏移 (onTextSelectionChange 写入, 选择菜单读取;
   *  无选区/未启用 = 0,0) */
  selStart: number = 0;
  selEnd: number = 0;
  /** 12-3: 每行渲染行的全文起始字符偏移表 (与 renderRows 同序同源; 行内选区偏移 + 该值 = 全文偏移) */
  rowStarts: number[] = [];
  /** 12-3: 文本选区变化上抛 (行号 + 全文偏移; 宿主按行号收集跨行选区并拼接 —
   *  ArkUI 各渲染行 Text 独立报告选区, 仅传偏移会互相覆盖, 行号用于聚合) */
  onSelChange: (rowIdx: number, start: number, end: number) => void = () => {};
  /** 12-3: 选择菜单「引用所选」(全文偏移; 宿主按选区截取原文作 quote 片段并进入回复态) */
  onQuoteSel: (start: number, end: number) => void = () => {};
  /** 12-3: 选择菜单「复制」(全文偏移; 宿主按选区截取文本写系统剪贴板) */
  copySelText: (start: number, end: number) => void = () => {};
}

/** 文本行渲染参数 (单对象收敛: 全局 @Builder 只接受一个参数) */
export class TextRowParams {
  text: MessageTextParams = new MessageTextParams();
  row: RenderRow = { isBlockquote: false, segs: [], baseIdx: 0 };
  /** 12-3: 本行在消息原文中的起始字符偏移 (行内选区偏移 + 该值 = 全文偏移; 单 Text 路径=0) */
  charStart: number = 0;
  /** 12-3: 本行行号 (renderRows 下标; 单 Text 路径=0; 宿主按行号收集跨行选区) */
  rowIdx: number = 0;
}

/** 混排行内文本段渲染参数 (单对象收敛) */
export class SegTextParams {
  text: MessageTextParams = new MessageTextParams();
  seg: TextSegment = BLANK_SEG;
  absIdx: number = 0;
}

/** 行内自定义 emoji 渲染参数 (单对象收敛) */
export class EmojiCellParams {
  text: MessageTextParams = new MessageTextParams();
  es: EmojiCellState = BLANK_CELL;
  seg: TextSegment = BLANK_SEG;
  absIdx: number = 0;
}

/** 普通文本块渲染参数 (R55 fix-13: 行内含 pre 块拆块时, 普通段组仍走单 Text 渲染链;
 *  无 pre 块整行即单块, segBase=0/charStart=行起始, 与原单 Text 路径逐位等价) */
export class TextBlockParams {
  text: MessageTextParams = new MessageTextParams();
  /** 本块段组 (整行时 = 行全部段) */
  segs: TextSegment[] = [];
  /** 块首段在行内段列表中的索引 (绝对片段索引 = 行 baseIdx + segBase + 段内 idx) */
  segBase: number = 0;
  /** 块在消息原文中的起始字符偏移 (行起始偏移 + 块在行内偏移; 行内选区偏移 + 该值 = 全文偏移) */
  charStart: number = 0;
  /** 行号 (renderRows 下标; 宿主按行号收集跨行选区) */
  rowIdx: number = 0;
  /** 所属渲染行 (链接悬停 tooltip/右键菜单的行级判定) */
  row: RenderRow = { isBlockquote: false, segs: [], baseIdx: 0 };
}

/** 块内是否含自定义 emoji 段 (拆块后普通块内混排判定; 与行级 rowHasCustomEmoji 同语义) */
function blockHasCustomEmoji(segs: TextSegment[]): boolean {
  for (let i = 0; i < segs.length; i++) {
    if (segs[i].isCustomEmoji) return true;
  }
  return false;
}

/** 块内是否含揭示动画中的 spoiler 片段 (绝对索引 = 行 baseIdx + 块首段行内索引 + 段内 idx;
 *  与行级 rowHasAnimatingSpoiler 同语义) */
function blockHasAnimatingSpoiler(segs: TextSegment[], baseIdx: number, animatingSpans: Set<number>): boolean {
  if (animatingSpans.size === 0) return false;
  for (let i = 0; i < segs.length; i++) {
    if (animatingSpans.has(baseIdx + i)) return true;
  }
  return false;
}

/** K-09 触屏: 链接命中跟踪 (Span/段级 onTouch 消费; Down 记录命中段/URL, Up/Cancel 复位,
 *  其余类型不动 — 状态只在一个触摸序列内有效; absIdx<0 或 url 空 = 清除。
 *  任何后续触摸先复位再置位, 长按触发前状态恒干净 (防跨交互残留误弹菜单) */
function touchLinkHit(p: MessageTextParams, e: TouchEvent, absIdx: number, url: string): void {
  if (e.type === TouchType.Up || e.type === TouchType.Cancel) {
    p.touchLinkIdx = undefined;
    return;
  }
  if (e.type !== TouchType.Down) return;
  if (absIdx >= 0 && url.length > 0) {
    p.touchLinkIdx = absIdx;
    p.touchLinkUrl = url;
  } else {
    p.touchLinkIdx = undefined;
    p.touchLinkUrl = undefined;
  }
}

/** 触屏命中链接段是否属于本行 (多行渲染时 LongPress 菜单只在该行弹, 防跨行串弹; 行级判定
 *  语义同 rowHasHoveredLink — 触屏版) */
function rowHasTouchedLink(p: MessageTextParams, row: RenderRow): boolean {
  const idx = p.touchLinkIdx;
  if (idx === undefined || idx < 0) return false;
  const end = row.baseIdx + row.segs.length;
  return idx >= row.baseIdx && idx < end;
}

/** 普通文本块渲染 (拆块路径与整行单 Text 路径共用; 交互链 1:1:
 *  F11 逐属性叠加 / PC_01 bug-5 / J-07 code 段点击 / K-05 tooltip / K-09 右键复制 /
 *  12-3 选区跟踪与自定义选择菜单; 块内含自定义 emoji/动画 spoiler 段 → 块内 Row 混排
 *  (与整行混排路径同语义, 段级 Text 无跨段选区合并); 拆块路径跨块选区无法合并 —
 *  与自定义 emoji 混排路径同限制) */
@Builder
export function TextSpansBlockBuilder(tp: TextBlockParams) {
  if (blockHasCustomEmoji(tp.segs) || blockHasAnimatingSpoiler(tp.segs, tp.row.baseIdx + tp.segBase, tp.text.animatingSpans)) {
    // 块内含自定义 emoji / 揭示动画中的 spoiler → 块内 Row 混排 (同整行混排路径:
    // ArkUI Span 不支持图片/Canvas, 文本段拆独立 Text + 行内贴纸/粒子遮罩)
    Row() {
      ForEach(tp.segs, (seg: TextSegment, idx: number) => {
        if (seg.isCustomEmoji) {
          EmojiCellBuilder({ text: tp.text, es: tp.text.emojiCellState(seg), seg: seg, absIdx: tp.row.baseIdx + tp.segBase + idx })
        } else {
          SegTextBuilder({ text: tp.text, seg: seg, absIdx: tp.row.baseIdx + tp.segBase + idx })
        }
      }, (seg: TextSegment, idx: number) => String(idx) + (seg.isCustomEmoji ? 'e' : 't'))
    }
    .alignItems(VerticalAlign.Center)
    // 实体点击 —— 与单 Text 路径同入口 (spoiler/链接段点击同帧互斥由 handleEntityClick 兜底)
    .onClick(() => {
      tp.text.onEntityClick();
    })
  } else {
    Text() {
      ForEach(tp.segs, (seg: TextSegment, idx: number) => {
        // F11 (R48 A04 N1): 渲染链改逐属性叠加 — 不再 if/else-if 单分支互斥,
        // bold/italic/underline/strikethrough/code/spoiler 各自独立应用 (重叠实体组合样式不再丢失);
        // 仅真正互斥属性裁决: 字体色 (未揭示 spoiler 灰盖 > code 次级色 > 链接色 > 正文色,
        // 揭示后回落到底层样式) 与装饰线 (ArkUI decoration 单类型: strike > underline > 链接下划线;
        // 链接下划线排除 mention/code 段 — PC_01 bug-5 mention 仅链接色无下划线, J-07 code 的
        // isLink 仅作点击开关不参与链接样式; 链接色/悬停/点击按 isLink 独立叠加)
        Span(seg.text)
          .fontColor(seg.spoiler && !tp.text.revealedSpans.has(tp.row.baseIdx + tp.segBase + idx)
            ? $r('app.color.pc_text_hint')
            : (seg.code ? $r('app.color.pc_text_secondary')
              : (seg.isLink ? tp.text.linkFontColor(seg, tp.row.baseIdx + tp.segBase + idx) : $r('app.color.pc_text'))))
          // PC_01 bug-5: mention 段 (bold+isLink) 不再强制加粗, 仅保留链接色 (tdesktop 一致)
          .fontWeight(seg.bold && !seg.isLink ? FontWeight.Bold : FontWeight.Normal)
          .fontStyle(seg.italic ? FontStyle.Italic : FontStyle.Normal)
          .fontFamily(seg.code ? 'HarmonyOS Sans Mono' : 'HarmonyOS Sans')
          .decoration(seg.strikethrough ? { type: TextDecorationType.LineThrough }
            : (seg.underline ? { type: TextDecorationType.Underline }
              : (seg.isLink && seg.kind !== 'mention' && seg.kind !== 'code' ? { type: TextDecorationType.Underline } : { type: TextDecorationType.None })))
          // K-05: 链接段悬停高亮 (仅 url 段变色; mention 等无 url 段悬停无变化; spoiler 遮盖期不触发)
          .onHover(seg.isLink && !seg.spoiler ? (h: boolean): void => { tp.text.setLinkHover(tp.row.baseIdx + tp.segBase + idx, h); } : (h: boolean): void => {})
          // K-09 触屏: 段级触摸命中跟踪 (触屏无悬停态; 链接段 Down 记录命中, 非链接段/spoiler 遮盖段
          // Down 清除残留 — 任何后续触摸先复位, 长按前状态恒干净, 供 LongPress 菜单条件消费)
          .onTouch(seg.isLink && !seg.spoiler ? (e: TouchEvent): void => { touchLinkHit(tp.text, e, tp.row.baseIdx + tp.segBase + idx, seg.url); } : (e: TouchEvent): void => { touchLinkHit(tp.text, e, -1, ''); })
          // 点击: spoiler 段揭示/遮盖切换优先 (原 spoiler 分支语义, 遮盖期链接点击让位);
          // 链接段段级点击 (url/mention/hashtag/bot_command/email/phone/code 按 kind 路由,
          // Span 与 Text onClick 同帧互斥由 linkSpanPending 兜底); 其余无段级点击走正文兜底
          .onClick(seg.spoiler ? () => { tp.text.toggleSpoiler(tp.row.baseIdx + tp.segBase + idx); }
            : (seg.isLink ? () => { tp.text.onSegmentClick(seg); } : () => {}))
      }, (seg: TextSegment, idx: number) => String(idx))
    }
    .fontSize(tp.text.msgFontSize())
    .lineHeight(tp.text.msgFontSize() + 6)
    // 启用文本选择复制 (PC 端核心交互, tdesktop 鼠标选词)
    .textSelectable(TextSelectableMode.SELECTABLE_FOCUSABLE)
    .copyOption(CopyOptions.LocalDevice)
    // 12-3 选区引用: 跟踪选区 (块内偏移 + 块起始偏移 = 全文偏移, 供菜单「引用」消费);
    // 自定义选择菜单 (复制/引用所选) 替换系统选择菜单 — 与 PC 选中文本→右键引用对齐。
    // 仅单 Text 路径绑定: 混排/拆块路径跨块选区无法合并 (拆块 = 普通块与 pre 块交替,
    // pre 块 CodeBlockView 自带独立 Text), 维持系统选择菜单 (零回归); 行号一并上抛 —
    // 跨行拖选时各渲染行独立报告, 宿主按行收集拼接 (选择柄选区点击外部后仍保留,
    // 菜单「引用」经宿主选区查询兜底)
    .onTextSelectionChange((s: number, e: number): void => {
      tp.text.selStart = tp.charStart + s;
      tp.text.selEnd = tp.charStart + e;
      tp.text.onSelChange(tp.rowIdx, tp.text.selStart, tp.text.selEnd);
    })
    .bindSelectionMenu(TextSpanType.MIXED, () => { SelectionQuoteMenuBuilder(tp.text) }, TextResponseType.SELECT)
    // K-05: 链接段 URL tooltip (Span 不支持 bindPopup, 锚定整块 Text; 手动 show 由 Span 级 onHover 驱动,
    // 且仅当悬停段属于本行才弹 — 多行消息防多 Text 同时弹层)
    .bindPopup(tp.text.rowHasHoveredLink(tp.row) && tp.text.hoveredLinkUrl.length > 0, linkPopup(tp.text.hoveredLinkUrl))
    // K-09: 链接段右键复制链接 (条件与 tooltip 同源: 悬停链接段才弹复制菜单, 非链接区空菜单占位)
    .bindContextMenu(tp.text.rowHasHoveredLink(tp.row) && tp.text.hoveredLinkUrl.length > 0 ? () => { LinkCtxMenuBuilder(tp.text) } : () => {}, ResponseType.RightClick)
    // K-09 触屏: LongPress 双绑 (契约 §2.2/§3#8: 只绑 RightClick 触屏长按没菜单); 条件用触屏命中
    // (非悬停), 行级判定防跨行串弹; 复制目标取触屏快照 touchLinkUrl (闭包捕获进菜单项, rebuild 不丢)
    .bindContextMenu(rowHasTouchedLink(tp.text, tp.row) && (tp.text.touchLinkUrl ?? '').length > 0 ? () => { LinkCtxMenuBuilderForUrl(tp.text, tp.text.touchLinkUrl ?? '') } : () => {}, ResponseType.LongPress)
    // 实体点击兜底 —— 链接段已由 Span onClick 直开; P1-18: 正文空白点击不再兜底打开链接
    // (tdesktop 一致: 正文空白无副作用); 非 url 实体单个直执/多个弹菜单
    .onClick(() => {
      tp.text.onEntityClick();
    })
  }
}

/** 长文本折叠判定: 超过阈值且未展开 (展开后不折叠) */
export function textCollapsed(textLen: number, textExpanded: boolean): boolean {
  return textLen > TEXT_COLLAPSE_LEN && !textExpanded;
}

/** 折叠高度: 前 N 行文本 + 余量 (引用块行边距缓冲, 截断处由渐隐遮罩盖住) */
export function foldedTextHeight(fontSize: number): number {
  return TEXT_COLLAPSE_LINES * (fontSize + 6) + 14;
}

/** 引用块初始折叠态: mapper 已填 quoteCollapsed (TDLib ExpandableBlockQuote.is_collapsed) 优先;
 *  undefined 时兜底 expandable_blockquote 默认折叠 (tdesktop 一致) */
export function quoteCollapsed(msg: TGMessage): boolean {
  if (msg.quoteCollapsed !== undefined) return msg.quoteCollapsed;
  const ents = msg.entities;
  for (let i = 0; i < ents.length; i++) {
    if (ents[i].type === 'expandable_blockquote') return true;
  }
  return false;
}

/** 引用块是否折叠显示 (初始=quoteCollapsed, 用户展开后保持展开) */
export function quoteFolded(msg: TGMessage, quoteExpanded: boolean): boolean {
  return quoteCollapsed(msg) && !quoteExpanded;
}

/** 引用块折叠高度: 前 3 行文本 + 容器边距 (截断处由渐隐遮罩盖住) */
export function quoteFoldedHeight(fontSize: number): number {
  return 3 * (fontSize + 6) + 18;
}

/** 行是否含自定义 emoji 段 (决定 TextRow 混排渲染路径) */
function rowHasCustomEmoji(row: RenderRow): boolean {
  for (let i = 0; i < row.segs.length; i++) {
    if (row.segs[i].isCustomEmoji) return true;
  }
  return false;
}

/** 行是否含揭示动画中的 spoiler 片段 (决定该行切 Row 混排路径渲染粒子遮罩) */
function rowHasAnimatingSpoiler(row: RenderRow, animatingSpans: Set<number>): boolean {
  if (animatingSpans.size === 0) return false;
  const end = row.baseIdx + row.segs.length;
  for (let i = row.baseIdx; i < end; i++) {
    if (animatingSpans.has(i)) return true;
  }
  return false;
}

/** 行内拆分块 (R55 fix-13): 含 pre 块的行拆为普通文本块 / pre 块交替序列;
 *  segBase: 块首段在行内段列表中的索引 (绝对片段索引 = 行 baseIdx + segBase + 段内 idx);
 *  charOffset: 块首在行内文本中的字符偏移 (选区偏移换算用) */
interface RowBlock {
  isPre: boolean;
  segs: TextSegment[];
  segBase: number;
  charOffset: number;
}

/** pre 块判定 (R55 fix-38): 优先消费 TextSegment.isPreBlock (fix-37 扩展字段, 默认 false;
 *  commons/core applyStyle 对 pre 实体透传前恒 false), 未标记时回退 fix-13 启发式
 *  「含换行的 code 段」(TDLib ``` 包裹的代码块实体基本必含换行, 行内 code 单行) —
 *  数据链路透传前行为零回归; 透传后单行 ``` 块 (如 ```js x ```) 也正确落入 pre 块渲染。
 *  注: 启发式回退保留后, 多行行内 code (极罕见) 仍会落入 pre 块 — 待 applyStyle 显式
 *  标记 isPreBlock 后可收紧为单字段判定 (见 fix-38 报告 §5) */
function isPreSeg(seg: TextSegment): boolean {
  return seg.isPreBlock === true || (seg.kind === 'code' && seg.text.indexOf('\n') >= 0);
}

/** 行内 pre 块拆分: pre 段抽为独立块 (块级, tdesktop 代码块前后断行), 相邻普通段合并为
 *  文本块; 无 pre 段返回空数组 (调用方走原路径, 零回归) */
function splitPreBlocks(row: RenderRow): RowBlock[] {
  const blocks: RowBlock[] = [];
  let cur: TextSegment[] = [];
  let curBase: number = 0;
  let curOffset: number = 0;
  let offset: number = 0;
  for (let i = 0; i < row.segs.length; i++) {
    const s: TextSegment = row.segs[i];
    if (isPreSeg(s)) {
      if (cur.length > 0) {
        blocks.push({ isPre: false, segs: cur, segBase: curBase, charOffset: curOffset });
        cur = [];
      }
      blocks.push({ isPre: true, segs: [s], segBase: i, charOffset: offset });
    } else {
      if (cur.length === 0) {
        curBase = i;
        curOffset = offset;
      }
      cur.push(s);
    }
    offset += s.text.length;
  }
  if (cur.length > 0) {
    blocks.push({ isPre: false, segs: cur, segBase: curBase, charOffset: curOffset });
  }
  return blocks;
}

/** 链接 URL tooltip 参数 (完整 URL; 悬停驱动 show, 不随外部点击/ESC 关闭) */
function linkPopup(url: string): PopupOptions {
  return { message: url, placement: Placement.Top, mask: false, autoCancel: false, onWillDismiss: false };
}

/** 消息正文区: 长文本折叠 (M3, >600 字符前 6 行 + 展开按钮) / 普通富文本 — 从 MessageBubble build 拆出 */
@Builder
export function TextContentBuilder(p: MessageTextParams) {
  if (p.textCollapsed) {
    Stack({ alignContent: Alignment.Bottom }) {
      RichTextBuilder(p)
      // 底部渐隐遮罩 (折叠截断处淡出到气泡底色; 纯装饰, 不拦截下方文本的
      // spoiler/链接点击 — 渐隐区实体可正常点击揭示/路由)
      Column()
        .width('100%')
        .height(28)
        .linearGradient({
          direction: GradientDirection.Bottom,
          colors: [[Color.Transparent, 0.0], [p.bubbleBgColor, 1.0]]
        })
        .hitTestBehavior(HitTestMode.None)
    }
    .width('100%')
    .constraintSize({ maxHeight: p.foldedTextHeight })
    .clip(true)
    // 展开全部按钮 (点击后本消息不再折叠)
    Row() {
      Text(p.rs('text_expand_all', '展开全部'))
        .fontSize(13)
        .fontColor($r('app.color.pc_accent'))
    }
    .width('100%')
    .justifyContent(FlexAlign.Center)
    .padding({ top: 6 })
    .onClick(() => { p.expandText(); })
  } else {
    RichTextBuilder(p)
  }
}

/** 富文本区: 引用块整行分组渲染 (左侧 3px 竖线 + 浅底色容器; M4 折叠限高+渐隐+展开按钮);
 *  无引用块走单 Text 原样路径, 其余实体样式零回归 */
@Builder
export function RichTextBuilder(p: MessageTextParams) {
  if (p.hasBlockquote) {
    ForEach(p.renderRows, (row: RenderRow, idx: number) => {
      if (row.isBlockquote) {
        Stack({ alignContent: Alignment.BottomEnd }) {
          Row() {
            TextRowBuilder({ text: p, row: row, charStart: p.rowStarts[idx] ?? 0, rowIdx: idx })
          }
          .width('100%')
          .padding({ left: 8, top: 4, bottom: 4, right: 4 })
          .backgroundColor($r('app.color.pc_hover'))
          .borderRadius(6)
          .border({ width: { left: 3 }, color: $r('app.color.pc_text_hint') })
          .margin({ top: 3, bottom: 3 })
          .constraintSize(p.quoteFolded ? { maxHeight: p.quoteFoldedHeight } : {})
          .clip(p.quoteFolded)
          // 引用块折叠态: 底部渐隐遮罩 + 展开按钮 (点击后本消息引用块不再折叠);
          // 遮罩纯装饰 HitTestMode.None 不吞下方引用文本点击 (同文本折叠遮罩),
          // 展开按钮拆为独立兄弟节点保持可点 (None 下遮罩自身不再收事件)
          if (p.quoteFolded) {
            Column()
              .width('100%')
              .height(36)
              .linearGradient({
                direction: GradientDirection.Bottom,
                colors: [[Color.Transparent, 0.0], [$r('app.color.pc_hover'), 0.6]]
              })
              .hitTestBehavior(HitTestMode.None)
            Row() {
              Text(p.rs('text_expand_all', '展开全部'))
                .fontSize(12)
                .fontColor($r('app.color.pc_accent'))
            }
            .width('100%')
            .justifyContent(FlexAlign.End)
            .padding({ right: 8, bottom: 3 })
            .onClick(() => { p.expandQuote(); })
          }
        }
        .width('100%')
      } else {
        TextRowBuilder({ text: p, row: row, charStart: p.rowStarts[idx] ?? 0, rowIdx: idx })
      }
    }, (row: RenderRow) => String(row.baseIdx) + (row.isBlockquote ? 'q' : 't'))
  } else {
    TextRowBuilder({ text: p, row: { isBlockquote: false, segs: p.fallbackSegs, baseIdx: 0 }, charStart: 0, rowIdx: 0 })
  }
}

/** 12-3 文本选择菜单 (替换系统选择菜单, TextResponseType.SELECT 响应; PC 选中文本→右键引用的
 *  鸿蒙等价交互): 「复制」写剪贴板 + 「引用所选」带选区片段进入回复态。
 *  R34: 菜单项按有无有效选区灰显 (enabled) — 无选区/未跟踪 (折叠态) 时防空操作 */
@Builder
export function SelectionQuoteMenuBuilder(p: MessageTextParams) {
  Menu() {
    MenuItemGroup() {
      MenuItem({ content: p.rs('copy', '复制') })
        .enabled(p.selEnd > p.selStart)
        .onClick(() => { p.copySelText(p.selStart, p.selEnd); })
      MenuItem({ content: p.rs('quote_sel', '引用所选') })
        .enabled(p.selEnd > p.selStart)
        .onClick(() => { p.onQuoteSel(p.selStart, p.selEnd); })
    }
  }
}

/** 单行富文本渲染: span 级实体样式 + spoiler 点击揭示 (未揭示灰色遮盖; M6: 动画行切 Row 混排,
 *  SegText 挂 SpoilerOverlay 粒子遮罩); R55 fix-13: 含 pre 块 (代码块) 的行垂直拆块渲染 —
 *  pre 块独立容器 (fix-14 CodeBlockView), 普通文本块保持单 Text 渲染链 (拆块即 tdesktop
 *  代码块前后断行的块级语义) */
@Builder
export function TextRowBuilder(rp: TextRowParams) {
  if (splitPreBlocks(rp.row).length > 0) {
    // 含 pre 块行: 拆块渲染 (见 PreBlocksBuilder; 行内 code 段不受影响仍走行内样式)
    PreBlocksBuilder({ text: rp.text, row: rp.row, charStart: rp.charStart, rowIdx: rp.rowIdx })
  } else if (rowHasCustomEmoji(rp.row) || rowHasAnimatingSpoiler(rp.row, rp.text.animatingSpans)) {
    // 含自定义 emoji / 揭示动画中的 spoiler 的行 → Row 混排 (ArkUI Span 不支持图片/Canvas,
    // 文本段拆独立 Text + 行内贴纸/粒子遮罩)
    Row() {
      ForEach(rp.row.segs, (seg: TextSegment, idx: number) => {
        if (seg.isCustomEmoji) {
          EmojiCellBuilder({ text: rp.text, es: rp.text.emojiCellState(seg), seg: seg, absIdx: rp.row.baseIdx + idx })
        } else {
          SegTextBuilder({ text: rp.text, seg: seg, absIdx: rp.row.baseIdx + idx })
        }
      }, (seg: TextSegment, idx: number) => String(idx) + (seg.isCustomEmoji ? 'e' : 't'))
    }
    .alignItems(VerticalAlign.Center)
    // 实体点击 —— 与单 Text 路径同入口 (spoiler/链接段点击同帧互斥由 handleEntityClick 兜底)
    .onClick(() => {
      rp.text.onEntityClick();
    })
  } else {
    // 普通行: 单 Text + Span 渲染链 (交互链与样式裁决见 TextSpansBlockBuilder,
    // 拆块前单 Text 路径整体抽取, 零回归)
    TextSpansBlockBuilder({ text: rp.text, segs: rp.row.segs, segBase: 0, charStart: rp.charStart, rowIdx: rp.rowIdx, row: rp.row })
  }
}

/** 含 pre 块行的渲染参数 (单对象收敛) */
export class PreBlocksParams {
  text: MessageTextParams = new MessageTextParams();
  row: RenderRow = { isBlockquote: false, segs: [], baseIdx: 0 };
  /** 本行在消息原文中的起始字符偏移 (普通块各自叠加块内偏移; pre 块无选区跟踪) */
  charStart: number = 0;
  /** 行号 (renderRows 下标) */
  rowIdx: number = 0;
}

/** 含 pre 块的行: 垂直拆块渲染 (普通文本块 / pre 块独立容器交替; 跨块文本选区无法合并,
 *  与自定义 emoji 混排路径同限制 — 拆块内普通块各自绑定选区跟踪, 偏移按块偏移换算) */
@Builder
function PreBlocksBuilder(bp: PreBlocksParams) {
  ForEach(splitPreBlocks(bp.row), (b: RowBlock, i: number) => {
    if (b.isPre) {
      PreBlockBuilder({ text: bp.text, seg: b.segs[0], absIdx: bp.row.baseIdx + b.segBase })
    } else {
      TextSpansBlockBuilder({ text: bp.text, segs: b.segs, segBase: b.segBase,
        charStart: bp.charStart + b.charOffset, rowIdx: bp.rowIdx, row: bp.row })
    }
  }, (b: RowBlock, i: number) => String(b.segBase) + (b.isPre ? 'p' : 't'))
}

/** pre 块渲染参数 (单对象收敛) */
export class PreBlockParams {
  text: MessageTextParams = new MessageTextParams();
  seg: TextSegment = BLANK_SEG;
  absIdx: number = 0;
}

/** pre 块容器 (R55 fix-13 第一阶段 / fix-38 语言链路): 集成 fix-14 CodeBlockView (契约 CodeBlockView({
 *  code, language }), 组件自带底色 pc_input_bg/圆角 8/语言标签/垂直滚动/轻量语法高亮;
 *  language 空 → 不显示标签; fix-38: 语言经 preLanguageOf 默认消费 TextSegment.language,
 *  commons/core 透传 + 上游覆写移除后即显示)。本层补: 左 3px accent 竖线 (tdesktop 代码块左缘竖线语义,
 *  即本阶段「边框」需求; tdesktop 代码块本无外框, 底色+圆角+左竖线即其完整样式) +
 *  J-07 段级点击复制 (code/pre 段复制, 与行内 code 同路由)。
 *  水平滚动需求: CodeBlockView 为垂直滚动 + 软换行设计 (fix-14 决策), tdesktop 式长行横滚
 *  待 fix-14 在 CodeBlockView 内调整 (见 fix-13 报告) */
@Builder
export function PreBlockBuilder(pp: PreBlockParams) {
  Column() {
    CodeBlockView({ code: pp.seg.text, language: pp.text.preLanguageOf(pp.seg) })
  }
  .width('100%')
  .border({ width: { left: 3 }, color: $r('app.color.pc_accent') })
  .borderRadius(8)
  .clip(true)
  .margin({ top: 3, bottom: 3 })
  // J-07: pre 段点击复制 (CodeBlockView 内部 Text 无段级点击, 复制动作挂容器层;
  // 文本选择复制不受影响 — onClick 仅在无选择点击时触发)
  .onClick(() => { pp.text.onSegmentClick(pp.seg); })
}

/** 混排行内文本段 (样式链与 Span 分支 1:1 对齐 — F11 同为逐属性叠加, 裁决规则同 TextRowBuilder;
 *  M6: 动画 spoiler 由 SpoilerOverlay 渲染 — 真实文本垫底 + 粒子遮罩, 动画结束回调真正揭示) */
@Builder
export function SegTextBuilder(sp: SegTextParams) {
  if (sp.seg.spoiler && sp.text.animatingSpans.has(sp.absIdx)) {
    SpoilerOverlay({
      text: sp.seg.text,
      fontSize: sp.text.msgFontSize(),
      lineHeight: sp.text.msgFontSize() + 6,
      onFinished: (): void => { sp.text.onSpoilerAnimFinished(sp.absIdx); }
    })
  } else {
    // F11 (R48 A04 N1): 逐属性叠加 — bold/italic/underline/strikethrough/code/spoiler 各自独立应用,
    // 不再 if/else-if 单分支互斥; 字体色/装饰线仲裁规则与 Span 路径一致 (见 TextRowBuilder 注释)
    Text(sp.seg.text)
      .fontSize(sp.text.msgFontSize())
      .lineHeight(sp.text.msgFontSize() + 6)
      .fontColor(sp.seg.spoiler && !sp.text.revealedSpans.has(sp.absIdx)
        ? $r('app.color.pc_text_hint')
        : (sp.seg.code ? $r('app.color.pc_text_secondary')
          : (sp.seg.isLink ? sp.text.linkFontColor(sp.seg, sp.absIdx) : $r('app.color.pc_text'))))
      // PC_01 bug-5: mention 段 (bold+isLink) 不再强制加粗, 仅保留链接色 (与 Span 分支 1:1 对齐)
      .fontWeight(sp.seg.bold && !sp.seg.isLink ? FontWeight.Bold : FontWeight.Normal)
      .fontStyle(sp.seg.italic ? FontStyle.Italic : FontStyle.Normal)
      .fontFamily(sp.seg.code ? 'HarmonyOS Sans Mono' : 'HarmonyOS Sans')
      .decoration(sp.seg.strikethrough ? { type: TextDecorationType.LineThrough }
        : (sp.seg.underline ? { type: TextDecorationType.Underline }
          : (sp.seg.isLink && sp.seg.kind !== 'mention' && sp.seg.kind !== 'code' ? { type: TextDecorationType.Underline } : { type: TextDecorationType.None })))
      .textSelectable(TextSelectableMode.SELECTABLE_FOCUSABLE)
      .copyOption(CopyOptions.LocalDevice)
      // K-05: 链接段悬停高亮 + URL tooltip (独立 Text 直接段级锚定弹层, 仅悬停段弹; spoiler 遮盖期不触发)
      .onHover(sp.seg.isLink && !sp.seg.spoiler ? (h: boolean): void => { sp.text.setLinkHover(sp.absIdx, h); } : (h: boolean): void => {})
      // K-09 触屏: 段级触摸命中跟踪 (段 Text 组件即命中目标; 链接段 Down 记录命中,
      // 非链接段 Down 清除残留 — 长按前状态恒干净, 供 LongPress 菜单条件消费)
      .onTouch(sp.seg.isLink && !sp.seg.spoiler ? (e: TouchEvent): void => { touchLinkHit(sp.text, e, sp.absIdx, sp.seg.url); } : (e: TouchEvent): void => { touchLinkHit(sp.text, e, -1, ''); })
      .bindPopup(!sp.seg.spoiler && sp.text.hoveredLinkIdx === sp.absIdx && sp.seg.url.length > 0, linkPopup(sp.seg.url))
      // 点击: spoiler 段揭示/遮盖切换优先 (遮盖期链接点击让位); 链接段段级点击
      // (url/mention/hashtag/bot_command/email/phone/code 按 kind 路由;
      // Row onClick 同帧互斥由 linkSpanPending 兜底, 防二次打开)
      .onClick(sp.seg.spoiler ? () => { sp.text.toggleSpoiler(sp.absIdx); }
        : (sp.seg.isLink ? () => { sp.text.onSegmentClick(sp.seg); } : () => {}))
      // K-09: 链接段右键复制链接 (条件同 tooltip, 非链接区空菜单占位)
      .bindContextMenu(!sp.seg.spoiler && sp.text.hoveredLinkIdx === sp.absIdx && sp.seg.url.length > 0 ? () => { LinkCtxMenuBuilder(sp.text) } : () => {}, ResponseType.RightClick)
      // K-09 触屏: LongPress 双绑 (契约 §2.2/§3#8); 段级组件即命中目标, 条件不依赖悬停态,
      // 命中标记经上方 onTouch 写入 (Down 先于长按识别, 菜单构建时已就位); 复制目标取段自身 URL
      // (闭包捕获进菜单项, rebuild 不丢)
      .bindContextMenu(!sp.seg.spoiler && sp.text.touchLinkIdx === sp.absIdx && sp.seg.url.length > 0 ? () => { LinkCtxMenuBuilderForUrl(sp.text, sp.seg.url) } : () => {}, ResponseType.LongPress)
  }
}

/** 行内自定义 emoji (18px; tgs→StickerAnimView 动画, webp 本体/webm 缩略图→Image; 拉取中/失败回退原文) */
@Builder
export function EmojiCellBuilder(ep: EmojiCellParams) {
  if (ep.seg.spoiler && !ep.text.revealedSpans.has(ep.absIdx)) {
    // 未揭示 spoiler: 与文本段一致遮盖 (点击揭示后显示贴纸)
    Text(ep.seg.text.length > 0 ? ep.seg.text : '🙂')
      .fontSize(16)
      .fontColor($r('app.color.pc_text_hint'))
      .onClick(() => { ep.text.toggleSpoiler(ep.absIdx); })
  } else if (ep.es.format === 'tgs' && ep.es.fileId > 0) {
    // tgs 动画贴纸: StickerAnimView 内部下载 + rlottie 播放 (与 StickerBubble 同链路)
    StickerAnimView({
      fileId: ep.es.fileId,
      mediaWidth: ep.es.width,
      mediaHeight: ep.es.height,
      displaySize: 18
    })
    .width(18)
    .height(18)
    .margin({ left: 1, right: 1 })
  } else if (ep.es.path.length > 0) {
    // webp 本体 / webm 缩略图: 本地路径静态显示
    Image(toFileUri(ep.es.path))
      .width(18)
      .height(18)
      .objectFit(ImageFit.Contain)
      // 行内小图降采样 (18vp → 36px @2x)
      .sourceSize({ width: 36, height: 36 })
      .margin({ left: 1, right: 1 })
  } else {
    // 拉取中/拉取失败: 回退实体原文 (通常为 emoji 字符)
    Text(ep.seg.text.length > 0 ? ep.seg.text : '🙂')
      .fontSize(ep.text.msgFontSize())
      .lineHeight(ep.text.msgFontSize() + 6)
  }
}

/** 链接段右键菜单 (K-09 复制链接; 复制目标取悬停快照 linkCtxUrl, 不依赖菜单弹起后的悬停态) */
@Builder
export function LinkCtxMenuBuilder(p: MessageTextParams) {
  Menu() {
    MenuItem({ content: p.rs('copy_link', '复制链接'), startIcon: SYM_DOC_TEXT })
      .onClick(() => {
        p.copyLink(p.linkCtxUrl);
      })
  }
}

/** 链接段菜单 (K-09 复制链接; url 经闭包捕获 — 触屏 LongPress 无悬停快照可依赖, 菜单项点击时
 *  读取捕获的 URL (语义等价于悬停快照 linkCtxUrl), 且菜单弹起后 rebuild 不丢;
 *  右键路径仍用 LinkCtxMenuBuilder 读 linkCtxUrl) */
@Builder
export function LinkCtxMenuBuilderForUrl(p: MessageTextParams, url: string) {
  Menu() {
    MenuItem({ content: p.rs('copy_link', '复制链接'), startIcon: SYM_DOC_TEXT })
      .onClick(() => {
        p.copyLink(url);
      })
  }
}

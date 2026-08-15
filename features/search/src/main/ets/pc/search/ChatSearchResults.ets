import { TGMessage, rs } from '@tgoh/core';
import { formatClock } from '@tgoh/utils';

/** 命中高亮分段 */
interface HighlightPart {
  text: string;
  hit: boolean;
}

/** LazyForEach 数据源 (IDataSource/DataChangeListener 为 ArkUI 全局类型):
 *  update 内部做尾部追加检测 — loadMore 续页 (旧列表 id 序列是新列表前缀) → 逐条 onDataAdd
 *  增量追加, 免整表 onDataReloaded 丢滚动位置 (对齐 SearchOverlay FIX-05 / HistoryDataSource 约定);
 *  其余 (切词/清空/重排/同长度重载) → onDataReloaded 兜底 */
class ChatSearchResultDS implements IDataSource {
  private items: TGMessage[] = [];
  private listeners: DataChangeListener[] = [];

  totalCount(): number {
    return this.items.length;
  }

  getData(index: number): TGMessage {
    return this.items[index];
  }

  registerDataChangeListener(listener: DataChangeListener): void {
    // 重复注册去重 (if/else 重建窗口期 LazyForEach 可能对同一实例重复注册, 对齐 HistoryDataSource)
    if (this.listeners.indexOf(listener) >= 0) {
      return;
    }
    this.listeners.push(listener);
  }

  unregisterDataChangeListener(listener: DataChangeListener): void {
    const idx = this.listeners.indexOf(listener);
    if (idx >= 0) {
      this.listeners.splice(idx, 1);
    }
  }

  update(items: TGMessage[]): void {
    const old = this.items;
    // loadMore 续页: 旧列表 id 序列是新列表前缀 → 逐条 onDataAdd (免整表 reload 丢滚动位置)
    if (items.length > old.length && old.length > 0) {
      let prefixOk = true;
      for (let i = 0; i < old.length; i++) {
        if (old[i].id !== items[i].id) {
          prefixOk = false;
          break;
        }
      }
      if (prefixOk) {
        this.items = items;
        for (const l of this.listeners) {
          for (let i = old.length; i < items.length; i++) {
            l.onDataAdd(i);
          }
        }
        return;
      }
    }
    this.items = items;
    for (const l of this.listeners) {
      l.onDataReloaded();
    }
  }
}

/**
 * 会话内搜索结果列表 (搜索中/空输入提示/无结果/命中词高亮列表)
 * 纯展示: 行点击经 onJump 上抛; 滚动控制经 listScroller 由父组件传入 (↑/↓ 导航把高亮行滚入视野)
 * R38 FIX-06: List>ForEach 改 List>LazyForEach — 长列表虚拟化只渲染可视区 (R37 FIX-20 P0 #3);
 * 行键内嵌渲染字段 → 内容/高亮变化 → 键变 → 行重建 (官方: 键值唯一 + 键变才刷新)
 */
@ComponentV2
export struct ChatSearchResults {
  /** R38 FIX-06: 数据成员由普通成员改 @Param @Monitor — 父组件重渲染传新值时同步数据源
   *  (LazyForEach 键不变的行不随父组件刷新, R36 纪律: 动态行需显式 update 通知 + 键含渲染字段) */
  @Param results: TGMessage[] = [];
  @Param query: string = '';
  @Param searching: boolean = false;
  /** 媒体筛选 tab 索引: 空 query + 非全部 = 媒体浏览模式 (不显示"输入关键词"提示) */
  @Param filterIdx: number = 0;
  /** 当前定位结果序号 (-1=未定位) */
  @Param hitIndex: number = -1;
  /** 13-1 日期降级: 首屏结果可能被客户端过滤全滤 (results=0 但 hasMore), 空态显示续翻提示 */
  @Param hasMore: boolean = false;
  /** 空态"加载更多"回调 (仅 hasMore 时生效; 续翻加载中防重复由父组件 loadingMore 守卫) */
  @Param onLoadMore: () => void = () => {};
  /** 结果列表滚动控制器 (父组件 ↑/↓ 导航时把高亮行滚入视野) */
  @Param listScroller: Scroller = new Scroller();
  @Param onJump: (m: TGMessage, index: number) => void = () => {};

  /** LazyForEach 数据源 (行键由键生成器内嵌渲染字段, 见 build) */
  private ds: ChatSearchResultDS = new ChatSearchResultDS();

  /** R38 FIX-06: 数据源初始同步 (@Monitor 不触发于初始化, 对齐 PCDialogPickList; 后续变化由各 watcher 兜底) */
  aboutToAppear(): void {
    this.ds.update(this.results);
  }

  /** R38 FIX-06: 数据源同步 — update 通知 LazyForEach 重算键, 键含渲染字段 → 变化行重建 */
  @Monitor('results')
  private onResultsChanged(): void {
    this.ds.update(this.results);
  }

  @Monitor('query')
  private onQueryChanged(): void {
    // query 影响命中词高亮分段 → 键变 → 行重建
    this.ds.update(this.results);
  }

  @Monitor('hitIndex')
  private onHitIndexChanged(): void {
    // 定位标记 (index === hitIndex 行底色) 入键 → 仅新旧两行键变 → 局部重建
    this.ds.update(this.results);
  }

  /** 消息预览文本: 长文本命中词超出前窗口时围绕命中位置截取 (R41 D5 — 原硬截前 50 字符,
   *  中后段命中 → 预览不含命中词 → 高亮不可见; 现保证预览必含命中词, 对齐 PC 语义
   *  「结果显示关键词命中上下文/高亮」) */
  private buildPreview(m: TGMessage): string {
    if (m.text.length > 0) return this.snippetAroundHit(m.text, 50);
    if (m.mediaCaption.length > 0) return rs('placeholder_image', '[图]') + ' ' + m.mediaCaption;
    if (m.mediaFileName.length > 0) return rs('placeholder_file', '[文件]') + ' ' + m.mediaFileName;
    return rs('placeholder_media', '[媒体]');
  }

  /** 命中上下文截取: 无命中/命中在前窗口内 → 保持原截前逻辑; 命中超窗 → 窗口左移至命中位置
   *  (命中前保留约半窗上下文, 前文优先), 命中词必完整含于窗口 (超长关键词右扩窗口兜底) */
  private snippetAroundHit(text: string, maxLen: number): string {
    const q: string = this.query.trim();
    if (q.length === 0) {
      return text.length > maxLen ? text.substring(0, maxLen) + '…' : text;
    }
    if (text.length <= maxLen) {
      return text;
    }
    const idx: number = text.toLowerCase().indexOf(q.toLowerCase());
    if (idx < 0 || idx + q.length <= maxLen) {
      return text.substring(0, maxLen) + '…';
    }
    let start: number = idx - Math.floor(maxLen / 2);
    if (start < 0) start = 0;
    let end: number = start + maxLen;
    if (end < idx + q.length) end = idx + q.length;
    if (end > text.length) {
      end = text.length;
      start = end - maxLen;
      if (start < 0) start = 0;
    }
    return (start > 0 ? '…' : '') + text.substring(start, end) + (end < text.length ? '…' : '');
  }

  /** 命中词高亮分段 (大小写不敏感, 循环标记全部命中段; 与 MessageBubble 段落式 Span 渲染对齐) */
  private highlightParts(preview: string): HighlightPart[] {
    const q: string = this.query.trim();
    if (q.length === 0) {
      return [{ text: preview, hit: false }];
    }
    const lower: string = preview.toLowerCase();
    const ql: string = q.toLowerCase();
    const parts: HighlightPart[] = [];
    let pos: number = 0;
    let idx: number = lower.indexOf(ql, pos);
    while (idx >= 0) {
      // 命中前普通段 + 命中段; 从命中尾部继续查下一处 (q 非空保证 pos 严格前进, 无死循环)
      if (idx > pos) parts.push({ text: preview.substring(pos, idx), hit: false });
      parts.push({ text: preview.substring(idx, idx + q.length), hit: true });
      pos = idx + q.length;
      idx = lower.indexOf(ql, pos);
    }
    if (pos < preview.length) {
      parts.push({ text: preview.substring(pos), hit: false });
    }
    return parts;
  }

  /** 行键文本字段摘要: 首 64 字符 + 长度 + FNV-1a 哈希 — R52 P2: 超长消息全文入键 → 键串膨胀、
   *  每键比较开销随文本线性增长; 摘要可检出任意位置改动 (前缀/长度/哈希任一变化) → 键变 → 行重建,
   *  行为不变 (哈希算法与 DialogsDataSource.hashSig 同款同契约) */
  private keyPart(s: string): string {
    return (s.length > 64 ? s.substring(0, 64) : s) + '_' + String(s.length) + '_' + this.hashText(s);
  }

  /** FNV-1a 32 位哈希 → 十六进制 (非密码学用途, 仅键摘要: 防同前缀同长度字符串撞键致漏刷新) */
  private hashText(s: string): string {
    if (s.length === 0) {
      return '0';
    }
    let h = 0x811c9dc5;
    for (let i = 0; i < s.length; i++) {
      h ^= s.charCodeAt(i);
      h = (h * 0x01000193) >>> 0;
    }
    return h.toString(16);
  }

  build() {
    Column() {
      // 结果列表
      if (this.searching) {
        Column() {
          Text(rs('searching', '搜索中…'))
            .fontSize(13)
            .fontColor($r('app.color.pc_text_hint'))
        }
        .width('100%')
        .layoutWeight(1)
        .justifyContent(FlexAlign.Center)
      } else if (this.query.trim().length === 0 && this.filterIdx === 0) {
        Column() {
          Text(rs('search_keyword_hint', '输入关键词搜索消息'))
            .fontSize(13)
            .fontColor($r('app.color.pc_text_hint'))
        }
        .width('100%')
        .layoutWeight(1)
        .justifyContent(FlexAlign.Center)
      } else if (this.results.length === 0) {
        Column() {
          // 13-1 日期降级空态: 首屏全部被客户端过滤 (results=0 但 hasMore) 时提示可续翻,
          // 点击加载下一页, 防"无搜索结果"死胡同 (搜索后端仍有匹配, 仅未翻到在日期范围内的一页)
          Text(this.hasMore ? rs('search_empty_more', '暂无匹配结果，点击加载更多') : rs('no_search_results', '无搜索结果'))
            .fontSize(13)
            .fontColor($r('app.color.pc_text_hint'))
        }
        .width('100%')
        .layoutWeight(1)
        .justifyContent(FlexAlign.Center)
        .onClick(() => { if (this.hasMore) { this.onLoadMore(); } })
      } else {
        List({ scroller: this.listScroller }) {
          LazyForEach(this.ds, (m: TGMessage, index: number) => {
            ListItem() {
              Row() {
                Column() {
                  // 命中词高亮分段渲染 (R10-07: 键含索引防重复段 key 冲突)
                  Text() {
                    ForEach(this.highlightParts(this.buildPreview(m)), (p: HighlightPart, i: number) => {
                      Span(p.text)
                        .fontColor(p.hit ? $r('app.color.pc_accent') : $r('app.color.pc_text'))
                        .fontWeight(p.hit ? FontWeight.Medium : FontWeight.Normal)
                    }, (p: HighlightPart, i: number) => String(i))
                  }
                  .fontSize(14)
                  .maxLines(2)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                  Text(formatClock(m.date))
                    .fontSize(11)
                    .fontColor($r('app.color.pc_text_hint'))
                    .margin({ top: 2 })
                }
                .layoutWeight(1)
                .alignItems(HorizontalAlign.Start)
              }
              .width('100%')
              .padding({ left: 16, right: 16, top: 8, bottom: 8 })
              .backgroundColor(index === this.hitIndex ? $r('app.color.pc_hover') : Color.Transparent)
            }
            .onClick(() => { this.onJump(m, index); })
            // R40 FIX-06: 可点行无障碍文案 (复用 message_hint key, 对齐 SearchResultOverlay R39 FIX-09
            // 消息行风格: 语义前缀 + 时间 + 预览; 会话内结果无会话标题, 省略 chatTitle 段)
            .accessibilityText(rs('message_hint', '消息') + ' ' + formatClock(m.date) + ' ' + this.buildPreview(m))
            // R38 FIX-06: 行键 = msg id + 渲染字段 (预览三段 + 日期 + 高亮词 + 定位标记) —
            // 内容/高亮变化 → 键变 → 行重建; 同 id 行复用防错位 (官方键值唯一性/一致性要求)
            // R52 FIX-101: 文本字段经 keyPart 摘要 (首 64 字符+长度+FNV-1a 哈希) 代替全文,
            // 超长消息 (数十 KB) 不再膨胀键串/线性拖慢键比较; 摘要可检出任意位置改动, 行为不变
          }, (m: TGMessage, index: number) => {
            return String(m.id) + '_' + this.keyPart(m.text) + '_' + this.keyPart(m.mediaCaption)
              + '_' + this.keyPart(m.mediaFileName) + '_' + String(m.date) + '_' + this.query
              + '_' + (index === this.hitIndex ? 'h' : 'n');
          })
        }
        .layoutWeight(1)
        .divider({ strokeWidth: 0.5, color: $r('app.color.pc_divider') })
        .cachedCount(8)   // R38 FIX-06: 可视区前后缓冲 (官方长列表最佳实践, 对齐 SearchOverlay FIX-05)
      }
    }
    .width('100%')
    .layoutWeight(1)
  }
}

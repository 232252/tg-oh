import { TGMessage } from '@tgoh/core';

/** 引用片段在目标消息原文中的匹配区间 (UTF-16 code units, end 不含)
 *  (R64-2c: 随 QuoteHighlight 自 HistoryPanel.ets 迁移, 原行区间 163-167) */
export interface QuoteRange {
  start: number;
  end: number;
}

/**
 * 引用段高亮条 (R64-2c: 从 HistoryPanel.ets 保守抽取, 行为零变化)
 *
 * 来源: HistoryPanel.ets 原 quoteSegmentHighlight @Builder (行区间 3489-3513) +
 * quoteSnippetText 方法 (行区间 1323-1333) + QuoteRange 接口 (行区间 163-167)
 *
 * 职责: 跳转目标消息行内叠加引用片段高亮 — 显示 quoteJumpRange 区间原文片段
 * (截断 60 字符), 行内垂直居中, 文本起始侧锚定 (入站=头像右侧, 出站=气泡右侧)
 * 由外层 Stack alignContent 控制。目标消息非当前行/区间失效返回空串时不渲染。
 *
 * props:
 * - target: 行内命中消息 (单消息行=msg.id===highlightMsgId; 相册组=任一组员命中,
 *   见宿主 quoteHighlightTarget; null=无命中 → 不渲染)
 * - range: 引用区间 (宿主 quoteJumpRange; null/越界 → 不渲染)
 *
 * 语义零变: 原 builder 条件 (target!==null && quoteSnippetText(target).length>0)
 * 与区间/截断逻辑逐字迁入 (snippet() 即原 quoteSnippetText 本体); 外层宿主
 * 仍以 quoteJumpRange!==null 守卫条件调用, 双重守卫与原实现一致。
 */
@ComponentV2
export struct QuoteHighlight {
  /** 行内命中消息 (null → 不渲染) */
  @Param target: TGMessage | null = null;
  /** 引用片段在目标原文中的匹配区间 (宿主 quoteJumpRange; null → 不渲染) */
  @Param range: QuoteRange | null = null;

  /** 引用段显示文本 (原 HistoryPanel.quoteSnippetText): range 区间在目标消息原文
   *  (正文优先, 媒体 caption 兜底 — 与宿主 resolveQuoteRange 取原文规则一致) 中的
   *  片段, 截断防超长; 区间越界 (消息内容编辑变化) 返回空串 → 高亮条不渲染 */
  private snippet(msg: TGMessage): string {
    const r = this.range;
    if (r === null) return '';
    const original: string = msg.text.length > 0 ? msg.text : msg.mediaCaption;
    if (r.start < 0 || r.end > original.length || r.start >= r.end) return '';
    const s: string = original.substring(r.start, r.end);
    return s.length > 60 ? s.substring(0, 60) + '…' : s;
  }

  /** build() 禁局部语句 (ArkTS) — 经私有方法取值; target 为空返回空串不渲染 */
  private visibleText(): string {
    const t = this.target;
    if (t === null) return '';
    return this.snippet(t);
  }

  private marginLeft(): number {
    const t = this.target;
    return t !== null && t.isOutgoing ? 0 : 56;
  }

  private marginRight(): number {
    const t = this.target;
    return t !== null && t.isOutgoing ? 12 : 0;
  }

  build() {
    if (this.visibleText().length > 0) {
      Row() {
        Text(this.visibleText())
          .fontSize(12)
          .fontColor($r('app.color.pc_accent'))
          .backgroundColor($r('app.color.pc_selected_bg'))
          .borderRadius(4)
          .padding({ left: 6, right: 6, top: 2, bottom: 2 })
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .constraintSize({ maxWidth: 300 })
      }
      .margin({ left: this.marginLeft(), right: this.marginRight() })
      .opacity(0.9)
      // 高亮条不拦截下层消息行点击 (hover/双击/右键等手势照常)
      .hitTestBehavior(HitTestMode.Transparent)
    }
  }
}

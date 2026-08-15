/**
 * 联想浮层面板 (emoji 短码 / hashtag 合并, 消除重复容器骨架)。
 *
 * - TGEmojiSuggest: emoji 联想浮层 (输入 :短码 → 点击替换)
 * - TGHashtagSuggest: hashtag 联想浮层 (输入 #前缀 → 点击替换)
 * 两浮层共用 TGSuggestPanelBody 容器 (List + 浮层样式 + 定位), 仅 kind 区分行渲染/面板宽度;
 * 联想计算与插入由 Composer 持有, 纯展示。
 */
@ComponentV2
struct TGSuggestPanelBody {
  @Param kind: string = 'emoji';
  @Param items: string[] = [];
  @Param query: string = '';
  @Param onPick: (item: string) => void = () => {};

  private panelWidth(): number {
    return this.kind === 'emoji' ? 180 : 200;
  }

  private panelHeight(): number {
    return Math.min(180, this.items.length * 36);
  }

  build() {
    Column() {
      List() {
        ForEach(this.items, (item: string) => {
          ListItem() {
            Row() {
              if (this.kind === 'emoji') {
                Text(item)
                  .fontSize(16)
                  .width(36)
                  .textAlign(TextAlign.Center)
                Text(':' + this.query)
                  .fontSize(12)
                  .fontColor($r('app.color.pc_text_hint'))
                  .layoutWeight(1)
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
              } else {
                Text('#' + item)
                  .fontSize(13)
                  .fontColor($r('app.color.pc_accent'))
                  .layoutWeight(1)
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
              }
            }
            .width('100%')
            .height(36)
            .padding({ left: 8, right: 8 })
            .onClick(() => { this.onPick(item); })
          }
        }, (item: string) => item)
      }
      .width('100%')
      .height(this.panelHeight())
      .scrollBar(BarState.Off)
    }
    .width(this.panelWidth())
    .backgroundColor($r('app.color.pc_header'))
    .borderRadius(10)
    .shadow({ radius: 16, color: $r('app.color.pc_shadow'), offsetY: 4 })
    .border({ width: 1, color: $r('app.color.pc_divider') })
    .position({ x: 12, y: -this.panelHeight() - 6 })
  }
}

/**
 * emoji 联想浮层 (从 Composer 抽出)
 * 输入 :短码 → 点击替换; 纯展示, 联想计算与插入由 Composer 持有。
 *
 * - suggestions: 匹配的 emoji 列表
 * - query: ':' 后的短码查询词 (行内展示 ":query")
 * - onPick: 点击 emoji 回调
 * 薄包装: 转发 TGSuggestPanelBody (kind='emoji'), 调用点语义不变。
 */
@ComponentV2
export struct TGEmojiSuggest {
  @Param suggestions: string[] = [];
  @Param query: string = '';
  @Param onPick: (e: string) => void = () => {};

  build() {
    TGSuggestPanelBody({
      kind: 'emoji',
      items: this.suggestions,
      query: this.query,
      onPick: (e: string) => { this.onPick(e); }
    })
  }
}

/**
 * hashtag 联想浮层 (从 Composer 抽出)
 * 输入 #前缀 → 点击替换; 纯展示, 联想计算与插入由 Composer 持有。
 *
 * - tags: 匹配的标签列表 (不含 '#' 前缀)
 * - onPick: 点击标签回调
 * 薄包装: 转发 TGSuggestPanelBody (kind='hashtag'), 调用点语义不变。
 */
@ComponentV2
export struct TGHashtagSuggest {
  @Param tags: string[] = [];
  @Param onPick: (tag: string) => void = () => {};

  build() {
    TGSuggestPanelBody({
      kind: 'hashtag',
      items: this.tags,
      query: '',
      onPick: (tag: string) => { this.onPick(tag); }
    })
  }
}

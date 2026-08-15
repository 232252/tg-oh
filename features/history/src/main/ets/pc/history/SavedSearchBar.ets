/**
 * 收藏夹搜索过滤条 chips (R64-2c: 从 HistoryPanel.ets 保守抽取, 行为零变化)
 *
 * 来源: HistoryPanel.ets 原 savedScopeChip @Builder (行区间 1169-1185) +
 * savedTagFilterChip @Builder (行区间 1187-1205)
 *
 * 职责: 收藏夹搜索浮层 ('savedsearch') 顶部两条 chip 行:
 * - SavedScopeChip: 搜索范围 chip (全部 / 当前子区; 选中高亮, 点击切换并重搜)
 * - SavedTagFilterChip: 标签过滤 chip (emoji 空串=全部标签; 选中高亮, 点击切换并重搜)。
 *   自定义 emoji 标签 (emoji='') 由调用方不渲染 chip — searchSavedMessages 侧仅接线
 *   reactionTypeEmoji 变体 (TDLibService.ets:2843-2846 注记), 无 custom 变体可过滤。
 *
 * 纯展示: 选中态经 @Param 注入 (selectedScopeId/selectedTagEmoji), 点击经 @Event
 * 上抛 (宿主 setSavedSearchScope/setSavedSearchTag 执行清结果重搜, 内部含同值早退)。
 * 样式/尺寸 (maxWidth 140 / 圆角 12 / 选中白字 pc_accent 底) 与原 builder 逐字一致。
 */
@ComponentV2
export struct SavedScopeChip {
  /** 当前选中范围 (宿主 savedSearchScopeId; 0=全部子区) — 与 topicId 相等即高亮 */
  @Param selectedScopeId: number = 0;
  /** 本 chip 代表的范围 id (0=全部, >0=子区) */
  @Param topicId: number = 0;
  /** chip 文案 (如 '全部' / 子区名; 由宿主预取, 超宽省略) */
  @Param name: string = '';
  /** 点击上抛本 chip 范围 (宿主 setSavedSearchScope → 清结果重搜) */
  @Event onSelect: (topicId: number) => void = () => {};

  build() {
    Row() {
      Text(this.name)
        .fontSize(12)
        .fontColor(this.selectedScopeId === this.topicId ? Color.White : $r('app.color.pc_text_secondary'))
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
    }
    .constraintSize({ maxWidth: 140 })
    .padding({ left: 10, right: 10, top: 4, bottom: 4 })
    .borderRadius(12)
    .backgroundColor(this.selectedScopeId === this.topicId ? $r('app.color.pc_accent') : $r('app.color.pc_bg'))
    .onClick(() => { this.onSelect(this.topicId); })
    .accessibilityText(this.name)
  }
}

/** 标签过滤 chip (F35 24-A24-01; 语义同 SavedScopeChip, 按 emoji 匹配高亮) */
@ComponentV2
export struct SavedTagFilterChip {
  /** 当前选中的标签过滤 (宿主 savedSearchTagEmoji; 空串=全部标签) — 与 emoji 相等即高亮 */
  @Param selectedTagEmoji: string = '';
  /** 本 chip 代表的标签 emoji ('' = 「全部」清除标签过滤) */
  @Param emoji: string = '';
  /** chip 文案 (宿主 savedTagDisplay: 命名标签显示名称, 无名称显示 emoji) */
  @Param display: string = '';
  /** 点击上抛本 chip 标签 (宿主 setSavedSearchTag → 清结果重搜) */
  @Event onSelect: (emoji: string) => void = () => {};

  build() {
    Row() {
      Text(this.display)
        .fontSize(12)
        .fontColor(this.selectedTagEmoji === this.emoji ? Color.White : $r('app.color.pc_text_secondary'))
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
    }
    .constraintSize({ maxWidth: 140 })
    .padding({ left: 10, right: 10, top: 4, bottom: 4 })
    .borderRadius(12)
    .backgroundColor(this.selectedTagEmoji === this.emoji ? $r('app.color.pc_accent') : $r('app.color.pc_bg'))
    .onClick(() => { this.onSelect(this.emoji); })
    .accessibilityText(this.display)
  }
}

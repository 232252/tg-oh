// R65-G4: 自 HistoryPanel.ets 拆出 (纯移动; 原注释随迁)
// 职责: 收藏夹内搜索结果浮层 ('savedsearch' 路由内容; 原 panelSheetBuilder savedsearch 分支) —
// 顶栏返回 + 范围 chip (全部/当前子区) + 标签过滤 chip 行 + 结果统计/搜索态/结果列表 + 分页加载。
import { rs } from '@tgoh/core';
import { SavedTagItem } from '@tgoh/uicomponents';
import { formatHistoryDate, rsPlural } from '@tgoh/utils';
import { SavedScopeChip, SavedTagFilterChip } from './SavedSearchBar';

/** 24e: 收藏夹内搜索结果条目 (searchSavedMessages → foundChatMessages 逐条映射) */
export interface SavedSearchItem {
  msgId: number;
  date: number;      // unix 秒
  text: string;      // 预览文本 (媒体消息带类型前缀)
  topicId: number;   // 所属子区 (saved_messages_topic_id; 0=无子区)
  topicName: string; // 子区名 (scope=全部 时展示; 空=无)
}

/**
 * 收藏夹内搜索结果浮层 (R65-G4: 自 HistoryPanel.panelSheetBuilder 'savedsearch' 分支拆出, 行为零变化)
 *
 * props: scopeId/tagEmoji/tags/items/total/nextId/loading 为宿主搜索状态快照下行;
 * curTopicId/curTopicName 为当前子区 (chip 展示; 0=无子区 → 不渲染当前子区 chip);
 * 交互 (关闭/切范围/切标签/加载更多/点击结果) 经回调上抛宿主执行
 * (closeOverlay/setSavedSearchScope/setSavedSearchTag/runSavedSearch/jumpToSavedSearchItem)。
 */
@ComponentV2
export struct SavedSearchPanel {
  /** 24e: 搜索范围 (0=全部子区, >0=当前子区; 打开浮层时默认取当前子区, 浮层内可切换) */
  @Param scopeId: number = 0;
  /** F35: 当前选中的标签过滤 (''=全部标签。自定义 emoji 标签 chip 不可点选) */
  @Param tagEmoji: string = '';
  /** F35: 标签 chip 列表 (fetchSavedTags 共用解析) */
  @Param tags: SavedTagItem[] = [];
  /** 搜索结果条目 */
  @Param items: SavedSearchItem[] = [];
  /** 结果总数 (0=未知, 以已加载数兜底) */
  @Param total: number = 0;
  /** 下一页游标 (next_from_message_id; 0=无更多) */
  @Param nextId: number = 0;
  /** 搜索中 (首搜/翻页) */
  @Param loading: boolean = false;
  /** 当前子区 id (0=无; 打开浮层时处于某子区 → 提供"当前子区" chip) */
  @Param curTopicId: number = 0;
  /** 当前子区名 (宿主 savedTopicName 预算) */
  @Param curTopicName: string = '';
  /** 关闭浮层 (宿主复位 overlayPage + syncFloaterFlag) */
  @Param onClose: () => void = () => {};
  /** 切换搜索范围 (0=全部子区, topicId=当前子区; 宿主 setSavedSearchScope 清结果重搜) */
  @Param onSelectScope: (topicId: number) => void = () => {};
  /** 切换标签过滤 (''=全部; 宿主 setSavedSearchTag 清结果重搜) */
  @Param onSelectTag: (emoji: string) => void = () => {};
  /** 分页加载更多 (宿主 runSavedSearch(false), next_from_message_id 游标) */
  @Param onLoadMore: () => void = () => {};
  /** 点击结果 (宿主 jumpToSavedSearchItem: 关浮层 + 切子区 + 跳转消息) */
  @Param onJumpItem: (item: SavedSearchItem) => void = () => {};

  /** i18n: 复数文案取词 (rsPlural 三级回退; host 空守卫防 getHostContext()! 非空断言, 与 rs 同款模式) */
  private rsPluralText(key: string, n: number, fallback: string): string {
    const host = this.getUIContext().getHostContext();
    if (host) {
      return rsPlural(host.resourceManager, key, n, fallback);
    }
    return fallback;
  }

  /** F35: 标签 chip 文本 (命名标签显示名称, 无名称显示 emoji; 与 SavedTagsPicker.tagDisplay 同源) */
  private savedTagDisplay(item: SavedTagItem): string {
    if (item.label.length > 0) {
      return item.label;
    }
    return item.customEmojiId !== '' ? rs('tag_placeholder', '#标签') : item.emoji;
  }

  build() {
    // 24e: 收藏夹内搜索结果浮层 (searchSavedMessages; 顶栏返回 + 范围 chip + 结果列表)
    Column() {
      // 顶栏: 返回 + 标题 + 范围 chip (全部 / 当前子区, 切换即重搜)
      Row() {
        Text('‹')
          .fontSize(18)
          .fontColor($r('app.color.pc_accent'))
          .width(32)
          .height(40)
          .onClick(() => {
            this.onClose();
          })
          .accessibilityText(rs('back', '返回'))
        Text(rs('history_saved_search_label', '搜索已保存的消息'))
          .fontSize(15)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.pc_text'))
          .layoutWeight(1)
        // R64-2c: savedScopeChip → SavedScopeChip 组件 (同目录 SavedSearchBar.ets)
        SavedScopeChip({
          selectedScopeId: this.scopeId,
          topicId: 0,
          name: rs('all', '全部'),
          onSelect: (topicId: number): void => { this.onSelectScope(topicId); }
        })
        // 打开浮层时处于某子区 → 提供"当前子区" chip (PC: 搜索框按当前子区过滤)
        if (this.curTopicId > 0) {
          SavedScopeChip({
            selectedScopeId: this.scopeId,
            topicId: this.curTopicId,
            name: this.curTopicName,
            onSelect: (topicId: number): void => { this.onSelectScope(topicId); }
          })
        }
      }
      .width('100%')
      .height(44)
      .padding({ left: 4, right: 10 })
      .backgroundColor($r('app.color.pc_header'))
      .border({ width: { bottom: 1 }, color: $r('app.color.pc_divider') })
      // F35 (24-A24-01): 标签过滤 chip 行 (fetchSavedTags 列表; 「全部」清除标签过滤,
      // 点击标签 chip 带 tag 重搜 — searchSavedMessages tagEmoji 参数; 空 query 时
      // 仅按标签浏览; 自定义 emoji 标签不渲染 chip, 见 savedTagFilterChip 注记)
      if (this.tags.length > 0) {
        Scroll() {
          Row({ space: 8 }) {
            // R64-2c: savedTagFilterChip → SavedTagFilterChip 组件 (同目录 SavedSearchBar.ets)
            SavedTagFilterChip({
              selectedTagEmoji: this.tagEmoji,
              emoji: '',
              display: rs('all', '全部'),
              onSelect: (emoji: string): void => { this.onSelectTag(emoji); }
            })
            ForEach(this.tags, (item: SavedTagItem) => {
              if (item.emoji.length > 0) {
                SavedTagFilterChip({
                  selectedTagEmoji: this.tagEmoji,
                  emoji: item.emoji,
                  display: this.savedTagDisplay(item),
                  onSelect: (emoji: string): void => { this.onSelectTag(emoji); }
                })
              }
            }, (item: SavedTagItem) => item.customEmojiId !== '' ? 'c' + item.customEmojiId : 'e' + item.emoji)
          }
          .padding({ left: 12, right: 12 })
        }
        .scrollable(ScrollDirection.Horizontal)
        .scrollBar(BarState.Off)
        .width('100%')
        .height(36)
        .border({ width: { bottom: 1 }, color: $r('app.color.pc_divider') })
      }
      // 结果统计行 (total_count 未知=0 时兜底为已加载数; FIX-42b: 复数资源)
      if (this.items.length > 0) {
        Text(this.rsPluralText('search_results_count', this.total,
          rs('history_total_prefix', '共') + ' ' + String(this.total) + ' ' + rs('history_results_suffix', '条结果')))
          .fontSize(12)
          .fontColor($r('app.color.pc_text_hint'))
          .width('100%')
          .padding({ left: 12, top: 8, bottom: 2 })
      }
      if (this.loading && this.items.length === 0) {
        Text(rs('searching', '搜索中…'))
          .fontSize(12)
          .fontColor($r('app.color.pc_text_hint'))
          .padding(24)
      } else if (this.items.length === 0) {
        Text(rs('history_no_match_msg', '没有匹配的消息'))
          .fontSize(12)
          .fontColor($r('app.color.pc_text_hint'))
          .padding(24)
      } else {
        // 结果列表 + 分页加载更多 (单根 Column 承载, 满足 if/else 分支单根约束)
        Column() {
          List({ space: 0 }) {
            ForEach(this.items, (item: SavedSearchItem) => {
              ListItem() {
                // 结果行: 预览文本 + 日期 (+ 子区名, 仅全部范围展示)
                Row() {
                  Column() {
                    Text(item.text)
                      .fontSize(14)
                      .fontColor($r('app.color.pc_text'))
                      .maxLines(2)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                    Row({ space: 6 }) {
                      Text(formatHistoryDate(item.date))
                        .fontSize(12)
                        .fontColor($r('app.color.pc_text_secondary'))
                      if (this.scopeId === 0 && item.topicName.length > 0) {
                        Text('· ' + item.topicName)
                          .fontSize(12)
                          .fontColor($r('app.color.pc_text_secondary'))
                          .maxLines(1)
                          .textOverflow({ overflow: TextOverflow.Ellipsis })
                      }
                    }
                    .margin({ top: 2 })
                  }
                  .alignItems(HorizontalAlign.Start)
                  .layoutWeight(1)
                }
                .width('100%')
                .padding({ left: 12, right: 12, top: 9, bottom: 9 })
                .onClick(() => { this.onJumpItem(item); })
                .accessibilityText(item.text)
              }
            }, (item: SavedSearchItem) => String(item.msgId))
          }
          .width('100%')
          .layoutWeight(1)
          // 分页: next_from_message_id 游标加载更多 (searchSavedMessages 返回 foundChatMessages)
          if (this.nextId > 0) {
            Text(this.loading ? rs('loading', '加载中…') : rs('history_load_more', '加载更多'))
              .fontSize(13)
              .fontColor($r('app.color.pc_accent'))
              .width('100%')
              .textAlign(TextAlign.Center)
              .padding(10)
              .onClick(() => { this.onLoadMore(); })
          }
        }
        .width('100%')
        .layoutWeight(1)
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor($r('app.color.pc_header'))
  }
}

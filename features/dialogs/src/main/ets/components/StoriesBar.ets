// R64-D1: 自 ui/screens/DialogsScreen.ets 拆出 — storiesBar() @Builder (原 1136-1206 行区间)
// 来源行区间: StoriesRingItem 接口 66-85 / 常量 121-125 / storiesBar @Builder 1139-1206
// 纯移动+组件化, 行为零变化: 数据/渲染/点击链路逐字保留, 回调经 @Event onOpenStories 上抛。
import { rs } from '@tgoh/core';
import { ThemeManager } from '@tgoh/uicomponents';
import { TGAvatar } from '@tgoh/uicomponents';

/** 顶部 Stories 圆环数据项 (StoriesStore 契约字段, 详见 report-R12-stories-listui.md;
 *  结构对应 TDLib chatActiveStories 的未读聚合: chat_id + stories[] 未读数) */
export interface StoriesRingItem {
  /** 故事发布会话 id (自己的故事 = 自身 user id) */
  chatId: number;
  /** 显示名 (自己的故事由 UI 覆写为『我的故事』) */
  name: string;
  /** 头像本地路径 (refreshStoryRing 按 Dialogs 缓存回填; 未命中空则首字母兜底) */
  avatarUrl: string;
  /** 未读故事数 (>0 → 渐变圆环; >1 → 右上角数字徽标) */
  unreadCount: number;
  /** 该会话故事总数 (含已读; 专辑长度语义, 本期 UI 不展示, 供查看器联动) */
  storyCount: number;
  /** 点击打开的起始故事 id (未读优先; 打开即 openStory 已读上报语义, 由查看器消费) */
  firstStoryId: number;
  /** 是否自己的故事 (名字覆写『我的故事』) */
  isSelf: boolean;
  /** P1 收官 (第 8 波): 「查看全部」哨兵标记 — StoriesStore.getRingItems 超限
   *  (STORIES_RING_LIMIT) 截断后尾部追加, chatId 恒 0 (名字已由 store 预填
   *  rs('stories_view_all')); 点击消费见 openStories, 渲染为普通环即显示『查看全部』 */
  isMore?: boolean;
}

/** 顶部 Stories 圆环横条 (tdesktop 会话列表顶部故事列表):
 *  渐变环=未读, 细灰环=已读, 右上角徽标=未读数>1; 名字 11px 单行省略。
 *  数据 = StoriesStore.getRingItems() (自己 + 最近活跃未读会话聚合, 首期范围)。
 *  R64-D1: 原 DialogsScreen.storiesBar() @Builder 组件化 — 数据经 @Param storyItems,
 *  点击经 @Event onOpenStories 上抛 (页面 openStories 消费: 318 事件发布/查看全部哨兵)。 */
@ComponentV2
export struct StoriesBar {
  @Param storyItems: StoriesRingItem[] = [];
  /** 圆环点击回调 (页面 openStories 消费: OpenStories=318 发布 / isMore 哨兵走 notifyViewAll) */
  @Event onOpenStories: (item: StoriesRingItem) => void = (item: StoriesRingItem) => {};
  /** 顶部 Stories 圆环外径 (规范 5.3 头像 56vp → 62 环 + 3vp 白间隙 + 56 头像, R52 P3-06 对齐) */
  private static readonly STORIES_RING: number = 62;
  /** 顶部 Stories 圆环下名字字号 (tdesktop 小字 11px, 无 FONT_11 令牌取字面量) */
  private static readonly STORIES_NAME_FONT: number = 11;
  /** Telegram 故事渐变四色 (Android StoryGradient: 蓝→青→粉→紫, 45° 斜向) */
  private static readonly STORIES_GRADIENT: string[] = ['#6AB5FF', '#19B5FF', '#DE6FA1', '#B26AF2'];

  build() {
    Scroll() {
      // 头像间距 12vp (规范 5.3; 原 14vp 偏差, R52 P3-06 对齐)
      Row({ space: 12 }) {
        ForEach(this.storyItems, (item: StoriesRingItem) => {
          Column() {
            Stack({ alignContent: Alignment.TopEnd }) {
              if (item.unreadCount > 0) {
                // 未读: Telegram 故事渐变圆环 (Android StoryGradient 四色 45°)
                Circle()
                  .width(StoriesBar.STORIES_RING)
                  .height(StoriesBar.STORIES_RING)
                  .linearGradient({
                    angle: 45,
                    colors: [[StoriesBar.STORIES_GRADIENT[0], 0.0],
                      [StoriesBar.STORIES_GRADIENT[1], 0.34],
                      [StoriesBar.STORIES_GRADIENT[2], 0.67],
                      [StoriesBar.STORIES_GRADIENT[3], 1.0]]
                  })
              } else {
                // 已读: 细灰环 (tdesktop 已读故事灰环)
                // R33-W3: Circle().fill 标注 @since 26 (compatible 22 真机不渲染) → 等轴 Ellipse 兼容 (fill/stroke since 7, 渲染等价)
                Ellipse()
                  .width(StoriesBar.STORIES_RING)
                  .height(StoriesBar.STORIES_RING)
                  .fill(Color.Transparent)
                  .stroke(ThemeManager.instance.colors.divider)
                  .strokeWidth(1.5)
              }
              // 头像内嵌 (环 62 + 3vp 白间隙 + 头像 56, 规范 5.3 头像 56vp; 首字母兜底由 TGAvatar 内建)
              TGAvatar({
                name: item.name,
                uri: item.avatarUrl,
                seed: item.chatId,
                avatarSize: StoriesBar.STORIES_RING - 6
              })
              // 未读故事数徽标 (tdesktop: 仅 >1 显示数字, 1 个时渐变环本身即指示)
              if (item.unreadCount > 1) {
                Text(String(item.unreadCount))
                  .fontSize(9)
                  .fontColor(Color.White)
                  .backgroundColor('#3E88F7')
                  .borderRadius(8)
                  .padding({ left: 4, right: 4, top: 1, bottom: 1 })
                  .margin({ right: 2, bottom: 2 })
              }
            }
            .width(StoriesBar.STORIES_RING)
            .height(StoriesBar.STORIES_RING)
            Text(item.isSelf ? rs('my_stories', '我的故事') : item.name)
              .fontSize(StoriesBar.STORIES_NAME_FONT)
              .fontColor(ThemeManager.instance.colors.textSecondary)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .width(72)
              .textAlign(TextAlign.Center)
          }
          .width(72)
          .onClick(() => { this.onOpenStories(item); })
          .accessibilityText((item.isSelf ? rs('my_stories', '我的故事') : item.name) + (item.unreadCount > 0 ? ' ' + rs('stories_unread', '有未读故事') : ''))
        }, (item: StoriesRingItem) => String(item.chatId))
      }
      .padding({ left: 12, right: 12 })
    }
    .scrollable(ScrollDirection.Horizontal)
    .scrollBar(BarState.Off)
  }
}

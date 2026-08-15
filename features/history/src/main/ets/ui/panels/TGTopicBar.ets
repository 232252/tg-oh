import { rs } from '@tgoh/core';
/** 话题条目 (对应 HistoryPanel ForumTopicInfo 的渲染字段) */
interface TopicItem {
  topicId: number;
  name: string;
  unreadCount: number;
}

/**
 * 论坛话题切换条 / 收藏夹子区切换条 (tdesktop: isForum 会话 / Saved Messages 子区顶部横排
 * chips, 选中高亮 + 未读数角标)。
 * 从 HistoryPanel 抽出, 纯展示 + 选中回调。
 * props: topics (话题数组; "全部" chip 由组件内处理, activeId===0) /
 *   activeId (当前话题 id) / onSelect(id) (点击 chip 切换话题) /
 *   onLongPress(id) (长按 chip 弹管理菜单 — 24b 收藏夹子区置顶/删除/已读入口, 默认空)
 * 样式与 HistoryPanel 原实现逐像素一致。
 * 注: topics/activeId 为 @Prop 单向同步 — 父级 @State topics/curTopicId 变化 (切会话
 *   重载话题、点 chip 后 setCurrentTopic 通知回流) 时下传刷新; 普通变量仅初始化赋值一次 →
 *   切会话话题条残留旧会话、点 chip 高亮不动 (对齐 TGPinnedBar 同型修复)。
 */
@ComponentV2
export struct TGTopicBar {

  // @Prop 单向同步: 父级 @State topics/curTopicId 变化时下传刷新 (切会话重载/点 chip 回流)
  @Param topics: TopicItem[] = [];
  @Param activeId: number = 0;
  @Param onSelect: (id: number) => void = () => {};
  /** 长按话题 chip 回调 (24b 收藏夹子区管理菜单; 论坛话题未接线默认空) */
  @Param onLongPress: (id: number) => void = () => {};

  build() {
    Scroll() {
      Row({ space: 6 }) {
        // "全部" chip (currentTopicId=0)
        this.topicChip(0, rs('all', '全部'), 0)
        ForEach(this.topics, (t: TopicItem) => {
          this.topicChip(t.topicId, t.name, t.unreadCount)
        }, (t: TopicItem) => String(t.topicId))
      }
      .padding({ left: 10, right: 10 })
      .height('100%')
    }
    .scrollable(ScrollDirection.Horizontal)
    .scrollBar(BarState.Off)
    .width('100%')
    .height(36)
    .backgroundColor($r('app.color.pc_header'))
    .border({ width: { bottom: 1 }, color: $r('app.color.pc_divider') })
    .position({ x: 0, y: 0 })
  }

  /** 话题 chip (选中高亮 + 未读数角标, 点击切换话题) */
  @Builder
  topicChip(topicId: number, name: string, unread: number) {
    Row() {
      Text(name)
        .fontSize(12)
        .fontColor(this.activeId === topicId ? Color.White : $r('app.color.pc_text_secondary'))
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
      if (unread > 0) {
        Text(String(unread))
          .fontSize(10)
          .fontColor(this.activeId === topicId ? $r('app.color.pc_accent') : Color.White)
          .backgroundColor(this.activeId === topicId ? Color.White : $r('app.color.pc_accent'))
          .borderRadius(8)
          .padding({ left: 5, right: 5, top: 1, bottom: 1 })
          .margin({ left: 4 })
      }
    }
    .constraintSize({ maxWidth: 160 })
    .padding({ left: 12, right: 12, top: 5, bottom: 5 })
    .borderRadius(14)
    .backgroundColor(this.activeId === topicId ? $r('app.color.pc_accent') : $r('app.color.pc_bg'))
    .onClick(() => {
      this.onSelect(topicId);
    })
    // 长按 chip → 管理菜单 (24b 收藏夹子区置顶/删除/已读; 长按手势吞掉后续 click, 不误切);
    // Row 无 onLongPress 属性 → LongPressGesture 等效
    .gesture(LongPressGesture().onAction(() => {
      this.onLongPress(topicId);
    }))
    .accessibilityText(name)
  }
}

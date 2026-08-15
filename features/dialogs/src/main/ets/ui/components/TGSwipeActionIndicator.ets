import { ThemeManager } from '@tgoh/uicomponents';
import { SYM_PIN } from '@tgoh/uicomponents';

/**
 * 会话行左右滑动背景指示条 (纯展示, 从 TGDialogRow 拆出)
 * - 右滑指示: 置顶/取消置顶 (SYM_PIN, 彩色底上白色保持对比)
 * - 左滑指示: 已读/标为未读 (✓/●)
 * - 淡入淡出由 swipeOffset 阈值驱动; 动画仅限指示器 (整行 offset 由手势逐帧驱动, 必须跟手)
 */
@ComponentV2
export struct TGSwipeActionIndicator {
  /** 会话置顶态 (决定右滑指示底色: 置顶=警告色/取消置顶=主色) */
  @Param isPinned: boolean = false;
  /** 未读数 (决定左滑指示底色与符号: 未读=已读✓/已读=未读●) */
  @Param unreadCount: number = 0;
  /** 行滑动手势偏移量 (右滑>12 显示置顶指示, 左滑<-12 显示已读指示) */
  @Param swipeOffset: number = 0;

  build() {
    Stack() {
      // 左滑背景指示 (已读/标为未读)
      // R56: 未激活时 (swipeOffset ≥ -12) 不渲染 — 原 opacity=0 仅透明, 元素仍占
      // 无障碍树 (读屏/布局 dump 可见"✓"与行内时间文本重叠, 且透明节点拦截不了点击
      // 但会误导自动化测试); 激活阈值与 opacity 显示条件一致 (swipeOffset < -12)
      if (this.swipeOffset < -12) {
        Row() {
          Text(this.unreadCount > 0 ? '✓' : '●')
            .fontSize(18)
            .fontColor(Color.White)
        }
        .width(64)
        .height(66)
        .justifyContent(FlexAlign.Center)
        .backgroundColor(this.unreadCount > 0 ? ThemeManager.instance.colors.primary : ThemeManager.instance.colors.warning)
        .position({ x: '100%', y: 0 })
        .translate({ x: -64 })
        // 指示器淡入淡出 (动画仅限指示器; 整行 offset 由手势逐帧驱动, 必须跟手)
        .animation({ duration: 120, curve: Curve.EaseOut })
      }
      // 右滑背景指示 (置顶/取消置顶) — 同上: 未激活不渲染, 防无障碍树噪音
      if (this.swipeOffset > 12) {
        Row() {
          SymbolGlyph(SYM_PIN)
            .fontSize(18)
            .fontColor([Color.White])
        }
        .width(64)
        .height(66)
        .justifyContent(FlexAlign.Center)
        .backgroundColor(this.isPinned ? ThemeManager.instance.colors.warning : ThemeManager.instance.colors.primary)
        .position({ x: 0, y: 0 })
        .animation({ duration: 120, curve: Curve.EaseOut })
      }
    }
    .width('100%')
    .height(66)
  }
}

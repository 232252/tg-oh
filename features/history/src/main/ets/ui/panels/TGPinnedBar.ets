import { SYM_PIN } from '@tgoh/uicomponents';
import { rs } from '@tgoh/core';

/** 置顶消息条目 (预览文本 + 消息 id, 对应 HistoryPanel PinnedItem) */
interface PinnedItemData {
  msgId: number;
  text: string;
}

/**
 * 置顶消息横幅 (tdesktop: 顶栏下方 📌 + 多条时 ‹ › 切换 + 计数 x/N + 点击跳转 + ✕, 30 高)。
 * 从 HistoryPanel 抽出, 纯展示 + 4 个回调。
 * props: items (置顶消息数组) / index (当前置顶序号) /
 *   onPrev()/onNext() (多条切换) / onJump(msgId) (点击跳转) / onClose() (✕ 关闭)。
 * 样式与 HistoryPanel 原实现逐像素一致。
 */
@ComponentV2
export struct TGPinnedBar {

  // @Prop 单向同步: 父级 @State pinnedItems/pinnedIdx 变化 (切换/重载置顶) 时下传刷新;
  // 普通变量仅初始化赋值一次 → 点 ‹/› 后 index 不更新, 条上永远显示第 1 条
  @Param items: PinnedItemData[] = [];
  @Param index: number = 0;
  @Param onPrev: () => void = () => {};
  @Param onNext: () => void = () => {};
  @Param onJump: (msgId: number) => void = () => {};
  @Param onClose: () => void = () => {};

  /** 越界防御: index 越界回退 0 (父级 items/index 同步赋值, 组件复用仍需自守) */
  private safeIndex(): number {
    if (this.index >= 0 && this.index < this.items.length) return this.index;
    return 0;
  }

  build() {
    Row() {
      SymbolGlyph(SYM_PIN).fontSize(13).width(24).fontColor([$r('app.color.pc_text_secondary')])
      // 多条置顶: 左切换 (超过1条时显示)
      if (this.items.length > 1) {
        Text('‹')
          .fontSize(16)
          .fontColor($r('app.color.pc_text_hint'))
          .width(20)
          .textAlign(TextAlign.Center)
          .onClick(() => {
            this.onPrev();
          })
          .accessibilityText(rs('pinned_prev', '上一条'))
      }
      // PC_11-3: 显示被钉消息摘要 (父级 loadPinned 已拼好 text); props 无摘要(空文本/无条目)时回退「置顶消息」
      Text(this.items.length > 0 && this.items[this.safeIndex()].text.length > 0 ? this.items[this.safeIndex()].text : rs('pinned_message', '置顶消息'))
        .fontSize(12)
        .fontColor($r('app.color.pc_text_secondary'))
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .layoutWeight(1)
        .onClick(() => {
          if (this.items.length > 0 && this.items[this.safeIndex()].msgId > 0) {
            this.onJump(this.items[this.safeIndex()].msgId);
          }
        })
      // 计数指示器 (如 2/5; 与正文同用 safeIndex, 防 index 越界时计数与正文错位)
      if (this.items.length > 1) {
        Text((this.safeIndex() + 1) + '/' + this.items.length)
          .fontSize(11)
          .fontColor($r('app.color.pc_text_hint'))
          .margin({ left: 4, right: 4 })
        Text('›')
          .fontSize(16)
          .fontColor($r('app.color.pc_text_hint'))
          .width(20)
          .textAlign(TextAlign.Center)
          .onClick(() => {
            this.onNext();
          })
          .accessibilityText(rs('pinned_next', '下一条'))
      }
      Text('✕')
        .fontSize(13)
        .fontColor($r('app.color.pc_text_hint'))
        .width(24)
        .textAlign(TextAlign.Center)
        .onClick(() => { this.onClose(); })
        .accessibilityText(rs('close', '关闭'))
    }
    .width('100%')
    .height(30)
    .padding({ left: 14, right: 8 })
    .backgroundColor($r('app.color.pc_header'))
    .border({ width: { bottom: 1 }, color: $r('app.color.pc_divider') })
    .position({ x: 0, y: 0 })
  }
}

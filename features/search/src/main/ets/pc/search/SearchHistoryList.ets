import { rs } from '@tgoh/core';
import { SYM_CLOCK, SYM_TRASH } from '@tgoh/uicomponents';

/**
 * 最近搜索历史浮层 (tdesktop 历史下拉)
 * 纯展示: 点击/删除/清空经回调上抛, 由 SearchOverlay 操作 AppConfig 持久化
 */
@ComponentV2
export struct SearchHistoryList {
  @Param history: string[] = [];
  /** 窗口可用高度 (vp), 限制列表高度防止矮窗口/分屏下底部出屏 */
  @Param winHeight: number = 720;
  @Param onPick: (q: string) => void = () => {};
  @Param onRemove: (q: string) => void = () => {};
  @Param onClear: () => void = () => {};

  /** 单条历史长按/右键菜单 (PC_35): 删除该条 (✕ 按钮与清空入口保留) */
  @Builder
  historyMenu(h: string) {
    Menu() {
      MenuItem({ content: rs('delete', '删除'), startIcon: SYM_TRASH })
        .onClick(() => { this.onRemove(h); })
    }
  }

  build() {
    Column() {
      Row() {
        Text(rs('recent_searches', '最近搜索'))
          .fontSize(12)
          .fontColor($r('app.color.pc_text_hint'))
          .layoutWeight(1)
        Text(rs('clear', '清空'))
          .fontSize(12)
          .fontColor($r('app.color.pc_accent'))
          .onClick(() => { this.onClear(); })
      }
      .width('100%')
      .padding({ left: 14, right: 14, top: 10, bottom: 4 })

      List() {
        ForEach(this.history, (h: string) => {
          ListItem() {
            Row() {
              SymbolGlyph(SYM_CLOCK).fontSize(14)
              Text(h)
                .fontSize(14)
                .fontColor($r('app.color.pc_text'))
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .layoutWeight(1)
                .margin({ left: 10 })
              Text('✕')
                .fontSize(13)
                .fontColor($r('app.color.pc_text_hint'))
                .width(28)
                .textAlign(TextAlign.Center)
                // TapGesture 消费点击不冒泡到行 onClick (原: 点 ✕ 删除后立即触发该条搜索)
                .gesture(TapGesture().onAction(() => { this.onRemove(h); }))
                .accessibilityText(rs('close', '关闭'))
            }
            .width('100%')
            .height(42)
            .padding({ left: 14, right: 10 })
            .onClick(() => { this.onPick(h); })
            // PC_35: 长按/右键弹删除菜单 (双 ResponseType 可共存于同一组件)
            .bindContextMenu(this.historyMenu(h), ResponseType.RightClick)
            .bindContextMenu(this.historyMenu(h), ResponseType.LongPress)
          }
        }, (h: string) => h)
      }
      .width('100%')
      .height(Math.min(this.history.length > 5 ? 240 : this.history.length * 42 + 8, this.winHeight - 70))
      .scrollBar(BarState.Off)
    }
    .width('100%')
  }
}

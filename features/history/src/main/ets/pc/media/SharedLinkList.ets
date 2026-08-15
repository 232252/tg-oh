import { TGMessage, rs } from '@tgoh/core';
import { formatClock } from '@tgoh/utils';
import { SYM_DOC_TEXT, SYM_LINK } from '@tgoh/uicomponents';
import { SharedMediaDataSource } from '@tgoh/core';

/**
 * 共享媒体 - 链接列表 (从 SharedMediaPanel.ets 拆出, 单一职责)
 * - LazyForEach 虚拟化单列列表 (行: 链接图标 + 文本摘要 + 时间)
 * - 整行点击打开链接; 右键/长按弹链接菜单 (打开/复制)
 */
@ComponentV2
export struct SharedLinkList {

  @Param ds: SharedMediaDataSource = new SharedMediaDataSource();
  /** 打开链接 (父组件: 提取首 http(s):// startAbility viewData) */
  @Param onOpen: (m: TGMessage) => void = () => {};
  /** 复制链接 (父组件: 写系统剪贴板 + toast) */
  @Param onCopy: (m: TGMessage) => void = () => {};
  /** 滚动到底加载下一页 */
  @Param onLoadMore: () => void = () => {};

  /** 链接项右键菜单 (打开/复制) */
  @Builder
  linkMenu(m: TGMessage) {
    Menu() {
      MenuItem({ content: rs('shared_open_link', '打开链接'), startIcon: SYM_LINK })
        .onClick(() => { this.onOpen(m); })
      MenuItem({ content: rs('copy_link', '复制链接'), startIcon: SYM_DOC_TEXT })
        .onClick(() => { this.onCopy(m); })
    }
  }

  build() {
    // 链接列表 (LazyForEach 虚拟化)
    List() {
      LazyForEach(this.ds, (m: TGMessage) => {
        ListItem() {
          Row() {
            SymbolGlyph(SYM_LINK)
              .fontSize(14)
              .width(32)
              .fontColor([$r('app.color.pc_text_secondary')])
            Column() {
              Text(m.text.length > 50 ? m.text.substring(0, 50) + '…' : m.text)
                .fontSize(13)
                .fontColor($r('app.color.pc_accent'))
                .maxLines(2)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
              Text(formatClock(m.date))
                .fontSize(11)
                .fontColor($r('app.color.pc_text_hint'))
                .margin({ top: 2 })
            }
            .layoutWeight(1)
            .alignItems(HorizontalAlign.Start)
            .margin({ left: 6 })
          }
          .width('100%')
          .height(56)
          .padding({ left: 12, right: 12 })
          .onClick(() => {
            this.onOpen(m);
          })
          // 触屏长按/桌面右键弹链接菜单: 链式双绑 (R6-09: 位或恒等 LongPress 不可用, 须分两次单值绑定 — 先例 SharedMediaGrid)
          .bindContextMenu(this.linkMenu(m), ResponseType.RightClick)
          .bindContextMenu(this.linkMenu(m), ResponseType.LongPress)
        }
      }, (m: TGMessage) => String(m.id))
    }
    .layoutWeight(1)
    .scrollBar(BarState.Off)
    .cachedCount(8)
    .onReachEnd(() => { this.onLoadMore(); })
  }
}

import { TGMessage, formatFileSize, rs } from '@tgoh/core';
import { SYM_DOC, SYM_DOC_TEXT, SYM_DOWNLOAD2, SYM_FORWARD } from '@tgoh/uicomponents';
import { SharedMediaDataSource } from '@tgoh/core';

/**
 * 共享媒体 - 文件列表 (从 SharedMediaPanel.ets 拆出, 单一职责)
 * - LazyForEach 虚拟化单列列表 (行: 文档图标 + 文件名 + 大小 + 行尾下载按钮)
 * - 右键/长按弹文件菜单 (下载/分享/复制链接)
 */
@ComponentV2
export struct SharedDocList {

  @Param ds: SharedMediaDataSource = new SharedMediaDataSource();
  /** 下载到本地缓存 (行尾按钮与菜单共用) */
  @Param onDownload: (m: TGMessage) => void = () => {};
  /** 分享文件 (父组件: 未下载先下载, 再拉起系统分享面板) */
  @Param onShare: (m: TGMessage) => void = () => {};
  /** 复制文本 (菜单条件项: 仅 m.text 非空时显示) */
  @Param onCopyLink: (m: TGMessage) => void = () => {};
  /** 滚动到底加载下一页 */
  @Param onLoadMore: () => void = () => {};

  /** 文件大小文案 (B/KB/MB/GB; 无大小 (<=0) 返回空串; R40 FIX-07: 原内联分档已删,
   *  改调公共 formatFileSize, 0 边界在调用侧守卫与旧语义一致) */
  private fileMeta(m: TGMessage): string {
    return m.mediaSize > 0 ? formatFileSize(m.mediaSize) : '';
  }

  /** 文件行右键菜单: 下载 / 复制文本 / 分享 */
  @Builder
  FileMenu(m: TGMessage) {
    Menu() {
      // ⬇ 未列入映射表, 按文件内下载语义 (行内按钮 SYM_DOWNLOAD2) 选用
      MenuItem({ content: rs('download', '下载'), startIcon: SYM_DOWNLOAD2 })
        .onClick(() => { this.onDownload(m); })
      MenuItem({ content: rs('share', '分享'), startIcon: SYM_FORWARD })
        .onClick(() => { this.onShare(m); })
      if (m.text.length > 0) {
        MenuItem({ content: rs('copy_link', '复制链接'), startIcon: SYM_DOC_TEXT })
          .onClick(() => { this.onCopyLink(m); })
      }
    }
  }

  build() {
    // 文件列表 (LazyForEach 虚拟化)
    List() {
      LazyForEach(this.ds, (m: TGMessage) => {
        ListItem() {
          Row() {
            SymbolGlyph(SYM_DOC)
              .fontSize(16)
              .width(32)
              .fontColor([$r('app.color.pc_text_secondary')])
            Column() {
              Text(m.mediaFileName.length > 0 ? m.mediaFileName : rs('file', '文件'))
                .fontSize(13)
                .fontColor($r('app.color.pc_text'))
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
              Text(this.fileMeta(m))
                .fontSize(11)
                .fontColor($r('app.color.pc_text_hint'))
                .margin({ top: 2 })
            }
            .layoutWeight(1)
            .alignItems(HorizontalAlign.Start)
            .margin({ left: 6 })

            // 行尾下载按钮: 32×32 框内居中 (SymbolGlyph 无 textAlign, 直接定宽时图标贴左缘;
            // 对齐 SharedVoiceList 行尾按钮的 Row 包裹 + Center 惯例)
            Row() {
              SymbolGlyph(SYM_DOWNLOAD2)
                .fontSize(14)
                .fontColor([$r('app.color.pc_accent')])
            }
            .width(32)
            .height(32)
            .justifyContent(FlexAlign.Center)
            .onClick(() => {
              this.onDownload(m);
            })
            .accessibilityText(rs('download', '下载'))
          }
          .width('100%')
          .height(52)
          .padding({ left: 12, right: 12 })
          // 触屏长按/桌面右键弹文件菜单: 链式双绑 (R6-09: RightClick|LongPress 位或恒等 LongPress 不可用,
          // 须分两次单值绑定 — 先例 SharedMediaGrid:146-149; 原仅 RightClick, 触屏长按无菜单)
          .bindContextMenu(this.FileMenu(m), ResponseType.RightClick)
          .bindContextMenu(this.FileMenu(m), ResponseType.LongPress)
        }
      }, (m: TGMessage) => String(m.id))
    }
    .layoutWeight(1)
    .scrollBar(BarState.Off)
    .cachedCount(8)
    .onReachEnd(() => { this.onLoadMore(); })
  }
}

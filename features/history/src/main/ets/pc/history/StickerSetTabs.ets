/**
 * StickerPanel 已安装贴纸集图标条 (从 StickerPanel.ets 抽出)
 *
 * 职责: 固定 tab (收藏/最近/归档) + 已安装集横滚图标条 (集缩略图) + 集菜单
 * (归档/上移/下移/移除)。纯 props 收数据, 动作经回调上抛。
 */
import { toFileUri } from '@tgoh/utils';
import { STICKER_TAB_RECENT, STICKER_TAB_FAVORITE, STICKER_TAB_ARCHIVED } from './StickerPanelUtil';
import { StickerSetInfo, rs } from '@tgoh/core';
import { SYM_STORAGE } from '@tgoh/uicomponents';

/** 已安装贴纸集图标条 tab 栏 (PC StickersListFooter 横滚图标条; 点击切集, 当前集高亮描边) */
@ComponentV2
export struct StickerSetTabs {
  /** 已安装贴纸集 */
  @Param sets: StickerSetInfo[] = [];
  /** 当前集 id (tab 高亮; @Watch 变化时集 tab 横滚跟随选中集) */
  @Param currentSet: string = '';
  /** 集图标路径查询 (setThumbPaths id→path; 空串 → 占位图标) */
  @Param thumbOf: (id: string) => string = (id: string): string => '';
  /** 点击 tab 切集 (含固定 tab 最近/收藏/归档) */
  @Param onSwitchSet: (id: string) => void = (id: string): void => {};
  /** 添加贴纸包入口 (+ 按钮 → 进入搜索模式) */
  @Param onAddSet: () => void = (): void => {};
  /** 集菜单: 归档 */
  @Param onArchive: (item: StickerSetInfo) => void = (item: StickerSetInfo): void => {};
  /** 集菜单: 上移/下移 (delta = -1/1) */
  @Param onMove: (item: StickerSetInfo, delta: number) => void = (item: StickerSetInfo, delta: number): void => {};
  /** 集菜单: 移除 */
  @Param onUninstall: (item: StickerSetInfo) => void = (item: StickerSetInfo): void => {};

  /** 集图标条横滚滚动器 (当前集 tab 自动滚动到可见) */
  private scroller: Scroller = new Scroller();

  /** 当前集变化 → 集 tab 横滚跟随选中集 (PC_27; @Watch 不触发于初始化, 初始恒为可见的固定 tab) */
  onCurrentSetChange(): void {
    this.scrollCurrentSetIntoView();
  }

  /**
   * 当前集 tab 滚动到可见 (固定 tab 在 Scroll 外恒可见; 仅需处理集 tab)。
   * R7-09: Scroller.scrollToIndex 仅支持 List/Grid (Scroll 上静默 no-op) →
   * 改用像素 scrollTo: 集 tab 项宽 34 + Row space 6 + 左 padding 6, 第 i 项左缘 x = 6 + i*40
   */
  private scrollCurrentSetIntoView(): void {
    const i: number = this.sets.findIndex((s: StickerSetInfo): boolean => s.id === this.currentSet);
    if (i < 0) return;
    const targetX: number = 6 + i * 40;
    const opt: ScrollOptions = { xOffset: Math.max(0, targetX), yOffset: 0 };
    this.scroller.scrollTo(opt);
  }

  /** 固定 tab (最近/收藏/归档), 样式与集 tab 一致 */
  @Builder
  fixedTab(label: string, tabId: string) {
    Text(label)
      .fontSize(12)
      .fontColor(this.currentSet === tabId ? $r('app.color.pc_selected_text') : $r('app.color.pc_text_secondary'))
      .fontWeight(this.currentSet === tabId ? FontWeight.Medium : FontWeight.Normal)
      .padding({ left: 10, right: 10, top: 6, bottom: 6 })
      .backgroundColor(this.currentSet === tabId ? $r('app.color.pc_selected_bg') : Color.Transparent)
      .borderRadius(12)
      .onClick(() => {
        this.onSwitchSet(tabId);
      })
  }

  /** 已安装集右键菜单 (归档/上移/下移/移除) */
  @Builder
  setMenu(item: StickerSetInfo) {
    Menu() {
      MenuItem({ content: rs('archive', '归档') })
        .onClick(() => { this.onArchive(item); })
      MenuItem({ content: rs('stickertabs_move_up', '上移') })
        .onClick(() => { this.onMove(item, -1); })
      MenuItem({ content: rs('stickertabs_move_down', '下移') })
        .onClick(() => { this.onMove(item, 1); })
      MenuItem({ content: rs('remove', '移除') })
        .onClick(() => { this.onUninstall(item); })
    }
  }

  /** 已安装集图标 tab (集缩略图; 点击切集, 当前集高亮描边; PC StickersListFooter 横滚图标条) */
  @Builder
  setIconTab(item: StickerSetInfo) {
    Stack() {
      if (this.thumbOf(item.id).length > 0) {
        Image(toFileUri(this.thumbOf(item.id)))
          .width(30)
          .height(30)
          // sourceSize: 官方语义 — 解码分辨率上限, 内存按解码尺寸计; 贴纸集缩略图按显示 2x 解码
          .sourceSize({ width: 60, height: 60 })
          .borderRadius(8)
          .objectFit(ImageFit.Contain)
      } else {
        // 集缩略图未就绪/无图标 → SYM_STORAGE 占位 (📦 已替换)
        Row() {
          SymbolGlyph(SYM_STORAGE)
            .fontSize(13)
            .fontColor([$r('app.color.pc_text_secondary')])
        }
        .width(30)
        .height(30)
        .justifyContent(FlexAlign.Center)
      }
    }
    .width(34)
    .height(34)
    .borderRadius(9)
    .backgroundColor(this.currentSet === item.id ? $r('app.color.pc_selected_bg') : Color.Transparent)
    .border({ width: 1, color: this.currentSet === item.id ? $r('app.color.pc_accent') : Color.Transparent })
    .onClick(() => {
      this.onSwitchSet(item.id);
    })
    .accessibilityText(item.title)
    // 右键集图标 → 归档/上移/下移/移除 (原文本 tab 同款菜单); 链式双绑 — 触屏长按与桌面右键
    // 均出菜单 (R6-09 位或不可用, 先例 SharedMediaGrid:146-149)
    .bindContextMenu(this.setMenu(item), ResponseType.RightClick)
    .bindContextMenu(this.setMenu(item), ResponseType.LongPress)
  }

  build() {
    // 集合 tab
    Row() {
      // 固定 tab 置首 (收藏/最近/归档; PC StickersListFooter 同序 — FavedSetId 首位, stickers_list_widget.cpp:3490-3498 fillIcons)
      this.fixedTab(rs('stickertabs_fav', '收藏'), STICKER_TAB_FAVORITE)
      this.fixedTab(rs('tab_recent', '最近'), STICKER_TAB_RECENT)
      // 归档 tab: 常量空串时隐藏 (防未接入数据时展示空功能); 当前恒非空 → 始终显示, 空态由主网格兜底
      if (STICKER_TAB_ARCHIVED.length > 0) {
        this.fixedTab(rs('archive', '归档'), STICKER_TAB_ARCHIVED)
      }
      // 已安装集横滚图标条 (PC StickersListFooter; 点击切集, 当前集高亮; scroller 供选中集跟随滚动)
      Scroll(this.scroller) {
        Row({ space: 6 }) {
          ForEach(this.sets, (item: StickerSetInfo) => {
            this.setIconTab(item)
          }, (item: StickerSetInfo) => item.id)
        }
        .padding({ left: 6, right: 6 })
        .alignItems(VerticalAlign.Center)
      }
      .scrollable(ScrollDirection.Horizontal)
      .scrollBar(BarState.Off)
      .layoutWeight(1)
      .height(38)
      // 添加贴纸包入口 (进入搜索模式 → 热门贴纸市场)
      Text('+')
        .fontSize(16)
        .fontColor($r('app.color.pc_text_secondary'))
        .width(26)
        .height(26)
        .textAlign(TextAlign.Center)
        .borderRadius(13)
        .backgroundColor($r('app.color.pc_hover'))
        .margin({ left: 6 })
        .onClick(() => {
          this.onAddSet();
        })
        .accessibilityText(rs('add', '添加'))
    }
    .width('100%')
    .padding({ left: 8, right: 8, top: 6 })
    .alignItems(VerticalAlign.Center)
  }
}

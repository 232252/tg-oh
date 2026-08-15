import { ThemeManager, ThemeMetrics } from '@tgoh/uicomponents';
import { SYM_GEAR, SYM_PLUS } from '@tgoh/uicomponents';
import { rs, FileDropHelper, TGFolderTab } from '@tgoh/core';

/**
 * 文件夹横条 (从 DialogsScreen 拆出)
 * 纯展示组件: 选中态/未读角标由父级传入, 切换/管理回调上抛, 不读写全局单例。
 * R54 F12: 每个 chip 同时是「会话行拖拽」落点 — 拖入会话行 → onChatDropped(chatId, folderId)
 * (folderId=0 即「全部」chip = 移回主列表); 文件/文本拖入不高亮不消费 (载荷前缀判定)。
 */
@ComponentV2
export struct TGFolderChipsBar {
  /** 当前选中文件夹 id (0=全部会话) */
  @Param folderId: number = 0;
  @Param folderTabs: TGFolderTab[] = [];
  @Param folderUnreads: Map<number, number> = new Map<number, number>();
  @Event onSwitch: (id: number) => void = (id: number) => {};
  @Event onManage: () => void = () => {};
  /** R63-B4: 发布故事 (原故事条 72vp 大按钮缩小移此, 齿轮旁; StoryPostPanel 常驻入口) */
  @Event onPublish: () => void = () => {};
  /** R54 F12: 会话行拖入 chip → 移入文件夹 (id=0 → 移回主列表); TDLib 调用与 toast 在父级 */
  @Event onChatDropped: (chatId: number, folderId: number) => void = () => {};

  /** R54 F12: 当前被会话行拖拽悬停高亮的 chip id (-1=无; 文件拖拽不置位, 见 chip 的 onDragEnter) */
  @Local dropFolderId: number = -1;

  /** 未读角标值缓存 (@Local): 父级每次数据通知都新建 Map, 引用变而值未变时跳过更新,
   *  引用短路 (值比较) 防整树重建 */
  @Local unreadCache: Map<number, number> = new Map<number, number>();
  /** 上次已生效的未读值 (非响应式, 仅供逐 key 值比较) */
  private lastUnreads: Map<number, number> = new Map<number, number>();

  aboutToAppear(): void {
    // 初始值同步 (@Monitor 不触发于初始化)
    this.unreadCache = new Map(this.folderUnreads);
    this.lastUnreads = new Map(this.folderUnreads);
  }

  /** folderUnreads 引用更新 → 值比较: 任一 key 未读数变化才刷新缓存, 值未变则短路不重建 */
  @Monitor('folderUnreads')
  onFolderUnreadsChange(): void {
    let changed: boolean = this.folderUnreads.size !== this.lastUnreads.size;
    if (!changed) {
      this.folderUnreads.forEach((v: number, k: number) => {
        if (this.lastUnreads.get(k) !== v) changed = true;
      });
    }
    if (changed) {
      this.unreadCache = new Map(this.folderUnreads);
      this.lastUnreads = new Map(this.folderUnreads);
    }
  }

  /** 文件夹显示名 (类型模型已解析, 契约 §4.3; 空名兜底默认) */
  private folderTitle(f: TGFolderTab): string {
    return f.name.length > 0 ? f.name : rs('settings_folders', '文件夹');
  }

  @Builder
  folderChip(label: string, id: number) {
    Stack({ alignContent: Alignment.TopEnd }) {
      Text(label)
        .fontSize(ThemeMetrics.FONT_13)
        // R54 F12: 会话行拖拽悬停高亮 (与选中同视觉族 primary, 见 chip 的 onDragEnter)
        .fontColor(this.folderId === id || this.dropFolderId === id ? ThemeManager.instance.colors.onPrimary : ThemeManager.instance.colors.textSecondary)
        .backgroundColor(this.folderId === id || this.dropFolderId === id ? ThemeManager.instance.colors.primary : ThemeManager.instance.colors.surfaceHover)
        .padding({ left: 12, right: 12, top: 5, bottom: 5 })
        .borderRadius(12)
        .margin({ right: 6 })
        .onClick(() => {
          this.onSwitch(id);
        })
        .accessibilityText(label + (this.dropFolderId === id ? rs('drop_chat_to_folder', '拖放会话到此移入文件夹') : ''))
      if (id > 0) {
        if (this.unreadCache.get(id) !== undefined && (this.unreadCache.get(id) as number) > 0) {
          Text((this.unreadCache.get(id) as number) > 99 ? '99+' : String(this.unreadCache.get(id)))
            .fontSize(9)
            .fontColor(Color.White)
            .backgroundColor(ThemeManager.instance.colors.danger)
            .borderRadius(8)
            .padding({ left: 4, right: 4, top: 1, bottom: 1 })
            .margin({ right: 6 })
            .translate({ x: 8, y: -4 })
        }
      }
    }
    // R54 F12: chip 作为会话行拖拽落点 (onDrop 挂载后 onDragEnter/Leave 才有效, 官方语义);
    // 仅会话行拖拽 (CHAT_DRAG_TAG 载荷) 高亮/消费 — 文件/文本拖入不高亮、落放静默忽略
    // (行拖放目标是会话行/消息区, 不是文件夹 chip)
    .onDragEnter((event: DragEvent) => {
      if (FileDropHelper.chatIdFromDrag(event) !== 0) {
        this.dropFolderId = id;
      }
    })
    .onDragLeave(() => {
      if (this.dropFolderId === id) {
        this.dropFolderId = -1;
      }
    })
    .onDrop((event: DragEvent) => {
      if (this.dropFolderId === id) {
        this.dropFolderId = -1;
      }
      const cid = FileDropHelper.chatIdFromDrag(event);
      if (cid !== 0) {
        this.onChatDropped(cid, id);
      }
    })
  }

  build() {
    Row() {
      Scroll() {
        Row() {
          this.folderChip(rs('all', '全部'), 0)
          // ForEach (官方语义): 全量非懒渲染, 仅适用小数据量 — 文件夹 ≤6 项无虞;
          // 长列表必须 LazyForEach (会话主体即 LazyForEach, 见 DialogsScreen)
          ForEach(this.folderTabs, (f: TGFolderTab) => {
            this.folderChip(this.folderTitle(f), f.id)
          }, (f: TGFolderTab) => String(f.id))
        }
        // V4 坑 #31: 内容 Row 禁止 width('100%') — 100% = 永不溢出 = 横向 Scroll 失效
        // (「全部」在搜索和发布中间划不动)。内容宽 = chips 累加宽; 垂直居中用
        // constraintSize minHeight 42 + alignItems, 不靠子 Row 拉满宽高
        .constraintSize({ minHeight: 42 })
        .alignItems(VerticalAlign.Center)
        .padding({ left: 8, right: 4 })
      }
      .layoutWeight(1)
      .height(42)
      .scrollable(ScrollDirection.Horizontal)
      .scrollBar(BarState.Off)
      // V4 坑 #32: 横条嵌会话 List 的 ListItem, 父 List 默认吃竖滑 — nestedScroll
      // SELF_FIRST 让水平方向先归本 Scroll; 空 PanGesture 认领水平起势 (比父 List
      // 竖滑阈值更早判定方向, 防左右滑被父 List 当竖滑消耗掉)
      .nestedScroll({
        scrollForward: NestedScrollMode.SELF_FIRST,
        scrollBackward: NestedScrollMode.SELF_FIRST
      })
      .gesture(
        PanGesture({ direction: PanDirection.Horizontal, distance: 8 })
        // 空 onActionUpdate 即可: 目的是比父 List 的竖滑更早认领水平方向
      )
      // 发布故事 (R63-B4: 原故事条大按钮 72vp 过大不协调 → 26vp 圆钮移至齿轮旁;
      // 故事条无数据时不再占位, 本钮为 StoryPostPanel 唯一常驻入口)
      Stack() {
        SymbolGlyph(SYM_PLUS)
          .fontSize(13)
          .fontColor([ThemeManager.instance.colors.primary])
      }
      .width(26)
      .height(26)
      .borderRadius(13)
      .backgroundColor(ThemeManager.instance.colors.surfaceHover)
      .margin({ left: 2 })
      .onClick(() => {
        this.onPublish();
      })
      .accessibilityText(rs('story_post_desc', '发布故事'))
      // ⚙ emoji → SYM_GEAR 矢量符号 (取色对齐原 textSecondary)
      SymbolGlyph(SYM_GEAR)
        .fontSize(14)
        .fontColor([$r('app.color.pc_text_secondary')])
        .width(30)
        .height(30)
        .borderRadius(15)
        .margin({ left: 2, right: 8 })
        .onClick(() => {
          this.onManage();
        })
        .accessibilityText(rs('manage_folders', '管理文件夹'))
    }
    .width('100%')
    .height(42)
    .alignItems(VerticalAlign.Center)
  }
}

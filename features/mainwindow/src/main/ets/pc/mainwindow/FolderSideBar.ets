import { Dialogs, rs, TGDialog, TGFolderTab } from '@tgoh/core';
import { NotificationCenter, TGEvent } from '@tgoh/core';
import { ThemeManager, ThemeMetrics } from '@tgoh/uicomponents';
import { SYM_GEAR, SYM_PLUS, FOLDER_ICON_PRESETS } from '@tgoh/uicomponents';

/**
 * 文件夹侧边栏 (pc-gap T2-4; spec §8「侧边栏 — 文件夹导航」, xl 断点 ≥1280vp 显示, 显隐由集成轮控制)
 * 竖向文件夹列表: 「全部」+ 个人文件夹 + 未读角标 + 底部管理按钮。
 * 纯展示组件 (同 TGFolderChipsBar 定位): 选中态由父级 @Param 下发, 点击/管理回调上抛;
 * 数据不经父级 — 自订阅 Dialogs 单例 onChanged + SwitchAccount 重注册, 列表/未读随推送刷新。
 * 条目样式对齐 TGFolderChipsBar (选中 primary 整底 / 未读 danger 角标 / ⚙ 管理入口),
 * 布局按 spec §8.2: 72vp 固定宽 + 48×48 条目 + 图标上文字下。
 * 与 spec §8.2 的有意偏差: 未读角标沿用 chips 栏 danger 而非 spec 蓝色; 选中态沿用 chips 栏
 * primary 整底而非 spec「左 3vp 竖条+浅底」— 与既有文件夹 UI 保持一致视觉族 (见报告 fix-16 问题节)。
 * 注: tdesktop 侧边栏另有「未读」特殊 tab, 当前数据层 chatFolders 仅含用户自定义文件夹,
 * 无 chatListFilterUnread 数据通路, 本期不做 (见报告扩展点)。
 */
@ComponentV2
export struct FolderSideBar {
  /** 当前选中文件夹 id (0=全部会话; 集成轮由 MainWindowColumns 下发) */
  @Param selectedFolderId: number = 0;
  /** 选中回调 (folderId: 0=全部, >0=个人文件夹) */
  @Event onSelect: (folderId: number) => void = (folderId: number) => {};
  /** 管理按钮回调 (底部 ⚙; 集成轮接 FolderManagerPanel)。
   *  任务契约 (selectedFolderId/onSelect) 之外补充, @Event 带默认值, 不破坏契约调用方 */
  @Event onManage: () => void = () => {};
  /** R63-B4: 发布故事回调 (底部 ⚙ 上方 + 钮; 经 MainWindowColumns 发 StoryPostRequested,
   *  DialogsScreen 订阅打开 StoryPostPanel — xl 宽屏 chips 栏隐藏后的发布入口) */
  @Event onPublish: () => void = () => {};

  /** 个人文件夹缓存 (Dialogs 单例自取, 类型模型 getFolderTabs; updateChatFolders 推送时整体替换引用) */
  @Local folderTabs: TGFolderTab[] = [];
  /** 各文件夹未读数 (refreshUnreads 每次 notify 重算; 值比较短路见 unreadCache) */
  @Local folderUnreads: Map<number, number> = new Map<number, number>();

  /** 未读角标值缓存 (@Local): 每次数据通知都新建 Map, 引用变而值未变时跳过更新,
   *  引用短路 (值比较) 防整树重建 (同 TGFolderChipsBar) */
  @Local unreadCache: Map<number, number> = new Map<number, number>();
  /** 上次已生效的未读值 (非响应式, 仅供逐 key 值比较) */
  private lastUnreads: Map<number, number> = new Map<number, number>();
  /** 组件存活守卫 (异步回调/推送写 @Local 前检查, 防写已卸载组件状态; 同 DialogsScreen G04) */
  private disposed: boolean = false;

  /** Dialogs 数据通知回调 (新消息/未读/文件夹推送等): 刷新文件夹与未读角标 */
  private onChangeCb: (dialogs: TGDialog[]) => void = (dialogs: TGDialog[]) => {
    if (this.disposed) return;
    this.refreshFolders();
  };

  /** 切号重注册回调: Dialogs.dispose() 已清空全部 UI 监听器 (含本组件 onChangeCb),
   *  MainWindow Ready→Ready 切号不重建本组件 → 重注册 + 清旧账号文件夹 + 重读 (对齐 DialogsScreen.switchAccountCb) */
  private switchAccountCb: (index: Object) => void = (index: Object) => {
    this.folderTabs = [];
    Dialogs.getInstance().onChanged(this.onChangeCb);
    this.refreshFolders();
  };

  aboutToAppear(): void {
    this.disposed = false;
    // 初始值同步 (@Monitor 不触发于初始化)
    this.unreadCache = new Map(this.folderUnreads);
    this.lastUnreads = new Map(this.folderUnreads);
    Dialogs.getInstance().onChanged(this.onChangeCb);
    NotificationCenter.getInstance().observe(TGEvent.SwitchAccount, this.switchAccountCb);
    this.refreshFolders();
  }

  aboutToDisappear(): void {
    this.disposed = true;
    Dialogs.getInstance().removeListener(this.onChangeCb);
    NotificationCenter.getInstance().remove(TGEvent.SwitchAccount, this.switchAccountCb);
  }

  /** 文件夹数据刷新: 同步读缓存, 空时补 loadFolders (冷启动竞态/失败冷却由 core 内部兜底);
   *  类型模型 getFolderTabs 按 raw 引用缓存 — 引用不变 (loadFolders 缓存命中) 时跳过 @Local 赋值,
   *  防整树重估 (同 DialogsScreen.onChangeCb) */
  private refreshFolders(): void {
    const d = Dialogs.getInstance();
    const folders = d.getFolders();
    if (folders.length === 0) {
      d.loadFolders().then(() => {
        // 存活守卫: 等待期间组件已卸载则丢弃结果
        if (this.disposed) return;
        const tabs = d.getFolderTabs();
        if (tabs !== this.folderTabs) {
          this.folderTabs = tabs;
          this.refreshUnreads();
        }
      });
    } else {
      const tabs = d.getFolderTabs();
      if (tabs !== this.folderTabs) {
        this.folderTabs = tabs;
        this.refreshUnreads();
      }
    }
    // 未读角标每次通知重算 (folderTabs 引用未变时也随消息事件刷新)
    this.refreshUnreads();
  }

  /** 各文件夹未读聚合 (Dialogs.getFolderUnread: 优先 folderChats 缓存, 未加载时聚合主列表同文件夹会话) */
  private refreshUnreads(): void {
    const map = new Map<number, number>();
    for (const f of this.folderTabs) {
      const fid = f.id;
      if (fid > 0) {
        map.set(fid, Dialogs.getInstance().getFolderUnread(fid));
      }
    }
    this.folderUnreads = map;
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

  /** 文件夹图标 emoji (类型模型 icon 名 → 预置 emoji; 未识别/无图标回退 📁)。
   *  预置表为 commons 共享常量 FOLDER_ICON_PRESETS (PCSymbols.ets, R55 fix-34 下沉,
   *  原 FolderSideBar.FOLDER_ICONS 副本已删除, 见报告 status-fix-34) */
  private folderIconEmoji(f: TGFolderTab): string {
    if (f.icon.length > 0) {
      for (let i = 0; i < FOLDER_ICON_PRESETS.length; i++) {
        if (FOLDER_ICON_PRESETS[i].name === f.icon) return FOLDER_ICON_PRESETS[i].emoji;
      }
    }
    return '📁';
  }

  /** 侧边栏条目 (48×48: 图标 20fp 上 + 文字 11fp 下; 选中配色对齐 TGFolderChipsBar) */
  @Builder
  folderItem(label: string, id: number, icon: string, unread: number) {
    Stack({ alignContent: Alignment.TopEnd }) {
      Column() {
        Text(icon)
          .fontSize(ThemeMetrics.FONT_20)
        Text(label)
          .fontSize(ThemeMetrics.FONT_11)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .fontColor(this.selectedFolderId === id ? ThemeManager.instance.colors.onPrimary : ThemeManager.instance.colors.textSecondary)
      }
      .width(48)
      .height(48)
      .justifyContent(FlexAlign.Center)
      .borderRadius(ThemeMetrics.RADIUS_M)
      .backgroundColor(this.selectedFolderId === id ? ThemeManager.instance.colors.primary : Color.Transparent)
      .onClick(() => {
        this.onSelect(id);
        // R55 集成: 触发数据层切换 (设置 activeFolderId + folderId>0 时预载 folder 会话),
        // 与 onSelect 上抛互补 — 父级据 selectedFolderId 渲染选中态, Dialogs 据 activeFolderId 提供会话列表
        Dialogs.getInstance().setActiveFolder(id);
      })
      .accessibilityText(label)
      // 未读角标 (对齐 chips 栏: danger 底白字胶囊; >99 折叠为 99+)
      if (unread > 0) {
        Text(unread > 99 ? '99+' : String(unread))
          .fontSize(9)
          .fontColor(Color.White)
          .backgroundColor(ThemeManager.instance.colors.danger)
          .borderRadius(8)
          .padding({ left: 4, right: 4, top: 1, bottom: 1 })
          .margin({ right: 6 })
          .translate({ x: 8, y: -4 })
      }
    }
    .width(48)
    .height(48)
  }

  build() {
    Column() {
      // 「全部」恒在首位 (folderId=0, 同 chips 栏「全部」chip; 未读 = 全局总未读 getTotalUnread)
      this.folderItem(rs('all', '全部'), 0, '💬', Dialogs.getInstance().getTotalUnread())
      // 个人文件夹 (loadFolders 缓存; 小数据量 ≤6 项, ForEach 全量渲染无虞 — 同 chips 栏)
      ForEach(this.folderTabs, (f: TGFolderTab) => {
        this.folderItem(this.folderTitle(f), f.id, this.folderIconEmoji(f),
          this.unreadCache.get(f.id) ?? 0)
      }, (f: TGFolderTab) => String(f.id))
      // 弹性占位: 列表顶对齐, 管理按钮沉底
      Blank()
      // R63-B4: 发布故事入口 (xl 宽屏 chips 栏隐藏, 故事条空态隐藏 → 此处为 xl 唯一入口;
      //  同 chips 栏齿轮旁 26vp 圆钮范式, 经 onPublish 上抛)
      Stack() {
        SymbolGlyph(SYM_PLUS)
          .fontSize(13)
          .fontColor([ThemeManager.instance.colors.primary])
      }
      .width(32)
      .height(32)
      .borderRadius(16)
      .backgroundColor(ThemeManager.instance.colors.surfaceHover)
      .margin({ bottom: 6 })
      .onClick(() => {
        this.onPublish();
      })
      .accessibilityText(rs('story_post_desc', '发布故事'))
      // ⚙ 管理文件夹入口 (同 chips 栏 ⚙; 集成轮经 onManage 接 FolderManagerPanel)
      SymbolGlyph(SYM_GEAR)
        .fontSize(20)
        // SymbolGlyph.fontColor 仅接受数组形式 (ResourceColor[]), 与 Text.fontColor 单值不同
        .fontColor([ThemeManager.instance.colors.textSecondary])
        .width(48)
        .height(48)
        .borderRadius(24)
        .onClick(() => {
          this.onManage();
        })
        .accessibilityText(rs('manage_folders', '管理文件夹'))
    }
    .width(SIDEBAR_WIDTH)
    .height('100%')
    .padding({ top: 8, bottom: 8 })
    .backgroundColor(ThemeManager.instance.colors.surface)
    .alignItems(HorizontalAlign.Center)
  }
}

/** 侧边栏固定宽度 (spec §3.3: 56/72/88vp 三档, 不可拖拽; 默认 72vp) */
const SIDEBAR_WIDTH: number = 72;

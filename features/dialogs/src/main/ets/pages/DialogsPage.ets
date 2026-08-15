import { TGDialog, ChatType, rs, FileDropHelper, TGFolderTab } from '@tgoh/core';
// R54 F11: 消息拖拽转发载荷 (会话行 onDrop 分诊上抛; 转发执行见 handleMessageDrop)
import { MessageDragPayload } from '@tgoh/core';
import { Dialogs } from '@tgoh/core';
import { AppConfig } from '@tgoh/core';
// P0 打开链 (契约 §4.2): 打开会话唯一入口 UiStore.openChat (selectedChatId + generation 真源)
import { UiStore } from '@tgoh/core';
import { AvatarLoader } from '@tgoh/core';
import { History } from '@tgoh/core';
import { TGDialogRow, TGDialogAction } from '../ui/components/TGDialogRow';
import { TGFolderChipsBar } from '../ui/components/TGFolderChipsBar';
import { TGArchiveBar } from '../ui/components/TGArchiveBar';
import { StoriesBar, StoriesRingItem } from '../components/StoriesBar';
import { SelectModeBar } from '../components/SelectModeBar';
import { SectionHeader } from '../components/SectionHeader';
import { StoryPostSheet, FolderManagerSheet, storyPostSheetOptions, folderManagerSheetOptions } from '../components/StoryPostSheet';
import { DialogsDataSource } from '../data/DialogsDataSource';
import { ThemeManager } from '@tgoh/uicomponents';
import { TGEmptyState } from '@tgoh/uicomponents';
import { SYM_SEARCH } from '@tgoh/uicomponents';
import { SYM_CAMERA } from '@tgoh/uicomponents';
import { PerfMonitor } from '@tgoh/core';
import { ScanService, TGLinkRouter } from '@tgoh/core';
import { handleAction, readAllArchived, batchRead, batchArchive, batchMute, batchDelete, moveToFolderById } from '../service/DialogActions';
import { promptAction } from '@kit.ArkUI';
import { common } from '@kit.AbilityKit';
import { rsPlural } from '@tgoh/utils';
// 多账号切换事件订阅 (切号后重注册 Dialogs 监听器, 见 switchAccountCb)
import { NotificationCenter, StoriesStore, TGEvent } from '@tgoh/core';

// ===== V4 返回栈: 归档视图查询/关闭桥 (契约 2.3 规则 7 — BackDispatcher L7.5 层) =====
// 对齐 HistoryPanel 聊天内浮层桥范式: aboutToAppear 注册 / aboutToDisappear 注销,
// 面板卸载后查询恒 false — 无粘滞布尔 (契约 §2.1 禁止粘滞布尔当分层输入)。
let archiveGetter: (() => boolean) | null = null;
let archiveCloser: (() => void) | null = null;

/** BackDispatcher L7.5 层查询: 归档视图打开 = true (真源 DialogsPage.showArchived) */
export function hasArchiveViewOpen(): boolean {
  return archiveGetter !== null && archiveGetter();
}

/** BackDispatcher L7.5 层执行: 关归档回主列表; 面板未挂载时 no-op */
export function closeArchiveView(): void {
  if (archiveCloser !== null) {
    archiveCloser();
  }
}

/** TGEvent.OpenStories=318 载荷 (查看器代理消费; 显式接口满足 ArkTS 对象字面量规则) */
interface OpenStoriesPayload {
  chatId: number;
  storyId: number;
  isSelf: boolean;
}

/**
 * 会话列表面板 (UI v2 重构 U4)
 * 拆分: 差分数据源 → DialogsDataSource.ets; 动作层 (纯 TDLib+弹窗) → service/DialogActions.ets;
 *       文件夹横条 → TGFolderChipsBar.ets; 归档折叠条 → TGArchiveBar.ets;
 * 本文件保留: 页面状态 + 差分接线 + 头像懒加载 + List 编排 + 顶部 Stories 圆环横条 +
 *       会话行故事环接线 (34 域, FIX-S4: 行环点击 → openRowStories → 查看器)。
 * R64-D1 页面化拆分: 本文件迁 pages/DialogsPage.ets (组合根, 有状态交织的保守留下);
 *       顶部故事条 → components/StoriesBar.ets; 多选批量栏 → components/SelectModeBar.ets;
 *       分区头 → components/SectionHeader.ets; 发布/文件夹管理 Sheet 宿主+承载选项
 *       → components/StoryPostSheet.ets; 差分数据源 → data/DialogsDataSource.ets (逐字移动);
 *       旧 ui/screens/DialogsScreen.ets 保留薄壳 re-export (对外 @tgoh/dialogs 接口不变:
 *       DialogsScreen / hasArchiveViewOpen / closeArchiveView)。
 */
@ComponentV2({
  // reusePool='shared' 生成 __ReusePool 全局引用,
  // 运行时 ReferenceError: __ReusePool is not defined 直接崩溃 (注释"低版本设备参数忽略"不成立)
  // 移除后回退默认页内复用池; API 26 设备功能不受影响
  poolAccepts: [TGDialogRow],
  freezeWhenInactive: false
})
export struct DialogsPage {
  @Param onSelect: (id: number) => void = (id: number) => {};
  /** P0 打开链 (契约 §4.2): 本参数仅供父级 (MainWindowLeftColumn) 接线编译兼容 —
   *  行点击已直调 UiStore.openChat 不再上抛; MainWindow.onSelectDialog 收敛为
   *  openChat 后此链即冗余, 由链上收敛一并移除 */
  /** R54 F20: 形态断点 (手机 1 栏全屏=true / PC 分栏左栏=false), 由 LeftColumn 按
   *  showLeft 派生透传 (与 ChatColumn compact: !colState().showLeft 同一断点源,
   *  见 MainWindowColumns.ets:349); 驱动 List cachedCount 按屏宽匹配 */
  @Param compact: boolean = false;
  /** R55 T2-4 联动: xl 文件夹侧边栏显隐 (契约 §2.1.B 唯一宽源) — 由 MainWindowColumns →
   *  LeftColumn 透传 layoutCtrl.showFolderBar (LayoutController.recompute 原子算出,
   *  LayoutController.ets:89; 与 FolderSideBar 恒同源)。原 FOLDER_BAR_XL_VP=1200 本地镜像 +
   *  windowWidthVp 窗口监听已收敛移除 (dialogs 不依赖 mainwindow 是常量/API 层面的依赖方向,
   *  @Param 布尔透传不构成模块依赖), 消除 R55-L1 双源 (侧边栏隐藏而横条也隐藏的极端双隐藏) */
  @Param showFolderBar: boolean = false;
  @Local dialogs: TGDialog[] = [];
  @Local selectedId: number = 0;
  @Local showArchived: boolean = false;
  @Local archivedCount: number = 0;
  /** 归档折叠条显隐 (tdesktop/Android 行为: 列表顶部下拉拉出, 上滑自动收起, 平常不可见) */
  @Local showArchiveBar: boolean = false;
  /** 归档会话未读数 (unreadCount>0 或 markAsUnread; TGArchiveBar 徽章, PC_34 T4/T6) */
  @Local archivedUnread: number = 0;
  /** 列表是否在顶部 (onScrollIndex 维护; 在顶部时下拉手势才展开归档条) */
  private atListTop: boolean = true;
  /** 归档折叠条展开动画时长 (ms) */
  private static readonly ARCHIVE_BAR_ANIM_MS: number = 180;
  @Local folderId: number = 0;
  @Local folderTabs: TGFolderTab[] = [];
  @Local folderUnreads: Map<number, number> = new Map<number, number>();
  @Local showFolderManager: boolean = false;
  /** 顶部 Stories 圆环数据 (StoriesStore 聚合: 自己 + 最近活跃未读会话; 契约见 report-R12-stories-listui.md;
   *  R64-D1: 数据项类型 StoriesRingItem 与圆环常量已随 storiesBar 迁 components/StoriesBar.ets) */
  @Local storyItems: StoriesRingItem[] = [];
  /** R12 收口 (契约 §3#3 / 坑#7): 全屏故事查看器已迁离本页根 — MainWindow 根 Stack 承接
   *  (订阅 TGEvent.OpenStories=318 构建条目 + bindContentCover 挂窗口根), 本页只保留事件发布
   *  (openStories/openRowStories); 消费侧状态 (showStoryViewer/条目/代际守卫) 已随迁移移除 */
  /** R14 收口 (34-9): 发布故事面板开关 (storiesBar "+" 项) */
  @Local showStoryPost: boolean = false;
  /** 视频头像路径缓存 (dialogId → 本地 MPEG4; 懒加载, 空=静态) */
  @Local videoUris: Map<number, string> = new Map<number, string>();
  /** 会话多选模式 (长按会话行进入) */
  @Local selectMode: boolean = false;
  /** 勾选的会话 id 集合 */
  @Local checkedIds: Set<number> = new Set<number>();
  /** 浮动搜索按钮悬停态 (13-2 手机形态搜索入口) */
  @Local searchHover: boolean = false;
  /** 扫一扫按钮悬停态 (R19 SCAN: 右上角浮动入口) */
  @Local scanHover: boolean = false;
  /** 扫码进行中守卫 (系统扫码页已拉起时防重复点击; 不驱动 UI 故用普通字段) */
  private scanBusy: boolean = false;
  /** 归档列表加载中 (首次展开时 true; 期间显示 loading 而非空态, 防"没有归档会话"闪烁) */
  @Local archivedLoading: boolean = false;
  /** 组件存活守卫 (G04 审计 P1): 1栏模式点击会话时 MainWindow.onChangeCb 先行切 viewMode →
   *  本页分支重建销毁, 已销毁实例的 onChangeCb/定时器/异步回调不得再写状态 */
  private disposed: boolean = false;
  private ds: DialogsDataSource = new DialogsDataSource();
  /** R54 F12: 会话行拖放发送助手 (文件→会话行直接发送; 与 MainWindow 消息区拖放同链路,
   *  core 单点共用; UIContext 依赖组件挂载, 懒创建于 aboutToAppear) */
  private fileDropHelper: FileDropHelper | null = null;
  /** 列表滚动控制器 (F11 ↑/↓ 切会话滚动联动: 选中变化后滚到目标行, 见 scrollToSelected) */
  // ListScroller: V4 单 List 平铺后直接用 scrollToIndex (双 ListItemGroup 已废,
  // scrollToItemInGroup 不再使用, 组内计位不确定性一并消除)
  private listScroller: ListScroller = new ListScroller();
  /** F11 滚动定位定时器句柄 (F83 句柄化: 统一在 aboutToDisappear 清理; -1=无在途定时器) */
  private scrollSelectedTimer: number = -1;
  /** 主列表差分数据源 (V4 坑 #33/#34: 单 List 单 LazyForEach — 置顶/其余合并进一个数据源,
   *  分区头为普通 ListItem; key=业务 id 终身稳定, 内容变走 onDataChange + @Trace 字段依赖) */
  private mainDs: DialogsDataSource = new DialogsDataSource();
  /** 置顶会话数 (@Local 驱动分区头显隐, isPinned 变化时 build 重估) */
  @Local pinnedCount: number = 0;
  /** 非置顶会话数 (@Local 驱动"全部会话"分区头显隐: 全置顶时不再残留空分区头) */
  @Local restCount: number = 0;
  /** V4 坑 #33 兜底: 打开去抖 — 同一 chatId 300ms 内第二次 open 丢弃 (防叠层双命中
   *  一次点击触发两次 openChat 乱跳的最后防线; 正常重复点同一会话 300ms 内本无意义) */
  private lastOpenChatId: number = 0;
  private lastOpenChatTs: number = 0;

  /** i18n: 复数文案取词 (rsPlural 三级回退; host 空守卫防 getHostContext()! 非空断言, 与 rs 同款模式)。
   *  fallback 与 en_US 资源 _other 值一致的英文兜底, 避免代码残留中文字面量 (R52 P3-06) */
  private rsPluralText(key: string, n: number, fallback: string): string {
    const host = this.getUIContext().getHostContext();
    if (host) {
      return rsPlural(host.resourceManager, key, n, fallback);
    }
    return fallback;
  }

  /** 懒加载会话视频头像 (私聊 hasVideoAvatar; 缓存 Map 防重复 RPC; 失败静默静态兜底) */
  private ensureVideoAvatar(d: TGDialog): void {
    // 私聊 chat_id 恒正 (chat_id==user_id), 仅 0 (未就绪) 视为非法; 群组/频道已由
    // chatType !== Private 短路, 负 id 不会误判 (契约: chatId===0 才是未打开/非法)
    if (d.id === 0 || d.chatType !== ChatType.Private) return;
    if (!d.__tdUser || !d.__tdUser.hasVideoAvatar) {
      // R53 P2 (08-data-account-avatar): 失效链脱钩 — updateUser 移除动画头像后
      // hasVideoAvatar=false, 但本地 videoUris 备忘仍持旧路径 → 列表残留旧动画;
      // 用户数据就绪且确认无动画时删备忘, 行回退静态头像 (TGDialogRow.ets:228)
      if (this.videoUris.has(d.id)) {
        const next = new Map<number, string>(this.videoUris);
        next.delete(d.id);
        this.videoUris = next;
      }
      return;
    }
    if (this.videoUris.has(d.id)) {
      // R53 P2: 换动画头像后 updateUser → invalidateUserVideo 已清 loader 视频缓存/负缓存并
      // 递增代际, 组件级备忘仍持旧路径 → 会话列表永久显示旧动画。同步比对 loader 当前缓存
      // (getUserVideoAvatarPath: 命中即返回, 未就绪/失效返回空串) — 已失效 → 删备忘重新
      // 下载; 有效 → 直接复用 (每次滚动比对一次 Map 查询, 成本可忽略)
      if (AvatarLoader.getInstance().getUserVideoAvatarPath(d.__tdUser.id).length > 0) {
        return;
      }
      const next = new Map<number, string>(this.videoUris);
      next.delete(d.id);
      this.videoUris = next;
    }
    // ensureUserVideoAvatar 入参为显式 user id (getUserProfilePhotos 键控): 私聊
    // chat_id==user_id 恒等式 (td DialogId.cpp:66-68) 非文档化接口语义, 直传
    // d.__tdUser.id 免依赖该恒等式 (TDLib 升级理论失效风险, R52 P3-06)
    AvatarLoader.getInstance().ensureUserVideoAvatar(d.__tdUser.id).then((p: string) => {
      // 存活守卫 (R53 P2 补): 页面销毁后不写 @Local (G04 审计 P1)
      if (this.disposed) return;
      if (p.length > 0) {
        const next = new Map<number, string>(this.videoUris);
        next.set(d.id, p);
        this.videoUris = next;
      }
    });
  }

  private onChangeCb: (list: TGDialog[]) => void = (list: TGDialog[]) => {
    // 存活守卫: 本页已销毁 (1栏点击会话切 chat 视图分支重建) 时丢弃, 防写已卸载组件状态
    if (this.disposed) return;
    // 引用不变 (节流 notify 未变更) 时跳过: 每次 notify 无条件赋值 @Local dialogs 会触发整树重估
    // (与下方 folderTabs 同款短路; 列表变更由 applyList/upsert 整体替换引用, 引用变化时仍会刷新)
    if (list !== this.dialogs) {
      this.dialogs = list;
    }
    this.archivedCount = Dialogs.getInstance().getArchivedList().length;
    // 归档未读统计 (徽章): 计数逻辑与主列表已读判定一致 (unreadCount>0 或 markAsUnread)
    this.archivedUnread = this.countArchivedUnread();
    if (this.showArchived) {
      this.ds.update(Dialogs.getInstance().getArchivedList());
    } else {
      // 文件夹视图: 不传主列表, 用文件夹缓存 (否则每次 notify 主列表覆盖文件夹视图)
      this.applyDialogs(this.folderId !== 0 ? Dialogs.getInstance().getFolderChats(this.folderId) : list);
    }
    // F11: ↑/↓ 切会话滚动联动 — 记录上一选中 id, 变化时延迟滚动列表到目标行
    // (MainWindow.selectRelative 切会话行高亮即时生效, 但视口外选中不会自动滚动;
    //  仿 HistoryPanel 未读定位 50ms 延迟先例: 等本轮差分刷新落定再算行索引, 防数据源未更新)
    const prevSelectedId: number = this.selectedId;
    this.selectedId = Dialogs.getInstance().getSelectedId();
    if (this.selectedId !== prevSelectedId && this.selectedId !== 0) {
      // F83 (R53 P3): 滚动定位定时器句柄化 (对齐 HistoryPanel 未读定位模式): 快速连续切
      // 会话先清旧后设新 (同一句柄不叠加); aboutToDisappear 统一清理
      if (this.scrollSelectedTimer >= 0) {
        clearTimeout(this.scrollSelectedTimer);
      }
      this.scrollSelectedTimer = setTimeout(() => {
        this.scrollSelectedTimer = -1;
        // 存活守卫: 销毁后不再滚动已卸载 List (G04 审计 P1)
        if (this.disposed) return;
        // 执行时重读当前选中/视图状态: 连续快速切会话时旧定时器同样滚向最新选中, 不残留错位
        this.scrollToSelected(this.selectedId);
      }, 50) as number;
    }
    this.refreshFolderUnreads();
    // R53 P3 (27-feature-dialogs): 已加载短路 — getFolders 非空时 loadFolders 在 core 内
    // 同步直返 (Dialogs.ets:877), 每次 notify 经 Promise 包装属冗余分配; 引用变化
    // (updateChatFolders 整体替换) 时此处同步刷新 folderTabs, 与 then 内比较同语义;
    // 仅空列表走 loadFolders: 触发预载/订阅兜底 (R52 P1 冷启动竞态, 见 Dialogs.loadFolders)
    const folders = Dialogs.getInstance().getFolders();
    if (folders.length === 0) {
      Dialogs.getInstance().loadFolders().then(() => {
        // 存活守卫: 本页已销毁时丢弃旧账号/旧页文件夹结果 (G04 审计 P1)
        if (this.disposed) return;
        // 类型化标签 (Dialogs.getFolderTabs 按 raw 引用缓存): 引用不变 (loadFolders 缓存命中)
        // 时跳过, 每次 notify 重建 @Local folderTabs 会触发整树重估
        // (文件夹增删/改名由 updateChatFolders 整体替换引用, 引用变化时仍会刷新)
        const tabs = Dialogs.getInstance().getFolderTabs();
        if (tabs !== this.folderTabs) {
          this.folderTabs = tabs;
          this.refreshFolderUnreads();
        }
      });
    } else {
      const tabs = Dialogs.getInstance().getFolderTabs();
      if (tabs !== this.folderTabs) {
        this.folderTabs = tabs;
        this.refreshFolderUnreads();
      }
    }
  };

  /** 顶部 Stories 圆环数据刷新: StoriesStore 聚合 (未读/游标) + 按会话缓存回填名字/头像
   *  (R34 FIX-F9: getRingItems 契约「名字/头像由 UI 层兜底」此前无人兜底 → 圆环标签/查看器
   *  标题头像恒空; getById 未命中 (会话未入缓存) 保留空串, TGAvatar 首字母兜底) */
  private refreshStoryRing(): void {
    const items = StoriesStore.getInstance().getRingItems();
    const d = Dialogs.getInstance();
    for (const it of items) {
      const dlg = d.getById(it.chatId);
      if (dlg !== undefined) {
        it.name = dlg.title;
        it.avatarUrl = dlg.photoUrl;
      }
    }
    this.storyItems = items;
  }

  /** 顶部 Stories 圆环刷新回调 (StoriesStore.onChanged; 存活守卫防写已卸载组件状态) */
  private storyCb: () => void = () => {
    if (this.disposed) return;
    this.refreshStoryRing();
  };

  /** 首屏头像预载已执行标记 (只预载一次: 原每次 applyDialogs 都 prefetch,
   *  下载失败时形成 requestNotify→applyDialogs→prefetch 无限 fanout 循环) */
  private avatarPrefetched: boolean = false;

  /** 全部会话视图 → 置顶在前合并进单一数据源 (V4 坑 #33/#34: 单 List 单 LazyForEach);
   *  归档/文件夹视图 → 单数据源平铺 (ds) */
  private applyDialogs(list: TGDialog[]): void {
    const pinned: TGDialog[] = [];
    const rest: TGDialog[] = [];
    for (const d of list) {
      if (d.isPinned) {
        pinned.push(d);
      } else {
        rest.push(d);
      }
    }
    this.pinnedCount = pinned.length;
    this.restCount = rest.length;
    if (this.folderId === 0) {
      this.mainDs.update(pinned.concat(rest));
    } else {
      // 文件夹视图数据源: 取文件夹缓存 (调用方误传主列表/空列表时不受影响)
      this.ds.update(Dialogs.getInstance().getFolderChats(this.folderId));
    }
    // 首屏头像预加载 (仅首次): 原 ensureLoaded 仅在 updateChatPhoto 事件触发,
    // 首屏无主动下载 → 头像全灰; 下载完成后 requestNotify 刷新 (photoUrl 已回填)。
    // 后续列表行头像由 dialogRow.onAppear → ensureAvatar 按行触发 (滚动可见才下载)。
    // V3 E8 (V10 观察项): 冷启动首次 applyDialogs 常收到空列表 (load 前 getList()=[])
    // — 原实现空列表也消费 avatarPrefetched, 真实列表到达后批量预载被跳过, 首屏
    // 头像退化为逐行 onAppear 兜底 (前 30 并行加速失效)。空列表不消费标记, 延后至
    // 首个非空列表再预载 (切号重置后同样受益; 恒空账号无预载目标, 判定零开销)。
    if (!this.avatarPrefetched && list.length > 0) {
      this.avatarPrefetched = true;
      this.prefetchAvatars(list.slice(0, 30));
    }
  }

  /** F11: 滚动列表使当前选中会话行可见 (↑/↓ 切会话联动; onChangeCb 内延迟 50ms 后调用)。
   *  V4 单 List 平铺下标: 0=多选条/文件夹横条 (xl showFolderBar 横条隐藏时空置)
   *  1=Stories 横条 (主视图非多选恒占位) 2=归档条 (高 0 也占槽) 3=「置顶」头
   *  (pinnedCount>0) 4=「全部会话」头 (restCount>0) 之后为行 (mainDs 平铺下标, 置顶在前)。
   *  归档/文件夹视图: 无 Stories/分区头 — 槽 0 + 归档条 + ds 行下标。 */
  private scrollToSelected(id: number): void {
    // 仅 0 (未选中/未打开) 跳过; 群组/频道恒负 id 同样需滚动定位 (契约: ===0 才是非法)
    if (id === 0) return;
    // 槽 0: 多选条 或 文件夹横条 (与 build 渲染条件同源: selectMode 或非 xl 时占位)
    let idx: number = (this.selectMode || !this.showFolderBar) ? 1 : 0;
    if (this.showArchived || this.folderId !== 0) {
      const sub = this.ds.indexOf(id);
      if (sub >= 0) {
        this.listScroller.scrollToIndex(idx + 1 + sub, false);
      }
      return;
    }
    // 主视图: Stories 条 + 归档条 + 分区头 (按渲染条件逐项计数) + 行下标
    if (!this.selectMode) idx += 1;
    idx += 1;   // 归档条恒占槽
    if (this.pinnedCount > 0) idx += 1;
    if (this.restCount > 0) idx += 1;
    const row = this.mainDs.indexOf(id);
    if (row >= 0) {
      this.listScroller.scrollToIndex(idx + row, false);
    }
  }

  /** P0 打开链唯一入口包装: UiStore.openChat + 叠层双命中去抖 (V4 坑 #33/#38 兜底 —
   *  双行叠层时一次点击可能命中两行, 同一 chatId 300ms 内第二次 open 直接丢弃) */
  private openChatOnce(chatId: number, source: string): void {
    const now = Date.now();
    if (chatId === this.lastOpenChatId && now - this.lastOpenChatTs < 300) {
      return;
    }
    this.lastOpenChatId = chatId;
    this.lastOpenChatTs = now;
    UiStore.getInstance().openChat(chatId, undefined, source);
  }

  /** 行级头像下载触发 (onAppear 调用): 已回填且缓存命中 (路径有效) 时跳过;
   *  下载完成后 requestNotify 驱动差分刷新 (photoUrl 原地回填, sigOf 变化 → 行重建)。
   *  去重由 AvatarLoader 的 loading/negative 缓存保证, 滚动高频触发无请求风暴。 */
  private ensureAvatar(d: TGDialog): void {
    if (d.photoUrl.length > 0 && AvatarLoader.getInstance().hasLocal(d.id)) return;
    AvatarLoader.getInstance().ensureLoaded(d.id).then((p: string) => {
      if (p.length > 0) {
        Dialogs.getInstance().requestNotify();
      }
    }).catch(() => {});
  }

  /** 批量预加载会话头像 (并发下载, 全部 settle 后仅在有新头像就绪时一次性刷新)。
   *  防循环: 原实现每次 settle 后无条件 requestNotify → fanout → applyDialogs →
   *  prefetchAvatars → (负缓存立即 resolve) → requestNotify … 无限 notify 循环
   *  (头像全部失败时照片URL恒空, 循环永不停, 微任务风暴拖慢 UI)。
   *  现在仅 anyLoaded=true (本轮有下载成功) 才 notify; 全部失败/无下载不通知。 */
  private prefetchAvatars(dialogs: TGDialog[]): void {
    if (dialogs.length === 0) return;
    const loader = AvatarLoader.getInstance();
    let remaining: number = 0;
    let finished: number = 0;
    let anyLoaded: boolean = false;
    const settle = (loaded: boolean): void => {
      if (loaded) anyLoaded = true;
      finished++;
      if (finished >= remaining && anyLoaded) {
        Dialogs.getInstance().requestNotify();
      }
    };
    for (const d of dialogs) {
      if (d.photoUrl.length > 0) continue;   // 已有头像不重复下载
      remaining++;
      loader.ensureLoaded(d.id).then((p: string) => {
        settle(p.length > 0);
      }).catch(() => {
        settle(false);
      });
    }
  }

  private refreshFolderUnreads(): void {
    const map = new Map<number, number>();
    for (const f of this.folderTabs) {
      const fid = f.id;
      if (fid > 0) {
        map.set(fid, Dialogs.getInstance().getFolderUnread(fid));
      }
    }
    this.folderUnreads = map;
  }

  /** 切号重注册回调: Dialogs.dispose() 保留 listeners (R61 — 语义=清状态不退订, UI 组件
   *  自管配对 aboutToAppear/Disappear + removeListener), 本页 onChangeCb 切号后仍挂;
   *  MainWindow Ready→Ready 切号不重建本页 → 按 aboutToAppear 同款初始化重读新账号数据,
   *  否则左栏冻结在旧账号 (对齐 pc/info/InfoPanel.ets 的 switchAccountCb 模式);
   *  事件在 AccountManager.switchTo 末尾 post (dispose 之后), onChanged 重复 add 由 Set 去重无害 */
  private switchAccountCb: (index: Object) => void = (index: Object) => {
    const d = Dialogs.getInstance();
    d.onChanged(this.onChangeCb);
    // 视图状态按账号维度清空: 视频头像缓存/文件夹/归档/多选均属旧账号, 残留会串号
    this.videoUris = new Map<number, string>();
    this.folderId = 0;
    this.folderTabs = [];
    this.showArchived = false;
    this.showArchiveBar = false;
    this.archivedLoading = false;
    this.exitSelectMode();
    this.avatarPrefetched = false;   // 新账号头像需重新预载 (AvatarLoader 已 reset)
    // Stories 圆环: 重订监听 (StoriesStore 切号 dispose 清监听, 重注册幂等) + 重读新账号数据
    StoriesStore.getInstance().removeListener(this.storyCb);
    StoriesStore.getInstance().onChanged(this.storyCb);
    this.refreshStoryRing();
    // 重读列表 + 差分应用 + 选区/文件夹 (onChangeCb 覆盖 applyDialogs/selectedId/folderUnreads)
    this.onChangeCb(d.getList());
    if (!d.isLoaded()) {
      d.load();
    }
    d.loadFolders().then(() => {
      // 存活守卫: 切号等待期间本页被销毁 (1栏) 时丢弃结果 (G04; R53 P2 补)
      if (this.disposed) return;
      this.folderTabs = d.getFolderTabs();
    });
  };

  /** R29-45-3: 键盘文件夹切换 (FolderSwitchRequested=325; MainWindowShortcuts 发布,
   *  载荷 {kind:'delta'|'index', value}; 切换目标按文件夹横条顺序构造 [0, 文件夹...]
   *  与 TGFolderChipsBar 同源 (folderTabs), 避免与 chip 顺序不一致; 无文件夹/浮层哨兵时忽略) */
  private folderSwitchCb: (payload: Object) => void = (payload: Object) => {
    const p = payload as Record<string, Object> | undefined;
    if (p === undefined) return;
    const kind: string = String(p['kind'] ?? '');
    const value: number = (p['value'] as number) ?? 0;
    if (value === 0) return;   // 浮层哨兵 (MainWindow 侧 anyModal 时发 0, 仅消费不切换)
    const ids: number[] = [0]; // 0=全部会话恒在首位 (同 chip 栏「全部」chip)
    for (let i = 0; i < this.folderTabs.length; i++) {
      const fid = this.folderTabs[i].id;
      if (fid > 0) ids.push(fid);
    }
    let target = -1;
    if (kind === 'delta') {
      // 上一/下一 (Ctrl+Shift+↑/↓): 当前位置 ±1 循环; ids 仅含 0 时原地不动
      const base: number = Math.max(0, ids.indexOf(this.folderId));
      const step: number = value > 0 ? 1 : -1;
      if (ids.length > 0) {
        target = ids[(base + step + ids.length) % ids.length];
      }
    } else if (kind === 'index') {
      // 1=全部会话 / 2..7=文件夹 1..6 / 8=最后文件夹 (tdesktop kShowFolder 顺序)
      if (value === 1) {
        target = 0;
      } else if (value >= 2 && value <= 8 && value - 1 < ids.length) {
        // ids[1]=文件夹1, ids[2]=文件夹2 ... value 8=ids[7] 存在则为最后文件夹, 不足则忽略
        target = ids[value - 1];
      }
    }
    if (target >= 0) {
      this.switchFolder(target);
    }
  };

  /** R63-B4: 发布故事入口 (StoryPostRequested=334; xl 宽屏 FolderSideBar 发布钮经
   *  MainWindowColumns 发布, 本页订阅打开 StoryPostPanel; 窄断点 chips 栏按钮直调不经总线) */
  private storyPostCb: () => void = (): void => {
    this.showStoryPost = true;
  };

  aboutToAppear(): void {
    this.disposed = false;
    // R54 F12: 会话行拖放助手实例化 (UIContext 就绪后; 组件销毁后实例随引用释放)
    this.fileDropHelper = new FileDropHelper(this.getUIContext());
    const d = Dialogs.getInstance();
    const list = d.getList();
    this.dialogs = list;
    this.applyDialogs(list);
    this.selectedId = d.getSelectedId();
    d.onChanged(this.onChangeCb);
    if (!d.isLoaded()) {
      d.load();
    }
    d.loadFolders().then(() => {
      // 存活守卫: 首次冷启动 loadFolders 走真实 RPC, 等待期间页面销毁则不写 @Local (R53 P2)
      if (this.disposed) return;
      this.folderTabs = d.getFolderTabs();
    });
    // R34 FIX-S2: 接线 StoriesStore 生命周期 (订阅 TDLib 故事事件 + 切号清缓存 + 过期
    // 清理; start 幂等不重注册) + 主动刷新故事源 (loadActiveStories, 首屏圆环保活;
    // 未连接时 send 失败由 store 内部兜底)
    StoriesStore.getInstance().start();
    StoriesStore.getInstance().refreshSources();
    // Stories 圆环: 订阅数据变更 + 首读 (onChanged 会因 updateChatActiveStories/updateStory 触达)
    StoriesStore.getInstance().onChanged(this.storyCb);
    this.refreshStoryRing();
    // P1 收官 (第 8 波): 「查看全部」哨兵消费注册 (R58 StoriesStore 新回调; 与 storyCb
    // 同生命周期, aboutToDisappear 成对退订; 消费实现见 viewAllCb)
    StoriesStore.getInstance().onViewAll(this.viewAllCb);
    // R12 收口: 圆环/卡片点击 → 发布 TGEvent.OpenStories=318 通知 MainWindow 根挂载查看器
    // (契约 §3#3: 全屏 Cover 挂窗口根; 消费方已迁移至 MainWindow, 本页不再订阅)
    // 多账号切换 → 重注册 Dialogs 监听器并复位列表 (dispose 已清空监听器; 见 switchAccountCb)
    NotificationCenter.getInstance().observe(TGEvent.SwitchAccount, this.switchAccountCb);
    // R29-45-3: 键盘文件夹切换 → 调 switchFolder (Ctrl+Shift+↑/↓ 与 Ctrl+Shift+1..8)
    NotificationCenter.getInstance().observe(TGEvent.FolderSwitchRequested, this.folderSwitchCb);
    // R63-B4: xl 宽屏 FolderSideBar 发布钮 → 打开 StoryPostPanel (与 folderSwitchCb 同生命周期)
    NotificationCenter.getInstance().observe(TGEvent.StoryPostRequested, this.storyPostCb);
    // V4: 归档视图返回桥注册 (BackDispatcher L7.5; aboutToDisappear 成对注销)
    archiveGetter = (): boolean => this.showArchived;
    archiveCloser = (): void => {
      if (this.showArchived) {
        this.toggleArchive();
      }
    };
  }

  aboutToDisappear(): void {
    this.disposed = true;
    // F83 (R53 P3): 滚动定位定时器清理 (50ms 句柄化, 对齐 HistoryPanel 未读定位模式)
    if (this.scrollSelectedTimer >= 0) {
      clearTimeout(this.scrollSelectedTimer);
      this.scrollSelectedTimer = -1;
    }
    Dialogs.getInstance().removeListener(this.onChangeCb);
    StoriesStore.getInstance().removeListener(this.storyCb);
    // P1 收官 (第 8 波): 退订「查看全部」哨兵消费 (与 aboutToAppear 配对, 防泄漏)
    StoriesStore.getInstance().removeViewAllListener(this.viewAllCb);
    // R34 FIX-S2: 退订 StoriesStore (TDLib 事件监听 + 切号事件 + 过期定时器 + 清缓存;
    // 下次 aboutToAppear start() 幂等重订)
    StoriesStore.getInstance().dispose();
    // 退订多账号切换重注册 (与 aboutToAppear 配对, 防泄漏)
    NotificationCenter.getInstance().remove(TGEvent.SwitchAccount, this.switchAccountCb);
    // R29-45-3: 退订键盘文件夹切换 (与 aboutToAppear 配对, 防泄漏)
    NotificationCenter.getInstance().remove(TGEvent.FolderSwitchRequested, this.folderSwitchCb);
    // R63-B4: 退订发布故事入口 (与 aboutToAppear 配对, 防泄漏)
    NotificationCenter.getInstance().remove(TGEvent.StoryPostRequested, this.storyPostCb);
    // V4: 归档视图返回桥注销 (与 aboutToAppear 配对 — 注销后查询恒 false, 无粘滞)
    archiveGetter = null;
    archiveCloser = null;
  }

  private switchFolder(id: number): void {
    if (this.folderId === id) return;
    const target = id;
    this.folderId = id;
    this.showArchived = false;
    // 视图切换退出多选: 防批量操作作用于切换后不可见的会话 (删除尤其危险)
    this.exitSelectMode();
    // 归档折叠条仅主列表语义, 文件夹视图不再保留
    this.showArchiveBar = false;
    // 归档加载态一并清除 (在飞 loadArchived 的 then 有 showArchived 守卫, 不会误写)
    this.archivedLoading = false;
    if (id === 0) {
      this.applyDialogs(Dialogs.getInstance().getList());
    } else {
      Dialogs.getInstance().loadFolderChats(id).then((list: TGDialog[]) => {
        // 存活守卫: 在途页面销毁 (1栏切会话) 不写 @Local (G04; R53 P2 补)
        if (this.disposed) return;
        // 切换竞态守卫: 等待期间用户切走文件夹/进入归档, 丢弃过期结果 (防 A 内容渲染在 B 标签下)
        if (this.folderId !== target || this.showArchived) return;
        this.applyDialogs(list);
      });
    }
  }

  /** 归档未读计数 (unreadCount>0 或 markAsUnread, 与主列表已读判定一致;
   *  48-5 R31 FIX-K2: includeMutedCounterFolders=false 时剔除静音会话 —
   *  PC _includeMutedCounterFolders 等价, 默认 true 含静音维持原口径) */
  private countArchivedUnread(): number {
    const includeMuted = AppConfig.getInstance().includeMutedCounterFolders;
    let n: number = 0;
    const list = Dialogs.getInstance().getArchivedList();
    for (let i = 0; i < list.length; i++) {
      const d = list[i];
      if (d.unreadCount > 0 || d.markAsUnread) {
        if (!includeMuted && d.isMuted) continue;
        n++;
      }
    }
    return n;
  }

  private toggleArchive(): void {
    this.showArchived = !this.showArchived;
    // 视图切换退出多选: 防批量操作作用于隐藏视图的会话
    this.exitSelectMode();
    if (this.showArchived) {
      // 仅首次展开 (列表为空) 置 loading: 期间空态位置显示 loading, 防"没有归档会话"闪烁
      if (Dialogs.getInstance().getArchivedList().length === 0) {
        this.archivedLoading = true;
      }
      Dialogs.getInstance().loadArchived().then(() => {
        // 存活守卫: 在途页面销毁 (1栏切会话) 不写 @Local (G04; R53 P2 补)
        if (this.disposed) return;
        // 竞态守卫: 等待期间用户已切走归档视图 (切文件夹/收回复原), 丢弃过期结果防覆盖
        if (!this.showArchived) return;
        this.archivedLoading = false;
        this.archivedCount = Dialogs.getInstance().getArchivedList().length;
        this.archivedUnread = this.countArchivedUnread();
        const list = Dialogs.getInstance().getArchivedList();
        this.ds.update(list);
        // 归档首屏头像预载 (归档列表行 onAppear 也会按行触发, 预载加快首屏)
        this.prefetchAvatars(list.slice(0, 10));
      }).catch(() => {
        // 加载失败: 结束 loading, 回退空态展示 (销毁后不写 @Local, R53 P2 补)
        if (!this.disposed && this.showArchived) {
          this.archivedLoading = false;
        }
      });
    } else {
      this.archivedLoading = false;
      this.applyDialogs(Dialogs.getInstance().getList());
    }
  }

  /** 归档条"全部已读": 归档视图读归档会话, 主列表视图走 readAllChats */
  private readAllAction(): void {
    if (this.showArchived) {
      readAllArchived(this.getUIContext());
    } else {
      Dialogs.getInstance().readAllChats().then((n: number) => {
        // 存活守卫: 在途页面销毁不再调 UIContext toast (G04; R53 P2 补, 对齐 batchRead)
        if (this.disposed) return;
        this.getUIContext().getPromptAction().showToast({ message: rs('batch_read_count', 'Marked ' + String(n) + ' chats as read', n) });
      });
    }
  }

  /** 会话行操作分发: selectmode 需改组件状态 (进入多选+勾选), 留在页面;
   *  其余动作委托 DialogActions (纯 TDLib+弹窗, 不碰组件状态) */
  private handleAction(action: TGDialogAction, chatId: number): void {
    if (action === 'selectmode') {
      // 右键菜单 → 进入多选模式并勾选当前会话
      this.selectMode = true;
      this.toggleSelect(chatId);
      return;
    }
    handleAction(this.getUIContext(), action, chatId);
  }

  /** R54 F12: 文件拖放到会话行 → 直接发送到该会话 (无需先打开/选中; 内部会话行拖拽
   *  载荷已在行 onDrop 层过滤, 此处不再判)。发送异步, 不阻塞拖放事件返回。 */
  private handleRowDrop(event: DragEvent, chatId: number): void {
    if (this.fileDropHelper === null) return;
    this.fileDropHelper.onDropFile(event, chatId);
  }

  /** R54 F11: 消息拖拽到会话行 → 转发到该会话 (ui-design-spec 19.1/19.3「拖拽(消息)→转发」;
   *  History.forwardMessages 同链路 — ForwardPanel 转发后切目标会话/toast 同款反馈)。
   *  载荷由行内 onDrop 分诊 (MessageDragData.parse), 本回调仅消息载荷;
   *  源会话 = payload.chatId (消息已不在当前会话缓存也不影响转发, TDLib 按 id 直取)。 */
  private handleMessageDrop(payload: MessageDragPayload, toChatId: number): void {
    History.getInstance().forwardMessages(payload.chatId, [payload.messageId], toChatId, false, false)
      .then((ok: boolean) => {
        // 存活守卫: 转发在途页面销毁 (1栏切会话) → 不调 UIContext/不切会话 (G04; R53 P2 同款)
        if (this.disposed) return;
        if (ok) {
          this.getUIContext().getPromptAction().showToast({
            message: rs('forward_done', '已转发到 1 个会话', 1)
          });
          // 转发完成 → 切到目标会话 (ForwardPanel.forwardSelected 同款可见反馈;
          // P0 打开链 §4.2: 打开会话一律走 UiStore.openChat 唯一入口, 不再直调
          // Dialogs.select 绕链 — 通知残留清除/列表高亮由 MainWindow 桥接 openChat 承接)
          this.openChatOnce(toChatId, 'forward-done');
        } else {
          this.getUIContext().getPromptAction().showToast({ message: rs('forward_failed', '转发失败') });
        }
      });
  }

  /** R54 F12: 会话行拖入文件夹 chip → 移入文件夹 (folderId=0=「全部」=移回主列表)。
   *  已在目标列表的会话跳过 (TDLib addChatToList 对"已在列表"的会话报错 — 菜单流程同源);
   *  归档视图行 folderId 模型为 0 且可视作"不在主列表" → 仅非归档视图下才做主列表判重。
   *  成功且当前在文件夹视图时重载该文件夹缓存 — updateChatFolders 推送会清空
   *  folderChats (Dialogs.ets:1916), 不重载则视图落空 (移入/移出都触发, 需回填)。 */
  private handleChatDropped(chatId: number, folderId: number): void {
    // chatId===0 (非法) 才跳过 — 群组/频道恒负 id 是合法拖放目标, <=0 会静默丢弃
    if (chatId === 0 || folderId < 0) return;
    const d = Dialogs.getInstance().getById(chatId);
    if (d !== undefined) {
      if (folderId > 0 && d.folderId === folderId) return;
      if (folderId === 0 && !this.showArchived && d.folderId === 0) return;
    }
    moveToFolderById(this.getUIContext(), chatId, folderId).then((ok: boolean) => {
      // 存活守卫 (R53 P2): 拖放在途页面销毁 → 不写 @Local/不调 UIContext
      if (!ok || this.disposed) return;
      if (this.folderId > 0 && !this.showArchived) {
        const view = this.folderId;
        Dialogs.getInstance().loadFolderChats(view).then((list: TGDialog[]) => {
          // 竞态守卫: 等待期间用户已切走文件夹/进入归档 → 丢弃过期结果 (对齐 switchFolder)
          if (this.disposed || this.folderId !== view || this.showArchived) return;
          this.applyDialogs(list);
        });
      }
    });
  }

  /** P1 收官 (第 8 波): 「查看全部」哨兵消费回调 (R58 StoriesStore 新回调通道 onViewAll,
   *  由 openStories 的 isMore 分支经 notifyViewAll() 扇出; 与 storyCb 同款存活守卫)。
   *  全量列表页组件不存在 (仅 StoriesStore.getSources() 全量数据 + 圆环超限截断),
   *  本页以「就近打开查看器」兜底: 从全量源 (超限截断仅影响圆环, 列表恒全量) 取首个
   *  含未读的会话打开其查看器, 全已读则取首个有故事会话 (storyId 首个未读/最新,
   *  openRowStories 同口径); 源为空 (瞬时全过期) → toast 兜底。 */
  private viewAllCb: () => void = () => {
    if (this.disposed) return;
    const all = StoriesStore.getInstance().getSources();
    let targetChatId: number = 0;
    let foundUnread: boolean = false;
    for (const s of all) {
      if (s.storyInfos.length === 0) continue;
      if (targetChatId === 0) targetChatId = s.chatId;
      for (const info of s.storyInfos) {
        if (info.storyId > s.maxReadStoryId) {
          targetChatId = s.chatId;
          foundUnread = true;
          break;
        }
      }
      if (foundUnread) break;
    }
    if (targetChatId !== 0) {
      this.openRowStories(targetChatId);
    } else {
      this.getUIContext().getPromptAction().showToast({
        message: rs('story_list_empty', '该会话当前没有可查看的故事')
      });
    }
  };

  /** 圆环点击 → 打开故事查看器 (契约: TGEvent.OpenStories=318, 载荷 {chatId, storyId, isSelf};
   *  MainWindow 查看器代理在 NotificationCenter 注册 observe; 查看器内展示即 openStory
   *  已读上报, 本页不直调)。
   *  P1 收官 (第 8 波): 「查看全部」哨兵消费 — isMore 项 chatId 恒 0, MainWindow 318
   *  消费端对 chatId===0 静默忽略 (StoriesStore 哨兵契约), 直发必被丢弃; 点击改走
   *  StoriesStore 新回调通道 notifyViewAll() (R58, 本页 viewAllCb 注册消费, 将来全量
   *  列表页可并挂), 而非 post(OpenStories)。 */
  private openStories(item: StoriesRingItem): void {
    if (item.isMore === true) {
      StoriesStore.getInstance().notifyViewAll();
      return;
    }
    const payload: OpenStoriesPayload = {
      chatId: item.chatId,
      storyId: item.firstStoryId,
      isSelf: item.isSelf
    };
    NotificationCenter.getInstance().post(TGEvent.OpenStories, payload);
  }

  /** FIX-S4: 会话行头像故事环点击 → 打开该会话故事查看器。
   *  与 openStories 同契约 (318 事件, 消费方 = MainWindow 查看器代理, 单点打开):
   *  storyId 取首个未读 (全已读则最新一条, 与 StoriesStore.getRingItems 口径一致);
   *  行环仅在未读故事时渲染, 入口仍兜底 (故事已过期/删除 → 静默不打开)。 */
  private openRowStories(chatId: number): void {
    const src = StoriesStore.getInstance().getSource(chatId);
    if (src === undefined || src.storyInfos.length === 0) return;
    let first = 0;
    for (const info of src.storyInfos) {
      if (info.storyId > src.maxReadStoryId) {
        first = info.storyId;
        break;
      }
    }
    if (first === 0) {
      first = src.storyInfos[0].storyId;
    }
    const payload: OpenStoriesPayload = {
      chatId: chatId,
      storyId: first,
      isSelf: false
    };
    NotificationCenter.getInstance().post(TGEvent.OpenStories, payload);
  }

  /** R34 FIX-S2 → 318 事件消费已随契约 §3#3 (全屏 Cover 挂窗口根) 迁移至 MainWindow:
   *  本页只保留事件发布, 查看器条目构建/挂载/代际守卫均由 MainWindow 根 Stack 承接。
   *  原实现要点 (供承接方对齐): 缓存直开 (getStory 同步读) + ensureSource 无缓存兜底 +
   *  storyViewerSession 代际守卫防快速开合/切会话串台; 发布者标题/头像取横条项,
   *  未命中回退 Dialogs.getById 会话标题。 */

  /** R64-D1: 发布故事 Sheet 宿主 (原 storyPostBuilder 拆至 components/StoryPostSheet.ets;
   *  本页仅保留 Sheet 内容接线: 关闭/onDisappear 复位 showStoryPost; 承载选项经
   *  storyPostSheetOptions(() => { this.showStoryPost = false; }) 注入, 与原闭包同语义) */
  @Builder
  storyPostSheetBuilder() {
    StoryPostSheet({
      onClose: () => { this.showStoryPost = false; },
    })
  }

  /** R64-D1: 文件夹管理 Sheet 宿主 (原 folderManagerBuilder 拆至 components/StoryPostSheet.ets;
   *  本页仅保留 Sheet 内容接线: 关闭/onDisappear 复位 showFolderManager) */
  @Builder
  folderManagerSheetBuilder() {
    FolderManagerSheet({
      onClose: () => { this.showFolderManager = false; },
    })
  }

  // ==================== 会话多选 ====================

  /** 会话行 (置顶/其余/归档/文件夹四路共用; 保持原 LazyForEach 行渲染语义) */
  @Builder
  dialogRow(item: TGDialog) {
    ListItem() {
      TGDialogRow({
        dialog: item,
        isSelected: item.id === this.selectedId,
        inArchive: this.showArchived,
        // 静音会话灰角标 (模型 isMuted 由 TDLib mute_for>0 映射)
        isMuted: item.isMuted,
        // 视频头像 (懒加载路径; 触发下载)
        videoUri: this.videoUris.get(item.id) ?? '',
        // 多选参数透传
        selectMode: this.selectMode,
        checked: this.checkedIds.has(item.id),
        // H3 修复: 闭包捕获本次渲染的 item.id 快照 — TGDialogRow 复用/列表重排时
        // 行内 this.dialog 可能已换数据, 若回调仍透传行内 id 会打开错误会话
        // ("点第2个会话显示第1个会话消息"的直接机制, 蜂群 J50 H3)
        // P0 打开链 (契约 §4.2): 列表点击直调 UiStore.openChat 唯一入口 — generation 自增,
        // 重复点同一会话也生效; 不再上抛 onSelect (MainWindow.onSelectDialog 由链上另一
        // 文件收敛为 openChat + Dialogs.select, 列表高亮/中栏刷新随其桥接)
        onSelect: () => { this.openChatOnce(item.id, 'dialog-row'); },
        onAction: (action: TGDialogAction, chatId: number) => { this.handleAction(action, chatId); },
        onToggleSelect: (id: number) => { this.toggleSelect(id); },
        // FIX-S4: 行头像故事环点击 → 打开该会话故事查看器 (未读故事时行内渲染环并上抛)
        onStoryTap: (id: number) => { this.openRowStories(id); },
        // R54 F12: 文件拖放到会话行 → 直接发送到该会话 (内部会话行拖拽载荷已在行内过滤)
        onRowDrop: (event: DragEvent) => { this.handleRowDrop(event, item.id); },
        // R54 F11: 消息拖拽到会话行 → 转发到该会话 (目标 id 闭包快照, 同 onSelect H3 模式)
        onMessageDrop: (payload: MessageDragPayload) => { this.handleMessageDrop(payload, item.id); }
      })
      // 行级头像下载 (视频头像懒加载 + 静态头像, 滚动可见即触发; 原双 onAppear 后者覆盖前者, 合并)
      .onAppear(() => {
        this.ensureVideoAvatar(item);
        this.ensureAvatar(item);
      })
    }
  }

  /** 勾选切换 (点击会话行, 多选模式下) */
  private toggleSelect(chatId: number): void {
    const next = new Set<number>(this.checkedIds);
    if (next.has(chatId)) {
      next.delete(chatId);
    } else {
      next.add(chatId);
    }
    this.checkedIds = next;
    if (next.size === 0) {
      this.selectMode = false;
    }
  }

  /** 退出多选模式 */
  private exitSelectMode(): void {
    this.selectMode = false;
    this.checkedIds = new Set<number>();
  }

  /** 手机形态搜索入口 (13-2): 点击聚焦顶栏全局搜索框 (SearchOverlay)。
   *  经事件总线解耦 — HistoryPanel hashtag 点击同款先例 (HistoryPanel.ets:1560):
   *  MainWindow 订阅 TGEvent.OpenGlobalSearch → searchPrefill/searchFocusTick →
   *  TGSidebarHeader focusTick → SearchOverlay.onFocusTick 请求焦点并展开历史浮层;
   *  不跨 feature 引 SearchOverlay (R3 禁止 dialogs -> search) */
  private openGlobalSearch(): void {
    NotificationCenter.getInstance().post(TGEvent.OpenGlobalSearch, '');
  }

  /** 扫一扫入口 (R19 SCAN): 拉起系统默认扫码页 (ScanService 复用统一扫码服务,
   *  系统页自带相机预授权, 不新增权限申请) → 结果按 Telegram 链接语义分派。
   *  降级: 无相机设备/服务异常 → catch toast 一次, 不弹系统错误; 用户取消 → 静默 */
  private openScanner(): void {
    if (this.scanBusy) return;
    this.scanBusy = true;
    // getHostContext() (API 10+, 官方语义): 取组件所在 UIAbility 的宿主 Context;
    // UIAbility 场景即 UIAbilityContext — ScanService.startScan 需要该类型拉起系统扫码页
    const ctx: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;
    ScanService.getInstance().startScan(ctx).then((text: string) => {
      // 存活守卫: 扫码期间页面销毁不写状态/不调 UIContext (G04; R53 P2 补)
      if (this.disposed) return;
      this.scanBusy = false;
      if (text.length === 0) {
        return; // 用户取消扫码, 静默返回
      }
      this.dispatchScanResult(text, ctx);
    }).catch(() => {
      // 存活守卫: 同上, 销毁后跳过 toast
      if (this.disposed) return;
      this.scanBusy = false;
      this.getUIContext().getPromptAction().showToast({ message: rs('scan_unavailable', '扫码暂不可用') });
    });
  }

  /** 扫码结果分派 (R19 SCAN-路由接线点; 完整解析逻辑在 core/TGLinkRouter):
   *  - t.me/xxx、tg://resolve/join 等站内链接 → TGLinkRouter 应用内打开
   *    (解析失败 toast, 与消息内链接点击同语义 MessageRowContent.openBotUrl);
   *  - 非 Telegram 链接的普通文本 → 全局搜索预填 (MainWindow 订阅
   *    TGEvent.OpenGlobalSearch → searchPrefill → SearchOverlay 聚焦, 同 openGlobalSearch) */
  private dispatchScanResult(text: string, ctx: common.UIAbilityContext): void {
    if (TGLinkRouter.isTelegramLink(text)) {
      TGLinkRouter.open(text, ctx).then((handled: boolean) => {
        // 存活守卫: 路由在途页面销毁不调 UIContext toast (G04; R53 P2 补)
        if (this.disposed) return;
        if (!handled) {
          this.getUIContext().getPromptAction().showToast({ message: rs('open_chat_internal_failed', '无法在应用内打开该会话') });
        }
      }).catch(() => {
        // 路由解析失败静默 (不打断扫码流程)
      });
      return;
    }
    NotificationCenter.getInstance().post(TGEvent.OpenGlobalSearch, text);
  }

  /** 当前视图空态判定 (主列表/归档/文件夹各自判空, 防归档/文件夹视图误显"暂无会话";
   *  归档加载中不判空, 由 loading 态展示; 主列表首载/切号加载完成前不判空, 防"暂无会话"闪烁。
   *  口径与 pinned/rest 拆分一致 (拆分是全量的: 主列表空 ⟺ 置顶与其余均空)) */
  private isEmpty(): boolean {
    if (this.showArchived) {
      return !this.archivedLoading && Dialogs.getInstance().getArchivedList().length === 0;
    }
    if (this.folderId !== 0) {
      return Dialogs.getInstance().getFolderChats(this.folderId).length === 0;
    }
    return this.dialogs.length === 0 && Dialogs.getInstance().isLoaded();
  }

  /** 批量已读 (无确认弹窗; TDLib 调用在 DialogActions, 页面只负责 toast) */
  private async batchRead(): Promise<void> {
    const ok = await batchRead(Array.from(this.checkedIds));
    // 存活守卫 (R53 P2): 批量操作在途页面销毁 (1栏切会话) → 不写 @Local/不调 UIContext
    if (this.disposed) return;
    this.exitSelectMode();
    this.getUIContext().getPromptAction().showToast({
      message: this.rsPluralText('batch_read_count', ok, 'Marked ' + String(ok) + ' chats as read')
    });
  }

  /** 批量归档/取消归档 (TDLib 调用在 DialogActions, 页面只负责 toast) */
  private async batchArchive(archive: boolean): Promise<void> {
    const ok = await batchArchive(Array.from(this.checkedIds), archive);
    // 存活守卫 (R53 P2): 批量操作在途页面销毁 → 不写 @Local/不调 UIContext
    if (this.disposed) return;
    this.exitSelectMode();
    this.getUIContext().getPromptAction().showToast({
      // rsPlural 三级取词 (PCPlural.ets): ①plural 资源 ②_one/_other 后缀 key ③fallback;
      // batch_archived_count/batch_unarchived_count 已 base+en_US 成对, fallback 仅资源异常兜底,
      // 用与 en_US _other 值一致的英文兜底, 避免代码残留纯中文字面量
      message: this.rsPluralText(archive ? 'batch_archived_count' : 'batch_unarchived_count', ok,
        archive ? ('Archived ' + String(ok) + ' chats') : ('Unarchived ' + String(ok) + ' chats'))
    });
  }

  /** 批量静音 (48-8: 时长菜单 1h/8h/2天/永久/取消静音 → DialogActions.batchMute,
   *  仿单会话 showMuteOptions 语义; toast 用 plural key, 见 batchMuteAction 注释) */
  private batchMuteAction(): void {
    const opts: [string, number][] = [
      [rs('duration_1h', '1 小时'), 3600],
      [rs('duration_8h', '8 小时'), 28800],
      [rs('duration_2d', '2 天'), 172800],
      [rs('forever', '永久'), 2147483647],
      [rs('unmute', '取消静音'), 0],
    ];
    const buttons: promptAction.Button[] = [];
    for (const o of opts) {
      buttons.push({ text: o[0], color: ThemeManager.instance.colors.textPrimary });
    }
    const openBtns: [promptAction.Button, promptAction.Button?, promptAction.Button?, promptAction.Button?, promptAction.Button?, promptAction.Button?] = [
      buttons[0], buttons.length > 1 ? buttons[1] : undefined,
      buttons.length > 2 ? buttons[2] : undefined,
      buttons.length > 3 ? buttons[3] : undefined,
      buttons.length > 4 ? buttons[4] : undefined,
      buttons.length > 5 ? buttons[5] : undefined
    ];
    // showActionMenu (API 11+, 官方语义): 系统底部动作菜单, buttons 上限 6 项 (超限静默丢弃);
    // 选中经 success 回调返回 index; 点外取消无有效选择 → 静默 (catch 兜底)
    this.getUIContext().getPromptAction().showActionMenu({ title: rs('mute_duration_title', '静音时长'), buttons: openBtns }).then(async (sel: promptAction.ActionMenuSuccessResponse) => {
      if (sel.index < 0 || sel.index >= opts.length) return;
      const muted: boolean = opts[sel.index][1] > 0;
      const ok = await batchMute(Array.from(this.checkedIds), opts[sel.index][1]);
      // 存活守卫 (R53 P2): 批量操作在途页面销毁 → 不写 @Local/不调 UIContext
      if (this.disposed) return;
      this.exitSelectMode();
      this.getUIContext().getPromptAction().showToast({
        // rsPlural 三级取词 (PCPlural.ets): ①plural 资源 ②_one/_other 后缀 key ③fallback;
        // batch_muted_count/batch_unmuted_count 已 base+en_US 成对, fallback 仅资源异常兜底,
        // 用与 en_US _other 值一致的英文兜底, 避免代码残留纯中文字面量
        message: this.rsPluralText(muted ? 'batch_muted_count' : 'batch_unmuted_count', ok,
          muted ? ('Muted ' + String(ok) + ' chats') : ('Unmuted ' + String(ok) + ' chats'))
      });
    }).catch(() => {});
  }

  /** 批量删除 (确认弹窗在页面; 确认后 TDLib 删除在 DialogActions, 页面只负责 toast) */
  private batchDelete(): void {
    const count = this.checkedIds.size;
    this.getUIContext().getPromptAction().showDialog({
      title: rs('delete_chat_menu', '删除会话'),
      message: this.rsPluralText('delete_chats_confirm', count, 'Delete the selected ' + String(count) + ' chats?'),
      buttons: [
        { text: rs('cancel', '取消'), color: ThemeManager.instance.colors.textSecondary },
        { text: rs('delete', '删除'), color: ThemeManager.instance.colors.danger },
      ],
    }).then(async (res: promptAction.ShowDialogSuccessResponse) => {
      if (res.index !== 1) return;
      const ok = await batchDelete(Array.from(this.checkedIds));
      // 存活守卫 (R53 P2): 批量操作在途页面销毁 → 不写 @Local/不调 UIContext
      if (this.disposed) return;
      this.exitSelectMode();
      this.getUIContext().getPromptAction().showToast({
        message: this.rsPluralText('batch_deleted_count', ok, 'Deleted ' + String(ok) + ' chats')
      });
    }).catch(() => {});
  }

  build() {
    Stack() {
      List({ scroller: this.listScroller }) {
        // 多选模式 → 批量操作栏替代文件夹横条
        if (this.selectMode) {
          ListItem() {
            SelectModeBar({
              count: this.checkedIds.size,
              showArchived: this.showArchived,
              onExit: () => { this.exitSelectMode(); },
              onReadAll: () => { this.batchRead(); },
              onArchive: () => { this.batchArchive(!this.showArchived); },
              onMute: () => { this.batchMuteAction(); },
              onDelete: () => { this.batchDelete(); }
            })
          }
          .height(48)
        } else if (!this.showFolderBar) {
          // 文件夹横条 (齿轮固定在外不随横向滚动: 窄框时"管理文件夹"入口始终可见);
          // R55 T2-4: xl 宽屏 (LayoutController.showFolderBar) 隐藏 — 文件夹切换由 xl 侧边栏承接 (fix-15/32),
          // 防双入口冗余 (R55-L1); 槽 0 空置 (xl) 时 scrollToSelected 已按渲染条件折算
          ListItem() {
            TGFolderChipsBar({
              folderId: this.folderId,
              folderTabs: this.folderTabs,
              folderUnreads: this.folderUnreads,
              onSwitch: (id: number) => { this.switchFolder(id); },
              onManage: () => { this.showFolderManager = true; },
              // R63-B4: 发布故事入口自故事条大按钮移此 (chips 齿轮旁小圆钮)
              onPublish: () => { this.showStoryPost = true; },
              // R54 F12: 会话行拖入 chip → 移入文件夹 (含「全部」chip 移回主列表)
              onChatDropped: (chatId: number, folderId: number) => { this.handleChatDropped(chatId, folderId); }
            })
          }
        }

        // 顶部 Stories 圆环横条 (tdesktop 故事列表位置: 会话列表最顶; 仅主列表视图,
        // 多选/归档/文件夹视图隐藏; R63-B4: 发布入口移至 chips 栏齿轮旁 → 无故事数据时
        // 整条隐藏不再占位 (原 W7 恒显示仅为保发布入口, 入口已迁)
        if (!this.selectMode && !this.showArchived && this.folderId === 0 && this.storyItems.length > 0) {
          ListItem() {
            StoriesBar({
              storyItems: this.storyItems,
              onOpenStories: (item: StoriesRingItem) => { this.openStories(item); }
            })
          }
        }

        // 归档折叠条 (平常不可见: 列表顶部下拉手势拉出, 上滑自动收起, 见 build 底部
        // parallelGesture + onScrollIndex; 归档区展开时固定显示作返回入口)
        ListItem() {
          TGArchiveBar({
            showArchived: this.showArchived,
            archivedCount: this.archivedCount,
            archivedUnread: this.archivedUnread,
            onToggle: () => { this.toggleArchive(); },
            onReadAll: () => { this.readAllAction(); }
          })
        }
        // 高度动画: 平常 0 (完全隐藏) ↔ 下拉拉出 44; 归档区展开时固定可见作返回入口
        .height(this.showArchived || this.showArchiveBar ? 44 : 0)
        // V4 坑 #55: 高度 0 时禁止命中 (0 高 ListItem 仍可能抢点击/吞手势, 契约明列)
        .hitTestBehavior(this.showArchived || this.showArchiveBar ? HitTestMode.Default : HitTestMode.None)
        .clip(true)

        // V4 坑 #33/#34: 全部会话视图 → 单 List 单 LazyForEach (置顶/其余合并进 mainDs,
        // 置顶在前), 分区头为普通 ListItem — 双 ListItemGroup + 组内 LazyForEach 在无官方
        // header 时首帧组高可能按 0 算 → 两组叠层「一个会话两列/一次点两行」。
        // key=业务 id 终身稳定: 签名进 key → updateNewMessage 狂刷 sig → key 变 → 旧行未回收
        // 新行已插入 → 闪成双行 (内容刷新由 @Trace 字段依赖 + update 差分 onDataChange 承担,
        // 见 DialogsDataSource 头注释; 吸顶特性放弃 — 稳比双组叠层重要, 契约 §2.1 规则 4)。
        if (!this.showArchived && this.folderId === 0) {
          if (this.pinnedCount > 0) {
            ListItem() {
              SectionHeader({ title: rs('pinned_header', '置顶') })
            }
          }
          if (this.restCount > 0) {
            ListItem() {
              SectionHeader({ title: rs('all_chats_header', '全部会话') })
            }
          }
          LazyForEach(this.mainDs, (item: TGDialog) => {
            this.dialogRow(item)
          }, (item: TGDialog) => String(item.id))
        } else {
          LazyForEach(this.ds, (item: TGDialog) => {
            this.dialogRow(item)
          }, (item: TGDialog) => String(item.id))
        }
      }
      .width('100%')
      .height('100%')
      .scrollBar(BarState.Off)
      // V4: 单 List 无 ListItemGroup, StickyStyle.Header 吸顶不生效 — 分区头为普通
      // ListItem (吸顶放弃: 稳比双组叠层重要, 契约 §2.1 规则 4)
      .divider({ strokeWidth: 0.5, color: ThemeManager.instance.colors.divider, startMargin: 68 })
      // R54 F20: 动态 cachedCount — PC 分栏左栏 20 / 手机 1 栏 (compact) 8, 与
      // HistoryPanel 同一断点口径 (R52 16.1: compact ? 8 : 20);
      // R63-B3b: 宽屏 20→8 — 高预建行数放大 onDataReloaded 与 @ReusableV2 回收竞态
      // (真机节点级双行, 见 DialogsDataSource.MOVE_THEN_CHANGE_ENABLED 注释), 8 与
      // 手机侧已验证档位同值, 预建收益损失可忽略 (滚动白块兜底仍有)
      .cachedCount(8)
      // onReachEnd (API 8+, 官方语义): 滚动触底回调 (内容不足一屏不触发); 重复触发无虞 —
      // loadMore/loadMoreArchived 内部 loadingMore/到底标记短路 (Dialogs.ets:653/769)
      .onReachEnd(() => {
        // 归档视图触底 → 归档分页 (loadMoreArchived); 主列表视图 → loadMore;
        // 文件夹视图不触发 (loadMore 固定主列表, 文件夹缓存不增长、主列表后台无意义增长并轮询等待)
        if (this.showArchived) {
          Dialogs.getInstance().loadMoreArchived();
        } else if (this.folderId === 0) {
          Dialogs.getInstance().loadMore();
        }
      })
      // 会话列表滚动 FPS 量化 (同消息列表)
      .onScrollFrameBegin((offset: number) => {
        PerfMonitor.getInstance().begin('dialog-list-scroll');
        return { offsetRemain: offset };
      })
      .onScrollStop(() => {
        PerfMonitor.getInstance().end();
      })
      // 归档折叠条收起: 列表离开顶部 (上滑) 即隐藏 (tdesktop/Android 行为)
      .onScrollIndex((first: number, last: number) => {
        this.atListTop = first === 0;
        if (first > 0 && this.showArchiveBar && !this.showArchived) {
          // animateTo (API 9+, 官方语义): 闭包内状态变更按隐式动画呈现 (时长/曲线入参);
          // 滚动回调高频触发 → 条件守卫 (first>0 且条可见) 下才启动, 防动画堆积
          this.getUIContext().animateTo({ duration: DialogsPage.ARCHIVE_BAR_ANIM_MS, curve: Curve.EaseOut }, () => {
            this.showArchiveBar = false;
          });
        }
        // V4 坑 #36: 内容不足一屏 (Reach* 边界事件不触发) → 主动加载, 直到 noMore/内容溢出。
        // 判定近似: first==0 且 last(含缓存项/槽位, 偏大) >= 数据行数-1 → 可视覆盖全部内容。
        // loadMore/loadMoreArchived 内部 loadingMore/到底标记短路, 重复触发无害 (Dialogs.ets)。
        const total: number = (this.showArchived || this.folderId !== 0) ? this.ds.totalCount() : this.mainDs.totalCount();
        if (first === 0 && total > 0 && last >= total - 1) {
          if (this.showArchived) {
            Dialogs.getInstance().loadMoreArchived();
          } else if (this.folderId === 0) {
            Dialogs.getInstance().loadMore();
          }
        }
      })
      // 归档折叠条拉出: 列表在顶部时继续下拉 (并行手势, 不干扰列表滚动/弹簧回弹)
      .parallelGesture(
        // 下拉阈值 20→80: 顶部行微动/回弹不再误触展开归档条 (展开态全宽条吞掉该行点击)
        PanGesture({ direction: PanDirection.Down, distance: 80 })
          .onActionStart(() => {
            // 仅主列表视图 (folderId===0) 可下拉拉出归档条: 文件夹视图下拉不再误拉出归档条
            if (this.atListTop && !this.showArchived && !this.showArchiveBar && this.folderId === 0) {
              this.getUIContext().animateTo({ duration: DialogsPage.ARCHIVE_BAR_ANIM_MS, curve: Curve.EaseOut }, () => {
                this.showArchiveBar = true;
              });
            }
          })
      )

      // 手机形态搜索入口 (13-2): 会话列表右下浮动搜索按钮 → 聚焦顶栏全局搜索框
      // (post TGEvent.OpenGlobalSearch, MainWindow 订阅后焦点驱动 SearchOverlay);
      // 多选模式隐藏 (批量操作栏语义, 避免误触退出选择); 空态/加载态不隐藏 (搜索随时可用)
      // R59 P1-3: 补 compact 门控 — 原仅 !selectMode, PC 分栏 (compact=false) 也渲染,
      // 悬浮按钮压在会话行上 (视觉验证: 搜索钮压 TG【百事通】行, 扫一扫压 Groups 标签)
      if (this.compact && !this.selectMode) {
        Row() {
          SymbolGlyph(SYM_SEARCH)
            .fontSize(18)
            .fontColor([$r('app.color.pc_accent')])
        }
        .width(44)
        .height(44)
        .justifyContent(FlexAlign.Center)
        .borderRadius(22)
        .backgroundColor(this.searchHover ? $r('app.color.pc_hover') : $r('app.color.pc_header'))
        .shadow({ radius: 12, color: $r('app.color.pc_shadow'), offsetY: 3 })
        .onHover((h: boolean) => { this.searchHover = h; })
        .animation({ duration: 120, curve: Curve.EaseOut })
        // R6-8: 原 position({right,bottom}) Edges 键被丢弃 → 按钮落中央; markAnchor 右下贴角
        .position({ x: '100%', y: '100%' })
        .markAnchor({ x: '100%', y: '100%' })
        .offset({ x: -16, y: -16 })
        .zIndex(20)
        .onClick(() => { this.openGlobalSearch(); })
        .accessibilityText(rs('search_hint', '搜索'))
      }
      // 手机形态扫一扫入口 (R19 SCAN): 会话列表右上角浮动扫一扫按钮 → 系统默认扫码页
      // (ScanService 拉起, 相机预授权免权限申请); 与搜索按钮同款视觉/交互;
      // 多选模式隐藏 (同搜索按钮); 扫码结果按 Telegram 链接语义分派 (dispatchScanResult)
      // R59 P1-3: 同搜索按钮补 compact 门控 (PC 分栏不渲染, 防压 Groups 标签)
      if (this.compact && !this.selectMode) {
        Row() {
          SymbolGlyph(SYM_CAMERA)
            .fontSize(18)
            .fontColor([$r('app.color.pc_accent')])
        }
        .width(44)
        .height(44)
        .justifyContent(FlexAlign.Center)
        .borderRadius(22)
        .backgroundColor(this.scanHover ? $r('app.color.pc_hover') : $r('app.color.pc_header'))
        .shadow({ radius: 12, color: $r('app.color.pc_shadow'), offsetY: 3 })
        .onHover((h: boolean) => { this.scanHover = h; })
        .animation({ duration: 120, curve: Curve.EaseOut })
        // R6-8: 同上 — markAnchor 右上贴角
        .position({ x: '100%', y: 0 })
        .markAnchor({ x: '100%', y: 0 })
        .offset({ x: -16, y: 16 })
        .zIndex(20)
        .onClick(() => { this.openScanner(); })
        .accessibilityText(rs('scan_qr', '扫一扫'))
      }
      // 归档加载中: 显示 loading 而非空态 (防展开瞬间"没有归档会话"闪烁)
      if (this.showArchived && this.archivedLoading) {
        Column() {
          LoadingProgress()
            .width(40)
            .height(40)
            .color(ThemeManager.instance.colors.primary)
        }
        .width('100%')
        .height('100%')
        .justifyContent(FlexAlign.Center)
        // 全屏覆盖层不参与命中测试: 加载中不吞掉归档条/文件夹 chips 的点击 (覆盖层本身无交互)
        .hitTestBehavior(HitTestMode.None)
      } else if (this.isEmpty()) {
        // 空状态 (按当前视图判空: 归档看归档列表, 文件夹看文件夹缓存)
        TGEmptyState({
          emoji: this.showArchived ? '🗃️' : '💬',
          title: this.showArchived ? rs('no_archived_chats', '没有归档会话') : rs('no_chats', '暂无会话'),
          subtitle: rs('no_chats_hint', '点击右上角 ✏️ 发起新会话'),
        })
        // 空态容器全宽且渲染于列表之上: 自身不参与命中测试, 不挡 TGArchiveBar/TGFolderChipsBar 点击
        .hitTestBehavior(HitTestMode.None)
      }
      // 文件夹管理 Sheet 挂载锚点 (零尺寸占位): 弹层为窗口级面板, 锚点尺寸不影响弹层
      // (TGSendMenu 同款范式)。不能复用根 Stack 的 bindSheet — 通用属性单槽语义下同节点
      // 二次 bindSheet 后者覆盖前者, 会顶掉上方 storyPost 发布故事面板, 故以独立锚点承载
      Column()
        .width(0)
        .height(0)
        .bindSheet($$this.showFolderManager, this.folderManagerSheetBuilder, folderManagerSheetOptions(() => { this.showFolderManager = false; }))
    }
    .width('100%')
    .height('100%')
    // R12 收口 (契约 §3#3 / 坑#7): 全屏故事查看器不再挂本页根 — 本页根是左栏根
    // (PC 分栏仅 280vp, 非窗口根在全屏窗口下 Cover 不显示), 已改由 MainWindow 根 Stack
    // 承接: 本页 openStories/openRowStories 仅发布 TGEvent.OpenStories=318 作通知,
    // MainWindow 订阅后构建 StoryViewItem 并经 bindContentCover 挂窗口根
    // (消费链迁移为依赖改动, 见报告; 改 bindSheet 违反 §2.1.A 故事禁 Sheet)
    // R14 收口 (34-9): 发布故事半屏面板 (storiesBar "+" 项驱动)
    // bindSheet (API 10+, 官方语义): 半屏面板; 手机固定高 420 (showClose 右上关闭钮,
    // dragBar 拖拽条下滑关闭), 平板/2in1 经 storyPostSheetOptions 走 CENTER 居中固定宽 (契约 §2.1.A);
    // 坑 #12: 关闭 (下滑/关闭钮/遮罩) 复位开关, 二次打开无残留
    .bindSheet($$this.showStoryPost, this.storyPostSheetBuilder, storyPostSheetOptions(() => { this.showStoryPost = false; }))
    // 文件夹管理 Sheet 不挂本根: 同节点二次 bindSheet 会覆盖 storyPost (通用属性单槽语义),
    // 已由根 Stack 内零尺寸锚点节点承载 (见 build 内 folderManager 锚点注释)
  }
}

/**
 * 返回栈唯一决策器 BackDispatcher (契约 docs/HARMONYOS-LINK-REFACTOR.md §2.1, P0)。
 * 第 2 波 R1 下沉: 自 features/mainwindow/.../MainWindowBackNav.ets 迁入 commons/core
 * (纯逻辑, 仅依赖 core 内部符号: UiStore/Dialogs/History; R64-V3 去直连: 媒体查看器
 * 状态/关闭改经 query/exec 钩子 — viewerOpen 查询 + 'closeViewer' 动作, 不再直连
 * @tgoh/video MediaViewerSession 单例, 见 BackStateSnapshot.viewerOpen);
 * features/mainwindow 桶经 MainWindowBackNav.ets re-export 保持 '@tgoh/mainwindow' 引用兼容
 * (entry/Index.ets、EntryAbility 现消费方), 新消费方 (HistoryPanel 等) 直引 '@tgoh/core'。
 *
 * v3 目标态 (替代 v2 的 MainWindow.backCb/onEscape 双决策 + BackRequested 总线协商):
 *   系统返回 / 侧滑 / 顶栏 ← / 左缘右滑 / Esc —— 三条入口同一函数 BackDispatcher.handle()。
 *   Index.onBackPress → handle() → true = 已消费 (应用不退); false = 放行 (调用方双击退出逻辑)。
 *   EntryAbility.onBackPressed 同调 handle() (双入口防漏); 双击退出 (2s, 首次提示 toast) 由
 *   EntryAbility 现有逻辑执行 — Dispatcher 纯逻辑无 UI, 层 10 只负责「放行」。
 *
 * 分层 (高 → 低, 一次只关一层):
 *   0. 系统 Sheet/Cover 显示中 → 放行给系统 (return true 但动作=letSystem, 仅系统入口;
 *      框架自行消费返回键关闭 bindSheet/bindContentCover, onBackPress 通常不会到达 —
 *      本层防御「模态状态机在但画面缺失」的挂载异常形态, 见契约 §2.1 缺陷 #4;
 *      WebApp 为条件渲染非系统 Cover, 不属本层 — 系统返回必须落到第 5 层, 见闭环表 #4)
 *   1. 锁屏 → consume (不动作)
 *   2. 通话全屏 → 挂断 (执行侧可加确认; 旧实现直接挂断+toast, 本层不强制)
 *   3. 媒体查看器 (真源 MediaViewerSession.isOpen → 经快照 viewerOpen, 窗口根 Cover) → closeViewer
 *   4. 故事 Cover (MainWindow.showStoryViewer) → 关故事
 *   5. WebApp (Web 可后退 → web.goBack; 否则 → 关面板)
 *   6. 当前 Sheet (设置子页/附件/表情/转发/modalPage 页等, 各面板查询函数) → 关 Sheet
 *   7. 聊天内浮层 (真源 HistoryPanel.isAnyChatOverlayOpen + 手机详情覆盖层) → 关一层
 *   8. 手机 1 栏 + viewMode=chat → 只改 viewMode='dialogs' (禁止 closeChat, v2 铁律)
 *   9. 多栏 + 有选中 → UiStore.closeChat + Dialogs.select(0); 多栏无选中 → consume (F8)
 *  10. 其余 (1 栏列表页等无层态) → 放行 (调用方双击退出, 2s 现有逻辑)
 *
 * 铁律:
 *   - 分层输入全部是查询函数 (MainWindow 注册的 query 快照, 真源查询); 禁止读粘滞布尔
 *     (chatFloaterOpen / settingsSubPanelOpen / viewerPath.length 已废, 见契约 §2.1 强制规则)。
 *     query 禁止执行动作 (副作用) — 动作一律经 exec 执行 (第 2 波 R1: WebApp 第 5 层查询
 *     改纯 isWebAppOpen(), 动作落回 exec('webBack')→webAppBack(), 见 MainWindow.backQuery)。
 *   - 栏态只信 LayoutController.showLeft 与 viewMode, 不信 deviceType。
 *   - 本文件不新增 observe(BackRequested) 订阅; 旧订阅者 (MainWindow/HistoryPanel/
 *     SettingsPanel/LoginScreen backCb) 由各自波次改为调用本 Dispatcher 或被其查询。
 *   - 纯逻辑无 UI: 需触碰 UI 状态的动作经 MainWindow 注册的 exec 钩子执行
 *     (即 execBackAction — 只执行 Dispatcher 产出的动作); 层 3 (R64-V3 去直连:
 *     viewerOpen 查询 + 'closeViewer' 动作, 不再直读 @tgoh/video MediaViewerSession) /
 *     层 9 直接调 core 单例。
 *
 * 接线:
 *   - MainWindow.aboutToAppear: BackDispatcher.register({ query, exec });
 *     aboutToDisappear: BackDispatcher.unregister()。
 *   - 顶栏 ← / 左缘右滑 / Esc: BackDispatcher.handle('inapp') — 跳过层 0 主动关层
 *     (Esc 与 ← 不触发框架弹层收起); 系统返回两入口 (Index/EntryAbility): handle() 默认
 *     'system', 层 0 生效。
 */
import { UiStore } from '../state/UiStore';
import { Dialogs } from '../data/Dialogs';
import { History } from '../data/History';

export type BackAction = 'none' | 'consume' | 'closeModal' | 'closeInfoOverlay' | 'exitChat'
  | 'hangupCall' | 'clearSelection' | 'backRequested'
  | 'closeStories' | 'closeViewer' | 'webBack' | 'closeWebApp' | 'closeSheet' | 'closeChatOverlay'
  | 'closeArchive';

/** 返回入口类型: 'system'=系统返回/侧滑 (层 0 生效); 'inapp'=顶栏 ← / 左缘右滑 / Esc (主动关层) */
export type BackEntry = 'system' | 'inapp';

/** 返回分层输入快照 (MainWindow 注册的查询函数返回值; 全部为真源查询, 禁止粘滞布尔) */
export interface BackStateSnapshot {
  /** L1: 锁屏遮挡层显示中 (MainWindow.lockNeeded) */
  locked: boolean;
  /** L2: 通话全屏覆盖层显示中 (MainWindow.showCall) */
  callOpen: boolean;
  /** L3: 媒体查看器 Cover 打开 (R64-V3 去直连: MainWindow 从 @tgoh/video MediaViewerSession
   *  真源取 isOpen 报入快照; Dispatcher 不再直连查看器单例) */
  viewerOpen: boolean;
  /** L4: 故事 Cover 显示中 (MainWindow.showStoryViewer) */
  storyViewerOpen: boolean;
  /** L5: WebApp 面板打开 (WebAppPanel 查询函数 isWebAppOpen; 条件渲染非系统 Cover) */
  webAppOpen: boolean;
  /** L5: Web 历史可后退 (BackButton 语义)。注: WebAppPanel.handleBack 内部已按
   *  BackButton/backward/closePanel 三路合一决策, 本字段现为「WebApp 已打开」纯查询 —
   *  动作一律经 exec('webBack') 执行, 查询侧禁止副作用 (第 2 波 R1) */
  webAppCanGoBack: boolean;
  /** L6: 任一 Sheet/模态需主动关闭 — modalPage!=='' / 设置子页 / 附件 / 表情 / 转发…各面板查询函数 */
  sheetOpen: boolean;
  /** L7: 聊天内浮层 — 真源 HistoryPanel.isAnyChatOverlayOpen(); 接线时并入手机详情覆盖层 showInfoOverlay */
  chatOverlayOpen: boolean;
  /** L7.5 (V4): 归档视图打开 — 真源 DialogsScreen.hasArchiveViewOpen() (showArchived 查询) */
  archiveOpen: boolean;
  /** L8/L9: 左栏是否显示 — 只信 LayoutController.showLeft (不信 deviceType) */
  showLeft: boolean;
  /** L8: 1 栏视图 ('dialogs' | 'chat', MainWindow.viewMode) */
  viewMode: string;
  /** L0: 框架管理的系统弹层显示中 (bindSheet 类, 框架自行消费返回键; 不含自绘 PCOverlay/聊天内浮层) */
  systemSheetOpen: boolean;
}

/** MainWindow 注册的查询/执行钩子 (aboutToAppear 注册 / aboutToDisappear 注销)。
 *  函数属性语法 (非方法语法): ArkTS 对象字面量只能对应「显式声明的类/接口」,
 *  方法式声明 (query(): X) 不被字面量匹配, 必须写成属性式 (query: () => X)。 */
export interface BackDispatcherHooks {
  /** 返回分层输入快照 (真源查询, 禁止副作用) */
  query: () => BackStateSnapshot;
  /** 执行 Dispatcher 产出的动作 (即 MainWindow.execBackAction — 只执行不决策) */
  exec: (action: BackAction) => void;
}

/**
 * 返回栈唯一决策器 (契约 §2.1) — 纯逻辑无 UI, 静态/单例双形态:
 *   BackDispatcher.handle()         静态便捷入口 (Index/EntryAbility 已按此引用)
 *   BackDispatcher.getInstance()    单例 (MainWindow 接线 register/unregister 用)
 */
export class BackDispatcher {
  private static instance: BackDispatcher | null = null;
  private hooks: BackDispatcherHooks | null = null;

  static getInstance(): BackDispatcher {
    if (BackDispatcher.instance === null) {
      BackDispatcher.instance = new BackDispatcher();
    }
    return BackDispatcher.instance;
  }

  /** 静态便捷入口: 与实例 handle 同义 (Index.onBackPress / EntryAbility.onBackPressed 引用) */
  static handle(entry: BackEntry = 'system'): boolean {
    return BackDispatcher.getInstance().handle(entry);
  }

  /** 静态接线便捷入口 (MainWindow.aboutToAppear 用) */
  static register(hooks: BackDispatcherHooks): void {
    BackDispatcher.getInstance().register(hooks);
  }

  /** 静态退订便捷入口 (MainWindow.aboutToDisappear 用) */
  static unregister(): void {
    BackDispatcher.getInstance().unregister();
  }

  /** MainWindow 接线: 注册查询/执行钩子 */
  register(hooks: BackDispatcherHooks): void {
    this.hooks = hooks;
  }

  unregister(): void {
    this.hooks = null;
  }

  /**
   * 唯一返回入口 (契约 §2.1) — 同步分层决策, 一次只关最上层。
   * @param entry 'system'=系统返回/侧滑 (层 0 生效); 'inapp'=顶栏 ← / 左缘右滑 / Esc (主动关层)
   * @returns true = 已消费 (应用不退); false = 未消费 (调用方走双击退出, 2s 现有逻辑)
   */
  handle(entry: BackEntry = 'system'): boolean {
    const h = this.hooks;
    if (h === null) {
      // 未接线 (登录页/启动屏等无 MainWindow 场景): 无层可查 → 放行, 调用方双击退出兜底
      return false;
    }
    const s = h.query();

    // L0: 系统 Sheet/Cover 显示中 → 放行给系统 (return true 但动作=letSystem, 不 exec)。
    // bindSheet/bindContentCover 自行消费返回键, onBackPress 通常不会到达; 本层防御挂载
    // 异常形态 (模态状态机在但画面缺失): 消费返回让框架完成弹层收起, 应用不退。
    // 仅系统入口生效 — in-app 入口 (Esc/←/左缘) 不触发框架弹层收起, 必须主动关层 (L3-L6)。
    // WebApp 不属本层: 条件渲染非系统 Cover, 框架不会代收返回键 — 系统返回必须落到
    // 第 5 层经 webAppBack() 执行动作, 否则返回被本层空消费 (闭环表 #4)。
    if (entry === 'system'
      && (s.viewerOpen || s.storyViewerOpen || s.systemSheetOpen)) {
      return true;
    }

    // L1: 锁屏 → consume (不动作; 解锁后恢复双击退出语义)
    if (s.locked) {
      return true;
    }

    // L2: 通话全屏 → 挂断 (执行侧可弹确认; 旧实现直接挂断+toast, 本层不强制)
    if (s.callOpen) {
      h.exec('hangupCall');
      return true;
    }

    // L3: 媒体查看器 (窗口根 Cover, 真源 viewerOpen 快照) → closeViewer
    // (R64-V3 去直连: 动作经 exec 由 MainWindow 执行 MediaViewerSession.close())
    if (s.viewerOpen) {
      h.exec('closeViewer');
      return true;
    }

    // L4: 故事 Cover → 关故事
    if (s.storyViewerOpen) {
      h.exec('closeStories');
      return true;
    }

    // L5: WebApp → 可后退则 web.goBack, 否则关面板 (动作合一在 exec('webBack')→webAppBack,
    // 面板内部完成 BackButton/backward/closePanel 三路决策; 查询侧只判开闭)
    if (s.webAppOpen) {
      if (s.webAppCanGoBack) {
        h.exec('webBack');
      } else {
        h.exec('closeWebApp');
      }
      return true;
    }

    // L6: 当前 Sheet (设置子页/附件/表情/转发/modalPage 页…各面板查询函数) → 关 Sheet
    if (s.sheetOpen) {
      h.exec('closeSheet');
      return true;
    }

    // L7: 聊天内浮层 (多选/菜单/资料/反应列表 + 手机详情覆盖层) → 关一层
    if (s.chatOverlayOpen) {
      h.exec('closeChatOverlay');
      return true;
    }

    // L7.5 (V4 契约 2.3 规则 7): 归档视图打开 → 关归档回主列表 (系统返回/左缘右滑在归档
    // 视图同样关归档, 不关整个会话列; 查询 DialogsScreen.hasArchiveViewOpen 真源快照)
    if (s.archiveOpen) {
      h.exec('closeArchive');
      return true;
    }

    // L8: 手机 1 栏 + viewMode=chat → 只改 viewMode='dialogs' (禁止 closeChat —
    // v2 铁律: 返回列表保留选中会话, 再点同会话重开; 关闭会话走 L9 UiStore.closeChat)
    if (!s.showLeft && s.viewMode === 'chat') {
      h.exec('exitChat');
      return true;
    }

    // L9: 多栏 → 有选中则清真源清选中 (UiStore.closeChat + Dialogs.select(0) + History.close,
    // 与旧 execBackAction 'clearSelection' 对齐); 无选中 → 消费不动作 (F8: 防落系统双击退出)
    if (s.showLeft) {
      if (Dialogs.getInstance().getSelectedId() !== 0 || History.getInstance().getDialogId() !== 0) {
        UiStore.getInstance().closeChat();
        Dialogs.getInstance().select(0);
        History.getInstance().close();
      }
      return true;
    }

    // L10: 其余 (1 栏列表页等无层态) → 放行 — 调用方 (EntryAbility) 双击退出逻辑:
    // 首次提示 toast, 2s 内第二次才真正退出 (现有逻辑, 本层不复制)
    return false;
  }
}

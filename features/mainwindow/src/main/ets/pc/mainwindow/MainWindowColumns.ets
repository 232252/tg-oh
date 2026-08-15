import { Dialogs, rs, TGDialog, NotificationCenter, TGEvent, UiStore, TGFolderTab } from '@tgoh/core';
import { TGDivider, ThemeManager } from '@tgoh/uicomponents';
import { ColumnLayoutState, ColumnWidthController, LEFT_DEFAULT, EXT_W, INFO_W } from './WindowLayout';
import { LayoutController } from './LayoutController';
import { FolderSideBar } from './FolderSideBar';
import { ChatColumn } from './MainWindowChatColumn';
import { LeftColumn } from './MainWindowLeftColumn';
import { InfoColumn } from './MainWindowInfoColumn';
import { RightColumn } from './MainWindowRightColumn';
import { BottomDock } from './MainWindowBottomDock';

/** T2-4 (pc-gap-implementation-plan 二梯队): 文件夹侧边栏 xl 断点 — 窗口宽 ≥1200vp 时
 *  左侧预留文件夹侧边栏 (对齐 tdesktop Adaptive::WindowLayout xl 档); <1200 窄断点维持
 *  TGFolderChipsBar 横条。断点判定已收敛进 LayoutController.recompute (layoutCtrl.showFolderBar,
 *  与列显隐同一单一真源, 页面不再直读窗口宽/魔数 — 契约 §2.1.B; 阈值常量见 WindowLayout) */


/**
 * 主窗口分栏布局 (从 MainWindow build 分栏区 + 各栏 Builder 拆出):
 * 1栏(手机) 会话列表↔消息全屏+dock / 2栏 / 3栏 / 4栏 内联分栏 + 各列可拖拽分隔条。
 * 布局状态 (列宽/显隐/视图模式等) 由 MainWindow 持有, 经 @Param 下发;
 * 列布局读取单一真源 LayoutController (@ObservedV2 @Trace: MainWindow 在布局输入变更处 recompute,
 * 本组件经 @Param 引用传递读同源 — 不再本地重复计算 computeColumnLayout, 消除父/子双真源
 * 跨帧不一致, L1; @Trace 属性变更自动刷新本组件, 见 layoutCtrl 字段注释);
 * 业务动作 (选会话/开浮层/聊天操作/拖放等) 经回调上抛; 本组件不读写页面状态。
 * 副标题/正在输入 本地响应式计算 (读 Dialogs 单例, 与父组件 onChangeCb 同扇出自刷)。
 * 各栏已组件化 (ChatColumn/LeftColumn/InfoColumn/RightColumn/BottomDock — V2 @ComponentV2,
 * 值字段 @Param 简单类型/引用直传, 回调普通成员)。注: 原文件级 @Builder 传 class 实例属按值传递,
 * 状态变量改变不引起 @Builder 内 UI 刷新 (官方 arkts-builder.md:119/210), 为"点会话中栏
 * 不刷新"历史根因; 组件化后状态链为 V2 @Param/@Local, 不再有按值传递的刷新缺陷
 * (列布局控制器经 @Param 读 @ObservedV2 @Trace 同源, 见 layoutCtrl)。
 */
@ComponentV2
export struct MainWindowColumns {
  // ===== 布局状态 (MainWindow @Local 下发) =====
  /** 列布局单一真源 (@ObservedV2 @Trace LayoutController: MainWindow recompute 原子赋值,
   *  本组件经 @Param 按引用读同源 — V2 @Param 引用传递 @ObservedV2 实例, build 内访问
   *  @Trace 字段即建立渲染依赖, 属性变更自动刷新本组件, 免深拷贝 (对应 V1 @ObjectLink
   *  "依赖数据源组件刷新"语义, 见 ArkTS 状态管理 V2 官方约定)。
   *  约束: 实例自创建后不整体替换 (父组件仅 recompute 改属性) — 现状已满足。 */
  @Param @Require layoutCtrl: LayoutController;
  /** 窗口宽度兜底 (S2 修复: fresh install 无 pc_*_ratio 时窗口缩放也能驱动本组件重渲染 → 重读 layoutCtrl;
   *  MainWindow.onAreaChange → applyWindowWidth 链路实时更新) */
  @Param windowWidth: number = 1280;
  @Param viewMode: string = 'dialogs';   // 1栏时: 'dialogs' | 'chat'
  // P0 打开链 (契约 §4.2): 当前会话不自存第二份 — 唯一真源 UiStore.selectedChatId,
  // 本组件 build 内直读 (见 currentChatId)。
  @Param leftWidth: number = LEFT_DEFAULT;
  @Param extWidth: number = EXT_W;
  @Param infoWidth: number = INFO_W;
  @Param infoVisible: boolean = true;    // 3栏详情列 (中栏右上角可收起)
  @Param rightVisible: boolean = true;   // 4栏扩展列 (可收起)
  @Param totalUnread: number = 0;        // 手机 dock 💬 未读角标总数
  /** 分隔条拖拽中 (L4: 拖拽期间禁用列显隐过渡, 防动画与拖拽冲突; onDrag 续期, 停止后自动复位) */
  @Local dragging: boolean = false;
  // ===== 各栏展示数据 (MainWindow @Local 下发) =====
  @Param selectedTitle: string = '';
  /** 副标题/正在输入刷新哨兵 (MainWindow.onChangeCb 每次 fanout 自增; @Local 同值
   *  (仅 typing/在线等变化) 不触发本组件重算, tick 变化强制重渲染后 subtitleText/isTyping
   *  重新自读 Dialogs 单例, 作为新 subtitle @Param 下发中栏) */
  @Param subtitleTick: number = 0;
  /** 聊天顶栏语音通话按钮显隐 (私聊且对方非机器人, 由 MainWindow.refreshHeaderCall 判定) */
  @Param headerCall: boolean = false;
  /** 聊天顶栏语音聊天按钮显隐 (R15-37g: 群/频道且 通话进行中 或 我可管理视频通话) */
  @Param headerVoiceChat: boolean = false;
  /** 收藏夹会话顶栏「子区」按钮显隐 (FIX-24b, MainWindow.refreshSavedTopicsVisible 判定) */
  @Param showSavedTopics: boolean = false;
  @Param searchFocusTick: number = 0;    // Ctrl+K 聚焦全局搜索 (值变化触发)
  @Param searchPrefill: string = '';     // 全局搜索预填词 (hashtag 点击驱动)
  @Param connState: string = 'ready';    // 连接状态 ('empty'/'connecting'/'updating'/'ready'/'waiting')
  @Param proxyActive: boolean = false;
  /** 文件拖放进入消息区高亮 (PC 端拖拽发送) */
  @Param dragOver: boolean = false;
  // ===== 文件夹侧边栏状态 (T2-4: xl 断点 ≥1200vp 渲染 FolderSideBar 竖栏; 数据同源 Dialogs 单例) =====
  /** 文件夹列表 (TDLib chatFolderInfo; loadFolders 缓存 + 10s 冷却, 引用整体替换才触发刷新 —
   *  与 DialogsScreen.folderTabs 同款短路; 切号后 dispose 清空缓存, 重注册链路见 switchAccountCb)。
   *  类型模型由 Dialogs.getFolderTabs 映射 (契约 §4.3: 原始 TDLib JSON 不进 UI 列表)。
   *  列表/未读的展示由 FolderSideBar 自订阅计算, 本列表仅作 folderIndexValue 的 id→事件 index 映射源 */
  @Local folderTabs: TGFolderTab[] = [];
  /** 侧边栏选中文件夹 id (0=全部; FolderSideBar 条目点击经 onSelect → FolderSwitchRequested 事件
   *  驱动 DialogsScreen.switchFolder, 单向联动 — 横条/键盘切换不回传本侧边栏高亮, 共享选中态留后续轮) */
  @Local folderBarId: number = 0;
  /** 组件存活守卫 (G04 审计 P1 同款): 销毁后异步回调不得写 @Local/@Param */
  private disposed: boolean = false;
  // ===== 列宽控制器 (MainWindow.aboutToAppear 创建, 拖拽分隔条用) =====
  @Param leftCtrl: ColumnWidthController | null = null;
  @Param infoCtrl: ColumnWidthController | null = null;
  @Param extCtrl: ColumnWidthController | null = null;
  // ===== 业务回调 (MainWindow 实现, 上抛事件) =====
  @Param onSelect: (id: number) => void = () => {};
  @Param onSettings: () => void = () => {};
  @Param onSaved: () => void = () => {};
  @Param onNewChat: () => void = () => {};
  @Param onContacts: () => void = () => {};
  @Param onOpenArchive: () => void = () => {};
  @Param onOpenProxy: () => void = () => {};
  @Param onRetryConnection: () => void = () => {};
  @Param onTitleClick: () => void = () => {};
  @Param onOpenChatSearch: () => void = () => {};
  @Param onStartHeaderCall: () => void = () => {};
  /** 顶栏通话按钮右键菜单「视频通话」(R27 L11d: MainWindow startHeaderCall(true)) */
  @Param onCallVideo: () => void = () => {};
  /** 顶栏语音聊天按钮 → 打开群通话面板 (R15-37g; MainWindow 经 TGEvent.OpenGroupCall 分发) */
  @Param onOpenVoiceChat: () => void = () => {};
  /** 收藏夹会话顶栏子区按钮 → 打开子区列表面板 (FIX-24b) */
  @Param onOpenSavedTopics: () => void = () => {};
  @Param onMenuMute: (seconds: number) => void = () => {};
  @Param onMenuPin: () => void = () => {};
  @Param onMenuClear: () => void = () => {};
  @Param onMenuDelete: () => void = () => {};
  /** 顶栏 ⋯ 菜单: 标为已读/未读 (MainWindow → ChatActions.toggleMarkUnread) */
  @Param onMenuUnread: () => void = () => {};
  @Param onInfoCollapse: () => void = () => {};
  @Param onExtCollapse: () => void = () => {};
  @Param onInfoClose: () => void = () => {};
  @Param onInfoOpenSharedMedia: () => void = () => {};
  @Param onExtClose: () => void = () => {};
  @Param onDockChats: () => void = () => {};
  /** 文件拖放 (解析+发送; MainWindow → FileDropHelper) */
  @Param onDropFile: (event: DragEvent) => void = () => {};
  /** 拖拽进入/离开消息区 (拖放高亮开关) */
  @Param onDragOver: (over: boolean) => void = () => {};
  /** 窗口宽度变化 (onAreaChange → MainWindow.applyWindowWidth) */
  @Param onAreaWidth: (w: number) => void = () => {};

  /** P0 打开链 (契约 §4.2): 当前会话唯一真源 — 直读 UiStore.selectedChatId (@Trace,
   *  build 内访问即建立渲染依赖, UiStore.openChat 后本组件自动重渲染, 无需父级中转);
   *  本组件不自存第二份 (MainWindow 已收敛直调 UiStore, 旧 @Param chatId 传参已移除)。
   *  值经 currentChatId() 直读同源; ChatColumn 渲染真源同样是 UiStore.selectedChatId,
   *  本组件已停止向其传 chatId (其 @Param chatId 零消费, 字段删除见 MainWindowChatColumn.ets)。 */
  private currentChatId(): number {
    return UiStore.getInstance().selectedChatId;
  }

  /** 连续缩放: 列布局读取 (单一真源 LayoutController — MainWindow 在布局输入变更处 recompute,
   *  本组件经 @Param 读同源, 不再本地重复计算 computeColumnLayout, 消除跨帧双真源竞态 L1)。
   *  宽度不足时先收扩展列, 再收详情列, 最后收侧边栏 (回到手机模式)。 */
  private colState(): ColumnLayoutState {
    const l = this.layoutCtrl;
    return {
      showLeft: l.showLeft, showInfo: l.showInfo, showExt: l.showExt,
      widthOkInfo: l.widthOkInfo, widthOkExt: l.widthOkExt, colCount: l.mode as number
    };
  }

  /** 分隔条拖拽活动 (L4: 拖拽期间禁用列显隐过渡, 防动画与拖拽冲突;
   *  onDrag 续期, 停止 500ms 后自动复位过渡) */
  private dragClearTimer: number = 0;

  private noteDragActivity(): void {
    this.dragging = true;
    if (this.dragClearTimer !== 0) {
      clearTimeout(this.dragClearTimer);
    }
    this.dragClearTimer = setTimeout(() => {
      this.dragClearTimer = 0;
      this.dragging = false;
    }, 500) as number;
  }

  /** T2-4: Dialogs 数据刷新回调 (onChanged 每次 notify; 文件夹推送 updateChatFolders 到达/
   *  未读变化均触发; 存活守卫防写已卸载组件状态) */
  private dialogsCb: (list: TGDialog[]) => void = (_list: TGDialog[]) => {
    if (this.disposed) return;
    this.refreshFolderTabs();
  };

  /** T2-4: 切号重注册 (R61 起 Dialogs.dispose 保留 listeners — 订阅持久跨账号, 监听器为
   *  Set, 重复 add 无害 (见 Dialogs.ets dispose 头注释); 本回调真正职责 = 复位文件夹侧边栏
   *  选中 (folderBarId) + 重读新账号文件夹数据; MainWindow Ready→Ready 切号不重建本组件,
   *  事件由 AccountManager.switchTo 末尾 post (dispose 之后), 本回调不会被再次清掉) */
  private switchAccountCb: (index: Object) => void = () => {
    if (this.disposed) return;
    Dialogs.getInstance().onChanged(this.dialogsCb);
    this.folderBarId = 0;
    this.refreshFolderTabs();
  };

  aboutToAppear(): void {
    // T2-4: 文件夹侧边栏数据源接线 (缓存短路读 + 订阅 Dialogs 刷新 + 切号重注册)
    Dialogs.getInstance().onChanged(this.dialogsCb);
    this.refreshFolderTabs();
    NotificationCenter.getInstance().observe(TGEvent.SwitchAccount, this.switchAccountCb);
  }

  aboutToDisappear(): void {
    if (this.dragClearTimer !== 0) {
      clearTimeout(this.dragClearTimer);
      this.dragClearTimer = 0;
    }
    // T2-4: 退订 (与 aboutToAppear 配对, 防泄漏)
    this.disposed = true;
    Dialogs.getInstance().removeListener(this.dialogsCb);
    NotificationCenter.getInstance().remove(TGEvent.SwitchAccount, this.switchAccountCb);
  }

  /** 列显隐过渡 (L4: if 硬切 → OPACITY+scale 动画; 拖拽期间返回无动画的纯 OPACITY) */
  private columnTransition(): TransitionEffect {
    if (this.dragging) {
      return TransitionEffect.OPACITY;
    }
    return TransitionEffect.OPACITY
      .animation({ duration: 160, curve: Curve.EaseOut })
      .combine(TransitionEffect.scale({ x: 0.98, y: 0.98 }).animation({ duration: 160, curve: Curve.EaseOut }));
  }

  /** 副标题: typing > 在线 > 成员数 > 最后消息 (每次 build 重读 Dialogs 单例, 见 subtitleTick) */
  private subtitleText(): string {
    const d = Dialogs.getInstance().getSelected();
    if (!d) return '';
    if (d.typingUsers.length > 0) {
      if (d.isGroup) {
        const first = d.typingUsers[0];
        if (d.typingUsers.length > 1) {
          return rs('typing_group', first + ` 等${d.typingUsers.length}人 正在输入…`, first, d.typingUsers.length);
        }
        return rs('typing_single', first + ' 正在输入…', first);
      }
      // typing 文案经 rs() 取 entry 资源 (原 getHostContext()! 直调含非空断言,
      // 异常回退与 rs 兜底重复, 收敛为同款 rs 调用)
      return rs('typing', '正在输入…');
    }
    if (d.__tdChat && d.__tdChat.memberCount > 0) {
      if (d.isChannel) return rs('subscribers_count', d.__tdChat.memberCount + ' 订阅者', d.__tdChat.memberCount);
      if (d.isGroup) return rs('members_count', d.__tdChat.memberCount + ' 成员', d.__tdChat.memberCount);
    }
    if (d.__tdUser) {
      if (d.__tdUser.isOnline) return rs('online', '在线');
      if (d.__tdUser.lastSeen > 0) {
        const diff: number = Math.floor(Date.now() / 1000) - d.__tdUser.lastSeen;
        if (diff < 3600) return rs('last_seen_min', Math.floor(diff / 60) + ' 分钟前上线', Math.floor(diff / 60));
        if (diff < 86400) return rs('last_seen_hour', Math.floor(diff / 3600) + ' 小时前上线', Math.floor(diff / 3600));
        return rs('offline', '离线');
      }
    }
    return d.lastMessage.length > 0 ? d.lastMessage : '';
  }

  private isTyping(): boolean {
    const d = Dialogs.getInstance().getSelected();
    return d !== undefined && d.typingUsers.length > 0;
  }

  /** 文件夹侧边栏数据刷新: 同步读缓存 + 空时走 loadFolders 预载 (与 DialogsScreen 同款短路;
   *  onChanged 每次 notify 调用 — updateChatFolders 推送/未读变化均经此刷新) */
  private refreshFolderTabs(): void {
    const d = Dialogs.getInstance();
    const folders = d.getFolders();
    if (folders.length === 0) {
      d.loadFolders().then(() => {
        // 存活守卫: 组件销毁/切号后丢弃旧账号结果 (G04 审计 P1)
        if (this.disposed) return;
        const tabs = d.getFolderTabs();
        if (tabs !== this.folderTabs) {
          this.folderTabs = tabs;
        }
      }).catch(() => {});
    } else {
      const tabs = d.getFolderTabs();
      if (tabs !== this.folderTabs) {
        this.folderTabs = tabs;
      }
    }
  }

  /** FolderSideBar 条目点击 (onSelect) → 本地选中 + 事件驱动 DialogsScreen.switchFolder (复用既有
   *  快捷键通路 FolderSwitchRequested 的 index 语义: 1=全部, i+1=第 i 个文件夹, 见
   *  DialogsScreen.folderSwitchCb) */
  private switchFolderBar(id: number): void {
    if (this.folderBarId === id) return;
    this.folderBarId = id;
    NotificationCenter.getInstance().post(TGEvent.FolderSwitchRequested,
      { 'kind': 'index', 'value': this.folderIndexValue(id) } as Record<string, Object>);
  }

  /** 文件夹 id → 事件 index (0=全部 → 1; folderTabs 第 i 项 → i+2; 与 DialogsScreen.ids 构造同序) */
  private folderIndexValue(id: number): number {
    for (let i = 0; i < this.folderTabs.length; i++) {
      if (this.folderTabs[i].id === id) return i + 2;
    }
    return 1;
  }

  /** 副标题/正在输入 (读 subtitleTick 建立渲染依赖 — 父组件 fanout 自增 → @Param 更新 → 本组件重渲染) */
  private chatSubtitle(): string {
    return this.subtitleTick >= 0 ? this.subtitleText() : '';
  }

  private chatIsTyping(): boolean {
    return this.subtitleTick >= 0 && this.isTyping();
  }

  build() {
    Column() {
      if (!this.colState().showLeft) {
        // ===== 1栏 (手机): 会话列表 ↔ 消息 全屏切换 (P1-A1 常驻化: 双屏 Stack 叠放 +
        // visibility 切换, 中栏 ChatColumn/HistoryPanel 实例恒存活 — 不再 if/else 整树
        // 销毁重建; 原实现每次点会话/返回都卸载重建 HistoryPanel, 订阅窗口期 fanout
        // 丢失 + 面板局部状态 (查看器/多选/回复栈) 全丢, 表现为"点会话中栏不刷新") =====
        Stack() {
          // 底层: 中栏恒挂载 (chat 模式可见, dialogs 模式隐藏但实例存活)
          Column() {
            ChatColumn({
              title: this.selectedTitle,
              subtitle: this.chatSubtitle(),
              isTyping: this.chatIsTyping(),
              backVisible: this.viewMode === 'chat',
              // L2: 标题可点不再限 1 栏 — 全列数可点 (1栏开覆盖层, 2+栏开详情列/覆盖层, 由 MainWindow.onTitleClick 按 detailTarget 分流)
              titleClickable: this.selectedTitle.length > 0,
              // L2: 顶栏头像按钮 2/3/4栏显示 (1栏返回键替代; 点击与标题同动作 — 开详情列)
              avatarVisible: false,
              showMore: this.selectedTitle.length > 0,
              showCall: this.headerCall,
              showVoiceChat: this.headerVoiceChat,
              showSavedTopics: this.showSavedTopics,
              infoVisible: this.infoVisible,
              rightVisible: this.rightVisible,
              infoCollapseVisible: this.colState().widthOkInfo,
              extCollapseVisible: this.colState().widthOkExt,
              dragOver: this.dragOver,
              compact: true,
              onTitleClick: () => { this.onTitleClick(); },
              onSearch: () => { this.onOpenChatSearch(); },
              onCall: () => { this.onStartHeaderCall(); },
              onCallVideo: () => { this.onCallVideo(); },
              onOpenVoiceChat: () => { this.onOpenVoiceChat(); },
              onOpenSavedTopics: () => { this.onOpenSavedTopics(); },
              onMenuSearch: () => { this.onOpenChatSearch(); },
              onMenuMute: (seconds: number) => { this.onMenuMute(seconds); },
              onMenuPin: () => { this.onMenuPin(); },
              onMenuClear: () => { this.onMenuClear(); },
              onMenuDelete: () => { this.onMenuDelete(); },
              onMenuUnread: () => { this.onMenuUnread(); },
              onInfoCollapse: () => { this.onInfoCollapse(); },
              onExtCollapse: () => { this.onExtCollapse(); },
              onDropFile: (event: DragEvent) => { this.onDropFile(event); },
              onDragOver: (over: boolean) => { this.onDragOver(over); }
            })
          }
          .width('100%')
          .height('100%')
          .visibility(this.viewMode === 'chat' ? Visibility.Visible : Visibility.Hidden)
          // V4 坑 #38: 隐藏层必须 HitTestMode.None — Visibility.Hidden 只保实例不保命中,
          // 否则 dialogs 模式下下层聊天列表仍吃到点击 (「点下面会话两个两个一起被点」)
          .hitTestBehavior(this.viewMode === 'chat' ? HitTestMode.Default : HitTestMode.None)
          .transition(this.columnTransition())
          // 上层: 左栏全屏 (dialogs 模式可见盖住中栏, chat 模式隐藏露出中栏)
          Column() {
            LeftColumn({
              focusTick: this.searchFocusTick,
              prefillQuery: this.searchPrefill,
              showActions: false,
              connState: this.connState,
              proxyActive: this.proxyActive,
              showLeft: false,
              leftWidth: this.leftWidth,
              showFolderBar: this.layoutCtrl.showFolderBar,
              onSettings: () => { this.onSettings(); },
              onSaved: () => { this.onSaved(); },
              onNewChat: () => { this.onNewChat(); },
              onContacts: () => { this.onContacts(); },
              onOpenProxy: () => { this.onOpenProxy(); },
              onRetryConnection: () => { this.onRetryConnection(); },
              onSelect: (id: number) => { this.onSelect(id); }
            })
          }
          .width('100%')
          .height('100%')
          .visibility(this.viewMode === 'dialogs' ? Visibility.Visible : Visibility.Hidden)
          // V4 坑 #38: 同上 — chat 模式下上层左栏隐藏但必须放行命中到底层聊天列表
          .hitTestBehavior(this.viewMode === 'dialogs' ? HitTestMode.Default : HitTestMode.None)
          .transition(this.columnTransition())
        }
        .layoutWeight(1)
        .width('100%')
        // 自定义组件实例不可直接接 .transition (编译期类型 void), 包一层容器承载过渡
        Column() {
          BottomDock({
            viewMode: this.viewMode,
            totalUnread: this.totalUnread,
            onDockChats: () => { this.onDockChats(); },
            onContacts: () => { this.onContacts(); },
            onSettings: () => { this.onSettings(); }
          })
        }
        .transition(this.columnTransition())
      } else {
        // ===== 2/3/4 栏 (内联分栏: 各列直接渲染 + TGDivider 分隔条) =====
        // 原 TGSplitView 已弃用 (API 23 运行时 @BuilderParam this 漂移崩溃), 改为调用方内联;
        // 尺寸/显隐/onDrag/onReset 语义与原 sizes/paneCount 一致。
        Row() {
          // 文件夹侧边栏 (T2-4: xl 断点 ≥1200vp 渲染 fix-16 FolderSideBar 组件; 窄断点不渲染,
          // 维持 DialogsScreen 内 TGFolderChipsBar 横条; 组件自订阅 Dialogs 数据/未读 (V2 @Local),
          // 选中态经 selectedFolderId @Param 下发, 条目点击 onSelect → switchFolderBar →
          // FolderSwitchRequested 事件驱动 DialogsScreen.switchFolder 单向联动 (fix-15 通路保持);
          // onManage 未接 — 管理面板入口仅 DialogsScreen 本地 state, 无跨窗口事件通路 (见报告)
          // 显隐判定读单一真源 layoutCtrl.showFolderBar (recompute 原子算出, 见 LayoutController)
          if (this.layoutCtrl.showFolderBar) {
            FolderSideBar({
              selectedFolderId: this.folderBarId,
              onSelect: (id: number) => { this.switchFolderBar(id); },
              // R63-B4: 发布故事 → StoryPostRequested 事件 (同 FolderSwitchRequested 通路;
              //  DialogsScreen 订阅打开 StoryPostPanel)
              onPublish: () => {
                NotificationCenter.getInstance().post(TGEvent.StoryPostRequested);
              }
            })
            // 右缘分隔线 (对齐 TGDivider 视觉: divider 色 1vp; 侧边栏固定宽不可拖拽 —
            // 拖拽调宽留后续轮)
            Column()
              .width(1)
              .height('100%')
              .backgroundColor(ThemeManager.instance.colors.divider)
          }
          // 左栏 (panel0: 固定宽 leftWidth)
          Column() {
            LeftColumn({
              focusTick: this.searchFocusTick,
              prefillQuery: this.searchPrefill,
              showActions: this.colState().showLeft,
              connState: this.connState,
              proxyActive: this.proxyActive,
              showLeft: this.colState().showLeft,
              leftWidth: this.leftWidth,
              showFolderBar: this.layoutCtrl.showFolderBar,
              onSettings: () => { this.onSettings(); },
              onSaved: () => { this.onSaved(); },
              onNewChat: () => { this.onNewChat(); },
              onContacts: () => { this.onContacts(); },
              onOpenProxy: () => { this.onOpenProxy(); },
              onRetryConnection: () => { this.onRetryConnection(); },
              onSelect: (id: number) => { this.onSelect(id); }
            })
          }
          .width(this.leftWidth)
          .height('100%')
          // 分隔条0 (左栏↔消息栏)
          TGDivider({
            splitDirection: 'row',
            // R26-C6a: 非空断言清理 — 列宽控制器守卫 (父组件注入, 兜底跳过)
            onDragBegin: () => {
              if (this.leftCtrl) { this.leftCtrl.beginDrag(this.leftWidth); }
              this.noteDragActivity();
            },
            onDrag: (delta: number) => {
              if (this.leftCtrl) { this.leftCtrl.drag(delta); }
              this.noteDragActivity();
            },
            onReset: () => { if (this.leftCtrl) { this.leftCtrl.reset(); } }
          })
          // 消息栏 (panel1: 弹性 layoutWeight(1))
          Column() {
            ChatColumn({
              title: this.selectedTitle,
              subtitle: this.chatSubtitle(),
              isTyping: this.chatIsTyping(),
              backVisible: false,
              // L2: 标题可点不再限 1 栏 — 全列数可点 (1栏开覆盖层, 2+栏开详情列/覆盖层, 由 MainWindow.onTitleClick 按 detailTarget 分流)
              titleClickable: this.selectedTitle.length > 0,
              // L2: 顶栏头像按钮 2/3/4栏显示 (1栏返回键替代; 点击与标题同动作 — 开详情列)
              avatarVisible: this.colState().showLeft && this.selectedTitle.length > 0,
              showMore: this.selectedTitle.length > 0,
              showCall: this.headerCall,
              showVoiceChat: this.headerVoiceChat,
              showSavedTopics: this.showSavedTopics,
              infoVisible: this.infoVisible,
              rightVisible: this.rightVisible,
              infoCollapseVisible: this.colState().widthOkInfo,
              extCollapseVisible: this.colState().widthOkExt,
              dragOver: this.dragOver,
              compact: !this.colState().showLeft,
              onTitleClick: () => { this.onTitleClick(); },
              onSearch: () => { this.onOpenChatSearch(); },
              onCall: () => { this.onStartHeaderCall(); },
              onCallVideo: () => { this.onCallVideo(); },
              onOpenVoiceChat: () => { this.onOpenVoiceChat(); },
              onOpenSavedTopics: () => { this.onOpenSavedTopics(); },
              onMenuSearch: () => { this.onOpenChatSearch(); },
              onMenuMute: (seconds: number) => { this.onMenuMute(seconds); },
              onMenuPin: () => { this.onMenuPin(); },
              onMenuClear: () => { this.onMenuClear(); },
              onMenuDelete: () => { this.onMenuDelete(); },
              onMenuUnread: () => { this.onMenuUnread(); },
              onInfoCollapse: () => { this.onInfoCollapse(); },
              onExtCollapse: () => { this.onExtCollapse(); },
              onDropFile: (event: DragEvent) => { this.onDropFile(event); },
              onDragOver: (over: boolean) => { this.onDragOver(over); }
            })
          }
          .layoutWeight(1)
          .height('100%')
          // 详情列 (panel2: showInfo 时渲染; F5: 扩展列已移出此 if/else 链 — 4栏点详情列 X 后
          // showInfo=false 不再触发扩展列换分支重建, 避免整树卸载重挂+双过渡动画闪烁)
          // R61 (00-VERIFY P1): 无选中会话时详情列不渲染 — 右栏 320vp 不再恒空白
          // (消息栏 layoutWeight 自动扩展占满); 选中会话后列恢复, showInfo 用户开关语义不变
          // 群/频道 chat_id 恒为负, 仅 0=未选中 (原 >0 守卫把群/频道会话的详情列整体不渲染, R55 波5)
          if (this.colState().showInfo && this.currentChatId() !== 0) {
            // 分隔条1 (消息栏↔详情列)
            TGDivider({
              splitDirection: 'row',
              // R26-C6a: 非空断言清理 — 列宽控制器守卫 (父组件注入, 兜底跳过)
              onDragBegin: () => {
                if (this.infoCtrl) { this.infoCtrl.beginDrag(this.infoWidth); }
                this.noteDragActivity();
              },
              onDrag: (delta: number) => {
                if (this.infoCtrl) { this.infoCtrl.drag(delta); }
                this.noteDragActivity();
              },
              onReset: () => { if (this.infoCtrl) { this.infoCtrl.reset(); } }
            })
            // 详情列 (固定宽 infoWidth; L4: 显隐过渡)
            Column() {
              InfoColumn({
                columnWidth: this.infoWidth,
                onClose: () => { this.onInfoClose(); },
                onOpenSharedMedia: () => { this.onInfoOpenSharedMedia(); },
                onOpenChatSearch: () => { this.onOpenChatSearch(); }
              })
            }
            .width(this.infoWidth)
            .height('100%')
            .transition(this.columnTransition())
          }
          // 扩展列 (panel3: 独立 if(showExt) 分支, Row 内固定位置只渲染一次 — 详情列显隐不影响
          // 扩展列挂载, 保持原有 onDrag/onReset 回调; 分隔条恒用 extCtrl:
          // showInfo 时为详情列↔扩展列, 详情列收起时扩展列前移为消息栏↔扩展列)
          if (this.colState().showExt) {
            // 分隔条2 (详情列↔扩展列; 详情列收起时为消息栏↔扩展列)
            TGDivider({
              splitDirection: 'row',
              // R26-C6a: 非空断言清理 — 列宽控制器守卫 (父组件注入, 兜底跳过)
              onDragBegin: () => {
                if (this.extCtrl) { this.extCtrl.beginDrag(this.extWidth); }
                this.noteDragActivity();
              },
              onDrag: (delta: number) => {
                if (this.extCtrl) { this.extCtrl.drag(delta); }
                this.noteDragActivity();
              },
              onReset: () => { if (this.extCtrl) { this.extCtrl.reset(); } }
            })
            // 扩展列 (固定宽 extWidth; L4: 显隐过渡)
            Column() {
              RightColumn({
                columnWidth: this.extWidth,
                onClose: () => { this.onExtClose(); }
              })
            }
            .width(this.extWidth)
            .height('100%')
            .transition(this.columnTransition())
          }
        }
        .width('100%')
        .layoutWeight(1)
        .height('100%')
        .transition(this.columnTransition())
      }
    }
    .width('100%')
    .height('100%')
    .onAreaChange((_old: Area, newValue: Area) => {
      const w = newValue.width as number;
      if (w > 0) {
        this.onAreaWidth(w);
      }
    })
  }
}

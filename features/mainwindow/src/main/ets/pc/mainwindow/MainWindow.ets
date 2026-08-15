import { TGDialog, rs } from '@tgoh/core';
import { Dialogs } from '@tgoh/core';
import { UiStore } from '@tgoh/core'; // P0 打开链: 打开会话唯一真源 (契约 REFACTOR §4.2)
import { History } from '@tgoh/core';
import { AppConfig } from '@tgoh/core';
import { ColumnLayoutState, LEFT_MIN, LEFT_MAX, LEFT_DEFAULT, INFO_W, MIN_MSG, MIN_MSG_LARGE, EXT_W, ColumnWidthController } from './WindowLayout';
import { LayoutController } from './LayoutController';
import { CallController, CallPhase, CallInfo, CallListener } from '@tgoh/core';
import { PermissionManager } from '@tgoh/core';
import { promptAction, window } from '@kit.ArkUI';
import { common } from '@kit.AbilityKit';
import { NotificationCenter, TGEvent, SessionStore, StoriesStore, TGStorySource } from '@tgoh/core';
import { TDLibService, TDAccountSnapshot } from '@tgoh/core';
import { GroupCallController } from '@tgoh/core';
import { ChatType, Session, FileDropHelper } from '@tgoh/core'; // R54 F12: FileDropHelper 移入 core (消息区+会话行拖放共用), 原 ./FileDropHelper 副本已删
import { Logger } from '@tgoh/utils';
import { LockScreen, StoryViewer, StoryViewItem, MediaViewer } from '@tgoh/uicomponents';
import { MediaViewerSession, ViewerItem } from '@tgoh/video'; // v3 契约 §2.2: 查看器唯一真源 (窗口根 Cover 挂载开关/条目合同); R64-V3 迁 @tgoh/video
import { WebAppPanel, WebAppPanelState, isWebAppOpen, webAppBack, isAnyChatOverlayOpen, closeChatOverlay, hasComposeSheetOpen, closeComposeSheets } from '@tgoh/history'; // v3 契约 §2.1: WebApp 第 5 层查询/动作 + 聊天内浮层第 7 层查询 + 聊天 Sheet 第 6 层查询/关闭 (R2 导出 closeComposeSheets)
import { hasSettingsSubPanel, closeSettingsSubPanel } from '@tgoh/settings'; // v3 契约 §2.1: 设置抽屉子面板第 6 层查询/关闭
import { DownloadsPanel } from '@tgoh/settings'; // v5 契约 4.4: 查看器 ⭳ 下载管理 Sheet (Cover 同层 bindSheet, 不被压住)
import { hasArchiveViewOpen, closeArchiveView } from '@tgoh/dialogs'; // V4 契约 2.3 规则 7: 归档视图 L7.5 层查询/关闭
import { ChatActions } from './ChatActions';
import { MainWindowColumns } from './MainWindowColumns';
import { MainWindowOverlays } from './MainWindowOverlays';
import { ShortcutManager, composeSelectedTitle } from './MainWindowShortcuts';
import { WindowWidthSync, LEFT_RATIO_MIN, LEFT_RATIO_MAX, EXT_MIN, EXT_MAX, EXT_RATIO_MIN, EXT_RATIO_MAX, INFO_MIN, INFO_MAX, INFO_RATIO_MIN, INFO_RATIO_MAX } from './MainWindowWidthSync';
import { HeaderCallGate, HeaderVoiceChatGate } from './MainWindowHeaderCall';
import { BackDispatcher, BackAction, BackStateSnapshot, BackDispatcherHooks } from '@tgoh/core'; // v3 返回栈: R1 下沉 core, mainwindow 桶 re-export 兼容

const L: Logger = Logger.module('MainWindow');

/**
 * PC 风主窗口 — 连续缩放响应式 (参照 tdesktop 窗口缩放行为, 非固定断点):
 *  窗口缩小时先压缩中间消息栏 (侧边栏/详情列固定宽), 消息栏压到最小宽度后,
 *  依次收起最右扩展列 → 详情列 → 侧边栏; 拉宽则反向恢复。
 *  列组合: 1栏(手机: 会话列表↔消息全屏+dock) / 2栏(侧边栏+消息) /
 *          3栏(+详情列, 中栏右上角可收起) / 4栏(+扩展列, 可收起)。
 *  汉堡菜单(☰)在左栏顶部, 设置抽屉滑出; 连接/代理入口在左栏底部
 *  (原消息栏右下角圆形代理按钮已移除 — 会压住 Composer 发送按钮)。
 *  拆分: 覆盖层 → MainWindowOverlays; 分栏+各栏 Builder → MainWindowColumns;
 *       聊天操作组 → ChatActions; 文件拖放 → FileDropHelper;
 *       快捷键判断 → MainWindowShortcuts; 窗口宽度兜底 → MainWindowWidthSync;
 *       顶栏通话按钮判定 → MainWindowHeaderCall; 返回键/Esc 决策 → @tgoh/core BackDispatcher
 *       (commons/core/.../service/BackDispatcher.ets, 自 MainWindowBackNav.ets 下沉)。
 */
@ComponentV2
export struct MainWindow {
  @Local windowWidth: number = 1280;        // 窗口实际宽度 (onAreaChange 实时)
  @Local viewMode: string = 'dialogs';      // 1栏时: 'dialogs' | 'chat'
  @Local leftWidth: number = LEFT_DEFAULT;
  /** 扩展列宽 (可拖拽, 默认 EXT_W=320) */
  @Local extWidth: number = EXT_W;
  /** 详情列宽 (可拖拽, 默认 INFO_W=320) */
  @Local infoWidth: number = INFO_W;
  @Local infoVisible: boolean = true;       // 3栏详情列 (中栏右上角可收起)
  @Local rightVisible: boolean = true;      // 4栏扩展列 (可收起)
  /** 列布局单一真源 (L1: 消除父/子双真源竞态 — 布局由本控制器 recompute 原子算出,
   *  MainWindowColumns 经 @Param 读同源 (V2 @Param 引用传递 @ObservedV2 实例, 免深拷贝);
   *  本组件所有布局输入变更处同步调用 syncLayout) */
  @Local layoutCtrl: LayoutController = new LayoutController();
  @Local selectedTitle: string = '';
  /** 24-5: 保存到收藏夹完成提示浮层显隐 (core Dialogs.showSavedToast 写 AppStorage 键 + 伴随
   *  notify → 本字段经 onChangeCb fanout 同步; 可点击跳转收藏夹 — PC FwdMessageToSavedMessages
   *  toast 语义; 3s 自动消失, 点击立即跳转) */
  @Local savedToastVisible: boolean = false;
  private savedToastTimer: number = 0;
  /** 副标题/正在输入刷新哨兵 (每次 Dialogs fanout 自增; 仅 typing/在线等变化时 selectedTitle 同值,
   *  @Local 同值不触发子组件重算 → MainWindowColumns 读该 @Param 强制重渲染, subtitleText 重新自读 Dialogs) */
  @Local subtitleTick: number = 0;
  /** 模态浮层路由收敛 — 互斥布尔 → 单一 modalPage
   *  (''|mainMenu|settings|gift|contacts|callLog|newChat|sharedMedia|savedTopics|chatSearch|proxy|sharePick)。
   *  结构上保证互斥 (单一取值), 消除"多浮层叠加"缺陷; showCall/showInfoOverlay 语义特殊保留独立布尔。 */
  @Local modalPage: string = '';
  @Local shareContent: string = '';
  @Local shareIsText: boolean = true;
  /** R24 33e-b: 礼物领取面板参数 (TGEvent.OpenGiftPanel=323 载荷, modalPage='gift' 渲染) */
  @Local giftCode: string = '';
  @Local giftChatId: number = 0;
  @Local giftMessageId: number = 0;
  @Local giftText: string = '';
  @Local giftFrom: string = '';
  @Local giftMonths: number = 0;
  /** 设置抽屉直达子面板页名 (TGEvent.OpenSettings payload.page; 一次性, 抽屉关闭复位) */
  @Local settingsInitialPage: string = '';
  /** X16: 新建聊天面板直达子模式 (0=主菜单 1=建群 3=建频道; Ctrl+Shift+N/C 快捷键设置,
   *  与 NewChatPanel.PanelMode 对齐; closeModal/普通入口复位, 防下次打开残留直达) */
  @Local newChatMode: number = 0;
  /** X16: 会话内搜索日期入口标志 (Ctrl+D 设置 → ChatSearchPanel 展开高级筛选日期区;
   *  closeModal/普通搜索入口复位, 防 Ctrl+F 误带日期展开) */
  @Local chatSearchFocusDate: boolean = false;
  /** 手机 1 栏模式 — 点击聊天标题打开会话详情覆盖层 (Android 同款, PC 有右栏无需) */
  @Local showInfoOverlay: boolean = false;
  @Local proxyActive: boolean = false;
  @Local searchFocusTick: number = 0;   // Ctrl+K 聚焦全局搜索 (值变化触发)
  /** 全局搜索预填词 (hashtag 点击驱动) */
  @Local searchPrefill: string = '';
  /** 连接状态 ('empty'/'connecting'/'updating'/'ready'/'waiting'): 断线可视化。
   *  真源 = SessionStore.connectionState (@ObservedV2 @Trace, 契约 §1.2) — 本 @Local
   *  为展示镜像: @Monitor('sessionStore.connectionState') 回流 + retryConnection 临时
   *  'connecting' 本地覆盖 (状态终值仍由 store 通道回流) */
  @Local connState: string = 'ready';
  /** SessionStore 单例 (契约 §1.2): 连接状态真源, 下方 @Monitor 观察回流 (同 LoginScreen 范式) */
  @Local sessionStore: SessionStore = SessionStore.getInstance();
  /** 文件拖放进入消息区高亮 (PC 端拖拽发送) */
  @Local dragOver: boolean = false;
  /** 通话覆盖层 (来电/接听/发起 → CallScreen)。
   *  R29-FIX-B2: @Watch 统一驱动 CallController 订阅/退订 (showCall 全路径变更点收敛:
   *  callOpenCb/startHeaderCall/挂断/关闭/切号/startCall 失败 — 单点覆盖, 无遗漏) */
  @Local showCall: boolean = false;
  @Local callPeerId: number = 0;
  @Local callPeerName: string = '';
  @Local callIsVideo: boolean = false;
  /** R29-FIX-B2: 通话状态监听 — isVideo 信令终值回流 (见 onShowCallChange)。
   *  订阅范围仅覆盖层展示期间: 常驻订阅会使 CallScreen 销毁兜底 (listenerCount()===0 →
   *  挂断) 永久失效 — 主窗口监听永远在场, 通话面板销毁不再触发挂断 */
  private callListener: CallListener = {
    onStateChange: (info: CallInfo) => {
      // R28-L4/N4 登记修复: callStateReady 时 TDLib 对 is_video 的最终修正 (对端升级/降级)
      // 必须回流覆盖层 prop — 否则 videoSurfaceOn 渲染判定 (prop isVideo) 与信令层分叉,
      // 呼出 false→ready true 极端翻转后视频画面/文案不渲染。同值不重写
      // (@State 同值赋值不触发重渲染; 计时 tick 每秒 emit 同值无副作用)
      if (this.callIsVideo !== info.isVideo) {
        this.callIsVideo = info.isVideo;
      }
    }
  };
  /** 订阅防重入守卫 (CallController.setListener 同实例重复传 = 退订 toggle 语义,
   *  防 showCall 同值重复置位 (重复 CallOpen) 时误退订) */
  private callListened: boolean = false;
  /** R12 收口 (第 1 波遗留 #3 / 契约 REFACTOR §2.2·§3#3 / 坑 #7): 全屏故事查看器状态
   *  (TGEvent.OpenStories=318 驱动) — 查看器从 DialogsScreen 上提至窗口根: 本组件 root
   *  Stack bindContentCover 挂载 (全屏窗口下挂左栏根不显示), 单点消费 318 事件 */
  @Local showStoryViewer: boolean = false;
  /** 查看器条目 (StoriesStore 缓存直开 + 惰性补全; 结构见 StoryViewItem) */
  @Local storyViewerItems: StoryViewItem[] = [];
  /** 打开起始条目下标 (按事件载荷 storyId 定位) */
  @Local storyViewerIndex: number = 0;
  /** 打开在途竞态守卫 (快速连点不同会话圆环/关闭后复活不串台; 同 DialogsScreen 原实现) */
  private storyViewerSession: number = 0;
  /** 密码锁遮挡层 (冷启动 passcodeHash 非空即锁 / LockNeeded 后台超时锁)。
   *  与主界面常驻并存: 锁定时本组件不卸载, 会话/滚动位置原地保留 (PC_54 三-73 遮挡层改造)。 */
  @Local lockNeeded: boolean = false;
  /** 聊天顶栏语音通话按钮显隐 (私聊且对方非机器人, getUser 异步判定; 判定逻辑见 HeaderCallGate) */
  @Local headerCall: boolean = false;
  /** 聊天顶栏语音聊天按钮显隐 (R15-37g: 群/频道且 通话进行中 或 我可管理视频通话;
   *  判定逻辑见 HeaderVoiceChatGate; 点击经 TGEvent.OpenGroupCall 打开群通话面板) */
  @Local headerVoiceChat: boolean = false;
  /** 收藏夹 (Saved Messages) 会话标记: 顶栏显示「子区」入口按钮 (FIX-24b; 与自己的私聊,
   *  __tdUser.isSelf 未回填真实值, 用 Session me 同 id 判定, 同 HeaderCallGate) */
  @Local showSavedTopics: boolean = false;
  /** 最近一次尝试联动 open 的会话 id (切会话判定/失败复位守卫;
   *  防重复加载由 History.open 在途去重承担, 同会话重复点击按 History 就绪检查兜底重开) */
  private lastSelectedForOpen: number = 0;
  /** P0 打开链: 上次 fanout 观察到的 UiStore.generation — fanout 分歧仲裁:
   *  代次变过 = UiStore 侧刚动 (深链/通知直调 openChat); 未变 = Dialogs 侧先动 (未迁移纯 select) */
  private lastUiStoreGen: number = 0;
  /** P0 打开链: 上次 fanout 观察到的 Dialogs 选中 id — 配合代次判定"哪一侧先动"
   *  (选中未变而代次变过 → 外部打开; 选中变过 → 用户/未迁移入口 select) */
  private lastFanoutSid: number = 0;
  /** P0 打开链: UiStore 单例引用 — @Monitor('uiStore.generation') 观察打开代次
   *  (通知/深链直调 openChat 不经 onSelectDialog), 确定性同步 Dialogs 选中与手机 1 栏视图,
   *  不依赖 fanout 时序 (见 onUiStoreGeneration; 范式同 HistoryPanel @Local uiStore + @Monitor) */
  @Local uiStore: UiStore = UiStore.getInstance();
  /** F029: 最近一次 open 成功完成的会话 id (含空会话) — 兜底重开判据的 loadedOnce 语义,
   *  替代 hasMessages() (空会话 messages 恒空): 原判据下空会话每次 Dialogs fanout 都满足
   *  "未加载" → 重复全量重载 (重复 getChatHistory RPC + 中栏闪动)。open 成功 (lastError 空)
   *  后置位; 失败不置位保留下次 fanout 重试自愈; 清选中/切号/选中复位时清零 */
  private lastLoadedSid: number = 0;
  /** 聊天内浮层打开标志 (图片查看器/消息菜单/多选/跳转日期等; HistoryPanel 上报 ChatFloaterChange)。
   *  手机 chat 模式返回键优先级: 浮层先逐级关闭, 不直接退出聊天 */
  private chatFloaterOpen: boolean = false;
  private chatFloaterCb: (v: Object) => void = (v: Object) => {
    this.chatFloaterOpen = (v as boolean) === true;
  };
  /** R15-37g: 会话级 video chat 状态变化 (GroupCallController 广播 TGEvent.GroupCallChatState,
   *  参数 chatId) → 重判头部语音聊天按钮显隐。updateChatVideoChat 不触发 Dialogs notify
   *  (仅走群通话过滤转发), 无本订阅则通话进行中/结束时头部按钮不实时刷新 */
  private groupCallChatStateCb: (chatId: Object) => void = (chatId: Object) => {
    if (Number(chatId) === Dialogs.getInstance().getSelectedId()) {
      this.refreshHeaderVoiceChat();
    }
  };
  /** R24 33e-b: 礼物消息/礼物码深链 (TGEvent.OpenGiftPanel=323) → 打开领取面板 (modalPage='gift') */
  private openGiftCb: (payload: Object) => void = (payload: Object) => {
    const p = payload as Record<string, Object>;
    this.giftCode = String(p['code'] ?? '');
    this.giftChatId = Number(p['chatId'] ?? 0);
    this.giftMessageId = Number(p['messageId'] ?? 0);
    this.giftText = String(p['giftText'] ?? '');
    this.giftFrom = String(p['giftFrom'] ?? '');
    this.giftMonths = Number(p['giftMonths'] ?? 0);
    this.modalPage = 'gift';
  };

  /** OpenStories=318 事件消费 — 全屏故事查看器 (DialogsScreen.openStories/openRowStories
   *  发布; 契约 REFACTOR §2.1.A: 故事禁 Sheet, 全屏 Cover 挂窗口根, 由本组件单点挂载):
   *  数据源接入 StoriesStore — 缓存直开 (getSource 同步读), 无缓存 ensureSource
   *  (getChatActiveStories) 异步拉取, 失败/空 → toast + 放弃; 代际守卫 storyViewerSession
   *  递增作废在途异步结果 (快速连点不同会话圆环/关闭后复活不串台)。消费逻辑自
   *  DialogsScreen R34 FIX-S2 原实现上提, 不再依赖左栏圆环数据 (标题经 Dialogs 会话兜底)。 */
  private openStoriesCb: (payload: Object) => void = (payload: Object) => {
    const p = payload as Record<string, Object>;
    const chatId = p['chatId'] as number;
    const storyId = p['storyId'] as number;
    if (chatId === 0) return;
    const session = ++this.storyViewerSession;
    const src = StoriesStore.getInstance().getSource(chatId);
    if (src === undefined || src.storyInfos.length === 0) {
      // 无缓存摘要 (首开/切号后): 拉取会话故事源, 失败/空 → 提示并放弃
      StoriesStore.getInstance().ensureSource(chatId).then((fresh: TGStorySource | undefined): void => {
        if (session !== this.storyViewerSession) return;  // 快速切换/关闭: 作废
        if (fresh === undefined || fresh.storyInfos.length === 0) {
          this.getUIContext().getPromptAction().showToast({ message: rs('story_list_empty', '该会话当前没有可查看的故事') });
          return;
        }
        this.buildViewerItems(fresh, chatId, storyId, session);
      }).catch(() => {});
      return;
    }
    this.buildViewerItems(src, chatId, storyId, session);
  };

  /** 由会话故事源构造查看器条目 (缓存详情优先, 摘要兜底; session 守卫防串台;
   *  同 DialogsScreen.buildViewerItems, 发布者标题/头像经 Dialogs 会话缓存兜底) */
  private buildViewerItems(src: TGStorySource, chatId: number, storyId: number, session: number): void {
    if (session !== this.storyViewerSession) return;
    const items: StoryViewItem[] = [];
    let idx = 0;
    // 发布者显示信息: 消费方已上提, 左栏圆环数据不可达 → 会话缓存兜底 (标题 + photoUrl;
    // 空 avatarUrl 由查看器头像首字母占位, 见 StoryViewItem.avatarUrl 注释)
    let title = '';
    let avatarUrl = '';
    const d = Dialogs.getInstance().getById(chatId);
    if (d !== undefined) {
      title = d.title;
      avatarUrl = d.photoUrl;
    }
    const store = StoriesStore.getInstance();
    for (let i = 0; i < src.storyInfos.length; i++) {
      const info = src.storyInfos[i];
      const base: StoryViewItem = {
        chatId: chatId,
        storyId: info.storyId,
        kind: 'unsupported',
        caption: '',
        date: info.date,
        viewsCount: 0,
        isSeen: info.storyId <= src.maxReadStoryId,
        title: title,
        avatarUrl: avatarUrl,
      };
      // 缓存详情直读 (同步, 不触发拉取; 缺失由查看器激活时 fetchStory 补全)
      const cached = store.getStory(chatId, info.storyId);
      items.push(cached !== undefined ? StoryViewer.mapStory(cached, base) : base);
      if (info.storyId === storyId) idx = i;
    }
    this.storyViewerItems = items;
    this.storyViewerIndex = idx;
    this.showStoryViewer = true;
  }

  @Builder
  storyViewerBuilder() {
    StoryViewer({
      items: this.storyViewerItems,
      startIndex: this.storyViewerIndex,
      onClose: () => {
        this.showStoryViewer = false;
        // 关闭作废在途打开 (快速开合/切会话不复活旧结果)
        this.storyViewerSession++;
      },
    })
  }
  /** v3 契约 §2.2 (P0): 媒体查看器内容 Builder — 窗口根唯一 Cover (bindContentCover 挂本
   *  根 Stack, 仿 storyViewerBuilder 先例)。数据源 = MediaViewerSession 单例 (items/index/
   *  chatId/messageId 真源), 映射 MediaViewer 纯内容组件 props (本组件不自挂 Cover);
   *  挂载开关 = coverOpen @Local 合成镜像 (showStoryViewer || mediaViewerSession.isOpen, 见 onViewerSessionOpenChange), 系统返回 → onWillDismiss
   *  → action.dismiss() 再 session.close() (契约 §2.2 强制: 先 dismiss 后 close)。
   *  导航列表按调用方收集的 items 直用 (调用方已按 kind 过滤同类互翻, 契约 §2.2);
   *  captionEntities 缺省 [] (ViewerItem 合同无富文本实体字段, 章节功能不启用)。 */
  @Builder
  mediaViewerBuilder() {
    MediaViewer({
      path: this.mediaViewerSession.items.length > 0 ? this.mediaViewerSession.items[this.mediaViewerSession.index].path : '',
      // R1 修复 (#20): GIF 计入视频判定 (与 MediaViewerController.isGifMedia 语义一致 —
      // kind='gif' 走视频分支 + loop 循环播放, 不再按静态图渲染)
      isVideo: this.mediaViewerSession.items.length > 0 && (this.mediaViewerSession.items[this.mediaViewerSession.index].kind === 'video'
        || this.mediaViewerSession.items[this.mediaViewerSession.index].kind === 'gif'),
      isDocument: this.mediaViewerSession.items.length > 0 && this.mediaViewerSession.items[this.mediaViewerSession.index].kind === 'document',
      paths: this.mediaViewerSession.items.map((it: ViewerItem): string => it.path),
      viewerFileIds: this.mediaViewerSession.items.map((it: ViewerItem): number => it.fileId),
      startIndex: this.mediaViewerSession.index,
      onClose: () => { MediaViewerSession.getInstance().close(); },
      caption: this.mediaViewerSession.items.length > 0 ? this.mediaViewerSession.items[this.mediaViewerSession.index].caption : '',
      chatId: this.mediaViewerSession.chatId,
      messageId: this.mediaViewerSession.items.length > 0 ? this.mediaViewerSession.items[this.mediaViewerSession.index].messageId : 0,
      msgIds: this.mediaViewerSession.items.map((it: ViewerItem): number => it.messageId),
      captions: this.mediaViewerSession.items.map((it: ViewerItem): string => it.caption),
      captionEntities: [],
      // R6 同步 (第 2 波): docNames 取 ViewerItem.fileName 原始文件名 (R6 新增可选字段,
      // 读侧 ?? '' 兜底) — 文档/PDF 打开按钮恢复原始文件名, 不再恒 '' (配合 R5 填充 fileName)
      docNames: this.mediaViewerSession.items.map((it: ViewerItem): string => it.fileName ?? ''),
      docSizes: this.mediaViewerSession.items.map((it: ViewerItem): number => it.size),
      docMimes: this.mediaViewerSession.items.map((it: ViewerItem): string => it.mime),
      stickerFormats: this.mediaViewerSession.items.map((it: ViewerItem): string => it.stickerFormat),
      // W16 (E11 O1): 头像照片举报上下文接回 — 调用方经 ViewerItem.reportFileId 携带头像
      // 全图 file.id (InfoPanel 群/频道; UserProfilePanel 私聊头像查看器); 任一项非零 →
      // reportPhotoChatId 取会话 chatId (群/频道为负, 只拒 0) 启用查看器「举报照片」菜单
      // (MediaViewer.viewerCtxMenu 首个分支; 无消息上下文 messageId=0 与转发/删除互斥);
      // 普通消息媒体不填 → 0 不启用, 转发/删除 else-if 分支不受影响
      reportPhotoChatId: this.mediaViewerSession.items.some((it: ViewerItem): boolean => (it.reportFileId ?? 0) > 0)
        ? this.mediaViewerSession.chatId : 0,
      reportPhotoFileIds: this.mediaViewerSession.items.map((it: ViewerItem): number => it.reportFileId ?? 0),
      // v5 契约 4.4 (坑 #87): ⭳ 下载管理 Sheet 开关 (Cover 同层 bindSheet 见 coverBuilder)
      onOpenDownloads: () => { this.viewerDownloadsOpen = true; },
    })
  }
  /** R1/C9 P0 修复: 合并查看器 Cover 内容 Builder — 单 bindContentCover 槽内按真源切换
   *  (故事优先; 故事与媒体互斥开合, 同一时刻至多一个): showStoryViewer → storyViewerBuilder,
   *  否则 mediaViewerBuilder。消除同节点链式双 bindContentCover 的遮蔽 (bind* 单槽赋值
   *  语义仅最后一次生效, 后绑定的媒体 Cover 会覆盖故事 Cover → 故事全屏从未挂载)。 */
  @Builder
  coverBuilder() {
    if (this.showStoryViewer) {
      this.storyViewerBuilder();
    } else {
      Stack() {
        this.mediaViewerBuilder();
      }
      .width('100%')
      .height('100%')
      // v5 契约 4.4 (坑 #87): 查看器 ⭳ 下载管理 — bindSheet 挂 Cover 内容根 (与
      // MediaViewer 同层, 系统 Sheet 弹层恒置顶不被 Cover 压住; 设置 modal 在窗口
      // Stack 里会被 Cover 挡住 = 旧「点了没反应」根因)。v2 铁律: 浮层用 Sheet。
      .bindSheet($$this.viewerDownloadsOpen, () => { this.viewerDownloadsSheet(); }, {
        detents: [SheetSize.MEDIUM, SheetSize.LARGE],
        dragBar: true,
        showClose: true,
        onDisappear: () => { this.viewerDownloadsOpen = false; }
      })
    }
  }
  /** v5 契约 4.4: 查看器下载管理 Sheet 内容 (同一 DownloadsPanel, 复用设置子页组件;
   *  顶栏说明条已内置于 DownloadsPanel) */
  @Builder
  viewerDownloadsSheet() {
    DownloadsPanel({ onClose: () => { this.viewerDownloadsOpen = false; } })
  }
  /** R49-F88: 代理启用状态运行期刷新 — TGEvent.ProxyApplied(深链)/ProxyModeChanged(快捷编辑器)/
   *  ProxyStateChanged(面板保存链) 任一触发即重读 AppConfig.proxyEnabled (TGConnBadge「· 代理」后缀;
   *  原仅 aboutToAppear 初始化一次, 运行期启用/停用/切换后徽标陈旧, R48-A43 #1) */
  private proxyStateCb = (): void => {
    this.proxyActive = AppConfig.getInstance().proxyEnabled;
  };
  /** 全局快捷键判断 (按键组合 → 动作 id; 动作执行留在本组件, 见 onGlobalKey; aboutToAppear 创建) */
  private shortcuts: ShortcutManager | null = null;
  private onChangeCb: (list: TGDialog[]) => void = (list: TGDialog[]) => {
    // P0 打开链 (契约 REFACTOR §4.2): UiStore.selectedChatId 为打开会话唯一真源 —
    // 本 fanout 兜底不再直写真源 (深链/通知已直调 UiStore.openChat, fanout 内 Dialogs
    // 可能仍是旧选中, 原直写会把中栏打回旧会话), 只做双向对齐, 仲裁规则:
    //   UiStore 代次变过 且 Dialogs 选中未变 → UiStore 侧刚动 (外部打开) → 补 select 对齐
    //     (列表高亮/InfoPanel/标题 fanout 刷新; 中栏已由 build 读真源 → prop 链打开)
    //   否则 Dialogs 选中变过 (或 UiStore 为空) → Dialogs 侧先动 (搜索/联系人/新建聊天/
    //     转发等未迁移纯 select 入口, 或外部打开被用户点击覆盖) → 回填真源 openChat
    // P1-1 (R22 加固演进): 对齐/真源同步必须无条件执行 — 若被 try/catch 包裹,
    // 后续任何环节抛异常 (标题解析/未读统计等) 都会吞掉状态同步 → 中栏不刷新。
    const uiId0 = UiStore.getInstance().selectedChatId;
    const sid0 = Dialogs.getInstance().getSelectedId();
    if (uiId0 !== sid0) {
      const genChanged = UiStore.getInstance().generation !== this.lastUiStoreGen;
      if (genChanged && sid0 === this.lastFanoutSid) {
        // UiStore 侧刚动 (深链/通知直调) → 以真源为准补 Dialogs.select 对齐
        // (select 同步 notifyNow → 本回调重入, 重入时两源一致, 走常规刷新终止)
        Dialogs.getInstance().select(uiId0);
      } else if (sid0 !== 0) {
        // Dialogs 侧先动 (未迁移纯 select 兜底 / 用户点击覆盖外部打开) → 回填真源
        UiStore.getInstance().openChat(sid0, undefined, 'fanout-sync');
      } else {
        // Dialogs 被清空而真源残留 (select(0) 直调方) → 真源同步清空
        UiStore.getInstance().closeChat();
      }
      this.lastUiStoreGen = UiStore.getInstance().generation;
    }
    const uiId = UiStore.getInstance().selectedChatId;
    const sid = Dialogs.getInstance().getSelectedId();
    // 生效会话 = 真源优先 (UiStore 空时回退 Dialogs, 覆盖首帧/纯 select 兜底)
    const chatId = uiId !== 0 ? uiId : sid;
    // 24-5 V2: Dialogs.showSavedToast 写 AppStorage 后伴随 notify → fanout 同步浮层显隐
    // (原 @StorageProp 订阅; V1 AppStorage 无 onChange API, fanout 即变更通知点)
    this.savedToastVisible = AppStorage.get<boolean>('saved_toast_visible') ?? false;
    // R22 加固: 回调体异常隔离 — 单点异常不静默 (Dialogs.fanout 已补异常留痕日志),
    // 防选中联动链路 (标题/联动 open) 中断导致"点会话中栏不刷新"
    try {
      const d = Dialogs.getInstance().getSelected();
      // 会话变化时重判顶栏子区按钮显隐 (收藏夹会话; 同会话高频通知由内部等值判定去重)
      this.refreshSavedTopicsVisible();
      // 私聊标题 @username 前缀 (tdesktop: 标题含 @, 会话行同款; 拼接见 composeSelectedTitle)
      let title = composeSelectedTitle(d);
      // 24-1: 收藏夹标题本地化 — TDLib self user 的 firstName 恒为英文 "Saved Messages"
      // (tdesktop data_peer.cpp:1102 用 lng_saved_messages); 会话列表侧标题由 FIX-24d 统一。
      // 经 rs() 取 entry 资源 (全模块同款; 原 getHostContext()! 直调含非空断言,
      // 异常回退与 rs 兜底重复)
      if (this.showSavedTopics) {
        title = rs('saved_messages', '收藏的消息');
      }
      this.selectedTitle = title;
      // 副标题/正在输入哨兵自增: 仅 typing/在线等变化 (标题同值) 时 @State selectedTitle
      // 不触发 MainWindowColumns 重算, tick 变化强制其中栏刷新 (见 MainWindowColumns.subtitleTick)
      this.subtitleTick++;
      // 手机 dock 会话未读角标 (updateUnreadMessageCount 权威值, 含未加载会话)
      // R53 X18 接线: 主窗口多账号未读徽标消费点 — 活跃账号走 Dialogs 实时权威值,
      // 非活跃账号经 46-5 快照 (getAccountSnapshots.unreadCount) 累加, 见 refreshMultiAccountUnread;
      // 非活跃账号事件不触发本回调 (routeEvent 仅分发活跃账号), 由 aboutToAppear 3s 轮询兜底同步
      this.refreshMultiAccountUnread();
      // 会话变化时重判顶栏通话按钮显隐 (同会话高频通知由 checkedId 去重)
      this.refreshHeaderCall();
      // R15-37g: 会话变化时重判顶栏语音聊天按钮显隐 (群/频道; updateChatVideoChat 经 notify 扇出)
      this.refreshHeaderVoiceChat();
      // 选中会话联动打开历史: 所有 select 调用点 (联系人/新建聊天/转发/搜索跳转/通知点击)
      // 统一生效, 修复"只 select 不 open → 中间栏不刷新、标题空、右栏不跟随"。
      // P0 打开链: 主路径已收敛 UiStore.openChat (openChatViaUiStore), 本联动兜底承接
      // 未迁移纯 select 入口 + 首开失败重试; chatId 直接用生效真源 (归档/未入列表缓存的
      // 会话也能联动 open)。选中会话被删除 (selectedId 置 0) → 复位联动守卫, 会话回列表后
      // 再点可正常联动 open
      if (chatId === 0) {
        this.lastSelectedForOpen = 0;
        // F029: 选中清空 → loadedOnce 同步复位 (重开会话时重新加载, 防旧标记误挡重开)
        this.lastLoadedSid = 0;
      }
      if (chatId !== 0) {
        // 切会话判定 (lastSelectedForOpen=最近一次尝试打开的会话; 同会话重复点击/notify 不视为切换)
        const switched = chatId !== this.lastSelectedForOpen;
        // 仅在切会话时清浮层标志 (恢复守卫内语义): 浮层打开期间的会话内 notify 不清标志,
        // 否则返回键/Esc 被误判为无浮层 → 直接退出聊天而非逐级关浮层;
        // 浮层关闭的 false 上报由 HistoryPanel.resetChatState → syncFloaterFlag 负责
        if (switched) {
          this.chatFloaterOpen = false;
          this.lastSelectedForOpen = chatId;
        }
        // 兜底重开 (F01): 联动检查不再被"同会话"短路 —— 无论切会话还是同会话重复点击,
        // 只要 History 未就绪 (会话不符/上次加载失败/从未加载成功) 就重新 open;
        // open 内部在途去重 + 已加载早退防重复加载, 成功加载后条件为假不再调用 →
        // 首次 open 失败或通知丢失后同会话再点即可自愈, 中栏不再卡死。
        // F029: "未加载成功"判据用 lastLoadedSid (loadedOnce, 含空会话) 替代 hasMessages():
        // 空会话 messages 恒空, 原判据每次 fanout 都满足 → 重复全量重载 (重复 getChatHistory
        // RPC + 中栏闪动); 成功 open 后置位, 空会话不再反复重开
        if (History.getInstance().getDialogId() !== chatId
          || History.getInstance().lastError.length > 0 || this.lastLoadedSid !== chatId) {
          History.getInstance().open(chatId).then(() => {
            // 打开成功 (含空会话) → 记 loadedOnce, 后续 fanout 不再重开;
            // 失败 (lastError 非空) → 不置位并复位守卫, 允许再次点击同一会话重试
            if (History.getInstance().lastError.length === 0) {
              this.lastLoadedSid = chatId;
            }
            if (this.lastSelectedForOpen === chatId && History.getInstance().lastError.length > 0) {
              this.lastSelectedForOpen = 0;
            }
          }).catch(() => {
            if (this.lastSelectedForOpen === chatId) {
              this.lastSelectedForOpen = 0;
            }
          });
        }
        // 手机 1 栏: 搜索/联系人/新建聊天/转发/通知等绕过 onSelectDialog 的 select 调用点
        // 联动切到聊天视图 (仅会话确实切换时; 新消息/未读 notify 不重复切入)
        if (switched && !this.colState().showLeft) {
          this.viewMode = 'chat';
        }
      }
      L.info('MainWindow.onChange sel=%{public}d title=%{public}s open=%{public}d', chatId, title, History.getInstance().getDialogId());
    } catch (e) {
      L.error('MainWindow.onChangeCb 异常: %{public}s', JSON.stringify(e));
    }
    // 归档本次观察值 (供下次分歧仲裁; 无条件执行, 对齐重入/异常后同样刷新)
    this.lastUiStoreGen = UiStore.getInstance().generation;
    this.lastFanoutSid = Dialogs.getInstance().getSelectedId();
  };

  /** P0 打开链 (契约 REFACTOR §4.2): UiStore.generation 变化 (openChat/closeChat/reset) →
   *  确定性对齐数据层与视图, 不依赖后续 Dialogs fanout 兜底:
   *   - 真源与 Dialogs 选中分歧 → select 对齐 (列表高亮/InfoPanel/标题; select 同步 fanout,
   *     onChangeCb 重入时两源一致走常规刷新, 不破坏分歧仲裁);
   *   - 手机 1 栏且真源非空 → 切聊天视图。通知/深链直调 UiStore.openChat 不经 onSelectDialog,
   *     原 viewMode 切换依赖 onChangeCb fanout 兜底 (会话无未读等无 fanout 场景会停在列表页);
   *     锁屏期间通知点击"先切会话"由此确定性达成 — 解锁后即回到通知对应会话
   *     (EntryAbility R52 注释: 密码锁激活期间通知点击仍经 WantDispatcher 切会话, 遮挡层防泄露) */
  @Monitor('uiStore.generation')
  private onUiStoreGeneration(): void {
    const uiId = this.uiStore.selectedChatId;
    if (uiId !== Dialogs.getInstance().getSelectedId()) {
      Dialogs.getInstance().select(uiId);
    }
    if (uiId !== 0 && !this.colState().showLeft && this.viewMode !== 'chat') {
      this.viewMode = 'chat';
    }
  }
  /** 手机 dock 💬 未读角标总数 */
  @Local totalUnread: number = 0;
  /** R53 X18 接线: 多账号未读徽标 3s 轮询定时器 — 非活跃账号业务事件不向 UI 分发
   *  (routeEvent 只分活跃账号, network/ 禁改), 快照静默更新无订阅接口, 故按
   *  AccountSwitchPanel FIX-26-1 同范式轮询读 46-5 快照; aboutToAppear 启动, aboutToDisappear 清理 */
  private unreadTimer: number = -1;

  /** 多账号未读合计 (手机 dock 💬 角标): 活跃账号用 Dialogs.getTotalUnread (实时权威值,
   *  含未加载会话), 非活跃账号累加 46-5 快照 unreadCount (updateUnreadMessageCount 权威推送,
   *  -1=未收到跳过); 活跃账号快照同源, 按序号排除防重复计数。幂等, 同值不重写 @State。 */
  private refreshMultiAccountUnread(): void {
    const activeIdx = TDLibService.getInstance().getActiveIndex();
    let v = Dialogs.getInstance().getTotalUnread();
    TDLibService.getInstance().getAccountSnapshots().forEach((s: TDAccountSnapshot, idx: number) => {
      if (idx !== activeIdx && s.unreadCount > 0) {
        v += s.unreadCount;
      }
    });
    if (v !== this.totalUnread) {
      this.totalUnread = v;
    }
  }

  /** 大屏设备标记 (WindowWidthSync.init 由屏幕尺寸同步判定, 决定 2 栏阈值; 布局常量见 WindowLayout) */
  private isLargeScreen: boolean = false;

  /** 左/扩展/详情列宽控制器 (比例持久化+钳制+拖拽逻辑去重, 见 WindowLayout.ColumnWidthController; aboutToAppear 创建) */
  private leftCtrl: ColumnWidthController | null = null;
  private extCtrl: ColumnWidthController | null = null;
  private infoCtrl: ColumnWidthController | null = null;
  /** 窗口宽度三路兜底初始化/换算 (见 MainWindowWidthSync; aboutToAppear 创建) */
  private widthSync: WindowWidthSync | null = null;
  /** 顶栏通话按钮显隐判定 (私聊且对方非机器人; 见 MainWindowHeaderCall; aboutToAppear 创建) */
  private headerCallGate: HeaderCallGate | null = null;
  /** 顶栏语音聊天按钮显隐判定 (R15-37g: 群/频道且 通话进行中 或 我可管理视频通话;
   *  见 MainWindowHeaderCall; aboutToAppear 创建) */
  private voiceChatGate: HeaderVoiceChatGate | null = null;
  /** v3 返回栈 (契约 §2.1): BackDispatcher 查询/执行钩子注册于 aboutToAppear、注销于
   *  aboutToDisappear; 分层决策全在 Dispatcher (纯逻辑), 本组件只提供真源查询与动作执行。
   *  (旧 BackNavDecider 决策器/backCb/onEscape 已随 v3 删除, 见 @tgoh/core service/
   *  BackDispatcher.ets 头部注释) */
  private backRegistered: boolean = false;
  /** 媒体查看器会话单例 (v3 契约 §2.2): 窗口根唯一 Cover 数据源 — @Local 持有 @ObservedV2
   *  实例 + @Monitor 观察 isOpen (同 sessionStore/UserProfilePanel.viewerSession 范式) */
  @Local mediaViewerSession: MediaViewerSession = MediaViewerSession.getInstance();
  /** 查看器 Cover 显隐合成镜像 (bindContentCover $$ 双向绑定 @ObservedV2 嵌套 @Trace 成员
   *  编译面未验证, 采用 @Local 镜像 + onWillDismiss/close 双向同步)。
   *  R1/C9 P0: 同节点链式双 bindContentCover 按 bind* 单槽赋值语义仅最后一次生效 (媒体
   *  Cover 遮蔽故事 Cover) → 合并单 Cover + 合成开关: coverOpen = showStoryViewer ||
   *  mediaViewerSession.isOpen (两真源互斥开合, @Monitor 双向同步见 onViewerSessionOpenChange) */
  @Local coverOpen: boolean = false;
  /** v5 契约 4.4 (坑 #87): 查看器 ⭳ 下载管理 Sheet 开关 — bindSheet 挂 Cover Builder
   *  内容根 (与 MediaViewer 同层, 不被 Cover 压住); onDisappear 复位 */
  @Local viewerDownloadsOpen: boolean = false;
  /** 聊天操作组 (归档/静音/置顶/清空/删除; 纯逻辑类, 见 ChatActions; aboutToAppear 创建) */
  private chatActions: ChatActions | null = null;
  /** 文件拖放发送 (解析 UDMF → 沙箱复制 → sendMedia; 纯逻辑类, 见 FileDropHelper; aboutToAppear 创建) */
  private fileDropHelper: FileDropHelper | null = null;

  aboutToAppear(): void {
    // 24-5 V2: 浮层显隐同步点 = onChangeCb fanout (Dialogs.showSavedToast 写 AppStorage 键后
    // 伴随 notify; 无 AppStorage.onChange 订阅, 见字段注释与 onChangeCb)
    // 全局快捷键判断 (按键组合 → 动作 id, 动作执行留在本组件, 见 onGlobalKey; 判断逻辑见 ShortcutManager)
    this.shortcuts = new ShortcutManager(() => ({
      selectedTitle: this.selectedTitle,
      showLeft: this.colState().showLeft,
      viewMode: this.viewMode,
      // 模态判定并入聊天内浮层 (图片查看器/消息菜单/多选等, chatFloaterOpen 由
      // HistoryPanel ChatFloaterChange 上报) 与媒体查看器 (v3 契约 §2.2: 查看器 Cover 打开
      // 时方向键/Ctrl+PgUp 不切会话, 遮罩一致): 浮层打开时方向键/Ctrl+PgUp 不切会话
      anyModal: this.modalPage !== '' || this.showInfoOverlay || this.showCall || this.chatFloaterOpen
        || MediaViewerSession.getInstance().isOpen,
      // X16: 断点门控 — 手机/折叠展开形态 (layoutCtrl.forceSingle=true) 时快捷键不生效
      // (规范 19.2「PC 专属 lg/xl」; 判定源 WindowWidthSync.evaluateForm, 折叠形态切换实时生效)
      isPcMode: !this.layoutCtrl.forceSingle,
    }));
    // 窗口宽度真实初始化 —— 不再默认 1280 (三路兜底逻辑见 WindowWidthSync)。
    // 若首帧 onAreaChange 未触发 (或触发晚), colState 会按 1280 渲染成 3/4 栏,
    // 手机上聊天栏被挤没, 表现为"点击会话没反应/边上不显示"。
    this.widthSync = new WindowWidthSync(
      () => this.windowWidth,
      (w: number) => { this.windowWidth = w; this.syncLayout(); },
      () => ({ left: this.leftCtrl, ext: this.extCtrl, info: this.infoCtrl }),
      (isLargeScreen: boolean, forceSingleColumn: boolean) => {
        this.isLargeScreen = isLargeScreen;
        // 手机设备强制单栏标记写进单一真源 (折叠屏展开/横屏同属手机形态, 见 LayoutController.recompute)
        this.layoutCtrl.forceSingle = forceSingleColumn;
        this.syncLayout();
      },
      () => this.getUIContext(),
    );
    // 左/扩展/详情列宽控制器 (比例持久化+钳制+拖拽逻辑去重, 见 WindowLayout.ColumnWidthController);
    // 回调捕获 this: windowWidth 返回当前窗宽, minMsg 按大屏设备取值, setWidth 写对应 @State
    // (拖拽/缩放后同步重算单一真源 layoutCtrl), occupiedWidth 返回本列以外已占用宽
    // (扩展列=左栏+详情列, 详情列=左栏+扩展列)
    this.leftCtrl = new ColumnWidthController(
      'pc_left_ratio', 'pc_left_width', LEFT_MIN, LEFT_MAX, LEFT_DEFAULT, LEFT_RATIO_MIN, LEFT_RATIO_MAX,
      () => this.windowWidth, () => this.isLargeScreen ? MIN_MSG_LARGE : MIN_MSG, () => 0,
      (w: number) => { this.leftWidth = w; this.syncLayout(); });
    this.extCtrl = new ColumnWidthController(
      'pc_ext_ratio', '', EXT_MIN, EXT_MAX, EXT_W, EXT_RATIO_MIN, EXT_RATIO_MAX,
      () => this.windowWidth, () => this.isLargeScreen ? MIN_MSG_LARGE : MIN_MSG,
      () => this.leftWidth + ((this.colState().showInfo && this.infoVisible) ? this.infoWidth : 0),
      (w: number) => { this.extWidth = w; this.syncLayout(); });
    this.infoCtrl = new ColumnWidthController(
      'pc_info_ratio', '', INFO_MIN, INFO_MAX, INFO_W, INFO_RATIO_MIN, INFO_RATIO_MAX,
      () => this.windowWidth, () => this.isLargeScreen ? MIN_MSG_LARGE : MIN_MSG,
      () => this.leftWidth + ((this.colState().showExt && this.rightVisible) ? this.extWidth : 0),
      (w: number) => { this.infoWidth = w; this.syncLayout(); });
    // 窗口宽度真实初始化必须在三列控制器创建之后 (WindowWidthSync.apply 会解引用
    // controllers().left/ext/info, 原顺序先 init 时控制器仍为 null → 首帧宽度初始化被吞)
    this.widthSync.init();
    // 各列宽按比例恢复 (pc_*_ratio, 窗口缩放保持比例; 左栏兼容旧像素 pc_left_width 首次换算)
    // R26-C6a: 非空断言清理 — 控制器刚创建, if 守卫兜底 (行为不变)
    if (this.leftCtrl) { this.leftCtrl.load(); }
    if (this.extCtrl) { this.extCtrl.load(); }
    if (this.infoCtrl) { this.infoCtrl.load(); }
    // 面板展开状态持久化 (tdesktop: 重启记住列布局)
    const savedInfo = AppStorage.get<boolean>('pc_info_visible');
    if (savedInfo !== undefined) {
      this.infoVisible = savedInfo;
    }
    const savedRight = AppStorage.get<boolean>('pc_right_visible');
    if (savedRight !== undefined) {
      this.rightVisible = savedRight;
    }
    // 单一真源首帧重算 (widthSync.init/控制器 load 可能无历史数据可恢复, 不触发 occupiedWidth →
    // 不重算; 此处直接取当前 @State 兜底, 保证子组件首帧读到的 layoutCtrl 即真实布局)
    this.syncLayout();
    this.proxyActive = AppConfig.getInstance().proxyEnabled;
    // R49-F88: 运行期代理启用/停用/切换刷新徽标 — 深链(ProxyApplied)/快捷编辑器(ProxyModeChanged)/
    // 面板保存链(ProxyStateChanged, syncAppConfig 汇聚发布) 任一触发即重读, 修复 R48-A43 #1 陈旧后缀
    NotificationCenter.getInstance().observe(TGEvent.ProxyApplied, this.proxyStateCb);
    NotificationCenter.getInstance().observe(TGEvent.ProxyModeChanged, this.proxyStateCb);
    NotificationCenter.getInstance().observe(TGEvent.ProxyStateChanged, this.proxyStateCb);
    Dialogs.getInstance().onChanged(this.onChangeCb);
    // P0 打开链: 冷启动深链/通知先于本组件直调 UiStore.openChat (单例常驻) →
    // aboutToAppear 对齐一次 (Dialogs.select 同步 fanout → 标题/高亮刷新; 中栏由 build 读真源打开)
    if (UiStore.getInstance().selectedChatId !== 0
      && UiStore.getInstance().selectedChatId !== Dialogs.getInstance().getSelectedId()) {
      Dialogs.getInstance().select(UiStore.getInstance().selectedChatId);
    }
    // fanout 分歧仲裁基线 (见 onChangeCb 顶部批注): 首帧归档当前代次与选中
    this.lastUiStoreGen = UiStore.getInstance().generation;
    this.lastFanoutSid = Dialogs.getInstance().getSelectedId();
    // 顶栏通话按钮显隐判定 (私聊且对方非机器人, getUser 异步判定; 逻辑见 HeaderCallGate)
    this.headerCallGate = new HeaderCallGate(
      () => Dialogs.getInstance().getSelected(),
      (v: boolean) => { this.headerCall = v; });
    // R15-37g: 顶栏语音聊天按钮显隐判定 (群/频道且 通话进行中 或 我可管理视频通话)
    this.voiceChatGate = new HeaderVoiceChatGate(
      () => Dialogs.getInstance().getSelected(),
      (v: boolean) => { this.headerVoiceChat = v; });
    // 启动即重判顶栏通话按钮 (深链直达会话时 onChanged 不会立即触发)
    this.refreshHeaderCall();
    this.refreshHeaderVoiceChat();
    NotificationCenter.getInstance().observe(TGEvent.OpenGlobalSearch, this.openGlobalSearchCb as () => void);
    // v3 返回栈 (契约 §2.1): BackDispatcher 接线 — 查询/执行钩子注册 (Index.onBackPress/
    // EntryAbility 双入口调 Dispatcher.handle, 本组件经 query 报状态、exec 执行动作;
    // 不再 observe(BackRequested) 自己协商 consumed, 总线订阅已删除)
    const backHooks: BackDispatcherHooks = {
      query: (): BackStateSnapshot => this.backQuery(),
      exec: (a: BackAction): void => { this.execBackAction(a); }
    };
    BackDispatcher.register(backHooks);
    this.backRegistered = true;
    // 聊天内浮层开关 → 返回键优先级 (手机 chat 模式浮层先关, 不退出聊天)
    NotificationCenter.getInstance().observe(TGEvent.ChatFloaterChange, this.chatFloaterCb as () => void);
    // R15-37g: 会话级 video chat 状态变化 → 重判头部语音聊天按钮显隐 (进行中实时点亮)
    NotificationCenter.getInstance().observe(TGEvent.GroupCallChatState, this.groupCallChatStateCb as () => void);
    // R24 33e-b: 礼物消息/礼物码 → 打开领取面板
    NotificationCenter.getInstance().observe(TGEvent.OpenGiftPanel, this.openGiftCb);
    // R12 收口: 全屏故事查看器 (DialogsScreen 圆环/会话行头像环点击发布 318 → 本窗口根消费)
    NotificationCenter.getInstance().observe(TGEvent.OpenStories, this.openStoriesCb);
    // 多账号切换 → 重置本地 UI 状态 (Ready→Ready 不重建 MainWindow, 旧浮层/视图残留)
    NotificationCenter.getInstance().observe(TGEvent.SwitchAccount, this.switchCb as () => void);
    // 9F: 系统分享接收 (EntryAbility 解析 Want → ShareReceived → 弹 SharePickPanel)
    NotificationCenter.getInstance().observe(TGEvent.ShareReceived, this.shareReceivedCb as () => void);
    // 来电/接听 → 弹通话覆盖层 (EntryAbility CallOpen 事件)
    NotificationCenter.getInstance().observe(TGEvent.CallOpen, this.callOpenCb as () => void);
    // R29 FIX-B1: 历史回拨呼出 → 弹通话覆盖层并发起呼出 (HistoryPanel CallBackOpen 事件)
    NotificationCenter.getInstance().observe(TGEvent.CallBackOpen, this.callBackOpenCb as () => void);
    // 密码锁: 冷启动锁定 (passcodeHash 非空即锁) + 后台超时/立即锁 (EntryAbility/Ctrl+L 广播 LockNeeded)
    if (AppConfig.getInstance().passcodeHash.length > 0) {
      // R29 41-8/41-11: 冷启动锁定同步 appLocked 标记 (通知发布侧 41-8 据此脱敏)
      AppConfig.getInstance().appLocked = true;
      this.lockNeeded = true;
    }
    NotificationCenter.getInstance().observe(TGEvent.LockNeeded, this.lockCb as () => void);
    // 打开设置抽屉并直达子面板 (外部广播 TGEvent.OpenSettings, payload 含 page; 一次性跳转见 settingsInitialPage)
    NotificationCenter.getInstance().observe(TGEvent.OpenSettings, this.settingsOpenCb as () => void);
    // 连接状态 (断线可视化: 连接中/等待网络 指示) — 真源 SessionStore.connectionState
    // (store 构造时经 AuthFacade 向 TDLibService 持久订阅, 契约 §1.2 / REFERENCE §3.2),
    // 本组件 @Monitor 回流 connState, 不再直订 TDLibService; 此处只读现值完成初始同步
    this.connState = this.sessionStore.connectionState;
    // 聊天操作/文件拖放助手 (纯逻辑类, 构造注入 UI 上下文; getUIContext 需在 aboutToAppear 后调用)
    this.chatActions = new ChatActions(this.getUIContext(), (id: number) => { this.onSelectDialog(id); });
    this.fileDropHelper = new FileDropHelper(this.getUIContext());
    // R53 X18 接线: 多账号未读徽标 3s 轮询 (非活跃账号事件无 UI 分发, 46-5 快照静默更新;
    // 同 AccountSwitchPanel FIX-26-1 范式; 启动即刷一次, 轮询兜底非活跃账号变化)
    this.refreshMultiAccountUnread();
    this.unreadTimer = setInterval(() => {
      this.refreshMultiAccountUnread();
    }, 3000);
  }

  /** Ctrl+M — 窗口最小化 (tdesktop 快捷键)。
   *  getLastWindow 获取主窗口后 minimize (API 11+, 最小化后可从 dock/任务栏恢复);
   *  同步异常/异步失败均 toast 兜底。 */
  private minimizeWindow(): void {
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      window.getLastWindow(ctx).then((win: window.Window) => {
        win.minimize().catch(() => {
          this.getUIContext().getPromptAction().showToast({ message: rs('win_minimize_failed', '窗口最小化失败') });
        });
      }).catch(() => {
        this.getUIContext().getPromptAction().showToast({ message: rs('win_minimize_failed', '窗口最小化失败') });
      });
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: rs('win_minimize_failed', '窗口最小化失败') });
    }
  }

  /** Ctrl+W — 关闭窗口 (tdesktop 快捷键)。
   *  主窗口不可用 destroyWindow: 官方支持对象仅为"系统窗口、应用子窗口、全局悬浮窗和模态窗"
   *  (arkts-apis-window-Window.md destroyWindow<9+>; 主窗口调用预期 1300002 invalid window type),
   *  原"等效关闭应用窗口"实现每次按下必失败弹 toast。鸿蒙主窗口"关闭"语义的官方路径 =
   *  UIAbilityContext.terminateSelf() (销毁当前 UIAbility 结束进程, 与 Ctrl+Q 同链路);
   *  同步异常/异步失败均 toast 兜底。 */
  private closeWindow(): void {
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      // terminateSelf (common.AbilityKit): 主窗口"关闭"的官方路径 — destroyWindow 不支持
      // 主窗口 (见方法注释); 返回 Promise, 失败 reject → toast 兜底, 无子窗口需逐窗销毁
      ctx.terminateSelf().catch(() => {
        this.getUIContext().getPromptAction().showToast({ message: rs('win_close_failed', '窗口关闭失败') });
      });
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: rs('win_close_failed', '窗口关闭失败') });
    }
  }

  /** Ctrl+Q — 退出应用 (tdesktop 快捷键; terminateSelf 销毁当前 UIAbility 结束进程) */
  private terminateApp(): void {
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      ctx.terminateSelf().catch(() => {
        this.getUIContext().getPromptAction().showToast({ message: rs('exit_failed', '退出失败') });
      });
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: rs('exit_failed', '退出失败') });
    }
  }

  /** hashtag 等实体点击 → 全局搜索预填 + 聚焦 */
  private openGlobalSearchCb: (q: Object) => void = (q: Object) => {
    this.searchPrefill = String(q ?? '');
    this.searchFocusTick++;
  };

  /** 关闭模态浮层并复位设置直达子面板页 (单一出口 — 除 onCloseSharePick 外所有关模态路径共用)。
   *  直达页是一次性消费 (SettingsPanel.aboutToAppear), 不在任何关闭路径复位的话,
   *  下次普通打开设置 (Ctrl+,/汉堡菜单) 会残留跳转到上次的直达子面板 */
  private closeModal(): void {
    this.modalPage = '';
    this.settingsInitialPage = '';
    // X16: 新建聊天直达模式/搜索日期入口随浮层关闭复位 (防下次普通打开残留直达/日期展开)
    this.newChatMode = 0;
    this.chatSearchFocusDate = false;
  }

  /** 密码锁: 立即上锁 (Ctrl+L / EntryAbility 后台超时 LockNeeded → 遮挡层)。
   *  与 Index 原 lockCb 同语义 (passcodeHash 空时无效果); 关闭 UI 浮层对标 tdesktop 锁定副作用
   *  "关闭附加窗口" (PC_54 三-74; 通话覆盖层保留, 解锁后仍可操作)。 */
  private lockCb: (...args: Object[]) => void = () => {
    if (AppConfig.getInstance().passcodeHash.length > 0) {
      // R29 41-11: 手动锁/后台超时锁同步 appLocked 标记 (SCREEN_OFF 订阅与冷启动锁定同款置位)
      AppConfig.getInstance().appLocked = true;
      this.lockNeeded = true;
      this.closeModal();
      this.showInfoOverlay = false;
    }
  };

  /** 外部请求打开设置抽屉 (TGEvent.OpenSettings, payload 含 page → 直达子面板, 如 'privacy')。
   *  直达页暂存于 settingsInitialPage, 抽屉打开时 SettingsPanel.aboutToAppear 一次性消费; 关闭抽屉复位。 */
  private settingsOpenCb: (data: Object) => void = (data: Object) => {
    let page: string = '';
    try {
      if (typeof data === 'string') {
        page = data;
      } else {
        const d = data as Record<string, Object>;
        page = (d['page'] as string) ?? '';
      }
    } catch (e) {
      page = '';
    }
    this.settingsInitialPage = page;
    this.modalPage = 'settings';
  };

  /** v3 返回栈 (契约 §2.1): BackDispatcher 分层输入快照 — 全部真源查询, 禁止粘滞布尔
   *  (chatFloaterOpen/settingsSubPanelOpen/viewerPath.length 已废), 且禁止在查询内执行
   *  动作 (副作用) — 动作一律经 execBackAction 执行。aboutToAppear 注册,
   *  Dispatcher.handle() 每次同步调用; 层 0-10 决策在 commons/core/.../service/
   *  BackDispatcher.ets, 本方法只报状态。
   *  层注释见 BackStateSnapshot 字段说明; 查看器归 MediaViewerSession (第 3 层, R64-V3
   *  去直连: 本快照报 viewerOpen, 动作走 exec 'closeViewer', Dispatcher 不再直读单例)。 */
  private backQuery(): BackStateSnapshot {
    return {
      locked: this.lockNeeded,
      callOpen: this.showCall,
      // 第 3 层 (R64-V3 去直连): 媒体查看器真源快照 — BackDispatcher 不再直连
      // MediaViewerSession 单例, 改经本查询报 isOpen (动作走 exec 'closeViewer')
      viewerOpen: MediaViewerSession.getInstance().isOpen,
      storyViewerOpen: this.showStoryViewer,
      webAppOpen: isWebAppOpen(),
      // 第 5 层: 纯查询 (isWebAppOpen) — WebAppPanel.handleBack 三路合一 (BackButton→emit /
      // 可后退→backward / 否则→closePanel 自动关面板) 由 exec('webBack')→webAppBack()
      // 执行; 旧实现 webAppBack() 在查询内执行动作 (副作用): 任意层 (锁屏/查看器/故事)
      // 消费的返回也会误执行 WebApp 后退/关闭, 且返回键被其他层消费时动作仍被执行 —
      // 第 2 波 R1 收口: 查询只判开闭 (面板挂载即视为可后退消费, 恒走 webBack 分支)
      webAppCanGoBack: isWebAppOpen(),
      // 第 6 层: 模态路由 (modalPage 互斥单值) + 设置抽屉子面板 (SettingsPanel 查询) +
      // Composer 域 bindSheet (附件菜单/表情/贴纸/GIF/附件确认框/定时, hasComposeSheetOpen 查询);
      // 转发/投票/位置面板已迁 HistoryPanel 根 (R57) → 归第 7 层 chatOverlayOpen。
      // 关闭: R2 已导出 closeComposeSheets — execBackAction 'closeSheet' 按 hasComposeSheetOpen
      // → hasSettingsSubPanel → modalPage 优先级一次只关一层; 系统返回由框架 bindSheet 自行
      // 收起 (L0 防御), in-app 入口 (Esc/←/左缘) 与系统返回同动作 (契约 §2.1 三条入口同一函数)
      sheetOpen: this.modalPage !== '' || hasSettingsSubPanel() || hasComposeSheetOpen(),
      // 第 7 层: 聊天内浮层 (HistoryPanel 导出查询: 多选/菜单/资料/反应/日期/转发/群通话…) +
      // 手机详情覆盖层
      chatOverlayOpen: isAnyChatOverlayOpen() || this.showInfoOverlay,
      // 第 7.5 层 (V4 契约 2.3 规则 7): 归档视图打开 — DialogsScreen.showArchived 真源查询
      // (系统返回/左缘右滑在归档视图关归档回主列表, 不关整个会话列)
      archiveOpen: hasArchiveViewOpen(),
      showLeft: this.colState().showLeft,
      viewMode: this.viewMode,
      // 第 0 层: 本窗口可知的系统 Sheet — 设置面板手机形态 bindSheet LARGE (与
      // MainWindowOverlays.onModalPageChanged/onForceSingleChanged 的 settingsSheetOpen
      // 同步条件一致: modalPage==='settings' && forceSingle)
      systemSheetOpen: this.modalPage === 'settings' && this.layoutCtrl.forceSingle,
    };
  }

  /** 多账号切换 → 关闭所有浮层 + 手机模式回会话列表 (数据层已由 AccountManager 重置) */
  private switchCb: (index: Object) => void = (index: Object) => {
    // 单一 modalPage 清空即关闭全部互斥模态 (直达页一并复位, 防下账号打开设置残留跳转)
    this.closeModal();
    this.showInfoOverlay = false;
    // 切号时关闭通话覆盖层 (CallController 为进程级单例且无 dispose; 通话状态由 TDLib updateCall 事件驱动, 跨账号通话边界待 R2-6)
    this.showCall = false;
    this.chatFloaterOpen = false;
    // v3 契约 §2.1 第 4 层: 切号复位故事 Cover (showStoryViewer 残留 → 新账号点圆环时
    // 旧 Cover 未关/在途异步复活; 与 execBackAction 'closeStories' 同款作废在途打开)
    this.showStoryViewer = false;
    this.storyViewerSession++;
    this.searchPrefill = '';
    this.viewMode = 'dialogs';
    this.selectedTitle = '';
    // P0 打开链 (契约 REFACTOR §4.2): 切号复位打开链真源 — UiStore.reset 清 selectedChatId/
    // generation/jumpMessageId (不重订阅; HistoryPanel @Monitor 收到 0 → 不 open 旧账号会话)
    UiStore.getInstance().reset();
    // AccountManager.switchTo → Dialogs.dispose() 会清空全部监听器 (含本组件的 onChangeCb),
    // 而 Ready→Ready 切号不重建 MainWindow → 必须在此重注册, 否则切号后点会话中栏永不更新
    Dialogs.getInstance().onChanged(this.onChangeCb);
    this.lastSelectedForOpen = 0;
    // F029: 切号复位 loadedOnce (新账号会话 id 独立, 防旧标记误挡新账号空会话重开)
    this.lastLoadedSid = 0;
    // fanout 分歧仲裁基线随切号复位 (UiStore.reset 代次归零; Dialogs.reset 选中归零)
    this.lastUiStoreGen = UiStore.getInstance().generation;
    this.lastFanoutSid = 0;
    // R26-C6a: 非空断言清理 — 判定门守卫 (aboutToAppear 已创建, 兜底跳过)
    if (this.headerCallGate) { this.headerCallGate.reset(); }
    if (this.voiceChatGate) { this.voiceChatGate.reset(); }
    this.totalUnread = 0;
    this.refreshHeaderCall();
    this.refreshHeaderVoiceChat();
    // FIX-24b: 切号复位收藏夹子区按钮显隐 (新账号 me 不同)
    this.refreshSavedTopicsVisible();
    // R53 Y04: 切号瞬间立即重算多账号未读徽标 (Dialogs.reset → getTotalUnread=0,
    // 46-5 快照的非活跃账号未读即时可见; 3s 轮询继续兜底后续变化)
    this.refreshMultiAccountUnread();
  };

  /** 9F: 系统分享接收 (EntryAbility ShareReceived 广播 text/file uri → 打开 SharePickPanel) */
  private shareReceivedCb: (content: Object) => void = (content: Object) => {
    const text = String(content);
    if (text.length === 0) return;
    // 判断是文本还是文件 uri (file:// 开头=文件)
    this.shareIsText = !text.startsWith('file://');
    this.shareContent = text;
    this.modalPage = 'sharePick';
  };

  /** 来电/接听 → 弹通话覆盖层 (CallOpen 事件参数 {peerId,peerName,isVideo}) */
  private callOpenCb: (ctx: Object) => void = (ctx: Object) => {
    try {
      const c = ctx as Record<string, Object>;
      this.callPeerId = (c['peerId'] as number) ?? 0;
      this.callPeerName = (c['peerName'] as string) ?? '';
      this.callIsVideo = (c['isVideo'] as boolean) ?? false;
      if (this.callPeerId > 0) {
        // A5 (第 3 波): 来电收模态浮层 — 手机形态设置 Sheet (bindSheet LARGE, 系统弹层恒置顶)
        // 会视觉压住 CallScreen (BackDispatcher L2 挂断优先于 L5, 用户看不见通话界面);
        // zIndex 仅能解决 WebAppPanel (R1), 系统弹层无法 zIndex → 必须主动 closeModal。
        // 来电打断会话属正常 UX, 挂断后不恢复 Sheet (用户可重开; 与通话结束 Sheet 恢复的
        // UserProfilePanel 场景不同, Sheet 关闭成本低)。closeModal 复位 modalPage 后
        // MainWindowOverlays @Monitor('modalPage') 同步 settingsSheetOpen=false → bindSheet 收起。
        // W20 (第 4 波): 来电同样收 Composer 域系统 Sheet — 附件菜单/表情/贴纸/GIF/附件确认框/
        // 定时均为 bindSheet (系统弹层恒置顶), 开着时来电同样视觉压住 CallScreen; closeComposeSheets
        // 为 R2 导出 (L6 closeSheet 分支同款关闭器, 无实例挂载时 no-op)。「一次只关一层」
        // (契约 §2.1) 面向返回键逐层; 来电打断是例外场景, 可全收: 先 Composer Sheet 后 modalPage
        // (与 execBackAction 'closeSheet' 分支同序)。
        // 上升沿 (!showCall) 守卫防重复: 通话期间后续 CallOpen 广播 (状态同步/同会话重复) 不再
        // 重关; 挂断后不恢复 (A5 语义)。
        // E''31 (第 5 波终查): 来电同收窗口根 Cover — 故事 Cover 与媒体查看器 Cover 同为
        // bindContentCover 系统弹层 (恒置顶, zIndex 仅能解决条件渲染的 WebAppPanel R1),
        // 开着时来电同样视觉压住 CallScreen (与 A5 设置 Sheet / W20 Composer Sheet /
        // L2 资料 Sheet 同族)。复位语义与既有关闭路径同款: 故事 → showStoryViewer=false +
        // storyViewerSession++ 作废在途 ensureSource (同 exec 'closeStories'/onWillDismiss/
        // switchCb 三路); 媒体 → MediaViewerSession.close() (@Monitor 回流 coverOpen 收
        // Cover, 同 Dispatcher L3/内容 onClose 路径; MediaViewer.aboutToDisappear 停
        // MediaPlayer, 无播放残留)。挂断后不恢复 (A5 语义: 来电打断属正常 UX, 用户可重开)。
        if (!this.showCall) {
          if (hasComposeSheetOpen()) {
            closeComposeSheets();
          }
          if (this.modalPage !== '') {
            this.closeModal();
          }
          if (MediaViewerSession.getInstance().isOpen) {
            MediaViewerSession.getInstance().close();
          }
          if (this.showStoryViewer) {
            this.showStoryViewer = false;
            this.storyViewerSession++;
          }
        }
        this.showCall = true;
      }
    } catch (e) {
      // 参数解析失败忽略
    }
  };

  /** R29-FIX-B2: showCall 切换 → CallController 订阅/退订。
   *  订阅即触发一次 emit (setListener 尾随广播) → 覆盖层打开瞬间 callIsVideo 即与
   *  控制器最新 info.isVideo 对齐 (来电 CallOpen 载荷/呼出入参仅是初值, 信令推进后
   *  以本订阅回流为准)。退订时机: 覆盖层关闭/挂断/切号/启动失败 (showCall=false)
   *  与组件销毁 (aboutToDisappear 兜底)。守卫防 toggle 误退订 (见 callListened) */
  @Monitor('showCall')
  private onShowCallChange(): void {
    const ctl = CallController.getInstance();
    if (this.showCall && !this.callListened) {
      this.callListened = true;
      ctl.setListener(this.callListener);
    } else if (!this.showCall && this.callListened) {
      this.callListened = false;
      ctl.setListener(this.callListener);
    }
  }

  /** SessionStore 连接状态变化 → 连接徽章 (契约 §1.2 / REFERENCE §3.2: 连接条读 store,
   *  不再直订 TDLibService; 同 LoginScreen.onConnectionStateChanged 范式; monitor 同值不触发,
   *  终值回流仅经本通道) */
  @Monitor('sessionStore.connectionState')
  private onConnectionStateChanged(): void {
    this.connState = this.sessionStore.connectionState;
  }

  /** 查看器 Cover 合成开关回流 (R1/C9 P0): showStoryViewer / mediaViewerSession.isOpen 任一
   *  true → coverOpen=true (故事与媒体互斥开合, 同一时刻至多一个为真)。close 各调用路径
   *  (Dispatcher 直调 / 内容组件 onClose / onWillDismiss) 统一经真源变更驱动收 Cover;
   *  双向绑定侧 (系统手势关闭 → onWillDismiss → action.dismiss + 显式复位真源) 防「状态机
   *  在、画面缺」挂载异常形态。同值不触发 (@Monitor 语义)。 */
  @Monitor('mediaViewerSession.isOpen')
  private onViewerSessionOpenChange(): void {
    this.coverOpen = this.mediaViewerSession.isOpen || this.showStoryViewer;
  }

  @Monitor('showStoryViewer')
  private onStoryViewerOpenChange(): void {
    this.coverOpen = this.showStoryViewer || this.mediaViewerSession.isOpen;
  }

  /** waiting 态『重试』—— 重置连接指示并触发 TDLib 探活重连。
   *  TDLibService 无 reconnect/reset API (缺口): 用 getApplicationConfig 探活 (未授权也可调,
   *  需服务端往返, 见下方 R2-C03 批注),
   *  挂起请求驱动 TDLib 建立/恢复网络连接; 网络恢复即返回且 updateConnectionState 回流 ready。 */
  private retryConnection(): void {
    // 1) 立即重置指示: 橙色"连接中…" (真实状态随后由 TDLib 连接回调回流覆盖)
    this.connState = 'connecting';
    // 2) 探活重连 (10s 超时: 仍不可达快速回到 waiting, 保留重试入口)
    // R2-C03: help_getConfig 是 MTProto 层方法, td_json 客户端不可达 (td_api.tl 无此方法);
    //   改用 getApplicationConfig (td_api.tl:15989, "Returns application config, provided by
    //   the server. Can be called before authorization") — 需服务端往返, 网络恢复才返回,
    //   天然承担探活语义; 返回值 JsonValue 此处不消费, 仅用 Promise 完成/超时判定。
    //   不用 getOption (td_api.tl:15453): 本地读选项值可同步返回, 无网络往返, 无法探活。
    //   R53 Y02b: 收敛至 TDLibService.getApplicationConfig 封装 (超时 10s 保持原语义)
    TDLibService.getInstance().getApplicationConfig(10000).then(() => {
      this.connState = TDLibService.getInstance().getConnectionState();
    }).catch(() => {
      this.connState = TDLibService.getInstance().getConnectionState();
      this.getUIContext().getPromptAction().showToast({ message: rs('conn_still_unavailable', '连接仍不可用，请检查网络或代理') });
    });
  }

  aboutToDisappear(): void {
    // 窗口宽度同步: 取消在途重试定时器 (防组件销毁后定时器回调访问已释放的 UI 上下文, 见 WindowWidthSync.dispose)
    if (this.widthSync) {
      this.widthSync.dispose();
    }
    // 24-5: 取消保存到收藏夹提示 3s 自动消失定时器 (防组件销毁后回调写已卸载组件的 @State)
    if (this.savedToastTimer > 0) {
      clearTimeout(this.savedToastTimer);
      this.savedToastTimer = 0;
    }
    // R53 X18: 清理多账号未读 3s 轮询定时器 (防组件销毁后定时器回调写已卸载组件的 @State)
    if (this.unreadTimer >= 0) {
      clearInterval(this.unreadTimer);
      this.unreadTimer = -1;
    }
    Dialogs.getInstance().removeListener(this.onChangeCb);
    NotificationCenter.getInstance().remove(TGEvent.OpenGlobalSearch, this.openGlobalSearchCb as () => void);
    // v3 返回栈: Dispatcher 注销 (防销毁后静态入口仍持有本组件钩子)
    if (this.backRegistered) {
      this.backRegistered = false;
      BackDispatcher.unregister();
    }
    NotificationCenter.getInstance().remove(TGEvent.ChatFloaterChange, this.chatFloaterCb as () => void);
    NotificationCenter.getInstance().remove(TGEvent.GroupCallChatState, this.groupCallChatStateCb as () => void);
    // R24 33e-b: 礼物面板订阅退订
    NotificationCenter.getInstance().remove(TGEvent.OpenGiftPanel, this.openGiftCb);
    // R12 收口: 全屏故事查看器订阅退订
    NotificationCenter.getInstance().remove(TGEvent.OpenStories, this.openStoriesCb);
    NotificationCenter.getInstance().remove(TGEvent.SwitchAccount, this.switchCb as () => void);
    NotificationCenter.getInstance().remove(TGEvent.ShareReceived, this.shareReceivedCb as () => void);
    NotificationCenter.getInstance().remove(TGEvent.CallOpen, this.callOpenCb as () => void);
    NotificationCenter.getInstance().remove(TGEvent.CallBackOpen, this.callBackOpenCb as () => void);
    NotificationCenter.getInstance().remove(TGEvent.LockNeeded, this.lockCb as () => void);
    NotificationCenter.getInstance().remove(TGEvent.OpenSettings, this.settingsOpenCb as () => void);
    // R49-F88: 代理状态刷新订阅退订 (见 aboutToAppear 订阅注释, 防已销毁组件收广播写 @State)
    NotificationCenter.getInstance().remove(TGEvent.ProxyApplied, this.proxyStateCb);
    NotificationCenter.getInstance().remove(TGEvent.ProxyModeChanged, this.proxyStateCb);
    NotificationCenter.getInstance().remove(TGEvent.ProxyStateChanged, this.proxyStateCb);
    // R29-FIX-B2: 覆盖层展示期间窗口被销毁 → 退订通话状态监听 (setListener 同实例 = 退订;
    // 防已销毁组件仍收广播写 @State)
    if (this.callListened) {
      this.callListened = false;
      CallController.getInstance().setListener(this.callListener);
    }
  }

  /** 布局输入变更 → 单一真源重算 (L1: recompute 同步执行, 保证 onChangeCb/子组件读取前 layout 已最新;
   *  所有布局输入变更点调用: windowWidth/三列宽 setWidth、形态标记 onFlags、infoVisible/rightVisible 切换、
   *  aboutToAppear 首帧。纯函数幂等, 重复调用无副作用) */
  private syncLayout(): void {
    this.layoutCtrl.recompute(this.windowWidth, this.leftWidth, this.infoWidth, this.extWidth, this.infoVisible, this.rightVisible, this.isLargeScreen);
  }

  /** 连续缩放核心: 由窗口宽度推导各列是否显示 (tdesktop 行为)。
   *  计算单一真源已收敛至 LayoutController (本组件 recompute 原子赋值, MainWindowColumns 经 @Param 读同源,
   *  消除原父/子各算一次 computeColumnLayout 的跨帧双真源竞态; 阈值/常量见 WindowLayout)。
   *  widthOk* 表示"宽度足够", 与用户手动收起 (infoVisible/rightVisible) 无关:
   *  手动收起后窗口拉宽不会自动恢复 (tdesktop 行为), 但展开按钮始终可见。 */
  private colState(): ColumnLayoutState {
    // S1 修复: 不再在读取路径内 syncLayout (布局输入变更点均已显式调用: windowWidth/三列宽
    // setWidth、onFlags、infoVisible/rightVisible 切换、aboutToAppear 首帧 — 见 syncLayout 调用点)。
    // 纯读取, 消除 build/高频路径修改 @Observed 状态导致的计划外重渲染。
    const l = this.layoutCtrl;
    return {
      showLeft: l.showLeft, showInfo: l.showInfo, showExt: l.showExt,
      widthOkInfo: l.widthOkInfo, widthOkExt: l.widthOkExt, colCount: l.mode as number
    };
  }

  /** 顶栏标题/头像点击 (L2: 全列数可点; 详情承载目标由单一真源 detailTarget 决定:
   *  1栏→覆盖层 (同 Android) / 2栏宽度足够→展开详情列, 否则覆盖层 / 3-4栏收起态→重新展开详情列) */
  private onTitleClick(): void {
    this.syncLayout();
    if (this.layoutCtrl.detailTarget === 'column') {
      this.infoVisible = true;
      AppStorage.set<boolean>('pc_info_visible', true);
      // 展开详情列后立即重算: 子组件读到的 showInfo 紧跟本次变更, 不跨帧
      this.syncLayout();
    } else {
      this.showInfoOverlay = true;
    }
  }

  /** P0 打开链 (契约 REFACTOR §4.2): 打开会话唯一入口收敛 — UiStore.openChat 置真源
   *  (+generation, 同会话重复打开也生效), Dialogs.select 对齐数据层选中 (列表高亮/InfoPanel/
   *  标题 fanout), 手机 1 栏切聊天视图。中栏历史加载由 build 读真源 → prop 链 →
   *  HistoryPanel @Monitor 驱动, 本方法不负责加载。 */
  private openChatViaUiStore(chatId: number, messageId: number, reason: string): void {
    // 只拒 0 (未选中哨兵): Telegram chat_id 群/频道为负数, <= 0 会拒掉群/频道
    // (与 UiStore.openChat 守卫对齐, 见契约 REFACTOR §4.2 与第 1 波主控修复)
    if (chatId === 0) return;
    UiStore.getInstance().openChat(chatId, messageId, reason);
    Dialogs.getInstance().select(chatId);
    if (!this.colState().showLeft) {
      this.viewMode = 'chat';
    }
  }

  private onSelectDialog(id: number): void {
    // L5 重建 → P0 打开链: 收敛为 UiStore.openChat 唯一入口 (真源先行, 数据层 select 其次)
    this.openChatViaUiStore(id, 0, 'select');
  }

  /** 打开Saved Messages (消息书签) */
  private openSavedMessages(): void {
    TDLibService.getInstance().createSavedMessagesChat().then((chat) => {
      const chatId = chat['id'] as number;
      if (chatId) {
        this.onSelectDialog(chatId);
      }
    }).catch((err: Error) => {
      L.error('openSavedMessages failed: %{public}s', err.message);
    });
  }

  /** 24-5: 点击完成提示 → 打开收藏夹并关闭浮层 (PC 可点击 toast 跳转语义) */
  private onSavedToastTap(): void {
    this.savedToastVisible = false;
    this.openSavedMessages();
  }

  /** 24-5: 浮层出现后 3s 自动消失 (PC toast 生命周期; 点击跳转提前关闭, 重复保存刷新计时) */
  @Monitor('savedToastVisible')
  private onSavedToastVisible(): void {
    if (this.savedToastVisible) {
      if (this.savedToastTimer > 0) {
        clearTimeout(this.savedToastTimer);
        this.savedToastTimer = 0;
      }
      this.savedToastTimer = setTimeout(() => {
        this.savedToastTimer = 0;
        this.savedToastVisible = false;
      }, 3000);
    }
  }

  /** v3 返回栈 (契约 §2.1): Esc 已并入 BackDispatcher (三条入口 — 系统返回/顶栏 ←/Esc —
   *  同一函数, 'inapp' 入口跳过层 0 主动关层, 见 @tgoh/core BackDispatcher 头部注释; 旧
   *  onEscape/decideEscape 双决策已删除)。本方法只执行 Dispatcher 产出的动作
   *  (Dispatcher 只决策不执行; 返回该动作是否消费)。
   *  层对应: L2 hangupCall / L4 closeStories / L5 webBack·closeWebApp / L6 closeSheet /
   *  L7 closeChatOverlay / L8 exitChat / L9 clearSelection; closeModal/closeInfoOverlay/
   *  consume 为模态与多栏兜底。动作全部幂等或带守卫, 由 Dispatcher 分层保证一次只关一层。 */
  private execBackAction(a: BackAction): boolean {
    switch (a) {
      case 'hangupCall': {
        // 通话覆盖层最高优先级 (Esc 挂断并关闭)
        this.showCall = false;
        // 来电时 Esc 拒接 (isBusy=true)
        const callInfo = CallController.getInstance().getInfo();
        CallController.getInstance().hangUp(rs('call_hung_up', '已挂断'), callInfo.phase === CallPhase.Incoming).catch(() => {});
        return true;
      }
      case 'closeModal':
        this.closeModal();
        return true;
      case 'closeInfoOverlay':
        this.showInfoOverlay = false;
        return true;
      case 'exitChat':
        // 手机 1 栏退出聊天回列表 — 只切视图不关会话 (返回列表保留会话语义:
        // 选中会话保留, 列表高亮/中栏上下文不丢, 再点同会话经 UiStore.openChat 重开;
        // 与 Android 返回列表保留会话一致, 同 BackDispatcher 头部批注)。关闭会话走
        // 'clearSelection' (UiStore.closeChat) 路径。不得在本分支 closeChat: 否则退出后
        // 任意 fanout 经 onChangeCb 仲裁 (genChanged && sid 未变 → Dialogs.select(0))
        // 会把列表高亮/标题清空, 与产品意图 (Android 保留选中) 相悖
        this.viewMode = 'dialogs';
        return true;
      case 'clearSelection':
        // 平板/2in1 多栏返回: 清选中会话回列表态 (Dispatcher 第 9 层; 手机模式兜底回 dialogs)
        // P0 打开链: 真源先行复位 (UiStore.closeChat 置 0 + generation++; HistoryPanel @Monitor 收到 0 → 不 open)
        UiStore.getInstance().closeChat();
        Dialogs.getInstance().select(0);        // 同步关闭消息区显示态 → 中栏回空态 (与未选会话的 TGEmptyChatState 空态一致;
        // 原缺失: 清选中后中栏残留上一会话消息/标题)
        History.getInstance().close();
        if (!this.colState().showLeft) {
          this.viewMode = 'dialogs';
        }
        return true;
      case 'closeStories':
        // L4: 关故事 Cover (与 storyViewerBuilder onClose 同款复位: 作废在途打开,
        // 防快速开合/切会话后旧异步结果复活)
        this.showStoryViewer = false;
        this.storyViewerSession++;
        return true;
      case 'closeViewer':
        // L3 (R64-V3 去直连): 关媒体查看器 — BackDispatcher 不再直连 MediaViewerSession
        // 单例, 动作经本钩子执行 (与 callOpenCb 来电收 Cover / 内容 onClose 同款;
        // @Monitor 回流 coverOpen 收 Cover, MediaViewer.aboutToDisappear 停 MediaPlayer)
        MediaViewerSession.getInstance().close();
        return true;
      case 'webBack':
        // L5: 真实动作 — webAppBack() 委托 WebAppPanel.handleBack 三路合一:
        // BackButton→__tgohEmit('backButtonClicked') / canGoBack→backward / 否则→closePanel
        // 自动关面板, 命中即消费返回 true。查询侧 (backQuery) 已改为纯 isWebAppOpen(),
        // 动作唯一落点在本分支 (第 2 波 R1 收口, 防任意层消费的返回误执行 WebApp 动作);
        // 面板已开但实例未注册的竞态 (isOpen 置位而 webAppPanelInstance 空) →
        // webAppBack() 返回 false → 兜底强制关面板 (与 closeWebApp 同款)
        if (!webAppBack()) {
          WebAppPanelState.instance.isOpen = false;
        }
        return true;
      case 'closeWebApp':
        // L5 兜底: 强制关面板 — 正常路径由 webAppBack→closePanel 复位 isOpen 并卸载组件,
        // 本分支服务「isOpen 置位但面板实例未注册」的竞态形态 (见 WebAppPanel.ets 单实例契约)
        WebAppPanelState.instance.isOpen = false;
        return true;
      case 'closeSheet':
        // L6: 一次只关一层 — Composer 域 Sheet 优先 (hasComposeSheetOpen 查询 →
        // closeComposeSheets 复位附件/表情/贴纸/GIF/附件确认框/定时, R2 已导出),
        // 其次设置抽屉子面板 (SettingsPanel 查询/关闭), 最后模态路由 (modalPage 互斥单值,
        // closeModal 一并复位直达标志/新建模式/日期入口)。系统返回由框架 bindSheet 自行
        // 收起 (L0 防御), in-app 入口 (Esc/←/左缘) 走本分支同动作 (契约 §2.1 三条入口同一函数)
        if (hasComposeSheetOpen()) {
          closeComposeSheets();
        } else if (hasSettingsSubPanel()) {
          closeSettingsSubPanel();
        } else {
          this.closeModal();
        }
        return true;
      case 'closeChatOverlay':
        // L7: 一次只关一层 — 手机详情覆盖层优先 (与旧 decideBack 分层一致), 其次
        // HistoryPanel 聊天内浮层 (closeChatOverlay 按原 backCb 顺序逐层关闭)
        if (this.showInfoOverlay) {
          this.showInfoOverlay = false;
        } else {
          closeChatOverlay();
        }
        return true;
      case 'closeArchive':
        // L7.5 (V4 契约 2.3 规则 7): 归档视图 → 关归档回主列表 (toggleArchive 收起 +
        // 退出多选; 面板未挂载时 closeArchiveView no-op)
        closeArchiveView();
        return true;
      case 'consume':
        // F8: 多栏无选中会话时消费返回键/Esc (仅消费不动作, 防落系统双击退出;
        // Dispatcher 第 9 层无选中分支) 
        return true;
      default:
        return false;
    }
  }

  /** ↑/↓ 切换会话 (tdesktop: 会话列表方向键导航) */
  private selectRelative(delta: number): void {
    const list = Dialogs.getInstance().getList();
    if (list.length === 0) return;
    let idx = list.findIndex((d: TGDialog): boolean => d.id === Dialogs.getInstance().getSelectedId());
    if (idx < 0) idx = 0;
    idx = Math.max(0, Math.min(list.length - 1, idx + delta));
    this.onSelectDialog(list[idx].id);
    // 滚动联动已实现: DialogsScreen.onChangeCb 监听选中变化 → scrollToSelected 延迟 50ms 滚到目标行
    // (List 组内行用 scrollToItemInGroup 定位), 视口外选中也会自动滚动; 行高亮/选中态由本处 select
    // 触发 notifyNow fanout 即时生效。
  }

  /** Ctrl+Alt+Home — 选中会话列表第一个会话 (tdesktop 快捷键; 仿 selectRelative 取绝对下标 0) */
  private selectFirst(): void {
    const list = Dialogs.getInstance().getList();
    if (list.length === 0) return;
    this.onSelectDialog(list[0].id);
  }

  /** Ctrl+Alt+End — 选中会话列表最后一个会话 (tdesktop 快捷键; 仿 selectRelative 取绝对下标 length-1) */
  private selectLast(): void {
    const list = Dialogs.getInstance().getList();
    if (list.length === 0) return;
    this.onSelectDialog(list[list.length - 1].id);
  }

  /** 全局按键处理 (挂根 Stack)。返回 true 表示消费, 不再向子组件传递。
   *  按键组合判断见 ShortcutManager.handle, 此处仅执行动作。 */
  private onGlobalKey(event: KeyEvent): boolean {
    // R26-C6a: 非空断言清理 — shortcuts 局部守卫 (极早期未创建时按键不消费)
    const s = this.shortcuts;
    if (s === null) return false;
    const a = s.handle(event, this.lockNeeded);
    if (a === null) return false;
    switch (a.id) {
      case 'searchFocus': this.searchFocusTick++; return true;
      case 'chatSearch': this.modalPage = 'chatSearch'; return true;
      case 'chatSearchDate':
        // X16: Ctrl+D 按日期搜索 — 打开会话内搜索并展开高级筛选日期区 (chatSearchFocusDate
        // 由 ChatSearchPanel 挂载时一次性消费; closeModal 复位, 普通入口 (Ctrl+F/顶栏按钮)
        // 均显式复位该标志, 防误带日期展开)
        this.chatSearchFocusDate = true;
        this.modalPage = 'chatSearch';
        return true;
      case 'newChat':
        // X16: Ctrl+N 新建聊天 — 打开 NewChatPanel 主菜单 (直达模式复位防残留)
        this.newChatMode = 0;
        this.modalPage = 'newChat';
        return true;
      case 'newChatGroup':
        // X16: Ctrl+Shift+N 新建群组 — NewChatPanel 直达建群模式 (PanelMode.CreateGroup=1)
        this.newChatMode = 1;
        this.modalPage = 'newChat';
        return true;
      case 'newChatChannel':
        // X16: Ctrl+Shift+C 新建频道 — NewChatPanel 直达频道模式 (PanelMode.CreateChannel=3)
        this.newChatMode = 3;
        this.modalPage = 'newChat';
        return true;
      case 'contacts': this.modalPage = 'contacts'; return true;
      case 'muteToggle': {
        // 先查服务端最新静音态再取反 (本地 isMuted 可能陈旧/未回流, 直接取反会反向静音)
        const cid = Dialogs.getInstance().getSelectedId();
        // 只拒 0 (未选中): 群/频道 chat_id 为负, >0 会把群/频道 Ctrl+M 静音静默吞掉 (第 5 波同族清零遗留)
        if (cid !== 0) {
          TDLibService.getInstance().isChatMuted(cid).then((muted: boolean) => {
            // R26-C6a: 非空断言清理 — 异步回调内 chatActions 守卫 (兜底跳过)
            if (this.chatActions) { this.chatActions.setMuteFor(muted ? 0 : 2147483647); }
          }).catch(() => {
            // 查询失败: 回退本地态取反 (仍可操作)
            const d = Dialogs.getInstance().getSelected();
            if (d) {
              if (this.chatActions) { this.chatActions.setMuteFor(d.isMuted ? 0 : 2147483647); }
            }
          });
        }
        return true;
      }
      case 'minimize': this.minimizeWindow(); return true;
      case 'closeWindow': this.closeWindow(); return true;
      case 'terminate': this.terminateApp(); return true;
      case 'markRead': History.getInstance().markRead(); return true;
      case 'selectFirst': this.selectFirst(); return true;
      case 'selectLast': this.selectLast(); return true;
      case 'chatMenu':
        // Ctrl+\ — tdesktop 打开聊天菜单; 无等价菜单触发 API, 降级为会话详情覆盖层切换 (同点标题行为)
        this.showInfoOverlay = !this.showInfoOverlay;
        return true;
      case 'lock': NotificationCenter.getInstance().post(TGEvent.LockNeeded); return true;
      case 'settings': this.modalPage = 'settings'; return true;
      case 'selectIndex': {
        const idx: number = a.index ?? 0;
        // Ctrl+1..8 索引按置顶过滤 (与 ShortcutManager 语义一致: 第 N 个置顶会话,
        // 非置顶不占位; 原按全列表索引 → 无置顶时 Ctrl+1 选中列表第 2 行)
        const list = Dialogs.getInstance().getList().filter((d: TGDialog): boolean => d.isPinned);
        if (idx < list.length) {
          this.onSelectDialog(list[idx].id);
        }
        return true;
      }
      case 'openArchive':
        // R26-C6a: 非空断言清理 — chatActions 守卫 (兜底跳过)
        if (this.chatActions) { this.chatActions.openArchive(); }
        return true;
      case 'openSaved': this.openSavedMessages(); return true;
      case 'archiveToggle': {
        const d = Dialogs.getInstance().getSelected();
        if (d) {
          const isArchived: boolean = Dialogs.getInstance().isArchived(d.id);
          TDLibService.getInstance().toggleChatArchived(d.id, !isArchived).then(() => {
            this.getUIContext().getPromptAction().showToast({ message: isArchived ? rs('unarchived', '已取消归档') : rs('archived', '已归档') });
          }).catch(() => {
            this.getUIContext().getPromptAction().showToast({ message: rs('action_failed', '操作失败') });
          });
        }
        return true;
      }
      case 'pinToggle':
        // X16: Ctrl+Shift+P 置顶/取消置顶 (ChatActions.togglePinChat 自带服务端最新置顶态
        // 查询 + toast, 同 Ctrl+Shift+E archiveToggle 链)
        if (this.chatActions) { this.chatActions.togglePinChat(); }
        return true;
      case 'deleteChat':
        // X16: Ctrl+Backspace 删除当前会话 (ChatActions.deleteChat 自带确认对话框)
        if (this.chatActions) { this.chatActions.deleteChat(); }
        return true;
      case 'clearHistory':
        // X16: Ctrl+Shift+Delete 清除当前会话历史 (ChatActions.clearChatHistory 自带确认对话框)
        if (this.chatActions) { this.chatActions.clearChatHistory(); }
        return true;
      case 'fontDelta': {
        // X16: Ctrl+=/Ctrl++/Ctrl+- 消息字号 (AppConfig.fontSize 12..22 ±1, 同 ChatSettingsPanel
        // 滑杆域; save() 持久化; AppStorage tick 自增 → MessageBubble @StorageProp 重渲染;
        // 越界 (12/22) 静默忽略, 字号变化即反馈, 不 toast)
        const delta: number = a.delta ?? 1;
        const cfg = AppConfig.getInstance();
        const cur: number = cfg.fontSize >= 12 && cfg.fontSize <= 22 ? cfg.fontSize : 14;
        const next: number = Math.max(12, Math.min(22, cur + delta));
        if (next !== cur) {
          cfg.fontSize = next;
          cfg.save();
          const tick: number = (AppStorage.get<number>('chat_font_size_tick') ?? 0) + 1;
          AppStorage.setOrCreate<number>('chat_font_size_tick', tick);
        }
        return true;
      }
      // v3 契约 §2.1: Esc 与系统返回/顶栏 ← 同一入口 ('inapp' 跳过层 0 主动关层,
      // 与顶栏 ← 同款; 分层决策在 Dispatcher, 一次 Esc 只关最上层)
      case 'escape': return BackDispatcher.handle('inapp');
      case 'folderDelta': {
        // R29-45-3: Ctrl+Shift+↑/↓ 文件夹切换 → DialogsScreen (delta=0 为浮层哨兵, 消费方跳过)
        const delta: number = a.delta ?? 0;
        if (delta !== 0) {
          NotificationCenter.getInstance().post(TGEvent.FolderSwitchRequested, { 'kind': 'delta', 'value': delta } as Record<string, Object>);
        }
        return true;
      }
      case 'folderIndex': {
        // R29-45-3: Ctrl+Shift+1..8 文件夹组 → DialogsScreen (index=0 为浮层哨兵, 消费方跳过)
        const index: number = a.index ?? 0;
        if (index > 0) {
          NotificationCenter.getInstance().post(TGEvent.FolderSwitchRequested, { 'kind': 'index', 'value': index } as Record<string, Object>);
        }
        return true;
      }
      case 'showScheduled':
        // R29-45-3: Ctrl+Shift+S 打开定时消息列表 → HistoryPanel (无会话打开时无消费者, 按键已消费)
        NotificationCenter.getInstance().post(TGEvent.ShowScheduledRequested);
        return true;
      case 'selectRelative': {
        // R26-C6a: 非空断言清理 — delta 可选字段 ?? 0 兜底 (原 a.delta! 断言, 语义不变)
        const delta: number = a.delta ?? 0;
        if (delta !== 0) {
          this.selectRelative(delta);
        }
        return true;
      }
    }
    return true;
  }

  private currentChatId(): number {
    // P0 打开链: 生效会话 = 真源优先 (深链/通知已直调 UiStore, Dialogs 可能未跟随),
    // UiStore 空时回退 Dialogs (未迁移纯 select 兜底)
    const uiId = UiStore.getInstance().selectedChatId;
    if (uiId !== 0) return uiId;
    const d = Dialogs.getInstance().getSelected();
    return d ? d.id : 0;
  }

  /** 顶栏语音通话按钮显隐判定 (判定逻辑见 HeaderCallGate) */
  private refreshHeaderCall(): void {
    // R26-C6a: 非空断言清理 — 判定门守卫 (aboutToAppear 已创建, 兜底跳过)
    if (this.headerCallGate) { this.headerCallGate.refresh(); }
  }

  /** 顶栏语音聊天按钮显隐判定 (R15-37g; 判定逻辑见 HeaderVoiceChatGate) */
  private refreshHeaderVoiceChat(): void {
    // R26-C6a: 非空断言清理 — 判定门守卫 (aboutToAppear 已创建, 兜底跳过)
    if (this.voiceChatGate) { this.voiceChatGate.refresh(); }
  }

  /** 顶栏「子区」按钮显隐判定 (FIX-24b: 收藏夹会话 = 与自己的私聊;
   *  __tdUser.isSelf 未回填真实值, 用 Session me 同 id 判定, 同 HeaderCallGate 语义) */
  private refreshSavedTopicsVisible(): void {
    const d = Dialogs.getInstance().getSelected();
    let visible = false;
    if (d !== undefined && d.chatType === ChatType.Private && d.__tdUser !== undefined && d.__tdUser !== null) {
      const me = Session.getInstance().getMe();
      visible = me !== undefined && d.__tdUser.id === me.id;
    }
    if (visible !== this.showSavedTopics) {
      this.showSavedTopics = visible;
    }
  }

  /** 打开已保存消息子区列表 (FIX-24b: modalPage 路由 → MainWindowOverlays 'savedTopics' 分支) */
  private openSavedTopicsPanel(): void {
    this.modalPage = 'savedTopics';
  }

  /** 顶栏通话按钮 → 发起通话 (R27 L11d: isVideo=true 视频通话 (右键菜单「视频通话」项);
   *  取值守卫后复用 openCallOverlay 统一呼出链路) */
  private startHeaderCall(isVideo: boolean): void {
    const d = Dialogs.getInstance().getSelected();
    if (d === undefined || d.__tdUser === undefined || d.__tdUser === null) return;
    this.openCallOverlay(d.__tdUser.id, d.title, isVideo);
  }

  /** 呼出统一入口 (R29 FIX-B1): 挂载 CallScreen 覆盖层 + 发起 startCall — 顶栏呼出与
   *  历史回拨 (CallBackOpen 事件 → callBackOpenCb) 共用; 麦克风权限前置 (被拒 toast 不挂载),
   *  相机权限无需前置申请 — CallController.start 内部申请, 被拒不中止通话自动降级纯语音;
   *  发起失败收起覆盖层并 toast (callIsVideo 同步覆盖层 prop, 呼出后 CallScreen 经
   *  CallController 状态机显示「正在呼叫…」等待接听) */
  private openCallOverlay(peerId: number, peerName: string, isVideo: boolean): void {
    PermissionManager.getInstance().requestMicrophone().then((granted: boolean) => {
      if (!granted) {
        // R33 FIX-R6: 被拒引导 — 永久拒绝弹「去设置开启」确认框, 普通拒绝保持 toast
        PermissionManager.getInstance().showDeniedGuide('ohos.permission.MICROPHONE',
          rs('mic_permission_needed', '需要麦克风权限才能通话'));
        return;
      }
      this.callPeerId = peerId;
      this.callPeerName = peerName;
      this.callIsVideo = isVideo;
      this.showCall = true;
      CallController.getInstance().startCall(peerId, peerName, isVideo).then((ok: boolean) => {
        if (!ok) {
          this.showCall = false;
          this.getUIContext().getPromptAction().showToast({ message: rs('call_start_failed', '通话发起失败') });
        }
      });
    });
  }

  /** 历史回拨呼出 → 弹通话覆盖层并发起呼出 (CallBackOpen 事件参数 {peerId,peerName,isVideo},
   *  HistoryPanel.startCallBack 发布; 链路同 startHeaderCall — 复用 openCallOverlay,
   *  callIsVideo 对齐 R27-L11d 状态语义) */
  private callBackOpenCb: (ctx: Object) => void = (ctx: Object) => {
    try {
      const c = ctx as Record<string, Object>;
      const peerId = (c['peerId'] as number) ?? 0;
      const isVideo = (c['isVideo'] as boolean) ?? false;
      // 只拒 0 (未解析): 群/频道 peerId 为负 (chatId 红线, 契约 §0) — 历史回拨载荷
      // peerId 取 dlg.__tdUser.id (私聊正数) 或 dlg.id (群/频道负数), >0 会把群呼回拨
      // 静默丢弃; 符号分流留给 CallController (第 2 波闭环 #7, 与 HistoryPanel 侧同改)
      if (peerId !== 0) {
        this.openCallOverlay(peerId, (c['peerName'] as string) ?? '', isVideo);
      }
    } catch (e) {
      // 参数解析失败忽略
    }
  };

  /** 顶栏语音聊天按钮 → 打开群通话面板 (R15-37g; 318 式事件: MainWindow 发布,
   *  HistoryPanel 消费 → GroupCallPanel 挂载。进行中/定时 → start=false 加入;
   *  无活动 (仅可管理可见) → start=true 发起"开始语音聊天") */
  private openHeaderVoiceChat(): void {
    const d = Dialogs.getInstance().getSelected();
    if (d === undefined || (!d.isGroup && !d.isChannel)) return;
    // 无活动 → 组织者发起新通话; 有活动 → 加入 (chat.video_chat 缓存判定, 同 HeaderVoiceChatGate)
    const vc = GroupCallController.getInstance().getChatVideoChat(d.id);
    const active: boolean = vc !== undefined && (((vc['group_call_id'] as number) ?? 0) > 0 ||
      ((vc['has_participants'] as boolean) ?? false));
    NotificationCenter.getInstance().post(TGEvent.OpenGroupCall, {
      'chatId': d.id,
      'start': !active
    } as Record<string, Object>);
  }

  /** 主菜单聚合 (tdesktop 汉堡菜单: 设置/新建/联系人/归档; TGSidebarHeader onSettings 上抛)
   *  R61 (00-VERIFY P2): 替换系统 showActionMenu (仅文本、无图标、项距稀疏) →
   *  modalPage='mainMenu' 自绘浮层 (MainWindowOverlays 渲染, 图标+紧凑项距) */
  private openMainMenu(): void {
    this.modalPage = 'mainMenu';
  }

  /** R61: 主菜单项动作 (index: 0设置 1新建聊天 2联系人 3通话记录 4归档) */
  private onMainMenuPick(index: number): void {
    this.modalPage = '';
    if (index === 0) {
      this.modalPage = 'settings';
    } else if (index === 1) {
      // X16: 主菜单「新建聊天」→ 主菜单模式 (直达模式仅快捷键设置, 防残留)
      this.newChatMode = 0;
      this.modalPage = 'newChat';
    } else if (index === 2) {
      this.modalPage = 'contacts';
    } else if (index === 3) {
      // 通话记录面板 (modalPage='callLog' → MainWindowOverlays 分支渲染)
      this.modalPage = 'callLog';
    } else if (index === 4) {
      // R26-C6a: 非空断言清理 — chatActions 守卫 (兜底跳过)
      if (this.chatActions) { this.chatActions.openArchive(); }
    }
  }

  build() {
    Stack() {
      // ===== 分栏布局 (布局单一真源 layoutCtrl 下发, 其余展示状态 @Local/@Param 下发, 动作经回调上抛; 见 MainWindowColumns) =====
      MainWindowColumns({
        layoutCtrl: this.layoutCtrl,
        // 窗口宽度兜底 (S2: fresh install 无 pc_*_ratio 时, 窗口缩放经此 @Param 驱动本组件重渲染
        // → 重读 layoutCtrl → 列显隐跟随; @Observed 代理通知从唯一通道降级为锦上添花)
        windowWidth: this.windowWidth,
        viewMode: this.viewMode,
        leftWidth: this.leftWidth,
        extWidth: this.extWidth,
        infoWidth: this.infoWidth,
        infoVisible: this.infoVisible,
        rightVisible: this.rightVisible,
        totalUnread: this.totalUnread,
        selectedTitle: this.selectedTitle,
        subtitleTick: this.subtitleTick,
        headerCall: this.headerCall,
        // R15-37g: 顶栏语音聊天按钮显隐 + 点击 → 打开群通话面板
        headerVoiceChat: this.headerVoiceChat,
        // FIX-24b: 收藏夹会话顶栏子区按钮显隐 + 打开子区列表
        showSavedTopics: this.showSavedTopics,
        searchFocusTick: this.searchFocusTick,
        searchPrefill: this.searchPrefill,
        connState: this.connState,
        proxyActive: this.proxyActive,
        dragOver: this.dragOver,
        leftCtrl: this.leftCtrl,
        infoCtrl: this.infoCtrl,
        extCtrl: this.extCtrl,
        onSelect: (id: number) => { this.onSelectDialog(id); },
        onSettings: () => { this.openMainMenu(); },
        onSaved: () => { this.openSavedMessages(); },
        onNewChat: () => { this.newChatMode = 0; this.modalPage = 'newChat'; },
        onContacts: () => { this.modalPage = 'contacts'; },
        // R26-C6a: 非空断言清理 — 回调内 chatActions 守卫 (aboutToAppear 已创建, 兜底跳过)
        onOpenArchive: () => { if (this.chatActions) { this.chatActions.openArchive(); } },
        onOpenProxy: () => { this.modalPage = 'proxy'; },
        onRetryConnection: () => { this.retryConnection(); },
        onTitleClick: () => { this.onTitleClick(); },
        onOpenChatSearch: () => { this.chatSearchFocusDate = false; this.modalPage = 'chatSearch'; },
        onStartHeaderCall: () => { this.startHeaderCall(false); },
        onCallVideo: () => { this.startHeaderCall(true); },
        onOpenVoiceChat: () => { this.openHeaderVoiceChat(); },
        onOpenSavedTopics: () => { this.openSavedTopicsPanel(); },
        onMenuMute: (seconds: number) => { if (this.chatActions) { this.chatActions.setMuteFor(seconds); } },
        onMenuPin: () => { if (this.chatActions) { this.chatActions.togglePinChat(); } },
        onMenuClear: () => { if (this.chatActions) { this.chatActions.clearChatHistory(); } },
        onMenuDelete: () => { if (this.chatActions) { this.chatActions.deleteChat(); } },
        // 顶栏 ⋯ 菜单标为已读/未读 (MainWindowColumns 转发进 ChatColumn @Prop onMenuUnread)
        onMenuUnread: () => { if (this.chatActions) { this.chatActions.toggleMarkUnread(); } },
        onInfoCollapse: () => {
          this.infoVisible = !this.infoVisible;
          AppStorage.set<boolean>('pc_info_visible', this.infoVisible);
          this.syncLayout();
        },
        onExtCollapse: () => {
          this.rightVisible = !this.rightVisible;
          AppStorage.set<boolean>('pc_right_visible', this.rightVisible);
          this.syncLayout();
        },
        onInfoClose: () => {
          // 先关扩展列再关详情列: 窄 3 栏下关闭详情列时扩展列会自动弹出顶替
          this.rightVisible = false;
          this.infoVisible = false;
          AppStorage.set<boolean>('pc_info_visible', false);
          AppStorage.set<boolean>('pc_right_visible', false);
          this.syncLayout();
        },
        onInfoOpenSharedMedia: () => {
          this.rightVisible = true;
          AppStorage.set<boolean>('pc_right_visible', true);
          this.syncLayout();
          if (!this.colState().widthOkExt) {
            // 窗口不够宽无法显示 4 栏: 提示 (宽屏下才有扩展列)
            this.getUIContext().getPromptAction().showToast({ message: rs('widen_window_shared', '请拉宽窗口以显示共享媒体') });
          }
        },
        onExtClose: () => {
          this.rightVisible = false;
          AppStorage.set<boolean>('pc_right_visible', false);
          this.syncLayout();
        },
        onDockChats: () => { this.viewMode = 'dialogs'; },
        onDropFile: (event: DragEvent) => {
          this.dragOver = false;
          // R26-C6a: 非空断言清理 — 拖放助手守卫 (aboutToAppear 已创建, 兜底跳过)
          if (this.fileDropHelper) { this.fileDropHelper.onDropFile(event); }
        },
        onDragOver: (over: boolean) => { this.dragOver = over; },
        // R26-C6a: 非空断言清理 — 宽度同步守卫 (aboutToAppear 已创建, 兜底跳过)
        onAreaWidth: (w: number) => { if (this.widthSync) { this.widthSync.apply(w); } }
      })

      // ===== 覆盖层 (浮层状态由本组件持有, 经 props 下发; 见 MainWindowOverlays) =====
      MainWindowOverlays({
        windowWidth: this.windowWidth,
        // 设置面板承载形态真源 (契约 §2.1.B: 弹层形态只读 LayoutController): layoutCtrl 同源引用
        // 下发, MainWindowOverlays 直读 forceSingle 分流 (true → bindSheet LARGE, false → 左抽屉)
        layoutCtrl: this.layoutCtrl,
        modalPage: this.modalPage,
        onMainMenuPick: (index: number) => { this.onMainMenuPick(index); },
        shareContent: this.shareContent,
        shareIsText: this.shareIsText,
        settingsInitialPage: this.settingsInitialPage,
        giftCode: this.giftCode,
        giftChatId: this.giftChatId,
        giftMessageId: this.giftMessageId,
        giftText: this.giftText,
        giftFrom: this.giftFrom,
        giftMonths: this.giftMonths,
        showInfoOverlay: this.showInfoOverlay,
        showCall: this.showCall,
        callPeerId: this.callPeerId,
        callPeerName: this.callPeerName,
        callIsVideo: this.callIsVideo,
        chatSearchChatId: this.currentChatId(),
        // X16: 新建聊天直达子模式 (0=菜单 1=建群 3=建频道; Ctrl+Shift+N/C) 与搜索日期入口标志
        // (Ctrl+D) — NewChatPanel/ChatSearchPanel 挂载时一次性消费
        newChatMode: this.newChatMode,
        chatSearchFocusDate: this.chatSearchFocusDate,
        onCloseModal: () => {
          this.closeModal();
        },
        onCloseSharePick: () => {
          this.modalPage = '';
          this.shareContent = '';
        },
        onCloseInfoOverlay: () => { this.showInfoOverlay = false; },
        onCloseCall: () => { this.showCall = false; },
        onInfoOverlayOpenSharedMedia: () => {
          this.showInfoOverlay = false;
          // 手机无 4 栏扩展列 → 全屏共享媒体覆盖层承载 (与 PC 窄窗 toast 提示不同:
          // 手机有独立全屏入口, 见 MainWindowOverlays 'sharedMedia' 分支)
          this.modalPage = 'sharedMedia';
        },
        onInfoOverlayOpenChatSearch: () => {
          this.showInfoOverlay = false;
          this.chatSearchFocusDate = false;
          this.modalPage = 'chatSearch';
        }
      })

      // ===== WebApp/Mini App 面板 (v3 契约 §2.1 第 5 层 / UI §5.3): 上提窗口根 — 挂载开关 =
      // WebAppPanelState.isOpen (WebAppPanel.aboutToAppear/Disappear 成对写), 条件渲染全窗承载,
      // 参照 WebAppPanel.ets:700-703 挂载注释; 关闭走面板 closePanel → onClose 复位开关
      // (BackDispatcher 第 5 层 webAppBack 兜底同源)。层级: 分栏与 Overlays (通话/详情覆盖层
      // 可压住) 之上、密码锁之下 (锁屏防泄露) =====
      if (WebAppPanelState.instance.isOpen) {
        WebAppPanel({
          url: WebAppPanelState.instance.url,
          onClose: () => {
            WebAppPanelState.instance.isOpen = false;
          }
        })
          // R1 修复 (#40): 通话期间让位 CallScreen — 本兄弟节点晚于 MainWindowOverlays (更上层),
          // WebApp 打开期间来电/呼出会被视觉遮挡 (BackDispatcher L2 挂断优先于 L5, 视觉层级
          // 必须同序)。最小侵入: 仅 showCall 期间 zIndex 降为 -1 (Overlays 默认 0 压上),
          // 面板保持挂载 (WebApp 会话不丢), 通话结束 zIndex 复原, 其余场景层级不变
          .zIndex(this.showCall ? -1 : 0)
      }

      // ===== 密码锁遮挡层 (同窗口 Stack 置顶: 主界面常驻不卸载, 会话/滚动位置原地保留; 淡入淡出) =====
      if (this.lockNeeded) {
        LockScreen({
          onUnlock: () => {
            // R29 41-11: 解锁成功清零 appLocked (通知发布侧 41-8 据此恢复内容预览)
            AppConfig.getInstance().appLocked = false;
            this.lockNeeded = false;
          }
        })
          // A5 (第 3 波): 锁屏 z 序置顶 — savedToast 浮层在 Stack 中晚于本层声明 (兄弟序后置),
          // 默认 zIndex 0 同层下画在锁屏之上 (R1 观察: 锁定时"已保存到收藏夹"浮层理论上可见,
          // 隐私泄露)。最小侵入: 本层 zIndex=1 (其余兄弟默认 0, WebApp 通话期间 -1) → 锁屏恒置顶,
          // 不动 toast 声明位置/可见性 (未锁定时 toast 仍为最上层, 行为不变)
          .zIndex(1)
          .transition(TransitionEffect.OPACITY.animation({ duration: 220, curve: Curve.EaseOut }))
      }

      // ===== 24-5: 保存到收藏夹完成提示 (可点击跳转收藏夹; core showSavedToast 置 AppStorage
      // 键驱动本浮层, 与 PC FwdMessageToSavedMessages 可点击 toast 语义对齐; 3s 自动消失) =====
      if (this.savedToastVisible) {
        Row({ space: 10 }) {
          Text('🔖').fontSize(15)
          Text(rs('saved_to_favorites', '已保存到收藏夹')).fontSize(14).fontColor(Color.White)
          Text(rs('schedbanner_view_arrow', '查看 ›')).fontSize(14).fontColor('#4C8BF5')
        }
        .padding({ left: 18, right: 18, top: 10, bottom: 10 })
        .borderRadius(20)
        .backgroundColor('#E6333333')
        .shadow({ radius: 12, color: '#33000000', offsetY: 4 })
        .onClick(() => { this.onSavedToastTap(); })
        // R6-8: .align(Bottom) 在 Stack 子组件不生效 (toast 落屏幕正中);
        // markAnchor 底部居中 + 上移 72vp
        .position({ x: '50%', y: '100%' })
        .markAnchor({ x: '50%', y: '100%' })
        .offset({ y: -72 })
        .transition(TransitionEffect.OPACITY.animation({ duration: 180, curve: Curve.EaseOut }))
      }

    }
    .width('100%')
    .height('100%')
    .backgroundColor($r('app.color.pc_bg'))
    // 全局键盘快捷键: ↑↓切会话 / Ctrl+PgUp/PgDn切会话 / Alt+↑↓切会话 / Ctrl+K搜索 / Ctrl+F会话内搜索 / Ctrl+M最小化 / Ctrl+Shift+M静音 / Ctrl+,设置 / Ctrl+1..9切会话 / Ctrl+Shift+E归档 / Ctrl+W关窗 / Ctrl+Q退出 / Ctrl+R已读 / Ctrl+Alt+Home/End首尾会话 / Ctrl+\详情覆盖层 / Esc逐级关闭
    .focusable(true)
    .defaultFocus(true)
    .onKeyEvent((event: KeyEvent) => {
      return this.onGlobalKey(event);
    })
    // 失焦清空按键修饰残留 (焦点移出窗口/进入输入框时 Ctrl/Shift/Alt 的 KeyUp 可能丢失,
    // 残留修饰位会让后续组合键误判, 见 ShortcutManager.clearMods)
    .onBlur(() => {
      // R26-C6a: 非空断言清理 — shortcuts 守卫 (aboutToAppear 已创建, 兜底跳过)
      if (this.shortcuts) { this.shortcuts.clearMods(); }
    })
    // R1/C9 P0 修复: 查看器 Cover 合并为单 bindContentCover — 同节点链式双绑定按 bind*
    // 单槽赋值语义仅最后一次生效, 故事 Cover 会被后绑定的媒体 Cover 遮蔽 (官方文档只证明
    // bindSheet/bindContentCover 挂不同节点可共存, 无同节点多绑定支持依据)。挂窗口根 Stack
    // (坑 #3/#4), 开关 = coverOpen 合成镜像 (showStoryViewer || mediaViewerSession.isOpen, @Monitor 同步),
    // 内容 = coverBuilder 按真源切换 (故事/媒体互斥开合, 各自数据流不变)。
    // 系统返回/下滑 → onWillDismiss 必须先 action.dismiss() 再按当前真源复位 (契约 §2.2
    // 强制): 媒体 → MediaViewerSession.close(); 故事 → showStoryViewer=false + session++
    // 作废在途 ensureSource 防 Cover "复活" (与 storyViewerBuilder onClose / exec 'closeStories'
    // 三路同款复位, #50 语义保留)
    .bindContentCover($$this.coverOpen, this.coverBuilder, {
      onWillDismiss: (action: DismissContentCoverAction) => {
        action.dismiss();
        if (this.showStoryViewer) {
          this.showStoryViewer = false;
          this.storyViewerSession++;
        } else {
          MediaViewerSession.getInstance().close();
        }
        this.coverOpen = false;
      }
    })
  }
}

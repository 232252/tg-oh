import { UIAbility, ConfigurationConstant, wantAgent, AbilityConstant, common, Configuration } from '@kit.AbilityKit';
import { Logger } from '@tgoh/utils';
import { window, display } from '@kit.ArkUI';
import { i18n } from '@kit.LocalizationKit';
import { backgroundTaskManager } from '@kit.BackgroundTasksKit';
import { commonEventManager, BusinessError, deviceInfo } from '@kit.BasicServicesKit';
import { AppConfig } from '@tgoh/core';
import { AppContext } from '@tgoh/core';
import { AppRuntime, UpdateHub, EntityStore, AuthFacade } from '@tgoh/core';
import { FileRegistry } from '@tgoh/core';
import { WantHost } from '@tgoh/core';
import { CrashRecorder } from '@tgoh/core';
import { TDLibService } from '@tgoh/core';
import { Notifier } from '@tgoh/core';
import { PushKitService } from '@tgoh/core';
import { FormCardUpdater } from '@tgoh/core';
import { NetMonitor } from '@tgoh/core';
import { NotificationCenter, TGEvent, UiStore } from '@tgoh/core';
import { History } from '@tgoh/core';
import { MediaPlayer, PlayerState, PlayerStateListener } from '@tgoh/video'; // R64-V3: 播放器迁 @tgoh/video
import { AccountManager } from '@tgoh/core';
// R34 FIX-S1 (R33-L1): 故事数据中枢 — start/dispose 接线点在本文件
// onWindowStageCreate (恢复完成订阅) / onDestroy (退出退订)
import { StoriesStore } from '@tgoh/core';
// R55 fix-59 (fix-21 遗留): 编辑历史本地快照存储 — 预热挂点见 onWindowStageCreate (恢复链完成段)
import { EditHistoryStore } from '@tgoh/core';
import { LiveLocationManager } from '@tgoh/core';
import { DeepLinkService, rs } from '@tgoh/core';
import { WantDispatcher } from '@tgoh/core';
import { ThemeManager, showConfirmDialog } from '@tgoh/uicomponents';
import { CallController, CallPhase } from '@tgoh/core';
import { GroupCallController, GroupCallMediaAdapter } from '@tgoh/core';
import { PiPService } from '@tgoh/video'; // R64-V3: 画中画迁 @tgoh/video
import { TGLinkRouter } from '@tgoh/core';
// v3 返回栈 (docs/HARMONYOS-LINK-REFACTOR.md §2.1): 双入口 (Index.onBackPress / 本文件
// onBackPressed) 共用同一 BackDispatcher 决策器。lazy 语法仅支持组件, 纯逻辑类须静态
// 导入 (第 2 波 R1: 决策器已下沉 @tgoh/core, core 桶直接导出; 本文件 (E2 深查) 改直引
// '@tgoh/core' 与 Index.ets (E1 同波协调) 同向 — 消除静态导入连带 '@tgoh/mainwindow'
// barrel 求值的启动负担, mainwindow 桶 re-export 仅保留给其余旧消费方兼容)
import { BackDispatcher } from '@tgoh/core';

const L: Logger = Logger.module('EntryAbility');

/**
 * 进程入口 UIAbility — 生命周期时序 (官方语义: 每次启动均按
 * onCreate → onWindowStageCreate → onForeground … → onBackground → onWindowStageDestroy → onDestroy 执行):
 *  - onCreate: 仅进程级初始化 (AppContext/恢复使能/崩溃采集/TDLib init); 窗口未创建,
 *    UI 不可访问 — 冷启动 Want 只暂存 (pendingWant), 不能当场分发
 *  - onWindowStageCreate: 窗口与 UI 就绪点 — 配置/主题/沉浸式全屏 → loadContent (UI 先行) →
 *    TDLib 恢复链 (migrate/restoreAll) → postSticky(RestoreDone) → StoriesStore.start 等全局接线
 *    (R34 FIX-S1 接线点) → 消费暂存 Want (pendingWant + earlyWants)
 *  - onForeground/onBackground: 前后台标志 + 长时任务启停 (保活心跳, FIX-36-3)
 *  - onDestroy: 全部订阅/定时器/长时任务反注册 + TDLib destroy
 *  冷启动恢复总时序见本类各方法注释; Want 暂存/窗口阶段就绪处置见 pendingWant/earlyWants/windowStageReady
 */
export default class EntryAbility extends UIAbility {
  /** 冷启动 Want 暂存 (onCreate 早于 TDLib 恢复与 UI 订阅, 不能当场消费) */
  private pendingWant: object | undefined = undefined;
  /** 窗口阶段就绪前到达的 Want (onNewWant 早于 onWindowStageCreate — 冷启动恢复期
   *  TDLib 未恢复/CallController 未订阅, 直接分发会重演"首条 updateCall 早于订阅 →
   *  callId=0 空转"缺陷 (同款冷启动链见 onWindowStageCreate 内"来电链路提前订阅
   *  (ensureSubscribedNow)"注释); 与 pendingWant 同批于恢复完成后消费) */
  private earlyWants: object[] = [];
  /** 窗口阶段就绪标记 (onWindowStageCreate 恢复完成处置位; 之前到达的 onNewWant 入队暂存) */
  private windowStageReady: boolean = false;
  /** dataTransfer 长时任务心跳 (每 5 分钟 updateBackgroundRunning, 防 10 分钟无进度被系统取消) */
  private bgTaskTimer: number = -1;
  /** FIX-46-4: 后台断流标记 — 心跳观测到后台连接非 ready 时置位, 回前台连接已就绪即兜底补拉。
   *  断流边缘事件 (非ready→ready) 可能因进程冻结/状态合并被 JS 侧错过, onReconnected 链不保证触发 */
  private bgDropPending: boolean = false;
  /** 未消费返回键上次时间戳 (双击退出: 首次提示, 2s 内第二次才真正退出) */
  private lastBackPressedTs: number = 0;
  /** R28-FIX-J5 (R27-L7): 上次 onConfigurationUpdate 见到的应用语言 (Configuration.language
   *  = 应用当前语言, 含开发者设置的语言); 变化即语言切换, 用于重推卡片 unreadLabel */
  private lastConfigLang: string = '';
  /** 网络恢复回调 (字段持有: onRestore/removeRestoreListener 为 Set 语义, 注册与注销须
   *  传同一函数引用; 内联箭头函数每次新建引用, onDestroy 无法移除 → Ability 重建后旧实例
   *  回调残留 (Set 永不清除), 网络恢复时重复触发 repullAfterReconnect (重复 loadChats/
   *  loadNewer) — R52 20-entry-lifecycle.md:125)
   *  恢复补拉语义 (FIX-46-4): 会话列表预载 (loadChats 触发 updateNewChat/updateChatOrder
   *  增量驱动 Dialogs 列表) + 当前会话消息 (loadNewer 补断流期间新增, 幂等短路) */
  private restoreCb: () => void = () => {
    this.repullAfterReconnect();
  };
  /** 折叠屏状态回调 (字段持有, onDestroy 时 display.off 注销防重复注册) */
  private foldCb: (status: display.FoldStatus) => void = (status: display.FoldStatus) => {
    L.info('foldStatusChange: %{public}d', status);
  };
  /** FIX-R53-010 (19-entry-lifecycle.md:156): 播放状态回调 — 字段持有, onDestroy 时
   *  MediaPlayer.removeStateListener 注销。stateListeners 为进程级单例 Set, 内联箭头函数
   *  每次新建引用无法注销: Ability 同进程重建 (appRecovery freeze 重启/划走重开进程存活)
   *  后旧实例回调永久残留 — ① 每次重建 +1 监听器累积; ② Set 持有旧 EntryAbility 实例引用
   *  致泄漏; ③ 播放状态变化触发旧实例 applyBgModes → startBackgroundRunning(已销毁 context)
   *  (异常被 catch 静默, 但后台任务申请语义错乱, 新实例保活任务可能被旧回调干扰) */
  private mediaStateCb: PlayerStateListener = (state: PlayerState): void => {
    if (AppConfig.getInstance().isForeground) return;
    this.applyBgModes();
  };
  /** R19-SCAN: TGEvent.ScanResult 契约订阅回调 (字段持有, onDestroy 时 NotificationCenter.remove
   *  注销防 Ability 重建后重复订阅 → 回调二次执行)。现状: 休眠接线 — 扫码流由
   *  DialogsScreen.dispatchScanResult 直连路由 (TGLinkRouter.open / OpenGlobalSearch), 本事件
   *  无发布者; 订阅保留为契约兜底消费点, 若未来 ScanService 改为事件发布, 本回调即时生效
   *  (见 report-R25-verify-kits.md) */
  private scanResultCb: (q: Object) => void = (q: Object) => {
    const text = String(q ?? '');
    if (text.length === 0) return;
    TGLinkRouter.openScanResult(text, this.context).catch((e: Object) => {
      // 路由失败 (open 已 toast 提示) 仅留痕, 不向上抛
      L.warn('openScanResult 路由异常: %{public}s', JSON.stringify(e));
    });
  };
  /** R29 41-11: SCREEN_OFF 订阅者 (系统锁屏即锁应用; onDestroy 注销防重建后重复订阅) */
  private screenOffSub: commonEventManager.CommonEventSubscriber | null = null;
  /** R29 41-11: 熄屏回调 — 有密码时置 appLocked 并广播 LockNeeded (安卓 appLocked 语义:
   *  系统锁屏立即锁应用, 不受 autoLockMinutes 后台时长约束; 冷启动本就锁定不受影响)。
   *  回调签名: subscribe(subscriber, AsyncCallback<CommonEventData>) — err 非空为订阅异常 */
  private screenOffCb: (err: BusinessError, data: commonEventManager.CommonEventData) => void =
    (err: BusinessError, data: commonEventManager.CommonEventData): void => {
      if (err !== undefined) return;
      const cfg = AppConfig.getInstance();
      if (cfg.passcodeHash.length > 0) {
        cfg.appLocked = true;
        NotificationCenter.getInstance().post(TGEvent.LockNeeded);
      }
      // R50 A5 (R48 B07-1): 熄屏兜底 — 系统熄屏若未伴随 onBackground (机型/版本差异),
      // 录音同样自动停止 (与 onBackground 同事件同语义; Composer 侧录音态守卫, 空闲 no-op)
      NotificationCenter.getInstance().post(TGEvent.BackgroundVoiceStop);
    };

  /** 系统回收前保存状态 (Ability recovery: 崩溃/被杀后重启恢复会话页, wantParam 会随 onCreate 带回) */
  onSaveState(reason: AbilityConstant.StateType, wantParam: Record<string, Object>): AbilityConstant.OnSaveResult {
    L.info('Ability onSaveState, reason=%{public}d', reason);
    // 打开链唯一真源 (契约 HARMONYOS-UI-REFACTOR.md §4.2): UiStore.selectedChatId,
    // 不再读 Dialogs.getSelectedId (残留的旧入口, 与 UiStore 可能不同步)
    const chatId = UiStore.getInstance().selectedChatId;
    if (chatId !== 0) {
      wantParam['chatId'] = chatId;
      // P3 (第4波遗留): 补存消息跳转目标 — 崩溃恢复除回会话页外还跳回原消息。
      // 真源 UiStore.jumpMessageId (打开链唯一入口 openChat 附带写入, HistoryPanel
      // consumeJumpMessageId 消费后清零); 仅当跳转未消费 (非 0) 才携带 — 用户正常浏览
      // 会话 (无跳转) 时恢复仅回会话页, 与现状语义一致。消费端 WantDispatcher.processWant
      // (system/WantDispatcher.ets:117) 已支持 messageId 参数 (Number 转换 + openChat
      // 内部 >0 校验), 经 UiStore.openChat 直入 HistoryPanel 跳消息链, 无需改动依赖文件
      const jumpMessageId = UiStore.getInstance().jumpMessageId;
      if (jumpMessageId > 0) {
        wantParam['messageId'] = jumpMessageId;
      }
      // R52 (20-entry-lifecycle.md:138): 附加当前账号序号 — 多账号场景崩溃恢复后须按
      // 归属账号恢复会话页, 否则恢复的是注册表首个账号的会话页 (chatId 归属错账号)。
      // 消费点在 WantDispatcher.processWant (system/WantDispatcher.ets, X21): 恢复时系统
      // 把 wantParam 并入 onCreate want.parameters 带回, 消费链先切回归属账号再打开会话
      // (accountIndex 优先于 chatId 生效); 未登记账号降级为当前账号直接打开 chatId
      wantParam['accountIndex'] = TDLibService.getInstance().getActiveIndex();
    }
    return AbilityConstant.OnSaveResult.ALL_AGREE;
  }

  onCreate(want: object, launchParam: object): void {
    // R33 FIX-W1: 进程级 UIAbilityContext 注入 (替代全局 getContext(), API 12+ 弃用)。
    // 必须置于首行: Logger 落盘 / CrashRecorder.enable 等首个使用点在 onCreate 开头。
    AppContext.init(this.context);
    // 文档 §3 阶段A: AppRuntime 生命周期入口 (持有 context + 生命周期钩子, 供 WantHost 等平台层用)
    AppRuntime.get().init(this.context);
    L.info('Ability onCreate');
    // 启用 Ability 恢复 (API14+): 系统回收/崩溃后重启时, 带 onSaveState 保存的 wantParam 恢复会话页
    this.context.setRestoreEnabled(true);
    // FIX-47b: 崩溃采集 + 恢复使能 (幂等, 失败静默 — 采集不可用不影响启动):
    //   appRecovery 崩溃重启 (配合 module.json5 recoverable:true 与上方 setRestoreEnabled/
    //   onSaveState 状态恢复链, PC 崩溃重启恢复会话对标) + errorManager 进程内未捕获 JS 异常
    //   即时记录 + hiAppEvent watcher 订阅 APP 域 FAULT 事件 (APP_CRASH/APP_FREEZE);
    //   「上次崩溃」记录供设置页 LastCrashedPanel 展示 (PC LastCrashedWindow 简化版)
    CrashRecorder.getInstance().enable(this.context).catch(() => {});
    // R29 41-11: 订阅系统熄屏事件 (CommonEvent.COMMON_EVENT_SCREEN_OFF)。
    // 官方文档标注 Required permissions: none (commonEvent-definitions.md) — 第三方应用可订阅;
    // 旧 js-apis-commonEvent 常量 API 9 起弃用, 用 commonEventManager 新常量; 熄屏时进程
    // 存活即收到回调 (后台同样可达), 进程死亡后冷启动由 passcodeHash 非空兜底锁定。
    // 真机需验证: 熄屏→回前台 是否立即出现锁屏遮挡层 (见本报告遗留问题)
    try {
      commonEventManager.createSubscriber({
        events: [commonEventManager.Support.COMMON_EVENT_SCREEN_OFF],
      }).then((sub: commonEventManager.CommonEventSubscriber): void => {
        this.screenOffSub = sub;
        commonEventManager.subscribe(sub, this.screenOffCb);
      }).catch((e: BusinessError): void => {
        L.warn('SCREEN_OFF 订阅者创建失败: %{public}s', JSON.stringify(e));
      });
    } catch (e) {
      L.warn('SCREEN_OFF 订阅异常: %{public}s', JSON.stringify(e));
    }
    // TDLib 初始化 (验证 libtdlib.so/libtdjson.so 加载与运行; 失败不抛异常, 仅置 loadFailed)
    TDLibService.getInstance().init();
    if (TDLibService.getInstance().isLoadFailed()) {
      L.error('TDLib 原生库加载失败 (libtdlib.so/libtdjson.so), 登录将不可用。');
    } else {
      L.info('TDLib initialized, clientId=%{public}d', TDLibService.getInstance().getClientId());
    }
    // 文档 §3 阶段A: 启动网关抽象层 (UpdateHub 类型化分发 → EntityStore 实体缓存 / AuthFacade 认证)
    // 须在 TDLib init 之后 (TdBridge 依赖 TDLibService poll 已启动)
    UpdateHub.get().start();
    EntityStore.get().start();
    AuthFacade.get().start();
    // 文档 §3 阶段B: FileRegistry 消费 updateFile, 统一文件状态表 (须在 UpdateHub 之后)
    FileRegistry.get().start();
    // 文档 §3 阶段F: WantHost 注入 UIAbilityContext (所有 startAbility/openLink 单入口)
    WantHost.getInstance().setContext(this.context);
    // 冷启动携带的 Want (通知点击/快捷回复/系统分享) 暂存, onWindowStageCreate 恢复后处理
    this.pendingWant = want;
  }

  onDestroy(): void {
    L.info('Ability onDestroy');
    // 文档 §3 阶段A: AppRuntime 销毁通知 + 停止网关抽象层
    AppRuntime.get().onDestroy();
    FileRegistry.get().stop();
    AuthFacade.get().stop();
    EntityStore.get().stop();
    UpdateHub.get().stop();
    // 进程销毁前停止后台长驻任务 (防系统判定任务泄漏)
    if (this.bgTaskTimer >= 0) {
      clearInterval(this.bgTaskTimer);
      this.bgTaskTimer = -1;
    }
    // R52 (20-entry-lifecycle.md:125): 网络恢复回调注销 (字段持有同引用精确删除)。
    // 不注销则 Ability 重建后旧实例回调残留, 网络恢复时重复触发 repullAfterReconnect。
    // NetMonitor 为进程级单例且 start() 幂等, 此处不 stop(): 同进程 Ability 重建后
    // 仍需网络监听驱动 TDLib 重连 (TDLibService 内部自带重连, 本层仅"更快感知")
    NetMonitor.getInstance().removeRestoreListener(this.restoreCb);
    // 折叠屏事件注销 (防 Ability 同进程重建后重复注册; off 与 on 同签名 — API 10+,
    // js-apis-display.md:850, 传回调仅注销该回调; 非折叠设备未注册, catch 静默)
    try {
      display.off('foldStatusChange', this.foldCb);
    } catch (e) {
      // 非折叠设备未注册, 静默
    }
    // R19-SCAN: 扫码结果回调注销 (防 Ability 重建后重复订阅 → 回调二次执行; 订阅为休眠接线, 见 :39 注释)
    NotificationCenter.getInstance().remove(TGEvent.ScanResult, this.scanResultCb as () => void);
    // R29 41-11: SCREEN_OFF 订阅注销 (防 Ability 重建后重复订阅 → 熄屏回调二次锁定)
    if (this.screenOffSub !== null) {
      try {
        commonEventManager.unsubscribe(this.screenOffSub); // 该版本 unsubscribe 返回 void (同步), 无需 .catch
      } catch (e) {
        // 注销失败静默 (进程销毁, 订阅随进程回收)
      }
      this.screenOffSub = null;
    }
    // 停止长时任务 (任务未申请/已被系统取消时 reject, catch 静默; 不停止则进程销毁后
    // 任务残留可能触发系统"任务泄漏"管控 — 见 docs/pitfalls/kit-backgroundtasks.md)
    backgroundTaskManager.stopBackgroundRunning(this.context).catch(() => {});
    // FIX-R53-010: 播放状态回调注销 (字段持有同引用精确删除; Set 语义, 不注销则 Ability
    // 重建后旧实例回调残留 — 见 mediaStateCb 字段注释)
    MediaPlayer.getInstance().removeStateListener(this.mediaStateCb);
    // E2 深查 (v3 第 3 波): 同进程 Ability 重建 (appRecovery freeze 重启/划走重开进程存活)
    // 时, 仅移除回调不停止播放器 → 旧播放成为「幽灵声」持续续播, 且新实例 applyBgModes 会
    // 为无 UI 的播放续申请 audioPlayback 长时任务 (R53 同源资源释放缺口)。stop 幂等
    // (未播 no-op / 失败静默, 与查看器/登出链 stop 语义一致); 正常退出进程随销毁终止不受影响
    MediaPlayer.getInstance().stop().catch(() => {});
    // W14 (v3 第 4 波): FormCardUpdater 整体析构 — 配对 init 的 SwitchAccount observe:
    // NotificationCenter.remove 为 Set 语义须传同引用 switchCb (dispose 内部字段持有精确
    // 注销), 不退订则 Ability 同进程重建后旧实例回调残留, 切号时重复触发 reset (与
    // mediaStateCb 同款教训); dispose 内部已含 stopWatch (停新卡片轮询) + 清缓存, 替换
    // 原单独 stopWatch 调用。时序置于 MediaPlayer.stop 之后: 播放停止可能经状态监听链 →
    // Dialogs.fanout → 卡片推送 (hasForms 短路门), 先停媒体再析构推送源, 清理链无中途写
    // (removeStateListener → MediaPlayer.stop → FormCardUpdater.dispose)
    FormCardUpdater.getInstance().dispose();
    // F23: 直播位置喂给停止 (定时器 + 连续定位订阅一并清理) — Ability 同进程重建
    // (appRecovery freeze 重启/划走重开) 后旧实例的 on('locationChange') 订阅若不注销,
    // 与新建实例重复喂给/双路上报 (R53 同款回调残留教训, 见 mediaStateCb 注释)
    LiveLocationManager.getInstance().stopFeeding();
    // R34 FIX-S1 (R33-L1): 应用退出前退订故事事件 + 清缓存 + 停过期清理定时器
    // (先于 TDLibService.destroy 停轮询; 幂等, 防进程重建后重复订阅)
    StoriesStore.getInstance().dispose();
    TDLibService.getInstance().destroy();
  }

  /** 通知点击/外部 Want 到达 (应用已运行): 跳转对应会话 / 处理快捷回复/已读 / 系统分享。
   *  R16 拆分: 分发实现下沉 core WantDispatcher (含深链委托 DeepLinkService) */
  onNewWant(want: object): void {
    L.info('Ability onNewWant');
    // 冷启动恢复期 (窗口阶段未就绪): 入队暂存, 由 onWindowStageCreate 恢复完成后统一分发 —
    // 直接分发时 TDLib 未恢复 (快捷回复 sendMessage 必失败) / CallController 未订阅
    // (来电 accept 早退空转), 与冷启动 pendingWant 的等待语义保持一致
    if (!this.windowStageReady) {
      // R53 (19-entry-lifecycle.md:166): 队列上限防御 — 窗口阶段永不就绪 (loadContent 卡死
      // 等极端路径) 时防无限累积; 超限丢最旧 (Want 按序消费, 最旧最可能已过期)
      if (this.earlyWants.length >= 16) {
        this.earlyWants.shift();
        L.warn('earlyWants 队列超上限, 丢弃最旧 Want (当前长度=%{public}d)', this.earlyWants.length);
      }
      this.earlyWants.push(want);
      return;
    }
    WantDispatcher.getInstance().processWant(want);
  }

  async onWindowStageCreate(windowStage: window.WindowStage): Promise<void> {
    L.info('Ability onWindowStageCreate');

    // 初始化配置 (代理/主题等持久化)。getAll 一次取回, 不再是 30+ 串行往返
    // R52 (20-entry-lifecycle.md:127): init 异常 (preferences 读取/资产服务故障) 必须
    // 降级而非上抛 — 否则整个 onWindowStageCreate reject, loadContent 永不执行,
    // 应用卡死在系统启动窗口 (无错误屏); 失败后各配置读取方按缺省值自愈
    try {
      await AppConfig.getInstance().init(this.context);
    } catch (e) {
      L.warn('AppConfig.init 失败, 使用缺省配置继续: %{public}s', JSON.stringify(e));
    }

    // 应用首选语言 (此前仅持久化未生效; 资源系统据此选 base/en_US)
    // setAppPreferredLanguage: API 11+ (js-apis-i18n.md §setAppPreferredLanguage), 仅设置
    // 本应用资源语言, 不影响系统语言; 语言包缺失等异常走 catch 降级, 不影响启动
    try {
      const langCode = AppConfig.getInstance().language === 'en' ? 'en-US' : 'zh-Hans';
      i18n.System.setAppPreferredLanguage(langCode);
    } catch (e) {
      L.warn('setAppPreferredLanguage 失败: %{public}s', JSON.stringify(e));
    }

    // 多账号注册表加载 (账号列表/切换)
    AccountManager.getInstance().init(this.context);

    // 应用持久化主题 (深色/浅色): 资源系统 (base/dark color.json) 自动切换
    // themeMode='auto' 时读取系统当前 colorMode 决定首帧主题
    if (AppConfig.getInstance().themeMode === 'auto') {
      const sysDark = this.context.config.colorMode === ConfigurationConstant.ColorMode.COLOR_MODE_DARK;
      AppConfig.getInstance().darkMode = sysDark;
    }
    // setColorMode 调用已移至下方 loadContent 回调内 —— 官方契约要求"页面已完成加载"
    // (js-apis-inner-application-applicationContext.md:869, loadContent 之后) 方可调用;
    // 此前在 loadContent 之前调用属未定义行为, 平台严格校验时首帧主题不生效且不可自愈 (F38)

    // 驱动 V2 设计系统 ThemeManager, 与 V1 $r('app.color.pc_*') 资源主题同步。
    // 修复: 此前 init/applyMode 全库零调用 → ThemeManager.isDark 恒 true → 浅色模式下
    // V2 组件 (LoginScreen/DialogsScreen/TG 组件) 仍渲染深色 palette 的双主题分裂 bug。
    // 传 AppConfig.darkMode (本方法内已解析并经 setColorMode 生效的值) 而非 context.config
    // 的 colorMode: 后者随系统配置异步下发, 与刚 setColorMode 的值可能存在帧差/持久不一致,
    // 导致 ThemeManager 与资源系统双主题分裂复现 (手动模式下尤甚)
    ThemeManager.instance.init(AppConfig.getInstance().darkMode);

    // 状态栏内容色按当前主题初始化 (深色主题白字/浅色主题深字)
    // 沉浸式 主窗口全屏布局 (内容扩展到状态栏/导航栏后方),
    //       配合顶栏 expandSafeArea(TOP) 让毛玻璃透出状态栏
    // R53 Y21 (R52 遗留 P2 销项): 键盘避让已接线 — 沉浸式全屏 (setWindowLayoutFullScreen)
    //       下系统不自动避让, 软键盘设备 (平板/2in1 触屏) 输入时 TextArea 会被键盘遮挡;
    //       由 HistoryPanel 订阅 window.on('keyboardHeightChange') (compact 1 栏减底部
    //       dock 高) → keyboardInset() 下传 Composer.bottomInset → 根 Stack margin 上移输入区
    //       (详见 HistoryPanel.subscribeKeyboard/keyboardInset 与 Composer.bottomInset 批注)。
    //       本文件仅为窗口全屏层, 不直接处理键盘高度。
    // getMainWindow 失败防御: 200ms 重试 (参照 MainWindowWidthSync.ets:146-150 先例), 最多
    // 重试 2 次后放弃 — 原 .catch 全静默, 一次失败则沉浸式全屏/最小窗口/状态栏主题三能力
    // 同时失效且不可自愈 (R53 19-entry-lifecycle.md:164)
    this.applyMainWindowSettings(windowStage, 0);

    // UI 先行 —— 主题就绪即 loadContent (Index 显示"恢复中"启动屏),
    // 不再等 TDLib 恢复链 (DB 加载可达数百 ms) 完成后才渲染首帧
    // R53 (19-entry-lifecycle.md:163): 失败仅 L.error 日志 → 启动窗永久停留; 失败属配置性
    // 错误 (pages 路径/资源), 概率极低, 二次 loadContent 重试一次 (仅一次, 防死循环),
    // 重试仍失败保持启动窗便于日志定位
    windowStage.loadContent('pages/Index', (err) => {
      if (err.code) {
        L.error('Failed to load content (首次): %{public}s', JSON.stringify(err));
        windowStage.loadContent('pages/Index', (err2) => {
          if (err2.code) {
            L.error('Failed to load content (重试仍失败): %{public}s', JSON.stringify(err2));
            return;
          }
          this.applyLoadedColorMode();
        });
        return;
      }
      this.applyLoadedColorMode();
    });

    // 启动网络状态监听 (WiFi↔Cellular 切换 + 断网恢复触发 TDLib 重连)
    NetMonitor.getInstance().start();
    // 断网恢复 → 主动向 TDLib 发真实网络请求 (loadChats 从服务器拉取下一批聊天),
    // 网络未就绪时请求由 TDLib 挂起排队, 连接恢复即继续 —— 替代零副作用的
    // getConnectionState() 读字段, 实现"更快感知"重连; 失败静默, 由 TDLib 原生自愈兜底,
    // 断线期间丢失的增量数据仍由 Dialogs/History 自订阅 onReconnected 补载
    // R52 (20-entry-lifecycle.md:125): 注册须传字段 restoreCb (Set 语义, 注册/注销须同引用)
    // — 内联箭头函数每次新建引用, onDestroy 无法 removeRestoreListener → Ability 重建后
    // 旧实例回调残留, 网络恢复时重复触发 repullAfterReconnect (重复 loadChats/loadNewer)
    NetMonitor.getInstance().onRestore(this.restoreCb);

    // 折叠屏状态监听。
    // 布局重算不需要在此触发 —— MainWindowColumns.onAreaChange (挂主列根,
    // 经 MainWindow.applyWindowWidth 换算) 已实时响应窗口尺寸变化 (折叠/展开 →
    // 窗口尺寸变 → onAreaChange → windowWidth 更新 → colState 重算)。
    // 此处仅留事件订阅用于: (a) 转场动画挂钩 (b) 折叠态专属 UI 调整 (远期)。非死代码。
    // display.on('foldStatusChange'): API 10+ (js-apis-display.md:803), 仅折叠屏设备可订阅
    // (非折叠设备注册无事件/抛错 → catch 静默); FoldStatus 枚举含 FOLDED/EXPANDED/UNKNOWN
    try {
      display.on('foldStatusChange', this.foldCb);
    } catch (e) {
      // 非折叠设备无此事件, 静默
    }

    // R19-SCAN: 扫码结果回调接线 — 当前为休眠接线: TGEvent.ScanResult 无发布者, 实际扫码流由
    // DialogsScreen.openScanner → dispatchScanResult 直连路由 (站内链接 TGLinkRouter.open /
    // 纯文本 post(TGEvent.OpenGlobalSearch) 预填搜索, 见 DialogsScreen.dispatchScanResult
    // (openScanner 扫码回调直连, 本文件所属模块未参与), 不经本订阅。
    // 订阅保留作契约兜底: 若未来 ScanService 改为 post(TGEvent.ScanResult) 事件发布, 本回调
    // → TGLinkRouter.openScanResult 即成为唯一路由点, 无需改动 DialogsScreen (见 report-R19-scan.md)
    NotificationCenter.getInstance().observe(TGEvent.ScanResult, this.scanResultCb as () => void);

    // 来电链路提前订阅 (幂等): 冷启动即注册 updateCall/updateNewCallSignalingData 回调。
    // 为什么: CallController.ensureSubscribed 原唯一触发点在 startCall — 冷启动未呼出过时
    // 来电整链路不可达, 由来电通知"接听"按钮拉起 (WantDispatcher.processWant → accept) 时, 首条
    // pending updateCall 早于订阅到达 → callId=0, accept() 早退空转。置此 (TDLib 恢复前)
    // 注册: 恢复期间到达的来电 updateCall 即可被捕获; onUpdate 仅注册回调无副作用,
    // 恢复前调用安全, 与冷启动通知链 (onCreate 暂存 pendingWant → 下方 WantDispatcher.processWant) 时序收敛
    CallController.getInstance().ensureSubscribedNow();

    // R31 FIX-G3: 群通话媒体层接线 (R30-L2 闭环) — 启动期注入媒体会话单例
    // (GroupCallMediaAdapter 桥接 GroupCallMedia 接口签名差异 + 媒体事件 → 控制器
    // 回调字段)。注入点选 EntryAbility (进程级一次): 媒体会话生命周期与通话解耦
    // (面板可关, 通话继续), 控制器为唯一驱动方 (join 启动/静音/音量/降级回读/
    // 说话电平广播)。RTMP 直播场景由控制器门控保持不挂媒体层 (FIX-G3 ④);
    // 同端联调信令通道 (emitSignaling/handleSignalingData) 为后续项, 本期仅日志
    GroupCallController.getInstance().ensureSubscribedNow();
    GroupCallController.getInstance().setMediaSession(new GroupCallMediaAdapter());

    // FIX-36-3: 长时任务随播放态联动 — 退后台后经媒体中心 播放/暂停 时, 实时更新长时任务
    // 模式列表 (播放→并入 audioPlayback; 暂停/结束/出错→回落 dataTransfer, 等效取消播放
    // 长时任务)。规范: continuous-task.md:104-106 — 暂停需及时取消对应长时任务, 重启播放
    // 需重新申请; avsession-background-scene.md 后台播放规范。前台状态直接跳过 (onForeground
    // 已停止全部长时任务, 前台播放无需保活)。MediaPlayer 为全局单例, 订阅一次终身生效;
    // 回调须字段持有 (onDestroy removeStateListener 注销, Set 语义同引用 — R53 19-entry-lifecycle.md:156)
    MediaPlayer.getInstance().onStateChange(this.mediaStateCb);

    // TDLib 会话恢复: 多账号 restoreAll 为注册表中每个账号 setup (数据库自动恢复会话)
    // 旧版本单账号数据 (tdlib/) 自动迁移到 acct_0
    if (!TDLibService.getInstance().isLoadFailed()) {
      try {
        await TDLibService.getInstance().migrateLegacyData();
        await AccountManager.getInstance().restoreAll();
        L.info('TDLib 恢复完成, 活跃账号=%{public}d authState=%{public}d',
          TDLibService.getInstance().getActiveIndex(), TDLibService.getInstance().getAuthState());
        // 同步 UI 面板持久化的代理状态到 TDLib (TDLibService.restoreProxy 实现语义):
        // 面板有活动代理 (custom/auto + 有效项) → 恢复它 (tdesktop 行为);
        // 面板无活动代理 → 不干预, 保留 TDLib 本地数据库自动恢复的活动代理/直连状态 —
        // 早期版本在此处无条件 disableProxy, 会清掉数据库持久化的可用代理
        // (面板 disabled ≠ 用户没有代理), 导致国内直连 Telegram 超时 (R52 01-tdlib-service.md:100)
        await TDLibService.getInstance().restoreProxy();
        // 加载分域通知设置 (私聊/群组/频道 静音与预览)
        Notifier.getInstance().loadScopeSettings();
      } catch (e) {
        L.error('TDLib 恢复失败: %{public}s', JSON.stringify(e));
      }
    }
    // 恢复完成广播 → Index 收起启动屏; 通知授权延后到登录后 (R33 FIX-R6: 首启
    // 登录屏不弹系统授权框, 登录进入主界面后再弹; 未登录时 Notifier.init 内部订阅
    // 登录态, Ready 后自动申请一次)。
    // postSticky 而非 post: 全新安装恢复极快, post 可能先于 Index.aboutToAppear 订阅执行,
    // 事件丢失 → 启动屏永久卡住 (sticky 会在首个订阅者注册时补投)。
    NotificationCenter.getInstance().postSticky(TGEvent.RestoreDone);
    // R34 FIX-S1 (R33-L1 闭环): 恢复完成后订阅故事事件 (TDLib 登录/恢复后自动推送
    // updateChatActiveStories 等增量, StoriesStore 消费 → 顶部圆环/查看器有数据)。
    // 幂等: 多账号恢复直切账号 (restoreAll → switchAccount) 不经 switchTo, 此处为唯一
    // 冷启动订阅点; 未登录时订阅无害 (事件分发仅活跃账号, 登录后自然生效)。
    // 账号切换重启见 AccountManager.switchTo, 登出退订见 Session.logout
    StoriesStore.getInstance().start();
    Notifier.getInstance().init();
    // R55 fix-59 (fix-21 遗留): 预热编辑历史存储 — 惰性启动 (首次 getInstance 才异步读
    // preferences 持久化快照, EditHistoryStore.initLazy) 使冷启动"登录后立刻打开编辑历史
    // 面板"的极短窗口内 entries 尚未加载完 → 面板读到空表显示空态 (fix-21 报告)。
    // 此处 (恢复链完成、UI 先行加载后) 提前触发热加载: 异步 init 与登录/恢复并行完成,
    // 用户打开面板时持久化快照已就绪。幂等 (单例 initPromise 守卫); 失败静默降级纯内存
    // (init 内部 catch, 不阻断初始化链); 不依赖登录态 — 未登录时仅多一次空表 preferences
    // 读取, 与 Notifier.init/StoriesStore.start 同位置无条件接线一致; 不改变其他初始化顺序
    EditHistoryStore.getInstance();
    // 华为 Push Kit 推送通道 (离线消息系统通知; 未配置 AGC 时 getToken 失败静默降级)
    // 内部联动登录状态: Ready 注册 / 登出注销 (TDLib registerDevice);
    // 传 this (UIAbility) 供 receiveMessage 到达回调注册 (25-1 消费端框架)
    PushKitService.getInstance().init(this);
    // FormKit 服务卡片数据推送 (未读数变化时 → 桌面卡片; 无卡片时静默)
    FormCardUpdater.getInstance().init(this.context as common.UIAbilityContext);
    // 新卡片检测: 卡片 onAddForm 只写注册表不通知主 App, 轮询比对发现新 formId 时
    // 强制推送一次当前未读 (否则应用运行期间新加的卡片初始数据恒为 0, 直到未读变化才自愈)。
    // R16 拆分: 轮询已并入 FormCardUpdater (startWatch/stopWatch/checkNewForms)
    FormCardUpdater.getInstance().startWatch();

    // 消费冷启动暂存 Want (通知点击跳转会话/快捷回复/系统分享)
    // 此时 TDLib 已恢复; UI 侧尚未订阅的事件经 postSticky 暂存投递
    // R52 (20-entry-lifecycle.md:140): 密码锁激活 (appLocked) 期间通知点击仍会经
    // WantDispatcher 切换会话 — 遮挡层有效, 无信息泄露, 属体验问题 (解锁后直接看到
    // 已切换的会话); 完整修复需跨文件: MainWindow onUnlock (MainWindow.ets:1465,
    // LockScreen onUnlock 回调) 处广播解锁事件, 本处锁定期间入队暂存、解锁后补发 (见状态文件)
    // 深链 toast 回调注入 (R16 拆分: core DeepLinkService 仅经此回调提示; 经窗口
    // UIContext 弹 toast, 窗口不可用时降级日志 — 与原 tg://join 失败提示行为一致)
    DeepLinkService.getInstance().setToastCallback((message: string): void => {
      window.getLastWindow(this.context).then((win: window.Window) => {
        win.getUIContext().getPromptAction().showToast({ message: message });
      }).catch(() => {
        L.info('tg://join 失败且窗口不可用, 无 toast 提示');
      });
    });
    // R49 F75 (R48 B10 P2-2): 代理深链应用前确认框注入 (同 toastCb 先例: core 不依赖
    // UIAbilityContext, 弹窗经窗口 UIContext; resolve true=应用代理, false=取消不应用;
    // 窗口不可用 → false, 安全默认不切换代理)
    DeepLinkService.getInstance().setConfirmCallback((server: string, port: number): Promise<boolean> => {
      return window.getLastWindow(this.context).then((win: window.Window) => {
        return showConfirmDialog(win.getUIContext(), {
          title: rs('dlink_proxy_confirm_title', '应用代理'),
          message: rs('dlink_proxy_confirm_msg', '将全部流量切换到代理 %1$s:%2$d？', server, port),
          confirmText: rs('proxy_apply', '应用'),
          danger: false,
        });
      }).catch(() => false);
    });
    if (this.pendingWant !== undefined) {
      const w = this.pendingWant;
      this.pendingWant = undefined;
      WantDispatcher.getInstance().processWant(w);
    }
    // 窗口阶段就绪: 之后的 onNewWant 直接分发; 恢复期入队的 Want 按序补发
    // (与冷启动暂存 Want 同批消费, 时序一致; 队列非空期间新到的 Want 顺延至本循环)
    // R52 (20-entry-lifecycle.md:135): 就绪位须在排空循环之后置位 — 若先置位,
    // 排空期间新到 onNewWant 走直分, 可能先于更早入队的 Want 被处理 (顺序插队)
    while (this.earlyWants.length > 0) {
      const w = this.earlyWants.shift();
      if (w !== undefined) {
        WantDispatcher.getInstance().processWant(w);
      }
    }
    this.windowStageReady = true;
  }

  onWindowStageDestroy(): void {
    L.info('Ability onWindowStageDestroy');
  }

  onForeground(): void {
    L.info('Ability onForeground');
    // 文档 §3 阶段A: AppRuntime 生命周期通知 (供平台层感知前后台)
    AppRuntime.get().onForeground();
    // 前台标志 (来电前台直开覆盖层, 不弹系统通知)
    AppConfig.getInstance().isForeground = true;
    // F23: 直播位置后台续更回前台切换 — 退订连续定位订阅, 恢复 4s 单次轮询
    // (定时器随回前台解冻; 长时任务由下方 stopBackgroundRunning 一并停止,
    // 先退订防与轮询短暂双路上报)
    LiveLocationManager.getInstance().onAppForeground();
    // 停止保活心跳
    if (this.bgTaskTimer >= 0) {
      clearInterval(this.bgTaskTimer);
      this.bgTaskTimer = -1;
    }
    // 回到前台: 停止后台长驻任务 (数据接收线程由进程保活维持)
    backgroundTaskManager.stopBackgroundRunning(this.context).catch(() => {});
    // 后台期间新添加的桌面卡片: 前台瞬间立即比对注册表强制推送 (轮询可能被后台节流)
    FormCardUpdater.getInstance().checkNewForms();
    // 后台回来自动锁检查 (离开时长 ≥ autoLockMinutes 触发密码锁屏)
    const cfg = AppConfig.getInstance();
    if (cfg.lastBackgroundAt > 0) {
      if (cfg.passcodeHash.length > 0 && cfg.autoLockMinutes > 0) {
        const away = Math.floor(Date.now() / 1000) - cfg.lastBackgroundAt;
        // FIX-A3 时间回拨守卫: 负差值 (墙上时钟回拨) 或异常大值 (> 24h 跳变) 时差值
        // 不可信, 视为 0 直接触发锁 (fail-safe) — 否则回拨后离开时长永远不足, 自动锁
        // 永不触发; 鸿蒙无安卓 uptime 单调时钟体系可用 (systemDateTime 仅墙上时钟), 无法复测后台时长
        if (away < 0 || away > 24 * 3600) {
          NotificationCenter.getInstance().post(TGEvent.LockNeeded);
        } else if (away >= cfg.autoLockMinutes * 60) {
          NotificationCenter.getInstance().post(TGEvent.LockNeeded);
        }
      }
      // 无论是否启用密码都清零: 无密码期间记录的时间若不清零, 用户之后设置密码
      // 再回前台时按旧时间起算, 可能立即误触发锁屏
      cfg.lastBackgroundAt = 0;
    }
    // FIX-46-4: 后台断流兜底补拉 — 后台曾观测到断流 (bgDropPending) 且回前台时连接
    // 已就绪 → 立即补拉会话列表+当前会话消息; 连接尚未恢复时由 Dialogs/History
    // onReconnected 链在恢复后补拉 (前台 JS 边缘检测可靠), 此处不重复触发
    if (this.bgDropPending) {
      this.bgDropPending = false;
      if (!TDLibService.getInstance().isLoadFailed()
        && TDLibService.getInstance().getConnectionState() === 'ready') {
        this.repullAfterReconnect();
      }
    }
  }

  onBackground(): void {
    L.info('Ability onBackground');
    // 文档 §3 阶段A: AppRuntime 生命周期通知 (供平台层感知前后台)
    AppRuntime.get().onBackground();
    // 后台标志 (来电弹系统通知)
    AppConfig.getInstance().isForeground = false;
    // 记录退后台时间 (自动锁时长判断)
    AppConfig.getInstance().lastBackgroundAt = Math.floor(Date.now() / 1000);
    // R50 A5 (R48 B07-1): 录音中退后台 → 自动停止录音并丢弃 (audioRecording 后台模式已
    // 移除, 无后台兜底 — 系统可能中止采集/冻结进程产出损坏文件; 事件无条件发布, 由
    // Composer 侧录音态守卫消费 (空闲 no-op), 覆盖录音中与权限申请窗口 in-flight 两态)
    NotificationCenter.getInstance().post(TGEvent.BackgroundVoiceStop);
    // 通话中退后台 → 启动画中画小窗 (静音/挂断控件)
    const callInfo = CallController.getInstance().getInfo();
    if (callInfo.phase === CallPhase.Talking || callInfo.phase === CallPhase.Connecting) {
      PiPService.getInstance().startCallPiP(this.context).catch(() => {});
    }
    // 进入后台: 申请长驻任务, 保持 TDLib 轮询线程存活收消息 (dataTransfer);
    // 播放中并入 audioPlayback — 后台播放不被系统静音+冻结 (FIX-36-3)
    // (KEEP_BACKGROUND_RUNNING 权限 + backgroundModes 已在 module.json5 声明)
    // F23: 直播共享中先切换连续定位订阅, 再由 applyBgModes 把 'location' 并入长时任务 —
    // 顺序不可颠倒: 系统对长时任务做一致性校验, 先订阅保证有进行中的定位请求可采样
    // (官方指南 location-permission-guidelines.md 步骤 3: 后台定位 = 前台定位权限 +
    // LOCATION 长时任务, 无需 LOCATION_IN_BACKGROUND 受限权限)
    LiveLocationManager.getInstance().onAppBackground();
    this.applyBgModes();
  }

  /** 当前应生效的长时任务模式列表 (FIX-36-3)。
   *  规范: task-management/continuous-task.md — 长时任务支持同时申请多种类型 (概述);
   *  同一 UIAbility 同一时刻仅支持一个长时任务 (数量限制, API≤20) → audioPlayback 不能
   *  独立申请, 必须与 dataTransfer 合并进同一任务, 否则与现有 dataTransfer 任务互斥失败;
   *  location 同理合并 (F23) — 直播位置共享中并入, 5 分钟心跳按 isFeeding 刷新回落 */
  private bgModes(): string[] {
    const modes: string[] = ['dataTransfer'];
    if (LiveLocationManager.getInstance().isFeeding()) {
      modes.push('location');
    }
    const playing = MediaPlayer.getInstance().getState() === PlayerState.Playing;
    if (playing) {
      modes.push('audioPlayback');
    }
    return modes;
  }

  /** 按当前播放态应用长时任务模式列表: 任务已存在→updateBackgroundRunning 更新类型;
   *  不存在→重新 startBackgroundRunning 申请 (幂等, 失败静默降级)。
   *  规范: continuous-task.md:106 — 后台播放被打断时系统会自行检测并停止长时任务,
   *  音频重启播放时需再次申请 (故更新失败须回落完整申请); avsession-background-scene.md:
   *  暂停/停止时主动取消对应长时任务 (模式列表回落 dataTransfer 即等效取消 audioPlayback) */
  private applyBgModes(): void {
    const modes = this.bgModes();
    backgroundTaskManager.updateBackgroundRunning(this.context, modes).catch(() => {
      // 更新失败: 长时任务尚未申请或已被系统取消 → 走完整申请流程 (含 wantAgent)
      const info: wantAgent.WantAgentInfo = {
        wants: [
          {
            // R52 (20-entry-lifecycle.md:132): ApplicationInfo 无 bundleName 属性,
            // name 即应用名 (= bundleName 包名) — 官方 wantAgent 示例
            // (js-apis-wantAgent.md getWantAgent) 与仓库惯例 (Notifier.ets:1248
            // bundleName: ctx.applicationInfo.name) 均如此取包名
            bundleName: this.context.applicationInfo.name,
            abilityName: 'EntryAbility',
          },
        ],
        actionType: wantAgent.OperationType.START_ABILITY,
        requestCode: 0,
      };
      wantAgent.getWantAgent(info).then((agent) => {
        // API12 数组重载 (支持 updateBackgroundRunning 刷新); 旧 BackgroundMode 重载无法更新进度,
        // dataTransfer 首次进度更新超 10 分钟会被系统取消 (continuous-task.md:44) → 后台收消息断流
        backgroundTaskManager.startBackgroundRunning(this.context, modes, agent).then(() => {
          this.startBgTaskHeartbeat();
        }).catch(() => {});
      }).catch(() => {});
    });
  }

  /** FIX-46-4: 连接/网络恢复后的补拉兜底 — loadChats 预载会话列表 (TDLib 触发
   *  updateNewChat/updateChatOrder 增量更新 Dialogs 列表); 当前会话有消息时以
   *  loadNewer 补拉断流期间新增消息 (幂等: 空会话/无更新/在途时短路, 不发请求)。
   *  失败静默: 由 TDLib 原生自愈 + Dialogs/History onReconnected 链兜底 */
  private repullAfterReconnect(): void {
    if (TDLibService.getInstance().isLoadFailed()) return;
    TDLibService.getInstance().loadChats(50).catch(() => {});
    const h = History.getInstance();
    if (h.getDialogId() !== 0 && h.hasMessages()) {
      h.loadNewer().catch(() => {});
    }
  }

  /** 每 5 分钟 updateBackgroundRunning 刷新长时任务, 保证后台持续收消息;
   *  刷新同时按当前播放态合并/回落 audioPlayback 模式 */
  private startBgTaskHeartbeat(): void {
    if (this.bgTaskTimer >= 0) return;
    this.bgTaskTimer = setInterval(() => {
      backgroundTaskManager.updateBackgroundRunning(this.context, this.bgModes()).catch(() => {});
      // FIX-46-4: 断流观测 — 心跳时刻连接非 ready 说明后台曾断流, 置标记供回前台兜底
      // (断流边缘事件可能因进程冻结错过 JS 侧 onReconnected 检测)
      if (TDLibService.getInstance().getConnectionState() !== 'ready') {
        this.bgDropPending = true;
      }
    }, 5 * 60 * 1000) as number;
  }

  /**
   * 系统配置变化 (深/浅色切换、语言、字体等)。
   * themeMode='auto' 时跟随系统主题: 立即重设应用 colorMode + 系统栏配色。
   */
  onConfigurationUpdate(newConfig: Configuration): void {
    try {
      // R28-FIX-J5 (R27-L7): 语言切换后重推卡片 unreadLabel — 卡片进程不支持
      // $r/resourceManager (report-B4-9), label 为 onAddForm 快照; LanguageSelectPanel
      // setAppPreferredLanguage 触发本回调 (Configuration.language 为应用当前语言,
      // 见 js-apis-app-ability-configuration.md), updateForm 仅推 label key
      if (this.lastConfigLang !== newConfig.language) {
        this.lastConfigLang = newConfig.language ?? '';
        FormCardUpdater.getInstance().pushUnreadLabel();
      }
      const cfg = AppConfig.getInstance();
      if (cfg.themeMode !== 'auto') return;
      const sysDark = newConfig.colorMode === ConfigurationConstant.ColorMode.COLOR_MODE_DARK;
      if (cfg.darkMode === sysDark) return;
      cfg.darkMode = sysDark;
      this.context.getApplicationContext().setColorMode(sysDark
        ? ConfigurationConstant.ColorMode.COLOR_MODE_DARK
        : ConfigurationConstant.ColorMode.COLOR_MODE_LIGHT);
      // 跟随系统切色时同步 V2 设计系统 ThemeManager
      ThemeManager.instance.onSystemColorModeChanged(sysDark);
      window.getLastWindow(this.context).then((win: window.Window) => {
        this.applyStatusBarTheme(win);
      }).catch(() => {});
      L.info('主题跟随系统: dark=%{public}s', String(sysDark));
    } catch (e) {
      L.warn('onConfigurationUpdate 处理失败: %{public}s', JSON.stringify(e));
    }
  }

  /** 页面加载完成 → 应用深浅色模式。官方契约: 须 loadContent 加载页面之后调用
   *  (js-apis-inner-application-applicationContext.md:869), 官方示例即置于回调内。
   *  置于回调内保证时序合法; 资源系统 (base/dark color.json) 随即切换首帧主题 */
  private applyLoadedColorMode(): void {
    this.context.getApplicationContext().setColorMode(AppConfig.getInstance().darkMode
      ? ConfigurationConstant.ColorMode.COLOR_MODE_DARK
      : ConfigurationConstant.ColorMode.COLOR_MODE_LIGHT);
  }

  /** 主窗口沉浸式设置 (见 onWindowStageCreate 调用点注释); getMainWindow 失败 200ms 重试,
   *  attempt 递增至 2 后放弃并留日志 (窗口销毁后继续重试无意义) */
  private applyMainWindowSettings(windowStage: window.WindowStage, attempt: number): void {
    windowStage.getMainWindow().then((win: window.Window) => {
      // setWindowLayoutFullScreen: API 9+ (arkts-apis-window-Window.md:1680) — 全屏布局,
      // 内容延伸到状态栏/导航栏后方; 官方建议配合 expandSafeArea 避免内容被系统栏遮挡
      win.setWindowLayoutFullScreen(true).catch(() => {});
      // R52 43 报告 P3 (规范 3.4): 平板/PC 最小窗口 380×480vp, 防窗口过小布局崩溃。
      // 旧接口 setWindowMinSize 自 API 11 起弃用 (useinstead setWindowLimits), 当前 SDK 已移除;
      // 现行 setWindowLimits(WindowLimits): API 11+ (arkts-apis-window-Window.md) — minWidth/
      // minHeight 单位默认 px, 显式 pixelUnit: window.PixelUnit.VP (API 22+, 兼容基线 22 可用)
      // 传 vp 免按屏幕密度换算; 手机全屏窗口不可拖拽缩放, 规范 3.4 明确不设限制 →
      // deviceType === 'phone' 跳过 (判定惯例同 MainWindowWidthSync.ets:88); 失败静默
      // (801 能力不支持/1300002 窗口异常/1300004 越权等, 不影响启动)
      if (deviceInfo.deviceType !== 'phone') {
        win.setWindowLimits({ minWidth: 380, minHeight: 480, pixelUnit: window.PixelUnit.VP }).catch(() => {});
      }
      this.applyStatusBarTheme(win);
    }).catch(() => {
      if (attempt < 2) {
        setTimeout(() => {
          this.applyMainWindowSettings(windowStage, attempt + 1);
        }, 200);
      } else {
        L.warn('getMainWindow 重试 %{public}d 次仍失败, 沉浸式全屏/最小窗口/状态栏主题未生效', attempt);
      }
    });
  }

  /** 系统栏内容色随主题切换 (状态栏 + 导航栏, 深色主题黑字不可见)
   *  补 navigationBarContentColor (深色下三按钮导航栏黑底黑字不可见) */
  applyStatusBarTheme(win: window.Window): void {
    const dark = AppConfig.getInstance().darkMode;
    // setWindowSystemBarProperties: API 9+ (arkts-apis-window-Window.md:2232) — 设置状态栏/
    // 导航栏颜色与内容色; 内容色须随主题同步 (深色白字/浅色深字), 颜色写 '#00000000'
    // 透明以透出顶栏毛玻璃色; 失败静默 (个别机型不支持某项属性, 不影响布局)
    win.setWindowSystemBarProperties({
      // 状态栏/导航栏透明, 顶栏毛玻璃透出色
      statusBarColor: '#00000000',
      statusBarContentColor: dark ? '#FFFFFF' : '#1F1F1F',
      navigationBarColor: '#00000000',
      navigationBarContentColor: dark ? '#FFFFFF' : '#1F1F1F',
    }).catch(() => {});
  }

  /** 系统返回键 (手机手势/三键导航) — 双入口同决策器 (契约 §2.1):
   *  Index.onBackPress 与本 onBackPressed 均同步调 BackDispatcher.handle() — 官方消费点是
   *  页面 onBackPress, 但 API12+ 部分机型 Ability 侧仍先到/兜底, 双入口各接同一决策器防漏。
   *  禁止再以 post(BackRequested) 总线当返回真源 (总线仅剩 Esc Shortcuts 过渡转发, 归
   *  Dispatcher 侧清理)。handle()=true (某层消费) → return true 应用不退; handle()=false
   *  (列表态无任何层) → 第 10 层兜底: 首次提示, 2s 内第二次才允许退出 — toast 唯一落点
   *  (Dispatcher 纯逻辑无 UI, 弹窗由本层执行; 登录/锁屏/启动屏等无订阅者状态同样适用)。 */
  onBackPressed(): boolean {
    if (BackDispatcher.handle()) {
      // 被 Dispatcher 消费的返回不计入双击退出: 复位计时器, 防"消费→未消费"连按仅凭一次
      // 退出意图直接退出 (如 2s 内 打开浮层→按返回关浮层→再按返回 误退出应用)
      this.lastBackPressedTs = 0;
      return true;
    }
    // 未消费的返回: 首次提示, 2s 内第二次才允许退出
    const now = Date.now();
    if (now - this.lastBackPressedTs < 2000) {
      return false;
    }
    this.lastBackPressedTs = now;
    // 首次拦截给用户可见反馈: 经窗口 UIContext 弹 toast (API 12+ 可用);
    // 窗口不可用 (取窗口失败) 时降级为日志
    window.getLastWindow(this.context).then((win: window.Window) => {
      // getStringByNameSync: 按资源名同步取 entry 资源 (resourceManager API 9+);
      // 资源缺失/解析异常会抛错, 由下方 .catch 降级为日志 — 不阻断返回拦截流程
      win.getUIContext().getPromptAction().showToast({
        message: this.context.resourceManager.getStringByNameSync('back_press_exit_hint'),
      });
    }).catch(() => {
      L.info('BackDispatcher 未消费, 已拦截 (连按两次退出)');
    });
    return true;
  }
}

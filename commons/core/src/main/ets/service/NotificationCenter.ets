import { Logger } from '../system/Logger';

// 事件总线 - 对应源码 NotificationCenter.java (346个事件)
const L: Logger = Logger.module('NotificationCenter');
export enum TGEvent {
  OpenChat = 300,      // [终态] 历史事件槽位: 通知/深链/分享入参 → 打开指定会话 (载荷: chatId 或 {chatId,messageId})
                       // 契约 docs/HARMONYOS-UI-REFACTOR.md §4.2: 全库已无 post/postSticky(OpenChat) 发布方
                       // (第 1 波 13 处 post + 14 处 postSticky 已全部收敛为直调), 原兼容订阅
                       // MainWindow.openChatCb 亦已删除 (MainWindow.ets 现无 OpenChat 订阅,
                       // 第 4 波全仓验收: 0 发布方 / 0 订阅方), 槽位仅作枚举历史保留;
                       // 总线不再当导航真源 — 禁止新增 post(OpenChat) 扇出打开会话;
                       // 打开会话一律直调 UiStore.getInstance().openChat(chatId, messageId?, reason)
  SwitchAccount = 301, // 多账号切换 → 主窗口重载 (账号序号参数)
  ShareReceived = 302, // 系统分享接收 → 转发面板 (参数: 分享文本单字符串, text+'\n'+url; 非 uri/mimeType 结构)
  LockNeeded = 303,    // 后台回来超时 → Index 弹密码锁屏
  OpenGlobalSearch = 304, // hashtag 点击 → 全局搜索预填关键词 (query 参数)
  ComposerPrefill = 305,  // bot_command 点击 → 输入框预填命令 (text 参数)
  RestoreDone = 306,      // TDLib 会话恢复完成 → Index 收起启动屏
  ProxyApplied = 307,     // tg://proxy 深链应用代理 → ProxySettingsPanel 刷新 (TDProxyConfig 参数)
  WebAppOpen = 308,       // WebApp/Mini App 按钮 → 应用内 ArkWeb 打开 (url 参数)
  BackRequested = 309,    // 系统返回键 → UI 层逐级关闭 (参数: {consumed:boolean} 结果对象)
  CallOpen = 310,         // 来电/接听 → MainWindow 弹通话覆盖层 (参数: {peerId,peerName,isVideo})
  ChatBgChanged = 311,    // 聊天背景切换 → HistoryPanel 刷新 (参数: 背景索引)
  ChatFloaterChange = 312, // 聊天内浮层开关 → MainWindow 返回键优先级 (参数: boolean, HistoryPanel 上报)
  ProfileUpdated = 313,   // 资料/头像保存成功 → AccountHeaderRow 等刷新 (无参数)
  ProxyModeChanged = 314, // 代理模式被外部改写 (快捷编辑器应用) → 存活面板停自动切换并重载 (无参数)
  OpenSettings = 315,     // tg://change_number 深链 → 打开设置页对应分区 (参数: {page:string})
  SelectCopyRequested = 316,   // B11: 多选态 Ctrl+C → 复制选中消息文本 (无参数; MainWindowShortcuts 发布, HistoryPanel 消费)
  SelectDeleteRequested = 317, // B11: 多选态 Delete → 删除选中消息 (无参数; 确认对话框在消费侧 batchDelete 内)
  OpenStories = 318,           // 故事圆环/卡片点击 → 打开全屏查看器 (参数: {chatId, storyId, isSelf}; DialogsScreen 发布+消费, R12)
  PollCreateRequest = 319,     // 机器人键盘 requestPoll 按钮 → 打开投票创建面板 (参数: {forceQuiz:boolean}; MessageRowContent 发布, Composer 消费, R13)
  OpenGroupCall = 320,         // 会话头部语音聊天按钮 → 打开群通话面板 (参数: {chatId:number, start:boolean}; MainWindow 发布, HistoryPanel 消费, R15-37g)
  GroupCallChatState = 321,    // 会话级 video chat 状态变化 (参数: chatId; GroupCallController 发布, TGChatHeader 订阅刷新头部入口显隐, R15-37g)
  ScanResult = 322,            // R19-SCAN 路由契约: 扫码完成 → 结果路由 (参数: 扫码文本单字符串; 休眠接线 — 无发布者, 实际扫码流走 DialogsScreen.dispatchScanResult 直连; EntryAbility 保留订阅 → TGLinkRouter.openScanResult 作契约兜底, 见 report-R19-scan.md)
  OpenGiftPanel = 323,         // 礼物消息/礼物码深链 → 打开领取面板 (参数: {code?,chatId?,messageId?,giftText?,giftFrom?,giftMonths?}; MessageRowContent/TGLinkRouter 发布, MainWindow 消费, R24)
  CallBackOpen = 324,          // R29 FIX-B1: 历史回拨呼出 → MainWindow 弹通话覆盖层并发起呼出 (参数: {peerId,peerName,isVideo}; HistoryPanel 发布, MainWindow 消费; 非粘性 — 发布时 MainWindow 必已存活订阅)
  FolderSwitchRequested = 325, // R29-45-3: 键盘文件夹切换 (参数: {kind:string, value:number}; kind='delta'|'index';
                               //  MainWindowShortcuts 发布, DialogsScreen 订阅调 switchFolder, R29-45)
  ShowScheduledRequested = 326, // R29-45-3: Ctrl+Shift+S 打开定时消息列表 (无参数; MainWindowShortcuts 发布,
                               //  HistoryPanel 订阅 → overlayPage='scheduled', 同 TGScheduledBanner.onView 链路)
  OpenDateJump = 327,           // 状态行日期点击 → 打开日期跳转浮层 (参数: {date:number} 消息时间戳 unix 秒;
                               //  MessageBubble.onDateTap 发布, HistoryPanel 订阅预填 MediaJumpCalendar 后按日期定位, R38 FIX-14)
  ProxyStateChanged = 328,      // R49-F88: 代理启用状态已落盘变化 (ProxySettingsPanel.syncAppConfig 发布) →
                                //  MainWindow 刷新 TGConnBadge「· 代理」后缀 (无参数; 深链/快捷编辑器走既有 ProxyApplied/ProxyModeChanged)
  BackgroundVoiceStop = 329,    // R50 A5 (R48 B07-1): 退后台/熄屏自动停止录音 (EntryAbility.onBackground/screenOffCb 发布,
                                //  Composer 消费 → cancelActiveVoiceRecord + 提示; 无参数; 空闲时消费侧守卫 no-op)
  RecordAborted = 330,          // R50 A5 (R48 B07-1 ②): AVRecorder 意外中断 (VoiceRecorder error 回调发布, Composer 消费
                                //  → 复位录音 UI 丢弃; 损坏文件已由 VoiceRecorder 删除, 防发送; 无参数)
  SelectAllRequested = 331,     // X16: 多选态 Ctrl+A 全选/取消全选 (无参数; MainWindowShortcuts 发布,
                                //  HistoryPanel 消费: 非多选态进入多选并全选, 无可选消息忽略)
  CallReactionReceived = 332,   // R55 T1-2/3-5: 通话中收到对端反应回放 (参数: {reaction:string} emoji;
                                //  CallController 发布 — updateNewCallSignalingData react: 自定载荷;
                                //  CallScreen 走 listener onReactionReceived, 本事件供非 CallScreen
                                //  表面消费 (PiP/实况窗等反应浮层))
  MyChatStatusChanged = 333,    // P1 禁言回流: 自己在群/频道中的成员状态/写权限变化 → 输入区实时刷新
                               //  (服务层 update 路由发布: updateChatMember tl:11078 中 member_id 为自身
                               //  status 变化 — 被禁言/解除/升管降管/被移除, 或 updateChat.permissions
                               //  变化; 参数: chatId 数字)
                               //  消费方: Composer 复位 lastPermChatId 守卫后重查写权限 (提示条/发送拦截),
                               //  现状仅会话切换/切号时重查 — 停在受限会话中被禁言/解禁不刷新即本事件缺口
                               //  发布用 postSticky (粘性多槽): 冷启动权限事件先于 Composer 订阅到达时
                               //  多槽暂存, 首个订阅者注册时依序补发; 终态写权限应收 store, 事件为过渡形态)
  StoryPostRequested = 334,    // R63-B4: 发布故事入口 (无参数; xl 宽屏 FolderSideBar 发布钮经
                               //  MainWindowColumns 发布, DialogsScreen 订阅 → showStoryPost=true;
                               //  窄断点发布钮在 TGFolderChipsBar 直调不经总线)
  PlaybackStopRequested = 335, // R64-V3 播放停播请求 — addAccount/logout 等非切换路径;
                               //  发布方 core, 消费方 @tgoh/video MediaPlayer 自行 stop
                               //  (SwitchAccount 广播由 switchTo 路径覆盖, 本事件补其余
                               //  账号变更路径; MediaViewerSession 同订阅本事件自关查看器)
}

type EventCallback = (...args: Object[]) => void;

// JSON.stringify(Error) 产出 {} (Error 属性不可枚举), 异常诊断信息丢失 (堆栈尤甚) → Error 显式取 stack/message, 其余按 String 兜底
function errText(e: Object): string {
  return e instanceof Error ? (e.stack ?? e.message) : String(e);
}

// 粘性事件 (postSticky) 契约: 无订阅者时暂存载荷, 首个订阅者 observe 时依序投递并清空 —
// R61 (设计文档 §5.3): 多槽队列语义 — 冷启动窗口内多次同事件 (如两条通知点击/深链+分享)
// 全部暂存, 首个订阅者注册时逐条投递; 旧单槽覆盖会丢先写载荷。过期清理见 STICKY_TTL_MS。
interface StickyEntry {
  args: Object[];
  ts: number; // 暂存时刻 (Date.now() 毫秒), 超过 STICKY_TTL_MS 视为过期
}

export class NotificationCenter {
  private static readonly STICKY_TTL_MS = 30 * 60 * 1000; // sticky 最长驻留 30 分钟: 覆盖冷启动/登录等待窗口, 超时条目在下次 postSticky/observe 时清理, 防无订阅者事件永久驻留内存
  private static instance: NotificationCenter;
  private observers: Map<number, Set<EventCallback>> = new Map();
  /** 粘性事件载荷队列 (冷启动通知点击/分享先于 UI 订阅到达, 首个订阅者注册时依序投递;
   *  多槽队列防覆盖丢失, 过期清理见 STICKY_TTL_MS) */
  private sticky: Map<number, StickyEntry[]> = new Map();

  static getInstance(): NotificationCenter {
    if (!NotificationCenter.instance) {
      NotificationCenter.instance = new NotificationCenter();
    }
    return NotificationCenter.instance;
  }

  post(event: TGEvent, ...args: Object[]): void {
    const callbacks = this.observers.get(event);
    if (callbacks) {
      for (const cb of callbacks) {
        try { cb(...args); } catch (e) {
          // 回调异常吞掉但留痕, 避免故障无痕难排查 (如 BackRequested 消费链)
          L.warn('NotificationCenter post 回调异常 event=%{public}d: %{public}s', event, errText(e as Object));
          // 结果对象模式事件 (如 BackRequested {consumed:boolean}): 消费者异常中断时置 consumed=true
          // 视为已消费, 保证 Esc/返回键消费链不静默断裂 → 直接退出应用
          const resultObj = args[0] as Record<string, Object> | undefined;
          if (resultObj !== undefined && resultObj['consumed'] !== undefined) {
            resultObj['consumed'] = true;
          }
        }
      }
    }
  }

  /** 粘性发布: 有订阅者立即投递, 无订阅者暂存载荷等首个订阅者 (多槽队列) */
  postSticky(event: TGEvent, ...args: Object[]): void {
    this.purgeExpiredSticky();
    const callbacks = this.observers.get(event);
    if (callbacks && callbacks.size > 0) {
      this.post(event, ...args);
      return;
    }
    // R61: 多槽 — 冷启动窗口内多次同事件全部暂存 (旧单槽 set 覆盖丢先写载荷)
    let arr = this.sticky.get(event);
    if (arr === undefined) {
      arr = [];
      this.sticky.set(event, arr);
    }
    // 对象字面量须有显式类型 (ArkTS 禁无类型字面量) → 先标注 StickyEntry 再入队
    const entry: StickyEntry = { args: args, ts: Date.now() };
    arr.push(entry);
  }

  /** 清理过期 sticky (超过 STICKY_TTL_MS): 无订阅者事件的载荷不永久驻留内存; 仅在 postSticky/observe 入口触发, 无定时器开销 */
  private purgeExpiredSticky(): void {
    const now = Date.now();
    const expired: number[] = [];
    this.sticky.forEach((entries: StickyEntry[], event: number) => {
      const alive: StickyEntry[] = entries.filter((e: StickyEntry): boolean => now - e.ts <= NotificationCenter.STICKY_TTL_MS);
      if (alive.length === 0) {
        expired.push(event);
      } else {
        this.sticky.set(event, alive);
      }
    });
    for (const ev of expired) {
      this.sticky.delete(ev);
    }
  }

  /** 订阅事件。返回取消函数 — 组件 aboutToDisappear 直接调用即可退订,
   *  无需保存"同一回调引用"纪律 (R61, 设计文档 §5.3; 全库现有 remove 调用仍兼容)。
   *  粘性事件: 首个订阅者注册时依序投递全部暂存载荷并清空 (多槽队列语义)。 */
  observe(event: TGEvent, callback: EventCallback): () => void {
    // has+get 两步改 get+判空 (ArkTS 禁非空断言; 语义等价)
    const existing = this.observers.get(event);
    if (existing === undefined) {
      const fresh: Set<EventCallback> = new Set<EventCallback>();
      fresh.add(callback);
      this.observers.set(event, fresh);
    } else {
      existing.add(callback);
    }
    // 粘性事件: 首个订阅者注册时依序投递全部暂存载荷 (一次性; 过期条目已由 purgeExpiredSticky 丢弃)
    this.purgeExpiredSticky();
    const pending = this.sticky.get(event);
    if (pending !== undefined) {
      this.sticky.delete(event);
      for (const entry of pending) {
        try { callback(...entry.args); } catch (e) {
          L.warn('NotificationCenter sticky 补发回调异常 event=%{public}d: %{public}s', event, errText(e as Object));
        }
      }
    }
    return (): void => {
      this.remove(event, callback);
    };
  }

  remove(event: TGEvent, callback: EventCallback): void {
    const set = this.observers.get(event);
    if (set) {
      set.delete(callback);
      if (set.size === 0) {
        this.observers.delete(event); // 空 Set 及时清理, 避免 observers 表只增不减
      }
    }
  }
}

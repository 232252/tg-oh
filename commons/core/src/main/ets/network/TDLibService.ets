// TDLib 服务 - 通过 NAPI 桥接 libtdjson.so (TDLib 1.8.66)
// 多账号门面: 内部按账号序号管理多个 TDLibClient (native createClientId 支持多实例),
//   所有方法委托给"当前活跃账号" (activeClient), 数据层 (Dialogs/History) 天然跟随切换。
//   init()            确保引擎 + 创建账号 0 客户端 + 启动事件轮询
//   createAccount(i)  新建账号客户端 (独立数据库目录 acct_<i>)
//   switchAccount(i)  切换活跃账号 (UI 层配合 reset 数据)
//   send(method, ...) 发送 TDLib 请求 (Promise 化, @extra 关联响应)
//   onUpdate()        注册 update 事件监听 (updateNewMessage 等)
//   setup()           设置 TDLib 参数 (setTdlibParameters) - 登录前必须调用
//   setProxy(cfg)     配置 SOCKS5/MTProto 代理 (addProxy, 可在 setup 前调用)
//   requestQrCode()   请求二维码登录 (requestQrCodeAuthentication)
//   confirmQrCodeAuthentication(link) 确认其他设备扫码登录 (X05: tg://login 深链消费端)
// 登录状态机: authorizationStateWaitPhoneNumber → waitCode → waitPassword → ready
//   authorizationStateWaitOtherDeviceConfirmation → 二维码待扫描 (link 字段)
import { rs } from '../service/ResText';
import tdlib from 'libtdlib.so';
import { Logger } from '../system/Logger';
import { removeDirRecursive } from '../util/FileUtil';
import { fileIo as fs } from '@kit.CoreFileKit';
import { image } from '@kit.ImageKit';
// R53 F003/Y03: 发图/视频预处理下放 taskpool worker (REMAINING_GAPS #11) — @Concurrent 任务
// 与派发封装集中在 network/MediaPreprocess.ets (worker 内无 UI 上下文, cacheDir 由调用方经
// AppContext 取后传入; 任务派发失败自动降级主线程内联, 行为与迁移前一致)
import { preprocessPhoto as preprocessPhotoOffload, probeVideoMeta as probeVideoMetaOffload } from './MediaPreprocess';
import { AppConfig } from '../service/AppConfig';
import { AppContext } from '../service/AppContext';
import { PendingOutbox } from '../service/PendingOutbox';
import { TDLibClient, TDAuthState, TDError, TD_TIMEOUT_CODE } from './TDLibClient';
import { TDLibProxy, TDProxyConfig } from './TDLibProxy';
import { TDLibSticker } from './TDLibSticker';
import { TDLibChatOps, ChatNotificationDetail } from './TDLibChatOps';
// R61 §4.3: 消息/文件/授权域拆分 (纯 send 包装下沉, TDLibService 组合委托, 签名不变)
import { TdMessage } from './TdMessage';
import { TdFile } from './TdFile';
import { TdAuth } from './TdAuth';
// V168 下沉: 实时位置共享业务状态 → LiveLocationManager (循环引用同 Dialogs↔Notifier 先例,
// 运行期函数内延迟取用, 见 LiveLocationManager 头注释; TDLibService 保留薄转发)
import { LiveLocationManager } from '../service/LiveLocationManager';
// V168 下沉: emoji 主题缓存组 → EmojiThemeCache (UI 主题缓存非网络门面职责)
import { EmojiThemeCache } from '../service/EmojiThemeCache';
import { TGStakeDiceState } from '../model/Models';
import { Notifier } from '../system/Notifier'; // R49 F92 (A25 P3-25-1): 后台账号事件钩子 onBackgroundEvent 消费 (updateScopeNotificationSettings 活跃侧特判已移入 Notifier 自订阅 — R54 F25; 循环引用同 Dialogs↔Notifier 先例, 运行期函数内延迟取用)
// V167: ChatNotificationDetail 移至 TDLibChatOps.ets (re-export 保持调用方 import 路径不变)
export { ChatNotificationDetail } from './TDLibChatOps';
// R16: 无状态工具拆分 (network/tdtools/): 代理/投票/骰子 载荷纯构造与常量
// V166: 骰子载荷构造 (buildDiceContent 等) 与 stake 解析 (parseStakeDiceState) 随贴纸域
// 下沉 TDLibSticker.ets; 此处仅保留 DICE_EMOJI_DEFAULT 的 re-export (见下, 调用方路径不变)
// R54 F25 (R48 B02 §3.3 建议): ChatThemeStore 导入已移除 — updateChatTheme 特判移出 routeEvent
// 后由 ChatThemeStore 自订阅公开 onUpdate 通道 (构造期挂载, 见 ChatThemeStore.ets), 本类不再反向依赖

const L: Logger = Logger.module('TDLibService');
export { TDAuthState };
// TDError 定义于 TDLibClient.ets (B5 回归: 消除 ambiguous star export), 此处 re-export
// 保持 History/Dialogs/GroupCallController 等消费方从 TDLibService 导入的路径不变
export { TDError } from './TDLibClient';
// V163: 代理接口移入 TDLibProxy.ets, 此处 re-export 保持调用方 import 路径不变
// 域拆分进度表 (03-tdlib-media-proxy.md:95 分批迁移):
//   ① V163 已下沉: setProxy/editProxy/getProxies → TDLibProxy.ets (委托 proxyOps)
//   ② V164 已下沉: 文件下载/存储域 (downloadFile/cancelDownloadFile/deleteFile/getFile/
//      getMapThumbnailFile/getStorageStatistics/getStorageStatisticsDetail/clearStorageCache)
//      → R56 C2 已删 TDLibMedia.ets 整类, 方法体直调 this.send (零逻辑纯转发无保留价值)
//   ③ V165 已下沉 (R53 Y10): 代理查询/探测/恢复组 (getActiveProxyId/pingProxyOnce/
//      tryAutoEnableProxy/probeHost/restoreProxy + AppConfig 持久化键) → TDLibProxy.ets;
//      restoreProxy 委托, 登录降级链 sendWithDirectFallback 经 proxyOps 调查询/探测组
//   ④ V168 已下沉: removeProxy/disableProxy → TDLibProxy.ets (委托 proxyOps; 消费方含
//      ProxyAutoSwitcher 经薄转发兼容, 登录降级链 sendWithDirectFallback 直调 proxyOps)
//      R56 C3: getProxies/removeProxy/disableProxy 3 个空转发已并入本类直调 send
//   ⑤ V166 已下沉 (R54 F13): 贴纸/表情/骰子/动画域 (状态表情 setEmojiStatus/getDefaultEmojiStatuses/
//      getRecentEmojiStatuses, 贴纸与贴纸集管理, sendDice/sendGame/sendStakeDice, 骰子白名单,
//      收藏动画, @gif inline 搜索, getCustomEmojiStickers) → TDLibSticker.ets (委托 stickerOps);
//      域类注入: sendFn + update 订阅 (refreshDiceEmojis/refreshStakeDiceState 挂事件) + sendMessage
//      骨架组装 (sendCustomEmoji 复用 buildSendMessageParams);
//      V168 已下沉: 聊天 emoji 主题缓存组 (getEmojiChatThemes/onEmojiChatThemesChange/
//      removeEmojiChatThemesChangeListener + ensureEmojiThemeSubscribed/applyEmojiChatThemes)
//      → EmojiThemeCache.ets (init 自订阅 ensureSubscribed, 薄转发保持 InfoPanel 调用兼容)
//   ⑥ V167 已下沉 (R55 fix-55): 会话域 → TDLibChatOps.ets (委托 chatOps): 会话列表/详情/创建,
//      Chat 设置 (标题/头像/描述/背景/emoji 主题/草稿/通知/置顶/归档/已读/可用反应), 文件夹与
//      文件夹邀请链接, 群组/超群创建与成员/权限/封禁管理, 论坛话题, 入群申请, 邀请链接,
//      群统计/Boost, 事件日志, 拉黑组, transferChatOwnership, SendAs, getChatBotCommands,
//      getBasicGroupFullInfo, 举报组 (reportChatPhoto 等) 93 方法 + ChatNotificationDetail 接口;
//      消息域 (定时/置顶/已读/举报/历史) 保留本类, 下轮随迁
//   ⑦ V168 已下沉: 实时位置共享业务状态 (liveSessions/liveFlushTimer + startLiveLocation/
//      updateLiveLocationPosition/stopLiveLocation/hasLiveLocation + ensureLiveFlushTimer/
//      maybeStopLiveFlushTimer/flushLiveLocations/normalizeLivePeriod) → LiveLocationManager.ets
//      (薄转发保持调用方兼容; buildLocationPayload 因 sendVenue/setBusinessLocation 共用保留本类)
export { TDProxyConfig, TDLibProxyItem } from './TDLibProxy';

export type TDUpdateCallback = (update: Record<string, Object>) => void;

/** 授权状态变化回调 (LoginPage 等订阅) */
export type TDAuthStateCallback = (state: TDAuthState, data?: Record<string, Object>) => void;

// TDError 统一复用 TDLibClient.ets 定义 (B5 回归: 原双定义字段一致, 消除 ambiguous star export)

/** 代理配置 (setProxy 入参), 与 AppConfig 字段对齐 */
// V163: TDProxyConfig 已移至 TDLibProxy.ets (re-export 保持兼容), 此处删除本地定义


/**
 * 链接预览选项 (R9 17-1, 对照 td_api.h linkPreviewOptions tl:17287)。
 * 用于 getLinkPreview 请求与 sendMessage 发送时透传 (inputMessageText.link_preview_options, tl:13420)。
 *  - is_disabled: true 时 TDLib 不发预览请求 (等价旧 disable_web_page_preview)
 *  - url: 指定预览的 URL; 留空由 TDLib 从文本自动提取第一个链接
 *  - force_small_media / force_large_media: 强制小/大媒体 (互斥, 优先大)
 *  - show_above_text: 预览卡片显示在文本上方 (PC 客户端习惯: 默认卡片在文本下方)
 */
export interface TDLinkPreviewOptions {
  is_disabled?: boolean;
  url?: string;
  force_small_media?: boolean;
  force_large_media?: boolean;
  show_above_text?: boolean;
}

/**
 * 账号后台同步快照 (FIX-46-5: 非活跃账号事件也维护的轻量数据缓存, 但不触发 UI 通知)。
 *  - 每个 TDLibClient 的业务事件都会更新本快照 (活跃/非活跃账号一视同仁), 更新开销 O(1):
 *    仅读取 1~3 个标量字段, 不做全量载荷解析/序列化 (防 46-9 非活跃账号事件风暴)。
 *  - 非活跃账号的业务事件此前被 routeEvent 直接丢弃, 切号后数据层只能全量重拉;
 *    现快照由所有账号事件持续更新, UI 侧可经 getAccountSnapshot(index) 在切号瞬间
 *    读取非活跃账号的未读数缓存 (R49 F85: 账号面板消费点已接线 — AccountSwitchPanel.ets:46/:74
 *    getAccountSnapshot.unreadCount 3s 轮询, FIX-26-1; R52 X18: 数据侧补全量 getter
 *    getAccountSnapshots(); R53 X18/Y04: 主窗口 dock 徽标消费点已接线 (MainWindow
 *    refreshMultiAccountUnread), 快照条目随账号移除/清盘同步删除 (removeAccount/
 *    clearAccountData), getAccountSnapshots 另按存活客户端二次过滤, 见方法 JSDoc)。
 */
export interface TDAccountSnapshot {
  /** 最后收到业务事件的时间戳 (ms; 0=尚未收到) */
  lastEventAt: number;
  /** 累计业务事件数 (诊断/事件风暴观测) */
  eventCount: number;
  /** updateUnreadMessageCount.unread_count (tl:37900; -1=未收到, 与 Dialogs.getTotalUnread 同口径) */
  unreadCount: number;
  /** updateUnreadMessageCount.unread_unmuted_count (tl:37901; -1=未收到) */
  unreadUnmutedCount: number;
  /** updateUnreadMessageCount.unread_mention_count (tl:37902; -1=未收到) */
  unreadMentionCount: number;
}

// R16: 骰子白名单默认值移入 network/tdtools/DiceConsts.ets; R56 C14: 经 TDLibService 的
// re-export 零消费方 (Index.ets:26 直出), 已删, 调用方改从 DiceConsts 导入

/** R14 域37: 构造 MessageSender 载荷 (td_api.h messageSenderUser:21334 / messageSenderChat:21351)。
 *  群通话 participant_id 复用该结构: userId/chatId 二选一 (以频道身份加入/操作传 chatId)。
 *  供 joinVideoChat / toggleGroupCallParticipantIsMuted / setGroupCallParticipantVolumeLevel /
 *  toggleGroupCallParticipantIsHandRaised 的 participantId 参数使用。 */
export function groupCallMessageSender(userId?: number, chatId?: number): Record<string, Object> {
  if (chatId !== undefined && chatId !== 0) {
    return { '@type': 'messageSenderChat', 'chat_id': chatId };
  }
  return { '@type': 'messageSenderUser', 'user_id': userId ?? 0 };
}

// V168: TDLiveLocationSession 接口随 liveSessions 迁移至 LiveLocationManager.ets;
// R56 C14: re-export 全仓零消费方, 已删 (需要时从 LiveLocationManager 导入)


export class TDLibService {
  private static instance: TDLibService;
  /** 账号客户端表 (key: 账号序号, 与数据库目录 acct_<index> 对应) */
  /** V163: 代理域操作委托 (network/TDLibProxy.ets, 调用点零改动; V165 扩展查询/探测/恢复组) */
  private proxyOps: TDLibProxy = new TDLibProxy((m: string, p: Record<string, Object | null>, t?: number) => this.send(m, p, t));
  /** V166: 贴纸/表情/骰子/动画域委托 (network/TDLibSticker.ets; 依赖注入三件套:
   *  sendFn + update 订阅 (refreshDiceEmojis/refreshStakeDiceState 挂 updateDiceEmojis/
   *  updateStakeDiceState 事件, 走公开 onUpdate 通道) + sendMessage 骨架组装
   *  (sendCustomEmoji 复用私有 buildSendMessageParams — 域类跨域依赖说明见 TDLibSticker.ets 头注释) */
  private stickerOps: TDLibSticker = new TDLibSticker(
    (m: string, p: Record<string, Object | null>, t?: number) => this.send(m, p, t),
    (cb: (update: Record<string, Object>) => void) => this.onUpdate(cb),
    (chatId: number, content: Record<string, Object>, scheduleDate: number, silent: boolean,
      topicId: number, replyToMessageId: number) =>
      this.buildSendMessageParams(chatId, content, scheduleDate, silent, topicId, replyToMessageId));
  /** V167: 会话域操作委托 (network/TDLibChatOps.ets; 方法签名不变, 调用点零改动) */
  private chatOps: TDLibChatOps = new TDLibChatOps((m: string, p: Record<string, Object | null>, t?: number) => this.send(m, p, t));
  /** R61 §4.3: 消息域操作委托 (network/TdMessage.ets; 纯 send 包装, 签名不变) */
  private msgOps: TdMessage = new TdMessage((m: string, p: Record<string, Object | null>, t?: number) => this.send(m, p, t));
  /** R61 §4.3: 文件域操作委托 (network/TdFile.ets) */
  private fileOps: TdFile = new TdFile((m: string, p: Record<string, Object | null>, t?: number) => this.send(m, p, t));
  /** R61 §4.3: 授权/账号安全域操作委托 (network/TdAuth.ets) */
  private authOps: TdAuth = new TdAuth((m: string, p: Record<string, Object | null>, t?: number) => this.send(m, p, t));
  private accounts: Map<number, TDLibClient> = new Map();
  /** 01-tdlib-service.md:105: clientId→client 反查表 (routeEvent 每事件 O(1) 定位, 替代
   *  线性遍历 accounts; 维护点: createAccount/clearAccountData 的 create() 后写入,
   *  init() 统一重建, destroy() 清空 — clientId 仅 create() (createClientId) 时变更) */
  private clientByCid: Map<number, TDLibClient> = new Map();
  /** 当前活跃账号序号 (所有请求/回调作用于此账号) */
  private activeIndex: number = 0;
  private updateCallbacks: Set<TDUpdateCallback> = new Set();
  private authStateCallbacks: Set<TDAuthStateCallback> = new Set();
  /** F64 (B02-1): 待同意服务条款监听 (updateTermsOfService 载荷; undefined=无待同意条款) */
  private termsOfServiceCallbacks: Set<(terms: Record<string, Object> | undefined) => void> = new Set();
  private pollTimer: number = -1;
  /** P3-4 (04-napi-cpp.md:95): native 事件队列丢弃观测 — 累计值上次日志值 (变化才记) */
  private lastDropCount: number = 0;
  /** P3-4: 旧产物 (libtdlib.so 无 getDropCount 导出) 时关闭观测, 防每 tick 报错刷屏 */
  private dropCountSupported: boolean = true;
  /** native 引擎/轮询是否已启动 (全局只启动一次) */
  private engineStarted: boolean = false;
  private loadFailed: boolean = false;

  /** 连接状态: 'empty' | 'connecting' | 'updating' | 'ready' (updateConnectionState) */
  private connectionCallbacks: Set<(state: string) => void> = new Set();
  /** 断线恢复回调 (连接状态从非 ready 恢复为 ready 时触发一次, 供数据层刷新) */
  private reconnectedCallbacks: Set<() => void> = new Set();
  /** 当前是否处于 ready 连接态 (ready 沿检测) */
  private connReady: boolean = false;
  /** FIX-46-5: 每账号后台同步快照 (key=账号序号; 所有账号事件都更新, 不触发 UI) */
  private accountSnapshots: Map<number, TDAccountSnapshot> = new Map();

  static getInstance(): TDLibService {
    if (!TDLibService.instance) {
      TDLibService.instance = new TDLibService();
    }
    return TDLibService.instance;
  }

  /** 当前活跃客户端 (可能 undefined: 引擎未启动/创建失败) */
  private active(): TDLibClient | undefined {
    return this.accounts.get(this.activeIndex);
  }

  /** 当前活跃账号序号 */
  getActiveIndex(): number {
    return this.activeIndex;
  }

  /** 取账号后台同步快照 (46-5)。账号未收到任何事件时返回零值快照 (unread* 为 -1=未收到)。 */
  getAccountSnapshot(index: number): TDAccountSnapshot {
    const s = this.accountSnapshots.get(index);
    if (s) return s;
    return { lastEventAt: 0, eventCount: 0, unreadCount: -1, unreadUnmutedCount: -1, unreadMentionCount: -1 };
  }

  /** 取全部账号未读快照副本 (46-5, R52 X18 数据侧)。返回新 Map 防调用方误改内部缓存;
   *  仅含「已收到业务事件 且 客户端仍存活」的账号 (键集 ⊆ 存活账号): 已移除/已清盘账号的
   *  条目在 removeAccount/clearAccountData 已同步删除 (R53 Y04), 此处再按 accounts 存活集
   *  二次过滤兜底 — 消费方 MainWindow refreshMultiAccountUnread 累加 dock 徽标时
   *  不误计已删账号 (R54 F29 一致性收口);
   *  未收到事件账号的零值快照 (unread*=-1) 请用 getAccountSnapshot(index)。 */
  getAccountSnapshots(): Map<number, TDAccountSnapshot> {
    const out: Map<number, TDAccountSnapshot> = new Map();
    this.accountSnapshots.forEach((s: TDAccountSnapshot, idx: number) => {
      if (this.accounts.has(idx)) {
        out.set(idx, s);
      }
    });
    return out;
  }

  /** 取账号客户端 (不存在返回 undefined) */
  getAccount(index: number): TDLibClient | undefined {
    return this.accounts.get(index);
  }

  /** 切换活跃账号 (UI 层需配合 reset 数据并重载)。返回切换后账号是否 Ready。 */
  switchAccount(index: number): boolean {
    const target = this.accounts.get(index);
    if (!target) return false;
    this.activeIndex = index;
    // ready 沿基线重置 (新账号的初始连接态不触发重连回调)
    this.connReady = target.connectionState === 'ready';
    // 广播新账号的授权状态 (UI 据此切换 登录页/主窗口)
    this.authStateCallbacks.forEach((cb) => {
      try { cb(target.authState); } catch (e) { /* ignore */ }
    });
    // 补发新账号的连接状态基线 (登录页/状态栏避免残留旧账号连接态, 直到下次 updateConnectionState)
    this.connectionCallbacks.forEach((cb) => {
      try { cb(target.connectionState); } catch (e) { /* ignore */ }
    });
    // F64: 补发新账号的待同意条款基线 (登录页 ToS 弹窗不残留/不丢失, 同 authState 广播范式)
    this.termsOfServiceCallbacks.forEach((cb) => {
      try { cb(target.lastTermsData); } catch (e) { /* ignore */ }
    });
    return target.authState === TDAuthState.Ready;
  }

  /** 创建新账号客户端 (独立数据库目录 acct_<index>), 创建后不自动切换 */
  createAccount(index: number): TDLibClient {
    let client = this.accounts.get(index);
    if (!client) {
      client = new TDLibClient(index);
      client.create();
      this.accounts.set(index, client);
      // 反查表维护点 (clientId 在本方法唯一赋值路径)
      if (client.clientId > 0) this.clientByCid.set(client.clientId, client);
    }
    return client;
  }

  /** R53 Y11 (R52 P3-3 未落实项): 移除账号客户端条目 (AccountManager.unregister /
   *  addAccount 失败回滚配套)。close 并从 accounts/clientByCid/accountSnapshots
   *  移除并委托 LiveLocationManager.removeAccountSessions 清理直播会话 — 原链路仅 close:
   *  addAccount 空闲序号分配跳过其 index (不复用), 长会话累积 native clientId/内存条目
   *  (R53 审计 08-data-account-avatar.md P3-2)。
   *  约定: 活跃账号 (登出路径) 由 clearAccountData close+删库+重建复用, 不调用本方法
   *  (同 AccountManager.unregister 约定); 误删活跃账号时防御性回落到账号 0,
   *  active() 有确定行为 (无客户端时 send 走 reject, 见 send 空客户端分支)。 */
  removeAccount(index: number): void {
    const client = this.accounts.get(index);
    if (client) {
      // 反查表维护点 (clientId 仅 create() 时变更, 见 clientByCid 字段注释);
      // 先删反查表再 close: 该 clientId 的残留事件到达时 routeEvent 反查即弃
      if (client.clientId > 0) {
        this.clientByCid.delete(client.clientId);
      }
      try {
        client.close();
      } catch (e) {
        // close 失败 (已关闭/半初始化) 不影响条目移除
      }
      this.accounts.delete(index);
    }
    this.accountSnapshots.delete(index);
    // 35b: 该账号的直播位置会话随账号移除注销 (V168 下沉 LiveLocationManager.removeAccountSessions;
    // 服务端共享随客户端 close 自然过期, 删除防会话表残留引用已删账号)
    LiveLocationManager.getInstance().removeAccountSessions(index);
    // 防御: 正常路径只移除非活跃账号; 误删活跃账号时回落 0, 防 active() 悬空
    if (index === this.activeIndex) {
      this.activeIndex = 0;
    }
  }

  getClientId(): number {
    const c = this.active();
    return c ? c.clientId : 0;
  }

  getAuthState(): TDAuthState {
    const c = this.active();
    return c ? c.authState : TDAuthState.None;
  }

  /** 当前授权状态附带数据 (二维码 link / 验证码类型等, UI 重新订阅时取回) */
  getAuthData(): Record<string, Object> | undefined {
    const c = this.active();
    return c ? c.lastAuthData : undefined;
  }

  /** 原生库是否加载失败 (init 时 createClientId 抛异常或返回 0) */
  isLoadFailed(): boolean {
    return this.loadFailed;
  }

  /** 初始化: 启动引擎(一次) + 创建账号 0 客户端 + 启动轮询。
   *  失败不抛异常, 仅置 loadFailed=true, 上层据 isLoadFailed() 判断。 */
  init(): void {
    try {
      // R61 (P2-2): init 复位 ready 沿 — 温重启 (Ability 销毁进程存活) 后旧 connReady
      // 残留 true 会让新客户端首次 ready 不触发 onReconnected → 依赖它的断线补拉
      // (Dialogs.reconnectCb/History.reconnectCb/EntryAbility) 静默跳过一轮
      this.connReady = false;
      if (!this.engineStarted) {
        // 日志级别随门控 (R30 FIX-W6): 调试版=4 网络细节 (含请求序列化内容, Td.cpp:288
        // VLOG(td_requests) 消息文本可入日志) 落盘供 hdc 拉取诊断; 发布版=1 仅错误 (无消息内容)。
        // 门控开关 AppConfig.debugEnabled (发布前置 false, 与 apiId/apiHash 同纪律 H12)。
        const logLevel: number = AppConfig.getInstance().debugEnabled ? 4 : 1;
        tdlib.execute('{"@type":"setLogVerbosityLevel","new_verbosity_level":' + logLevel + '}');
        this.pollTimer = setInterval(() => { this.poll(); }, 50);
        // P1 修复 (20-entry-lifecycle.md:118 / 45-tdlib-upgrade.md:90): 温重启 (Ability 销毁但进程
        // 存活, EntryAbility onDestroy→destroy()) 后 native 事件收集线程已终止, 而 destroy 已
        // close+清空 accounts — 下方 createAccount(0) 全新创建客户端 → createClientId →
        // native ensure_thread 重启事件线程, 无"poll 永久收不到事件"死寂风险。
        // 兜底 (防御性): 若 accounts 仍非空 (destroy 未清空的异常路径), 临时创建+关闭一个
        // 空客户端 (不 setParams 不碰数据库) 触发线程重启; 若未来 native 提供显式
        // start/restart 接口可替换本技巧 (调用点唯一, 便于替换)。
        if (this.accounts.size > 0) {
          try {
            const tmpCid: number = tdlib.createClientId() as number;
            if (tmpCid > 0) {
              // close 空客户端即弃用 (TDLibClient.close 同语义, 见 TDLibClient.ets:529)
              tdlib.send(tmpCid, '{"@type":"close"}');
            }
          } catch (e) {
            L.warn('重启 native 事件线程失败: %{public}s', JSON.stringify(e));
          }
        }
        this.engineStarted = true;
      }
      this.createAccount(0);
      // clientId→client 反查表重建 (destroy 已清空; 温重启后 createAccount 命中已有客户端
      // 不会重填, 须在此统一补齐 — 见 clientByCid 字段注释)
      this.clientByCid.clear();
      this.accounts.forEach((c: TDLibClient) => {
        if (c.clientId > 0) this.clientByCid.set(c.clientId, c);
      });
      // R54 F25 (R48 B02 §3.3 建议): updateEmojiChatThemes 特判移出 routeEvent → 内部 onUpdate
      // 过滤器 (V168 下沉 EmojiThemeCache.ensureSubscribed; 同 updateDiceEmojis/updateStakeDiceState 先例)。
      // init 即挂载: 该事件无主动拉取 RPC 兜底, 懒订阅 (首用才挂) 会漏掉 start_up/首次拉取后
      // 的首推 → 主题面板打开时列表恒空 (见 EmojiThemeCache.applyEmojiChatThemes 注释)
      EmojiThemeCache.getInstance().ensureSubscribed();
      const c0 = this.accounts.get(0);
      if (c0 && c0.loadFailed) {
        this.loadFailed = true;
        L.error('TDLib init 失败 (libtdlib.so/libtdjson.so 加载或运行异常)');
      }
    } catch (e) {
      this.loadFailed = true;
      L.error('TDLib init 失败: %{public}s', JSON.stringify(e));
    }
  }

  /** 销毁: 停止轮询 + close 全部账号客户端 + 停 native 事件线程 (stop 内部 join, ≤0.5s)。
   *  P2-3 (04-napi-cpp.md:78): 关闭客户端 — td_json_client.h:34 要求应用终止前
   *  close 所有客户端保证数据一致性 (TDLib 客户端线程异步处理 close: 回滚未落盘数据/关库);
   *  close 后清空 accounts/快照, 温重启 (Ability 销毁进程存活) init→createAccount/restoreAll
   *  全新重建, 不残留已 close 的死客户端。 */
  destroy(): void {
    if (this.pollTimer >= 0) {
      clearInterval(this.pollTimer);
      this.pollTimer = -1;
    }
    // P1 配套: 反查表随轮询一并失效 (温重启后 init 重建; 见 clientByCid 字段注释)
    this.clientByCid.clear();
    // P2-3: 逐账号 close (含清 pending, 见 TDLibClient.close — 在途请求立即 reject 防拖 15s 超时)
    this.accounts.forEach((c: TDLibClient) => {
      c.close();
    });
    this.accounts.clear();
    this.accountSnapshots.clear();
    this.engineStarted = false;
    // R61 (P2-2): destroy 复位 ready 沿 (与 init 复位配套, 防温重启残留)
    this.connReady = false;
    try {
      tdlib.stop();
    } catch (e) {
      // native stop 失败忽略
    }
  }

  /** 注册 update 事件监听 */
  onUpdate(callback: TDUpdateCallback): void {
    this.updateCallbacks.add(callback);
  }

  removeUpdateListener(callback: TDUpdateCallback): void {
    this.updateCallbacks.delete(callback);
  }

  // R16 整理 (FIX-P4-3a): onStoryUpdate/removeStoryUpdateListener 故事专用通道已删除 —
  // 全仓零调用方 (P2-REG34-3, R13~R15 回归复核), StoriesStore 走全量 onUpdate 自行过滤。
  // 原实现: storyUpdateCallbacks 集合 + routeEvent 按 updateChatActiveStories/updateStory/
  // updateStoryDeleted/updateStoryPostFailed 过滤转发 (R12 域34)。

  // R49 F65 (B02-2): onGroupCallUpdate/removeGroupCallUpdateListener 群通话专用通道已删除 —
  // 全仓零调用方 (R48 B02-2/B18#19-20 实证), GroupCallController 走全量 onUpdate 自行过滤
  // (GroupCallController.ets ensureSubscribed 自过滤 updateGroupCall/updateGroupCallParticipant/
  // updateGroupCallParticipants/updateChatVideoChat 四事件), 同 R16 FIX-P4-3a 故事通道先例。
  // 原实现: groupCallUpdateCallbacks 集合 + routeEvent 按 6 事件过滤转发 (R14 域37)。

  /** 注册授权状态变化监听。立即用当前状态+附带数据回调一次 (二维码 link 等)。 */
  onAuthState(callback: TDAuthStateCallback): void {
    this.authStateCallbacks.add(callback);
    const client = this.active();
    callback(this.getAuthState(), client ? client.lastAuthData : undefined);
  }

  removeAuthStateListener(callback: TDAuthStateCallback): void {
    this.authStateCallbacks.delete(callback);
  }

  /** F64 (B02-1): 注册待同意服务条款监听 (updateTermsOfService 载荷; undefined=无待同意条款)。
   *  注册时立即用当前待同意条款回调一次 (登录页挂载时取回, 同 onAuthState 范式)。 */
  onTermsOfService(callback: (terms: Record<string, Object> | undefined) => void): void {
    this.termsOfServiceCallbacks.add(callback);
    const client = this.active();
    callback(client ? client.lastTermsData : undefined);
  }

  removeTermsOfServiceListener(callback: (terms: Record<string, Object> | undefined) => void): void {
    this.termsOfServiceCallbacks.delete(callback);
  }

  /** F64: 当前待同意条款载荷 (updateTermsOfService 事件原文; undefined=无) */
  getPendingTerms(): Record<string, Object> | undefined {
    const c = this.active();
    return c ? c.lastTermsData : undefined;
  }

  /** 注册连接状态变化监听 (登录页显示"正在连接…/检查代理") */
  onConnectionState(callback: (state: string) => void): void {
    this.connectionCallbacks.add(callback);
    callback(this.getConnectionState());
  }

  removeConnectionListener(callback: (state: string) => void): void {
    this.connectionCallbacks.delete(callback);
  }

  /** 注册断线恢复回调: TDLib 连接从非 ready 恢复为 ready 时触发 (数据层刷新/重试用) */
  onReconnected(callback: () => void): void {
    this.reconnectedCallbacks.add(callback);
  }

  removeReconnectedListener(callback: () => void): void {
    this.reconnectedCallbacks.delete(callback);
  }

  getConnectionState(): string {
    const c = this.active();
    return c ? c.connectionState : 'empty';
  }

  private poll(): void {
    // P2 修复 (01-tdlib-service.md:86 / 45-tdlib-upgrade.md:102 / 48-eventbus-store.md:116):
    // 单 tick 限批 — 原 while(true) 全量 drain, 事件风暴 (native 队列上限 20000 条/64MB) 时
    // 单次 poll 连续 JSON.parse+routeEvent (含数据层回调/全量 fanout) 可在 UI 线程阻塞数百 ms;
    // 限批后剩余事件留在 native 队列, 下个 50ms tick 继续取 (不丢事件, 仅摊薄到多 tick)。
    // R61 (设计文档 §5.2): 补上 8ms 时间预算 (REMAINING_GAPS #10 落实) — 超预算即让出
    // 本 tick, 剩余事件下 tick 续取 (不丢); 与限批双保险, 事件风暴下主线程每 tick 占用 ≤8ms。
    const MAX_EVENTS_PER_TICK: number = 500;
    const TICK_BUDGET_MS: number = 8;
    const tickStart: number = Date.now();
    try {
      let n: number = 0;
      while (n < MAX_EVENTS_PER_TICK) {
        const event = tdlib.receive() as string | null;
        if (event === null || event === undefined) break;
        try {
          this.routeEvent(JSON.parse(event) as Record<string, Object>);
        } catch (e) {
          // R61 (P3-1): 单事件异常不中断本 tick 剩余事件 — 事件已从 native 队列弹出
          // 无法重取, 记日志留痕 (坏事件不影响同批后续正常事件)
          L.error('poll 单事件处理异常 (事件已弹出, 无法重取): %{public}s', JSON.stringify(e));
        }
        n++;
        if (Date.now() - tickStart >= TICK_BUDGET_MS) {
          break;  // 超预算让出本 tick, 剩余下 tick 续取
        }
      }
    } catch (e) {
      // 单次轮询异常不影响后续, 但必须留痕 (否则 JSON.parse 失败/事件处理异常不可诊断)
      L.error('poll 轮询异常: %{public}s', JSON.stringify(e));
    }
    // P3-4: 队列溢出观测 (native 累计丢弃数变化时记日志 — 事件丢失是数据层
    // "重连/重拉兜底"的触发依据; 仅变化时记, 不刷屏)
    this.observeDropCount();
  }

  /** P3-4 (04-napi-cpp.md:95): 轮询 native 累计丢弃事件数并记日志。
   *  getDropCount 为新增导出, 预编译旧产物调用会抛异常 → 首次失败即关闭观测
   *  并提示重建产物 (tools_migrate/tdlib-build/build_napi_bridges.sh), 避免每 tick 刷错。 */
  private observeDropCount(): void {
    if (!this.dropCountSupported) {
      return;
    }
    try {
      const dc: number = tdlib.getDropCount() as number;
      if (dc !== this.lastDropCount) {
        this.lastDropCount = dc;
        L.warn('TDLib native 事件队列累计丢弃 %{public}d 条 (update 丢失, 数据层重连/重拉兜底依据)', dc);
      }
    } catch (e) {
      this.dropCountSupported = false;
      L.warn('getDropCount 不可用: libtdlib.so 产物过旧, 需按 build_napi_bridges.sh 重建');
    }
  }

  /**
   * FIX-46-5: 轻量更新账号后台同步快照 (O(1), 46-9 事件风暴友好)。
   *  - 对**所有**账号的业务事件调用 (含非活跃): 非活跃账号由此"更新其数据缓存
   *    但不下发 UI" —— UI 分发仍由 routeEvent 的活跃账号判断单独拦截;
   *  - 仅读取 1~3 个标量字段: updateUnreadMessageCount 是账号级未读权威推送
   *    (td_api.h tl:37893, 字段 chat_list/unread_count/unread_unmuted_count/
   *    unread_mention_count), 其余业务事件仅更新时间戳与计数, 不做全量载荷解析。
   */
  private updateAccountSnapshot(client: TDLibClient, event: Record<string, Object>): void {
    let snap = this.accountSnapshots.get(client.index);
    if (!snap) {
      snap = { lastEventAt: 0, eventCount: 0, unreadCount: -1, unreadUnmutedCount: -1, unreadMentionCount: -1 };
      this.accountSnapshots.set(client.index, snap);
    }
    snap.lastEventAt = Date.now();
    snap.eventCount++;
    const type = event['@type'] as string;
    if (type === 'updateUnreadMessageCount') {
      // 仅接受 chatListMain 列表的计数: TDLib 对 main/archive/folder* 各列表独立推送
      // (tl:10753), 不校验则快照被归档/文件夹列表计数污染 (R48 B04-01, 与 Dialogs 侧同口径)
      const cl = event['chat_list'] as Record<string, Object> | undefined;
      if (cl && (cl['@type'] as string) === 'chatListMain') {
        const uc = event['unread_count'] as number | undefined;
        if (uc !== undefined) snap.unreadCount = uc;
        const um = event['unread_unmuted_count'] as number | undefined;
        if (um !== undefined) snap.unreadUnmutedCount = um;
        const mn = event['unread_mention_count'] as number | undefined;
        if (mn !== undefined) snap.unreadMentionCount = mn;
      }
    }
  }

  /** 事件路由: 按 @client_id 找到所属账号客户端。
   *  请求响应 (@extra) 由客户端自身消费; 业务事件只分发给活跃账号的 UI 监听者。
   *  FIX-46-5: 非活跃账号的业务事件不触发任何 UI 回调 (authState/连接/重连/update),
   *  但会更新该账号的后台同步快照 (见 updateAccountSnapshot), 切号后数据层可先行读取。
   *  R53 Y07: 非活跃账号事件另补分发 Notifier.onBackgroundEvent (多账号后台扇出,
   *  isNotifyFromAll 闸门内消费), 见 updateAccountSnapshot 后的分支注释。 */
  private routeEvent(event: Record<string, Object>): void {
    const cid = event['@client_id'] as number | undefined;
    // 01-tdlib-service.md:105: 反查表 O(1) 定位, 替代原线性遍历 accounts (每事件一次遍历,
    // 账号数增长后成热点; 维护点见 clientByCid 字段注释)
    const client: TDLibClient | undefined =
      cid !== undefined ? this.clientByCid.get(cid) : undefined;
    if (!client) return;  // 未知客户端事件忽略

    const extra = event['@extra'] as number | undefined;
    if (extra !== undefined) {
      // 带 @extra 的事件分两类:
      //  ① 请求直接响应 (getChat/getChatHistory 等返回值带 @extra=seq): consume 命中 →
      //     resolve Promise 后 return, 不走业务事件链 (避免请求响应被当 update 重复处理)。
      //  ② consume 未命中 = 请求已超时后晚到的残留事件, 实为关联业务 update (如
      //     updateMessageSendSucceeded 带 @extra=原 sendMessage seq, 供 PendingOutbox 收敛)。
      //     纯 error 响应无业务价值丢弃 (旧行为: 其余 fallthrough 到下方统一业务事件处理链,
      //     已被下方 R61 白名单规则取代 — 非白名单晚到响应一律丢弃)。
      //
      // R61 (设计文档 §5.1): 晚到响应白名单 — 未命中一律先记诊断日志 (请求类型/迟到时长,
      // 经 client.lateRequestInfo 取 TDLibClient 的 recent 登记; 无登记 = 正常完成已撤销/未知
      // extra, 仍记日志防静默)。error 响应与其余非白名单对象默认丢弃 — 禁止"任意晚到响应
      // 对象 fallthrough 进 update 链" (旧行为: 离线挂起请求的连接恢复晚到响应被当 update
      // 广播, 虽按 @type 过滤降低误处理概率, 但无白名单校验, 风险被静默 catch 掩盖)。
      // 白名单仅两条发送回执: updateMessageSendSucceeded / updateMessageSendFailed —
      // 离线发送收敛 (PendingOutbox 出队) 依赖带 @extra 的晚到回执, 必须放行。
      const consumed: boolean = client.consume(extra, event);
      if (consumed) {
        return;
      }
      const lateType = event['@type'] as string;
      if (lateType !== 'updateMessageSendSucceeded' && lateType !== 'updateMessageSendFailed') {
        const lateInfo = client.lateRequestInfo(extra);
        if (lateInfo !== undefined) {
          L.warn('TDLib 晚到响应已丢弃 (账号 %{public}d): 请求=%{public}s, 迟到=%{public}dms, 事件=%{public}s',
            client.index, lateInfo.method, lateInfo.elapsedMs, lateType);
        } else {
          L.warn('TDLib 未知 @extra 残留事件已丢弃 (账号 %{public}d): %{public}s', client.index, lateType);
        }
        return;
      }
      // 白名单内 (离线发送回执): 记日志后 fallthrough 到统一业务事件处理链 (无 return)
      const lateReceipt = client.lateRequestInfo(extra);
      if (lateReceipt !== undefined) {
        L.info('TDLib 晚到发送回执放行 (账号 %{public}d): 请求=%{public}s, 迟到=%{public}dms',
          client.index, lateReceipt.method, lateReceipt.elapsedMs);
      }
    }
    const prevAuth: TDAuthState = client.authState;
    const prevAuthJson: string = client.lastAuthDataJson;
    const prevTermsJson: string = client.lastTermsDataJson;
    const prevConnState: string = client.connectionState;
    client.handleEvent(event);
    // FIX-46-5: 所有账号 (含非活跃) 事件都更新后台同步快照; 非活跃账号到此为止,
    // 不触发下方任何 UI 回调 (authState/连接/重连/updateCallbacks)
    this.updateAccountSnapshot(client, event);
    // R53 Y07 (域30-5 D5 遗留): 非活跃账号事件补分发后台消费钩子 — Notifier 扇出
    // (isNotifyFromAll 闸门) 消费 updateNewMessage/updateScopeNotificationSettings/
    // updateChatTitle/updateChat, 维护后台账号通知侧缓存并发布本地通知; UI 分发仍被
    // 下方活跃账号判断拦截 (数据层 Dialogs/History 按活跃账号, 不受影响)。开销:
    // 每后台事件一次类型比较 + 非通知事件零动作 (同 updateAccountSnapshot 事件风暴友好)
    if (client !== this.active()) {
      Notifier.getInstance().onBackgroundEvent(client.index, event);
    }
    // 只向 UI 分发活跃账号的事件 (其它账号静默运行, 切换时广播其状态)
    if (client === this.active()) {
      // 状态变化 OR 附带数据变化 (二维码 token 刷新推送同状态新 link) 都通知登录页
      if (client.authState !== prevAuth || client.lastAuthDataJson !== prevAuthJson) {
        const authData: Record<string, Object> | undefined = client.lastAuthData;
        this.authStateCallbacks.forEach((cb) => {
          try { cb(client ? client.authState : TDAuthState.None, authData); } catch (e) { /* ignore */ }
        });
      }
      // F64 (B02-1): 待同意条款变化 (updateTermsOfService 载荷或 id 变化都通知;
      // 重复推送/状态重放经 lastTermsDataJson 去重, 同 authState 判定范式)
      if (client.lastTermsDataJson !== prevTermsJson) {
        const terms: Record<string, Object> | undefined = client.lastTermsData;
        this.termsOfServiceCallbacks.forEach((cb) => {
          try { cb(terms); } catch (e) { /* ignore */ }
        });
      }
      // 连接状态回调: 仅状态变化时触发 (J34 修复 — 原实现每个事件都回调,
      // History.connCb 在"空会话+ready"时每事件触发一次完整 open(getChat+getChatHistory+
      // 最长 7.8s 退避) → 请求风暴反向加剧 TDLib 队列拥塞, 与"第3个加载不出来"互相放大)
      if (client && client.connectionState !== prevConnState) {
        this.connectionCallbacks.forEach((cb) => {
          try { cb(client ? client.connectionState : 'empty'); } catch (e) { /* ignore */ }
        });
      }
      // 断线恢复检测: 非 ready → ready 沿触发 onReconnected (数据层刷新挂起状态)
      if (client) {
        const nowReady: boolean = client.connectionState === 'ready';
        if (nowReady && !this.connReady) {
          this.reconnectedCallbacks.forEach((cb) => {
            try { cb(); } catch (e) { /* 忽略单个监听者异常 */ }
          });
        }
        this.connReady = nowReady;
      }
      this.updateCallbacks.forEach((cb) => {
        try { cb(event); } catch (e) { /* 忽略单个监听者异常 */ }
      });
      // R16 整理 (FIX-P4-3a) / R49 F65 (B02-2) / R54 F25 (R48 B02 §3.3): 故事/群通话专用
      // 过滤转发通道已删 (全仓零调用方), updateEmojiChatThemes/updateChatTheme/
      // updateScopeNotificationSettings 特判已移出本方法 — 各归属方自订阅公开 onUpdate 通道
      // (EmojiThemeCache/ChatThemeStore/Notifier, 内部过滤器)。本事件仍随 updateCallbacks
      // 全量广播, 其余监听方按 @type 忽略, 无重复消费。
    }
  }

  /** 发送请求并等待响应 (@extra 关联, 委托活跃账号客户端)。默认 15 秒无响应视为超时
   *  R53 P3 直发清单登记 (Y02 收敛复核基线, 完整清单见 docs/audit/r53/fix/status-P3A.md):
   *  features 直发 send() 62 处/38 文件 — getInstance().send 56 + 换行 2 + 别名 (svc/tdl/ts) 4。
   *  R54 F14 复核 (status-F14.md): Y02a (settings+dialogs) / Y02b (history+其余) 已全部落盘,
   *  features/settings + features/dialogs 直发已清零; 剩余直发仅零星历史遗留, 清单以
   *  status-Y02a.md / status-Y02b.md 为准。
   *  R54 F15 复核 (status-F15.md): features/history + features/mainwindow + features/search
   *  三模块全形态扫描 (getInstance().send / .send(' / 换行续调 / svc|tdl|ts 别名 / execute)
   *  零直发残留 — 全部经本类类型化封装或 commons/core 数据层 (History 等) 调用。
   *  新代码约定: 优先复用本类类型化封装; 确需直发须在调用处注释理由 (防 schema 字段漂移)。 */
  send(method: string, params: Record<string, Object | null>, timeoutMs: number = 15000): Promise<Record<string, Object>> {
    const client = this.active();
    if (!client) {
      return Promise.reject({ code: -1, message: rs('td_not_loaded', 'TDLib 未加载') } as TDError);
    }
    return client.send(method, params, timeoutMs);
  }

  /** 同步执行 (setLogVerbosityLevel 等) */
  execute(json: string): string | null {
    return tdlib.execute(json) as string | null;
  }

  /** R53 Y02b: 手动重连 (setNetworkType, td_api.tl:15601 — 官方语义即强制重开全部网络连接;
   *  networkTypeOther 为桌面默认类型, 不改变类型判断)。TGChatConnBar.manualReconnect 消费,
   *  原直发 send 自拼 type 载荷收敛。不用 send('close'): close 后客户端进 Closed, 全仓无重建
   *  逻辑 → 假死。 */
  async setNetworkTypeOther(): Promise<Record<string, Object>> {
    const type: Record<string, Object> = { '@type': 'networkTypeOther' };
    return await this.send('setNetworkType', { 'type': type });
  }

  // ==================== 初始化参数 (登录前必须) ====================

  /** 设置 TDLib 参数 + 数据库目录 (委托活跃账号客户端)。
   *  对照 td_api.tl: setTdlibParameters。
   *  H8: database_encryption_key 加密本地数据库 (密钥由 AppConfig 首次启动生成);
   *      旧版未加密库由客户端在连接 ready 后自动迁移 (setDatabaseEncryptionKey)。
   *  database_directory 由调用方传入 (通常是 ${ctx.filesDir}/tdlib/acct_<n>)。 */
  async setup(databaseDirectory: string): Promise<void> {
    const client = this.active();
    // R61 (P3-4): 无活跃客户端不再静默 return — 调用方 (restoreAll/addAccount 链) 会
    // 误认为 setup 成功继续, 错误被吞; 改为抛错留痕, 调用方 catch 后按失败处理
    if (!client) {
      L.error('TDLib setup: 无活跃客户端 (引擎未启动/创建失败), 拒绝静默跳过');
      throw new Error(rs('td_not_loaded', 'TDLib 未加载'));
    }
    if (client.setuped) return;
    await client.setParams(databaseDirectory, AppConfig.getInstance().dbEncryptionKey);
  }

  /** R49 F57: 把当前 UI 语言同步到 TDLib 语言包 (所有已创建账号)。
   *  语言切换处 (LanguageSelectPanel.select) 调用; 各客户端另在连接就绪时自应用。 */
  applyLanguagePack(): void {
    this.accounts.forEach((c: TDLibClient) => {
      c.applyLanguagePack();
    });
  }

  /** 一次性迁移: 多账号引入前的数据目录 ${filesDir}/tdlib → 账号 0 目录 tdlib/acct_0。
   *  仅当 acct_0 不存在且旧目录有数据时执行, 保证已登录用户不丢会话。 */
  async migrateLegacyData(): Promise<void> {
    try {
      // R33 FIX-W1: getContext() → AppContext (EntryAbility 注入; 异常由 catch 跳过迁移)
      const ctx = AppContext.get();
      const base = ctx.filesDir + '/tdlib';
      const acct0 = base + '/acct_0';
      if (pathExists(acct0)) return;
      if (!pathExists(base)) return;
      // 旧目录只有 acct_* 子目录时无需迁移
      // 官方语义 (@kit.CoreFileKit fileIo): listFileSync 同步列目录项; mkdirSync 同步建目录 (已存在报错, 调用方先判 pathExists);
      // 下方 renameSync 跨卷 (EXDEV) 会失败, 故有复制+删除兜底
      const names = fs.listFileSync(base);
      if (names.length === 0) return;
      fs.mkdirSync(acct0);
      for (const n of names) {
        if (n.startsWith('acct_')) continue;
        const src = base + '/' + n;
        const dst = acct0 + '/' + n;
        try {
          fs.renameSync(src, dst);
        } catch (e) {
          // rename 失败(跨卷等)则复制+删除
          try {
            await copyDirRecursive(src, dst);
            await removeDirRecursive(src);
          } catch (e2) {
            L.warn('迁移 %{public}s 失败: %{public}s', n, JSON.stringify(e2));
          }
        }
      }
      L.info('数据目录已迁移到账号 0: %{public}s', acct0);
    } catch (e) {
      // 迁移失败不阻塞启动 (用户重新登录即可)
      L.warn('数据目录迁移跳过: %{public}s', JSON.stringify(e));
    }
  }

  // ==================== 代理 (可在 setup 前调用) ====================

  /** 配置代理。对照 td_api.tl: addProxy { enable:true } 即激活, 无需再 enableProxy。
   *  proxyType: 'SOCKS5' | 'MTProto' | 'HTTP'。
   *  proxyEnabled=false 时调用 disableProxy 关闭代理。 */
  /** V163: 委托 TDLibProxy 域类 (代理接口移入 network/TDLibProxy.ets) */
  async setProxy(cfg: TDProxyConfig): Promise<void> {
    return this.proxyOps.setProxy(cfg);
  }

  /** 编辑既有代理 (editProxy, 按 id 原地更新, 需 proxy_id; 由 getProxies 反查)。
   *  V163: 委托 TDLibProxy 域类 */
  async editProxy(proxyId: number, cfg: TDProxyConfig): Promise<void> {
    return this.proxyOps.editProxy(proxyId, cfg);
  }

  // ==================== 登录流程 (对应 LoginActivity) ====================

  /** V165: 启动时把 UI 面板持久化的代理状态同步回 TDLib (实现/关键事实注释见
   *  TDLibProxy.restoreProxy, 本方法仅委托)。必须在 setup() 之后调用
   *  (EntryAbility 恢复链 restoreAll → restoreProxy)。 */

  async restoreProxy(): Promise<void> {
    return this.proxyOps.restoreProxy();
  }

  /**
   * 登录链路请求: 超时且未授权就绪时, 诊断代理后重试一次。
   *  (代理诊断组 getActiveProxyId/pingProxyOnce/tryAutoEnableProxy/probeHost 已下沉
   *  TDLibProxy.ets — R53 Y10, 此处经 proxyOps 调用)
   * 场景 A: TDLib 有活动代理但不可达 (代理软件未开/电脑关机) → 停用代理直连重试。
   * 场景 B: 直连超时 (国内被墙) 且面板有代理 → 自动启用可达的代理后重试。
   * 场景 C: 无代理且面板无代理 → 原样重试一次 (瞬时网络抖动), 仍失败由登录页提示。
   * 登录成功后 (Ready) 不再触发, 避免影响用户正常代理使用。
   */
  private async sendWithDirectFallback(method: string, params: Record<string, Object>, timeoutMs: number = 15000): Promise<Record<string, Object>> {
    try {
      return await this.send(method, params, timeoutMs);
    } catch (e) {
      const err = e as TDError;
      // FIX-42a-6c: 超时判定改按错误码 (TD_TIMEOUT_CODE) — 原"消息含'超时'"判定随消息资源化失效
      // (TDLibClient 超时消息已改 rs 解析, en_US 无"超时"字样, 文本不可作判定依据)
      const isTimeout: boolean = err !== null && err !== undefined && err.code === TD_TIMEOUT_CODE;
      if (isTimeout && this.getAuthState() !== TDAuthState.Ready) {
        const activeId: number = await this.proxyOps.getActiveProxyId();
        if (activeId > 0) {
          // 有活动代理: 先探测, 不可达才停用 (避免把可用代理也拆了)
          const rtt: number = await this.proxyOps.pingProxyOnce(activeId);
          if (rtt < 0) {
            L.warn('%{public}s 超时, 活动代理不可达, 停用代理直连重试', method);
            try { await this.send('disableProxy', {}); } catch (e2) { /* ignore */ }
            return await this.send(method, params, timeoutMs);
          }
          L.warn('%{public}s 超时, 活动代理可达 (rtt=%{public}s), 原样重试', method, String(rtt));
          return await this.send(method, params, timeoutMs);
        }
        // 直连超时: 尝试启用面板代理
        const activated: boolean = await this.proxyOps.tryAutoEnableProxy();
        L.warn('%{public}s 超时, %{public}s后重试', method, activated ? '已自动启用代理' : '保持直连');
        return await this.send(method, params, timeoutMs);
      }
      // arkts-limited-throw: 不抛任意类型, 以 reject 透传
      return Promise.reject<Record<string, Object>>(e as Object);
    }
  }

  /** V163: 委托 TDLibProxy 域类 */
  async getProxies(): Promise<Record<string, Object>> {
    return await this.send('getProxies', {});
  }

  /** 删除代理 (removeProxy, 按 proxy_id 删除代理条目) */
  async removeProxy(proxyId: number): Promise<void> {
    await this.send('removeProxy', { 'proxy_id': proxyId });
  }

  /** 禁用代理 (disableProxy, 走直连; 不删除代理条目, 仅停用) */
  async disableProxy(): Promise<void> {
    await this.send('disableProxy', {});
  }

  /** 提交手机号请求验证码 (超时自动停用代理直连重试) */
  async sendPhoneNumber(phone: string): Promise<void> {
    const settings: Record<string, Object> = {};
    await this.sendWithDirectFallback('setAuthenticationPhoneNumber', { 'phone_number': phone, 'settings': settings });
  }

  /** 提交验证码 (超时自动停用代理直连重试) */
  async sendCode(code: string): Promise<void> {
    await this.sendWithDirectFallback('checkAuthenticationCode', { 'code': code });
  }

  /** 重发验证码 (resendAuthenticationCode, td_api.tl:17150, TDLib 1.8.66+; 仅 WaitCode 态可调,
   *  服务端按 code_info.next_code_type 发送新验证码并刷新 code_info)。tdesktop ConfirmPhoneBox
   *  "重新发送" 同款; 旧版 TDLib 无此方法时由 sendWithDirectFallback 兜底失败, 调用方 toast 提示。
   *  ⚠️ 服务端限频: 距上次发送不足 60s 时返回 400 FLOOD_WAIT, 调用方应据此禁用按钮倒计时。 */
  async resendAuthenticationCode(): Promise<void> {
    await this.sendWithDirectFallback('resendAuthenticationCode', {});
  }

  /** 两步验证密码 (超时自动停用代理直连重试) */
  async sendPassword(password: string): Promise<void> {
    await this.sendWithDirectFallback('checkAuthenticationPassword', { 'password': password });
  }

  /**
   * 请求二维码登录 (本机作为新设备, 显示二维码等待另一台设备扫描确认)。
   * 成功后 TDLib 会推 authorizationStateWaitOtherDeviceConfirmation { link }。
   * 对照 td_api.tl: requestQrCodeAuthentication。
   * ⚠️ 超时必须放大: 该请求的响应要等 TDLib 内部 auth_exportLoginToken 网络请求
   * 完成才返回, 内部重试退避可达 60s (AuthManager::send_export_login_token_query),
   * 固定 15s 超时会误报失败 (表现: 网络明明可用却提示"二维码登录不可用")。 */
  async requestQrCode(): Promise<void> {
    await this.sendWithDirectFallback('requestQrCodeAuthentication', { 'other_user_ids': [] }, 90000);
  }

  /**
   * X05 (18-perception P1-1): 确认其他设备的扫码登录 (桌面端 tg://login?token= 二维码 →
   * 已登录本机确认, 另一设备据 Session 完成登录)。
   * 返回创建的会话 (td_api 语义: "Confirms QR code authentication on another device.
   * Returns created session on success", td_api.tl:11290 `confirmQrCodeAuthentication link:string = Session`)。
   * ⚠️ 字段名必须为 link (非 qr_code): TDLib JSON 反序列化按 extract_field("link") 取参
   * (tl_json_converter.cpp:132), 未知字段被忽略且必填字段缺失即反序列化失败 → 确认必然报错。
   * ⚠️ 仅 Ready 态可确认 (其余状态 TDLib 报错, 调用方已预检); 本机为请求确认方,
   * 响应为本地数据库操作无网络往返, 5s 短超时即可 (sendWithDirectFallback 兜底)。
   */
  async confirmQrCodeAuthentication(link: string): Promise<Record<string, Object>> {
    return await this.sendWithDirectFallback('confirmQrCodeAuthentication', { 'link': link }, 5000);
  }

  /** 注册新用户 (对应 auth.signUp, 超时自动停用代理直连重试) */
  async signUp(firstName: string, lastName: string): Promise<void> {
    await this.sendWithDirectFallback('registerUser', { 'first_name': firstName, 'last_name': lastName });
  }

  /** F64 (B02-1): 同意服务条款 (acceptTermsOfService, td_api.tl:15944)。
   *  updateTermsOfService 事件推送后须调用本方法 (同意) 或 deleteAccount (拒绝,
   *  reason="Decline ToS update", 官方文档 td_api.tl:10863) 作出回应;
   *  terms_of_service_id 取自事件载荷同名字段。 */
  async acceptTermsOfService(termsOfServiceId: string): Promise<void> {
    await this.authOps.acceptTermsOfService(termsOfServiceId);
  }
  async logout(): Promise<void> {
    const client = this.active();
    if (!client) return;
    try {
      await this.send('logOut', {});
      L.info('logOut 已发送 (账号 %{public}d 授权将清空)', client.index);
      // 登出成功后 TDLib 进入 authorizationStateClosed, 同客户端无法再登录;
      // 复用 clearAccountData 重建 (close → 删库 → create → setParams → WaitPhoneNumber)
      await this.clearAccountData(client.index);
    } catch (e) {
      L.warn('logOut 失败, 回退删库: %{public}s', JSON.stringify(e));
      await this.clearAccountData(client.index);
    }
  }

  /** 清除指定账号的本地数据 (授权 + 会话缓存 + 文件), 回到全新登录页。
   *  用于: 登出失败回退 / 设置页"清除本地数据"。 */
  async clearAccountData(index: number): Promise<void> {
    try {
      const client = this.accounts.get(index);
      if (!client) return;
      // R27-REG-L6: 登出/清除本地数据即放弃该账号 → 清其待发送队列 (TDLib 库已删,
      // 残留 payload 会在重新登录后误重放, 与 tdesktop 登出丢弃未发出消息语义一致)
      PendingOutbox.getInstance().clear(index);
      // R53 Y04: 同因清该账号 46-5 未读快照 — 登出后账号重进 WaitPhoneNumber, 旧 unreadCount
      // 残留会经 MainWindow refreshMultiAccountUnread 的 getAccountSnapshots 累加进 dock 徽标
      // (非活跃槽位陈旧计数; 重新登录后业务事件自愈)
      this.accountSnapshots.delete(index);
      // 注意: 不能用 this.send('close') — 它路由到当前活跃账号的客户端,
      // 移除次要账号会把正在使用的账号关掉 (全仓无重建逻辑 → 假死)。
      // 下方直接对目标客户端 close(): 先 resolve 其全部 pending 请求 (错误结果),
      // 避免残留请求继续挂满 15s 超时, 再发 close。
      if (client.clientId > 0) {
        try {
          client.close();
        } catch (e) { /* ignore */ }
      }
      // R33 FIX-W1: getContext() → AppContext (EntryAbility 注入; 异常由 catch 记录并继续)
      const ctx = AppContext.get();
      const dir = ctx.filesDir + '/tdlib/acct_' + index;
      try {
        await removeDirRecursive(dir);
        L.info('已删除账号 %{public}d 数据目录: %{public}s', index, dir);
      } catch (e) {
        L.warn('删除数据目录失败(可能不存在): %{public}s', JSON.stringify(e));
      }
      // 重建该账号客户端 → 进入 WaitPhoneNumber (全新登录)
      client.create();
      // 反查表维护点 (clientId 已变, 覆盖旧映射)
      if (client.clientId > 0) this.clientByCid.set(client.clientId, client);
      if (!client.loadFailed) {
        await client.setParams(dir, AppConfig.getInstance().dbEncryptionKey);
        this.authStateCallbacks.forEach((cb) => {
          try { cb(client.authState); } catch (e) { /* ignore */ }
        });
      }
    } catch (e) {
      L.error('clearAccountData 异常: %{public}s', JSON.stringify(e));
    }
  }

  /** 清除活跃账号本地数据 (兼容旧调用, 见 clearAccountData) */
  async clearLocalData(): Promise<void> {
    await this.clearAccountData(this.activeIndex);
  }

  /**
   * 删除当前账号 (deleteAccount, td_api.tl:15476; reason + password, 返回 Ok)。
   * - reason: 删除原因, 可为空串; 拒绝新 ToS 场景官方要求传 "Decline ToS update" (tl:10862);
   * - password: 两步验证密码, 未开启 2FA 时传空串 (AuthManager.cpp:963 password.empty 分支);
   * - 成功后 TDLib 销毁授权密钥并进入 Closed (AuthManager::on_delete_account_result →
   *   destroy_auth_keys, 与 logOut 同路径); 本地清理由调用方参照登出链
   *   (Session.logout → unregister) 完成。 */
  async deleteAccount(reason: string, password: string): Promise<void> {
    await this.msgOps.deleteAccount(reason, password);
  }
  async getMe(): Promise<Record<string, Object>> {
    return await this.send('getMe', {});
  }

  /** 获取用户信息 (含 profile_photo, 供头像下载) */
  async getUser(userId: number): Promise<Record<string, Object>> {
    return await this.send('getUser', { 'user_id': userId });
  }

  // ==================== Premium 域: emoji 状态 (域33 33-7, R13; V166 下沉 TDLibSticker.ets) ====================

  /** 设置/清除自己的状态表情 (setEmojiStatus, td_api.h:60396; 载荷构造/踩坑注释见
   *  TDLibSticker.setEmojiStatus)。V166: 委托 TDLibSticker 域类 */
  async setEmojiStatus(customEmojiId: string, expirationDate: number = 0): Promise<void> {
    return this.stickerOps.setEmojiStatus(customEmojiId, expirationDate);
  }

  /** 默认状态表情列表 (getDefaultEmojiStatuses, td_api.h:49189; 返回形态注释见 TDLibSticker)。
   *  V166: 委托 TDLibSticker 域类 */
  async getDefaultEmojiStatuses(): Promise<string[]> {
    return this.stickerOps.getDefaultEmojiStatuses();
  }

  /** 最近使用的状态表情列表 (getRecentEmojiStatuses, td_api.h:52081; R33 回归修正注释见
   *  TDLibSticker)。V166: 委托 TDLibSticker 域类 */
  async getRecentEmojiStatuses(): Promise<string[]> {
    return this.stickerOps.getRecentEmojiStatuses();
  }

  /** V191: 用户头像照片列表 (getUserProfilePhotos, tl:14390; 视频头像取 small_animation) */
  async getUserProfilePhotos(userId: number, offset: number = 0, limit: number = 1): Promise<Record<string, Object>> {
    return await this.fileOps.getUserProfilePhotos(userId, offset, limit);
  }
  async getFullUser(userId: number): Promise<Record<string, Object>> {
    return await this.send('getUserFullInfo', { 'user_id': userId });
  }

  /** 获取联系人列表 (getContacts, td_api.tl:14319; 无参数, 返回全部联系人 user_ids[],
   *   td_api.h 核对 class getContacts final : public Function 无字段) */
  async getContacts(): Promise<Record<string, Object>> {
    return await this.send('getContacts', {});
  }

  /** 按用户名搜索公开会话 (searchPublicChat, 添加好友用) */
  async searchPublicChat(username: string): Promise<Record<string, Object>> {
    return await this.send('searchPublicChat', { 'username': username });
  }

  /** R53 Y02b: 手机号反查用户 (searchUserByPhoneNumber, td_api.tl:14379; phone_number 数字串,
   *  only_local=false 允许走网络反查)。查无此人 TDLib 返回 404 error → Promise reject。
   *  TGEntityActions.lookupPhoneUser 消费, 原直发 send 收敛 (超时 5s 保持调用点原语义)。 */
  async searchUserByPhoneNumber(phoneNumber: string, onlyLocal: boolean = false,
    timeoutMs: number = 5000): Promise<Record<string, Object>> {
    return await this.authOps.searchUserByPhoneNumber(phoneNumber, onlyLocal, timeoutMs);
  }
  async getBankCardInfo(cardNumber: string): Promise<Record<string, Object>> {
    return await this.authOps.getBankCardInfo(cardNumber);
  }
  async addContact(userId: number, firstName: string, lastName: string,
    phoneNumber: string = '', sharePhoneNumber: boolean = false): Promise<void> {
    const contact: Record<string, Object> = {
      '@type': 'importedContact',
      'phone_number': phoneNumber,
      'first_name': firstName,
      'last_name': lastName,
    };
    await this.send('addContact', {
      'user_id': userId,
      'contact': contact,
      'share_phone_number': sharePhoneNumber,
    });
  }

  /** 按手机号添加联系人 (importContacts, tl:14316; 参数类型为 importedContact (tl:7280), 非 contact) */
  async importContact(phoneNumber: string, firstName: string, lastName: string): Promise<Record<string, Object>> {
    const contact: Record<string, Object> = {
      '@type': 'importedContact',
      'phone_number': phoneNumber,
      'first_name': firstName,
      'last_name': lastName,
    };
    return await this.send('importContacts', { 'contacts': [contact] });
  }
  /** V167: 委托 TDLibChatOps 域类 (network/TDLibChatOps.ets) — 拉黑/取消拉黑用户 (27-1 收尾: TDLib 无 toggleChatIsBlocked/setMessageSenderBlocked 方法名, */
  async toggleChatIsBlocked(chatId: number, isBlocked: boolean): Promise<Record<string, Object>> {
    return this.chatOps.toggleChatIsBlocked(chatId, isBlocked);
  }


  /** V131: 删除联系人 (removeContacts) */
  async removeContacts(userIds: number[]): Promise<Record<string, Object>> {
    return await this.send('removeContacts', { 'user_ids': userIds });
  }

  /** 设置用户备注 (setUserNote, td_api.h:61888 / td_api.tl:14350)。
   *  载荷核对: note 为 formattedText (与 bio 同型, tl:2450 取 .text), entities 数组置空;
   *  空串 → note=null 清除备注 (PC "删除备注" 语义)。返回 ok。
   *  长度上限由服务端选项 user_note_text_length_max 决定 (getUserNoteLengthLimit, 默认 128,
   *  td/td/telegram/OptionManager.cpp:204), UI 层截断。 */
  async setUserNote(userId: number, note: string): Promise<void> {
    const noteObj: Record<string, Object> | null = note.length === 0 ? null : {
      '@type': 'formattedText',
      'text': note,
      'entities': [],
    };
    await this.send('setUserNote', { 'user_id': userId, 'note': noteObj });
  }
  /** V167: 委托 TDLibChatOps 域类 (network/TDLibChatOps.ets) — R31-21-5: 移除会话操作条 (removeChatActionBar, td_api.tl:15481-15482)。 */
  async removeChatActionBar(chatId: number): Promise<Record<string, Object>> {
    return this.chatOps.removeChatActionBar(chatId);
  }


  /** R31-21-5: 向互相关注联系人共享本人手机号 (sharePhoneNumber, td_api.tl:14381-14383)。
   *  官方注释 "Supposed to be called when the user clicks on chatActionBarSharePhoneNumber" —
   *  仅 chatActionBarSharePhoneNumber 状态条按钮调用; 对方必须是互相关注联系人
   *  (tl:14383 "The user must be a mutual contact"), 非互相关注会返回 400。返回 ok。 */
  async sharePhoneNumber(userId: number): Promise<Record<string, Object>> {
    return await this.authOps.sharePhoneNumber(userId);
  }
  async getUserNote(userId: number): Promise<string> {
    const full = await this.getFullUser(userId);
    const noteObj = full['note'] as Record<string, Object> | undefined;
    return noteObj ? (noteObj['text'] as string ?? '') : '';
  }

  /** 用户备注长度上限 (getOption("user_note_text_length_max") tl:15453 → optionValueInteger.value;
   *  读取失败回退 TDLib 默认 128, td/td/telegram/OptionManager.cpp:204) */
  async getUserNoteLengthLimit(): Promise<number> {
    try {
      const opt = await this.send('getOption', { 'name': 'user_note_text_length_max' });
      const val = opt['value'] as Record<string, Object> | undefined;
      if (val !== undefined && val !== null && (val['@type'] as string) === 'optionValueInteger') {
        const n = Number(val['value']);
        if (Number.isFinite(n) && n > 0) {
          return n;
        }
      }
    } catch (e) {
      // getOption 失败: 回退默认上限
    }
    return 128;
  }
  /** 共同群组列表 (getGroupsInCommon, tl:11678 → Chats; 分页 offset_chat_id=上批末位
   *  chat_id, 返回 chat_ids + total_count)。R61 收敛: UserProfilePanel 原 send 直调
   *  (用户资料域直发) 改走本类型化封装, 载荷字段不再散落在 UI 层。 */
  async getGroupsInCommon(userId: number, offsetChatId: number, limit: number): Promise<Record<string, Object>> {
    return await this.send('getGroupsInCommon', {
      'user_id': userId,
      'offset_chat_id': offsetChatId,
      'limit': limit,
    });
  }
  /** V167: 委托 TDLibChatOps 域类 (network/TDLibChatOps.ets) — 设置群组/频道头像 (setChatPhoto) */
  async setChatPhoto(chatId: number, filePath: string): Promise<void> {
    return this.chatOps.setChatPhoto(chatId, filePath);
  }
  /** V167: 委托 TDLibChatOps 域类 (network/TDLibChatOps.ets) — 修改群组/频道名称 (setChatTitle) */
  async setChatTitle(chatId: number, title: string): Promise<void> {
    return this.chatOps.setChatTitle(chatId, title);
  }
  /** V167: 委托 TDLibChatOps 域类 (network/TDLibChatOps.ets) — 修改群组/频道描述 (setChatDescription) */
  async setChatDescription(chatId: number, description: string): Promise<void> {
    return this.chatOps.setChatDescription(chatId, description);
  }
  /** V167: 委托 TDLibChatOps 域类 (network/TDLibChatOps.ets) — 设置会话聊天背景 (setChatBackground, tl:13272/8370/8350)。 */
  async setChatBackground(chatId: number, filePath: string, isBlurred: boolean = false,
    isMoving: boolean = false, darkDim: number = 0): Promise<void> {
    return this.chatOps.setChatBackground(chatId, filePath, isBlurred, isMoving, darkDim);
  }
  /** V167: 委托 TDLibChatOps 域类 (network/TDLibChatOps.ets) — 设置会话聊天 emoji 主题 (setChatTheme, tl:13286; 仅私聊/密聊支持, tl:13285 批注)。 */
  async setChatTheme(chatId: number, themeName: string): Promise<void> {
    return this.chatOps.setChatTheme(chatId, themeName);
  }


  // ==================== 聊天 emoji 主题列表 (FIX-K7; V168 下沉 EmojiThemeCache) ====================

  /** 当前 emoji 聊天主题名列表 — V168 委托 EmojiThemeCache (同步返回缓存; 空=尚未收到 updateEmojiChatThemes) */
  getEmojiChatThemes(): string[] {
    return EmojiThemeCache.getInstance().getEmojiChatThemes();
  }

  /** 订阅 emoji 聊天主题列表变化 — V168 委托 EmojiThemeCache (updateEmojiChatThemes 事件到达时通知; 回调内勿做重活) */
  onEmojiChatThemesChange(cb: (list: string[]) => void): void {
    EmojiThemeCache.getInstance().onEmojiChatThemesChange(cb);
  }

  removeEmojiChatThemesChangeListener(cb: (list: string[]) => void): void {
    EmojiThemeCache.getInstance().removeEmojiChatThemesChangeListener(cb);
  }

  /** 修改计划消息发送时间 (editMessageSchedulingState, tl:12248)
   *  域5 #37: 计划消息改期 的 TDLib 侧支持; sendDate 为未来时间戳(秒)
   *  scheduling_state 类型必须为 messageSchedulingStateSendAtDate (tl:5821 send_date/repeat_period),
   *  旧 '@type:messageSendScheduled' 在 TDLib 1.8.66 schema 中不存在 → 解析失败必报错;
   *  repeat_period=0 表示不重复; 传 null 即立即发送 (见 sendScheduledMessages, 官方建议) */
  async editMessageSchedulingState(chatId: number, messageId: number, sendDate: number): Promise<void> {
    await this.msgOps.editMessageSchedulingState(chatId, messageId, sendDate);
  }
  async setName(firstName: string, lastName: string): Promise<void> {
    await this.send('setName', { 'first_name': firstName, 'last_name': lastName });
  }

  /** 修改简介 (setBio) */
  async setBio(bio: string): Promise<void> {
    await this.send('setBio', { 'bio': bio });
  }

  /** 修改用户名 (setUsername, 空串=移除) */
  async setUsername(username: string): Promise<void> {
    await this.send('setUsername', { 'username': username });
  }

  // ==================== Business 域 (R54 F02: 商业账户 — 问候语/自动回复) ====================
  // 遗留销项: R53 41-harmony-capability.md:95 [P2] "Business 5 项全缺(引擎可达未封装)" —
  // 本域先落地自动回复/问候语两表单 (F02), 离线消息/工作时间/商业位置/开始页后续轮补。
  // 全部方法为纯 TDLib JSON 封装 (L3 直连, 无引擎改动); 需 Telegram Business 订阅,
  // 非订阅用户调用被 TDLib 拒绝 (403), UI 层 catch 提示。

  /** 构造 businessRecipients 接收人规则 (tl:899 / td_api.h:2965)。
   *  select_existing_chats=所有既有私聊 / select_new_chats=所有新私聊 / select_contacts=联系人 /
   *  select_non_contacts=非联系人; chatIds/excludedChatIds 为显式会话名单 (int64, v1 UI 不暴露,
   *  F02 传空数组); excludeSelected=取反选择 (不暴露, 恒 false)。
   *  布尔字段全部显式传值: TDLib JSON 缺省 Bool 解析为 false (from_json Null→OK), 显式防漂移。 */
  buildBusinessRecipients(selectExistingChats: boolean, selectNewChats: boolean,
    selectContacts: boolean, selectNonContacts: boolean,
    chatIds: number[] = [], excludedChatIds: number[] = []): Record<string, Object> {
    return {
      '@type': 'businessRecipients',
      'chat_ids': chatIds,
      'excluded_chat_ids': excludedChatIds,
      'select_existing_chats': selectExistingChats,
      'select_new_chats': selectNewChats,
      'select_contacts': selectContacts,
      'select_non_contacts': selectNonContacts,
      'exclude_selected': false,
    };
  }

  /** 构造自动回复时段 (businessAwayMessageSchedule* 子类, tl:877-885 / td_api.h:2364-2405)。
   *  kind: 'always'=始终 | 'outside'=非营业时间 | 'custom'=自定义时间段;
   *  custom 时 startDate/endDate 为 Unix 秒时间戳 (int32, 含时区语义), 其余 kind 忽略两参。 */
  buildBusinessAwaySchedule(kind: string, startDate: number = 0, endDate: number = 0): Record<string, Object> {
    if (kind === 'outside') {
      return { '@type': 'businessAwayMessageScheduleOutsideOfOpeningHours' };
    }
    if (kind === 'custom') {
      return { '@type': 'businessAwayMessageScheduleCustom', 'start_date': startDate, 'end_date': endDate };
    }
    return { '@type': 'businessAwayMessageScheduleAlways' };
  }

  /** 设置问候语 — 分解参版本 (官方方法名 setBusinessGreetingMessageSettings, tl:14668 / td_api.h:59384)。
   *  注意: R54 F01 (Business 域, 本文件 :5451) 已占用官方名 (对象直传签名, 不可传 null);
   *  本方法为 F02 BusinessPanel 专用分解参 + null 禁用语义 (shortcutId<=0 → 载荷 null 禁用,
   *  官方注释 "pass null to disable the greeting message"), 两版本并存避免并行轮耦合。
   *  recipients 为 buildBusinessRecipients 产物 (禁用时传 null); inactivityDays 官方限定 7/14/21/28
   *  (tl:912 @inactivity_days "currently, must be one of 7, 14, 21, or 28")。 */
  async setBusinessGreetingSettings(shortcutId: number, recipients: Record<string, Object> | null,
    inactivityDays: number): Promise<void> {
    // R54 F03 顺修 (arkts 索引签名): 嵌入字面量的 nullable 字段须先收窄为非空断言
    // (shortcutId>0 时契约保证 recipients 非 null; 防御性空对象 = 无人接收, 与 TDLib 缺省一致)
    const recipientsObj: Record<string, Object> = recipients !== null ? recipients : {};
    const settings: Record<string, Object> | null = shortcutId <= 0 ? null : {
      '@type': 'businessGreetingMessageSettings',
      'shortcut_id': shortcutId,
      'recipients': recipientsObj,
      'inactivity_days': inactivityDays,
    };
    await this.send('setBusinessGreetingMessageSettings', { 'greeting_message_settings': settings });
  }

  /** 设置自动回复 — 分解参版本 (官方方法名 setBusinessAwayMessageSettings, tl:14671 / td_api.h:59338)。
   *  注意: 官方名已被 R54 F01 占用 (本文件 :5438), 本方法为 F02 BusinessPanel 专用分解参 +
   *  null 禁用语义 (shortcutId<=0 → 载荷 null 禁用); schedule 为 buildBusinessAwaySchedule 产物
   *  (禁用时传 null); offlineOnly=仅当账号最近 10 分钟未在线时才发送 (tl:906 @offline_only)。 */
  async setBusinessAwaySettings(shortcutId: number, recipients: Record<string, Object> | null,
    schedule: Record<string, Object> | null, offlineOnly: boolean): Promise<void> {
    // R54 F03 顺修 (arkts 索引签名): nullable 字段嵌入字面量前收窄为非空断言
    const recipientsObj: Record<string, Object> = recipients !== null ? recipients : {};
    const scheduleObj: Record<string, Object> = schedule !== null ? schedule : {};
    const settings: Record<string, Object> | null = shortcutId <= 0 ? null : {
      '@type': 'businessAwayMessageSettings',
      'shortcut_id': shortcutId,
      'recipients': recipientsObj,
      'schedule': scheduleObj,
      'offline_only': offlineOnly,
    };
    await this.send('setBusinessAwayMessageSettings', { 'away_message_settings': settings });
  }

  /** 从 quickReplyMessage 读取纯文本 (content.messageText.text.text; tl:6727/5988)。
   *  非文本内容 (媒体/清单等) 返回空串 — v1 表单仅支持纯文本, 读到空串按未设置处理。 */
  quickReplyTextOf(msg: Record<string, Object>): string {
    const content = msg['content'] as Record<string, Object> | undefined;
    if (content === undefined || content === null) return '';
    if ((content['@type'] as string) !== 'messageText') return '';
    const text = content['text'] as Record<string, Object> | undefined;
    return text ? String(text['text'] ?? '') : '';
  }

  /** 一次性等待指定名称的 updateQuickReplyShortcut (tl:10525) 事件。
   *  返回 quickReplyShortcut 载荷 ({id,name,first_message,...}), 超时返回 undefined。
   *  注意: 订阅先于 load 发送, 防事件先于订阅到达漏收 (同域并发调用按 name 各自过滤不串扰)。 */
  private waitQuickReplyShortcut(name: string, loadAfterSubscribe: boolean,
    timeoutMs: number): Promise<Record<string, Object> | undefined> {
    return new Promise<Record<string, Object> | undefined>((resolve) => {
      const filter: (update: Record<string, Object>) => void = (update: Record<string, Object>) => {
        if ((update['@type'] as string) !== 'updateQuickReplyShortcut') return;
        const sc = update['shortcut'] as Record<string, Object> | undefined;
        if (sc === undefined || sc === null) return;
        if (String(sc['name'] ?? '') !== name) return;
        clearTimeout(timer);
        this.removeUpdateListener(filter);
        resolve(sc);
      };
      const timer: number = setTimeout(() => {
        this.removeUpdateListener(filter);
        resolve(undefined);
      }, timeoutMs);
      this.onUpdate(filter);
      if (loadAfterSubscribe) {
        // 拉取快捷回复列表: "The loaded data will be sent through updateQuickReplyShortcut
        // and updateQuickReplyShortcuts" (tl:12408) — 每个已存在快捷回复都会补推一次
        // updateQuickReplyShortcut, 保证 name→id 反查确定性; 失败时事件仍可能自行到达
        this.send('loadQuickReplyShortcuts', {}).catch(() => {});
      }
    });
  }

  /** 按名称解析快捷回复 (loadQuickReplyShortcuts + updateQuickReplyShortcut 事件, tl:12408/10525)。
   *  返回 quickReplyShortcut 载荷; 不存在/超时返回 undefined。BusinessPanel 保存前
   *  用固定名称复用同一快捷回复, 避免每次保存新建 (官方 quick_reply_shortcut_count_max 上限)。 */
  async resolveQuickReplyShortcut(name: string, timeoutMs: number = 5000): Promise<Record<string, Object> | undefined> {
    return await this.waitQuickReplyShortcut(name, true, timeoutMs);
  }

  /** 拉取快捷回复消息列表 (loadQuickReplyShortcutMessages, tl:12421 / td_api.h:54463)。
   *  消息经 updateQuickReplyShortcutMessages (tl:10533) 事件推送, 此处一次性监听等待;
   *  超时返回 [] (降级: 表单按空消息处理)。返回 quickReplyMessage[] (tl:6727)。 */
  async getQuickReplyShortcutMessages(shortcutId: number, timeoutMs: number = 5000): Promise<Record<string, Object>[]> {
    if (shortcutId <= 0) return [];
    return await new Promise<Record<string, Object>[]>((resolve) => {
      const filter: (update: Record<string, Object>) => void = (update: Record<string, Object>) => {
        if ((update['@type'] as string) !== 'updateQuickReplyShortcutMessages') return;
        if ((update['shortcut_id'] as number) !== shortcutId) return;
        clearTimeout(timer);
        this.removeUpdateListener(filter);
        const msgs = update['messages'] as Record<string, Object>[] | undefined;
        resolve(Array.isArray(msgs) ? msgs : []);
      };
      const timer: number = setTimeout(() => {
        this.removeUpdateListener(filter);
        resolve([]);
      }, timeoutMs);
      this.onUpdate(filter);
      this.send('loadQuickReplyShortcutMessages', { 'shortcut_id': shortcutId }).catch(() => {});
    });
  }

  /** 新建快捷回复并解析其 shortcut id (addQuickReplyShortcutMessage, tl:12433 / td_api.h:41890)。
   *  返回 quickReplyShortcut 载荷 ({id,name,...}) — quickReplyMessage 响应本身无 shortcut_id
   *  (td_api.h:27552 字段核对), 新建/命中 shortcut 的 id 经 updateQuickReplyShortcut 事件推送,
   *  本方法内完成订阅等待 (add 后主动 load 兜底防事件缺失), 超时抛错。 */
  async addQuickReplyShortcutMessage(shortcutName: string, text: string,
    timeoutMs: number = 5000): Promise<Record<string, Object>> {
    const waiting: Promise<Record<string, Object> | undefined> = this.waitQuickReplyShortcut(shortcutName, false, timeoutMs);
    const formatted: Record<string, Object> = { '@type': 'formattedText', 'text': text, 'entities': [] };
    const content: Record<string, Object> = { '@type': 'inputMessageText', 'text': formatted };
    await this.send('addQuickReplyShortcutMessage', {
      'shortcut_name': shortcutName,
      'reply_to_message_id': 0,
      'input_message_content': content,
    });
    // add 成功但事件未达 (异步推送时序) → 主动 load 触发补推, 再等一次
    const sc = await waiting;
    if (sc !== undefined) return sc;
    const retry = await this.waitQuickReplyShortcut(shortcutName, true, timeoutMs);
    if (retry !== undefined) return retry;
    throw new Error('quick reply shortcut id resolve timeout');
  }

  /** 编辑快捷回复消息文本 (editQuickReplyMessage, tl:12463 / td_api.h:46523; content 为 inputMessageText)。
   *  仅编辑消息[0] (表单单条消息语义); quickReplyMessage.can_be_edited=false 时 TDLib 拒绝。 */
  async editQuickReplyMessage(shortcutId: number, messageId: number, text: string): Promise<void> {
    const formatted: Record<string, Object> = { '@type': 'formattedText', 'text': text, 'entities': [] };
    const content: Record<string, Object> = { '@type': 'inputMessageText', 'text': formatted };
    await this.send('editQuickReplyMessage', {
      'shortcut_id': shortcutId,
      'message_id': messageId,
      'input_message_content': content,
    });
  }

  // ---- R55 fix-18: 快捷回复管理域 (BusinessQuickRepliesPanel; tl:12405-12463) ----
  // 任务清单名 getBusinessQuickReplyShortcuts / setBusinessQuickReplyShortcutMessages /
  // deleteBusinessQuickReplyShortcut / deleteBusinessQuickReplyShortcuts 在 td_api.tl 中
  // 均不存在 (真实方法无 Business 前缀, 且无"整组设置消息"方法) — 本域按真实 tl 方法名
  // 封装, 一一对应关系见 docs/audit/r55/fix/status-fix-10.md; 供 fix-18 面板调用。

  /** 快捷回复全量列表 (loadQuickReplyShortcuts, tl:12408 → 事件 updateQuickReplyShortcuts
   *  tl:10531 + 每个快捷回复补推 updateQuickReplyShortcut tl:10525)。事件式读取: 订阅先于
   *  load 发送防漏收, 按 id 去重收集, 超时返回已收集合集 (快捷回复 {id,name,first_message,
   *  message_count}, tl:6737; 服务端无缓存, 每次进面板重推)。
   *  原任务名 getBusinessQuickReplyShortcuts 即指本方法。 */
  async getQuickReplyShortcuts(timeoutMs: number = 5000): Promise<Record<string, Object>[]> {
    return await new Promise<Record<string, Object>[]>((resolve) => {
      const collected: Record<string, Object>[] = [];
      const filter: (update: Record<string, Object>) => void = (update: Record<string, Object>) => {
        if ((update['@type'] as string) !== 'updateQuickReplyShortcut') return;
        const sc = update['shortcut'] as Record<string, Object> | undefined;
        if (sc === undefined || sc === null) return;
        if (collected.some((it) => (it['id'] as number) === (sc['id'] as number))) return;
        collected.push(sc);
      };
      const timer: number = setTimeout(() => {
        this.removeUpdateListener(filter);
        resolve(collected);
      }, timeoutMs);
      this.onUpdate(filter);
      this.send('loadQuickReplyShortcuts', {}).catch(() => {});
    });
  }

  /** 删除单个快捷回复 (deleteQuickReplyShortcut, tl:12414; 入参 shortcut_id, 返回 ok)。
   *  删除后服务端推 updateQuickReplyShortcutDeleted (tl:10528), 面板据此刷新列表。
   *  原任务名 deleteBusinessQuickReplyShortcut 即指本方法。 */
  async deleteQuickReplyShortcut(shortcutId: number): Promise<void> {
    await this.msgOps.deleteQuickReplyShortcut(shortcutId);
  }
  async deleteQuickReplyShortcuts(shortcutIds: number[]): Promise<void> {
    for (const id of shortcutIds) {
      await this.deleteQuickReplyShortcut(id);
    }
  }

  /** 校验快捷回复名 (checkQuickReplyShortcutName, tl:12405; 返回 ok, 名称非法/重名由
   *  TDLib 抛错透传)。setQuickReplyShortcutName 改名与新建前调用 (官方建议 tl:12411 @name)。 */
  async checkQuickReplyShortcutName(name: string): Promise<void> {
    await this.msgOps.checkQuickReplyShortcutName(name);
  }
  async setQuickReplyShortcutName(shortcutId: number, name: string): Promise<void> {
    await this.msgOps.setQuickReplyShortcutName(shortcutId, name);
  }
  async deleteQuickReplyShortcutMessages(shortcutId: number, messageIds: number[]): Promise<void> {
    await this.msgOps.deleteQuickReplyShortcutMessages(shortcutId, messageIds);
  }
  async reorderQuickReplyShortcuts(shortcutIds: number[]): Promise<void> {
    await this.msgOps.reorderQuickReplyShortcuts(shortcutIds);
  }
  async readdQuickReplyShortcutMessages(shortcutName: string, messageIds: number[]): Promise<Record<string, Object>> {
    return await this.msgOps.readdQuickReplyShortcutMessages(shortcutName, messageIds);
  }
  async translateText(text: string, fromLang: string, toLang: string): Promise<string> {
    const formatted: Record<string, Object> = { '@type': 'formattedText', 'text': text, 'entities': [] };
    // H1b schema 对齐 (tl:11980): 1.8.66 仅 text/to_language_code/tone, from_language_code 已删除 (fromLang 参数保留兼容签名)
    const res = await this.send('translateText', {
      'text': formatted,
      'to_language_code': toLang,
    });
    const translated = res['text'] as Record<string, Object> | undefined;
    return translated ? String(translated['text'] ?? '') : '';
  }

  /** 生成消息链接 (getMessageLink, 仅公开会话可用)。返回链接字符串, 失败抛错。 */
  async getMessageLink(chatId: number, messageId: number): Promise<string> {
    return await this.msgOps.getMessageLink(chatId, messageId);
  }
  async setPassword(oldPwd: string, newPwd: string, hint: string): Promise<void> {
    await this.authOps.setPassword(oldPwd, newPwd, hint);
  }
  async getPasswordState(): Promise<Record<string, Object>> {
    return await this.authOps.getPasswordState();
  }
  async transferChatOwnership(chatId: number, userId: number, password: string): Promise<void> {
    return this.chatOps.transferChatOwnership(chatId, userId, password);
  }
  /** V167: 委托 TDLibChatOps 域类 (network/TDLibChatOps.ets) — 屏蔽/解除屏蔽用户或超级群。本地方法名 setMessageSenderBlocked 为历史遗留命名 */
  async setMessageSenderBlocked(senderId: number, isUser: boolean, blocked: boolean): Promise<void> {
    return this.chatOps.setMessageSenderBlocked(senderId, isUser, blocked);
  }
  /** V167: 委托 TDLibChatOps 域类 (network/TDLibChatOps.ets) — 获取主屏蔽列表 (getBlockedMessageSenders, tl:14304; 返回 messageSenders: vector<MessageSender>) */
  async getBlockedMessageSenders(offset: number = 0, limit: number = 50): Promise<Record<string, Object>> {
    return this.chatOps.getBlockedMessageSenders(offset, limit);
  }


  /** 检查用户名可用性 (checkChatUsername, td_api.h:43062)。chatId=0 表示检查当前用户个人
   *  用户名; 传会话 id (超级群/频道, 负编码 chat.id, 注意非 supergroup_id) 时预检其公开
   *  链接 (R18-18-1 群类型切换用)。
   *  返回: 'ok' | 'taken' | 'invalid' | 'error' */



  async checkUsername(username: string, chatId: number = 0): Promise<string> {
    try {
      const result = await this.send('checkChatUsername', { 'chat_id': chatId, 'username': username });
      const t = result['@type'] as string;
      if (t === 'checkChatUsernameResultOk') return 'ok';
      // H1e schema 对齐 (tl:8481-8496): Taken→UsernameOccupied, PublicChatsUnavailable→PublicGroupsUnavailable
      if (t === 'checkChatUsernameResultUsernameOccupied') return 'taken';
      if (t === 'checkChatUsernameResultPublicGroupsUnavailable') return 'error';
      if (t === 'checkChatUsernameResultPublicChatsTooMany') return 'error';
      if (t === 'checkChatUsernameResultUsernamePurchasable') return 'taken';
      if (t === 'checkChatUsernameResultUsernameInvalid') return 'invalid';
      return 'error';
    } catch (e) {
      const err = e as TDError;
      if (err && err.message) {
        if (err.message.includes('USERNAME_INVALID')) return 'invalid';
        if (err.message.includes('USERNAME_NOT_MODIFIED') || err.message.includes('USERNAME_OCCUPIED')) return 'taken';
      }
      return 'error';
    }
  }

  // ==================== 消息 (对应 SendMessagesHelper) ====================

  /**
   * V10 (V10-2): 获取 WebApp 打开 URL (getWebAppUrl tl:12899)。
   * 返回的 URL 自带 Telegram WebApp launch 参数 (tgWebAppData 等), bot 前端据此
   * 构造 initData 识别登录态 —— 解决 L1 直开原始 url 时 bot 无法识别用户的问题。
   * 需要 bot_user_id (消息 viaBotId) + 原始按钮 url。
   */
  async getWebAppUrl(botUserId: number, url: string): Promise<string> {
    if (botUserId <= 0 || url.length === 0) return url;
    try {
      const theme: Record<string, Object> = {
        '@type': 'themeParameters', 'background_color': -1, 'text_color': -1,
        'hint_color': -1, 'link_color': -1, 'button_color': -1, 'button_text_color': -1,
      };
      const mode: Record<string, Object> = { '@type': 'webAppOpenModeFullSize' };
      const params: Record<string, Object> = {
        '@type': 'webAppOpenParameters',
        'theme': theme,
        'application_name': 'TGOH',
        'mode': mode,
      };
      const res = await this.send('getWebAppUrl', {
        'bot_user_id': botUserId,
        'url': url,
        'parameters': params,
      });
      const finalUrl = res['url'] as string;
      return finalUrl.length > 0 ? finalUrl : url;
    } catch (e) {
      // 获取失败降级为直开原始 url
      return url;
    }
  }

  /** 构造 linkPreviewOptions 载荷 (td_api.h:17287)。
   *  注意: getLinkPreview 的 link_preview_options 为必填字段 (object_ptr 无默认值),
   *  缺字段会导致反序列化失败 → 未显式指定的字段一律补默认值。 */
  private buildLinkPreviewOptions(opts: TDLinkPreviewOptions): Record<string, Object> {
    const result: Record<string, Object> = { '@type': 'linkPreviewOptions' };
    result['is_disabled'] = opts.is_disabled !== undefined ? opts.is_disabled : false;
    result['url'] = opts.url !== undefined ? opts.url : '';
    result['force_small_media'] = opts.force_small_media !== undefined ? opts.force_small_media : false;
    result['force_large_media'] = opts.force_large_media !== undefined ? opts.force_large_media : false;
    result['show_above_text'] = opts.show_above_text !== undefined ? opts.show_above_text : false;
    return result;
  }

  /**
   * R9 17-1: 获取链接预览 (getLinkPreview, td_api.h:50408; 返回 linkPreview tl:17216)。
   * 供 Composer 输入防抖后实时预览: 传入编辑框文本 + 目标 URL, 返回 linkPreview 对象
   * (url/display_url/site_name/title/description/author/type/has_large_media/
   *  show_large_media/show_media_above_description/skip_confirmation/show_above_text/
   *  instant_view_version)。
   * 注意:
   *  - text 无有效 URL 或站点不可达时 TDLib 返回 error (如 400 解析失败), 调用方须 catch 并隐藏预览卡;
   *  - 预览需 TDLib 发起 HTTP 抓取, 弱网耗时可能超过默认 15s → 超时放大到 30s (同 requestQrCode 先例);
   *  - 返回为原始 linkPreview JSON, 渲染前由调用方 (Composer 预览卡) 适配为 TGWebPage 形状。
   */
  async getLinkPreview(text: string, options?: TDLinkPreviewOptions): Promise<Record<string, Object>> {
    const formatted: Record<string, Object> = { '@type': 'formattedText', 'text': text, 'entities': [] };
    const opts: TDLinkPreviewOptions = options !== undefined ? options : {};
    return await this.send('getLinkPreview', {
      'text': formatted,
      'link_preview_options': this.buildLinkPreviewOptions(opts),
    }, 30000);
  }

  /** 构造 messageSendOptions (1.8.66 顶层 schedule_date/disable_notification 属未知字段被静默
   *  忽略 → 定时秒发/无声无效, 正确字段在 options 内; td_api.tl:5821 messageSchedulingStateSendAtDate,
   *  send_date 为 unix 秒)。sendMessage / sendMessageContent / sendCustomEmoji 共用。 */
  private buildSendOptions(scheduleDate: number, disableNotification: boolean): Record<string, Object> {
    const options: Record<string, Object> = {
      '@type': 'messageSendOptions',
      'disable_notification': disableNotification,  // 无声发送 (接收方不响铃)
      'from_background': false,
      'protect_content': false,
    };
    if (scheduleDate > 0) {
      const sched: Record<string, Object> = {
        '@type': 'messageSchedulingStateSendAtDate',
        'send_date': scheduleDate,
        'repeat_period': 0,
      };
      options['scheduling_state'] = sched;
    }
    return options;
  }

  /** 组装 sendMessage 骨架 (chat_id + input_message_content + options + reply_to + topic_id) */
  /** sendMessage 载荷骨架组装 (options/reply_to/quote/topic_id 统一收口本层; R56 C4:
   *  公开供 History.sendTdMessage 复用 — 原数据层自拼第二份载荷, 字段修正需双改)。
   *  @param content inputMessage* 内容载荷 (调用方构造); @param silent 无声发送
   *  @param scheduleDate 定时发送时间戳 (unix 秒, 0=立即) */
  buildSendMessageParams(chatId: number, content: Record<string, Object>, scheduleDate: number,
    silent: boolean, topicId: number, replyToMessageId: number,
    quoteText: string = '', quotePosition: number = -1): Record<string, Object> {
    const params: Record<string, Object> = {
      'chat_id': chatId,
      'input_message_content': content,
    };
    params['options'] = this.buildSendOptions(scheduleDate, silent);
    if (replyToMessageId > 0) {
      const reply: Record<string, Object> = { '@type': 'inputMessageReplyToMessage', 'message_id': replyToMessageId };
      // 引用 (quote reply): 附原消息文本块, 接收端渲染引用样式 (tdesktop quote)。
      // R9 12-2: 载荷类型修正为 inputTextQuote{text, position} (td_api.h:15469/15475-15476);
      // position 必填 (int32 无默认值), 缺失构造必 400 → 无 position 时降级普通回复。
      if (quoteText.length > 0 && quotePosition >= 0) {
        const quote: Record<string, Object> = {
          '@type': 'inputTextQuote',
          'text': { '@type': 'formattedText', 'text': quoteText, 'entities': [] } as Record<string, Object>,
          'position': quotePosition,
        };
        reply['quote'] = quote;
      }
      params['reply_to'] = reply;
    }
    // 话题线程: 顶层 topic_id = messageTopicThread (td_api.h:2983/12060)
    if (topicId > 0) {
      const topic: Record<string, Object> = { '@type': 'messageTopicThread', 'message_thread_id': topicId };
      params['topic_id'] = topic;
    }
    return params;
  }

  /** 发送文本消息 (disableNotification=true 无声发送 阶段一F.9; entities=富文本实体 X.5)
   *  R9 17-1: 新增 linkPreviewOptions 完整透传 (url/force_small_media/force_large_media/show_above_text),
   *  供 Composer 预览卡确认后锁定预览 URL; disableLinkPreview 保持快捷禁用语义 (优先级最高)。
   *  R9 12-2: quote 载荷修正为 inputTextQuote{text, position} (td_api.h:15469, 原 formattedText
   *  类型不匹配 REG-12 必 400); position 为原消息文本字节偏移, 由调用方 (数据层持有原文本) 做
   *  大小写不敏感匹配后传入; 未提供 position (<0) 时降级普通回复 (防 400)。
   *  R53 Y02b: 追加 topicId 可选参数 (话题线程发送, messageTopicThread 载荷收口本层,
   *  原 features/history 直发 send('sendMessage') 自拼载荷已收敛)。 */
  async sendMessage(chatId: number, text: string, replyToMessageId: number = 0, scheduleDate: number = 0,
    disableNotification: boolean = false, entities: Object[] = [], disableLinkPreview: boolean = false,
    quoteText: string = '', quotePosition: number = -1,
    linkPreviewOptions: TDLinkPreviewOptions | null = null,
    replyMarkup: Record<string, Object> | null = null,
    topicId: number = 0): Promise<Record<string, Object>> {
    const formatted: Record<string, Object> = { '@type': 'formattedText', 'text': text, 'entities': entities };
    const content: Record<string, Object> = {
      '@type': 'inputMessageText',
      'text': formatted,
    };
    // V132 + R9 17-1: 链接预览控制 (1.8.66 linkPreviewOptions 字段为 is_disabled, 旧
    // disable_web_page_preview 已被 schema 移除并被 TDLib 静默忽略 → 禁用预览不生效)。
    // 无选项且不禁用时整体省略该字段 (TDLib 自动从文本提取第一个 URL); 显式禁用优先于透传选项。
    let linkOpts: Record<string, Object> | null = null;
    if (linkPreviewOptions !== null) {
      linkOpts = this.buildLinkPreviewOptions(linkPreviewOptions);
    }
    if (disableLinkPreview) {
      linkOpts = this.buildLinkPreviewOptions({ is_disabled: true });
    }
    if (linkOpts !== null) {
      content['link_preview_options'] = linkOpts;
    }
    const params: Record<string, Object> = this.buildSendMessageParams(chatId, content, scheduleDate,
      disableNotification, topicId, replyToMessageId, quoteText, quotePosition);
    // R10 23-1 (键盘-交互): 发送载荷 reply_markup 支持 (td_api.h:58501 sendMessage.reply_markup)。
    // 仅发送侧键盘语义用: replyMarkupRemoveKeyboard (one_time 键盘按钮点击后随消息清除,
    // td_api.h:27953) 与 replyMarkupForceReply (forceReply 键盘激活时的应答标记, td_api.h:27970);
    // 常驻键盘的展示不随消息发送 (由 updateChatReplyMarkup 驱动)。
    if (replyMarkup !== null) {
      params['reply_markup'] = replyMarkup;
    }
    return await this.send('sendMessage', params);
  }

  /** R53 Y02b: 发送自定义 input_message_content (投票等, sendMessage 骨架收口本层)。
   *  原 TGPollComposer 直发 send('sendMessage') 自拼 params (chat_id/input_message_content/
   *  options/topic_id) 收敛至此; content 由调用方构造 (inputMessagePoll 含面板 v2 公共字段),
   *  messageSendOptions/messageTopicThread/骨架字段统一本层组装 (与 sendMessage 同款载荷)。
   *  @param scheduleDate 定时发送时间戳 (unix 秒, 0=立即); @param silent 无声发送 */
  async sendMessageContent(chatId: number, content: Record<string, Object>, scheduleDate: number = 0,
    silent: boolean = false, topicId: number = 0, replyToMessageId: number = 0): Promise<Record<string, Object>> {
    const params: Record<string, Object> = this.buildSendMessageParams(chatId, content, scheduleDate,
      silent, topicId, replyToMessageId);
    return await this.send('sendMessage', params);
  }

  /** R53 Y02b: 发送自定义 emoji (inputMessageText td_api.h:13413 内嵌 textEntityTypeCustomEmoji
   *  td_api.h:34970; 载荷构造/踩坑注释见 TDLibSticker.sendCustomEmoji; sendMessage 骨架经注入的
   *  buildSendParams 复用本类私有 buildSendMessageParams, 与 sendMessage 同源组装)。
   *  V166: 委托 TDLibSticker 域类 */
  async sendCustomEmoji(chatId: number, customEmojiId: string, replyToMessageId: number = 0,
    topicId: number = 0): Promise<Record<string, Object>> {
    return this.stickerOps.sendCustomEmoji(chatId, customEmojiId, replyToMessageId, topicId);
  }

  /** H11: 发送联系人 (inputMessageContact, tl:5744/5825) */
  async sendContact(chatId: number, phoneNumber: string, firstName: string, lastName: string,
    replyToMessageId: number = 0): Promise<Record<string, Object>> {
    const contact: Record<string, Object> = {
      '@type': 'contact',
      'phone_number': phoneNumber,
      'first_name': firstName,
      'last_name': lastName,
      'vcard': '',
    };
    const content: Record<string, Object> = { '@type': 'inputMessageContact', 'contact': contact };
    const params: Record<string, Object> = { 'chat_id': chatId, 'input_message_content': content };
    if (replyToMessageId > 0) {
      const reply: Record<string, Object> = { '@type': 'inputMessageReplyToMessage', 'message_id': replyToMessageId };
      params['reply_to'] = reply;
    }
    return await this.send('sendMessage', params);
  }

  /** H11/35a: 发送位置 (inputMessageLocation, tl:5750/5866; latitude/longitude 为 double)。
   *  @param horizontalAccuracy 水平精度 (米, 0=未知; FIX-35a: GPS 定位结果如实上报,
   *   服务端/接收端依赖该值 — 35-7 调研项; 手输坐标保持 0) */
  async sendLocation(chatId: number, latitude: number, longitude: number,
    horizontalAccuracy: number = 0, replyToMessageId: number = 0): Promise<Record<string, Object>> {
    const location: Record<string, Object> = {
      '@type': 'location',
      'latitude': latitude,
      'longitude': longitude,
      'horizontal_accuracy': horizontalAccuracy,
    };
    const content: Record<string, Object> = { '@type': 'inputMessageLocation', 'location': location };
    const params: Record<string, Object> = { 'chat_id': chatId, 'input_message_content': content };
    if (replyToMessageId > 0) {
      const reply: Record<string, Object> = { '@type': 'inputMessageReplyToMessage', 'message_id': replyToMessageId };
      params['reply_to'] = reply;
    }
    return await this.send('sendMessage', params);
  }

  /** H11/35b: 发送场所 (inputMessageVenue, td_api.tl:6055; venue tl:656)。
   *  载荷字段对照 td_api.h:40792 venue{location,title,address,provider,id,type};
   *  展示侧 messageVenue 气泡已有 (TGLocationCard title/address 两行+坐标), 本方法补发送侧缺项。
   *  provider 缺省 'telegram' (Foursquare 等第三方 provider 缺失时的常规值), venueId/venueType 可空串。 */
  async sendVenue(chatId: number, latitude: number, longitude: number, title: string, address: string,
    provider: string = 'telegram', venueId: string = '', venueType: string = '',
    replyToMessageId: number = 0): Promise<Record<string, Object>> {
    const venue: Record<string, Object> = {
      '@type': 'venue',
      'location': this.buildLocationPayload(latitude, longitude),
      'title': title,
      'address': address,
      'provider': provider,
      'id': venueId,
      'type': venueType,
    };
    const content: Record<string, Object> = { '@type': 'inputMessageVenue', 'venue': venue };
    const params: Record<string, Object> = { 'chat_id': chatId, 'input_message_content': content };
    if (replyToMessageId > 0) {
      const reply: Record<string, Object> = { '@type': 'inputMessageReplyToMessage', 'message_id': replyToMessageId };
      params['reply_to'] = reply;
    }
    return await this.send('sendMessage', params);
  }

  // ==================== 直播位置共享 (35b; V168 下沉 LiveLocationManager) ====================

  /** 发起直播位置共享 — V168 委托 LiveLocationManager (inputMessageLiveLocation, td_api.tl:6049) */
  async startLiveLocation(chatId: number, latitude: number, longitude: number,
    livePeriod: number = 3600, heading: number = 0, proximityAlertRadius: number = 0,
    replyToMessageId: number = 0): Promise<Record<string, Object>> {
    return LiveLocationManager.getInstance().startLiveLocation(chatId, latitude, longitude,
      livePeriod, heading, proximityAlertRadius, replyToMessageId);
  }

  /** GPS 高频回调入口 — V168 委托 LiveLocationManager (会话不存在/归属账号非活跃 → 返回 false) */
  updateLiveLocationPosition(chatId: number, latitude: number, longitude: number, heading: number = 0): boolean {
    return LiveLocationManager.getInstance().updateLiveLocationPosition(chatId, latitude, longitude, heading);
  }

  /** 停止直播位置共享 — V168 委托 LiveLocationManager (editMessageLiveLocation 传空 location) */
  async stopLiveLocation(chatId: number, messageId: number = 0): Promise<Record<string, Object> | null> {
    return LiveLocationManager.getInstance().stopLiveLocation(chatId, messageId);
  }

  /** 是否有进行中的直播共享会话 — V168 委托 LiveLocationManager (归属当前账号; UI 展示"停止共享"入口用) */
  hasLiveLocation(chatId: number): boolean {
    return LiveLocationManager.getInstance().hasLiveLocation(chatId);
  }

  /** location 载荷构造 (sendVenue/setBusinessLocation 共用; horizontal_accuracy 0=未知) */
  private buildLocationPayload(latitude: number, longitude: number): Record<string, Object> {
    return {
      '@type': 'location',
      'latitude': latitude,
      'longitude': longitude,
      'horizontal_accuracy': 0,
    };
  }

  
  async getMessage(chatId: number, messageId: number): Promise<Record<string, Object>> {
    return await this.msgOps.getMessage(chatId, messageId);
  }
  async getCallbackQueryAnswer(chatId: number, messageId: number, dataBase64: string): Promise<Record<string, Object>> {
    // H1a 修正: bytes 在 TDLib JSON 中直接是 base64 裸字符串, 不包 {'@type':'bytes'} 对象
    const payload: Record<string, Object> = {
      '@type': 'callbackQueryPayloadData',
      'data': dataBase64,
    };
    return await this.send('getCallbackQueryAnswer', {
      'chat_id': chatId,
      'message_id': messageId,
      'payload': payload,
    });
  }

  /** R53 Y02b: 向 bot 分享用户 (shareUsersWithBot, td_api.h:62100; source=按钮所在消息
   *  keyboardButtonSourceMessage (td_api.h:16877), button_id=按钮 id, only_check=false 直接分享)。
   *  KeyboardButtonHandler.shareUser 消费, 原直发 send 自拼 source 收敛 (不符合 bot 限制的目标
   *  由服务端拒绝 → 调用方 catch toast)。 */
  async shareUsersWithBot(chatId: number, messageId: number, buttonId: number,
    sharedUserIds: number[]): Promise<void> {
    const source: Record<string, Object | null> = {
      '@type': 'keyboardButtonSourceMessage',
      'chat_id': chatId,
      'message_id': messageId,
    };
    await this.send('shareUsersWithBot', {
      'source': source,
      'button_id': buttonId,
      'shared_user_ids': sharedUserIds,
      'only_check': false,
    });
  }

  /** R53 Y02b: 向 bot 分享会话 (shareChatWithBot, td_api.h:62053; source/button_id/only_check 语义
   *  同 shareUsersWithBot)。KeyboardButtonHandler.shareChat 消费, 原直发 send 自拼 source 收敛
   *  (不满足 chat_is_channel/forum/username 等限制的会话由服务端拒绝 → 调用方 catch toast)。 */
  async shareChatWithBot(chatId: number, messageId: number, buttonId: number,
    sharedChatId: number): Promise<void> {
    const source: Record<string, Object | null> = {
      '@type': 'keyboardButtonSourceMessage',
      'chat_id': chatId,
      'message_id': messageId,
    };
    await this.send('shareChatWithBot', {
      'source': source,
      'button_id': buttonId,
      'shared_chat_id': sharedChatId,
      'only_check': false,
    });
  }

  // ==================== 分域通知设置 (阶段五S.1, tdesktop settings_notifications_type) ====================

  /** 查询某域通知设置。scope: notificationSettingsScopePrivateChats/GroupChats/ChannelChats (G1.3 核验修正, td_api.tl:3310-3316) */
  async getScopeNotificationSettings(scope: string): Promise<Record<string, Object>> {
    const scopeObj: Record<string, Object> = { '@type': scope };
    return await this.send('getScopeNotificationSettings', { 'scope': scopeObj });
  }

  // ==================== 推送设备注册 (阶段 P: Push Kit → TDLib, td_api.tl:8323) ====================

  /**
   * 注册当前设备接收推送通知 (Push Kit 华为通道)。
   * TDLib 语义 (td_api.tl): token 为空串 = 注销设备 (deregister)。
   * R54 C2: 返回 pushReceiverId 原文 (int64 字符串) — TDLib JSON 恒字符串化,
   * Number() 对 >2^53 的 int64 精度截断 (原实现截断后只留 number + 死存 raw 字段,
   * getLastPushReceiverIdRaw 已删); 消费方 (PushKitService) 全链 string 精确匹配;
   * 解析失败返回 '0'。
   */
  async registerDevice(token: string, otherUserIds: number[] = []): Promise<string> {
    const res = await this.send('registerDevice', {
      'device_token': {
        '@type': 'deviceTokenHuaweiPush',
        'token': token,
        'encrypt': false,
      } as Record<string, Object>,
      'other_user_ids': otherUserIds,
    });
    // pushReceiverId.id 为 int64 (tl:8327) → TDLib JSON 恒字符串化, 原样透传
    const rawId: string = String(res['id'] ?? '0');
    return rawId.length > 0 ? rawId : '0';
  }

  /** 设置某域通知 (muteFor 秒, 0=响铃; showPreview 通知是否显示消息内容; soundId 声音 id)
   *  sound_id 语义 (tl:3340 注释): 0=禁用声音, -1=app 默认声音, >0=自定义铃声 NotificationSound.id。
   *  踩坑: 旧实现不传 sound_id → JSON 缺字段被 TDLib 解析为 0 → 每次写设置都把该域声音关掉
   *  (NotificationSettingsManager.cpp:1586-1588 守护仅在"当前声音为默认且新值也为默认(-1)"时保留);
   *  故默认值必须显式传 -1。 */
  async setScopeNotificationSettings(scope: string, muteFor: number, showPreview: boolean, soundId: number = -1): Promise<void> {
    const scopeObj: Record<string, Object> = { '@type': scope };
    const settings: Record<string, Object> = {
      '@type': 'scopeNotificationSettings',
      'mute_for': muteFor,
      'sound_id': soundId,
      'show_preview': showPreview,
    };
    await this.send('setScopeNotificationSettings', {
      'scope': scopeObj,
      'notification_settings': settings,
    });
  }
  /** V167: 委托 TDLibChatOps 域类 (network/TDLibChatOps.ets) — 预载聊天列表 (H1d schema 对齐, tl:11471)。 */
  async loadChats(limit: number = 50, archive: boolean = false, folderId: number = 0): Promise<void> {
    return this.chatOps.loadChats(limit, archive, folderId);
  }
  /** V167: 委托 TDLibChatOps 域类 (network/TDLibChatOps.ets) — 获取聊天列表 (TDLib: getChats 只返回 chat_ids, 需再逐个 getChat 取详情; 先调 loadChats 预载)。
   *  R54 C1: offsetChatId/offsetOrder 死参数已删 (1.8.66 无 offset, tl:11476) */
  async getChats(limit: number = 100, archive: boolean = false, folderId: number = 0): Promise<Record<string, Object>> {
    return this.chatOps.getChats(limit, archive, folderId);
  }
  /** V167: 委托 TDLibChatOps 域类 (network/TDLibChatOps.ets) — 获取单个聊天详情 (chat.id 编码与 Android dialogId 完全一致) */
  async getChat(chatId: number, timeoutMs: number = 15000): Promise<Record<string, Object>> {
    return this.chatOps.getChat(chatId, timeoutMs);
  }
  /** V167: 委托 TDLibChatOps 域类 (network/TDLibChatOps.ets) — 获取密聊详情 (getSecretChat, tl:11392; fork 内封装在案 td_api.h:52491 + */
  async getSecretChat(secretChatId: number, timeoutMs: number = 15000): Promise<Record<string, Object>> {
    return this.chatOps.getSecretChat(secretChatId, timeoutMs);
  }
  /** V167: 委托 TDLibChatOps 域类 (network/TDLibChatOps.ets) — 创建私聊 (createPrivateChat, 从用户 id 拿 chat_id 用于打开会话)。 */
  async createPrivateChat(userId: number, timeoutMs: number = 15000): Promise<Record<string, Object>> {
    return this.chatOps.createPrivateChat(userId, timeoutMs);
  }
  /** V167: 委托 TDLibChatOps 域类 (network/TDLibChatOps.ets) — 创建密聊 (createNewSecretChat, td_api.tl:13139; 返回 Chat 对象, 取 id 作 chat_id)。 */
  async createNewSecretChat(userId: number): Promise<number> {
    return this.chatOps.createNewSecretChat(userId);
  }


  // ==================== C1/C2 通话 API (信令层, tl:12120-12140) ====================
  // 状态 (R52 X30 定稿): C1 信令层完成; C2 媒体层已接入 @ohos/webrtc
  // (WebRTCMediaSession.ets — 标准 SDP/ICE 管线, 同端联调可用); 与真实 Telegram
  // 互通需 tgcalls 协议兼容 (已知技术债, 见 WebRTCMediaSession 头注释与
  // survey/feature-37 §7 R1 — 勿以 @ohos/webrtc 直通为完成标准)

  /** 发起通话 (createCall, tl:12120)。protocol 为 callProtocol (tl:6906) 占位参数:
   *  C2 媒体层已接入 (WebRTCMediaSession/@ohos/webrtc, 标准 SDP/ICE 协商不经本对象字段);
   *  对接 tgcalls 引擎时需填真实 library_versions 并对齐 td Meta::MaxLayer。
   *  isVideo=true 视频通话, false 语音通话。返回 call 对象, updateCall 事件驱动状态。 */






  async createCall(userId: number, isVideo: boolean): Promise<Record<string, Object>> {
    // C1: 通话协议参数占位 — C2 媒体层 (WebRTCMediaSession/@ohos/webrtc) 已接入,
    // 协商走标准 SDP/ICE, 不依赖本对象 (R52 X30 核实, 注释不再写"C2 待接入")
    // R33 回归修正: callProtocol (tl:6906) 含必填 library_versions:vector<string>, 缺失时
    // TDLib 反序列化报 "Field library_versions must be set" → createCall 必失败, 补空数组占位;
    // 对接 tgcalls 时填真实版本列表并对齐 Meta::MaxLayer (report-R33-fix-d4 建议)
    const protocol: Record<string, Object> = {
      'udp_p2p': true,
      'udp_reflector': true,
      'min_layer': 65,
      'max_layer': 92,
      'library_versions': []
    };
    return await this.send('createCall', {
      'user_id': userId,
      'protocol': protocol,
      'is_video': isVideo
    });
  }

  /** 接听来电 (acceptCall, tl:12125)。callId 来自 updateCall 事件。 */
  async acceptCall(callId: number): Promise<Record<string, Object>> {
    // library_versions 必填 (tl:6906), 同 createCall 占位 (C2 @ohos/webrtc 协商不依赖)
    const protocol: Record<string, Object> = {
      'udp_p2p': true,
      'udp_reflector': true,
      'min_layer': 65,
      'max_layer': 92,
      'library_versions': []
    };
    return await this.send('acceptCall', {
      'call_id': callId,
      'protocol': protocol
    });
  }

  /** 挂断/拒绝通话 (discardCall, tl:14026)。
   *  isBusy 保留兼容签名但不发送 (schema 无 is_busy 字段, 占线拒绝即正常挂断);
   *  isDisconnected=true 连接错误, duration 通话时长(秒), isVideo 视频通话标记,
   *  connectionId 连接 id (本端无 tgcalls 连接 id 概念 → 默认 0)。
   *  R49-F41: 补发 is_video/connection_id + invite_link 显式空串, 载荷与 td 六字段
   *  (td_api.h:45605: call_id/is_disconnected/invite_link/duration/is_video/connection_id) 对齐,
   *  CallActor::discard_call (CallActor.cpp:291-292) 转发 phone.discardCall 时 video 标志与
   *  connection_id 由本调用传入 — 缺失时视频通话挂断的服务端记录缺视频类型标记。 */
  async discardCall(callId: number, isBusy: boolean = false, isDisconnected: boolean = false,
    duration: number = 0, isVideo: boolean = false, connectionId: number = 0): Promise<void> {
    await this.send('discardCall', {
      'call_id': callId,
      'is_disconnected': isDisconnected,
      'invite_link': '',
      'duration': duration,
      'is_video': isVideo,
      'connection_id': connectionId
    });
  }

  /** V10 (V7): 发送通话信令数据 (sendCallSignalingData, tl:14017)。
   *  data 为 tgcalls 二进制信令 (base64 编码的 bytes)。
   *  注: 与真实 Telegram 客户端互通需 tgcalls 协议兼容; @ohos/webrtc 标准
   *  WebRTC 信令格式不同, 同端联调可用, 跨端互操作风险见 CallController 头注释。
   *  ⚠️ 仅 1:1 通话可用 (R33-FIX-R5 实证): TDLib 侧由 CallActor 校验 callStateReady
   *  (CallActor.cpp:272-276) 并经 MTProto phone.sendSignalingData (telegram_api.tl:2976)
   *  转发 — call_id 绑定 1:1 电话通话; 群通话无对应 API (td_api.tl 全文仅
   *  sendCallSignalingData/updateNewCallSignalingData 两处 Signaling, 均 1:1 专用,
   *  sendVideoChatSignalingData 不存在)。群通话媒体信令由 tgcalls 引擎自身经媒体
   *  服务器连接承载 (TDLib 仅给连接参数 updateGroupCallConnection), 不经 TDLib 中转。 */
  async sendCallSignalingData(callId: number, data: string): Promise<void> {
    await this.send('sendCallSignalingData', {
      'call_id': callId,
      'data': data
    });
  }

  /** 31-5 通话记录: 搜索全部通话消息 (searchCallMessages, td_api.tl:11763,
   *  R29 FIX-A6 封装; 与 tdesktop calls_box_controller 同源 — 数据源为聊天历史里的
   *  messageCall 消息, 与 MediaBubble 渲染管线共用同一 TDLib 消息体)。
   *  offset: 上次返回 foundMessages.next_offset 原样回传 (服务端 server message id 游标,
   *  tl 类型 string; 空串=首页/无更多); limit: 每页条数 (上限 MAX_SEARCH_MESSAGES=50);
   *  onlyMissed=true 仅未接来电 (tdesktop 记录页无筛选, 默认 false)。
   *  返回 foundMessages (td_api.h:10330): total_count / messages (message 数组,
   *  每条含 chat_id/date/is_outgoing/sender_id/content.messageCall{is_video,
   *  discard_reason,duration}) / next_offset (续拉游标)。 */
  async searchCallMessages(offset: string = '', limit: number = 50,
    onlyMissed: boolean = false): Promise<Record<string, Object>> {
    return await this.send('searchCallMessages', {
      'offset': offset,
      'limit': limit,
      'only_missed': onlyMissed
    });
  }

  // ==================== R14 域37 群组语音聊天/直播信令 API (td_api.h:44456-63635) ====================
  // 说明: 本 fork TDLib 为"语音聊天 2.0"形态, 旧版方法已改名 (startGroupCall→startScheduledVideoChat、
  // getGroupCallInviteLink→getVideoChatInviteLink、setGroupCallTitle→setVideoChatTitle、原
  // setGroupCallParticipantIsMuted→toggleGroupCallParticipantIsMuted), 以下均按 td_api.h 实际
  // 类名/字段封装, 未改名的 leaveGroupCall/endGroupCall 等保留原样。
  // 媒体层与 1:1 一致: join/start 方法只返回 tgcalls join payload (text), 音视频流走
  // @ohos/webrtc (同端联调可用, 与真实 Telegram 互通需 tgcalls 协议兼容 — 已知技术债,
  // 见 CallController.ets 头注释与 survey/feature-37 §7 R1)。本区无鸿蒙系统 API 调用,
  // 纯 TDLib JSON 信令, 无权限/资源声明负担。

  /** 创建视频聊天/语音聊天/直播 (createVideoChat, td_api.h:44456)。
   *  chatId 群组/频道 id; title 通话标题 (≤40 字符, 可空);
   *  startDate>0 为定时语音聊天 (秒级时间戳; PC 端 ScheduleGroupCallBox 限制
   *  最少 12 秒后/最多 8 天, 见 37f 倒计时面板);
   *  isRtmpStream=true 为 RTMP 直播 (仅频道; 主播端推流不在客户端实现, 用外部
   *  OBS 等推流到 getVideoChatRtmpUrl 地址 — 本方法下方已封装, 见 37e)。
   *  返回 groupCallId (td_api.h:11460, 字段 group_call_id)。 */
  async createVideoChat(chatId: number, title: string = '', startDate: number = 0,
    isRtmpStream: boolean = false): Promise<Record<string, Object>> {
    return await this.send('createVideoChat', {
      'chat_id': chatId,
      'title': title,
      'start_date': startDate,
      'is_rtmp_stream': isRtmpStream
    });
  }

  /** 加入视频聊天 (joinVideoChat, td_api.h:54258)。返回 tgcalls join payload (text)。
   *  groupCallId 来自 chat.video_chat.group_call_id (updateChatVideoChat 事件) 或
   *  updateGroupCall 事件;
   *  participantId 以频道/他人身份加入时传 (groupCallMessageSender 构造), 个人身份传 null;
   *  joinParams 由媒体层构造 (groupCallJoinParameters td_api.h:11495:
   *  audio_source_id/payload/is_muted/is_my_video_enabled), 同端联调可传
   *  { is_muted, is_my_video_enabled } 占位;
   *  inviteHash 邀请链接中的 hash (t.me/+xxx 解析), 可空。 */
  async joinVideoChat(groupCallId: number, participantId?: Record<string, Object> | null,
    joinParams?: Record<string, Object> | null, inviteHash: string = ''): Promise<Record<string, Object>> {
    return await this.send('joinVideoChat', {
      'group_call_id': groupCallId,
      'participant_id': participantId ?? null,
      'join_parameters': joinParams ?? null,
      'invite_hash': inviteHash
    });
  }

  /** 分页加载参会者 (loadGroupCallParticipants, td_api.h:54441)。
   *  limit 官方建议 ≤100; TDLib 以 updateGroupCallParticipant 流式推送成员,
   *  是否拉完由 getGroupCall 返回的 loaded_all_participants 判定 (37b 翻页依据)。
   *  返回 ok; 成员数据全部经 updateGroupCallParticipant 事件到达。 */
  async loadGroupCallParticipants(groupCallId: number, limit: number = 100): Promise<Record<string, Object>> {
    return await this.send('loadGroupCallParticipants', {
      'group_call_id': groupCallId,
      'limit': Math.min(100, Math.max(1, limit))
    });
  }

  /** 离开通话 (leaveGroupCall, td_api.h:54329)。普通成员离开; 组织者离开不结束通话
   *  (结束需显式调 endGroupCall)。 */
  async leaveGroupCall(groupCallId: number): Promise<Record<string, Object>> {
    return await this.send('leaveGroupCall', { 'group_call_id': groupCallId });
  }

  /** 结束通话 (endGroupCall, td_api.h:46717)。仅组织者 (groupCall.is_owned) 可调。 */
  async endGroupCall(groupCallId: number): Promise<Record<string, Object>> {
    return await this.send('endGroupCall', { 'group_call_id': groupCallId });
  }

  /** 静音/取消静音参会者 (toggleGroupCallParticipantIsMuted, td_api.h:63190;
   *  原 setGroupCallParticipantIsMuted 已改名)。
   *  participantId 用 groupCallMessageSender 构造;
   *  对他人全员静音需其 can_be_muted_for_all_users (组织者/管理员);
   *  自己解禁走 isMuted=false, 权限由 groupCallParticipant.can_unmute_self 判定
   *  (全体静音时举手 → 解禁, 37b 举手流程)。 */
  async toggleGroupCallParticipantIsMuted(groupCallId: number,
    participantId: Record<string, Object>, isMuted: boolean): Promise<Record<string, Object>> {
    return await this.send('toggleGroupCallParticipantIsMuted', {
      'group_call_id': groupCallId,
      'participant_id': participantId,
      'is_muted': isMuted
    });
  }

  /** 设置成员音量 (setGroupCallParticipantVolumeLevel, td_api.h:60588)。
   *  volumeLevel 范围 1..20000 units「in hundreds of percents」, 10000=100% 默认音量
   *  (PC 端滑杆 kMaxVolume=20000; 100 仅为 1%, 非默认)。
   *  仅对该成员的 can_be_unmuted_for_current_user 场景生效 (听众侧音量)。 */
  async setGroupCallParticipantVolumeLevel(groupCallId: number,
    participantId: Record<string, Object>, volumeLevel: number): Promise<Record<string, Object>> {
    return await this.send('setGroupCallParticipantVolumeLevel', {
      'group_call_id': groupCallId,
      'participant_id': participantId,
      'volume_level': Math.min(20000, Math.max(1, Math.floor(volumeLevel)))
    });
  }

  /** 举手/取消举手 (toggleGroupCallParticipantIsHandRaised, td_api.h:63165)。仅视频聊天。
   *  用于全体静音时申请发言 (37b 举手 → 组织者解禁链路)。 */
  async toggleGroupCallParticipantIsHandRaised(groupCallId: number,
    participantId: Record<string, Object>, isHandRaised: boolean): Promise<Record<string, Object>> {
    return await this.send('toggleGroupCallParticipantIsHandRaised', {
      'group_call_id': groupCallId,
      'participant_id': participantId,
      'is_hand_raised': isHandRaised
    });
  }

  /** 上报说话状态 (setGroupCallParticipantIsSpeaking, td_api.h:60563)。
   *  音频检测在客户端媒体层 (getAudioLevel 轮询判定, 见 37d), TDLib 仅接收上报;
   *  audioSource 为 join 时媒体层分配的 audio_source_id。返回 MessageSender。 */
  async setGroupCallParticipantIsSpeaking(groupCallId: number, audioSource: number,
    isSpeaking: boolean): Promise<Record<string, Object>> {
    return await this.send('setGroupCallParticipantIsSpeaking', {
      'group_call_id': groupCallId,
      'audio_source': audioSource,
      'is_speaking': isSpeaking
    });
  }

  /** 开启/关闭我的视频 (toggleGroupCallIsMyVideoEnabled, td_api.h:63119;
   *  原 setGroupCallParticipantIsVideoEnabled)。 */
  async toggleGroupCallIsMyVideoEnabled(groupCallId: number, isEnabled: boolean): Promise<Record<string, Object>> {
    return await this.send('toggleGroupCallIsMyVideoEnabled', {
      'group_call_id': groupCallId,
      'is_my_video_enabled': isEnabled
    });
  }

  /** 暂停/恢复我的视频 (toggleGroupCallIsMyVideoPaused, td_api.h:63141)。
   *  相机被系统抢占/切后台时暂停发送 (survey §5.3 摄像头并发抢占恢复逻辑)。 */
  async toggleGroupCallIsMyVideoPaused(groupCallId: number, isPaused: boolean): Promise<Record<string, Object>> {
    return await this.send('toggleGroupCallIsMyVideoPaused', {
      'group_call_id': groupCallId,
      'is_my_video_paused': isPaused
    });
  }

  /** 获取邀请链接 (getVideoChatInviteLink, td_api.h:53780; 原 getGroupCallInviteLink)。
   *  canSelfUnmute=true 生成"发言者"链接 (受邀者免许可发言, PC 端 listener/speaker 双链接),
   *  false 为普通听众链接。返回 httpUrl (字段 url)。 */
  async getVideoChatInviteLink(groupCallId: number, canSelfUnmute: boolean = false): Promise<Record<string, Object>> {
    return await this.send('getVideoChatInviteLink', {
      'group_call_id': groupCallId,
      'can_self_unmute': canSelfUnmute
    });
  }

  /** 获取 RTMP 直播推流地址 (getVideoChatRtmpUrl, td_api.h:53802; tl:14066)。
   *  注意参数为**会话** id (chat_id:int53), 非 group_call_id — 与邀请链接区分;
   *  需频道 can_manage_video_chats 管理员权限 (即 groupCall.can_be_managed 同源)。
   *  返回 rtmpUrl (tl:7012): url=推流服务器地址, stream_key=推流密钥 — OBS 等
   *  外部工具分别填入「服务器/串流密钥」两栏, 客户端不实现推流器 (37e)。 */
  async getVideoChatRtmpUrl(chatId: number): Promise<Record<string, Object>> {
    return await this.send('getVideoChatRtmpUrl', {
      'chat_id': chatId
    });
  }

  /** 修改通话标题 (setVideoChatTitle, td_api.h:62029; 原 setGroupCallTitle)。上限 40 字符。 */
  async setVideoChatTitle(groupCallId: number, title: string): Promise<Record<string, Object>> {
    return await this.send('setVideoChatTitle', {
      'group_call_id': groupCallId,
      'title': title
    });
  }

  /** 新参会者默认静音开关 (toggleVideoChatMuteNewParticipants, td_api.h:63635; 原
   *  toggleGroupCallMuteNewParticipants)。仅组织者/管理员 (groupCall.can_be_managed)。 */
  async toggleVideoChatMuteNewParticipants(groupCallId: number,
    muteNewParticipants: boolean): Promise<Record<string, Object>> {
    return await this.send('toggleVideoChatMuteNewParticipants', {
      'group_call_id': groupCallId,
      'mute_new_participants': muteNewParticipants
    });
  }

  /** 定时通话开始通知订阅 (toggleVideoChatEnabledStartNotification, td_api.h:63613)。
   *  定时语音聊天创建后可订阅"开始提醒" (37f 倒计时面板)。 */
  async toggleVideoChatEnabledStartNotification(groupCallId: number,
    enabled: boolean): Promise<Record<string, Object>> {
    return await this.send('toggleVideoChatEnabledStartNotification', {
      'group_call_id': groupCallId,
      'enabled_start_notification': enabled
    });
  }

  /** 立即开始定时通话 (startScheduledVideoChat, td_api.h:62199; 原 startGroupCall)。
   *  定时创建后到点前调用; 到点 TDLib 自动开始, 无需显式调用。 */
  async startScheduledVideoChat(groupCallId: number): Promise<Record<string, Object>> {
    return await this.msgOps.startScheduledVideoChat(groupCallId);
  }
  async startGroupCallRecording(groupCallId: number, title: string = '',
    recordVideo: boolean = false, usePortraitOrientation: boolean = false): Promise<Record<string, Object>> {
    return await this.send('startGroupCallRecording', {
      'group_call_id': groupCallId,
      'title': title,
      'record_video': recordVideo,
      'use_portrait_orientation': usePortraitOrientation
    });
  }

  /** 结束服务端录制 (endGroupCallRecording, td_api.h:46738)。 */
  async endGroupCallRecording(groupCallId: number): Promise<Record<string, Object>> {
    return await this.send('endGroupCallRecording', { 'group_call_id': groupCallId });
  }

  /** 开始群通话屏幕共享 (startGroupCallScreenSharing, td_api.h:62170)。
   *  通知服务端本端开始屏幕共享; 实际屏幕帧需媒体层 (tgcalls/@ohos/webrtc) 采集并推送,
   *  当前 @ohos/webrtc 无帧注入 API (ScreenShareService 调研结论), 能力不足时不应调用本方法
   *  (服务端会期待屏幕帧但收不到)。仅 Joined 可调。 */
  async startGroupCallScreenSharing(groupCallId: number): Promise<Record<string, Object>> {
    return await this.send('startGroupCallScreenSharing', { 'group_call_id': groupCallId });
  }

  /** 结束群通话屏幕共享 (endGroupCallScreenSharing, td_api.h:46759)。仅 Joined 可调。 */
  async endGroupCallScreenSharing(groupCallId: number): Promise<Record<string, Object>> {
    return await this.send('endGroupCallScreenSharing', { 'group_call_id': groupCallId });
  }

  /** 暂停/恢复群通话屏幕共享 (toggleGroupCallScreenSharingIsPaused, td_api.h:63235)。
   *  isPaused=true 暂停推送屏幕帧 (保留共享会话), false 恢复。仅屏幕共享进行中可调。 */
  async toggleGroupCallScreenSharingIsPaused(groupCallId: number, isPaused: boolean): Promise<Record<string, Object>> {
    return await this.send('toggleGroupCallScreenSharingIsPaused', {
      'group_call_id': groupCallId,
      'is_paused': isPaused
    });
  }

  /** H1c: 探测本地图片宽高 (inputPhoto.width/height, tl:5756), 失败返回 0 */
  private async probeImageSize(filePath: string): Promise<number[]> {
    try {
      // 官方语义 (@kit.ImageKit): createImageSource(path) 按路径创建解码源; getImageInfo 取宽高;
      // 用毕须 release() 释放 (ImageSource 占用解码资源)
      const src = image.createImageSource(filePath);
      const info = await src.getImageInfo();
      const w: number = info.size.width;
      const h: number = info.size.height;
      await src.release();
      return [w, h];
    } catch (e) {
      return [0, 0];
    }
  }

  /**
   * H12: 发图前预处理 (EXIF 方向归一 + 大图压缩)。
   * - 读 EXIF Orientation (image.getImageProperty + PropertyKey.ORIENTATION, since 12 非弃用重载), 90/180/270 旋转归一 (手机竖拍图方向错位)
   * - 长边 >2560px 压缩到 1920px / JPEG q85 (20MP 原图 80MB RGBA → ~1-2MB, 节省流量与对端加载)
   * - 无需处理返回原路径; 任何失败降级原路径 (发送链路永不因预处理中断)
   * - R53 Y03: 实现迁至 network/MediaPreprocess.ets 并在 taskpool worker 执行 (REMAINING_GAPS
   *   #11, 原 UI 线程同步解码/压缩可阻塞数百 ms); cacheDir 由本方法经 AppContext 取后传入
   *   (worker 内无 UI 上下文); 任务派发失败自动降级主线程内联, 行为与迁移前一致
   */
  private async preprocessPhoto(filePath: string): Promise<string> {
    try {
      return await preprocessPhotoOffload(filePath, AppContext.get().cacheDir);
    } catch (e) {
      return filePath;   // 与原实现 catch 语义一致: 任何失败降级原路径
    }
  }

  /** H1c: 探测本地视频宽高与时长 (inputVideo, tl:5775)。AVPlayer prepared 态读 width/height/duration, 失败返回 0。
   *  运行时语义: 属性均为只读, width/height 单位 px (仅 prepared 后可读), duration 单位 ms;
   *  读任一属性抛错/解码失败 → catch 返回 [0,0,0], 调用方按 0 值降级 (inputVideo 必填字段兜底)。
   *  R53 Y03: 实现迁至 network/MediaPreprocess.ets 并在 taskpool worker 执行 (REMAINING_GAPS #11,
   *  AVPlayer prepare 不再阻塞 UI 线程; 任务派发失败降级主线程内联, 行为与迁移前一致) */
  private async probeVideoMeta(filePath: string): Promise<number[]> {
    try {
      return await probeVideoMetaOffload(filePath);
    } catch (e) {
      return [0, 0, 0];   // 与原实现 catch 语义一致: 探测失败降级 0
    }
  }

  /**
   * 发送媒体消息 (照片/视频/文档等)。
   * TDLib 通过 inputFileLocal{path} 自动上传本地文件, 无需自研分片上传。
   * kind: 'photo' | 'video' | 'document' (按扩展名/类型映射到对应 InputMessageContent)
   * H1c schema 对齐 (tl:5741-6046): 1.8.66 媒体内容一律要 inputPhoto/inputVideo/inputDocument 包装对象,
   * 旧版扁平 inputFile 传参全部被拒。
   */
  async sendMedia(chatId: number, filePath: string, fileName: string, mimeType: string, kind: string, caption: string, replyToMessageId: number = 0): Promise<Record<string, Object>> {
    let inputFile: Record<string, Object>;
    let prepared: string = '';   // R40 FIX-11-1: preprocessPhoto 产物 (send_<ts>.jpg) 登记, 成功后清理
    if (kind === 'photo') {
      // H12: 发图前预处理 (EXIF 方向归一 + 超 2560px 大图压缩到 1920px/q85),
      // 小图原样直传 (零额外开销); 处理失败降级原图
      prepared = await this.preprocessPhoto(filePath);
      inputFile = { '@type': 'inputFileLocal', 'path': prepared };
    } else {
      inputFile = { '@type': 'inputFileLocal', 'path': filePath };
    }
    const formatted: Record<string, Object> = { '@type': 'formattedText', 'text': caption, 'entities': [] };
    let content: Record<string, Object>;
    if (kind === 'photo') {
      const dims = await this.probeImageSize((inputFile['path'] as string));
      const inputPhoto: Record<string, Object> = {
        '@type': 'inputPhoto',
        'photo': inputFile,
        'width': dims[0],
        'height': dims[1],
      };
      content = {
        '@type': 'inputMessagePhoto',
        'photo': inputPhoto,
        'caption': formatted,
        'has_spoiler': false,
      };
    } else if (kind === 'video') {
      const meta = await this.probeVideoMeta(filePath);
      const inputVideo: Record<string, Object> = {
        '@type': 'inputVideo',
        'video': inputFile,
        'duration': Math.max(0, Math.round(meta[2] / 1000)),
        'width': meta[0],
        'height': meta[1],
        'supports_streaming': true,
      };
      content = {
        '@type': 'inputMessageVideo',
        'video': inputVideo,
        'caption': formatted,
        'has_spoiler': false,
      };
    } else {
      const inputDocument: Record<string, Object> = {
        '@type': 'inputDocument',
        'document': inputFile,
        'disable_content_type_detection': false,
      };
      content = {
        '@type': 'inputMessageDocument',
        'document': inputDocument,
        'caption': formatted,
      };
    }
    const params: Record<string, Object> = {
      'chat_id': chatId,
      'input_message_content': content,
    };
    if (replyToMessageId > 0) {
      const reply: Record<string, Object> = { '@type': 'inputMessageReplyToMessage', 'message_id': replyToMessageId };
      params['reply_to'] = reply;
    }
    const result: Record<string, Object> = await this.send('sendMessage', params);
    // R40 FIX-11-1 (R39 FIX-31 G1): 发送成功回调补清理 — send_<ts>.jpg 预处理产物仅在
    // 发送期有用, 成功即删防累积 cacheDir (对齐 ComposerAttach 清理范式);
    // 失败保留 (调用方可能重试, 重试链会重新预处理); 原图直传 (prepared === filePath) 不删
    if (prepared.length > 0 && prepared !== filePath) {
      try {
        fs.unlinkSync(prepared);
      } catch (e) {
        // 文件已被系统缓存策略回收/不存在, 忽略
      }
    }
    return result;
  }

  /** R53 Y02b: 预上传单文件 (preliminaryUploadFile, td_api.tl:13801, 签名
   *  file:InputFile file_type:FileType priority:int32 = File; 实现 FileManager.cpp:5324 —
   *  get_input_file_id 归一为本地文件 id 后异步 upload, 立即返回 file 对象)。
   *  - file: inputFileLocal{path} — 与后续 sendMessage 用同一路径时 TDLib 命中同一 file_id
   *  - kind: photo/video/audio/voice/document → FileType 枚举 (传 null 亦允许, 仅影响内部分类)
   *  - priority: 1-32 越高越先上传 (tl:13800 注释), 发送场景取最高 32
   *  返回 file.id (0=声明失败, 调用方降级为直接发送由 TDLib 自动上传兜底)。
   *  Composer.predeclareUpload 消费, 原直发 send 自拼载荷收敛 (kind→fileType 枚举收口本层)。 */
  async preliminaryUploadFile(path: string, kind: string, priority: number = 32,
    timeoutMs: number = 10000): Promise<Record<string, Object>> {
    const inputFile: Record<string, Object> = { '@type': 'inputFileLocal', 'path': path };
    return await this.send('preliminaryUploadFile', {
      'file': inputFile,
      'file_type': this.fileOps.prelimFileType(kind),
      'priority': priority,
    }, timeoutMs);
  }

  /** R53 Y02b: 取消预上传 (cancelPreliminaryUploadFile, td_api.tl:13804, 仅对 preliminaryUploadFile
   *  预上传生效 — Requests.cpp:6393 实现为 cancel_upload, 会中断该 file_id 当前上传)。
   *  Composer.cancelUpload 消费, 原直发 send 收敛 (取消失败忽略, 上传可能仍在继续)。 */
  async cancelPreliminaryUploadFile(fileId: number): Promise<void> {
    await this.fileOps.cancelPreliminaryUploadFile(fileId);
  }
  async setPollAnswer(chatId: number, messageId: number, optionIds: number[]): Promise<void> {
    await this.msgOps.setPollAnswer(chatId, messageId, optionIds);
  }
  async getPollVoters(chatId: number, messageId: number, optionId: number, offset: number = 0, limit: number = 50): Promise<Record<string, Object>> {
    return await this.msgOps.getPollVoters(chatId, messageId, optionId, offset, limit);
  }
  async stopPoll(chatId: number, messageId: number): Promise<void> {
    await this.msgOps.stopPoll(chatId, messageId);
  }
  async addPollOption(chatId: number, messageId: number, text: string): Promise<void> {
    await this.msgOps.addPollOption(chatId, messageId, text);
  }
  async getPollVoteStatistics(chatId: number, messageId: number, isDark: boolean): Promise<Record<string, Object>> {
    return await this.msgOps.getPollVoteStatistics(chatId, messageId, isDark);
  }
  async getStatisticalGraph(chatId: number, token: string, x: number = 0): Promise<Record<string, Object>> {
    return await this.send('getStatisticalGraph', {
      'chat_id': chatId,
      'token': token,
      'x': x,
    });
  }

  /** 删除投票选项 (16-9b: deletePollOption, tl:12735; option_id 为 pollOption.id 字符串,
   *  可用性先查 getPollOptionProperties.can_be_deleted) */
  async deletePollOption(chatId: number, messageId: number, optionId: string): Promise<void> {
    await this.msgOps.deletePollOption(chatId, messageId, optionId);
  }
  async getPollOptionProperties(chatId: number, messageId: number, optionId: string): Promise<Record<string, Object>> {
    return await this.msgOps.getPollOptionProperties(chatId, messageId, optionId);
  }
  async getMessageReaders(chatId: number, messageId: number): Promise<Record<string, Object>> {
    return await this.msgOps.getMessageReaders(chatId, messageId);
  }
  async getMessageProperties(chatId: number, messageId: number): Promise<Record<string, Object>> {
    return await this.msgOps.getMessageProperties(chatId, messageId);
  }
  async createChatFolder(title: string): Promise<void> {
    return this.chatOps.createChatFolder(title);
  }

  /** R53 Y02b: 私聊已读时间 (getMessageReadDate, tl:11447 → MessageReadDate 多态 tl:2842-2854:
   *  messageReadDateRead/Unread/TooOld/UserPrivacyRestricted/MyPrivacyRestricted)。
   *  MessageReadersPanel 私聊分支与 HistoryActions.showReadTime 消费, 原直发 send 收敛。 */
  async getMessageReadDate(chatId: number, messageId: number): Promise<Record<string, Object>> {
    return await this.msgOps.getMessageReadDate(chatId, messageId);
  }
  async editChatFolder(folderId: number, title: string,
    includedIds: number[] = [], excludedIds: number[] = [],
    options?: Record<string, Object>): Promise<void> {
    return this.chatOps.editChatFolder(folderId, title, includedIds, excludedIds, options);
  }
  /** V167: 委托 TDLibChatOps 域类 (network/TDLibChatOps.ets) — V184: 域6 #20 文件夹排序 (reorderChatFolders, tl:13165 — chat_folder_ids 全量顺序) */
  async reorderChatFolders(chatFolderIds: number[]): Promise<void> {
    return this.chatOps.reorderChatFolders(chatFolderIds);
  }
  /** V167: 委托 TDLibChatOps 域类 (network/TDLibChatOps.ets) — F10: 文件夹分享可分享会话预取 (getChatsForChatFolderInviteLink, tl:13184 / td_api.h:48726 → chats)。 */
  async getChatsForChatFolderInviteLink(chatFolderId: number): Promise<Record<string, Object>> {
    return this.chatOps.getChatsForChatFolderInviteLink(chatFolderId);
  }
  /** V167: 委托 TDLibChatOps 域类 (network/TDLibChatOps.ets) — F10: 生成文件夹分享邀请链接 (createChatFolderInviteLink, tl:13190 / td_api.h:44024 → */
  async createChatFolderInviteLink(chatFolderId: number, name: string,
    chatIds: number[]): Promise<Record<string, Object>> {
    return this.chatOps.createChatFolderInviteLink(chatFolderId, name, chatIds);
  }
  /** V167: 委托 TDLibChatOps 域类 (network/TDLibChatOps.ets) — F10: 文件夹分享链接列表 (getChatFolderInviteLinks, tl:13193 / td_api.h:48022 → */
  async getChatFolderInviteLinks(chatFolderId: number): Promise<Record<string, Object>> {
    return this.chatOps.getChatFolderInviteLinks(chatFolderId);
  }
  /** V167: 委托 TDLibChatOps 域类 (network/TDLibChatOps.ets) — F10: 撤销文件夹分享链接 (deleteChatFolderInviteLink, tl:13205 / td_api.h:44837; */
  async deleteChatFolderInviteLink(chatFolderId: number, inviteLink: string): Promise<void> {
    return this.chatOps.deleteChatFolderInviteLink(chatFolderId, inviteLink);
  }
  /** V167: 委托 TDLibChatOps 域类 (network/TDLibChatOps.ets) — 获取会话可用的消息发送者 (getChatAvailableMessageSenders, tl:12048)。 */
  async getChatAvailableMessageSenders(chatId: number): Promise<Record<string, Object>> {
    return this.chatOps.getChatAvailableMessageSenders(chatId);
  }
  /** V167: 委托 TDLibChatOps 域类 (network/TDLibChatOps.ets) — 设置会话消息发送者 (setChatMessageSender, tl:12051) — 会话级持久化, 服务端同步。 */
  async setChatMessageSender(chatId: number, senderId: number): Promise<void> {
    return this.chatOps.setChatMessageSender(chatId, senderId);
  }


  /** 按 emoji/关键词搜索贴纸 (getStickers, td_api.h:52846; 域2c #22)。
   *  V166: 委托 TDLibSticker 域类 */


  async searchStickersByEmoji(emoji: string, limit: number = 100): Promise<Record<string, Object>> {
    return this.stickerOps.searchStickersByEmoji(emoji, limit);
  }
  /** V167: 委托 TDLibChatOps 域类 (network/TDLibChatOps.ets) — 删除文件夹 (H1d: deleteChatFolder, leave_chat_ids 空=不退群, tl:13163) */
  async deleteChatFolder(folderId: number): Promise<void> {
    return this.chatOps.deleteChatFolder(folderId);
  }
  /** V167: 委托 TDLibChatOps 域类 (network/TDLibChatOps.ets) — 把会话加入/移出文件夹 (H1d schema 对齐: addChatToList, tl:13151)。folderId=0 表示主列表 (移出)。 */
  async addChatToList(chatId: number, folderId: number): Promise<void> {
    return this.chatOps.addChatToList(chatId, folderId);
  }


  /** H1c: 发送定时消息 (sendMessage 带 schedule_date 已在 sendMessage 参数处理) */

  /** H14: 定时消息列表 (getChatScheduledMessages, tl:12640) */

  async getChatScheduledMessages(chatId: number): Promise<Record<string, Object>> {
    return await this.msgOps.getChatScheduledMessages(chatId);
  }
  async sendScheduledMessages(chatId: number, messageIds: number[]): Promise<Record<string, Object>> {
    for (const id of messageIds) {
      await this.send('editMessageSchedulingState', {
        'chat_id': chatId,
        'message_id': id,
        'scheduling_state': null,
      });
    }
    return {};
  }

  /** H14: 删除定时消息 (deleteMessages revoke:true, tl:12140)
   *  原方法名对应 TDLib 'deleteScheduledMessages' 在 1.8.66 schema 中已不存在
   *  (仅 MTProto 层有, td_json 客户端无法调用) → 必失败。
   *  官方建议: 定时消息删除统一走 deleteMessages{chat_id, message_ids, revoke:true}
   *  (revoke 对定时消息无"仅自己"语义, 传 true 即彻底删除)。 */
  async deleteScheduledMessages(chatId: number, messageIds: number[]): Promise<void> {
    await this.msgOps.deleteScheduledMessages(chatId, messageIds);
  }
  async getChatJoinRequests(chatId: number, limit: number = 50,
    offsetRequest: Record<string, Object> | null = null,
    inviteLink: string = '', query: string = ''): Promise<Record<string, Object>> {
    return this.chatOps.getChatJoinRequests(chatId, limit, offsetRequest, inviteLink, query);
  }
  /** V167: 委托 TDLibChatOps 域类 (network/TDLibChatOps.ets) — H14: 审批入群申请 (processChatJoinRequest, tl:13976; user_id 为 int53 纯数字, approve=true 通过) */
  async processChatJoinRequest(chatId: number, userId: number, approve: boolean): Promise<void> {
    return this.chatOps.processChatJoinRequest(chatId, userId, approve);
  }
  /** V167: 委托 TDLibChatOps 域类 (network/TDLibChatOps.ets) — H14: 批量审批入群申请 (processChatJoinRequests, tl:13982; tdesktop td schema 按邀请链接批量: */
  async processChatJoinRequests(chatId: number, inviteLink: string, approve: boolean): Promise<void> {
    return this.chatOps.processChatJoinRequests(chatId, inviteLink, approve);
  }


  /** 获取聊天历史 (offset: 0=从 fromMessageId 起取更旧消息; 负值=同时取其后更新的消息, TDLib 要求 limit ≤ -offset)
   *  timeoutMs: H1 修复 — TDLib GetChatHistoryRequest set_tries(4) 弱网下最坏 40s+,
   *  默认 15s 会先超时致晚到响应丢弃; 首屏打开链路调用方传 30000 */


  async getChatHistory(chatId: number, limit: number = 50, fromMessageId: number = 0, offset: number = 0, timeoutMs: number = 15000): Promise<Record<string, Object>> {
    const params: Record<string, Object> = {
      'chat_id': chatId,
      'limit': limit,
      'from_message_id': fromMessageId,
      'offset': offset,
      'only_local': false,
    };
    return await this.send('getChatHistory', params, timeoutMs);
  }

  /** R56 F-H2: 按日期定位消息 (getChatMessageByDate, td_api.tl:11824 / td_api.h:48257)。
   *  TDLib 服务端一次定位 — 返回指定日期当天或之后的第一条消息 (date >= 目标日 中最早者,
   *  该日期无消息则返回更晚日期第一条); 目标日早于全部消息/空会话 → 返回 null (json null)。
   *  @param date 目标日 unix 秒 (int32; 建议传本地 0 点, 服务端按服务器时区对齐日界 —
   *  与 jumpToDay 旧分页扫描语义一致, 落点 = 目标日块最旧一条, 以其为锚 jumpToMessage 重载窗口)
   *  @returns message 载荷 (含 id), 无匹配消息返回 null */
  async getChatMessageByDate(chatId: number, date: number): Promise<Record<string, Object> | null> {
    return await this.msgOps.getChatMessageByDate(chatId, date);
  }
  async getChatMessageThreadHistory(chatId: number, messageThreadId: number, limit: number = 50, fromMessageId: number = 0, offset: number = 0): Promise<Record<string, Object>> {
    return await this.msgOps.getChatMessageThreadHistory(chatId, messageThreadId, limit, fromMessageId, offset);
  }
  async viewMessages(chatId: number, messageIds: number[], forceRead: boolean = false,
    source: string = 'messageSourceChatHistory'): Promise<void> {
    await this.msgOps.viewMessages(chatId, messageIds, forceRead, source);
  }
  async readAllChatMentions(chatId: number): Promise<void> {
    await this.send('readAllChatMentions', { 'chat_id': chatId });
  }

  /** 上报消息内容已打开 (openMessageContent tl:13035): 服务端据此落已听/已看状态
   *  (messageVoiceNote.is_listened 等)。播放类消息 (语音/视频) 播放成功时调用, 每消息一次即可。 */
  async openMessageContent(chatId: number, messageId: number): Promise<void> {
    await this.msgOps.openMessageContent(chatId, messageId);
  }
  async searchChats(query: string, limit: number = 20): Promise<Record<string, Object>> {
    return await this.send('searchChats', { 'query': query, 'limit': limit });
  }

  /** 公开频道帖子搜索 (searchPublicPosts, td_api.h:57640; R15-13b 封装)。
   *  返回 foundPublicPosts: posts (foundPublicPost: chat_id/message_id/info 摘要,
   *  tl:10389-10391)/next_offset (分页游标, 空串=无更多)/are_limits_exceeded
   *  (免费搜索额度用尽, tl:10397; 超额后 TDLib 不执行搜索, 付费补搜走 star_count —
   *  Premium 星币路径后置)。query 为搜索词; offset 续拉传上次返回的 next_offset;
   *  starCount 支付星币额度 (默认 0=免费)。调用方: SearchOverlay 帖子方向 (PC_37)。 */
  async searchPublicPosts(query: string, offset: string = '', limit: number = 10,
    starCount: number = 0): Promise<Record<string, Object>> {
    return await this.send('searchPublicPosts', {
      'query': query,
      'offset': offset,
      'limit': limit,
      'star_count': starCount,
    });
  }

  /** 全局消息搜索 (searchMessages, tl:11737, offset 字符串游标 → foundMessages tl:3145)。
   *  R52 X14: R49 F84 曾删除硬编码 offset='' 的旧封装 (0 调用方), 现按 SearchOverlay 载荷
   *  重建并支持游标续拉 — offset 续拉传上页 next_offset (空串=无更多)。
   *  PC_34: chatTypeFilter 为 searchMessagesChatTypeFilter* @type (tl:6242-6248, 无 All
   *  变体, 空串省略字段=全量); archiveOnly=true 时 chat_list 传 chatListArchive (tl:3491,
   *  仅搜归档会话), false 传 chatListMain。min_date/max_date 恒 0=不限 (tl:11735-11736)。
   *  调用方: SearchOverlay 全局搜索 (PC_34/PC_35) */
  async searchMessages(query: string, offset: string = '', limit: number = 20,
    chatTypeFilter: string = '', archiveOnly: boolean = false): Promise<Record<string, Object>> {
    const chatList: Record<string, Object> = archiveOnly
      ? { '@type': 'chatListArchive' } : { '@type': 'chatListMain' };
    const params: Record<string, Object> = {
      'chat_list': chatList,
      'query': query,
      'offset': offset,
      'limit': limit,
      'filter': { '@type': 'searchMessagesFilterEmpty' } as Record<string, Object>,
      'min_date': 0,
      'max_date': 0,
    };
    if (chatTypeFilter.length > 0) {
      params['chat_type_filter'] = { '@type': chatTypeFilter } as Record<string, Object>;
    }
    return await this.send('searchMessages', params);
  }

  /** 在单个会话内搜索消息 (searchChatMessages)。
   *  L3: 支持按媒体类型筛选 (tl:6185-6209 searchMessagesFilter*) +
   *      发送者 (sender_id, tl:11718) + 分页游标 (from_message_id, 首查 0, 续拉传上页
   *      next_from_message_id, tl:3148 foundChatMessages) + 话题内限定 (topic_id,
   *      MessageTopic 对象, tl:11724 非 message_thread_id 顶层字段)。
   *  R52 X14: 原封装硬编码 from_message_id=0 且无 topic_id → features/search 曾绕路
   *  send() 直调, 现参数化 (末尾追加参数, 旧调用方不受影响) 后调用方收敛到本封装。
   *  13-1: 不支持日期范围 — td_api.tl:11724 无 min_date/max_date 字段 (仅全局
   *  searchMessages 支持, tl:11737); 调用方需要日期筛选须自行客户端过滤 (ChatSearchPanel.inDateRange) */
  async searchChatMessages(chatId: number, query: string, limit: number = 20,
    filterType: string = 'searchMessagesFilterEmpty', senderId: number = 0,
    fromMessageId: number = 0, topicId: number = 0): Promise<Record<string, Object>> {
    const filter: Record<string, Object> = { '@type': filterType };
    const params: Record<string, Object> = {
      'chat_id': chatId,
      'query': query,
      'from_message_id': fromMessageId,
      'offset': 0,
      'limit': limit,
      'filter': filter,
    };
    // 发送者筛选 (MessageSenderUser; 0 = 不限)
    if (senderId > 0) {
      params['sender_id'] = { '@type': 'messageSenderUser', 'user_id': senderId } as Record<string, Object>;
    }
    // 话题内搜索限定 (MessageTopic; 0 = 全会话): 论坛话题 id 即根消息 id, 以
    // messageTopicThread{message_thread_id} 承载 (tl:2983, History.sendTdMessage 同款)
    if (topicId > 0) {
      params['topic_id'] = { '@type': 'messageTopicThread', 'message_thread_id': topicId } as Record<string, Object>;
    }
    return await this.send('searchChatMessages', params);
  }

  /** 收藏夹内搜索 (searchSavedMessages, td_api.h:57789-57805 → foundChatMessages tl:10286)。
   *  24e: savedMessagesTopicId=0 全部子区, >0 限当前子区 (PC Saved Sublists 搜索语义);
   *  tag 按 ReactionType 构造 (空串=不按标签过滤, reactionTypeEmoji 为唯一无 extra 参数
   *  变体 tl:9204, 另两变体 custom_emoji_id/selector 需额外参数, 本 fork 未接线);
   *  分页: next_from_message_id 回填 fromMessageId, offset 恒 0 (同 searchChatMessages 用法)。 */
  async searchSavedMessages(savedMessagesTopicId: number, query: string, fromMessageId: number = 0,
    offset: number = 0, limit: number = 50, tagEmoji: string = ''): Promise<Record<string, Object>> {
    const params: Record<string, Object> = {
      'saved_messages_topic_id': savedMessagesTopicId,
      'query': query,
      'from_message_id': fromMessageId,
      'offset': offset,
      'limit': limit,
    };
    // 标签筛选 (ReactionType; 空串=不筛选; emoji reaction 为 reactionTypeEmoji, td_api.h:9204)
    if (tagEmoji.length > 0) {
      params['tag'] = { '@type': 'reactionTypeEmoji', 'emoji': tagEmoji } as Record<string, Object>;
    }
    return await this.send('searchSavedMessages', params);
  }

  /** 会话内按媒体类型搜索 (searchChatMessages + filter, 共享媒体面板用)。
   *  filterType: 'photoAndVideo' | 'photo' | 'video' | 'document' | 'audio' | 'voiceNote'
   *  域2d #30: 新增 query 参数支持面板内搜索 (空串=全量) */
  async searchChatMedia(chatId: number, filterType: string, limit: number = 50, fromMessageId: number = 0,
    query: string = ''): Promise<Record<string, Object>> {
    let filter: Record<string, Object>;
    if (filterType === 'photo') {
      filter = { '@type': 'searchMessagesFilterPhoto' };
    } else if (filterType === 'video') {
      filter = { '@type': 'searchMessagesFilterVideo' };
    } else if (filterType === 'document') {
      filter = { '@type': 'searchMessagesFilterDocument' };
    } else if (filterType === 'audio') {
      filter = { '@type': 'searchMessagesFilterAudio' };
    } else if (filterType === 'voiceNote') {
      filter = { '@type': 'searchMessagesFilterVoiceNote' };
    } else if (filterType === 'url') {
      filter = { '@type': 'searchMessagesFilterUrl' };
    } else {
      filter = { '@type': 'searchMessagesFilterPhotoAndVideo' };
    }
    return await this.send('searchChatMessages', {
      'chat_id': chatId,
      'query': query,
      'from_message_id': fromMessageId,
      'offset': 0,
      'limit': limit,
      'filter': filter,
    });
  }

  /** 按前缀搜索最近使用的 hashtag (searchHashtags, tl:14582 → Hashtags tl:8427,
   *  hashtags 不含 '#' 前缀; tdesktop queryChanged 同款)。prefix 为查询词去 '#' 后的
   *  前缀 (裸 '#' 请用 getSearchedForTags)。调用方: SearchOverlay hashtag 补全 (PC_35) */
  async searchHashtags(prefix: string, limit: number = 8): Promise<Record<string, Object>> {
    return await this.send('searchHashtags', { 'prefix': prefix, 'limit': limit });
  }

  /** 最近搜索过的 tag (getSearchedForTags, tl:11807 → Hashtags tl:8427; tdesktop
   *  queryChanged 裸 '#' 分支同款)。tag_prefix 恒 '' (tl:11807 无前缀语义, 空串=全部)。
   *  调用方: SearchOverlay hashtag 补全空态引导 (PC_35) */
  async getSearchedForTags(limit: number = 8): Promise<Record<string, Object>> {
    return await this.send('getSearchedForTags', { 'tag_prefix': '', 'limit': limit });
  }

  // ==================== 贴纸 (对应 StickersManager / EmojiView sticker page; V166 下沉 TDLibSticker.ets) ====================

  /** 已安装贴纸集摘要列表 (getInstalledStickerSets, td_api.h:50205; 返回 StickerSets.sets 摘要,
   *  需再 getStickerSet 取完整贴纸; R53 Y02b 追加 stickerType 参数注释见 TDLibSticker)。
   *  V166: 委托 TDLibSticker 域类 */
  async getInstalledStickerSets(stickerType: Record<string, Object> | null = null): Promise<Record<string, Object>> {
    return this.stickerOps.getInstalledStickerSets(stickerType);
  }

  /** R53 Y02b: 归档贴纸集 (getArchivedStickerSets, td_api.h:47041; V166 载荷字段更正
   *  offset→offset_sticker_set_id, 详见 TDLibSticker.getArchivedStickerSets)。
   *  V166: 委托 TDLibSticker 域类 */
  async getArchivedStickerSets(offset: number = 0, limit: number = 100): Promise<Record<string, Object>> {
    return this.stickerOps.getArchivedStickerSets(offset, limit);
  }

  /** 最近使用贴纸 (getRecentStickers, td_api.h:52117; 域2c #19)。V166: 委托 TDLibSticker 域类 */
  async getRecentStickers(): Promise<Record<string, Object>> {
    return this.stickerOps.getRecentStickers();
  }

  /** 收藏贴纸列表 (getFavoriteStickers, td_api.h:49461, 返回 Stickers.stickers; 域2c #20)。
   *  V166: 委托 TDLibSticker 域类 */
  async getFavoriteStickers(): Promise<Record<string, Object>> {
    return this.stickerOps.getFavoriteStickers();
  }

  /** 收藏贴纸 (addFavoriteSticker, td_api.h:41522; sticker 以 InputFile 为参)。
   *  V166: 委托 TDLibSticker 域类 */
  async addFavoriteSticker(fileId: number): Promise<Record<string, Object>> {
    return this.stickerOps.addFavoriteSticker(fileId);
  }

  /** 取消收藏贴纸 (removeFavoriteSticker, td_api.h:55607; sticker 以 InputFile 为参)。
   *  V166: 委托 TDLibSticker 域类 */
  async removeFavoriteSticker(fileId: number): Promise<Record<string, Object>> {
    return this.stickerOps.removeFavoriteSticker(fileId);
  }

  /**
   * 单个贴纸集完整内容 (getStickerSet, td_api.h:52802, 返回 StickerSet.stickers 数组)。
   * set_id 是 int64: TDLib JSON 输出恒为字符串且可能超 JS 安全整数, 必须原样透传。
   * V166: 委托 TDLibSticker 域类
   */
  async getStickerSet(setId: string): Promise<Record<string, Object>> {
    return this.stickerOps.getStickerSet(setId);
  }

  // ==================== 贴纸包管理 (H11, tdesktop 贴纸管理/搜索; V166 下沉 TDLibSticker.ets) ====================

  /** 搜索贴纸集 (searchStickerSets, td_api.h:57866; 1.8.66 无 limit 参数)。
   *  V166: 委托 TDLibSticker 域类 */
  async searchStickerSets(query: string): Promise<Record<string, Object>> {
    return this.stickerOps.searchStickerSets(query);
  }

  /** 热门贴纸集 (getTrendingStickerSets, td_api.h:53441)。V166: 委托 TDLibSticker 域类 */
  async getTrendingStickerSets(offset: number = 0, limit: number = 20): Promise<Record<string, Object>> {
    return this.stickerOps.getTrendingStickerSets(offset, limit);
  }

  /** 安装/卸载贴纸集 (changeStickerSet, td_api.h:42777; 1.8.66 以 changeStickerSet 替代 install/uninstall)。
   *  V166: 委托 TDLibSticker 域类 */
  async changeStickerSet(setId: string, isInstalled: boolean, isArchived: boolean = false): Promise<Record<string, Object>> {
    return this.stickerOps.changeStickerSet(setId, isInstalled, isArchived);
  }

  /** 归档/取消归档贴纸集 (changeStickerSet, td_api.h:42777; 域2c #25; TDLib 语义/踩坑
   *  (is_installed 与 is_archived 组合, 取消归档须 is_installed:true) 注释见 TDLibSticker.archiveStickerSet)。
   *  V166: 委托 TDLibSticker 域类 */
  async archiveStickerSet(setId: string, isArchived: boolean): Promise<Record<string, Object>> {
    return this.stickerOps.archiveStickerSet(setId, isArchived);
  }

  /** 重排已安装贴纸集 (reorderInstalledStickerSets, td_api.h:56277; 参数仅 sticker_type/sticker_set_ids,
   *  isArchived 保留兼容签名但不发送 — schema 无此字段)。V166: 委托 TDLibSticker 域类 */
  async reorderInstalledStickerSets(setIds: string[], isArchived: boolean = false): Promise<Record<string, Object>> {
    return this.stickerOps.reorderInstalledStickerSets(setIds, isArchived);
  }

  // ==================== 骰子 / 彩蛋 (R12 10-A; inputMessageDice td_api.h:13692; V166 下沉 TDLibSticker.ets) ====================

  /** 发送骰子/彩蛋 (sendMessage + inputMessageDice, td_api.h:13692; 白名单语义/载荷构造注释见
   *  TDLibSticker.sendDice)。V166: 委托 TDLibSticker 域类 */
  async sendDice(chatId: number, emoji: string,
    replyToMessageId: number = 0): Promise<Record<string, Object>> {
    return this.stickerOps.sendDice(chatId, emoji, replyToMessageId);
  }

  // ==================== 游戏 (域 38; inputMessageGame td_api.h:13710; V166 下沉 TDLibSticker.ets) ====================

  /** 发送游戏消息 (sendMessage + inputMessageGame, td_api.h:13710; 域 38-3 分享游戏;
   *  botUserId/gameShortName 语义注释见 TDLibSticker.sendGame)。V166: 委托 TDLibSticker 域类 */
  async sendGame(chatId: number, botUserId: number, gameShortName: string,
    replyToMessageId: number = 0): Promise<Record<string, Object>> {
    return this.stickerOps.sendGame(chatId, botUserId, gameShortName, replyToMessageId);
  }

  // ==================== 骰子白名单动态化 (R15 10c; V166 状态/逻辑下沉 TDLibSticker.ets) ====================

  /** 当前骰子白名单 (同步返回当前值; 未拉取/拉取失败时 = DICE_EMOJI_DEFAULT; EmojiPanel 初始渲染用)。
   *  V166: 委托 TDLibSticker 域类 (状态/事件订阅随迁, 经注入 subscribeUpdates 挂 updateDiceEmojis) */
  getDiceEmojis(): string[] {
    return this.stickerOps.getDiceEmojis();
  }

  /** 订阅骰子白名单变化 (拉取成功与 updateDiceEmojis 事件均触发; 回调内勿做重活)。
   *  V166: 委托 TDLibSticker 域类 */
  onDiceEmojisChange(cb: (list: string[]) => void): void {
    this.stickerOps.onDiceEmojisChange(cb);
  }

  removeDiceEmojisChangeListener(cb: (list: string[]) => void): void {
    this.stickerOps.removeDiceEmojisChangeListener(cb);
  }

  /** R53 Y02b: 应用配置 (getApplicationConfig, td_api.tl:15989, "Returns application config,
   *  provided by the server. Can be called before authorization") — 需服务端往返, 网络恢复才返回,
   *  天然承担探活语义 (MainWindow.retryConnection 探活消费, 原直发 send 收敛, 超时 10s 保持原语义;
   *  返回值 JsonValue 调用方不消费, 仅用 Promise 完成/超时判定)。不用 getOption (tl:15453):
   *  本地读选项值可同步返回, 无网络往返, 无法探活。 */
  async getApplicationConfig(timeoutMs: number = 10000): Promise<Record<string, Object>> {
    return await this.send('getApplicationConfig', {}, timeoutMs);
  }

  /** 触发骰子白名单刷新 (幂等; 实现注释/解析形态见 TDLibSticker.refreshDiceEmojis — 事件订阅
   *  经注入 subscribeUpdates 挂 updateDiceEmojis, getApplicationConfig 拉取走 sendFn)。
   *  V166: 委托 TDLibSticker 域类 */
  refreshDiceEmojis(): void {
    this.stickerOps.refreshDiceEmojis();
  }

  // ==================== stake dice (R18B 38-5; getStakeDiceState td_api.h:52512, stakeDiceState :30718,
  // ==================== updateStakeDiceState :38711, inputMessageStakeDice :13788; V166 下沉 TDLibSticker.ets) ====================

  /** 当前 stake dice 状态 (同步返回缓存; null=不可用; EmojiPanel 初始渲染用)。
   *  V166: 委托 TDLibSticker 域类 (状态/事件订阅随迁, 经注入 subscribeUpdates 挂 updateStakeDiceState) */
  getStakeDiceStateCached(): TGStakeDiceState | null {
    return this.stickerOps.getStakeDiceStateCached();
  }

  /** 订阅 stake 状态变化 (前置查询成功与 updateStakeDiceState 事件均触发; 回调内勿做重活)。
   *  V166: 委托 TDLibSticker 域类 */
  onStakeDiceStateChange(cb: (s: TGStakeDiceState | null) => void): void {
    this.stickerOps.onStakeDiceStateChange(cb);
  }

  removeStakeDiceStateChangeListener(cb: (s: TGStakeDiceState | null) => void): void {
    this.stickerOps.removeStakeDiceStateChangeListener(cb);
  }

  /** 前置查询 stake dice 全局状态 (幂等; 实现注释见 TDLibSticker.refreshStakeDiceState —
   *  updateStakeDiceState 事件订阅 + getStakeDiceState 前置查询, 均经域类注入通道)。
   *  V166: 委托 TDLibSticker 域类 */
  refreshStakeDiceState(): void {
    this.stickerOps.refreshStakeDiceState();
  }

  /**
   * 发送 stake dice (sendMessage + inputMessageStakeDice, td_api.h:13788; 金额/state_hash 语义
   * 注释见 TDLibSticker.sendStakeDice — state_hash 来自域类前置查询缓存, 未查询/哈希为空抛错兜底)。
   * V166: 委托 TDLibSticker 域类
   */



  async sendStakeDice(chatId: number, stakeGramAmount: number,
    replyToMessageId: number = 0): Promise<Record<string, Object>> {
    return this.stickerOps.sendStakeDice(chatId, stakeGramAmount, replyToMessageId);
  }

  // ==================== GIF / 动画 (对应 Android AnimatedFileDrawable / MediaDataController savedGifs; V166 下沉 TDLibSticker.ets) ====================

  /** 已收藏 GIF 列表 (getSavedAnimations, td_api.h:52283 → Animations.animations[]; 返回形态
   *  注释见 TDLibSticker.getSavedAnimations)。V166: 委托 TDLibSticker 域类 */
  async getSavedAnimations(): Promise<Record<string, Object>> {
    return this.stickerOps.getSavedAnimations();
  }

  /** 收藏 GIF (addSavedAnimation, td_api.h:41985; animation 为 InputFile, 用 inputFileId 引用远端文件)。
   *  V166: 委托 TDLibSticker 域类 */
  async addSavedAnimation(fileId: number): Promise<Record<string, Object>> {
    return this.stickerOps.addSavedAnimation(fileId);
  }

  /** 取消收藏 GIF (removeSavedAnimation, td_api.h:55963)。V166: 委托 TDLibSticker 域类 */
  async removeSavedAnimation(fileId: number): Promise<Record<string, Object>> {
    return this.stickerOps.removeSavedAnimation(fileId);
  }

  /**
   * GIF 搜索 (G1.1 v4.0 核验修正): 对官方 @gif bot 发起 getInlineQueryResults。
   * TDLib schema (td_api.h:50157) 要求字段 bot_user_id (非 sender_chat_id)、
   * 方法名 getInlineQueryResults (非 inlineQuery)。@gif bot id 解析经域类内联
   * sendFn('searchPublicChat') 完成 (原 searchPublicChat 薄包装, 见 TDLibSticker.searchGifs)。
   * V166: 委托 TDLibSticker 域类
   */

  async searchGifs(chatId: number, query: string, offset: string = ''): Promise<Record<string, Object>> {
    return this.stickerOps.searchGifs(chatId, query, offset);
  }

  // ==================== V189: 通用 Inline bot (域2b #33, 06-deep-features-plan.md) ====================
  /** username→userId 缓存 (inline bot 解析, 防重复 searchPublicChat) */
  private inlineBotIdCache: Map<string, number> = new Map();

  /**
   * 解析 @username 对应的 bot userId (searchPublicChat → getChat → chatTypePrivate.user_id)。
   * 非 bot/解析失败返回 0 (调用方关闭面板)。
   */
  async resolveInlineBot(username: string): Promise<number> {
    const key = username.toLowerCase();
    if (this.inlineBotIdCache.has(key)) return this.inlineBotIdCache.get(key) ?? 0;
    try {
      const c = await this.searchPublicChat(username);
      const chatId = c['id'] !== undefined ? (c['id'] as number) : 0;
      if (chatId === 0) {   // 仅 0=未解析; 群/频道 chatId 恒负, 非私聊由下方 chatTypePrivate 判定拦截
        this.inlineBotIdCache.set(key, 0);
        return 0;
      }
      const chat = await this.send('getChat', { 'chat_id': chatId });
      const type = chat['type'] as Record<string, Object> | undefined;
      let userId = 0;
      if (type && type['@type'] === 'chatTypePrivate') {
        userId = type['user_id'] !== undefined ? (type['user_id'] as number) : 0;
      }
      if (userId > 0) {
        // 仅 bot 才启用 inline (非 bot 直接关闭, 避免无效请求)
        try {
          const u = await this.getUser(userId);
          const isBot = u['type'] !== undefined && (u['type'] as Record<string, Object>)['@type'] === 'userTypeBot';
          if (!isBot) userId = 0;
        } catch (e) {
          userId = 0;
        }
      }
      this.inlineBotIdCache.set(key, userId);
      return userId;
    } catch (e) {
      this.inlineBotIdCache.set(key, 0);
      return 0;
    }
  }

  /**
   * 查询 inline bot 结果 (getInlineQueryResults, tl:12828)。
   * ⚠️ 强约束: 响应 inline_query_id 为 int64, TDLib JSON 层以字符串序列化 (tl_json.h:29-30),
   *   必须原样字符串回传 sendInlineQueryResultMessage, 绝不 Number() 强转 (2^53 精度丢失 → 400)。
   */
  async getInlineBotResults(botUserId: number, chatId: number, query: string, offset: string = ''): Promise<Record<string, Object>> {
    return await this.msgOps.getInlineBotResults(botUserId, chatId, query, offset);
  }
  async sendInlineBotResult(chatId: number, queryId: string, resultId: string,
    replyToMessageId: number = 0, silent: boolean = false): Promise<Record<string, Object>> {
    const params: Record<string, Object> = {
      'chat_id': chatId,
      'query_id': queryId,
      'result_id': resultId,
      'hide_via_bot': false,
    };
    const options: Record<string, Object> = {
      '@type': 'messageSendOptions',
      'disable_notification': silent,
      'from_background': false,
    };
    params['options'] = options;
    if (replyToMessageId > 0) {
      const replyTo: Record<string, Object> = {
        '@type': 'inputMessageReplyToMessage',
        'message_id': replyToMessageId,
      };
      params['reply_to'] = replyTo;
    }
    return await this.send('sendInlineQueryResultMessage', params);
  }

  // ==================== 文件下载 (mediaFileRef.tdFileId) ====================

  /** R54 D1: offset/limit 透传 (流式窗口分段拉取; 默认 0/0 = 全量下载, 行为不变) */
  async downloadFile(fileId: number, priority: number = 1, offset: number = 0, limit: number = 0): Promise<Record<string, Object>> {
    return await this.fileOps.downloadFile(fileId, priority, offset, limit);
  }
  async cancelDownloadFile(fileId: number, onlyIfPending: boolean = false): Promise<void> {
    await this.fileOps.cancelDownloadFile(fileId, onlyIfPending);
  }
  async deleteFile(fileId: number): Promise<void> {
    await this.fileOps.deleteFile(fileId);
  }
  async getFile(fileId: number): Promise<Record<string, Object>> {
    return await this.fileOps.getFile(fileId);
  }
  async getMapThumbnailFile(latitude: number, longitude: number, zoom: number = 16,
    width: number = 320, height: number = 180, scale: number = 2,
    chatId: number = 0): Promise<Record<string, Object>> {
    return await this.fileOps.getMapThumbnailFile(latitude, longitude, zoom, width, height, scale, chatId);
  }
  async getStorageStatistics(): Promise<Record<string, Object>> {
    return await this.send('getStorageStatisticsFast', {});
  }

  /** 查询全量存储统计 (getStorageStatistics; 返回 storageStatistics 含 by_chat/by_file_type 明细) */
  async getStorageStatisticsDetail(): Promise<Record<string, Object>> {
    return await this.send('getStorageStatistics', { 'chat_limit': 100 });
  }

  /**
   * 优化存储/清除缓存 (optimizeStorage)。
   * R18 44-1/2/3: 按勾选分类 file_types 清理 +
   * ttl 消费 keepMediaDays 保留窗口 + return_deleted_file_statistics=true 释放量反馈。
   * @param fileTypes 待清理 fileType '@type' 列表 (空列表=全量兜底 ALL_CACHE_TYPES, TDLib 保留必要文件)
   * @param ttlSeconds 保留窗口秒数 (0=不限时)
   * @param chatIds 定向清理的会话 id 列表 (空=全会话; R40 FIX-16 透传 chat_ids,
   *                供「按会话清理」入口; 默认空数组保持原全量语义零行为变化)
   */
  async clearStorageCache(fileTypes: string[] = [], ttlSeconds: number = 0, chatIds: number[] = []): Promise<Record<string, Object>> {
    // 空列表显式补全 ALL_CACHE_TYPES: TDLib 空 file_types 默认排除缩略图/头像/贴纸/壁纸
    // (td_api.tl optimizeStorage: "By default, all types except thumbnails, profile photos,
    // stickers and wallpapers are deleted"), 设置页"全部清除"语义要求覆盖全部可清理类型
    const types: string[] = fileTypes.length > 0 ? fileTypes : TDLibService.ALL_CACHE_TYPES;
    const fileTypesPayload: Record<string, Object>[] = types.map((t: string): Record<string, Object> => ({ '@type': t }));
    return await this.send('optimizeStorage', {
      'size': 0,
      'ttl': ttlSeconds,
      'count': 0,
      'immunity_delay': 1,
      'file_types': fileTypesPayload,
      'chat_ids': chatIds,
      'exclude_chat_ids': [],
      'return_deleted_file_statistics': true,
      'chat_limit': 100,
    });
  }

  /** 全量可清理缓存类型 (td_api.h fileType* 子类; 与设置页分类集合一致, 含视频消息/头像/缩略图/贴纸;
   *  R52 X22 (F048 P3): 补 fileTypeSecret (密聊媒体)/fileTypeUnknown (未知兜底),
   *  与 DataStoragePanel.categoriesSpec「其他」分类对齐 — clearChats 空 fileTypes 兜底不再漏这两类) */
  private static readonly ALL_CACHE_TYPES: string[] = [
    'fileTypePhoto', 'fileTypeVideo', 'fileTypeVideoNote', 'fileTypeDocument', 'fileTypeVoiceNote',
    'fileTypeAudio', 'fileTypeAnimation', 'fileTypeProfilePhoto', 'fileTypeThumbnail', 'fileTypeSticker',
    'fileTypeSecret', 'fileTypeUnknown',
  ];

  // ==================== 自动下载策略云端同步 (FIX-46-6, setAutoDownloadSettings tl:-353671948) ====================

  /**
   * 自动下载策略推送云端 (FIX-46-6): 把 AppConfig 本地三开关 (photo/video/file) + 三档大小阈值
   * + 仅 WiFi 映射为 TDLib autoDownloadSettings 载荷, 按网络类型调 setAutoDownloadSettings。
   * 载荷字段对照 td_api.h autoDownloadSettings (tl:991433696):
   *   is_auto_download_enabled / max_photo_file_size(int32) / max_video_file_size(int53)
   *   / max_other_file_size(int53) / video_upload_bitrate / preload_large_videos
   *   / preload_next_audio / preload_stories / use_less_data_for_calls
   * 映射规则 (本端语义 → 云端字段):
   *   - 云端总开关 = 三媒体类型开关任一开启 (全关 → 所有网络类型 is_auto_download_enabled=false)
   *   - 媒体类型开关 false → 对应 size 上限取 1 字节: 云端无"禁用"字段, 且 0 语义为"全部下载"
   *     (与本端 R11 决策"0=不限制"一致), 禁用不能用 0, 以 1 字节近似禁绝
   *   - 媒体类型开关 true → size 上限 = 本端阈值 MB×1024×1024 (0=不限制 → 云端 0=全部下载, 语义直接对齐)
   *   - 仅 WiFi → WiFi 档写入完整策略, 移动/漫游/其他档写入总开关 false
   * 未映射字段取 TDLib 保守默认: preload_next_audio=true (语音/音乐连播预载),
   * preload_large_videos=false / preload_stories=false (省流量), use_less_data_for_calls=false,
   * video_upload_bitrate=0 (不限上传码率)。
   * 联动: 调用点属 features/settings 域 (DataStoragePanel.saveSetting 保存 autoDownload*
   * 后 fire-and-forget 调用) 与登录成功就绪 (可选, 见 report-R18-fix-46-6 联动待办)。
   */
  async syncAutoDownloadSettingsToCloud(): Promise<void> {
    const cfg = AppConfig.getInstance();
    const photoOn: boolean = cfg.autoDownloadPhoto;
    const videoOn: boolean = cfg.autoDownloadVideo;
    const fileOn: boolean = cfg.autoDownloadFile;
    const anyOn: boolean = photoOn || videoOn || fileOn;
    const wifiOnly: boolean = cfg.autoDownloadWifiOnly;

    // 单网络类型档位载荷 (enabled=false 时 TDLib 只读总开关, 阈值字段仍填保持载荷完整)
    const buildSettings = (enabled: boolean): Record<string, Object> => {
      return {
        '@type': 'autoDownloadSettings',
        'is_auto_download_enabled': enabled,
        'max_photo_file_size': photoOn ? cfg.autoDownloadPhotoMaxMB * 1024 * 1024 : 1,
        'max_video_file_size': videoOn ? cfg.autoDownloadVideoMaxMB * 1024 * 1024 : 1,
        'max_other_file_size': fileOn ? cfg.autoDownloadFileMaxMB * 1024 * 1024 : 1,
        'video_upload_bitrate': 0,
        'preload_large_videos': false,
        'preload_next_audio': true,
        'preload_stories': false,
        'use_less_data_for_calls': false,
      };
    };

    // 网络类型分组 (tdesktop 按 WiFi/移动/漫游/其他四档下发; networkTypeNone 不设置):
    // networkType* 均为无参对象 (td_api.h tl:21902/21874/21888/21916), '@type' 字面量动态取值
    const wifiTypes: string[] = ['networkTypeWiFi'];
    const mobileTypes: string[] = ['networkTypeMobile', 'networkTypeMobileRoaming', 'networkTypeOther'];
    const apply = async (types: string[], settings: Record<string, Object>): Promise<void> => {
      for (const t of types) {
        await this.send('setAutoDownloadSettings', { 'settings': settings, 'type': { '@type': t } as Record<string, Object> });
      }
    };
    await apply(wifiTypes, buildSettings(anyOn));
    await apply(mobileTypes, buildSettings(anyOn && !wifiOnly));
  }

  // ==================== 消息操作 (对应 messages.editMessage / deleteMessages / pinMessage) ====================

  /** 编辑文本消息 (editMessageText, tl:11779)。
   *  R56 C5: 追加可选 entities/linkPreviewOptions (History 富文本编辑 + 预览保留收敛,
   *  默认空数组/null 行为不变) — 原 History 自拼第二份 editMessageText 载荷 (含
   *  link_preview_options 特化), 字段修正需双改 */
  async editMessageText(chatId: number, messageId: number, text: string, entities: Object[] = [],
    linkPreviewOptions: TDLinkPreviewOptions | null = null): Promise<void> {
    const formatted: Record<string, Object> = { '@type': 'formattedText', 'text': text, 'entities': entities };
    const content: Record<string, Object> = { '@type': 'inputMessageText', 'text': formatted };
    // R29-17-2: 编辑预览控制 (tdesktop WebPageDraft.manual 语义) — 与 sendMessage 同款
    // linkPreviewOptions 构造 (buildLinkPreviewOptions), 未提供时省略字段走服务端默认
    if (linkPreviewOptions !== null) {
      content['link_preview_options'] = this.buildLinkPreviewOptions(linkPreviewOptions);
    }
    await this.send('editMessageText', {
      'chat_id': chatId,
      'message_id': messageId,
      'input_message_content': content,
    });
  }

  /**
   * H14: 编辑媒体消息 caption (editMessageMedia, tl:12188)。
   * 用原文件 inputFileId 引用 (不重新上传); kind 为 MessageType 数值 (1=Photo 2=Video 3=Audio 其余=Document)
   * R56 C5: 追加可选 entities (History 富文本 caption 收敛, 默认 [] 行为不变) — 原 History
   * 自拼第二份 editMessageMedia 载荷 (含实体透传), 与 MediaViewer.onEditDone 第三份载荷三处重复
   */
  async editMessageMediaCaption(chatId: number, messageId: number, caption: string, kind: number,
    fileId: number, width: number, height: number, duration: number, entities: Object[] = []): Promise<void> {
    const formatted: Record<string, Object> = { '@type': 'formattedText', 'text': caption, 'entities': entities };
    const inputFile: Record<string, Object> = { '@type': 'inputFileId', 'id': fileId };
    let content: Record<string, Object>;
    if (kind === 1) {
      // Photo (tl:6024 inputPhoto)
      const inputPhoto: Record<string, Object> = {
        '@type': 'inputPhoto', 'photo': inputFile, 'width': width, 'height': height,
      };
      content = {
        '@type': 'inputMessagePhoto', 'photo': inputPhoto, 'caption': formatted, 'has_spoiler': false,
      };
    } else if (kind === 2) {
      // Video (tl:6035 inputVideo)
      const inputVideo: Record<string, Object> = {
        '@type': 'inputVideo', 'video': inputFile, 'duration': duration,
        'width': width, 'height': height, 'supports_streaming': true,
      };
      content = {
        '@type': 'inputMessageVideo', 'video': inputVideo, 'caption': formatted, 'has_spoiler': false,
      };
    } else if (kind === 3) {
      // Audio (R50 A6, F09 邻域观察项 d): inputAudio 同 editMessageMediaReplace kind=3
      // (本文件 :3405-3412) 与 History.ets:4096 (F09) 同款结构; duration 秒 — messageAudio.duration
      // 原生单位 (F09 §2.4 核对), 调用方传 m.mediaDuration 直接透传; 原 kind=3 落 Document 分支
      // → inputMessageDocument 对音频消息 400 (F09 报告 §5.1)
      const inputAudio: Record<string, Object> = {
        '@type': 'inputAudio', 'audio': inputFile, 'duration': duration,
      };
      content = {
        '@type': 'inputMessageAudio', 'audio': inputAudio, 'caption': formatted,
      };
    } else {
      // Document (tl:6008 inputDocument)
      const inputDocument: Record<string, Object> = {
        '@type': 'inputDocument', 'document': inputFile, 'disable_content_type_detection': false,
      };
      content = {
        '@type': 'inputMessageDocument', 'document': inputDocument, 'caption': formatted,
      };
    }
    await this.send('editMessageMedia', {
      'chat_id': chatId,
      'message_id': messageId,
      'input_message_content': content,
    });
  }

  /**
   * R10-14-1: 媒体替换 (editMessageMedia tl:12188) — 以本地新文件替换消息媒体内容。
   * 载荷类对齐 td_api.tl: inputMessagePhoto/Video/Audio/Document (tl:6024/6035/6003/6008
   * 输入包装, H1c 同 sendMedia 结构)。
   * kind: MessageType 数值 (1=Photo 2=Video 3=Audio 其余=Document, 对齐 editMessageMediaCaption)。
   * 相册内单条消息同样适用: 相册每成员是独立 message_id, 载荷结构不变 (替换仅作用于该条)。
   * filePath 须为沙箱物理路径: inputFileLocal 需 realpath 校验 (FileLoaderUtils.cpp:273),
   * Picker 临时授权 URI 须先拷贝沙箱 (R2-C05 同先例)。
   * caption 为替换后的最终值: TDLib 无"保留原 caption"选项, 调用方需自行携带原 caption
   * (空串=清空 caption, 与 sendMedia 发送语义一致; MediaViewer:620 同款先例)。
   * photo 走 preprocessPhoto (EXIF 归一 + 大图压缩, 与发送链路同管线, H12);
   * photo/video/audio 探测宽高/时长 (inputPhoto.width/height、inputVideo.duration/width/height、
   * inputAudio.duration 必填, 失败降级 0)。
   * 返回 TDLib 的 message 对象; 编辑成功依赖服务端 updateMessageContent 回灌刷新本地消息。
   */
  async editMessageMediaReplace(chatId: number, messageId: number, kind: number, filePath: string,
    caption: string, hasSpoiler: boolean = false): Promise<Record<string, Object>> {
    const formatted: Record<string, Object> = { '@type': 'formattedText', 'text': caption, 'entities': [] };
    let inputFile: Record<string, Object>;
    let prepared: string = '';   // R40 FIX-11-1: preprocessPhoto 产物 (send_<ts>.jpg) 登记, 替换成功后清理
    let content: Record<string, Object>;
    if (kind === 1) {
      // Photo: 预处理后探测宽高回填 inputPhoto (H1c 必填字段)
      prepared = await this.preprocessPhoto(filePath);
      inputFile = { '@type': 'inputFileLocal', 'path': prepared };
      const dims = await this.probeImageSize(prepared);
      const inputPhoto: Record<string, Object> = {
        '@type': 'inputPhoto', 'photo': inputFile, 'width': dims[0], 'height': dims[1],
      };
      content = {
        '@type': 'inputMessagePhoto', 'photo': inputPhoto, 'caption': formatted, 'has_spoiler': hasSpoiler,
      };
    } else if (kind === 2) {
      // Video: inputVideo.duration/width/height 必填, AVPlayer 探测 (tl:5775, 同 sendMedia)
      const meta = await this.probeVideoMeta(filePath);
      inputFile = { '@type': 'inputFileLocal', 'path': filePath };
      const inputVideo: Record<string, Object> = {
        '@type': 'inputVideo', 'video': inputFile,
        'duration': Math.max(0, Math.round(meta[2] / 1000)),
        'width': meta[0], 'height': meta[1], 'supports_streaming': true,
      };
      content = {
        '@type': 'inputMessageVideo', 'video': inputVideo, 'caption': formatted, 'has_spoiler': hasSpoiler,
      };
    } else if (kind === 3) {
      // Audio: inputAudio.duration 必填 (毫秒), AVPlayer 探测; 失败降级 0
      const meta = await this.probeVideoMeta(filePath);
      inputFile = { '@type': 'inputFileLocal', 'path': filePath };
      const inputAudio: Record<string, Object> = {
        '@type': 'inputAudio', 'audio': inputFile, 'duration': Math.max(0, Math.round(meta[2] / 1000)),
      };
      content = { '@type': 'inputMessageAudio', 'audio': inputAudio, 'caption': formatted };
    } else {
      // Document (含其余类型兜底)
      inputFile = { '@type': 'inputFileLocal', 'path': filePath };
      const inputDocument: Record<string, Object> = {
        '@type': 'inputDocument', 'document': inputFile, 'disable_content_type_detection': false,
      };
      content = { '@type': 'inputMessageDocument', 'document': inputDocument, 'caption': formatted };
    }
    const result: Record<string, Object> = await this.send('editMessageMedia', {
      'chat_id': chatId,
      'message_id': messageId,
      'input_message_content': content,
    });
    // R40 FIX-11-1: 媒体替换成功 → 同样清理 send_<ts>.jpg 预处理产物 (与 sendMedia 同范式,
    // R39 FIX-31 G1); 失败保留; 原图直传 (prepared === filePath) 不删
    if (prepared.length > 0 && prepared !== filePath) {
      try {
        fs.unlinkSync(prepared);
      } catch (e) {
        // 文件已被系统缓存策略回收/不存在, 忽略
      }
    }
    return result;
  }

  /** R2-C01: 获取/创建 Saved Messages 聊天 (TDLib 无 createSavedMessagesChat 方法,
   *  td_api.tl:9488 官方注释指示: getOption("my_id") 取本人 user_id 后 createPrivateChat)。
   *  返回 Chat 对象, 语义与原假方法一致; 未登录/my_id 缺失时抛错由调用方兜底。 */
  async createSavedMessagesChat(): Promise<Record<string, Object>> {
    // getOption("my_id") tl:15453 → optionValueInteger.value (int64 → TDLib JSON 恒序列化为
    // 字符串, 见 Dialogs.ets:533 同型解析); R56 C9 收敛至 getMyUserIdCached
    const myId = await this.getMyUserIdCached();
    // createPrivateChat(user_id:int53, force:Bool) tl:13111; force=false: 会话已存在直接返回
    return await this.send('createPrivateChat', { 'user_id': myId, 'force': false });
  }

  /** 转发消息 (forwardMessages, TDLib schema: chat_id/topic_id/from_chat_id/message_ids/options/send_copy/remove_caption)。
   *  R56 C16: 追加可选 silent/scheduleTs (ForwardPanel 静音/定时转发收敛, 默认 0/false 行为不变);
   *  统一 message_ids 升序 (R2-C07: TDLib 要求严格递增, 乱序 400 整批失败; slice 复制防改动调用方数组) */
  async forwardMessages(
    fromChatId: number,
    messageIds: number[],
    toChatId: number,
    asCopy: boolean = false,
    removeCaption: boolean = false,
    silent: boolean = false,
    scheduleTs: number = 0,
  ): Promise<Record<string, Object>> {
    const ids: Object[] = messageIds.slice().sort((a: number, b: number): number => a - b)
      .map((id: number) => id as Object);
    const options: Record<string, Object> = {
      '@type': 'messageSendOptions',
      'disable_notification': silent,
      'from_background': false,
      'protect_content': false,
    };
    if (scheduleTs > 0) {
      // td_api.tl:5821 messageSchedulingStateSendAtDate (send_date 为 unix 秒)
      const sched: Record<string, Object> = {
        '@type': 'messageSchedulingStateSendAtDate',
        'send_date': scheduleTs,
        'repeat_period': 0,
      };
      options['scheduling_state'] = sched;
    }
    return await this.send('forwardMessages', {
      'chat_id': toChatId,
      'from_chat_id': fromChatId,
      'message_ids': ids,
      'options': options,
      'send_copy': asCopy,
      'remove_caption': removeCaption,
    });
  }

  /** 删除消息 (deleteMessages) */
  async deleteMessages(chatId: number, messageIds: number[], revoke: boolean = true): Promise<void> {
    await this.msgOps.deleteMessages(chatId, messageIds, revoke);
  }
  async pinMessage(chatId: number, messageId: number, disableNotification: boolean = false,
    onlyForSelf: boolean = false): Promise<void> {
    await this.msgOps.pinMessage(chatId, messageId, disableNotification, onlyForSelf);
  }
  async unpinMessage(chatId: number, messageId: number): Promise<void> {
    await this.msgOps.unpinMessage(chatId, messageId);
  }
  async sendChatAction(chatId: number, actionType: string, progress: number = -1): Promise<void> {
    if (actionType.length === 0) {
      await this.send('sendChatAction', { 'chat_id': chatId, 'action': null });
      return;
    }
    const action: Record<string, Object> = { '@type': actionType };
    if (progress >= 0) {
      action['progress'] = progress;
    }
    await this.send('sendChatAction', { 'chat_id': chatId, 'action': action });
  }

  /**
   * 38-7: 上报「正在玩游戏」动作 (chatActionStartPlayingGame, td_api.h:4144 — 无字段,
   * td_api.tl:6292 官方注释 "The user has started to play a game")。
   * 调用时机: 用户从消息行 game 按钮/GameBubble 开始游戏时 (打开游戏页前) 上报一次 —
   * 对方标题/列表状态显示「正在玩游戏」; 动作服务端 5s 自动过期, 无需主动取消
   * (与 49-3 typing 取消语义不同: 游戏无「停止游戏」动作, tdesktop 同款一次上报)。
   */
  async reportPlayingGame(chatId: number): Promise<void> {
    await this.send('sendChatAction', {
      'chat_id': chatId,
      'action': { '@type': 'chatActionStartPlayingGame' } as Record<string, Object>,
    });
  }

  /** 设置/取消表情回应 (用户侧 API, R8 修正):
   *  - 添加: addMessageReaction (tl:41669) — 原实现误用 bot-only setMessageReactions (tl:60866), 用户加反应真机必失败
   *  - 自定义表情 (R12 15-5): customEmojiId 非空 → reactionTypeCustomEmoji{custom_emoji_id}
   *    (td_api.h:27707, int64 须以 string 原样传输, Number 转换超 2^53 丢精度)
   *  - 取消 (emoji='' 且 customEmojiId=''): 经 getOption(my_id) 反查自身已加反应, 逐个 removeMessageReaction (tl:55719, 需 reaction_type)
   *  陷阱: getMessageAddedReactions 返回全部反应者, 必须按 sender_id.user_id == selfId 过滤, 否则会误删他人反应 */
  async setMessageReaction(chatId: number, messageId: number, emoji: string, isBig: boolean = false,
                           customEmojiId: string = ''): Promise<void> {
    if (emoji !== '' || customEmojiId !== '') {
      // 自定义表情优先 (调用方 custom 路径 emoji 恒空串); reaction_type 载荷按 td_api.h:41669 核对
      const reactionType: Record<string, Object> = customEmojiId !== ''
        ? { '@type': 'reactionTypeCustomEmoji', 'custom_emoji_id': customEmojiId }
        : { '@type': 'reactionTypeEmoji', 'emoji': emoji };
      await this.send('addMessageReaction', {
        'chat_id': chatId,
        'message_id': messageId,
        'reaction_type': reactionType,
        'is_big': isBig,
      });
      return;
    }
    // R56 C9: 收敛至 getMyUserIdCached (optionValueInteger.value 为 int64 (tl:8793) →
    // TDLib JSON 恒序列化为字符串, 须 Number 归一后再与 sender user_id (int53 数字) 比较,
    // 否则取消反应分支恒不命中 (R33 回归修正))
    const selfId: number = await this.getMyUserIdCached();
    const added = await this.send('getMessageAddedReactions', {
      'chat_id': chatId, 'message_id': messageId, 'offset': '', 'limit': 50,
    }) as Record<string, Object>;
    const reactions = (added['reactions'] ?? []) as Record<string, Object>[];
    for (const r of reactions) {
      const sid = ((r['sender_id'] ?? {}) as Record<string, Object>)['user_id'] ?? 0;
      if (sid === selfId && r['type'] !== undefined) {
        await this.send('removeMessageReaction', {
          'chat_id': chatId, 'message_id': messageId, 'reaction_type': r['type'],
        });
      }
    }
  }

  /** 拉取收藏夹标签 (getSavedMessagesTags, td_api.h:52307; saved_messages_topic_id=0=整个收藏夹,
   *  非 Premium 返回空 tags)。SavedTagsPicker.fetchSavedTags / HistoryPanel 收藏夹搜索 chip 消费,
   *  原直发 send 收敛 (第 3 波 P1)。 */
  async getSavedMessagesTags(): Promise<Record<string, Object>> {
    return await this.send('getSavedMessagesTags', { 'saved_messages_topic_id': 0 });
  }

  /** 命名/重命名收藏夹标签 (setSavedMessagesTagLabel, td_api.h:61426; label 0-12 字符, 空串=删除名)。
   *  reactionType 载荷与 setMessageReaction 同源构造 (custom emoji int64 以 string 传输)。
   *  SavedTagsPicker.createTag 消费, 原直发 send 收敛 (第 3 波 P1)。 */
  async setSavedMessagesTagLabel(emoji: string, customEmojiId: string, label: string): Promise<void> {
    const tag: Record<string, Object> = customEmojiId !== ''
      ? { '@type': 'reactionTypeCustomEmoji', 'custom_emoji_id': customEmojiId }
      : { '@type': 'reactionTypeEmoji', 'emoji': emoji };
    await this.send('setSavedMessagesTagLabel', { 'tag': tag, 'label': label });
  }

  /** R53 Y02b: 拉取 emoji 反应动画贴纸 (getEmojiReaction, td_api.h:49376 → emojiReaction
   *  appear_animation/activate_animation, 均为 sticker; 部分反应仅提供其一)。
   *  TGReactionsRow.fetchEmojiReactionTgs 消费, 原直发 send 收敛。 */
  async getEmojiReaction(emoji: string): Promise<Record<string, Object>> {
    return await this.msgOps.getEmojiReaction(emoji);
  }
  async removeMessageReaction(chatId: number, messageId: number, emoji: string = '',
    customEmojiId: string = ''): Promise<void> {
    const reactionType: Record<string, Object> = customEmojiId !== ''
      ? { '@type': 'reactionTypeCustomEmoji', 'custom_emoji_id': customEmojiId }
      : { '@type': 'reactionTypeEmoji', 'emoji': emoji };
    await this.send('removeMessageReaction', {
      'chat_id': chatId,
      'message_id': messageId,
      'reaction_type': reactionType,
    });
  }

  /** R53 Y02b: 删除指定发送者的反应 (deleteMessageReactionsFromSender, td_api.h:45204,
   *  sender_id 为 MessageSender 多态 — senderUserId<0 视为会话 (messageSenderChat), ≥0 视为用户)。
   *  ReactionListPanel.removeReaction 消费, 原直发 send 自拼 sender_id 收敛 (R12 15-3:
   *  会话反应者行以负伪 id 表示, 调用方按 CHAT_PSEUDO_OFFSET 反解真实 chat_id 后传入)。 */
  async deleteMessageReactionsFromSender(chatId: number, messageId: number, senderUserId: number): Promise<void> {
    await this.msgOps.deleteMessageReactionsFromSender(chatId, messageId, senderUserId);
  }
  async readAllChatReactions(chatId: number): Promise<void> {
    await this.msgOps.readAllChatReactions(chatId);
  }
  async readAllChatPollVotes(chatId: number): Promise<void> {
    await this.msgOps.readAllChatPollVotes(chatId);
  }
  async openChat(chatId: number): Promise<void> {
    await this.send('openChat', { 'chat_id': chatId });
  }

  /** 通知 TDLib 会话已关闭 (tl:13021 closeChat{chat_id})。语义 (MessagesManager.cpp
   *  close_dialog): open_count 引用计数 -1; 归零时立即 flush 草稿/已读上报并调度
   *  消息卸载释放内存。与 openChat 成对调用。失败静默。 */
  async closeChat(chatId: number): Promise<void> {
    await this.send('closeChat', { 'chat_id': chatId });
  }

  /** 重发失败消息 (tl:12111 resendMessages{chat_id, message_ids})。语义
   *  (MessagesManager.cpp resend_messages:25016): 仅对 messageSendingStateFailed 且
   *  can_retry=true 且超过 retry_after 的消息生效 (否则 400 报错); 原消息删除重建 —
   *  驱动 updateDeleteMessages(旧 id) + updateNewMessage(新临时 id) 双事件, 新消息
   *  随 updateMessageSendSucceeded 回执落位。返回 Messages (新 id 列表, 一般用不到 —
   *  update 事件已驱动 UI)。 */
  async resendMessages(chatId: number, messageIds: number[]): Promise<void> {
    await this.msgOps.resendMessages(chatId, messageIds);
  }
  async getMessageAddedReactions(chatId: number, messageId: number, emoji: string, offset: string = '', limit: number = 50,
                                 customEmojiId: string = ''): Promise<Record<string, Object>> {
    return await this.msgOps.getMessageAddedReactions(chatId, messageId, emoji, offset, limit, customEmojiId);
  }
  async getMessageAvailableReactions(chatId: number, messageId: number, rowSize: number = 8): Promise<Record<string, Object>> {
    return await this.msgOps.getMessageAvailableReactions(chatId, messageId, rowSize);
  }
  async setChatAvailableReactions(chatId: number, availableReactions: Record<string, Object>): Promise<void> {
    return this.chatOps.setChatAvailableReactions(chatId, availableReactions);
  }


  /** R31 23-4: 获取 LoginUrl 按钮信息 (getLoginUrlInfo, tl:12790-12794)。
   *  用户按下 inlineKeyboardButtonTypeLoginUrl 按钮时调用; 返回 LoginUrlInfo (tl:3816-3826):
   *   - loginUrlInfoOpen{url, skip_confirmation} — 直接打开 (url 已带授权参数)
   *   - loginUrlInfoRequestConfirmation{url, domain, bot_user_id, request_write_access} —
   *     需先弹确认框 (展示域名/bot 与写权限声明), 用户同意后才可打开 url
   *  方法返回错误时, 按钮必须按普通 URL 按钮处理 (tl:12797)。 */
  async getLoginUrlInfo(chatId: number, messageId: number, buttonId: number): Promise<Record<string, Object>> {
    return await this.authOps.getLoginUrlInfo(chatId, messageId, buttonId);
  }
  async toggleChatPinned(chatId: number, pinned: boolean): Promise<void> {
    return this.chatOps.toggleChatPinned(chatId, pinned);
  }
  /** V167: 委托 TDLibChatOps 域类 (network/TDLibChatOps.ets) — 标记会话已读 (TDLib 无 markChatAsRead, 用 viewMessages 配合 last_message 实现) */
  async markChatAsRead(chatId: number): Promise<void> {
    return this.chatOps.markChatAsRead(chatId);
  }
  /** V167: 委托 TDLibChatOps 域类 (network/TDLibChatOps.ets) — 标记/取消标记未读 */
  async toggleChatUnread(chatId: number, unread: boolean): Promise<void> {
    return this.chatOps.toggleChatUnread(chatId, unread);
  }
  /** V167: 委托 TDLibChatOps 域类 (network/TDLibChatOps.ets) — 归档/取消归档会话 (H1d schema 对齐: addChatToList, tl:13151; setChatChatList 不存在) */
  async toggleChatArchived(chatId: number, archived: boolean): Promise<void> {
    return this.chatOps.toggleChatArchived(chatId, archived);
  }
  /** V167: 委托 TDLibChatOps 域类 (network/TDLibChatOps.ets) — 删除会话 (leave+delete) */
  async deleteChat(chatId: number): Promise<void> {
    return this.chatOps.deleteChat(chatId);
  }
  /** V167: 委托 TDLibChatOps 域类 (network/TDLibChatOps.ets) — 退出群组/退订频道 (leaveChat, 保留会话历史, 可重新加入) */
  async leaveChat(chatId: number): Promise<void> {
    return this.chatOps.leaveChat(chatId);
  }
  /** V167: 委托 TDLibChatOps 域类 (network/TDLibChatOps.ets) — 设置会话草稿 (setChatDraftMessage, 空文本=清除草稿)。 */
  async setChatDraft(chatId: number, text: string, replyToMessageId?: number): Promise<void> {
    return this.chatOps.setChatDraft(chatId, text, replyToMessageId);
  }
  /** V167: 委托 TDLibChatOps 域类 (network/TDLibChatOps.ets) — 设置会话通知 (mute_for=0 开启通知, >0 静音秒数) */
  async setChatMuteFor(chatId: number, muteForSeconds: number): Promise<void> {
    return this.chatOps.setChatMuteFor(chatId, muteForSeconds);
  }
  /** V167: 委托 TDLibChatOps 域类 (network/TDLibChatOps.ets) — 查看会话是否静音 (getChat → notification_settings.mute_for) */
  async isChatMuted(chatId: number): Promise<boolean> {
    return this.chatOps.isChatMuted(chatId);
  }
  /** V167: 委托 TDLibChatOps 域类 (network/TDLibChatOps.ets) — 读取会话级通知细项 (48-9/48-13: getChat 内嵌 notification_settings, tl:6666)。 */
  async getChatNotificationDetails(chatId: number): Promise<ChatNotificationDetail> {
    return this.chatOps.getChatNotificationDetails(chatId);
  }
  /** V167: 委托 TDLibChatOps 域类 (network/TDLibChatOps.ets) — 写会话级通知细项 (48-9/48-13: setChatNotificationSettings, tl:59884)。 */
  async setChatNotificationDetails(chatId: number, partial: ChatNotificationDetail): Promise<void> {
    return this.chatOps.setChatNotificationDetails(chatId, partial);
  }
  /** V167: 委托 TDLibChatOps 域类 (network/TDLibChatOps.ets) — 创建基本群 (createNewBasicGroupChat) */
  async createBasicGroup(userIds: number[], title: string): Promise<Record<string, Object>> {
    return this.chatOps.createBasicGroup(userIds, title);
  }
  /** V167: 委托 TDLibChatOps 域类 (network/TDLibChatOps.ets) — 创建超级群/频道 (createNewSupergroupChat)。isChannel=true 创建频道。 */
  async createSupergroup(title: string, isChannel: boolean): Promise<Record<string, Object>> {
    return this.chatOps.createSupergroup(title, isChannel);
  }
  /** V167: 委托 TDLibChatOps 域类 (network/TDLibChatOps.ets) — 创建邀请链接 (createChatInviteLink)。 */
  async createChatInviteLink(chatId: number, name: string = '', expirationDate: number = 0,
    memberLimit: number = 0, createsJoinRequest: boolean = false): Promise<Record<string, Object>> {
    return this.chatOps.createChatInviteLink(chatId, name, expirationDate, memberLimit, createsJoinRequest);
  }
  /** V167: 委托 TDLibChatOps 域类 (network/TDLibChatOps.ets) — 撤销邀请链接 (revokeChatInviteLink) */
  async revokeChatInviteLink(chatId: number, inviteLink: string): Promise<void> {
    return this.chatOps.revokeChatInviteLink(chatId, inviteLink);
  }
  /** V167: 委托 TDLibChatOps 域类 (network/TDLibChatOps.ets) — 获取群组成员 (H1e schema 对齐: getChatMembers 已删除, 按类型分发 searchChatMembers, tl:13428) */
  async getChatMembers(chatId: number, limit: number = 100, query: string = '', offset: number = 0): Promise<Record<string, Object>> {
    return this.chatOps.getChatMembers(chatId, limit, query, offset);
  }
  /** V167: 委托 TDLibChatOps 域类 (network/TDLibChatOps.ets) — 获取群组成员 (管理员过滤器, H1e: 同 getChatMembers 分发) */
  async getChatAdministrators(chatId: number): Promise<Record<string, Object>> {
    return this.chatOps.getChatAdministrators(chatId);
  }
  /** V167: 委托 TDLibChatOps 域类 (network/TDLibChatOps.ets) — 添加成员 (私聊群: setChatMemberStatus 为 member; 超大群需要邀请链接) */
  async addChatMember(chatId: number, userId: number): Promise<void> {
    return this.chatOps.addChatMember(chatId, userId);
  }
  /** V167: 委托 TDLibChatOps 域类 (network/TDLibChatOps.ets) — 移除成员 (setChatMemberStatus 为 left) */
  async removeChatMember(chatId: number, userId: number): Promise<void> {
    return this.chatOps.removeChatMember(chatId, userId);
  }
  /** V167: 委托 TDLibChatOps 域类 (network/TDLibChatOps.ets) — H11: 封禁成员 (chatMemberStatusBanned{banned_until_date}, tl:2499; untilDate=0 永久) */
  async banChatMember(chatId: number, userId: number, untilDate: number = 0): Promise<void> {
    return this.chatOps.banChatMember(chatId, userId, untilDate);
  }
  /** V167: 委托 TDLibChatOps 域类 (network/TDLibChatOps.ets) — R18-3: 限制成员 (chatMemberStatusRestricted{is_member, restricted_until_date, permissions}, */
  async restrictChatMember(chatId: number, userId: number, permissions: Record<string, Object>,
    untilDate: number = 0, isMember: boolean = true): Promise<void> {
    return this.chatOps.restrictChatMember(chatId, userId, permissions, untilDate, isMember);
  }
  /** V167: 委托 TDLibChatOps 域类 (network/TDLibChatOps.ets) — R18-3: 解除限制 (setChatMemberStatus 为 chatMemberStatusMember, td_api.h:6433; 成员恢复全部权限) */
  async unrestrictChatMember(chatId: number, userId: number): Promise<void> {
    return this.chatOps.unrestrictChatMember(chatId, userId);
  }
  /** V167: 委托 TDLibChatOps 域类 (network/TDLibChatOps.ets) — H11: 慢速模式 (tl:13351, 参数 slow_mode_delay; 0=关闭) */
  async setChatSlowModeDelay(chatId: number, seconds: number): Promise<void> {
    return this.chatOps.setChatSlowModeDelay(chatId, seconds);
  }
  /** V167: 委托 TDLibChatOps 域类 (network/TDLibChatOps.ets) — 获取论坛话题列表 (getForumTopics, tl:12510)。分页参数按 TDLib 语义传 0/空串取首页。 */
  async getForumTopics(chatId: number, limit: number = 20, offsetDate: number = 0,
    offsetMessageId: number = 0, offsetForumTopicId: number = 0): Promise<Record<string, Object>> {
    return this.chatOps.getForumTopics(chatId, limit, offsetDate, offsetMessageId, offsetForumTopicId);
  }
  /** V167: 委托 TDLibChatOps 域类 (network/TDLibChatOps.ets) — 创建论坛话题 (createForumTopic, tl:12474; customEmojiId<0 用默认色 0x6FB9F0, 否则用默认列表自定义 emoji)。返回 forum_topic_id。 */
  async createForumTopic(chatId: number, name: string, customEmojiId: number = -1): Promise<number> {
    return this.chatOps.createForumTopic(chatId, name, customEmojiId);
  }
  /** V167: 委托 TDLibChatOps 域类 (network/TDLibChatOps.ets) — 编辑论坛话题 (editForumTopic, tl:12483; 域3 #38; name 空=不改名, customEmojiId<0=不改图标, 0=移除自定义emoji) */
  async editForumTopic(chatId: number, topicId: number, name: string, customEmojiId: number = -1): Promise<void> {
    return this.chatOps.editForumTopic(chatId, topicId, name, customEmojiId);
  }
  /** V167: 委托 TDLibChatOps 域类 (network/TDLibChatOps.ets) — 获取可用于话题图标的默认自定义 emoji 列表 (getForumTopicDefaultIcons, tl:12467; 返回 Stickers.stickers[]) */
  async getForumTopicDefaultIcons(): Promise<Record<string, Object>> {
    return this.chatOps.getForumTopicDefaultIcons();
  }
  /** V167: 委托 TDLibChatOps 域类 (network/TDLibChatOps.ets) — 关闭/重开论坛话题 (toggleForumTopicIsClosed, tl:12522; General 话题不可操作) */
  async toggleForumTopicIsClosed(chatId: number, topicId: number, isClosed: boolean): Promise<void> {
    return this.chatOps.toggleForumTopicIsClosed(chatId, topicId, isClosed);
  }
  /** V167: 委托 TDLibChatOps 域类 (network/TDLibChatOps.ets) — 删除论坛话题 (deleteForumTopic, tl:12545; General 话题不可删除) */
  async deleteForumTopic(chatId: number, topicId: number): Promise<void> {
    return this.chatOps.deleteForumTopic(chatId, topicId);
  }


  // ==================== 阶段 F1.5: 已保存消息子区 Saved Messages Topics (域24, tl:11641-11668) ====================

  /** 获取当前账号 user_id (getOption("my_id") tl:15453 → optionValueInteger.value; int64 →
   *  TDLib JSON 恒序列化为字符串需 Number 转换)。收藏夹会话判定 (chatId===myId, TDLib user
   *  对象无 is_self 字段, td_api.h:39925) 与 createSavedMessagesChat 共用; 未登录/缺失抛错由调用方兜底。 */
  async getMyUserId(): Promise<number> {
    return await this.getMyUserIdCached();
  }

  /** R56 C9: getOption("my_id") 解析统一收敛点 (createSavedMessagesChat /
   *  setMessageReaction 取消分支 / getMyUserId 共用)。
   *  optionValueInteger.value 为 int64 (tl:8793) → TDLib JSON 恒序列化为字符串,
   *  须 Number 归一; 缓存复用 resolveMyUserId 后台解析的 myUserId, 失败抛错由调用方兜底。 */
  private async getMyUserIdCached(): Promise<number> {
    if (this.myUserId > 0) return this.myUserId;
    const opt = await this.send('getOption', { 'name': 'my_id' });
    const val = opt['value'] as Record<string, Object> | undefined;
    const myId = (val !== undefined && val !== null && (val['@type'] as string) === 'optionValueInteger')
      ? Number(val['value']) : 0;
    if (!Number.isFinite(myId) || myId <= 0) {
      throw new Error('getOption("my_id") 未返回有效 user_id');
    }
    this.myUserId = myId;
    return myId;
  }

  /** 分页加载收藏夹子区列表 (loadSavedMessagesTopics tl:11641; 仅 limit 参数, 返回 ok,
   *  结果经 updateSavedMessagesTopic/updateSavedMessagesTopicCount 下发; 返回 404 表示全部加载完) */
  async loadSavedMessagesTopics(limit: number = 100): Promise<void> {
    await this.msgOps.loadSavedMessagesTopics(limit);
  }
  async getSavedMessagesTopicHistory(topicId: number, limit: number = 50,
    fromMessageId: number = 0, offset: number = 0): Promise<Record<string, Object>> {
    return await this.msgOps.getSavedMessagesTopicHistory(topicId, limit, fromMessageId, offset);
  }
  async deleteSavedMessagesTopicHistory(topicId: number): Promise<void> {
    await this.msgOps.deleteSavedMessagesTopicHistory(topicId);
  }
  async toggleSavedMessagesTopicIsPinned(topicId: number, isPinned: boolean): Promise<void> {
    await this.msgOps.toggleSavedMessagesTopicIsPinned(topicId, isPinned);
  }
  async getSupergroupFullInfo(chatId: number): Promise<Record<string, Object>> {
    return this.chatOps.getSupergroupFullInfo(chatId);
  }
  /** V167: 委托 TDLibChatOps 域类 (network/TDLibChatOps.ets) — 群/频道详细统计 (tl:15556; 需 supergroupFullInfo.can_get_statistics == true; is_dark 跟随当前主题) */
  async getChatStatistics(chatId: number): Promise<Record<string, Object>> {
    return this.chatOps.getChatStatistics(chatId);
  }
  /** V167: 委托 TDLibChatOps 域类 (network/TDLibChatOps.ets) — 群/频道 Boost 状态 (tl:13716; 需管理员, 返回 ChatBoostStatus) */
  async getChatBoostStatus(chatId: number): Promise<Record<string, Object>> {
    return this.chatOps.getChatBoostStatus(chatId);
  }
  /** V167: 委托 TDLibChatOps 域类 (network/TDLibChatOps.ets) — 当前用户可用 Boost 槽位列表 (getAvailableChatBoostSlots, tl:13718 → chatBoostSlots, */
  async getAvailableChatBoostSlots(): Promise<Record<string, Object>> {
    return this.chatOps.getAvailableChatBoostSlots();
  }
  /** V167: 委托 TDLibChatOps 域类 (network/TDLibChatOps.ets) — Boost 会话 (boostChat, tl:13726 → 剩余 chatBoostSlots; 需 Premium 槽位)。 */
  async boostChat(chatId: number, slotIds: number[]): Promise<Record<string, Object>> {
    return this.chatOps.boostChat(chatId, slotIds);
  }
  /** V167: 委托 TDLibChatOps 域类 (network/TDLibChatOps.ets) — H11: 最近动作日志 (tl:15051; filters 全 true = 全部事件) */
  async getChatEventLog(chatId: number, limit: number = 50, fromEventId: string = '0',
    query: string = '', eventFilters?: Record<string, Object>): Promise<Record<string, Object>> {
    return this.chatOps.getChatEventLog(chatId, limit, fromEventId, query, eventFilters);
  }
  /** V167: 委托 TDLibChatOps 域类 (network/TDLibChatOps.ets) — 邀请链接列表 (td_api.tl:13942 / td_api.h:48159; isRevoked=true 查已撤销)。 */
  async getChatInviteLinks(chatId: number, isRevoked: boolean = false, offsetInviteLink: string = '',
    offsetDate: number = 0, limit: number = 50, creatorUserId: number = 0): Promise<Record<string, Object>> {
    return this.chatOps.getChatInviteLinks(chatId, isRevoked, offsetInviteLink, offsetDate, limit, creatorUserId);
  }


  // ==================== 阶段 M5: 语音转文字 (tl:12041) ====================

  /**
   * 识别语音消息 (recognizeSpeech, tl:12041)。服务器异步处理:
   * 结果经 updateMessageContent 推送 (voiceNote.speech_recognition_result 变化), 无需轮询。
   * 需 Premium 订阅或服务器支持; 失败返回错误码 (如 400 权限不足)。
   */



  async recognizeSpeech(chatId: number, messageId: number): Promise<void> {
    await this.send('recognizeSpeech', { 'chat_id': chatId, 'message_id': messageId });
  }
  /** V167: 委托 TDLibChatOps 域类 (network/TDLibChatOps.ets) — 邀请链接统计 (tl:13928 → ChatInviteLinkCounts) */
  async getChatInviteLinkCounts(chatId: number): Promise<Record<string, Object>> {
    return this.chatOps.getChatInviteLinkCounts(chatId);
  }
  /** V167: 委托 TDLibChatOps 域类 (network/TDLibChatOps.ets) — 经邀请链接加入的用户列表 (tl:13945 → ChatInviteLinkMembers{total_count, members[]}, 域3 #28; */
  async getChatInviteLinkMembers(chatId: number, inviteLink: string,
    offsetMember: Record<string, Object>, limit: number = 100,
    onlyWithExpiredSubscription: boolean = false): Promise<Record<string, Object>> {
    return this.chatOps.getChatInviteLinkMembers(chatId, inviteLink, offsetMember, limit, onlyWithExpiredSubscription);
  }
  /** V167: 委托 TDLibChatOps 域类 (network/TDLibChatOps.ets) — 编辑邀请链接 (tl:13914; expirationDate=0 不过期, memberLimit=0 不限) */
  async editChatInviteLink(chatId: number, inviteLink: string, name: string = '',
    expirationDate: number = 0, memberLimit: number = 0, createsJoinRequest: boolean = false): Promise<Record<string, Object>> {
    return this.chatOps.editChatInviteLink(chatId, inviteLink, name, expirationDate, memberLimit, createsJoinRequest);
  }
  /** V167: 委托 TDLibChatOps 域类 (network/TDLibChatOps.ets) — 替换主邀请链接 (tl:13888) */
  async replacePrimaryChatInviteLink(chatId: number): Promise<Record<string, Object>> {
    return this.chatOps.replacePrimaryChatInviteLink(chatId);
  }
  /** V167: 委托 TDLibChatOps 域类 (network/TDLibChatOps.ets) — 设置群组地点 (setChatLocation, tl:setChatLocation/chatLocation/location; 域3 #7) */
  async setChatLocation(chatId: number, latitude: number, longitude: number, address: string = ''): Promise<void> {
    return this.chatOps.setChatLocation(chatId, latitude, longitude, address);
  }
  /** V167: 委托 TDLibChatOps 域类 (network/TDLibChatOps.ets) — 切换超级群历史可见性 (toggleSupergroupIsAllHistoryAvailable, tl:14989; 参数 supergroup_id/ */
  async toggleSupergroupIsAllHistoryAvailable(chatId: number, isAllHistoryAvailable: boolean): Promise<void> {
    return this.chatOps.toggleSupergroupIsAllHistoryAvailable(chatId, isAllHistoryAvailable);
  }
  /** V167: 委托 TDLibChatOps 域类 (network/TDLibChatOps.ets) — 切换频道消息签名/发送者显示 (R49-F30, toggleSupergroupSignMessages, td_api.tl:14979; */
  async toggleSupergroupSignMessages(chatId: number, signMessages: boolean,
    showMessageSender: boolean): Promise<void> {
    return this.chatOps.toggleSupergroupSignMessages(chatId, signMessages, showMessageSender);
  }
  /** V167: 委托 TDLibChatOps 域类 (network/TDLibChatOps.ets) — 设置超群公开链接 (FIX-18-1, setSupergroupUsername, td_api.h:61785; 参数 supergroup_id/ */
  async setSupergroupUsername(chatId: number, username: string): Promise<void> {
    return this.chatOps.setSupergroupUsername(chatId, username);
  }
  /** V167: 委托 TDLibChatOps 域类 (network/TDLibChatOps.ets) — 频道「谁可发布」开关 (F29, toggleSupergroupJoinToSendMessages, td_api.h:63545; 参数 */
  async toggleSupergroupJoinToSendMessages(chatId: number, joinToSend: boolean): Promise<void> {
    return this.chatOps.toggleSupergroupJoinToSendMessages(chatId, joinToSend);
  }
  /** V167: 委托 TDLibChatOps 域类 — 超级群/频道基本信息 (getSupergroup, td_api.h:53148; 含 usernames 等)。
   *  另: 切换超级群论坛身份 (toggleSupergroupIsForum, td_api.tl:19337;
   *  参数 supergroup_id/is_forum, 需 can_change_info, 仅超级群非频道可用)。经 chat.type 取正
   *  supergroup_id (chat.id 负编码), 成功经 updateSupergroup 回灌。 */
  async toggleSupergroupIsForum(chatId: number, isForum: boolean): Promise<void> {
    return this.chatOps.toggleSupergroupIsForum(chatId, isForum);
  }
  /** R56 F-H4: 委托 TDLibChatOps 域类 — 聊天禁止保存内容开关 (toggleChatHasProtectedContent) */
  async toggleChatHasProtectedContent(chatId: number, hasProtectedContent: boolean): Promise<void> {
    return this.chatOps.toggleChatHasProtectedContent(chatId, hasProtectedContent);
  }
  /** R56 F-H5: 委托 TDLibChatOps 域类 — 需要申请加入开关 (toggleSupergroupJoinByRequest) */
  async toggleSupergroupJoinByRequest(chatId: number, joinByRequest: boolean,
    guardBotUserId: number = 0, applyToInviteLinks: boolean = false): Promise<void> {
    return this.chatOps.toggleSupergroupJoinByRequest(chatId, joinByRequest, guardBotUserId, applyToInviteLinks);
  }
  /** R56 F-H8: 委托 TDLibChatOps 域类 — 隐藏成员列表开关 (toggleSupergroupHasHiddenMembers) */
  async toggleSupergroupHasHiddenMembers(chatId: number, hasHiddenMembers: boolean): Promise<void> {
    return this.chatOps.toggleSupergroupHasHiddenMembers(chatId, hasHiddenMembers);
  }
  /** R56 F-H7: 委托 TDLibChatOps 域类 — 群贴纸包设置 (setSupergroupStickerSet) */
  async setSupergroupStickerSet(chatId: number, stickerSetId: number): Promise<void> {
    return this.chatOps.setSupergroupStickerSet(chatId, stickerSetId);
  }
  /** R56 F-H7b: 委托 TDLibChatOps 域类 — 群自定义表情贴纸包设置 (setSupergroupCustomEmojiStickerSet) */
  async setSupergroupCustomEmojiStickerSet(chatId: number, customEmojiStickerSetId: number): Promise<void> {
    return this.chatOps.setSupergroupCustomEmojiStickerSet(chatId, customEmojiStickerSetId);
  }
  /** R56 F-H9: 委托 TDLibChatOps 域类 — 群主离群后的所有权转交人 (getChatOwnerAfterLeaving) */
  async getChatOwnerAfterLeaving(chatId: number): Promise<Record<string, Object>> {
    return this.chatOps.getChatOwnerAfterLeaving(chatId);
  }
  /** R56 F-H10: 委托 TDLibChatOps 域类 — 聊天气泡强调色 (setChatAccentColor) */
  async setChatAccentColor(chatId: number, accentColorId: number): Promise<void> {
    return this.chatOps.setChatAccentColor(chatId, accentColorId);
  }
  /** R56 F-H3: 委托 TDLibChatOps 域类 — 相似频道推荐 (getChatSimilarChats) */
  async getChatSimilarChats(chatId: number): Promise<Record<string, Object>> {
    return this.chatOps.getChatSimilarChats(chatId);
  }
  /** R56 F-H3b: 委托 TDLibChatOps 域类 — 打开相似频道 (openChatSimilarChat) */
  async openChatSimilarChat(chatId: number, openedChatId: number): Promise<void> {
    return this.chatOps.openChatSimilarChat(chatId, openedChatId);
  }
  /** V167: 委托 TDLibChatOps 域类 — 升级基础群为超级群 (upgradeBasicGroupChatToSupergroupChat,
   *  td_api.tl:12562; 参数 chat_id, 返回升级后的新 Chat 对象)。群主触发, 成功后旧 basic_group
   *  chat 失效, 调用方据返回 Chat.id 切换会话 (tdesktop ReplaceChatById 同款)。 */
  async upgradeBasicGroupChatToSupergroupChat(chatId: number): Promise<Record<string, Object>> {
    return this.chatOps.upgradeBasicGroupChatToSupergroupChat(chatId);
  }
  /** V167: 委托 TDLibChatOps 域类 — 超级群/频道基本信息 (getSupergroup, td_api.h:53148; 含 usernames 等)。 */
  async getSupergroup(chatId: number): Promise<Record<string, Object>> {
    return this.chatOps.getSupergroup(chatId);
  }


  /** 话题图标说明: TDLib 无 setForumTopicIcon 方法 (域3 #37 曾误用);
   *  改图标只能经 editForumTopic 的 edit_icon_custom_emoji + icon_custom_emoji_id,
   *  可用图标为 getForumTopicDefaultIcons 返回的默认自定义 emoji 列表。 */

  /** 设置两步验证恢复邮箱 (setRecoveryEmailAddress, tl:setRecoveryEmailAddress; 域4 #22, email 空=清除) */












  async setRecoveryEmailAddress(password: string, email: string): Promise<void> {
    await this.authOps.setRecoveryEmailAddress(password, email);
  }
  async checkRecoveryEmailAddressCode(code: string): Promise<void> {
    await this.authOps.checkRecoveryEmailAddressCode(code);
  }
  async cancelRecoveryEmailAddressVerification(): Promise<void> {
    await this.authOps.cancelRecoveryEmailAddressVerification();
  }
  async getCustomEmojiStickers(customEmojiIds: number[]): Promise<Record<string, Object>> {
    return this.stickerOps.getCustomEmojiStickers(customEmojiIds);
  }

  /** 举报消息/会话 (H6: 1.8.66 仅 reportChat, tl:15489; option_id 为 bytes base64 串。
   *  多步流程: 首调 option_id='' → 可能返回 reportChatResultOptionRequired 需选原因, tl:9108-9117) */
  async reportChat(chatId: number, optionIdBase64: string, messageIds: number[], text: string): Promise<Record<string, Object>> {
    return await this.send('reportChat', {
      'chat_id': chatId,
      'option_id': optionIdBase64,
      'message_ids': messageIds,
      'text': text,
    });
  }

  /** R53 Y02b: 举报赞助消息 (reportChatSponsoredMessage, td_api.h:56549-56566:
   *  chat_id/message_id/option_id(bytes) → ReportSponsoredResult 五态:
   *  Ok/Failed/OptionRequired(title+options)/AdsHidden/PremiumRequired)。
   *  MessageRowContent 举报向导消费 (首调 option_id='' → 五态分派, OptionRequired 带 option_id
   *  二次提交), 原直发 send 自拼载荷收敛。 */
  async reportChatSponsoredMessage(chatId: number, messageId: number, optionId: string): Promise<Record<string, Object>> {
    return await this.msgOps.reportChatSponsoredMessage(chatId, messageId, optionId);
  }
  async joinChat(chatId: number): Promise<Record<string, Object>> {
    return this.chatOps.joinChat(chatId);
  }
  /** V167: 委托 TDLibChatOps 域类 (network/TDLibChatOps.ets) — 查询单个成员 (getChatMember) */
  async getChatMember(chatId: number, userId: number): Promise<Record<string, Object>> {
    return this.chatOps.getChatMember(chatId, userId);
  }
  /** V167: 委托 TDLibChatOps 域类 (network/TDLibChatOps.ets) — V139: 获取Bot命令列表 (返回 {commands:[{command,description}]}, 无 getChatFullInfo 方法。 */
  async getChatBotCommands(chatId: number): Promise<Record<string, Object>> {
    return this.chatOps.getChatBotCommands(chatId);
  }
  /** V167: 委托 TDLibChatOps 域类 (network/TDLibChatOps.ets) — 设置群权限 (setChatPermissions)。 */
  async setChatPermissions(chatId: number, permissions: Record<string, Object>): Promise<void> {
    return this.chatOps.setChatPermissions(chatId, permissions);
  }
  /** V167: 委托 TDLibChatOps 域类 (network/TDLibChatOps.ets) — 读取群权限 (getChat → permissions) */
  async getChatPermissions(chatId: number): Promise<Record<string, Object>> {
    return this.chatOps.getChatPermissions(chatId);
  }


  /** 获取会话置顶消息 (getChatPinnedMessage, 无置顶返回空对象) */




  async getChatPinnedMessage(chatId: number): Promise<Record<string, Object>> {
    return await this.msgOps.getChatPinnedMessage(chatId);
  }
  async getChatPinnedMessages(chatId: number): Promise<Record<string, Object>[]> {
    try {
      const filter: Record<string, Object> = { '@type': 'searchMessagesFilterPinned' };
      const res = await this.send('searchChatMessages', {
        'chat_id': chatId,
        'query': '',
        'from_message_id': 0,
        'offset': 0,
        'limit': 100,
        'filter': filter,
      });
      return (res['messages'] as Record<string, Object>[]) ?? [];
    } catch (e) {
      // 搜索失败 → 降级单条置顶
      try {
        const single = await this.getChatPinnedMessage(chatId);
        if ((single['@type'] as string) === 'message') {
          return [single];
        }
      } catch (e2) {
        // 无置顶
      }
      return [];
    }
  }
  /** V167: 委托 TDLibChatOps 域类 (network/TDLibChatOps.ets) — 清空聊天历史 (deleteChatHistory 但保留会话; R49 F54 A40-P2-1: revoke 参数化 — */
  async clearChatHistory(chatId: number, revoke: boolean = false): Promise<void> {
    return this.chatOps.clearChatHistory(chatId, revoke);
  }


  // ==================== 设置 (对应 account.getGlobalPrivacySettings / messages.getDefaultHistoryTTL) ====================

  /** 读取归档设置 (getArchiveChatListSettings) */
  async getArchiveSettings(): Promise<Record<string, Object>> {
    return await this.send('getArchiveChatListSettings', {});
  }

  /** 保存归档设置 (setArchiveChatListSettings) */
  async setArchiveSettings(archiveAndMuteNew: boolean, keepUnmutedArchived: boolean, keepFoldersArchived: boolean): Promise<void> {
    const settings: Record<string, Object> = {
      '@type': 'archiveChatListSettings',
      'archive_and_mute_new_chats_from_unknown_users': archiveAndMuteNew,
      'keep_unmuted_chats_archived': keepUnmutedArchived,
      'keep_chats_from_folders_archived': keepFoldersArchived,
    };
    await this.send('setArchiveChatListSettings', { 'settings': settings });
  }

  /** 读取默认消息自动删除时间 (getDefaultMessageAutoDeleteTime, tl:15478;
   *  返回 messageAutoDeleteTime{time:int32} (tl:8955), result['time'] 直接是秒数) */
  async getDefaultAutoDeleteTime(): Promise<number> {
    return await this.msgOps.getDefaultAutoDeleteTime();
  }
  async setDefaultAutoDeleteTime(seconds: number): Promise<void> {
    await this.msgOps.setDefaultAutoDeleteTime(seconds);
  }
  async setChatMessageAutoDeleteTime(chatId: number, seconds: number): Promise<void> {
    await this.msgOps.setChatMessageAutoDeleteTime(chatId, seconds);
  }
  async getActiveSessions(): Promise<Record<string, Object>> {
    return await this.authOps.getActiveSessions();
  }
  async terminateSession(sessionId: string): Promise<void> {
    await this.authOps.terminateSession(sessionId);
  }
  async setAccountTtl(days: number): Promise<void> {
    const ttl: Record<string, Object> = { '@type': 'accountTtl', 'days': days };
    await this.send('setAccountTtl', { 'ttl': ttl });
  }

  /** L2: 读取账号自动删除时长 (getAccountTtl), 返回 days。 */
  async getAccountTtl(): Promise<number> {
    try {
      const res = await this.send('getAccountTtl', {});
      const ttl = res['ttl'] as Record<string, Object> | undefined;
      return ttl ? (ttl['days'] as number) : 0;
    } catch (e) {
      return 0;
    }
  }

  /** 读取隐私设置 (getUserPrivacySettingRules)。setting: 'userPrivacySettingShowStatus' 等 */
  async getUserPrivacySettingRules(setting: string): Promise<Record<string, Object>> {
    const s: Record<string, Object> = { '@type': setting };
    return await this.send('getUserPrivacySettingRules', { 'setting': s });
  }

  /** 设置隐私规则 (setUserPrivacySettingRules)。H1e schema 对齐 (tl:8841-8859):
   *  ruleType: 'userPrivacySettingRuleAllowAll' | 'userPrivacySettingRuleAllowContacts' | 'userPrivacySettingRuleRestrictAll' (单数 Rule)
   *  域4 #21 扩展: 传入 rules 数组时支持多规则/用户列表 (如 userPrivacySettingRuleDisallowUsers + user_ids) */
  async setUserPrivacySettingRules(setting: string, ruleType: string,
    rules?: Record<string, Object>[]): Promise<void> {
    const s: Record<string, Object> = { '@type': setting };
    let ruleList: Record<string, Object>[];
    if (rules !== undefined && rules.length > 0) {
      ruleList = rules;
    } else {
      const rule: Record<string, Object> = { '@type': ruleType };
      ruleList = [rule];
    }
    const rulesObj: Record<string, Object> = { '@type': 'userPrivacySettingRules', 'rules': ruleList };
    await this.send('setUserPrivacySettingRules', { 'setting': s, 'rules': rulesObj });
  }

  /** 终止其他所有会话 (terminateAllOtherSessions), 保留当前设备。 */
  async terminateAllOtherSessions(): Promise<void> {
    await this.authOps.terminateAllOtherSessions();
  }
  async getInstalledBackgrounds(forDarkTheme: boolean = false): Promise<Record<string, Object>> {
    return await this.send('getInstalledBackgrounds', { 'for_dark_theme': forDarkTheme });
  }

  /** 按名称搜索壁纸 (searchBackground, tl:15340) */
  async searchBackground(name: string): Promise<Record<string, Object>> {
    return await this.send('searchBackground', { 'name': name });
  }

  /** 设置默认壁纸 (setDefaultBackground, tl:15346) — 用已安装壁纸 ID */
  async setDefaultBackground(backgroundId: string, backgroundType: Record<string, Object>, forDarkTheme: boolean = false): Promise<Record<string, Object>> {
    const inputBg: Record<string, Object> = { '@type': 'inputBackgroundRemote', 'background_id': backgroundId };
    return await this.send('setDefaultBackground', {
      'background': inputBg,
      'type': backgroundType,
      'for_dark_theme': forDarkTheme,
    });
  }

  /** 设置纯色填充壁纸 (setDefaultBackground + backgroundTypeFill, tl:15346/8360)。
   *  纯色填充必须传 background=null 走 add_local_background 分支 (BackgroundManager.cpp:694);
   *  inputBackgroundLocal + fill 会被 TDLib 拒绝: "Can't specify local file for the background type"。 */
  async setDefaultFillBackground(color: number, forDarkTheme: boolean = false): Promise<Record<string, Object>> {
    const fill: Record<string, Object> = { '@type': 'backgroundFillSolid', 'color': color };
    const bgType: Record<string, Object> = { '@type': 'backgroundTypeFill', 'fill': fill };
    return await this.send('setDefaultBackground', {
      'background': null,
      'type': bgType,
      'for_dark_theme': forDarkTheme,
    });
  }

  /** 删除默认壁纸, 恢复系统默认 (deleteDefaultBackground, tl:15349) */
  async deleteDefaultBackground(forDarkTheme: boolean = false): Promise<Record<string, Object>> {
    return await this.msgOps.deleteDefaultBackground(forDarkTheme);
  }
  async removeInstalledBackground(backgroundId: string): Promise<Record<string, Object>> {
    return await this.send('removeInstalledBackground', { 'background_id': backgroundId });
  }

  /** 重置已安装壁纸列表为默认 (resetInstalledBackgrounds, tl:15358) */
  async resetInstalledBackgrounds(): Promise<Record<string, Object>> {
    return await this.send('resetInstalledBackgrounds', {});
  }

  // ==================== 故事 Stories (R12 域34 查看端首期; 载荷对照 td_api.h) ====================

  /** 上报故事已打开/已读 (openStory, td_api.h:54694 → ok) —— 即已读上报语义:
   *  TDLib 据此推进会话 max_read_story_id (updateChatActiveStories 回推), 未读圆环随之熄灭;
   *  查看器在故事真正开始展示 (照片可见/视频起播) 时调用一次, 对应 PC maybeMarkAsRead
   *  语义; 调用时机由查看器控制 (播放完成/进度阈值), 此处仅保证载荷与幂等契约。
   *  (R54 C1: StoriesStore.openStory 收敛至此 typed 门面, 原直调 send() 已删) */
  async openStory(storyPosterChatId: number, storyId: number): Promise<void> {
    await this.msgOps.openStory(storyPosterChatId, storyId);
  }
  async deleteStory(storyPosterChatId: number, storyId: number): Promise<void> {
    await this.msgOps.deleteStory(storyPosterChatId, storyId);
  }
  async editStory(storyPosterChatId: number, storyId: number,
    content: Record<string, Object> | null, areas: Record<string, Object> | null,
    caption: Record<string, Object> | null): Promise<void> {
    await this.send('editStory', {
      'story_poster_chat_id': storyPosterChatId,
      'story_id': storyId,
      'content': content,
      'areas': areas,
      'caption': caption,
    });
  }
  /** 举报故事 (reportStory, td_api.h:56640-56662 → ReportStoryResult 三态: Ok /
   *  OptionRequired (title+options) / TextRequired (option_id+is_optional))。option_id 为
   *  bytes base64 串: 首调传 '' 由结果三态分派 (选择原因/补充说明) 后带 option_id 二次提交。
   *  收敛: StoryViewer 举报向导原 send 直调自拼载荷 (story_poster_chat_id/story_id/
   *  option_id/text) 改走本类型化封装, 载荷字段不再散落在 UI 层 (R61 getGroupsInCommon 同款)。 */
  async reportStory(storyPosterChatId: number, storyId: number,
    optionId: string, text: string): Promise<Record<string, Object>> {
    return await this.send('reportStory', {
      'story_poster_chat_id': storyPosterChatId,
      'story_id': storyId,
      'option_id': optionId,
      'text': text,
    });
  }

  /** 获取故事互动列表 (getStoryInteractions, td_api.h:52977 → storyInteractions tl:33179;
   *  R54 F08 新增封装)。任务书 "getStoryViewers" 无同名 TDLib 方法 — 观看者列表官方入口即
   *  本方法。tl:13620 约束: "can be called only for stories posted on behalf of the current
   *  user" — 仅能查本人发布故事的互动 (story.can_get_interactions 预判, 他人故事调用 400)。
   *  排序语义 (tl:13622): prefer_forwards=true 时转发/repost 优先、次反应、再其余观看;
   *  prefer_with_reaction=true 时带反应者优先 (prefer_forwards=true 时忽略); 均为排序偏好,
   *  非列表类型切换。query 按姓名/用户名/标题搜索 (首版传 '')。
   *  注意本方法仅收 story_id (int32 全局唯一), 无需 poster chat id — 与本区其余方法
   *  (storyFullId 组合定位) 载荷不同, 勿混用。
   *  返回: { total_count, total_forward_count, total_reaction_count, interactions[storyInteraction
   *  tl:33076: actor_id(MessageSender) + interaction_date + type], next_offset(不透明游标) }。
   *  limit 上限 (tl:13623 "The maximum number of story interactions to return"), 首页 offset=''。 */
  async getStoryViewers(storyId: number, query: string = '', onlyContacts: boolean = false,
    preferForwards: boolean = false, preferWithReaction: boolean = false,
    offset: string = '', limit: number = 50): Promise<Record<string, Object>> {
    return await this.send('getStoryInteractions', {
      'story_id': storyId,
      'query': query,
      'only_contacts': onlyContacts,
      'prefer_forwards': preferForwards,
      'prefer_with_reaction': preferWithReaction,
      'offset': offset,
      'limit': limit,
    });
  }

  /** 故事置顶/取消置顶到聊天主页 (toggleStoryIsPostedToChatPage, td_api.h:63344 → ok;
   *  R54 F08 新增封装)。任务书 "setStoryPinned" 无同名 TDLib 方法 — 官方"固定故事"语义 =
   *  is_posted_to_chat_page (tl:13517 "Pass true to keep the story accessible after expiration",
   *  PC 个人主页故事区置顶同义)。仅当 story.can_toggle_is_posted_to_chat_page == true 可调用;
   *  is_posted_to_chat_page 翻转成功后 TDLib 推送 updateStory 回刷 (StoriesStore 以服务端为准覆盖
   *  本地乐观更新)。 */
  async setStoryPostedToChatPage(storyPosterChatId: number, storyId: number,
    isPostedToChatPage: boolean): Promise<void> {
    await this.msgOps.setStoryPostedToChatPage(storyPosterChatId, storyId, isPostedToChatPage);
  }
  async getChatArchivedStories(chatId: number, fromStoryId: number = 0,
    limit: number = 50): Promise<Record<string, Object>> {
    return await this.send('getChatArchivedStories', {
      'chat_id': chatId,
      'from_story_id': fromStoryId,
      'limit': limit,
    });
  }

  /** 转发故事到自己的故事流 (repost 语义, postStory td_api.h:54908 → story; R54 F08 新增封装)。
   *  任务书 "forwardStory" 无同名 TDLib 方法 — 官方故事转发 = postStory + from_story_full_id
   *  (tl:13516 "Full identifier of the original story, which content was used to create the
   *  story"; StoryManager.cpp:5947-5960: 源故事须本地可及且 !noforwards_, 否则 400 "Story can't
   *  be reposted" / "Story to repost not found")。
   *  注意: content 仍必填 — StoryContent.cpp:305 "Input story content must be non-empty",
   *  repost 也须以源故事媒体构建 inputStoryContent* (inputFileId 引用源媒体; 由 StoriesStore
   *  fetchStory 组装, 本封装仅收口载荷)。返回临时 story (is_being_posted=true), 终态由
   *  updateStoryPostSucceeded/updateStoryPostFailed 事件收口 (与 postStory 同链路)。
   *  @param caption 转发文案 (null=原故事文案不保留, 传 formattedText 为新增文案) */
  async repostStory(chatId: number, content: Record<string, Object>,
    caption: Record<string, Object> | null, privacySettings: Record<string, Object>,
    fromStoryPosterChatId: number, fromStoryId: number, activePeriod: number,
    isPostedToChatPage: boolean = false): Promise<Record<string, Object>> {
    return await this.send('postStory', {
      'chat_id': chatId,
      'content': content,
      'areas': { '@type': 'inputStoryAreas', 'areas': [] } as Record<string, Object>,
      'caption': caption,
      'privacy_settings': privacySettings,
      'album_ids': [],
      'active_period': activePeriod,
      'from_story_full_id': {
        '@type': 'storyFullId',
        'poster_chat_id': fromStoryPosterChatId,
        'story_id': fromStoryId,
      } as Record<string, Object>,
      'is_posted_to_chat_page': isPostedToChatPage,
      'protect_content': false,
    }, 30000);
  }

  // ==================== Premium (域33, FIX-33a; 载荷对照 td_api.h 逐字段核对) ====================

  /** 获取 Premium 订阅状态 (getPremiumState, td_api.h:51845 → premiumState tl:26104)。
   *  返回: state(formattedText) / payment_options[premiumStatePaymentOption tl:26126] /
   *  animations[premiumFeaturePromotionAnimation tl:25474] / business_animations。
   *  本版 TDLib 无 getPremiumStatus 方法 (td_api.h 0 命中, 任务书问号项),
   *  订阅状态判定 = user.is_premium (updateUser 驱动, 见 onPremiumUserUpdate)
   *  + payment_options[].is_current (当前生效档位), 无需拉此接口判订阅。 */
  async getPremiumState(): Promise<Record<string, Object>> {
    return await this.send('getPremiumState', {});
  }

  /**
   * 获取 Premium 特性/限制列表 (getPremiumFeatures, td_api.h:51741 → premiumFeatures tl:25498)。
   * source: PremiumSource 变体对象 (td_api.h:25993-26092, 对应 PC ref 体系):
   *  { '@type': 'premiumSourceSettings' }                        // 设置页进入 (默认)
   *  { '@type': 'premiumSourceLimitExceeded', 'limit_type': {...} } // 限制弹窗
   *  { '@type': 'premiumSourceFeature', 'feature': {...} }          // 特性预览
   *  { '@type': 'premiumSourceLink', 'referrer': 'settings' }       // 深链
   * 返回 { features: PremiumFeature[29 变体, 均无文案字段], limits: premiumLimit[],
   *  payment_link: InternalLinkType }。
   */
  async getPremiumFeatures(source: Record<string, Object> = { '@type': 'premiumSourceSettings' }): Promise<Record<string, Object>> {
    return await this.send('getPremiumFeatures', { 'source': source });
  }

  /** 获取某类 Premium 限制值 (getPremiumLimit, td_api.h:51824 → premiumLimit tl:25630)。
   *  limitType: PremiumLimitType 变体名 (td_api.h 22 个, 如 'premiumLimitTypePinnedChatCount' /
   *  'premiumLimitTypeMessageTextLength' / 'premiumLimitTypeActiveStoryCount' / 'premiumLimitTypeBioLength')。
   *  返回 { type: PremiumLimitType, default_value: int32, premium_value: int32 }
   *  (注意: 本版无 current 值, 33c 限制弹窗对比展示 default vs premium 两档即可)。 */
  async getPremiumLimit(limitType: string): Promise<Record<string, Object>> {
    return await this.send('getPremiumLimit', { 'limit_type': { '@type': limitType } as Record<string, Object> });
  }

  // ---- updateUser 刷新时机 (域33 §7.1: 本版无 updatePremiumState 推送, 订阅变化只靠 updateUser) ----

  /** 当前账号 user_id (updateUser 过滤用; getOption("my_id") 懒解析, 0=未解析) */
  private myUserId: number = 0;
  /** my_id 是否解析中 (防并发重复发 getOption) */
  private myIdResolving: boolean = false;
  /** 上次 my_id 解析时间戳 (切号重锚定节流, 防联系人 updateUser 风暴) */
  private lastMyIdResolveAt: number = 0;
  /** 当前账号最近一次 is_premium (updateUser 翻转检测) */
  private myPremiumCached: boolean = false;
  /** 是否已收到当前账号的 updateUser (isPremium 有效标志) */
  private myPremiumKnown: boolean = false;
  /** Premium 状态变化监听 (33b 订阅页/33c 限制弹窗订阅, 收到回调后主动 getPremiumState) */
  private premiumUpdateCbs: Set<(isPremium: boolean) => void> = new Set();
  private premiumFilterInstalled: boolean = false;

  /** 解析当前账号 my_id (getOption("my_id") → optionValueInteger, 同 createSavedMessagesChat 模式)。
   *  幂等: 在途不重发; 失败静默 (未登录等), 下个 updateUser 再试。 */
  private resolveMyUserId(): void {
    if (this.myIdResolving) return;
    this.myIdResolving = true;
    this.send('getOption', { 'name': 'my_id' }).then((opt) => {
      const val = opt['value'] as Record<string, Object> | undefined;
      if (val !== undefined && val !== null && (val['@type'] as string) === 'optionValueInteger') {
        const id = Number(val['value']);
        if (Number.isFinite(id) && id > 0) this.myUserId = id;
      }
    }).catch(() => {
      // my_id 解析失败 (未登录/切换中): 保持未解析, 后续 updateUser 重试
    }).finally(() => {
      this.myIdResolving = false;
      this.lastMyIdResolveAt = Date.now();
    });
  }

  /**
   * 注册当前账号 Premium 状态变化监听 (域33 刷新时机核心)。
   * 本版 TDLib 无 updatePremiumState 推送, 订阅/续订变化以 updateUser.is_premium
   * (td_api.h:37316/10558) 翻转作为刷新时机:
   *  - 首次注册时挂内部 updateUser 过滤器 (走公开 onUpdate 通道, 不改 routeEvent);
   *  - 用 getOption("my_id") 锚定当前账号, 仅处理本人 updateUser (联系人资料更新不误触发);
   *  - 账号切换 (switchAccount) 后 my_id 变化: uid 不匹配时按 60s 节流重解析自愈
   *    (不节流会被联系人 updateUser 风暴打爆 getOption);
   *  - is_premium 翻转才回调; 订阅页收到回调后应主动 getPremiumState 拉全量档位。
   */
  onPremiumUserUpdate(callback: (isPremium: boolean) => void): void {
    this.premiumUpdateCbs.add(callback);
    if (this.premiumFilterInstalled) return;
    this.premiumFilterInstalled = true;
    this.onUpdate((update: Record<string, Object>) => {
      if (update['@type'] !== 'updateUser') return;
      const user = update['user'] as Record<string, Object> | undefined;
      if (user === undefined || user === null) return;
      const uid = user['id'] as number;
      if (this.myUserId <= 0 || uid !== this.myUserId) {
        // my_id 未解析 (首登) 或已切号: 重解析锚定 (60s 节流; 解析后如 id 变化,
        // 该账号的后续 updateUser 自会命中 uid 校验, 翻转检测随之生效)
        if (Date.now() - this.lastMyIdResolveAt > 60000) {
          this.resolveMyUserId();
        }
        return;
      }
      const isPremium = user['is_premium'] === true;
      if (!this.myPremiumKnown || isPremium !== this.myPremiumCached) {
        this.myPremiumKnown = true;
        this.myPremiumCached = isPremium;
        this.premiumUpdateCbs.forEach((cb) => {
          try { cb(isPremium); } catch (e) { /* 忽略单个监听者异常 */ }
        });
      }
    });
  }

  /** 当前账号是否 Premium (isPremiumUser; 未收到本人 updateUser 前返回 false,
   *  33b 入口徽标/33c 拦截判定用; 精确判定走 getPremiumState 全量) */
  isPremiumUser(): boolean {
    return this.myPremiumKnown && this.myPremiumCached;
  }

  // ==================== Premium 礼物/抽奖 (域33, FIX-33e; 载荷对照 td_api.h 逐字段核对) ====================

  /**
   * 校验礼物码 (checkPremiumGiftCode, td_api.h:43215 → premiumGiftCodeInfo tl:25519)。
   * code: 礼物码字符串 (t.me/giftcode/<slug> 的 slug, 或 messagePremiumGiftCode.code_ 字段)。
   * 返回 { creator_id: MessageSender, creation_date: int32, is_from_giveaway: bool,
   *  giveaway_message_id: int53, month_count: int32, day_count: int32,
   *  user_id: int53 (0=未绑定), use_date: int32 (0=未使用) }。
   * 领取态判定: use_date > 0 即已使用 (领取按钮置灰); user_id > 0 为已绑定账号。
   * 失败抛 TDError: 400 GIFT_CODE_NOT_FOUND / GIFT_CODE_INVALID / GIFT_CODE_EXPIRED 等。
   */
  async checkPremiumGiftCode(code: string): Promise<Record<string, Object>> {
    return await this.msgOps.checkPremiumGiftCode(code);
  }
  async applyPremiumGiftCode(code: string): Promise<void> {
    await this.msgOps.applyPremiumGiftCode(code);
  }
  async getGiveawayInfo(chatId: number, messageId: number): Promise<Record<string, Object>> {
    return await this.send('getGiveawayInfo', {
      'chat_id': chatId,
      'message_id': messageId,
    });
  }

  // ==================== Y02a 收敛封装 (R53 第二轮: features/settings + features/dialogs
  // send() 直调收口, 载荷对照 td_api.tl 逐字段; 任务 Y02a, 分区互斥 Y02b 不触碰本块) ====================

  /** 网络流量统计 (getNetworkStatistics, td_api.tl:15609 / td_api.h:51285;
   *  onlyCurrent=false 取全量累计)。
   *  DataUsagePanel.loadNetworkStatistics 收敛点 (Y02a)。 */
  async getNetworkStatistics(onlyCurrent: boolean = false): Promise<Record<string, Object>> {
    return await this.send('getNetworkStatistics', { 'only_current': onlyCurrent });
  }

  /** 会话有效期 (setInactiveSessionTtl, td_api.tl:14924 / td_api.h:60633; 单位天)。
   *  DevicesPanel.setSessionTtl 收敛点 (Y02a)。 */
  async setInactiveSessionTtl(days: number): Promise<void> {
    await this.authOps.setInactiveSessionTtl(days);
  }
  async setProfilePhoto(photo: Record<string, Object>, isPublic: boolean = false): Promise<void> {
    await this.send('setProfilePhoto', { 'photo': photo, 'is_public': isPublic });
  }
  /** V167: 委托 TDLibChatOps 域类 (network/TDLibChatOps.ets) — 基础群完整信息 (getBasicGroupFullInfo, td_api.tl:11383 / td_api.h:47280; */
  async getBasicGroupFullInfo(basicGroupId: number): Promise<Record<string, Object>> {
    return this.chatOps.getBasicGroupFullInfo(basicGroupId);
  }
  /** V167: 委托 TDLibChatOps 域类 (network/TDLibChatOps.ets) — 设置/解除频道讨论组关联 (setChatDiscussionGroup, td_api.tl:13343 / td_api.h:59689; */
  async setChatDiscussionGroup(chatId: number, discussionChatId: number): Promise<void> {
    return this.chatOps.setChatDiscussionGroup(chatId, discussionChatId);
  }
  /** V167: 委托 TDLibChatOps 域类 (network/TDLibChatOps.ets) — 设置成员状态 (setChatMemberStatus, td_api.tl:13396 / td_api.h:59790; */
  async setChatMemberStatus(chatId: number, memberId: Record<string, Object>,
    status: Record<string, Object>): Promise<void> {
    return this.chatOps.setChatMemberStatus(chatId, memberId, status);
  }

  /** 服务端联系人搜索 (searchContacts, td_api.tl:14329 / td_api.h:57369; 返回
   *  Users{user_ids}, 区别于仅本地会话的 searchChats)。
   *  AddMemberPanel / PrivacyExceptionsPanel doSearch 收敛点 (Y02a)。 */
  async searchContacts(query: string, limit: number = 10): Promise<Record<string, Object>> {
    return await this.send('searchContacts', { 'query': query, 'limit': limit });
  }
  /** V167: 委托 TDLibChatOps 域类 (network/TDLibChatOps.ets) — 设置成员头衔 (setChatMemberTag, td_api.tl:13402 / td_api.h:59813; */
  async setChatMemberTag(chatId: number, userId: number, tag: string): Promise<void> {
    return this.chatOps.setChatMemberTag(chatId, userId, tag);
  }
  /** V167: 委托 TDLibChatOps 域类 (network/TDLibChatOps.ets) — 举报会话头像 (reportChatPhoto, td_api.tl:15501 / td_api.h:56525; reason 为 reportReason* 变体)。 */
  async reportChatPhoto(chatId: number, fileId: number, reason: Record<string, Object | null>,
    text: string = ''): Promise<void> {
    return this.chatOps.reportChatPhoto(chatId, fileId, reason, text);
  }
  /** V167: 委托 TDLibChatOps 域类 (network/TDLibChatOps.ets) — 切换会话按话题视图显示 (toggleChatViewAsTopics, td_api.tl:13317 / td_api.h:62961)。 */
  async toggleChatViewAsTopics(chatId: number, viewAsTopics: boolean): Promise<void> {
    return this.chatOps.toggleChatViewAsTopics(chatId, viewAsTopics);
  }
  /** V167: 委托 TDLibChatOps 域类 (network/TDLibChatOps.ets) — 举报超群消息为垃圾信息 (reportSupergroupSpam, td_api.tl:15030 / td_api.h:56686)。 */
  async reportSupergroupSpam(supergroupId: number, messageIds: number[]): Promise<void> {
    return this.chatOps.reportSupergroupSpam(supergroupId, messageIds);
  }
  /** V167: 委托 TDLibChatOps 域类 (network/TDLibChatOps.ets) — 误报纠正 (reportSupergroupAntiSpamFalsePositive, td_api.tl:15035 / td_api.h:56664)。 */
  async reportSupergroupAntiSpamFalsePositive(supergroupId: number, messageId: number): Promise<void> {
    return this.chatOps.reportSupergroupAntiSpamFalsePositive(supergroupId, messageId);
  }
  /** V167: 委托 TDLibChatOps 域类 (network/TDLibChatOps.ets) — 删除已撤销邀请链接 (deleteRevokedChatInviteLink, td_api.tl:13959 / td_api.h:45360)。 */
  async deleteRevokedChatInviteLink(chatId: number, inviteLink: string): Promise<void> {
    return this.chatOps.deleteRevokedChatInviteLink(chatId, inviteLink);
  }


  /** 已读时间隐私设置 (getReadDatePrivacySettings, td_api.tl:15427 / td_api.h:52006;
   *  返回 readDatePrivacySettings)。
   *  PrivacyPanel 收敛点 (Y02a)。 */
  async getReadDatePrivacySettings(): Promise<Record<string, Object>> {
    return await this.send('getReadDatePrivacySettings', {});
  }

  /** 设置已读时间是否可见 (setReadDatePrivacySettings, td_api.tl:15424 / td_api.h:61403;
   *  settings 内嵌 readDatePrivacySettings)。
   *  PrivacyPanel.setShowReadDate 收敛点 (Y02a)。 */
  async setReadDatePrivacySettings(showReadDate: boolean): Promise<void> {
    const settings: Record<string, Object> = { '@type': 'readDatePrivacySettings', 'show_read_date': showReadDate };
    await this.send('setReadDatePrivacySettings', { 'settings': settings });
  }

  /** 原生代理探测 (pingProxy, td_api.tl:16030 / td_api.h:54850;
   *  入参为完整 proxy 对象非 proxy_id, 返回 RTT 秒)。
   *  ProxyAutoSwitcher.probeProxy 收敛点 (Y02a; 与 TDLibProxy.pingProxyOnce (V165 下沉) 的差异:
   *  调用方直接构造 proxy 对象)。 */
  async pingProxy(proxy: Record<string, Object>): Promise<number> {
    const res = await this.send('pingProxy', { 'proxy': proxy });
    const seconds = res['seconds'] as number;
    return seconds !== undefined && seconds !== null && seconds >= 0 ? seconds : -1;
  }

  /** 按填充类型设置默认壁纸 (setDefaultBackground + background=null 语义,
   *  td_api.tl:15351 / td_api.h:60256; backgroundTypeFill 变体 td_api.tl:8360 —
   *  BackgroundManager.cpp:694 add_local_background 分支 — 与 setDefaultFillBackground 同源,
   *  但接受任意 backgroundType* 变体)。WallpaperPanel 渐变填充收敛点 (Y02a)。 */
  async setDefaultBackgroundByType(backgroundType: Record<string, Object>,
    forDarkTheme: boolean = false): Promise<Record<string, Object>> {
    return await this.send('setDefaultBackground', {
      'background': null,
      'type': backgroundType,
      'for_dark_theme': forDarkTheme,
    });
  }

  /** 会话文件夹信息 (getChatFolder, td_api.tl:13154 / td_api.h:47934; 返回
   *  chatFolder{included_chat_ids, excluded_chat_ids, exclude_muted/read/archived, ...})。
   *  FolderManagerPanel.doSetIcon / FolderRuleEditor 预填收敛点 (Y02a)。 */
  async getChatFolder(chatFolderId: number): Promise<Record<string, Object>> {
    return await this.send('getChatFolder', { 'chat_folder_id': chatFolderId });
  }

  // ==================== Business 服务 (R54 F01, Business 账号能力) ====================

  /** 业务自动回复/离席消息设置 (setBusinessAwayMessageSettings, td_api.tl:14671; 载荷
   *  businessAwayMessageSettings{tl:906}: shortcut_id 快捷回复 id (0=不关联), recipients
   *  收件人 (buildBusinessRecipients 构造), schedule 排期 (businessAwayMessageSchedule*),
   *  offline_only 仅离线时生效)。 */
  async setBusinessAwayMessageSettings(settings: Record<string, Object>): Promise<void> {
    await this.msgOps.setBusinessAwayMessageSettings(settings);
  }
  async setBusinessGreetingMessageSettings(settings: Record<string, Object>): Promise<void> {
    await this.msgOps.setBusinessGreetingMessageSettings(settings);
  }
  async setBusinessOpeningHours(timeZoneId: string,
    intervals: Record<string, Object>[] = []): Promise<void> {
    await this.msgOps.setBusinessOpeningHours(timeZoneId, intervals);
  }
  async setBusinessLocation(latitude: number, longitude: number, address: string = ''): Promise<void> {
    const location: Record<string, Object> = {
      '@type': 'businessLocation',
      'location': this.buildLocationPayload(latitude, longitude),
      'address': address,
    };
    await this.send('setBusinessLocation', { 'location': location });
  }

  /** 连接业务机器人 (setBusinessConnectedBot, td_api.tl:14702; 载荷 businessConnectedBot
   *  {tl:935}: bot_user_id + recipients + rights{businessBotRights, tl:929})。
   *  收件人/权限分别用 buildBusinessRecipients / buildBusinessBotRights 构造。 */
  async setBusinessConnectedBot(botUserId: number, recipients: Record<string, Object>,
    rights: Record<string, Object>): Promise<void> {
    await this.msgOps.setBusinessConnectedBot(botUserId, recipients, rights);
  }
  async deleteBusinessConnectedBot(botUserId: number): Promise<void> {
    await this.msgOps.deleteBusinessConnectedBot(botUserId);
  }
  async getBusinessConnectedBot(): Promise<Record<string, Object>> {
    return await this.msgOps.getBusinessConnectedBot();
  }
  async readMyBusinessInfo(): Promise<Record<string, Object> | null> {
    const me = await this.getMe();
    const myId: number = (me['id'] as number) ?? 0;
    if (myId <= 0) return null;
    const full = await this.getFullUser(myId);
    const biz = full['business_info'] as Record<string, Object> | undefined;
    return (biz !== undefined && biz !== null) ? biz : null;
  }
}

// ==================== Business 服务载荷构造 (R54 F01) ====================

// R56 C8: 模块函数版 buildBusinessRecipients/buildBusinessAwayMessageSettings/
// buildBusinessGreetingMessageSettings 及 Options 接口为 R54 F01 轮次产物,
// 全仓零消费方 (调用面全部走 TDLibService 实例方法 buildBusinessRecipients/
// buildBusinessAwaySchedule + setBusinessGreetingSettings/setBusinessAwaySettings),
// 已删除, 仅保留有消费方的 buildBusinessBotRights。

/** 业务机器人权限构造选项 (businessBotRights, td_api.tl:929, 对照 td_api.h:2454)。
 *  14 项布尔权限, 未传字段缺省 false (不授予)。 */
export interface TDBusinessBotRightsOptions {
  canReply?: boolean;
  canReadMessages?: boolean;
  canDeleteSentMessages?: boolean;
  canDeleteAllMessages?: boolean;
  canEditName?: boolean;
  canEditBio?: boolean;
  canEditProfilePhoto?: boolean;
  canEditUsername?: boolean;
  canViewGiftsAndStars?: boolean;
  canSellGifts?: boolean;
  canChangeGiftSettings?: boolean;
  canTransferAndUpgradeGifts?: boolean;
  canTransferStars?: boolean;
  canManageStories?: boolean;
}

/** 构造 businessBotRights 对象 (td_api.tl:929)。仅写入显式传入的字段。 */
export function buildBusinessBotRights(options: TDBusinessBotRightsOptions): Record<string, Object> {
  const out: Record<string, Object> = { '@type': 'businessBotRights' };
  if (options.canReply !== undefined) out['can_reply'] = options.canReply;
  if (options.canReadMessages !== undefined) out['can_read_messages'] = options.canReadMessages;
  if (options.canDeleteSentMessages !== undefined) out['can_delete_sent_messages'] = options.canDeleteSentMessages;
  if (options.canDeleteAllMessages !== undefined) out['can_delete_all_messages'] = options.canDeleteAllMessages;
  if (options.canEditName !== undefined) out['can_edit_name'] = options.canEditName;
  if (options.canEditBio !== undefined) out['can_edit_bio'] = options.canEditBio;
  if (options.canEditProfilePhoto !== undefined) out['can_edit_profile_photo'] = options.canEditProfilePhoto;
  if (options.canEditUsername !== undefined) out['can_edit_username'] = options.canEditUsername;
  if (options.canViewGiftsAndStars !== undefined) out['can_view_gifts_and_stars'] = options.canViewGiftsAndStars;
  if (options.canSellGifts !== undefined) out['can_sell_gifts'] = options.canSellGifts;
  if (options.canChangeGiftSettings !== undefined) out['can_change_gift_settings'] = options.canChangeGiftSettings;
  if (options.canTransferAndUpgradeGifts !== undefined) out['can_transfer_and_upgrade_gifts'] = options.canTransferAndUpgradeGifts;
  if (options.canTransferStars !== undefined) out['can_transfer_stars'] = options.canTransferStars;
  if (options.canManageStories !== undefined) out['can_manage_stories'] = options.canManageStories;
  return out;
}

/** businessAwayMessageScheduleAlways 排期 (td_api.tl:877, 对照 td_api.h:2364): 始终自动回复。 */
export function businessAwayMessageScheduleAlways(): Record<string, Object> {
  return { '@type': 'businessAwayMessageScheduleAlways' };
}

/** businessAwayMessageScheduleOutsideOfOpeningHours 排期 (td_api.tl:880, 对照 td_api.h:2378):
 *  仅非营业时间自动回复 (依赖 setBusinessOpeningHours 已设置营业时间)。 */
export function businessAwayMessageScheduleOutsideOfOpeningHours(): Record<string, Object> {
  return { '@type': 'businessAwayMessageScheduleOutsideOfOpeningHours' };
}

/** businessAwayMessageScheduleCustom 排期 (td_api.tl:885, 对照 td_api.h:2392): 自定义时间段
 *  自动回复, startDate/endDate 为 Unix 秒时间戳。 */
export function businessAwayMessageScheduleCustom(startDate: number, endDate: number): Record<string, Object> {
  return { '@type': 'businessAwayMessageScheduleCustom', 'start_date': startDate, 'end_date': endDate };
}

/** 递归复制目录 (数据目录迁移用)。 */
async function copyDirRecursive(src: string, dst: string): Promise<void> {
  const st = fs.statSync(src);
  if (!st.isDirectory()) {
    fs.copyFileSync(src, dst);
    return;
  }
  if (!pathExists(dst)) {
    fs.mkdirSync(dst);
  }
  const names = fs.listFileSync(src);
  for (const name of names) {
    await copyDirRecursive(src + '/' + name, dst + '/' + name);
  }
}

/** 路径是否存在 (SDK 无 existsSync, 用 statSync try 判断) */
function pathExists(p: string): boolean {
  try {
    fs.statSync(p);
    return true;
  } catch (e) {
    return false;
  }
}

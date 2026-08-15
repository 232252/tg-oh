import { pushService, pushCommon } from '@kit.PushKit';
import { Ability } from '@kit.AbilityKit';
import { Logger } from './Logger';
import { Notifier } from './Notifier';
import { TDLibService, TDAuthState } from '../network/TDLibService';
import { AppConfig } from '../service/AppConfig';
import { History } from '../data/History';
import { Dialogs } from '../data/Dialogs';

const L: Logger = Logger.module('PushKitService');

/**
 * 华为 Push Kit 推送通道 (离线消息系统通知)
 * - init(ability): 获取推送 token → 登录 Ready 时注册到 TDLib (deviceTokenHuaweiPush)
 * - 消费端 (25-1): receiveMessage('DEFAULT', ability, cb) 注册"通知消息到达"回调 (前台/进程存活时)。
 *   推送仅"唤醒" — 内容渲染仍走 TDLib 更新流 (updateNewMessage → Notifier), 与官方客户端一致 (调研 §6-3)。
 * - pushReceiverId 持久化 (25-9): token + receiverId 落盘 AppConfig (账号维度键 pushToken_<acct>/
 *   pushReceiverId_<acct>, R52 P1-1); R53 起持久化值仅作到达匹配兜底与注销清位, 不再凭其跳过注册
 *   (本地持久化无法校验服务端注册存续, 见 sync 内注释; TDLib 同 token 注册幂等, 每次 Ready 重注册)
 * - token 轮换: 无运行时监听 — 手机端华为侧 token 变化后, 下次启动 init() 重新 getToken
 *   拿到新值自动重注册 (文档规定行为; 详见 init() 内注释)
 * - AGC 中途配置重试 (R52 P3-5): getToken 失败仅记录并降级, init() 幂等重入可重试 (见 init 内注释)
 * - 登录状态联动: Ready 注册 / 登出注销 (TDLib 语义: 空 token = deregister)
 * - R53 Y07 (域30-5 D5 遗留): 多账号后台扇出接入 — 到达推送按 receiverId 归属账号
 *   (acctOfReceiverId), 后台账号推送唤醒其客户端事件流 (loadChats 按账号直发),
 *   本地通知由 Notifier.onBackgroundEvent 扇出 (isNotifyFromAll 闸门); 活跃账号
 *   维持原 loadChats 路径。notifFromAll=false 时后台账号推送不唤醒 (零消费)
 * - 跨源去重 (R27-L6-4 / R40 FIX-17): 到达时与应用内已渲染消息比对 (History/Dialogs 缓存)
 *   + 10s 同消息时间窗兜底 — 防 AGC 开通后「系统推送通知 + 应用内实时消息」双重通知;
 *   载荷无 chatId/messageId 时降级走原路径 (仅唤醒), 见 onPushArrival/isDedupHit。
 *
 * 前置条件 (真机生效, 模拟器/未配置时静默降级):
 *   1. AppGallery Connect 开通推送服务并配置 client_id (module.json5 metadata) — R6-3 待用户注入
 *   2. module.json5 声明 ohos.permission.PUSH_KIT
 *   3. 应用使用华为签名安装 (debug 证书在 AGC 配置推送后亦可)
 * 未满足时 getToken() 抛错, 本服务 catch 静默, 不影响本地通知 (Notifier);
 * 前台重入 init() 可重试 (R52 P3-5, 见 init 内注释)。
 *
 * 进程被杀场景: 通知消息由系统直接展示; 透传消息的离线消费需 PushExtensionAbility
 * (module.json5 注册 extensionAbility, 属构建配置改动) — R8 待办, 见 report-R8-pushkit.md。
 */
export class PushKitService {
  private static instance: PushKitService;
  private token: string = '';
  /** R52 P1-1 (15-push): 按账号维度追踪注册 — key=账号序号 (TDLibService.getActiveIndex),
   *  替代原全局 registered 布尔: 多账号切号后活跃账号须独立注册, 旧账号注册保留
   *  (后台账号推送的基础, 配合 notifFromAll 扇出), 登出仅撤销该账号注册。
   *  账号序号在 authState 回调时可靠 (回调只针对活跃账号, switchAccount 先切 activeIndex 再广播),
   *  而 currentUserId 在切号广播时仍为旧值, 不可作键。 */
  private registeredByAcct: Map<number, string> = new Map<number, string>();
  private initDone: boolean = false;
  /** onAuthState 回调已注册标志 (R53 修复, 13-push:92): init 重入 (token 为空时重跑整段)
   *  防重复注册匿名回调 — onAuthState 无退订, 叠加注册导致回调翻倍 (sync 在途去重/注册表
   *  可兜底副作用, 但属冗余接线), 首次注册后置位, 重入直接跳过 */
  private authCbRegistered: boolean = false;
  /** 持久化键前缀 (AppConfig 通用 KV): 按账号序号后缀隔离 — pushToken_<acct>/pushReceiverId_<acct>,
   *  切号不复用他账号的 receiverId (R52 P1-1); 旧全局键 pushToken/pushReceiverId 为升级前残留,
   *  新注册成功后清空 (见 sync) */
  private static readonly KEY_PUSH_TOKEN_PREFIX: string = 'pushToken_';
  private static readonly KEY_PUSH_RECEIVER_ID_PREFIX: string = 'pushReceiverId_';
  private static readonly KEY_LEGACY_PUSH_TOKEN: string = 'pushToken';
  private static readonly KEY_LEGACY_PUSH_RECEIVER_ID: string = 'pushReceiverId';
  /** 到达节流窗口 (ms): 推送风暴 (多条消息连续推送) 时窗口内仅响应一次拉取 —
   *  唤醒拉取 (loadChats) 只补最新会话批次, 后续消息经 TDLib 更新流 (updateNewMessage) 自行到达 */
  private static readonly ARRIVAL_THROTTLE_MS: number = 5000;
  /** 跨源去重兜底时间窗 (ms) (R40 FIX-17 / R27-L6-4): 同 chatId+messageId 的推送到达
   *  10s 内仅响应一次 — 缓存比对未命中 (更新流未达, 推送先到) 时抑制重复推送
   *  (AGC 重试/双通道同消息重复到达); 主判定为 History/Dialogs 缓存比对, 见 isDedupHit */
  private static readonly DEDUP_WINDOW_MS: number = 10000;
  /** 跨源去重时间窗表上限 (质量红线 5: Map 必须有上限) */
  private static readonly DEDUP_MAX_TRACK: number = 200;
  /** 最近一次触发唤醒拉取的时间戳 (0=未触发过) */
  private lastArrivalAt: number = 0;
  /** R40 FIX-17 (R27-L6-4): 跨源去重时间窗表 — key = chatId + ':' + messageId → 首次到达时间戳。
   *  主判定是 History/Dialogs 缓存比对 (消息已渲染 → 跳过); 本表是缓存未命中时的兜底 */
  private recentPush: Map<string, number> = new Map<string, number>();
  /** 注册在途标志 (并发去重: onAuthState 回调与 init 末尾 sync 双路径防重复 registerDevice) */
  private syncing: boolean = false;
  /** 登出竞态标记 (账号维度, R52 P1-1): sync 在途 (该账号未入 registeredByAcct) 时登出, unregister 早退 →
   *  记录登出账号序号, sync 完成后凭此撤销刚完成的注册 (TDLib 语义: 注册后即使登出仍接收推送,
   *  须显式 deregister; 只撤销同账号注册, 不影响其它账号) */
  private unregisterPendingAcct: number = -1;
  /** 切号竞态补跑标记 (R52 P1-1): sync 在途期间活跃账号变化 (新账号 Ready 广播被 syncing 早退吞掉),
   *  置位后当前 sync 完成时对最新活跃账号补一次注册 (否则该账号直到下次状态事件才注册) */
  private syncRetryPending: boolean = false;

  static getInstance(): PushKitService {
    if (!PushKitService.instance) {
      PushKitService.instance = new PushKitService();
    }
    return PushKitService.instance;
  }

  /** 应用启动后调用 (EntryAbility.onWindowStageCreate)。幂等, 失败静默降级为仅本地通知。
   *  @param ability UIAbility 实例 — 到达回调注册必需 (receiveMessage 参数为 Ability, 由 EntryAbility 传 this) */
  async init(ability: Ability): Promise<void> {
    // R52 P3-5 (15-push): AGC 未配置时 getToken 失败 → 本进程内可重试 —
    // token 非空视为初始化完成, 重入直接返回; token 为空 (上次失败) 允许重跑整段。
    // 安全前提: 失败路径在任何注册动作之前 return, 重入无重复注册副作用 (receiveMessage
    // 同 pushType 重复注册报 1000900005, 不会走到)。当前接线 init() 仅由
    // EntryAbility.onWindowStageCreate 调用一次 — onForeground 前台重试未落地
    // (历史跨文件待办未执行), 实际重试窗口 = 下次进程启动重新 getToken; 手机端
    // token 轮换仍按文档规定行为在下次启动生效, 与本重试路径互不冲突。
    if (this.initDone && this.token.length > 0) return;
    this.initDone = true;

    // 1. 获取华为推送 token (未开通 AGC 推送/模拟器会抛错 → 静默降级)
    try {
      this.token = await pushService.getToken();
      if (this.token.length === 0) {
        L.warn('PushKit: 空 token, 推送不可用');
        return;
      }
      L.info('PushKit: token 获取成功 (%{public}s)', this.maskToken(this.token));
    } catch (e) {
      // 常见: 未配置 AGC client_id / 模拟器 / 非华为设备
      L.warn('PushKit: getToken 失败, 降级为仅本地通知: %{public}s', JSON.stringify(e));
      return;
    }

    // 2. 消费端框架 (25-1): 注册"通知消息到达"回调 (前台/进程存活时收到推送 → 唤醒联动)。
    //    API 依据: 本机 SDK (@hms.core.push.pushService.d.ts) receiveMessage(pushType, ability, onMessage) —
    //    调研报告 5.2 所述 pushService.on('pushMessageArrival') 在 API 26 SDK 已不存在 (HMS Core 重构后改由
    //    receiveMessage + PushExtensionAbility 承接), 以本机 SDK 实测为准。
    //    陷阱: 同 pushType 重复注册报 1000900005 (Messages of the same push type cannot be received repeatedly) —
    //    故依赖 initDone 幂等, 进程生命周期内仅注册一次, 无需 off。
    try {
      pushService.receiveMessage('DEFAULT', ability, (payload: pushCommon.PushPayload): void => {
        this.onPushArrival(payload);
      });
    } catch (e) {
      // 注册失败不影响系统级通知消息展示与本地通知, 仅留痕
      L.warn('PushKit: 注册到达回调失败: %{public}s', JSON.stringify(e));
    }

    // R18-PushKit (官方示例对齐): VoIP 类型注册 — 通话来电离线推送通道。
    //  - 官方示例类型字面量为 'VoIP' (push-kit-sample-code-clientdemo-arkts PushMessageAbility);
    //  - 需 AGC 开通 VoIP 能力, 未开通时注册可能抛错 — 静默, 不影响 DEFAULT 通道;
    //  - 到达语义与 DEFAULT 一致: 仅"唤醒" — 来电 UI 由 TDLib 更新流 updateCall 驱动
    //    (CallController 来电通知), 本回调不做通话业务。
    //  - 载荷格式待真机确认 (R52 P3-7): 与 AGC client_id 一并列入真机验证清单
    //    (decision-list 25-1 S1~S8, docs/pitfalls/kit-pushkit.md), 确认后回填本注释。
    try {
      pushService.receiveMessage('VoIP', ability, (payload: pushCommon.PushPayload): void => {
        this.onPushArrival(payload);
      });
    } catch (e) {
      L.warn('PushKit: 注册 VoIP 回调失败 (AGC 未开通 VoIP?): %{public}s', JSON.stringify(e));
    }

    // 3. token 轮换: pushService.on('tokenUpdate') (@since 18) 仅穿戴设备触发, 手机端不适用 —
    //    故不注册 (注册还要求传 UIAbility context 且手机端恒无回调, 接线无收益)。
    //    手机端按文档规定行为: 华为侧 token 轮换后, 下次启动 init() 重新 getToken 拿新值并重注册。
    //    (旧实现 pushService.on('tokenChange') 在本 SDK 不存在, 已移除)

    // 4. 登录状态联动 (立即回调一次当前状态)
    // R53 修复: init 重入 (getToken 失败后 token 为空允许重跑整段) 时回调仅注册一次 —
    // onAuthState 无退订, 每次重入都叠加注册会使回调数随重试次数翻倍
    if (!this.authCbRegistered) {
      this.authCbRegistered = true;
      TDLibService.getInstance().onAuthState((state: TDAuthState) => {
        if (state === TDAuthState.Ready) {
          this.sync();
        } else if (state === TDAuthState.None || state === TDAuthState.Closed) {
          this.unregister();
        }
      });
    }

    // 5. 已登录则立即注册 (init 可能在登录后调用)
    this.sync();
  }

  /** 消费端到达回调 (25-1): 推送仅"唤醒", 内容渲染仍走 TDLib 更新流 (updateNewMessage → Notifier, 与官方客户端一致)。
   *  - payload.data 为华为侧透传 JSON, Telegram 实际载荷格式需 AGC 真机验证;
   *    TDLib 文档规定 pushReceiverId 可用于匹配到达通知 — 见下方 R18 增强。
   *  - 未登录/登录中不做业务动作: 登录后 TDLib 更新流会自动补齐通知。 */
  private onPushArrival(payload: pushCommon.PushPayload): void {
    const dataLen: number = payload.data ? payload.data.length : 0;
    // 载荷类型: 'DEFAULT'=消息推送 / 'VOIP'=通话推送 (需 AGC 开通 VoIP 能力; 当前仅记录, 通话离线推送属扩展项)
    const pushType: string = (payload.type ?? 'DEFAULT') as string;
    L.info('PushKit: 消息到达 type=%{public}s dataLen=%{public}d', pushType, dataLen);
    // R18 增强 (25-1): 解析透传载荷, 按 pushReceiverId 匹配 — TDLib 文档规定 receiverId 可用于到达通知匹配
    // (防多账号/串号误唤醒; 华为侧实际字段名待 AGC 真机确认, 此处兼容 receiver_id/pushReceiverId 两种候选名
    //  — 字段契约见 docs/pitfalls/kit-pushkit.md, 与 RemoteNotificationExtAbility 两处人工同步,
    //   真机确认后须两处同改, 见 pickNum 注释; 匹配失败仅留痕不阻断 — 载荷无该字段时按"不校验"处理,
    //   保证推送功能不因字段差异失效。注: 若字段名错判 (实际字段未被候选覆盖), "不匹配即忽略"会误忽略
    //   本账号唤醒 — 保守方向正确, 真机 S1~S8 确认后回填本条注释 (R52 P3-6)。)
    // R52 P1-1 多账号 (R53 修复, 13-push:96): 后台账号注册保留 (notifFromAll 扇出), 到达匹配
    // 不限于活跃账号 — 与任一已注册账号匹配即不忽略 (acctOfReceiverId: 注册表 + 活跃
    // 账号持久化兜底); 无任何有效注册值时降级不校验 (保持原"未注册不校验"语义)
    // R53 Y07: 匹配结果同时确定推送归属账号 (pushOwner) — 后台账号推送唤醒其客户端
    // 事件流, 由 Notifier.onBackgroundEvent 扇出本地通知 (isNotifyFromAll 闸门在下方消费)
    // 解析结果提升到外层 (R40 FIX-17 跨源去重复用: 载荷含 chatId/messageId 时做应用内已渲染比对)
    let parsedData: Record<string, Object> | undefined = undefined;
    let pushOwner: number = TDLibService.getInstance().getActiveIndex();
    if (dataLen > 0) {
      try {
        parsedData = JSON.parse(payload.data as string) as Record<string, Object>;
        const cand: string = this.pickRaw(parsedData, 'receiver_id', 'pushReceiverId');
        if (cand !== '0') {
          const owner: number = this.acctOfReceiverId(cand);
          if (owner < 0) {
            L.warn('PushKit: 到达 receiverId=%{public}s 与本地已注册账号均不匹配, 忽略本次唤醒', cand);
            return;
          }
          pushOwner = owner;
        }
      } catch (e) {
        // 非 JSON 载荷 (系统通知消息通常不携带 data) — 正常路径, 不阻断
      }
    }
    // 唤醒账号鉴权: 活跃账号走全局态, 后台账号按其客户端 authState (各自独立)
    if (pushOwner === TDLibService.getInstance().getActiveIndex()) {
      if (TDLibService.getInstance().getAuthState() !== TDAuthState.Ready) {
        return;
      }
    } else {
      const ownerClient = TDLibService.getInstance().getAccount(pushOwner);
      if (!ownerClient || ownerClient.authState !== TDAuthState.Ready) {
        return;
      }
      // R53 Y07: 扇出总闸 — notifFromAll=false 时后台账号推送不唤醒 (无消费方, 节流表
      // 时间戳不更新, 后续开启扇出不受影响)
      if (!Notifier.getInstance().isNotifyFromAll()) {
        return;
      }
    }
    // R40 FIX-17 (R27-L6-4): 跨源去重 — 推送到达时与应用内已渲染消息比对 (History/Dialogs 缓存),
    // 命中 (消息已渲染/同消息 10s 内重复到达) → 跳过推送侧处理, 防「推送 + 应用内实时消息」双重通知;
    // 载荷无 chatId/messageId 时 isDedupHit 返回 false → 降级走原路径 (仅唤醒), 不阻断
    if (parsedData !== undefined && this.isDedupHit(parsedData)) {
      return;
    }
    // 到达节流: 推送风暴 (多条消息连续推送) 时, 窗口内仅响应一次拉取 —
    // 后续消息经 TDLib 更新流 (updateNewMessage) 自行到达, 无需逐条唤醒
    const now = Date.now();
    if (now - this.lastArrivalAt < PushKitService.ARRIVAL_THROTTLE_MS) {
      return;
    }
    this.lastArrivalAt = now;
    // 唤醒联动 (R52 P2-2): loadChats 真触发网络拉取 (TDLib 1.8.66 getChats 仅返回已载入
    // 会话列表、无 offset, 本身无增量收益), 拉取最新会话批次 → updateNewMessage/更新流驱动
    // 本地通知; 连接曾中断时 TDLib 重连后亦自动补流, 两者互补。
    // send() 恒返回 Promise (客户端未加载时 reject), 不会同步抛错, .catch 兜底即可
    // R53 Y07: 唤醒目标按推送归属账号 — 后台账号推送唤醒其客户端事件流 (扇出由
    // Notifier.onBackgroundEvent 消费); 活跃账号维持原 loadChats 路径
    if (pushOwner === TDLibService.getInstance().getActiveIndex()) {
      TDLibService.getInstance().loadChats(50).catch((e: Object) => {
        L.warn('PushKit: 到达后拉取失败: %{public}s', JSON.stringify(e));
      });
    } else {
      const ownerClient = TDLibService.getInstance().getAccount(pushOwner);
      if (ownerClient) {
        // R32 C7 范式: 内联对象字面量须对应显式类型 (arkts-no-untyped-obj-literals)
        const mainList: Record<string, Object> = { '@type': 'chatListMain' };
        ownerClient.send('loadChats', { 'chat_list': mainList, 'limit': 50 }).catch((e: Object) => {
          L.warn('PushKit: 后台账号 %{public}d 到达后拉取失败: %{public}s', pushOwner, JSON.stringify(e));
        });
      }
    }
  }

  /**
   * R40 FIX-17 (R27-L6-4): 跨源去重判定 — 推送到达时与应用内已渲染消息比对。
   *  - 主判定: 载荷含 chatId/messageId → 查 History/Dialogs 缓存, 消息已渲染 (应用内已消费,
   *    通知由 TDLib 更新流 updateNewMessage → Notifier 单源渲染) → 返回 true 跳过推送侧处理;
   *  - 兜底: 缓存未命中 (更新流未达, 推送先到) → 时间窗表 (DEDUP_WINDOW_MS) 内同 chatId+messageId
   *    重复到达抑制 (AGC 重试/双通道同消息);
   *  - 降级: 载荷无 chatId/messageId → 返回 false, 走原路径 (仅唤醒), 不阻断。
   *  @param parsed 已解析的透传 JSON 载荷 (parsedData)
   *  @returns true = 去重命中, 调用方跳过后续处理; false = 未命中, 走原路径 */
  private isDedupHit(parsed: Record<string, Object>): boolean {
    // 候选字段名: Telegram/TDLib 原生 snake_case 优先, camelCase 兼容 — 统一走 pickNum 双候选解析
    // (华为侧实际透传字段名待 AGC 真机确认, 契约见 docs/pitfalls/kit-pushkit.md;
    //  缺失/非法按 0 处理 → 命中不了守卫 → 降级原路径, 保证推送功能不因字段差异失效)
    const chatId: number = this.pickNum(parsed, 'chat_id', 'chatId');
    const messageId: number = this.pickNum(parsed, 'message_id', 'messageId');
    // 群/频道 chatId 恒为负, 仅 0 视为非法 (chatId>0 会把群/频道推送去重整段降级)
    if (chatId === 0 || messageId <= 0) {
      return false;
    }
    // 主判定 ①: Dialogs 缓存 — 推送消息即该会话最新已渲染消息 (topMessageId 由
    // updateChatLastMessage 维护); 会话未载入 (getById miss) 不臆断, 落入兜底
    const dlg = Dialogs.getInstance().getById(chatId);
    if (dlg !== undefined && dlg.topMessageId === messageId) {
      L.info('PushKit: 跨源去重命中 (Dialogs 已渲染 chatId=%{public}d msgId=%{public}d)', chatId, messageId);
      return true;
    }
    // 主判定 ②: History 缓存 — 当前打开会话的消息列表已含该消息 (已在屏上, 不弹通知)
    const h = History.getInstance();
    if (h.getDialogId() === chatId && h.containsMessage(messageId)) {
      L.info('PushKit: 跨源去重命中 (History 已渲染 chatId=%{public}d msgId=%{public}d)', chatId, messageId);
      return true;
    }
    // 兜底: 时间窗抑制 — 同 chatId+messageId 10s 内重复到达仅响应一次
    // (推送先于更新流到达时, 防 AGC 重试/双通道重复推送同消息)
    const key: string = chatId + ':' + messageId;
    const now: number = Date.now();
    const prev: number = this.recentPush.get(key) ?? 0;
    if (now - prev < PushKitService.DEDUP_WINDOW_MS) {
      L.info('PushKit: 跨源去重命中 (时间窗 chatId=%{public}d msgId=%{public}d)', chatId, messageId);
      return true;
    }
    this.recentPush.set(key, now);
    // 上限保护: 防止 Map 无限增长 (质量红线 5: Map 必须有上限; 淘汰范式同 Notifier.lastNotifyByChat)
    if (this.recentPush.size > PushKitService.DEDUP_MAX_TRACK) {
      const firstKey = this.recentPush.keys().next();
      if (!firstKey.done) {
        this.recentPush.delete(firstKey.value);
      }
    }
    return false;
  }

  /** 同步注册状态: 当前活跃账号已登录且有 token 时注册到 TDLib (按账号维度判定, 在途去重, 并发调用合并) */
  private async sync(): Promise<void> {
    const acctIdx: number = TDLibService.getInstance().getActiveIndex();
    if (this.registeredByAcct.has(acctIdx)) return;
    if (this.token.length === 0) return;
    if (TDLibService.getInstance().getAuthState() !== TDAuthState.Ready) return;
    if (this.syncing) {
      // 切号竞态 (R52 P1-1): 新账号 Ready 广播在上一账号注册在途时到达 (syncing 早退) →
      // 标记补跑, 当前 sync 完成时对最新活跃账号再注册 (否则该账号直到下次状态事件才注册)
      this.syncRetryPending = true;
      return;
    }
    this.syncing = true;
    try {
      // 25-9: pushReceiverId 持久化 (账号维度键) — R53 修复: 不再凭
      // "token 未变 + 本地已有 receiverId" 跳过注册 — 本地持久化无法校验服务端注册存续
      // (服务端注册被清/失效时跳过 → 本进程内推送长期失联); TDLib registerDevice 同 token
      // 幂等, 重复调用无副作用, 触发频率仅登录 Ready 事件与 init 末尾, 网络成本可忽略。
      // 持久化值保留用途: 到达匹配兜底 (isRegisteredReceiverId) 与注销后清位。
      const cfg = AppConfig.getInstance();
      try {
        // R54 C2: registerDevice 返回 int64 原文 (string) — Number() 截断 >2^53 的
        // pushReceiverId, 到达匹配会错配; 全链 string 比较
        const receiverId: string = await TDLibService.getInstance().registerDevice(this.token);
        // 登出竞态: await 期间该账号已登出 (unregister 早退置 unregisterPendingAcct, 或 authState 已离开 Ready)
        // → 撤销刚完成的注册, 防登出后推送残留 (TDLib 语义: 注册后即使登出仍接收推送, 须显式 deregister)
        if (this.unregisterPendingAcct === acctIdx || TDLibService.getInstance().getAuthState() !== TDAuthState.Ready) {
          if (this.unregisterPendingAcct === acctIdx) {
            this.unregisterPendingAcct = -1;
          }
          if (receiverId !== '0') {
            await TDLibService.getInstance().registerDevice('').catch(() => {});
          }
          L.info('PushKit: 账号 %{public}d 注册期间已登出, 已撤销本次注册', acctIdx);
          return;
        }
        if (receiverId !== '0') {
          // 落盘 (AppConfig 通用 KV, 失败静默不影响本次注册): 供到达匹配兜底读取
          cfg.setPreference(PushKitService.pushTokenKey(acctIdx), this.token);
          cfg.setPreference(PushKitService.pushReceiverIdKey(acctIdx), receiverId);
          // 清理升级前遗留的全局键 (旧实现无账号维度), 防后续到达匹配误读他账号值
          cfg.setPreference(PushKitService.KEY_LEGACY_PUSH_TOKEN, '');
          cfg.setPreference(PushKitService.KEY_LEGACY_PUSH_RECEIVER_ID, '0');
          this.registeredByAcct.set(acctIdx, receiverId);
          L.info('PushKit: 账号 %{public}d 设备注册成功 pushReceiverId=%{public}s', acctIdx, receiverId);
        } else {
          // R53 修复 (13-push:94): registerDevice 返回 0 = receiverId 解析失败, 不入注册表 —
          // 本进程内留待下次 sync 重试 (原实现误记已注册 → 进程内永不再试, 仅重启可恢复)
          L.warn('PushKit: 账号 %{public}d registerDevice 返回 0 (receiverId 解析失败), 不记已注册, 待下次 sync 重试', acctIdx);
        }
      } catch (e) {
        L.warn('PushKit: registerDevice 失败: %{public}s', JSON.stringify(e));
      }
    } finally {
      this.syncing = false;
      if (this.syncRetryPending) {
        // 切号竞态补跑: 注册最新活跃账号 (本进程已注册账号在表内, 补跑幂等, 至多递归一层)
        this.syncRetryPending = false;
        this.sync().catch((e: Object) => {
          L.warn('PushKit: 补跑注册失败: %{public}s', JSON.stringify(e));
        });
      }
    }
  }

  /** 注销当前活跃账号设备推送 (登出时调用; TDLib 语义: 空 token = deregister;
   *  只撤销该账号注册, 不影响其它账号 — 后台账号保留注册是 notifFromAll 扇出的基础, R52 P1-1) */
  private async unregister(): Promise<void> {
    const acctIdx: number = TDLibService.getInstance().getActiveIndex();
    if (!this.registeredByAcct.has(acctIdx)) {
      // 注册在途 (sync await 中, 该账号尚未入表) → 标记待撤销,
      // sync 完成后凭 unregisterPendingAcct 自撤销 (见 sync 登出竞态分支)
      if (this.syncing) {
        this.unregisterPendingAcct = acctIdx;
      }
      return;
    }
    this.unregisterPendingAcct = acctIdx;
    try {
      await TDLibService.getInstance().registerDevice('');
      this.registeredByAcct.delete(acctIdx);
      // 25-9: 注销成功才清持久化 (账号维度键); 失败保留 → 下次注册时被新值覆盖, 避免误清他账号值
      const cfg = AppConfig.getInstance();
      cfg.setPreference(PushKitService.pushTokenKey(acctIdx), '');
      cfg.setPreference(PushKitService.pushReceiverIdKey(acctIdx), '0');
      L.info('PushKit: 账号 %{public}d 设备已注销推送', acctIdx);
    } catch (e) {
      // 注销失败不阻塞登出
      L.warn('PushKit: 注销失败: %{public}s', JSON.stringify(e));
    } finally {
      this.unregisterPendingAcct = -1;
    }
  }

  /** 账号维度持久化键 (R52 P1-1): 多账号各账号独立 token/receiverId 落盘位 */
  private static pushTokenKey(acct: number): string {
    return PushKitService.KEY_PUSH_TOKEN_PREFIX + acct;
  }

  private static pushReceiverIdKey(acct: number): string {
    return PushKitService.KEY_PUSH_RECEIVER_ID_PREFIX + acct;
  }

  /** 到达匹配 (R52 P1-1 多账号, R53 修复): receiverId → 归属账号序号。
   *  - 主来源: 本进程注册表 registeredByAcct — 后台账号注册保留 (notifFromAll 扇出),
   *    到达推送按注册账号匹配, 不限于活跃账号;
   *  - 兜底: 活跃账号的持久化 receiverId (重启后 sync 前到达, 注册表尚未填充);
   *  - 未命中 → -1 (调用方忽略本次唤醒); 无有效注册值 (从未注册/未持久化) →
   *    回落活跃账号 (降级不校验, 防推送功能因字段差异失效, 与原语义一致)。
   *  R53 Y07: 返回值即推送归属账号 (pushOwner), 唤醒目标据此切换。 */
  private acctOfReceiverId(cand: string): number {
    let found: number = -1;
    this.registeredByAcct.forEach((id: string, idx: number) => {
      if (found < 0 && id === cand) {
        found = idx;
      }
    });
    if (found >= 0) return found;
    const acctIdx: number = TDLibService.getInstance().getActiveIndex();
    const savedId: string = String(AppConfig.getInstance().getPreference(
      PushKitService.pushReceiverIdKey(acctIdx), '0') as string);
    return (savedId === '0' || savedId === cand) ? acctIdx : -1;
  }

  /** 双候选字段解析 (R52 P3-4, 15-push): 华为侧透传字段名待 AGC 真机确认 (decision-list 25-1
   *  S1~S8, docs/pitfalls/kit-pushkit.md 字段契约表), snake_case 优先、camelCase 兼容。
   *  注意: RemoteNotificationExtAbility (独立进程) 与本文两处解析为人工同步契约,
   *  真机确认字段名后须两处同改, 不可只改其一。 */
  private pickNum(parsed: Record<string, Object>, snakeKey: string, camelKey: string): number {
    // chatId/messageId 等数值字段: Number 归一 (去重/会话定位语义)
    return Number(parsed[snakeKey] ?? parsed[camelKey] ?? 0);
  }

  /** R54 C2: 原始字符串取值 (receiverId 为 int64, Number() 截断 >2^53 会错配 —
   *  华为透传字段以字符串承载时原样返回; 数字形态 String 归一) */
  private pickRaw(parsed: Record<string, Object>, snakeKey: string, camelKey: string): string {
    return String(parsed[snakeKey] ?? parsed[camelKey] ?? '0');
  }

  /** 日志脱敏: 只显示 token 前 6 位 */
  private maskToken(t: string): string {
    if (t.length <= 6) return '***';
    return t.substring(0, 6) + '***';
  }
}

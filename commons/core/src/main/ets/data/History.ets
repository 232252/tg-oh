// R34 FIX-O6: 非 UI 数据类 toast 经窗口 UIContext (PermissionManager.showToast 先例:
// window.getLastWindow(AppContext.get()) → getUIContext().getPromptAction().showToast);
// 弃用模块级 promptAction.showToast (API 12+ 弃用, 见 History.showToast)
import { window } from '@kit.ArkUI'; // 窗口/UIContext: 非 UI 数据类经 getLastWindow 取 UIContext 弹 toast (陷阱见 kit-arkui.md §1.4)
import { rs } from '../service/ResText';
import { fileIo as fs } from '@kit.CoreFileKit'; // 沙箱文件 IO: 图片预处理/视频探测的 fd 打开与关闭
import { image } from '@kit.ImageKit'; // 图片解码 (ImageSource/PixelMap/ImagePacker): 宽高探测与 EXIF 归一/压缩
import { preprocessPhoto as preprocessPhotoOffload, probeVideoMeta as probeVideoMetaOffload } from '../network/MediaPreprocess'; // R53 Y03: 媒体预处理 taskpool 下放 (REMAINING_GAPS #11; AVPlayer/解码压缩在 worker 执行, 不再阻塞 UI)
import { Logger } from '../system/Logger';
import { TDLibService, TDError, TDLinkPreviewOptions } from '../network/TDLibService';
import { isTdPendingError, TD_TIMEOUT_CODE } from '../network/TDLibClient';
import { PendingOutbox, PendingOutboxItem } from '../service/PendingOutbox';
import { tdMessageToTGMessage, mediaTypeLabel } from '../service/mapper/Media';
import { parseRichText } from '../service/mapper/RichText';
import { tdForumTopicsToInfoList } from '../service/mapper/Chat';
import { TGDialog, TGMessage, TGMessageEntity, MessageStatus, MessageType, ForumTopicInfo, TGReaction, ChatType, SavedMessagesTopic, SavedMessagesTopicType, TGChatActionBar, createDefaultMessage } from '../model/Models';
import { Dialogs } from './Dialogs';
import { UiStore } from '../state/UiStore'; // P0 打开链: 唯一入口 UiStore.openChat (契约 REFACTOR §4.2)
import { MediaStore } from './MediaStore';
import { EditHistoryStore } from './EditHistoryStore'; // F07: 编辑历史本地快照 (getMessageEditHistory 引擎不可达的降级子集)
import { Notifier } from '../system/Notifier';
import { Haptics } from '../system/Haptics';
import { NetMonitor } from '../system/NetMonitor';
import { AppConfig } from '../service/AppConfig';
import { AppContext } from '../service/AppContext';
import { PerfMonitor } from '../system/PerfMonitor';
import { entitiesToMarkdown, generateEstimatedWaveform } from './HistoryUtils';
import { HistoryReplyResolver } from './HistoryReply';
import { cleanMessageText } from './TextCleaner'; // R38 FIX-03 (A3): 发送前文本净化 (RTL 控制符/多重变音符)

const L: Logger = Logger.module('History');
export type HistoryListener = (messages: TGMessage[]) => void;

/** R32 收口: 置顶选项 (arkts-no-obj-literals-as-types) */
interface PinOptions {
  onlyForSelf?: boolean;
  disableNotification?: boolean;
}

/** 媒体发送附加选项 (sendMediaPath/sendAlbumPath 共用; 可选字段缺省由 ?? false 兜底) */
export interface MediaSendOptions {
  hasSpoiler?: boolean;
  silent?: boolean;
}

/** 回复/编辑状态 (Composer 预览条) */
export interface ComposeState {
  mode: number;        // 0=普通 1=回复 2=编辑
  targetId: number;    // 目标消息 id
  targetText: string;  // 目标消息预览文本 (回复条显示; 引用时作为 quote 原文; 编辑模式=预填正文/caption)
  /** 目标消息发送者名 (回复预览条显示, tdesktop 行为) */
  targetName: string;
  /** 引用模式 (mode=1 时生效): 发送时带 quote 块而非仅回复关联 */
  quoteMode: boolean;
  /** 12-3 选区引用: 引用块文本 (消息原文的连续子串; 空=整条 targetText)。
   *  发送时 quote 用本字段, 位置由 findQuotePosition(targetText, quoteText) 自动推导
   *  (选区天然满足"可从原文定位"的 TDLib 服务端校验) */
  quoteText: string;
  /** 编辑预填目标消息实体 (03-3: 消息行直接携带, 编辑格式还原不再反查消息列表;
   *  列表未加载/消息已出内存时仍可还原格式) */
  targetEntities?: TGMessageEntity[];
}

export type ComposeStateListener = (state: ComposeState) => void;

const PAGE_SIZE = 50;
/** 消息列表内存上限 (超上限触发裁剪) */
const MSG_LIST_MAX = 3000;
/** 裁剪后保留条数 (双端策略: 看最新裁头部/翻历史裁尾部, 均保留该条数) */
const MSG_LIST_KEEP = 2000;
/** 46-2 (R10): 待发队列自动回放尝试上限 (超过后暂停自动回放, 条目保留供手动重发) */
const OUTBOX_MAX_REPLAY_ATTEMPTS = 3;
/** 46-2 (R10): 本进程入队项跳过回放的宽限窗口。
 *  超时挂起时 TDLib 内部请求仍在其网络队列中重试 (约 60s 退避, 连接恢复自会重发),
 *  宽限期内不重放防重复发送; 超过窗口视为请求已死 (或对非活跃账号事件不可见), 转回放兜底 */
const SESSION_OUTBOX_GRACE_MS = 90000;
/** F58 (R49, R48 A46 #1): 跨进程媒体项首轮回放前的收敛等待窗口。
 *  重启后 TDLib 恢复连接时, 被杀前已实际发出的本地媒体消息回执 (updateNewMessage /
 *  updateMessageSendSucceeded, 经 difference 同步或 update 流到达) 可能晚于 ready 沿;
 *  立即回放会与回执竞态 → 重复发送。首轮放行前等待该窗口让回执先收敛出队
 *  (媒体路径签名收敛, 见 payloadSignature/contentSignature), 窗口内未收敛再回放 */
const CROSS_PROCESS_REPLAY_DELAY_MS = 8000;

/** TDLib int53 数值解析 (同 mapper/RichText.ets:12 私有 num 精简副本: message_id 等
 *  int53 字段 JSON 为数字, 恒返回 number; int64 字符串字段请用 num64)。调用侧如
 *  updateChatReplyMarkup.reply_markup_message_id (tl:10329) 解析为 number 用 */
function num(v: Object | undefined): number {
  if (v === undefined) return 0;
  const n = v as number;
  return typeof n === 'number' && !isNaN(n) ? n : 0;
}

/**
 * 消息排序比较 (B-P0-1 修复): 本地乐观占位 (id 为负) 恒排列表末尾 = 聊天底部,
 * 正 id (服务端消息) 按 id 升序。
 * 原 `(a,b)=>a.id-b.id` 把负 id 占位排到数组首位 = 聊天最顶部 → 用户发送的消息
 * 显示在历史区顶部而非底部 ("消息显示不全/发消息看不到" 直接可见症状, 28 号专项 P0-1)。
 * 同时保持正 id 段升序不变式 (appendIncoming/replaceMessage/markRead 二分依赖)。
 */
function compareMessages(a: TGMessage, b: TGMessage): number {
  const aLocal: boolean = a.id < 0;
  const bLocal: boolean = b.id < 0;
  if (aLocal !== bLocal) return aLocal ? 1 : -1;   // 本地占位恒排末尾
  return a.id - b.id;                              // 同段按 id 升序 (负 id 段内顺序无所谓, 仅占位)
}

/** 二分插入/扫描用段序比较 (回归2 P1): messages[mid] 是否应排在 targetId 之前。
 *  正 id 段在前、负 id 段恒末尾; 同段按 id 升序。
 *  原 `id<0 || id<target` 谓词在"存在多个负 id 占位"时把正 id 插到负段之后、
 *  负 id 插到数组首位 — 与"负 id 恒末尾"不变式矛盾 (多占位/媒体上传 pending 场景)。 */
function msgBefore(m: TGMessage, targetId: number): boolean {
  if (m.id < 0 && targetId >= 0) return false;   // m 在负段, target 在正段 → m 在 target 之后
  if (m.id >= 0 && targetId < 0) return true;    // m 在正段, target 在负段 → m 在 target 之前
  return m.id < targetId;                        // 同段按 id
}

/** 两个 unix 秒时间戳是否同一天 (本地时区; 02-1 合并分组用)。
 *  复刻 features/history HistoryItemsBuilder.sameDay — commons 层不可反向 import features
 *  (check_arch R4), 故本地同构实现; 日期分隔条两侧的消息不得并入同一气泡组 */
function sameCalendarDay(a: number, b: number): boolean {
  const da = new Date(a * 1000);
  const db = new Date(b * 1000);
  return da.getFullYear() === db.getFullYear() && da.getMonth() === db.getMonth() && da.getDate() === db.getDate();
}

/** 在原消息文本中定位引用子串 (12-2 发送侧, td_api inputTextQuote.position)。
 *  大小写不敏感匹配 (与 TDLib 服务端 quote 匹配语义一致), 返回 UTF-16 code units 偏移
 *  (ArkTS indexOf 索引单位与 td_api.h position_ 约定相同); -1=未找到 → 调用方降级
 *  普通回复 (不带 quote, 防 TDLib 400)。
 *  注意: toLowerCase 在个别 Unicode 字符下可能改变码元长度, 导致偏移近似 (长文本极端
 *  场景可偏差 1-2 码元), 与 tdesktop 的做法一致, 服务端仅用于接收端高亮定位。 */
function findQuotePosition(original: string, quote: string): number {
  if (original.length === 0 || quote.length === 0) return -1;
  return original.toLowerCase().indexOf(quote.toLowerCase());
}
/** 自动下载预取窗口 (仅尾部最近 30 条媒体入队, 不再全表扫描; 原 80 条首屏媒体下载队列过长拖慢消息区) */
const AUTO_DL_WINDOW = 30;

/**
 * 消息区状态中枢 (参照 tdesktop data/history 语义)
 * - open(): getChatHistory → 时间正序消息列表 + 已读上报
 * - sendTextEx(): 乐观插入 → TDLib sendMessage → 真实消息替换 (R38 FIX-16: 旧 sendText 死方法已删);
 *   remindAt>0 定时提醒: 无占位, 消息进 Scheduled 区 (R55 FIX-06)
 * - 订阅 updateNewMessage/updateMessageEdited/updateChatReadOutbox 实时刷新
 */
export class History {
  private static instance: History;

  /** 经窗口 UIContext 弹 toast (数据类无组件上下文; PermissionManager.showToast 先例,
   *  窗口不可用静默 — toast 为辅助提示, 不阻断业务)。
   *  @kit.ArkUI 陷阱: getLastWindow 自 API 12 deprecated, 但 API 22 的 UIContext 尚无
   *  getWindow() → 沿用 + 外层 catch 兜底 (docs/pitfalls/kit-arkui.md:13) */
  private showToast(message: string): void {
    try {
      const ctx = AppContext.get();
      window.getLastWindow(ctx).then((win: window.Window) => {
        win.getUIContext().getPromptAction().showToast({ message: message });
      }).catch(() => {});
    } catch (e) {
      L.warn('History toast 展示失败 %{public}s', JSON.stringify(e));
    }
  }
  private messages: TGMessage[] = [];
  private dialogId: number = 0;
  /** 正在打开/首屏加载中的会话 id (在途去重: 0=无在途; open() 置位, loadFirstPage 最新代数完成/失败处清零) */
  private openingDialogId: number = 0;
  /** 已向 TDLib openChat 的会话 id (R54 A1: 0=未打开)。openChat/closeChat 在 TDLib 侧
   *  是 open_count 引用计数, 必须成对调用 — 用本字段保证幂等 (同会话重开不重复 open,
   *  切走/close 时只 close 一次), 防 open_count 垒高导致会话永不关闭 (消息不卸载/更新持续投递)。
   *  与 dialogId 独立: 首屏加载失败也视为已打开 (更新照常投递), 切走时统一 close。 */
  private openedChatId: number = 0;
  /** 在途首屏加载的 promise (open() 在途去重时复用: 调用方 .then(jumpToMessage) 等首屏完成而非立即执行;
   *  与 openingDialogId 同步置位/清理) */
  private openingPromise: Promise<void> | null = null;
  /** 在途首屏加载代数 (open()/close()/reset()/首屏完成处均 +1, 严格递增单调, 旧序号永不复用)。
   *  loadFirstPage 完成时仅最新代数才允许清在途标记,
   *  防 A→B→A 三并发窗口: 旧批次 A 完成时不得误清新批次 A 的在途标记 (二者 openingDialogId 相同无法区分) */
  private openingSeq: number = 0;
  /** 当前会话论坛话题缓存 (仅 isForum 会话加载, 空数组=非论坛) */
  private topics: ForumTopicInfo[] = [];
  /** 当前选中话题 id (0=全部; 非论坛会话恒为 0) */
  private currentTopicId: number = 0;
  /** 当前会话收藏夹子区缓存 (仅收藏夹会话加载, 空数组=非收藏夹/未加载; 域24) */
  private savedTopics: SavedMessagesTopic[] = [];
  /** 当前选中收藏夹子区 id (0=全部; 非收藏夹会话恒为 0; 域24) */
  private currentSavedTopicId: number = 0;
  /** 当前会话是否为收藏夹 (chatId===my_id; 驱动 updateSavedMessagesTopic 是否回灌; 域24) */
  private isSavedChat: boolean = false;
  /** 本人 user_id 缓存 (getMyUserId 解析; 0=未解析; 收藏夹判定复用, reset 清空) */
  private myUserId: number = 0;
  /** 最近一次加载错误 (UI 显示, 不再静默吞掉) */
  lastError: string = '';
  private loading: boolean = false;
  private loadingOlder: boolean = false;
  private noMoreOlder: boolean = false;
  private loadingNewer: boolean = false;
  private noMoreNewer: boolean = false;
  /** 已加载最旧消息 id (0=未初始化)。独立无缺口游标:
   *  头部被裁剪后 messages[0].id 前移, 该游标保持不动, loadOlder 据此续拉, 翻页不丢段 */
  private oldestLoadedId: number = 0;
  /** 视口是否在列表底部 (true=看最新; false=翻历史)。驱动 notify 双端裁剪策略 */
  private viewportAtBottom: boolean = true;
  /** R56 B-02: 翻历史期间到达的入站新消息挂起已读 (视口不在底部不立即标读,
   *  对齐 tdesktop 可见才读; 滚回底部由 setViewportAtBottom 补报) */
  private pendingReadOnReturn: boolean = false;
  private listeners: Set<HistoryListener> = new Set();
  private subscribed: boolean = false;
  /** 46-2 (R10): 本进程入队 outbox item id 集合 — 会话内项对应 TDLib 内部网络队列中
   *  仍存活的原始请求 (连接恢复后 TDLib 自会重发), ready 回放跳过之防重复发送,
   *  由 update 事件驱动收敛 (送达→出队+清占位; 请求失败→立即重放); 跨进程恢复项
   *  (TDLib 队列已随进程消失) 才由 ready 回放。dispose 不清空 — 切号后原账号项
   *  仍按"本进程入队"语义被 update 收敛, 不触发跨账号错误重放 */
  private sessionOutboxIds: Set<string> = new Set();
  /** F58 (R49, R48 A46 #1): 已享受过首轮收敛等待的跨进程项 id (每进程至多一次;
   *  进程重启 Set 清空 → 重启恢复项重新获得首轮延迟, 与"首轮回放"语义一致) */
  private outboxDelayGrantedIds: Set<string> = new Set();
  /** 46-2: 回放进行中标记 (防 ready 回调与 updateMessageSendFailed 触发回放重入) */
  private outboxReplaying: boolean = false;
  /** TDLib update 回调引用 (R61: 持久订阅实例字段 — dispose 不退订, 本 History 为单例,
   *  TDLibService 只分发活跃账号事件, 跨账号恒有效; 旧"dispose 退订防泄漏"语义已移除) */
  private updateCb: (update: Record<string, Object>) => void = () => {};
  /** 断线恢复回调引用 (同上: 持久订阅, dispose 不退订) */
  private reconnectCb: () => void = () => {};
  private composeState: ComposeState = { mode: 0, targetId: 0, targetText: '', targetName: '', quoteMode: false, quoteText: '' };
  private composeListeners: Set<ComposeStateListener> = new Set();
  /** R31-21-5: 当前会话操作条 (chat.action_bar, tl:3596; undefined=无)。
   *  open()/首屏加载 getChat 解析初值, updateChatActionBar 驱动增量; 切会话/重置清空 */
  private actionBar: TGChatActionBar | undefined = undefined;
  /** 操作条变化监听 (会话切换/updateChatActionBar 推送时触发, 传当前值或 undefined) */
  private actionBarListeners: Set<(bar: TGChatActionBar | undefined) => void> = new Set();
  /** 待跳转消息 id (搜索定位/回复跳转), 由 HistoryPanel 消费后清零 */
  private pendingJumpId: number = 0;
  /** 跳转目标消息高亮 id (1.8s 后由 UI 清除) */
  private highlightId: number = 0;
  /** 本会话是否有定时消息 (updateChatHasScheduledMessages, tl:10492; 入口条显示) */
  private hasScheduled: boolean = false;
  /** 本会话 forceReply 占位文案 (R11 收尾, REG-23 P0: updateChatReplyMarkup 驱动; Composer 输入区显示) */
  private forceReplyPlaceholder: string = '';

  hasScheduledMessages(): boolean {
    return this.hasScheduled;
  }

  /** forceReply 输入区占位 (回复键盘/强制回复; 无则空串, Composer 按 编辑>forceReply>默认 优先级取用) */
  getForceReplyPlaceholder(): string {
    return this.forceReplyPlaceholder;
  }
  /** 回复引用/用户名解析器 (拆出 → HistoryReply.ets; 注入原始消息数组/当前会话/通知回调) */
  private replyResolver: HistoryReplyResolver = new HistoryReplyResolver(
    () => this.messages, () => this.dialogId, () => this.notify());
  /** markRead 网络调用防抖定时器。
   *  viewMessages 取最大未读 id 上报 (幂等), 批量新消息场景合并成 ≤400ms 一次 TDLib 往返,
   *  防大群消息风暴 N 次网络请求。已读视觉态由 updateChatReadInbox 独立驱动, 延迟不可见。 */
  private markReadTimer: number = 0;
  /** 防抖窗口首次触发时间 (忙群 1.5s 上限强制发, 防持续复位永不触发) */
  private markReadFirstAt: number = 0;
  /** 待发已读上报快照 (reset/dispose flush 用) */
  private markReadPendingChatId: number = 0;
  private markReadPendingId: number = 0;
  /** 待发已读快照的论坛话题 id (0=非话题; 线程级已读 PC_21 B2, flush 时据此选 MessageSource) */
  private markReadPendingTopicId: number = 0;
  /** 已读扫描游标 (markRead 已覆盖到的最大 id, 防每次调用全表重扫; 上报幂等故可提前推进) */
  private markReadCursor: number = 0;
  /** markReadCursor 对应的论坛话题 id (话题切换后旧游标失效, 归零重扫) */
  private markReadTopicId: number = 0;
  /** P2 (06-data-history.md:105): 已读回执处理位点 — updateChatReadOutbox 已处理的最大
   *  last_read_outbox_message_id (服务端单调递增); 增量扫描 (cursor, readMax] 区间, 防大群
   *  已读风暴逐事件全表遍历; 会话切换/重置随 markReadCursor 一并归零 (跨会话 id 不可比) */
  private readOutboxCursor: number = 0;
  /** P2 修复 (R53 001): poll id → 消息 id 映射 (updatePoll 高频事件免全表扫描)。
   *  TDLib poll id 全局唯一不复用 → 映射一旦建立恒有效; 消息被移除/裁剪时
   *  findMsgIndex 二分 miss 回退线性扫描, 不会错标其他消息 (无需随列表变更失效) */
  private pollMsgIds: Map<string, number> = new Map();
  /** notify 合并节流 (同 Dialogs 模式, 大群高频 update 不再逐事件全量回调监听者) */
  private notifyTimer: number = 0;
  private notifyDirty: boolean = false;
  /** spoiler 揭示状态会话级缓存 (消息身份 key → 已揭示片段索引集);
   *  会话级而非消息级: 滚动往返/切会话不丢, reset() 不清空 (M5);
   *  key 由调用方拼账号前缀 (MessageBubble.spoilerKey 含 currentUserId, 多账号隔离防串号) */
  private revealedSpoilers: Map<string, Set<number>> = new Map<string, Set<number>>();
  /** spoiler 揭示缓存上限 (超限淘汰最旧; 与消息列表裁剪上限 3000 同量级) */
  private static readonly REVEALED_SPOILERS_MAX: number = 3000;
  /** 消息级 UI 标志会话级缓存 (M3/M4: 长文本展开/引用块展开; 键=账号前缀|dialogId|msgId|text长度|标志名)。
   *  会话级而非消息级: 滚动往返/切会话不丢, reset() 不清空 (同 revealedSpoilers M5 惯例);
   *  每实例 @State 快照在滚动复用后按此恢复, 池实例间共享 (跨实例复用不丢) */
  private messageFlags: Map<string, boolean> = new Map<string, boolean>();
  /** 消息级 UI 标志缓存上限 (超限淘汰最旧) */
  private static readonly MESSAGE_FLAGS_MAX: number = 2000;

  static getInstance(): History {
    if (!History.instance) {
      History.instance = new History();
    }
    return History.instance;
  }

  /** 当前会话消息列表 (话题/子区过滤视图; 过滤元素与全窗同对象引用)。
   *  约束 (P3, 06-data-history.md:114): 返回内部数组引用 — 调用方不得增删/重排元素;
   *  修改元素字段会被下一轮 fanout 的 rebuildAttachFlags 全量重算覆盖 (attach* 标志
   *  由 fanout 统一重写, 其余字段按既有语义由持有方负责) */
  getMessages(): TGMessage[] {
    // 选中话题时按 message_thread_id 过滤显示
    if (this.currentTopicId > 0) {
      const filtered = this.messages.filter((m) => m.messageThreadId === this.currentTopicId);
      // 02-1: 话题过滤后相邻关系改变 — 全量列表的合并标记在过滤视图下不适用
      // (两消息在全量列表被其他话题消息隔开, 过滤后相邻, tdesktop 话题视图是独立
      // 历史, 相邻即分组候选), 按过滤后序列重算 (report-R9-fix-merge.md §4.A2 / V5)。
      // 对象共享: 元素与 this.messages 同引用, 此处覆盖的是过滤视图语义,
      // 下一次 fanout 会按全量列表重新置位, 二者互不串扰。
      this.rebuildAttachFlagsFor(filtered);
      return filtered;
    }
    // 收藏夹子区模式 (域24): 按 savedMessagesTopicId 过滤显示。与 forum 分支互斥 —
    // 收藏夹会话恒非论坛 (currentTopicId 恒 0)。子区视图消息由 getSavedMessagesTopicHistory
    // 精准拉取 (天然同子区), 过滤是安全网: 混流来源 (updateNewMessage/翻页窗口) 不泄漏他子区
    if (this.currentSavedTopicId > 0) {
      const filtered = this.messages.filter((m) => m.savedMessagesTopicId === this.currentSavedTopicId);
      this.rebuildAttachFlagsFor(filtered);
      return filtered;
    }
    return this.messages;
  }

  /** 整窗消息是否为空 (不受话题过滤影响 — getMessages 在选中话题时被过滤为空,
   *  用于"列表是否已加载"判定必须看整窗, 防论坛会话被误判为空反复重开) */
  hasMessages(): boolean {
    return this.messages.length > 0;
  }

  /** R40 FIX-17 (R27-L6-4): 指定消息是否已在当前整窗列表 (已渲染/已载入)。
   *  全窗判定, 不受话题/收藏夹子区过滤影响 (过滤视图元素与全窗同对象, 消息在窗内即已消费);
   *  供 PushKitService 推送到达时与应用内已渲染消息比对 (跨源去重主判定 ②)。
   *  仅对当前打开会话有意义 — 调用方须先比对 getDialogId() === chatId。 */
  containsMessage(messageId: number): boolean {
    return this.messages.findIndex((m: TGMessage): boolean => m.id === messageId) >= 0;
  }

  getDialogId(): number {
    return this.dialogId;
  }

  /** 视口位置上报 (HistoryPanel.onScrollIndex 调用), 驱动 notify 双端裁剪策略 */
  setViewportAtBottom(v: boolean): void {
    this.viewportAtBottom = v;
    // R56 B-02: 翻历史 (不在底部) 期间到达的入站新消息未标读 (视口门控, 对齐 tdesktop
    // 可见才读语义); 滚回底部时补报已读 — 防"上翻阅读过的消息在他端仍显示未读"
    if (v && this.pendingReadOnReturn) {
      this.pendingReadOnReturn = false;
      this.markRead();
    }
  }

  /** 当前会话话题列表 (非论坛返回空数组) */
  getTopics(): ForumTopicInfo[] {
    return this.topics;
  }

  /** 当前选中话题 id (0=全部) */
  getCurrentTopicId(): number {
    return this.currentTopicId;
  }

  /** R56 E1: 话题视图未读分隔边界 — 话题模式 (currentTopicId>0) 返回线程级已读游标
   *  (markReadCursor, 与 markRead 上报的线程读指针一致; 会话级 readInboxMaxId 不随
   *  话题阅读推进, 构建层若用它定位分隔条会双向错: 话题读完分隔残留/会话指针越过
   *  后未读话题不显示); 非话题返回 0 (构建层回退会话级指针)。 */
  getTopicReadBoundary(): number {
    return this.currentTopicId > 0 ? this.markReadCursor : 0;
  }

  /**
   * 切换话题 (0=全部)。
   * 选中话题时用 getChatMessageThreadHistory 按thread精准拉取, 不再全量拉取+客户端过滤。
   * 选0(全部)时退回 getChatHistory 全量拉取。
   */
  setCurrentTopic(topicId: number): void {
    if (this.currentTopicId === topicId) return;
    // chat_id 可为负 (群组/频道), 判空用 === 0
    if (this.dialogId === 0) return; // 无打开会话时不发起请求 (守卫)
    // P1-A4: 话题切换作废在途 open/loadFirstPage 批次 (代数 +1, 防全量首页结果
    // 晚到覆盖刚加载的话题首页; 原缺失 → 切话题后全量首页覆盖 → oldestLoadedId 锚错
    // → 话题内 loadOlder 提前 noMoreOlder 停滞)
    this.openingSeq++;
    this.openingDialogId = 0;
    this.openingPromise = null;
    this.currentTopicId = topicId;
    this.messages = [];
    this.noMoreOlder = false;
    this.noMoreNewer = false;
    // 话题切换整窗重载 → 重置游标 (loadTopicFirstPage/loadFirstPage 成功后重新初始化)
    this.oldestLoadedId = 0;
    // 回归20 P2: 话题切换是整窗切换关键路径, 立即扇出不等 150ms 节流 (原 notify 在
    // 合并窗口内被延迟 → 切话题后中栏短暂残留旧话题内容)
    this.notifyNow();
    if (topicId > 0) {
      this.loadTopicFirstPage(this.dialogId, topicId);
    } else {
      this.loadFirstPage(this.dialogId);
    }
  }

  /** 按话题ID精准拉取首页消息 (替代全量拉取+客户端过滤) */
  private async loadTopicFirstPage(chatId: number, topicId: number): Promise<void> {
    // 回归8/15 P2: 捕获代数 — A→B→A 快速三连切时旧批次不得覆盖新批次
    // (setCurrentTopic 先 bump openingSeq 再调本函数, 捕获恒为最新, 无副作用)
    const seq = this.openingSeq;
    this.loading = true;
    this.lastError = '';
    try {
      try {
        // P2 修复 (06-data-history.md:107): getChat 超时放大至 30s — 与 loadFirstPage 的 H1
        // 修复同源 (TDLib GetChatHistoryRequest set_tries(4) 弱网最坏 40s+, 默认 15s 会先超时)
        const chatRaw = await TDLibService.getInstance().getChat(chatId, 30000);
        // R31-21-5: 首屏 getChat 同步操作条初值 (updateChatActionBar 事件未送达前的显示兜底)
        this.syncActionBar(chatRaw, chatId, seq);
      } catch (e) {
        L.error('getChat 失败 chat=%{public}d err=%{public}s', chatId, JSON.stringify(e));
      }
      const res = await TDLibService.getInstance().getChatMessageThreadHistory(chatId, topicId, PAGE_SIZE);
      if (this.dialogId !== chatId || this.currentTopicId !== topicId || this.openingSeq !== seq) return;
      const raw: Record<string, Object>[] = (res['messages'] as Record<string, Object>[]) ?? [];
      const list: TGMessage[] = [];
      for (const m of raw) {
        list.push(tdMessageToTGMessage(m, chatId));
      }
      list.sort(compareMessages);
      // R54 A3: 与窗口期增量消息合并去重 (防整窗替换丢消息)
      this.messages = this.mergeWindow(list);
      // 整窗首载 → 游标以列表最旧消息为锚 (含合并的既有消息, 防锚点指向窗内)
      this.oldestLoadedId = this.messages.length > 0 ? this.messages[0].id : 0;
      this.replyResolver.resolveAll();
      // P1 修复 (R53 001): 话题首页窗口按会话 readOutboxMaxId 标注已读
      this.applyReadOutboxState();
      this.notify();
      this.markRead();
      this.autoDownloadMedia();
    } catch (e) {
      // 竞态守卫: 加载期间已切会话/话题/新批次, 丢弃旧批次错误不污染当前 UI
      if (this.dialogId !== chatId || this.currentTopicId !== topicId || this.openingSeq !== seq) return;
      this.lastError = JSON.stringify(e);
      L.error('getChatMessageThreadHistory 失败 chat=%{public}d topic=%{public}d err=%{public}s', chatId, topicId, this.lastError);
      this.notify();
    } finally {
      // 回归8 P2: 与 catch 同构守卫 (切话题后旧批次不得清新批次的 loading)
      if (this.dialogId === chatId && this.currentTopicId === topicId && this.openingSeq === seq) {
        this.loading = false;
      }
    }
  }

  /** 加载会话话题列表 (仅论坛会话; 失败静默, 顶部条不显示) */
  async loadTopicsIfForum(chatId: number): Promise<void> {
    const dlg = Dialogs.getInstance().getById(chatId);
    if (!dlg || !dlg.isForum) {
      // 竞态守卫: 非论坛分支会同步清 topics, 已切会话时禁止清新会话的话题状态
      if (this.dialogId !== chatId) return;
      this.topics = [];
      this.currentTopicId = 0;
      return;
    }
    try {
      const res = await TDLibService.getInstance().getForumTopics(chatId, 30);
      if (this.dialogId !== chatId) return; // 竞态保护
      this.topics = tdForumTopicsToInfoList(res);
      this.notify();
    } catch (e) {
      // 非论坛/无权限/网络异常静默 (顶部条保持隐藏)
      L.warn('loadTopicsIfForum 失败 chat=%{public}d: %{public}s', chatId, JSON.stringify(e));
    }
  }

  // ==================== 收藏夹子区 (域24, FIX-24a 数据层) ====================

  /** 当前会话收藏夹子区列表 (非收藏夹返回空数组; loadSavedMessagesTopics 触发后由
   *  updateSavedMessagesTopic 回灌, 24b 子区列表页消费) */
  getSavedTopics(): SavedMessagesTopic[] {
    return this.savedTopics;
  }

  /** 当前会话是否为收藏夹 (self chat, chatId===my_id; 由 open→loadSavedTopicsIfSaved 判定,
   *  UI 层据此切换子区标签页/隐藏普通话题条)。命名 isSavedChatMode 避免与私有字段
   *  isSavedChat 同名冲突 (ArkTS 字段/方法同名字面量冲突) */
  isSavedChatMode(): boolean {
    return this.isSavedChat;
  }

  // ==================== R31-21-5 会话操作条 (chat.action_bar) ====================

  /** 当前会话操作条 (undefined=无; 仅私聊/群/频道适用, 由服务端 updateChatActionBar 驱动) */
  getActionBar(): TGChatActionBar | undefined {
    return this.actionBar;
  }

  /** 订阅操作条变化 (传当前值或 undefined; 会话切换/服务端推送均触发) */
  onActionBarChanged(cb: (bar: TGChatActionBar | undefined) => void): void {
    this.actionBarListeners.add(cb);
  }

  removeActionBarListener(cb: (bar: TGChatActionBar | undefined) => void): void {
    this.actionBarListeners.delete(cb);
  }

  /** 解析 TDLib chat.action_bar / updateChatActionBar.action_bar (tl:3634-3659;
   *  六型 ChatActionBar 的通用字段子集, null/undefined=无状态条)。
   *  type 与具体类型 @type 同名, 字段语义见 Models.TGChatActionBar 批注 */
  private parseActionBar(raw: Record<string, Object> | null | undefined): TGChatActionBar | undefined {
    if (raw === undefined || raw === null) return undefined;
    const t = raw['@type'] as string | undefined;
    if (t === undefined || !t.startsWith('chatActionBar')) return undefined;
    return {
      type: t,
      canUnarchive: (raw['can_unarchive'] as boolean) === true,
      title: (raw['title'] as string) ?? '',
      isChannel: (raw['is_channel'] as boolean) === true,
      requestDate: (raw['request_date'] as number) ?? 0,
    };
  }

  /** 从 getChat 结果同步操作条 (open 首屏路径; 仅在仍是最新代数时落值, 防旧批次覆盖) */
  private syncActionBar(chatRaw: Record<string, Object> | undefined, chatId: number, seq: number): void {
    if (this.dialogId !== chatId || this.openingSeq !== seq) return;
    this.actionBar = this.parseActionBar(chatRaw === undefined ? undefined : (chatRaw['action_bar'] as Record<string, Object>));
    this.notifyActionBar();
  }

  /** 操作条变化扇出 (独立小通道, 不触发消息列表全量重建) */
  private notifyActionBar(): void {
    const bar: TGChatActionBar | undefined = this.actionBar;
    this.actionBarListeners.forEach((cb) => {
      try {
        cb(bar);
      } catch (e) { /* 忽略单个监听者异常 */ }
    });
  }

  /** 收藏夹子区"标为已读" (24b 菜单项): TDLib 无 readSavedHistory 等价封装, 复用
   *  viewMessages 按子区最近消息 id 推进读指针 — 子区已读状态由服务端按消息读位点
   *  (SavedMessagesManager on_update_read_all_monoforum_inbox) 收敛, 仅本子区消息被标已读,
   *  其他子区更新的消息不受影响; lastMessageId<=0 (无消息) 时静默无操作 */
  async markSavedTopicRead(topicId: number): Promise<void> {
    const st = this.savedTopics.find((s: SavedMessagesTopic): boolean => s.topicId === topicId);
    if (st === undefined || st.lastMessageId <= 0) return;
    await TDLibService.getInstance().viewMessages(this.dialogId, [st.lastMessageId]);
  }

  /** 当前选中收藏夹子区 id (0=全部) */
  getCurrentSavedTopicId(): number {
    return this.currentSavedTopicId;
  }

  /**
   * 切换收藏夹子区 (0=全部)。选中子区用 getSavedMessagesTopicHistory 按子区精准拉取
   * (tl:11649, 与 getChatHistory 是两套方法), 全部视图退回 getChatHistory 全量拉取
   * (收藏夹会话历史 = 全部已保存消息, 含各子区混流; 域24 §3.3 第 1 项 / 风险 6)。
   */
  setCurrentSavedTopic(topicId: number): void {
    if (this.currentSavedTopicId === topicId) return;
    if (this.dialogId === 0) return; // 无打开会话时不发起请求 (守卫, 同 setCurrentTopic)
    // 同 setCurrentTopic 模式: 子区切换作废在途 open/loadFirstPage 批次 (防全量首页
    // 晚到覆盖刚加载的子区首页), 整窗重载重置游标
    this.openingSeq++;
    this.openingDialogId = 0;
    this.openingPromise = null;
    this.currentSavedTopicId = topicId;
    this.messages = [];
    this.noMoreOlder = false;
    this.noMoreNewer = false;
    this.oldestLoadedId = 0;
    // 切换关键路径立即扇出, 不等 150ms 节流 (同 setCurrentTopic 回归20 P2 语义)
    this.notifyNow();
    if (topicId > 0) {
      this.loadSavedTopicFirstPage(this.dialogId, topicId);
    } else {
      this.loadFirstPage(this.dialogId);
    }
  }

  /** 按子区 ID 精准拉取首页消息 (getSavedMessagesTopicHistory; 替代全量拉取+客户端过滤) */
  private async loadSavedTopicFirstPage(chatId: number, topicId: number): Promise<void> {
    // 捕获代数: 快速连切时旧批次不得覆盖新批次 (同 loadTopicFirstPage 模式)
    const seq = this.openingSeq;
    this.loading = true;
    this.lastError = '';
    try {
      try {
        // P2 修复 (06-data-history.md:107): getChat 超时放大至 30s — 与 loadFirstPage 的 H1
        // 修复同源 (TDLib GetChatHistoryRequest set_tries(4) 弱网最坏 40s+, 默认 15s 会先超时)
        const chatRaw = await TDLibService.getInstance().getChat(chatId, 30000);
        // R31-21-5: 首屏 getChat 同步操作条初值 (updateChatActionBar 事件未送达前的显示兜底)
        this.syncActionBar(chatRaw, chatId, seq);
      } catch (e) {
        L.error('getChat 失败 chat=%{public}d err=%{public}s', chatId, JSON.stringify(e));
      }
      const res = await TDLibService.getInstance().getSavedMessagesTopicHistory(topicId, PAGE_SIZE);
      if (this.dialogId !== chatId || this.currentSavedTopicId !== topicId || this.openingSeq !== seq) return;
      const raw: Record<string, Object>[] = (res['messages'] as Record<string, Object>[]) ?? [];
      const list: TGMessage[] = [];
      for (const m of raw) {
        const tg = tdMessageToTGMessage(m, chatId);
        this.enrichSavedTopicId(m, tg);
        list.push(tg);
      }
      list.sort(compareMessages);
      // R54 A3: 与窗口期增量消息合并去重 (防整窗替换丢消息)
      this.messages = this.mergeWindow(list);
      // 整窗首载 → 游标以列表最旧消息为锚 (含合并的既有消息, 防锚点指向窗内)
      this.oldestLoadedId = this.messages.length > 0 ? this.messages[0].id : 0;
      this.replyResolver.resolveAll();
      // P1 修复 (R53 001): 收藏夹子区首页窗口按会话 readOutboxMaxId 标注已读
      this.applyReadOutboxState();
      this.notify();
      this.markRead();
      this.autoDownloadMedia();
    } catch (e) {
      // 竞态守卫: 加载期间已切会话/子区/新批次, 丢弃旧批次错误不污染当前 UI
      if (this.dialogId !== chatId || this.currentSavedTopicId !== topicId || this.openingSeq !== seq) return;
      this.lastError = JSON.stringify(e);
      L.error('getSavedMessagesTopicHistory 失败 chat=%{public}d topic=%{public}d err=%{public}s', chatId, topicId, this.lastError);
      this.notify();
    } finally {
      if (this.dialogId === chatId && this.currentSavedTopicId === topicId && this.openingSeq === seq) {
        this.loading = false;
      }
    }
  }

  /** 加载收藏夹子区列表 (仅收藏夹会话 = 与自己的私聊, chatId === my_id; TDLib user 对象
   *  无 is_self 字段 (td_api.h:39925) → 判定走 getOption("my_id"), getMyUserId 封装)。
   *  loadSavedMessagesTopics (tl:11641) 仅 limit 参数返回 ok, 列表经 updateSavedMessagesTopic
   *  (handleUpdate 分支 upsertSavedTopic) 回灌; 失败静默 (子区不支持/旧服务器 → 保持"全部"
   *  视图不白屏, 对应 PC markUnsupported 语义, 域24 风险 3) */
  private async loadSavedTopicsIfSaved(chatId: number): Promise<void> {
    const dlg = Dialogs.getInstance().getById(chatId);
    const maybePrivate = dlg !== undefined && dlg.__tdUser !== undefined;
    if (!maybePrivate) {
      // 竞态守卫: 非私聊分支会同步清子区状态, 已切会话时禁止清新会话的状态 (同 loadTopicsIfForum)
      if (this.dialogId !== chatId) return;
      this.savedTopics = [];
      this.currentSavedTopicId = 0;
      this.isSavedChat = false;
      return;
    }
    if (this.myUserId <= 0) {
      try {
        this.myUserId = await TDLibService.getInstance().getMyUserId();
      } catch (e) {
        L.error('getMyUserId 失败 err=%{public}s', JSON.stringify(e));
        return;
      }
    }
    if (chatId !== this.myUserId) {
      if (this.dialogId !== chatId) return;
      this.savedTopics = [];
      this.currentSavedTopicId = 0;
      this.isSavedChat = false;
      return;
    }
    if (this.dialogId !== chatId) return; // 竞态保护
    this.isSavedChat = true;
    try {
      await TDLibService.getInstance().loadSavedMessagesTopics(100);
    } catch (e) {
      L.warn('loadSavedMessagesTopics 失败 chat=%{public}d: %{public}s', chatId, JSON.stringify(e));
    }
  }

  /** 回填消息的收藏夹子区归属: mapper 未解析 messageTopicSavedMessages 变体 (td_api.h:21695,
   *  仅 messageTopicForum/DirectMessages 落地, 见 mapper/Media.ets:1441-1451) → 数据层按
   *  topic_id.@type === 'messageTopicSavedMessages' 取 saved_messages_topic_id。
   *  收藏夹"全部"视图 (getChatHistory) 混流各子区消息, 子区视图过滤依赖此字段 */
  private enrichSavedTopicId(m: Record<string, Object>, tg: TGMessage): void {
    const topicObj = m['topic_id'] as Record<string, Object> | undefined;
    if (topicObj !== undefined && topicObj !== null && (topicObj['@type'] as string) === 'messageTopicSavedMessages') {
      tg.savedMessagesTopicId = Number(topicObj['saved_messages_topic_id'] ?? 0);
    }
  }

  /** updateSavedMessagesTopic 载荷 → SavedMessagesTopic (savedMessagesTopic tl:29238;
   *  类型三态 tl:29264/29278/29292) */
  private savedTopicFromRaw(t: Record<string, Object>): SavedMessagesTopic {
    const typeObj = t['type'] as Record<string, Object> | undefined;
    let type = SavedMessagesTopicType.Unknown;
    let sourceChatId = 0;
    if (typeObj !== undefined && typeObj !== null) {
      const tt = typeObj['@type'] as string;
      if (tt === 'savedMessagesTopicTypeMyNotes') {
        type = SavedMessagesTopicType.MyNotes;
      } else if (tt === 'savedMessagesTopicTypeAuthorHidden') {
        type = SavedMessagesTopicType.AuthorHidden;
      } else if (tt === 'savedMessagesTopicTypeSavedFromChat') {
        type = SavedMessagesTopicType.SavedFromChat;
        sourceChatId = Number(typeObj['chat_id'] ?? 0);
      }
    }
    // 最近消息摘要 (last_message; 文本取 text/caption, 媒体取类型标签)
    let lastText = '';
    let lastDate = 0;
    let lastId = 0;
    const lm = t['last_message'] as Record<string, Object> | undefined;
    if (lm !== undefined && lm !== null && (lm['@type'] as string) === 'message') {
      lastDate = Number(lm['date'] ?? 0);
      lastId = Number(lm['id'] ?? 0);
      const c = lm['content'] as Record<string, Object> | undefined;
      if (c !== undefined && c !== null) {
        const ct = c['@type'] as string;
        const ft = (ct === 'messageText' ? c['text'] : c['caption']) as Record<string, Object> | undefined;
        lastText = ft !== undefined && ft !== null ? ((ft['text'] as string) ?? '') : '';
        if (lastText.length === 0 && ct !== 'messageText') {
          lastText = ct === 'messagePhoto' ? rs('placeholder_photo', '[照片]')
            : ct === 'messageVideo' ? rs('placeholder_video', '[视频]')
            : ct === 'messageVoiceNote' ? rs('placeholder_voice', '[语音]')
            : ct === 'messageAudio' ? rs('placeholder_music', '[音乐]')
            : ct === 'messageDocument' ? rs('placeholder_file', '[文件]')
            : ct === 'messageAnimation' ? rs('placeholder_gif', '[GIF]')
            : ct === 'messageSticker' ? rs('placeholder_sticker', '[贴纸]')
            : ct === 'messageLocation' ? rs('placeholder_location', '[位置]')
            : ct === 'messagePoll' ? rs('placeholder_poll', '[投票]')
            : ct === 'messageContact' ? rs('placeholder_contact', '[联系人]')
            : rs('placeholder_media', '[媒体]');
        }
      }
    }
    return {
      topicId: Number(t['id'] ?? 0),
      type: type,
      sourceChatId: sourceChatId,
      isPinned: t['is_pinned'] === true,
      order: Number(t['order'] ?? 0),
      lastMessageText: lastText,
      lastMessageDate: lastDate,
      lastMessageId: lastId,
    };
  }

  /** 子区增/改回灌 (updateSavedMessagesTopic; 已存在同 id 覆盖, 新增按 order 大→小插入) */
  private upsertSavedTopic(t: Record<string, Object>): void {
    const st = this.savedTopicFromRaw(t);
    const idx = this.savedTopics.findIndex((s: SavedMessagesTopic): boolean => s.topicId === st.topicId);
    if (idx >= 0) {
      this.savedTopics[idx] = st;
    } else {
      this.savedTopics.push(st);
      this.savedTopics.sort((a: SavedMessagesTopic, b: SavedMessagesTopic): number => b.order - a.order);
    }
  }

  /** 清空子区历史 (deleteSavedMessagesTopicHistory tl:11657; 24b 删除入口直调)。
   *  成功后移除本地子区缓存; 删除的是当前选中子区 → 退回"全部"视图 */
  async deleteSavedTopic(topicId: number): Promise<void> {
    await TDLibService.getInstance().deleteSavedMessagesTopicHistory(topicId);
    this.savedTopics = this.savedTopics.filter((s: SavedMessagesTopic): boolean => s.topicId !== topicId);
    if (this.currentSavedTopicId === topicId) {
      this.currentSavedTopicId = 0;
      this.loadFirstPage(this.dialogId);
    }
    this.notify();
  }

  onChanged(cb: HistoryListener): void {
    this.listeners.add(cb);
  }

  removeListener(cb: HistoryListener): void {
    this.listeners.delete(cb);
  }

  private notify(): void {
    // 消息列表硬上限 (超 MSG_LIST_MAX 裁剪到 MSG_LIST_KEEP)。
    // 双端策略: viewportAtBottom=true(看最新) 裁头部保留最新 MSG_LIST_KEEP;
    // viewportAtBottom=false(翻历史) 裁尾部保留最旧 MSG_LIST_KEEP,
    // 防 loadOlder 刚加载的旧消息被立刻裁掉导致翻页停滞。
    // 大群长期驻留消息会让内存线性增长, LazyForEach 只渲染可视区但数据仍驻留。
    if (this.messages.length > MSG_LIST_MAX) {
      const excess = this.messages.length - MSG_LIST_KEEP;
      if (this.viewportAtBottom) {
        this.messages = this.messages.slice(excess);
      } else {
        this.messages = this.messages.slice(0, MSG_LIST_KEEP);
      }
    }
    // 合并节流 (同 Dialogs 模式): 首次立即扇出, 150ms 窗口内后续调用合并为一次
    if (this.notifyTimer === 0) {
      this.fanout();
      this.notifyTimer = setTimeout((): void => {
        this.notifyTimer = 0;
        if (this.notifyDirty) {
          this.notifyDirty = false;
          this.fanout();
        }
      }, 150) as number;
      return;
    }
    this.notifyDirty = true;
  }

  /** 立即扇出 (清 150ms 合并节流; 会话切换等关键路径需 UI 立即响应, 不等节流窗口) */
  private notifyNow(): void {
    if (this.notifyTimer !== 0) {
      clearTimeout(this.notifyTimer);
      this.notifyTimer = 0;
      this.notifyDirty = false;
    }
    this.fanout();
  }

  /** 高频就地更新专用节流 (已读回执/互动信息等): 首击不立即扇出, 统一收敛进 150ms 合并窗口,
   *  防大群高频 update 各自触发一次全量 UI 重建 (notify() 首击即扇出的语义不适用) */
  private notifyDeferred(): void {
    if (this.notifyTimer === 0) {
      this.notifyTimer = setTimeout((): void => {
        this.notifyTimer = 0;
        if (this.notifyDirty) {
          this.notifyDirty = false;
          this.fanout();
        }
      }, 150) as number;
    }
    this.notifyDirty = true;
  }

  private fanout(): void {
    // 02-1: 扇出前重算连续消息合并标记 (attachPrev/attachNext)。
    // 所有消息列表变更路径 (首屏/翻页/插入/替换/删除/重发/就位更新) 最终汇聚到 fanout,
    // 在此单点计算保证任意监听者拿到的快照分组一致, 免于在各变更点逐处维护 (新增路径漏调
    // 也不会产出脏标记 — 每次扇出全量重算)。O(n) 线性扫描, 相对紧随其后的 UI 全量重建可忽略。
    this.rebuildAttachFlags();
    // R6-3 诊断: 监听器丢失 = 扇出空转, 渲染冻结 (rebuild 日志缺位时先查这里)
    if (this.listeners.size === 0) {
      L.warn('History.fanout 无监听器 msgs=%{public}d — 渲染层未订阅', this.messages.length);
    }
    for (const cb of this.listeners) {
      try {
        cb(this.messages);
      } catch (e) {
        // 忽略单个监听器异常
        L.warn('History.fanout cb异常: %{public}s', JSON.stringify(e));
      }
    }
  }

  /** 连续消息合并时间窗 (秒): 相邻消息 date 差小于该值才允许并入同一气泡组。
   *  PC 对照 tdesktop kAttachMessageToPreviousSecondsDelta=900 (history_view_element.cpp:96) */
  private static readonly ATTACH_DELTA_SECONDS: number = 900;

  /** 02-1 合并谓词: 相邻两条消息 (prev 在前, cur 在后) 是否并入同一气泡组。
   *  PC 语义逐条对照 tdesktop Element::computeIsAttachToPrevious (history_view_element.cpp:2196-2249):
   *  非服务消息 (isService) + 同发送者 (from 相同) + 时间窗 (|Δdate| < 900s,
   *  kAttachMessageToPreviousSecondsDelta=:96) + 同话题 (topicRootId 相同) + 同日
   *  (首条当日消息带 DateBadge 阻断) + 未读条边界阻断 (UnreadBar 阻断)。
   *  注: PC 实际无"同类型"限制 (survey 02-1 表述不精确, 分组代理 report-R9-fix-merge.md 同判):
   *  文本/媒体/语音/相册同发送者连续消息同样成组; 相册 (media group) 亦无特判,
   *  相册边缘消息与相邻消息按同一谓词贴附 (组内其余消息 HiddenByGroup 不参与)。
   *  本端未移植项: megagroup 匿名 rank 比较 (element.cpp:2240-2248) 与 inlineReplyMarkup
   *  hiddenBy(media) 判定 (bot 键盘场景) — 影响面极小, 见待验证项。
   *  本地占位 (负 id, Sending/Failed) 不参与合并 — 发送中/失败态与真实消息视觉差异大,
   *  替换为真实 id 后由 rebuildAttachFlags 自动重算并入组 (tdesktop pending 消息可贴附,
   *  本端有意暂缓, 见报告)。 */
  private canAttachToPrevious(prev: TGMessage, cur: TGMessage, unreadId: number): boolean {
    // 服务消息 (撤回/系统通知等) 恒独立 (tdesktop isService; mapper 部分 service 分支
    // 仅置 mediaType=Service 不写 serviceAction (Media.ets:767-772), 双条件防御)
    if (prev.serviceAction.length > 0 || cur.serviceAction.length > 0) return false;
    if (prev.mediaType === MessageType.Service || cur.mediaType === MessageType.Service) return false;
    // 本地占位 (负 id) 不合并 (发送中/失败态独立展示, 替换为真实消息后自动重算)
    if (prev.id <= 0 || cur.id <= 0) return false;
    // 前条可见内联键盘断组 (tdesktop: previousMarkup && !hiddenBy(media), element.cpp:2218;
    // 键盘按钮悬于气泡下方, 并入组会破坏键盘与气泡的视觉一体性)
    if (prev.replyMarkup !== undefined) return false;
    // 同发送者 (from 相同; 频道匿名帖 fromId=频道 chat id, 同源一致) + 同进出向
    // (Saved Messages 自收自发场景防错并, tdesktop sameDirection 同义)
    if (prev.fromId === 0 || prev.fromId !== cur.fromId) return false;
    if (prev.isOutgoing !== cur.isOutgoing) return false;
    // 时间窗 (tdesktop: abs(prev.date - item.date) < 900s)
    if (Math.abs(prev.date - cur.date) >= History.ATTACH_DELTA_SECONDS) return false;
    // 同话题 (tdesktop topicRootId 相同; 论坛多话题消息在整窗列表内交错, 不可跨话题合并)
    if (prev.messageThreadId !== cur.messageThreadId) return false;
    // 同日 (日期分隔条两侧不合并, 渲染层会在其间插 DateBadge)
    if (!sameCalendarDay(prev.date, cur.date)) return false;
    // 未读分隔条: 首条未读消息不并入已读段 (渲染层会在其间插 UnreadBar)
    if (unreadId > 0 && !prev.isOutgoing && !cur.isOutgoing
      && prev.id <= unreadId && cur.id > unreadId) return false;
    return true;
  }

  /** 02-1 对指定序列重算合并标记 (attachPrev/attachNext 成对写入)。
   *  由 fanout 在扇出前对全量列表调用, 话题视图由 getMessages 对过滤后序列调用
   *  (过滤后相邻关系改变, 见 getMessages 注释); 全量重算幂等, 无需增量维护。
   *  相册组内消息同样成对置位 — 渲染层 (albumGroupRole) 以组首 msg.attachPrev /
   *  组尾 msg.attachNext 作为相册气泡的组边界, 组内标志不消费。
   *  O(n) 线性扫描, 相对紧随其后的 UI 全量重建可忽略。 */
  private rebuildAttachFlagsFor(list: TGMessage[]): void {
    const dlg = Dialogs.getInstance().getById(this.dialogId);
    const unreadId: number = dlg !== undefined ? dlg.readInboxMaxId : 0;
    for (let i = 0; i < list.length; i++) {
      list[i].attachPrev = false;
      list[i].attachNext = false;
    }
    for (let i = 1; i < list.length; i++) {
      if (this.canAttachToPrevious(list[i - 1], list[i], unreadId)) {
        list[i - 1].attachNext = true;
        list[i].attachPrev = true;
      }
    }
  }

  /** 02-1 重算全量列表合并标记 (fanout 扇出前单点调用, 见 fanout 注释) */
  private rebuildAttachFlags(): void {
    this.rebuildAttachFlagsFor(this.messages);
  }

  reset(): void {
    // 切换会话/账号前先补发未落地的已读上报 (原定时器被直接丢弃导致快速切会话丢已读回执)
    this.flushMarkRead();
    if (this.notifyTimer !== 0) {
      clearTimeout(this.notifyTimer);
      this.notifyTimer = 0;
      this.notifyDirty = false;
    }
    this.messages = [];
    this.dialogId = 0;
    // R54 A1: 会话打开标记随 reset 作废。不发 closeChat — reset 走切号/登出路径,
    // 此时 TDLibService 已路由到新账号, 对旧会话发 close 会误关新账号同 id 会话;
    // 已读 flush 已由上方 flushMarkRead() 承担, 旧账号 client 销毁时 open 标记随之消亡
    this.openedChatId = 0;
    // 在途 open 一并作废 (防 reset 后旧批次完成时误判为新会话在途);
    // 代数 +1 而非归零: 归零会让在途旧批次与快速重开的新批次序号碰撞 (R01 回归)
    this.openingDialogId = 0;
    this.openingPromise = null;
    this.openingSeq++;
    this.noMoreOlder = false;
    this.noMoreNewer = false;
    // 重置游标与视口裁剪策略 (重置语义 = 全新会话状态)
    this.oldestLoadedId = 0;
    this.viewportAtBottom = true;
    // 重置话题状态
    this.topics = [];
    this.currentTopicId = 0;
    // 重置收藏夹子区状态 (域24; 切号后 my_id 变化, myUserId 一并作废下次重解析)
    this.savedTopics = [];
    this.currentSavedTopicId = 0;
    // R31-21-5: 重置清操作条 (登出/切号后不残留上一账号状态条)
    this.actionBar = undefined;
    this.isSavedChat = false;
    this.myUserId = 0;
    // 已读游标随会话重置作废 (新会话从零重扫, 防跨会话复用旧游标漏扫)
    this.markReadCursor = 0;
    this.markReadTopicId = 0;
    this.pendingReadOnReturn = false;   // R56 B-02: 挂起已读随会话作废 (新会话从底部起, 无需补报)
    this.readOutboxCursor = 0;   // 已读回执位点同随会话作废 (跨会话 id 不可比, P2 游标)
    this.hasScheduled = false;
    this.replyResolver.clear();   // 回复引用/用户名缓存随会话重置 (拆出 → HistoryReply.ets)
    // 清跳转/高亮残留 (切账号后防新会话首次 fanout 消费旧跳转 id 滚到不存在的消息)
    this.pendingJumpId = 0;
    this.highlightId = 0;
    // 注意: revealedSpoilers 不在此清空 —— 会话级 spoiler 揭示状态切会话不丢 (M5)
  }

  /** 读 spoiler 揭示状态 (未命中返回 undefined; 键=账号前缀|dialogId|msgId|text长度) */
  getRevealedSpoilers(key: string): Set<number> | undefined {
    return this.revealedSpoilers.get(key);
  }

  /** 写 spoiler 揭示状态 (会话级持久, 滚动往返/切会话不丢; 超上限淘汰最旧) */
  setRevealedSpoilers(key: string, revealed: Set<number>): void {
    if (this.revealedSpoilers.size >= History.REVEALED_SPOILERS_MAX) {
      const firstKey = this.revealedSpoilers.keys().next();
      if (!firstKey.done) {
        this.revealedSpoilers.delete(firstKey.value);
      }
    }
    this.revealedSpoilers.set(key, revealed);
  }

  /** 读消息级 UI 标志 (未命中返回 false; 键=账号前缀|dialogId|msgId|text长度|标志名) */
  getMessageFlag(key: string): boolean {
    return this.messageFlags.get(key) ?? false;
  }

  /** 写消息级 UI 标志 (会话级持久, 滚动往返/切会话不丢; 超上限淘汰最旧) */
  setMessageFlag(key: string, value: boolean): void {
    if (this.messageFlags.size >= History.MESSAGE_FLAGS_MAX) {
      const firstKey = this.messageFlags.keys().next();
      if (!firstKey.done) {
        this.messageFlags.delete(firstKey.value);
      }
    }
    this.messageFlags.set(key, value);
  }

  /** 关闭当前会话显示态 (删除会话等场景由 Dialogs 调用):
   *  清 dialogId/messages/错误/loading 并立即通知; 保留监听器以便后续重开 */
  close(): void {
    this.openingDialogId = 0;
    this.openingPromise = null;
    // 代数 +1 而非归零: 归零破坏单调性, 在途旧批次序号可能与重开后新批次碰撞 (R01 回归)
    this.openingSeq++;
    // R54 A1: close 即通知 TDLib 关闭会话 (引用计数成对; flush 草稿/已读 + 消息卸载)
    if (this.openedChatId !== 0) {
      const prevOpenedId = this.openedChatId;
      this.openedChatId = 0;
      TDLibService.getInstance().closeChat(prevOpenedId).catch(() => {});
    }
    this.dialogId = 0;
    this.messages = [];
    this.lastError = '';
    this.loading = false;
    this.notifyNow();
  }

  /** 立即发送待定的已读上报并清定时器 */
  private flushMarkRead(): void {
    if (this.markReadTimer !== 0) {
      clearTimeout(this.markReadTimer);
      this.markReadTimer = 0;
    }
    // R-2 回归修复: 判空用 !== 0 — chat_id 可为负 (群组/频道), 原 > 0 把群聊待发已读丢弃
    if (this.markReadPendingChatId !== 0 && this.markReadPendingId > 0) {
      const chatId = this.markReadPendingChatId;
      const ids: number[] = [this.markReadPendingId];
      this.sendViewMessages(chatId, ids, this.markReadPendingTopicId);
    }
    this.markReadPendingChatId = 0;
    this.markReadPendingId = 0;
    this.markReadPendingTopicId = 0;
    this.markReadFirstAt = 0;
  }

  /** 单条消息就地更新后刷新 (翻译/本地编辑等场景, 不重拉列表) */
  refreshOne(msgId: number): void {
    const idx = this.messages.findIndex((m: TGMessage): boolean => m.id === msgId);
    if (idx >= 0) {
      const list: TGMessage[] = this.messages.slice();
      this.messages = list;
      this.notify();
    }
  }

  /** R54 A3: 整窗替换前与窗口期内增量到达的消息合并去重。getChatHistory RPC 往返期间
   *  updateNewMessage 已 appendIncoming 的消息若被整窗覆盖丢弃, TDLib 不会重发 →
   *  弱网下静默漏消息。规则: 保留现有消息中 id 不在新窗内的条目与窗合并排序,
   *  同 id 以新窗为准 (服务端真值)。窗口期增量消息恒比窗新 (新到达), 对首载语义无影响;
   *  跳转重载场景既有旧消息在窗上, 合并后整链无缺口 (同 tdesktop 不整窗清空)。 */
  private mergeWindow(list: TGMessage[]): TGMessage[] {
    if (this.messages.length === 0 || list.length === 0) return list;
    const have = new Set<number>();
    for (const m of list) have.add(m.id);
    const kept: TGMessage[] = [];
    for (const m of this.messages) {
      if (!have.has(m.id)) kept.push(m);
    }
    if (kept.length === 0) return list;
    const merged: TGMessage[] = kept.concat(list);
    merged.sort(compareMessages);
    return merged;
  }

  /** 打开会话: 拉取历史 (时间正序) + 上报已读 */
  /** 15-1: 清除会话未读反应 (打开会话自动调用; 失败静默可重试)。
   *  readAllChatReactions (td_api.h:55164-55181) 成功后本地立即清零会话徽标
   *  (对齐 clearAllMentions 本地清零模式, HistoryPanel.ets:2147); 服务端随后推送
   *  updateChatUnreadReactionCount=0 (Dialogs.ets:1208) 与逐条 updateMessageUnreadReactions
   *  空载荷 (本文件 updateMessageUnreadReactions 分支) 双保险同步气泡高亮。 */
  private clearUnreadReactions(chatId: number): void {
    TDLibService.getInstance().readAllChatReactions(chatId).then(() => {
      const dlg = Dialogs.getInstance().getById(chatId);
      if (dlg !== undefined) {
        dlg.unreadReactionsCount = 0;
        Dialogs.getInstance().requestNotify();
      }
    }).catch(() => {
      // 失败静默: 徽标保持原值, 下次打开会话自动重试
    });
  }

  /** 16-7: 清除会话未读投票 (打开会话自动调用, 对标 PC 打开会话即已读语义)。
   *  本地立即清零徽标 (Dialogs.clearUnreadPollVotes; 无服务端权威可依赖前 UI 不滞留),
   *  同时调 readAllChatPollVotes (td_api.h:55143) 同步服务端 — 成功后 TDLib 亦推送
   *  updateChatUnreadPollVoteCount=0 (Dialogs.ets 消费) 双保险; 失败静默,
   *  本地已清零无 UI 残留, 下次打开自动重试。 */
  private clearUnreadPollVotes(chatId: number): void {
    Dialogs.getInstance().clearUnreadPollVotes(chatId);
    TDLibService.getInstance().readAllChatPollVotes(chatId).catch(() => {
      // 失败静默: 服务端未读标记保留, 下次打开会话自动重试
    });
  }

  /** R43 A4 (R42 A9-O1): 打开会话本地先行清零未读徽标。
   *  串行门: open → loadFirstPage (getChat 30s + getChatHistory 30s + 空列表退避重试)
   *  → markRead (400ms 防抖) → sendViewMessages, 弱网下未读清零滞留窗口达分钟级。
   *  本地先行: 首屏加载开始前置 unreadCount=0 + lastMessageIsRead (入站顶部消息乐观
   *  已读) + requestNotify, 对齐 readAllChats 本地清零模式 (Dialogs.ets:530);
   *  markRead 防抖链保留作服务端确认 — updateChatReadInbox 权威 readInboxMaxId/
   *  unread_count 回灌覆盖 (Dialogs.ets:1269-1275), 差集自动收敛。
   *  注意: 不本地推进 readInboxMaxId — 它是服务端权威指针, markRead 用它抬扫描游标
   *  (本文件:2627), 乐观推进会短路已读上报 → 服务端未读残留, 差集回灌会弹回旧未读。
   *  论坛门控: 论坛会话 unreadCount 为全话题未读聚合, 打开论坛 ≠ 读全部话题
   *  (话题已读走 loadTopicFirstPage→markRead(topicId) 线程指针, tl:3186);
   *  isForum 或话题视图 (currentTopicId>0) 一律跳过, 不清会话徽标。 */
  private clearUnreadLocalFirst(dialogId: number): void {
    // 话题视图门控 (open 入口时恒 0, 防御未来"打开即进话题"路径不清会话徽标)
    if (this.currentTopicId > 0) return;
    const dlg = Dialogs.getInstance().getById(dialogId);
    if (dlg === undefined || dlg.isForum || dlg.unreadCount <= 0) return;
    dlg.unreadCount = 0;
    // 入站顶部消息乐观已读 (outgoing 由 readOutboxMaxId 约束, 不越界; 服务端回流后重算)
    if (!dlg.lastMessageIsOutgoing && dlg.topMessageId > 0) {
      dlg.lastMessageIsRead = true;
    }
    Dialogs.getInstance().requestNotify();
  }

  async open(dialogId: number): Promise<void> {
    // 在途去重: 同会话首屏加载进行中时复用同一 promise 而非直接 return (void),
    // 否则调用方 .then(jumpToMessage) 立即执行, 跳转与首屏 loadFirstPage 并发写 messages 导致目标消息跳转丢失
    if (this.openingDialogId === dialogId && this.openingPromise !== null) {
      return this.openingPromise;
    }
    // 切会话前先补发未落地的已读上报 (原防抖定时器被切会话 clearTimeout 丢弃导致丢已读回执)
    this.flushMarkRead();
    // 上次首屏加载残留错误时允许重开重试 (否则错误会话永远无法通过再次点击恢复)
    if (this.dialogId === dialogId && this.messages.length > 0 && this.lastError.length === 0) {
      // F02 修复: 重复点击已打开会话不再裸 return — 补一次立即通知, UI 因重建/异常残留
      // 旧内容时可自愈刷新 (notifyNow 幂等, 仅重发当前快照); 在途首屏加载的去重仍由上方
      // openingPromise 分支承担, 本分支只处理"已加载完成"场景, 不破坏去重语义
      // 15-1: 重复点击同样视为"打开会话" → 补清未读反应 (首开失败场景下次点击自愈)
      this.clearUnreadReactions(dialogId);
      // 16-7: 重复点击同样补清未读投票 (对齐未读反应语义)
      this.clearUnreadPollVotes(dialogId);
      // R65-G2: 同会话重开同样本地清零未读徽标 + 补发服务端已读上报 — 原实现只在全量
      // 路径 (首开) 清零, 日常"打开→返回→来新消息→再点同一会话"全落本早退分支, 侧栏
      // 徽章永不清零 (真机复现)。clearUnreadLocalFirst 内部含论坛/话题/零未读门控;
      // markRead 走既有 400ms 防抖 + 幂等游标, 重复点击零副作用
      this.clearUnreadLocalFirst(dialogId);
      this.markRead();
      this.notifyNow();
      return;
    }
    this.openingDialogId = dialogId;
    this.openingSeq++;
    const switched = this.dialogId !== dialogId;
    // R54 A1: 切会话先 close 旧会话 (openChat/closeChat 引用计数成对; 仅 close 已标记
    // 打开的会话, 防同会话重开把 open_count 垒高)。closeChat 触发草稿/已读 flush 与
    // 消息卸载 (MessagesManager.cpp close_dialog), 失败静默 — 未 close 仅残留更新投递
    if (switched && this.openedChatId !== 0 && this.openedChatId !== dialogId) {
      const prevOpenedId = this.openedChatId;
      this.openedChatId = 0;
      TDLibService.getInstance().closeChat(prevOpenedId).catch(() => {});
    }
    this.dialogId = dialogId;
    this.messages = [];
    // R43 A4 (R42 A9-O1): 首屏加载开始前本地先行清零未读徽标 (不等服务端回流;
    // 论坛门控在 clearUnreadLocalFirst 内部, markRead 防抖链保留作服务端确认)
    this.clearUnreadLocalFirst(dialogId);
    // 切会话: forceReply 占位随会话重置 (updateChatReplyMarkup 会按新会话重新驱动)
    this.forceReplyPlaceholder = '';
    // 切会话清空回复/编辑预览状态, 防残留指向旧会话消息 (tdesktop 行为)
    if (switched) {
      this.cancelCompose();
      // 切会话: 丢弃旧会话排队中的媒体下载 (未开始的直接取消, 释放队列让新会话图片/视频优先)
      MediaStore.getInstance().cancelPending();
    }
    this.noMoreOlder = false;
    this.noMoreNewer = false;
    // 切会话重置游标与视口裁剪策略 (首载成功后由 loadFirstPage 重新初始化)
    this.oldestLoadedId = 0;
    this.viewportAtBottom = true;
    // R-2 回归修复: 已读游标按会话复位 — 消息 id 按会话独立编号, 旧会话游标 (如 4000)
    // 会让新会话消息 (id 全 ≤ 旧游标) 被二分整体跳过 → 已读上报不发、未读角标卡死
    this.markReadCursor = 0;
    this.markReadTopicId = 0;
    this.pendingReadOnReturn = false;   // R56 B-02: 切会话挂起已读作废 (新会话从底部起)
    this.readOutboxCursor = 0;   // 已读回执位点同按会话复位 (P2 游标, 跨会话 id 不可比)
    this.loading = false; // 重置 loading 状态, 允许新会话立即加载
    // 切换会话重置话题状态 (选中话题/列表, 非论坛会话为空)
    this.currentTopicId = 0;
    this.topics = [];
    // 切换会话重置收藏夹子区状态 (域24; 非收藏夹会话恒空; myUserId 跨会话复用不清)
    this.currentSavedTopicId = 0;
    this.savedTopics = [];
    this.isSavedChat = false;
    // R31-21-5: 切会话清操作条 (新会话初值由首屏 getChat/updateChatActionBar 回填;
    // 立即扇出防旧会话状态条在加载期残留)
    this.actionBar = undefined;
    this.notifyActionBar();
    // 清上次加载错误, 防同会话重开时 UI 残留错误态
    this.lastError = '';
    // 会话切换关键路径立即扇出, 不等 150ms 节流 (原节流下中栏切换有延迟感)
    this.notifyNow();
    // 记录在途 promise 供去重分支复用 (loadFirstPage 内部全 catch 不 reject, 失败语义不变)
    const opening: Promise<void> = this.loadFirstPage(dialogId);
    this.openingPromise = opening;
    // R54 A1: 通知 TDLib 本会话已打开 — 群/频道消息级实时更新 (updateMessageContent/
    // updateMessageInteractionInfo/updateMessageUnreadReactions 等) 仅对打开中的会话投递
    // (is_update_sent 闸门), 不开则 History 的消费分支形同虚设; 同时触发频道差量补齐。
    // 幂等: 仅未标记打开时调, 防同会话重开把 open_count 垒高。失败静默 (降级为无实时更新)
    if (this.openedChatId !== dialogId) {
      this.openedChatId = dialogId;
      TDLibService.getInstance().openChat(dialogId).catch(() => {});
    }
    // F4 修复: promise 完结后若在途标记未被 loadFirstPage finally 清理 (重试期间切走会话场景,
    // finally 因 dialogId 已变跳过清理) → 立即置空并清 openingDialogId;
    // 否则下次 open 同会话恒走去重分支返回已 resolve 的旧 promise → 不重载不 notifyNow, 中栏卡死。
    // 守卫 this.openingPromise === opening 保证只清本批次残留 (同会话新批次已覆盖则不动)
    opening.then((): void => {
      if (this.openingPromise === opening) {
        this.openingPromise = null;
        this.openingDialogId = 0;
      }
    });
    await this.openingPromise;
    // 15-1: 打开会话即清除该会话未读反应 (对标 tdesktop 打开会话清零语义);
    // 本地消息 unreadReactionCount 由服务端 updateMessageUnreadReactions 空载荷同步归零
    this.clearUnreadReactions(dialogId);
    // 16-7: 打开会话即清除未读投票 (本地先行 + readAllChatPollVotes 服务端同步;
    // 消息级 NEW 徽标由 updateMessageContainsUnreadPollVotes 事件 contains=false 回灌
    // 驱动消失, 见本文件 handleUpdate 对应分支 — R26-FIX-C4 落地)
    this.clearUnreadPollVotes(dialogId);
    // 首屏成功路径精确刷新群/频道当前用户成员权限位: TDLibMappers 无 my_chat_member_status
    // 字段 → 捆绑 canPin/canDelete=true 保守放行, 严格群内普通成员的置顶/删除菜单会被误显示;
    // refreshMyMemberStatus 失败静默保持原值 (不隐藏), 防反向回归: 管理员菜单在严格群里消失
    const openedDlg = Dialogs.getInstance().getById(dialogId);
    if (this.lastError.length === 0 && openedDlg !== undefined && (openedDlg.isGroup || openedDlg.isChannel)) {
      Dialogs.getInstance().refreshMyMemberStatus(dialogId);
      Dialogs.getInstance().requestNotify();
    }
    await this.loadTopicsIfForum(dialogId);
    await this.loadSavedTopicsIfSaved(dialogId);
  }

  private async loadFirstPage(targetId: number): Promise<void> {
    this.loading = true;
    this.lastError = '';
    // 捕获本次加载代数: 完成/失败时仅当仍是最新批次才清理在途标记与 loading
    const seq = this.openingSeq;
    const t0 = Date.now();
    try {
      // 关键: TDLib getChatHistory 对未加载到内存的 chat 返回 "Chat not found"。
      // 会话列表只 getChat 了前 N 个, 排在后面的会话必须先 getChat 才能拉历史。
      // H1 修复: getChat/getChatHistory 超时放大至 30s — TDLib 内部 GetChatHistoryRequest
      // set_tries(4) 弱网下最坏 40s+, 默认 15s 会先超时 → 晚到响应被丢弃 → 会话加载失败
      // (蜂群 J50 H1: "第3个有时能加载有时不能"的直接根因)
      try {
        const chatRaw = await TDLibService.getInstance().getChat(targetId, 30000);
        // R31-21-5: 首屏 getChat 同步操作条初值 (updateChatActionBar 事件未送达前的显示兜底)
        this.syncActionBar(chatRaw, targetId, seq);
      } catch (e) {
        // chat 加载失败不阻塞, 记录原因供诊断 (网络超时/chat 不存在)
        L.error('getChat 失败 chat=%{public}d err=%{public}s', targetId, JSON.stringify(e));
        // 归档/深列表会话常因 TDLib 未入内存返回 Chat not found:
        // 无论本地缓存是否命中 (getById 已含归档表兜底), getChat 失败都短退避 300ms 重试一次
        // — 原 "仅本地无缓存才重试" 对归档会话是死代码 (归档条目恒有兜底),
        //   TDLib 内存淘汰后归档会话 getChat 可能持续失败, 重试提高命中率 (蜂群审计 P2)
        if (this.dialogId === targetId) {
          await new Promise<void>((resolve) => setTimeout(resolve, 300));
          // 竞态守卫: 重试前切了会话/同会话已有新批次加载 → 立即放弃 (旧批次重试无意义)
          if (this.dialogId !== targetId || this.openingSeq !== seq) {
            // F4 修复: 重试期间切走 → 补清在途标记 (仅当仍指向本会话, 防误清其他会话新批次标记);
            // 否则残留标记指向旧会话, 该会话下次 open 恒走去重早退 → 不重载不通知, 中栏卡死
            if (this.openingDialogId === targetId) {
              this.openingDialogId = 0;
              this.openingPromise = null;
            }
            return;
          }
          try {
            const chatRaw2 = await TDLibService.getInstance().getChat(targetId, 30000);
            this.syncActionBar(chatRaw2, targetId, seq);
          } catch (e2) {
            L.error('getChat 重试仍失败 chat=%{public}d err=%{public}s', targetId, JSON.stringify(e2));
          }
          // 重试在途时用户切走 → 放弃本批次 (防浪费一次 getChatHistory, 蜂群回归 P2)
          if (this.dialogId !== targetId || this.openingSeq !== seq) {
            // F4 修复: 同上前置守卫 — 重试完成后切走同样补清在途标记, 防残留指向旧会话
            if (this.openingDialogId === targetId) {
              this.openingDialogId = 0;
              this.openingPromise = null;
            }
            return;
          }
        } else {
          // 首败时已切走 → 放弃本批次 (防浪费一次 getChatHistory, 蜂群回归 P2)
          return;
        }
      }
      const res = await TDLibService.getInstance().getChatHistory(targetId, PAGE_SIZE, 0, 0, 30000);
      // 竞态保护: 如果期间用户又切了会话, 丢弃本次结果;
      // 同会话 A→B→A 重开已产生新批次 → 旧批次结果作废, 防旧首屏覆盖新首屏
      if (this.dialogId !== targetId || this.openingSeq !== seq) return;
      let raw: Record<string, Object>[] = (res['messages'] as Record<string, Object>[]) ?? [];
      // R23 自愈: 连接未就绪时 getChatHistory 返回空列表 (与 loadChats Not Found 同源,
      // 连接恢复/请求队列拥塞 (pending 上百) 缓解后消息才可达) → 首屏空白被用户感知为
      // "第二栏不刷新"。最多 3 轮退避重试 (800ms/2s/5s), 仍空则维持空态 (顶部连接状态条
      // 提示 + 连接就绪自动重载兜底); 重试期间切走/新批次则放弃
      if (raw.length === 0 && this.dialogId === targetId && this.openingSeq === seq) {
        const retryDelays: number[] = [800, 2000, 5000];
        for (const d of retryDelays) {
          await new Promise<void>((resolve) => setTimeout(resolve, d));
          if (this.dialogId !== targetId || this.openingSeq !== seq) return;
          const resN = await TDLibService.getInstance().getChatHistory(targetId, PAGE_SIZE, 0, 0, 30000);
          if (this.dialogId !== targetId || this.openingSeq !== seq) return;
          raw = (resN['messages'] as Record<string, Object>[]) ?? [];
          if (raw.length > 0) break;
        }
      }
      const list: TGMessage[] = [];
      for (const m of raw) {
        const tg = tdMessageToTGMessage(m, targetId);
        // 域24: mapper 未落地 messageTopicSavedMessages → 数据层回填子区归属 (收藏夹全部视图)
        this.enrichSavedTopicId(m, tg);
        list.push(tg);
      }
      list.sort(compareMessages);
      // R54 A3: 与窗口期增量消息合并去重 (防整窗替换丢消息)
      this.messages = this.mergeWindow(list);
      // 整窗首载 → 游标以列表最旧消息为锚 (含合并的既有消息, 防锚点指向窗内)
      this.oldestLoadedId = this.messages.length > 0 ? this.messages[0].id : 0;
      this.replyResolver.resolveAll();
      // P1 修复 (R53 001): 首屏窗口按会话 readOutboxMaxId 标注已读 (增量事件扫描不到 id ≤ cursor 的历史段)
      this.applyReadOutboxState();
      this.notify();
      this.markRead();
      this.autoDownloadMedia();
      // 首屏消息加载耗时量化 (getChatHistory 往返 + 映射)
      PerfMonitor.getInstance().mark('chat-first-page-load', Date.now() - t0);
      // R6-3: 首屏窗口日志 (排障锚点 — 短页/空页/游标一目了然)
      L.info('chat-first-page chat=%{public}d raw=%{public}d merged=%{public}d firstId=%{public}d lastId=%{public}d',
        targetId, raw.length, this.messages.length,
        this.messages.length > 0 ? this.messages[0].id : 0,
        this.messages.length > 0 ? this.messages[this.messages.length - 1].id : 0);
      // 契约 §2.4 ②: 首屏从最新拉取 (from_message_id=0), 返回不足一页时的处理。
      // R6-3 (用户真机实测「下拉加载不了以前的消息」根因): 原实现短页+连接就绪即置
      // noMoreOlder=true — 但 TDLib 对频道/新加入会话可能只回灌本地消息库少量缓存
      // (连接就绪也短页, 实测 1-2 条), 置位后翻页永久冻结: loadOlder 守卫短路 +
      // 面板停顶主动加载被 isNoMoreOlder() 拦死, 且短列表无可滚动 → 用户无任何途径
      // 触发加载。改为交由 loadOlder 权威判定: 短页立即预取一页, 真无更旧时由
      // loadOlder 的 0-fresh 分支 (连接就绪) 置位 — 多一次 RPC 换不冻结。
      // 空列表不置位不变 — 连接未就绪时空页是弱网误报 (坑#21, R23 实证)。
      if (raw.length > 0 && raw.length < PAGE_SIZE &&
        TDLibService.getInstance().getConnectionState() === 'ready') {
        this.prefetchOlder();
      }
      // 契约 §2.4 ①: 首屏恰好一整页 → 更旧消息很可能存在, 空闲预取一页 loadOlder
      // (不 await 不挡首屏, 失败静默; loadOlder 内部自带 loadingOlder/noMoreOlder 去重
      // 与连接未就绪守卫, 首触顶门跳过后的首次真实上滑即已多出 50 条可翻)
      if (raw.length === PAGE_SIZE) {
        this.prefetchOlder();
      }
    } catch (e) {
      // 竞态守卫: 加载期间已切会话 (或同会话已重开新批次), 丢弃旧批次错误不污染当前 UI
      if (this.dialogId !== targetId || this.openingSeq !== seq) return;
      // 不再吞异常: 记录错误并通知 UI 显示
      this.lastError = JSON.stringify(e);
      L.error('getChatHistory 失败 chat=%{public}d err=%{public}s', targetId, this.lastError);
      this.notify();
    } finally {
      if (this.dialogId === targetId && this.openingSeq === seq) {
        this.loading = false;
        // 首屏加载完成/失败 → 在途标记清零, 允许再次 open 同会话;
        // 代数校验防 A→B→A 三并发窗口: 旧批次完成时不得清掉新批次同会话的在途标记 (二者 openingDialogId 相同)
        if (this.openingDialogId === targetId) {
          this.openingDialogId = 0;
          this.openingPromise = null;
          // 代数 +1 而非归零: 防 close/reset 后旧在途批次序号与新批次碰撞 (R01 回归)
          this.openingSeq++;
        }
      }
    }
  }

  /** 契约 §2.4 ①: 首屏整页后空闲预取一页更旧消息 — 用户上滑触顶前窗口已 100 条,
   *  首触顶门 (HistoryPanel openBatchTs 挂载窗口) 跳过后的首次真实触顶即可继续翻页不空拉。
   *  不 await 不挡首屏; loadOlder 内部全 catch 不 reject, 预取失败静默 (非关键路径) */
  private prefetchOlder(): void {
    this.loadOlder().catch(() => {});
  }

  /** V4: noMoreOlder 只读查询 (HistoryPanel 停顶/不足一屏主动 loadOlder 判定用) */
  isNoMoreOlder(): boolean {
    return this.noMoreOlder;
  }

  /** 加载更早消息 (向上翻页, 插入头部)。返回是否真正发起加载 (UI 滚动锚点据此生效)。
   *  选中话题时走 getChatMessageThreadHistory 按 thread 分页, 避免混入其他话题消息
   *  (此前整窗 getChatHistory 分页会返回非当前话题消息, 被 getMessages 过滤后翻页停滞)。 */
  async loadOlder(): Promise<boolean> {
    if (this.loadingOlder || this.noMoreOlder || this.messages.length === 0) return false;
    this.loadingOlder = true;
    // 请求前快照会话/话题, 返回后校验防止旧会话消息混入新会话
    const curDialogId = this.dialogId;
    const curTopicId = this.currentTopicId;
    const curSavedTopicId = this.currentSavedTopicId;
    try {
      // 独立无缺口游标 —— 头部被裁剪后 messages[0].id 已前移,
      // 用 oldestLoadedId 作分页锚续拉 (0=未初始化, 防御性回退第一条正 id 消息)
      let fromId = this.oldestLoadedId > 0 ? this.oldestLoadedId : 0;
      if (fromId <= 0) {
        // 头部存在本地失败占位 (负 id) 时跳过, 取第一条正 id 消息作锚 (TDLib 不接受负本地 id)
        for (const m of this.messages) {
          if (m.id > 0) {
            fromId = m.id;
            break;
          }
        }
      }
      if (fromId <= 0) {
        // 列表全为本地占位 (负 id), 无可翻页锚点 — 不置 noMoreOlder (R27-L6/REG-L6 修复):
        // 占位送达后经 updateNewMessage/发送回执回填为正 id 真实消息, 若此处置位则翻页
        // 冻结至重开会话 (open 空窗为网络误报时服务端实际有更旧历史, 翻页永不可达)。
        // 返回 false 不发 RPC, 占位未回填期间重复上滑仅空操作, 无死循环风险。
        return false;
      }
      let res: Record<string, Object>;
      if (curSavedTopicId > 0) {
        // 收藏夹子区翻页: getSavedMessagesTopicHistory (域24; 子区视图独立历史缓存)
        res = await TDLibService.getInstance().getSavedMessagesTopicHistory(curSavedTopicId, PAGE_SIZE, fromId);
      } else if (curTopicId > 0) {
        res = await TDLibService.getInstance().getChatMessageThreadHistory(curDialogId, curTopicId, PAGE_SIZE, fromId);
      } else {
        res = await TDLibService.getInstance().getChatHistory(curDialogId, PAGE_SIZE, fromId);
      }
      L.info('loadOlder rpc chat=%{public}d fromId=%{public}d noMore=%{public}s',
        curDialogId, fromId, String(this.noMoreOlder));
      // 竞态保护: 翻页在途时切了会话/话题/子区, 丢弃本次结果
      if (this.dialogId !== curDialogId || this.currentTopicId !== curTopicId || this.currentSavedTopicId !== curSavedTopicId) return false;
      const raw: Record<string, Object>[] = (res['messages'] as Record<string, Object>[]) ?? [];
      const older: TGMessage[] = [];
      for (const m of raw) {
        const tg = tdMessageToTGMessage(m, curDialogId);
        this.enrichSavedTopicId(m, tg); // 域24: 子区归属回填 (全部视图翻页混流场景)
        older.push(tg);
      }
      if (older.length === 0) {
        // P1 修复 (06-data-history.md:101): 弱网下 getChatHistory 空列表可能是连接未就绪
        // 误报 (R23 实证首屏空列表场景, 见 loadFirstPage 800ms/2s/5s 退避重试) — 直接置
        // noMoreOlder 会把翻页永久冻结到重开会话。连接未就绪时保持 noMoreOlder=false 并
        // return false (未加载, UI 复位锚点, 下次上滑自然重试); 连接就绪才视为真到顶
        if (TDLibService.getInstance().getConnectionState() !== 'ready') {
          return false;
        }
        // R6-3: 真到顶置位后 return false (非 true) — 0 新增时无 notify 扇出,
        // 面板锚点仅凭 .then 的 !started 分支复位; 返回 true 会让 loadOlderAnchorId
        // 永久残留 >0, 后续 requestLoadOlder 全部早退 (翻页假死)
        this.noMoreOlder = true;
        L.info('loadOlder 到顶(空页) chat=%{public}d fromId=%{public}d', curDialogId, fromId);
        return false;
      } else {
        // 在途去重: getChatHistory 窗口含 fromId 锚消息本身 (offset=0), 且 RPC 期间
        // updateNewMessage 可能已把窗口内消息 appendIncoming → 合并前按已存在 id 过滤防重复插入
        const have: Set<number> = new Set<number>();
        for (const m of this.messages) {
          have.add(m.id);
        }
        const fresh: TGMessage[] = older.filter((m: TGMessage): boolean => !have.has(m.id));
        if (fresh.length === 0) {
          // 窗口内全为已存在消息 (仅锚本身) → 无更旧消息可加载。
          // 弱网守卫 (坑#21 同源, R23 自愈系列): use_message_database=true 时离线/弱网
          // getChatHistory 可能从本地消息库回灌"仅锚消息" (库内无更旧缓存) — 服务端实际
          // 有更旧历史, 直接置位会把翻页钉死到重开会话。连接未就绪时保持 noMoreOlder=false
          // 并 return false (未加载, UI 复位锚点, 下次上滑自然重试) — 同上方空列表守卫。
          // 连接就绪时窗口内确无更旧 → 真到顶, 置位短路后续触顶 (loadNewer 同类分支因锚消息
          // 被 id>newestId 过滤后先落入已守卫的空列表分支, 无此缺口)
          if (TDLibService.getInstance().getConnectionState() !== 'ready') {
            return false;
          }
          // R6-3: 同上 — 真到顶 return false, 防 started=true+无扇出把面板锚点钉死
          this.noMoreOlder = true;
          L.info('loadOlder 到顶(仅锚) chat=%{public}d fromId=%{public}d', curDialogId, fromId);
          return false;
        } else {
          const merged = fresh.concat(this.messages);
          merged.sort(compareMessages);
          this.messages = merged;
          // 游标推进到新头部 (仅当加载到更旧消息; 裁剪永不推进该游标)。
          // 放宽判据 oldestLoadedId<=0 (R27-L6/REG-L6): 首屏失败/空窗后的首次翻页合并即
          // 初始化游标 — 否则游标恒 0, 后续翻页 fallback 以头部重锚, 每页冗余重拉锚消息
          if (this.oldestLoadedId <= 0 || this.messages[0].id < this.oldestLoadedId) {
            this.oldestLoadedId = this.messages[0].id;
          }
          L.info('loadOlder ok chat=%{public}d raw=%{public}d fresh=%{public}d newOldest=%{public}d',
            curDialogId, older.length, fresh.length, this.oldestLoadedId);
          this.replyResolver.resolveAll();
          // P1 修复 (R53 001): 翻页并入的历史段可能含 id ≤ readOutboxCursor 的未标注消息 (增量事件扫不到)
          this.applyReadOutboxState();
          this.notify();
          this.autoDownloadMedia();
        }
      }
      return true;
    } catch (e) {
      // 网络失败: 不产生未处理拒绝, 保留现有列表 (UI 可再次上滑重试)
      L.error('loadOlder 失败 chat=%{public}d err=%{public}s', curDialogId, JSON.stringify(e));
      return false;
    } finally {
      this.loadingOlder = false;
    }
  }

  /** 加载更新消息 (向下翻页, 尾部追加)。供 HistoryPanel onReachEnd 使用 —
   *  跳转/翻历史后窗口尾部可能不在最新, 下滑到列表末尾时补拉最新消息。
   *  复用 loadOlder 的合并+notify 流程。注意: TDLib getChatHistory 从 from_message_id 起
   *  向旧取 (offset=0), 取其后更新的消息必须传负 offset (tl: getChatHistory.offset, limit ≤ -offset)。 */
  async loadNewer(): Promise<boolean> {
    if (this.loadingNewer || this.noMoreNewer || this.messages.length === 0) return false;
    this.loadingNewer = true;
    // 请求前快照会话/话题, 返回后校验防止旧会话消息混入新会话
    const curDialogId = this.dialogId;
    const curTopicId = this.currentTopicId;
    const curSavedTopicId = this.currentSavedTopicId;
    try {
      // 尾部最新正 id 消息作锚 (列表时间正序, 末尾=最新; TDLib 不接受负的本地占位 id)
      let newestId = 0;
      for (let i = this.messages.length - 1; i >= 0; i--) {
        if (this.messages[i].id > 0) {
          newestId = this.messages[i].id;
          break;
        }
      }
      if (newestId <= 0) {
        // 全为本地失败占位, 无可翻页锚点
        return false;
      }
      let res: Record<string, Object>;
      if (curSavedTopicId > 0) {
        // 收藏夹子区补拉更新: getSavedMessagesTopicHistory 负 offset (域24)
        res = await TDLibService.getInstance().getSavedMessagesTopicHistory(curSavedTopicId, PAGE_SIZE, newestId, -PAGE_SIZE);
      } else if (curTopicId > 0) {
        res = await TDLibService.getInstance().getChatMessageThreadHistory(curDialogId, curTopicId, PAGE_SIZE, newestId, -PAGE_SIZE);
      } else {
        res = await TDLibService.getInstance().getChatHistory(curDialogId, PAGE_SIZE, newestId, -PAGE_SIZE);
      }
      // 竞态保护: 翻页在途时切了会话/话题/子区, 丢弃本次结果
      if (this.dialogId !== curDialogId || this.currentTopicId !== curTopicId || this.currentSavedTopicId !== curSavedTopicId) return false;
      const raw: Record<string, Object>[] = (res['messages'] as Record<string, Object>[]) ?? [];
      const newer: TGMessage[] = [];
      for (const m of raw) {
        const tg = tdMessageToTGMessage(m, curDialogId);
        this.enrichSavedTopicId(m, tg); // 域24: 子区归属回填
        // 负 offset 窗口可能含锚消息本身, 只取比锚更新的消息防重复插入
        if (tg.id > newestId) {
          newer.push(tg);
        }
      }
      if (newer.length === 0) {
        // P1 修复 (06-data-history.md:101): 同 loadOlder — 连接未就绪时空列表是弱网误报,
        // 不置 noMoreNewer, 下次 onReachEnd 自然重试 (原置位后下滑一次永久短路)
        if (TDLibService.getInstance().getConnectionState() !== 'ready') {
          return false;
        }
        // 已到最新 (或窗口内无更新消息), 后续 onReachEnd 直接短路不再发请求
        this.noMoreNewer = true;
      } else {
        // 在途去重: RPC 窗口期间 updateNewMessage 可能已把其中部分消息 appendIncoming,
        // 而 TDLib 检测到在途新消息会重试直到响应包含它 → 同 id 消息会重复, 合并前按 id 过滤
        const have: Set<number> = new Set<number>();
        for (const m of this.messages) {
          have.add(m.id);
        }
        const fresh: TGMessage[] = newer.filter((m: TGMessage): boolean => !have.has(m.id));
        if (fresh.length === 0) {
          this.noMoreNewer = true;
        } else {
          const merged = this.messages.concat(fresh);
          merged.sort(compareMessages);
          this.messages = merged;
          this.replyResolver.resolveAll();
          // P1 修复 (R53 001): 尾部补拉的更新消息同样按 readOutboxMaxId 标注已读
          this.applyReadOutboxState();
          this.notify();
          this.autoDownloadMedia();
        }
      }
      return true;
    } catch (e) {
      // 网络失败: 不产生未处理拒绝, 保留现有列表 (UI 可再次下滑重试)
      L.error('loadNewer 失败 chat=%{public}d err=%{public}s', curDialogId, JSON.stringify(e));
      return false;
    } finally {
      this.loadingNewer = false;
    }
  }

  /** 跳转到指定消息 (搜索定位/回复跳转)。
   *  @param chatId 目标消息所属会话; 0=当前会话 (常规回复/搜索跳转)。
   *  跨会话回复/转发 (02-2/12-1/12-15): chatId != 当前会话时先经打开链唯一入口
   *  UiStore.openChat (契约 REFACTOR §4.2: 真源 selectedChatId + generation++, 列表高亮由
   *  MainWindow fanout 兜底补 Dialogs.select 对齐) 再 open 目标会话
   *  完成首屏加载再定位, 消除与 loadFirstPage 双请求竞态 (对齐 onForwardJump 已验证链路:
   *  原 setTimeout 300ms 依赖 MainWindow 联动去重, 刚看过该会话时不触发 → 在错误会话查
   *  目标 id 致中栏空白; open 在途去重与失败语义见 open 注释)。openChat 不附带 messageId —
   *  定位由本方法自身完成 (pendingJumpId+notify), 避免 UI 层 consumeJumpMessageId 二次跳转。
   *  消息已在列表 → 直接通知滚动; 不在 → 以该消息为锚 (from_message_id) 重新加载窗口。
   *  @param limit 锚窗条数 (默认 PAGE_SIZE; loadAroundByDate 按日跳转复用透传, 其余调用方不变) */
  async jumpToMessage(messageId: number, chatId: number = 0, limit: number = PAGE_SIZE): Promise<void> {
    if (chatId !== 0 && chatId !== this.dialogId) {
      UiStore.getInstance().openChat(chatId, undefined, 'jumpToMessage');
      await this.open(chatId);
    }
    const cur = this.dialogId;
    // chat_id 可为负 (群组/频道), 判空用 === 0 (原 <= 0 会把群组/频道跳转全部短路)
    if (cur === 0) {
      // PC_19: 无会话上下文跳转必然失败, 补提示防静默 (原静默 return)
      this.showToast(rs('jump_msg_failed', '消息跳转失败'));
      return;
    }
    const curTopicId = this.currentTopicId;
    const curSavedTopicId = this.currentSavedTopicId;
    this.highlightId = messageId;   // 跳转目标高亮标记
    const idx = this.messages.findIndex((m: TGMessage): boolean => m.id === messageId);
    if (idx >= 0) {
      this.pendingJumpId = messageId;
      this.notify();
      return;
    }
    try {
      // 选中话题/子区时按对应锚点加载, 跳转目标落在其他话题/子区会被过滤 (保持语境)
      let res: Record<string, Object>;
      if (curSavedTopicId > 0) {
        // 收藏夹子区内跳转: getSavedMessagesTopicHistory (域24)
        res = await TDLibService.getInstance().getSavedMessagesTopicHistory(curSavedTopicId, limit, messageId);
      } else if (curTopicId > 0) {
        res = await TDLibService.getInstance().getChatMessageThreadHistory(cur, curTopicId, limit, messageId);
      } else {
        res = await TDLibService.getInstance().getChatHistory(cur, limit, messageId);
      }
      // 竞态保护: 加载期间切了会话/话题/子区则丢弃 (防覆盖 setCurrentTopic/setCurrentSavedTopic 刚加载的列表)
      if (this.dialogId !== cur || this.currentTopicId !== curTopicId || this.currentSavedTopicId !== curSavedTopicId) return;
      const raw: Record<string, Object>[] = (res['messages'] as Record<string, Object>[]) ?? [];
      const list: TGMessage[] = [];
      for (const m of raw) {
        const tg = tdMessageToTGMessage(m, cur);
        this.enrichSavedTopicId(m, tg); // 域24: 子区归属回填
        list.push(tg);
      }
      list.sort(compareMessages);
      // R54 A3: 跳转重载与窗口期增量消息合并去重 (防整窗替换丢消息)
      this.messages = this.mergeWindow(list);
      this.noMoreOlder = false;
      this.noMoreNewer = false;
      // 整窗重载 → 游标以新窗最旧消息为锚 (含合并的既有消息, 防锚点指向窗内)
      this.oldestLoadedId = this.messages.length > 0 ? this.messages[0].id : 0;
      this.pendingJumpId = messageId;
      this.replyResolver.resolveAll();
      // P1 修复 (R53 001): 跳转重载窗口按 readOutboxMaxId 标注已读 (窗口含最新段时防单勾残留)
      this.applyReadOutboxState();
      this.notify();
      // 跳转窗口内媒体自动下载 (与首载/翻页行为一致)
      this.autoDownloadMedia();
      // 契约 §2.4 ⑤: 跳转窗口尾部未到会话最新 (目标偏旧) → 缺段补 loadNewer 一页,
      // 用户从落点向下滚动不撞硬窗口边界 (后续 onReachEnd 继续补拉); 不 await 不挡定位,
      // 失败静默。仅主窗模式 (非话题/子区) 触发 — 话题视图 chat.topMessageId 是整会话
      // 最新, 与他话题消息比较会误判缺段 (话题翻新由 onReachEnd 自然补拉)。
      // 尾部锚取最后一条正 id 消息 (本地占位恒排末尾, 不参与比较, 同 loadNewer 范式)
      if (curTopicId === 0 && curSavedTopicId === 0) {
        let tail = 0;
        for (let i = this.messages.length - 1; i >= 0; i--) {
          if (this.messages[i].id > 0) {
            tail = this.messages[i].id;
            break;
          }
        }
        const dlg = Dialogs.getInstance().getById(cur);
        if (tail > 0 && dlg !== undefined && dlg.topMessageId > tail) {
          this.loadNewer().catch(() => {});
        }
      }
    } catch (e) {
      L.error('jumpToMessage 失败 msg=%{public}d err=%{public}s', messageId, JSON.stringify(e));
      // 失败时清除高亮标记, 防残留被 HistoryPanel 消费后高亮/滚动到不存在的消息
      this.highlightId = 0;
      // PC_19: 跳转失败提示 (原仅 console.error 静默失败)
      this.showToast(rs('jump_msg_failed', '消息跳转失败'));
    }
  }

  /** 按日期定位并加载历史窗口 (日期跳转域方法; 契约 §4: History 为历史真源, UI 禁直发 TDLib)。
   *  R5 #54 / D4 G1 收口: 原 HistoryPanel.jumpToDay 直发 getChatMessageByDate + getChatHistory
   *  分页扫描 (HistoryPanel.ets:2252/2274) 移入本域方法, UI 只调本方法。
   *  流程: ① getChatMessageByDate 服务端一次定位目标日当天或之后第一条消息 (R56 F-H2;
   *  目标日早于全部消息/空会话 → null); ② 以其 id 为锚复用 jumpToMessage 锚窗逻辑
   *  (mergeWindow + oldestLoadedId 游标 + pendingJumpId/highlightId 定位高亮 + 缺段补拉
   *  loadNewer), 锚定行为与 jumpToMessage 完全一致; ③ 定位失败 (null/异常) 回退分页扫描
   *  定位目标日块最旧一条 (对齐旧 UI 兜底语义: 目标日早于全部消息 → 落点最旧一条)。
   *  @param chatId 目标会话 (与当前会话不一致时先经打开链唯一入口 UiStore.openChat 打开,
   *  同 jumpToMessage 跨会话语义)
   *  @param date   目标日 unix 秒 (本地 0 点; TDLib 按服务端时区对齐日界)
   *  @param limit  锚窗条数 (默认 PAGE_SIZE; 透传 jumpToMessage)
   *  @returns true=已定位并加载 (窗口锚定+高亮); false=目标日无消息/无可定位 (UI 提示
   *  「该日期没有消息」); 网络异常向上抛 (UI 提示「跳转失败」) */
  async loadAroundByDate(chatId: number, date: number, limit: number = PAGE_SIZE): Promise<boolean> {
    const lim: number = limit > 0 ? limit : PAGE_SIZE;
    // 跨会话: 先经打开链唯一入口打开目标会话再定位 (同 jumpToMessage 跨会话语义)
    if (chatId !== this.dialogId) {
      UiStore.getInstance().openChat(chatId, undefined, 'jumpToDay');
      await this.open(chatId);
    }
    const cur = this.dialogId;
    // 在途代次快照 (P0 打开链: 同会话重开也作废在途定位, 同旧 jumpToDay 竞态守卫)
    const gen = UiStore.getInstance().generation;
    // chat_id 可为负 (群组/频道), 判空用 === 0 (同 jumpToMessage)
    if (cur === 0) return false;
    try {
      // ① 服务端一次定位 (R56 F-H2): 目标日当天或之后第一条消息; 目标日早于全部消息 → null
      let anchorId: number = 0;
      try {
        const msg = await TDLibService.getInstance().getChatMessageByDate(cur, date);
        if (this.dialogId !== cur || UiStore.getInstance().generation !== gen) return false;   // 在途切会话/重开: 中止
        if (msg !== null) {
          anchorId = Number(msg['id'] ?? 0);
        }
      } catch (e) {
        // 服务端定位失败 → 回退分页扫描 (同旧 UI 兜底语义, 网络错误不阻断跳转)
        L.warn('getChatMessageByDate 失败 chat=%{public}d err=%{public}s', cur, JSON.stringify(e));
        anchorId = 0;
      }
      if (this.dialogId !== cur || UiStore.getInstance().generation !== gen) return false;
      if (anchorId <= 0) {
        // ② 回退: 分页扫描定位目标日块最旧一条 (null=目标日早于全部消息 → 最旧兜底)
        anchorId = await this.locateDayAnchor(cur, date, gen);
        if (this.dialogId !== cur || UiStore.getInstance().generation !== gen) return false;
      }
      if (anchorId > 0) {
        // ③ 以锚重载窗口: mergeWindow + oldestLoadedId 游标 + pendingJumpId/highlightId
        //    + 缺段补拉 loadNewer (jumpToMessage 同款, 锚定/高亮/补齐语义与旧直调一致)
        await this.jumpToMessage(anchorId, cur, lim);
        return true;
      }
      return false;   // 空会话/目标日晚于全部消息: UI 提示「该日期没有消息」
    } catch (e) {
      // 网络失败向上抛: UI 提示「跳转失败」(对齐旧 jumpToDay 外层 catch 语义;
      // arkts-limited-throw: throw 仅接受 Error 实例, 原始错误包装进消息)
      L.error('loadAroundByDate 失败 chat=%{public}d err=%{public}s', cur, JSON.stringify(e));
      throw new Error('loadAroundByDate failed: ' + JSON.stringify(e));
    }
  }

  /** 分页扫描定位日期跳转锚点 (loadAroundByDate 兜底; 原 HistoryPanel.jumpToDay 分页扫描
   *  收口于本域方法)。getChatHistory 返回新→旧 (tl:11681), limit 上限 100 (tl:11686);
   *  至多 100 页 × 100 条 (同旧 SharedMediaPanel.MAX_JUMP_PAGES 上限)。
   *  落点 = 目标日块最旧一条 (date >= dayStart 中 id 最小者; 窗口自该条起完整含目标日消息
   *  块与日期分隔); 目标日早于全部消息 (全程无越界项) → 最旧一条兜底; 空会话返回 0。
   *  @param gen 在途代次快照 (loadAroundByDate 传入, 同其调用方守卫语义): 循环内每页
   *  开始/结束后查 `dialogId !== chatId || generation !== gen` → 立即 return 0 中止,
   *  切会话/重开后不再向旧会话继续发分页请求 (D4' L6: 原实现仅由调用方在扫描完成后
   *  丢弃结果, 至多浪费 100 页请求)。返回 0 时调用方随后同款守卫必命中并 return false。 */
  private async locateDayAnchor(chatId: number, dayStart: number, gen: number): Promise<number> {
    let cursor: number = 0;
    let targetId: number = 0;
    let oldestId: number = 0;
    for (let page = 0; page < 100; page++) {
      // 在途中止守卫 (同 loadAroundByDate 调用方守卫语义): 切会话/重开代次变更 → 立即中止
      if (this.dialogId !== chatId || UiStore.getInstance().generation !== gen) return 0;
      const res = await TDLibService.getInstance().getChatHistory(chatId, 100, cursor, 0);
      // 每页响应后复查: 请求在途期间可能切会话/重开, 本页结果作废即中止 (不再续扫)
      if (this.dialogId !== chatId || UiStore.getInstance().generation !== gen) return 0;
      const messages: Object[] = res['messages'] as Object[];
      if (messages === undefined || messages.length === 0) break;
      let lastId: number = cursor;
      let validId: number = cursor;
      let hit: boolean = false;
      for (const raw of messages) {
        const m = raw as Record<string, Object>;
        const id: number = Number(m['id'] ?? 0);
        if (id <= 0 || id === cursor) continue;   // offset=0 下一页首条与锚点重复, 去重
        lastId = id;
        const d: number = Number(m['date'] ?? 0);
        if (d > 0 && d < dayStart) {
          hit = true;   // 新→旧: 该条及更旧均早于目标日, 页内扫描终止
          break;
        }
        if (d > 0) {
          validId = id;
        }
      }
      if (hit) {
        targetId = validId;
        break;
      }
      oldestId = lastId;
      cursor = lastId;   // 整页未越界 → 以页内最旧消息为游标继续向旧
      if (cursor <= 0) break;
    }
    return targetId > 0 ? targetId : oldestId;
  }

  /** 消费跳转请求 (HistoryPanel 滚动定位用), 返回后清零 */
  consumeJumpId(): number {
    const id = this.pendingJumpId;
    this.pendingJumpId = 0;
    return id;
  }

  /** 取并清空跳转高亮 id (UI 高亮目标消息后自动清除) */
  consumeHighlightId(): number {
    const id = this.highlightId;
    this.highlightId = 0;
    return id;
  }

  /** 自动下载媒体 (图片/视频), 下载完成经 updateFile → MediaStore 广播路径回填 */
  private autoDownloadMedia(): void {
    // 自动下载策略 (数据和存储设置页配置)
    const cfg = AppConfig.getInstance();
    // 仅 WiFi (DataStoragePanel '仅 WiFi' 开关, AppConfig.autoDownloadWifiOnly, B-36c/G10 Top2):
    // 移动网络 (蜂窝) 下不自动下载媒体, 防流量消耗。
    // 边界: 仅拦截本自动下载路径 —— 手动点击 (气泡/相册 → MediaStore.download 直连)、
    // 重试/下载面板操作不受影响, 移动网络下手动点击仍可下载;
    // 以太网等非蜂窝承载 (NetMonitor 'other') 视为非移动网络放行; 断网 ('none') 时下载自然失败;
    // NetMonitor 由 EntryAbility 全局启动 (EntryAbility.ets:401), 其 getType() 随 WiFi↔蜂窝切换实时更新。
    if (cfg.autoDownloadWifiOnly) {
      const netType: string = NetMonitor.getInstance().getType();
      if (netType === 'cellular') return;
    }
    // 会话类型总开关 (AppConfig autoDownloadPrivate/Group/Channel, DataStoragePanel 按类型分类开关):
    // 类型关闭时整批跳过, 防用户关掉群/频道自动下载后新消息仍触发下载 (与设置页语义对齐)
    const dlg = Dialogs.getInstance().getById(this.dialogId);
    if (dlg !== undefined) {
      const wantScope: boolean = dlg.isChannel ? cfg.autoDownloadChannel
        : (dlg.isGroup ? cfg.autoDownloadGroup : cfg.autoDownloadPrivate);
      if (!wantScope) return;
    }
    const wantPhoto: boolean = cfg.autoDownloadPhoto;
    const wantVideo: boolean = cfg.autoDownloadVideo;
    const wantFile: boolean = cfg.autoDownloadFile;
    const store = MediaStore.getInstance();
    const pending: number[] = [];
    // 预取窗口: 只扫描尾部最近 AUTO_DL_WINDOW 条 (列表时间正序, 尾部=最新)。
    // 原实现遍历全表 (上限 3000), 每次新消息/翻页/断线重连都触发全量扫描, 大群高频 O(n) 浪费;
    // 视口外旧媒体的下载等滚动到附近再由 MediaBubble 按需触发。
    const start = Math.max(0, this.messages.length - AUTO_DL_WINDOW);
    for (let i = start; i < this.messages.length; i++) {
      const m = this.messages[i];
      const ref = m.mediaFileRef;
      if (!ref || ref.tdFileId <= 0 || store.hasLocal(ref.tdFileId)) continue;
      if (m.mediaType === MessageType.Photo && wantPhoto) {
        // FIX-07-4 大小阈值: AppConfig.autoDownloadPhotoMaxMB (MB; 0=不限制);
        // size<=0=服务端未报 expected_size 时表达式为假自动放行, 防漏下载。
        // 超过阈值不自动下载, 点击气泡手动下载不受本闸门影响 (MediaBubble 直连 MediaStore.download)
        if (cfg.autoDownloadPhotoMaxMB > 0 && ref.size > cfg.autoDownloadPhotoMaxMB * 1024 * 1024) continue;
        pending.push(ref.tdFileId);
        store.recordTask(ref.tdFileId, m.mediaFileName.length > 0 ? m.mediaFileName : rs('photo', '照片'), ref.size);
      } else if (m.mediaType === MessageType.Video && wantVideo) {
        // FIX-07-4 大小阈值: autoDownloadVideoMaxMB (默认 10MB; 0=不限制; size<=0 放行)
        if (cfg.autoDownloadVideoMaxMB > 0 && ref.size > cfg.autoDownloadVideoMaxMB * 1024 * 1024) continue;
        pending.push(ref.tdFileId);
        store.recordTask(ref.tdFileId, m.mediaFileName.length > 0 ? m.mediaFileName : rs('video', '视频'), ref.size);
      } else if ((m.mediaType === MessageType.Document || m.mediaType === MessageType.Audio
        || m.mediaType === MessageType.Voice) && wantFile) {
        // 语音/音乐/文件共用"文件"开关 (MediaStore.recordTask 为统一入口, 语音同样进下载面板)
        // FIX-07-4 大小阈值: autoDownloadFileMaxMB (默认 1MB; 0=不限制; size<=0 放行)
        if (cfg.autoDownloadFileMaxMB > 0 && ref.size > cfg.autoDownloadFileMaxMB * 1024 * 1024) continue;
        pending.push(ref.tdFileId);
        store.recordTask(ref.tdFileId, m.mediaFileName.length > 0 ? m.mediaFileName : rs('file', '文件'), ref.size);
      }
    }
    if (pending.length === 0) return;
    // 并发控制已由 MediaStore 全局队列负责 (MAX_CONCURRENT=4, 全应用共用槽位),
    // 此处直接批量发起即可; 原本地 WORKERS+150ms 节流与全局队列双重限制 (且 150ms 串行间隔
    // 会让几十条待下载列表耗时数秒, 白占主线程定时器)
    for (const fid of pending) {
      // 媒体原图优先级 5 (与 SharedMediaPanel 原图下载同档, 高于头像/贴纸等 2-3)
      store.download(fid, 5).catch(() => {
        // 下载失败忽略 (UI 显示占位)
      });
    }
  }

  /**
   * 直传 sendMessage 载荷 (PC_21 B1 话题内发送带 threadId)。
   * R56 C4: 载荷骨架 (options/reply_to/quote/topic_id) 收敛至 TDLibService.buildSendMessageParams
   * (R53 Y02b 已给 sendMessage 加 topicId, 原"network/ 禁改"注释过时), 本方法仅保留
   * inputMessageText content + linkPreviewOptions 特化 + sendWithOutbox 离线挂起语义;
   * 本 fork inputMessageReplyToMessage (tl:3068) 无 message_thread_id 字段 → 线程只能走顶层
   * topic_id: messageTopicThread (tl:2983/12060), topicId=0 时不带该字段 (行为与非话题发送一致)。
   */
  private sendTdMessage(chatId: number, text: string, replyToMessageId: number = 0, scheduleDate: number = 0,
    disableNotification: boolean = false, entities: Object[] = [], disableLinkPreview: boolean = false,
    quoteText: string = '', topicId: number = 0, quotePosition: number = -1,
    linkPreviewUrl: string = ''): Promise<Record<string, Object> | null> {
    const formatted: Record<string, Object> = { '@type': 'formattedText', 'text': text, 'entities': entities };
    const content: Record<string, Object> = {
      '@type': 'inputMessageText',
      'text': formatted,
    };
    if (disableLinkPreview) {
      const linkOptions: Record<string, Object> = { '@type': 'linkPreviewOptions', 'is_disabled': true };
      content['link_preview_options'] = linkOptions;
    } else if (linkPreviewUrl.length > 0 && text.indexOf(linkPreviewUrl) >= 0) {
      // R49 F27 (R48 A17 P2-1): 多候选链接发送锁定所选 URL — 用户手动选中非首链后显式透传
      // url (tdesktop WebPageDraft.manual 语义, 同 editMessage R29-17-2 显式 url 先例
      // History.ets:3870-3878); 否则服务端按文本首链重新生成预览 → 所见非所得。
      // URL 不在文本 (防抖窗口内改动) → 回落服务端默认 (url 缺失会 400)。
      const linkOptions: Record<string, Object> = { '@type': 'linkPreviewOptions', 'is_disabled': false, 'url': linkPreviewUrl };
      content['link_preview_options'] = linkOptions;
    }
    // R56 C4: 骨架 (options/reply_to/quote/topic_id) 由 network 层统一组装, 载荷单一来源
    const params: Record<string, Object> = TDLibService.getInstance().buildSendMessageParams(chatId,
      content, scheduleDate, disableNotification, topicId, replyToMessageId, quoteText, quotePosition);
    // 46-2 (R10): 离线挂起 (超时且连接未就绪) 由 sendWithOutbox 入 PendingOutbox 兜底,
    // resolve null; 真实错误照常 reject
    return this.sendWithOutbox('sendMessage', chatId, params, topicId);
  }

  /** 媒体类发送附话题线程 (B2-04 F01: messageTopicThread tl:2983; sendMessage topic_id 字段 tl:12060)。
   *  topicId>0 时附加, 0 时不带该字段 (与非话题发送行为一致) */
  private attachTopicId(params: Record<string, Object>, topicId: number): void {
    if (topicId > 0) {
      params['topic_id'] = { '@type': 'messageTopicThread', 'message_thread_id': topicId } as Record<string, Object>;
    }
  }

  /** 定时发送文本 (scheduleMessage: sendMessage 带 schedule_date; silent=静音 disable_notification) */
  async sendScheduled(text: string, scheduleDate: number, silent: boolean = false): Promise<boolean> {
    const dlg = Dialogs.getInstance().getSelected();
    if (!dlg || text.trim().length === 0) return false;
    // R38 FIX-03 (A3): 定时发送与即时发送同净化口径 (见 TextCleaner.ets)
    const clean = cleanMessageText(text);
    if (clean.trim().length === 0) return false;
    try {
      // 话题内定时发送同样带 threadId (发到当前话题而非 General)
      const sent = await this.sendTdMessage(dlg.id, clean, 0, scheduleDate, silent, [], false, '', this.currentTopicId);
      // 46-2: 离线挂起已入待发队列 (载荷带 scheduling_state, 回放时过期自动转即时发送)
      if (sent === null) return true;
      const schedState = sent['scheduling_state'] as Record<string, Object> | undefined;
      return schedState !== undefined && schedState !== null;
    } catch (e) {
      return false;
    }
  }

  /** 发送贴纸 (TDLib sendMessage + inputMessageSticker, 无需预下载)。
   *  话题内发送透传 topic_id (tl:2983/12060); 载荷本文件内联构造后走 sendWithOutbox('sendMessage') 直传
   *  (原 network 层 TDLibService.sendSticker 封装已删, R39 FIX-06)。
   *  返回 true=成功 (含离线挂起入队) / false=真失败 (400/网络异常), UI 层据此区分清空输入与保留+提示 (Y14)。
   *  回复链 (R10): replyToMessageId > 0 时载荷附 inputMessageReplyToMessage (同 sendCustomEmoji 透传范式) */
  async sendSticker(fileId: number, emoji: string, width: number, height: number, replyToMessageId: number = 0): Promise<boolean> {
    const dlg = Dialogs.getInstance().getSelected();
    if (!dlg || fileId <= 0) return false;
    try {
      const inputFile: Record<string, Object> = { '@type': 'inputFileId', 'id': fileId };
      const inputSticker: Record<string, Object> = {
        '@type': 'inputSticker',
        'sticker': inputFile,
        'width': width,
        'height': height,
      };
      const content: Record<string, Object> = {
        '@type': 'inputMessageSticker',
        'sticker': inputSticker,
        'emoji': emoji,
      };
      const options: Record<string, Object> = {
        '@type': 'messageSendOptions',
        'disable_notification': false,
        'from_background': false,
        'update_order_of_installed_sticker_sets': true,
      };
      const params: Record<string, Object> = {
        'chat_id': dlg.id,
        'input_message_content': content,
        'options': options,
      };
      // 回复链 (R10): 贴纸回复态发送附 reply_to (同 sendCustomEmoji 透传范式, >0 才携带)
      if (replyToMessageId > 0) {
        const reply: Record<string, Object> = { '@type': 'inputMessageReplyToMessage', 'message_id': replyToMessageId };
        params['reply_to'] = reply;
      }
      // 话题内发送: 发送前快照当前话题 id (载荷与 await 后守卫基于同一快照, 与 sendText 同模式补 topicId 守卫)
      const curTopicId = this.currentTopicId;
      this.attachTopicId(params, curTopicId);
      const sent = await this.sendWithOutbox('sendMessage', dlg.id, params, curTopicId);
      // 46-2 (R10): 离线挂起已入 PendingOutbox (贴纸/GIF 为远端文件引用, 回放安全), 无占位需保留
      if (sent === null) return true;
      // 竞态保护: await 期间切了会话或话题则丢弃回执。保守丢弃与 updateNewMessage 兜底语义一致:
      // 真实消息由 updateNewMessage 补入正确会话/线程; 话题已切时直接 append 会把旧线程消息混入当前话题列表
      if (this.dialogId !== dlg.id || this.currentTopicId !== curTopicId) return true;
      const real = tdMessageToTGMessage(sent, dlg.id);
      this.appendIncoming(real);
      return true;
    } catch (e) {
      // 发送失败 (400/网络异常): 返回 false — UI 层据此保留输入并提示 (Y14, 原吞错不可感知成败)
      return false;
    }
  }

  /** R56 B-04: 发送自定义 emoji (Premium; 载荷组装在 TDLibSticker.sendCustomEmoji)。
   *  原 Composer 直调封装 — 无 PendingOutbox 离线挂起, 离线时误报"发送失败";
   *  本方法复用 sendWithOutbox (与 sendSticker 同链): 离线挂起入队 resolve null (返回 true),
   *  真实错误 reject → 调用方 toast 提示。返回 true=已发送/已挂起, false=失败。 */
  async sendCustomEmoji(customEmojiId: string, replyToMessageId: number = 0): Promise<boolean> {
    const dlg = Dialogs.getInstance().getSelected();
    if (!dlg || customEmojiId.length === 0) return false;
    try {
      // 话题内发送: 发送前快照当前话题 id (同 sendSticker 模式)
      const curTopicId = this.currentTopicId;
      const emojiType: Record<string, Object> = { '@type': 'textEntityTypeCustomEmoji', 'custom_emoji_id': customEmojiId };
      const emojiEntity: Record<string, Object> = {
        '@type': 'textEntity',
        'offset': 0,
        'length': 1,
        'type': emojiType,
      };
      const formatted: Record<string, Object> = {
        '@type': 'formattedText',
        'text': ' ',
        'entities': [emojiEntity],
      };
      const content: Record<string, Object> = { '@type': 'inputMessageText', 'text': formatted };
      const params: Record<string, Object> = TDLibService.getInstance().buildSendMessageParams(dlg.id,
        content, 0, false, curTopicId, replyToMessageId);
      const sent = await this.sendWithOutbox('sendMessage', dlg.id, params, curTopicId);
      // 46-2 (R10): 离线挂起已入 PendingOutbox (远端文件引用, 回放安全)
      if (sent === null) return true;
      // 竞态保护: await 期间切了会话或话题则丢弃回执 (同 sendSticker 语义)
      if (this.dialogId !== dlg.id || this.currentTopicId !== curTopicId) return true;
      const real = tdMessageToTGMessage(sent, dlg.id);
      this.appendIncoming(real);
      return true;
    } catch (e) {
      // 发送失败 (400/网络异常): 返回 false — UI 层提示 (Y14 语义)
      return false;
    }
  }

  /** 发送 GIF (已收藏 GIF, TDLib sendMessage + inputMessageAnimation)。
   *  话题内发送透传 topic_id (tl:2983/12060); 原 network 层 TDLibService.sendAnimation 封装已删
   *  → 载荷本文件内联构造 (inputFileId→inputAnimation→inputMessageAnimation), 经
   *  sendWithOutbox('sendMessage') → TDLibService 公开 send() 直传。
   *  回复链 (R10): replyToMessageId > 0 时载荷附 inputMessageReplyToMessage (同 sendCustomEmoji 透传范式)。
   *  返回 true=成功 (含离线挂起入队) / false=真失败 (400/网络异常), UI 层据此保留 GIF 面板并提示
   *  (Y14, 对齐 sendSticker:1785 语义; 原 Promise<void> 吞错致 onSendGif 无法感知成败) */
  // td_api inputAnimation 无 file_name/mime_type 字段 (R35-A5 实证, td_api.tl:5733), 发送 gif 无文件名/mime 概念
  async sendGif(fileId: number, width: number, height: number, duration: number, replyToMessageId: number = 0): Promise<boolean> {
    const dlg = Dialogs.getInstance().getSelected();
    if (!dlg || fileId <= 0) return false;
    try {
      // 远端文件引用 (animation.animation.id), 无需上传 (inputFileId 直引用远端文件)
      const inputFile: Record<string, Object> = { '@type': 'inputFileId', 'id': fileId };
      const inputAnimation: Record<string, Object> = {
        '@type': 'inputAnimation',
        'animation': inputFile,
        'duration': duration,
        'width': width,
        'height': height,
      };
      const content: Record<string, Object> = {
        '@type': 'inputMessageAnimation',
        'animation': inputAnimation,
      };
      const options: Record<string, Object> = {
        '@type': 'messageSendOptions',
        'disable_notification': false,
        'from_background': false,
      };
      const params: Record<string, Object> = {
        'chat_id': dlg.id,
        'input_message_content': content,
        'options': options,
      };
      // 回复链 (R10): GIF 回复态发送附 reply_to (同 sendCustomEmoji 透传范式, >0 才携带)
      if (replyToMessageId > 0) {
        const reply: Record<string, Object> = { '@type': 'inputMessageReplyToMessage', 'message_id': replyToMessageId };
        params['reply_to'] = reply;
      }
      // 话题内发送: 发送前快照当前话题 id (载荷与 await 后守卫基于同一快照, 与 sendText 同模式补 topicId 守卫)
      const curTopicId = this.currentTopicId;
      this.attachTopicId(params, curTopicId);
      const sent = await this.sendWithOutbox('sendMessage', dlg.id, params, curTopicId);
      // 46-2 (R10): 离线挂起已入 PendingOutbox (贴纸/GIF 为远端文件引用, 回放安全), 无占位需保留
      if (sent === null) return true;
      // 竞态保护: await 期间切了会话或话题则丢弃回执。保守丢弃与 updateNewMessage 兜底语义一致:
      // 真实消息由 updateNewMessage 补入正确会话/线程; 话题已切时直接 append 会把旧线程消息混入当前话题列表
      if (this.dialogId !== dlg.id || this.currentTopicId !== curTopicId) return true;
      const real = tdMessageToTGMessage(sent, dlg.id);
      this.appendIncoming(real);
      return true;
    } catch (e) {
      // 发送失败 (400/网络异常): 返回 false — UI 层据此保留 GIF 面板并提示 (Y14, 原吞错不可感知成败)
      return false;
    }
  }

  /** 探测本地图片宽高 (inputPhoto.width/height, tl:5756), 失败返回 0。
   *  复制自 TDLibService 私有方法 (network/ 禁改, 公开 send() 无法复用其私有预处理) */
  private async probeImageSize(filePath: string): Promise<number[]> {
    try {
      // @kit.ImageKit: createImageSource(filePath) 按路径解码 → getImageInfo() 取原始宽高;
      // 陷阱: ImageSource.release() 返回 Promise (API 9+) 必须 await 消费, 防原生解码句柄滞留 (docs/pitfalls/kit-notificationkit.md:15)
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
   * 发图前预处理 (EXIF 方向归一 + 大图压缩)。R53 Y03: 双实现 (TDLibService/History 复制体,
   *  R37-fix-21 G2) 统一迁至 network/MediaPreprocess.ets 并在 taskpool worker 执行
   *  (REMAINING_GAPS #11, 原 UI 线程同步解码/压缩可阻塞数百 ms), 本方法保留私有壳委托
   *  同一实现 — 发送载荷/产物清理契约 (send_<ts>.jpg 成功即删, R41 A1) 不变。
   * - 读 EXIF Orientation (image.getImageProperty + PropertyKey.ORIENTATION, since 12 非弃用重载), 90/180/270 旋转归一 (手机竖拍图方向错位)
   * - 长边 >2560px 压缩到 1920px / JPEG q85 (20MP 原图 80MB RGBA → ~1-2MB, 节省流量与对端加载)
   * - 无需处理返回原路径; 任何失败降级原路径 (发送链路永不因预处理中断)
   * - 产物 send_<ts>.jpg (cacheDir) 由调用方发送成功后清理 — 对齐 TDLibService R40 FIX-11-1
   *   范式, 本文件 sendMediaPath/sendAlbumPath 已接线 (R41 A1); 失败/离线挂起保留供重试/回放
   */
  private async preprocessPhoto(filePath: string): Promise<string> {
    try {
      return await preprocessPhotoOffload(filePath, AppContext.get().cacheDir);
    } catch (e) {
      return filePath;   // 与原实现 catch 语义一致: 任何失败降级原路径
    }
  }

  /** 探测本地视频宽高与时长 (inputVideo, tl:5775)。AVPlayer prepared 态读 width/height/duration, 失败返回 0。
   *  R53 Y03: 与 TDLibService 复制体统一迁至 network/MediaPreprocess.ets (taskpool worker 执行,
   *  REMAINING_GAPS #11, AVPlayer prepare 不再阻塞 UI 线程); 任务派发失败降级主线程内联, 行为与迁移前一致 */
  private async probeVideoMeta(filePath: string): Promise<number[]> {
    try {
      return await probeVideoMetaOffload(filePath);
    } catch (e) {
      return [0, 0, 0];   // 与原实现 catch 语义一致: 探测失败降级 0
    }
  }

  /** R44 A5 (R43 C1-G4 修复): 同路径多条失败占位的「最迟一条」反查。
   *  语义: 重试/重发对应的是最近一次失败尝试 → 返回该路径 (mediaUrl===path) 下
   *  status=Failed 的本地占位 (负 id) 中**创建最迟**者。键 = (date 降序, id 降序):
   *  占位 id 为随机负值 (makeLocalMessage: -random-1), 列表按 id 升序排列 → 原「从
   *  尾部反向扫描首个命中」实为「取最大负 id」, 与创建时间无关 (同路径先后两次失败
   *  占位 id=-500 先建 / -900 后建时反向扫描误取先建者, 与注释宣称的「取最迟」相反);
   *  date 为创建时刻 unix 秒 (makeLocalMessage 置位), 跨秒即精确; 同秒并列 (同一
   *  sendAlbumPath 循环内多占位) 退化为 id 最大 = 原反向扫描行为, 零回归。
   *  调用方语义: caption 兜底取最迟占位 caption; 重试成功仅收敛该最迟占位, 其余
   *  同路径 Failed 占位保留 (确未发出, 语义正确, R43 C1-G4)。无命中返回 undefined
   *  (单媒体发送无占位 → 调用方维持原路径: 空 caption / appendIncoming)。
   *  R45 A1 (R44 C1 G3 销项): 提为公开 — Composer.retryUpload 反查接线 (原 Composer 侧
   *  尾部反向扫描 = 取最大负 id, 且 getMessages() 为话题过滤视图, 双重缺陷, 见 report-R44-a5.md)。 */
  findLatestFailedPlaceholder(path: string): TGMessage | undefined {
    let best: TGMessage | undefined = undefined;
    for (let i = 0; i < this.messages.length; i++) {
      const ph = this.messages[i];
      if (ph.id < 0 && ph.mediaUrl === path && ph.status === MessageStatus.Failed) {
        if (best === undefined || ph.date > best.date || (ph.date === best.date && ph.id > best.id)) {
          best = ph;
        }
      }
    }
    return best;
  }

  /** 发送媒体 (kind: photo/video/animation/audio/file; caption: 媒体文字说明, 重发失败消息时保留)。
   *  返回 true=发送成功, false=无会话/发送失败 (调用方据此决定提示与临时文件去留; 失败静默, 不弹 toast)。
   *  话题内发送透传 topic_id (tl:2983/12060); network 层 sendMedia 封装无 topicId 参数且 network/ 禁改
   *  → 走公开 send() 直传 (TDLibService.ets:306), 载荷与 TDLibService.sendMedia 逐字段对齐
   *  (私有预处理 preprocessPhoto/probeImageSize/probeVideoMeta 已复制到本文件, 行为一致);
   *  R35 FIX-A4: audio 分支 = inputMessageAudio 音乐气泡+时长 (network sendMedia 无 audio
   *  分支且 network/ 禁改, 此处扩展, 见分支内注释);
   *  R49 F18: animation 分支 = inputMessageAnimation 动图语义 (拖放/分享 .gif 经此发送,
   *  原 photo 分支 inputMessagePhoto 发静态图动画丢失; 结构对齐 sendGif:1882 同款包装);
   *  R38 FIX-16: 重发媒体保留回复引用 — replyToMsgId>0 时载荷附 reply_to
   *  (inputMessageReplyToMessage tl:3068, 与 sendTdMessage 同款, 仅 message_id 无 quote 重建);
   *  R40 FIX-02: 发送侧回复态注入 — 调用方未显式传 replyToMsgId (>0, 重发/retry 场景) 时读
   *  composeState (mode===1 → targetId), 回复+发媒体不再丢回复链 (R39-L5); 消费后 cancelCompose
   *  (与 sendTextEx 语义一致); 编辑态 (mode===2) 不触碰;
   *  R41 A1 (R40-L4 G1): fromResend=true 时完全跳过 composeState 兜底 — 重发路径显式传参覆盖
   *  (replyToMsgId 用失败占位 msg 值), 不读 composeState 也不 cancelCompose, 防重发误挂
   *  用户当前活跃回复并消费回复条 (G1 低危销项)。
   *  R43 A6 (R42 C1-G1/G2): fromResend=true 时成功回执按占位 id 收敛旧失败占位
   *  (replaceMessage 范式, 原 appendIncoming 仅按 id 去重 → 双气泡残留) + 空 caption
   *  时读失败占位 mediaCaption 兜底 (重试携带原 caption; 占位 caption 由 sendAlbumPath
   *  占位循环同步, 见下方实现注释)。
   *  fromResend: 重发调用置 true (resendMessage 五分支); 正常 UI 发送默认 false 保留回复态注入。
   *  chatId (R54 F12 尾参): 非 0 时发送到指定会话 (会话行文件拖放 — 非当前选中会话;
   *  群/频道目标 chatId 恒为负, 故以 !==0 判定, 不可用 >0),
   *  缺省 0 = 当前选中会话 (原语义); 仅影响目标 chat_id, 回复态/话题快照语义不变。 */
  async sendMediaPath(filePath: string, kind: string, caption: string = '',
    replyToMsgId: number = 0, opts: MediaSendOptions = {}, fromResend: boolean = false,
    chatId: number = 0): Promise<boolean> {
    const dlg = chatId !== 0 ? Dialogs.getInstance().getById(chatId) : Dialogs.getInstance().getSelected();
    if (!dlg || filePath.length === 0) return false;
    // RB-1 回归修复: 话题快照在预处理 await 之前 — 与 chat_id 同一时刻快照 (原在
    // preprocessPhoto/probeVideoMeta 多轮 await 之后, 期间切论坛会话会把新话题 id 附到
    // 旧会话载荷上 → thread not found / 落错话题)
    const curTopicId = this.currentTopicId;
    // R40 FIX-02: 回复态读取 (对齐 sendTextEx:3462 范式) — 显式 replyToMsgId (>0, 重发)
    // 优先, 否则 composeState mode===1 (回复态) 取 targetId; 消费后 cancelCompose 与文本一致
    // R41 A1: fromResend=true (重发路径) 跳过 composeState 兜底 — 不读不消费, 防误挂活跃回复
    const replyTo: number = replyToMsgId > 0 ? replyToMsgId
      : (!fromResend && this.composeState.mode === 1 ? this.composeState.targetId : 0);
    if (!fromResend && this.composeState.mode === 1 && replyToMsgId <= 0) {
      this.cancelCompose();
    }
    // R43 A6 (R42 C1-G2): 重试携带失败占位 caption — Composer.retryUpload 重试传空 caption,
    // 相册占位创建时已同步 mediaCaption (sendAlbumPath 占位循环, R43 A6);
    // fromResend 且 caption 为空时读占位兜底 (与 retryUpload 的 replyToMsgId 反查同构:
    // 取最迟一条同路径 Failed 本地占位; 单媒体失败无占位 → 维持空 caption 原语义)
    let effCaption: string = caption;
    if (fromResend && effCaption.length === 0) {
      // R44 A5 (R43 C1-G4): 最迟反查改 (date, id) 双键 — 原尾部反向扫描 = 取最大负 id,
      // 占位 id 随机, 与「最迟创建」无关 (同路径多次失败占位时可能取到旧占位 caption)
      const ph = this.findLatestFailedPlaceholder(filePath);
      if (ph !== undefined) {
        effCaption = ph.mediaCaption;
      }
    }
    try {
      // R41 A1: 预处理产物 (send_<ts>.jpg) 登记, 发送成功后清理 (对齐 TDLibService R40 FIX-11-1 范式)
      let prepared: string = '';
      // R35 FIX-A5: 清理死局部变量 mime (含其输入 name/lower) — TDLib 载荷链
      // (inputFileLocal/inputMessagePhoto/Video/Document, td_api.tl:325/6024/6035/6008)
      // 无 mime_type 字段, MIME 由 TDLib 按文件名/内容自行检测, mime 无处可传 (R34-L3)
      let inputFile: Record<string, Object>;
      if (kind === 'photo') {
        // 与 TDLibService.sendMedia 一致: 发图前预处理 (EXIF 方向归一 + 超 2560px 大图压缩到 1920px/q85),
        // 小图原样直传 (零额外开销); 处理失败降级原图
        prepared = await this.preprocessPhoto(filePath);
        inputFile = { '@type': 'inputFileLocal', 'path': prepared };
      } else {
        inputFile = { '@type': 'inputFileLocal', 'path': filePath };
      }
      const formatted: Record<string, Object> = { '@type': 'formattedText', 'text': effCaption, 'entities': [] };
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
          'has_spoiler': opts.hasSpoiler ?? false,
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
          'has_spoiler': opts.hasSpoiler ?? false,
        };
      } else if (kind === 'audio') {
        // R35 FIX-A4: 音频 → inputMessageAudio 音乐气泡 (td_api.tl:5776 inputAudio{audio,
        // duration, title, performer}, 仅 audio/duration 必填), 时长 AVPlayer 探测 —
        // probeVideoMeta 兼容音频 (与 TDLibService.editMessageMedia kind=3 同款,
        // td_api.h:13470; 探测失败降级 0)。原 audio/voice/file 均落文档分支 → 音乐
        // 气泡发送/重发降级文档 (R34-L3)
        const meta = await this.probeVideoMeta(filePath);
        const inputAudio: Record<string, Object> = {
          '@type': 'inputAudio',
          'audio': inputFile,
          'duration': Math.max(0, Math.round(meta[2] / 1000)),
        };
        content = {
          '@type': 'inputMessageAudio',
          'audio': inputAudio,
          'caption': formatted,
        };
      } else if (kind === 'animation') {
        // R49 F18: 本地 .gif → inputMessageAnimation 动图语义 (原 photo 分支 inputMessagePhoto
        // 发静态图动画丢失; 结构对齐 sendGif:1882 同款 inputAnimation 包装, 本地文件走
        // inputFileLocal 自动上传; 尺寸/时长探测失败降级 0 — TDLib 对本地文件可自行探测)
        const dims = await this.probeImageSize(filePath);
        const meta = await this.probeVideoMeta(filePath);
        const inputAnimation: Record<string, Object> = {
          '@type': 'inputAnimation',
          'animation': inputFile,
          'duration': Math.max(0, Math.round(meta[2] / 1000)),
          'width': dims[0],
          'height': dims[1],
        };
        content = {
          '@type': 'inputMessageAnimation',
          'animation': inputAnimation,
          'caption': formatted,
        };
      } else {
        // voice/file 落文档分支 (与 TDLibService.sendMedia 行为一致; 语音走 sendVoicePath 专用管线)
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
        'chat_id': dlg.id,
        'input_message_content': content,
        // R9 联动 (05-1): 无声发送透传 disable_notification
        'options': { '@type': 'messageSendOptions', 'disable_notification': opts.silent ?? false } as Record<string, Object>,
      };
      // 话题内发送: 快照在函数开头已取 (RB-1: 与 chat_id 同刻, 防预处理 await 期间切会话错附话题)
      this.attachTopicId(params, curTopicId);
      // R38 FIX-16: 重发媒体保留回复引用 — replyTo>0 附 reply_to (与 sendTdMessage 同款
      // inputMessageReplyToMessage, 仅 message_id 无 quote; 直传层 send() 顶层字段支持)
      if (replyTo > 0) {
        params['reply_to'] = { '@type': 'inputMessageReplyToMessage', 'message_id': replyTo } as Record<string, Object>;
      }
      const sent = await this.sendWithOutbox('sendMessage', dlg.id, params, curTopicId);
      // 46-2 (R10): 离线挂起已入 PendingOutbox — 返回 true (消息已入队, 调用方保留
      // 临时文件供回放; 占位保持 Sending, 由 update 事件或 ready 回放收敛)
      if (sent === null) return true;
      // R41 A1 (R40 FIX-11-1 范式补全 History 侧): 发送成功即删 send_<ts>.jpg 预处理产物 —
      // 防 cacheDir 累积 (TDLibService.sendMedia 已落地同款, 本文件 photo 链此前漏删);
      // 离线挂起 (sent===null) 保留供回放; 失败保留 (调用方可能重试, 重试链会重新预处理);
      // 原图直传 (prepared === filePath) 不删; 文件已被系统缓存策略回收/不存在时忽略
      if (prepared.length > 0 && prepared !== filePath) {
        try {
          fs.unlinkSync(prepared);
        } catch (e) {
          // 文件已被系统缓存策略回收/不存在, 忽略
        }
      }
      // 竞态保护: await 期间切了会话或话题则丢弃回执 (真实消息由 updateNewMessage 补入正确会话/线程);
      // 消息本身已发出, 仍算发送成功
      if (this.dialogId !== dlg.id || this.currentTopicId !== curTopicId) return true;
      const real = tdMessageToTGMessage(sent, dlg.id);
      // R43 A6 (R42 C1-G1): 重试成功后收敛旧失败占位 — fromResend=true (Composer.retryUpload
      // 单媒体重发) 时旧失败占位 (负 id, mediaUrl===源路径 && Failed, 相册发送失败产生) 仍在列,
      // 若 appendIncoming 仅按 id 去重 (正 id 回执 ≠ 负 id 占位) → 真实消息追加后失败占位
      // 双气泡永久残留; updateMessageSendSucceeded 分支的 old_message_id 为 TDLib 内部临时 id
      // (sendMediaPath 载荷不带 message_id, TDLib 自行生成), 与本地占位随机负 id 不同源,
      // 该分支 findIndex 匹配不到 → 收敛必须在本处: 对齐 sendTextEx 的 replaceMessage 范式,
      // 回执按占位 id 替换 (dupIdx 竞态去重 + 负段归位正段不变式由 replaceMessage 内部处理);
      // R44 A5 (R43 C1-G4): 收敛目标改 (date, id) 双键取最迟一条 (findLatestFailedPlaceholder) —
      // 原尾部反向扫描 = 取最大负 id, 占位 id 随机 → 同路径多条失败占位时可能收敛旧占位、
      // 而本次重试对应的新占位残留 Failed (红圈错挂); 仅收敛一条, 其余同路径 Failed 占位
      // 保留 (确未发出, 语义正确); 无占位 (单媒体失败不留条) 退化为 appendIncoming 原路径
      if (fromResend) {
        const ph = this.findLatestFailedPlaceholder(filePath);
        if (ph !== undefined) {
          this.replaceMessage(ph.id, real);
          return true;
        }
      }
      this.appendIncoming(real);
      return true;
    } catch (e) {
      // 发送失败: 保持静默 (不弹 toast), 由调用方依据返回值决定反馈与临时文件去留
      return false;
    }
  }

  /** 相册批量发送 (sendMessageAlbum, 多图合并为相册消息)。
   *  乐观占位: 上传期间先显示本地图片 (Sending 状态), 服务端响应后替换为真实消息。
   *  captions: 每张图的文字说明 (与 filePaths 一一对应, 缺省为空; 重发失败媒体时保留原 caption)。
   *  replyToMsgId: 回复目标消息 id (R40 FIX-02: 发送侧回复态注入 + 重发透传, 默认 0=无回复;
   *  占位 replyToMsgId/replyInfo 同步注入, 失败重发保留回复链 R39-L5);
   *  fromResend: 重发调用置 true — 跳过 composeState 兜底 (R41 A1 G1 销项, 同 sendMediaPath)。
   *  话题内发送透传 topic_id (tl:2983/12060); 原 network 层 TDLibService.sendAlbum 封装已删
   *  → 载荷本文件内联构造 (inputFileLocal→preprocessPhoto→inputMessagePhoto 逐张), 经
   *  sendWithOutbox('sendMessageAlbum') → TDLibService 公开 send() 直传。
   *  返回 true=发送成功/离线挂起, false=无会话/发送失败 (R45 A1: 原 void — 内部 catch 吞
   *  异常不 rethrow, 失败语义对调用方不可见; 改 boolean 供 resendMessage photo 分支失败检测;
   *  失败/部分失败时占位已标 Failed 红圈可再重发, 调用方据此补提示; 正常 UI 发送忽略返回值) */
  async sendAlbumPath(filePaths: string[], captions: string[] = [],
    replyToMsgId: number = 0, opts: MediaSendOptions = {}, fromResend: boolean = false): Promise<boolean> {
    const dlg = Dialogs.getInstance().getSelected();
    if (!dlg || filePaths.length === 0) return false;
    // RB-1 回归修复: 话题快照在逐张预处理 await 之前 — 与 chat_id 同一时刻快照
    // (原在 preprocessPhoto 多轮 await 之后, 期间切论坛会话会把新话题 id 附到旧会话载荷)
    const curTopicId = this.currentTopicId;
    // R40 FIX-02: 回复态读取 (对齐 sendTextEx:3462 范式) — 显式 replyToMsgId (>0, 重发)
    // 优先, 否则 composeState mode===1 (回复态) 取 targetId; 消费后 cancelCompose 与文本一致
    // R41 A1: fromResend=true (重发路径) 跳过 composeState 兜底 — 不读不消费, 防误挂活跃回复
    const replyTo: number = replyToMsgId > 0 ? replyToMsgId
      : (!fromResend && this.composeState.mode === 1 ? this.composeState.targetId : 0);
    const replyPreview: string = !fromResend && this.composeState.mode === 1 ? this.composeState.targetText : '';
    if (!fromResend && this.composeState.mode === 1 && replyToMsgId <= 0) {
      this.cancelCompose();
    }
    // 占位消息 (本地路径直接可渲染; 回归12 P2: 透传当前话题, 话题内占位不被 getMessages 过滤)
    const tmpIds: number[] = [];
    for (let i = 0; i < filePaths.length; i++) {
      const p: string = filePaths[i];
      const tmp = this.makeLocalMediaMessage(dlg, p, curTopicId);
      // R40 FIX-02: 相册占位携带回复态 — 占位 replyToMsgId 供失败重发透传 (resendMessage photo
      // 分支), replyInfo 供占位回复条预览 (与 sendTextEx:3481-3484 同款, 文本=发送侧快照 targetText)
      if (replyTo > 0) {
        tmp.replyToMsgId = replyTo;
        tmp.replyInfo = { msgId: replyTo, userId: 0, userName: '', text: replyPreview, mediaType: 0 };
      }
      // R43 A6 (R42 C1-G2): 占位同步 caption — 失败占位显示原 caption, 且供重试/重发透传
      // (resendMessage photo 分支与 retryUpload 均取占位 mediaCaption; 原恒空 → 相册 caption
      // 失败重发/重试丢失; 相册 caption 语义与载荷一致: 仅首图挂 caption, 其余空)
      tmp.mediaCaption = captions.length > i ? captions[i] : '';
      tmpIds.push(tmp.id);
      this.messages.push(tmp);
    }
    this.messages.sort(compareMessages);
    this.notify();
    try {
      // R41 A1: 逐张预处理产物 (send_<ts>.jpg) 登记, 发送成功后统一清理 (对齐 TDLibService R40 FIX-11-1)
      const preparedPaths: string[] = [];
      const contents: Record<string, Object>[] = [];
      for (let i = 0; i < filePaths.length; i++) {
        // 发图前预处理 (EXIF 方向归一 + 大图压缩), 失败降级原图
        const prepared = await this.preprocessPhoto(filePaths[i]);
        preparedPaths.push(prepared);
        const inputFile: Record<string, Object> = { '@type': 'inputFileLocal', 'path': prepared };
        const formatted: Record<string, Object> = {
          '@type': 'formattedText',
          'text': captions.length > i ? captions[i] : '',
          'entities': [],
        };
        const dims = await this.probeImageSize(prepared);
        const inputPhoto: Record<string, Object> = {
          '@type': 'inputPhoto',
          'photo': inputFile,
          'width': dims[0],
          'height': dims[1],
        };
        const content: Record<string, Object> = {
          '@type': 'inputMessagePhoto',
          'photo': inputPhoto,
          'caption': formatted,
          'has_spoiler': opts.hasSpoiler ?? false,
        };
        contents.push(content);
      }
      const options: Record<string, Object> = {
        '@type': 'messageSendOptions', 'disable_notification': opts.silent ?? false, 'from_background': false, 'protect_content': false
      };
      const params: Record<string, Object> = {
        'chat_id': dlg.id,
        'input_message_contents': contents,
        'options': options,
      };
      // 话题内发送: 快照在函数开头已取 (RB-1: 与 chat_id 同刻, 防预处理 await 期间切会话错附话题)
      this.attachTopicId(params, curTopicId);
      // R40 FIX-02: 相册回复引用 — replyTo>0 附 reply_to (sendMessageAlbum 支持
      // inputMessageReplyToMessage, 与 sendMediaPath 同款; 原相册链无回复透传, 回复丢链 R39-L5)
      if (replyTo > 0) {
        params['reply_to'] = { '@type': 'inputMessageReplyToMessage', 'message_id': replyTo } as Record<string, Object>;
      }
      const sent = await this.sendWithOutbox('sendMessageAlbum', dlg.id, params, curTopicId);
      // 46-2 (R10): 离线挂起已入 PendingOutbox — 占位保持 Sending, 由 update 事件或 ready 回放收敛
      if (sent === null) return true;
      // R41 A1 (R40 FIX-11-1 范式补全 History 侧): 相册发送成功即删 send_<ts>.jpg 预处理产物 —
      // 防 cacheDir 累积; 离线挂起 (sent===null) 保留供回放; 失败保留 (重试链会重新预处理);
      // 原图直传 (prepared === filePaths[i]) 不删; 文件已被系统缓存策略回收/不存在时忽略
      for (let i = 0; i < preparedPaths.length; i++) {
        const p: string = preparedPaths[i];
        if (p.length > 0 && p !== filePaths[i]) {
          try {
            fs.unlinkSync(p);
          } catch (e) {
            // 文件已被系统缓存策略回收/不存在, 忽略
          }
        }
      }
      // 竞态保护: await 期间切了会话或话题则丢弃 (旧列表已随切换清空, 占位替换无意义;
      // 真实消息由 updateNewMessage 补入正确会话/线程; 消息本身已发出, 仍算发送成功)
      if (this.dialogId !== dlg.id || this.currentTopicId !== curTopicId) return true;
      const rawMsgs: Record<string, Object>[] = (sent['messages'] as Record<string, Object>[]) ?? [];
      // 按顺序替换占位 (回归12 P1: 补 dupIdx 竞态去重 — updateNewMessage 可能已先于
      // sendMessageAlbum 响应把真实消息 appendIncoming 入列, 无去重则同 id 双条永久残留)
      for (let i = 0; i < rawMsgs.length && i < tmpIds.length; i++) {
        const real = tdMessageToTGMessage(rawMsgs[i], dlg.id);
        const dupIdx = this.messages.findIndex((m: TGMessage): boolean => m.id === real.id);
        const idx = this.messages.findIndex((m: TGMessage): boolean => m.id === tmpIds[i]);
        if (dupIdx >= 0 && idx >= 0) {
          // 真实消息已入列: 只删占位, 以新回执覆盖原位
          this.messages.splice(idx, 1);
          this.messages[dupIdx] = real;
        } else if (idx >= 0) {
          this.messages[idx] = real;
        } else if (dupIdx >= 0) {
          this.messages[dupIdx] = real;
        } else {
          this.messages.push(real);
        }
      }
      // 服务器返回消息数 < 占位数 (部分失败/合并) 时, 剩余占位标记失败, 防永久停在 Sending 态;
      // R45 A1: 部分失败按失败计 (返回 false, resendMessage photo 分支据此补 toast)
      if (rawMsgs.length < tmpIds.length) {
        for (let i = rawMsgs.length; i < tmpIds.length; i++) {
          const idx = this.messages.findIndex((m: TGMessage): boolean => m.id === tmpIds[i]);
          if (idx >= 0) {
            this.messages[idx].status = MessageStatus.Failed;
          }
        }
        this.messages.sort(compareMessages);
        this.notify();
        return false;
      }
      this.messages.sort(compareMessages);
      this.notify();
      return true;
    } catch (e) {
      // 发送失败: 占位标记失败 (UI 显示重发提示); R45 A1: 返回 false 供调用方补提示
      for (const id of tmpIds) {
        const idx = this.messages.findIndex((m: TGMessage): boolean => m.id === id);
        if (idx >= 0) {
          this.messages[idx].status = MessageStatus.Failed;
        }
      }
      this.notify();
      return false;
    }
  }

  /** 本地媒体乐观占位消息 (发送前显示, 上传完成后替换)。
   *  threadId: 论坛话题线程 id (回归12 P2: 话题内发相册/媒体时占位带当前话题,
   *  否则被 getMessages() 话题过滤 → 无乐观回显; 对齐 sendText:985 的 makeLocalMessage 用法) */
  private makeLocalMediaMessage(dlg: TGDialog, path: string, threadId: number = 0): TGMessage {
    const tmp = this.makeLocalMessage(dlg, '', threadId);
    tmp.mediaUrl = path;
    tmp.isMedia = true;
    tmp.status = MessageStatus.Sending;
    const lower = path.toLowerCase();
    if (lower.endsWith('.mp4') || lower.endsWith('.mov') || lower.endsWith('.webm')) {
      tmp.mediaType = MessageType.Video;
      tmp.mediaCaption = '';
    } else {
      tmp.mediaType = MessageType.Photo;
    }
    return tmp;
  }

  /** 发送语音消息 (录音文件, M4A → inputMessageVoiceNote 语音气泡+波形)。
   *  载荷核对 td_api.h:13605 inputMessageVoiceNote{voice_note, caption, self_destruct_type} /
   *  13613 inputVoiceNote{voice_note, duration, waveform} (td_api.tl:5785):
   *  OGG/Opus、MP3、M4A/AAC 走语音气泡; 其余降级 inputMessageAudio (td_api.h:13470, 无 self_destruct_type)。
   *  self_destruct_type 仅私聊支持 (td_api.tl:5785 "private chats only"), 0=不设 (pass null);
   *  聊天级 TTL 档位 (setChatMessageAutoDeleteTime, 现有 TTL 按钮) 对所有消息自动生效。
   *  定时叠加 (FIX-W5 核验): 本路径无 scheduling_state 参数 — 定时发送仅文本路径
   *  (sendScheduled), 语音/视频不可定时; 若未来叠加, options.scheduling_state 与内容
   *  self_destruct_type 为 sendMessage 两个独立字段 (tl:5853/12060), 互不冲突 —
   *  自毁计时自对方阅读/打开内容起算 (td_api.tl:3585; MessagesManager.cpp:10204 ttl_on_view),
   *  与计划发送时刻无关, 定时不侵蚀自毁时长。
   *  话题内发送透传 topic_id (tl:2983/12060); 原 network 层 TDLibService.sendVoice 封装已删
   *  (无 topicId/self_destruct_type 参数) → 载荷本文件内联构造 (inputFileLocal→inputVoiceNote
   *  →inputMessageVoiceNote, 或 inputAudio 降级), 经 sendWithOutbox('sendMessage') →
   *  TDLibService 公开 send() 直传。
   *  R40 FIX-02: 发送侧回复态注入 — 调用方未显式传 replyToMsgId (>0, 重发场景) 时读
   *  composeState (mode===1 → targetId), 回复+发语音不再丢回复链 (R39-L5); 消费后
   *  cancelCompose (与 sendTextEx 语义一致); 编辑态 (mode===2) 不触碰;
   *  R41 A1 (R40-L4 G1): fromResend=true 时完全跳过 composeState 兜底 — 重发路径显式传参覆盖,
   *  不读 composeState 也不 cancelCompose (同 sendMediaPath/sendAlbumPath)。 */
  async sendVoicePath(filePath: string, durationMs: number, selfDestructSecs: number = 0,
    replyToMsgId: number = 0, fromResend: boolean = false): Promise<void> {
    const dlg = Dialogs.getInstance().getSelected();
    if (!dlg || filePath.length === 0) return;
    // R40 FIX-02: 回复态读取 (对齐 sendTextEx:3462 范式) — 显式 replyToMsgId (>0, 重发)
    // 优先, 否则 composeState mode===1 (回复态) 取 targetId; 消费后 cancelCompose 与文本一致
    // R41 A1: fromResend=true (重发路径) 跳过 composeState 兜底 — 不读不消费, 防误挂活跃回复
    const replyTo: number = replyToMsgId > 0 ? replyToMsgId
      : (!fromResend && this.composeState.mode === 1 ? this.composeState.targetId : 0);
    if (!fromResend && this.composeState.mode === 1 && replyToMsgId <= 0) {
      this.cancelCompose();
    }
    try {
      // M4A/MP3 走 inputMessageVoiceNote, 生成估算波形
      const waveform = generateEstimatedWaveform(durationMs);
      const inputFile: Record<string, Object> = { '@type': 'inputFileLocal', 'path': filePath };
      const formatted: Record<string, Object> = { '@type': 'formattedText', 'text': '', 'entities': [] };
      const durationSec: number = Math.max(1, Math.round(durationMs / 1000));
      const lower = filePath.toLowerCase();
      // TDLib inputVoiceNote 接受: OGG/Opus, MP3, M4A/AAC (tl:5785)
      const isVoiceNote: boolean = lower.endsWith('.ogg') || lower.endsWith('.oga') || lower.endsWith('.opus') ||
        lower.endsWith('.m4a') || lower.endsWith('.mp3') || lower.endsWith('.aac');
      let content: Record<string, Object>;
      if (isVoiceNote) {
        const inputVoice: Record<string, Object> = {
          '@type': 'inputVoiceNote',
          'voice_note': inputFile,
          'duration': durationSec,
          'waveform': waveform,  // V124: 5-bit 打包 base64 波形
        };
        content = {
          '@type': 'inputMessageVoiceNote',
          'voice_note': inputVoice,
          'caption': formatted,
        };
        // 逐条自毁: 仅私聊 (messageSelfDestructTypeTimer, td_api.h:21268; td_api.tl:5785 "private chats only");
        // 聊天级自动删除不重复叠加; inputMessageAudio 降级分支无 self_destruct_type (td_api.h:13470) 不设
        if (selfDestructSecs > 0 && dlg.chatType === ChatType.Private) {
          content['self_destruct_type'] = {
            '@type': 'messageSelfDestructTypeTimer',
            'self_destruct_time': selfDestructSecs,
          } as Record<string, Object>;
        }
      } else {
        // 其他格式降级为音频气泡 (如 WAV 等, 理论上不应再走到这里)
        const inputAudio: Record<string, Object> = {
          '@type': 'inputAudio',
          'audio': inputFile,
          'duration': durationSec,
          'title': '语音消息',
          'performer': '',
        };
        content = {
          '@type': 'inputMessageAudio',
          'audio': inputAudio,
          'caption': formatted,
        };
      }
      const params: Record<string, Object> = {
        'chat_id': dlg.id,
        'input_message_content': content,
      };
      // 话题内发送: 发送前快照当前话题 id (载荷与 await 后守卫基于同一快照, 与 sendText 同模式补 topicId 守卫)
      const curTopicId = this.currentTopicId;
      this.attachTopicId(params, curTopicId);
      // R38 FIX-16: 语音重发保留回复引用 — replyTo>0 附 reply_to (与 sendMediaPath 同款
      // inputMessageReplyToMessage tl:3068; 原语音管线无回复引用, 重发丢回复链 R37-L5)
      if (replyTo > 0) {
        params['reply_to'] = { '@type': 'inputMessageReplyToMessage', 'message_id': replyTo } as Record<string, Object>;
      }
      const sent = await this.sendWithOutbox('sendMessage', dlg.id, params, curTopicId);
      // 46-2 (R10): 离线挂起已入 PendingOutbox (本地 M4A 路径, 调用方保留录音文件供回放)
      if (sent === null) return;
      // 竞态保护: await 期间切了会话或话题则丢弃回执。保守丢弃与 updateNewMessage 兜底语义一致:
      // 真实消息由 updateNewMessage 补入正确会话/线程; 话题已切时直接 append 会把旧线程消息混入当前话题列表
      if (this.dialogId !== dlg.id || this.currentTopicId !== curTopicId) return;
      this.appendIncoming(tdMessageToTGMessage(sent, dlg.id));
    } catch (e) {
      // 发送失败: 上抛 reject, 由调用方 (Composer.finishVoiceRecord) 的 catch 提示失败 (PC_23 R11①)
      // ArkTS 限制 throw 任意类型 → 归一为 Error
      throw e instanceof Error ? e : new Error(JSON.stringify(e));
    }
  }

  /** 发送视频消息 (圆形, 05-2/09-1: 录制 MP4 H.264 1:1 文件 → inputMessageVideoNote 圆形气泡)。
   *  载荷核对 td_api.h:13587 inputMessageVideoNote{video_note, self_destruct_type} /
   *  15541 inputVideoNote{video_note, thumbnail, duration, length} (td_api.tl:6040/5782):
   *  视频须为 MPEG4/H.264、正方形 (length=边长像素)、≤1 分钟; thumbnail/waveform/minithumbnail P3 可略。
   *  self_destruct_type 仅私聊支持 (td_api.tl:6040 "private chats only"), 0=不设 (pass null);
   *  聊天级 TTL 档位 (setChatMessageAutoDeleteTime, 现有 TTL 按钮) 对所有消息自动生效。
   *  话题内发送透传 topic_id — 与 sendVoicePath 同模式 (network/ 禁改 → 走公开 send() 直传)。
   *  R49 F17 (R48 A09 P2-2): 乐观占位 + 失败标 Failed (红圈可重发) + 返回 boolean —
   *  原失败仅上抛 reject, 调用方 toast 后消息凭空消失 (无占位无重发, 与 PC 失败消息可
   *  点击重发不对标); 占位仿 sendAlbumPath 范式 (makeLocalMediaMessage + 显式
   *  mediaType=Video + stickerFormat='videonote' 供 TGVideoBubble 圆形渲染与
   *  resendMessage 重发路由判定), 发送成功 replaceMessage 收敛 (竞态去重/负 id 段序
   *  不变式/replyInfo 保留, 同 sendTextEx:3753), 失败标 Failed (mediaUrl=源路径,
   *  resendMessage videonote 分支与 retryUpload 反查均按路径匹配, 天然兼容)。
   *  replyToMsgId: 重发透传回复引用 (resendMessage videonote 分支) — >0 附 reply_to
   *  并注入占位 replyToMsgId/replyInfo, 失败重发保留回复链 (sendVoicePath R38 FIX-16
   *  同款; 正常 UI 发送传缺省 0, 不读 composeState, 与既有调用点兼容)。
   *  @returns true=发送成功/离线挂起 (挂起已入 PendingOutbox, 占位保持 Sending,
   *           由 update 事件或 ready 回放收敛); false=发送失败 (占位已标 Failed 可重发,
   *           调用方据此补 toast, 与 sendMediaPath 失败静默 + 调用方提示同范式)。 */
  async sendVideoNotePath(filePath: string, durationMs: number, lengthPx: number,
    selfDestructSecs: number = 0, replyToMsgId: number = 0): Promise<boolean> {
    const dlg = Dialogs.getInstance().getSelected();
    if (!dlg || filePath.length === 0) return false;
    // 占位: 发送前入列 (本地文件路径可直接渲染; 回归12 P2: 透传当前话题防 getMessages 过滤)
    const curTopicId = this.currentTopicId;
    const tmp = this.makeLocalMediaMessage(dlg, filePath, curTopicId);
    tmp.mediaType = MessageType.Video;
    tmp.stickerFormat = 'videonote';
    tmp.mediaDuration = Math.max(1, Math.round(durationMs / 1000));
    // R49 F17: 重发场景回复引用注入 — 占位 replyToMsgId 供失败重发透传 (resendMessage
    // videonote 分支), replyInfo 供占位回复条预览 (与 sendAlbumPath R40 FIX-02 同款)
    if (replyToMsgId > 0) {
      tmp.replyToMsgId = replyToMsgId;
      tmp.replyInfo = { msgId: replyToMsgId, userId: 0, userName: '', text: '', mediaType: 0 };
    }
    this.messages.push(tmp);
    this.messages.sort(compareMessages);
    this.notify();
    try {
      const inputFile: Record<string, Object> = { '@type': 'inputFileLocal', 'path': filePath };
      const durationSec: number = Math.max(1, Math.round(durationMs / 1000));
      const inputVideo: Record<string, Object> = {
        '@type': 'inputVideoNote',
        'video_note': inputFile,
        'duration': durationSec,
        'length': lengthPx,
      };
      const content: Record<string, Object> = {
        '@type': 'inputMessageVideoNote',
        'video_note': inputVideo,
      };
      // 逐条自毁: 仅私聊 (messageSelfDestructTypeTimer, td_api.h:21268); 聊天级自动删除不重复叠加
      if (selfDestructSecs > 0 && dlg.chatType === ChatType.Private) {
        content['self_destruct_type'] = {
          '@type': 'messageSelfDestructTypeTimer',
          'self_destruct_time': selfDestructSecs,
        } as Record<string, Object>;
      }
      const params: Record<string, Object> = {
        'chat_id': dlg.id,
        'input_message_content': content,
      };
      // 话题内发送: 载荷与 await 后守卫基于同一快照 (快照在函数开头已取, 同 sendAlbumPath RB-1 范式)
      this.attachTopicId(params, curTopicId);
      // R49 F17: 重发保留回复引用 — replyToMsgId>0 附 reply_to (与 sendVoicePath/sendMediaPath
      // 同款 inputMessageReplyToMessage, 仅 message_id 无 quote)
      if (replyToMsgId > 0) {
        params['reply_to'] = { '@type': 'inputMessageReplyToMessage', 'message_id': replyToMsgId } as Record<string, Object>;
      }
      const sent = await this.sendWithOutbox('sendMessage', dlg.id, params, curTopicId);
      // 46-2 (R10): 离线挂起已入 PendingOutbox (本地 MP4 路径, 调用方保留录制文件供回放);
      // 占位保持 Sending, 由 update 事件或 ready 回放收敛
      if (sent === null) return true;
      // 竞态保护: await 期间切了会话或话题则丢弃回执 (真实消息由 updateNewMessage 补入
      // 正确会话/线程; 消息本身已发出, 仍算发送成功, 同 sendVoicePath 语义)
      if (this.dialogId !== dlg.id || this.currentTopicId !== curTopicId) return true;
      // R49 F17: 真实消息收敛占位 — replaceMessage 范式 (updateNewMessage 竞态去重 +
      // 负 id 段序不变式 + replyInfo 保留; 原 appendIncoming 仅按 id 去重, 负 id 占位
      // 匹配不到正 id 回执 → 双气泡残留)
      this.replaceMessage(tmp.id, tdMessageToTGMessage(sent, dlg.id));
      return true;
    } catch (e) {
      // R49 F17: 发送失败不再上抛 — 占位标 Failed (红圈可重发, PC 语义), 返回 false
      // 供调用方补 toast (与 sendMediaPath 失败静默 + 调用方提示同范式; 原上抛 reject →
      // Composer.finishVideoRecord catch 提示后消息凭空消失, 无法重发)
      const idx = this.messages.findIndex((m: TGMessage): boolean => m.id === tmp.id);
      if (idx >= 0) {
        this.messages[idx].status = MessageStatus.Failed;
      }
      this.notify();
      return false;
    }
  }

  // ==================== 46-2 (R10): 离线队列 (PendingOutbox) 入队/回放接线 ====================
  //
  // 语义 (详见 report-R10-offlinequeue.md):
  // - send() 超时且连接未就绪 → reject TD_PENDING_CODE (TDLibClient 46-1 修正) —
  //   TDLib 内部网络队列仍持有该请求 (约 60s 重试退避, 连接恢复自会重发), 不算失败;
  // - 本类各发送回调经 sendWithOutbox 捕获 pending → 载荷入 PendingOutbox 持久化兜底
  //   (占位保持 Sending, 不标 Failed、不弹错; 临时媒体文件由调用方按"成功"保留供回放);
  // - 收敛: 本进程入队项由 update 事件驱动 — 送达 (updateNewMessage/updateMessageSendSucceeded
  //   真实 id) → 出队 + 清占位; TDLib 重试放弃 (updateMessageSendFailed) → 转可回放并立即重放;
  // - 回放: 连接 ready (onReconnected) 只回放"跨进程恢复项" (TDLib 队列已随进程消失),
  //   本进程入队项在 SESSION_OUTBOX_GRACE_MS 宽限内跳过防重复发送; 成功出队/失败 markFailed
  //   (attempts 累加, ≥3 暂停自动回放保留条目)。
  // - F58 (R48 A46 #1): 跨进程媒体项首轮回放前等待 CROSS_PROCESS_REPLAY_DELAY_MS 收敛窗口
  //   (重启后 difference/update 回执可能晚于 ready 沿), 且本地媒体按 inputFileLocal 路径
  //   指纹 ('m:' 签名) 与回执一一对应收敛 — 原跨进程媒体项无签名收敛也无宽限,
  //   重启回放与回执竞态可能重复发送。

  /** 发送封装 — pending (离线挂起) → 入 PendingOutbox 并 resolve null; 真实错误照常 reject */
  private sendWithOutbox(method: string, chatId: number, params: Record<string, Object>, topicId: number):
    Promise<Record<string, Object> | null> {
    return TDLibService.getInstance().send(method, params).catch((e: Object) => {
      if (isTdPendingError(e)) {
        // R49 F63: 入队携带方法名 (相册=sendMessageAlbum) — 回放按 item.method 分发,
        // 防相册载荷 (input_message_contents 复数) 被硬编码 sendMessage 回放必 400 (R48 B01)
        this.enqueuePendingOutbox(method, chatId, params, topicId);
        return null;
      }
      // R61 (P2-4): 连接已就绪仍超时 = 结果未知 (TDLib 可能已发出, 也可能仍在内部队列) —
      // 旧实现直接 throw 标 Failed, 用户重发产生重复消息 (服务端无去重)。统一入离线队列:
      // 已发出 → 晚到回执 (updateMessageSendSucceeded, 路由层白名单已放行) 按签名收敛出队;
      // 未发出 → 连接恢复后 PendingOutbox 回放。本函数即发送专用, 入队语义安全。
      const raw = e as TDError | null;
      if (raw !== null && raw !== undefined && raw.code === TD_TIMEOUT_CODE) {
        L.warn('History 发送超时(结果未知, chat %{public}d): %{public}s — 入队防重复发送',
          chatId, method);
        this.enqueuePendingOutbox(method, chatId, params, topicId);
        return null;
      }
      // ArkTS 限制 throw 任意类型 → 归一为 Error (与 sendVoicePath 同范式)
      throw e instanceof Error ? e : new Error(JSON.stringify(e));
    });
  }

  /** 入待发送队列 (按活跃账号分区; enqueue 载荷相同仅告警不吞, 双路径防重由
   *  sessionOutboxIds/payloadSignature 主去重层承担 — R53 Y13 与 PendingOutbox.enqueue 注释对齐)。
   *  method=发送方法名 (回放分发键)。返回 item id; ''=载荷非法未入队 */
  private enqueuePendingOutbox(method: string, chatId: number, payload: Record<string, Object>, topicId: number = 0): string {
    const id = PendingOutbox.getInstance().enqueue(TDLibService.getInstance().getActiveIndex(), chatId, payload, topicId, method);
    if (id.length > 0) {
      this.sessionOutboxIds.add(id);
      L.info('History 离线挂起入队(chat %{public}d, topic %{public}d): %{public}s',
        chatId, topicId, id);
    }
    return id;
  }

  /** 去重键 (载荷侧): 文本/贴纸/GIF 有稳定键 (text / 远端文件 id), 本地媒体用
   *  inputFileLocal 路径指纹 (F58)。与 contentSignature 同构, 用于把 update 事件中的
   *  "已送达真实消息"对应到队列项 (重放防重复的核心键; 载荷结构按 td_api.h inputMessage* 核对) */
  private payloadSignature(payload: Record<string, Object>): string {
    const content = payload['input_message_content'] as Record<string, Object> | undefined;
    if (content === undefined || content === null) return '';
    const ct = content['@type'] as string;
    if (ct === 'inputMessageText') {
      const text = content['text'] as Record<string, Object> | undefined;
      const t = text ? (text['text'] as string) : '';
      return t.length > 0 ? 't:' + t : '';
    }
    if (ct === 'inputMessageSticker') {
      const st = content['sticker'] as Record<string, Object> | undefined;
      const file = st ? (st['sticker'] as Record<string, Object>) : undefined;
      const fid = file ? (file['id'] as number) : 0;
      return fid > 0 ? 'f:' + fid : '';
    }
    if (ct === 'inputMessageAnimation') {
      const an = content['animation'] as Record<string, Object> | undefined;
      const file = an ? (an['animation'] as Record<string, Object>) : undefined;
      const fid = file ? (file['id'] as number) : 0;
      return fid > 0 ? 'f:' + fid : '';
    }
    // F58 (R48 A46 #1): 本地媒体 — inputFileLocal 路径即稳定指纹 (TDLib 对本地发送文件
    // 恒保持 file.local.path = 输入路径, 送达消息 content 中同一 file DB 条目路径不变),
    // 使跨进程媒体项也能按回执一一对应收敛 (原仅"该会话恰 1 条本进程项"收敛);
    // 仅单媒体载荷签名 — 相册 (input_message_contents 复数) 无唯一指纹, 收敛留待延迟窗口
    if (ct === 'inputMessagePhoto' || ct === 'inputMessageVideo' || ct === 'inputMessageDocument'
      || ct === 'inputMessageAudio' || ct === 'inputMessageVoiceNote' || ct === 'inputMessageVideoNote') {
      const paths = this.payloadLocalPaths(payload);
      return paths.length === 1 ? 'm:' + paths[0] : '';
    }
    return '';
  }

  /** 去重键 (送达消息内容侧): messageText/messageSticker/messageAnimation (与 payloadSignature
   *  同构); F58 补本地媒体分支 (messagePhoto/Video/VideoNote/Document/Audio/VoiceNote → 'm:') */
  private contentSignature(content: Record<string, Object>): string {
    const ct = content['@type'] as string;
    if (ct === 'messageText') {
      const text = content['text'] as Record<string, Object> | undefined;
      const t = text ? (text['text'] as string) : '';
      return t.length > 0 ? 't:' + t : '';
    }
    if (ct === 'messageSticker') {
      const st = content['sticker'] as Record<string, Object> | undefined;
      const file = st ? (st['sticker'] as Record<string, Object>) : undefined;
      const fid = file ? (file['id'] as number) : 0;
      return fid > 0 ? 'f:' + fid : '';
    }
    if (ct === 'messageAnimation') {
      const an = content['animation'] as Record<string, Object> | undefined;
      const file = an ? (an['animation'] as Record<string, Object>) : undefined;
      const fid = file ? (file['id'] as number) : 0;
      return fid > 0 ? 'f:' + fid : '';
    }
    // F58: 本地媒体送达侧指纹 — photo 取最大尺寸原图路径, 其余取主文件路径
    // (结构与 mapper/content 各 fill* 一致, 与 payloadSignature 'm:' 签名对应)
    const p = this.mediaLocalPathOf(content);
    return p.length > 0 ? 'm:' + p : '';
  }

  /** F58: 送达媒体内容的主文件本地路径 (媒体指纹提取, 与 payloadLocalPaths 同构 —
   *  载荷 inputFileLocal 路径 ↔ 送达 file.local.path 一一对应)。
   *  不判 is_downloading_completed (与 mapper fileToLocalPath 不同): 本地发送的文件
   *  TDLib 恒保留 local.path = 输入路径, 指纹只比对路径串, 不依赖下载态 */
  private mediaLocalPathOf(content: Record<string, Object>): string {
    const ct = content['@type'] as string;
    if (ct === 'messagePhoto') {
      const photo = content['photo'] as Record<string, Object> | undefined;
      const sizes = photo ? (photo['sizes'] as Object[]) : undefined;
      if (sizes === undefined || !Array.isArray(sizes)) return '';
      let best = '';
      let bestArea = -1;
      for (const s of sizes) {
        const rec = s as Record<string, Object>;
        const f = rec['photo'] as Record<string, Object> | undefined;
        if (f === undefined || f === null) continue;
        // 原图 = 面积最大尺寸 (与 mapper sizeFromSizes 同构); 本地发送的原图即输入文件
        const area = num(rec['width']) * num(rec['height']);
        const p = this.mediaFileLocalPath(f);
        if (p.length > 0 && area > bestArea) {
          best = p;
          bestArea = area;
        }
      }
      return best;
    }
    let file: Record<string, Object> | undefined = undefined;
    if (ct === 'messageVideo') {
      const v = content['video'] as Record<string, Object>;
      file = v ? (v['video'] as Record<string, Object>) : undefined;
    } else if (ct === 'messageVideoNote') {
      const vn = content['video_note'] as Record<string, Object>;
      file = vn ? (vn['video'] as Record<string, Object>) : undefined;
    } else if (ct === 'messageDocument') {
      const d = content['document'] as Record<string, Object>;
      file = d ? (d['document'] as Record<string, Object>) : undefined;
    } else if (ct === 'messageAudio') {
      const a = content['audio'] as Record<string, Object>;
      file = a ? (a['audio'] as Record<string, Object>) : undefined;
    } else if (ct === 'messageVoiceNote') {
      const vn2 = content['voice_note'] as Record<string, Object>;
      file = vn2 ? (vn2['voice'] as Record<string, Object>) : undefined;
    }
    return file === undefined || file === null ? '' : this.mediaFileLocalPath(file);
  }

  /** file 对象 → local.path (无下载态门槛, 见 mediaLocalPathOf 注释) */
  private mediaFileLocalPath(f: Record<string, Object>): string {
    const local = f['local'] as Record<string, Object> | undefined;
    return local ? (local['path'] as string) : '';
  }

  /** 送达收敛 — 把与真实消息对应的队列项出队 (防重启后重放重复发送)。
   *  文本/贴纸/GIF 按内容签名一一对应; 本地媒体按 inputFileLocal 路径签名一一对应
   *  (F58: 原仅"该会话恰 1 条本进程项"收敛 — 跨进程恢复项无法收敛, 重启后回放与
   *  TDLib difference 回执竞态可能重复发送); 相册 (复数路径无唯一指纹) 及无签名
   *  内容仍走"恰 1 条本进程项"兜底 */
  private resolveOutboxItem(chatId: number, content: Record<string, Object> | undefined): void {
    if (content === undefined || content === null) return;
    const outbox = PendingOutbox.getInstance();
    const items = outbox.getByAccount(TDLibService.getInstance().getActiveIndex())
      .filter((it: PendingOutboxItem): boolean => it.chatId === chatId);
    if (items.length === 0) return;
    let hit: PendingOutboxItem | undefined = undefined;
    const sig = this.contentSignature(content);
    if (sig.length > 0) {
      for (const it of items) {
        if (this.payloadSignature(it.payload as Record<string, Object>) === sig) {
          hit = it;
          break;
        }
      }
    } else if (items.length === 1 && this.sessionOutboxIds.has(items[0].id)) {
      hit = items[0];
    }
    if (hit === undefined) return;
    this.sessionOutboxIds.delete(hit.id);
    if (outbox.remove(hit.id)) {
      L.info('PendingOutbox 送达收敛出队(chat %{public}d): %{public}s', chatId, hit.id);
    }
  }

  /** 送达后移除同文本的 Sending 占位 (文本乐观占位收敛, 防"占位 Sending + 真实消息"双气泡) */
  /** 移除同签名 Sending 占位 (防"占位 + 真实消息"双气泡)。签名: 同会话 + 负 id 占位 +
   *  Sending 态 + (文本匹配 或 本地路径匹配)。R54 A5: 原实现空文本直接 return —
   *  无 caption 的媒体消息 (text='') 占位永不移除, 双气泡持续到发送回执
   *  (弱网可达分钟级); 改双签名后媒体走路径匹配 (占位/真实消息 mediaUrl 同源于
   *  file.local.path)。两签名均空 (无文本无媒体的占位) 才放弃。 */
  private removePendingPlaceholder(chatId: number, text: string, mediaUrl: string = ''): void {
    if (chatId !== this.dialogId) return;
    if (text.length === 0 && mediaUrl.length === 0) return;
    const idx = this.messages.findIndex((m: TGMessage): boolean =>
      m.id < 0 && m.isOutgoing && m.status === MessageStatus.Sending &&
      ((text.length > 0 && m.text === text) || (mediaUrl.length > 0 && m.mediaUrl === mediaUrl)));
    if (idx >= 0) {
      this.messages.splice(idx, 1);
      this.notify();
    }
  }

  /** 从 sendMessage/sendMessageAlbum 载荷提取本地媒体路径列表 (占位匹配用; 各 inputMessage*
   *  的 file 字段按 td_api.tl 核对: inputPhoto.photo / inputVideo.video / inputDocument.document /
   *  inputAudio.audio / inputVoiceNote.voice_note / inputVideoNote.video_note (tl:5782)) */
  private payloadLocalPaths(payload: Record<string, Object>): string[] {
    const out: string[] = [];
    const contents: Record<string, Object>[] = [];
    const single = payload['input_message_content'] as Record<string, Object> | undefined;
    const multi = payload['input_message_contents'] as Object[] | undefined;
    if (single !== undefined && single !== null) contents.push(single);
    if (multi !== undefined && Array.isArray(multi)) {
      for (const c of (multi as Object[])) {
        contents.push(c as Record<string, Object>);
      }
    }
    for (const content of contents) {
      const ct = content['@type'] as string;
      let file: Record<string, Object> | undefined = undefined;
      if (ct === 'inputMessagePhoto') {
        const ph = content['photo'] as Record<string, Object>;
        file = ph ? (ph['photo'] as Record<string, Object>) : undefined;
      } else if (ct === 'inputMessageVideo') {
        const vd = content['video'] as Record<string, Object>;
        file = vd ? (vd['video'] as Record<string, Object>) : undefined;
      } else if (ct === 'inputMessageDocument') {
        const dc = content['document'] as Record<string, Object>;
        file = dc ? (dc['document'] as Record<string, Object>) : undefined;
      } else if (ct === 'inputMessageAudio') {
        const ad = content['audio'] as Record<string, Object>;
        file = ad ? (ad['audio'] as Record<string, Object>) : undefined;
      } else if (ct === 'inputMessageVoiceNote') {
        const vn = content['voice_note'] as Record<string, Object>;
        file = vn ? (vn['voice_note'] as Record<string, Object>) : undefined;
      } else if (ct === 'inputMessageVideoNote') {
        const vn2 = content['video_note'] as Record<string, Object>;
        file = vn2 ? (vn2['video_note'] as Record<string, Object>) : undefined;
      }
      if (file === undefined || file === null) continue;
      const path = file['path'] as string;
      if (path.length > 0) out.push(path);
    }
    return out;
  }

  /** 回放成功后移除对应占位: 文本=同文本; 媒体/相册=占位 mediaUrl (本地路径) 与载荷路径匹配 */
  private removeReplayedPlaceholder(chatId: number, payload: Record<string, Object>): void {
    if (chatId !== this.dialogId) return;
    const before = this.messages.length;
    const content = payload['input_message_content'] as Record<string, Object> | undefined;
    if (content !== undefined && content !== null && (content['@type'] as string) === 'inputMessageText') {
      const text = content['text'] as Record<string, Object> | undefined;
      const t = text ? (text['text'] as string) : '';
      const idx = this.messages.findIndex((m: TGMessage): boolean =>
        m.id < 0 && m.isOutgoing && m.status === MessageStatus.Sending && m.text === t);
      if (idx >= 0) this.messages.splice(idx, 1);
    } else {
      const paths = this.payloadLocalPaths(payload);
      if (paths.length === 0) return;
      this.messages = this.messages.filter((m: TGMessage): boolean =>
        !(m.id < 0 && m.isOutgoing && m.status === MessageStatus.Sending && paths.indexOf(m.mediaUrl) >= 0));
    }
    if (this.messages.length !== before) this.notify();
  }

  /** 回放载荷预处理: 浅拷贝 + 定时消息过期 (send_date 已过, 回放会 400 SCHEDULE_DATE_INVALID)
   *  剥离 scheduling_state 改即时发送; 失败返回 null (载荷损坏) */
  private prepareReplayPayload(payload: Record<string, Object | null>): Record<string, Object | null> | null {
    try {
      const p: Record<string, Object | null> = {};
      Object.keys(payload).forEach((k: string) => {
        p[k] = payload[k];
      });
      const opts = p['options'] as Record<string, Object | null> | undefined;
      if (opts !== undefined && opts !== null) {
        const sched = opts['scheduling_state'] as Record<string, Object | null> | undefined;
        if (sched !== undefined && sched !== null) {
          const sd = sched['send_date'] as number;
          if (sd > 0 && sd <= Math.floor(Date.now() / 1000)) {
            opts['scheduling_state'] = null;   // 剥离后 TDLib 按即时消息发送
            L.info('PendingOutbox 定时消息已过期改即时发送: send_date=%{public}d', sd);
          }
        }
      }
      return p;
    } catch (e) {
      return null;
    }
  }

  /** 连接 ready 回放入口 (reconnectCb 调用; 防重入) */
  private replayPendingOutbox(): void {
    if (this.outboxReplaying) return;
    this.doReplayOutbox().catch(() => {
      this.outboxReplaying = false;
    });
  }

  /** 回放执行体: 顺序回放 (逐个 await) 防 TDLib 请求队列拥塞; 单条失败不中断后续 */
  private async doReplayOutbox(): Promise<void> {
    this.outboxReplaying = true;
    try {
      const outbox = PendingOutbox.getInstance();
      const accountIndex = TDLibService.getInstance().getActiveIndex();
      const items = outbox.getByAccount(accountIndex);
      if (items.length === 0) return;
      L.info('PendingOutbox 开始回放(acct %{public}d): %{public}d 条',
        accountIndex, items.length);
      // F58 (R48 A46 #1): 跨进程媒体项首轮收敛等待 — 每轮至多延迟一次 (窗口对全轮
      // 条目共享; 等待期间到达的回执经 resolveOutboxItem 收敛出队, 见下方实时队列守卫)
      let roundDelayed = false;
      for (const item of items) {
        if (item.attempts >= OUTBOX_MAX_REPLAY_ATTEMPTS) continue;
        // 本进程入队项: TDLib 内部请求仍存活 (约 60s 重试窗口) → 宽限期内跳过防重复发送,
        // 由 update 事件收敛 (送达/失败); 超过宽限视为请求已死 (或对非活跃账号事件不可见) 转回放
        if (this.sessionOutboxIds.has(item.id) && Date.now() - item.createdAt < SESSION_OUTBOX_GRACE_MS) continue;
        // F58: 跨进程媒体项 (本进程未入队、从未失败、未享受过等待) 首轮回放前等收敛窗口:
        // 重启后 TDLib difference/update 流回执可能晚于 ready 沿到达, 立即重放会与回执竞态
        // 重复发送; 延迟一轮让 updateNewMessage/updateMessageSendSucceeded 先收敛出队。
        // 文本/贴纸/GIF 已有签名收敛 (回执先于 ready 沿处理) 且首轮延迟收益为零 → 不延迟
        if (item.attempts === 0 && !this.sessionOutboxIds.has(item.id) && !this.outboxDelayGrantedIds.has(item.id)
          && this.payloadLocalPaths(item.payload as Record<string, Object>).length > 0) {
          if (!roundDelayed) {
            roundDelayed = true;
            L.info('PendingOutbox 跨进程媒体项等待收敛: %{public}d ms', CROSS_PROCESS_REPLAY_DELAY_MS);
            await new Promise<void>((resolve) => setTimeout(resolve, CROSS_PROCESS_REPLAY_DELAY_MS));
          }
          this.outboxDelayGrantedIds.add(item.id);
        }
        // F58: 等待窗口/前序条目 await 期间条目可能已被回执收敛出队 (items 为轮开始
        // 快照副本) → 以实时队列为准, 已出队条目跳过, 防快照陈旧导致重复回放
        if (!outbox.getByAccount(accountIndex).some((it: PendingOutboxItem): boolean => it.id === item.id)) continue;
        const payload = this.prepareReplayPayload(item.payload);
        if (payload === null) {
          outbox.markFailed(item.id, '载荷损坏');
          continue;
        }
        try {
          // R49 F63: 按条目方法名回放 (sendMessageAlbum 相册载荷 input_message_contents 复数,
          // 必须调 sendMessageAlbum, sendMessage 会 400 — R48 B01 修复; 旧 v1 存档无 method
          // 条目已在 PendingOutbox 加载时按载荷形态推断补齐)
          await TDLibService.getInstance().send(item.method, payload);
          this.sessionOutboxIds.delete(item.id);
          if (outbox.remove(item.id)) {
            L.info('PendingOutbox 回放成功出队(chat %{public}d): %{public}s',
              item.chatId, item.id);
          }
          // 回放送达后清占位 (真实消息随后经 updateNewMessage 入列)
          this.removeReplayedPlaceholder(item.chatId, payload as Record<string, Object>);
        } catch (e) {
          const msg = e instanceof Error ? e.message : JSON.stringify(e);
          outbox.markFailed(item.id, msg);
          L.warn('PendingOutbox 回放失败(chat %{public}d): %{public}s, attempts=%{public}d',
            item.chatId, item.id, item.attempts + 1);
        }
      }
    } finally {
      this.outboxReplaying = false;
    }
  }

  /** updateMessageSendFailed 收敛 — 本进程入队项对应请求已被 TDLib 放弃 (内部重试耗尽),
   *  转可回放: 从 sessionOutboxIds 摘除, 连接就绪则立即重放。返回是否命中 (命中时调用方
   *  应移除失败气泡, 避免"红色失败 + 重试中临时消息"双泡) */
  private replayFailedOutboxItem(chatId: number, content: Record<string, Object> | undefined): boolean {
    if (content === undefined || content === null) return false;
    const outbox = PendingOutbox.getInstance();
    const items = outbox.getByAccount(TDLibService.getInstance().getActiveIndex())
      .filter((it: PendingOutboxItem): boolean => it.chatId === chatId);
    if (items.length === 0) return false;
    let hit: PendingOutboxItem | undefined = undefined;
    const sig = this.contentSignature(content);
    if (sig.length > 0) {
      for (const it of items) {
        if (this.payloadSignature(it.payload as Record<string, Object>) === sig) {
          hit = it;
          break;
        }
      }
    } else if (items.length === 1 && this.sessionOutboxIds.has(items[0].id)) {
      hit = items[0];
    }
    if (hit === undefined) return false;
    // 转可回放: 摘除会话内标记, 使 ready 回放 (或下方立即重放) 能处理它
    this.sessionOutboxIds.delete(hit.id);
    // F58: 失败回执是决定性结论 (原始请求已死, 无需首轮收敛等待) → 登记免延迟,
    // 媒体项命中此路径时立即重放而非再等 CROSS_PROCESS_REPLAY_DELAY_MS
    this.outboxDelayGrantedIds.add(hit.id);
    if (TDLibService.getInstance().getConnectionState() === 'ready') {
      this.replayPendingOutbox();
    }
    return true;
  }

  /** 上报已读网络调用 (PC_21 B2 线程级已读)。
   *  话题内 (topicId>0) 带 source=messageSourceForumTopicHistory (tl:3186),
   *  TDLib 据此只推进本线程读指针 (MessagesManager::view_messages 按 source 判定 need_read),
   *  不再把整个论坛标已读; 走 viewMessages 封装的 source 参数 (R56 C6 收敛)。
   *  非话题 (topicId=0) 走默认 source, 行为不变。
   *  R54 F1: 失败回退已读游标 — 原失败静默且游标已提前推进 (scheduleMarkRead 在发送前
   *  推进), 该批已读回执永久丢失直至下一条新消息 (P3)。回退条件: 游标仍指向本批最大 id
   *  (未被更新的成功批次推进) — 回退到 maxId-1 使下一轮 markRead/markReadVisible 重扫重报;
   *  已成功的更早/更新批次进度保留 (幂等, 多回退无害)。 */
  private sendViewMessages(chatId: number, messageIds: number[], topicId: number): void {
    const maxId: number = messageIds.length > 0 ? messageIds[messageIds.length - 1] : 0;
    const onFail = (): void => {
      if (maxId > 0 && this.markReadCursor === maxId) {
        this.markReadCursor = maxId - 1;
      }
    };
    if (topicId > 0) {
      TDLibService.getInstance().viewMessages(chatId, messageIds, false,
        'messageSourceForumTopicHistory').catch(() => {
        // 已读上报失败: 回退游标 (下一轮触发重扫重报, 不永久丢失)
        onFail();
      });
    } else {
      TDLibService.getInstance().viewMessages(chatId, messageIds).catch(() => {
        onFail();
      });
    }
  }

  /** 已读上报调度 (markRead/markReadVisible 共用): 推进游标 → 400ms 防抖发送
   *  (忙群 1.5s 饥饿上限立即发); 失败回退游标由 sendViewMessages 内部处理 (R54 F1)。
   *  幂等: 连续调用以最大 id 合并为一次 TDLib 往返。 */
  private scheduleMarkRead(maxUnread: number): void {
    if (maxUnread <= 0) return;
    // 推进游标到本次扫描覆盖的最大 id (上报幂等, 提前推进安全; 失败回退见 sendViewMessages)
    this.markReadCursor = Math.max(this.markReadCursor, maxUnread);
    // 待发快照 (reset/dispose flush 用); chatId/topicId 捕获快照 — 定时器回调不读
    // 当前值 (防调度期间切会话/话题后误报)
    const chatId = this.dialogId;
    const topicId = this.currentTopicId;
    this.markReadPendingChatId = chatId;
    this.markReadPendingId = maxUnread;
    this.markReadPendingTopicId = topicId;
    const now = Date.now();
    if (this.markReadTimer !== 0) {
      clearTimeout(this.markReadTimer);
      this.markReadTimer = 0;
      // 忙群饥饿上限 —— 距首次触发超 1.5s 立即发送 (原防抖被连续复位永不上报, 未读徽标不清)
      if (now - this.markReadFirstAt >= 1500) {
        const ids: number[] = [maxUnread];
        this.markReadPendingChatId = 0;
        this.markReadPendingId = 0;
        this.markReadPendingTopicId = 0;
        this.markReadFirstAt = 0;
        this.sendViewMessages(chatId, ids, topicId);
        return;
      }
    } else {
      this.markReadFirstAt = now;
    }
    // 防抖: 重置定时器, 400ms 内连续调用只发最后一次 (id 最大的那次, 幂等)
    const ids: number[] = [maxUnread];
    this.markReadTimer = setTimeout((): void => {
      this.markReadTimer = 0;
      this.markReadFirstAt = 0;
      this.markReadPendingChatId = 0;
      this.markReadPendingId = 0;
      this.markReadPendingTopicId = 0;
      this.sendViewMessages(chatId, ids, topicId);
    }, 400) as number;
  }

  /** R54 F2: 滚动翻历史已读 (滚出底部时按可见窗口最大消息 id 上报, 对齐 tdesktop 可见即读
   *  语义; 原实现仅打开会话/新消息时上报 — 上翻阅读过的消息在他端仍显示未读)。
   *  幂等: id ≤ markReadCursor 直接跳过; 走 scheduleMarkRead 既有 400ms 防抖链
   *  (滚动高频触发合并为一次上报); 可见窗口覆盖的 id 区间即用户实际阅读范围,
   *  viewMessages 按最大 id 推进读指针, 与 markRead 语义一致。 */
  markReadVisible(maxVisibleId: number): void {
    if (maxVisibleId <= this.markReadCursor) return;
    this.scheduleMarkRead(maxVisibleId);
  }

  /** 上报已读 (打开会话/收到新消息时)。
   *  网络调用 400ms 防抖 —— 取最大未读 id 上报 (幂等), 批量新消息合并成一次 TDLib 往返。 */
  markRead(): void {
    const dlg = Dialogs.getInstance().getById(this.dialogId);
    if (!dlg) return;
    // 线程级已读 (PC_21 B2): 话题视图只统计本线程消息 (tl:3186 messageSourceForumTopicHistory),
    // 防"话题内阅读把整个论坛标已读"; 非话题 (currentTopicId=0) 行为不变
    const topicId = this.currentTopicId;
    // 已读游标加速: 话题切换后旧游标失效 (不同话题消息 id 无可比性), 归零重扫;
    // 同话题下从上次已读位置起扫, 防每次 markRead 全表 O(n) 重扫 (大群常驻仅扫增量窗口)
    if (topicId !== this.markReadTopicId) {
      this.markReadCursor = 0;
      this.markReadTopicId = topicId;
    }
    // R-2 回归修复: readInboxMaxId 是会话级指针 (随 General 话题上报推进), 话题模式下
    // 用它抬游标会把安静话题 (末条 id ≤ 该值) 的整体扫描短路 → 线程已读指针独立于会话指针
    if (topicId <= 0 && dlg.readInboxMaxId > this.markReadCursor) {
      this.markReadCursor = dlg.readInboxMaxId;
    }
    // 二分定位首个 m.id > markReadCursor 的下标 (列表恒按 id 升序, 与 appendIncoming 同范式)
    let lo = 0;
    let hi = this.messages.length;
    while (lo < hi) {
      const mid = (lo + hi) >> 1;
      // B-P0: 负 id 占位段在末尾, 恒视为已读区 (本地待确认消息不参与已读上报),
      // 二分跳过负 id 段防 lo 越过正 id 段致漏扫未读
      if (this.messages[mid].id < 0 || this.messages[mid].id <= this.markReadCursor) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    // 已读语义: 上报最大未读入站消息 id 即可 (Telegram 读到该 id 为止),
    // 避免收集全部消息数组 (每次新消息都触发)
    let maxUnread = 0;
    for (let i = lo; i < this.messages.length; i++) {
      const m = this.messages[i];
      // R-2 回归修复: readInboxMaxId 门槛仅会话模式生效 (话题模式线程指针独立, 见上)
      // P1 修复 (06-data-history.md:102): 服务消息 (serviceAction 非空, 含本地撤回提示)
      // 不参与已读上报 — 撤回提示 id 现取被删消息正 id, 不排除会被当未读推读指针
      if (!m.isOutgoing && m.serviceAction.length === 0
        && (topicId <= 0 || m.messageThreadId === topicId)
        && (topicId > 0 || m.id > dlg.readInboxMaxId) && m.id > maxUnread) {
        maxUnread = m.id;
      }
    }
    // R54 F1/F2: 游标推进 + 防抖调度抽出 scheduleMarkRead (与 markReadVisible 共用;
    // 失败回退游标见 sendViewMessages, 不再静默丢失已读回执)
    this.scheduleMarkRead(maxUnread);
  }

  /** 追加收到的消息 (updateNewMessage / 发送结果) */
  appendIncoming(msg: TGMessage): void {
    // 新消息入列后尾部窗口又可能出现可继续加载的更新消息, 重置 noMoreNewer 允许下次下滑重试
    this.noMoreNewer = false;
    const idx = this.messages.findIndex((m: TGMessage): boolean => m.id === msg.id);
    if (idx >= 0) {
      this.messages[idx] = msg;
    } else {
      // 二分定位插入点替代全列表 sort (列表恒按 id 升序; 新消息高频尾插场景 O(log n))
      let lo = 0;
      let hi = this.messages.length;
      while (lo < hi) {
        const mid = (lo + hi) >> 1;
        // B-P0/回归2: 段序比较 — 负 id 占位段恒末尾, 正 id 插其前/负 id 插段内
        if (msgBefore(this.messages[mid], msg.id)) {
          lo = mid + 1;
        } else {
          hi = mid;
        }
      }
      this.messages.splice(lo, 0, msg);
    }
    this.replyResolver.resolveFor(msg);
    this.notify();
  }

  private replaceMessage(tmpId: number, real: TGMessage): void {
    const idx = this.messages.findIndex((m: TGMessage): boolean => m.id === tmpId);
    // B-P0-3 竞态去重: updateNewMessage 可能已先于 sendMessage 响应到达并 appendIncoming(real)
    // (真实 id 已在列表) → 此时只删占位, 不重插, 防同 id 双条
    const dupIdx = this.messages.findIndex((m: TGMessage): boolean => m.id === real.id);
    if (dupIdx >= 0) {
      if (idx >= 0) {
        this.messages.splice(idx, 1);
      }
      // 以新回执为准 (可能带已读/编辑更新)
      this.messages[dupIdx] = real;
      this.replyResolver.resolveFor(real);
      this.notify();
      return;
    }
    // 保留乐观消息已渲染的引用块 (服务器回执未带回时不闪掉)
    if (idx >= 0 && real.replyInfo === undefined && this.messages[idx].replyInfo !== undefined) {
      real.replyInfo = this.messages[idx].replyInfo;
    }
    if (idx >= 0) {
      // B-P0-2: 占位在末尾负 id 段, 替换为真实消息 (正 id) 后原地不动会破坏
      // "正 id 升序 + 负 id 恒末尾" 不变式 (负 id 段出现正 id → 二分/已读扫描错位) →
      // 先摘除再按段序比较定位重插
      this.messages.splice(idx, 1);
      let lo = 0;
      let hi = this.messages.length;
      while (lo < hi) {
        const mid = (lo + hi) >> 1;
        if (msgBefore(this.messages[mid], real.id)) {
          lo = mid + 1;
        } else {
          hi = mid;
        }
      }
      this.messages.splice(lo, 0, real);
    } else {
      // 二分定位插入点替代全列表 sort (列表恒按 id 升序; 与 appendIncoming 同范式)
      let lo = 0;
      let hi = this.messages.length;
      while (lo < hi) {
        const mid = (lo + hi) >> 1;
        // B-P0/回归2: 段序比较 — 负 id 占位段恒末尾
        if (msgBefore(this.messages[mid], real.id)) {
          lo = mid + 1;
        } else {
          hi = mid;
        }
      }
      this.messages.splice(lo, 0, real);
    }
    this.replyResolver.resolveFor(real);
    this.notify();
  }


  /** 公开入口: 异步解析用户名 (本地缓存命中即同步回调), 供 UI 组件 (如 MessageRow) 使用
   *  (实现拆出 → HistoryReply.ets HistoryReplyResolver) */
  getUserName(fromId: number, cb: (name: string) => void): void {
    this.replyResolver.getUserName(fromId, cb);
  }

  /** 同步取发送者名 (仅缓存命中非空; R49 F92 B06-01 通知发送者前缀消费, miss 回落纯文本) */
  getCachedUserName(fromId: number): string {
    return this.replyResolver.getCachedUserName(fromId);
  }

  /** 本地乐观占位消息 (id 为负, 发送成功后替换)。
   *  threadId: 论坛话题线程 id (话题内发送时透传 currentTopicId, 占位才不被 getMessages() 过滤; 0=无)。
   *  P3 修复 (R53 001, 10-model-models.md:89): 复用 createDefaultMessage 工厂 — 原内联
   *  55 字段字面量与工厂构成第二份完整样板, 字段集需人工对齐 (R52 收敛建议执行);
   *  覆盖仅三字段: id (负占位)/messageThreadId (话题线程)/status (Sending), 其余与旧
   *  字面量逐字段核对一致 (mediaType 0 === MessageType.Text; 工厂多 attachPrev/attachNext,
   *  由 fanout rebuildAttachFlags 全量重算, 无行为差异) */
  private makeLocalMessage(dlg: TGDialog, text: string, threadId: number = 0): TGMessage {
    const tmp = createDefaultMessage(dlg.id, text, true);
    tmp.id = -Math.floor(Math.random() * 1000000) - 1;
    tmp.messageThreadId = threadId;
    tmp.status = MessageStatus.Sending;
    return tmp;
  }

  /** 订阅 TDLib 实时更新 (R61: 持久订阅 — subscribed 防重复注册, dispose 不退订)。
   *  回调存为实例字段保证引用稳定; TDLibService 的 onUpdate/onReconnected/
   *  onConnectionState 只分发活跃账号事件 (routeEvent 活跃判断), 本单例订阅跨账号
   *  恒有效, 切号后新账号事件经同订阅自动到达并通知 (详见 dispose 注释)。 */
  private subscribeUpdates(): void {
    if (this.subscribed) return;
    this.subscribed = true;
    this.updateCb = (update: Record<string, Object>): void => {
      this.handleUpdate(update);
    };
    TDLibService.getInstance().onUpdate(this.updateCb);
    // 断线恢复: 错误页重拉 + 已读重报 + 中断的媒体补下载
    this.reconnectCb = (): void => {
      // 46-2 (R10): 连接恢复 → 回放待发队列 (跨进程恢复项; 本进程项在宽限期内由
      // TDLib 自身队列重发, update 事件收敛, 见 replayPendingOutbox 注释)
      this.replayPendingOutbox();
      // chat_id 可为负 (群组/频道), 判空用 === 0
      if (this.dialogId === 0) return;
      if (this.lastError.length > 0 || this.messages.length === 0) {
        // 回归8 P2-3: 话题模式重连自愈保留话题上下文 — 原无条件 loadFirstPage
        // (全量首页) 会覆盖话题视图且 getMessages 过滤后近乎空白, 同时 hasMessages=true
        // 阻断空态重开; 改为按当前话题走对应首载
        if (this.currentTopicId > 0) {
          this.loadTopicFirstPage(this.dialogId, this.currentTopicId);
        } else {
          this.loadFirstPage(this.dialogId);
        }
      } else {
        this.markRead();
        this.autoDownloadMedia();
      }
    };
    TDLibService.getInstance().onReconnected(this.reconnectCb);
    // R23: 连接状态订阅 — 连接未就绪时首屏 getChatHistory 返回空, 恢复 ready 后自动重载空会话
    TDLibService.getInstance().onConnectionState(this.connCb);
  }

  /** 连接就绪自动重载 (R23): 连接恢复后当前会话仍为空 (首屏空结果) 时重新 open。
   *  onConnectionState 订阅时立即回调当前状态 → 冷启动连接已就绪但首屏空同样自愈。
   *  回归8 P2-3: 话题模式走话题首载 (保留话题上下文, 防全量首页覆盖+过滤空白) */
  private connCb: (state: string) => void = (state: string) => {
    if (state === 'ready' && this.dialogId !== 0 && this.messages.length === 0
      && this.lastError.length === 0 && !this.loading) {
      if (this.currentTopicId > 0) {
        this.loadTopicFirstPage(this.dialogId, this.currentTopicId);
      } else {
        this.open(this.dialogId).catch(() => {});
      }
    }
  };

  /** 清状态 (账号切换/登出时调用)。
   *  R61 (设计文档 §5.5): 订阅改持久 — 同 Dialogs.dispose 语义: TDLibService 的
   *  onUpdate/onReconnected/onConnectionState 只分发活跃账号事件 (routeEvent 活跃判断),
   *  数据层单例订阅跨账号恒有效, 不再退订; listeners/composeListeners/actionBarListeners
   *  保留 (UI 组件自管配对, 全库已验证: Composer/HistoryPanel 均 aboutToAppear 注册 +
   *  aboutToDisappear/切号重注册配对; Set 去重, 重复 add 无害)。
   *  旧"dispose 清监听 + UI 侧散落重注册"链是"切号后冻结"的脆弱点, 已消除。
   *  AccountManager.switchTo / Session.logout 仍调本方法 (语义=清状态, 不退订)。 */
  dispose(): void {
    this.flushMarkRead();   // 账号切换/登出前补发未落地已读
    this.reset();
    // R61: 监听集合保留 (UI 持久订阅) — 旧实现退订 + listeners/composeListeners/
    // actionBarListeners 全清已移除; 切号后新账号事件经同订阅自动到达并通知
    this.composeState = { mode: 0, targetId: 0, targetText: '', targetName: '', quoteMode: false, quoteText: '' };
  }

  /** 按消息 id 定位下标 (P2, 06-data-history.md:105): 列表按 id 升序, 二分 O(log n) 替代
   *  findIndex O(n) — 互动/已读/编辑等高频 update 每事件全表扫描的瓶颈点。
   *  容错: 负 id (本地占位/撤回提示) 恒视为目标之前收紧上界 hi=mid, 防推偏 lo 越界;
   *  未命中回退线性 findIndex (极端窗口内列表非严格单调时二分结果不可靠, 兜底保正确)。
   *  @returns 下标或 -1 (不在列表) */
  private findMsgIndex(msgId: number): number {
    let lo = 0;
    let hi = this.messages.length;
    while (lo < hi) {
      const mid = (lo + hi) >> 1;
      const id = this.messages[mid].id;
      if (id < 0) {
        hi = mid;
      } else if (id < msgId) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    if (lo < this.messages.length && this.messages[lo].id === msgId) return lo;
    return this.messages.findIndex((m: TGMessage): boolean => m.id === msgId);
  }

  /** P1 修复 (R53 001, 05-data-history.md:105): 加载路径完成后按会话 readOutboxMaxId
   *  标注窗口内已读状态。背景: updateChatReadOutbox 是增量扫描 (cursor, readMax] 区间,
   *  首屏/翻页/跳转新入列的消息 id ≤ 已推进 cursor 时永远不会被扫描到 — 打开会话 →
   *  切走 → 切回 → 列表重载后自己的消息恒显示单勾 (Sent), 直至下一次对方已读事件。
   *  对标 tdesktop: 打开会话即按 dialog.read_outbox_max_id 直接标注本地历史
   *  (history.cpp readOutboxMaxId 语义)。幂等: 仅置位不触发网络, 可重复调用;
   *  status=Sent → Read 由气泡渲染消费 (MessageBubble isRead/status===Read 判定)。
   *  游标收敛: 窗口内 ≤ readMax 的 outgoing 全部标注后, readOutboxCursor 推进到
   *  min(readMax, 窗口内最大 outgoing id) 且不回退 (max 防事件流已推进更高位点),
   *  保留增量语义防后续 updateChatReadOutbox 重复扫描; 窗口内无 outgoing 时不动。 */
  private applyReadOutboxState(): void {
    const dlg = Dialogs.getInstance().getById(this.dialogId);
    if (dlg === undefined || dlg.readOutboxMaxId <= 0) return;
    const readMax = dlg.readOutboxMaxId;
    let changed = false;
    let maxOutgoing = 0;
    for (let i = 0; i < this.messages.length; i++) {
      const m = this.messages[i];
      if (m.isOutgoing && m.id > 0) {
        if (m.id <= readMax && m.status === MessageStatus.Sent) {
          m.status = MessageStatus.Read;
          m.isRead = true;
          changed = true;
        }
        if (m.id > maxOutgoing) maxOutgoing = m.id;
      }
    }
    if (!changed) return;
    const adv = Math.min(readMax, maxOutgoing);
    if (adv > this.readOutboxCursor) this.readOutboxCursor = adv;
  }

  /** P2 修复 (R53 001, 05-data-history.md:111): forceReply 占位兜底拉取 — 目标消息
   *  不在已加载列表 (未加载/头部裁剪) 时经 TDLibService.getMessage (tl:1625) 拉取,
   *  解析 reply_markup 刷新占位; 失败/非 forceReply 静默 (占位保持当前值, 由后续
   *  updateChatReplyMarkup 事件或重开会话重驱动)。竞态守卫: 拉取完成时已切会话 → 丢弃
   *  (防旧会话占位串入新会话) */
  private fetchForceReplyPlaceholder(chatId: number, markupMsgId: number): void {
    TDLibService.getInstance().getMessage(chatId, markupMsgId).then((raw: Record<string, Object>) => {
      if (this.dialogId !== chatId) return;   // 拉取期间切会话 → 丢弃
      const tg = tdMessageToTGMessage(raw, chatId);
      const rm = tg.replyMarkup;
      let ph = '';
      if (rm !== undefined && rm.kind === 'forceReply' && rm.placeholder !== undefined) {
        ph = rm.placeholder;
      }
      if (ph !== this.forceReplyPlaceholder) {
        this.forceReplyPlaceholder = ph;
        this.notify();
      }
    }).catch(() => {
      // 拉取失败静默: 占位保持当前值, 键盘已移除场景由本事件重驱动清空
    });
  }

  /** 新消息系统通知 + 触觉反馈 (自 updateNewMessage 非当前会话分支提取, P2 修复
   *  48-eventbus-store.md:115: 话题视图下其他话题的新消息同样通知 — tdesktop 语义)。
   *  判定链与提取前逐字一致: 静音会话 @提及放行 (containsMention) / 消息级 ttl 脱敏 /
   *  群组频道发送者前缀, 详见分支内注释; 会话级脱敏在 Notifier 内部 (chatTypeSecret) */
  private notifyIncomingMessage(tgMsg: TGMessage, chatId: number): void {
    if (tgMsg.isOutgoing) return;
    const dlg = Dialogs.getInstance().getById(chatId);
    const title = dlg ? dlg.title : 'TGOH';
    const text = tgMsg.text.length > 0 ? tgMsg.text
      : (tgMsg.mediaCaption.length > 0 ? rs('placeholder_image', '[图]') + ' ' + tgMsg.mediaCaption
        : (tgMsg.mediaFileName.length > 0 ? rs('placeholder_file', '[文件]') + ' ' + tgMsg.mediaFileName
          : '[' + mediaTypeLabel(tgMsg.mediaType) + ']'));
    // 按会话类型映射通知域 (私聊/群组/频道)
    let scope = 'private';
    if (dlg !== undefined) {
      scope = dlg.isChannel ? 'channel' : (dlg.isGroup ? 'group' : 'private');
    }
    // B06-01 (R49 F92): 群组/频道通知正文前缀 "发送者名: " — 安卓对照
    // NotificationMessageGroupText "%1$s @ %2$s: %3$s" (A25 P3-25-2 登记)。规则:
    // · 仅群组/频道域拼前缀 (私聊标题即发送者, 加前缀冗余; 服务消息 serviceAction 非空
    //   为系统文案无发送者语义, 不拼);
    // · 发送者为会话自身 (频道帖子/关联群转发, fromId===chatId) 不拼 (标题已含会话名);
    // · 缓存命中才拼, miss 回落纯文本 — 通知须即时, 不异步等 getUser
    //   (HistoryReply.getCachedUserName 同步命中; UI 显示名异步路径不受影响);
    // · 脱敏档位联动: CONTENT_OFF/仅名称档与密聊/appLocked 在 Notifier 内整段替换正文,
    //   前缀随之丢弃, 无需此处特判; 80 字截断含前缀 (与安卓同构)。
    let senderPrefix = '';
    if ((scope === 'group' || scope === 'channel') && tgMsg.serviceAction.length === 0
      && tgMsg.fromId !== 0 && tgMsg.fromId !== chatId) {
      const fromName = this.getCachedUserName(tgMsg.fromId);
      if (fromName.length > 0) {
        senderPrefix = fromName + ': ';
      }
    }
    // B06-02 (R49 F92): 静音会话 @提及放行 — PC/安卓静音会话内提及仍通知 (TDLib mention
    // 通知组独立于 mute)。信号源: message.contains_unread_mention (mapper → containsMention);
    // disable_mention_notifications 闸门在 Notifier 侧消费 (会话级显式覆盖 > 域级默认,
    // 见 Notifier.notifyChatMessage)。非提及消息 mention=false 行为与旧版完全一致。
    const mention = tgMsg.containsMention === true;
    // 22-5 (R11): 消息级逐条自毁 (self_destruct) 消息通知不携带正文 —
    // Notifier 内部已按 chatTypeSecret 会话自查脱敏, 此处补消息级 ttl>0 判定
    // (mapper/Media.ets:1465 self_destruct_in→ttl; 锁屏/横幅两态由 Notifier 同源文本保证)
    Notifier.getInstance().notifyChatMessage(title, senderPrefix + text, chatId, dlg ? dlg.isMuted : false, scope, tgMsg.id, tgMsg.serviceAction, tgMsg.ttl > 0, mention);
    // 收到新消息触觉反馈 (仅非静音会话)
    if (!(dlg ? dlg.isMuted : false)) {
      Haptics.getInstance().medium();
    }
  }

  private handleUpdate(update: Record<string, Object>): void {
    const t = update['@type'] as string;
    if (t === 'updateNewMessage') {
      const msg = update['message'] as Record<string, Object> | undefined;
      if (!msg) return;
      // 定时消息过滤 (R2-1 impl-05): scheduling_state 非 null 的消息不进普通历史 —
      // TDLib 发送定时消息后必发 updateNewMessage (MessagesManager.cpp send_message),
      // 消息 id 属定时段 (2^62+), 不入列否则被 appendIncoming 二分插入主聊天底部造成
      // "定时消息泄漏"; 同时避免非当前会话分支为定时消息弹系统通知。
      // 踩坑: 判定须显式排除 undefined/null 双态 (TDLib JSON null 字段输出形式不固定),
      // 与 sendScheduled 回执判定 (History.ets:990-991) 同范式; 到点发送后 TDLib 会以
      // scheduling_state=null 的 updateNewMessage 重发, 届时正常入列。
      const schedState = msg['scheduling_state'];
      if (schedState !== undefined && schedState !== null) return;
      const chatId = msg['chat_id'] as number;
      const tgMsg = tdMessageToTGMessage(msg, chatId);
      // 域24: mapper 未落地 messageTopicSavedMessages → 数据层回填子区归属
      // (收藏夹会话新消息同样可能带 topic_id, 子区视图过滤依赖此字段)
      this.enrichSavedTopicId(msg, tgMsg);
      // 46-2 (R10): 自己发送的消息以真实 id 送达 → 收敛 outbox 队列项 (防重启后重放重复发送)。
      // 对非当前会话同样生效 (会话不在前台时送达的消息不能被跳过, 否则队列项滞留 → 重启重复发送);
      // 负 id (TDLib 临时消息, 请求仍在途) 不收敛
      if (tgMsg.isOutgoing && tgMsg.id > 0) {
        const content = msg['content'] as Record<string, Object> | undefined;
        this.resolveOutboxItem(chatId, content);
      }
      if (chatId !== this.dialogId) {
        // 非当前会话的新消息 → 系统通知 (标题=会话名, 文本=消息; 逻辑见 notifyIncomingMessage)
        this.notifyIncomingMessage(tgMsg, chatId);
        return;
      }
      // 论坛话题模式: 其他话题的新消息不入本话题列表 (与 getMessages 过滤语义对齐 —
      // 选中话题时仅 messageThreadId===currentTopicId 可见, 见 getMessages)。
      // 真实消息由服务端留存, 切话题时 setCurrentTopic 整窗重载后可见; 不入列也不触发本话题
      // markRead, 但补发系统通知 (P2, 48-eventbus-store.md:115: tdesktop 话题视图收到其他
      // 话题新消息仍会通知; 静音/提及/ttl 判定在 notifyIncomingMessage 内, 与旧语义一致)
      if (this.currentTopicId > 0 && tgMsg.messageThreadId !== this.currentTopicId) {
        this.notifyIncomingMessage(tgMsg, chatId);
        return;
      }
      // 收藏夹子区模式 (域24): 其他子区的新消息不入当前子区列表 (与 getMessages 过滤语义
      // 对齐; 收藏夹"全部"视图 currentSavedTopicId=0 恒放行 — 全部=混流各子区)
      if (this.currentSavedTopicId > 0 && tgMsg.savedMessagesTopicId !== this.currentSavedTopicId) {
        return;
      }
      this.appendIncoming(tgMsg);
      if (tgMsg.isOutgoing && tgMsg.id > 0) {
        // 46-2 (R10): 送达后移除同签名 Sending 占位 (防"占位 + 真实消息"双气泡);
        // R54 A5: 双签名 (文本/本地路径), 覆盖无 caption 媒体
        this.removePendingPlaceholder(chatId, tgMsg.text, tgMsg.mediaUrl);
      }
      if (!tgMsg.isOutgoing) {
        // R56 B-02: 入站新消息已读视口门控 — 视口在底部 (看最新) 立即标读;
        // 上翻历史 (viewportAtBottom=false) 挂起待滚回底部补报 (tdesktop 可见才读语义,
        // 防"上翻阅读过的消息在他端仍显示未读" — 与 markReadVisible 滚动上报互补)
        if (this.viewportAtBottom) {
          this.markRead();
        } else {
          this.pendingReadOnReturn = true;
        }
      }
    } else if (t === 'updateSavedMessagesTopic') {
      // 域24: 子区增/改 (tl:36927; loadSavedMessagesTopics 结果也经此通道下发)。
      // 仅当前收藏夹会话回灌 (isSavedChat 由 open→loadSavedTopicsIfSaved 置位),
      // 非收藏夹会话收到该更新 (异端账号/后台缓存) 不入列
      const topic = update['topic'] as Record<string, Object> | undefined;
      if (topic === undefined || topic === null || !this.isSavedChat) return;
      this.upsertSavedTopic(topic);
      this.notify();
    } else if (t === 'updateMessageEdited') {
      // 1.8.66 updateMessageEdited 仅 chat_id/message_id/edit_date/reply_markup (tl:10326), 无 message 对象
      const chatId = update['chat_id'] as number;
      if (chatId !== this.dialogId) return;
      const msgId = update['message_id'] as number;
      const idx = this.messages.findIndex((m: TGMessage): boolean => m.id === msgId);
      if (idx >= 0) {
        const tgMsg = this.messages[idx];
        // F07/R54: 编辑历史引擎不可达 (getMessageEditHistory 在 td_api.h 0 命中, 服务端已废弃),
        // 降级为本地快照 — refreshEdited 替换前存档编辑前文本 (补拉完成后 recordEditEnd 回填新文本);
        // R55 fix-35: 一并快照编辑前媒体 (mediaOf 无媒体消息返回 undefined, 纯文本消息事件不含 media 字段)
        EditHistoryStore.getInstance().recordEditStart(chatId, msgId, tgMsg.text, update['edit_date'] as number, EditHistoryStore.mediaOf(tgMsg));
        tgMsg.editDate = update['edit_date'] as number;
        tgMsg.isEdited = tgMsg.editDate > 0;
        // R54 B3: bot 编辑消息换键盘 — updateMessageEdited 携带 reply_markup (tl:10326),
        // 原分支丢弃 → 内联键盘/回复键盘残留旧版直至整窗重载。构造 {id, reply_markup}
        // 假消息走 mapper 全量解析 (与 updateMessageContent 分支同范式), 仅回填 replyMarkup
        // (空值 = 键盘移除; TDLib null 输出形式不固定, 显式排除 undefined/null 双态)
        const markupRaw = update['reply_markup'];
        if (markupRaw !== undefined && markupRaw !== null) {
          const fake: Record<string, Object> = { 'id': msgId, 'reply_markup': markupRaw as Object };
          const parsed = tdMessageToTGMessage(fake, chatId);
          tgMsg.replyMarkup = parsed.replyMarkup;
        }
        this.notify();
        // 补拉完整消息替换本地 (仅标记 editDate 会让其他设备编辑后的旧文本/媒体一直显示)
        this.replyResolver.refreshEdited(chatId, msgId);
      }
    } else if (t === 'updateChatHasScheduledMessages') {
      // 定时消息存在性变化 → 入口条显隐 (tl:10492)
      const chatId = update['chat_id'] as number;
      if (chatId !== this.dialogId) return;
      this.hasScheduled = (update['has_scheduled_messages'] as boolean) === true;
      this.notify();
    } else if (t === 'updateChatActionBar') {
      // R31-21-5: 会话操作条变化 (tl:10420-10421; 添加联系人/共享手机号/举报/✕ 关闭后服务端推送,
      // action_bar=null 时隐藏状态条)。仅当前会话消费, 非当前会话不缓存 (打开时 getChat 会带初值)
      const chatId = update['chat_id'] as number;
      if (chatId !== this.dialogId) return;
      this.actionBar = this.parseActionBar(update['action_bar'] as Record<string, Object> | null | undefined);
      this.notifyActionBar();
    } else if (t === 'updateChatReplyMarkup') {
      // 回复键盘/forceReply 状态变化 (td_api.h 核对: updateChatReplyMarkup 仅携带
      // reply_markup_message_id, 无完整 markup — 从本地消息取 replyMarkup 刷新 forceReply 占位;
      // 常驻键盘展示由本事件驱动, 无消息时清空 (键盘已移除))
      const chatId = update['chat_id'] as number;
      if (chatId !== this.dialogId) return;
      const markupMsgId = num(update['reply_markup_message_id']);
      let ph = '';
      if (markupMsgId > 0) {
        const m = this.messages.find((x: TGMessage) => x.id === markupMsgId);
        const rm = m?.replyMarkup;
        if (rm !== undefined && rm.kind === 'forceReply' && rm.placeholder !== undefined) {
          ph = rm.placeholder;
        } else if (m === undefined) {
          // P2 修复 (R53 001, 05-data-history.md:111): 目标消息不在已加载列表
          // (未加载/头部裁剪) 时 forceReply 占位丢失, Composer 回退默认占位 —
          // TDLibService.getMessage 兜底拉取该消息 (bot forceReply 场景; 失败静默,
          // 消息在途更新由后续事件/重开重驱动)
          this.fetchForceReplyPlaceholder(chatId, markupMsgId);
        }
      }
      this.forceReplyPlaceholder = ph;
      this.notify();
    } else if (t === 'updateMessageIsPinned') {
      // 消息置顶状态实时同步 (tl:10329: chat_id/message_id/is_pinned) — 消息行 pin
      // 图标/菜单文案跟随服务端置顶/取消 (原缺失: 他端置顶后本端行内图标与菜单不更新,
      // 直到整窗重载)。
      // 会话级置顶横幅: 本分支同步维护 dlg.pinnedMessageId + notify —— 横幅刷新唯一
      // 驱动是 onChangeCb 步骤⑤ refreshPinnedBanner 对 pinnedMessageId 的比对, 而本
      // 数据层订阅先于 Dialogs (Index.bootstrap: History.start → Dialogs.load, 后者在
      // load 异步尾部才订阅), 若仅靠 Dialogs 分支更新, 本分支 notify 扇出时读到的是旧值,
      // 横幅不刷新 (订阅序依赖)。语义与 Dialogs 分支同源 (单调最新置顶/命中清零),
      // 双向执行幂等, 不依赖两分支先后。
      const chatId = update['chat_id'] as number;
      if (chatId !== this.dialogId) return;
      const msgId = update['message_id'] as number;
      const isPinned = (update['is_pinned'] as boolean) === true;
      const idx = this.messages.findIndex((m: TGMessage): boolean => m.id === msgId);
      if (idx >= 0) {
        this.messages[idx].isPinned = isPinned;
      }
      const dlg = Dialogs.getInstance().getById(chatId);
      if (dlg) {
        if (isPinned) {
          if (msgId > dlg.pinnedMessageId) {
            dlg.pinnedMessageId = msgId;
          }
        } else if (dlg.pinnedMessageId === msgId) {
          dlg.pinnedMessageId = 0;
        }
      }
      if (idx >= 0 || dlg !== undefined) {
        this.notify();
      }
    } else if (t === 'updateChatReadOutbox') {
      const chatId = update['chat_id'] as number;
      if (chatId !== this.dialogId) return;
      const readMax = update['last_read_outbox_message_id'] as number;
      // P2 修复 (06-data-history.md:105 / 48-eventbus-store.md:118): 原全表 for 扫描 O(n),
      // 大群已读风暴逐事件全量 — 改增量: readMax 单调递增, readOutboxCursor 记录已处理位点,
      // 只扫 (cursor, readMax] 区间; 二分定位区间起点 (正段升序; 负 id 恒视为未处理侧收紧
      // 上界 hi=mid, 防列表中部负 id (撤回提示) 推偏 lo 漏标)
      if (readMax <= this.readOutboxCursor) return;
      let changed = false;
      let lo = 0;
      let hi = this.messages.length;
      while (lo < hi) {
        const mid = (lo + hi) >> 1;
        if (this.messages[mid].id < 0) {
          hi = mid;                // 负 id: 保守收紧上界 (防中部负 id 推偏 lo 漏标)
        } else if (this.messages[mid].id <= this.readOutboxCursor) {
          lo = mid + 1;            // 已处理段 (≤ cursor) 跳过
        } else {
          hi = mid;                // 未处理段
        }
      }
      for (let i = lo; i < this.messages.length; i++) {
        const m = this.messages[i];
        if (m.id > readMax) break;   // 区间终点 (正段升序; 负 id 恒 ≤ readMax 不提前断)
        if (m.isOutgoing && m.status === MessageStatus.Sent) {
          m.status = MessageStatus.Read;
          m.isRead = true;
          changed = true;
        }
      }
      this.readOutboxCursor = readMax;
      // 高频事件 (大群多人已读风暴) 走延迟合并节流, 不逐事件全量重建列表
      if (changed) this.notifyDeferred();
    } else if (t === 'updateChatReadInbox') {
      // R54 A4: 读指针推进 (本端 markRead 服务端确认回灌 / 其他端已读同步)。
      // readInboxMaxId/unread_count 的权威更新在 Dialogs 侧 (该事件 Dialogs 消费后),
      // 本分支只负责重建渲染列表 — 未读分隔条位置由 HistoryItemsBuilder 按
      // readInboxMaxId 计算, 不重建则"读完消息后新消息分隔条残留"直至下一条
      // History 事件。与 updateChatReadOutbox 同走延迟合并节流 (读风暴安全)。
      const chatId = update['chat_id'] as number;
      if (chatId === this.dialogId) {
        this.notifyDeferred();
      }
    } else if (t === 'updateMessageSendSucceeded' || t === 'updateMessageSendFailed') {
      const oldId = update['old_message_id'] as number;
      const msg = update['message'] as Record<string, Object> | undefined;
      if (!msg) return;
      const chatId = msg['chat_id'] as number;
      const tgMsg = tdMessageToTGMessage(msg, chatId);
      const content = msg['content'] as Record<string, Object> | undefined;
      if (t === 'updateMessageSendSucceeded') {
        // R54 B3: 定时消息确认回执过滤 — updateMessageSendSucceeded 对定时消息同样下发
        // (tl:10310 消息可 "become scheduled"), 其 message 带 scheduling_state, old_id 属
        // 定时段 (2^62+), 不在普通历史列表。不过滤会误触下方 removePendingPlaceholder
        // (同文本/同路径的普通发送占位被定时回执提前移除 → 普通消息丢占位) 与
        // resolveOutboxItem (定时回执按 content 签名误收敛普通发送的 outbox 项 → 重启
        // 不再重放, 消息丢失)。与 updateNewMessage 的定时过滤 (tl:10310) 同范式。
        const ackSched = msg['scheduling_state'];
        if (ackSched !== undefined && ackSched !== null) return;
        // 46-2 (R10): 送达 → 收敛 outbox 队列项 (防重启后重放重复发送; 对非当前会话同样生效)
        this.resolveOutboxItem(chatId, content);
        // 46-2: 送达后移除同签名 Sending 占位 (防"占位 + 真实消息"双气泡; R54 A5 双签名)
        this.removePendingPlaceholder(chatId, tgMsg.text, tgMsg.mediaUrl);
      } else {
        // 46-2 (R10): TDLib 发送失败 (内部重试放弃) → 本进程入队项转可回放并立即重放:
        // 原始请求已死, 重放不构成重复发送; 命中时移除失败气泡 (重试的临时消息随后重新入列)
        if (this.replayFailedOutboxItem(chatId, content)) {
          const failedIdx = this.messages.findIndex((m: TGMessage): boolean => m.id === oldId);
          if (failedIdx >= 0) {
            this.messages.splice(failedIdx, 1);
          }
        }
      }
      if (chatId !== this.dialogId) return;
      const idx = this.messages.findIndex((m: TGMessage): boolean => m.id === oldId);
      if (idx >= 0) {
        if (t === 'updateMessageSendSucceeded') {
          // B-P0-3 竞态去重 (回归2 P2): updateNewMessage 可能已插入同 id 真实消息
          // (重连/difference 重放边缘时序) → 只删占位, 以新回执覆盖原位
          const dupIdx = this.messages.findIndex((m: TGMessage): boolean => m.id === tgMsg.id);
          if (dupIdx >= 0) {
            this.messages.splice(idx, 1);
            // 保留已渲染的引用块 (服务器回执未带回时不闪掉)
            if (tgMsg.replyInfo === undefined && this.messages[dupIdx].replyInfo !== undefined) {
              tgMsg.replyInfo = this.messages[dupIdx].replyInfo;
            }
            this.messages[dupIdx] = tgMsg;
            this.replyResolver.resolveFor(tgMsg);
            this.notify();
            return;
          }
          // B-P0-2: 占位 (负 id) 在末尾段, 替换为正 id 真实消息后需归位正 id 段末尾,
          // 否则负 id 段混入正 id 破坏"正 id 升序 + 负 id 恒末尾"不变式 (二分/已读扫描错位)
          // 保留乐观消息已渲染的引用块 (服务器回执未带回时不闪掉)
          if (tgMsg.replyInfo === undefined && this.messages[idx].replyInfo !== undefined) {
            tgMsg.replyInfo = this.messages[idx].replyInfo;
          }
          this.messages.splice(idx, 1);
          let lo = 0;
          let hi = this.messages.length;
          while (lo < hi) {
            const mid = (lo + hi) >> 1;
            // 回归2: 段序比较 (含多占位场景)
            if (msgBefore(this.messages[mid], tgMsg.id)) {
              lo = mid + 1;
            } else {
              hi = mid;
            }
          }
          this.messages.splice(lo, 0, tgMsg);
          this.replyResolver.resolveFor(tgMsg);
        } else {
          // 失败: 原地保留占位 (负 id), 标记失败 (UI 显示重发)
          // 回归2 P2 历史背景: 原假设 TDLib pending 条目 (updateNewMessage 插入的同 id
          // 消息) 与客户端占位并存, dupIdx 合并删 TDLib 副本保客户端占位。R54 复核
          // (06-cross-review N1): 现行 TDLib 失败语义 (MessagesManager.cpp:28180
          // fail_send_message) 为失败消息换新本地 id 保位, 原临时 id 消息不入列 —
          // 本分支 findIndex(id === oldId) 恒不命中失败消息 (updateNewMessage 已插入
          // 的同 id 消息在旧 id 上), dupIdx 保守保留作防御 (命中即删副本, 不破坏语义)
          const dupIdx = this.messages.findIndex((m: TGMessage): boolean => m.id === tgMsg.id);
          if (dupIdx >= 0 && dupIdx !== idx) {
            this.messages.splice(dupIdx, 1);
          }
          this.messages[idx].status = MessageStatus.Failed;
        }
        this.notify();
      }
    } else if (t === 'updateDeleteMessages') {
      // 服务器侧删除/撤回回灌 (此前未处理导致被删消息永远残留 UI)
      const chatId = update['chat_id'] as number;
      if (chatId !== this.dialogId) return;
      const ids = update['message_ids'] as Object[] | undefined;
      if (!ids || !Array.isArray(ids)) return;
      const idSet = new Set<number>();
      for (const id of (ids as Object[])) {
        idSet.add(id as number);
      }
      const before = this.messages.length;
      // P1 修复 (06-data-history.md:102): 本地撤回提示 (svc.id = 被删消息 id) 与服务端回灌
      // 同批 updateDeleteMessages 时会被误删 (提示消失) — 按 serviceAction 保留本地提示
      this.messages = this.messages.filter((m: TGMessage): boolean =>
        !idSet.has(m.id) || m.serviceAction === 'messageDeleted');
      if (this.messages.length !== before) {
        this.notify();
      }
    } else if (t === 'updateMessageContent') {
      // 消息内容变化 (链接预览重抓/文本内联编辑等)
      // TDLib updateMessageContent 只给 new_content (MessageContent), 不给完整 message;
      // 各 content 分支统一构造 {id, content} 走 mapper 全量重解析后回填对应字段
      const chatId = update['chat_id'] as number;
      if (chatId !== this.dialogId) return;
      const msgId = update['message_id'] as number;
      const idx = this.messages.findIndex((m: TGMessage): boolean => m.id === msgId);
      if (idx < 0) return;
      const newContent = update['new_content'] as Record<string, Object> | undefined;
      if (newContent) {
        const ct = newContent['@type'] as string;
        if (ct === 'messagePoll') {
          // 投票/结束投票后服务器回灌新 poll 数据
          const fakeMsg: Record<string, Object> = { 'id': msgId, 'content': newContent as Object };
          const reparsed = tdMessageToTGMessage(fakeMsg, chatId);
          this.messages[idx].poll = reparsed.poll;
          // 回归10 P2: mapper 的 messagePoll 同步产出兼容预览文本, 对齐 updatePoll 分支补同步
          this.messages[idx].text = reparsed.text;
          this.notify();
        } else if (ct === 'messageText') {
          // 链接预览迟到回填: 自发的链接消息, 服务端抓取 link_preview 后经 updateMessageContent
          // 回灌 new_content。照 messagePoll 范式构造 {id, content} 走 mapper 全量重解析,
          // 整体替换 text/entities/webPage (原: 仅替换 .text, webPage 恒空 → 自己发的链接消息永无预览)
          const fakeMsg: Record<string, Object> = { 'id': msgId, 'content': newContent as Object };
          const reparsed = tdMessageToTGMessage(fakeMsg, chatId);
          const m = this.messages[idx];
          m.text = reparsed.text;
          m.entities = reparsed.entities;
          m.webPage = reparsed.webPage;
          // 回归10 P2: 引用块折叠态同步 (mapper 对 messageText 产出 quoteCollapsed)
          m.quoteCollapsed = reparsed.quoteCollapsed;
          this.notify();
        } else if (ct === 'messagePhoto' || ct === 'messageVideo' || ct === 'messageVideoNote'
          || ct === 'messageDocument' || ct === 'messageAudio' || ct === 'messageVoiceNote'
          || ct === 'messageAnimation') {
          // 媒体内容变化 (编辑媒体/重抓) — 复用 mapper 完整解析回填
          const fakeMsg: Record<string, Object> = { 'id': msgId, 'content': newContent as Object };
          const reparsed = tdMessageToTGMessage(fakeMsg, chatId);
          if (reparsed.mediaType !== MessageType.Text) {
            const m = this.messages[idx];
            m.mediaType = reparsed.mediaType;
            m.mediaUrl = reparsed.mediaUrl;
            m.mediaCaption = reparsed.mediaCaption;
            m.mediaWidth = reparsed.mediaWidth;
            m.mediaHeight = reparsed.mediaHeight;
            m.mediaDuration = reparsed.mediaDuration;
            m.mediaSize = reparsed.mediaSize;
            m.mediaFileName = reparsed.mediaFileName;
            m.mediaMimeType = reparsed.mediaMimeType;
            m.mediaFileRef = reparsed.mediaFileRef;
            m.thumbFileId = reparsed.thumbFileId;
            m.miniThumbUri = reparsed.miniThumbUri;
            // 语音转写结果回填: recognizeSpeech 触发后 TDLib 经 updateMessageContent 回灌
            // voice_note/video_note.speech_recognition_result (mapper 已解析为 speechState/speechText);
            // 原实现只回填媒体字段, 转写文本/状态永不更新 → 语音气泡转写区恒空白。
            // reparsed 为全新对象 (默认空串), 新 content 无转写数据时清空与"内容被替换"语义一致
            m.speechText = reparsed.speechText;
            m.speechState = reparsed.speechState;
            // R9 联动 (REG-50): 已听状态回填 — 语音 updateMessageContent 回灌时同步蓝点 (跨设备实时点亮)
            m.voiceListened = reparsed.voiceListened;
            // 09-4: 视频消息已看/保密标记回填 (messageVideoNote.is_viewed/is_secret 经
            // updateMessageContent 回灌 — 密聊查看/自毁状态跨设备实时同步)
            m.videoNoteViewed = reparsed.videoNoteViewed;
            m.videoNoteSecret = reparsed.videoNoteSecret;
            this.notify();
          }
        } else {
          // P1-B2: 其余 content 类型 (messageGame/messageInvoice/messageLocation/messageContact/
          // messageSticker/messageDice/messageLiveLocation 等) 统一走 mapper 全量重解析回填 —
          // 原 else 仅 notify 不更新字段 → 富化消息编辑/内容回灌后 UI 永远陈旧。
          // 用 {id, content} 构造走 mapper (与上分支同范式); mapper default 分支保留 caption+entities 防空泡
          const fakeMsg: Record<string, Object> = { 'id': msgId, 'content': newContent as Object };
          const reparsed = tdMessageToTGMessage(fakeMsg, chatId);
          const m = this.messages[idx];
          // 回归10 P1: 守卫放行 messageDice/messageStakeDice — mapper 对 dice 标 mediaType=Text
          // 但同时写入 mediaFileRef(滚动动画)/thumbFileId(结果动画); TDLib 在 sticker 就绪后经
          // updateMessageContent 回灌 (td_api.tl 明文), 原守卫误拦 → 骰子动画恒不加载。
          // 其余 Text 类型 (default 兜底/animatedEmoji 无贴纸降级) 无媒体映射, 跳过防误清。
          if (reparsed.mediaType !== MessageType.Text || ct === 'messageDice' || ct === 'messageStakeDice') {
            m.mediaType = reparsed.mediaType;
            m.mediaUrl = reparsed.mediaUrl;
            m.mediaCaption = reparsed.mediaCaption;
            m.mediaWidth = reparsed.mediaWidth;
            m.mediaHeight = reparsed.mediaHeight;
            m.mediaDuration = reparsed.mediaDuration;
            m.mediaSize = reparsed.mediaSize;
            m.mediaFileName = reparsed.mediaFileName;
            m.mediaMimeType = reparsed.mediaMimeType;
            m.mediaFileRef = reparsed.mediaFileRef;
            m.thumbFileId = reparsed.thumbFileId;
            m.miniThumbUri = reparsed.miniThumbUri;
            m.stickerEmoji = reparsed.stickerEmoji;
            m.isBigEmoji = reparsed.isBigEmoji;
            // 回归10 P2: 结构化媒体子字段补齐 (位置/联系人/贴纸/game)
            m.mediaLatitude = reparsed.mediaLatitude;
            m.mediaLongitude = reparsed.mediaLongitude;
            m.mediaVenueTitle = reparsed.mediaVenueTitle;
            m.mediaVenueAddress = reparsed.mediaVenueAddress;
            m.isLiveLocation = reparsed.isLiveLocation;
            m.mediaLivePeriod = reparsed.mediaLivePeriod;
            m.mediaLiveHeading = reparsed.mediaLiveHeading;
            m.mediaLiveExpiresIn = reparsed.mediaLiveExpiresIn;
            m.mediaContactUserId = reparsed.mediaContactUserId;
            m.mediaContactPhone = reparsed.mediaContactPhone;
            m.mediaContactVcard = reparsed.mediaContactVcard;
            m.gameShortName = reparsed.gameShortName;
            m.stickerFormat = reparsed.stickerFormat;
            m.mediaEntities = reparsed.mediaEntities;
            m.mediaSpoiler = reparsed.mediaSpoiler;
          }
          m.text = reparsed.text;
          m.entities = reparsed.entities;
          m.webPage = reparsed.webPage;
          m.poll = reparsed.poll;
          // 回归10 P2: 骰子结构化对象回填 (DiceBubble hasAnim 依赖 mediaFileRef/thumbFileId,
          // 结果文案走 dice 对象)
          m.dice = reparsed.dice;
          this.notify();
        }
        // 其余类型按需补充
      }
    } else if (t === 'updatePoll') {
      // 投票实时变化 (有人投票/结束/修改) — 遍历本会话消息找对应 poll 并整体重解析 (tl:11055)
      const poll = update['poll'] as Record<string, Object> | undefined;
      if (!poll) return;
      const pollId = String((poll['id'] as number) ?? 0);
      const chatId = this.dialogId;
      // P2 修复 (R53 001, 05-data-history.md:108): pollId → msgId 映射命中走 findMsgIndex
      // 二分 O(log n), 免逐事件全表扫描 (大群投票计票风暴); 未命中回退线性扫描并登记,
      // 消息不在列表 (已裁剪/删除) 时删除映射项防反复 miss 扫描
      const knownMsgId = this.pollMsgIds.get(pollId);
      let idx = knownMsgId !== undefined ? this.findMsgIndex(knownMsgId) : -1;
      if (idx < 0) {
        idx = this.messages.findIndex((m: TGMessage): boolean =>
          m.poll !== undefined && m.poll.id === pollId);
        if (idx < 0) {
          this.pollMsgIds.delete(pollId);
          return;
        }
        this.pollMsgIds.set(pollId, this.messages[idx].id);
      }
      const msg = this.messages[idx];
      const fakeMsg: Record<string, Object> = {
        'id': msg.id,
        'content': {
          '@type': 'messagePoll',
          'poll': poll,
        } as Record<string, Object>,
      };
      const reparsed = tdMessageToTGMessage(fakeMsg, chatId);
      if (reparsed.poll) {
        // R49 F26: updatePoll 载荷仅 poll (tl:11055), 无 messagePoll.description/media —
        // 整体重解析会置空附媒体/描述 → 保留旧值 (TGPollBubble 头部渲染依赖)
        const prev = msg.poll;
        if (prev) {
          reparsed.poll.description = prev.description;
          reparsed.poll.mediaKind = prev.mediaKind;
          reparsed.poll.mediaUrl = prev.mediaUrl;
          reparsed.poll.mediaFileId = prev.mediaFileId;
          reparsed.poll.mediaWidth = prev.mediaWidth;
          reparsed.poll.mediaHeight = prev.mediaHeight;
        }
        msg.poll = reparsed.poll;
        msg.text = reparsed.text;   // 兼容文本预览同步
        // 投票期间高频事件 (计票进度实时变化) 走延迟合并节流, 不逐事件全量重建列表
        this.notifyDeferred();
      }
    } else if (t === 'updateMessageInteractionInfo') {
      // 浏览量/转发数/回复数/反应 实时变化 (帖子/大群高频; tl:10332)
      const chatId = update['chat_id'] as number;
      if (chatId !== this.dialogId) return;
      const msgId = update['message_id'] as number;
      // P2 (06-data-history.md:105): 二分定位替代 findIndex 全表扫描 (大群浏览量/转发数风暴)
      const idx = this.findMsgIndex(msgId);
      if (idx < 0) return;
      const interInfo = update['interaction_info'] as Record<string, Object> | undefined;
      if (!interInfo) return;
      const fakeMsg: Record<string, Object> = {
        'id': msgId,
        'interaction_info': interInfo,
      };
      const reparsed = tdMessageToTGMessage(fakeMsg, chatId);
      const m = this.messages[idx];
      m.views = reparsed.views;
      m.forwards = reparsed.forwards;
      m.replies = reparsed.replies;
      if (reparsed.reactions.length > 0 || m.reactions.length > 0) {
        m.reactions = reparsed.reactions;
      }
      // 高频事件 (大群浏览量/转发数风暴) 走延迟合并节流, 不逐事件全量重建列表
      this.notifyDeferred();
    } else if (t === 'updateMessageUnreadReactions') {
      // 15-1: 单条消息未读反应变化 (气泡未读高亮; td_api.h:36158-36176)。
      // 载荷 {chat_id, message_id, unread_reactions: unreadReaction[], unread_reaction_count}
      // (MessagesManager.cpp:26957-26960); readAllChatReactions 后推送空数组 + count=0。
      // 本分支只维护"是否有未读"语义 (高亮点), 反应者明细无需消费。
      const chatId = update['chat_id'] as number;
      if (chatId !== this.dialogId) return;
      const msgId = update['message_id'] as number;
      // P2 修复 (R53 001, 05-data-history.md:108): findMsgIndex 二分替代 findIndex 全表扫描
      const idx = this.findMsgIndex(msgId);
      if (idx < 0) return;
      // unread_reaction_count 优先 (服务端权威计数), 缺省时退化为数组长度
      let cnt = update['unread_reaction_count'] as number | undefined;
      if (cnt === undefined || !Number.isFinite(cnt)) {
        const unreadArr = update['unread_reactions'] as Object[] | undefined;
        cnt = (unreadArr !== undefined && Array.isArray(unreadArr)) ? unreadArr.length : 0;
      }
      // R31 REG-J1 B 类修复: 计算后必须回写 + notify, 否则 readAllChatReactions 后
      // 高亮点不消失 (与下方 updateMessageContainsUnreadPollVotes 分支同范式)
      if ((this.messages[idx].unreadReactionCount ?? 0) !== cnt) {
        this.messages[idx].unreadReactionCount = cnt;
        this.notify();
      }
    } else if (t === 'updateMessageContainsUnreadPollVotes') {
      // 16-7 消息级: 单条消息未读投票变化 (气泡 NEW 徽标显隐; td_api.tl:10347-10352)。
      // 载荷 {chat_id, message_id, contains_unread_poll_votes, unread_poll_vote_count}
      // (MessagesManager.cpp:26963-26980)。
      // 清零链路: 打开会话 → readAllChatPollVotes (本文件 clearUnreadPollVotes) 与
      // viewMessages 已读上报 (markRead→sendViewMessages) 双通道; TDLib 本地
      // remove_message_unread_poll_votes (MessagesManager.cpp:5457/16758 "view_messages 8")
      // + read_message_poll_votes_on_server 服务端同步, 本事件 contains=false 回灌
      // 驱动徽标消失。TDLib JSON API 1.8.66 无 readMessageContents (仅 MTProto 层有
      // messages.readMessageContents, 由 viewMessages 内部触发), 不新增调用。
      // 本分支只维护"是否有未读"语义 (同 updateMessageUnreadReactions 范式);
      // unread_poll_vote_count 为会话计数 (Dialogs.updateChatUnreadPollVoteCount 分支
      // 消费), 此处不消费。
      const chatId = update['chat_id'] as number;
      if (chatId !== this.dialogId) return;
      const msgId = update['message_id'] as number;
      // P2 修复 (R53 001, 05-data-history.md:108): findMsgIndex 二分替代 findIndex 全表扫描
      const idx = this.findMsgIndex(msgId);
      if (idx < 0) return;
      const contains = update['contains_unread_poll_votes'] as boolean;
      if ((this.messages[idx].containsUnreadPollVotes ?? false) !== contains) {
        this.messages[idx].containsUnreadPollVotes = contains;
        this.notify();
      }
    }
  }

  // ==================== 回复/编辑状态管理 ====================

  getComposeState(): ComposeState {
    return this.composeState;
  }

  onComposeStateChanged(cb: ComposeStateListener): void {
    this.composeListeners.add(cb);
  }

  removeComposeListener(cb: ComposeStateListener): void {
    this.composeListeners.delete(cb);
  }

  private setComposeState(mode: number, targetId: number, targetText: string, targetName: string = '',
    quoteMode: boolean = false, quoteText: string = '', targetEntities?: TGMessageEntity[]): void {
    this.composeState = { mode, targetId, targetText, targetName, quoteMode, quoteText, targetEntities };
    for (const cb of this.composeListeners) {
      try { cb(this.composeState); } catch (e) { /* ignore */ }
    }
  }

  /** 开始回复某条消息 (12-3: quoteText 非空 = 选区引用, 引用块取该连续子串而非整条) */
  startReply(targetId: number, targetText: string, targetName: string = '', quote: boolean = false,
    quoteText: string = ''): void {
    this.setComposeState(1, targetId, targetText, targetName, quote, quoteText);
  }

  /** 开始编辑某条消息 (编辑预填带格式还原: 消息实体 → markdown 标记, 编辑后由 parseRichText
   *  重新解析回实体, 不再"编辑一次丢全部格式"。仅还原 parseRichText 可往返的样式类型,
   *  链接/提及/@等其余类型保持纯文本)。媒体消息用 mediaCaption 与 mediaEntities 配对。
   *  03-3: targetEntities 由消息行直接携带 (startEdit 调用侧传入), 不依赖消息列表反查 —
   *  列表未加载/消息已裁剪出内存时格式还原依然可用; 未传入时兜底列表查找 (兼容旧调用点)。 */
  startEdit(targetId: number, targetText: string, targetName: string = '', targetEntities?: TGMessageEntity[]): void {
    let text = targetText;
    let ents: TGMessageEntity[] = targetEntities ?? [];
    if (ents.length === 0) {
      // 兜底: 调用侧未携带实体时反查消息列表 (旧调用点/引用场景)
      const idx = this.messages.findIndex((m: TGMessage): boolean => m.id === targetId);
      if (idx >= 0) {
        const m = this.messages[idx];
        ents = m.isMedia ? (m.mediaEntities ?? []) : m.entities;
      }
    }
    if (ents.length > 0) {
      const restored = entitiesToMarkdown(text, ents);
      if (restored.length > 0) {
        text = restored;
      }
    }
    this.setComposeState(2, targetId, text, targetName);
  }

  /** 取消回复/编辑 */
  cancelCompose(): void {
    this.setComposeState(0, 0, '');
  }

  /** 重发失败消息 (tdesktop: 点击红圈重发)。文本走 sendMessage, 媒体重新上传。
   *  R41 A1 (R40-L4 G1): 五媒体分支均传 fromResend=true — 显式传参覆盖 (replyToMsgId 用
   *  失败占位 msg 值, 不读 composeState), 发送侧不再兜底挂当前活跃回复、不 cancelCompose 消费回复条 */
  async resendMessage(msg: TGMessage): Promise<void> {
    const dlg = Dialogs.getInstance().getSelected();
    if (!dlg) return;
    // 先移除失败占位 (成功后会以真实消息追加)
    this.messages = this.messages.filter((m: TGMessage): boolean => m.id !== msg.id);
    this.notify();
    try {
      // R54 B1: TDLib 已知的失败消息 (id>0, 重启后 getChatHistory 回灌的
      // messageSendingStateFailed) 走 TDLib resendMessages — 语义 (resend_messages:25016):
      // 删除重建, 失败态校验 (can_retry/retry_after) 由 TDLib 把关; UI 由
      // updateDeleteMessages + updateNewMessage + updateMessageSendSucceeded 驱动。
      // 客户端自建占位 (负 id) TDLib 无此消息, 维持下方重传链。
      if (msg.id > 0) {
        try {
          await TDLibService.getInstance().resendMessages(dlg.id, [msg.id]);
        } catch (e) {
          // 不可重发 (can_retry=false / retry_after 未到 / 消息已不在) → 恢复占位 + toast
          this.messages.push(msg);
          this.notify();
          this.showToast(rs('resend_failed', '重发失败'));
        }
        return;
      }
      if (msg.mediaUrl.length > 0 && msg.mediaType === MessageType.Photo) {
        // 带原 caption 重发 (否则媒体文字说明重发后永久丢失)
        // R40 FIX-02: 相册重发透传回复引用 — sendAlbumPath 新签名 replyToMsgId (默认 0,
        // 原签名无该参, photo 重发丢回复链 R39-L5; 占位 replyToMsgId 已由发送侧注入)
        // R41 A1: fromResend=true — msg 无回复 (replyToMsgId<=0) 时不读 composeState,
        // 防重发误挂用户当前活跃回复并消费回复条 (G1 销项)
        // R45 A1 (R44 C1 G1): 失败检测补 !okP — sendAlbumPath 原 void (内部 catch 吞异常
        // 不 rethrow, 失败对调用方不可见) → 改返回 boolean; 失败时 sendAlbumPath 已把新建
        // 占位标 Failed (红圈可再重发, 不恢复 msg 防双条), 仅补 toast 同 video/audio/file
        // 三分支口径 (R44 A6 覆盖缺口); 无占位场景 (无会话早退) 恢复 msg 防消息丢失
        const okP = await this.sendAlbumPath([msg.mediaUrl], [msg.mediaCaption],
          msg.replyToMsgId > 0 ? msg.replyToMsgId : 0, {}, true);
        if (!okP) {
          const stillFailed = this.messages.findIndex((m: TGMessage): boolean =>
            m.mediaUrl === msg.mediaUrl && m.id < 0 && m.status === MessageStatus.Failed);
          if (stillFailed < 0) {
            this.messages.push(msg);
            this.notify();
          }
          this.showToast(rs('resend_failed', '重发失败'));
        }
        return;
      }
      if (msg.mediaUrl.length > 0 && msg.mediaType === MessageType.Video) {
        // R49 F17 (R48 A09 P2-2): 视频消息 (round) 重发路由 — 失败占位/消息带
        // stickerFormat='videonote' (sendVideoNotePath 占位置位, mapper fillVideoNote
        // 同源 Video.ets:59) 时走 videonote 管线保留圆形格式; 原按 mediaType 恒走
        // sendMediaPath 'video' → inputMessageVideo 普通视频, 圆形格式丢失 (R48 A09 P2-2)
        if (msg.stickerFormat === 'videonote') {
          // 对齐 voice 分支 (:3625-3626) 范式: mediaDuration 秒→ms、length 取 mediaWidth
          // (mapper 按 thumbnail 1:1 填) 或 480 兜底 (录制默认 480×480)、逐条 TTL
          // mediaSelfDestructSecs ?? msg.ttl 透传 (sendVideoNotePath 内部再私聊门控);
          // R49 F17: sendVideoNotePath 失败返回 false (占位已由发送侧标 Failed 红圈可再
          // 重发, 不恢复 msg 防双条, photo 分支 R45 A1 同款判定); 无占位 (无会话早退)
          // 恢复 msg 防消息丢失; 失败 toast 同其余媒体分支 (R44 A6 口径)
          const okVN = await this.sendVideoNotePath(msg.mediaUrl,
            Math.max(1, msg.mediaDuration) * 1000,
            msg.mediaWidth > 0 ? msg.mediaWidth : 480,
            msg.mediaSelfDestructSecs ?? msg.ttl,
            msg.replyToMsgId > 0 ? msg.replyToMsgId : 0);
          if (!okVN) {
            const stillFailed = this.messages.findIndex((m: TGMessage): boolean =>
              m.mediaUrl === msg.mediaUrl && m.id < 0 && m.status === MessageStatus.Failed);
            if (stillFailed < 0) {
              this.messages.push(msg);
              this.notify();
            }
            this.showToast(rs('resend_failed', '重发失败'));
          }
          return;
        }
        // 回归11 P1: 视频失败消息重发必须走视频管线 (原走 sendAlbumPath 照片管线 →
        // preprocessPhoto 对 mp4 解码失败 + inputMessagePhoto 携带视频字节被 TDLib 拒收,
        // 视频失败消息重发 100% 失败)
        // R38 FIX-16: 媒体重发保留回复引用 — 占位 replyToMsgId 由发送侧设置 (原传缺省 0 丢回复链,
        // R37-L5; 与文本重发 R37 G3 同模式), audio/file 分支同款透传
        // R41 A1: fromResend=true — 同 photo 分支 (G1 销项)
        // R43 C1-G3: 失败恢复占位 — sendMediaPath 失败静默返回 false (不抛异常, :2035-2038),
        // 不恢复则重发失败消息从列表消失无法再次重发 (P2 修复)
        const okV = await this.sendMediaPath(msg.mediaUrl, 'video', msg.mediaCaption,
          msg.replyToMsgId > 0 ? msg.replyToMsgId : 0, {}, true);
        if (!okV) {
          this.messages.push(msg);
          this.notify();
          // R44 A6 (R43 C1-G5): 失败恢复占位 toast — 原静默恢复用户无反馈 (复用 sendMediaPath
          // 静默失败语义, 恢复占位后提示可再次重发)
          this.showToast(rs('resend_failed', '重发失败'));
        }
        return;
      }
      if (msg.mediaUrl.length > 0 && msg.mediaType === MessageType.Voice) {
        // R34 FIX-F8 + FIX-O2: 语音失败消息重发必须走语音管线 (原走 sendMediaPath 'voice' → 与
        // TDLibService.sendMedia 同款「audio/voice/file 均落文档分支」→ inputMessageDocument
        // 文档气泡, R33-L4/E1 观察; sendVoicePath 载荷 = inputMessageVoiceNote 语音气泡 +
        // 波形, 见 sendVoicePath 注释 td_api.tl:5785)。mediaDuration 为秒 (mapper), 换算 ms;
        // FIX-O2 补: 逐条自毁保留 — selfDestructSecs = mediaSelfDestructSecs (self_destruct_type
        // 完整时长, mapper/Media.ets:303 解析) ?? msg.ttl (self_destruct_in 剩余时间, 未读恒 0,
        // td_api.tl:3122, 兜底); sendVoicePath 内部再按私聊门控注入 messageSelfDestructTypeTimer
        // R41 A1: fromResend=true — 同 photo 分支 (G1 销项)
        await this.sendVoicePath(msg.mediaUrl, Math.max(1, msg.mediaDuration) * 1000,
          msg.mediaSelfDestructSecs ?? msg.ttl, msg.replyToMsgId > 0 ? msg.replyToMsgId : 0, true);
        return;
      }
      if (msg.mediaUrl.length > 0 && msg.mediaType === MessageType.Audio) {
        // R35 FIX-A4: 音乐失败消息重发必须走音频管线 — sendMediaPath 'audio' 分支 =
        // inputMessageAudio 音乐气泡 + AVPlayer 探测时长 (td_api.tl:5776; 原走
        // sendMediaPath 'file' → 文档气泡, R34-L3)
        // R41 A1: fromResend=true — 同 photo 分支 (G1 销项)
        // R43 C1-G3: 失败恢复占位 — 同 video 分支 (P2 修复)
        const okA = await this.sendMediaPath(msg.mediaUrl, 'audio', msg.mediaCaption,
          msg.replyToMsgId > 0 ? msg.replyToMsgId : 0, {}, true);
        if (!okA) {
          this.messages.push(msg);
          this.notify();
          // R44 A6 (R43 C1-G5): 失败恢复占位 toast — 同 video 分支
          this.showToast(rs('resend_failed', '重发失败'));
        }
        return;
      }
      if (msg.mediaUrl.length > 0) {
        // 文件等媒体失败消息: 按类型重新上传, 防止空文本发送必失败
        // R41 A1: fromResend=true — 同 photo 分支 (G1 销项)
        // R43 C1-G3: 失败恢复占位 — 同 video 分支 (P2 修复)
        const okF = await this.sendMediaPath(msg.mediaUrl, 'file', msg.mediaCaption,
          msg.replyToMsgId > 0 ? msg.replyToMsgId : 0, {}, true);
        if (!okF) {
          this.messages.push(msg);
          this.notify();
          // R44 A6 (R43 C1-G5): 失败恢复占位 toast — 同 video 分支
          this.showToast(rs('resend_failed', '重发失败'));
        }
        return;
      }
      // 重发回原话题 (失败占位带 messageThreadId), 兜底当前话题 (PC_21 B1)
      // R37 收口 FIX-23 G3: 重发保留回复引用 — 占位创建时 replyToMsgId 由 startReply
      // 设置 (makeLocalMessage 后 tmp.replyToMsgId = replyTo), 原传 0 致重发丢回复链
      // (PC 端同场景保留); quoteText 选区引用不重建, 文本原样重发
      // R41 A1 (G1 核对): sendTdMessage 无 composeState 兜底 (仅用入参 replyToMessageId),
      // 文本重发显式传 msg.replyToMsgId, 同语义天然正确, 无需改动
      const sent = await this.sendTdMessage(dlg.id, msg.text, msg.replyToMsgId > 0 ? msg.replyToMsgId : 0, 0, false, [], false, '',
        msg.messageThreadId > 0 ? msg.messageThreadId : this.currentTopicId);
      // 46-2 (R10): 离线挂起已入 PendingOutbox (占位已移除, 送达后经 updateNewMessage 回显)
      if (sent === null) return;
      // 竞态保护: await 期间切了会话则丢弃 (真实消息由 updateNewMessage 补入新会话)
      if (this.dialogId !== dlg.id) return;
      const real = tdMessageToTGMessage(sent, dlg.id);
      this.appendIncoming(real);
    } catch (e) {
      // 已切会话: 旧会话消息不能塞回新列表
      if (this.dialogId !== dlg.id) return;
      // 重发失败: 恢复占位
      msg.status = MessageStatus.Failed;
      this.messages.push(msg);
      this.messages.sort(compareMessages);
      this.notify();
      // R44 A6 (R43 C1-G5): 失败恢复占位 toast — 原 text/voice 异常路径恢复占位后无提示
      // (R43 C1 G5 登记点 History.ets:3602-3610), 与媒体三分支同口径
      this.showToast(rs('resend_failed', '重发失败'));
    }
  }

  // ==================== 消息操作 (回复/编辑/删除/转发/置顶) ====================

  /** 发送文本 (带可选回复), 如果处于编辑模式则改为编辑; silent=无声发送;
   *  文本中的 **粗体** / __斜体__ / ~~删除线~~ / `代码` / ```段落``` 标记解析为 entities
   *  disableLinkPreview=禁用链接预览; linkPreviewUrl=手动选中预览 URL (R49 F27, 非空且
   *  仍在文本时 sendTdMessage 载荷显式锁定; 空串=服务端默认按文本首链生成)
   *  remindAt=定时提醒 (R55 FIX-06): unix 秒时间戳; >0 时复用 sendTdMessage scheduleDate
   *  分支 → options.scheduling_state = messageSchedulingStateSendAtDate (PC 端 Reminder
   *  即定时消息进 Scheduled Messages 区; td_api.tl:5815-5828 核实仅 SendAtDate/SendWhenOnline/
   *  SendWhenVideoProcessed 三类, 无 SendWhenScheduled — 虚构类型直传 TDLib 必 400);
   *  =0 (默认) 立即发送, 行为与旧签名完全一致 (默认值不破坏现有调用方) */
  async sendTextEx(text: string, silent: boolean = false, disableLinkPreview: boolean = false,
    linkPreviewUrl: string = '', remindAt: number = 0): Promise<void> {
    if (this.composeState.mode === 2) {
      // 编辑模式
      // R29-17-2: disableLinkPreview 透传 → editMessageText 带 link_preview_options
      // (移除预览 ✕ 或发送菜单禁用时 is_disabled=true; 原实现编辑链路丢弃该参数)
      // R38 FIX-03 (A3): 编辑文本与发送同净化口径 (见 TextCleaner.ets)
      const ok = await this.editMessage(this.composeState.targetId, cleanMessageText(text), disableLinkPreview);
      // 仅编辑成功才退出编辑态 (失败保留输入内容供重试, 防编辑内容直接丢失)
      if (ok) {
        this.cancelCompose();
      }
      return;
    }
    const dlg = Dialogs.getInstance().getSelected();
    if (!dlg || text.trim().length === 0) return;
    // R38 FIX-03 (A3): 发送前净化 RTL 控制符/多重变音符 (对齐 Android BAD_CHARS/removeRTL, 见 TextCleaner.ets);
    // 净化须在 parseRichText 之前 — 字符增减会破坏 entities offset; 纯控制符文本 (净化后为空) 不发;
    // 占位与载荷共用净化后文本, 替换时无跳变
    const clean = cleanMessageText(text);
    if (clean.trim().length === 0) return;
    const replyTo: number = this.composeState.mode === 1 ? this.composeState.targetId : 0;
    const replyPreview: string = this.composeState.mode === 1 ? this.composeState.targetText : '';
    // 引用模式: 回复条原文作为 quote 块随消息发送 (inputMessageReplyToMessage.quote →
    // inputTextQuote{text, position}, td_api.h:15469)。position=原文中大小写不敏感匹配
    // quote 文本的偏移 (UTF-16 code units, findQuotePosition); 匹配失败 (-1) → 降级普通回复。
    // 12-3 选区引用: composeState.quoteText 非空时取选区片段 (原文连续子串, 定位恒成功),
    // 否则取整条 targetText (整条引用 = 偏移 0)。
    const quoteText: string = (this.composeState.mode === 1 && this.composeState.quoteMode)
      ? (this.composeState.quoteText.length > 0 ? this.composeState.quoteText : this.composeState.targetText) : '';
    const quotePosition: number = quoteText.length > 0 ? findQuotePosition(this.composeState.targetText, quoteText) : -1;
    this.cancelCompose();
    // 发送链路耗时埋点起点 (用户点击发送 → TDLib sendMessage 回执替换占位 = 本端回显)
    PerfMonitor.getInstance().markStart('send-start');
    // 富文本标记解析 (无标记时 plain === text, entities 为空); 基于净化后文本解析 (offset 对齐载荷)
    const rich = parseRichText(clean);
    const plain = rich.plain.length > 0 ? rich.plain : clean;
    // B5: 同文本占位 5s 内仍在途 → 丢弃本次重复触发 (回显缺失时用户重按 → 服务端重复消息;
    // 间隔 16-21s 的人工重试不受影响, 只拦截确属重复的快速连发; 定时发送 (remindAt>0)
    // 为独立意图且不建占位, 不进本守卫放行)。
    // 精确配对评估: updateMessageSendSucceeded 只携 TDLib old_message_id (与本地负 id 占位
    // 无桥接), removePendingPlaceholder 亦只能文本/路径匹配 → sendingIds Set 无精确移除点,
    // 收益低不引入; 本扫描按会话隔离 (this.messages 仅含当前会话), 命中即收敛。
    if (remindAt === 0) {
      const dupIdx = this.messages.findIndex((m: TGMessage): boolean =>
        m.id < 0 && m.isOutgoing && m.status === MessageStatus.Sending
        && m.text === plain && Math.floor(Date.now() / 1000) - m.date < 5);
      if (dupIdx >= 0) {
        L.info('B5 dup send dropped');
        PerfMonitor.getInstance().markAbort('send-start');
        return;
      }
    }
    // 话题内发送: 占位带当前线程 id (PC_21 B1)
    // R55 FIX-06: 定时提醒 (remindAt>0) 不建乐观占位 — 定时消息不进普通历史 (handleUpdate
    // :3255 按 scheduling_state 过滤), 无本地气泡 (PC Reminder 语义: 消息进 Scheduled 区,
    // 与 sendScheduled 无占位范式一致); 即时发送 (remindAt=0) 走原有占位→回执替换链路
    const tmp: TGMessage | null = remindAt > 0 ? null : this.makeLocalMessage(dlg, plain, this.currentTopicId);
    // 回复乐观预览
    if (tmp !== null) {
      if (replyTo > 0) {
        tmp.replyToMsgId = replyTo;
        tmp.replyInfo = { msgId: replyTo, userId: 0, userName: '', text: replyPreview, mediaType: 0 };
      }
      this.messages.push(tmp);
      // 占位 id 为负: compareMessages 恒排末尾 (= 聊天底部, B-P0-1 主发送入口), 正 id 段保持升序不变式
      this.messages.sort(compareMessages);
      this.notify();
    }
    try {
      // 话题内发送: 顶层 topic_id 透传当前话题 (PC_21 B1, 发到当前话题而非 General)
      // R55 FIX-06: scheduleDate 位传 remindAt — 定时提醒复用 sendTdMessage 既有
      // scheduling 分支 (:1629-1636, messageSchedulingStateSendAtDate); silent 语义复用
      // (disable_notification 与定时互不排斥, PC 发送菜单 Ctrl+静默定时同款组合)
      const sent = await this.sendTdMessage(dlg.id, plain, replyTo, remindAt, silent,
        this.buildTdEntities(rich.entities), disableLinkPreview, quoteText, this.currentTopicId, quotePosition,
        linkPreviewUrl);
      // 46-2 (R10): 离线挂起 (超时且连接未就绪) — 载荷已入 PendingOutbox 持久化兜底,
      // 占位保持 Sending (不标 Failed、不弹错); 送达/恢复由 update 事件或 ready 回放收敛
      if (sent === null) {
        PerfMonitor.getInstance().markAbort('send-start');   // 未确认不回显, 不配对耗时
        return;
      }
      // 竞态保护: await 期间切了会话则丢弃回执 (真实消息由 updateNewMessage 补入新会话)
      if (this.dialogId !== dlg.id) return;
      // R55 FIX-06: 定时提醒回执 — 无占位可替换 (消息进 Scheduled 区, handleUpdate :3255
      // 按 scheduling_state 过滤不入普通历史); 回执仅作成功确认, 无回显不产出耗时
      if (remindAt > 0) {
        PerfMonitor.getInstance().markAbort('send-start');
        return;
      }
      if (tmp === null) return; // 防御: remindAt>0 已提前返回, 此处占位恒非空
      const real = tdMessageToTGMessage(sent, dlg.id);
      this.replaceMessage(tmp.id, real);
      // 发送链路耗时终点 (服务器回执消息替换乐观占位 = 回显完成; 与 markStart('send-start') 同键配对)
      PerfMonitor.getInstance().markEnd('send-start');
    } catch (e) {
      // 发送失败不产出耗时 (丢弃起点防残留)
      PerfMonitor.getInstance().markAbort('send-start');
      // 已切会话时占位已随旧列表清空, 无需标记
      if (this.dialogId !== dlg.id) return;
      // R55 FIX-06: 定时提醒无占位可标 Failed (与 sendScheduled 静默失败同范式; 返回 void
      // 调用方不可知, 失败兜底提示留给 fix-07 UI 侧扩展)
      if (tmp === null) return;
      tmp.status = MessageStatus.Failed;
      this.notify();
    }
  }

  /** TGMessageEntity → TDLib textEntity 记录 */
  private buildTdEntities(ents: TGMessageEntity[]): Object[] {
    const arr: Object[] = [];
    for (const e of ents) {
      let typeObj: Record<string, Object> | undefined = undefined;
      if (e.type === 'bold') typeObj = { '@type': 'textEntityTypeBold' };
      else if (e.type === 'italic') typeObj = { '@type': 'textEntityTypeItalic' };
      else if (e.type === 'code') typeObj = { '@type': 'textEntityTypeCode' };
      else if (e.type === 'pre') typeObj = { '@type': 'textEntityTypePre' };
      else if (e.type === 'strikethrough') typeObj = { '@type': 'textEntityTypeStrikethrough' };
      else if (e.type === 'underline') typeObj = { '@type': 'textEntityTypeUnderline' };
      else if (e.type === 'spoiler') typeObj = { '@type': 'textEntityTypeSpoiler' };
      // 03-4b 收口: text_link 分支 (parseRichText 已产出 [text](url) → text_link 实体, 见 RichText.ets:203;
      // td_api.h:34936 textEntityTypeTextUrl 含 string url_ — 载荷字段名 'url' 与 JSON 序列化一致。
      // 缺此分支时 TDLib 侧忽略该实体, 链接发送后不生效 = "链接标记双阻断"第二环)
      else if (e.type === 'text_link') typeObj = { '@type': 'textEntityTypeTextUrl', 'url': e.url };
      if (typeObj === undefined) continue;
      const rec: Record<string, Object> = {
        '@type': 'textEntity', 'offset': e.offset, 'length': e.length, 'type': typeObj,
      };
      arr.push(rec);
    }
    return arr;
  }

  /** 编辑消息 (文本走 editMessageText; 媒体消息编辑 caption → editMessageMedia 用原文件 inputFileId)。
   *  返回是否成功 (sendTextEx 编辑模式据此决定是否退出编辑态)。
   *  16c (16-2 决策落地): 投票消息不可经 editMessageMedia 编辑 — 源码级验证证据:
   *  td/td/telegram/MessagesManager.cpp:23607-23614 edit_message_media 白名单仅收
   *  inputMessageAnimation/Audio/Document/Photo/Video 五类, inputMessagePoll 直接 400
   *  "Unsupported input message content type" → 原 16-2 风险路径 (editMessageMedia 全量
   *  重发 inputMessagePoll 保票数) 不可达, "重发重置票数"问题不成立、无需真机实测;
   *  选项增删走专用 API: addPollOption (td_api.h:41792, chat_id/message_id/option:
   *  inputPollOption → ok, 16b 已在 PollVotersPanel 落地 "+ 添加选项") / deletePollOption
   *  (td_api.h:45273, option_id 为 pollOption.id 字符串, td_api.h:24826) */
  async editMessage(messageId: number, newText: string, disableLinkPreview: boolean = false): Promise<boolean> {
    const dlg = Dialogs.getInstance().getSelected();
    if (!dlg) return false;
    try {
      const idx = this.messages.findIndex((m: TGMessage): boolean => m.id === messageId);
      const target: TGMessage | undefined = idx >= 0 ? this.messages[idx] : undefined;
      const ref = target ? target.mediaFileRef : undefined;
      // R49 F09: isMedia 白名单补 Audio — 16c 白名单 (MessagesManager.cpp:23607-23614) 本就收
      // inputMessageAudio, 缺 Audio 时音频 caption 编辑落 editMessageText 必 400 (F09)
      const isMedia = target !== undefined && target.isMedia && ref !== undefined && ref.tdFileId > 0
        && (target.mediaType === MessageType.Photo || target.mediaType === MessageType.Video
          || target.mediaType === MessageType.Document || target.mediaType === MessageType.Audio);
      // R56 C5: 富文本实体统一收敛至 network 层封装 (editMessageText 已加 entities/
      // linkPreviewOptions 参数, editMessageMediaCaption 已加 entities 参数), 不再自拼载荷
      const rich = parseRichText(newText);
      const plain = rich.plain.length > 0 ? rich.plain : newText;
      if (isMedia) {
        // 媒体 caption 编辑 (原文件引用, 不重新上传)。
        // R56 C5: 收敛至 editMessageMediaCaption 封装 (entities 参数透传富文本;
        // 原 network/ 禁改自拼第二份 editMessageMedia 载荷, 与 MediaViewer 第三份三处重复)
        const tdEntities: Object[] = this.buildTdEntities(rich.entities);
        await TDLibService.getInstance().editMessageMediaCaption(dlg.id, messageId, plain,
          target.mediaType, ref.tdFileId, target.mediaWidth, target.mediaHeight, target.mediaDuration, tdEntities);
      } else {
        // R56 C5: 收敛至 editMessageText 封装 (entities + linkPreviewOptions 参数,
        // 原自拼 editContent 载荷; 预览控制语义保持不变):
        // R29-17-2 编辑预览控制: link_preview_options (tl:5988 inputMessageText.link_preview_options,
        // 1.8.66 起旧 disable_web_page_preview 已失效):
        //  - 用户移除预览 (✕) → is_disabled=true (本条编辑不带预览)
        //  - 未移除且新文本仍含原预览链接 → 显式 url 保留原预览 (tdesktop WebPageDraft.manual 语义,
        //    不指定则服务端按新文本重新生成, 编辑中链接变化时预览漂移)
        //  - 原消息无预览/链接已不在文本 → 不携带 (走服务端默认)
        const tdEntities: Object[] = this.buildTdEntities(rich.entities);
        let editPreview: TDLinkPreviewOptions | null = null;
        if (disableLinkPreview) {
          editPreview = { is_disabled: true };
        } else if (target !== undefined && target.webPage !== undefined) {
          const origUrl: string = target.webPage.url;
          if (origUrl.length > 0 && newText.indexOf(origUrl) >= 0) {
            editPreview = { is_disabled: false, url: origUrl };
          }
        }
        await TDLibService.getInstance().editMessageText(dlg.id, messageId, plain, tdEntities, editPreview);
      }
      // 竞态保护: await 期间切了会话则放弃本地乐观更新
      if (this.dialogId !== dlg.id) return false;
      // 乐观更新: editDate 标记 (媒体编辑同时更新 caption; 文本用去标记后的 plain)
      const idx2 = this.messages.findIndex((m: TGMessage): boolean => m.id === messageId);
      if (idx2 >= 0) {
        this.messages[idx2].text = isMedia ? newText : plain;
        if (this.messages[idx2].isMedia) {
          this.messages[idx2].mediaCaption = newText;
          // R-2 回归修复: 乐观更新同步刷新 mediaEntities — MediaBubble 按 mediaEntities 渲染
          // caption 富文本, 原只刷 mediaCaption 时新实体显示字面标记/旧实体错位 (窗口为一个 RPC 往返)
          this.messages[idx2].mediaEntities = rich.entities;
        }
        this.messages[idx2].isEdited = true;
        this.messages[idx2].editDate = Math.floor(Date.now() / 1000);
        this.notify();
      }
      return true;
    } catch (e) {
      // 编辑失败处理 (B12): MESSAGE_NOT_MODIFIED (内容未变化) 静默视为成功退出编辑态
      // (tdesktop 同: 不 toast 不报错); 其他失败 toast 提示原因 (message 已经 friendlyError
      // 可读化: FLOOD_WAIT/超时等已转中文); 竞态保护同成功路径: 切会话后不提示不退出
      const err = e as TDError;
      const errMsg: string = err !== undefined && err !== null ? (err.message ?? '') : '';
      if (errMsg.indexOf('MESSAGE_NOT_MODIFIED') >= 0) {
        return this.dialogId === dlg.id;
      }
      if (this.dialogId === dlg.id) {
        let reason: string = errMsg;
        if (reason.indexOf('MESSAGE_EDIT_TIME_EXPIRED') >= 0) {
          reason = rs('edit_time_expired', '消息编辑时限已过');
        }
        this.showToast(reason.length > 0 ? rs('edit_failed_prefix', '编辑失败: ') + reason : rs('edit_failed', '编辑失败'));
      }
      return false;
    }
  }

  /**
   * 05-7b (14-1 联动分支): 纯媒体消息媒体替换调用方 — 以本地新文件替换消息媒体内容。
   * 选择器在调用侧 (MessageMenu) 完成 (PhotoViewPicker/DocumentViewPicker → copyPickerUriToCache
   * 拷沙箱, 与发送链路同先例 R2-C05); 本方法仅负责替换 + 失败处理 + 本地乐观标记。
   * kind 与 editMessageMediaReplace (TDLibService.ets:3428) 对齐: 1=Photo 2=Video 3=Audio 其余=Document。
   * caption 取原消息值 (纯媒体消息恒空; TDLib 无「保留原 caption」选项, 必须调用方携带 —
   * 空串=清空 caption, 与 sendMedia 语义一致, MediaViewer:620 同款先例)。
   * 回灌: 替换成功后 TDLib 向所有端 (含本端) 推送 updateMessageContent
   * (messagePhoto/messageVideo/messageDocument, td_api.tl 明文), onUpdate :2975 媒体分支已
   * 构造 {id, content} 走 mapper 全量重解析回填 mediaUrl/mediaFileRef/thumbFileId 等 —
   * 无需本地猜测新文件字段, 此处仅标记 isEdited/editDate (updateMessageContent 不带这两字段)。
   * 返回是否成功 (调用方据此 toast); 失败/竞态处理与 editMessage 同范式 */
  async replaceMedia(messageId: number, kind: number, filePath: string): Promise<boolean> {
    const dlg = Dialogs.getInstance().getSelected();
    if (!dlg || filePath.length === 0) return false;
    try {
      const idx = this.messages.findIndex((m: TGMessage): boolean => m.id === messageId);
      const caption: string = idx >= 0 ? this.messages[idx].mediaCaption : '';
      await TDLibService.getInstance().editMessageMediaReplace(dlg.id, messageId, kind, filePath, caption);
      // 竞态保护: await 期间切了会话则放弃本地乐观标记 (回灌由 updateMessageContent 按新会话落地)
      if (this.dialogId !== dlg.id) return false;
      const idx2 = this.messages.findIndex((m: TGMessage): boolean => m.id === messageId);
      if (idx2 >= 0) {
        this.messages[idx2].isEdited = true;
        this.messages[idx2].editDate = Math.floor(Date.now() / 1000);
        this.notify();
      }
      return true;
    } catch (e) {
      // 失败处理对齐 editMessage (B12): MESSAGE_NOT_MODIFIED (内容未变化) 静默视为成功;
      // 其余 toast 原因 (message 已经 friendlyError 可读化); 切会话后不提示
      const err = e as TDError;
      const errMsg: string = err !== undefined && err !== null ? (err.message ?? '') : '';
      if (errMsg.indexOf('MESSAGE_NOT_MODIFIED') >= 0) {
        return this.dialogId === dlg.id;
      }
      if (this.dialogId === dlg.id) {
        let reason: string = errMsg;
        if (reason.indexOf('MESSAGE_EDIT_TIME_EXPIRED') >= 0) {
          reason = rs('edit_time_expired', '消息编辑时限已过');
        }
        this.showToast(reason.length > 0 ? rs('media_replace_failed_prefix', '媒体替换失败: ') + reason : rs('media_replace_failed', '媒体替换失败'));
      }
      return false;
    }
  }

  /** 删除消息 */
  async deleteMessages(messageIds: number[], revoke: boolean = true): Promise<void> {
    const dlg = Dialogs.getInstance().getSelected();
    if (!dlg || messageIds.length === 0) return;
    try {
      // 找到被删消息中最早的位置 (用于插入撤回 serviceMessage 提示)
      const idSet = new Set<number>(messageIds);
      // R49 F68 (B03-11): 收集被删媒体消息的 TDLib fileId — 删除成功后联动
      // MediaStore.removeFile 清除本地缓存与 paths 记录。消息已不可再触达,
      // 过期 paths 引用会让 UI 误判"已下载" (MediaViewer 中央下载按钮不显示等卡死点)。
      const removedFileIds: number[] = [];
      for (let i = 0; i < this.messages.length; i++) {
        if (idSet.has(this.messages[i].id)) {
          const ref = this.messages[i].mediaFileRef;
          if (ref && ref.tdFileId > 0) removedFileIds.push(ref.tdFileId);
        }
      }
      let firstDeletedIdx = -1;
      for (let i = 0; i < this.messages.length; i++) {
        if (idSet.has(this.messages[i].id)) {
          firstDeletedIdx = i;
          break;
        }
      }
      await TDLibService.getInstance().deleteMessages(dlg.id, messageIds, revoke);
      // R49 F68: 联动清理本地媒体缓存 (fire-and-forget, 失败不影响消息删除主流程;
      // removeFile 幂等, 多条消息共用同一 fileId 时重复调用无害)
      for (let i = 0; i < removedFileIds.length; i++) {
        MediaStore.getInstance().removeFile(removedFileIds[i]).catch(() => {});
      }
      // 本地移除
      const newList: TGMessage[] = this.messages.filter((m: TGMessage): boolean => !idSet.has(m.id));
      // 撤回(revoke=true): 在删除位置插入 serviceMessage 提示
      // 区别于清历史: 清历史 revoke=false 不插提示
      if (revoke && firstDeletedIdx >= 0) {
        const svc = this.createServiceMessage(dlg.id, 'messageDeleted', rs('history_msg_deleted', '消息已删除'));
        // P1 修复 (06-data-history.md:102): svc.id 取被删消息最小 id (正 id 域) — 原随机负 id
        // 插入删除位置后列表非单调, 破坏「正段升序 + 负段恒末尾」不变式 (markRead/appendIncoming
        // 二分错位, 已读漏报)。TDLib message_id 单调不复用, 无 id 冲突; 服务消息判定均走
        // serviceAction (markRead 排除上报 / UI 服务渲染 / updateDeleteMessages 回灌保留),
        // 不依赖 id 符号; 全为本地占位 (负 id) 时维持原负 id 行为 (罕见, 删除失败占位)
        let minId: number = this.messages[firstDeletedIdx].id;
        for (const m of this.messages) {
          if (idSet.has(m.id) && m.id < minId) minId = m.id;
        }
        if (minId > 0) {
          svc.id = minId;
        }
        // 插入到原最早被删消息的位置 (已在 newList 中, 位置可能需校正; 升序保持, 见上)
        const insertIdx = Math.min(firstDeletedIdx, newList.length);
        newList.splice(insertIdx, 0, svc);
      }
      this.messages = newList;
      this.notify();
    } catch (e) {
      // 删除失败: 上抛 reject, 由调用方 (HistoryActions/HistoryPanel) 的 catch 提示失败 (R10 回归)
      // ArkTS 限制 throw 任意类型 → 归一为 Error
      throw e instanceof Error ? e : new Error(JSON.stringify(e));
    }
  }

  /** 创建 service 消息 (撤回/系统通知等) */
  private createServiceMessage(dialogId: number, action: string, text: string): TGMessage {
    const m = new TGMessage();
    m.id = -Math.floor(Math.random() * 1000000) - 1;
    m.dialogId = dialogId;
    m.text = text;
    m.date = Math.floor(Date.now() / 1000);
    m.isRead = true;
    m.mediaSpoiler = false;
    m.gameShortName = '';
    m.serviceAction = action;
    return m;
  }

  /** 置顶/取消置顶消息 (14-2: pin 时可选仅本端置顶/是否通知成员; pinChatMessage
   *  only_for_self 语义 = 仅本端置顶, 不展示给其他成员) */
  async togglePin(messageId: number, opts?: PinOptions): Promise<void> {
    const dlg = Dialogs.getInstance().getSelected();
    if (!dlg) return;
    const msg = this.messages.find((m: TGMessage): boolean => m.id === messageId);
    if (!msg) return;
    try {
      if (msg.isPinned) {
        await TDLibService.getInstance().unpinMessage(dlg.id, messageId);
        msg.isPinned = false;
      } else {
        await TDLibService.getInstance().pinMessage(dlg.id, messageId,
          opts?.disableNotification ?? false, opts?.onlyForSelf ?? false);
        msg.isPinned = true;
      }
      // 更新Dialogs的pinnedMessageId, 驱动HistoryPanel置顶横幅刷新
      dlg.pinnedMessageId = msg.isPinned ? messageId : (dlg.pinnedMessageId === messageId ? 0 : dlg.pinnedMessageId);
      this.notify();
    } catch (e) {
      // 置顶失败: 上抛 reject, 由调用方 (HistoryActions) 的 catch 提示失败 (R11 回归)
      // ArkTS 限制 throw 任意类型 → 归一为 Error
      throw e instanceof Error ? e : new Error(JSON.stringify(e));
    }
  }

  /** 转发消息到指定会话。返回是否成功 (转发面板据此提示, 原实现吞异常 → 失败静默计成功) */
  async forwardMessages(fromChatId: number, messageIds: number[], toChatId: number, asCopy: boolean = false, removeCaption: boolean = false): Promise<boolean> {
    try {
      // 批量转发防 TDLib 400 (R2-1 impl-05): forwardMessages 要求 message_ids 严格递增
      // (MessagesManager.cpp:24554-24556 校验, 乱序 → 400 "Message identifiers must be in a
      // strictly increasing order" 整批失败); 调用方 HistoryPanel.ets:2397 Array.from(selectedIds)
      // 为 Set 插入序, 乱序勾选即触发 → 本入口统一升序兜底 (slice 复制防改动调用方数组)。
      // 踩坑: 定时/静音转发路径 ForwardPanel.forwardWithOptions (ForwardPanel.ets:228) 直连
      // TDLibService.send 不经本入口 — 其内部已 slice().sort() 升序 (ForwardPanel.ets:225,
      // R2-C07), 与本入口同范式, 无乱序 400 缺口 (P3 注释修正, 06-data-history.md:112)。
      const ids: number[] = messageIds.slice().sort((a: number, b: number): number => a - b);
      await TDLibService.getInstance().forwardMessages(fromChatId, ids, toChatId, asCopy, removeCaption);
      // 转发后由 updateNewMessage 自动追加到目标会话 (若已打开)
      return true;
    } catch (e) {
      return false;
    }
  }

  /** 切换消息反应 (toggle 语义: 已选 → removeMessageReaction, 未选 → addMessageReaction)。
   *  R2-1 impl-02: 原实现恒走 setMessageReactions — 该方法 bot-only (td_api.tl:12650
   *  "Sets reactions on a message; for bots only"; Requests.cpp:3973-3978 CHECK_IS_BOT
   *  → 普通账号 400 "Only bots can use the method") → 反应添加/取消整链必失败;
   *  且无 chosen 检查, 重复点击同一反应无法取消。现与 tdesktop HistoryItem::toggleReaction
   *  (history_item.cpp:3403: chosen → remove, 未选 → add) 对齐:
   *  addMessageReaction (tl:12604, CHECK_IS_USER) / removeMessageReaction (tl:12610,
   *  CHECK_IS_USER, "A chosen reaction can always be removed")。
   *  R56 C7: 载荷收敛至 TDLibService.setMessageReaction/removeMessageReaction 封装
   *  (签名逐字段等价, 封装侧注释含自定义表情分支), 删本地 reactionType 自拼。 */
  async toggleReaction(messageId: number, emoji: string): Promise<void> {
    const dlg = Dialogs.getInstance().getSelected();
    if (!dlg) return;
    // 已选判定: mapper 已把 messageReaction.is_chosen (tl:2957) 解析为 TGReaction.chosen
    // (service/mapper/Media.ets:1497); 自定义表情反应 (isCustom) 与本 emoji 不同类, 不参与判定。
    // 本地消息模型无此消息 (如历史未加载) → 按未选处理, 调 add 幂等不报错 (MessagesManager.cpp:20218)
    const msg = this.messages.find((m: TGMessage): boolean => m.id === messageId);
    const chosen = msg !== undefined && msg.reactions.some((r: TGReaction): boolean =>
      !r.isCustom && r.emoji === emoji && r.chosen);
    try {
      if (chosen) {
        // 取消: removeMessageReaction(chat_id, message_id, reaction_type) (tl:12610)
        await TDLibService.getInstance().removeMessageReaction(dlg.id, messageId, emoji);
      } else {
        // 添加: addMessageReaction(chat_id, message_id, reaction_type, is_big, update_recent_reactions) (tl:12604)
        // update_recent_reactions: tdesktop 仅选择器来源置位 (history_item.cpp:3412, addToRecent);
        // 本端 recent tab 走本地 AppConfig.recentEmojis, 服务端 recent 无消费方 → 恒 true 无 UI 影响 (impl_02.md)
        await TDLibService.getInstance().setMessageReaction(dlg.id, messageId, emoji, false);
      }
    } catch (e) {
      // 反应失败: 上抛 reject, 由调用方 catch 提示 (与 togglePin 同款);
      // HistoryPanel hover 调用处已有 .catch(() => {}) 静默兜底
      throw e instanceof Error ? e : new Error(JSON.stringify(e));
    }
  }

  /** 启动事件订阅 (登录 Ready 后由 Index/数据层调用) */
  start(): void {
    this.subscribeUpdates();
  }
}


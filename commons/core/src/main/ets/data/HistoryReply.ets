/**
 * 回复引用/用户名解析器 (从 History.ets 回复链拆出, S 系列拆分延续)
 *
 * 职责: 消息引用块 (reply_to) 的本地命中/补拉/缓存、发送者名异步解析与并发去重、
 * 编辑消息补拉刷新。纯数据层逻辑, 不持有 UI 状态。
 * 用户名缓存失效: 订阅 TDLib updateUser, 改名实时作废旧名 (见 onUserUpdate), 不再只靠 LRU 淘汰。
 * 依赖注入: getRawMessages (History 原始消息数组引用, 非话题过滤视图 — 话题过滤会生成
 * 新数组, 元素替换/查找会失效)、getDialogId (当前会话)、notify (数据变更通知回调)。
 * 生命周期: 会话/账号重置时调用 clear() 清全部缓存 (对齐原 History.reset 语义);
 * updateUser 订阅随实例常驻 (会话级单例, clear 不清订阅)。
 */
import { rs } from '../service/ResText';
import { TDLibService } from '../network/TDLibService';
import { tdMessageToTGMessage, mediaTypeLabel } from '../service/mapper/Media';
import { TGDialog, TGMessage, TGReplyInfo, MessageType } from '../model/Models';
import { Dialogs } from './Dialogs';
import { EditHistoryStore } from './EditHistoryStore'; // F07: 编辑历史快照回填 (refreshEdited 替换后记录新文本)

/** 引用源补拉排队项 (R52-F010: 由裸 number[] 三元组改具名接口, 防 chatId/targetId/
 *  snapshotId 错位)。snapshotId = 发起补拉时所在会话 (展示引用消息的会话), 供
 *  pump/完成回调做竞态判定 (R49-F01) */
interface ReplyFetchJob {
  chatId: number;
  targetId: number;
  snapshotId: number;
}

export class HistoryReplyResolver {
  /** 回复引用源消息缓存 (getMessage 补拉, "chatId:msgId"→消息), 上限 500。
   *  键含 chatId (02-2/12-1): 跨会话回复补拉后, 不同会话的同 id 消息不再互相污染 */
  private replyCache: Map<string, TGMessage> = new Map();
  /** 正在补拉中的引用源消息 (键 "chatId:msgId", 防重复请求) */
  private replyFetching: Set<string> = new Set();
  /** 引用源 getMessage 并发上限 (首屏批量引用补拉最多 4 个在途, 防大群刷爆请求队列) */
  private static readonly REPLY_FETCH_MAX_IN_FLIGHT: number = 4;
  /** 引用源补拉在途计数 (超限排队, 完成/失败均释放槽位) */
  private replyFetchInFlight: number = 0;
  /** 排队中的引用源补拉任务 (超过上限时排队, 逐个补发; snapshotId=发起补拉时所在会话,
   *  供 pump/完成回调做竞态判定, R49-F01) */
  private replyFetchQueue: ReplyFetchJob[] = [];
  /** P1-B1: 引用补拉排队上限 (超限丢弃最旧 — 引用预览是增强体验, 上千条排队会饿死
   *  downloadFile 等关键请求, 大群首屏图片加载慢的直接来源之一) */
  private static readonly REPLY_FETCH_QUEUE_MAX: number = 200;
  /** 正在补拉中的已编辑消息 (键 "chatId:msgId", updateMessageEdited 补拉完整消息刷新内容,
   *  防重复请求; R52-F010: 键含 chatId — 跨会话同 msgId 不再互相冲突丢编辑刷新) */
  private editedFetching: Set<string> = new Set();
  /** 用户名缓存 (userId→姓名, 回复引用块/发送者名共用), 上限 1000 */
  private userNameCache: Map<number, string> = new Map();
  /** getUserName 请求中集合: fromId → 等待回调列表 (并发去重, 同用户多行只发一次 RPC) */
  private userNamePending: Map<number, Array<(name: string) => void>> = new Map();
  /** 用户名代际 (userId→代数, 上限同 userNameCache): 改名 (updateUser) 时递增; 在途
   *  getUser 回写前校验, 防解析期间改名的旧名结果迟到回写缓存 (对齐 AvatarLoader.userGen 模式) */
  private userNameGen: Map<number, number> = new Map();
  /** 用户名代际基线 (全局单调递增, 仅 clear 时 +1): 未登记 key 的代际以基线兜底, 防切号后
   *  新账号解析与旧账号在途解析同取 0 (0==0 碰撞) 串写旧账号名字 (对齐 AvatarLoader.cacheEpoch) */
  private userNameEpoch: number = 0;
  /** updateUser 事件订阅回调 (改名 → 用户名缓存失效, 见 onUserUpdate; 绑定箭头函数保持 this) */
  private readonly onUserUpdateCb: (update: Record<string, Object>) => void =
    (update: Record<string, Object>): void => {
      this.onUserUpdate(update);
    };
  /** updateChatTitle 事件订阅回调 (群/频道改名 → 结算在途 getChat 等待者并递增代际,
   *  见 onChatTitleUpdate; 绑定箭头函数保持 this) */
  private readonly onChatTitleUpdateCb: (update: Record<string, Object>) => void =
    (update: Record<string, Object>): void => {
      this.onChatTitleUpdate(update);
    };

  /** 注入: History 原始消息数组引用 (非话题过滤视图 — 过滤会生成新数组, 元素替换/查找会失效) */
  private getRawMessages: () => TGMessage[];
  /** 注入: 当前会话 id 读取器 */
  private getDialogId: () => number;
  /** 注入: 数据变更通知回调 */
  private notify: () => void;

  constructor(
    getRawMessages: () => TGMessage[],
    getDialogId: () => number,
    notify: () => void,
  ) {
    this.getRawMessages = getRawMessages;
    this.getDialogId = getDialogId;
    this.notify = notify;
    // 用户名缓存失效订阅 (P1): updateUser 事件驱动改名实时生效 (与 Dialogs.ets updateUser 分支 /
    // AvatarLoader.invalidateUser 同一事件源; 本解析器为会话级常驻单例, 订阅随实例常驻 —
    // clear() 只清缓存不清订阅: 新账号 updateUser 作用于新缓存同样正确, 无串号风险)
    // 群名在途结算订阅 (A10): updateChatTitle 事件结算在途 getChat 等待者, 同一常驻语义
    TDLibService.getInstance().onUpdate(this.onUserUpdateCb);
    TDLibService.getInstance().onUpdate(this.onChatTitleUpdateCb);
  }

  /** 会话/账号重置: 清全部缓存与在途队列 (原 History.reset 中对应清理语义) */
  clear(): void {
    this.replyCache.clear();
    this.replyFetching.clear();
    this.replyFetchQueue = [];   // 排队补拉随会话重置作废 (在途项由竞态守卫自行丢弃)
    this.editedFetching.clear();
    this.userNameCache.clear();
    // 在途用户名解析等待者随会话重置作废 (旧 RPC 完成后 flush 对空表自然空转, 不回调旧会话 UI)
    this.userNamePending.clear();
    // 用户名代际保持递增单调而非清零 (对齐 AvatarLoader.reset): 清零后新账号解析与旧账号
    // 在途解析同取基线 0 (0==0 碰撞), 旧账号 getUser 迟到结果会串写新账号缓存
    this.userNameGen.forEach((v: number, k: number): void => {
      this.userNameGen.set(k, v + 1);
    });
    this.userNameEpoch++;
  }

  /** 缓存/去重键: 会话维度隔离, 防跨会话同 id 消息互相污染 (02-2/12-1) */
  private cacheKey(chatId: number, msgId: number): string {
    return chatId + ':' + msgId;
  }

  /** 批量解析当前列表所有消息的引用块 (首屏/翻页后调用)。
   *  补拉并发由 fetchReplySource → pumpReplyFetch 限流 (≤4 在途, 超限排队) */
  resolveAll(): void {
    for (const m of this.getRawMessages()) {
      this.resolveFor(m);
    }
  }

  /** 解析单条消息的引用块: 同会话 → 本地列表/缓存命中 → getMessage 补拉;
   *  跨会话引用 (replyToChatId ≠ 0, 指向源消息所属会话) → 跳过本地列表查找
   *  (数组属当前会话), 缓存 (chatId 维度) 命中或按目标会话补拉。
   *  判据为 ≠ 0 而非 > 0: replyToChatId 为群/频道 dialog-id 负编码 (mapper 原样透传,
   *  同 sender_chat_id 约定), 负值同样代表跨会话 — 旧 `> 0` 判据把负 id 跨会话引用
   *  当同会话处理, 本地查找/补拉错落当前会话 (R52-F010) */
  resolveFor(msg: TGMessage): void {
    if (msg.replyToMsgId <= 0 || msg.replyInfo !== undefined) return;
    // 引用源消息所属会话: 跨会话回复由 mapper 解析 reply_to.chat_id (02-2/12-1);
    // 同会话回复 replyToChatId = 0, chatId 回落当前会话, 本地列表可命中
    const chatId = msg.replyToChatId !== 0 ? msg.replyToChatId : this.getDialogId();
    // 本地列表命中仅限同会话 (原始消息数组属当前会话); 缓存命中不限于同会话 —
    // cacheKey 含 chatId (02-2/12-1, 跨会话补拉结果同样入缓存): 重复跨会话引用
    // (如讨论组多条评论回复同一频道帖, R49-F01 场景) 直接命中缓存, 不再重复
    // getMessage; 原实现缓存查找嵌套在同会话块内, 跨会话路径永不查缓存 (死代码)
    if (chatId === this.getDialogId()) {
      const local = this.getRawMessages().find((m: TGMessage): boolean => m.id === msg.replyToMsgId);
      if (local !== undefined) {
        this.fill(msg, local);
        return;
      }
    }
    const cachedKey = this.cacheKey(chatId, msg.replyToMsgId);
    const cached = this.replyCache.get(cachedKey);
    if (cached !== undefined) {
      // 命中后移到末位 (近似 LRU, 淘汰最久未使用而非最久插入)
      this.replyCache.delete(cachedKey);
      this.replyCache.set(cachedKey, cached);
      this.fill(msg, cached);
      return;
    }
    this.fetchReplySource(chatId, msg.replyToMsgId);
  }

  /** 用源消息填充引用块; 发送者名异步补齐后刷新。
   *  会话快照守卫: 异步回调期间切了会话则跳过写入/notify (防旧会话结果触发新会话 UI
   *  多余 fanout, 同 fetchReplySourceNow 的竞态判定约定, R52-F010) */
  private fill(msg: TGMessage, src: TGMessage): void {
    const snapshotId = this.getDialogId();
    // R63 N-1: Photo/Video 源消息内嵌微缩图 (minithumbnail data URI, 同步可得零下载)
    const wantThumb: boolean = src.mediaType === MessageType.Photo || src.mediaType === MessageType.Video;
    const info: TGReplyInfo = {
      msgId: src.id,
      userId: src.fromId,
      userName: this.cachedUserName(src.fromId),
      text: this.previewOf(src),
      mediaType: src.mediaType,
      thumbUri: wantThumb ? src.miniThumbUri : ''
    };
    msg.replyInfo = info;
    if (info.userName.length === 0) {
      this.resolveUserName(src.fromId, (name: string): void => {
        if (this.getDialogId() !== snapshotId) return;
        if (name.length > 0 && info.userName.length === 0) {
          info.userName = name;
          this.notify();
        }
      });
    }
  }

  /** 消息预览文本 (引用块/通知共用约定模板): 正文优先, 媒体显示类型标签。
   *  R52-F010: 降为 private — 全仓无外部消费方 (MessageRowService 钉选摘要仅注释
   *  提及"同款约定", 非调用本方法) */
  private previewOf(m: TGMessage): string {
    if (m.text.length > 0) {
      return m.text.length > 60 ? m.text.substring(0, 60) + '…' : m.text;
    }
    if (m.mediaCaption.length > 0) {
      return m.mediaCaption.length > 60 ? m.mediaCaption.substring(0, 60) + '…' : m.mediaCaption;
    }
    if (m.mediaType === MessageType.Sticker || m.mediaType === MessageType.AnimatedSticker) {
      return m.stickerEmoji.length > 0 ? m.stickerEmoji + ' ' + rs('stickers', '贴纸') : rs('stickers', '贴纸');
    }
    return mediaTypeLabel(m.mediaType);
  }

  /** 同步取发送者名 (本地缓存/会话列表命中), 未命中返回空串触发异步解析 */
  private cachedUserName(fromId: number): string {
    if (fromId > 0) {
      return this.userNameCache.get(fromId) ?? '';
    }
    if (fromId < 0) {
      const dlg = Dialogs.getInstance().getById(fromId);
      return dlg !== undefined ? dlg.title : '';
    }
    return '';
  }

  /** 同步取发送者名公开入口 (仅本地缓存/会话列表命中, miss 返回空串)。
   *  R49 F92 (B06-01): 通知正文发送者前缀 — 通知路径须即时 (不阻塞/不异步等 getUser),
   *  缓存未命中回落纯文本; UI 异步展示走 getUserName */
  getCachedUserName(fromId: number): string {
    return this.cachedUserName(fromId);
  }

  /** 公开入口: 异步解析用户名 (本地缓存命中即同步回调), 供 UI 组件 (如 MessageRow) 使用 */
  getUserName(fromId: number, cb: (name: string) => void): void {
    this.resolveUserName(fromId, cb);
  }

  private resolveUserName(fromId: number, cb: (name: string) => void): void {
    if (fromId === 0) {
      cb('');
      return;
    }
    if (fromId < 0) {
      const dlg = Dialogs.getInstance().getById(fromId);
      if (dlg !== undefined) {
        cb(dlg.title);
        return;
      }
      // 群/频道名去重: 同一会话多行并发只发一次 getChat
      const pending = this.userNamePending.get(fromId);
      if (pending !== undefined) {
        pending.push(cb);
        return;
      }
      this.userNamePending.set(fromId, [cb]);
      // 代际快照 (getChat 前取): 解析期间该会话收到 updateChatTitle (改名) → 响应可能携带
      // 旧标题, 结算前校验代际作废迟到旧结果 (对齐用户路径 getUser 代际守卫, A10)
      const gen = this.userNameGen.get(fromId) ?? this.userNameEpoch;
      TDLibService.getInstance().getChat(fromId).then((c: Record<string, Object>): void => {
        const title = ((c['title'] as string) ?? '');
        // 代际守卫: 解析期间改名 → 本结果可能携带旧标题, 不结算 (等待者已由
        // onChatTitleUpdate 用事件携带的新标题结算, flush 对空表自然空转)
        if ((this.userNameGen.get(fromId) ?? this.userNameEpoch) !== gen) return;
        this.flushUserNamePending(fromId, title);
      }).catch((): void => {
        // 代际守卫同样适用于失败路径 (配对缺口): 解析期间改名 → 事件已结算等待者
        // (flush 空转); 但若结算后等待者被新请求重建, 旧请求失败的空串会冲掉新等待者
        // (空串触发 fill 不写名, 该消息发送者名永久缺失) → 旧请求失败同样作废
        if ((this.userNameGen.get(fromId) ?? this.userNameEpoch) !== gen) return;
        this.flushUserNamePending(fromId, '');
      });
      return;
    }
    const hit = this.userNameCache.get(fromId);
    if (hit !== undefined && hit.length > 0) {
      cb(hit);
      return;
    }
    // 用户去重: 同一 fromId 已有在途请求则挂起等待, 不重复 getUser RPC
    const pending = this.userNamePending.get(fromId);
    if (pending !== undefined) {
      pending.push(cb);
      return;
    }
    this.userNamePending.set(fromId, [cb]);
    // 代际快照 (getUser 前取): 解析期间该用户收到 updateUser (改名) → 响应可能携带旧名,
    // 回写前校验代际, 作废迟到旧结果 (对齐 AvatarLoader.ensureUserAvatar 快照模式)
    const gen = this.userNameGen.get(fromId) ?? this.userNameEpoch;
    TDLibService.getInstance().getUser(fromId).then((u: Record<string, Object>): void => {
      const first = ((u['first_name'] as string) ?? '');
      const last = ((u['last_name'] as string) ?? '');
      const name = (first + ' ' + last).trim();
      // 代际守卫: 解析期间改名 → 本结果可能携带旧名, 不写缓存 (等待者已由 onUserUpdate
      // 用事件携带的新名结算, flush 对空表自然空转, 无需补发)
      if ((this.userNameGen.get(fromId) ?? this.userNameEpoch) !== gen) return;
      this.userNameCache.set(fromId, name);
      // 用户名缓存上限 (活跃大群用户数远超常规, 防无界增长)
      if (this.userNameCache.size > 1000) {
        const firstKey = this.userNameCache.keys().next();
        if (!firstKey.done) {
          this.userNameCache.delete(firstKey.value);
        }
      }
      this.flushUserNamePending(fromId, name);
    }).catch((): void => {
      // 代际守卫同样适用于失败路径 (配对缺口): 解析期间改名 → 事件已结算等待者
      // (flush 空转); 若结算后等待者被新请求重建, 旧请求失败的空串会冲掉新等待者
      // (空串触发 fill 不写名, 该消息发送者名永久缺失) → 旧请求失败同样作废
      if ((this.userNameGen.get(fromId) ?? this.userNameEpoch) !== gen) return;
      this.flushUserNamePending(fromId, '');
    });
  }

  /** 在途请求完成后: 广播结果给所有等待回调并清理 pending 表 */
  private flushUserNamePending(fromId: number, name: string): void {
    const waiters = this.userNamePending.get(fromId);
    if (waiters !== undefined) {
      this.userNamePending.delete(fromId);
      for (const w of waiters) {
        w(name);
      }
    }
  }

  /** updateUser 事件 → 用户名缓存失效 (P1 高优先: 原缓存无失效点, 仅 LRU 淘汰, 改名后
   *  消息行发送者名/通知前缀永久旧名; 同症状修复先例 Dialogs.ets typingSenderNames 失效)。
   *  比对公式与缓存写入一致 (first+last trim), 零额外 RPC 判定改名;
   *  在途解析持有旧代际 → 递增作废其迟到回写, 等待者直接用事件携带的新名结算 (免重复 RPC);
   *  引用块发送者名重填 — replyInfo.userName 在消息行渲染签名内 (HistoryDataSource.sigOf),
   *  变更 → 行键变 → 行重建 → 发送者名/引用预览同步刷新 (改名实时生效闭环) */
  private onUserUpdate(update: Record<string, Object>): void {
    if ((update['@type'] as string) !== 'updateUser') return;
    const usr = update['user'] as Record<string, Object> | undefined;
    if (usr === undefined || usr === null) return;
    const uid = (usr['id'] as number) ?? 0;
    if (uid <= 0) return;
    const first = ((usr['first_name'] as string) ?? '');
    const last = ((usr['last_name'] as string) ?? '');
    const newName = (first + ' ' + last).trim();
    const cached = this.userNameCache.get(uid);
    const renamed = cached !== undefined && cached !== newName;
    if (renamed) {
      this.userNameCache.delete(uid);   // 失效点: 旧名作废, 后续解析自然 get 新名 (懒自愈)
    }
    if (this.userNamePending.has(uid)) {
      // 在途 getUser 的响应可能携带改名前的旧名: 代际递增作废其回写 (见 resolveUserName
      // 代际守卫), 并用事件携带的新名直接结算等待者 — 新名权威且在手, 免重复 RPC
      this.putUserNameGen(uid);
      this.flushUserNamePending(uid, newName);
    }
    if (!renamed) return;
    // 本地可见数据同步: 引用块发送者名重填 (重填 miss 走本地列表/replyCache/补拉, 无残留旧名)
    let refilled = false;
    for (const m of this.getRawMessages()) {
      if (m.replyInfo !== undefined && m.replyInfo.userId === uid) {
        m.replyInfo = undefined;   // 旧名引用块作废
        this.resolveFor(m);
        refilled = true;
      }
    }
    if (refilled) {
      this.notify();
    }
  }

  /** updateChatTitle 事件 → 群/频道改名 (A10): 在途 getChat 响应可能携带旧标题, 代际递增
   *  作废其迟到结算 (见 resolveUserName 代际守卫), 并用事件携带的新标题直接结算等待者 —
   *  与 onUserUpdate 的 pending 结算分支同构 (新标题权威且在手, 免重复 getChat RPC)。
   *  不改 Dialogs 标题 (其自有 updateChatTitle 分支), 不重填已渲染引用块 (群改名对已渲染
   *  块的实时刷新属另一范围, 与现状一致; 下次解析经 Dialogs 缓存自然取新标题, 自愈) */
  private onChatTitleUpdate(update: Record<string, Object>): void {
    if ((update['@type'] as string) !== 'updateChatTitle') return;
    const chatId = (update['chat_id'] as number) ?? 0;
    if (chatId >= 0) return;   // 群/频道为负; 用户改名走 onUserUpdate
    if (!this.userNamePending.has(chatId)) return;   // 无在途 getChat 则无需结算
    const title = ((update['title'] as string) ?? '');
    this.putUserNameGen(chatId);
    this.flushUserNamePending(chatId, title);
  }

  /** 用户名代际递增 (有界: 上限同 userNameCache, 满淘汰最旧; 仅"改名且该用户有在途解析"
   *  时调用, 条目数远小于缓存, 长会话累积有界)。值以 epoch 为基线, 与 resolveUserName
   *  快照/回写判定同一基准 */
  private putUserNameGen(uid: number): void {
    if (this.userNameGen.size >= 1000 && !this.userNameGen.has(uid)) {
      // 上限淘汰跳过有在途解析的 key: 淘汰会令其代际值消失, 在途 getChat/getUser 的回写
      // 判定回落 epoch 基线而与快照不等 → 被误判"改名"作废, 等待者永不结算 (A10 守卫配对
      // 缺口: 守卫不变式是"代际变化 ⟺ 事件已结算", 淘汰打破该不变式)。全在途时暂不淘汰
      // (尺寸短暂越界, 在途等待者结算后下次 put 找到可淘汰项, 自愈回上限内)
      let evictKey: number | undefined = undefined;
      const it = this.userNameGen.keys();
      while (true) {
        const n = it.next();
        if (n.done) break;
        if (!this.userNamePending.has(n.value)) {
          evictKey = n.value;
          break;
        }
      }
      if (evictKey !== undefined) {
        this.userNameGen.delete(evictKey);
      }
    }
    this.userNameGen.set(uid, (this.userNameGen.get(uid) ?? this.userNameEpoch) + 1);
  }

  /** getMessage 补拉引用源消息 (去重+缓存上限 500), 完成后回填所有引用它的消息。
   *  @param chatId 源消息所属会话 (跨会话回复时来自 reply_to.chat_id, 02-2/12-1)
   *  并发限流: 超过 REPLY_FETCH_MAX_IN_FLIGHT 个在途时排队, 由 pumpReplyFetch 逐个补发 */
  private fetchReplySource(chatId: number, targetId: number): void {
    const key = this.cacheKey(chatId, targetId);
    if (chatId === 0 || this.replyFetching.has(key)) return;
    // P1-B1: 队列上限保护 — 超限丢弃最旧 (引用预览非关键路径, 防大群补拉饿死下载队列)
    if (this.replyFetchQueue.length >= HistoryReplyResolver.REPLY_FETCH_QUEUE_MAX) {
      const dropped = this.replyFetchQueue.shift();
      if (dropped !== undefined) {
        this.replyFetching.delete(this.cacheKey(dropped.chatId, dropped.targetId));
      }
    }
    this.replyFetching.add(key);
    // 入队会话快照: 记录发起补拉时所在会话 (展示引用消息的会话), 供 pump/完成回调做
    // 竞态判定 — 判据是"发起会话是否已切走", 而非"目标会话是否等于当前会话" (R49-F01:
    // 跨会话引用如讨论组评论频道帖, 目标会话恒≠当前会话, 旧判据误杀全部跨会话补拉)
    this.replyFetchQueue.push({ chatId, targetId, snapshotId: this.getDialogId() });
    this.pumpReplyFetch();
  }

  /** 引用源补拉并发泵: 在途 < 上限时从队列逐个补发 (完成/失败均释放槽位) */
  private pumpReplyFetch(): void {
    while (this.replyFetchInFlight < HistoryReplyResolver.REPLY_FETCH_MAX_IN_FLIGHT && this.replyFetchQueue.length > 0) {
      const job = this.replyFetchQueue.splice(0, 1)[0];
      const chatId = job.chatId;
      const targetId = job.targetId;
      const snapshotId = job.snapshotId;
      // 排队期间切了会话: 丢弃, 不占槽位 (结果对发起会话已无意义)。判据为「入队时
      // 所在会话」而非目标会话 — 跨会话引用 (讨论组评论频道帖) 目标会话恒≠当前会话,
      // 旧判据 `getDialogId() !== chatId` 会误杀全部跨会话补拉 (R49-F01)
      if (this.getDialogId() !== snapshotId) {
        this.replyFetching.delete(this.cacheKey(chatId, targetId));
        continue;
      }
      this.replyFetchInFlight++;
      this.fetchReplySourceNow(chatId, targetId, snapshotId);
    }
  }

  /** 实际发起 getMessage 补拉 (槽位已占用, 由 pumpReplyFetch 调度)。
   *  跨会话引用 (chatId 来自 reply_to.chat_id): getMessage 天然支持任意会话,
   *  仅需传对 chat_id — 之前恒用当前会话导致跨会话源消息补拉 400/错消息 (02-2/12-1)。
   *  @param snapshotId 入队时所在会话 (展示引用消息的会话), 完成回调竞态判定用 (R49-F01) */
  private fetchReplySourceNow(chatId: number, targetId: number, snapshotId: number): void {
    TDLibService.getInstance().getMessage(chatId, targetId).then((raw: Record<string, Object>): void => {
      this.replyFetchInFlight--;
      this.replyFetching.delete(this.cacheKey(chatId, targetId));
      this.pumpReplyFetch();   // 释放槽位 → 补发排队项
      // 竞态保护: 入队会话已切走则结果不再回填。判据为「入队时所在会话」而非目标会话 —
      // 跨会话引用目标会话恒≠当前会话, 旧判据 `getDialogId() !== chatId` 恒丢弃 (R49-F01)
      if (this.getDialogId() !== snapshotId) return;
      const src = tdMessageToTGMessage(raw, chatId);
      const key = this.cacheKey(chatId, targetId);
      this.replyCache.set(key, src);
      if (this.replyCache.size > 500) {
        const firstKey = this.replyCache.keys().next();
        if (!firstKey.done) {
          this.replyCache.delete(firstKey.value);
        }
      }
      let changed = false;
      for (const m of this.getRawMessages()) {
        // 回填条件: 引用目标消息 id 匹配, 且其目标会话与本补拉一致 — 防跨会话补拉结果
        // 误填充"恰好同 id 但引用本会话消息"的条目 (02-2/12-1)
        if (m.replyToMsgId === targetId && m.replyInfo === undefined) {
          const refChat = m.replyToChatId !== 0 ? m.replyToChatId : this.getDialogId();
          if (refChat !== chatId) continue;
          this.fill(m, src);
          changed = true;
        }
      }
      if (changed) {
        this.notify();
      }
    }).catch((): void => {
      this.replyFetchInFlight--;
      this.replyFetching.delete(this.cacheKey(chatId, targetId));
      this.pumpReplyFetch();   // 失败同样释放槽位
      // 补拉失败保持无引用块 (不影响消息本体显示)
    });
  }

  /** updateMessageEdited 后补拉完整消息替换本地 (复用 fetchReplySource 的去重模式)。
   *  编辑事件不带 message 对象, 不补拉则其他设备编辑后的文本/媒体内容永远显示旧版。 */
  refreshEdited(chatId: number, msgId: number): void {
    const key = this.cacheKey(chatId, msgId);   // 去重键含 chatId (R52-F010: 跨会话同 msgId 不冲突)
    if (this.editedFetching.has(key)) return;
    this.editedFetching.add(key);
    TDLibService.getInstance().getMessage(chatId, msgId).then((raw: Record<string, Object>): void => {
      this.editedFetching.delete(key);
      if (this.getDialogId() !== chatId) return;   // 竞态保护: 已切会话
      const arr = this.getRawMessages();
      const idx = arr.findIndex((m: TGMessage): boolean => m.id === msgId);
      if (idx < 0) return;   // 期间被删除/裁剪
      const full = tdMessageToTGMessage(raw, chatId);
      const cur = arr[idx];
      full.isEdited = true;
      if (full.editDate <= 0) {
        full.editDate = cur.editDate;
      }
      // 保留本地已解析的引用块与本地辅助状态 (翻译/转写, getMessage 不会带回)
      full.replyInfo = cur.replyInfo;
      full.translationText = cur.translationText;
      full.speechText = cur.speechText;
      // F07: 编辑后文本回填快照 (与 History.ets updateMessageEdited 消费点的
      // recordEditStart 配对成 (旧文本 → 新文本) 事件; getMessage 不带本地辅助态, 但
      // 编辑后的 text 是完整内容)。R55 fix-21: 补传媒体快照 — mediaOf(full) 无媒体返回
      // undefined, recordEditEnd 内部仅作缺省兜底 (Start 已带媒体时不覆盖)
      EditHistoryStore.getInstance().recordEditEnd(chatId, msgId, full.text, EditHistoryStore.mediaOf(full));
      // 回归14 P2: 保留本地已读/发送状态 (mapper 从不设 isRead/status, 替换后已读勾勾
      // 会从蓝色 ✓✓ 回退为灰色 ✓; 编辑不推进已读游标, 恢复仅靠下次 updateChatReadOutbox)
      full.isRead = cur.isRead;
      full.status = cur.status;
      full.speechState = cur.speechState;
      arr[idx] = full;
      // R52-F010 (P2-2): 源消息被编辑后同步刷新引用缓存与已回填的引用条预览 —
      // 否则 replyCache 存旧文本, 会话期内引用预览恒旧
      const srcKey = this.cacheKey(chatId, msgId);
      if (this.replyCache.has(srcKey)) {
        this.replyCache.delete(srcKey);
        this.replyCache.set(srcKey, full);   // 保持 LRU "命中移末位" 约定
      }
      for (const m of this.getRawMessages()) {
        const refChat = m.replyToChatId !== 0 ? m.replyToChatId : this.getDialogId();
        if (m.replyToMsgId === msgId && refChat === chatId && m.replyInfo !== undefined) {
          this.fill(m, full);   // 重填预览 (发送者名缓存命中, 不重复 RPC)
        }
      }
      this.resolveFor(full);
      this.notify();
    }).catch((): void => {
      this.editedFetching.delete(key);
      // 补拉失败保持乐观 editDate 标记 (内容下次 update 再刷新)
    });
  }
}

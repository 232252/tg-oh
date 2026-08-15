// 待发送队列持久化服务 (P0 46-2: 离线消息队列不持久)
// - 背景: 断网/客户端超时时 sendMessage 请求留在 TDLib 内部队列, 但失败占位 (负 id) 纯内存,
//   进程被杀/重启后丢失, 用户对"是否已发出"的认知失真 (feature-46 §7-2; PC 端 HistoryItem 有 DB pending 持久化)。
// - 职责: 把待发送消息的发送载荷 (含方法名 method) 落盘; 断线恢复/重启后由发送链
//   (History.ets sendText/sendMediaPath 等, 46-1 联动, 见 report-R8-fix-outbox.md 第 6 节)
//   原样回放 TDLibService.send(item.method, payload), 成功 remove / 失败 markFailed。
// - 存储: AppConfig 通用 KV (preferences putSync)。与 AppConfig 同生命周期:
//   AppConfig.init 已在 EntryAbility 启动完成 (EntryAbility.ets:363); getSync 惰性加载,
//   队列可用性不依赖调用时序。偏好写失败静默降级为内存队列 (与旧行为一致, 不阻断发送链路)。
// - 多账号: 条目携带 accountIndex (TDLibClient.index), 单 key 合并存储, clear 按账号过滤。
import { Logger } from '../system/Logger';
import { AppConfig } from './AppConfig';

/** 单条待发送消息 (发送链回放单位) */
const L: Logger = Logger.module('PendingOutbox');
export interface PendingOutboxItem {
  /** 队列内唯一 id (服务生成, ob<ts>_<rand>) */
  id: string;
  /** 账号序号 (TDLibClient.index, 多账号队列合并存储时区分归属) */
  accountIndex: number;
  /** 目标会话 id */
  chatId: number;
  /** 话题线程 id (0=非话题; sendMessage topic_id 载荷同字段) */
  topicId: number;
  /** 入队时间戳 (ms) */
  createdAt: number;
  /** 已回放尝试次数 (发送链 markFailed 累加; 回放策略按此决定重试上限) */
  attempts: number;
  /** 最近一次失败原因 (可读, 供 UI 提示与诊断) */
  lastError: string;
  /** 发送方法名 (sendMessage/sendMessageAlbum/其余; 回放按此分发 — R48 B01: 相册载荷
   *  input_message_contents 复数, 若硬编码回放 sendMessage 必 400, 离线挂起/失败重放即丢消息) */
  method: string;
  /** 发送方法对应载荷 (sendMessage: chat_id/input_message_content; sendMessageAlbum:
   *  chat_id/input_message_contents/options 等; 回放 = TDLibService.send(method, payload), 无需重建) */
  payload: Record<string, Object | null>;
}

/** 队列条数软上限 (超限仅告警不丢弃 —— 丢弃会丢消息, 宁可持久化体积增大) */
const MAX_ITEMS: number = 200;

/** 落盘快照结构 (v=版本号, items=全量队列; ArkTS 对象字面量需显式接口) */
interface OutboxSnapshot {
  v: number;
  items: PendingOutboxItem[];
}

export class PendingOutbox {
  private static instance: PendingOutbox;
  private queue: PendingOutboxItem[] = [];
  private loaded: boolean = false;
  private listeners: Array<(count: number) => void> = [];

  static getInstance(): PendingOutbox {
    if (!PendingOutbox.instance) {
      PendingOutbox.instance = new PendingOutbox();
    }
    return PendingOutbox.instance;
  }

  /** 显式预热加载 (EntryAbility 可在 AppConfig.init 后调用; 不调用则由首次访问惰性加载) */
  load(): void {
    this.ensureLoaded();
  }

  /** 惰性加载: 从 AppConfig KV 恢复全量队列; 损坏/版本不符回退空队列 (不阻断启动) */
  private ensureLoaded(): void {
    if (this.loaded) return;
    this.loaded = true;
    try {
      const raw = AppConfig.getInstance().getOutboxQueue();
      if (raw.length === 0) return;
      const parsed = JSON.parse(raw) as Record<string, Object>;
      const ver = parsed['v'] as number;
      if (ver !== 1) {
        L.warn('PendingOutbox 存储版本不符, 弃用: v=%{public}s', String(ver));
        return;
      }
      const items = parsed['items'] as Record<string, Object>[];
      const list: PendingOutboxItem[] = [];
      for (const r of items) {
        // 字段级提取校验 (与 AccountManager.loadRegistry 同模式); 损坏条目跳过, 不整单回退
        const chatId = r['chatId'] as number;
        const payload = r['payload'] as Record<string, Object | null> | undefined;
        if (typeof chatId !== 'number' || chatId === 0) continue;   // 无有效会话的条目丢弃
        if (payload === undefined || payload === null) continue;    // 无载荷条目丢弃
        // R49 F63: 旧 v1 存档条目无 method 字段 → 按载荷形态推断 (载荷含复数键
        // input_message_contents = sendMessageAlbum 相册载荷; 否则 sendMessage)
        const rawMethod = String(r['method'] ?? '');
        const payloadMulti = payload['input_message_contents'] !== undefined && payload['input_message_contents'] !== null;
        const method = rawMethod.length > 0 ? rawMethod : (payloadMulti ? 'sendMessageAlbum' : 'sendMessage');
        list.push({
          id: String(r['id'] ?? ''),
          accountIndex: r['accountIndex'] as number,
          chatId: chatId,
          topicId: r['topicId'] as number,
          createdAt: r['createdAt'] as number,
          attempts: r['attempts'] as number,
          lastError: String(r['lastError'] ?? ''),
          method: method,
          payload: payload,
        });
      }
      this.queue = list;
      if (list.length > 0) {
        L.info('PendingOutbox 恢复 %{public}d 条待发送', list.length);
      }
    } catch (e) {
      this.queue = [];
      L.warn('PendingOutbox 加载失败回退空队列: %{public}s', JSON.stringify(e));
    }
  }

  /** 入队一条待发送 (method=发送方法名, payload=该方法对应载荷, 含 chat_id)。返回 item id;
   *  ''=载荷非法未入队。
   *  去重 (R53 P2-2): R52 F083 曾引入"发送实例级去重" (dedupKey 通道), 但全仓唯一调用方
   *  History.sendWithOutbox 从未传值 (6 参签名 5 参调用), 实例去重分支实际不可达 — 已删除该通道。
   *  现行为: 载荷相同仅告警不吞 (用户连发相同文本不丢消息; 疑似双路径由 History 层
   *  sessionOutboxIds/payloadSignature 主去重层 + update 事件收敛出队) */
  enqueue(accountIndex: number, chatId: number, payload: Record<string, Object | null>, topicId: number = 0,
    method: string = 'sendMessage'): string {
    this.ensureLoaded();
    if (chatId === 0) return '';
    const payloadJson = JSON.stringify(payload);
    // R52 F083 (P1): 载荷级判重误吞连发相同文本已修 — 原实现按载荷 JSON 判重, 离线挂起场景下
    // 用户连发两条相同文本 (TDLib 每次 sendMessage 生成独立消息), 第二条命中 dup 被静默吞掉,
    // 且挂起项未移除前重发仍被吞 — 回放只发一条, 消息丢失; 载荷级判重无法区分"同一次发送
    // 双路径"与"两次独立发送"。现: 不判重不吞, 载荷相同仅告警 (疑似双路径由 update 事件收敛出队)。
    // 告警比较含 accountIndex (R28-N3: 跨账号同载荷须隔离, 防跨账号误报)
    const same = this.queue.find((it: PendingOutboxItem): boolean =>
      it.accountIndex === accountIndex && JSON.stringify(it.payload) === payloadJson);
    if (same !== undefined) {
      // 载荷相同: 无法区分"同一次发送双路径"与"用户连发相同内容",
      // 不吞消息, 仅告警供诊断 (消息完整性优先于去重)
      L.warn('PendingOutbox 载荷相同条目已存在(不吞, 继续入队): %{public}s', same.id);
    }
    if (this.queue.length >= MAX_ITEMS) {
      L.warn('PendingOutbox 队列达软上限 %{public}d, 继续入队', MAX_ITEMS);
    }
    const id = 'ob' + Date.now().toString() + '_' + Math.floor(Math.random() * 1000000).toString();
    const item: PendingOutboxItem = {
      id: id,
      accountIndex: accountIndex,
      chatId: chatId,
      topicId: topicId,
      createdAt: Date.now(),
      attempts: 0,
      lastError: '',
      method: method,
      payload: payload,
    };
    this.queue.push(item);
    this.persist();
    this.emit();
    L.info('PendingOutbox 入队(acct %{public}d, chat %{public}d): %{public}s',
      accountIndex, chatId, id);
    return id;
  }

  /** 移除一条 (发送成功/用户删除待发项)。返回是否命中。 */
  remove(id: string): boolean {
    this.ensureLoaded();
    const idx = this.queue.findIndex((it: PendingOutboxItem): boolean => it.id === id);
    if (idx < 0) return false;
    this.queue.splice(idx, 1);
    this.persist();
    this.emit();
    return true;
  }

  /** 回放失败登记 (累加 attempts 并记录原因)。返回是否命中。 */
  markFailed(id: string, error: string): boolean {
    this.ensureLoaded();
    const item = this.queue.find((it: PendingOutboxItem): boolean => it.id === id);
    if (item === undefined) return false;
    item.attempts += 1;
    item.lastError = error;
    this.persist();
    return true;
  }

  /** 按账号取全部待发项 (回放用; 返回副本, 修改不影响队列) */
  getByAccount(accountIndex: number): PendingOutboxItem[] {
    this.ensureLoaded();
    return this.queue.filter((it: PendingOutboxItem): boolean => it.accountIndex === accountIndex);
  }

  /** 全部待发项 (副本) */
  getAll(): PendingOutboxItem[] {
    this.ensureLoaded();
    return this.queue.slice();
  }

  /** 待发总数 */
  count(): number {
    this.ensureLoaded();
    return this.queue.length;
  }

  /** 清空指定账号队列 (登出清理时调用; 其他账号队列不受影响) */
  clear(accountIndex: number): void {
    this.ensureLoaded();
    const before = this.queue.length;
    this.queue = this.queue.filter((it: PendingOutboxItem): boolean => it.accountIndex !== accountIndex);
    if (this.queue.length !== before) {
      this.persist();
      this.emit();
    }
  }

  /** 队列变化订阅 (发送角标/提示消费); 返回退订函数 */
  onChange(cb: (count: number) => void): () => void {
    this.listeners.push(cb);
    return (): void => {
      const idx = this.listeners.indexOf(cb);
      if (idx >= 0) this.listeners.splice(idx, 1);
    };
  }

  /** 落盘: 全量队列序列化经 AppConfig KV 写入。
   *  putSync 同步写内存保证同 key 写序 (后写覆盖先写, 不依赖异步 put 完成时序),
   *  flush 异步落盘失败静默 (队列内存可重建, 偏好写失败不应抛给发送链路) */
  private persist(): void {
    const snapshot: OutboxSnapshot = { v: 1, items: this.queue };
    AppConfig.getInstance().setOutboxQueue(JSON.stringify(snapshot));
  }

  private emit(): void {
    const count = this.queue.length;
    for (const cb of this.listeners) {
      try {
        cb(count);
      } catch (e) {
        // 单个监听器异常不影响其余通知
      }
    }
  }
}

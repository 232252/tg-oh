/**
 * EntityStore — user/chat/message/基本群/超级群 的内存真相 (文档 §3.3)
 *
 * 职责: 统一实体缓存。UI 要展示的字段从这里投影成 DTO。
 * 消费 UpdateHub 推来的 updateUser/updateNewChat/updateBasicGroup/updateSupergroup/updateSecretChat,
 * 在任何 id 被业务看见之前已进缓存 (文档 §3.2 合同)。
 *
 * 对外 API (文档 §3.3):
 * - getSnapshot(id): 同步读缓存快照 (未命中返回 undefined)
 * - observeUser(id, cb) / observeChat(id, cb): 监听实体变化
 * - ensureUser(id) / ensureChat(id): 缓存优先, 未命中经 TdBridge 发 RPC 拉取并存缓存
 * - putUser(raw) / putChat(raw): Facade 拉取后存入缓存
 *
 * 禁令 (文档 §3.3):
 * - 禁止提供 getUserFromTdLib 给 UI (UI 不直发 RPC; ensureUser 是 L2 内部能力)
 * - 聊天列表排序只用 TdLib 给的 (position.order, chat.id), 自己算时间排序是错的
 * - 消息按 message_id 降序; 分页只调 getChatHistory, from_message_id 用已有最后一条
 *
 * 与现有 Dialogs.ets 的关系:
 * 阶段A: EntityStore 与现有 Dialogs.__tdUser/__tdChat 挂载式存储并存。
 * 阶段G: 各调用点迁移到 EntityStore.getSnapshot 后, 移除挂载字段。
 */
import { TdBridge, TdRawEvent } from '../bridge/TdBridge';
import { UpdateHub } from '../network/UpdateHub';
import { Logger } from '../system/Logger';

const L: Logger = Logger.module('EntityStore');

/** 实体变化监听器 */
export type EntityListener = () => void;

/**
 * 统一实体缓存。单例。
 * 缓存 raw TdLib 对象 (Record<string, Object>); DTO 映射由 Facade 层负责。
 */
export class EntityStore {
  private static inst: EntityStore | null = null;

  // 实体缓存: id → raw TdLib 对象
  private users: Map<number, TdRawEvent> = new Map();
  private chats: Map<number, TdRawEvent> = new Map();
  private basicGroups: Map<number, TdRawEvent> = new Map();
  private supergroups: Map<number, TdRawEvent> = new Map();
  private secretChats: Map<number, TdRawEvent> = new Map();

  // 消息缓存: chatId → (messageId → raw message) (文档 §3.3: 消息按 message_id 降序投影)
  private messages: Map<number, Map<number, TdRawEvent>> = new Map();
  // 聊天列表顺序: chatId 按 chatPosition.order 降序 (文档 §3.3: 列表排序只用 TdLib 给的 order)
  private chatOrder: number[] = [];

  // 实体变化监听: id → listeners
  private userListeners: Map<number, Set<EntityListener>> = new Map();
  private chatListeners: Map<number, Set<EntityListener>> = new Map();
  private messageListeners: Map<number, Set<EntityListener>> = new Map();
  // 聊天列表变化监听 (observeChatList)
  private chatListListeners: Set<EntityListener> = new Set();

  // 正在拉取的实体 (防并发重复 RPC): id → Promise
  private pendingUsers: Map<number, Promise<TdRawEvent | undefined>> = new Map();
  private pendingChats: Map<number, Promise<TdRawEvent | undefined>> = new Map();

  // UpdateHub 取消函数集合
  private unsubs: Array<() => void> = [];
  private started: boolean = false;

  private constructor() {}

  static get(): EntityStore {
    if (EntityStore.inst === null) {
      EntityStore.inst = new EntityStore();
    }
    return EntityStore.inst;
  }

  /**
   * 启动: 向 UpdateHub 注册 update 处理器。
   * 应在 UpdateHub.start() 之后调用。幂等。
   */
  start(): void {
    if (this.started) {
      return;
    }
    this.started = true;
    const hub: UpdateHub = UpdateHub.get();
    // 文档 §3.2: updateUser/updateNewChat/updateBasicGroup/updateSupergroup/updateSecretChat
    // 在任何 id 被业务看见之前已经进 Store
    this.unsubs.push(hub.register('updateUser', (e: TdRawEvent): void => this.onUpdateUser(e)));
    this.unsubs.push(hub.register('updateNewChat', (e: TdRawEvent): void => this.onUpdateNewChat(e)));
    this.unsubs.push(hub.register('updateBasicGroup', (e: TdRawEvent): void => this.onUpdateBasicGroup(e)));
    this.unsubs.push(hub.register('updateSupergroup', (e: TdRawEvent): void => this.onUpdateSupergroup(e)));
    this.unsubs.push(hub.register('updateSecretChat', (e: TdRawEvent): void => this.onUpdateSecretChat(e)));
    // 消息与列表 (文档 §3.3: observeChatList / observeMessages 的数据源)
    this.unsubs.push(hub.register('updateNewMessage', (e: TdRawEvent): void => this.onUpdateNewMessage(e)));
    this.unsubs.push(hub.register('updateMessageEdited', (e: TdRawEvent): void => this.onUpdateMessageEdited(e)));
    this.unsubs.push(hub.register('updateMessageSendSucceeded', (e: TdRawEvent): void => this.onUpdateMessageSendSucceeded(e)));
    this.unsubs.push(hub.register('updateDeleteMessages', (e: TdRawEvent): void => this.onUpdateDeleteMessages(e)));
    this.unsubs.push(hub.register('updateChatPosition', (e: TdRawEvent): void => this.onUpdateChatPosition(e)));
    L.info('EntityStore started');
  }

  /** 停止: 取消所有 UpdateHub 注册 (销毁/测试用) */
  stop(): void {
    this.unsubs.forEach((u: () => void): void => u());
    this.unsubs = [];
    this.started = false;
    L.info('EntityStore stopped');
  }

  // ── update 处理 (文档 §3.2: 按序进 Store) ──

  private onUpdateUser(event: TdRawEvent): void {
    const user: TdRawEvent | undefined = event['user'] as TdRawEvent | undefined;
    if (user === undefined) {
      return;
    }
    const id: number = (user['id'] as number) ?? 0;
    if (id === 0) {
      return;
    }
    this.users.set(id, user);
    this.notifyUser(id);
  }

  private onUpdateNewChat(event: TdRawEvent): void {
    const chat: TdRawEvent | undefined = event['chat'] as TdRawEvent | undefined;
    if (chat === undefined) {
      return;
    }
    const id: number = (chat['id'] as number) ?? 0;
    if (id === 0) {
      return;
    }
    this.chats.set(id, chat);
    this.notifyChat(id);
  }

  private onUpdateBasicGroup(event: TdRawEvent): void {
    const group: TdRawEvent | undefined = event['basic_group'] as TdRawEvent | undefined;
    if (group === undefined) {
      return;
    }
    const id: number = (group['id'] as number) ?? 0;
    if (id === 0) {
      return;
    }
    this.basicGroups.set(id, group);
  }

  private onUpdateSupergroup(event: TdRawEvent): void {
    const group: TdRawEvent | undefined = event['supergroup'] as TdRawEvent | undefined;
    if (group === undefined) {
      return;
    }
    const id: number = (group['id'] as number) ?? 0;
    if (id === 0) {
      return;
    }
    this.supergroups.set(id, group);
  }

  private onUpdateSecretChat(event: TdRawEvent): void {
    const sc: TdRawEvent | undefined = event['secret_chat'] as TdRawEvent | undefined;
    if (sc === undefined) {
      return;
    }
    const id: number = (sc['id'] as number) ?? 0;
    if (id === 0) {
      return;
    }
    this.secretChats.set(id, sc);
  }

  private onUpdateNewMessage(event: TdRawEvent): void {
    const msg: TdRawEvent | undefined = event['message'] as TdRawEvent | undefined;
    if (msg === undefined) {
      return;
    }
    this.putMessage(msg);
  }

  private onUpdateMessageEdited(event: TdRawEvent): void {
    const msg: TdRawEvent | undefined = event['message'] as TdRawEvent | undefined;
    if (msg === undefined) {
      return;
    }
    this.putMessage(msg);
  }

  /** 临时 id → 正式 id: 删除旧键 (文档 §4 坑: VM 换 key, 列表不闪成两条) */
  private onUpdateMessageSendSucceeded(event: TdRawEvent): void {
    const msg: TdRawEvent | undefined = event['message'] as TdRawEvent | undefined;
    const oldId: number = (event['old_message_id'] as number) ?? 0;
    if (msg === undefined) {
      return;
    }
    const chatId: number = (msg['chat_id'] as number) ?? 0;
    const newId: number = (msg['id'] as number) ?? 0;
    if (chatId === 0 || newId === 0) {
      return;
    }
    const chatMsgs: Map<number, TdRawEvent> | undefined = this.messages.get(chatId);
    if (chatMsgs !== undefined && oldId !== 0 && oldId !== newId) {
      chatMsgs.delete(oldId);
    }
    this.putMessage(msg);
  }

  private onUpdateDeleteMessages(event: TdRawEvent): void {
    const chatId: number = (event['chat_id'] as number) ?? 0;
    const ids: Object | undefined = event['message_ids'];
    if (chatId === 0 || ids === undefined) {
      return;
    }
    const chatMsgs: Map<number, TdRawEvent> | undefined = this.messages.get(chatId);
    if (chatMsgs === undefined) {
      return;
    }
    const idArr: Object[] = ids as Object[];
    for (const o of idArr) {
      chatMsgs.delete(o as number);
    }
    this.notifyMessages(chatId);
  }

  /** updateChatPosition: 维护 chatOrder (文档 §3.3: 列表排序只用 TdLib 给的 order) */
  private onUpdateChatPosition(event: TdRawEvent): void {
    const chatId: number = (event['chat_id'] as number) ?? 0;
    const position: TdRawEvent | undefined = event['position'] as TdRawEvent | undefined;
    if (chatId === 0) {
      return;
    }
    // 只处理主列表位 (chatListMain); 归档位 (chatListArchive) 不进主列表
    const list: TdRawEvent | undefined = position !== undefined ?
      position['list'] as TdRawEvent | undefined : undefined;
    if (list !== undefined && list['@type'] === 'chatListArchive') {
      return;
    }
    const order: string = position !== undefined ? (position['order'] as string) ?? '' : '';
    if (order.length === 0) {
      // order 为空 = 从列表移除
      const idx: number = this.chatOrder.indexOf(chatId);
      if (idx >= 0) {
        this.chatOrder.splice(idx, 1);
        this.notifyChatList();
      }
      return;
    }
    const idx: number = this.chatOrder.indexOf(chatId);
    if (idx >= 0) {
      this.chatOrder.splice(idx, 1);
    }
    // 插入: order 大者靠前 (TdLib 语义: order 降序 = 列表顺序)
    let insertAt: number = this.chatOrder.length;
    for (let i = 0; i < this.chatOrder.length; i++) {
      const other: TdRawEvent | undefined = this.chats.get(this.chatOrder[i]);
      const otherOrder: string = EntityStore.chatOrderOf(other);
      if (otherOrder.length > 0 && EntityStore.compareOrder(order, otherOrder) > 0) {
        insertAt = i;
        break;
      }
    }
    this.chatOrder.splice(insertAt, 0, chatId);
    this.notifyChatList();
  }

  /** 从 chat 对象的 positions 提取主列表位 order (chatPosition 可能滞后于 updateNewChat) */
  private static chatOrderOf(chat: TdRawEvent | undefined): string {
    if (chat === undefined) {
      return '';
    }
    const positions: Object | undefined = chat['positions'];
    if (positions === undefined) {
      return '';
    }
    for (const p of positions as Object[]) {
      const pRec: TdRawEvent = p as TdRawEvent;
      const list: TdRawEvent | undefined = pRec['list'] as TdRawEvent | undefined;
      if (list === undefined) {
        continue;
      }
      if ((list['@type'] as string) === 'chatListMain') {
        return (pRec['order'] as string) ?? '';
      }
    }
    return '';
  }

  /** 64 位十进制大数比较 (chatPosition.order 为 int64 字符串): 先比长度, 等长按字典序 */
  private static compareOrder(a: string, b: string): number {
    if (a.length !== b.length) {
      return a.length - b.length;
    }
    if (a === b) {
      return 0;
    }
    return a < b ? -1 : 1;
  }

  /** 存入消息缓存 + 通知观察者 */
  private putMessage(msg: TdRawEvent): void {
    const chatId: number = (msg['chat_id'] as number) ?? 0;
    const msgId: number = (msg['id'] as number) ?? 0;
    if (chatId === 0 || msgId === 0) {
      return;
    }
    let chatMsgs: Map<number, TdRawEvent> | undefined = this.messages.get(chatId);
    if (chatMsgs === undefined) {
      chatMsgs = new Map<number, TdRawEvent>();
      this.messages.set(chatId, chatMsgs);
    }
    chatMsgs.set(msgId, msg);
    this.notifyMessages(chatId);
  }

  // ── 快照读取 (文档 §3.3: getSnapshot) ──

  /** 获取 user 快照 (raw TdLib user 对象); 未命中返回 undefined */
  getUser(id: number): TdRawEvent | undefined {
    return this.users.get(id);
  }

  /** 获取 chat 快照 (raw TdLib chat 对象); 未命中返回 undefined */
  getChat(id: number): TdRawEvent | undefined {
    return this.chats.get(id);
  }

  /** 获取 basicGroup 快照 */
  getBasicGroup(id: number): TdRawEvent | undefined {
    return this.basicGroups.get(id);
  }

  /** 获取 supergroup 快照 */
  getSupergroup(id: number): TdRawEvent | undefined {
    return this.supergroups.get(id);
  }

  /** 获取 secretChat 快照 */
  getSecretChat(id: number): TdRawEvent | undefined {
    return this.secretChats.get(id);
  }

  // ── 主动拉取 (L2 内部能力, UI 不直调) ──

  /**
   * 确保 user 在缓存中: 缓存命中直接返回; 未命中经 TdBridge 发 getUser RPC。
   * 防并发: 同一 id 并发调用只发一次 RPC。
   * 文档 §3.3 理想: update 已推送, 无需 RPC; 日志标注 cache miss 以便优化。
   */
  async ensureUser(id: number): Promise<TdRawEvent | undefined> {
    const cached: TdRawEvent | undefined = this.users.get(id);
    if (cached !== undefined) {
      return cached;
    }
    const pending: Promise<TdRawEvent | undefined> | undefined = this.pendingUsers.get(id);
    if (pending !== undefined) {
      return pending;
    }
    L.info('user cache miss id=%{public}d (fetching via getUser)', id);
    const p: Promise<TdRawEvent | undefined> = TdBridge.get().sendCommand('getUser', { 'user_id': id })
      .then((user: TdRawEvent): TdRawEvent => {
        this.users.set(id, user);
        this.notifyUser(id);
        return user;
      })
      .catch((e: Object): undefined => {
        L.warn('getUser failed id=%{public}d: %{public}s', id, String(e));
        return undefined;
      })
      .finally((): void => {
        this.pendingUsers.delete(id);
      });
    this.pendingUsers.set(id, p);
    return p;
  }

  /**
   * 确保 chat 在缓存中: 缓存命中直接返回; 未命中经 TdBridge 发 getChat RPC。
   */
  async ensureChat(id: number): Promise<TdRawEvent | undefined> {
    const cached: TdRawEvent | undefined = this.chats.get(id);
    if (cached !== undefined) {
      return cached;
    }
    const pending: Promise<TdRawEvent | undefined> | undefined = this.pendingChats.get(id);
    if (pending !== undefined) {
      return pending;
    }
    L.info('chat cache miss id=%{public}d (fetching via getChat)', id);
    const p: Promise<TdRawEvent | undefined> = TdBridge.get().sendCommand('getChat', { 'chat_id': id })
      .then((chat: TdRawEvent): TdRawEvent => {
        this.chats.set(id, chat);
        this.notifyChat(id);
        return chat;
      })
      .catch((e: Object): undefined => {
        L.warn('getChat failed id=%{public}d: %{public}s', id, String(e));
        return undefined;
      })
      .finally((): void => {
        this.pendingChats.delete(id);
      });
    this.pendingChats.set(id, p);
    return p;
  }

  // ── Facade 存入 (拉取结果存缓存) ──

  /** Facade 拉取 user 后存入缓存 */
  putUser(user: TdRawEvent): void {
    const id: number = (user['id'] as number) ?? 0;
    if (id === 0) {
      return;
    }
    this.users.set(id, user);
    this.notifyUser(id);
  }

  /** Facade 拉取 chat 后存入缓存 */
  putChat(chat: TdRawEvent): void {
    const id: number = (chat['id'] as number) ?? 0;
    if (id === 0) {
      return;
    }
    this.chats.set(id, chat);
    this.notifyChat(id);
  }

  // ── 监听 (文档 §3.3: observeChat 等) ──

  /** 监听 user 变化。返回取消函数。 */
  observeUser(id: number, listener: EntityListener): () => void {
    let set: Set<EntityListener> | undefined = this.userListeners.get(id);
    if (set === undefined) {
      set = new Set<EntityListener>();
      this.userListeners.set(id, set);
    }
    set.add(listener);
    return (): void => {
      const s: Set<EntityListener> | undefined = this.userListeners.get(id);
      if (s !== undefined) {
        s.delete(listener);
        if (s.size === 0) {
          this.userListeners.delete(id);
        }
      }
    };
  }

  /** 监听 chat 变化。返回取消函数。 */
  observeChat(id: number, listener: EntityListener): () => void {
    let set: Set<EntityListener> | undefined = this.chatListeners.get(id);
    if (set === undefined) {
      set = new Set<EntityListener>();
      this.chatListeners.set(id, set);
    }
    set.add(listener);
    return (): void => {
      const s: Set<EntityListener> | undefined = this.chatListeners.get(id);
      if (s !== undefined) {
        s.delete(listener);
        if (s.size === 0) {
          this.chatListeners.delete(id);
        }
      }
    };
  }

  // ── 聊天列表 / 消息 (文档 §3.3: observeChatList / observeMessages) ──

  /**
   * 聊天列表观察者 (主列表, 按 chatPosition.order 降序, 文档 §3.3)。
   * 注册时立即回调一次当前列表。
   * @returns 取消函数
   */
  observeChatList(listener: EntityListener): () => void {
    this.chatListListeners.add(listener);
    try {
      listener();
    } catch (e) {
      L.warn('chatList listener 初始回调异常: %{public}s', String(e));
    }
    return (): void => {
      this.chatListListeners.delete(listener);
    };
  }

  /** 当前主列表 chatId 数组 (按 position.order 降序, 文档 §3.3 验收: 不用 getChats 自己拼) */
  getChatList(): number[] {
    return this.chatOrder.slice();
  }

  /**
   * 消息观察者 (chatId)。注册时立即回调一次当前消息集。
   * @returns 取消函数
   */
  observeMessages(chatId: number, listener: EntityListener): () => void {
    let set: Set<EntityListener> | undefined = this.messageListeners.get(chatId);
    if (set === undefined) {
      set = new Set<EntityListener>();
      this.messageListeners.set(chatId, set);
    }
    set.add(listener);
    try {
      listener();
    } catch (e) {
      L.warn('messages listener 初始回调异常: %{public}s', String(e));
    }
    return (): void => {
      const s: Set<EntityListener> | undefined = this.messageListeners.get(chatId);
      if (s !== undefined) {
        s.delete(listener);
        if (s.size === 0) {
          this.messageListeners.delete(chatId);
        }
      }
    };
  }

  /**
   * chatId 的消息数组 (message_id 降序, 文档 §3.3)。
   * 只含 updateNewMessage 推来的消息 (历史分页由 History 数据源负责)。
   */
  getMessages(chatId: number): TdRawEvent[] {
    const chatMsgs: Map<number, TdRawEvent> | undefined = this.messages.get(chatId);
    if (chatMsgs === undefined) {
      return [];
    }
    const ids: number[] = Array.from(chatMsgs.keys()).sort((a: number, b: number): number => b - a);
    const result: TdRawEvent[] = [];
    for (const id of ids) {
      const m: TdRawEvent | undefined = chatMsgs.get(id);
      if (m !== undefined) {
        result.push(m);
      }
    }
    return result;
  }

  /** 消息缓存条数 (诊断用) */
  messageCount(): number {
    let n: number = 0;
    this.messages.forEach((m: Map<number, TdRawEvent>): void => {
      n += m.size;
    });
    return n;
  }

  // ── 通知 ──

  private notifyMessages(chatId: number): void {
    const set: Set<EntityListener> | undefined = this.messageListeners.get(chatId);
    if (set !== undefined) {
      set.forEach((cb: EntityListener): void => {
        try {
          cb();
        } catch (e) {
          L.warn('messages listener 异常 chat=%{public}d: %{public}s', chatId, String(e));
        }
      });
    }
  }

  private notifyChatList(): void {
    this.chatListListeners.forEach((cb: EntityListener): void => {
      try {
        cb();
      } catch (e) {
        L.warn('chatList listener 异常: %{public}s', String(e));
      }
    });
  }

  private notifyUser(id: number): void {    const set: Set<EntityListener> | undefined = this.userListeners.get(id);
    if (set !== undefined) {
      set.forEach((cb: EntityListener): void => {
        try {
          cb();
        } catch (e) {
          L.warn('user listener 异常 id=%{public}d: %{public}s', id, String(e));
        }
      });
    }
  }

  private notifyChat(id: number): void {
    const set: Set<EntityListener> | undefined = this.chatListeners.get(id);
    if (set !== undefined) {
      set.forEach((cb: EntityListener): void => {
        try {
          cb();
        } catch (e) {
          L.warn('chat listener 异常 id=%{public}d: %{public}s', id, String(e));
        }
      });
    }
  }

  // ── 缓存管理 ──

  /** 缓存中的 user 数量 (诊断/测试用) */
  userCount(): number {
    return this.users.size;
  }

  /** 缓存中的 chat 数量 */
  chatCount(): number {
    return this.chats.size;
  }

  /** 清空缓存 (账号切换/登出用) */
  clear(): void {
    this.users.clear();
    this.chats.clear();
    this.basicGroups.clear();
    this.supergroups.clear();
    this.secretChats.clear();
    this.messages.clear();
    this.chatOrder = [];
    this.pendingUsers.clear();
    this.pendingChats.clear();
    L.info('EntityStore cleared');
  }
}

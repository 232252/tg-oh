/**
 * 编辑历史本地快照 (R54 F07 降级子集 + R55 fix-21 扩展: 媒体字段 + 本地持久化)
 *
 * TDLib 引擎不存在 getMessageEditHistory — td_api.h / td_api.tl 全仓 0 命中
 * (服务端编辑历史 API 已废弃, R48-a14 §4.3 / R53-41 §41-harmony-capability 多轮实证;
 * tdesktop/安卓官方客户端同样无"编辑历史查看", 仅显示"已编辑"标记)。
 * 故服务端侧无法获取历史版本, 本项目降级为"本进程会话内观察到的编辑时间线":
 * - recordEditStart: updateMessageEdited 到达时存档"编辑前文本"
 *   (History.ets:3300 消费点, refreshEdited 补拉替换之前, 本地仍是旧内容)
 * - recordEditEnd:   refreshEdited 补拉完整消息替换后回填"编辑后文本"
 *   (HistoryReply.ets:344 消费点), 形成 (时间, 旧文本 → 新文本) 事件对
 *
 * R55 fix-21 扩展:
 * - 媒体快照: EditHistoryEvent 新增可选 media (mediaType/mediaUrl/本地路径), 编辑
 *   媒体消息时记录内容快照; EditHistoryStore.mediaOf(msg) 从 TGMessage 提取。
 *   接线: recordEditStart/recordEditEnd 各增一个可选 media 参数 (默认 undefined,
 *   既有调用方零改动), 调用侧传 EditHistoryStore.mediaOf(tgMsg) 即可 — 两个调用点
 *   (History.ets:3314 / HistoryReply.ets:358) 属 R55 文件边界外, 由主代理合并轮补参。
 * - 本地持久化: 快照序列化写入 preferences 独立 KV store (tgoh_edit_history, 复用
 *   工程既有存储体系 — 同 AppConfig/CrashRecorder 模式, 不新建存储; 键按会话拆分
 *   eh_<chatId> + chat_keys 注册表, 重启后恢复)。容量: 单会话最多 MAX_ENTRIES_PER_CHAT
 *   条 (溢出丢弃最旧消息), 全表 MAX_ENTRIES 条 (插入序 LRU 淘汰, Map 迭代序 = 插入序)。
 *   存储初始化失败静默降级纯内存 (同 CrashRecorder 策略 — 持久化是增强, 不阻断
 *   编辑观察主链路); 面板对无本地事件的消息显示"仅本设备观察到 N 次编辑"空态提示。
 */
import { preferences } from '@kit.ArkData'; // KV 偏好存储: getPreferences 取实例, putSync/getSync 同步读写内存缓存, flush 显式落盘 (js-apis-data-preferences.md)
import { AppContext } from '../service/AppContext'; // 应用级 UIAbilityContext 持有者 (getContext() API12+ 弃用的进程级替代, EntryAbility 注入)
import { Logger } from '../system/Logger';
import { TGMessage, MessageType } from '../model/Models';
import { MediaStore } from './MediaStore'; // 本地路径查询 (getLocalPath(fileId): 已完成下载的 fileId → 路径, 未完成返回空串)

const L: Logger = Logger.module('EditHistoryStore');

/** 媒体快照 (R55 fix-21; 事件可选携带, 无媒体消息不填) */
export interface EditHistoryMedia {
  /** 媒体类型 (TGMessage.mediaType 枚举值 MessageType; 无媒体不填) */
  mediaType?: MessageType;
  /** 媒体 URL (TGMessage.mediaUrl, 远程引用; 展示缩略图/远程内容用) */
  mediaUrl?: string;
  /** 媒体本地路径 (MediaStore 已下载缓存 / 消息自带封面 mediaThumbPath; 空=本地未缓存) */
  mediaLocalPath?: string;
}

/** 单条编辑观察事件 (oldText/newText 任一为空串 = 该侧内容不可得; media 可选 = 媒体消息快照) */
export interface EditHistoryEvent {
  /** 编辑时间 (unix 秒, updateMessageEdited.edit_date) */
  date: number;
  /** 编辑前文本 (refreshEdited 替换前的本地快照) */
  oldText: string;
  /** 编辑后文本 (refreshEdited 补拉回填) */
  newText: string;
  /** 媒体快照 (R55 fix-21; 编辑发生时消息的媒体 — recordEditStart 优先, End 缺省兜底) */
  media?: EditHistoryMedia;
}

/** 单条消息的编辑历史聚合 */
export interface EditHistoryEntry {
  chatId: number;
  messageId: number;
  /** 本进程观察到的编辑次数 */
  editCount: number;
  /** 最近编辑时间 (消息 editDate, unix 秒; 0=未知) */
  lastEditDate: number;
  /** 时间线 (按观察顺序, 旧 → 新) */
  events: EditHistoryEvent[];
}

/** 持久化载荷 (单会话, eh_<chatId> 键; v=格式版本, 未来迁移分叉用) */
interface EditHistoryPersist {
  v: number;
  entries: EditHistoryEntry[];
}

/** 编辑历史本地快照存储 (全局单例, 同 History/Dialogs 模式) */
export class EditHistoryStore {
  private static instance: EditHistoryStore;
  private entries: Map<string, EditHistoryEntry> = new Map<string, EditHistoryEntry>();
  /** 全表条目上限 (超出按插入序淘汰最旧) */
  private static readonly MAX_ENTRIES: number = 200;
  /** 单消息事件上限 (超出丢弃最旧事件, 保留计数) */
  private static readonly MAX_EVENTS_PER_MSG: number = 20;
  /** 单会话条目上限 (R55 fix-21: 防单会话膨胀挤占全局容量; 超出丢弃该会话最旧消息) */
  private static readonly MAX_ENTRIES_PER_CHAT: number = 100;
  /** 持久化 KV store 名 (独立于 AppConfig 'telegram_config' / CrashRecorder 'tgoh_crash', 互不侵入) */
  private static readonly STORE_NAME: string = 'tgoh_edit_history';
  /** 会话键注册表 key (插入序: 全局淘汰 + 加载遍历用, 值 = chatId 数组 JSON) */
  private static readonly REGISTRY_KEY: string = 'chat_keys';
  /** 持久化格式版本 (版本不符的旧数据跳过加载, 为未来迁移留位) */
  private static readonly FORMAT_V: number = 1;

  // ---- R55 fix-21 持久化 (preferences 独立 store, 同 CrashRecorder 模式) ----
  /** preferences 实例 (init 成功后可用; null=未就绪/初始化失败降级纯内存) */
  private store: preferences.Preferences | null = null;
  /** 初始化 promise (惰性启动于首次 getInstance; 失败也 resolve, store 保持 null) */
  private initPromise: Promise<void> | null = null;
  /** 会话插入序注册表 (与 entries 同步维护, 顺序 = 各会话首条目首次观察序; 持久化于 REGISTRY_KEY) */
  private chatOrder: number[] = [];
  /** 注册表待写标记 (chatOrder 变化置位, 下一次持久化批次统一落盘) */
  private registryDirty: boolean = false;
  /** 待持久化会话集合 (每次 record/淘汰后追加, 初始化完成后批量落盘) */
  private dirtyChats: Set<number> = new Set<number>();
  /** 存储未就绪时 clear() 置位: init 加载阶段跳过合并 (清除语义不被旧数据复活) */
  private pendingClear: boolean = false;

  static getInstance(): EditHistoryStore {
    if (EditHistoryStore.instance === undefined) {
      EditHistoryStore.instance = new EditHistoryStore();
      EditHistoryStore.instance.initLazy(); // 惰性启动加载 (失败静默降级, 不阻塞调用方)
    }
    return EditHistoryStore.instance;
  }

  private key(chatId: number, messageId: number): string {
    return chatId + ':' + messageId;
  }

  /** 会话持久化键 (eh_<chatId>) */
  private static chatKeyOf(chatId: number): string {
    return 'eh_' + chatId;
  }

  /** 会话条目键前缀 (chatId + ':', 与 key() 严格互逆, 前缀扫描无跨会话误命中) */
  private chatKeyPrefix(chatId: number): string {
    return chatId + ':';
  }

  /** 惰性启动存储初始化: 取 preferences 实例 + 加载持久化快照 (首条编辑/面板读取前完成) */
  private initLazy(): void {
    this.ensureStore();
  }

  /** 存储初始化 (幂等, 失败不抛 — 调用方统一走降级纯内存) */
  private async init(): Promise<void> {
    try {
      const ctx = AppContext.get();
      // @kit.ArkData preferences 批注: getPreferences(context, name) 获取偏好实例 (内存缓存 +
      // 异步落盘, 同 name 同 context 返回同一实例); putSync/getSync 仅读写内存缓存, 必须显式
      // flush 才持久化; 实例跨 UIAbility 生命周期复用, 进程退出未 flush 内容丢失 (js-apis-data-preferences.md)
      this.store = await preferences.getPreferences(ctx, EditHistoryStore.STORE_NAME);
      await this.loadAll();
    } catch (e) {
      // 初始化失败 (上下文未注入/沙箱异常): 静默降级纯内存 — 持久化是增强, 编辑观察主链路不受影响
      L.warn('编辑历史存储初始化失败, 降级纯内存: %{public}s', JSON.stringify(e));
      this.store = null;
    }
  }

  private ensureStore(): Promise<void> {
    if (this.initPromise === null) {
      this.initPromise = this.init();
    }
    return this.initPromise;
  }

  /** 加载持久化快照 → 内存 (与初始化期间新记录的条目合并: 内存优先, 持久化为基线)。
   *  仅 store 就绪且无 pendingClear 时执行; 单键损坏跳过该键 (不整体失败)。 */
  private async loadAll(): Promise<void> {
    if (this.store === null || this.pendingClear) return;
    try {
      const rawKeys = this.store.getSync(EditHistoryStore.REGISTRY_KEY, '') as string;
      if (rawKeys.length === 0) return;
      const ids = JSON.parse(rawKeys) as number[];
      for (const cid of ids) {
        const raw = this.store.getSync(EditHistoryStore.chatKeyOf(cid), '') as string;
        if (raw.length === 0) continue;
        const env = JSON.parse(raw) as EditHistoryPersist;
        // 版本不符/结构异常: 跳过该会话 (未来格式迁移在此分叉); Array.isArray 防损坏数据崩溃
        if (env === null || typeof env !== 'object') {
          continue;
        }
        if (env.v !== EditHistoryStore.FORMAT_V || !Array.isArray(env.entries)) {
          continue;
        }
        const known = this.chatOrder.indexOf(cid) >= 0;
        for (const ent of env.entries) {
          if (!this.isValidEntry(ent)) continue;
          const k = this.key(ent.chatId, ent.messageId);
          if (!this.entries.has(k)) {
            this.entries.set(k, ent);
          }
        }
        // 会话序: 已在内存 (初始化期间新记录) 保持原位置, 否则按持久化序追加
        if (!known) {
          this.chatOrder.push(cid);
        }
      }
      // 加载合并后容量可能超限 (初始化期间已满 + 持久化补入), 补一次全表淘汰
      this.evict();
    } catch (e) {
      L.warn('编辑历史快照加载失败 (损坏数据跳过): %{public}s', JSON.stringify(e));
    }
  }

  /** 持久化条目结构校验 (防损坏数据/手改 preferences 导致运行期崩溃) */
  private isValidEntry(ent: EditHistoryEntry): boolean {
    if (ent === null || typeof ent !== 'object') return false;
    if (typeof ent.chatId !== 'number' || typeof ent.messageId !== 'number') return false;
    if (typeof ent.editCount !== 'number' || typeof ent.lastEditDate !== 'number') return false;
    if (!Array.isArray(ent.events)) return false;
    return true;
  }

  /** 全表淘汰: 超限时按会话插入序整会话丢弃 (含持久化键删除, 随下一次批次落盘) */
  private evict(): void {
    while (this.entries.size > EditHistoryStore.MAX_ENTRIES && this.chatOrder.length > 0) {
      this.dropChat(this.chatOrder[0]);
    }
  }

  /** 整会话丢弃: 内存条目 + 会话序 + 注册表待写标记; 持久化键由 persistChat 对空会话删除 */
  private dropChat(chatId: number): void {
    const prefix = this.chatKeyPrefix(chatId);
    const remove: string[] = [];
    for (const k of this.entries.keys()) {
      if (k.startsWith(prefix)) {
        remove.push(k);
      }
    }
    for (const k of remove) {
      this.entries.delete(k);
    }
    const idx = this.chatOrder.indexOf(chatId);
    if (idx >= 0) {
      this.chatOrder.splice(idx, 1);
    }
    this.registryDirty = true;
    this.schedulePersist(chatId); // 持久化侧删除该会话键 (persistChat 对无条目会话执行 deleteSync)
  }

  /** 单会话条目计数 (O(n) 前缀扫描, n ≤ 全表上限 200, 频率低可接受) */
  private countChat(chatId: number): number {
    const prefix = this.chatKeyPrefix(chatId);
    let n: number = 0;
    for (const k of this.entries.keys()) {
      if (k.startsWith(prefix)) {
        n++;
      }
    }
    return n;
  }

  /** 单会话超限: 丢弃该会话最旧消息条目 (Map 迭代序 = 插入序 = 首次观察序) */
  private evictChat(chatId: number): void {
    const prefix = this.chatKeyPrefix(chatId);
    for (const k of this.entries.keys()) {
      if (k.startsWith(prefix)) {
        this.entries.delete(k);
        break;
      }
    }
  }

  /** 新会话首条目注册 (会话序追加 + 注册表待写标记) */
  private registerChat(chatId: number): void {
    if (this.chatOrder.indexOf(chatId) >= 0) return;
    this.chatOrder.push(chatId);
    this.registryDirty = true;
  }

  /**
   * 编辑开始: updateMessageEdited 到达时存档编辑前文本 (History.ets:3300 消费)。
   * 重复编辑时连续调用, 每次追加一条事件; editDate<=0 (异常更新) 时仍记录但时间用当前时间。
   * R55 fix-21: media 可选 — 编辑发生时消息的媒体快照 (调用侧传 EditHistoryStore.mediaOf(tgMsg)),
   * 缺省 undefined 保持旧行为 (纯文本/未接线调用方零改动)。
   */
  recordEditStart(chatId: number, messageId: number, oldText: string, editDate: number, media?: EditHistoryMedia): void {
    const k = this.key(chatId, messageId);
    let e = this.entries.get(k);
    if (e === undefined) {
      e = { chatId: chatId, messageId: messageId, editCount: 0, lastEditDate: 0, events: [] };
      this.entries.set(k, e);
      this.registerChat(chatId);
      if (this.countChat(chatId) > EditHistoryStore.MAX_ENTRIES_PER_CHAT) {
        this.evictChat(chatId); // 单会话超限: 丢弃最旧消息条目
      }
    }
    e.editCount++;
    const d: number = editDate > 0 ? editDate : Math.floor(Date.now() / 1000);
    e.lastEditDate = d;
    const ev: EditHistoryEvent = { date: d, oldText: oldText, newText: '' };
    if (media !== undefined) {
      ev.media = media;
    }
    e.events.push(ev);
    if (e.events.length > EditHistoryStore.MAX_EVENTS_PER_MSG) {
      e.events.shift();
    }
    this.evict();
    this.schedulePersist(chatId);
  }

  /**
   * 编辑结束: refreshEdited 补拉完整消息后回填编辑后文本 (HistoryReply.ets:344 消费),
   * 配对最近一条 newText 为空的事件。无待回填事件时静默 (消息不在本地列表, 只有时间线无内容)。
   * R55 fix-21: media 可选 — 编辑后消息的媒体快照; 事件已有 media (recordEditStart 已带) 时不覆盖,
   * 仅作缺省兜底 (recordEditStart 未接线/无媒体时补记录编辑后媒体)。
   */
  recordEditEnd(chatId: number, messageId: number, newText: string, media?: EditHistoryMedia): void {
    const e = this.entries.get(this.key(chatId, messageId));
    if (e === undefined || e.events.length === 0) return;
    const last = e.events[e.events.length - 1];
    if (last.newText.length === 0) {
      last.newText = newText;
    }
    if (last.media === undefined && media !== undefined) {
      last.media = media;
    }
    this.schedulePersist(chatId);
  }

  /** 面板读取: 无条目时返回 undefined (面板按消息 editDate 展示空态) */
  get(chatId: number, messageId: number): EditHistoryEntry | undefined {
    return this.entries.get(this.key(chatId, messageId));
  }

  /**
   * 账号登出/切换时清空 (调用方: TDLibClient 复位链, 未接线; 含持久化整库清除)。
   * 存储未就绪时置 pendingClear 并延迟到初始化完成后清除 — 防止加载阶段把刚清除的旧数据复活。
   * 已知竞态: 延迟清除窗口内新写入的持久化键可能被连带删除 (内存态不受影响), 数据量小,
   * 接线账号切换链时如需强一致再加固。
   */
  clear(): void {
    const order = this.chatOrder.slice();
    this.entries.clear();
    this.chatOrder = [];
    this.dirtyChats.clear();
    this.registryDirty = true;
    if (this.store !== null) {
      this.wipePersisted(order);
    } else {
      this.pendingClear = true;
      this.ensureStore().then((): void => {
        this.wipePersisted(order);
      }).catch((): void => {});
    }
  }

  /** 删除持久化键 (内存态已由 clear 清空; order 为清空前的会话序快照) */
  private wipePersisted(order: number[]): void {
    if (this.store === null) return;
    this.pendingClear = false;
    try {
      for (const cid of order) {
        this.store.deleteSync(EditHistoryStore.chatKeyOf(cid));
      }
      this.store.deleteSync(EditHistoryStore.REGISTRY_KEY);
      this.store.flush().catch((): void => {});
    } catch (e) {
      L.warn('编辑历史持久化清除失败: %{public}s', JSON.stringify(e));
    }
  }

  /**
   * 从 TGMessage 提取媒体快照 (R55 fix-21 接线辅助 — 调用侧将返回值传给 recordEditStart/End
   * 的 media 参数; 无媒体消息返回 undefined)。
   * 本地路径: 优先 MediaStore 已下载缓存 (mediaFileRef.tdFileId → getLocalPath),
   * 回退消息自带封面路径 (mediaThumbPath, 音频封面)。
   */
  static mediaOf(msg: TGMessage): EditHistoryMedia | undefined {
    if (!msg.isMedia) return undefined;
    const m: EditHistoryMedia = { mediaType: msg.mediaType, mediaUrl: msg.mediaUrl };
    let local: string = '';
    const ref = msg.mediaFileRef;
    if (ref !== undefined && ref.tdFileId > 0) {
      local = MediaStore.getInstance().getLocalPath(ref.tdFileId);
    }
    if (local.length === 0) {
      local = msg.mediaThumbPath;
    }
    if (local.length > 0) {
      m.mediaLocalPath = local;
    }
    return m;
  }

  /** 调度持久化: 会话加入待写集, 初始化完成后统一落盘 (多次调用合并为一次批次) */
  private schedulePersist(chatId: number): void {
    this.dirtyChats.add(chatId);
    this.ensureStore().then((): void => {
      if (this.store === null) return;
      const dirty: number[] = [];
      this.dirtyChats.forEach((cid: number): void => {
        dirty.push(cid);
      });
      this.dirtyChats.clear();
      for (const cid of dirty) {
        this.persistChat(cid);
      }
      if (this.registryDirty) {
        this.registryDirty = false;
        this.persistRegistry();
      }
      // @kit.ArkData preferences 批注: flush() 异步将内存缓存落盘 (putSync 后不 flush 重启即失);
      // 失败静默 — 后续写入会再次 flush, 无数据一致性风险 (js-apis-data-preferences.md)
      this.store.flush().catch((): void => {});
    }).catch((): void => {});
  }

  /** 写单个会话的持久化键 (序列化该会话全部条目, 保持插入序; 会话已无条目 → 删除键) */
  private persistChat(chatId: number): void {
    if (this.store === null) return;
    try {
      const list: EditHistoryEntry[] = [];
      const prefix = this.chatKeyPrefix(chatId);
      for (const k of this.entries.keys()) {
        if (k.startsWith(prefix)) {
          const e = this.entries.get(k);
          if (e !== undefined) {
            list.push(e);
          }
        }
      }
      if (list.length === 0) {
        this.store.deleteSync(EditHistoryStore.chatKeyOf(chatId));
        return;
      }
      const env: EditHistoryPersist = { v: EditHistoryStore.FORMAT_V, entries: list };
      this.store.putSync(EditHistoryStore.chatKeyOf(chatId), JSON.stringify(env));
    } catch (e) {
      L.warn('编辑历史快照持久化失败: %{public}s', JSON.stringify(e));
    }
  }

  /** 写会话注册表 (chatOrder 插入序, 全局淘汰/加载遍历用) */
  private persistRegistry(): void {
    if (this.store === null) return;
    try {
      this.store.putSync(EditHistoryStore.REGISTRY_KEY, JSON.stringify(this.chatOrder));
    } catch (e) {
      L.warn('编辑历史会话注册表持久化失败: %{public}s', JSON.stringify(e));
    }
  }
}

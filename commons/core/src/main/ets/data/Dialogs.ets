import { TDLibService, TDError } from '../network/TDLibService';
import { tdChatToTGDialog, tdSendersToView, tdUserToTGUser, tdFoldersToTabs } from '../service/mapper/Chat';
import { tdMessageToTGMessage, mediaTypeLabel } from '../service/mapper/Media';
import { TGDialog, ChatType, getUserDisplayName, TGFolderTab } from '../model/Models';
import { AppConfig } from '../service/AppConfig';
import { rs } from '../service/ResText';
import { AvatarLoader } from './AvatarLoader';
import { Notifier } from '../system/Notifier';
import { FormCardUpdater } from '../system/FormCardUpdater';
import { History } from './History';
import { Logger } from '../system/Logger';

const L: Logger = Logger.module('Dialogs');
export type DialogsListener = (dialogs: TGDialog[]) => void;

/** 24-1: 收藏夹会话标题本地化文案 (与 entry resources saved_messages 资源同值「收藏的消息」;
 *  TDLib 对 self user 恒下发英文 "Saved Messages" (chat.title/first_name), 会话列表/顶栏
 *  /资料页标题统一走本地化 — PC 对照 data_peer.cpp:1102 lng_saved_messages + 英文索引;
 *  rs() 惰性求值: 模块加载期 getContext 可能未就绪, 每次 upsert 按当前语言取资源
 *  (resourceManager.getStringByNameSync 同步缓存读, upsert 频率低开销可忽略), 缺失回退中文) */
export function savedMessagesTitle(): string {
  return rs('saved_messages', '收藏的消息');
}

/** 24-5: 保存到收藏夹的完成反馈 (PC FwdMessageToSavedMessages toast 语义 — 可点击跳转收藏夹)。
 *  鸿蒙 showToast 无点击回调 (survey 风险 5), 采用 AppStorage 全局键驱动 MainWindow 自绘可点击
 *  浮层 (MainWindow.ets @StorageLink 订阅该键渲染, 点击 → openSavedMessages, 3s 自动消失)。
 *  联动: HistoryActions.saveToSavedMessages (HistoryActions.ets:324) 由 toast('已保存') 改调本函数 */
export function showSavedToast(): void {
  // AppStorage.setOrCreate (V1 全局状态 API, API 10+): 键不存在则创建后写值, 已存在则覆盖,
  // 驱动 MainWindow 自绘可点击浮层 (@StorageLink 订阅该键渲染, 语义见上注释)。
  // V1 API 属 16.9 AppStorageV2 迁移范围 (浮层链路单点消费, 迁移时随 MainWindow 一并替换)
  AppStorage.setOrCreate<boolean>('saved_toast_visible', true);
}

/**
 * 会话列表状态中枢 (参照 tdesktop data/dialogs 语义)
 * - load(): getChats + 批量 getChat → TGDialog[] (置顶优先 + tdOrder 倒序, 空 order 回退最后消息时间)
 * - 订阅 TDLib update* 事件实时刷新 (新会话/最后消息/已读/未读/typing)
 * - select(): 当前选中会话 (三栏 UI 绑定)
 */
export class Dialogs {
  private static instance: Dialogs;
  private dialogs: TGDialog[] = [];
  private byId: Map<number, TGDialog> = new Map();
  /** 全量索引 (主列表 ∪ 归档 ∪ 文件夹缓存): getById 首查命中即返,
   *  免原 O(文件夹×会话) 兜底扫描; 会话列表各变更处 (load/upsert/归档分支等) 同步维护 */
  private byIdMap: Map<number, TGDialog> = new Map();
  /** 置顶会话数上限 (TDLib option pinned_chat_count_max; 免费账号默认 5,
   *  失败/未推送回退此保守值, 置顶 UI 按此截断) */
  private pinnedChatCountMax: number = 5;
  /** 总未读数权威值 (updateUnreadMessageCount, -1=未收到, 回退列表求和) */
  private totalUnreadCount: number = -1;
  private archivedList: TGDialog[] = [];
  private archivedById: Map<number, TGDialog> = new Map();
  private loaded: boolean = false;
  private loading: boolean = false;
  private archivedLoading: boolean = false;
  private loadingMore: boolean = false;
  private folders: Record<string, Object>[] = [];
  /** 文件夹标签缓存 (getFolderTabs 惰性重建; 契约 §4.3 原始对象不进 UI 列表) */
  private folderTabsCache: TGFolderTab[] = [];
  /** 已映射的 raw folders 引用 (引用不变则复用 folderTabsCache, 保 UI 引用短路) */
  private folderTabsRawRef: Record<string, Object>[] | null = null;
  private folderChats: Map<number, TGDialog[]> = new Map();
  /** 文件夹加载进行中: Map<folderId, Promise> (并发调用复用同一 Promise, 防重复加载) */
  private folderLoading: Map<number, Promise<TGDialog[]>> = new Map();
  /** 用户头像 id 缓存 (userId → profile_photo.id, 0=无头像); updateUser 比对变化失效头像缓存
   *  (R53 Y16: 容量上限 MAX_USER_PHOTO_IDS, LRU 近似淘汰 — 淘汰仅致多余失效重拉, 无正确性影响) */
  private userPhotoIds: Map<number, number> = new Map();
  /** 用户头像 id 缓存容量上限 (LRU 近似: Map 插入序淘汰; 与 AvatarLoader 各缓存上限同量级) */
  private static readonly MAX_USER_PHOTO_IDS: number = 300;
  /** 会话未读投票数缓存 (chatId → 数; updateChatUnreadPollVoteCount 驱动, td_api.h:36728)。
   *  16-7 未读投票闭环: 事件态数据不落 TGDialog 模型 (Models.ets 非本域),
   *  与 userPhotoIds 同 idiom 存 Map, getUnreadPollVotes 查询供会话徽标渲染;
   *  TDLib 加载会话时若计数与本地不符亦推送本事件 (MessagesManager.cpp on_get_dialogs),
   *  故无需 mapper 初始映射。 */
  private unreadPollVotesById: Map<number, number> = new Map();
  /** F31 (R49): 密聊建立状态缓存 (chatId → 'pending'|'ready'|'closed')。
   *  updateSecretChat (td_api.h:37367) 可能先于 updateNewChat 到达 (会话行尚未入表),
   *  状态先存此 Map, upsert 时回填 TGDialog.secretChatState; 删除会话时同步清理。 */
  private secretChatStates: Map<number, string> = new Map();
  private subscribed: boolean = false;
  /** TDLib update 回调引用 (用于 dispose 退订, 防账号切换监听器泄漏) */
  private updateCb: (update: Record<string, Object>) => void = () => {};
  private reconnectCb: () => void = () => {};
  private listeners: Set<DialogsListener> = new Set();
  private selectedId: number = 0;
  /** notify 合并节流 —— 高频事件 (在线状态/未读/typing) 风暴时,
   *  把 31 个调用点的连续 notify 合并成 ≤250ms 一次的监听器扇出, 防大群逐事件全表重绘。
   *  状态变更即时生效, 仅 UI 刷新被合并。首次调用立即触发保证响应性。 */
  private notifyTimer: number = 0;
  private notifyDirty: boolean = false;
  /** F61 (R49): typing 条目超时兜底 (49-4) —— typingTs (chatId → userId → 最后活跃秒)
   *  平行于 TGDialog.typingUsers 记录时间戳。R52 P3: 键由显示名改 userId —— 原显示名键
   *  下同群重名用户一个停止/超时 (filter+indexOf) 会连带移除另一人条目; 展示名经
   *  typingSenderNames 缓存反查 (缓存淘汰边缘: 名不可得时保留展示条目, 下次动作自愈)。
   *  updateChatAction 出现条目时启动 5s 周期清扫, 超过 TYPING_TTL_SEC 无新动作即移除
   *  (对齐 TDLib sendChatAction 服务端 5s 生命周期 + 余量), 防弱网/断连间隙
   *  chatActionCancel 丢失残留僵尸"正在输入…" (A49-03 修复)。 */
  private typingTs: Map<number, Map<number, number>> = new Map();
  private typingTimer: number = 0;
  private static readonly TYPING_TTL_SEC: number = 10;
  private static readonly TYPING_SWEEP_MS: number = 5000;
  /** F59 (R49): typing 发送者显示名缓存 (userId → 显示名; getUser 去重防 RPC 风暴,
   *  与 HistoryReply.userNameCache 同 idiom, 上限 1000 防大群无界增长) */
  private typingSenderNames: Map<number, string> = new Map();
  /** F59: typing 显示名在途解析 (userId → 在途会话集合; R52 P3 单槽 Map 改集合 —
   *  同一用户可多会话同时输入, 原实现丢弃第二会话的 typing 事件; 解析完成回填全部
   *  在途会话, cancel/切会话后集合空则作废跳过回填) */
  private typingNamePending: Map<number, Set<number>> = new Map();

  static getInstance(): Dialogs {
    if (!Dialogs.instance) {
      Dialogs.instance = new Dialogs();
    }
    return Dialogs.instance;
  }

  getList(): TGDialog[] {
    return this.dialogs;
  }

  /** 总未读数 (updateUnreadMessageCount 权威值; 未收到时回退列表求和) */
  getTotalUnread(): number {
    if (this.totalUnreadCount >= 0) {
      return this.totalUnreadCount;
    }
    let s: number = 0;
    for (const d of this.dialogs) {
      s += d.unreadCount;
    }
    return s;
  }

  /** 归档会话列表 (归档区展开时渲染) */
  getArchivedList(): TGDialog[] {
    return this.archivedList;
  }

  isArchived(id: number): boolean {
    return this.archivedById.has(id);
  }

  getById(id: number): TGDialog | undefined {
    // 全量索引首查 (主列表∪归档∪文件夹, 各变更处同步维护): 命中即返
    const hitAll = this.byIdMap.get(id);
    if (hitAll !== undefined) return hitAll;
    // 归档会话在主列表 byId 中不存在 (归档列表独立存储),
    // 头像加载/消息打开等按 id 查会话的场景必须兜底 archivedById,
    // 否则归档聊天头像永不下载、点归档会话中栏无响应。
    const hit = this.byId.get(id) ?? this.archivedById.get(id);
    if (hit !== undefined) return hit;
    // 文件夹会话兜底: fetchFolderChats 只填 byId 不污染主列表, 而 applyList 会清空 byId,
    // 已加载过文件夹 tab 的会话靠此链命中
    let found: TGDialog | undefined = undefined;
    this.folderChats.forEach((arr: TGDialog[]): void => {
      if (found === undefined) {
        found = arr.find((d: TGDialog): boolean => d.id === id);
      }
    });
    return found;
  }

  /** 会话未读投票数 (16-7 未读投票闭环读侧; 0=无未读投票, 会话徽标渲染查询) */
  getUnreadPollVotes(chatId: number): number {
    return this.unreadPollVotesById.get(chatId) ?? 0;
  }

  /** 行签名补充段 (修复2: sigOf 字段补全, 供 DialogsDataSource.sigOf 拼接)。
   *  DialogsDataSource.sigOf 原缺失 isOnline/isVerified/secretChatState →
   *  用户在线状态点亮/认证徽标/密聊建立状态变化时行不刷新 (签名不变 ⇒ 键不变 ⇒ 不触发 onDataChange)。
   *  unreadMentionsCount/unreadReactionsCount/typingUsers 已在 sigOf 中, 无需此处补。
   *  本方法暴露补充签名段, DialogsDataSource.sigOf 需后续拼接本返回值
   *  (待修改 DialogsDataSource.ets — 本任务约束不修改该文件)。 */
  static extraSigOf(d: TGDialog): string {
    const online: string = d.__tdUser !== undefined && d.__tdUser !== null
      ? (d.__tdUser.isOnline ? '1' : '0') : '';
    return [online, d.isVerified ? 'v' : '', d.secretChatState].join('§');
  }

  /** 本地清零会话未读投票 (16-7 "打开会话清零"侧; readAllChatPollVotes 成功 +
   *  服务端 updateChatUnreadPollVoteCount=0 推送为权威双保险, 本方法为 UI 立即清零。
   *  0 计数删除条目防 Map 无界增长) */
  clearUnreadPollVotes(chatId: number): void {
    this.setUnreadPollVotes(chatId, 0);
  }

  /** 写未读投票数并扇出 (0 计删除条目; 内部统一 notify 入口, 防多调用点各自 notify) */
  private setUnreadPollVotes(chatId: number, cnt: number): void {
    if (cnt > 0) {
      this.unreadPollVotesById.set(chatId, cnt);
    } else {
      this.unreadPollVotesById.delete(chatId);
    }
    this.notify();
  }

  /** 全量索引重建: 主列表 ∪ 归档 ∪ 文件夹缓存 (getById 首查的数据源;
   *  列表整体替换 (load/loadArchived) 与位置重排后调用, 单项增删走增量维护) */
  private syncByIdMap(): void {
    this.byIdMap.clear();
    for (const d of this.dialogs) {
      this.byIdMap.set(d.id, d);
    }
    for (const d of this.archivedList) {
      this.byIdMap.set(d.id, d);
    }
    this.folderChats.forEach((arr: TGDialog[]): void => {
      for (const d of arr) {
        // R53 P2: 主列表/归档行优先 — 同 id 的文件夹行是独立对象 (fetchFolderChats 逐条新建),
        // 原后置写入覆盖主列表行 → getById 命中文件夹行 (事件刷新以主行为准且不传导,
        // 大量 getById 调用方可能读到陈旧行); 仅未收录时补入 (文件夹专属会话)
        if (!this.byIdMap.has(d.id)) {
          this.byIdMap.set(d.id, d);
        }
      }
    });
  }

  /** 三表全量遍历 (主列表 ∪ 归档 ∪ 文件夹缓存): 用户资料/在线状态等事件的消费行可能
   *  落在任意表中 (归档/文件夹 tab 下陈旧), 事件分支统一走此遍历替代仅主列表的旧遍历。
   *  不直接遍历 byIdMap: 其仅含每 id 单一副本 (同 id 多行中主列表/归档行优先),
   *  三表遍历可同时更新主列表行与文件夹行两个独立对象, 代价同为 O(N) 且覆盖全。 */
  private forEachDialogRow(cb: (d: TGDialog) => void): void {
    for (const d of this.dialogs) {
      cb(d);
    }
    for (const d of this.archivedList) {
      cb(d);
    }
    this.folderChats.forEach((arr: TGDialog[]): void => {
      for (const d of arr) {
        cb(d);
      }
    });
  }

  /** R53 P2: 文件夹缓存行定位 (事件内容更新后同步用) — 文件夹行与主列表行为独立对象
   *  (fetchFolderChats 逐条新建), 主列表行字段更新不会传导; updateChatLastMessage/
   *  ReadInbox/Title/Draft/Action/Photo 等分支在主行更新后按 chatId 同步全部文件夹行,
   *  防文件夹 tab 最后消息/未读/标题/typing/头像陈旧 */
  private forEachFolderRow(chatId: number, cb: (d: TGDialog) => void): void {
    this.folderChats.forEach((arr: TGDialog[]): void => {
      const idx = arr.findIndex((d: TGDialog): boolean => d.id === chatId);
      if (idx >= 0) cb(arr[idx]);
    });
  }

  /** R54 B4: 文件夹行内容同步 (单一辅助收敛) — 主行 (byId/archivedById) 内容字段 → 文件夹
   *  缓存行。文件夹行为独立对象 (fetchFolderChats 逐条新建), 主行更新不传导; R53 仅 9 个
   *  事件分支手动同步, 其余 (标题/头像/typing/审批数/SendAs/置顶横幅/权限/在线数/密聊/
   *  自动删除/验证等) 全部遗漏 → 文件夹 tab 内容陈旧。各分支主行更新后 notify 前调本方法。
   *  排序/置顶键 (tdOrder/isPinned) 不走本方法 — 位置由 applyPositions/updateChatPosition 驱动。 */
  private syncFolderRow(chatId: number): void {
    const main = this.byId.get(chatId) ?? this.archivedById.get(chatId);
    if (main === undefined) return;
    this.forEachFolderRow(chatId, (row: TGDialog): void => {
      row.title = main.title;
      row.photoUrl = main.photoUrl;
      row.isVerified = main.isVerified;
      row.lastMessage = main.lastMessage;
      row.lastMessageDate = main.lastMessageDate;
      row.lastMessageFromId = main.lastMessageFromId;
      row.lastMessageFromName = main.lastMessageFromName;
      row.lastMessageMediaType = main.lastMessageMediaType;
      row.lastMessageIsOutgoing = main.lastMessageIsOutgoing;
      row.lastMessageIsRead = main.lastMessageIsRead;
      row.unreadCount = main.unreadCount;
      row.unreadMentionsCount = main.unreadMentionsCount;
      row.unreadReactionsCount = main.unreadReactionsCount;
      row.markAsUnread = main.markAsUnread;
      row.isMuted = main.isMuted;
      row.muteFor = main.muteFor;
      row.pinnedMessageId = main.pinnedMessageId;
      row.isDraft = main.isDraft;
      row.draft = main.draft;
      row.draftReplyToId = main.draftReplyToId;
      row.typingUsers = main.typingUsers.slice();
      row.pendingJoinRequests = main.pendingJoinRequests;
      row.messageSenderId = main.messageSenderId;
      row.secretChatState = main.secretChatState;
      if (main.__tdPhotoFileId !== undefined) row.__tdPhotoFileId = main.__tdPhotoFileId;
      if (main.__tdChat !== undefined && row.__tdChat !== undefined) {
        row.__tdChat.isVerified = main.__tdChat.isVerified;
        row.__tdChat.onlineMemberCount = main.__tdChat.onlineMemberCount;
        row.__tdChat.memberCount = main.__tdChat.memberCount;
        row.__tdChat.canSendMessages = main.__tdChat.canSendMessages;
        row.__tdChat.canSendMedia = main.__tdChat.canSendMedia;
        row.__tdChat.canSendStickers = main.__tdChat.canSendStickers;
        row.__tdChat.canSendPolls = main.__tdChat.canSendPolls;
        row.__tdChat.canPinMessages = main.__tdChat.canPinMessages;
        row.__tdChat.messageAutoDeleteTime = main.__tdChat.messageAutoDeleteTime;
      }
    });
  }

  /** SendAs 懒加载可用发送者 (超级群/频道多管理员; 空=不可切换; 幂等: 已加载/会话变更跳过) */
  async loadAvailableSenders(chatId: number): Promise<void> {
    const dlg = this.byId.get(chatId) ?? this.archivedById.get(chatId);
    if (!dlg || dlg.availableSenders.length > 0) return;
    try {
      const res = await TDLibService.getInstance().getChatAvailableMessageSenders(chatId);
      const senders = tdSendersToView(res);
      if (senders.length > 0) {
        // 归档会话 (archivedById) 同样回写, 与上方双表查询一致 (原: 归档 SendAs 永远不可用)
        const cur = this.byId.get(chatId) ?? this.archivedById.get(chatId);
        if (cur) {
          cur.availableSenders = senders;
          this.notify();
        }
      }
    } catch (e) {
      // 非管理员/不可切换: 静默 (availableSenders 保持空 → 入口隐藏)
    }
  }

  /** 精确刷新群/频道当前用户成员权限位 (REMAINING_GAPS 7.4 P2#1):
   *  TDLibMappers 无 my_chat_member_status 字段 → 捆绑 canPin/canDelete=true 保守放行,
   *  严格群内普通成员的置顶/删除菜单被误显示; 此处 getChatMember 按真实状态收敛:
   *  Creator 全权; Administrator 读 rights 权限位 (频道置顶归入 can_edit_messages);
   *  Restricted 仅 permissions.can_pin_messages (不可删他人消息); 其余成员态收敛为 false。
   *  失败/超时静默保持原值 (保守兜底: 数据缺失不隐藏, 防管理员菜单在严格群里消失) */
  async refreshMyMemberStatus(chatId: number): Promise<void> {
    const dlg = this.byId.get(chatId) ?? this.archivedById.get(chatId);
    // 仅群/频道有成员状态 (私聊无意义); 会话数据缺失直接返回
    if (!dlg || (!dlg.isGroup && !dlg.isChannel)) return;
    try {
      const me = await TDLibService.getInstance().getMe();
      const myId: number = (me['id'] as number) ?? 0;
      if (myId <= 0) return;
      const member = await TDLibService.getInstance().getChatMember(chatId, myId);
      const status = member['status'] as Record<string, Object> | undefined;
      if (!status) return;
      const st: string = String(status['@type'] ?? '');
      // R49 F54 (A40-P2-1): 群主态回写 chat.isCreator (清空历史「同时为所有成员删除」勾选
      // 按 tdesktop amCreator 门控; isCreator 字段原仅在模型声明、无任何映射点)
      const isCreator: boolean = st === 'chatMemberStatusCreator';
      let canDelete: boolean = false;
      let canPin: boolean = false;
      // R15-37g: 会话头部"开始语音聊天"门控 (can_manage_video_chats, tl: chatAdministratorRights;
      // 创建者全权; 普通成员/受限成员不可发起)
      let canManageVideoChats: boolean = false;
      if (st === 'chatMemberStatusCreator') {
        // 创建者全权: 置顶/删除消息恒可用
        canDelete = true;
        canPin = true;
        canManageVideoChats = true;
      } else if (st === 'chatMemberStatusAdministrator') {
        const rights = status['rights'] as Record<string, Object> | undefined;
        canDelete = rights ? ((rights['can_delete_messages'] as boolean) ?? false) : false;
        // 频道管理员无 can_pin_messages 位 (置顶归属 can_edit_messages 发帖权, tl: chatAdministratorRights)
        canPin = dlg.isChannel
          ? (rights ? ((rights['can_edit_messages'] as boolean) ?? false) : false)
          : (rights ? ((rights['can_pin_messages'] as boolean) ?? false) : false);
        canManageVideoChats = rights ? ((rights['can_manage_video_chats'] as boolean) ?? false) : false;
      } else if (st === 'chatMemberStatusRestricted') {
        // 受限成员不可删他人消息; 置顶读聊天权限 permissions.can_pin_messages (tl: chatPermissions)
        const perms = status['permissions'] as Record<string, Object> | undefined;
        canPin = perms ? ((perms['can_pin_messages'] as boolean) ?? false) : false;
        canDelete = false;
      }
      // 其余状态 (普通成员/离开/封禁) 收敛为 false, 与 TDLib 语义一致
      const chat = dlg.__tdChat;
      if (chat && (chat.canDeleteMessages !== canDelete || chat.canPinMessages !== canPin ||
        chat.canManageVideoChats !== canManageVideoChats || chat.isCreator !== isCreator)) {
        chat.canDeleteMessages = canDelete;
        chat.canPinMessages = canPin;
        chat.canManageVideoChats = canManageVideoChats;
        chat.isCreator = isCreator;
        // 权限位变化 → 通知 UI 重绘 (置顶/删除菜单按真实权限显示)
        this.notify();
      }
    } catch (e) {
      // 失败/超时静默: 保持原值 (不隐藏, 防管理员菜单误消失)
    }
  }

  getSelectedId(): number {
    return this.selectedId;
  }

  getSelected(): TGDialog | undefined {
    // 兼容归档列表: select() 可选中归档会话 (归档区展开时点击), 归档会话不在 byId,
    // 仅查 byId 会返回 undefined → MainWindow.onChange 读 sid=0 → 中栏不换/标题空。
    const hit = this.byId.get(this.selectedId) ?? this.archivedById.get(this.selectedId);
    if (hit !== undefined) return hit;
    // 文件夹会话兜底 (文件夹 tab 中选中的会话可能在主列表/归档之外)
    let found: TGDialog | undefined = undefined;
    this.folderChats.forEach((arr: TGDialog[]): void => {
      if (found === undefined) {
        found = arr.find((d: TGDialog): boolean => d.id === this.selectedId);
      }
    });
    return found;
  }

  isLoaded(): boolean {
    return this.loaded;
  }

  onChanged(cb: DialogsListener): void {
    this.listeners.add(cb);
  }

  removeListener(cb: DialogsListener): void {
    this.listeners.delete(cb);
  }

  /** 公开触发监听器刷新 (头像等异步回填后通知 UI 重绘; 内部走节流) */
  requestNotify(): void {
    this.notify();
  }

  /** 运行期语言切换后重刷本地化字段 (R26 C11):
   *  24-1 收藏夹标题在 upsert 时按当时语言取词固化 (savedMessagesTitle 惰性求值仅对
   *  "数据变更时重跑的 upsert"生效), 语言切换本身不触发数据变更 → self chat title 停留旧语言。
   *  本方法对主列表/归档/文件夹缓存中 self chat (id==myId 且私聊, 与 upsert 覆盖分支同条件)
   *  重覆盖标题并 notify — 会话列表行 (d.title) 与 MainWindow 顶栏 (onChangeCb 同源重算)
   *  随扇出刷新; 由 LanguageSelectPanel.select 在 setAppPreferredLanguage 成功后调用。 */
  refreshLocalizedTitles(): void {
    const myId: number = AppConfig.getInstance().currentUserId;
    if (myId <= 0) return;
    let changed: boolean = false;
    const recalc = (dlg: TGDialog): void => {
      if (dlg.id === myId && dlg.chatType === ChatType.Private) {
        const t: string = savedMessagesTitle();
        if (dlg.title !== t) {
          dlg.title = t;
          changed = true;
        }
      }
    };
    for (const d of this.dialogs) {
      recalc(d);
    }
    for (const d of this.archivedList) {
      recalc(d);
    }
    this.folderChats.forEach((arr: TGDialog[]): void => {
      for (const d of arr) {
        recalc(d);
      }
    });
    if (changed) {
      this.notify();
    }
  }

  select(id: number): void {
    this.selectedId = id;
    // 打开会话即清除其通知栏残留
    Notifier.getInstance().cancelForChat(id);
    L.info('Dialogs.select id=%{public}d', id);
    // 选中会话是 UI 切换关键路径, 立即扇出不等 250ms 节流 (原节流下点会话中栏有延迟感)
    this.notifyNow();
  }

  reset(): void {
    this.dialogs = [];
    this.byId.clear();
    this.byIdMap.clear();
    this.archivedList = [];
    this.archivedById.clear();
    this.loaded = false;
    // 在飞首载/分页守卫复位: 切号瞬间旧账号 load/loadMore 在飞时, 不清 loading 会使
    // 新账号 load() 被 loading 短路早退 (load:308), 列表永久空白 (原: 仅 reload 手动补清)
    this.loading = false;
    this.loadingMore = false;
    this.selectedId = 0;
    this.totalUnreadCount = -1;
    this.allChatsLoaded = false;
    // 归档分页状态一并重置 (reload/切号后归档触底标记/在飞分页作废)
    this.allArchivedLoaded = false;
    this.archivedLoadingMore = false;
    // 在飞归档加载作废: 切号瞬间 loadArchived 在飞时新账号展开不被守卫短路 (蜂群回归 P2-1)
    this.archivedLoading = false;
    // 首载/文件夹冷却一并重置: reload/切号后立即重试 (原缺失 → 10s 内 reload 列表永久空白)
    this.lastLoadAttempt = 0;
    this.lastFoldersAttempt = 0;
    // 失败重试定时器随重置取消 (reload 自带立即重试, 防旧定时器叠加)
    if (this.loadRetryTimer !== 0) {
      clearTimeout(this.loadRetryTimer);
      this.loadRetryTimer = 0;
    }
    // 文件夹冷却重试定时器随重置取消 (R53 P3: 切号后旧定时器到期会触发新账号重试, 直接作废)
    if (this.foldersRetryTimer !== 0) {
      clearTimeout(this.foldersRetryTimer);
      this.foldersRetryTimer = 0;
    }
    // 文件夹缓存随账号重置 (原缺失: reload 后残留旧账号文件夹/文件夹会话)
    this.folders = [];
    this.folderChats.clear();
    this.folderLoading.clear();
    // F31: 密聊建立状态缓存随账号重置 (R53 P3 补: 跨账号同 chatId 残留旧状态会被 upsert 回填错态)
    this.secretChatStates.clear();
    // 用户头像 id 缓存随账号重置 (防跨账号同 uid 误判头像未变化)
    this.userPhotoIds.clear();
    // 未读投票缓存随账号重置 (16-7; 防跨账号同 chatId 残留旧计数)
    this.unreadPollVotesById.clear();
    // F61: typing 时间戳缓存与清扫定时器随列表重建/切号重置 (typingUsers 随会话对象丢弃,
    // 不清理则旧账号条目滞留至 TTL 到期且定时器空转)
    this.typingTs.clear();
    this.stopTypingSweep();
    // F59: typing 显示名缓存/在途解析随列表重建/切号重置 (防跨账号同 uid 串名/幽灵回填)
    this.typingSenderNames.clear();
    this.typingNamePending.clear();
    // 在飞 load 批次作废: 旧批次禁止再写列表, 防切号时以旧数据覆盖新列表
    this.loadGeneration++;
  }

  /** 断线恢复刷新节流 (ms): 代理/弱网下连接状态 ready↔非ready 振荡时,
   *  防 onReconnected 每 250ms 触发一次 reload 风暴 (loadChats Not Found 循环,
   *  请求队列被刷爆 → 图片/历史/头像下载全部饿死)。 */
  private static readonly RECONNECT_COOLDOWN_MS: number = 10000;
  private lastReconnectRefresh: number = 0;
  /** 首载/文件夹预载失败冷却时间戳 (防 notify 驱动的重复失败重试) */
  private lastLoadAttempt: number = 0;
  private lastFoldersAttempt: number = 0;
  /** loadFolders 冷却重试定时器 (R53 P3: 冷却期内调用方拿到空列表, 到期自动重试, 不依赖后续外部调用) */
  private foldersRetryTimer: number = 0;
  /** load() 失败后的冷却重试定时器 (P0: 首启失败自动重试, 不依赖页面重进) */
  private loadRetryTimer: number = 0;
  /** load() 代际计数: reload/切号后旧批次作废, 防在飞 load 交错覆盖新列表 */
  private loadGeneration: number = 0;

  /** 清状态 (账号切换/登出时调用)。
   *  R61 (设计文档 §5.5): 订阅改持久 — TDLibService.updateCallbacks 只分发活跃账号事件
   *  (routeEvent 活跃判断), 数据层单例的 onUpdate/onReconnected 订阅跨账号恒有效;
   *  旧"dispose 退订 + UI 侧 5 处散落重注册"链是历史冗余, 也是"切号后冻结"的脆弱点
   *  (任何新订阅方忘重注册即冻结)。现在 dispose() 只清内容与在途状态:
   *  - subscribed/updateCb/reconnectCb 保留 (持久订阅, 不重复挂载);
   *  - listeners 保留 (UI 组件自管配对: aboutToAppear/Disappear + removeListener,
   *    全库已配对; 切号后同订阅到达新账号事件自动通知, Set 去重重复 add 无害);
   *  - 登出后 UI 收到清空通知 → 登录页; 重新登录 load() 填充后自动恢复。
   *  AccountManager.switchTo / Session.logout 仍调本方法 (语义=清状态, 不退订)。 */
  dispose(): void {
    // 节流通知定时器一并清理 (防账号切换后残留定时器触发写已清空的监听器集合)
    if (this.notifyTimer !== 0) {
      clearTimeout(this.notifyTimer);
      this.notifyTimer = 0;
      this.notifyDirty = false;
    }
    this.reset();
    // R61: listeners 保留 (UI 持久订阅) — 旧实现退订 + this.listeners.clear() 已移除
  }

  /**
   * 首次加载: getChats 返回 chat_ids, 分批并发 getChat (每批 5 个)。
   * 每批完成后渐进刷新 UI (用户立即看到部分会话, 不用等全部)。
   * 对照 tdesktop: TDLib 的 getChat 对已缓存 chat 是本地内存返回, 并发不会压垮轮询线程。
   */
  async load(): Promise<void> {
    if (this.loading || this.loaded) return;
    // 首载失败冷却: 连接未就绪时 loadChats 失败, 避免 onChangeCb 每次 notify
    // 都重试 load() (高频率失败重试同样会占用请求队列)
    const now = Date.now();
    if (now - this.lastLoadAttempt < Dialogs.RECONNECT_COOLDOWN_MS) {
      // 冷却期内被调: 安排延迟重试 (原: 直接 return, 启动/切号等只调一次的调用方永久空白)
      this.scheduleLoadRetry();
      return;
    }
    this.lastLoadAttempt = now;
    this.loading = true;
    const gen = this.loadGeneration;
    try {
      const tdl = TDLibService.getInstance();
      // 订阅提前至 loadChats 之前 (R52 P1): 原订阅点在 load 末尾 (loaded 后), 冷启动
      // 二次启动时 TDLib 可能在此之前完成 updateChatFolders 等初始化推送 → 文件夹 tab
      // 永久为空; 提前挂载后 loadChats/getChats 触发的全部初始化推送均被捕获
      // (subscribeUpdates 幂等: 已订阅直接跳过; 事件处理对未完成加载的中间态安全)
      this.subscribeUpdates();
      // 1.8.66 先 loadChats 预载, getChats 才有数据 (tl:11471/11476)
      await tdl.loadChats(100, false, 0).catch(() => {});
      const res = await tdl.getChats(100);
      const ids: number[] = (res['chat_ids'] as number[]) ?? [];
      // R63-B3b 诊断: getChats 原始返回重复 id 扫描 (双行真因分 stage 定位)
      const idSeen: Set<number> = new Set<number>();
      let dupIdCount: number = 0;
      for (const id of ids) {
        if (idSeen.has(id)) {
          dupIdCount++;
        } else {
          idSeen.add(id);
        }
      }
      if (dupIdCount > 0) {
        L.warn('B3b getChats 重复 id n=%{public}d / total=%{public}d', dupIdCount, ids.length);
      }
      const BATCH = 5;
      const all: TGDialog[] = [];
      for (let i = 0; i < ids.length; i += BATCH) {
        const batch = ids.slice(i, i + BATCH);
        const results = await Promise.all(batch.map((id: number) => this.safeGetChat(id)));
        for (const chat of results) {
          if (chat) {
            all.push(tdChatToTGDialog(chat));
          }
        }
        // 切号/reload 后旧批次作废: 丢弃, 防旧数据覆盖新列表
        if (gen !== this.loadGeneration) return;
        // 渐进刷新: 每批完成即更新列表 (all 为累积完整列表, 避免重复)
        this.applyList(all);
        this.notify();
      }
      if (gen !== this.loadGeneration) return;
      this.loaded = true;
      // 全量索引就位 (load 是主列表整体重建点) + 置顶上限首刷
      // (getOption 直调, 失败保持默认 5; 后续由 updateOption 事件增量刷新)
      this.syncByIdMap();
      this.refreshPinnedChatCountMax().catch(() => {});
    } catch (e) {
      // 首载失败 (连接未就绪/弱网): 不外抛 (原: 异常上抛给未接 catch 的调用方),
      // 保持未加载状态, 冷却结束后由定时器自动重试, 不自愈依赖页面重进
      this.scheduleLoadRetry();
    } finally {
      this.loading = false;
    }
  }

  /** 冷却结束后自动重试 load() (单次定时器防叠加; 成功/切号后自然失效) */
  private scheduleLoadRetry(): void {
    if (this.loadRetryTimer !== 0) return;
    this.loadRetryTimer = setTimeout((): void => {
      this.loadRetryTimer = 0;
      this.load().catch(() => {});
    }, Dialogs.RECONNECT_COOLDOWN_MS) as number;
  }

  private async safeGetChat(id: number): Promise<Record<string, Object> | undefined> {
    try {
      return await TDLibService.getInstance().getChat(id);
    } catch (e) {
      return undefined;
    }
  }

  /** 强制重载 (登录态变化/下拉刷新) */
  async reload(): Promise<void> {
    this.reset();
    this.loading = false;
    await this.load();
  }

  /** 全部标记已读 (tdesktop 会话列表"已读全部"; 每次最多 100 个, 并发 5)。
   *  分页覆盖全部会话 (原: 仅前 100): loadChats 增量预载, TDLib 以 updateNewChat
   *  推送新会话 (handleUpdate 已订阅并 upsert 入 this.dialogs), 无新会话到达即到底。 */
  async readAllChats(): Promise<number> {
    try {
      const tdl = TDLibService.getInstance();
      // 代际守卫: 预载循环较长 (最多 50 轮), 切号/reload 后旧批次中止, 防旧账号预载/标记
      const gen = this.loadGeneration;
      for (let round = 0; round < 50; round++) {
        const before = this.dialogs.length;
        try {
          await tdl.loadChats(100, false, 0);
        } catch (e) {
          break;   // 到底/瞬断: 已加载部分照常标记已读
        }
        if (gen !== this.loadGeneration) return 0;   // 切号: 中止预载与标记
        // updateNewChat 异步到达: 轮询等待落库 (最多 ~1s), 无增长结束预载
        for (let i = 0; i < 10; i++) {
          await new Promise<void>((resolve) => setTimeout(resolve, 100));
          if (gen !== this.loadGeneration) return 0;   // 轮询等待期间切号: 中止
          if (this.dialogs.length > before) break;
        }
        if (this.dialogs.length <= before) break;
      }
      // 完整 id 集合 = 预载后本地列表 ∪ getChats 开头兜底 (订阅未生效时保证至少覆盖前 100)
      const ids: number[] = [];
      const seen: Set<number> = new Set();
      const res = await tdl.getChats(100);
      if (gen !== this.loadGeneration) return 0;   // 预载后切号: 中止 (旧账号 id 不得标记新账号)
      const head: number[] = (res['chat_ids'] as number[]) ?? [];
      for (const id of head) {
        if (!seen.has(id)) {
          seen.add(id);
          ids.push(id);
        }
      }
      for (const d of this.dialogs) {
        if (!seen.has(d.id)) {
          seen.add(d.id);
          ids.push(d.id);
        }
      }
      let done = 0;
      const BATCH = 5;
      for (let i = 0; i < ids.length; i += BATCH) {
        if (gen !== this.loadGeneration) return 0;   // 标记期间切号: 中止
        const batch = ids.slice(i, i + BATCH);
        await Promise.all(batch.map((id: number) => tdl.markChatAsRead(id).catch(() => {})));
        done += batch.length;
      }
      if (gen !== this.loadGeneration) return 0;   // 本地清零前切号: 中止 (不误清新账号未读)
      // 本地立即清零未读 (服务端 updateChatReadInbox/unreadCount 会随后同步)
      for (const d of this.dialogs) {
        d.unreadCount = 0;
      }
      // 总未读回退本地求和 (清零后为 0), 不等服务端回流 (原: dock 角标保持旧权威值)
      this.totalUnreadCount = -1;
      this.notify();
      return done;
    } catch (e) {
      return 0;
    }
  }

  /** 归档全部标记已读 (F18 "归档已读全部" 委托入口)。
   *  完全镜像 readAllChats 结构: loadChats(100,true,0) 增量预载 ≤50 轮 → 轮询等待
   *  archivedList 增长 (updateNewChat 归档分支 unshift) → getChats(100,true) 开头兜底 →
   *  批量 markChatAsRead + 本地清零 unreadCount + cancelForChat 清通知栏 + requestNotify。
   *  需真机验证: 通知取消 (cancelForChat) 与归档角标清零在服务端回流前的表现 */
  async readAllArchived(): Promise<number> {
    try {
      const tdl = TDLibService.getInstance();
      // 代际守卫: 预载循环较长 (最多 50 轮), 切号/reload 后旧批次中止, 防旧账号预载/标记
      const gen = this.loadGeneration;
      for (let round = 0; round < 50; round++) {
        const before = this.archivedList.length;
        try {
          await tdl.loadChats(100, true, 0);
        } catch (e) {
          break;   // 到底/瞬断: 已加载部分照常标记已读
        }
        if (gen !== this.loadGeneration) return 0;   // 切号: 中止预载与标记
        // updateNewChat 异步到达: 轮询等待落库 (最多 ~1s), 无增长结束预载
        for (let i = 0; i < 10; i++) {
          await new Promise<void>((resolve) => setTimeout(resolve, 100));
          if (gen !== this.loadGeneration) return 0;   // 轮询等待期间切号: 中止
          if (this.archivedList.length > before) break;
        }
        if (this.archivedList.length <= before) break;
      }
      // 完整 id 集合 = 预载后本地归档列表 ∪ getChats 开头兜底 (订阅未生效时保证至少覆盖前 100)
      const ids: number[] = [];
      const seen: Set<number> = new Set();
      const res = await tdl.getChats(100, true);
      if (gen !== this.loadGeneration) return 0;   // 预载后切号: 中止 (旧账号 id 不得标记新账号)
      const head: number[] = (res['chat_ids'] as number[]) ?? [];
      for (const id of head) {
        if (!seen.has(id)) {
          seen.add(id);
          ids.push(id);
        }
      }
      for (const d of this.archivedList) {
        if (!seen.has(d.id)) {
          seen.add(d.id);
          ids.push(d.id);
        }
      }
      let done = 0;
      const BATCH = 5;
      for (let i = 0; i < ids.length; i += BATCH) {
        if (gen !== this.loadGeneration) return 0;   // 标记期间切号: 中止
        const batch = ids.slice(i, i + BATCH);
        await Promise.all(batch.map((id: number) => tdl.markChatAsRead(id).catch(() => {})));
        done += batch.length;
      }
      if (gen !== this.loadGeneration) return 0;   // 本地清零前切号: 中止 (不误清新账号未读)
      // 本地立即清零未读 (服务端 updateChatReadInbox/unreadCount 会随后同步)
      for (const d of this.archivedList) {
        d.unreadCount = 0;
      }
      // 归档已读同步清除通知栏残留 (select 只清选中会话, 批量已读需逐个取消)
      for (const d of this.archivedList) {
        Notifier.getInstance().cancelForChat(d.id);
      }
      // 总未读回退本地求和 (清零后为 0) + 请求 UI 刷新 (F18 委托完成后立即反映)
      this.totalUnreadCount = -1;
      this.requestNotify();
      return done;
    } catch (e) {
      return 0;
    }
  }

  /** 置顶会话数上限 getter (置顶入口按此截断/提示; load 成功与 updateOption 驱动刷新) */
  getPinnedChatCountMax(): number {
    return this.pinnedChatCountMax;
  }

  /** 刷新置顶上限: getOption 直调 (network 无封装/禁改故直调),
   *  解析 optionValueInteger.value (tl:10614); 失败/类型不符保持默认 5 (保守回退) */
  async refreshPinnedChatCountMax(): Promise<void> {
    try {
      const params: Record<string, Object | null> = { 'name': 'pinned_chat_count_max' };
      const res = await TDLibService.getInstance().send('getOption', params);
      const val = res['value'] as Record<string, Object> | undefined;
      if (val !== undefined && val !== null && (val['@type'] as string) === 'optionValueInteger') {
        // R-1 回归修复: optionValueInteger.value 为 int64 → TDLib JSON 恒序列化为字符串
        // (tl_json.h JsonInt64→JsonString), 原 typeof number 判定恒 false → 上限永不更新
        const n = Number(val['value']);
        if (Number.isFinite(n) && n >= 0) {
          this.pinnedChatCountMax = n;
        }
      }
    } catch (e) {
      // 失败/未就绪: 保持默认 5, 下次 load/updateOption 再试
    }
  }

  /** 全部会话已加载到底 (loadChats 404 后置位, 防滚动无限触发)。
   *  404 语义歧义: 连接未就绪时 loadChats 同样返回 404 (见 loadFolders 同款现象),
   *  误置位会使分页永久失效 → 由 refreshIncremental 重连成功后清位兜底,
   *  真到底时下次 loadMore 重收 404 再置位, 无损。 */
  private allChatsLoaded: boolean = false;

  /** 全部归档会话已加载到底 (loadChats 404 后置位, 防滚动无限触发); 歧义与兜底同 allChatsLoaded */
  private allArchivedLoaded: boolean = false;
  /** 归档分页进行中 (防 onReachEnd 高频触发重复 loadChats) */
  private archivedLoadingMore: boolean = false;

  /** 会话分页: 滚动到底部加载更多。
   *  1.8.66 分页唯一可靠路径: loadChats 增量预载 → TDLib 推送 updateNewChat 由 handleUpdate
   *  upsert 入列表 (getChats 只返回列表开头前 N 个, 会话数 >=100 后按数量比较恒"到底" → 原实现分页死端,
   *  >100 会话的账号列表永远比 PC 端少)。 */
  async loadMore(): Promise<void> {
    if (this.loadingMore || this.allChatsLoaded || this.dialogs.length === 0) return;
    this.loadingMore = true;
    try {
      const tdl = TDLibService.getInstance();
      const before = this.dialogs.length;
      try {
        await tdl.loadChats(50, false, 0);
      } catch (e) {
        // 仅 404 Not Found = 全部会话已加载; 网络瞬断/超时/未就绪等其余错误不判底,
        // 保留滚动再次触发重试 (误判底 → 分页永久失效, 会话数永远比 PC 端少)。
        // 注意 404 本身歧义: 连接未就绪时 loadChats 同样返回 404, 可能在此误置位;
        // 重连成功 (refreshIncremental) 后统一清位兜底, 真到底时下次滚动重收 404 再置位
        const err = e as TDError;
        if (err !== undefined && err !== null && err.code === 404) {
          this.allChatsLoaded = true;
        }
        return;
      }
      // updateNewChat 事件异步到达: 轮询等待新会话出现 (最多 ~1s)
      for (let i = 0; i < 10; i++) {
        await new Promise<void>((resolve) => setTimeout(resolve, 100));
        if (this.dialogs.length > before) {
          this.notify();
          return;
        }
      }
      // 超时无新会话: 再拉一轮兜底 (弱网推送延迟), 仍无则不判底, 下一轮滚动重试
      try {
        await tdl.loadChats(50, false, 0);
      } catch (e) {
        // 同上: 仅 404 判底, 其余错误视为瞬断保留重试
        const err = e as TDError;
        if (err !== undefined && err !== null && err.code === 404) {
          this.allChatsLoaded = true;
        }
        return;
      }
      await new Promise<void>((resolve) => setTimeout(resolve, 300));
      // 弱网下 updateNewChat 可能延迟到达: 双发后无增长不判底, 由下一轮滚动重试
      // (误判底 → 分页永久失效, 会话数永远比 PC 端少; 到底由 TDLib 推送 404/无新事件自然兜住)
      this.notify();
    } finally {
      this.loadingMore = false;
    }
  }

  /** 归档列表整体加载成功标志 (代际绑定: 记 loadGeneration, reload/切号自动失效 →
   *  失败/换号后下次展开强制重拉, 防部分失败残留列表永久短路; 蜂群审计 P1) */
  private archivedLoadedGen: number = -1;

  /** 加载归档会话列表 (首次展开时触发; force=true 清空缓存强制重拉) */
  async loadArchived(force: boolean = false): Promise<void> {
    if (this.archivedLoading || (!force && this.archivedLoadedGen === this.loadGeneration)) return;
    if (force) {
      this.archivedList = [];
      this.archivedById.clear();
      // 强制重拉后触底标记作废, 分页可继续 (防 force 拉满后 loadMoreArchived 永久短路)
      this.allArchivedLoaded = false;
    }
    this.archivedLoading = true;
    const gen = this.loadGeneration;
    try {
      const tdl = TDLibService.getInstance();
      // 预载成功标记: loadChats 失败被吞后 getChats 若"成功"返回空列表 (未预载列表),
      // 不能记账为成功 — 否则归档区永久空白且无恢复路径 (蜂群回归 P1 F1)
      let preloadOk: boolean = true;
      await tdl.loadChats(100, true, 0).catch(() => { preloadOk = false; });   // 归档列表预载 (tl:11471)
      // 代际守卫: reload/切号后旧批次作废, 防以旧账号归档数据回写 (与 load() 的 gen 机制一致)
      if (gen !== this.loadGeneration) return;
      const res = await tdl.getChats(100, true);
      const ids: number[] = (res['chat_ids'] as number[]) ?? [];
      const BATCH = 5;
      const all: TGDialog[] = [];
      for (let i = 0; i < ids.length; i += BATCH) {
        const batch = ids.slice(i, i + BATCH);
        const results = await Promise.all(batch.map((id: number) => this.safeGetChat(id)));
        for (const chat of results) {
          if (chat) {
            const dlg = tdChatToTGDialog(chat);
            this.applyArchiveOrder(dlg, chat);
            all.push(dlg);
          }
        }
        // 渐进刷新: 每批完成即重排+通知 (弱网下不再等 20 轮串行 getChat 全部完成后才渲染)
        if (gen !== this.loadGeneration) return;
        this.archivedList = this.sort(all.slice());
        this.archivedById.clear();
        for (const dlg of all) {
          this.archivedById.set(dlg.id, dlg);
        }
        this.syncByIdMap();
        this.notify();
      }
      if (gen !== this.loadGeneration) return;   // 批间切号: 丢弃, 防旧数据覆盖新列表
      // 整体成功 (预载成功 或 列表确实为空) → 记账; 空成功(预载失败+空返回)不记账 (蜂群回归 P1 F1)
      if (ids.length > 0 || preloadOk) {
        this.archivedLoadedGen = this.loadGeneration;
      }
      this.notify();
    } catch (e) {
      // 部分失败 (loadChats/getChats 抛错等): 保留已加载条目但不算成功 →
      // archivedLoadedGen 置 -1, 下次展开强制重拉补全; rethrow 让调用方
      // (DialogsScreen/ChatActions) 显示失败态而非误报"暂无归档会话" (蜂群回归 P1 F1/F2/P2-2)
      this.archivedLoadedGen = -1;
      throw new Error('loadArchived 失败: ' + JSON.stringify(e));
    } finally {
      this.archivedLoading = false;
    }
  }

  /** 归档会话分页: 归档视图滚动到底部加载更多 (原实现固定拉 100 条无分页)。
   *  1.8.66 getChats 无 offset (tl:11476), 游标 = loadChats 增量预载 → TDLib 推送
   *  updateNewChat 由 handleUpdate 归档分支 unshift 入列, 与主列表 loadMore 同一机制;
   *  分页增长后按 tdOrder (回退 lastMessageDate) 重排恢复"最新在前"的列表序
   *  (updateNewChat 到达序 = 加载序, 直接 unshift 会把更早的会话插到列表头)。 */
  async loadMoreArchived(): Promise<void> {
    if (this.archivedLoadingMore || this.allArchivedLoaded || this.archivedList.length === 0) return;
    this.archivedLoadingMore = true;
    try {
      const tdl = TDLibService.getInstance();
      const before = this.archivedList.length;
      try {
        await tdl.loadChats(50, true, 0);
      } catch (e) {
        // 仅 404 Not Found = 全部归档会话已加载; 网络瞬断/超时/未就绪等其余错误不判底,
        // 保留滚动再次触发重试 (误判底 → 归档分页永久失效)。
        // 404 语义歧义同主列表 loadMore (未就绪也返回 404, 可能误置位):
        // 重连成功 (refreshIncremental) 后清位兜底, 真到底时下次滚动重收 404 再置位
        const err = e as TDError;
        if (err !== undefined && err !== null && err.code === 404) {
          this.allArchivedLoaded = true;
        }
        return;
      }
      // updateNewChat 事件异步到达: 轮询等待新归档会话出现 (最多 ~1s)
      for (let i = 0; i < 10; i++) {
        await new Promise<void>((resolve) => setTimeout(resolve, 100));
        if (this.archivedList.length > before) {
          this.archivedList = this.sort(this.archivedList);
          this.notify();
          return;
        }
      }
      // 超时无新会话: 再拉一轮兜底 (弱网推送延迟), 仍无则不判底, 下一轮滚动重试
      try {
        await tdl.loadChats(50, true, 0);
      } catch (e) {
        // 同上: 仅 404 判底, 其余错误视为瞬断保留重试
        const err = e as TDError;
        if (err !== undefined && err !== null && err.code === 404) {
          this.allArchivedLoaded = true;
        }
        return;
      }
      await new Promise<void>((resolve) => setTimeout(resolve, 300));
      // 弱网下 updateNewChat 可能延迟到达: 双发后无增长不判底, 由下一轮滚动重试
      // (误判底 → 归档分页永久失效, 归档会话永远比 PC 端少)
      this.notify();
    } finally {
      this.archivedLoadingMore = false;
    }
  }

  /** 文件夹标签列表 (updateChatFolders 推送缓存, tl:10498; getChatListFolders 已不存在)。
   *  类型化返回 (契约 §4.3: UI 只消费类型模型, 不持 TDLib 原始 JSON); 映射统一走
   *  mapper tdFoldersToTabs — 原返原始 JSON 迫使调用方重复解析 name/icon (mapper 逻辑复制),
   *  现与 getFolders/getFolderTabs 同源同型。原始 chatFolderInfo 仅作内部缓存。 */
  async loadFolders(): Promise<TGFolderTab[]> {
    if (this.folders.length > 0) return this.getFolderTabs();
    // 失败冷却: 连接未就绪时 loadChats 会 Not Found, onChangeCb 每次 notify 都调本方法
    // → 无冷却会形成高频失败重试 (与 reload 风暴叠加刷爆请求队列)
    const now = Date.now();
    if (now - this.lastFoldersAttempt < Dialogs.RECONNECT_COOLDOWN_MS) {
      // R53 P3: 冷却期内重入返回当前缓存 (可能为空), 并安排到期自动重试 —
      // 原直接返回, 无后续外部调用时文件夹在冷却期后仍为空 (仅靠事件推送自愈)
      this.scheduleFoldersRetry();
      return this.getFolderTabs();
    }
    this.lastFoldersAttempt = now;
    // 冷启动竞态兜底 (R52 P1): load() 的订阅已提前至 loadChats 之前, 此处再保证独立调用
    // (FolderManagerPanel 打开面板/空列表重试, load() 可能尚未执行) 时订阅已就位 —
    // 防二次启动 binlog 已有文件夹数据时 TDLib 在订阅建立前完成推送, 文件夹 tab 永久为空
    if (!this.subscribed) {
      this.subscribeUpdates();
    }
    // 缓存空: 触发主列表预载, TDLib 初始化阶段会随 updateChatFolders 推送文件夹
    try {
      await TDLibService.getInstance().loadChats(20, false, 0);
    } catch (e) { /* 推送到达后 handleUpdate 会填充并 notify */ }
    // 推送窗口: 预载后轮询等待 updateChatFolders 落库 (最多 ~1s), 返回新鲜结果而非恒空
    // (原: 立即返回 → 调用方拿到空列表, 只能等下次 notify/冷却重试; 文件夹未配置时
    // 1s 后按空返回, 冷却期内后续调用直接命中冷却分支, 无叠加延迟)
    for (let i = 0; i < 10; i++) {
      if (this.folders.length > 0) break;
      await new Promise<void>((resolve) => setTimeout(resolve, 100));
    }
    return this.getFolderTabs();
  }

  /** 冷却结束后自动重试 loadFolders (R53 P3: 单次定时器防叠加; 文件夹推送到达/切号后自然失效) */
  private scheduleFoldersRetry(): void {
    if (this.foldersRetryTimer !== 0) return;
    this.foldersRetryTimer = setTimeout((): void => {
      this.foldersRetryTimer = 0;
      this.loadFolders().catch(() => {});
    }, Dialogs.RECONNECT_COOLDOWN_MS) as number;
  }

  /** 文件夹标签列表 (类型模型, 契约 §4.3: UI 列表只消费类型化数据, 不持 TDLib 原始 JSON)。
   *  与 getFolderTabs 等价 — 均经 mapper tdFoldersToTabs 从内部 raw 缓存映射; raw 引用不变
   *  返回同一数组 (UI 引用短路)。原返原始 JSON, 调用方需自行解析 name/icon (与 mapper 逻辑
   *  重复), 已对齐 mapper 类型化输出。 */
  getFolders(): TGFolderTab[] {
    return this.getFolderTabs();
  }

  /**
   * 文件夹标签列表 (类型模型, 契约 §4.3: UI 列表只消费类型化数据, 不持 TDLib 原始 JSON)。
   * 按 raw folders 引用惰性重建: 引用不变返回同一数组 (UI 引用短路; getFolders/loadFolders
   * 同源委托本方法, updateChatFolders 整体替换引用时自然重建)。
   */
  getFolderTabs(): TGFolderTab[] {
    if (this.folderTabsRawRef !== this.folders) {
      this.folderTabsRawRef = this.folders;
      this.folderTabsCache = tdFoldersToTabs(this.folders);
    }
    return this.folderTabsCache;
  }

  /** 指定文件夹会话缓存 (loadFolderChats 填充; 未加载时为空数组) */
  getFolderChats(folderId: number): TGDialog[] {
    return this.folderChats.get(folderId) ?? [];
  }

  /** 文件夹未读总数: 优先 folderChats 缓存聚合; 未加载时聚合主列表同文件夹会话 (folderId 由 mapper 填充) */
  getFolderUnread(folderId: number): number {
    const cached = this.folderChats.get(folderId);
    let total = 0;
    if (cached !== undefined) {
      for (const d of cached) {
        total += d.unreadCount;
      }
      return total;
    }
    for (const d of this.dialogs) {
      if (d.folderId === folderId) {
        total += d.unreadCount;
      }
    }
    return total;
  }

  /** 文件夹变更后失效缓存并通知 UI 重载 tab */
  invalidateFolders(): void {
    this.folders = [];
    this.folderChats.clear();
    // 在飞文件夹加载 promise 一并作废, 防完成后用旧数据回填缓存
    this.folderLoading.clear();
    this.notify();
  }

  /** 当前激活文件夹 id (0=全部会话; setActiveFolder 切换, FolderSideBar tab 点击驱动)。
   *  R55 集成: FolderSideBar tab 点击调用 setActiveFolder 触发数据层切换 + 预载 folder 会话,
   *  与父级 onSelect→selectedFolderId 下发互补 (数据层切换 + 选中态同步), 不破坏纯展示契约 */
  private activeFolderId: number = 0;

  /** 读取当前激活文件夹 id (0=全部会话; 供父级/MainWindowColumns 据此渲染主列表或 folder 会话) */
  getActiveFolder(): number {
    return this.activeFolderId;
  }

  /** 切换当前激活文件夹: 设置 activeFolderId, folderId>0 时预载该文件夹会话, 通知 UI 刷新。
   *  FolderSideBar tab 点击调用 (与 onSelect 上抛互补: 数据层切换 + 父级选中态同步);
   *  幂等: 同 id 不重复触发; folderId>0 时 loadFolderChats 缓存命中即时返回, 未加载则异步拉取 */
  setActiveFolder(folderId: number): void {
    if (this.activeFolderId === folderId) return;
    this.activeFolderId = folderId;
    if (folderId > 0) {
      // 预载该文件夹会话 (loadFolderChats 缓存命中即时返回, 未加载则异步拉取并 notify)
      this.loadFolderChats(folderId).then((): void => {
        this.notify();
      }).catch((): void => {});
    }
    this.notify();
  }

  /** 加载指定文件夹的会话 (chatListFolder), 缓存。
   *  并发调用复用进行中 Promise (旧 Set 守卫并发时返回 [] → 空列表竞态), 完成后删除条目。 */
  async loadFolderChats(folderId: number): Promise<TGDialog[]> {
    const cached = this.folderChats.get(folderId);
    if (cached !== undefined) return cached;
    const inFlight = this.folderLoading.get(folderId);
    if (inFlight !== undefined) return inFlight;
    const promise: Promise<TGDialog[]> = this.fetchFolderChats(folderId);
    this.folderLoading.set(folderId, promise);
    return promise;
  }

  private async fetchFolderChats(folderId: number): Promise<TGDialog[]> {
    try {
      const tdl = TDLibService.getInstance();
      const gen = this.loadGeneration;
      await tdl.loadChats(100, false, folderId).catch(() => {});   // 文件夹列表预载 (tl:11471)
      // 代际守卫: reload/切号后旧批次作废, 防旧账号文件夹会话写入 byId/缓存
      if (gen !== this.loadGeneration) return [];
      const res = await tdl.getChats(100, false, folderId);
      const ids: number[] = (res['chat_ids'] as number[]) ?? [];
      const BATCH = 5;
      const all: TGDialog[] = [];
      for (let i = 0; i < ids.length; i += BATCH) {
        const batch = ids.slice(i, i + BATCH);
        const results = await Promise.all(batch.map((id: number) => this.safeGetChat(id)));
        for (const chat of results) {
          if (chat) {
            const dlg = tdChatToTGDialog(chat);
            // R52 P2: 文件夹行序键补齐为 chatListFolder 位 order (原 tdOrder 为主列表位/空,
            // 后续文件夹位事件重排无一致键)
            this.applyFolderOrder(dlg, chat);
            all.push(dlg);
          }
        }
      }
      if (gen !== this.loadGeneration) return [];   // 批间切号: 丢弃 (在飞条目由 finally 清理)
      // 代际守卫通过后写入 byId (原: byId 写入在守卫之前, 切号窗口旧账号会话会污染新账号 byId)
      // 文件夹会话逐条并入 byId (仅作 getById/getSelected 兜底查询, 不污染 dialogs 主列表
      // —— 文件夹会话与主列表有重叠且列表序不同, 已存在时保留主列表版本)
      for (const dlg of all) {
        // R53 P2: 归档行同样优先保留 — 归档会话不在 byId, 原仅判 byId 会把归档会话的
        // 文件夹行写入 byId/byIdMap 覆盖归档行 (事件双表查询按 byId 优先命中文件夹行)
        if (!this.byId.has(dlg.id) && !this.archivedById.has(dlg.id)) {
          this.byId.set(dlg.id, dlg);
          this.byIdMap.set(dlg.id, dlg);
        }
      }
      this.folderChats.set(folderId, all);
      return all;
    } finally {
      this.folderLoading.delete(folderId);
    }
  }

  /** 会话从所有列表彻底移除 (删除会话: RemovedFromList 主列表 / updateNewChat 空 chat_lists),
   *  同步清理主列表/归档/文件夹缓存与选中态, 防已删会话行残留 */
  private removeChatEverywhere(chatId: number): void {
    this.dialogs = this.dialogs.filter((d: TGDialog): boolean => d.id !== chatId);
    this.byId.delete(chatId);
    this.byIdMap.delete(chatId);
    this.archivedList = this.archivedList.filter((d: TGDialog): boolean => d.id !== chatId);
    this.archivedById.delete(chatId);
    this.removeFromFolderChats(chatId);
    // 未读投票缓存随会话删除清理 (16-7; 防同 id 会话重加后残留旧计数)
    this.unreadPollVotesById.delete(chatId);
    // F31 (R49): 密聊状态缓存随会话删除清理 (防同 id 会话重加后残留旧状态)
    this.secretChatStates.delete(chatId);
    const wasSelected: boolean = this.selectedId === chatId;
    if (wasSelected) {
      this.selectedId = 0;
      // 原选中会话被删除: 同步关闭 History 显示态 (防中栏残留已删会话的消息/标题/错误)
      History.getInstance().close();
    }
  }

  /** 从所有文件夹缓存中移除会话 (移出主列表/删除会话时同步, 防文件夹 tab 列表与未读过期) */
  private removeFromFolderChats(chatId: number): void {
    this.folderChats.forEach((arr: TGDialog[], key: number) => {
      const kept = arr.filter((d: TGDialog): boolean => d.id !== chatId);
      if (kept.length !== arr.length) {
        this.folderChats.set(key, kept);
      }
    });
  }

  private applyList(list: TGDialog[]): void {
    // R63-B3b: 入参重复 id 扫描 + 防御性去重 (保末次出现, 与 byId.set 覆盖语义一致) —
    // 双行真因定位: 入参即含重复 → 上游 (getChats/分批累积); 合并后仍重复 → 本方法合并环
    const seenIn: Set<number> = new Set<number>();
    let dupIn: number = 0;
    const dedup: TGDialog[] = [];
    for (const d of list) {
      if (seenIn.has(d.id)) {
        dupIn++;
        dedup[dedup.length - 1] = d;   // 同 id 后者覆盖前者占位
      } else {
        seenIn.add(d.id);
        dedup.push(d);
      }
    }
    if (dupIn > 0) {
      L.warn('B3b applyList 入参重复 id n=%{public}d / total=%{public}d', dupIn, list.length);
    }
    list = dedup;
    this.byId.clear();
    for (const dlg of list) {
      this.byId.set(dlg.id, dlg);
    }
    // 批间到达的 updateNewChat 新会话不在 getChats 结果中: 合并保留 (原: 整体替换 → 新会话行丢失)
    for (const d of this.dialogs) {
      if (!this.byId.has(d.id)) {
        list.push(d);
        this.byId.set(d.id, d);
      }
    }
    this.dialogs = this.sort(list);
    // R63-B3b 诊断: 合并+排序后终态重复扫描 (理论不可达, 达成即渲染双行实锤)
    const seenOut: Set<number> = new Set<number>();
    for (const d of this.dialogs) {
      if (seenOut.has(d.id)) {
        L.warn('B3b applyList 终态重复 id=%{public}d', d.id);
        break;
      }
      seenOut.add(d.id);
    }
  }

  private sort(list: TGDialog[]): TGDialog[] {
    const arr = list.slice();
    arr.sort((a: TGDialog, b: TGDialog): number => {
      // 置顶优先; 置顶区内部同样按 tdOrder 降序 → 对齐 TDLib 置顶序号
      // (toggleChatIsPinned 置顶时 order 为置顶区新最大值, 最新置顶排最前;
      // 原: 置顶区按 lastMessageDate 排, 服务端置顶序丢失)
      if (a.isPinned !== b.isPinned) return a.isPinned ? -1 : 1;
      // 服务端权威排序: chatPosition.order (tl:3514, int64 字符串, 大者靠前)。
      // 双 order 空 (位置未推送) 时回退最后消息时间降序; R54 B2: 同刻消息再按
      // chat.id 降序 — 对齐 TDLib 排序键 (order, chat_id) 二元组 (DialogDate.cpp:60-64),
      // 原仅比时间 → 同秒多条会话次序与官方不一致 (且不稳定排序下位置漂移)
      if (a.tdOrder.length > 0 && b.tdOrder.length > 0) {
        const cmp = Dialogs.compareOrder(b.tdOrder, a.tdOrder);
        if (cmp !== 0) return cmp;
      }
      const byDate = b.lastMessageDate - a.lastMessageDate;
      if (byDate !== 0) return byDate;
      return b.id - a.id;
    });
    return arr;
  }

  /** 64 位十进制大数比较 (chatPosition.order 为 int64 字符串, 无前导零):
   *  先比长度、等长按字典序 —— 零依赖, 规避 BigInt 兼容风险。 */
  private static compareOrder(a: string, b: string): number {
    if (a.length !== b.length) return a.length - b.length;
    if (a === b) return 0;
    return a < b ? -1 : 1;
  }

  /** 归档位 order 补齐: mapper 仅存 chatListMain 位 order (TDLibMappers.ets:1660),
   *  归档会话经 tdChatToTGDialog 后 tdOrder 恒为空 → 归档排序退化为 lastMessageDate。
   *  从 chat.positions 提取 chatListArchive 位 order 就地补齐, 使归档列表真正按服务端 order 重排。 */
  private applyArchiveOrder(dlg: TGDialog, chat: Record<string, Object>): void {
    const positions = chat['positions'] as Object[] | undefined;
    if (positions === undefined || positions === null || dlg.tdOrder.length > 0) return;
    for (const p of positions) {
      const pRec = p as Record<string, Object>;
      const listObj = pRec['list'] as Record<string, Object> | undefined;
      if (listObj !== undefined && listObj !== null && (listObj['@type'] as string) === 'chatListArchive') {
        const order = pRec['order'];
        if (order !== undefined && order !== null) {
          dlg.tdOrder = String(order);
        }
        return;
      }
    }
  }

  /** 文件夹位 order 补齐 (R52 P2, 与 applyArchiveOrder 同 idiom): 文件夹缓存行经
   *  tdChatToTGDialog 后 tdOrder 为主列表位 order 或空, 与文件夹位 order 不同源 —
   *  文件夹 tab 若要按服务端 order 重排, 行序键必须为 chatListFolder 位; 从
   *  chat.positions 提取并就地覆盖 (无文件夹位则保持原值, 排序退化为 lastMessageDate);
   *  isPinned 同样取文件夹位 (mapper 按任一列表置位, 文件夹位为准更贴近文件夹 tab 语义) */
  private applyFolderOrder(dlg: TGDialog, chat: Record<string, Object>): void {
    const positions = chat['positions'] as Object[] | undefined;
    if (positions === undefined || positions === null) return;
    for (const p of positions) {
      const pRec = p as Record<string, Object>;
      const listObj = pRec['list'] as Record<string, Object> | undefined;
      if (listObj !== undefined && listObj !== null && (listObj['@type'] as string) === 'chatListFolder') {
        const order = pRec['order'];
        if (order !== undefined && order !== null) {
          dlg.tdOrder = String(order);
        }
        dlg.isPinned = (pRec['is_pinned'] as boolean) ?? dlg.isPinned;
        return;
      }
    }
  }

  /** 事件载荷 positions 即时消费 (R52 P2): updateChatLastMessage/updateChatDraftMessage
   *  均携带 vector<chatPosition> (tl:10406, 该会话在各列表的全部位置), 处理分支原只更新
   *  消息/草稿字段后按旧 order 重排, 排序收敛依赖后续独立 updateChatPosition 事件 —
   *  而该事件仅消费主/归档位, 文件夹缓存行收不到 → 新消息后文件夹内排序错序。
   *  按行所属列表逐位消费: 主列表行取 chatListMain 位, 归档行取 chatListArchive 位,
   *  文件夹行 (与主列表行为独立对象, 按 chatId 定位) 取 chatListFolder 位, 就地重排。
   *  返回是否消费了任一位置 (调用方无匹配位置时保留原回退重排路径)。 */
  private applyPositions(chatId: number, dlg: TGDialog, positions: Object[] | undefined): boolean {
    if (positions === undefined || positions === null) return false;
    let applied: boolean = false;
    for (const p of positions) {
      const pRec = p as Record<string, Object>;
      const listObj = pRec['list'] as Record<string, Object> | undefined;
      if (listObj === undefined || listObj === null) continue;
      const listType: string = listObj['@type'] as string;
      const order = pRec['order'];
      // R54 B2: order=0 = 从该列表移除 (tl:10406 明文 "If new order is 0, then the chat
      // needs to be removed from the list") — 原实现把 order 0 当最小排序键排到底部,
      // 被移除的会话行永久残留 (主列表/归档/文件夹三处同病)
      const isZeroOrder: boolean = order !== undefined && order !== null && Number(order) === 0;
      const newOrder: string | undefined = order !== undefined && order !== null ? String(order) : undefined;
      const newPinned: boolean = (pRec['is_pinned'] as boolean) ?? false;
      if (listType === 'chatListMain') {
        // 主列表位: 仅当行在主列表中 (文件夹专属会话无主列表行, 其 order 归文件夹位,
        // 若按主列表位写会污染文件夹排序键)
        const idx = this.dialogs.findIndex((d: TGDialog): boolean => d.id === chatId);
        if (idx >= 0) {
          if (isZeroOrder) {
            this.dialogs.splice(idx, 1);
            this.syncByIdMap();
          } else {
            if (newOrder !== undefined) dlg.tdOrder = newOrder;
            dlg.isPinned = newPinned;
            this.dialogs = this.sort(this.dialogs);
          }
          applied = true;
        }
      } else if (listType === 'chatListArchive') {
        const idx = this.archivedList.findIndex((d: TGDialog): boolean => d.id === chatId);
        if (idx >= 0) {
          if (isZeroOrder) {
            this.archivedList.splice(idx, 1);
            this.syncByIdMap();
          } else {
            if (newOrder !== undefined) dlg.tdOrder = newOrder;
            dlg.isPinned = newPinned;
            this.archivedList = this.sort(this.archivedList);
          }
          applied = true;
        }
      } else if (listType === 'chatListFolder') {
        // 文件夹缓存行: 与主列表行为独立对象, 按 chatId 定位就地更新 order/pinned 并重排;
        // order=0 移除该文件夹行
        this.folderChats.forEach((arr: TGDialog[], fid: number): void => {
          const idx = arr.findIndex((d: TGDialog): boolean => d.id === chatId);
          if (idx < 0) return;
          if (isZeroOrder) {
            arr.splice(idx, 1);
          } else {
            const row = arr[idx];
            if (newOrder !== undefined) row.tdOrder = newOrder;
            row.isPinned = newPinned;
          }
          this.folderChats.set(fid, this.sort(arr));
          applied = true;
        });
      }
    }
    return applied;
  }

  private upsert(dlg: TGDialog): void {
    // 24-1: 收藏夹会话 (self chat, 会话 id == 本人 user_id) 标题本地化 — TDLib 对 self user 恒下发
    // 英文 "Saved Messages" (chat.title/first_name, 与当前语言无关), PC 在 data_peer.cpp:1102 用
    // lng_saved_messages 本地化; 此处数据层统一覆盖 d.title (会话列表行/顶栏/资料页标题同源),
    // 覆盖所有 upsert 入口 (load/updateNewChat/归档); updateUser 仅刷新 __tdUser.firstName 不触 title
    const myId: number = AppConfig.getInstance().currentUserId;
    if (myId > 0 && dlg.id === myId && dlg.chatType === ChatType.Private) {
      dlg.title = savedMessagesTitle();
    }
    // F31 (R49): updateSecretChat 可能先于 updateNewChat 到达 → 用缓存回填密聊建立状态
    const cachedSc = this.secretChatStates.get(dlg.id);
    if (cachedSc !== undefined) {
      dlg.secretChatState = cachedSc;
    }
    // 判重: TDLib 批量 getChat 会为每个 chat 发 updateNewChat, 与 load() 交错执行时
    // 直接 concat 会产生重复会话行。已存在则保实例就地刷新, 否则追加。
    const idx = this.dialogs.findIndex((d: TGDialog): boolean => d.id === dlg.id);
    if (idx >= 0) {
      // B3: 已知会话保实例终身稳定 — 原整体替换 (this.dialogs[idx] = dlg, dlg 每次 new)
      // 使行组件 (LazyForEach 同键 onDataChange 不重建行, TGDialogRow.ets 同键不刷新自证)
      // 仍持旧实例 → @Trace 原地改新实例无观察者, 未读徽标等内容滞留到下次结构变化才自愈。
      // 改 applyRowSnapshot 全字段拷贝进既有实例 prev, 行组件持有对象终身同一, @Trace
      // 字段赋值即驱动 UI 刷新; 仅排序键 (tdOrder/isPinned/lastMessageDate) 变化时重排全表 —
      // updateNewChat 对已知会话高频重播且内容常未变, 原每次全表 O(n log n) 排序
      // 在 250ms notify 节流之外执行, 批量到达时叠加 (R52 P3)
      const prev = this.dialogs[idx];
      // R53 P3: updateNewChat 重播保护 — 重播载荷可能不含完整 positions (tdChatToTGDialog
      // 后 tdOrder 空/isPinned=false), 直接替换并按空键比对会在行内容未变时误触发全表重排
      // (瞬时跳位, 待 updateChatPosition 收敛); 载荷缺位时沿用原位行排序键 — 权威位置由
      // updateChatPosition 就地更新 (该事件先改行再重排), 不会误锁真实取消置顶
      if (dlg.tdOrder.length === 0 && prev.tdOrder.length > 0) {
        dlg.tdOrder = prev.tdOrder;
      }
      if (!dlg.isPinned && prev.isPinned) {
        dlg.isPinned = true;
      }
      // 排序键变化判定须在拷贝前: applyRowSnapshot 后 prev 与 dlg 逐字段相等,
      // 拷后比对恒不比出变化 (与现 sortKeyChanged(旧prev, 修正后dlg) 语义等价)
      const sortChanged: boolean = this.sortKeyChanged(prev, dlg);
      this.applyRowSnapshot(prev, dlg);
      this.byId.set(prev.id, prev);
      this.byIdMap.set(prev.id, prev);
      if (sortChanged) {
        this.dialogs = this.sort(this.dialogs);
      }
    } else {
      this.byId.set(dlg.id, dlg);
      this.byIdMap.set(dlg.id, dlg);
      this.dialogs.push(dlg);
      this.dialogs = this.sort(this.dialogs);
    }
  }

  /** B3: 行快照全字段拷贝 (已知会话保实例 — 行组件持有对象终身同一, @Trace 原地刷新生效)。
   *  dst=既有行实例 (this.dialogs 中原位对象), src=tdChatToTGDialog 新载荷; 拷贝后 dst
   *  内容与"整体替换"等价, 但实例不变。id 恒等不拷; sig 为 ds.update 管理缓存 (src 构造点
   *  恒空, 拷 undefined 会抹掉行签名) 不拷; 可选缓存字段 (__tdUser/__tdChat/__tdPhotoFileId/
   *  通知设置覆盖项) src 为 undefined 时保留 dst 现值 — 防轻量载荷抹掉既有缓存
   *  (syncFolderRow 同款防御, 较原整体替换丢弃缓存严格更优); typingUsers 直接引用赋值
   *  (src 为一次性新实例, 无别名共享, 免 slice 拷贝分配)。字段清单对照 TGDialog
   *  (Models.ets:686-766) 逐项过, 宁多勿漏。 */
  private applyRowSnapshot(dst: TGDialog, src: TGDialog): void {
    dst.title = src.title;
    dst.photoUrl = src.photoUrl;
    dst.lastMessage = src.lastMessage;
    dst.lastMessageDate = src.lastMessageDate;
    dst.lastMessageFromId = src.lastMessageFromId;
    dst.lastMessageFromName = src.lastMessageFromName;
    dst.unreadCount = src.unreadCount;
    dst.unreadMentionsCount = src.unreadMentionsCount;
    dst.unreadReactionsCount = src.unreadReactionsCount;
    dst.isPinned = src.isPinned;
    dst.isMuted = src.isMuted;
    dst.muteFor = src.muteFor;
    dst.isVerified = src.isVerified;
    dst.isForum = src.isForum;
    dst.isDraft = src.isDraft;
    dst.draft = src.draft;
    dst.draftReplyToId = src.draftReplyToId;
    dst.typingUsers = src.typingUsers;
    dst.lastMessageMediaType = src.lastMessageMediaType;
    dst.lastMessageIsOutgoing = src.lastMessageIsOutgoing;
    dst.lastMessageIsRead = src.lastMessageIsRead;
    dst.markAsUnread = src.markAsUnread;
    dst.chatType = src.chatType;
    dst.secretChatState = src.secretChatState;
    dst.topMessageId = src.topMessageId;
    dst.readInboxMaxId = src.readInboxMaxId;
    dst.readOutboxMaxId = src.readOutboxMaxId;
    dst.unreadReactions = src.unreadReactions;
    dst.pinnedMessageId = src.pinnedMessageId;
    dst.pendingJoinRequests = src.pendingJoinRequests;
    dst.messageSenderId = src.messageSenderId;
    dst.availableSenders = src.availableSenders;
    dst.folderId = src.folderId;
    dst.tdOrder = src.tdOrder;
    dst.isChannel = src.isChannel;
    dst.isGroup = src.isGroup;
    if (src.disableMentionNotifications !== undefined) {
      dst.disableMentionNotifications = src.disableMentionNotifications;
    }
    if (src.useDefaultDisableMentionNotifications !== undefined) {
      dst.useDefaultDisableMentionNotifications = src.useDefaultDisableMentionNotifications;
    }
    if (src.__tdUser !== undefined) dst.__tdUser = src.__tdUser;
    if (src.__tdChat !== undefined) dst.__tdChat = src.__tdChat;
    if (src.__tdPhotoFileId !== undefined) dst.__tdPhotoFileId = src.__tdPhotoFileId;
  }

  /** 排序键变化判定 (修复3: 排序短路) — 仅排序键变化时全表 O(n log n) 重排,
   *  避免高频 updateNewChat 重播对已知会话的无效重排 (R52 P3 原短路仅 3 字段)。
   *  sort 方法按 isPinned → tdOrder → lastMessageDate 排序;
   *  补 unreadCount/folderId: 这两个字段变化时虽非 sort 直接键, 但需保证列表一致性
   *  (folderId 变化意味会话归属改变, unreadCount 变化在批量 getChat 重播时需重评)。 */
  private sortKeyChanged(a: TGDialog, b: TGDialog): boolean {
    return a.tdOrder !== b.tdOrder
      || a.isPinned !== b.isPinned
      || a.unreadCount !== b.unreadCount
      || a.folderId !== b.folderId
      || a.lastMessageDate !== b.lastMessageDate;
  }

  private notify(): void {
    // 合并节流。首次调用立即扇出 (交互响应), 后续 250ms 窗口内的调用合并为一次。
    // 状态字段已在调用前改好, 这里只控制 UI 刷新频率, 不影响数据正确性。
    if (this.notifyTimer === 0) {
      this.fanout();
      this.notifyTimer = setTimeout((): void => {
        this.notifyTimer = 0;
        if (this.notifyDirty) {
          this.notifyDirty = false;
          this.fanout();
        }
      }, 250) as number;
      return;
    }
    this.notifyDirty = true;
  }

  /** 立即扇出 (清 250ms 合并节流; select 等关键路径需 UI 立即响应, 不等节流窗口) */
  private notifyNow(): void {
    if (this.notifyTimer !== 0) {
      clearTimeout(this.notifyTimer);
      this.notifyTimer = 0;
      this.notifyDirty = false;
    }
    this.fanout();
  }

  private fanout(): void {
    // 桌面角标同步未读总数 (setBadgeNumber 内部按值去重)。R52 P2: 改用权威值
    // getTotalUnread() — updateUnreadMessageCount 含未加载会话, 本地求和仅覆盖已加载
    // 列表, >100 会话账号 dock 角标低估; 与 MainWindow 头部角标 (getTotalUnread) 同源口径
    const totalUnread = this.getTotalUnread();
    Notifier.getInstance().setBadge(totalUnread);
    // 桌面服务卡片未读数同步 (主 App → formProvider.updateForm → 卡片)
    // X20 短路门: 无卡片注册时跳过 update (registry 空 → 聚合/拼接/去重全免,
    // 未读热路径默认场景); 未 init 时 hasForms 同样返回 false。fire-and-forget,
    // 不阻塞 fanout; update 内部仍有去重 (有卡片但数据未变化时跳过推送)
    if (FormCardUpdater.getInstance().hasForms()) {
      FormCardUpdater.getInstance().update(this.dialogs).catch(() => {});
    }
    for (const cb of this.listeners) {
      try {
        cb(this.dialogs);
      } catch (e) {
        // 诊断留痕: 单个监听器异常不再静默 (异常监听器会导致该 UI 组件永久不刷新,
        // 症状如"点会话中栏不刷新"而第三栏正常 — 第三栏是独立监听器不受影响)
        // R53 P3: JSON.stringify 序列化 Error 产出 '{}' (堆栈丢失), 统一改 stack/message
        L.error('Dialogs.fanout 监听器异常: %{public}s',
          e instanceof Error ? (e.stack ?? e.message) : String(e));
      }
    }
  }

  /** 订阅 TDLib 实时更新 (单次订阅)。
   *  回调存为实例字段, dispose() 可退订 (防账号切换监听器泄漏)。 */
  private subscribeUpdates(): void {
    if (this.subscribed) return;
    this.subscribed = true;
    this.updateCb = (update: Record<string, Object>): void => {
      this.handleUpdate(update);
    };
    TDLibService.getInstance().onUpdate(this.updateCb);
    // 断线恢复: 断网期间 update 事件丢失, 恢复后增量补载新会话。
    // 节流 10s: 代理/弱网下连接状态 ready↔非ready 振荡时, 防 reload 风暴
    // (旧实现 reset() 清空列表 + loadChats, 每 250ms 一次, TDLib 未就绪返回
    // Not Found → 无限循环刷爆请求队列, getChatHistory/downloadFile 全部饿死,
    // 表现为图片/头像/消息加载不出来)。
    this.reconnectCb = (): void => {
      const now = Date.now();
      if (now - this.lastReconnectRefresh < Dialogs.RECONNECT_COOLDOWN_MS) return;
      this.lastReconnectRefresh = now;
      if (this.loaded && this.dialogs.length > 0) {
        this.refreshIncremental().catch(() => {});
      }
      // FIX-46-4: 连接恢复后补拉当前会话消息 — History 自身 reconnectCb 仅在空会话/
      // 错误态重载 (History.ets:2664), 有内容时只 markRead+autoDownloadMedia, 后台断流
      // 期间错过的消息增量在此兜底。loadNewer 以最新正 id 为锚拉更新窗口 (getChatHistory
      // 负 offset, History.ets:1173), 话题/收藏子区上下文自适配, 无滚动跳变; 幂等:
      // 空会话/无更新/在途 (loadingNewer) 时短路不发请求。与列表补拉共用 10s 冷却。
      const h = History.getInstance();
      if (h.getDialogId() !== 0 && h.hasMessages()) {
        h.loadNewer().catch(() => {});
      }
    };
    TDLibService.getInstance().onReconnected(this.reconnectCb);
  }

  /** 重连后增量刷新: 补载新会话 (不清空现有列表, 防列表闪烁+头像重新预载)。
   *  断线期间的 updateNewChat 事件已丢失, 用 loadChats+getChats 找出缺失会话补齐;
   *  已有会话保留 (其内容由 TDLib 后续 update 增量同步)。 */
  private async refreshIncremental(): Promise<void> {
    try {
      const tdl = TDLibService.getInstance();
      const gen = this.loadGeneration;
      await tdl.loadChats(100, false, 0);
      const res = await tdl.getChats(100);
      // 404 判底歧义兜底: 未就绪时 loadChats 同样返回 404, 断网/振荡期间可能误置
      // allChatsLoaded/allArchivedLoaded → 分页永久失效。loadChats+getChats 成功 = 连接已健康,
      // 清除触底标志放行重试 (真到底时下次 loadMore/loadMoreArchived 会重收 404 再置位, 无损)
      this.allChatsLoaded = false;
      this.allArchivedLoaded = false;
      const ids: number[] = (res['chat_ids'] as number[]) ?? [];
      let changed: boolean = false;
      for (const id of ids) {
        if (gen !== this.loadGeneration) return;   // 切号后旧批次作废, 防旧账号会话写回新列表
        if (this.byId.has(id)) continue;
        try {
          const chat = await tdl.getChat(id);
          if (chat) {
            this.upsert(tdChatToTGDialog(chat));
            changed = true;
          }
        } catch (e) {
          // 单个会话失败跳过 (网络仍不稳, 下轮重连再补)
        }
      }
      if (changed) this.notify();
    } catch (e) {
      // 重连后请求仍失败: 保持现状, 等待下次恢复
    }
  }

  private handleUpdate(update: Record<string, Object>): void {
    const t = update['@type'] as string;
    if (t === 'updateNewChat') {
      const chat = update['chat'] as Record<string, Object> | undefined;
      if (chat) {
        const chatId = chat['id'] as number;
        // chat.chat_lists:vector<ChatList> (tl:3596), 旧 chat_list 字段不存在
        const cls = chat['chat_lists'] as Object[] | undefined;
        // 空 chat_lists = 已删除会话 (deleteChat 后 TDLib 保留 chat 但不在任何列表):
        // 不上屏且清理本地残留 (原实现仅判 inArchive → 已删会话被重新 upsert 回主列表)
        if (cls !== undefined && cls.length === 0) {
          this.removeChatEverywhere(chatId);
          this.notify();
          return;
        }
        // B04-02/F70: 列表归属判定 — 遍历 chat_lists 逐项比对 @type (判据同归档分支:
        // chatListMain 与 chatListArchive 互斥 (tl 契约), 命中归档即可跳出)
        let inArchive = false;
        let inMain = false;
        if (cls !== undefined) {
          for (const clItem of (cls as Object[])) {
            const clRec = clItem as Record<string, Object>;
            const clType = clRec['@type'] as string;
            if (clType === 'chatListArchive') {
              inArchive = true;
              break;
            }
            if (clType === 'chatListMain') {
              inMain = true;
            }
          }
        }
        if (inArchive) {
          // 新会话直接入归档: 同步归档列表 (原缺失: 归档区展开时新归档会话不可见)
          const dlg = tdChatToTGDialog(chat);
          this.applyArchiveOrder(dlg, chat);
          if (!this.archivedById.has(dlg.id)) {
            this.archivedList.unshift(dlg);
            this.archivedById.set(dlg.id, dlg);
            this.byIdMap.set(dlg.id, dlg);
            // 按 order 重排 (原: unshift 不重排 → 新会话恒在列表头, 忽略服务端顺序)
            this.archivedList = this.sort(this.archivedList);
            this.notify();
          }
        } else if (inMain || this.dialogs.some((d: TGDialog): boolean => d.id === chatId)) {
          // B04-02/F70: 仅含 chatListFolder 的文件夹专属会话 (fetchFolderChats 批量
          // getChat 广播 updateNewChat 的典型场景) 不 upsert 入主列表 — 文件夹缓存由
          // fetchFolderChats 维护 (:884-919), 误入会污染主列表 (R48 B04-02);
          // 主列表引用已存在时仍 upsert 刷新 (TDLib 对已知会话重播 updateNewChat,
          // upsert 原位替换不新增行, 列表归属收敛由 updateChatRemovedFromList 驱动)
          this.upsert(tdChatToTGDialog(chat));
          this.notify();
        }
        // else: 文件夹专属会话 (仅 chatListFolder, 无主列表引用) — 忽略, 不上屏
      }
    } else if (t === 'updateChatLastMessage') {
      const chatId = update['chat_id'] as number;
      const dlg = this.byId.get(chatId) ?? this.archivedById.get(chatId);
      if (dlg) {
        // R53 P2: 载荷字段就地应用到主/归档行 + 全部文件夹缓存行 (文件夹行独立对象,
        // 主行更新不传导; 原缺失 → 文件夹 tab 最后消息/预览陈旧)
        const apply = (row: TGDialog): void => {
          const lm = update['last_message'] as Record<string, Object> | null;
          if (lm) {
            const tgMsg = tdMessageToTGMessage(lm, chatId);
            row.lastMessage = tgMsg.text !== '' ? tgMsg.text
              : (tgMsg.mediaCaption !== '' ? tgMsg.mediaCaption : '[' + mediaTypeLabel(tgMsg.mediaType) + ']');
            row.lastMessageDate = tgMsg.date;
            row.lastMessageFromId = tgMsg.fromId;
            row.lastMessageMediaType = tgMsg.mediaType;
            row.lastMessageIsOutgoing = tgMsg.isOutgoing;
            row.topMessageId = tgMsg.id;
            // 已读标志与顶部消息同步 (incoming 用 readInboxMaxId, outgoing 用 readOutboxMaxId,
            // 与 TDLibMappers 首载初始化一致; 原缺失 → 新未读消息显示已读"✓✓")
            row.lastMessageIsRead = tgMsg.id <= (tgMsg.isOutgoing ? row.readOutboxMaxId : row.readInboxMaxId);
          } else {
            // last_message 为 null: 会话无消息, 无可读内容
            row.lastMessage = '';
            row.lastMessageDate = 0;
            row.topMessageId = 0;
            row.lastMessageIsRead = true;
          }
        };
        apply(dlg);
        this.forEachFolderRow(chatId, apply);
        // R52 P2: 载荷 positions 即时消费 (新 order 权威, 含文件夹位) — 未携带/无匹配
        // 位时回退旧路径按当前 order 重排
        if (!this.applyPositions(chatId, dlg, update['positions'] as Object[] | undefined)) {
          if (this.byId.has(chatId)) {
            this.dialogs = this.sort(this.dialogs);
          } else if (this.archivedById.has(chatId)) {
            // 归档会话最后消息变化: 同步重排归档列表 (原缺失 → 归档顺序不跟随新消息)
            this.archivedList = this.sort(this.archivedList);
          }
        }
        this.notify();
      }
    } else if (t === 'updateUnreadMessageCount') {
      // chatListMain 列表未读权威事件 (tl:10753; 含未加载主列表会话, 手机 dock 角标用,
      // 不含归档——归档未读由 chatListArchive 独立推送, 与安卓"当前文件夹"口径一致)
      // 仅接受 chatListMain 列表的计数: TDLib 对 main/archive/folder* 各列表独立推送
      // (R48 B04-01), 不校验会被归档/文件夹列表计数覆盖 totalUnreadCount
      const cl = update['chat_list'] as Record<string, Object> | undefined;
      const c = update['unread_count'] as number | undefined;
      if (cl && (cl['@type'] as string) === 'chatListMain' && c !== undefined) {
        this.totalUnreadCount = c;
        this.notify();
      }
    } else if (t === 'updateChatReadInbox') {
      const chatId = update['chat_id'] as number;
      const dlg = this.byId.get(chatId) ?? this.archivedById.get(chatId);
      if (dlg) {
        // R53 P2: 文件夹行同步 (文件夹 tab 未读角标/已读勾陈旧)
        const apply = (row: TGDialog): void => {
          row.readInboxMaxId = update['last_read_inbox_message_id'] as number;
          // update 自带 unread_count, 直接同步角标 (tl:10415)
          // (新消息到达时 TDLib 也会推送本事件并更新计数, 即"实时未读"的正确驱动源)
          const unread = update['unread_count'] as number | undefined;
          if (unread !== undefined) {
            row.unreadCount = unread;
          }
          if (!row.lastMessageIsOutgoing && row.topMessageId > 0 && row.topMessageId <= row.readInboxMaxId) {
            row.lastMessageIsRead = true;
          }
        };
        apply(dlg);
        this.forEachFolderRow(chatId, apply);
        this.notify();
      }
    } else if (t === 'updateChatReadOutbox') {
      const chatId = update['chat_id'] as number;
      const dlg = this.byId.get(chatId) ?? this.archivedById.get(chatId);
      if (dlg) {
        // R53 P2: 文件夹行同步 (文件夹 tab 已读勾陈旧)
        const apply = (row: TGDialog): void => {
          row.readOutboxMaxId = update['last_read_outbox_message_id'] as number;
          // 仅 outgoing 顶部消息受 readOutboxMaxId 约束 (incoming 未读消息在对方读了你的消息后
          // 会被原实现用 outbox 阈值覆盖 → 误标已读)
          if (row.lastMessageIsOutgoing) {
            row.lastMessageIsRead = row.topMessageId > 0 && row.topMessageId <= row.readOutboxMaxId;
          }
        };
        apply(dlg);
        this.forEachFolderRow(chatId, apply);
        this.notify();
      }
    } else if (t === 'updateChatUnreadMentionCount') {
      const chatId = update['chat_id'] as number;
      const dlg = this.byId.get(chatId) ?? this.archivedById.get(chatId);
      if (dlg) {
        const mentionCnt = update['unread_mention_count'] as number;
        dlg.unreadMentionsCount = mentionCnt;
        // 修复1: 文件夹缓存行同步 (文件夹 tab @标记角标陈旧)
        this.forEachFolderRow(chatId, (row: TGDialog): void => {
          row.unreadMentionsCount = mentionCnt;
        });
        this.notify();
      }
    } else if (t === 'updateMessageMentionRead') {
      // 单条消息的 @mention 已读 (打开会话后服务器逐条推送, 同步角标; tl:10338)
      const chatId = update['chat_id'] as number;
      const dlg = this.byId.get(chatId) ?? this.archivedById.get(chatId);
      if (dlg) {
        const cnt = update['unread_mention_count'] as number | undefined;
        if (cnt !== undefined) {
          dlg.unreadMentionsCount = cnt;
          // 修复1: 文件夹缓存行同步
          this.forEachFolderRow(chatId, (row: TGDialog): void => {
            row.unreadMentionsCount = cnt;
          });
          this.notify();
        }
      }
    } else if (t === 'updateChatUnreadReactionCount') {
      const chatId = update['chat_id'] as number;
      const dlg = this.byId.get(chatId) ?? this.archivedById.get(chatId);
      if (dlg) {
        const reactionCnt = update['unread_reaction_count'] as number;
        dlg.unreadReactionsCount = reactionCnt;
        // 修复1: 文件夹缓存行同步 (文件夹 tab 反应角标陈旧)
        this.forEachFolderRow(chatId, (row: TGDialog): void => {
          row.unreadReactionsCount = reactionCnt;
        });
        this.notify();
      }
    } else if (t === 'updateChatUnreadPollVoteCount') {
      // 未读投票数事件 (td_api.h:36728; chat_id/unread_poll_vote_count)。
      // 16-7 未读投票闭环: 新投票到达 / readAllChatPollVotes 成功 / 加载会话计数
      // 不符 (MessagesManager.cpp on_get_dialogs) 均推送本事件, 为徽标权威通道。
      // 不依赖 TGDialog 模型 (Models.ets 非本域), 计数入独立缓存
      const chatId = update['chat_id'] as number;
      this.setUnreadPollVotes(chatId, update['unread_poll_vote_count'] as number);
    } else if (t === 'updateChatPendingJoinRequests') {
      // 待审批入群申请数实时变化 (群管理角标; tl:10450)。
      // 载荷为 chatJoinRequestsInfo 对象 (tl:2676), 取 total_count —— 原读不存在的
      // pending_join_request_count 字段, 恒 undefined → 角标数恒空
      const chatId = update['chat_id'] as number;
      const dlg = this.byId.get(chatId) ?? this.archivedById.get(chatId);
      if (dlg) {
        const info = update['pending_join_requests'] as Record<string, Object> | undefined;
        if (info !== undefined && info !== null) {
          dlg.pendingJoinRequests = (info['total_count'] as number) ?? 0;
          // R54 B4: 文件夹行审批数同步
          this.syncFolderRow(chatId);
          this.notify();
        }
      }
    } else if (t === 'updateNewChatJoinRequest') {
      // 新入群申请到达 → 计数 +1 (updateChatPendingJoinRequests 也会推送, 双保险; tl:11086)
      const chatId = update['chat_id'] as number;
      const dlg = this.byId.get(chatId) ?? this.archivedById.get(chatId);
      if (dlg) {
        dlg.pendingJoinRequests += 1;
        // R54 B4: 文件夹行审批数同步
        this.syncFolderRow(chatId);
        this.notify();
      }
    } else if (t === 'updateChatMessageSender') {
      // SendAs 发送者变化 (tl:10441, setChatMessageSender 后服务端推送)
      const chatId = update['chat_id'] as number;
      const dlg = this.byId.get(chatId) ?? this.archivedById.get(chatId);
      if (dlg) {
        const msId = update['message_sender_id'] as Record<string, Object> | undefined;
        if (msId) {
          if (msId['@type'] === 'messageSenderUser') {
            dlg.messageSenderId = msId['user_id'] as number;
          } else if (msId['@type'] === 'messageSenderChat') {
            dlg.messageSenderId = msId['chat_id'] as number;
          }
        }
        // R54 B4: 文件夹行 SendAs 同步
        this.syncFolderRow(chatId);
        this.notify();
      }
    } else if (t === 'updateChatDraftMessage') {
      const chatId = update['chat_id'] as number;
      const dlg = this.byId.get(chatId) ?? this.archivedById.get(chatId);
      if (dlg) {
        const draft = update['draft_message'] as Record<string, Object> | null;
        // 修复1: 草稿字段同步到文件夹缓存行 (文件夹 tab 草稿预览陈旧)
        const applyDraft = (row: TGDialog): void => {
          row.isDraft = draft !== null;
          if (draft) {
            // draftMessage{content:draftMessageContentText{text:formattedText}} (tl:3403/3377)
            const draftContent = draft['content'] as Record<string, Object> | undefined;
            const draftText = draftContent !== undefined && (draftContent['@type'] as string) === 'draftMessageContentText'
              ? draftContent['text'] as Record<string, Object> | undefined : undefined;
            row.draft = draftText ? (draftText['text'] as string ?? '') : '';
            // FIX-49-1b (R20): 解析草稿回复引用 — draftMessage.reply_to (tl:8875) →
            // inputMessageReplyToMessage.message_id (tl:13876), 0=无; 恢复侧仍本地元数据优先
            // (ComposerDraftManager.loadDraft, 服务端仅留存), 该字段供后续联动/他端取回
            const draftReplyTo = draft['reply_to'] as Record<string, Object> | undefined;
            row.draftReplyToId = draftReplyTo !== undefined && (draftReplyTo['@type'] as string) === 'inputMessageReplyToMessage'
              ? ((draftReplyTo['message_id'] as number) ?? 0) : 0;
          } else {
            row.draft = '';
            row.draftReplyToId = 0;
          }
        };
        applyDraft(dlg);
        this.forEachFolderRow(chatId, applyDraft);
        // R52 P2: 载荷 positions 即时消费 (草稿变化同样伴随位置更新; 含文件夹位重排)
        this.applyPositions(chatId, dlg, update['positions'] as Object[] | undefined);
        this.notify();
      }
    } else if (t === 'updateChatPosition') {
      // 排序/置顶由 position{list, order, is_pinned} 驱动 (tl:10406)
      // (updateChatIsPinned 已不存在; 归档增删由 updateChatAddedToList/RemovedFromList 处理)
      const chatId = update['chat_id'] as number;
      const pos = update['position'] as Record<string, Object> | undefined;
      const dlg = this.byId.get(chatId) ?? this.archivedById.get(chatId);
      if (dlg && pos) {
        const listObj = pos['list'] as Record<string, Object> | undefined;
        const listType: string = listObj ? (listObj['@type'] as string) : 'chatListMain';
        // R54 B2: order=0 = 从该列表移除 (tl:10406 明文) — 原实现当最小排序键排到底部,
        // 会话行永久残留; 三列表 (主/归档/文件夹) 同修
        const order0 = pos['order'];
        const isZeroOrder: boolean = order0 !== undefined && order0 !== null && Number(order0) === 0;
        if (listType === 'chatListArchive') {
          // 归档位变化: 归档会话同步 order/isPinned 并重排归档列表; order=0 移除
          // (原: return 忽略 → 归档列表顺序不跟随服务端)
          const aIdx = this.archivedList.findIndex((d: TGDialog): boolean => d.id === chatId);
          if (aIdx >= 0) {
            if (isZeroOrder) {
              this.archivedList.splice(aIdx, 1);
              this.syncByIdMap();
            } else {
              dlg.isPinned = (pos['is_pinned'] as boolean) ?? false;
              const aOrder = pos['order'];
              dlg.tdOrder = aOrder !== undefined && aOrder !== null ? String(aOrder) : dlg.tdOrder;
              this.archivedList = this.sort(this.archivedList);
            }
            // 位置事件重排归档列表: 同步重建索引 (事件低频; 防该分支未来增删会话遗漏)
            this.syncByIdMap();
            this.notify();
          }
          return;
        }
        if (listType === 'chatListFolder') {
          // 文件夹位变化 (R52 P2): 更新文件夹缓存行 order/pinned 并重排 — 文件夹行与
          // 主列表行为独立对象 (fetchFolderChats 逐条新建), 按 chatId 定位就地更新;
          // order=0 移除该文件夹行 (R54 B2)
          const order = pos['order'];
          const newOrder: string | undefined = order !== undefined && order !== null ? String(order) : undefined;
          const newPinned: boolean = (pos['is_pinned'] as boolean) ?? false;
          let hit: boolean = false;
          this.folderChats.forEach((arr: TGDialog[], fid: number): void => {
            const idx = arr.findIndex((d: TGDialog): boolean => d.id === chatId);
            if (idx < 0) return;
            if (isZeroOrder) {
              arr.splice(idx, 1);
            } else {
              const row = arr[idx];
              if (newOrder !== undefined) row.tdOrder = newOrder;
              row.isPinned = newPinned;
            }
            this.folderChats.set(fid, this.sort(arr));
            hit = true;
          });
          if (hit) this.notify();
          return;
        }
        // 仅主列表位变化驱动主列表排序/置顶; 文件夹位 (chatListFolder) 变化不污染
        // tdOrder/isPinned (原: 任意非归档位都写入 → 按文件夹 order 重排主列表的隐患)
        if (listType !== 'chatListMain') return;
        const mIdx = this.dialogs.findIndex((d: TGDialog): boolean => d.id === chatId);
        if (mIdx >= 0) {
          if (isZeroOrder) {
            this.dialogs.splice(mIdx, 1);
            // R56 B-05: order=0 主列表移除时同步清 byId/byIdMap — 否则 byId 残留,
            // 会话再被加回列表时 upsert 判 !byId.has 跳过 → 新行不建/旧行陈旧
            // (byId 仅缓存主/归档/文件夹行; 该会话若在归档/文件夹另有行, 由各自
            // 列表数据仍持有, 此处按 removeChatEverywhere 同款语义兜底重建)
            if (this.byId.get(chatId) === dlg && !this.archivedById.has(chatId)) {
              this.byId.delete(chatId);
            }
            this.byIdMap.delete(chatId);
          } else {
            dlg.isPinned = (pos['is_pinned'] as boolean) ?? false;
            const order = pos['order'];
            dlg.tdOrder = order !== undefined && order !== null ? String(order) : dlg.tdOrder;
            this.dialogs = this.sort(this.dialogs);
          }
          // 位置事件重排主列表: 同步重建索引 (置顶/排序事件低频, 防该分支未来增删会话遗漏)
          this.syncByIdMap();
          this.notify();
        }
      }
    } else if (t === 'updateChatIsMarkedAsUnread') {
      const chatId = update['chat_id'] as number;
      const dlg = this.byId.get(chatId) ?? this.archivedById.get(chatId);
      if (dlg) {
        const marked = update['is_marked_as_unread'] as boolean;
        dlg.markAsUnread = marked;
        // 修复1: 文件夹缓存行同步 (文件夹 tab 标为未读圆点陈旧)
        this.forEachFolderRow(chatId, (row: TGDialog): void => {
          row.markAsUnread = marked;
        });
        this.notify();
      }
    } else if (t === 'updateChatNotificationSettings') {
      const chatId = update['chat_id'] as number;
      const dlg = this.byId.get(chatId) ?? this.archivedById.get(chatId);
      if (dlg) {
        const ns = update['notification_settings'] as Record<string, Object> | undefined;
        if (ns) {
          const muteFor: number = (ns['mute_for'] as number) ?? 0;
          const disMention: boolean = (ns['disable_mention_notifications'] as boolean) ?? false;
          const useDefDisMention: boolean = (ns['use_default_disable_mention_notifications'] as boolean) ?? true;
          // 修复1: 通知设置同步到文件夹缓存行 (文件夹 tab 静音图标陈旧)
          const applyNs = (row: TGDialog): void => {
            row.isMuted = muteFor > 0;
            // R23 FIX-30-3b: 静音剩余秒数同步 (updateChatNotificationSettings 事件驱动,
            // 供「取消静音」菜单剩余时长展示; setChatMuteFor 后即回流)
            row.muteFor = muteFor;
            // R49 F92 (B06-02): @提及通知设置回流 (会话级显式覆盖 > 域级默认, 与 Chat.ets mapper
            // 同语义; setChatNotificationDetails 细项开关保存后事件回流, 静音会话提及放行实时生效)
            row.disableMentionNotifications = disMention;
            row.useDefaultDisableMentionNotifications = useDefDisMention;
          };
          applyNs(dlg);
          this.forEachFolderRow(chatId, applyNs);
          this.notify();
        }
      }
    } else if (t === 'updateChatAddedToList') {
      // 会话加入某列表 (加入归档=从主列表移除; tl:10409)
      const chatId = update['chat_id'] as number;
      const chatList = update['chat_list'] as Record<string, Object> | undefined;
      const listType: string = chatList ? (chatList['@type'] as string) : '';
      if (listType === 'chatListArchive') {
        // 移到归档: 从主列表移除, 同步加入归档列表 (update 不带 chat 数据, 拉取补齐)
        this.dialogs = this.dialogs.filter((d: TGDialog): boolean => d.id !== chatId);
        this.byId.delete(chatId);
        this.byIdMap.delete(chatId);
        this.removeFromFolderChats(chatId);
        if (!this.archivedById.has(chatId)) {
          const gen = this.loadGeneration;   // 代际守卫: 切号瞬间旧账号归档事件不回写新账号列表 (蜂群回归 P2)
          this.safeGetChat(chatId).then((chat: Record<string, Object> | undefined) => {
            if (gen !== this.loadGeneration) return;
            if (chat) {
              const dlg = tdChatToTGDialog(chat);
              this.applyArchiveOrder(dlg, chat);
              this.archivedList.unshift(dlg);
              this.archivedById.set(chatId, dlg);
              this.byIdMap.set(chatId, dlg);
              // 按 order 重排 (原: unshift 不重排 → 忽略服务端顺序)
              this.archivedList = this.sort(this.archivedList);
              this.notify();
            }
          });
        }
        this.notify();
      } else if (listType === 'chatListMain') {
        // R54 F12: 会话移回主列表 (会话行拖到「全部」chip → addChatToList(chatListMain)):
        // 原缺失 → 从文件夹移回的会话不出现于主列表, 直到下次整表加载 (拖放闭环必须);
        // 与 archive 分支同范式: 事件不带 chat 数据, safeGetChat 拉取补齐 (代际守卫防切号回写);
        // 已在主列表 (unarchive 双事件/重复推送) 时跳过 — upsert 幂等双保险
        if (!this.byId.has(chatId)) {
          const gen = this.loadGeneration;
          this.safeGetChat(chatId).then((chat: Record<string, Object> | undefined) => {
            if (gen !== this.loadGeneration) return;
            if (chat) {
              this.upsert(tdChatToTGDialog(chat));
              this.notify();
            }
          });
        }
      }
    } else if (t === 'updateChatRemovedFromList') {
      // 会话移出某列表 (移出归档=回主列表; 移出主列表=删除会话; tl:10412)
      const chatId = update['chat_id'] as number;
      const chatList = update['chat_list'] as Record<string, Object> | undefined;
      const listType: string = chatList ? (chatList['@type'] as string) : '';
      if (listType === 'chatListArchive') {
        // 从归档移回主列表: 从归档列表移除, 重新拉取 chat 加回列表 (update 不带 chat 数据;
        // 归档会话不在 byId, 原 if (!dlg) 检查为死代码, 恒需重拉)
        this.archivedList = this.archivedList.filter((d: TGDialog): boolean => d.id !== chatId);
        this.archivedById.delete(chatId);
        this.byIdMap.delete(chatId);
        const gen = this.loadGeneration;   // 代际守卫: 切号瞬间旧账号「移出归档」事件不回写新账号主列表 (R49 F04)
        this.safeGetChat(chatId).then((chat: Record<string, Object> | undefined) => {
          if (gen !== this.loadGeneration) return;
          if (chat) {
            this.upsert(tdChatToTGDialog(chat));
            this.notify();
          }
        });
        this.notify();
      } else if (listType === 'chatListMain') {
        // 删除会话 (deleteChat 从主列表移除): 本地同步清理 (原缺失 → 已删会话行残留)
        this.removeChatEverywhere(chatId);
        this.notify();
      } else if (listType === 'chatListFolder') {
        // 会话移出文件夹 (R52 P3): 清理 folderChats 缓存行 — 原未处理 → 行残留至
        // updateChatFolders 重推自愈 (残留行未读数/排序过期, 文件夹 tab 展示陈旧)
        this.removeFromFolderChats(chatId);
        this.notify();
      }
    } else if (t === 'updateChatAction') {
      const chatId = update['chat_id'] as number;
      const dlg = this.byId.get(chatId) ?? this.archivedById.get(chatId);
      if (dlg) {
        const action = update['action'] as Record<string, Object> | undefined;
        // 上传/录音/选贴纸等非 typing 动作同样是活跃输入 (原: 仅 chatActionTyping,
        // 上传照片时把用户从 typingUsers 移除 → "正在输入…"闪烁消失);
        // chatActionCancel = 动作被取消/停止 (tdlib DialogAction.cpp), 视为停止
        const actionType = action !== undefined && action !== null ? (action['@type'] as string) : '';
        const typing = action !== undefined && action !== null && actionType !== 'chatActionCancel';
        const sender = update['sender_id'] as Record<string, Object> | undefined;
        // F59 (A49-01): 入表存显示名而非数字 user_id — messageSenderUser 取 user_id 解析
        // 显示名 (缓存命中即时入列, 未命中异步 getUser 回填); messageSenderChat (匿名管理员/
        // 频道) 无 user_id, 维持 '' 条目语义 (R48 A49-06 P3 另行处理, 不改变行为;
        // 会话行仅显示泛化"正在输入…"文案, '' 条目不产生可见空串)
        // R52 P3: 载荷 message_thread_id (话题) 不消费 —— 论坛话题内 typing 统一聚合到
        // 会话行展示, 与 tdesktop 会话列表同语义, 非按话题隔离 (防后续误以为需分话题维护)
        const userId: number = sender !== undefined && sender['@type'] === 'messageSenderUser'
          ? ((sender['user_id'] as number) ?? 0)
          : 0;
        if (typing) {
          if (userId > 0) {
            this.touchTypingSender(dlg, chatId, userId);
          } else {
            this.addTypingUser(dlg, chatId, 0, '');
          }
        } else if (userId > 0) {
          this.stopTypingSender(dlg, chatId, userId);
        } else {
          this.removeTypingUser(dlg, chatId, 0, '');
        }
        // R54 B4: 文件夹行 typing 同步
        this.syncFolderRow(chatId);
        this.notify();
      }
    } else if (t === 'updateChatPhoto') {
      const chatId = update['chat_id'] as number;
      const dlg = this.byId.get(chatId) ?? this.archivedById.get(chatId);
      if (dlg) {
        const photo = update['photo'] as Record<string, Object> | null;
        if (photo) {
          const small = photo['small'] as Record<string, Object> | undefined;
          if (small) {
            dlg.__tdPhotoFileId = small['id'] as number;
            dlg.photoUrl = '';
            // R54 B4: 文件夹行头像失效 (photoUrl 置空 + fileId 同步, 触发各自 ensureAvatar
            // 重下; 下载完成回调里再 syncFolderRow 回填新路径 — ensureLoaded 只回写主行)
            this.forEachFolderRow(chatId, (row: TGDialog): void => {
              row.__tdPhotoFileId = small['id'] as number;
              row.photoUrl = '';
            });
            // 头像缓存失效, AvatarLoader 重新主动下载新头像
            AvatarLoader.getInstance().invalidate(chatId);
            AvatarLoader.getInstance().ensureLoaded(chatId).then((p: string) => {
              if (p.length > 0) {
                // 新路径回填主行后同步到文件夹行 (主行字段即权威, syncFolderRow 全量拷贝)
                this.syncFolderRow(chatId);
                this.notify();
              }
            }).catch(() => {});
          }
        } else {
          // 头像被删除 (photo=null): 清空本地头像引用, 下次 ensureLoaded 走无头像分支
          // (原缺失 → 残留旧头像)
          if (dlg.photoUrl.length > 0 || (dlg.__tdPhotoFileId ?? 0) > 0) {
            dlg.photoUrl = '';
            dlg.__tdPhotoFileId = 0;
            this.forEachFolderRow(chatId, (row: TGDialog): void => {
              row.photoUrl = '';
              row.__tdPhotoFileId = 0;
            });
            AvatarLoader.getInstance().invalidate(chatId);
          }
        }
        this.notify();
      }
    } else if (t === 'updateUserFullInfo') {
      // 用户 bio/资料变化实时刷新 (原缺失: 改签名后资料页不更新)
      const uid = update['user_id'] as number;
      const info = update['user_full_info'] as Record<string, Object> | undefined;
      if (info) {
        // bio 为 formattedText (tl:2450), 取 .text
        const bioObj = info['bio'] as Record<string, Object> | undefined;
        const bio = bioObj ? bioObj['text'] as string | undefined : undefined;
        // R52 P2: 三表全量遍历 — 归档/文件夹缓存行同样刷新 (原仅主列表)
        let changed: boolean = false;
        this.forEachDialogRow((d: TGDialog): void => {
          const u = d.__tdUser;
          if (u !== undefined && u !== null && u.id === uid) {
            u.bio = bio ?? '';
            changed = true;
          }
        });
        if (changed) this.notify();
      }
    } else if (t === 'updateUser') {
      // 用户姓名/用户名变化实时刷新 (原缺失: 改名后会话列表发送者名不更新)
      const uid = update['user'] ? (update['user'] as Record<string, Object>)['id'] as number : 0;
      const usr = update['user'] as Record<string, Object> | undefined;
      if (uid > 0 && usr) {
        const first = usr['first_name'] as string | undefined;
        const last = usr['last_name'] as string | undefined;
        // user.username 不存在 (tl:2385), 取 usernames.active_usernames 首个
        const unames = usr['usernames'] as Record<string, Object> | undefined;
        const activeUn = unames ? unames['active_usernames'] as string[] | undefined : undefined;
        const uname = activeUn !== undefined && activeUn.length > 0 ? activeUn[0] : undefined;
        // 显示名变化 → typing 发送者名缓存失效 (改名后"正在输入…"旧名不刷新: typingSenderNames
        // 无 TTL 无失效点, 不清理则永久陈旧)。与 touchTypingSender 同一回退链
        // (getUserDisplayName(tdUserToTGUser)) 算新显示名比对: 缓存值即旧显示名, 相等即未改名
        // → 零额外 RPC; 仅删缓存不主动重解析, 下次 chatAction 懒走 getUser 拿新名 (自愈)
        const cachedTypingName = this.typingSenderNames.get(uid);
        if (cachedTypingName !== undefined) {
          const newName = getUserDisplayName(tdUserToTGUser(usr));
          if (newName !== cachedTypingName) {
            this.typingSenderNames.delete(uid);
          }
        }
        // 头像失效检测 (profile_photo 变化 → 清视频缓存, tl:754)
        const photo = usr['profile_photo'] as Record<string, Object> | undefined;
        const hasAnim = photo !== undefined && photo['has_animation'] === true;
        // 头像 id 变化 → 使用户头像缓存失效 (换头像后下次懒加载拉新图; 删除头像 id 归 0 同样触发)。
        // 独立于会话列表遍历: 群聊发送者可能不在会话列表中, 但其静态头像缓存同样要失效
        // (否则换头像后消息行发送者头像永久显示旧图)
        const photoId: number = photo !== undefined && photo !== null ? ((photo['id'] as number) ?? 0) : 0;
        const prevPhotoId: number = this.userPhotoIds.get(uid) ?? 0;
        // R53 Y16: 有界写入 (超上限淘汰最旧 key); delete+set 刷新插入序
        // (Map.set 已存在 key 不改变插入序, 保证 LRU 按"最近 updateUser"淘汰)
        if (this.userPhotoIds.size >= Dialogs.MAX_USER_PHOTO_IDS && !this.userPhotoIds.has(uid)) {
          const firstKey = this.userPhotoIds.keys().next();
          if (!firstKey.done) {
            this.userPhotoIds.delete(firstKey.value);
          }
        }
        this.userPhotoIds.delete(uid);
        this.userPhotoIds.set(uid, photoId);
        if (photoId !== prevPhotoId) {
          AvatarLoader.getInstance().invalidateUser(uid);
        }
        AvatarLoader.getInstance().invalidateUserVideo(uid);
        // R52 P2: 三表全量遍历 — 归档/文件夹缓存行同样刷新 (原仅主列表, 归档 tab 改名/
        // 验证徽标陈旧); 行数 ≤3 且各自独立对象, 全部命中一并更新
        let changed: boolean = false;
        this.forEachDialogRow((d: TGDialog): void => {
          const u = d.__tdUser;
          if (u !== undefined && u !== null && u.id === uid) {
            if (first !== undefined) u.firstName = first;
            if (last !== undefined) u.lastName = last;
            if (uname !== undefined) u.username = uname;
            // 视频头像标志更新 + 缓存失效 (换头像后下次懒加载拉新动画)
            if (u.hasVideoAvatar !== hasAnim) {
              u.hasVideoAvatar = hasAnim;
            }
            // 验证状态同步 (user.verification_status.is_verified → 会话行标题旁 ✓ 徽标)
            const vs = usr['verification_status'] as Record<string, Object> | undefined;
            const verified = vs ? (vs['is_verified'] as boolean) === true : (usr['is_verified'] as boolean) === true;
            if (u.isVerified !== verified) {
              u.isVerified = verified;
              d.isVerified = verified;
            }
            changed = true;
          }
        });
        if (changed) this.notify();
      }
    } else if (t === 'updateUserStatus') {
      // 在线状态实时刷新 (私聊副标题"在线/x分钟前上线")
      const userId = update['user_id'] as number;
      const status = update['status'] as Record<string, Object> | undefined;
      const st: string = status ? (status['@type'] as string) : '';
      // R52 P2: 三表全量遍历 — 归档/文件夹缓存行同样刷新 (原仅主列表, 归档 tab 在线态陈旧)
      let changed: boolean = false;
      this.forEachDialogRow((d: TGDialog): void => {
        const u = d.__tdUser;
        if (u !== undefined && u !== null && u.id === userId) {
          if (st === 'userStatusOnline') {
            u.isOnline = true;
          } else if (st === 'userStatusOffline') {
            u.isOnline = false;
            const wasOnline = status ? (status['was_online'] as number) : 0;
            if (wasOnline > 0) {
              u.lastSeen = wasOnline;
            }
          } else if (st === 'userStatusRecently' || st === 'userStatusLastWeek' || st === 'userStatusLastMonth') {
            u.isOnline = false;
            u.lastSeen = 0;
          }
          changed = true;
        }
      });
      if (changed) this.notify();
    } else if (t === 'updateChatFolders') {
      // 直接缓存推送的 chat_folders (chatFolderInfo[]; tl:10498)
      // 旧逻辑仅失效缓存并依赖已删除的 getChatListFolders, 导致文件夹 tab 永远为空
      const list = update['chat_folders'] as Record<string, Object>[] | undefined;
      this.folders = list ?? [];
      this.folderChats.clear();
      // 在飞文件夹加载 promise 一并作废, 防完成后用旧数据回填缓存
      this.folderLoading.clear();
      this.notify();
    } else if (t === 'updateChatTitle') {
      // 群/频道标题变化 (管理员改名, 此前会话列表标题不刷新)
      const chatId = update['chat_id'] as number;
      const title = update['title'] as string;
      const dlg = this.byId.get(chatId) ?? this.archivedById.get(chatId);
      if (dlg) {
        dlg.title = title;
        // R54 B4: 文件夹行标题同步
        this.syncFolderRow(chatId);
        this.notify();
      }
    } else if (t === 'updateChatMessageAutoDeleteTime') {
      // 消息自动删除时间变化 (管理员/自己设置); 载荷为 int32 秒标量 (tl:10444),
      // 非对象 —— 原按对象读 'time' 恒 undefined → 恒写 0
      const chatId = update['chat_id'] as number;
      const autoDeleteTime = (update['message_auto_delete_time'] as number) ?? 0;
      const dlg = this.byId.get(chatId) ?? this.archivedById.get(chatId);
      if (dlg && dlg.__tdChat) {
        dlg.__tdChat.messageAutoDeleteTime = autoDeleteTime;
        // R54 B4: 文件夹行自动删除时间同步
        this.syncFolderRow(chatId);
        this.notify();
      }
    } else if (t === 'updateSecretChat') {
      // F31 (R49): 密聊建立状态订阅 (updateSecretChat, td_api.h:37367) — 载荷
      // secret_chat{id(int32 密聊 id), state{@type: secretChatStatePending/Ready/Closed},
      // is_outbound, key_hash, layer} (tl:11392)。密聊 chat.id = ZERO_SECRET_CHAT_ID
      // (-2000000000000, DialogId.h:26) + secretChatId → chatId = secretId - 2000000000000
      // (与 InfoPanel.ets:60-63 SECRET_CHAT_ID_OFFSET 同源换算)。
      // 状态落 TGDialog.secretChatState + 缓存回填, 供会话行/密聊面板顶部状态条消费
      // (HistoryPanel 状态条 / InfoPanel 指纹区按 state 分态文案)。
      const sc = update['secret_chat'] as Record<string, Object> | undefined;
      if (sc) {
        const st = sc['state'] as Record<string, Object> | undefined;
        const stType = st ? (st['@type'] as string) : '';
        let state = '';
        if (stType === 'secretChatStatePending') state = 'pending';
        else if (stType === 'secretChatStateReady') state = 'ready';
        else if (stType === 'secretChatStateClosed') state = 'closed';
        const scChatId = (sc['id'] as number) - 2000000000000;
        this.secretChatStates.set(scChatId, state);
        const scDlg = this.byId.get(scChatId) ?? this.archivedById.get(scChatId);
        if (scDlg) {
          scDlg.secretChatState = state;
          // R54 B4: 文件夹行密聊状态同步
          this.syncFolderRow(scChatId);
          this.notify();
        }
      }
    } else if (t === 'updateMessageIsPinned') {
      // 消息置顶/取消置顶实时同步 (tl:10329: chat_id/message_id/is_pinned)。
      // 置顶横幅驱动链: 本分支维护 dlg.pinnedMessageId (权威, 含归档会话) + notify;
      // 当前打开会话的横幅即时刷新由 History 同事件分支完成 (History 先订阅, 其
      // onChangeCb 步骤⑤ 读本字段时本分支尚未执行, 见 History.ets 对应分支注释)。
      // 原缺失 (R33-L4): 横幅仅首载/本地 togglePin 后刷新, 他端置顶/取消不实时生效。
      // 语义对齐 TDLib MessagesManager.cpp:8050-8061 last_pinned_message_id 维护:
      // 置顶仅单调升为更大 id (最新置顶); 取消置顶仅在命中当前最新置顶时清零
      // (其余置顶残留由横幅 loadPinned 权威重拉纠正)
      const chatId = update['chat_id'] as number;
      const messageId = update['message_id'] as number;
      const isPinned = (update['is_pinned'] as boolean) === true;
      const dlg = this.byId.get(chatId) ?? this.archivedById.get(chatId);
      if (dlg) {
        if (isPinned) {
          if (messageId > dlg.pinnedMessageId) {
            dlg.pinnedMessageId = messageId;
          }
        } else if (dlg.pinnedMessageId === messageId) {
          dlg.pinnedMessageId = 0;
        }
        // R54 B4: 文件夹行置顶横幅同步
        this.syncFolderRow(chatId);
        this.notify();
      }
    } else if (t === 'updateChatPermissions') {
      // 群默认权限变化 (管理员调整, ChatPermissionsPanel 需刷新) → 写入 canSend* 标志
      const chatId = update['chat_id'] as number;
      const perms = update['permissions'] as Record<string, Object> | undefined;
      const dlg = this.byId.get(chatId) ?? this.archivedById.get(chatId);
      if (dlg && dlg.__tdChat && perms) {
        // schema (tl:1070) 无 can_send_messages/can_send_media_messages:
        // can_send_basic_messages = 文字/富文本/联系人/位置等, 媒体权限按各媒体类型聚合,
        // 贴纸/动画/游戏归 can_send_other_messages (原字段恒 undefined → 默认值兜底, 变化不生效)
        dlg.__tdChat.canSendMessages = (perms['can_send_basic_messages'] as boolean) ?? true;
        dlg.__tdChat.canSendMedia = ((perms['can_send_photos'] as boolean) ?? true)
          || ((perms['can_send_videos'] as boolean) ?? true)
          || ((perms['can_send_audios'] as boolean) ?? true)
          || ((perms['can_send_documents'] as boolean) ?? true)
          || ((perms['can_send_voice_notes'] as boolean) ?? true)
          || ((perms['can_send_video_notes'] as boolean) ?? true);
        dlg.__tdChat.canSendStickers = (perms['can_send_other_messages'] as boolean) ?? true;
        dlg.__tdChat.canSendPolls = (perms['can_send_polls'] as boolean) ?? true;
        // 置顶权限 (tl:1070 chatPermissions.can_pin_messages): 仅显式 true 时置位,
        // 缺失/undefined 保持原值 —— 数据缺失不隐藏置顶入口的保守约定
        if ((perms['can_pin_messages'] as boolean) === true) {
          dlg.__tdChat.canPinMessages = true;
        }
        // R54 B4: 文件夹行权限同步
        this.syncFolderRow(chatId);
        this.notify();
      } else if (dlg) {
        this.notify();
      }
    } else if (t === 'updateChatOnlineMemberCount') {
      // 群在线成员数实时刷新 (InfoPanel 头部"X 成员 · Y 在线")
      const chatId = update['chat_id'] as number;
      const online = (update['online_member_count'] as number) ?? 0;
      const dlg = this.byId.get(chatId) ?? this.archivedById.get(chatId);
      if (dlg && dlg.__tdChat) {
        dlg.__tdChat.onlineMemberCount = online;
        // R54 B4: 文件夹行在线数同步
        this.syncFolderRow(chatId);
        this.notify();
      }
    } else if (t === 'updateSupergroup') {
      // 频道/超级群验证状态同步 (supergroup.verification_status.is_verified → 会话行标题旁 ✓ 徽标)
      // TDLib: 超级群/频道 chat.id == supergroup_id, 用 byId.get(sgId) 命中对应行
      const sg = update['supergroup'] as Record<string, Object> | undefined;
      if (sg) {
        const sgId = sg['id'] as number;
        const vs = sg['verification_status'] as Record<string, Object> | undefined;
        const verified = vs ? (vs['is_verified'] as boolean) === true : (sg['is_verified'] as boolean) === true;
        const dlg = this.byId.get(sgId) ?? this.archivedById.get(sgId);
        if (dlg) {
          if (dlg.__tdChat && dlg.__tdChat.isVerified !== verified) {
            dlg.__tdChat.isVerified = verified;
          }
          if (dlg.isVerified !== verified) {
            dlg.isVerified = verified;
            // R54 B4: 文件夹行验证徽标同步
            this.syncFolderRow(sgId);
            this.notify();
          }
        }
      }
    } else if (t === 'updateBasicGroup') {
      // 基础群资料变化 (成员数/权限/升级超群) 实时刷新 (R49-F67, B02-4) — 与 updateSupergroup
      // 消费对称 (tl:10614 updateBasicGroup{basic_group:basicGroup}, tl:2685 basicGroup{id,
      // member_count, status, is_active, upgraded_to_supergroup_id}); 原零消费 → 群成员数
      // 变化 (他端加人/踢人) 不实时, 会话行副标题 "X 成员" (SubtitleComputer:1854) 陈旧。
      // member_count 回填 dlg.__tdChat.memberCount (chat 对象无此字段, 唯一权威增量来源,
      // 与 updateBasicGroupFullInfo/supergroupFullInfo 回填同源); 双表查询: 归档基础群同样刷新。
      const bg = update['basic_group'] as Record<string, Object> | undefined;
      if (bg) {
        const bgId = bg['id'] as number;
        // 升级超群 (upgraded_to_supergroup_id, tl:2685): 旧 basic_group chat 失效, 从列表移除;
        // 新 supergroup chat 由服务端后续 updateChat 事件自动添加 (tdesktop ReplaceChatById 同款)。
        // 触发场景: 群主在本端调 upgradeBasicGroupChatToSupergroupChat 或他端升级, 服务端推
        // updateBasicGroup{upgraded_to_supergroup_id} + updateChat(新 supergroup chat)。
        const upgradedSgId = bg['upgraded_to_supergroup_id'] as number;
        if (upgradedSgId !== undefined && upgradedSgId !== null && upgradedSgId > 0) {
          this.byId.delete(bgId);
          this.archivedById.delete(bgId);
          this.notify();
        } else {
          const dlg = this.byId.get(bgId) ?? this.archivedById.get(bgId);
          if (dlg && dlg.__tdChat) {
            const mc = bg['member_count'] as number;
            if (mc !== undefined && mc !== null) {
              dlg.__tdChat.memberCount = mc;
            }
            // R54 B4: 文件夹行成员数同步
            this.syncFolderRow(bgId);
            this.notify();
          }
        }
      }
    } else if (t === 'updateSupergroupFullInfo') {
      // 超级群完整信息刷新 (成员数/描述/慢速模式, InfoPanel 详情自动更新);
      // 双表查询: 归档超级群同样更新 (原: 仅查 byId → 归档会话 slowModeDelay/memberCount 不刷新)
      const sgId = update['supergroup_id'] as number;
      const info = update['supergroup_full_info'] as Record<string, Object> | undefined;
      const dlg = this.byId.get(sgId) ?? this.archivedById.get(sgId);
      if (dlg && dlg.__tdChat && info) {
        const mc = info['member_count'] as number;
        if (mc !== undefined && mc !== null) {
          dlg.__tdChat.memberCount = mc;
        }
        const desc = info['description'] as string;
        if (desc !== undefined && desc !== null) {
          dlg.__tdChat.description = desc;
        }
        const smd = info['slow_mode_delay'] as number;
        if (smd !== undefined && smd !== null) {
          // 慢速模式延时 (秒): 正确来源 supergroupFullInfo.slow_mode_delay (chat 对象无此字段)
          dlg.__tdChat.slowModeDelay = smd;
        }
        // R54 B4: 文件夹行群资料同步 (成员数/描述/慢速模式)
        this.syncFolderRow(sgId);
        this.notify();
      }
    } else if (t === 'updateBasicGroupFullInfo') {
      // 基础群完整信息刷新 (成员数/描述, InfoPanel 详情自动更新; 描述经 chatFullInfo 语义同源)
      const bgId = update['basic_group_id'] as number;
      const info = update['basic_group_full_info'] as Record<string, Object> | undefined;
      const dlg = this.byId.get(bgId);
      if (dlg && dlg.__tdChat && info) {
        const mc = info['members'] as Object[];
        if (mc !== undefined && mc !== null) {
          dlg.__tdChat.memberCount = mc.length;
        }
        const desc = info['description'] as string;
        if (desc !== undefined && desc !== null) {
          dlg.__tdChat.description = desc;
        }
        // R54 B4: 文件夹行群资料同步
        this.syncFolderRow(bgId);
        this.notify();
      }
    } else if (t === 'updateOption') {
      // 置顶上限选项变化 (免费/付费套餐或服务端调整): 刷新缓存并通知 UI
      if ((update['name'] as string) === 'pinned_chat_count_max') {
        this.refreshPinnedChatCountMax().then((): void => {
          this.notify();
        }).catch(() => {});
      }
    }
  }

  // ==================== F59: typing 发送者显示名解析 (A49-01) ====================

  /** F59 (A49-01): typing 发送者入列 —— 写显示名而非数字 user_id 进 typingUsers, 并保活
   *  F61 时间戳。缓存命中即时入列 (去重); 未命中异步 getUser 解析 (getUserDisplayName
   *  回退链 名+姓>名>姓>@username>电话), 在途去重防 RPC 风暴; 解析完成时校验 pending
   *  归属 (cancel/切会话已作废则跳过回填, 防僵尸条目); 失败静默 (TDLib 本地库查询,
   *  失败罕见且对端持续输入时下次动作自愈)。 */
  private touchTypingSender(dlg: TGDialog, chatId: number, userId: number): void {
    const cached = this.typingSenderNames.get(userId);
    if (cached !== undefined) {
      this.addTypingUser(dlg, chatId, userId, cached);
      return;
    }
    // 在途去重: 同一用户多会话同时输入时记会话集合 (R52 P3: 原单槽 Map 丢弃第二会话
    // typing 事件 → 该会话"正在输入…"缺失至下个动作), 解析完成后回填全部在途会话
    let pendingSet = this.typingNamePending.get(userId);
    if (pendingSet === undefined) {
      pendingSet = new Set<number>();
      this.typingNamePending.set(userId, pendingSet);
      TDLibService.getInstance().getUser(userId).then((u: Record<string, Object>) => {
        const name = getUserDisplayName(tdUserToTGUser(u));
        this.typingSenderNames.set(userId, name);
        // 缓存上限 (大群多人 typing 防无界增长; 与 HistoryReply.userNameCache 同 idiom)
        if (this.typingSenderNames.size > 1000) {
          const firstKey = this.typingSenderNames.keys().next();
          if (!firstKey.done) this.typingSenderNames.delete(firstKey.value);
        }
        // 解析期间 cancel/切会话的会话已不在集合中 → 自动跳过回填 (防僵尸条目)
        const doneSet = this.typingNamePending.get(userId);
        this.typingNamePending.delete(userId);
        if (doneSet === undefined || name.length === 0) return;
        doneSet.forEach((cid: number): void => {
          const dlg2 = this.byId.get(cid) ?? this.archivedById.get(cid);
          if (dlg2) this.addTypingUser(dlg2, cid, userId, name);
        });
      }).catch((): void => {
        this.typingNamePending.delete(userId);
      });
    }
    pendingSet.add(chatId);
  }

  /** F59: 显示名去重入列 + F61 时间戳保活/清扫启动 (原 updateChatAction 内联逻辑迁移;
   *  messageSenderChat 匿名管理员沿用 userId=0 + '' 键, A49-06 另行处理) */
  private addTypingUser(dlg: TGDialog, chatId: number, userId: number, name: string): void {
    if (dlg.typingUsers.indexOf(name) < 0) dlg.typingUsers.push(name);
    let tsBySender = this.typingTs.get(chatId);
    if (!tsBySender) {
      tsBySender = new Map();
      this.typingTs.set(chatId, tsBySender);
    }
    tsBySender.set(userId, Math.floor(Date.now() / 1000));
    this.armTypingSweep();
  }

  /** F59: typing 停止 (messageSenderUser) —— 按 userId 移除 + F61 时间戳同步清理;
   *  数字 id 兜底 (缓存未命中/历史残留数据); 在途集合移除本会话 (他会话解析不受影响) */
  private stopTypingSender(dlg: TGDialog, chatId: number, userId: number): void {
    const name = this.typingSenderNames.get(userId);
    this.removeTypingUser(dlg, chatId, userId, name !== undefined ? name : String(userId));
    const pendingSet = this.typingNamePending.get(userId);
    if (pendingSet !== undefined) {
      pendingSet.delete(chatId);
      if (pendingSet.size === 0) this.typingNamePending.delete(userId);
    }
  }

  /** F59: 按 userId 移除 typing 条目 + F61 时间戳同步清理 (停止/取消共用)。
   *  展示名仅当无其他活跃同名人时移除 (R52 P3: 同群重名用户互不误清 —— 原按显示名
   *  filter 会连带移除仍活跃的同名用户条目)。空表清理防清扫器空转 */
  private removeTypingUser(dlg: TGDialog, chatId: number, userId: number, name: string): void {
    const tsBySender = this.typingTs.get(chatId);
    if (tsBySender) {
      tsBySender.delete(userId);
      // 其余活跃发送者仍有同名 → 保留展示条目 (该用户仍在输入)
      let stillActive: boolean = false;
      tsBySender.forEach((_ts: number, otherId: number): void => {
        if (!stillActive) {
          const otherName: string = otherId > 0 ? (this.typingSenderNames.get(otherId) ?? '') : '';
          if (otherName === name) stillActive = true;
        }
      });
      if (!stillActive) {
        dlg.typingUsers = dlg.typingUsers.filter((u: string): boolean => u !== name);
      }
      if (tsBySender.size === 0) this.typingTs.delete(chatId);
    } else {
      dlg.typingUsers = dlg.typingUsers.filter((u: string): boolean => u !== name);
    }
  }

  // ==================== F61: typing 超时兜底 (49-4) ====================

  /** F61: typing 条目超时清扫 —— 超过 TYPING_TTL_SEC 无新动作的条目移除并 notify
   *  (防弱网/断连间隙 chatActionCancel 丢失残留僵尸"正在输入…"; 对齐 TDLib sendChatAction
   *  服务端 5s 生命周期 + 余量)。5s 周期, 仅在存在 typing 条目时运行 (空表停表防空转)。
   *  R52 P3: 键为 userId (重名用户互不误清), 展示名经 typingSenderNames 反查
   *  (缓存淘汰边缘: 名不可得时保留展示条目, 下次该用户动作自愈) */
  private sweepTyping(): void {
    const nowSec = Math.floor(Date.now() / 1000);
    let dirty = false;
    this.typingTs.forEach((tsBySender: Map<number, number>, chatId: number): void => {
      const expired: number[] = [];
      tsBySender.forEach((ts: number, userId: number): void => {
        if (nowSec - ts > Dialogs.TYPING_TTL_SEC) expired.push(userId);
      });
      if (expired.length === 0) return;
      expired.forEach((userId: number): void => { tsBySender.delete(userId); });
      if (tsBySender.size === 0) this.typingTs.delete(chatId);
      // 展示侧同步移除 (双表查找与 updateChatAction 同源; 会话已删/已移则仅清时间戳)
      const dlg = this.byId.get(chatId) ?? this.archivedById.get(chatId);
      if (dlg && dlg.typingUsers.length > 0) {
        const before = dlg.typingUsers.length;
        for (const userId of expired) {
          const name: string = userId > 0 ? (this.typingSenderNames.get(userId) ?? '') : '';
          if (dlg.typingUsers.indexOf(name) < 0) continue;
          // 其余活跃发送者仍有同名 → 保留展示条目 (重名用户互不误清)
          let stillActive: boolean = false;
          tsBySender.forEach((_ts: number, otherId: number): void => {
            if (!stillActive) {
              const otherName: string = otherId > 0 ? (this.typingSenderNames.get(otherId) ?? '') : '';
              if (otherName === name) stillActive = true;
            }
          });
          if (!stillActive) {
            dlg.typingUsers = dlg.typingUsers.filter((u: string): boolean => u !== name);
          }
        }
        if (dlg.typingUsers.length !== before) dirty = true;
      }
    });
    if (dirty) this.notify();
    if (this.typingTs.size === 0) this.stopTypingSweep();
  }

  /** F61: 启动 5s 清扫周期 (幂等; 首个 typing 条目出现时调用) */
  private armTypingSweep(): void {
    if (this.typingTimer === 0) {
      this.typingTimer = setInterval((): void => { this.sweepTyping(); }, Dialogs.TYPING_SWEEP_MS);
    }
  }

  /** F61: 停止清扫周期 (空表/复位时调用) */
  private stopTypingSweep(): void {
    if (this.typingTimer !== 0) {
      clearInterval(this.typingTimer);
      this.typingTimer = 0;
    }
  }
}

/**
 * 会话/聊天副标题计算纯函数 (J 域"副标题级联去重"单一数据源)。
 * 原有多处重复实现与分支不一致: MainWindowColumns.subtitleText 与 TGChatHeader.localSubtitle
 * 各自实现同一条"typing > 成员数 > 在线 > 最后消息"级联, TGDialogRow.preview 单独实现行预览
 * (typing > 草稿 > 最后消息), 已读勾/未读判定散落行内 —— 统一收敛到本类, 消除重复与漂移。
 * 纯函数约定: 不读 UI 上下文/系统时间, 依赖值 (typing 文案、当前时间戳) 由调用方传参,
 * 同一输入恒得同一输出 (可单测)。输出与现状逐字符一致 (纯重构, 行为零变化)。
 * 未覆盖项: 时间标签已由 pc/common/PCFormat.formatDialogTime 单一提供; 置顶/静音为模型
 * 字段直读 (isPinned/isMuted), 无计算逻辑, 无需在此重复。
 */
export class SubtitleComputer {
  /** 会话行预览文本: typing > 草稿 > 最后消息 (出站加 "我: " 前缀; 镜像 TGDialogRow.preview)。
   *  typingLabel 为调用方解析的 typing 文案 (资源串 'typing', 失败回退 '正在输入…')。 */
  static previewText(d: TGDialog, typingLabel: string): string {
    if (d.typingUsers.length > 0) return typingLabel;
    if (d.isDraft && d.draft.length > 0) return rs('draft_prefix', '草稿:') + ' ' + d.draft;
    const m = d.lastMessage;
    return d.lastMessageIsOutgoing ? rs('me_prefix', '我: ') + m : m;
  }

  /** 聊天顶栏副标题级联: typing > 成员数 > 在线 > 最后消息
   *  (镜像 MainWindowColumns.subtitleText / TGChatHeader.localSubtitle)。
   *  typingLabel: 非群聊 typing 文案 (资源串 'typing' 或回退 '正在输入…'; 群聊级联自带 "等N人");
   *  nowSec: 当前 Unix 秒 (调用方传 Math.floor(Date.now() / 1000)), "x 分钟前上线" 相对时间基准。 */
  static headerSubtitle(d: TGDialog, typingLabel: string, nowSec: number): string {
    if (d.typingUsers.length > 0) {
      if (d.isGroup) {
        const first = d.typingUsers[0];
        if (d.typingUsers.length > 1) {
          return rs('typing_group', first + ` 等${d.typingUsers.length}人 正在输入…`, first, d.typingUsers.length);
        }
        return rs('typing_single', first + ' 正在输入…', first);
      }
      return typingLabel;
    }
    if (d.__tdChat && d.__tdChat.memberCount > 0) {
      if (d.isChannel) return rs('subscribers_count', d.__tdChat.memberCount + ' 订阅者', d.__tdChat.memberCount);
      if (d.isGroup) return rs('members_count', d.__tdChat.memberCount + ' 成员', d.__tdChat.memberCount);
    }
    const online = SubtitleComputer.onlineLabel(d, nowSec);
    if (online.length > 0) return online;
    return d.lastMessage.length > 0 ? d.lastMessage : '';
  }

  /** 私聊在线文案: "在线" / "x 分钟前上线" / "x 小时前上线" / "离线"; 非私聊/未知 → ""。
   *  (headerSubtitle 在线段独立暴露, 供资料页等复用; 镜像原级联在线分支) */
  static onlineLabel(d: TGDialog, nowSec: number): string {
    if (!d.__tdUser) return '';
    if (d.__tdUser.isOnline) return rs('online', '在线');
    if (d.__tdUser.lastSeen > 0) {
      const diff: number = Math.floor(nowSec) - d.__tdUser.lastSeen;
      if (diff < 3600) return rs('last_seen_min', Math.floor(diff / 60) + ' 分钟前上线', Math.floor(diff / 60));
      if (diff < 86400) return rs('last_seen_hour', Math.floor(diff / 3600) + ' 小时前上线', Math.floor(diff / 3600));
      return rs('offline', '离线');
    }
    return '';
  }

  /** 出站消息已读勾: "✓✓" 已读 / "✓" 未读 / "" 非出站或空预览 (镜像 TGDialogRow 行内已读标记) */
  static readTicks(d: TGDialog): string {
    if (!d.lastMessageIsOutgoing || d.lastMessage.length === 0) return '';
    return d.lastMessageIsRead ? '✓✓' : '✓';
  }

  /** 正在输入判定 (镜像 MainWindowColumns.isTyping / TGChatHeader.localTyping / TGDialogRow.preview 首分支) */
  static isTyping(d: TGDialog): boolean {
    return d.typingUsers.length > 0;
  }

  /** 会话有未读 (未读计数>0 或标为未读; 镜像 TGChatHeader.localUnread / TGDialogRow 左滑已读判定) */
  static hasUnread(d: TGDialog): boolean {
    return d.unreadCount > 0 || d.markAsUnread;
  }
}

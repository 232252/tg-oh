import { TDLibService, rs } from '@tgoh/core';
import { ChatFacade } from '@tgoh/core';
import { tdUserToTGUser } from '@tgoh/core';
import { TGUser, UserStatus } from '@tgoh/core';
import { ReactionTab, ReactionDataSource } from './ReactionDataSource';
import { ReactionUserRow } from './ReactionUserRow';
import { ReactionTabs } from './ReactionTabs';
import { TGEmojiLoader, EmojiCellState } from '@tgoh/core';
import { TextSegment } from '@tgoh/core';
import { StickerAnimView } from './StickerAnimView';
import { toFileUri } from '@tgoh/utils';

/** splitSenders 解析结果 (kinds/ids/chatIds 对齐: 0=用户, 1=会话, 2=跳过) */
interface SplitSenderResult {
  kinds: number[];
  ids: number[];
  chatIds: number[];
}

/**
 * 反应者列表面板
 * 点击消息气泡底部某 reaction emoji → 弹出该 reaction 的反应者列表。
 * 顶部按消息聚合 reactions 分组的多个 tab, 切换保留各自分页状态; 管理员可删除他人反应。
 * TDLib: getMessageAddedReactions(chat_id, message_id, reaction_type, offset, limit) (schema)
 */
@ComponentV2
export struct ReactionListPanel {
  @Param chatId: number = 0;
  @Param messageId: number = 0;
  @Param emoji: string = '';
  /** 自定义表情反应 id (TDLib reactionTypeCustomEmoji.custom_emoji_id, int64 以 string 传输), 非空表示入口为自定义反应
   *  (R12 15-5: TDLibService.getMessageAddedReactions 已增 customEmojiId 参数, 本面板不再直调 send 构造载荷) */
  @Param customEmojiId: string = '';
  @Param onClose: () => void = () => {};
  @Local users: TGUser[] = [];
  /** 反应者 LazyForEach 数据源 (替换原 ForEach 全量渲染) */
  private ds: ReactionDataSource = new ReactionDataSource();
  @Local totalCount: number = 0;
  @Local loading: boolean = false;
  /** 分页游标 (getMessageAddedReactions next_offset, 空=无更多) */
  @Local nextOffset: string = '';
  @Local loadingMore: boolean = false;

  // ===== 多反应 tab =====
  /** 消息聚合反应列表 (emoji + 自定义表情反应; custom/paid 无 emoji 跳过), 空=数据未就绪 */
  @Local tabItems: ReactionTab[] = [];
  /** 当前选中 tab (初始为入口 emoji, 切换后为对应 tab) */
  @Local activeEmoji: string = '';
  /** 当前选中 tab 的自定义表情 id (非空 = 当前为自定义表情 tab; 其 emoji 恒空串,
   *  与 activeEmoji 互补标识 tab 身份, 缓存键/切换守卫/直调查询均以此为准) */
  @Local activeCustomId: string = '';
  /** 自定义表情贴纸已下载路径 (customEmojiId → path); 整体赋值触发 UI 刷新 */
  @Local emojiPaths: Map<string, string> = new Map<string, string>();
  /** 自定义表情加载器 (getCustomEmojiStickers 元数据 + 下载缓存; 顶栏/tab 贴纸渲染共用, 同 MessageBubble 模式) */
  private emojiLoader: TGEmojiLoader = new TGEmojiLoader((paths: Map<string, string>): void => {
    this.emojiPaths = paths;
  }, (): Map<string, string> => this.emojiPaths);
  /** 各 tab 已加载数据缓存 (切换保留分页状态: 列表/总数/游标) */
  private tabUsers: Map<string, TGUser[]> = new Map<string, TGUser[]>();
  private tabTotal: Map<string, number> = new Map<string, number>();
  private tabNextOffset: Map<string, string> = new Map<string, string>();
  // ===== 管理员删反应 =====
  /** 当前用户是聊天管理员且消息非本人 → 行菜单显示删除反应 */
  @Local canManage: boolean = false;
  /** 删除请求进行中 (防重复点击) */
  private deleting: boolean = false;
  /** 删除失败提示 (2s 自动清除) */
  @Local actionHint: string = '';
  private hintTimer: number = 0;
  /** 加载请求序号: 每次 loadReacters/loadMore 自增并记录, finally 仅当 seq 匹配最新才清 loading 标志
   *  (修: try 内 return 后 finally 仍执行覆盖新请求状态的竞态) */
  private reqSeq: number = 0;
  /** 首屏加载失败标志 (失败时显示占位提示而非误导性空列表) */
  @Local loadFailed: boolean = false;
  /** 会话反应者伪 id 偏移 (R12 15-3): 伪 id = chat_id - OFFSET 恒负 (用户 id 恒正不冲突,
   *  TDLib 群/频道 chat_id 恒为负, 偏移后仍恒负), 反解 = 伪 id + OFFSET */
  private static readonly CHAT_PSEUDO_OFFSET: number = 1000000000000;

  aboutToAppear(): void {
    // 入口 tab 身份: 普通 emoji → emoji 字符; 自定义入口的 emoji 仅为调用方占位 (mapper 固定 '⭐'),
    // 不作 tab 身份 → 置空串 (身份由 activeCustomId 承载, 与 switchTab/curTabKey/顶栏渲染契约一致)
    this.activeEmoji = this.customEmojiId.length > 0 ? '' : this.emoji;
    this.activeCustomId = this.customEmojiId;
    // 预拉入口自定义表情贴纸 (initMeta 完成后按全部 tab 补齐; 普通 emoji 入口跳过)
    if (this.customEmojiId.length > 0) {
      this.emojiLoader.loadCustomEmojis([this.emojiSegOf(this.customEmojiId)]);
    }
    // 并行: 聚合反应 → tab 列表 + 管理员判定; 当前 tab 反应者列表
    this.initMeta();
    this.loadReacters();
  }

  aboutToDisappear(): void {
    // 卸载时清理提示定时器, 防止回调已销毁组件的 @State
    if (this.hintTimer > 0) {
      clearTimeout(this.hintTimer);
      this.hintTimer = 0;
    }
    // 作废在途加载请求: 递增 reqSeq 使 loadReacters/loadMore 的 seq 守卫失效,
    // 防止组件销毁后 in-flight 回调仍写入 @State/缓存
    this.reqSeq++;
  }

  private async loadReacters(): Promise<void> {
    // 当前 tab 身份快照 (custom tab 的 activeEmoji 恒空串, 切换守卫须以 customEmojiId 判定)
    const em = this.activeEmoji;
    const cid = this.activeCustomId;
    // 原 emoji 守卫不覆盖 custom tab (其 emoji 为空串) → 改判: emoji 非空或当前 tab 为自定义
    // 守卫: 仅 chatId===0 视为未传入/非法 (群/频道 chat_id 恒负, <=0 会把合法会话误判非法);
    // messageId 服务端消息恒正, 保持 <=0 跳过 (本地草稿负 id 无 reaction 数据)
    if (this.chatId === 0 || this.messageId <= 0) return;
    if (em.length === 0 && cid.length === 0) return;
    const seq = ++this.reqSeq;
    this.loading = true;
    this.loadFailed = false;
    try {
      // R12 15-5: getMessageAddedReactions 已增 customEmojiId 参数, 自定义 tab 不再直调 send (双份构造消除);
      // custom_emoji_id int64 以 string 原样传输 (Number 转换超 2^53 丢精度)
      const res = await TDLibService.getInstance().getMessageAddedReactions(
        this.chatId, this.messageId, em, '', 100, cid);
      // 期间已切 tab → 丢弃过期结果
      if (em !== this.activeEmoji || cid !== this.activeCustomId) return;
      // R12 15-3 total_count 修正: addedReactions.total_count 可能计入 paid 匿名反应者
      // (其 sender_id 为无效对话, TDLib 侧直接丢弃 → 列表不可枚举, 直取服务端值即虚高);
      // interaction_info 的 messageReaction.total_count 为按类型权威计数 (reactionTypePaid 独立条目不计入普通/自定义)
      // → 有权威计数优先, 无则回退服务端值
      const auth = this.authoritativeCount(em, cid);
      this.totalCount = auth >= 0 ? auth : ((res['total_count'] as number) ?? 0);
      // 记录分页游标
      this.nextOffset = String(res['next_offset'] ?? '');
      const recent = res['reactions'] as Object[] | undefined;
      // R12 15-3: 解析 addedReaction.sender_id (MessageSender tl:7213) — messageSenderUser + messageSenderChat
      // 均收集 (原实现丢弃会话反应者 → total_count 虚高); paid 匿名/未知 sender 跳过
      const refs = this.splitSenders(recent);
      // 并发取反应者信息 (用户 getUser + 会话 getChat 混合单池, 并发上限 6 防高人数列表拥塞 RPC, 单条失败跳过不拖垮整页)
      const settled = await this.fetchReactors(refs.kinds, refs.ids, refs.chatIds);
      // 并发取信息期间同样可能切 tab, 赋值前须再守卫 (原串行循环后无守卫, 旧请求会覆盖新 tab 列表)
      if (em !== this.activeEmoji || cid !== this.activeCustomId) return;
      const list: TGUser[] = [];
      for (let i = 0; i < settled.length; i++) {
        const u = settled[i];
        if (u !== null) {
          list.push(u);
        }
      }
      this.users = list;
      this.ds.update(this.users);
      // 写入当前 tab 缓存 (切换保留分页状态)
      this.cacheTab();
    } catch (e) {
      // 加载失败 (不写缓存, 切回该 tab 时重试); 仅最新请求标记失败, 过期请求不得误标
      if (seq === this.reqSeq) {
        this.loadFailed = true;
      }
    } finally {
      // 仅最新请求落定 loading 标志 (过期请求的 finally 不得覆盖新请求的进行中状态)
      if (seq === this.reqSeq) {
        this.loading = false;
        this.loadingMore = false;
      }
    }
  }

  /** 滚动到底加载下一页反应者 */
  private async loadMore(): Promise<void> {
    if (this.loading || this.loadingMore || this.nextOffset.length === 0) return;
    const em = this.activeEmoji;
    const cid = this.activeCustomId;
    const seq = ++this.reqSeq;
    this.loadingMore = true;
    try {
      // R12 15-5: 分页同样走 getMessageAddedReactions 封装 (customEmojiId 参数), 不再直调 send
      const res = await TDLibService.getInstance().getMessageAddedReactions(
        this.chatId, this.messageId, em, this.nextOffset, 100, cid);
      // 期间已切 tab → 丢弃过期结果
      if (em !== this.activeEmoji || cid !== this.activeCustomId) return;
      this.nextOffset = String(res['next_offset'] ?? '');
      const recent = res['reactions'] as Object[] | undefined;
      // R12 15-3: sender_id 解析同 loadReacters (messageSenderUser + messageSenderChat 均收集)
      const refs = this.splitSenders(recent);
      // 并发取反应者信息 (用户 + 会话混合单池, 并发上限 6, 同 loadReacters)
      const settled = await this.fetchReactors(refs.kinds, refs.ids, refs.chatIds);
      // 并发取信息期间同样可能切 tab, 追加前须再守卫 (原串行循环后无守卫, 旧分页会污染新 tab 列表)
      if (em !== this.activeEmoji || cid !== this.activeCustomId) return;
      const more: TGUser[] = [];
      for (let i = 0; i < settled.length; i++) {
        const u = settled[i];
        if (u !== null) {
          more.push(u);
        }
      }
      this.users = this.users.concat(more);
      this.ds.update(this.users);
      // 分页后同步当前 tab 缓存
      this.cacheTab();
    } catch (e) {
      // 分页失败静默
    } finally {
      // 仅最新请求落定 loading 标志 (过期分页请求不得把 loadingMore 卡死)
      if (seq === this.reqSeq) {
        this.loading = false;
        this.loadingMore = false;
      }
    }
  }

  /** 解析 addedReaction.sender_id (MessageSender tl:7213) → 用户/会话 id 分列 (kinds 与 ids/chatIds 对齐:
   *  0=用户, 1=会话, 2=跳过; R12 15-3: messageSenderChat 不再丢弃;
   *  user_id==0 / 未知 sender 为 paid 匿名哨兵 (TDLib 侧无效对话即丢弃) → 不可展示, 跳过并由权威计数修正 total_count) */
  private splitSenders(recent: Object[] | undefined): SplitSenderResult {
    const kinds: number[] = [];
    const ids: number[] = [];
    const chatIds: number[] = [];
    if (recent && Array.isArray(recent)) {
      for (let i = 0; i < recent.length; i++) {
        const item = recent[i] as Record<string, Object>;
        const sender = item['sender_id'] as Record<string, Object> | undefined;
        const st: string = sender !== undefined ? ((sender['@type'] as string) ?? '') : '';
        // sender !== undefined 前置收窄 (st 派生自 sender, 不触发 TS 窄化)
        if (sender !== undefined && st === 'messageSenderUser') {
          const userId = ((sender['user_id'] as number) ?? 0);
          if (userId > 0) {
            kinds.push(0);
            ids.push(userId);
          } else {
            kinds.push(2);
          }
        } else if (sender !== undefined && st === 'messageSenderChat') {
          const chatId = ((sender['chat_id'] as number) ?? 0);
          if (chatId !== 0) {
            kinds.push(1);
            chatIds.push(chatId);
          } else {
            kinds.push(2);
          }
        } else {
          kinds.push(2);
        }
      }
    }
    return { kinds: kinds, ids: ids, chatIds: chatIds } as SplitSenderResult;
  }

  /** 并发取反应者信息 (用户 getUser / 会话 getChat 混合单池, 并发上限 6 — 原全量 Promise.all 百人同时发 RPC 会拥塞;
   *  单条失败跳过不拖垮整页; loadReacters/loadMore 共用; kinds 顺序保序, 结果与 kinds 对齐, 失败槽位为 null) */
  private async fetchReactors(kinds: number[], ids: number[], chatIds: number[]): Promise<(TGUser | null)[]> {
    const results: (TGUser | null)[] = new Array<TGUser | null>(kinds.length);
    let next = 0;
    let ui = 0;
    let ci = 0;
    const worker = async (): Promise<void> => {
      // 信号量 worker: 取号循环 (JS 单线程事件循环下 next/ui/ci 自增无竞态), 每 worker 串行取信息
      while (next < kinds.length) {
        const i = next;
        next = next + 1;
        const k = kinds[i];
        if (k === 0) {
          const uid = ids[ui];
          ui = ui + 1;
          results[i] = await ChatFacade.get().getUser(uid)
            .then((userRes: Record<string, Object>): TGUser => tdUserToTGUser(userRes))
            .catch((): TGUser | null => null);
        } else if (k === 1) {
          const cid = chatIds[ci];
          ci = ci + 1;
          results[i] = await TDLibService.getInstance().getChat(cid)
            .then((chatRes: Record<string, Object>): TGUser => this.chatToPseudoUser(chatRes))
            .catch((): TGUser | null => null);
        }
      }
    };
    const pool: Promise<void>[] = [];
    const n = Math.min(6, kinds.length);
    for (let k = 0; k < n; k++) {
      pool.push(worker());
    }
    await Promise.all(pool);
    return results;
  }

  /** 会话反应者 → 伪 TGUser 行 (R12 15-3: messageSenderChat 不丢弃; id 编码为恒负伪 id = chat_id - CHAT_PSEUDO_OFFSET,
   *  与正的用户 id 不冲突 — TDLib 用户 id 恒正, 群/频道 chat_id 恒为负 (偏移后仍恒负);
   *  反解 chat_id = 伪 id + OFFSET (removeReaction 用); firstName = 会话标题, username = 频道/超级群 @username) */
  private chatToPseudoUser(chat: Record<string, Object>): TGUser {
    const chatId = ((chat['id'] as number) ?? 0);
    const title = String(chat['title'] ?? '');
    // username 取 usernames.active_usernames 首个 (tl:2385 顶层 username 字段已不存在), 兼容旧字段兜底
    let username = '';
    const usernames = chat['usernames'] as Record<string, Object> | undefined;
    if (usernames) {
      const active = usernames['active_usernames'] as Object[] | undefined;
      if (active !== undefined && active.length > 0) {
        username = String(active[0]);
      }
    }
    if (username.length === 0) {
      username = String(chat['username'] ?? '');
    }
    return {
      id: chatId - ReactionListPanel.CHAT_PSEUDO_OFFSET,
      firstName: title, lastName: '', username: username, phone: '',
      photoUrl: '', photoBigUrl: '', status: UserStatus.Empty, lastSeen: 0, isOnline: false,
      isBot: false, isVerified: false, isPremium: false, isContact: false,
      isMutualContact: false, isDeleted: false, isSelf: false, isSupport: false,
      bio: '', restrictionReason: '', hasVideoAvatar: false,
    };
  }

  /** 当前 tab 的权威计数 (源 interaction_info.reactions 的 messageReaction.total_count: 按类型计数,
   *  reactionTypePaid 为独立条目不计入普通/自定义反应 — R12 15-3: 服务端 addedReactions.total_count
   *  可能计入 paid 匿名反应者导致虚高, 有权威计数则优先; 找不到/tab 为兜底入口 (count=0) → -1 回退服务端值) */
  private authoritativeCount(em: string, cid: string): number {
    const key = cid.length > 0 ? cid : em;
    for (let i = 0; i < this.tabItems.length; i++) {
      const t = this.tabItems[i];
      const tkey = t.customEmojiId.length > 0 ? t.customEmojiId : t.emoji;
      if (tkey === key && t.count > 0) {
        return t.count;
      }
    }
    return -1;
  }

  /** 当前 tab 唯一键 (custom tab → customEmojiId, emoji tab → emoji; 缓存键/高亮/切换守卫共用) */
  private curTabKey(): string {
    return this.activeCustomId.length > 0 ? this.activeCustomId : this.activeEmoji;
  }

  /** 入口反应的 tab 项 (custom → 空 emoji + customEmojiId; 普通 → emoji; 聚合数据兜底/前置插入用) */
  private entryTab(): ReactionTab {
    return this.customEmojiId.length > 0
      ? { emoji: '', customEmojiId: this.customEmojiId, count: 0 }
      : { emoji: this.emoji, customEmojiId: '', count: 0 };
  }

  /** 渲染状态解析用段 (cellState 仅取 customEmojiId, 复用加载器缓存; 顶栏/tab 贴纸共用) */
  private emojiSegOf(cid: string): TextSegment {
    return {
      text: '', bold: false, italic: false, code: false, strikethrough: false,
      underline: false, spoiler: false, isLink: false, url: '', isBlockquote: false,
      isCustomEmoji: true, customEmojiId: cid, kind: '', value: ''
    };
  }

  /** 收集 tab 中全部自定义表情 id 段 (批量拉取贴纸元数据/下载, 切换 tab 无需等待) */
  private buildEmojiSegs(): TextSegment[] {
    const segs: TextSegment[] = [];
    for (let i = 0; i < this.tabItems.length; i++) {
      const cid = this.tabItems[i].customEmojiId;
      if (cid.length > 0) {
        segs.push(this.emojiSegOf(cid));
      }
    }
    return segs;
  }

  /** 顶栏自定义表情 (tgs → StickerAnimView 动画, webp 本体/webm 缩略图 → Image;
   *  拉取中/失败 👍 兜底; 仿 MessageBubble EmojiCell 渲染分支) */
  @Builder
  HeaderEmoji(es: EmojiCellState) {
    if (es.format === 'tgs' && es.fileId > 0) {
      StickerAnimView({
        fileId: es.fileId,
        mediaWidth: es.width,
        mediaHeight: es.height,
        displaySize: 18
      })
      .width(18)
      .height(18)
    } else if (es.path.length > 0) {
      Image(toFileUri(es.path))
        .width(18)
        .height(18)
        .objectFit(ImageFit.Contain)
        .sourceSize({ width: 36, height: 36 })
    } else {
      Text('👍')
        .fontSize(16)
        .fontWeight(FontWeight.Medium)
    }
  }

  /** 拉消息聚合反应 → tab 列表; getMe + getChatMember → 管理员判定 (失败兜底: 单 tab + 不可管理) */
  private async initMeta(): Promise<void> {
    const ts = TDLibService.getInstance();
    // 入口 tab 快照 (initMeta 慢于 loadReacters 时按此判定未切 tab, 回填权威计数)
    const em0 = this.activeEmoji;
    const cid0 = this.activeCustomId;
    try {
      const msg = await ts.getMessage(this.chatId, this.messageId);
      // 消息发送者 (messageSenderUser; 频道帖等非用户发送 → 0, 不视为本人)
      const sender = msg['sender_id'] as Record<string, Object> | undefined;
      const senderId = sender !== undefined && (sender['@type'] as string) === 'messageSenderUser'
        ? ((sender['user_id'] as number) ?? 0) : 0;
      const me = await ts.getMe();
      const myId: number = (me['id'] as number) ?? 0;
      // 管理员判定: 当前用户在会话中的身份 (私聊/查询失败 → 非管理员)
      let isAdmin = false;
      if (myId > 0) {
        try {
          const member = await ts.getChatMember(this.chatId, myId);
          const status = member['status'] as Record<string, Object> | undefined;
          const st: string = status ? (status['@type'] as string) : '';
          isAdmin = st === 'chatMemberStatusCreator' || st === 'chatMemberStatusAdministrator';
        } catch (e) {
          isAdmin = false;
        }
      }
      this.canManage = isAdmin && senderId > 0 && senderId !== myId;
      // tab 列表: message.interaction_info.reactions.reactions[] (tl:2964), emoji + 自定义表情反应 (paid 无可见表情跳过)
      const inter = msg['interaction_info'] as Record<string, Object> | undefined;
      const reacObj = inter ? (inter['reactions'] as Record<string, Object> | undefined) : undefined;
      const arr = reacObj ? (reacObj['reactions'] as Object[] | undefined) : undefined;
      const tabs: ReactionTab[] = [];
      if (arr !== undefined && Array.isArray(arr)) {
        for (let i = 0; i < arr.length; i++) {
          const r = arr[i] as Record<string, Object>;
          const type = r['type'] as Record<string, Object> | undefined;
          if (!type) continue;
          const ttype = type['@type'] as string;
          if (ttype === 'reactionTypeEmoji') {
            const em = (type['emoji'] as string) ?? '';
            if (em.length === 0) continue;
            tabs.push({ emoji: em, customEmojiId: '', count: (r['total_count'] as number) ?? 0 });
          } else if (ttype === 'reactionTypeCustomEmoji') {
            // 自定义表情反应: 无 emoji 字符, 以 custom_emoji_id (int64 string 传输) 为 tab 身份
            const cid = String(type['custom_emoji_id'] ?? '');
            if (cid.length === 0) continue;
            tabs.push({ emoji: '', customEmojiId: cid, count: (r['total_count'] as number) ?? 0 });
          }
        }
      }
      if (tabs.length === 0) {
        // 兜底: 聚合数据缺失时仅保留入口反应 (getMessageAddedReactions 必须指定 reaction_type)
        tabs.push(this.entryTab());
      }
      // 保证入口反应有对应 tab (聚合缺该反应时前置插入, 保持选中有效)
      let found = false;
      for (let i = 0; i < tabs.length; i++) {
        const t = tabs[i];
        if (this.customEmojiId.length > 0 ? t.customEmojiId === this.customEmojiId : t.emoji === this.emoji) {
          found = true;
          break;
        }
      }
      if (!found) {
        tabs.unshift(this.entryTab());
      }
      this.tabItems = tabs;
      // 全部 tab 自定义表情贴纸批量拉取 (loader 内部去重, 切换 tab 无需等待)
      this.emojiLoader.loadCustomEmojis(this.buildEmojiSegs());
      // 仅当用户尚未切 tab (activeEmoji 仍为初始值) 时才回填, 防 initMeta 晚到覆盖快速切换
      if (this.activeEmoji === this.emoji && this.activeCustomId === this.customEmojiId) {
        this.activeEmoji = this.emoji;
      }
      // R12 15-3: 聚合就绪后按权威计数回填 header — 竞态兜底: loadReacters 先于 initMeta 完成时
      // totalCount 仍是服务端值 (可能含 paid 匿名虚高); 仅当入口 tab 未被切换且无分页游标时回填
      if (this.activeEmoji === em0 && this.activeCustomId === cid0 && this.nextOffset.length === 0) {
        const auth = this.authoritativeCount(this.activeEmoji, this.activeCustomId);
        if (auth >= 0) {
          this.totalCount = auth;
        }
      }
    } catch (e) {
      // 元数据失败兜底: 单 tab + 不可管理, 反应者列表仍可加载
      this.tabItems = [this.entryTab()];
      if (this.activeEmoji === this.emoji && this.activeCustomId === this.customEmojiId) {
        this.activeEmoji = this.emoji;
      }
      this.canManage = false;
    }
  }

  /** 切 tab (key = emoji 或 customEmojiId) → 缓存当前 tab 状态, 恢复目标 tab 缓存或首屏加载 */
  private switchTab(key: string): void {
    if (key === this.curTabKey()) return;
    this.cacheTab();
    this.actionHint = '';
    // 目标 tab 解析: custom tab 以 customEmojiId 为键 (emoji 恒空串不可作键); 未命中兜底按 emoji 处理
    let em = '';
    let cid = '';
    for (let i = 0; i < this.tabItems.length; i++) {
      const t = this.tabItems[i];
      if ((t.customEmojiId.length > 0 ? t.customEmojiId : t.emoji) === key) {
        em = t.emoji;
        cid = t.customEmojiId;
        break;
      }
    }
    if (cid.length === 0 && em.length === 0) {
      em = key;
    }
    this.activeEmoji = em;
    this.activeCustomId = cid;
    const cached = this.tabUsers.get(key);
    if (cached !== undefined) {
      // 已加载: 恢复缓存 (含空列表), 不重新请求
      this.loadFailed = false;
      this.users = cached;
      this.totalCount = this.tabTotal.get(key) ?? 0;
      this.nextOffset = this.tabNextOffset.get(key) ?? '';
      this.ds.update(this.users);
    } else {
      // 未加载: 清空并首屏加载
      this.users = [];
      this.totalCount = 0;
      this.nextOffset = '';
      this.ds.update(this.users);
      this.loadReacters();
    }
  }

  /** 写入当前 tab 的分页状态缓存 (键 = 当前 tab 唯一键, custom tab 用 customEmojiId) */
  private cacheTab(): void {
    const key = this.curTabKey();
    if (key.length === 0) return;
    this.tabUsers.set(key, this.users.slice());
    this.tabTotal.set(key, this.totalCount);
    this.tabNextOffset.set(key, this.nextOffset);
  }

  /** 通用确认框 (await 用户选择, resolve true=确认; 取消/点遮罩=false), UserProfilePanel 同款 */
  private confirmDialog(title: string, message: string, confirmText: string): Promise<boolean> {
    return new Promise<boolean>((resolve: (v: boolean) => void) => {
      this.getUIContext().showAlertDialog({
        title: title,
        message: message,
        autoCancel: true,
        primaryButton: {
          value: rs('cancel', '取消'),
          action: () => { resolve(false); }
        },
        secondaryButton: {
          value: confirmText,
          fontColor: $r('app.color.pc_red'),
          action: () => { resolve(true); }
        }
      });
    });
  }

  /** 管理员删除反应者 (deleteMessageReactionsFromSender tl:12621: 按消息按发送者删反应,
   *  等价 tdesktop messages.deleteParticipantReaction; R53 Y02b 收敛至 TDLibService 封装。
   *  注: removeMessageReaction (tl:12610) 本 fork 仅移除操作者自身反应 (remove_my_reaction), 不用于删他人)
   *  canManage 已保证消息非本人 (senderId !== myId), 删除他人反应为破坏性操作 → 执行前弹确认框 */
  private async removeReaction(u: TGUser): Promise<void> {
    if (!this.canManage || this.deleting) return;
    const ok: boolean = await this.confirmDialog(
      rs('reaction_delete', '删除反应'),
      rs('reaction_delete_confirm', '确定删除该用户的反应？'),
      rs('delete', '删除'));
    if (!ok) return;
    this.deleting = true;
    try {
      // R12 15-3: 会话反应者行以负伪 id 表示 (u.id < 0) → 反解原 chat_id 构造 messageSenderChat;
      // 普通用户 → messageSenderUser。R53 Y02b: sender_id 多态构造已收口
      // TDLibService.deleteMessageReactionsFromSender (td_api.h:45204), 本处仅反解真实 chat_id
      const senderUserId: number = u.id < 0 ? u.id + ReactionListPanel.CHAT_PSEUDO_OFFSET : u.id;
      await TDLibService.getInstance().deleteMessageReactionsFromSender(this.chatId, this.messageId, senderUserId);
      // 成功: 本地移除该反应者并同步计数 (列表/总数/tab 徽标)
      const idx = this.users.indexOf(u);
      if (idx >= 0) {
        const next = this.users.slice();
        next.splice(idx, 1);
        this.users = next;
        this.ds.update(this.users);
        this.totalCount = Math.max(0, this.totalCount - 1);
        // 缓存/徽标键须用当前 tab 唯一键 (custom tab 的 activeEmoji 为空串, 不能直接作键)
        this.cacheTab();
        this.updateTabCount(this.curTabKey(), this.totalCount);
      }
      this.actionHint = '';
    } catch (e) {
      // 失败兜底: 列表保持原样, 提示后自动清除
      this.actionHint = rs('reaction_delete_failed', '删除反应失败');
      if (this.hintTimer > 0) {
        clearTimeout(this.hintTimer);
      }
      this.hintTimer = setTimeout(() => { this.actionHint = ''; }, 2000);
    } finally {
      this.deleting = false;
    }
  }

  /** 删除成功后同步 tab 徽标人数 (键 = emoji 或 customEmojiId) */
  private updateTabCount(key: string, count: number): void {
    const next: ReactionTab[] = [];
    for (let i = 0; i < this.tabItems.length; i++) {
      const t = this.tabItems[i];
      const tkey = t.customEmojiId.length > 0 ? t.customEmojiId : t.emoji;
      next.push({ emoji: t.emoji, customEmojiId: t.customEmojiId, count: tkey === key ? count : t.count });
    }
    this.tabItems = next;
  }

  build() {
    Column() {
      // 顶栏
      Row() {
        // 顶栏标题: 自定义表情 tab 显示贴纸 (与 tab 栏同渲染链路), 普通 tab 原文
        Row() {
          if (this.activeCustomId.length > 0) {
            this.HeaderEmoji(this.emojiLoader.cellState(this.emojiSegOf(this.activeCustomId), this.emojiPaths))
          } else {
            Text(this.activeEmoji)
              .fontSize(16)
              .fontWeight(FontWeight.Medium)
          }
          Text(' ' + rs('reaction', '反应'))
            .fontSize(16)
            .fontWeight(FontWeight.Medium)
        }
        .layoutWeight(1)
        Text(this.totalCount + ' ' + rs('unit_people', '人'))
          .fontSize(13)
          .fontColor($r('app.color.pc_text_secondary'))
          .margin({ right: 8 })
        Text('✕')
          .fontSize(18)
          .fontColor($r('app.color.pc_text_secondary'))
          .onClick(() => { this.onClose(); })
          .accessibilityText(rs('close', '关闭'))
      }
      .width('100%')
      .height(52)
      .padding({ left: 16, right: 16 })

      Divider().color($r('app.color.pc_divider'))

      // 多反应 tab 栏 (仅 1 个反应时隐藏, 保持原单反应形态)
      ReactionTabs({
        tabItems: this.tabItems,
        activeTabKey: this.curTabKey(),
        emojiPaths: this.emojiPaths,
        emojiLoader: this.emojiLoader,
        onSelect: (key: string) => { this.switchTab(key); }
      })

      // 删除反应失败提示 (2s 自动清除)
      if (this.actionHint.length > 0) {
        Text(this.actionHint)
          .fontSize(12)
          .fontColor($r('app.color.pc_warning'))
          .width('100%')
          .padding({ left: 16, right: 16, top: 4 })
      }

      // 列表 (LazyForEach 懒加载, 原 ForEach 全量渲染千人列表卡顿)
      List() {
        if (this.loading) {
          ListItem() {
            Column() {
              Text(rs('loading', '加载中…'))
                .fontSize(14)
                .fontColor($r('app.color.pc_text_hint'))
                .margin({ top: 40 })
            }
            .width('100%')
          }
        } else if (this.loadFailed && this.users.length === 0) {
          ListItem() {
            Column() {
              Text(rs('poll_load_retry', '加载失败，请重试'))
                .fontSize(14)
                .fontColor($r('app.color.pc_warning'))
                .margin({ top: 40 })
            }
            .width('100%')
          }
        } else if (this.users.length === 0) {
          ListItem() {
            Column() {
              // 自定义反应也走真实查询, 空列表即无反应者 (加载失败由 loadFailed 分支提示)
              Text(rs('reaction_no_users', '暂无反应者'))
                .fontSize(14)
                .fontColor($r('app.color.pc_text_hint'))
                .margin({ top: 40 })
            }
            .width('100%')
          }
        } else {
          LazyForEach(this.ds, (u: TGUser, idx: number) => {
            ListItem() {
              ReactionUserRow({
                user: u,
                canManage: this.canManage,
                onRemove: (t: TGUser) => { this.removeReaction(t); }
              })
            }
          }, (u: TGUser) => String(u.id))
        }
      }
      .layoutWeight(1)
      .scrollBar(BarState.Auto)
      .onReachEnd(() => { this.loadMore(); })
    }
    .width('90%')
    .constraintSize({ maxWidth: 360 })
    .height(480)
    .backgroundColor($r('app.color.pc_header'))
    .borderRadius(12)
    .shadow({ radius: 32, color: $r('app.color.pc_shadow') })
    .clip(true)
  }
}

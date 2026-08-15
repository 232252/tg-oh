/**
 * 会话域操作 (从 TDLibService 拆出 2026-08-11 V167 R55 fix-55)
 *
 * TDLibService god object 按域拆分第五单元 (继 TDLibProxy/TDLibMedia/TDLibSticker):
 * - 纯 send 包装 + 域内互调 (getChat/markChatAsRead 等), 无跨域依赖; 仅需注入的 send 函数
 * - TDLibService 组合委托: 方法签名不变, 调用点零改动
 * - 本域范围 (93 方法含私有 chatListObj + ChatNotificationDetail 接口): 会话列表/详情/创建
 *   (loadChats/getChats/getChat/getSecretChat/createPrivateChat/createNewSecretChat),
 *   Chat 设置 (标题/头像/描述/背景/emoji 主题/草稿/通知/置顶/归档/已读/可用反应), 文件夹与
 *   文件夹邀请链接, 群组/超群创建与成员/权限/封禁管理, 论坛话题, 入群申请, 邀请链接,
 *   群统计/Boost, 事件日志, 拉黑组 (toggleChatIsBlocked/setMessageSenderBlocked/
 *   getBlockedMessageSenders), transferChatOwnership, SendAs (getChatAvailableMessageSenders/
 *   setChatMessageSender), getChatBotCommands, getBasicGroupFullInfo, 举报组 (reportChatPhoto/
 *   reportSupergroupSpam/reportSupergroupAntiSpamFalsePositive) 等
 * - 保留 TDLibService (消息域/其它域): getChatHistory/定时消息/置顶消息/已读反应/举报消息/
 *   emoji 主题缓存组 (R54 F25 并行重构保留, 下轮随迁)
 */

import { AppConfig } from '../service/AppConfig';

/** TDLib 请求发送函数 (与 TDLibService.send 同签名) */
export type ChatOpsSendFn = (method: string, params: Record<string, Object | null>, timeoutMs?: number) => Promise<Record<string, Object>>;

/**
 * 会话级通知细项 (48-9/48-13: chatNotificationSettings 整份读写, tl:6666/59884)。
 *  - muteFor: mute_for 剩余静音秒数 (0=开启通知, >0=静音秒数, 2147483647=永久)
 *  - muteStories: mute_stories 故事静音 (独立于消息静音, 服务端默认 false)
 *  - disableMention: disable_mention_notifications 关闭@提及通知
 *  - disablePinned: disable_pinned_message_notifications 关闭置顶消息通知
 *  - 写回策略: set 时单字段变更合并现有值后整份写 (避免多次 RPC, REG-N6 §6.6;
 *    use_default_* 与字段成对: use_default=false 才生效, 其余字段 use_default=true 保持服务端值)
 */
export interface ChatNotificationDetail {
  muteFor?: number;
  muteStories?: boolean;
  disableMention?: boolean;
  disablePinned?: boolean;
}
export class TDLibChatOps {
  private sendFn: ChatOpsSendFn;

  constructor(sendFn: ChatOpsSendFn) {
    this.sendFn = sendFn;
  }

  /** 拉黑/取消拉黑用户 (27-1 收尾: TDLib 无 toggleChatIsBlocked/setMessageSenderBlocked 方法名,
   *  官方方法为 setMessageSenderBlockList, tl:14291, 由下方本地桥接名 setMessageSenderBlocked 发送)。
   *  私聊 chatId 即 user_id (createPrivateChat 返回)。 */
  async toggleChatIsBlocked(chatId: number, isBlocked: boolean): Promise<Record<string, Object>> {
    await this.setMessageSenderBlocked(chatId, true, isBlocked);
    return { '@type': 'ok' } as Record<string, Object>;
  }

  /** R31-21-5: 移除会话操作条 (removeChatActionBar, td_api.tl:15481-15482)。
   *  ChatActionBar (chat.action_bar / updateChatActionBar) 由服务端下发,
   *  状态条右上 ✕ 按钮调用 — "不做其他任何动作地移除操作条"。返回 ok。 */
  async removeChatActionBar(chatId: number): Promise<Record<string, Object>> {
    return await this.sendFn('removeChatActionBar', { 'chat_id': chatId });
  }

  /** 设置群组/频道头像 (setChatPhoto) */
  async setChatPhoto(chatId: number, filePath: string): Promise<void> {
    const inputFile: Record<string, Object> = { '@type': 'inputFileLocal', 'path': filePath };
    const photo: Record<string, Object> = { '@type': 'inputChatPhotoStatic', 'photo': inputFile };
    await this.sendFn('setChatPhoto', { 'chat_id': chatId, 'photo': photo });
  }

  /** 修改群组/频道名称 (setChatTitle) */
  async setChatTitle(chatId: number, title: string): Promise<void> {
    await this.sendFn('setChatTitle', { 'chat_id': chatId, 'title': title });
  }

  /** 修改群组/频道描述 (setChatDescription) */
  async setChatDescription(chatId: number, description: string): Promise<void> {
    await this.sendFn('setChatDescription', { 'chat_id': chatId, 'description': description });
  }

  /** 设置会话聊天背景 (setChatBackground, tl:13272/8370/8350)。
   *  本地图片 → inputBackgroundLocal + backgroundTypeWallpaper (TDLib 无 inputBackgroundWallpaper/
   *  inputWallpaperFile 类型; 纯色填充走 setDefaultFillBackground); only_for_self=true 仅改自己视角。
   *  域4 #17: 壁纸从相册/文件 的 TDLib 侧支持 */
  async setChatBackground(chatId: number, filePath: string, isBlurred: boolean = false,
    isMoving: boolean = false, darkDim: number = 0): Promise<void> {
    const inputFile: Record<string, Object> = { '@type': 'inputFileLocal', 'path': filePath };
    const background: Record<string, Object> = { '@type': 'inputBackgroundLocal', 'background': inputFile };
    const bgType: Record<string, Object> = {
      '@type': 'backgroundTypeWallpaper',
      'is_blurred': isBlurred,
      'is_moving': isMoving,
    };
    await this.sendFn('setChatBackground', {
      'chat_id': chatId,
      'background': background,
      'type': bgType,
      'dark_theme_dimming': darkDim,
      'only_for_self': true,
    });
  }

  /** 设置会话聊天 emoji 主题 (setChatTheme, tl:13286; 仅私聊/密聊支持, tl:13285 批注)。
   *  themeName 传空串恢复默认主题 (theme 传 null — tl:13285 "pass null to return the default theme",
   *  JSON 序列化保留 null 字段, 见 TDLibClient.send 逐键拷贝);
   *  主题名即 emoji 字符, 取值见 updateEmojiChatThemes 列表 name 字段 (tl:8383 emojiChatTheme) */
  async setChatTheme(chatId: number, themeName: string): Promise<void> {
    const theme: Record<string, Object> | null =
      themeName.length === 0 ? null : { '@type': 'inputChatThemeEmoji', 'name': themeName };
    await this.sendFn('setChatTheme', { 'chat_id': chatId, 'theme': theme });
  }

  /**
   * 转让群/频道所有权 (transferChatOwnership, tl:13413; 仅群主, 不可转给 bot/已删除用户)。
   * password: 当前用户两步验证密码 (未开启 2FA 时传空串即可)。
   */
  async transferChatOwnership(chatId: number, userId: number, password: string): Promise<void> {
    await this.sendFn('transferChatOwnership', {
      'chat_id': chatId,
      'user_id': userId,
      'password': password,
    });
  }

  // ==================== 阶段 L2: 屏蔽用户 (tl:14291/14304) ====================

  /** 屏蔽/解除屏蔽用户或超级群。本地方法名 setMessageSenderBlocked 为历史遗留命名
   *  (td_api 无此方法, ISSUES_LOG 27-1), 实际发送官方 setMessageSenderBlockList (tl:14291)。
   *  blocked=true → blockListMain; false → null (解除, TDLib 语义 "pass null to unblock")。 */
  async setMessageSenderBlocked(senderId: number, isUser: boolean, blocked: boolean): Promise<void> {
    const sender: Record<string, Object> = isUser
      ? { '@type': 'messageSenderUser', 'user_id': senderId }
      : { '@type': 'messageSenderChat', 'chat_id': senderId };
    // 解除屏蔽传 null (TDLib 语义 block_list:BlockList 必填, null=解除)
    const blockList: Object | null = blocked
      ? ({ '@type': 'blockListMain' } as Record<string, Object>)
      : null;
    await this.sendFn('setMessageSenderBlockList', {
      'sender_id': sender,
      'block_list': blockList,
    });
  }

  /** 获取主屏蔽列表 (getBlockedMessageSenders, tl:14304; 返回 messageSenders: vector<MessageSender>) */
  async getBlockedMessageSenders(offset: number = 0, limit: number = 50): Promise<Record<string, Object>> {
    return await this.sendFn('getBlockedMessageSenders', {
      'block_list': { '@type': 'blockListMain' } as Record<string, Object>,
      'offset': offset,
      'limit': limit,
    });
  }

  /** 构造 chat_list 对象 (H1d 内部助手) */
  private chatListObj(archive: boolean, folderId: number): Record<string, Object> {
    if (folderId > 0) {
      return { '@type': 'chatListFolder', 'chat_folder_id': folderId };
    }
    return archive ? { '@type': 'chatListArchive' } : { '@type': 'chatListMain' };
  }

  /**
   * 预载聊天列表 (H1d schema 对齐, tl:11471)。
   * 1.8.66 的 getChats 只返回"已载入"的 chat_ids, 无 offset 参数;
   * 翻页必须先 loadChats 让 TDLib 从服务器拉取下一批, 再 getChats 取全量已载入列表。
   */
  async loadChats(limit: number = 50, archive: boolean = false, folderId: number = 0): Promise<void> {
    await this.sendFn('loadChats', { 'chat_list': this.chatListObj(archive, folderId), 'limit': limit });
  }

  /** 获取聊天列表 (TDLib: getChats 只返回 chat_ids, 需再逐个 getChat 取详情; 先调 loadChats 预载)。
   *  R54 C1: offsetChatId/offsetOrder 死参数已删 — 1.8.66 getChats 无 offset (tl:11476,
   *  翻页由 loadChats 承担), 原签名收下不发, 调用方已全部收敛到 ≤4 参 */
  async getChats(limit: number = 100, archive: boolean = false, folderId: number = 0): Promise<Record<string, Object>> {
    const params: Record<string, Object> = { 'chat_list': this.chatListObj(archive, folderId), 'limit': limit };
    return await this.sendFn('getChats', params);
  }

  /** 获取单个聊天详情 (chat.id 编码与 Android dialogId 完全一致)
   *  timeoutMs: H1 修复 — TDLib 冷会话/弱网下 getChat 可能挂起排队,
   *  默认 15s 偏短, 首屏打开链路调用方传 30000 (对齐 getChatHistory) */
  async getChat(chatId: number, timeoutMs: number = 15000): Promise<Record<string, Object>> {
    return await this.sendFn('getChat', { 'chat_id': chatId }, timeoutMs);
  }

  /** 获取密聊详情 (getSecretChat, tl:11392; fork 内封装在案 td_api.h:52491 +
   *  Requests.cpp:2614)。返回 secretChat 含 key_hash (36 字节指纹, tl:2794-2798:
   *  前 32 字节可转 hex, 后 20 字节为 emoji 索引 — R39 FIX-05 指纹展示数据源)。
   *  secretChatId 为 TDLib 正数密聊 id, 与 chat.id 差 ZERO_SECRET_CHAT_ID =
   *  -2000000000000 (DialogId.h:26/90-96) — 调用方以 chatId + 2000000000000 传入。
   *  JSON 模式下 key_hash 为 base64 字符串 (bytes 序列化语义), 调用方自行解码。 */
  async getSecretChat(secretChatId: number, timeoutMs: number = 15000): Promise<Record<string, Object>> {
    return await this.sendFn('getSecretChat', { 'secret_chat_id': secretChatId }, timeoutMs);
  }

  /** 创建私聊 (createPrivateChat, 从用户 id 拿 chat_id 用于打开会话)。
   *  R53 Y02b: 追加可选 timeoutMs (TGMediaInfoCard.openChat 原直发 send 传 5000 超时) */
  async createPrivateChat(userId: number, timeoutMs: number = 15000): Promise<Record<string, Object>> {
    return await this.sendFn('createPrivateChat', { 'user_id': userId, 'force': false }, timeoutMs);
  }

  /** 创建密聊 (createNewSecretChat, td_api.tl:13139; 返回 Chat 对象, 取 id 作 chat_id)。
   *  R39 FIX-02: R38 FIX-30 G1 密聊域前置缺口落地 — td 侧链路 Requests.cpp:4989 →
   *  UserManager.cpp:9830 create_new_secret_chat → SecretChatsManager::create_chat
   *  (每次新建独立加密请求), 成功后 force_create_dialog 并回 Chat (UserManager.cpp:9848-9854)。
   *  失败上抛 (错误对齐同文件 send 语义), 调用方 catch 兜底 */
  async createNewSecretChat(userId: number): Promise<number> {
    const res = await this.sendFn('createNewSecretChat', { 'user_id': userId });
    return Number(res['id'] ?? 0);
  }

  /** 新建文件夹 (H1d schema 对齐: createChatFolder, folder:chatFolder, tl:13157/3446/3428) */
  async createChatFolder(title: string): Promise<void> {
    const name: Record<string, Object> = {
      '@type': 'chatFolderName',
      'text': { '@type': 'formattedText', 'text': title, 'entities': [] } as Record<string, Object>,
    };
    const folder: Record<string, Object> = {
      '@type': 'chatFolder',
      'name': name,
      'pinned_chat_ids': [],
      'included_chat_ids': [],
      'excluded_chat_ids': [],
      'exclude_muted': false,
      'exclude_read': false,
      'exclude_archived': true,
      'include_contacts': true,
      'include_non_contacts': true,
      'include_bots': true,
      'include_groups': true,
      'include_channels': true,
    };
    await this.sendFn('createChatFolder', { 'folder': folder });
  }

  /** 重命名文件夹 (H1d: editChatFolder, 先 getChatFolder 取原配置只改 name, tl:13160/13154)
   *  域5 #20: 可选覆盖 include/exclude 规则 (includedIds/excludedIds 传非空数组时生效)
   *  域5 #19: options 覆盖完整 chatFolder 规则 (exclude_muted/exclude_read/exclude_archived/include_* 等) */
  async editChatFolder(folderId: number, title: string,
    includedIds: number[] = [], excludedIds: number[] = [],
    options?: Record<string, Object>): Promise<void> {
    const res = await this.sendFn('getChatFolder', { 'chat_folder_id': folderId });
    const folder = res as Record<string, Object>;
    folder['@type'] = 'chatFolder';
    folder['name'] = {
      '@type': 'chatFolderName',
      'text': { '@type': 'formattedText', 'text': title, 'entities': [] } as Record<string, Object>,
    } as Record<string, Object>;
    if (includedIds.length > 0) {
      folder['included_chat_ids'] = includedIds;
    }
    if (excludedIds.length > 0) {
      folder['excluded_chat_ids'] = excludedIds;
    }
    if (options !== undefined) {
      for (const k of Object.keys(options)) {
        folder[k] = options[k];
      }
    }
    await this.sendFn('editChatFolder', { 'chat_folder_id': folderId, 'folder': folder });
  }

  /** V184: 域6 #20 文件夹排序 (reorderChatFolders, tl:13165 — chat_folder_ids 全量顺序)
   *  传入新顺序的文件夹 id 数组 (旧 id 全部保留, 缺失视为删除) */
  async reorderChatFolders(chatFolderIds: number[]): Promise<void> {
    await this.sendFn('reorderChatFolders', { 'chat_folder_ids': chatFolderIds });
  }

  /** F10: 文件夹分享可分享会话预取 (getChatsForChatFolderInviteLink, tl:13184 / td_api.h:48726 → chats)。
   *  仅返回 pinned/included 会话 (分享白名单; 基本群创建链接时自动转超群), 空数组 = 无可分享会话。
   *  R53-067 起 TGLinkRouter.createFolderInviteLink 为 send 直调, 本轮收敛为 L3 门面收口。 */
  async getChatsForChatFolderInviteLink(chatFolderId: number): Promise<Record<string, Object>> {
    return await this.sendFn('getChatsForChatFolderInviteLink', { 'chat_folder_id': chatFolderId });
  }

  /** F10: 生成文件夹分享邀请链接 (createChatFolderInviteLink, tl:13190 / td_api.h:44024 →
   *  chatFolderInviteLink{invite_link, name, chat_ids} td_api.h:5839)。
   *  name 限 0-32 字符 (tl:13189); chat_ids 用 getChatsForChatFolderInviteLink 预取
   *  (仅 pinned/included 会话可入链, 空数组也可创建但无可分享会话无意义);
   *  超额/越权由 TDLib 抛错透传 (如链接数上限, premiumLimitTypeChatFolderInviteLinkCount
   *  td_api.h:25821), 提示文案由调用方决定。 */
  async createChatFolderInviteLink(chatFolderId: number, name: string,
    chatIds: number[]): Promise<Record<string, Object>> {
    return await this.sendFn('createChatFolderInviteLink',
      { 'chat_folder_id': chatFolderId, 'name': name, 'chat_ids': chatIds });
  }

  /** F10: 文件夹分享链接列表 (getChatFolderInviteLinks, tl:13193 / td_api.h:48022 →
   *  chatFolderInviteLinks{invite_links}, tl:3464; 链接 chatFolderInviteLink{tl:3461}:
   *  invite_link/name/chat_ids)。仅返回当前用户创建的链接, 每文件夹上限 3 条
   *  (premiumLimitTypeChatFolderInviteLinkCount, td_api.h:25821)。
   *  R55 fix-20 FolderManagerPanel 契约: 分享浮层先列已有链接 (复制/撤销), 无则新建,
   *  避免每点一次生成新链接超限报错。 */
  async getChatFolderInviteLinks(chatFolderId: number): Promise<Record<string, Object>> {
    return await this.sendFn('getChatFolderInviteLinks', { 'chat_folder_id': chatFolderId });
  }

  /** F10: 撤销文件夹分享链接 (deleteChatFolderInviteLink, tl:13205 / td_api.h:44837;
   *  入参 chat_folder_id + invite_link 字符串, 返回 ok)。撤销后链接立即失效;
   *  列表由 fix-20 面板重新 getChatFolderInviteLinks 拉取, 无需本地前置刷新。 */
  async deleteChatFolderInviteLink(chatFolderId: number, inviteLink: string): Promise<void> {
    await this.sendFn('deleteChatFolderInviteLink',
      { 'chat_folder_id': chatFolderId, 'invite_link': inviteLink });
  }

  // ==================== V190: SendAs 以其他身份发送 (域2b #37, 06-deep-features-plan.md) ====================
  /**
   * 获取会话可用的消息发送者 (getChatAvailableMessageSenders, tl:12048)。
   * 返回 chatMessageSenders[] { sender: messageSenderUser|messageSenderChat, needs_premium }
   * (超级群/频道多管理员场景; 空 = 不可切换, 发送者固定)。
   */
  async getChatAvailableMessageSenders(chatId: number): Promise<Record<string, Object>> {
    return await this.sendFn('getChatAvailableMessageSenders', { 'chat_id': chatId });
  }

  /**
   * 设置会话消息发送者 (setChatMessageSender, tl:12051) — 会话级持久化, 服务端同步。
   * 后续 sendMessage 自动生效 (发送链路零改动); 变化由 updateChatMessageSender 推送。
   * @param senderId 正=用户 / 负=频道 (messageSenderUser.user_id / messageSenderChat.chat_id)
   */
  async setChatMessageSender(chatId: number, senderId: number): Promise<void> {
    const sender: Record<string, Object> = senderId > 0
      ? { '@type': 'messageSenderUser', 'user_id': senderId }
      : { '@type': 'messageSenderChat', 'chat_id': senderId };
    await this.sendFn('setChatMessageSender', { 'chat_id': chatId, 'message_sender_id': sender });
  }

  /** 删除文件夹 (H1d: deleteChatFolder, leave_chat_ids 空=不退群, tl:13163) */
  async deleteChatFolder(folderId: number): Promise<void> {
    await this.sendFn('deleteChatFolder', { 'chat_folder_id': folderId, 'leave_chat_ids': [] });
  }

  /** 把会话加入/移出文件夹 (H1d schema 对齐: addChatToList, tl:13151)。folderId=0 表示主列表 (移出)。 */
  async addChatToList(chatId: number, folderId: number): Promise<void> {
    await this.sendFn('addChatToList', { 'chat_id': chatId, 'chat_list': this.chatListObj(false, folderId) });
  }

  /** H14: 入群申请列表 (getChatJoinRequests, tl:13973; 分页游标 offset_request 传上一页最后一条
   *  chatJoinRequest 对象, 首页传 null; invite_link/query 为空串即全部申请;
   *  注意: 方法名/参数为 tdesktop 内嵌 td fork 的 schema (官方独立 TDLib 同位置为
   *  getChatPendingJoinRequests 且无 invite_link/query 参数), 按本项目对接的 td 库为准) */
  async getChatJoinRequests(chatId: number, limit: number = 50,
    offsetRequest: Record<string, Object> | null = null,
    inviteLink: string = '', query: string = ''): Promise<Record<string, Object>> {
    const params: Record<string, Object | null> = {
      'chat_id': chatId,
      'invite_link': inviteLink,
      'query': query,
      'limit': limit,
    };
    if (offsetRequest !== null) {
      params['offset_request'] = offsetRequest;
    }
    return await this.sendFn('getChatJoinRequests', params);
  }

  /** H14: 审批入群申请 (processChatJoinRequest, tl:13976; user_id 为 int53 纯数字, approve=true 通过) */
  async processChatJoinRequest(chatId: number, userId: number, approve: boolean): Promise<void> {
    await this.sendFn('processChatJoinRequest', {
      'chat_id': chatId,
      'user_id': userId,
      'approve': approve,
    });
  }

  /** H14: 批量审批入群申请 (processChatJoinRequests, tl:13982; tdesktop td schema 按邀请链接批量:
   *  invite_link 传空串=全部待审批申请, 指定链接=仅该链接产生的申请; approve=true 全部通过)。
   *  鸿蒙端"全部通过"按钮二期接入, 此封装先行就位 */
  async processChatJoinRequests(chatId: number, inviteLink: string, approve: boolean): Promise<void> {
    await this.sendFn('processChatJoinRequests', {
      'chat_id': chatId,
      'invite_link': inviteLink,
      'approve': approve,
    });
  }

  /** R31 15-11/20-3: 设置会话可用反应 (setChatAvailableReactions, tl:13323-13326)。
   *  basic groups/supergroups/channels 均可用, 需 can_change_info 成员权限 (群主/管理员)。
   *  availableReactions 为 ChatAvailableReactions 对象 (tl:3517-3524):
   *   - { '@type': 'chatAvailableReactionsAll', 'max_reaction_count': N } — 全部反应可用 (N: 1-11)
   *   - { '@type': 'chatAvailableReactionsSome', 'reactions': ReactionType[], 'max_reaction_count': N } —
   *     仅指定反应可用 (reactions 为空列表 = 关闭反应; 显式指定的 emoji 反应必须处于激活状态,
   *     频道聊天可显式指定至频道助推等级的 custom emoji 反应)
   *  设置成功后 TDLib 推送 updateChatAvailableReactions (tl:10427), 会话级反应列表即时生效。 */
  async setChatAvailableReactions(chatId: number, availableReactions: Record<string, Object>): Promise<void> {
    await this.sendFn('setChatAvailableReactions', {
      'chat_id': chatId,
      'available_reactions': availableReactions,
    });
  }

  /** 设置会话草稿 (setChatDraftMessage, 空文本=清除草稿) */

  // ==================== 会话管理 (对应 toggleDialogIsPinned / markChatAsRead / 等) ====================

  /** 置顶/取消置顶会话 (TDLib 官方方法 toggleChatIsPinned) */
  async toggleChatPinned(chatId: number, pinned: boolean): Promise<void> {
    const chatList: Record<string, Object> = { '@type': 'chatListMain' };
    await this.sendFn('toggleChatIsPinned', {
      'chat_list': chatList,
      'chat_id': chatId,
      'is_pinned': pinned,
    });
  }

  /** 标记会话已读 (TDLib 无 markChatAsRead, 用 viewMessages 配合 last_message 实现) */
  async markChatAsRead(chatId: number): Promise<void> {
    // 获取会话最后一条消息 id, 再 viewMessages 标记已读
    const chat = await this.getChat(chatId);
    const lastMsg = chat['last_message'] as Record<string, Object> | undefined;
    const lastId: number = lastMsg ? (lastMsg['id'] as number) : 0;
    if (lastId > 0) {
      const ids: Object[] = [lastId as Object];
      // H1b schema 对齐 (tl:13029): source/force_read 必需, 显式已读 force_read=true
      await this.sendFn('viewMessages', {
        'chat_id': chatId,
        'message_ids': ids,
        'source': { '@type': 'messageSourceChatHistory' } as Record<string, Object>,
        'force_read': true,
      });
    }
  }

  /** 标记/取消标记未读 */
  async toggleChatUnread(chatId: number, unread: boolean): Promise<void> {
    await this.sendFn('toggleChatIsMarkedAsUnread', {
      'chat_id': chatId,
      'is_marked_as_unread': unread,
    });
  }

  /** 归档/取消归档会话 (H1d schema 对齐: addChatToList, tl:13151; setChatChatList 不存在) */
  async toggleChatArchived(chatId: number, archived: boolean): Promise<void> {
    const targetList: Record<string, Object> = archived ? { '@type': 'chatListArchive' } : { '@type': 'chatListMain' };
    await this.sendFn('addChatToList', {
      'chat_id': chatId,
      'chat_list': targetList,
    });
  }

  /** 删除会话 (leave+delete) */
  async deleteChat(chatId: number): Promise<void> {
    await this.sendFn('deleteChatHistory', {
      'chat_id': chatId,
      'remove_from_chat_list': true,
      'revoke': false,
    });
  }

  /** 退出群组/退订频道 (leaveChat, 保留会话历史, 可重新加入) */
  async leaveChat(chatId: number): Promise<void> {
    await this.sendFn('leaveChat', { 'chat_id': chatId });
  }

  /**
   * 设置会话草稿 (setChatDraftMessage, 空文本=清除草稿)。
   * FIX-49-1b (R20): 载荷补 reply_to 服务端通道 — 本地草稿回复引用 (ComposerDraftManager
   * getReply().targetId) 经 draftMessage.reply_to = inputMessageReplyToMessage{message_id}
   * 随草稿上传, 他端/重登可经 updateChatDraftMessage 取回 (Dialogs.ets 解析侧, tl:13883/8883);
   * replyToMessageId ≤0 或省略 → 不携带 reply_to 字段 (TDLib 空指针=无回复引用, 清除路径同)。
   */
  async setChatDraft(chatId: number, text: string, replyToMessageId?: number): Promise<void> {
    if (text.trim().length === 0) {
      // 清除草稿: setChatDraftMessage 传空文本 draftMessage (H1c: content:draftMessageContentText, tl:3403/3377)
      // 清草稿即清回复引用, 不携带 reply_to (draftMessage.reply_to 为 null, tl:8883)
      const emptyFormatted: Record<string, Object> = { '@type': 'formattedText', 'text': '', 'entities': [] };
      const emptyDraft: Record<string, Object> = {
        '@type': 'draftMessage',
        'content': { '@type': 'draftMessageContentText', 'text': emptyFormatted } as Record<string, Object>,
      };
      await this.sendFn('setChatDraftMessage', {
        'chat_id': chatId,
        'draft_message': emptyDraft,
      });
      return;
    }
    const formatted: Record<string, Object> = { '@type': 'formattedText', 'text': text, 'entities': [] };
    const draft: Record<string, Object> = {
      '@type': 'draftMessage',
      'content': { '@type': 'draftMessageContentText', 'text': formatted } as Record<string, Object>,
    };
    if (replyToMessageId !== undefined && replyToMessageId > 0) {
      // draftMessage 顶层 reply_to (tl:8875) → inputMessageReplyToMessage{message_id} (tl:13883);
      // 仅 message_id 必需 (quote/checklist_task_id/poll_option_id 缺省)
      draft['reply_to'] = {
        '@type': 'inputMessageReplyToMessage',
        'message_id': replyToMessageId,
      } as Record<string, Object>;
    }
    await this.sendFn('setChatDraftMessage', {
      'chat_id': chatId,
      'draft_message': draft,
    });
  }

  /** 设置会话通知 (mute_for=0 开启通知, >0 静音秒数) */
  async setChatMuteFor(chatId: number, muteForSeconds: number): Promise<void> {
    const settings: Record<string, Object> = {
      '@type': 'chatNotificationSettings',
      'mute_for': muteForSeconds,
      'use_default_mute_for': false,
      'show_preview': true,
      'use_default_show_preview': true,
      'disable_pinned_message_notifications': false,
      'use_default_disable_pinned_message_notifications': true,
      'disable_mention_notifications': false,
      'use_default_disable_mention_notifications': true,
      // R49 F40: sound_id 载荷类型按 td_api.tl:3336 实测为 int64 (数值型, 非字符串);
      // use_default_sound=true 时 TDLib 忽略 sound_id 值 (保持该类型聊天默认音), 0 仅占位
      'sound_id': 0,
      'use_default_sound': true,
    };
    await this.sendFn('setChatNotificationSettings', {
      'chat_id': chatId,
      'notification_settings': settings,
    });
  }

  /** 查看会话是否静音 (getChat → notification_settings.mute_for) */
  async isChatMuted(chatId: number): Promise<boolean> {
    const chat = await this.getChat(chatId);
    const ns = chat['notification_settings'] as Record<string, Object> | undefined;
    if (!ns) return false;
    const muteFor: number = (ns['mute_for'] as number) ?? 0;
    return muteFor > 0;
  }

  /** 读取会话级通知细项 (48-9/48-13: getChat 内嵌 notification_settings, tl:6666)。
   *  muteStories/disableMention/disablePinned 用于 InfoPanel 细项开关初始态 */
  async getChatNotificationDetails(chatId: number): Promise<ChatNotificationDetail> {
    const detail: ChatNotificationDetail = {
      muteFor: 0,
      muteStories: false,
      disableMention: false,
      disablePinned: false,
    };
    const chat = await this.getChat(chatId);
    const ns = chat['notification_settings'] as Record<string, Object> | undefined;
    if (!ns) return detail;
    detail.muteFor = (ns['mute_for'] as number) ?? 0;
    detail.muteStories = (ns['mute_stories'] as boolean) ?? false;
    detail.disableMention = (ns['disable_mention_notifications'] as boolean) ?? false;
    detail.disablePinned = (ns['disable_pinned_message_notifications'] as boolean) ?? false;
    return detail;
  }

  /** 写会话级通知细项 (48-9/48-13: setChatNotificationSettings, tl:59884)。
   *  - 单字段变更场景: 调用方传部分字段, 本函数先读现有值合并 (手动字段合并, ArkTS 禁解构)
   *    再整份 set —— 一次 RPC 完成, 避免多次 RPC (REG-N6 §6.6)。
   *  - 陷阱: use_default_* 与显式字段必须成对传 (use_default=false 时字段才生效);
   *    漏传 mute_stories/mention/pinned 任一 use_default=false 字段会把该项重置为默认值,
   *    故合并后 16 字段全量成对构造 (对齐 setChatMuteFor 的构造风格)。 */
  async setChatNotificationDetails(chatId: number, partial: ChatNotificationDetail): Promise<void> {
    const cur = await this.getChatNotificationDetails(chatId);
    // 手动字段合并 (ArkTS 禁解构): 未传字段沿用现有值, 防整份写把未动项重置
    const merged: ChatNotificationDetail = {
      muteFor: partial.muteFor ?? cur.muteFor,
      muteStories: partial.muteStories ?? cur.muteStories,
      disableMention: partial.disableMention ?? cur.disableMention,
      disablePinned: partial.disablePinned ?? cur.disablePinned,
    };
    const settings: Record<string, Object> = {
      '@type': 'chatNotificationSettings',
      'use_default_mute_for': false,
      'mute_for': merged.muteFor ?? 0,
      'use_default_sound': true,
      // R49 F40: sound_id 载荷类型按 td_api.tl:3336 实测为 int64 (数值型); use_default_sound=true
      // 时 TDLib 忽略其值 (保持该类型聊天默认音), 0 仅占位; story_sound_id 同型遗留另案登记
      'sound_id': 0,
      'use_default_show_preview': true,
      'show_preview': true,
      'use_default_mute_stories': false,
      'mute_stories': merged.muteStories ?? false,
      'use_default_story_sound': true,
      'story_sound_id': '0',
      'use_default_show_story_poster': true,
      'show_story_poster': true,
      'use_default_disable_pinned_message_notifications': false,
      'disable_pinned_message_notifications': merged.disablePinned ?? false,
      'use_default_disable_mention_notifications': false,
      'disable_mention_notifications': merged.disableMention ?? false,
    };
    await this.sendFn('setChatNotificationSettings', {
      'chat_id': chatId,
      'notification_settings': settings,
    });
  }

  // ==================== 群组/邀请 (对应 messages.createChat / messages.exportChatInvite) ====================

  /** 创建基本群 (createNewBasicGroupChat) */
  async createBasicGroup(userIds: number[], title: string): Promise<Record<string, Object>> {
    return await this.sendFn('createNewBasicGroupChat', {
      'user_ids': userIds,
      'title': title,
      'message_auto_delete_time': 0,
    });
  }

  /** 创建超级群/频道 (createNewSupergroupChat)。isChannel=true 创建频道。 */
  async createSupergroup(title: string, isChannel: boolean): Promise<Record<string, Object>> {
    return await this.sendFn('createNewSupergroupChat', {
      'title': title,
      'is_channel': isChannel,
      'description': '',
      'for_import': false,
      'message_auto_delete_time': 0,
    });
  }

  /** 创建邀请链接 (createChatInviteLink)。
   *  Y02a: 增加 expirationDate/memberLimit/createsJoinRequest 可选参 — 面板级全参创建
   *  (ChatInviteLinksPanel.submitCreate 收敛点; 审批链接 requires member_limit=0, 由调用方
   *  传值保证), 默认全 0/false 与旧行为一致, 单参调用方 (InfoPanelActions:170) 不受影响。 */
  async createChatInviteLink(chatId: number, name: string = '', expirationDate: number = 0,
    memberLimit: number = 0, createsJoinRequest: boolean = false): Promise<Record<string, Object>> {
    return await this.sendFn('createChatInviteLink', {
      'chat_id': chatId,
      'name': name,
      'expiration_date': expirationDate,
      'member_limit': memberLimit,
      'creates_join_request': createsJoinRequest,
    });
  }

  /** 撤销邀请链接 (revokeChatInviteLink) */
  async revokeChatInviteLink(chatId: number, inviteLink: string): Promise<void> {
    await this.sendFn('revokeChatInviteLink', { 'chat_id': chatId, 'invite_link': inviteLink });
  }

  /** 获取群组成员 (H1e schema 对齐: getChatMembers 已删除, 按类型分发 searchChatMembers, tl:13428)
   *  V31 (V31-1): query 非空 = 成员搜索 (服务端过滤; 超级群用 supergroupMembersFilterSearch, 基础群用 searchChatMembers query)
   *  任务D: 新增 offset 游标参数 (超级群 getSupergroupMembers 分页; 基础群 searchChatMembers 无 offset, 忽略) */
  async getChatMembers(chatId: number, limit: number = 100, query: string = '', offset: number = 0): Promise<Record<string, Object>> {
    const chat = await this.getChat(chatId);
    const type = chat['type'] as Record<string, Object> | undefined;
    const tType: string = type ? String(type['@type'] ?? '') : '';
    if (tType === 'chatTypeSupergroup') {
      let filter: Record<string, Object>;
      if (query.length > 0) {
        filter = { '@type': 'supergroupMembersFilterSearch', 'query': query };
      } else {
        filter = { '@type': 'supergroupMembersFilterRecent' };
      }
      return await this.sendFn('getSupergroupMembers', {
        'supergroup_id': type ? type['supergroup_id'] as number : 0,   // R28-K5
        'filter': filter,
        'offset': offset,
        'limit': limit,
      });
    }
    if (query.length > 0) {
      // 基础群成员搜索: searchChatMembers 服务端过滤 (无 offset, 搜索结果一次性)
      const filter: Record<string, Object> = { '@type': 'chatMembersFilterMembers' };
      return await this.sendFn('searchChatMembers', { 'chat_id': chatId, 'query': query, 'limit': limit, 'filter': filter });
    }
    // 基础群分页: searchChatMembers 无 offset 参数, 每次返回同一批 → 无限重复追加;
    // 改走 getBasicGroupFullInfo 完整成员列表 (basic_group_id 为正数), 按 offset/limit 切片
    const full = await this.sendFn('getBasicGroupFullInfo', { 'basic_group_id': type ? type['basic_group_id'] as number : 0 });   // R28-K5
    const members = (full['members'] as Record<string, Object>[]) ?? [];
    return { 'total_count': members.length, 'members': members.slice(offset, offset + limit) } as Record<string, Object>;
  }

  /** 获取群组成员 (管理员过滤器, H1e: 同 getChatMembers 分发) */
  async getChatAdministrators(chatId: number): Promise<Record<string, Object>> {
    const chat = await this.getChat(chatId);
    const type = chat['type'] as Record<string, Object> | undefined;
    const tType: string = type ? String(type['@type'] ?? '') : '';
    if (tType === 'chatTypeSupergroup') {
      const filter: Record<string, Object> = { '@type': 'supergroupMembersFilterAdministrators' };
      return await this.sendFn('getSupergroupMembers', {
        'supergroup_id': type ? type['supergroup_id'] as number : 0,   // R28-K5
        'filter': filter,
        'offset': 0,
        'limit': 100,
      });
    }
    const filter: Record<string, Object> = { '@type': 'chatMembersFilterAdministrators' };
    return await this.sendFn('searchChatMembers', { 'chat_id': chatId, 'query': '', 'limit': 100, 'filter': filter });
  }

  /** 添加成员 (私聊群: setChatMemberStatus 为 member; 超大群需要邀请链接) */
  async addChatMember(chatId: number, userId: number): Promise<void> {
    const sender: Record<string, Object> = { '@type': 'messageSenderUser', 'user_id': userId };
    const status: Record<string, Object> = { '@type': 'chatMemberStatusMember' };
    await this.sendFn('setChatMemberStatus', {
      'chat_id': chatId,
      'member_id': sender,
      'status': status,
    });
  }

  /** 移除成员 (setChatMemberStatus 为 left) */
  async removeChatMember(chatId: number, userId: number): Promise<void> {
    const sender: Record<string, Object> = { '@type': 'messageSenderUser', 'user_id': userId };
    const status: Record<string, Object> = { '@type': 'chatMemberStatusLeft' };
    await this.sendFn('setChatMemberStatus', {
      'chat_id': chatId,
      'member_id': sender,
      'status': status,
    });
  }

  /** H11: 封禁成员 (chatMemberStatusBanned{banned_until_date}, tl:2499; untilDate=0 永久) */
  async banChatMember(chatId: number, userId: number, untilDate: number = 0): Promise<void> {
    const sender: Record<string, Object> = { '@type': 'messageSenderUser', 'user_id': userId };
    const status: Record<string, Object> = { '@type': 'chatMemberStatusBanned', 'banned_until_date': untilDate };
    await this.sendFn('setChatMemberStatus', {
      'chat_id': chatId,
      'member_id': sender,
      'status': status,
    });
  }

  /** R18-3: 限制成员 (chatMemberStatusRestricted{is_member, restricted_until_date, permissions},
   *  td_api.h:6450; untilDate=0 永久; permissions 为嵌套 chatPermissions, td_api.h:6698)。
   *  解除限制 = setChatMemberStatus 为 chatMemberStatusMember */
  async restrictChatMember(chatId: number, userId: number, permissions: Record<string, Object>,
    untilDate: number = 0, isMember: boolean = true): Promise<void> {
    const sender: Record<string, Object> = { '@type': 'messageSenderUser', 'user_id': userId };
    const status: Record<string, Object> = {
      '@type': 'chatMemberStatusRestricted',
      'is_member': isMember,
      'restricted_until_date': untilDate,
      'permissions': { '@type': 'chatPermissions' } as Record<string, Object>,
    };
    // chatPermissions 全量 16 位 (td_api.h:6698): TDLib 实证缺省字段=禁止
    // (DialogParticipant.cpp:224-238 RestrictedRights 缺位=0, 与 setChatPermissions 整体覆盖同源),
    // 调用方未提供的位显式传 true 保持「未限制」语义, 否则会额外剥夺
    // can_change_info/can_invite_users/can_pin_messages/can_create_topics/can_edit_tag 5 项权限
    const keys: string[] = ['can_send_basic_messages', 'can_send_audios', 'can_send_documents', 'can_send_photos',
      'can_send_videos', 'can_send_video_notes', 'can_send_voice_notes', 'can_send_polls', 'can_send_other_messages',
      'can_add_link_previews', 'can_change_info', 'can_invite_users', 'can_pin_messages', 'can_create_topics',
      'can_react_to_messages', 'can_edit_tag'];
    const perms = status['permissions'] as Record<string, Object>;
    for (const k of keys) {
      const v = permissions[k];
      perms[k] = v !== undefined ? v : true; // 缺省位显式 true = 未限制
    }
    await this.sendFn('setChatMemberStatus', {
      'chat_id': chatId,
      'member_id': sender,
      'status': status,
    });
  }

  /** R18-3: 解除限制 (setChatMemberStatus 为 chatMemberStatusMember, td_api.h:6433; 成员恢复全部权限) */
  async unrestrictChatMember(chatId: number, userId: number): Promise<void> {
    const sender: Record<string, Object> = { '@type': 'messageSenderUser', 'user_id': userId };
    const status: Record<string, Object> = { '@type': 'chatMemberStatusMember' };
    await this.sendFn('setChatMemberStatus', {
      'chat_id': chatId,
      'member_id': sender,
      'status': status,
    });
  }

  /** H11: 慢速模式 (tl:13351, 参数 slow_mode_delay; 0=关闭) */
  async setChatSlowModeDelay(chatId: number, seconds: number): Promise<void> {
    await this.sendFn('setChatSlowModeDelay', { 'chat_id': chatId, 'slow_mode_delay': seconds });
  }

  // ==================== 阶段 F: 论坛话题 Forum Topic (tl:12467-12545) ====================

  /**
   * 获取论坛话题列表 (getForumTopics, tl:12510)。分页参数按 TDLib 语义传 0/空串取首页。
   * 返回原始 ForumTopics 对象, 解析见 mapper/Chat.tdForumTopicsToInfoList。
   * Y02a (R53-044 跨文件收口): 增加三游标可选参 — offsetDate/offsetMessageId/
   * offsetForumTopicId 翻页用 (ForumTopicsPanel.fetchTopicsPage 收敛点), 默认 0 取首页,
   * 既有两参调用方 (History.getForumTopics(chatId, 30)) 不受影响。
   */
  async getForumTopics(chatId: number, limit: number = 20, offsetDate: number = 0,
    offsetMessageId: number = 0, offsetForumTopicId: number = 0): Promise<Record<string, Object>> {
    return await this.sendFn('getForumTopics', {
      'chat_id': chatId,
      'query': '',
      'offset_date': offsetDate,
      'offset_message_id': offsetMessageId,
      'offset_forum_topic_id': offsetForumTopicId,
      'limit': limit,
    });
  }

  /** 创建论坛话题 (createForumTopic, tl:12474; customEmojiId<0 用默认色 0x6FB9F0, 否则用默认列表自定义 emoji)。返回 forum_topic_id。 */
  async createForumTopic(chatId: number, name: string, customEmojiId: number = -1): Promise<number> {
    let icon: Record<string, Object>;
    if (customEmojiId >= 0) {
      icon = { '@type': 'forumTopicIcon', 'color': 0x6FB9F0, 'custom_emoji_id': customEmojiId } as Record<string, Object>;
    } else {
      icon = { '@type': 'forumTopicIcon', 'color': 0x6FB9F0 } as Record<string, Object>;
    }
    const res = await this.sendFn('createForumTopic', {
      'chat_id': chatId,
      'name': name,
      'is_name_implicit': false,
      'icon': icon,
    });
    const id = res['forum_topic_id'] as number;
    return id !== undefined && id !== null ? id : 0;
  }

  /** 编辑论坛话题 (editForumTopic, tl:12483; 域3 #38; name 空=不改名, customEmojiId<0=不改图标, 0=移除自定义emoji) */
  async editForumTopic(chatId: number, topicId: number, name: string, customEmojiId: number = -1): Promise<void> {
    const editIcon = customEmojiId >= 0;
    const params: Record<string, Object> = {
      'chat_id': chatId,
      'forum_topic_id': topicId,
      'name': name,
      'edit_icon_custom_emoji': editIcon,
      'icon_custom_emoji_id': editIcon ? customEmojiId : 0,
    };
    await this.sendFn('editForumTopic', params);
  }

  /** 获取可用于话题图标的默认自定义 emoji 列表 (getForumTopicDefaultIcons, tl:12467; 返回 Stickers.stickers[]) */
  async getForumTopicDefaultIcons(): Promise<Record<string, Object>> {
    return await this.sendFn('getForumTopicDefaultIcons', {});
  }

  /** 关闭/重开论坛话题 (toggleForumTopicIsClosed, tl:12522; General 话题不可操作) */
  async toggleForumTopicIsClosed(chatId: number, topicId: number, isClosed: boolean): Promise<void> {
    await this.sendFn('toggleForumTopicIsClosed', {
      'chat_id': chatId,
      'forum_topic_id': topicId,
      'is_closed': isClosed,
    });
  }

  /** 删除论坛话题 (deleteForumTopic, tl:12545; General 话题不可删除) */
  async deleteForumTopic(chatId: number, topicId: number): Promise<void> {
    await this.sendFn('deleteForumTopic', { 'chat_id': chatId, 'forum_topic_id': topicId });
  }

  // ==================== 阶段 F2: 群统计 + Boost (tl:11389/15556/13716) ====================

  /** 超级群完整信息 (tl:11389; 内含 can_get_statistics 权限位, 统计入口前置判断) */
  async getSupergroupFullInfo(chatId: number): Promise<Record<string, Object>> {
    // chat.id 是负编码 (=-10^12-supergroup_id), 不能直接当 supergroup_id 传 (否则群统计必坏);
    // 与 getChatMembers 一致: 从 chat.type 取正的 supergroup_id
    const chat = await this.getChat(chatId);
    const type = chat['type'] as Record<string, Object> | undefined;
    const sgId: number = type ? (type['supergroup_id'] as number) : 0;
    return await this.sendFn('getSupergroupFullInfo', { 'supergroup_id': sgId });
  }

  /** 群/频道详细统计 (tl:15556; 需 supergroupFullInfo.can_get_statistics == true; is_dark 跟随当前主题) */
  async getChatStatistics(chatId: number): Promise<Record<string, Object>> {
    return await this.sendFn('getChatStatistics', { 'chat_id': chatId, 'is_dark': AppConfig.getInstance().darkMode });
  }

  /** 群/频道 Boost 状态 (tl:13716; 需管理员, 返回 ChatBoostStatus) */
  async getChatBoostStatus(chatId: number): Promise<Record<string, Object>> {
    return await this.sendFn('getChatBoostStatus', { 'chat_id': chatId });
  }

  /** 当前用户可用 Boost 槽位列表 (getAvailableChatBoostSlots, tl:13718 → chatBoostSlots,
   *  tl:6866; 槽位 chatBoostSlot{tl:6863}: slot_id/currently_boosted_chat_id/expiration_date/
   *  cooldown_until_date)。boostChat 前置: 先取未占用槽位 id 再提交。
   *  槽位 = Telegram Premium 每月可用 boost 次数, 非 Premium 用户 slots 为空数组。
   *  R55 fix-12 InfoPanel Boost 按钮契约: getChatBoostStatus → getAvailableChatBoostSlots
   *  → 用户选槽 → boostChat。 */
  async getAvailableChatBoostSlots(): Promise<Record<string, Object>> {
    return await this.sendFn('getAvailableChatBoostSlots', {});
  }

  /** Boost 会话 (boostChat, tl:13726 → 剩余 chatBoostSlots; 需 Premium 槽位)。
   *  官方参数为 slot_ids (int32 数组) 而非 count — 想 boost N 次即传 N 个未占用槽位 id;
   *  槽位已占用/冷却中 (cooldown_until_date) 由 TDLib 拒绝并抛错, 提示文案由调用方决定。
   *  R55 fix-12 InfoPanel 契约: 槽位来自 getAvailableChatBoostSlots (见上)。 */
  async boostChat(chatId: number, slotIds: number[]): Promise<Record<string, Object>> {
    return await this.sendFn('boostChat', { 'chat_id': chatId, 'slot_ids': slotIds });
  }

  /** H11: 最近动作日志 (tl:15051; filters 全 true = 全部事件)
   *  域3 #33-35: 扩展 query(管理员/关键词过滤) 与 eventFilters(类别子集), 向后兼容 */
  async getChatEventLog(chatId: number, limit: number = 50, fromEventId: string = '0',
    query: string = '', eventFilters?: Record<string, Object>): Promise<Record<string, Object>> {
    const filters: Record<string, Object> = eventFilters !== undefined ? eventFilters : {
      '@type': 'chatEventLogFilters', 'message_edits': true, 'message_deletions': true, 'message_pins': true,
      'member_joins': true, 'member_leaves': true, 'member_invites': true, 'member_promotions': true,
      'member_restrictions': true, 'member_tag_changes': true, 'info_changes': true, 'setting_changes': true,
      'invite_link_changes': true, 'video_chat_changes': true, 'forum_changes': true, 'subscription_extensions': true,
    };
    return await this.sendFn('getChatEventLog', {
      'chat_id': chatId,
      'query': query,
      'from_event_id': fromEventId,
      'limit': limit,
      'filters': filters,
      'user_ids': [],
    });
  }

  // ==================== 邀请链接管理 (H11, tdesktop 邀请链接面板) ====================

  /** 邀请链接列表 (td_api.tl:13942 / td_api.h:48159; isRevoked=true 查已撤销)。
   *  Y02a: creatorUserId 尾参可选 (0=所有创建者; JoinRequestsPanel.loadFilters 筛选
   *  当前管理员创建的链接用; H11 既有调用点参数顺序不变) */
  async getChatInviteLinks(chatId: number, isRevoked: boolean = false, offsetInviteLink: string = '',
    offsetDate: number = 0, limit: number = 50, creatorUserId: number = 0): Promise<Record<string, Object>> {
    return await this.sendFn('getChatInviteLinks', {
      'chat_id': chatId,
      'creator_user_id': creatorUserId,
      'is_revoked': isRevoked,
      'offset_date': offsetDate,
      'offset_invite_link': offsetInviteLink,
      'limit': limit,
    });
  }

  /** 邀请链接统计 (tl:13928 → ChatInviteLinkCounts) */
  async getChatInviteLinkCounts(chatId: number): Promise<Record<string, Object>> {
    return await this.sendFn('getChatInviteLinkCounts', { 'chat_id': chatId });
  }

  /** 经邀请链接加入的用户列表 (tl:13945 → ChatInviteLinkMembers{total_count, members[]}, 域3 #28;
   *  offsetMember 传空对象=从头, 分页用上一页最后一项) */
  async getChatInviteLinkMembers(chatId: number, inviteLink: string,
    offsetMember: Record<string, Object>, limit: number = 100,
    onlyWithExpiredSubscription: boolean = false): Promise<Record<string, Object>> {
    return await this.sendFn('getChatInviteLinkMembers', {
      'chat_id': chatId,
      'invite_link': inviteLink,
      'only_with_expired_subscription': onlyWithExpiredSubscription,
      'offset_member': offsetMember,
      'limit': limit,
    });
  }

  /** 编辑邀请链接 (tl:13914; expirationDate=0 不过期, memberLimit=0 不限) */
  async editChatInviteLink(chatId: number, inviteLink: string, name: string = '',
    expirationDate: number = 0, memberLimit: number = 0, createsJoinRequest: boolean = false): Promise<Record<string, Object>> {
    return await this.sendFn('editChatInviteLink', {
      'chat_id': chatId,
      'invite_link': inviteLink,
      'name': name,
      'expiration_date': expirationDate,
      'member_limit': memberLimit,
      'creates_join_request': createsJoinRequest,
    });
  }

  /** 替换主邀请链接 (tl:13888) */
  async replacePrimaryChatInviteLink(chatId: number): Promise<Record<string, Object>> {
    return await this.sendFn('replacePrimaryChatInviteLink', { 'chat_id': chatId });
  }

  /** 设置群组地点 (setChatLocation, tl:setChatLocation/chatLocation/location; 域3 #7) */
  async setChatLocation(chatId: number, latitude: number, longitude: number, address: string = ''): Promise<void> {
    const loc: Record<string, Object> = { '@type': 'location', 'latitude': latitude, 'longitude': longitude };
    const chatLoc: Record<string, Object> = { '@type': 'chatLocation', 'location': loc, 'address': address };
    await this.sendFn('setChatLocation', { 'chat_id': chatId, 'location': chatLoc });
  }

  /** 切换超级群历史可见性 (toggleSupergroupIsAllHistoryAvailable, tl:14989; 参数 supergroup_id/
   *  is_all_history_available, 按 td_api.h:63439-63440 核对; 需 can_change_info, 成功经
   *  updateSupergroupFullInfo 回灌, 无需本地前置刷新) */
  async toggleSupergroupIsAllHistoryAvailable(chatId: number, isAllHistoryAvailable: boolean): Promise<void> {
    // chat.id 是负编码 (=-10^12-supergroup_id), 不能直接当 supergroup_id 传;
    // 与 getSupergroupFullInfo 一致: 从 chat.type 取正的 supergroup_id
    const chat = await this.getChat(chatId);
    const type = chat['type'] as Record<string, Object> | undefined;
    const sgId: number = type ? (type['supergroup_id'] as number) : 0;
    await this.sendFn('toggleSupergroupIsAllHistoryAvailable', {
      'supergroup_id': sgId,
      'is_all_history_available': isAllHistoryAvailable,
    });
  }

  /** 切换频道消息签名/发送者显示 (R49-F30, toggleSupergroupSignMessages, td_api.tl:14979;
   *  双参 sign_messages + show_message_sender, 仅频道适用; 回显源 supergroup.sign_messages /
   *  show_message_sender, tl:2728)。与 setSupergroupUsername 同款: 经 chat.type 取正
   *  supergroup_id, 成功经 updateSupergroup/updateChat 回灌。 */
  async toggleSupergroupSignMessages(chatId: number, signMessages: boolean,
    showMessageSender: boolean): Promise<void> {
    const chat = await this.getChat(chatId);
    const type = chat['type'] as Record<string, Object> | undefined;
    const sgId: number = type ? (type['supergroup_id'] as number) : 0;
    await this.sendFn('toggleSupergroupSignMessages', {
      'supergroup_id': sgId,
      'sign_messages': signMessages,
      'show_message_sender': showMessageSender,
    });
  }

  /** 设置超群公开链接 (FIX-18-1, setSupergroupUsername, td_api.h:61785; 参数 supergroup_id/
   *  username, 需群主权限)。username 空串 = 转回私密群 (与 tdesktop 语义一致)。
   *  与 toggleSupergroupIsAllHistoryAvailable 同款: 经 chat.type 取正 supergroup_id,
   *  成功经 updateSupergroupFullInfo/updateChat 回灌。 */
  async setSupergroupUsername(chatId: number, username: string): Promise<void> {
    const chat = await this.getChat(chatId);
    const type = chat['type'] as Record<string, Object> | undefined;
    const sgId: number = type ? (type['supergroup_id'] as number) : 0;
    await this.sendFn('setSupergroupUsername', {
      'supergroup_id': sgId,
      'username': username,
    });
  }

  /** 频道「谁可发布」开关 (F29, toggleSupergroupJoinToSendMessages, td_api.h:63545; 参数
   *  supergroup_id/join_to_send_messages, 返回 ok, 需 can_change_info)。true=订阅者可发消息,
   *  false=仅管理员可发布。与 setSupergroupUsername 同款: 经 chat.type 取正 supergroup_id
   *  (chat.id 负编码), 成功经 updateSupergroup/updateChat 回灌, 无需本地前置刷新。
   *  仅频道适用 (群组侧 tdesktop 无此设置)。 */
  async toggleSupergroupJoinToSendMessages(chatId: number, joinToSend: boolean): Promise<void> {
    const chat = await this.getChat(chatId);
    const type = chat['type'] as Record<string, Object> | undefined;
    const sgId: number = type ? (type['supergroup_id'] as number) : 0;
    await this.sendFn('toggleSupergroupJoinToSendMessages', {
      'supergroup_id': sgId,
      'join_to_send_messages': joinToSend,
    });
  }

  /** 切换超级群论坛身份 (toggleSupergroupIsForum, td_api.tl:19337; 参数 supergroup_id/is_forum,
   *  需 can_change_info, 仅超级群非频道可用 — 频道不能转为论坛)。与 toggleSupergroupJoinToSendMessages
   *  同款: 经 chat.type 取正 supergroup_id (chat.id 负编码), 成功经 updateSupergroup/updateChat 回灌;
   *  开启后 supergroup.is_forum=true, 服务端自动创建 General 话题 (tl:824 forumTopic), 关闭后已存在
   *  话题保留但视图退回普通消息流 (tdesktop ToggleForumCallbackBox 同款语义)。 */
  async toggleSupergroupIsForum(chatId: number, isForum: boolean): Promise<void> {
    const chat = await this.getChat(chatId);
    const type = chat['type'] as Record<string, Object> | undefined;
    const sgId: number = type ? (type['supergroup_id'] as number) : 0;
    await this.sendFn('toggleSupergroupIsForum', {
      'supergroup_id': sgId,
      'is_forum': isForum,
    });
  }

  // ==================== R56 F-H4~H9: 群/频道管理开关补全 (高价值缺失落地) ====================

  /** R56 F-H4: 聊天禁止保存内容开关 (toggleChatHasProtectedContent, tl:13260; 参数
   *  chat_id/has_protected_content, 需 can_change_info, 群/频道通用 — 与
   *  toggleSupergroupIsForum 同款负编码反解范式不同的地方: 本方法直收 chat_id 无需反解)。
   *  开启后消息禁止转发/截图/保存, 接收端自动隐藏保存入口; 成功经 updateChat 回灌。 */
  async toggleChatHasProtectedContent(chatId: number, hasProtectedContent: boolean): Promise<void> {
    await this.sendFn('toggleChatHasProtectedContent', {
      'chat_id': chatId,
      'has_protected_content': hasProtectedContent,
    });
  }

  /** R56 F-H5: 需要申请加入开关 (toggleSupergroupJoinByRequest, tl:13261; 参数
   *  supergroup_id/join_by_request/guard_bot_user_id/apply_to_invite_links)。
   *  开启后新成员需经申请审批 (JoinRequestsPanel 已接审批流, 本方法补齐"启用申请制"开关);
   *  guardBotUserId=0 无防 spam 机器人; 经 chat.type 取正 supergroup_id。 */
  async toggleSupergroupJoinByRequest(chatId: number, joinByRequest: boolean,
    guardBotUserId: number = 0, applyToInviteLinks: boolean = false): Promise<void> {
    const chat = await this.getChat(chatId);
    const type = chat['type'] as Record<string, Object> | undefined;
    const sgId: number = type ? (type['supergroup_id'] as number) : 0;
    await this.sendFn('toggleSupergroupJoinByRequest', {
      'supergroup_id': sgId,
      'join_by_request': joinByRequest,
      'guard_bot_user_id': guardBotUserId,
      'apply_to_invite_links': applyToInviteLinks,
    });
  }

  /** R56 F-H8: 隐藏成员列表开关 (toggleSupergroupHasHiddenMembers, tl:13262; 参数
   *  supergroup_id/has_hidden_members)。开启后成员列表/成员数对非管理员隐藏 (大型/隐私群);
   *  经 chat.type 取正 supergroup_id, 成功经 updateSupergroup 回灌。 */
  async toggleSupergroupHasHiddenMembers(chatId: number, hasHiddenMembers: boolean): Promise<void> {
    const chat = await this.getChat(chatId);
    const type = chat['type'] as Record<string, Object> | undefined;
    const sgId: number = type ? (type['supergroup_id'] as number) : 0;
    await this.sendFn('toggleSupergroupHasHiddenMembers', {
      'supergroup_id': sgId,
      'has_hidden_members': hasHiddenMembers,
    });
  }

  /** R56 F-H7: 群贴纸包设置 (setSupergroupStickerSet, tl:13263; 参数 supergroup_id/
   *  sticker_set_id, 0=移除群贴纸包)。需群主权限; 经 chat.type 取正 supergroup_id,
   *  成功经 updateSupergroupFullInfo 回灌 (群贴纸展示侧已能显示)。
   *  注: 群组消息 TTL (setChatMessageAutoDeleteTime) 已有 TDLibService 直调封装
   *  (:4288), 未在本域类重复实现。 */
  async setSupergroupStickerSet(chatId: number, stickerSetId: number): Promise<void> {
    const chat = await this.getChat(chatId);
    const type = chat['type'] as Record<string, Object> | undefined;
    const sgId: number = type ? (type['supergroup_id'] as number) : 0;
    await this.sendFn('setSupergroupStickerSet', {
      'supergroup_id': sgId,
      'sticker_set_id': stickerSetId,
    });
  }

  /** R56 F-H7b: 群自定义表情贴纸包设置 (setSupergroupCustomEmojiStickerSet, tl:13264;
   *  参数 supergroup_id/custom_emoji_sticker_set_id, 0=移除)。经 chat.type 取正 supergroup_id。 */
  async setSupergroupCustomEmojiStickerSet(chatId: number, customEmojiStickerSetId: number): Promise<void> {
    const chat = await this.getChat(chatId);
    const type = chat['type'] as Record<string, Object> | undefined;
    const sgId: number = type ? (type['supergroup_id'] as number) : 0;
    await this.sendFn('setSupergroupCustomEmojiStickerSet', {
      'supergroup_id': sgId,
      'custom_emoji_sticker_set_id': customEmojiStickerSetId,
    });
  }

  /** R56 F-H9: 群主离群后的所有权转交人 (getChatOwnerAfterLeaving, tl:13265; 参数
   *  chat_id, 返回 User — 群主退出后自动接管的用户)。退出确认框应提示转交人, 防群解散/无主。 */
  async getChatOwnerAfterLeaving(chatId: number): Promise<Record<string, Object>> {
    return await this.sendFn('getChatOwnerAfterLeaving', { 'chat_id': chatId });
  }

  /** R56 F-H10: 聊天气泡强调色 (setChatAccentColor, tl:13266; 参数 chat_id/
   *  accent_color_id, 需 Premium; 0=默认)。配套 getChatAccentColor (tl:13267) 读当前色。 */
  async setChatAccentColor(chatId: number, accentColorId: number): Promise<void> {
    await this.sendFn('setChatAccentColor', { 'chat_id': chatId, 'accent_color_id': accentColorId });
  }

  /** R56 F-H3: 相似频道推荐 (getChatSimilarChats, tl:13268; 参数 chat_id, 返回
   *  chats 数组; 频道资料页"相似频道"入口)。openChatSimilarChat (tl:13269) 打开推荐项。 */
  async getChatSimilarChats(chatId: number): Promise<Record<string, Object>> {
    return await this.sendFn('getChatSimilarChats', { 'chat_id': chatId });
  }

  /** R56 F-H3b: 打开相似频道 (openChatSimilarChat, tl:13269; chat_id 为当前频道,
   *  opened_chat_id 为推荐项 id — 等价用户点击该推荐) */
  async openChatSimilarChat(chatId: number, openedChatId: number): Promise<void> {
    await this.sendFn('openChatSimilarChat', { 'chat_id': chatId, 'opened_chat_id': openedChatId });
  }

  /** 升级基础群为超级群 (upgradeBasicGroupChatToSupergroupChat, td_api.tl:12562; 参数 chat_id,
   *  返回升级后的新 Chat 对象)。基础群成员数达 200 上限或需管理员/历史可见度等高级特性时由群主触发;
   *  成功后服务端下发 updateBasicGroup{upgraded_to_supergroup_id} 与 updateChat(新 supergroup chat),
   *  旧 basic_group chat 失效 — 调用方据返回 Chat.id 切换会话 (tdesktop ReplaceChatById 同款)。 */
  async upgradeBasicGroupChatToSupergroupChat(chatId: number): Promise<Record<string, Object>> {
    return await this.sendFn('upgradeBasicGroupChatToSupergroupChat', { 'chat_id': chatId });
  }

  /** 超级群/频道基本信息 (getSupergroup, td_api.h:53148; 含 usernames{active_usernames,
   *  editable_username})。注意: chat (tl:3596) 与 supergroupFullInfo (tl:2774) 均不携带
   *  username 字段, 群当前公开链接必须经此对象读取 (FIX-18-1)。 */
  async getSupergroup(chatId: number): Promise<Record<string, Object>> {
    // 同 getSupergroupFullInfo: chat.id 负编码, 须从 chat.type 取正的 supergroup_id
    const chat = await this.getChat(chatId);
    const type = chat['type'] as Record<string, Object> | undefined;
    const sgId: number = type ? (type['supergroup_id'] as number) : 0;
    return await this.sendFn('getSupergroup', { 'supergroup_id': sgId });
  }

  // ==================== 加入群组/群权限 (批次D) ====================

  /** 加入公开群/频道 (joinChat, 需先 searchPublicChat 拿到 chat_id)。H6: 返回 ChatJoinResult (tl:2568/2571) */
  async joinChat(chatId: number): Promise<Record<string, Object>> {
    return await this.sendFn('joinChat', { 'chat_id': chatId });
  }

  /** 查询单个成员 (getChatMember) */
  async getChatMember(chatId: number, userId: number): Promise<Record<string, Object>> {
    const sender: Record<string, Object> = { '@type': 'messageSenderUser', 'user_id': userId };
    return await this.sendFn('getChatMember', { 'chat_id': chatId, 'member_id': sender });
  }

  /** V139: 获取Bot命令列表 (返回 {commands:[{command,description}]}, 无 getChatFullInfo 方法。
   *  按会话类型分发: 超级群/基础群 → fullInfo.bot_commands (多 bot 拍平, tl:11389/11383);
   *  私聊 → userFullInfo.bot_info.commands (tl:11377)。 */
  async getChatBotCommands(chatId: number): Promise<Record<string, Object>> {
    const cmds: Record<string, Object>[] = [];
    try {
      const chat = await this.sendFn('getChat', { 'chat_id': chatId });
      const type = chat['type'] as Record<string, Object> | undefined;
      const tType: string = type ? String(type['@type'] ?? '') : '';
      if (tType === 'chatTypeSupergroup') {
        const sgId: number = type ? (type['supergroup_id'] as number) : 0;
        const full = await this.sendFn('getSupergroupFullInfo', { 'supergroup_id': sgId });
        const botCmds = (full['bot_commands'] as Record<string, Object>[]) ?? [];
        for (const bc of botCmds) {
          const list = (bc['commands'] as Record<string, Object>[]) ?? [];
          for (const c of list) cmds.push(c);
        }
      } else if (tType === 'chatTypeBasicGroup') {
        const bgId: number = type ? (type['basic_group_id'] as number) : 0;
        const full = await this.sendFn('getBasicGroupFullInfo', { 'basic_group_id': bgId });
        const botCmds = (full['bot_commands'] as Record<string, Object>[]) ?? [];
        for (const bc of botCmds) {
          const list = (bc['commands'] as Record<string, Object>[]) ?? [];
          for (const c of list) cmds.push(c);
        }
      } else if (tType === 'chatTypePrivate') {
        const uid: number = type ? (type['user_id'] as number) : 0;
        const full = await this.sendFn('getUserFullInfo', { 'user_id': uid });
        const botInfo = full['bot_info'] as Record<string, Object> | undefined;
        const list: Record<string, Object>[] = botInfo ? ((botInfo['commands'] as Record<string, Object>[]) ?? []) : [];
        for (const c of list) cmds.push(c);
      }
    } catch (e) {
      // 非 bot 会话/权限不足 → 空命令列表 (调用方按空处理)
    }
    return { 'commands': cmds };
  }

  /** 设置群权限 (setChatPermissions)。
   *  注意: 缺省字段按 false 整体覆盖 (setChatPermissions → EditChatDefaultBannedRights),
   *  调用方必须提交全部 16 个 chatPermissions 字段, 否则未提交权限会被静默重置为禁止。 */
  async setChatPermissions(chatId: number, permissions: Record<string, Object>): Promise<void> {
    await this.sendFn('setChatPermissions', {
      'chat_id': chatId,
      'permissions': permissions,
    });
  }

  /** 读取群权限 (getChat → permissions) */
  async getChatPermissions(chatId: number): Promise<Record<string, Object>> {
    const chat = await this.getChat(chatId);
    const perms = chat['permissions'] as Record<string, Object> | undefined;
    return perms ?? {};
  }

  /** 清空聊天历史 (deleteChatHistory 但保留会话; R49 F54 A40-P2-1: revoke 参数化 —
   *  true=同时为对方删除 (PC 勾选「同时为对方/所有成员删除」), 默认 false=仅清我的消息) */
  async clearChatHistory(chatId: number, revoke: boolean = false): Promise<void> {
    await this.sendFn('deleteChatHistory', {
      'chat_id': chatId,
      'remove_from_chat_list': false,
      'revoke': revoke,
    });
  }

  /** 基础群完整信息 (getBasicGroupFullInfo, td_api.tl:11383 / td_api.h:47280;
   *  basic_group_id 取自 chat.type.chatTypeBasicGroup)。
   *  ChatEditPanel / InfoPanel 收敛点 (Y02a)。 */
  async getBasicGroupFullInfo(basicGroupId: number): Promise<Record<string, Object>> {
    return await this.sendFn('getBasicGroupFullInfo', { 'basic_group_id': basicGroupId });
  }

  /** 设置/解除频道讨论组关联 (setChatDiscussionGroup, td_api.tl:13343 / td_api.h:59689;
   *  discussionChatId=0 解除)。
   *  ChatEditPanel.unlinkDiscussion / DiscussionLinkPanel 收敛点 (Y02a)。 */
  async setChatDiscussionGroup(chatId: number, discussionChatId: number): Promise<void> {
    await this.sendFn('setChatDiscussionGroup', { 'chat_id': chatId, 'discussion_chat_id': discussionChatId });
  }

  /** 设置成员状态 (setChatMemberStatus, td_api.tl:13396 / td_api.h:59790;
   *  memberId 为 messageSenderUser/messageSenderChat,
   *  status 为 chatMemberStatus* 变体 — schema 敏感, 载荷由调用方按场景构造)。
   *  AdminRightsPanel (升管/降权) / InfoPanel.removeMember (超群踢人 banned 语义) 收敛点 (Y02a)。 */
  async setChatMemberStatus(chatId: number, memberId: Record<string, Object>,
    status: Record<string, Object>): Promise<void> {
    await this.sendFn('setChatMemberStatus', { 'chat_id': chatId, 'member_id': memberId, 'status': status });
  }

  /** 设置成员头衔 (setChatMemberTag, td_api.tl:13402 / td_api.h:59813;
   *  独立于 setChatMemberStatus, 空串清空头衔)。
   *  AdminRightsPanel 收敛点 (Y02a)。 */
  async setChatMemberTag(chatId: number, userId: number, tag: string): Promise<void> {
    await this.sendFn('setChatMemberTag', { 'chat_id': chatId, 'user_id': userId, 'tag': tag });
  }

  /** 举报会话头像 (reportChatPhoto, td_api.tl:15501 / td_api.h:56525; reason 为 reportReason* 变体)。
   *  InfoPanel.avatarCtxMenu 收敛点 (Y02a)。 */
  async reportChatPhoto(chatId: number, fileId: number, reason: Record<string, Object | null>,
    text: string = ''): Promise<void> {
    await this.sendFn('reportChatPhoto', { 'chat_id': chatId, 'file_id': fileId, 'reason': reason, 'text': text });
  }

  /** 切换会话按话题视图显示 (toggleChatViewAsTopics, td_api.tl:13317 / td_api.h:62961)。
   *  InfoPanel.toggleViewAsTopics 收敛点 (Y02a)。 */
  async toggleChatViewAsTopics(chatId: number, viewAsTopics: boolean): Promise<void> {
    await this.sendFn('toggleChatViewAsTopics', { 'chat_id': chatId, 'view_as_topics': viewAsTopics });
  }

  /** 举报超群消息为垃圾信息 (reportSupergroupSpam, td_api.tl:15030 / td_api.h:56686)。
   *  InfoPanel.submitReportMsgAction 收敛点 (Y02a)。 */
  async reportSupergroupSpam(supergroupId: number, messageIds: number[]): Promise<void> {
    await this.sendFn('reportSupergroupSpam', { 'supergroup_id': supergroupId, 'message_ids': messageIds });
  }

  /** 误报纠正 (reportSupergroupAntiSpamFalsePositive, td_api.tl:15035 / td_api.h:56664)。
   *  InfoPanel.submitReportMsgAction 收敛点 (Y02a)。 */
  async reportSupergroupAntiSpamFalsePositive(supergroupId: number, messageId: number): Promise<void> {
    await this.sendFn('reportSupergroupAntiSpamFalsePositive', { 'supergroup_id': supergroupId, 'message_id': messageId });
  }

  /** 删除已撤销邀请链接 (deleteRevokedChatInviteLink, td_api.tl:13959 / td_api.h:45360)。
   *  ChatInviteLinksPanel.deleteRevoked 收敛点 (Y02a)。 */
  async deleteRevokedChatInviteLink(chatId: number, inviteLink: string): Promise<void> {
    await this.sendFn('deleteRevokedChatInviteLink', { 'chat_id': chatId, 'invite_link': inviteLink });
  }

}

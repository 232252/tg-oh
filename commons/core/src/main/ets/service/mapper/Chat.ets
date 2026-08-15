// TDLib JSON 会话/用户映射 - 由 TDLibMappers.ets 拆出 (S10: RT-5 chat/user 映射区 :1497-1734)
// 迁移 tdChatToTGDialog 的 chat 类型分支 (Private/Secret/BasicGroup/Supergroup/Channel) 与用户映射辅助
// (tdUserToTGUser/isVerifiedOf)。
// str/num/obj/bool/arr/tdType/fileToLocalPath 自 mapper/content/TdAccess.ets 引入 (共享纯函数模块,
// R52: 删除本文件私有副本 — 原"自包含防回环"理由随 TDLibMappers.ets 删除而失效;
// fileToLocalPath 为 TdAccess 版 (F08-b: 含 is_downloading_completed 校验, 下载中/未开始的文件
// 返回空串, 由 UI 按 __tdPhotoFileId 走 AvatarLoader 主动下载回填);
// tdMessageToTGMessage/mediaTypeLabel 自 mapper/Media.ets 引入 (Media 不反向依赖本文件)。
import {
  TGDialog, TGUser, TGChat, ChatType, UserStatus, createDefaultDialog, createDefaultUser, createDefaultChat,
  ChatMessageSender, ForumTopicInfo, ChatStatsView, StatsValue, StatsSender, BoostStatusView, VideoAvatarInfo,
  TGFolderTab,
} from '../../model/Models';
import { rs } from '../../service/ResText';
import { tdMessageToTGMessage, mediaTypeLabel } from './Media';
import { str, num, bool, obj, arr, tdType, fileToLocalPath } from './content/TdAccess';

/** TDLib verification 状态 → isVerified (1.8.66 为 verification_status.is_verified, 旧版顶层 is_verified 兜底) */
function isVerifiedOf(v: Record<string, Object> | undefined): boolean {
  const vs = obj(v ? v['verification_status'] : undefined);
  if (vs) return bool(vs['is_verified']);
  return v ? bool(v['is_verified']) : false;
}

/**
 * TDLib chat → TGDialog
 * chat.id 编码与 Android dialogId 一致, 直接映射。
 * chat.type: chatTypePrivate{user_id} / chatTypeBasicGroup{basic_group_id} / chatTypeSupergroup{supergroup_id, is_channel}
 */
export function tdChatToTGDialog(chat: Record<string, Object>): TGDialog {
  const id = num(chat['id']);
  const type = obj(chat['type']);
  const typeName = type ? str(type['@type']) : '';
  const dlg = createDefaultDialog(id, str(chat['title']));
  let user: TGUser | undefined;
  let chatObj: TGChat | undefined;

  if (typeName === 'chatTypePrivate') {
    const uid = type ? num(type['user_id']) : 0;   // R28-K5
    dlg.chatType = ChatType.Private;
    dlg.isChannel = false;
    dlg.isGroup = false;
    user = createDefaultUser(uid);
    user.firstName = dlg.title;
    user.id = uid;
  } else if (typeName === 'chatTypeSecret') {
    dlg.chatType = ChatType.Secret;
    const uid = type ? num(type['user_id']) : 0;   // R28-K5
    user = createDefaultUser(uid);
    user.firstName = dlg.title;
    user.id = uid;
    // 密聊也构造 TGChat (群侧 UI 复用聊天信息面板); createDefaultChat 默认 Group, 必须覆盖为 Secret
    chatObj = createDefaultChat(id);
    chatObj.title = dlg.title;
    chatObj.type = ChatType.Secret;
  } else if (typeName === 'chatTypeBasicGroup') {
    dlg.chatType = ChatType.BasicGroup;
    dlg.isGroup = true;
    chatObj = createDefaultChat(id);
    chatObj.title = dlg.title;
    chatObj.type = ChatType.BasicGroup;
    chatObj.isGroup = true;
    // 成员数: chat 无 member_count 字段 (tl:3596), 由 updateBasicGroup/updateBasicGroupFullInfo/
    // updateSupergroupFullInfo 同步 (Dialogs.ets; 基础群实时增量走 updateBasicGroup, R49-F67)
  } else if (typeName === 'chatTypeSupergroup') {
    const isChannel = type ? bool(type['is_channel']) : false;   // R28-K5
    // 权威源: chatType/type (含 isChannel), 下方 isChannel/isBroadcast/isSupergroup/isGroup 均为
    // 派生兼容标志 (历史模型冗余, TGChat 五份/TGDialog 三份互导) — 新增消费方只读不写, 修改必须成对
    dlg.chatType = ChatType.Supergroup;
    dlg.isChannel = isChannel;
    dlg.isGroup = !isChannel;
    // 论坛超级群 (tl:3596 chat.view_as_topics; supergroup.is_forum 需另调 getSupergroup, chat 不携带)
    dlg.isForum = bool(chat['view_as_topics']);
    chatObj = createDefaultChat(id);
    chatObj.title = dlg.title;
    chatObj.isChannel = isChannel;
    chatObj.isBroadcast = isChannel;
    chatObj.isSupergroup = !isChannel;
    chatObj.isGroup = !isChannel;
    chatObj.type = ChatType.Supergroup;
  } else if (typeName === 'chatTypeChannel') {
    dlg.chatType = ChatType.Supergroup;
    dlg.isChannel = true;
    dlg.isGroup = false;
    chatObj = createDefaultChat(id);
    chatObj.title = dlg.title;
    chatObj.isChannel = true;
    chatObj.isBroadcast = true;
    chatObj.isSupergroup = false;
    chatObj.isGroup = false;
    chatObj.type = ChatType.Supergroup;
  }

  // 群侧权限/保护字段 (chat 顶层 + permissions, tl:3596/1094):
  // has_protected_content 禁转发保护 (真实字段, 生效);
  // can_pin_messages / can_delete_messages: 捆绑 TDLib 的 chat 对象无 my_chat_member_status
  // 字段 (td_api.tl:3596 已核实), 精确按成员状态判定需 getChatMember 异步拉取 (留待后续批次) —
  // 按"数据缺失不隐藏"约定置 true 保守放行 (恢复基线无条件显示, 仅保留 UI 层 Secret 特判),
  // 避免管理员/群主在严格群里看不到置顶/删除菜单的回归
  if (chatObj) {
    chatObj.hasProtectedContent = bool(chat['has_protected_content']);
    chatObj.canPinMessages = true;
    chatObj.canDeleteMessages = true;
  }

  // 头像 (已下载的本地路径 + TDLib file.id 供主动下载)
  const photo = obj(chat['photo']);
  if (photo) {
    const small = obj(photo['small']);
    if (small) {
      dlg.photoUrl = fileToLocalPath(small);
      const smallId = num(small['id']);
      if (smallId > 0) dlg.__tdPhotoFileId = smallId;
    }
    const big = obj(photo['big']);
    if (big) {
      const bigPath = fileToLocalPath(big);
      if (user) user.photoBigUrl = bigPath;
      if (chatObj) chatObj.photoBigUrl = bigPath;
    }
    if (user) user.photoUrl = dlg.photoUrl;
    if (chatObj) chatObj.photoUrl = dlg.photoUrl;
  }

  // 未读/置顶/标记
  dlg.unreadCount = num(chat['unread_count']);
  // 消息自动删除时间 (tl:3596 chat.message_auto_delete_time; chat 无 slow_mode_delay, 慢速延时由
  // supergroupFullInfo.slow_mode_delay (tl:2774) 经 updateSupergroupFullInfo 同步)
  if (chatObj) {
    chatObj.messageAutoDeleteTime = num(chat['message_auto_delete_time']);
  }
  dlg.unreadMentionsCount = num(chat['unread_mention_count']);
  dlg.unreadReactionsCount = num(chat['unread_reaction_count']);
  dlg.unreadReactions = dlg.unreadReactionsCount;
  // 待审批入群申请 (tl:3596 chat.pending_join_requests:chatJoinRequestsInfo.total_count, tl:2676; 旧版顶层字段兜底)
  const pjr = obj(chat['pending_join_requests']);
  dlg.pendingJoinRequests = pjr ? num(pjr['total_count']) : num(chat['pending_join_request_count']);
  // 置顶消息ID: chat 无 pinned_message_id 字段 (tl:3596), 由 updateMessageIsPinned (tl:10329)
  // 更新驱动 (Dialogs.ets:1749, HistoryPanel顶部横幅); 本文件仅初始映射不维护
  dlg.markAsUnread = bool(chat['is_marked_as_unread']);
  dlg.readInboxMaxId = num(chat['last_read_inbox_message_id']);
  dlg.readOutboxMaxId = num(chat['last_read_outbox_message_id']);
  const positions = arr(chat['positions']);
  for (const p of positions) {
    if (bool(p['is_pinned'])) {
      dlg.isPinned = true;
    }
    const cl = obj(p['list']);
    if (!cl) continue;
    const clType = str(cl['@type']);
    // 主列表位置 order (int64 字符串, 分页游标)
    if (clType === 'chatListMain' && dlg.tdOrder.length === 0) {
      dlg.tdOrder = str(p['order']);
    }
    // 文件夹归属 (chatListFolder{folder_id}, tl:11479; 一个会话最多属于一个文件夹)
    if (clType === 'chatListFolder' && dlg.folderId === 0) {
      dlg.folderId = num(cl['folder_id']);
    }
  }
  // 通知设置
  const notif = obj(chat['notification_settings']);
  if (notif) {
    const muteFor = num(notif['mute_for']);
    dlg.isMuted = muteFor > 0;
    // R23 FIX-30-3b: 静音剩余秒数入模型 (「取消静音」菜单剩余时长展示; 0=未静音)
    dlg.muteFor = muteFor;
    // R49 F92 (B06-02): @提及通知设置入模型 — 静音会话提及放行闸门 (会话级显式覆盖 > 域级默认)。
    // disable_mention_notifications 仅在 use_default=false 时生效 (TDLib 合并语义见
    // MessagesManager.cpp is_dialog_mention_notifications_disabled); 未映射缺省 域默认/允许。
    // bool() 直读 (字段缺失=undefined: 前者缺省 false/后者缺省 true, 与原 ?? 兜底语义一致)
    dlg.disableMentionNotifications = bool(notif['disable_mention_notifications']);
    const useDefaultMentionNotif = notif['use_default_disable_mention_notifications'];
    dlg.useDefaultDisableMentionNotifications = useDefaultMentionNotif === undefined ? true : bool(useDefaultMentionNotif);
  }

  // 首屏草稿 chat.draft_message{content:draftMessageContentText{text}} (tl:3403/3377)
  const draftMsg = obj(chat['draft_message']);
  if (draftMsg) {
    const dContent = obj(draftMsg['content']);
    if (dContent && str(dContent['@type']) === 'draftMessageContentText') {
      const dText = obj(dContent['text']);
      const dStr = dText ? str(dText['text']) : '';
      if (dStr.length > 0) {
        dlg.isDraft = true;
        dlg.draft = dStr;
      }
    }
  }

  // 最后一条消息
  const lm = obj(chat['last_message']);
  if (lm && str(lm['@type']) === 'message') {
    const tgMsg = tdMessageToTGMessage(lm, id);
    dlg.lastMessage = tgMsg.text !== '' ? tgMsg.text : (tgMsg.mediaCaption !== '' ? tgMsg.mediaCaption : '[' + mediaTypeLabel(tgMsg.mediaType) + ']');
    dlg.lastMessageDate = tgMsg.date;
    dlg.lastMessageFromId = tgMsg.fromId;
    dlg.lastMessageMediaType = tgMsg.mediaType;
    dlg.lastMessageIsOutgoing = tgMsg.isOutgoing;
    dlg.topMessageId = tgMsg.id;
    dlg.lastMessageIsRead = tgMsg.isOutgoing ? tgMsg.id <= dlg.readOutboxMaxId : tgMsg.id <= dlg.readInboxMaxId;
  }

  // 附加用户/群信息 (供 MessagesController 索引)
  // 受限会话提示 (1.8.66: chat.restriction_info.restriction_reason, tl:3596; 顶层字段已不存在)
  const restInfo = obj(chat['restriction_info']);
  const restReason = restInfo ? str(restInfo['restriction_reason']) : str(chat['restriction_reason']);
  if (restReason.length > 0) {
    if (user) user.restrictionReason = restReason;
    if (chatObj) chatObj.restrictionReason = restReason;
  }
  // SendAs 当前消息发送者 (tl:3596 chat.message_sender_id; 正=用户/负=会话, chat_id 原样保留负 dialog-id)
  const msId = obj(chat['message_sender_id']);
  if (msId) {
    if (msId['@type'] === 'messageSenderUser') {
      dlg.messageSenderId = num(msId['user_id']);
    } else if (msId['@type'] === 'messageSenderChat') {
      dlg.messageSenderId = num(msId['chat_id']);
    }
  }
  dlg.__tdUser = user;
  dlg.__tdChat = chatObj;
  return dlg;
}

/**
 * TDLib chatFolder 列表 → 文件夹标签模型 (契约 §4.3: TDLib 原始对象不进 UI 列表)。
 * 解析 id / 显示名 (chatFolderInfo.name 为 chatFolderName 结构: name.text.text,
 * 缺失/结构异常回落默认名) / 图标名 (chatFolderInfo.icon.name, 空=无图标,
 * 消费方 (FolderSideBar) 按 FOLDER_ICON_PRESETS 映射 emoji)。
 * 注意: 同输入每次新建数组 — 调用方 (Dialogs.getFolderTabs) 按 raw 引用缓存,
 * 保证 UI 引用短路语义不被破坏。
 */
export function tdFoldersToTabs(raw: Record<string, Object>[]): TGFolderTab[] {
  const out: TGFolderTab[] = [];
  for (const f of raw) {
    let name: string = rs('settings_folders', '文件夹');
    const nameObj = obj(f['name']);
    if (nameObj) {
      const text = obj(nameObj['text']);
      if (text) {
        const t = text['text'];
        if (t !== undefined && String(t).length > 0) name = String(t);
      }
    }
    let icon: string = '';
    const iconObj = obj(f['icon']);
    if (iconObj) {
      const n = iconObj['name'];
      if (n !== undefined) icon = String(n);
    }
    out.push({ id: num(f['id']), name: name, icon: icon });
  }
  return out;
}

/** TDLib user → TGUser (getMe/getUser/getContacts 用) */
export function tdUserToTGUser(user: Record<string, Object>): TGUser {
  const tg = createDefaultUser(num(user['id']));
  tg.id = num(user['id']);
  tg.firstName = str(user['first_name']);
  tg.lastName = str(user['last_name']);
  const usernames = obj(user['usernames']);
  // 主用户名 = active_usernames 首个 (tl:2349 官方定义"第一个必须作为主用户名展示",
  // 多用户名用户 editable_username 可能非主名); active 空时兜底 editable_username
  // (user 顶层 username 字段 1.8.66 不存在, tl:2385)
  let username = '';
  if (usernames) {
    const activeNames = usernames['active_usernames'] as Object[] | undefined;
    if (activeNames !== undefined && activeNames.length > 0) {
      username = str(activeNames[0]);
    }
    if (username === '') username = str(usernames['editable_username']);
  }
  tg.username = username;
  tg.phone = str(user['phone_number']);
  tg.isBot = tdType(user['type']) === 'userTypeBot';
  tg.isContact = bool(user['is_contact']);
  tg.isMutualContact = bool(user['is_mutual_contact']);
  tg.isPremium = bool(user['is_premium']);
  tg.isSupport = bool(user['is_support']);
  // 已验证状态 (user.verification_status.is_verified → 标题旁 ✓ 徽标)
  tg.isVerified = isVerifiedOf(user);
  tg.isDeleted = tdType(user['type']) === 'userTypeDeleted';
  // 受限用户提示 (1.8.66: user.restriction_info.restriction_reason, tl:2385; 顶层字段已不存在)
  const uRestInfo = obj(user['restriction_info']);
  tg.restrictionReason = uRestInfo ? str(uRestInfo['restriction_reason']) : str(user['restriction_reason']);
  // 头像: 提取本地路径 (已下载) + file id 由 MessagesController 触发下载
  const photo = obj(user['profile_photo']);
  if (photo) {
    const small = obj(photo['small']);
    if (small) tg.photoUrl = fileToLocalPath(small);
    const big = obj(photo['big']);
    if (big) tg.photoBigUrl = fileToLocalPath(big);
    // 视频头像标志 (tl:754 profilePhoto.has_animation)
    tg.hasVideoAvatar = bool(photo['has_animation']);
  }
  // 状态
  const status = obj(user['status']);
  if (status) {
    const st = str(status['@type']);
    if (st === 'userStatusOnline') {
      tg.status = UserStatus.Online;
      tg.isOnline = true;
    } else if (st === 'userStatusOffline') {
      tg.status = UserStatus.Offline;
      tg.lastSeen = num(status['was_online']);
    } else if (st === 'userStatusRecently') {
      tg.status = UserStatus.Recently;
    } else if (st === 'userStatusLastWeek') {
      tg.status = UserStatus.LastWeek;
    } else if (st === 'userStatusLastMonth') {
      tg.status = UserStatus.LastMonth;
    }
  }
  return tg;
}

// ==================== 以下 5 函数自 R16 拆分 (原 service/TDLibMappers.ets 门面收敛, 迁入会话/用户域) ====================

/** chatMessageSenders 响应 → ChatMessageSender[] (SendAs 可用发送者) */
export function tdSendersToView(res: Record<string, Object>): ChatMessageSender[] {
  const out: ChatMessageSender[] = [];
  const senders = arr(res['senders']);
  for (const s of senders) {
    const sender = obj(s['sender']);
    if (!sender) continue;
    const isChannel = sender['@type'] === 'messageSenderChat';
    // chat_id 为负 dialog-id, 原样保留 (Composer/TDLibService 按 正=用户/负=会话 分派)
    const id = isChannel ? num(sender['chat_id']) : num(sender['user_id']);
    // 显示名: 用户优先取 name (发起方可能带 custom 名), 兜底 sender_id (id 为负时取绝对值显示)
    const name = str(s['name']) !== '' ? str(s['name']) : (isChannel ? rs('scope_channel', '频道') + ' ' + String(-id) : rs('user', '用户') + ' ' + String(id));
    out.push({
      senderId: id,
      senderName: name,
      isChannel: isChannel,
      needsPremium: bool(s['needs_premium']),
    });
  }
  return out;
}

// ==================== 论坛话题解析 (tl:3926 forumTopic / forumTopicInfo) ====================

/**
 * 解析 getForumTopics 返回的 ForumTopics 对象 → ForumTopicInfo[]。
 * 仅取 info (forum_topic_id/name/is_general/is_closed/is_hidden) + unread_count;
 * order 排序由 TDLib 已按降序返回, 无需重排。
 */
export function tdForumTopicsToInfoList(res: Record<string, Object>): ForumTopicInfo[] {
  const topicsRaw = res['topics'] as Object[] | undefined;
  if (topicsRaw === undefined || !Array.isArray(topicsRaw)) return [];
  const topics = topicsRaw as Record<string, Object>[];
  const list: ForumTopicInfo[] = [];
  for (const t of topics) {
    const info = obj(t['info']);
    if (!info) continue;
    list.push({
      topicId: num(info['forum_topic_id']),
      name: str(info['name']),
      isGeneral: bool(info['is_general']),
      isClosed: bool(info['is_closed']),
      isHidden: bool(info['is_hidden']),
      unreadCount: num(t['unread_count']),
    });
  }
  return list;
}

// ==================== 群统计/Boost 解析 (tl:10106/13716) ====================

/** 解析 statisticalValue (tl:10037) → StatsValue */
function tdStatsValue(v: Object | undefined): StatsValue {
  const o = obj(v);
  if (!o) return { value: 0, previous: 0, growth: 0 };
  return {
    value: num(o['value']),
    previous: num(o['previous_value']),
    growth: num(o['growth_rate_percentage']),
  };
}

/**
 * 解析 getChatStatistics 返回的 chatStatisticsSupergroup (tl:10106) → ChatStatsView。
 * 仅取概览数值 + Top 发送者 (图表类 StatisticalGraph 暂不渲染)。
 */
export function tdChatStatisticsToView(res: Record<string, Object>): ChatStatsView {
  const senders = res['top_senders'] as Record<string, Object>[];
  const topSenders: StatsSender[] = [];
  if (senders) {
    for (const s of senders) {
      topSenders.push({
        userId: num(s['user_id']),
        sentCount: num(s['sent_message_count']),
        avgChars: num(s['average_character_count']),
      });
    }
  }
  return {
    memberCount: tdStatsValue(res['member_count']),
    messageCount: tdStatsValue(res['message_count']),
    viewerCount: tdStatsValue(res['viewer_count']),
    senderCount: tdStatsValue(res['sender_count']),
    topSenders: topSenders,
  };
}

/** 解析 getChatBoostStatus (tl:13716) → BoostStatusView */
export function tdBoostStatusToView(res: Record<string, Object>): BoostStatusView {
  return {
    level: num(res['level']),
    boostCount: num(res['boost_count']),
    currentLevelCount: num(res['current_level_boost_count']),
    nextLevelCount: num(res['next_level_boost_count']),
    premiumMemberCount: num(res['premium_member_count']),
    premiumMemberPercent: num(res['premium_member_percentage']),
  };
}

/** chatPhotos 响应 → 首个动画头像文件 (tl:1033/1030/1019; 优先 small_animation, 其次 animation; 皆空=null) */
export function tdChatPhotosToFirstAnimation(res: Record<string, Object>): VideoAvatarInfo | null {
  const photos = arr(res['photos']);
  if (photos.length === 0) return null;
  const photo = photos[0];
  const small = obj(photo['small_animation']);
  const target = small ? small : obj(photo['animation']);
  if (!target) return null;
  const file = obj(target['file']);
  if (!file) return null;
  const fileId = num(file['id']);
  if (fileId <= 0) return null;
  const info: VideoAvatarInfo = { fileId: fileId, length: num(target['length']) };
  return info;
}

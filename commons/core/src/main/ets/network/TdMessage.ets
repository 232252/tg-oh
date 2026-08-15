/**
 * TdMessage — 消息域操作 (R61 §4.3 从 TDLibService 拆出)
 * 纯 send 包装 (无跨域依赖); TDLibService 组合委托, 方法签名不变, 调用点零改动。
 */

/** TDLib 请求发送函数 (与 TDLibService.send 同签名) */
export type TdMessageSendFn = (method: string, params: Record<string, Object | null>, timeoutMs?: number) => Promise<Record<string, Object>>;

export class TdMessage {
  private sendFn: TdMessageSendFn;

  constructor(sendFn: TdMessageSendFn) {
    this.sendFn = sendFn;
  }

  /** 添加投票选项 (16-9b: addPollOption, tl:12729; 可用性先查 messagePoll.can_add_option)。 (R61 域拆分迁入) */
  async addPollOption(chatId: number, messageId: number, text: string): Promise<void> {
    await this.sendFn('addPollOption', {
      'chat_id': chatId,
      'message_id': messageId,
      'option': {
        '@type': 'inputPollOption',
        'text': { '@type': 'formattedText', 'text': text, 'entities': [] } as Record<string, Object>,
      } as Record<string, Object>,
    });
  }
  
  /** applyPremiumGiftCode (R61 域拆分迁入) */
  async applyPremiumGiftCode(code: string): Promise<void> {
    await this.sendFn('applyPremiumGiftCode', { 'code': code });
  }
  
  /** checkPremiumGiftCode (R61 域拆分迁入) */
  async checkPremiumGiftCode(code: string): Promise<Record<string, Object>> {
    return await this.sendFn('checkPremiumGiftCode', { 'code': code });
  }
  
  /** 校验快捷回复名 (checkQuickReplyShortcutName, tl:12405; 返回 ok, 名称非法/重名由 (R61 域拆分迁入) */
  async checkQuickReplyShortcutName(name: string): Promise<void> {
    await this.sendFn('checkQuickReplyShortcutName', { 'name': name });
  }
  
  /** deleteAccount (R61 域拆分迁入) */
  async deleteAccount(reason: string, password: string): Promise<void> {
    await this.sendFn('deleteAccount', { 'reason': reason, 'password': password });
  }
  
  // ==================== 用户信息 (登录成功后) ====================
  
  /** 断开业务机器人 (deleteBusinessConnectedBot, td_api.tl:14708; 入参 bot_user_id, 返回 ok)。 (R61 域拆分迁入) */
  async deleteBusinessConnectedBot(botUserId: number): Promise<void> {
    await this.sendFn('deleteBusinessConnectedBot', { 'bot_user_id': botUserId });
  }
  
  // ---- R54 F03: Business 设置 UI B (工作时间/商业位置/离线消息/连接 Bot) 读取侧 ----
  
  /** 删除默认壁纸, 恢复系统默认 (deleteDefaultBackground, tl:15349) (R61 域拆分迁入) */
  async deleteDefaultBackground(forDarkTheme: boolean = false): Promise<Record<string, Object>> {
    return await this.sendFn('deleteDefaultBackground', { 'for_dark_theme': forDarkTheme });
  }
  
  /** R53 Y02b: 删除指定发送者的反应 (deleteMessageReactionsFromSender, td_api.h:45204, (R61 域拆分迁入) */
  async deleteMessageReactionsFromSender(chatId: number, messageId: number, senderUserId: number): Promise<void> {
    const senderId: Record<string, Object> = senderUserId < 0
      ? { '@type': 'messageSenderChat', 'chat_id': senderUserId }
      : { '@type': 'messageSenderUser', 'user_id': senderUserId };
    await this.sendFn('deleteMessageReactionsFromSender', {
      'chat_id': chatId,
      'message_id': messageId,
      'sender_id': senderId,
    });
  }
  
  /** 删除消息 (deleteMessages) (R61 域拆分迁入) */
  async deleteMessages(chatId: number, messageIds: number[], revoke: boolean = true): Promise<void> {
    await this.sendFn('deleteMessages', {
      'chat_id': chatId,
      'message_ids': messageIds,
      'revoke': revoke,
    });
  }
  
  /** 删除投票选项 (16-9b: deletePollOption, tl:12735; option_id 为 pollOption.id 字符串, (R61 域拆分迁入) */
  async deletePollOption(chatId: number, messageId: number, optionId: string): Promise<void> {
    await this.sendFn('deletePollOption', {
      'chat_id': chatId,
      'message_id': messageId,
      'option_id': optionId,
    });
  }
  
  /** 删除单个快捷回复 (deleteQuickReplyShortcut, tl:12414; 入参 shortcut_id, 返回 ok)。 (R61 域拆分迁入) */
  async deleteQuickReplyShortcut(shortcutId: number): Promise<void> {
    await this.sendFn('deleteQuickReplyShortcut', { 'shortcut_id': shortcutId });
  }
  
  /** 删除快捷回复内消息 (deleteQuickReplyShortcutMessages, tl:12426; shortcut_id + (R61 域拆分迁入) */
  async deleteQuickReplyShortcutMessages(shortcutId: number, messageIds: number[]): Promise<void> {
    if (messageIds.length === 0) return;
    await this.sendFn('deleteQuickReplyShortcutMessages', {
      'shortcut_id': shortcutId,
      'message_ids': messageIds,
    });
  }
  
  /** 清空子区历史 (deleteSavedMessagesTopicHistory tl:11657; 仅 saved_messages_topic_id 参数, 返回 ok) (R61 域拆分迁入) */
  async deleteSavedMessagesTopicHistory(topicId: number): Promise<void> {
    await this.sendFn('deleteSavedMessagesTopicHistory', { 'saved_messages_topic_id': topicId });
  }
  
  /** H14: 删除定时消息 (deleteMessages revoke:true, tl:12140) (R61 域拆分迁入) */
  async deleteScheduledMessages(chatId: number, messageIds: number[]): Promise<void> {
    await this.sendFn('deleteMessages', { 'chat_id': chatId, 'message_ids': messageIds, 'revoke': true });
  }
  /** V167: 委托 TDLibChatOps 域类 (network/TDLibChatOps.ets) — H14: 入群申请列表 (getChatJoinRequests, tl:13973; 分页游标 offset_request 传上一页最后一条 */

  /** 删除已发布故事 (deleteStory, td_api.tl:13553 → ok; R34 FIX-S5 新增封装)。 (R61 域拆分迁入) */
  async deleteStory(storyPosterChatId: number, storyId: number): Promise<void> {
    await this.sendFn('deleteStory', {
      'story_poster_chat_id': storyPosterChatId,
      'story_id': storyId,
    });
  }
  
  /** 修改计划消息发送时间 (editMessageSchedulingState, tl:12248) (R61 域拆分迁入) */
  async editMessageSchedulingState(chatId: number, messageId: number, sendDate: number): Promise<void> {
    const state: Record<string, Object> = { '@type': 'messageSchedulingStateSendAtDate', 'send_date': sendDate, 'repeat_period': 0 };
    await this.sendFn('editMessageSchedulingState', { 'chat_id': chatId, 'message_id': messageId, 'scheduling_state': state });
  }
  
  // ==================== 资料编辑 (对应 account.updateProfile / updateUsername) ====================
  
  /** 读取已连接的业务机器人 (getBusinessConnectedBot, td_api.tl:14699 / (R61 域拆分迁入) */
  async getBusinessConnectedBot(): Promise<Record<string, Object>> {
    return await this.sendFn('getBusinessConnectedBot', {});
  }
  
  /** R56 F-H2: 按日期定位消息 (getChatMessageByDate, td_api.tl:11824 / td_api.h:48257)。 (R61 域拆分迁入) */
  async getChatMessageByDate(chatId: number, date: number): Promise<Record<string, Object> | null> {
    const res = await this.sendFn('getChatMessageByDate', { 'chat_id': chatId, 'date': date });
    return res !== null ? res : null;
  }
  
  /** V143: 获取话题消息历史 (getMessageThreadHistory, tl:11699; 无 getChatMessageThreadHistory 方法)。 (R61 域拆分迁入) */
  async getChatMessageThreadHistory(chatId: number, messageThreadId: number, limit: number = 50, fromMessageId: number = 0, offset: number = 0): Promise<Record<string, Object>> {
    return await this.sendFn('getMessageThreadHistory', {
      'chat_id': chatId,
      'message_id': messageThreadId,
      'from_message_id': fromMessageId,
      'offset': offset,
      'limit': limit,
    });
  }
  
  /** getChatPinnedMessage (R61 域拆分迁入) */
  async getChatPinnedMessage(chatId: number): Promise<Record<string, Object>> {
    return await this.sendFn('getChatPinnedMessage', { 'chat_id': chatId });
  }
  
  /** getChatScheduledMessages (R61 域拆分迁入) */
  async getChatScheduledMessages(chatId: number): Promise<Record<string, Object>> {
    return await this.sendFn('getChatScheduledMessages', { 'chat_id': chatId });
  }
  
  /** 读取默认消息自动删除时间 (getDefaultMessageAutoDeleteTime, tl:15478; (R61 域拆分迁入) */
  async getDefaultAutoDeleteTime(): Promise<number> {
    const result = await this.sendFn('getDefaultMessageAutoDeleteTime', {});
    const time = result['time'] as number;
    return (time !== undefined && time !== null) ? time : 0;
  }
  
  /** R53 Y02b: 拉取 emoji 反应动画贴纸 (getEmojiReaction, td_api.h:49376 → emojiReaction (R61 域拆分迁入) */
  async getEmojiReaction(emoji: string): Promise<Record<string, Object>> {
    return await this.sendFn('getEmojiReaction', { 'emoji': emoji });
  }
  
  /** getInlineBotResults (R61 域拆分迁入) */
  async getInlineBotResults(botUserId: number, chatId: number, query: string, offset: string = ''): Promise<Record<string, Object>> {
    return await this.sendFn('getInlineQueryResults', {
      'bot_user_id': botUserId,
      'chat_id': chatId,
      'query': query,
      'offset': offset,
    });
  }
  
  /** getMessage (R61 域拆分迁入) */
  async getMessage(chatId: number, messageId: number): Promise<Record<string, Object>> {
    return await this.sendFn('getMessage', { 'chat_id': chatId, 'message_id': messageId });
  }
  
  /** 获取消息某 reaction 的反应者列表 (H1e schema 对齐: getMessageAddedReactions, tl:12658)。 (R61 域拆分迁入) */
  async getMessageAddedReactions(chatId: number, messageId: number, emoji: string, offset: string = '', limit: number = 50,
                                 customEmojiId: string = ''): Promise<Record<string, Object>> {
    const reactionType: Record<string, Object> = customEmojiId !== ''
      ? { '@type': 'reactionTypeCustomEmoji', 'custom_emoji_id': customEmojiId }
      : { '@type': 'reactionTypeEmoji', 'emoji': emoji };
    return await this.sendFn('getMessageAddedReactions', {
      'chat_id': chatId,
      'message_id': messageId,
      'reaction_type': reactionType,
      'offset': offset,
      'limit': limit,
    });
  }
  
  /** V141: 获取消息可用的表情反应列表 (getMessageAvailableReactions, 返回 availableReactions{reactions[]}) (R61 域拆分迁入) */
  async getMessageAvailableReactions(chatId: number, messageId: number, rowSize: number = 8): Promise<Record<string, Object>> {
    return await this.sendFn('getMessageAvailableReactions', {
      'chat_id': chatId,
      'message_id': messageId,
      'row_size': rowSize,
    });
  }
  /** V167: 委托 TDLibChatOps 域类 (network/TDLibChatOps.ets) — R31 15-11/20-3: 设置会话可用反应 (setChatAvailableReactions, tl:13323-13326)。 */

  /** 生成消息链接 (getMessageLink, 仅公开会话可用)。返回链接字符串, 失败抛错。 (R61 域拆分迁入) */
  async getMessageLink(chatId: number, messageId: number): Promise<string> {
    const res = await this.sendFn('getMessageLink', {
      'chat_id': chatId,
      'message_id': messageId,
      'for_album': false,
      'in_message_thread': false,
      'media_timestamp': 0,
    });
    const link = res['link'] as string;
    return link ?? '';
  }
  
  /** R53 Y02b: 消息属性预检 (getMessageProperties, tl:11433 离线方法)。 (R61 域拆分迁入) */
  async getMessageProperties(chatId: number, messageId: number): Promise<Record<string, Object>> {
    return await this.sendFn('getMessageProperties', { 'chat_id': chatId, 'message_id': messageId });
  }
  /** V167: 委托 TDLibChatOps 域类 (network/TDLibChatOps.ets) — 新建文件夹 (H1d schema 对齐: createChatFolder, folder:chatFolder, tl:13157/3446/3428) */

  /** R53 Y02b: 私聊已读时间 (getMessageReadDate, tl:11447 → MessageReadDate 多态 tl:2842-2854: (R61 域拆分迁入) */
  async getMessageReadDate(chatId: number, messageId: number): Promise<Record<string, Object>> {
    return await this.sendFn('getMessageReadDate', { 'chat_id': chatId, 'message_id': messageId });
  }
  /** V167: 委托 TDLibChatOps 域类 (network/TDLibChatOps.ets) — 重命名文件夹 (H1d: editChatFolder, 先 getChatFolder 取原配置只改 name, tl:13160/13154) */

  /** V135: 获取消息已读者列表 (getMessageViewers, tl:11452; 无 getMessageReaders 方法)。 (R61 域拆分迁入) */
  async getMessageReaders(chatId: number, messageId: number): Promise<Record<string, Object>> {
    return await this.sendFn('getMessageViewers', { 'chat_id': chatId, 'message_id': messageId });
  }
  
  /** 查询投票选项属性 (16-9b: getPollOptionProperties, tl:11439, 离线方法)。 (R61 域拆分迁入) */
  async getPollOptionProperties(chatId: number, messageId: number, optionId: string): Promise<Record<string, Object>> {
    return await this.sendFn('getPollOptionProperties', {
      'chat_id': chatId,
      'message_id': messageId,
      'poll_option_id': optionId,
    });
  }
  
  /** R53 Y02b: 拉投票统计 (getPollVoteStatistics, td_api.h:51670-51689 → vote_graph; (R61 域拆分迁入) */
  async getPollVoteStatistics(chatId: number, messageId: number, isDark: boolean): Promise<Record<string, Object>> {
    return await this.sendFn('getPollVoteStatistics', {
      'chat_id': chatId,
      'message_id': messageId,
      'is_dark': isDark,
    });
  }
  
  /** 获取投票某选项的投票者 (阶段B.7: getPollVoters) (R61 域拆分迁入) */
  async getPollVoters(chatId: number, messageId: number, optionId: number, offset: number = 0, limit: number = 50): Promise<Record<string, Object>> {
    return await this.sendFn('getPollVoters', {
      'chat_id': chatId,
      'message_id': messageId,
      'option_id': optionId,
      'offset': offset,
      'limit': limit,
    });
  }
  
  /** 子区消息历史 (getSavedMessagesTopicHistory tl:11649; 与 getChatHistory 是两套方法, (R61 域拆分迁入) */
  async getSavedMessagesTopicHistory(topicId: number, limit: number = 50,
    fromMessageId: number = 0, offset: number = 0): Promise<Record<string, Object>> {
    return await this.sendFn('getSavedMessagesTopicHistory', {
      'saved_messages_topic_id': topicId,
      'from_message_id': fromMessageId,
      'offset': offset,
      'limit': limit,
    });
  }
  
  /** 分页加载收藏夹子区列表 (loadSavedMessagesTopics tl:11641; 仅 limit 参数, 返回 ok, (R61 域拆分迁入) */
  async loadSavedMessagesTopics(limit: number = 100): Promise<void> {
    await this.sendFn('loadSavedMessagesTopics', { 'limit': limit });
  }
  
  /** 上报消息内容已打开 (openMessageContent tl:13035): 服务端据此落已听/已看状态 (R61 域拆分迁入) */
  async openMessageContent(chatId: number, messageId: number): Promise<void> {
    await this.sendFn('openMessageContent', {
      'chat_id': chatId,
      'message_id': messageId,
    });
  }
  
  // ==================== 搜索 (对应 contacts.search / messages.searchGlobal) ====================
  
  /** 上报故事已打开/已读 (openStory, td_api.h:54694 → ok) —— 即已读上报语义: (R61 域拆分迁入) */
  async openStory(storyPosterChatId: number, storyId: number): Promise<void> {
    await this.sendFn('openStory', {
      'story_poster_chat_id': storyPosterChatId,
      'story_id': storyId,
    });
  }
  
  /** 置顶消息 (pinChatMessage; 14-2: onlyForSelf=true = 仅本端置顶, 不展示给其他成员 — (R61 域拆分迁入) */
  async pinMessage(chatId: number, messageId: number, disableNotification: boolean = false,
    onlyForSelf: boolean = false): Promise<void> {
    await this.sendFn('pinChatMessage', {
      'chat_id': chatId,
      'message_id': messageId,
      'disable_notification': disableNotification,
      'only_for_self': onlyForSelf,
    });
  }
  
  /** 清除会话全部未读投票 (16-7 未读投票闭环"打开会话清零"侧; td_api.h:55143 (R61 域拆分迁入) */
  async readAllChatPollVotes(chatId: number): Promise<void> {
    await this.sendFn('readAllChatPollVotes', { 'chat_id': chatId });
  }
  
  /** 清除会话全部未读反应 (readAllChatReactions, td_api.h:55164-55181; 仅 chat_id 参数, 返回 ok)。 (R61 域拆分迁入) */
  async readAllChatReactions(chatId: number): Promise<void> {
    await this.sendFn('readAllChatReactions', { 'chat_id': chatId });
  }
  
  /** 把已有消息保存为快捷回复 (readdQuickReplyShortcutMessages, tl:12455 → (R61 域拆分迁入) */
  async readdQuickReplyShortcutMessages(shortcutName: string, messageIds: number[]): Promise<Record<string, Object>> {
    return await this.sendFn('readdQuickReplyShortcutMessages', {
      'shortcut_name': shortcutName,
      'message_ids': messageIds,
    });
  }
  
  /** 快捷回复排序 (reorderQuickReplyShortcuts, tl:12417; shortcut_ids 为全量新顺序, 返回 ok)。 (R61 域拆分迁入) */
  async reorderQuickReplyShortcuts(shortcutIds: number[]): Promise<void> {
    await this.sendFn('reorderQuickReplyShortcuts', { 'shortcut_ids': shortcutIds });
  }
  
  // R56 C15: sendQuickReplyShortcutMessages (tl:12103) 全仓零消费方 (BusinessQuickRepliesPanel
  // 未接线"发送快捷回复"), 已删; 需要时按 tl:12103 载荷恢复
  
  /** R53 Y02b: 举报赞助消息 (reportChatSponsoredMessage, td_api.h:56549-56566: (R61 域拆分迁入) */
  async reportChatSponsoredMessage(chatId: number, messageId: number, optionId: string): Promise<Record<string, Object>> {
    return await this.sendFn('reportChatSponsoredMessage', {
      'chat_id': chatId,
      'message_id': messageId,
      'option_id': optionId,
    });
  }
  /** V167: 委托 TDLibChatOps 域类 (network/TDLibChatOps.ets) — 加入公开群/频道 (joinChat, 需先 searchPublicChat 拿到 chat_id)。H6: 返回 ChatJoinResult (tl:2568/2571) */

  /** 重发失败消息 (tl:12111 resendMessages{chat_id, message_ids})。语义 (R61 域拆分迁入) */
  async resendMessages(chatId: number, messageIds: number[]): Promise<void> {
    await this.sendFn('resendMessages', { 'chat_id': chatId, 'message_ids': messageIds });
  }
  
  /** 业务自动回复/离席消息设置 (setBusinessAwayMessageSettings, td_api.tl:14671; 载荷 (R61 域拆分迁入) */
  async setBusinessAwayMessageSettings(settings: Record<string, Object>): Promise<void> {
    await this.sendFn('setBusinessAwayMessageSettings', { 'away_message_settings': settings });
  }
  
  /** 连接业务机器人 (setBusinessConnectedBot, td_api.tl:14702; 载荷 businessConnectedBot (R61 域拆分迁入) */
  async setBusinessConnectedBot(botUserId: number, recipients: Record<string, Object>,
    rights: Record<string, Object>): Promise<void> {
    const bot: Record<string, Object> = {
      '@type': 'businessConnectedBot',
      'bot_user_id': botUserId,
      'recipients': recipients,
      'rights': rights,
    };
    await this.sendFn('setBusinessConnectedBot', { 'bot': bot });
  }
  
  /** 业务问候语设置 (setBusinessGreetingMessageSettings, td_api.tl:14668; 载荷 (R61 域拆分迁入) */
  async setBusinessGreetingMessageSettings(settings: Record<string, Object>): Promise<void> {
    await this.sendFn('setBusinessGreetingMessageSettings', { 'greeting_message_settings': settings });
  }
  
  /** 业务营业时间设置 (setBusinessOpeningHours, td_api.tl:14665; 载荷 businessOpeningHours (R61 域拆分迁入) */
  async setBusinessOpeningHours(timeZoneId: string,
    intervals: Record<string, Object>[] = []): Promise<void> {
    const openingHours: Record<string, Object> = {
      '@type': 'businessOpeningHours',
      'time_zone_id': timeZoneId,
      'opening_hours': intervals,
    };
    await this.sendFn('setBusinessOpeningHours', { 'opening_hours': openingHours });
  }
  
  /** V136: 设置聊天级消息自动删除时间 (setChatMessageAutoDeleteTime, tl:13253; (R61 域拆分迁入) */
  async setChatMessageAutoDeleteTime(chatId: number, seconds: number): Promise<void> {
    await this.sendFn('setChatMessageAutoDeleteTime', { 'chat_id': chatId, 'message_auto_delete_time': seconds });
  }
  
  // ==================== 设备/会话 (对应 account.getAuthorizations / resetAuthorization) ====================
  
  /** 设置默认消息自动删除时间 (setDefaultMessageAutoDeleteTime, 秒) (R61 域拆分迁入) */
  async setDefaultAutoDeleteTime(seconds: number): Promise<void> {
    const time: Record<string, Object> = { '@type': 'messageAutoDeleteTime', 'time': seconds };
    await this.sendFn('setDefaultMessageAutoDeleteTime', { 'message_auto_delete_time': time });
  }
  
  /** 投票 (阶段B.7: setPollAnswer, optionIds 为选项索引数组, 空数组=取消投票) (R61 域拆分迁入) */
  async setPollAnswer(chatId: number, messageId: number, optionIds: number[]): Promise<void> {
    await this.sendFn('setPollAnswer', {
      'chat_id': chatId,
      'message_id': messageId,
      'option_ids': optionIds,
    });
  }
  
  /** 重命名快捷回复 (setQuickReplyShortcutName, tl:12411; shortcut_id + name, 返回 ok)。 (R61 域拆分迁入) */
  async setQuickReplyShortcutName(shortcutId: number, name: string): Promise<void> {
    await this.sendFn('setQuickReplyShortcutName', { 'shortcut_id': shortcutId, 'name': name });
  }
  
  /** 故事置顶/取消置顶到聊天主页 (toggleStoryIsPostedToChatPage, td_api.h:63344 → ok; (R61 域拆分迁入) */
  async setStoryPostedToChatPage(storyPosterChatId: number, storyId: number,
    isPostedToChatPage: boolean): Promise<void> {
    await this.sendFn('toggleStoryIsPostedToChatPage', {
      'story_poster_chat_id': storyPosterChatId,
      'story_id': storyId,
      'is_posted_to_chat_page': isPostedToChatPage,
    });
  }
  
  /** 立即开始定时通话 (startScheduledVideoChat, td_api.h:62199; 原 startGroupCall)。 (R61 域拆分迁入) */
  async startScheduledVideoChat(groupCallId: number): Promise<Record<string, Object>> {
    return await this.sendFn('startScheduledVideoChat', { 'group_call_id': groupCallId });
  }
  
  /** startGroupCallRecording (td_api.h:62124) 未迁入本域 — 实现直留在
   *  TDLibService.ets:2254 (直发 send), 经 GroupCallController.startRecording 封装消费
   *  (GroupCallPanel.toggleRecording → ctl.startRecording/endRecording, 面板零 TDLib 直连),
   *  本类不含该方法。
   *  语义备忘: 服务端录制仅视频聊天可用 (语音聊天 2.0/live story 无, survey §4.4 R5),
   *  需 groupCall.can_be_managed; title/recordVideo/usePortraitOrientation 载荷字段
   *  见 TDLibService 实现。录制状态经 updateGroupCall (record_duration/is_video_recorded)
   *  推送 — GroupCallController.applyInfo 同源消费 (R41-A12)。 */

  /** 结束投票 (阶段B.7: stopPoll, 仅发起人可调用) (R61 域拆分迁入) */
  async stopPoll(chatId: number, messageId: number): Promise<void> {
    await this.sendFn('stopPoll', { 'chat_id': chatId, 'message_id': messageId });
  }
  
  /** 子区置顶开关 (toggleSavedMessagesTopicIsPinned tl:11668; 字段 saved_messages_topic_id/is_pinned (R61 域拆分迁入) */
  async toggleSavedMessagesTopicIsPinned(topicId: number, isPinned: boolean): Promise<void> {
    await this.sendFn('toggleSavedMessagesTopicIsPinned', {
      'saved_messages_topic_id': topicId,
      'is_pinned': isPinned,
    });
  }
  /** V167: 委托 TDLibChatOps 域类 (network/TDLibChatOps.ets) — 超级群完整信息 (tl:11389; 内含 can_get_statistics 权限位, 统计入口前置判断) */

  /** 取消置顶 (unpinChatMessage) (R61 域拆分迁入) */
  async unpinMessage(chatId: number, messageId: number): Promise<void> {
    await this.sendFn('unpinChatMessage', { 'chat_id': chatId, 'message_id': messageId });
  }
  
  /** 标记已读。R53 Y02b: 追加可选 forceRead (SavedTopicsPanel 子区已读须越过其他更新消息 (R61 域拆分迁入) */
  async viewMessages(chatId: number, messageIds: number[], forceRead: boolean = false,
    source: string = 'messageSourceChatHistory'): Promise<void> {
    // H1b schema 对齐 (tl:13029): source/force_read 为必需字段
    await this.sendFn('viewMessages', {
      'chat_id': chatId,
      'message_ids': messageIds,
      'source': { '@type': source } as Record<string, Object>,
      'force_read': forceRead,
    });
  }
  
}

// TDLib JSON 媒体/消息映射 - 由 TDLibMappers.ets 拆出 (S10: RT-5 tdMessageToTGMessage 媒体映射区 :1248-1496)
// 对外导出面: tdEmojiStatusToTGEmojiStatus/applyUserSelfFlag (R14 33-f)、tdMessageToTGMessage/mediaTypeLabel
// (Chat.ets 依赖二者; F08-a 列表媒体走 mediaUrl 固定缩略图 + tdFileId MediaStore 下载, 原
// buildPreviewUrl/buildFullUrl 死导出 R52 已删, 查看器换原图需求走 MediaStore 下载链路)。
// R16 (FIX-P4-2): fillContent (~1130 行单函数) 按媒体类型拆分至 service/mapper/content/ 下
// Photo.ets/Video.ets/Document.ets/Audio.ets/Other.ets (纯函数模块, 分支体逐字节迁移, 见各文件头
// 注释); 本文件 fillContent 仅保留 @type 分发。共享 TDLib JSON 访问器/文件工具 (str/num64/num/
// obj/bool/arr/tdType、TDSizeInfo/TDSenderRef、fileToLocalPath/sizeFromSizes/thumbSizeFromSizes/
// fileIdOf/diceStickerOf/thumbFromSizes/senderRefsOf/formatAmount/currencyLabel) 迁至
// content/TdAccess.ets, 避免 content 文件回引本文件成环 (原 TDLibMappers 反向依赖成环同因)。

import {
  TGMessage, TGReaction, MessageType, TGKeyboardButton, TGReplyMarkup, TGUser, TGEmojiStatus,
  InlineBotItem, InlineQueryResultsView, createDefaultMessage, MessageStatus,
} from '../../model/Models';
import {
  str, num, num64, bool, obj, arr, tdType, fileIdOf, sizeFromSizes, thumbFromSizes,
} from './content/TdAccess';
import { rs } from '../../service/ResText';
import { fillPhoto } from './content/Photo';
import { fillVideo, fillVideoNote, fillAnimation } from './content/Video';
import { fillDocument } from './content/Document';
import { fillAudio, fillVoiceNote } from './content/Audio';
import { fillOtherContent } from './content/Other';

// ==================== emoji 状态 / 自身身份映射 (R14 33-f) ====================

/** TDLib user.emoji_status / chat.emoji_status (td_api.h:9314: type + expiration_date) → TGEmojiStatus。
 *  EmojiStatusType 仅两变体 (td_api.h:9355/9372):
 *    emojiStatusTypeCustomEmoji → customEmojiId = custom_emoji_id (int64, JSON 序列化为字符串,
 *      原样保留防精度损失; 缺失 → 空串)
 *    emojiStatusTypeUpgradedGift → customEmojiId = symbol_custom_emoji_id (升级礼物"显示符号",
 *      非 model_custom_emoji_id 3D 大模型 id; 渲染同 TGEmojiLoader customEmojiId 语义)
 *  无 emoji_status / type 变体未知 → undefined (无状态表情, 显示默认 Premium 徽章, 同 Models.ets
 *  TGEmojiStatus 注释; 可选字段语义, 与 fillContent 其他可选字段一致)。
 *  user.is_self 核对: TDLib user 类型 (td_api.h:39925) 字段清单无 is_self, 自身判定只能按
 *  id == my_id (applyUserSelfFlag, 与 getOption("my_id") 同源; 原 InfoPanel 内联注释同结论)。 */
export function tdEmojiStatusToTGEmojiStatus(raw: Record<string, Object> | undefined): TGEmojiStatus | undefined {
  if (raw === undefined) return undefined;
  const type = obj(raw['type']);
  if (type === undefined) return undefined;
  const t = str(type['@type']);
  let customEmojiId: string = '';
  if (t === 'emojiStatusTypeCustomEmoji') {
    const id = type['custom_emoji_id'];
    // int64 在 TDLib JSON 为字符串: 原样保留 (Number 往返可能丢精度, 不引入 num64)
    customEmojiId = id === undefined ? '' : (typeof id === 'string' ? id : String(num64(id)));
  } else if (t === 'emojiStatusTypeUpgradedGift') {
    const id = type['symbol_custom_emoji_id'];
    customEmojiId = id === undefined ? '' : (typeof id === 'string' ? id : String(num64(id)));
  } else {
    return undefined;
  }
  return {
    type: t,
    customEmojiId: customEmojiId,
    expirationDate: num(raw['expiration_date']),
  };
}

/** 自身身份标记: TDLib user 无 is_self 字段 (td_api.h:39925 核对) → 按 id == my_id 判定。
 *  my_id 由调用方传 AppConfig.currentUserId (登录后与 getOption("my_id") 同源);
 *  供 mapper/Chat.ets tdUserToTGUser 接线 (R14 联动待办, Chat.ets 非 33-f 所有权),
 *  EmojiPanel 状态模式消费链 (getMe → 本函数) 已先行落地。 */
export function applyUserSelfFlag(tg: TGUser, myId: number): void {
  tg.isSelf = tg.id > 0 && tg.id === myId;
}

/** TDLib message.content → TGMessage 媒体字段填充 (R16 FIX-P4-2: 按媒体类型拆分至
 *  service/mapper/content/*, 本函数仅按 @type 分发; 行为与原单函数逐字节一致) */
function fillContent(msg: TGMessage, content: Record<string, Object> | undefined): void {
  if (!content) return;
  const ctype = str(content['@type']);
  switch (ctype) {
    case 'messagePhoto':
      fillPhoto(msg, content);
      break;
    case 'messageVideo':
      fillVideo(msg, content);
      break;
    case 'messageVideoNote':
      fillVideoNote(msg, content);
      break;
    case 'messageAnimation':
      fillAnimation(msg, content);
      break;
    case 'messageDocument':
      fillDocument(msg, content);
      break;
    case 'messageAudio':
      fillAudio(msg, content);
      break;
    case 'messageVoiceNote':
      fillVoiceNote(msg, content);
      break;
    default:
      // 其余全部分支 (messageSticker/messageAnimatedEmoji/文本/骰子/位置/联系人/投票/
      // 通话/全部 service 类/未知兜底) 由 fillOtherContent 按 @type 分派, 与拆分前
      // fillContent 行为逐字节一致 (自 R16 拆分 P4-2)
      fillOtherContent(msg, content);
      break;
  }
}

/**
 * 链接预览缩略图 file.id: 按 linkPreview.type (LinkPreviewType, tl:4318-4479) 分派。
 * photo/chatPhoto 承载型取 sizes 走 thumbFromSizes; 媒体对象型取对象内 thumbnail.file 走 fileIdOf。
 * 旧版 webPage 对象 (顶层 photo 字段) 兜底。
 */
function thumbFromLinkPreview(wp: Record<string, Object>): number {
  const type = obj(wp['type']);
  const t = type ? str(type['@type']) : '';
  // photo/chatPhoto 承载型 (chatPhoto 亦有 sizes, tl:1030): 直接取 sizes 小图
  if (t === 'linkPreviewTypeArticle' || t === 'linkPreviewTypeApp' || t === 'linkPreviewTypeWebApp'
    || t === 'linkPreviewTypePhoto' || t === 'linkPreviewTypeUser' || t === 'linkPreviewTypeChat'
    || t === 'linkPreviewTypeDirectMessagesChat' || t === 'linkPreviewTypeChannelBoost'
    || t === 'linkPreviewTypeSupergroupBoost' || t === 'linkPreviewTypeVideoChat') {
    const p = type ? obj(type['photo']) : undefined;   // R28-K5
    return p ? thumbFromSizes(arr(p['sizes'])) : 0;
  }
  if (t === 'linkPreviewTypeVideo') {
    // 视频预览封面在 cover:photo (tl:4464, 非 video.thumbnail)
    const cover = type ? obj(type['cover']) : undefined;   // R28-K5
    return cover ? thumbFromSizes(arr(cover['sizes'])) : 0;
  }
  if (t === 'linkPreviewTypeEmbeddedAnimationPlayer' || t === 'linkPreviewTypeEmbeddedAudioPlayer'
    || t === 'linkPreviewTypeEmbeddedVideoPlayer') {
    // Embedded*Player 的 thumbnail 为 photo 对象 (tl:4360/4369/4378)
    const thumb = type ? obj(type['thumbnail']) : undefined;   // R28-K5
    return thumb ? thumbFromSizes(arr(thumb['sizes'])) : 0;
  }
  // 媒体对象型预览: 取对象内 thumbnail.file (tl:552 animation/575 document/593 sticker/616 videoNote)
  let media: Record<string, Object> | undefined;
  if (t === 'linkPreviewTypeAnimation') media = type ? obj(type['animation']) : undefined;   // R28-K5
  else if (t === 'linkPreviewTypeAudio') media = type ? obj(type['audio']) : undefined;   // R28-K5
  else if (t === 'linkPreviewTypeDocument') media = type ? obj(type['document']) : undefined;   // R28-K5
  else if (t === 'linkPreviewTypeBackground') media = type ? obj(type['document']) : undefined;   // R28-K5
  else if (t === 'linkPreviewTypeVideoNote') media = type ? obj(type['video_note']) : undefined;   // R28-K5
  else if (t === 'linkPreviewTypeVoiceNote') media = type ? obj(type['voice_note']) : undefined;   // R28-K5
  else if (t === 'linkPreviewTypeSticker') media = type ? obj(type['sticker']) : undefined;   // R28-K5
  else if (t === 'linkPreviewTypeStickerSet') media = type ? arr(type['stickers'])[0] : undefined; // 取首个贴纸 (R28-K5)
  else if (t === 'linkPreviewTypeTheme') media = type ? arr(type['documents'])[0] : undefined; // 取首个文档 (R28-K5)
  if (media) {
    // audio 封面字段为 album_cover_thumbnail (tl:564 无 thumbnail 字段); voiceNote 无缩略图字段 → 恒 0
    const thumb = t === 'linkPreviewTypeAudio' ? obj(media['album_cover_thumbnail']) : obj(media['thumbnail']);
    return thumb ? fileIdOf(obj(thumb['file'])) : 0;
  }
  // 兜底: 旧版 webPage 对象 (顶层 photo, tl:4488)
  const wpPhoto = obj(wp['photo']);
  return wpPhoto ? thumbFromSizes(arr(wpPhoto['sizes'])) : 0;
}

/**
 * 链接预览缩略图占位 (minithumbnail.data): linkPreview 顶层无 minithumbnail 字段 (tl:4496),
 * 占位取 type 对象内 photo 系承载 (photo/cover/thumbnail/media.thumbnail — 均为 photo 对象,
 * tl:581 photo 带 minithumbnail 字段), 分派与 thumbFromLinkPreview 一致; 取不到返回空串
 * (无占位, 缩略图未就绪即纯文本卡, R29-17-7)。
 */
function minithumbFromLinkPreview(wp: Record<string, Object>): string {
  const type = obj(wp['type']);
  const t = type ? str(type['@type']) : '';
  let photoObj: Record<string, Object> | undefined = undefined;
  // photo/chatPhoto 承载型 (chatPhoto 亦有 minithumbnail, tl:1030)
  if (t === 'linkPreviewTypeArticle' || t === 'linkPreviewTypeApp' || t === 'linkPreviewTypeWebApp'
    || t === 'linkPreviewTypePhoto' || t === 'linkPreviewTypeUser' || t === 'linkPreviewTypeChat'
    || t === 'linkPreviewTypeDirectMessagesChat' || t === 'linkPreviewTypeChannelBoost'
    || t === 'linkPreviewTypeSupergroupBoost' || t === 'linkPreviewTypeVideoChat') {
    photoObj = type ? obj(type['photo']) : undefined;
  } else if (t === 'linkPreviewTypeVideo') {
    photoObj = type ? obj(type['cover']) : undefined;
  } else if (t === 'linkPreviewTypeEmbeddedAnimationPlayer' || t === 'linkPreviewTypeEmbeddedAudioPlayer'
    || t === 'linkPreviewTypeEmbeddedVideoPlayer') {
    photoObj = type ? obj(type['thumbnail']) : undefined;
  } else {
    // 媒体对象型预览: 对象内 thumbnail (audio 为 album_cover_thumbnail, tl:564); voiceNote 无缩略图 → 空
    let media: Record<string, Object> | undefined;
    if (t === 'linkPreviewTypeAnimation') media = type ? obj(type['animation']) : undefined;
    else if (t === 'linkPreviewTypeAudio') media = type ? obj(type['audio']) : undefined;
    else if (t === 'linkPreviewTypeDocument') media = type ? obj(type['document']) : undefined;
    else if (t === 'linkPreviewTypeBackground') media = type ? obj(type['document']) : undefined;
    else if (t === 'linkPreviewTypeVideoNote') media = type ? obj(type['video_note']) : undefined;
    else if (t === 'linkPreviewTypeVoiceNote') media = type ? obj(type['voice_note']) : undefined;
    else if (t === 'linkPreviewTypeSticker') media = type ? obj(type['sticker']) : undefined;
    else if (t === 'linkPreviewTypeStickerSet') media = arr(type ? type['stickers'] : undefined)[0];
    else if (t === 'linkPreviewTypeTheme') media = arr(type ? type['documents'] : undefined)[0];
    photoObj = media ? obj(t === 'linkPreviewTypeAudio' ? media['album_cover_thumbnail'] : media['thumbnail']) : undefined;
  }
  const mini = photoObj ? obj(photoObj['minithumbnail']) : undefined;
  return mini ? str(mini['data']) : '';
}

/** FIX-33e-b 礼物引用附加载荷 — 本地镜像消费方契约 (features/history MessageRowContent.ets
 *  TGGiftRef 同构; core 禁止反向依赖 features, 故本地声明非导出接口而非 import):
 *  messagePremiumGiftCode → code (领取载荷 td_api.tl:5407); messageGiveaway* →
 *  chatId+messageId (getGiveawayInfo 载荷 td_api.h:49853)。附加 Record 键 'giftRef'。
 *  R32 C10: 对象字面量加显式类型 (arkts-no-untyped-obj-literals)。 */
interface TGGiftRef {
  code: string;
  chatId: number;
  messageId: number;
}

/** TGMessage → Record 附加属性断言 (R32 C10): 直接 as Record 因 TGMessage 无索引签名被拒
 *  (10505001 "neither type sufficiently overlaps"); as unknown 中转被 arkts-no-any-unknown
 *  禁 — 经 TdAccess.obj (Object 参数内断言, 编译实证 0 错) 中转并去 undefined (msg 为
 *  TGMessage 实例恒非空)。消费方 (features/history MessageRowContent.ets giftRefOf) 以
 *  同范式 Record 断言读取。 */
function msgRecord(m: TGMessage): Record<string, Object> {
  return obj(m) as Record<string, Object>;
}

/**
 * TDLib message → TGMessage
 * sender_id: messageSenderUser{user_id} | messageSenderChat{chat_id}
 */
export function tdMessageToTGMessage(m: Record<string, Object>, dialogId: number): TGMessage {
  const msg = createDefaultMessage(dialogId, '', bool(m['is_outgoing']));
  msg.id = num(m['id']);
  msg.dialogId = dialogId;
  // 论坛话题线程 id (1.8.66: message.topic_id 为 MessageTopic 对象, tl:2986/2989;
  // message_thread_id 顶层字段已不存在 → 恒 0 导致话题过滤全空)
  const topicObj = obj(m['topic_id']);
  if (topicObj) {
    const tt = str(topicObj['@type']);
    if (tt === 'messageTopicForum') {
      msg.messageThreadId = num(topicObj['forum_topic_id']);
    } else if (tt === 'messageTopicDirectMessages') {
      msg.messageThreadId = num(topicObj['direct_messages_chat_topic_id']);
    } else if (tt === 'messageTopicSavedMessages') {
      // 域24 (R13): 已保存消息子区归属 (td_api.h:21695 messageTopicSavedMessages,
      // saved_messages_topic_id int53) — 收藏夹子区视图过滤维度, 直接落地 mapper,
      // History.enrichSavedTopicId 保留作双保险兜底 (历史消息/旧载荷路径)
      msg.savedMessagesTopicId = num(topicObj['saved_messages_topic_id']);
    }
  } else {
    msg.messageThreadId = num(m['message_thread_id']); // 旧 schema 兜底
  }
  // 域24 (R13): 24-2 can_be_saved 校验数据源 (td_api.h:18436 message.can_be_saved;
  // 受保护内容/付费消息恒 false, 菜单侧 canSaveToSavedMessages 消费, undefined 保守显示)
  msg.canBeSaved = bool(m['can_be_saved']);
  msg.date = num(m['date']);
  // 定时消息时间回填 (R2-1 impl-05): TDLib 定时消息 date=0 (MessagesManager.cpp
  // get_message_object: date = is_scheduled ? 0 : m->date), 计划发送时间在
  // scheduling_state.send_date (tl:5821 messageSchedulingStateSendAtDate send_date:int32;
  // tl:5828 messageSchedulingStateSendWhenVideoProcessed 同样携带 send_date) →
  // date 为 0 且存在 scheduling_state 时回填计划时间, 修复定时面板时间显示为空
  // (formatClock(0) 返回空串, ScheduledMessagesPanel.ets:215)。
  // 踩坑: messageSchedulingStateSendWhenOnline (tl:5824) 无 send_date 字段, sd=0 时保持 date=0;
  // 非定时消息 scheduling_state=null 不受影响 (date>0 条件天然短路)。
  const schedState = obj(m['scheduling_state']);
  if (msg.date === 0 && schedState) {
    const sd = num(schedState['send_date']);
    if (sd > 0) msg.date = sd;
  }
  msg.editDate = num(m['edit_date']);
  msg.isOutgoing = bool(m['is_outgoing']);
  // R54 A2: message.sending_state (tl:3138) → MessageStatus。TDLib 的"发送中/发送失败"
  // 是消息对象上的持久字段, 重启后 getChatHistory 回灌的消息同样携带 — 此前 mapper
  // 不解析默认 Sent → 重启后失败消息显示成"✓已发送"、发送中消息无时钟, 且
  // updateNewMessage 插入的 TDLib 临时消息与客户端占位并存时都显示"已发送"(双气泡)。
  // messageSendingStatePending (tl:5808): 发送中; messageSendingStateFailed (tl:5812):
  // 发送失败 (error_code/error_message/can_retry/retry_after)。无 sending_state = 已发出。
  // 注意: updateMessageSendSucceeded 回执的消息无 sending_state → 替换后自然复位 Sent。
  const sendingState = obj(m['sending_state']);
  if (sendingState) {
    const stt = str(sendingState['@type']);
    if (stt === 'messageSendingStateFailed') {
      msg.status = MessageStatus.Failed;
    } else {
      // messageSendingStatePending / 未知变体一律按发送中 (保守不显示已发送)
      msg.status = MessageStatus.Sending;
    }
  }
  msg.isPinned = bool(m['is_pinned']);
  msg.isEdited = msg.editDate > 0;
  // TTL 阅后即焚 (tl:3138 message.self_destruct_in, 秒; 0=未定时自毁)
  msg.ttl = Math.round(num(m['self_destruct_in']));
  // R34-FIX-O2: 逐条自毁类型保留 — message.self_destruct_type (tl:3138) 为配置字段
  // (messageSelfDestructTypeTimer.self_destruct_time, tl:21268), 发送失败消息重发时还原
  // 完整自毁时长; ttl (self_destruct_in, tl:3122) 为「剩余时间」, 消息未读/未调度时恒 0,
  // 不足以支撑重发 — 故单独落 mediaSelfDestructSecs (重发消费见 History.resendMessage)
  const sdt = obj(m['self_destruct_type']);
  if (sdt && str(sdt['@type']) === 'messageSelfDestructTypeTimer') {
    msg.mediaSelfDestructSecs = Math.round(num(sdt['self_destruct_time']));
  }
  const sender = obj(m['sender_id']);
  if (sender) {
    const st = str(sender['@type']);
    if (st === 'messageSenderUser') {
      msg.fromId = num(sender['user_id']);
    } else if (st === 'messageSenderChat') {
      // chat_id 为负 dialog-id 编码 (群/频道为负), 原样保留; UI 约定 负=会话/正=用户
      msg.fromId = num(sender['chat_id']);
    }
  }
  // interaction_info{view_count, forward_count, reply_info:messageReplyInfo{reply_count}, reactions:messageReactions} (tl:2971)
  const interInfo = obj(m['interaction_info']);
  msg.views = interInfo ? num(interInfo['view_count']) : 0;
  msg.forwards = interInfo ? num(interInfo['forward_count']) : 0;
  const mReplyInfo = interInfo ? obj(interInfo['reply_info']) : undefined;
  msg.replies = mReplyInfo ? num(mReplyInfo['reply_count']) : 0;
  msg.groupedId = num64(m['media_album_id']);
  msg.viaBotId = num(m['via_bot_user_id']);
  // Reactions: message.interaction_info.reactions.reactions[] (tl:2964); message 顶层 reactions 字段 1.8.66 不存在
  const reactionsObj = interInfo ? obj(interInfo['reactions']) : undefined;
  const reactArr = reactionsObj ? reactionsObj['reactions'] : undefined;
  if (reactArr !== undefined && Array.isArray(reactArr)) {
    const list: TGReaction[] = [];
    for (const item of (reactArr as Object[])) {
      const r = item as Record<string, Object>;
      const type = obj(r['type']);
      if (!type) continue;
      const tt = str(type['@type']);
      if (tt === 'reactionTypePaid') {
        // 付费反应 (td_api.h:2903, 无字段) 无 emoji 文本 — PC 客户端显示 ⭐️💰 (star+bag 组合
        // 字面), 此处同款映射为普通文本反应, 保证计数可见 (isCustom=false → 行内 Text 直接渲染);
        // 点击 toggle 会发 reactionTypeEmoji('⭐️💰') 载荷被 TDLib 拒绝 → 静默失败 (付费反应
        // 本无「已选」语义, chosen 恒 false), 与 TGReactionsRow.toggleReaction catch 吞错一致
        list.push({ emoji: '⭐️💰', count: num(r['total_count']), chosen: false, isCustom: false, customEmojiId: '' });
        continue;
      }
      // reactionTypeEmoji → emoji; reactionTypeCustomEmoji → custom_emoji_id (Premium)
      const isCustom = tt === 'reactionTypeCustomEmoji';
      list.push({
        emoji: isCustom ? '⭐' : str(type['emoji']),
        count: num(r['total_count']),
        chosen: bool(r['is_chosen']),
        isCustom: isCustom,
        // custom_emoji_id 为 int64 (TDLib JSON 正常以字符串序列化); 防御式 String() 包裹:
        // 若以 JSON number 到达 (int53 边界内), str() 类型断言不转换 → 运行时为 number →
        // 贴纸查找/渲染失败 (同 RichText.ets:76 / TGEmojiLoader.ets:104 的 String(... ?? '') 范式)
        customEmojiId: isCustom ? String(type['custom_emoji_id'] ?? '') : '',
      });
    }
    msg.reactions = list;
  }
  // 未读反应 (15-1): message 顶层 unread_reactions: unreadReaction[] (td_api.h:18448),
  // 仅消费"是否有未读"语义 (气泡高亮), 反应者明细无需展示; 实时变化由
  // updateMessageUnreadReactions 事件驱动 (History.ets 分支), 此处只覆盖首屏加载
  const unreadReactArr = m['unread_reactions'];
  if (unreadReactArr !== undefined && Array.isArray(unreadReactArr)) {
    msg.unreadReactionCount = (unreadReactArr as Object[]).length;
  }
  // 未读投票 (16-7 消息级): message 顶层 contains_unread_poll_votes (td_api.tl:3109,
  // "True, if the message is a poll message with unread votes")。可选字段: 非投票消息/
  // 旧字段缺失 = undefined, 读侧 ?? false 兜底 (缺省不渲染 NEW 徽标); 实时变化由
  // updateMessageContainsUnreadPollVotes 事件驱动 (History.ets 分支), 此处只覆盖首屏加载
  if (bool(m['contains_unread_poll_votes'])) {
    msg.containsUnreadPollVotes = true;
  }
  // R49 F92 (B06-02): 未读提及信号 — message 顶层 contains_unread_mention (td_api.tl:3108,
  // "True, if the message contains an unread mention for the current user")。本 schema 无
  // contains_mention 字段 (TDLib 1.9 仅下发未读提及); 静音会话 @提及放行通知以此为准,
  // 消费方 History 通知分支 + Notifier (disable_mention_notifications 闸门)。
  // 可选字段: 旧构造点不填 = 非提及, 读侧 ?? false
  if (bool(m['contains_unread_mention'])) {
    msg.containsMention = true;
  }
  // 回复 (messageReplyToMessage{chat_id, message_id, quote: textQuote} | messageReplyToStory;
  // 故事回复无 message_id)
  const reply = obj(m['reply_to']);
  if (reply && str(reply['@type']) === 'messageReplyToMessage') {
    msg.replyToMsgId = num(reply['message_id']);
    // 引用块 (12-2): messageReplyToMessage.quote 类型为 textQuote (td_api.h:21177/35059-35073),
    // {text: formattedText, position: int32, is_manual}。text 为引用文本 (含 entities, 仅取纯文本),
    // position 为其在源消息文本中的偏移 (UTF-16 code units)。消费方: 引用条渲染引用文本 +
    // 跳转源消息后按 replyQuotePosition 高亮该段; 无引用块 (普通回复) 保持空串/0。
    const quote = obj(reply['quote']);
    if (quote && str(quote['@type']) === 'textQuote') {
      const quoteText = obj(quote['text']);
      msg.replyQuoteText = quoteText ? str(quoteText['text']) : '';
      msg.replyQuotePosition = num(quote['position']);
    }
    // 跨会话回复透传 (02-2/12-1): chat_id 为源消息所属会话, 负值为群/频道 dialog-id 编码
    // (同 sender_chat_id 约定, 原样保留)。常规回复 chat_id === 本消息会话; 跨会话回复
    // (如频道消息在讨论组的回复/被回复消息迁移) 指向异会话, 丢弃则补拉 getMessage 与跳转
    // 均错落在当前会话 (同 id 无关联消息)。消费方约定: replyToChatId > 0 且 != dialogId
    // 时按 replyToChatId 跨会话 getMessage / openChat + jumpToMessage。
    // R49 F85: replyToChatId 字段已落地 (Models.ets:405, 默认值 0) — 原 R8 联动待办销项
    msg.replyToChatId = num(reply['chat_id']);
  } else if (reply !== undefined && str(reply['@type']) === 'messageReplyToStory') {
    // 34-3: 回复故事 (messageReplyToStory, td_api.h:21193-21205) — 无 message_id, 仅
    // story_poster_chat_id:int53 + story_id:int32 (storyFullId 定位语义, REMAINING_GAPS P3-30
    // "messageReplyToStory 未解析" 落地)。R49 F07: 解析 → msg.replyStoryRef (独立字段,
    // 不再写共享 storyRef — storyRef 仅由 messageStory 内容分支 (Other.ets:850) 填充,
    // 否则 MessageRowContent:242 的 storyRef 首分支会把「回复故事的普通消息」整条渲染成
    // 故事卡、正文丢失)。viaMention 恒 false:
    //  - replyToMsgId 保持 0: 故事无消息 id, 回复条跳转语义 = "打开故事查看器" (openStory/
    //    getStory), 而非 getMessage 跳转; replyToChatId 亦保持 0 (不做跨会话消息查找)
    //  - 消费方 (联动待办, 见 report-R13-fix34b.md): replyStoryRef 渲染在回复条 (TGSenderBlock
    //    reply 区 "📱 Story" chip, R49 F07 落地), 点击经 TGEvent.OpenStories=318 打开查看器
    const storyPosterChatId = num(reply['story_poster_chat_id']);
    const storyReplyId = num(reply['story_id']);
    if (storyPosterChatId > 0 && storyReplyId > 0) {
      msg.replyStoryRef = {
        posterChatId: storyPosterChatId,
        storyId: storyReplyId,
        viaMention: false,
        thumbPath: '', thumbFileId: 0, isUnread: false, title: '', avatarUrl: '', caption: '',
      };
    }
  }
  // 转发
  const fwd = obj(m['forward_info']);
  if (fwd) {
    const origin = obj(fwd['origin']);
    if (origin) {
      const ot = str(origin['@type']);
      if (ot === 'messageOriginUser') {
        msg.fwdFrom = {
          fromId: num(origin['sender_user_id']),
          // 来源用户 id 单独存储 (UI 异步 getUser 后回填 fromName)
          fromUserId: num(origin['sender_user_id']),
          fromName: '',
          fromChatTitle: '',
          date: num(fwd['date']),
          channelPost: '',
          forwardedMessageId: 0,
          isImported: false,
        };
      } else if (ot === 'messageOriginChat') {
        msg.fwdFrom = {
          // sender_chat_id 为负 dialog-id, 原样保留 (UI 约定 负=会话/正=用户)
          fromId: num(origin['sender_chat_id']),
          fromChatId: num(origin['sender_chat_id']),
          fromName: '',
          // 标题由 UI 按 fromChatId 异步回填 (不再用 author_signature 冒充)
          fromChatTitle: '',
          date: num(fwd['date']),
          channelPost: '',
          forwardedMessageId: 0,
          isImported: false,
          // 群组帖子同样可能有作者签名 (tl:2875 author_signature), 与频道一致独立存储
          signature: str(origin['author_signature']),
        };
      } else if (ot === 'messageOriginChannel') {
        msg.fwdFrom = {
          // chat_id 已是负 dialog-id (频道=-1000000000000-id), 原样保留, 不再叠加编码
          fromId: num(origin['chat_id']),
          fromChatId: num(origin['chat_id']),
          fromName: '',
          // 标题由 UI 按 fromChatId 异步回填
          fromChatTitle: '',
          date: num(fwd['date']),
          channelPost: '',
          forwardedMessageId: num(origin['message_id']),
          isImported: false,
          // 频道帖子作者签名独立存储 (不再塞进 fromChatTitle)
          signature: str(origin['author_signature']),
        };
      } else if (ot === 'messageOriginHiddenUser') {
        msg.fwdFrom = {
          fromId: 0,
          fromName: str(origin['sender_name']),
          fromChatTitle: '',
          date: num(fwd['date']),
          channelPost: '',
          forwardedMessageId: 0,
          isImported: false,
        };
      }
    }
  }
  const content = obj(m['content']);
  if (content) {
    if (str(content['@type']) === 'messageService') {
      msg.mediaType = MessageType.Service;
      const action = obj(content['action']);
      if (action) {
        const filled: TGMessage = createDefaultMessage(dialogId, '', bool(m['is_outgoing']));
        fillContent(filled, action);
        msg.serviceAction = filled.serviceAction;
        msg.serviceActors = filled.serviceActors;
        msg.serviceTitle = filled.serviceTitle;
        msg.text = filled.text;
      }
    } else {
      fillContent(msg, content);
    }
    // R24 33e-b: 礼物类消息附加 giftRef (GiftMessageCard 渲染门控, 契约见 features/
    // history MessageRowContent.ets TGGiftRef; Record 附加, 消费方 Record 断言读取):
    //  - messagePremiumGiftCode → code (领取载荷 tl:5407 code; JSON key 实证 td_api_json_9.cpp:2975 jo("code", object.code_))
    //  - messageGiveaway/messageGiveawayCompleted/messageGiveawayWinners → chatId+messageId
    //    (getGiveawayInfo 载荷 td_api.h:49853; 取消息信封 chat_id/message_id)
    //  - 其余礼物类 (messageGift/messageGiftedStars 等) 无领取语义, 不附加 → 卡片不渲染
    const gType: string = content !== undefined ? str(content['@type']) : '';
    if (gType === 'messagePremiumGiftCode') {
      msgRecord(msg)['giftRef'] = { code: str(content['code']), chatId: 0, messageId: 0 } as TGGiftRef;
    } else if (gType === 'messageGiveaway' || gType === 'messageGiveawayCompleted'
      || gType === 'messageGiveawayWinners') {
      msgRecord(msg)['giftRef'] = { code: '', chatId: num(m['chat_id']), messageId: msg.id } as TGGiftRef;
    }
  }
  // fact_check 校验标注 (tl:4801 message.fact_check{country_code, text{text}})
  // tdesktop 在消息下方显示提示条, 部分国家/地区对政治/健康类内容附加校验说明
  const fc = obj(m['fact_check']);
  if (fc) {
    const fcText = obj(fc['text']);
    msg.factCheckText = fcText ? str(fcText['text']) : '';
  }
  // 受限消息提示 (1.8.66: message.restriction_info{restriction_reason}, tl:3138/2319; 顶层字段已不存在)
  // 受限内容不可转发/复制, UI 按 restrictionReason 非空显示"该消息不可转发/复制"提示层
  const mRestInfo = obj(m['restriction_info']);
  msg.restrictionReason = mRestInfo ? str(mRestInfo['restriction_reason']) : '';
  // 链接预览: 1.8.66 message 无顶层 web_page (tl:3138 无此字段),
  // 预览在 messageText.content.link_preview:linkPreview (tl:5066) — 此前恒 undefined 导致链接预览完全失效
  const contentObj = obj(m['content']);
  const lpRaw = (contentObj && str(contentObj['@type']) === 'messageText') ? obj(contentObj['link_preview']) : undefined;
  const wp = lpRaw !== undefined ? lpRaw : obj(m['web_page']);
  if (wp) {
    // 缩略图按 linkPreview.type 分派 (linkPreviewType*); 旧版 webPage.photo 兜底
    const thumbFileId = thumbFromLinkPreview(wp);
    // description 为 formattedText 对象 {text, entities} (linkPreview 路径); 旧版 webPage 为纯字符串
    const descRaw = wp['description'];
    const descObj = typeof descRaw === 'object' && descRaw !== null ? obj(descRaw) : undefined;
    // minithumbnail 占位: 旧版 webPage 顶层字段 (tl:4488); linkPreview 顶层无此字段 →
    // 取 type 对象内 photo 系承载 (R29-17-7, minithumbFromLinkPreview)
    const mini = obj(wp['minithumbnail']);
    // R29-17-3: linkPreviewType 名入模型 (渲染层分型判定用, 见 TGWebPage.type)
    const lpType = obj(wp['type']);
    msg.webPage = {
      url: str(wp['url']),
      displayUrl: str(wp['display_url']),
      siteName: str(wp['site_name']),
      title: str(wp['title']),
      description: descObj ? str(descObj['text']) : str(wp['description']),
      thumbFileId: thumbFileId,
      thumbPath: '',
      // 以下为模型新增可选字段, 空值兜底 (UI 用 ?? 读取)
      author: str(wp['author']),
      instantViewVersion: num(wp['instant_view_version']),
      minithumb: mini ? str(mini['data']) : minithumbFromLinkPreview(wp),
      hasLargeMedia: bool(wp['has_large_media']),
      type: lpType ? str(lpType['@type']) : '',
    };
  }
  // 键盘 (bot 消息 reply_markup): ReplyMarkup 四态多态解析, 类型名按 td_api.h 核对:
  // replyMarkupInlineKeyboard (td_api.h:28010) / replyMarkupShowKeyboard (:27988) /
  // replyMarkupForceReply (:27970) / replyMarkupRemoveKeyboard (:27953), 均以 @type 分发。
  // 内联键盘: 渲染于消息气泡下方 (TGInlineKeyboard), 按钮点击走 callback/url/webapp 等回调语义;
  // 回复键盘 (ShowKeyboard): 渲染于输入区上方 (PC 常驻键盘行), 按钮点击=发送按钮文本, 与内联键盘
  // 各自独立、同一消息不会同时携带两种 (TDLib 语义), 模型均落 TGReplyMarkup.rows, UI 按 kind 区分。
  const markup = obj(m['reply_markup']);
  const markupType = markup ? str(markup['@type']) : '';
  if (markupType === 'replyMarkupShowKeyboard' && markup !== undefined) {
    // 常驻回复键盘 (Bot API replyKeyboardMarkup 的 TDLib 名, td_api.h:27988):
    // rows=array<array<keyboardButton>>, 旗标 is_persistent/resize_keyboard/one_time/is_personal,
    // 另有 input_field_placeholder (输入区占位文案)。
    // 按钮 = keyboardButton {text, icon_custom_emoji_id, style, type} (td_api.h:16853),
    // 类型体系为 keyboardButtonType* (td_api.h:16915-17067), 与内联键盘按钮 (inlineKeyboardButtonType*)
    // 是两套独立类型; 1.8.66 中二者共存, 不可混用 (此前的 keyboardButtonType* 映射误植已修正)。
    const rowsRaw = arr(markup['rows']);
    const rows: TGKeyboardButton[][] = [];
    for (const r of rowsRaw) {
      const btnsRaw = arr(r['buttons']);
      const row: TGKeyboardButton[] = [];
      for (const b of btnsRaw) {
        const btype = obj(b['type']);
        const bt = btype ? str(btype['@type']) : '';
        let kind = 'text';   // 默认纯文本按钮: 点击=发送按钮文本 (keyboardButtonTypeText, td_api.h:16919)
        let data = '';
        // keyboardButtonType* (td_api.h:16933-17066); request_users/request_chat/request_managed_bot
        // 的 id 字段供后续 shareUsersWithBot/shareChatWithBot 等实现时使用 (联动待办, 见报告 R10-键盘-数据)
        if (bt === 'keyboardButtonTypeRequestPhoneNumber') {
          kind = 'request_phone';
        } else if (bt === 'keyboardButtonTypeRequestLocation') {
          kind = 'request_location';
        } else if (bt === 'keyboardButtonTypeRequestPoll') {
          // force_regular/force_quiz 旗标 (td_api.h:16967-16968) 暂不承载 (P3)
          kind = 'request_poll';
        } else if (bt === 'keyboardButtonTypeRequestUsers') {
          kind = 'request_users';
          data = btype ? String(num(btype['id'])) : '';   // R28-K5
        } else if (bt === 'keyboardButtonTypeRequestChat') {
          kind = 'request_chat';
          data = btype ? String(num(btype['id'])) : '';   // R28-K5
        } else if (bt === 'keyboardButtonTypeRequestManagedBot') {
          kind = 'request_managed_bot';
          data = btype ? String(num(btype['id'])) : '';   // R28-K5
        } else if (bt === 'keyboardButtonTypeWebApp') {
          // WebApp/Mini App 按钮 → 应用内 ArkWeb 打开 (与内联键盘 webapp 同链路)
          kind = 'webapp';
          data = btype ? str(btype['url']) : '';   // R28-K5
        }
        row.push({ text: str(b['text']), kind: kind, data: data });
      }
      if (row.length > 0) {
        rows.push(row);
      }
    }
    // 旗标 (is_persistent/resize_keyboard/one_time/is_personal) 与 input_field_placeholder
    // R52 X17: 模型旗标承载已落地 (Models.ets TGReplyMarkup oneTime/isPersistent/resize/
    // inputPlaceholder) — oneTime 供 KeyboardButtonHandler text 分支按旗标分支附
    // replyMarkupRemoveKeyboard 清除 (P3-2 方案, 见 status-094.md); is_personal 暂不承载
    // (多端语义, 维持 P3)。
    // 发送侧语义: one_time 键盘发送后须附 replyMarkupRemoveKeyboard 清除 (同 §5 联动)。
    // 空 rows 也落 {rows: []} 标记 (与无键盘 replyMarkup=undefined 区分, UI 可据此显示提示条)
    msg.replyMarkup = {
      rows: rows,
      oneTime: bool(markup['one_time']),
      isPersistent: bool(markup['is_persistent']),
      resize: bool(markup['resize_keyboard']),
      inputPlaceholder: str(markup['input_field_placeholder']),
    };
  } else if (markupType === 'replyMarkupForceReply' && markup !== undefined) {
    // 强制回复 (Bot API forceReply, td_api.h:27970): {is_personal, input_field_placeholder}。
    // 语义: 输入区显示"回复此消息"提示 (placeholder 作占位文案), 用户发送一条消息后自动解除;
    // 发送时需在 sendMessage 载荷附 replyMarkupForceReply (发送侧联动待办, 见报告 R10-键盘-数据 §5)。
    // 数据层以空 rows + kind:'forceReply' + placeholder 承载 (R11 收尾: Composer.getForceReplyPlaceholder 消费)
    msg.replyMarkup = {
      rows: [], kind: 'forceReply',
      placeholder: str(markup['input_field_placeholder']),
    };
  } else if (markupType === 'replyMarkupRemoveKeyboard') {
    // 移除回复键盘 (Bot API replyKeyboardRemove, td_api.h:27953): {is_personal}。
    // 语义: 清除当前会话回复键盘 — 不写 replyMarkup (undefined=无键盘), 键盘面板按最新消息
    // 的回复键盘状态切换即可隐藏; is_personal=true 仅移除个人键盘 (多端语义), 数据层暂不区分
    // (P3, 见报告 R10-键盘-数据 §5)
  } else if (markupType === 'replyMarkupInlineKeyboard' && markup !== undefined) {
    const rowsRaw = arr(markup['rows']);
    const rows: TGKeyboardButton[][] = [];
    for (const r of rowsRaw) {
      const btnsRaw = arr(r['buttons']);
      const row: TGKeyboardButton[] = [];
      for (const b of btnsRaw) {
        const btype = obj(b['type']);
        const bt = btype ? str(btype['@type']) : '';
        let kind = 'other';
        let data = '';
        let buttonId = 0;   // R31 23-4: LoginUrl 按钮 id (仅 kind='login' 时非 0)
        // 类型名为 inlineKeyboardButtonType* (td_api.tl:3740-3767)
        // (原 keyboardButtonType* 不存在于 1.8.66, 导致全部按钮落 other 分支)。
        // bytes 字段在 TDLib JSON 中直接是 base64 字符串 (tl:7)。
        if (bt === 'inlineKeyboardButtonTypeCallback') {
          kind = 'callback';
          data = btype ? str(btype['data']) : '';   // R28-K5
        } else if (bt === 'inlineKeyboardButtonTypeCallbackWithPassword') {
          kind = 'callback_pwd';
        } else if (bt === 'inlineKeyboardButtonTypeUrl') {
          kind = 'url';
          data = btype ? str(btype['url']) : '';   // R28-K5
        } else if (bt === 'inlineKeyboardButtonTypeLoginUrl') {
          // R31 23-4: LoginUrl 按钮独立 kind='login' (原与 Url 合并, 点击无确认直接开链接)。
          // TDLib 语义 (tl:3742-3743): 点击需先 getLoginUrlInfo(chat_id, message_id, button_id)
          // 判定是否需要用户确认授权 (tl:12790-12794), 报错时按普通 URL 处理;
          // 区别于普通 url: 授权 url 必须系统浏览器打开 (不可经 TGLinkRouter 站内跳转)。
          kind = 'login';
          data = btype ? str(btype['url']) : '';   // R28-K5
          buttonId = btype ? Number(btype['id'] ?? 0) : 0;   // R31 23-4: 按钮 id (getLoginUrlInfo 必传)
        } else if (bt === 'inlineKeyboardButtonTypeSwitchInline') {
          // switch inline (tl:3758): query + target_chat:TargetChat 三变体 (tl:7374-7380) —
          //  - targetChatCurrent → 当前聊天预填 @bot 查询 (Bot API switch_inline_query_current_chat)
          //  - targetChatChosen → 应打开「选择聊天」器后再预填 (Bot API switch_inline_query;
          //    本端无选择器, 降级为直接预填当前聊天, 语义部分可用)
          //  - targetChatInternalLink → 按 internal_link 打开 (tl:7380, 暂未消费)
          // 消费方 KeyboardButtonHandler 'switch' 分支 = 预填输入框 (@bot 内联查询, TGEvent 305);
          // 细分 target_chat 需消费方同步支持 (跨文件, 见 R52 状态文件 F009)
          kind = 'switch';
          data = btype ? str(btype['query']) : '';   // R28-K5
        } else if (bt === 'inlineKeyboardButtonTypeWebApp') {
          // WebApp/Mini App 按钮 → 应用内 ArkWeb 打开 (而非系统浏览器)
          kind = 'webapp';
          data = btype ? str(btype['url']) : '';   // R28-K5
        } else if (bt === 'inlineKeyboardButtonTypeBuy') {
          // 支付按钮 (messageInvoice 场景; 支付表单 getPaymentForm 未实现, UI 明确提示)
          kind = 'buy';
        } else if (bt === 'inlineKeyboardButtonTypeCallbackGame') {
          // 游戏按钮 (messageGame; 点击经 TGEvent.WebAppOpen 打开 https://t.me/<bot>?game=<short_name>,
          // 应用内 WebAppPanel 承载 (38-1/2/3 链路), 见 KeyboardButtonHandler handleKeyboardButton game 分支;
          // 类型名对应 td_api.tl:3755 (F34 勘误: 原错配不存在的 inlineKeyboardButtonTypeGame, 分支恒不可达))
          kind = 'game';
        }
        const btn: TGKeyboardButton = { text: str(b['text']), kind: kind, data: data };
        if (buttonId > 0) {
          btn.id = buttonId;   // R31 23-4: LoginUrl 按钮 id (getLoginUrlInfo 消费)
        }
        row.push(btn);
      }
      if (row.length > 0) {
        rows.push(row);
      }
    }
    if (rows.length > 0) {
      const rm: TGReplyMarkup = { rows: rows };
      msg.replyMarkup = rm;
    }
  }
  return msg;
}

export function mediaTypeLabel(t: MessageType): string {
  switch (t) {
    case MessageType.Photo: return rs('photo', '照片');
    case MessageType.Video: return rs('video', '视频');
    case MessageType.Audio: return rs('audio', '音频');
    case MessageType.Voice: return rs('voice', '语音');
    case MessageType.Document: return rs('file', '文件');
    case MessageType.Sticker: return rs('stickers', '贴纸');
    case MessageType.AnimatedSticker: return rs('stickers', '贴纸');
    case MessageType.Location: return rs('location', '位置');
    case MessageType.Contact: return rs('contacts_title', '联系人');
    case MessageType.Poll: return rs('poll', '投票');
    case MessageType.Call: return rs('calls_title', '通话');
    case MessageType.VideoCall: return rs('video_call', '视频通话');
    // R52 补缺分支: 以下类型 text 恒为空 (通话/游戏/账单/服务消息无正文), 占位标签
    // (消息流 [xx] 占位 / 会话列表摘要 / 回复条) 此前落 default '媒体' 显示错误
    case MessageType.MissedCall: return rs('missed_call', '未接来电');
    // R53 P3: declined_call key 全仓不存在 (en_US 回退中文) → 改用既有 call_declined
    // (commons/core base/en_US string.json 均存在, 值同「已拒接/Declined」, 与 Models.ets:1399 同型)
    case MessageType.DeclinedCall: return rs('call_declined', '已拒接');
    case MessageType.Game: return rs('game', '游戏');
    case MessageType.Invoice: return rs('invoice', '账单');
    case MessageType.Service: return rs('service', '服务消息');
    default: return rs('media', '媒体');
  }
}

/** Inline bot 结果 → 视图 (自 R16 拆分: P4-3b 迁入本文件后随 P4-2 fillContent 拆分一度丢失,
 *  R16 reg-08 复核恢复 — 全仓唯一消费方 Composer.tdInlineResultsToView, 逻辑逐字保留)
 *  ⚠️ queryId 必须 String(inline_query_id) 原样字符串 — TDLib JSON 层 int64 以字符串序列化,
 *     Number() 强转会 2^53 精度丢失 (发送 400)。
 *  仅提取发送所需 (id=result_id) 与预览所需 (内嵌对象 thumbnail.file.id), 其余字段忽略。 */
export function tdInlineResultsToView(res: Record<string, Object>): InlineQueryResultsView {
  const view: InlineQueryResultsView = {
    queryId: String(res['inline_query_id'] ?? ''),
    buttonText: '',
    items: [],
    nextOffset: String(res['next_offset'] ?? ''),
  };
  const btn = obj(res['button']);
  if (btn) {
    view.buttonText = str(btn['text']);
  }
  const results = arr(res['results']);
  for (const r of results) {
    // 剥离 inlineQueryResult 前缀 → 短名 (TGInlineBotPanel.typeIcon 按 'photo'/'sticker'/... 分派, tl:7526+)
    const rawType = tdType(r);
    const type = rawType.startsWith('inlineQueryResult')
      ? rawType.substring('inlineQueryResult'.length).toLowerCase() : rawType;
    const item: InlineBotItem = {
      type: type,
      id: str(r['id']),
      title: str(r['title']),
      description: str(r['description']),
      thumbFileId: 0,
      thumbUrl: str(r['thumbnail_url']),
      thumbPath: '',
    };
    // 文章类等结果的顶层 thumbnail:thumbnail 对象 (tl:7526) — 无内嵌媒体时的缩略图来源
    const rthumb = obj(r['thumbnail']);
    if (rthumb) {
      const rfile = obj(rthumb['file']);
      if (rfile) item.thumbFileId = num(rfile['id']);
    }
    // 从内嵌媒体对象提取缩略图 file.id: photo.thumbnail / sticker.thumbnail / animation.thumbnail / document.thumbnail
    const mediaKeys = ['photo', 'sticker', 'animation', 'document', 'video', 'audio', 'voice_note'];
    for (const k of mediaKeys) {
      const media = obj(r[k]);
      if (media) {
        const thumb = obj(media['thumbnail']);
        if (thumb) {
          const file = obj(thumb['file']);
          if (file) {
            item.thumbFileId = num(file['id']);
          }
        }
        break;
      }
    }
    // 38-8: inlineQueryResultGame (td_api.h:12187) — 无顶层 title/thumbnail, 标题与缩略图
    // 均内嵌于 game 对象 (td_api.h:10470-10495: id/short_name/title/text/description/photo/animation):
    // title 取 game.title (顶层 title 为空时回填, 网格不再显示类型标签), 缩略图取
    // game.photo.sizes 最小可用 (thumbFromSizes, 与 messageGame mapper 同源), 无 photo 时
    // game.animation.thumbnail.file.id 兜底 (td_api.h 同结构, 消费侧 TGInlineBotPanel 通用下载)
    const rgame = obj(r['game']);
    if (rgame) {
      if (item.title.length === 0) {
        item.title = str(rgame['title']);
      }
      const rphoto = obj(rgame['photo']);
      if (rphoto) {
        item.thumbFileId = thumbFromSizes(arr(rphoto['sizes']));
      } else {
        const ranim = obj(rgame['animation']);
        if (ranim) {
          const rthumb = obj(ranim['thumbnail']);
          if (rthumb) {
            const rfile = obj(rthumb['file']);
            if (rfile) {
              item.thumbFileId = num(rfile['id']);
            }
          }
        }
      }
    }
    view.items.push(item);
  }
  return view;
}

// ==================== FIX-39c: 赞助消息 (sponsoredMessage) 映射 ====================

/** 赞助消息渲染引用 (FIX-39c): tdSponsoredMessageToTGMessage 映射 TDLib sponsoredMessage
 * (td_api.h:30672-30696) 后在 TGMessage 上附加的赞助字段。Models.ets 超本 FIX 所有权,
 * 赞助字段以运行时附加属性承载 (sponsoredRefOf 读取, Record 断言与 TdAccess 同范式) —
 * 普通消息无此属性, 消息流渲染行为逐字节不变。
 * 消费契约: 数据层调 getChatSponsoredMessages (td_api.h:48610) 得到 sponsoredMessages
 * (td_api.h:30700: messages + messages_between), 逐条调本函数映射为 TGMessage, 按
 * messages_between 间隔插入消息流列表; 渲染宿主 MessageRowContent 检测 sponsoredRefOf
 * 渲染赞助卡片 (含「举报广告」菜单, 载荷 message_id 即 sponsoredMessage.message_id)。 */
export interface TGSponsoredRef {
  /** sponsoredMessage.message_id (td_api.h:30678; 会话内唯一, reportChatSponsoredMessage 载荷) */
  messageId: number;
  /** sponsoredMessage.can_be_reported (td_api.h:30680; false → 隐藏「举报广告」菜单项) */
  canBeReported: boolean;
  /** sponsoredMessage.sponsor.url (td_api.h:321; 行动按钮点击打开的广告链接) */
  sponsorUrl: string;
  /** sponsoredMessage.title (td_api.h:30683; 广告标题, 卡片头部标题) */
  title: string;
  /** sponsoredMessage.button_text (td_api.h:30684; 行动按钮文案) */
  buttonText: string;
  /** sponsoredMessage.additional_info (td_api.h:30687; 「关于广告」弹窗内容) */
  additionalInfo: string;
  /** sponsoredMessage.accent_color_id (td_api.h:30685; 主题色 id, 主题色表未映射, 预留) */
  accentColorId: number;
  /** advertisementSponsor.photo 最大尺寸本地路径 (td_api.h:322; 空=未下载, 卡片不显示缩略图) */
  sponsorPhotoPath: string;
  /** advertisementSponsor.photo 文件 id (未下载时经 MediaStore 下载; 0=无) */
  sponsorPhotoFileId: number;
}

/** 赞助引用读取 (FIX-39c): 从 TGMessage 提取映射器附加的赞助引用 (无则 undefined;
 *  Record 断言读取, 与 TdAccess 访问 TDLib JSON 同范式) */
export function sponsoredRefOf(m: TGMessage): TGSponsoredRef | undefined {
  const v = msgRecord(m)['sponsoredRef'];
  return v === undefined ? undefined : (v as TGSponsoredRef);
}

/** sponsoredMessage JSON → TGMessage (FIX-39c; 载荷 td_api.h:30672-30696):
 *  - id = message_id (举报载荷同源, 会话内唯一)
 *  - date 置 0: sponsoredMessage 无 date 字段 (服务端按展示时机投放) — createDefaultMessage
 *    的当前时间戳会误导; 卡片布局自含头部, 不消费行级时间 (formatClock(0)=空串)
 *  - content (MessageContent) 经 fillContent 复用既有媒体/文本映射 (与 message.content
 *    同构: messageText→text / messagePhoto→mediaUrl+mediaCaption 等)
 *  - 附加 sponsoredRef (渲染宿主经 sponsoredRefOf 读取) */
export function tdSponsoredMessageToTGMessage(raw: Record<string, Object>, chatId: number): TGMessage {
  const msg = createDefaultMessage(chatId, '', false);
  msg.id = num(raw['message_id']);
  msg.date = 0;
  fillContent(msg, obj(raw['content']));
  const sponsor = obj(raw['sponsor']);
  const sponsorPhoto = sponsor ? obj(sponsor['photo']) : undefined;
  const spSize = sponsorPhoto ? sizeFromSizes(arr(sponsorPhoto['sizes'])) : undefined;
  msgRecord(msg)['sponsoredRef'] = {
    messageId: msg.id,
    canBeReported: bool(raw['can_be_reported']),
    sponsorUrl: sponsor ? str(sponsor['url']) : '',
    title: str(raw['title']),
    buttonText: str(raw['button_text']),
    additionalInfo: str(raw['additional_info']),
    accentColorId: num(raw['accent_color_id']),
    sponsorPhotoPath: spSize !== undefined ? spSize.path : '',
    sponsorPhotoFileId: spSize !== undefined ? spSize.fileId : 0,
  } as TGSponsoredRef;
  return msg;
}

// TDLib 消息内容映射: Other 域 (自 R16 拆分 P4-2: 原 Media.ets fillContent 的 messageText/
// messageBigEmoji/messageSticker/messageAnimatedEmoji/messageDice/messageLocation/messageContact/
// messagePoll/messageCall/messageVenue/messageLiveLocation/messageGame/messageInvoice/messagePaidMedia
// 分支、全部服务型消息分支与未知类型兜底整体下沉为 fillOtherContent 单入口)
// 共享 TDLib JSON 访问器/文件工具自 content/TdAccess.ets 引入 (行为与原文件逐字节一致);
// tdEntitiesToTGEntities/firstQuoteCollapsed 自 mapper/RichText.ets 引入。
import { TGMessage, MessageType, TGPollOption, TGDice, TGDiceSlotPart, TGServiceTextSeg } from '../../../model/Models';
import {
  str, num64, num, bool, obj, arr, tdType, fileToLocalPath, fileIdOf, diceStickerOf, isSlotMachineDice,
  thumbFromSizes, thumbSizeFromSizes, senderRefsOf, formatAmount, currencyLabel, TDSenderRef,
} from './TdAccess';
import { tdEntitiesToTGEntities, firstQuoteCollapsed } from '../RichText';
import { rs } from '../../ResText';
import { isBigEmojiMessage } from '../../../data/EmojiParser';

/**
 * 服务消息文本双轨 (R49 F90): 到达时烘入文本到 msg.text (通知/复制/会话预览等非渲染路径维持
 * 到达时语言) + 保存模板段到 msg.serviceText (历史区渲染路径经 resolveServiceText 按当前语言
 * 重取词 — 语言切换后已缓存/已渲染的服务消息不滞留旧语言, R48 B20-1)。
 * 模板段 literal 语义 = rs 回退 (资源缺失原样返回, 与 rs() 行为一致); key 空串段为字面量
 * (拼接服务端数据, 如话题名/管理员评论)。
 */
function bakeServiceText(msg: TGMessage, segs: TGServiceTextSeg[]): void {
  msg.serviceText = segs;
  msg.text = resolveServiceText(segs, rs);
}

/** 模板段 → 文本: key 非空段按 rsFn 取词 (资源缺失回退 literal), key 空串段拼接字面量。
 *  烘入侧 (mapper bakeServiceText) 与渲染侧 (serviceText/通话状态) 共用, 格式化单点。
 *  导出经 Index 桶 (R49 F90, 渲染侧 @tgoh/core 消费) */
export function resolveServiceText(segs: TGServiceTextSeg[],
  rsFn: (key: string, fallback: string, ...args: Array<string | number>) => string): string {
  let text = '';
  for (const s of segs) {
    text += s.key.length > 0 ? rsFn(s.key, s.literal, ...s.args) : s.literal;
  }
  return text;
}

/**
 * 其余内容类型 → TGMessage 媒体字段填充 (自 R16 拆分: 原 Media.ets fillContent 除
 * photo/video/videoNote/animation/audio/voiceNote/document 外全部分支, 逐字迁移)。
 * 消费方: Media.ets fillContent 的 default 分支 (messageService action 分发亦经此)。
 */
export function fillOtherContent(msg: TGMessage, content: Record<string, Object>): void {
  const ctype = str(content['@type']);
  switch (ctype) {
    case 'messageText': {
      const text = obj(content['text']);
      msg.text = text ? str(text['text']) : '';
      // R40 FIX-12: messageBigEmoji 本地兜底 — 本地 TDLib (1.8.66) 及官方各版本 td_api.tl
      // 均无 messageBigEmoji 内容类型 (核对见 report-R40-fix-12.md §二), 纯 emoji 文本以
      // messageText 到达; 全文本仅含 1-2 个 emoji 段且无其他字符 → isBigEmoji。
      // 消费链: MessageRowContent.ets:237 M2 分支 → StickerBubble BIG_EMOJI_SIZE 大字号渲染;
      // updateMessageContent reparse (History.ets:3223) 经 mapper 回填自动一致。
      msg.isBigEmoji = isBigEmojiMessage(msg.text);
      msg.entities = text ? tdEntitiesToTGEntities(arr(text['entities'])) : [];
      // M4: 消息级引用块折叠态 (首个可展开引用块 is_collapsed; 无则 undefined, 渲染侧按实体类型兜底折叠)
      msg.quoteCollapsed = text ? firstQuoteCollapsed(arr(text['entities'])) : undefined;
      break;
    }
    case 'messageBigEmoji': {
      // 大 emoji 消息 (防御分支: TDLib 1.8.66 无此内容类型, 纯 emoji 文本到达时为 messageText; 见 td_api.tl 核对)。
      // 若上游引入后置标志位, UI 按大字号渲染 (M2); 当前版本大 emoji 检测需 UI 层纯 emoji 文本兜底。
      msg.isBigEmoji = true;
      const text = obj(content['text']);
      msg.text = text ? str(text['text']) : '';
      msg.entities = text ? tdEntitiesToTGEntities(arr(text['entities'])) : [];
      // M4: 消息级引用块折叠态 (首个可展开引用块 is_collapsed; 无则 undefined, 渲染侧按实体类型兜底折叠)
      msg.quoteCollapsed = text ? firstQuoteCollapsed(arr(text['entities'])) : undefined;
      break;
    }
    case 'messageSticker': {
      msg.mediaType = MessageType.Sticker;
      msg.isMedia = true;
      const st = obj(content['sticker']);
      if (st) {
        msg.stickerEmoji = str(st['emoji']);
        msg.mediaWidth = num(st['width']);
        msg.mediaHeight = num(st['height']);
        const sf = obj(st['sticker']);
        msg.mediaUrl = sf ? fileToLocalPath(sf) : '';
        const sfid = sf ? num(sf['id']) : 0;
        // 格式路由: tgs→rlottie, webm→视频播放, webp→Image。
        // 之前 webm 也被标为 AnimatedSticker 交给 rlottie → 白屏。
        // format 为 StickerFormat 多态对象 (tl:403), 取其 @type; 旧版字符串值兜底
        const fmt = obj(st['format']);
        const format = fmt ? str(fmt['@type']) : str(st['format']);
        msg.stickerFormat = format === 'stickerFormatTgs' ? 'tgs'
          : (format === 'stickerFormatWebm' ? 'webm' : 'webp');
        if (sfid > 0) {
          msg.mediaFileRef = {
            photoId: 0n, documentId: 0n, accessHash: 0n, fileReference: new Uint8Array(0),
            dcId: 0, size: sf ? num(sf['expected_size']) : 0,
            mimeType: msg.stickerFormat === 'webp' ? 'image/webp'
              : (msg.stickerFormat === 'tgs' ? 'application/x-tgsticker' : 'video/webm'),
            thumbSize: '', fileName: '',
            width: num(st['width']), height: num(st['height']), tdFileId: sfid,
          };
        }
        // webm 动画贴纸: 走视频播放链路 (StickerBubble 内分派), 不交给 rlottie
        if (msg.stickerFormat === 'tgs' || msg.stickerFormat === 'webm') {
          msg.mediaType = MessageType.AnimatedSticker;
        }
        // 缩略图 file id (webm 封面用; TGS 是矢量无需封面)
        const stThumb = obj(st['thumbnail']);
        if (stThumb) {
          msg.thumbFileId = fileIdOf(obj(stThumb['file']));
        }
      }
      break;
    }
    case 'messageAnimatedEmoji': {
      // 大表情动画 → 渲染为贴纸动画 (tdesktop: dice/🎲/🎯 等大动画 emoji)
      // content.animated_emoji.sticker 包含完整贴纸信息 (file_id, format, width, height)
      const animEmoji = obj(content['animated_emoji']);
      const sticker = animEmoji ? obj(animEmoji['sticker']) : undefined;
      if (sticker) {
        msg.mediaType = MessageType.AnimatedSticker;
        msg.stickerEmoji = str(content['emoji']);
        msg.text = '';
        const sSticker = obj(sticker['sticker']);
        const sfid = sSticker ? num(sSticker['id']) : 0;
        // format 为 StickerFormat 多态对象 (tl:403), 取其 @type; 旧版字符串值兜底
        const fmt = obj(sticker['format']);
        const format = fmt ? str(fmt['@type']) : str(sticker['format']);
        msg.stickerFormat = format === 'stickerFormatTgs' ? 'tgs'
          : (format === 'stickerFormatWebm' ? 'webm' : 'webp');
        if (sfid > 0) {
          msg.mediaFileRef = {
            photoId: 0n, documentId: 0n, accessHash: 0n, fileReference: new Uint8Array(0),
            // expected_size 在 file 对象上 (tl:1055), fileLocal 无此字段
            dcId: 0, size: sSticker ? num(sSticker['expected_size']) : 0,
            mimeType: msg.stickerFormat === 'tgs' ? 'application/x-tgsticker'
              : (msg.stickerFormat === 'webm' ? 'video/webm' : 'image/webp'),
            thumbSize: '', fileName: '',
            width: num(sticker['width']), height: num(sticker['height']), tdFileId: sfid,
          };
        }
        msg.mediaWidth = num(sticker['width']);
        msg.mediaHeight = num(sticker['height']);
        // 缩略图
        const thumb = obj(sticker['thumbnail']);
        if (thumb) {
          const thumbFile = obj(thumb['file']);
          if (thumbFile) {
            msg.thumbFileId = num(thumbFile['id']);
            msg.miniThumbUri = fileToLocalPath(thumbFile);
          }
        }
      } else {
        // 降级: 无贴纸信息 → 纯文本
        msg.mediaType = MessageType.Text;
        msg.text = str(content['emoji']);
      }
      break;
    }
    case 'messageDice': {
      // 骰子/彩蛋表情 (tl:5157 value/emoji/initial_state/final_state/success_animation_frame_number)。
      // TDLib 已内嵌完整 DiceStickers, 无需 getStickerSet: initial_state=滚动动画, final_state=结果动画。
      // 结构化写入 msg.dice 供 DiceBubble 动画展示 (M1); text 保留 "emoji 点数" 作渲染兜底。
      fillDice(msg, content, false);
      break;
    }
    case 'messageStakeDice': {
      // stake dice (tl:5158 value/stake_gram_amount/prize_gram_amount + initial/final_state;
      // 无 emoji/success_animation_frame_number 字段 → emoji 固定 🎰)。
      // R18B 38-5: 结构化 dice 含押注/奖金 (nanoTON) + 老虎机五贴纸, DiceBubble 组合渲染 + 金额展示。
      fillDice(msg, content, true);
      break;
    }
    case 'messageLocation': {
      msg.mediaType = MessageType.Location;
      msg.isMedia = true;
      const loc = obj(content['location']);
      if (loc) {
        // 坐标直接 num 拼接 (0 也是合法值); emoji 前缀由 TGLocationCard 的 SymbolGlyph 承担, 避免双显
        msg.text = String(num(loc['latitude'])) + ', ' + String(num(loc['longitude']));
        // 结构化坐标供 F02c 地图卡片复用 (避免 UI 层再解析 text 逗号分隔串)
        msg.mediaLatitude = num(loc['latitude']);
        msg.mediaLongitude = num(loc['longitude']);
      }
      break;
    }
    case 'messageContact': {
      msg.mediaType = MessageType.Contact;
      msg.isMedia = true;
      const c = obj(content['contact']);
      if (c) {
        const name = (str(c['first_name']) + ' ' + str(c['last_name'])).trim();
        const phone = str(c['phone_number']);
        // 补手机号 (此前仅姓名); emoji 前缀由 TGContactCard 的 SymbolGlyph 承担, 避免双显
        msg.text = phone.length > 0 ? name + '\n📞 ' + phone : name;
        // 结构化联系人字段 (tl:1062 contact{phone_number,first_name,last_name,vcard,user_id}; user_id=0 表示未注册用户)
        msg.mediaContactUserId = num(c['user_id']);
        msg.mediaContactPhone = phone;
        msg.mediaContactVcard = str(c['vcard']);
      }
      break;
    }
    case 'messagePoll': {
      msg.mediaType = MessageType.Poll;
      msg.isMedia = true;
      const poll = obj(content['poll']);
      if (poll) {
        const q = obj(poll['question']);
        const questionText: string = q ? str(q['text']) : rs('poll', '投票');
        const optionsRaw = poll['options'] as Object[] | undefined;
        const totalVoters = num(poll['total_voter_count']);
        const isClosed = bool(poll['is_closed']);
        const closeDate = num(poll['close_date']);   // tl:711 自动关闭时间戳 (Unix 秒); 0=无
        // tl:711 can_see_results: 当前用户能否查看结果 — 隐藏结果投票封口前仅创建者
        // true, 其余用户 false (TDLib 同时清零选项票数, PollManager.cpp:782-787);
        // 普通投票投票后服务端翻 true。接收侧无 hide_results_until_closes 字段,
        // 隐藏结果判定即 can_see_results=false + 限时 (隐藏结果投票必为限时)
        const canSeeResults = bool(poll['can_see_results']);
        const pollType = obj(poll['type']);
        const typeStr: string = pollType ? str(pollType['@type']) : '';
        // PollType 仅 pollTypeRegular/pollTypeQuiz (tl:468/475);
        // 匿名=poll.is_anonymous 顶层字段, 多选=poll.allows_multiple_answers 顶层 (tl:711)
        const isAnonymous = bool(poll['is_anonymous']);
        const isQuiz = typeStr === 'pollTypeQuiz';
        const isMultiple = bool(poll['allows_multiple_answers']);
        const correctIds = isQuiz && pollType ? (pollType['correct_option_ids'] as Object[] | undefined) : undefined;
        // 16-16: 多正确项全量解析 (空数组=非 quiz 或未揭晓); TDLib 侧该数组非空且严格递增
        const correctOptionIds: number[] = [];
        if (correctIds !== undefined && Array.isArray(correctIds)) {
          for (const cid of correctIds) {
            const ci = num(cid);
            if (ci >= 0) correctOptionIds.push(ci);
          }
        }
        // explanation 属于 pollTypeQuiz (tl:475), poll 顶层无 explanation
        const explanationObj = isQuiz && pollType ? obj(pollType['explanation']) : undefined;
        const explanation: string = explanationObj ? str(explanationObj['text']) : '';
        // 结构化 TGPoll (供 MediaBubble 交互式投票 UI)
        const opts: TGPollOption[] = [];
        const chosenIds: number[] = [];
        if (optionsRaw && Array.isArray(optionsRaw)) {
          for (let i = 0; i < (optionsRaw as Object[]).length; i++) {
            const opt = (optionsRaw as Object[])[i] as Record<string, Object>;
            const optText = obj(opt['text']);
            const optStr: string = optText ? str(optText['text']) : '?';
            // 字段名 voter_count (tl:456), 非 vote_count; 需真机验证实际链接 TDLib 版本
            const voterCount = num(opt['voter_count']);
            const isChosen = bool(opt['is_being_chosen']) || bool(opt['is_chosen']);
            const isCorrect = correctOptionIds.indexOf(i) >= 0;
            // 选项 id (tl:456 id:string, deletePollOption/getPollOptionProperties 载荷; 创建即分配, 16-9b 选项菜单消费)
            const optId: string = str(opt['id']);
            // 添加者 (tl:454 author:MessageSender 单对象; 创建即存在的选项为 null → 空数组; 16-9b「由 X 添加」信息行消费)
            const authorRefs: TDSenderRef[] = [];
            const authorRaw = obj(opt['author']);
            if (authorRaw) {
              const at = str(authorRaw['@type']);
              if (at === 'messageSenderUser') {
                authorRefs.push({ senderType: at, senderId: num(authorRaw['user_id']) });
              } else if (at === 'messageSenderChat') {
                authorRefs.push({ senderType: at, senderId: num(authorRaw['chat_id']) });
              }
            }
            // 选项级 recent_voter_ids (tl:456; 仅非匿名且结果可见时有值), 挂载到新建选项对象 (R6-04: 原挂原始记录恒丢)
            opts.push({
              text: optStr,
              voterCount: voterCount,
              isChosen: isChosen,
              isCorrect: isCorrect,
              recentVoterIds: senderRefsOf(opt['recent_voter_ids']),
              id: optId,
              authorRefs: authorRefs,
            });
            if (isChosen) chosenIds.push(i);
          }
        }
        // 限制字段 (tl:711/703-704): members_only/country_codes 为投票白名单; vote_restriction_reason (tl:494-511) 非空即当前用户不可投票
        // 六变体: Closed(494)/YetUnsent(497)/Scheduled(500) 无字段; CountryRestricted(504) 带 country_code; MembershipRequired(507) 带 chat_id; Other(510) 无字段
        const membersOnly = bool(poll['members_only']);
        const countryRaw = poll['country_codes'] as Object[] | undefined;
        const countryCodes: string[] = [];
        if (countryRaw !== undefined && Array.isArray(countryRaw)) {
          for (const cc of countryRaw) countryCodes.push(str(cc));
        }
        let restrictionReason: string = '';      // ''=当前用户可投票; 否则为 tl:494-511 变体 @type
        let restrictionCountry: string = '';     // pollVoteRestrictionReasonCountryRestricted.country_code (tl:504)
        let restrictionChatId: number = 0;       // pollVoteRestrictionReasonMembershipRequired.chat_id (tl:507)
        const vr = obj(poll['vote_restriction_reason']);
        if (vr) {
          restrictionReason = str(vr['@type']);
          if (restrictionReason === 'pollVoteRestrictionReasonCountryRestricted') {
            restrictionCountry = str(vr['country_code']);
          } else if (restrictionReason === 'pollVoteRestrictionReasonMembershipRequired') {
            restrictionChatId = num(vr['chat_id']);
          }
        }
        // R49 F26: 附媒体/描述接收侧 (tl:5167 messagePoll.description/media; 创建侧
        // TGPollComposer 支持 description + inputPollMediaPhoto, 接收侧补齐渲染)。
        // description 为 formattedText 纯文本; media 为 PollMedia 多态 (tl:5028-5057 共 9 子类,
        // 创建侧仅支持图片 → 只映射 pollMediaPhoto (tl:5043, photo+video 双字段) 的 photo 缩略图,
        // 其余子类 (animation/audio/document/link/location/sticker/venue/video) 保持空, 不渲染)
        const pollDescObj = obj(content['description']);
        const pollDescription: string = pollDescObj ? str(pollDescObj['text']) : '';
        const pollMedia = obj(content['media']);
        let pollMediaKind: string = '';
        let pollMediaUrl: string = '';
        let pollMediaFileId: number = 0;
        let pollMediaWidth: number = 0;
        let pollMediaHeight: number = 0;
        if (pollMedia) {
          pollMediaKind = str(pollMedia['@type']);
          if (pollMediaKind === 'pollMediaPhoto') {
            const pphoto = obj(pollMedia['photo']);
            if (pphoto) {
              // 缩略图链路与消息照片一致 (thumbSizeFromSizes: s<m<x<y<w 优先级, path 仅已下载完成非空)
              const thumb = thumbSizeFromSizes(arr(pphoto['sizes']));
              pollMediaUrl = thumb.path;
              pollMediaFileId = thumb.fileId;
              pollMediaWidth = thumb.width;
              pollMediaHeight = thumb.height;
            }
          }
        }
        msg.poll = {
          // poll id 为 int64 (JSON 字符串), 原样保留 (String(num()) 恒得 "0" → 投票实时更新比对失效)
          id: str(poll['id']),
          question: questionText,
          options: opts,
          totalVoters: totalVoters,
          isClosed: isClosed,
          canSeeResults: canSeeResults,
          isPublic: !isAnonymous,
          isMultipleChoice: isMultiple,
          isQuiz: isQuiz,
          correctOptionIds: correctOptionIds,
          explanation: explanation,
          chosenOptionIds: chosenIds,
          // J-04 PC_12 模型补齐 (tl:711/456/494-511): close_date/recent_voter_ids/限制字段,
          // 类型化字段直接赋值 (F02a 已同步 TGPoll 接口, 替代原 pollExt 扩展键挂载)
          closeDate: closeDate,
          recentVoterIds: senderRefsOf(poll['recent_voter_ids']),
          membersOnly: membersOnly,
          countryCodes: countryCodes,
          restrictionReason: restrictionReason,
          restrictionCountry: restrictionCountry,
          restrictionChatId: restrictionChatId,
          // R49 F26: 附媒体/描述接收侧 (tl:5167; 创建侧 TGPollComposer 描述/附媒体对齐,
          // 消费方 TGPollBubble 头部渲染描述 + 媒体缩略图)
          description: pollDescription,
          mediaKind: pollMediaKind,
          mediaUrl: pollMediaUrl,
          mediaFileId: pollMediaFileId,
          mediaWidth: pollMediaWidth,
          mediaHeight: pollMediaHeight,
        };
        // 消费方 (倒计时/最近投票者头像行/限制 toast) 见 REMAINING_GAPS PC_12 #13/#8/#25。
        // 兼容文本预览 (无交互 UI 时降级显示); R49 F25: 隐藏期 (封口前非创建者) 不下发
        // 百分比, 与交互视图一致 (TDLib 已清零票数, 附百分比反而误导)
        const resultsHidden = !isClosed && !canSeeResults && closeDate > 0;
        let pollText: string = (isAnonymous ? '🗳 ' : '📊 ') + questionText + '\n';
        if (pollDescription.length > 0) pollText += pollDescription + '\n';
        for (let i = 0; i < opts.length; i++) {
          pollText += (opts[i].isChosen ? '✓ ' : '○ ') + opts[i].text;
          if (!resultsHidden && opts[i].voterCount > 0 && totalVoters > 0) {
            pollText += '  ' + Math.round((opts[i].voterCount / totalVoters) * 100) + '%';
          }
          pollText += '\n';
        }
        if (isClosed) pollText += rs('svc_poll_ended', '(已结束) ');
        pollText += totalVoters + rs('svc_poll_votes', ' 人投票');
        msg.text = pollText;
      }
      break;
    }
    case 'messageCall': {
      // 通话状态按 discard_reason (tl:5203/6882-6897) 精确映射, 替代"呼入且时长 0"猜测:
      //   Missed→未接(📵 红)、Declined→拒接(DeclinedCall 独立媒体类型, 蓝色 📵, 非红色分支)、HungUp→正常挂断、
      //   Disconnected→断线结束、UpgradeToGroupCall→升级群组通话, 后三者均为正常通话
      //   兼容: callDiscardReasonEmpty 或 discard_reason 缺失(旧 TDLib) → 现时长近似
      const isVideo = bool(content['is_video']);
      const callDuration = num(content['duration']);
      const discardType = tdType(content['discard_reason']);
      let isMissed: boolean = false;
      let isDeclined: boolean = false;
      if (discardType === 'callDiscardReasonMissed') {
        // 通话开始前结束: 呼出方取消或对方未接 → 未接来电
        isMissed = true;
      } else if (discardType === 'callDiscardReasonDeclined') {
        // 通话开始前被对方拒接 → DeclinedCall (独立媒体类型, 蓝色 📵, 非未接红色分支)
        isMissed = true;
        isDeclined = true;
      } else if (discardType !== 'callDiscardReasonHungUp'
        && discardType !== 'callDiscardReasonDisconnected'
        && discardType !== 'callDiscardReasonUpgradeToGroupCall') {
        // Empty/缺失 → 保持向后兼容: 呼入且时长 0 近似未接 (MediaBubble 📵 红色分支)
        isMissed = !msg.isOutgoing && callDuration === 0;
      }
      msg.mediaType = isDeclined ? MessageType.DeclinedCall : (isMissed ? MessageType.MissedCall : (isVideo ? MessageType.VideoCall : MessageType.Call));
      msg.isMedia = true;
      // R49 F90: 通话标签文案存模板 (渲染时按当前语言重取词 — 历史区不滞留旧语言, R48 B20-1);
      // msg.text 仍烘入到达时文本 (通知/复制/预览兜底)
      bakeServiceText(msg, [{ key: isDeclined ? 'svc_call_declined' : (isMissed ? 'svc_call_missed' : (isVideo ? 'svc_call_video' : 'svc_call_voice')),
        literal: isDeclined ? '📵 已拒接' : (isMissed ? '📵 未接来电' : (isVideo ? '📹 视频通话' : '📞 通话')), args: [] }]);
      msg.mediaDuration = callDuration;
      // 状态文案 (M22): 出站且 discard_reason=Missed (拨出后取消/对方未接) → '已取消', 修正原"红未接"误判;
      // 其余按现有文案逻辑 (不带 emoji, 图标由 UI 层承担); R49 F90: 存 callStatusKey 模板供渲染时重取词
      if (msg.isOutgoing && discardType === 'callDiscardReasonMissed') {
        msg.callStatusKey = 'svc_call_cancelled';
        msg.callStatusText = rs('svc_call_cancelled', '已取消');
      } else if (isDeclined) {
        msg.callStatusKey = 'svc_call_declined_plain';
        msg.callStatusText = rs('svc_call_declined_plain', '已拒接');
      } else if (isMissed) {
        msg.callStatusKey = 'svc_call_missed_plain';
        msg.callStatusText = rs('svc_call_missed_plain', '未接来电');
      } else {
        msg.callStatusKey = isVideo ? 'video_call' : 'calls_title';
        msg.callStatusText = isVideo ? rs('video_call', '视频通话') : rs('calls_title', '通话');
      }
      break;
    }
    case 'messageVideoChatStarted': {
      // td_api.h:19202 group_call_id:int32 — 语音聊天/直播开始服务消息
      // FIX-37c: 标记 serviceAction + groupCallId → MessageRow 点击路由 → GroupCallPanel 加入
      msg.mediaType = MessageType.Service;
      msg.serviceAction = 'video_chat_started';
      msg.groupCallId = num(content['group_call_id']);
      // R49 F90: 模板存 serviceText, 渲染时按当前语言重取词 (msg.text 由 bakeServiceText 烘入)
      bakeServiceText(msg, [{ key: 'svc_call_started', literal: '📹 通话开始', args: [] }]);
      break;
    }
    case 'messageVideoChatEnded': {
      // td_api.h:19219 duration:int32 — 通话结束 (无 group_call_id, 无加入语义, 不可点击)
      msg.mediaType = MessageType.Service;
      msg.serviceAction = 'video_chat_ended';
      // R49 F90: 模板存 serviceText, 渲染时按当前语言重取词
      bakeServiceText(msg, [{ key: 'svc_call_ended', literal: '📹 通话结束', args: [] }]);
      break;
    }
    case 'messageChatChangeTitle': {
      msg.mediaType = MessageType.Service;
      msg.serviceAction = 'chat_change_title';
      msg.serviceTitle = str(content['title']);
      // R49 F90: 模板存 serviceText, 渲染时按当前语言重取词
      bakeServiceText(msg, [{ key: 'svc_chat_title_changed', literal: '修改了群名', args: [] }]);
      break;
    }
    case 'messageChatAddMembers': {
      msg.mediaType = MessageType.Service;
      msg.serviceAction = 'chat_add_members';
      const ids = content['member_user_ids'] as Object[];
      if (Array.isArray(ids)) {
        msg.serviceActors = ids.map((v: Object): number => num(v));
      }
      // R49 F90: 模板存 serviceText, 渲染时按当前语言重取词
      bakeServiceText(msg, [{ key: 'svc_member_added', literal: '将成员添加到群组', args: [] }]);
      break;
    }
    case 'messageChatDeleteMember': {
      msg.mediaType = MessageType.Service;
      msg.serviceAction = 'chat_delete_member';
      msg.serviceActors = [num(content['user_id'])];
      // R49 F90: 模板存 serviceText, 渲染时按当前语言重取词
      bakeServiceText(msg, [{ key: 'svc_member_removed', literal: '将成员移出群组', args: [] }]);
      break;
    }
    case 'messageChatJoinByLink': {
      msg.mediaType = MessageType.Service;
      msg.serviceAction = 'chat_join_by_link';
      // R49 F90: 模板存 serviceText, 渲染时按当前语言重取词
      bakeServiceText(msg, [{ key: 'svc_joined_by_link', literal: '通过链接加入群组', args: [] }]);
      break;
    }
    case 'messageChatJoinByRequest': {
      msg.mediaType = MessageType.Service;
      msg.serviceAction = 'chat_join_by_request';
      // R49 F90: 模板存 serviceText, 渲染时按当前语言重取词
      bakeServiceText(msg, [{ key: 'svc_join_request', literal: '申请加入群组', args: [] }]);
      break;
    }
    case 'messageBasicGroupChatCreate': {
      msg.mediaType = MessageType.Service;
      msg.serviceAction = 'basic_group_chat_create';
      msg.serviceTitle = str(content['title']);
      // R49 F90: 模板存 serviceText, 渲染时按当前语言重取词
      bakeServiceText(msg, [{ key: 'svc_group_created', literal: '创建了群组', args: [] }]);
      break;
    }
    case 'messagePinMessage': {
      msg.mediaType = MessageType.Service;
      msg.serviceAction = 'pin_message';
      // 被置顶消息 id (tl:5175 message_id:int64, JSON 为字符串 → num64; 0=缺失) (M24)
      msg.pinnedMessageId = num64(content['message_id']);
      // R49 F90: 模板存 serviceText, 渲染时按当前语言重取词
      bakeServiceText(msg, [{ key: 'svc_message_pinned', literal: '置顶了一条消息', args: [] }]);
      break;
    }
    case 'messageChatChangePhoto': {
      // 类型名修正 (原 messageChatSetPhoto 非 TDLib 类型, 永远落 default)
      msg.mediaType = MessageType.Service;
      msg.serviceAction = 'chat_set_photo';
      // R49 F90: 模板存 serviceText, 渲染时按当前语言重取词
      bakeServiceText(msg, [{ key: 'svc_photo_changed', literal: '更改了群组照片', args: [] }]);
      break;
    }
    case 'messageChatDeletePhoto': {
      msg.mediaType = MessageType.Service;
      msg.serviceAction = 'chat_delete_photo';
      // R49 F90: 模板存 serviceText, 渲染时按当前语言重取词
      bakeServiceText(msg, [{ key: 'svc_photo_removed', literal: '删除了群组照片', args: [] }]);
      break;
    }
    case 'messageChatUpgradeTo': {
      msg.mediaType = MessageType.Service;
      msg.serviceAction = 'chat_upgrade_to';
      // R49 F90: 模板存 serviceText, 渲染时按当前语言重取词
      bakeServiceText(msg, [{ key: 'svc_upgraded_supergroup', literal: '群组升级为超级群', args: [] }]);
      break;
    }
    case 'messageSupergroupChatCreate': {
      // 超级群/频道创建
      msg.mediaType = MessageType.Service;
      msg.serviceAction = 'basic_group_chat_create';
      msg.serviceTitle = str(content['title']);
      // R49 F90: 模板存 serviceText, 渲染时按当前语言重取词 (与 basic_group_chat_create 同源)
      bakeServiceText(msg, [{ key: 'svc_group_created', literal: '创建了群组', args: [] }]);
      break;
    }
    case 'messageScreenshotTaken': {
      // 密聊截屏服务端通知（决策 22-2 已归档，R31 FIX-L2 核销）：定制 fork 缺 sendScreenshotTakenNotification API
      // + 鸿蒙无第三方截屏监听，服务端 messageScreenshotTaken 服务消息为唯一告知面（svc_screenshot_taken，base/en_US 成对）
      msg.mediaType = MessageType.Service;
      msg.serviceAction = 'screenshot_taken';
      // R49 F90: 模板存 serviceText, 渲染时按当前语言重取词
      bakeServiceText(msg, [{ key: 'svc_screenshot_taken', literal: '截取了一张屏幕截图', args: [] }]);
      break;
    }
    case 'messageChatSetMessageAutoDeleteTime': {
      msg.mediaType = MessageType.Service;
      msg.serviceAction = 'chat_set_ttl';
      // R49 F90: 模板存 serviceText, 渲染时按当前语言重取词
      bakeServiceText(msg, [{ key: 'svc_autodelete_changed', literal: '更改了消息自动删除时间', args: [] }]);
      break;
    }
    case 'messageForumTopicCreated': {
      msg.mediaType = MessageType.Service;
      msg.serviceAction = 'forum_topic_created';
      msg.serviceTitle = str(content['name']);
      // R49 F90: 模板存 serviceText, 渲染时按当前语言重取词
      bakeServiceText(msg, [{ key: 'svc_topic_created', literal: '创建了话题', args: [] }]);
      break;
    }
    case 'messageUserJoined': {
      msg.mediaType = MessageType.Service;
      msg.serviceAction = 'user_joined';
      // R49 F90: 模板存 serviceText, 渲染时按当前语言重取词
      bakeServiceText(msg, [{ key: 'svc_joined_group', literal: '加入了群组', args: [] }]);
      break;
    }
    case 'messageContactRegistered': {
      msg.mediaType = MessageType.Service;
      msg.serviceAction = 'contact_registered';
      // R49 F90: 模板存 serviceText, 渲染时按当前语言重取词
      bakeServiceText(msg, [{ key: 'svc_joined_telegram', literal: '加入了 Telegram', args: [] }]);
      break;
    }
    case 'messageVenue': {
      // tl:5143 venue{location,title,address,provider,id,type}
      msg.mediaType = MessageType.Location;
      msg.isMedia = true;
      const venue = obj(content['venue']);
      const venueTitle = venue ? str(venue['title']) : '';
      const venueAddr = venue ? str(venue['address']) : '';
      // venue.location 与 messageLocation.location 同构; 结构化字段供 F02c 地图卡片复用
      const vloc = venue ? obj(venue['location']) : undefined;
      if (vloc) {
        msg.mediaLatitude = num(vloc['latitude']);
        msg.mediaLongitude = num(vloc['longitude']);
      }
      msg.mediaVenueTitle = venueTitle;
      msg.mediaVenueAddress = venueAddr;
      // emoji 前缀由 TGLocationCard 的 SymbolGlyph 承担, 避免双显
      msg.text = (venueTitle.length > 0 ? venueTitle : rs('location', '地点'))
        + (venueAddr.length > 0 ? '\n' + venueAddr : '');
      break;
    }
    case 'messageLiveLocation': {
      // tl:5137 messageLiveLocation{location:liveLocation, expires_in}; tl:654 liveLocation{location,
      // live_period, heading, proximity_alert_radius} — 实时位置共享
      msg.mediaType = MessageType.Location;
      msg.isMedia = true;
      msg.isLiveLocation = true;
      const lloc = obj(content['location']);   // liveLocation 多态对象
      if (lloc) {
        const livePos = obj(lloc['location']); // 内层 location{latitude, longitude}
        if (livePos) {
          msg.mediaLatitude = num(livePos['latitude']);
          msg.mediaLongitude = num(livePos['longitude']);
        }
        // live_period: 相对消息发送日期的可更新时长 (0x7FFFFFFF=永久); heading: 移动方向 (1-360, 0=未知)
        msg.mediaLivePeriod = num(lloc['live_period']);
        msg.mediaLiveHeading = num(lloc['heading']);
      }
      // expires_in: 下发时刻剩余可更新秒数 (0=不再更新); 客户端过期判断用 date + live_period - now 更稳
      msg.mediaLiveExpiresIn = num(content['expires_in']);
      // emoji 前缀由 TGLocationCard 的 SymbolGlyph 承担, 避免双显
      msg.text = rs('svc_live_location', '实时位置共享中');
      break;
    }
    case 'messageExpiredPhoto': {
      msg.mediaType = MessageType.Service;
      // R49 F90: 模板存 serviceText, 渲染时按当前语言重取词
      bakeServiceText(msg, [{ key: 'svc_photo_expired', literal: '🕐 照片已过期', args: [] }]);
      break;
    }
    case 'messageExpiredVideo': {
      msg.mediaType = MessageType.Service;
      // R49 F90: 模板存 serviceText, 渲染时按当前语言重取词
      bakeServiceText(msg, [{ key: 'svc_video_expired', literal: '🕐 视频已过期', args: [] }]);
      break;
    }
    case 'messageExpiredVideoNote': {
      msg.mediaType = MessageType.Service;
      // R49 F90: 模板存 serviceText, 渲染时按当前语言重取词
      bakeServiceText(msg, [{ key: 'svc_video_note_expired', literal: '🕐 视频消息已过期', args: [] }]);
      break;
    }
    case 'messageExpiredVoiceNote': {
      msg.mediaType = MessageType.Service;
      // R49 F90: 模板存 serviceText, 渲染时按当前语言重取词
      bakeServiceText(msg, [{ key: 'svc_voice_expired', literal: '🕐 语音消息已过期', args: [] }]);
      break;
    }
    case 'messageChatSetTheme': {
      // tl:5307 theme:ChatTheme
      msg.mediaType = MessageType.Service;
      msg.serviceAction = 'chat_set_theme';
      // R49 F90: 模板存 serviceText, 渲染时按当前语言重取词
      bakeServiceText(msg, [{ key: 'svc_theme_changed', literal: '🎨 更换了聊天主题', args: [] }]);
      break;
    }
    case 'messageChatSetBackground': {
      // tl:5304 background:chatBackground
      msg.mediaType = MessageType.Service;
      // R49 F90: 模板存 serviceText, 渲染时按当前语言重取词
      bakeServiceText(msg, [{ key: 'svc_wallpaper_changed', literal: '🖼️ 更换了聊天背景', args: [] }]);
      break;
    }
    case 'messageChatBoost': {
      // tl:5313 boost_count
      msg.mediaType = MessageType.Service;
      // R49 F90: 模板存 serviceText (带 %1$d 参数), 渲染时按当前语言重取词
      bakeServiceText(msg, [{ key: 'svc_chat_boost', literal: '⚡️ 为群组加速了 %1$d 次', args: [num(content['boost_count'])] }]);
      break;
    }
    case 'messageVideoChatScheduled': {
      // td_api.h:19184 group_call_id + start_date:int32 (unix) — 定时语音聊天服务消息
      // FIX-37c: 可点击 → 面板倒计时展示 (37f); groupCallScheduledDate 供入口传递
      msg.mediaType = MessageType.Service;
      msg.serviceAction = 'video_chat_scheduled';
      msg.groupCallId = num(content['group_call_id']);
      msg.groupCallScheduledDate = num(content['start_date']);
      // R49 F90: 模板存 serviceText, 渲染时按当前语言重取词
      bakeServiceText(msg, [{ key: 'svc_video_chat_scheduled', literal: '📹 预约了视频通话', args: [] }]);
      break;
    }
    case 'messageGroupCall': {
      // td_api.h:19162 群组通话 (unique_id/is_active/was_missed/is_video/duration; 无 group_call_id —
      // 加入需经 chat.video_chat 解析, 由 GroupCallController 处理, 此处不填 groupCallId;
      // 无 title 字段, 固定文案)
      msg.mediaType = MessageType.Service;
      msg.serviceAction = 'group_call';
      // R49 F90: 模板存 serviceText (条件二选一), 渲染时按当前语言重取词
      const isGroupVideo = bool(content['is_video']);
      bakeServiceText(msg, [{ key: isGroupVideo ? 'svc_group_video_chat' : 'svc_group_voice_chat',
        literal: isGroupVideo ? '📹 群组视频通话' : '🎙️ 群组语音通话', args: [] }]);
      break;
    }
    case 'messageInviteVideoChatParticipants': {
      // td_api.h:19236 user_ids — 邀请加入群组通话 (FIX-37c: 可点击加入)
      msg.mediaType = MessageType.Service;
      msg.serviceAction = 'video_chat_invite';
      // R49 F90: 模板存 serviceText, 渲染时按当前语言重取词
      bakeServiceText(msg, [{ key: 'svc_invited_to_chat', literal: '📹 邀请加入群组通话', args: [] }]);
      break;
    }
    case 'messagePaymentSuccessful': {
      // tl:5357 currency + total_amount
      msg.mediaType = MessageType.Service;
      // R49 F90: 模板存 serviceText (带 %1$s %2$s 参数), 渲染时按当前语言重取词
      bakeServiceText(msg, [{ key: 'svc_payment_success', literal: '💳 支付成功: %1$s %2$s',
        args: [str(content['currency']), formatAmount(num(content['total_amount']), str(content['currency']) === 'XTR')] }]);
      break;
    }
    case 'messagePaymentSuccessfulBot': {
      // tl:5370 (bot 收款通知)
      msg.mediaType = MessageType.Service;
      // R49 F90: 模板存 serviceText (带 %1$s %2$s 参数), 渲染时按当前语言重取词
      bakeServiceText(msg, [{ key: 'svc_payment_received', literal: '💳 收到付款: %1$s %2$s',
        args: [str(content['currency']), formatAmount(num(content['total_amount']), str(content['currency']) === 'XTR')] }]);
      break;
    }
    case 'messagePaymentRefunded': {
      // tl:5379 currency + total_amount
      msg.mediaType = MessageType.Service;
      // R49 F90: 模板存 serviceText (带 %1$s %2$s 参数), 渲染时按当前语言重取词
      bakeServiceText(msg, [{ key: 'svc_payment_refund', literal: '💳 退款: %1$s %2$s',
        args: [str(content['currency']), formatAmount(num(content['total_amount']), str(content['currency']) === 'XTR')] }]);
      break;
    }
    case 'messageGiftedPremium': {
      // tl:5392 month_count/day_count (Premium 礼物)
      msg.mediaType = MessageType.Service;
      // R49 F90: 模板存 serviceText, 渲染时按当前语言重取词
      bakeServiceText(msg, [{ key: 'svc_gifted_premium', literal: '🎁 赠送了 Telegram Premium', args: [] }]);
      break;
    }
    case 'messageGiftedStars': {
      // tl:5451 star_count
      msg.mediaType = MessageType.Service;
      // R49 F90: 模板存 serviceText (带 %1$d 参数), 渲染时按当前语言重取词
      bakeServiceText(msg, [{ key: 'svc_gifted_stars', literal: '⭐️ 赠送了 %1$d Stars', args: [num(content['star_count'])] }]);
      break;
    }
    case 'messageGift': {
      // tl:5490 gift:gift
      msg.mediaType = MessageType.Service;
      // R49 F90: 模板存 serviceText, 渲染时按当前语言重取词
      bakeServiceText(msg, [{ key: 'svc_gift_received', literal: '🎁 收到了礼物', args: [] }]);
      break;
    }
    case 'messageUpgradedGift': {
      // tl:5507
      msg.mediaType = MessageType.Service;
      // R49 F90: 模板存 serviceText, 渲染时按当前语言重取词
      bakeServiceText(msg, [{ key: 'svc_gift_upgraded', literal: '🎁 升级了礼物', args: [] }]);
      break;
    }
    case 'messageRefundedUpgradedGift': {
      // tl:5514
      msg.mediaType = MessageType.Service;
      // R49 F90: 模板存 serviceText, 渲染时按当前语言重取词
      bakeServiceText(msg, [{ key: 'svc_gift_refunded', literal: '🎁 礼物已退款', args: [] }]);
      break;
    }
    case 'messageGiveawayCreated': {
      // tl:5411
      msg.mediaType = MessageType.Service;
      // R49 F90: 模板存 serviceText, 渲染时按当前语言重取词
      bakeServiceText(msg, [{ key: 'svc_giveaway_started', literal: '🎁 发起了赠品活动', args: [] }]);
      break;
    }
    case 'messageGiveaway': {
      // tl:5418 parameters:giveawayParameters winner_count
      msg.mediaType = MessageType.Service;
      // R49 F90: 模板存 serviceText (带 %1$d 参数), 渲染时按当前语言重取词
      bakeServiceText(msg, [{ key: 'svc_giveaway_draw', literal: '🎁 赠品活动: 抽取 %1$d 位获奖者', args: [num(content['winner_count'])] }]);
      break;
    }
    case 'messageGiveawayCompleted': {
      // tl:5425 winner_count
      msg.mediaType = MessageType.Service;
      // R49 F90: 模板存 serviceText (带 %1$d 参数), 渲染时按当前语言重取词
      bakeServiceText(msg, [{ key: 'svc_giveaway_ended', literal: '🎁 赠品活动已结束 (%1$d 位获奖者)', args: [num(content['winner_count'])] }]);
      break;
    }
    case 'messageGiveawayWinners': {
      // tl:5439
      msg.mediaType = MessageType.Service;
      // R49 F90: 模板存 serviceText (带 %1$d 参数), 渲染时按当前语言重取词
      bakeServiceText(msg, [{ key: 'svc_giveaway_winners', literal: '🎁 赠品开奖, 共 %1$d 位获奖者', args: [num(content['winner_count'])] }]);
      break;
    }
    case 'messageProximityAlertTriggered': {
      // tl:5605 distance:int32
      msg.mediaType = MessageType.Service;
      // R49 F90: 模板存 serviceText (带 %1$d 参数), 渲染时按当前语言重取词
      bakeServiceText(msg, [{ key: 'svc_proximity_alert', literal: '📢 距离提醒: 双方相距 %1$d 米', args: [num(content['distance'])] }]);
      break;
    }
    case 'messageCustomServiceAction': {
      // tl:5340 text:string
      msg.mediaType = MessageType.Service;
      msg.text = str(content['text']);
      break;
    }
    case 'messageUsersShared': {
      // tl:5584 users:vector<sharedUser>
      msg.mediaType = MessageType.Service;
      const shared = content['users'] as Object[] | undefined;
      const cnt = Array.isArray(shared) ? shared.length : 1;
      // R49 F90: 模板存 serviceText (带 %1$d 参数), 渲染时按当前语言重取词
      bakeServiceText(msg, [{ key: 'svc_users_shared', literal: '👤 分享了 %1$d 位联系人', args: [cnt] }]);
      break;
    }
    case 'messageChatShared': {
      // tl:5587 chat:sharedChat
      msg.mediaType = MessageType.Service;
      // R49 F90: 模板存 serviceText, 渲染时按当前语言重取词
      bakeServiceText(msg, [{ key: 'svc_chat_shared', literal: '👥 分享了一个群组', args: [] }]);
      break;
    }
    case 'messageBotWriteAccessAllowed': {
      // tl:5590 reason
      msg.mediaType = MessageType.Service;
      // R49 F90: 模板存 serviceText, 渲染时按当前语言重取词
      bakeServiceText(msg, [{ key: 'svc_bot_allowed', literal: '🤖 已允许该 bot 发送消息', args: [] }]);
      break;
    }
    case 'messageWebAppDataSent': {
      // tl:5593 button_text
      msg.mediaType = MessageType.Service;
      // R49 F90: 模板存 serviceText, 渲染时按当前语言重取词
      bakeServiceText(msg, [{ key: 'svc_webapp_data_sent', literal: '📤 已发送 WebApp 数据', args: [] }]);
      break;
    }
    case 'messageWebAppDataReceived': {
      // tl:5596
      msg.mediaType = MessageType.Service;
      // R49 F90: 模板存 serviceText, 渲染时按当前语言重取词
      bakeServiceText(msg, [{ key: 'svc_webapp_data_received', literal: '🤖 收到 WebApp 数据', args: [] }]);
      break;
    }
    case 'messageForumTopicEdited': {
      // tl:5325 name
      msg.mediaType = MessageType.Service;
      msg.serviceTitle = str(content['name']);
      // R49 F90: 模板存 serviceText (三段: key+话题名字面量+key), 渲染时按当前语言重取词
      bakeServiceText(msg, [{ key: 'svc_topic_edited', literal: '✏️ 编辑了话题「', args: [] },
        { key: '', literal: msg.serviceTitle, args: [] },
        { key: 'svc_topic_edited_close', literal: '」', args: [] }]);
      break;
    }
    case 'messageForumTopicIsClosedToggled': {
      // tl:5328 is_closed
      msg.mediaType = MessageType.Service;
      // R49 F90: 模板存 serviceText (条件二选一), 渲染时按当前语言重取词
      const topicClosed = bool(content['is_closed']);
      bakeServiceText(msg, [{ key: topicClosed ? 'svc_topic_closed' : 'svc_topic_reopened',
        literal: topicClosed ? '🔒 关闭了话题' : '🔓 重新开启了话题', args: [] }]);
      break;
    }
    case 'messageForumTopicIsHiddenToggled': {
      // tl:5331 is_hidden
      msg.mediaType = MessageType.Service;
      // R49 F90: 模板存 serviceText (条件二选一), 渲染时按当前语言重取词
      const topicHidden = bool(content['is_hidden']);
      bakeServiceText(msg, [{ key: topicHidden ? 'svc_topic_hidden' : 'svc_topic_shown',
        literal: topicHidden ? '🙈 隐藏了话题' : '👁️ 显示了话题', args: [] }]);
      break;
    }
    case 'messageChatHasProtectedContentToggled': {
      // tl:5265 new_has_protected_content
      msg.mediaType = MessageType.Service;
      // R49 F90: 模板存 serviceText (条件二选一), 渲染时按当前语言重取词
      const noForward = bool(content['new_has_protected_content']);
      bakeServiceText(msg, [{ key: noForward ? 'svc_no_forward_on' : 'svc_no_forward_off',
        literal: noForward ? '🔒 已启用禁止转发' : '🔓 已关闭禁止转发', args: [] }]);
      break;
    }
    case 'messageChatAddedToCommunity': {
      // tl:5283
      msg.mediaType = MessageType.Service;
      // R49 F90: 模板存 serviceText, 渲染时按当前语言重取词
      bakeServiceText(msg, [{ key: 'svc_joined_community', literal: '🌐 加入了社区', args: [] }]);
      break;
    }
    case 'messageChatRemovedFromCommunity': {
      // tl:5286
      msg.mediaType = MessageType.Service;
      // R49 F90: 模板存 serviceText, 渲染时按当前语言重取词
      bakeServiceText(msg, [{ key: 'svc_left_community', literal: '🌐 移出了社区', args: [] }]);
      break;
    }
    case 'messageSuggestProfilePhoto': {
      // tl:5334 (R49 F08: 原类型名 messageSuggestedProfilePhoto 在 td_api.tl 不存在,
      // 真实类型 messageSuggestProfilePhoto 落 default 空气泡 — 修正类型名, 文案不变)
      msg.mediaType = MessageType.Service;
      // R49 F90: 模板存 serviceText, 渲染时按当前语言重取词
      bakeServiceText(msg, [{ key: 'svc_suggest_photo', literal: '📸 建议更换头像', args: [] }]);
      break;
    }
    case 'messageSuggestBirthdate': {
      // tl:5337 birthdate
      msg.mediaType = MessageType.Service;
      // R49 F90: 模板存 serviceText, 渲染时按当前语言重取词
      bakeServiceText(msg, [{ key: 'svc_suggest_birthday', literal: '🎂 建议填写生日', args: [] }]);
      break;
    }
    case 'messageChecklistTasksAdded': {
      // tl:5551 tasks:vector<checklistTask>
      msg.mediaType = MessageType.Service;
      const tasks = content['tasks'] as Object[] | undefined;
      // R49 F90: 模板存 serviceText (带 %1$d 参数), 渲染时按当前语言重取词
      bakeServiceText(msg, [{ key: 'svc_tasks_added', literal: '✅ 添加了 %1$d 项清单任务', args: [Array.isArray(tasks) ? tasks.length : 1] }]);
      break;
    }
    case 'messageChecklistTasksDone': {
      // tl:5546
      msg.mediaType = MessageType.Service;
      // R49 F90: 模板存 serviceText, 渲染时按当前语言重取词
      bakeServiceText(msg, [{ key: 'svc_tasks_done', literal: '✅ 完成了清单任务', args: [] }]);
      break;
    }
    case 'messagePassportDataSent': {
      // tl:5599
      msg.mediaType = MessageType.Service;
      // R49 F90: 模板存 serviceText, 渲染时按当前语言重取词
      bakeServiceText(msg, [{ key: 'svc_auth_data_sent', literal: '🛂 发送了身份验证数据', args: [] }]);
      break;
    }
    case 'messagePassportDataReceived': {
      // tl:5602
      msg.mediaType = MessageType.Service;
      // R49 F90: 模板存 serviceText, 渲染时按当前语言重取词
      bakeServiceText(msg, [{ key: 'svc_auth_data_received', literal: '🛂 收到身份验证数据', args: [] }]);
      break;
    }
    case 'messageGameScore': {
      // tl:5343 game_id + score
      msg.mediaType = MessageType.Service;
      // R49 F90: 模板存 serviceText (带 %1$d 参数), 渲染时按当前语言重取词
      bakeServiceText(msg, [{ key: 'svc_game_score', literal: '🎮 得分: %1$d', args: [num(content['score'])] }]);
      break;
    }
    case 'messageGame': {
      // td_api.h:19023 messageGame{game:game}; game 字段清单 td_api.h:10474:
      // {id:int64, short_name, title, text:formattedText, description:string,
      //  photo:photo, animation:animation} — title 供标题, short_name 供打开链接
      //  (https://t.me/<bot>?game=<short_name>)
      msg.mediaType = MessageType.Game;
      msg.isMedia = true;
      const game = obj(content['game']);
      msg.text = '🎮 ' + (game ? str(game['title']) : rs('game', '游戏'));
      // 补取 game.short_name (游戏 WebView 入口 https://t.me/<bot>?game=<short_name>)
      msg.gameShortName = game ? str(game['short_name']) : '';
      if (game) {
        // R20 FIX-mapper: 描述映射 — game.text 为 formattedText (JSON 对象, td_api.h:10483),
        // game.description 为纯字符串 (td_api.h:10484); text 优先、description 兜底, 以
        // '\n' 附入文本第二行 (与 messageInvoice 多行文本同款; GameBubble 消费: 首行为标题、
        // 余行为描述, 见 report-R20-fix-mapper.md)
        const gtext = obj(game['text']);
        const desc = gtext ? str(gtext['text']) : str(game['description']);
        if (desc.length > 0) {
          msg.text += '\n' + desc;
        }
        // 附件缩略图 (联动待办 38-1 半落地项): game.photo.sizes 取最小可用 file.id
        // (thumbFromSizes, 与 messagePhoto 列表缩略图同优先级 s<m<x<y<w); 无 photo 时兜底
        // animation.thumbnail.file.id (td_api.h:10485/10486) — GameBubble 按 thumbFileId>0
        // 经 MediaStore 下载渲染 (startThumb)
        const gphoto = obj(game['photo']);
        msg.thumbFileId = gphoto ? thumbFromSizes(arr(gphoto['sizes'])) : 0;
        if (msg.thumbFileId <= 0) {
          const ganim = obj(game['animation']);
          const gthumb = ganim ? obj(ganim['thumbnail']) : undefined;
          msg.thumbFileId = gthumb ? fileIdOf(obj(gthumb['file'])) : 0;
        }
      }
      break;
    }
    case 'messageInvoice': {
      // tl:5196 product_info:productInfo{title,description,photo}
      // 标题 + 描述 + 突出金额 (原仅单行, 现结构化展示便于用户识别商品)
      msg.mediaType = MessageType.Invoice;
      msg.isMedia = true;
      const product = obj(content['product_info']);
      const pTitle = product ? str(product['title']) : '';
      const pDesc = product ? str(product['description']) : '';
      const currency = str(content['currency']);
      const amount = formatAmount(num(content['total_amount']), currency === 'XTR');
      let txt = '🧾 ' + (pTitle.length > 0 ? pTitle : rs('svc_invoice_bill', '账单'));
      if (pDesc.length > 0 && pDesc !== pTitle) {
        txt += '\n' + pDesc;
      }
      txt += '\n💰 ' + currencyLabel(currency) + ' ' + amount;
      msg.text = txt;
      break;
    }
    case 'messagePaidMedia': {
      // tl:5090 messagePaidMedia{star_count:int53, media:vector<PaidMedia>, caption:formattedText} (付费媒体, 需 Stars 解锁)
      // 识别 + 占位展示 (真实付费解锁链路 sendPaymentForm 属远期)
      msg.mediaType = MessageType.Invoice;
      msg.isMedia = true;
      const pcap = obj(content['caption']);
      msg.mediaCaption = pcap ? str(pcap['text']) : '';
      // 旧版 star_amount 对象兜底 (当前 schema 无此字段, 走 star_count)
      const starAmt = obj(content['star_amount']);
      const stars = starAmt ? String(num(starAmt['amount'])) : String(num(content['star_count']));
      const paidMediaArr = arr(content['paid_media']);
      const count = paidMediaArr.length;
      const currency = str(content['currency']);
      let price: string;
      if (currency === 'XTR' || currency.length === 0) {
        price = stars + ' ⭐ Stars';
      } else {
        price = currencyLabel(currency) + ' ' + formatAmount(num(content['total_amount']));
      }
      const mediaWord = count > 1 ? rs('svc_paid_media_unit', '条付费媒体') : rs('svc_paid_content_unit', '条付费内容');
      msg.text = rs('svc_paid_locked', '🔒 %1$d %2$s\n价格: %3$s\n(TGOH 暂不支持解锁，请在其他客户端查看)', count, mediaWord, price);
      break;
    }
    // ── R49 F08: td_api.tl 1.8.66 新增 MessageContent 类型补映射 (对照 R48 A02 #4 清单,
    // 全部无 caption 字段 → service 型 rs() 文案, 防空文本气泡; 渲染走 MessageRow 服务分支) ──
    case 'messageUnsupported': {
      // tl:5608 (无字段) — 当前 TDLib 版本不支持的内容类型
      msg.mediaType = MessageType.Service;
      // R49 F90: 模板存 serviceText, 渲染时按当前语言重取词
      bakeServiceText(msg, [{ key: 'svc_unsupported', literal: '此消息已不受支持', args: [] }]);
      break;
    }
    case 'messageRichMessage': {
      // tl:5069 richMessage{blocks:vector<PageBlock>, is_rtl, is_full} — 多媒体富消息,
      // 正文在 PageBlock 树内 (无 caption), 暂不支持预览 → 占位文案
      msg.mediaType = MessageType.Service;
      // R49 F90: 模板存 serviceText, 渲染时按当前语言重取词
      bakeServiceText(msg, [{ key: 'svc_rich_message', literal: '📎 富媒体消息', args: [] }]);
      break;
    }
    case 'messagePollOptionAdded': {
      // tl:5232 poll_message_id/option_id + text:formattedText (1-100 字符, 可含自定义 emoji 实体)
      msg.mediaType = MessageType.Service;
      const optAdd = obj(content['text']);
      // R49 F90: 模板存 serviceText (带 %1$s 参数), 渲染时按当前语言重取词
      bakeServiceText(msg, [{ key: 'svc_poll_option_added', literal: '🗳 投票新增选项: %1$s', args: [optAdd ? str(optAdd['text']) : ''] }]);
      break;
    }
    case 'messagePollOptionDeleted': {
      // tl:5238 同 messagePollOptionAdded 结构 — 选项删除
      msg.mediaType = MessageType.Service;
      const optDel = obj(content['text']);
      // R49 F90: 模板存 serviceText (带 %1$s 参数), 渲染时按当前语言重取词
      bakeServiceText(msg, [{ key: 'svc_poll_option_deleted', literal: '🗳 投票移除选项: %1$s', args: [optDel ? str(optDel['text']) : ''] }]);
      break;
    }
    case 'messageChatOwnerLeft': {
      // tl:5256 new_owner_user_id (0=无新群主)
      msg.mediaType = MessageType.Service;
      // R49 F90: 模板存 serviceText, 渲染时按当前语言重取词
      bakeServiceText(msg, [{ key: 'svc_chat_owner_left', literal: '群主已离开群组', args: [] }]);
      break;
    }
    case 'messageChatOwnerChanged': {
      // tl:5259 new_owner_user_id
      msg.mediaType = MessageType.Service;
      // R49 F90: 模板存 serviceText, 渲染时按当前语言重取词
      bakeServiceText(msg, [{ key: 'svc_chat_owner_changed', literal: '群主已变更', args: [] }]);
      break;
    }
    case 'messageChatHasProtectedContentDisableRequested': {
      // tl:5268 is_expired — 请求关闭禁止转发 (与 messageChatHasProtectedContentToggled 对称)
      msg.mediaType = MessageType.Service;
      // R49 F90: 模板存 serviceText (条件二选一), 渲染时按当前语言重取词
      const noForwardExpired = bool(content['is_expired']);
      bakeServiceText(msg, [{ key: noForwardExpired ? 'svc_no_forward_disable_request_expired' : 'svc_no_forward_disable_requested',
        literal: noForwardExpired ? '🔓 关闭禁止转发的请求已过期' : '🔒 已请求关闭禁止转发', args: [] }]);
      break;
    }
    case 'messageChatUpgradeFrom': {
      // tl:5292 title + basic_group_id — 普通群升级为超级群后的通知
      // (与 messageChatUpgradeTo 对称; messageChatUpgradeTo 为原群内通知, 此为升级后群内通知)
      msg.mediaType = MessageType.Service;
      msg.serviceTitle = str(content['title']);
      // R49 F90: 模板存 serviceText (带 %1$s 参数), 渲染时按当前语言重取词
      bakeServiceText(msg, [{ key: 'svc_upgraded_from_basic', literal: '⬆️ 群组升级为超级群「%1$s」', args: [msg.serviceTitle] }]);
      break;
    }
    case 'messageManagedBotCreated': {
      // tl:5346 bot_user_id — 由其他 bot 托管的 bot 被创建
      msg.mediaType = MessageType.Service;
      // R49 F90: 模板存 serviceText, 渲染时按当前语言重取词
      bakeServiceText(msg, [{ key: 'svc_managed_bot_created', literal: '🤖 创建了托管 Bot', args: [] }]);
      break;
    }
    case 'messageGiftedTon': {
      // tl:5459 gifter_user_id/receiver_user_id + gram_amount:int53 (TON 最小单位 nanoTON,
      // 1 TON=1e9, 格式化同 DiceConsts.formatTon) + sticker (展示贴纸, 服务消息不消费)
      // receiver_user_id=0 → 入站礼物 (当前用户收到); 否则为出站赠送
      msg.mediaType = MessageType.Service;
      const tonAmount = formatNanoTon(num(content['gram_amount']));
      // R49 F90: 模板存 serviceText (条件二选一, 带 %1$s 参数), 渲染时按当前语言重取词
      bakeServiceText(msg, [{ key: num(content['receiver_user_id']) === 0 ? 'svc_gifted_ton_received' : 'svc_gifted_ton_sent',
        literal: num(content['receiver_user_id']) === 0 ? '💎 收到了 %1$s TON' : '💎 赠送了 %1$s TON', args: [tonAmount] }]);
      break;
    }
    case 'messageGiveawayPrizeStars': {
      // tl:5468 star_count + is_unclaimed — 赠品开奖 Stars 入账 (未领取时退回发起人)
      msg.mediaType = MessageType.Service;
      // R49 F90: 模板存 serviceText (条件二选一, 带 %1$d 参数), 渲染时按当前语言重取词
      bakeServiceText(msg, [{ key: bool(content['is_unclaimed']) ? 'svc_giveaway_prize_stars_unclaimed' : 'svc_giveaway_prize_stars',
        literal: bool(content['is_unclaimed']) ? '⭐️ 赠品未领取, 收回了 %1$d Stars' : '⭐️ 从赠品活动中获得 %1$d Stars', args: [num(content['star_count'])] }]);
      break;
    }
    case 'messageUpgradedGiftPurchaseOffer': {
      // tl:5521 gift/state + price:GiftResalePrice + expiration_date — 升级礼物购买报价
      // (报价金额在 GiftResalePrice 内, 暂不解析, 占位文案)
      msg.mediaType = MessageType.Service;
      // R49 F90: 模板存 serviceText, 渲染时按当前语言重取词
      bakeServiceText(msg, [{ key: 'svc_gift_purchase_offer', literal: '💎 收到升级礼物购买报价', args: [] }]);
      break;
    }
    case 'messageUpgradedGiftPurchaseOfferRejected': {
      // tl:5528 price + was_expired — 报价被拒绝或已过期
      msg.mediaType = MessageType.Service;
      // R49 F90: 模板存 serviceText (条件二选一), 渲染时按当前语言重取词
      const offerRejectedExpired = bool(content['was_expired']);
      bakeServiceText(msg, [{ key: offerRejectedExpired ? 'svc_gift_purchase_offer_expired' : 'svc_gift_purchase_offer_rejected',
        literal: offerRejectedExpired ? '💎 礼物购买报价已过期' : '💎 礼物购买报价已拒绝', args: [] }]);
      break;
    }
    case 'messagePaidMessagesRefunded': {
      // tl:5531 message_count:int32 + star_count — 付费消息退款
      msg.mediaType = MessageType.Service;
      // R49 F90: 模板存 serviceText (带 %1$d/%2$d 参数), 渲染时按当前语言重取词
      bakeServiceText(msg, [{ key: 'svc_paid_messages_refunded', literal: '💳 已退款 %1$d 条付费消息（%2$d Stars）',
        args: [num(content['message_count']), num(content['star_count'])] }]);
      break;
    }
    case 'messagePaidMessagePriceChanged': {
      // tl:5534 paid_message_star_count — 超级群付费消息单价调整
      msg.mediaType = MessageType.Service;
      // R49 F90: 模板存 serviceText (带 %1$d 参数), 渲染时按当前语言重取词
      bakeServiceText(msg, [{ key: 'svc_paid_message_price_changed', literal: '💳 付费消息价格调整为 %1$d Stars', args: [num(content['paid_message_star_count'])] }]);
      break;
    }
    case 'messageDirectMessagePriceChanged': {
      // tl:5540 is_enabled + paid_message_star_count — 频道私信付费开关/价格调整
      msg.mediaType = MessageType.Service;
      // R49 F90: 模板存 serviceText (条件二选一; 启用分支带 %1$d 参数), 渲染时按当前语言重取词
      bakeServiceText(msg, bool(content['is_enabled'])
        ? [{ key: 'svc_direct_message_price_enabled', literal: '💳 私信需支付 %1$d Stars', args: [num(content['paid_message_star_count'])] }]
        : [{ key: 'svc_direct_message_price_disabled', literal: '💳 已关闭私信付费', args: [] }]);
      break;
    }
    case 'messageSuggestedPostApprovalFailed': {
      // tl:5556 suggested_post_message_id + price:SuggestedPostPrice — 建议帖审核未通过 (频道变现)
      msg.mediaType = MessageType.Service;
      // R49 F90: 模板存 serviceText, 渲染时按当前语言重取词
      bakeServiceText(msg, [{ key: 'svc_suggested_post_approval_failed', literal: '📝 建议帖审核未通过', args: [] }]);
      break;
    }
    case 'messageSuggestedPostApproved': {
      // tl:5562 price + send_date — 建议帖通过审核, 待发布
      msg.mediaType = MessageType.Service;
      // R49 F90: 模板存 serviceText, 渲染时按当前语言重取词
      bakeServiceText(msg, [{ key: 'svc_suggested_post_approved', literal: '📝 建议帖已通过审核', args: [] }]);
      break;
    }
    case 'messageSuggestedPostDeclined': {
      // tl:5567 comment — 建议帖被拒绝 (comment 为管理员评论, 附于文案第二行)
      msg.mediaType = MessageType.Service;
      const spComment = str(content['comment']);
      // R49 F90: 模板存 serviceText (两段: key+评论字面量), 渲染时按当前语言重取词
      bakeServiceText(msg, [{ key: 'svc_suggested_post_declined', literal: '📝 建议帖已被拒绝', args: [] },
        { key: '', literal: spComment.length > 0 ? '\n' + spComment : '', args: [] }]);
      break;
    }
    case 'messageSuggestedPostPaid': {
      // tl:5573 star_amount:starAmount (tl:1230 star_count+nanostar_count) + gram_amount — 建议帖发布并收款
      msg.mediaType = MessageType.Service;
      const spPaid = obj(content['star_amount']);
      // R49 F90: 模板存 serviceText (带 %1$d 参数), 渲染时按当前语言重取词
      bakeServiceText(msg, [{ key: 'svc_suggested_post_paid', literal: '📝 建议帖已发布, 收到 %1$d Stars',
        args: [spPaid ? num(spPaid['star_count']) : 0] }]);
      break;
    }
    case 'messageSuggestedPostRefunded': {
      // tl:5578 reason:SuggestedPostRefundReason — 建议帖退款
      msg.mediaType = MessageType.Service;
      // R49 F90: 模板存 serviceText, 渲染时按当前语言重取词
      bakeServiceText(msg, [{ key: 'svc_suggested_post_refunded', literal: '📝 建议帖已退款', args: [] }]);
      break;
    }
    default: {
      // 未知内容类型: 提取文本兜底 (caption 缺失类型按各自 schema 字段补文本, 防空文本气泡)
      const text = obj(content['caption']);
      msg.text = text ? str(text['text']) : '';
      // F08-c: caption.entities 富文本实体 (tl:117 formattedText) → 未知类型同样保留,
      // 与 photo/video 等分支同款映射 (此前仅取 text 丢实体, 富化消息不全)
      const capEnts = text ? arr(text['entities']) : [];
      if (capEnts.length > 0) {
        msg.mediaEntities = tdEntitiesToTGEntities(capEnts);
      }
      if (msg.text.length === 0) {
        const dType = str(content['@type']);
        if (dType === 'messagePremiumGiftCode') {
          // tl:5407 text:formattedText (非 caption)
          const pText = obj(content['text']);
          msg.text = pText ? str(pText['text']) : rs('svc_premium_gift_code', '🎁 Premium 礼物代码');
        } else if (dType === 'messageChecklist') {
          // tl:5184 list:checklist.title:formattedText (tl:532)
          const list = obj(content['list']);
          const cTitle = list ? obj(list['title']) : undefined;
          msg.text = cTitle ? str(cTitle['text']) : rs('svc_checklist', '📋 清单');
        } else if (dType === 'messageStory') {
          // tl:5181 messageStory 仅 story_poster_chat_id/story_id/via_mention, 无内嵌 story 对象
          // (story 类型 tl:6646 有 caption:formattedText, 但需 getStory tl:13494 异步获取, 不在兜底范围)
          // R12 收口: 填 storyRef (卡片渲染/查看器定位), 缩略图等由卡片异步补全
          msg.storyRef = {
            posterChatId: num(content['story_poster_chat_id']),
            storyId: num(content['story_id']),
            viaMention: content['via_mention'] === true,
            thumbPath: '', thumbFileId: 0, isUnread: false, title: '', avatarUrl: '', caption: '',
          };
          msg.text = rs('svc_story', '📱 故事');
        }
        // 坑#22 (契约 §2.4 强制规则): 完全未知 @type 且无 caption / 无特判文案 →
        // 必须产出可见占位行「不支持的消息」, 禁止静默丢弃 (丢弃 = 消息加载不全, 列表缺条)。
        // 落 Service 类型 → MessageRow 服务分支渲染居中灰色胶囊 (MessageRow.ets:316 双条件门);
        // 模板 key 空串段 = 字面量 (resolveServiceText 直拼 literal, 不依赖 svc_unsupported
        // 资源词; messageUnsupported case 仍走 svc_unsupported 资源词, 两处语义各自独立)
        if (msg.text.length === 0) {
          msg.mediaType = MessageType.Service;
          bakeServiceText(msg, [{ key: '', literal: '不支持的消息', args: [] }]);
        }
      }
      break;
    }
  }
}

/**
 * 骰子/stake dice 结构化填充 (messageDice tl:5157 / messageStakeDice tl:5158 共用, R18B 38-5 重构)。
 *  - 单贴纸变体 diceStickersRegular (tl:7263): 滚动/结果动画 → initialState/finalState
 *    (原 messageDice 分支逐字迁移语义)
 *  - 老虎机变体 diceStickersSlotMachine (tl:7271): 五贴纸 background/lever/left_reel/center_reel/
 *    right_reel 各带滚动/结果动画 → slotXxx (TGDiceSlotPart) + slotMachine=true;
 *    单贴纸降级字段仍按 diceStickerOf 取 left_reel 填充 (部件缺失时 DiceBubble 降级单贴纸渲染)
 *  - stake dice: stake_gram_amount/prize_gram_amount (nanoTON) 附入 dice; 无 emoji 字段固定 🎰
 */
function fillDice(msg: TGMessage, content: Record<string, Object>, isStake: boolean): void {
  msg.mediaType = MessageType.Text;
  const emoji = str(content['emoji']);
  msg.text = (emoji.length > 0 ? emoji : '🎰') + ' ' + num(content['value']);
  const initState = obj(content['initial_state']);
  const finalState = obj(content['final_state']);
  // sticker 对象内嵌 sticker:file 即动画文件 (tl:593); diceStickerOf 对老虎机取 left_reel (降级源)
  const initSt = initState ? diceStickerOf(initState) : undefined;
  const finalSt = finalState ? diceStickerOf(finalState) : undefined;
  const initFile = initSt ? obj(initSt['sticker']) : undefined;
  const finalFile = finalSt ? obj(finalSt['sticker']) : undefined;
  const initFid = initFile ? num(initFile['id']) : 0;
  const finalFid = finalFile ? num(finalFile['id']) : 0;
  const dice: TGDice = {
    value: num(content['value']),
    emoji: emoji.length > 0 ? emoji : '🎰',
    initialState: initFile ? fileToLocalPath(initFile) : '',
    finalState: finalFile ? fileToLocalPath(finalFile) : '',
    successFrame: num(content['success_animation_frame_number']),
    // 下载链路: 路径未就绪 (未下载) 时 UI 按 fileId 经 MediaStore.download 取动画文件回填路径
    initialFileId: initFid,
    finalFileId: finalFid,
  };
  // 老虎机五贴纸组合 (R18B 38-5): 每部件 initial_state/final_state 各一动画, DiceBubble 组合渲染
  if (isSlotMachineDice(initState) || isSlotMachineDice(finalState)) {
    dice.slotMachine = true;
    dice.slotBackground = slotPartOf(initState ? obj(initState['background']) : undefined,
      finalState ? obj(finalState['background']) : undefined);
    dice.slotLever = slotPartOf(initState ? obj(initState['lever']) : undefined,
      finalState ? obj(finalState['lever']) : undefined);
    dice.slotLeft = slotPartOf(initState ? obj(initState['left_reel']) : undefined,
      finalState ? obj(finalState['left_reel']) : undefined);
    dice.slotCenter = slotPartOf(initState ? obj(initState['center_reel']) : undefined,
      finalState ? obj(finalState['center_reel']) : undefined);
    dice.slotRight = slotPartOf(initState ? obj(initState['right_reel']) : undefined,
      finalState ? obj(finalState['right_reel']) : undefined);
  }
  // stake dice 金额 (nanoTON, 1 TON=1e9; 展示格式化见 DiceConsts.formatTon)
  if (isStake) {
    dice.stakeAmount = num(content['stake_gram_amount']);
    dice.prizeAmount = num(content['prize_gram_amount']);
  }
  msg.dice = dice;
  // 兼容旧约定: mediaFileRef=滚动动画 (initial_state), thumbFileId=结果动画 (final_state)。
  if (initFid > 0) {
    const fmt = initSt ? obj(initSt['format']) : undefined;
    const format = fmt ? str(fmt['@type']) : '';
    msg.mediaFileRef = {
      photoId: 0n, documentId: 0n, accessHash: 0n, fileReference: new Uint8Array(0),
      dcId: 0, size: initFile ? num(initFile['expected_size']) : 0,
      mimeType: format === 'stickerFormatWebm' ? 'video/webm' : 'application/x-tgsticker',
      thumbSize: '', fileName: '',
      width: initSt ? num(initSt['width']) : 0, height: initSt ? num(initSt['height']) : 0,
      tdFileId: initFid,
    };
  }
  if (finalFid > 0) {
    msg.thumbFileId = finalFid;
  }
}

/** 老虎机单部件 → TGDiceSlotPart (sticker 对象内嵌 sticker:file; 滚动/结果动画各一;
 *  双态均无文件/路径时返回 undefined → DiceBubble 跳过该部件) */
function slotPartOf(initSt: Record<string, Object> | undefined,
  finalSt: Record<string, Object> | undefined): TGDiceSlotPart | undefined {
  const initF = initSt ? obj(initSt['sticker']) : undefined;
  const finalF = finalSt ? obj(finalSt['sticker']) : undefined;
  const p: TGDiceSlotPart = {
    initialPath: initF ? fileToLocalPath(initF) : '',
    initialFileId: initF ? num(initF['id']) : 0,
    finalPath: finalF ? fileToLocalPath(finalF) : '',
    finalFileId: finalF ? num(finalF['id']) : 0,
  };
  if (p.initialFileId <= 0 && p.initialPath.length === 0 && p.finalFileId <= 0 && p.finalPath.length === 0) {
    return undefined;
  }
  return p;
}

/** nanoTON → 可读 TON 字符串 (1 TON = 1e9, tl:5459 messageGiftedTon.gram_amount 最小单位;
 *  逻辑与 DiceConsts.formatTon 同源, mapper 层不引入 network/tdtools 跨层依赖) */
function formatNanoTon(nanoTon: number): string {
  if (nanoTon <= 0) return '0';
  const whole = Math.floor(nanoTon / 1e9);
  const frac = String(nanoTon % 1e9).padStart(9, '0').replace(/0+$/, '');
  return frac.length > 0 ? whole + '.' + frac : String(whole);
}

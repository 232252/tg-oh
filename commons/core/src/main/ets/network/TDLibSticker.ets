/**
 * 贴纸/表情/骰子/动画域 (从 TDLibService 拆出 2026-08-11 V166)
 *
 * TDLibService god object 按域拆分第三单元 (继 TDLibProxy V163 / TDLibMedia V164):
 * - 域范围: 状态表情 (emojiStatus) / 贴纸与贴纸集管理 / 骰子彩蛋游戏 / stake dice 状态缓存 /
 *   收藏动画 (GIF) / @gif inline 搜索 / 自定义 emoji 贴纸
 *   注: 聊天 emoji 主题缓存组 (getEmojiChatThemes/onEmojiChatThemesChange) 仍留 TDLibService —
 *   R54 F25 并行重构 (updateEmojiChatThemes 特判移出 routeEvent → init 自订阅内部过滤器) 正在同一区域
 *   落笔, 本轮不动该组避免编辑竞争, 下轮随迁 (状态自订阅/监听集合已内聚, 迁移成本低)。
 * - 依赖注入三件套 (较 TDLibProxy 仅注入 sendFn 扩展两项, 均为真实跨域依赖, 见 TDLibService
 *   组合委托处):
 *   ① sendFn           — 底层请求发送 (与 TDLibService.send 同签名)
 *   ② subscribeUpdates — TDLibService.onUpdate 事件订阅注入 (refreshDiceEmojis/refreshStakeDiceState
 *                        挂 updateDiceEmojis/updateStakeDiceState 事件, 同 TDLibService 内部
 *                        updateUser/ensureEmojiThemeSubscribed 过滤器先例)
 *   ③ buildSendParams  — sendMessage 骨架组装函数注入 (sendCustomEmoji 复用 TDLibService 私有
 *                        buildSendMessageParams: options/reply_to/quote/topic_id 组装与 sendMessage
 *                        同源, 域类不得复制第二份防漂移)
 * - TDLibService 组合委托: 方法签名不变, 调用点零改动
 */

import { rs } from '../service/ResText';
import { TGStakeDiceState } from '../model/Models';
import { DICE_EMOJI_DEFAULT, buildDiceContent, buildStakeDiceContent, parseStakeDiceState,
  parseDiceEmojisFromConfig } from './tdtools/DiceConsts';

/** TDLib 请求发送函数 (与 TDLibService.send 同签名) */
export type StickerSendFn = (method: string, params: Record<string, Object | null>, timeoutMs?: number) => Promise<Record<string, Object>>;

/** update 事件订阅函数 (TDLibService.onUpdate 注入; 订阅后持续回调, 域类内部自行过滤 @type) */
export type StickerUpdateSubscribeFn = (cb: (update: Record<string, Object>) => void) => void;

/** sendMessage 骨架组装函数 (TDLibService.buildSendMessageParams 注入; 6 参形态, quote 参数域类不用) */
export type StickerSendParamsBuilder = (chatId: number, content: Record<string, Object>,
  scheduleDate: number, silent: boolean, topicId: number, replyToMessageId: number) => Record<string, Object>;

export class TDLibSticker {
  private sendFn: StickerSendFn;
  private subscribeUpdates: StickerUpdateSubscribeFn;
  private buildSendParams: StickerSendParamsBuilder;

  constructor(sendFn: StickerSendFn, subscribeUpdates: StickerUpdateSubscribeFn,
    buildSendParams: StickerSendParamsBuilder) {
    this.sendFn = sendFn;
    this.subscribeUpdates = subscribeUpdates;
    this.buildSendParams = buildSendParams;
  }

  // ==================== 状态表情 (emojiStatus td_api.h:9314 / emojiStatusTypeCustomEmoji :9355 / setEmojiStatus :60396) ====================

  /** 设置/清除自己的状态表情 (setEmojiStatus, td_api.h:60396)。
   *  customEmojiId 空串 → emoji_status=null 清除状态 (PC EmojiStatusPanel 清除语义);
   *  非空 → emojiStatus{type:emojiStatusTypeCustomEmoji{custom_emoji_id}, expiration_date}
   *  (custom_emoji_id 载荷为 string, int64 序列化; td_api.h:9355 核对)。
   *  非 premium 调用被 TDLib 拒绝 (403), UI 层先行引导 (EmojiPanel/InfoPanel)。 */
  async setEmojiStatus(customEmojiId: string, expirationDate: number = 0): Promise<void> {
    const emojiStatus: Record<string, Object> | null = customEmojiId.length === 0 ? null : {
      '@type': 'emojiStatus',
      'type': { '@type': 'emojiStatusTypeCustomEmoji', 'custom_emoji_id': customEmojiId } as Record<string, Object>,
      'expiration_date': expirationDate,
    };
    await this.sendFn('setEmojiStatus', { 'emoji_status': emojiStatus });
  }

  /** 默认状态表情列表 (getDefaultEmojiStatuses, td_api.h:49189; 返回 emojiStatusCustomEmojis.custom_emoji_ids,
   *  td_api.h:9332 核对)。返回 custom_emoji_id 字符串数组 (int64 序列化)。 */
  async getDefaultEmojiStatuses(): Promise<string[]> {
    const res = await this.sendFn('getDefaultEmojiStatuses', {});
    const list = (res['custom_emoji_ids'] as Object[]) ?? [];
    return list.map((v: Object) => String(v));
  }

  /** 最近使用的状态表情列表 (getRecentEmojiStatuses, td_api.h:52081; 返回 emojiStatuses.emoji_statuses
   *  (tl:2343), 元素 emojiStatus{type:emojiStatusTypeCustomEmoji{custom_emoji_id}} (tl:2340/2325),
   *  逐个取 custom_emoji_id; 与 getDefaultEmojiStatuses (emojiStatusCustomEmojis.custom_emoji_ids,
   *  tl:2346) 返回形态一致, 均为 custom_emoji_id 字符串数组。R33 回归修正: 原误读
   *  custom_emoji_ids 字段 (仅 getDefaultEmojiStatuses 存在), 运行期恒返回空数组) */
  async getRecentEmojiStatuses(): Promise<string[]> {
    const res = await this.sendFn('getRecentEmojiStatuses', {});
    const list = (res['emoji_statuses'] as Record<string, Object>[]) ?? [];
    const ids: string[] = [];
    for (const s of list) {
      const t = s['type'] as Record<string, Object> | undefined;
      if (t !== undefined && t !== null && t['@type'] === 'emojiStatusTypeCustomEmoji') {
        const v = t['custom_emoji_id'];
        if (v !== undefined && v !== null) ids.push(String(v));
      }
    }
    return ids;
  }

  // ==================== 发送自定义 emoji (R53 Y02b) ====================

  /** R53 Y02b: 发送自定义 emoji (inputMessageText td_api.h:13413 内嵌 textEntityTypeCustomEmoji
   *  td_api.h:34970; custom_emoji_id int64 以 string 传输防精度丢失, 同 reactionTypeCustomEmoji 惯例)。
   *  原 Composer.sendCustomEmoji 直发 send('sendMessage') 自拼载荷收敛至此 — text=' ' 占位 +
   *  textEntity{offset:0,length:1}; options/reply_to/topic_id 由注入的 buildSendParams 组装
   *  (与 sendMessage 同源, 见 TDLibService.buildSendMessageParams)。 */
  async sendCustomEmoji(chatId: number, customEmojiId: string, replyToMessageId: number = 0,
    topicId: number = 0): Promise<Record<string, Object>> {
    const emojiType: Record<string, Object> = { '@type': 'textEntityTypeCustomEmoji', 'custom_emoji_id': customEmojiId };
    const emojiEntity: Record<string, Object> = {
      '@type': 'textEntity',
      'offset': 0,
      'length': 1,
      'type': emojiType,
    };
    const formatted: Record<string, Object> = {
      '@type': 'formattedText',
      'text': ' ',
      'entities': [emojiEntity],
    };
    const content: Record<string, Object> = { '@type': 'inputMessageText', 'text': formatted };
    const params: Record<string, Object> = this.buildSendParams(chatId, content, 0, false, topicId, replyToMessageId);
    return await this.sendFn('sendMessage', params);
  }

  // ==================== 贴纸 (对应 StickersManager / EmojiView sticker page) ====================

  /** 按 emoji/关键词搜索贴纸 (getStickers, td_api.h:52846; 字段 sticker_type/query/limit/chat_id,
   *  chat_id 可选 0=未知; 域2c #22) */
  async searchStickersByEmoji(emoji: string, limit: number = 100): Promise<Record<string, Object>> {
    const stickerType: Record<string, Object> = { '@type': 'stickerTypeRegular' };
    return await this.sendFn('getStickers', {
      'sticker_type': stickerType,
      'query': emoji,
      'limit': limit
    });
  }

  /** 已安装贴纸集摘要列表 (getInstalledStickerSets, td_api.h:50205, 字段 sticker_type;
   *  返回 StickerSets.sets 摘要, 需再 getStickerSet 取完整贴纸)。
   *  R53 Y02b: 追加可选 stickerType (null → 默认 stickerTypeRegular; EmojiPanel/ReactionPickerPanel
   *  表情集原直发 send 传 stickerTypeCustomEmoji 收敛至本参数) */
  async getInstalledStickerSets(stickerType: Record<string, Object> | null = null): Promise<Record<string, Object>> {
    const st: Record<string, Object> = stickerType !== null ? stickerType : { '@type': 'stickerTypeRegular' };
    return await this.sendFn('getInstalledStickerSets', { 'sticker_type': st });
  }

  /** R53 Y02b: 归档贴纸集 (getArchivedStickerSets, td_api.h:47041; sticker_type=stickerTypeRegular,
   *  offset_sticker_set_id/limit 分页)。StickerPanel.loadArchived 消费, 原直发 send 自拼载荷收敛
   *  (本次拉满 100)。V166 更正: 原 'offset' 未知字段被 TDLib JSON 解析器忽略 → 翻页恒第一页;
   *  offset_sticker_set_id 为 int64 (上一页最后一个 set_id, 0=第一页, 首页语义不变)。 */
  async getArchivedStickerSets(offset: number = 0, limit: number = 100): Promise<Record<string, Object>> {
    const stickerType: Record<string, Object> = { '@type': 'stickerTypeRegular' };
    return await this.sendFn('getArchivedStickerSets', {
      'sticker_type': stickerType,
      'offset_sticker_set_id': offset,
      'limit': limit,
    });
  }

  /** 最近使用贴纸 (getRecentStickers, td_api.h:52117, 字段 is_attached; 域2c #19) */
  async getRecentStickers(): Promise<Record<string, Object>> {
    return await this.sendFn('getRecentStickers', { 'is_attached': false });
  }

  /** 收藏贴纸列表 (getFavoriteStickers, td_api.h:49461, 返回 Stickers.stickers; 域2c #20) */
  async getFavoriteStickers(): Promise<Record<string, Object>> {
    return await this.sendFn('getFavoriteStickers', {});
  }

  /** 收藏贴纸 (addFavoriteSticker, td_api.h:41522; sticker 以 InputFile 为参, inputFileId 引用远端文件) */
  async addFavoriteSticker(fileId: number): Promise<Record<string, Object>> {
    const inputFile: Record<string, Object> = { '@type': 'inputFileId', 'id': fileId };
    return await this.sendFn('addFavoriteSticker', { 'sticker': inputFile });
  }

  /** 取消收藏贴纸 (removeFavoriteSticker, td_api.h:55607; sticker 以 InputFile 为参) */
  async removeFavoriteSticker(fileId: number): Promise<Record<string, Object>> {
    const inputFile: Record<string, Object> = { '@type': 'inputFileId', 'id': fileId };
    return await this.sendFn('removeFavoriteSticker', { 'sticker': inputFile });
  }

  /** 单个贴纸集完整内容 (getStickerSet, td_api.h:52802, 返回 StickerSet.stickers 数组)。
   *  set_id 是 int64: TDLib JSON 输出恒为字符串且可能超 JS 安全整数, 必须原样透传。 */
  async getStickerSet(setId: string): Promise<Record<string, Object>> {
    return await this.sendFn('getStickerSet', { 'set_id': setId });
  }

  // ==================== 贴纸包管理 (H11, tdesktop 贴纸管理/搜索) ====================

  /** 搜索贴纸集 (searchStickerSets, td_api.h:57866, 字段 sticker_type/query; 1.8.66 无 limit 参数) */
  async searchStickerSets(query: string): Promise<Record<string, Object>> {
    const stickerType: Record<string, Object> = { '@type': 'stickerTypeRegular' };
    return await this.sendFn('searchStickerSets', { 'sticker_type': stickerType, 'query': query });
  }

  /** 热门贴纸集 (getTrendingStickerSets, td_api.h:53441, 字段 sticker_type/offset/limit) */
  async getTrendingStickerSets(offset: number = 0, limit: number = 20): Promise<Record<string, Object>> {
    const stickerType: Record<string, Object> = { '@type': 'stickerTypeRegular' };
    return await this.sendFn('getTrendingStickerSets', { 'sticker_type': stickerType, 'offset': offset, 'limit': limit });
  }

  /** 安装/卸载贴纸集 (changeStickerSet, td_api.h:42777, 字段 set_id/is_installed/is_archived;
   *  1.8.66 以 changeStickerSet 替代 install/uninstall) */
  async changeStickerSet(setId: string, isInstalled: boolean, isArchived: boolean = false): Promise<Record<string, Object>> {
    return await this.sendFn('changeStickerSet', { 'set_id': setId, 'is_installed': isInstalled, 'is_archived': isArchived });
  }

  /** 归档/取消归档贴纸集 (changeStickerSet, td_api.h:42777; 域2c #25)
   *  原 'archiveStickerSet' 方法在 1.8.66 schema 中已不存在 → 必失败。
   *  TDLib 语义 (StickersManager.cpp:5133-5169):
   *  - is_installed=true && is_archived=true 直接报 400; is_archived=true 时内部强制 is_installed=true,
   *    故归档传 is_installed:false 即可 (等价 installed+archived)。
   *  - 踩坑: 取消归档 (isArchived=false) 必须传 is_installed:true — 若传 false+false,
   *    会走 UninstallStickerSetQuery 把贴纸集卸载 (StickersManager.cpp:5165-5169), 而不是取消归档。 */
  async archiveStickerSet(setId: string, isArchived: boolean): Promise<Record<string, Object>> {
    return await this.sendFn('changeStickerSet', {
      'set_id': setId,
      'is_installed': !isArchived,
      'is_archived': isArchived,
    });
  }

  /** 重排已安装贴纸集 (reorderInstalledStickerSets, td_api.h:56277; 参数仅 sticker_type/sticker_set_ids,
   *  isArchived 保留兼容签名但不发送 — schema 无此字段) */
  async reorderInstalledStickerSets(setIds: string[], isArchived: boolean = false): Promise<Record<string, Object>> {
    const stickerType: Record<string, Object> = { '@type': 'stickerTypeRegular' };
    return await this.sendFn('reorderInstalledStickerSets', {
      'sticker_type': stickerType,
      'sticker_set_ids': setIds
    });
  }

  // ==================== 骰子 / 彩蛋 (R12 10-A; inputMessageDice td_api.h:13692) ====================

  /**
   * 发送骰子/彩蛋 (sendMessage + inputMessageDice, td_api.h:13692-13708)。
   *  - emoji: 骰子类型, 须在骰子白名单内 (getDiceEmojis 动态白名单, 默认 DICE_EMOJI_DEFAULT;
   *    超出时 TDLib 返回 400 错误)
   *  - clear_draft: 发送后是否清空草稿, 与 sendSticker 同语义取 false
   *  - 回复语义与 sendContact/sendSticker 一致 (replyToMessageId > 0 时附 inputMessageReplyToMessage)
   *  R16: 载荷构造移入 network/tdtools/DiceConsts.buildDiceContent
   */
  async sendDice(chatId: number, emoji: string,
    replyToMessageId: number = 0): Promise<Record<string, Object>> {
    const content: Record<string, Object> = buildDiceContent(emoji);
    const params: Record<string, Object> = { 'chat_id': chatId, 'input_message_content': content };
    if (replyToMessageId > 0) {
      const reply: Record<string, Object> = { '@type': 'inputMessageReplyToMessage', 'message_id': replyToMessageId };
      params['reply_to'] = reply;
    }
    return await this.sendFn('sendMessage', params);
  }

  // ==================== 游戏 (域 38; inputMessageGame td_api.h:13710) ====================

  /**
   * 发送游戏消息 (sendMessage + inputMessageGame, td_api.h:13710-13718; 域 38-3 分享游戏)。
   *  - botUserId: 游戏 bot 的用户 id (源消息 viaBotId, 兜底 fromId — GameBubble 打开链路同款)
   *  - gameShortName: game.short_name (打开链接 https://t.me/<bot>?game=<short_name> 同源)
   *  - 目标会话权限: can_send_other_messages 过滤在 UI 层 (ShareGamePanel, 见 Dialogs
   *    updateChatPermissions 映射注释 — 贴纸/动画/游戏归 can_send_other_messages)
   *  - 回复语义与 sendDice/sendSticker 一致 (replyToMessageId > 0 时附 inputMessageReplyToMessage)
   */
  async sendGame(chatId: number, botUserId: number, gameShortName: string,
    replyToMessageId: number = 0): Promise<Record<string, Object>> {
    const content: Record<string, Object> = {
      '@type': 'inputMessageGame',
      'bot_user_id': botUserId,
      'game_short_name': gameShortName,
    };
    const params: Record<string, Object> = { 'chat_id': chatId, 'input_message_content': content };
    if (replyToMessageId > 0) {
      const reply: Record<string, Object> = { '@type': 'inputMessageReplyToMessage', 'message_id': replyToMessageId };
      params['reply_to'] = reply;
    }
    return await this.sendFn('sendMessage', params);
  }

  // ==================== 骰子白名单动态化 (R15 10c) ====================

  /** 当前骰子白名单 (初始 = DICE_EMOJI_DEFAULT; getApplicationConfig 拉取成功 / updateDiceEmojis
   *  事件到达后整体替换; 失败/缺失保持现状, 不做破坏性清空) */
  private diceEmojiList: string[] = DICE_EMOJI_DEFAULT.slice();
  /** 白名单变更监听 (EmojiPanel 订阅驱动骰子行动态渲染; 组件卸载须配对 remove 防泄漏) */
  private diceListeners: Set<(list: string[]) => void> = new Set();
  /** appConfig 拉取状态: fetched 成功置位 (会话内只拉一次), fetching 防并发重入 */
  private diceFetched: boolean = false;
  private diceFetching: boolean = false;
  /** updateDiceEmojis 事件订阅已挂标记 (只挂一次; 经注入的 subscribeUpdates 订阅, 不改 routeEvent) */
  private diceSubscribed: boolean = false;

  /** 当前骰子白名单 (同步返回当前值; 未拉取/拉取失败时 = DICE_EMOJI_DEFAULT; EmojiPanel 初始渲染用) */
  getDiceEmojis(): string[] {
    return this.diceEmojiList.slice();
  }

  /** 订阅骰子白名单变化 (拉取成功与 updateDiceEmojis 事件均触发; 回调内勿做重活) */
  onDiceEmojisChange(cb: (list: string[]) => void): void {
    this.diceListeners.add(cb);
  }

  removeDiceEmojisChangeListener(cb: (list: string[]) => void): void {
    this.diceListeners.delete(cb);
  }

  /** 触发骰子白名单刷新 (幂等):
   *  - 首次调用挂 updateDiceEmojis 事件订阅 (td_api.h:38694 服务端白名单变更推送);
   *  - getApplicationConfig (td_api.h:46985, 与 MainWindow 探活同源方法) 拉取 emojies_send_dice;
   *    成功置 fetched 会话内不再拉, 失败可下次重试。
   *  解析形态: TDLib JSON 接口把 JsonValue 序列化为 jsonValueObject{members:[{key,value}]} 包裹
   *  (生成序列化器 td_api_json_6.cpp:1944 为权威实现), 逐层解包取 emojies_send_dice;
   *  服务端本键语义同 TDLib ConfigManager.cpp:1593 解析 (jsonArray of emoji string) */
  refreshDiceEmojis(): void {
    if (!this.diceSubscribed) {
      this.diceSubscribed = true;
      this.subscribeUpdates((update: Record<string, Object>) => {
        if (update['@type'] !== 'updateDiceEmojis') return;
        const emojis = update['emojis'] as string[] | undefined;
        if (Array.isArray(emojis) && emojis.length > 0) {
          this.applyDiceEmojis(emojis);
        }
      });
    }
    if (this.diceFetched || this.diceFetching) return;
    this.diceFetching = true;
    this.sendFn('getApplicationConfig', {}, 10000).then((res: Record<string, Object>) => {
      const list = parseDiceEmojisFromConfig(res['config'] as Record<string, Object> | undefined);
      if (list !== null) {
        this.diceFetched = true;
        this.applyDiceEmojis(list);
      }
    }).catch(() => {
      // 拉取失败 (离线/超时): 保持当前白名单 (默认值), 下次面板打开重试
    }).finally(() => {
      this.diceFetching = false;
    });
  }

  /** 应用新白名单并通知监听者 */
  private applyDiceEmojis(list: string[]): void {
    this.diceEmojiList = list;
    this.diceListeners.forEach((cb) => {
      try { cb(list); } catch (e) { /* 忽略单个监听者异常 */ }
    });
  }

  // ==================== stake dice (R18B 38-5; getStakeDiceState td_api.h:52512, stakeDiceState :30718,
  // ==================== updateStakeDiceState :38711, inputMessageStakeDice :13788) ====================

  /** stake dice 全局状态缓存 (getStakeDiceState 前置查询结果 + updateStakeDiceState 事件持续刷新;
   *  null=未查询/查询失败/不可用; 金额单位 nanoTON) */
  private stakeState: TGStakeDiceState | null = null;
  /** stake 状态变更监听 (EmojiPanel 订阅驱动 stake 入口显隐/金额选项; 卸载须配对 remove 防泄漏) */
  private stakeListeners: Set<(s: TGStakeDiceState | null) => void> = new Set();
  /** 前置查询状态: fetched 成功置位 (会话内只查一次), fetching 防并发重入 */
  private stakeFetched: boolean = false;
  private stakeFetching: boolean = false;
  /** updateStakeDiceState 事件订阅已挂标记 (只挂一次; 经注入的 subscribeUpdates 订阅) */
  private stakeSubscribed: boolean = false;

  /** 当前 stake dice 状态 (同步返回缓存; null=不可用; EmojiPanel 初始渲染用) */
  getStakeDiceStateCached(): TGStakeDiceState | null {
    return this.stakeState;
  }

  /** 订阅 stake 状态变化 (前置查询成功与 updateStakeDiceState 事件均触发; 回调内勿做重活) */
  onStakeDiceStateChange(cb: (s: TGStakeDiceState | null) => void): void {
    this.stakeListeners.add(cb);
  }

  removeStakeDiceStateChangeListener(cb: (s: TGStakeDiceState | null) => void): void {
    this.stakeListeners.delete(cb);
  }

  /** 前置查询 stake dice 全局状态 (getStakeDiceState, td_api.h:52512; 幂等: 会话内只查一次,
   *  失败可下次重试):
   *  - 首次调用挂 updateStakeDiceState 事件订阅 (td_api.h:38711 服务端状态实时推送,
   *    state_hash 变更/开奖后自动刷新缓存并通知监听);
   *  - 查询成功 (含 state_hash 为空 = 当前不可 stake) 置 fetched 并通知; 失败保持现状 */
  refreshStakeDiceState(): void {
    if (!this.stakeSubscribed) {
      this.stakeSubscribed = true;
      this.subscribeUpdates((update: Record<string, Object>) => {
        if (update['@type'] !== 'updateStakeDiceState') return;
        this.stakeState = parseStakeDiceState(update['state'] as Record<string, Object> | undefined);
        this.stakeListeners.forEach((cb) => {
          try { cb(this.stakeState); } catch (e) { /* 忽略单个监听者异常 */ }
        });
      });
    }
    if (this.stakeFetched || this.stakeFetching) return;
    this.stakeFetching = true;
    this.sendFn('getStakeDiceState', {}, 10000).then((res: Record<string, Object>) => {
      this.stakeFetched = true;
      this.stakeState = parseStakeDiceState(res as Record<string, Object>);
      this.stakeListeners.forEach((cb) => {
        try { cb(this.stakeState); } catch (e) { /* 忽略单个监听者异常 */ }
      });
    }).catch(() => {
      // 查询失败 (离线/超时/无 stake 能力): 保持现状 (null), 下次面板打开重试
    }).finally(() => {
      this.stakeFetching = false;
    });
  }

  /**
   * 发送 stake dice (sendMessage + inputMessageStakeDice, td_api.h:13788-13805)。
   *  - stakeGramAmount: 押注金额 nanoTON (1 TON=1e9; 建议取值见 stake 状态 suggested_stake_gram_amounts)
   *  - state_hash 来自前置查询缓存 (refreshStakeDiceState/getStakeDiceStateCached); 未查询或哈希为空
   *    抛错 (调用方已按面板入口门控, 此处兜底防载荷非法)
   *  - 回复语义与 sendDice 一致 (replyToMessageId > 0 时附 inputMessageReplyToMessage)
   */
  async sendStakeDice(chatId: number, stakeGramAmount: number,
    replyToMessageId: number = 0): Promise<Record<string, Object>> {
    const st = this.stakeState;
    if (st === null || st.stateHash.length === 0) {
      throw new Error('stake dice state unavailable');
    }
    const content: Record<string, Object> = buildStakeDiceContent(st.stateHash, stakeGramAmount);
    const params: Record<string, Object> = { 'chat_id': chatId, 'input_message_content': content };
    if (replyToMessageId > 0) {
      const reply: Record<string, Object> = { '@type': 'inputMessageReplyToMessage', 'message_id': replyToMessageId };
      params['reply_to'] = reply;
    }
    return await this.sendFn('sendMessage', params);
  }

  // ==================== GIF / 动画 (对应 Android AnimatedFileDrawable / MediaDataController savedGifs) ====================

  /**
   * 已收藏 GIF 列表 (getSavedAnimations, td_api.h:52283 → Animations.animations[])。
   * 每个 animation 含: id(int64) / duration / width / height / file_name / mime_type
   *   / animation(file: File) / thumbnail.thumbnail.file(File) / minithumbnail
   * GIF 搜索需走 inline query (@gif bot), 本方法只取已收藏 (最常用场景)。
   */
  async getSavedAnimations(): Promise<Record<string, Object>> {
    return await this.sendFn('getSavedAnimations', {});
  }

  /** 收藏 GIF (addSavedAnimation, td_api.h:41985; animation 为 InputFile, 用 inputFileId 引用远端文件) */
  async addSavedAnimation(fileId: number): Promise<Record<string, Object>> {
    const inputFile: Record<string, Object> = { '@type': 'inputFileId', 'id': fileId };
    return await this.sendFn('addSavedAnimation', { 'animation': inputFile });
  }

  /** 取消收藏 GIF (removeSavedAnimation, td_api.h:55963) */
  async removeSavedAnimation(fileId: number): Promise<Record<string, Object>> {
    const inputFile: Record<string, Object> = { '@type': 'inputFileId', 'id': fileId };
    return await this.sendFn('removeSavedAnimation', { 'animation': inputFile });
  }

  /** @gif 官方 bot chat id 缓存 (阶段三X.3, 首次 searchGifs 时解析) */
  private gifBotId: number = 0;

  /**
   * GIF 搜索 (G1.1 v4.0 核验修正): 对官方 @gif bot 发起 getInlineQueryResults。
   * TDLib schema (td_api.h:50157) 要求字段 bot_user_id (非 sender_chat_id)、
   * 方法名 getInlineQueryResults (非 inlineQuery)。
   * 返回 InlineQueryResults { next_offset, results[] },
   * results[i] = inlineQueryResultAnimation 携带 animation 字段 (Animation 对象), 与 GifPanel 消费约定一致。
   */
  async searchGifs(chatId: number, query: string, offset: string = ''): Promise<Record<string, Object>> {
    if (this.gifBotId === 0) {
      // 域类不自持会话查询: 内联 sendFn('searchPublicChat') 解析 @gif (原 TDLibService.searchPublicChat
      // 即薄包装 send('searchPublicChat', {username}), 无额外逻辑)
      const c = await this.sendFn('searchPublicChat', { 'username': 'gif' });
      this.gifBotId = c['id'] !== undefined ? (c['id'] as number) : 0;
    }
    if (this.gifBotId <= 0) {
      throw new Error(rs('gif_bot_unavailable', 'GIF bot 不可用'));
    }
    return await this.sendFn('getInlineQueryResults', {
      'bot_user_id': this.gifBotId,
      'chat_id': chatId,
      'query': query,
      'offset': offset,
    });
  }

  // ==================== 自定义 emoji 贴纸 (域2c #15) ====================

  /** 获取自定义 emoji 贴纸 (getCustomEmojiStickers, td_api.h:49075, 字段 custom_emoji_ids int64 数组;
   *  域2c #15) */
  async getCustomEmojiStickers(customEmojiIds: number[]): Promise<Record<string, Object>> {
    return await this.sendFn('getCustomEmojiStickers', { 'custom_emoji_ids': customEmojiIds });
  }
}

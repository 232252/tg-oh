/**
 * ChatFacade — 聊天门面 (文档 §3.11)
 *
 * 职责: 应用服务门面。UI 要聊天数据、发消息、投票、表情反应、贴纸、位置等, 只找 Facade。
 * 返回 DTO/mediaRef, 不暴露 raw TdLib JSON。
 *
 * 文档 §15.1: ets/ui 不引用 TdLib — 本 Facade 是 UI 与 TDLibService 之间的唯一中介。
 * 文档 §18: ChatFacade 只出 DTO/mediaRef。
 *
 * 阶段G: 所有 ets/ui 文件迁移到 ChatFacade 后, ets/ui 不再直引 TDLibService。
 */
import { TDLibService } from '../network/TDLibService';
import { Logger } from '../system/Logger';
import { handleReportResult, ReportFlowHooks } from '../pc/common/ReportFlow';
import { UIContext } from '@kit.ArkUI';

const L: Logger = Logger.module('ChatFacade');

/**
 * 聊天门面。单例。
 * UI 只通过本 Facade 进行聊天操作和数据查询。
 */
export class ChatFacade {
  private static inst: ChatFacade | null = null;
  private svc: TDLibService;

  private constructor() {
    this.svc = TDLibService.getInstance();
  }

  static get(): ChatFacade {
    if (ChatFacade.inst === null) {
      ChatFacade.inst = new ChatFacade();
    }
    return ChatFacade.inst;
  }

  // ── 聊天/用户查询 ──

  /** 获取聊天 (getChat) */
  async getChat(chatId: number, timeoutMs: number = 15000): Promise<Record<string, Object>> {
    return await this.svc.getChat(chatId, timeoutMs);
  }

  /** 获取秘密聊天 (getSecretChat) */
  async getSecretChat(secretChatId: number, timeoutMs: number = 15000): Promise<Record<string, Object>> {
    return await this.svc.getSecretChat(secretChatId, timeoutMs);
  }

  /** 创建私聊 (createPrivateChat) */
  async createPrivateChat(userId: number, timeoutMs: number = 15000): Promise<Record<string, Object>> {
    return await this.svc.createPrivateChat(userId, timeoutMs);
  }

  /** 获取用户 (getUser) */
  async getUser(userId: number): Promise<Record<string, Object>> {
    return await this.svc.getUser(userId);
  }

  // ── 联系人操作 ──

  /** 添加联系人 (addContact) */
  async addContact(userId: number, firstName: string, lastName: string, phoneNumber: string = '', sharePhoneNumber: boolean = false): Promise<void> {
    await this.svc.addContact(userId, firstName, lastName, phoneNumber, sharePhoneNumber);
  }

  /** 分享手机号 (sharePhoneNumber) */
  async sharePhoneNumber(userId: number): Promise<Record<string, Object>> {
    return await this.svc.sharePhoneNumber(userId);
  }

  /** 拉黑/取消拉黑 (setMessageSenderBlocked) */
  async setMessageSenderBlocked(senderId: number, isUser: boolean, blocked: boolean): Promise<void> {
    await this.svc.setMessageSenderBlocked(senderId, isUser, blocked);
  }

  // ── 聊天操作栏 ──

  /** 移除聊天操作栏 (removeChatActionBar) */
  async removeChatActionBar(chatId: number): Promise<Record<string, Object>> {
    return await this.svc.removeChatActionBar(chatId);
  }

  /** 举报聊天 (reportChat) */
  async reportChat(chatId: number, optionIdBase64: string, messageIds: number[], text: string): Promise<Record<string, Object>> {
    return await this.svc.reportChat(chatId, optionIdBase64, messageIds, text);
  }

  /** 处理举报结果四态分派 (封装 ReportFlow.handleReportResult; UI 经本门面调用, 不直引 TDLibService) */
  async reportChatWithResult(chatId: number, messageIds: number[], ui: UIContext, r: Record<string, Object>, hooks?: ReportFlowHooks): Promise<void> {
    await handleReportResult(this.svc, chatId, messageIds, ui, r, hooks);
  }

  // ── 投票操作 ──

  /** 获取投票选项属性 (getPollOptionProperties) */
  async getPollOptionProperties(chatId: number, messageId: number, optionId: string): Promise<Record<string, Object>> {
    return await this.svc.getPollOptionProperties(chatId, messageId, optionId);
  }

  /** 删除投票选项 (deletePollOption) */
  async deletePollOption(chatId: number, messageId: number, optionId: string): Promise<void> {
    await this.svc.deletePollOption(chatId, messageId, optionId);
  }

  /** 获取消息链接 (getMessageLink) */
  async getMessageLink(chatId: number, messageId: number): Promise<string> {
    return await this.svc.getMessageLink(chatId, messageId);
  }

  /** 设置投票答案 (setPollAnswer) */
  async setPollAnswer(chatId: number, messageId: number, optionIds: number[]): Promise<void> {
    await this.svc.setPollAnswer(chatId, messageId, optionIds);
  }

  /** 添加投票选项 (addPollOption) */
  async addPollOption(chatId: number, messageId: number, text: string): Promise<void> {
    await this.svc.addPollOption(chatId, messageId, text);
  }

  /** 发送消息内容 (sendMessageContent) */
  async sendMessageContent(chatId: number, content: Record<string, Object>, scheduleDate: number = 0, silent: boolean = false, topicId: number = 0, replyToMessageId: number = 0): Promise<Record<string, Object>> {
    return await this.svc.sendMessageContent(chatId, content, scheduleDate, silent, topicId, replyToMessageId);
  }

  // ── 表情反应 ──

  /** 获取表情反应信息 (getEmojiReaction) */
  async getEmojiReaction(emoji: string): Promise<Record<string, Object>> {
    return await this.svc.getEmojiReaction(emoji);
  }

  /** 设置消息反应 (setMessageReaction) */
  async setMessageReaction(chatId: number, messageId: number, emoji: string, isBig: boolean = false, customEmojiId: string = ''): Promise<void> {
    await this.svc.setMessageReaction(chatId, messageId, emoji, isBig, customEmojiId);
  }

  /** 移除消息反应 (removeMessageReaction) */
  async removeMessageReaction(chatId: number, messageId: number, emoji: string = '', customEmojiId: string = ''): Promise<void> {
    await this.svc.removeMessageReaction(chatId, messageId, emoji, customEmojiId);
  }

  // ── 贴纸 ──

  /** 获取贴纸集 (getStickerSet) */
  async getStickerSet(setId: string): Promise<Record<string, Object>> {
    return await this.svc.getStickerSet(setId);
  }

  /** 安装/卸载贴纸集 (changeStickerSet) */
  async changeStickerSet(setId: string, isInstalled: boolean, isArchived: boolean = false): Promise<Record<string, Object>> {
    return await this.svc.changeStickerSet(setId, isInstalled, isArchived);
  }

  // ── 位置共享 ──

  /** 是否有活跃的实时位置 (hasLiveLocation) */
  hasLiveLocation(chatId: number): boolean {
    return this.svc.hasLiveLocation(chatId);
  }

  /** 获取地图缩略图文件 (getMapThumbnailFile) */
  async getMapThumbnailFile(latitude: number, longitude: number, zoom: number = 16, width: number = 320, height: number = 180, scale: number = 2, chatId: number = 0): Promise<Record<string, Object>> {
    return await this.svc.getMapThumbnailFile(latitude, longitude, zoom, width, height, scale, chatId);
  }

  /** 发送位置 (sendLocation) */
  async sendLocation(chatId: number, latitude: number, longitude: number,
    horizontalAccuracy: number = 0, replyToMessageId: number = 0): Promise<Record<string, Object>> {
    return await this.svc.sendLocation(chatId, latitude, longitude, horizontalAccuracy, replyToMessageId);
  }

  /** 发送场所 (sendVenue) */
  async sendVenue(chatId: number, latitude: number, longitude: number, title: string, address: string,
    provider: string = 'telegram', venueId: string = '', venueType: string = '',
    replyToMessageId: number = 0): Promise<Record<string, Object>> {
    return await this.svc.sendVenue(chatId, latitude, longitude, title, address, provider, venueId, venueType, replyToMessageId);
  }

  /** 发起直播位置共享 (startLiveLocation) */
  async startLiveLocation(chatId: number, latitude: number, longitude: number,
    livePeriod: number = 3600, heading: number = 0, proximityAlertRadius: number = 0,
    replyToMessageId: number = 0): Promise<Record<string, Object>> {
    return await this.svc.startLiveLocation(chatId, latitude, longitude, livePeriod, heading, proximityAlertRadius, replyToMessageId);
  }

  /** 停止实时位置共享 (stopLiveLocation) */
  async stopLiveLocation(chatId: number, messageId: number = 0): Promise<Record<string, Object> | null> {
    return await this.svc.stopLiveLocation(chatId, messageId);
  }

  // ── 消息操作 ──

  /** 标记消息内容已打开 (openMessageContent — 语音已听上报) */
  async openMessageContent(chatId: number, messageId: number): Promise<void> {
    await this.svc.openMessageContent(chatId, messageId);
  }

  // ── 网络 ──

  /** 设置网络类型为 Other (桌面默认, 连接重试) */
  async setNetworkTypeOther(): Promise<Record<string, Object>> {
    return await this.svc.setNetworkTypeOther();
  }

  // ── 会话设置 ──

  /** 设置会话静音时长 (setChatMuteFor) */
  async setChatMuteFor(chatId: number, muteForSeconds: number): Promise<void> {
    await this.svc.setChatMuteFor(chatId, muteForSeconds);
  }
}

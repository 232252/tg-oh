/**
 * UiStore —— 打开链唯一真源 (契约 docs/HARMONYOS-UI-REFACTOR.md §4.2)。
 *
 * 任何入口 (会话行点击 / 深链 / 通知 / 搜索 / 分享入参) 打开会话必须走 openChat():
 *   - selectedChatId: 当前会话唯一真源, 各栏只读本字段, 不再各自 @Local 一份;
 *   - generation: 每次 openChat 自增, 重复点同一会话也变化, 面板 @Monitor('generation') 必触发;
 *   - jumpMessageId: openChat 附带 messageId 时写入, HistoryPanel 消费后清零。
 *
 * 禁止再通过 post(TGEvent.OpenChat) 扇出打开会话;总线只承载深链/切号/返回等跨模块系统事件,
 * 消费后调用 openChat。
 */
import { Dialogs } from '../data/Dialogs';

@ObservedV2
export class UiStore {
  private static instance: UiStore;

  /** 当前会话 chatId (0 = 未打开) */
  @Trace selectedChatId: number = 0;
  /** 打开代次: 每次 openChat 自增, 同 chatId 重开也生效 */
  @Trace generation: number = 0;
  /** 本次打开附带的消息跳转 (0 = 无); HistoryPanel 首屏完成后消费并清零 */
  @Trace jumpMessageId: number = 0;

  static getInstance(): UiStore {
    if (!UiStore.instance) {
      UiStore.instance = new UiStore();
    }
    return UiStore.instance;
  }

  /** 打开会话唯一入口。messageId 可选 (跳消息); reason 用于日志/审计, 不进渲染。
   *  chatId 必须是有限且非 0 的数 (群/频道为负, 仅 0 表示未打开, NaN/Infinity 视为非法)。
   */
  openChat(chatId: number, messageId?: number, reason?: string): void {
    if (!Number.isFinite(chatId) || chatId === 0) {
      console.warn(`UiStore.openChat: 非法 chatId=${chatId} (reason=${reason ?? ''})`);
      return;
    }
    this.selectedChatId = chatId;
    this.generation++;
    this.jumpMessageId = messageId !== undefined && Number.isFinite(messageId) && messageId > 0 ? messageId : 0;
    // R6-9: 数据层选中同步 — 深链 (TGLinkRouter/DeepLinkService/通知) 直调 openChat 时
    // 原链缺 Dialogs.select, 左栏高亮与右侧 InfoPanel (只订阅 Dialogs fanout) 不跟随。
    // 在唯一入口补齐 = "打开会话"不变量: 真源 + 数据层选中两步齐备 (对齐 openChatViaUiStore
    // 两步范式)。先置真源再 select, fanout 重入时两源一致; closeChat 不补 select(0) —
    // 返回列表保留最后高亮是既有行为。
    Dialogs.getInstance().select(chatId);
    console.info(`UiStore.openChat: chatId=${chatId} gen=${this.generation} msg=${this.jumpMessageId} reason=${reason ?? ''}`);
  }

  /** HistoryPanel 首屏完成后取跳转目标 (取走即清零, 防二次消费) */
  consumeJumpMessageId(): number {
    const id = this.jumpMessageId;
    this.jumpMessageId = 0;
    return id;
  }

  /** 关闭当前会话 (返回列表 / 切号前) */
  closeChat(): void {
    this.selectedChatId = 0;
    this.generation++;
    this.jumpMessageId = 0;
  }

  /** 切号 / 登出: 清内容, 不重订阅 (契约 §1.2) */
  reset(): void {
    this.selectedChatId = 0;
    this.generation = 0;
    this.jumpMessageId = 0;
  }
}

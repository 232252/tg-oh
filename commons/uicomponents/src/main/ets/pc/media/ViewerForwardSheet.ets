import { ForwardPanel } from '../dialogs/ForwardPanel';

/**
 * PC 风媒体查看器 — 转发面板 Sheet 内容 (从 MediaViewer.ets forwardSheetBuilder 移出, R64-1c)
 * 来源: MediaViewer.ets L1493-1507 — 单一职责
 * - 纯 props/回调驱动: 转发目标选择由 ForwardPanel 组件自处理, 本组件只承载
 *   Sheet 内容布局 (居中) 与数据下行 (fromChatId/messageIds)
 * - Sheet 本体 (bindSheet + $$showForward + forwardSheetOptions) 保留在 MediaViewer:
 *   bindSheet 必须绑定宿主组件状态 (坑 #10 二次打开无残留由 Sheet 重建保证), 本组件不重复
 * - 每次打开随 Sheet 重建实例, 无内部状态残留
 */
@ComponentV2
export struct ViewerForwardSheet {

  /** 所属会话 id (转发 fromChatId; 群/频道负 id 合法, 0 由调用方守卫) */
  @Param chatId: number = 0;
  /** 当前媒体消息 id (转发 messageIds 唯一元素; 随 MediaViewer 导航同步) */
  @Param messageId: number = 0;
  /** 关闭回调 (父组件复位 showForward + 焦点收回 refocusRoot; ForwardPanel 内部关闭钮触发) */
  @Param onClose: () => void = () => {};

  build() {
    // 居中承载 (原 forwardSheetBuilder 同款): ForwardPanel 自带卡片外观与全部交互
    Column() {
      ForwardPanel({
        fromChatId: this.chatId,
        messageIds: [this.messageId],
        onClose: this.onClose
      })
    }
    .width('100%')
    .height('100%')
    .justifyContent(FlexAlign.Center)
  }
}

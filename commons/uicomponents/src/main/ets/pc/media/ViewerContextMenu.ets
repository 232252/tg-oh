import { rs } from '@tgoh/core';
import { SYM_TRASH } from '../common/PCSymbols';

/**
 * PC 风媒体查看器 — 右键/长按菜单内容 (从 MediaViewer.ets viewerCtxMenu 移出, R64-1c)
 * 来源: MediaViewer.ets L1552-1573 — 单一职责
 * - 纯 props/回调驱动: 转发/删除/举报逻辑保留在 MediaViewer, 本组件只做分支判定与菜单项渲染
 * - 分支结构与原 builder 逐字一致: 头像照片举报上下文优先 (reportPhotoChatId 且当前项
 *   fileId>0), 否则消息上下文 (chatId 且 messageId>0) 出 转发/删除;
 *   两分支都不命中 → 空 build (if/else 无匹配分支不渲染) → 不出菜单, 防死项
 * - 挂载: MediaViewer 保留 thin @Builder viewerCtxMenu 包装本组件 (bindContextMenu 的
 *   CustomBuilder 必须为宿主组件成员 @Builder); RightClick + LongPress 双绑不变
 */
@ComponentV2
export struct ViewerContextMenu {

  /** 头像照片举报上下文 chat_id (0 = 不启用举报, 普通消息媒体查看器) */
  @Param reportPhotoChatId: number = 0;
  /** 当前照片的举报 file.id (父组件逐项数组/固定参数折算后下行 — 与当前显示照片一致) */
  @Param reportFileId: number = 0;
  /** 所属会话 id (转发/删除 fromChatId/chat_id; 群/频道负 id 合法, 0 = 不启用) */
  @Param chatId: number = 0;
  /** 当前媒体消息 id (转发/删除 messageId; <=0 = 不启用) */
  @Param messageId: number = 0;
  /** 转发 (父组件 openForward: 打开转发面板 Sheet) */
  @Param onForward: () => void = () => {};
  /** 删除 (父组件 confirmDelete: 撤回/仅本端确认对话框) */
  @Param onDelete: () => void = () => {};
  /** 举报照片 (父组件 reportChatPhotoAction: 原因选单四档 → reportChatPhoto) */
  @Param onReport: () => void = () => {};

  build() {
    // 分支判定与原 builder 逐字一致 (39-4: 举报上下文优先于转发/删除)
    if (this.reportPhotoChatId !== 0 && this.reportFileId > 0) {
      Menu() {
        MenuItem({ content: rs('report_photo', '举报照片') })
          .onClick(() => { this.onReport(); })
      }
    } else if (this.chatId !== 0 && this.messageId > 0) {
      Menu() {
        MenuItem({ content: rs('forward_icon', '↪ 转发') })
          .onClick(() => { this.onForward(); })
        MenuItem({ content: rs('delete', '删除'), startIcon: SYM_TRASH })
          .onClick(() => { this.onDelete(); })
      }
    }
  }
}

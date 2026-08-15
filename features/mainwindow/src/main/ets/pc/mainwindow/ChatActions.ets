import { UIContext, promptAction } from '@kit.ArkUI';
import { Dialogs, rs, showClearHistoryDialog } from '@tgoh/core';
import { TDLibService } from '@tgoh/core';
import { Notifier } from '@tgoh/core';

/**
 * 聊天操作组 (从 MainWindow 拆出): 打开归档 / 设置静音 / 置顶 / 清空历史 / 删除会话。
 * 纯 TDLib + 弹窗/toast, 经构造注入的 UIContext 弹出 (非组件类无 this.getUIContext(), 注入的
 * UIContext 绑定窗口上下文, 弹窗/toast 均经其 getPromptAction() — 组件上下文内取 promptAction
 * 优于全局导入, 见 docs/pitfalls/kit-arkui.md); 选中会话直接读 Dialogs 单例,
 * 归档打开的会话切换经 onSelect 回调上抛 (页面负责 1 栏视图联动)。
 */
export class ChatActions {
  private ui: UIContext;
  private onSelect: (id: number) => void;

  constructor(ui: UIContext, onSelect: (id: number) => void) {
    this.ui = ui;
    this.onSelect = onSelect;
  }

  /** 当前选中会话 id (无选中=0) */
  private currentChatId(): number {
    const d = Dialogs.getInstance().getSelected();
    return d ? d.id : 0;
  }

  /** Ctrl+9 打开归档。
   *  归档区展开状态是 DialogsScreen 内部 @Local (showArchived, MainWindow 不可达), 退化为:
   *  加载归档列表后打开第一个归档会话, 空归档/加载失败 toast 兜底。 */
  openArchive(): void {
    const d = Dialogs.getInstance();
    d.loadArchived().then(() => {
      const list = d.getArchivedList();
      if (list.length === 0) {
        this.ui.getPromptAction().showToast({ message: rs('archive_empty', '暂无归档会话') });
        return;
      }
      this.onSelect(list[0].id);
      this.ui.getPromptAction().showToast({ message: rs('archive_opened', '已打开归档') });
    }).catch(() => {
      this.ui.getPromptAction().showToast({ message: rs('archive_open_failed', '打开归档失败') });
    });
  }

  /** 设置静音时长 (秒): 0=取消, 3600=1小时, 28800=8小时, 172800=2天, 2147483647=永久 */
  async setMuteFor(seconds: number): Promise<void> {
    const cid = this.currentChatId();
    if (cid <= 0) return;
    try {
      await TDLibService.getInstance().setChatMuteFor(cid, seconds);
      this.ui.getPromptAction().showToast({ message: seconds === 0 ? rs('unmuted', '已取消静音') : rs('muted', '已静音') });
    } catch (e) {
      this.ui.getPromptAction().showToast({ message: rs('action_failed', '操作失败') });
    }
  }

  /** 标为已读/标为未读切换 (顶栏 ⋯ 菜单 onMenuUnread → 本方法)。
   *  当前未读 → 标为已读 (viewMessages force_read); 当前已读 → 标为未读 (toggleChatIsMarkedAsUnread),
   *  两者均为 TDLibService 已封装接口。 */
  async toggleMarkUnread(): Promise<void> {
    const cid = this.currentChatId();
    if (cid <= 0) return;
    const d = Dialogs.getInstance().getSelected();
    // 本地未读态权威判定 (与 TGChatHeader.localUnread 同源: 未读计数>0 或标为未读)
    const unread: boolean = d !== undefined && (d.unreadCount > 0 || d.markAsUnread);
    try {
      if (unread) {
        // RB-7 回归修复: 空会话但 markAsUnread 为真时放行走清除标记 (toggleChatUnread(false)),
        // 否则标未读后的空会话被恒拦截成操作死端 (未读徽标永无法清除)
        if (d !== undefined && d.topMessageId <= 0 && !d.markAsUnread) {
          this.ui.getPromptAction().showToast({ message: rs('chat_no_messages', '该会话暂无消息') });
          return;
        }
        if (d !== undefined && d.topMessageId <= 0 && d.markAsUnread) {
          await TDLibService.getInstance().toggleChatUnread(cid, false);
          this.ui.getPromptAction().showToast({ message: rs('marked_read_toast', '已标为已读') });
          return;
        }
        await TDLibService.getInstance().markChatAsRead(cid);
        Notifier.getInstance().cancelForChat(cid);
        this.ui.getPromptAction().showToast({ message: rs('marked_read_toast', '已标为已读') });
      } else {
        await TDLibService.getInstance().toggleChatUnread(cid, true);
        this.ui.getPromptAction().showToast({ message: rs('marked_unread_toast', '已标为未读') });
      }
    } catch (e) {
      this.ui.getPromptAction().showToast({ message: rs('action_failed', '操作失败') });
    }
  }

  /** 置顶/取消置顶当前会话 */
  async togglePinChat(): Promise<void> {
    const cid = this.currentChatId();
    if (cid <= 0) return;
    try {
      // 先查服务端最新置顶态再取反: 置顶标志不在 chat 顶层, 在 positions[].is_pinned
      // (chatListMain, 与 TDLibMappers 映射同源); 本地 isPinned 可能陈旧 (快速连点/
      // update 未回流), 直接 !d.isPinned 会重复置顶/取消置顶
      const chat = await TDLibService.getInstance().getChat(cid);
      let pinned: boolean = false;
      const positions = (chat['positions'] as Record<string, Object>[]) ?? [];
      for (const p of positions) {
        const list = p['list'] as Record<string, Object> | undefined;
        if (list !== undefined && (list['@type'] as string) === 'chatListMain'
          && (p['is_pinned'] as boolean) === true) {
          pinned = true;
          break;
        }
      }
      await TDLibService.getInstance().toggleChatPinned(cid, !pinned);
      this.ui.getPromptAction().showToast({ message: pinned ? rs('unpinned', '已取消置顶') : rs('pinned', '已置顶') });
    } catch (e) {
      this.ui.getPromptAction().showToast({ message: rs('action_failed', '操作失败') });
    }
  }

  /** 清空当前会话历史 (确认; 打开确认框时捕获会话 id, 弹窗期间切会话不误清新会话;
   *  R49 F54 A40-P2-1: 共享确认弹窗带「同时为对方删除」勾选, revoke 参数化透传) */
  clearChatHistory(): void {
    const d = Dialogs.getInstance().getSelected();
    if (!d) return;
    // 捕获打开弹窗时的目标会话: 弹窗期间可能切换会话, 执行时重读 currentChatId 会误清新会话
    const targetChatId: number = d.id;
    showClearHistoryDialog(this.ui, targetChatId,
      rs('clear_history', '清空历史'),
      rs('clear_chat_confirm', `确定清空「${d.title}」的聊天记录？此操作不可撤销。`, d.title),
      async (revoke: boolean) => {
        try {
          await TDLibService.getInstance().clearChatHistory(targetChatId, revoke);
          this.ui.getPromptAction().showToast({ message: rs('chat_history_cleared', '已清空历史') });
        } catch (e) {
          this.ui.getPromptAction().showToast({ message: rs('action_failed', '操作失败') });
        }
      });
  }

  /** 删除当前会话 (确认; 打开确认框时捕获会话 id, 弹窗期间切会话不误删新会话) */
  deleteChat(): void {
    const d = Dialogs.getInstance().getSelected();
    if (!d) return;
    // 同 clearChatHistory: 弹窗期间切会话, 执行时重读 currentChatId 会误删新会话
    const targetChatId: number = d.id;
    // showDialog 成功回调 ShowDialogSuccessResponse.index = 按钮声明顺序下标 (0=取消/1=删除);
    // 点遮罩/返回键取消 → Promise reject, 由下方 .catch 静默
    this.ui.getPromptAction().showDialog({
      title: rs('delete_chat_menu', '删除会话'),
      message: rs('delete_chat_menu_confirm', `确定删除「${d.title}」？`, d.title),
      buttons: [
        { text: rs('cancel', '取消'), color: $r('app.color.pc_text_secondary') },
        { text: rs('delete', '删除'), color: $r('app.color.pc_red') },
      ],
    }).then(async (res: promptAction.ShowDialogSuccessResponse) => {
      if (res.index === 1) {
        try {
          await TDLibService.getInstance().deleteChat(targetChatId);
          this.ui.getPromptAction().showToast({ message: rs('deleted', '已删除') });
        } catch (e) {
          this.ui.getPromptAction().showToast({ message: rs('action_failed', '操作失败') });
        }
      }
    }).catch(() => {
      // 弹窗展示失败 (异常环境): 静默
    });
  }
}

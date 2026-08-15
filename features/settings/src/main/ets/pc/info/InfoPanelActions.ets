
 /**
 * InfoPanel 非成员管理的操作逻辑 (F28 第三批从 InfoPanel.ets 抽出)
 *
 * 职责: 群操作/资料操作/开关动作 (静音/置顶/清空历史/创建邀请链接/删除会话/退出群组/
 * 标为已读未读/举报/慢速模式/自动删除) + 纯格式化标签 (类型/成员数/在线态/慢速/自动删除
 * 文案/权限错误判定)。无 UI 无状态: @State 写入经 InfoPanelActionsCb 回调注入,
 * UI 提示/菜单/确认框经 UIContext 回调, 竞态保护经 isActive 回调 (ComposerAttach 同款
 * 回调注入模式, Composer.ets:192)。成员管理相关 (成员列表分页/搜索/封禁/移除) 与依赖
 * @State 的方法 (checkMembership/loadMuteStatus/toggleViewAsTopics 等) 留在 InfoPanel。
 */
import { TGDialog, TGUser, formatLastSeen } from '@tgoh/core';
import { AppConfig } from '@tgoh/core';
import { Dialogs, showClearHistoryDialog } from '@tgoh/core';
import { TDLibService } from '@tgoh/core';
import { reportChatWizard } from '@tgoh/core';
import { promptAction, UIContext } from '@kit.ArkUI';
import { pasteboard } from '@kit.BasicServicesKit';


export interface InfoPanelActionsCb {
  
  isActive: (chatId: number) => boolean;
  
  showToast: (message: string) => void;
  
  // 鸿蒙 API: 与 UIContext.getPromptAction() 返回值对齐 — showDialog/showActionMenu 均返回 Promise,
  // 结果 res.index 为 buttons 下标 (取消/点外 = -1 或 reject); 实现由宿主 InfoPanel 注入, 本类不直接持有 UIContext
  showDialog: (options: promptAction.ShowDialogOptions) => Promise<promptAction.ShowDialogSuccessResponse>;
  
  showActionMenu: (options: promptAction.ActionMenuOptions) => Promise<promptAction.ActionMenuSuccessResponse>;
  
  getUiContext: () => UIContext;
  
  onMuteChanged: (muted: boolean) => void;
  
  /** 48-9/48-13: 会话级通知细项开关回写 (field: 'stories'|'mention'|'pinned', 与 setChatNotifField 契约) */
  onNotifFieldChanged: (field: string, value: boolean) => void;
  
  onSlowModeChanged: (seconds: number) => void;
  
  onAutoDeleteChanged: (seconds: number) => void;
}


export class InfoPanelActions {
  /** i18n: 按资源名取文案 (宿主 UIContext 注入; 缺失回退中文字面量) */
  private rs(key: string, fallback: string, ...args: Array<string | number>): string {
    try {
      const host = this.cb.getUiContext().getHostContext();
      if (host) {
        return host.resourceManager.getStringByNameSync(key, ...args);
      }
    } catch (e) {
      // 资源缺失回退中文字面量
    }
    return fallback;
  }

  private cb: InfoPanelActionsCb;

  constructor(cb: InfoPanelActionsCb) {
    this.cb = cb;
  }

  
  headerStatusText(u: TGUser | undefined): string {
    if (!u) return '';
    if (u.isOnline) return this.rs('infoact_online', '在线');
    return formatLastSeen(u.status, u.lastSeen);
  }

  
  showMuteMenu(chatId: number): void {
    this.cb.showActionMenu({
      title: this.rs('notify_label', '通知'),
      buttons: [
        { text: this.rs('infoact_mute_1h', '静音 1 小时'), color: $r('app.color.pc_text') },
        { text: this.rs('infoact_mute_8h', '静音 8 小时'), color: $r('app.color.pc_text') },
        { text: this.rs('infoact_mute_forever', '永久静音'), color: $r('app.color.pc_text') },
        { text: this.rs('infoact_unmute', '取消静音'), color: $r('app.color.pc_accent') },
      ],
    }).then(async (res: promptAction.ActionMenuSuccessResponse) => {
      const idx: number = res.index;
      if (idx === 0) {
        await this.setMuteSeconds(chatId, 3600);
      } else if (idx === 1) {
        await this.setMuteSeconds(chatId, 28800);
      } else if (idx === 2) {
        await this.setMuteSeconds(chatId, 2147483647);
      } else if (idx === 3) {
        await this.setMuteSeconds(chatId, 0);
      }
    }).catch(() => {});
  }

  private async setMuteSeconds(chatId: number, seconds: number): Promise<void> {
    try {
      await TDLibService.getInstance().setChatMuteFor(chatId, seconds);
      // 竞态保护: await 期间切了会话则丢弃 (isActive 回调, 旧会话静音结果不得写入新会话)
      if (!this.cb.isActive(chatId)) return;
      this.cb.onMuteChanged(seconds > 0);
      this.cb.showToast(seconds === 0 ? this.rs('infoact_unmuted', '已取消静音') : this.rs('infoact_muted', '已静音'));
    } catch (e) {
      if (!this.cb.isActive(chatId)) return;
      this.cb.showToast(this.rs('infoact_op_failed', '操作失败'));
    }
  }

  /** 48-9/48-13: 会话级通知细项开关 (field: 'stories'=故事静音 / 'mention'=提及通知 /
   *  'pinned'=置顶消息通知)。单字段变更走整份合并读写 (TDLibService.setChatNotificationDetails,
   *  一次 RPC), 成功经 onNotifFieldChanged 回写开关态。 */
  async setChatNotifField(chatId: number, field: string, value: boolean): Promise<void> {
    const svc = TDLibService.getInstance();
    try {
      if (field === 'stories') {
        await svc.setChatNotificationDetails(chatId, { muteStories: value });
      } else if (field === 'mention') {
        await svc.setChatNotificationDetails(chatId, { disableMention: value });
      } else if (field === 'pinned') {
        await svc.setChatNotificationDetails(chatId, { disablePinned: value });
      } else {
        return;
      }
      // 竞态保护: await 期间切了会话则丢弃 (isActive 回调, 旧会话开关结果不得写入新会话)
      if (!this.cb.isActive(chatId)) return;
      this.cb.onNotifFieldChanged(field, value);
      this.cb.showToast(field === 'stories'
        ? (value ? this.rs('infoact_stories_muted', '已静音故事') : this.rs('infoact_stories_unmuted', '已开启故事通知'))
        : this.rs('infoact_notif_saved', '通知设置已更新'));
    } catch (e) {
      if (!this.cb.isActive(chatId)) return;
      this.cb.showToast(this.rs('infoact_op_failed', '操作失败'));
    }
  }

  
  async togglePin(chatId: number, wasPinned: boolean): Promise<void> {
    try {
      await TDLibService.getInstance().toggleChatPinned(chatId, !wasPinned);
      // 竞态保护: await 期间切了会话则丢弃 (旧会话置顶结果不得写入新会话)
      if (!this.cb.isActive(chatId)) return;
      this.cb.showToast(wasPinned ? this.rs('infoact_unpinned', '已取消置顶') : this.rs('infoact_pinned', '已置顶'));
    } catch (e) {
      if (!this.cb.isActive(chatId)) return;
      this.cb.showToast(this.rs('infoact_op_failed', '操作失败'));
    }
  }

  
  clearHistory(chatId: number, title: string): void {
    // chatId/title 由调用方弹窗前快照 (确认期间切会话 dialog 会变, 原 this.dialog 捕获点)
    // R49 F54 A40-P2-1: 共享确认弹窗带「同时为对方删除」勾选 (经 cb.getUiContext 打开), revoke 透传
    showClearHistoryDialog(this.cb.getUiContext(), chatId,
      this.rs('infoact_clear_history', '清空历史'),
      this.rs('infoact_clear_history_confirm', '确定清空「%1$s」的聊天记录？此操作不可撤销。', title),
      async (revoke: boolean) => {
        try {
          await TDLibService.getInstance().clearChatHistory(chatId, revoke);
          this.cb.showToast(this.rs('infoact_history_cleared', '已清空历史'));
        } catch (e) {
          this.cb.showToast(this.rs('infoact_op_failed', '操作失败'));
        }
      });
  }

  
  async createInviteLink(chatId: number): Promise<void> {
    try {
      const res = await TDLibService.getInstance().createChatInviteLink(chatId);
      const link = res['invite_link'] as string;
      if (link && link.length > 0) {
        // 鸿蒙 API: pasteboard.createData(MIMETYPE_TEXT_PLAIN, text) + getSystemPasteboard().setData —
        // 写剪贴板无权限限制 (读须 PasteButton 授权, 同 R36 ProxySettingsPanel 先例)
        const data = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, link);
        await pasteboard.getSystemPasteboard().setData(data);
        this.cb.showToast(this.rs('groupcall_invite_copied', '邀请链接已复制'));
      } else {
        this.cb.showToast(this.rs('create_failed', '创建失败'));
      }
    } catch (e) {
      this.cb.showToast(this.rs('create_failed', '创建失败'));
    }
  }

  
  deleteChat(chatId: number, title: string): void {
    this.cb.showDialog({
      title: this.rs('infoact_delete_chat', '删除会话'),
      message: this.rs('infoact_delete_chat_confirm', '确定删除「%1$s」？', title),
      buttons: [
        { text: this.rs('infoact_dialog_cancel', '取消'), color: $r('app.color.pc_text_secondary') },
        { text: this.rs('infoact_dialog_delete', '删除'), color: $r('app.color.pc_red') },
      ],
    }).then(async (res: promptAction.ShowDialogSuccessResponse) => {
      if (res.index === 1) {
        try {
          await TDLibService.getInstance().deleteChat(chatId);
          this.cb.showToast(this.rs('infoact_deleted', '已删除'));
        } catch (e) {
          this.cb.showToast(this.rs('infoact_op_failed', '操作失败'));
        }
      }
    }).catch(() => {});
  }

  
   /**
   * 成员列表权限错误判定 (频道与私密大群对普通成员不开放成员名单,
   * 服务端以此拒绝 getSupergroupMembers/searchChatMembers)
   */
  isMemberListForbidden(e: Object): boolean {
    const err = e as Record<string, Object>;
    const code = err['code'] as number;
    if (code !== 400 && code !== 403) return false;
    const msg = String(err['message'] ?? '');
    return /rights|member list|permission/i.test(msg);
  }

  
   /**
   * 成员数/在线数标签 (入参 tick (infoTick 值) 由 build 读取建立 @State 依赖:
   * __tdChat 计数原地变更 (TGDialog 非 @Observed) 时 onChangeCb bump tick 强制重渲染)
   */
  memberCountLabel(dialog: TGDialog | undefined, showMembers: boolean, tick: number): string {
    if (!dialog || !dialog.__tdChat) return showMembers ? this.rs('infoact_collapse', '收起') : '';
    const mc: number = dialog.__tdChat.memberCount;
    const oc: number = dialog.__tdChat.onlineMemberCount;
    if (mc <= 0 && oc <= 0) return showMembers ? this.rs('infoact_collapse', '收起') : '';
    if (oc > 0) return String(mc) + this.rs('infoact_member_online_sep', ' 成员 · ') + String(oc) + this.rs('infoact_online_suffix', ' 在线');
    return String(mc) + this.rs('infoact_members_suffix', ' 成员');
  }

  
  slowModeLabel(seconds: number): string {
    if (seconds <= 0) return this.rs('infoact_close', '关闭');
    if (seconds === 30) return this.rs('infoact_30s', '30 秒');
    if (seconds === 60) return this.rs('infoact_1m', '1 分钟');
    if (seconds === 300) return this.rs('infoact_5m', '5 分钟');
    if (seconds === 900) return this.rs('infoact_15m', '15 分钟');
    return String(seconds) + this.rs('unit_sec', ' 秒');
  }

  
  showSlowModeMenu(chatId: number): void {
    this.cb.showActionMenu({
      title: this.rs('infoact_slowmode_menu_title', '慢速模式 (成员发送消息间隔)'),
      buttons: [
        { text: this.rs('infoact_close', '关闭'), color: $r('app.color.pc_accent') },
        { text: this.rs('infoact_30s', '30 秒'), color: $r('app.color.pc_accent') },
        { text: this.rs('infoact_1m', '1 分钟'), color: $r('app.color.pc_accent') },
        { text: this.rs('infoact_5m', '5 分钟'), color: $r('app.color.pc_accent') },
        { text: this.rs('infoact_15m', '15 分钟'), color: $r('app.color.pc_accent') },
      ],
    }).then(async (res: promptAction.ShowDialogSuccessResponse) => {
      const delays: number[] = [0, 30, 60, 300, 900];
      if (res.index >= 0 && res.index < delays.length) {
        const secs = delays[res.index];
        try {
          await TDLibService.getInstance().setChatSlowModeDelay(chatId, secs);
          // 竞态保护: await 期间切了会话则丢弃 (isActive 回调, 旧会话慢速模式结果不得写入新会话)
          if (!this.cb.isActive(chatId)) return;
          this.cb.onSlowModeChanged(secs);
          this.cb.showToast(secs > 0 ? this.rs('infoact_slowmode_on', '慢速模式已开启') : this.rs('infoact_slowmode_off', '慢速模式已关闭'));
        } catch (e) {
          if (!this.cb.isActive(chatId)) return;
          this.cb.showToast(this.rs('infoact_op_failed', '操作失败'));
        }
      }
    }).catch(() => {});
  }

  
  autoDeleteLabel(seconds: number): string {
    if (seconds <= 0) return this.rs('infoact_close', '关闭');
    if (seconds < 3600) return String(Math.floor(seconds / 60)) + this.rs('infoact_minutes_suffix', ' 分钟');
    if (seconds < 86400) return String(Math.floor(seconds / 3600)) + this.rs('infoact_hours_suffix', ' 小时');
    return String(Math.floor(seconds / 86400)) + this.rs('infoact_days_suffix', ' 天');
  }

  
  showAutoDeleteMenu(chatId: number): void {
    this.cb.showActionMenu({
      title: this.rs('infoact_autodelete_menu_title', '消息自动删除时间'),
      buttons: [
        { text: this.rs('infoact_close', '关闭'), color: $r('app.color.pc_accent') },
        { text: this.rs('infoact_autodel_1d', '1 天'), color: $r('app.color.pc_accent') },
        { text: this.rs('infoact_autodel_1w', '1 周'), color: $r('app.color.pc_accent') },
        { text: this.rs('infoact_autodel_1m', '1 个月'), color: $r('app.color.pc_accent') },
      ],
    }).then(async (res: promptAction.ShowDialogSuccessResponse) => {
      const times: number[] = [0, 86400, 604800, 2592000];
      if (res.index >= 0 && res.index < times.length) {
        const secs = times[res.index];
        try {
          await TDLibService.getInstance().setChatMessageAutoDeleteTime(chatId, secs);
          // 竞态保护: await 期间切了会话则丢弃 (isActive 回调, 旧会话自动删除结果不得写入新会话)
          if (!this.cb.isActive(chatId)) return;
          this.cb.onAutoDeleteChanged(secs);
          this.cb.showToast(secs > 0 ? this.rs('infoact_autodelete_on', '自动删除已开启') : this.rs('autodelete_off', '自动删除已关闭'));
        } catch (e) {
          if (!this.cb.isActive(chatId)) return;
          this.cb.showToast(this.rs('infoact_op_failed_perm', '操作失败 (可能权限不足)'));
        }
      }
    }).catch(() => {});
  }

  
  leaveChat(chatId: number, isChannel: boolean, title: string): void {
    const label: string = isChannel ? this.rs('infoact_leave_channel', '退订频道') : this.rs('infoact_leave_group', '退出群组');
    this.cb.showDialog({
      title: label,
      message: this.rs('infoact_leave_confirm', '确定%1$s「%2$s」？',
        isChannel ? this.rs('infoact_unsubscribe', '退订') : this.rs('infoact_leave_group_btn', '退出'), title),
      buttons: [
        { text: this.rs('infoact_dialog_cancel', '取消'), color: $r('app.color.pc_text_secondary') },
        { text: label, color: $r('app.color.pc_red') },
      ],
    }).then(async (res: promptAction.ShowDialogSuccessResponse) => {
      if (res.index === 1) {
        try {
          await TDLibService.getInstance().leaveChat(chatId);
          this.cb.showToast(this.rs('infoact_done_prefix', '已') + label);
        } catch (e) {
          this.cb.showToast(this.rs('infoact_op_failed', '操作失败'));
        }
      }
    }).catch(() => {});
  }

  
   /**
   * 标为已读/未读 (已读 → markChatAsRead 清真实未读; 未读 → toggleChatUnread 标记未读)
   */
  async toggleMarkUnread(chatId: number, isUnread: boolean): Promise<void> {
    try {
      if (isUnread) {
        await TDLibService.getInstance().markChatAsRead(chatId);
      } else {
        await TDLibService.getInstance().toggleChatUnread(chatId, true);
      }
      // 竞态保护: await 期间切了会话则丢弃 (旧会话标读结果不得写入新会话)
      if (!this.cb.isActive(chatId)) return;
      this.cb.showToast(isUnread ? this.rs('infoact_read_marked', '已标为已读') : this.rs('infoact_unread_marked', '已标为未读'));
    } catch (e) {
      if (!this.cb.isActive(chatId)) return;
      this.cb.showToast(this.rs('infoact_op_failed', '操作失败'));
    }
  }

  
  async reportChatAction(chatId: number): Promise<void> {
    await reportChatWizard(TDLibService.getInstance(), chatId, this.cb.getUiContext());
  }

  
   /**
   * 会话类型标签 (24-4: ChatType.SavedMessages 死枚举已移除 (mapper 永不产出),
   * 收藏夹判定统一走 dialogId===myId (与 Dialogs.upsert 24-1 标题本地化同源))
   */
  typeLabel(d: TGDialog | undefined): string {
    if (!d) return '';
    if (d.isChannel) return this.rs('infoact_channel', '频道');
    if (d.isGroup) return this.rs('infoact_group', '群组');
    const myId: number = AppConfig.getInstance().currentUserId;
    if (myId > 0 && d.id === myId) return this.rs('infoact_saved_messages', '收藏夹');
    return this.rs('infoact_private', '私聊');
  }

  
   /**
   * 头部副标题标签 (入参 tick 同 memberCountLabel (infoTick @State 依赖,
   * 计数原地变更时强制重渲染))
   */
  headerSubtitleLabel(dialog: TGDialog | undefined, tick: number): string {
    const base: string = this.typeLabel(dialog);
    if (!dialog || !dialog.isGroup || !dialog.__tdChat) return base;
    const mc: number = dialog.__tdChat.memberCount;
    if (mc <= 0) return base;
    return base + ' · ' + String(mc) + this.rs('infoact_members_suffix', ' 成员');
  }

  
   /**
   * 群描述标签 (updateChatDescription/updateSupergroupFullInfo 维护写入 (Dialogs.ets);
   * 经 Dialogs.getById 读最新值 (live 兜底, 归档/文件夹会话亦可命中), 非空才返回。
   * 入参 tick 同 headerSubtitleLabel (infoTick @State 依赖, 描述原地变更时强制重渲染))
   */
  chatDescriptionLabel(dialog: TGDialog | undefined, tick: number): string {
    if (!dialog) return '';
    const live = Dialogs.getInstance().getById(dialog.id);
    const chat = (live ? live.__tdChat : undefined) ?? dialog.__tdChat;
    const desc = chat ? (chat.description ?? '') : '';
    return desc.length > 0 ? desc : '';
  }
}
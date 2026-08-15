import { showConfirmDialog } from '@tgoh/uicomponents';
import { ChatFacade, rs } from '@tgoh/core';
import { Dialogs } from '@tgoh/core';
import { History } from '@tgoh/core';
import { TGUser } from '@tgoh/core';
import { tdUserToTGUser } from '@tgoh/core';
import { TGChatActionBar } from '@tgoh/core';

/**
 * R31-21-5: 对话内「添加到联系人」状态条 (对齐 tdesktop PeerBar / ContactStatus 条)。
 *  TDLib 侧概念 = chat.action_bar (td_api.tl:3634-3659) / updateChatActionBar (tl:10420),
 *  即旧 MTProto peer_bar_settings (PeerBarSetting::AddContact 等) 在本版本 TDLib 的抽象;
 *  服务端下发 → 本条显示, 动作完成后服务端推送 action_bar=null 自动消失 (✕ 走
 *  removeChatActionBar, tl:15481 "without any other action")。
 *  支持类型与按钮 (tdesktop Bar::showState 同款语义):
 *    chatActionBarAddContact      [添加到联系人] (+✕)
 *    chatActionBarSharePhoneNumber [共享手机号] (+✕, 前置确认框)
 *    chatActionBarReportAddBlock   [添加到联系人][拉黑] (+✕)
 *    chatActionBarReportSpam       [举报] (+✕, 群/频道)
 *  chatActionBarInviteMembers / chatActionBarJoinRequest 不属联系人域 (21-5 范围外),
 *  由 HistoryPanel 渲染守卫跳过 (见 HistoryPanel.renderMessageStack)。
 *  样式: TGScheduledBanner 同款 (30 高 / pc_header 底 / 底部 1vp 分隔线), 按钮为填充
 *  accent 胶囊 + 文字次级按钮, 全条 100% 宽由父级 position 定 y。
 */
@ComponentV2
export struct ChatActionBar {

  /** 当前会话操作条 (数据源: History.getActionBar / updateChatActionBar)。
   *  @Prop 单向同步: 父级 @State actionBar 变化 (切会话/服务端推送) 时下传刷新 —
   *  普通成员变量仅初始化赋值一次, 组件复用实例时残留旧会话条 (TGTopicBar 同型坑) */
  @Param bar: TGChatActionBar = { type: '', canUnarchive: false, title: '', isChannel: false, requestDate: 0 };
  /** 动作进行中 (防连点重复提交, 21-10 同款守卫; 按钮 .enabled(!busy) 视觉禁用, R35-FIX-A9) */
  @Local busy: boolean = false;

  /** 当前会话 id (动作 RPC 入参; 随 History 数据源实时取, 不落 props 防跨会话陈旧) */
  private curChatId(): number {
    return History.getInstance().getDialogId();
  }

  private toast(text: string): void {
    this.getUIContext().getPromptAction().showToast({ message: text });
  }

  /** 当前会话对方 user_id (私聊/密聊: chat.type.user_id; 密聊 chat.id != user_id,
   *  Dialogs.__tdUser 缓存 (mapper Chat.ets:75-92 chatTypePrivate/chatTypeSecret 均构造),
   *  未命中时 getChat 兜底取 type.user_id — 与 HistoryActions.blockSenderForReport:838-843 同范式) */
  private async resolveUserId(): Promise<number> {
    const chatId = this.curChatId();
    const dlg = Dialogs.getInstance().getById(chatId);
    const cached: TGUser | undefined = dlg?.__tdUser;
    if (cached !== undefined && cached.id > 0) return cached.id;
    try {
      const raw = await ChatFacade.get().getChat(chatId);
      const ty = raw['type'] as Record<string, Object> | undefined;
      return (ty?.['user_id'] as number) ?? 0;
    } catch (e) {
      return 0;
    }
  }

  /** 当前会话对方 TGUser (添加联系人需 first/last name; 缓存未命中时 getUser 补拉映射) */
  private async currentUser(): Promise<TGUser | undefined> {
    const userId = await this.resolveUserId();
    if (userId <= 0) return undefined;
    const chatId = this.curChatId();
    const dlg = Dialogs.getInstance().getById(chatId);
    if (dlg !== undefined && dlg.__tdUser !== undefined && dlg.__tdUser.id === userId) {
      return dlg.__tdUser;
    }
    try {
      const raw = await ChatFacade.get().getUser(userId);
      return tdUserToTGUser(raw);
    } catch (e) {
      return undefined;
    }
  }

  /** 添加到联系人 (chatActionBarAddContact / chatActionBarReportAddBlock 主按钮。
   *  addContact 整体替换语义 (tl:14309-14312), 直连 + toast — UserProfilePanel.toggleContact:451 同款;
   *  成功后服务端推送 updateChatActionBar(action_bar=null) → 数据层自动隐藏本条) */
  private async doAdd(): Promise<void> {
    if (this.busy) return;
    this.busy = true;
    try {
      const u = await this.currentUser();
      if (u === undefined) {
        this.toast(rs('action_failed', '操作失败'));
        return;
      }
      await ChatFacade.get().addContact(u.id, u.firstName, u.lastName);
      this.toast(rs('actbar_add_done', '已添加到联系人'));
    } catch (e) {
      this.toast(rs('action_failed', '操作失败'));
    } finally {
      this.busy = false;
    }
  }

  /** 共享手机号 (chatActionBarSharePhoneNumber; sharePhoneNumber tl:14381-14383,
   *  官方注释 Supposed to be called when the user clicks on chatActionBarSharePhoneNumber;
   *  对方须为互相关注联系人 (tl:14383), 前置确认框 (tdesktop lng_new_contact_share_sure 同款) */
  private async doShare(): Promise<void> {
    if (this.busy) return;
    const ok: boolean = await showConfirmDialog(this.getUIContext(), {
      title: rs('actbar_share_confirm_title', '共享手机号'),
      message: rs('actbar_share_confirm_msg', '确定向对方共享你的手机号？'),
      confirmText: rs('actbar_share_btn', '共享手机号'),
      danger: false,
    });
    if (!ok) return;
    this.busy = true;
    try {
      const userId = await this.resolveUserId();
      if (userId <= 0) {
        this.toast(rs('action_failed', '操作失败'));
        return;
      }
      await ChatFacade.get().sharePhoneNumber(userId);
      this.toast(rs('actbar_share_done', '已共享手机号'));
    } catch (e) {
      this.toast(rs('action_failed', '操作失败'));
    } finally {
      this.busy = false;
    }
  }

  /** 拉黑 (chatActionBarReportAddBlock 次级按钮; setMessageSenderBlocked tl:14291,
   *  UserProfilePanel.toggleBlock:411-431 同款确认; 拉黑后显式移除状态条 — 服务端
   *  对 blocked 用户不保证推送 action_bar=null, removeChatActionBar 幂等兜底) */
  private async doBlock(): Promise<void> {
    if (this.busy) return;
    const ok: boolean = await showConfirmDialog(this.getUIContext(), {
      title: rs('actbar_block_confirm_title', '拉黑用户'),
      message: rs('actbar_block_confirm_msg', '拉黑后该用户将无法再联系你，确定拉黑？'),
      confirmText: rs('actbar_block_btn', '拉黑'),
      danger: true,
    });
    if (!ok) return;
    this.busy = true;
    try {
      const userId = await this.resolveUserId();
      if (userId <= 0) {
        this.toast(rs('action_failed', '操作失败'));
        return;
      }
      await ChatFacade.get().setMessageSenderBlocked(userId, true, true);
      this.toast(rs('actbar_blocked', '已拉黑该用户'));
      ChatFacade.get().removeChatActionBar(this.curChatId()).catch(() => {
        // 移除失败静默: 服务端后续 updateChatActionBar 会收敛
      });
    } catch (e) {
      this.toast(rs('action_failed', '操作失败'));
    } finally {
      this.busy = false;
    }
  }

  /** 举报会话 (chatActionBarReportSpam 按钮; reportChat 空 option 首调 (tl:15489,
   *  option_id='' + 空 message_ids), 结果四态分派 (R49-F53 接线 ReportFlow, 39-P2-1):
   *  Ok → 已举报 toast + 本地移除状态条 (服务端随后推送 action_bar=null 收敛);
   *  OptionRequired (tl:9108-9117, 需选原因) → ReportFlow 原因分页向导递归提交至 Ok
   *  (与资料页举报入口 reportChatWizard 同链, 39-7 唯一分派实现 handleReportResult);
   *  TextRequired → 补充说明弹窗二次提交 (is_optional 语义, 不再误报成功);
   *  MessagesRequired → 引导提示 (会话级降级, 39-P3-6 登记)。
   *  向导路径成功后由服务端清除 report_spam 推送 action_bar=null 自动隐藏状态条。
   *  举报成功不自动退会话 (与 tdesktop report+leave 的差异登记报告 §7) */
  private async doReport(): Promise<void> {
    if (this.busy) return;
    const ok: boolean = await showConfirmDialog(this.getUIContext(), {
      title: rs('report', '举报'),
      message: rs('actbar_report_confirm_msg', '举报该会话？'),
      confirmText: rs('report', '举报'),
      danger: true,
    });
    if (!ok) return;
    this.busy = true;
    try {
      const r = await ChatFacade.get().reportChat(this.curChatId(), '', [], '');
      const rt: string = (r['@type'] as string) ?? '';
      if (rt === 'reportChatResultOk') {
        this.toast(rs('reported', '已举报'));
        ChatFacade.get().removeChatActionBar(this.curChatId()).catch(() => {
          // 移除失败静默: 服务端后续 updateChatActionBar 会收敛
        });
      } else {
        // 非 Ok 结果 (OptionRequired/TextRequired/MessagesRequired) 接线 ReportFlow 四态分派:
        // 与资料页举报入口同链, 向导 (原因分页选单/补充说明弹窗) 递归提交至终态
        await ChatFacade.get().reportChatWithResult(this.curChatId(), [], this.getUIContext(), r);
      }
    } catch (e) {
      this.toast(rs('report_failed', '举报失败'));
    } finally {
      this.busy = false;
    }
  }

  /** ✕ 关闭: removeChatActionBar (tl:15481-15482, "不做任何其他动作地移除操作条") */
  private doClose(): void {
    ChatFacade.get().removeChatActionBar(this.curChatId()).catch(() => {
      // 移除失败静默: 服务端后续 updateChatActionBar 会收敛
    });
  }

  /** 状态条提示文案 (按操作条类型, tdesktop lng_new_contact_* 语义) */
  private hintText(): string {
    const t = this.bar.type;
    if (t === 'chatActionBarSharePhoneNumber') {
      return rs('actbar_share_hint', '对方已保存你的手机号');
    }
    if (t === 'chatActionBarReportSpam') {
      return rs('actbar_report_hint', '该会话疑似垃圾信息');
    }
    // AddContact / ReportAddBlock 共用「非联系人」提示
    return rs('actbar_add_hint', '对方不在你的联系人列表中');
  }

  /** 主按钮 (填充 accent 胶囊; 添加/共享) */
  @Builder
  PrimaryButton(label: string, onClick: () => void) {
    Text(label)
      .fontSize(12)
      .fontColor(Color.White)
      .height(24)
      .padding({ left: 12, right: 12 })
      .borderRadius(12)
      .backgroundColor($r('app.color.pc_accent'))
      .margin({ left: 8 })
      .enabled(!this.busy)
      .onClick(() => { onClick(); })
      .accessibilityText(label)
  }

  /** 次级按钮 (拉黑 — 平文本, tdesktop historyContactStatusBlock 同语义) */
  @Builder
  SecondaryButton(label: string, onClick: () => void) {
    Text(label)
      .fontSize(12)
      .fontColor($r('app.color.pc_text_secondary'))
      .height(24)
      .padding({ left: 10, right: 10 })
      .margin({ left: 4 })
      .enabled(!this.busy)
      .onClick(() => { onClick(); })
      .accessibilityText(label)
  }

  build() {
    Row() {
      Text(this.hintText())
        .fontSize(12)
        .fontColor($r('app.color.pc_text_secondary'))
        .layoutWeight(1)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .accessibilityText(this.hintText())
      if (this.bar.type === 'chatActionBarSharePhoneNumber') {
        this.PrimaryButton(rs('actbar_share_btn', '共享手机号'), () => { this.doShare(); })
      } else if (this.bar.type === 'chatActionBarReportSpam') {
        this.PrimaryButton(rs('report', '举报'), () => { this.doReport(); })
      } else {
        // AddContact / ReportAddBlock: 主按钮=添加到联系人; ReportAddBlock 追加拉黑
        this.PrimaryButton(rs('actbar_add_btn', '添加到联系人'), () => { this.doAdd(); })
        if (this.bar.type === 'chatActionBarReportAddBlock') {
          this.SecondaryButton(rs('actbar_block_btn', '拉黑'), () => { this.doBlock(); })
        }
      }
      Text('✕')
        .fontSize(13)
        .fontColor($r('app.color.pc_text_hint'))
        .width(24)
        .textAlign(TextAlign.Center)
        .margin({ left: 4 })
        .onClick(() => { this.doClose(); })
        .accessibilityText(rs('cancel', '关闭'))
    }
    .width('100%')
    .height(30)
    .padding({ left: 14, right: 8 })
    .backgroundColor($r('app.color.pc_header'))
    .border({ width: { bottom: 1 }, color: $r('app.color.pc_divider') })
    .position({ x: 0, y: 0 })
  }
}

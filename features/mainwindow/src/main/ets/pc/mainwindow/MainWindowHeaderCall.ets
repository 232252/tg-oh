import { TGDialog, ChatType } from '@tgoh/core';
import { ChatFacade } from '@tgoh/core';
import { Session } from '@tgoh/core';
import { TDLibService } from '@tgoh/core';
import { tdUserToTGUser } from '@tgoh/core';
import { GroupCallController } from '@tgoh/core';

/**
 * 顶栏语音通话按钮显隐判定 (私聊/密聊且对方非机器人/非自己; 从 MainWindow.refreshHeaderCall 拆出)。
 * __tdUser 仅私聊/密聊填充 (tdChatToTGDialog), chatType===Private/Secret 放行;
 * isBot/isSelf 在 __tdUser 上未回填真实值, 用 getUser 取真实用户判定
 * (参照 UserProfilePanel `!isBot && !isSelf`; 同 InfoPanel.loadHeaderUser 异步模式)。
 * R52 F105: 密聊 (chatTypeSecret, mapper Chat.ets:83-92 同样回填 __tdUser=对方 user) 开放通话按钮 —
 * createCall 按 user_id 呼出 (MainWindow.startHeaderCall 取 __tdUser.id), 引擎对密聊用户无特判拒绝
 * → 清单 14.4「端到端加密通话」入口落地。
 * 能力边界 (R53 P2): 媒体面为通用 @ohos/webrtc (标准 DTLS-SRTP, 见 WebRTCMediaSession.ets),
 * 非 tgcalls 的 DH+AES 媒体加密语义; updateCall.encryption_key 是否参与媒体加密封装未见代码证据,
 * 且跨端信令受 tgcalls 自定义二进制格式限制 — 入口开放 ≠ 媒体已按 Telegram 语义端到端加密,
 * 真机核验 encryption_key↔媒体密钥绑定前不得在 UI/文案声称"端到端加密"。
 */
export class HeaderCallGate {
  /** 已判定通话显隐的会话 id (onChangeCb 高频触发时防重复 RPC) */
  private checkedId: number = 0;
  private getSelected: () => TGDialog | undefined;
  private setVisible: (v: boolean) => void;

  constructor(getSelected: () => TGDialog | undefined, setVisible: (v: boolean) => void) {
    this.getSelected = getSelected;
    this.setVisible = setVisible;
  }

  /** 重判当前会话顶栏通话按钮显隐 (选中会话变化/新消息通知时调用; 同会话重复由 checkedId 去重) */
  refresh(): void {
    const d = this.getSelected();
    // 私聊/密聊均显示 (密聊 R52 F105: mapper Chat.ets 密聊分支同样回填 __tdUser=对方 user,
    // createCall 按 user_id 呼出; 媒体面为 @ohos/webrtc 标准 SRTP 而非 tgcalls 加密语义,
    // 加密能力边界见类头 R53 P2 注释, UI 不得声称端到端加密)
    if (d === undefined || (d.chatType !== ChatType.Private && d.chatType !== ChatType.Secret) ||
      d.__tdUser === undefined || d.__tdUser === null) {
      this.setVisible(false);
      // 非私聊不计入去重: 否则 私聊A → 群G → 切回A 会被拦, 按钮不恢复
      this.checkedId = 0;
      return;
    }
    // 同会话重复通知不重查 (onChangeCb 每条新消息都会触发)
    if (d.id === this.checkedId) return;
    const checkedId = d.id;
    this.checkedId = checkedId;
    this.setVisible(false);   // 先隐藏, getUser 判定后点亮 (防上一会话状态残留)
    const uid = d.__tdUser.id;
    ChatFacade.get().getUser(uid).then((raw: Record<string, Object>) => {
      // 竞态保护: 期间切了会话则丢弃本次结果
      const cur = this.getSelected();
      if (cur === undefined || cur.id !== checkedId) return;
      const tg = tdUserToTGUser(raw);
      const me = Session.getInstance().getMe();
      const isSelf = me !== undefined && me.id === uid;   // Saved Messages 与自己私聊
      this.setVisible(!tg.isBot && !isSelf);
    }).catch(() => {
      // getUser 失败兜底: 显示按钮, 真正发起失败由 CallController 提示
      const cur = this.getSelected();
      if (cur === undefined || cur.id !== checkedId) return;
      this.setVisible(true);
    });
  }

  /** 切号重置去重 id (switchCb 调用; 原 MainWindow.headerCallCheckedId=0) */
  reset(): void {
    this.checkedId = 0;
  }
}

/**
 * 顶栏语音聊天按钮显隐判定 (R15-37g: 群/频道且 (通话进行中 或 我可管理视频通话))。
 * - 进行中/定时: 群/频道成员均可看到入口 → 点击加入 (getChatVideoChat 缓存,
 *   updateChatVideoChat 驱动, 与 37c 服务消息点击同源);
 * - 无活动: 仅可管理视频通话者 (can_manage_video_chats, refreshMyMemberStatus 收敛)
 *   显示 → 点击发起"开始语音聊天"。
 * 判定时机: 选中会话变化 + updateChatVideoChat 事件 (经 Dialogs notify 扇出)
 *  → MainWindow.refreshHeaderVoiceChat 调用本 gate.refresh()。
 */
export class HeaderVoiceChatGate {
  /** 已判定显隐的会话 id (高频通知去重; 会话变化即失效) */
  private checkedId: number = 0;
  private getSelected: () => TGDialog | undefined;
  private setVisible: (v: boolean) => void;

  constructor(getSelected: () => TGDialog | undefined, setVisible: (v: boolean) => void) {
    this.getSelected = getSelected;
    this.setVisible = setVisible;
  }

  /** 重判当前会话语音聊天按钮显隐 (选中会话变化/updateChatVideoChat 通知时调用) */
  refresh(): void {
    const d = this.getSelected();
    if (d === undefined || (!d.isGroup && !d.isChannel)) {
      this.setVisible(false);
      this.checkedId = 0;   // 非群/频道不计入去重 (切回群需重判)
      return;
    }
    if (d.id === this.checkedId) return;
    this.checkedId = d.id;
    // 进行中/定时通话: 成员可见 (chat.video_chat 缓存, 37b 维护; group_call_id>0 = 已建)
    const vc = GroupCallController.getInstance().getChatVideoChat(d.id);
    const active: boolean = vc !== undefined && (((vc['group_call_id'] as number) ?? 0) > 0 ||
      ((vc['has_participants'] as boolean) ?? false));
    // 无活动: 我可管理视频通话才显示 (发起"开始语音聊天")
    const canStart: boolean = d.__tdChat !== undefined && d.__tdChat !== null &&
      d.__tdChat.canManageVideoChats;
    this.setVisible(active || canStart);
  }

  /** 切号重置去重 id */
  reset(): void {
    this.checkedId = 0;
  }
}

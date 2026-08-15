import { TGPoll, rs } from '@tgoh/core';
import { ChatFacade } from '@tgoh/core';
import { TDLibService } from '@tgoh/core';
import { History } from '@tgoh/core';

/**
 * 投票交互控制器 (自 MediaBubble 投票状态机拆出)。
 * 纯逻辑: 勾选切换/提交/结束/收回投票/查看投票者; 不持有 UI 状态。
 * - 勾选列表/提交中状态由宿主组件 @State 持有 (MediaBubble 保留 pollChecked/pollSubmitting), 经回调同步
 * - toast 经回调注入 (宿主 getUIContext().getPromptAction().showToast)
 */
export class TGPollController {
  /** toast 回调 (注入: 宿主 UI 上下文弹提示) */
  private toastCb: (msg: string) => void = () => {};
  /** 勾选变更同步回调 (注入: 宿主写回 @State pollChecked) */
  private checkedCb: (checked: number[]) => void = () => {};
  /** 提交中状态同步回调 (注入: 宿主写回 @State pollSubmitting) */
  private submittingCb: (v: boolean) => void = () => {};
  /** 提交中镜像 (防连点; 与宿主 @State 同步更新, 组件回收时由宿主复位 @State) */
  private submitting: boolean = false;
  /** i18n 取文案回调 (宿主 bind 注入; 资源缺失回退中文字面量, 同 MessageRowContentParams.rs) */
  private rsCb: (key: string, fallback: string) => string = (k: string, f: string): string => f;

  /** 注入回调 (宿主 aboutToAppear 调用一次; 复用/回收不重复绑定) */
  bind(toastCb: (msg: string) => void,
       checkedCb: (checked: number[]) => void,
       submittingCb: (v: boolean) => void,
       rs: (key: string, fallback: string) => string = (k: string, f: string): string => f): void {
    this.toastCb = toastCb;
    this.checkedCb = checkedCb;
    this.submittingCb = submittingCb;
    this.rsCb = rs;
  }

  /** 复用复位 (宿主 @Reusable aboutToReuse 调用): 清提交中镜像, 防复用后新投票被旧锁拦截 */
  reset(): void {
    this.submitting = false;
    this.submittingCb(false);
  }

  /** 单选: 点击即投; 多选: 切换勾选 */
  onOptionTap(poll: TGPoll | undefined, checked: number[], idx: number,
              dialogId: number, messageId: number): void {
    if (poll === undefined || poll.isClosed) return;
    if (poll.isMultipleChoice) {
      this.checkedCb(this.toggleCheck(checked, idx));
      return;
    }
    this.vote(poll, dialogId, messageId, [idx]);
  }

  /** 多选确认提交 (空勾选 toast 提示) */
  submit(poll: TGPoll | undefined, checked: number[], dialogId: number, messageId: number): void {
    if (checked.length === 0) {
      this.toastCb(rs('pollcontroller_select_option', '请先选择选项'));
      return;
    }
    if (poll === undefined) return;
    this.vote(poll, dialogId, messageId, checked.slice());
  }

  /** 勾选切换 (多选): 返回切换后的勾选列表 */
  private toggleCheck(checked: number[], idx: number): number[] {
    const pos = checked.indexOf(idx);
    const next: number[] = checked.slice();
    if (pos >= 0) {
      next.splice(pos, 1);
    } else {
      next.push(idx);
    }
    return next;
  }

  /** 提交投票 (乐观更新本地, 服务器 updateMessageContent 回灌权威数据) */
  private async vote(poll: TGPoll, dialogId: number, messageId: number, optionIds: number[]): Promise<void> {
    if (this.submitting) return;
    this.submitting = true;
    this.submittingCb(true);
    try {
      await TDLibService.getInstance().setPollAnswer(dialogId, messageId, optionIds);
      for (let i = 0; i < poll.options.length; i++) {
        const chosen = optionIds.indexOf(i) >= 0;
        if (chosen && !poll.options[i].isChosen) {
          poll.options[i].voterCount += 1;
          poll.totalVoters += 1;
        }
        poll.options[i].isChosen = chosen;
      }
      poll.chosenOptionIds = optionIds.slice();
      History.getInstance().refreshOne(messageId);
    } catch (e) {
      this.toastCb(rs('pollcontroller_vote_failed', '投票失败, 请重试'));
    } finally {
      this.submitting = false;
      this.submittingCb(false);
    }
  }

  /** 结束投票 (仅自己发起的未结束投票) */
  async stop(poll: TGPoll | undefined, dialogId: number, messageId: number): Promise<void> {
    if (poll === undefined || poll.isClosed) return;
    try {
      await TDLibService.getInstance().stopPoll(dialogId, messageId);
      poll.isClosed = true;
      History.getInstance().refreshOne(messageId);
    } catch (e) {
      this.toastCb(rs('action_failed', '操作失败'));
    }
  }

  /** 收回投票 (J-04 PC_12: setPollAnswer 空数组 = 取消投票, TDLibService.ets:1538-1545)。
   *  入口条件 (仅自己投过且未关闭) 由 UI 侧判定; 服务端经 updateMessageContent 回灌权威数据,
   *  本地乐观清除选中并回退票数 (与 vote() 对称, isChosen 守卫防与回灌竞态双扣)。 */
  async retract(poll: TGPoll | undefined, dialogId: number, messageId: number): Promise<void> {
    if (poll === undefined || poll.isClosed || this.submitting) return;
    this.submitting = true;
    this.submittingCb(true);
    try {
      await TDLibService.getInstance().setPollAnswer(dialogId, messageId, []);
      for (let i = 0; i < poll.options.length; i++) {
        if (poll.options[i].isChosen) {
          if (poll.options[i].voterCount > 0) poll.options[i].voterCount -= 1;
          if (poll.totalVoters > 0) poll.totalVoters -= 1;
        }
        poll.options[i].isChosen = false;
      }
      poll.chosenOptionIds = [];
      History.getInstance().refreshOne(messageId);
    } catch (e) {
      this.toastCb(rs('action_failed', '操作失败'));
    } finally {
      this.submitting = false;
      this.submittingCb(false);
    }
  }

  /** 查看某选项投票者 (仅公开投票; 匿名投票 TDLib 返回空列表, 入口已在 TGPollBubble 隐藏, 此守卫为兜底) */
  async showVoters(poll: TGPoll | undefined, dialogId: number, messageId: number, idx: number): Promise<void> {
    if (poll === undefined || !poll.isPublic) {
      this.toastCb(rs('poll_anon_hint', '匿名投票不显示投票者'));
      return;
    }
    if (idx < 0 || idx >= poll.options.length) return;   // 边界保护 (异常传参不崩溃)
    try {
      const res = await TDLibService.getInstance().getPollVoters(dialogId, messageId, idx);
      // schema 对齐: pollVoters{voters:pollVoter[]{voter_id:MessageSender, date}} (tl:2836/2833), 无 users 字段
      const voters = res['voters'] as Object[] | undefined;
      if (voters === undefined || voters.length === 0) {
        this.toastCb(rs('pollcontroller_no_votes', '暂无人投此选项'));
        return;
      }
      const names: string[] = [];
      for (const v of (voters as Object[])) {
        if (names.length >= 8) break;
        const rec = v as Record<string, Object>;
        const voterSender = rec['voter_id'] as Record<string, Object> | undefined;
        if (voterSender === undefined) continue;
        const senderType = (voterSender['@type'] as string) ?? '';
        try {
          let name = '';
          if (senderType === 'messageSenderUser') {
            const user = await ChatFacade.get().getUser(voterSender['user_id'] as number);
            const first = ((user['first_name'] as string) ?? '');
            const last = ((user['last_name'] as string) ?? '');
            name = (first + ' ' + last).trim();
          } else if (senderType === 'messageSenderChat') {
            // 频道/群组以账号身份投票 (messageSenderChat) → 取会话标题
            const chat = await TDLibService.getInstance().getChat(voterSender['chat_id'] as number);
            name = ((chat['title'] as string) ?? '').trim();
          }
          if (name.length > 0) names.push(name);
        } catch (e2) { /* 单个取名失败跳过 */ }
      }
      this.toastCb(poll.options[idx].text + ': ' + names.join('、'));
    } catch (e) {
      this.toastCb(rs('pollcontroller_voters_failed', '获取投票者失败'));
    }
  }
}

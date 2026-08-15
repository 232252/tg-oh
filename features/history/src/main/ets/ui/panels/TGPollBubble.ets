import { TGPoll, TGPollOption, AvatarLoader, ChatFacade, rs } from '@tgoh/core';
import { MediaStore } from '@tgoh/core';
import { History } from '@tgoh/core';
import { avatarColor } from '@tgoh/uicomponents';
import { toFileUri } from '@tgoh/utils';
import { TGCaptionText } from '../../message/meta/TGCaptionText';
import { pasteboard } from '@kit.BasicServicesKit';
import { util } from '@kit.ArkTS'; // Base64Helper: 复制深链 option=base64 编码 (decodePollOption 逆运算)

/** 最近投票者头像行条目 (FIX-16-10: poll.recentVoterIds → 头像渲染; uid>0=用户 / <0=会话,
 *  name 供首字母兜底, uri 为 AvatarLoader 本地路径, 空=首字母色块) */
interface RecentVoterAvatar {
  uid: number;
  name: string;
  uri: string;
}

/**
 * 投票气泡 (问题/选项/百分比进度条/投票按钮/结束投票/答案解释)。
 * 从 MediaBubble 投票分支抽出, 纯展示 + 交互回调。
 * 测验结果对错配色: 正确项 ✓ accent 色, 错选 ✗ 红色 (pc_red), 与 Telegram 惯例一致。
 * 业务逻辑 (单选投票/多选勾选/提交/结束/查看投票者) 留在 MediaBubble 经回调驱动;
 * 多选勾选态 pollChecked 与提交中标记 pollSubmitting 由父组件持有并传入。
 * props: poll (投票数据) / isOutgoing (自己发起且未结束 → 显示"结束投票") /
 *        pollChecked (多选已勾选项序号) / pollSubmitting (提交中, 防连点) /
 *        onOptionTap(idx) / onSubmitVote() / onStopPoll() / onRetractVote() / onShowVoters(idx)。
 * 收回投票入口 (J-04 PC_12): 自己投过且未关闭时显示 (测验不可收回, 不显示); 回调未注入 (宿主未接线) 时为 no-op。
 * 查看投票者入口 (PC_12): 仅公开投票显示; 匿名投票隐藏/禁用 (点击不触发, 匿名投票 TDLib 无投票者数据)。
 * FIX-16 (16-11 部分): 消费 poll.vote_restriction_reason — 受限时自动切结果视图 + 点击选项弹限制 toast
 *   (6 子类映射) + 底部警告色限制提示行; 与 MediaBubble/controller 的投票状态机解耦, 纯展示层判定。
 * M25 消费层三件套: 自动关闭倒计时 (closeDate>0, 1s 定时器刷新, 过期显示"已结束";
 *   定时器生命周期四钩子配对 aboutToAppear/Reuse/Disappear/Recycle, 防复用池泄漏) /
 *   解答折叠 (已投/已结束才可见"查看解答"入口, 点击展开/收起, 复用重置) / 问题改 TGCaptionText 富文本渲染。
 * FIX-16-10 最近投票者头像行: poll.recentVoterIds → 结果视图底部头像行 (最多 3 个 + 超出 +N;
 *   内联头像 (不嵌 @ReusableV2 TGAvatar, 同 TGMediaInfoCard/MessageRow 先例),
 *   全链路 AvatarLoader + avatarColor; uid 按符号路由用户/会话双链路; poll 对象变化经 build
 *   守卫延迟重载 (投票后 refreshOne 回灌同实例换新 poll, 不触发 aboutToReuse)。
 */
@ComponentV2
export struct TGPollBubble {

  @Param poll: TGPoll | undefined = undefined;
  @Param isOutgoing: boolean = false;
  @Param pollChecked: number[] = [];
  @Param pollSubmitting: boolean = false;
  @Param onOptionTap: (idx: number) => void = () => {};
  @Param onSubmitVote: () => void = () => {};
  @Param onStopPoll: () => void = () => {};
  @Param onRetractVote: () => void = () => {};
  @Param onShowVoters: (idx: number) => void = () => {};
  /** 16-9b 选项子菜单: 宿主消息的会话/消息 id (删除/添加选项/复制深链/回复动作目标) */
  @Param chatId: number = 0;
  @Param messageId: number = 0;

  /** 解答展开态 (已投/已结束且 explanation 非空时, "查看解答"折叠入口点击展开/收起) */
  @Local explanationExpanded: boolean = false;
  /** 倒计时刷新信号: 1s 定时器 +1 触发 build 重算剩余时间 (closeDate<=0 时定时器不启动) */
  @Local countdownTick: number = 0;
  /** 倒计时定时器句柄 (aboutToDisappear/aboutToRecycle 清理, 防复用池泄漏) */
  private countdownTimer: number = -1;
  /** FIX-16-10 最近投票者头像行: recentVoterIds 前 3 人 (名字/头像异步回填; 匿名投票恒空) */
  @Local recentVoters: RecentVoterAvatar[] = [];
  /** 上次已解析投票者的 poll 引用: 对象变化 → 同实例换 poll (投票后 refreshOne/
   *  updateMessageContent 回灌新对象, 不触发 aboutToReuse) 时经 build 守卫延迟重载 */
  @Local lastVoterPoll: TGPoll | undefined = undefined;
  /** R49 F26 附媒体缩略图: 本地路径 (poll.mediaUrl 已下载直用; 否则 mediaFileId 经
   *  MediaStore 下载回填; ''=无媒体/未就绪) */
  @Local pollMediaPath: string = '';
  /** 附媒体加载复用过期守卫: 复用/换 poll 后旧下载回调不覆写新 poll 状态 (同 TGPhotoBubble loadSeq 模式) */
  private mediaLoadSeq: number = 0;
  /** 上次已加载媒体的 poll 引用: 对象变化守卫 (同 lastVoterPoll 模式) */
  @Local lastMediaPoll: TGPoll | undefined = undefined;
  /** F22 (16-8) 投票动画: 进度条宽度/百分比数字动画镜像 — animateTo 驱动, 结果变化时
   *  从旧值平滑过渡到新值 (对齐 PC 百分比动画过渡); aboutToAppear/aboutToReuse 同步为
   *  真实值防消息加载时闪入场动画; 长度与选项数不符时 animPct 兜底 0 防 'undefined%' */
  @Local animPcts: number[] = [];
  /** 上次已做动画的结果签名 (pollAnimSig): 同 lastVoterPoll 模式经 build 守卫延迟 animateTo;
   *  签名不变 (换 poll 同结果) 不触发, 防重复动画 */
  @Local lastAnimSig: string = '';
  /** 上次 build 是否结果视图: V→R 切换 (投票后首次见结果) 进度条从 0 起步, 对齐 PC 投完票效果 */
  private lastResultMode: boolean = false;
  /** 组件存活守卫 (同 TGReactionsRow:78): 延迟动画触发时组件可能已被销毁 (aboutToDisappear
   *  置 false); @Reusable 复用/回收路径组件存活, 仅页面销毁时失效 */
  private animAlive: boolean = true;
  // ===== 16-9b 选项子菜单 (R49 F24) =====
  /** 选项添加者显示名缓存 (键 = option.id; 菜单 onAppear 预取, 下次打开命中; '' 恒不再重试) */
  private optAuthorNameCache: Map<string, string> = new Map();
  /** "+ 添加选项" 内联输入行显隐 (选项菜单项触发; 提交/取消/复用换 poll 复位) */
  @Local addOptionMode: boolean = false;
  @Local addOptionText: string = '';
  private addOptionSending: boolean = false;

  aboutToAppear(): void {
    // M25 倒计时: 自动关闭投票 (closeDate>0) 每秒刷新; 销毁时清理防泄漏
    this.initCountdown();
    // FIX-16-10: 公开投票显示最近投票者头像行 (recentVoterIds 已由 mapper 挂载, 匿名恒空)
    this.lastVoterPoll = this.poll;   // 同步标记防首 build 守卫重复触发
    this.loadRecentVoters();
    // F22 (16-8): 首挂载动画镜像直接到位 (无入场动画) + 同步守卫签名/视图模式
    this.animAlive = true;
    this.lastAnimSig = this.pollAnimSig();
    this.animPcts = this.pollPcts();
    this.lastResultMode = this.pollHasVoted() || this.pollIsClosed() || this.pollRestricted();
    // R49 F26: 附媒体缩略图加载 (poll.mediaUrl/mediaFileId 已由 mapper 挂载)
    this.lastMediaPoll = this.poll;   // 同步标记防首 build 守卫重复触发
    this.loadPollMedia();
  }

  /** 复用钩子 (MediaBubble @Reusable 子组件惯例, 同 TGMediaInfoCard 直播倒计时):
   *  父行复用时 aboutToAppear/aboutToDisappear 不再触发 —— 须按新 poll 重启倒计时
   *  (旧无新有 → 启动; 旧有新无 → 停止), 并折叠解答防答案串到新消息 */
  aboutToReuse(): void {
    this.explanationExpanded = false;
    this.initCountdown();
    // FIX-16-10: 换 poll 后重启头像行加载 (幂等, 内部先清空再按新 poll 解析)
    this.lastVoterPoll = this.poll;   // 同步标记防复用后 build 守卫重复触发
    this.loadRecentVoters();
    // F22 (16-8): 复用换行动画镜像/守卫签名直接到位 (防旧消息残留值串到新行 + 防入场动画)
    this.animAlive = true;
    this.lastAnimSig = this.pollAnimSig();
    this.animPcts = this.pollPcts();
    this.lastResultMode = this.pollHasVoted() || this.pollIsClosed() || this.pollRestricted();
    // R49 F26: 换 poll 后重启附媒体加载 (幂等, 内部先清空再按新 poll 解析)
    this.lastMediaPoll = this.poll;   // 同步标记防复用后 build 守卫重复触发
    this.loadPollMedia();
    // 16-9b: 换 poll 后复位选项菜单状态 (添加选项输入行不串到新消息)
    this.resetOptionMenuState();
  }

  aboutToDisappear(): void {
    this.stopCountdown();
    this.animAlive = false;
  }

  /** 复用回收钩子: 父行 @Reusable 入缓存池时 aboutToDisappear 不触发, 定时器须在此清理防泄漏 */
  aboutToRecycle(): void {
    this.stopCountdown();
  }

  /** 倒计时按当前 poll 重启 (幂等: 先停后启; closeDate<=0 → 停止且不启动) */
  private initCountdown(): void {
    this.stopCountdown();
    if (this.poll !== undefined && this.poll.closeDate > 0) {
      this.countdownTimer = setInterval(() => {
        this.countdownTick++;
      }, 1000) as number;
    }
  }

  private stopCountdown(): void {
    if (this.countdownTimer >= 0) {
      clearInterval(this.countdownTimer);
      this.countdownTimer = -1;
    }
  }

  /** "收回投票"入口可用性: 自己投过且未关闭; 测验不可收回 (TDLib setPollAnswer 空数组仅对普通投票有效, quiz 服务端拒绝) */
  private pollRetractable(): boolean {
    const p = this.poll;
    return p !== undefined && !p.isQuiz && this.pollHasVoted() && !p.isClosed;
  }

  private pollQuestion(): string {
    const p = this.poll;
    return p !== undefined ? p.question : '';
  }

  private pollOptions(): TGPollOption[] {
    const p = this.poll;
    return p !== undefined ? p.options : [];
  }

  private pollMulti(): boolean {
    const p = this.poll;
    return p !== undefined && p.isMultipleChoice;
  }

  private pollHasVoted(): boolean {
    const p = this.poll;
    if (p === undefined) return false;
    for (const opt of p.options) {
      if (opt.isChosen) return true;
    }
    return false;
  }

  private pollIsClosed(): boolean {
    const p = this.poll;
    return p !== undefined && p.isClosed;
  }

  private pollExplanation(): string {
    const p = this.poll;
    return p !== undefined ? p.explanation : '';
  }

  /** 倒计时文案: closeDate<=0 → '' (不显示); 已过期 → '已结束';
   *  剩余 ≥1 天 → 'X天X小时', 否则 'X:XX:XX' (分秒补零)。每次 build 实时重算 (1s 定时器驱动) */
  private pollCountdown(): string {
    const p = this.poll;
    if (p === undefined || p.closeDate <= 0) return '';
    const remain = Math.floor(p.closeDate - Date.now() / 1000);
    if (remain <= 0) return rs('poll_finished', '已结束');
    const days = Math.floor(remain / 86400);
    const hours = Math.floor((remain % 86400) / 3600);
    if (days > 0) {
      return days + rs('unit_day_s', '天') + hours + rs('unit_hour', '小时');
    }
    const mins = Math.floor((remain % 3600) / 60);
    const secs = remain % 60;
    return hours + ':' + this.pad2(mins) + ':' + this.pad2(secs);
  }

  private pad2(n: number): string {
    return n < 10 ? '0' + n : String(n);
  }

  /** 投票受限判定 (FIX-16: 消费模型 poll.restrictionReason,
   *  td_api.h:24589-25001 pollVoteRestrictionReason + 6 子类; ''=当前用户可投票) */
  private pollRestricted(): boolean {
    const p = this.poll;
    return p !== undefined && p.restrictionReason.length > 0;
  }

  /** 结果隐藏期判定 (R49 F25 P2#6): 未结束 + 服务端 can_see_results=false + 限时
   *  (closeDate>0)。语义: 隐藏结果投票 (hide_results_until_closes) 必为限时, TDLib
   *  封口前仅向创建者下发 can_see_results=true, 其余用户 false 且选项票数清零
   *  (td/td/telegram/PollManager.cpp:782-787) — 隐藏期不显示百分比/票数/进度条,
   *  改提示「结果将在投票结束后公布」; 创建者 (canSeeResults=true)/已结束/受限用户
   *  (TDLib 对受限用户下发 true) 不受影响。普通即时投票 closeDate=0 恒不命中,
   *  行为不变; 限时普通投票在投票后服务端回灌 can_see_results=true 前有极短隐藏窗口
   *  (乐观更新 → 回灌间), 随回灌自动消除。 */
  private pollResultsHidden(): boolean {
    const p = this.poll;
    return p !== undefined && !p.isClosed && !p.canSeeResults && p.closeDate > 0;
  }

  /** 投票限制提示文案 (6 子类映射; PC 语义: 受限 toast + 被限制自动展示结果) */
  private pollRestrictionText(): string {
    const p = this.poll;
    if (p === undefined || p.restrictionReason.length === 0) return '';
    const r = p.restrictionReason;
    if (r === 'pollVoteRestrictionReasonClosed') return rs('poll_ended', '投票已结束');
    if (r === 'pollVoteRestrictionReasonYetUnsent') return rs('poll_restrict_unsent', '消息尚未发送, 暂不能投票');
    if (r === 'pollVoteRestrictionReasonScheduled') return rs('poll_restrict_scheduled', '定时消息暂不能投票');
    if (r === 'pollVoteRestrictionReasonCountryRestricted') {
      // country_code 附在文案中 (td_api.h:24999 country_code)
      return p.restrictionCountry.length > 0
        ? rs('poll_restrict_country_tpl', '所在地区（') + p.restrictionCountry + rs('poll_restrict_country_suffix', '）无法参与投票')
        : rs('poll_restrict_country', '所在地区无法参与投票');
    }
    if (r === 'pollVoteRestrictionReasonMembershipRequired') return rs('poll_restrict_channel', '需要加入指定频道后才能投票');
    return rs('poll_restrict_other', '当前无法参与投票');
  }

  private pollFooter(): string {
    const p = this.poll;
    if (p === undefined) return '';
    let s = String(p.totalVoters) + rs('poll_votes_people', ' 人投票');
    s += p.isPublic ? rs('poll_open_badge', ' · 公开') : rs('poll_anon_badge', ' · 匿名');
    if (p.isQuiz) s += rs('poll_quiz_badge', ' · 测验');
    if (p.isClosed) s += rs('poll_ended_badge', ' · 已结束');
    // M25 倒计时: 未结束时追加剩余时间 (过期且服务端 is_closed 未同步 → 本地显示"已结束")
    if (!p.isClosed) {
      const cd = this.pollCountdown();
      if (cd.length > 0) s += cd === rs('poll_finished', '已结束') ? rs('poll_ended_badge', ' · 已结束') : rs('voice_trial_left_prefix', ' · 剩 ') + cd;
    }
    return s;
  }

  /** "查看投票者"入口可用性: 仅公开投票 (匿名投票无投票者数据; 模型 isPublic=!is_anonymous,
   *  schema 另有更精确的 poll.can_get_voters (tl:698/711) 但未映射, 语义在匿名场景下等效) */
  private pollShowVoters(): boolean {
    const p = this.poll;
    return p !== undefined && p.isPublic;
  }

  /** FIX-16-10: 最近投票者头像行加载 (PC_12 #8 落地)。
   *  poll.recentVoterIds (tl:711, vector<MessageSender>, 匿名/无投票恒空) →
   *  前 3 人进头像行, 超出计数由 recentExtra 显示 +N; 每人异步解析名字 + 下载头像
   *  (AvatarLoader 全链路, 未就绪/失败由首字母色块兜底, 与 MessageRow 发送者头像同源)。
   *  uid 约定: 用户正 id 直存; 会话 TDLib chat_id 恒负, 原 id 直存 (resolveVoter 按符号
   *  路由到用户/会话双链路, 不再反号 — 反号会使负 chat_id 变正而误入用户链路)。
   *  幂等: 先清空再按当前 poll 填充 (aboutToAppear/aboutToReuse 共用)。 */
  private loadRecentVoters(): void {
    this.recentVoters = [];
    const p = this.poll;
    if (p === undefined || !p.isPublic) return;   // 匿名投票 TDLib 不下发投票者, 不解析
    const refs = p.recentVoterIds;
    if (refs === undefined || refs.length === 0) return;
    const list: RecentVoterAvatar[] = [];
    for (let i = 0; i < refs.length && i < 3; i++) {
      const ref = refs[i] as Record<string, Object>;
      const t = String(ref['senderType'] ?? '');
      const rawId = Number(ref['senderId'] ?? 0);
      if (rawId === 0) continue;   // 异常引用 (id=0) 跳过, 防 uid 语义错乱
      if (t === 'messageSenderUser') {
        list.push({ uid: rawId, name: '', uri: '' });
      } else if (t === 'messageSenderChat') {
        // 会话投票者 (频道/群匿名管理员; TDLib chat_id 恒负) → 负 uid 直存, 走会话链路
        list.push({ uid: rawId, name: '', uri: '' });
      }
    }
    this.recentVoters = list;
    for (const item of list) {
      this.resolveVoter(item.uid);
    }
  }

  /** 超出头像行 3 人上限的溢出计数 (+N; 0=不显示)。基于原始 refs 长度与 PC 行为一致 */
  private recentExtra(): number {
    const p = this.poll;
    if (p === undefined) return 0;
    const n = p.recentVoterIds === undefined ? 0 : p.recentVoterIds.length;
    return n > 3 ? n - 3 : 0;
  }

  /** 单个投票者异步解析: 名字 (getUser/getChat) + 头像下载 (ensureUserAvatar/ensureLoaded),
   *  失败静默保持占位 (AvatarLoader 内部有退避重试); 无 catch 兜底不崩溃 */
  private async resolveVoter(uid: number): Promise<void> {
    const loader = AvatarLoader.getInstance();
    if (uid > 0) {
      // 用户投票者: getUser 取名 → 用户头像链 (缓存命中即回填, 否则主动下载)
      let name = '';
      try {
        const u = await ChatFacade.get().getUser(uid);
        const first = String(u['first_name'] ?? '');
        const last = String(u['last_name'] ?? '');
        name = (first + ' ' + last).trim();
      } catch (e) {
        // 取名失败: 首字母占位 '?' 保持
      }
      const cached = loader.getUserAvatarPath(uid, name);
      if (cached.length > 0) {
        this.applyVoter(uid, name, cached);
        return;
      }
      loader.ensureUserAvatar(uid, name).then((path: string): void => {
        this.applyVoter(uid, name, path);
      }).catch((): void => {
        // 下载失败: 保持首字母占位, AvatarLoader 退避重试
      });
    } else {
      // 会话投票者 (频道/群匿名管理员): uid 恒负 (TDLib chat_id 负号直存) →
      // getChat 取标题 → 会话头像链 (仅本地已入会话列表时有效,
      // 不在 Dialogs 存储 → ensureLoaded 空 → 首字母色块兜底, 不强求下载)
      const chatId = uid;
      let name = '';
      try {
        const c = await ChatFacade.get().getChat(chatId);
        name = String(c['title'] ?? '');
      } catch (e) {
        // 取名失败: 首字母占位 '?' 保持
      }
      const cached = loader.getLocalPath(chatId);
      if (cached.length > 0) {
        this.applyVoter(uid, name, cached);
        return;
      }
      loader.ensureLoaded(chatId).then((path: string): void => {
        this.applyVoter(uid, name, path);
      }).catch((): void => {
        // 下载失败: 保持首字母占位
      });
    }
  }

  /** 回填单个投票者 (名字/头像任一解析完成即更新; 复用守卫: 仅当 uid 仍在当前列表
   *  (换 poll 后旧条目已清空) 才写, 防在途响应串到新投票的行) */
  private applyVoter(uid: number, name: string, uri: string): void {
    let changed = false;
    const list = this.recentVoters.map((v: RecentVoterAvatar): RecentVoterAvatar => {
      if (v.uid !== uid) return v;
      changed = true;
      return { uid: v.uid, name: name.length > 0 ? name : v.name, uri: uri.length > 0 ? uri : v.uri };
    });
    if (changed) this.recentVoters = list;
  }

  /** 头像首字母 (codePointAt 防 emoji 名截半; 名未解析出 → '?') */
  private voterInitial(name: string): string {
    const t = name.trim();
    if (t.length === 0) return '?';
    return String.fromCodePoint(t.codePointAt(0) ?? 0x3F);
  }

  /** R49 F26: 投票描述文本 (messagePoll.description, tl:5167; 创建侧 TGPollComposer 描述输入) */
  private pollDescription(): string {
    const p = this.poll;
    return p !== undefined ? p.description : '';
  }

  /** R49 F26: 附媒体缩略图加载 (poll.mediaUrl 已下载完成直用; 否则 mediaFileId →
   *  MediaStore 下载回填 (优先级 2, 与消息照片缩略图一致); 无媒体/下载失败静默保持空白,
   *  不阻塞投票交互)。幂等: 先清空再按当前 poll 填充 (aboutToAppear/aboutToReuse 共用);
   *  mediaLoadSeq 复用过期守卫 — 复用/换 poll 后旧下载回调不覆写新 poll 状态。 */
  private async loadPollMedia(): Promise<void> {
    const seq = ++this.mediaLoadSeq;
    this.pollMediaPath = '';
    const p = this.poll;
    if (p === undefined || p.mediaKind !== 'pollMediaPhoto') return;
    if (p.mediaUrl.length > 0) {
      this.pollMediaPath = p.mediaUrl;
      return;
    }
    if (p.mediaFileId <= 0) return;
    try {
      const path = await MediaStore.getInstance().download(p.mediaFileId, 2);
      if (seq === this.mediaLoadSeq && path.length > 0) {
        this.pollMediaPath = path;
      }
    } catch (e) {
      // 下载失败静默 (无兜底占位, 缩略图不可见不影响投票)
    }
  }

  /** R49 F26: 附媒体缩略图宽高比 (缩略图尺寸缺失时 16:9 兜底, 同 TGPhotoBubble.mediaAspect 惯例) */
  private pollMediaAspect(): number {
    const p = this.poll;
    if (p !== undefined && p.mediaWidth > 0 && p.mediaHeight > 0) {
      return p.mediaWidth / p.mediaHeight;
    }
    return 16 / 9;
  }

  /** 选项得票百分比 (最大余数法: 各项独立取整会漂移, 按小数余数分配差额后总和恒为 100) */
  private pollPcts(): number[] {
    const p = this.poll;
    if (p === undefined || p.totalVoters <= 0) {
      return p !== undefined ? p.options.map((opt: TGPollOption): number => 0) : [];
    }
    const raw = p.options.map((opt: TGPollOption): number => (opt.voterCount / p.totalVoters) * 100);
    const pcts = raw.map((v: number): number => Math.floor(v));
    let rest = 100 - pcts.reduce((a: number, b: number): number => a + b, 0);
    // 余数大的先补 1 (余数相同按索引序, 结果确定)
    const order = raw.map((v: number, i: number): number => i)
      .sort((a: number, b: number): number => {
        const diff = (raw[b] - Math.floor(raw[b])) - (raw[a] - Math.floor(raw[a]));
        return diff !== 0 ? diff : a - b;
      });
    for (let k = 0; k < rest && k < order.length; k++) {
      pcts[order[k]] += 1;
    }
    // 异常数据守卫 (voterCount>totalVoters 的服务端不一致载荷): 单项百分比封顶 100,
    // 防进度条/百分比显示 >100% (正常数据总和恒 100, 不受影响)
    for (let i = 0; i < pcts.length; i++) {
      if (pcts[i] > 100) {
        pcts[i] = 100;
      }
    }
    return pcts;
  }

  /** F22 (16-8) 动画守卫签名: 视图模式 + 总票数 + 各选项票数 —
   *  结果相关变化 (投票/实时计票/封口/收回) 才触发动画; 视图切换 V↔R 由模式字符捕获;
   *  封口或换 poll 同结果签名不变不触发 (防重复动画) */
  private pollAnimSig(): string {
    const p = this.poll;
    if (p === undefined) return '';
    let s = (this.pollHasVoted() || this.pollIsClosed() || this.pollRestricted()) ? 'R' : 'V';
    s += ':' + String(p.totalVoters);
    for (const opt of p.options) {
      s += ',' + String(opt.voterCount);
    }
    return s;
  }

  /** F22 (16-8): 结果变化动画 — animateTo 进度条宽度 + 百分比数字过渡 (先例
   *  TGReactionsRow:117 延迟驱动模式: onAppear 立即改状态会被首帧合并, 动画不可见)。
   *  V→R 切换 (投票后首次见结果) 从 0 起步对齐 PC 投完票效果, 其余从旧值过渡;
   *  延迟窗口内 poll 又变 (连续计票) 以最新为动画目标, 新动画从当前插值位置续播 */
  private runResultAnim(): void {
    setTimeout(() => {
      if (!this.animAlive) return;   // 组件已销毁: 放弃延迟动画, 防写已销毁组件状态
      const p = this.poll;
      if (p === undefined) return;
      const nowMode = this.pollHasVoted() || this.pollIsClosed() || this.pollRestricted();
      if (nowMode !== this.lastResultMode) {
        // V→R: 用户首次看到结果 → 进度条从 0 起步 (PC 语义: 投票后百分比动画过渡)
        this.animPcts = this.pollPcts().map((v: number): number => 0);
        this.lastResultMode = nowMode;
      }
      const target = this.pollPcts();
      this.getUIContext().animateTo({ duration: 350, curve: Curve.EaseOut }, () => {
        this.animPcts = target;
      });
    }, 30);
  }

  /** F22 (16-8): 动画镜像百分比 (结果变化平滑过渡; 长度不符/未初始化兜底 0, 防 'undefined%') */
  private animPct(idx: number): number {
    if (idx < 0 || idx >= this.animPcts.length) return 0;
    return this.animPcts[idx];
  }

  /** 选项标记: 测验对错 / 已选 */
  private pollOptionMark(idx: number): string {
    const p = this.poll;
    if (p === undefined || idx >= p.options.length) return '';
    const opt = p.options[idx];
    if (p.isQuiz) {
      // 16-16: 多正确项任一命中即 ✓ (correctOptionIds 数组, 空=未揭晓无 ✓)
      if (p.correctOptionIds.indexOf(idx) >= 0) return '✓';
      if (opt.isChosen) return '✗';
      return '·';
    }
    return opt.isChosen ? '☑' : '·';
  }

  // ==================== 16-9b: 选项行右键/长按子菜单 (R49 F24) ====================
  // PC 对标 (tdesktop FillPollOptionPage, history_view_context_menu.cpp:1762-1880):
  // 撤回投票 / 回复该选项 / 复制文本 / 复制深链 (?option=base64) / 删除选项 /「由 X 添加」信息行。
  // TDLib 链路: deletePollOption (option_id, tl:12735) + getPollOptionProperties
  // (can_be_deleted 权威判定, tl:11439/6176) 已由 ChatFacade 封装 (R49 F24); 深链编码为
  // TGLinkRouter.decodePollOption (:722-746) 的逆运算 (小端 1-4 字节 + base64url 去填充)。
  // 创建中语义 (添加/删除/设为正确) 已由 TGPollPanel 行内按钮覆盖 (✕/○●/▲▼/+添加选项);
  // 已发布语义在本段落地。「设为正确」已发布态无 TDLib API (td_api.tl poll 域无对应方法,
  // PC 亦仅在创建编辑器内提供), 关闭项记录见 report-R49-f24 §4。
  // 门控策略: 菜单构建为同步 — 删除可删性不预取, 点击时经 getPollOptionProperties 权威校验
  // (不可删 toast); 添加选项入口用本地启发式 (自己发起+未结束+非测验), 服务端拒绝经提交 toast 兜底。

  /** 选项行菜单打开预取 (Menu.onAppear): 解析「由 X 添加」显示名 (getUser/getChat,
   *  与 resolveVoter 同链路; 异步回填缓存, 下次打开命中; 失败恒 '' 不再重试) */
  private preloadOptionAuthor(idx: number): void {
    const p = this.poll;
    if (p === undefined || idx < 0 || idx >= p.options.length) return;
    const opt = p.options[idx];
    const refs = opt.authorRefs;
    if (refs === undefined || refs.length === 0) return;
    if (this.optAuthorNameCache.has(opt.id)) return;
    const ref = refs[0] as Record<string, Object>;
    const t = String(ref['senderType'] ?? '');
    const rawId = Number(ref['senderId'] ?? 0);
    if (rawId === 0) {
      this.optAuthorNameCache.set(opt.id, '');
      return;
    }
    const done = (name: string): void => {
      if (!this.optAuthorNameCache.has(opt.id)) {
        this.optAuthorNameCache.set(opt.id, name);
      }
    };
    if (t === 'messageSenderUser') {
      ChatFacade.get().getUser(rawId).then((u: Record<string, Object>): void => {
        const first = String(u['first_name'] ?? '');
        const last = String(u['last_name'] ?? '');
        done((first + ' ' + last).trim());
      }).catch((): void => { done(''); });
    } else if (t === 'messageSenderChat') {
      ChatFacade.get().getChat(rawId).then((c: Record<string, Object>): void => {
        done(String(c['title'] ?? ''));
      }).catch((): void => { done(''); });
    } else {
      done('');
    }
  }

  /** 「由 X 添加」信息行文案 (''=不显示: 创建即存在/无添加者; 未解析出名字时用泛指文案) */
  private optionAuthorLabel(idx: number): string {
    const p = this.poll;
    if (p === undefined || idx < 0 || idx >= p.options.length) return '';
    const opt = p.options[idx];
    const refs = opt.authorRefs;
    if (refs === undefined || refs.length === 0) return '';
    const name = this.optAuthorNameCache.get(opt.id) ?? '';
    return name.length > 0
      ? rs('pollopt_added_by_prefix', '由 ') + name + rs('pollopt_added_by_suffix', ' 添加')
      : rs('pollopt_added_other', '由他人添加的选项');
  }

  /** 选项是否有可操作 id (删除项显示条件; pollOption.id 创建即分配, tl:456) */
  private optionHasId(idx: number): boolean {
    const p = this.poll;
    return p !== undefined && idx >= 0 && idx < p.options.length && p.options[idx].id.length > 0;
  }

  /** 删除选项 (点击时权威校验可删性: getPollOptionProperties.can_be_deleted (tl:6176);
   *  通过后 deletePollOption (option_id 为 pollOption.id 字符串) → refreshOne, 服务端经
   *  updateMessageContent 回灌新选项列表, 本地不预删防索引错位) */
  private async deleteOption(idx: number): Promise<void> {
    const p = this.poll;
    if (p === undefined || idx < 0 || idx >= p.options.length) return;
    const opt = p.options[idx];
    if (opt.id.length === 0) return;
    try {
      const props = await ChatFacade.get().getPollOptionProperties(this.chatId, this.messageId, opt.id);
      if (props['can_be_deleted'] !== true) {
        this.getUIContext().getPromptAction().showToast({ message: rs('pollopt_cannot_delete', '该选项不可删除') });
        return;
      }
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: rs('action_failed', '操作失败') });
      return;
    }
    try {
      await ChatFacade.get().deletePollOption(this.chatId, this.messageId, opt.id);
      this.getUIContext().getPromptAction().showToast({ message: rs('pollopt_deleted', '已删除选项') });
      History.getInstance().refreshOne(this.messageId);
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: rs('pollopt_delete_failed', '删除选项失败') });
    }
  }

  /** 复制选项文本 (pasteboard, 同 TGMediaInfoCard.copyText:328-337 范式) */
  private async copyOptionText(idx: number): Promise<void> {
    const p = this.poll;
    if (p === undefined || idx < 0 || idx >= p.options.length) return;
    try {
      const data = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, p.options[idx].text);
      await pasteboard.getSystemPasteboard().setData(data);
      this.getUIContext().getPromptAction().showToast({ message: rs('pollopt_text_copied', '已复制选项文本') });
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: rs('copy_failed', '复制失败') });
    }
  }

  /** 选项索引 → 深链 option 编码 (decodePollOption 逆运算: 小端 1-4 字节 + URL-safe base64
   *  去填充; 对齐 PC PollOptionToLink 与 TGLinkRouter 解码约定, 选项 2 → "Ag") */
  private encodePollOptionId(idx: number): string {
    if (idx < 0) return '';
    let bytes: Uint8Array;
    if (idx < 256) {
      bytes = new Uint8Array([idx]);
    } else if (idx < 65536) {
      bytes = new Uint8Array([idx & 0xFF, (idx >> 8) & 0xFF]);
    } else if (idx < 16777216) {
      bytes = new Uint8Array([idx & 0xFF, (idx >> 8) & 0xFF, (idx >> 16) & 0xFF]);
    } else {
      bytes = new Uint8Array([idx & 0xFF, (idx >> 8) & 0xFF, (idx >> 16) & 0xFF, (idx >> 24) & 0xFF]);
    }
    const b64 = new util.Base64Helper().encodeToStringSync(bytes);
    // 注: 不用正则 /\//g 替换 '/' — 其中 '//' 序列会被 check_braces 误判为行注释 (假阳性)
    return b64.replace(/\+/g, '-').split('/').join('_').replace(/=+$/, '');
  }

  /** 复制选项深链 (PC "Copy link": 消息公开链接 + ?option=base64; getMessageLink 仅公开会话
   *  可用, 私聊/失败 toast 兜底 — 同 PC hasDirectLink 门控语义) */
  private async copyOptionLink(idx: number): Promise<void> {
    const p = this.poll;
    if (p === undefined || idx < 0 || idx >= p.options.length) return;
    const enc = this.encodePollOptionId(idx);
    if (enc.length === 0) return;
    try {
      const link = await ChatFacade.get().getMessageLink(this.chatId, this.messageId);
      const separator = link.indexOf('?') >= 0 ? '&' : '?';
      const data = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, link + separator + 'option=' + enc);
      await pasteboard.getSystemPasteboard().setData(data);
      this.getUIContext().getPromptAction().showToast({ message: rs('pollopt_link_copied', '已复制选项链接') });
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: rs('pollopt_link_failed', '无法生成选项链接') });
    }
  }

  /** 回复该选项 (PC "Reply to option": 本地回复条指向投票消息, 选项文本作预览;
   *  poll_option_id 透传 (inputMessageReplyToMessage.poll_option_id, tl:3068) 需打通
   *  composeState 全链, 登记 P3 后续) */
  private replyToOption(idx: number): void {
    const p = this.poll;
    if (p === undefined || idx < 0 || idx >= p.options.length) return;
    History.getInstance().startReply(this.messageId, p.options[idx].text, '');
  }

  /** 选项菜单「撤回投票」(PC FillPollOptionPage 首项; 与气泡内收回投票同源 —
   *  setPollAnswer 空数组 + 乐观回退 + refreshOne; 测验/已结束/未投不显示) */
  private async retractFromOptionMenu(): Promise<void> {
    const p = this.poll;
    if (p === undefined || p.isQuiz || p.isClosed || !this.pollHasVoted()) return;
    try {
      await ChatFacade.get().setPollAnswer(this.chatId, this.messageId, []);
      for (let i = 0; i < p.options.length; i++) {
        if (p.options[i].isChosen) {
          if (p.options[i].voterCount > 0) p.options[i].voterCount -= 1;
          if (p.totalVoters > 0) p.totalVoters -= 1;
        }
        p.options[i].isChosen = false;
      }
      p.chosenOptionIds = [];
      History.getInstance().refreshOne(this.messageId);
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: rs('action_failed', '操作失败') });
    }
  }

  /** "+ 添加选项" 可用启发式 (PC: messagePoll.can_add_option 服务端标志, 气泡模型未映射 —
  *  本地近似: 自己发起+未结束+非测验; quiz 无开放选项 (inputPollTypeQuiz 无 allow_adding_options),
  *  提交时服务端拒绝经 toast 兜底) */
  private pollCanAddOption(): boolean {
    const p = this.poll;
    return p !== undefined && this.isOutgoing && !p.isClosed && !p.isQuiz;
  }

  /** 菜单项「添加选项」: 打开内联输入行 (同 PollVotersPanel addMode 交互, 气泡内直输) */
  private startAddOption(): void {
    this.addOptionText = '';
    this.addOptionMode = true;
  }

  private cancelAddOption(): void {
    this.addOptionMode = false;
    this.addOptionText = '';
  }

  /** 提交添加选项 (ChatFacade.addPollOption 封装; 成功后收输入行 + refreshOne —
   *  服务端经 updateMessageContent 回灌 can_add_option 与新选项) */
  private async submitAddOption(): Promise<void> {
    const text = this.addOptionText.trim();
    if (text.length === 0 || this.addOptionSending) return;
    if (!this.pollCanAddOption()) {
      this.getUIContext().getPromptAction().showToast({ message: rs('poll_add_option_disabled', '当前投票不可添加选项') });
      return;
    }
    this.addOptionSending = true;
    try {
      await ChatFacade.get().addPollOption(this.chatId, this.messageId, text);
      this.addOptionMode = false;
      this.addOptionText = '';
      this.getUIContext().getPromptAction().showToast({ message: rs('poll_option_added', '已添加选项') });
      History.getInstance().refreshOne(this.messageId);
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: rs('poll_option_add_failed', '添加选项失败') });
    } finally {
      this.addOptionSending = false;
    }
  }

  /** 复用换 poll 复位选项菜单状态 (输入行不串到新消息) */
  private resetOptionMenuState(): void {
    this.addOptionMode = false;
    this.addOptionText = '';
    this.addOptionSending = false;
  }

  /** 选项行右键/长按子菜单 (16-9b, PC FillPollOptionPage 对齐): 撤回投票 (已投未关闭
   *  非测验) / 回复该选项 / 复制文本 / 复制深链 / 删除选项 (option.id 非空, 可删性点击时
   *  权威校验) / 「由 X 添加」信息行 (添加者已解析); Menu.onAppear 预取添加者名 (下次打开命中)。
   *  悬停/长按双响应: 行内区域覆盖消息级菜单 (PC 右键选项=选项菜单语义) */
  @Builder
  optionMenu(idx: number) {
    Menu() {
      if (this.pollRetractable()) {
        MenuItem({ content: '↩ ' + rs('poll_retract', '收回投票') })
          .onClick(() => { this.retractFromOptionMenu(); })
      }
      MenuItem({ content: '↩ ' + rs('pollopt_reply', '回复该选项') })
        .onClick(() => { this.replyToOption(idx); })
      MenuItem({ content: '⧉ ' + rs('pollopt_copy_text', '复制文本') })
        .onClick(() => { this.copyOptionText(idx); })
      MenuItem({ content: '🔗 ' + rs('pollopt_copy_link', '复制深链') })
        .onClick(() => { this.copyOptionLink(idx); })
      if (this.optionHasId(idx)) {
        MenuItem({ content: '🗑 ' + rs('pollopt_delete', '删除选项') })
          .onClick(() => { this.deleteOption(idx); })
      }
      if (this.optionAuthorLabel(idx).length > 0) {
        MenuItem({ content: this.optionAuthorLabel(idx) })
          .enabled(false)
      }
      if (this.pollCanAddOption() && !this.addOptionMode) {
        MenuItem({ content: '+ ' + rs('poll_add_option', '添加选项') })
          .onClick(() => { this.startAddOption(); })
      }
    }
    .onAppear(() => { this.preloadOptionAuthor(idx); })
  }

  /** "+ 添加选项" 内联输入行 (菜单项触发; 提交 addPollOption, 与 PollVotersPanel addMode 同交互) */
  @Builder
  addOptionRow() {
    Row() {
      TextInput({ placeholder: rs('poll_add_option_hint', '输入新选项'), text: this.addOptionText })
        .layoutWeight(1)
        .height(34)
        .fontSize(13)
        .maxLength(100)
        .backgroundColor($r('app.color.pc_input_bg'))
        .borderRadius(6)
        .onChange((v: string) => { this.addOptionText = v; })
      Text(this.addOptionSending ? rs('sending', '发送中…') : rs('poll_add_option_ok', '添加'))
        .fontSize(12)
        .fontColor($r('app.color.pc_selected_text'))
        .backgroundColor($r('app.color.pc_accent'))
        .borderRadius(6)
        .padding({ left: 10, right: 10, top: 5, bottom: 5 })
        .margin({ left: 6 })
        .onClick(() => { this.submitAddOption(); })
        .accessibilityText(rs('poll_add_option', '添加选项'))
      Text('✕')
        .fontSize(12)
        .fontColor($r('app.color.pc_text_secondary'))
        .margin({ left: 8 })
        .onClick(() => { this.cancelAddOption(); })
        .accessibilityText(rs('cancel', '取消'))
    }
    .width('100%')
    .margin({ top: 6 })
  }

  build() {
    // FIX-16-10 补强: poll 对象变化 (消息加载/投票后 refreshOne 回灌新对象, 同实例
    // 不触发 aboutToReuse) → 延迟重解析最近投票者; 经 onAppear 回调写 @State (build 期
    // 禁赋值 — @Entry build 仅允许单一容器根节点, 状态写入移入组件回调)
    Column() {
      if (this.poll !== this.lastVoterPoll) {
        Column()
          .visibility(Visibility.None)
          .onAppear(() => {
            this.lastVoterPoll = this.poll;
            setTimeout(() => {
              this.loadRecentVoters();
            }, 0);
          })
      }
      // F22 (16-8): poll 结果变化 (自己投票乐观更新/updatePoll 实时计票/封口回灌) →
      // 延迟 animateTo 进度条过渡; 签名不变不触发 (换 poll 同结果防重复动画)
      if (this.pollAnimSig() !== this.lastAnimSig) {
        Column()
          .visibility(Visibility.None)
          .onAppear(() => {
            if (this.pollAnimSig() === this.lastAnimSig) return;  // 复用重置/在途已处理
            this.lastAnimSig = this.pollAnimSig();
            this.runResultAnim();
          })
      }
      // R49 F26: poll 对象变化 (消息加载/投票后回灌新对象, 同实例不触发 aboutToReuse) →
      // 延迟重载附媒体缩略图 (同 lastVoterPoll 守卫模式)
      if (this.poll !== this.lastMediaPoll) {
        Column()
          .visibility(Visibility.None)
          .onAppear(() => {
            this.lastMediaPoll = this.poll;
            setTimeout(() => {
              this.loadPollMedia();
            }, 0);
          })
      }
      // R49 F26: 附媒体缩略图 (messagePoll.media → pollMediaPhoto, 创建侧对齐仅图片;
      // 下载完成即渲染, 未下载经 MediaStore 低优拉取; 尺寸缺失 16:9 兜底)
      if (this.pollMediaPath.length > 0) {
        Image(toFileUri(this.pollMediaPath))
          .width('100%')
          .constraintSize({ maxWidth: 430, maxHeight: '60%' })
          .aspectRatio(this.pollMediaAspect())
          .objectFit(ImageFit.Contain)
          .borderRadius(6)
          .sourceSize({ width: 840, height: 840 })
          .margin({ bottom: 6 })
      }
      // M25 问题富文本: 改 TGCaptionText 渲染 (实体分段/链接自包含; TDLib question 为
      // formattedText, 模型暂未映射实体 → 默认空数组走纯文本分支, 数据层补齐后自动富化)
      Row() {
        Text('📊 ')
          .fontSize(14)
          .fontColor($r('app.color.pc_text'))
        TGCaptionText({
          text: this.pollQuestion()
        })
        .layoutWeight(1)
        // 补偿 TGCaptionText 内部 margin top 4 (其设计为 caption 置于媒体下方):
        // 行内抵消后问题文本与 📊 图标垂直居中 (否则文本随内部上边距被下推 ~2vp)
        .margin({ top: -4 })
      }
      .width('100%')
      .margin({ bottom: 6 })
      // R49 F26: 投票描述 (messagePoll.description, 创建侧 TGPollComposer 描述输入;
      // 富文本实体暂未映射 → TGCaptionText 纯文本分支, 数据层补齐后自动富化)
      if (this.pollDescription().length > 0) {
        TGCaptionText({
          text: this.pollDescription()
        })
        .width('100%')
        .margin({ bottom: 6 })
      }
      if (this.pollHasVoted() || this.pollIsClosed() || this.pollRestricted()) {
        // 结果视图: 已投/已结束/被限制 (FIX-16: 受限用户服务端直接下发结果, PC 语义"被限制自动展示结果")
        ForEach(this.pollOptions(), (opt: TGPollOption, idx: number) => {
          Column() {
            Row() {
              // 测验错选 (✗) 标记用红色与普通选项区分 (对选 ✓ 为 accent)
              Text() {
                Span(this.pollOptionMark(idx) + ' ')
                  // 对错配色对齐本行进度条: ✗ 红 / ✓·☑ accent / · 正文色 (见 pollOptionMark)
                  .fontColor(this.pollOptionMark(idx) === '✗' ? $r('app.color.pc_red')
                    : (this.pollOptionMark(idx) === '✓' || this.pollOptionMark(idx) === '☑'
                      ? $r('app.color.pc_accent') : $r('app.color.pc_text')))
                Span(opt.text)
                  .fontColor($r('app.color.pc_text'))
              }
              .fontSize(13)
              .layoutWeight(1)
              .maxLines(2)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              // R49 F25: 隐藏期 (未结束 + can_see_results=false + 限时) 不显示百分比/票数
              // (TDLib 已清零票数, 显示 0% 误导; 创建者 canSeeResults=true 直见结果不命中)
              if (!this.pollResultsHidden()) {
                Column() {
                  Text(Math.round(this.animPct(idx)) + '%')
                    .fontSize(12)
                    .fontColor($r('app.color.pc_text_secondary'))
                  Text(String(opt.voterCount) + rs('poll_votes_suffix', ' 票'))
                    .fontSize(10)
                    .fontColor($r('app.color.pc_text_hint'))
                }
                .alignItems(HorizontalAlign.End)
                .margin({ left: 8 })
              }
            }
            .width('100%')
            // R49 F25: 隐藏期无进度条时保留底部间距, 防选项行粘连
            .margin({ bottom: this.pollResultsHidden() ? 8 : 0 })
            // R49 F25: 隐藏期不渲染进度条 (票数清零, 0% 进度误导)
            if (!this.pollResultsHidden()) {
              Stack({ alignContent: Alignment.Start }) {
                Column()
                  .width('100%')
                  .height(4)
                  .backgroundColor($r('app.color.pc_divider'))
                  .borderRadius(2)
                Column()
                  .width(this.animPct(idx) + '%')
                  .height(4)
                  .backgroundColor(this.pollOptionMark(idx) === '✗'
                    ? $r('app.color.pc_red') : (this.pollOptionMark(idx) === '✓' || this.pollOptionMark(idx) === '☑'
                      ? $r('app.color.pc_accent') : $r('app.color.pc_text_hint')))
                  .borderRadius(2)
              }
              .width('100%')
              .height(4)
              .margin({ top: 4, bottom: 8 })
            }
          }
          .width('100%')
          .onClick(() => {
            // PC_12: 匿名投票禁用"查看投票者"入口 (点击不触发; controller 守卫 toast 为兜底)
            if (this.pollShowVoters()) {
              this.onShowVoters(idx);
            }
          })
          .accessibilityText(this.pollShowVoters() ? rs('poll_view_voters', '查看投票者 ') + (idx + 1) : rs('poll_results', '投票结果 ') + (idx + 1))
          // 16-9b: 选项行右键/长按子菜单 (覆盖消息级菜单, PC 右键选项=选项菜单语义)
          .bindContextMenu(() => { this.optionMenu(idx) }, ResponseType.RightClick)
          .bindContextMenu(() => { this.optionMenu(idx) }, ResponseType.LongPress)
        }, (opt: TGPollOption, idx: number) => String(idx) + opt.text)
        // R49 F25: 隐藏期提示行 (封口前非创建者视角: 结果将在投票结束后公布;
        // 创建者 canSeeResults=true 直见结果, 已结束/受限恒可见, 均不命中)
        if (this.pollResultsHidden()) {
          Row() {
            Text('🔒 ')
              .fontSize(12)
            Text(rs('poll_results_hidden', '结果将在投票结束后公布'))
              .fontSize(12)
              .fontColor($r('app.color.pc_text_secondary'))
          }
          .width('100%')
          .margin({ top: 2, bottom: 6 })
          .accessibilityText(rs('poll_results_hidden', '结果将在投票结束后公布'))
        }
      } else {
        // 投票视图: 单选点击即投, 多选勾选后确认
        ForEach(this.pollOptions(), (opt: TGPollOption, idx: number) => {
          Row() {
            Text(this.pollMulti()
              ? (this.pollChecked.indexOf(idx) >= 0 ? '☑' : '☐')
              : '◯')
              .fontSize(15)
              .fontColor($r('app.color.pc_accent'))
              .width(22)
              .textAlign(TextAlign.Center)
            Text(opt.text)
              .fontSize(13)
              .fontColor($r('app.color.pc_text'))
              .layoutWeight(1)
              .maxLines(2)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
          .width('100%')
          .padding({ top: 6, bottom: 6 })
          .onClick(() => {
            // FIX-16: 受限时点击选项弹限制提示 (vote_restriction_reason 消费, PC_12 #25);
            // 受限用户已被切到结果视图, 此守卫为渲染窗口期兜底
            if (this.pollRestricted()) {
              this.getUIContext().getPromptAction().showToast({ message: this.pollRestrictionText() });
              return;
            }
            this.onOptionTap(idx);
          })
          .accessibilityText(rs('poll_select_option', '选择选项 ') + (idx + 1))
          // 16-9b: 选项行右键/长按子菜单 (覆盖消息级菜单, PC 右键选项=选项菜单语义)
          .bindContextMenu(() => { this.optionMenu(idx) }, ResponseType.RightClick)
          .bindContextMenu(() => { this.optionMenu(idx) }, ResponseType.LongPress)
        }, (opt: TGPollOption, idx: number) => 'v' + String(idx) + opt.text)
        if (this.pollMulti()) {
          Text(this.pollSubmitting ? rs('poll_submitting', '提交中…') : rs('poll', '投票'))
            .fontSize(13)
            .fontColor($r('app.color.pc_selected_text'))
            .backgroundColor($r('app.color.pc_accent'))
            .borderRadius(8)
            .padding({ left: 20, right: 20, top: 6, bottom: 6 })
            .margin({ top: 4 })
            .alignSelf(ItemAlign.End)
            .onClick(() => {
              this.onSubmitVote();
            })
            .accessibilityText(rs('poll_submit_vote', '提交投票'))
        }
      }
      // FIX-16-10: 最近投票者头像行 (poll.recentVoterIds, PC_12 #8; 仅结果视图展示 —
      // 已投/已结束/被限制, 防未投票时泄漏投票者 (作者场景 TDLib 也会下发);
      // 匿名/无投票 → 整行隐藏; 最多 3 个头像 + 超出 +N; 内联头像 — 不嵌 @ReusableV2
      // TGAvatar (同 TGMediaInfoCard / MessageRow 先例),
      // 全链路复用 AvatarLoader + avatarColor, 视觉等价)
      if ((this.pollHasVoted() || this.pollIsClosed() || this.pollRestricted())
        && this.recentVoters.length > 0) {
        Row({ space: 4 }) {
          ForEach(this.recentVoters, (v: RecentVoterAvatar, idx: number) => {
            Stack() {
              if (v.uri.length > 0) {
                Image(toFileUri(v.uri))
                  .width(18)
                  .height(18)
                  // sourceSize: 官方语义 — 解码分辨率上限, 内存按解码尺寸计; 投票者头像按显示 2x 解码
                  .sourceSize({ width: 36, height: 36 })
                  .borderRadius(9)
                  .objectFit(ImageFit.Cover)
              } else {
                Text(this.voterInitial(v.name))
                  .fontSize(8)
                  .fontColor(Color.White)
                  .fontWeight(FontWeight.Medium)
                  .textAlign(TextAlign.Center)
                  .width(18)
                  .height(18)
                  .borderRadius(9)
                  .backgroundColor(avatarColor(Math.abs(v.uid)))
              }
            }
          }, (v: RecentVoterAvatar, idx: number) => String(v.uid) + '_' + String(idx))
          if (this.recentExtra() > 0) {
            Text('+' + this.recentExtra())
              .fontSize(9)
              .fontColor($r('app.color.pc_text_secondary'))
              .textAlign(TextAlign.Center)
              .width(18)
              .height(18)
              .borderRadius(9)
              .backgroundColor($r('app.color.pc_selected_bg'))
          }
        }
        .margin({ top: 2 })
        .accessibilityText(rs('poll_recent_voters', '最近投票者'))
      }
      // 底部: 参与人数 + 匿名/公开 + (自己发起且未结束→结束投票) + (自己投过且未关闭且非测验→收回投票)
      Row() {
        Text(this.pollFooter())
          .fontSize(11)
          .fontColor($r('app.color.pc_text_hint'))
          .layoutWeight(1)
        if (this.isOutgoing && !this.pollIsClosed()) {
          Text(rs('poll_stop', '结束投票'))
            .fontSize(11)
            .fontColor($r('app.color.pc_accent'))
            .onClick(() => {
              this.onStopPoll();
            })
        }
        if (this.pollRetractable()) {
          Text(rs('poll_retract', '收回投票'))
            .fontSize(11)
            .fontColor($r('app.color.pc_accent'))
            .margin({ left: 10 })
            .onClick(() => {
              this.onRetractVote();
            })
            .accessibilityText(rs('poll_retract', '收回投票'))
        }
      }
      .width('100%')
      .margin({ top: 4 })
      // 16-9b: "+ 添加选项" 内联输入行 (选项菜单「添加选项」触发; 服务端 can_add_option
      // 拒绝经提交 toast 兜底; 复用换 poll 由 resetOptionMenuState 收起)
      if (this.addOptionMode) {
        this.addOptionRow()
      }
      // FIX-16: 受限提示行 (vote_restriction_reason 消费: 国家/会员/未发送等限制, 警告色常驻)
      if (this.pollRestricted()) {
        Text(this.pollRestrictionText())
          .fontSize(11)
          .fontColor($r('app.color.pc_warning'))
          .width('100%')
          .margin({ top: 4 })
          .accessibilityText(rs('poll_restricted', '投票受限'))
      }
      // M25 解答折叠: 已投/已结束才可见 (防未投票泄漏答案), "查看解答"点击展开/收起
      if (this.pollExplanation().length > 0 && (this.pollHasVoted() || this.pollIsClosed())) {
        if (!this.explanationExpanded) {
          Text(rs('poll_view_answer', '查看解答'))
            .fontSize(12)
            .fontColor($r('app.color.pc_accent'))
            .margin({ top: 4 })
            .alignSelf(ItemAlign.Start)
            .onClick(() => {
              this.explanationExpanded = true;
            })
            .accessibilityText(rs('poll_view_answer', '查看解答'))
        } else {
          Column() {
            Text('💡 ' + this.pollExplanation())
              .fontSize(12)
              .fontColor($r('app.color.pc_text_secondary'))
              .alignSelf(ItemAlign.Start)
            Text(rs('poll_hide_answer', '收起解答'))
              .fontSize(12)
              .fontColor($r('app.color.pc_accent'))
              .margin({ top: 2 })
              .alignSelf(ItemAlign.Start)
              .onClick(() => {
                this.explanationExpanded = false;
              })
              .accessibilityText(rs('poll_hide_answer', '收起解答'))
          }
          .alignItems(HorizontalAlign.Start)
          .width('100%')
          .margin({ top: 4 })
        }
      }
    }
    .width('100%')
    .padding({ top: 4, bottom: 2 })
  }
}

import { PCIconButton } from '@tgoh/uicomponents';
import { SYM_SEARCH, SYM_PHONE, SYM_MIC, SYM_MORE, SYM_BOOKMARK, SYM_LOCK } from '@tgoh/uicomponents';
import { PCStatusBar } from '@tgoh/uicomponents';
import { PCAvatar } from '@tgoh/uicomponents';
import { Dialogs, DialogsListener, ChatType, ChatFacade, rs } from '@tgoh/core';
import { NotificationCenter, TGEvent } from '@tgoh/core';
import { GroupCallController } from '@tgoh/core';
import { showDialogMuteMenu } from '@tgoh/dialogs';
import { pasteboard } from '@kit.BasicServicesKit';
import { window } from '@kit.ArkUI';
import { common } from '@kit.AbilityKit';
// v3 契约 §2.1: 顶栏 ← 与系统返回同一入口 (BackDispatcher 第 2 波 R1 下沉 @tgoh/core,
// 本文件只调用不实现, ← 直调 BackDispatcher.handle('inapp'))
import { BackDispatcher } from '@tgoh/core';

/** 密聊 id 偏移 — TDLib ZERO_SECRET_CHAT_ID=-2000000000000 (DialogId.h:26/90-96:
 *  chat.id = ZERO_SECRET_CHAT_ID + secretChatId); getSecretChat 需正数 id
 *  (同 InfoPanel.ets:63) */
const SECRET_CHAT_ID_OFFSET: number = 2000000000000;

/**
 * 聊天列顶栏 (中栏标题区)。
 * 从 MainWindow chatColumn Builder 顶栏区块提炼
 * (返回按钮/头像按钮/标题/副标题/搜索/⋯更多菜单/详情列与扩展列收起按钮 + hover 反馈)。
 * 副标题本地响应式计算 (镜像 MainWindow.subtitleText 级联: typing > 成员数 > 在线 > 最后消息),
 * 经 Dialogs 通知订阅自刷 —— 父级 onChangeCb 同值赋 @State 不触发 V1 重建, 仅靠 prop 传值
 * "正在输入…"/"在线"不会随状态变化刷新; 父级 subtitle/isTyping prop 仅作无选中会话时兜底。
 * F32: 密聊会话 (chatType===ChatType.Secret) 头部徽标 — 标题前锁图标 (SYM_LOCK,
 * 与列表锁标识同款) + 副标题恒显加密状态 (「加密」/「加密 · TTL 档位」, 替代常规
 * typing/在线状态链); TTL 为打开会话时 getSecretChat.ttl 快照 (fork 密聊改 TTL 仅
 * updateSecretChat 承载, 应用侧零消费 — R42 A14 登记, 重开会话刷新, 与信息面板口径一致)。
 * 业务动作经回调驱动。
 * props: title (会话标题, 空=未选中占位 select_chat) / subtitle (副标题文案) /
 *        isTyping (副标题高亮色) / backVisible (1栏 chat 模式返回按钮) /
 *        titleClickable (全列数点击标题开详情: 1栏覆盖层/2+栏详情列, 分流见 MainWindow.onTitleClick) /
 *        avatarVisible (L2: 2/3/4栏顶栏头像按钮, 点击开详情列; 1栏返回键替代) /
 *        showMore (⋯菜单可见) /
 *        showCall (私聊语音通话按钮可见, 显隐由调用方判定) /
 *        showVoiceChat (群通话入口按钮可见, 显隐由调用方 HeaderVoiceChatGate 判定:
 *                      进行中/定时点击加入, 无活动仅可管理组织者可见并点击发起) /
 *        infoVisible/rightVisible (列收起标志, 决定箭头方向) /
 *        infoCollapseVisible/extCollapseVisible (宽度足够显示收起按钮)。
 * 回调: onTitleClick / onSearch / onCall (语音通话, 通话按钮左键直呼;
 *        R27 L11d: 右键菜单「语音通话」「视频通话」两项, 视频经 onCallVideo) /
 *        onCallVideo (视频通话 → 调用方 startCall(isVideo:true)) /
 *        onOpenVoiceChat (群通话 → 打开 GroupCallPanel, 调用方经 TGEvent.OpenGroupCall 分发) /
 *        onMenuSearch / onMenuMute(seconds) / onMenuUnread (标为已读/未读) /
 *        onMenuPin / onMenuClear / onMenuDelete / onInfoCollapse / onExtCollapse。
 * 标题区右键菜单 (tdesktop 同款: 复制标题/复制链接/查看信息; 链接优先 t.me/username,
 * 私聊无用户名走 tg:// 深链, 无公开链接的群/频道隐藏复制链接项; 查看信息复用 onTitleClick)。
 * 样式与 MainWindow 原实现逐像素一致。
 */
@ComponentV2
export struct TGChatHeader {
  @Param title: string = '';
  @Param subtitle: string = '';
  @Param isTyping: boolean = false;
  @Param backVisible: boolean = false;
  @Param titleClickable: boolean = false;
  /** 顶栏头像按钮显隐 (L2: 2/3/4栏显示, 点击开详情列; 1栏由返回键替代) */
  @Param avatarVisible: boolean = false;
  @Param showMore: boolean = false;
  /** 语音通话按钮可见 (调用方按"私聊且对方非机器人"判定) */
  @Param showCall: boolean = false;
  /** 语音聊天按钮可见 (R15-37g: 群/频道且 通话进行中 或 我可管理视频通话;
   *  调用方 HeaderVoiceChatGate 判定; 进行中点击加入, 无活动组织者点击发起) */
  @Param showVoiceChat: boolean = false;
  /** 收藏夹会话「子区」按钮可见 (FIX-24b; 调用方按"与自己的私聊"判定) */
  @Param showSavedTopics: boolean = false;
  @Param infoVisible: boolean = true;
  @Param rightVisible: boolean = true;
  @Param infoCollapseVisible: boolean = false;
  @Param extCollapseVisible: boolean = false;
  @Param onTitleClick: () => void = () => {};
  @Param onSearch: () => void = () => {};
  /** 语音通话 (调用方 → CallController.startCall; 通话按钮左键直呼 + 右键菜单项) */
  @Param onCall: () => void = () => {};
  /** 视频通话 (R27 L11d: 通话按钮右键菜单「视频通话」项 → 调用方 startCall(isVideo:true);
   *  相机权限由 CallController.start 内部前置申请, 被拒不中止通话, 自动降级纯语音) */
  @Param onCallVideo: () => void = () => {};
  /** 语音聊天 (R15-37g: 打开群通话面板; 调用方 MainWindow.openHeaderVoiceChat 分发) */
  @Param onOpenVoiceChat: () => void = () => {};
  /** 收藏夹会话 → 打开已保存消息子区列表 (FIX-24b) */
  @Param onOpenSavedTopics: () => void = () => {};
  @Param onMenuSearch: () => void = () => {};
  @Param onMenuMute: (seconds: number) => void = () => {};
  /** 标为已读/标为未读 (⋯ 菜单; MainWindow → ChatActions.toggleMarkUnread) */
  @Param onMenuUnread: () => void = () => {};
  @Param onMenuPin: () => void = () => {};
  @Param onMenuClear: () => void = () => {};
  @Param onMenuDelete: () => void = () => {};
  @Param onInfoCollapse: () => void = () => {};
  @Param onExtCollapse: () => void = () => {};
  @Local moreHover: boolean = false;
  @Local collapseHover: boolean = false;
  @Local extHover: boolean = false;
  /** 状态栏高度 (vp): 沉浸式窗口下顶栏内容下移避让, 否则被状态栏压缩 (同 TGSidebarHeader) */
  @Local statusBarTop: number = 0;
  /** 副标题实时文案 (typing/在线/成员数/最后消息, 随 Dialogs 通知自刷; 父级 prop 同值赋值不触发重建) */
  @Local liveSubtitle: string = '';
  /** 副标题高亮态 (正在输入) */
  @Local liveTyping: boolean = false;
  /** 会话静音态 (驱动静音菜单动态渲染: 已静音显"取消静音", 未静音只显时长档) */
  @Local muted: boolean = false;
  /** 当前会话未读态 (unreadCount>0 或 markAsUnread; 驱动标为已读/未读菜单文案) */
  @Local unread: boolean = false;
  /** 群通话进行中态 (R15-37g: tip 区分"语音聊天"加入 / "开始语音聊天"发起; 随 TGEvent.
   *  GroupCallChatState 订阅自刷 — updateChatVideoChat 不触发 Dialogs notify (仅群通话
   *  过滤转发, 见 groupCallStateCb), 依赖 Dialogs notify 会滞后至 60s 定时器) */
  @Local voiceChatActive: boolean = false;
  /** 当前会话密聊态 (chatType === ChatType.Secret; F32: 驱动头部锁图标 + 加密状态副标题,
   *  随 Dialogs 通知自刷, 与列表锁标识 TGDialogRow.ets:274 同源判定) */
  @Local secretChat: boolean = false;
  /** 密聊自毁计时器秒数 (0=关闭; F32: 权威源 getSecretChat.ttl — fork 密聊分支不改
   *  chat.message_auto_delete_time (R42 A14 实证), 不可复用 __tdChat.messageAutoDeleteTime;
   *  切到密聊会话懒加载, 加载失败保持 0 仅显「加密」) */
  @Local secretTtlSeconds: number = 0;
  /** 已加载 TTL 的密聊会话 id (0=无; 判重防 refreshLive 高频触发重复 RPC) */
  private secretChatIdLoaded: number = 0;
  /** 副标题定时刷新句柄 ("x 分钟前上线" 等相对时间每分钟重算; aboutToDisappear 清理) */
  private subtitleTimer: number = -1;
  /** 窗口尺寸监听句柄 (aboutToDisappear 解除, 防监听泄漏; 同 TGSidebarHeader) */
  private windowRef: window.Window | undefined = undefined;
  /** 组件销毁标志 (getLastWindow 异步回调可能晚于 aboutToDisappear, 防销毁后注册监听) */
  private destroyed: boolean = false;
  /** 窗口尺寸监听回调引用 (off 需传同引用, 避免误移除同窗口的其他监听) */
  private sizeCb: () => void = () => {
    this.measureStatusBar();
  };
  /** 状态栏重测回调固定引用 (F21: 每次 windowSizeChange 不再新建闭包, measure 同引用去重只注册一次; aboutToDisappear 注销防泄漏) */
  private statusBarCb: (top: number) => void = (top: number) => {
    this.statusBarTop = top;
  };
  /** Dialogs 通知订阅 (aboutToAppear 注册 / aboutToDisappear 注销, 与 MainWindow/HistoryPanel 同 Set 扇出) */
  private dialogsCb: DialogsListener = () => {
    this.refreshLive();
  };

  /** P1-A5: 多账号切换 → 重注册 Dialogs 监听 (切号时 Dialogs.dispose 清空全部监听器,
   *  Ready→Ready 切号不重建本组件, 不重注册则切号后顶栏 typing/在线/静音实时态断链;
   *  仿 HistoryPanel.switchAccountCb 模式) */
  private switchCb: (index: Object) => void = (index: Object) => {
    Dialogs.getInstance().onChanged(this.dialogsCb);
    this.refreshLive();
  };
  /** 群通话状态变化 (R15-37g: GroupCallController 广播 TGEvent.GroupCallChatState, 参数 chatId;
   *  updateChatVideoChat 不触发 Dialogs notify — 仅群通话过滤转发 (GroupCallController
   *  handleUpdateChatVideoChat 只 post 本事件, MainWindow L174-176/TDLibService L444-448 实证),
   *  无本订阅则通话开始/结束时 voiceChatActive (tip「加入/发起」) 滞后至下次 notify 或 60s
   *  定时器; NotificationCenter L33 契约即"TGChatHeader 订阅刷新头部入口显隐") */
  private groupCallStateCb: (chatId: Object) => void = (chatId: Object) => {
    if (Number(chatId) === Dialogs.getInstance().getSelectedId()) {
      this.refreshLive();
    }
  };

  aboutToAppear(): void {
    PCStatusBar.measure(this.getUIContext(), this.statusBarCb);
    // L5: 窗口尺寸/安全区变化 → 重测状态栏高度 (原仅 aboutToAppear 测一次, 窗口移动/旋转后避让失效;
    // 同 TGSidebarHeader 订阅)
    this.destroyed = false;
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      // window.getLastWindow(ctx): 异步取当前窗口实例 (入参为宿主 UIAbilityContext; API 12 起标记
      // deprecated, UIContext.getWindow 未全版本可用前沿用此路径, 见 docs/pitfalls/kit-arkui.md;
      // 同 TGSidebarHeader 批注); 取窗失败 Promise reject, 由下方 catch 保持初始测量值
      window.getLastWindow(ctx).then((win: window.Window) => {
        // 组件已销毁: 丢弃句柄, 不再注册监听 (销毁前已注册的由 aboutToDisappear 解除)
        if (this.destroyed) return;
        this.windowRef = win;
        win.on('windowSizeChange', this.sizeCb);
      }).catch(() => {
        // getLastWindow 失败: 保持初始测量值
      });
    } catch (e) {
      // 测量失败: 保持初始值
    }
    // 打通 typing/在线副标题响应式链路: 订阅 Dialogs notify (含 updateChatAction 等 typing 事件)
    this.refreshLive();
    Dialogs.getInstance().onChanged(this.dialogsCb);
    // P1-A5: 切号重注册 Dialogs 监听 (切号后顶栏实时态断链修复)
    NotificationCenter.getInstance().observe(TGEvent.SwitchAccount, this.switchCb as () => void);
    // R15-37g: 群通话状态变化 → 重算 voiceChatActive (updateChatVideoChat 不触发 Dialogs notify)
    NotificationCenter.getInstance().observe(TGEvent.GroupCallChatState, this.groupCallStateCb as () => void);
    // "x 分钟前上线" 随分钟漂移: 每 60s 重算副标题 (销毁时清理)
    this.subtitleTimer = setInterval(() => {
      this.refreshLive();
    }, 60000) as number;
  }

  aboutToDisappear(): void {
    this.destroyed = true;
    if (this.windowRef !== undefined) {
      try {
        this.windowRef.off('windowSizeChange', this.sizeCb);
      } catch (e) {
        // 监听解除失败: 忽略
      }
      this.windowRef = undefined;
    }
    // F21: 注销状态栏重测回调 (防闭包持实例泄漏)
    PCStatusBar.unregister(this.statusBarCb);
    Dialogs.getInstance().removeListener(this.dialogsCb);
    // P1-A5: 退订切号重注册
    NotificationCenter.getInstance().remove(TGEvent.SwitchAccount, this.switchCb as () => void);
    // R15-37g: 退订群通话状态 (与注册对称, 防监听泄漏)
    NotificationCenter.getInstance().remove(TGEvent.GroupCallChatState, this.groupCallStateCb as () => void);
    if (this.subtitleTimer >= 0) {
      clearInterval(this.subtitleTimer);
      this.subtitleTimer = -1;
    }
  }


  /** 重测状态栏高度 (vp, 异步回调; windowSizeChange 订阅回调; F21: 复用固定闭包, 同引用去重不重复注册) */
  private measureStatusBar(): void {
    PCStatusBar.measure(this.getUIContext(), this.statusBarCb);
  }

  /** 重算本地实时副标题/typing/静音/未读态/群通话态/密聊态并同步 @State
   *  (Dialogs 通知与 60s 定时器共用) */
  private refreshLive(): void {
    const typing = this.localTyping();
    const secret = this.localSecret();
    // F32: 密聊 TTL 懒加载 — 切到新密聊会话时经 getSecretChat 取 ttl (0=关闭);
    // 会话 id 判重防重复 RPC (refreshLive 由 Dialogs 通知/60s 定时器高频触发);
    // 新会话先复位再算副标题 (本帧起仅显「加密」, RPC 回填后重算), 切出密聊复位判重 id
    if (secret) {
      const d = Dialogs.getInstance().getSelected();
      if (d !== undefined && d.id !== this.secretChatIdLoaded) {
        this.secretChatIdLoaded = d.id;
        this.secretTtlSeconds = 0;
        this.loadSecretTtl(d.id);
      }
    } else {
      this.secretChatIdLoaded = 0;
    }
    const text = this.localSubtitle();
    const muted = this.localMuted();
    const unread = this.localUnread();
    const vcActive = this.voiceChatActiveNow();
    if (typing !== this.liveTyping || text !== this.liveSubtitle || muted !== this.muted ||
      unread !== this.unread || vcActive !== this.voiceChatActive || secret !== this.secretChat) {
      this.liveTyping = typing;
      this.liveSubtitle = text;
      this.muted = muted;
      this.unread = unread;
      this.voiceChatActive = vcActive;
      this.secretChat = secret;
    }
  }

  /** 本地实时副标题 (镜像 MainWindow.subtitleText 级联: typing > 成员数 > 在线 > 最后消息;
   *  F32: 密聊头部副标题 = 加密状态文案, 替代常规状态链 — tdesktop/Android 密聊头部恒显加密提示) */
  private localSubtitle(): string {
    const d = Dialogs.getInstance().getSelected();
    if (!d) return this.subtitle;
    if (d.chatType === ChatType.Secret) return this.secretStatusText();
    if (d.typingUsers.length > 0) {
      if (d.isGroup) {
        return d.typingUsers.length > 1
          ? rs('typing_group', '%1$s 等%2$d人 正在输入…', d.typingUsers[0], d.typingUsers.length)
          : rs('typing_single', '%1$s 正在输入…', d.typingUsers[0]);
      }
      return rs('typing', '正在输入…');
    }
    if (d.__tdChat && d.__tdChat.memberCount > 0) {
      if (d.isChannel) return rs('subscribers_count', '%1$d 订阅者', d.__tdChat.memberCount);
      if (d.isGroup) return rs('members_count', '%1$d 成员', d.__tdChat.memberCount);
    }
    if (d.__tdUser) {
      if (d.__tdUser.isOnline) return rs('online', '在线');
      if (d.__tdUser.lastSeen > 0) {
        const diff: number = Math.floor(Date.now() / 1000) - d.__tdUser.lastSeen;
        if (diff < 3600) return rs('last_seen_min', '%1$d 分钟前上线', Math.floor(diff / 60));
        if (diff < 86400) return rs('last_seen_hour', '%1$d 小时前上线', Math.floor(diff / 3600));
        return rs('offline', '离线');
      }
    }
    return d.lastMessage.length > 0 ? d.lastMessage : '';
  }

  /** 本地实时 typing 判定 (镜像 MainWindow.isTyping; 无选中会话时回退父级 isTyping prop —
   *  兑现注释契约「父级 subtitle/isTyping 仅作无选中会话时兜底」, 与 localSubtitle 同款对称;
   *  有选中会话时恒读 Dialogs 实时值, prop 不参与) */
  private localTyping(): boolean {
    const d = Dialogs.getInstance().getSelected();
    return d === undefined ? this.isTyping : d.typingUsers.length > 0;
  }

  /** 本地密聊判定 (chatTypeSecret → ChatType.Secret, mapper Chat.ets:83-92;
   *  与列表锁标识 TGDialogRow.ets:274 同源判定) */
  private localSecret(): boolean {
    const d = Dialogs.getInstance().getSelected();
    return d !== undefined && d.chatType === ChatType.Secret;
  }

  /** 密聊头部加密状态文案 (tdesktop 密聊头部 TTL 提示语义: 「加密」/「加密 · 1 秒/5 秒/1 分钟…」;
   *  TTL 档位对齐 InfoPanel.secretTtlLabel (R41 A4 + R49 F33: 0/1/5/60/3600/86400 六档),
   *  非档位值 (他端可设 2-15s/30s 等, 跨端回流) 直显秒数兜底 — 原 else 落「1 分钟」档位对
   *  1 小时/1 天/非档位值显示错误文案; 档位键 infoact_* 复用 settings 既有资源) */
  private secretStatusText(): string {
    const t = this.secretTtlSeconds;
    if (t <= 0) return rs('chat_secret_encrypted', '加密');
    let tier: string;
    if (t === 1) tier = rs('infoact_1s', '1 秒');
    else if (t === 5) tier = rs('infoact_5s', '5 秒');
    else if (t === 60) tier = rs('infoact_1m', '1 分钟');
    else if (t === 3600) tier = rs('infoact_1h', '1 小时');
    else if (t === 86400) tier = rs('infoact_1d', '1 天');
    else tier = rs('infoact_secs', '%1$d 秒', t);
    return rs('chat_secret_encrypted_ttl', '加密 · %1$s', tier);
  }

  /** 密聊 TTL 懒加载 (getSecretChat, tl:11392; 权威源 — fork 密聊分支不改
   *  chat.message_auto_delete_time, R42 A14 实证; 同 InfoPanel.loadSecretChat 模式:
   *  入参 chatId 捕获 + 竞态保护 (期间切会话/组件销毁则丢弃), 失败保持 0 仅显「加密」;
   *  注: 密聊改 TTL 仅 updateSecretChat 承载 (应用侧零消费, R42 A14 登记), 头部 TTL
   *  为打开会话时快照, 重开会话刷新 — 与密聊信息面板重进重读覆盖口径一致) */
  private async loadSecretTtl(chatId: number): Promise<void> {
    try {
      const res = await ChatFacade.get().getSecretChat(chatId + SECRET_CHAT_ID_OFFSET);
      if (this.destroyed) return;
      const d = Dialogs.getInstance().getSelected();
      if (d === undefined || d.id !== chatId) return;
      const ttl = res['ttl'] as number;
      this.secretTtlSeconds = (typeof ttl === 'number' && ttl > 0) ? ttl : 0;
      this.liveSubtitle = this.localSubtitle(); // TTL 回填后重算加密状态副标题
    } catch (e) {
      // getSecretChat 失败: 保持 0 (仅显「加密」, 缺档位提示可接受)
    }
  }

  /** 本地静音态 (会话通知设置; updateChatNotificationSettings 经 Dialogs notify 驱动) */
  private localMuted(): boolean {
    const d = Dialogs.getInstance().getSelected();
    return d !== undefined && d.isMuted;
  }

  /** 静音"永久"值 (秒; TDLib mute_for 上限语义, 与 NotificationsPanel.MUTE_FOREVER 同值) */
  private static readonly MUTE_FOREVER: number = 2147483647;

  /** 剩余时长 tiny 文案 (R23 FIX-30-3b; 对齐 PC FormatMuteForTiny: 分/小时/天; <=60s 按 1 分起算) */
  private muteTinyText(sec: number): string {
    if (sec >= 86400) return rs('mute_tiny_days', '%1$d天', Math.floor(sec / 86400));
    if (sec >= 3600) return rs('mute_tiny_hours', '%1$d小时', Math.floor(sec / 3600));
    return rs('mute_tiny_min', '%1$d分', Math.max(Math.floor(sec / 60), 1));
  }

  /** 「取消静音」菜单文案 (R23 FIX-30-3b: 有限期静音 → 带剩余时长「取消静音 (3h 剩余)」,
   *  同 PC lng_context_unmute + FormatMuteForTiny; 永久静音/数据缺失 → 纯「取消静音」;
   *  时长取服务端 mute_for 快照 (updateChatNotificationSettings 事件回流, 菜单弹出时即读) */
  private unmuteText(): string {
    const d = Dialogs.getInstance().getSelected();
    if (!d) return rs('unmute', '取消静音');
    const mf: number = d.muteFor ?? 0; // 历史/占位对象缺字段兜底
    if (mf <= 0 || mf >= TGChatHeader.MUTE_FOREVER) {
      return rs('unmute', '取消静音');
    }
    return rs('unmute_remain', '取消静音 (%1$s 剩余)', this.muteTinyText(mf));
  }

  /** 本地未读态 (未读计数>0 或标为未读; toggleChatUnread 回流 markAsUnread 经 Dialogs notify 驱动) */
  private localUnread(): boolean {
    const d = Dialogs.getInstance().getSelected();
    return d !== undefined && (d.unreadCount > 0 || d.markAsUnread);
  }

  /** 当前会话群通话进行中判定 (R15-37g: 同源 chat.video_chat 缓存 —
   *  GroupCallController.getChatVideoChat (updateChatVideoChat 维护), 无 RPC;
   *  group_call_id>0 = 已建通话 (进行中/定时), has_participants 兜底活跃态。
   *  本 fork videoChat 仅含 group_call_id/has_participants/default_participant_id
   *  三字段 (td_api.h), 无 start_date/is_active, 故定时通话无法与进行中区分) */
  private voiceChatActiveNow(): boolean {
    const d = Dialogs.getInstance().getSelected();
    if (d === undefined) return false;
    const vc = GroupCallController.getInstance().getChatVideoChat(d.id);
    return vc !== undefined && (((vc['group_call_id'] as number) ?? 0) > 0 ||
      ((vc['has_participants'] as boolean) ?? false));
  }

  /** 会话公开链接 (优先 t.me/username; 私聊无用户名 → tg:// 深链; 空=无可用链接, 隐藏菜单项) */
  private chatLink(): string {
    const d = Dialogs.getInstance().getSelected();
    if (!d) return '';
    if (d.__tdUser) {
      const un = d.__tdUser.username;
      return un.length > 0 ? 'https://t.me/' + un : 'tg://user?id=' + d.__tdUser.id;
    }
    if (d.__tdChat) {
      const un = d.__tdChat.username;
      return un.length > 0 ? 'https://t.me/' + un : d.__tdChat.inviteLink;
    }
    return '';
  }

  /** 顶栏头像按钮: 头像名 (当前选中会话标题, 无则空) */
  private avatarName(): string {
    const d = Dialogs.getInstance().getSelected();
    return d ? d.title : '';
  }

  /** 顶栏头像按钮: 确定性底色种子 (会话 id) */
  private avatarSeed(): number {
    const d = Dialogs.getInstance().getSelected();
    return d ? d.id : 0;
  }

  /** 复制文本到剪贴板 (pasteboard, 同 UserProfilePanel.copyText 写法) */
  private async copyText(text: string, toastKey: string, toastFallback: string): Promise<void> {
    if (text.length === 0) return;
    // pasteboard (官方语义): createData(mime, content) 构造剪贴板数据 (MIMETYPE_TEXT_PLAIN=纯文本);
    // getSystemPasteboard() 取系统剪贴板单例, setData 异步跨进程写入 — 失败 reject,
    // 由下方 catch toast 兜底
    try {
      const data = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, text);
      await pasteboard.getSystemPasteboard().setData(data);
      this.getUIContext().getPromptAction().showToast({ message: rs(toastKey, toastFallback) });
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: rs('copy_failed', '复制失败') });
    }
  }

  /** 复制标题 (当前选中会话标题) */
  private copyTitle(): void {
    this.copyText(this.title, 'title_copied', '标题已复制');
  }

  /** 复制会话链接 (t.me/username 或 tg 深链) */
  private copyLink(): void {
    this.copyText(this.chatLink(), 'link_copied', '链接已复制');
  }

  /** 顶栏 ⋯ 更多菜单 (tdesktop: 搜索/静音时长/置顶/清空/删除; 静音项按 muted 动态渲染) */
  @Builder
  MoreMenu() {
    Menu() {
      MenuItem({ content: rs('search_messages', '搜索消息') })
        .onClick(() => { this.onMenuSearch(); })
      // V4 契约 2.5 目标③: 聊天顶栏 ⋯ → 下载管理 (同一 DownloadsPanel — 设置深链
      // 'downloads', MainWindow.settingsOpenCb 消费 TGEvent.OpenSettings)
      MenuItem({ content: rs('downloads', '下载管理') })
        .onClick(() => {
          NotificationCenter.getInstance().post(TGEvent.OpenSettings, { 'page': 'downloads' } as Record<string, Object>);
        })
      // 已静音才显示"取消静音" (未静音只显时长档; 已静音点时长档 = 覆盖原静音配置)
      // R23 FIX-30-3b: 有限期静音显示剩余时长 (PC lng_context_unmute + FormatMuteForTiny)
      if (this.muted) {
        MenuItem({ content: this.unmuteText() })
          .onClick(() => { this.onMenuMute(0); })
      }
      // R26 C11: 静音时长统一走 R24-30-1b 共用菜单 (TGDialogMenu.showDialogMuteMenu):
      // 最近使用 (mutePeriods 记忆) + 四档预设 (1h/8h/2天/永久) + 自定义 (1-720h),
      // 与会话右键/通知设置两处菜单同一实现同一记忆, 顶栏不再自持预设档 (原四档 MenuItem 撤下,
      // 时长档位由 dialogs 域常量 3600/28800/172800/2147483647 唯一真源)
      MenuItem({ content: rs('mute_duration_title', '静音时长') })
        .onClick(() => {
          const d = Dialogs.getInstance().getSelected();
          if (d !== undefined && d !== null) {
            showDialogMuteMenu(this.getUIContext(), d.id);
          }
        })
      // 标为已读/标为未读 (tdesktop: Mark as read/unread; 文案随当前未读态动态切换)
      MenuItem({ content: this.unread ? rs('mark_read', '标为已读') : rs('mark_unread', '标为未读') })
        .onClick(() => { this.onMenuUnread(); })
      MenuItem({ content: rs('pin_chat', '置顶会话') })
        .onClick(() => { this.onMenuPin(); })
      MenuItem({ content: rs('clear_history', '清空历史') })
        .onClick(() => { this.onMenuClear(); })
      MenuItem({ content: rs('delete_chat_menu', '删除会话') })
        .onClick(() => { this.onMenuDelete(); })
    }
  }

  /** 标题区右键菜单 (tdesktop 同款: 复制标题/复制链接/查看信息; 无公开链接隐藏复制链接项) */
  @Builder
  TitleMenu() {
    Menu() {
      MenuItem({ content: rs('menu_copy_title', '复制标题') })
        .onClick(() => { this.copyTitle(); })
      // 私有群/频道无公开链接 (inviteLink 未封装) 时不显示复制链接项
      if (this.chatLink().length > 0) {
        MenuItem({ content: rs('copy_link', '复制链接') })
          .onClick(() => { this.copyLink(); })
      }
      MenuItem({ content: rs('view_info', '查看信息') })
        .onClick(() => { this.onTitleClick(); })
    }
  }

  /** 通话入口右键菜单 (R27 L11d, tdesktop 同款 — 通话按钮左键直呼语音, 右键弹菜单:
   *  菜单含「语音通话」「视频通话」两项; 视频通话 = 调用方 startCall(isVideo:true),
   *  媒体链路 (相机采集/视频轨/硬件编解码) 已就绪, 详见 CallController/WebRTCMediaSession) */
  @Builder
  CallMenu() {
    Menu() {
      MenuItem({ content: rs('voice_call', '语音通话') })
        .onClick(() => { this.onCall(); })
      MenuItem({ content: rs('video_call', '视频通话') })
        .onClick(() => { this.onCallVideo(); })
    }
  }

  /** 无选中会话右键占位: 空 builder 不渲染任何菜单内容 (等价于不弹菜单, 同 MessageRow) */
  @Builder
  emptyMenu() {
  }

  build() {
    Column() {
      Row() {
      // 1栏模式: 返回按钮 (PCIconButton 统一 hover 圆底 + 按压反馈, 与同排搜索/通话按钮一致;
      // v3 契约 §2.1: 顶栏 ← / 左缘右滑 / 系统返回 三条入口同一函数 — 动作直调
      // BackDispatcher.handle('inapp') (inapp 跳过层 0 主动关层 — 顶栏 ← 不触发框架
      // Sheet/Cover 收起, 由 Dispatcher 按 L3-L10 逐层裁决); 本按钮只在
      // backVisible (viewMode==='chat') 时渲染)
      if (this.backVisible) {
        PCIconButton({
          icon: '←',
          tip: rs('back_tip', '返回'),
          action: () => {
            BackDispatcher.handle('inapp');
          }
        })
      }
      // L2: 顶栏头像按钮 (2/3/4栏显示, 1栏由返回键替代; 点击与标题同动作 — 开详情列,
      // 分流见 MainWindow.onTitleClick: 2栏宽度足够展开详情列/否则覆盖层, 3-4栏收起态重新展开)
      // 注: 会话头像用 PCAvatar (@ComponentV2 @ReusableV2) 承载 (参数契约 dialogId/title/avatarSize)
      if (this.avatarVisible) {
        PCAvatar({
          dialogId: this.avatarSeed(),
          title: this.avatarName(),
          avatarSize: 32
        })
          .onClick(() => {
            this.onTitleClick();
          })
          .margin({ right: 10 })
      }
      Column() {
        Row() {
          // F32: 密聊头部锁图标 (chatType === ChatType.Secret; 锁在标题前, 与列表锁标识
          // TGDialogRow.ets:274-278 同款样式 — SYM_LOCK 11vp + 提示色, tdesktop/Android
          // 密聊窗口头部语义)
          if (this.secretChat) {
            SymbolGlyph(SYM_LOCK)
              .fontSize(11)
              .fontColor([$r('app.color.pc_text_hint')])
              .margin({ right: 4 })
          }
          Text(this.title.length > 0 ? this.title : ($r('app.string.select_chat') as Resource))
            .fontSize(15)
            .fontWeight(FontWeight.Medium)
            .fontColor(this.title.length > 0 ? $r('app.color.pc_text') : $r('app.color.pc_text_hint'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .layoutWeight(1)
        }
        Text(this.liveSubtitle)
          .fontSize(11)
          .fontColor(this.liveTyping ? $r('app.color.pc_accent') : $r('app.color.pc_text_hint'))
          // 副标题可回退为长消息预览 (localSubtitle lastMessage), 单行截断防换行撑高
          // 标题区, 超出固定 48vp 顶栏 (与上方标题 Text 同款约束)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .margin({ top: 1 })
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)
      // 标题点击开详情 (全列数可点; 分流见 MainWindow.onTitleClick: 1栏→覆盖层, 2+栏→详情列/覆盖层)
      .onClick(() => {
        if (this.titleClickable) {
          this.onTitleClick();
        }
      })
      // PC 标题区右键菜单 (复制标题/复制链接/查看信息; 无选中会话用空 builder 不弹菜单;
      // R56: 双绑 RightClick + LongPress — 触屏长按出同款菜单 (契约 §2.2 / §3 根因 #8))
      .bindContextMenu(this.title.length > 0 ? this.TitleMenu : this.emptyMenu, ResponseType.RightClick)
      .bindContextMenu(this.title.length > 0 ? this.TitleMenu : this.emptyMenu, ResponseType.LongPress)

      // 会话内搜索 (无选中会话时隐藏, 与 showMore 显隐策略对齐, 避免死按钮)
      if (this.title.length > 0) {
        PCIconButton({
          icon: SYM_SEARCH,
          tip: rs('search_tip', '搜索'),
          action: () => {
            this.onSearch();
          }
        })
      }
      // 通话入口 (R27 L11d: 左键直呼语音 — tdesktop 语义; 右键菜单「语音通话」「视频通话」
      // 两项, 视频 = 调用方 startCall(isVideo:true); 样式与搜索按钮一致, 显隐由 showCall 控制)
      if (this.showCall) {
        PCIconButton({
          icon: SYM_PHONE,
          tip: rs('call_tip', '通话'),
          action: () => {
            this.onCall();
          }
        })
          // 右键弹通话菜单 (同标题区右键菜单模式; 左键 onClick 直呼语音不受影响;
          // R56: 双绑 RightClick + LongPress — 触屏长按出同款菜单 (契约 §2.2 / §3 根因 #8))
          .bindContextMenu(this.CallMenu, ResponseType.RightClick)
          .bindContextMenu(this.CallMenu, ResponseType.LongPress)
      }
      // 语音聊天 (R15-37g: 群/频道通话入口 — 进行中/定时全员可见 (点击加入), 无活动时
      // 仅可管理组织者可见 (点击发起"开始语音聊天"); 显隐由 showVoiceChat (调用方
      // HeaderVoiceChatGate) 判定, tip 按 voiceChatActive 动态区分 (chat.video_chat 缓存))
      if (this.showVoiceChat) {
        PCIconButton({
          icon: SYM_MIC,
          tip: this.voiceChatActive ? rs('voice_chat_join', '语音聊天') : rs('voice_chat_start', '开始语音聊天'),
          action: () => {
            this.onOpenVoiceChat();
          }
        })
      }
      // 收藏夹会话: 子区列表入口 (FIX-24b; 显隐由 MainWindow 按 me 同 id 判定, 同 HeaderCallGate)
      if (this.showSavedTopics) {
        PCIconButton({
          icon: SYM_BOOKMARK,
          tip: rs('saved_topics_tip', '子区'),
          action: () => {
            this.onOpenSavedTopics();
          }
        })
      }
      // 更多菜单 (tdesktop 聊天顶栏 ⋯: 搜索/静音时长/置顶/清空/删除)
      if (this.showMore) {
        Row() {
          SymbolGlyph(SYM_MORE)
            .fontSize(20)
            .fontColor([this.moreHover ? $r('app.color.pc_accent') : $r('app.color.pc_text_secondary')])
        }
        .width(36)
        .height(36)
        .justifyContent(FlexAlign.Center)
        .borderRadius(18)
        .backgroundColor(this.moreHover ? $r('app.color.pc_hover') : Color.Transparent)
        .onHover((h: boolean) => { this.moreHover = h; })
        .animation({ duration: 120, curve: Curve.EaseOut })
        .bindMenu(this.MoreMenu)
        .accessibilityText(rs('a11y_more', '更多'))
      }
      // 详情列收起/展开 (3栏时; 按钮用宽度条件, 收起后仍可展开)
      if (this.infoCollapseVisible) {
        Text(this.infoVisible ? '›' : '‹')
          .fontSize(20)
          .fontColor(this.collapseHover ? $r('app.color.pc_accent') : $r('app.color.pc_text_secondary'))
          .width(36)
          .height(36)
          .textAlign(TextAlign.Center)
          .borderRadius(18)
          .backgroundColor(this.collapseHover ? $r('app.color.pc_hover') : Color.Transparent)
          .onHover((h: boolean) => { this.collapseHover = h; })
          .animation({ duration: 120, curve: Curve.EaseOut })
          .onClick(() => {
            this.onInfoCollapse();
          })
          .accessibilityText(rs('a11y_toggle_info', '切换详情栏'))
      }
      // 扩展列收起/展开 (4栏时; 修复: 手动收起后无入口恢复, 重启才能找回)
      if (this.extCollapseVisible) {
        Text(this.rightVisible ? '▸▸' : '◂◂')
          .fontSize(15)
          .fontColor(this.extHover ? $r('app.color.pc_accent') : $r('app.color.pc_text_secondary'))
          .width(36)
          .height(36)
          .textAlign(TextAlign.Center)
          .borderRadius(18)
          .backgroundColor(this.extHover ? $r('app.color.pc_hover') : Color.Transparent)
          .onHover((h: boolean) => { this.extHover = h; })
          .animation({ duration: 120, curve: Curve.EaseOut })
          .onClick(() => {
            this.onExtCollapse();
          })
          .accessibilityText(rs('a11y_toggle_ext', '切换扩展栏'))
      }
    }
    .width('100%')
    .height(48)
    .padding({ left: 16, right: 8 })
    .alignItems(VerticalAlign.Center)
    }
    .width('100%')
    .height(48 + this.statusBarTop)
    .justifyContent(FlexAlign.End)
    // 毛玻璃顶栏 (TG iOS 风; 半透明底 + COMPONENT_THIN 材质)
    .backgroundColor($r('app.color.pc_header_glass'))
    .backgroundBlurStyle(BlurStyle.COMPONENT_THIN)
    // 沉浸式: 外层容器扩展安全区, 毛玻璃覆盖状态栏; 内容 (内层 Row) 贴底不被压缩
    .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP])
    .border({ width: { bottom: 1 }, color: $r('app.color.pc_divider') })
  }
}

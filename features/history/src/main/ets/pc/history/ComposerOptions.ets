/**
 * Composer 输入栏选项域纯逻辑 (从 Composer.ets 抽出, S11)
 *
 * 职责: 与 UI 解耦的选项逻辑 — ① TTL 自动删除档位表与选择状态机 (档位列表/当前值判定/
 * 选择置位/失败回滚), ② SendAs 发送者刷新与选择, ③ 慢速模式倒计时 (每秒递减/剩余秒文案),
 * ④ 一次性开关 (静音/防链接预览) 复位与翻转。投票创建参数构造 (poll 选项数组校验/quiz
 * 参数) 已随全流程在 TGPollComposer (ui/panels), Composer.ets 仅持面板显隐, 无迁移内容。
 * 选项 @State 读写与轻提示经 ComposerOptionsCb 回调注入 (Composer 持有 @State),
 * Dialogs/TDLibService 调用仍在本类 (ComposerDraftManager 同款回调注入模式,
 * ComposerDraftManager.ets:7)。原实现逐字迁移 (仅把 this.* 接收者改为回调/字段),
 * 行为零变化 — G06 D42/D44 与 RS-5 修复语义不回退。
 */
import { ChatMessageSender, rs } from '@tgoh/core';
import { Dialogs } from '@tgoh/core';
import { TDLibService } from '@tgoh/core';

/** 慢速模式发送拦截判定结果 (倒计时中禁止发送; 提示由调用方执行) */
interface SlowModeBlock {
  blocked: boolean;
  waitText: string;
}

/**
 * TTL 档位 (聊天级自动删除, G06 D42/D44; 天粒度 关闭/1天/1周/1个月,
 * 非 tdesktop 秘密聊天消息级秒档 SendMenu)
 * 注: 普通会话 TDLib 仅支持聊天级自动删除 (setChatMessageAutoDeleteTime,
 * tl:13253 要求非秘密聊天须为 86400 整数倍) — 1s 级档位仅秘密聊天存在, 故不提供
 */
export interface TtlOption {
  label: string;
  /** 秒数 (0=关闭/未选) */
  seconds: number;
  /** 资源 key (label 为中文 fallback; 渲染经 Composer.rs 解析) */
  key: string;
}

/** Composer 侧回调集 (选项域 @State 读写与轻提示经此注入, 防跨组件状态持有) */
export interface ComposerOptionsCb {
  /** 当前 TTL 秒数读取 (档位勾选判定) */
  getTtlSeconds: () => number;
  /** TTL 秒数写入 (选择置位/失败回滚) */
  setTtlSeconds: (seconds: number) => void;
  /** TTL 归属会话守卫写入 (异步失败回滚时防误伤新会话状态) */
  setTtlChatId: (chatId: number) => void;
  /** TTL 归属会话守卫读取 */
  getTtlChatId: () => number;
  /** TTL 选择框展开态写入 (选择后收起) */
  setTtlMenuVisible: (visible: boolean) => void;
  /** 当前发送者 id 写入 (会话刷新/选择置位) */
  setSendAsCurrent: (id: number) => void;
  /** 可用发送者列表写入 (会话刷新) */
  setSendAsSenders: (senders: ChatMessageSender[]) => void;
  /** SendAs 面板展开态写入 (选择后收起) */
  setSendAsVisible: (visible: boolean) => void;
  /** 慢速倒计时读取 (tick 递减/拦截判定) */
  getSlowModeCountdown: () => number;
  /** 慢速倒计时写入 (置位/递减/归零) */
  setSlowModeCountdown: (countdown: number) => void;
  /** 静音开关读取 (翻转判定) */
  getSilentSend: () => boolean;
  /** 静音开关写入 (翻转/一次性复位) */
  setSilentSend: (on: boolean) => void;
  /** 链接预览开关读取 (翻转判定) */
  getDisableLinkPreview: () => boolean;
  /** 链接预览开关写入 (翻转/一次性复位) */
  setDisableLinkPreview: (on: boolean) => void;
  /** 轻提示 (RPC 成败反馈/开关翻转反馈) */
  showToast: (message: string) => void;
  /** i18n 取文案回调 (宿主 Composer.rs 注入; 资源缺失回退中文字面量) */
  rs: (key: string, fallback: string, ...args: Array<string | number>) => string;
}

/** 选项域实现 (无 UI 无状态; 回调由 Composer 注入) */
export class ComposerOptions {

  /** TTL 自动删除档位表 (聊天级, 天粒度; 0=关闭)。
   *  key 字段为资源 key, 渲染经 rs(opt.key, opt.label) 取词 (Composer.ets:3324) —
   *  check_dead_keys 对 duration_* 判存疑属预期 (变量取词不可静态枚举), 不得删除。 */
  static readonly TTL_OPTIONS: TtlOption[] = [
    { label: '关闭', key: 'close', seconds: 0 },
    { label: '1 天', key: 'duration_1d', seconds: 86400 },
    { label: '1 周', key: 'duration_1w', seconds: 604800 },
    { label: '1 个月', key: 'duration_1m', seconds: 2592000 },
  ];

  /** 录音消息 (语音/视频) 逐条自毁档位表 (秒级; 0=关闭)。
   *  与聊天级 TTL_OPTIONS 的差异: messageSelfDestructTypeTimer.self_destruct_time 仅私聊
   *  (td_api.tl:5785/6040 "private chats only"), 无聊天级自动删除 (setChatMessageAutoDeleteTime,
   *  tl:13253) 的 86400 整数倍约束 — 但 TDLib 端硬上限 60s (MessageSelfDestructType.cpp:47-50
   *  MAX_PRIVATE_MESSAGE_TTL=60, 超出返回 400 "Invalid message content self-destruct time"),
   *  FIX-W5 核验移除原 1h 档 (3600>60 必 400, 选之发送必失败); 档位 1s/5s/60s 封顶;
   *  经 History.sendVoicePath/sendVideoNotePath 第 N 参 (selfDestructSecs) 逐条注入, 仅私聊生效。
   *  key 字段为资源 key, 渲染经 rs(opt.key, opt.label) 取词 (Composer.ets:3381) —
   *  check_dead_keys 对 record_ttl_* 判存疑属预期 (变量取词不可静态枚举), 不得删除。 */
  static readonly RECORD_TTL_OPTIONS: TtlOption[] = [
    { label: '关闭', key: 'close', seconds: 0 },
    { label: '1 秒', key: 'record_ttl_1s', seconds: 1 },
    { label: '5 秒', key: 'record_ttl_5s', seconds: 5 },
    { label: '1 分钟', key: 'record_ttl_1m', seconds: 60 },
  ];
  private cb: ComposerOptionsCb;
  /** 慢速模式倒计时定时器 (每秒递减, 到0自停; 切会话/组件销毁经 resetSlowModeCountdown 清理) */
  private slowModeTimer: number = -1;

  constructor(cb: ComposerOptionsCb) {
    this.cb = cb;
  }

  // ==================== TTL 自动删除 (聊天级, G06 D42/D44) ====================

  /** 同步当前会话 TTL (读 TGChat.messageAutoDeleteTime; Dialogs 已处理
   *  updateChatMessageAutoDeleteTime 回流 (Dialogs.ets:1322), 服务端/他端改动后本处自动回显) */
  syncTtlState(): void {
    const dlg = Dialogs.getInstance().getSelected();
    this.cb.setTtlSeconds((dlg && dlg.__tdChat) ? dlg.__tdChat.messageAutoDeleteTime : 0);
    this.cb.setTtlChatId(dlg ? dlg.id : 0);
  }

  /** TTL 档位当前值判定 (UI 勾选标记/高亮) */
  isTtlSelected(seconds: number): boolean {
    return seconds === this.cb.getTtlSeconds();
  }

  /** 选择 TTL 档位 → setChatMessageAutoDeleteTime (聊天级, tl:13253, TDLibService:2997 已封装)。
   *  说明: 普通会话 TDLib 无逐条 self_destruct — sendMessage (tl:12060) 无该字段,
   *  messageSelfDestructType 仅存在于媒体 inputMessage (照片/视频/语音, 且仅私聊, tl:6024/6035/6046),
   *  故按 G06 Top1 走聊天级自动删除: 选择后本会话新消息均按档位自动删除; 未选/关闭 → 发送路径零改动 */
  async pickTtl(seconds: number): Promise<void> {
    this.cb.setTtlMenuVisible(false);
    const dlg = Dialogs.getInstance().getSelected();
    if (!dlg) return;
    const chatId: number = dlg.id;
    this.cb.setTtlSeconds(seconds);
    this.cb.setTtlChatId(chatId);
    try {
      await TDLibService.getInstance().setChatMessageAutoDeleteTime(chatId, seconds);
      this.cb.showToast(seconds === 0 ? rs('autodelete_off', '自动删除已关闭') : rs('autodelete_on', '新消息将自动删除'));
    } catch (e) {
      // 失败回滚 (会话已切换则交由 draftWatchCb → syncTtlState 同步, 不回滚新会话)
      if (this.cb.getTtlChatId() === chatId) {
        const d = Dialogs.getInstance().getSelected();
        this.cb.setTtlSeconds((d && d.__tdChat) ? d.__tdChat.messageAutoDeleteTime : 0);
      }
      this.cb.showToast(rs('setting_failed', '设置失败'));
    }
  }

  /** TTLBox 面板高度 (行数*40 + 上下 padding 8, 同 TGSendMenu 布局) */
  ttlBoxHeight(): number {
    return ComposerOptions.TTL_OPTIONS.length * 40 + 8;
  }

  // ==================== SendAs 以其他身份发送 (超级群/频道多管理员) ====================

  /** 刷新 SendAs 状态 (懒加载可用发送者 + 同步当前 id) */
  refreshSendAs(): void {
    const dlg = Dialogs.getInstance().getSelected();
    this.cb.setSendAsCurrent(dlg ? dlg.messageSenderId : 0);
    this.cb.setSendAsSenders(dlg ? dlg.availableSenders : []);
    // 会话 id 判空须用 !== 0: 群组/频道 chat_id 恒为负 (私聊/基础群为正), 用 > 0 会漏掉
    // 超级群/频道, 导致其 SendAs 发送者列表永不加载
    if (dlg && dlg.id !== 0) {
      Dialogs.getInstance().loadAvailableSenders(dlg.id);
    }
  }

  /** 选择发送者 (setChatMessageSender 会话级持久化 → 即时回显) */
  async pickSendAs(s: ChatMessageSender): Promise<void> {
    if (s.needsPremium) {
      this.cb.showToast(rs('premium_required', '需要 Telegram Premium'));
      return;
    }
    const dlg = Dialogs.getInstance().getSelected();
    if (!dlg) return;
    try {
      await TDLibService.getInstance().setChatMessageSender(dlg.id, s.senderId);
      dlg.messageSenderId = s.senderId;
      this.cb.setSendAsCurrent(s.senderId);
      this.cb.setSendAsVisible(false);
    } catch (e) {
      this.cb.showToast(rs('toggle_failed', '切换失败'));
    }
  }

  // ==================== 慢速模式 (倒计时, 0=可发送) ====================

  /** 发送后开始慢速倒计时 (doSend: 群慢速延时置位后启动每秒递减) */
  beginSlowModeCountdown(delay: number): void {
    this.cb.setSlowModeCountdown(delay);
    this.startSlowModeCountdown();
  }

  /** 重置慢速倒计时 (切会话/组件销毁: 停定时器 + 归零) */
  resetSlowModeCountdown(): void {
    this.stopSlowModeTimer();
    this.cb.setSlowModeCountdown(0);
  }

  /** 慢速模式发送拦截判定 (倒计时中禁止发送; 返回是否拦截与等待文案, 提示由调用方执行) */
  slowModeBlockedState(): SlowModeBlock {
    const remaining: number = this.cb.getSlowModeCountdown();
    if (remaining <= 0) {
      return { blocked: false, waitText: '' };
    }
    return { blocked: true, waitText: rs('slow_mode_wait', '慢速模式: 请等待') + ' ' + remaining + ' ' + rs('unit_sec', '秒') };
  }

  /** 慢速模式剩余秒文案 (0=可发送 → 空串; 倒计时中 'Ns', 🐢 占位同文案) */
  slowModeLabel(remaining: number): string {
    return remaining > 0 ? String(remaining) + 's' : '';
  }

  /** 发送按钮文案 (慢速倒计时中显示剩余秒, 否则 编辑=保存/普通=发送) */
  sendButtonLabel(countdown: number, editing: boolean): string {
    if (countdown > 0) return String(countdown) + 's';
    return editing ? rs('contact_save', '保存') : rs('send', '发送');
  }

  /** 慢速模式倒计时 (每秒递减, 到0停止) */
  private startSlowModeCountdown(): void {
    if (this.slowModeTimer >= 0) {
      clearInterval(this.slowModeTimer);
    }
    this.slowModeTimer = setInterval(() => {
      const remaining: number = this.cb.getSlowModeCountdown();
      const next: number = remaining > 0 ? remaining - 1 : 0;
      this.cb.setSlowModeCountdown(next);
      if (next <= 0) {
        clearInterval(this.slowModeTimer);
        this.slowModeTimer = -1;
      }
    }, 1000) as number;
  }

  /** 停止慢速倒计时定时器 (幂等) */
  private stopSlowModeTimer(): void {
    if (this.slowModeTimer >= 0) {
      clearInterval(this.slowModeTimer);
      this.slowModeTimer = -1;
    }
  }

  // ==================== 一次性开关 (静音/防链接预览, tdesktop 语义) ====================

  /** 复位一次性开关 (发送/定时/内联发送后复位, 防残留到下次普通发送) */
  resetOneShotToggles(): void {
    this.cb.setSilentSend(false);
    this.cb.setDisableLinkPreview(false);
  }

  /** 静音开关翻转 + 反馈文案 (无声发送: 开启后发送一次即复位) */
  toggleSilent(): void {
    const on: boolean = !this.cb.getSilentSend();
    this.cb.setSilentSend(on);
    this.cb.showToast(on ? rs('silent_on', '无声发送已开启') : rs('silent_off', '无声发送已关闭'));
  }

  /** 链接预览开关翻转 + 反馈文案 (禁用链接预览: 同样一次性) */
  toggleLinkPreview(): void {
    const on: boolean = !this.cb.getDisableLinkPreview();
    this.cb.setDisableLinkPreview(on);
    this.cb.showToast(on ? rs('linkpreview_off', '链接预览已禁用') : rs('linkpreview_on', '链接预览已开启'));
  }
}

/**
 * Composer 发送链纯逻辑 (从 Composer.ets 抽出)
 *
 * 来源行区间: Composer.ets:2571-2634 (doSend 文本主链) / :3698-3767 (onEditorKey 按键判定); R64-2b
 *
 * 职责: 文本发送主链 (写权限/慢速模式/超长拦截 → 编辑态/链接预览/定时提醒透传 → typing 收尾/
 * 输入历史/输入清空/一次性开关复位/慢速倒计时/草稿作废) 与 TextArea onEditorKey 按键判定
 * (Ctrl/Shift 修饰键跟踪、↑↓ 输入历史导航、Enter 发送族 (Enter/Ctrl+Enter/Shift+Enter/
 * Ctrl+Shift+Enter)、Esc 面板优先关闭与回复/编辑取消)。
 * 无 UI 无状态, 供 Composer 调用。原实现逐字迁移 (仅把 this.* 状态读取改为回调注入,
 * AppConfig/History/Dialogs 单例直调), 行为零变化。发送守卫/一次性开关/草稿作废等
 * @Local 读写与 UI 提示经 ComposerSendFlowCbs 回调注入 (Composer 持有状态与 UIContext)。
 * 键码常量 (KEY_ENTER/KEY_ESC/KEY_ARROW_*) 随判定逻辑迁入本类。
 */
import { AppConfig } from '@tgoh/core';
import { History, Dialogs } from '@tgoh/core';

/** 慢速模式发送拦截判定结果 (倒计时中禁止发送; 提示文案由选项域给出, 与 ComposerOptions.SlowModeBlock 同形) */
export interface SlowModeBlockState {
  blocked: boolean;
  waitText: string;
}

/** Composer 侧回调集 (状态读写/UI 提示经此注入, 防跨组件状态持有; ComposerAttachCb 同款惯例) */
export interface ComposerSendFlowCbs {
  /** 输入框文本读取 (发送判定源) */
  getText: () => string;
  /** 输入框文本写入 (发送后清空; 仅非编辑模式) */
  setText: (text: string) => void;
  /** 超长消息标记写入 (4096 字符 → 『发送为文件』提示行) */
  setOverLength: (over: boolean) => void;
  /** 发送前统一复位联想/内联面板与防抖定时器 (防幽灵面板重弹旧数据) */
  resetSuggestPanels: () => void;
  /** 内联结果面板收起 */
  closeInlinePanel: () => void;
  /** 写权限受限读取 (发送拦截判定) */
  isWriteRestricted: () => boolean;
  /** 轻提示 (UIContext.getPromptAction 由宿主注入) */
  showToast: (message: string) => void;
  /** i18n 取文案回调 (宿主 Composer.rs 注入; 资源缺失回退中文字面量) */
  rs: (key: string, fallback: string, ...args: Array<string | number>) => string;
  /** 慢速模式发送拦截判定 (倒计时中禁止发送; 选项域 slowModeBlockedState) */
  slowModeBlockedState: () => SlowModeBlockState;
  /** 编辑模式判定 (composeState.mode === 2) */
  isEditing: () => boolean;
  /** 编辑保存待确认标志写入 (编辑模式发送前置位, 等 History 编辑成功回流后清空输入框) */
  setEditSavePending: (pending: boolean) => void;
  /** 发送 → 结束 typing (显式取消防"正在输入"残留) */
  cancelChatAction: () => void;
  /** 消息发送回调 (宿主 @Param sendText: text/silent/disableLinkPreview/linkPreviewUrl/remindAt) */
  sendTextCb: (text: string, silent: boolean, disableLinkPreview: boolean, linkPreviewUrl: string, remindAt: number) => void;
  /** 无声发送开关读取 (默认 silent 值) */
  getSilentSend: () => boolean;
  /** 生效的链接预览禁用判定 (已移除预览 → true, 本条消息不带预览) */
  effectiveDisableLinkPreview: () => boolean;
  /** 预览 URL 是否手动选中 (发送透传前提, tdesktop WebPageDraft.manual 语义) */
  getLinkPreviewManual: () => boolean;
  /** 当前预览 URL 读取 */
  getLinkPreviewUrl: () => string;
  /** 待发送定时提醒时间读取 (unix 秒; 0=即时发送) */
  getPendingRemindAt: () => number;
  /** 待发送定时提醒时间复位 (一次性语义, 发送后置 0) */
  setPendingRemindAt: (remindAt: number) => void;
  /** 发送后清空预览状态 (卡片不再需要, 令牌作废防在途响应回填) */
  clearLinkPreview: () => void;
  /** 一次性开关复位 (无声/链接预览, tdesktop 语义) */
  resetOneShotToggles: () => void;
  /** 已发送文本入输入历史 (↑ 回溯源; 仅非编辑模式) */
  pushSentHistory: (text: string) => void;
  /** 当前群慢速模式延时读取 (秒) */
  getSlowModeDelay: () => number;
  /** 慢速模式倒计时启动 (发送后) */
  beginSlowModeCountdown: (delay: number) => void;
  /** 发送后清除会话草稿 (pendingDraft 快照作废, 防防抖定时器把旧草稿写回) */
  invalidateDraftPending: () => void;
  /** 直清云端草稿 (刷新落盘标记, 防旧回执闪回已发送文本) */
  clearCloudDraft: (chatId: number) => void;
  /** Enter 修饰键跟踪集 (Ctrl+Enter 反向发送; 引用注入, 类内仅增删) */
  keyMods: Set<number>;
  /** Shift 修饰键跟踪集 (Shift+Enter 恒换行; 与 keyMods 分离, 避免进入 Ctrl 的发送判定) */
  shiftMods: Set<number>;
  /** 任一媒体面板展开 (emoji/贴纸/GIF; ↑↓ 按键放行判定) */
  isAnyMediaPanelOpen: () => boolean;
  /** 关闭全部媒体面板 (Esc 优先关闭) */
  closeMediaPanels: () => void;
  /** 空输入框 ↑ 回溯输入历史 (消费返回 true) */
  historyBack: () => boolean;
  /** 回溯中 ↓ 前进 (消费返回 true) */
  historyForward: () => boolean;
  /** 回复/编辑态模式读取 (0=无回复/编辑) */
  getComposeMode: () => number;
}

/** 发送链实现 (无 UI 无状态; 回调由 Composer 注入) */
export class ComposerSendFlow {

  /** Enter 键码 (B10 修复: 官方键码表 2054=KEYCODE_ENTER; 原 2052=KEYCODE_EXPLORER 错误,
   *  导致 Enter 发送/Ctrl+Enter/Shift+Enter 整套键盘发送链路失效, 见 B10 报告) */
  private static readonly KEY_ENTER: number = 2054;
  /** Esc 取消回复/编辑 (KEYCODE_ESCAPE=2070) */
  private static readonly KEY_ESC: number = 2070;
  /** ↑/↓ 输入历史导航 (03-5: 空输入框 ↑ 回溯已发送文本; KEYCODE_DPAD_UP=2012, KEYCODE_DPAD_DOWN=2013) */
  private static readonly KEY_ARROW_UP: number = 2012;
  private static readonly KEY_ARROW_DOWN: number = 2013;

  private cb: ComposerSendFlowCbs;

  constructor(cb: ComposerSendFlowCbs) {
    this.cb = cb;
  }

  /** R29-45-3: silentOverride 可选 — Ctrl+Shift+Enter 静默发送 (tdesktop 命令 SendSilentMessage,
   *  无默认键位按通用惯例绑定; 仅本次发送静默, 不改变 silentSend 开关, 一次性开关照常复位) */
  doSend(silentOverride?: boolean): void {
    // 发送前统一复位联想/内联面板与防抖定时器 (防发送后 200-500ms 过期定时器触发 → 幽灵面板重弹旧数据)
    this.cb.resetSuggestPanels();
    this.cb.closeInlinePanel();
    const t = this.cb.getText().trim();
    if (t.length === 0) return;
    // 写权限受限时拦截发送
    if (this.cb.isWriteRestricted()) {
      this.cb.showToast(this.cb.rs('no_send_permission', '您暂无发送权限'));
      return;
    }
    // 慢速模式倒计时中不能发送
    const sm = this.cb.slowModeBlockedState();
    if (sm.blocked) {
      this.cb.showToast(sm.waitText);
      return;
    }
    // 超长文本不能以文本消息发送 (服务器拒绝), 引导使用『发送为文件』
    if (this.cb.getText().length > 4096) {
      this.cb.setOverLength(true);
      this.cb.showToast(this.cb.rs('composer_msg_too_long', '消息超过 4096 字符，可发送为文件'));
      return;
    }
    const editing = this.cb.isEditing();
    if (editing) {
      // 编辑模式: 不清空输入框 — 等 History 编辑成功回流 (cancelCompose → composeCb) 后清空;
      // 失败时 History 保留编辑态与输入内容, 修复"保存失败静默丢内容"
      this.cb.setEditSavePending(true);
    }
    // R9-17-1: effectiveDisableLinkPreview 须在 clearLinkPreview 之前计算 (后者会复位移除标记/URL,
    // 否则"已移除预览 → 本条消息不带预览"的联动失效)
    // 49-3: 发送 → 结束 typing (消息发出后服务端亦自动取消动作, 显式取消防"正在输入"残留)
    this.cb.cancelChatAction();
    this.cb.sendTextCb(t, silentOverride !== undefined ? silentOverride : this.cb.getSilentSend(),
      this.cb.effectiveDisableLinkPreview(),
      // R49 F27 (R48 A17 P2-1): 仅手动选中预览时透传 URL (自动检测首链 → 服务端默认行为一致,
      // 不传避免文本/URL 不一致 400 风险); 编辑模式走 editMessage 自有的显式 url 语义 (17-2)
      this.cb.getLinkPreviewManual() && this.cb.getLinkPreviewUrl().length > 0 ? this.cb.getLinkPreviewUrl() : '',
      // R55 FIX-07 (T1-4): 定时提醒时间透传 (0=即时发送; 编辑模式无提醒入口, 恒 0)
      this.cb.getPendingRemindAt());
    // R9-17-1: 发送后清空预览状态 (链接预览随消息由服务端生成, 卡片不再需要; 令牌作废防在途响应回填)
    this.cb.clearLinkPreview();
    // 无声发送/链接预览为一次性开关 (tdesktop 语义): 发送后复位防残留到下次发送
    this.cb.resetOneShotToggles();
    // R55 FIX-07: 提醒为一次性语义 — 发送后复位, 防残留到下次普通发送 (同无声/链接预览)
    this.cb.setPendingRemindAt(0);
    if (!editing) {
      // 03-5: 记录已发送文本入输入历史 (↑ 回溯源; 仅非编辑模式 — 编辑是修改非新发)
      this.cb.pushSentHistory(t);
      this.cb.setText('');
    }
    // 慢速模式 → 发送后开始倒计时
    if (this.cb.getSlowModeDelay() > 0) {
      this.cb.beginSlowModeCountdown(this.cb.getSlowModeDelay());
    }
    // 发送后清除会话草稿: pendingDraft 快照同步作废, 防 1s 防抖定时器把旧草稿写回 (pickStickerSuggest 同款)
    this.cb.invalidateDraftPending();
    const dlg = Dialogs.getInstance().getSelected();
    if (dlg) {
      // O-04: 直清路径统一走 clearCloudDraft (刷新落盘标记, 防旧回执闪回已发送文本)
      this.cb.clearCloudDraft(dlg.id);
    }
  }

  /** TextArea 按键判定 (原 TGComposePanel onEditorKey 内联闭包; 失焦清理修饰键由宿主 onBlur 负责)。
   *  返回 true 表示已消费, 未处理按键放行冒泡 */
  handleEditorKey(event: KeyEvent): boolean {
    // KeyEvent (官方语义): ArkUI 按键事件, keyCode=系统键码 (KEYCODE_* 表, 非 ASCII),
    // type 分 Down/Up 成对回调; 失焦后 Up 可能不送达 → 宿主 onBlur 清理修饰键 (Composer.ets:3808)
    if (event.type === KeyType.Down) {
      // 跟踪 Ctrl 修饰键 (KEYCODE_CTRL_LEFT=2072/RIGHT=2073)
      if (event.keyCode === 2072 || event.keyCode === 2073) {
        this.cb.keyMods.add(event.keyCode);
        return false;
      }
      // 跟踪 Shift 修饰键 (KEYCODE_SHIFT_LEFT=2047/RIGHT=2048)
      if (event.keyCode === 2047 || event.keyCode === 2048) {
        this.cb.shiftMods.add(event.keyCode);
        return false;
      }
      // 03-5: 空输入框 ↑ 回溯输入历史 (↓ 前进; 编辑态/输入框非空放行默认光标行为)。
      // 媒体面板打开时 ↑ 不消费 (面板优先, tdesktop 级联语义 — 面板关闭由 Esc/独立手势负责)
      if (event.keyCode === ComposerSendFlow.KEY_ARROW_UP) {
        if (!this.cb.isAnyMediaPanelOpen() && this.cb.historyBack()) return true;
        return false;
      }
      if (event.keyCode === ComposerSendFlow.KEY_ARROW_DOWN) {
        if (!this.cb.isAnyMediaPanelOpen() && this.cb.historyForward()) return true;
        return false;
      }
      if (event.keyCode === ComposerSendFlow.KEY_ENTER) {
        // Enter 发送 (聊天设置可关); 关闭时 Enter 换行、Ctrl+Enter 发送 (双模式)
        // enterToSend=true 时 Ctrl+Enter 反向 → 放行默认换行而非发送 (tdesktop 语义)
        // Shift+Enter 恒为换行 (tdesktop 语义): 即使 enterToSend=true 也放行默认行为
        // R29-45-3: Ctrl+Shift+Enter — 静默发送 (仅本次, 不落 silentSend 开关; 实现于输入框层,
        //  因为 TextInput 聚焦时 Enter 系按键被输入消费, 全局 ShortcutManager 收不到)
        const enterSend: boolean = AppConfig.getInstance().enterToSend;
        if (this.cb.shiftMods.size > 0) {
          if (this.cb.keyMods.size > 0) {
            this.doSend(true);
            return true;
          }
          return false;
        }
        if (enterSend) {
          if (this.cb.keyMods.size > 0) return false;
          this.doSend();
          return true;
        }
        if (this.cb.keyMods.size > 0) {
          this.doSend();
          return true;
        }
        return false;
      }
      // Esc 优先关闭 emoji/贴纸/GIF 面板, 再取消回复/编辑 (tdesktop 行为)
      if (event.keyCode === ComposerSendFlow.KEY_ESC) {
        if (this.cb.isAnyMediaPanelOpen()) {
          this.cb.closeMediaPanels();
          return true;
        }
        if (this.cb.getComposeMode() > 0) {
          // 取消编辑前复位保存待确认标志: 防"编辑失败 → Esc 取消"时 composeCb 误把输入框清空
          this.cb.setEditSavePending(false);
          History.getInstance().cancelCompose();
          return true;
        }
      }
    } else if (event.type === KeyType.Up) {
      this.cb.keyMods.delete(event.keyCode);
      this.cb.shiftMods.delete(event.keyCode);
    }
    return false;
  }
}

import { webview } from '@kit.ArkWeb';
import { deviceInfo } from '@kit.BasicServicesKit';
import { SYM_ARROW_UP_RIGHT, SYM_REFRESH, SYM_REPLY } from '@tgoh/uicomponents';
import { buildWebAppBridgeJs, WebAppNativeBridge, WEBAPP_PROXY_NAME, appendTgShareScoreHash } from './WebAppBridge';
import { TDLibService, rs } from '@tgoh/core';
import { ChatFacade } from '@tgoh/core';
import { AppConfig } from '@tgoh/core';
import { showConfirmDialog } from '@tgoh/uicomponents';
import { ShareGamePanel } from '../history/ShareGamePanel';
import { isBlockedWebAppUrl } from '../../util/UrlUtil';

/**
 * WebApp/Mini App 面板 — 注入 Telegram.WebApp JS Bridge
 *
 * 增强:
 *  - 通过 getWebAppUrl 获取带 tgWebAppData 的 URL (bot 可识别登录态)
 *  - 注入 window.Telegram.WebApp JS Bridge (注入脚本 buildWebAppBridgeJs 见 WebAppBridge.ets)
 *  - F13: WebAppNativeBridge 经 javaScriptProxy 常驻注册 (name = WEBAPP_PROXY_NAME, 即 window.TGOt),
 *    initData 由原生侧持有, 页面加载自动注入, 不依赖 onPageEnd 注入时序
 *  - F13: MainButton/BackButton 状态经 TGOt.onMainButton/onBackButton 同步 —
 *    底部按钮条 (mainBtnText/Visible/Active/Color/TextColor, 颜色缺省兜底 pc_accent)
 *    与顶栏独立返回按钮, 点击回投 __tgohEmit
 *  - F13: WebApp HapticFeedback 经 TGOt.triggerHaptic 回投 → Haptics 轻/中/重振动
 *  - E12 O1: Telegram.WebApp.close() 经 TGOt.requestClose 回投 → closePanel (bot 主动关,
 *    无确认弹窗; 与系统返回/BackButton 语义区分 — close 不走 backward/backButtonClicked)
 *  - B8: 打开安全确认 (安全关键) — 从 t.me 链接解析 bot 用户名, 经 TDLib 查询名称与验证状态;
 *    未验证 bot 的 WebApp 加载前弹 TOS 确认 (未接受时) + 风险确认 (名称+风险提示), 全部通过
 *    才挂载 Web; 已验证 bot 直接打开。TOS 一次接受经 AppConfig 持久化。标题显示 bot 名 + 验证 ✓ 徽标
 *  - 38-10: SSL 证书错误安全门 — onSslErrorEventReceive 一律 handleCancel 取消加载
 *    (不 handleConfirm 放行, 防中间人/伪造证书; 第三方游戏/WebApp 页面安全关键)
 *  - 38-9: 游戏 URL (?game=) 打开时顶栏显示「游戏名 @bot」副标题 (tdesktop 同款)
 *  - 38-6: 游戏分享事件 (FIX-38-6) — 游戏 URL 打开时经 appendTgShareScoreHash 追加
 *    #tgShareScoreUrl= 回跳 hash (Android openGameInBrowser 同款协议); 游戏内分享请求双通道
 *    均转发 ShareGamePanel (38-3 面板复用, share_game=分享游戏 / share_score=分享得分):
 *    A. 游戏页 window.TelegramGameProxy.postEvent('share_game'|'share_score')
 *       → TGOt.onGameEvent (注入脚本见 WebAppBridge.ets)
 *    B. 游戏页导航 tgb://share_game_score?hash=... (tgShareScoreUrl 回跳) → onLoadIntercept 拦截
 *  - 首次加载缓存原始 tgWebAppData, 导航/重载后 onPageEnd 用缓存参数重注入 (恢复 bot 登录态)
 *  - 导航返回按钮 (accessBackward)
 *  - v3 上提 (契约 §2.1 第 5 层 / UI §5.3): 本组件为纯内容, 不自挂 bindContentCover — 全窗承载
 *    由 MainWindow 窗口根以 WebAppPanelState.isOpen 为开关条件渲染 (挂载开关/查询供
 *    BackDispatcher 第 5 层分层); 系统返回 = BackButton.show() 时回投 backButtonClicked
 *    (__tgohEmit 注入兼容), 否则 Webview 可回退则 backward(), 不可回退且 BackButton 隐藏则关面板
 */

@ComponentV2
export struct WebAppPanel {

  /** WebApp URL (已通过 getWebAppUrl 获取带 tgWebAppData 的 URL) */
  @Param url: string = '';
  /** 关闭回调 */
  @Param onClose: () => void = () => {};

  /** 官方语义: WebviewController 须经 Web 组件 controller 参数绑定后才可用 (未绑定/页面未挂载调用抛异常,
   *  错误码 17100001) — 本类调用点均 try/catch 兜底; deleteJavaScriptRegister 见 aboutToDisappear */
  private controller: webview.WebviewController = new webview.WebviewController();
  /** F13: javaScriptProxy 原生桥对象 (initData 常驻数据源; Web 组件属性注册, 页面加载自动注入到所有框架) */
  private bridge: WebAppNativeBridge = new WebAppNativeBridge();
  @Local title: string = '';
  @Local loading: boolean = true;
  @Local canGoBack: boolean = false;
  /** 底部 MainButton 条状态 — 由 Web 侧 MainButton 方法经 TGOt.onMainButton 驱动; 颜色空串时兜底 pc_accent/pc_selected_text */
  @Local mainBtnText: string = '';
  @Local mainBtnVisible: boolean = false;
  @Local mainBtnActive: boolean = true;
  @Local mainBtnColor: string = '';
  @Local mainBtnTextColor: string = '';
  /** 顶栏 WebApp 返回按钮显隐 — 由 Web 侧 BackButton.show()/hide() 经 TGOt.onBackButton 驱动 */
  @Local backBtnVisible: boolean = false;
  /** 首次加载时缓存的原始 tgWebAppData (SPA 导航后 hash 变化, onPageEnd 重注入不再现场解析) */
  private cachedInitData: string = '';
  /** B8: 安全确认是否通过 — 未验证 bot 需过 TOS + 风险确认; 通过前 Web 不挂载 */
  @Local confirmed: boolean = false;
  /** B8: 解析出的 bot 显示名 (标题用); 未解析成功时回退用户名/域名 */
  @Local botName: string = '';
  /** B8: bot 官方验证状态 (TDLib user.verification_status.is_verified; 仅已验证显示 ✓ 徽标) */
  @Local botVerified: boolean = false;
  /**
   * 38-9: 顶栏副标题 (游戏名 + @bot, tdesktop 同款)。
   * aboutToAppear 从 URL ?game= 参数提取游戏短名, runOpenCheck 解析出 bot 用户名后拼接 @username;
   * 空串=非游戏 URL, 不显示副标题。
   */
  @Local subtitle: string = '';
  /**
   * 38-6: 实际加载 URL — 游戏页在 aboutToAppear 追加 tgShareScoreUrl 回跳 hash;
   * this.url 保持调用方原值 (extractBotUsername 与 extractTgWebAppData 等提取逻辑不受影响)
   */
  @Local loadUrl: string = '';
  /** R63 S-2: URL 未过安全校验 (非 https/环回/私网) — 不挂载 Web, 显示不支持占位 */
  @Local urlBlocked: boolean = false;
  /** 38-6: 游戏短名 (URL ?game= 参数, 与 38-9 副标题同源); 非游戏 URL 为空串 */
  @Local gameShortName: string = '';
  /** 38-6: 游戏 bot userId (runOpenCheck 解析; 0 = 解析失败/非游戏页, ShareGamePanel 有守卫) */
  @Local botUserId: number = 0;
  /** 38-6: 游戏分享 Sheet 显隐 (share_game/share_score 事件驱动, bindSheet 窗口级承载 —
   *  契约 §2.1.A「分享目标 → bindSheet」, 与 HistoryPanel 38-3 同组件 Sheet 承载一致;
   *  MediaViewer 转发 Sheet 同款: Sheet 挂 build 根 0 高锚, 系统弹窗栈叠于 Cover 之上) */
  @Local showShareSheet: boolean = false;
  /** B8: 本机是否已接受 WebApp TOS (AppConfig 持久化, 一次接受全局生效) */
  private tosAccepted: boolean = false;
  /** B8: 生命周期守卫 — 异步确认链进行中面板被关闭时终止后续弹窗/置位 (防悬挂弹窗与对已销毁组件写状态) */
  private alive: boolean = true;
  /** 关闭防重入 (系统返回关面板与 ✕/确认链拒绝可能同帧双触发, 守卫防重复回调) */
  private closing: boolean = false;

  aboutToAppear(): void {
    // v3 单实例注册: 写窗口根挂载开关 (WebAppPanelState, MainWindow 条件渲染消费) + 动作代理
    // (webAppPanelInstance, BackDispatcher 第 5 层 webAppBack 委托); aboutToDisappear 对称注销
    webAppPanelInstance = this;
    WebAppPanelState.instance.isOpen = true;
    WebAppPanelState.instance.url = this.url;
    this.title = this.extractDomain(this.url);
    // 38-9: 游戏 URL (?game=) → 副标题初始为游戏短名, runOpenCheck 解析出 bot 用户名后拼接 @username
    this.subtitle = this.extractGameShortName(this.url);
    // 38-6: 游戏上下文 — 短名非空时实际加载 URL 追加 tgShareScoreUrl 回跳 hash (游戏页
    // 内"分享得分"经该 hash 导航回跳 tgb://share_game_score, onLoadIntercept 拦截转发)
    this.gameShortName = this.subtitle;
    // R63 S-2: 挂载前 URL 安全校验 (仅 https + 拒 localhost/私网/环回 IP; bot URL 属不可信输入)
    this.urlBlocked = isBlockedWebAppUrl(this.url);
    this.loadUrl = this.urlBlocked ? '' : (this.gameShortName.length > 0 ? appendTgShareScoreHash(this.url) : this.url);
    this.cachedInitData = this.extractTgWebAppData(this.url);
    // F13: 同步到原生桥 (注入脚本经 window.TGOt.getInitData() 读取, 与脚本兜底同源)
    this.bridge.setInitData(this.cachedInitData);
    // F13: 注入桥回调闭包 — MainButton/BackButton 状态变更 → 更新底部按钮条/顶栏返回按钮
    // (回调在 Web JS 线程执行; @State 写入已由 handleMainButton/handleBackButton 经
    // runScopedTask 迁移回 UI 线程, 见两方法注释)
    this.bridge.setMainButtonHandler((text: string, visible: boolean, active: boolean, color: string, textColor: string): void => {
      this.handleMainButton(text, visible, active, color, textColor);
    });
    this.bridge.setBackButtonHandler((visible: boolean): void => {
      this.handleBackButton(visible);
    });
    // 38-6: 注入游戏分享事件回调 — 游戏页经 TelegramGameProxy.postEvent 回投
    // share_game/share_score (回调在 JS 线程, handleGameEvent 迁移回 UI 线程)
    this.bridge.setGameEventHandler((eventName: string): void => {
      this.handleGameEvent(eventName);
    });
    // E12 O1: 注入关闭请求回调 — bot 经 Telegram.WebApp.close() 主动请求关面板
    // (支付完成/主动关; 回调在 JS 线程, handleCloseRequest 迁移回 UI 线程;
    //  与 BackDispatcher 第 5 层系统返回语义区分: close 是 bot 主动关, 不走
    //  backward/backButtonClicked, 直接收起面板)
    this.bridge.setCloseRequestHandler((): void => {
      this.handleCloseRequest();
    });
    // B8: 读取本机 TOS 接受状态, 启动打开确认链 (未验证 bot → TOS + 风险确认, 通过前不挂载 Web)
    try {
      this.tosAccepted = AppConfig.getInstance().getPreference('webappTosAccepted', '') === '1';
    } catch (e) {
      this.tosAccepted = false;
    }
    this.runOpenCheck();
  }

  aboutToDisappear(): void {
    this.alive = false;
    // v3 单实例注销: 面板卸载即清窗口根挂载开关与动作代理 (isOpen 复位后 MainWindow
    // 条件渲染随之卸载; 同一时刻至多一个实例, 卸载判定防串扰)
    if (webAppPanelInstance === this) {
      webAppPanelInstance = null;
      WebAppPanelState.instance.isOpen = false;
      WebAppPanelState.instance.url = '';
    }
    // 官方要求 javaScriptProxy 与 deleteJavaScriptRegister 配对, 防止注册对象内存泄漏
    try {
      this.controller.deleteJavaScriptRegister(WEBAPP_PROXY_NAME);
    } catch (e) {}
  }

  /** 面板统一关闭出口 (先复位窗口根挂载开关, 再回调调用方卸载组件;
   *  所有关闭触发点 — ✕ 按钮 / B8 确认链拒绝 / 系统返回 (handleBack 末路) — 一律走本方法;
   *  closing 守卫防同帧双触发重复回调; 实例注销由 aboutToDisappear 对称完成) */
  private closePanel(): void {
    if (this.closing) return;
    this.closing = true;
    WebAppPanelState.instance.isOpen = false;
    this.onClose();
  }

  /**
   * BackDispatcher 第 5 层动作 (由模块函数 webAppBack() 委托, 契约 §2.1 第 5 层 / UI §5.3):
   *  - BackButton.show() (backBtnVisible) → 系统返回 = web.goBack 兼容路径 — 经 __tgohEmit
   *    注入回投 'backButtonClicked' (与顶栏 WebApp 返回按钮同语义, bot 侧 onClick/onEvent
   *    双注册均可达, 由 bot 处理其内部后退/关闭);
   *  - 否则 Webview 可回退 (现场查询 accessBackward, 不依赖 onPageEnd 采样缓存) →
   *    controller.backward() (webview 历史回退);
   *  - 不可回退且 BackButton 隐藏 → 关面板。
   *  一律返回 true: 第 5 层命中即消费 (应用不退, 不落系统双击退出)。
   */
  handleBack(): boolean {
    if (this.backBtnVisible) {
      this.emitWebEvent('backButtonClicked');
      return true;
    }
    // 第 3 波 E12 (V16 观察项): canGoBack 仅 onPageEnd 采样, SPA pushState/replaceState
    // 属同文档导航不触发 onPageEnd (web.d.ts: onPageEnd 仅主 frame 完整加载触发;
    // LoadCommittedDetails.isSameDocument 明确含 pushState/replaceState) → 缓存陈旧时
    // 「本可回退却直接关面板」。决策路径改为现场查询 accessBackward() (与顶栏 ← 显示用
    // 的 canGoBack 缓存解耦; 控制器未绑定/加载失败时 catch → false → 关面板, 同旧兜底)
    let goBack: boolean = false;
    try {
      goBack = this.controller.accessBackward();
    } catch (e) {}
    if (goBack) {
      try { this.controller.backward(); } catch (e) {}
      return true;
    }
    this.closePanel();
    return true;
  }

  /** 桥回调入口 (Web JS 线程): 先经 getUIContext().runScopedTask 迁移回 UI 线程再写 @State —
   *  javaScriptProxy 回调在 Web 渲染进程 JS 线程执行, 直接写 @State 属跨线程写 (RB-6);
   *  runScopedTask @since 12, 本机 API 22 可用; 调度是否足够及时需真机验证 */
  handleMainButton(text: string, visible: boolean, active: boolean, color: string, textColor: string): void {
    try {
      this.getUIContext().runScopedTask((): void => {
        // alive 守卫: 面板已关闭 (aboutToDisappear) 后到达的迟到桥回调不再写 @State
        if (!this.alive) return;
        this.mainBtnText = text;
        this.mainBtnVisible = visible;
        this.mainBtnActive = active;
        this.mainBtnColor = color;
        this.mainBtnTextColor = textColor;
      });
    } catch (e) {}
  }

  /** 桥回调入口 (Web JS 线程): 顶栏 WebApp 返回按钮显隐 — 同样先迁移回 UI 线程再写 @State */
  handleBackButton(visible: boolean): void {
    try {
      this.getUIContext().runScopedTask((): void => {
        // alive 守卫: 面板已关闭后到达的迟到桥回调不再写 @State (同 handleMainButton)
        if (!this.alive) return;
        this.backBtnVisible = visible;
      });
    } catch (e) {}
  }

  /**
   * 38-6: 游戏分享事件入口 — share_game/share_score 双通道: 游戏页 postEvent 回投 +
   * onLoadIntercept 拦截 tgb://share_game_score 回跳。回调在 Web JS 线程, 与 handleMainButton
   * 同款先经 runScopedTask 迁移回 UI 线程再置位面板; alive 守卫防迟到回调。
   * share_game/share_score 均打开 ShareGamePanel (38-3 复用): 发送 inputMessageGame /
   * 复制游戏深链 (TDLib 无 with_my_score 位, 得分分享按普通游戏分享等价处理, 见报告)。
   */
  private handleGameEvent(eventName: string): void {
    try {
      this.getUIContext().runScopedTask((): void => {
        if (!this.alive) return;
        if (eventName === 'share_game' || eventName === 'share_score') {
          this.showShareSheet = true;
        }
      });
    } catch (e) {}
  }

  /**
   * E12 O1: bot 经 Telegram.WebApp.close() 主动请求关闭 (支付完成/主动关) — 桥回调在
   * Web JS 线程, 与 handleMainButton 同款先经 runScopedTask 迁移回 UI 线程再关面板;
   * alive 守卫防迟到回调 (面板已被 ✕/系统返回关闭后, bot 的迟到 close 不再重复回调调用方);
   * 不做确认弹窗 (WebApp 规范: close 由 bot 主动调用触发, 无确认语义);
   * 与 handleBack (BackDispatcher 第 5 层) 区分: close 不走 web 历史回退/backButtonClicked,
   * 直接收起面板 — closePanel 内 closing 守卫防同帧双触发 (bot close 与用户 ✕ 竞态)
   */
  private handleCloseRequest(): void {
    try {
      this.getUIContext().runScopedTask((): void => {
        if (!this.alive) return;
        this.closePanel();
      });
    } catch (e) {}
  }

  /**
   * B8: 打开确认链 (TOS → 未验证风险), 全部通过后 confirmed=true 挂载 Web。
   * 调用方仅传入 URL, bot 身份 (名称/验证状态) 由面板从 t.me 链接解析 bot 用户名后经 TDLib 查询
   * (resolveInlineBot → getUser; 解析失败/非 t.me 链接保守按未验证处理, 不静默放行)。
   * 异步链每步先查 alive 守卫: 确认期间面板已被关闭则终止, 避免悬挂弹窗/对已销毁组件置位。
   */
  private async runOpenCheck(): Promise<void> {
    const username = this.extractBotUsername(this.url);
    let name = '';
    let verified = false;
    if (username.length > 0) {
      try {
        const userId = await TDLibService.getInstance().resolveInlineBot(username);
        if (!this.alive) return;
        if (userId > 0) {
          // 38-6: 游戏页记录 bot userId (ShareGamePanel 发送参数; 非游戏页不记录, 无副作用)
          if (this.gameShortName.length > 0) {
            this.botUserId = userId;
          }
          const u = await ChatFacade.get().getUser(userId);
          if (!this.alive) return;
          name = this.userDisplayName(u);
          verified = this.userVerifiedOf(u);
        }
      } catch (e) {
        // 解析失败保守处理: 按未验证走确认链 (安全关键, 不静默放行)
      }
    }
    if (!this.alive) return;
    this.botName = name.length > 0 ? name : (username.length > 0 ? username : this.extractDomain(this.url));
    this.botVerified = verified;
    if (this.botName.length > 0) {
      this.title = this.botName;
    }
    // 38-9: 副标题拼 @bot 用户名 (用户名解析失败时保持仅游戏名)
    if (this.subtitle.length > 0 && username.length > 0) {
      this.subtitle = this.subtitle + ' @' + username;
    }
    // 已验证 bot 直接打开 (标题 ✓ 徽标即信任标识)
    if (verified) {
      this.confirmed = true;
      return;
    }
    // TOS 未接受先展示 TOS 确认 (一次接受经 AppConfig 持久化, 全局生效); 拒绝则关闭面板
    if (!this.tosAccepted) {
      const okTos: boolean = await showConfirmDialog(this.getUIContext(), {
        title: rs('webapp_tos_title', '服务条款确认'),
        message: rs('webapp_tos_text', '打开 WebApp 前, 请确认已了解并同意 Telegram 第三方应用服务条款。'),
        confirmText: rs('webapp_tos_agree', '同意并继续'),
        danger: false
      });
      if (!this.alive) return;
      if (!okTos) {
        this.closePanel();
        return;
      }
      this.tosAccepted = true;
      try {
        AppConfig.getInstance().setPreference('webappTosAccepted', '1');
      } catch (e) {}
    }
    // 未验证 bot 风险确认 (名称 + 风险提示); 拒绝则关闭面板
    const okOpen: boolean = await showConfirmDialog(this.getUIContext(), {
      title: rs('webapp_unverified_title', '打开未验证的 WebApp?'),
      message: '「' + this.botName + rs('webapp_unverified_text', '」未经 Telegram 官方验证, 可能包含恶意内容或收集您的个人信息。是否仍要打开?'),
      confirmText: rs('webapp_open_anyway', '仍然打开')
    });
    if (!this.alive) return;
    if (!okOpen) {
      this.closePanel();
      return;
    }
    this.confirmed = true;
  }

  /** B8: 从 URL 提取 bot 用户名 — https://t.me/<bot>[/<app>]?... / telegram.me/<bot>; 非 t.me 链接返回空串 */
  private extractBotUsername(u: string): string {
    try {
      const noProto = u.replace(/^https?:\/\//i, '');
      const slash = noProto.indexOf('/');
      const host = (slash >= 0 ? noProto.substring(0, slash) : noProto).toLowerCase();
      if (host !== 't.me' && host !== 'telegram.me') return '';
      const rest = slash >= 0 ? noProto.substring(slash + 1) : '';
      const q = rest.indexOf('?');
      const segs = (q >= 0 ? rest.substring(0, q) : rest).split('/').filter((x: string): boolean => x.length > 0);
      return segs.length > 0 ? segs[0] : '';
    } catch (e) {
      return '';
    }
  }

  /**
   * 38-9: 从 URL 提取游戏短名 — t.me/<bot>?game=<short_name>
   * (GameBubble.openGame / 键盘 game 按钮构造格式, tdesktop share_box 同款)。
   * query/hash 双段查找 game= 参数并解码; 非游戏 URL 返回空串 (副标题不显示)。
   */
  private extractGameShortName(u: string): string {
    try {
      const qIdx: number = u.indexOf('?');
      const hIdx: number = u.indexOf('#');
      const qEnd: number = hIdx >= 0 ? hIdx : u.length;
      if (qIdx >= 0) {
        for (const pair of u.substring(qIdx + 1, qEnd).split('&')) {
          const kv: string[] = pair.split('=');
          if (kv.length === 2 && kv[0] === 'game') {
            return decodeURIComponent(kv[1]);
          }
        }
      }
    } catch (e) {}
    return '';
  }

  /** B8: TDLib user → 显示名 (first_name + last_name 拼接, 与 TDLibMappers 语义一致) */
  private userDisplayName(u: Record<string, Object>): string {
    const first = (u['first_name'] as string) ?? '';
    const last = (u['last_name'] as string) ?? '';
    return last.length > 0 ? first + ' ' + last : first;
  }

  /** B8: TDLib 验证状态 → boolean (1.8.66 verification_status.is_verified, 旧版顶层 is_verified 兜底) */
  private userVerifiedOf(u: Record<string, Object>): boolean {
    const vs = u['verification_status'] as Record<string, Object> | undefined;
    if (vs) {
      return (vs['is_verified'] as boolean) === true;
    }
    return (u['is_verified'] as boolean) === true;
  }

  /** 向 Web 侧派发按钮点击 (MainButton.onClick 与 onEvent 双注册, emit 一次两路都到) */
  private emitWebEvent(name: string): void {
    try {
      // 官方语义: runJavaScript 在页面主 frame 执行 JS, 返回 Promise<string> (末表达式求值序列化);
      // 页面未加载完成/加载失败时 reject → catch 静默 (桥注入失败由 javaScriptProxy 常驻注册兜底)
      this.controller.runJavaScript('window.__tgohEmit && window.__tgohEmit("' + name + '")');
    } catch (e) {}
  }

  /** 从 url 的 query/hash 提取原始 tgWebAppData (已解码, 与 WebAppBridge 旧 hash 解析语义一致) */
  private extractTgWebAppData(u: string): string {
    try {
      const qIdx: number = u.indexOf('?');
      const hIdx: number = u.indexOf('#');
      const qEnd: number = hIdx >= 0 ? hIdx : u.length;
      const segments: string[] = [];
      if (qIdx >= 0) {
        segments.push(u.substring(qIdx + 1, qEnd));
      }
      if (hIdx >= 0) {
        segments.push(u.substring(hIdx + 1));
      }
      for (const seg of segments) {
        for (const pair of seg.split('&')) {
          const kv: string[] = pair.split('=');
          if (kv.length === 2 && kv[0] === 'tgWebAppData') {
            return decodeURIComponent(kv[1]);
          }
        }
      }
    } catch (e) {}
    return '';
  }

  private extractDomain(u: string): string {
    try {
      const noProto = u.replace(/^https?:\/\//, '');
      const slashIdx = noProto.indexOf('/');
      return slashIdx > 0 ? noProto.substring(0, slashIdx) : noProto;
    } catch (e) {
      return 'WebApp';
    }
  }

  build() {
    // v3 内容根 — 本组件不再自挂 bindContentCover (契约 §2.1 第 5 层 / UI §5.3
    // 「WebApp/查看器 Cover 都挂窗口根」): 全窗承载由 MainWindow 窗口根负责, 根 Stack 内以
    // `if (WebAppPanelState.instance.isOpen)` 条件渲染本组件 (挂载开关 = 本文件模块状态,
    // 供 MainWindow 挂载 + BackDispatcher 第 5 层分层查询; 参照 StoryViewer 先例
    // MainWindow.ets:1529)。打开链 (HistoryPanel webAppCb → url/onClose 挂载) 参数不变,
    // 卸载由 onClose / 窗口根开关复位触发, aboutToDisappear 对称注销单实例状态。
    // 游戏分享 Sheet 承载随迁至内容根 Stack (见 webAppContent)。
    this.webAppContent()
  }

  /** 38-6: 游戏分享 Sheet 选项 (契约 §2.1.A) — 平板/2in1 居中固定宽 420vp;
   *  手机 LARGE 全屏 (ShareGamePanel 固定高面板, 超 MEDIUM (~50% 屏高) 裁底, 与
   *  HistoryPanel.panelSheetOptions 同评估); onDisappear 复位开关 (契约 §3 #10) */
  private shareSheetOptions(): SheetOptions {
    const t: string = deviceInfo.deviceType;
    if (t === 'tablet' || t === '2in1') {
      return {
        preferType: SheetType.CENTER,
        width: 420,
        showClose: true,
        dragBar: true,
        onDisappear: () => {
          this.showShareSheet = false;
        }
      };
    }
    return {
      detents: [SheetSize.LARGE],
      showClose: true,
      dragBar: true,
      onDisappear: () => {
        this.showShareSheet = false;
      }
    };
  }

  /** 38-6: 游戏分享 Sheet 内容 (ShareGamePanel 为 38-3 组件复用 — 发送 inputMessageGame /
   *  复制游戏深链, 游戏信息不完整时面板内部守卫提示; 关闭/发送完成经 onClose 置位收 Sheet) */
  @Builder
  shareSheetBuilder() {
    ShareGamePanel({
      botUserId: this.botUserId,
      gameShortName: this.gameShortName,
      gameTitle: this.subtitle,
      onClose: () => { this.showShareSheet = false; }
    })
  }

  /** WebApp 全窗口内容 (窗口根 Builder 渲染, 本组件 build 直接输出; 顶栏/Web 内容/底部按钮条
   *  全部在 Builder 内; 38-6 游戏分享 Sheet 挂本内容根 Stack, 系统弹窗栈叠于其上;
   *  桥回调 alive 守卫见 aboutToDisappear) */
  @Builder
  webAppContent() {
    // Stack 根: 全窗口内容 (38-6 游戏分享 Sheet 承载随迁至本内容根, 见下方 bindSheet)
    Stack() {
      Column() {
      // 顶栏
      Row() {
        if (this.canGoBack) {
          Text('←')
            .fontSize(20)
            .fontColor($r('app.color.pc_accent'))
            .width(36)
            .height(36)
            .textAlign(TextAlign.Center)
            .onClick(() => {
              // 官方语义: backward 历史回退, 无历史记录时 no-op (按钮显隐已由 accessBackward 门控)
              try { this.controller.backward(); } catch (e) {}
            })
            .accessibilityText(rs('back', '返回'))
        }
        // WebApp BackButton — 语义为 WebApp 自身的返回 (与上方历史导航 ← 不同, 不可复用);
        // 显隐由 Web 侧 BackButton.show()/hide() 经 TGOt.onBackButton 驱动, 点击回投 'backButtonClicked'
        // (图标用已验证的 SYM_REPLY 左侧回转箭头, 无更贴切的 back 符号, 与历史 ← 字形区分)
        if (this.backBtnVisible) {
          SymbolGlyph(SYM_REPLY)
            .fontSize(18)
            .fontColor([$r('app.color.pc_accent')])
            .width(36)
            .height(36)
            .onClick(() => { this.emitWebEvent('backButtonClicked'); })
            .accessibilityText(rs('webapp_back', 'WebApp 返回'))
        }
        Column() {
          Row() {
            Text((this.loading && this.confirmed) ? rs('loading', '加载中…') : this.title)
              .fontSize(15)
              .fontColor($r('app.color.pc_text'))
              .layoutWeight(1)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
            // B8: bot 验证状态徽标 (tdesktop 蓝色 ✓; botVerified 经 TDLib 查询, 仅已验证时显示)
            if (this.botVerified) {
              Text('✓')
                .fontSize(12)
                .fontWeight(FontWeight.Bold)
                .fontColor($r('app.color.pc_accent'))
                .margin({ left: 4 })
            }
          }
          .width('100%')
          .alignItems(VerticalAlign.Center)
          // 38-9: 游戏副标题 (游戏名 + @bot) — 仅 game URL 打开时显示, 与 tdesktop 顶栏同款
          if (this.subtitle.length > 0) {
            Text(this.subtitle)
              .fontSize(11)
              .fontColor($r('app.color.pc_text_hint'))
              .width('100%')
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .margin({ top: 1 })
          }
        }
        .layoutWeight(1)
        .justifyContent(FlexAlign.Center)
        Row() {
          SymbolGlyph(SYM_ARROW_UP_RIGHT)
            .fontSize(18)
            .fontColor([$r('app.color.pc_text_secondary')])
        }
        .width(36)
        .height(36)
        .justifyContent(FlexAlign.Center)
        .onClick(() => {
          // 官方语义: 隐式 Want (viewData) 拉起系统默认浏览器; 组件销毁后 getHostContext 可能不可用
          // (dynamic 调用经 Record 化规避类型约束) — try/catch 兜底, 无匹配应用时静默
          try {
            const ctx = this.getUIContext().getHostContext() as Object;
            (ctx as Record<string, Function>)['startAbility']?.({
              action: 'ohos.want.action.viewData',
              uri: this.url
            });
          } catch (e) {}
        })
        .accessibilityText(rs('webapp_open_browser', '在浏览器中打开'))
        // 刷新按钮 (WebviewController.refresh() 无参, @since 11; 带参重载 refresh(ignoreCache) 为 @since 24)
        Row() {
          SymbolGlyph(SYM_REFRESH)
            .fontSize(20)
            .fontColor([$r('app.color.pc_text_secondary')])
        }
        .width(36)
        .height(36)
        .justifyContent(FlexAlign.Center)
        .onClick(() => {
          try { this.controller.refresh(); } catch (e) {}
        })
        .accessibilityText(rs('webapp_refresh', '刷新'))
        Text('✕')
          .fontSize(20)
          .fontColor($r('app.color.pc_text_secondary'))
          .width(36)
          .height(36)
          .textAlign(TextAlign.Center)
          .onClick(() => { this.closePanel(); })
          .accessibilityText(rs('close', '关闭'))
      }
      .width('100%')
      .height(48)
      .padding({ left: 16, right: 8 })
      // 毛玻璃顶栏 (半透明底 + COMPONENT_THIN 材质)
      .backgroundColor($r('app.color.pc_header_glass'))
      .backgroundBlurStyle(BlurStyle.COMPONENT_THIN)

      // Web 内容区 — B8: 仅在安全确认通过后挂载 (未验证 bot 需过 TOS + 风险确认);
      // 确认前显示占位, 避免页面在确认前被加载;
      // R63 S-2: URL 未过安全校验 (非 https/私网/环回) 恒不挂载, 显示不支持占位
      if (this.confirmed && !this.urlBlocked) {
        Web({ src: this.loadUrl, controller: this.controller })
          // layoutWeight(1): 占满顶栏与底部按钮条之间的剩余空间, 底部条出现时自动让位
          .layoutWeight(1)
          .domStorageAccess(true)
          // R63 S-1: fileAccess(false) — 第三方 WebApp 为远程 https 页面且 URL 已过 https-only
          // 校验 (R63 S-2), file:// 无任何需求; 收紧消除 webview 读应用沙箱 file:// 的理论面
          .fileAccess(false)
          .javaScriptAccess(true)
          // 安全决策固化 (D6'' 建议): Telegram WebApp 平台不提供相机/麦克风/地理位置等能力,
          // 权限请求一律显式拒绝 (隐式默认拒绝 → 显式决策, 防未来误放行; 无 onGrant 路径)
          .onPermissionRequest((event) => {
            event.request.deny();
          })
          // F13: javaScriptProxy 原生桥 — initData 常驻原生侧 (页面加载自动注入到所有框架含 iframe,
          // 不依赖 onPageEnd runJavaScript 时序, SPA 导航/重载后桥仍在;
          // MainButton/BackButton 状态变更经 onMainButton/onBackButton 回投,
          // HapticFeedback 经 triggerHaptic 回投 (均在 JS 线程, 见桥类注释);
          // 38-6: 游戏分享事件经 onGameEvent 回投 (TelegramGameProxy.postEvent 转发);
          // 注意: 注册参数不支持更新, object 为稳定单例)
          // 需真机验证: 桥接后 SPA 内部导航/重载场景下 Telegram.WebApp.initData 保持 (模拟器/真机装 HAP 实测)
          .javaScriptProxy({
            object: this.bridge,
            name: WEBAPP_PROXY_NAME,
            methodList: ['getInitData', 'onMainButton', 'onBackButton', 'triggerHaptic', 'onGameEvent', 'requestClose'],
            controller: this.controller
          })
          // 38-6: tgb://share_game_score 回跳拦截 — 游戏页导航到面板注入的 tgShareScoreUrl 值
          // (Android openGameInBrowser 同款协议) 时视为分享得分请求: 拦截 + 转发 share_score 事件,
          // 阻止 Web 加载未知协议; 其余 tgb:// 未知协议一并拦截 (防跳转失败/系统唤起)。
          // onLoadIntercept @since 9, 本机 API 22 可用; 自定义 scheme 是否必然回调需真机验证
          .onLoadIntercept((event) => {
            try {
              // API 12+: 请求信息在 OnLoadInterceptEvent.data (WebResourceRequest)
              const u: string = event.data.getRequestUrl();
              if (u.toLowerCase().startsWith('tgb://share_game_score')) {
                this.handleGameEvent('share_score');
                return true;
              }
              if (u.toLowerCase().startsWith('tgb://')) {
                return true;
              }
            } catch (e) {}
            return false;
          })
          .onPageBegin(() => { this.loading = true; })
          .onPageEnd(() => {
            this.loading = false;
            try {
              const pageTitle = this.controller.getTitle();
              // B8: bot 名解析成功后标题固定为 bot 名 (验证 ✓ 徽标随行); 否则用页面标题, 空则回退域名
              if (this.botName.length === 0) {
                this.title = pageTitle.length > 0 ? pageTitle : this.extractDomain(this.url);
              }
            } catch (e) {}
            try {
              this.controller.runJavaScript(buildWebAppBridgeJs(this.cachedInitData));
            } catch (e) {}
            try {
              // 官方语义: accessBackward 返回是否有可回退历史 (布尔); onPageEnd 后查询保证与当前导航一致
              this.canGoBack = this.controller.accessBackward();
            } catch (e) {}
          })
          // 第 3 波 E12 (V16 观察项): SPA pushState/replaceState 属同文档导航, onPageEnd
          // 不触发 (LoadCommittedDetails.isSameDocument 明确含 pushState/replaceState) —
          // 提交时同步刷新 canGoBack, 顶栏 ← 显隐与 Web 历史一致 (决策路径已由 handleBack
          // 现场查询 accessBackward 兜底, 本回调只保证 UI 显示新鲜; onNavigationEntryCommitted
          // @since 11, 本机 API 22 可用; 回调未用参数省略)
          .onNavigationEntryCommitted(() => {
            try {
              this.canGoBack = this.controller.accessBackward();
            } catch (e) {}
          })
          .onErrorReceive(() => {
            this.loading = false;
          })
          // 38-10: SSL 证书错误安全门 — 第三方游戏/WebApp 页面一律 handleCancel 取消加载
          // (不 handleConfirm 放行: 防中间人/伪造证书; 官方文档默认未处理即取消, 显式挂载
          // 保证语义确定并给用户可见提示; onSslErrorEventReceive @since 9, 本机 API 22 可用)
          .onSslErrorEventReceive((event) => {
            this.loading = false;
            try {
              event.handler.handleCancel();
            } catch (e) {}
            try {
              this.getUIContext().getPromptAction().showToast({ message: rs('webapp_ssl_error', 'SSL 证书错误，已阻止打开') });
            } catch (e) {}
          })
      } else if (this.urlBlocked) {
        // R63 S-2: URL 未过安全校验 (http 明文/localhost/私网/环回) — 恒不挂载 Web
        Column() {
          Text(rs('webapp_url_blocked', '不支持该链接'))
            .fontSize(14)
            .fontColor($r('app.color.pc_text'))
          Text(rs('webapp_url_blocked_hint', '仅支持 https 公网链接'))
            .fontSize(12)
            .fontColor($r('app.color.pc_text_hint'))
            .margin({ top: 6 })
        }
        .width('100%')
        .layoutWeight(1)
        .justifyContent(FlexAlign.Center)
      } else {
        // 安全确认占位: 确认链进行中/待确认 (确认失败会直接关闭面板, 不会滞留此处)
        Column() {
          LoadingProgress()
            .width(36)
            .height(36)
          Text(rs('webapp_securing', '正在安全确认…'))
            .fontSize(13)
            .fontColor($r('app.color.pc_text_secondary'))
            .margin({ top: 12 })
        }
        .width('100%')
        .layoutWeight(1)
        .justifyContent(FlexAlign.Center)
      }

      // 底部 MainButton 条 — Web 侧 MainButton.show() 后出现, 文本/激活态/颜色经 TGOt.onMainButton 同步;
      // 点击经 __tgohEmit('mainButtonClicked') 回投, MainButton.onClick 与 onEvent 双注册均可达;
      // isActive=false 时置灰且禁用点击 (enabled), 与 Telegram 语义一致;
      // Web 侧未 setColor/setTextColor (空串) 时兜底 pc_accent/pc_selected_text;
      // confirmed 门控: 确认通过前 Web 未挂载, 按钮条必然不出现 (双保险)
      if (this.confirmed && this.mainBtnVisible) {
        Button(this.mainBtnText.length > 0 ? this.mainBtnText : 'OK')
          .width('calc(100% - 48vp)')
          .height(44)
          .margin({ top: 8, bottom: 12 })
          .fontSize(15)
          .fontColor(this.mainBtnTextColor.length > 0 ? this.mainBtnTextColor : $r('app.color.pc_selected_text'))
          .backgroundColor(this.mainBtnActive
            ? (this.mainBtnColor.length > 0 ? this.mainBtnColor : $r('app.color.pc_accent'))
            : $r('app.color.pc_avatar_bg'))
          .borderRadius(8)
          .enabled(this.mainBtnActive)
          .onClick(() => { this.emitWebEvent('mainButtonClicked'); })
      }
      }
      .width('100%')
      .height('100%')
      .backgroundColor($r('app.color.pc_bg'))
    }
    .width('100%')
    .height('100%')
    // 38-6: 游戏分享面板 Sheet (契约 §2.1.A「分享目标 → bindSheet」) — 挂内容根 Stack 承载;
    // $$ 双向绑定 showShareSheet, 系统遮罩/下滑/✕/返回键收起 → onDisappear 复位 (契约 §3 #10)
    .bindSheet($$this.showShareSheet, this.shareSheetBuilder, this.shareSheetOptions())
  }
}

/**
 * WebApp 面板模块级状态 — 窗口根挂载开关 + BackDispatcher 第 5 层查询唯一来源
 * (契约 §2.1 第 5 层 / UI §5.3「WebApp Cover 挂窗口根, Dispatcher 分层」; 与 MediaViewerSession
 * 同族: 状态收口模块, 挂载方只读状态, 面板自身 aboutToAppear/Disappear 成对写)。
 *
 * 单实例契约: 同一时刻至多一个面板实例 (挂载方条件渲染保证); aboutToAppear 注册
 * (isOpen=true / url=当前 URL), aboutToDisappear 注销, 面板关闭 (closePanel) 先复位 isOpen。
 *
 * 挂载方 (MainWindow 窗口根, 参照 StoryViewer 先例 MainWindow.ets:1529):
 *   根 Stack 内 `if (WebAppPanelState.instance.isOpen) {
 *     WebAppPanel({ url: WebAppPanelState.instance.url, onClose: () => { WebAppPanelState.instance.isOpen = false; } })
 *   }`
 *  (窗口根唯一实例; HistoryPanel 旧中栏挂载点随上提移除)
 *
 * BackDispatcher (第 5 层): isWebAppOpen() 判层 → webAppBack() 执行动作 (命中即消费)。
 */
@ObservedV2
export class WebAppPanelState {
  static readonly instance: WebAppPanelState = new WebAppPanelState();

  /** 面板是否挂载 — 窗口根条件渲染开关 (MainWindow 根 Stack 消费) */
  @Trace isOpen: boolean = false;

  /** 当前 WebApp URL — 窗口根挂载入参 (面板 aboutToAppear 写入) */
  @Trace url: string = '';
}

/** 活面板实例代理 (BackDispatcher 第 5 层动作执行; 非渲染状态, 不参与响应式追踪) */
let webAppPanelInstance: WebAppPanel | null = null;

/** BackDispatcher 第 5 层查询: WebApp 面板是否打开 (是 → 系统返回交 webAppBack 消费) */
export function isWebAppOpen(): boolean {
  return WebAppPanelState.instance.isOpen;
}

/** 窗口根挂载入参查询: 当前 WebApp URL (MainWindow 条件渲染传参) */
export function webAppUrl(): string {
  return WebAppPanelState.instance.url;
}

/**
 * BackDispatcher 第 5 层动作 (契约 §2.1: 「WebApp Cover → 若 Web 可后退则 web.goBack, 否则关面板」;
 * UI §5.3: BackButton.show() 时系统返回 = web.goBack / 注入 __tgohEmit; canGoBack===false
 * 且 BackButton 隐藏 = 关面板)。命中即消费, 返回 true (应用不退, 不落系统双击退出);
 * 面板未挂载时返回 false (不消费, 供 Dispatcher 落下一层)。
 */
export function webAppBack(): boolean {
  const p = webAppPanelInstance;
  if (p === null) return false;
  return p.handleBack();
}

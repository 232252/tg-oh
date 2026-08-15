import { AuthFacade, ChatFacade, TDAuthState, TDLibProxyItem, TD_TIMEOUT_CODE, rs, IntentRouter, SessionStore } from '@tgoh/core';
// v3 返回栈 (契约 §2.1): 登录态 BackDispatcher 钩子 — 登录页无 MainWindow 时本页自行注册
// 查询/执行钩子, 系统返回经 Index.onBackPress → handle() 唯一入口回落本页步进回退
import { BackDispatcher, BackAction, BackStateSnapshot, BackDispatcherHooks } from '@tgoh/core';
import { CountrySelectPanel, CountryInfo, loadCountries } from '../../pc/intro/CountrySelect';
import { ProxySettingsPanel } from '@tgoh/settings';
import { AppConfig } from '@tgoh/core';
// R38 FIX-01: 手机号格式化 (安卓 PhoneFormat 迁移; 登录输入渐进格式化)
import { formatPhoneNumber } from '@tgoh/core';
import { common } from '@kit.AbilityKit';
// 形态判定: 手机 → bindSheet detents 底部弹; 平板/2in1 → SheetType.CENTER 居中固定宽
// (判定惯例同 MainWindowWidthSync.ets:88 forceSingleColumn = deviceInfo.deviceType === 'phone')
import { deviceInfo } from '@kit.BasicServicesKit';
// P2 (028): 系统区域探测 (默认国家选择, 见 loadCountryList) — 经 @kit.LocalizationKit 导入 i18n
// (官方 Kit 转导出 @ohos.i18n 的 i18n 命名空间; 无 @kit.i18nKit 这个 Kit, 项目内
// PhoneFormat.ets/EntryAbility.ets 同用 @kit.LocalizationKit)
import { i18n } from '@kit.LocalizationKit';
import { ThemeManager, ThemeMetrics } from '@tgoh/uicomponents';
import { TGButton, TGButtonType } from '@tgoh/uicomponents';
import { LoginPhoneStep } from './LoginPhoneStep';
import { LoginCodeStep } from './LoginCodeStep';
import { LoginPasswordStep } from './LoginPasswordStep';
import { LoginQrStep } from './LoginQrStep';
import { LoginRegisterStep } from './LoginRegisterStep';

/**
 * v3 契约 §2.1 返回栈: 登录页返回层 (代理设置/国家选择 Sheet + 登录步进) 查询/动作接口。
 * 系统返回键属页面级 onBackPress (PCModal.ets 约定: 组件层无法拦截, 由父级页面自行消费) —
 * 本应用父级页面 = @Entry Index.ets, 其 onBackPress 唯一入口调 BackDispatcher.handle()。
 * 登录页无 MainWindow (主界面未挂载, Dispatcher 未由 MainWindow 接线 → handle 直返 false),
 * 故本页 aboutToAppear 自行向 Dispatcher 注册登录态查询/执行钩子 (register/query/exec,
 * 契约 §2.1 接线机制): 系统返回经唯一入口回落本页处理器 — 有 Sheet 先关 Sheet, 否则步进回退
 * (验证码→手机号 / 两步密码→验证码 / 二维码→手机号 / 注册→验证码), 手机号首步无层 → 不消费
 * → 落 EntryAbility 双击退出兜底。已接线 (主界面挂载) 时其 register 后写覆盖, 本页钩子自然
 * 让位, 步进返回并入 Dispatcher。替代旧 TGEvent.BackRequested 总线订阅 (契约 §2.1 强制规则:
 * 禁止 observe(BackRequested) 作为返回真源)。
 * 绑定查询: 钩子经模块级函数间接 (loginBackLayerHandler), 闭包不持实例, 页面销毁后查询
 * 自然失效 (inert), 无模块级粘滞布尔。
 */
export interface LoginBackLayerHandler {
  /** 本页是否有返回键可消费的层 (服务条款强制框 / 代理设置 / 国家选择 Sheet / 步进>0)。
   *  函数属性语法 (非方法语法): ArkTS 对象字面量匹配要求属性式声明。 */
  hasLayer: () => boolean;
  /** 关闭最上层返回层或步进回退 (服务条款强制框消费不关 > 代理设置 > 国家选择 > 步进回退);
   *  返回是否消费 */
  closeLayer: () => boolean;
}

/** 当前登录页实例的返回层处理器 (未登录期间注册, 页面销毁即空) */
let loginBackLayerHandler: LoginBackLayerHandler | null = null;

/** 最近一次返回被本页消费的时刻 (查询级去抖): 双入口 (Index.onBackPress + EntryAbility.
 *  onBackPressed) 同一次物理返回的二次查询在 50ms 内仍报"有层", 使第二入口经 L6 消费置空,
 *  防"步进回退已消费 + 第二入口看到 step 归 0 → 误弹退出提示/误放行"叠加。真实连按 ≥150ms
 *  不受影响。 */
let lastLoginBackConsumedTs: number = 0;

/** LoginScreen 实例生命周期内注册/注销返回层处理器 (aboutToAppear/aboutToDisappear) */
export function setLoginBackLayerHandler(h: LoginBackLayerHandler | null): void {
  loginBackLayerHandler = h;
}

/** Dispatcher 查询: 登录页是否有返回层打开 (强制条款框/代理设置/国家选择/步进>0;
 *  未显示登录页/无层 → false; 50ms 内刚消费过 → 仍报有层, 见 lastLoginBackConsumedTs) */
export function hasLoginBackLayer(): boolean {
  if (loginBackLayerHandler !== null && loginBackLayerHandler.hasLayer()) {
    return true;
  }
  return Date.now() - lastLoginBackConsumedTs < 50;
}

/** Dispatcher 动作: 关闭登录页最上层返回层或步进回退, 返回是否消费 (无层 → false 不消费) */
export function closeLoginBackLayer(): boolean {
  const consumed: boolean = loginBackLayerHandler !== null && loginBackLayerHandler.closeLayer();
  if (consumed) {
    lastLoginBackConsumedTs = Date.now();
  }
  return consumed;
}

/** 登录态 Dispatcher 查询快照 (aboutToAppear 注册; 登录页无主界面浮层/栏态, 仅 L6 Sheet 层
 *  生效 — sheetOpen=true 时 Dispatcher 派发 'closeSheet' 动作 → closeLoginBackLayer 关层/步进
 *  回退)。其余层全 false / 'dialogs' / showLeft=false, 使 handle() 跳过 L0-L5/L7-L9, 落在
 *  L6 (消费) 或 L10 (放行双击退出); systemSheetOpen 保持 false — 登录页代理/国家选择为
 *  bindSheet, 框架自行消费返回键, 不能报给 L0 空消费。 */
function loginQuerySnapshot(): BackStateSnapshot {
  return {
    locked: false,
    callOpen: false,
    viewerOpen: false,        // R64-V3 去直连: 登录页无媒体查看器
    storyViewerOpen: false,
    webAppOpen: false,
    webAppCanGoBack: false,
    sheetOpen: hasLoginBackLayer(),
    chatOverlayOpen: false,
    archiveOpen: false,   // V4 L7.5: 登录页无归档视图
    showLeft: false,
    viewMode: 'dialogs',
    systemSheetOpen: false,
  };
}

/**
 * 登录屏 (新架构范式 — V2 状态 + 设计系统 + 组件库)
 * 步骤: 0=手机号  1=验证码  2=两步密码  3=其他设备确认(二维码)  4=注册
 * 登录入口仅两个: 手机号登录 (step 0, 含验证码/密码/注册子流程) + 二维码登录 (step 3)
 * 登录链路由 AuthFacade 驱动 (sendPhoneNumber/sendCode/sendPassword/requestQrCode/signUp),
 * 授权阶段/连接状态由 SessionStore 驱动 (契约 §1.2): @Monitor 观察 store 的 @Trace 字段
 * 回流 syncStep, 不再手动订阅 AuthFacade 回调写 @Local 镜像 (订阅收敛到 store 单例一次);
 * UI 全面主题化 (ThemeManager) + 基础组件 (TGButton/TGInput);
 * 各步骤渲染由独立子组件 (Login*Step, 纯 props+回调) 承担,
 * 本页仅持有 @Local 状态与编排 (各步骤 submit 方法 / syncStep / startQrLogin)。
 */
@ComponentV2
export struct LoginScreen {
  /** SessionStore 单例 (契约 §1.2): 授权阶段/连接状态真源, 下方 @Monitor 观察回流 */
  @Local sessionStore: SessionStore = SessionStore.getInstance();
  @Local step: number = 0;
  @Local phone: string = '';
  @Local code: string = '';
  @Local password: string = '';
  @Local busy: boolean = false;
  @Local errorMsg: string = '';
  // F64 (B02-1): 待同意服务条款弹窗 (updateTermsOfService 驱动; termsText 非空=显示)
  @Local termsId: string = '';
  @Local termsText: string = '';
  @Local termsBusy: boolean = false;

  // 国家选择
  @Local countries: CountryInfo[] = [];
  @Local selectedCountry: CountryInfo | null = null;
  @Local showCountrySelect: boolean = false;

  // 代理设置 (连点 5 次 "TGOH" 标题打开, tdesktop LogoClicks)
  @Local showProxy: boolean = false;
  @Local logoTaps: number = 0;
  private lastTapTime: number = 0;

  // 连接状态
  @Local connState: string = 'empty';
  // 连接条手动重连提示中 (点重试触发; 优先于状态文案, 3s 后恢复 — TGChatConnBar 同范式)
  @Local reconnecting: boolean = false;
  /** 重连提示恢复定时器 (aboutToDisappear 清理, 防销毁后回调写已卸载组件) */
  private reconnectTimer: number = -1;
  /** 返回钩子双保险重注册定时器 (aboutToAppear 排程下一帧重注册, aboutToDisappear 清理 —
   *  防御"页面销毁后定时器仍触发 register"这一唯一理论覆盖向量。清理不影响登出同帧交换的
   *  双保险: 该场景本页是 appear 不是 disappear, 定时器不会被清理) */
  private backRegTimer: number = -1;
  // 验证码类型提示
  @Local codeTypeHint: string = '';
  // 二维码登录
  @Local qrLink: string = '';
  @Local qrRequesting: boolean = false;
  // 新号注册
  @Local firstName: string = '';
  @Local lastName: string = '';

  private static readonly LOGO_TAP_COUNT: number = 5;
  private static readonly TAP_WINDOW_MS: number = 2500;
  // F64: 待同意条款监听 (updateTermsOfService 载荷; undefined=无待同意条款)
  private termsCb: (terms: Record<string, Object> | undefined) => void = () => {};
  // AuthFacade observe 返回的 unsubscribe 函数 (替代原 register/remove 回调模式)
  private unsubTerms: (() => void) | null = null;
  /** v3 契约 §2.1 返回栈: 登录页返回处理器 — 本页 aboutToAppear 向 BackDispatcher 注册登录态
   *  钩子 (查询经本处理器), 系统返回经 Index.onBackPress → Dispatcher.handle() 唯一入口回落:
   *  代理设置/国家选择 Sheet 优先关 (bindSheet 系统返回键优先自关, 本处理器为 Dispatcher 兜底
   *  [双入口防漏] 显式关闭并消费); 无 Sheet 则步进回退 (验证码/密码/二维码/注册 → 上一输入步);
   *  手机号首步无层不消费 → 落 EntryAbility 双击退出 (登录页为根页面)。服务条款弹窗为强制决策
   *  对话框 (须同意/拒绝, PCModal dismissible:false 同语义), 返回键消费但不关闭。 */
  private backHandler: LoginBackLayerHandler | null = null;
  /** 返回消费去抖时间戳: 双入口 (Index.onBackPress + EntryAbility.onBackPressed, 部分机型
   *  同按都到) 一次物理返回可能触发两次 handle → closeLayer 两次; 50ms 内第二次消费置空,
   *  防一次返回连退两步 (密码→验证码→手机号) 或"框架关 Sheet + 步进回退"过度消费。
   *  真实连按 ≥150ms, 不受影响; Sheet onDisappear/onClose 亦记录 (同步模块级
   *  lastLoginBackConsumedTs 镜像, 供 hasLoginBackLayer 查询门), 覆盖框架自关 Sheet 场景。 */
  private lastBackConsumedTs: number = 0;
  /** 组件已卸载: 在途 Promise (loadCountries/requestQrCode) 完成后不再写状态 */
  private destroyed: boolean = false;
  // 验证码重发倒计时定时器 (resendCooldown 每秒 -1, 归 0 后按钮可点; -1=未启动)
  private resendTimer: number = -1;
  /** 重发倒计时剩余秒数 (0=可重发; resendCode 成功后置 60s 逐秒递减) */
  @Local resendCooldown: number = 0;
  /** 重发请求在途标记 (防连点双发) */
  @Local resending: boolean = false;

  aboutToAppear(): void {
    // 授权阶段/连接状态由 SessionStore 驱动 (契约 §1.2): store 构造时已向 AuthFacade 订阅
    // 并立即回调当前值 (服务层持久订阅, 见 SessionStore.ets), 此处只读现值完成初始同步;
    // 后续变化由下方 @Monitor('sessionStore.*') 回流 syncStep / connState, 不再手动注册/退订
    this.syncStep();
    this.connState = this.sessionStore.connectionState;
    // F64: 待同意服务条款订阅 (updateTermsOfService; onTermsOfService 注册即回调当前待同意条款)
    this.termsCb = (terms: Record<string, Object> | undefined) => {
      this.applyTerms(terms);
    };
    this.unsubTerms = AuthFacade.get().observeTermsOfService(this.termsCb);
    // v3 契约 §2.1: 注册登录页返回处理器 (替代旧 BackRequested 总线订阅; 闭包直读 @Local
    // 现值, 无粘滞镜像, 页面销毁即注销): 有 Sheet 先关 Sheet, 否则步进回退, 首步放行双击退出
    const loginBackLayer: LoginBackLayerHandler = {
      hasLayer: (): boolean => this.termsText.length > 0 || this.showProxy || this.showCountrySelect || this.step > 0,
      closeLayer: (): boolean => {
        // 去抖: 双入口 (Index.onBackPress + EntryAbility.onBackPressed) 同一次物理返回的
        // 二次触发 → 消费不重复动作 (防一次返回连退两步 / 关 Sheet 后再步进回退)
        const now: number = Date.now();
        if (now - this.lastBackConsumedTs < 50) {
          return true;
        }
        // 服务条款强制决策框 (dismissible:false 同语义): 返回键消费但不关闭 (须同意/拒绝)
        if (this.termsText.length > 0) {
          this.lastBackConsumedTs = Date.now();
          return true;
        }
        if (this.showProxy) {
          this.showProxy = false;
          this.lastBackConsumedTs = Date.now();
          return true;
        }
        if (this.showCountrySelect) {
          this.showCountrySelect = false;
          this.lastBackConsumedTs = Date.now();
          return true;
        }
        // 步进回退 (无 MainWindow 场景由本页自身处理; 已接线经 Dispatcher L6 'closeSheet' 兜底)
        const stepped: boolean = this.stepBack();
        if (stepped) {
          this.lastBackConsumedTs = Date.now();
        }
        return stepped;
      },
    };
    this.backHandler = loginBackLayer;
    setLoginBackLayerHandler(loginBackLayer);
    // v3 契约 §2.1: 登录态 BackDispatcher 接线 — 登录页无 MainWindow, Dispatcher 未由主界面
    // 注册 (handle 直返 false → 系统返回直接落双击退出, 步进返回无从处理); 本页注册登录态
    // 查询/执行钩子, 使返回经唯一入口 (Index.onBackPress) 回落本页处理器。钩子为模块级函数
    // 间接 (loginQuerySnapshot/hasLoginBackLayer/closeLoginBackLayer), 不持本实例引用 —
    // 页面销毁后查询自然失效 (inert), 无粘滞; 注销仅清处理器, 不调 BackDispatcher.unregister()
    // (槽位由主界面挂载时 register 后写覆盖, 本页主动 unregister 会误清主界面钩子)
    const loginHooks: BackDispatcherHooks = {
      query: (): BackStateSnapshot => loginQuerySnapshot(),
      exec: (a: BackAction): void => {
        if (a === 'closeSheet') {
          closeLoginBackLayer();
        }
      },
    };
    BackDispatcher.register(loginHooks);
    // 双保险: 切号/登出时 MainWindow.aboutToDisappear 会 unregister 清空钩子槽, 若其晚于
    // 本页 aboutToAppear 执行则上述注册被清 → 下一帧重注册 (幂等; 主界面挂载时其 register
    // 后写覆盖, 二者互斥挂载不共存, 无竞争)。句柄存字段供 aboutToDisappear 清理 — 防
    // "本页已销毁后定时器仍触发 register 覆盖主界面钩子"的理论向量 (现实不可达: Index.ets
    // 路由下 MainWindow 挂载必然晚于登录完成 ≥ 数百 ms, 定时器早已触发; 清理纯防御)
    this.backRegTimer = setTimeout(() => { BackDispatcher.register(loginHooks); }, 0) as number;
    this.loadCountryList();
  }

  aboutToDisappear(): void {
    this.destroyed = true;
    // SessionStore 为进程级单例, 订阅不随页面销毁 (契约 §1.2 reset 不重订阅);
    // 仅退订本页自持的服务条款监听与注销返回处理器 (模块级 handler 清空后, 已注册的
    // Dispatcher 钩子经模块函数查询自然失效 inert, 不再触碰本实例)。
    // 注意: 此处禁止调 BackDispatcher.unregister() — 登录成功/切号时主界面随后挂载并
    // register 覆盖本页钩子; 若本页 unregister, 在"本页先销毁、主界面后挂载"的顺序下会
    // 误清主界面刚注册的钩子, 导致主界面返回键失效。
    setLoginBackLayerHandler(null);
    this.backHandler = null;
    // 清理返回钩子重注册定时器 (防御: 页面销毁后不再触发 register 覆盖后续接线;
    // 已触发的 clearTimeout 为无害 no-op — 登录成功场景定时器早已触发, 此清理仅防
    // "本页出现即销毁"极端帧序。登出同帧交换场景本页是 appear, 不经过本清理)
    if (this.backRegTimer >= 0) {
      clearTimeout(this.backRegTimer);
      this.backRegTimer = -1;
    }
    if (this.unsubTerms) { this.unsubTerms(); this.unsubTerms = null; }
    // 清理重发倒计时定时器, 避免组件卸载后继续写状态
    if (this.resendTimer >= 0) {
      clearInterval(this.resendTimer);
      this.resendTimer = -1;
    }
    // 清理重连提示恢复定时器, 防销毁后回调写已卸载组件
    if (this.reconnectTimer >= 0) {
      clearTimeout(this.reconnectTimer);
      this.reconnectTimer = -1;
    }
  }

  async loadCountryList(): Promise<void> {
    try {
      // getHostContext 取宿主 Context 供 loadCountries 经 resourceManager 读 rawfile 国家表
    // (仅资源读取, 不涉及能力拉起; 组件内经 UIContext 取宿主上下文 — 官方建议, 替代全局 getContext)
    const list: CountryInfo[] = await loadCountries(this.getUIContext().getHostContext() as common.Context);
      if (this.destroyed) return;   // 组件已卸载, 不再写状态
      this.countries = list;
      // P2 (028): 系统区域探测替代硬编码 'CN' — i18n.System.getSystemRegion() 返回系统地区码
      // (大写 ISO 3166-1 alpha-2, 如 "CN"/"US", 与国家表 countries.txt iso 列格式一致);
      // 官方建议 (js-apis-i18n.md:4784): 顶层 i18n.getSystemRegion() 自 API 9 废弃,
      // 改用 i18n.System.getSystemRegion() (9+ static, @kit.LocalizationKit 导出;
      // PhoneFormat.ets:2285 同款);
      // 陷阱: 同步接口极端场景可能抛异常 (如服务未就绪), 须 try/catch 兜底回退 'CN';
      // 未命中国家表时沿用下方原有回退逻辑 (列表首项), 不额外兜底
      let sysRegion: string = 'CN';
      try {
        sysRegion = i18n.System.getSystemRegion();
      } catch (e) {
        // 取系统区域失败: 回退默认 'CN' (与旧行为一致)
      }
      for (let i = 0; i < this.countries.length; i++) {
        if (this.countries[i].iso === sysRegion) {
          this.selectedCountry = this.countries[i];
          return;
        }
      }
      if (this.countries.length > 0) {
        this.selectedCountry = this.countries[0];
      }
    } catch (e) {
      // 加载失败不影响登录
    }
  }

  /** SessionStore 授权阶段变化 → 步骤卡 (契约 §1.2 / REFERENCE §3.1 ③)。
   *  authState/authCodeType/qrLink 由 store 在一次事件内连续写入; 三者任一变化都重跑
   *  syncStep 兜底 (monitor 同值不触发, 其余字段变化补上), 读取值始终取 store 最新。 */
  @Monitor('sessionStore.authState')
  private onAuthStateChanged(): void {
    this.syncStep();
  }

  @Monitor('sessionStore.authCodeType')
  private onCodeTypeChanged(): void {
    this.syncStep();
  }

  @Monitor('sessionStore.qrLink')
  private onQrLinkChanged(): void {
    this.syncStep();
  }

  /** SessionStore 连接状态变化 → 连接条文案 */
  @Monitor('sessionStore.connectionState')
  private onConnectionStateChanged(): void {
    this.connState = this.sessionStore.connectionState;
  }

  /** 授权阶段 → 步骤。数据源为 SessionStore (code_info/link 已在 store 内消化为标量)。 */
  private syncStep(): void {
    const state: TDAuthState = this.sessionStore.authState;
    if (state === TDAuthState.WaitPhoneNumber) {
      this.step = 0;
    } else if (state === TDAuthState.WaitCode) {
      this.step = 1;
      this.codeTypeHint = this.hintFromCodeType(this.sessionStore.authCodeType);
    } else if (state === TDAuthState.WaitPassword) {
      this.step = 2;
    } else if (state === TDAuthState.WaitOtherDeviceConfirmation) {
      this.step = 3;
      this.qrLink = this.sessionStore.qrLink;
      if (this.qrLink.length > 0) {
        this.errorMsg = '';
        this.qrRequesting = false;
      }
    } else if (state === TDAuthState.WaitRegistration) {
      this.step = 4;
    }
  }

  /** 验证码类型 '@type' → 本地化提示文案 (类型消化在 SessionStore, 文案本地化留在 UI) */
  private hintFromCodeType(t: string): string {
    if (t === 'authenticationCodeTypeSms') return rs('login_code_sms', '验证码已发送到手机短信');
    if (t === 'authenticationCodeTypeCall') return rs('login_code_call', '将收到电话来电，请接听后输入最后几位数字');
    if (t === 'authenticationCodeTypeMissedCall') return rs('login_code_missed_call', '将收到未接来电，请用号码最后两位作为验证码');
    if (t === 'authenticationCodeTypeTelegramMessage') return rs('login_code_telegram_device', '验证码已发送到您的 Telegram 其他设备');
    if (t === 'authenticationCodeTypeFragment') return rs('login_code_fragment', '验证码已发送到 Fragment 匿名号码');
    return '';
  }

  private connHint(): string {
    // 手动重连提示优先 (点击后 3s 内显示, 见 retryConnection)
    if (this.reconnecting) return rs('conn_reconnecting', '正在重连…');
    if (this.connState === 'connecting' || this.connState === 'updating') return rs('login_connecting_server', '正在连接服务器…');
    if (this.connState === 'waiting') return rs('waiting_network', '等待网络…');
    return '';
  }

  /** 连接条手动重连 (REFERENCE §3.1: 点重试走服务层探活, 不在 UI 自造 help.getConfig)。
   *  与 TGChatConnBar.manualReconnect 同范式: ChatFacade.setNetworkTypeOther
   *  (setNetworkType, td_api.tl:15601 — 官方语义即强制重开全部网络连接, 即手动重连;
   *  不用 send('close'): close 后客户端进 Closed, 全仓无重建逻辑 → 假死)。
   *  3s 后连接未恢复则恢复原文案, 允许再次点击; TDLib 重连成功时
   *  updateConnectionState 经 AuthFacade 回流刷新 connState。 */
  private retryConnection(): void {
    this.reconnecting = true;
    if (this.reconnectTimer >= 0) {
      clearTimeout(this.reconnectTimer);
    }
    this.reconnectTimer = setTimeout(() => { this.reconnecting = false; }, 3000) as number;
    ChatFacade.get().setNetworkTypeOther().catch(() => {
      // 请求失败 (引擎未加载/发送异常): 恢复原文案, 不阻塞 TDLib 自身自动重连
      this.reconnecting = false;
    });
  }

  private proxyHint(): string {
    const c = AppConfig.getInstance();
    const mode = c.getPreference('proxy_mode', 'disabled') as string;
    if (mode === 'custom' || mode === 'auto') {
      const idx = Number(c.getPreference('proxy_active_index', '-1'));
      const raw = c.getPreference('proxy_list_v2', '[]') as string;
      try {
        const arr = JSON.parse(raw) as TDLibProxyItem[];
        const item = idx >= 0 && idx < arr.length ? arr[idx] : undefined;
        if (item !== undefined && item.host.length > 0) {
          const ptype: string = item.type === 'MTProto' ? 'MTProto' : 'SOCKS5';
          return rs('proxy_hint', '代理: ' + item.host + ':' + String(item.port) + ' (' + ptype + ')',
            item.host, item.port, ptype);
        }
      } catch (e) {
        // ignore
      }
    }
    return rs('proxy_direct', '直连');
  }

  fmtErr(e: Object): string {
    const s = JSON.stringify(e);
    if (s !== undefined) {
      try {
        const obj = JSON.parse(s) as Record<string, Object>;
        const code = obj['code'] as number;
        const msg = obj['message'] as string;
        // 超时判定: 优先错误码 TD_TIMEOUT_CODE (错误消息已资源化, 随语言变化不可作判定依据);
        // 文案子串保留为兜底 (无错误码的异常路径仍按旧文案识别)
        const isTimeout: boolean = code === TD_TIMEOUT_CODE ||
          (msg !== undefined && (msg.indexOf('超时') >= 0 || msg.indexOf('Timeout') >= 0));
        if (isTimeout) {
          const ph = this.proxyHint();
          return rs('login_timeout_hint', '连接超时\n当前: ' + ph + '\n请确认代理软件已开启, 或连点 5 次 TGOH 图标打开连接设置', ph);
        }
        if (msg !== undefined && msg.length > 0) {
          return msg;
        }
      } catch (e2) {
        // fallthrough
      }
    }
    return s === undefined ? rs('login_unknown_error', '未知错误') : s;
  }

  /** 打开外部浏览器 (登录页条款/隐私政策链接, 官方客户端同款)。
   *  §3.12/§10.1: 链接跳转经 IntentRouter 单入口 (UI 层禁止直接 startAbility); http/https →
   *  WantHost.openLink (App Linking + 隐式 Want 兜底); 无匹配应用时 route 返回 handled=false,
   *  调用方 toast 提示 (R37 FIX-03: 静默 → 用户可见提示, 复用 shared_open_link_failed,
   *  同 MessageRowContent.ets:504 openExternalUrl 双失败路径) */
  private async openUrl(url: string): Promise<void> {
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    try {
      const result = await IntentRouter.getInstance().route(url, { context: ctx, from: 'other' });
      if (!result.handled) {
        // 系统无浏览器/无匹配应用: 明示失败而非静默 (对齐本文件 :394/:502 showToast 范式)
        this.getUIContext().getPromptAction().showToast({
          message: rs('shared_open_link_failed', '无法打开链接'),
        });
      }
    } catch (e) {
      // 同步异常兜底 (取 HostContext 失败等), 提示与 Promise reject 路径一致
      this.getUIContext().getPromptAction().showToast({
        message: rs('shared_open_link_failed', '无法打开链接'),
      });
    }
  }

  async submitPhone(): Promise<void> {
    // busy 防重入: 按钮已 isDisabled, 但键盘回车 (LoginPhoneStep onSubmitText 已惰性) /
    // 其它回调路径仍可达 — 在途请求未返回时直接忽略, 防二次 sendPhoneNumber
    if (this.busy) return;
    let fullPhone: string;
    if (this.selectedCountry !== null) {
      const local: string = this.phone.replace(/[^0-9]/g, '');
      if (local.length < 3) {
        this.errorMsg = rs('login_phone_invalid', '请输入正确的手机号');
        return;
      }
      fullPhone = this.selectedCountry.fullCode + local;
    } else {
      if (this.phone.length < 5) {
        this.errorMsg = rs('login_phone_country_required', '请选择国家并输入手机号');
        return;
      }
      fullPhone = this.phone;
    }
    this.busy = true;
    this.errorMsg = '';
    try {
      await AuthFacade.get().sendPhoneNumber(fullPhone);
      this.step = 1;
    } catch (e) {
      this.errorMsg = this.fmtErr(e as Object);
    } finally {
      this.busy = false;
    }
  }

  async submitCode(): Promise<void> {
    // busy 防重入: LoginCodeStep onSubmitText 直调 onSubmit (键盘回车), 在途时忽略
    if (this.busy) return;
    if (this.code.length === 0) {
      this.errorMsg = rs('login_code_required', '请输入验证码');
      return;
    }
    this.busy = true;
    this.errorMsg = '';
    try {
      await AuthFacade.get().sendCode(this.code);
    } catch (e) {
      this.errorMsg = this.fmtErr(e as Object);
    } finally {
      this.busy = false;
    }
  }

  /** 重发验证码 (resendAuthenticationCode, td_api.tl:17150; 仅 WaitCode 态可调)。
   *  服务端限频 60s, 成功后启动 60s 倒计时; 失败按错误码 toast (FLOOD_WAIT 取 retry_after)。 */
  async resendCode(): Promise<void> {
    if (this.resending || this.resendCooldown > 0) return;
    if (this.sessionStore.authState !== TDAuthState.WaitCode) return;
    this.resending = true;
    this.errorMsg = '';
    try {
      await AuthFacade.get().resendCode();
      // 成功: 启动 60s 倒计时 (服务端限频窗口); syncStep 据 updateAuthorizationState
      // 附带的 code_info 刷新 codeTypeHint (TDLib 重发后推 WaitCode + 新 code_info)
      this.startResendCooldown(60);
      this.getUIContext().getPromptAction().showToast({ message: rs('login_code_resent', '验证码已重新发送') });
    } catch (e) {
      this.errorMsg = this.fmtErr(e as Object);
    } finally {
      this.resending = false;
    }
  }

  /** 启动重发倒计时 (秒); 复用前先清旧定时器, 避免多计时器叠加。 */
  private startResendCooldown(seconds: number): void {
    if (this.resendTimer >= 0) {
      clearInterval(this.resendTimer);
      this.resendTimer = -1;
    }
    this.resendCooldown = seconds;
    this.resendTimer = setInterval(() => {
      if (this.destroyed) {
        if (this.resendTimer >= 0) {
          clearInterval(this.resendTimer);
          this.resendTimer = -1;
        }
        return;
      }
      this.resendCooldown = this.resendCooldown - 1;
      if (this.resendCooldown <= 0) {
        this.resendCooldown = 0;
        if (this.resendTimer >= 0) {
          clearInterval(this.resendTimer);
          this.resendTimer = -1;
        }
      }
    }, 1000);
  }

  async submitPassword(): Promise<void> {
    // busy 防重入: LoginPasswordStep onSubmitText 直调 onSubmit (键盘回车), 在途时忽略
    if (this.busy) return;
    if (this.password.length === 0) {
      this.errorMsg = rs('login_password_required', '请输入两步验证密码');
      return;
    }
    this.busy = true;
    this.errorMsg = '';
    try {
      await AuthFacade.get().sendPassword(this.password);
    } catch (e) {
      this.errorMsg = this.fmtErr(e as Object);
    } finally {
      this.busy = false;
    }
  }

  async submitRegistration(): Promise<void> {
    // busy 防重入: LoginRegisterStep onSubmitText 直调 onSubmit (键盘回车), 在途时忽略
    if (this.busy) return;
    const fn = this.firstName.trim();
    if (fn.length === 0) {
      this.errorMsg = rs('login_name_required', '请输入名字');
      return;
    }
    this.busy = true;
    this.errorMsg = '';
    try {
      await AuthFacade.get().signUp(fn, this.lastName.trim());
    } catch (e) {
      this.errorMsg = this.fmtErr(e as Object);
    } finally {
      this.busy = false;
    }
  }

  private async startQrLogin(): Promise<void> {
    if (this.qrRequesting) return;
    this.qrRequesting = true;
    this.errorMsg = '';
    if (this.sessionStore.authState === TDAuthState.WaitOtherDeviceConfirmation) {
      // 已处于二维码确认态: TDLib 自带 30s 自动刷新 link, 直接用 store 内最新值
      const link: string = this.sessionStore.qrLink;
      if (link.length > 0) {
        this.qrLink = link;
        this.step = 3;
        this.qrRequesting = false;
        return;
      }
    }
    this.qrLink = '';
    this.step = 3;
    let lastErr: Object | null = null;
    for (let attempt = 0; attempt < 3; attempt++) {
      try {
        await AuthFacade.get().requestQrCode();
        if (this.destroyed) return;   // 组件已卸载, 不再写状态
        this.qrRequesting = false;
        return;
      } catch (e) {
        lastErr = e as Object;
        if (attempt < 2) {
          await new Promise<void>((resolve) => { setTimeout(() => { resolve(); }, 2000); });
          if (this.destroyed) return;
        }
      }
    }
    if (this.destroyed) return;
    this.qrRequesting = false;
    // 在途获取失败时用户已退回手机号步骤 (step≠3): 过期失败信息不覆盖当前步骤提示
    // (QR 重试链最长 ~6s, 期间用户可能已 backToPhone 并重新提交手机号)
    if (this.step === 3) {
      const hint = this.fmtErr(lastErr as Object);
      this.errorMsg = rs('login_qr_fetch_failed', '获取二维码失败: ' + hint + '\n请检查网络/代理后点击"重新获取"', hint);
    }
  }

  private onLogoTap(): void {
    const now = Date.now();
    if (now - this.lastTapTime > LoginScreen.TAP_WINDOW_MS) {
      this.logoTaps = 0;
    }
    this.lastTapTime = now;
    this.logoTaps = this.logoTaps + 1;
    if (this.logoTaps >= LoginScreen.LOGO_TAP_COUNT) {
      this.logoTaps = 0;
      this.showProxy = true;
      this.getUIContext().getPromptAction().showToast({ message: rs('conn_settings', '连接设置') });
    }
  }

  /** 国家选择 Sheet 承载 (契约 §2.1.A: 弹层统一 bindSheet; 手机 detents 半屏/全屏,
   *  平板/2in1 CENTER 居中固定宽 380vp — 判定同 MainWindowWidthSync forceSingleColumn
   *  惯例 deviceType === 'phone'); showClose/dragBar true; onDisappear 复位 (坑 #12)。
   *  面板内状态 (searchQuery/hoveredKey) 由 CountrySelectPanel aboutToAppear 复位。
   *  onDisappear 同时记录返回消费时刻 (lastBackConsumedTs 实例 + lastLoginBackConsumedTs
   *  模块级镜像): 框架自关 Sheet (系统返回键优先自关) 后 50ms 内的 Dispatcher 兜底调用
   *  不再步进回退 — 防"关 Sheet + 退一步"过度消费; 模块级镜像供 hasLoginBackLayer 查询门
   *  (L6 sheetOpen) 在"框架先关 Sheet、onBackPress 后到"的双入口机型上仍报有层 → 消费,
   *  防误弹双击退出 (实例级去抖仅覆盖 closeLayer 被调到的路径, 查询门看不到实例字段)。 */
  private countrySheetOptions(): SheetOptions {
    // deviceInfo 读取防御 (惯例同 EntryAbility.ets:709 / MainWindowWidthSync.ets:87):
    // 登录页为冷启动根页面, 读取异常回退手机形态 (detents 底部弹, 全形态可用)
    let isPhone: boolean = true;
    try {
      isPhone = deviceInfo.deviceType === 'phone';
    } catch (e) {
      // 读取失败 (异常环境): 回退手机形态
    }
    if (isPhone) {
      return {
        detents: [SheetSize.MEDIUM, SheetSize.LARGE],
        showClose: true,
        dragBar: true,
        onDisappear: (): void => {
          this.showCountrySelect = false;
          // 实例 + 模块级双写: 模块级镜像供 hasLoginBackLayer 查询门 (L6 sheetOpen) 在
          // "框架先关 Sheet、onBackPress 后到"的双入口机型上仍报有层 → 消费, 防误弹双击退出
          this.lastBackConsumedTs = Date.now();
          lastLoginBackConsumedTs = Date.now();
        },
      };
    }
    return {
      preferType: SheetType.CENTER,
      width: 380,
      height: '85%',
      showClose: true,
      dragBar: true,
      onDisappear: (): void => {
        this.showCountrySelect = false;
        // 实例 + 模块级双写 (同手机分支, 见上)
        this.lastBackConsumedTs = Date.now();
        lastLoginBackConsumedTs = Date.now();
      },
    };
  }

  @Builder
  countrySheetBuilder() {
    CountrySelectPanel({
      allCountries: this.countries,
      onSelect: (c: CountryInfo) => {
        this.selectedCountry = c;
        this.showCountrySelect = false;
      },
      onClose: () => {
        this.showCountrySelect = false;
      }
    })
  }

  @Builder
  stepCard() {
    Column() {
      if (this.step === 0) {
        LoginPhoneStep({
          phone: this.phone,
          busy: this.busy,
          selectedCountry: this.selectedCountry,
          // R38 FIX-01: 输入渐进格式化 (格式串由 @tgoh/core PhoneFormat 按所选国家规则生成,
          // 提交侧 strip 数字后拼国家码不受影响; 光标无保持, 编辑中间字符时光标回末尾)
          onPhoneChange: (v: string) => {
            this.phone = formatPhoneNumber(v, this.selectedCountry !== null ? this.selectedCountry.iso : '');
          },
          onSelectCountry: () => { this.showCountrySelect = true; },
          onSubmit: () => { this.submitPhone(); },
          onQrLogin: () => { this.startQrLogin(); },
          onOpenUrl: (url: string) => { this.openUrl(url); },
        })
      } else if (this.step === 1) {
        LoginCodeStep({
          code: this.code,
          busy: this.busy,
          codeTypeHint: this.codeTypeHint,
          resending: this.resending,
          resendCooldown: this.resendCooldown,
          onCodeChange: (v: string) => { this.code = v; },
          onSubmit: () => { this.submitCode(); },
          onResend: () => { this.resendCode(); },
        })
      } else if (this.step === 2) {
        LoginPasswordStep({
          password: this.password,
          busy: this.busy,
          onPasswordChange: (v: string) => { this.password = v; },
          onSubmit: () => { this.submitPassword(); },
        })
      } else if (this.step === 3) {
        LoginQrStep({
          qrLink: this.qrLink,
          qrRequesting: this.qrRequesting,
          onRefresh: () => { this.refreshQr(); },
          onBackToPhone: () => { this.backToPhone(); },
        })
      } else if (this.step === 4) {
        LoginRegisterStep({
          firstName: this.firstName,
          lastName: this.lastName,
          busy: this.busy,
          onFirstNameChange: (v: string) => { this.firstName = v; },
          onLastNameChange: (v: string) => { this.lastName = v; },
          onSubmit: () => { this.submitRegistration(); },
        })
      }
      if (this.errorMsg.length > 0) {
        Text(this.errorMsg)
          .fontSize(12)
          .fontColor(ThemeManager.instance.colors.danger)
          .width('100%')
          .margin({ top: 10 })
      }
    }
    .width('92%')
    .constraintSize({ maxWidth: 360 })
    .padding(24)
    .borderRadius(ThemeMetrics.RADIUS_L)
    .backgroundColor(ThemeManager.instance.colors.surfaceElevated)
    .shadow({ radius: 24, color: ThemeManager.instance.colors.shadow, offsetY: 4 })
  }

  // 二维码刷新: 已是"其他设备确认"态时 tdlib 自动刷新链接, 仅提示; 否则重新发起获取
  private refreshQr(): void {
    if (this.sessionStore.authState === TDAuthState.WaitOtherDeviceConfirmation) {
      this.getUIContext().getPromptAction().showToast({ message: rs('qr_auto_refresh_30s', '二维码每 30 秒自动刷新，请用最新二维码扫码') });
      return;
    }
    this.startQrLogin();
  }

  // 返回手机号登录: 清空二维码相关状态
  private backToPhone(): void {
    this.step = 0;
    this.qrLink = '';
    this.errorMsg = '';
  }

  /** 登录步进回退 (v3 契约 §2.1 / UI §6: 登录页无 MainWindow 时步进返回由本页自身处理;
   *  已接线时经 Dispatcher L6 'closeSheet' 兜底到本方法):
   *  验证码(1)→手机号(0); 两步密码(2)→验证码(1); 二维码(3)→手机号(0) (同 backToPhone);
   *  注册(4)→验证码(1) (上一输入步); 手机号首步(0) 无步进可退 → false (放行 EntryAbility
   *  双击退出"再按一次退出")。在途提交 (busy) 期间消费不动作, 防提交回调 (submitCode/
   *  submitPassword 完成时 syncStep 按 authState 回流) 与步进回退打架 — 状态机保护。 */
  private stepBack(): boolean {
    if (this.busy) return true;
    if (this.step === 1) {
      this.step = 0;
      this.errorMsg = '';
      return true;
    }
    if (this.step === 2) {
      this.step = 1;
      this.errorMsg = '';
      return true;
    }
    if (this.step === 3) {
      this.backToPhone();
      return true;
    }
    if (this.step === 4) {
      this.step = 1;
      this.errorMsg = '';
      return true;
    }
    return false;
  }

  /** F64 (B02-1): 应用待同意条款载荷 (updateTermsOfService 事件原文, undefined=清空)。
   *  载荷: terms_of_service_id:string + terms_of_service:termsOfService
   *  {text:formattedText, min_user_age, show_popup} (td_api.tl:10863/180);
   *  条款正文取 formattedText.text (tl:117)。空正文 (payload 占位/已清空) 不弹窗。 */
  private applyTerms(terms: Record<string, Object> | undefined): void {
    if (!terms) {
      this.termsId = '';
      this.termsText = '';
      return;
    }
    const tos = terms['terms_of_service'] as Record<string, Object> | undefined;
    const text = tos ? (tos['text'] as Record<string, Object> | undefined) : undefined;
    const body = text ? (text['text'] as string) : '';
    if (body === undefined || body.length === 0) {
      // 空条款事件 (如 acceptTermsOfService 后服务端重推的占位) 不弹窗, 保持现状
      return;
    }
    this.termsId = (terms['terms_of_service_id'] as string) || '';
    this.termsText = body;
  }

  /** F64: 同意服务条款 (acceptTermsOfService; 成功后清空弹窗, TDLib 侧清除待同意条款) */
  private async acceptTerms(): Promise<void> {
    if (this.termsBusy || this.termsId.length === 0) return;
    this.termsBusy = true;
    try {
      await AuthFacade.get().acceptTermsOfService(this.termsId);
      this.termsId = '';
      this.termsText = '';
    } catch (e) {
      this.errorMsg = this.fmtErr(e as Object);
    } finally {
      this.termsBusy = false;
    }
  }

  /** F64: 拒绝服务条款 → 退出登录流。
   *  官方语义 (td_api.tl:10863 事件文档): 拒绝须调 deleteAccount 且 reason="Decline ToS update"
   *  (TDLib AuthManager.cpp:963-981; 未开 2FA 时 password 传空串)。成功后 TDLib 销毁授权密钥
   *  进入 Closed; 无论删除请求成败 (离线等), 都清除本地数据回到全新登录页 (同 logout 回退链)。 */
  private async declineTerms(): Promise<void> {
    if (this.termsBusy) return;
    this.termsBusy = true;
    this.termsId = '';
    this.termsText = '';
    try {
      await AuthFacade.get().deleteAccount('Decline ToS update', '');
    } catch (e) {
      this.errorMsg = this.fmtErr(e as Object);
    } finally {
      this.termsBusy = false;
    }
    // 退出登录流: 清除本地数据 (close+删库+重建客户端 → 授权回到 WaitPhoneNumber)
    AuthFacade.get().clearLocalData();
  }

  build() {
    Stack() {
      Column() {
        // 品牌区
        Image($r('app.media.ic_launcher'))
          .width(88)
          .height(88)
          // sourceSize: 官方语义 — 解码分辨率上限, 内存按解码尺寸计; 品牌图标按显示 2x 解码
          .sourceSize({ width: 176, height: 176 })
          .borderRadius(22)
          .margin({ bottom: 14 })
          .onClick(() => {
            this.onLogoTap();
          })
        Text('TGOH')
          .fontSize(30)
          .fontWeight(FontWeight.Bold)
          .fontColor(ThemeManager.instance.colors.primary)
          .margin({ bottom: 4 })
          .onClick(() => {
            this.onLogoTap();
          })

        if (this.connHint().length > 0) {
          Text(this.connHint())
            .fontSize(11)
            .fontColor(ThemeManager.instance.colors.warning)
            .margin({ bottom: 20 })
            // 连接条点重试: 走服务层 (ChatFacade.setNetworkTypeOther) — REFERENCE §3.1
            .onClick(() => { this.retryConnection(); })
        }

        Text(this.proxyHint())
          .fontSize(11)
          .fontColor(ThemeManager.instance.colors.textTertiary)
          .margin({ bottom: 16 })

        this.stepCard()

        Text(rs('third_party_disclaimer', '第三方客户端，与 Telegram 官方无关'))
          .fontSize(11)
          .fontColor(ThemeManager.instance.colors.textTertiary)
          .margin({ top: 16 })
      }
      .width('100%')
      .height('100%')
      .justifyContent(FlexAlign.Center)
      .backgroundColor(ThemeManager.instance.colors.background)

      // 代理设置 (连点 5 次 TGOH 标题打开): ProxySettingsPanel 挂载即自弹窗口级 bindSheet
      // (契约 §2.1.A, 手机/平板都可见; 关闭 → 其 onDisappear → onClose → 复位 showProxy;
      // 记录返回消费时刻 (实例 + 模块级镜像), 防框架自关 Sheet 后 Dispatcher 兜底再步进
      // 回退 / 误弹双击退出)
      if (this.showProxy) {
        ProxySettingsPanel({
          onClose: () => {
            this.showProxy = false;
            // 实例 + 模块级双写 (同 countrySheetOptions.onDisappear 语义, 见上方注释)
            this.lastBackConsumedTs = Date.now();
            lastLoginBackConsumedTs = Date.now();
          }
        })
      }

      // F64 (B02-1): 待同意服务条款弹窗 (updateTermsOfService 驱动; 同意 → acceptTermsOfService,
      // 拒绝 → deleteAccount("Decline ToS update") + 清除本地数据退出登录流)
      // 保留自绘强制决策框 (非 Sheet): 语义为「遮罩不可点/返回键不关」的强制决策对话框,
      // bindSheet 无法表达 (系统返回键必关 Sheet); 与 R53-020 P2 收敛方向 (PCModal
      // dismissible:false) 一致, 待 PCModal.ets 支持 dismissible 后收敛复用, 不新增其它弹层实现
      if (this.termsText.length > 0) {
        Stack() {
          Column()
            .width('100%')
            .height('100%')
            .backgroundColor(ThemeManager.instance.colors.scrim)
            // 进出场动画: 遮罩 180ms 淡入 — PCModal.ets:55 同款 (TransitionEffect 在父级
            // if 挂载/卸载时自动播放入场/退场, 无需手动 animateTo)
            .transition(TransitionEffect.OPACITY.animation({ duration: 180, curve: Curve.EaseOut }))
          Column() {
            Text(rs('tos_title', '服务条款'))
              .fontSize(16)
              .fontWeight(FontWeight.Medium)
              .fontColor(ThemeManager.instance.colors.textPrimary)
              .width('100%')
              .margin({ bottom: 10 })
            // 条款正文 (formattedText.text; 超长可滚动, 与 PCModal 弹窗内容区同范式)
            Scroll() {
              Text(this.termsText)
                .fontSize(13)
                .fontColor(ThemeManager.instance.colors.textSecondary)
                .width('100%')
                .textAlign(TextAlign.Start)
            }
            .width('100%')
            .constraintSize({ maxHeight: 300 })
            .margin({ bottom: 16 })
            TGButton({
              label: this.termsBusy ? rs('please_wait', '请稍候…') : rs('tos_accept', '同意并继续'),
              btnType: TGButtonType.Primary,
              isDisabled: this.termsBusy,
              onTap: () => {
                this.acceptTerms();
              },
            })
              .width('100%')
            TGButton({
              label: rs('tos_decline', '拒绝'),
              btnType: TGButtonType.Secondary,
              isDisabled: this.termsBusy,
              onTap: () => {
                this.declineTerms();
              },
            })
              .width('100%')
              .margin({ top: 8 })
          }
          .width('92%')
          .constraintSize({ maxWidth: 380 })
          .padding(24)
          .borderRadius(ThemeMetrics.RADIUS_L)
          .backgroundColor(ThemeManager.instance.colors.surfaceElevated)
          .shadow({ radius: 32, color: ThemeManager.instance.colors.shadow })
          // 卡片进出场动画: 300ms 中心缩放 + 淡入 — PCModal.ets:104 同款 (与遮罩 180ms
          // 组合出"遮罩先淡入、卡片再缩放浮现"层次)
          .transition(TransitionEffect.scale({ x: 0.92, y: 0.92 }).combine(TransitionEffect.OPACITY).animation({ duration: 300, curve: Curve.EaseOut }))
        }
        .width('100%')
        .height('100%')
        .position({ x: 0, y: 0 })
        // 无障碍对话框语义: 整模态合并为单个可聚焦组, 防读屏焦点落入背景登录内容;
        // DIALOG 角色播报"对话框" — PCModal.ets:129-130 同款
        .accessibilityGroup(true)
        .accessibilityRole(AccessibilityRoleType.DIALOG)
      }
    }
    .width('100%')
    .height('100%')
    // 国家选择 Sheet (契约 §2.1.A/REFERENCE §3.1: 弹层统一 bindSheet — 手机 detents
    // 半屏/全屏, 平板/2in1 CENTER 居中固定宽; 系统遮罩/下滑/✕/返回键关闭经 $$ 双向
    // 绑定回写 showCountrySelect, onDisappear 复位双保险)
    .bindSheet($$this.showCountrySelect, this.countrySheetBuilder(), this.countrySheetOptions())
  }
}

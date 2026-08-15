import { Haptics } from '@tgoh/core';

/**
 * WebApp/Mini App JS Bridge — window.Telegram.WebApp 最小集注入脚本
 * (自 WebAppPanel 拆出, 页面 onPageEnd 后经 runJavaScript 注入)
 *
 * buildWebAppBridgeJs(initData): 用调用方缓存的原始 tgWebAppData 构造注入脚本 —
 * SPA 导航/重载后 location.hash 可能变化或丢失, 不再每次现场解析 (WebAppPanel 首次加载时缓存)。
 * initData 为空时回退解析当前 hash (兼容未带 tgWebAppData 的 URL)。
 *
 * initData 常驻契约 (F13 并行): javaScriptProxy 注册的 WebAppNativeBridge (name = WEBAPP_PROXY_NAME,
 * 即 window.TGOt) 持有 initData, 注入脚本优先经 getInitData() 读取 — 页面加载自动注入到所有框架,
 * SPA 导航/重载后桥仍在, 不依赖 onPageEnd 注入时序。
 *
 * 事件/按钮桥接 (P1 全量交付, 含 MainButton 颜色字段):
 *  - 事件注册表 onEvent(name, cb) / offEvent(name, cb), native 侧点击经
 *    window.__tgohEmit(name) 分发 (WebAppPanel 经 runJavaScript 调用)
 *  - MainButton 方法化: setText/setColor/setTextColor/setActive/setProgress/show/hide/onClick(cb),
 *    每次状态变更经 window.TGOt.onMainButton(text, visible, active, progress, color, textColor)
 *    同步 native 面板 — setColor/setTextColor 未设置 (空串) 时面板兜底 pc_accent/pc_selected_text
 *  - BackButton show()/hide()/onClick(cb), 显隐经 window.TGOt.onBackButton(visible) 同步 native
 *  - onClick(cb) 与 onEvent('mainButtonClicked'/'backButtonClicked') 共用同一注册表双注册,
 *    native 点击只需 emit 一次事件, 两路回调都可达; MainButton/BackButton.onClick 均先
 *    offEvent 清空旧注册再登记, 替换语义防框架重复挂载后回调累积 (BackButton 与 MainButton 对齐)
 *
 * HapticFeedback: notificationOccurred/impactOccurred/selectionChanged 在 JS 侧归一化为
 * light/medium/heavy, 经 TGOt.triggerHaptic 回投 native → Haptics 轻/中/重 (受 vibrateEnabled 总开关)
 * themeParams: 从 initData.themeParams 字段 (URL 编码 JSON) 解析, 字段缺失时保持空对象
 * close(): bot 主动关闭 (E12 O1, 支付完成/主动关) — 经 TGOt.requestClose 上抛面板层
 * closePanel(); 与 BackDispatcher 第 5 层系统返回语义区分: close 是 bot 主动关, 不触发
 * backward/backButtonClicked, 直接收起面板; 不做确认弹窗, 对齐 WebApp 规范
 *
 * 38-6 游戏分享事件 (FIX-38-6, Android TelegramWebviewProxy/WebviewActivity 同款协议):
 *  - 注入 window.TelegramGameProxy.postEvent(eventName, eventData) — 旧版 HTML5 游戏协议入口,
 *    游戏页请求分享时调用: 'share_game' = 分享游戏, 'share_score' = 分享得分;
 *    本端仅取事件名转发 native (TGOt.onGameEvent), eventData 内容不参与 (兼容 Android String 签名)
 *  - buildTgShareScoreHash/appendTgShareScoreHash: 构造 tgShareScoreUrl 回跳 hash (Android
 *    openGameInBrowser 同款): 面板打开游戏页时追加 #tgShareScoreUrl=tgb%3A%2F%2Fshare_game_score
 *    %3Fhash%3D<20位随机字母>, 游戏页读取该 hash, 玩家点"分享得分"时导航回跳 tgb://share_game_score
 *    → 面板 onLoadIntercept 拦截并转发为 share_score 事件 (双通道, 不依赖游戏页调用 postEvent)
 *
 * 远期增强 (P2, 需 openWebApp td_api + 回调处理):
 *  - webAppDataReceived 事件处理
 */

/** 构造 window.Telegram.WebApp 最小集注入脚本; initData = 原始 tgWebAppData 参数 (已解码) */
export function buildWebAppBridgeJs(initData: string): string {
  return `
(function() {
  var initData = ${JSON.stringify(initData)};
  // 优先原生桥常驻 initData (javaScriptProxy name=TGOt; SPA 导航/重载后桥数据仍有效)
  try {
    if (window.TGOt && typeof window.TGOt.getInitData === 'function') {
      var bridged = window.TGOt.getInitData();
      if (bridged) { initData = bridged; }
    }
  } catch (e) {}
  if (!initData) {
    var params = {};
    try {
      var hash = window.location.hash.substring(1);
      hash.split('&').forEach(function(pair) {
        var kv = pair.split('=');
        if (kv.length === 2) {
          params[decodeURIComponent(kv[0])] = decodeURIComponent(kv[1]);
        }
      });
    } catch(e) {}
    initData = params.tgWebAppData || '';
  }

  var initDataUnsafe = {};
  try {
    initData.split('&').forEach(function(p) {
      var kv = p.split('=');
      if (kv.length === 2) {
        initDataUnsafe[decodeURIComponent(kv[0])] = decodeURIComponent(kv[1]);
      }
    });
  } catch(e) {}

  // ---- themeParams: 与 initData 同源解析 (值 = URL 编码 JSON 字符串), 字段缺失/解析失败/非对象时
  // 保守空对象; 每次注入重解析结果确定 (initData 来自常驻桥或 cachedInitData), 无需 native 侧另存 ----
  var themeParams = {};
  try {
    if (initDataUnsafe.themeParams) {
      var parsedTheme = JSON.parse(initDataUnsafe.themeParams);
      if (parsedTheme && typeof parsedTheme === 'object' && !Array.isArray(parsedTheme)) {
        themeParams = parsedTheme;
      }
    }
  } catch (e) {}

  // ---- 事件注册表: onEvent/offEvent 统一登记, native 点击经 __tgohEmit(name) 分发 ----
  var eventHandlers = {};
  function onEvent(name, cb) {
    if (!name || typeof cb !== 'function') { return; }
    (eventHandlers[name] = eventHandlers[name] || []).push(cb);
  }
  function offEvent(name, cb) {
    var arr = eventHandlers[name];
    if (!arr) { return; }
    if (!cb) { delete eventHandlers[name]; return; }
    for (var i = arr.length - 1; i >= 0; i--) { // 倒序移除, 连续同名回调不漏删
      if (arr[i] === cb) { arr.splice(i, 1); }
    }
  }
  function emitEvent(name) {
    var arr = eventHandlers[name];
    if (!arr) { return; }
    var snapshot = arr.slice(); // 快照分发: 回调内再注册/注销不影响本轮
    for (var i = 0; i < snapshot.length; i++) {
      try { snapshot[i](); } catch (e) {}
    }
  }
  // native (WebAppPanel) 底部/顶栏按钮点击后经 runJavaScript 调用
  window.__tgohEmit = emitEvent;

  // ---- Haptic: 三组 API (notification/impact/selection) 归一化为 light/medium/heavy 回投 native,
  // 对应 Haptics.light/medium/heavy (受 AppConfig.vibrateEnabled 总开关控制) ----
  function tgohHaptic(kind) {
    try {
      // TGOt 守卫: 注入脚本可能先于 javaScriptProxy 注册完成执行, 缺失时静默跳过
      if (window.TGOt && window.TGOt.triggerHaptic) {
        window.TGOt.triggerHaptic(kind);
      }
    } catch (e) {}
  }

  // ---- MainButton: 状态集中在此对象, 每次方法变更后同步 native ----
  var mainButton = {
    // 颜色默认空串: MainButton 颜色不随 themeParams 下发 (webapp 未 setColor 时统一 native
    // 兜底 pc_accent/pc_selected_text), 与 themeParams 对象暴露解耦
    text: 'CONTINUE', color: '', textColor: '',
    isVisible: false, isActive: true, isProgressVisible: false
  };
  // TGOt 守卫: 注入脚本可能先于 javaScriptProxy 注册完成执行, 缺失时静默跳过
  function syncMainButton() {
    try {
      if (window.TGOt && window.TGOt.onMainButton) {
        // color/textColor 已交付 (空串 = 未设置, native 兜底主题色)
        window.TGOt.onMainButton(mainButton.text, mainButton.isVisible, mainButton.isActive, mainButton.isProgressVisible, mainButton.color, mainButton.textColor);
      }
    } catch (e) {}
  }
  mainButton.setText = function(t) { mainButton.text = t === undefined || t === null ? '' : String(t); syncMainButton(); };
  mainButton.setColor = function(c) { mainButton.color = c === undefined || c === null ? '' : String(c); syncMainButton(); };
  mainButton.setTextColor = function(c) { mainButton.textColor = c === undefined || c === null ? '' : String(c); syncMainButton(); };
  mainButton.setActive = function(active) { mainButton.isActive = !!active; syncMainButton(); };
  mainButton.setProgress = function(progress) { mainButton.isProgressVisible = !!progress; syncMainButton(); };
  mainButton.show = function() { mainButton.isVisible = true; syncMainButton(); };
  mainButton.hide = function() { mainButton.isVisible = false; syncMainButton(); };
  // 替换语义: 先 offEvent 清空旧 onClick 注册再登记 — 框架重复挂载/重建后回调不累积
  // (与 onEvent('mainButtonClicked') 共用注册表: native emit 一次, onClick 与 onEvent 双注册都到)
  mainButton.onClick = function(cb) { offEvent('mainButtonClicked'); onEvent('mainButtonClicked', cb); };

  // ---- BackButton: 显隐同步 native, 点击走 'backButtonClicked' 事件 ----
  var backButton = { isVisible: false };
  function syncBackButton() {
    try {
      if (window.TGOt && window.TGOt.onBackButton) {
        window.TGOt.onBackButton(backButton.isVisible);
      }
    } catch (e) {}
  }
  backButton.show = function() { backButton.isVisible = true; syncBackButton(); };
  backButton.hide = function() { backButton.isVisible = false; syncBackButton(); };
  // 替换语义: 先 offEvent 清空旧 onClick 注册再登记, 与 MainButton.onClick 对齐 (RB-6) —
  // 框架重复挂载/重建后回调不累积 (与 onEvent('backButtonClicked') 共用注册表)
  backButton.onClick = function(cb) { offEvent('backButtonClicked'); onEvent('backButtonClicked', cb); };

  // ---- TelegramGameProxy: 旧版 HTML5 游戏协议入口 (Android TelegramWebviewProxy 同款, FIX-38-6) ----
  // 游戏页请求分享时调用 postEvent('share_game'|'share_score', eventData); 本端仅转发事件名到
  // native (TGOt.onGameEvent) — 面板侧打开 ShareGamePanel。eventData 兼容 Android String 签名,
  // 内容本端不参与; 未知/空事件名由 native 侧保守丢弃。
  window.TelegramGameProxy = {
    postEvent: function(eventName, eventData) {
      try {
        // TGOt 守卫: 注入脚本可能先于 javaScriptProxy 注册完成执行, 缺失时静默跳过
        if (window.TGOt && typeof window.TGOt.onGameEvent === 'function') {
          window.TGOt.onGameEvent(String(eventName || ''));
        }
      } catch (e) {}
    }
  };

  window.Telegram = window.Telegram || {};
  window.Telegram.WebApp = {
    platform: 'ohos',
    version: '7.0',
    colorScheme: window.matchMedia('(prefers-color-scheme: dark)').matches ? 'dark' : 'light',
    themeParams: themeParams,  // 解析自 initData.themeParams (字段缺失/解析失败时为空对象)
    initData: initData,
    initDataUnsafe: initDataUnsafe,
    isExpanded: true,
    viewportHeight: window.innerHeight,
    viewportStableHeight: window.innerHeight,
    headerColor: '#1F1F1F',
    backgroundColor: '#ffffff',
    isClosingConfirmationEnabled: false,
    BackButton: backButton,
    MainButton: mainButton,
    // HapticFeedback: JS 侧归一化 light/medium/heavy 后经 TGOt.triggerHaptic 回投 (native Haptics 适配,
    // 失败静默; 映射: notification error→heavy/warning→medium/其余→light, impact heavy→heavy/
    // medium·rigid→medium/其余→light, selection→light)
    HapticFeedback: {
      notificationOccurred: function(t) { tgohHaptic(t === 'error' ? 'heavy' : (t === 'warning' ? 'medium' : 'light')); },
      impactOccurred: function(s) { tgohHaptic(s === 'heavy' ? 'heavy' : ((s === 'medium' || s === 'rigid') ? 'medium' : 'light')); },
      selectionChanged: function() { tgohHaptic('light'); }
    },
    // close(): bot 主动关闭 (支付完成/主动关, E12 O1) — 经 TGOt.requestClose 上抛 native
    // 面板层 closePanel; 不做确认弹窗 (WebApp 规范: close 由 bot 主动调用, 无确认语义);
    // TGOt 缺失/异常时静默 (与其余桥方法同款守卫)
    close: function() {
      try {
        if (window.TGOt && typeof window.TGOt.requestClose === 'function') {
          window.TGOt.requestClose();
        }
      } catch (e) {}
    },
    expand: function() {},
    ready: function() {},
    onEvent: onEvent,
    offEvent: offEvent
  };
  // 注入末尾主动回推一次: SPA 重注入后 JS 状态已复位, 让 native 面板显隐与 JS 侧对齐
  syncMainButton();
  syncBackButton();
})();
`;
}

/** javaScriptProxy 注册名 — 注入脚本内对应 window.TGOt (WebAppPanel 引用, 与 deleteJavaScriptRegister 配对) */
export const WEBAPP_PROXY_NAME: string = 'TGOt';

/**
 * 38-6: 生成 tgShareScoreUrl 回跳 hash (Android WebviewActivity.openGameInBrowser 同款:
 * 20 位大小写字母随机串, 每次打开游戏重新生成; 该值被编码进 URL hash, 游戏页回跳时
 * 面板 onLoadIntercept 拦截 tgb://share_game_score?hash= 并转发为 share_score 事件)
 */
export function buildTgShareScoreHash(): string {
  const chars: string = 'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ';
  let h: string = '';
  for (let i = 0; i < 20; i++) {
    h += chars.charAt(Math.floor(Math.random() * chars.length));
  }
  return h;
}

/**
 * 38-6: 将 tgShareScoreUrl 片段追加到游戏 URL (Android openGameInBrowser 拼接规则同款) —
 * 无 hash 直接追加 "#tgShareScoreUrl=..."; 已有 hash 时: 含 =/? 则 "&" 续接, 纯锚点后接 "?",
 * 空 hash 直接续接。返回新 URL, 原 url 不变。
 */
export function appendTgShareScoreHash(url: string): string {
  const add: string = 'tgShareScoreUrl='
    + encodeURIComponent('tgb://share_game_score?hash=' + buildTgShareScoreHash());
  const index: number = url.indexOf('#');
  if (index < 0) {
    return url + '#' + add;
  }
  const cur: string = url.substring(index + 1);
  if (cur.indexOf('=') >= 0 || cur.indexOf('?') >= 0) {
    return url + '&' + add;
  }
  if (cur.length > 0) {
    return url + '?' + add;
  }
  return url + add;
}

/**
 * javaScriptProxy 原生桥对象 (WebAppPanel 经 Web.javaScriptProxy 注册, name = WEBAPP_PROXY_NAME)
 *
 * initData 常驻 (F13 并行契约): setInitData 由面板 aboutToAppear 同步缓存, 注入脚本经 getInitData() 读取 —
 * 页面加载自动注入到所有框架, 不依赖 onPageEnd runJavaScript 时序, SPA 导航/重载后桥仍在。
 *
 * 跨线程风险: javaScriptProxy 回调 (getInitData/onMainButton/onBackButton/onGameEvent/
 * requestClose) 在 Web 渲染进程 JS 线程执行, 非 UI 线程 — onMainButton/onBackButton 触发的
 * 面板 @State 更新与 requestClose 触发的关面板已由面板侧 handleMainButton/handleBackButton/
 * handleCloseRequest 经 getUIContext().runScopedTask 迁移回 UI 线程 (RB-6,
 * 本类仅缓存普通字段, 无跨线程写 @State; 迁移是否足够及时需真机验证)。
 */
export class WebAppNativeBridge {
  private initData: string = '';
  private mainBtnHandler: ((text: string, visible: boolean, active: boolean, color: string, textColor: string) => void) | null = null;
  private backBtnHandler: ((visible: boolean) => void) | null = null;
  /** 38-6: 游戏分享事件回调 (share_game/share_score; JS 线程写入, 面板侧 runScopedTask 迁移) */
  private gameEventHandler: ((eventName: string) => void) | null = null;
  /** E12 O1: bot 主动关闭请求回调 (Telegram.WebApp.close(); JS 线程写入, 面板侧 runScopedTask 迁移) */
  private closeRequestHandler: (() => void) | null = null;
  /** MainButton 颜色缓存 (JS 线程写入; 空串 = Web 侧未设置, 面板兜底 pc_accent/pc_selected_text) */
  private mainBtnColor: string = '';
  private mainBtnTextColor: string = '';

  setInitData(data: string): void {
    this.initData = data;
  }

  /** 注入脚本读取 initData (javaScriptProxy 常驻, SPA 导航/重载后仍有效) */
  getInitData(): string {
    return this.initData;
  }

  /** 注入 MainButton 回调 (面板 aboutToAppear 传入更新 @State 的闭包; 回调在 JS 线程, 风险见类注释) */
  setMainButtonHandler(h: ((text: string, visible: boolean, active: boolean, color: string, textColor: string) => void) | null): void {
    this.mainBtnHandler = h;
  }

  /** 注入 BackButton 回调 */
  setBackButtonHandler(h: ((visible: boolean) => void) | null): void {
    this.backBtnHandler = h;
  }

  /** 38-6: 注入游戏分享事件回调 (面板 aboutToAppear 注册; 回调在 JS 线程, 风险见类注释) */
  setGameEventHandler(h: ((eventName: string) => void) | null): void {
    this.gameEventHandler = h;
  }

  /** E12 O1: 注入关闭请求回调 (面板 aboutToAppear 注册; 回调在 JS 线程, 风险见类注释) */
  setCloseRequestHandler(h: (() => void) | null): void {
    this.closeRequestHandler = h;
  }

  /** MainButton 状态同步 (text, visible, active, progress, color?, textColor?); progress 本期不渲染, 仅保留契约 */
  onMainButton(text: string, visible: boolean, active: boolean, progress: boolean, color?: string, textColor?: string): void {
    // 缓存颜色字段: 旧 webapp 不传时保持空串, 面板兜底主题色
    this.mainBtnColor = color === undefined ? '' : color;
    this.mainBtnTextColor = textColor === undefined ? '' : textColor;
    const h = this.mainBtnHandler;
    if (h === null) {
      return;
    }
    try {
      h(text, visible, active, this.mainBtnColor, this.mainBtnTextColor);
    } catch (e) {}
  }

  /** BackButton 显隐同步 → 顶栏独立返回按钮 */
  onBackButton(visible: boolean): void {
    const h = this.backBtnHandler;
    if (h === null) {
      return;
    }
    try {
      h(visible);
    } catch (e) {}
  }

  /**
   * 38-6: 游戏页经 TelegramGameProxy.postEvent 回投的分享事件 (share_game/share_score,
   * 回调在 Web 渲染进程 JS 线程) → 转发面板 (面板侧 handleGameEvent 经 runScopedTask
   * 迁移回 UI 线程并打开 ShareGamePanel; 未知事件名保守丢弃)
   */
  onGameEvent(eventName: string): void {
    const h = this.gameEventHandler;
    if (h === null) {
      return;
    }
    try {
      h(eventName);
    } catch (e) {}
  }

  /**
   * E12 O1: bot 经 Telegram.WebApp.close() 主动请求关闭 (支付完成/主动关; 回调在
   * Web 渲染进程 JS 线程) → 转发面板 (面板侧 handleCloseRequest 经 runScopedTask 迁移回
   * UI 线程再 closePanel; 不做确认弹窗, 对齐 WebApp 规范 — close 由 bot 主动调用触发,
   * 与 BackDispatcher 第 5 层系统返回 (backward/backButtonClicked) 语义区分)
   */
  requestClose(): void {
    const h = this.closeRequestHandler;
    if (h === null) {
      return;
    }
    try {
      h();
    } catch (e) {}
  }

  /**
   * WebApp HapticFeedback 桥 (回调在 JS 线程执行): kind 已由注入脚本归一化为 light/medium/heavy,
   * 映射到 Haptics 轻/中/重反馈 — 受 AppConfig.vibrateEnabled 总开关控制, 失败静默;
   * 仅发系统振动 RPC 且无 @State 写入, 无需 runScopedTask 迁移 (跨线程说明见类注释)
   */
  triggerHaptic(kind: string): void {
    try {
      switch (kind) {
        case 'heavy':
          Haptics.getInstance().heavy();
          break;
        case 'medium':
          Haptics.getInstance().medium();
          break;
        default:
          // 未知 kind 保守兜底为轻反馈
          Haptics.getInstance().light();
      }
    } catch (e) {}
  }
}

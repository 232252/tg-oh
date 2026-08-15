import { AppConfig, SessionStore } from '@tgoh/core';
import { TDLibService, TDLibProxyItem, TDProxyConfig } from '@tgoh/core';
import { NotificationCenter, TGEvent } from '@tgoh/core';
import { pasteboard, deviceInfo } from '@kit.BasicServicesKit';
import { promptAction } from '@kit.ArkUI';
import { ProxyAutoSwitcher } from './ProxyAutoSwitcher';
import { ProxyEditForm, isMtprotoSecretValid } from './ProxyEditForm';
import { ProxyListRow } from './ProxyListRow';


 /**
 * PC 风连接设置面板 v2 (参照 tdesktop boxes/connection_box.cpp)
 * - IPv6 开关 (默认开启)
 * - 代理模式: 停用 / 自定义 / 自动切换
 * - 多代理列表 (ProxyListRow): 类型图标 + server:port + 启用开关 + 编辑/删除/分享
 * - 添加/编辑代理 (ProxyEditForm): SOCKS5/HTTP/MTProto 表单 / 从剪贴板解析 tg://proxy 链接 / 读取系统代理
 * - 自动切换 (ProxyAutoSwitcher 纯逻辑类): 探测后切换 (43-5) + 优选记忆
 * - 分享 (43-8): 单条 t.me 链接复制/二维码浮层 + 分享全部 (仅 SOCKS5/MTProto, HTTP 不支持)
 * 拆分 (REFACTOR_PLAN_V1 #21): 表单/列表行/切换控制器独立成文件, 本面板持有状态与编排
 *
 * 承载 (REFACTOR v2.0 P0): 设置子页统一 Sheet 栈 (契约 §3.9 / §2.1.A) —
 * 本组件挂载即自弹 bindSheet (窗口级, 不依赖宿主容器高度/裁切, 0 高父容器风险结构性清零);
 * 关闭路径: 遮罩/下滑/右上 ✕ → onDisappear → 复位面板状态 + onClose() → 宿主卸载本组件。
 * 宿主 (AdvancedPanel / MainWindowOverlays / LoginScreen) 渲染方式与接口不变。
 */
@ComponentV2
export struct ProxySettingsPanel {
  /** i18n: 按资源名取文案 (entry 资源库 base 中文/en_US 英文; 缺失回退中文字面量,
   *  动态占位经 %1$d/%1$s 由资源系统替换, 与 SettingsPanel.rs 同款) */
  private rs(key: string, fallback: string, ...args: Array<string | number>): string {
    try {
      const host = this.getUIContext().getHostContext();
      if (host) {
        return host.resourceManager.getStringByNameSync(key, ...args);
      }
    } catch (e) {
      // 资源缺失回退中文字面量
    }
    return fallback;
  }
  @Param onClose: () => void = () => {};
  /** bindSheet 显隐 ($$ 双向绑定: 遮罩/下滑/关闭钮收起自动复位; 挂载即弹, 见 aboutToAppear) */
  @Local sheetOpen: boolean = false;
  @Local proxyList: TDLibProxyItem[] = [];
  @Local ipv6Enabled: boolean = true;
  @Local mode: string = 'disabled';          // 'disabled' | 'custom' | 'auto'
  @Local autoInterval: number = 5;           // 秒
  @Local activeIndex: number = -1;           // 当前启用代理
  @Local editing: boolean = false;
  
  @Local editingIndex: number = -1;
  @Local type: string = 'SOCKS5';
  @Local host: string = '';
  @Local port: string = '1080';
  @Local username: string = '';
  @Local password: string = '';
  @Local secret: string = '';
  @Local busy: boolean = false;
  
  @Local showQr: boolean = false;
  @Local qrLink: string = '';
  
  private destroyed: boolean = false;
  
  /** SessionStore 单例 (契约 §1.2): 连接状态真源; @Monitor 观察 @Trace 字段回流 connState,
   *  不再直订 TDLibService.onConnectionState 写 @Local 镜像 (同 LoginScreen 惯例) */
  @Local sessionStore: SessionStore = SessionStore.getInstance();
  @Local connState: string = 'empty';
  
  private switcher: ProxyAutoSwitcher = new ProxyAutoSwitcher({
    getProxyList: (): TDLibProxyItem[] => this.proxyList,
    getActiveIndex: (): number => this.activeIndex,
    setActiveIndex: (v: number): void => { this.activeIndex = v; },
    getMode: (): string => this.mode,
    setMode: (m: string): void => { this.mode = m; },
    getAutoInterval: (): number => this.autoInterval,
    setBusy: (b: boolean): void => { this.busy = b; },
    saveState: (): void => { this.saveProxyList(); },
    syncAppConfig: (): void => { this.syncAppConfig(); },
    showToast: (message: string): void => { this.showToast(message); },
  });

  private static readonly STORE_KEY: string = 'proxy_list_v2';

  aboutToAppear(): void {
    // destroyed 标志须在此复位: 宿主若复用实例 (导航缓存/keepAlive) 而不重建,
    // 上次 aboutToDisappear 置位会导致 showToast 静默丢弃 (R52-P3)
    this.destroyed = false;
    const c = AppConfig.getInstance();
    this.ipv6Enabled = c.getPreference('proxy_ipv6', 'true') === 'true';
    // 代理列表: 兼容旧单代理字段
    this.loadProxyList();
    if (this.proxyList.length === 0 && c.proxyHost.length > 0) {
      this.proxyList.push({
        id: c.proxyHost + ':' + String(c.proxyPort) + ':' + c.proxyType,
        type: c.proxyType,
        host: c.proxyHost,
        port: c.proxyPort,
        username: c.proxyUsername,
        password: c.proxyPassword,
        secret: c.proxySecret,
      });
      this.activeIndex = c.proxyEnabled ? 0 : -1;
      this.mode = c.proxyEnabled ? 'custom' : 'disabled';
      this.saveProxyList();
    }
    // tg://proxy 深链应用代理 → 刷新列表
    NotificationCenter.getInstance().observe(TGEvent.ProxyApplied, this.onProxyApplied);
    // 快捷编辑器应用代理 → 停自动切换并重载 (与 ProxyQuickEditor.applyProxy 的 post 对应,
    // 面板存活期间必须停表, 否则 auto 定时器会覆盖手动应用结果)
    NotificationCenter.getInstance().observe(TGEvent.ProxyModeChanged, this.onProxyModeChanged);
    // 恢复 auto 模式时重启轮换定时器, 否则重启/重开面板后自动切换静默失效
    if (this.mode === 'auto' && this.proxyList.length >= 2) {
      this.switcher.startAutoSwitch();
    }
    // 43-13: 副标题传输状态读 SessionStore (契约 §1.2 / REFERENCE §6.1 #14: 服务层持久订阅,
    // UI 不再直订 TDLibService 写 @Local 镜像); store 构造即回发当前值, 此处只读现值做初始同步,
    // 后续变化由 @Monitor('sessionStore.connectionState') 回流 (同 LoginScreen.ets:108-110)
    this.connState = this.sessionStore.connectionState;
    // P0 (REFACTOR §3.9/§2.1.A): 设置子页 Sheet 栈 — 组件被宿主渲染即弹出窗口级 Sheet,
    // 面板本体不再依赖宿主容器布局 (0 高/裁切根因清零); 关闭经 onDisappear → onClose 通知宿主卸载
    this.sheetOpen = true;
  }

  
  private onProxyApplied = (cfg: Object): void => {
    const t = cfg as Record<string, Object>;
    const host = String(t['proxyHost'] ?? '');
    const port = Number(t['proxyPort'] ?? 0);
    if (host.length > 0 && port > 0) {
      const isMt = String(t['proxyType'] ?? '') === 'MTProto';
      const item: TDLibProxyItem = {
        id: host + ':' + String(port) + ':' + (isMt ? 'MTProto' : 'SOCKS5'),
        type: isMt ? 'MTProto' : 'SOCKS5',
        host: host,
        port: port,
        username: String(t['proxyUsername'] ?? ''),
        password: String(t['proxyPassword'] ?? ''),
        secret: String(t['proxySecret'] ?? ''),
      };
      // 已存在则直接应用该项, 不重复入列 (ForEach key 查重)
      let idx = this.proxyList.findIndex((p: TDLibProxyItem) => p.id === item.id);
      if (idx < 0) {
        this.proxyList.push(item);
        idx = this.proxyList.length - 1;
      }
      this.saveProxyList();
      this.getUIContext().getPromptAction().showToast({ message: this.rs('proxy_applied_from_link', '已从链接应用代理') });
      // 同步 activeIndex/mode/AppConfig 并应用 TDLib (与手动启用一致)
      this.switcher.activate(idx, true);
    }
  };

  
   /**
   * 快捷编辑器应用代理两段式通知 (参数分相):
   * 0 = setProxy 前 → 只停自动切换定时器, 消除在途 tick 在 setProxy 期间覆盖手动结果的竞态
   * 1 = save 成功后 → 停表 + 重载 mode/activeIndex (列表一并重读, 快捷编辑器可能新增代理项;
   *    定时器已在 0 相停掉, 重载不会引发轮换, 幂等)
   */
  private onProxyModeChanged: (...args: Object[]) => void = (phase: Object) => {
    this.switcher.stopAutoSwitch();
    if (typeof phase === 'number' && phase === 1) {
      this.loadProxyList();
    }
  };

  aboutToDisappear(): void {
    this.destroyed = true;
    NotificationCenter.getInstance().remove(TGEvent.ProxyApplied, this.onProxyApplied);
    NotificationCenter.getInstance().remove(TGEvent.ProxyModeChanged, this.onProxyModeChanged);
    this.switcher.stopAutoSwitch();
  }

  
   /**
   *  延迟在 auto 探测后随 activeIndex 切换一并刷新; 无探测记录/最近不可达则不显示 */
  private statusSubtitle(): string {
    const t = this.transportLabel();
    if (this.activeIndex < 0 || this.activeIndex >= this.proxyList.length) {
      return t + this.rs('proxy_direct_conn', ' · 直连 (未使用代理)');
    }
    const item = this.proxyList[this.activeIndex];
    let s = t + ' · ' + (this.mode === 'auto' ? this.rs('proxy_auto_switching', '自动切换中 · ') : '') +
      item.type + ' ' + item.host + ':' + String(item.port);
    const lat = this.switcher.getProbeLatency(item.id);
    if (lat >= 0) s += this.rs('proxy_latency', ' · 延迟 ') + String(lat) + ' ms';
    return s;
  }

  
  private transportLabel(): string {
    switch (this.connState) {
      case 'ready': return this.rs('proxy_connected', '已连接');
      case 'connecting': return this.rs('proxy_connecting', '连接中');
      case 'updating': return this.rs('proxy_syncing', '同步中');
      default: return this.rs('proxy_disconnected', '未连接');
    }
  }

  /** SessionStore 连接状态变化 → 副标题镜像 (契约 §1.2; 同 LoginScreen @Monitor 范式) */
  @Monitor('sessionStore.connectionState')
  private onConnectionStateChanged(): void {
    this.connState = this.sessionStore.connectionState;
  }

  private loadProxyList(): void {
    const raw = AppConfig.getInstance().getPreference(ProxySettingsPanel.STORE_KEY, '[]') as string;
    try {
      const arr = JSON.parse(raw) as TDLibProxyItem[];
      this.proxyList = arr ? arr : [];
    } catch (e) {
      this.proxyList = [];
    }
    const ai = Number(AppConfig.getInstance().getPreference('proxy_active_index', '-1'));
    this.activeIndex = Number.isNaN(ai) ? -1 : ai;
    const m = AppConfig.getInstance().getPreference('proxy_mode', 'disabled') as string;
    this.mode = m;
    this.autoInterval = Number(AppConfig.getInstance().getPreference('proxy_auto_interval', '5')) || 5;
  }

  private saveProxyList(): void {
    const c = AppConfig.getInstance();
    c.setPreference(ProxySettingsPanel.STORE_KEY, JSON.stringify(this.proxyList));
    c.setPreference('proxy_active_index', String(this.activeIndex));
    c.setPreference('proxy_mode', this.mode);
    c.setPreference('proxy_auto_interval', String(this.autoInterval));
    c.setPreference('proxy_ipv6', this.ipv6Enabled ? 'true' : 'false');
  }

  
  private showToast(message: string): void {
    if (this.destroyed) return;
    this.getUIContext().getPromptAction().showToast({ message: message });
  }

  
  private addProxyItem(item: TDLibProxyItem): boolean {
    if (this.proxyList.some((p: TDLibProxyItem) => p.id === item.id)) return false;
    this.proxyList.push(item);
    return true;
  }

  
  private syncAppConfig(): void {
    const c = AppConfig.getInstance();
    if (this.activeIndex >= 0 && this.activeIndex < this.proxyList.length) {
      const item = this.proxyList[this.activeIndex];
      c.proxyEnabled = true;
      c.proxyHost = item.host;
      c.proxyPort = item.port;
      c.proxyType = item.type;
      c.proxyUsername = item.username;
      c.proxyPassword = item.password;
      c.proxySecret = item.secret;
    } else {
      // 停用/删除: 复位启用状态并清空单代理字段 (原保留 host/port, 导致 v2 列表删空后
      // aboutToAppear 的旧字段迁移分支把已删除代理重新 push 回列表)
      c.proxyEnabled = false;
      c.proxyHost = '';
      c.proxyPort = 0;
    }
    c.save().catch(() => { /* 忽略 */ }); 
    // R49-F88: 面板保存链唯一落盘汇聚点 (保存/停用/删除/清空/切换 + auto 轮换 activate 全经此处) →
    // 广播代理启用状态变化, MainWindow 订阅刷新 TGConnBadge「· 代理」后缀 (无参数; 避免 R48-A43 #1 陈旧)
    NotificationCenter.getInstance().post(TGEvent.ProxyStateChanged);
  }

  
  private async addFromClipboard(): Promise<void> {
    try {
      // 鸿蒙 API: pasteboard.getSystemPasteboard().getData() — 异步读系统剪贴板 (@kit.
      // BasicServicesKit; 返回 PasteData, getPrimaryText() 取主文本; 读剪贴板属敏感操作,
      // 入口已用 PasteButton 组件 (系统授权按钮) 包裹, 未授权时 onResult 非 SUCCESS 已提前拦截)
      const data = await pasteboard.getSystemPasteboard().getData();
      const text = data.getPrimaryText();
      // 前缀校验须兼容自产分享链接 (buildProxyShareLink 生成 https://t.me/proxy|socks, R52-P1)
      // 与外部深链 (tg://proxy / tg://socks); parseProxyLink 只解析 ?query, 前缀本身不参与解析,
      // 故仅做子串存在性判断即可 (text 为空先短路, 避免 null 解引用)
      const isProxyLink: boolean = text != null && (text.indexOf('tg://proxy') >= 0 || text.indexOf('tg://socks') >= 0 ||
        text.indexOf('t.me/proxy') >= 0 || text.indexOf('t.me/socks') >= 0);
      if (!isProxyLink) {
        this.getUIContext().getPromptAction().showToast({ message: this.rs('proxy_clipboard_empty', '剪贴板中没有代理链接 (tg://proxy...)') });
        return;
      }
      const item = this.parseProxyLink(text);
      if (!item) {
        this.getUIContext().getPromptAction().showToast({ message: this.rs('proxy_link_invalid', '代理链接格式无效') });
        return;
      }
      if (!this.addProxyItem(item)) {
        this.getUIContext().getPromptAction().showToast({ message: this.rs('proxy_exists', '该代理已存在') });
        return;
      }
      this.saveProxyList();
      this.getUIContext().getPromptAction().showToast({ message: this.rs('proxy_added_from_clipboard', '已从剪贴板添加代理') });
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: this.rs('proxy_clipboard_read_failed', '读取剪贴板失败') });
    }
  }

  private parseProxyLink(link: string): TDLibProxyItem | undefined {
    const query = link.indexOf('?') >= 0 ? link.substring(link.indexOf('?') + 1) : '';
    const params = query.split('&');
    const map: Record<string, string> = {};
    for (const kv of params) {
      const eq = kv.indexOf('=');
      if (eq > 0) {
        map[kv.substring(0, eq)] = kv.substring(eq + 1);
      }
    }
    // 百分号编码参数解码 (server/secret/user/pass), 非法编码原样保留
    const dec = (s: string): string => {
      try { return decodeURIComponent(s); } catch (e) { return s; }
    };
    const server = dec(map['server'] ?? '');
    const port = Number(map['port'] ?? 0);
    const secret = dec(map['secret'] ?? '');
    if (server.length === 0 || port <= 0) return undefined;
    const isMtproto = secret.length > 0;
    return {
      id: server + ':' + String(port) + ':' + (isMtproto ? 'MTProto' : 'SOCKS5'),
      type: isMtproto ? 'MTProto' : 'SOCKS5',
      host: server,
      port: port,
      username: dec(map['user'] ?? ''),
      password: dec(map['pass'] ?? ''),
      secret: secret,
    };
  }

  
  private resetForm(): void {
    this.editingIndex = -1;
    this.type = 'SOCKS5';
    this.host = '';
    this.port = '1080';
    this.username = '';
    this.password = '';
    this.secret = '';
  }

  /**
   * Sheet 关闭复位 (契约 §3 #10: onDisappear 必复位 @Local, 防二次打开残留):
   * 表单/二维码状态随组件重建本会回初始值, 此处显式复位双保险
   * (宿主不卸载本组件的路径下也不残留)
   */
  private resetSheetState(): void {
    this.editing = false;
    this.resetForm();
    this.showQr = false;
    this.qrLink = '';
  }

  
  private editProxyAt(index: number): void {
    const item = this.proxyList[index];
    if (!item) return;
    this.editingIndex = index;
    this.type = item.type;
    this.host = item.host;
    this.port = String(item.port);
    this.username = item.username;
    this.password = item.password;
    this.secret = item.secret;
    this.editing = true;
  }

  
   /**
   * 编辑的是当前启用项时同步 TDLib (R8-43-7)。
   * 优先 editProxy (按 id 原地更新, TDLib 不产生冗余代理条目); proxy_id 从 getProxies
   * 按 server:port:type 三键反查 (UI 列表未持久化 TDLib 代理 id)。反查失败 (TDLib 侧尚无此代理,
   * 如仅存列表从未启用) 回退 setProxy: addProxy enable=true 对相同 server:port:type
   * 也是原地更新, 行为等价。
   */
  private async applyEditedActiveProxy(): Promise<void> {
    const item = this.proxyList[this.editingIndex];
    if (!item) return;
    const cfg: TDProxyConfig = {
      proxyEnabled: true,
      proxyHost: item.host,
      proxyPort: item.port,
      proxyType: item.type,
      proxyUsername: item.username,
      proxyPassword: item.password,
      proxySecret: item.secret,
    };
    const tdl = TDLibService.getInstance();
    try {
      const res = await tdl.getProxies();
      const proxies = (res['proxies'] as Record<string, Object>[]) ?? [];
      // getProxies 返回 addedProxies, 元素是 addedProxy (td_api.tl:10016): id/is_enabled/comment
      // 在外层, server/port/type 在 proxy 子对象 (tl:8781) — 须解包该层, 否则反查恒不命中 (R52-P2)。
      // type 比对避免同 host:port 异 type 条目被误编辑 (如 SOCKS5 与 HTTP 同址不同协议)
      const wantType: string = item.type === 'MTProto' ? 'proxyTypeMtproto'
        : item.type === 'HTTP' ? 'proxyTypeHttp' : 'proxyTypeSocks5';
      for (const p of proxies) {
        const proxyObj = (p['proxy'] as Record<string, Object>) ?? p;
        const pt = proxyObj['type'] as Record<string, Object>;
        if (proxyObj['server'] === item.host && Number(proxyObj['port']) === item.port &&
          pt !== undefined && pt !== null && pt['@type'] === wantType) {
          await tdl.editProxy(Number(p['id']), cfg);
          return;
        }
      }
    } catch (e) {
      // getProxies 失败不阻断编辑: 回退 addProxy 路径
    }
    await tdl.setProxy(cfg);
  }

  private async saveForm(): Promise<void> {
    const p = Number(this.port) || 0;
    if (this.host.length === 0 || p <= 0) {
      this.getUIContext().getPromptAction().showToast({ message: this.rs('proxy_need_server_port', '请填写服务器和端口') });
      return;
    }
    // 端口上界校验 (合法 TCP/UDP 端口 1-65535, 超界直接以无效值传给 TDLib 会被拒)
    if (p > 65535) {
      this.getUIContext().getPromptAction().showToast({ message: this.rs('proxy_port_range', '端口范围 1-65535') });
      return;
    }
    // 43-9: MTProto secret 格式校验 (Base64Url 解码 16 字节, 或 dd/ee 前缀 17 字节),
    // 错误 secret 只在连接时失败且不可诊断 → 保存前阻断 (含编辑路径)
    if (this.type === 'MTProto' && !isMtprotoSecretValid(this.secret)) {
      this.getUIContext().getPromptAction().showToast({ message: this.rs('proxy_secret_invalid', 'Secret 无效: 需 Base64Url, 解码后 16 字节或 dd/ee 前缀 17 字节') });
      return;
    }
    const item: TDLibProxyItem = {
      id: this.host + ':' + String(p) + ':' + this.type,
      type: this.type,
      host: this.host,
      port: p,
      username: this.username,
      password: this.password,
      secret: this.secret,
    };
    // ===== 编辑已有条目 (R8-43-7) =====
    if (this.editingIndex >= 0) {
      const idx = this.editingIndex;
      // 查重: 与其他条目同 id 视为重复 (同 host:port:type), 但允许与自身 id 相同 (未改地址)
      const dup = this.proxyList.findIndex((x: TDLibProxyItem, i: number) => i !== idx && x.id === item.id);
      if (dup >= 0) {
        this.getUIContext().getPromptAction().showToast({ message: this.rs('proxy_exists', '该代理已存在') });
        return;
      }
      const wasActive: boolean = this.activeIndex === idx;
      this.proxyList[idx] = item;
      this.saveProxyList();
      this.editing = false;
      // 编辑的是启用项 → 同步 TDLib (否则下次启用时 setProxy 自然生效)
      if (wasActive) {
        this.applyEditedActiveProxy().catch(() => {
          this.getUIContext().getPromptAction().showToast({ message: this.rs('proxy_saved_sync_failed', '代理已保存, 同步 TDLib 失败') });
        });
      }
      this.syncAppConfig();
      this.getUIContext().getPromptAction().showToast({ message: this.rs('proxy_updated', '代理已更新') });
      return;
    }
    // ===== 添加新条目 =====
    if (!this.addProxyItem(item)) {
      this.getUIContext().getPromptAction().showToast({ message: this.rs('proxy_exists', '该代理已存在') });
      return;
    }
    this.saveProxyList();
    this.editing = false;
    this.getUIContext().getPromptAction().showToast({ message: this.rs('proxy_added', '代理已添加') });
  }

  
  private clearAllProxies(): void {
    this.getUIContext().getPromptAction().showDialog({
      title: this.rs('proxy_delete_all', '删除全部代理'),
      message: this.rs('proxy_delete_all_tpl', '将删除全部 ') + this.proxyList.length + this.rs('proxy_delete_all_suffix', ' 个代理并停用当前代理。确定继续？'),
      buttons: [
        { text: this.rs('infoact_dialog_cancel', '取消'), color: $r('app.color.pc_text_secondary') },
        { text: this.rs('infoact_dialog_delete', '删除'), color: $r('app.color.pc_red') },
      ],
    }).then((res: promptAction.ShowDialogSuccessResponse) => {
      if (res.index !== 1) return;
      this.switcher.stopAutoSwitch();
      TDLibService.getInstance().disableProxy().catch(() => { /* 忽略 */ });
      this.proxyList = [];
      this.activeIndex = -1;
      this.mode = 'disabled';
      this.saveProxyList();
      this.syncAppConfig();
      this.getUIContext().getPromptAction().showToast({ message: this.rs('proxy_all_deleted', '已删除全部代理') });
    }).catch(() => { /* 忽略 */ }); 
  }

  private removeProxy(index: number): void {
    this.proxyList.splice(index, 1);
    // 删除的是正在编辑的行 → 关闭表单; 删除位于编辑项之前 → 下标前移 (R8-43-7)
    if (this.editing) {
      if (this.editingIndex === index) {
        this.editing = false;
        this.resetForm();
      } else if (this.editingIndex > index) {
        this.editingIndex--;
      }
    }
    if (this.activeIndex === index) {
      this.activeIndex = -1;
      TDLibService.getInstance().disableProxy().catch(() => { /* 忽略 */ });
    } else if (this.activeIndex > index) {
      // 删除位于启用项之前的代理: activeIndex 同步前移, 否则指向错误条目
      this.activeIndex--;
    }
    // auto 模式列表不足 2 个时退出自动切换, 否则定时器轮换空转 (NaN index);
    // 同时禁用 TDLib 代理并复位活动索引: 原仅置 mode, 被删项非活动时代理仍生效
    if (this.mode === 'auto' && this.proxyList.length < 2) {
      this.switcher.stopAutoSwitch();
      this.mode = 'disabled';
      this.activeIndex = -1;
      TDLibService.getInstance().disableProxy().catch(() => { /* 忽略 */ });
    }
    // 始终同步 AppConfig: 列表删空时清空单代理字段, 防止重启后旧字段迁移复活已删除代理
    this.saveProxyList();
    this.syncAppConfig();
  }

  private toggleIpv6(on: boolean): void {
    this.ipv6Enabled = on;
    AppConfig.getInstance().setPreference('proxy_ipv6', on ? 'true' : 'false');
    // 规格豁免 (R52-P2): TDLib 网络层自动处理 IPv6 连接, 本开关无独立网络语义,
    // 仅持久化用户偏好 (鸿蒙系统网络栈行为), 面板底部脚注 (proxy_footnote) 已向用户明示
  }

  
   /**
   *  MTProto → t.me/proxy?server=&port=&secret= ; SOCKS5 → t.me/socks?server=&port=&user=&pass=
   *  (user/pass 非空才带, 百分号编码); HTTP 代理不支持分享 (PC: 仅 SOCKS5/MTProto 可分享), 返回空串 */
  private buildProxyShareLink(item: TDLibProxyItem): string {
    if (item.type === 'MTProto') {
      return 'https://t.me/proxy?server=' + item.host + '&port=' + String(item.port) + '&secret=' + item.secret;
    }
    if (item.type === 'SOCKS5') {
      let link = 'https://t.me/socks?server=' + item.host + '&port=' + String(item.port);
      if (item.username.length > 0) link += '&user=' + encodeURIComponent(item.username);
      if (item.password.length > 0) link += '&pass=' + encodeURIComponent(item.password);
      return link;
    }
    return '';
  }

  
  private async copyProxyLink(link: string): Promise<void> {
    try {
      // 鸿蒙 API: pasteboard.createData(MIMETYPE_TEXT_PLAIN, text) 构造文本数据 + setData 异步
      // 写系统剪贴板 (官方语义; 写剪贴板无权限限制, 失败 reject 须 catch)
      const data = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, link);
      await pasteboard.getSystemPasteboard().setData(data);
      this.showToast(this.rs('proxy_link_copied', '已复制代理链接'));
    } catch (e) {
      this.showToast(this.rs('copy_failed', '复制失败'));
    }
  }

  
  private shareProxyAt(index: number): void {
    const item = this.proxyList[index];
    if (!item) return;
    const link = this.buildProxyShareLink(item);
    if (link.length === 0) {
      this.showToast(this.rs('proxy_http_no_share', 'HTTP 代理不支持分享链接'));
      return;
    }
    this.getUIContext().getPromptAction().showDialog({
      title: this.rs('proxy_share', '分享代理'),
      message: link,
      buttons: [
        { text: this.rs('infoact_dialog_cancel', '取消'), color: $r('app.color.pc_text_secondary') },
        { text: this.rs('copy_link', '复制链接'), color: $r('app.color.pc_accent') },
        { text: this.rs('invite_qr', '二维码'), color: $r('app.color.pc_accent') },
      ],
    }).then((res: promptAction.ShowDialogSuccessResponse) => {
      if (res.index === 1) {
        this.copyProxyLink(link);
      } else if (res.index === 2) {
        this.qrLink = link;
        this.showQr = true;
      }
    }).catch(() => { /* 忽略 */ }); 
  }

  
  private shareAllProxies(): void {
    const links: string[] = [];
    for (const item of this.proxyList) {
      const link = this.buildProxyShareLink(item);
      if (link.length > 0) links.push(link);
    }
    if (links.length === 0) {
      this.showToast(this.rs('proxy_nothing_to_share', '没有可分享的代理 (仅 SOCKS5/MTProto)'));
      return;
    }
    this.copyProxyLink(links.join('\n'));
  }

  /** 形态判定 (契约 §2.1.A): 手机 → detents 底部弹; 平板/2in1 → SheetType.CENTER 居中固定宽
   *  (deviceInfo 读取防御回退手机形态, 惯例同 LoginScreen countrySheetOptions:516-521) */
  private isPhone(): boolean {
    try {
      return deviceInfo.deviceType === 'phone';
    } catch (e) {
      // 读取失败 (异常环境): 回退手机形态 (detents 底部弹, 全形态可用)
      return true;
    }
  }

  /** 设置子页 Sheet 形态 (契约 §2.1.A): 手机 detents 半屏/全屏; 平板/2in1 CENTER
   *  居中固定宽 420vp + '85%' 高 (内容区自带 Scroll, 同 DialogsScreen folderManager /
   *  LoginScreen countrySheetOptions 惯例); showClose/dragBar true; onDisappear 复位 @Local
   *  (契约 §3 #10) + onClose 通知宿主卸载 */
  private sheetOptions(): SheetOptions {
    if (this.isPhone()) {
      return {
        detents: [SheetSize.MEDIUM, SheetSize.LARGE],
        showClose: true,
        dragBar: true,
        onDisappear: () => {
          this.resetSheetState();
          this.onClose();
        },
      };
    }
    return {
      preferType: SheetType.CENTER,
      width: 420,
      height: '85%',
      showClose: true,
      dragBar: true,
      onDisappear: () => {
        this.resetSheetState();
        this.onClose();
      },
    };
  }

  build() {
    // 宿主容器内透明占位: 面板本体经 bindSheet 窗口级呈现 — 不盖宿主遮罩、不依赖宿主
    // 容器布局 (0 高/裁切根因清零); Sheet 关闭 (遮罩/下滑/✕) → onDisappear → onClose → 宿主卸载
    Stack() {
    }
    .width('100%')
    .height('100%')
    .bindSheet($$this.sheetOpen, this.sheetBuilder(), this.sheetOptions())
  }

  @Builder
  sheetBuilder() {
    Stack() {
    Scroll() {
    Column() {
      // ===== 标题栏 =====
      // Sheet 自带窗口级遮罩 (点击收起经 onDisappear 通知宿主卸载), 面板内 ✕ 走收 Sheet 路径;
      // 样式对齐 PCPageShell 顶栏 (‹/✕ + 标题)
      Row() {
        Text(this.rs('proxy_settings', '代理设置'))
          .fontSize(15)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.pc_text'))
        Blank()
        Text('✕')
          .fontSize(15)
          .fontColor($r('app.color.pc_text_hint'))
          .width(36)
          .height(36)
          .textAlign(TextAlign.Center)
          .accessibilityText(this.rs('infoact_close', '关闭'))
          .onClick(() => { this.sheetOpen = false; })
      }
      .width('100%')
      .height(44)
      .padding({ left: 16, right: 12 })

      // ===== 当前状态副标题 (43-13: PC 高级设置入口显示 lng_connection_proxy + transport) =====
      Row() {
        Text(this.statusSubtitle())
          .fontSize(11)
          .fontColor($r('app.color.pc_text_hint'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .layoutWeight(1)
      }
      .width('100%')
      .padding({ left: 16, right: 16, bottom: 6 })

      // ===== IPv6 =====
      Row() {
        Text(this.rs('proxy_try_ipv6', '尝试 IPv6 连接'))
          .fontSize(14)
          .fontColor($r('app.color.pc_text'))
        Blank()
        Toggle({ type: ToggleType.Switch, isOn: this.ipv6Enabled })
          .onChange((on: boolean) => {
            this.toggleIpv6(on);
          })
      }
      .width('100%')
      .height(46)
      .padding({ left: 16, right: 16 })

      Divider().color($r('app.color.pc_divider'))

      // ===== 代理模式 =====
      Row() {
        Text(this.rs('proxy_mode', '代理模式'))
          .fontSize(14)
          .fontColor($r('app.color.pc_text'))
        Blank()
      }
      .width('100%')
      .padding({ left: 16, top: 10, bottom: 6 })

      Row() {
        this.modeChip(this.rs('proxy_disable', '停用代理'), 'disabled', () => {
          this.mode = 'disabled';
          this.switcher.stopAutoSwitch();
          TDLibService.getInstance().disableProxy().catch(() => { /* 忽略 */ });
          this.activeIndex = -1;
          this.saveProxyList();
          this.syncAppConfig();
        })
        this.modeChip(this.rs('proxy_custom', '自定义代理'), 'custom', () => {
          this.mode = 'custom';
          this.switcher.stopAutoSwitch();
          this.saveProxyList();
        })
        this.modeChip(this.rs('proxy_auto_switch', '自动切换'), 'auto', () => {
          this.switcher.toggleAuto(true);
        })
      }
      .width('100%')
      .padding({ left: 16, right: 16 })

      // 自动切换间隔
      if (this.mode === 'auto') {
        Row() {
          Text(this.rs('proxy_switch_interval', '切换间隔'))
            .fontSize(13)
            .fontColor($r('app.color.pc_text_secondary'))
          Blank()
          this.intervalChip(this.rs('proxy_5s', '5 秒'), 5)
          this.intervalChip(this.rs('proxy_10s', '10 秒'), 10)
        }
        .width('100%')
        .padding({ left: 16, right: 16, top: 8 })
      }

      Divider().color($r('app.color.pc_divider')).margin({ top: 10 })

      // ===== 代理列表 =====
      Row() {
        Text(this.rs('proxy_list', '代理列表'))
          .fontSize(14)
          .fontColor($r('app.color.pc_text'))
        Blank()
        // 删除全部 (R8-43-7): 列表非空时可用, 二次确认后清空并停用
        Text(this.rs('proxy_delete_all_short', '删除全部'))
          .fontSize(12)
          .fontColor(this.proxyList.length > 0 ? $r('app.color.pc_red') : $r('app.color.pc_text_hint'))
          .enabled(this.proxyList.length > 0)
          .onClick(() => {
            this.clearAllProxies();
          })
          .accessibilityText(this.rs('proxy_delete_all', '删除全部代理'))
        // 分享全部 (43-8): 拼接全部可分享代理 (SOCKS5/MTProto) 的 t.me 链接复制, 对齐 PC 列表分享
        Text(this.rs('proxy_share_all', '分享全部'))
          .fontSize(12)
          .fontColor(this.proxyList.length > 0 ? $r('app.color.pc_accent') : $r('app.color.pc_text_hint'))
          .enabled(this.proxyList.length > 0)
          .margin({ left: 12 })
          .onClick(() => {
            this.shareAllProxies();
          })
          .accessibilityText(this.rs('proxy_share_all_proxies', '分享全部代理'))
        // PasteButton 免权限剪贴板 (原裸 getData() 读剪贴板触发 API12+ 读取管控,
        // 上架审核"未告知读取剪贴板"会被驳回; 系统组件点击即临时授权)
        // 安全组件属性集不含 margin (SecurityComponentMethod 仅 width/height/borderRadius
        // /backgroundColor/fontSize/fontColor/align 等), 外包 Column 承载间距保持布局
        // 运行时语义: onClick 回调 (event: ClickEvent, result: PasteButtonOnClickResult),
        // result=SUCCESS 表示系统已临时授权本次剪贴板读取, 其余结果需提示用户未获授权
        Column() {
          PasteButton({
            text: PasteDescription.PASTE,
            icon: PasteIconStyle.LINES,
            buttonType: ButtonType.Normal,
          })
            .width(44)
            .height(32)
            .borderRadius(8)
            .onClick((event: ClickEvent, result: PasteButtonOnClickResult) => {
              if (result === PasteButtonOnClickResult.SUCCESS) {
                this.addFromClipboard();
              } else {
                this.getUIContext().getPromptAction().showToast({ message: this.rs('proxy_clipboard_denied', '未获得剪贴板访问授权') });
              }
            })
        }
        .margin({ left: 10 })
        Text('＋')
          .fontSize(18)
          .fontColor($r('app.color.pc_accent'))
          .width(32)
          .height(32)
          .textAlign(TextAlign.Center)
          .borderRadius(16)
          .margin({ left: 10 })
          .onClick(() => {
            // 添加模式: 清空编辑残留字段 (R8-43-7 编辑保存/取消后, 直接点＋仍应得到空表单)
            this.resetForm();
            this.editing = true;
          })
          .accessibilityText(this.rs('proxy_add', '添加代理'))
      }
      .width('100%')
      .padding({ left: 16, top: 10, bottom: 6 })

      if (this.proxyList.length === 0) {
        Text(this.rs('proxy_none', '暂无代理'))
          .fontSize(12)
          .fontColor($r('app.color.pc_text_hint'))
          .width('100%')
          .padding({ left: 16, bottom: 10 })
      } else {
        ForEach(this.proxyList, (item: TDLibProxyItem, index: number) => {
          // 行内追加分享按钮 (43-8): ProxyListRow 组件不含分享入口 (文件所有权外),
          // 面板侧包一层 Row 挂 ⤴ (分享对话框: 复制链接/二维码)
          Row() {
            ProxyListRow({
              item: item,
              active: index === this.activeIndex,
              onToggle: (on: boolean) => {
                this.switcher.activate(index, on);
              },
              onEdit: () => {
                this.editProxyAt(index);
              },
              onDelete: () => {
                this.removeProxy(index);
              }
            })
              .layoutWeight(1)
            Text('⤴')
              .fontSize(14)
              .fontColor($r('app.color.pc_text_hint'))
              .width(30)
              .height(30)
              .textAlign(TextAlign.Center)
              .margin({ right: 16 })
              .onClick(() => {
                this.shareProxyAt(index);
              })
              .accessibilityText(this.rs('proxy_share', '分享代理'))
          }
          .width('100%')
        }, (item: TDLibProxyItem) => item.id)
      }

      // ===== 添加/编辑表单 =====
      if (this.editing) {
        ProxyEditForm({
          type: this.type,
          host: this.host,
          port: this.port,
          username: this.username,
          password: this.password,
          secret: this.secret,
          isEditing: this.editingIndex >= 0,
          onChangeType: (t: string) => { this.type = t; },
          onChangeHost: (v: string) => { this.host = v; },
          onChangePort: (v: string) => { this.port = v; },
          onChangeUsername: (v: string) => { this.username = v; },
          onChangePassword: (v: string) => { this.password = v; },
          onChangeSecret: (v: string) => { this.secret = v; },
          onCancel: () => {
            this.editing = false;
            this.resetForm();
          },
          onAdd: () => { this.saveForm(); },
        })
      }

      Row() {
        Text(this.rs('proxy_footnote', '代理仅用于连接 Telegram 服务器 · IPv6 开关存储本地偏好'))
          .fontSize(11)
          .fontColor($r('app.color.pc_text_hint'))
      }
      .width('100%')
      .padding({ left: 16, top: 4, bottom: 12 })
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
    .padding({ top: 8, bottom: 8 })
    }
    .width('100%')
    .height('100%')
    // 面板自带不透明底色: 原无背景色, 宿主遮罩透出, 文字/图标呈"灰黑混叠"
    // (用户反馈"颜色没有统一, 应为白底黑字"); Sheet 内容区内不透明底盖住内容区
    .backgroundColor($r('app.color.pc_bg'))
    .scrollBar(BarState.Off)
    // 43-8: 代理二维码浮层 (盖住整个 Sheet 内容, 点遮罩/✕ 关闭)
    if (this.showQr) {
      this.qrOverlay()
    }
    }
    .width('100%')
    .height('100%')
  }

  
  @Builder
  qrOverlay() {
    Stack() {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor($r('app.color.pc_overlay'))
        .onClick(() => { this.showQr = false; })
      Column() {
        Row() {
          Text(this.rs('proxy_qr', '代理二维码'))
            .fontSize(15)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.pc_text'))
            .layoutWeight(1)
          Text('✕')
            .fontSize(13)
            .fontColor($r('app.color.pc_text_hint'))
            .width(22)
            .height(22)
            .textAlign(TextAlign.Center)
            .borderRadius(11)
            .backgroundColor($r('app.color.pc_hover'))
            .onClick(() => { this.showQr = false; })
        }
        .width('100%')
        QRCode(this.qrLink)
          .width(180)
          .height(180)
          .color(Color.Black)
          .backgroundColor(Color.White)
          .borderRadius(8)
          .border({ width: 1, color: $r('app.color.pc_divider') })
          .margin({ top: 14 })
        Text(this.qrLink)
          .fontSize(11)
          .fontColor($r('app.color.pc_text_hint'))
          .maxLines(2)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .margin({ top: 10 })
        Text(this.rs('copy_link', '复制链接'))
          .fontSize(12)
          .fontColor($r('app.color.pc_accent'))
          .padding({ left: 16, right: 16, top: 6, bottom: 6 })
          .borderRadius(8)
          .backgroundColor($r('app.color.pc_hover'))
          .margin({ top: 12 })
          .onClick(() => { this.copyProxyLink(this.qrLink); })
      }
      .width(280)
      .padding(20)
      .borderRadius(12)
      .backgroundColor($r('app.color.pc_header'))
    }
    .width('100%')
    .height('100%')
    .alignContent(Alignment.Center)
  }

  @Builder
  modeChip(label: string, value: string, onClick: () => void) {
    Text(label)
      .fontSize(13)
      .fontColor(this.mode === value ? Color.White : $r('app.color.pc_text_secondary'))
      .backgroundColor(this.mode === value ? $r('app.color.pc_accent') : $r('app.color.pc_input_bg'))
      .padding({ left: 14, right: 14, top: 7, bottom: 7 })
      .borderRadius(12)
      .margin({ right: 8 })
      .onClick(() => {
        onClick();
      })
  }

  @Builder
  intervalChip(label: string, seconds: number) {
    Text(label)
      .fontSize(12)
      .fontColor(this.autoInterval === seconds ? Color.White : $r('app.color.pc_text_secondary'))
      .backgroundColor(this.autoInterval === seconds ? $r('app.color.pc_accent') : $r('app.color.pc_input_bg'))
      .padding({ left: 12, right: 12, top: 5, bottom: 5 })
      .borderRadius(10)
      .margin({ left: 8 })
      .onClick(() => {
        this.autoInterval = seconds;
        this.saveProxyList();
        if (this.mode === 'auto') {
          this.switcher.startAutoSwitch();
        }
      })
  }
}
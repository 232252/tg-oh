
 /**
 * 代理启用/自动切换控制器 (纯逻辑类, 从 ProxySettingsPanel 拆出, REFACTOR_PLAN_V1 #21)
 *
 * 职责: activate 互斥锁 (auto tick / 手动操作 / 深链应用并发时后到者排队, 锁释放后执行,
 * 防 disableProxy/setProxy 交错) + 自动轮换定时器 + 连续失败熔断 (≥3 停止轮换)。
 * 面板 @State 状态经 ProxySwitcherCb 回调注入读写 (与 ComposerAttach 同范式),
 * toast 由回调注入 (面板 destroyed 判定保留在面板侧), 原实现逐字迁移, 行为零变化。
 * TDLibService 单例调用仍在本类。
 *
 * 43-5: 轮换 tick 由"定时盲换"升级为"探测后切换" (对照 PC core/proxy_rotation_manager.cpp):
 * 每跳先 pingProxy 按优选顺序探测, 仅首个可达项才 activate; 全部不可达计入连续失败熔断;
 * 成功过的代理下标写入 AppConfig proxy_rotation_preferred 优选记忆 (PC proxyRotationPreferredIndices),
 * 下次探测优先 (坏代理不会因列表序排前而被反复盲换)。
 * 43-10: 探测升级为"可达性排序优选" — 每跳并行 pingProxy 全部候选取最小往返延迟项 activate
 * (优选记忆仅作同延迟决胜), 探测延迟按代理 id 缓存, 供面板副标题展示 (43-13)。
 */
import { AppConfig, TDLibService, TDLibProxyItem, TDProxyConfig, AppContext } from '@tgoh/core';


interface ProxySwitcherCb {
  
  getProxyList: () => TDLibProxyItem[];
  
  getActiveIndex: () => number;
  
  setActiveIndex: (v: number) => void;
  
  getMode: () => string;
  
  setMode: (m: string) => void;
  
  getAutoInterval: () => number;
  
  setBusy: (b: boolean) => void;
  
  saveState: () => void;
  
  syncAppConfig: () => void;
  
  showToast: (message: string) => void;
}


export class ProxyAutoSwitcher {
  /** i18n: 按资源名取文案 (AppContext 注入上下文; 缺失/未注入回退中文字面量) */
  private rs(key: string, fallback: string, ...args: Array<string | number>): string {
    try {
      // R33 FIX-W1: getContext() → AppContext (EntryAbility 注入; 异常由 catch 回退字面量)
      return AppContext.get().resourceManager.getStringByNameSync(key, ...args);
    } catch (e) {
      // 资源缺失回退中文字面量
    }
    return fallback;
  }

  private cb: ProxySwitcherCb;
  
   /**
   *  锁释放后执行; 防 disableProxy/setProxy 交错, activeIndex 由最后请求者决定而非最后完成者) */
  private activateLock: boolean = false;
  
  private pendingIndex: number = -1;
  
  private pendingOn: boolean = false;
  
  private failCount: number = 0;
  
  private autoTimer: number = -1;
  
  private preferredCache: number[] | null = null;
  
   /**
   *  以 id 为键 (非列表下标): 列表增删导致下标错位时延迟不会张冠李戴 */
  private probeLatency: Map<string, number> = new Map();

  
  private static readonly PREFERRED_KEY: string = 'proxy_rotation_preferred';
  
  private static readonly PROBE_TIMEOUT_MS: number = 8000;

  constructor(cb: ProxySwitcherCb) {
    this.cb = cb;
  }

  
  async activate(index: number, on: boolean): Promise<void> {
    // 互斥: auto 定时器 tick / 手动点击 / 深链应用并发时, 后到者排队而非丢弃 (F18: 深链激活
    // 在锁持有期被跳过但 toast 已弹, 用户以为已生效), 锁释放后按最新请求执行
    if (this.activateLock) {
      this.pendingIndex = index;
      this.pendingOn = on;
      return;
    }
    this.activateLock = true;
    this.cb.setBusy(true);
    try {
      // 手动启用/停用前先停自动轮换, 防止 auto 定时器继续轮换覆盖手动选择;
      // auto 轮换自身的 tick 调用不停 (否则首次 tick 就清掉自己的定时器)
      if (this.cb.getMode() !== 'auto' || !on) {
        this.stopAutoSwitch();
      }
      const tdl = TDLibService.getInstance();
      if (!on) {
        if (this.cb.getMode() === 'auto') {
          // 手动停用: 退出自动切换, 防止下一跳重新启用被停用的代理
          this.cb.setMode('disabled');
        }
        await tdl.disableProxy();
        this.cb.setActiveIndex(-1);
        if (this.cb.getMode() === 'custom') this.cb.setMode('disabled');
      } else {
        const item = this.cb.getProxyList()[index];
        if (!item) return;
        // 进入时模式快照: 区分 auto tick 与手动操作 (成功路径守卫用, 见 setProxy 后)
        const modeAtEntry: string = this.cb.getMode();
        const cfg: TDProxyConfig = {
          proxyEnabled: true,
          proxyHost: item.host,
          proxyPort: item.port,
          proxyType: item.type,
          proxyUsername: item.username,
          proxyPassword: item.password,
          proxySecret: item.secret,
        };
        // 先禁用旧的再启用新的 (TDLib addProxy enable=true 会替换活动代理, 双保险)
        try { await tdl.disableProxy(); } catch (e) { /* 忽略 */ } 
        await tdl.setProxy(cfg);
        // 模式守卫: auto tick 在途时用户停用代理 (toggleAuto(false) 已置 mode 非 auto 并 disableProxy),
        // 本调用完成后不得再 setActiveIndex/setMode('custom') 复活停用项
        if (modeAtEntry === 'auto' && this.cb.getMode() !== 'auto') {
          // 本调用的 setProxy 已把 TDLib 代理启用 → 立即禁用, 防"UI 停用但代理残留生效"
          tdl.disableProxy().catch(() => { /* 忽略 */ }); 
          return;
        }
        this.cb.setActiveIndex(index);
        // 仅手动启用时置 custom; auto 轮换调用不得覆盖 'auto' 模式 (否则自动切换一启动就被改坏)
        if (this.cb.getMode() !== 'auto') this.cb.setMode('custom');
        this.failCount = 0;
        // 43-5: auto 轮换/恢复成功 → 记入优选顺序 (探测切换与启动恢复共用同一成功语义)
        if (this.cb.getMode() === 'auto') this.rememberPreferred(index);
        // auto 轮换静默成功, 避免每 5 秒 toast 轰炸
        if (this.cb.getMode() !== 'auto') {
          this.cb.showToast(this.rs('proxy_enabled_prefix', '代理已启用: ') + item.host);
        }
      }
      this.cb.saveState();
      this.cb.syncAppConfig();
    } catch (e) {
      this.failCount++;
      if (this.cb.getMode() === 'auto') {
        // auto 轮换失败静默 (前 2 次不 toast, 避免每 5 秒轰炸), 仅达熔断阈值时提示
        if (this.failCount >= 3) {
          // 连续失败: 停止轮换并提示, 避免坏代理无限重试
          this.stopAutoSwitch();
          this.cb.setMode('disabled');
          // 与 toggleAuto(false) 对称: 停用 TDLib 代理 + 复位 activeIndex, 防面板残留"当前代理"指向已停用项
          TDLibService.getInstance().disableProxy().catch(() => { /* 忽略 */ }); 
          this.cb.setActiveIndex(-1);
          this.cb.saveState();
          this.cb.syncAppConfig();
          this.cb.showToast(this.rs('proxy_auto_stopped', '自动切换连续失败, 已停止'));
        }
      } else {
        this.cb.showToast(this.rs('proxy_failed_prefix', '代理设置失败: ') + JSON.stringify(e));
      }
    } finally {
      this.cb.setBusy(false);
      this.activateLock = false;
      this.drainPending();
    }
  }

  
  private drainPending(): void {
    if (this.pendingIndex < 0) return;
    const idx = this.pendingIndex;
    const on = this.pendingOn;
    this.pendingIndex = -1;
    this.activate(idx, on);
  }

  
  toggleAuto(on: boolean): void {
    if (on) {
      if (this.cb.getProxyList().length < 2) {
        this.cb.showToast(this.rs('proxy_auto_need_2', '自动切换需要至少 2 个代理'));
        return;
      }
      this.cb.setMode('auto');
      this.startAutoSwitch();
    } else {
      this.cb.setMode('disabled');
      this.stopAutoSwitch();
      TDLibService.getInstance().disableProxy().catch(() => { /* 忽略 */ }); 
      this.cb.setActiveIndex(-1);
      this.cb.syncAppConfig();
    }
    this.cb.saveState();
  }

  
  startAutoSwitch(): void {
    this.stopAutoSwitch();
    this.failCount = 0;
    // 43-10: 首跳不盲选当前/首个代理 — 复用 rotateTick 的并行探测取最小延迟可达项
    // (原 activate(start) 直启可能命中坏代理, 与 TDLibService.tryAutoEnableProxy
    // "只取列表第一个" 同根因); 全部不可达时 failCount 累积, 由后续 tick 熔断兜底
    if (this.cb.getProxyList().length > 0) {
      this.rotateTick().catch(() => { /* 忽略 */ }); 
    }
    // 43-10: tick 并行探测全部候选取最小延迟可达项 (可达性排序), 探测超时/失败由
    // pickBestReachable 内部兜底为 -1; 全部不可达时按熔断语义计数
    this.autoTimer = setInterval(() => {
      this.rotateTick().catch(() => { /* 忽略 */ });
    }, this.cb.getAutoInterval() * 1000) as number;
  }

  
   /**
   * 43-5: 轮换 tick — 探测后切换 (对照 PC core/proxy_rotation_manager.cpp probe→switch)。
   * 43-10: 可达性排序优选 — 并行 pingProxy 全部候选取最小往返延迟项, 替代"顺序探测首个
   * 可达即换" (坏代理挂队首时不再被反复选中); 全部不可达 → 连续失败计数, ≥3 熔断停止
   * (与 activate catch 熔断共用 failCount/停机路径)。
   */
  private async rotateTick(): Promise<void> {
    if (this.cb.getMode() !== 'auto') return;
    const list = this.cb.getProxyList();
    if (list.length < 2) return;
    const best: number = await this.pickBestReachable(list);
    // 探测期间用户停用/切模式 → 放弃本次轮换 (interval 由 toggleAuto 停掉, 防在途 tick 复活)
    if (this.cb.getMode() !== 'auto') return;
    if (best < 0) {
      // 全部不可达: 熔断逻辑与 activate catch 对称 (停止轮换 + 停用 TDLib 代理 + 复位)
      this.failCount++;
      if (this.failCount >= 3) {
        this.stopAutoSwitch();
        this.cb.setMode('disabled');
        TDLibService.getInstance().disableProxy().catch(() => { /* 忽略 */ }); 
        this.cb.setActiveIndex(-1);
        this.cb.saveState();
        this.cb.syncAppConfig();
        this.cb.showToast(this.rs('proxy_auto_stopped', '自动切换连续失败, 已停止'));
      }
      return;
    }
    this.failCount = 0;
    this.rememberPreferred(best);
    if (best !== this.cb.getActiveIndex()) {
      await this.activate(best, true);
    }
  }

  
   /**
   * 43-10: 可达性排序 — 并行探测全部候选 (单候选受 PROBE_TIMEOUT_MS 上限), 返回最小往返延迟
   * 可达项下标; 优选记忆 (buildProbeOrder) 仅作同延迟决胜序; 全部不可达返回 -1。
   * 并行而非顺序: 顺序探测遇坏代理挂队首时收敛时间 = 超时×N, 并行收敛 = 最慢单个超时。
   */
  private async pickBestReachable(list: TDLibProxyItem[]): Promise<number> {
    // probeLatency 以代理 id 为键只增不删: 代理被删除后陈旧延迟残留 (面板副标题可能显示
    // 已删除代理的延迟) — 探测前按当前列表清理不在库条目 (38-entry-pc-settings.md:127)
    const liveIds: Set<string> = new Set(list.map((p: TDLibProxyItem): string => p.id));
    for (const k of this.probeLatency.keys()) {
      if (!liveIds.has(k)) this.probeLatency.delete(k);
    }
    const order: number[] = this.buildProbeOrder(list.length);
    const lat: number[] = [];
    await Promise.all(order.map((idx: number): Promise<void> => {
      if (idx < 0 || idx >= list.length) return Promise.resolve();  // 列表并发增删后的越界守卫
      return this.probeProxy(list[idx]).then((sec: number) => {
        // 逐项记录延迟供面板副标题展示 (43-13); -1 覆盖旧值, 防坏代理显示陈旧延迟
        this.probeLatency.set(list[idx].id, sec < 0 ? -1 : Math.round(sec * 1000));
        lat[idx] = sec;
      });
    }));
    let best: number = -1;
    for (const idx of order) {
      if (lat[idx] !== undefined && lat[idx] >= 0) { best = idx; break; }
    }
    for (const idx of order) {
      if (lat[idx] !== undefined && lat[idx] >= 0 && lat[idx] < lat[best]) best = idx;
    }
    return best;
  }

  
   /**
   * 43-5: TDLib pingProxy 探测单候选 (真实协议握手, 比 TCP 探测可靠)。
   * pingProxy 入参是完整 proxy 对象 (td_api.h: pingProxy{proxy} → Seconds, tl 16025), 非 id;
   * 本地列表未持久化 TDLib 代理 id, 由列表项直接构造 proxy 对象。
   * 自设 8s 竞速超时: 不可达代理在 TDLib 侧可能等到 send 15s 超时, 轮换不能等那么久;
   * 迟到结果经 settled 守卫丢弃, 无 unhandled rejection。
   * 43-10: 返回往返延迟秒数 (>=0 可达, -1 不可达/超时), 供可达性排序与延迟展示 (43-13)。
   */
  private probeProxy(item: TDLibProxyItem): Promise<number> {
    const tdl = TDLibService.getInstance();
    let timer: number = -1;
    return new Promise<number>((resolve) => {
      let settled = false;
      const finish = (sec: number): void => {
        if (settled) return;
        settled = true;
        if (timer >= 0) clearTimeout(timer);
        resolve(sec);
      };
      timer = setTimeout(() => { finish(-1); }, ProxyAutoSwitcher.PROBE_TIMEOUT_MS);
      // Y02a 收敛: pingProxy 封装 (入参完整 proxy 对象, 返回 RTT 秒; 调用侧自设 8s 竞速超时语义保留)
      tdl.pingProxy(ProxyAutoSwitcher.buildProxyObject(item)).then((seconds: number) => {
        finish(seconds !== undefined && seconds !== null && seconds >= 0 ? seconds : -1);
      }).catch(() => { finish(-1); });
    });
  }

  
   /**
   *  切换器不依赖域类 → 就地复制, 字段对照 td_api.h: proxy{server,port,type},
   *  proxyTypeSocks5{username,password} / proxyTypeHttp{username,password,http_only} /
   *  proxyTypeMtproto{secret}) */
  private static buildProxyObject(item: TDLibProxyItem): Record<string, Object> {
    let typeObj: Record<string, Object>;
    if (item.type === 'MTProto') {
      typeObj = { '@type': 'proxyTypeMtproto', 'secret': item.secret || '' };
    } else if (item.type === 'HTTP') {
      // http_only=false: 常规 HTTP 代理走 CONNECT 隧道可承载 MTProto 流量
      typeObj = {
        '@type': 'proxyTypeHttp',
        'username': item.username || '',
        'password': item.password || '',
        'http_only': false,
      };
    } else {
      typeObj = {
        '@type': 'proxyTypeSocks5',
        'username': item.username || '',
        'password': item.password || '',
      };
    }
    return {
      '@type': 'proxy',
      'server': item.host,
      'port': item.port,
      'type': typeObj,
    };
  }

  
  private buildProbeOrder(listLen: number): number[] {
    const prefs: number[] = [];
    for (const idx of this.loadPreferred()) {
      if (idx >= 0 && idx < listLen && prefs.indexOf(idx) < 0) prefs.push(idx);
    }
    const order: number[] = prefs.slice();
    for (let i = 0; i < listLen; i++) {
      if (prefs.indexOf(i) < 0) order.push(i);
    }
    return order;
  }

  
  private loadPreferred(): number[] {
    if (this.preferredCache !== null) return this.preferredCache;
    this.preferredCache = [];
    try {
      const raw = AppConfig.getInstance().getPreference(ProxyAutoSwitcher.PREFERRED_KEY, '[]') as string;
      const arr = JSON.parse(raw) as number[];
      if (Array.isArray(arr)) {
        this.preferredCache = arr.filter((v: number): boolean => typeof v === 'number');
      }
    } catch (e) {
      // 解析失败视为无记忆
    }
    return this.preferredCache;
  }

  
   /**
   *  成功过的代理下次探测优先, 坏代理不再因列表序排前被反复盲换) */
  private rememberPreferred(index: number): void {
    const prefs = this.loadPreferred();
    const i = prefs.indexOf(index);
    if (i >= 0) prefs.splice(i, 1);
    prefs.unshift(index);
    AppConfig.getInstance().setPreference(ProxyAutoSwitcher.PREFERRED_KEY, JSON.stringify(prefs));
  }

  
  getProbeLatency(id: string): number {
    const v = this.probeLatency.get(id);
    return v === undefined ? -1 : v;
  }

  
  stopAutoSwitch(): void {
    if (this.autoTimer >= 0) {
      clearInterval(this.autoTimer);
      this.autoTimer = -1;
    }
  }
}
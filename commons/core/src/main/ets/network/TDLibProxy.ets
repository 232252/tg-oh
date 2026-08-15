/**
 * 代理域操作 (从 TDLibService 拆出 2026-08-06 V163; 查询/探测/恢复组 2026-08-11 R53 Y10)
 *
 * TDLibService god object (拆分起点 2982 行/223 方法, 现 ≈5.2k 行 — 不逐轮精确更新, R53 P3C 登记) 按域拆分的第一单元:
 * - 无跨域依赖, 仅需底层 send 函数 (由 TDLibService 注入, 解耦域类与 TDLibClient)
 * - TDLibService 组合委托: 方法签名不变, 调用点零改动
 * - 后续按此模式拆 聊天/媒体/贴纸/统计/账号 等域
 *
 * 域范围 (03-tdlib-media-proxy.md:95 进度表):
 *   ① V163: setProxy/editProxy/getProxies (代理配置)
 *   ③ V165 (R53 Y10): restoreProxy (启动恢复) + getActiveProxyId/pingProxyOnce/
 *      tryAutoEnableProxy/probeHost (查询/探测组 — TDLibService 登录降级链
 *      sendWithDirectFallback 消费) + AppConfig 代理持久化键 (proxy_list_v2 等)
 *   ④ 待迁: removeProxy/disableProxy (仍留 TDLibService 薄转发)
 */

import { socket } from '@kit.NetworkKit';
import { Logger } from '../system/Logger';
import { AppConfig } from '../service/AppConfig';
import { proxyItemToConfig, findActiveProxyId, findProxyObjectById } from './tdtools/ProxyPayloads';

const L: Logger = Logger.module('TDLibProxy');

/** 代理配置 (setProxy/editProxy 入参), 与 AppConfig 字段对齐 */
export interface TDProxyConfig {
  proxyEnabled: boolean;
  proxyHost: string;
  proxyPort: number;
  proxyType: string;     // 'SOCKS5' | 'MTProto' | 'HTTP'
  proxyUsername: string;
  proxyPassword: string;
  proxySecret: string;
}

/** 代理列表项 (AppConfig proxy_list_v2 持久化结构, 与 ProxySettingsPanel 对齐) */
export interface TDLibProxyItem {
  id: string;
  type: string;
  host: string;
  port: number;
  username: string;
  password: string;
  secret: string;
}

/** TDLib 请求发送函数 (与 TDLibService.send 同签名) */
export type ProxySendFn = (method: string, params: Record<string, Object | null>, timeoutMs?: number) => Promise<Record<string, Object>>;

export class TDLibProxy {
  private sendFn: ProxySendFn;

  constructor(sendFn: ProxySendFn) {
    this.sendFn = sendFn;
  }

  /** 配置代理。对照 td_api.tl: addProxy { enable:true } 即激活, 无需再 enableProxy。
   *  proxyType: 'SOCKS5' | 'MTProto' | 'HTTP'。
   *  proxyEnabled=false 时调用 disableProxy 关闭代理。 */
  async setProxy(cfg: TDProxyConfig): Promise<void> {
    if (!cfg.proxyEnabled) {
      try { await this.sendFn('disableProxy', {}); } catch (_e) { /* 未授权前 disableProxy 也可调 */ }
      return;
    }
    await this.sendFn('addProxy', {
      'proxy': TDLibProxy.buildProxyObject(cfg),
      'enable': true,
      'comment': 'login',
    });
  }

  /**
   * 编辑既有代理。对照 td_api.tl: editProxy { proxy_id, proxy, enable, comment }。
   * 注意: addProxy 与 editProxy 都要求完整 proxy 对象 (type 内嵌字段全部给出);
   * editProxy 按 id 原地更新, 不会产生冗余代理条目 (addProxy 对相同 server:port:type
   * 也是更新既有条目, 但 server:port 变化时会新建)。proxy_id 由 getProxies 反查。
   */
  async editProxy(proxyId: number, cfg: TDProxyConfig): Promise<void> {
    await this.sendFn('editProxy', {
      'proxy_id': proxyId,
      'proxy': TDLibProxy.buildProxyObject(cfg),
      'enable': true,
      'comment': 'login',
    });
  }

  /** 构造 td_api proxy 对象: type 字段按类型映射 proxyTypeSocks5/proxyTypeHttp/proxyTypeMtproto。
   *  proxyTypeHttp 为 HTTP 代理 (CONNECT 隧道), 适配鸿蒙 getDefaultHttpProxy 读取的系统代理 */
  private static buildProxyObject(cfg: TDProxyConfig): Record<string, Object> {
    let proxyTypeObj: Record<string, Object>;
    if (cfg.proxyType === 'MTProto') {
      proxyTypeObj = { '@type': 'proxyTypeMtproto', 'secret': cfg.proxySecret || '' };
    } else if (cfg.proxyType === 'HTTP') {
      // td_api.tl: proxyTypeHttp { username, password, http_only } —
      // http_only=true 表示仅支持 HTTP 请求、不支持 MTProto 端口的透明 TCP 连接;
      // 系统/常规 HTTP 代理走 CONNECT 隧道可承载 MTProto, 传 false
      proxyTypeObj = {
        '@type': 'proxyTypeHttp',
        'username': cfg.proxyUsername || '',
        'password': cfg.proxyPassword || '',
        'http_only': false,
      };
    } else {
      proxyTypeObj = {
        '@type': 'proxyTypeSocks5',
        'username': cfg.proxyUsername || '',
        'password': cfg.proxyPassword || '',
      };
    }
    return {
      '@type': 'proxy',
      'server': cfg.proxyHost,
      'port': cfg.proxyPort,
      'type': proxyTypeObj,
    };
  }

  /** AppConfig 代理持久化键 (proxy_list_v2 结构, 与 ProxySettingsPanel 对齐; V165 自 TDLibService 随迁) */
  private static readonly PROXY_STORE_KEY: string = 'proxy_list_v2';
  private static readonly PROXY_MODE_KEY: string = 'proxy_mode';
  private static readonly PROXY_ACTIVE_KEY: string = 'proxy_active_index';

  /** F27 (R53 18-core-pc P2-2/P2-4 销项): 深链代理应用后持久化唯一实现 —
   *  tg://proxy (系统深链 DeepLinkService) / tg://proxy|socks (应用内 TGLinkRouter)
   *  双入口收敛于此, 替换原 DeepLinkService.persistDeepLinkProxy 与
   *  TGLinkRouter.applySocksDeepLink 内各自 ~45 行重复体 (分叉风险: 一方加字段另一方漏改)。
   *  写入 proxy_list_v2/活动索引/mode 与 AppConfig 单代理字段 (与 ProxySettingsPanel
   *  saveProxyList/syncAppConfig 格式一致, 面板未打开时深链代理重启后仍生效 — restoreProxy 消费)。
   *  查重: 同 host:port:type 视为重复 (与面板一致), 已存在则刷新全部认证字段
   *  (username/password/secret 以本次链接参数为准, 后到覆盖 — tdesktop 应用链接语义;
   *  原 socks 入口仅刷 user/pass、proxy 入口仅刷 secret, 统一后同 id 项不再残留旧认证);
   *  mode 非 auto 时置 custom (auto 轮换中深链应用代理不打断轮换, 与面板 activate 一致)。
   *  异常不抛 (持久化失败不影响已应用的 TDLib 代理) */
  static persistProxyItem(cfg: TDProxyConfig): void {
    try {
      const c = AppConfig.getInstance();
      const item: TDLibProxyItem = {
        id: cfg.proxyHost + ':' + String(cfg.proxyPort) + ':' + cfg.proxyType,
        type: cfg.proxyType,
        host: cfg.proxyHost,
        port: cfg.proxyPort,
        username: cfg.proxyUsername,
        password: cfg.proxyPassword,
        secret: cfg.proxySecret,
      };
      let raw = c.getPreference(TDLibProxy.PROXY_STORE_KEY, '[]') as string;
      if (raw === null || raw === undefined || raw.length === 0) raw = '[]';
      let list: TDLibProxyItem[] = [];
      try {
        const arr = JSON.parse(raw) as TDLibProxyItem[];
        list = arr ? arr : [];
      } catch (e) {
        list = [];
      }
      let idx = list.findIndex((p: TDLibProxyItem): boolean => p.id === item.id);
      if (idx < 0) {
        list.push(item);
        idx = list.length - 1;
      } else {
        list[idx].username = item.username;
        list[idx].password = item.password;
        list[idx].secret = item.secret;
      }
      c.setPreference(TDLibProxy.PROXY_STORE_KEY, JSON.stringify(list));
      c.setPreference(TDLibProxy.PROXY_ACTIVE_KEY, String(idx));
      // 模式: 非 auto 时置 custom; auto 轮换中深链应用代理不打断轮换 (与面板 activate 一致)
      const prevMode = c.getPreference(TDLibProxy.PROXY_MODE_KEY, 'disabled') as string;
      if (prevMode !== 'auto') {
        c.setPreference(TDLibProxy.PROXY_MODE_KEY, 'custom');
      }
      // 同步 AppConfig 单代理字段 (SettingsPanel 内联区以 AppConfig 为种子, 两入口状态收敛)
      c.proxyEnabled = true;
      c.proxyHost = cfg.proxyHost;
      c.proxyPort = cfg.proxyPort;
      c.proxyType = cfg.proxyType;
      c.proxyUsername = cfg.proxyUsername;
      c.proxyPassword = cfg.proxyPassword;
      c.proxySecret = cfg.proxySecret;
      c.save().catch(() => { /* ignore */ });
    } catch (e) {
      // 深链代理持久化失败不影响已应用的 TDLib 代理
    }
  }

  /**
   * 启动时把 UI 面板持久化的代理状态同步回 TDLib (原 TDLibService.restoreProxy, V165 下沉)。
   * 关键事实 (TDLib 源码 ConnectionCreator::init_proxies):
   *   addProxy{enable:true} 会把活动代理持久化到本地数据库 (proxy_active_id),
   *   每次启动 TDLib 自动恢复活动代理 —— 这是"上次还能用"的原因。
   * 因此:
   *   - 面板有活动代理 (custom/auto + 有效项) → 恢复它 (tdesktop 行为);
   *   - 面板无活动代理 → **不干预**。早期版本在此处无条件 disableProxy,
   *     把数据库持久化的可用代理清掉 (面板默认 disabled ≠ 用户没有代理),
   *     导致国内直连 Telegram 超时 (被墙) —— 本次修复的重点。
   * 代理不可达时由登录页提示用户检查代理软件 (不自动降级, 自动降级会适得其反)。
   * 必须在 setup() 之后调用 (EntryAbility 恢复链 restoreAll → restoreProxy)。
   */
  async restoreProxy(): Promise<void> {
    try {
      const c = AppConfig.getInstance();
      const mode = c.getPreference(TDLibProxy.PROXY_MODE_KEY, 'disabled') as string;
      const activeIndex = Number(c.getPreference(TDLibProxy.PROXY_ACTIVE_KEY, '-1'));
      let raw = c.getPreference(TDLibProxy.PROXY_STORE_KEY, '[]') as string;
      if (raw === null || raw === undefined || raw.length === 0) raw = '[]';
      let list: TDLibProxyItem[] = [];
      try {
        const parsed = JSON.parse(raw) as TDLibProxyItem[];
        list = parsed !== null && parsed !== undefined ? parsed : [];
      } catch (e) {
        list = [];
      }
      if ((mode === 'custom' || mode === 'auto') && activeIndex >= 0 && activeIndex < list.length) {
        const item = list[activeIndex];
        if (item && item.host.length > 0 && item.port > 0) {
          const cfg: TDProxyConfig = proxyItemToConfig(item);
          await this.setProxy(cfg);
          L.info('restoreProxy 恢复: %{public}s:%{public}d', item.host, item.port);
          return;
        }
      }
      // 面板无活动代理 → 不干预: 保留 TDLib 数据库自动恢复的活动代理/直连状态
      L.info('restoreProxy 不干预 (mode=%{public}s, idx=%{public}d, n=%{public}d)',
        mode, activeIndex, list.length);
    } catch (e) {
      L.warn('restoreProxy 异常: %{public}s', JSON.stringify(e));
    }
  }

  /**
   * 当前活动代理 id (getProxies 里 is_enabled 的那个), 0=直连。
   * TDLib 会把活动代理持久化到本地数据库, 重启自动恢复; 面板状态可能过期,
   * 判断"当前是否有代理"必须以 TDLib 实际状态为准。
   * 仅供 TDLibService.sendWithDirectFallback 登录降级链调用 (V165 下沉)。
   */
  async getActiveProxyId(): Promise<number> {
    try {
      const res = await this.sendFn('getProxies', {});
      const proxies = (res['proxies'] as Record<string, Object>[]) ?? [];
      return findActiveProxyId(proxies);
    } catch (e) {
      // 查询失败视为无活动代理
    }
    return 0;
  }

  /** TDLib 原生代理探测 (真实协议握手, 比 socket TCP 探测可靠)。返回 RTT 秒, 不可达返回 -1。
   *  43-1 修复: pingProxy 入参是完整 proxy 对象而非 proxy_id, 且本 fork 无 timeout 字段
   *  (td_api.tl:16025 `pingProxy proxy:proxy = Seconds`) —— 旧实现传 {'proxy_id': id, 'timeout': 3.0}
   *  字段错配, TDLib 反序列化必失败 → 恒返回 -1 → 登录降级误判"活动代理不可达"并误停可用代理。
   *  现先从 getProxies (tl:16021, 返回 addedProxies; 元素 addedProxy tl:10016 含 proxy 子对象
   *  tl:8781 server/port/type) 按 id 取对应 proxy 子对象, 再传 pingProxy 探测。
   *  仅供 TDLibService.sendWithDirectFallback 登录降级链调用 (V165 下沉)。 */
  async pingProxyOnce(proxyId: number): Promise<number> {
    try {
      const res = await this.sendFn('getProxies', {});
      const proxies = (res['proxies'] as Record<string, Object>[]) ?? [];
      const proxyObj: Record<string, Object> | null = findProxyObjectById(proxies, proxyId);
      if (proxyObj === null) return -1;  // 活动代理已被删除, 视为不可达
      const ping = await this.sendFn('pingProxy', { 'proxy': proxyObj });
      const seconds = ping['seconds'] as number;
      return seconds !== undefined && seconds !== null ? seconds : -1;
    } catch (e) {
      return -1;
    }
  }

  /**
   * 直连超时 (国内直连 Telegram 不可达/DNS 污染) 且面板有代理时, 启用列表第一个可达的代理。
   * 场景: 用户配置的局域网代理是唯一通路; 面板 mode 可能因历史原因不是 custom,
   *       所以不看 mode, 只要求 TDLib 当前无活动代理且面板列表非空。
   * 仅供 TDLibService.sendWithDirectFallback 登录降级链调用 (V165 下沉)。
   */
  async tryAutoEnableProxy(): Promise<boolean> {
    try {
      const c = AppConfig.getInstance();
      let raw = c.getPreference(TDLibProxy.PROXY_STORE_KEY, '[]') as string;
      if (raw === null || raw === undefined || raw.length === 0) raw = '[]';
      let list: TDLibProxyItem[] = [];
      try {
        const parsed = JSON.parse(raw) as TDLibProxyItem[];
        list = parsed !== null && parsed !== undefined ? parsed : [];
      } catch (e) {
        list = [];
      }
      if (list.length === 0) return false;
      const item = list[0];
      if (!item || item.host.length === 0 || item.port <= 0) return false;
      // 探测可达才启用 (4 秒: 域名 DNS 解析需要时间), 避免启用坏代理再卡 15 秒
      const reachable: boolean = await this.probeHost(item.host, item.port);
      if (!reachable) {
        L.warn('代理 %{public}s:%{public}d 不可达, 不启用', item.host, item.port);
        return false;
      }
      const cfg: TDProxyConfig = proxyItemToConfig(item);
      await this.setProxy(cfg);
      c.setPreference(TDLibProxy.PROXY_MODE_KEY, 'custom');
      c.setPreference(TDLibProxy.PROXY_ACTIVE_KEY, '0');
      L.info('直连超时, 自动启用代理 %{public}s:%{public}d', item.host, item.port);
      return true;
    } catch (e) {
      return false;
    }
  }

  /**
   * TCP 连通性探测 (启用面板代理前验证可达性, 4 秒超时; 仅 tryAutoEnableProxy 内部调用)。
   * TDLib 对不可达代理不会快速失败 (内部持续重试), 表现为所有请求超时;
   * 先探测可避免把应用拖入 15 秒超时-降级-重试的慢路径。
   */
  private async probeHost(host: string, port: number): Promise<boolean> {
    return await new Promise<boolean>((resolve) => {
      let tcp: socket.TCPSocket | undefined = undefined;
      let done = false;
      const finish = (ok: boolean): void => {
        if (done) return;
        done = true;
        clearTimeout(timerId);
        if (tcp !== undefined) {
          try { tcp.close(); } catch (e) { /* ignore */ }
        }
        resolve(ok);
      };
      const timerId = setTimeout(() => { finish(false); }, 4000) as number;
      try {
        // 官方语义 (@kit.NetworkKit socket): constructTCPSocketInstance 创建 TCP 客户端;
        // connect(TCPConnectOptions{address, timeout}) 异步连接, 超时/失败走 reject —
        // 与外部 4s 兜底定时器双保险; 本仓仅代理场景用 socket (主网络栈走 TDLib native,
        // 见 docs/pitfalls/kit-network.md §2)
        tcp = socket.constructTCPSocketInstance();
        tcp.connect({ address: { address: host, port: port }, timeout: 4000 }).then(() => {
          finish(true);
        }).catch(() => {
          finish(false);
        });
      } catch (e) {
        finish(false);
      }
    });
  }
}

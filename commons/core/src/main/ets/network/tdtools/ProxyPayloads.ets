// 代理载荷纯构造/形状工具 — 自 R16 拆分 (源: network/TDLibService.ets 代理域, 逻辑逐字迁移)
// 载荷本体 (td_api proxy 对象) 见 network/TDLibProxy.buildProxyObject (V163 已拆分);
// 本文件承载 TDLibService 侧无状态换算: 持久化列表项 → setProxy 入参 (TDProxyConfig),
// getProxies 响应形状查询 (活动代理 id / 按 id 取 proxy 子对象)。

import { TDProxyConfig, TDLibProxyItem } from '../TDLibProxy';

/** 由本地列表项构造 setProxy 入参 (AppConfig proxy_list_v2 持久化结构 → TDProxyConfig,
 *  与 ProxySettingsPanel 对齐; username/password/secret 缺失补空串)。 */
export function proxyItemToConfig(item: TDLibProxyItem): TDProxyConfig {
  return {
    proxyEnabled: true,
    proxyHost: item.host,
    proxyPort: item.port,
    proxyType: item.type,
    proxyUsername: item.username !== undefined ? item.username : '',
    proxyPassword: item.password !== undefined ? item.password : '',
    proxySecret: item.secret !== undefined ? item.secret : '',
  };
}

/** getProxies 响应中找活动代理 id (is_enabled 的那个), 无则 0 (直连)。 */
export function findActiveProxyId(proxies: Record<string, Object>[]): number {
  for (const p of proxies) {
    if (p['is_enabled'] === true) {
      return p['id'] as number;
    }
  }
  return 0;
}

/** getProxies 响应中按 id 取 proxy 子对象 (addedProxy.proxy, tl:8781 server/port/type), 未找到返回 null。 */
export function findProxyObjectById(proxies: Record<string, Object>[], proxyId: number): Record<string, Object> | null {
  for (const p of proxies) {
    if (p['id'] === proxyId) {
      return p['proxy'] as Record<string, Object>;
    }
  }
  return null;
}

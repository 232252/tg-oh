/**
 * URL 工具 (R37 FIX-21: 合并 TGEntityActions/TGCaptionText 同款实现, 组件间不再互持镜像)。
 * 提取 http(s) 链接主机名 (小写, 去 userinfo/端口; 非 http(s) 返回空串跳过确认)。 */
export function hostOf(url: string): string {
  const u = url.toLowerCase();
  let rest = u;
  if (u.startsWith('http://')) {
    rest = u.substring(7);
  } else if (u.startsWith('https://')) {
    rest = u.substring(8);
  } else {
    return '';
  }
  const slash = rest.indexOf('/');
  const q = rest.indexOf('?');
  const h = rest.indexOf('#');
  let end = rest.length;
  if (slash >= 0 && slash < end) end = slash;
  if (q >= 0 && q < end) end = q;
  if (h >= 0 && h < end) end = h;
  let host = rest.substring(0, end);
  const at = host.lastIndexOf('@');
  if (at >= 0) host = host.substring(at + 1);
  const colon = host.indexOf(':');
  return colon >= 0 ? host.substring(0, colon) : host;
}

/**
 * R63 S-2: WebApp 加载 URL 安全校验 — bot 消息里的 web_app URL 属不可信输入, 挂载前
 * 拦截明文与非公网地址 (业界 SSRF 校验同款规则):
 *  - 仅放行 https:// (http 明文拒绝);
 *  - host 拒绝 localhost/*.local/.internal、环回/私有/链路本地位段的 IP 字面量
 *    (127/8, 0/8, 10/8, 172.16-31, 192.168/16, 169.254/16) 与 IPv6 环回/ULA/链路本地
 *    (::1, fc00::/7, fe80::/10, ::)。
 * 返回 true = 应拦截 (不挂载 Web, 显示不支持占位)。
 */
export function isBlockedWebAppUrl(url: string): boolean {
  if (!url.toLowerCase().startsWith('https://')) return true;
  const host = hostOf(url);
  if (host.length === 0) return true;
  if (host === 'localhost' || host.endsWith('.localhost')
    || host.endsWith('.local') || host.endsWith('.internal')) return true;
  // IPv6 字面量: 整体拦截环回/ULA/链路本地/未指定 (webapp 场景无公网 IPv6 直连需求, 全拦简化)
  if (host.indexOf(':') >= 0) return true;
  const parts = host.split('.');
  if (parts.length === 4 && parts.every((p: string): boolean => /^\d{1,3}$/.test(p))) {
    const a = Number(parts[0]);
    const b = Number(parts[1]);
    if (a === 127 || a === 0 || a === 10) return true;                       // 环回/本网/私有 10/8
    if (a === 172 && b >= 16 && b <= 31) return true;                         // 私有 172.16/12
    if (a === 192 && b === 168) return true;                                  // 私有 192.168/16
    if (a === 169 && b === 254) return true;                                  // 链路本地 169.254/16
    if (a === 100 && b >= 64 && b <= 127) return true;                        // CGNAT 100.64/10 (保留)
  }
  return false;
}

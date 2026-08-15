/**
 * Telegram 站内链接应用内路由 (t.me / telegram.me / tg://)
 * 消息内链接、内联键盘 URL 按钮、链接预览卡片统一入口:
 *   t.me/c/<peer>/<msgId>       → 私有频道/群消息链接 → getChat 解析 + 打开会话并跳转消息
 *   t.me/<username>[/<msgId>]   → 公开会话 → searchPublicChat + 打开 (可选跳消息)
 *   t.me/s/<name>               → 频道预览链接 → 按 username 解析 (失败不落浏览器)
 *   t.me/+<hash> / joinchat     → 邀请链接 → joinChatByInviteLink 加入后打开
 *   t.me/addstickers|addemoji|addlist → 命令型链接 → 贴纸/表情集安装、聊天文件夹加入 (其余表内命令返回 false)
 *   tg://resolve/msg/join/proxy/socks/login → 就地解析 (proxy/socks 应用内确认后应用并持久化 —
 *   R49 F75 确认框前置, F27 (R53 18-core-pc P2-4) 收敛: proxy 原经 startAbility 系统回路由
 *   EntryAbility 标准处理, 现与 socks 同为应用内直办, 消除系统往返/后台受限失败面;
 *   持久化双入口收敛 TDLibProxy.persistProxyItem;
 *   login 确认其他设备扫码登录 — Ready 态 confirmQrCodeAuthentication, 确认框前置 (R52 F013);
 *   分支判据统一 host 段精确匹配 (tgDeepLinkHost), 防 query 参数值含 '/msg' 等子串误判, R27-L5)
 *   其余 tg:// 命令 → getDeepLinkInfo 拉服务器文案 toast 展示 (未知链接返回 false 提示)
 * 其余 URL → 返回 false, 调用方走系统浏览器
 * 打开优先本地快路径: Dialogs 会话表 (getById / __tdChat|__tdUser.username 匹配, 含归档) +
 * username→chatId 小缓存 (TTL 24h, 防改名/删号后失效); 未命中才走 TDLib RPC (统一 5s 短超时, 防长时间卡顿);
 * 解析失败返回 false, 调用方对站内链接 toast 提示而非静默跳浏览器。
 */
// @kit.AbilityKit: common.UIAbilityContext 为深链路由上下文 (startAbility 出系统拨号用, 经 WantHost 单入口)
import { common } from '@kit.AbilityKit';
// R34 FIX-O6: 非 UI 静态类 toast 经窗口 UIContext (PermissionManager.showToast 先例:
// window.getLastWindow(AppContext.get()) → getUIContext().getPromptAction().showToast);
// 弃用模块级 promptAction.showToast (API 12+ 弃用, 见 TGLinkRouter.showToast)
import { window, promptAction } from '@kit.ArkUI';
import { TDLibService, TDProxyConfig, TDAuthState } from '../../network/TDLibService';
import { TDLibProxy } from '../../network/TDLibProxy';
import { AppContext } from '../../service/AppContext';
import { WantHost } from '../../platform/WantHost';
import { NotificationCenter, TGEvent } from '../../service/NotificationCenter';
import { Dialogs } from '../../data/Dialogs';
import { UiStore } from '../../state/UiStore';
import { rs } from '../../service/ResText';
import { Logger } from '../../system/Logger';

const L: Logger = Logger.module('TGLinkRouter');

const CHANNEL_ID_OFFSET = 1000000000000;
/** username→chatId 缓存条目 (chatId + 写入时间戳, TTL 判定用) */
interface UsernameCacheEntry {
  chatId: number;
  ts: number;
}
/** username→chatId 本地缓存 (searchPublicChat 成功后写入, 命中免 RPC; 上限 100 满则淘汰最旧, TTL 24h 防改名/删号后指向错误会话) */
const USERNAME_CHAT_CACHE: Map<string, UsernameCacheEntry> = new Map();
const USERNAME_CHAT_CACHE_MAX = 100;
/** 缓存有效期 (ms): 到期回源 searchPublicChat 重新解析 */
const USERNAME_CHAT_CACHE_TTL_MS = 24 * 60 * 60 * 1000;

/** t.me 表内命令但 TDLib 无对应动作 (tdesktop TryConvertUrlToLocal 命令表; 均为 Telegram 保留名, 不按 username 误解析)。
 *  proxy/socks 保留在表中 (裸命令 t.me/proxy、t.me/socks 无参数仍是保留名须拒绝); 带 server+port 参数的
 *  代理链接由 open() 的 F77 分支在表判定前放开 (转 tg://proxy|socks 就地应用, 见 open() 注释) */
const TME_UNSUPPORTED_COMMANDS: string[] = ['addtheme', 'addstyle', 'setlanguage', 'confirmphone',
  'iv', 'socks', 'proxy', 'invoice', 'bg', 'm', 'nft', 'auction', 'call', 'newbot'];

/** 写 username 缓存 (统一小写键; 满上限淘汰最旧, 淘汰模式同 CaptionSegments) */
function cacheUsernameChat(username: string, chatId: number): void {
  if (USERNAME_CHAT_CACHE.size >= USERNAME_CHAT_CACHE_MAX) {
    const firstKey = USERNAME_CHAT_CACHE.keys().next();
    if (!firstKey.done) {
      USERNAME_CHAT_CACHE.delete(firstKey.value);
    }
  }
  const entry: UsernameCacheEntry = { chatId: chatId, ts: Date.now() };
  USERNAME_CHAT_CACHE.set(username.toLowerCase(), entry);
}

export class TGLinkRouter {
  /** 是否 Telegram 站内链接 (tg:// 或 t.me/telegram.me 域名起头, 含裸域名/子路径/查询)。
   *  按域名校验而非全文包含: 防 https://x.com/?u=t.me/foo 这类查询串内嵌 t.me 的普通链接
   *  误判为站内链接 (误判 → 调用方 toast "无法在应用内打开" 而非浏览器打开, 且徒耗解析 RPC) */
  static isTelegramLink(url: string): boolean {
    const u = url.toLowerCase().trim();
    if (u.startsWith('tg://')) return true;
    let rest = u;
    const schemeIdx = rest.indexOf('://');
    if (schemeIdx >= 0) {
      rest = rest.substring(schemeIdx + 3);
    }
    return rest === 't.me' || rest.startsWith('t.me/') || rest.startsWith('t.me?') || rest.startsWith('t.me#') ||
      rest === 'telegram.me' || rest.startsWith('telegram.me/') || rest.startsWith('telegram.me?') ||
      rest.startsWith('telegram.me#');
  }

  /** 应用内打开。返回 true=已应用内处理, false=调用方决定 (站内链接 toast 提示, 普通链接浏览器兜底) */
  static async open(url: string, ctx: common.UIAbilityContext): Promise<boolean> {
    const u = url.trim();
    if (u.length === 0 || !TGLinkRouter.isTelegramLink(u) || ctx === undefined) return false;
    if (u.toLowerCase().startsWith('tg://')) {
      return await TGLinkRouter.openTgDeepLink(u, ctx);
    }
    let path = u;
    const schemeIdx = path.indexOf('://');
    if (schemeIdx >= 0) {
      path = path.substring(schemeIdx + 3);
    }
    // t.me / telegram.me 域名一视同仁剥前缀; query 需在 split('?') 丢弃前先提取 (share 命令解析 url/text 用)
    path = path.replace(/^(t\.me|telegram\.me)\/?/i, '');
    const queryIdx = path.indexOf('?');
    const rawQuery = queryIdx >= 0 ? path.substring(queryIdx + 1).split('#')[0] : '';
    path = path.split('?')[0].split('#')[0];
    const segs = path.split('/').filter((s: string): boolean => s.length > 0);
    if (segs.length === 0) return false;
    try {
      // t.me/s/<name> — 频道预览链接 (按 username 解析, 失败不落浏览器)
      if (segs[0].toLowerCase() === 's') {
        if (segs.length < 2) return false;
        return await TGLinkRouter.openByUsername(segs[1], 0);
      }
      // t.me/c/<peer>[/<msgId>] — 私有频道/群消息链接
      if (segs[0].toLowerCase() === 'c') {
        // t.me/c 无 peer 段 → 不按用户名 'c' 误解析, 直接返回 false
        if (segs.length < 2) return false;
        const peer = Number(segs[1]);
        if (!Number.isFinite(peer)) return false;
        const msgId = segs.length >= 3 ? Number(segs[2]) : 0;
        return await TGLinkRouter.openPeer(peer, Number.isFinite(msgId) ? msgId : 0);
      }
      const first = segs[0];
      // 邀请链接: t.me/+<hash> / t.me/joinchat/<code>
      if (first.startsWith('+') || first.toLowerCase() === 'joinchat') {
        const hash = first.startsWith('+') ? first.substring(1) : (segs[1] ?? '');
        if (hash.length > 0) {
          // M17: t.me/+<手机号> 误判为邀请 hash — 邀请 hash 必含字母 (base64 混排),
          // 全数字 7-15 位 (E.164 国际号码) 视为电话号码, 直接拨号而非 joinInvite
          if (/^\d{7,15}$/.test(hash)) {
            return await TGLinkRouter.dialPhone('+' + hash);
          }
          return await TGLinkRouter.joinInvite(hash);
        }
        return false;
      }
      // 命令型链接 (tdesktop TryConvertUrlToLocal 表): addstickers/addemoji/addlist 转 tg:// 命令统一分派
      const cmd = first.toLowerCase();
      if (cmd === 'addstickers' || cmd === 'addemoji' || cmd === 'addlist') {
        if (segs.length < 2) return false;
        const param = segs[1];
        if (cmd === 'addlist') {
          if (!/^[a-zA-Z0-9._-]+$/.test(param)) return false;
          return await TGLinkRouter.openTgDeepLink('tg://addlist?slug=' + encodeURIComponent(param), ctx);
        }
        if (!/^[a-zA-Z0-9._]+$/.test(param)) return false;
        return await TGLinkRouter.openTgDeepLink('tg://' + cmd + '?set=' + encodeURIComponent(param), ctx);
      }
      // FIX-33e-b: t.me/giftcode/<code> — Premium 礼物码链接 (internalLinkTypePremiumGiftCode,
      // td_api.tl:9455 code:string; PC tdesktop ResolveGiftCode 语义: 打开 GiftPanel 领取) →
      // 校验码串后 post OpenGiftPanel 事件 (载荷 {code}; 宿主订阅见 openGiftCode 注释)
      if (cmd === 'giftcode') {
        if (segs.length < 2) return false;
        const code = segs[1];
        if (!/^[a-zA-Z0-9._-]+$/.test(code)) return false;
        return TGLinkRouter.openGiftCode(code);
      }
      // t.me/share[/url]?url=...&text=... — 分享链接 → 拼转发文本投递转发面板 (sticky: 面板可能未打开;
      // 若 url 为空视为无效链接不处理; text 缺省时仅转发 url)
      if (cmd === 'share') {
        const shareParams = TGLinkRouter.parseQuery(rawQuery);
        const shareUrl = shareParams.get('url') ?? '';
        if (shareUrl.length === 0) return false;
        const shareTextParam = shareParams.get('text') ?? '';
        const shareText = shareTextParam.length > 0 ? shareTextParam + '\n' + shareUrl : shareUrl;
        NotificationCenter.getInstance().postSticky(TGEvent.ShareReceived, shareText);
        return true;
      }
      // F77 (R48-B15 G1): t.me/proxy?server=&port=[&secret=] / t.me/socks?server=&port=[&user=&pass=]
      // 代理链接 — 拒绝表误拒修复 (PC tdesktop local_url_handlers.cpp:1969-1972 与安卓均就地应用):
      // 带 server+port 参数 → 转 tg:// 同命令统一分派 (proxy/socks → openTgDeepLink 各自分支
      // 应用内确认后应用+持久化, F27 收敛后两分支同构; rawQuery 原样透传, secret 的 % 编码/
      // base64 '+' 不被二次改写, 与浏览器 tg://proxy|socks 直链解析行为一致);
      // 参数缺失 (裸命令/畸形链接) → 落下方拒绝表
      // return false, 调用方 toast 提示
      if (cmd === 'proxy' || cmd === 'socks') {
        const proxyParams = TGLinkRouter.parseQuery(rawQuery);
        const proxyServer = proxyParams.get('server') ?? '';
        const proxyPort = Number(proxyParams.get('port') ?? 0);
        if (proxyServer.length > 0 && Number.isInteger(proxyPort) && proxyPort > 0) {
          return await TGLinkRouter.openTgDeepLink('tg://' + cmd + '?' + rawQuery, ctx);
        }
      }
      // 表内其余命令 (addtheme/setlanguage/... 保留名) 无 TDLib 动作 → 返回 false, 不误按 username 发起 searchPublicChat
      if (TME_UNSUPPORTED_COMMANDS.indexOf(cmd) >= 0) return false;
      // 公开会话: t.me/<username>[/<msgId>]
      const msgId2 = segs.length >= 2 ? Number(segs[1]) : 0;
      // R49-F78 (R48-B15 G2): 机器人 /start 深链 — query.start 透传 openByUsername
      // (tdesktop local_url_handlers.cpp:625-639 startToken 语义; 与 tg://resolve?domain=&start=
      // PC_02 同链; startapp 为 WebApp 语义、startgroup/startchannel 需客户端选群流程, TDLib
      // 仅 internalLinkTypeBotStart 可最小落地, 以 start 为最小实现);
      // 空串不触发 (openChatById/sendStartMessage 空值守卫在位)
      const startToken = TGLinkRouter.parseQuery(rawQuery).get('start') ?? '';
      return await TGLinkRouter.openByUsername(first, Number.isFinite(msgId2) ? msgId2 : 0, startToken);
    } catch (e) {
      L.error('TGLinkRouter.open 失败 url=%{public}s err=%{public}s', u, JSON.stringify(e));
      // 解析/网络失败不吞: return false 让调用方决定 (站内链接 toast 提示, 普通链接走浏览器)
      return false;
    }
  }

  /** R19-SCAN: 扫码结果统一路由 (ScanKit 扫码回调 → 本入口收敛)。
   *  现状: 休眠接线 — TGEvent.ScanResult 无发布者, 实际扫码流由 DialogsScreen.dispatchScanResult
   *  直连调用 TGLinkRouter.open / post(OpenGlobalSearch) (见 report-R25-verify-kits.md); 本方法
   *  为事件契约保留的统一入口 (EntryAbility 订阅回调, 契约见 report-R19-scan.md), 若未来
   *  ScanService 改为 post(TGEvent.ScanResult) 发布即经本方法路由。
   *  分派规则:
   *   - t.me / telegram.me / tg:// 站内链接 → 标准深链解析 open() (公开会话/邀请/命令/消息链接全覆盖,
   *     与消息内链接、JoinLinkPanel 同链, 无重复实现);
   *   - 其余内容 (纯文本/站外 URL/电话等) → 全局搜索预填 (TGEvent.OpenGlobalSearch, 与 hashtag 点击
   *     同消费链: MainWindow.searchPrefill → SearchOverlay 请求焦点并展开历史浮层)。
   *  返回 true=已路由; false=空串/无上下文, 调用方自行提示。路由失败 (深链解析网络错误) 由 open()
   *  内部决定 (站内链接 toast 提示), 不向上抛 */
  static async openScanResult(text: string, ctx: common.UIAbilityContext): Promise<boolean> {
    const u = (text ?? '').trim();
    if (u.length === 0 || ctx === undefined) return false;
    if (TGLinkRouter.isTelegramLink(u)) {
      return await TGLinkRouter.open(u, ctx);
    }
    // 非站内链接一律预填全局搜索 (用户可从此处发起搜索/查看结果)
    NotificationCenter.getInstance().post(TGEvent.OpenGlobalSearch, u);
    return true;
  }

  /** tg:// 深链就地解析; proxy/socks 应用内确认后应用+持久化 (F27 收敛, 无系统往返);
   *  login 为确认其他设备扫码登录 (Ready 态 + 确认框, 见分支注释) */
  private static async openTgDeepLink(u: string, ctx: common.UIAbilityContext): Promise<boolean> {
    const lower = u.toLowerCase();
    // R27-L5: 分支判据统一走 host 段精确匹配 (query 前段), 防 query 参数值含 '/resolve'、'/join'
    // 等子串误判 (msg 分支 R26-F4-3 先行, 本次全覆盖; 提取见 tgDeepLinkHost)
    const host = TGLinkRouter.tgDeepLinkHost(lower);
    // tg://resolve?domain=X[/&start=...]  / tg://msg?to=N  / tg://join?invite=...
    // 提取放 host 判定前 (proxy 分支需用 params 解析 server/port/secret, F27 收敛后)
    const queryIdx = u.indexOf('?');
    const query = queryIdx >= 0 ? u.substring(queryIdx + 1) : '';
    const params = TGLinkRouter.parseQuery(query);
    if (host === 'proxy') {
      // F27 (R53 18-core-pc P2-4 收敛): 原 startAbility 系统回路由 (回路由到 EntryAbility →
      // DeepLinkService 代理分支) 改为应用内直办, 与 socks 分支同构 — 消除系统往返:
      // 后台受限 (16000053) 不再因 startAbility 失败丢弃代理链接, 确认/应用/持久化一步到位;
      // 系统 tg://proxy 深链 (浏览器拉起) 仍由 EntryAbility → DeepLinkService 标准流程,
      // 本分支仅覆盖应用内 (消息内/扫码) t.me|tg://proxy 链接, 两入口持久化收敛单实现
      // (TDLibProxy.persistProxyItem, 见 applyProxyConfig)
      const server = params.get('server') ?? '';
      const portNum = Number(params.get('port') ?? 0);
      const secret = params.get('secret') ?? '';
      if (server.length === 0 || !Number.isInteger(portNum) || portNum < 1 || portNum > 65535) {
        return false;
      }
      const proxyCfg: TDProxyConfig = {
        proxyEnabled: true,
        proxyHost: server,
        proxyPort: portNum,
        proxyType: secret.length > 0 ? 'MTProto' : 'SOCKS5',
        proxyUsername: '',
        proxyPassword: '',
        proxySecret: secret,
      };
      // R49 F75 (R48 B10 P2-2): 应用前经确认框 (展示 server:port), 取消不应用不持久化 —
      // 消息内代理链接与系统深链同属代理钓鱼面, 官方客户端均有确认框
      const confirmed: boolean = await TGLinkRouter.confirmProxyApply(server, portNum);
      if (!confirmed) {
        // 用户取消: 视为已处理 (不落浏览器/不提示错误), 代理保持原状
        return true;
      }
      return await TGLinkRouter.applyProxyConfig(proxyCfg);
    }
    // tg://socks?server=&port=&user=&pass= → SOCKS5 代理 (43-11; PC/安卓均支持, tdesktop
    // connection_box.cpp ProxyDataFromFields: server/port 必填, user/pass 为 SOCKS5 认证可选)。
    // 应用内确认后应用+持久化 (R49 F75: 确认框前置, 取消不应用 — 防消息内代理链接静默切换流量;
    // 持久化同 proxy 分支收敛 TDLibProxy.persistProxyItem)
    if (host === 'socks') {
      const server = params.get('server') ?? '';
      const portNum = Number(params.get('port') ?? 0);
      if (server.length === 0 || !Number.isInteger(portNum) || portNum < 1 || portNum > 65535) {
        return false;
      }
      const socksCfg: TDProxyConfig = {
        proxyEnabled: true,
        proxyHost: server,
        proxyPort: portNum,
        proxyType: 'SOCKS5',
        proxyUsername: params.get('user') ?? '',
        proxyPassword: params.get('pass') ?? '',
        proxySecret: '',
      };
      const confirmed: boolean = await TGLinkRouter.confirmProxyApply(server, portNum);
      if (!confirmed) {
        // 用户取消: 视为已处理 (不落浏览器/不提示错误), 代理保持原状
        return true;
      }
      return await TGLinkRouter.applyProxyConfig(socksCfg);
    }
    // R52 F013 (16e): tg://login?token=<base64url> — 确认其他设备扫码登录 (ui-design-spec §14.9
    // "扫码登录桌面端"的深链消费端; token 为另一设备二维码登录令牌, 提取不经过 parseQuery —
    // 其 +→空格 替换会破坏 base64 的 '+' 字符, 故经 queryRawParam 原样解码)。
    // td_api 语义: confirmQrCodeAuthentication (td_api.tl: "Confirms QR code authentication on
    // another device. Returns created session on success") — 已登录设备确认后另一设备获得会话;
    // 仅 Ready 态可确认 (其余状态 TDLib 报错, 预检避免无意义弹框); 安全敏感操作确认框前置
    // (R49 F75 代理确认先例), 取消不发送不提示错误
    if (host === 'login') {
      const token = TGLinkRouter.queryRawParam(query, 'token');
      if (token.length === 0) return false;
      if (TDLibService.getInstance().getAuthState() !== TDAuthState.Ready) {
        TGLinkRouter.showToast(rs('dlink_login_need_auth', '请先登录后再确认其他设备登录'));
        return false;
      }
      const confirmed: boolean = await TGLinkRouter.confirmAction(
        rs('dlink_login_confirm_title', '确认其他设备登录'),
        rs('dlink_login_confirm_msg', '将在另一台设备上登录当前账号，确认继续？'),
        rs('dlink_login_confirm_btn', '确认登录'));
      if (!confirmed) {
        // 用户取消: 视为已处理 (不落浏览器/不提示错误), 其他设备登录不被确认
        return true;
      }
      try {
        // X05: 走 TDLibService 封装 (与 requestQrCode 同款 sendWithDirectFallback 范式);
        // ⚠️ 字段名修正: 原直调 send 传 'qr_code' 非 td_api 权威字段 — 反序列化
        // extract_field("link") 缺失必填字段必报错 (td_api.tl:11290), 已由封装内修正
        await TDLibService.getInstance().confirmQrCodeAuthentication(token);
        TGLinkRouter.showToast(rs('dlink_login_confirm_ok', '已确认，其他设备可完成登录'));
        return true;
      } catch (e) {
        // token 无效/已过期/重复确认等由 TDLib 报错; 失败显式提示, 不静默
        L.error('TGLinkRouter confirmQrCodeAuthentication 失败 err=%{public}s', JSON.stringify(e));
        TGLinkRouter.showToast(rs('dlink_login_confirm_fail', '确认失败，链接可能已过期'));
        return false;
      }
    }
    if (host === 'resolve') {
      const domain = params.get('domain') ?? '';
      if (domain.length > 0) {
        // 跳消息参数是 post (消息 id); text 语义为预填消息文本, 不作 id 解析
        const msgId = Number(params.get('post') ?? 0);
        // PC_02: start 参数 (机器人 /start 深链) → 透传 openChatById, 开会话后直发 /start <token>
        const startToken = params.get('start') ?? '';
        return await TGLinkRouter.openByUsername(domain,
          Number.isFinite(msgId) && msgId > 0 ? msgId : 0, startToken);
      }
      return false;
    }
    // 贴纸/表情集/聊天文件夹命令 (t.me 转换与 tg:// 直链共用; set/slug 参数值已 decode)
    if (host === 'addstickers' || host === 'addemoji') {
      const set = params.get('set') ?? '';
      if (set.length === 0) return false;
      return await TGLinkRouter.installStickerSetByName(set, host === 'addemoji');
    }
    // FIX-33e-b: tg://giftcode?code=<code> — 与 t.me/giftcode/<code> 同语义
    // (internalLinkTypePremiumGiftCode, td_api.tl:9455) → 打开 GiftPanel 领取
    if (host === 'giftcode') {
      const code = params.get('code') ?? '';
      if (code.length === 0) return false;
      if (!/^[a-zA-Z0-9._-]+$/.test(code)) return false;
      return TGLinkRouter.openGiftCode(code);
    }
    if (host === 'addlist') {
      const slug = params.get('slug') ?? '';
      if (slug.length === 0) return false;
      return await TGLinkRouter.joinChatFolderBySlug(slug);
    }
    // host 段精确匹配 ('tg://msg'), 防 indexOf('/msg') 子串误判:
    // tg://join?invite=x/msg、未来 tg://message 形态会误入本分支 (R26-F4-3 先行, R27-L5 统一走 tgDeepLinkHost)
    if (host === 'msg') {
      // 契约对齐 DeepLinkService msg 分支: to 可为数字 id 或 username, text 预填输入框
      const toRaw = params.get('to') ?? '';
      if (toRaw.length === 0) return false;
      const prefillText = params.get('text') ?? '';
      const to = Number(toRaw);
      if (Number.isFinite(to) && to !== 0) {
        if (to < 0) {
          // 负 id 即 chat_id (群组/频道), 直开 (R25-C12: 打开成功后预填输入框, 与正 id/username 分支同序)
          if (await TGLinkRouter.openPeer(to, 0)) {
            TGLinkRouter.prefillComposer(prefillText);
            return true;
          }
          return false;
        }
        // 正 id 为 user_id: createPrivateChat 后打开 (5s 短超时; 失败 → 调用方 toast 提示)
        TGLinkRouter.showToast(rs('opening_chat', '正在打开会话…'));
        try {
          const res = await TDLibService.getInstance().send('createPrivateChat', { 'user_id': to, 'force': false }, 5000);
          const chatId: number = (res['id'] as number) ?? 0;
          if (chatId !== 0) {
            TGLinkRouter.openChatById(chatId, 0, '', 'deepLink:msg');
            TGLinkRouter.prefillComposer(prefillText);
            return true;
          }
        } catch (e) {
          L.error('tg://msg createPrivateChat 失败 userId=%{public}s err=%{public}s', to, JSON.stringify(e));
        }
        return false;
      }
      // username 形态: 与 resolve 同链 (本地快路径 + searchPublicChat) 解析后打开
      if (await TGLinkRouter.openByUsername(toRaw, 0)) {
        TGLinkRouter.prefillComposer(prefillText);
        return true;
      }
      return false;
    }
    if (host === 'join') {
      const invite = params.get('invite') ?? '';
      if (invite.length > 0) {
        return await TGLinkRouter.joinInvite(invite);
      }
      return false;
    }
    // 域 38-3: tg://game?short_name=&bot= 与 tg://?game=&bot= 分享游戏链接 (两形态与
    // DeepLinkService.handleTgDeepLink game 分支同款解析)。应用内 (消息内链接/扫码) 场景
    // 就地打开, 不落下方 getDeepLinkInfo 兜底 (服务器对游戏链接无文案);
    // 系统 tg:// 深链 (浏览器跳转) 仍由 DeepLinkService 处理, 两入口互不重复
    if (host === 'game' || (host === '' && params.has('game'))) {
      const isHostGame: boolean = host === 'game';
      const shortName = isHostGame ? (params.get('short_name') ?? '') : (params.get('game') ?? '');
      const botName = params.get('bot') ?? '';
      if (shortName.length === 0 || botName.length === 0) return false;
      // 与 GameBubble 打开链路同款: searchPublicChat 验证 bot 存在 → WebAppOpen 应用内打开
      try {
        const res = await TDLibService.getInstance().send('searchPublicChat', { 'username': botName }, 5000);
        if (((res['id'] as number) ?? 0) !== 0) {
          NotificationCenter.getInstance().post(TGEvent.WebAppOpen,
            'https://t.me/' + botName + '?game=' + shortName);
          return true;
        }
      } catch (e) {
        L.error('TGLinkRouter.openTgDeepLink game 分支失败 bot=%{public}s err=%{public}s', botName, JSON.stringify(e));
      }
      return false;
    }
    // tg://change_number (tdesktop EditProfile 入口): 无 TDLib 动作, 直接打开设置页资料编辑分区
    if (host === 'change_number') {
      const settingsPayload: Record<string, Object> = { 'page': 'editProfile' };
      NotificationCenter.getInstance().postSticky(TGEvent.OpenSettings, settingsPayload);
      return true;
    }
    // 未知 tg:// 命令 (无本地动作): getDeepLinkInfo (tl:15985) send 直调 (TDLibService.ets:306,
    // 未封装接口) 取服务器文案 toast 展示; 未知链接服务器返回 404 错误 → 返回 false 由调用方提示, 不再静默
    try {
      const res = await TDLibService.getInstance().send('getDeepLinkInfo', { 'link': u }, 5000);
      const ft = res['text'] as Record<string, Object> | undefined; // DeepLinkInfo.text 为 formattedText (tl:117)
      const text = ft ? ft['text'] as string | undefined : undefined;
      if (text !== undefined && text.length > 0) {
        TGLinkRouter.showToast(text);
        return true;
      }
    } catch (e) {
      L.error('TGLinkRouter.openTgDeepLink getDeepLinkInfo 失败 link=%{public}s err=%{public}s', u, JSON.stringify(e));
    }
    return false;
  }

  /**
   * FIX-33e-b: Premium 礼物码 → 打开 GiftPanel (R14-fix-33e 联动待办 #3 落地;
   *  t.me/giftcode/<code> 与 tg://giftcode?code= 双入口收敛于此)。
   * td_api 语义: internalLinkTypePremiumGiftCode (td_api.tl:9455) — "Call
   * checkPremiumGiftCode with the given code to process the link", 即 GiftPanel
   * initCode 预填 → checkPremiumGiftCode (td_api.h:43215) → applyPremiumGiftCode (42360)。
   * 事件契约: TGEvent.OpenGiftPanel=323 (载荷 {code: string}; MainWindow 已订阅,
   * openGiftCb → modalPage='gift' 领取面板; 枚举契约见 NotificationCenter.ets)。
   */
  private static openGiftCode(code: string): boolean {
    const payload: Record<string, Object> = { 'code': code };
    NotificationCenter.getInstance().post(TGEvent.OpenGiftPanel, payload);
    return true;
  }

  /** F27 (R53 18-core-pc P2-4 收敛): tg://proxy|socks 深链应用代理唯一实现 —
   *  setProxy 应用 + TDLibProxy.persistProxyItem 持久化 (proxy_list_v2/活动索引/mode/
   *  AppConfig 单代理字段, 与 ProxySettingsPanel 格式一致, 面板未打开时深链代理重启后仍生效;
   *  原 applySocksDeepLink 内 ~45 行持久化体随 R53 18-core-pc P2-2 一并收敛) +
   *  post ProxyApplied (面板存活时刷新列表) + toast。失败返回 false, 调用方对站内链接 toast 提示 */
  private static async applyProxyConfig(cfg: TDProxyConfig): Promise<boolean> {
    try {
      await TDLibService.getInstance().setProxy(cfg);
      TDLibProxy.persistProxyItem(cfg);
      NotificationCenter.getInstance().post(TGEvent.ProxyApplied, cfg);
      TGLinkRouter.showToast(rs('proxy_enabled', '代理已启用'));
      return true;
    } catch (e) {
      L.error('TGLinkRouter.applyProxyConfig 失败 server=%{public}s err=%{public}s', cfg.proxyHost, JSON.stringify(e));
      return false;
    }
  }

  /** t.me/c/<peer>: peer>0 为频道 (chat_id=-1e12-peer), peer<0 为基本群组 (chat_id=peer);
   *  startToken 为机器人 /start 深链参数 (透传 openChatById, 空串不触发) */
  private static async openPeer(peer: number, messageId: number, startToken: string = ''): Promise<boolean> {
    // peer=0 (如 t.me/c/0) 无合法会话: 提前拒绝, 避免候选 0 触发无意义 getChat(chat_id=0) RPC 探测
    if (peer === 0) return false;
    const candidates: number[] = [];
    if (peer > 0) {
      candidates.push(-CHANNEL_ID_OFFSET - peer); // 频道
      candidates.push(peer);                       // 兜底: 小概率私有用户链接
    } else {
      candidates.push(peer);                       // 基本群组 chat_id 即负 peer
    }
    // 本地快路径: Dialogs 已缓存该会话 (getById 覆盖主列表+归档) → 免 RPC 直达
    for (const c of candidates) {
      if (Dialogs.getInstance().getById(c) !== undefined) {
        TGLinkRouter.openChatById(c, messageId, startToken, 'deepLink:peer');
        return true;
      }
    }
    // 未命中才走 RPC: 5s 短超时 (send 第 3 参), 等待期间 toast 提示
    TGLinkRouter.showToast(rs('opening_chat', '正在打开会话…'));
    // F35: 双候选并行探测 (getChat 只读无副作用), 保留总耗时 ≤5s 并行上限;
    // 结果按候选优先级选取: 候选1 (频道) 成功则用候选1, 候选2 (兜底) 仅在候选1 失败时启用
    const okFlags: boolean[] = new Array<boolean>(candidates.length).fill(false);
    await Promise.all(candidates.map(async (c: number, idx: number): Promise<void> => {
      try {
        await TDLibService.getInstance().send('getChat', { 'chat_id': c }, 5000);
        okFlags[idx] = true;
      } catch (e) {
        // 单候选失败不影响另一路
      }
    }));
    let resolvedChatId: number = 0;
    for (let i = 0; i < okFlags.length; i++) {
      if (okFlags[i]) {
        resolvedChatId = candidates[i];
        break;
      }
    }
    if (resolvedChatId !== 0) {
      TGLinkRouter.openChatById(resolvedChatId, messageId, startToken, 'deepLink:peer');
      return true;
    }
    L.error('TGLinkRouter.openPeer 无法解析 peer=%{public}s', peer);
    return false;
  }

  /** 公开会话: 本地缓存/Dialogs 列表优先, 未命中 searchPublicChat (5s 短超时);
   *  startToken 为机器人 /start 深链参数 (透传 openChatById, 空串不触发) */
  private static async openByUsername(username: string, messageId: number, startToken: string = ''): Promise<boolean> {
    // 快路径 1: username→chatId 缓存命中 (TTL 内) → 免 RPC 直达
    const cached = USERNAME_CHAT_CACHE.get(username.toLowerCase());
    if (cached !== undefined) {
      if (Date.now() - cached.ts < USERNAME_CHAT_CACHE_TTL_MS) {
        TGLinkRouter.openChatById(cached.chatId, messageId, startToken, 'deepLink:username');
        return true;
      }
      USERNAME_CHAT_CACHE.delete(username.toLowerCase()); // TTL 过期: 移除失效项, 回源重新解析
    }
    // 快路径 2: Dialogs 主列表+归档列表按 __tdChat/__tdUser.username 匹配 → 免 RPC
    const localId = TGLinkRouter.findLocalChatIdByUsername(username);
    if (localId !== 0) {
      TGLinkRouter.openChatById(localId, messageId, startToken, 'deepLink:username');
      return true;
    }
    // 未命中才走 RPC: 5s 短超时, 等待期间 toast 提示
    TGLinkRouter.showToast(rs('opening_chat', '正在打开会话…'));
    try {
      const res = await TDLibService.getInstance().send('searchPublicChat', { 'username': username }, 5000);
      const chatId: number = (res['id'] as number) ?? 0;
      if (chatId !== 0) {
        cacheUsernameChat(username, chatId); // 成功解析写入缓存, 下次免 RPC
        TGLinkRouter.openChatById(chatId, messageId, startToken, 'deepLink:username');
        return true;
      }
    } catch (e) {
      L.error('TGLinkRouter.openByUsername 失败 username=%{public}s err=%{public}s', username, JSON.stringify(e));
    }
    return false;
  }

  /** Dialogs 本地会话按 username 查 chatId (主列表+归档, 大小写不敏感; 未命中返回 0) */
  private static findLocalChatIdByUsername(username: string): number {
    const key = username.toLowerCase();
    for (const d of Dialogs.getInstance().getList()) {
      const uname = d.__tdChat?.username ?? d.__tdUser?.username;
      if (uname !== undefined && uname.toLowerCase() === key) return d.id;
    }
    for (const d of Dialogs.getInstance().getArchivedList()) {
      const uname = d.__tdChat?.username ?? d.__tdUser?.username;
      if (uname !== undefined && uname.toLowerCase() === key) return d.id;
    }
    return 0;
  }

  /** M17: t.me/+<phone> 电话号码 → 系统拨号器 tel: (邀请 hash 必含字母, 全数字串仅电话号码会走到这里)
   *  文档 §3.19/§阶段G: startAbility 经 WantHost 单入口, 不在 Router 层直调 */
  private static async dialPhone(phone: string): Promise<boolean> {
    // 隐私纪律 (A47-1 销项): 电话号码不入日志 — 仅保留首 3 尾 4 位, 短号全掩码
    const maskedPhone: string = phone.length >= 7 ? phone.slice(0, 3) + '***' + phone.slice(-4) : '***';
    try {
      const ok: boolean = await WantHost.getInstance().openViewData('tel:' + phone);
      if (!ok) {
        L.warn('TGLinkRouter 拨号无目标应用 phone=%{public}s', maskedPhone);
      }
      return ok;
    } catch (e) {
      L.error('TGLinkRouter 拨号失败 phone=%{public}s err=%{public}s', maskedPhone, JSON.stringify(e));
      return false;
    }
  }

  /** 邀请链接公共入口 (JoinLinkPanel 手动粘贴 / 外部面板统一收敛到这里):
   *  接受任意形式邀请链接归一为 hash 后走 joinInvite (joinChatByInviteLink 一步加入, td_api.tl:13965)。
   *  支持: tg://join?invite=<hash>、https://t.me/+<hash>、t.me/joinchat/<code> (含 telegram.me / 裸域名)、
   *  裸 base64 邀请串; 其余形式 (username / t.me/c/ / share 等非邀请链接) 返回 false, 调用方 toast 提示。
   *  注意: 全数字串 (手机号) 不在此入口拨号 (拨号是 TGLinkRouter.open 消息链接场景的职责, 面板仅加入) */
  static async joinByInviteLink(link: string): Promise<boolean> {
    const u = link.trim();
    if (u.length === 0) return false;
    const lower = u.toLowerCase();
    let hash = '';
    if (lower.startsWith('tg://')) {
      // tg://join?invite=<hash> 直解 (parseQuery 已做 % 解码); 非 join 命令的 tg:// 链接不属邀请链接
      // (R27-L5: host 段精确匹配, 防 query 参数值含 '/join' 子串误判)
      if (TGLinkRouter.tgDeepLinkHost(lower) !== 'join') return false;
      const qIdx = u.indexOf('?');
      hash = qIdx >= 0 ? (TGLinkRouter.parseQuery(u.substring(qIdx + 1)).get('invite') ?? '') : '';
    } else if (!lower.includes('://') && !lower.startsWith('t.me/') && !lower.startsWith('telegram.me/')) {
      // 裸 base64 邀请串直传 (无域名无协议, 兼容直接粘贴 hash)
      hash = u;
    } else {
      // https://t.me/+<hash> / t.me/joinchat/<code> / telegram.me 变体 (查询/锚点剥掉)
      let path = u;
      const schemeIdx = path.indexOf('://');
      if (schemeIdx >= 0) {
        const scheme = path.substring(0, schemeIdx).toLowerCase();
        if (scheme !== 'http' && scheme !== 'https') return false;
        path = path.substring(schemeIdx + 3);
      }
      path = path.replace(/^(t\.me|telegram\.me)\/?/i, '');
      const segs = path.split('?')[0].split('#')[0].split('/').filter((s: string): boolean => s.length > 0);
      if (segs.length === 0) return false;
      if (segs[0].startsWith('+')) {
        hash = segs[0].substring(1);
      } else if (segs[0].toLowerCase() === 'joinchat') {
        hash = segs.length >= 2 ? segs[1] : '';
      } else {
        return false;   // username / c / share 等非邀请链接
      }
    }
    if (hash.length === 0) return false;
    return await TGLinkRouter.joinInvite(hash);
  }

  /** 邀请链接: 加入后打开会话; 失败返回 false (调用方对站内链接 toast 提示)。
   *  R2-1 收敛: 加入邀请链接的唯一实现 (JoinLinkPanel / EntryAbility tg://join 均委托到此), 勿再自建两步法 */
  static async joinInvite(hash: string): Promise<boolean> {
    // F26: checkChatInviteLink 对未加入的会话 chat_id 必为 0 (td_api.tl:2666 chatInviteLinkInfo.chat_id),
    // 原两步法 (checkChatInviteLink→chat_id→joinChat) 必误判 invalid;
    // 先取已加入时的 chat_id (供重复点击兜底), 再走 joinChatByInviteLink 一步加入 (td_api.tl:13965, 返回 ChatJoinResult)
    TGLinkRouter.showToast(rs('opening_chat', '正在打开会话…'));
    let chatId: number = 0;
    const link = 'https://t.me/+' + hash;
    try {
      const info = await TDLibService.getInstance().send('checkChatInviteLink', { 'invite_link': link }, 5000);
      chatId = (info['chat_id'] as number) ?? 0;
      const res = await TDLibService.getInstance().send('joinChatByInviteLink', { 'invite_link': link }, 5000);
      const joinType: string = (res['@type'] as string) ?? '';
      if (joinType === 'chatJoinResultRequestSent') {
        // 需管理员审批 (td_api.tl:2571): 无 chat_id 可打开, 提示后按成功处理, 不误报链接无效
        TGLinkRouter.showToast(rs('join_request_sent', '已发送加入申请，等待管理员批准'));
        return true;
      }
      chatId = (res['chat_id'] as number) ?? chatId;   // chatJoinResultSuccess (td_api.tl:2568)
      if (chatId === 0) {
        throw new Error('invite link invalid');
      }
      TGLinkRouter.openChatById(chatId, 0, '', 'deepLink:join');
      return true;
    } catch (e) {
      L.error('TGLinkRouter.joinInvite 失败 hash=%{public}s err=%{public}s', hash, JSON.stringify(e));
    }
    // joinChatByInviteLink 失败兜底: 重复点击已在会话的邀请链接 (TDLib 对已是成员的会话报错,
    // 而 checkChatInviteLink 已返回 chat_id) → 该会话本地可查 (getChat 成功) 则直接打开
    if (chatId !== 0) {
      try {
        await TDLibService.getInstance().send('getChat', { 'chat_id': chatId }, 5000);
        TGLinkRouter.openChatById(chatId, 0, '', 'deepLink:join');
        return true;
      } catch (e2) {
        L.error('TGLinkRouter.joinInvite 兜底 getChat 失败 chatId=%{public}d', chatId);
      }
    }
    return false;
  }

  /** 贴纸/表情集命令 (addstickers/addemoji): 按短名搜索首个匹配集 → 安装 (searchStickerSets tl:14488 / changeStickerSet tl:14491) */
  private static async installStickerSetByName(name: string, customEmoji: boolean): Promise<boolean> {
    TGLinkRouter.showToast(customEmoji ? rs('adding_sticker_set_emoji', '正在添加表情集…') : rs('adding_sticker_set', '正在添加贴纸集…'));
    try {
      // searchStickerSets 封装固定 stickerTypeRegular (TDLibService.ets:1881), 表情集需直调 send (TDLibService.ets:306)
      const stickerType: Record<string, Object> = customEmoji
        ? { '@type': 'stickerTypeCustomEmoji' }
        : { '@type': 'stickerTypeRegular' };
      const res = await TDLibService.getInstance().send('searchStickerSets', { 'sticker_type': stickerType, 'query': name }, 5000);
      const sets = (res['sets'] as Record<string, Object>[]) ?? [];
      if (sets.length === 0) return false;
      const setId: string = (sets[0]['id'] as string) ?? '';
      const title: string = (sets[0]['title'] as string) ?? '';
      if (setId.length === 0) return false;
      await TDLibService.getInstance().changeStickerSet(setId, true);
      TGLinkRouter.showToast(rs('added_prefix', '已添加: ') + (title.length > 0 ? title : name));
      return true;
    } catch (e) {
      L.error('TGLinkRouter.installStickerSetByName 失败 name=%{public}s err=%{public}s', name, JSON.stringify(e));
    }
    return false;
  }

  /** 聊天文件夹命令 (addlist): 校验邀请链接 → 加入全部聊天 (chat_ids 传空 = 全部; checkChatFolderInviteLink tl:13208 / addChatFolderByInviteLink tl:13211) */
  private static async joinChatFolderBySlug(slug: string): Promise<boolean> {
    TGLinkRouter.showToast(rs('adding_chat_folder', '正在添加聊天文件夹…'));
    const link = 'https://t.me/addlist/' + slug;
    try {
      // 两接口无现成封装, send 直调 (TDLibService.ets:306)
      await TDLibService.getInstance().send('checkChatFolderInviteLink', { 'invite_link': link }, 5000);
      const emptyChatIds: number[] = [];
      await TDLibService.getInstance().send('addChatFolderByInviteLink', { 'invite_link': link, 'chat_ids': emptyChatIds }, 5000);
      TGLinkRouter.showToast(rs('chat_folder_added', '聊天文件夹已添加'));
      return true;
    } catch (e) {
      L.error('TGLinkRouter.joinChatFolderBySlug 失败 slug=%{public}s err=%{public}s', slug, JSON.stringify(e));
    }
    return false;
  }

  /** 聊天文件夹分享侧 (R53-067 分享侧封装; F10 收敛门面):
   *  TDLibService.getChatsForChatFolderInviteLink 取可分享会话 (tl:13184; 仅 pinned/included
   *  会话, 基本群自动转超群) → TDLibService.createChatFolderInviteLink 生成邀请链接
   *  (tl:13190; name 限 0-32 字符 tl:13189) → 返回链接; 无可分享会话/失败返回空串,
   *  提示文案由调用方决定。唯一调用方 FolderManagerPanel.doShare (features/dialogs,
   *  剪贴板复制与 toast 留在面板, 链接生成与 UI 关注点分离)。 */
  static async createFolderInviteLink(folderId: number, title: string): Promise<string> {
    try {
      const chats = await TDLibService.getInstance().getChatsForChatFolderInviteLink(folderId);
      const chatIds: number[] = (chats['chat_ids'] as number[] | undefined) ?? [];
      if (chatIds.length === 0) return '';
      const linkName: string = title.length > 32 ? title.substring(0, 32) : title;
      const res = await TDLibService.getInstance().createChatFolderInviteLink(folderId, linkName, chatIds);
      return String(res['invite_link'] ?? '');
    } catch (e) {
      L.error('TGLinkRouter.createFolderInviteLink 失败 folderId=%{public}d err=%{public}s', folderId, JSON.stringify(e));
      return '';
    }
  }

  /** 深链解析成功后打开会话 (P0 打开链收敛, 契约 §4.2): 直调 UiStore.openChat 唯一入口,
   *  不再 post(TGEvent.OpenChat) 扇出 — 消费侧 (MainWindow 各栏/HistoryPanel/InfoPanel)
   *  读 UiStore.selectedChatId/generation 渲染, 重复点同一会话靠 generation++ 生效。
   *  PC_02: startToken 非空时开会话后直发 '/start <token>' (机器人深链语义; 发送与
   *  UI 打开解耦, TDLib 内部排队; UiStore 不承载该字段, 发送职责保留在 Router) */
  private static openChatById(chatId: number, messageId: number, startToken: string = '',
    reason: string = ''): void {
    if (chatId === 0) return;
    UiStore.getInstance().openChat(chatId, messageId, reason);
    if (startToken.length > 0) {
      TGLinkRouter.sendStartMessage(chatId, startToken);
    }
  }

  /** tg://msg?text= 预填文本投递 (契约对齐 DeepLinkService msg 分支; ComposerPrefill sticky
   *  发布 — 冷启动/输入框未挂载时 Composer 订阅后补发, 与系统深链 ComposerPrefill 同套防丢语义)。
   *  text 为完整消息文本: 原样投递不带尾随空格 (prefillCb 已改为原样消费, R26-F4-2) */
  private static prefillComposer(text: string): void {
    if (text.length > 0) {
      NotificationCenter.getInstance().postSticky(TGEvent.ComposerPrefill, text);
    }
  }

  /** 机器人 /start 深链: 直发文本消息 '/start <token>' (send 直传 inputMessageText, TDLibService.ets:306;
   *  sendMessage 封装有额外参数不适用, 且此处仅需最小载荷) */
  private static sendStartMessage(chatId: number, token: string): void {
    const formatted: Record<string, Object> = { '@type': 'formattedText', 'text': '/start ' + token };
    const content: Record<string, Object> = { '@type': 'inputMessageText', 'text': formatted };
    TDLibService.getInstance().send('sendMessage',
      { 'chat_id': chatId, 'input_message_content': content }, 5000)
      .catch((e: Object) => {
        L.error('TGLinkRouter 发送 /start 失败 chatId=%{public}d err=%{public}s', chatId, JSON.stringify(e));
      });
  }

  /** 原始 query 字符串中提取指定参数值 (decodeURIComponent 解码, 不做 +→空格 替换 —
   *  base64 载荷参数 (login token) 的 '+' 会被 parseQuery 破坏);
   *  畸形 % 编码/参数缺失 → 空串 */
  private static queryRawParam(rawQuery: string, name: string): string {
    for (const kv of rawQuery.split('&')) {
      const eq = kv.indexOf('=');
      if (eq <= 0) continue;
      if (kv.substring(0, eq).toLowerCase() !== name) continue;
      try {
        return decodeURIComponent(kv.substring(eq + 1));
      } catch (e) {
        // 畸形 % 编码 → 无效
        return '';
      }
    }
    return '';
  }

  /** tg:// 深链 host 段提取 (小写 query 前段; 非 tg:// 起头返回空串)。
   *  R27-L5: 分支判据统一走本方法 host 精确匹配, 防 indexOf('/xxx') 子串误判
   *  (msg 分支 R26-F4-3 先行; 本次 resolve/join/addstickers/addemoji/giftcode/addlist/
   *  socks/proxy/game/change_number 全覆盖) */
  private static tgDeepLinkHost(lower: string): string {
    const qIdx = lower.indexOf('?');
    const head = qIdx >= 0 ? lower.substring(0, qIdx) : lower;
    return head.startsWith('tg://') ? head.substring(5) : '';
  }

  private static parseQuery(query: string): Map<string, string> {
    const out: Map<string, string> = new Map();
    for (const kv of query.split('&')) {
      const eq = kv.indexOf('=');
      if (eq <= 0) continue;
      const k = kv.substring(0, eq);
      let v: string = '';
      try {
        v = decodeURIComponent(kv.substring(eq + 1).replace(/\+/g, ' '));
      } catch (e) {
        // 畸形 % 编码 (用户输入/消息内容) → 按空参数处理
        v = '';
      }
      if (k.length > 0) out.set(k, v);
    }
    return out;
  }

  /** R49 F75 (R48 B10 P2-2): 代理深链应用前确认框 — 委托 confirmAction (窗口 UIContext showDialog)。
   *  确认 → true 由调用方应用代理; 取消/窗口不可用/弹窗异常 → false (安全默认: 不确认不应用) */
  private static async confirmProxyApply(server: string, port: number): Promise<boolean> {
    return await TGLinkRouter.confirmAction(
      rs('dlink_proxy_confirm_title', '应用代理'),
      rs('dlink_proxy_confirm_msg', '将全部流量切换到代理 %1$s:%2$d？', server, port),
      rs('proxy_apply', '应用'));
  }

  /** 经窗口 UIContext 弹确认框 ([取消, 确认], 点遮罩/返回键 → 取消; 按钮 index===1 即确认,
   *  PCConfirmDialog 同款约定)。确认 → true; 取消/窗口不可用/弹窗异常 → false (安全默认:
   *  不确认不执行敏感操作)。R49 F75 确认框先例泛化 — 代理应用/其他设备登录确认共用;
   *  public 供 DeepLinkService 系统深链 login 分支复用 (F27, 避免第三套确认框实现) */
  static async confirmAction(title: string, message: string, confirmText: string): Promise<boolean> {
    try {
      const ctx = AppContext.get();
      const win = await window.getLastWindow(ctx);
      return await new Promise<boolean>((resolve: (v: boolean) => void) => {
        win.getUIContext().getPromptAction().showDialog({
          title: title,
          message: message,
          buttons: [
            { text: rs('cancel', '取消'), color: $r('app.color.pc_text') },
            { text: confirmText, color: $r('app.color.pc_accent') },
          ],
        }).then((res: promptAction.ShowDialogSuccessResponse) => {
          // buttons=[取消, 确认] → index===1 即确认 (PCConfirmDialog 同款约定)
          resolve(res.index === 1);
        }).catch(() => {
          // 点外取消/遮罩/返回键: 按取消处理
          resolve(false);
        });
      });
    } catch (e) {
      L.warn('TGLinkRouter 确认框展示失败 %{public}s', JSON.stringify(e));
      return false;
    }
  }

  /** 经窗口 UIContext 弹 toast (静态路由工具类无组件上下文; PermissionManager.showToast 先例,
   *  窗口不可用静默 — toast 为辅助提示, 不阻断路由) */
  private static showToast(message: string): void {
    try {
      const ctx = AppContext.get();
      window.getLastWindow(ctx).then((win: window.Window) => {
        win.getUIContext().getPromptAction().showToast({ message: message });
      }).catch(() => {});
    } catch (e) {
      L.warn('TGLinkRouter toast 展示失败 %{public}s', JSON.stringify(e));
    }
  }
}

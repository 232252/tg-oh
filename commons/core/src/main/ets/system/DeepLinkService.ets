import { Logger } from './Logger';
import { TDLibService, TDAuthState, TDAuthStateCallback } from '../network/TDLibService';
import { TDLibProxy, TDProxyConfig } from '../network/TDLibProxy';
import { NotificationCenter, TGEvent } from '../service/NotificationCenter';
import { TGLinkRouter } from '../pc/common/TGLinkRouter';
import { UiStore } from '../state/UiStore';
import { rs } from '../service/ResText';

const L: Logger = Logger.module('DeepLinkService');

/**
 * tg:// Deep Linking 服务 (system/ 职责: 深链路由 = 隐私安全域入口, R16 拆分)
 *
 * // 自 R16 拆分 (P4-1a): 原 EntryAbility.handleTgDeepLink / persistDeepLinkProxy /
 * deepLinkParam 整体下沉本服务, 业务逻辑逐字保留, 零行为变更。
 * EntryAbility 保留生命周期+窗口适配, 经 processWant 调用 DeepLinkService.handleTgDeepLink。
 * toast 副作用 (join 失败提示) 经 setToastCallback 由 EntryAbility 注入 (core 不依赖
 * window/UIAbility context, 避免 core→entry 反向依赖)。
 *
 * 支持 host (module.json5:60-99 注册 resolve/join/proxy/msg/game/login 6 host):
 *   tg://resolve?domain=xxx  → 打开公开用户/群/频道
 *   tg://join?invite=xxx     → 加入邀请链接
 *   tg://proxy?server=&port=&secret= → 配置并启用代理 (浏览器/分享的代理链接一键接入;
 *     应用前必须经 confirmCb 确认 — R49 F75, 防任意链接拉起即静默切换代理流量)
 *   tg://login?token=xxx     → 确认其他设备扫码登录 (F27 X05 遗留销项: 外部系统拉起登录;
 *     Ready 态预检 + TGLinkRouter.confirmAction 确认框前置 + confirmQrCodeAuthentication,
 *     与 TGLinkRouter 消息内 login 分支同链语义, ui-design-spec §14.9)
 *   tg://msg?to=<username|id>&text= → 打开会话 (预填文本由 ComposerPrefill 处理; 负 id 即 chat_id 直开, R25-C12)
 *   tg://game?short_name=&bot= → 打开游戏 bot 会话 (R53 18-core-pc P2-1 销项: 分支恢复,
 *     解析与 TGLinkRouter 同款, 验证 bot 后 UiStore.openChat; 参数缺失/查无 bot → toast 降级,
 *     不再静默丢弃)。应用内 game 链接 (消息内/扫码) 由 TGLinkRouter.openTgDeepLink game 分支
 *     承载 (TGLinkRouter.ets:405-426, 全屏 web app), 两入口互不重复
 *
 * 登录态门控 (R49 F79 / R48-B15 G3): resolve/join/msg/game 分支直发 TDLib RPC,
 * 未登录/登录中 (authState !== Ready) 必失败且 catch 静默 — 深链丢失, 与通知点击
 * postSticky 不丢不对称。未就绪时载荷入 pendingDeepLink FIFO, 登录 Ready 后重放
 * (经 TDLibService.onAuthState 登录完成回调; 与 EntryAbility pendingWant/earlyWants
 * 冷启动链协同 — 冷启动 Want 消费时 TDLib 可能未登录, 由本门控承接兜底)。
 * proxy/socks 无需登录即可应用代理 (tdesktop 未登录可应用语义, 且 F75 已有确认框), 不缓存。
 */
export class DeepLinkService {
  private static instance: DeepLinkService;
  /** toast 回调注入 (EntryAbility 提供: 经 window.getLastWindow 弹提示; 未注入时降级日志) */
  private toastCb: ((msg: string) => void) | undefined = undefined;
  /** 代理应用确认回调注入 (R49 F75/R48 B10 P2-2: EntryAbility 提供, 经窗口 UIContext 弹确认框
   *  展示 server:port, resolve true=应用代理 false=取消; 未注入时深链代理不应用 — 安全默认) */
  private confirmCb: ((server: string, port: number) => Promise<boolean>) | undefined = undefined;
  /** R49 F79 (R48-B15 G3): 未登录/登录中到达的深链 FIFO (登录 Ready 后重放;
   *  与 EntryAbility pendingWant/earlyWants 冷启动链协同, 对称通知点击 sticky 不丢) */
  private pendingDeepLink: string[] = [];
  /** R49 F79: 登录态监听已注册标记 (惰性: 首次有缓存载荷才注册, 重放后注销) */
  private authWatchReady: boolean = false;

  static getInstance(): DeepLinkService {
    if (!DeepLinkService.instance) {
      DeepLinkService.instance = new DeepLinkService();
    }
    return DeepLinkService.instance;
  }

  /** 注入 toast 回调 (EntryAbility.onCreate 调用一次, 早于任何深链消费) */
  setToastCallback(cb: (msg: string) => void): void {
    this.toastCb = cb;
  }

  /** 注入代理应用确认回调 (EntryAbility.onWindowStageCreate 调用, 与 setToastCallback 同批注入,
   *  早于暂存 Want 消费; 见 R48 B10 P2-2 — tg://proxy 深链应用代理前必须用户确认) */
  setConfirmCallback(cb: (server: string, port: number) => Promise<boolean>): void {
    this.confirmCb = cb;
  }

  /** tg:// Deep Linking 路由。
   *  tg://resolve?domain=xxx → 打开公开用户/群/频道; tg://join?invite=xxx → 加入邀请链接 */
  handleTgDeepLink(uri: string): void {
    try {
      const qIdx = uri.indexOf('?');
      if (qIdx < 0) return;
      const host = uri.substring(5, qIdx);   // 'tg://' 后段
      const query = uri.substring(qIdx + 1);
      // R49 F79 (R48-B15 G3): 未登录/登录中直发 TDLib RPC 必失败且无重放 — 缓存载荷,
      // 登录 Ready 后经 ensureAuthWatch 重放 (与 EntryAbility pendingWant/earlyWants 链协同;
      // proxy/socks 无需登录即可应用代理, 不缓存 — tdesktop 未登录可应用代理语义)
      if (TDLibService.getInstance().getAuthState() !== TDAuthState.Ready
        && this.isAuthDependentDeepLink(host)) {
        this.pendingDeepLink.push(uri);
        this.ensureAuthWatch();
        return;
      }
      if (host === 'resolve') {
        const domain = this.deepLinkParam(query, 'domain');
        if (domain.length === 0) return;
        TDLibService.getInstance().searchPublicChat(domain).then((chat: Record<string, Object>) => {
          const chatId = (chat['id'] as number) ?? 0;
          if (chatId !== 0) {
            // P0 打开链收敛 (契约 §4.2): 深链消费后直调 UiStore.openChat, 不再 post(OpenChat) 扇出
            UiStore.getInstance().openChat(chatId, undefined, 'deepLink:resolve');
          } else {
            // R52 F042: 查无会话 (id=0 防御) 与 catch 同走兜底提示, 不静默
            this.toastDeepLinkNotFound();
          }
        }).catch(() => {
          // R52 F042: 原 catch 静默无反馈 — 复用 toastCb 提示 (tdesktop 对无效用户名有 toast)
          this.toastDeepLinkNotFound();
        });
      } else if (host === 'join') {
        const invite = this.deepLinkParam(query, 'invite');
        if (invite.length === 0) return;
        // R2-1 收敛: 原 importChatInviteLink 两步法 (checkChatInviteLink→chat_id→joinChat) 对未加入
        // 会话 chat_id 恒 0 (td_api.tl:2666) 必失败且失败静默无提示; 统一委托 TGLinkRouter.joinInvite
        // (joinChatByInviteLink 一步加入, tl:13965; 成功内部直调 UiStore.openChat 开会话, 待审批内部 toast)
        TGLinkRouter.joinInvite(invite).then((ok: boolean) => {
          if (!ok) {
            // 失败兜底提示 (旧实现 catch 静默, 用户无感知); R16 拆分后经 EntryAbility 注入的
            // toast 回调弹提示 (原 window.getLastWindow(this.context) 直调移入注入回调, 行为等价)
            if (this.toastCb !== undefined) {
              this.toastCb(rs('dlink_invalid', '链接无效或已过期'));
            } else {
              L.info('tg://join 失败且 toast 回调未注入, 无 toast 提示');
            }
          }
        });
      } else if (host === 'proxy') {
        // tg://proxy?server=&port=&secret= → 配置并启用代理 (浏览器/分享的代理链接一键接入)
        // R49 F75 (R48 B10 P2-2): 应用前必须经 confirmCb 确认 (展示 server:port), 取消不应用
        // 不持久化 — 任意 app 拉起 tg://proxy 即静默切换全部流量到攻击者代理的钓鱼面 (官方均有确认框)
        const server = this.deepLinkParam(query, 'server');
        const portStr = this.deepLinkParam(query, 'port');
        const secret = this.deepLinkParam(query, 'secret');
        const port = parseInt(portStr, 10);
        // R52 F042: 端口域校验 1..65535 — 越界时 TDLib addProxy 失败且无回调静默丢弃 (原仅 port > 0)
        if (server.length > 0 && !isNaN(port) && port > 0 && port <= 65535) {
          const cfg: TDProxyConfig = {
            proxyEnabled: true,
            proxyHost: server,
            proxyPort: port,
            proxyType: secret.length > 0 ? 'MTProto' : 'SOCKS5',
            proxyUsername: '',
            proxyPassword: '',
            proxySecret: secret,
          };
          // 确认 → 应用+持久化; 取消 → 不应用 (代理流量切换是用户决策, 深链只提供参数)
          this.applyProxyDeepLink(cfg);
        }
      } else if (host === 'login') {
        // tg://login?token=<base64url> → 确认其他设备扫码登录 (F27, X05 遗留销项:
        // 外部系统深链拉起登录; 与 TGLinkRouter 消息内 login 分支同链语义 — td_api 语义
        // confirmQrCodeAuthentication (td_api.tl:11290): 已登录设备确认后另一设备获得会话)。
        // token 提取经 deepLinkParam (仅 decodeURIComponent, 无 +→空格 替换 — 与
        // TGLinkRouter.queryRawParam 同因: parseQuery 的 + 替换会破坏 base64 的 '+' 字符)
        const token = this.deepLinkParam(query, 'token');
        if (token.length === 0) return;
        // 仅 Ready 态可确认 (其余状态 TDLib 报错, 预检避免无意义弹框; 同 TGLinkRouter 分支)。
        // 不入 pendingDeepLink (isAuthDependentDeepLink 不含 login): 未登录无"其他设备"语义,
        // 且 token 时效敏感, 缓存重放无意义
        if (TDLibService.getInstance().getAuthState() !== TDAuthState.Ready) {
          this.toast(rs('dlink_login_need_auth', '请先登录后再确认其他设备登录'));
          return;
        }
        // 安全敏感操作确认框前置 (同 R49 F75 代理确认先例); 复用 TGLinkRouter.confirmAction
        // (AppContext 注入 + 窗口 UIContext showDialog, 与消息内 login 分支同一确认框实现)
        TGLinkRouter.confirmAction(
          rs('dlink_login_confirm_title', '确认其他设备登录'),
          rs('dlink_login_confirm_msg', '将在另一台设备上登录当前账号，确认继续？'),
          rs('dlink_login_confirm_btn', '确认登录')).then((ok: boolean) => {
          if (!ok) {
            // 用户取消: 视为已处理 (不弹错误), 其他设备登录不被确认
            L.info('tg://login 深链用户取消, 不确认');
            return;
          }
          TDLibService.getInstance().confirmQrCodeAuthentication(token).then(() => {
            this.toast(rs('dlink_login_confirm_ok', '已确认，其他设备可完成登录'));
          }).catch((e: Object) => {
            // token 无效/已过期/重复确认等由 TDLib 报错; 失败显式提示, 不静默
            L.error('DeepLinkService confirmQrCodeAuthentication 失败 err=%{public}s', JSON.stringify(e));
            this.toast(rs('dlink_login_confirm_fail', '确认失败，链接可能已过期'));
          });
        });
      } else if (host === 'msg') {
        // tg://msg?to=<username|id>&text=<预填> → 打开会话 (预填文本由 ComposerPrefill 处理)
        const to = this.deepLinkParam(query, 'to');
        const text = this.deepLinkParam(query, 'text');
        if (to.length > 0) {
          // to 可能是 username 或数字 id
          const asId = parseInt(to, 10);
          if (!isNaN(asId) && asId !== 0) {
            if (asId > 0) {
              // 数字正 id: user_id → createPrivateChat
              TDLibService.getInstance().createPrivateChat(asId).then((res: Record<string, Object>) => {
                const chatId = (res['id'] as number) ?? 0;
                if (chatId !== 0) {
                  // P0 打开链收敛 (契约 §4.2): 深链消费后直调 UiStore.openChat, 不再 post(OpenChat) 扇出
                  UiStore.getInstance().openChat(chatId, undefined, 'deepLink:msg:user');
                  if (text.length > 0) {
                    NotificationCenter.getInstance().postSticky(TGEvent.ComposerPrefill, text);
                  }
                } else {
                  // R52 F042: 查无会话 (id=0 防御) 与 catch 同走兜底提示, 不静默
                  this.toastDeepLinkNotFound();
                }
              }).catch(() => {
                this.toastDeepLinkNotFound();
              });
            } else {
              // 数字负 id: chat_id (群组/频道) 直开 + 预填 (R25-C12: 对齐 TGLinkRouter msg 分支;
              // 原实现负 id 落 username 路径, searchPublicChat 以数字串查询必失败且无预填)
              // P0 打开链收敛 (契约 §4.2): 深链消费后直调 UiStore.openChat, 不再 post(OpenChat) 扇出
              UiStore.getInstance().openChat(asId, undefined, 'deepLink:msg:chat');
              if (text.length > 0) {
                NotificationCenter.getInstance().postSticky(TGEvent.ComposerPrefill, text);
              }
            }
          } else {
            // username: searchPublicChat 解析
            TDLibService.getInstance().searchPublicChat(to).then((chat: Record<string, Object>) => {
              const chatId = (chat['id'] as number) ?? 0;
              if (chatId !== 0) {
                // P0 打开链收敛 (契约 §4.2): 深链消费后直调 UiStore.openChat, 不再 post(OpenChat) 扇出
                UiStore.getInstance().openChat(chatId, undefined, 'deepLink:msg:username');
                if (text.length > 0) {
                  NotificationCenter.getInstance().postSticky(TGEvent.ComposerPrefill, text);
                }
              } else {
                // R52 F042: 查无会话 (id=0 防御) 与 catch 同走兜底提示, 不静默
                this.toastDeepLinkNotFound();
              }
            }).catch(() => {
              // R52 F042: 原 catch 静默无反馈 — 复用 toastCb 提示 (tdesktop 对无效用户名有 toast)
              this.toastDeepLinkNotFound();
            });
          }
        }
      } else if (host === 'game') {
        // R53 18-core-pc P2-1 销项: tg://game 深链此前拉起即被静默丢弃 (module.json5:84-92
        // 已注册 host=game, R52-F061)。恢复分支 — 与 TGLinkRouter.openTgDeepLink game 分支
        // (TGLinkRouter.ets:405-426) 同款解析 (short_name + bot), 最小承载: searchPublicChat(bot)
        // 验证存在后经 UiStore.openChat 打开 bot 会话 (REFERENCE §5 深链落点; 玩家可在会话内
        // 点游戏入口启动; 不 post(WebAppOpen) — 系统深链以会话为锚, 应用内链接仍走
        // TGLinkRouter 全屏承载, 不重复)。参数缺失/查无 bot → toast 明确提示, 不静默
        // (同 R52 F042 resolve/msg 兜底)。tg://?game= 裸形态 (host='') 外部无法拉起
        // (skills uris 无法声明裸 scheme, H12 收窄, module.json5:86-89), 分支不处理;
        // ShareGamePanel 复制链接收敛为显式 host 形态属跨文件遗留, 见报告
        const shortName = this.deepLinkParam(query, 'short_name');
        const botName = this.deepLinkParam(query, 'bot');
        if (shortName.length === 0 || botName.length === 0) {
          this.toast(rs('dlink_invalid', '链接无效或已过期'));
          return;
        }
        TDLibService.getInstance().searchPublicChat(botName).then((chat: Record<string, Object>) => {
          const chatId = (chat['id'] as number) ?? 0;
          if (chatId !== 0) {
            // P0 打开链收敛 (契约 §4.2): 深链消费后直调 UiStore.openChat, 不再 post(OpenChat) 扇出
            UiStore.getInstance().openChat(chatId, undefined, 'deepLink:game');
          } else {
            // R52 F042: 查无会话 (id=0 防御) 与 catch 同走兜底提示, 不静默
            this.toastDeepLinkNotFound();
          }
        }).catch(() => {
          // R52 F042: 原 catch 静默无反馈 — 复用 toastCb 提示 (tdesktop 对无效用户名有 toast)
          this.toastDeepLinkNotFound();
        });
      }
    } catch (e) {
      // 深链解析异常防御性兜底 (各分支失败路径均有显式 toast / 回调链处理, 此处仅防同步异常
      // 逃逸; 记录日志不静默 — 与 login 分支 catch 同款, L.error 不随 uri 入参防载荷外泄)
      L.error('DeepLinkService handleTgDeepLink 解析异常 err=%{public}s', JSON.stringify(e));
    }
  }

  /** R49 F79: 需登录态才能处理的深链判定 (resolve/join/msg/game 直发 TDLib RPC,
   *  未授权必失败; proxy/socks 登录前即可应用代理, 不拦截;
   *  R53 18-core-pc P2-1: game 分支恢复后 searchPublicChat 同依赖登录态, 判定同步加入) */
  private isAuthDependentDeepLink(host: string): boolean {
    if (host === 'resolve' || host === 'join' || host === 'msg' || host === 'game') return true;
    return false;
  }

  /** R49 F79: 惰性注册登录 Ready 监听 — Ready 后按 FIFO 重放缓存深链并注销
   *  (onAuthState 注册时立即回调当前状态; 非 Ready 状态直接忽略, 监听保留至登录完成;
   *  重放经 handleTgDeepLink 再入时已 Ready, 门控放行, 不递归入队) */
  private ensureAuthWatch(): void {
    if (this.authWatchReady) return;
    this.authWatchReady = true;
    const cb: TDAuthStateCallback = (state: TDAuthState) => {
      if (state !== TDAuthState.Ready) return;
      TDLibService.getInstance().removeAuthStateListener(cb);
      this.authWatchReady = false;
      // FIFO 重放 (与 earlyWants 消费同批语义)
      while (this.pendingDeepLink.length > 0) {
        const uri = this.pendingDeepLink.shift();
        if (uri !== undefined) {
          this.handleTgDeepLink(uri);
        }
      }
    };
    TDLibService.getInstance().onAuthState(cb);
  }

  /** R49 F75 (R48 B10 P2-2): tg://proxy 深链应用前置确认 — confirmCb 由 EntryAbility 注入
   *  (窗口 UIContext 弹确认框展示 server:port), 确认才 setProxy + persistDeepLinkProxy;
   *  取消/回调未注入/确认框异常 → 不应用不持久化 (安全默认: 深链参数仅作展示, 流量切换必须用户确认) */
  private applyProxyDeepLink(cfg: TDProxyConfig): void {
    const apply = (): void => {
      TDLibService.getInstance().setProxy(cfg).then(() => {
        // 持久化深链代理 (proxy_list_v2 等, 面板未打开时深链代理重启后仍生效)
        this.persistDeepLinkProxy(cfg);
        // UI 面板侧同步 (ProxySettingsPanel 监听此事件刷新列表)
        NotificationCenter.getInstance().post(TGEvent.ProxyApplied, cfg);
      }).catch(() => {});
    };
    if (this.confirmCb === undefined) {
      // 确认回调未注入 (窗口未就绪等): 安全默认不应用, 不静默切换代理
      L.info('tg://proxy 深链确认回调未注入, 跳过应用 server=%{public}s:%{public}d', cfg.proxyHost, cfg.proxyPort);
      return;
    }
    this.confirmCb(cfg.proxyHost, cfg.proxyPort).then((ok: boolean) => {
      if (ok) {
        apply();
      } else {
        L.info('tg://proxy 深链用户取消, 不应用代理 server=%{public}s:%{public}d', cfg.proxyHost, cfg.proxyPort);
      }
    }).catch(() => {
      // 确认框异常 (窗口不可用等): 按取消处理, 不应用
      L.info('tg://proxy 深链确认异常, 按取消处理 server=%{public}s:%{public}d', cfg.proxyHost, cfg.proxyPort);
    });
  }

  /** tg://proxy 深链持久化: F27 收敛委托 TDLibProxy.persistProxyItem (代理域唯一实现,
   *  与 TGLinkRouter 应用内 proxy/socks 深链同源, 消除 ~45 行重复体 — R53 18-core-pc P2-2 销项;
   *  写入 proxy_list_v2/活动索引/mode 与 AppConfig 单代理字段, 与 ProxySettingsPanel 格式一致,
   *  面板未打开时深链代理重启后仍生效) */
  private persistDeepLinkProxy(cfg: TDProxyConfig): void {
    TDLibProxy.persistProxyItem(cfg);
  }

  /** toast 提示统一出口 (F27: login 分支三文案复用; toastCb 未注入时降级日志, 不静默) */
  private toast(msg: string): void {
    if (this.toastCb !== undefined) {
      this.toastCb(msg);
    } else {
      L.info('深链 toast 回调未注入: %{public}s', msg);
    }
  }

  /** R52 F042: resolve/msg 查无会话/失败兜底提示 — 复用 dlink_invalid 已资源化文案
   *  (与 join 分支失败提示同款; toastCb 未注入时降级日志, 不静默。
   *  精确文案「未找到该用户或群组」需新增 rs key 并在 core/entry 双端 string.json 注册, 留跨文件轮) */
  private toastDeepLinkNotFound(): void {
    this.toast(rs('dlink_invalid', '链接无效或已过期'));
  }

  /** 深链查询参数解析 (key=value&... 取 key, URL 解码) */
  private deepLinkParam(query: string, key: string): string {
    const parts = query.split('&');
    for (const p of parts) {
      const eq = p.indexOf('=');
      if (eq > 0 && p.substring(0, eq) === key) {
        try {
          return decodeURIComponent(p.substring(eq + 1));
        } catch (e) {
          return p.substring(eq + 1);
        }
      }
    }
    return '';
  }
}

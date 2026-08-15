/**
 * IntentRouter — 所有点击 / 链接 / 按钮 / 分享入口的唯一路由器。
 * 重建合同 UI-TDLIB-REBUILD.md §3.12 / §10.1 的实现点。
 *
 * 职责：对任意字符串 / URI 按 §10.1 写死的分类顺序判定，命中即停；
 * 输出内部路由 (TGLinkRouter) 或平台 WantCommand，二者只居其一。
 *
 * 分类顺序 (§10.1)：
 *   1. 空 / 非法 → 失败态
 *   2. 内部协议 tg: / tg:// / telegram:// → TGLinkRouter / 内部 handler
 *   3. Telegram 短链主机 t.me / telegram.me / telegram.dog (含子域) → 解析成内部命令 (禁止送浏览器)
 *   4. Mini App / WebView 链接 → 内置 WebView
 *   5. tel: / mailto: / sms: / geo: → WantHost
 *   6. http / https → 先 openLink，失败再隐式 Want
 *   7. 本地文件 / 文档附件「用其他应用打开」→ FileUriHost 授权后再 Want
 *   8. 其它 scheme → query 能打开再发；否则失败 toast
 *
 * 不做：startAbility (走 WantHost)、downloadFile、toast (走回调让调用方提示)。
 * 内部链接解析委托 TGLinkRouter (已有成熟实现)，外部跳转委托 WantHost。
 */
import { common } from '@kit.AbilityKit';
import { TGLinkRouter } from '../pc/common/TGLinkRouter';
import { WantHost } from '../platform/WantHost';
import { Logger } from '../system/Logger';

const L: Logger = Logger.module('IntentRouter');

/** 路由来源 (日志 / 失败提示用) */
export type IntentFrom = 'bubble' | 'profile' | 'share' | 'settings' | 'search' | 'other';

/** 路由结果分类 (对应 §10.1 日志格式 intent raw=... class=internal|http|file|tel|fail) */
export type IntentClass = 'internal' | 'http' | 'file' | 'tel' | 'mail' | 'sms' | 'geo' | 'fail';

/** 路由选项 */
export interface RouteOptions {
  /** 来源场景 (日志用) */
  from?: IntentFrom;
  /** mime 类型 (文件打开用) */
  mime?: string;
  /** UIAbilityContext (未传则用 AppContext.get()) */
  context?: common.UIAbilityContext;
  /** 强制走系统浏览器 (跳过内部链接解析; 用于 LoginUrl 授权等必须由系统浏览器承载的场景) */
  forceExternal?: boolean;
}

/** 路由结果 */
export interface RouteResult {
  /** 分类 (日志/调用方判定用) */
  cls: IntentClass;
  /** true=已处理 (内部跳转成功 / 外部拉起成功 / 用户取消); false=失败需调用方提示 */
  handled: boolean;
  /** 失败时的提示文案 (handled=false 时有值) */
  failMessage?: string;
}

/** Telegram 短链主机 (§10.1 第 3 条: 含子域, 禁止送浏览器) */
const TG_SHORT_HOSTS: string[] = ['t.me', 'telegram.me', 'telegram.dog'];

/** Mini App / WebView 标记 (§10.1 第 4 条) — TdLib 标记的 WebApp 链接走内置 WebView */
function isMiniAppUrl(raw: string): boolean {
  const lower = raw.toLowerCase();
  // tg://webapp / 带 ?startapp= 的 bot 链接 / t.me/$username?startapp= (WebApp 入口)
  return lower.startsWith('tg://webapp')
    || (lower.includes('startapp=') && (lower.includes('t.me/') || lower.startsWith('tg://resolve')));
}

/** 判定是否 Telegram 站内链接 (§10.1 第 2-3 条) */
function isTelegramInternal(raw: string): boolean {
  return TGLinkRouter.isTelegramLink(raw);
}

/** 判定短链主机 (https://t.me/... 形式) */
function isTgShortLink(raw: string): boolean {
  const lower = raw.toLowerCase().trim();
  for (const host of TG_SHORT_HOSTS) {
    if (lower === 'https://' + host || lower.startsWith('https://' + host + '/')
      || lower === 'http://' + host || lower.startsWith('http://' + host + '/')) {
      return true;
    }
  }
  return false;
}

export class IntentRouter {
  private static inst: IntentRouter | null = null;

  static getInstance(): IntentRouter {
    if (IntentRouter.inst === null) {
      IntentRouter.inst = new IntentRouter();
    }
    return IntentRouter.inst;
  }

  /**
   * 路由任意字符串 / URI。唯一公开入口。
   * 调用方根据返回值 RouteResult.handled 决定是否 toast 提示失败。
   */
  async route(raw: string, opts?: RouteOptions): Promise<RouteResult> {
    const u = (raw ?? '').trim();
    const from: IntentFrom = opts?.from ?? 'other';
    if (u.length === 0) {
      L.info('intent raw=(empty) class=fail from=%{public}s', from);
      return { cls: 'fail', handled: false, failMessage: '空链接' };
    }

    // forceExternal: 跳过内部链接解析, 直接走系统浏览器 (LoginUrl 授权等场景)
    if (opts?.forceExternal === true) {
      const lowerFE = u.toLowerCase();
      if (lowerFE.startsWith('http://') || lowerFE.startsWith('https://')) {
        const ok = await WantHost.getInstance().openLink(u);
        L.info('intent raw=%{public}s class=http(forceExternal) ok=%{public}s', u, String(ok));
        return { cls: 'http', handled: ok, failMessage: ok ? undefined : '无可用浏览器' };
      }
    }

    // §10.1 第 2-3 条: 内部协议 + Telegram 短链 → 应用内解析 (禁止送浏览器)
    if (isTelegramInternal(u) || isTgShortLink(u)) {
      const ctx = opts?.context;
      if (ctx === undefined) {
        // 内部链接解析需要 UIAbilityContext (TGLinkRouter.open 用于 dialPhone 等兜底)
        L.warn('intent raw=%{public}s class=internal from=%{public}s 缺 context, 跳过', u, from);
        return { cls: 'internal', handled: false, failMessage: '缺少上下文' };
      }
      try {
        const ok = await TGLinkRouter.open(u, ctx);
        L.info('intent raw=%{public}s class=internal from=%{public}s ok=%{public}s', u, from, String(ok));
        return { cls: 'internal', handled: ok, failMessage: ok ? undefined : '无法在应用内打开此链接' };
      } catch (e) {
        L.error('intent raw=%{public}s class=internal err=%{public}s', u, JSON.stringify(e));
        return { cls: 'internal', handled: false, failMessage: '链接解析失败' };
      }
    }

    // §10.1 第 4 条: Mini App / WebView → 内置 WebView (不出系统浏览器)
    if (isMiniAppUrl(u)) {
      L.info('intent raw=%{public}s class=internal(miniapp) from=%{public}s', u, from);
      // Mini App 经 TGLinkRouter 内部解析 (tg://resolve?startapp= 已由上面 internal 分支处理;
      // 此处兜底纯 startapp 链接 — 走 internal 通道, TGLinkRouter 已覆盖)
      const ctx = opts?.context;
      if (ctx !== undefined) {
        try {
          const ok = await TGLinkRouter.open(u, ctx);
          return { cls: 'internal', handled: ok };
        } catch (e) {
          // fallthrough
        }
      }
      return { cls: 'internal', handled: false, failMessage: 'Mini App 打开失败' };
    }

    const lower = u.toLowerCase();

    // §10.1 第 5 条: tel: / mailto: / sms: / geo: → WantHost
    if (lower.startsWith('tel:')) {
      const ok = await WantHost.getInstance().openViewData(u);
      L.info('intent raw=%{public}s class=tel ok=%{public}s', u, String(ok));
      return { cls: 'tel', handled: ok, failMessage: ok ? undefined : '无可用拨号应用' };
    }
    if (lower.startsWith('mailto:')) {
      const ok = await WantHost.getInstance().openViewData(u);
      L.info('intent raw=%{public}s class=mail ok=%{public}s', u, String(ok));
      return { cls: 'mail', handled: ok, failMessage: ok ? undefined : '无可用邮件应用' };
    }
    if (lower.startsWith('sms:') || lower.startsWith('smsto:')) {
      const ok = await WantHost.getInstance().openViewData(u);
      L.info('intent raw=%{public}s class=sms ok=%{public}s', u, String(ok));
      return { cls: 'sms', handled: ok, failMessage: ok ? undefined : '无可用短信应用' };
    }
    if (lower.startsWith('geo:')) {
      const ok = await WantHost.getInstance().openViewData(u);
      L.info('intent raw=%{public}s class=geo ok=%{public}s', u, String(ok));
      return { cls: 'geo', handled: ok, failMessage: ok ? undefined : '无可用地图应用' };
    }

    // §10.1 第 6 条: http / https → openLink (App Linking)，失败再隐式 Want
    if (lower.startsWith('http://') || lower.startsWith('https://')) {
      const ok = await WantHost.getInstance().openLink(u);
      L.info('intent raw=%{public}s class=http ok=%{public}s', u, String(ok));
      return { cls: 'http', handled: ok, failMessage: ok ? undefined : '无可用浏览器' };
    }

    // §10.1 第 7 条: 本地文件 (file:// / 沙箱路径) → FileUriHost 授权后 Want
    if (lower.startsWith('file://') || isLocalPath(u)) {
      const ok = await WantHost.getInstance().openFile(u, opts?.mime);
      L.info('intent raw=%{public}s class=file ok=%{public}s', u, String(ok));
      return { cls: 'file', handled: ok, failMessage: ok ? undefined : '无应用可打开此文件' };
    }

    // §10.1 第 8 条: 其它 scheme → query 能打开再发；否则失败
    if (u.indexOf('://') >= 0 || lower.startsWith('tg:')) {
      const ok = await WantHost.getInstance().openViewData(u);
      L.info('intent raw=%{public}s class=http(other) ok=%{public}s', u, String(ok));
      return { cls: 'http', handled: ok, failMessage: ok ? undefined : '无应用可打开此链接' };
    }

    // 无 scheme 的纯文本: 视为搜索 (与 TGLinkRouter.openScanResult 非站内链接同语义)
    L.info('intent raw=%{public}s class=internal(search) from=%{public}s', u, from);
    const ctx = opts?.context;
    if (ctx !== undefined) {
      try {
        const ok = await TGLinkRouter.openScanResult(u, ctx);
        return { cls: 'internal', handled: ok };
      } catch (e) {
        // fallthrough
      }
    }
    return { cls: 'fail', handled: false, failMessage: '无法处理' };
  }
}

/** 判定是否本地文件路径 (沙箱绝对路径, 非 file:// uri) */
function isLocalPath(raw: string): boolean {
  // 鸿蒙沙箱路径常以 /data/ /storage/ 起头; 含扩展名的路径视为文件
  return raw.startsWith('/data/') || raw.startsWith('/storage/')
    || (raw.startsWith('/') && raw.lastIndexOf('.') > raw.lastIndexOf('/'));
}

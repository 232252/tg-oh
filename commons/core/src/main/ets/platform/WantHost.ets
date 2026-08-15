/**
 * WantHost — 系统跳转与文件授权的唯一入口 (文档 §3.19)
 *
 * 职责: 所有 startAbility / openLink / startAbilityByType 从这里发出。
 * - 必须拿 UIAbilityContext (来自 AppContext), 禁止从自定义组件瞎拿 context。
 * - 文件: fileUri.getUriFromPath + FLAG_AUTH_READ_URI_PERMISSION。
 * - 发出前 canOpenLink / queryAbilityInfo; 不能打开则返回错误给 Router, UI 给 toast。
 * - 只在主线程调用。
 *
 * 文档 §10.3 外部跳转约束:
 * - 必须 UIAbilityContext.startAbility / openLink; 页面里 getContext(this) 若拿到的不是
 *   Ability 上下文, 会静默失败。
 * - 必须在主线程。
 * - 后台 Ability 限制拉起; 从通知点进来要先回到前台再跳。
 * - 隐式 Want 要带 action + uri + type(mime) + entities: ['entity.system.browsable'] (浏览类)。
 * - 先 bundleManager.canOpenLink / queryAbilityInfo; 没有目标应用要告诉用户, 不要空 catch。
 *
 * 方法签名与 IntentRouter.ets 调用点 1:1 匹配:
 *   openLink(url)        — http/https, 走 App Linking
 *   openViewData(uri)    — tel/mailto/sms/geo/其它 scheme, action.viewData
 *   openFile(path, mime) — 本地文件, 需授权
 */
import { common, Want, wantConstant, bundleManager } from '@kit.AbilityKit';
import { fileUri } from '@kit.CoreFileKit';
import { AppContext } from '../service/AppContext';
import { Logger } from '../system/Logger';

const L: Logger = Logger.module('WantHost');

export class WantHost {
  private static inst: WantHost | null = null;
  /** 注入的 UIAbilityContext (AppRuntime 调 setContext); null 时回退 AppContext.get() */
  private ctx: common.UIAbilityContext | null = null;

  static getInstance(): WantHost {
    if (WantHost.inst === null) {
      WantHost.inst = new WantHost();
    }
    return WantHost.inst;
  }

  private constructor() {}

  /** 注入 UIAbilityContext (AppRuntime 调用; 未注入则从 AppContext.get() 取) */
  setContext(ctx: common.UIAbilityContext): void {
    this.ctx = ctx;
    L.info('context injected');
  }

  /** 取 UIAbilityContext: 优先注入值, 否则 AppContext.get() (未初始化抛错, 与原 getContext 行为一致) */
  private getContext(): common.UIAbilityContext {
    if (this.ctx !== null) {
      return this.ctx;
    }
    return AppContext.get();
  }

  /**
   * openLink — http/https 跳转 (走 App Linking, 文档 §10.1 第 6 条)。
   * 先 canOpenLink 判定有无目标应用; 不能打开返回 false 让 Router 提示用户。
   * openLink 失败降级隐式 Want (action.viewData + entity.system.browsable)。
   */
  async openLink(url: string): Promise<boolean> {
    const ctx: common.UIAbilityContext = this.getContext();
    // §10.3: 先 canOpenLink 判定有无目标应用 (同步 API, 无匹配返回 false, 链接非法抛错)
    try {
      if (!bundleManager.canOpenLink(url)) {
        L.warn('openLink canOpenLink=false (无目标应用): %{public}s', url);
        return false;
      }
    } catch (e) {
      // canOpenLink 可能因权限/版本不可用, 降级为直接尝试 openLink
      L.warn('openLink canOpenLink check failed, fallback to direct openLink: %{public}s', String(e));
    }
    // 走 App Linking (UIAbilityContext.openLink)
    try {
      await ctx.openLink(url);
      L.info('openLink ok: %{public}s', url);
      return true;
    } catch (e) {
      // openLink 失败 → 降级隐式 Want (浏览类, 文档 §10.1 第 6 条 "失败再隐式 Want")
      L.warn('openLink failed, fallback implicit want: %{public}s err=%{public}s', url, String(e));
      return await this.openByImplicitWant(url, '', true);
    }
  }

  /**
   * openViewData — tel/mailto/sms/geo/其它 scheme 跳转 (action.viewData, 文档 §10.1 第 5/8 条)。
   * 先 queryAbilityInfo 判定有无目标应用; 不能打开返回 false。
   */
  async openViewData(uri: string): Promise<boolean> {
    return await this.openByImplicitWant(uri, '', false);
  }

  /**
   * openFile — 本地文件跳转 (需授权, 文档 §10.1 第 7 条 / §3.19)。
   * fileUri.getUriFromPath + FLAG_AUTH_READ_URI_PERMISSION。
   * mime 缺省按 application/octet-stream 广播 (同 FileSaver.openWithSystem)。
   */
  async openFile(path: string, mime?: string): Promise<boolean> {
    const ctx: common.UIAbilityContext = this.getContext();
    // 去掉 file:// 前缀 (fileUri.getUriFromPath 需要绝对路径; 同 FileSaver new fileUri.FileUri(uri).path)
    let localPath: string = path;
    if (localPath.startsWith('file://')) {
      try {
        localPath = new fileUri.FileUri(localPath).path;
      } catch (e) {
        L.warn('openFile parse fileUri failed, strip prefix: %{public}s', String(e));
        localPath = localPath.substring('file://'.length);
      }
    }
    // 文件 uri 授权 (fileUri.getUriFromPath 生成 file://<bundleName>/... 授权 URI,
    // 收件方可读 — 手拼 file:// 收件方无法读取, 见 FileSaver 注释)
    let fileUriStr: string;
    try {
      fileUriStr = fileUri.getUriFromPath(localPath);
    } catch (e) {
      L.error('openFile getUriFromPath failed: %{public}s err=%{public}s', localPath, String(e));
      return false;
    }
    const realMime: string = (mime !== undefined && mime.length > 0) ? mime : 'application/octet-stream';
    const want: Want = {
      action: 'ohos.want.action.viewData',
      uri: fileUriStr,
      type: realMime,
      flags: wantConstant.Flags.FLAG_AUTH_READ_URI_PERMISSION,
    };
    // §10.3: 先 queryAbilityInfo 判定有无目标应用
    if (!await this.hasTargetAbility(want)) {
      L.warn('openFile no target app: path=%{public}s mime=%{public}s', localPath, realMime);
      return false;
    }
    try {
      await ctx.startAbility(want);
      L.info('openFile ok: path=%{public}s mime=%{public}s', localPath, realMime);
      return true;
    } catch (e) {
      L.error('openFile startAbility failed: path=%{public}s err=%{public}s', localPath, String(e));
      return false;
    }
  }

  /**
   * shareText — 分享文本 (action.sendData, 系统分享面板, 文档 §3.19)。
   * 拉起系统分享面板; 无可用分享应用返回 false (调用方可降级为复制)。
   */
  async shareText(text: string): Promise<boolean> {
    const ctx: common.UIAbilityContext = this.getContext();
    try {
      await ctx.startAbility({
        action: 'ohos.want.action.sendData',
        type: 'text/plain',
        parameters: { 'content': text }
      });
      L.info('shareText ok');
      return true;
    } catch (e) {
      L.error('shareText failed: %{public}s', String(e));
      return false;
    }
  }

  /**
   * shareFile — 分享文件 (action.sendData + uri, 隐式拉起匹配应用, 文档 §3.19)。
   * FileSaver 降级分享用 (ShareKit 面板拉起失败时兜底); 无匹配应用返回 false。
   * uri 须为 fileUri.getUriFromPath 授权 URI (手拼 file:// 收件方无法读取)。
   */
  async shareFile(uri: string, mime: string): Promise<boolean> {
    const ctx: common.UIAbilityContext = this.getContext();
    const realMime: string = mime.length > 0 ? mime : 'application/octet-stream';
    try {
      await ctx.startAbility({
        action: 'ohos.want.action.sendData',
        uri: uri,
        type: realMime,
      });
      L.info('shareFile ok: uri=%{public}s mime=%{public}s', uri, realMime);
      return true;
    } catch (e) {
      L.error('shareFile failed: uri=%{public}s err=%{public}s', uri, String(e));
      return false;
    }
  }

  /**
   * openAppSettings — 打开系统设置 → 本应用信息页 (含权限管理)。
   * action 'action.settings.app.info' + parameters.settingsParamBundleName (官方 FAQ, API 9+)。
   * PermissionManager 权限永久拒绝时引导用户跳转。
   */
  async openAppSettings(): Promise<boolean> {
    const ctx: common.UIAbilityContext = this.getContext();
    try {
      await ctx.startAbility({
        action: 'action.settings.app.info',
        parameters: { 'settingsParamBundleName': ctx.applicationInfo.name },
      });
      L.info('openAppSettings ok');
      return true;
    } catch (e) {
      L.error('openAppSettings failed: %{public}s', String(e));
      return false;
    }
  }

  /**
   * 隐式 Want 跳转 (action.viewData + uri + type + entities)。
   * @param uri        目标 uri
   * @param mime       mime 类型 (空串=不限, 由 URI scheme 匹配)
   * @param browsable  是否为浏览类 (http/https), 加 entity.system.browsable (文档 §10.3)
   */
  private async openByImplicitWant(uri: string, mime: string, browsable: boolean): Promise<boolean> {
    const ctx: common.UIAbilityContext = this.getContext();
    const entities: Array<string> = browsable ? ['entity.system.browsable'] : [];
    const want: Want = {
      action: 'ohos.want.action.viewData',
      uri: uri,
      entities: entities,
    };
    if (mime.length > 0) {
      want.type = mime;
    }
    // §10.3: 先 queryAbilityInfo 判定有无目标应用
    if (!await this.hasTargetAbility(want)) {
      L.warn('implicit want no target app: uri=%{public}s', uri);
      return false;
    }
    try {
      await ctx.startAbility(want);
      L.info('implicit want ok: uri=%{public}s', uri);
      return true;
    } catch (e) {
      L.error('implicit want startAbility failed: uri=%{public}s err=%{public}s', uri, String(e));
      return false;
    }
  }

  /**
   * 判定有无目标应用 (文档 §10.3: 先检查再发, 失败有提示, 不空 catch)。
   * SDK 无 queryAbilityInfo (OpenHarmony 精简版):
   * - http/https: bundleManager.canOpenLink (同步, App Linking 判定)
   * - 其它 scheme/file: bundleManager.getAbilityInfo(uri) 按 uris 匹配 (API 20+);
   *   抛错/查不到时降级为假定有目标 (由 startAbility 自身 reject 兜底, 不空 catch)。
   */
  private async hasTargetAbility(want: Want): Promise<boolean> {
    const uri: string = want.uri ?? '';
    if (uri.startsWith('http://') || uri.startsWith('https://')) {
      try {
        return bundleManager.canOpenLink(uri);
      } catch (e) {
        // canOpenLink 可能因权限/版本不可用, 降级为假定有目标
        L.warn('canOpenLink failed, assume target exists: %{public}s', String(e));
        return true;
      }
    }
    try {
      const infos: Array<bundleManager.AbilityInfo> = await bundleManager.getAbilityInfo(uri,
        bundleManager.AbilityFlag.GET_ABILITY_INFO_DEFAULT);
      if (infos.length === 0) {
        return false;
      }
      return true;
    } catch (e) {
      // getAbilityInfo 可能因权限/未声明 uris/版本不可用, 降级为假定有目标 (由 startAbility reject 兜底)
      L.warn('getAbilityInfo failed, assume target exists: %{public}s', String(e));
      return true;
    }
  }
}

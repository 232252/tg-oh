import { abilityAccessCtrl, Permissions, PermissionRequestResult } from '@kit.AbilityKit';
import { window, promptAction } from '@kit.ArkUI';
import { BusinessError } from '@kit.BasicServicesKit';
import { Logger } from './Logger';
import { rs } from '../service/ResText';
import { AppContext } from '../service/AppContext';
import { WantHost } from '../platform/WantHost';

const L: Logger = Logger.module('PermissionManager');

/**
 * 运行时权限申请适配层 (system/ 适配层职责)
 * - requestMicrophone(): 录音 (语音消息/通话)
 * - requestCamera(): 拍照/视频通话
 * - requestLocation(): 发送位置 (LOCATION + APPROXIMATELY_LOCATION 同授)
 * 被拒返回 false, 调用方优雅降级 (提示而非崩溃)。
 *
 * R33 FIX-R6: 权限拒绝引导增强
 * - 永久拒绝检测: requestPermissionsFromUser 返回 dialogShownResults[i]=false 且未授予
 *   → 用户此前已勾选"拒绝后不再询问", 系统不再弹窗, 仅系统设置可恢复;
 * - showDeniedGuide(): 永久拒绝 → 确认框「去设置开启」(openAppSettings 跳系统设置
 *   应用信息页); 普通拒绝 → 保持调用方 toast 文案 (下次使用时系统仍会弹窗);
 * - openAppSettings(): action.settings.app.info + settingsParamBundleName (官方 FAQ,
 *   API 9+, 非系统 API 可用; requestPermissionOnApplicationSetting 为系统 API 不可用)。
 */
export class PermissionManager {
  private static instance: PermissionManager;

  /** 永久拒绝登记 (进程生命周期; 系统永久拒绝态下每次申请都会返回未弹窗未授予) */
  private permanentDenyPerms: Set<string> = new Set<string>();

  static getInstance(): PermissionManager {
    if (!PermissionManager.instance) {
      PermissionManager.instance = new PermissionManager();
    }
    return PermissionManager.instance;
  }

  /** 检查并申请麦克风权限, 返回是否已授予 */
  async requestMicrophone(): Promise<boolean> {
    return await this.request('ohos.permission.MICROPHONE');
  }

  /** 检查并申请相机权限, 返回是否已授予 */
  async requestCamera(): Promise<boolean> {
    return await this.request('ohos.permission.CAMERA');
  }

  /** 检查并申请定位权限 (FIX-35a: 精准位置需 LOCATION + APPROXIMATELY_LOCATION 同授,
   *  一次弹窗申请; 仅模糊授于/仅精准授于均按未授予处理, 调用方提示降级)。
   *  依据: docs/pitfalls/kit-location.md 权限三件套 + location-permission-guidelines:
   *  「同时申请 APPROXIMATELY_LOCATION 和 LOCATION → 获取到精准位置(米级)」 */
  async requestLocation(): Promise<boolean> {
    try {
      const ctx = AppContext.get();
      const atManager = abilityAccessCtrl.createAtManager();
      const perms: Permissions[] = ['ohos.permission.APPROXIMATELY_LOCATION', 'ohos.permission.LOCATION'];
      const need: Permissions[] = [];
      for (const p of perms) {
        const st = await atManager.checkAccessToken(ctx.applicationInfo.accessTokenId, p);
        if (st !== abilityAccessCtrl.GrantStatus.PERMISSION_GRANTED) {
          need.push(p);
        }
      }
      if (need.length === 0) return true;
      const result = await atManager.requestPermissionsFromUser(ctx, need);
      for (let i = 0; i < result.authResults.length; i++) {
        if (result.authResults[i] !== abilityAccessCtrl.GrantStatus.PERMISSION_GRANTED) {
          this.recordPermanentDeny(result, need, i);
          return false;
        }
      }
      return true;
    } catch (e) {
      L.warn('定位权限申请失败 %{public}s', JSON.stringify(e));
      return false;
    }
  }

  /** 仅查询定位双权限是否已授予 (不弹窗)。
   *  F23: 后台连续定位前置校验用 — 后台场景不可弹窗 (requestPermissionsFromUser 需前台
   *  可见), 直播共享前台发起时已双权限同授 (requestLocation), 后台仅复查状态即可;
   *  未授予返回 false, 调用方 (LocationService.startContinuousFix) 维持停更降级 */
  async isLocationGranted(): Promise<boolean> {
    try {
      const ctx = AppContext.get();
      const atManager = abilityAccessCtrl.createAtManager();
      const perms: Permissions[] = ['ohos.permission.APPROXIMATELY_LOCATION', 'ohos.permission.LOCATION'];
      for (const p of perms) {
        const st = await atManager.checkAccessToken(ctx.applicationInfo.accessTokenId, p);
        if (st !== abilityAccessCtrl.GrantStatus.PERMISSION_GRANTED) return false;
      }
      return true;
    } catch (e) {
      L.warn('定位权限查询失败 %{public}s', JSON.stringify(e));
      return false;
    }
  }

  /** 该权限是否已被用户永久拒绝 (系统不再弹窗, 仅系统设置可恢复)。
   *  用于被拒后的引导分支: 永久拒绝 → 弹「去设置开启」确认框 */
  isPermanentlyDenied(perm: string): boolean {
    return this.permanentDenyPerms.has(perm);
  }

  /** 权限被拒后的用户引导 (R33 FIX-R6):
   *  - 永久拒绝 → 确认框「去设置开启」(openAppSettings → 系统设置应用信息页权限项);
   *    系统不再弹窗, 设置页是唯一恢复路径, 必须给入口;
   *  - 普通拒绝 → 保持调用方 toast 文案 (下次使用时系统仍会弹窗, 无需打断交互) */
  showDeniedGuide(perm: string, message: string): void {
    if (!this.isPermanentlyDenied(perm)) {
      this.showToast(message);
      return;
    }
    try {
      const ctx = AppContext.get();
      // 经窗口 UIContext 弹确认框 (core 服务无组件上下文; 同 EntryAbility 双击退出
      // 提示先例 window.getLastWindow().getUIContext(); 窗口不可用降级 toast)
      window.getLastWindow(ctx).then((win: window.Window) => {
        win.getUIContext().getPromptAction().showDialog({
          title: rs('perm_denied_title', '权限已被拒绝'),
          message: message + rs('perm_denied_settings_hint', '，请在系统设置中开启'),
          buttons: [
            // 硬编码色值 (P3 19-system-misc.md:110): core(HAR) 无资源目录, $r('app.color.*')
            // 隐式依赖 entry 资源键 (删除即静默失效); 取值对齐 entry base/element/color.json
            // 同键 — 取消键取双模式可读中性灰, 主键取 Telegram 蓝, 深色模式对比度仍可读;
            // entry 调整主色时须同步此处
            { text: rs('cancel', '取消'), color: '#6E757D' },
            { text: rs('perm_denied_go_settings', '去设置开启'), color: '#2295E8' },
          ],
        }).then((res: promptAction.ShowDialogSuccessResponse) => {
          if (res.index === 1) {
            this.openAppSettings();
          }
        }).catch(() => {});
      }).catch(() => {
        this.showToast(message);
      });
    } catch (e) {
      this.showToast(message);
    }
  }

  /** 打开系统设置 → 本应用信息页 (含权限管理; 官方 FAQ 写法, API 9+:
   *  action 'action.settings.app.info' + parameters.settingsParamBundleName;
   *  跳转失败静默降级, 不阻断主流程。
   *  文档 §3.19/§阶段G: startAbility 经 WantHost 单入口, 不在 PermissionManager 直调) */
  openAppSettings(): void {
    WantHost.getInstance().openAppSettings().catch((e: BusinessError) => {
      L.warn('打开应用设置失败 %{public}s', JSON.stringify(e));
    });
  }

  private async request(perm: Permissions): Promise<boolean> {
    try {
      const ctx = AppContext.get();
      const atManager = abilityAccessCtrl.createAtManager();
      const grantStatus = await atManager.checkAccessToken(
        ctx.applicationInfo.accessTokenId, perm);
      if (grantStatus === abilityAccessCtrl.GrantStatus.PERMISSION_GRANTED) {
        return true;
      }
      const result = await atManager.requestPermissionsFromUser(ctx, [perm]);
      const state = result.authResults.length > 0 ? result.authResults[0] : abilityAccessCtrl.GrantStatus.PERMISSION_DENIED;
      if (state !== abilityAccessCtrl.GrantStatus.PERMISSION_GRANTED) {
        this.recordPermanentDeny(result, [perm], 0);
      }
      return state === abilityAccessCtrl.GrantStatus.PERMISSION_GRANTED;
    } catch (e) {
      L.warn('权限申请失败 %{public}s: %{public}s', perm, JSON.stringify(e));
      return false;
    }
  }

  /** 永久拒绝登记: 本次申请系统未弹窗 (dialogShownResults[i]=false) 且未授予 →
   *  用户此前勾选「拒绝后不再询问」; dialogShownResults 缺失 (旧版本/异常) 按已弹窗处理,
   *  不误判永久拒绝 */
  private recordPermanentDeny(result: PermissionRequestResult,
    perms: Permissions[], i: number): void {
    const shownArr: boolean[] | undefined = result.dialogShownResults;
    const shown: boolean = shownArr !== undefined && shownArr.length > i ? shownArr[i] : true;
    if (!shown && i < perms.length) {
      this.permanentDenyPerms.add(perms[i]);
      L.info('权限 %{public}s 已被永久拒绝, 后续引导去系统设置开启', perms[i]);
    }
  }

  /** 经窗口 UIContext 弹 toast (core 服务无组件上下文; 窗口不可用静默) */
  private showToast(message: string): void {
    try {
      const ctx = AppContext.get();
      window.getLastWindow(ctx).then((win: window.Window) => {
        win.getUIContext().getPromptAction().showToast({ message: message });
      }).catch(() => {});
    } catch (e) {
      L.warn('权限提示展示失败 %{public}s', JSON.stringify(e));
    }
  }
}

import { geoLocationManager } from '@kit.LocationKit';
import { appManager } from '@kit.AbilityKit';
import { Logger } from './Logger';
import { PermissionManager } from './PermissionManager';

const L: Logger = Logger.module('LocationService');

/**
 * 定位适配层 (FIX-35a, system/ 职责: 鸿蒙 API 只允许出现在本层, 同 NetMonitor 头注释约束)
 *
 * 封装 @kit.LocationKit 单次定位 (getCurrentLocation + SingleLocationRequest, API 12+):
 * - 权限: 经 PermissionManager.requestLocation 一次弹窗申请 LOCATION + APPROXIMATELY_LOCATION
 *   (同时授予返回米级精准位置; 被拒返回 null, 调用方提示降级)
 * - 坐标系: 系统返回 WGS-84, 与 TDLib location 协议一致, 无需转换
 *   (location-guidelines: 「通过本模块获取到的坐标均为 WGS-84 坐标系坐标点」)
 * - 单次 vs 连续: 前台轮询走单次定位 (getCurrentLocation + locatingTimeoutMs);
 *   后台续更走连续订阅 (on('locationChange') + ContinuousLocationRequest, 见
 *   startContinuousFix) — 由业务层 (service/LiveLocationManager) 切换, 本层不持有长活订阅
 * - 后台定位 (F23 销项, 原 R52 P2-1): 官方现行指南 (location-permission-guidelines.md 步骤 3)
 *   后台定位 = 前台定位权限 (LOCATION + APPROXIMATELY_LOCATION) + LOCATION 类型长时任务;
 *   permissions-for-all-user.md §LOCATION_IN_BACKGROUND 同样明确「可通过申请 LOCATION 类型
 *   的长时任务和前台位置权限的方式在后台获取位置, 而不必申请后台位置权限」→ 无需
 *   LOCATION_IN_BACKGROUND 受限权限 (免 AGC 审核)。长时任务由 EntryAbility 统一申请/刷新
 *   (bgModes 按 LiveLocationManager.isFeeding 并入 'location'), 本层仅提供后台连续订阅;
 *   未申请长时任务时后台定位依然被系统禁止 (getCurrentLocation 快速失败, 见 isForeground),
 *   用户删除长时任务通知/系统取消任务后停更属预期降级 (回前台自动恢复)
 *
 * 接线点:
 *   features/history SendLocationPanel 「获取当前位置」按钮 → getCurrentLocation()
 *   service/LiveLocationManager.tick() → getCurrentLocation() → TDLibService.updateLiveLocationPosition()
 *   service/LiveLocationManager.onAppBackground() → startContinuousFix() (配 LOCATION 长时任务)
 *   service/LiveLocationManager.stopFeeding()/onAppForeground() → stopContinuousFix()
 *
 * 陷阱预知 (docs/pitfalls/kit-location.md): 授权拒绝后不再弹窗需引导设置; 模拟器返回模拟坐标;
 * 室内 GNSS 弱需 WiFi 辅助, accuracy 如实回传由调用方决定是否上报。
 */

/** 单次定位结果 (WGS-84) */
export interface TGLocFix {
  /** 纬度 (-90~90) */
  latitude: number;
  /** 经度 (-180~180) */
  longitude: number;
  /** 精度 (米; 0=未知, 对应 TDLib location.horizontal_accuracy) */
  accuracy: number;
  /** 方向角 (0-360, 0=未知; 对应 liveLocation.heading) */
  direction: number;
  /** 定位时刻 (epoch ms) */
  time: number;
}

export class LocationService {
  private static instance: LocationService;
  /** 定位请求互斥 (面板连点/多调用方并发时仅一个在途, 防止权限弹窗叠弹) */
  private locating: boolean = false;
  /** 连续定位回调包装 (字段持有: on/off('locationChange') 须同引用注销, 内联箭头无法移除) */
  private contCb: ((loc: geoLocationManager.Location) => void) | null = null;
  /** 连续定位结果转发目标 (业务层回调; contCb 内引用, 随 stopContinuousFix 清空) */
  private contSink: ((fix: TGLocFix | null) => void) | null = null;

  static getInstance(): LocationService {
    if (!LocationService.instance) {
      LocationService.instance = new LocationService();
    }
    return LocationService.instance;
  }

  /** 获取当前位置 (WGS-84, 单次定位)。
   *  权限被拒 / 定位超时 / 系统错误 / 退后台 → null (调用方 toast 降级, 不抛异常)。
   *  @param timeoutMs 单次定位超时 (官方建议 10s; 直播喂给用 8s 让出节流窗口) */
  async getCurrentLocation(timeoutMs: number = 10000): Promise<TGLocFix | null> {
    if (this.locating) return null;
    this.locating = true;
    try {
      // 退后台快速失败 (P2-1): 未申请 LOCATION_IN_BACKGROUND + 无定位长时任务时, 后台定位必然
      // 等到 locatingTimeoutMs 才超时失败; 先判前台再发起请求, 避免直播喂给退后台后每 4s tick
      // 白等 8s 超时 (定位为耗电大头, 见头注释"后台限制")
      if (!(await this.isForeground())) {
        L.info('LocationService: 应用不在前台, 跳过定位 (直播位置退后台停更, 回前台恢复)');
        return null;
      }
      const granted = await PermissionManager.getInstance().requestLocation();
      if (!granted) {
        L.warn('LocationService: 定位权限未授予, 降级返回 null');
        return null;
      }
      // API 12+ SingleLocationRequest: locatingPriority + locatingTimeoutMs (必填)
      // PRIORITY_LOCATING_SPEED: GNSS+网络混合最快出结果 (发送位置场景时延敏感, 功耗可接受)
      const request: geoLocationManager.SingleLocationRequest = {
        'locatingPriority': geoLocationManager.LocatingPriority.PRIORITY_LOCATING_SPEED,
        'locatingTimeoutMs': Math.max(1000, timeoutMs),
      };
      const loc: geoLocationManager.Location = await geoLocationManager.getCurrentLocation(request);
      return this.mapFix(loc);
    } catch (e) {
      L.warn('LocationService: 定位失败 %{public}s', JSON.stringify(e));
      return null;
    } finally {
      this.locating = false;
    }
  }

  /** 开启后台连续定位订阅 (F23: 直播位置后台续更, 配 EntryAbility LOCATION 长时任务使用)。
   *  API 12+ ContinuousLocationRequest (js-apis-geoLocationManager.md:125-137): interval 单位
   *  秒 (默认 1, >=0, 0=不限制上报间隔), locationScenario 必填; 官方示例见 :660-672。
   *  场景选 UserActivityScenario.NAVIGATION (0x401): 直播位置共享 = 户外实时位置,
   *  GNSS 为主精度优先; 官方说明 (:427) — 持续定位超 30s 无法获取 GNSS 结果自动回落
   *  网络定位, 室内弱信号不中断。
   *  权限: 后台不可弹窗, 仅校验已授权 (前台发起共享时已双权限同授); 未授权返回 false,
   *  调用方维持停更降级。
   *  陷阱: ① on/off 须同回调引用 (off 缺省参数会清空全部同 type 订阅, 误伤其他订阅方);
   *  ② on('locationChange') 为同步抛错 (无 Promise 形态), 必须 try/catch;
   *  ③ 本层幂等 — 已激活时重复订阅返回 false。
   *  @param intervalSec 上报间隔 (秒; 对齐 LiveLocationManager 4s 采样)
   *  @param sink 定位结果回调 (null=定位结果缺坐标等异常) */
  async startContinuousFix(intervalSec: number, sink: (fix: TGLocFix | null) => void): Promise<boolean> {
    if (this.contCb !== null) {
      L.warn('LocationService: 连续定位已激活, 忽略重复订阅请求');
      return false;
    }
    if (!(await PermissionManager.getInstance().isLocationGranted())) {
      L.warn('LocationService: 定位权限未授予, 后台连续定位不可用 (维持停更降级)');
      return false;
    }
    this.contSink = sink;
    this.contCb = (loc: geoLocationManager.Location): void => {
      if (this.contSink !== null) this.contSink(this.mapFix(loc));
    };
    try {
      const request: geoLocationManager.ContinuousLocationRequest = {
        'interval': Math.max(1, Math.round(intervalSec)),
        'locationScenario': geoLocationManager.UserActivityScenario.NAVIGATION,
      };
      geoLocationManager.on('locationChange', request, this.contCb);
      L.info('LocationService: 连续定位订阅开启 interval=%{public}d s',
        Math.max(1, Math.round(intervalSec)));
      return true;
    } catch (e) {
      L.warn('LocationService: 连续定位订阅失败 %{public}s', JSON.stringify(e));
      this.stopContinuousFix();
      return false;
    }
  }

  /** 关闭后台连续定位订阅 (幂等; on/off 同引用精确注销, 见 startContinuousFix 陷阱①) */
  stopContinuousFix(): void {
    if (this.contCb === null) return;
    try {
      geoLocationManager.off('locationChange', this.contCb);
    } catch (e) {
      L.warn('LocationService: 连续定位退订异常 %{public}s', JSON.stringify(e));
    }
    this.contCb = null;
    this.contSink = null;
  }

  /** Location → TGLocFix 映射 (单次/连续共用; WGS-84 直通, 见头注释坐标系条目) */
  private mapFix(loc: geoLocationManager.Location): TGLocFix | null {
    if (typeof loc['latitude'] !== 'number' || typeof loc['longitude'] !== 'number') {
      L.warn('LocationService: 定位结果缺坐标');
      return null;
    }
    return {
      latitude: loc['latitude'],
      longitude: loc['longitude'],
      // Location.accuracy (米); direction 0-360 (0=未知) — 与 TDLib liveLocation.heading 同语义
      accuracy: typeof loc['accuracy'] === 'number' ? loc['accuracy'] : 0,
      direction: typeof loc['direction'] === 'number' ? loc['direction'] : 0,
      time: Date.now(),
    };
  }

  /** 是否已有在途定位请求 (面板展示"定位中"状态用) */
  isLocating(): boolean {
    return this.locating;
  }

  /** 应用是否在前台 (退后台快速失败判断用)。
   *  逐次实时查询 @kit.AbilityKit appManager.getRunningProcessInformation():
   *  - 无 GET_RUNNING_INFO 权限时仅返回当前进程信息 (d.ts 注释明确), 首元素即本应用进程;
   *    state 字段 API 10+ (ProcessState: STATE_FOREGROUND/STATE_ACTIVE=前台, STATE_BACKGROUND=后台)
   *  - 保守降级: 仅明确 STATE_BACKGROUND 才判后台跳过; 查询异常/空数组/state 缺失按前台处理,
   *    避免误判导致前台主场景的定位被跳过
   *  - 开销: 轻量 IPC, 远小于一次定位请求 (直播 tick 每 4s 一次, 可接受) */
  private async isForeground(): Promise<boolean> {
    try {
      const infos: appManager.ProcessInformation[] = await appManager.getRunningProcessInformation();
      return infos.length === 0 || infos[0].state !== appManager.ProcessState.STATE_BACKGROUND;
    } catch (e) {
      L.warn('LocationService: 前台状态查询失败, 按前台处理 %{public}s', JSON.stringify(e));
      return true;
    }
  }
}

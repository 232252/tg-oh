import { connection } from '@kit.NetworkKit';
import { Logger } from './Logger';

const L: Logger = Logger.module('NetMonitor');

/**
 * 网络状态监听 (system/ 职责: 鸿蒙 API 只允许出现在本层)
 * 监听 WiFi↔Cellular 切换 + 断网/恢复, 供 UI 显示 + 触发 TDLib 重连检查。
 *
 * - start(): 注册全局监听 (EntryAbility.onWindowStageCreate 调用一次)
 * - getType(): 当前网络类型 'wifi' | 'cellular' | 'other' | 'none'
 * - onRestore(cb): 注册网络从无→有恢复回调 (供 TDLibService 主动触发重连)
 * - onLost(cb): 注册网络从有→无断线回调 (R49 F42: 通话域断线提示用)
 *
 * 接线点 (entry/entryability/EntryAbility.ets):
 *   onWindowStageCreate: NetMonitor.getInstance().start() (:291);
 *   onRestore(this.restoreCb) (:299) — restoreCb → repullAfterReconnect() (:546,
 *   loadChats/loadNewer 真实请求触发 TDLib 重连, 替代已弃用的 getConnectionState()
 *   读字段方案; R52 20-entry-lifecycle 要求传字段引用, onDestroy 精确注销防 Ability
 *   重建后旧实例回调残留重复触发)。
 *   TDLib 内部自带重连, 本回调仅作"更快感知"触发 (TDLibService 另有 onReconnected 可复用)。
 *
 * 注意: TDLib 内部已有重连, 本层是"更快感知 + UI 可见"的增强, 非必需。
 * 编译修复: connection 无模块级 on()/BearerType, 须 createNetConnection()+register(),
 * 承载类型枚举为 NetBearType (@ohos.net.connection d.ts; 事件订阅 API 8+,
 * 同步探测 getDefaultNetSync/getNetCapabilitiesSync 为 API 10+ 变体)。
 */
export class NetMonitor {
  private static instance: NetMonitor;
  private netType: string = 'none';
  private restoreCallbacks: Set<() => void> = new Set();
  /** 断线回调 (R49 F42: 网络从有→无 (netType → 'none') 时触发, 通话域提示「网络已断开」) */
  private lostCallbacks: Set<() => void> = new Set();
  private started: boolean = false;
  /** 网络连接订阅 (createNetConnection, register 后才收事件) */
  private netConn: connection.NetConnection | undefined = undefined;

  static getInstance(): NetMonitor {
    if (!NetMonitor.instance) {
      NetMonitor.instance = new NetMonitor();
    }
    return NetMonitor.instance;
  }

  /** 当前网络类型 */
  getType(): string {
    return this.netType;
  }

  /** 注册网络恢复回调 (无→有) */
  onRestore(cb: () => void): void {
    this.restoreCallbacks.add(cb);
  }

  removeRestoreListener(cb: () => void): void {
    this.restoreCallbacks.delete(cb);
  }

  /** 注册断线回调 (网络从有→无; R49 F42 通话域断线提示用, 同 onRestore 全局常驻语义) */
  onLost(cb: () => void): void {
    this.lostCallbacks.add(cb);
  }

  removeLostListener(cb: () => void): void {
    this.lostCallbacks.delete(cb);
  }

  /** 触发断线回调 (netType 已更新为 'none'/'other' 后调用; 单回调异常不影响其他) */
  private emitLost(): void {
    for (const cb of this.lostCallbacks) {
      try { cb(); } catch (e) { /* ignore */ }
    }
  }

  /** 启动全局网络监听 (仅一次) */
  start(): void {
    if (this.started) return;
    this.started = true;
    try {
      // 初始探测当前网络
      this.refreshType();
      const nc = connection.createNetConnection();
      // 监听网络可用 (连上 WiFi/蜂窝)
      nc.on('netAvailable', (netHandle: connection.NetHandle) => {
        const prev = this.netType;
        this.refreshType();
        L.info('NetMonitor: 网络可用 net=%{public}d (%{public}s → %{public}s)',
          netHandle.netId, prev, this.netType);
        if (prev === 'none' || prev === 'other') {
          // 从断网恢复 → 触发回调 (TDLib 重连; 网络切换误触发时 TDLib 重连检查为空操作)
          for (const cb of this.restoreCallbacks) {
            try { cb(); } catch (e) { /* ignore */ }
          }
        }
      });
      // 监听网络丢失 (仅丢失一个网络不代表断网, 重新探测真实状态)
      nc.on('netLost', (netHandle: connection.NetHandle) => {
        const prev = this.netType;
        const now = this.refreshType();
        L.warn('NetMonitor: 网络丢失 net=%{public}d (%{public}s → %{public}s)',
          netHandle.netId, prev, now);
        // R49 F42: 探测后确认真断网 (无任何可用网络) → 触发断线回调
        // (通话域提示「网络已断开」; WiFi↔Cellular 切换时另网仍可用, now 非 none 不触发)
        if (now === 'none' || now === 'other') {
          this.emitLost();
        }
      });
      // 监听网络能力变化 (WiFi↔Cellular 切换)
      nc.on('netCapabilitiesChange', (info: connection.NetCapabilityInfo) => {
        void info;
        this.refreshType();
      });
      nc.register((err) => {
        if (err) {
          // 复位 started, 允许下次 start() 重试
          this.started = false;
          // P3 (19-system-misc.md:113): 失败对象不保留 — 否则下次 start() 覆盖重建时
          // this.netConn 仍持有已注册失败/残留监听的旧 nc (无 unregister 路径)
          this.netConn = undefined;
          L.warn('NetMonitor register 失败: %{public}s', JSON.stringify(err));
        }
      });
      this.netConn = nc;
    } catch (e) {
      L.warn('NetMonitor 启动失败: %{public}s', JSON.stringify(e));
    }
  }

  /** 停止监听 (进程退出前; 单例场景通常不调用) */
  stop(): void {
    if (!this.started) return;
    this.started = false;
    const nc = this.netConn;
    this.netConn = undefined;
    if (nc !== undefined) {
      try {
        nc.unregister(() => {});
      } catch (e) { /* ignore */ }
    }
  }

  /** 探测当前网络类型, 返回探测结果 */
  private refreshType(): string {
    try {
      const net = connection.getDefaultNetSync();
      if (net.netId) {
        const cap = connection.getNetCapabilitiesSync(net);
        if (cap.bearerTypes.indexOf(connection.NetBearType.BEARER_WIFI) >= 0) {
          this.netType = 'wifi';
        } else if (cap.bearerTypes.indexOf(connection.NetBearType.BEARER_CELLULAR) >= 0) {
          this.netType = 'cellular';
        } else {
          this.netType = 'other';
        }
      } else {
        this.netType = 'none';
      }
    } catch (e) {
      this.netType = 'none';
    }
    return this.netType;
  }
}

// FIX-47b (R21 P2 批量轮): 崩溃采集 + 恢复
// 链路:
//   1. appRecovery.enableAppRecovery — API 级崩溃重启 (JS 异常/卡死), 须 module.json5
//      recoverable:true + EntryAbility onSaveState/setRestoreEnabled 状态恢复链配合
//   2. errorManager.on('error') — 进程内未捕获 JS 异常即时记录 (onUnhandledException
//      未捕获异常 + onException Promise 拒绝, R50 A2 补), 崩溃现场在进程死亡前落盘,
//      不依赖异步事件
//   3. hiAppEvent.addWatcher — 订阅 APP 域 FAULT 事件 (APP_CRASH/APP_FREEZE/
//      APP_HICOLLIE/APP_KILLED), 兜底采集系统侧崩溃事件
//   4. 「上次崩溃」持久化: 独立 preferences store (tgoh_crash, 不侵入 AppConfig),
//      设置页 LastCrashedPanel 展示 (PC LastCrashedWindow 简化版)
// 鸿蒙 API 批注 (核对 SDK 26.0.0 本机 d.ts):
//   - @ohos.hiviewdfx.hiAppEvent.d.ts: Watcher 属性为 appEventFilters (API18+ 数组形态,
//     旧 filter 单对象已移除, 全文件无 @deprecated); onReceive 为实时回调; EventType.FAULT=1;
//     domain 'APP' 为事件域字面量 (d.ts 仅暴露 hiAppEvent.domain.OS 常量, APP 域事件
//     本应用可订阅无需权限; OS 域系统事件需额外订阅权限, 不引入)
//   - @ohos.app.ability.errorManager.d.ts: on('error', ErrorObserver) 返回 observerId;
//     ErrorObserver.onUnhandledException(errMsg) 必选回调 (errMsg 含消息+堆栈);
//     onException?(errObject: Error) 可选回调 (API10+, Promise 拒绝等异常类型, 走同一条
//     record 落盘链; 与 onUnhandledException 同源崩溃由 5s 去重窗口合并, R50 A2 接线)
//   - @ohos.app.ability.appRecovery.d.ts: enableAppRecovery(restart?, saveOccasion?,
//     saveMode?) 无 context 参数 (API11+); RestartFlag.ALWAYS_RESTART=0 /
//     SaveOccasionFlag.SAVE_WHEN_ERROR / SaveModeFlag.SAVE_WITH_FILE; @StageModelOnly —
//     须 UIAbility 生命周期内使能 (官方示例即于 EntryAbility.onCreate 调用)
//   - NativeCrash 采集缺口 (47-8): 本 SDK 预定义事件常量无 CPP_CRASH (faultLogger 已
//     deprecated, FaultLogExtensionAbility 需 module.json5 注册 extension 且成本高于
//     watcher); native 崩溃重启由 ALWAYS_RESTART 兜底 (RESTART_WHEN_CPP_CRASH 自 API24)
import { Logger } from '../system/Logger';
import { preferences } from '@kit.ArkData'; // 崩溃记录独立 KV store (tgoh_crash, 不侵入 AppConfig)
import { common, errorManager, appRecovery } from '@kit.AbilityKit'; // 崩溃重启 (enableAppRecovery) + 进程内未捕获异常 (on('error')), 批注见文件头
import { hiAppEvent } from '@kit.PerformanceAnalysisKit'; // 系统侧崩溃事件 watcher (APP 域 FAULT, 无需权限), 批注见文件头

const L = Logger.module('CrashRecorder');

/** 崩溃去重窗口 (ms): errorManager 与 hiAppEvent 对同一崩溃可能先后到达 (47-8 重复上报),
 *  窗口内同记录合并; 真实崩溃进程死亡后重启不受影响 (lastRecordTs 随进程清空) */
const DEDUP_MS: number = 5000;
/** message 摘要截断长度 (LastCrashedPanel 展示行) */
const MSG_MAX: number = 500;
/** detail 详情截断长度 (堆栈全文) */
const DETAIL_MAX: number = 4000;

/** 上次崩溃记录 (LastCrashedPanel 展示载荷) */
export interface LastCrashInfo {
  /** 崩溃发生时间戳 (epoch ms) */
  ts: number;
  /** 崩溃类型: js_error | app_crash | app_freeze | app_hicoillie | app_killed | unknown */
  type: string;
  /** 摘要 (消息首行, 截断 500 字符) */
  message: string;
  /** 详情 (堆栈/事件参数, 截断 4000 字符) */
  detail: string;
}

/**
 * 崩溃采集 + 恢复单例 (FIX-47b)。EntryAbility.onCreate 调 enable 一次 (幂等),
 * 失败静默降级 (采集不可用不影响启动); 设置页经 getLastCrash/clearLastCrash 交互。
 */
export class CrashRecorder {
  private static instance: CrashRecorder | null = null;

  static getInstance(): CrashRecorder {
    if (!CrashRecorder.instance) {
      CrashRecorder.instance = new CrashRecorder();
    }
    return CrashRecorder.instance;
  }

  private store: preferences.Preferences | null = null;
  private enabled: boolean = false;
  /** errorManager 'error' 观察者 id (保留字段, 防重复注册; 进程生命周期内不注销 —
   *  崩溃重启后新进程重新注册, 同进程重建 Ability 由 enabled 幂等拦截) */
  private errorObserverId: number = -1;
  private lastRecordTs: number = 0;

  private constructor() {
  }

  /** 使能崩溃采集 (appRecovery + errorManager + hiAppEvent watcher + 存储初始化)。
   *  须在 onCreate 早期调用 (早于业务初始化, 覆盖最大崩溃窗口); 幂等 */
  async enable(context: common.UIAbilityContext): Promise<void> {
    if (this.enabled) return;
    this.enabled = true;

    // 存储初始化: 崩溃记录独立 store, 不侵入 AppConfig (失败仅失去持久化, 采集仍可用)
    try {
      this.store = await preferences.getPreferences(context, 'tgoh_crash');
    } catch (e) {
      L.warn('崩溃记录存储初始化失败, 本次会话不持久化: %{public}s', JSON.stringify(e));
    }

    // 1. appRecovery: API 级崩溃重启 (JS 异常/卡死; native 崩溃按设备 API 等级兜底)
    try {
      appRecovery.enableAppRecovery(appRecovery.RestartFlag.ALWAYS_RESTART,
        appRecovery.SaveOccasionFlag.SAVE_WHEN_ERROR, appRecovery.SaveModeFlag.SAVE_WITH_FILE);
      L.info('appRecovery 已使能 (ALWAYS_RESTART / SAVE_WHEN_ERROR / SAVE_WITH_FILE)');
    } catch (e) {
      L.warn('appRecovery 使能失败: %{public}s', JSON.stringify(e));
    }

    // 2. errorManager: 进程内未捕获 JS 异常即时记录 (崩溃前落盘, 最可靠路径);
    //    onUnhandledException 未捕获异常 + onException Promise 拒绝等 (可选回调, API10+)
    try {
      this.errorObserverId = errorManager.on('error', {
        onUnhandledException: (errMsg: string): void => {
          this.record('js_error', errMsg, '');
        },
        onException: (errObject: Error): void => {
          this.record('js_error', errObject.message, errObject.stack ?? '');
        },
      });
    } catch (e) {
      L.warn('errorManager 注册失败: %{public}s', JSON.stringify(e));
      // P3 (14-service-misc.md:132): 回退 enabled — 注册失败后允许后续再次 enable() 重试
      // (已注册步骤幂等: appRecovery 重复使能无害, watcher 同名注册失败/覆盖由各自 try 兜底)
      this.enabled = false;
    }

    // 3. hiAppEvent watcher: 系统侧崩溃/卡死事件兜底采集 (APP 域, 无需权限)
    try {
      hiAppEvent.addWatcher({
        name: 'tgoh_crash_watcher',
        appEventFilters: [
          {
            domain: 'APP',
            eventTypes: [hiAppEvent.EventType.FAULT],
          },
        ],
        onReceive: (_domain: string, groups: Array<hiAppEvent.AppEventGroup>): void => {
          this.onEventGroups(groups);
        },
      });
      L.info('hiAppEvent 崩溃 watcher 已注册 (APP 域 FAULT)');
    } catch (e) {
      L.warn('hiAppEvent watcher 注册失败: %{public}s', JSON.stringify(e));
    }
  }

  /** 上次崩溃记录 (无记录或存储未就绪返回 undefined) */
  getLastCrash(): LastCrashInfo | undefined {
    if (this.store === null) return undefined;
    try {
      const raw = this.store.getSync('last_crash', '') as string;
      if (raw.length === 0) return undefined;
      const o = JSON.parse(raw) as LastCrashInfo;
      if (typeof o !== 'object' || o === null || typeof o.ts !== 'number') return undefined;
      return o;
    } catch (e) {
      // 记录损坏视为无记录 (异常解析不向上抛)
      return undefined;
    }
  }

  /** 清空上次崩溃记录 (LastCrashedPanel「清除」/设置行隐藏) */
  clearLastCrash(): void {
    if (this.store === null) return;
    try {
      this.store.deleteSync('last_crash');
      this.store.flush().catch(() => {});
    } catch (e) {
      L.warn('崩溃记录清除失败: %{public}s', JSON.stringify(e));
    }
  }

  /** watcher 事件组 → 记录 (APP_CRASH 等系统事件, 参数含 bundle/exception/hilog) */
  private onEventGroups(groups: Array<hiAppEvent.AppEventGroup>): void {
    for (const g of groups) {
      const type = this.eventTypeOf(g.name);
      for (const ev of g.appEventInfos) {
        let message = '';
        let detail = '';
        try {
          const params = ev.params as Record<string, Object>;
          // 崩溃事件 params['exception'] 为 {name, message, stack?} 结构 (JS 异常现场),
          // 取 message 作摘要; 无该字段时退化为整参 JSON 落 detail
          const exc = params['exception'];
          if (typeof exc === 'object' && exc !== null) {
            const ex = exc as Record<string, Object>;
            message = String(ex['message'] ?? '');
          }
          if (message.length === 0) {
            message = String(params['msg'] ?? '');
          }
          detail = JSON.stringify(params);
        } catch (e) {
          // 参数解析异常: 仍以事件名记录 (采集不因单事件失败中断)
          detail = '';
        }
        this.record(type, message.length > 0 ? message : g.name, detail);
      }
    }
  }

  /** hiAppEvent 事件名 → 记录类型 */
  private eventTypeOf(name: string): string {
    if (name === hiAppEvent.event.APP_CRASH) return 'app_crash';
    if (name === hiAppEvent.event.APP_FREEZE) return 'app_freeze';
    if (name === hiAppEvent.event.APP_HICOLLIE) return 'app_hicoillie';
    if (name === hiAppEvent.event.APP_KILLED) return 'app_killed';
    return 'unknown';
  }

  /** 记录 + 持久化 (去重: 同一崩溃 errorManager/watcher 双路径 5s 内合并) */
  private record(type: string, message: string, detail: string): void {
    const now = Date.now();
    if (now - this.lastRecordTs < DEDUP_MS) return;
    this.lastRecordTs = now;
    const info: LastCrashInfo = {
      ts: now,
      type: type,
      message: message.slice(0, MSG_MAX),
      detail: detail.slice(0, DETAIL_MAX),
    };
    this.persist(info);
    L.warn('崩溃已记录: type=%{public}s, msg=%{public}s', type, info.message);
  }

  private persist(info: LastCrashInfo): void {
    if (this.store === null) return;
    try {
      this.store.putSync('last_crash', JSON.stringify(info));
      // 崩溃记录须立即落盘 (flush 异步, 失败静默 — 下次写入覆盖, 无并发风险)
      this.store.flush().catch(() => {});
    } catch (e) {
      L.warn('崩溃记录持久化失败: %{public}s', JSON.stringify(e));
    }
  }
}

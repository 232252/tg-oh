/**
 * AppRuntime — 应用运行时 (文档 §3 目录树 ets/app/AppRuntime.ets)
 *
 * 职责:
 * - 持有 UIAbilityContext (供 WantHost/FileUriHost 等平台层使用, 文档 §3.19)
 * - 提供生命周期钩子注册 (onForeground/onBackground/onCreate/onDestroy)
 *
 * 现有 AppContext 已持有 UIAbilityContext (EntryAbility.onCreate 注入);
 * AppRuntime 在其上增加生命周期钩子, 作为应用运行时的统一入口。
 *
 * 禁令 (文档 §3.19): 平台层 (WantHost/FileUriHost) 必须从 AppRuntime 取 context,
 * 禁止从自定义组件瞎拿 context。
 */
import { common } from '@kit.AbilityKit';
import { AppContext } from '../service/AppContext';
import { Logger } from '../system/Logger';

const L: Logger = Logger.module('AppRuntime');

/** 生命周期事件类型 */
export type RuntimeLifecycle = 'create' | 'foreground' | 'background' | 'destroy';

/** 生命周期监听器 */
export type LifecycleListener = (phase: RuntimeLifecycle) => void;

/**
 * 应用运行时单例。持有 context + 生命周期钩子。
 */
export class AppRuntime {
  private static inst: AppRuntime | null = null;
  private listeners: Set<LifecycleListener> = new Set<LifecycleListener>();
  private currentPhase: RuntimeLifecycle = 'create';

  private constructor() {}

  static get(): AppRuntime {
    if (AppRuntime.inst === null) {
      AppRuntime.inst = new AppRuntime();
    }
    return AppRuntime.inst;
  }

  /**
   * 初始化: 注入 UIAbilityContext (EntryAbility.onCreate 首行调用)。
   * 委托 AppContext 持有 context, 本类只管生命周期。
   */
  init(context: common.UIAbilityContext): void {
    AppContext.init(context);
    this.notifyPhase('create');
    L.info('AppRuntime init phase=create');
  }

  /** 获取 UIAbilityContext (供 WantHost/FileUriHost 等平台层使用) */
  getContext(): common.UIAbilityContext {
    return AppContext.get();
  }

  /** 当前生命周期阶段 */
  getPhase(): RuntimeLifecycle {
    return this.currentPhase;
  }

  /** 前台 (onForeground) */
  onForeground(): void {
    this.currentPhase = 'foreground';
    this.notifyPhase('foreground');
    L.info('AppRuntime phase=foreground');
  }

  /** 后台 (onBackground) */
  onBackground(): void {
    this.currentPhase = 'background';
    this.notifyPhase('background');
    L.info('AppRuntime phase=background');
  }

  /** 销毁 (onDestroy) */
  onDestroy(): void {
    this.currentPhase = 'destroy';
    this.notifyPhase('destroy');
    L.info('AppRuntime phase=destroy');
  }

  /** 注册生命周期监听器。返回取消函数。 */
  observeLifecycle(listener: LifecycleListener): () => void {
    this.listeners.add(listener);
    return (): void => {
      this.listeners.delete(listener);
    };
  }

  private notifyPhase(phase: RuntimeLifecycle): void {
    this.listeners.forEach((cb: LifecycleListener) => {
      try {
        cb(phase);
      } catch (e) {
        L.warn('lifecycle listener 异常 phase=%{public}s: %{public}s', phase, String(e));
      }
    });
  }
}

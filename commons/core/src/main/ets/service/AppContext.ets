// R33 FIX-W1: 全局 getContext() (API 12+ 弃用, WARN 31 处) 的进程级替代 — UIAbilityContext 持有者。
// 设计: 由 EntryAbility.onCreate 首行注入 (早于任何 Logger/资源访问点);
// 未注入即调用抛错 — 与原 getContext() 在无上下文场景 (扩展进程等) 的异常行为一致,
// 各调用点既有 try/catch 兜底原样生效 (Logger 冷却重试 / rs 回退 fallback / 静默降级), 行为零变化。
// 扩展进程 (服务卡片等) 不 import core (模块零依赖约定), 天然不可达本持有者。
// API 批注: getContext() deprecated since API 12 (js-apis-app-ability-abilityConstant 系);
// 官方建议组件内 this.getUIContext().getHostContext() / 非组件注入 Context (本方案即后者)。
import { common } from '@kit.AbilityKit'; // UIAbilityContext: 应用级上下文持有者 (getContext() API12+ 弃用的进程级替代, 见头部注记)

/** 应用级 UIAbilityContext 持有者 (进程内单例, 无状态; 用法: AppContext.get().filesDir 等) */
export class AppContext {
  private static ctx: common.UIAbilityContext | null = null;

  /** EntryAbility.onCreate 首行注入 (任何 getContext 使用点之前; 幂等, 重复调用直接覆盖) */
  static init(context: common.UIAbilityContext): void {
    AppContext.ctx = context;
  }

  /** 返回注入的 UIAbilityContext; 未注入抛错 (调用方按原 getContext 异常路径处理) */
  static get(): common.UIAbilityContext {
    if (AppContext.ctx === null) {
      throw new Error('AppContext not initialized (EntryAbility.onCreate)');
    }
    return AppContext.ctx;
  }
}

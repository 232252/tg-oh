// FIX-42a-4c: core/uicomponents 域文案资源解析助手 (与 features 域 rs() 同款语义)
// key 取自 entry base/en_US 资源 (模块自持副本见各模块 resources/base/element/string.json);
// 资源缺失或非 UI 上下文时回退中文字面量, 保证 key 未入库不崩。
import { AppContext } from './AppContext';

export function rs(key: string, fallback: string, ...args: Array<string | number>): string {
  try {
    // R33 FIX-W1: getContext() → AppContext (EntryAbility 注入; 未注入抛错, 由 catch 回退 fallback)
    // resourceManager.getStringByNameSync: 官方语义 = 按资源 key 同步取本地化字符串 (支持 %s/%d 占位参数),
    // 上下文须已绑定 UIAbilityContext; 资源缺失抛错 — 由下方 catch 回退 fallback 字面量
    return AppContext.get().resourceManager.getStringByNameSync(key, ...args);
  } catch (e) {
    // 资源缺失/上下文不可用 → 回退 fallback 字面量
  }
  return fallback;
}

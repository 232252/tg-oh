/**
 * Premium 限制数值对比弹窗 (R49 F45, R48-a33 33-1 落地: getPremiumLimit 消费方)。
 * PC SimpleLimitBox 语义: 功能点超限时 getPremiumLimit(limitType) 拉 default/premium 两档
 * → 与当前订阅档位限值对比 → 「已达上限（N 个）」提示 + 数值对比 + 「升级 Premium」引导;
 * 升级 = 站内跳 PremiumPanel (TGEvent.OpenSettings {page:'premium'}, MainWindow 常驻消费,
 * 同 tg://change_number 深链 TGLinkRouter:343-346 模式) — 33-1 支付红线: 严禁直发
 * sendPaymentForm (误用已保存凭证真实扣款), 仅做站内跳转, 订阅状态由服务端 updateUser
 * (is_premium) 驱动刷新。
 * 消费点 (R49 F45): DialogActions 置顶超限 / StickerPanel 收藏超限。
 */
import { promptAction, UIContext } from '@kit.ArkUI';
import { TDLibService, NotificationCenter, TGEvent } from '@tgoh/core';

/** 资源文案 (host resourceManager 合并查表, 缺失回退中文; 同 PCConfirmDialog cancelLabel 模式;
 *  %1$d/%1$s 占位由资源系统替换) */
function res(ui: UIContext, key: string, fallback: string, ...args: Array<string | number>): string {
  try {
    const host = ui.getHostContext();
    if (host) {
      // getStringByNameSync: 官方语义 — 资源管理器同步取串 (主线程可用), key 缺失/占位不符
      // 抛异常 → 下方 catch 回退字面量; 与 PCConfirmDialog cancelLabel / core ResText.rs 同款 (kit-arkui.md §4.3)
      return host.resourceManager.getStringByNameSync(key, ...args);
    }
  } catch (e) {
    // 资源缺失/占位不符: 回退中文字面量
  }
  return fallback;
}

/**
 * Premium 限制超限检测 + 数值对比弹窗。返回 true = 已达上限并已提示 (调用方应中止操作);
 * false = 未超限 (调用方正常执行)。
 * - 对比基准 = 当前订阅档位限值 (非 premium → default_value, premium → premium_value;
 *   本版 getPremiumLimit 无 current 值, 33c 语义即两档对比);
 * - currentCount < 当前限值 → false 放行; 超限 → 弹窗 (非 premium 且 premium 档更高时
 *   含「升级 Premium」→ 站内跳 PremiumPanel), 返回 true;
 * - getPremiumLimit 失败 (弱网/未登录): atLimitConfirmed=false → 静默放行返回 false
 *   (未知不拦截, 服务端仍会校验); atLimitConfirmed=true → 降级普通 toast「已达上限」
 *   并返回 true (调用方已本地确认超限, 对齐 G07 A5 置顶本地校验语义)。
 * @param limitType  PremiumLimitType 变体名 (td_api.h 22 个, 如 'premiumLimitTypePinnedChatCount'
 *  / 'premiumLimitTypeFavoriteStickerCount')
 * @param featureName 弹窗标题 (调用方已解析)
 * @param currentCount 当前已达值 (调用方统计, 仅用于档位对比)
 * @param note 附加说明 (可选, 显示于已达上限行下方, 如「请先取消其他置顶」)
 * @param atLimitConfirmed 调用方已本地确认超限 (如置顶 getOption 上限): 拉取失败时降级提示并保守拦截
 */
export async function tryShowPremiumLimitDialog(
  ui: UIContext,
  limitType: string,
  featureName: string,
  currentCount: number,
  note?: string,
  atLimitConfirmed?: boolean
): Promise<boolean> {
  let limit: Record<string, Object> | undefined;
  try {
    limit = await TDLibService.getInstance().getPremiumLimit(limitType);
  } catch (e) {
    // 拉取失败: 未知不拦截 (服务端仍校验); 调用方本地已确认超限 → 降级普通提示
    if (atLimitConfirmed === true) {
      // getPromptAction().showToast: 官方语义 — UIContext 上下文内弹窗入口 (组件绑定上下文,
      // 优于模块级 promptAction 全局入口, kit-arkui.md §4.3); 轻提示自动消失, 无回调
      ui.getPromptAction().showToast({ message: res(ui, 'premium_limit_hint', '已达上限') });
      return true;
    }
    return false;
  }
  const defaultValue = Number(limit['default_value'] ?? 0);
  const premiumValue = Number(limit['premium_value'] ?? 0);
  const isPremium: boolean = TDLibService.getInstance().isPremiumUser();
  // 当前档位限值 (本版无 current 值: 非 premium → default, premium → premium)
  const currentLimit: number = isPremium ? premiumValue : defaultValue;
  if (currentLimit <= 0 || currentCount < currentLimit) {
    return false;   // 未超限 (或限值异常为 0): 正常放行
  }
  // 已达上限: 提示 + 数值对比 + 升级引导 (非 premium 且 premium 档更高才展示升级按钮)
  const canUpgrade: boolean = !isPremium && premiumValue > defaultValue;
  let message: string = res(ui, 'premium_limit_reached', '已达上限（%1$d 个）', currentLimit);
  if (note !== undefined && note.length > 0) {
    message += '\n' + note;
  }
  if (canUpgrade) {
    message += '\n\n' + res(ui, 'premium_limit_upgrade_hint', '升级 Telegram Premium 后上限提升至 %1$d 个', premiumValue);
  }
  const buttons: promptAction.Button[] = [
    { text: res(ui, 'cancel', '取消'), color: $r('app.color.pc_text_secondary') },
  ];
  if (canUpgrade) {
    buttons.push({ text: res(ui, 'upgrade_premium', '升级 Premium'), color: $r('app.color.pc_accent') });
  }
  // getPromptAction().showDialog: 官方语义 — UIContext 上下文内弹窗入口 (组件绑定上下文,
  // 优于模块级 promptAction 全局入口, kit-arkui.md §4.3); Promise 化: 点遮罩/返回键关闭
  // 不 resolve 而走 .catch → 按取消处理, 不会悬挂 (同 PCConfirmDialog 口径)
  ui.getPromptAction().showDialog({
    title: featureName,
    message: message,
    buttons: buttons,
  }).then((r: promptAction.ShowDialogSuccessResponse) => {
    // buttons=[取消, 升级 Premium] → index===1 即升级 (仅 canUpgrade 时有第二按钮)
    if (canUpgrade && r.index === 1) {
      // 站内跳 PremiumPanel (复用 PremiumPanel 入口; MainWindow 常驻消费 OpenSettings 事件)
      NotificationCenter.getInstance().postSticky(TGEvent.OpenSettings, { 'page': 'premium' } as Record<string, Object>);
    }
  }).catch(() => {
    // 点遮罩/返回键关闭: 静默
  });
  return true;
}

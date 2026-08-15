/**
 * ============================================================================
 * 主题应用工具 (R52 X22 收敛): 设置面板 (SettingsPanel.applyTheme) 与主菜单
 * 夜间快捷开关 (TGSidebarHeader) 共用 —— 双轨同步一份实现, 消除两处重复
 * (22-theme.md 链路: 驱动点 启动/系统配置/设置面板 + 本工具 = 第四驱动点)。
 * - V1: applicationContext.setColorMode 驱动 $r('app.color.pc_*') 资源系统即时切换
 * - 系统栏: window.setWindowSystemBarProperties 状态栏/导航栏内容色随主题
 * - V2: ThemeManager.applyMode 替换语义色 tokens → 依赖组件细粒度刷新
 * 使用方须在 UI 线程组件上下文 (getUIContext().getHostContext() as UIAbilityContext) 调用。
 * ============================================================================
 */

import { common, ConfigurationConstant } from '@kit.AbilityKit';
import { window } from '@kit.ArkUI';
import { ThemeManager } from './ThemeManager';

/**
 * 应用主题到全局 (mode: 'auto'|'light'|'dark'; dark: 实际生效深色态)。
 * 调用方先写 AppConfig (themeMode/darkMode + save) 持久化, 再调本函数即时生效。
 */
export function applyAppTheme(ctx: common.UIAbilityContext, mode: string, dark: boolean): void {
  // 鸿蒙 API: applicationContext.setColorMode — 应用级色彩模式设置 (全局 UI 资源系统即时切换,
  // 无需重启; 与下方窗口状态栏内容色 + ThemeManager 双轨同步, 官方语义;
  // 参见 harmonyos-docs/zh-cn/application-dev/reference/apis-ability-kit/js-apis-inner-application-applicationContext.md)
  ctx.getApplicationContext().setColorMode(dark
    ? ConfigurationConstant.ColorMode.COLOR_MODE_DARK
    : ConfigurationConstant.ColorMode.COLOR_MODE_LIGHT);
  // 状态栏内容色随主题同步 (沉浸式下深色主题黑字不可见)
  // 鸿蒙 API: window.getLastWindow(ctx) — 取当前窗口 (Promise<Window>, 失败 reject 须 catch);
  // setWindowSystemBarProperties 设置状态栏/导航栏内容色 (深色主题下状态栏图标须白色, 官方语义;
  // 参见 harmonyos-docs/zh-cn/application-dev/reference/apis-arkui/js-apis-window.md — 本地快照未收录,
  // 官方在线路径同上; API 12 起 getLastWindow 标记 deprecated, UIContext.getWindow 未全版本可用前
  // 沿用此路径, 见 docs/pitfalls/kit-arkui.md)
  window.getLastWindow(ctx).then((win: window.Window) => {
    win.setWindowSystemBarProperties({
      statusBarContentColor: dark ? '#FFFFFF' : '#1F1F1F',
      navigationBarContentColor: dark ? '#FFFFFF' : '#1F1F1F',
    }).catch(() => {});
  }).catch(() => {});
  // 同步 V2 设计系统 ThemeManager (浅色模式下 V2 组件渲染浅色 palette)
  ThemeManager.instance.applyMode(mode, dark);
}

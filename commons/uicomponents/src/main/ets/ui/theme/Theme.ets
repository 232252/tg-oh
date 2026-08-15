/**
 * ============================================================================
 * UI v2 设计系统 (UI 重构 U2) —— 统一 re-export 出口
 * - ThemeColors: 语义色 tokens (浅/深两套 palette)                    → ./ThemeColors
 * - ThemeManager: @ObservedV2 全局主题状态 (isDark/colors, 跟随 AppConfig.themeMode) → ./ThemeManager
 * - ThemeMetrics: 静态尺寸 tokens (字号/间距/圆角/阴影/动效时长, 不参与观察) → ./ThemeMetrics
 * - AvatarColors: Telegram 官方头像调色板 (AVATAR_PALETTE) 与确定性取色 → ./AvatarColors
 * 用法: 组件 build 内访问 ThemeManager.instance.colors.xxx 自动建立依赖,
 *       主题切换时 colors 整体替换 → 全局细粒度刷新。
 * 本文件为拆分后保留的 re-export 汇总层, 全部 import 方路径不变。
 * ============================================================================
 */

export { ThemeColors, darkColors, lightColors } from './ThemeColors';
export { ThemeManager } from './ThemeManager';
export { ThemeMetrics } from './ThemeMetrics';
export { applyAppTheme } from './ThemeApplier';
export { AVATAR_PALETTE, avatarColor, avatarColorByName } from './AvatarColors';

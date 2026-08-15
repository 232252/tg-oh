/**
 * ============================================================================
 * UI v2 设计系统: 全局主题管理器 (@ObservedV2 单例)
 * 由 Theme.ets 统一 re-export (import 方路径不变)
 * 依赖: ThemeColors (ThemeManager → ThemeColors, 单向无环)
 * ============================================================================
 */

import { AppConfig, Logger } from '@tgoh/core';
import { ThemeColors, darkColors, lightColors } from './ThemeColors';

const L: Logger = Logger.module('ThemeManager');

/**
 * 全局主题管理器 (@ObservedV2 单例)
 * 字段 @Trace: isDark 变化时 colors 整体替换 → 所有依赖组件自动刷新
 */
@ObservedV2
export class ThemeManager {
  static instance: ThemeManager = new ThemeManager();

  /** 当前实际生效的深色态 (auto 时跟随系统); 默认浅色与 AppConfig darkMode=false/themeMode='light' 对齐 (防呆) */
  @Trace isDark: boolean = false;
  /** 当前 palette (替换触发全局刷新); 默认浅色 palette, 与 isDark 默认值保持一致 */
  @Trace colors: ThemeColors = lightColors();

  /** 应用外观模式 (模式变更时调用; 由 EntryAbility 配置变更 + SettingsPanel 设置切换驱动) */
  applyMode(mode: string, systemDark: boolean): void {
    const dark = mode === 'auto' ? systemDark : mode === 'dark';
    if (dark === this.isDark) return;
    this.isDark = dark;
    // 主题切换过渡动画 (spec 16.2.5: 250ms 全局颜色插值 + 壁纸渐变) 有意省略, 降级为瞬时替换:
    // 1) 本类为纯数据单例, 调用方含 EntryAbility.onCreate/onConfigurationUpdate (非 UI 上下文),
    //    全局 animateTo 在非 UI 上下文调用会抛错 (ArkUI 1500008), 不能无条件包裹;
    // 2) @Trace 自定义类字段 (ThemeColors) 整对象替换非可动画属性, ArkUI 无法对其插值,
    //    animateTo 包裹亦无过渡效果; 3) 真实现需逐颜色 @Trace 字段或渲染层显隐双层交叉淡化,
    //    属跨文件重构 (见 docs/audit/r52/fix/status-064.md)
    this.colors = dark ? darkColors() : lightColors();
    L.info('ThemeManager applyMode=%{public}s dark=%{public}s', mode, dark ? 'true' : 'false');
  }

  /** 跟随系统色模式变化 (EntryAbility onConfigurationUpdate 调用) */
  onSystemColorModeChanged(systemDark: boolean): void {
    const mode = AppConfig.getInstance().themeMode;
    if (mode === 'auto') {
      this.applyMode('auto', systemDark);
    }
  }

  /** 启动初始化 (EntryAbility onCreate 调用) */
  init(systemDark: boolean): void {
    this.applyMode(AppConfig.getInstance().themeMode, systemDark);
  }
}

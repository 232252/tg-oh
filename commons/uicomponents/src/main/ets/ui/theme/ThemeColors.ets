/**
 * ============================================================================
 * UI v2 设计系统: 语义色 tokens (浅/深两套 palette)
 * 由 Theme.ets 统一 re-export (import 方路径不变)
 *
 * 【调色板决策记录】本文件为"Telegram 移动端品牌蓝 + 自定灰阶"自有调色板,
 * 与 V1 资源色值 (7 个模块 color.json 的 pc_* key) 同源一致, 属刻意设计而非对齐 tdesktop。
 * 与 tdesktop 官方主题 (day-blue/night, 已解包核对) 的已知差异, 勿按 tdesktop "修复"回退:
 *   - accent 浅 #2295E8 / 深 #5EB5F7 (tdesktop: day windowBgActive #40A7E3 / night #5288C1)
 *   - textPrimary #111111 (tdesktop #222222); textSecondary #555555 (spec §15 写 #999999)
 *   - bubbleSelf 浅 #E1FFC7 (tdesktop day msgOutBg #DEF1FD); 深 #2B5278 与 tdesktop night 一致 ✓
 *   - online #34C759 / danger #E53935 / divider #E0E2E5 (spec §15 分别写 #4DC920 / #D14E4E / #EAEAEA)
 *   - 深色 background #0E1114 (tdesktop night #17212B); bubbleOther 深 #171A1F (tdesktop #182533)
 *   - scrim 浅 40% 不透明度 (tdesktop layerBg 50%)
 * 【双轨同步约束】同一色值共维护 8 处: 7 个模块 color.json (V1, $r('app.color.pc_*'))
 * + 本文件 (V2 tokens)。改色必须 8 处同步, 否则复现双主题分裂 (历史事故见 EntryAbility 批注)。
 * spec docs/architecture/ui-design-spec.md §15.1/15.2 色值表仍按 tdesktop 撰写与本实现不符,
 * 已确认按本文件为单一事实源, spec 表格更新属跨文件改动, 由"主题源收敛"轮处理。
 * ============================================================================
 */

/** 语义色 tokens (浅色/深色两套实例) */
export class ThemeColors {
  // 主色 (黑白灰强调)
  primary: string = '#1F1F1F';        // 主色 (按钮/链接/选中/未读)
  onPrimary: string = '#FFFFFF';      // 主色上的文字
  primarySoft: string = '#EDEFF2';    // 主色浅底 (选中背景/提示条)
  accent: string = '#2295E8';         // 强调色 (品牌蓝; 浅色值, 与 V1 pc_accent 浅色一致; 深色在 darkColors 覆盖)
  // 背景层级
  background: string = '#FFFFFF';     // 页面背景
  surface: string = '#F0F2F5';        // 面板/侧栏背景
  surfaceHover: string = '#E8EAED';   // 行 hover/按压
  surfaceElevated: string = '#FFFFFF'; // 浮层/弹窗
  surfaceElevatedGlass: string = '#F0FFFFFF'; // 浮层/弹窗毛玻璃半透明底
  // 文本
  textPrimary: string = '#111111';
  textSecondary: string = '#555555';
  textTertiary: string = '#9AA0A6';
  textOnColor: string = '#FFFFFF';
  // 线/分割
  divider: string = '#E0E2E5';
  // 状态色
  danger: string = '#E53935';
  success: string = '#34C759';
  warning: string = '#757575';
  online: string = '#34C759';
  // 气泡
  bubbleSelf: string = '#E1FFC7';     // 自己消息气泡
  bubbleOther: string = '#FFFFFF';    // 他人消息气泡 (深色下反转为深灰)
  bubbleSelfText: string = '#111111';
  bubbleOtherText: string = '#111111';
  bubbleMention: string = '#D5DAE0';  // 提及高亮
  // 角标/未读
  badgeBg: string = '#1F1F1F';
  badgeText: string = '#FFFFFF';
  unreadMark: string = '#1F1F1F';
  /** 未读反应角标底色 (灰阶, 双主题微调) */
  reactionBg: string = '#8A9199';
  // 输入/控件
  inputBg: string = '#F0F2F5';
  iconPrimary: string = '#111111';
  iconSecondary: string = '#555555';
  avatarFallback: string = '#8A9199'; // 头像占位 (首字母底)
  // 遮罩/效果
  scrim: string = '#66000000';        // 弹窗遮罩
  shadow: string = '#1A000000';       // 浮层阴影
  link: string = '#1F1F1F';
  scrollbar: string = '#C8CDD2';
}

/** 深色 palette */
export function darkColors(): ThemeColors {
  const c = new ThemeColors();
  c.primary = '#E9EDF1';
  c.onPrimary = '#111111';
  c.primarySoft = '#2A3038';
  c.accent = '#5EB5F7';               // 深色强调色 (与 V1 pc_accent 深色一致)
  c.background = '#0E1114';
  c.surface = '#171A1F';
  c.surfaceHover = '#1F2329';
  c.surfaceElevated = '#20242A';
  c.surfaceElevatedGlass = '#E820242A';
  c.textPrimary = '#F0F2F5';
  c.textSecondary = '#A9B0B8';
  c.textTertiary = '#6E757D';
  c.divider = '#2A2F36';
  c.danger = '#FF5C5C';
  c.success = '#4CCB4C';
  c.warning = '#C0C6CE';
  c.online = '#4CCB4C';
  c.bubbleSelf = '#2B5278';
  c.bubbleOther = '#171A1F';
  c.bubbleSelfText = '#F0F2F5';
  c.bubbleOtherText = '#F0F2F5';
  c.bubbleMention = '#333A42';
  c.badgeBg = '#E9EDF1';
  c.badgeText = '#111111';
  c.unreadMark = '#E9EDF1';
  c.reactionBg = '#4A5159';
  c.inputBg = '#23272E';
  c.iconPrimary = '#F0F2F5';
  c.iconSecondary = '#A9B0B8';
  c.avatarFallback = '#6B7280';
  c.scrim = '#8C000000';
  c.shadow = '#40000000';
  c.link = '#E9EDF1';
  c.scrollbar = '#3A4048';
  return c;
}

/** 浅色 palette */
export function lightColors(): ThemeColors {
  return new ThemeColors();
}

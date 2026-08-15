/**
 * ============================================================================
 * UI v2 设计系统: 静态尺寸 tokens (字号/间距/圆角/组件尺寸/动画, 不参与观察)
 * 由 Theme.ets 统一 re-export (import 方路径不变)
 * ============================================================================
 */

/** 静态尺寸 tokens (不参与观察) */
export class ThemeMetrics {
  // 字号 (spec §15.3: caption 11 / footnote 12 / subheadline 14 / body 16 / headline 17 /
  // title3 20 / title2 24 / title1 28 / largeTitle 34; 10/13/15 为既有代码在用值, 保留)
  static readonly FONT_10: number = 10;
  static readonly FONT_11: number = 11;
  static readonly FONT_12: number = 12;
  static readonly FONT_13: number = 13;
  static readonly FONT_14: number = 14;
  static readonly FONT_15: number = 15;
  static readonly FONT_16: number = 16;
  static readonly FONT_17: number = 17;
  static readonly FONT_20: number = 20;
  static readonly FONT_24: number = 24;
  static readonly FONT_28: number = 28;
  static readonly FONT_34: number = 34;
  // 间距 (spec §15.4 8vp 网格; space3XL=48 为最小触控目标规格)
  static readonly SPACE_2: number = 2;
  static readonly SPACE_4: number = 4;
  static readonly SPACE_8: number = 8;
  static readonly SPACE_12: number = 12;
  static readonly SPACE_16: number = 16;
  static readonly SPACE_24: number = 24;
  static readonly SPACE_32: number = 32;
  static readonly SPACE_48: number = 48;
  // 圆角 (spec §15.5: radiusXs 4 / radiusS 8 / radiusM 12 / radiusL 16 / radiusXL 20 /
  // radiusFull 9999 — 圆形头像/胶囊按钮用)
  static readonly RADIUS_4: number = 4;
  static readonly RADIUS_S: number = 8;
  static readonly RADIUS_M: number = 12;
  static readonly RADIUS_L: number = 16;
  static readonly RADIUS_XL: number = 20;
  static readonly RADIUS_BUBBLE: number = 18;
  static readonly RADIUS_FULL: number = 9999;
  // 组件尺寸 (spec §15.6: avatarXs 28 / avatarS 36 / avatarM 44 / avatarL 48 / avatarXL 56 /
  // avatar2XL 80 / avatar3XL 120; AVATAR_L=54 为会话列表既有值, 与 spec 48 存在偏差,
  // 改动会影响现有消费方布局, 待回填轮统一评估 — 见 audit r52 22-theme)
  static readonly AVATAR_28: number = 28;
  static readonly AVATAR_S: number = 36;
  static readonly AVATAR_M: number = 44;
  static readonly AVATAR_L: number = 54;
  static readonly AVATAR_56: number = 56;
  static readonly AVATAR_XL: number = 80;
  static readonly AVATAR_120: number = 120;
  static readonly LIST_ROW_HEIGHT: number = 56;
  static readonly PANEL_WIDTH_MAX: number = 420;
  static readonly DIALOGS_LEFT_MIN: number = 240;
  static readonly DIALOGS_LEFT_MAX: number = 420;
  // 动画 (spec §16.1: 13 个动画时长 token; 既有 FAST/NORMAL/SLOW 对齐 animFast/animNormal/animSlow)
  static readonly ANIM_RIPPLE: number = 120;
  static readonly ANIM_FAST: number = 150;
  static readonly ANIM_BADGE: number = 150;
  static readonly ANIM_ONLINE: number = 150;
  static readonly ANIM_ITEM_REVEAL: number = 150;
  static readonly ANIM_OVERLAY: number = 180;
  static readonly ANIM_DATE_FADE: number = 200;
  static readonly ANIM_NORMAL: number = 250;
  static readonly ANIM_MODE_CHANGE: number = 250;
  static readonly ANIM_FILTER_FLY: number = 270;
  static readonly ANIM_SHEET: number = 300;
  static readonly ANIM_SLOW: number = 400;
  static readonly ANIM_DATE_HIDE: number = 1000;
}

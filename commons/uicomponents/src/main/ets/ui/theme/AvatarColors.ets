/**
 * ============================================================================
 * UI v2 设计系统: Telegram 官方头像调色板与确定性取色
 * 由 Theme.ets 统一 re-export (import 方路径不变)
 * ============================================================================
 */

/**
 * Telegram 官方头像调色板 (8 色, 与 tdesktop lib_ui AvatarColors 一致)
 * 深浅主题通用: 头像底色不随主题翻转 (Telegram 同款行为, 白字可读)
 */
export const AVATAR_PALETTE: string[] = [
  '#E17076', // 红
  '#EDA86A', // 橙
  '#A695E7', // 紫
  '#7BC862', // 绿
  '#6EC9CB', // 青
  '#65AADD', // 蓝
  '#EE7AAE', // 粉
  '#F3BF6E', // 金
];

/** 确定性头像底色: 按 id 取色 (Telegram: id % 8; 同 id 恒同色, 列表滚动不闪变) */
export function avatarColor(seed: number): string {
  const s = seed < 0 ? -seed : seed;
  return AVATAR_PALETTE[s % AVATAR_PALETTE.length];
}

/** 字符串哈希版 (无 id 场景, 如账号/搜索结果): 同名字恒同色 */
export function avatarColorByName(name: string): string {
  const t = name.length > 0 ? name : '?';
  let h = 0;
  for (let i = 0; i < t.length; i++) {
    h = (h * 31 + t.charCodeAt(i)) >>> 0;
  }
  return avatarColor(h);
}

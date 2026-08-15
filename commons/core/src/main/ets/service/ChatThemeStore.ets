/**
 * ============================================================================
 * 会话聊天 emoji 主题缓存 + 视觉渐变映射 (R39 FIX-04; updateChatTheme 订阅消费侧)
 * 数据面: 本类自订阅 TDLibService 公开 onUpdate 通道, 过滤 updateChatTheme (tl:10459 载荷:
 *         chat_id + theme:ChatTheme — chatThemeEmoji{name} tl:8400 (name=emoji 名) /
 *         chatThemeGift tl:8403 (无 emoji 名, 与 InfoPanel.loadChatTheme 同语义按默认) /
 *         theme 为 null = 恢复默认主题, tl:13285 同语义);
 *         仅缓存 themeName (emoji 名), 不缓存 themeSettings — 视觉按预设映射表简化映射
 * 消费面: HistoryPanel 背景渐变 (chatBgGradient 按当前会话 chatId 实时查表,
 *         未知/未设置 → null 回落既有默认渐变; 会话维度缓存, 切会话自动回落无残留)
 * R54 F25 (R48 B02 §3.3 建议「不膨胀 routeEvent」): updateChatTheme 特判分支移出
 *         TDLibService.routeEvent, 改由本类构造期自订阅 (仅活跃账号事件达 updateCallbacks,
 *         与旧分支语义一致); TDLibService 不再反向依赖本类 (原 routeEvent 分支删除后
 *         无循环 import — ChatThemeStore → TDLibService 单向)
 * ============================================================================
 */
import { Logger } from '../system/Logger';
import { TDLibService } from '../network/TDLibService'; // R54 F25: 自订阅 updateChatTheme (仅此处消费, 单向依赖无环)

const L: Logger = Logger.module('ChatThemeStore');

/** 单个主题的渐变颜色对 (start/end; 深色模式单独一轨, 与 ThemeManager.isDark 联动) */
export interface ChatThemeGradientColors {
  start: string;
  end: string;
}

/** 表情主题 → 渐变映射表 (≤10 主题, 覆盖 Telegram 常用 emoji 聊天主题; 未收录主题 → 回退默认,
 *  由调用方在 gradientOf 返回 null 时回落既有默认渐变)。浅色/深色各一轨。
 *  颜色为 '#RRGGBB' 字符串, 直接可作 LinearGradient colors 项 (同 intToColorStr 产出形态)。
 *  简化版验收口径 (R52 P3-04 确立): 主题视觉仅按本表预设渐变呈现 — themeSettings (自定义色)
 *  不缓存不还原, 未知/自定义主题一律回落默认渐变, 不做完整还原 (与类头「简化映射」声明一致) */
const EMOJI_THEME_GRADIENTS: Record<string, ChatThemeGradientColors> = {
  // 🌈 彩虹
  '🌈': { start: '#FF5E62', end: '#4FC3F7' },
  // 🏖️ 海滩
  '🏖️': { start: '#4FC3F7', end: '#FFE0B2' },
  // 🌸 樱花
  '🌸': { start: '#FFD1DC', end: '#E8C5F0' },
  // 🍂 秋叶
  '🍂': { start: '#FFB74D', end: '#8D6E63' },
  // 🎄 圣诞
  '🎄': { start: '#81C784', end: '#E57373' },
  // 🎃 万圣节
  '🎃': { start: '#FF9800', end: '#7E57C2' },
  // 💘 爱情
  '💘': { start: '#FF8A80', end: '#E040FB' },
  // 🎉 生日
  '🎉': { start: '#FFD54F', end: '#81D4FA' },
  // 🌊 海浪
  '🌊': { start: '#4DD0E1', end: '#1A237E' },
  // ✨ 星空
  '✨': { start: '#7E57C2', end: '#283593' },
};

/** 深色轨 (浅色轨同序号的暗色变体; 深色模式消息区底色更暗, 主题色仍可辨识) */
const EMOJI_THEME_GRADIENTS_DARK: Record<string, ChatThemeGradientColors> = {
  '🌈': { start: '#7A1F2E', end: '#14375C' },
  '🏖️': { start: '#0F3D5C', end: '#4A3010' },
  '🌸': { start: '#5C1B3A', end: '#3E1B5C' },
  '🍂': { start: '#5C2E00', end: '#2E1B14' },
  '🎄': { start: '#1B4A24', end: '#5C1B1B' },
  '🎃': { start: '#4A2A00', end: '#2E1B5C' },
  '💘': { start: '#5C1030', end: '#3E0F38' },
  '🎉': { start: '#4A3A00', end: '#0E3A4A' },
  '🌊': { start: '#0E3E4A', end: '#0B102E' },
  '✨': { start: '#1B0F3E', end: '#080D24' },
};

/**
 * 会话主题缓存 (单例; 监听器模式 — 消费方经 onChange 订阅自行触发重渲染,
 * 同 TDLibService.emojiThemeListeners 先例; 无需 @ObservedV2: HistoryPanel 经 @State tick 重渲染)
 */
export class ChatThemeStore {
  static instance: ChatThemeStore = new ChatThemeStore();

  /** 构造期自订阅 updateChatTheme (R54 F25): 走公开 onUpdate 通道, 仅活跃账号事件到达 —
   *  与旧 TDLibService.routeEvent 分支语义一致。构造即挂载: 本类经 @tgoh/core 在应用启动期
   *  加载 (static instance 立即实例化), 先于任何 TDLib 事件; 订阅持久 (updateCallbacks 集合
   *  不受 destroy/温重启清空 — 同 Notifier 既有依赖纪律), 重复构造仅单例一次。 */
  private constructor() {
    TDLibService.getInstance().onUpdate((update: Record<string, Object>) => {
      if (update['@type'] !== 'updateChatTheme') return;
      this.applyChatTheme(update);
    });
  }

  /** 会话主题缓存 (chatId → emoji 主题名; 无条目 = 默认主题/未设置) */
  private themes: Map<number, string> = new Map<number, string>();
  /** 主题变更监听 (更新后广播 chatId; 卸载须配对 removeChangeListener 防泄漏) */
  private listeners: Set<(chatId: number) => void> = new Set<(chatId: number) => void>();

  /** 应用 updateChatTheme 载荷并通知监听 (自订阅过滤器分发; 载荷形态:
   *  chat_id:int53 + theme:ChatTheme, tl:10459; theme=null 恢复默认) */
  private applyChatTheme(event: Record<string, Object>): void {
    const chatId: number = Number(event['chat_id'] ?? 0);
    if (chatId === 0) return;
    // chatThemeEmoji(tl:8400) 取 name; chatThemeGift(tl:8403) 无 emoji 名按默认 (同 InfoPanel.loadChatTheme);
    // theme 为 null/缺省 = 恢复默认 (tl:13285 "pass null to return the default theme")
    const theme: Record<string, Object> | null | undefined = event['theme'] as Record<string, Object> | null | undefined;
    let themeName: string = '';
    if (theme !== null && theme !== undefined) {
      const tType = theme['@type'] as string;
      if (tType === 'chatThemeEmoji') {
        themeName = String(theme['name'] ?? '');
      }
    }
    const prev: string = this.themes.get(chatId) ?? '';
    if (prev === themeName) return;
    if (themeName.length === 0) {
      this.themes.delete(chatId);
    } else {
      this.themes.set(chatId, themeName);
    }
    L.info('ChatThemeStore applyChatTheme chatId=%{public}d theme=%{public}s', chatId, themeName.length > 0 ? themeName : '(default)');
    this.listeners.forEach((cb) => {
      try { cb(chatId); } catch (e) { /* 忽略单个监听者异常 */ }
    });
  }

  /** 会话当前主题 emoji 名 (空串 = 默认主题/未设置) */
  getThemeName(chatId: number): string {
    return this.themes.get(chatId) ?? '';
  }

  /** 会话主题渐变颜色对 (未设置/未知主题 → null, 调用方回落默认渐变; isDark 决定深色轨) */
  gradientOf(chatId: number, isDark: boolean): ChatThemeGradientColors | null {
    const name: string = this.themes.get(chatId) ?? '';
    if (name.length === 0) return null;
    const table: Record<string, ChatThemeGradientColors> = isDark ? EMOJI_THEME_GRADIENTS_DARK : EMOJI_THEME_GRADIENTS;
    const g: ChatThemeGradientColors | undefined = table[name];
    return g !== undefined ? g : null;
  }

  /** 订阅主题变更 (updateChatTheme 到达时以 chatId 通知; 回调内勿做重活) */
  onChange(cb: (chatId: number) => void): void {
    this.listeners.add(cb);
  }

  removeChangeListener(cb: (chatId: number) => void): void {
    this.listeners.delete(cb);
  }
}

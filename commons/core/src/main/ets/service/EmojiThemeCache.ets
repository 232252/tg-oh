import { TDLibService } from '../network/TDLibService';
import { Logger } from '../system/Logger';

const L: Logger = Logger.module('EmojiThemeCache');

/**
 * 聊天 emoji 主题名缓存 (FIX-K7; updateEmojiChatThemes tl:10829)。
 *
 * 职责: 缓存 updateEmojiChatThemes 事件推送的 emoji 主题名列表, 供 UI
 * (InfoPanel 表情主题选择面板) 订阅; TDLib 无主动拉取 RPC — 事件在客户端
 * start_up(DB 缓存)与首次 reload_chat_themes(服务端拉取)后推送
 * (td ThemeManager.cpp:388-403/:531), 网络重连不重发 (非 start_up)。
 *
 * V168 下沉 (TDLib 分层: 网络门面不应承担 UI 主题缓存业务状态):
 *   原 TDLibService.emojiChatThemeNames/emojiThemeListeners/emojiThemeSubscribed 字段
 *   及 getEmojiChatThemes/onEmojiChatThemesChange/removeEmojiChatThemesChangeListener/
 *   ensureEmojiThemeSubscribed/applyEmojiChatThemes 方法迁入本类;
 *   TDLibService 保留同名薄转发维持外部调用方 (InfoPanel) API 兼容。
 *   订阅经 TDLibService.getInstance().onUpdate 公开通道 (R54 F25: 不膨胀 routeEvent,
 *   与 updateDiceEmojis/updateStakeDiceState/updateUser 先例一致)。
 */
export class EmojiThemeCache {
  private static instance: EmojiThemeCache;

  /** emoji 聊天主题名缓存 (updateEmojiChatThemes 事件填充; TDLib 无主动拉取 RPC — 事件在客户端
   *  start_up(DB 缓存)与首次 reload_chat_themes(服务端拉取)后推送, 见 td ThemeManager.cpp:388-403/:531;
   *  空=事件未到 (离线/未登录), 内部过滤器在事件到达时持续刷新 (R54 F25: 原 routeEvent 分支改自订阅)) */
  private emojiChatThemeNames: string[] = [];
  /** 列表变更监听 (InfoPanel 表情主题选择面板订阅; 卸载须配对 remove 防泄漏) */
  private emojiThemeListeners: Set<(list: string[]) => void> = new Set();
  /** updateEmojiChatThemes 事件订阅已挂标记 (只挂一次; 走公开 onUpdate 通道, 不改 routeEvent —
   *  同 updateDiceEmojis/updateStakeDiceState / updateUser 内部过滤器先例;
   *  R54 F25: 挂载点由「首用」改为 init() — 本事件无主动拉取 RPC, 懒订阅会漏首推) */
  private emojiThemeSubscribed: boolean = false;

  static getInstance(): EmojiThemeCache {
    if (!EmojiThemeCache.instance) {
      EmojiThemeCache.instance = new EmojiThemeCache();
    }
    return EmojiThemeCache.instance;
  }

  /** 当前 emoji 聊天主题名列表 (同步返回缓存; 空=尚未收到 updateEmojiChatThemes) */
  getEmojiChatThemes(): string[] {
    return this.emojiChatThemeNames.slice();
  }

  /** 订阅 emoji 聊天主题列表变化 (updateEmojiChatThemes 事件到达时通知; 回调内勿做重活) */
  onEmojiChatThemesChange(cb: (list: string[]) => void): void {
    this.emojiThemeListeners.add(cb);
  }

  removeEmojiChatThemesChangeListener(cb: (list: string[]) => void): void {
    this.emojiThemeListeners.delete(cb);
  }

  /** 挂载 updateEmojiChatThemes 内部过滤器 (R54 F25, R48 B02 §3.3 建议「不膨胀 routeEvent」:
   *  特判分支移出 routeEvent, 改走公开 onUpdate 通道 — 仅活跃账号事件达 updateCallbacks,
   *  与旧分支语义一致)。TDLibService.init() 调用, 只挂一次; 不在首用时挂载的原因见
   *  emojiThemeSubscribed 注释 */
  ensureSubscribed(): void {
    if (this.emojiThemeSubscribed) return;
    this.emojiThemeSubscribed = true;
    TDLibService.getInstance().onUpdate((update: Record<string, Object>) => {
      if (update['@type'] !== 'updateEmojiChatThemes') return;
      this.applyEmojiChatThemes(update);
    });
  }

  /** 应用 updateEmojiChatThemes 载荷并通知监听 (内部过滤器分发; 载荷形态:
   *  chat_themes: vector<emojiChatTheme>{name, light_settings, dark_settings}, tl:8383/10829) */
  private applyEmojiChatThemes(event: Record<string, Object>): void {
    const themes = event['chat_themes'] as Record<string, Object>[] | undefined;
    const names: string[] = [];
    if (Array.isArray(themes)) {
      for (const t of themes) {
        const name = t['name'] as string | undefined;
        if (typeof name === 'string' && name.length > 0) names.push(name);
      }
    }
    this.emojiChatThemeNames = names;
    this.emojiThemeListeners.forEach((cb) => {
      try { cb(names); } catch (e) { /* 忽略单个监听者异常 */ }
    });
  }
}

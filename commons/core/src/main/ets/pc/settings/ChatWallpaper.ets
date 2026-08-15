// 从 WallpaperPanel.ets 拆出下沉 (三层架构 B3 收尾):
// 会话级壁纸 key 与 ChatBgChanged 事件载荷, 被 history 域 (HistoryPanel) 与 settings 域共用,
// 下沉 commons/core 消除 history→settings 跨 feature 依赖。

/** 会话级自定义壁纸偏好 key (chatId → 背景索引/路径; AppConfig 通用偏好)。 */
export function chatWallpaperKey(chatId: number): string {
  return 'chatWallpaper_' + chatId;
}

/** 会话级自定义壁纸暗色减光偏好 key (chatId → 0-100 整数)。
 *  与 chatWallpaperKey 同维度持久化 (AppConfig 通用偏好); TDLib setChatBackground dark_theme_dimming 透传 (第 5 参, TDLibService.ets:795-808) */
export function chatWallpaperDimKey(chatId: number): string {
  return 'chatWallpaperDim_' + chatId;
}

/** ChatBgChanged 事件载荷 (会话级自定义壁纸): chatId 标识对应会话, 与旧数值索引载荷区分 */
export interface ChatBgChangedPayload {
  chatId: number;
}

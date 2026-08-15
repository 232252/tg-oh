// R64-2a: 自 pc/history/MessageRowService.ets 迁入 (纯移动)
/**
 * MessageRow 服务消息解析与文案 (拆分自 pc/history/MessageRow.ets)。
 * 职责: pin 服务消息被钉摘要 / 服务消息成员名 的异步解析 (含模块级缓存与在途去重,
 * 模式同 MessageRowResolver), 以及服务消息文案 serviceText 构造。
 * 解析结果经回调写回 MessageRow 的 @State (pinSummary/resolvedServiceNames),
 * seq 守卫 (isCurrent 回调) 由调用方注入, 防复用换消息后旧回调串台。
 */
import { TGMessage, MessageType } from '@tgoh/core';
import { ChatFacade } from '@tgoh/core';
import { AppConfig } from '@tgoh/core';
import { History } from '@tgoh/core';
import { tdMessageToTGMessage, mediaTypeLabel, resolveServiceText } from '@tgoh/core';
import { TDLibService } from '@tgoh/core';
import { rs } from '@tgoh/core';

/** pin 服务消息: 被钉消息摘要缓存 (key=账号前缀+dialogId+pinnedMessageId → 预览文本; 命中免重复请求) */
const PIN_SUMMARY_CACHE: Map<string, string> = new Map();
/** pin 服务消息: 摘要请求在途去重 (同 key 请求进行中不再重复发起, 防滚动窗口刷爆请求队列) */
const PIN_SUMMARY_IN_FLIGHT: Set<string> = new Set();
/** pin 摘要缓存上限 (满淘汰最旧, 淘汰模式同 MessageRowResolver 名称缓存) */
const PIN_SUMMARY_CACHE_MAX: number = 200;

/** 服务消息成员名缓存 (key=账号前缀+userId → 姓名; 上限 200, 满淘汰最旧; 失败不写缓存允许重试; 模式同 MessageRowResolver) */
const SERVICE_ACTOR_NAME_CACHE: Map<string, string> = new Map();
const SERVICE_ACTOR_CACHE_MAX = 200;

/** 账号维度缓存键: 前缀当前账号 user id (多账号切换后 user id 含义随账号变化, 防串号; 同 MessageRowResolver.accountKey) */
function serviceActorCacheKey(userId: number): string {
  return String(AppConfig.getInstance().currentUserId) + '|' + String(userId);
}

/** 写服务消息成员名缓存 (满上限淘汰最旧; 失败/空名不写, 允许下次重试) */
function cacheServiceActorName(userId: number, name: string): void {
  if (userId <= 0 || name.length === 0) return;
  if (SERVICE_ACTOR_NAME_CACHE.size >= SERVICE_ACTOR_CACHE_MAX) {
    const firstKey = SERVICE_ACTOR_NAME_CACHE.keys().next();
    if (!firstKey.done) {
      SERVICE_ACTOR_NAME_CACHE.delete(firstKey.value);
    }
  }
  SERVICE_ACTOR_NAME_CACHE.set(serviceActorCacheKey(userId), name);
}

/** 服务消息成员名解析 (M23: chat_add_members/chat_delete_member 的 serviceActors 成员 id → getUser 姓名)。
 *  缓存命中同步回填, 未命中异步拉取; 全部落定后按 serviceActors 原顺序拼接经 onNames 回传,
 *  失败/空名缺席; seq 守卫 (isCurrent) 防复用串台 — 模式同 MessageRowResolver.resolveViaBot */
export function resolveServiceActors(msg: TGMessage, seq: number, isCurrent: (s: number) => boolean,
  onNames: (names: string) => void): void {
  const actors = msg.serviceActors;
  if (actors.length === 0) return;
  const nameMap: Map<number, string> = new Map();
  let pending = 0;
  for (const uid of actors) {
    if (uid <= 0) continue;
    const cached = SERVICE_ACTOR_NAME_CACHE.get(serviceActorCacheKey(uid));
    if (cached !== undefined) {
      nameMap.set(uid, cached);
      continue;
    }
    pending++;
    ChatFacade.get().getUser(uid).then((u: Record<string, Object>): void => {
      if (!isCurrent(seq)) return;
      const first = ((u['first_name'] as string) ?? '');
      const last = ((u['last_name'] as string) ?? '');
      const name = (first + ' ' + last).trim();
      if (name.length > 0) {
        cacheServiceActorName(uid, name);
        nameMap.set(uid, name);
      }
      pending--;
      if (pending === 0) onNames(applyServiceActorNames(actors, nameMap));
    }).catch((): void => {
      // 解析失败不缓存 (允许下次重试), 该成员名缺席 (serviceText 回落通用文案)
      if (!isCurrent(seq)) return;
      pending--;
      if (pending === 0) onNames(applyServiceActorNames(actors, nameMap));
    });
  }
  if (pending === 0) onNames(applyServiceActorNames(actors, nameMap));
}

/** 按 serviceActors 原顺序拼接已解析成员名返回 ('、' 连接); 无名成员缺席 (空串 → serviceText 走通用文案) */
function applyServiceActorNames(actors: number[], nameMap: Map<number, string>): string {
  const names: string[] = [];
  for (const uid of actors) {
    const n = nameMap.get(uid);
    if (n !== undefined && n.length > 0) names.push(n);
  }
  return names.join('、');
}

/** pin 摘要缓存键 (账号前缀+dialogId+pinnedMessageId; 账号前缀防多账号同会话串缓存) */
function pinSummaryKey(chatId: number, targetId: number): string {
  return String(AppConfig.getInstance().currentUserId) + '|' + String(chatId) + '|' + String(targetId);
}

/** pin 服务消息被钉消息摘要解析 (M24): 异步取被钉消息前几句文本显示在服务文案中。
 *  顺序: 模块级缓存命中 → History 本地消息窗口命中 → getMessage 补拉 (History 引用源同款链路);
 *  缓存 + 在途去重防滚动窗口重复请求; seq 守卫 (isCurrent) 防复用串台 — 模式同 MessageRowResolver.resolveViaBot */
export function resolvePinSummary(msg: TGMessage, seq: number, isCurrent: (s: number) => boolean,
  onSummary: (text: string) => void): void {
  if (msg.serviceAction !== 'pin_message') return;
  const targetId: number = msg.pinnedMessageId ?? 0;
  if (targetId <= 0) return;
  const chatId: number = msg.dialogId;
  if (chatId === 0) return;
  const key: string = pinSummaryKey(chatId, targetId);
  const cached: string | undefined = PIN_SUMMARY_CACHE.get(key);
  if (cached !== undefined) {
    onSummary(cached);
    return;
  }
  // History 本地消息窗口命中 → 直接摘要 (免请求; pin 消息与被钉消息同会话)
  const local = History.getInstance().getMessages();
  for (const m of local) {
    if (m.id === targetId && m.dialogId === chatId) {
      writePinSummary(key, m, seq, isCurrent, onSummary);
      return;
    }
  }
  // 在途去重: 同 key 请求进行中直接跳过 (滚动窗口反复出现同一 pin 消息不重复请求)
  if (PIN_SUMMARY_IN_FLIGHT.has(key)) return;
  PIN_SUMMARY_IN_FLIGHT.add(key);
  TDLibService.getInstance().getMessage(chatId, targetId).then((raw: Record<string, Object>): void => {
    PIN_SUMMARY_IN_FLIGHT.delete(key);
    const src: TGMessage = tdMessageToTGMessage(raw, chatId);
    writePinSummary(key, src, seq, isCurrent, onSummary);
  }).catch((): void => {
    // 补拉失败不缓存 (允许下次重试), 服务文案保留 mapper 基础文本兜底
    PIN_SUMMARY_IN_FLIGHT.delete(key);
  });
}

/** pin 摘要写缓存 + 回调 (缓存无条件写供后续行复用; 仅 isCurrent(seq) 通过的回调可回传) */
function writePinSummary(key: string, m: TGMessage, seq: number, isCurrent: (s: number) => boolean,
  onSummary: (text: string) => void): void {
  const preview: string = pinPreviewOf(m);
  if (preview.length > 0) {
    if (PIN_SUMMARY_CACHE.size >= PIN_SUMMARY_CACHE_MAX) {
      const firstKey = PIN_SUMMARY_CACHE.keys().next();
      if (!firstKey.done) {
        PIN_SUMMARY_CACHE.delete(firstKey.value);
      }
    }
    PIN_SUMMARY_CACHE.set(key, preview);
  }
  if (isCurrent(seq)) {
    onSummary(preview);
  }
}

/** 被钉消息摘要文本: 正文/媒体 caption 取前两句 (≤60 字符), 无文本媒体按类型标签 (与 History.previewOf 同款约定) */
function pinPreviewOf(m: TGMessage): string {
  const full: string = m.text.length > 0 ? m.text : m.mediaCaption;
  if (full.length > 0) {
    const lines: string[] = full.split('\n');
    let preview: string = lines.length > 2 ? lines[0] + ' ' + lines[1] : full;
    if (preview.length > 60) {
      preview = preview.substring(0, 60) + '…';
    }
    return preview;
  }
  if (m.mediaType === MessageType.Sticker || m.mediaType === MessageType.AnimatedSticker) {
    return m.stickerEmoji.length > 0 ? m.stickerEmoji + ' 贴纸' : rs('stickers', '贴纸');
  }
  return mediaTypeLabel(m.mediaType);
}

/** 服务消息文案 (根据 serviceAction 渲染带图标的场景化文案)。
 *  mapper 已填基础 text, 此处按 action 加图标 + 微调措辞, 对齐 tdesktop 风格。
 *  resolvedServiceNames/pinSummary 为 MessageRow 异步解析结果 (空=未就绪, 走 mapper 通用文案) */
export function serviceText(msg: TGMessage, resolvedServiceNames: string, pinSummary: string,
  rs: (key: string, fallback: string, ...args: Array<string | number>) => string =
    (k: string, f: string, ...a: Array<string | number>): string => f): string {
  // M22: 通话服务消息文案优先用 mapper 生成的 callStatusText (含出站"已取消"等按方向区分的措辞;
  // 空串=无通话语义, 走下方场景化 switch)。R49 F90: 有模板时按当前语言重取词 (语言切换后
  // 历史区不滞留旧语言, R48 B20-1)
  if (msg.callStatusKey.length > 0 || msg.callStatusText.length > 0) {
    return msg.callStatusKey.length > 0
      ? resolveServiceText([{ key: msg.callStatusKey, literal: msg.callStatusText, args: msg.callStatusArgs }], rs)
      : msg.callStatusText;
  }
  const a: string = msg.serviceAction;
  // R49 F90: mapper 存模板 → 渲染时按当前语言重取词 (语言切换后历史区不滞留旧语言, R48 B20-1);
  // 无模板 (非服务消息/旧数据) 回落 mapper 到达时固化文本
  const t: string = msg.serviceText.length > 0 ? resolveServiceText(msg.serviceText, rs) : msg.text;
  const title: string = msg.serviceTitle;
  // M23: 成员加入/离开类服务消息用 serviceActors 异步解析的成员姓名 (未就绪回落 mapper 通用文案)
  const names: string = resolvedServiceNames;
  switch (a) {
    case 'chat_change_title':
      return rs('service_title_change_tpl', '✏️ 修改群名称为「') + title + '」';
    case 'basic_group_chat_create':
      return rs('service_group_create_tpl', '🎉 创建了群组「') + title + '」';
    case 'chat_add_members':
      return '➕ ' + (names.length > 0 ? rs('service_actor_prefix', '将') + names + rs('service_added_suffix', '添加到群组') : t);
    case 'chat_delete_member':
      return '➖ ' + (names.length > 0 ? rs('service_actor_prefix', '将') + names + rs('service_removed_suffix', '移出群组') : t);
    case 'chat_join_by_link':
      return '🔗 ' + t;
    case 'chat_join_by_request':
      return '🔗 ' + t;
    case 'pin_message':
      // M24: 被钉消息摘要已异步加载时显示「置顶了消息:内容」(摘要见 resolvePinSummary); 未加载走 mapper 基础文案
      return pinSummary.length > 0 ? rs('service_pin_tpl', '📌 置顶了消息:「') + pinSummary + '」' : '📌 ' + t;
    case 'chat_set_photo':
      return '🖼️ ' + t;
    case 'chat_delete_photo':
      return '🗑️ ' + t;
    case 'chat_upgrade_to':
      return '⬆️ ' + t;
    case 'user_joined':
      return '👋 ' + t;
    case 'contact_registered':
      return '✨ ' + t;
    case 'messageDeleted':
      return rs('service_revoked', '↩️ 消息已撤回');
    default:
      return t.length > 0 ? t : rs('service_system', '系统消息');
  }
}

// R64-2a: 自 pc/history/MessageRowResolver.ets 迁入 (纯移动)
/**
 * MessageRow 异步名称解析 (拆分自 pc/history/MessageRow.ets)。
 * 职责: via @bot 名 / 发送者名 / 群聊发送者头像 / 转发来源名 的异步解析。
 * - resolve* 系列: 解析入口, 结果经 onResolved 回调写回 MessageRow 的 resolved* 状态
 *   (@State 只能由组件写回, 故解析与写回分离)
 * - 所有异步解析均带 seq 守卫 (isCurrent 回调): 复用换消息后旧回调失效, 防串台
 * - backfillForwardName: 转发名回填数据构造 (纯函数, 返回新对象引用)
 */
import { TGForwardInfo } from '@tgoh/core';
import { ChatFacade } from '@tgoh/core';
import { TDLibService } from '@tgoh/core';
import { History } from '@tgoh/core';
import { AvatarLoader } from '@tgoh/core';
import { Dialogs } from '@tgoh/core';
import { AppConfig } from '@tgoh/core';

/** via @bot 名缓存 (key=账号前缀+bot userId → 解析名; 上限 200, 满淘汰最旧; 失败不写缓存允许重试) */
const VIA_BOT_NAME_CACHE: Map<string, string> = new Map();
/** 转发来源名缓存 (key=账号前缀+fromUserId>0 或 fromChatId; 上限 200; 失败不写缓存允许重试) */
const FORWARD_NAME_CACHE: Map<string, string> = new Map();
const NAME_CACHE_MAX = 200;

/** 账号维度缓存键: 前缀当前账号 user id (多账号切换后 user/chat id 含义随账号变化, 防串号) */
function accountKey(raw: number): string {
  return String(AppConfig.getInstance().currentUserId) + '|' + String(raw);
}

/** 写名称解析缓存 (满上限淘汰最旧, 淘汰模式同 TGLinkRouter/CaptionSegments; 键含账号前缀) */
function cacheResolveName(cache: Map<string, string>, key: number, name: string): void {
  if (key === 0 || name.length === 0) return;
  const cacheKey = accountKey(key);
  if (cache.size >= NAME_CACHE_MAX) {
    const firstKey = cache.keys().next();
    if (!firstKey.done) {
      cache.delete(firstKey.value);
    }
  }
  cache.set(cacheKey, name);
}

/** 会话头像==发送者头像的会话 (私聊/密聊; 群聊/频道按发送者 user id 取)。
 *  会话未入 Dialogs 缓存时按群聊路径兜底 (私聊 getUser 仍取到同一用户头像) */
export function isPrivateChat(dialogId: number): boolean {
  const dlg = Dialogs.getInstance().getById(dialogId);
  if (dlg === undefined) return false;
  return !dlg.isGroup && !dlg.isChannel;
}

/** via @bot 名解析 (tdesktop: 内联机器人消息显示 "via @BotName") */
export function resolveViaBot(viaBotId: number, seq: number, isCurrent: (s: number) => boolean,
  onResolved: (name: string) => void): void {
  if (viaBotId <= 0) return;
  const cached = VIA_BOT_NAME_CACHE.get(accountKey(viaBotId));
  if (cached !== undefined) {
    // 缓存命中同步回填 (免重复 getUser; 同步路径行未被复用, 无需 seq 守卫,
    // 对齐下方 Dialogs 缓存命中分支的既有写法)
    onResolved(cached);
    return;
  }
  ChatFacade.get().getUser(viaBotId).then((u: Record<string, Object>): void => {
    if (!isCurrent(seq)) return;
    const un = (u['username'] as string) ?? '';
    const name = un.length > 0 ? un : ((u['first_name'] as string) ?? '');
    if (name.length > 0) {
      // 仅非空成功结果写缓存 (失败/空名不缓存, 允许下次重试)
      cacheResolveName(VIA_BOT_NAME_CACHE, viaBotId, name);
    }
    onResolved(name);
  }).catch((): void => {
    // 解析失败不缓存 (允许下次重试), 不显示 via 标记
  });
}

/** 发送者名解析: HistoryPanel 传 senderName 时直接用; 空则按 fromId 查 History.userNameCache。
 *  同处懒加载触发群成员角色请求 (仅入站消息, 出站无名字无徽标; 缓存/去重/失败静默在 HistoryPanel) */
export function resolveSender(isOutgoing: boolean, fromId: number, senderName: string, seq: number,
  isCurrent: (s: number) => boolean, onResolved: (name: string) => void,
  onRequestRole: (userId: number) => void): void {
  if (isOutgoing || fromId <= 0) return;
  if (senderName.length === 0) {
    History.getInstance().getUserName(fromId, (name: string): void => {
      if (!isCurrent(seq)) return;
      onResolved(name);
    });
  }
  onRequestRole(fromId);
}

/** 群聊发送者照片头像解析 (按 fromId 取用户头像; 缓存未命中→后台加载,
 *  未就绪/失败回退首字母占位; seq 守卫防复用串台) */
export function resolveSenderAvatar(isOutgoing: boolean, fromId: number, privateChat: boolean,
  displaySender: string, seq: number, isCurrent: (s: number) => boolean,
  onResolved: (path: string) => void): void {
  if (isOutgoing || fromId <= 0 || privateChat) return;
  const cached = AvatarLoader.getInstance().getUserAvatarPath(fromId, displaySender);
  if (cached.length > 0) {
    onResolved(cached);
    return;
  }
  AvatarLoader.getInstance().ensureUserAvatar(fromId, displaySender)
    .then((p: string): void => {
      if (!isCurrent(seq)) return;
      if (p.length > 0) {
        onResolved(p);
      }
    });
}

/** 转发来源名解析: fwdFrom 存在且 fromName 为空时, 按来源 id 异步回填并写回 msg.fwdFrom
 *  (新对象引用 → TGSenderBlock 转发条刷新); seq 守卫防复用串台 (模式同 resolveViaBot)。
 *  用户来源 (fromUserId>0): 会话缓存命中直接回填 (私聊 dialog id==user id, 标题即用户名),
 *  未命中 getUser; 群/频道来源 (fromChatId 负值, mapper 约定 负=会话): Dialogs 缓存或 getChat */
export function resolveForwardName(fwd: TGForwardInfo | undefined, seq: number,
  isCurrent: (s: number) => boolean, onResolved: (name: string, toChatTitle: boolean) => void): void {
  if (fwd === undefined || fwd === null) return;
  if (fwd.fromName.length > 0) return;
  const fromUserId = fwd.fromUserId ?? 0;
  const fromChatId = fwd.fromChatId ?? 0;
  // 缓存命中同步回填 (key 规则与下方解析分支一致: 账号前缀 + userId>0=用户名, 否则=会话 id;
  // 会话 id 在本工程恒为负, 同一 key 只会属于一种来源, toChatTitle 判定与写缓存时一致)
  const cacheKey = fromUserId > 0 ? fromUserId : fromChatId;
  if (cacheKey !== 0) {
    const cachedName = FORWARD_NAME_CACHE.get(accountKey(cacheKey));
    if (cachedName !== undefined) {
      onResolved(cachedName, fromUserId <= 0);
      return;
    }
  }
  if (fromUserId > 0) {
    const dlg = Dialogs.getInstance().getById(fromUserId);
    if (dlg !== undefined && dlg.title.length > 0) {
      cacheResolveName(FORWARD_NAME_CACHE, fromUserId, dlg.title);
      onResolved(dlg.title, false);
      return;
    }
    ChatFacade.get().getUser(fromUserId).then((u: Record<string, Object>): void => {
      if (!isCurrent(seq)) return;
      const first = ((u['first_name'] as string) ?? '');
      const last = ((u['last_name'] as string) ?? '');
      const name = (first + ' ' + last).trim();
      if (name.length > 0) {
        cacheResolveName(FORWARD_NAME_CACHE, fromUserId, name);
        onResolved(name, false);
      }
    }).catch((): void => {
      // 解析失败不缓存 (允许下次重试), 转发条保留 '未知'
    });
  } else if (fromChatId !== 0) {
    const dlg = Dialogs.getInstance().getById(fromChatId);
    if (dlg !== undefined && dlg.title.length > 0) {
      cacheResolveName(FORWARD_NAME_CACHE, fromChatId, dlg.title);
      onResolved(dlg.title, true);
      return;
    }
    TDLibService.getInstance().getChat(fromChatId).then((c: Record<string, Object>): void => {
      if (!isCurrent(seq)) return;
      const title = ((c['title'] as string) ?? '');
      if (title.length > 0) {
        cacheResolveName(FORWARD_NAME_CACHE, fromChatId, title);
        onResolved(title, true);
      }
    }).catch((): void => {
      // 解析失败不缓存 (允许下次重试), 转发条保留 '未知'
    });
  }
}

/** 转发名回填数据构造: 返回更新后的 TGForwardInfo (新对象引用, 数据侧写回供未来签名差分使用);
 *  @State (resolvedFwdName/resolvedFwdTitle) 写回由 MessageRow 完成 */
export function backfillForwardName(old: TGForwardInfo, name: string, toChatTitle: boolean): TGForwardInfo {
  const updated: TGForwardInfo = {
    fromId: old.fromId,
    fromName: toChatTitle ? old.fromName : name,
    fromChatTitle: toChatTitle ? name : old.fromChatTitle,
    date: old.date,
    channelPost: old.channelPost,
    forwardedMessageId: old.forwardedMessageId,
    isImported: old.isImported,
    fromUserId: old.fromUserId,
    fromChatId: old.fromChatId,
    signature: old.signature
  };
  return updated;
}

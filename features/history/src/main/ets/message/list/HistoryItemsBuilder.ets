// R64-2a: 自 pc/history/HistoryItemsBuilder.ets 迁入 (纯移动)
/**
 * 消息列表纯构建函数 (从 HistoryPanel.ets 抽出)
 *
 * 职责: TGMessage[] → HistoryRenderItem[] 渲染列表 (日期分隔/未读分隔/相册分组),
 * 尾部追加增量构建与追加判据、同日判断、真实消息计数。
 * 无组件依赖 (未读边界经 Dialogs 单例只读), 供 HistoryPanel 编排。
 *
 * 02-1 连续消息合并 (分组职责, 详见 report-R9-fix-merge.md):
 * - 数据层 (History.ets) 按 PC 语义计算 attachPrev/attachNext 写入 TGMessage (Models.ets 字段);
 *   判定规则对齐 tdesktop history_view_element.cpp:2196-2249 / list_widget.cpp:4947-4976:
 *   同发送者 + 900s 时间窗 (kAttachMessageToPreviousSecondsDelta, element.cpp:96) + 同一天
 *   + 无未读分隔 + 同话题 + 非服务消息。注: PC 实际无"同类型"限制 (survey 表述不精确),
 *   文本/媒体/语音同发送者连续消息同样成组;
 * - 组角色由消费方直接派生: MessageRow/AlbumBubble 读 attachPrev/attachNext 布尔
 *   (组首大圆角+名字, 组内小圆角, 组尾头像);
 * - 构建期在日期/未读分隔处强制断组 (兜底修正 attachNext/attachPrev=false,
 *   与数据层断组规则恒一致, 幂等)。
 */
import { TGMessage, MessageType } from '@tgoh/core';
import { Dialogs } from '@tgoh/core';
import { HistoryRenderItem } from './HistoryDataSource';

/** 统计渲染项中的真实消息数 (msg 单条 / album 组内全部), 用于"新消息浮条"计数 (排除 date/unread 分隔项) */
export function countMessages(items: HistoryRenderItem[]): number {
  let n = 0;
  for (const it of items) {
    if (it.kind === 'msg') {
      n += 1;
    } else if (it.kind === 'album' && it.album !== undefined) {
      n += it.album.length;
    }
  }
  return n;
}

/** 判断本次通知是否为尾部追加 (前缀消息 id 一致, 仅数字比较)。
 *  必须校验会话一致: 各会话消息 id 独立递增, 旧会话 id 序列可能恰是新会话前缀
 *  (open 清空通知被 150ms 合并窗口吞掉时), 否则增量复用旧会话渲染项 → 中栏显示上一个会话内容 */
export function isTailAppend(msgs: TGMessage[], prevMsgs: TGMessage[], dialogId: number): boolean {
  const prev = prevMsgs;
  if (msgs.length <= prev.length || prev.length === 0) return false;
  if (prev[0].dialogId !== dialogId || msgs[0].dialogId !== dialogId) return false;
  for (let i = 0; i < prev.length; i++) {
    if (msgs[i].id !== prev[i].id) return false;
  }
  return true;
}

/**
 * 尾部追加增量构建 — 复用旧渲染项, 仅重建日期/未读/相册边界与新段 (O(新增数))。
 * 与 buildItems 同构; 前缀消息若被数据层原地修改 (reactions/text/status),
 * 其签名由 ds.update 全量重算保证正确 (不做对象身份签名复用)。
 */
export function appendItems(msgs: TGMessage[], prevMsgs: TGMessage[], prevItems: HistoryRenderItem[],
  dialogId: number, topicBoundary: number = 0): HistoryRenderItem[] {
  const oldLen = prevMsgs.length;
  const tail = msgs.slice(oldLen);
  const out: HistoryRenderItem[] = prevItems.slice();
  // 边界上下文: 旧列表末条真实消息的日期 (用于新段首条日期分隔) 与消息对象
  // (02-1 分隔断组修正锚: 新段首条前插入分隔时须把末条 attachNext 置 false)
  let lastDate = 0;
  let lastMsg: TGMessage | undefined = undefined;
  for (let i = prevItems.length - 1; i >= 0; i--) {
    const it = prevItems[i];
    if (it.kind === 'msg' && it.msg !== undefined) {
      lastDate = it.msg.date;
      lastMsg = it.msg;
      break;
    }
    if (it.kind === 'album' && it.album !== undefined && it.album.length > 0) {
      lastDate = it.album[it.album.length - 1].date;
      lastMsg = it.album[it.album.length - 1];
      break;
    }
  }
  let unreadInserted: boolean = prevItems.some((it: HistoryRenderItem): boolean => it.kind === 'unread');
  const dlg = Dialogs.getInstance().getById(dialogId);
  // R56 E1: 话题模式线程级边界优先 (见 buildItems 注释)
  const unreadId: number = topicBoundary > 0 ? topicBoundary : (dlg ? dlg.readInboxMaxId : 0);
  // 相册边界: 新段首条可能与旧列表末个相册合并 (重建该相册项)
  let first = tail.length > 0 ? tail[0] : undefined;
  if (first !== undefined && first.groupedId > 0 &&
    (first.mediaType === MessageType.Photo || first.mediaType === MessageType.Video)) {
    const lastIt = prevItems.length > 0 ? prevItems[prevItems.length - 1] : undefined;
    if (lastIt !== undefined && lastIt.kind === 'album' && lastIt.album !== undefined &&
      lastIt.album.length > 0 && lastIt.album[0].groupedId === first.groupedId && lastIt.album.length < 10) {
      const merged: TGMessage[] = lastIt.album.slice();
      merged.push(first);
      out[out.length - 1] = { kind: 'album', date: lastIt.date, msg: undefined, album: merged };
      tail.shift();
      lastMsg = merged[merged.length - 1];
    }
  }
  // 新段渲染 (与 buildItems 尾部逻辑同构)
  for (const m of tail) {
    const d = m.date;
    let sepInserted: boolean = false;
    if (d > 0 && lastDate > 0 && !sameDay(lastDate, d)) {
      out.push({ kind: 'date', date: d, msg: undefined, album: undefined });
      sepInserted = true;
    } else if (lastDate === 0 && d > 0) {
      out.push({ kind: 'date', date: d, msg: undefined, album: undefined });
      sepInserted = true;
    }
    if (!unreadInserted && unreadId > 0 && !m.isOutgoing && m.id > unreadId) {
      out.push({ kind: 'unread', date: 0, msg: undefined, album: undefined });
      unreadInserted = true;
      sepInserted = true;
    }
    if (sepInserted) {
      // 分隔打断分组 (02-1, 与数据层断组规则一致, 构建期幂等兜底):
      // 上一条真实消息不再接续 (组尾), 本条不再贴附前条 (组首)
      if (lastMsg !== undefined) {
        lastMsg.attachNext = false;
      }
      m.attachPrev = false;
    }
    const groupable = m.groupedId > 0 &&
      (m.mediaType === MessageType.Photo || m.mediaType === MessageType.Video);
    if (groupable) {
      const last = out.length > 0 ? out[out.length - 1] : undefined;
      if (last !== undefined && last.kind === 'album' && last.album !== undefined &&
        last.album.length > 0 && last.album[0].groupedId === m.groupedId && last.album.length < 10) {
        last.album.push(m);
      } else {
        const group: TGMessage[] = [m];
        out.push({ kind: 'album', date: d, msg: m, album: group });
      }
      // 相册项的最后成员即"最后一条真实消息" (后续分隔断组/组尾头像以末条为锚)
      const arr = out[out.length - 1];
      if (arr.kind === 'album' && arr.album !== undefined && arr.album.length > 0) {
        lastMsg = arr.album[arr.album.length - 1];
      }
    } else {
      out.push({ kind: 'msg', date: d, msg: m, album: undefined });
      lastMsg = m;
    }
    if (d > 0) lastDate = d;
  }
  return out;
}

/** 构造渲染列表: 相邻消息日期变化时插入分隔项; 在未读边界插入"未读消息"标记。
 *  @param topicBoundary R56 E1: 话题模式的线程级已读边界 (History.getTopicReadBoundary),
 *  非 0 时优先于会话级 readInboxMaxId — 话题视图的未读分隔须按线程读指针定位
 *  (会话指针不随话题阅读推进, 用它定位会残留/漏显) */
export function buildItems(msgs: TGMessage[], dialogId: number, topicBoundary: number = 0): HistoryRenderItem[] {
  // 预分配容量: 每条消息至多 1 个条目 + 1 个日期分隔, 再加全局至多 1 个未读分隔 (避免 push 反复扩容)
  const out: HistoryRenderItem[] = new Array<HistoryRenderItem>(msgs.length * 2 + 1);
  let outLen = 0;
  let lastDate = 0;
  // 未读边界: 本会话已读入站消息 id (readInboxMaxId) 之后的第一个入站消息前插入标记;
  // 话题模式用线程级边界 (R56 E1), 非 0 优先
  const dlg = Dialogs.getInstance().getById(dialogId);
  const unreadId: number = topicBoundary > 0 ? topicBoundary : (dlg ? dlg.readInboxMaxId : 0);
  const hasUnread: boolean = unreadId > 0;
  let unreadInserted: boolean = false;
  // 02-1: 已入列表的最后一条真实消息 (msg 单条 / album 组内末条)。
  // 日期/未读分隔插入时强制断组 (attachNext/attachPrev 置 false, 与数据层断组规则一致, 幂等兜底)
  let lastMsg: TGMessage | undefined = undefined;
  for (const m of msgs) {
    const d = m.date;
    let sepInserted: boolean = false;
    // lastDate 只可能为 0 或正数 (仅从 d>0 赋值), 首条或跨天时插入日期分隔
    if (d > 0 && (lastDate === 0 || !sameDay(lastDate, d))) {
      out[outLen++] = { kind: 'date', date: d, msg: undefined, album: undefined };
      sepInserted = true;
    }
    // 未读分隔线 (tdesktop: 灰条"未读消息")
    if (!unreadInserted && hasUnread && !m.isOutgoing && m.id > unreadId) {
      out[outLen++] = { kind: 'unread', date: 0, msg: undefined, album: undefined };
      unreadInserted = true;
      sepInserted = true;
    }
    if (sepInserted) {
      // 分隔打断分组 (02-1): 上一条真实消息不再接续 (组尾), 本条不再贴附前条 (组首)
      if (lastMsg !== undefined) {
        lastMsg.attachNext = false;
      }
      m.attachPrev = false;
    }
    // 相邻同 media_album_id 的图片/视频合并为相册网格
    const groupable = m.groupedId > 0 &&
      (m.mediaType === MessageType.Photo || m.mediaType === MessageType.Video);
    if (groupable) {
      const last = outLen > 0 ? out[outLen - 1] : undefined;
      if (last !== undefined && last.kind === 'album' && last.album !== undefined &&
        last.album.length > 0 && last.album[0].groupedId === m.groupedId && last.album.length < 10) {
        last.album.push(m);
      } else {
        out[outLen++] = { kind: 'album', date: d, msg: m, album: [m] };
      }
      // 相册项的最后成员即"最后一条真实消息" (后续分隔断组/组尾头像以末条为锚)
      const arr = out[outLen - 1];
      if (arr.kind === 'album' && arr.album !== undefined && arr.album.length > 0) {
        lastMsg = arr.album[arr.album.length - 1];
      }
    } else {
      out[outLen++] = { kind: 'msg', date: d, msg: m, album: undefined };
      lastMsg = m;
    }
    if (d > 0) lastDate = d;
  }
  // 截断到实际写入长度 (length 赋值即就地截断, 免 slice 复制)
  out.length = outLen;
  return out;
}

/** 两个 unix 秒时间戳是否同一天 (本地时区) */
export function sameDay(a: number, b: number): boolean {
  const da = new Date(a * 1000);
  const db = new Date(b * 1000);
  return da.getFullYear() === db.getFullYear() && da.getMonth() === db.getMonth() && da.getDate() === db.getDate();
}

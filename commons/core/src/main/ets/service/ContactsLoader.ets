import { TDLibService } from '../network/TDLibService';
import { tdUserToTGUser } from './mapper/Chat';
import { TGUser } from '../model/Models';

/**
 * 联系人加载服务 (ContactsPanel/NewChatPanel 共用)
 * TTL 内存缓存 + 账号隔离: 慢网下避免每次打开面板全量拉取;
 * 用户详情由 TDLib updateUser 事件更新, 缓存只做列表快照。
 *
 * 21b: 排序模式 (按名字/按在线) + updateUserStatus 驱动重排 —
 *   - 按在线: 在线用户置顶, 同在线序内按姓名 (PC SortMode);
 *   - 重排经 2s 节流合并 (面板开着时 updateUserStatus 高频到来, 逐条重排 O(n log n) 不可接受);
 *   - 面板通过 subscribeContacts/unsubscribeContacts 订阅, 回调携带全量排序快照。
 */

/** 排序模式: 'name' 按姓名 (默认) / 'online' 按在线 (在线优先, 同在线序内按姓名) */
export const CONTACTS_SORT_NAME: string = 'name';
export const CONTACTS_SORT_ONLINE: string = 'online';

/** 在线重排节流窗口 (ms): updateUserStatus 批量到来时合并为一次重排 */
const RESORT_THROTTLE_MS: number = 2000;

/** 缓存归属账号 (getActiveIndex); 切账号后旧账号联系人不得复用 (跨账号数据泄漏) */
let contactsCache: TGUser[] | undefined = undefined;
let contactsCacheTime: number = 0;
let contactsCacheAccount: number = -1;
const CONTACTS_CACHE_TTL_MS: number = 30 * 1000;

/** 当前排序模式 (模块级持久, 面板关闭再开保持) */
let contactsSortMode: string = CONTACTS_SORT_NAME;
/** 排序变化订阅者 (面板 aboutToAppear 订阅 / aboutToDisappear 注销) */
const sortListeners: Set<(list: TGUser[]) => void> = new Set();
/** updateUserStatus 过滤器已挂标记 (首个订阅者挂载, 走公开 onUpdate 通道, 同 diceSubscribed 先例) */
let statusFilterInstalled: boolean = false;
/** 挂起的重排定时器 (-1=无) 与上次重排时间戳 (节流窗口判定) */
let resortTimer: number = -1;
let lastResortAt: number = 0;

/** 排序比较器 (按当前模式; 按名字=姓名 localeCompare, 按在线=在线优先 + 姓名) */
function compareUsers(a: TGUser, b: TGUser): number {
  if (contactsSortMode === CONTACTS_SORT_ONLINE) {
    const ao: number = a.isOnline ? 1 : 0;
    const bo: number = b.isOnline ? 1 : 0;
    if (ao !== bo) return bo - ao;
  }
  return (a.firstName + a.lastName).localeCompare(b.firstName + b.lastName);
}

/** 二分查找插入 (list 已按当前模式有序): 与 compareUsers 同款比较序,
 *  避免每批全量重排 O(n log n) × 63 批 → 增量 O(log n) 定位 */
function insertSorted(list: TGUser[], u: TGUser): void {
  let lo: number = 0;
  let hi: number = list.length;
  while (lo < hi) {
    const mid: number = (lo + hi) >> 1;
    if (compareUsers(list[mid], u) <= 0) {
      lo = mid + 1;
    } else {
      hi = mid;
    }
  }
  list.splice(lo, 0, u);
}

/** 缓存中查找用户 (updateUserStatus 事件更新用; 无缓存/未命中返回 undefined) */
function findCachedUser(userId: number): TGUser | undefined {
  if (contactsCache === undefined) return undefined;
  for (const u of contactsCache) {
    if (u.id === userId) return u;
  }
  return undefined;
}

/** 重排缓存并通知订阅者 (快照拷贝, 调用方持有的数组不受后续排序影响) */
function doResort(): void {
  if (contactsCache !== undefined) {
    contactsCache.sort(compareUsers);
  }
  if (contactsCache !== undefined && sortListeners.size > 0) {
    const snapshot: TGUser[] = contactsCache.slice();
    for (const l of sortListeners) {
      l(snapshot);
    }
  }
}

/** 节流重排: 2s 窗口内多次 updateUserStatus 只触发一次排序+通知 */
function scheduleResort(): void {
  const now: number = Date.now();
  if (resortTimer >= 0) return; // 已有挂起定时器
  const wait: number = lastResortAt + RESORT_THROTTLE_MS - now;
  if (wait <= 0) {
    lastResortAt = now;
    doResort();
  } else {
    resortTimer = setTimeout(() => {
      resortTimer = -1;
      lastResortAt = Date.now();
      doResort();
    }, wait) as number;
  }
}

/** updateUserStatus 过滤器 (惰性挂载一次): 更新缓存内用户在线状态,
 *  按在线模式下节流重排。解析范式同 Dialogs.ets updateUserStatus 分支 */
function installStatusFilter(): void {
  if (statusFilterInstalled) return;
  statusFilterInstalled = true;
  TDLibService.getInstance().onUpdate((update: Record<string, Object>) => {
    if ((update['@type'] as string) !== 'updateUserStatus') return;
    // 活跃账号守卫: onUpdate 仅派发活跃账号事件 (routeEvent), 但缓存可能仍是切号前
    // 快照 (切号后首次 loadContacts 前), 账号不符时忽略防误改旧账号缓存
    if (contactsCacheAccount !== TDLibService.getInstance().getActiveIndex()) return;
    const userId: number = update['user_id'] as number;
    const status = update['status'] as Record<string, Object> | undefined;
    if (status === undefined || status === null) return;
    const st: string = status['@type'] as string;
    const u: TGUser | undefined = findCachedUser(userId);
    if (u === undefined) return;
    if (st === 'userStatusOnline') {
      u.isOnline = true;
    } else if (st === 'userStatusOffline') {
      u.isOnline = false;
      const wasOnline: number = status['was_online'] as number;
      if (wasOnline > 0) {
        u.lastSeen = wasOnline;
      }
    } else if (st === 'userStatusRecently' || st === 'userStatusLastWeek' || st === 'userStatusLastMonth') {
      u.isOnline = false;
      u.lastSeen = 0;
    } else {
      return; // userStatusEmpty/Expired 等无展示语义, 不触发重排
    }
    if (contactsSortMode === CONTACTS_SORT_ONLINE && sortListeners.size > 0) {
      scheduleResort();
    }
  });
}

/** 订阅联系人列表变化 (排序模式切换 / updateUserStatus 驱动重排; 回调携带全量排序快照)。
 *  首个订阅者时挂载 updateUserStatus 过滤器 (走公开 onUpdate 通道, 不改 routeEvent) */
export function subscribeContacts(listener: (list: TGUser[]) => void): void {
  sortListeners.add(listener);
  installStatusFilter();
}

/** 注销联系人列表订阅 (面板 aboutToDisappear 调用, 防闭包持实例泄漏) */
export function unsubscribeContacts(listener: (list: TGUser[]) => void): void {
  sortListeners.delete(listener);
}

/** 切换排序模式 (按在线/按名字); 立即重排缓存并通知订阅者。
 *  返回切换后的模式 (幂等: 同模式直接返回当前值) */
export function setContactsSortMode(mode: string): string {
  if (mode !== CONTACTS_SORT_NAME && mode !== CONTACTS_SORT_ONLINE) {
    return contactsSortMode;
  }
  if (contactsSortMode === mode) {
    return contactsSortMode;
  }
  contactsSortMode = mode;
  doResort();
  return contactsSortMode;
}

/** 当前排序模式 (面板 aboutToAppear 初始化 UI 用) */
export function getContactsSortMode(): string {
  return contactsSortMode;
}

/**
 * 加载联系人列表 (缓存命中直接返回缓存)。
 * 网络路径: getContacts → user_ids → getUser 16 并发分批取详情;
 * onBatch 每批完成后回调当前累计排序结果, 供面板增量刷新 (每批 16 并发)。
 * 失败抛异常, 由调用方决定提示/回退。
 */
export async function loadContacts(onBatch?: (partial: TGUser[]) => void): Promise<TGUser[]> {
  // 缓存命中须同时满足账号归属 (切账号后旧账号联系人不得复用)
  const cacheIdx: number = TDLibService.getInstance().getActiveIndex();
  if (contactsCache !== undefined && contactsCacheAccount === cacheIdx
    && Date.now() - contactsCacheTime < CONTACTS_CACHE_TTL_MS) {
    return contactsCache;
  }
  // getContacts 无参数 (td_api.tl:14319), 返回全部联系人; 原 limit:200 无效
  const res = await TDLibService.getInstance().getContacts();
  const userIds = res['user_ids'] as number[];
  const list: TGUser[] = [];
  if (userIds && userIds.length > 0) {
    // 16 并发分批; 每批结果二分插入保持 list 有序 (替代此前每批全量
    // sortContacts 累积重排 O(n log n) × 63 批 → 增量 O(log n) 定位)
    for (let i = 0; i < userIds.length; i += 16) {
      const batch: number[] = userIds.slice(i, i + 16);
      const results = await Promise.all(batch.map(async (id: number): Promise<TGUser | undefined> => {
        try {
          return tdUserToTGUser(await TDLibService.getInstance().getUser(id));
        } catch (e) {
          return undefined;
        }
      }));
      for (const u of results) {
        if (u !== undefined) insertSorted(list, u);
      }
      // 增量刷新 (面板按批更新列表; 传拷贝, 调用方持有的数组不受后续批次影响)
      if (onBatch !== undefined) {
        onBatch(list.slice());
      }
    }
  }
  // list 已由 insertSorted 按当前模式二分插入保序, 无需再全量重排 (原 sortContacts 冗余, P3 14-service-misc)
  // 全部 getUser 失败 (非真实无联系人) → 不下缓存: 30s TTL 内重开面板不得空列表不重试
  if (list.length === 0 && userIds !== undefined && userIds.length > 0) {
    return list;
  }
  // 快照: 缓存/返回副本, 调用方持有的数组不受后续 doResort 排序影响 (同 onBatch 快照语义)
  const sorted = list.slice();
  contactsCache = sorted;
  contactsCacheTime = Date.now();
  contactsCacheAccount = cacheIdx;
  return sorted;
}

/** 失败回退用: 返回当前账号的缓存快照 (无缓存/账号不符返回 undefined) */
export function peekContacts(): TGUser[] | undefined {
  if (contactsCache !== undefined && contactsCacheAccount === TDLibService.getInstance().getActiveIndex()) {
    return contactsCache;
  }
  return undefined;
}

/** 联系人已变化 (添加/删除后) 清缓存, 下次加载重新拉取; 账号归属一并失效 */
export function invalidateContacts(): void {
  contactsCache = undefined;
  contactsCacheAccount = -1;
}

// 故事数据中枢 (域 34 Stories, 参照 tdesktop data/data_stories + 安卓 StoriesController 语义)
// - 单例: 订阅 TDLib updateChatActiveStories(tl:10787)/updateStory(tl:10771)/
//   updateStoryDeleted(tl:10774)/updateStoryPostSucceeded(tl:10777)/
//   updateStoryPostFailed(tl:10783)/updateStoryListChatCount(tl:10790) 增量维护
//   (R34 FIX-S1: 事件名对照 td_api.tl:10771-10795 核对一致 — 任务书所列
//   updateStoriesDeleted/updateStorySendSucceeded/updateStorySendFailed 为笔误形态,
//   真实事件名为 updateStoryDeleted/updateStoryPostSucceeded/updateStoryPostFailed;
//   updateStoryStealthMode(tl:10795) 首期忽略, 见 handleUpdate)
// - 账号隔离: 缓存按当前活跃账号整体清空 (TGEvent.SwitchAccount), 请求响应带代际校验
// - 聚合: 会话故事源 (chatActiveStories) order 倒序列表 → 顶部 Stories 横条;
//   故事详情 (getStory/updateStory) 按 chatId+storyId 缓存 → 全屏查看器
// - 未读: max_read_story_id 游标派生 (storyId > 游标 = 未读); openStory 上报即置已读
// - 过期: 接收故事按 date+24h 推算本地清理 (TDLib story 无显式过期字段, tl:6646);
//   已发布故事按所选档位 (postStory activePeriod, 6/12/24/48h) 本地 sweep;
//   惰性 + 10min 定时清理, 服务端到期推送 updateChatActiveStories/updateStoryDeleted 为准
// - TDLib 载荷核对: td_api.h story(tl:6646)/chatActiveStories(tl:6372)/storyInfo(tl:6676)/
//   storyContentPhoto/Video(tl:6656/6664)/storyVideo(tl:6672)/storyInteractionInfo(tl:6684)/
//   loadActiveStories(tl:2106390328)/getChatActiveStories(tl:776993781)/getStory(tl:-2011076366)/
//   openStory(tl:-696723005)/closeStory(tl:43662)/setStoryReaction(tl:250731529)
import { TDLibService } from '../network/TDLibService';
import { NotificationCenter, TGEvent } from '../service/NotificationCenter';
import { rs } from '../service/ResText';
import { tdEntitiesToTGEntities } from '../service/mapper/RichText';
import { Logger } from '../system/Logger';
import {
  TGStory, TGStorySource, TGStoryInfo, TGStoryContentType, TGStoryInteraction, TGStoryMedia,
  TGStoryViewer, TGStoryViewerPage, TGStoryInteractionKind,
} from '../model/Models';
// v3 契约 §2.3 边界 (查看器/单例让权): 媒体查看器打开 → 停掉在播故事 (故事播放所有权
// 在 StoryViewer, 本层只做调度不持有播放器)。R64-V3 去直连: 不再轮询/引用 MediaViewerSession
// (core 禁止 import @tgoh/video) — 打开事件由 @tgoh/video MediaViewerSession.open() 经
// notifyViewerOpened() 直调本层, 见 onViewerOpenStop 注释

const L: Logger = Logger.module('StoriesStore');

export type StoriesListener = () => void;

/** 顶部 Stories 圆环数据项 (DialogsScreen 契约, R13 收口 P0; 名字/头像由 UI 层兜底) */
export interface StoryRingItemView {
  chatId: number;
  name: string;
  avatarUrl: string;
  unreadCount: number;
  storyCount: number;
  firstStoryId: number;
  isSelf: boolean;
  /** P3 收官: 「查看全部」哨兵项标记 — chatId 恒为 0 (无效载荷, 群/频道为负/用户为正;
   *  318 查看器消费端对 chatId===0 静默忽略, 严禁再经 OpenStories 打开), 名字已由本层预填
   *  (rs('stories_view_all')), UI 渲染为普通环时即显示「查看全部」; 点击须走本层事件通道
   *  StoriesStore.notifyViewAll() (R58 波8 清尾: 原点击静默丢弃, 见 onViewAll 注释) */
  isMore?: boolean;
}

/** 会话故事源 (chatActiveStories) 内部条目: 摘要 + 详情缓存键集合 */
interface StorySourceEntry {
  chatId: number;
  order: string;
  canBeArchived: boolean;
  maxReadStoryId: number;
  storyInfos: TGStoryInfo[];
  isMine: boolean;
}

/** 故事 24h 过期常量 (安卓 StoriesStorage.EXPIRE_AFTER 同语义; 秒) — 双重角色:
 *  接收故事本地清理 TTL (date+TTL 推算) + postStory active_period 默认/非白名单回退档位 */
const STORY_TTL_SECONDS: number = 24 * 3600;
/** 发布档位白名单 (postStory active_period 允许值, td_api.tl:13515 注释: "must be one of
 *  6 * 3600, 12 * 3600, 86400, or 2 * 86400 for Telegram Premium users, and 86400 otherwise" —
 *  48h 仅 Telegram Premium 用户, 其余用户恒 24h)。导出供发布面板档位选择 UI 消费
 *  (R53 F049 参数化; 非白名单值回退 STORY_TTL_SECONDS)。 */
export const STORY_ACTIVE_PERIODS: number[] = [6 * 3600, 12 * 3600, 24 * 3600, 48 * 3600];
/** 顶部 Stories 圆环横条数量上限 (收官波 P3: 大群/多会话故事源可达数千, 全量渲染
 *  圆环横条卡顿; 超限时 getRingItems 仅渲染最新 STORIES_RING_LIMIT 个 + 尾部
 *  「查看全部」哨兵项; getSources() 保持全量, 供后续全部故事列表页消费) */
export const STORIES_RING_LIMIT: number = 100;
/** 过期清理定时周期 (ms) */
const SWEEP_INTERVAL_MS: number = 10 * 60 * 1000;
/** R49 F46 (R48 A34 F1 修复): 发布失败保留条目 TTL (秒) — 失败故事仅供发布面板
 *  失败态/重试消费 (getStory 定位), 短 TTL 后由 sweepExpired 清理, 不长期滞留 */
const FAILED_POST_TTL_SECONDS: number = 180;

/** 故事播放停止回调 (注册方 = 播放所有权方 StoryViewer; 查看器打开时被扇出一次 —
 *  实现语义 = StoryViewer.pauseCurrent: 照片停表 + 当前视频 pause; 查看器关闭不自动续播) */
export type StoryPlaybackStopper = () => void;

/** mapContent 返回契约 (storyContent* → 类型判别 + 媒体引用 + 时长/动图/直播标记; R32 C4 内联类型命名化) */
interface StoryContentView {
  type: TGStoryContentType;
  media: TGStoryMedia;
  duration: number;
  isAnimation: boolean;
  isLive: boolean;
}

export class StoriesStore {
  private static instance: StoriesStore;

  private subscribed: boolean = false;
  /** TDLib update 回调引用 (dispose 退订, 防账号切换监听器泄漏) */
  private updateCb: (update: Record<string, Object>) => void = () => {};
  /** 切号事件回调 (NotificationCenter, 清空缓存 + 代际+1; 参数类型对齐 EventCallback, R32 C4) */
  private switchCb: (index: Object) => void = () => {};
  private listeners: Set<StoriesListener> = new Set();
  /** 「查看全部」哨兵点击回调 (R58 波8 清尾: 原 MainWindow.openStoriesCb 对 chatId===0
   *  静默忽略 (MainWindow.ets:200), 哨兵点击无任何反馈 — 本层补事件通道;
   *  与 listeners 同生命周期: 属组件身份, 切号/清缓存不随 resetForAccount 清空) */
  private viewAllListeners: Set<StoriesListener> = new Set();
  /** 当前账号代际 (切号 +1; 在途请求响应晚到时校验丢弃) */
  private generation: number = 0;
  /** 当前活跃账号序号 (与 TDLibService.getActiveIndex 对齐) */
  private activeIndex: number = -1;
  /** 自身 user id (我的故事源判定; 0=未取得, getMe 懒加载) */
  private myUserId: number = 0;

  /** chatId → 活跃故事源 (updateChatActiveStories 增量维护) */
  private sources: Map<number, StorySourceEntry> = new Map();
  /** 排序缓存 (order 倒序; 变更时重建) */
  private sourcesOrdered: StorySourceEntry[] = [];
  /** chatId → storyId → 故事详情 (updateStory/getStory 填充) */
  private storiesByChat: Map<number, Map<number, TGStory>> = new Map();
  /** 详情拉取进行中 (chatId → storyId → Promise; 防重复 getStory 风暴)。
   *  R34 FIX-S2: 原 Set 去重「在途重入返回 undefined」— 查看器关闭重开/摘要惰性拉取
   *  双路径竞争同一 storyId 时, 后到方拿到 undefined 以为失败 → 条目卡加载/被误跳过;
   *  改 Promise 复用, 在途重入直接 await 同一结果 */
  private fetching: Map<number, Map<number, Promise<TGStory | undefined>>> = new Map();
  /** 会话故事源拉取进行中 (chatId → Promise, 并发复用) */
  private sourceLoading: Map<number, Promise<boolean>> = new Map();

  /** notify 合并节流 (与 Dialogs 同款: 首次立即扇出, 后续 250ms 合并) */
  private notifyTimer: number = 0;
  private notifyDirty: boolean = false;
  /** 过期清理定时器 */
  private sweepTimer: number = -1;
  /** 媒体查看器冲突停播注册表 (组件身份, 与 viewAllListeners 同生命周期:
   *  切号/清缓存不随 resetForAccount 清空; StoryViewer aboutToAppear 注册 /
   *  aboutToDisappear 退订) */
  private playbackStoppers: Set<StoryPlaybackStopper> = new Set();

  static getInstance(): StoriesStore {
    if (!StoriesStore.instance) {
      StoriesStore.instance = new StoriesStore();
    }
    return StoriesStore.instance;
  }

  /** 订阅 TDLib 故事事件 + 切号清缓存 + 启动过期清理 (幂等; 重复调用不累积监听器)。
   *  R34 FIX-S1 (R33-L1 闭环): 调用方 = EntryAbility.onWindowStageCreate (恢复完成) /
   *  AccountManager.switchTo (切号重启) / Index 登录 Ready 链 (authCb/bootstrap,
   *  登出后重登恢复订阅) — 此前全仓零调用, 故事数据恒空 (report-R34-fix-s1.md) */
  start(): void {
    if (!this.subscribed) {
      this.subscribed = true;
      this.updateCb = (update: Record<string, Object>): void => {
        this.handleUpdate(update);
      };
      TDLibService.getInstance().onUpdate(this.updateCb);
    }
    // 切号: 事件只分发活跃账号 (TDLibService.routeEvent), 但响应/缓存必须按账号隔离 —
    // 清空全部缓存 + 代际+1 作废在途请求 (与 Dialogs.dispose 同源语义)
    // 先退旧引用再注册, 防重复 start() 累积监听器 (dispose 退订用当前引用)
    NotificationCenter.getInstance().remove(TGEvent.SwitchAccount, this.switchCb);
    this.switchCb = (_index: Object): void => {
      this.resetForAccount();
    };
    NotificationCenter.getInstance().observe(TGEvent.SwitchAccount, this.switchCb);
    if (this.sweepTimer < 0) {
      this.sweepTimer = setInterval((): void => {
        this.sweepExpired();
      }, SWEEP_INTERVAL_MS) as number;
    }
  }

  /** 退订 (账号切换/应用退出/登出; 幂等)。
   *  R34 FIX-S1: 调用方 = EntryAbility.onDestroy (退出) / AccountManager.switchTo /
   *  Session.logout (登出) — 登出后重登由 Index 登录 Ready 链 start() 恢复订阅 */
  dispose(): void {
    if (this.subscribed) {
      this.subscribed = false;
      TDLibService.getInstance().removeUpdateListener(this.updateCb);
    }
    NotificationCenter.getInstance().remove(TGEvent.SwitchAccount, this.switchCb);
    if (this.sweepTimer >= 0) {
      clearInterval(this.sweepTimer);
      this.sweepTimer = -1;
    }
    this.resetForAccount();
  }

  // ==================== 数据访问 (UI 消费) ====================

  /** 顶部横条数据源 (活跃会话故事聚合, order 倒序, 已过期剔除; 首项=我的故事) */
  getSources(): TGStorySource[] {
    this.sweepExpired();
    const out: TGStorySource[] = [];
    for (const s of this.sourcesOrdered) {
      if (s.storyInfos.length === 0) continue;
      out.push(this.toViewSource(s));
    }
    return out;
  }

  getSource(chatId: number): TGStorySource | undefined {
    const s = this.sources.get(chatId);
    if (!s) return undefined;
    this.sweepExpired();
    return this.toViewSource(s);
  }

  /** 顶部 Stories 圆环数据 (DialogsScreen 契约, R13 收口 P0: 未读聚合; 名字/头像由 UI 层兜底)。
   *  未读数 = storyId > maxReadStoryId 的故事数; firstStoryId = 首个未读 (全已读则最新一条)。
   *  P3 收官: 环条数量上限 STORIES_RING_LIMIT (大群/多会话故事源数千时全量渲染卡顿) —
   *  超限截取最新 100 个 + 尾部「查看全部」哨兵项 (chatId=0 + isMore=true, 名字预填;
   *  refreshStoryRing 经 Dialogs.getById(0) 未命中不覆盖; ForEach key "0" 唯一)。 */
  getRingItems(): StoryRingItemView[] {
    const out: StoryRingItemView[] = [];
    let count: number = 0;
    let hasMore: boolean = false;
    for (const s of this.getSources()) {
      if (count >= STORIES_RING_LIMIT) {
        hasMore = true;
        break;
      }
      count++;
      let unread = 0;
      let first = 0;
      for (const info of s.storyInfos) {
        if (info.storyId > s.maxReadStoryId) {
          if (unread === 0) first = info.storyId;
          unread++;
        }
      }
      if (first === 0 && s.storyInfos.length > 0) first = s.storyInfos[0].storyId;
      out.push({
        chatId: s.chatId, name: '', avatarUrl: '', unreadCount: unread,
        storyCount: s.storyInfos.length, firstStoryId: first, isSelf: s.isMine,
      });
    }
    if (hasMore) {
      out.push({
        chatId: 0, name: rs('stories_view_all', '查看全部'), avatarUrl: '',
        unreadCount: 0, storyCount: 0, firstStoryId: 0, isSelf: false, isMore: true,
      });
    }
    return out;
  }

  /** 会话故事详情列表 (查看器; 摘要已就绪但详情缺失时触发惰性拉取, 不阻塞返回已缓存部分) */
  getStories(chatId: number): TGStory[] {
    this.sweepExpired();
    const map = this.storiesByChat.get(chatId);
    const out: TGStory[] = [];
    if (map) {
      map.forEach((st: TGStory): void => {
        out.push(st);
      });
      out.sort((a: TGStory, b: TGStory): number => b.id - a.id);
    }
    const src = this.sources.get(chatId);
    if (src) {
      for (const info of src.storyInfos) {
        if (!map || !map.has(info.storyId)) {
          this.fetchStory(chatId, info.storyId).catch(() => {});
        }
      }
    }
    return out;
  }

  getStory(chatId: number, storyId: number): TGStory | undefined {
    const map = this.storiesByChat.get(chatId);
    return map ? map.get(storyId) : undefined;
  }

  /** 自身 user id (我的故事源判定; 未取得时 getMe 懒加载) */
  async getMyChatId(): Promise<number> {
    if (this.myUserId > 0) return this.myUserId;
    try {
      const me = await TDLibService.getInstance().getMe();
      const uid = me['id'] as number | undefined;
      if (uid !== undefined && uid > 0) {
        this.myUserId = uid;
        this.rebuildMineFlags();
      }
      return this.myUserId;
    } catch (e) {
      return this.myUserId;
    }
  }

  /** 会话未读故事数 (storyId > maxReadStoryId 计数) */
  unreadCount(chatId: number): number {
    const s = this.sources.get(chatId);
    if (!s) return 0;
    let n: number = 0;
    for (const info of s.storyInfos) {
      if (info.storyId > s.maxReadStoryId) n++;
    }
    return n;
  }

  /** 全部未读故事数 (顶部"我的故事"圆环计数) */
  totalUnread(): number {
    this.sweepExpired();
    let n: number = 0;
    this.sources.forEach((s: StorySourceEntry): void => {
      for (const info of s.storyInfos) {
        if (info.storyId > s.maxReadStoryId) n++;
      }
    });
    return n;
  }

  onChanged(cb: StoriesListener): void {
    this.listeners.add(cb);
  }

  removeListener(cb: StoriesListener): void {
    this.listeners.delete(cb);
  }

  /** 「查看全部」哨兵项点击回调注册 (R58 波8 清尾; 消费方 = 后续全部故事列表页 / 主窗口挂接,
   *  与 onChanged 同款: 注册不随切号清空, 组件 aboutToDisappear 自行退订)。
   *  渲染侧 (DialogsScreen.storiesBar onClick) 遇 isMore 哨兵项时应调 notifyViewAll()
   *  而非 post(OpenStories) — 318 查看器消费端 chatId===0 直接 return (MainWindow.ets:200),
   *  事件必被丢弃。消费方用 getSources() 取全量源列表 (超限截断仅影响圆环, 列表恒全量) */
  onViewAll(cb: StoriesListener): void {
    this.viewAllListeners.add(cb);
  }

  removeViewAllListener(cb: StoriesListener): void {
    this.viewAllListeners.delete(cb);
  }

  /** UI 点击「查看全部」哨兵项时调用 (item.isMore === true 分支): 扇出给已注册消费方,
   *  单个监听者异常不影响其余 (与 fanout 同款); 无消费方注册时静默不抛错 */
  notifyViewAll(): void {
    this.viewAllListeners.forEach((cb: StoriesListener): void => {
      try {
        cb();
      } catch (e) {
        // 单个监听者异常不影响其余扇出
      }
    });
  }

  // ==================== 查看器冲突 (v3 契约 §2.3: 查看器打开停故事, 关闭不自动续播) ====================

  /** 注册「媒体查看器打开即停播」回调 (注册方 = StoryViewer: aboutToAppear 注册,
   *  aboutToDisappear 退订; 回调实现 = pauseCurrent 语义: 照片停表 + 当前视频 pause)。
   *  触发时机: 媒体查看器打开 (isOpen false → true 上升沿), 一次 (R64-V3 去直连:
   *  发布方 @tgoh/video MediaViewerSession.open() 直调 notifyViewerOpened — 原轮询
   *  MediaViewerSession.isOpen 上升沿已删, core 不再直连查看器);
   *  查看器关闭 (下降沿) 无任何动作 — 故事不自动续播 (契约 §2.3 边界)。 */
  onViewerOpenStop(cb: StoryPlaybackStopper): void {
    this.playbackStoppers.add(cb);
  }

  removeViewerOpenStop(cb: StoryPlaybackStopper): void {
    this.playbackStoppers.delete(cb);
  }

  /** 媒体查看器打开回调 (发布方 @tgoh/video MediaViewerSession.open(), 打开即调用一次):
   *  扇出停播回调 (单监听者异常不影响其余, 与 fanout 同款); 无注册回调 (无 StoryViewer
   *  在播) 时零副作用。故事池 ≤2 预加载播放器仅 prepare 不播放, 停播只作用于当前在播条目。 */
  notifyViewerOpened(): void {
    this.playbackStoppers.forEach((cb: StoryPlaybackStopper): void => {
      try {
        cb();
      } catch (e) {
        // 单个监听者异常不影响其余扇出
      }
    });
  }

  // ==================== 动作 (TDLib 载荷) ====================

  /** 拉取整表活跃故事源 (顶部横条刷新; loadActiveStories → 结果经 updateChatActiveStories 落地) */
  async refreshSources(): Promise<void> {
    try {
      await TDLibService.getInstance().send('loadActiveStories', {
        'story_list': { '@type': 'storyListMain' } as Record<string, Object>,
      });
    } catch (e) {
      L.warn('StoriesStore.refreshSources 失败: %{public}s', JSON.stringify(e));
    }
  }

  /** 拉取单会话活跃故事源 (getChatActiveStories; 打开查看器前保证摘要最新) */
  async ensureSource(chatId: number): Promise<TGStorySource | undefined> {
    this.sweepExpired();
    const pending = this.sourceLoading.get(chatId);
    if (pending) {
      await pending;
      return this.getSource(chatId);
    }
    const gen = this.generation;
    const p = this.loadSource(chatId, gen);
    this.sourceLoading.set(chatId, p);
    try {
      await p;
    } finally {
      if (this.sourceLoading.get(chatId) === p) {
        this.sourceLoading.delete(chatId);
      }
    }
    return this.getSource(chatId);
  }

  private async loadSource(chatId: number, gen: number): Promise<boolean> {
    try {
      const res = await TDLibService.getInstance().send('getChatActiveStories', { 'chat_id': chatId });
      if (gen !== this.generation) return false;   // 切号后旧账号响应作废
      this.applyChatActiveStories(res);
      return true;
    } catch (e) {
      L.warn('StoriesStore.getChatActiveStories(%{public}d) 失败: %{public}s',
        chatId, JSON.stringify(e));
      return false;
    }
  }

  /** 拉取故事详情 (getStory; only_local=false 允许远端取; 幂等: 已缓存跳过,
   *  在途重入复用同一 Promise — R34 FIX-S2, 原实现重入返回 undefined 致查看器竞态跳条) */
  async fetchStory(chatId: number, storyId: number): Promise<TGStory | undefined> {
    if (storyId <= 0) return undefined;
    const map = this.storiesByChat.get(chatId);
    if (map && map.has(storyId)) return map.get(storyId);
    let pend = this.fetching.get(chatId);
    if (pend) {
      const inFlight = pend.get(storyId);
      if (inFlight !== undefined) return await inFlight;
    }
    if (!pend) {
      pend = new Map<number, Promise<TGStory | undefined>>();
      this.fetching.set(chatId, pend);
    }
    const gen = this.generation;
    const p = this.loadStoryDetail(chatId, storyId, gen);
    pend.set(storyId, p);
    try {
      return await p;
    } finally {
      if (this.fetching.get(chatId) === pend && pend.get(storyId) === p) {
        pend.delete(storyId);
      }
    }
  }

  /** getStory 载荷 → TGStory (fetchStory 在途复用的实际拉取; 代际校验:
   *  切号后旧账号响应作废, 不落地缓存) */
  private async loadStoryDetail(chatId: number, storyId: number, gen: number): Promise<TGStory | undefined> {
    try {
      const res = await TDLibService.getInstance().send('getStory', {
        'story_poster_chat_id': chatId,
        'story_id': storyId,
        'only_local': false,
      });
      if (gen !== this.generation) return undefined;  // 切号后旧账号响应作废
      const st = this.mapStory(res);
      if (st) this.upsertStory(st);
      return st;
    } catch (e) {
      L.warn('StoriesStore.getStory(%{public}d,%{public}d) 失败: %{public}s',
        chatId, storyId, JSON.stringify(e));
      return undefined;
    }
  }

  /** 故事已读上报 (openStory; 语义 = 查看器打开即上报 (PC maybeMarkAsRead 简化),
   *  成功后本地游标推进 + 详情置已读, 无需等 TDLib 回推 updateChatActiveStories)。
   *  R54 C1: 收敛到 typed 门面 (原直调 send() 构造同载荷, 与 TDLibService.openStory 重复) */
  async openStory(chatId: number, storyId: number): Promise<void> {
    const gen = this.generation;
    try {
      await TDLibService.getInstance().openStory(chatId, storyId);
    } catch (e) {
      // 上报失败不阻塞查看 (下次打开再报); 本地游标仍推进, 防重复观看闪烁
      L.warn('StoriesStore.openStory(%{public}d,%{public}d) 失败: %{public}s',
        chatId, storyId, JSON.stringify(e));
    }
    if (gen !== this.generation) return;
    const s = this.sources.get(chatId);
    if (s) {
      s.maxReadStoryId = Math.max(s.maxReadStoryId, storyId);
    }
    const map = this.storiesByChat.get(chatId);
    const st = map ? map.get(storyId) : undefined;
    if (st) {
      st.isUnread = false;
    }
    this.notify();
  }

  /** 关闭故事查看器 (closeStory; 停止查看事件流) */
  async closeStory(chatId: number, storyId: number): Promise<void> {
    try {
      await TDLibService.getInstance().send('closeStory', {
        'story_poster_chat_id': chatId,
        'story_id': storyId,
      });
    } catch (e) {
      L.warn('StoriesStore.closeStory 失败: %{public}s', JSON.stringify(e));
    }
  }

  /** 故事反应 (setStoryReaction; reactionType 载荷:
   *  {'@type':'reactionTypeEmoji','emoji':..} / {'@type':'reactionTypeCustomEmoji','custom_emoji_id':..(string, 防 int64 精度丢失)};
   *  传 null = 移除反应 (td_api.tl:13613 注释 "pass null to remove the reaction", 安卓 TL_reactionEmpty 同语义)。
   *  成功回写后本地乐观更新: chosen 三字段 + reactionCount 增减 (新增/移除 ±1, 切换不变化 —
   *  对标安卓 PeerStoriesView.likeStory 的 counterChanged 语义; 服务端 updateStory 回推时以服务端为准覆盖)。 */
  async setReaction(chatId: number, storyId: number,
    reactionType: Record<string, Object | null> | null): Promise<void> {
    const gen = this.generation;
    try {
      await TDLibService.getInstance().send('setStoryReaction', {
        'story_poster_chat_id': chatId,
        'story_id': storyId,
        'reaction_type': reactionType,
        'update_recent_reactions': true,
      });
    } catch (e) {
      L.warn('StoriesStore.setStoryReaction(%{public}d,%{public}d) 失败: %{public}s',
        chatId, storyId, JSON.stringify(e));
      return;
    }
    if (gen !== this.generation) return;
    const map = this.storiesByChat.get(chatId);
    const st = map ? map.get(storyId) : undefined;
    if (!st) return;
    const had: boolean = st.interaction.chosenReaction.length > 0
      || st.interaction.chosenReactionIsCustom
      || st.interaction.chosenReactionCustomId.length > 0;
    const t: string = reactionType !== null ? String(reactionType['@type'] ?? '') : '';
    if (reactionType !== null && t === 'reactionTypeEmoji') {
      st.interaction.chosenReaction = String(reactionType['emoji'] ?? '');
      st.interaction.chosenReactionIsCustom = false;
      st.interaction.chosenReactionCustomId = '';
    } else if (reactionType !== null && t === 'reactionTypeCustomEmoji') {
      st.interaction.chosenReaction = '';
      st.interaction.chosenReactionIsCustom = true;
      // custom_emoji_id 为 int64, JSON 层以 string 序列化 — 原样保留防精度丢失
      st.interaction.chosenReactionCustomId = String(reactionType['custom_emoji_id'] ?? '');
    } else {
      // null (移除反应) 或未知类型: 清空已选
      st.interaction.chosenReaction = '';
      st.interaction.chosenReactionIsCustom = false;
      st.interaction.chosenReactionCustomId = '';
    }
    const has: boolean = st.interaction.chosenReaction.length > 0
      || st.interaction.chosenReactionIsCustom
      || st.interaction.chosenReactionCustomId.length > 0;
    if (had && !has) {
      st.interaction.reactionCount = Math.max(0, st.interaction.reactionCount - 1);
    } else if (!had && has) {
      st.interaction.reactionCount += 1;
    }
    this.notify();
  }

  /**
   * 34-3 (R35 FIX-A2): 回复故事 — sendMessage 的 reply_to 用 inputMessageReplyToStory
   * (td_api.tl:3081, 载荷 {story_poster_chat_id:int53, story_id:int32}); 调用方传入的
   * chatId 即故事发布者会话 (storyFullId.poster_chat_id, 查看器条目同语义)。
   * 语义核对 (td_api.tl:3079 注释): "Currently, stories can be replied only in the chat
   * that posted the story; channel stories can't be replied" — 频道故事发送会 400, 由
   * 调用方 toast 兜底 (查看器无会话类型上下文, 不预判)。故事评论 = 发布者会话内一条
   * reply_to 该故事的普通消息, 无独立评论 API; TDLib 亦无故事评论数字段
   * (storyInteractionInfo 仅 view_count/forward_count/reaction_count, tl:6616 —
   * 评论数需在发布者会话消息流内统计, 本端后置, 见 report-R35-fix-a2.md)。
   * 失败 rethrow (L.warn 留痕 + 调用方展示失败提示, 与 postStory 的吞错约定区分)。 */
  async replyStory(chatId: number, storyId: number, text: string): Promise<void> {
    try {
      // ArkTS 严格模式: 嵌套对象字面量须显式类型声明 (TDLibService.sendMessage 同款范式)
      const reply: Record<string, Object> = {
        '@type': 'inputMessageReplyToStory',
        'story_poster_chat_id': chatId,
        'story_id': storyId,
      };
      const formatted: Record<string, Object> = { '@type': 'formattedText', 'text': text, 'entities': [] };
      const content: Record<string, Object> = { '@type': 'inputMessageText', 'text': formatted };
      const params: Record<string, Object> = {
        'chat_id': chatId,
        'reply_to': reply,
        'input_message_content': content,
      };
      await TDLibService.getInstance().send('sendMessage', params);
    } catch (e) {
      L.warn('StoriesStore.replyStory(%{public}d,%{public}d) 失败: %{public}s',
        chatId, storyId, JSON.stringify(e));
      // ArkTS 限制 throw 任意类型 (arkts-limited-throw): 包 Error 上抛, 调用方 toast 提示
      throw new Error('replyStory 失败: ' + JSON.stringify(e));
    }
  }

  // ==================== 互动/转发/归档 (R54 F08 互动/置顶/归档 + R54 F09 转发到会话; TDLibService L3 封装收口) ====================

  /** 故事观看者/互动列表 (getStoryInteractions → storyInteractions, TDLibService.getStoryViewers;
   *  R54 F08)。任务书 "getStoryViewers" 无同名 TDLib 方法, 官方入口即 getStoryInteractions —
   *  本方法直通 L3 封装。tl:13620 约束: 仅能查当前用户自己发布的故事 (查看器侧仅本人故事
   *  canGetInteractions, "已观看"列表入口预判); preferForwards=true 为排序偏好 (转发/repost
   *  优先, 非列表类型切换), 查看器页签若按观看/转发分流须自行按 TGStoryViewer.kind 过滤。
   *  本版 TDLib 无 reaction 独立变体, 反应并入 View 条目 (TGStoryViewer.reactionEmoji/
   *  reactionCustomId)。
   *  分页: 首页 offset='', 下一页传上一页返回的 nextOffset (不透明游标, ''=已末页)。
   *  失败返回 undefined (Logger 留痕, 与 fetchStory 同吞错约定; 查看器"已观看"列表消费)。 */
  async fetchStoryViewers(storyId: number, preferForwards: boolean = false,
    offset: string = '', limit: number = 50): Promise<TGStoryViewerPage | undefined> {
    try {
      const res = await TDLibService.getInstance().getStoryViewers(
        storyId, '', false, preferForwards, false, offset, limit);
      return this.mapStoryInteractions(res);
    } catch (e) {
      L.warn('StoriesStore.fetchStoryViewers(%{public}d) 失败: %{public}s',
        storyId, JSON.stringify(e));
      return undefined;
    }
  }

  /** 转发故事到自己的故事流 (repost; postStory + from_story_full_id, TDLibService.repostStory;
   *  R54 F08)。任务书 "forwardStory" 无同名 TDLib 方法, 官方故事转发 = repost 语义
   *  (tl:13516, StoryManager.cpp:5947-5960); 故事→聊天消息转发 (sendMessage +
   *  inputMessageStory, R54 F09 已实现 StoriesStore.forwardStory, td_api.h:13807) 为
   *  另一独立动作 (查看器「转发」菜单), 本方法仅覆盖「转发到自己的故事流」。
   *  前置校验 (失败返回 undefined + warn, 不抛):
   *  - 源故事须可达 (fetchStory 本地缓存/拉取), canBeForwarded 须 true (noforwards_ 源
   *    TDLib 400 "Story can't be reposted");
   *  - 源媒体须已下载 (media.fileId>0) — TDLib repost 仍强制 content 非空
   *    (StoryContent.cpp:305 "Input story content must be non-empty"), 以 inputFileId 引用源媒体;
   *  - activePeriod 白名单回退与 postStory 同款 (STORY_ACTIVE_PERIODS)。
   *  成功返回临时 TGStory (is_being_posted=true, 已 upsert; 终态由 updateStoryPostSucceeded
   *  替换 / updateStoryPostFailed 移除, 与 postStory 同链路)。 */
  async repostStory(srcChatId: number, srcStoryId: number, caption: string = '',
    privacy: string = 'everyone', selectedUserIds: number[] = [],
    activePeriod: number = STORY_TTL_SECONDS): Promise<TGStory | undefined> {
    // 1) 源故事定位 + 前置校验
    const src = await this.fetchStory(srcChatId, srcStoryId);
    if (!src) {
      L.warn('StoriesStore.repostStory 源故事不可达 (%{public}d,%{public}d)', srcChatId, srcStoryId);
      return undefined;
    }
    if (!src.canBeForwarded) {
      L.warn('StoriesStore.repostStory 源故事禁止转发 (can_be_forwarded=false)');
      return undefined;
    }
    if (src.media.fileId <= 0) {
      L.warn('StoriesStore.repostStory 源媒体未下载 (fileId=0), 无法构建 content');
      return undefined;
    }
    // 2) 档位白名单校验 (与 postStory 同款, tl:13515)
    if (!STORY_ACTIVE_PERIODS.includes(activePeriod)) {
      L.warn('StoriesStore.repostStory activePeriod=%{public}d 非白名单, 回退 24h', activePeriod);
      activePeriod = STORY_TTL_SECONDS;
    }
    // 3) 以源媒体构建 content (TDLib repost 仍校验 content 非空, StoryContent.cpp:305)
    const fileRef: Record<string, Object> = { '@type': 'inputFileId', 'id': src.media.fileId };
    const content: Record<string, Object> = src.contentType === TGStoryContentType.Video
      ? {
        '@type': 'inputStoryContentVideo', 'video': fileRef,
        'added_sticker_file_ids': [], 'duration': src.videoDuration,
        'cover_frame_timestamp': 0, 'is_animation': src.isAnimation,
      } as Record<string, Object>
      : { '@type': 'inputStoryContentPhoto', 'photo': fileRef, 'added_sticker_file_ids': [] } as Record<string, Object>;
    // 4) postStory + from_story_full_id (caption 空串 → null, 与 postStory 首版同语义)
    const gen = this.generation;
    try {
      const res = await TDLibService.getInstance().repostStory(
        await this.getMyChatId(), content,
        caption.length > 0
          ? { '@type': 'formattedText', 'text': caption, 'entities': [] } as Record<string, Object>
          : null,
        this.storyPrivacyPayload(privacy, selectedUserIds),
        srcChatId, srcStoryId, activePeriod);
      if (gen !== this.generation) return undefined; // 切号后旧账号响应作废
      const st = this.mapStory(res);
      if (st) {
        // 本地 sweep 按所选档位校准 expireDate (同 postStory R53 F049 语义)
        st.expireDate = Math.floor(Date.now() / 1000) + activePeriod;
        this.upsertStory(st);
        this.notify();
      }
      return st;
    } catch (e) {
      L.warn('StoriesStore.repostStory(%{public}d,%{public}d) 失败: %{public}s',
        srcChatId, srcStoryId, JSON.stringify(e));
      return undefined;
    }
  }

  /** 故事置顶/取消置顶到聊天主页 (toggleStoryIsPostedToChatPage, TDLibService.
   *  setStoryPostedToChatPage; R54 F08)。任务书 "setStoryPinned" 无同名 TDLib 方法, 官方
   *  "固定故事"语义 = is_posted_to_chat_page (tl:13517 "Pass true to keep the story accessible
   *  after expiration")。仅当 TGStory.canToggleIsPostedToChatPage 可调 (查看器更多菜单入口
   *  预判); 成功乐观回写 isPostedToChatPage + notify (服务端 updateStory 回推以服务端为准
   *  覆盖, 与 setReaction 同模式); 失败吞错留痕, 不打断查看器。 */
  async setPostedToChatPage(chatId: number, storyId: number, isPosted: boolean): Promise<void> {
    const gen = this.generation;
    try {
      await TDLibService.getInstance().setStoryPostedToChatPage(chatId, storyId, isPosted);
    } catch (e) {
      L.warn('StoriesStore.setPostedToChatPage(%{public}d,%{public}d) 失败: %{public}s',
        chatId, storyId, JSON.stringify(e));
      return;
    }
    if (gen !== this.generation) return;
    const map = this.storiesByChat.get(chatId);
    const st = map ? map.get(storyId) : undefined;
    if (st) {
      st.isPostedToChatPage = isPosted;
    }
    this.notify();
  }

  /** 会话已归档故事列表 (getChatArchivedStories, TDLibService.getChatArchivedStories; R54 F08)。
   *  任务书 "toggleStoryIsArchived" 无同名 TDLib 方法且官方无手动归档 mutation — 归档是
   *  故事过期后 TDLib 自动行为 (tl:13515 "Period after which the story is moved to archive"),
   *  客户端仅可读归档列表 (归档区 UI 消费; 查看器/故事列表侧不做手动归档交互)。
   *  分页: fromStoryId=0 首页, 下一页传末项 story.id; 返回 TGStory 列表 (空=无归档),
   *  失败返回 undefined。 */
  async getArchivedStories(chatId: number, fromStoryId: number = 0,
    limit: number = 50): Promise<TGStory[] | undefined> {
    try {
      const res = await TDLibService.getInstance().getChatArchivedStories(chatId, fromStoryId, limit);
      const raw = res['stories'] as Object[] | undefined;
      const out: TGStory[] = [];
      if (raw) {
        for (const r of raw) {
          const st = this.mapStory(r as Record<string, Object>);
          if (st) out.push(st);
        }
      }
      return out;
    } catch (e) {
      L.warn('StoriesStore.getArchivedStories(%{public}d) 失败: %{public}s',
        chatId, JSON.stringify(e));
      return undefined;
    }
  }

  /**
   * R54 F09: 转发故事到目标会话 (sendMessage + inputMessageStory, td_api.h:13807-13818 —
   * TDLib 无独立 forwardStory 方法; 官方故事→聊天转发 = 目标会话内发送一条
   * inputMessageStory 消息, 引擎 MessageContent.cpp:5076-5091 将其转为 MessageStory,
   * 前置校验: 故事可达 (have_story_force) / story_id 非本地临时 (is_server) / 发布者
   * 会话可读, 源故事 can_be_forwarded=false 时 TDLib 400 "Story can't be forwarded"。
   * 与 replyStory 同款 sendMessage 组合 (input_message_content 换 inputMessageStory);
   * 注意 F08 状态文件误判 (inputMessageForwarded td_api.h:13848 无故事字段, 但
   * inputMessageStory 即专用故事转发 content — 本方法为官方正路)。
   * 失败 rethrow (L.warn 留痕 + 调用方 toast, 与 replyStory 约定一致)。
   * @param storyChatId 故事发布者会话 (storyFullId.poster_chat_id)
   * @param storyId 故事 id (poster_chat 内唯一)
   * @param targetChatId 转发目标会话 (查看器会话选择器给出) */
  async forwardStory(storyChatId: number, storyId: number, targetChatId: number): Promise<void> {
    try {
      // ArkTS 严格模式: 嵌套对象字面量须显式类型声明 (replyStory 同款范式)
      const content: Record<string, Object> = {
        '@type': 'inputMessageStory',
        'story_poster_chat_id': storyChatId,
        'story_id': storyId,
      };
      const params: Record<string, Object> = {
        'chat_id': targetChatId,
        'input_message_content': content,
      };
      await TDLibService.getInstance().send('sendMessage', params);
    } catch (e) {
      L.warn('StoriesStore.forwardStory(%{public}d,%{public}d→%{public}d) 失败: %{public}s',
        storyChatId, storyId, targetChatId, JSON.stringify(e));
      // ArkTS 限制 throw 任意类型 (arkts-limited-throw): 包 Error 上抛, 调用方 toast 提示
      throw new Error('forwardStory 失败: ' + JSON.stringify(e));
    }
  }

  // ==================== 创作 (postStory 首版, 域 34 阶段 B MVP) ====================

  /**
   * 发布故事 (postStory 首版; 对标安卓 StoryRecorder 降级链 — survey §6 阶段 B:
   * Picker 选媒体 → 上传 → postStory, 完整录制器/涂鸦/专辑后置)。
   *
   * TDLib 载荷核对 (任务书"uploadFile"勘误: TDLib 1.8.66 无 uploadFile 方法,
   * 上传走 preliminaryUploadFile 预声明 (td_api.tl:13801, 与 Composer.predeclareUpload
   * 同链路) + postStory 以 inputFileId 引用; 预声明失败降级 inputFileLocal 直传由
   * TDLib 自动上传兜底):
   *  - chat_id:int53 — 自身发布传 Saved Messages chat id (= 自身 user id, 与
   *    getChatsToSendStories 语义对齐; td_api.tl:13514 postStory 首参)
   *  - content:InputStoryContent — inputStoryContentPhoto{photo:InputFile}
   *    (tl:6577) / inputStoryContentVideo{video, added_sticker_file_ids, duration:0-60,
   *    cover_frame_timestamp, is_animation} (tl:6585; 首版不探时长传 0 由 TDLib 探测)
   *  - areas:inputStoryAreas{areas:[]} (tl:15385 空区域, 交互区后置)
   *  - caption:formattedText{text, entities:[]} (首版纯文本无实体)
   *  - privacy_settings:StoryPrivacySettings — storyPrivacySettingsEveryone
   *    {except_user_ids:[]} (tl:8826) / storyPrivacySettingsCloseFriends (tl:8832) /
   *    storyPrivacySettingsSelectedUsers{user_ids:[]} (tl:8835, R31 34-11 自定义名单)
   *  - album_ids:[] / active_period:activePeriod (档位参数化 R53 F049: 原固定 86400
   *    无档位 — R53 报告 41-harmony-capability P2 / 48-feature-completeness P3;
   *    TDLib 允许 6h/12h/24h/48h, 48h 仅 Premium, td_api.tl:13515, 白名单见
   *    STORY_ACTIVE_PERIODS) / from_story_full_id:null (非转发创作)
   *    / is_posted_to_chat_page:false / protect_content:false
   *
   * 返回 story (is_being_posted=true 临时故事) 已 upsert; 终态由
   * updateStoryPostSucceeded (临时 id 替换) / updateStoryPostFailed (移除) 事件收口
   * (handleUpdate 已有分支, R12)。
   * @param localPath 沙箱物理路径 (照片/视频; 媒体库 picker URI 需先经
   *   copyPickerUriToCache 落盘 — TDLib inputFileLocal 只认物理路径)
   * @param isVideo 视频故事 (inputStoryContentVideo) vs 照片故事
   * @param caption 故事文案 (首版纯文本)
   * @param privacy 可见性档位 (R31 34-11 三档扩展, 原 onlyCloseFriends 布尔替代):
   *   'everyone'=所有人 / 'closeFriends'=仅密友 / 'selectedUsers'=自定义名单
   * @param selectedUserIds 自定义名单 user_id 列表 (仅 privacy='selectedUsers' 生效;
   *   TDLib 校验: 密友名单用户不可包含, 空列表由服务端拒绝)
   * @param activePeriod 过期档位 (秒, 默认 STORY_TTL_SECONDS=24h; 允许值
   *   STORY_ACTIVE_PERIODS=6h/12h/24h/48h, 48h 仅 Telegram Premium — td_api.tl:13515,
   *   非白名单值本地回退 24h 防 TDLib 拒绝)
   * @returns 临时故事 TGStory (失败 undefined, Logger 留痕)
   */
  async postStory(localPath: string, isVideo: boolean, caption: string = '',
    privacy: string = 'everyone', selectedUserIds: number[] = [],
    activePeriod: number = STORY_TTL_SECONDS): Promise<TGStory | undefined> {
    if (localPath.length === 0) return undefined;
    // 档位白名单校验 (td_api.tl:13515: 6h/12h/24h/48h, 48h 仅 Premium): 非白名单值
    // TDLib 直接拒绝 → 本地回退 24h 防发布失败 (R53 F049 参数化)
    if (!STORY_ACTIVE_PERIODS.includes(activePeriod)) {
      L.warn('StoriesStore.postStory activePeriod=%{public}d 非白名单, 回退 24h', activePeriod);
      activePeriod = STORY_TTL_SECONDS;
    }
    const gen = this.generation;
    try {
      // 1) 预声明上传 (与 Composer.predeclareUpload 同款: file_type 按内容分类, priority 最高)
      let fileRef: Record<string, Object>;
      const uploadRes = await TDLibService.getInstance().send('preliminaryUploadFile', {
        'file': { '@type': 'inputFileLocal', 'path': localPath } as Record<string, Object>,
        'file_type': isVideo
          ? { '@type': 'fileTypeVideo' } as Record<string, Object>
          : { '@type': 'fileTypePhoto' } as Record<string, Object>,
        'priority': 32,
      }, 10000);
      const fileId: number = (uploadRes['id'] as number) ?? 0;
      if (fileId > 0) {
        fileRef = { '@type': 'inputFileId', 'id': fileId };
      } else {
        // 预声明失败 (路径不可读/参数错误): inputFileLocal 直传, postStory 内部自动上传兜底
        fileRef = { '@type': 'inputFileLocal', 'path': localPath };
      }
      // 2) postStory 载荷 (字段核对见方法注释; from_story_full_id 传 null — 与
      //    TDLibService:1972 scheduling_state 同款可选对象传 null 约定)
      const res = await TDLibService.getInstance().send('postStory', {
        'chat_id': await this.getMyChatId(),
        'content': isVideo
          ? {
            '@type': 'inputStoryContentVideo', 'video': fileRef,
            'added_sticker_file_ids': [], 'duration': 0, 'cover_frame_timestamp': 0,
            'is_animation': false,
          } as Record<string, Object>
          : { '@type': 'inputStoryContentPhoto', 'photo': fileRef, 'added_sticker_file_ids': [] } as Record<string, Object>,
        'areas': { '@type': 'inputStoryAreas', 'areas': [] } as Record<string, Object>,
        'caption': { '@type': 'formattedText', 'text': caption, 'entities': [] } as Record<string, Object>,
        'privacy_settings': this.storyPrivacyPayload(privacy, selectedUserIds),
        'album_ids': [],
        'active_period': activePeriod, // 档位参数化 R53 F049 (6h/12h/24h/48h, 48h 仅 Premium; 非白名单已回退 24h)
        'from_story_full_id': null,
        'is_posted_to_chat_page': false,
        'protect_content': false,
      }, 30000);
      if (gen !== this.generation) return undefined; // 切号后旧账号响应作废
      const st = this.mapStory(res);
      if (st) {
        // 本地 sweep 按所选档位校准 expireDate — mapStory 按 date+24h 推算, 6h/12h/48h
        // 档位故事若不校准将滞留本地缓存至 24h (摘要侧 sweep 仍按 24h 兜底, 服务端到期
        // 推送 updateChatActiveStories/updateStoryDeleted 为权威清理路径, R53 F049)
        st.expireDate = Math.floor(Date.now() / 1000) + activePeriod;
        this.upsertStory(st);
        this.notify();
      }
      return st;
    } catch (e) {
      L.warn('StoriesStore.postStory(%{public}s) 失败: %{public}s',
        isVideo ? 'video' : 'photo', JSON.stringify(e));
      return undefined;
    }
  }

  /** R31 34-11: 可见性档位 → StoryPrivacySettings 载荷 (tl:8824-8835)。
   *  everyone=storyPrivacySettingsEveryone{except_user_ids:[]} /
   *  closeFriends=storyPrivacySettingsCloseFriends /
   *  selectedUsers=storyPrivacySettingsSelectedUsers{user_ids} (自定义名单)。 */
  private storyPrivacyPayload(privacy: string, selectedUserIds: number[]): Record<string, Object> {
    if (privacy === 'closeFriends') {
      return { '@type': 'storyPrivacySettingsCloseFriends' };
    }
    if (privacy === 'selectedUsers') {
      return { '@type': 'storyPrivacySettingsSelectedUsers', 'user_ids': selectedUserIds };
    }
    return { '@type': 'storyPrivacySettingsEveryone', 'except_user_ids': [] };
  }

  // ==================== TDLib 事件 (更新分发) ====================

  private handleUpdate(update: Record<string, Object>): void {
    const t = update['@type'] as string;
    if (t === 'updateChatActiveStories') {
      this.applyChatActiveStories(update['active_stories'] as Record<string, Object> | undefined);
    } else if (t === 'updateStory') {
      const st = this.mapStory(update['story'] as Record<string, Object> | undefined);
      if (st) this.upsertStory(st);
    } else if (t === 'updateStoryDeleted') {
      const chatId = update['story_poster_chat_id'] as number;
      const storyId = update['story_id'] as number;
      this.removeStory(chatId, storyId);
    } else if (t === 'updateStoryPostSucceeded') {
      // 上传成功: 临时 id → 正式 id (old_story_id 替换)
      const st = this.mapStory(update['story'] as Record<string, Object> | undefined);
      const oldId = update['old_story_id'] as number;
      if (st) {
        this.removeStory(st.posterChatId, oldId);
        this.upsertStory(st);
      }
    } else if (t === 'updateStoryPostFailed') {
      // R49 F46 (R48 A34 F1 修复): 失败不再静默移除 — 错误详情 (error.message / error_type,
      // tl:10783) 进 TGStory 并保留失败条目, 供发布面板失败态 (toast + 重试按钮) 消费。
      // 语义: 先按成功替换同款路径移除 (出圆环/查看器 — 失败不污染浏览), 再以失败态
      // 回填详情缓存 (短 TTL, sweepExpired 清理); is_being_posted 置终态。
      const st = this.mapStory(update['story'] as Record<string, Object> | undefined);
      if (st) {
        this.removeStory(st.posterChatId, st.id);
        const err = update['error'] as Record<string, Object> | undefined;
        st.postError = err ? String(err['message'] ?? '') : '';
        const errType = update['error_type'] as Record<string, Object> | undefined;
        st.postErrorType = errType ? String(errType['@type'] ?? '') : '';
        st.isBeingPosted = false;
        st.expireDate = Math.floor(Date.now() / 1000) + FAILED_POST_TTL_SECONDS;
        this.keepFailedStory(st);
      }
    } else if (t === 'updateStoryListChatCount') {
      // 故事列表会话数变化 (story_list/chat_count): 来源集合以 updateChatActiveStories 为准,
      // 无需本地计数; 横条可见性由 getSources() 长度驱动
    } else {
      return; // 其余事件不消费 (updateStoryStealthMode 等首期忽略)
    }
    this.notify();
  }

  /** chatActiveStories 落地: 摘要列表空 → 移除来源 (故事已全部过期/删除);
   *  非空 → upsert 来源 (order/maxReadStoryId/canBeArchived/storyInfos 全量覆盖) */
  private applyChatActiveStories(raw: Record<string, Object> | undefined): void {
    if (!raw) return;
    const chatId = raw['chat_id'] as number;
    // 群/频道 chat_id 恒为负, 仅 0 视为无效载荷 (R55 波5: chatId<=0 守卫误滤群/频道故事源)
    if (chatId === 0) return;
    const infos = this.mapStoryInfos(raw['stories'] as Object[] | undefined);
    if (infos.length === 0) {
      this.removeSource(chatId);
      return;
    }
    const existing = this.sources.get(chatId);
    const entry: StorySourceEntry = {
      chatId: chatId,
      order: String(raw['order'] ?? ''),
      canBeArchived: raw['can_be_archived'] === true,
      maxReadStoryId: (raw['max_read_story_id'] as number) ?? 0,
      storyInfos: infos,
      isMine: existing ? existing.isMine : chatId === this.myUserId,
    };
    this.sources.set(chatId, entry);
    // 详情缓存联动: 已被 max_read 覆盖的故事标记已读; 缺失摘要的故事不再展示
    const map = this.storiesByChat.get(chatId);
    if (map) {
      const liveIds = new Set<number>();
      for (const info of infos) liveIds.add(info.storyId);
      const keep = new Map<number, TGStory>();
      map.forEach((st: TGStory, sid: number): void => {
        if (liveIds.has(sid)) {
          st.isUnread = sid > entry.maxReadStoryId;
          keep.set(sid, st);
        }
      });
      this.storiesByChat.set(chatId, keep);
    }
    this.rebuildOrdered();
  }

  /** 故事详情 upsert (updateStory/getStory 共用; 同步摘要与未读标记) */
  private upsertStory(st: TGStory): void {
    let map = this.storiesByChat.get(st.posterChatId);
    if (!map) {
      map = new Map<number, TGStory>();
      this.storiesByChat.set(st.posterChatId, map);
    }
    const src = this.sources.get(st.posterChatId);
    // 未读标记: 有来源按游标派生; 无来源 (消息流卡片等场景) 默认已读, 不产生横条计数
    st.isUnread = src ? st.id > src.maxReadStoryId : false;
    // 摘要补全: 详情到达时若来源摘要缺失该 id (如 getStory 直拉), 插入摘要供横条计数
    if (src && !src.storyInfos.some((i: TGStoryInfo): boolean => i.storyId === st.id)) {
      src.storyInfos.push({
        storyId: st.id,
        date: st.date,
        isForCloseFriends: st.isVisibleOnlyForSelf,
        isLive: st.isLive,
      });
      src.storyInfos.sort((a: TGStoryInfo, b: TGStoryInfo): number => b.storyId - a.storyId);
      this.rebuildOrdered();
    }
    map.set(st.id, st);
  }

  /** R49 F46 (R48 A34 F1 修复): 发布失败条目回填详情缓存 (updateStoryPostFailed 专用)。
   *  与 upsertStory 的区别: 不入 sources.storyInfos — 失败故事不出现在圆环/查看器;
   *  短 TTL (FAILED_POST_TTL_SECONDS) 由 sweepExpired 清理, 仅供发布面板失败态消费。 */
  private keepFailedStory(st: TGStory): void {
    let map = this.storiesByChat.get(st.posterChatId);
    if (!map) {
      map = new Map<number, TGStory>();
      this.storiesByChat.set(st.posterChatId, map);
    }
    map.set(st.id, st);
  }

  private removeStory(chatId: number, storyId: number): void {
    const map = this.storiesByChat.get(chatId);
    if (map) {
      map.delete(storyId);
    }
    const src = this.sources.get(chatId);
    if (src) {
      src.storyInfos = src.storyInfos.filter((i: TGStoryInfo): boolean => i.storyId !== storyId);
      if (src.storyInfos.length === 0) {
        this.sources.delete(chatId);
      }
      this.rebuildOrdered();
    }
  }

  private removeSource(chatId: number): void {
    this.sources.delete(chatId);
    this.storiesByChat.delete(chatId);
    this.rebuildOrdered();
  }

  // ==================== 账号隔离 / 过期清理 ====================

  private resetForAccount(): void {
    this.generation++;
    this.activeIndex = TDLibService.getInstance().getActiveIndex();
    this.sources.clear();
    this.sourcesOrdered = [];
    this.storiesByChat.clear();
    this.fetching.clear();
    this.sourceLoading.clear();
    this.myUserId = 0;
    this.rebuildOrdered();
  }

  /** 过期清理: expireDate < now 的故事从缓存/摘要剔除, 来源全空则移除 (惰性 + 定时)。
   *  R28-FIX-N3: 摘要侧 date<=0 一并剔除 — 原 `now - 0 < TTL` 恒真致 date=0 摘要
   *  永不清理, 与详情侧 (mapStory expireDate=0 立即清) 不对称, 异常数据残留横条 */
  private sweepExpired(): void {
    const now = Math.floor(Date.now() / 1000);
    let changed: boolean = false;
    this.sources.forEach((s: StorySourceEntry): void => {
      const before = s.storyInfos.length;
      const keep: TGStoryInfo[] = [];
      for (const info of s.storyInfos) {
        if (info.date > 0 && now - info.date < STORY_TTL_SECONDS) keep.push(info);
      }
      if (keep.length !== before) {
        s.storyInfos = keep;
        changed = true;
      }
    });
    this.storiesByChat.forEach((map: Map<number, TGStory>, chatId: number): void => {
      const next = new Map<number, TGStory>();
      map.forEach((st: TGStory, sid: number): void => {
        if (st.expireDate > now) next.set(sid, st);
      });
      if (next.size !== map.size) {
        this.storiesByChat.set(chatId, next);
        changed = true;
      }
    });
    if (changed) {
      this.rebuildOrdered();
      this.notify();
    }
  }

  /** 排序缓存重建 (order 倒序, 64 位字符串大数比较 — 与 Dialogs.compareOrder 同算法零依赖) */
  private rebuildOrdered(): void {
    const list: StorySourceEntry[] = [];
    this.sources.forEach((s: StorySourceEntry): void => {
      list.push(s);
    });
    list.sort((a: StorySourceEntry, b: StorySourceEntry): number => {
      if (a.order.length !== b.order.length) return b.order.length - a.order.length;
      if (a.order !== b.order) return a.order < b.order ? 1 : -1;
      // 同 order (空串兜底): 按最新故事日期倒序, 保持稳定
      const ad = a.storyInfos.length > 0 ? a.storyInfos[0].date : 0;
      const bd = b.storyInfos.length > 0 ? b.storyInfos[0].date : 0;
      return bd - ad;
    });
    this.sourcesOrdered = list;
  }

  /** myUserId 懒加载后回填 isMine 标志 */
  private rebuildMineFlags(): void {
    let changed: boolean = false;
    this.sources.forEach((s: StorySourceEntry): void => {
      const mine = s.chatId === this.myUserId;
      if (s.isMine !== mine) {
        s.isMine = mine;
        changed = true;
      }
    });
    if (changed) this.notify();
  }

  private toViewSource(s: StorySourceEntry): TGStorySource {
    return {
      chatId: s.chatId,
      order: s.order,
      canBeArchived: s.canBeArchived,
      maxReadStoryId: s.maxReadStoryId,
      storyInfos: s.storyInfos,
      isMine: s.isMine,
    };
  }

  // ==================== TDLib 载荷 → TG 模型映射 ====================

  /** chatActiveStories.stories[] (storyInfo, tl:6676) → TGStoryInfo[]。
   *  R28-FIX-N3: storyId<=0 条目过滤 (异常载荷), 防 0-id 摘要进入横条
   *  (getRingItems firstStoryId=0 误导 / unreadCount 计数噪声) */
  private mapStoryInfos(raw: Object[] | undefined): TGStoryInfo[] {
    if (!raw || !Array.isArray(raw)) return [];
    const out: TGStoryInfo[] = [];
    for (const r of raw) {
      const info = r as Record<string, Object>;
      const storyId = (info['story_id'] as number) ?? 0;
      if (storyId <= 0) continue;
      out.push({
        storyId: storyId,
        date: (info['date'] as number) ?? 0,
        isForCloseFriends: info['is_for_close_friends'] === true,
        isLive: info['is_live'] === true,
      });
    }
    return out;
  }

  /** story (tl:6646) → TGStory */
  private mapStory(raw: Record<string, Object> | undefined): TGStory | undefined {
    if (!raw || !raw['@type']) return undefined;
    const id = (raw['id'] as number) ?? 0;
    const chatId = (raw['poster_chat_id'] as number) ?? 0;
    // storyId 恒正; poster_chat_id 对群/频道恒为负, 仅 0 视为无效 (R55 波5: 守卫误滤群/频道故事)
    if (id <= 0 || chatId === 0) return undefined;
    const date = (raw['date'] as number) ?? 0;
    const poster = this.mapSenderId(raw['poster_id'] as Record<string, Object> | undefined);
    const content = this.mapContent(raw['content'] as Record<string, Object> | undefined);
    const interaction = this.mapInteraction(
      raw['interaction_info'] as Record<string, Object> | undefined,
      raw['chosen_reaction_type'] as Record<string, Object> | undefined);
    const caption = raw['caption'] as Record<string, Object> | undefined;
    return {
      id: id,
      posterChatId: chatId,
      posterId: poster,
      date: date,
      expireDate: date > 0 ? date + STORY_TTL_SECONDS : 0,
      isBeingPosted: raw['is_being_posted'] === true,
      isBeingEdited: raw['is_being_edited'] === true,
      isEdited: raw['is_edited'] === true,
      isPostedToChatPage: raw['is_posted_to_chat_page'] === true,
      isVisibleOnlyForSelf: raw['is_visible_only_for_self'] === true,
      canBeDeleted: raw['can_be_deleted'] === true,
      canBeEdited: raw['can_be_edited'] === true,
      canBeForwarded: raw['can_be_forwarded'] === true,
      canBeReplied: raw['can_be_replied'] === true,
      canGetInteractions: raw['can_get_interactions'] === true,
      canToggleIsPostedToChatPage: raw['can_toggle_is_posted_to_chat_page'] === true,
      contentType: content.type,
      media: content.media,
      videoDuration: content.duration,
      isAnimation: content.isAnimation,
      caption: caption ? String(caption['text'] ?? '') : '',
      captionEntities: caption
        ? tdEntitiesToTGEntities((caption['entities'] as Record<string, Object>[] | undefined) ?? [])
        : [],
      interaction: interaction,
      isLive: content.isLive,
      isUnread: false, // 由 upsertStory 按来源游标覆盖
    };
  }

  /** messageSenderUser{user_id} / messageSenderChat{chat_id} → id (0=未知) */
  private mapSenderId(sender: Record<string, Object> | undefined): number {
    if (!sender) return 0;
    const t = sender['@type'] as string;
    if (t === 'messageSenderUser') {
      return (sender['user_id'] as number) ?? 0;
    }
    if (t === 'messageSenderChat') {
      return (sender['chat_id'] as number) ?? 0;
    }
    return 0;
  }

  /** storyContent (tl:6656/6664/6672/6680) → 类型 + 媒体 + 时长 */
  private mapContent(content: Record<string, Object> | undefined): StoryContentView {
    const empty: TGStoryMedia = {
      thumbFileId: 0, thumbPath: '', fileId: 0, path: '', width: 0, height: 0, miniThumbData: '',
    };
    if (!content) {
      return { type: TGStoryContentType.Unsupported, media: empty, duration: 0, isAnimation: false, isLive: false };
    }
    const t = content['@type'] as string;
    if (t === 'storyContentPhoto') {
      // photo.sizes: 缩略图按 s<m<x<y<w 优先, 主体取最大尺寸 (与 mapper/Media.ets 同策略)
      const photo = content['photo'] as Record<string, Object> | undefined;
      const media: TGStoryMedia = {
        thumbFileId: 0, thumbPath: '', fileId: 0, path: '', width: 0, height: 0, miniThumbData: '',
      };
      if (photo) {
        const sizes = (photo['sizes'] as Object[] | undefined) ?? [];
        const order: string[] = ['s', 'm', 'x', 'y', 'w'];
        let bestThumbIdx: number = -1;
        let maxW: number = 0;
        let maxH: number = 0;
        for (const sz of sizes) {
          const s = sz as Record<string, Object>;
          const w = (s['width'] as number) ?? 0;
          const h = (s['height'] as number) ?? 0;
          if (w > maxW && h > maxH) {
            maxW = w;
            maxH = h;
            const f = s['photo'] as Record<string, Object> | undefined;
            if (f) {
              media.fileId = (f['id'] as number) ?? 0;
              media.path = this.fileLocalPath(f);
            }
          }
          const typeIdx = order.indexOf(String(s['type'] ?? ''));
          if (typeIdx >= 0 && (bestThumbIdx < 0 || typeIdx < bestThumbIdx)) {
            const f = s['photo'] as Record<string, Object> | undefined;
            if (f && ((f['id'] as number) ?? 0) > 0) {
              media.thumbFileId = (f['id'] as number) ?? 0;
              media.thumbPath = this.fileLocalPath(f);
              bestThumbIdx = typeIdx;
            }
          }
        }
        media.width = maxW;
        media.height = maxH;
        const mini = photo['minithumbnail'] as Record<string, Object> | undefined;
        if (mini && String(mini['data'] ?? '').length > 0) {
          media.miniThumbData = 'data:image/jpeg;base64,' + String(mini['data']);
        }
      }
      return { type: TGStoryContentType.Photo, media: media, duration: 0, isAnimation: false, isLive: false };
    }
    if (t === 'storyContentVideo') {
      // storyVideo (tl:6672): video.file 主体 + thumbnail.file 封面 + minithumbnail 占位
      const sv = content['video'] as Record<string, Object> | undefined;
      const media: TGStoryMedia = {
        thumbFileId: 0, thumbPath: '', fileId: 0, path: '', width: 0, height: 0, miniThumbData: '',
      };
      let duration: number = 0;
      let isAnimation: boolean = false;
      if (sv) {
        duration = (sv['duration'] as number) ?? 0;
        isAnimation = sv['is_animation'] === true;
        media.width = (sv['width'] as number) ?? 0;
        media.height = (sv['height'] as number) ?? 0;
        const vf = sv['video'] as Record<string, Object> | undefined;
        if (vf) {
          media.fileId = (vf['id'] as number) ?? 0;
          media.path = this.fileLocalPath(vf);
        }
        const thumb = sv['thumbnail'] as Record<string, Object> | undefined;
        if (thumb) {
          const tf = thumb['file'] as Record<string, Object> | undefined;
          if (tf) {
            media.thumbFileId = (tf['id'] as number) ?? 0;
            media.thumbPath = this.fileLocalPath(tf);
          }
        }
        const mini = sv['minithumbnail'] as Record<string, Object> | undefined;
        if (mini && String(mini['data'] ?? '').length > 0) {
          media.miniThumbData = 'data:image/jpeg;base64,' + String(mini['data']);
        }
      }
      return {
        type: TGStoryContentType.Video, media: media, duration: duration, isAnimation: isAnimation, isLive: false,
      };
    }
    if (t === 'storyContentLive') {
      // 直播故事 (group_call_id/is_rtmp_stream): 首期不播放, 查看器降级封面+标记
      return { type: TGStoryContentType.Live, media: empty, duration: 0, isAnimation: false, isLive: true };
    }
    return { type: TGStoryContentType.Unsupported, media: empty, duration: 0, isAnimation: false, isLive: false };
  }

  /** storyInteractionInfo (tl:6684) + chosen_reaction_type → TGStoryInteraction */
  private mapInteraction(
    info: Record<string, Object> | undefined,
    chosen: Record<string, Object> | undefined): TGStoryInteraction {
    let viewCount: number = 0;
    let forwardCount: number = 0;
    let reactionCount: number = 0;
    const viewers: number[] = [];
    if (info) {
      viewCount = (info['view_count'] as number) ?? 0;
      forwardCount = (info['forward_count'] as number) ?? 0;
      reactionCount = (info['reaction_count'] as number) ?? 0;
      const rv = info['recent_viewer_user_ids'] as Object[] | undefined;
      if (rv) {
        for (const v of rv) {
          const uid = v as number;
          if (uid > 0) viewers.push(uid);
        }
      }
    }
    let chosenReaction: string = '';
    let isCustom: boolean = false;
    let customId: string = '';
    if (chosen) {
      const t = chosen['@type'] as string;
      if (t === 'reactionTypeEmoji') {
        chosenReaction = String(chosen['emoji'] ?? '');
      } else if (t === 'reactionTypeCustomEmoji') {
        isCustom = true;
        // custom_emoji_id 为 int64, JSON 层以 string 序列化 — 原样保留防精度丢失
        customId = String(chosen['custom_emoji_id'] ?? '');
      }
      // reactionTypePaid (付费反应) 首期不渲染
    }
    return {
      viewCount: viewCount,
      forwardCount: forwardCount,
      reactionCount: reactionCount,
      recentViewerUserIds: viewers,
      chosenReaction: chosenReaction,
      chosenReactionIsCustom: isCustom,
      chosenReactionCustomId: customId,
    };
  }

  /** storyInteractions (td_api.h:33179) → TGStoryViewerPage (R54 F08 mapper 扩展;
   *  getStoryInteractions 响应, 字段: total_count/total_forward_count/total_reaction_count/
   *  interactions[]/next_offset) */
  private mapStoryInteractions(raw: Record<string, Object> | undefined): TGStoryViewerPage {
    const viewers: TGStoryViewer[] = [];
    if (raw) {
      const interactions = raw['interactions'] as Object[] | undefined;
      if (interactions) {
        for (const it of interactions) {
          const v = this.mapStoryInteraction(it as Record<string, Object>);
          if (v) viewers.push(v);
        }
      }
    }
    return {
      totalCount: (raw ? (raw['total_count'] as number) ?? 0 : 0),
      totalForwardCount: (raw ? (raw['total_forward_count'] as number) ?? 0 : 0),
      totalReactionCount: (raw ? (raw['total_reaction_count'] as number) ?? 0 : 0),
      viewers: viewers,
      nextOffset: raw ? String(raw['next_offset'] ?? '') : '',
    };
  }

  /** storyInteraction (td_api.h:33076) → TGStoryViewer (R54 F08 mapper 扩展)。
   *  字段: actor_id(messageSenderUser|messageSenderChat) + interaction_date + type
   *  (storyInteractionTypeView tl:33126 / Forward tl:33143 / Repost tl:33160 — 本版无独立
   *  reaction 变体, 反应并入 View 的 chosen_reaction_type: reactionTypeEmoji{emoji} /
   *  reactionTypeCustomEmoji{custom_emoji_id, int64 以 string 传防精度丢失})。
   *  actor_id 无法解析 (senderUserId<=0) 返回 undefined (条目跳过, 不污染列表)。 */
  private mapStoryInteraction(raw: Record<string, Object> | undefined): TGStoryViewer | undefined {
    if (!raw) return undefined;
    const actor = raw['actor_id'] as Record<string, Object> | undefined;
    const senderUserId = this.mapSenderId(actor);
    if (senderUserId <= 0) return undefined;
    const senderIsChat: boolean = actor !== undefined && (actor['@type'] as string) === 'messageSenderChat';
    let kind: TGStoryInteractionKind = TGStoryInteractionKind.Unknown;
    let reactionEmoji: string = '';
    let reactionCustomId: string = '';
    const type = raw['type'] as Record<string, Object> | undefined;
    if (type) {
      const t = type['@type'] as string;
      if (t === 'storyInteractionTypeView') {
        kind = TGStoryInteractionKind.View;
        const crt = type['chosen_reaction_type'] as Record<string, Object> | undefined;
        if (crt) {
          if (crt['@type'] === 'reactionTypeEmoji') {
            reactionEmoji = String(crt['emoji'] ?? '');
          } else if (crt['@type'] === 'reactionTypeCustomEmoji') {
            reactionCustomId = String(crt['custom_emoji_id'] ?? '');
          }
        }
      } else if (t === 'storyInteractionTypeForward') {
        kind = TGStoryInteractionKind.Forward;
      } else if (t === 'storyInteractionTypeRepost') {
        kind = TGStoryInteractionKind.Repost;
      }
    }
    return {
      senderUserId: senderUserId,
      senderIsChat: senderIsChat,
      date: (raw['interaction_date'] as number) ?? 0,
      kind: kind,
      reactionEmoji: reactionEmoji,
      reactionCustomId: reactionCustomId,
    };
  }

  /** TDLib file → 已下载本地路径 (file.local.path; ''=未下载) */
  private fileLocalPath(f: Record<string, Object> | undefined): string {
    if (!f) return '';
    const local = f['local'] as Record<string, Object> | undefined;
    return local ? String(local['path'] ?? '') : '';
  }

  // ==================== UI 通知 (250ms 合并节流, 与 Dialogs 同款) ====================

  private notify(): void {
    if (this.notifyTimer === 0) {
      this.fanout();
      this.notifyTimer = setTimeout((): void => {
        this.notifyTimer = 0;
        if (this.notifyDirty) {
          this.notifyDirty = false;
          this.fanout();
        }
      }, 250) as number;
      return;
    }
    this.notifyDirty = true;
  }

  private fanout(): void {
    this.listeners.forEach((cb: StoriesListener): void => {
      try {
        cb();
      } catch (e) {
        // 单个监听者异常不影响其余扇出
      }
    });
  }
}

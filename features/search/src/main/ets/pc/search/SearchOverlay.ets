import { TDLibService, rs } from '@tgoh/core';
import { tdChatToTGDialog, tdMessageToTGMessage } from '@tgoh/core';
import { TGDialog } from '@tgoh/core';
import { Dialogs } from '@tgoh/core';
import { History, UiStore } from '@tgoh/core';
import { AppConfig } from '@tgoh/core';
import { promptAction, window } from '@kit.ArkUI';
import { common } from '@kit.AbilityKit';
import { SearchResultOverlay, MsgHit } from './SearchResultOverlay';
import { SearchHistoryList } from './SearchHistoryList';
import { DebugCodes, DebugCodeResult } from '@tgoh/core';
import { formatClock, rsPlural } from '@tgoh/utils';

/** 帖子预览命中词高亮分段 (SearchResultOverlay.HighlightPart 同款, 该类型未导出故本地定义) */
interface PostPreviewPart {
  text: string;
  hit: boolean;
}

/**
 * R38 FIX-05: 帖子结果列表 LazyForEach 数据源 (官方 BasicDataSource 同构, 见
 * arkts-rendering-control-lazyforeach.md)。getData 按索引返回; 数据变化经
 * DataChangeListener 通知 LazyForEach:
 *  - reload = 整体替换 (新搜索/清空/方向切换): onDataReloaded 全量刷新, 键未变的项复用原组件
 *  - append = 尾部追加 (分页续拉): 逐项 onDataAdd 增量通知, 已渲染项与滚动位置保留
 * 注意: onDatasetChange 与 onData* 系列更新接口不可混用, 本类统一走 onData* 系列。
 */
class MsgHitDataSource implements IDataSource {
  private hits: MsgHit[] = [];
  private listeners: DataChangeListener[] = [];

  totalCount(): number {
    return this.hits.length;
  }

  getData(index: number): MsgHit {
    return this.hits[index];
  }

  registerDataChangeListener(listener: DataChangeListener): void {
    if (this.listeners.indexOf(listener) < 0) {
      this.listeners.push(listener);
    }
  }

  unregisterDataChangeListener(listener: DataChangeListener): void {
    const pos = this.listeners.indexOf(listener);
    if (pos >= 0) {
      this.listeners.splice(pos, 1);
    }
  }

  /** 整体替换结果集 (新搜索/清空/方向切换) */
  reload(hits: MsgHit[]): void {
    this.hits = hits;
    for (const l of this.listeners) {
      l.onDataReloaded();
    }
  }

  /** 尾部追加 (分页续拉): 增量 onDataAdd, 保留已渲染项与滚动位置 */
  append(added: MsgHit[]): void {
    const start = this.hits.length;
    for (const h of added) {
      this.hits.push(h);
    }
    for (let i = 0; i < added.length; i++) {
      for (const l of this.listeners) {
        l.onDataAdd(start + i);
      }
    }
  }

  /** R52 006: 单行更新通知 (键盘导航高亮: 行键含选中态 → 键变 → 该行重建; 不整表刷新) */
  notifyChange(index: number): void {
    for (const l of this.listeners) {
      l.onDataChange(index);
    }
  }
}

/**
 * PC 风顶部搜索 (tdesktop 顶栏搜索框语义)
 * 输入即搜: 会话 (searchChats) + 消息 (searchMessages) 双结果分组显示
 * 输入为空时显示最近搜索历史 (持久化, 点击直接搜索)
 */
@ComponentV2
export struct SearchOverlay {
  @Local query: string = '';
  @Local results: TGDialog[] = [];
  @Local msgHits: MsgHit[] = [];
  /** R38 FIX-05: 帖子结果列表 LazyForEach 数据源 (msgHits 的渲染孪生; 所有写路径收敛于
   *  setMsgHits/appendMsgHits, 保证 @Local 视图 (高度/底栏计数) 与数据源同步) */
  private postHits: MsgHitDataSource = new MsgHitDataSource();
  @Local showResults: boolean = false;
  /** PC_35 全局消息分页: 下一页游标 (searchMessages offset, tl:11737; 空串=无更多) */
  @Local nextOffset: string = '';
  /** 总命中数 (foundMessages.total_count, tl:3145); 未知 (0) 时以已加载数兜底 */
  @Local totalCount: number = 0;
  /** 是否还有更多结果 (next_offset 非空) */
  @Local hasMore: boolean = false;
  /** 加载更多进行中 (防重复触发) */
  @Local loadingMore: boolean = false;
  /** PC_35 hashtag 补全: # 开头查询的最近 hashtag 建议 (不含 '#' 前缀, tl:8427 Hashtags) */
  @Local hashtags: string[] = [];
  /** hashtag 补全模式: 查询词以 # 开头时结果区显示建议列表 (选中填入后由 doSearch 复位) */
  @Local hashtagMode: boolean = false;
  /** PC_34 消息类型筛选: ''=全部 (schema 无 All 变体, 省略 chat_type_filter 字段), 其余为 searchMessagesChatTypeFilter* @type (tl:6242-6248) */
  @Local chatTypeFilter: string = '';
  /** PC_34 归档开关: 开启后 searchMessages 的 chat_list 传 chatListArchive (tl:3491), 仅搜归档会话 */
  @Local archiveOnly: boolean = false;
  /** PC_37 帖子搜索方向 (tdesktop SearchIn Posts Tab / dialogs_search_posts 语义):
   *  开启后查询走 searchPublicPosts (tl:57640), 结果独立渲染 (标题=频道名), 无会话分组 */
  @Local postsMode: boolean = false;
  /** 帖子搜索分页游标 (foundPublicPosts.next_offset, tl:10395; 空串=无更多) */
  @Local postsNextOffset: string = '';
  /** 帖子搜索额度用尽 (foundPublicPosts.are_limits_exceeded, tl:10397; 超额后 TDLib 不执行搜索,
   *  付费补搜走 star_count>0 — Premium 星币路径后置) */
  @Local postsLimitExceeded: boolean = false;
  /** 当前结果对应的查询词: 续拉守卫, 防防抖窗口内旧游标配新词 */
  private searchedQuery: string = '';
  /** 选择结果后收起浮层 (下次输入时重新展开) */
  @Local dismissed: boolean = false;
  @Local history: string[] = [];
  /** 外部聚焦触发 (Ctrl+K 快捷键): 值变化即请求焦点 */
  @Param focusTick: number = 0;
  /** 预填查询词 (hashtag 点击驱动), 值变化即填入并搜索 */
  @Param prefillQuery: string = '';
  /** 输入框聚焦态: 历史浮层仅聚焦后展开, 避免一进主界面就遮挡会话列表 */
  @Local focused: boolean = false;
  /** 搜索进行中 (浮层显示"搜索中…"而非误导性的"无结果") */
  @Local searching: boolean = false;
  /** 窗口可用高度 (vp), 限制浮层高度防止矮窗口/分屏下底部出屏 */
  @Local winHeight: number = 720;
  /** 搜索请求序号: 旧请求返回时丢弃, 防止慢响应覆盖新结果 (竞态守卫) */
  private seq: number = 0;
  /** 选择代际序号: 点击结果/Esc 收起时自增; selectMsg 链尾回调校验 — 快速连点两条结果时
   *  旧链在 open/jump 完成后 select 会回滚新链选中, 代际不匹配则放弃 (同 seq 代际范式) */
  private selectGen: number = 0;
  /** R52 006: 键盘结果导航游标 (spec §19 Ctrl+Shift+↑/↓ 搜索结果跳转, ui-design-spec.md:1707):
   *  联合索引 — 前 results 段=会话, 后 msgHits 段=消息; -1=未激活; 回车打开游标所在结果 */
  @Local navIndex: number = -1;
  /** R52 006: 游标移动前的上一位置 (帖子模式高亮刷新用, onDataChange 精确通知两行) */
  private prevNavIndex: number = -1;
  /** R52 006: 修饰键跟踪 (Ctrl+Shift 组合判定; 失焦清空防跨焦点残留, Composer keyMods 同款范式) */
  private keyMods: Set<number> = new Set<number>();
  /** 窗口尺寸监听句柄 (aboutToDisappear 解除, 防监听泄漏) */
  private windowRef: window.Window | undefined = undefined;
  /** 组件销毁守卫 (SearchResultOverlay.disposed 同款): getLastWindow 异步 resolve 晚于
   *  aboutToDisappear 时不得再注册窗口监听 — 否则 window 强引用回调闭包, 已销毁组件实例
   *  永久滞留且每次 resize 在死实例上做无用功 (契约 P1「订阅成对」) */
  private disposed: boolean = false;

  /** PC_34 消息类型筛选定义 (与 ChatSearchPanel.FILTERS 同款): key 为 searchMessages 的 chat_type_filter @type, '' = 省略字段 (全量) */
  private static readonly CHAT_TYPE_FILTERS: string[] = [
    '',
    'searchMessagesChatTypeFilterPrivate',
    'searchMessagesChatTypeFilterGroup',
    'searchMessagesChatTypeFilterChannel',
  ];
  /** 筛选 chip 文案资源 key (与 CHAT_TYPE_FILTERS 下标一一对应; @Builder 内经 chatTypeLabel 取词) */
  private static readonly CHAT_TYPE_KEYS: string[] = ['all', 'scope_private', 'scope_group', 'scope_channel'];
  /** Esc 键码 2070 (KEYCODE_ESCAPE; 数值常量惯例同 MainWindowShortcuts, 项目不引 KeyCode 枚举) */
  private static readonly KEY_ESC: number = 2070;
  /** R52 006 键盘导航键码 (Composer 同款数值惯例, 官方键码表):
   *  ↑/↓=KEYCODE_DPAD_UP/DOWN 2012/2013, Ctrl=2072/2073, Shift=2047/2048 */
  private static readonly KEY_ARROW_UP: number = 2012;
  private static readonly KEY_ARROW_DOWN: number = 2013;
  private static readonly KEY_CTRL_LEFT: number = 2072;
  private static readonly KEY_CTRL_RIGHT: number = 2073;
  private static readonly KEY_SHIFT_LEFT: number = 2047;
  private static readonly KEY_SHIFT_RIGHT: number = 2048;
  /** R52 006: 分页续拉封顶 (LazyForEach 仅虚拟化渲染, 数据数组不释放; 达上限停止续拉防内存无限增长) */
  private static readonly MAX_PAGE_HITS: number = 1000;

  /** 消息类型筛选 chip 文案取词 (zh 与 CHAT_TYPE_LABELS 同款; en 走 scope_* 资源) */
  private chatTypeLabel(idx: number): string {
    const key: string = SearchOverlay.CHAT_TYPE_KEYS[idx];
    if (key === 'all') return rs('all', '全部');
    if (key === 'scope_private') return rs('scope_private', '私聊');
    if (key === 'scope_group') return rs('scope_group', '群组');
    return rs('scope_channel', '频道');
  }

  @Monitor('focusTick')
  private onFocusTick(): void {
    if (this.focusTick > 0) {
      this.focused = true;
      // 设置面板"清空最近搜索"只写 AppConfig, 常驻浮层内存态 stale (report-R12 联动待办) →
      // Ctrl+K 重新聚焦时回读, 防清空后历史浮层仍显示旧记录
      this.history = AppConfig.getInstance().searchHistory;
      // Ctrl+K 视为重新打开搜索: Esc 收起 (dismissed=true) 后再次 Ctrl+K 必须恢复浮层,
      // 否则历史/结果浮层在下次输入前永不重展 (L7 引入 dismissed 收起路径后的回归)
      this.dismissed = false;
      // 鸿蒙 API: UIContext.getFocusController().requestFocus(id) — 按组件 id 请求焦点
      // (API 12 起全局 focusControl 废弃, 改 UIContext 实例聚焦; 目标须先设 .id() 且 focusable)
      this.getUIContext().getFocusController().requestFocus('globalSearchInput');
    }
  }

  @Monitor('prefillQuery')
  private onPrefillQuery(): void {
    if (this.prefillQuery.length > 0) {
      if (this.prefillQuery.startsWith('#')) {
        // 聊天内 hashtag 点击预填的是完整 tag: 直接搜消息, 不弹补全 (补全仅服务手工输入, PC_35)
        this.query = this.prefillQuery;
        this.dismissed = false;   // 同 onQuery: 预填视为重新输入, 浮层恢复展开
        this.doSearch(this.prefillQuery);
      } else {
        this.onQuery(this.prefillQuery);
      }
      this.focused = true;
      this.getUIContext().getFocusController().requestFocus('globalSearchInput');
    }
  }

  private searchTimer: number = -1;

  /** i18n: 复数文案取词 (rsPlural 三级回退; host 空守卫防 getHostContext()! 非空断言, 与 rs 同款模式) */
  private showAllLabel(n: number): string {
    const host = this.getUIContext().getHostContext();
    if (host) {
      return rsPlural(host.resourceManager, 'search_show_all', n, '已显示全部 ' + n + ' 条');
    }
    // host 空守卫: 无 resourceManager 时经 rs 走 search_show_all_fallback 资源
    // (文案与 rsPlural fallback 一致, R28-FIX-J4)
    return rs('search_show_all_fallback', '已显示全部 ' + n + ' 条', n);
  }

  /** 窗口尺寸变化回调固定引用 (B06 F2 修复: off 必须带同引用移除 — 无参 off 会清空同窗
   *  全部 windowSizeChange 监听, 误杀 TGSidebarHeader/TGChatHeader/PCStatusBar 常驻重测监听) */
  private sizeCb: () => void = () => {};

  aboutToAppear(): void {
    this.disposed = false;
    this.history = AppConfig.getInstance().searchHistory;
    this.measureWindow();
  }

  /** 异步测量窗口高度 (vp), 限制结果浮层 maxHeight (矮窗口/分屏下防底部出屏) */
  private measureWindow(): void {
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      // 鸿蒙 API: window.getLastWindow(ctx) — 取当前应用窗口 (@kit.ArkUI window, Promise<Window>,
      // 失败 reject 须 catch; Window 实例用于注册 windowSizeChange 尺寸监听与回读窗口属性)。
      // 注意: API 12 起该接口已废弃, 官方建议改用 getUIContext().getWindow() (同步返回, 不依赖
      // Context 参数); 保持现用法兼容旧 API (R52 遗留, 批注补齐, 后续可迁移)
      window.getLastWindow(ctx).then((win: window.Window) => {
        if (this.disposed) return;   // 组件已销毁: 不注册窗口监听 (异步 resolve 晚于 aboutToDisappear 的竞态)
        this.windowRef = win;
        this.applyWindowHeight(win);
        this.sizeCb = () => {
          this.applyWindowHeight(win);
        };
        win.on('windowSizeChange', this.sizeCb);
      }).catch(() => {
        // 获取失败: 保持初始值
      });
    } catch (e) {
      // 获取失败: 保持初始值
    }
  }

  private applyWindowHeight(win: window.Window): void {
    try {
      // 鸿蒙 API: Window.getWindowProperties().windowRect.height — 窗口高度 (px 物理像素);
      // UIContext.px2vp 换算 vp 供 ArkUI 布局使用 (vp 与 px 随系统缩放/档位变化, 官方语义)
      const h = win.getWindowProperties().windowRect.height;
      this.winHeight = h > 0 ? this.getUIContext().px2vp(h) : 720;
    } catch (e) {
      // 读取失败: 保持初始值
    }
  }

  // 面板销毁时清理搜索防抖定时器
  aboutToDisappear(): void {
    this.disposed = true;   // 销毁守卫置位: 在途 getLastWindow 回调/定时链不得再操作本组件
    if (this.searchTimer >= 0) {
      clearTimeout(this.searchTimer);
      this.searchTimer = -1;
    }
    if (this.windowRef !== undefined) {
      try {
        // B06 F2 修复: 带回调引用移除, 只注销本组件的监听 (无参 off 清空同窗全部监听)
        this.windowRef.off('windowSizeChange', this.sizeCb);
      } catch (e) {
        // 监听解除失败: 忽略
      }
      this.windowRef = undefined;
    }
  }

  /** 记录搜索历史 (去重, 最新在前, 最多 10 条) */
  private recordHistory(q: string): void {
    const list: string[] = [q];
    for (const h of AppConfig.getInstance().searchHistory) {
      if (h !== q && list.length < 10) {
        list.push(h);
      }
    }
    AppConfig.getInstance().searchHistory = list;
    AppConfig.getInstance().save();
    this.history = list;
  }

  /** 多会话结果去重 (dialogId+msgId 复合键, SearchResultOverlay 行键同构):
   *  offset 游标分页在消息更新 (新消息插入) 下可能跨页返回同一消息, 续拉追加前去重,
   *  防同一条消息在结果浮层重复渲染 (行键已含会话, 重复项会双行显示) */
  private dedupMsgHits(list: MsgHit[]): MsgHit[] {
    const seen: Set<string> = new Set<string>();
    const out: MsgHit[] = [];
    for (const h of list) {
      const k: string = h.msg.dialogId + '_' + h.msg.id;
      if (seen.has(k)) continue;
      seen.add(k);
      out.push(h);
    }
    return out;
  }

  /**
   * R38 FIX-05: msgHits 全量替换统一入口 (新搜索/清空/方向切换/收起)。
   *  @Local 赋值驱动 UI (结果区高度/底栏计数), 数据源同步 reload — 全量 onDataReloaded
   *  (键未变项复用原组件, 键变项重建)。
   */
  private setMsgHits(list: MsgHit[]): void {
    this.msgHits = list;
    this.postHits.reload(list);
  }

  /**
   * R38 FIX-05: 分页续拉追加入口 (loadMore)。去重合并后仅增量通知数据源
   *  (onDataAdd, 逐新项通知), 已渲染项与滚动位置保留 — 全量 reload 会重建可视区,
   *  分页续拉场景下滚动位置会跳变, 不可用。
   */
  private appendMsgHits(more: MsgHit[]): void {
    const merged: MsgHit[] = this.dedupMsgHits(this.msgHits.concat(more));
    // 旧列表已去重, 去重后的新增项必为尾部连续区段 (merged 保留首现, 旧项全保)
    this.postHits.append(merged.slice(this.msgHits.length));
    this.msgHits = merged;
  }

  /** R29 47-7: 调试码入口 (tdesktop settings_codes 等价: 搜索框输入代码回车触发)。
   *  命中 (DebugCodes.handle → handled=true) 则执行并清空搜索词/收起浮层;
   *  未命中按正常搜索继续 (onQuery 已由 onChange 触发防抖搜索, 此处不重复)。 */
  private onSubmitQuery(): void {
    // R52 006: 键盘导航激活 (Ctrl+Shift+↑/↓ 游标) 时回车 = 打开游标所在结果 (spec §19);
    // 未激活/游标失效走原调试码路径 (onSearchKey 不拦 Enter, 统一在此处理防双路径)
    if (this.openNavResult()) {
      return;
    }
    const q = this.query.trim();
    if (q.length === 0) return;
    DebugCodes.getInstance().handle(q).then((r: DebugCodeResult): void => {
      if (!r.handled) return;
      // 命中调试码: 清空输入/结果并收起浮层 (防防抖定时器随后把该词当搜索执行)
      if (this.searchTimer >= 0) {
        clearTimeout(this.searchTimer);
        this.searchTimer = -1;
      }
      this.query = '';
      this.results = [];
      this.setMsgHits([]);
      this.showResults = false;
      this.dismissed = true;
      const msg = r.arg !== undefined
        ? rs(r.messageKey, r.fallback, r.arg)
        : rs(r.messageKey, r.fallback);
      this.getUIContext().getPromptAction().showToast({ message: msg });
    }).catch(() => {
      // handle 内部全 catch, 兜底静默
    });
  }

  private onQuery(v: string): void {
    this.query = v;
    this.dismissed = false;   // 用户重新输入 → 浮层恢复展开
    if (this.searchTimer >= 0) {
      clearTimeout(this.searchTimer);
      this.searchTimer = -1;
    }
    const q = v.trim();
    if (q.length === 0) {
      this.seq++;   // 作废 in-flight 请求, 防止旧响应把已清空的结果/浮层状态重新填回
      this.results = [];
      this.setMsgHits([]);
      this.nextOffset = '';
      this.totalCount = 0;
      this.hasMore = false;
      this.showResults = false;
      this.searching = false;   // 同步复位搜索态 (旧请求 finally 因 seq 不匹配不会复位, 防浮层悬挂)
      this.loadingMore = false;   // 同步复位续拉态 (在途 loadMore 同不复位, 防滞留至下次 doSearch)
      this.hashtags = [];
      this.hashtagMode = false;
      this.postsNextOffset = '';
      this.postsLimitExceeded = false;
      return;
    }
    // PC_35: # 开头 → hashtag 补全模式 (立即展开浮层, 防抖后拉取建议; 与常规搜索互斥)
    if (q.startsWith('#')) {
      this.seq++;   // 作废在途常规搜索 (旧响应不覆盖补全模式)
      this.navIndex = -1;   // R53-013: 复位键盘游标 — 补全态无结果高亮目标, 防残留游标回车打开旧结果
      this.prevNavIndex = -1;   // R53-013: 同步复位 (防残留旧位触发多余 onDataChange)
      this.hashtagMode = true;
      this.searching = true;   // 拉取期间显示"搜索中…"
      this.showResults = false;
    } else {
      // R52 006: 输入从 # 回退到普通词 → 同步复位补全态 (原仅 doSearch 300ms 后复位,
      // 防抖窗口内浮层残留旧 hashtag 建议)
      this.hashtagMode = false;
      this.hashtags = [];
    }
    // 防抖 300ms: 避免输入过程中每个字符都触发搜索请求风暴
    this.searchTimer = setTimeout(() => {
      this.searchTimer = -1;
      if (q.startsWith('#')) {
        this.loadHashtags(q);
      } else {
        this.doSearch(q);
      }
    }, 300) as number;
  }

  private async doSearch(q: string): Promise<void> {
    // 手动触发 (历史项点击) 前取消 pending 防抖定时器: 防旧词定时请求随后执行覆盖新结果
    if (this.searchTimer >= 0) {
      clearTimeout(this.searchTimer);
      this.searchTimer = -1;
    }
    const s = ++this.seq;
    this.navIndex = -1;   // R52 006: 新搜索重置键盘导航游标 (游标归属上一轮结果集)
    this.prevNavIndex = -1;   // R52 006: 同步复位 (防残留旧位触发多余 onDataChange)
    this.results = [];
    this.setMsgHits([]);
    this.searching = true;
    // PC_35: 常规搜索时退出 hashtag 补全模式 (覆盖建议选中填入/历史项点击 '#tag' 两条入口)
    this.hashtagMode = false;
    this.hashtags = [];
    this.searchedQuery = q;
    // PC_35: 新查询重置分页游标/计数 (续拉状态在 loadMore 内维护)
    this.nextOffset = '';
    this.totalCount = 0;
    this.hasMore = false;
    this.loadingMore = false;
    try {
      if (this.postsMode) {
        // PC_37 帖子方向: searchPublicPosts 单请求无会话分组 (PC PublicPosts Tab 同款);
        // 额度消费先于结果解析 (超额时 TDLib 返回空消息)
        const postPage = await this.searchPublicPostsPage(q, '');
        if (s !== this.seq) return;   // 旧请求返回, 丢弃
        this.consumePostLimits(postPage, true);   // 首次搜索: 超额清空切额度提示
        if (s !== this.seq) return;
        const postHits: MsgHit[] = await this.parsePostHits(postPage, s);
        if (s !== this.seq) return;   // 频道名补齐期间的旧请求返回, 丢弃
        this.setMsgHits(postHits);
        // 消费 next_offset (tl:10395): 空串=无更多; foundPublicPosts 无 total_count (tl:10388),
        // 总数以已加载数兜底 (同常规搜索未知 total 策略)
        this.postsNextOffset = String(postPage['next_offset'] ?? '');
        this.hasMore = this.postsNextOffset.length > 0;
        this.totalCount = this.msgHits.length;
        this.results = [];
        this.showResults = true;
      } else {
        // 会话 + 全局消息 (串行, ArkTS 无数组解构)
        const chatList: TGDialog[] = await this.safeSearchChats(q);
        if (s !== this.seq) return;   // 旧请求返回, 丢弃
        const page = await this.searchMessagesPage(q, '');
        if (s !== this.seq) return;   // 旧请求返回, 丢弃
        this.setMsgHits(this.parseMsgPage(page));
        // 消费 total_count (tl:3145 foundMessages): 未知 (0) 时以已加载数兜底 (ChatSearchPanel 同款)
        this.nextOffset = String(page['next_offset'] ?? '');
        const total = Number(page['total_count'] ?? 0);
        this.totalCount = total > this.msgHits.length ? total : this.msgHits.length;
        this.hasMore = this.nextOffset.length > 0;
        this.results = chatList;
        this.showResults = true;
      }
      // 历史记录不在搜索成功时写盘, 改为点击结果时写入 (见 select/selectMsg)
    } catch (e) {
      if (s !== this.seq) return;
      this.showResults = false;
    } finally {
      if (s === this.seq) {
        this.searching = false;
      }
    }
  }

  /** 切换消息类型筛选 (PC_34): 重跑当前查询 (doSearch 内重置游标/序号, 防旧结果回填) */
  private onChatTypeFilter(f: string): void {
    if (this.chatTypeFilter === f) return;
    this.chatTypeFilter = f;
    if (this.query.trim().length > 0) {
      this.doSearch(this.query.trim());
    }
  }

  /** 切换归档开关 (PC_34): 重新搜索, chat_list 在 searchMessagesPage 内按状态取 chatListMain/chatListArchive */
  private onArchiveToggle(v: boolean): void {
    if (this.archiveOnly === v) return;
    this.archiveOnly = v;
    if (this.query.trim().length > 0) {
      this.doSearch(this.query.trim());
    }
  }

  private async safeSearchChats(q: string): Promise<TGDialog[]> {
    try {
      const res = await TDLibService.getInstance().searchChats(q, 8);
      const ids: number[] = (res['chat_ids'] as number[]) ?? [];
      // 并发 5 拉取会话详情 (原逐个串行, 最多 9 个串行 TDLib 请求拖慢结果; Dialogs 同款 BATCH 模式)
      const list: TGDialog[] = [];
      const BATCH = 5;
      for (let i = 0; i < ids.length; i += BATCH) {
        const batch = ids.slice(i, i + BATCH);
        const results = await Promise.all(batch.map(async (id: number): Promise<TGDialog | undefined> => {
          try {
            // F09: 本地会话命中 (getById 缓存) 时跳过 getChat RPC — 搜索结果基本都在已加载
            // 会话列表内, 原全量 getChat 串行拉取是搜索慢的主因之一; 未命中才走网络回源
            const cached = Dialogs.getInstance().getById(id);
            if (cached !== undefined) {
              return cached;
            }
            const chat = await TDLibService.getInstance().getChat(id);
            return tdChatToTGDialog(chat);
          } catch (e) {
            // 单个失败跳过
            return undefined;
          }
        }));
        for (const dlg of results) {
          if (dlg !== undefined) {
            list.push(dlg);
          }
        }
      }
      return list;
    } catch (e) {
      return [];
    }
  }

  /**
   * 全局消息搜索分页请求 (searchMessages, tl:11737 offset 游标)。
   * R52 X14: 收敛到 TDLibService.searchMessages 封装 (游标/chat_type_filter/archiveOnly
   * 均已参数化, 载荷构造移入 network 层 TDLibService.ets:2790); R49 F84 曾删除硬编码
   * offset='' 的旧封装, 现封装重建后 UI 不再直调 send()。
   * PC_34: chat_type_filter 按状态传 (tl:6242-6248, 无 All 变体 → '' 省略字段, 同网络层
   * H1e 注释); 归档开关开 → chat_list 传 chatListArchive (tl:3491) 仅搜归档会话。
   */
  private async searchMessagesPage(q: string, offset: string): Promise<Record<string, Object>> {
    return await TDLibService.getInstance().searchMessages(q, offset, 20, this.chatTypeFilter, this.archiveOnly);
  }

  /** 解析 searchMessages 响应 (foundMessages, tl:3145) 为消息命中列表 */
  private parseMsgPage(page: Record<string, Object>): MsgHit[] {
    const raw = page['messages'] as Record<string, Object>[] | undefined;
    const list: MsgHit[] = [];
    if (raw) {
      for (const m of raw) {
        const chatId = m['chat_id'] as number;
        const msg = tdMessageToTGMessage(m, chatId);
        const dlg = Dialogs.getInstance().getById(chatId);
        list.push({ msg: msg, chatTitle: dlg ? dlg.title : '' });
      }
    }
    return list;
  }

  /**
   * PC_37 帖子搜索请求 (searchPublicPosts, tl:57640): query/offset/limit/star_count → foundPublicPosts。
   * 公开频道帖子全文搜索 (tdesktop dialogs_search_posts 同款); star_count=0 走每日免费额度,
   * 超额返回 are_limits_exceeded=true 且不执行搜索, 付费补搜传 star_count>0 (Premium 星币路径后置)。
   * R15-13b: 改用 TDLibService.searchPublicPosts 封装 (network/ 层统一入口, 载荷按
   * td_api.h:57640 核对; 原 send 直调同参, 无行为变化)。
   */
  private async searchPublicPostsPage(q: string, offset: string): Promise<Record<string, Object>> {
    return await TDLibService.getInstance().searchPublicPosts(q, offset, 20, 0);
  }

  /** 帖子搜索额度消费 (foundPublicPosts.are_limits_exceeded, tl:10397): 超额后 TDLib 不返回结果,
   *  UI 显示额度用尽提示 (PC posts_search_intro 同语义)。search_limits (tl:26693) 的
   *  daily_free_query_count/remaining_free_query_count/star_count 供未来 Premium 星币补搜展示, 当前不消费。
   *  R53-013: firstQuery=true 仅首次搜索 (doSearch) 传 — 超额清空结果列表切额度提示 (无结果可显示,
   *  合理); 分页续拉 (loadMore) 传 false — 超额不置位额度态/不清列表 (已加载结果保留, 列表瞬间
   *  清空换提示体验突兀; 续拉停止由 next_offset 置空自然达成, hasMore 随之 false) */
  private consumePostLimits(page: Record<string, Object>, firstQuery: boolean): void {
    const exceeded = Boolean(page['are_limits_exceeded']);
    if (!firstQuery) {
      return;   // 续拉路径: 额度态由首搜决定, 不覆盖 (防额度用尽提示顶替已加载列表)
    }
    this.postsLimitExceeded = exceeded;
    if (exceeded) {
      this.setMsgHits([]);
    }
  }

  /** 帖子命中 → MsgHit (标题=所属频道名): 缓存优先, 未命中 getChat 并发补齐 (safeSearchChats
   *  同款 BATCH 模式); 公开频道多不在本地会话缓存, 逐批回源防请求风暴。
   *  s 为发起时搜索序号: 标题补齐期间查询已变则中止返回空列表 (调用方仍按 seq 复核) */
  private async parsePostHits(page: Record<string, Object>, s: number): Promise<MsgHit[]> {
    const raw = page['messages'] as Record<string, Object>[] | undefined;
    const list: MsgHit[] = [];
    if (raw) {
      for (const m of raw) {
        const chatId = m['chat_id'] as number;
        list.push({ msg: tdMessageToTGMessage(m, chatId), chatTitle: '' });
      }
    }
    const BATCH = 5;
    for (let i = 0; i < list.length; i += BATCH) {
      if (s !== this.seq) return [];
      const batch = list.slice(i, i + BATCH);
      const titles: string[] = await Promise.all(batch.map(async (hit: MsgHit): Promise<string> => {
        const cached = Dialogs.getInstance().getById(hit.msg.dialogId);
        if (cached !== undefined) {
          return cached.title;
        }
        try {
          const chat = await TDLibService.getInstance().getChat(hit.msg.dialogId);
          return String(chat['title'] ?? '');
        } catch (e) {
          return '';
        }
      }));
      if (s !== this.seq) return [];
      for (let j = 0; j < batch.length; j++) {
        batch[j].chatTitle = titles[j].length > 0 ? titles[j] : rs('public_channel', '公开频道');
      }
    }
    return list;
  }

  /** 切换搜索方向 (PC SearchIn 语义): 全部(会话+消息) ↔ 帖子(公开频道帖子)。方向切换视为新查询重跑 */
  private onDirection(posts: boolean): void {
    if (this.postsMode === posts) return;
    this.postsMode = posts;
    if (this.query.trim().length > 0) {
      this.doSearch(this.query.trim());
    }
  }

  /** 帖子预览文本 (media 兜底同 SearchResultOverlay.msgPreview) */
  private postPreview(hit: MsgHit): string {
    const m = hit.msg;
    if (m.text.length > 0) return m.text.length > 40 ? m.text.substring(0, 40) + '…' : m.text;
    if (m.mediaCaption.length > 0) return rs('placeholder_image', '[图]') + ' ' + m.mediaCaption;
    if (m.mediaFileName.length > 0) return rs('placeholder_file', '[文件]') + ' ' + m.mediaFileName;
    return rs('placeholder_media', '[媒体]');
  }

  /** 帖子预览命中词高亮分段 (大小写不敏感首个命中, SearchResultOverlay.previewParts 同款) */
  private postPreviewParts(hit: MsgHit): PostPreviewPart[] {
    const preview = this.postPreview(hit);
    const q = this.query.trim();
    if (q.length === 0) {
      return [{ text: preview, hit: false }];
    }
    const idx = preview.toLowerCase().indexOf(q.toLowerCase());
    if (idx < 0) {
      return [{ text: preview, hit: false }];
    }
    const parts: PostPreviewPart[] = [];
    if (idx > 0) parts.push({ text: preview.substring(0, idx), hit: false });
    parts.push({ text: preview.substring(idx, idx + q.length), hit: true });
    if (idx + q.length < preview.length) {
      parts.push({ text: preview.substring(idx + q.length), hit: false });
    }
    return parts;
  }

  /**
   * PC_35 hashtag 补全: 拉取 # 开头查询的最近 hashtag 建议。
   * tl 核实: 任务名 getRecentHashtags 在 td_api.tl 不存在; 实际接口为
   * searchHashtags (tl:14582, 按前缀查最近使用的 hashtag) / 裸 '#' 用
   * getSearchedForTags (tl:11807, 最近搜索过的 tag, tdesktop queryChanged 同款分支)。
   * 两者均返回 Hashtags (tl:8427, hashtags 不含 '#' 前缀)。
   * R52 X14: 收敛到 TDLibService.searchHashtags/getSearchedForTags 封装 (载荷构造
   * 移入 network 层, TDLibService.ets:2897), UI 不再直调 send()。
   */
  private async loadHashtags(q: string): Promise<void> {
    const prefix: string = q.substring(1);   // searchHashtags 前缀不含 '#' (tdesktop 同款)
    const s = ++this.seq;   // 复用搜索序号: 旧 hashtag 请求返回时丢弃
    try {
      const res: Record<string, Object> = prefix.length > 0
        ? await TDLibService.getInstance().searchHashtags(prefix, 8)
        : await TDLibService.getInstance().getSearchedForTags(8);
      if (s !== this.seq) return;   // 查询已变, 丢弃
      this.hashtags = (res['hashtags'] as string[] | undefined) ?? [];
    } catch (e) {
      if (s !== this.seq) return;
      this.hashtags = [];
    } finally {
      if (s === this.seq) {
        this.searching = false;
      }
    }
  }

  /** 点击 hashtag 建议 (PC_35): 填入查询词 (带 '#') 并立即搜索消息 (选中才写历史, 同 select) */
  private pickHashtag(tag: string): void {
    this.hashtagMode = false;
    this.query = '#' + tag;
    this.doSearch('#' + tag);
  }

  /** 加载更多 (PC_35): 用上一页游标续拉并追加, total_count 随页刷新。
   *  游标归属分方向: 常规走 nextOffset, 帖子走 postsNextOffset (PC_37) */
  private async loadMore(): Promise<void> {
    const offset: string = this.postsMode ? this.postsNextOffset : this.nextOffset;
    if (this.loadingMore || !this.hasMore || offset.length === 0) return;
    // 查询词已变 (防抖窗口内) → 等待新搜索, 防止旧游标配新词续拉
    if (this.query.trim() !== this.searchedQuery) return;
    // R52 006: 分页封顶 — 已达上限不再续拉 (LazyForEach 仅虚拟化渲染, 数据数组不释放,
    // 极端分页场景内存风险; 总命中数保留 totalCount 展示)
    if (this.msgHits.length >= SearchOverlay.MAX_PAGE_HITS) {
      this.hasMore = false;
      return;
    }
    const s = this.seq;   // 沿用当前搜索序号: 词未变, 续拉同属当前搜索
    this.loadingMore = true;
    try {
      if (this.postsMode) {
        const postPage = await this.searchPublicPostsPage(this.searchedQuery, this.postsNextOffset);
        if (s !== this.seq) return;   // 用户已发起新搜索, 丢弃续拉结果
        this.consumePostLimits(postPage, false);   // 续拉: 超额不清列表/不置额度态 (防列表瞬间清空)
        if (s !== this.seq) return;
        const more: MsgHit[] = await this.parsePostHits(postPage, s);
        if (s !== this.seq) return;   // 标题补齐期间的旧请求返回, 丢弃
        // R52 006: 续拉封顶 — 按剩余额度截断追加, 达上限停止续拉 (防数据数组无限增长)
        this.appendMsgHits(more.slice(0, SearchOverlay.MAX_PAGE_HITS - this.msgHits.length));
        this.postsNextOffset = String(postPage['next_offset'] ?? '');
        this.hasMore = this.postsNextOffset.length > 0 && this.msgHits.length < SearchOverlay.MAX_PAGE_HITS;
        this.totalCount = this.msgHits.length;
      } else {
        const page = await this.searchMessagesPage(this.searchedQuery, this.nextOffset);
        if (s !== this.seq) return;   // 用户已发起新搜索, 丢弃续拉结果
        const more: MsgHit[] = this.parseMsgPage(page);
        // R52 006: 续拉封顶 — 按剩余额度截断追加, 达上限停止续拉 (防数据数组无限增长)
        this.appendMsgHits(more.slice(0, SearchOverlay.MAX_PAGE_HITS - this.msgHits.length));
        this.nextOffset = String(page['next_offset'] ?? '');
        const total = Number(page['total_count'] ?? 0);
        if (total > this.totalCount) {
          this.totalCount = total;
        }
        this.hasMore = this.nextOffset.length > 0 && this.msgHits.length < SearchOverlay.MAX_PAGE_HITS;
      }
    } catch (e) {
      // 续拉失败: 游标未推进, 按钮可重试
    } finally {
      if (s === this.seq) {
        this.loadingMore = false;
      }
    }
  }

  /** 分页底栏可见性: 有消息结果且非搜索中 (无结果/搜索中不占位) */
  private showMoreRow(): boolean {
    return this.showResults && this.msgHits.length > 0 && !this.searching;
  }

  private searchHistoryItem(q: string): void {
    this.query = q;
    this.doSearch(q);
  }

  private removeHistoryItem(q: string): void {
    const list: string[] = AppConfig.getInstance().searchHistory.filter((h: string): boolean => h !== q);
    AppConfig.getInstance().searchHistory = list;
    AppConfig.getInstance().save();
    this.history = list;
  }

  private clearHistory(): void {
    this.getUIContext().getPromptAction().showDialog({
      title: rs('clear_search_history', '清空搜索历史'),
      message: rs('clear_search_history_confirm', '确定清空所有最近搜索记录？'),
      buttons: [
        { text: rs('cancel', '取消'), color: $r('app.color.pc_text_secondary') },
        { text: rs('clear', '清空'), color: $r('app.color.pc_red') },
      ],
    }).then((res: promptAction.ShowDialogSuccessResponse) => {
      if (res.index === 1) {
        AppConfig.getInstance().searchHistory = [];
        AppConfig.getInstance().save();
        this.history = [];
      }
    });
  }

  /** L7: Esc 收起搜索 (tdesktop 全局搜索 Esc 语义): 清空查询词 + 收起结果/历史浮层。
   *  返回 true 消费 — 阻断按键继续冒泡至 MainWindow 根 Stack (onGlobalKey → decideEscape
   *  对搜索场景返回 'none' 不消费, 不拦截即成 Esc 死键)。
   *  已收起且无输入时返回 false 放行: Esc 收起搜索后焦点仍停留在输入框, 若继续无条件消费,
   *  后续 Esc (关 modal/平板清选中/退出聊天) 全部成死键 — 放行后落到 MainWindow 逐级关闭
   *  (tdesktop 分层 Esc 语义: 第一按关搜索, 再按执行全局动作) */
  private onSearchKey(event: KeyEvent): boolean {
    if (event.type !== KeyType.Down) return false;
    const code: number = event.keyCode;
    if (code !== SearchOverlay.KEY_ESC) return false;
    if (this.dismissed && this.query.length === 0) {
      return false;
    }
    this.dismissSearch();
    return true;
  }

  /** R52 006: 输入框按键 (Ctrl+Shift+↑/↓ 键盘结果导航, spec §19 ui-design-spec.md:1707):
   *  修饰键跟踪同 Composer keyMods 范式 (Down 记录/Up 移除; 失焦后 Up 可能不送达 → onBlur 清理);
   *  纯 ↑/↓ 放行 TextInput 光标默认行为; 其余按键返回 false 不消费, 继续冒泡 (Esc 由外层 Stack 处理) */
  private onInputKey(event: KeyEvent): boolean {
    if (event.type === KeyType.Down) {
      if (event.keyCode === SearchOverlay.KEY_CTRL_LEFT || event.keyCode === SearchOverlay.KEY_CTRL_RIGHT
        || event.keyCode === SearchOverlay.KEY_SHIFT_LEFT || event.keyCode === SearchOverlay.KEY_SHIFT_RIGHT) {
        this.keyMods.add(event.keyCode);
        return false;
      }
      if (event.keyCode === SearchOverlay.KEY_ARROW_UP || event.keyCode === SearchOverlay.KEY_ARROW_DOWN) {
        if (this.hasCtrl() && this.hasShift()) {
          // R53-013: hashtag 补全/历史浮层态无结果高亮渲染目标, 游标移动属空转 (且残留 navIndex
          // 可使回车打开旧结果) → 该态下不移动游标, 返回 false 放行 (不消费, 同纯方向键路径)
          if (this.hashtagMode || this.query.trim().length === 0) {
            return false;
          }
          this.moveNav(event.keyCode === SearchOverlay.KEY_ARROW_UP ? -1 : 1);
          return true;   // 消费: 阻断冒泡至 MainWindow 根 Stack 全局键处理
        }
        return false;   // 纯方向键: 放行 TextInput 光标移动
      }
    } else if (event.type === KeyType.Up) {
      this.keyMods.delete(event.keyCode);
    }
    return false;
  }

  /** R52 006: Ctrl 修饰键按下检测 (keyMods 集合, Composer keyMods.size 同款判定) */
  private hasCtrl(): boolean {
    return this.keyMods.has(SearchOverlay.KEY_CTRL_LEFT) || this.keyMods.has(SearchOverlay.KEY_CTRL_RIGHT);
  }

  /** R52 006: Shift 修饰键按下检测 */
  private hasShift(): boolean {
    return this.keyMods.has(SearchOverlay.KEY_SHIFT_LEFT) || this.keyMods.has(SearchOverlay.KEY_SHIFT_RIGHT);
  }

  /** R52 006: 键盘导航游标移动 (联合索引遍历 会话+消息; 无结果时忽略; 首按从头部/尾部进入, 之后循环) */
  private moveNav(delta: number): void {
    const total: number = this.results.length + this.msgHits.length;
    if (total === 0) return;
    this.prevNavIndex = this.navIndex;
    if (this.navIndex < 0 || this.navIndex >= total) {
      this.navIndex = delta > 0 ? 0 : total - 1;
    } else {
      this.navIndex = (this.navIndex + delta + total) % total;
    }
    this.syncNavHighlight();
  }

  /** R52 006: 帖子列表选中高亮同步 (LazyForEach 行不随父组件状态重渲, R36 纪律: 动态行需显式
   *  update 通知 + 键含渲染字段; onDataChange 逐行通知旧/新选中行 → 键变 → 重建, 不整表刷新) */
  private syncNavHighlight(): void {
    if (!this.postsMode || this.msgHits.length === 0) return;
    const idxs: number[] = [this.prevNavIndex, this.navIndex];
    for (const i of idxs) {
      if (i >= 0 && i < this.msgHits.length) {
        this.postHits.notifyChange(i);
      }
    }
  }

  /** R52 006: 回车打开键盘导航游标所在结果 (联合索引: 前 results 段=会话, 后 msgHits 段=消息;
   *  游标失效/越界时复位; 返回是否已打开 — 未打开时调用方回退默认路径) */
  private openNavResult(): boolean {
    if (this.navIndex < 0) return false;
    const total: number = this.results.length + this.msgHits.length;
    if (total === 0 || this.navIndex >= total) {
      this.navIndex = -1;
      return false;
    }
    if (this.navIndex < this.results.length) {
      this.select(this.results[this.navIndex]);
    } else {
      this.selectMsg(this.msgHits[this.navIndex - this.results.length]);
    }
    return true;
  }

  /** 收起搜索 (Esc 触发): 复位查询词/结果/浮层态; 防抖定时器清除, 在途请求经 seq 作废 */
  private dismissSearch(): void {
    if (this.searchTimer >= 0) {
      clearTimeout(this.searchTimer);
      this.searchTimer = -1;
    }
    this.seq++;   // 作废 in-flight 请求 (慢响应返回时因 seq 不匹配被丢弃, 同 onQuery 清空分支)
    this.selectGen++;   // 作废在途 selectMsg 链 (链尾代际校验失败放弃 select, 防收起后旧链回滚)
    this.query = '';
    this.results = [];
    this.setMsgHits([]);
    this.nextOffset = '';
    this.totalCount = 0;
    this.hasMore = false;
    this.showResults = false;
    this.searching = false;
    this.loadingMore = false;
    this.hashtags = [];
    this.hashtagMode = false;
    this.postsNextOffset = '';
    this.postsLimitExceeded = false;
    this.postsMode = false;   // R53-013: 收起复位搜索方向 → 下次 Ctrl+K 打开默认"全部" (PC 每次打开默认语义)
    this.dismissed = true;   // 收起浮层 (同 select/selectMsg: 下次输入重新展开)
  }

  private select(dlg: TGDialog): void {
    this.selectGen++;   // 会话结果点击取代在途消息链 (其链尾代际校验失败, 放弃 select)
    // R52 006: 同 dismissSearch — 清防抖定时器 + 作废在途请求: 点击结果时若防抖窗口内词已变,
    // 残留定时器 300ms 后照常执行 doSearch, 把 results/msgHits/showResults 重新填回
    // (dismissed 隐藏不可见, 下次输入展开瞬间旧结果闪现 + 浪费一次 TDLib 请求);
    // seq++ 同时作废在途 loadMore 续拉 (其链尾 s !== this.seq 放弃追加)
    if (this.searchTimer >= 0) {
      clearTimeout(this.searchTimer);
      this.searchTimer = -1;
    }
    this.seq++;
    this.navIndex = -1;   // R52 006: 选择后重置键盘导航游标
    // 点击结果才写搜索历史 (搜索成功不写盘, 防未选择即污染历史)
    this.recordHistory(this.query);
    // 列表高亮: Dialogs.select 只驱动列表选中态 (打开链收敛后 MainWindow 不再以 fanout
    // 为打开真源, 联动 open 由 UiStore.openChat → HistoryPanel @Monitor(generation) 统一驱动)
    Dialogs.getInstance().select(dlg.id);
    // P0 打开链 (契约 §4.2): UiStore.openChat 全项目唯一入口, 取代 post(OpenChat) 扇出;
    // 不传 messageId — 会话结果无消息跳转目标; 手机 1 栏切 chat 视图由 MainWindow 读
    // UiStore.selectedChatId/generation 统一处理
    UiStore.getInstance().openChat(dlg.id, undefined, 'SearchOverlay.select');
    this.query = '';
    this.results = [];
    this.setMsgHits([]);
    this.nextOffset = '';
    this.totalCount = 0;
    this.hasMore = false;
    this.showResults = false;
    this.postsNextOffset = '';   // R52 006: 对齐 dismissSearch 复位帖子游标/额度 (残留窗口无可见影响, 一致性修复)
    this.postsLimitExceeded = false;
    this.postsMode = false;   // R53-013: 对齐 dismissSearch 复位方向 (下次打开默认"全部")
    this.dismissed = true;   // 选择后收起结果浮层 (下次输入重新展开)
  }

  /** 点击消息结果: 打开会话并跳转到该消息; async 返回跳转 promise (F09: SearchResultOverlay
   *  串行等待其完成后自持验证, 消除原双跳转 — 父级跳一次 + 子级 verifyJump 再跳一次) */
  private async selectMsg(hit: MsgHit): Promise<void> {
    this.recordHistory(this.query);   // 同 select: 点击结果时写搜索历史
    // 代际守卫: 发起时捕获选择代际, 链尾回调校验 — 期间发生更新的点击/Esc 收起 (selectGen +1)
    // 则旧链放弃跳转+select, 防快速连点两条搜索结果时旧链回滚 UI 选中
    const gen = ++this.selectGen;
    // R52 006: 同 dismissSearch — 清防抖定时器 + 作废在途请求 (点击结果时残留防抖 doSearch
    // 300ms 后重新填回结果; seq++ 同时作废在途 loadMore 续拉, 防收起后旧续拉追加)
    if (this.searchTimer >= 0) {
      clearTimeout(this.searchTimer);
      this.searchTimer = -1;
    }
    this.seq++;
    this.navIndex = -1;   // R52 006: 选择后重置键盘导航游标
    // 清理/收起先于 return 执行 (同步段, 浮层即时关闭; 跳转 promise 供子级 .then 验证)
    this.query = '';
    this.results = [];
    this.setMsgHits([]);
    this.nextOffset = '';
    this.totalCount = 0;
    this.hasMore = false;
    this.showResults = false;
    this.postsNextOffset = '';   // R52 006: 对齐 dismissSearch 复位帖子游标/额度 (一致性修复)
    this.postsLimitExceeded = false;
    this.postsMode = false;   // R53-013: 对齐 dismissSearch 复位方向 (下次打开默认"全部")
    this.dismissed = true;   // 选择后收起结果浮层 (下次输入重新展开)
    const cur = History.getInstance().getDialogId();
    if (cur === hit.msg.dialogId) {
      // R53-013: 同会话分支补齐代际校验 (范式对齐异会话链尾) — 发起后被更新的点击/Esc 取代
      // (selectGen +1) 则放弃跳转, 防旧链 jump 覆盖新链选中目标 (同会话不 select, 无回滚风险)
      if (gen !== this.selectGen) {
        return Promise.resolve();
      }
      return History.getInstance().jumpToMessage(hit.msg.id);
    }
    // P0 打开链 (契约 §4.2): UiStore.openChat 唯一入口, 附带 messageId → HistoryPanel
    // 首屏完成后消费 jumpMessageId 跳消息; 下方 open+jumpToMessage 保留作串行等待链:
    // ① SearchResultOverlay.verifyJump 依赖"跳转已完成"再验证 (F09 串行范式) — 不等跳转
    //    会在锚点重载完成前查旧列表, 误报「未找到该消息」(全局搜索老消息必命中);
    // ② open 在途去重, 与 HistoryPanel 的打开共享同一首屏加载 (无并发双份请求);
    // ③ 双跳转幂等: HistoryPanel 消费 jumpMessageId 与这里 jumpToMessage 可能各触发一次,
    //    后跳者命中已加载窗口仅置 pendingJumpId+notify, 无重复锚点 RPC;
    // ④ Dialogs.select 仅作列表高亮 (同 select)
    UiStore.getInstance().openChat(hit.msg.dialogId, hit.msg.id, 'SearchOverlay.selectMsg');
    return History.getInstance().open(hit.msg.dialogId).then(() => {
      if (gen !== this.selectGen) {
        return Promise.resolve();   // 发起后已被更新的选择/Esc 取代: 放弃跳转 (防旧链回滚)
      }
      return History.getInstance().jumpToMessage(hit.msg.id).then(() => {
        if (gen !== this.selectGen) return;   // 跳转期间又被取代: 放弃 select (防回滚)
        Dialogs.getInstance().select(hit.msg.dialogId);
      });
    }).catch(() => {
      // open 永不 reject (loadFirstPage 内部全 catch 兜底, 失败语义内化于 History): catch 防御性保留, 面板已收起跳转静默放弃
    });
  }

  /** R52 006: 空态建议关键词 (spec §14, ui-design-spec.md:430「搜索无结果: 未找到结果 + 建议关键词」):
   *  取最近搜索历史作建议 (排除当前词, 至多 3 个); 无历史返回空 (保持纯文本空态) */
  private suggestionKeywords(): string[] {
    const q: string = this.query.trim();
    const out: string[] = [];
    for (const h of AppConfig.getInstance().searchHistory) {
      if (h !== q && out.length < 3) {
        out.push(h);
      }
    }
    return out;
  }

  /** R52 006: 空态建议关键词 chips (无结果且非搜索中时渲染; 点击即搜; 无建议不渲染)。
   *  @Builder 内不支持赋值语句 → 建议列表经 suggestionKeywords() 方法内联获取 */
  @Builder
  suggestionChips() {
    if (!this.searching && this.results.length === 0 && this.msgHits.length === 0
      && this.query.trim().length > 0) {
      Column() {
        Text(rs('search_suggestion', '建议关键词'))
          .fontSize(11)
          .fontColor($r('app.color.pc_text_hint'))
          .width('100%')
          .padding({ left: 14, top: 6 })
        Row({ space: 6 }) {
          ForEach(this.suggestionKeywords(), (s: string) => {
            Text(s)
              .fontSize(12)
              .fontColor($r('app.color.pc_text_secondary'))
              .padding({ left: 12, right: 12, top: 4, bottom: 4 })
              .borderRadius(12)
              .backgroundColor($r('app.color.pc_hover'))
              .onClick(() => { this.searchHistoryItem(s); })
              .accessibilityText(rs('search_suggestion', '建议关键词') + ' ' + s)
          }, (s: string) => s)
        }
        .width('100%')
        .padding({ left: 10, right: 10, top: 8, bottom: 10 })
      }
    }
  }

  build() {
    // Stack 固定 48 高: 浮层改用 position 锚定 (脱离布局流), 否则浮层展开把 Stack
    // 撑高到 ~456vp, 外层 48vp 居中容器会把输入框顶出窗口顶部 (P0)
    Stack({ alignContent: Alignment.Top }) {
      // R52 006: text 改 $$ 双向绑定 — 程序化清空 (dismissSearch/select/selectMsg 置 query='')
      // 不再依赖 text 参数随刷新应用 (官方文档提示该场景可能异常), 经绑定直接同步输入框;
      // onChange 实时绑定保持 (用户输入 → query 更新 → onQuery 防抖搜索)
      TextInput({ placeholder: $r('app.string.search_hint'), text: $$this.query })
        .id('globalSearchInput')
        .focusable(true)
        .width('100%')
        .height(36)
        .fontSize(14)
        .backgroundColor($r('app.color.pc_bg'))
        .borderRadius(10)
        .padding({ left: 12, right: 12 })
        .onFocus(() => {
          this.focused = true;
          // 同 onFocusTick: 点击输入框重新聚焦时回读搜索历史 (设置面板清空后同步内存态)
          this.history = AppConfig.getInstance().searchHistory;
        })
        .onBlur(() => {
          this.focused = false;
          // R52 006: 失焦清理修饰键 (失焦后修饰键 Up 可能不送达, 防跨焦点残留, Composer 同款)
          this.keyMods.clear();
        })
        // R52 006: Ctrl+Shift+↑/↓ 键盘结果导航 (spec §19; 修饰键跟踪/消费语义见 onInputKey)
        .onKeyEvent((event: KeyEvent) => {
          return this.onInputKey(event);
        })
        .onChange((v: string) => {
          this.onQuery(v);
        })
        // R29 47-7: 回车提交 → 调试码拦截 (debugmode/crashplease/unpacklog, 见 onSubmitQuery)
        .onSubmit(() => {
          this.onSubmitQuery();
        })

      // F20: 浮层打开期间覆盖会话列表区的透明点击层 — 点击列表任意处收起搜索
      // (dismissSearch 同 Esc/选中结果路径; 等价"会话列表检测浮层打开调 dismissSearch",
      //  本文件内实现, 不越界改 DialogsScreen)。HitTestMode.Transparent 不拦截下层:
      // 点会话行/归档条原动作照常生效, 一次点击完成"开会话+收起搜索" (MediaViewer 透明点击层同款)。
      // 声明在结果浮层之前 (后声明置顶): 浮层内容 (结果行/筛选 chips/加载更多) 默认 Block 拦截,
      // 不受本层影响; 仅浮层可见时渲染 (dismissed 后消失, 防隐形遮罩吞列表点击);
      // y:42 起不与输入框/顶栏按钮重叠
      if (this.focused && (this.showResults || this.searching || this.hashtagMode
        || (this.query.trim().length === 0 && this.history.length > 0)) && !this.dismissed) {
        Column()
          .width('100%')
          .height(this.winHeight)
          .position({ y: 42 })
          .hitTestBehavior(HitTestMode.Transparent)
          .onClick(() => { this.dismissSearch(); })
          .accessibilityText(rs('a11y_close', '关闭'))
      }

      // 结果浮层: 搜索中 > 搜索历史 (空输入时, 仅聚焦后展开, 避免一进界面即遮挡会话列表)
      // F20: 外层加 focused 守卫 — 输入框失焦 (点其他输入框/可获焦组件) 时同步收起结果浮层,
      // 与历史分支同款守卫 (ArkUI 点击不可获焦区域默认不失焦, 主收起路径为上方透明点击层)
      // R19 修复: 外层条件不含历史浮层分支 — 若含, 空输入+有历史时外层 if 恒真且 if 块内
      // hashtag/结果分支均不匹配 → else-if 历史浮层永不可达 (历史列表永远不显示)
      if (this.focused && (this.showResults || this.searching || this.hashtagMode) && !this.dismissed) {
        Column() {
          if (this.hashtagMode) {
            // PC_35 hashtag 补全: 输入 # 开头时显示最近 hashtag 建议 (点击填入并搜索)
            if (this.hashtags.length > 0) {
              List() {
                ForEach(this.hashtags, (tag: string) => {
                  ListItem() {
                    Row() {
                      Text('#' + tag)
                        .fontSize(13)
                        .fontColor($r('app.color.pc_accent'))
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                    }
                    .width('100%')
                    .height(36)
                    .padding({ left: 12, right: 12 })
                    .onClick(() => { this.pickHashtag(tag); })
                  }
                }, (tag: string) => tag)
              }
              .width('100%')
              // 与其余浮层分支同款 winHeight 封顶 (矮窗口/分屏防底部出屏)
              .height(Math.min(180, this.hashtags.length * 36, this.winHeight - 42))
              .scrollBar(BarState.Off)
            } else if (this.searching) {
              Text(rs('searching', '搜索中…'))
                .fontSize(12)
                .fontColor($r('app.color.pc_text_hint'))
                .width('100%')
                .height(36)
                .textAlign(TextAlign.Center)
            } else if (this.query.trim().length === 1) {
              // 13-9 空态引导: 裸 '#' 走 getSearchedForTags (tl:11807) 拉最近搜索过的 tag,
              // 无历史时给出引导文案而非误导性的"无匹配" (tdesktop 空历史仅提示不报错)
              Text(rs('hashtag_empty_hint', '暂无最近搜索的话题，输入 #标签 开始搜索'))
                .fontSize(12)
                .fontColor($r('app.color.pc_text_hint'))
                .width('100%')
                .height(36)
                .textAlign(TextAlign.Center)
            } else {
              Text(rs('hashtag_no_match', '无匹配的 hashtag'))
                .fontSize(12)
                .fontColor($r('app.color.pc_text_hint'))
                .width('100%')
                .height(36)
                .textAlign(TextAlign.Center)
            }
          } else if (this.query.trim().length > 0) {
            // PC SearchIn 方向行: 全部(会话+消息) ↔ 帖子(公开频道帖子, tdesktop PublicPosts Tab 语义)
            Row({ space: 6 }) {
              Text(rs('all', '全部'))
                .fontSize(12)
                .fontColor(!this.postsMode ? $r('app.color.pc_selected_text') : $r('app.color.pc_text_secondary'))
                .padding({ left: 12, right: 12, top: 4, bottom: 4 })
                .borderRadius(12)
                .backgroundColor(!this.postsMode ? $r('app.color.pc_accent') : $r('app.color.pc_hover'))
                .onClick(() => { this.onDirection(false); })
                .accessibilityText(rs('all', '全部'))
              Text(rs('posts_tab', '帖子'))
                .fontSize(12)
                .fontColor(this.postsMode ? $r('app.color.pc_selected_text') : $r('app.color.pc_text_secondary'))
                .padding({ left: 12, right: 12, top: 4, bottom: 4 })
                .borderRadius(12)
                .backgroundColor(this.postsMode ? $r('app.color.pc_accent') : $r('app.color.pc_hover'))
                .onClick(() => { this.onDirection(true); })
                .accessibilityText(rs('posts_tab', '帖子'))
            }
            .width('100%')
            .height(32)
            .padding({ left: 10, right: 10 })
            .border({ width: { bottom: 1 }, color: $r('app.color.pc_divider') })

            // PC_34 筛选行: 消息类型 chips (全部/私聊/群组/频道, ChatSearchPanel:408 同款样式) + 归档开关;
            // 帖子方向无会话/类型语义, 隐藏 (PC 同款: PublicPosts 页无类型筛选)
            if (!this.postsMode) {
              Row() {
                Row({ space: 6 }) {
                  ForEach(SearchOverlay.CHAT_TYPE_KEYS, (key: string, idx: number) => {
                    Text(this.chatTypeLabel(idx))
                      .fontSize(12)
                      .fontColor(this.chatTypeFilter === SearchOverlay.CHAT_TYPE_FILTERS[idx] ? $r('app.color.pc_selected_text') : $r('app.color.pc_text_secondary'))
                      .padding({ left: 12, right: 12, top: 4, bottom: 4 })
                      .borderRadius(12)
                      .backgroundColor(this.chatTypeFilter === SearchOverlay.CHAT_TYPE_FILTERS[idx] ? $r('app.color.pc_accent') : $r('app.color.pc_hover'))
                      .onClick(() => { this.onChatTypeFilter(SearchOverlay.CHAT_TYPE_FILTERS[idx]); })
                      .accessibilityText(this.chatTypeLabel(idx))
                  }, (key: string, idx: number) => String(idx) + key)
                }
                .layoutWeight(1)
                Text(rs('archive', '归档'))
                  .fontSize(12)
                  .fontColor(this.archiveOnly ? $r('app.color.pc_selected_text') : $r('app.color.pc_text_secondary'))
                  .padding({ left: 12, right: 12, top: 4, bottom: 4 })
                  .borderRadius(12)
                  .backgroundColor(this.archiveOnly ? $r('app.color.pc_accent') : $r('app.color.pc_hover'))
                  .onClick(() => { this.onArchiveToggle(!this.archiveOnly); })
                  .accessibilityText(rs('archive', '归档'))
              }
              .width('100%')
              .height(32)
              .padding({ left: 10, right: 10 })
              .border({ width: { bottom: 1 }, color: $r('app.color.pc_divider') })
            }

            if (this.postsMode) {
              // PC_37 帖子结果区 (独立渲染, SearchResultOverlay 为常规消息行语义不适用):
              // 四态: 搜索中 / 额度用尽 / 无结果 / 结果列表 (标题=频道名, 命中词高亮)
              if (this.searching) {
                Text(rs('searching', '搜索中…'))
                  .fontSize(12)
                  .fontColor($r('app.color.pc_text_hint'))
                  .width('100%')
                  .height(36)
                  .textAlign(TextAlign.Center)
              } else if (this.postsLimitExceeded) {
                Text(rs('posts_limit_exceeded', '今日免费帖子搜索次数已用完，明日将恢复'))
                  .fontSize(12)
                  .fontColor($r('app.color.pc_text_hint'))
                  .width('100%')
                  .padding(14)
                  .textAlign(TextAlign.Center)
              } else if (this.msgHits.length === 0) {
                Column() {
                  Text(rs('posts_no_match', '未找到相关帖子'))
                    .fontSize(12)
                    .fontColor($r('app.color.pc_text_hint'))
                    .width('100%')
                    .height(36)
                    .textAlign(TextAlign.Center)
                  // R52 006: 空态建议关键词 (spec §14 :430; 取最近搜索历史, 点击即搜)
                  this.suggestionChips()
                }
                .width('100%')
              } else {
                // R38 FIX-05: Scroll+Column+ForEach → List+LazyForEach (长列表虚拟化)。
                // 官方文档核实: 仅 List/ListItemGroup/Grid/Swiper/WaterFlow 支持数据懒加载,
                // Scroll 内 LazyForEach 仍一次性加载全部数据 (无虚拟化收益), 故必须换 List;
                // 表头静态 ListItem + LazyForEach 为 List 标准组合 (每次迭代仅一个根组件 ListItem)。
                List() {
                  ListItem() {
                    Text(rs('posts_tab', '帖子'))
                      .fontSize(11)
                      .fontColor($r('app.color.pc_text_hint'))
                      .width('100%')
                      .padding({ left: 14, top: 8, bottom: 4 })
                  }
                  // key 生成器: 'post_' 类型前缀 + dialogId + '_' + msgId — 稳定唯一
                  // (消息身份派生, 非索引; 索引键在追加/删除时错位复用, 官方反例);
                  // 列表键唯一性由 dedupMsgHits 保证, 数字拼接无分隔符歧义
                  LazyForEach(this.postHits, (hit: MsgHit, index: number) => {
                    ListItem() {
                      Row() {
                        Column() {
                          Row() {
                            Text(hit.chatTitle.length > 0 ? hit.chatTitle : rs('public_channel', '公开频道'))
                              .fontSize(11)
                              .fontColor($r('app.color.pc_accent'))
                              .maxLines(1)
                              .textOverflow({ overflow: TextOverflow.Ellipsis })
                            Blank()
                            Text(formatClock(hit.msg.date))
                              .fontSize(10)
                              .fontColor($r('app.color.pc_text_hint'))
                          }
                          .width('100%')
                          Text() {
                            ForEach(this.postPreviewParts(hit), (p: PostPreviewPart) => {
                              Span(p.text)
                                .fontColor(p.hit ? $r('app.color.pc_accent') : $r('app.color.pc_text'))
                                .fontWeight(p.hit ? FontWeight.Medium : FontWeight.Normal)
                            }, (p: PostPreviewPart) => p.text + String(p.hit))
                          }
                          .fontSize(13)
                          .maxLines(1)
                          .textOverflow({ overflow: TextOverflow.Ellipsis })
                          .width('100%')
                          .margin({ top: 2 })
                        }
                        .layoutWeight(1)
                        .alignItems(HorizontalAlign.Start)
                      }
                      .width('100%')
                      .height(48)
                      .padding({ left: 14, right: 12 })
                      // R52 006: 键盘导航选中高亮 (navIndex 含于行键 → 游标移动时选中行重建)
                      .backgroundColor(this.navIndex === index ? $r('app.color.pc_hover') : Color.Transparent)
                      .onClick(() => { this.selectMsg(hit); })
                      // R40 FIX-06: 可点行无障碍文案 (复用 posts_tab/public_channel key, 对齐
                      // SearchResultOverlay R39 FIX-09 消息行风格: 语义前缀 + 标题 + 时间 + 预览;
                      // 标题空时回退 public_channel, 与可见文案 :1057 同款回退)
                      .accessibilityText(rs('posts_tab', '帖子') + ' ' + (hit.chatTitle.length > 0
                        ? hit.chatTitle : rs('public_channel', '公开频道')) + ' ' + formatClock(hit.msg.date)
                        + ' ' + this.postPreview(hit))
                    }
                  }, (hit: MsgHit, index: number) => 'post_' + hit.msg.dialogId + '_' + hit.msg.id
                    + '_' + String(this.navIndex === index))   // R52 006: 键含选中态 → 游标移动时选中行重建
                }
                .width('100%')
                // 方向行 32vp + 底栏 36vp + 顶部锚点 42vp 让出, 防止矮窗口下浮层底部出屏
                // (原式漏锚点 42vp 且底栏按 40vp 计, 列表触顶时浮层底部到 winHeight+38vp 出屏, 底栏不可达)
                .height(Math.min(this.msgHits.length * 48 + 28, this.winHeight - (this.showMoreRow() ? 36 : 0) - 32 - 42))
                .scrollBar(BarState.Off)
                // 可视区前后预加载缓冲 (官方长列表最佳实践: LazyForEach 配合 cachedCount)
                .cachedCount(8)
              }
            } else {
              SearchResultOverlay({
                results: this.results,
                msgHits: this.msgHits,
                query: this.query,
                // R52 X23: 键盘导航选中行索引镜像 (@Param @Monitor; 行高亮 + List 滚动跟随在子组件内,
                // 帖子模式高亮由父级 navIndex 直控, 常规模式经此参数透传 — F006 跨文件遗留项)
                selectedIndex: this.navIndex,
                searching: this.searching,
                // PC SearchIn 方向行 32vp + PC_34 筛选行 32vp + PC_35 底栏 40vp 让出, 防止矮窗口下浮层底部出屏
                winHeight: this.winHeight - (this.showMoreRow() ? 40 : 0) - 64,
                onSelect: (dlg: TGDialog) => { this.select(dlg); },
                onSelectMsg: (hit: MsgHit) => { return this.selectMsg(hit); }   // F09: return 跳转 promise, SearchResultOverlay 等待后自持验证
              })
              // R52 006: 空态建议关键词 (spec §14 :430) — SearchResultOverlay 的「无结果」纯文本
              // 下方挂建议 chips (父级追加, 不越界改 SearchResultOverlay; 内部守卫仅在无结果态渲染)
              this.suggestionChips()
            }
            // PC_35 全局消息分页底栏: 加载更多 (游标续拉) / 加载中 / 已全部加载 (计数)
            if (this.showMoreRow()) {
              Row() {
                if (this.loadingMore) {
                  Text(rs('loading', '加载中…'))
                    .fontSize(12)
                    .fontColor($r('app.color.pc_text_hint'))
                } else if (this.hasMore) {
                  Text(rs('load_more_count', '加载更多 (' + this.msgHits.length + '/' + this.totalCount + ')', this.msgHits.length, this.totalCount))
                    .fontSize(12)
                    .fontColor($r('app.color.pc_accent'))
                } else {
                  Text(this.showAllLabel(this.totalCount))
                    .fontSize(12)
                    .fontColor($r('app.color.pc_text_hint'))
                }
              }
              .width('100%')
              .height(36)
              .justifyContent(FlexAlign.Center)
              .border({ width: { top: 1 }, color: $r('app.color.pc_divider') })
              .onClick(() => { this.loadMore(); })
              .accessibilityText(rs('load_more', '加载更多'))
            }
          } else if (!this.dismissed && this.query.trim().length === 0 && this.history.length > 0 && this.focused) {
            // O-10 回归修复: else 分支补齐与 if 同款守卫 — 未聚焦/已收起 (dismissed)/空历史时
            // 不渲染历史浮层 (原无守卫 else 使 focused/dismissed 守卫全部失效:
            // 一进主界面即遮挡会话列表, 选择结果后浮层错误重展, dismissed 后点历史项结果被吞)
            SearchHistoryList({
              history: this.history,
              winHeight: this.winHeight,
              onPick: (q: string) => { this.searchHistoryItem(q); },
              onRemove: (q: string) => { this.removeHistoryItem(q); },
              onClear: () => { this.clearHistory(); }
            })
          }
        }
        .width('100%')
        .backgroundColor($r('app.color.pc_header'))
        .borderRadius(10)
        .shadow({ radius: 16, color: $r('app.color.pc_shadow'), offsetY: 6 })
        // position 锚定: 浮层不参与 Stack 尺寸计算, 向下展开不被 48vp 容器居中顶起
        .position({ y: 42 })
      }
    }
    .width('100%')
    .height(48)
    // L7: 捕获 Esc 收起搜索 — 焦点在搜索输入框/结果浮层内时按键先冒泡至此 (早于 MainWindow
    // 根 Stack 的 onGlobalKey), 消费返回 true 阻断全局 Esc 逐级关闭逻辑;
    // R52 006: onKeyEvent 回调返回 true 消费/阻断冒泡的语义自 API 15 起生效
    // (minSdk 22 无兼容风险, §4.3 批注规范)
    .onKeyEvent((event: KeyEvent) => {
      return this.onSearchKey(event);
    })
  }
}

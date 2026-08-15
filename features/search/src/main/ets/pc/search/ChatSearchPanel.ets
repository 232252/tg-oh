import { TDLibService, rs } from '@tgoh/core';
import { tdMessageToTGMessage } from '@tgoh/core';
import { TGMessage } from '@tgoh/core';
import { History, UiStore } from '@tgoh/core';
import { Dialogs } from '@tgoh/core';
import { SYM_ARROW_UP, SYM_ARROW_DOWN } from '@tgoh/uicomponents';
import { rsPlural } from '@tgoh/utils';
import { ChatSearchAdvanced } from './ChatSearchAdvanced';
import { ChatSearchResults } from './ChatSearchResults';

/**
 * 会话内消息搜索 (1:1 参照 Android ChatActivity 搜索模式)
 * 输入关键词 → searchChatMessages → 结果列表 → 点击跳转到该消息
 * 结果行命中词高亮 + ↑/↓ 上下条导航 (tdesktop 聊天内搜索)
 */
@ComponentV2
export struct ChatSearchPanel {
  @Param chatId: number = 0;
  @Param onClose: () => void = () => {};
  /** X16: 日期搜索入口标志 (Ctrl+D 快捷键; 挂载时展开高级筛选日期区 — 面板每次打开重建,
   *  aboutToAppear 经 ChatSearchAdvanced 一次性消费) */
  @Param focusDate: boolean = false;
  @Local query: string = '';
  @Local results: TGMessage[] = [];
  @Local searching: boolean = false;
  /** 当前定位结果序号 (-1=未定位) */
  @Local hitIndex: number = -1;
  /** 总命中数 (foundChatMessages.total_count, tl:3148; 近似值, 分页续拉时随页刷新) */
  @Local totalCount: number = 0;
  /** 加载更多进行中 (防重复触发) */
  @Local loadingMore: boolean = false;
  /** 是否还有更多结果 (由游标 next_from_message_id>0 驱动, tl:3148; 0=已全部加载) */
  @Local hasMore: boolean = false;
  /** 媒体筛选 tab 索引 (0=全部; 空 query + 非全部 = 媒体浏览模式) */
  @Local filterIdx: number = 0;
  /** 日期范围 (Unix 秒, 0=不限); 显示用 yyyy-mm-dd 字符串 */
  @Local fromDateStr: string = '';
  @Local toDateStr: string = '';
  /** 发送者筛选 (username 或 user_id; 空串=不限) */
  @Local senderInput: string = '';
  @Local senderId: number = 0;

  /** 筛选 tab → searchMessagesFilter* (tl:6185-6209) */
  private static readonly FILTERS: string[] = [
    'searchMessagesFilterEmpty',
    'searchMessagesFilterPhotoAndVideo',
    'searchMessagesFilterPhoto',
    'searchMessagesFilterVideo',
    'searchMessagesFilterDocument',
    'searchMessagesFilterUrl',
    'searchMessagesFilterAudio',
  ];
  /** 筛选 tab 文案 (资源 key 列表; @Builder 内不支持赋值, build 经 filterLabel 取词) */
  private static readonly FILTER_KEYS: string[] = [
    'all', 'filter_media', 'filter_photo', 'filter_video', 'filter_file', 'chatheader_link', 'filter_audio',
  ];

  /** 筛选 tab 文案取词 (FILTER_KEYS 与 FILTERS 下标一一对应) */
  private filterLabel(idx: number): string {
    const key: string = ChatSearchPanel.FILTER_KEYS[idx];
    if (key === 'all') return rs('all', '全部');
    if (key === 'filter_media') return rs('filter_media', '媒体');
    if (key === 'filter_photo') return rs('filter_photo', '图片');
    if (key === 'filter_video') return rs('filter_video', '视频');
    if (key === 'filter_file') return rs('filter_file', '文件');
    if (key === 'chatheader_link') return rs('chatheader_link', '链接');
    return rs('filter_audio', '音频');
  }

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

  private searchTimer: number = -1;
  /** 搜索请求序号: 旧请求返回时丢弃, 防止慢响应覆盖新结果 (竞态守卫) */
  private seq: number = 0;
  /** 分页游标: 上一页返回的 next_from_message_id (tl:3148), 0=无更多; 续拉时作为 from_message_id 传入 */
  private nextFromMessageId: number = 0;
  /** 最近一次实际执行的查询词 (loadMore 续拉守卫: 防抖窗口内词已变则等待新搜索) */
  private searchedQuery: string = '';
  /** 结果列表滚动控制器 (↑/↓ 导航时把高亮行滚入视野) */
  private listScroller: Scroller = new Scroller();
  /** 跳转代际: 点击结果时自增, 在途 open/jumpToMessage/验证回调校验放弃 (SearchOverlay.selectGen 同款) */
  private jumpGen: number = 0;
  /** 面板销毁守卫: 在途跳转验证回调不得再关面板/弹 toast (SearchResultOverlay.disposed 同款) */
  private disposed: boolean = false;

  // 面板打开即聚焦输入框 (PC 语义: Ctrl+F/Ctrl+D 打开即可直接输入, 免手动点击)
  aboutToAppear(): void {
    this.requestInputFocus();
  }

  /** 请求输入框键盘焦点 (SearchOverlay 'globalSearchInput' 同款; aboutToAppear 时组件
   *  尚未完成挂载, requestFocus 可能失败 → try/catch + 延迟重试兜底, 同 PCModal.requestRootFocus) */
  private requestInputFocus(): void {
    try {
      // 鸿蒙 API: UIContext.getFocusController().requestFocus(id) — 按组件 id 请求焦点
      // (API 12 起全局 focusControl 废弃, 改 UIContext 实例聚焦; 目标须先设 .id() 且 focusable)
      this.getUIContext().getFocusController().requestFocus('chatSearchInput');
    } catch (e) {
      setTimeout(() => {
        if (this.disposed) return;   // 面板已销毁, 不再取 UIContext
        try {
          this.getUIContext().getFocusController().requestFocus('chatSearchInput');
        } catch (e2) {
          // 仍失败则放弃 (用户点击输入框即可获焦)
        }
      }, 200);
    }
  }

  // 面板关闭时清理搜索防抖定时器
  aboutToDisappear(): void {
    this.disposed = true;
    if (this.searchTimer >= 0) {
      clearTimeout(this.searchTimer);
      this.searchTimer = -1;
    }
  }

  private onSearch(v: string): void {
    this.query = v;
    if (this.searchTimer >= 0) {
      clearTimeout(this.searchTimer);
      this.searchTimer = -1;   // 与 doSearch/aboutToDisappear 同款复位 (空查询分支直接 return, 防 stale id 残留)
    }
    const q: string = v.trim();
    if (q.length === 0 && this.filterIdx === 0) {
      this.seq++;   // 作废 in-flight 请求, 防止旧响应把已清空的结果重新填回
      this.results = [];
      this.hitIndex = -1;
      this.totalCount = 0;
      // 在途请求已被 seq 作废, 其 finally 不会复位搜索态, 这里必须手动复位, 否则 "搜索中…" 永久悬挂
      this.searching = false;
      // R9-10: 在途 loadMore 同被作废, 同步复位分页态 (与 onFilter 空查询分支同款)
      this.loadingMore = false;
      // 空查询复位分页游标 (doSearch 空查询守卫同款): 防媒体浏览/旧搜索残留 hasMore+游标,
      // 在空 query 态被空态续翻/loadMore 复用, 发出空 query RPC
      this.hasMore = false;
      this.nextFromMessageId = 0;
      return;
    }
    // 防抖 300ms (REFERENCE §3.5 搜索契约: 输入 300ms 防抖 + 请求带 seq 过期丢弃;
    // 对齐 SearchOverlay.onQuery 同款时序, 避免输入过程每字符请求风暴)
    this.searchTimer = setTimeout(() => {
      this.doSearch(q);
    }, 300) as number;
  }

  private async doSearch(q: string): Promise<void> {
    const s = ++this.seq;
    // 手动触发 (应用/查找/清除/tab 切换) 时取消 pending 防抖定时器, 避免重复请求
    if (this.searchTimer >= 0) {
      clearTimeout(this.searchTimer);
      this.searchTimer = -1;
    }
    // 空查询 + "全部" tab = 初始态 (媒体浏览 filterIdx>0 允许空查询): 中止并复位, 防无意义
    // 空 query RPC — onSearch/onSubmit/onFilter 已在上游守卫, 此处兜底 onSenderConfirm/
    // clearAdvanced 直达路径 (清空发送者/日期筛选后 query 可能为空); seq 已自增作废在途请求
    if (q.length === 0 && this.filterIdx === 0) {
      this.results = [];
      this.hitIndex = -1;
      this.totalCount = 0;
      this.hasMore = false;
      this.nextFromMessageId = 0;
      this.searching = false;
      this.loadingMore = false;
      return;
    }
    // P3 日期边界: 非法日期/起止倒置 → 提示并中止 (保留旧结果, 防"填了日期却没过滤"静默)
    const dateErr = this.validateDates();
    if (dateErr.length > 0) {
      // 鸿蒙 API: getPromptAction().showToast — 校验失败轻提示 (无返回值; 中止后手动复位
      // 搜索态, 见下)
      this.getUIContext().getPromptAction().showToast({ message: dateErr });
      // seq 已自增作废在途请求, 其 finally 不会复位搜索态 → 手动复位 (同 onSearch 空查询分支)
      this.searching = false;
      this.loadingMore = false;
      return;
    }
    this.searching = true;
    this.searchedQuery = q;
    // 分页: 新查询重置游标/续拉状态 (续拉状态在 loadMore 内维护)
    this.nextFromMessageId = 0;
    this.hasMore = false;
    this.loadingMore = false;
    try {
      // R52 X14: 收敛到 network 层 searchChatMessages 封装 (游标/topic_id 已参数化,
      // 载荷构造移入 TDLibService.ets:2818); 13-1 日期降级不变, 见封装注释
      const res = await TDLibService.getInstance().searchChatMessages(
        this.chatId, q, 30, ChatSearchPanel.FILTERS[this.filterIdx], this.senderId, 0, this.currentTopicId());
      if (s !== this.seq) return;   // 旧请求返回, 丢弃
      const msgs = res['messages'] as Record<string, Object>[] | undefined;
      const list: TGMessage[] = [];
      if (msgs) {
        for (const m of msgs) {
          // 13-1 日期降级: 客户端过滤已加载页 (服务端 total_count 含被过滤项, 见下)
          if (!this.inDateRange(m)) continue;
          list.push(tdMessageToTGMessage(m, this.chatId));
        }
      }
      this.results = list;
      // 消费 total_count + 分页游标 (tl:3148 foundChatMessages): next_from_message_id 0=无更多,
      // 由它驱动"加载更多"底栏 (解除首查 30 条截断, 不再以页长判断是否还有结果)
      this.nextFromMessageId = Number(res['next_from_message_id'] ?? 0);
      this.hasMore = this.nextFromMessageId > 0;
      const total = Number(res['total_count'] ?? 0);
      // 13-1 降级: 有日期筛选时服务端 total_count 含被过滤项, 以过滤后实数为准 (近似);
      // 无日期筛选时沿用服务端总数
      this.totalCount = (this.fromDateStr.length > 0 || this.toDateStr.length > 0)
        ? this.results.length
        : (total > this.results.length ? total : this.results.length);
      this.hitIndex = -1;
    } catch (e) {
      if (s !== this.seq) return;
      this.results = [];
      this.hitIndex = -1;
      this.totalCount = 0;
      this.hasMore = false;
      this.loadingMore = false;
    } finally {
      if (s === this.seq) {
        this.searching = false;
      }
    }
  }

  /** 当前话题 id (0=全会话): 仅当"搜索面板所属会话 == 正在显示会话"时有效
   *  (History.currentTopicId 随会话切换/重置归零); >0 时作为 topic_id 参数传入
   *  searchChatMessages 封装限定当前话题搜索 (载荷构造在 network 层,
   *  messageTopicThread{message_thread_id} 承载, tl:2983, TDLibService.ets:2818) */
  private currentTopicId(): number {
    const curDialog = History.getInstance().getDialogId();
    return curDialog === this.chatId ? History.getInstance().getCurrentTopicId() : 0;
  }

  /** 加载更多: 用上一页 next_from_message_id 游标续拉并追加, 解除首查 30 条截断。
   *  SearchOverlay PC_35 同款模式: 失败不推进游标, 底栏可重试 */
  private async loadMore(): Promise<void> {
    if (this.loadingMore || !this.hasMore || this.nextFromMessageId <= 0) return;
    // 查询词已变 (防抖窗口内) → 等待新搜索, 防止旧游标配新词续拉
    if (this.query.trim() !== this.searchedQuery) return;
    const s = this.seq;   // 沿用当前搜索序号: 词未变, 续拉同属当前搜索
    this.loadingMore = true;
    try {
      const res = await TDLibService.getInstance().searchChatMessages(
        this.chatId, this.searchedQuery, 30, ChatSearchPanel.FILTERS[this.filterIdx],
        this.senderId, this.nextFromMessageId, this.currentTopicId());
      if (s !== this.seq) return;   // 用户已发起新搜索, 丢弃续拉结果
      const msgs = res['messages'] as Record<string, Object>[] | undefined;
      const more: TGMessage[] = [];
      if (msgs) {
        for (const m of msgs) {
          // 13-1 日期降级: 续拉页同样客户端过滤
          if (!this.inDateRange(m)) continue;
          more.push(tdMessageToTGMessage(m, this.chatId));
        }
      }
      // 游标推进前先去重: 分页边界新消息插入可能跨页返回同一消息, 防重复行 (SearchOverlay.dedupMsgHits 同款)
      this.results = this.dedupResults(this.results.concat(more));
      // 游标推进: 0=已全部加载, 底栏切"已显示全部"
      this.nextFromMessageId = Number(res['next_from_message_id'] ?? 0);
      this.hasMore = this.nextFromMessageId > 0;
      // total_count 近似值随页刷新 (仅变大时更新, 防抖动);
      // 13-1 降级: 有日期筛选时服务端 total_count 含被过滤项, 不再采纳, 以过滤后实数为准
      if (this.fromDateStr.length === 0 && this.toDateStr.length === 0) {
        const total = Number(res['total_count'] ?? 0);
        if (total > this.totalCount) {
          this.totalCount = total;
        }
      } else if (this.results.length > this.totalCount) {
        this.totalCount = this.results.length;
      }
    } catch (e) {
      // 续拉失败: 游标未推进, 按钮可重试
    } finally {
      if (s === this.seq) {
        this.loadingMore = false;
      }
    }
  }

  /** 结果去重 (单会话按消息 id): from_message_id 游标续拉在新消息到达时可能跨页返回同一消息,
   *  SearchOverlay.dedupMsgHits 同款边界防护, 防 ForEach 重复键双行渲染 */
  private dedupResults(list: TGMessage[]): TGMessage[] {
    const seen: Set<number> = new Set<number>();
    const out: TGMessage[] = [];
    for (const m of list) {
      if (seen.has(m.id)) continue;
      seen.add(m.id);
      out.push(m);
    }
    return out;
  }

  /** yyyy-mm-dd → Unix 秒 (当天 00:00:00 本地); 空串/非法=0 */
  private toUnixStart(dateStr: string): number {
    if (dateStr.length === 0) return 0;
    const d = new Date(dateStr + 'T00:00:00');
    const t = d.getTime();
    return isNaN(t) ? 0 : Math.floor(t / 1000);
  }

  /** yyyy-mm-dd → Unix 秒 (当天 23:59:59 本地); 空串/非法=0 */
  private toUnixEnd(dateStr: string): number {
    if (dateStr.length === 0) return 0;
    const d = new Date(dateStr + 'T23:59:59');
    const t = d.getTime();
    return isNaN(t) ? 0 : Math.floor(t / 1000);
  }

  /** 13-1 日期降级: searchChatMessages 无 min_date/max_date (td_api.tl:11724) →
   *  客户端按消息 date 字段过滤 (服务端 UTC 秒 vs 本地时区换算的 UTC 秒, 语义对齐 tl:11735-11736)。
   *  仅精确过滤已加载页, 分页总数/游标不受影响 */
  private inDateRange(m: Record<string, Object>): boolean {
    const minDate: number = this.toUnixStart(this.fromDateStr);
    const maxDate: number = this.toUnixEnd(this.toDateStr);
    if (minDate <= 0 && maxDate <= 0) return true;
    const d = Number(m['date'] ?? 0);
    if (minDate > 0 && d < minDate) return false;
    if (maxDate > 0 && d > maxDate) return false;
    return true;
  }

  /** yyyy-mm-dd 严格校验 (P3 日期边界): 正则形态 + Date 回读比对。
   *  踩坑: 直接 new Date('2026-02-30T00:00:00') 会滚动到 3/2 而非判非法, '2026-8-9'/'2026/08/09'
   *  等非 ISO 形态返回 Invalid → 旧实现下非法输入静默退化为"不筛选" (用户无感知) */
  private isValidDateStr(s: string): boolean {
    if (!/^\d{4}-\d{2}-\d{2}$/.test(s)) return false;
    const d = new Date(s + 'T00:00:00');
    if (isNaN(d.getTime())) return false;
    const pad = (n: number): string => n < 10 ? '0' + String(n) : String(n);
    return (String(d.getFullYear()) + '-' + pad(d.getMonth() + 1) + '-' + pad(d.getDate())) === s;
  }

  /** 日期筛选入参校验: 非空日期必须严格 yyyy-mm-dd 且实际存在, 起止都填时 from 不得晚于 to。
   *  返回错误文案 (''=合法); 非法时 doSearch 提示并中止 (保留旧结果, 防静默退化为不筛选) */
  private validateDates(): string {
    const f: string = this.fromDateStr.trim();
    const t: string = this.toDateStr.trim();
    if ((f.length > 0 && !this.isValidDateStr(f)) || (t.length > 0 && !this.isValidDateStr(t))) {
      return rs('date_format_invalid', '日期格式无效，应为 yyyy-mm-dd');
    }
    if (f.length > 0 && t.length > 0 && this.toUnixStart(f) > this.toUnixEnd(t)) {
      return rs('date_range_invalid', '起始日期不能晚于结束日期');
    }
    return '';
  }

  /** 发送者输入确认 → searchPublicChat 解析 username → 取 user_id */
  private async onSenderConfirm(): Promise<void> {
    const input = this.senderInput.trim();
    if (input.length === 0) {
      this.senderId = 0;
      this.doSearch(this.query.trim());
      return;
    }
    // 纯数字 → 直接当 user_id
    const asNum = Number(input);
    if (!isNaN(asNum) && asNum > 0 && String(asNum) === input) {
      this.senderId = asNum;
      this.doSearch(this.query.trim());
      return;
    }
    // username → searchPublicChat 解析 (去掉 @ 前缀)
    const username = input.startsWith('@') ? input.substring(1) : input;
    try {
      const res = await TDLibService.getInstance().searchPublicChat(username);
      const uid = res['id'] as number | undefined;
      if (uid !== undefined && uid > 0) {
        this.senderId = uid;
        this.doSearch(this.query.trim());
      } else {
        // 解析失败: 保留原筛选条件并提示, 不再清空 senderId 后静默重搜 (防条件丢失)
        this.getUIContext().getPromptAction().showToast({ message: rs('user_not_found', '未找到该用户') });
      }
    } catch (e) {
      // 查找失败: 同上, 保留条件并提示
      this.getUIContext().getPromptAction().showToast({ message: rs('sender_find_failed', '查找失败') });
    }
  }

  /** 清除所有高级筛选 */
  private clearAdvanced(): void {
    this.fromDateStr = '';
    this.toDateStr = '';
    this.senderInput = '';
    this.senderId = 0;
    this.doSearch(this.query.trim());
  }

  /** 切换筛选 tab (非全部且空 query 时直接进入媒体浏览) */
  private onFilter(idx: number): void {
    if (this.filterIdx === idx) return;
    this.filterIdx = idx;
    this.results = [];
    this.hitIndex = -1;
    if (this.query.trim().length > 0 || idx > 0) {
      this.doSearch(this.query.trim());
    } else {
      // 空 query 切回"全部": 作废在途筛选请求并复位搜索态 (防旧 filter 结果回填显示在"全部"下)
      this.seq++;
      this.searching = false;
      this.totalCount = 0;
      // 在途 loadMore 同被作废, 其 finally 因 seq 不匹配不会复位, 这里手动复位防滞留至下次搜索
      this.loadingMore = false;
      // 同步复位分页游标 (doSearch 空查询守卫同款): 防媒体浏览残留 hasMore+游标在空 query
      // 态被空态续翻触发空 query RPC (loadMore 首检 loadingMore/hasMore/游标, 复位即拦截)
      this.hasMore = false;
      this.nextFromMessageId = 0;
    }
  }

  /** 点击结果: 滚动到该消息 (History.jumpToMessage 定位, 不在列表则按消息锚点重载窗口) */
  private jumpTo(m: TGMessage, index: number): void {
    const prev = this.hitIndex;   // 跳转失败回滚锚点
    this.hitIndex = index;
    const gen = ++this.jumpGen;   // 新点击取代在途跳转链 (旧链验证回调 gen 校验放弃)
    const cur = History.getInstance().getDialogId();
    if (cur === this.chatId) {
      // G04 兜底 (SearchResultOverlay.verifyJump 同款): jumpToMessage 内部全 catch 不 reject,
      // 失败不可感知 → 完成后再核对目标是否入窗; 成功才关面板 (原: 无条件立即关, 失败时
      // 面板已关、高亮停在不可达消息上), 失败回滚锚点 + toast 防静默
      History.getInstance().jumpToMessage(m.id).then(() => {
        this.verifyJump(m, index, prev, gen);
      });
    } else {
      // 搜索面板属于另一会话: P0 打开链 (契约 §4.2) — UiStore.openChat 唯一入口,
      // 附带 messageId → HistoryPanel 首屏完成后消费 jumpMessageId 跳消息
      // (SearchOverlay.selectMsg 同款范式); 下方 open+jumpToMessage 保留作串行等待链:
      // verifyJump 依赖"跳转已完成"再验证, open 在途去重与 HistoryPanel 共享首屏加载,
      // 双跳转幂等 (后跳者命中已加载窗口仅置 pendingJumpId+notify); Dialogs.select 仅作列表高亮
      UiStore.getInstance().openChat(this.chatId, m.id, 'ChatSearchPanel.jumpTo');
      History.getInstance().open(this.chatId).then(() => {
        History.getInstance().jumpToMessage(m.id).then(() => {
          this.verifyJump(m, index, prev, gen);
        });
      }).catch(() => {});
      Dialogs.getInstance().select(this.chatId);
    }
  }

  /** 跳转结果验证 (SearchResultOverlay.verifyJump 同款, G04 遗留): 目标消息不在加载窗口
   *  (已删除/会话不可达/网络失败) → 回滚高亮锚点 + toast 防静默; 入窗成功才关面板 */
  private verifyJump(m: TGMessage, index: number, prev: number, gen: number): void {
    if (this.disposed) return;   // 面板已销毁: 不再取 UIContext/弹 toast
    if (gen !== this.jumpGen) return;   // 已被更新的点击取代: 放弃 (防旧链误关面板/回滚)
    if (History.getInstance().getDialogId() !== this.chatId) return;   // 验证期间已切会话: 放弃
    const found: boolean = History.getInstance().getMessages().some((x: TGMessage): boolean => x.id === m.id);
    if (found) {
      this.onClose();   // 跳转成功后再关闭面板, 避免全屏遮罩挡住跳转结果
      return;
    }
    // 仅当高亮仍在本行时回滚, 防覆盖用户后续点击的锚点
    if (this.hitIndex === index) {
      this.hitIndex = prev;
    }
    // 鸿蒙 API: getPromptAction().showToast — 跳转失败轻提示 (目标消息不在加载窗口:
    // 已删除/会话不可达/网络失败; 无返回值, 官方语义; 网络失败时 History.jumpToMessage 内部
    // 已 toast jump_msg_failed, 此处与全局搜索 verifyJump 同款双提示, 可接受)
    this.getUIContext().getPromptAction().showToast({ message: rs('message_not_found', '未找到该消息') });
  }

  /** 定位到指定结果行: 同会话直接跳转, 异会话先 open 再跳 (失败回滚高亮锚点) */
  private gotoResult(index: number): void {
    const prev = this.hitIndex;   // 跳转失败回滚锚点
    const m = this.results[index];
    const cur = History.getInstance().getDialogId();
    if (cur === this.chatId) {
      History.getInstance().jumpToMessage(m.id);
      this.hitIndex = index;
    } else {
      // 同 jumpTo: P0 打开链 — UiStore.openChat 唯一入口附带 messageId (HistoryPanel
      // 首屏完成后消费 jumpMessageId 跳消息); open+jumpToMessage 保留作串行等待链
      // (与 HistoryPanel 打开共享首屏加载, 防双份加载); Dialogs.select 仅作列表高亮
      UiStore.getInstance().openChat(this.chatId, m.id, 'ChatSearchPanel.gotoResult');
      History.getInstance().open(this.chatId).then(() => {
        History.getInstance().jumpToMessage(m.id);
        this.hitIndex = index;
      }).catch(() => {
        // open 失败 (如无网络): 回滚高亮, 防定位标记停在未跳转的消息上
        this.hitIndex = prev;
      });
      Dialogs.getInstance().select(this.chatId);
    }
    // 高亮行滚入视野 (30 条结果时高亮常在屏外, ↑/↓ 变盲操作)
    this.listScroller.scrollToIndex(index, true);
  }

  /** 上/下一条导航 (越界不 % n 回绕: 下越界有下一页则续拉后定位新页首条, 无则停在边界) */
  private async navigate(delta: number): Promise<void> {
    if (this.results.length === 0) return;
    const n = this.results.length;
    if (this.hitIndex < 0) {
      // 未定位: 直接定位到首条/末条
      this.gotoResult(delta > 0 ? 0 : n - 1);
      return;
    }
    const next = this.hitIndex + delta;
    if (next >= 0 && next < n) {
      this.gotoResult(next);
      return;
    }
    // 越界: 上越界无上一页可拉、下越界无更多 → 停在边界 (首/尾), 不回绕;
    // 下越界且还有下一页 → 续拉成功后定位到新页首条, 续拉失败或查询已变则停在边界
    if (next >= n && this.hasMore) {
      await this.loadMore();
      // 续拉成功 (结果增长) 且锚点未变才定位; 词已变时 hitIndex 已被复位, 不会误跳
      if (this.hitIndex === n - 1 && this.results.length > n) {
        this.gotoResult(n);
      }
    }
  }

  build() {
    Column() {
      // 顶栏
      Row() {
        Text('‹')
          .fontSize(20)
          .fontColor($r('app.color.pc_accent'))
          .width(36)
          .onClick(() => { this.onClose(); })
          .accessibilityText(rs('back', '返回'))
        // text 改 $$ 双向绑定 (SearchOverlay 'globalSearchInput' 同款): 程序化清空 (✕ 按钮
        // onSearch('') 置 query='') 不再依赖 text 参数随刷新应用 (官方文档提示该场景可能异常),
        // 经绑定直接同步输入框, 防清空后旧词残留
        TextInput({ placeholder: rs('search_in_chat', '搜索此会话…'), text: $$this.query })
          .id('chatSearchInput')
          .layoutWeight(1)
          .height(36)
          .fontSize(14)
          .backgroundColor($r('app.color.pc_bg'))
          .borderRadius(8)
          .onChange((v: string) => { this.onSearch(v); })
          // 回车立即搜索 (tdesktop/Android 语义), 绕过防抖
          .onSubmit(() => {
            if (this.query.trim().length === 0 && this.filterIdx === 0) return;
            this.doSearch(this.query.trim());
          })
        // 清空按钮: 有输入时显示, 点击清空搜索词恢复全部结果 (filterIdx=0 复位初始态;
        // 媒体浏览模式 filterIdx>0 时走 onSearch 空串分支重搜 = 恢复全部媒体)
        if (this.query.length > 0) {
          Text('✕')
            .fontSize(13)
            .fontColor($r('app.color.pc_text_hint'))
            .width(28)
            .textAlign(TextAlign.Center)
            .onClick(() => { this.onSearch(''); })
            .accessibilityText(rs('clear_search', '清空搜索'))
        }
        // 上一条/下一条导航
        if (this.results.length > 0) {
          Row() {
            SymbolGlyph(SYM_ARROW_UP)
              .fontSize(16)
              .fontColor([$r('app.color.pc_accent')])
          }
          .width(32)
          .height(32)
          .justifyContent(FlexAlign.Center)
          .onClick(() => { this.navigate(-1); })
          .accessibilityText(rs('search_prev', '上一条'))
          Row() {
            SymbolGlyph(SYM_ARROW_DOWN)
              .fontSize(16)
              .fontColor([$r('app.color.pc_accent')])
          }
          .width(32)
          .height(32)
          .justifyContent(FlexAlign.Center)
          .onClick(() => { this.navigate(1); })
          .accessibilityText(rs('search_next', '下一条'))
          // R1-C45 (triage-06): 未定位 (hitIndex<0) 显示 "0/N" — 原 "1/N" 误导为已定位第 1 条
          Text((this.hitIndex < 0 ? 0 : this.hitIndex + 1) + '/' + String(this.totalCount > 0 ? this.totalCount : this.results.length))
            .fontSize(11)
            .fontColor($r('app.color.pc_text_hint'))
            .margin({ right: 4 })
        }
      }
      .width('100%')
      .height(48)
      .padding({ left: 8, right: 12 })
      // 毛玻璃顶栏 (半透明底 + COMPONENT_THIN 材质)
      .backgroundColor($r('app.color.pc_header_glass'))
      .backgroundBlurStyle(BlurStyle.COMPONENT_THIN)

      // 媒体类型筛选 chips (全部/媒体/图片/视频/文件/链接/音频)
      Scroll() {
        Row({ space: 6 }) {
          ForEach(ChatSearchPanel.FILTER_KEYS, (key: string, idx: number) => {
            Text(this.filterLabel(idx))
              .fontSize(12)
              .fontColor(this.filterIdx === idx ? $r('app.color.pc_selected_text') : $r('app.color.pc_text_secondary'))
              .padding({ left: 12, right: 12, top: 4, bottom: 4 })
              .borderRadius(12)
              .backgroundColor(this.filterIdx === idx ? $r('app.color.pc_accent') : $r('app.color.pc_hover'))
              .onClick(() => { this.onFilter(idx); })
              // 筛选 chips 无障碍文案 (对齐 SearchOverlay 聊天类型 chips :993 风格)
              .accessibilityText(this.filterLabel(idx))
          }, (key: string, idx: number) => String(idx) + key)
        }
        .padding({ left: 10, right: 10 })
        .height('100%')
      }
      .scrollable(ScrollDirection.Horizontal)
      .width('100%')
      .height(32)
      .backgroundColor($r('app.color.pc_header'))
      .border({ width: { bottom: 1 }, color: $r('app.color.pc_divider') })

      // 高级筛选 (日期/发送者: 展开条 + 面板)
      ChatSearchAdvanced({
        initialExpanded: this.focusDate,
        fromDateStr: this.fromDateStr,
        toDateStr: this.toDateStr,
        senderInput: this.senderInput,
        senderId: this.senderId,
        onFromDateChange: (v: string) => { this.fromDateStr = v; },
        onToDateChange: (v: string) => { this.toDateStr = v; },
        onSenderChange: (v: string) => { this.senderInput = v; },
        onApply: () => { this.doSearch(this.query.trim()); },
        onSenderConfirm: () => { this.onSenderConfirm(); },
        onClear: () => { this.clearAdvanced(); }
      })
      // 13-3 终态: 按日期跳转已由 HistoryPanel 落地 (日期悬浮条 → MediaJumpCalendar →
      // getChatHistory 定位, FIX-13-3b), 此处仅保留文本日期输入做范围筛选 (13-1 客户端过滤);
      // TDLib searchChatMessages 无 min_date/max_date 字段 (td_api.tl:11724) →
      // 日期筛选为本地近似过滤, 仅精确过滤已加载页 (分页总数/游标不受影响);
      // 仅在日期筛选激活时提示, 用户输入/应用日期时即出现
      if (this.fromDateStr.length > 0 || this.toDateStr.length > 0) {
        Text(rs('date_filter_local', '日期为本地近似过滤（TDLib 接口不支持日期参数，仅过滤已加载结果）'))
          .fontSize(10)
          .fontColor($r('app.color.pc_text_hint'))
          .width('100%')
          .padding({ left: 14, right: 14, top: 2, bottom: 4 })
      }

      // 结果列表 (搜索中/空输入提示/无结果/命中高亮) + 分页底栏 (游标续拉解除 30 条截断)
      Column() {
        ChatSearchResults({
          results: this.results,
          query: this.query,
          searching: this.searching,
          filterIdx: this.filterIdx,
          hitIndex: this.hitIndex,
          listScroller: this.listScroller,
          // 13-1 日期降级: 首屏可能被客户端过滤全滤 (results=0 但 hasMore), 空态经此续翻
          hasMore: this.hasMore,
          onLoadMore: () => { this.loadMore(); },
          onJump: (m: TGMessage, index: number) => { this.jumpTo(m, index); }
        })
        // 分页底栏: 加载更多 (游标续拉) / 加载中 / 已显示全部 (SearchOverlay PC_35 同款)
        if (this.results.length > 0 && !this.searching) {
          Row() {
            if (this.loadingMore) {
              Text(rs('loading', '加载中…'))
                .fontSize(12)
                .fontColor($r('app.color.pc_text_hint'))
            } else if (this.hasMore) {
              Text(rs('load_more_count', '加载更多 (' + this.results.length + '/' + this.totalCount + ')', this.results.length, this.totalCount))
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
        }
      }
      .width('100%')
      .layoutWeight(1)
    }
    .width('100%')
    .height('100%')
    .backgroundColor($r('app.color.pc_header'))
  }
}

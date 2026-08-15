import { TGPoll, rs } from '@tgoh/core';
import { ChatFacade } from '@tgoh/core';
import { TDLibService } from '@tgoh/core';
import { History } from '@tgoh/core';
import { AppConfig } from '@tgoh/core';
import { avatarColor } from '@tgoh/uicomponents';

/**
 * 投票者列表页 + 投票统计图面板 (FIX-16b: 16-4/16-6/16-2 部分)。
 *
 * 两个 tab:
 * - 「投票者」: 按选项分页拉取完整投票者列表 (getPollVoters offset/limit 分页, 每页 100,
 *   替换原 TGPollController.showVoters 的 toast 前 8 名), 行含头像 + 显示名 + 投票日期
 *   (pollVoter.date); 匿名投票无投票者数据 (面板内兜底提示, 入口已在 TGPollBubble 隐藏)。
 * - 「统计」: getPollVoteStatistics → pollVoteStatistics.vote_graph (StatisticalGraph 三子类
 *   statisticalGraphData/statisticalGraphAsync/statisticalGraphError, td_api.h:31945-31995) →
 *   json_data (telegram-charts 列格式) 解析为 (时间, 票数) 序列 → Canvas 简化柱状图;
 *   async 图经 getStatisticalGraph(chat_id, token, x=0) 补取一次。
 *
 * 入口: 气泡结果视图点击某选项 → 本面板 (聊天头部/气泡宿主经 PCOverlay 打开, 联动接线见报告);
 * 初始选项索引 initialOptionIdx 对应点击的选项。面板自取 getMessage 解析 messagePoll
 * (选项/总数/匿名/can_add_option 权威数据), poll prop 仅作元数据兜底。
 *
 * TDLib 载荷核对:
 * - getPollVoters(chat_id, message_id, option_id:int32 索引, offset, limit) → pollVoters
 *   {total_count, voters: pollVoter[]{voter_id:MessageSender, date}} (td_api.h:51693-51714/25042-25058)
 * - getPollVoteStatistics(chat_id, message_id, is_dark) → pollVoteStatistics{vote_graph} (td_api.h:51670-51689)
 * - getStatisticalGraph(chat_id, token, x) → StatisticalGraph (td_api.h:52710-52729)
 * - addPollOption(chat_id, message_id, option:inputPollOption) → ok (td_api.h:41792-41811);
 *   inputPollOption{text:formattedText, media 可空} (td_api.h:15080-15096) — TDLibService 未封装,
 *   走公共 send (与 ReactionListPanel.deleteMessageReactionsFromSender 同模式), 封装为导出函数
 *   供气泡侧 "+ 添加选项" 入口 (联动) 与本面板共用。
 */
@ComponentV2
export struct PollVotersPanel {
  @Param chatId: number = 0;
  @Param messageId: number = 0;
  /** 调用方气泡持有的投票模型 (undefined → 面板自取消息); 仅作 getMessage 失败时元数据兜底,
   *  列表/统计均走 TDLib 直查, 不以本模型为权威 */
  @Param poll: TGPoll | undefined = undefined;
  /** 初始选中选项索引 (气泡点击某选项进入时传入) */
  @Param initialOptionIdx: number = 0;
  /** 初始 tab: 'voters' 投票者列表 / 'stats' 统计图 */
  @Param initialTab: string = 'voters';
  @Param onClose: () => void = () => {};

  // ===== 消息元数据 (getMessage → messagePoll.poll, 权威数据; poll prop 兜底) =====
  /** 投票问题 (messagePoll.poll.question formattedText 的 text; 空 → 顶栏回退 '投票') */
  @Local question: string = '';
  @Local options: PollOptionMeta[] = [];
  @Local totalVoters: number = 0;
  @Local isAnonymous: boolean = false;
  @Local isClosed: boolean = false;
  /** messagePoll.can_add_option (td_api.h:19049): "+ 添加选项" 入口显隐的权威判定
   *  (创建侧 allow_adding_options 开放后服务端回灌此标志; 关闭/不可加时恒 false) */
  @Local canAddOption: boolean = false;

  // ===== tab 状态 =====
  @Local activeTab: string = 'voters';
  @Local activeOptionIdx: number = 0;

  // ===== 投票者列表 =====
  /** LazyForEach 数据源 (大投票者列表只渲染可视区, 同 ReactionListPanel/ReactionDataSource 模式) */
  private ds: PollVotersDataSource = new PollVotersDataSource();
  @Local voters: PollVoterRow[] = [];
  /** 服务端权威总数 (pollVoters.total_count) */
  @Local votersTotal: number = 0;
  @Local votersLoading: boolean = false;
  /** 首屏加载失败标志 (失败显示占位提示而非误导性空列表) */
  @Local votersFailed: boolean = false;
  /** 分页游标: 当前已加载条数 (getPollVoters 的 offset 语义, 加载更多 = 从已加载数偏移;
   *  服务端无显式 next 标志, 以「返回条数 == limit」且未达 total_count 判定续拉) */
  private votersOffset: number = 0;
  private loadingMore: boolean = false;
  /** 加载请求序号: 防 in-flight 回调覆盖新选项/新请求的竞态 (同 ReactionListPanel.reqSeq) */
  private reqSeq: number = 0;
  /** 各选项已加载缓存 (切换选项保留分页状态, 同 ReactionListPanel tab 缓存) */
  private cacheVoters: Map<number, PollVoterRow[]> = new Map<number, PollVoterRow[]>();
  private cacheTotal: Map<number, number> = new Map<number, number>();
  private cacheOffset: Map<number, number> = new Map<number, number>();

  // ===== 统计图 =====
  @Local statsLoading: boolean = false;
  @Local statsError: string = '';
  @Local statsPoints: PollChartPt[] = [];
  /** 统计图 Canvas 上下文 (antialias 开启; ChatStatsPanel 同款) */
  private statsCtx: CanvasRenderingContext2D = new CanvasRenderingContext2D(new RenderingContextSettings(true));
  /** Canvas onReady 已触发标志: 数据晚到时已就绪 → 直接重绘 (onReady 仅触发一次) */
  private statsCanvasReady: boolean = false;

  // ===== "+ 添加选项" (16-2 部分: addPollOption) =====
  @Local addMode: boolean = false;
  @Local addText: string = '';
  private addSending: boolean = false;

  /** 会话投票者伪 id 偏移 (同 ReactionListPanel 约定): 伪 id = chat_id - OFFSET 恒负,
   *  与正的用户 id 不冲突 (TDLib 用户 id 恒正, 群/频道 chat_id 可正可负但 |chat_id| < OFFSET) */
  private static readonly CHAT_PSEUDO_OFFSET: number = 1000000000000;

  aboutToAppear(): void {
    this.activeTab = this.initialTab;
    this.activeOptionIdx = this.initialOptionIdx;
    // 并行: 消息元数据 (选项/总数/匿名/可加项) + 首屏 (投票者列表或统计图)
    this.loadMeta();
    if (this.initialTab === 'voters') {
      this.loadVotersFirst();
    } else {
      this.loadStats();
    }
  }

  aboutToDisappear(): void {
    // 作废在途加载请求 (同 ReactionListPanel: 防组件销毁后回调仍写 @State)
    this.reqSeq++;
  }

  // ==================== 消息元数据 ====================

  /** 拉 getMessage 解析 messagePoll 权威元数据 (选项文本/票数/总数/匿名/关闭/可加项);
   *  失败回退 poll prop (仅作显示兜底, 列表/统计仍直查 TDLib) */
  private async loadMeta(): Promise<void> {
    try {
      const msg = await TDLibService.getInstance().getMessage(this.chatId, this.messageId);
      const content = msg['content'] as Record<string, Object> | undefined;
      if (content !== undefined && (content['@type'] as string) === 'messagePoll') {
        this.applyPollMeta(content['poll'] as Record<string, Object> | undefined);
        this.canAddOption = ((content['can_add_option'] as boolean) ?? false);
      } else {
        this.applyPollProp();
      }
    } catch (e) {
      // getMessage 失败 (消息已删/网络): 回退调用方模型
      this.applyPollProp();
    }
  }

  /** 解析 messagePoll.poll (td_api.h:24595-24627) → 面板元数据; pollOption.text 为 formattedText */
  private applyPollMeta(pollObj: Record<string, Object> | undefined): void {
    if (pollObj === undefined) {
      this.applyPollProp();
      return;
    }
    const opts: PollOptionMeta[] = [];
    const arr = pollObj['options'] as Object[] | undefined;
    if (arr !== undefined && Array.isArray(arr)) {
      for (let i = 0; i < arr.length; i++) {
        const o = arr[i] as Record<string, Object>;
        const ft = o['text'] as Record<string, Object> | undefined;
        opts.push({
          text: ft !== undefined ? String(ft['text'] ?? '') : '',
          voterCount: ((o['voter_count'] as number) ?? 0),
          isChosen: ((o['is_chosen'] as boolean) ?? false),
        });
      }
    }
    // poll.question 为 formattedText (td_api.h:24602), 取内层 text 字段
    const qft = pollObj['question'] as Record<string, Object> | undefined;
    this.question = qft !== undefined ? String(qft['text'] ?? '') : '';
    this.options = opts;
    this.totalVoters = ((pollObj['total_voter_count'] as number) ?? 0);
    this.isAnonymous = ((pollObj['is_anonymous'] as boolean) ?? false);
    this.isClosed = ((pollObj['is_closed'] as boolean) ?? false);
    this.clampOptionIdx();
    // 匿名投票无投票者数据: 元数据落定后清空列表并停列表态 (入口已隐藏, 此为渲染窗口期兜底)
    if (this.isAnonymous && this.activeTab === 'voters') {
      this.voters = [];
      this.ds.update(this.voters);
    }
  }

  /** poll prop 兜底 (仅元数据展示; canAddOption 无法从模型获得 → false, 入口不显示) */
  private applyPollProp(): void {
    const p = this.poll;
    if (p === undefined) return;
    const opts: PollOptionMeta[] = [];
    for (const o of p.options) {
      opts.push({ text: o.text, voterCount: o.voterCount, isChosen: o.isChosen });
    }
    if (opts.length > 0) this.options = opts;
    this.question = p.question;
    this.totalVoters = p.totalVoters;
    this.isAnonymous = !p.isPublic;
    this.isClosed = p.isClosed;
    this.clampOptionIdx();
  }

  /** 选项索引越界收敛 (消息更新后选项数可能变化) */
  private clampOptionIdx(): void {
    if (this.options.length > 0 && this.activeOptionIdx >= this.options.length) {
      this.activeOptionIdx = 0;
    }
  }

  // ==================== 投票者列表 (getPollVoters 分页) ====================

  /** 首屏加载当前选项投票者 (getPollVoters 封装: offset=0, limit=100, td_api.h:51693) */
  private async loadVotersFirst(): Promise<void> {
    if (this.isAnonymous) return;   // 匿名投票无投票者数据 (入口双守卫)
    const idx = this.activeOptionIdx;
    const seq = ++this.reqSeq;
    this.votersLoading = true;
    this.votersFailed = false;
    try {
      const res = await TDLibService.getInstance().getPollVoters(this.chatId, this.messageId, idx, 0, 100);
      // 期间已切选项/tab → 丢弃过期结果
      if (seq !== this.reqSeq || idx !== this.activeOptionIdx) return;
      const rows = await this.resolveVoters(res);
      if (seq !== this.reqSeq || idx !== this.activeOptionIdx) return;
      this.voters = rows;
      // total_count 权威优先 (服务端计数可能含不可枚举项), 缺失回退已解析条数
      const tc = (res['total_count'] as number);
      this.votersTotal = (typeof tc === 'number' && !isNaN(tc) && tc >= 0) ? tc : rows.length;
      this.votersOffset = rows.length;
      this.ds.update(this.voters);
      this.cacheCurrent();
    } catch (e) {
      if (seq === this.reqSeq) {
        this.votersFailed = true;
      }
    } finally {
      if (seq === this.reqSeq) {
        this.votersLoading = false;
        this.loadingMore = false;
      }
    }
  }

  /** 滚动到底加载下一页 (offset = 已加载条数; 服务端无 next 标志, 返回 < limit 即末页) */
  private async loadMoreVoters(): Promise<void> {
    if (this.votersLoading || this.loadingMore || this.isAnonymous) return;
    // 已加载条数达权威总数 → 无更多 (缓存恢复场景 offset 可能大于已加载列表)
    if (this.votersOffset >= this.votersTotal && this.votersTotal > 0) return;
    const idx = this.activeOptionIdx;
    const seq = ++this.reqSeq;
    this.loadingMore = true;
    try {
      const res = await TDLibService.getInstance().getPollVoters(
        this.chatId, this.messageId, idx, this.votersOffset, 100);
      if (seq !== this.reqSeq || idx !== this.activeOptionIdx) return;
      const rows = await this.resolveVoters(res);
      if (seq !== this.reqSeq || idx !== this.activeOptionIdx) return;
      const more: PollVoterRow[] = this.voters.concat(rows);
      this.voters = more;
      this.votersOffset = more.length;
      this.ds.update(this.voters);
      this.cacheCurrent();
    } catch (e) {
      // 分页失败静默 (下次滚动重试)
    } finally {
      if (seq === this.reqSeq) {
        this.votersLoading = false;
        this.loadingMore = false;
      }
    }
  }

  /** 解析 pollVoters.voters[] → 行 (voter_id MessageSender 用户/会话分流, 同 ReactionListPanel.splitSenders;
   *  未知 sender 跳过; date = pollVoter.date 投票日期) */
  private async resolveVoters(res: Record<string, Object>): Promise<PollVoterRow[]> {
    const list = res['voters'] as Object[] | undefined;
    if (!Array.isArray(list)) return [];
    const kinds: number[] = [];
    const userIds: number[] = [];
    const chatIds: number[] = [];
    const dates: number[] = [];
    for (let i = 0; i < list.length; i++) {
      const v = list[i] as Record<string, Object>;
      const sender = v['voter_id'] as Record<string, Object> | undefined;
      const st: string = sender !== undefined ? ((sender['@type'] as string) ?? '') : '';
      dates.push((v['date'] as number) ?? 0);
      if (sender !== undefined && st === 'messageSenderUser') {
        const uid = ((sender['user_id'] as number) ?? 0);
        if (uid > 0) {
          kinds.push(0);
          userIds.push(uid);
        } else {
          kinds.push(2);
        }
      } else if (sender !== undefined && st === 'messageSenderChat') {
        const cid = ((sender['chat_id'] as number) ?? 0);
        if (cid !== 0) {
          kinds.push(1);
          chatIds.push(cid);
        } else {
          kinds.push(2);
        }
      } else {
        kinds.push(2);
      }
    }
    // 并发取名 (用户/会话混合单池, 并发上限 6 防高人数列表拥塞 RPC, 单条失败跳过)
    const names = await this.fetchVoterNames(userIds, chatIds);
    const rows: PollVoterRow[] = [];
    let ui = 0;
    let ci = 0;
    for (let i = 0; i < kinds.length; i++) {
      const k = kinds[i];
      if (k === 2) continue;   // 未知 sender 不可展示, 跳过
      if (k === 0) {
        // userIds/names 为按用户序压缩数组, 消费序号 ui (不能用 kinds 索引 i 取 id)
        const name = names[ui];
        const uid = userIds[ui];
        ui = ui + 1;
        if (name.length === 0) continue;
        rows.push({ id: uid, name: name, date: dates[i] });
      } else {
        // chatIds 名存于 names 后段 (userIds.length + ci), 伪 id 编码同 ReactionListPanel
        const name = names[userIds.length + ci];
        const cid = chatIds[ci];
        ci = ci + 1;
        if (name.length === 0) continue;
        rows.push({ id: cid - PollVotersPanel.CHAT_PSEUDO_OFFSET, name: name, date: dates[i] });
      }
    }
    return rows;
  }

  /** 并发取投票者显示名 (用户 getUser → first+last; 会话 getChat → title; 失败 → 占位名;
   *  返回数组前段 = 用户姓名 (与 userIds 对齐), 后段 = 会话名 (与 chatIds 对齐)) */
  private async fetchVoterNames(userIds: number[], chatIds: number[]): Promise<string[]> {
    const total = userIds.length + chatIds.length;
    const names: string[] = new Array<string>(total).fill('');
    let ui = 0;
    let ci = 0;
    const worker = async (): Promise<void> => {
      // 取号循环 (JS 单线程事件循环下 ui/ci 自增无竞态); 用户先于会话取号
      while (ui < userIds.length || ci < chatIds.length) {
        if (ui < userIds.length) {
          const i = ui;
          ui = ui + 1;
          names[i] = await this.fetchUserName(userIds[i]);
        } else {
          const i = ci;
          ci = ci + 1;
          names[userIds.length + i] = await this.fetchChatName(chatIds[i]);
        }
      }
    };
    const pool: Promise<void>[] = [];
    const n = Math.min(6, Math.max(1, total));
    for (let k = 0; k < n; k++) {
      pool.push(worker());
    }
    await Promise.all(pool);
    return names;
  }

  /** 用户显示名 (first_name + last_name 拼接; 失败/空 → 占位名) */
  private async fetchUserName(id: number): Promise<string> {
    try {
      const u = await ChatFacade.get().getUser(id);
      const fn = (u['first_name'] as string) ?? '';
      const ln = (u['last_name'] as string) ?? '';
      const name = (fn + ' ' + ln).trim();
      return name.length > 0 ? name : rs('user', '用户') + ' ' + String(id);
    } catch (e) {
      return rs('user', '用户') + ' ' + String(id);
    }
  }

  /** 会话投票者显示名 (getChat → title; 失败/空 → 占位名) */
  private async fetchChatName(id: number): Promise<string> {
    try {
      const c = await TDLibService.getInstance().getChat(id);
      const title = String(c['title'] ?? '').trim();
      return title.length > 0 ? title : rs('unit_chat', '会话') + ' ' + String(id);
    } catch (e) {
      return rs('unit_chat', '会话') + ' ' + String(id);
    }
  }

  /** 投票日期文案 (本年 → MM-dd HH:mm; 往年 → yyyy-MM-dd HH:mm; 0/非法 → '') */
  private fmtVoteDate(ts: number): string {
    if (typeof ts !== 'number' || isNaN(ts) || ts <= 0) return '';
    const d = new Date(ts * 1000);
    const pad = (n: number): string => (n < 10 ? '0' + n : String(n));
    const md = pad(d.getMonth() + 1) + '-' + pad(d.getDate());
    const hm = pad(d.getHours()) + ':' + pad(d.getMinutes());
    if (d.getFullYear() !== new Date().getFullYear()) {
      return String(d.getFullYear()) + '-' + md + ' ' + hm;
    }
    return md + ' ' + hm;
  }

  // ==================== 选项切换 (缓存保留分页状态) ====================

  /** 切选项: 缓存当前选项分页状态, 恢复目标选项缓存或首屏加载 */
  private switchOption(idx: number): void {
    this.cacheCurrent();
    this.activeOptionIdx = idx;
    if (this.isAnonymous) {
      this.voters = [];
      this.ds.update(this.voters);
      this.votersTotal = 0;
      this.votersOffset = 0;
      return;
    }
    const cached = this.cacheVoters.get(idx);
    if (cached !== undefined) {
      this.votersFailed = false;
      this.voters = cached;
      this.votersTotal = this.cacheTotal.get(idx) ?? 0;
      this.votersOffset = this.cacheOffset.get(idx) ?? 0;
      this.ds.update(this.voters);
    } else {
      this.voters = [];
      this.votersTotal = 0;
      this.votersOffset = 0;
      this.ds.update(this.voters);
      this.loadVotersFirst();
    }
  }

  /** 写入当前选项分页状态缓存 */
  private cacheCurrent(): void {
    this.cacheVoters.set(this.activeOptionIdx, this.voters.slice());
    this.cacheTotal.set(this.activeOptionIdx, this.votersTotal);
    this.cacheOffset.set(this.activeOptionIdx, this.votersOffset);
  }

  // ==================== 统计图 (getPollVoteStatistics, 简化柱状图) ====================

  /** 拉投票统计: getPollVoteStatistics → vote_graph; async 图经 getStatisticalGraph 补取一次;
   *  data 图解析 json_data (telegram-charts 列格式) → (时间, 票数) 点序列 */
  private async loadStats(): Promise<void> {
    if (this.statsLoading) return;
    this.statsLoading = true;
    this.statsError = '';
    this.statsPoints = [];
    try {
      // getPollVoteStatistics (td_api.h:51670-51689): is_dark 随主题传 (统计图配色, 与 getChatStatistics 同款);
      // R53 Y02b: 收敛至 TDLibService.getPollVoteStatistics 封装
      const res = await TDLibService.getInstance().getPollVoteStatistics(this.chatId, this.messageId,
        AppConfig.getInstance().darkMode) as Record<string, Object>;
      let graph = res['vote_graph'] as Record<string, Object> | undefined;
      // statisticalGraphAsync{token} (td_api.h:31963-31978): 大数据图先给 token, 需 getStatisticalGraph
      // (chat_id, token, x) 异步取数 (td_api.h:52710-52729); 防异常循环仅补取一次
      let hops = 0;
      while (graph !== undefined && (graph['@type'] as string) === 'statisticalGraphAsync' && hops < 2) {
        const token = String(graph['token'] ?? '');
        if (token.length === 0) break;
        // R53 Y02b: 收敛至 TDLibService.getStatisticalGraph 封装
        const sub = await TDLibService.getInstance().getStatisticalGraph(this.chatId, token, 0) as Record<string, Object>;
        graph = sub;
        hops = hops + 1;
      }
      if (graph === undefined) {
        this.statsError = rs('poll_no_stats', '暂无统计数据');
        return;
      }
      const gtype = (graph['@type'] as string) ?? '';
      if (gtype === 'statisticalGraphError') {
        // error 图自带服务端错误文案 (td_api.h:31980-31995)
        this.statsError = String(graph['error_message'] ?? rs('poll_stats_load_failed', '统计图加载失败'));
        return;
      }
      if (gtype === 'statisticalGraphData') {
        this.statsPoints = this.parseChartData(String(graph['json_data'] ?? ''));
      }
    } catch (e) {
      this.statsError = rs('poll_stats_load_failed', '统计图加载失败');
    } finally {
      this.statsLoading = false;
      // Canvas 已就绪 → 直接重绘 (onReady 仅触发一次, 数据晚到须手动补绘)
      if (this.statsCanvasReady) {
        this.drawStats();
      }
    }
  }

  /** 解析 statisticalGraphData.json_data (telegram-charts 列格式: x 列 + 数值序列列,
   *  ChatStatsPanel.parseLineGraph 同构): 每点 = x 时间戳 + 各序列求和 (投票统计通常单序列);
   *  毫秒时间戳归一化为秒; 解析失败/空 → [] */
  private parseChartData(json: string): PollChartPt[] {
    if (json.length === 0) return [];
    try {
      const parsed = JSON.parse(json) as Record<string, Object>;
      const columns = parsed['columns'] as Object[] | undefined;
      if (columns === undefined || !Array.isArray(columns) || columns.length === 0) return [];
      const x: number[] = [];
      const series: number[][] = [];
      for (const col of columns) {
        const arr = col as Object[];
        if (!Array.isArray(arr) || arr.length < 2) continue;
        const name = String(arr[0]);
        if (name === 'x') {
          for (let i = 1; i < arr.length; i++) x.push(Number(arr[i]));
        } else {
          const s: number[] = [];
          for (let i = 1; i < arr.length; i++) s.push(Number(arr[i]));
          series.push(s);
        }
      }
      if (series.length === 0) return [];
      const n = series[0].length;
      const pts: PollChartPt[] = [];
      for (let i = 0; i < n; i++) {
        let t = x.length > 0 ? x[i] : i;
        if (typeof t === 'number' && !isNaN(t) && t > 100000000000) {
          t = t / 1000;   // 毫秒时间戳 → 秒
        }
        let v = 0;
        for (const s of series) {
          const val = s[i];
          if (typeof val === 'number' && !isNaN(val)) v = v + val;
        }
        pts.push({ t: t, v: v });
      }
      return pts;
    } catch (e) {
      return [];
    }
  }

  /** 统计图重绘入口 (Canvas onReady / 数据晚到两路径共用) */
  private drawStats(): void {
    this.drawBarChart(this.statsCtx, this.statsPoints, this.colorOf($r('app.color.pc_accent')));
  }

  /** 解析 pc_* 资源色为 Canvas 颜色值 (resourceManager 自动适配深/浅色; ChatStatsPanel.colorOf 同款,
   *  Canvas 颜色 API 需要数字色值, 不能直接消费 Resource 对象) */
  private colorOf(res: Resource): number {
    const host = this.getUIContext().getHostContext();
    if (host) {
      try {
        return host.resourceManager.getColorSync(res.id);
      } catch (e) {
        // 资源解析失败: 回退与 pc_accent 语义一致的深灰
      }
    }
    return 0xFF1F1F1F;
  }

  /** 纵轴数值格式化 (k/M 缩写, ChatStatsPanel.fmtChartNum 同款) */
  private fmtChartNum(n: number): string {
    if (n >= 1000000) return (n / 1000000).toFixed(1) + 'M';
    if (n >= 10000) return (n / 1000).toFixed(1) + 'k';
    return String(Math.round(n));
  }

  /** X 轴时间标签: 跨度 ≤ 1 天显示 HH:mm, 否则 MM/dd (ChatStatsPanel.fmtAxisTime 同款;
   *  非法时间戳返回空串防 NaN 标签) */
  private fmtAxisTime(ts: number, spanSec: number): string {
    if (typeof ts !== 'number' || isNaN(ts) || ts <= 0) return '';
    const d = new Date(ts * 1000);
    if (spanSec <= 86400) {
      const h = d.getHours();
      const m = d.getMinutes();
      return (h < 10 ? '0' + String(h) : String(h)) + ':' + (m < 10 ? '0' + String(m) : String(m));
    }
    return (d.getMonth() + 1) + '/' + d.getDate();
  }

  /** 简化柱状图: 网格 + 纵轴数值 + 柱体 (每点一柱) + 首末时间标签
   *  (ChatStatsPanel.drawBarChart 同款布局参数, 以时间点为横轴刻度) */
  private drawBarChart(ctx: CanvasRenderingContext2D, pts: PollChartPt[], accent: number): void {
    const w = ctx.width;
    const h = ctx.height;
    ctx.clearRect(0, 0, w, h);
    if (pts.length === 0) return;
    const padL = 14;
    const padR = 10;
    const padT = 10;
    const padB = 18;
    let vMax = 0;
    for (const p of pts) {
      if (p.v > vMax) vMax = p.v;
    }
    if (vMax === 0) vMax = 1;
    const plotW = w - padL - padR;
    const plotH = h - padT - padB;
    const textColor = this.colorOf($r('app.color.pc_text_hint'));
    const gridColor = this.colorOf($r('app.color.pc_divider'));
    ctx.font = 'normal normal 9px sans-serif';
    ctx.textBaseline = 'middle';
    // 网格 + 纵轴数值
    const gridN = 3;
    for (let i = 0; i <= gridN; i++) {
      const ratio = i / gridN;
      const y = padT + plotH * (1 - ratio);
      ctx.strokeStyle = gridColor;
      ctx.lineWidth = 0.5;
      ctx.beginPath();
      ctx.moveTo(padL, y);
      ctx.lineTo(w - padR, y);
      ctx.stroke();
      ctx.fillStyle = textColor;
      ctx.textAlign = 'left';
      ctx.fillText(this.fmtChartNum(vMax * ratio), 1, y);
    }
    // 柱体 (每时间点一柱; 0 值跳过)
    const n = pts.length;
    const slot = plotW / n;
    const barW = Math.max(2, Math.min(30, slot * 0.6));
    ctx.fillStyle = accent;
    for (let i = 0; i < n; i++) {
      const bh = pts[i].v / vMax * plotH;
      if (bh <= 0) continue;
      ctx.fillRect(padL + slot * i + (slot - barW) / 2, padT + plotH - bh, barW, bh);
    }
    // X 轴首末时间标签 (单点居中)
    ctx.fillStyle = textColor;
    ctx.textAlign = 'center';
    if (n === 1) {
      ctx.fillText(this.fmtAxisTime(pts[0].t, 0), padL + plotW / 2, h - padB / 2);
    } else {
      const span = pts[n - 1].t - pts[0].t;
      ctx.fillText(this.fmtAxisTime(pts[0].t, span), padL + slot / 2, h - padB / 2);
      ctx.fillText(this.fmtAxisTime(pts[n - 1].t, span), padL + slot * (n - 1) + slot / 2, h - padB / 2);
    }
  }

  // ==================== "+ 添加选项" (addPollOption) ====================

  /** 提交添加选项 (addPollOption 载荷见文件头; 成功后: 收输入行 → 刷新消息元数据
   *  (服务端经 updateMessageContent 回灌 can_add_option 与新选项) + 重拉统计) */
  private async submitAddOption(): Promise<void> {
    const text = this.addText.trim();
    if (text.length === 0 || this.addSending) return;
    if (!this.canAddOption || this.isClosed) {
      this.getUIContext().getPromptAction().showToast({ message: rs('poll_add_option_disabled', '当前投票不可添加选项') });
      return;
    }
    this.addSending = true;
    try {
      await sendAddPollOption(this.chatId, this.messageId, text);
      this.addText = '';
      this.addMode = false;
      this.getUIContext().getPromptAction().showToast({ message: rs('poll_option_added', '已添加选项') });
      // 本地刷新: 气泡数据 (refreshOne 触发重渲染) + 面板元数据 + 统计图
      History.getInstance().refreshOne(this.messageId);
      await this.loadMeta();
      if (this.activeTab === 'stats') {
        this.loadStats();
      }
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: rs('poll_option_add_failed', '添加选项失败') });
    } finally {
      this.addSending = false;
    }
  }

  // ==================== 渲染 ====================

  /** 投票者行 (头像首字母 + 显示名 + 投票日期; ReactionUserRow 同款视觉 + 日期列) */
  @Builder
  voterRow(row: PollVoterRow) {
    Row() {
      Text(row.name.length > 0 ? row.name.charAt(0) : '?')
        .width(36)
        .height(36)
        .fontSize(15)
        .fontColor(Color.White)
        .fontWeight(FontWeight.Medium)
        .textAlign(TextAlign.Center)
        .backgroundColor(avatarColor(row.id))
        .borderRadius(18)
        .margin({ right: 12 })
      Text(row.name)
        .fontSize(14)
        .fontColor($r('app.color.pc_text'))
        .layoutWeight(1)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
      Text(this.fmtVoteDate(row.date))
        .fontSize(11)
        .fontColor($r('app.color.pc_text_hint'))
        .margin({ left: 8 })
    }
    .width('100%')
    .padding({ left: 16, right: 16, top: 8, bottom: 8 })
    .accessibilityText(row.name + '，' + this.fmtVoteDate(row.date))
  }

  /** 选项 tab 文案: "N. 选项文本 (票数)" */
  private optionChipLabel(idx: number): string {
    const o = this.options[idx];
    return (idx + 1) + '. ' + (o !== undefined ? o.text : '') + ' (' + (o !== undefined ? o.voterCount : 0) + ')';
  }

  build() {
    Column() {
      // 顶栏: 投票问题 + 总投票数 + 关闭
      Row() {
        Text('📊 ' + this.questionText())
          .fontSize(15)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.pc_text'))
          .layoutWeight(1)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        Text(this.totalVoters + ' ' + rs('unit_people', '人'))
          .fontSize(13)
          .fontColor($r('app.color.pc_text_secondary'))
          .margin({ left: 8, right: 8 })
        Text('✕')
          .fontSize(18)
          .fontColor($r('app.color.pc_text_secondary'))
          .onClick(() => { this.onClose(); })
          .accessibilityText(rs('close', '关闭'))
      }
      .width('100%')
      .height(52)
      .padding({ left: 16, right: 16 })

      Divider().color($r('app.color.pc_divider'))

      // 选项 tab 栏 (横向滚动; 末尾固定「统计」chip)
      Scroll() {
        Row() {
          ForEach(this.options, (_o: PollOptionMeta, idx: number) => {
            Text(this.optionChipLabel(idx))
              .fontSize(12)
              .maxLines(1)
              .padding({ left: 10, right: 10, top: 5, bottom: 5 })
              .fontColor(this.activeTab === 'voters' && this.activeOptionIdx === idx
                ? $r('app.color.pc_selected_text') : $r('app.color.pc_text_secondary'))
              .backgroundColor(this.activeTab === 'voters' && this.activeOptionIdx === idx
                ? $r('app.color.pc_accent') : $r('app.color.pc_input_bg'))
              .borderRadius(12)
              .margin({ right: 6 })
              .onClick(() => {
                this.activeTab = 'voters';
                this.switchOption(idx);
              })
              .accessibilityText(rs('poll_view_options', '查看选项') + ' ' + (idx + 1) + ' ' + rs('poll_voters', '投票者'))
          }, (_o: PollOptionMeta, idx: number) => String(idx))
          Text(rs('poll_stats_tab', '📈 统计'))
            .fontSize(12)
            .padding({ left: 10, right: 10, top: 5, bottom: 5 })
            .fontColor(this.activeTab === 'stats' ? $r('app.color.pc_selected_text') : $r('app.color.pc_text_secondary'))
            .backgroundColor(this.activeTab === 'stats' ? $r('app.color.pc_accent') : $r('app.color.pc_input_bg'))
            .borderRadius(12)
            .onClick(() => {
              this.activeTab = 'stats';
              // 首次进入统计 tab 才拉取 (重复进入沿用已加载数据)
              if (this.statsPoints.length === 0 && !this.statsLoading && this.statsError.length === 0) {
                this.loadStats();
              }
            })
            .accessibilityText(rs('poll_view_stats', '查看投票统计'))
        }
        .padding({ left: 16, right: 16, top: 10, bottom: 10 })
      }
      .width('100%')
      .scrollBar(BarState.Off)
      .scrollable(ScrollDirection.Horizontal)

      // 主体: 投票者列表 / 统计图
      if (this.activeTab === 'voters') {
        // 匿名投票: 无投票者数据, 提示 (入口已隐藏, 面板内兜底)
        if (this.isAnonymous) {
          Column() {
            Text(rs('poll_anon_hint', '匿名投票不显示投票者'))
              .fontSize(14)
              .fontColor($r('app.color.pc_text_hint'))
              .margin({ top: 40 })
          }
          .width('100%')
          .layoutWeight(1)
        } else if (this.votersLoading && this.voters.length === 0) {
          Column() {
            Text(rs('loading', '加载中…'))
              .fontSize(14)
              .fontColor($r('app.color.pc_text_hint'))
              .margin({ top: 40 })
          }
          .width('100%')
          .layoutWeight(1)
        } else if (this.votersFailed && this.voters.length === 0) {
          Column() {
            Text(rs('poll_load_retry', '加载失败，请重试'))
              .fontSize(14)
              .fontColor($r('app.color.pc_warning'))
              .margin({ top: 40 })
          }
          .width('100%')
          .layoutWeight(1)
        } else if (this.voters.length === 0) {
          Column() {
            Text(rs('poll_no_voters', '暂无投票者'))
              .fontSize(14)
              .fontColor($r('app.color.pc_text_hint'))
              .margin({ top: 40 })
          }
          .width('100%')
          .layoutWeight(1)
        } else {
          List() {
            LazyForEach(this.ds, (row: PollVoterRow) => {
              ListItem() {
                this.voterRow(row)
              }
            }, (row: PollVoterRow) => String(row.id))
          }
          .layoutWeight(1)
          .scrollBar(BarState.Auto)
          .onReachEnd(() => { this.loadMoreVoters(); })
        }
      } else {
        // 统计图 (简化柱状图)
        if (this.statsLoading && this.statsPoints.length === 0) {
          Column() {
            Text(rs('loading', '加载中…'))
              .fontSize(14)
              .fontColor($r('app.color.pc_text_hint'))
              .margin({ top: 40 })
          }
          .width('100%')
        } else if (this.statsError.length > 0) {
          Column() {
            Text(this.statsError)
              .fontSize(14)
              .fontColor($r('app.color.pc_warning'))
              .margin({ top: 40 })
          }
          .width('100%')
        } else if (this.statsPoints.length === 0) {
          Column() {
            Text(rs('poll_no_stats', '暂无统计数据'))
              .fontSize(14)
              .fontColor($r('app.color.pc_text_hint'))
              .margin({ top: 40 })
          }
          .width('100%')
        } else {
          Column() {
            // Canvas 柱状图: onReady 一次性绘制; 数据晚到由 loadStats 的 canvasReady 分支补绘
            Canvas(this.statsCtx)
              .width('100%')
              .height(180)
              .onReady(() => {
                this.statsCanvasReady = true;
                this.drawStats();
              })
            Text(rs('poll_stats_chart_label', '投票人数随时间分布（简化柱状图）'))
              .fontSize(10)
              .fontColor($r('app.color.pc_text_hint'))
              .margin({ top: 6 })
              .alignSelf(ItemAlign.Start)
          }
          .width('100%')
          .padding({ left: 16, right: 16, top: 12 })
        }
      }

      // 底部: "+ 添加选项" (仅投票者 tab; messagePoll.can_add_option 权威判定)
      if (this.activeTab === 'voters') {
        Divider().color($r('app.color.pc_divider'))
        if (this.canAddOption && !this.isClosed) {
          if (!this.addMode) {
            Text(rs('poll_add_option', '+ 添加选项'))
              .fontSize(13)
              .fontColor($r('app.color.pc_accent'))
              .padding({ top: 10, bottom: 10 })
              .onClick(() => { this.addMode = true; })
              .accessibilityText(rs('poll_add_option_btn', '添加选项'))
          } else {
            Row() {
              TextInput({ placeholder: rs('poll_option_placeholder', '新选项内容'), text: this.addText })
                .layoutWeight(1)
                .height(32)
                .fontSize(13)
                .maxLength(100)
                .backgroundColor($r('app.color.pc_input_bg'))
                .borderRadius(8)
                .onChange((v: string) => { this.addText = v; })
              Text(this.addSending ? rs('adding', '添加中…') : rs('send', '发送'))
                .fontSize(13)
                .fontColor(this.addSending ? $r('app.color.pc_text_hint') : $r('app.color.pc_selected_text'))
                .margin({ left: 10 })
                .onClick(() => { this.submitAddOption(); })
                .accessibilityText(rs('poll_option_send', '发送新选项'))
              Text(rs('cancel', '取消'))
                .fontSize(13)
                .fontColor($r('app.color.pc_text_secondary'))
                .margin({ left: 10 })
                .onClick(() => {
                  this.addMode = false;
                  this.addText = '';
                })
                .accessibilityText(rs('poll_option_add_cancel', '取消添加选项'))
            }
            .width('100%')
            .padding({ top: 10, bottom: 10 })
          }
        } else {
          Text(this.isClosed ? rs('poll_ended', '投票已结束') : rs('poll_ended_add_option', '该投票暂不可添加选项'))
            .fontSize(11)
            .fontColor($r('app.color.pc_text_hint'))
            .padding({ top: 10, bottom: 10 })
        }
      }
    }
    .width('90%')
    .constraintSize({ maxWidth: 400 })
    .height(520)
    .backgroundColor($r('app.color.pc_header'))
    .borderRadius(12)
    .shadow({ radius: 32, color: $r('app.color.pc_shadow') })
    .clip(true)
  }

  /** 投票问题文案 (元数据未就绪时回退 '投票') */
  private questionText(): string {
    return this.question.length > 0 ? this.question : rs('poll', '投票');
  }
}

/** 面板内选项元数据 (源 messagePoll.poll.options, td_api.h:24820-24844) */
interface PollOptionMeta {
  text: string;
  voterCount: number;
  isChosen: boolean;
}

/** 投票者行: id 为行唯一键 (用户 id 或会话伪 id, 伪 id 恒负), name 显示名, date 投票日期 (Unix 秒) */
interface PollVoterRow {
  id: number;
  name: string;
  date: number;
}

/** 统计图数据点 (t = unix 秒, v = 票数) */
interface PollChartPt {
  t: number;
  v: number;
}

/**
 * addPollOption 载荷封装 (td_api.h:41792-41811: addPollOption(chat_id, message_id,
 * option:inputPollOption{text:formattedText, media 可空}) → ok)。R53 Y02b: 直接委托
 * TDLibService.addPollOption (载荷构造已收口 network 层)。
 * 供气泡侧 "+ 添加选项" 入口 (联动接线, 见 R14 fix-16b 报告) 与本面板共用。
 */
export async function sendAddPollOption(chatId: number, messageId: number, text: string): Promise<void> {
  await TDLibService.getInstance().addPollOption(chatId, messageId, text);
}

/** 投票者 LazyForEach 数据源 (大投票者列表只渲染可视区, ReactionDataSource 同款) */
export class PollVotersDataSource implements IDataSource {
  private items: PollVoterRow[] = [];
  private listeners: DataChangeListener[] = [];

  totalCount(): number {
    return this.items.length;
  }

  getData(index: number): PollVoterRow {
    return this.items[index];
  }

  registerDataChangeListener(listener: DataChangeListener): void {
    // 重复注册去重 (if/else 重建窗口期 LazyForEach 可能对同一实例重复注册, 对齐 HistoryDataSource)
    if (this.listeners.indexOf(listener) >= 0) {
      return;
    }
    this.listeners.push(listener);
  }

  unregisterDataChangeListener(listener: DataChangeListener): void {
    const idx = this.listeners.indexOf(listener);
    if (idx >= 0) {
      this.listeners.splice(idx, 1);
    }
  }

  update(items: PollVoterRow[]): void {
    this.items = items;
    for (const l of this.listeners) {
      l.onDataReloaded();
    }
  }
}

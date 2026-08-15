import { TDLibService } from '@tgoh/core';
import { ChatFacade } from '@tgoh/core';
import { AppConfig } from '@tgoh/core';
import { tdChatStatisticsToView, tdBoostStatusToView } from '@tgoh/core';
import { ChatStatsView, BoostStatusView, StatsValue } from '@tgoh/core';
import { PCPageShell } from '@tgoh/uicomponents';
import { SYM_ARROW_UP_RIGHT, SYM_LOCK } from '@tgoh/uicomponents';


interface ChartPoint {
  t: number;
  v: number;
}


interface BarItem {
  label: string;
  v: number;
}


interface TopAdminItem {
  userId: number;
  totalActions: number;
}


interface TopInviterItem {
  userId: number;
  inviteCount: number;
}


interface TopMemberRow {
  name: string;
  countDesc: string;
}


 /**
 * 群统计 + Boost 面板 (阶段 F2, tdesktop 群设置"统计")
 * - getChatStatistics → 概览 (成员/消息/浏览量/发送者, 当前值 + 上期增长率;
 *   频道按 chatStatisticsChannel 分流: 成员 + 平均浏览/分享/反应)
 * - getChatBoostStatus → Boost 等级/进度
 * - Top 成员排行: Top 管理员/邀请者/发送者 三段列表, 条目 = 头像 + 名称 + 计数
 *   (user_id → getUser 取名; 解析 top_administrators/top_inviters/top_senders,
 *   仅超级群有该字段, 频道全空显示占位)
 * - Canvas 图表 (成员/消息增长折线 + 新成员来源/消息内容分布柱状), 数据直接解析
 *   getChatStatistics 响应内 statisticalGraphData.json_data (telegram-charts 列格式);
 *   图表卡片副标题显示数据周期, 取自响应 period (dateRange)
 * 状态分流: 非超级群 → 空数据提示; supergroupFullInfo.can_get_statistics == false → 无权限提示;
 *   加载异常 → 失败态 + 重试按钮 (三态互斥, 失败与空数据/无权限区分)
 */
@ComponentV2
export struct ChatStatsPanel {
  /** i18n: 按资源名取文案 (entry 资源库 base 中文/en_US 英文; 缺失回退中文字面量,
   *  动态占位经 %1$d/%1$s 由资源系统替换, 与 SettingsPanel.rs 同款) */
  private rs(key: string, fallback: string, ...args: Array<string | number>): string {
    try {
      const host = this.getUIContext().getHostContext();
      if (host) {
        return host.resourceManager.getStringByNameSync(key, ...args);
      }
    } catch (e) {
      // 资源缺失回退中文字面量
    }
    return fallback;
  }
  @Param chatId: number = 0;
  @Param onClose: () => void = () => {};
  @Local stats: ChatStatsView | undefined = undefined;
  @Local boost: BoostStatusView | undefined = undefined;
  @Local loading: boolean = true;
  @Local noPermission: boolean = false;
  
  @Local loadFailed: boolean = false;
  
  @Local noData: boolean = false;
  
  @Local isChannel: boolean = false;
  
  @Local channelViewMean: StatsValue = { value: 0, previous: 0, growth: 0 };
  @Local channelShareMean: StatsValue = { value: 0, previous: 0, growth: 0 };
  @Local channelReactionMean: StatsValue = { value: 0, previous: 0, growth: 0 };
  // Top 成员排行 (管理员/邀请者/发送者, 名称 + 计数已解析进排行行)
  @Local adminRows: TopMemberRow[] = [];
  @Local inviterRows: TopMemberRow[] = [];
  @Local senderRows: TopMemberRow[] = [];
  
  private topAdmins: TopAdminItem[] = [];
  
  private topInviters: TopInviterItem[] = [];
  
  private loadSeq: number = 0;
  // 图表数据 (getChatStatistics 响应 statisticalGraphData.json_data 解析结果)
  @Local memberChart: ChartPoint[] = [];
  @Local messageChart: ChartPoint[] = [];
  @Local joinSourceChart: BarItem[] = [];
  @Local contentChart: BarItem[] = [];
  
  @Local periodLabel: string = '';
  
  private memberCtx: CanvasRenderingContext2D = new CanvasRenderingContext2D(new RenderingContextSettings(true));
  private messageCtx: CanvasRenderingContext2D = new CanvasRenderingContext2D(new RenderingContextSettings(true));
  private joinCtx: CanvasRenderingContext2D = new CanvasRenderingContext2D(new RenderingContextSettings(true));
  private contentCtx: CanvasRenderingContext2D = new CanvasRenderingContext2D(new RenderingContextSettings(true));

  aboutToAppear(): void {
    this.load();
  }

  private async load(): Promise<void> {
    this.loadSeq++;
    const seq = this.loadSeq;   // 快照: 快速重试时旧响应不得覆盖新结果
    this.loading = true;
    this.noPermission = false;
    this.loadFailed = false;
    this.noData = false;
    try {
      // 0. 群类型前置: 仅超级群/频道支持统计 (chatTypeBasicGroup 无统计接口 →
      //    空数据态, 非权限问题, 避免基本群误显"仅群主/管理员可查看统计")
      const chat = await TDLibService.getInstance().getChat(this.chatId);
      if (seq !== this.loadSeq) return;   // 过期响应丢弃 (重试已产生新批次)
      const chatType = chat['type'] as Record<string, Object> | undefined;
      const isSupergroup = chatType !== undefined && chatType['@type'] === 'chatTypeSupergroup';
      if (!isSupergroup) {
        this.noData = true;
        this.loading = false;
        return;
      }
      // 1. 权限前置: supergroupFullInfo.can_get_statistics
      const full = await TDLibService.getInstance().getSupergroupFullInfo(this.chatId);
      if (seq !== this.loadSeq) return;
      const canGet = (full['can_get_statistics'] as boolean) ?? false;
      if (!canGet) {
        this.noPermission = true;
        this.loading = false;
        return;
      }
      // 2. 统计 + Boost 并行获取 (两请求相互独立, Promise.all 省 1 RTT; 同型返回值 → 数组, 非元组;
      //    ArkTS 不支持解构声明, 按下标取; 合并后单次 seq 校验语义等价于原两次校验)
      const statsBoost = await Promise.all([
        TDLibService.getInstance().getChatStatistics(this.chatId),
        TDLibService.getInstance().getChatBoostStatus(this.chatId),
      ]);
      if (seq !== this.loadSeq) return;   // 过期响应丢弃 (重试已产生新批次)
      const statsRes = statsBoost[0];
      const boostRes = statsBoost[1];
      // 统计为空 (无数据) → 空数据态 (与失败/无权限区分, 不显示重试)
      if (statsRes === undefined || statsRes === null) {
        this.noData = true;
        this.loading = false;
        return;
      }
      // 局部快照: 下文 topSenders 直接取用, 消除 this.stats! 非空断言 (R27-L1 清理)
      const statsView: ChatStatsView = tdChatStatisticsToView(statsRes);
      this.stats = statsView;
      this.boost = tdBoostStatusToView(boostRes);
      // 2b. 频道/超级群分流: 复用第 0 步 chat.type 判定 (getChatStatistics 按类型返回
      //     chatStatisticsChannel/chatStatisticsSupergroup, 两者字段集不同)
      this.isChannel = chatType !== undefined && (chatType['is_channel'] as boolean) === true;
      // 3. 图表数据: 解析响应内 statisticalGraphData.json_data (telegram-charts 列格式)
      //    成员增长折线 + 分布柱状 (每列 = 一个系列, 按列求和);
      //    超级群: day_graph(消息增长)/message_content_graph; 频道: message_interaction_graph/language_graph
      this.memberChart = this.parseLineGraph(statsRes['member_count_graph']);
      this.joinSourceChart = this.parseBarGraph(statsRes['join_by_source_graph']);
      if (this.isChannel) {
        // 频道概览无 message_count/viewer_count/sender_count: 用平均浏览/分享/反应填充
        this.channelViewMean = this.statsValueOf(statsRes['mean_message_view_count']);
        this.channelShareMean = this.statsValueOf(statsRes['mean_message_share_count']);
        this.channelReactionMean = this.statsValueOf(statsRes['mean_message_reaction_count']);
        this.messageChart = this.parseLineGraph(statsRes['message_interaction_graph']);
        this.contentChart = this.parseBarGraph(statsRes['language_graph']);
      } else {
        this.messageChart = this.parseLineGraph(statsRes['day_graph']);
        this.contentChart = this.parseBarGraph(statsRes['message_content_graph']);
      }
      // 数据周期: period (dateRange) → "近 N 天"
      this.periodLabel = this.parsePeriodLabel(statsRes['period']);
      // 4. Top 成员排行原始数据: top_administrators/top_inviters 逐字段解析
      //    (top_senders 已由 tdChatStatisticsToView 解析进 stats.topSenders)
      this.topAdmins = this.parseTopAdmins(statsRes['top_administrators']);
      this.topInviters = this.parseTopInviters(statsRes['top_inviters']);
      // 5. 成员取名 (三类列表 user_id 去重, getUser 并发 BATCH=5 批量, 对齐 EventLogPanel 模式, 失败用占位)
      const ids: number[] = [];
      const pushId = (id: number): void => {
        if (id > 0 && !ids.includes(id)) ids.push(id);
      };
      for (const a of this.topAdmins) pushId(a.userId);
      for (const i of this.topInviters) pushId(i.userId);
      const senders = statsView.topSenders;
      for (let k = 0; k < senders.length && k < 10; k++) pushId(senders[k].userId);
      const names: Map<number, string> = new Map<number, string>();
      const BATCH = 5;
      for (let i = 0; i < ids.length; i += BATCH) {
        const batch = ids.slice(i, i + BATCH);
        const batchNames = await Promise.all(batch.map((id: number): Promise<string> => this.fetchUserName(id)));
        if (seq !== this.loadSeq) return;   // 过期响应不再应用排行行 (旧响应不得覆盖新列表)
        for (let k = 0; k < batch.length; k++) {
          names.set(batch[k], batchNames[k]);
        }
      }
      // 6. 排行行数据 (名称 + 计数描述, 供三段列表卡片渲染)
      const adminRows: TopMemberRow[] = [];
      for (const a of this.topAdmins) {
        adminRows.push({ name: names.get(a.userId) ?? (this.rs('user', '用户 ') + String(a.userId)), countDesc: String(a.totalActions) + this.rs('stats_actions_suffix', ' 次操作') });
      }
      const inviterRows: TopMemberRow[] = [];
      for (const i of this.topInviters) {
        inviterRows.push({ name: names.get(i.userId) ?? (this.rs('user', '用户 ') + String(i.userId)), countDesc: String(i.inviteCount) + this.rs('unit_people', ' 人') });
      }
      const senderRows: TopMemberRow[] = [];
      for (const s of senders) {
        senderRows.push({ name: names.get(s.userId) ?? (this.rs('user', '用户 ') + String(s.userId)), countDesc: String(s.sentCount) + this.rs('unit_items', ' 条') });
      }
      this.adminRows = adminRows;
      this.inviterRows = inviterRows;
      this.senderRows = senderRows;
    } catch (e) {
      // 加载异常 (网络/服务端错误/统计暂不可用) → 失败态 + 重试, 不与无权限混淆
      if (seq !== this.loadSeq) return;   // 过期响应不置失败态
      this.loadFailed = true;
    } finally {
      if (seq === this.loadSeq) {
        this.loading = false;
      }
    }
  }

  
  @Builder
  statCell(label: string, v: StatsValue) {
    Column() {
      Text(this.fmtNum(v.value))
        .fontSize(20)
        .fontWeight(FontWeight.Medium)
        .fontColor($r('app.color.pc_text'))
      Text(this.growthLabel(v))
        .fontSize(10)
        .fontColor(v.growth >= 0 ? $r('app.color.pc_online') : $r('app.color.pc_red'))
        .margin({ top: 2 })
      Text(label)
        .fontSize(11)
        .fontColor($r('app.color.pc_text_hint'))
        .margin({ top: 2 })
    }
    .layoutWeight(1)
    .alignItems(HorizontalAlign.Center)
    .padding({ top: 12, bottom: 12 })
  }

  private fmtNum(n: number): string {
    if (n >= 1000000) return (n / 1000000).toFixed(1) + 'M';
    if (n >= 10000) return (n / 1000).toFixed(1) + 'k';
    return String(n);
  }

  private growthLabel(v: StatsValue): string {
    if (v.growth === 0) return this.rs('stats_flat', '持平');
    return (v.growth > 0 ? '▲ ' : '▼ ') + Math.abs(v.growth).toFixed(1) + '%';
  }

  // ==================== 图表数据解析 + Canvas 绘制 ====================

  
  private graphJsonData(graph: Object | undefined): string | undefined {
    if (graph === undefined || graph === null) return undefined;
    const g = graph as Record<string, Object>;
    return g['json_data'] as string | undefined;
  }

  
  private parseLineGraph(graph: Object | undefined): ChartPoint[] {
    const json = this.graphJsonData(graph);
    if (json === undefined) return [];
    try {
      const parsed = JSON.parse(json) as Object;
      // null/原始值由下方访问 + catch 兜底
      if (Array.isArray(parsed)) {
        // 点数组: [{"t":..,"v":..}, ...] 或 [[t, v], ...]
        const arr = parsed as Object[];
        const pts: ChartPoint[] = [];
        for (const raw of arr) {
          if (Array.isArray(raw)) {
            const pair = raw as Object[];
            if (pair.length >= 2) pts.push(this.mkChartPoint(Number(pair[0]), Number(pair[1])));
          } else {
            const o = raw as Record<string, Object>;
            const t = o['t'] ?? o['x'];
            const v = o['v'] ?? o['y'];
            if (typeof t === 'number' && typeof v === 'number') {
              pts.push(this.mkChartPoint(t as number, v as number));
            }
          }
        }
        return pts;
      }
      // 列格式: {"columns":[["x",ts...],["y0",v...],...], "types":{...}}
      const obj = parsed as Record<string, Object>;
      const columns = obj['columns'] as Object[] | undefined;
      if (columns === undefined || columns.length === 0) return [];
      const xCol: number[] = [];
      const yCol: number[] = [];
      for (const col of columns) {
        const arr = col as Object[];
        if (!Array.isArray(arr) || arr.length < 2) continue;
        const name = String(arr[0]);
        if (name === 'x') {
          for (let i = 1; i < arr.length; i++) xCol.push(Number(arr[i]));
        } else if (name.startsWith('y')) {
          for (let i = 1; i < arr.length; i++) yCol.push(Number(arr[i]));
        }
      }
      if (yCol.length === 0) return [];
      const n = xCol.length > 0 ? Math.min(xCol.length, yCol.length) : yCol.length;
      const pts: ChartPoint[] = [];
      for (let i = 0; i < n; i++) {
        pts.push(this.mkChartPoint(xCol.length > 0 ? xCol[i] : i, yCol[i]));
      }
      return pts;
    } catch (e) {
      return [];
    }
  }

  
  private mkChartPoint(t: number, v: number): ChartPoint {
    let ts = t;
    if (isNaN(ts) || ts < 0) ts = 0;
    if (ts > 100000000000) ts = ts / 1000;
    return { t: ts, v: v };
  }

  
   /**
   *  系列名优先取 names[列名], 回退 labels[索引], 再回退 #N; 失败/空 → [] */
  private parseBarGraph(graph: Object | undefined): BarItem[] {
    const json = this.graphJsonData(graph);
    if (json === undefined) return [];
    try {
      const parsed = JSON.parse(json) as Record<string, Object>;
      // null/原始值由下方访问 + catch 兜底
      const obj = parsed as Record<string, Object>;
      const columns = obj['columns'] as Object[] | undefined;
      if (columns === undefined || columns.length === 0) return [];
      const names = obj['names'] as Record<string, Object> | undefined;
      const labels = obj['labels'] as Object[] | undefined;
      const items: BarItem[] = [];
      for (const col of columns) {
        const arr = col as Object[];
        if (!Array.isArray(arr) || arr.length < 2) continue;
        const colName = String(arr[0]);
        if (colName === 'x') continue;
        let sum = 0;
        for (let i = 1; i < arr.length; i++) sum = sum + Number(arr[i]);
        let label = '';
        if (names !== undefined) {
          const nm = names[colName];
          if (nm !== undefined) label = String(nm);
        }
        if (label.length === 0 && labels !== undefined && items.length < labels.length) {
          label = String(labels[items.length]);
        }
        if (label.length === 0) label = '#' + String(items.length + 1);
        items.push({ label: this.localizeSeriesName(label), v: sum });
      }
      return items;
    } catch (e) {
      return [];
    }
  }

  
  private parsePeriodLabel(period: Object | undefined): string {
    if (period === undefined || period === null) return '';
    try {
      const p = period as Record<string, Object>;
      const start = Number(p['start_date']);
      const end = Number(p['end_date']);
      if (isNaN(start) || isNaN(end) || end <= start) return '';
      const days = Math.max(1, Math.round((end - start) / 86400));
      return this.rs('stats_recent_prefix', '近 ') + String(days) + this.rs('infoact_days_suffix', ' 天');
    } catch (e) {
      return '';
    }
  }

  // ==================== Top 成员排行解析 ====================

  
  private numOf(v: Object | undefined): number {
    if (v === undefined) return 0;
    const n = v as number;
    return typeof n === 'number' && !isNaN(n) ? n : 0;
  }

  
  private statsValueOf(raw: Object | undefined): StatsValue {
    const o = raw as Record<string, Object> | undefined;
    if (o === undefined) return { value: 0, previous: 0, growth: 0 };
    return {
      value: this.numOf(o['value']),
      previous: this.numOf(o['previous_value']),
      growth: this.numOf(o['growth_rate_percentage']),
    };
  }

  
  private async fetchUserName(id: number): Promise<string> {
    try {
      const u = await ChatFacade.get().getUser(id);
      const fn = (u['first_name'] as string) ?? '';
      const ln = (u['last_name'] as string) ?? '';
      const name = (fn + ' ' + ln).trim();
      return name.length > 0 ? name : this.rs('user', '用户 ') + String(id);
    } catch (e) {
      return this.rs('user', '用户 ') + String(id);
    }
  }

  
   /**
   *  计数 = 删消息 + 封禁 + 限制人数之和; 字段缺失/类型异常时跳过) */
  private parseTopAdmins(raw: Object | undefined): TopAdminItem[] {
    const items: TopAdminItem[] = [];
    if (raw === undefined || raw === null) return items;
    try {
      const arr = raw as Array<Record<string, Object>>;
      const n = Math.min(arr.length, 10);
      for (let i = 0; i < n; i++) {
        const o = arr[i];
        const uid = this.numOf(o['user_id']);
        if (uid <= 0) continue;
        const total = this.numOf(o['deleted_message_count']) + this.numOf(o['banned_user_count']) +
          this.numOf(o['restricted_user_count']);
        items.push({ userId: uid, totalActions: total });
      }
    } catch (e) {
      return items;
    }
    return items;
  }

  
  private parseTopInviters(raw: Object | undefined): TopInviterItem[] {
    const items: TopInviterItem[] = [];
    if (raw === undefined || raw === null) return items;
    try {
      const arr = raw as Array<Record<string, Object>>;
      const n = Math.min(arr.length, 10);
      for (let i = 0; i < n; i++) {
        const o = arr[i];
        const uid = this.numOf(o['user_id']);
        if (uid <= 0) continue;
        items.push({ userId: uid, inviteCount: this.numOf(o['added_member_count']) });
      }
    } catch (e) {
      return items;
    }
    return items;
  }

  
  private localizeSeriesName(name: string): string {
    let zh = '';
    switch (name) {
      case 'Text messages': zh = this.rs('stats_text', '文本'); break;
      case 'Media messages': zh = this.rs('stats_photo_video', '图片/视频'); break;
      case 'Stickers': zh = this.rs('stickers', '贴纸'); break;
      case 'GIFs': zh = 'GIF'; break;
      case 'Voice messages': zh = this.rs('voice', '语音'); break;
      case 'Video messages': zh = this.rs('filter_video', '视频'); break;
      case 'Other': zh = this.rs('stats_other', '其他'); break;
      case 'New members by invite': zh = this.rs('invite', '邀请'); break;
      case 'New members by links': zh = this.rs('chatheader_link', '链接'); break;
      case 'New members by location': zh = this.rs('stats_location', '定位'); break;
      case 'New members by unknown': zh = this.rs('unknown', '未知'); break;
      default: zh = name;
    }
    return zh;
  }

  
  private periodDesc(): string {
    return this.periodLabel.length > 0 ? this.rs('stats_period_prefix', '数据周期：') + this.periodLabel : this.rs('stats_period_none', '数据周期：—');
  }

  
  private colorOf(res: Resource): number {
    const host = this.getUIContext().getHostContext();
    if (host) {
      try {
        return host.resourceManager.getColorSync(res.id);
      } catch (e) {
        // 资源解析失败: 回退按 AppConfig.darkMode 取双值 — 深色主题用浅灰 (0xFF1F1F1F 深灰不可见,
        // 对齐 dark pc_text_hint 语义), 浅色主题保持原深灰 (同 WallpaperPanel 深浅色分流先例)
      }
    }
    return AppConfig.getInstance().darkMode ? 0xFF6E757D : 0xFF1F1F1F;
  }

  
  private fmtChartNum(n: number): string {
    if (n >= 1000000) return (n / 1000000).toFixed(1) + 'M';
    if (n >= 10000) return (n / 1000).toFixed(1) + 'k';
    return String(Math.round(n));
  }

  
  private fmtAxisTime(ts: number, spanSec: number): string {
    const d = new Date(ts * 1000);
    if (spanSec <= 86400) {
      const h = d.getHours();
      const m = d.getMinutes();
      return (h < 10 ? '0' + String(h) : String(h)) + ':' + (m < 10 ? '0' + String(m) : String(m));
    }
    return (d.getMonth() + 1) + '/' + d.getDate();
  }

  
  private truncLabel(s: string, max: number): string {
    if (s.length <= max) return s;
    return s.substring(0, max) + '…';
  }

  
  private drawLineChart(ctx: CanvasRenderingContext2D, pts: ChartPoint[], accent: number): void {
    const w = ctx.width;
    const h = ctx.height;
    ctx.clearRect(0, 0, w, h);
    if (pts.length === 0) return;
    const padL = 14;
    const padR = 10;
    const padT = 10;
    const padB = 18;
    let tMin = pts[0].t;
    let tMax = pts[0].t;
    let vMin = pts[0].v;
    let vMax = pts[0].v;
    for (const p of pts) {
      if (p.t < tMin) tMin = p.t;
      if (p.t > tMax) tMax = p.t;
      if (p.v < vMin) vMin = p.v;
      if (p.v > vMax) vMax = p.v;
    }
    if (vMax === vMin) {
      vMax = vMin + 1;
      vMin = Math.max(0, vMin - 1);
    } else {
      const padV = (vMax - vMin) * 0.08;
      vMax = vMax + padV;
      vMin = Math.max(0, vMin - padV);
    }
    if (vMax === vMin) vMax = vMin + 1;
    const plotW = w - padL - padR;
    const plotH = h - padT - padB;
    const span = (tMax - tMin) > 0 ? (tMax - tMin) : 1;
    const px = (t: number): number => padL + (t - tMin) / span * plotW;
    const py = (v: number): number => padT + (1 - (v - vMin) / (vMax - vMin)) * plotH;

    const textColor = this.colorOf($r('app.color.pc_text_hint'));
    const gridColor = this.colorOf($r('app.color.pc_divider'));
    ctx.font = 'normal normal 9px sans-serif';
    ctx.textBaseline = 'middle';
    // 横向网格 + 纵轴数值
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
      ctx.fillText(this.fmtChartNum(vMin + (vMax - vMin) * ratio), 1, y);
    }
    // 折线 + 数据点
    ctx.strokeStyle = accent;
    ctx.lineWidth = 2;
    ctx.beginPath();
    ctx.moveTo(px(pts[0].t), py(pts[0].v));
    for (let i = 1; i < pts.length; i++) {
      ctx.lineTo(px(pts[i].t), py(pts[i].v));
    }
    ctx.stroke();
    ctx.fillStyle = accent;
    for (const p of pts) {
      ctx.beginPath();
      ctx.arc(px(p.t), py(p.v), 2.5, 0, 2 * Math.PI);
      ctx.fill();
    }
    // X 轴首/末时间标签
    ctx.fillStyle = textColor;
    ctx.textAlign = 'left';
    ctx.fillText(this.fmtAxisTime(tMin, span), padL, h - padB / 2);
    ctx.textAlign = 'right';
    ctx.fillText(this.fmtAxisTime(tMax, span), w - padR, h - padB / 2);
  }

  
  private drawBarChart(ctx: CanvasRenderingContext2D, items: BarItem[], accent: number): void {
    const w = ctx.width;
    const h = ctx.height;
    ctx.clearRect(0, 0, w, h);
    if (items.length === 0) return;
    const padL = 14;
    const padR = 10;
    const padT = 10;
    const padB = 18;
    let vMax = 0;
    for (const it of items) {
      if (it.v > vMax) vMax = it.v;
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
    // 柱体
    const n = items.length;
    const slot = plotW / n;
    const barW = Math.max(3, Math.min(30, slot * 0.6));
    ctx.fillStyle = accent;
    for (let i = 0; i < n; i++) {
      const bh = items[i].v / vMax * plotH;
      if (bh <= 0) continue;
      ctx.fillRect(padL + slot * i + (slot - barW) / 2, padT + plotH - bh, barW, bh);
    }
    // 类别标签 (最多约 6 个, 等距取)
    ctx.fillStyle = textColor;
    ctx.textAlign = 'center';
    const step = Math.max(1, Math.ceil(n / 6));
    for (let i = 0; i < n; i += step) {
      ctx.fillText(this.truncLabel(items[i].label, 6), padL + slot * i + slot / 2, h - padB / 2);
    }
  }

  
  /** Canvas 尺寸变化重绘: onReady 仅组件首挂载触发, 之后尺寸/位置变化只走 onAreaChange
   *  (官方: "仅位置变化时只触发 onAreaChange, 不触发 onReady", ts-components-canvas-canvas.md:133);
   *  onAreaChange 布局变化即触发 (ts-universal-component-area-change-event.md:21-23) — 面板内容位于
   *  PCPageShell 的 Scroll 内, 滚动也会触发位置回调 → old/new 宽度相同即跳过, 防逐帧重绘;
   *  Area.width 单位 vp (ts-types.md #area8), 声明类型为 Length 可能非 number, 需收窄
   *  (对齐 PhotoEditor.ets:646-655 同款守卫); 重绘复用现有绘制函数 (ctx.width 随画布尺寸同步) */
  private redrawOnAreaChange(oldValue: Area, newValue: Area, kind: string): void {
    const w = newValue.width as number;
    const oldW = oldValue.width as number;
    if (typeof w !== 'number' || w <= 0 || typeof oldW !== 'number' || oldW === w) return;
    if (kind === 'member') {
      this.drawLineChart(this.memberCtx, this.memberChart, this.colorOf($r('app.color.pc_accent')));
    } else if (kind === 'message') {
      this.drawLineChart(this.messageCtx, this.messageChart, this.colorOf($r('app.color.pc_online')));
    } else if (kind === 'join') {
      this.drawBarChart(this.joinCtx, this.joinSourceChart, this.colorOf($r('app.color.pc_accent')));
    } else {
      this.drawBarChart(this.contentCtx, this.contentChart, this.colorOf($r('app.color.pc_online')));
    }
  }

  @Builder
  chartCard(title: string, subtitle: string, kind: string, dataLen: number) {
    Column() {
      Text(title)
        .fontSize(13)
        .fontWeight(FontWeight.Medium)
        .fontColor($r('app.color.pc_text'))
        .width('100%')
        .padding({ left: 4, bottom: 2 })
      Text(subtitle)
        .fontSize(10)
        .fontColor($r('app.color.pc_text_hint'))
        .width('100%')
        .padding({ left: 4, bottom: 6 })
      if (dataLen > 0) {
        if (kind === 'member') {
          Canvas(this.memberCtx)
            .width('100%')
            .height(170)
            .onReady(() => {
              this.drawLineChart(this.memberCtx, this.memberChart, this.colorOf($r('app.color.pc_accent')));
            })
            .onAreaChange((oldValue: Area, newValue: Area) => {
              this.redrawOnAreaChange(oldValue, newValue, 'member');
            })
        } else if (kind === 'message') {
          Canvas(this.messageCtx)
            .width('100%')
            .height(170)
            .onReady(() => {
              this.drawLineChart(this.messageCtx, this.messageChart, this.colorOf($r('app.color.pc_online')));
            })
            .onAreaChange((oldValue: Area, newValue: Area) => {
              this.redrawOnAreaChange(oldValue, newValue, 'message');
            })
        } else if (kind === 'join') {
          Canvas(this.joinCtx)
            .width('100%')
            .height(170)
            .onReady(() => {
              this.drawBarChart(this.joinCtx, this.joinSourceChart, this.colorOf($r('app.color.pc_accent')));
            })
            .onAreaChange((oldValue: Area, newValue: Area) => {
              this.redrawOnAreaChange(oldValue, newValue, 'join');
            })
        } else {
          Canvas(this.contentCtx)
            .width('100%')
            .height(170)
            .onReady(() => {
              this.drawBarChart(this.contentCtx, this.contentChart, this.colorOf($r('app.color.pc_online')));
            })
            .onAreaChange((oldValue: Area, newValue: Area) => {
              this.redrawOnAreaChange(oldValue, newValue, 'content');
            })
        }
      } else {
        Column() {
          Text(this.rs('stats_no_chart', '暂无图表数据')).fontSize(11).fontColor($r('app.color.pc_text_hint'))
        }
        .width('100%')
        .height(120)
        .justifyContent(FlexAlign.Center)
      }
    }
    .width('100%')
    .padding({ left: 16, right: 16, top: 12, bottom: 12 })
    .backgroundColor($r('app.color.pc_bg'))
    .borderRadius(10)
    .margin({ left: 12, right: 12, top: 8 })
  }

  // ==================== Top 成员排行卡片 ====================

  
   /**
   *  bottomMargin 控制卡片底部间距 (最后一张传 16, 其余 0) */
  @Builder
  topMemberCard(title: string, rows: TopMemberRow[], bottomMargin: number) {
    Column() {
      Text(title)
        .fontSize(13)
        .fontWeight(FontWeight.Medium)
        .fontColor($r('app.color.pc_text'))
        .width('100%')
        .padding({ left: 4, bottom: 6 })
      ForEach(rows, (row: TopMemberRow) => {
        this.topMemberRow(row.name, row.countDesc)
      }, (_row: TopMemberRow, idx: number) => String(idx))
    }
    .width('100%')
    .padding({ left: 16, right: 16, top: 12, bottom: 12 })
    .backgroundColor($r('app.color.pc_bg'))
    .borderRadius(10)
    .margin({ left: 12, right: 12, top: 8, bottom: bottomMargin })
  }

  
  @Builder
  topMemberRow(name: string, countDesc: string) {
    Row() {
      Text(name.length > 0 ? name.substring(0, 1).toUpperCase() : '?')
        .fontSize(12)
        .fontColor(Color.White)
        .width(28)
        .height(28)
        .textAlign(TextAlign.Center)
        .borderRadius(14)
        .backgroundColor($r('app.color.pc_accent'))
        .margin({ right: 8 })
      Text(name)
        .fontSize(13)
        .fontColor($r('app.color.pc_text'))
        .layoutWeight(1)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
      Text(countDesc)
        .fontSize(12)
        .fontColor($r('app.color.pc_text_secondary'))
    }
    .width('100%')
    .padding({ top: 6, bottom: 6 })
  }

  /** R32 收口: 统计内容 (原 build 内 const stats 局部, ArkTS build 内禁 const; 快照语义保留) */
  @Builder
  statsBody(stats: ChatStatsView | undefined) {
  if (this.loading) {
    Column() {
      Text(this.rs('loading', '加载中…')).fontSize(13).fontColor($r('app.color.pc_text_hint'))
    }
    .width('100%')
    .layoutWeight(1)
    .justifyContent(FlexAlign.Center)
  } else if (this.noPermission) {
    Column() {
      SymbolGlyph(SYM_LOCK).fontSize(32).margin({ bottom: 10 })
      Text(this.rs('stats_admin_only', '仅群主/管理员可查看统计')).fontSize(13).fontColor($r('app.color.pc_text_hint'))
    }
    .width('100%')
    .layoutWeight(1)
    .justifyContent(FlexAlign.Center)
  } else if (this.loadFailed) {
    // 加载失败态: 文案 + 重试按钮 (对齐 EventLogPanel 失败态范式)
    Column() {
      Text(this.rs('stats_load_failed', '统计加载失败')).fontSize(13).fontColor($r('app.color.pc_text_hint'))
      Text(this.rs('export_retry', '重试'))
        .fontSize(13)
        .fontColor($r('app.color.pc_accent'))
        .margin({ top: 8 })
        .onClick(() => { this.load(); })
    }
    .width('100%')
    .layoutWeight(1)
    .justifyContent(FlexAlign.Center)
  } else if (this.noData || stats === undefined) {
    // 空数据态 (基本群/统计不可用): 与失败/无权限区分
    Column() {
      Text(this.rs('stats_none', '暂无统计数据')).fontSize(13).fontColor($r('app.color.pc_text_hint'))
    }
    .width('100%')
    .layoutWeight(1)
    .justifyContent(FlexAlign.Center)
  } else {
    // 原 Scroll 内 Column 内容 (概览 4 宫格 / 图表 / Boost / Top 排行)
    Column() {
      // 概览 4 宫格
      Row() {
        this.statCell(this.rs('chatheader_members', '成员'), stats.memberCount)
        this.statCell(this.isChannel ? this.rs('stats_avg_views', '平均浏览') : this.rs('message_hint', '消息'),
          this.isChannel ? this.channelViewMean : stats.messageCount)
      }
      .width('100%')
      .backgroundColor($r('app.color.pc_bg'))
      .borderRadius(10)
      .margin({ left: 12, right: 12, top: 12 })
      Row() {
        this.statCell(this.isChannel ? this.rs('stats_avg_shares', '平均分享') : this.rs('stats_views', '浏览量'),
          this.isChannel ? this.channelShareMean : stats.viewerCount)
        this.statCell(this.isChannel ? this.rs('stats_avg_reactions', '平均反应') : this.rs('stats_speakers', '发言者'),
          this.isChannel ? this.channelReactionMean : stats.senderCount)
      }
      .width('100%')
      .backgroundColor($r('app.color.pc_bg'))
      .borderRadius(10)
      .margin({ left: 12, right: 12, top: 8 })

      // 图表区: Canvas 折线/柱状, 数据为统计响应图表 JSON 解析结果 (频道无消息内容分布图 → 语言分布)
      this.chartCard(this.rs('stats_member_growth', '成员增长'), this.periodDesc(), 'member', this.memberChart.length)
      this.chartCard(this.isChannel ? this.rs('stats_message_interactions', '消息互动') : this.rs('stats_message_growth', '消息增长'), this.periodDesc(), 'message', this.messageChart.length)
      this.chartCard(this.rs('stats_new_member_sources', '新成员来源'), this.periodDesc(), 'join', this.joinSourceChart.length)
      this.chartCard(this.isChannel ? this.rs('stats_language_dist', '语言分布') : this.rs('stats_content_dist', '消息内容分布'), this.periodDesc(), 'content', this.contentChart.length)

      // Boost 状态
      if (this.boost !== undefined) {
        Row() {
          // Boost 状态图标 (已替换 SYM_ARROW_UP_RIGHT, 原 🚀 无 rocket 符号)
          SymbolGlyph(SYM_ARROW_UP_RIGHT)
            .fontSize(18)
            .width(32)
            .fontColor([$r('app.color.pc_text_secondary')])
          Column() {
            Text(this.rs('stats_boost_level_prefix', 'Boost 等级 ') + String(this.boost.level))
              .fontSize(14)
              .fontColor($r('app.color.pc_text'))
            Text(this.rs('stats_boost_earned_prefix', '已获得 ') + String(this.boost.boostCount) + this.rs('stats_boost_count_suffix', ' 个 Boost') +
              (this.boost.nextLevelCount > 0 ? this.rs('stats_boost_next_prefix', ' · 距下一级还差 ') + String(this.boost.nextLevelCount) : this.rs('stats_boost_maxed', ' · 已满级')))
              .fontSize(11)
              .fontColor($r('app.color.pc_text_hint'))
              .margin({ top: 2 })
            Text(this.rs('stats_premium_ratio_prefix', 'Premium 成员占比 ') + this.boost.premiumMemberPercent.toFixed(1) + '%')
              .fontSize(11)
              .fontColor($r('app.color.pc_text_hint'))
              .margin({ top: 2 })
          }
          .layoutWeight(1)
          .margin({ left: 8 })
          .alignItems(HorizontalAlign.Start)
        }
        .width('100%')
        .padding({ left: 16, right: 16, top: 12, bottom: 12 })
        .backgroundColor($r('app.color.pc_bg'))
        .borderRadius(10)
        .margin({ left: 12, right: 12, top: 8 })
      }

      // Top 成员排行: 管理员/邀请者/发送者 三段列表, 全空时显示占位提示
      if (this.adminRows.length + this.inviterRows.length + this.senderRows.length === 0) {
        Column() {
          Text(this.rs('stats_no_ranking', '暂无成员排行数据')).fontSize(12).fontColor($r('app.color.pc_text_hint'))
        }
        .width('100%')
        .padding({ top: 16, bottom: 16 })
        .justifyContent(FlexAlign.Center)
        .backgroundColor($r('app.color.pc_bg'))
        .borderRadius(10)
        .margin({ left: 12, right: 12, top: 8, bottom: 16 })
      } else {
        if (this.adminRows.length > 0) {
          // 图标: 🏆 Top 管理员 为卡片标题字符串, 保留
          this.topMemberCard(this.rs('stats_top_admins', '🏆 Top 管理员'), this.adminRows, 0)
        }
        if (this.inviterRows.length > 0) {
          // 图标: 👥 Top 邀请者 为卡片标题字符串, 保留
          this.topMemberCard(this.rs('stats_top_inviters', '👥 Top 邀请者'), this.inviterRows, 0)
        }
        if (this.senderRows.length > 0) {
          // 图标: 💬 Top 发送者 为卡片标题字符串, 保留
          this.topMemberCard(this.rs('stats_top_senders', '💬 Top 发送者'), this.senderRows, 16)
        }
      }
    }
    .width('100%')
  }
  }

  build() {
    PCPageShell({
      mode: 'back',
      title: this.rs('stats_title', '群统计'),
      onBack: () => { this.onClose(); },
      contentTopPadding: 0,
      // 原根背景 pc_header (白) → contentBg 铺满内容视口 (scroll/plain 容器均支持)
      contentBg: $r('app.color.pc_header')
    }) {
      Column() {
        // R32 收口: 内容提取 @Builder statsBody (ArkTS build 内禁 const 局部; 快照语义保留)
        this.statsBody(this.stats)
        // 内容分支已移入 statsBody (R32 收口)
    }
  }
}
}
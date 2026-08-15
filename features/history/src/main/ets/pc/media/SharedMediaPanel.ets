import { TDLibService, formatFileSize, rs, IntentRouter, RouteResult, UiStore } from '@tgoh/core';
import { MediaViewerSession, ViewerItem } from '@tgoh/video'; // R64-V3: 查看器会话迁 @tgoh/video
import { tdMessageToTGMessage } from '@tgoh/core';
import { TGMessage, MessageType } from '@tgoh/core';
// 网格右键菜单「跳消息」: 复用 History.jumpToMessage 定位 (与消息列表跳转同款)
import { History } from '@tgoh/core';
// 多账号切换事件订阅 (切号兜底清零/重载, 见 switchAccountCb)
import { NotificationCenter, TGEvent } from '@tgoh/core';
import { MediaStore } from '@tgoh/core';
import { FileSaver } from '@tgoh/core';
import { MediaJumpCalendar } from './MediaJumpCalendar';
import { MediaPlayer, PlayerProgressListener, PlayerState, PlayerStateListener } from '@tgoh/video'; // R64-V3: 播放器迁 @tgoh/video
import { formatPosMs, formatHistoryDate } from '@tgoh/utils';
import { TGTabChips } from '@tgoh/uicomponents';
import { TGPanelHeader } from '@tgoh/uicomponents';
import { pasteboard, deviceInfo } from '@kit.BasicServicesKit';
import { common } from '@kit.AbilityKit';
import { promptAction } from '@kit.ArkUI';
import { SYM_CALENDAR } from '@tgoh/uicomponents';
import { ForwardPanel } from '@tgoh/uicomponents';
import { SharedMediaDataSource } from '@tgoh/core';
import { SharedMediaGrid } from './SharedMediaGrid';
import { SharedVoiceList } from './SharedVoiceList';
import { SharedDocList } from './SharedDocList';
import { SharedLinkList } from './SharedLinkList';

/**
 * PC 风共享媒体面板 (4 栏最右扩展列, 参照 tdesktop shared media)
 * - 当前会话的图片/视频/文件/音乐/语音/链接按分类 Tab 展示
 *   (音乐 tab 走 audio filter 真实拉取, 修复 P0-3 音频媒体不可见)
 * - 图片点击打开查看器; 语音/音频点击直接播放 (行内 ⏸/▶ + 进度 + 当前行高亮, 面板外播放同步); 文件点击下载到本地
 * - 媒体网格 Ctrl+滚轮/Ctrl± 键盘调整列数 (3↔4↔5)
 * - 长尾优化: 全部 Tab 均 LazyForEach 虚拟化 + cachedCount (媒体量大时不再全量渲染)
 * - 搜索框 (300ms 防抖): 当前 tab 内文本搜索, 复用分页游标, 清空恢复常规列表
 * - 日历跳转: 顶栏📅按钮弹浮层 (快捷日期 + CalendarPicker), 按日期定位媒体列表
 * - 各 tab 渲染已拆出子组件: SharedMediaGrid (媒体网格) / SharedVoiceList (语音+音乐) /
 *   SharedDocList (文件) / SharedLinkList (链接); 页面级状态 (加载/搜索/日期定位/播放态)
 *   与 SharedMediaDataSource 数据源语义保留本文件, 数据源类本体在 SharedMediaDataSource.ets
 */

@ComponentV2
export struct SharedMediaPanel {

  @Param onClose: () => void = () => {};
  @Local tab: string = 'media';          // 'media' | 'docs' | 'music' | 'voice' | 'links'
  @Local items: TGMessage[] = [];
  @Local loading: boolean = false;
  /** 分页游标 (searchChatMessages 返回的 next_from_message_id, <=0 表示无更多) */
  @Local nextFromId: number = 0;
  /** 加载更多进行中 (防重复触发) */
  @Local loadingMore: boolean = false;
  /** 共享媒体搜索 — 输入框原始文本 (受控 TextInput) */
  @Local searchInput: string = '';
  /** 已生效的搜索词 (空 = 常规列表模式) */
  @Local searchQuery: string = '';
  /** 搜索防抖定时器 (300ms) */
  private searchTimer: number = -1;
  /** 缩略图预下载调度定时器 id 数组 (aboutToDisappear 逐个清理, 防面板销毁后链式 setTimeout 继续下载) */
  private preloadTimerIds: number[] = [];
  /** 搜索序列号 (防过期搜索/分页响应覆盖新结果) */
  private searchSeq: number = 0;
  /** 日历浮层开关 (顶栏📅按钮; 选中/确认逻辑在 MediaJumpCalendar 组件内) */
  @Local calOpen: boolean = false;
  /** 已生效的定位日期 (unix 秒, 当日 0 点; 0=未定位, 顶栏 chip 显示) */
  @Local jumpDate: number = 0;
  /** 日期定位进行中 (网格区域显示加载态, 防 onReachEnd 并发翻页) */
  @Local jumping: boolean = false;
  /** 媒体网格滚动器 (跳转后 scrollToIndex 定位到结果首项, HistoryPanel 同款; 传入 SharedMediaGrid) */
  // Grid 的 scroller 是位置参数 (Grid(scroller)), 非 GridOptions 字段
  private gridScroller: Scroller = new Scroller();
  /** 日期定位最大翻页数 (100 条/页 × 100 页 ≈ 1 万条, 防极端长尾历史无限翻页) */
  private static readonly MAX_JUMP_PAGES: number = 100;
  @Local errText: string = '';
  /** 语音/音乐行转发目标 (语音右键菜单 转发; <=0 不启用转发浮层) */
  @Local voiceFwdChatId: number = 0;
  @Local voiceFwdMsgId: number = 0;
  /** 转发 Sheet 显隐 (bindSheet $$ 双向绑定 — 遮罩点击/下滑/✕ 收起自动复位;
   *  onDisappear 再清目标上下文, 二次打开无残留, 契约 §3 #10) */
  @Local voiceFwdOpen: boolean = false;
  /** 语音/音频行内播放态 (复用 MediaPlayer 单例, 与 MediaBubble 同一播放器) */
  @Local voicePlaying: boolean = false;
  @Local voicePos: number = 0;
  @Local voiceDur: number = 0;
  /** 本面板触发的播放路径 (状态守卫: 其他气泡/面板的播放不驱动本面板 UI) */
  private voicePlayPath: string = '';
  /** 播放器当前路径镜像 (@Local: 状态回调改写即驱动行内高亮刷新 — Idle 清路径等
   *  voicePlaying 无变化的路径事件也能重渲染, 防「暂停后外部 stop」残留高亮;
   *  面板外气泡/查看器播放列表内同文件时, 行内高亮/⏸图标同样跟随, G02 播放态同步) */
  @Local voiceCurPath: string = '';
  /** 本面板发起播放中 (跳过 playAudio 内部 stop 产生的 Idle 事件, 防误清播放态) */
  private voiceStarting: boolean = false;
  /** 播放进度回调 (多播源守卫: 仅播放器当前路径与镜像一致时更新行内进度, 含面板外播放列表内同文件) */
  private voiceProgCb: PlayerProgressListener = (pos: number, dur: number) => {
    const mp = MediaPlayer.getInstance();
    if (mp.getCurrentPath() !== this.voiceCurPath) return;
    this.voicePos = pos;
    this.voiceDur = dur;
  };
  /** 播放状态回调 (MediaBubble stateCb 同款多气泡同步: 路径匹配的行更新高亮, 播放态与播放器同步) */
  private voiceStateCb: PlayerStateListener = (state: PlayerState) => {
    const mp = MediaPlayer.getInstance();
    // 镜像播放器当前路径 (G02 播放态同步: 面板外发起的播放, 列表内同文件行同样高亮/⏸)
    this.voiceCurPath = mp.getCurrentPath();
    const isMine: boolean = this.voicePlayPath.length > 0 && mp.getCurrentPath() === this.voicePlayPath;
    if (state === PlayerState.Playing) {
      // 播放器确实在播: 行图标置 ⏸ (无论是否本面板发起; 非本面板发起时由 voiceCurPath 精确匹配行)
      this.voicePlaying = true;
      if (!isMine && this.voicePlayPath.length > 0) {
        // 其他文件开始播放 (本面板之外): 本面板播放目标失效
        this.voicePlayPath = '';
      }
    } else if (state === PlayerState.Paused) {
      // 暂停统一复位 ▶ (面板外播放暂停同样同步, 行内状态不再依赖 isMine)
      this.voicePlaying = false;
    } else if (state === PlayerState.Ended || state === PlayerState.Error) {
      this.voicePlaying = false;
      if (isMine) this.voicePlayPath = '';
    } else if (state === PlayerState.Idle) {
      // 播放器被外部停止 (MediaViewer 等): 清本面板播放态; 自身发起的内部 stop 用 voiceStarting 跳过
      if (!this.voiceStarting && this.voicePlayPath.length > 0) {
        this.voicePlayPath = '';
        this.voicePlaying = false;
      }
      // 播放器已无路径 (stop 先清 currentPath 再发 Idle), 行高亮随镜像清除
      this.voiceCurPath = '';
    }
  };
  private ds: SharedMediaDataSource = new SharedMediaDataSource();
  /** 打开链唯一真源 (契约 §4.2): 本组件只读 selectedChatId/generation, 不写 */
  @Local ui: UiStore = UiStore.getInstance();
  /** 已加载的会话 id, 仅切换会话才重载 (原每次 notify 发 searchChatMedia RPC) */
  private loadedChatId: number = -1;
  /** MediaStore 任务变更监听 (缩略图下载完成/失败 → 自增 thumbTick 驱动网格重渲染) */
  private tasksCb: () => void = () => {
    this.thumbTick = this.thumbTick >= 0x7FFFFFFF ? 0 : this.thumbTick + 1;
  };
  /** 缩略图下载事件计数 (@Local: 自增触发 GridItem 重渲染, 消除占位图永不刷新的"加载慢"观感; 传入 SharedMediaGrid) */
  @Local thumbTick: number = 0;
  /** Grid 是否已抢过一次键盘焦点 (防 loading 重建 Grid 反复触发 onAppear 打断搜索输入) */
  private gridFocused: boolean = false;
  /** 切会话仅在 UiStore.selectedChatId 变时 reload (契约 §3.8/§4.2):
   *  打开链唯一入口 openChat 写本字段; 同会话高频通知/同值重开不再重载 */
  @Monitor('ui.selectedChatId')
  private onSelectedChatChanged(): void {
    const id = this.ui.selectedChatId;
    if (id !== this.loadedChatId) {
      this.reload();
    }
  }
  /** 多账号切换 → UiStore 清零 + 强制重载 (MainWindow Ready→Ready 切号不重建本组件,
   *  靠本订阅兜底): closeChat 使 selectedChatId 归 0 → @Monitor 同步触发 reload(0) 清空
   *  旧账号媒体; loadedChatId 复位防新旧账号选中会话 id 相同 (0→N→0→N 中间态) 跳过重载。
   *  事件在 AccountManager.switchTo 末尾 post; 若其已调 UiStore.reset, closeChat 为幂等 no-op。 */
  private switchAccountCb: (index: Object) => void = (index: Object) => {
    UiStore.getInstance().closeChat();
    this.loadedChatId = -1;
    this.reload();
  };

  aboutToAppear(): void {
    // 切会话由 @Monitor('ui.selectedChatId') 驱动, 不再订阅 Dialogs fanout; 首屏加载见下方 reload()
    // 订阅播放器状态/进度 (行内播放态; 退订在 aboutToDisappear)
    MediaPlayer.getInstance().onProgress(this.voiceProgCb);
    MediaPlayer.getInstance().onStateChange(this.voiceStateCb);
    // 订阅媒体下载任务变更 (缩略图落盘后网格立即刷新; 退订在 aboutToDisappear)
    MediaStore.getInstance().onTasksChanged(this.tasksCb);
    // 初始同步播放器现状 (打开面板时气泡可能正在播列表内同文件: 行高亮/⏸图标按实际状态显示)
    const mp0 = MediaPlayer.getInstance();
    this.voiceCurPath = mp0.getCurrentPath();
    this.voicePlaying = mp0.getState() === PlayerState.Playing;
    // 多账号切换 → 兜底清零/重载 (@Monitor 主路径 + 本订阅兜底, 见 switchAccountCb)
    NotificationCenter.getInstance().observe(TGEvent.SwitchAccount, this.switchAccountCb);
    this.reload();
  }

  aboutToDisappear(): void {
    // 退订多账号切换订阅 (与 aboutToAppear 配对, 防泄漏)
    NotificationCenter.getInstance().remove(TGEvent.SwitchAccount, this.switchAccountCb);
    MediaPlayer.getInstance().removeProgressListener(this.voiceProgCb);
    MediaPlayer.getInstance().removeStateListener(this.voiceStateCb);
    MediaStore.getInstance().removeTasksChanged(this.tasksCb);
    // 清理搜索防抖定时器 (防面板销毁后过期回调)
    if (this.searchTimer >= 0) {
      clearTimeout(this.searchTimer);
      this.searchTimer = -1;
    }
    // 清理缩略图预下载调度定时器链 (面板销毁后不再继续调度下载)
    for (const tid of this.preloadTimerIds) {
      clearTimeout(tid);
    }
    this.preloadTimerIds = [];
  }

  /** 当前会话唯一真源: UiStore.selectedChatId (契约 §4.2, 不再读 Dialogs 选中态) */
  private currentChatId(): number {
    return this.ui.selectedChatId;
  }

  /** tab → TDLib 搜索过滤器 (reload/loadMore/日期定位共用; 音乐独立 audio filter, 修复 P0-3 音频不可见) */
  private currentFilter(): string {
    if (this.tab === 'docs') return 'document';
    if (this.tab === 'links') return 'url';
    if (this.tab === 'voice') return 'voiceNote';
    if (this.tab === 'music') return 'audio';
    return 'photoAndVideo';
  }

  /** 滚动到底加载下一页 (此前固定 60 条无分页, 大媒体列表只能看最早一批; 搜索态带 query) */
  private async loadMore(): Promise<void> {
    if (this.loading || this.loadingMore || this.jumping || this.nextFromId <= 0) return;
    const chatId = this.currentChatId();
    if (chatId === 0) return;   // 群/频道 chatId 为负, 仅拦 0 (未打开会话)
    this.loadingMore = true;
    const seq = this.searchSeq;   // 捕获序列号, 搜索提交后丢弃在途分页
    try {
      const res = await TDLibService.getInstance().searchChatMedia(chatId, this.currentFilter(), 60, this.nextFromId, this.searchQuery);
      if (seq !== this.searchSeq) return;   // 过期分页响应丢弃 (已有新搜索/重载)
      const more = this.filterMedia((res['messages'] as Record<string, Object>[]) ?? [], chatId);
      if (more.length > 0) {
        this.items = this.items.concat(more);
        // 增量追加 (onDataAdd 只刷新新增区段, 不再全量 onDataReloaded 重建网格/丢滚动位)
        this.ds.append(more);
      }
      this.nextFromId = Number(res['next_from_message_id'] ?? 0);
      this.preloadThumbs();
    } catch (e) {
      // 分页失败静默 (已有数据保留)
    } finally {
      this.loadingMore = false;   // 始终复位 (防止阻塞后续 loadMore)
    }
  }

  private async reload(): Promise<void> {
    const chatId = this.currentChatId();
    // 会话切换: 停止本面板发起的语音播放并清播放态 (防旧会话语音跨会话继续播)
    if (chatId !== this.loadedChatId && this.voicePlayPath.length > 0) {
      MediaPlayer.getInstance().stop().catch(() => {});
      this.voicePlayPath = '';
      this.voicePlaying = false;
      this.voiceCurPath = '';   // stop 的 Idle 事件稍后到达, 这里同步复位镜像防窗口期误匹配
      this.voicePos = 0;
      this.voiceDur = 0;
    }
    this.loadedChatId = chatId;   // 先记录 (同会话 notify 不再重载); 失败时 catch 复位为 -1, 后续 notify 因 id 变化重试
    // 常规列表重载清除日期定位 (切会话/切 tab/搜索/清除 chip); 同时复位定位加载态
    this.jumpDate = 0;
    this.jumping = false;
    // 序列号递增, 丢弃过期响应 (搜索连续提交/切 tab/切会话时防旧结果覆盖)
    this.searchSeq += 1;
    const seq = this.searchSeq;
    if (chatId === 0) {   // 群/频道 chatId 为负, 仅拦 0 (未打开会话)
      this.items = [];
      this.ds.update([]);
      this.loading = false;
      // 会话未打开 (重开/切号早退): 清搜索态与日期定位, 防旧搜索词/定位残留到下次打开
      // (防抖定时器一并取消, 防其稍后触发把旧搜索词重新带回搜索态)
      if (this.searchTimer >= 0) {
        clearTimeout(this.searchTimer);
        this.searchTimer = -1;
      }
      this.searchQuery = '';
      this.searchInput = '';
      this.jumpDate = 0;
      // 清残留错误文案 (会话被移除后空态不复用上次失败信息)
      this.errText = '';
      return;
    }
    this.loading = true;
    this.errText = '';
    try {
      // 搜索态带 query (空 = 常规列表; query 透传由 TDLibService.searchChatMedia 第 5 参提供)
      const res = await TDLibService.getInstance().searchChatMedia(chatId, this.currentFilter(), 60, 0, this.searchQuery);
      if (seq !== this.searchSeq) return;   // 过期响应丢弃
      const list = this.filterMedia((res['messages'] as Record<string, Object>[]) ?? [], chatId);
      this.items = list;
      this.ds.update(list);
      // 记录分页游标 (<=0 表示无更多, 停止 onReachEnd)
      this.nextFromId = Number(res['next_from_message_id'] ?? 0);
      // 静默预下载缩略图 (并发 3 节流, 与 History 一致)
      this.preloadThumbs();
    } catch (e) {
      if (seq === this.searchSeq) {
        this.errText = rs('shared_load_failed_prefix', '加载失败: ') + JSON.stringify(e);
        this.items = [];
        this.ds.update([]);
        // 复位 loadedChatId: 否则同会话后续 notify 判定 id 未变永不重试, 面板卡"加载失败"
        this.loadedChatId = -1;
      }
    } finally {
      if (seq === this.searchSeq) {
        this.loading = false;
        // 一并复位定位态: 在途 jumpToDate 已被本次 reload 的序列号作废, 其 finally 不再复位
        this.jumping = false;
      }
    }
  }

  private preloadThumbs(): void {
    // 新调度前清理上一轮链 (reload/切 tab/日期定位会多次调度, 防 timer 链只增不减长期累积)
    for (const tid of this.preloadTimerIds) {
      clearTimeout(tid);
    }
    this.preloadTimerIds = [];
    const store = MediaStore.getInstance();
    let idx = 0;
    const worker = (): void => {
      if (idx >= this.items.length) return;
      const m = this.items[idx];
      idx = idx + 1;
      // 链接/文件/语音/音乐行均无缩略图展示 (音乐行样式同语音, 不显示封面), 不预下载
      if (this.tab === 'links' || this.tab === 'docs' || this.tab === 'voice' || this.tab === 'music') return;
      // 网格封面优先用缩略图 (仅 Photo 允许回退本体; 视频无缩略图显示 SYM_FILM 占位,
      // 避免为网格封面全量下载数百 MB 视频文件)
      let fid = m.thumbFileId;
      if (fid <= 0 && this.isPhoto(m) && m.mediaFileRef && m.mediaFileRef.tdFileId > 0) {
        fid = m.mediaFileRef.tdFileId;
      }
      if (fid > 0 && !store.hasLocal(fid)) {
        store.download(fid, 5).catch(() => { /* 忽略 */ });
      }
      // 定时器 id 入数组, 面板销毁时逐个清理 (防链式 setTimeout 在销毁后继续调度)
      const tid = setTimeout(worker, 120) as number;
      this.preloadTimerIds.push(tid);
    };
    for (let i = 0; i < 3; i++) {
      worker();
    }
  }

  /** 搜索输入 → 300ms 防抖后生效; 清空立即恢复常规列表 */
  private onSearchInput(v: string): void {
    this.searchInput = v;
    if (this.searchTimer >= 0) {
      clearTimeout(this.searchTimer);
      this.searchTimer = -1;
    }
    const q = v.trim();
    if (q.length === 0) {
      // 清空: 立即恢复常规列表 (已在常规模式则无操作)
      if (this.searchQuery.length > 0) {
        this.searchQuery = '';
        this.reload();
      }
      return;
    }
    this.searchTimer = setTimeout(() => {
      this.searchTimer = -1;
      if (q !== this.searchQuery) {
        this.searchQuery = q;
        this.reload();
      }
    }, 300) as number;
  }

  /** 当前 tab 的搜索/分页结果过滤 (reload/loadMore/日期定位共用) */
  private filterMedia(raw: Record<string, Object>[], chatId: number): TGMessage[] {
    const out: TGMessage[] = [];
    for (const m of raw) {
      const tg = tdMessageToTGMessage(m, chatId);
      if (this.tab === 'links') {
        if (tg.text.length > 0) {
          out.push(tg);
        }
      } else if (this.tab === 'voice') {
        // voiceNote filter 只回语音消息; Audio 由音乐 tab (audio filter) 独立拉取
        // (P0-3 修复: 原 voice 分支的 Audio 判定是死代码, 音频永远到不了该分支)
        if (tg.mediaType === MessageType.Voice) {
          out.push(tg);
        }
      } else if (this.tab === 'music') {
        // 音乐 tab: audio filter 结果过滤 (防 API 意外混入其它媒体类型)
        if (tg.mediaType === MessageType.Audio) {
          out.push(tg);
        }
      } else if (tg.isMedia) {
        out.push(tg);
      }
    }
    return out;
  }

  /** 顶栏📅按钮 → 打开日历浮层 (预选日期由 MediaJumpCalendar 按 jumpDate/今天初始化) */
  private openCalendar(): void {
    this.calOpen = true;
  }

  /** 清除日期定位 (chip 点击), 恢复完整列表 */
  private clearJump(): void {
    this.reload();
  }

  /** 空态文案 (定位态与常规/搜索态区分; 音乐 tab 特化「暂无音乐」) */
  private emptyText(): string {
    if (this.searchQuery.length > 0) return rs('shared_no_match', '未找到匹配的内容');
    if (this.jumpDate > 0) return rs('shared_none_after_date', '该日期之后暂无共享媒体');
    if (this.tab === 'music') return rs('shared_no_music', '暂无音乐');
    return rs('shared_none', '暂无共享媒体');
  }

  /** 按日期定位 — 翻页逼近目标日。本 fork 的 searchChatMessages 无 offset_date,
   *  仅 from_message_id 游标 (td_api.tl 已核对), 故客户端逐页走直到越过目标日:
   *  结果 = 该日及之后全部媒体 (新→旧), 顶栏 chip 标记定位点, 网格滚动到首项。
   *  与搜索互斥 (清搜索词), 与 searchSeq 协同防过期响应。 */
  private async jumpToDate(ts: number): Promise<void> {
    const chatId = this.currentChatId();
    if (chatId === 0) return;   // 群/频道 chatId 为负, 仅拦 0 (未打开会话)
    this.jumpDate = ts;
    this.calOpen = false;
    // 清搜索态 (搜索防抖/生效词), 递增序列号使在途搜索与分页过期
    this.searchInput = '';
    if (this.searchTimer >= 0) {
      clearTimeout(this.searchTimer);
      this.searchTimer = -1;
    }
    this.searchQuery = '';
    this.searchSeq += 1;
    const seq = this.searchSeq;
    // 在途 reload 已被本次 jumpToDate 的序列号作废, 其 finally 不再复位 loading, 这里兜底置 false
    // (否则 loading 永久为 true, UI 卡在"加载中…"直到下一次 reload)
    this.loading = false;
    this.jumping = true;
    this.errText = '';
    try {
      const list: TGMessage[] = [];
      let cursor: number = 0;
      let page = 0;
      while (page < SharedMediaPanel.MAX_JUMP_PAGES) {
        page += 1;
        const res = await TDLibService.getInstance().searchChatMedia(chatId, this.currentFilter(), 100, cursor, '');
        if (seq !== this.searchSeq) return;   // 过期响应丢弃 (清除/搜索/切 tab 后)
        const more = this.filterMedia((res['messages'] as Record<string, Object>[]) ?? [], chatId);
        // 本页内首个早于目标日的项即为边界: 仅保留 >= 目标日部分 (含当日)
        let keep = more.length;
        for (let i = 0; i < more.length; i++) {
          if (more[i].date < ts) {
            keep = i;
            break;
          }
        }
        for (let i = 0; i < keep; i++) {
          list.push(more[i]);
        }
        cursor = Number(res['next_from_message_id'] ?? 0);
        if (cursor <= 0) break;          // 已到最早
        if (keep < more.length) break;   // 已越过目标日边界
      }
      this.items = list;
      this.ds.update(list);
      this.nextFromId = cursor;   // 从定位点继续分页 (onReachEnd 加载更早媒体)
      this.preloadThumbs();
      if (page >= SharedMediaPanel.MAX_JUMP_PAGES) {
        this.getUIContext().getPromptAction().showToast({ message: rs('shared_early_date_note', '该日期较早, 已定位到最近可加载范围') });
      }
      // 网格滚动到结果首项 (等 LazyForEach 渲染完成, HistoryPanel scrollToIndex 同款延迟;
      // 定时器 id 纳入 preloadTimerIds, 面板销毁时随链清理)
      if (this.tab === 'media') {
        const tid = setTimeout(() => {
          this.gridScroller.scrollToIndex(0, false);
        }, 80) as number;
        this.preloadTimerIds.push(tid);
      }
    } catch (e) {
      if (seq === this.searchSeq) {
        this.errText = rs('shared_jump_failed_prefix', '定位失败: ') + JSON.stringify(e);
      }
    } finally {
      if (seq === this.searchSeq) {
        this.loading = false;
        this.jumping = false;
      }
    }
  }

  private switchTab(t: string): void {
    if (this.tab === t) return;
    // 取消未生效的搜索防抖 (tab 切换以当前已提交搜索词重新加载)
    if (this.searchTimer >= 0) {
      clearTimeout(this.searchTimer);
      this.searchTimer = -1;
    }
    this.tab = t;
    this.items = [];
    this.reload();
  }

  private localPath(m: TGMessage): string {
    if (!m.mediaFileRef || m.mediaFileRef.tdFileId <= 0) return '';
    return MediaStore.getInstance().getLocalPath(m.mediaFileRef.tdFileId);
  }

  /** 打开查看器: 本 tab 已加载的照片/视频进导航列表, 未下载项 path='' + fileId>0 合法入列
   *  (契约 §2.2: 调用方不再本地挂 MediaViewer, 只调 MediaViewerSession.open — MainWindow 根
   *  Cover 唯一挂载; 查看器侧下载/流式/缩放手势接管, 图片不再面板内先下完再开) */
  private openMedia(m: TGMessage): void {
    const chatId = this.currentChatId();
    // 群/频道 chatId 为负, 仅拦 0 (未打开会话)
    if (chatId === 0) return;
    const items: ViewerItem[] = [];
    let index: number = -1;
    for (const t of this.items) {
      // 按 kind 过滤: 仅照片/视频进查看器 (语音/音乐/文件/链接不误入; GIFv 视频 stickerFormat='gif' → kind 'gif')
      if (!this.isPhoto(t) && !this.isVideo(t)) continue;
      const ref = t.mediaFileRef;
      if (!ref || ref.tdFileId <= 0) continue;
      const local = MediaStore.getInstance().getLocalPath(ref.tdFileId);
      items.push({
        kind: this.isPhoto(t) ? 'photo' : (t.stickerFormat === 'gif' ? 'gif' : 'video'),
        path: local,
        // 未下载项 path='' + fileId>0 (契约 §2.2 边界: path 空时必须 fileId>0); 已下载恒 0
        fileId: local.length > 0 ? 0 : ref.tdFileId,
        messageId: t.id,
        chatId: t.dialogId !== 0 ? t.dialogId : chatId,
        width: t.mediaWidth,
        height: t.mediaHeight,
        caption: t.mediaCaption,
        mime: t.mediaMimeType,
        size: t.mediaSize,
        spoiler: t.mediaSpoiler ?? false,
        stickerFormat: t.stickerFormat,
      });
      if (t === m) {
        index = items.length - 1;
      }
    }
    if (items.length === 0 || index < 0) {
      // 点击项不在已加载媒体列表 (理论不可达): 不打开, 提示兜底
      this.getUIContext().getPromptAction().showToast({ message: rs('media_viewer_file_unavailable', '文件不可用') });
      return;
    }
    MediaViewerSession.getInstance().open({ items, index, chatId, messageId: m.id, source: 'shared' });
  }

  private async downloadItem(m: TGMessage): Promise<void> {
    const ref = m.mediaFileRef;
    if (!ref || ref.tdFileId <= 0) return;
    try {
      // L5: 用户显式点"下载到本地缓存" → 显式等待档 p16 (R8 翻转后数字大=高优先,
      // 不再落默认 p1 最低档排在头像 p2/预取 p4 之后)
      const p = await MediaStore.getInstance().download(ref.tdFileId, 16);
      if (p.length > 0) {
        this.getUIContext().getPromptAction().showToast({ message: rs('shared_downloaded', '已下载到本地缓存') });
      } else {
        this.getUIContext().getPromptAction().showToast({ message: rs('download_failed', '下载失败') });
      }
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: rs('download_failed', '下载失败') });
    }
  }

  /** 复制链接 (右键菜单用) */
  private async copyLink(m: TGMessage): Promise<void> {
    try {
      // 官方语义: createData 构造纯文本记录 + setData 异步写系统剪贴板 — 写免权限 (读才需受限权限/PasteButton);
      // setData 失败走 reject → catch 提示 (FIX-16 TGMediaInfoCard 同款范式)
      const data = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, m.text);
      await pasteboard.getSystemPasteboard().setData(data);
      this.getUIContext().getPromptAction().showToast({ message: rs('link_copied', '链接已复制') });
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: rs('copy_failed', '复制失败') });
    }
  }

  /** 打开链接 (PC 点击链接行为; 原为点击复制, 复制移入右键菜单) */
  private handleMessageLink(m: TGMessage): void {
    let url = m.text.trim();
    // 提取文本中第一个 http(s):// 链接 (tdesktop 打开首链接)
    let start = -1;
    const i1 = url.indexOf('https://');
    const i2 = url.indexOf('http://');
    if (i1 >= 0 && (i2 < 0 || i1 < i2)) start = i1;
    else if (i2 >= 0) start = i2;
    if (start >= 0) {
      url = url.substring(start).split(' ')[0].split('\n')[0];
    }
    if (url.length === 0) return;
    try {
      // IntentRouter 单入口: http(s) → WantHost.openLink; t.me/tg:// → 内部跳转;
      // 无匹配应用 → r.handled=false → toast 提示
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      IntentRouter.getInstance().route(url, { context: ctx, from: 'bubble' }).then((r: RouteResult) => {
        if (!r.handled) {
          this.getUIContext().getPromptAction().showToast({ message: rs('shared_open_link_failed', '无法打开链接') });
        }
      });
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: rs('shared_open_link_failed', '无法打开链接') });
    }
  }

  private isPhoto(m: TGMessage): boolean {
    return m.mediaType === MessageType.Photo;
  }

  private isVideo(m: TGMessage): boolean {
    return m.mediaType === MessageType.Video;
  }

  /** Grid 首次出现: 抢一次键盘焦点 (loading 结束重建 Grid 会再次触发 onAppear, 不再抢,
   *  避免打断搜索框输入 / 切 tab 后强制抢焦点; gridFocused 守卫防反复触发) */
  private onGridAppeared(): void {
    if (!this.gridFocused) {
      this.gridFocused = true;
      // focusControl.requestFocus 已废弃, 改用 UIContext 焦点控制器; 失败延迟重试兜底
      // (MediaViewer 同款; 重试定时器纳入 preloadTimerIds, 面板销毁时随链清理)
      try {
        this.getUIContext().getFocusController().requestFocus('sharedMediaGrid');
      } catch (e) {
        const tid = setTimeout(() => {
          try {
            this.getUIContext().getFocusController().requestFocus('sharedMediaGrid');
          } catch (e2) {
            // 仍失败则放弃 (Ctrl± 快捷键暂时不可用, 不影响其他功能)
          }
        }, 200) as number;
        this.preloadTimerIds.push(tid);
      }
    }
  }

  /** 语音行转发 (右键菜单 转发; 拉起 bindSheet 转发 Sheet — ForwardPanel 卡片, 契约 §2.1.A「转发目标 → Sheet」;
   *  与 MediaViewer 查看器转发同款组件) */
  private forwardVoice(m: TGMessage): void {
    const chatId = this.currentChatId();
    // chatId 群/频道可为负, 仅拦 0 (会话未打开)
    if (chatId === 0 || m.id <= 0) return;
    this.voiceFwdChatId = chatId;
    this.voiceFwdMsgId = m.id;
    this.voiceFwdOpen = true;
  }

  /** 关闭转发 Sheet: 复位开关与目标上下文 (ForwardPanel ✕/转发完成回调 → 本方法; 系统收起路径见 onDisappear) */
  private closeVoiceFwd(): void {
    this.voiceFwdOpen = false;
    this.voiceFwdChatId = 0;
    this.voiceFwdMsgId = 0;
  }

  /** 平板/2in1 判断 (deviceInfo 设备类型; 手机恒 detents 形态, 契约 §2.1.A;
   *  同模块惯例见 TGMediaPanels.ets / TGMusicBubble.ets / TGVoiceBubble.ets) */
  private isTabletOr2in1(): boolean {
    const t: string = deviceInfo.deviceType;
    return t === 'tablet' || t === '2in1';
  }

  /** 转发 Sheet 内容 (ForwardPanel 卡片自包含, 垂直居中; 遮罩/拖拽条/关闭钮由 bindSheet 系统承载) */
  @Builder
  forwardSheetBuilder() {
    Column() {
      ForwardPanel({
        fromChatId: this.voiceFwdChatId,
        messageIds: [this.voiceFwdMsgId],
        onClose: (): void => { this.closeVoiceFwd(); }
      })
    }
    .width('100%')
    .height('100%')
    .justifyContent(FlexAlign.Center)
  }

  /** 转发 Sheet 形态 (契约 §2.1.A): 手机 LARGE 全屏 (P2 评估: ForwardPanel 卡片高 560/
   *  上限 85%, 固定内容区最坏 ~450vp 超 MEDIUM (~50% 屏高) 裁底 → 改 LARGE 全量容纳);
   *  平板/2in1 CENTER 固定宽 380vp (360-420 区间内,
   *  与 TGMediaPanels 同宽; ForwardPanel 卡片 maxWidth 400 在 380 Sheet 内约 350vp, 与桌面扩展列原视觉一致);
   *  onDisappear 复位全部转发 @Local (契约 §3 #10, 二次打开无残留) */
  private voiceFwdSheetOptions(): SheetOptions {
    if (this.isTabletOr2in1()) {
      return {
        preferType: SheetType.CENTER,
        width: 380,
        height: '85%',
        showClose: true,
        dragBar: true,
        onDisappear: (): void => {
          this.voiceFwdOpen = false;
          this.voiceFwdChatId = 0;
          this.voiceFwdMsgId = 0;
        }
      };
    }
    return {
      detents: [SheetSize.LARGE],
      showClose: true,
      dragBar: true,
      onDisappear: (): void => {
        this.voiceFwdOpen = false;
        this.voiceFwdChatId = 0;
        this.voiceFwdMsgId = 0;
      }
    };
  }

  /** 语音行删除 (右键菜单 删除; 撤回/仅本端确认对话框, 与 MediaViewer 查看器删除同款;
   *  删除成功重载列表, 服务端 updateDeleteMessages 回灌为兜底) */
  private confirmVoiceDelete(m: TGMessage): void {
    const chatId = this.currentChatId();
    // 群/频道 chatId 为负, 仅拦 0 (未打开会话) — 契约执行规则 #3
    if (chatId === 0 || m.id <= 0) {
      this.getUIContext().getPromptAction().showToast({ message: rs('shared_delete_no_ctx', '无法删除: 缺少消息上下文') });
      return;
    }
    this.getUIContext().getPromptAction().showDialog({
      title: rs('delete_msg_title', '删除消息'),
      message: rs('delete_msg_confirm', '「撤回」将对所有会话成员可见并删除;「仅本端」只影响本地显示'),
      buttons: [
        { text: rs('cancel', '取消'), color: $r('app.color.pc_text_secondary') },
        { text: rs('delete_local_btn', '仅本端'), color: $r('app.color.pc_text') },
        { text: rs('revoke_btn', '撤回'), color: $r('app.color.pc_red') },
      ],
    }).then(async (res: promptAction.ShowDialogSuccessResponse) => {
      if (res.index === 1) {
        // 仅本端: 失败保留行 (防"删了"实际没删)
        try {
          await TDLibService.getInstance().deleteMessages(chatId, [m.id], false);
          this.reload();
        } catch (e) {
          this.getUIContext().getPromptAction().showToast({ message: rs('delete_failed', '删除失败') });
        }
      } else if (res.index === 2) {
        try {
          await TDLibService.getInstance().deleteMessages(chatId, [m.id], true);
          this.reload();
        } catch (e) {
          this.getUIContext().getPromptAction().showToast({ message: rs('revoke_failed', '撤回失败, 消息可能已超时或无权限') });
        }
      }
    });
  }

  /** 分享文件: 未下载先下载, 再拉起系统分享面板 */
  private async shareItem(m: TGMessage): Promise<void> {
    const ref = m.mediaFileRef;
    if (ref === undefined || ref.tdFileId <= 0) return;
    let local = MediaStore.getInstance().getLocalPath(ref.tdFileId);
    if (local.length === 0) {
      try {
        // L5: 用户显式点"分享" → 先下载再拉起系统分享面板, 显式等待档 p16
        // (R8 翻转后数字大=高优先, 不再落默认 p1 最低档排在头像 p2/预取 p4 之后)
        local = await MediaStore.getInstance().download(ref.tdFileId, 16);
      } catch (e) {
        local = '';
      }
    }
    if (local.length === 0) {
      this.getUIContext().getPromptAction().showToast({ message: rs('shared_share_download_failed', '下载失败, 无法分享') });
      return;
    }
    FileSaver.shareOut(local, m.mediaMimeType);
  }

  /** 语音/音频元信息 (时长 + 大小) */
  private voiceMeta(m: TGMessage): string {
    const parts: string[] = [];
    if (m.mediaDuration > 0) {
      const min = Math.floor(m.mediaDuration / 60);
      const sec = m.mediaDuration % 60;
      parts.push(min + ':' + (sec < 10 ? '0' : '') + sec);
    }
    if (m.mediaSize > 0) {
      // R40 FIX-07: 原 KB/MB 两档内联已删, 改调公共 formatFileSize (含 B 档与 GB 档)
      parts.push(formatFileSize(m.mediaSize));
    }
    return parts.join(' · ');
  }

  /** 该语音行是否为播放器当前播放目标 (路径实时比对, MediaPlayer 同源路径; 不限本面板发起) */
  private isVoiceCurrent(m: TGMessage): boolean {
    if (this.voiceCurPath.length === 0) return false;
    const local = this.localPath(m);
    return local.length > 0 && MediaPlayer.getInstance().getCurrentPath() === local;
  }

  /** 行元信息 — 播放目标行显示实时进度 (pos / dur), 其余显示时长+大小 */
  private voiceMetaDisplay(m: TGMessage): string {
    if (this.isVoiceCurrent(m) && this.voiceDur > 0) {
      return formatPosMs(this.voicePos) + ' / ' + formatPosMs(this.voiceDur);
    }
    return this.voiceMeta(m);
  }

  /** 行点击播放/暂停/续播 (MediaBubble toggleAudio 同款; 外部停止后重新点击即重播) */
  private toggleVoice(m: TGMessage): void {
    const mp = MediaPlayer.getInstance();
    if (this.isVoiceCurrent(m)) {
      if (mp.getState() === PlayerState.Playing) {
        mp.pause();
      } else if (mp.getState() === PlayerState.Paused) {
        mp.resume();
      }
      return;
    }
    // 非本文件播放中 (或播放器已停): 走 playVoiceFile (流式优先, 失败降级全量下载后播)
    this.playVoiceFile(m);
  }

  /** 语音播放: 流式优先 (R61, 设计文档 §9) — 未下载语音 playAudioStreaming 边下边播
   *  (前缀就绪即出声, 慢网不再等整段下载), 失败降级全量下载后播; 已下载直接全量
   *  (无流式必要, 避免 staging 重建开销)。MediaPlayer.getCurrentPath 在流式成功后即为
   *  staging/partial 路径, voicePlayPath 语义沿用。意图代数守卫 (R53 F016 同款,
   *  TGVoiceBubble 同范式): 流式/下载等待期间被更新意图取代则跳过兜底, 防迟到链
   *  压掉用户当前播放。播放期间可能切换会话: 完成后校验会话未变才更新播放态, 否则
   *  丢弃并停掉刚发起的播放 (防旧会话语音跨会话续播)。 */
  private async playVoiceFile(m: TGMessage): Promise<void> {
    const ref = m.mediaFileRef;
    if (!ref || ref.tdFileId <= 0) return;
    const chatId = this.currentChatId();   // 捕获发起会话
    const mp = MediaPlayer.getInstance();
    this.voiceStarting = true;
    try {
      // 流式优先: 仅未下载时尝试
      let started: boolean = false;
      // R53 F016 同款意图代数快照 (TGVoiceBubble 同范式): playAudioStreaming 入口将 +1;
      // 流式/下载等待期间用户点了其他语音/停止会再次 +1 → 凭代数判定「被更新意图取代」,
      // 跳过兜底全量播放 (防迟到流式链压掉用户当前播放)。已下载直连 (不走流式入口,
      // 无 +1) 时守卫基线是 intent0 本身, 流式尝试过则基线是 intent0+1 — 下方守卫按
      // streamTried 取对应基线, 否则已下载路径恒判定「被取代」而静默不播 (回归)
      const intent0 = mp.getIntentGen();
      const localPath = MediaStore.getInstance().getLocalPath(ref.tdFileId);
      const streamTried: boolean = localPath.length === 0;
      if (streamTried) {
        started = await mp.playAudioStreaming(ref.tdFileId, 0, m.id, chatId);
      }
      // 流式失败/已下载: 全量下载后播 (原链路)
      if (!started) {
        // L5: 用户显式点语音行播放 → 流式失败降级全量, 显式等待档 p16 (与 TGMusicBubble/
        // TGVoiceBubble L5 同档; R8 翻转后数字大=高优先, 不再落默认 p1 最低档)
        const p = await MediaStore.getInstance().download(ref.tdFileId, 16);
        if (p.length === 0) {
          this.getUIContext().getPromptAction().showToast({ message: rs('shared_voice_download_failed', '语音下载失败') });
          return;
        }
        // 下载期间会话已切换 (reload 已换 loadedChatId): 丢弃本次播放
        if (this.currentChatId() !== chatId || this.loadedChatId !== chatId) {
          return;
        }
        // 下载期间被更新意图取代 (点了其他语音/停止): 跳过兜底, 不复活旧播放。
        // 基线 = intent0 + (走过流式入口 ? 1 : 0): 已下载直连无入口递增, 期望仍为 intent0
        if (mp.getIntentGen() !== intent0 + (streamTried ? 1 : 0)) {
          return;
        }
        started = await mp.playAudio(p);
      }
      // 本次发起的播放路径 (流式成功 = staging/partial 路径, voicePlayPath 语义沿用;
      // 会话切换守卫与兜底复位共用, 语义同原 getCurrentPath)
      const p: string = started ? mp.getCurrentPath() : '';
      // 播放期间会话已切换: 丢弃 (防旧会话语音跨会话续播)。启动完成于切换之后时
      // (reload 的 voicePlayPath 守卫拦不到在途启动的播放), 若播放器当前路径仍是本次
      // 发起的路径则一并停止; 路径已被更新的播放取代时不动 (防误杀新播放)
      if (this.currentChatId() !== chatId || this.loadedChatId !== chatId) {
        if (started && p.length > 0 && mp.getCurrentPath() === p) {
          mp.stop().catch(() => {});
        }
        return;
      }
      if (started && p.length > 0) {
        this.voicePlayPath = p;
        // 状态回调为准, 此处兜底立即显示播放态 (Playing 事件稍后到达)
        this.voicePlaying = true;
        return;
      }
      // playAudio/playAudioStreaming 返回 false = 播放失败或被更新的播放取代 (快速连点/切歌),
      // 不再无条件置播放态。失败时 MediaPlayer 已同步置 Error 态并清 currentPath,
      // 这里兜底复位本面板播放态 + 提示; 被取代时 (state 非 Error) 不提示, 新播放已接管 UI
      if (this.voicePlayPath === p || p.length === 0) {
        this.voicePlayPath = '';
        this.voicePlaying = false;
      }
      if (mp.getState() === PlayerState.Error) {
        this.getUIContext().getPromptAction().showToast({ message: rs('play_failed', '播放失败') });
      }
    } catch (e) {
      this.voicePlayPath = '';
      this.voicePlaying = false;
      this.getUIContext().getPromptAction().showToast({ message: rs('play_failed', '播放失败') });
    } finally {
      this.voiceStarting = false;
    }
  }

  build() {
    Stack() {
      Column() {
        // 顶栏: 标题 + 收起 (组件化拆分 → TGPanelHeader)
        TGPanelHeader({
          title: rs('shared_title', '共享媒体'),
          onClose: (): void => { this.onClose(); }
        })

        // Tab 切换 (组件化拆分 → TGTabChips)
        TGTabChips({
          tabs: [
            { key: 'media', label: rs('media', '媒体') },
            { key: 'docs', label: rs('file', '文件') },
            { key: 'music', label: rs('shared_music_tab', '音乐') },
            { key: 'voice', label: rs('voice', '语音') },
            { key: 'links', label: rs('chatheader_link', '链接') },
          ],
          active: this.tab,
          onSelect: (v: string): void => { this.switchTab(v); }
        })
        .backgroundColor($r('app.color.pc_bg'))

        // 共享媒体搜索框 (300ms 防抖) + 顶栏📅日历按钮/定位日期 chip (单行工具条)
        Row() {
          TextInput({ placeholder: rs('shared_search_hint', '搜索共享媒体'), text: this.searchInput })
            .height(36)
            .fontSize(14)
            .borderRadius(8)
            .backgroundColor($r('app.color.pc_header'))
            .layoutWeight(1)
            .onChange((v: string) => {
              this.onSearchInput(v);
            })
          if (this.jumpDate > 0) {
            // 已定位到某日期: chip 显示定位点, 点击清除恢复完整列表
            Row() {
              Text(formatHistoryDate(this.jumpDate))
                .fontSize(12)
                .fontColor($r('app.color.pc_selected_text'))
              Text(' ✕')
                .fontSize(12)
                .fontColor($r('app.color.pc_selected_text'))
            }
            .height(36)
            .padding({ left: 10, right: 10 })
            .margin({ left: 8 })
            .borderRadius(8)
            .backgroundColor($r('app.color.pc_accent'))
            .alignItems(VerticalAlign.Center)
            .onClick(() => {
              this.clearJump();
            })
          } else {
            // 日历按钮 (弹浮层: 快捷日期 + CalendarPicker)
            Row() {
              SymbolGlyph(SYM_CALENDAR)
                .fontSize(14)
                .fontColor([$r('app.color.pc_text_secondary')])
            }
            .width(36)
            .height(36)
            .justifyContent(FlexAlign.Center)
            .margin({ left: 8 })
            .backgroundColor($r('app.color.pc_hover'))
            .borderRadius(8)
            .onClick(() => {
              this.openCalendar();
            })
            .accessibilityText(rs('shared_calendar', '日历'))
          }
        }
        .width('100%')
        .margin({ left: 12, right: 12, top: 8, bottom: 6 })
        .alignItems(VerticalAlign.Center)

        if (this.loading || this.jumping) {
          Column() {
            Text(this.jumping ? rs('shared_locating', '定位中…') : rs('loading', '加载中…')).fontSize(13).fontColor($r('app.color.pc_text_hint'))
          }
          .width('100%')
          .layoutWeight(1)
          .justifyContent(FlexAlign.Center)
        } else if (this.errText.length > 0) {
          Column() {
            Text(this.errText).fontSize(12).fontColor($r('app.color.pc_red')).padding(16)
          }
          .width('100%')
          .layoutWeight(1)
          .justifyContent(FlexAlign.Center)
        } else if (this.items.length === 0) {
          Column() {
            // 搜索态空态文案与常规列表区分; 定位态文案
            Text(this.emptyText())
              .fontSize(13)
              .fontColor($r('app.color.pc_text_hint'))
          }
          .width('100%')
          .layoutWeight(1)
          .justifyContent(FlexAlign.Center)
        } else if (this.tab === 'links') {
          // 链接列表 (LazyForEach 虚拟化)
          SharedLinkList({
            ds: this.ds,
            onOpen: (m: TGMessage): void => { this.handleMessageLink(m); },
            onCopy: (m: TGMessage): void => { this.copyLink(m); },
            onLoadMore: (): void => { this.loadMore(); }
          })
        } else if (this.tab === 'media') {
          // 媒体网格 (缩略图, LazyForEach 虚拟化; 列数 3↔4↔5 Ctrl+滚轮/Ctrl± 调整 + 日期定位滚动 → SharedMediaGrid)
          SharedMediaGrid({
            ds: this.ds,
            scroller: this.gridScroller,
            thumbTick: this.thumbTick,
            onGridAppeared: (): void => { this.onGridAppeared(); },
            onOpenMedia: (m: TGMessage): void => { this.openMedia(m); },
            // 网格右键菜单三动作接线 (SharedMediaGrid 上抛; 转发/删除复用语音行既有方法, 逻辑与消息类型无关)
            onJumpToMessage: (m: TGMessage): void => { History.getInstance().jumpToMessage(m.id); },
            onForward: (m: TGMessage): void => { this.forwardVoice(m); },
            onDelete: (m: TGMessage): void => { this.confirmVoiceDelete(m); },
            onLoadMore: (): void => { this.loadMore(); }
          })
        } else if (this.tab === 'voice' || this.tab === 'music') {
          // 语音/音乐列表 (音乐复用语音行样式; 音乐 tab 由 audio filter 真实拉取, P0-3 修复)
          SharedVoiceList({
            ds: this.ds,
            isMusic: this.tab === 'music',
            playing: this.voicePlaying,
            onToggle: (m: TGMessage): void => { this.toggleVoice(m); },
            isCurrent: (m: TGMessage): boolean => { return this.isVoiceCurrent(m); },
            metaText: (m: TGMessage): string => { return this.voiceMetaDisplay(m); },
            onForward: (m: TGMessage): void => { this.forwardVoice(m); },
            onDelete: (m: TGMessage): void => { this.confirmVoiceDelete(m); },
            onLoadMore: (): void => { this.loadMore(); }
          })
        } else {
          // 文件列表 (LazyForEach 虚拟化)
          SharedDocList({
            ds: this.ds,
            onDownload: (m: TGMessage): void => { this.downloadItem(m); },
            onShare: (m: TGMessage): void => { this.shareItem(m); },
            onCopyLink: (m: TGMessage): void => { this.copyLink(m); },
            onLoadMore: (): void => { this.loadMore(); }
          })
        }
      }

      // 语音行转发已迁 bindSheet (语音/网格右键菜单 转发): 见根 Stack bindSheet + forwardSheetBuilder,
      // 弃用原「全屏遮罩 Stack + 布尔显隐」浮层 (契约 §2.1.A 转发目标 → Sheet; §3 #2#4#10 清零)

      // 日历定位浮层 (移至 MediaJumpCalendar 组件; 快捷日期/日历选择同组件内)
      if (this.calOpen) {
        MediaJumpCalendar({
          initialTs: this.jumpDate,
          onClose: () => {
            this.calOpen = false;
          },
          onJump: (ts: number) => {
            this.jumpToDate(ts);
          }
        })
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor($r('app.color.pc_bg'))
    // 转发目标 Sheet (契约 §2.1.A「转发目标 → bindSheet」/ §3.11): 系统弹层承载, 与挂载点尺寸/位置无关 —
    // 手机 LARGE 全屏 (P2: ForwardPanel 固定内容区最坏 ~450vp 超 MEDIUM 裁底, 见 voiceFwdSheetOptions),
    // 平板/2in1 CENTER 固定宽 (voiceFwdSheetOptions);
    // 关闭路径: 遮罩点击/下滑/✕/转发完成 → $$ 写回 voiceFwdOpen=false + onDisappear 复位目标上下文 (契约 §3 #10)
    .bindSheet($$this.voiceFwdOpen, this.forwardSheetBuilder(), this.voiceFwdSheetOptions())
  }
}

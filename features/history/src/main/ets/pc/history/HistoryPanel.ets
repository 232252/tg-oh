import { TGMessage, ForumTopicInfo, MessageType, createBlankMessage, rs } from '@tgoh/core';
import { ChatFacade } from '@tgoh/core';
import { SavedMessagesTopic, SavedMessagesTopicType } from '@tgoh/core';
import { History } from '@tgoh/core';
import { Dialogs, DialogsListener } from '@tgoh/core';
import { MediaStore } from '@tgoh/core';
import { FileSaver } from '@tgoh/core';
import { UpdateHub } from '@tgoh/core';
import { MediaPlayer, PlayerContextListener, PlayerState } from '@tgoh/video'; // R64-V3: 播放器迁 @tgoh/video
import { MessageRow } from '../../message/row/MessageRow';
import { AlbumBubble } from '../../message/row/AlbumBubble';
import { HistoryDataSource, HistoryRenderItem } from '../../message/list/HistoryDataSource';
import { buildItems, appendItems, isTailAppend, countMessages } from '../../message/list/HistoryItemsBuilder';
import { HistoryActions, HistoryActionsHost, truncateQuoteText } from './HistoryActions';
import { TGPlayerBar } from './TGPlayerBar';
// R64-2c: 保守抽取拆分 (行为零变化) — 相册右键菜单/引用段高亮/收藏夹搜索 chips/回底浮条
// R65-G4: 第二轮纯移动拆分 (行为零变化) — 收藏夹搜索浮层/搜索输入条/顶部横幅组/多选条/
// 日期跳转浮层/输入区/左缘返回热区/消息菜单接线
import { AlbumContextMenu } from './AlbumContextMenu';
import { QuoteHighlight, QuoteRange } from './QuoteHighlight';
import { FloatBadge } from './FloatBadge';
import { SavedSearchPanel, SavedSearchItem } from './SavedSearchPanel';
import { SavedSearchInputBar } from './SavedSearchInputBar';
import { ChatBanners, PinnedItem } from './ChatBanners';
import { SelectModeBar } from './SelectModeBar';
import { DateJumpCalendar } from './DateJumpCalendar';
import { ComposerArea } from './ComposerArea';
import { LeftEdgeBackZone } from './LeftEdgeBackZone';
import { MessageMenuHost } from './MessageMenuHost';
import { WebAppPanelState } from '../media/WebAppPanel';
import { MenuActionType } from '../../message/row/MessageMenuItems';
import { ForwardPanel } from '@tgoh/uicomponents';
import { ShareGamePanel } from './ShareGamePanel';
import { SavedTagsPicker, SavedTagItem, fetchSavedTags } from '@tgoh/uicomponents';
import { ScheduledMessagesPanel } from './ScheduledMessagesPanel';
import { UserProfilePanel } from '@tgoh/uicomponents';
import { ThemeManager } from '@tgoh/uicomponents'; // R39 FIX-04: 深色态来源 (主题渐变深色轨)
import { ReactionListPanel } from './ReactionListPanel';
import { EditHistoryPanel } from './EditHistoryPanel'; // F07: 编辑历史面板 (时间线列表; getMessageEditHistory 引擎不可达的本地快照展示)
import { GroupCallPanel } from './GroupCallPanel';
import { MessageReadersPanel } from '../info/MessageReadersPanel';
import { TDLibService } from '@tgoh/core';
import { tdUserToTGUser } from '@tgoh/core';
import { tdMessageToTGMessage, mediaTypeLabel } from '@tgoh/core';
import { TGUser } from '@tgoh/core';
import { TGChatActionBar } from '@tgoh/core';
import { AppConfig } from '@tgoh/core';
import { chatWallpaperKey, ChatBgChangedPayload } from '@tgoh/core';
import { ChatThemeStore } from '@tgoh/core'; // R39 FIX-04: 会话主题缓存 (updateChatTheme 订阅消费; 背景渐变)
import { NotificationCenter, TGEvent } from '@tgoh/core';
import { SelectModeState } from '@tgoh/core';
import { UiStore } from '@tgoh/core'; // P0 打开链: 唯一入口 UiStore.openChat + generation (契约 §4.2)
// v3 查看器 (契约 §2.2/§4): 唯一真源 MediaViewerSession (commons/core/state, Cover 挂 MainWindow 根);
// 本面板不再条件挂载 MediaViewer, 打开只写 Session — ViewerItem 合同 (kind/path 可空/fileId 可 0/
// path 空时 fileId 必须 >0)
import { MediaViewerSession, ViewerItem } from '@tgoh/video'; // R64-V3: 查看器会话迁 @tgoh/video
// v3 返回栈 (契约 §2.1 第 7 层): 本面板不再订阅 BackRequested 自己消化返回; 左缘热区与顶栏 ←
// 同一返回入口 BackDispatcher.handle() 已随左缘热区迁 LeftEdgeBackZone.ets (R65-G4)
import { formatHistoryDate, formatClock, rsPlural } from '@tgoh/utils';
import { TGDateDivider } from '../../ui/panels/TGDateDivider';
import { TGUnreadDivider } from '../../ui/panels/TGUnreadDivider';
import { TGEmptyChatState } from '../../ui/panels/TGStatusView';
import { TGLoadError } from '../../ui/panels/TGStatusView';
import { TGChatConnBar } from '../../ui/panels/TGChatConnBar';
import { TGReportTextModal } from '../../ui/panels/TGReportTextModal';
import { TGFloatDateBadge } from '../../ui/panels/TGFloatDateBadge';
import { TGEmptyMessages } from '../../ui/panels/TGStatusView';
import { display, promptAction, window } from '@kit.ArkUI'; // Y21: window 键盘高度监听 (keyboardHeightChange)
import { deviceInfo } from '@kit.BasicServicesKit'; // P2 自适应: 转发面板 Sheet 形态判定 (平板/2in1 → CENTER, 契约 §2.1.A)
import { common } from '@kit.AbilityKit'; // Y21: getLastWindow 入参类型 (getHostContext 断言 UIAbilityContext)
import { PerfMonitor } from '@tgoh/core';
import { GroupCallController, GroupCallPhase } from '@tgoh/core';
import { PCStatusBar } from '@tgoh/uicomponents';
import { toFileUri } from '@tgoh/utils';
import { fileIo as fs } from '@kit.CoreFileKit';
import { Logger } from '@tgoh/utils';

/** H-15/PC_16: 多选数量上限 (tdesktop config.h MaxSelectedItems=100, 批量转发/删除等操作上限) */
const L: Logger = Logger.module('HistoryPanel');
const MAX_SELECTED_ITEMS: number = 100;

/** PC_19 回复跳转返回栈深度上限 (保守 5, 超出丢弃最旧; 防连续跳转无限膨胀) */
const MAX_REPLY_RETURN_DEPTH: number = 5;

/** F20: 群成员角色缓存 TTL (5min): 角色变动频率低, 命中未过期直接返回, 过期首个可见行触发重查 */
const SENDER_ROLE_TTL_MS: number = 5 * 60 * 1000;

// R65-G4: PinnedItem 接口随 ChatBanners 迁 ChatBanners.ets; SavedSearchItem 接口随
// SavedSearchPanel 迁 SavedSearchPanel.ets (纯移动, 均非 export, 无外部引用)

/** 24-3b: 收藏夹搜索入口桥 (子区条 SavedTopicsPanel 搜索框 → 本面板 'savedsearch' 浮层)。
 *  跨模块通道: mainwindow 依赖 @tgoh/history (MainWindowChatColumn 同款), 面板侧
 *  import { SavedSearchBridge } 提交 query; 本面板 aboutToAppear 注册回调消费、卸载注销。
 *  不新增 TGEvent 枚举值 (NotificationCenter 非 FIX-24-3b 所有权, 避免批内改共享文件)。
 *  request 返回是否被消费 (本面板未挂载/已卸载时 false, 调用侧兜底提示)。 */
export class SavedSearchBridge {
  private static cb: ((query: string) => void) | null = null;

  /** 注册消费回调 (HistoryPanel.aboutToAppear 注册; 传 null 注销, 防悬空回调持有已销毁实例) */
  static register(cb: ((query: string) => void) | null): void {
    SavedSearchBridge.cb = cb;
  }

  /** 提交搜索 (query 为原始输入, 消费侧去空白并校验非空) */
  static request(query: string): boolean {
    const cb = SavedSearchBridge.cb;
    if (cb !== null) {
      cb(query);
      return true;
    }
    return false;
  }
}

// ===== v3 返回栈: 聊天内浮层查询/关闭桥 (契约 §2.1 第 7 层) =====
// 本面板不再 observe(BackRequested) 自己消化返回 (契约强制规则: 返回唯一入口 BackDispatcher,
// 禁止多订阅者协商 consumed)。第 7 层 (聊天内浮层: 多选/消息菜单/资料/反应列表/日期跳转/
// 编辑历史/群通话/overlayPage 路由; WebApp 归第 5 层 isWebAppOpen/webAppBack) 由
// BackDispatcher 经本文件导出函数查询并逐层关闭;
// 查看器归 MediaViewerSession (第 3 层), 系统 Sheet 归第 0 层 (bindSheet $$ 双向绑定自动复位)。
// 实现对齐 SettingsPanel.hasSettingsSubPanel 范式: 组件 aboutToAppear 注册 / aboutToDisappear
// 注销, 面板卸载后查询恒 false — 无粘滞布尔残留 (契约 §2.1 禁止粘滞布尔当分层输入)。
let chatOverlayGetter: (() => boolean) | null = null;
let chatOverlayCloser: (() => void) | null = null;

/** BackDispatcher 第 7 层查询: 聊天内浮层任一打开 = true (多选/消息菜单/资料/反应列表等) */
export function isAnyChatOverlayOpen(): boolean {
  return chatOverlayGetter !== null && chatOverlayGetter();
}

/** BackDispatcher 第 7 层执行: 关闭最上层聊天内浮层; 面板未挂载时 no-op */
export function closeChatOverlay(): void {
  if (chatOverlayCloser !== null) {
    chatOverlayCloser();
  }
}

/** 回复/跳转返回锚 (PC_19 跳转返回栈): 跳转入口 push 的来源 — 会话 id + 来源首个可见消息 id (0=停在底部)。
 *  锚自含 dialogId → 跨会话跳转 (转发来源) 返回同样可用。 */
interface ReplyReturnAnchor {
  dialogId: number;
  msgId: number;
}

/** 引用跳转上下文 (R10 12-2 quote 渲染收尾): 点击带引用块消息的回复预览时登记,
 *  跳转落地后 (consumeJumpAndHighlight) 在目标消息原文中校验引用片段。 */
interface QuoteJumpContext {
  targetId: number;      // 被回复消息 id (跳转目标)
  quoteText: string;     // 引用片段 (TGMessage.replyQuoteText)
  quotePosition: number; // 引用片段在目标原文中的偏移 (UTF-16 code units; 0=未知)
}

/** 反应者列表弹窗状态 */
interface ReactionListState {
  chatId: number;
  messageId: number;
  emoji: string;
  /** 自定义表情 id (TDLib reactionTypeCustomEmoji; 普通 emoji 反应为空串) */
  customEmojiId: string;
}

/** F07: 编辑历史弹窗状态 (「已编辑」标记点击置位) */
interface EditHistoryState {
  chatId: number;
  messageId: number;
}

/** M15: 跨会话媒体时间戳跳转目标 (handleMediaTimestamp 跨会话分支登记, 落地后消费) */
interface MediaTimestampTarget {
  msgId: number;
  seconds: number;
}

/** FIX-37c: 群通话面板打开状态 (服务消息点击/会话头部入口共用; GroupCallPanel 消费) */
interface GroupCallState {
  chatId: number;
  /** 群组通话 id (服务消息携带; 0=由控制器经 chat.video_chat 解析) */
  groupCallId: number;
  /** 会话标题 (打开瞬间快照; 控制器通话标题就绪后以其为准) */
  title: string;
  /** 频道直播 (isChannel; 标题/角标区分直播 vs 语音聊天) */
  isLiveStream: boolean;
  /** 定时通话预约时间 (unix 秒; 0=非定时) */
  scheduledDate: number;
  /** R15-37g: 头部入口创建模式 (无活动时组织者"开始语音聊天" → 面板先 create 再 join) */
  start: boolean;
}

/** F20: 群成员角色缓存条目 (角色标识 + 写入时间戳, 供 5min TTL 过期判定) */
interface SenderRoleEntry {
  role: string;
  ts: number;
}

/** F20: rebuildList 返回值 — list + append/prevMsgsLen (自发送判定用) + 滚动决策快照
 *  (atBottom/prevLen/prevMsgCount 均为列表重建前的值, 须在 items 重赋值前捕获) */
interface RebuildResult {
  list: HistoryRenderItem[];
  append: boolean;
  prevMsgsLen: number;
  prevLen: number;
  prevMsgCount: number;
  atBottom: boolean;
}

/**
 * PC 风消息面板 (参照 tdesktop history widget)
 * - 绑定 History 数据中枢, 实时追加 (收/发/编辑/已读)
 * - 自动滚底 (新消息), 上滑加载更早
 * - 底部 Composer 发送 (Enter)
 */
// reusePool='shared' 运行时 ReferenceError: __ReusePool is not defined
// (同 DialogsScreen 修复); 移除后回退默认页内复用池, API 26 设备功能不受影响
// 注: freezeWhenInactive 官方默认 false (ts-custom-component-parameter.md:32), 显式 false 行为正确
@ComponentV2
export struct HistoryPanel {

  /** i18n: 复数文案取词 (rsPlural 三级回退; host 空守卫防 getHostContext()! 非空断言, 与 rs 同款模式) */
  private rsPluralText(key: string, n: number, fallback: string): string {
    const host = this.getUIContext().getHostContext();
    if (host) {
      return rsPlural(host.resourceManager, key, n, fallback);
    }
    return fallback;
  }

  /** 手机 1 栏模式 (无左栏) — 空状态提示去掉"← 从左侧"的 PC 语义。
   *  G1 修复: 由普通成员改为 @Prop — 单树化 (1栏/多栏常驻) 后 compact 变化仍可感知;
   *  跨栏重建场景下 @Prop 初始化同样正确 */
  @Param compact: boolean = false;
  /** L5 重建: 选中会话 id (MainWindow 单一真源状态透传; @Watch 直开 History.open —
   *  中栏刷新不再依赖 Dialogs fanout → MainWindow.onChangeCb 的 5 跳间接联动链) */
  @Param chatId: number = 0;
  /** P0 打开链 (契约 §4.2): UiStore 单例引用 — @Local 持有 + @Monitor('uiStore.generation')
   *  观察打开代次 (openChat 每次自增, 同会话重复点击也变化 → 面板重开不再依赖 @Monitor 同值不触发)。
   *  UiStore 为 @ObservedV2 @Trace, @Monitor 官方支持观察 @Local 持有的 @ObservedV2 类嵌套属性 */
  @Local uiStore: UiStore = UiStore.getInstance();
  @Local items: HistoryRenderItem[] = [];
  @Local hasDialog: boolean = false;
  // v3 (契约 §2.2/§4): 查看器路径状态整组删除 — 开合唯一真源 MediaViewerSession
  // (commons/core/state/MediaViewerSession.ets), Cover 挂 MainWindow 根; 本面板不再持有
  // viewerPath/viewerFileIds 等挂载状态 (禁止 path.length 当挂载开关, 契约 §2.2)
  // v3 上提 (契约 §2.1 第 5 层): WebApp 开合唯一真源 WebAppPanelState.instance.isOpen
  // (pc/media/WebAppPanel.ets), 窗口根 MainWindow 条件渲染; 本面板不再持有 webAppUrl 挂载状态
  @Local loadError: string = '';
  /** 消息上下文菜单目标 (R55: @ObservedV2 类不能作 @State — 改普通字段; 赋值恒伴随
   *  showMenu/syncFloaterFlag 等 @State 写入驱动重渲染, @Trace 字段值即时生效) */
  @Local menuMsg: TGMessage = createBlankMessage();
  @Local showMenu: boolean = false;
  /** 浮层路由收敛 (对齐 InfoPanel) — 单一 overlayPage 取代 4 个 show* 布尔 (天然互斥, 统一返回)。
   *  值域: '' | 'forward' | 'sharegame' | 'scheduled' | 'reportText' | 'readers' | 'savedtags' | 'savedsearch'
   *  注意: showMenu 是消息上下文菜单(非整页), 保持布尔; senderProfile/reactionList
   *  已是非布尔状态; WebApp (v3) 归 WebAppPanelState 窗口根挂载, 查看器归 MediaViewerSession,
   *  均不再在本面板登记。 */
  @Local overlayPage: string = '';
  /** 转发面板 Sheet 显隐 (与 overlayPage==='forward' 联动; $$ 双向绑定 — 遮罩/下滑/关闭钮
   *  系统收起自动复位; onDisappear 统一复位 overlayPage (契约 §3 #10 二次打开无残留)) */
  @Local forwardSheetOpen: boolean = false;
  /** 已读者列表 Sheet 显隐 (与 overlayPage==='readers' 联动; 同 forwardSheetOpen 范式 —
   *  $$ 双向绑定系统收起自动复位; onDisappear 统一复位 overlayPage (契约 §3 #10)) */
  @Local readersSheetOpen: boolean = false;
  /** 中栏 PCOverlay 浮层统一 Sheet 开关 (契约 §3 #7: 浮层不再只盖中栏被左栏挡):
   *  分享游戏/定时消息/举报补充/收藏夹标签选择/收藏夹搜索 + 反应者列表/编辑历史 — 原
   *  PCOverlay 全屏遮罩式自绘 overlay / TGReportTextModal 自绘遮罩均挂中栏 (2 栏+ 布局
   *  遮罩只盖中栏, 左栏仍可点), 统一迁 bindSheet 窗口级 Sheet (系统弹层渲染, 与锚点
   *  位置/尺寸无关; forward/readers 同款已验证惯例)。开关经 @Monitor 随浮层状态自动
   *  开合 — 打开/关闭/Esc/切会话复位路径零侵入; onDisappear 复位全部浮层状态 (坑 #12) */
  @Local panelSheetOpen: boolean = false;
  /** 群通话面板独立 Sheet 开关 (内容 480vp 固定宽 > 通用 CENTER 420vp, 独立 options 防溢出裁切) */
  @Local groupCallSheetOpen: boolean = false;
  @Local selectMode: boolean = false;
  @Local selectedIds: Set<number> = new Set();
  private ds: HistoryDataSource = new HistoryDataSource();   // LazyForEach 数据源
  private scroller: Scroller = new Scroller();
  /** 用户是否停留在列表底部 (false=向上翻看历史, 新消息不抢滚动)。改 @State 驱动回底按钮显隐 */
  @Local nearBottom: boolean = true;
  /** 离开底部期间到达的新消息条数 (浮条提示) */
  @Local pendingNew: number = 0;
  /** 当前会话总未读数 (回底浮条数字; Dialogs 订阅 dialogsCb 驱动, 见下) */
  @Local chatUnread: number = 0;
  /** 当前会话未读 @ 数 (回底浮条旁 @ 聚合按钮数字; updateChatUnreadMentionCount /
   *  updateMessageMentionRead 事件 → Dialogs.unreadMentionsCount → dialogsCb 驱动, 见下) */
  @Local chatMentionsUnread: number = 0;
  /** 回复跳转返回栈 (PC_19/PC_18/PC_20 浮条三态①): 跳转入口 push 来源锚, 浮条「← 返回」弹栈回来源。
   *  栈深 ≤ MAX_REPLY_RETURN_DEPTH; @State 重赋值驱动浮条三态切换 (对齐 selectedIds 重赋值观察模式) */
  @Local replyReturnStack: ReplyReturnAnchor[] = [];
  /** 上滑加载滚动锚点 (loadOlder 前的顶部消息 id, 0=无), 防头插后列表跳动 */
  private loadOlderAnchorId: number = 0;
  /** 在途 loadOlder 计数 (调用 +1, promise 落定 -1)。快速二次上滑时第二次 loadOlder
   *  返回 false 但首次加载仍在途 — 凭此区分"已到底/失败"(可清零) 与"在途"(必须保留锚点,
   *  等首次加载 notify 完成头插恢复), 否则首次加载完成 notify 时锚点已丢 → 头插跳动 */
  private loadOlderInFlight: number = 0;
  /** V4 坑 #35 (替代 R53 首触发门): 本次 open 批次开始时间戳 — List initialIndex=0 挂载/换
   *  会话重建后必在 index 0 触发一次 onReachStart (官方 ts-container-list.md:872 语义),
   *  挂载后 300ms 内触顶事件忽略 (防开会话白拉一页); 300ms 后仍停在顶/不足一屏 →
   *  onScrollVisibleContentChange 主动 loadOlder (不再用「终身第一次」skip — 停在顶的会话
   *  永远等不到第二次 onReachStart, 正是「有的会话可以有的不可以」根因)。resetChatState
   *  (切会话/切号) 重置时间戳。loadOlder 幂等 + loadingOlder/noMoreOlder 守卫兜底 */
  private openBatchTs: number = 0;
  /** V4 坑 #36: 滚动落地检测标志 — onScrollVisibleContentChange 首次可视回调后置位,
   *  配合 start.index<=0 + 不足一屏判定驱动主动 loadOlder (见回调内逻辑) */
  private scrollSettled: boolean = false;
  /** F21: 日期吸顶条文案 (滚动时可视首项日期; 空=隐藏, 可视首项为日期分隔时置空让位) */
  @Local floatingDate: string = '';
  /** F21: 吸顶日期对应时间戳 (unix 秒, 跳转日期浮层初始预选) */
  @Local floatingDateTs: number = 0;
  /** 跳转到日期浮层开关 (点击日期胶囊打开) */
  @Local showDateJump: boolean = false;
  /** 会话置顶消息横幅 (多条横向滚动, tdesktop: 顶栏下方 📌) */
  @Local pinnedItems: PinnedItem[] = [];
  @Local pinnedIdx: number = 0;  // 当前展示的置顶索引
  /** 会话是否有定时消息 (入口条显示) */
  @Local hasScheduled: boolean = false;
  /** 论坛话题切换条 (isForum 会话由 History.loadTopicsIfForum 填充) */
  @Local topics: ForumTopicInfo[] = [];
  @Local curTopicId: number = 0;
  /** 当前会话是否为收藏夹 (24b: 子区标签页切换条; 由 History.isSavedChatMode() 判定,
   *  syncSessionMeta/refreshTopicBar 同步) */
  @Local isSavedChat: boolean = false;
  /** 24c: 标签选择器目标 (转发到收藏夹成功后的新消息, SavedTagsPicker 消费) */
  private savedTagsChatId: number = 0;
  private savedTagsMessageIds: number[] = [];
  /** 24e: 收藏夹内搜索 (searchSavedMessages) — 搜索栏输入 */
  @Local savedSearchQuery: string = '';
  /** 24e: 搜索范围 (0=全部子区, >0=当前子区; 打开浮层时默认取当前子区, 浮层内可切换) */
  @Local savedSearchScopeId: number = 0;
  /** 24e: 搜索结果状态 (结果浮层 'savedsearch' 消费) */
  @Local savedSearchItems: SavedSearchItem[] = [];
  @Local savedSearchTotal: number = 0;
  @Local savedSearchNextId: number = 0;
  @Local savedSearchLoading: boolean = false;
  /** F35 (24-A24-01): 收藏夹搜索的标签过滤 — 标签 chip 列表 (fetchSavedTags 共用解析,
   *  openSavedSearch 时加载; updateSavedMessagesTags 订阅刷新, 见 savedTagsUpdateCb) */
  @Local savedSearchTags: SavedTagItem[] = [];
  /** F35: 当前选中的标签过滤 (reactionTypeEmoji.emoji, searchSavedMessages tag 参数;
   *  空串=不按标签过滤。自定义 emoji 标签 chip 不可点选 — searchSavedMessages 侧
   *  TDLibService 仅接线 reactionTypeEmoji 变体) */
  @Local savedSearchTagEmoji: string = '';
  /** 24-3b: 收藏夹搜索桥回调 (SavedTopicsPanel 子区条搜索框提交 → 预填 query 并打开
   *  'savedsearch' 浮层; aboutToAppear 注册 / aboutToDisappear 注销) */
  private savedSearchBridgeCb: (query: string) => void = (query: string): void => {
    this.savedSearchQuery = query;
    this.openSavedSearch();
  };
  /** F35 (24-A24-02): 标签集合变化订阅 (updateSavedMessagesTags, td_api.h:38535 —
   *  重命名/删除/他端变更后推送)。仅搜索浮层打开时刷新 chip 列表; SavedTagsPicker 每次
   *  打开直拉自愈, 无需推送。aboutToAppear 注册 / aboutToDisappear 注销 (与订阅配对) */
  private savedTagsUpdateCb: (u: Record<string, Object>) => void = (u: Record<string, Object>): void => {
    if (u['@type'] === 'updateSavedMessagesTags' && this.overlayPage === 'savedsearch') {
      this.loadSavedSearchTags();
    }
  };
  /** UpdateHub 取消函数 (标签集合变化订阅; aboutToDisappear 退订) */
  private savedTagsUnsub: (() => void) | null = null;
  /** 跳转高亮消息 id (搜索/回复跳转后 1.8s) */
  @Local highlightMsgId: number = 0;
  private highlightTimer: number = -1;
  /** F83 (R48 B19-02): 面板销毁守卫 — 滚动定时器 (未读定位 50ms / scrollWithRetry 链)
   *  回调首部校验, 防对已销毁 List scroller 操作; aboutToAppear 复位 / aboutToDisappear 置位 */
  private disposed: boolean = false;
  /** F83 (R48 B19-02): 未读定位滚动定时器句柄 (-1=未启用; aboutToDisappear 清理) */
  private unreadScrollTimer: number = -1;
  /** R52 (49-perf-memory): M15 媒体时间戳 seek 轮询定时器句柄 (-1=未启用; 同 unreadScrollTimer
   *  F83 模式, aboutToDisappear 清理 — 面板销毁后不再空转至 5s 自然超时) */
  private mediaSeekTimer: number = -1;
  // ===== Y21 (R53, R52 遗留 P2 销项): 软键盘避让 =====
  /** 软键盘高度 (vp; 0=收起)。沉浸式全屏窗口 (EntryAbility setWindowLayoutFullScreen(true))
   *  下系统不自动避让 — 软键盘设备 (平板/2in1 触屏) 输入长文本时 TextArea 被键盘遮挡。
   *  订阅 window.on('keyboardHeightChange') (API 10+) 持有, 经 keyboardInset() 计算后
   *  下传 Composer.bottomInset → 根 Stack margin 上移输入区 (批注见 subscribeKeyboard) */
  @Local keyboardH: number = 0;
  /** 键盘高度监听窗口句柄 (aboutToDisappear 解除, 防监听泄漏) */
  private kbWinRef: window.Window | undefined = undefined;
  /** 键盘高度回调固定引用 (off 需传同引用, 避免误移除同窗口其他监听 — 同窗允许多监听共存,
   *  见 docs/pitfalls/kit-arkui.md 陷阱2; 无参 off 会清空同窗全部同类型监听) */
  private kbCb: (h: number) => void = (h: number) => {
    this.keyboardH = h;
  };
  /** 引用跳转上下文 (onReplyJump 登记; consumeJumpAndHighlight 消费清零; 仅引用块回复跳转时非空) */
  private pendingQuoteJump: QuoteJumpContext | null = null;
  /** 引用片段在目标消息原文中的匹配区间 (原文匹配校验结果; 与 highlightMsgId 同 1.8s 生命周期)。
   *  R22 12-2b 消费: renderMessageList 行级叠加引用片段高亮条 (QuoteHighlight, R64-2c
   *  自 quoteSegmentHighlight 拆分), 区间文本 (QuoteHighlight.snippet, 原 quoteSnippetText)
   *  + 占比定条宽, 消息行/相册组内命中消息均覆盖。区间类型 QuoteRange 随迁
   *  QuoteHighlight.ets (R64-2c)。 */
  @Local quoteJumpRange: QuoteRange | null = null;
  /** 发送者资料弹窗 (点击发送者名字) */
  @Local senderProfile: TGUser | undefined = undefined;
  /** R31-21-5: 会话操作条 (chat.action_bar; undefined=无。
   *  订阅 in aboutToAppear / 退订 in aboutToDisappear / 切号重注册 in switchAccountCb,
   *  数据源 History.getActionBar + onActionBarChanged) */
  @Local actionBar: TGChatActionBar | undefined = undefined;
  private actionBarCb: (bar: TGChatActionBar | undefined) => void = (bar: TGChatActionBar | undefined) => {
    this.actionBar = bar;
  };
  /** F31 (R49): 密聊建立状态 ('pending'|'closed' 显示顶部状态条, 'ready'/'' 隐藏;
   *  数据源 TGDialog.secretChatState ← Dialogs updateSecretChat 分支,
   *  经 syncSessionMeta/dialogsCb 双路径同步 (切会话/事件实时刷新)) */
  @Local secretChatState: string = '';
  /** 反应者列表弹窗 (点击 reaction emoji) */
  @Local reactionList: ReactionListState | undefined = undefined;
  /** F07: 编辑历史弹窗状态 (undefined=关闭; 「已编辑」标记点击置位) */
  @Local editHistory: EditHistoryState | undefined = undefined;
  /** M15: 跨会话媒体时间戳跳转登记 (handleMediaTimestamp 跨会话分支 → openChat 落地后由
   *  consumePendingJump 消费打开目标视频; resetChatState 清理防残留) */
  private pendingMediaTs: MediaTimestampTarget | undefined = undefined;
  /** 群通话面板 (FIX-37c: 服务消息点击加入/查看; undefined=关闭) */
  @Local groupCall: GroupCallState | undefined = undefined;
  /** 连接状态条 (非 ready 时顶部横条, 全列宽可见) */
  @Local connState: string = 'ready';
  private connCb: (s: string) => void = (s: string) => { this.connState = s; };
  /** R8: 全局播放条可见性 (M10 TGPlayerBar; 播放条 56vp 覆盖消息列表底部, 需同步给 List 底部留白;
   *  判据与 TGPlayerBar.visible 对齐 — GIF 循环自动播放不占播放条, 见 playerCtxCb/isGifPlayback) */
  @Local playerBarVisible: boolean = false;
  private playerCtxCb: PlayerContextListener = (msgId: number, dialogId: number) => {
    // R6-9: 播放条只服务音频 — 视频流式播放的 currentPath 是 temp 路径, 原 '/videos/'
    // 启发漏判 → 播放条误弹 + 列表底部空留白。改 MediaPlayer.isVoiceCurrent 权威判定
    // (视频必有 surface), GIF 依旧排除; 列表留白与 TGPlayerBar.visible 同判据同步
    this.playerBarVisible = msgId > 0 && dialogId !== 0
      && !this.isGifPlayback(msgId, dialogId)
      && MediaPlayer.getInstance().getCurrentIsAudio();
  };
  /** 当前播放上下文是否命中 GIF 循环自动播放 (stickerFormat='gif', 且消息属当前会话窗口;
   *  与 TGPlayerBar.refreshItem 的 GIF 分支同判据)。消息不在当前会话 (跨会话播放/已翻页) →
   *  无法解析 → 视为非 GIF, 与 TGPlayerBar 解析失败回落文件名展示同语义 (播放条可见, 留白正确) */
  private isGifPlayback(msgId: number, dialogId: number): boolean {
    if (msgId <= 0 || dialogId === 0) return false;
    const msgs = History.getInstance().getMessages();
    for (let i = msgs.length - 1; i >= 0; i--) {
      const m = msgs[i];
      if (m.id === msgId && m.dialogId === dialogId) {
        return m.stickerFormat === 'gif';
      }
    }
    return false;
  }
  /** R8: 播放条底部系统 inset (vp) — TGPlayerBar 实际高度 = 56 + bottomInset (沉浸式全屏窗口
   *  手势条/导航条垫高, TGPlayerBar.ets:472); List 底部留白必须同源同步, 否则 inset>0 时
   *  最后一条消息被播放条遮挡。与 TGPlayerBar 同信号源 (PCStatusBar 单例多回调, 见
   *  PCStatusBar.ets liveCbs); aboutToAppear 订阅 / aboutToDisappear 注销 */
  @Local playerBottomInset: number = 0;
  private playerInsetCb: (top: number, bottom: number) => void = (_top: number, bottom: number) => {
    this.playerBottomInset = bottom;
  };
  /** 会话总未读数监听 (回底浮条数字; Dialogs 内部 250ms 节流扇出, 值变化才重赋值防无谓重绘;
   *  订阅 in aboutToAppear / 退订 in aboutToDisappear / 切号重注册 in switchAccountCb) */
  private dialogsCb: DialogsListener = () => {
    const dlg = Dialogs.getInstance().getSelected();
    const v: number = dlg !== undefined ? dlg.unreadCount : 0;
    if (v !== this.chatUnread) {
      this.chatUnread = v;
    }
    // RB1: 未读 @ 数 (Dialogs.unreadMentionsCount, 见 Dialogs.ets updateChatUnreadMentionCount/updateMessageMentionRead)
    const m: number = dlg !== undefined ? dlg.unreadMentionsCount : 0;
    if (m !== this.chatMentionsUnread) {
      this.chatMentionsUnread = m;
    }
    // F31 (R49): 密聊建立状态实时刷新 (updateSecretChat → Dialogs.notify → 本回调;
    // getSelected 即当前打开会话, 与 History.getDialogId 同源)
    const sc: string = dlg !== undefined ? dlg.secretChatState : '';
    if (sc !== this.secretChatState) {
      this.secretChatState = sc;
    }
  };
  /** WebApp 按钮 → 应用内浏览器打开 (v3 上提: 窗口根挂载唯一真源 WebAppPanelState,
   *  本面板不再本地挂载 — 写单例开关后 MainWindow 根条件渲染挂载; 返回/关闭走
   *  BackDispatcher 第 5 层 webAppBack → WebAppPanel.closePanel, 本回调不再上报浮层) */
  private webAppCb: (url: Object) => void = (url: Object) => {
    WebAppPanelState.instance.url = String(url);
    WebAppPanelState.instance.isOpen = true;
  };

  /** FIX-37g: 群通话会话头部入口 (MainWindow 发布 TGEvent.OpenGroupCall → 打开 GroupCallPanel;
   *  载荷 {chatId, start} — 无服务消息时的头部入口分支, 与 handleGroupCallClick 同 GroupCallState 结构。
   *  start=false (进行中/定时) → 直接打开面板加入 (groupCallId 取 chat.video_chat 缓存, 同
   *  handleGroupCallClick 回退链; 定时场景经控制器同会话 Scheduled 态带倒计时 — 本 fork
   *  videoChat 无 start_date 字段); start=true (无活动, 组织者可见) → 面板 startMode 创建模式
   *  (createVideoChat → joinVideoChat 自动入会, 见 GroupCallPanel.aboutToAppear) */
  private groupCallOpenCb: (payload: Object) => void = (payload: Object) => {
    const p = payload as Record<string, Object> | undefined;
    if (p === undefined) return;
    const chatId: number = (p['chatId'] as number) ?? 0;
    if (chatId === 0) return;
    const start: boolean = (p['start'] as boolean) === true;
    const dlg = Dialogs.getInstance().getById(chatId);
    const ctl = GroupCallController.getInstance();
    let gcId: number = 0;
    let scheduledDate: number = 0;
    if (!start) {
      // 进行中/定时: groupCallId 取 chat.video_chat 缓存 (同 handleGroupCallClick 回退链)
      const vc = ctl.getChatVideoChat(chatId);
      if (vc !== undefined) {
        gcId = (vc['group_call_id'] as number) ?? 0;
      }
      // 定时场景: 控制器已持有本会话 Scheduled 态 → 面板 isFutureScheduled 倒计时承接
      const info = ctl.getInfo();
      if (info.chatId === chatId && info.phase === GroupCallPhase.Scheduled) {
        scheduledDate = info.scheduledStartDate;
      }
    }
    this.groupCall = {
      chatId: chatId,
      groupCallId: gcId,
      title: dlg !== undefined ? dlg.title : '',
      isLiveStream: dlg !== undefined && dlg.isChannel,
      scheduledDate: scheduledDate,
      start: start,
    };
    this.syncFloaterFlag();
  };
  /** R29-45-3: Ctrl+Shift+S 打开定时消息列表 (ShowScheduledRequested=326; 与 TGScheduledBanner.onView
   *  同链路 → overlayPage='scheduled'; 无已开聊天/已有浮层时不动作, 防空态误弹) */
  private showScheduledCb: () => void = () => {
    if (this.overlayPage === '' && History.getInstance().getDialogId() > 0) {
      this.overlayPage = 'scheduled';
      this.syncFloaterFlag();
    }
  };
  /** R38 FIX-14: 状态行日期点击 (OpenDateJump=327, 载荷 {date}) → 打开日期跳转浮层并预填该日
   *  (与 TGFloatDateBadge.onTap 同链路: showDateJump + MediaJumpCalendar; 日期归一化到本地 0 点,
   *  日期组件构造防 DST 偏移 — 同 MediaJumpCalendar.dayStart) */
  private dateJumpCb: (arg: Object) => void = (arg: Object) => {
    const p = arg as Record<string, Object>;
    const d: number = Number(p['date'] ?? 0);
    if (d <= 0) return;
    const dt = new Date(d * 1000);
    this.floatingDateTs = Math.floor(new Date(dt.getFullYear(), dt.getMonth(), dt.getDate()).getTime() / 1000);
    this.showDateJump = true;
    this.syncFloaterFlag();
  };
  /** 聊天背景切换 → 更新背景状态触发重渲染 */
  @Local chatBgTick: number = 0;
  /** P0-4: 壁纸图片本地路径 (仅文件存在时非空; 空 → 纯渐变/纯色) */
  @Local wallpaperImgPath: string = '';
  /** P0-4: 壁纸图片加载失败 → 隐藏 Image 降级渐变 */
  @Local wallpaperImgFailed: boolean = false;
  private chatBgCb: (arg: Object) => void = (arg: Object) => {
    // 载荷双语义: number=全局背景索引 (旧语义, 全量刷新);
    // ChatBgChangedPayload=会话级自定义壁纸 (仅当载荷会话 == 当前会话时刷新)
    const payload = arg as ChatBgChangedPayload;
    const matchesCurrent: boolean = arg !== null && payload.chatId !== undefined &&
      payload.chatId === History.getInstance().getDialogId();
    if (typeof arg === 'number' || matchesCurrent) {
      this.chatBgTick++;
      // 背景切换 → 同步解析壁纸图片路径 (文件存在性以磁盘为准)
      this.refreshWallpaperImg();
    }
  };
  /** FIX-04 (R39): 会话表情主题变更 tick (ChatThemeStore.onChange 驱动; 仅当前会话变更时自增,
   *  经 renderMessageStack 的 linearGradient 依赖 → 背景渐变重渲染) */
  @Local chatThemeTick: number = 0;
  /** FIX-04: 主题变更回调 — 事件会话 == 当前会话才自增重渲染 (主题按会话维度缓存于
   *  ChatThemeStore, 渐变按当前会话 chatId 实时查表 → 切会话天然回落默认, 无残留) */
  private chatThemeCb: (chatId: number) => void = (chatId: number) => {
    if (chatId === History.getInstance().getDialogId()) {
      this.chatThemeTick++;
    }
  };
  /** 举报补充说明文本输入状态 (提交/关闭经 HistoryActions host 清空) */
  @Local reportTextInput: string = '';
  /** 消息已读者列表弹窗 */
  private readersChatId: number = 0;
  private readersMessageId: number = 0;
  /** 上次已做过未读定位的会话 id (打开新会话仅定位一次) */
  private unreadPositionedDialogId: number = 0;
  /** 上次通知的消息列表 (尾部追加快速路径判据, 仅存引用) */
  private prevMsgs: TGMessage[] = [];
  /** 上次重建时的已读入站边界 (readInboxMaxId); 变化时未读分隔条需重定位 → 增量差分回落 buildItems */
  private prevReadInboxMaxId: number = 0;
  /** 菜单动作执行器 (handleMenuAction 及翻译/分享/保存/复制/举报流程, 组件上下文经 host 回调注入) */
  private actionsHost: HistoryActionsHost = {
    toast: (message: string) => {
      this.getUIContext().getPromptAction().showToast({ message: message });
    },
    openOverlay: (page: string) => {
      this.overlayPage = page;
      // 转发面板为 bindSheet 承载 (契约 §2.1.A): 置 overlayPage 同时打开 Sheet
      // (分享游戏/定时/标签选择器等由 @Monitor('overlayPage') 自动开合, 见 onOverlayPageSheetSync)
      if (page === 'forward') {
        this.forwardSheetOpen = true;
      }
      this.syncFloaterFlag();
    },
    closeOverlay: () => {
      this.overlayPage = '';
      this.forwardSheetOpen = false;
      this.readersSheetOpen = false;
      this.syncFloaterFlag();
    },
    closeMenu: () => {
      this.showMenu = false;
      this.syncFloaterFlag();
    },
    openReaders: (chatId: number, messageId: number) => {
      this.readersChatId = chatId;
      this.readersMessageId = messageId;
      this.overlayPage = 'readers';
      // 已读者列表为 bindSheet 承载 (契约 §2.1.A / §3.11「已读列表 → bindSheet」): 置 overlayPage 同时打开 Sheet
      this.readersSheetOpen = true;
      this.syncFloaterFlag();
    },
    enterSelect: (msgId: number) => {
      this.selectedIds = new Set<number>([msgId]);
      this.selectMode = true;
      this.syncFloaterFlag();
    },
    // F17: 多选态右键菜单批量操作接线 (HistoryActions 多选分支使用; 未注入时回退单条行为)
    inSelectMode: () => {
      return this.selectMode;
    },
    batchDeleteSelected: () => {
      return this.batchDelete();
    },
    // C-13: 多选态复制所选 (HistoryActions 收集文本后写剪贴板, 本处仅收集)
    copySelectedText: (): Promise<string> => {
      return this.copySelectedText();
    },
    // F19: 多选态下载所选 (HistoryActions 'export' → 本处按 selectedIds 批量下载媒体,
    // MediaStore 下载链 + FileSaver 保存到公共 Downloads, 非媒体跳过计数 toast)
    downloadSelected: () => {
      return this.batchDownloadSelected();
    },
    exitSelectMode: () => {
      this.exitSelectMode();
    },
    // 39-2: 多选态举报所选 (HistoryActions 批量举报 reportChat message_ids 来源)
    selectedIds: (): number[] => {
      return Array.from(this.selectedIds) as number[];
    },
    // 39-2b: MessagesRequired → 进入多选并预选原举报消息 (宿主实现, 与 enterSelect 同范式;
    // 用户补选后经多选菜单「举报所选」(MessageMenu 多选变体 → HistoryActions 批量举报)
    // 提交整个选中集 reportChat message_ids; 会话已切换时拒绝进入防错报)
    startReportSelect: (chatId: number, preselectId: number) => {
      if (chatId !== History.getInstance().getDialogId()) {
        this.getUIContext().getPromptAction().showToast({ message: rs('history_report_switched', '会话已切换，请重新举报') });
        return;
      }
      if (preselectId <= 0) {
        this.getUIContext().getPromptAction().showToast({ message: rs('history_report_select_first', '请先选择要举报的消息') });
        return;
      }
      this.selectedIds = new Set<number>([preselectId]);
      this.selectMode = true;
      this.syncFloaterFlag();
      this.getUIContext().getPromptAction().showToast({ message: rs('history_report_reselect', '请再选择消息，然后点击「举报所选」') });
    },
    clearReportTextInput: () => {
      this.reportTextInput = '';
    },
    // 24c: 转发到收藏夹成功后弹标签选择器 (宿主挂载 SavedTagsPicker 浮层;
    // Sheet 开合由 @Monitor('overlayPage') 自动同步, 见 onOverlayPageSheetSync)
    showSavedTagsPicker: (savedChatId: number, messageIds: number[]) => {
      this.savedTagsChatId = savedChatId;
      this.savedTagsMessageIds = messageIds;
      this.overlayPage = 'savedtags';
      this.syncFloaterFlag();
    },
    ui: () => this.getUIContext(),
    // 12-3: 消息文本活跃选区查询 (菜单「引用」优先消费; 无选区/未知返回 null)
    quoteSelectionOf: (msgId: number): string | null => {
      const sel = this.selMap.get(msgId);
      if (sel === undefined || sel[1] <= sel[0]) return null;
      const msgs = History.getInstance().getMessages();
      for (let i = 0; i < msgs.length; i++) {
        if (msgs[i].id === msgId) {
          const len = msgs[i].text.length;
          if (sel[0] < 0 || sel[1] > len) return null;
          return msgs[i].text.substring(sel[0], sel[1]);
        }
      }
      return null;
    }
  };
  private actions: HistoryActions = new HistoryActions(this.actionsHost);
  /** 12-3: 消息文本活跃选区 (msgId → [start, end], 全文字符偏移; onSelChange 写入,
   *  菜单「引用」经 quoteSelectionOf 消费) */
  private selMap: Map<number, number[]> = new Map<number, number[]>();
  /** P0-1: 各会话保存的滚动位置 (dialogId → 首个可见消息 id; 0=停在底部) */
  private scrollPositions: Map<number, number> = new Map();
  /** P0-1: 最近一次 onScrollIndex 的首个可见行下标 (切会话保存位置时定位用) */
  private lastFirstIndex: number = 0;
  /** P0-1: 待恢复滚动位置的会话 id (切会话首通知常为空列表, 延迟到首个非空列表通知; -2=无) */
  private pendingRestoreDialogId: number = -2;
  /** P0-1: 待恢复的首个可见消息 id (0=滚底) */
  private pendingRestoreMsgId: number = 0;
  /** 日期悬浮条所属会话 (切会话时清空, 防残留上一会话日期胶囊) */
  private floatingDialogId: number = -1;
  /** F20: History 变更通知分发器 — 仅取参并按序调用步骤①-⑦ (原 156 行闭包拆分;
   *  顺序与拆分前逐条一致: ①切会话复位 → ②列表构建 → ③会话级缓存复位 → ④元数据同步 →
   *  ⑤置顶横幅 → ⑥跳转/高亮消费 → ⑦滚动决策; ds.update 完成于 ②, 先于所有复位/滚动) */
  private onChangeCb: (msgs: TGMessage[]) => void = (msgs: TGMessage[]) => {
    try {
      const newDialogId = History.getInstance().getDialogId();
      const switched: boolean = this.handleSwitchDialog(newDialogId);
      const rebuilt = this.rebuildList(msgs, newDialogId);
      this.resetSessionScopedCache(newDialogId);
      this.syncSessionMeta(newDialogId);
      this.refreshPinnedBanner(newDialogId);
      const jumpId = this.consumeJumpAndHighlight(switched);
      this.applyScrollDecision(newDialogId, switched, rebuilt.atBottom, rebuilt.list, rebuilt.prevLen,
        rebuilt.append, rebuilt.prevMsgsLen, jumpId, rebuilt.prevMsgCount);
    } catch (e) {
      // F03: 异常隔离 — History.fanout 的 try/catch 只 warn 记 JSON (无堆栈) 且无自愈, 链上任一
      // 环节 (buildItems/ds.update/sigOf 等) 抛异常被静默吞掉 → 中栏永久残留旧会话内容且难排查。
      // 此处 error 级记录堆栈 (不吞), 并以数据中枢当前快照整表重建兜底 (列表与数据一致, 至少
      // 不残留陈旧渲染; ds.update 全量重算签名, 同步修复其内部 items/sigs 撕裂)。
      const err: Error = e instanceof Error ? e : new Error(JSON.stringify(e));
      L.error('HistoryPanel.onChangeCb异常: %{public}s', err.stack ?? err.message);
      this.selfHealList();
    }
  };

  /** F03: onChangeCb 异常最小自愈 — 以数据中枢当前快照整表重建 (与 aboutToAppear/switchAccountCb
   *  同构), 保证列表与数据一致, 至少不残留旧会话渲染; 自愈再失败仅记日志, 列表保持异常前状态,
   *  待下轮 notify 通知重试 (History 数据层自洽, 下轮扇出仍会走到本回调)。
   *  H4 加固: 自愈失败时置 lastDialogId = -1 — 强制下轮通知的 handleSwitchDialog 判定为
   *  "切换会话" → 走 items=[] + ds.update([]) 整表重建路径, 打破"UI 渲染层失步后残留永久化"
   *  (J50 H4: 兜底条件 getDialogId()===chatId 为真时不再重开, 残留需强制重建打断) */
  private selfHealList(): void {
    try {
      const msgs = History.getInstance().getMessages();
      const list = PerfMonitor.getInstance().timeIt('build-items', () =>
        buildItems(msgs, History.getInstance().getDialogId(), History.getInstance().getTopicReadBoundary()));
      this.prevMsgs = msgs;
      const shDlg = Dialogs.getInstance().getById(History.getInstance().getDialogId());
      this.prevReadInboxMaxId = shDlg ? shDlg.readInboxMaxId : 0;
      this.items = list;
      this.ds.update(list);
    } catch (e2) {
      const err2: Error = e2 instanceof Error ? e2 : new Error(JSON.stringify(e2));
      L.error('HistoryPanel.onChangeCb自愈重建失败: %{public}s', err2.stack ?? err2.message);
      // H4 加固: 自愈也失败 → 强制下次通知走整表重建 (见方法头注释)
      this.lastDialogId = -1;
    }
  }

  /** F20: 步骤① 切会话 → 统一复位聊天内状态 (滚动/未读定位/浮层/多选/高亮), 防旧会话残留;
   *  返回是否发生会话切换 (供 ⑥ 高亮丢弃与 ⑦ 强制滚底判定) */
  private handleSwitchDialog(newDialogId: number): boolean {
    const switched: boolean = newDialogId !== this.lastDialogId;
    if (switched) {
      // P0-1: 切会话前保存旧会话滚动位置 (首个可见消息 id; 停在底部记 0=滚底)
      this.captureScrollPosition();
      this.lastDialogId = newDialogId;
      this.resetChatState();
      // 会话级自定义壁纸: 切会话时同步重解析 (WallpaperPanel 按 chatId 存储)
      this.refreshWallpaperImg();
      // FIX-04: 切会话 → 重算主题渐变 (按新会话 chatId 实时查表; 无主题会话即回落默认, 无残留)
      this.chatThemeTick++;
      // P0-1: 切回已读过的会话 → 待 items 就绪后恢复滚动位置; 无保存记录 = 新会话 (走未读定位/滚底)
      const saved = this.scrollPositions.get(newDialogId);
      if (saved !== undefined) {
        this.pendingRestoreDialogId = newDialogId;
        this.pendingRestoreMsgId = saved;
      }
      // 组6-2: 切会话立即同步清空旧会话渲染 (不等 150ms 节流合并窗口的 fanout, 防旧内容残留)。
      // 后续 buildItems+ds.update 会再整表重建一次 — 空列表 reload 零行构建成本可忽略, 且两次
      // 通知同回调内同步完成、无中间帧; 弃用"仅清 items 等下次通知"方案: 若本次通知已携新会话
      // 最终内容 (空列表被节流窗口吞掉), 旧会话行将永久残留。
      this.items = [];
      this.ds.update([]);
    }
    return switched;
  }

  /** F20: 步骤② 构建/增量追加渲染列表; 返回 list + append/prevMsgsLen (自发送判定用, 原样返回)
   *  及滚动决策快照 atBottom/prevLen/prevMsgCount (均须在 this.items 重赋值前捕获)。
   *  顺序铁律: prevMsgsLen 捕获 (原 316) 在 prevMsgs 重赋值 (原 319) 之前;
   *  ds.update (原 321) 在 ⑦ 复位/滚动之前。 */
  private rebuildList(msgs: TGMessage[], newDialogId: number): RebuildResult {
    const atBottom = this.nearBottom;
    const prevMsgCount = countMessages(this.items);
    const prevLen = this.items.length;
    // 尾部追加快速路径 — 前缀 id 一致则增量构建 (O(新增数)), 否则尝试增量差分或全量重建
    const append = isTailAppend(msgs, this.prevMsgs, newDialogId);
    // 尾部追加路径下新增段 = msgs 尾部 prevMsgsLen 之后的切片 (③ 自发送消息判定用, 须在 prevMsgs 重赋值前取)
    const prevMsgsLen: number = this.prevMsgs.length;
    let list: HistoryRenderItem[];
    if (append) {
      list = appendItems(msgs, this.prevMsgs, this.items, newDialogId, History.getInstance().getTopicReadBoundary());
    } else {
      // 增量差分路径: 同长度同 id 序列 (编辑/反应/已读/状态) → 仅修补变化条目, 免全量 buildItems;
      // 结构变化 (增删/重排/id 替换/占位→真实) patched=null 回落 buildItems, 由 DataSource 签名差分
      // 最小化 LazyForEach 刷新 (onDataReloaded/onDataChange)
      const patched = this.tryIncrementalPatch(msgs, newDialogId);
      list = patched !== null ? patched :
        PerfMonitor.getInstance().timeIt('build-items', () => buildItems(msgs, newDialogId, History.getInstance().getTopicReadBoundary()));
    }
    this.prevMsgs = msgs;
    // 更新已读边界缓存 (下次 tryIncrementalPatch 未读分隔条重定位守卫)
    const dlg0 = Dialogs.getInstance().getById(newDialogId);
    this.prevReadInboxMaxId = dlg0 ? dlg0.readInboxMaxId : 0;
    this.items = list;
    // 多选态: 修剪已不存在的选中 id (消息删除/超时移除后计数不虚高, 批量操作不再携带
    // 失效 id; msgs 为全量消息数组, 选中集 ≤100 每次 O(100) Set 查找, 可忽略;
    // 发送中占位 (负 id) 被真实消息替换后自动移出选中集, 与全选语义一致)
    if (this.selectMode && this.selectedIds.size > 0) {
      const alive: Set<number> = new Set<number>();
      for (const m of msgs) {
        if (this.selectedIds.has(m.id)) {
          alive.add(m.id);
        }
      }
      if (alive.size !== this.selectedIds.size) {
        if (alive.size === 0) {
          this.selectMode = false;
          this.syncFloaterFlag();
        }
        this.selectedIds = alive;
      }
    }
    // F03: ds.update 前保护 — 构建层恒产出合法数组, 此处防御性校验兜底: 非空 msgs 却产出
    // 空列表属构建异常 (正常构建每消息至少 1 项, 无过滤), 仍统一走空列表 update 保持
    // @State items 与数据源同步 (清空比残留旧渲染更可自愈); 异常已由 onChangeCb 兜底记录+自愈
    if (msgs.length > 0 && list.length === 0) {
      L.error('HistoryPanel.rebuildList 构建异常: msgs %{public}d 条产出空列表', msgs.length);
    }
    this.ds.update(list);
    // R6-3 诊断: 数据→渲染链计数 (渲染冻结排障锚点 — mounted=false/pending 涨 = LazyForEach
    // 注册丢失, 更新全部积压 pendingQueue 不应用)
    L.info('rebuild msgs=%{public}d items=%{public}d mounted=%{public}s pending=%{public}d tc=%{public}d',
      msgs.length, list.length, String(this.ds.isMounted()), this.ds.pendingCount(), this.ds.totalCount());
    // F03: ds.update 后保护 — update 非吞异常函数, 执行到此处数据源必已接管 list;
    // 校验 totalCount 与 list 一致, 撕裂 (update 中途异常致 items/sigs 错位) 记 error 供排查;
    // R04: LazyForEach 未挂载时 update 走 pendingItems 缓存 (ds 不应用), 跳过校验防误报
    if (this.ds.isMounted() && this.ds.totalCount() !== list.length) {
      L.error('HistoryPanel.rebuildList 数据源不同步: totalCount=%{public}d list=%{public}d',
        this.ds.totalCount(), list.length);
    }
    const result: RebuildResult = {
      list: list, append: append, prevMsgsLen: prevMsgsLen,
      prevLen: prevLen, prevMsgCount: prevMsgCount, atBottom: atBottom
    };
    return result;
  }

  /** 增量差分修补 — 并行遍历 items 与 msgs, 校验 id 序列一致并仅修补引用变化的条目,
   *  免全量 buildItems 重建 (O(N) 构建+分配 → O(N) 引用比较 + O(变化数) 修补)。
   *  结构变化返回 null, 回落 buildItems。
   *
   *  设计要点: 直接对比 msgs 与 this.items (而非 this.prevMsgs), 因 History 数据层对
   *  this.messages 多用原地修改 (字段突变/元素替换), this.prevMsgs 可能与 msgs 同数组
   *  引用 → 引用比较无意义。items 的 msg 引用指向上一轮构建时的消息对象, 与当前 msgs
   *  逐位比较可正确检测: 引用相同(原地修改, items 已最新) / 引用不同(元素替换, 需修补) /
   *  id 不匹配(结构性变化, 回落)。
   *
   *  覆盖 TDLib 场景 (items 与 msgs 同 id 序列):
   *  - updateMessageEdited (编辑): editDate/isEdited 原地修改 (引用不变 → items 已最新);
   *    refreshEdited 补拉后 replaceMessage 同 id 新对象 (引用变 → 修补)
   *  - updateMessageReaction / updateMessageUnreadReactions: reactions 字段原地修改
   *  - updateMessageInteractionInfo: views/forwards/replies 原地修改
   *  - updateChatReadOutbox / 已读状态: status 字段原地修改
   *
   *  不覆盖 (返回 null 回落 buildItems, 由 DataSource.applyUpdate 签名差分最小化 LazyForEach 刷新):
   *  - updateNewMessage (新增): 已由 isTailAppend 快速路径处理 (非纯尾部追加时 id 数量不一致 → 回落)
   *  - updateDeleteMessages (删除): msgs 少于 items → msgPtr 耗尽前 items 未遍历完 → 回落
   *  - updateMessageSendSucceeded (发送成功): 占位负 id 替换为真实正 id, 二分重插 → id 不匹配 → 回落
   *  - readInboxMaxId 变化: 未读分隔条需重定位 (位置变化) → 守卫拦截回落
   *
   *  滚动定位: 增量修补保持 items 长度/键序不变 → DataSource 走"同长度同键序"路径仅
   *  onDataChange 变化行, 无 onDataAdd/Delete/Reload → 滚动位置天然保持。
   *  签名重算: DataSource.applyUpdate 仍全量重算 sigOf 检测原地修改 (同对象引用字段突变),
   *  本方法仅负责产出 items 数组 (免 buildItems 日期/未读/相册分组构建), 签名 diff 职责不变。 */
  private tryIncrementalPatch(msgs: TGMessage[], newDialogId: number): HistoryRenderItem[] | null {
    // 空列表无法差分 (切会话/首载), 回落 buildItems
    if (msgs.length === 0 || this.items.length === 0) return null;
    // 未读边界变化 → 未读分隔条需重定位 (位置变化 = 结构性变化), 回落 buildItems。
    // (日期分隔基于消息 date, 编辑/反应不改 date → 日期分隔稳定, 无需守卫)
    const dlg = Dialogs.getInstance().getById(newDialogId);
    const unreadId = dlg ? dlg.readInboxMaxId : 0;
    if (unreadId !== this.prevReadInboxMaxId) return null;
    // 并行遍历 items 与 msgs: items 中 msg/album 项与 msgs 一一对应 (跳过 date/unread 分隔项),
    // album 项消费 N 条 msgs (N=成员数)。任一 id 不匹配 / 数量不一致 → 结构性变化, 回落
    const out: HistoryRenderItem[] = this.items.slice();
    let msgPtr = 0;
    for (let i = 0; i < out.length; i++) {
      const it = out[i];
      if (it.kind === 'msg') {
        if (it.msg === undefined) return null;          // 异常 (msg 项应有 msg), 安全回落
        if (msgPtr >= msgs.length) return null;         // items 多于 msgs (删除), 回落
        const m = msgs[msgPtr++];
        if (it.msg.id !== m.id) return null;            // id 不匹配 (替换/重排), 回落
        if (it.msg !== m) {
          // 引用变化 (replaceMessage 同 id 新对象, 如 refreshEdited 补拉编辑后内容)
          out[i] = { kind: 'msg', date: m.date, msg: m, album: undefined };
        }
      } else if (it.kind === 'album') {
        if (it.album === undefined || it.album.length === 0) return null;
        const newAlbum: TGMessage[] = it.album.slice();
        let albumChanged = false;
        for (let j = 0; j < newAlbum.length; j++) {
          if (msgPtr >= msgs.length) return null;       // items 多于 msgs, 回落
          const m = msgs[msgPtr++];
          if (newAlbum[j].id !== m.id) return null;     // 成员 id 不匹配, 回落
          if (newAlbum[j] !== m) {
            newAlbum[j] = m;
            albumChanged = true;
          }
        }
        if (albumChanged) {
          // 首条成员同步 msg 引用 (相册键=首条 id, 保持稳定; DataSource.applyUpdate 相册归一同款)
          const firstMsg = newAlbum[0];
          out[i] = { kind: 'album', date: firstMsg.date, msg: firstMsg, album: newAlbum };
        }
      }
      // date/unread 分隔项: 跳过 (不消费 msgs; 日期分隔稳定, 未读分隔由上方守卫保证未变)
    }
    // items 遍历完后 msgs 应恰好耗尽; msgPtr < msgs.length → 新增消息 (非纯尾部追加,
    // isTailAppend 已排除纯尾部; 此处为中间插入等结构性变化), 回落 buildItems
    if (msgPtr !== msgs.length) return null;
    // 无引用变化 (纯原地字段修改): items 已持最新 msg 引用, DataSource 重算 sigOf 检测变化;
    // 有引用变化: out 已含修补。两种情况均返回 out (浅拷贝, 保持 @State 重赋值语义)
    return out;
  }

  /** F20: 步骤③ 切会话 → 清空角色缓存/请求中集合/会话级负缓存/日期悬浮条 (角色与日期属于特定会话, 防串写) */
  private resetSessionScopedCache(newDialogId: number): void {
    if (newDialogId !== this.senderRoleDialogId) {
      this.senderRoleDialogId = newDialogId;
      this.senderRoleCache = new Map();
      this.senderRolePending.clear();
      this.senderRoleDenied = -1;
    }
    if (newDialogId !== this.floatingDialogId) {
      this.floatingDialogId = newDialogId;
      this.floatingDate = '';
      this.floatingDateTs = 0;
    }
  }

  /** F20: 步骤④ 同步会话元数据 (空态/错误/定时消息/论坛话题条) */
  private syncSessionMeta(newDialogId: number): void {
    // Telegram chat_id 群组/频道为负值, 判空必须 !== 0 (原 >0 使负 id 会话永远空状态)
    this.hasDialog = newDialogId !== 0;
    this.loadError = History.getInstance().lastError;
    // 定时消息入口条显隐 (updateChatHasScheduledMessages 驱动)
    this.hasScheduled = History.getInstance().hasScheduledMessages();
    // 论坛话题条 / 收藏夹子区条刷新 (topics 空=非话题会话, 条隐藏; 24b 双模式复用 TGTopicBar)
    this.refreshTopicBar();
    // F31 (R49): 密聊建立状态条同步 (updateSecretChat 驱动; 切会话/重开时从 Dialogs 缓存取)
    const scDlg = Dialogs.getInstance().getById(newDialogId);
    this.secretChatState = scDlg !== undefined ? scDlg.secretChatState : '';
  }

  /** 24b: 顶部切换条数据刷新 (论坛话题 / 收藏夹子区双模式; syncSessionMeta 与切号重建共用) */
  private refreshTopicBar(): void {
    this.isSavedChat = History.getInstance().isSavedChatMode();
    if (this.isSavedChat) {
      const st = History.getInstance().getSavedTopics();
      this.topics = st.map((s: SavedMessagesTopic): ForumTopicInfo => this.savedTopicToBarItem(s));
      this.curTopicId = History.getInstance().getCurrentSavedTopicId();
    } else {
      this.topics = History.getInstance().getTopics();
      this.curTopicId = History.getInstance().getCurrentTopicId();
    }
  }

  /** 24b: 收藏夹子区 → 切换条条目 (PC Saved Sublists 语义简化版: My Notes/隐藏作者/来自会话;
   *  子区无 unread_count 字段 (tl:3877 核对), 未读角标恒 0) */
  private savedTopicToBarItem(s: SavedMessagesTopic): ForumTopicInfo {
    let name: string = rs('saved_topics_tip', '子区');
    if (s.type === SavedMessagesTopicType.MyNotes) {
      name = rs('history_my_notes', '我的笔记');
    } else if (s.type === SavedMessagesTopicType.AuthorHidden) {
      name = rs('history_hide_author', '隐藏作者');
    } else if (s.type === SavedMessagesTopicType.SavedFromChat) {
      const src = Dialogs.getInstance().getById(s.sourceChatId);
      name = rs('history_from', '来自') + ' ' + (src !== undefined ? src.title : rs('unit_chat', '会话'));
    }
    return {
      topicId: s.topicId,
      name: name,
      isGeneral: false,
      isClosed: false,
      isHidden: false,
      unreadCount: 0,
    };
  }

  /** 24b: 子区长按管理菜单 (置顶/取消置顶、标为已读、清空子区历史; PC 子区右键菜单简化版) */
  private showSavedTopicMenu(topicId: number): void {
    const st = History.getInstance().getSavedTopics()
      .find((s: SavedMessagesTopic): boolean => s.topicId === topicId);
    if (st === undefined) return;
    const title: string = st.lastMessageText.length > 0 ? st.lastMessageText : rs('history_topic_actions', '子区操作');
    this.getUIContext().getPromptAction().showActionMenu({
      title: title,
      buttons: [
        { text: st.isPinned ? rs('unpin', '取消置顶') : rs('pin', '置顶'), color: $r('app.color.pc_text') },
        { text: rs('mark_read', '标为已读'), color: $r('app.color.pc_text') },
        { text: rs('history_clear_topic', '清空子区历史'), color: $r('app.color.pc_text') },
        { text: rs('cancel', '取消'), color: $r('app.color.pc_text_secondary') },
      ],
    }).then((sel: promptAction.ActionMenuSuccessResponse) => {
      if (sel.index === 0) {
        // 置顶开关 (toggleSavedMessagesTopicIsPinned td_api.h:63256; 结果经
        // updateSavedMessagesTopic 回灌刷新条, 无需本地前置)
        TDLibService.getInstance().toggleSavedMessagesTopicIsPinned(topicId, !st.isPinned).catch(() => {
          this.getUIContext().getPromptAction().showToast({ message: rs('history_pin_action_failed', '置顶操作失败') });
        });
      } else if (sel.index === 1) {
        // 标为已读 (TDLib 无 readSavedHistory 等价封装, History.markSavedTopicRead 按
        // 子区最近消息 id 上报 viewMessages, 仅推进本子区读指针)
        History.getInstance().markSavedTopicRead(topicId).then(() => {
          this.getUIContext().getPromptAction().showToast({ message: rs('marked_read', '已标为已读') });
        }).catch(() => {
          this.getUIContext().getPromptAction().showToast({ message: rs('action_failed', '操作失败') });
        });
      } else if (sel.index === 2) {
        // 清空子区历史 (deleteSavedMessagesTopicHistory; 二次确认防误删)
        this.getUIContext().getPromptAction().showDialog({
          title: rs('history_clear_topic', '清空子区历史'),
          message: rs('history_clear_topic_confirm', '确定删除该子区的全部已保存消息吗？'),
          buttons: [
            { text: rs('cancel', '取消'), color: $r('app.color.pc_text_secondary') },
            { text: rs('clear', '清空'), color: $r('app.color.pc_red') },
          ],
        }).then((res: promptAction.ShowDialogSuccessResponse) => {
          if (res.index === 1) {
            History.getInstance().deleteSavedTopic(topicId).catch(() => {
              this.getUIContext().getPromptAction().showToast({ message: rs('history_clear_failed', '清空失败') });
            });
          }
        }).catch(() => {
          // 对话框取消/关闭: 静默
        });
      }
    }).catch(() => {
      // 菜单取消/关闭: 静默
    });
  }

  /** 24e: 收藏夹内搜索入口 (PC Saved Sublists 搜索框) — 打开结果浮层并执行首搜。
   *  搜索范围默认按当前子区过滤 (PC 语义: 搜索框按当前子区/标签过滤), 浮层内可切"全部"。 */
  private openSavedSearch(): void {
    if (this.savedSearchQuery.trim().length === 0) {
      this.getUIContext().getPromptAction().showToast({ message: rs('history_search_input', '请输入搜索内容') });
      return;
    }
    this.savedSearchScopeId = History.getInstance().getCurrentSavedTopicId();
    this.savedSearchItems = [];
    this.savedSearchTotal = 0;
    this.savedSearchNextId = 0;
    // F35: 每次打开浮层重置标签过滤 (chip 行内重新选择), 并加载标签 chip 列表
    this.savedSearchTagEmoji = '';
    this.loadSavedSearchTags();
    this.overlayPage = 'savedsearch';
    this.syncFloaterFlag();
    this.runSavedSearch(true);
  }

  /** F35 (24-A24-01): 加载收藏夹标签列表 (fetchSavedTags 共用解析, 与 SavedTagsPicker
   *  同源; 失败静默保持空列表 — 仅少标签过滤能力, 不阻塞搜索) */
  private async loadSavedSearchTags(): Promise<void> {
    this.savedSearchTags = await fetchSavedTags();
  }

  /** F35: 切换标签过滤 (''=全部标签; 自定义 emoji 标签无 searchSavedMessages 变体,
   *  chip 不可选) — 清结果重搜 */
  private setSavedSearchTag(emoji: string): void {
    if (this.savedSearchTagEmoji === emoji) return;
    this.savedSearchTagEmoji = emoji;
    this.savedSearchItems = [];
    this.savedSearchTotal = 0;
    this.savedSearchNextId = 0;
    this.runSavedSearch(true);
  }

  /** 24e: 执行收藏夹搜索 (searchSavedMessages; reset=true 从头拉取, false 按
   *  next_from_message_id 追加下一页)。scope 由 savedSearchScopeId 决定 (0=全部子区),
   *  F35: tag 由 savedSearchTagEmoji 决定 (空串=不按标签过滤; 空 query 时仅标签过滤
   *  仍可搜索 — 按标签浏览语义)。 */
  private async runSavedSearch(reset: boolean): Promise<void> {
    const q = this.savedSearchQuery.trim();
    const chatId = History.getInstance().getDialogId();
    if ((q.length === 0 && this.savedSearchTagEmoji.length === 0) || chatId === 0) return;
    // P0 打开链: 在途回程代次快照 (搜索期间又 openChat → 丢弃结果, 浮层数据属旧代次)
    const gen = UiStore.getInstance().generation;
    this.savedSearchLoading = true;
    try {
      const res = await TDLibService.getInstance().searchSavedMessages(
        this.savedSearchScopeId, q, reset ? 0 : this.savedSearchNextId, 0, 50, this.savedSearchTagEmoji);
      if (UiStore.getInstance().generation !== gen) return;
      const raw: Record<string, Object>[] = (res['messages'] as Record<string, Object>[]) ?? [];
      const list: SavedSearchItem[] = reset ? [] : this.savedSearchItems.slice();
      for (const m of raw) {
        const tg = tdMessageToTGMessage(m, chatId);
        // 预览文本: 媒体消息带类型前缀 (对齐 ChatSearchPanel 结果行样式语义)
        let preview: string = tg.text;
        if (tg.isMedia) {
          const suffix: string = tg.text.length > 0 ? tg.text : tg.mediaCaption;
          preview = '[' + mediaTypeLabel(tg.mediaType) + ']' + (suffix.length > 0 ? ' ' + suffix : '');
        }
        const topicId: number = tg.savedMessagesTopicId ?? 0;
        list.push({
          msgId: tg.id,
          date: tg.date,
          text: preview.length > 0 ? preview : rs('message_hint', '消息'),
          topicId: topicId,
          topicName: this.savedTopicName(topicId),
        });
      }
      this.savedSearchItems = list;
      // total_count 未知 (0) 时以已加载数兜底 (ChatSearchPanel/SearchOverlay 同款)
      this.savedSearchTotal = Number(res['total_count'] ?? 0) > 0 ? Number(res['total_count'] ?? 0) : list.length;
      this.savedSearchNextId = Number(res['next_from_message_id'] ?? 0);
    } catch (e) {
      L.error('searchSavedMessages 失败 scope=%{public}d q=%{public}s err=%{public}s',
        this.savedSearchScopeId, q, JSON.stringify(e));
      this.getUIContext().getPromptAction().showToast({ message: rs('history_search_failed', '搜索失败') });
    } finally {
      this.savedSearchLoading = false;
    }
  }

  /** 24e: 子区名 (结果行展示; 复用 savedTopicToBarItem 命名规则) */
  private savedTopicName(topicId: number): string {
    if (topicId <= 0) return '';
    const st = History.getInstance().getSavedTopics()
      .find((s: SavedMessagesTopic): boolean => s.topicId === topicId);
    return st !== undefined ? this.savedTopicToBarItem(st).name : '';
  }

  /** 24e: 切换搜索范围 (0=全部子区, topicId=当前子区) — 清结果重搜 */
  private setSavedSearchScope(topicId: number): void {
    if (this.savedSearchScopeId === topicId) return;
    this.savedSearchScopeId = topicId;
    this.savedSearchItems = [];
    this.savedSearchTotal = 0;
    this.savedSearchNextId = 0;
    this.runSavedSearch(true);
  }

  /** 24e: 点击搜索结果 → 关浮层并跳转消息。结果可能落在当前子区之外: 先 setCurrentSavedTopic
   *  同步置位 currentSavedTopicId, jumpToMessage 按其锚点 getSavedMessagesTopicHistory
   *  (History.ets:1248-1250) 整窗加载 → 目标消息高亮。 */
  private jumpToSavedSearchItem(item: SavedSearchItem): void {
    this.overlayPage = '';
    this.syncFloaterFlag();
    const cur = History.getInstance().getCurrentSavedTopicId();
    if (item.topicId > 0 && item.topicId !== cur) {
      History.getInstance().setCurrentSavedTopic(item.topicId);
    }
    History.getInstance().jumpToMessage(item.msgId);
  }

  /** F20: 步骤⑤ 置顶消息变化时实时刷新横幅 — 驱动链 updateMessageIsPinned → Dialogs.
   *  pinnedMessageId 更新 → 本方法比对 → loadPinned 权威重拉 (td_api 无 updateChatPinnedMessage
   *  类型, 仅 updateMessageIsPinned; 拉取经 getChatPinnedMessages, 见 loadPinned) */
  private refreshPinnedBanner(newDialogId: number): void {
    const curDlg = Dialogs.getInstance().getById(newDialogId);
    const curPinnedId = curDlg ? curDlg.pinnedMessageId : 0;
    if (curPinnedId !== this.lastPinnedMsgId) {
      // 同步更新会话 id: 原实现漏更 → 切到新会话且双方 pinnedMessageId 相同 (如都为 0,
      // 绝大多数会话无置顶) 时, 首轮走本分支后 lastPinnedDialogId 仍是旧会话, 下一条通知
      // 再进 else-if → 每次切会话都冗余 getChatPinnedMessages 一次
      this.lastPinnedMsgId = curPinnedId;
      this.lastPinnedDialogId = newDialogId;
      this.loadPinned();
    } else if (newDialogId !== this.lastPinnedDialogId) {
      // 会话切换时刷新置顶横幅
      this.lastPinnedDialogId = newDialogId;
      this.lastPinnedMsgId = curPinnedId;
      this.loadPinned();
    }
  }

  /** F20: 步骤⑥ 消费跳转 id/高亮 id (高亮 1.8s 后自动清除); 返回 jumpId 供 ⑦ 滚动决策。
   *  R10 12-2 (quote 渲染收尾): 一并消费引用跳转上下文 — 在目标消息原文中校验引用片段
   *  (position 优先大小写不敏感, 失败回退全文检索), 结果存 quoteJumpRange 供消息行区间
   *  高亮 (R22 12-2b 消费: renderMessageList 行级叠加引用片段高亮条); 跨会话跳转首载
   *  通知 (switched) 与锚点重载中 (hlId 未就绪) 不消费, 上下文保留至目标会话/窗口落地。 */
  private consumeJumpAndHighlight(switched: boolean): number {
    const jumpId = History.getInstance().consumeJumpId();
    // 跳转高亮 (1.8s 后自动清除); 切会话通知上的 hlId 必属旧会话 (在途跳转被 History 丢弃后残留), 丢弃
    const hlId = History.getInstance().consumeHighlightId();
    const qj = this.pendingQuoteJump;
    if (qj !== null && hlId > 0 && !switched && qj.targetId === hlId) {
      // 引用跳转落地: 原文匹配校验 (目标消息被编辑后引用陈旧 → null, 区间高亮不显示)
      this.pendingQuoteJump = null;
      this.quoteJumpRange = this.resolveQuoteRange(qj);
    } else {
      if (qj !== null && hlId > 0 && !switched) {
        // 非引用跳转 (pin/转发/日期) 插队 → 丢弃残留引用上下文
        this.pendingQuoteJump = null;
      }
      if (hlId > 0 && !switched) {
        // 非引用跳转 → 无区间高亮
        this.quoteJumpRange = null;
      }
      // hlId===0 (无关 notify/锚点重载中/跳转失败): 保留上下文与区间, 1.8s 定时器统一清除
    }
    if (hlId > 0 && !switched) {
      this.highlightMsgId = hlId;
      if (this.highlightTimer >= 0) {
        clearTimeout(this.highlightTimer);
      }
      this.highlightTimer = setTimeout(() => {
        this.highlightMsgId = 0;
        this.quoteJumpRange = null;
        this.highlightTimer = -1;
      }, 1800) as number;
    }
    return jumpId;
  }

  /** 引用片段在目标消息原文中的匹配区间 (R10 12-2; UTF-16 code units, end 不含)。
   *  原文取目标消息正文 (正文空取媒体 caption); position 优先做大小写不敏感定位
   *  (服务端 textQuote.position 语义), 失败回退大小写不敏感全文检索 (目标消息被编辑后
   *  偏移漂移); 均失败 = 引用陈旧 (片段已不在原文) → null (区间高亮不显示)。
   *  与发送侧 History.findQuotePosition 同构 (commons 层同语义, 跨层不复用)。 */
  private resolveQuoteRange(qj: QuoteJumpContext): QuoteRange | null {
    if (qj.quoteText.length === 0) return null;
    const target = this.findMessageById(qj.targetId);
    if (target === undefined) return null;
    const original: string = target.text.length > 0 ? target.text : target.mediaCaption;
    if (original.length === 0) return null;
    const q: string = qj.quoteText.toLowerCase();
    const ql: number = qj.quoteText.length;
    const pos: number = qj.quotePosition;
    if (pos >= 0 && pos + ql <= original.length &&
      original.substring(pos, pos + ql).toLowerCase() === q) {
      return { start: pos, end: pos + ql };
    }
    const idx: number = original.toLowerCase().indexOf(q);
    if (idx >= 0) {
      return { start: idx, end: idx + ql };
    }
    return null;
  }

  /** 按消息 id 查当前窗口消息 (含相册组成员; 找不到返回 undefined) */
  private findMessageById(id: number): TGMessage | undefined {
    for (const it of this.items) {
      if (it.kind === 'msg' && it.msg !== undefined && it.msg.id === id) {
        return it.msg;
      }
      if (it.kind === 'album' && it.album !== undefined) {
        for (const am of it.album) {
          if (am.id === id) return am;
        }
      }
    }
    return undefined;
  }

  /** 引用段高亮目标 (R22 12-2b quoteJumpRange 消费): 行内命中消息 —
   *  单消息行=msg.id===highlightMsgId; 相册组=任一组员命中 (跳转目标可能是相册成员)。
   *  返回目标消息供区间/原文取用, 无命中返回 null。 */
  private quoteHighlightTarget(item: HistoryRenderItem): TGMessage | null {
    if (this.quoteJumpRange === null) return null;
    if (item.kind === 'msg' && item.msg !== undefined && item.msg.id === this.highlightMsgId) {
      return item.msg;
    }
    if (item.kind === 'album' && item.album !== undefined) {
      for (const am of item.album) {
        if (am.id === this.highlightMsgId) return am;
      }
    }
    return null;
  }

  /** F20: 步骤⑦ 滚动决策 — 上滑加载锚定/跳转/恢复位置/未读定位/滚底/新消息浮条,
   *  else-if 链互斥, 分支顺序与条件与原实现逐条一致。 */
  private applyScrollDecision(newDialogId: number, switched: boolean, atBottom: boolean, list: HistoryRenderItem[],
    prevLen: number, append: boolean, prevMsgsLen: number, jumpId: number, prevMsgCount: number): void {
    if (this.loadOlderAnchorId > 0) {
      // 上滑加载锚定 —— 滚回加载前顶部消息, 防 onDataReloaded 后跳到顶部
      const anchorId = this.loadOlderAnchorId;
      // R5 #28 竞态守卫: 锚点仅在 loadOlder 头部插入真正落地时才消费/清零。
      // 在途期间 (loadOlderInFlight>0, promise 未落定) 的无关 fanout (新消息尾部追加/
      // 已读/反应 — History 150ms 节流合并) 不会改动列表头部; 若此时无条件清零,
      // loadOlder 头插完成后的 notify 已无锚点 → 不滚回 (列表跳到顶部)。
      // 判据: 新列表首个真实消息 id !== 锚点 = 头插把锚点推离首位, 才视为头插落地。
      // (loadOlder 0 新增时不扇出 — History.ets:1445 仅 fresh>0 才 notify;
      //  .then/.catch 的 loadOlderInFlight 归零与 anchor 复位逻辑保留, 见 onReachStart)
      if (this.firstMsgIdOf(list) !== anchorId) {
        this.loadOlderAnchorId = 0;
        const idx = this.items.findIndex((it: HistoryRenderItem): boolean => {
          if (it.kind === 'msg') {
            return it.msg !== undefined && it.msg.id === anchorId;
          }
          if (it.kind === 'album' && it.album !== undefined) {
            for (const am of (it.album as TGMessage[])) {
              if (am.id === anchorId) return true;
            }
          }
          return false;
        });
        if (idx > 0) {
          this.smoothScrollToIndex(idx);
        }
      }
      // 锚定期间收到跳转请求: 锚定完成后补跳转 (原实现 jumpId 已消费但被丢弃;
      // 头插未落地时同样执行 — 跳转 notify 自身即新头部, 不依赖本次锚点消费)
      if (jumpId > 0) {
        this.pendingNew = 0;
        this.scrollToMsg(jumpId);
      }
    } else if (jumpId > 0) {
      this.scrollToMsg(jumpId);
      this.pendingNew = 0;
    } else if (this.pendingRestoreDialogId === newDialogId && this.items.length > 0) {
      // P0-1: 恢复保存的滚动位置 (切会话首通知常为空列表, 首个非空列表通知执行;
      // 保存消息不在当前加载窗口 (深翻历史) 时静默保持窗口顶部)
      const savedMsgId = this.pendingRestoreMsgId;
      this.pendingRestoreDialogId = -2;
      this.pendingRestoreMsgId = 0;
      this.unreadPositionedDialogId = newDialogId;   // 已恢复 → 不再重复定位未读
      if (savedMsgId > 0) {
        this.scrollToMsg(savedMsgId);
      } else {
        this.scrollBottom();
      }
      this.pendingNew = 0;
    } else if (this.shouldPositionToUnread(newDialogId)) {
      // 打开会话定位到未读分隔条 (tdesktop 行为, 仅新会话首载一次)
      this.unreadPositionedDialogId = newDialogId;
      const uIdx = this.items.findIndex((it: HistoryRenderItem): boolean => it.kind === 'unread');
      if (uIdx >= 0) {
        const target = Math.max(0, uIdx - 1);
        // F83 (R48 B19-02): 未读定位定时器句柄化 + 回调首部销毁守卫 (快速切会话/手机布局
        // 切换销毁面板后, 不再对已销毁 List scroller 调 scrollToIndex)
        this.unreadScrollTimer = setTimeout(() => {
          this.unreadScrollTimer = -1;
          if (this.disposed) return;
          this.smoothScrollToIndex(target);
        }, 50) as number;
        this.pendingNew = 0;
      }
    } else if ((atBottom && list.length > prevLen) || switched) {
      // R6-9: atBottom 滚底加"长度真增加"门 — 原实现任何重建 (已读回执/反应/编辑/媒体
      // 元数据, 长度不变) 只要 nearBottom 快照为 true 就强制滚底; 而高视频气泡 (60% 视口)
      // 会让 end.index 落在末 3 行内误判 nearBottom=true → 用户在列表中部看视频时被
      // 无关事件拽到底部。切会话 (switched) 滚底语义保持。
      this.scrollBottom();
      this.pendingNew = 0;
    } else if (list.length > prevLen) {
      // 向上翻看历史时新消息到达: 只显示浮条, 不抢滚动 (tdesktop 行为);
      // 仅统计 msg/album 真实消息 (date/unread 分隔项不计入, 防浮条数字偏大)
      const added: number = countMessages(list) - prevMsgCount;
      if (added > 0) {
        // 上翻历史时自己发消息 → 强制滚底 (自发送消息预期立即可见, 不落入浮条);
        // 仅尾部追加路径能精确定位新增段 (整表重建无法区分新旧, 保守只弹浮条);
        // this.prevMsgs 在步骤②已整体赋值为本次 msgs, 此处等价原闭包内 msgs 引用
        const selfSent: boolean = append && this.prevMsgs.slice(prevMsgsLen).some((m: TGMessage): boolean => m.isOutgoing);
        if (selfSent) {
          this.scrollBottom();
          this.pendingNew = 0;
        } else {
          this.pendingNew += added;
        }
      }
    }
  }
  /** R5 #28: 渲染列表首个真实消息 id (跳过 date/unread 分隔; 相册取组内首条; 无消息返回 0)。
   *  用于判定 loadOlder 头部插入是否落地 — 头插前锚点即首位消息, 头插后首位变为更旧消息。 */
  private firstMsgIdOf(list: HistoryRenderItem[]): number {
    for (const it of list) {
      if (it.kind === 'msg' && it.msg !== undefined) return it.msg.id;
      if (it.kind === 'album' && it.album !== undefined && it.album.length > 0) return it.album[0].id;
    }
    return 0;
  }

  /** V4 坑 #35/#36: 上滑加载更旧消息 — onReachStart 触顶 与 停顶/不足一屏主动加载共用入口。
   *  锚点/在途/代次逻辑与 R53 版 onReachStart 闭包一致 (锚点必须在 loadOlder 前同步写入:
   *  onChangeCb 在 loadOlder 内部 notify() 时即触发, 先于 promise resolve);
   *  在途/锚定中直接返回 (loadOlder 内部另有 loadingOlder/noMoreOlder 守卫) */
  private requestLoadOlder(): void {
    if (this.loadOlderAnchorId > 0 || this.loadOlderInFlight > 0) {
      // R6-3: 排障日志 — 锚点/inFlight 残留是翻页假死的第一嫌疑, 每次被拦都留痕
      L.info('requestLoadOlder 拦截 anchor=%{public}d inFlight=%{public}d noMore=%{public}s',
        this.loadOlderAnchorId, this.loadOlderInFlight,
        String(History.getInstance().isNoMoreOlder()));
      return;
    }
    const msgs = History.getInstance().getMessages();
    const anchor = msgs.length > 0 ? msgs[0].id : 0;
    this.loadOlderAnchorId = anchor;
    this.loadOlderInFlight++;
    // P0 打开链: 在途分页回程代次快照 — 请求期间又 openChat (重开/切会话) → 丢弃回程
    const gen = UiStore.getInstance().generation;
    History.getInstance().loadOlder().then((started: boolean) => {
      this.loadOlderInFlight--;
      if (UiStore.getInstance().generation !== gen) return;
      // 未发起加载且无在途加载 → 复位锚点, 防残留滚动。
      // R6-3 兜底: started=true 但 noMoreOlder 已置 (0 新增到顶, 无 notify 扇出,
      // 锚点消费路径 applyScrollDecision 不会触发) → 同样复位, 防锚点永久残留
      // 把后续 requestLoadOlder 全部拦死 (翻页假死)
      if ((!started || History.getInstance().isNoMoreOlder())
        && this.loadOlderInFlight <= 0 && this.loadOlderAnchorId === anchor) {
        this.loadOlderAnchorId = 0;
      }
    }).catch(() => {
      this.loadOlderInFlight--;
      if (UiStore.getInstance().generation !== gen) return;
      if (this.loadOlderAnchorId === anchor) {
        this.loadOlderAnchorId = 0;
      }
    });
  }

  private lastPinnedDialogId: number = -1;
  /** 上一次置顶消息ID, 变化时刷新横幅 */
  private lastPinnedMsgId: number = -1;
  /** 群成员角色缓存 (key=userId, value=角色标识 + 写入时间戳)。
   *  F20: value 由 string 升级为 {role, ts} 以支持 5min TTL 过期重查 (见 SENDER_ROLE_TTL_MS);
   *  @State 重赋值驱动徽标渲染 (沿用 selectedIds 的 Set/Map 重赋值观察模式)。 */
  @Local senderRoleCache: Map<number, SenderRoleEntry> = new Map();
  /** 角色请求去重 (请求中 userId 集合, 防同用户多行并发重复请求) */
  private senderRolePending: Set<number> = new Set();
  /** 缓存所属会话 id (切会话时清空) */
  private senderRoleDialogId: number = -1;
  /** L5 重建: 选中会话变化 → 直开 History.open (状态驱动中栏刷新核心路径;
   *  History.open 幂等: 在途去重/已加载早退+notifyNow/失败重试/R23 空结果退避/连接就绪自动重载)。
   *  与 MainWindow.onChangeCb 兜底重开分支互补: @Watch 仅值变化触发, 同会话重复点击
   *  (值不变) 由 onChangeCb 的 lastError/未就绪检查承担。 */
  @Monitor('chatId')
  private onChatIdChanged(propName: string): void {
    if (this.chatId === 0) return;
    const h = History.getInstance();
    // 兜底条件与 MainWindow.onChangeCb 一致: 会话不符/上次失败/列表空 → 重开
    if (h.getDialogId() !== this.chatId || h.lastError.length > 0 || !h.hasMessages()) {
      h.open(this.chatId).catch(() => {});
    }
  }

  /** P0 打开链 (契约 §4.2): UiStore.generation 变化 → 重开当前会话 (selectedChatId 为真源)。
   *  UiStore.openChat 每次自增 generation (同会话重复点击也变化) — 修复 §3 根因 #2
   *  「@Monitor 同值不触发」; History.open 幂等 (在途去重/已加载早退+notifyNow/失败重试),
   *  同会话重开亦走 notifyNow 自愈刷新; 首屏完成后消费 jumpMessageId 跳消息。
   *  closeChat (selectedChatId=0) 不重开 — 返回列表由父层承担。 */
  @Monitor('uiStore.generation')
  private onGenerationChanged(propName: string): void {
    const target: number = this.uiStore.selectedChatId;
    if (target === 0) return;
    const gen: number = this.uiStore.generation;
    History.getInstance().open(target).then(() => {
      this.consumePendingJump(gen);
    }).catch(() => {});
  }

  /** P0 打开链: 消费 UiStore.jumpMessageId 跳消息 (consumeJumpMessageId 取走即清零, 防二次消费)。
   *  gen = 请求发起时的打开代次快照 — 在途期间又 openChat (generation 变化) → 本次消费作废,
   *  防旧首屏完成后误跳新会话消息 (jumpToMessage 无代次概念, 代次校验必须在面板侧完成) */
  private consumePendingJump(gen: number): void {
    if (this.uiStore.generation !== gen) return;
    const jumpId = this.uiStore.consumeJumpMessageId();
    if (jumpId > 0) {
      History.getInstance().jumpToMessage(jumpId).then(() => {
        this.consumePendingMediaTs(jumpId);
      }).catch(() => {});
    }
  }

  /** M15: 跨会话媒体时间戳落地消费 (handleMediaTimestamp 跨会话分支登记; 与 jumpId 匹配才
   *  消费 — 在途期间新 jumpMessageId 覆盖后不误开旧目标视频; 目标不可得/非视频 toast 提示) */
  private consumePendingMediaTs(jumpId: number): void {
    const ts = this.pendingMediaTs;
    if (ts === undefined || ts.msgId !== jumpId) return;
    this.pendingMediaTs = undefined;
    const m = History.getInstance().getMessages().find((x: TGMessage): boolean => x.id === ts.msgId);
    if (m !== undefined && m.mediaType === MessageType.Video && m.mediaFileRef !== undefined) {
      this.openMediaAtTimestamp(m, ts.seconds);
    } else {
      this.getUIContext().getPromptAction().showToast({ message: rs('media_ts_failed', '无法定位该媒体时间戳') });
    }
  }

  /** 上次通知的会话 id (切会话统一复位检测, 见 onChangeCb/resetChatState) */
  private lastDialogId: number = -1;
  /** 会话级角色查询负缓存: 无管理员权限的群 getChatMember 必失败 (CHAT_ADMIN_REQUIRED),
   *  每个会话只失败一轮 → 标记后整个会话跳过 (否则每次打开群都刷 18+ 个失败请求) */
  private senderRoleDenied: number = -1;

  /** R53: 消息区实测宽高 (vp, renderMessageStack onAreaChange 上报; 0=未测量)。
   *  壁纸解码上限按实测消息区 2x — PC 分栏/手机 1 栏消息区仅部分屏宽, 优于整屏 2x 安全上界;
   *  未测量 (0) 时回退 display 整屏 2x (wallpaperCapW/H)。@State 变化驱动 Image sourceSize 重算 */
  @Local msgAreaW: number = 0;
  @Local msgAreaH: number = 0;

  /** 壁纸解码上限宽 (vp): 显示尺寸 2x — display 屏幕 vp 尺寸 ×2 (sourceSize 官方语义:
   *  解码分辨率上限, 超限等比缩放; 壁纸铺满消息区, 屏幕 2x 为安全上界防 12MP 级整图解码), 异常兜底 2048 */
  private wallpaperCapW(): number {
    // R53: 消息区实测宽优先 (onAreaChange 上报, 更贴近实际解码需求; 未测量回退整屏 2x)
    if (this.msgAreaW > 0) return Math.round(this.msgAreaW * 2);
    try {
      const d = display.getDefaultDisplaySync();
      return Math.round((d.width / Math.max(d.densityPixels, 1)) * 2);
    } catch (e) {
      return 2048;
    }
  }

  /** 壁纸解码上限高 (vp), 同 wallpaperCapW 语义 */
  private wallpaperCapH(): number {
    if (this.msgAreaH > 0) return Math.round(this.msgAreaH * 2);
    try {
      const d = display.getDefaultDisplaySync();
      return Math.round((d.height / Math.max(d.densityPixels, 1)) * 2);
    } catch (e) {
      return 2048;
    }
  }

  aboutToAppear(): void {
    // F83 (R48 B19-02): 组件(重)建 → 复位销毁守卫 (aboutToDisappear 置位)
    this.disposed = false;
    // 记录初始会话, 防首帧 onChangeCb 误清空角色缓存/误判切会话
    this.senderRoleDialogId = History.getInstance().getDialogId();
    this.lastDialogId = History.getInstance().getDialogId();
    History.getInstance().onChanged(this.onChangeCb);
    // R31-21-5: 操作条订阅 (数据源 History; 初始值直接取当前快照)
    this.actionBar = History.getInstance().getActionBar();
    History.getInstance().onActionBarChanged(this.actionBarCb);
    const list = PerfMonitor.getInstance().timeIt('build-items', () => buildItems(History.getInstance().getMessages(), History.getInstance().getDialogId(), History.getInstance().getTopicReadBoundary()));
    this.items = list;
    this.ds.update(list);
    // chat_id 可为负 (群组/频道)
    this.hasDialog = History.getInstance().getDialogId() !== 0;
    // L5 重建: 组件重建场景 (手机 1 栏 dialogs↔chat 切换/切号后重建) — chatId 初始值
    // 已由父组件传入但 History 可能未打开该会话 → 补一次 open (@Watch 只响应后续变化;
    // 条件与 onChatIdChanged 对齐: 会话不符/上次失败/列表空 → 重开)
    // P0 打开链: 冷启动深链 (openChat 先于面板创建) 时 generation 已不再变化, @Monitor 不触发 —
    // 目标会话以 UiStore.selectedChatId 兜底 (父层 chatId 未同步场景), 首屏完成后统一消费
    // 待跳消息 (consumePendingJump; open 幂等, 与 @Monitor 路径去重)
    const ui = UiStore.getInstance();
    const openTarget: number = this.chatId !== 0 ? this.chatId : ui.selectedChatId;
    if (openTarget !== 0) {
      const h = History.getInstance();
      if (h.getDialogId() !== openTarget || h.lastError.length > 0 || !h.hasMessages()) {
        h.open(openTarget).then(() => {
          this.consumePendingJump(ui.generation);
        }).catch(() => {});
      } else {
        // 会话已打开 (组件重建): 直接补消费待跳消息
        this.consumePendingJump(ui.generation);
      }
    }
    this.loadPinned();
    // 订阅连接状态驱动顶部状态条
    TDLibService.getInstance().onConnectionState(this.connCb);
    this.connState = TDLibService.getInstance().getConnectionState();
    // R8: 订阅全局播放条可见性 (播放条 56vp 覆盖列表底部, 需要底部留白防最后一条被遮;
    // 与 TGPlayerBar 同信号源, 初始值同步; 判据同 playerCtxCb — 含 GIF 自动播放排除)
    MediaPlayer.getInstance().onCurrentContextChange(this.playerCtxCb);
    // 判空用 !== 0 而非 > 0 — 群/频道 dialogId 恒为负, 与 playerCtxCb 同判据 (见其上注释);
    // GIF 自动播放中挂载 (切回聊天页) → 不占播放条 → 不留白
    this.playerBarVisible = MediaPlayer.getInstance().getCurrentMsgId() > 0
      && MediaPlayer.getInstance().getCurrentDialogId() !== 0
      && !this.isGifPlayback(MediaPlayer.getInstance().getCurrentMsgId(),
        MediaPlayer.getInstance().getCurrentDialogId())
      && MediaPlayer.getInstance().getCurrentIsAudio();
    // R8: 订阅播放条底部 inset (与 TGPlayerBar 同 PCStatusBar 信号源; 旋转/分屏重测自动
    // 通知, 见 PCStatusBar.measure; 缓存命中立即回调一次)
    PCStatusBar.measure(this.getUIContext(), this.playerInsetCb);
    // 回底浮条总未读数 (Dialogs 未读订阅; 退订 in aboutToDisappear, 切号重注册 in switchAccountCb)
    Dialogs.getInstance().onChanged(this.dialogsCb);
    const initDlg = Dialogs.getInstance().getSelected();
    this.chatUnread = initDlg !== undefined ? initDlg.unreadCount : 0;
    this.chatMentionsUnread = initDlg !== undefined ? initDlg.unreadMentionsCount : 0;
    // 订阅 WebApp 按钮 → 应用内 ArkWeb 打开
    NotificationCenter.getInstance().observe(TGEvent.WebAppOpen, this.webAppCb);
    // 聊天背景切换 → 触发重渲染
    NotificationCenter.getInstance().observe(TGEvent.ChatBgChanged, this.chatBgCb);
    // FIX-04: 会话表情主题变更 → 重渲染背景渐变 (updateChatTheme 订阅消费; 退订 in aboutToDisappear)
    ChatThemeStore.instance.onChange(this.chatThemeCb);
    // P0-4: 初始解析壁纸图片路径 (启动时已应用壁纸的场景)
    this.refreshWallpaperImg();
    // v3 返回栈 (契约 §2.1): 本面板不再 observe(BackRequested) 消化返回 — 返回唯一入口
    // BackDispatcher 分层; 第 7 层 (聊天内浮层) 经模块级查询/关闭桥 (见文件头) 查询本面板
    // 浮层状态并逐层关闭。生命周期注册/注销防泄漏 (对齐 SettingsPanel.hasSettingsSubPanel 范式)
    chatOverlayGetter = (): boolean => this.isAnyChatOverlayOpen();
    chatOverlayCloser = (): void => { this.closeTopChatOverlay(); };
    // B11: 订阅多选快捷键事件 (Ctrl+C 复制选中 / Delete 删除选中; 发布见 MainWindowShortcuts,
    // 仅在 selectMode 激活时发布, 此处守卫幂等)
    NotificationCenter.getInstance().observe(TGEvent.SelectCopyRequested, this.selectCopyCb);
    NotificationCenter.getInstance().observe(TGEvent.SelectDeleteRequested, this.selectDeleteCb);
    // X16: 订阅 Ctrl+A 全选/取消全选 (发布见 MainWindowShortcuts; 非多选态进入多选并全选,
    // 无可选消息忽略)
    NotificationCenter.getInstance().observe(TGEvent.SelectAllRequested, this.selectAllCb);
    // 多账号切换 → 重注册 History 监听器并重建 items (History.dispose 清空全部 UI 监听器,
    // MainWindow Ready→Ready 切号不重建本组件, 不重注册则切号后点会话中栏永不更新; 见 switchAccountCb)
    NotificationCenter.getInstance().observe(TGEvent.SwitchAccount, this.switchAccountCb);
    // FIX-37g: 群通话会话头部入口 (MainWindow 发布 → 打开 GroupCallPanel; 与 handleGroupCallClick 同浮层)
    NotificationCenter.getInstance().observe(TGEvent.OpenGroupCall, this.groupCallOpenCb);
    // R29-45-3: Ctrl+Shift+S 定时消息列表 (MainWindowShortcuts 发布 → overlayPage='scheduled')
    NotificationCenter.getInstance().observe(TGEvent.ShowScheduledRequested, this.showScheduledCb);
    // R38 FIX-14: 状态行日期点击 → 日期跳转浮层 (MessageBubble 发布; 退订 in aboutToDisappear)
    NotificationCenter.getInstance().observe(TGEvent.OpenDateJump, this.dateJumpCb);
    // 24-3b: 注册收藏夹搜索桥 (SavedTopicsPanel 子区条搜索框 → 'savedsearch' 浮层; 卸载注销)
    SavedSearchBridge.register(this.savedSearchBridgeCb);
    // F35 (24-A24-02): 订阅标签集合变化 (updateSavedMessagesTags → 搜索浮层 chip 刷新;
    // 退订 in aboutToDisappear, 防泄漏; 文档 §3.2 经 UpdateHub 按类型订阅, 不订 raw 流)
    this.savedTagsUnsub = UpdateHub.get().register('updateSavedMessagesTags', this.savedTagsUpdateCb);
    // 上报初始浮层状态 (组1 返回键协议)
    this.syncFloaterFlag();
    // Y21: 订阅软键盘高度 (键盘弹起 → 输入区上移避让; 退订 in aboutToDisappear)
    this.subscribeKeyboard();
  }

  /** Y21: 订阅软键盘高度变化 — window.on('keyboardHeightChange') (API 10+,
   *  js-apis-window.md: keyboardHeightChange 事件, 回调参数=键盘高度 vp, 收起为 0)。
   *  为什么在 HistoryPanel: ① 输入区所在面板, 键盘高度消费方 (Composer) 的父级;
   *  ② compact 判定在此 (1 栏模式输入区下方还有 MainWindowBottomDock, 避让量须扣 dock 高,
   *  见 keyboardInset) — EntryAbility 仅为窗口全屏层, 不直接处理键盘高度 (原注释已销项)。
   *  复用 TGSidebarHeader.ets:36-103 窗口监听范式: 固定回调引用 + 销毁守卫 + off 同引用 */
  private subscribeKeyboard(): void {
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      // window.getLastWindow(ctx): 异步取当前窗口实例 (入参为宿主 UIAbilityContext; API 12 起
      // 标记 deprecated, UIContext.getWindow 未全版本可用前沿用此路径, 见 docs/pitfalls/kit-arkui.md);
      // 取窗失败 Promise reject, 由下方 catch 保持初始高度 0
      window.getLastWindow(ctx).then((win: window.Window) => {
        // 组件已销毁: 丢弃句柄, 不再注册监听 (销毁前已注册的由 aboutToDisappear 解除)
        if (this.disposed) return;
        this.kbWinRef = win;
        win.on('keyboardHeightChange', this.kbCb);
        // 初始值补齐: 组件(重)建时键盘已弹开 (如切号重建) 不会再发高度变化事件 → 直接读
        // 键盘避让区 (getWindowAvoidArea TYPE_KEYBOARD, API 10+, 同步返回, 高度单位 px);
        // 读失败/未弹起 (height=0) 保持初始 0
        try {
          const area = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_KEYBOARD);
          if (area && area.bottomRect.height > 0) {
            this.keyboardH = Math.max(0, this.getUIContext().px2vp(area.bottomRect.height));
          }
        } catch (e) {
          // 避让区读取失败: 保持初始 0
        }
      }).catch(() => {
        // 取窗失败: 保持键盘高度 0 (不避让, 与未实现时行为一致)
      });
    } catch (e) {
      // 订阅失败: 保持初始 0
    }
  }

  /** Y21: 键盘避让垫高 (vp) — 软键盘高度减去输入区下方已占用的固定底部空间:
   *  1 栏 compact 模式输入区下方还有 MainWindowBottomDock (固定高 52vp,
   *  见 MainWindowBottomDock.ets:74), 全量避让会把输入区抬到键盘上方 52vp 悬空;
   *  ≥2 栏无 dock, 直接取键盘全高。max(0) 防异常高度负值 (键盘高度 < dock 高时
   *  dock 已遮挡键盘上缘, 输入区不抬升)。@State keyboardH 依赖 → 变化触发重渲染下传 */
  private keyboardInset(): number {
    const kb = this.keyboardH;
    if (kb <= 0) return 0;
    const bottom = this.compact ? 52 : 0;
    return kb > bottom ? kb - bottom : 0;
  }

  /** 加载当前会话所有置顶消息 (多条, 无置顶则清空横幅) */
  private async loadPinned(): Promise<void> {
    const dlgId = History.getInstance().getDialogId();
    if (dlgId === 0) {
      this.pinnedItems = [];
      this.pinnedIdx = 0;
      return;
    }
    // P0 打开链: 在途回程代次快照 (打开期间又 openChat → 丢弃过期置顶结果)
    const gen = UiStore.getInstance().generation;
    try {
      const messages = await TDLibService.getInstance().getChatPinnedMessages(dlgId);
      // 竞态保护: 快速切会话后丢弃旧会话的置顶结果, 防覆盖新会话横幅
      if (History.getInstance().getDialogId() !== dlgId || UiStore.getInstance().generation !== gen) return;
      const items: PinnedItem[] = [];
      for (let i = 0; i < messages.length; i++) {
        const res = messages[i];
        const content = res['content'] as Record<string, Object> | undefined;
        let text = '';
        if (content) {
          const ct = content['@type'] as string;
          if (ct === 'messageText') {
            const ft = content['text'] as Record<string, Object> | undefined;
            text = ft ? String(ft['text'] ?? '') : '';
          } else if (ct === 'messagePhoto') {
            text = rs('placeholder_photo', '[照片]');
          } else if (ct === 'messageVideo') {
            text = rs('placeholder_video', '[视频]');
          } else if (ct === 'messageDocument') {
            text = rs('placeholder_file', '[文件]');
          } else if (ct === 'messageVoiceNote') {
            text = rs('placeholder_voice', '[语音]');
          } else {
            text = rs('placeholder_message', '[消息]');
          }
        }
        if (text.length === 0) text = rs('placeholder_message', '[消息]');
        items.push({
          msgId: res['id'] as number,
          text: text.length > 50 ? text.substring(0, 50) + '…' : text,
        });
      }
      this.pinnedItems = items;
      this.pinnedIdx = 0;
    } catch (e) {
      this.pinnedItems = [];
      this.pinnedIdx = 0;
    }
  }

  aboutToDisappear(): void {
    History.getInstance().removeListener(this.onChangeCb);
    // R31-21-5: 退订操作条监听 (与订阅配对, 防泄漏)
    History.getInstance().removeActionBarListener(this.actionBarCb);
    // 退订连接状态 (防泄漏)
    TDLibService.getInstance().removeConnectionListener(this.connCb);
    // R8: 退订全局播放条可见性 (与 aboutToAppear 订阅配对)
    MediaPlayer.getInstance().removeCurrentContextListener(this.playerCtxCb);
    // R8: 退订播放条 inset 重测通知 (与 aboutToAppear 订阅配对; 防闭包持实例泄漏, F21 范式)
    PCStatusBar.unregister(this.playerInsetCb);
    // 退订会话未读监听 (防泄漏)
    Dialogs.getInstance().removeListener(this.dialogsCb);
    // 退订 WebApp 按钮
    NotificationCenter.getInstance().remove(TGEvent.WebAppOpen, this.webAppCb);
    NotificationCenter.getInstance().remove(TGEvent.ChatBgChanged, this.chatBgCb);
    // 退订会话主题变更 (FIX-04, 与 aboutToAppear 订阅配对, 防泄漏)
    ChatThemeStore.instance.removeChangeListener(this.chatThemeCb);
    // v3 返回栈 (契约 §2.1): 注销聊天内浮层查询/关闭注册 (与 aboutToAppear 配对;
    // 注销后 isAnyChatOverlayOpen/closeChatOverlay 恒 no-op, 不产生粘滞)
    chatOverlayGetter = null;
    chatOverlayCloser = null;
    // 退订多选快捷键事件 (B11)
    NotificationCenter.getInstance().remove(TGEvent.SelectCopyRequested, this.selectCopyCb);
    NotificationCenter.getInstance().remove(TGEvent.SelectDeleteRequested, this.selectDeleteCb);
    // X16: 退订 Ctrl+A 全选事件 (与订阅配对, 防泄漏)
    NotificationCenter.getInstance().remove(TGEvent.SelectAllRequested, this.selectAllCb);
    // B11: 组件销毁时复位多选静态标志 (手机 1 栏 dialogs 视图切换会销毁本组件, 残留 true
    // 会让 MainWindowShortcuts 继续吞 Ctrl+C/Delete/Esc 且 post 无消费者 — 复制失效/Esc 死键)
    SelectModeState.active = false;
    // R14: 组件卸载时补发浮层标志复位 (若销毁时浮层仍开着, MainWindow 残留 chatFloaterOpen=true
    // 会让 decideEscape 走 backRequested 转发落空、decideBack 走 'none' 使返回键不消费 — 死键)
    NotificationCenter.getInstance().post(TGEvent.ChatFloaterChange, false);
    // 退订多账号切换重注册
    NotificationCenter.getInstance().remove(TGEvent.SwitchAccount, this.switchAccountCb);
    // 退订群通话会话头部入口 (FIX-37g)
    NotificationCenter.getInstance().remove(TGEvent.OpenGroupCall, this.groupCallOpenCb);
    // R29-45-3: 退订定时消息列表快捷键 (与订阅配对, 防泄漏)
    NotificationCenter.getInstance().remove(TGEvent.ShowScheduledRequested, this.showScheduledCb);
    // R38 FIX-14: 退订状态行日期点击事件 (与订阅配对, 防泄漏)
    NotificationCenter.getInstance().remove(TGEvent.OpenDateJump, this.dateJumpCb);
    // 24-3b: 注销收藏夹搜索桥 (防悬空回调持有已销毁实例)
    SavedSearchBridge.register(null);
    // F35 (24-A24-02): 退订标签集合变化 (与 aboutToAppear 订阅配对, 防泄漏)
    if (this.savedTagsUnsub !== null) {
      this.savedTagsUnsub();
      this.savedTagsUnsub = null;
    }
    // 高亮定时器清理
    if (this.highlightTimer >= 0) {
      clearTimeout(this.highlightTimer);
      this.highlightTimer = -1;
    }
    // F83 (R48 B19-02): 销毁守卫置位 + 滚动定时器清理 (未读定位 50ms 句柄化清理;
    // scrollWithRetry 链无句柄, 由 disposed 守卫在回调首部作废)
    this.disposed = true;
    if (this.unreadScrollTimer >= 0) {
      clearTimeout(this.unreadScrollTimer);
      this.unreadScrollTimer = -1;
    }
    // Y21: 退订软键盘高度 (与 aboutToAppear 订阅配对, 防监听泄漏; disposed 已置位,
    // 未决的 getLastWindow 异步回调会被订阅侧销毁守卫丢弃)
    if (this.kbWinRef !== undefined) {
      try {
        // off('keyboardHeightChange', 同引用回调): 仅解绑本组件注册的监听, 不误伤同窗口其他监听
        this.kbWinRef.off('keyboardHeightChange', this.kbCb);
      } catch (e) {
        // 监听解除失败: 忽略
      }
      this.kbWinRef = undefined;
    }
    // R52 (49-perf-memory): M15 媒体时间戳 seek 轮询清理 (面板销毁后不再空转至 5s 超时)
    if (this.mediaSeekTimer >= 0) {
      clearInterval(this.mediaSeekTimer);
      this.mediaSeekTimer = -1;
    }
  }

  /** v3 返回栈 (契约 §2.1): backCb 整段删除 — 本面板不再订阅 BackRequested 自己消化返回。
   *  返回唯一入口 BackDispatcher (Index.onBackPress / EntryAbility / 顶栏 ← / 左缘热区),
   *  第 7 层 (聊天内浮层) 经模块级 isAnyChatOverlayOpen/closeChatOverlay 查询并逐层关闭
   *  (关闭优先级即原 backCb 顺序: 多选 > overlayPage > 资料 > 反应列表 > 编辑历史 > 群通话 >
   *  日期跳转 > 消息菜单; WebApp 归第 5 层 webAppBack, 查看器归 MediaViewerSession 第 3 层,
   *  均不在此列)。 */

  /** B11: 多选态 Ctrl+C → 复制选中消息文本 (MainWindowShortcuts 广播; 复用 HistoryActions.copy
   *  多选分支: 收集 selectedIds 文本 → 写剪贴板 → 提示; 空选/无文本自带 toast) */
  private selectCopyCb: (...args: Object[]) => void = () => {
    if (!this.selectMode) return;
    this.actions.handleMenuAction('copy', '', this.menuMsg);
  };

  /** B11: 多选态 Delete → 删除选中 (batchDelete 自带确认对话框: 取消/仅本端/撤回) */
  private selectDeleteCb: (...args: Object[]) => void = () => {
    if (!this.selectMode) return;
    this.batchDelete();
  };

  /** X16: Ctrl+A 全选/取消全选 (MainWindowShortcuts 广播; 非多选态直接进入多选并全选 —
   *  tdesktop 聊天内 SelectAll 语义; 无可选消息 (空会话/全服务消息) 时保持原态;
   *  toggleSelectAll 自带全选上限 100 条提示) */
  private selectAllCb: (...args: Object[]) => void = () => {
    const ids = this.allSelectableIds();
    if (ids.size === 0) return;
    if (!this.selectMode) {
      this.selectMode = true;
      this.syncFloaterFlag();
    }
    this.toggleSelectAll();
  };

  /** 多账号切换 → History.dispose() 已清空全部 UI 监听器 (含本组件的 onChangeCb),
   *  MainWindow Ready→Ready 切号不重建本组件 → 必须在此重注册并重建 items/ds,
   *  否则切号后点会话中栏永不更新 (对齐 MainWindow.switchCb 重注册 Dialogs 的修法)。
   *  事件在 AccountManager.switchTo 末尾 post (dispose 之后), 重注册不会被再次清掉。 */
  private switchAccountCb: (index: Object) => void = (index: Object) => {
    History.getInstance().onChanged(this.onChangeCb);
    // R31-21-5: 切号 History.dispose() 已清空操作条监听 → 重注册并同步当前值
    History.getInstance().onActionBarChanged(this.actionBarCb);
    this.actionBar = History.getInstance().getActionBar();
    // 切号 Dialogs.dispose() 已清空监听器 → 重注册未读订阅 (回底浮条数字)
    Dialogs.getInstance().onChanged(this.dialogsCb);
    const msgs = History.getInstance().getMessages();
    const list = PerfMonitor.getInstance().timeIt('build-items', () => buildItems(msgs, History.getInstance().getDialogId(), History.getInstance().getTopicReadBoundary()));
    this.prevMsgs = msgs;
    const initDlgId = History.getInstance().getDialogId();
    const initDlg = Dialogs.getInstance().getById(initDlgId);
    this.prevReadInboxMaxId = initDlg ? initDlg.readInboxMaxId : 0;
    this.items = list;
    this.ds.update(list);
    const curDlgId = initDlgId;
    this.hasDialog = curDlgId !== 0;
    this.loadError = '';
    // 24b: 切号重建同样走双模式切换条刷新 (收藏夹子区/论坛话题)
    this.refreshTopicBar();
    this.hasScheduled = History.getInstance().hasScheduledMessages();
    this.lastDialogId = curDlgId;
    this.senderRoleDialogId = curDlgId;
    this.senderRoleCache = new Map();
    this.senderRolePending.clear();
    this.senderRoleDenied = -1;
    this.floatingDialogId = curDlgId;
    // P0-1: 切号清空会话滚动位置 (不同账号会话数据独立, 防串位)
    this.scrollPositions.clear();
    this.pendingRestoreDialogId = -2;
    this.pendingRestoreMsgId = 0;
    // PC_19: 切号清空回复返回栈 (不同账号会话数据独立, 防跨号串位)
    this.replyReturnStack = [];
    // R6-01: 切号立即复位未读角标 (新账号数据由后续 notify 回填, 防旧号数字短暂残留)
    this.chatUnread = 0;
    this.chatMentionsUnread = 0;
    this.resetChatState();
    this.loadPinned();
  };

  /** v3 返回栈 (契约 §2.1 第 7 层): 聊天内浮层查询 — 多选/消息菜单/资料/反应列表/日期跳转/
   *  编辑历史/群通话/overlayPage 路由任一打开 = true, 供 BackDispatcher 分层。
   *  WebApp 归第 5 层 (isWebAppOpen 查询, 不在本查询内); 查看器归 MediaViewerSession
   *  (第 3 层, 不在本查询内); 系统 Sheet (bindSheet $$ 绑定) 受第 0 层约束 (系统返回自动
   *  复位), 此处一并报告便于 Dispatcher 兜底关闭。 */
  private isAnyChatOverlayOpen(): boolean {
    return this.selectMode || this.showMenu || this.senderProfile !== undefined ||
      this.reactionList !== undefined || this.editHistory !== undefined ||
      this.groupCall !== undefined || this.showDateJump || this.overlayPage !== '';
  }

  /** v3 返回栈 (契约 §2.1 第 7 层): 关闭最上层聊天内浮层 (优先级 = 原 backCb 顺序:
   *  多选 > overlayPage > 资料 > 反应列表 > 编辑历史 > 群通话 > 日期跳转 > 消息菜单)。
   *  WebApp 关闭走 BackDispatcher 第 5 层 webAppBack (isWebAppOpen 判层), 不在本层。
   *  每次只关一层, 由 BackDispatcher 按层重复调用; 查看器/系统 Sheet 不在此列。 */
  private closeTopChatOverlay(): void {
    if (this.selectMode) {
      this.exitSelectMode();
      return;
    }
    if (this.overlayPage !== '') {
      // 举报补充说明弹窗: 关闭时同步清空输入 (onCancel 已清, 此处补齐), 防下次打开显示旧内容
      if (this.overlayPage === 'reportText') {
        this.reportTextInput = '';
      }
      // 转发/已读者为 bindSheet 承载: 复位 overlayPage 时同步收 Sheet (契约 §3 #10)
      if (this.overlayPage === 'forward') {
        this.forwardSheetOpen = false;
      }
      if (this.overlayPage === 'readers') {
        this.readersSheetOpen = false;
      }
      // 其余浮层路由 (sharegame/scheduled/reportText/savedtags/savedsearch) 的 Sheet 由
      // @Monitor('overlayPage') 随 overlayPage 复位自动收起 (见 onOverlayPageSheetSync)
      this.overlayPage = '';
      this.syncFloaterFlag();
      return;
    }
    if (this.senderProfile !== undefined) {
      this.senderProfile = undefined;
      this.syncFloaterFlag();
      return;
    }
    if (this.reactionList !== undefined) {
      this.reactionList = undefined;
      this.syncFloaterFlag();
      return;
    }
    // F07: 编辑历史弹窗 (独立 @Local, 与 overlayPage 互斥路由并行的浮层)
    if (this.editHistory !== undefined) {
      this.editHistory = undefined;
      this.syncFloaterFlag();
      return;
    }
    // 群通话面板 (独立 @Local; Sheet 由 @Monitor('groupCall') 随状态复位自动收起)
    if (this.groupCall !== undefined) {
      this.groupCall = undefined;
      this.syncFloaterFlag();
      return;
    }
    // 日期跳转浮层 (MediaJumpCalendar)
    if (this.showDateJump) {
      this.showDateJump = false;
      this.syncFloaterFlag();
      return;
    }
    if (this.showMenu) {
      this.showMenu = false;
      this.syncFloaterFlag();
    }
  }

  /** 上报"存在需优先关闭的关键浮层"状态 (组1 MainWindow 返回键协议: 浮层存在时返回键逐级关闭, 不退出应用)。
   *  在所有打开/关闭关键浮层的入口调用; aboutToAppear 末尾上报一次初始值。
   *  v3: 查看器不再经本标志上报 (开合唯一真源 MediaViewerSession, MainWindow 侧 anyModal
   *  判定应并入 MediaViewerSession.isOpen, 见主控汇总)。 */
  private syncFloaterFlag(): void {
    // B11: 同步选择模式静态标志 (MainWindowShortcuts 据此判定 Ctrl+C/Delete/Esc 多选分支;
    // 本函数是 selectMode 全部写路径必经点: enterSelect/toggleSelect/exitSelectMode/resetChatState)
    SelectModeState.active = this.selectMode;
    const hasFloater: boolean = this.overlayPage !== '' || this.selectMode ||
      this.showMenu || this.showDateJump ||
      this.senderProfile !== undefined || this.reactionList !== undefined ||
      this.editHistory !== undefined || this.groupCall !== undefined;
    NotificationCenter.getInstance().post(TGEvent.ChatFloaterChange, hasFloater);
  }

  /** 切会话/切号 → 统一复位聊天内状态 (滚动/未读定位/浮层/多选/高亮/置顶), 防旧会话残留。
   *  覆盖: 查看器 (MediaViewerSession.close)/WebApp (WebAppPanelState 复位)/消息菜单/转发/
   *  定时/举报/已读/资料/反应列表/日期跳转/回底浮条。 */
  private resetChatState(): void {
    this.nearBottom = true;
    this.pendingNew = 0;
    this.unreadPositionedDialogId = 0;   // 新会话重新定位未读
    this.prevMsgs = [];
    this.loadOlderAnchorId = 0;
    this.openBatchTs = Date.now();   // V4: 新 open 批次 → 挂载期 300ms 触顶忽略窗口重置
    this.scrollSettled = false;      // V4: 滚动落地检测复位
    // v3 (契约 §2.2): 查看器状态整组删除, 切会话关查看器走唯一真源 (等价 v2 清 viewerPath 卸载;
    // 未打开时 close() 幂等 no-op)
    MediaViewerSession.getInstance().close();
    // v3 上提: WebApp 挂载开关随会话切换复位 (等价旧 webAppUrl 置空卸载; 面板
    // aboutToDisappear 对称清 url, 未打开时置 false 幂等 no-op)
    WebAppPanelState.instance.isOpen = false;
    this.showMenu = false;
    this.overlayPage = '';
    this.forwardSheetOpen = false;
    this.readersSheetOpen = false;
    this.selectMode = false;
    this.selectedIds = new Set<number>();
    this.senderProfile = undefined;
    this.reactionList = undefined;
    this.editHistory = undefined;
    this.pendingMediaTs = undefined;
    this.groupCall = undefined;
    this.showDateJump = false;
    this.reportTextInput = '';
    this.highlightMsgId = 0;
    this.quoteJumpRange = null;
    this.pendingQuoteJump = null;
    if (this.highlightTimer >= 0) {
      clearTimeout(this.highlightTimer);
      this.highlightTimer = -1;
    }
    this.pinnedItems = [];
    this.pinnedIdx = 0;
    this.lastPinnedDialogId = -1;
    this.lastPinnedMsgId = -1;
    this.syncFloaterFlag();
  }

  /** R31-21-5: 会话操作条高度 (30vp, 话题条/收藏夹搜索栏下方)。
   *  InviteMembers/JoinRequest 不渲染 (renderMessageStack 守卫, 见 2830-2832 批注) → 不计偏移。
   *  统一口径: bannerOffset / TGScheduledBanner.y / TGPinnedBar.y 三处共用,
   *  防横幅位置与列表留白不一致 (R35-FIX-A9 核验发现: 定时条/置顶条曾无条件 +30,
   *  InviteMembers/JoinRequest + 定时/置顶并存时横幅覆盖列表首行) */
  private actionBarOffset(): number {
    if (this.actionBar !== undefined
      && this.actionBar.type !== 'chatActionBarInviteMembers'
      && this.actionBar.type !== 'chatActionBarJoinRequest') return 30;
    return 0;
  }

  /** 顶部横幅 (话题条 36 / 定时条 30 / 置顶条 30 / 密聊状态条 30) 总高 — 消息列表顶部留白, 防首条消息被横幅遮挡 */
  private bannerOffset(): number {
    let h = 0;
    if (this.topics.length > 0) h += 36;
    // 24e: 收藏夹搜索栏 (36vp, 子区条下方) 计入横幅下移
    if (this.isSavedChat) h += 36;
    // R31-21-5: 会话操作条 (30vp, 话题条/收藏夹搜索栏下方) 计入横幅下移
    h += this.actionBarOffset();
    if (this.hasScheduled) h += 30;
    if (this.pinnedItems.length > 0) h += 30;
    // F31 (R49): 密聊建立状态条 (30vp, 顶部; 密聊无话题/定时/操作条, 保守计入防并存覆盖)
    if (this.secretChatState === 'pending' || this.secretChatState === 'closed') h += 30;
    return h;
  }

  /** 打开媒体/文档查看器 (实际调用方: 文件消息『打开』onOpenDocument / 媒体时间戳定位
   *  openMediaAtTimestamp; 相册格已直连 MediaViewerSession.open — AlbumBubble 不再经本函数
   *  (见 AlbumBubble.ets:3-4); 照片/视频气泡 TGPhotoBubble/TGVideoBubble 同样直连
   *  Session (见各自头部注释); onOpenViewer 死参透传链已随第 3 波 A7 全清 —
   *  MessageRow→MessageRowContent→MediaBubble→MediaBubbleContent 中段无兼容声明残留)。
   *  v3 (契约 §2.2): 收集当前窗口同类媒体 (照片/视频/文档; GIF 映射为 Video 随视频 — 同类互翻,
   *  跨类型翻页不串台) 构造 ViewerItem[] 交 MediaViewerSession.open — 含未下载项
   *  (path='' + fileId>0, 契约强制未下载媒体也进导航列表), Cover 挂 MainWindow 根唯一实例。
   *  本面板不再持有 viewer* 路径状态; 打开条件 = session.isOpen, 禁止 path.length 挂载。
   *  签名保留 (实际调用方按需传 fileId) —
   *  fileId>0 且 path 空 = 未下载视频 (流式入口), 不传 fileId 行为不变。 */
  private openViewerAt(path: string, isVideo: boolean, isDocument: boolean = false, docName: string = '', docSize: number = 0, docMime: string = '', fileId: number = 0): void {
    const wantVideo: boolean = isVideo;
    const wantDocument: boolean = isDocument;
    const chatId: number = this.uiStore.selectedChatId;
    const msgs = History.getInstance().getMessages();
    const items: ViewerItem[] = [];
    let clickedMsg: TGMessage | undefined = undefined;
    for (const m of msgs) {
      if (!m.mediaFileRef || m.mediaFileRef.tdFileId <= 0) continue;
      const isV: boolean = m.mediaType === MessageType.Video;
      const isD: boolean = m.mediaType === MessageType.Document;
      const match: boolean = wantVideo ? isV : (wantDocument ? isD : m.mediaType === MessageType.Photo);
      if (!match) continue;
      const fid: number = m.mediaFileRef.tdFileId;
      const localPath: string = MediaStore.getInstance().getLocalPath(fid);
      // 点击项判定: fileId 反查优先 (未下载视频 path 空), 失败回退路径匹配 (文档『打开』/时间戳定位不传 fileId)
      const isClicked: boolean = (fileId > 0 && fid === fileId) ||
        (fileId <= 0 && path.length > 0 && localPath === path);
      if (isClicked) {
        clickedMsg = m;
      }
      // RB1-P2: 远端 GIFv (messageAnimation) 以 .mp4 存储 — stickerFormat='gif' 驱动查看器循环播
      const isGif: boolean = m.stickerFormat === 'gif';
      items.push({
        kind: isD ? 'document' : (isGif ? 'gif' : (isV ? 'video' : 'photo')),
        path: localPath,          // 未下载项 path='' + fileId>0 (契约 §2.2 合法, 禁止过滤)
        fileId: fid,
        messageId: m.id,
        chatId: chatId,
        width: m.mediaWidth,
        height: m.mediaHeight,
        caption: m.mediaCaption,
        mime: m.mediaMimeType,
        size: m.mediaSize,
        spoiler: m.mediaSpoiler === true,
        stickerFormat: m.stickerFormat,
        fileName: m.mediaFileName,   // R5 #14 (R6 ViewerItem.fileName): 文档/视频/音频原始名, 照片为 '' (Models.ets:483 默认)
      });
    }
    // 点击项不在同类集合 (缩略图路径/类型未归集): 以点击项单独成窗 (旧 prepend 语义), 保证"点哪开哪"
    if (clickedMsg === undefined && (path.length > 0 || fileId > 0)) {
      const clickedKind: 'photo' | 'video' | 'document' | 'gif' =
        isDocument ? 'document' : (isVideo ? 'video' : 'photo');
      items.unshift({
        kind: clickedKind,
        path: path,
        fileId: fileId,
        messageId: 0,
        chatId: chatId,
        width: 0,
        height: 0,
        caption: '',
        mime: docMime,
        size: docSize,
        spoiler: false,
        stickerFormat: '',
        fileName: docName,   // R5 #14 (R6 ViewerItem.fileName): 点击项未归集兜底, 原始名取调用方 docName
      });
    }
    let index: number = 0;
    if (clickedMsg !== undefined) {
      const clickedId: number = clickedMsg.id;
      const byMsgId: number = items.findIndex((it: ViewerItem): boolean => it.messageId === clickedId);
      if (byMsgId >= 0) {
        index = byMsgId;
      }
    }
    // 打开条件 = MediaViewerSession.isOpen (Cover 挂 MainWindow 根), 不再经本面板 path 状态;
    // items 空且点击项无效 (path='' 且 fileId=0) → Session 内部 toast「文件不可用」拒绝 (契约 §2.2)
    MediaViewerSession.getInstance().open({
      items: items,
      index: index,
      chatId: chatId,
      messageId: clickedMsg !== undefined ? clickedMsg.id : 0,
      source: 'history',
    });
  }

  /** 聊天背景渐变 (tdesktop: 浅蓝灰; 深色模式暗色)
   *  改用 $r 资源 (pc_chat_bg_*, base/dark 双轨)
   *  按 chatBgIndex 支持 3 种背景
   *  支持云端壁纸渐变色 (bgIndex=-1 时使用 wallpaperPrimaryColor/SecondaryColor)
   *  FIX-04: 会话表情主题优先 — 按当前会话 chatId 实时查 ChatThemeStore 映射表
   *  (未知/未设置 → null 回落既有默认渐变; themeTick 为依赖载体 (同 tick 先例),
   *  主题变更/切会话经 chatThemeTick 自增触发重渲染; 深色轨随 ThemeManager.isDark) */
  private chatBgGradient(tick: number, themeTick: number): LinearGradient {
    const themeG = ChatThemeStore.instance.gradientOf(History.getInstance().getDialogId(),
      ThemeManager.instance.isDark);
    if (themeG !== null) {
      return { angle: 135, colors: [[themeG.start, 0.0], [themeG.end, 1.0]] };
    }
    const idx: number = AppConfig.getInstance().chatBgIndex;
    // 云端壁纸
    if (idx < 0) {
      const cfg = AppConfig.getInstance();
      const p = cfg.wallpaperPrimaryColor;
      const s = cfg.wallpaperSecondaryColor;
      if (s > 0) {
        // 渐变
        const angle = cfg.wallpaperRotationAngle > 0 ? cfg.wallpaperRotationAngle : 135;
        return { angle: angle, colors: [[this.intToColorStr(p), 0.0], [this.intToColorStr(s), 1.0]] };
      }
      if (p > 0) {
        // 纯色
        return { angle: 0, colors: [[this.intToColorStr(p), 0.0], [this.intToColorStr(p), 1.0]] };
      }
      // 无色信息 → 默认
    }
    if (idx === 1) {
      return { angle: 135, colors: [[$r('app.color.pc_chat_bg_green_start'), 0.0], [$r('app.color.pc_chat_bg_green_end'), 1.0]] };
    }
    if (idx === 2) {
      return { angle: 135, colors: [[$r('app.color.pc_chat_bg_purple_start'), 0.0], [$r('app.color.pc_chat_bg_purple_end'), 1.0]] };
    }
    return { angle: 135, colors: [[$r('app.color.pc_chat_bg_start'), 0.0], [$r('app.color.pc_chat_bg_end'), 1.0]] };
  }

  /** int color → '#RRGGBB' string (云端壁纸颜色转换) */
  private intToColorStr(c: number): string {
    const r = (c >> 16) & 0xFF;
    const g = (c >> 8) & 0xFF;
    const b = c & 0xFF;
    return '#' + r.toString(16).padStart(2, '0') + g.toString(16).padStart(2, '0') + b.toString(16).padStart(2, '0');
  }

  /** 解析当前壁纸图片本地路径 (仅文件存在时; 空 → 纯渐变/纯色)。
   *  会话级自定义壁纸优先 (WallpaperPanel 按 chatWallpaperKey(chatId) 存储), 无则回落全局壁纸。
   *  ChatBgChanged / 切会话 / 启动时刷新; 存在性以磁盘为准 (cacheDir 可能被系统清理)。 */
  private refreshWallpaperImg(): void {
    const cid = History.getInstance().getDialogId();
    let p: string = '';
    if (cid > 0) {
      const v = AppConfig.getInstance().getPreference(chatWallpaperKey(cid), '');
      if (typeof v === 'string') {
        p = v;
      }
    }
    if (p.length === 0) {
      p = AppConfig.getInstance().wallpaperDocumentPath;
    }
    let ok: boolean = false;
    if (p.length > 0) {
      try {
        // fs.accessSync (官方语义): 同步检查路径存在且可访问 (返回 boolean; 不存在/无权限抛异常)。
        // 壁纸缓存位于沙箱 cacheDir, 可能被系统清理 → 存在性以磁盘为准
        ok = fs.accessSync(p);
      } catch (e) {
        // 路径非法/不可读 → 降级渐变
      }
    }
    this.wallpaperImgPath = ok ? p : '';
    this.wallpaperImgFailed = false;
  }

  /** 滚动时更新日期吸顶条 (可视首项日期) — F21 吸顶语义:
   *  可视首项为日期分隔 (kind='date') 时置空隐藏 — 真实分隔条已滚入列表顶部, 吸顶条让位,
   *  实现"下一日分隔推出上一日"的换日效果 (Telegram 移动端 sticky date 同款), 防同屏双日期;
   *  'unread' 分隔 date=0 不更新 (保持上一日期, 原语义)。 */
  private updateFloatingDate(first: number): void {
    if (first < 0 || first >= this.items.length) return;
    const it = this.items[first];
    if (it === undefined) return;
    if (it.kind === 'date') {
      // F21: 真实日期分隔可见于顶部 → 吸顶条隐藏让位 (时间戳一并清零, 防日期跳转浮层预选旧值)
      if (this.floatingDate !== '') {
        this.floatingDate = '';
        this.floatingDateTs = 0;
      }
      return;
    }
    const d: number = it.date;
    if (d > 0) {
      this.floatingDateTs = d;
      const dateStr = formatHistoryDate(d);
      if (this.floatingDate !== dateStr) {
        this.floatingDate = dateStr;
      }
    }
  }

  /** 跳转到指定日期 (日期选择器 → History.loadAroundByDate 域方法; 契约 §4: History 为历史
   *  真源, UI 禁直发 TDLib)。tdesktop 按日期跳转同语义: 落点 = 目标日块最旧一条消息,
   *  以其为锚重载窗口 (窗口锚定 / 定位高亮 / 缺段补拉均由 History 域方法承担, 见
   *  History.loadAroundByDate / jumpToMessage)。
   *  R5 #54 (D4 G1) 收口: 原直发 getChatMessageByDate + getChatHistory 分页扫描已删除,
   *  封装移入 History.loadAroundByDate (含服务端一次定位 + 分页扫描兜底)。
   *  定位失败 (目标日无消息) → toast「该日期没有消息」; 网络异常 → toast「跳转失败」。 */
  private async jumpToDay(ts: number): Promise<void> {
    const dlg = Dialogs.getInstance().getSelected();
    if (!dlg) return;
    const chatId: number = dlg.id;   // 会话快照: 在途切会话/重开由域方法内部竞态守卫中止
    // P0 打开链: 在途分页回程代次快照 (同旧 jumpToDay 竞态守卫, 防旧跳转结果误提示当前会话)
    const gen = UiStore.getInstance().generation;
    try {
      const ok: boolean = await History.getInstance().loadAroundByDate(chatId, ts);
      // 在途切会话/重开: 中止 (对齐旧守卫: dialogId 与代次双校验)
      if (History.getInstance().getDialogId() !== chatId || UiStore.getInstance().generation !== gen) return;
      if (!ok) {
        this.getUIContext().getPromptAction().showToast({ message: rs('history_no_msg_date', '该日期没有消息') });
      }
    } catch (e) {
      if (History.getInstance().getDialogId() !== chatId || UiStore.getInstance().generation !== gen) return;
      this.getUIContext().getPromptAction().showToast({ message: rs('jump_failed', '跳转失败') });
    }
  }

  /** 滚动兜底: LazyForEach 数据刚更新时目标行可能尚未挂载, 首次滚动会静默失效;
   *  校验滚动是否生效 (视图偏移变化), 未生效则延迟重试 (至多 retry 次, 每次 +150ms)。
   *  已停在目标位置等"偏移不变"的场景, 多余重试为无害 no-op。
   *  F83 (R48 B19-02): 入口与各级 setTimeout 回调首部均校验 disposed — 面板销毁后
   *  (快速切会话/手机布局切换) 链最多再跑一次即作废, 不对已销毁 List scroller 操作 */
  private scrollWithRetry(action: () => void, retry: number = 3): void {
    if (retry <= 0 || this.disposed) return;
    const before: number = this.scroller.currentOffset().yOffset;
    setTimeout(() => {
      if (this.disposed) return;
      action();
      if (retry <= 1) return;
      setTimeout(() => {
        if (this.disposed) return;
        const after: number = this.scroller.currentOffset().yOffset;
        if (after === before) {
          this.scrollWithRetry(action, retry - 1);
        }
      }, 100);
    }, 50);
  }

  private scrollBottom(): void {
    if (this.items.length === 0) return;
    this.scrollWithRetry(() => {
      this.scroller.scrollEdge(Edge.Bottom);
    });
  }

  /** R54 F22 (16.1 遗留销项): 用户主动回底加平滑动画 — 浮条未读胶囊兜底滚底 /「← 返回」回底部来源。
   *  复用 smoothScrollToIndex 同款两段式: scrollToIndex(idx, true) 为文档化平滑参数 (内置动画时长/
   *  曲线); 官方性能提示 (ts-container-scroll.md:914) — smooth 会加载并布局途经的全部行, 远距应先
   *  无动画跳近再动画到位 → 距可视首行 (lastFirstIndex) >50 行时先无动画跳到末行前 ~30 行再平滑。
   *  末行 scrollToIndex 由引擎 clamp 到最大滚动偏移 → 终态与 scrollEdge(Edge.Bottom) 一致。
   *  自动回底路径 (新消息到达/切会话强制滚底/自发送) 保持 scrollBottom 瞬间定位 — 与 tdesktop
   *  行为一致, 且避免长距离平滑回底加载途经全部行 (切会话首帧批量构建压力不叠加)。 */
  private smoothScrollBottom(): void {
    const last: number = this.items.length - 1;
    if (last < 0) return;
    const dist: number = last - this.lastFirstIndex;
    if (dist > 50) {
      this.scroller.scrollToIndex(Math.max(0, last - 30), false);
    }
    this.scroller.scrollToIndex(last, true);
  }

  /** 平滑滚动定位到指定行 (R52 16.1: scrollToIndex 平滑动画, 替换原全 false 瞬间定位)。
   *  smooth=true 为官方平滑参数 (内置动画时长/曲线); 官方性能提示 (ts-container-scroll.md:914):
   *  smooth=true 会加载并布局途经的全部行, 远距跳转应先无动画跳近目标再动画到位 —
   *  距可视首行 (lastFirstIndex) >50 行时两段式: 先无动画跳到目标前 ~30 行, 再 smooth 动画到位;
   *  近距离直接 smooth。跳转目标窗口均为锚点重载 (窗口建于目标消息附近), 实际距可视首行
   *  通常 <50, 极少触发两段式。外层 scrollWithRetry 偏移校验兼容: 动画进行中偏移必然变化,
   *  滚动失败 (零位移) 仍触发重试。 */
  private smoothScrollToIndex(idx: number): void {
    const dist: number = Math.abs(idx - this.lastFirstIndex);
    if (dist > 50) {
      this.scroller.scrollToIndex(Math.max(0, idx - 30), false);
    }
    this.scroller.scrollToIndex(idx, true);
  }

  /** 回底浮条点击: 跳第一条未读 (未读分隔条, PC_20 A6 点击语义)。
   *  未读分隔条不在已加载窗口 (未读数>50 或深翻历史) → 以已读边界 readInboxMaxId 为锚点
   *  重载窗口并补拉未读侧, 再定位分隔条 (G04 PC_18 项8/PC_20 项7 未读锚点加载); 无未读时滚底。 */
  private jumpToUnread(): void {
    this.pendingNew = 0;
    const uIdx = this.items.findIndex((it: HistoryRenderItem): boolean => it.kind === 'unread');
    if (uIdx >= 0) {
      // 定位到分隔条前一条 (与打开会话未读定位同款目标)
      this.scrollWithRetry(() => {
        this.smoothScrollToIndex(Math.max(0, uIdx - 1));
      });
      return;
    }
    // 无分隔条: 本会话有未读且存在已读边界 → 锚点加载; 否则滚底兜底 (未读=0/从未读过 → 底部即目标)
    const dlg = Dialogs.getInstance().getById(History.getInstance().getDialogId());
    if (dlg !== undefined && dlg.unreadCount > 0 && dlg.readInboxMaxId > 0) {
      this.loadUnreadAnchor(dlg.readInboxMaxId);
      return;
    }
    // R54 F22: 用户主动回底 → 平滑动画 (自动回底路径仍走 scrollBottom 瞬间定位)
    this.scrollWithRetry(() => {
      this.smoothScrollBottom();
    });
  }

  /** 未读锚点加载: 以已读边界 readInboxMaxId 为锚重载窗口。
   *  jumpToMessage 的 getChatHistory 从锚点向旧拉 (仅已读侧), 需再补一次 loadNewer 把
   *  id 更大的未读侧拉入窗口, 分隔条随之出现; 最后显式定位到分隔条前一条 — 覆盖
   *  pendingJumpId 已被消费/未读定位已标记等 onChangeCb 不再滚动的残留场景。 */
  private loadUnreadAnchor(anchorId: number): void {
    const dlgId: number = History.getInstance().getDialogId();
    History.getInstance().jumpToMessage(anchorId).then(() => {
      // 竞态保护: 锚点加载期间切了会话 → 丢弃 (防误滚新会话)
      if (History.getInstance().getDialogId() !== dlgId) return;
      History.getInstance().loadNewer().then(() => {
        if (History.getInstance().getDialogId() !== dlgId) return;
        const uIdx = this.items.findIndex((it: HistoryRenderItem): boolean => it.kind === 'unread');
        if (uIdx >= 0) {
          this.scrollWithRetry(() => {
            this.smoothScrollToIndex(Math.max(0, uIdx - 1));
          });
          return;
        }
        // 窗口内仍无分隔条 (未读侧全为出站消息等极端场景) → 回退定位到锚点消息本身
        const anchorIdx = this.items.findIndex((it: HistoryRenderItem): boolean => {
          if (it.kind === 'msg') {
            return it.msg !== undefined && it.msg.id === anchorId;
          }
          if (it.kind === 'album' && it.album !== undefined) {
            for (const am of (it.album as TGMessage[])) {
              if (am.id === anchorId) return true;
            }
          }
          return false;
        });
        if (anchorIdx >= 0) {
          this.scrollWithRetry(() => {
            this.smoothScrollToIndex(anchorIdx);
          });
        }
      });
    });
  }

  /** 滚动定位到指定消息 (搜索跳转/回复跳转), 相册组内消息同样支持 */
  private scrollToMsg(messageId: number): void {
    const idx = this.items.findIndex((it: HistoryRenderItem): boolean => {
      if (it.kind === 'msg') {
        return it.msg !== undefined && it.msg.id === messageId;
      }
      if (it.kind === 'album' && it.album !== undefined) {
        for (const am of (it.album as TGMessage[])) {
          if (am.id === messageId) return true;
        }
      }
      return false;
    });
    if (idx >= 0) {
      this.scrollWithRetry(() => {
        this.smoothScrollToIndex(idx);
      });
    }
  }

  /** 跳转入口 push 来源锚 (PC_19 回复跳转返回栈): 记录当前会话 + 首个可见消息 id (停在底部记 0)。
   *  必须在触发跳转前同步调用 (此时 items/nearBottom 仍为来源状态); 栈深上限 5, 超出丢弃最旧。 */
  private pushReplyReturnAnchor(): void {
    const dialogId = History.getInstance().getDialogId();
    if (dialogId === 0) return;
    const msgId: number = this.nearBottom ? 0 : this.firstVisibleMessageId(this.items, this.lastFirstIndex);
    const next: ReplyReturnAnchor[] = this.replyReturnStack.concat([{ dialogId: dialogId, msgId: msgId }]);
    if (next.length > MAX_REPLY_RETURN_DEPTH) {
      next.splice(0, next.length - MAX_REPLY_RETURN_DEPTH);
    }
    this.replyReturnStack = next;
  }

  /** 「← 返回」→ 弹出栈顶锚并回到跳转来源 (浮条三态①)。
   *  同会话: 定位到来源消息 (不在窗口时 jumpToMessage 自动以锚点重载) / 停在底部则滚底;
   *  跨会话 (转发来源跳转): 先 select+open 目标会话再定位 (同 onForwardJump 跨会话链路);
   *  来源消息已删除等失败由 jumpToMessage 内部 toast, 锚已弹出不重试。 */
  private returnToSource(): void {
    const n: number = this.replyReturnStack.length;
    if (n === 0) return;
    const top: ReplyReturnAnchor | undefined = this.replyReturnStack[n - 1];
    if (top === undefined) return;
    this.replyReturnStack = this.replyReturnStack.slice(0, n - 1);
    if (top.dialogId === History.getInstance().getDialogId()) {
      if (top.msgId > 0) {
        History.getInstance().jumpToMessage(top.msgId);
      } else {
        // R54 F22: 回到底部来源 → 平滑动画 (锚点在底部, 用户主动回底)
        this.scrollWithRetry(() => {
          this.smoothScrollBottom();
        });
      }
      return;
    }
    Dialogs.getInstance().select(top.dialogId);
    // P0 打开链 (契约 §4.2): 回来源会话收敛到唯一入口 UiStore.openChat — 带 msgId → 面板
    // @Monitor 重开目标会话后 consumePendingJump 定位来源消息 (同 onForwardJump 跨会话链路;
    // msgId=0 仅开会话回底部, openChat 内部按 0 处理为不跳转)
    UiStore.getInstance().openChat(top.dialogId, top.msgId, 'history:return');
  }

  /** P0-1: 保存当前会话滚动位置 (首个可见消息 id; 停在底部记 0=滚底)。
   *  切会话前置调用 (此时 items 仍为旧会话列表)。 */
  private captureScrollPosition(): void {
    const dialogId = this.lastDialogId;
    if (dialogId === 0 || this.items.length === 0) return;
    if (this.nearBottom) {
      this.scrollPositions.set(dialogId, 0);
      return;
    }
    const id = this.firstVisibleMessageId(this.items, this.lastFirstIndex);
    this.scrollPositions.set(dialogId, id > 0 ? id : 0);
  }

  /** P0-1: 自 index 起 (含前后) 找首个真实消息 id (date/unread 分隔项跳过; 相册取组内首条) */
  private firstVisibleMessageId(items: HistoryRenderItem[], index: number): number {
    if (index < 0) index = 0;
    if (index >= items.length) return 0;
    const idOf = (i: number): number => {
      const it = items[i];
      if (it === undefined) return 0;
      if (it.kind === 'msg') {
        return it.msg !== undefined ? it.msg.id : 0;
      }
      if (it.kind === 'album' && it.album !== undefined && it.album.length > 0) {
        return it.album[0].id;
      }
      return 0;
    };
    for (let i = index; i < items.length; i++) {
      const id = idOf(i);
      if (id > 0) return id;
    }
    for (let i = index - 1; i >= 0; i--) {
      const id = idOf(i);
      if (id > 0) return id;
    }
    return 0;
  }

  /** 是否需打开会话时定位未读 (新会话首载 + 存在未读分隔条) */
  private shouldPositionToUnread(dialogId: number): boolean {
    // chat_id 可为负 (群组/频道), 判空用 === 0
    if (dialogId === 0 || dialogId === this.unreadPositionedDialogId) return false;
    if (this.loadOlderAnchorId > 0 || this.items.length === 0) return false;
    return this.items.some((it: HistoryRenderItem): boolean => it.kind === 'unread');
  }

  /** 消息长按 → 弹出菜单 */
  private openMenu(msg: TGMessage): void {
    this.menuMsg = msg;
    this.showMenu = true;
    this.syncFloaterFlag();
  }

  /** 打开发送者资料 (群聊点击名字) */
  private async openSenderProfile(userId: number): Promise<void> {
    if (userId <= 0) return;
    const dlgId = History.getInstance().getDialogId();
    // P0 打开链: 在途回程代次快照 (查询期间又 openChat → 丢弃, 防弹出旧会话发送者资料)
    const gen = UiStore.getInstance().generation;
    try {
      const u = await ChatFacade.get().getUser(userId);
      // 竞态保护: 查询期间切了会话则丢弃 (防弹出上一会话发送者资料)
      if (History.getInstance().getDialogId() !== dlgId || UiStore.getInstance().generation !== gen) return;
      this.senderProfile = tdUserToTGUser(u);
      this.syncFloaterFlag();
    } catch (e) {
      // 获取用户失败静默
    }
  }

  /** 通话记录气泡点击 → 回拨语音通话 (peerId: 私聊取 __tdUser.id, 群组回退 chatId;
   *  会话/peerId 不可得时 toast; 发起失败 toast 由 MainWindow 消费侧统一处理。
   *  R27 L11d 注释兑现 (R28 FIX-J3): 视频回拨经 startCallBack(msg, true) 复用同一
   *  CallScreen 视频链路 — 入口为通话气泡右键菜单「视频通话」(TGCallBubble.CallMenu)。
   *  R29 FIX-B1: 回拨呼出经 CallBackOpen 事件上抛 MainWindow 统一挂载 CallScreen 覆盖层
   *  (与顶栏 startHeaderCall 同链路, 含 callIsVideo 对齐与「正在呼叫…」等待接听态) */
  private handleCallClick(msg: TGMessage): void {
    this.startCallBack(msg, false);
  }

  /** 通话气泡右键菜单「视频通话」→ 视频回拨 (R28 FIX-J3; 与语音回拨同一链路, isVideo=true) */
  private handleCallVideoClick(msg: TGMessage): void {
    this.startCallBack(msg, true);
  }

  /** 回拨公共路由 (isVideo: false=语音回拨 (气泡左键/菜单), true=视频回拨 (气泡右键菜单);
   *  R29 FIX-B1: peerId 解析后经 TGEvent.CallBackOpen 上抛 MainWindow — 覆盖层挂载与
   *  startCall 发起统一在 MainWindow.openCallOverlay (失败收起覆盖层 + toast 兜底),
   *  本层不再直呼 CallController)。
   *  R2 符号分流 (chatId 红线: 只拒 0, 群/频道为负): peerId 正 = 私聊 → 上抛回拨;
   *  peerId 负 = 群/频道 → 1:1 呼出链 (CallController.startCall) 仅支持正 peerId, 群呼
   *  从通话记录/头部语音聊天入口加入 (OpenGroupCall 链), 此处 toast 引导、不上抛;
   *  peerId===0 = 会话/peerId 不可得 → toast 兜底。 */
  private startCallBack(msg: TGMessage, isVideo: boolean): void {
    const dlg = Dialogs.getInstance().getById(msg.dialogId);
    if (dlg === undefined) {
      this.getUIContext().getPromptAction().showToast({ message: rs('history_chat_info_failed', '无法获取会话信息') });
      return;
    }
    const peerId: number = (dlg.__tdUser !== undefined && dlg.__tdUser !== null) ? dlg.__tdUser.id : dlg.id;
    if (peerId === 0) {
      this.getUIContext().getPromptAction().showToast({ message: rs('history_call_back_failed', '无法发起回拨') });
      return;
    }
    if (peerId < 0) {
      this.getUIContext().getPromptAction().showToast({ message: rs('history_group_call_hint', '群呼请从通话记录加入') });
      return;
    }
    const callBackPayload: Record<string, Object> = {
      'peerId': peerId,
      'peerName': dlg.title,
      'isVideo': isVideo,
    };
    NotificationCenter.getInstance().post(TGEvent.CallBackOpen, callBackPayload);
  }

  /** 群通话服务消息点击 → 打开群通话面板 (FIX-37c)。
   *  chatId 取消息会话; title/isLiveStream 取会话快照 (频道=直播);
   *  groupCallId 优先取 mapper 解析 (messageVideoChatStarted/Scheduled), 无则回退
   *  GroupCallController 的 chat.video_chat 缓存 (messageGroupCall 无 group_call_id,
   *  updateChatVideoChat 已维护会话级通话状态) */
  private handleGroupCallClick(msg: TGMessage): void {
    const dlg = Dialogs.getInstance().getById(msg.dialogId);
    let gcId: number = msg.groupCallId ?? 0;
    if (gcId <= 0) {
      const vc = GroupCallController.getInstance().getChatVideoChat(msg.dialogId);
      if (vc !== undefined) {
        gcId = (vc['group_call_id'] as number) ?? 0;
      }
    }
    this.groupCall = {
      chatId: msg.dialogId,
      groupCallId: gcId,
      title: dlg !== undefined ? dlg.title : '',
      isLiveStream: dlg !== undefined && dlg.isChannel,
      scheduledDate: msg.groupCallScheduledDate ?? 0,
      start: false,
    };
    // 群通话 Sheet 开合由 @Monitor('groupCall') 自动同步 (见 onGroupCallSheetSync)
    this.syncFloaterFlag();
  }

  /** 懒加载解析群成员角色 (仅群聊入站消息; 由 MessageRow 可见行触发)。
   *  性能约束: 缓存命中 (含 '' 普通成员) / 请求中 → 直接跳过, 每用户每会话最多一次 getChatMember。
   *  F20: 命中且 5min TTL 未过期 → 直接返回 (角色变动频率低); 过期条目保留旧值渲染,
   *  重查成功后覆盖 (防角色徽标跳变); 失败条目同样带时间戳, TTL 过后可重试。
   *  R24: 并发上限 6 (首屏几十个发送者同时触发时, 原实现直发 N 个 getChatMember,
   *  叠加其他请求构成 TDLib pending 上百拥塞 → 首屏 getChatHistory 空结果);
   *  超限跳过的行在滚动/重新可见时再次触发补齐 (TTL 语义保证不会永久缺失) */
  private static readonly SENDER_ROLE_MAX_IN_FLIGHT: number = 6;
  private senderRoleInFlight: number = 0;

  private ensureSenderRole(userId: number): void {
    if (userId <= 0) return;
    const dlgId = History.getInstance().getDialogId();
    if (dlgId === 0) return;
    // P0 打开链: 在途回程代次快照 (打开期间又 openChat → 丢弃角色结果, 防串写新会话缓存)
    const gen = UiStore.getInstance().generation;
    // 会话级负缓存: 无管理员权限的群 getChatMember 必失败, 整个会话跳过
    // (原实现每用户失败一次, 每次打开群刷 18+ 个 CHAT_ADMIN_REQUIRED 请求)
    if (this.senderRoleDenied === dlgId) return;
    const dlg = Dialogs.getInstance().getById(dlgId);
    if (dlg === undefined || !dlg.isGroup) return;
    // F20: TTL 命中 → 直接返回 (不触发 RPC); 过期视为未命中, 下方重查 (期间渲染仍用旧值)
    const cached = this.senderRoleCache.get(userId);
    if (cached !== undefined && Date.now() - cached.ts < SENDER_ROLE_TTL_MS) return;
    if (this.senderRolePending.has(userId)) return;
    // R24: 并发限流 — 超上限跳过本轮, 行重新可见时再触发
    if (this.senderRoleInFlight >= HistoryPanel.SENDER_ROLE_MAX_IN_FLIGHT) return;
    this.senderRolePending.add(userId);
    this.senderRoleInFlight++;
    TDLibService.getInstance().getChatMember(dlgId, userId).then((member: Record<string, Object>) => {
      // 切会话/重开后丢弃过期结果, 防串写新会话缓存
      if (History.getInstance().getDialogId() !== dlgId || UiStore.getInstance().generation !== gen) return;
      const entry: SenderRoleEntry = { role: this.memberRoleOf(member), ts: Date.now() };
      const next = new Map<number, SenderRoleEntry>(this.senderRoleCache);
      next.set(userId, entry);
      this.senderRoleCache = next;
    }).catch((e: Object) => {
      // 失败静默: 写空串缓存防滚动重触发刷请求; 仅权限类错误 (403 / CHAT_ADMIN_REQUIRED)
      // 标记整个会话跳过 — 网络等其他失败不得写入会话级负缓存 (否则永久放弃角色徽标)
      if (History.getInstance().getDialogId() !== dlgId || UiStore.getInstance().generation !== gen) return;
      const err = e as Record<string, Object> | undefined;
      const errMsg = err !== undefined ? String(err['message'] ?? '') : '';
      const errCode = err !== undefined ? Number(err['code'] ?? 0) : 0;
      const isPermission: boolean = errCode === 403 ||
        errMsg.indexOf('CHAT_ADMIN_REQUIRED') >= 0 || errMsg.indexOf('Chat admin required') >= 0;
      if (isPermission) {
        this.senderRoleDenied = dlgId;
      }
      const failEntry: SenderRoleEntry = { role: '', ts: Date.now() };
      const next = new Map<number, SenderRoleEntry>(this.senderRoleCache);
      next.set(userId, failEntry);
      this.senderRoleCache = next;
    }).finally(() => {
      this.senderRolePending.delete(userId);
      this.senderRoleInFlight--;
    });
  }

  /** chatMember.status → 角色标识 ('owner'|'admin'|rank文本|''), 未知状态返回空 */
  private memberRoleOf(member: Record<string, Object>): string {
    const status = member['status'] as Record<string, Object> | undefined;
    if (status === undefined) return '';
    const t = String(status['@type'] ?? '');
    if (t === 'chatMemberStatusCreator') return 'owner';
    if (t === 'chatMemberStatusAdministrator') {
      const rank = String(status['custom_title'] ?? '').trim();
      return rank.length > 0 ? rank : 'admin';
    }
    return '';
  }

  /** 实体动作路由 (mention/hashtag/bot_command/media_timestamp; msg: 实体所在消息, 路由定位用) */
  private handleEntityAction(kind: string, value: string, msg: TGMessage | undefined = undefined): void {
    if (kind === 'mention') {
      if (/^\d+$/.test(value)) {
        // text_mention 带 userId → 资料弹窗
        this.openSenderProfile(parseInt(value));
      } else {
        // @username → 搜索公开聊天并打开
        const name = value.startsWith('@') ? value.substring(1) : value;
        if (name.length === 0) return;
        TDLibService.getInstance().searchPublicChat(name).then((chat: Record<string, Object>) => {
          const chatId = (chat['id'] as number) ?? 0;
          if (chatId !== 0) {
            Dialogs.getInstance().select(chatId);
            // P0 打开链 (契约 §4.2): 打开会话走唯一入口 UiStore.openChat — generation 自增 →
            // 面板 @Monitor('uiStore.generation') 重开; Dialogs.select 保留 (MainWindow 未迁移
            // 前左栏高亮仍读 Dialogs 选中态, 迁移后可移除)
            UiStore.getInstance().openChat(chatId, undefined, 'history:mention');
          } else {
            this.getUIContext().getPromptAction().showToast({ message: rs('user_not_found', '未找到该用户') });
          }
        }).catch(() => {
          this.getUIContext().getPromptAction().showToast({ message: rs('user_not_found', '未找到该用户') });
        });
      }
    } else if (kind === 'hashtag') {
      // tdesktop SearchByHashtag (click_handler_types.cpp:97-127): 非用户私聊 (群组/频道) 会话内搜索优先
      // (searchChatMessages 限定当前 chat), 用户私聊才走全局搜索 (Dialogs::Key()); 对齐 audit PC_02 项17
      const dlg = Dialogs.getInstance().getSelected();
      if (dlg !== undefined && dlg.id !== 0 && (dlg.isGroup || dlg.isChannel)) {
        this.searchHashtagInChat(dlg.id, value);
      } else {
        // 全局搜索预填 (MainWindow 订阅 → SearchOverlay)
        NotificationCenter.getInstance().post(TGEvent.OpenGlobalSearch, value);
      }
    } else if (kind === 'bot_command') {
      // M16: bot_command 点击直发 (tdesktop/安卓行为: 点击命令立即发送, 不再预填输入框)
      const dlgId = History.getInstance().getDialogId();
      if (dlgId === 0) return;
      TDLibService.getInstance().sendMessage(dlgId, value).catch(() => {
        this.getUIContext().getPromptAction().showToast({ message: rs('send_failed', '发送失败') });
      });
    } else if (kind === 'media_timestamp') {
      // M15: 视频时间戳实体 → 打开目标媒体并定位到秒点 (秒值由 TGTextSegments 解析时间戳文本)
      const secs = parseInt(value);
      this.handleMediaTimestamp(msg, Number.isFinite(secs) ? secs : 0);
    }
  }

  /** M15: media_timestamp 实体点击路由。TDLib 仅在消息自身或回复目标有媒体时下发该实体
   *  (MessagesManager get_message_max_media_timestamp): 本消息为视频 (含 GIFv) 直接开;
   *  否则路由到回复目标消息 (跳转 + 打开其视频)。目标不可得 toast 提示。 */
  private handleMediaTimestamp(msg: TGMessage | undefined, seconds: number): void {
    const pa = this.getUIContext().getPromptAction();
    if (msg === undefined || seconds <= 0) {
      pa.showToast({ message: rs('media_ts_failed', '无法定位该媒体时间戳') });
      return;
    }
    if (msg.mediaType === MessageType.Video && msg.mediaFileRef !== undefined) {
      this.openMediaAtTimestamp(msg, seconds);
      return;
    }
    if (msg.replyToMsgId > 0) {
      const dlgId = History.getInstance().getDialogId();
      // 期望落点会话: 跨会话回复 (02-2/12-1) 以 replyToChatId 为准, 否则当前会话;
      // 判据 ≠ 0 而非 > 0 — replyToChatId 为群/频道 dialog-id 负编码 (HistoryReply.ets:91-99
      // 同约定), >0 会把负 id 频道源的跨会话引用误判为同会话 → 跳转守卫静默丢弃
      const targetChatId = msg.replyToChatId !== 0 ? msg.replyToChatId : dlgId;
      // P0 打开链: 在途回程代次快照 (跳转期间又 openChat → 丢弃, 防旧代次目标串台)
      const gen = UiStore.getInstance().generation;
      // 跨会话回复 (目标会话 ≠ 当前): 收敛唯一入口 UiStore.openChat (契约 §4.2, 同
      // onForwardJump 模式) — generation 自增 → 面板 @Monitor 重开目标会话, 首屏完成后
      // consumePendingJump 经 jumpMessageId 定位回复消息, 并消费 pendingMediaTs 打开目标
      // 视频定位秒点 (替代原 jumpToMessage 内部 select+open 直改当前会话)
      if (targetChatId !== dlgId) {
        const mediaTs: MediaTimestampTarget = { msgId: msg.replyToMsgId, seconds: seconds };
        this.pendingMediaTs = mediaTs;
        UiStore.getInstance().openChat(targetChatId, msg.replyToMsgId, 'history:media_ts');
        return;
      }
      History.getInstance().jumpToMessage(msg.replyToMsgId).then(() => {
        // 跳转期间切到目标会话之外则丢弃 (同 searchHashtagInChat 竞态守卫)
        if (History.getInstance().getDialogId() !== targetChatId || UiStore.getInstance().generation !== gen) return;
        const reply = History.getInstance().getMessages()
          .find((m: TGMessage): boolean => m.id === msg.replyToMsgId);
        if (reply !== undefined && reply.mediaType === MessageType.Video && reply.mediaFileRef !== undefined) {
          this.openMediaAtTimestamp(reply, seconds);
          return;
        }
        pa.showToast({ message: rs('media_ts_failed', '无法定位该媒体时间戳') });
      }).catch(() => {
        pa.showToast({ message: rs('media_ts_failed', '无法定位该媒体时间戳') });
      });
      return;
    }
    pa.showToast({ message: rs('media_ts_failed', '无法定位该媒体时间戳') });
  }

  /** M15: 打开视频查看器并定位到秒点。MediaViewer 无初始位置入参且自动播放,
   *  播放器就绪 (Playing 且路径一致) 后轮询 seek; 5s 超时放弃 (播放失败/路径不符)。 */
  private openMediaAtTimestamp(m: TGMessage, seconds: number): void {
    const pa = this.getUIContext().getPromptAction();
    const ref = m.mediaFileRef;
    if (ref === undefined) {
      pa.showToast({ message: rs('media_ts_failed', '无法定位该媒体时间戳') });
      return;
    }
    const path = MediaStore.getInstance().getLocalPath(ref.tdFileId);
    if (path.length === 0) {
      pa.showToast({ message: rs('history_media_not_downloaded', '媒体尚未下载') });
      return;
    }
    this.openViewerAt(path, true);
    const mp = MediaPlayer.getInstance();
    // R52 (49-perf-memory): 轮询句柄字段化 + 销毁守卫 (同 unreadScrollTimer F83 模式) —
    // 面板销毁后 (切会话/关面板) 不再空转至 5s 自然超时; 先清旧句柄防重复打开残留
    if (this.mediaSeekTimer >= 0) {
      clearInterval(this.mediaSeekTimer);
      this.mediaSeekTimer = -1;
    }
    let attempts = 0;
    this.mediaSeekTimer = setInterval(() => {
      if (this.disposed) {
        clearInterval(this.mediaSeekTimer);
        this.mediaSeekTimer = -1;
        return;
      }
      attempts++;
      if (mp.getState() === PlayerState.Playing && mp.getCurrentPath() === path) {
        clearInterval(this.mediaSeekTimer);
        this.mediaSeekTimer = -1;
        mp.seek(seconds * 1000);
      } else if (attempts >= 50) {
        clearInterval(this.mediaSeekTimer);   // 5s 超时: 播放未接管 (失败/未自动播), 放弃定位
        this.mediaSeekTimer = -1;
      }
    }, 100) as number;
  }

  /** 会话内 hashtag 搜索 (tdesktop SearchByHashtag 群组/频道分支): searchChatMessages 限当前会话
   *  取最新命中跳转 (jumpToMessage 按消息锚重载窗口), 无命中 toast。
   *  搜索在途切会话 → 丢弃结果, 防跳到别的会话消息 (同 jumpToDay 竞态守卫)。
   *  注: 实体值已含 '#' (TDLib textEntityTypeHashtag 实体含 # 头, 见 TGTextSegments 段 value), 直接作 query。 */
  private async searchHashtagInChat(chatId: number, tag: string): Promise<void> {
    // P0 打开链: 在途回程代次快照 (搜索期间又 openChat → 丢弃结果, 防跳到别的会话消息)
    const gen = UiStore.getInstance().generation;
    try {
      const res = await TDLibService.getInstance().searchChatMessages(chatId, tag, 50);
      if (History.getInstance().getDialogId() !== chatId || UiStore.getInstance().generation !== gen) return;
      const msgs = res['messages'] as Record<string, Object>[] | undefined;
      if (msgs !== undefined && msgs.length > 0) {
        const msgId = Number(msgs[0]['id'] ?? 0);
        if (msgId > 0) {
          History.getInstance().jumpToMessage(msgId);
          return;
        }
      }
      this.getUIContext().getPromptAction().showToast({ message: rs('history_topic_no_msgs', '会话内没有该话题的消息') });
    } catch (e) {
      if (History.getInstance().getDialogId() !== chatId || UiStore.getInstance().generation !== gen) return;
      this.getUIContext().getPromptAction().showToast({ message: rs('history_topic_search_failed', '话题搜索失败') });
    }
  }

  /** 12-3: 选择菜单「引用所选」— 按选区截取原文片段作 quote 进入回复态
   *  (发送者名异步解析, 与菜单 'quote' 动作同链路; 选区为原文连续子串,
   *  发送时 findQuotePosition 定位恒成功) */
  private quoteSelection(msg: TGMessage, start: number, end: number): void {
    if (start < 0 || end <= start || end > msg.text.length) return;
    // R34: 选区片段超长截断 (原文前缀, findQuotePosition 子串匹配恒成功)
    const qtext: string = truncateQuoteText(msg.text.substring(start, end));
    History.getInstance().getUserName(msg.fromId, (name: string) => {
      History.getInstance().startReply(msg.id, msg.text, name, true, qtext);
    });
  }

  /** 多选模式: 切换选中 */
  private toggleSelect(msgId: number): void {    if (this.selectedIds.has(msgId)) {
      this.selectedIds.delete(msgId);
    } else {
      // H-15/PC_16: 选择上限 100 条 (tdesktop 批量操作上限) — 超限拒绝新增并提示
      if (this.selectedIds.size >= MAX_SELECTED_ITEMS) {
        this.getUIContext().getPromptAction().showToast({ message: rs('history_select_max_100', '最多选择 100 条') });
        return;
      }
      this.selectedIds.add(msgId);
    }
    // 触发刷新
    const arr: number[] = Array.from(this.selectedIds) as number[];
    this.selectedIds = new Set<number>(arr);
    // 如果取消选了所有, 退出多选模式
    if (arr.length === 0) {
      this.selectMode = false;
      this.syncFloaterFlag();
    }
  }

  /** 退出多选模式 */
  private exitSelectMode(): void {
    this.selectMode = false;
    this.selectedIds = new Set<number>();
    this.syncFloaterFlag();
  }

  /** 全部可选中消息 id (消息行 + 相册组全部消息 id) — 全选/全选态共用。
   *  G04 bug3: 排除服务消息 (serviceAction 非空 或 mediaType=Service, 判定同 MessageRow 服务消息
   *  渲染门 MessageRow.ets:471) — 服务消息行无勾选框不可点选, 计入可选总数会导致 isAllSelected
   *  永假 (全选按钮永不切「取消全选」) 且全选后 selectedIds 含不可见行 (多选条计数虚高/批量误删)。
   *  F-08 RE1-P2: id>0 门为有意排除 — 负 id 是发送中乐观占位消息 (History 乐观插入生成, 占位
   *  id=-random, History.ets:1488/1492), 发送成功 TDLib 回执后整条替换为真实正 id 消息
   *  (History.ets:39/831); 占位属瞬态本地渲染, 全选/批量操作不可依赖其临时 id (TDLib 亦不接受
   *  负本地 id 作引用, History.ets:509)。渲染侧语义确认: MessageRow 勾选框门仅 selectMode
   *  (MessageRow.ets:525), 无 id>0 门 → 占位消息在 selectMode 下可手动点选入 selectedIds
   *  (onSelectToggle 传负 id, MessageRow.ets:682), 与全选排除并存为已知差异: 此时 isAllSelected
   *  永假 (全选按钮不亮「取消全选」), 点「全选」以 ids 覆盖 selectedIds 清出负 id — 瞬态消息
   *  语义, 保守不改渲染侧 (仅注释确认, 全选计数只含已确认消息)。 */
  private allSelectableIds(): Set<number> {
    const ids: Set<number> = new Set<number>();
    for (const item of this.items) {
      if (item.kind === 'album' && item.album !== undefined) {
        // 相册组: 组内每张图片/视频独立可选中 (原只统计 item.msg 导致相册消息无法全选)
        for (const am of item.album) {
          if (am.id > 0 && am.serviceAction.length === 0 && am.mediaType !== MessageType.Service) {
            ids.add(am.id);
          }
        }
        continue;
      }
      const m = item.msg as TGMessage | undefined;
      if (m !== undefined && m.id > 0 && m.serviceAction.length === 0 && m.mediaType !== MessageType.Service) {
        ids.add(m.id);
      }
    }
    return ids;
  }

  /** 多选模式: 是否已全选 (驱动 TGSelectBar「取消全选」文案) */
  private isAllSelected(): boolean {
    const ids = this.allSelectableIds();
    return ids.size > 0 && ids.size === this.selectedIds.size;
  }

  /** 全选/取消全选 (多选模式) */
  private toggleSelectAll(): void {
    const ids = this.allSelectableIds();
    if (ids.size > 0 && ids.size === this.selectedIds.size) {
      // 已全选 → 清空
      this.selectedIds = new Set<number>();
    } else {
      // H-15/PC_16: 全选上限 100 条 (tdesktop 语义) — 可选项超出时只取前 100 并提示
      if (ids.size > MAX_SELECTED_ITEMS) {
        const limited: number[] = Array.from(ids) as number[];
        limited.length = MAX_SELECTED_ITEMS;
        this.selectedIds = new Set<number>(limited);
        this.getUIContext().getPromptAction().showToast({ message: rs('history_select_max_100', '最多选择 100 条') });
        return;
      }
      this.selectedIds = ids;
    }
  }

  /** 多选态复制所选消息文本 (C-13/M-01: 收集 selectedIds 对应文本, 跳过服务消息/空文本;
   *  每条加 `[HH:MM] 发送者` 头部 — 时间取消息日期 (formatClock), 发送者名从 History 已解析
   *  数据取 (getUserName: 缓存命中同步回调, 未命中异步解析), 无发送者名则省略名字段;
   *  剪贴板写入与提示由 HistoryActions.copy 分支负责, 本处仅收集并返回) */
  private copySelectedText(): Promise<string> {
    const items = History.getInstance().getMessages();
    const jobs: Promise<string>[] = [];
    for (const id of this.selectedIds) {
      const m = items.find((x: TGMessage): boolean => x.id === id);
      if (m === undefined || m.serviceAction.length > 0 || m.text.length === 0) continue;
      jobs.push(new Promise<string>((resolve: (v: string) => void) => {
        const clock: string = formatClock(m.date);
        const header: string = clock.length > 0 ? '[' + clock + ']' : '';
        const finish = (name: string): void => {
          if (header.length === 0) {
            resolve(m.text);
          } else if (name.length > 0) {
            resolve(header + ' ' + name + '\n' + m.text);
          } else {
            resolve(header + '\n' + m.text);
          }
        };
        if (m.fromId === 0) {
          finish('');
        } else {
          History.getInstance().getUserName(m.fromId, finish);
        }
      }));
    }
    return Promise.all(jobs).then((lines: string[]): string => {
      return lines.join('\n');
    });
  }

  /** 多选态更多操作菜单 (RB6: 打开 MessageMenu 多选变体 — 复制所选/清除选择等批量项;
   *  以第一个选中消息为菜单上下文占位) */
  private openSelectMenu(): void {
    const items = History.getInstance().getMessages();
    for (const id of this.selectedIds) {
      const m = items.find((x: TGMessage): boolean => x.id === id);
      if (m !== undefined) {
        this.menuMsg = m;
        this.showMenu = true;
        this.syncFloaterFlag();
        return;
      }
    }
    this.getUIContext().getPromptAction().showToast({ message: rs('select_messages_first', '请先选择消息') });
  }

  private async batchDelete(): Promise<void> {
    const ids: number[] = Array.from(this.selectedIds) as number[];
    if (ids.length === 0) return;
    this.getUIContext().getPromptAction().showDialog({
      title: this.rsPluralText('delete_messages_title', ids.length, '删除 ' + ids.length + ' 条消息'),
      message: rs('history_delete_confirm_detail', '「撤回」将对所有会话成员可见;「仅本端」只影响本地显示'),
      buttons: [
        { text: rs('cancel', '取消'), color: $r('app.color.pc_text_secondary') },
        { text: rs('delete_local_btn', '仅本端'), color: $r('app.color.pc_text') },
        { text: rs('revoke_btn', '撤回'), color: $r('app.color.pc_red') },
      ],
    }).then(async (res: promptAction.ShowDialogSuccessResponse) => {
      if (res.index === 1) {
        try {
          await History.getInstance().deleteMessages(ids, false);
        } catch (e) {
          this.getUIContext().getPromptAction().showToast({ message: rs('delete_failed', '删除失败') });
        }
      } else if (res.index === 2) {
        try {
          await History.getInstance().deleteMessages(ids, true);
        } catch (e) {
          this.getUIContext().getPromptAction().showToast({ message: rs('history_revoke_partial_failed', '撤回失败, 部分消息可能已超时或无权限') });
        }
      }
      this.exitSelectMode();
    });
  }

  /** 多选模式批量转发 */
  private batchForward(): void {
    // 复用单条转发的 ForwardPanel
    this.overlayPage = 'forward';
    this.forwardSheetOpen = true;
    this.syncFloaterFlag();
  }

  /** 转发面板 Sheet 形态 (契约 §2.1.A): 手机 LARGE 全屏 (P2 评估: ForwardPanel 卡片
   *  height 560/上限 85%, 固定内容区 (顶栏+转发选项+评论+发送选项+确认钮) 最坏 ~450vp,
   *  超 MEDIUM (~50% 屏高) 裁底 → 改 LARGE 全量容纳, 同 Android 转发选择器全屏惯例);
   *  平板/2in1 SheetType.CENTER 固定宽 400vp (契约 360-420vp; 同模块 TGPollComposer/
   *  TGSendAsButton 惯例, deviceInfo 设备类型判定非窗口宽度魔数)。onDisappear 复位
   *  overlayPage + 上报浮层状态 (契约 §3 #10); forwardSheetOpen 由 $$ 双向绑定系统收起时自动复位 */
  private forwardSheetOptions(): SheetOptions {
    const t: string = deviceInfo.deviceType;
    if (t === 'tablet' || t === '2in1') {
      return {
        preferType: SheetType.CENTER,
        width: 400,
        showClose: true,
        dragBar: true,
        onDisappear: () => {
          this.overlayPage = '';
          this.syncFloaterFlag();
        }
      };
    }
    return {
      detents: [SheetSize.LARGE],
      showClose: true,
      dragBar: true,
      onDisappear: () => {
        this.overlayPage = '';
        this.syncFloaterFlag();
      }
    };
  }

  /** 已读者列表 Sheet 形态 (契约 §2.1.A / §3.11「已读列表 → bindSheet + LazyForEach」):
   *  手机 detents 半屏/全屏; 平板/2in1 SheetType.CENTER 固定宽 400vp (契约 360-420vp) +
   *  height 80% (MessageReadersPanel 内 List 依赖确定高度约束, 同 SharedMediaPanel
   *  voiceFwdSheetOptions 惯例, 无 height 时 CENTER 内容 wrap 会塌缩)。onDisappear 复位
   *  overlayPage + 上报浮层状态 (契约 §3 #10); readersSheetOpen 由 $$ 双向绑定系统收起时自动复位 */
  private readersSheetOptions(): SheetOptions {
    const t: string = deviceInfo.deviceType;
    if (t === 'tablet' || t === '2in1') {
      return {
        preferType: SheetType.CENTER,
        width: 400,
        height: '80%',
        showClose: true,
        dragBar: true,
        onDisappear: () => {
          this.overlayPage = '';
          this.syncFloaterFlag();
        }
      };
    }
    return {
      detents: [SheetSize.MEDIUM, SheetSize.LARGE],
      showClose: true,
      dragBar: true,
      onDisappear: () => {
        this.overlayPage = '';
        this.syncFloaterFlag();
      }
    };
  }

  /** 中栏浮层统一 Sheet 是否应打开 (契约 §3 #7): overlayPage 路由的 sharegame/scheduled/
   *  reportText/savedtags/savedsearch + 独立状态 reactionList/editHistory; readers/forward
   *  走各自独立开关, 不在本判定内 */
  private panelSheetShouldOpen(): boolean {
    const p: string = this.overlayPage;
    return (p === 'sharegame' || p === 'scheduled' || p === 'reportText'
      || p === 'savedtags' || p === 'savedsearch')
      || this.reactionList !== undefined
      || this.editHistory !== undefined;
  }

  /** 浮层状态 → Sheet 开关自动同步 (契约 §3 #7): 打开入口赋值浮层状态即自动开 Sheet,
   *  关闭/复位 (置 undefined/'') 自动收 Sheet — 打开/关闭/Esc/切会话复位路径零侵入,
   *  无需逐入口改开关; onDisappear 兜底复位 (坑 #12 / §3 #10) */
  @Monitor('overlayPage')
  private onOverlayPageSheetSync(): void {
    this.panelSheetOpen = this.panelSheetShouldOpen();
  }

  @Monitor('reactionList')
  private onReactionListSheetSync(): void {
    this.panelSheetOpen = this.panelSheetShouldOpen();
  }

  @Monitor('editHistory')
  private onEditHistorySheetSync(): void {
    this.panelSheetOpen = this.panelSheetShouldOpen();
  }

  @Monitor('groupCall')
  private onGroupCallSheetSync(): void {
    this.groupCallSheetOpen = this.groupCall !== undefined;
  }

  /** 中栏浮层统一 Sheet 选项 (契约 §2.1.A): 手机 LARGE 全屏 (P2 评估: 反应者列表 480 /
   *  编辑历史 480 / 分享游戏 560 均为固定高面板, 超 MEDIUM (~50% 屏高) 裁底 → 改 LARGE
   *  全量容纳; savedsearch/scheduled 为 100% 自适应面板, LARGE 下同样完整);
   *  平板/2in1 居中固定宽 420vp */
  private panelSheetOptions(): SheetOptions {
    const t: string = deviceInfo.deviceType;
    if (t === 'tablet' || t === '2in1') {
      return {
        preferType: SheetType.CENTER,
        width: 420,
        showClose: true,
        dragBar: true,
        onDisappear: () => {
          this.overlayPage = '';
          this.reactionList = undefined;
          this.editHistory = undefined;
          this.panelSheetOpen = false;
          this.syncFloaterFlag();
        }
      };
    }
    return {
      detents: [SheetSize.LARGE],
      showClose: true,
      dragBar: true,
      onDisappear: () => {
        this.overlayPage = '';
        this.reactionList = undefined;
        this.editHistory = undefined;
        this.panelSheetOpen = false;
        this.syncFloaterFlag();
      }
    };
  }

  /** 群通话面板 Sheet 选项 (内容 480×560vp 固定, 独立于通用 420vp 防溢出裁切;
   *  手机 LARGE 全屏 — P2 评估: 560 固定高超 MEDIUM (~50% 屏高) 裁底, 底部控制条
   *  (静音/扬声器/挂断) 不可达, 改 LARGE 全量容纳) */
  private groupCallSheetOptions(): SheetOptions {
    const t: string = deviceInfo.deviceType;
    if (t === 'tablet' || t === '2in1') {
      return {
        preferType: SheetType.CENTER,
        width: 480,
        height: 560,
        showClose: true,
        dragBar: true,
        onDisappear: () => {
          this.groupCall = undefined;
          this.groupCallSheetOpen = false;
          this.syncFloaterFlag();
        }
      };
    }
    return {
      detents: [SheetSize.LARGE],
      showClose: true,
      dragBar: true,
      onDisappear: () => {
        this.groupCall = undefined;
        this.groupCallSheetOpen = false;
        this.syncFloaterFlag();
      }
    };
  }

  /** 中栏浮层统一 Sheet 内容 (契约 §3 #7): 反应者列表/编辑历史/分享游戏/定时消息/举报补充/
   *  收藏夹标签选择/收藏夹搜索 — 原 PCOverlay 全屏遮罩式自绘 (挂中栏, 2 栏+ 只盖中栏) 迁
   *  bindSheet 窗口级 Sheet; 面板 onClose 置空浮层状态 → @Monitor 自动收 Sheet, onDisappear
   *  兜底复位全部状态 (坑 #12) */
  @Builder
  panelSheetBuilder() {
    if (this.reactionList !== undefined) {
      ReactionListPanel({
        chatId: (this.reactionList as ReactionListState).chatId,
        messageId: (this.reactionList as ReactionListState).messageId,
        emoji: (this.reactionList as ReactionListState).emoji,
        customEmojiId: (this.reactionList as ReactionListState).customEmojiId,
        onClose: () => {
          this.reactionList = undefined;
          this.syncFloaterFlag();
        }
      })
    } else if (this.editHistory !== undefined) {
      EditHistoryPanel({
        chatId: (this.editHistory as EditHistoryState).chatId,
        messageId: (this.editHistory as EditHistoryState).messageId,
        onClose: () => {
          this.editHistory = undefined;
          this.syncFloaterFlag();
        }
      })
    } else if (this.overlayPage === 'sharegame') {
      // 38-3 分享游戏: 目标会话选择面板 (inputMessageGame 发送; bot 兜底规则与
      // GameBubble 打开链路同款: viaBotId 优先, fromId 兜底)
      ShareGamePanel({
        botUserId: this.menuMsg.viaBotId > 0 ? this.menuMsg.viaBotId
          : (this.menuMsg.fromId > 0 ? this.menuMsg.fromId : 0),
        gameShortName: this.menuMsg.gameShortName ?? '',
        // R53: 剥离 '🎮 ' 角标前缀取标题 — 3 个 UTF-16 码元 (代理对 2 + 空格 1),
        // 与 GameBubble.gameTitle/MessageRowMenus.gameTitleOf 同约定 (原 substring(2) 残留前导空格)
        gameTitle: this.menuMsg.text.startsWith('🎮 ') ? this.menuMsg.text.substring(3) : this.menuMsg.text,
        onClose: () => {
          this.overlayPage = '';
          this.syncFloaterFlag();
        }
      })
    } else if (this.overlayPage === 'scheduled') {
      ScheduledMessagesPanel({
        chatId: History.getInstance().getDialogId(),
        onClose: () => {
          this.overlayPage = '';
          this.syncFloaterFlag();
          // 删除后刷新入口条状态
          this.hasScheduled = History.getInstance().hasScheduledMessages();
        }
      })
    } else if (this.overlayPage === 'reportText') {
      // 举报补充说明 (TGReportTextModal 内部自绘遮罩保留: Sheet 系统遮罩 + 面板内遮罩
      // 叠加仅视觉加深, 框可见性无影响; 卡片 300vp 居中于 Sheet 内容区)
      TGReportTextModal({
        show: true,
        text: this.reportTextInput,
        onChange: (v: string) => { this.reportTextInput = v; },
        onSubmit: () => { this.actions.submitReportText(this.reportTextInput); },
        onCancel: () => {
          this.overlayPage = '';
          this.syncFloaterFlag();
          this.reportTextInput = '';
        }
      })
    } else if (this.overlayPage === 'savedtags') {
      // 24c: 转发到收藏夹后的标签选择器 (SavedTagsPicker: 标签列表+新建; 打标完成/跳过均关闭)
      SavedTagsPicker({
        savedChatId: this.savedTagsChatId,
        messageIds: this.savedTagsMessageIds,
        onClose: () => {
          this.overlayPage = '';
          this.syncFloaterFlag();
        },
        onDone: () => {
          this.overlayPage = '';
          this.syncFloaterFlag();
        }
      })
    } else if (this.overlayPage === 'savedsearch') {
      // 24e: 收藏夹内搜索结果浮层 (searchSavedMessages; 顶栏返回 + 范围 chip + 结果列表)
      // R65-G4: savedsearch 分支 → SavedSearchPanel 组件 (同目录 SavedSearchPanel.ets);
      // 范围/标签/分页/结果跳转经回调上抛, 宿主方法 (setSavedSearchScope/setSavedSearchTag/
      // runSavedSearch/jumpToSavedSearchItem) 原样接线
      SavedSearchPanel({
        scopeId: this.savedSearchScopeId,
        tagEmoji: this.savedSearchTagEmoji,
        tags: this.savedSearchTags,
        items: this.savedSearchItems,
        total: this.savedSearchTotal,
        nextId: this.savedSearchNextId,
        loading: this.savedSearchLoading,
        curTopicId: History.getInstance().getCurrentSavedTopicId(),
        curTopicName: this.savedTopicName(History.getInstance().getCurrentSavedTopicId()),
        onClose: () => {
          this.overlayPage = '';
          this.syncFloaterFlag();
        },
        onSelectScope: (topicId: number): void => { this.setSavedSearchScope(topicId); },
        onSelectTag: (emoji: string): void => { this.setSavedSearchTag(emoji); },
        onLoadMore: (): void => { this.runSavedSearch(false); },
        onJumpItem: (item: SavedSearchItem): void => { this.jumpToSavedSearchItem(item); }
      })
    }
  }

  /** 多选「下载所选」(F19, tdesktop AddDownloadFilesAction history_inner_widget.cpp:3407 /
   *  安卓 actionMode save_to): 遍历 selectedIds, 媒体消息 (isMedia 且有 mediaFileRef.tdFileId)
   *  → MediaStore.download 下载到缓存 (recordTask 自动登记, 进度经下载任务列表反馈) +
   *  FileSaver.saveToDownloads 复制到公共 Download/TG (与 TGFileBubble.saveDocument 同链路,
   *  FileSaver 内部弹『已保存到 …』toast 不重复提示); 非媒体消息跳过并计数 toast。
   *  下载走 MediaStore 全局队列并发调度 (单条失败任务落下载面板可重试, 不中断其余);
   *  不退出多选 (非破坏性操作, 用户可继续批量操作) */
  private async batchDownloadSelected(): Promise<void> {
    const msgs = History.getInstance().getMessages();
    const media: TGMessage[] = [];
    let skipped: number = 0;
    for (const id of this.selectedIds) {
      const m = msgs.find((x: TGMessage): boolean => x.id === id);
      if (m === undefined) continue;
      const ref = m.mediaFileRef;
      if (m.isMedia && ref !== undefined && ref.tdFileId > 0) {
        media.push(m);
      } else {
        skipped++;
      }
    }
    if (media.length === 0) {
      this.getUIContext().getPromptAction().showToast({ message: rs('download_selected_none', '所选消息无可下载的媒体') });
      return;
    }
    for (const m of media) {
      const ref = m.mediaFileRef;
      if (ref === undefined || ref.tdFileId <= 0) continue;   // 双守卫 (入列后再校验)
      // L5: 用户显式多选"下载所选" → 显式等待档 p16 (R8 翻转后数字大=高优先,
      // 不再落默认 p1 最低档排在头像 p2/预取 p4 之后)
      MediaStore.getInstance().download(ref.tdFileId, 16).then((p: string) => {
        if (p.length === 0) return;
        return FileSaver.saveToDownloads(p, m.mediaFileName);
      }).catch(() => {
        // 单条失败忽略: MediaStore 已登记失败任务, 下载面板可重试 (质量红线: 不产生未处理拒绝)
      });
    }
    if (skipped > 0) {
      this.getUIContext().getPromptAction().showToast({
        message: rs('download_selected_skipped', '%1$d 条非媒体消息已跳过', skipped)
      });
    }
  }

  /** 消息列表渲染 (从 build 抽出, 降低单方法复杂度) */
  @Builder
  renderMessageList() {
    List({ scroller: this.scroller }) {
      LazyForEach(this.ds, (item: HistoryRenderItem) => {
        if (item.kind === 'date') {
          ListItem() {
            TGDateDivider({ date: item.date })
          }
        } else if (item.kind === 'unread') {
          // 未读消息分隔线 (tdesktop: 灰底白字横条; 拆分 → TGUnreadDivider)
          ListItem() {
            TGUnreadDivider()
          }
        } else if (item.kind === 'album') {
          // 相册分组网格
          ListItem() {
            Stack({ alignContent: (item.msg as TGMessage).isOutgoing ? Alignment.End : Alignment.Start }) {
            Row() {
              if ((item.msg as TGMessage).isOutgoing) {
                Blank()
              }
              AlbumBubble({
                // v3: onOpenViewer 透传已删除 (死链) — 相册格直连 MediaViewerSession.open,
                // 见 AlbumBubble.ets:3-4 头部注释 (本回调不再被调用)
                msgs: item.album as TGMessage[],
                // 多选模式: 每格左上角勾选框, 点击切换选中不打开查看器 (相册组内每条消息独立选中)
                selectMode: this.selectMode,
                isSelected: (item.album as TGMessage[]).every((am: TGMessage): boolean => this.selectedIds.has(am.id)),
                selectedIds: this.selectedIds,
                onToggle: (id: number) => { this.toggleSelect(id); },
                // 相册反应点击 → 打开反应者列表 (三参透传, 与 MessageRow 同路由;
                // Sheet 开合由 @Monitor('reactionList') 自动同步, 见 onReactionListSheetSync)
                onReactionClick: (messageId: number, emoji: string, customEmojiId: string): void => {
                  if (this.selectMode) return;
                  const dlgId = History.getInstance().getDialogId();
                  this.reactionList = { chatId: dlgId, messageId: messageId, emoji: emoji, customEmojiId: customEmojiId };
                  this.syncFloaterFlag();
                },
                // 失败消息点击重发 (以回调传入的 msgId 为准 — 原复用 menuMsg 可能是早前
                // 长按其他消息留下的过期上下文, 会重发错目标; 消息已不在列表则提示, 不静默)
                onResend: (msgId: number): void => {
                  if (this.selectMode) return;
                  let target: TGMessage | undefined = undefined;
                  for (const m of History.getInstance().getMessages()) {
                    if (m.id === msgId) {
                      target = m;
                      break;
                    }
                  }
                  if (target === undefined) {
                    this.getUIContext().getPromptAction().showToast({ message: rs('history_msg_gone', '消息不存在或已删除') });
                    return;
                  }
                  this.actions.handleMenuAction('resend', '', target);
                },
                // ✓✓ 已读 → 查看已读者列表 (与 MessageRow 分支同路由)
                onShowReaders: (chatId: number, messageId: number): void => {
                  if (this.selectMode) return;
                  this.readersChatId = chatId;
                  this.readersMessageId = messageId;
                  this.overlayPage = 'readers';
                  // 已读者列表为 bindSheet 承载 (契约 §3.11): 置 overlayPage 同时打开 Sheet
                  this.readersSheetOpen = true;
                  this.syncFloaterFlag();
                }
              })
            }
            .width('100%')
            .padding({ left: 12, right: 12, top: 3, bottom: 3 })
            // 相册长按 → 上下文菜单 (menuMsg 归一为组内首条; 回复/转发/删除等菜单动作经
            // MessageMenu onAction → handleMenuAction 现有链路, 与 MessageRow 长按同构;
            // R22 45-2: 多选态长按不再让位 — MessageMenu 多选变体接管 (转发所选/复制所选/
            // 举报所选/删除所选/清除选择, renderOverlays 透传 selectMode 切换批量件)
            .gesture(LongPressGesture({ repeat: false, duration: 400 })
              .onAction(() => {
                const albumMsgs: TGMessage[] = item.album as TGMessage[];
                if (albumMsgs.length === 0) return;
                this.openMenu(albumMsgs[0]);
              }))
            // R22 45-2: 相册行右键 — 多选态批量菜单 (与普通行右键同语义, 见 AlbumContextMenu;
            // 常规态组件内部条件不渲染, 保持历史无菜单行为; R64-2c: builder → 组件)
            .bindContextMenu(() => {
              AlbumContextMenu({
                albumMsgs: item.album as TGMessage[],
                selectMode: this.selectMode,
                onMenuAction: (type: string, msg: TGMessage): void => {
                  // 与迁移前 albumContextMenu 同序: 先置 menuMsg 再执行动作
                  this.menuMsg = msg;
                  this.actions.handleMenuAction(type as MenuActionType, '', this.menuMsg);
                }
              })
            }, ResponseType.RightClick)
            // R22 12-2b: 引用段高亮 (quoteJumpRange 消费) — 跳转目标在相册组内时叠加高亮条
            if (this.quoteJumpRange !== null) {
              // R64-2c: quoteSegmentHighlight → QuoteHighlight 组件 (同目录 QuoteHighlight.ets)
              QuoteHighlight({
                target: this.quoteHighlightTarget(item),
                range: this.quoteJumpRange
              })
            }
            }
            .width('100%')
          }
        } else {
          ListItem() {
            Stack({ alignContent: (item.msg as TGMessage).isOutgoing ? Alignment.End : Alignment.Start }) {
            MessageRow({
              msg: item.msg as TGMessage,
              senderName: '',
              // 群成员角色徽标 (缓存缺失时为空, 异步解析完成后 @State 重赋值驱动重渲染)
              senderRole: this.senderRoleCache.get((item.msg as TGMessage).fromId)?.role ?? '',
              selectMode: this.selectMode,
              isSelected: this.selectedIds.has((item.msg as TGMessage).id),
              highlightId: this.highlightMsgId,
              // v3: onOpenViewer 透传已删除 (死链) — 照片/视频气泡直连
              // MediaViewerSession.open (TGPhotoBubble/TGVideoBubble 头部注释);
              // MessageRow→MessageRowContent→MediaBubble→MediaBubbleContent 中段
              // @Param 已随第 3 波 A7 全清 (无残留), 本回调不再被调用
              // 文件消息『打开』→ 查看器文档预览 (未下载先下载, 成功再打开)
              onOpenDocument: () => {
                const m = item.msg as TGMessage;
                if (!m.mediaFileRef || m.mediaFileRef.tdFileId <= 0) return;
                // 快照会话 id: 下载异步期间切会话后丢弃打开 (防查看器展示旧会话媒体而上下文记新会话 id)
                const dlgId = History.getInstance().getDialogId();
                const fid: number = m.mediaFileRef.tdFileId;
                let p = MediaStore.getInstance().getLocalPath(fid);
                if (p.length > 0) {
                  this.openViewerAt(p, false, true, m.mediaFileName, m.mediaSize, m.mediaMimeType);
                  return;
                }
                // L5: 用户显式点文件消息『打开』→ 先下载再进查看器, 显式等待档 p16
                // (R8 翻转后数字大=高优先, 不再落默认 p1 最低档排在头像 p2/预取 p4 之后)
                MediaStore.getInstance().download(fid, 16).then((path: string) => {
                  if (History.getInstance().getDialogId() !== dlgId) return;
                  if (path.length > 0) {
                    this.openViewerAt(path, false, true, m.mediaFileName, m.mediaSize, m.mediaMimeType);
                  } else {
                    this.getUIContext().getPromptAction().showToast({ message: rs('file_download_failed', '文件下载失败') });
                  }
                }).catch(() => {
                  if (History.getInstance().getDialogId() === dlgId) {
                    this.getUIContext().getPromptAction().showToast({ message: rs('file_download_failed', '文件下载失败') });
                  }
                });
              },
              onLongPress: (m: TGMessage) => { this.openMenu(m); },
              onSelectToggle: (id: number) => { this.toggleSelect(id); },
              onSelChange: (start: number, end: number) => {
                // 12-3: 记录消息文本选区 (全文偏移), 供菜单「引用」优先消费
                this.selMap.set((item.msg as TGMessage).id, [start, end]);
              },
              onQuoteSel: (start: number, end: number) => {
                // 12-3: 选择菜单「引用所选」→ 选区片段作 quote 进入回复态
                this.quoteSelection((item.msg as TGMessage), start, end);
              },
              onMenuAction: (type: string) => {
                this.menuMsg = item.msg as TGMessage;
                this.actions.handleMenuAction(type as MenuActionType, '', this.menuMsg);
              },
              onOpenFullMenu: (m: TGMessage) => { this.openMenu(m); },
              onReplyJump: (m: TGMessage) => {
                if (m.replyToMsgId > 0) {
                  // 引用跳转上下文登记 (R10 12-2 quote 渲染收尾): 带引用块 (replyQuoteText)
                  // 的回复跳转 → 落地后 (consumeJumpAndHighlight) 在目标消息原文中校验引用
                  // 片段, 结果供消息行区间高亮 (联动待办); 普通回复不登记 (null)
                  this.pendingQuoteJump = (m.replyQuoteText ?? '').length > 0 ?
                    { targetId: m.replyToMsgId, quoteText: m.replyQuoteText ?? '', quotePosition: m.replyQuotePosition ?? 0 } : null;
                  // PC_19: 跳转前 push 来源锚 → 浮条「← 返回」可回来源 (跨会话同样可用)
                  this.pushReplyReturnAnchor();
                  // 跨会话回复 (02-2/12-1): 回复源在 replyToChatId 会话 — P0 打开链收敛唯一
                  // 入口 UiStore.openChat (契约 §4.2, 同 onForwardJump 模式): generation 自增 →
                  // 面板 @Monitor 重开目标会话, 首屏完成后 consumePendingJump 经 jumpMessageId
                  // 定位; 同会话 (replyToChatId=0/=当前) 走 jumpToMessage 窗口内重载 (12-15)
                  const dlgId = History.getInstance().getDialogId();
                  if (m.replyToChatId !== 0 && m.replyToChatId !== dlgId) {
                    UiStore.getInstance().openChat(m.replyToChatId, m.replyToMsgId, 'history:reply');
                  } else {
                    History.getInstance().jumpToMessage(m.replyToMsgId);
                  }
                }
              },
              onOpenSenderProfile: (userId: number) => {
                this.openSenderProfile(userId);
              },
              // 群成员角色懒加载 (缓存/去重/失败静默见 ensureSenderRole)
              onRequestSenderRole: (userId: number): void => {
                this.ensureSenderRole(userId);
              },
              onReactionClick: (messageId: number, emoji: string, customEmojiId: string) => {
                // 打开反应者列表浮层 (自定义表情 id 一并透传, ReactionListPanel 按 reaction_type 过滤;
                // Sheet 开合由 @Monitor('reactionList') 自动同步, 见 onReactionListSheetSync)
                const dlgId = History.getInstance().getDialogId();
                this.reactionList = { chatId: dlgId, messageId: messageId, emoji: emoji, customEmojiId: customEmojiId };
                this.syncFloaterFlag();
              },
              // hover 快速反应 → toggleReaction (与菜单快速反应同链路)
              onAddReaction: (messageId: number, emoji: string) => {
                History.getInstance().toggleReaction(messageId, emoji).catch(() => {});
              },
              onEntityAction: (kind: string, value: string) => {
                // M15: 携带实体所在消息 (media_timestamp 路由定位目标媒体用)
                this.handleEntityAction(kind, value, item.msg);
              },
              // 点击转发来源 → 跳转原始聊天/消息 (PC_19: 跳转前 push 来源锚, 跨会话返回同样可用)
              onForwardJump: (m: TGMessage) => {
                if (m.fwdFrom && m.fwdFrom.fromId !== 0 && m.fwdFrom.fromId !== m.dialogId) {
                  this.pushReplyReturnAnchor();
                  // 跳转到原始聊天 — 群组/频道 chat id 为负, 直接使用原 id (取 abs 会指向无效正 id)
                  const fromChatId = m.fwdFrom.fromId;
                  Dialogs.getInstance().select(fromChatId);
                  // P0 打开链 (契约 §4.2): 跨会话跳转收敛到唯一入口 UiStore.openChat —
                  // generation 自增 → 面板 @Monitor 重开目标会话, 首屏完成后经 jumpMessageId
                  // 消费跳转原消息 (open→jump 时序由 open 幂等 + consumePendingJump 保证,
                  // 替代原显式 open().then(jumpToMessage); forwardedMessageId=0 仅开会话不跳)
                  UiStore.getInstance().openChat(fromChatId, m.fwdFrom.forwardedMessageId, 'history:fwd');
                } else if (m.fwdFrom && m.fwdFrom.forwardedMessageId > 0) {
                  // 同一聊天内的转发 → 跳转到原始消息
                  this.pushReplyReturnAnchor();
                  History.getInstance().jumpToMessage(m.fwdFrom.forwardedMessageId);
                }
              },
              // ✓✓ 已读 → 查看已读者列表
              onShowReaders: (chatId: number, messageId: number) => {
                this.readersChatId = chatId;
                this.readersMessageId = messageId;
                this.overlayPage = 'readers';
                // 已读者列表为 bindSheet 承载 (契约 §3.11): 置 overlayPage 同时打开 Sheet
                this.readersSheetOpen = true;
                this.syncFloaterFlag();
              },
              // F07: 「已编辑」标记 → 编辑历史面板 (EditHistoryPanel 展示本地快照时间线;
              // Sheet 开合由 @Monitor('editHistory') 自动同步, 见 onEditHistorySheetSync)
              onEditHistory: (chatId: number, messageId: number) => {
                if (this.selectMode) return;
                this.editHistory = { chatId: chatId, messageId: messageId };
                this.syncFloaterFlag();
              },
              // 通话记录气泡点击 → 回拨语音通话 (peerId 解析与 toast 兜底见 startCallBack)
              onCallClick: (m: TGMessage) => {
                this.handleCallClick(m);
              },
              // 通话气泡右键菜单「视频通话」→ 视频回拨 (R28 FIX-J3; 路由见 startCallBack)
              onCallVideoClick: (m: TGMessage) => {
                this.handleCallVideoClick(m);
              },
              // 群通话服务消息点击 → 打开群通话面板 (FIX-37c; 路由见 handleGroupCallClick)
              onGroupCallClick: (m: TGMessage) => {
                this.handleGroupCallClick(m);
              }
            })
            // R22 12-2b: 引用段高亮 (quoteJumpRange 消费) — 跳转目标行叠加引用片段高亮条,
            // 与 highlightMsgId 整行高亮同 1.8s 生命周期 (consumeJumpAndHighlight 定时清零)
            if (this.quoteJumpRange !== null) {
              // R64-2c: quoteSegmentHighlight → QuoteHighlight 组件 (同目录 QuoteHighlight.ets)
              QuoteHighlight({
                target: this.quoteHighlightTarget(item),
                range: this.quoteJumpRange
              })
            }
            }
            .width('100%')
          }
        }
      }, (item: HistoryRenderItem) => {
        // 键 = 会话维度 + kind + 逻辑id + 签名摘要 (F1/F4 修复):
        // V4 坑 #34 (契约 2.1 规则 1): 消息行 key 只拼业务 id (会话维度前缀 + kind/msgId),
        // 签名不再进 key — 签名进 key → 已读/typing/编辑等高频更新内容变 → key 变 → 删旧建新
        // 来不及回收 → 视觉闪动/重建风暴 (与会话行双行同构)。内容刷新双通道承担:
        // 1) TGMessage 为 @ObservedV2 类核心字段全 @Trace (Models.ets) — 行组件读取建立依赖,
        //    字段原地更新即自动刷新; 2) HistoryDataSource.update 差分按 sig 逐行 onDataChange 兜底。
        // 会话维度前缀保留: 切会话后旧行键必然变化 (防"第二栏残留上一会话消息")。
        // 相册 key 用组内首条消息 id (appendItems 合并相册时组内首条不变), 防合并后 key 跳变触发末项删除重建
        let logical: string;
        if (item.kind === 'album' && item.album !== undefined && item.album.length > 0) {
          logical = 'album_' + item.album[0].id;
        } else {
          logical = item.kind + '_' + (item.msg ? String((item.msg as TGMessage).id) : String(item.date));
        }
        const dlg = item.msg ? String((item.msg as TGMessage).dialogId) : String(History.getInstance().getDialogId());
        return dlg + '_' + logical;
      })
    }
    // List 在 Stack 内 layoutWeight 无效 (父容器是 Stack 非 Column/Row), 高度塌陷为 0
    // 导致 LazyForEach 视口为 0 不渲染任何消息行; 改用显式 height('100%') 填满 Stack
    .width('100%')
    .height('100%')
    // 顶部留白 = 可见横幅总高 (话题/定时/置顶), 防首条消息被横幅遮挡 (横幅为 Stack 内绝对定位覆盖层);
    // 底部留白 = 全局播放条实际高度 (R8: 播放条 56vp 基础 + 底部系统 inset 垫高, 与
    // TGPlayerBar.ets:472 一致; 判据 playerBarVisible 与 TGPlayerBar.visible 对齐 — GIF 循环自动播放
    // 不占播放条 → 不留白; inset 由 PCStatusBar 订阅同步, 见 playerBottomInset)
    .padding({ top: this.bannerOffset(), bottom: this.playerBarVisible ? 56 + this.playerBottomInset : 0 })
    .scrollBar(BarState.Off)
    // 组6-1: 预渲染只留一屏余量 (50→15), 白块由快速加载兜底 (降低切会话首帧批量构建压力);
    // R52 16.1: 动态 cachedCount — PC 分栏 20 / 手机 1 栏 (compact) 8, 与栏宽/屏宽匹配
    .cachedCount(this.compact ? 8 : 20)
    .onReachStart(() => {
      // V4 坑 #35: 挂载后 300ms 内触顶忽略 (initialIndex=0 必发一次, 防开会话白拉一页) —
      // 不再「终身第一次」skip: 停在顶的会话永远等不到第二次 onReachStart, 停顶/不足一屏
      // 由 onScrollVisibleContentChange 主动 loadOlder 兜底
      if (Date.now() - this.openBatchTs < 300) {
        return;
      }
      this.requestLoadOlder();
    })
    // 触底加载更新消息 (滚到列表末尾继续拉取新到达消息; loadNewer 由另一 agent 新增,
    // 内部自带判空/幂等 — 参照 loadOlder 的 loadingOlder/noMoreOlder 守卫, 重复触发无副作用)
    .onReachEnd(() => {
      try {
        // P0 打开链: 在途分页回程代次校验 (loadNewer 内部已有 dialogId 守卫, 此处补齐
        // "同会话重开" 场景 — 重开后旧代次回程不再影响新首屏)
        const gen = UiStore.getInstance().generation;
        History.getInstance().loadNewer().then(() => {
          if (UiStore.getInstance().generation !== gen) return;
        }).catch(() => {
          // loadNewer 内部已兜底
        });
      } catch (e) {
        // loadNewer 依赖未就绪时静默跳过 (待依赖补齐后可移除兜底)
      }
    })
    // 滚动位置跟踪: 距底部 <= 3 项视为"在底部" (新消息自动滚底/浮条决策)。
    // 可视区间用 onScrollVisibleContentChange 判定 — onScrollIndex 的 first/last 含
    // cachedCount 预渲染项 (R52 起动态 PC=20/手机=8), 上翻不足一屏时 last 已触底 → nearBottom 误判为真 →
    // 新消息抢滚打断翻看; 本回调只报真实可视首末项, 不受缓存项干扰 (API 12+, 全版本可用);
    // 日期悬浮条亦改取本回调 start (R53: onScrollIndex first 含预渲染项, 悬浮日期可能较可视
    // 首行偏移 ≤20 行, 见 updateFloatingDate 调用点)
    .onScrollVisibleContentChange((start: VisibleListContentInfo, end: VisibleListContentInfo) => {
      if (this.items.length === 0) return;
      this.updateFloatingDate(start.index);
      this.nearBottom = end.index >= this.items.length - 3;
      // V4 坑 #35/#36: 滚动落地后停在顶 (滚底失败/未读条在顶/恢复位置在顶) 或内容不足一屏
      // (Reach* 边界事件不触发) → 主动 loadOlder, 直到 noMoreOlder/内容溢出自然收敛
      // (requestLoadOlder 在途守卫 + loadOlder 内部 loadingOlder/noMoreOlder 守卫,
      // 头插锚点消费后列表离开顶部即停)。挂载后 300ms 窗口内不主动拉 (首屏未落定)。
      this.scrollSettled = true;
      if (Date.now() - this.openBatchTs >= 300 && start.index <= 0 &&
        this.loadOlderInFlight === 0 && this.loadOlderAnchorId === 0 &&
        !History.getInstance().isNoMoreOlder()) {
        const shortPage: boolean = end.index >= this.items.length - 1;
        if (!this.nearBottom || shortPage) {
          this.requestLoadOlder();
        }
      }
      // 视口位置上报 History (驱动 notify 双端裁剪: 看最新裁头部/翻历史裁尾部)
      History.getInstance().setViewportAtBottom(this.nearBottom);
      // R54 F2: 滚出底部翻历史 → 按可见窗口最大消息 id 上报已读 (可见即读, 对齐 tdesktop;
      // 滚动高频触发, markReadVisible 幂等 + 400ms 防抖合并为一次上报; 多选模式不上报
      // 防误标已读; 滚回底部由既有 markRead 链覆盖)
      if (!this.nearBottom && !this.selectMode) {
        let maxVisible: number = 0;
        const lo = Math.max(0, start.index);
        const hi = Math.min(this.items.length - 1, end.index);
        for (let i = lo; i <= hi; i++) {
          const it = this.items[i];
          if (it.kind === 'msg' && it.msg !== undefined && it.msg.id > maxVisible) {
            maxVisible = it.msg.id;
          } else if (it.kind === 'album' && it.album !== undefined) {
            for (const am of it.album) {
              if (am.id > maxVisible) maxVisible = am.id;
            }
          }
        }
        if (maxVisible > 0) {
          History.getInstance().markReadVisible(maxVisible);
        }
      }
      // 手动滚回底部 → 已见全部新消息, 浮条计数清零 (原仅点浮条回底才清, 直接滚回残留旧计数)
      if (this.nearBottom && this.pendingNew > 0) {
        this.pendingNew = 0;
      }
    })
    .onScrollIndex((first: number, last: number) => {
      // P0-1: 记录首个可见行下标 (切会话保存滚动位置时定位用; 含 cachedCount 预渲染项,
      // 供 smoothScrollToIndex 距离估算; 日期悬浮条不取此值 — 见 onScrollVisibleContentChange)
      this.lastFirstIndex = first;
      // C-20: 滚动事件间隔采样 (与 onScrollFrameBegin 帧采样互补, 无 displaySync 依赖)
      PerfMonitor.getInstance().scrollIndexTick();
    })
    // 消息列表滚动 FPS 量化 (onScrollFrameBegin 随滚动逐帧触发, 幂等 begin; onScrollStop 结束)
    .onScrollFrameBegin((offset: number) => {
      PerfMonitor.getInstance().begin('chat-list-scroll');
      return { offsetRemain: offset };
    })
    .onScrollStop(() => {
      PerfMonitor.getInstance().end();
      PerfMonitor.getInstance().scrollIndexEnd();
    })
  }


  /** 消息区 Stack (话题条/定时条/置顶条/消息列表/日期悬浮) — compact 与 PC 分栏第一面板共用 */
  /** 投票创建面板显隐 — 条件挂载 TGPollComposer (内部 bindSheet 窗口级 Sheet, 0 高透明锚,
   *  契约 §2.1.A, 全屏窗口实测可用; 挂载点位置/尺寸无关); 显隐由 Composer 回调驱动 */
  @Local showPollPanel: boolean = false;

  /** 位置发送面板显隐 — 条件挂载 SendLocationPanel (内部 bindSheet 窗口级 Sheet, 同投票面板) */
  @Local showLocationPanel: boolean = false;

  /** 当前会话写权限受限 (can_send_basic_messages === false; Dialogs.ets:2221 同步, 与
   *  Composer.checkWritePermission 同判据) — 位置面板打开入口/面板内发送守卫数据源 */
  private locationWriteRestricted(): boolean {
    const dlg = Dialogs.getInstance().getSelected();
    return dlg !== undefined && dlg.__tdChat !== undefined && dlg.__tdChat.canSendMessages === false;
  }

  @Builder
  renderMessageStack() {
    Stack() {
    // P0-4: 图片壁纸 (wallpaperDocumentPath 本地文件存在时) — 渲染于渐变之上、消息列表之下,
    // cover 铺满; 加载失败/文件被清理 → 隐藏 Image, 露出底层渐变兜底 (chatBgGradient)
    if (this.wallpaperImgPath.length > 0 && !this.wallpaperImgFailed) {
      Image(toFileUri(this.wallpaperImgPath))
        .width('100%')
        .height('100%')
        // V4 坑 #51: 壁纸纯装饰, 禁止拦截触摸 (消息 List 背景透明, 命中必须直达 List)
        .hitTestBehavior(HitTestMode.None)
        // sourceSize: 官方语义 — 解码分辨率上限, 内存按解码尺寸计; 全屏壁纸按显示 2x 解码 (display 动态取值, 异常兜底 2048)
        .sourceSize({ width: this.wallpaperCapW(), height: this.wallpaperCapH() })
        .objectFit(ImageFit.Cover)
        .onError(() => {
          this.wallpaperImgFailed = true;
        })
    }

    this.renderMessageList()

    // 论坛话题切换条 (isForum 会话顶部横排 chips, tdesktop 风格; 拆分 → TGTopicBar)
    // 注: 三横幅在 renderMessageList() 之后渲染 — 横幅需覆盖在消息之上, 保持 List → 横幅顺序
    // (背景渐变/壁纸由外层 Stack 承担, List 背景透明; 横幅置于 List 之后即可见)
    // 注: 三横幅内部均 position(0,0), 此处按"实际可见项"纵向累加 y 偏移 (话题条 36 / 定时条 30 /
    // 置顶条 30), 防同原点互叠盖死 (原实现全部 y:0, 置顶条盖住定时/话题条 → 入口不可点)
    // R65-G4: 顶部横幅组 (话题/操作/定时/置顶/密聊状态) → ChatBanners 组件 (同目录 ChatBanners.ets);
    // 交互 (切话题/子区长按/定时/置顶) 经回调上抛宿主原样接线
    ChatBanners({
      topics: this.topics,
      activeTopicId: this.curTopicId,
      isSavedChat: this.isSavedChat,
      actionBar: this.actionBar,
      hasScheduled: this.hasScheduled,
      pinnedItems: this.pinnedItems,
      pinnedIdx: this.pinnedIdx,
      secretChatState: this.secretChatState,
      onSelectTopic: (id: number) => {
        // 24b: 收藏夹会话切子区 (getSavedMessagesTopicHistory), 其余切论坛话题
        if (this.isSavedChat) {
          History.getInstance().setCurrentSavedTopic(id);
        } else {
          History.getInstance().setCurrentTopic(id);
        }
      },
      onTopicLongPress: (id: number) => {
        // 24b: 子区长按管理菜单 (置顶/已读/清空); 论坛话题长按无菜单 — 话题管理 (创建/编辑/
        // 关闭/删除) 已由右栏信息面板 InfoPanel → ForumTopicsPanel 实现 (仅 isForum 会话显示,
        // InfoPanel.ets:2530-2533), history 模块不可反向依赖 settings 模块, 不在此重复实现
        if (this.isSavedChat) {
          this.showSavedTopicMenu(id);
        }
      },
      onScheduledView: () => {
        this.overlayPage = 'scheduled';
        // Sheet 开合由 @Monitor('overlayPage') 自动同步 (见 onOverlayPageSheetSync)
        this.syncFloaterFlag();
      },
      onScheduledClose: () => { this.hasScheduled = false; },
      onPinnedPrev: () => {
        this.pinnedIdx = (this.pinnedIdx - 1 + this.pinnedItems.length) % this.pinnedItems.length;
      },
      onPinnedNext: () => {
        this.pinnedIdx = (this.pinnedIdx + 1) % this.pinnedItems.length;
      },
      onPinnedJump: (msgId: number) => {
        // PC_19: 置顶跳转同样入栈 (浮条「← 返回」回来源)
        this.pushReplyReturnAnchor();
        History.getInstance().jumpToMessage(msgId);
      },
      onPinnedClose: () => { this.pinnedItems = []; }
    })
    // 24e: 收藏夹内搜索栏 (PC Saved Sublists 搜索框简化版; 回车/按钮 → 结果浮层
    // 'savedsearch', 默认按当前子区过滤)。仅收藏夹会话显示, 位于子区条下方。
    // R65-G4: 搜索输入条 → SavedSearchInputBar 组件 (同目录 SavedSearchInputBar.ets)
    if (this.isSavedChat) {
      SavedSearchInputBar({
        query: this.savedSearchQuery,
        topOffset: this.topics.length > 0 ? 36 : 0,
        onChange: (v: string) => { this.savedSearchQuery = v; },
        onSubmit: () => { this.openSavedSearch(); }
      })
    }

    // F21: 日期吸顶条 (TGFloatDateBadge 自绘 sticky — 样式对齐流内 TGDateDivider, 点击打开
    // 跳转日期浮层; 可视首项为日期分隔时 updateFloatingDate 置空隐藏, 让位真实分隔) —
    // 下移到横幅下方, 防滚动时被横幅盖住
    TGFloatDateBadge({
      text: this.floatingDate,
      onTap: () => {
        this.showDateJump = true;
        this.syncFloaterFlag();
      }
    })
      // y = bannerOffset() (顶部横幅总高) + 6 — 6 为有意视觉微调 (下移留白), 不并入
      // bannerOffset 口径: 该口径同时供 List 顶部 padding 与各横幅 y 偏移共用, 并入会使
      // 列表留白/横幅位置同步 +6, 破坏现有一致性 (R35-FIX-A9 统一口径)
      .position({ x: 0, y: 6 + this.bannerOffset() })

    // 跳转到日期浮层 (复用 MediaJumpCalendar: 快捷日期 + CalendarPicker)
    // R65-G4: → DateJumpCalendar 组件 (同目录 DateJumpCalendar.ets)
    if (this.showDateJump) {
      DateJumpCalendar({
        initialTs: this.floatingDateTs,
        onClose: () => {
          this.showDateJump = false;
          this.syncFloaterFlag();
        },
        onJump: (ts: number) => {
          this.showDateJump = false;
          this.syncFloaterFlag();
          // PC_19: 日期跳转同样入栈 (浮条「← 返回」回来源; 点击时捕获, 翻页扫描期间滚动不影响锚点)
          this.pushReplyReturnAnchor();
          this.jumpToDay(ts);
        }
      })
    }

    // M10 A7: 全局播放条 (消息列表底部迷你播放器; 自订阅 MediaPlayer, 无播放项时自隐藏)。
    // 覆盖在消息列表之上 (最后渲染置顶), compact 与 PC 分栏共用 renderMessageStack 单点挂载。
    // R6-5: .align(Alignment.Bottom) 在 Stack 子组件上不生效 (元素落默认 Center = 半空悬停
    // 盖住视频), 改 position+markAnchor 锚定父容器左下角
    TGPlayerBar()
      .width('100%')
      .position({ x: 0, y: '100%' })
      .markAnchor({ x: 0, y: '100%' })
    }
    .width('100%')
    .height('100%')
    // R53: 消息区尺寸实测 (壁纸解码上限按区 2x, 见 msgAreaW/H; Area.width/height 为 vp 数值,
    // 字符串/未就绪时保持 0 → wallpaperCapW/H 回退整屏 2x 安全上界; 值未变不重赋值防无谓重渲染)
    .onAreaChange((_o: Area, n: Area) => {
      const w: number = typeof n.width === 'number' ? n.width : 0;
      const h: number = typeof n.height === 'number' ? n.height : 0;
      if (w > 0 && w !== this.msgAreaW) this.msgAreaW = w;
      if (h > 0 && h !== this.msgAreaH) this.msgAreaH = h;
    })
    // 聊天背景 (tdesktop 消息区浅蓝渐变; 深色模式暗色渐变; 图片壁纸时渐变作底 + Image 叠加)
    // 读取 chatBgTick/chatThemeTick 建立 @State 依赖 → 背景/主题切换时重渲染
    .linearGradient(this.chatBgGradient(this.chatBgTick, this.chatThemeTick))
  }

  /** 清除当前会话全部未读 @ (回底浮条 @ 按钮)。
   *  R53 Y02b: 收敛至 TDLibService.readAllChatMentions 封装 (td_api.tl:13101);
   *  成功后本地立即清零角标 (同 DialogActions 本地清零模式), 服务端 updateChatUnreadMentionCount
   *  会随后推送同步 (Dialogs.ets:981 已接)。 */
  private clearAllMentions(): void {
    const dlgId = History.getInstance().getDialogId();
    if (dlgId === 0) return;
    TDLibService.getInstance().readAllChatMentions(dlgId).then(() => {
      const dlg = Dialogs.getInstance().getById(dlgId);
      if (dlg !== undefined) {
        dlg.unreadMentionsCount = 0;
        Dialogs.getInstance().requestNotify();
      }
    }).catch(() => {
      // 失败静默 (弱网/超时); 角标保持原值, 可再次点击重试
    });
  }

  /** 回底浮条文案: 会话总未读数 (chatUnread 由 Dialogs 订阅驱动; pendingNew 兜底未读同步前的间隙); >99 截断 */
  private unreadBadgeText(): string {
    const unread: number = Math.max(this.chatUnread, this.pendingNew);
    if (unread <= 0) return '↓';
    if (unread > 99) return rs('history_unread_99plus', '↓ 99+ 条未读');   // 截断固定文案 (非复数驱动, 保持原样)
    return this.rsPluralText('unread_jump', unread, '↓ ' + String(unread) + ' 条未读');
  }

  /** 多选模式底部操作栏 / 输入框 (compact 置于外层 Column 底部; PC 置于下方输入区 renderPanel1) */
  @Builder
  renderInputArea() {
    if (this.selectMode) {
      // R65-G4: 多选模式底部操作条 → SelectModeBar 组件 (同目录 SelectModeBar.ets)
      SelectModeBar({
        count: this.selectedIds.size,
        allSelected: this.isAllSelected(),
        onSelectAll: () => { this.toggleSelectAll(); },
        onForward: () => { this.batchForward(); },
        onDelete: () => { this.batchDelete(); },
        // C-13/RB6: 多选态更多操作入口 (复制所选/清除选择等; 原批量菜单无入口不可达)
        onMenu: () => { this.openSelectMenu(); },
        onClose: () => { this.exitSelectMode(); }
      })
    } else if (this.hasDialog) {
      // R65-G4: 输入区 (Composer + 投票/位置面板挂载) → ComposerArea 组件 (同目录 ComposerArea.ets);
      // 显隐开关与发送链路经回调上抛宿主原样接线
      ComposerArea({
        bottomInset: this.keyboardInset(),
        showPollPanel: this.showPollPanel,
        showLocationPanel: this.showLocationPanel,
        writeRestricted: this.locationWriteRestricted(),
        onPollOpen: () => { this.showPollPanel = true; },
        onPollClose: () => { this.showPollPanel = false; },
        onLocationPanelOpen: () => {
          // R57 TODO 回填: 写权限守卫上移宿主 (对齐 Composer 发送入口拦截语义) —
          // 判据 can_send_basic_messages (Dialogs.ets:2221 映射 canSendMessages, 与
          // Composer.checkWritePermission 同源); 慢速模式倒计时为 Composer 私有本地状态
          // (发送后 beginSlowModeCountdown), 宿主不可得 → 不在此拦截, 缺口见报告
          const dlg = Dialogs.getInstance().getSelected();
          if (dlg !== undefined && dlg.__tdChat !== undefined && dlg.__tdChat.canSendMessages === false) {
            this.getUIContext().getPromptAction().showToast({ message: rs('no_send_permission', '您暂无发送权限') });
            return;
          }
          this.showLocationPanel = true;
        },
        onLocationPanelClose: () => { this.showLocationPanel = false; },
        sendText: (t: string, silent: boolean, disableLinkPreview: boolean, linkPreviewUrl: string, remindAt: number) => {
          // 12-3 (R34): 回复/引用发送流程结束后清理消息文本选区 — 防旧选区残留被
          // 后续长按菜单「引用」误消费 (发送成功与失败/离线挂起均清; 取消回复不清,
          // 用户仍可再引)
          // R49 F27 (R48 A17 P2-1): linkPreviewUrl 透传 — 手动选中预览 URL 锁定所选链接
          // R55 FIX-07 (T1-4): remindAt 透传 — 定时提醒时间 (unix 秒, 0=即时),
          // sendTextEx 第 5 参 (fix-06 契约, 默认 0)
          History.getInstance().sendTextEx(t, silent, disableLinkPreview, linkPreviewUrl, remindAt).then(() => {
            this.selMap.clear();
          }).catch(() => {
            this.selMap.clear();
          });
        }
      })
    }
  }

  /** PC 消息面板: 消息区 + 回底浮条 (浮条相对消息区定位) */
  @Builder
  renderPanel0() {
    this.renderMessageStack()
    // R64-2c: renderFloatBadge → FloatBadge 组件 (同目录 FloatBadge.ets)
    FloatBadge({
      selectMode: this.selectMode,
      hasReturn: this.replyReturnStack.length > 0,
      pendingNew: this.pendingNew,
      nearBottom: this.nearBottom,
      chatMentionsUnread: this.chatMentionsUnread,
      badgeText: this.unreadBadgeText(),
      onReturn: () => { this.returnToSource(); },
      onClearMentions: () => { this.clearAllMentions(); },
      onJumpUnread: () => { this.jumpToUnread(); }
    })
  }

  /** PC 输入区: 内容自适应 — 移除分栏期 height('100%') 撑满 (直挂外层 Column 会吃掉整列高,
   *  把消息面板 layoutWeight(1) 压为 0; 同根 Column TGEmptyMessages V-fix 记载的同类问题) */
  @Builder
  renderPanel1() {
    Column() {
      this.renderInputArea()
    }
    .width('100%')
  }

  /** 浮层区 (菜单/资料/反应者/转发/定时/举报/已读者) — v3 整块移除两项:
   *  ① 查看器 Cover 由 MainWindow 根唯一 bindContentCover 承载 (MediaViewerSession.isOpen 驱动,
   *  契约 §2.2), 本面板不再条件挂载 MediaViewer (原 R52 X15 挂载点/onClose/onDeleted 清
   *  viewerPath 链整组删除; 打开只写 Session — 见 openViewerAt);
   *  ② WebApp 面板已上提 MainWindow 窗口根 (WebAppPanelState.instance.isOpen 唯一真源条件
   *  渲染, 契约 §2.1 第 5 层 / UI §5.3), 本文件旧挂载点删除 — 打开经 webAppCb 写真源,
   *  关闭经 BackDispatcher 第 5 层 webAppBack → WebAppPanel.closePanel → onClose 复位开关。 */
  @Builder
  renderOverlays() {

    // 消息上下文菜单 — 必须按需实例化: show/msg 为普通成员, 父组件 @State 变化
    // 不会透传更新 (此前无条件实例化导致菜单永不渲染, 回复/转发/编辑/删除全不可达)
    // R65-G4: MessageMenu 接线 → MessageMenuHost 组件 (同目录 MessageMenuHost.ets)
    if (this.showMenu) {
      MessageMenuHost({
        msg: this.menuMsg,
        selectMode: this.selectMode,
        onAction: (type: MenuActionType, emoji: string) => { this.actions.handleMenuAction(type, emoji, this.menuMsg); },
        onClose: () => {
          this.showMenu = false;
          this.syncFloaterFlag();
        }
      })
    }

    // 发送者资料弹窗 (点击群聊发送者名字)
    if (this.senderProfile !== undefined) {
      UserProfilePanel({
        user: this.senderProfile,
        onChatOpened: () => {
          this.senderProfile = undefined;
          this.syncFloaterFlag();
        },
        onClose: () => {
          this.senderProfile = undefined;
          this.syncFloaterFlag();
        }
      })
    }

    // 反应者列表弹窗 (点击 reaction emoji) — 已迁 panelSheetBuilder (bindSheet 窗口级 Sheet,
    // 契约 §3 #7: 浮层不再只盖中栏被左栏挡; 见 panelSheetShouldOpen/panelSheetOptions)

    // F07: 编辑历史弹窗 (点击消息气泡「已编辑」标记; 展示 EditHistoryStore 本地快照时间线。
    // TDLib 无 getMessageEditHistory (服务端废弃), 面板内空态说明降级语义) — 已迁
    // panelSheetBuilder (bindSheet 窗口级 Sheet, 契约 §3 #7)

    // 群通话面板 (FIX-37c 服务消息点击 / FIX-37g 会话头部入口共用 — 头部入口经
    // MainWindow 发布 TGEvent.OpenGroupCall 由 groupCallOpenCb 置位打开) — 已迁独立
    // groupCallSheetOptions 窗口级 Sheet (内容 480vp 固定宽, 契约 §3 #7)

    // 浮层路由收敛 — 单 overlayPage 互斥路由 4 个整页浮层, onClose 统一置空 (对齐 InfoPanel)
    if (this.overlayPage !== '') {
      if (this.overlayPage === 'forward') {
      // P0 框可见 (契约 §2.1.A / §3 #3#4): 转发目标选择 → bindSheet 窗口级 Sheet —
      // 项目内已验证惯例 (SendFilesBox/TGPollComposer 同款 0 高透明锚, 全屏窗口实测可用,
      // Sheet 内容由系统弹层渲染, 与锚点尺寸/位置无关); 原 PCOverlay 全屏遮罩式自绘
      // overlay 迁官方 Sheet, 手机 LARGE 全屏 (P2: ForwardPanel 固定内容区超 MEDIUM 裁底,
      // 见 forwardSheetOptions), 平板/2in1 CENTER 固定宽 400vp。
      // 关闭: 点遮罩/下滑/关闭钮/转发完成 → $$ 复位 forwardSheetOpen → onDisappear 复位
      // overlayPage (契约 §3 #10 二次打开无残留); 返回键由 BackDispatcher 第 7 层经
      // closeChatOverlay 同步收 Sheet (本文件不再订阅 BackRequested, v3 契约 §2.1)。
      Stack()
        .width('100%')
        .height(0)
        .hitTestBehavior(HitTestMode.Transparent)
        .bindSheet($$this.forwardSheetOpen, () => {
          ForwardPanel({
            fromChatId: History.getInstance().getDialogId(),
            messageIds: this.selectMode ? (Array.from(this.selectedIds) as number[]) : [this.menuMsg.id],
            onClose: () => {
              // 仅收 Sheet: overlayPage 复位统一在 onDisappear (防提前置空后 Sheet 收动画
              // 期间 overlayPage 被置其他值导致 Sheet 内容错乱)
              this.forwardSheetOpen = false;
            },
            // 转发完成 → 退出多选态 (G04 PC_16 项22; ForwardPanel 侧转发成功且未被宿主关闭时回调 onDone)
            onDone: () => {
              if (this.selectMode) {
                this.exitSelectMode();
              }
            }
          })
        }, this.forwardSheetOptions())
    } else if (this.overlayPage === 'readers') {
        // P0 框可见 (契约 §2.1.A / §3.11「已读列表 → bindSheet + LazyForEach」): 已读者列表 →
        // bindSheet 窗口级 Sheet — 同 forward 分支 0 高透明锚范式 (Sheet 内容由系统弹层渲染,
        // 与锚点尺寸/位置无关), 弃用原 PCOverlay 全屏遮罩式自绘; MessageReadersPanel 内部
        // 已 LazyForEach 虚拟化 (清单要求的面板侧达标)。关闭: 点遮罩/下滑/关闭钮 → $$
        // 复位 readersSheetOpen → onDisappear 复位 overlayPage (契约 §3 #10 二次打开无残留);
        // 返回键由 BackDispatcher 第 7 层经 closeChatOverlay 同步收 Sheet。
        Stack()
          .width('100%')
          .height(0)
          .hitTestBehavior(HitTestMode.Transparent)
          .bindSheet($$this.readersSheetOpen, () => {
            MessageReadersPanel({
              chatId: this.readersChatId,
              messageId: this.readersMessageId,
              onClose: () => {
                // 仅收 Sheet: overlayPage 复位统一在 onDisappear (同 forward 分支时序,
                // 防提前置空后 Sheet 收动画期间 overlayPage 被置其他值导致内容错乱)
                this.readersSheetOpen = false;
              }
            })
          }, this.readersSheetOptions())
      }
    }

    // P0 框可见 (契约 §2.1.A / §3 #7): 中栏浮层统一窗口级 Sheet 锚 — 分享游戏/定时消息/举报补充/
    // 收藏夹标签选择/收藏夹搜索 + 反应者列表/编辑历史; 原 PCOverlay 全屏遮罩式自绘 overlay 只盖
    // 中栏 (2 栏+ 布局左栏仍可点, 浮层被左栏遮挡), 迁 bindSheet 窗口级 Sheet (系统弹层渲染, 与
    // 锚点尺寸/位置无关; forward/readers 同款 0 高透明锚已验证); 开关经 @Monitor 随浮层状态开合,
    // onDisappear 复位全部浮层状态 (坑 #12 / §3 #10 二次打开无残留)
    if (this.panelSheetShouldOpen()) {
      Stack()
        .width('100%')
        .height(0)
        .hitTestBehavior(HitTestMode.Transparent)
        .bindSheet($$this.panelSheetOpen, () => { this.panelSheetBuilder() }, this.panelSheetOptions())
    }

    // 群通话面板独立锚 (内容 480vp 固定宽 > 通用 CENTER 420vp, 独立 options 防溢出裁切)
    if (this.groupCall !== undefined) {
      Stack()
        .width('100%')
        .height(0)
        .hitTestBehavior(HitTestMode.Transparent)
        .bindSheet($$this.groupCallSheetOpen, () => {
          GroupCallPanel({
            chatId: (this.groupCall as GroupCallState).chatId,
            groupCallId: (this.groupCall as GroupCallState).groupCallId,
            title: (this.groupCall as GroupCallState).title,
            isLiveStream: (this.groupCall as GroupCallState).isLiveStream,
            scheduledDate: (this.groupCall as GroupCallState).scheduledDate,
            // R15-37g: 头部入口"开始语音聊天" → 创建模式 (无活动时先 create 再 join)
            startMode: (this.groupCall as GroupCallState).start,
            onClose: () => {
              this.groupCall = undefined;
              this.syncFloaterFlag();
            }
          })
        }, this.groupCallSheetOptions())
    }

  }

  build() {
    Column() {
      if (!this.hasDialog) {
        // 空状态提示 (拆分 → TGEmptyChatState)
        TGEmptyChatState({ compact: this.compact })
          .width('100%')
          .layoutWeight(1)
      } else if (this.loadError.length > 0 && this.items.length === 0) {
        // 加载失败提示 (不再静默空白; 拆分 → TGLoadError)
        TGLoadError({
          error: this.loadError,
          onRetry: () => {
            History.getInstance().open(History.getInstance().getDialogId());
          }
        })
          .width('100%')
          .layoutWeight(1)
      } else {
        if (this.compact) {
          // 手机模式: 原样输出 — 消息 Stack 弹性 + 底部输入区 (不包分栏)
          Column() {
            this.renderMessageStack()
          }
          .width('100%')
          .layoutWeight(1)
        } else {
          // PC/平板: 与 compact 一致 — 消息面板 (弹性 layoutWeight(1)) + 下方输入区 (内容自适应)
          // F1-删分隔条: 原垂直分栏 (TGDivider 拖拽 + 固定高 composerH 输入区) 已移除,
          // 输入区高度跟随内容, 消息面板自动占满剩余空间
          Column() {
            // 消息面板 (弹性 layoutWeight(1))
            Column() {
              this.renderPanel0()
            }
            .width('100%')
            .layoutWeight(1)
            // 输入区 (内容自适应)
            this.renderPanel1()
          }
          .width('100%')
          .layoutWeight(1)
        }
      }

      // 消息列表空状态 (TGEmptyMessages)
      // V-fix (消息区空白): 原实现作为根 Column 直接子节点, 内部 height('100%') 在
      // items 为空时会吃掉整个列高, 把上方 layoutWeight(1) 分支 (TGSplitView 消息列表+
      // 输入框 / TGEmptyChatState 空态 / TGLoadError 错误态) 压缩为 0 —— 消息区空白、
      // 输入框消失、空态提示不渲染的根因 (同 "List 在 Stack 内 layoutWeight 无效
      // 高度塌陷为 0" 一类问题)。改为绝对定位覆盖层 (position 脱离 flex 流, 不再参与
      // 高度分配), 且仅在"已选会话 + 无加载错误 + 无消息"时显示 (无会话时由
      // TGEmptyChatState 提示, 加载失败时由 TGLoadError 提示, 均不再被覆盖)。
      if (this.hasDialog && this.loadError.length === 0 && this.items.length === 0) {
        TGEmptyMessages()
          .width('100%')
          .height('100%')
          .position({ x: 0, y: 0 })
          .hitTestBehavior(HitTestMode.None)
      }

      // 连接状态条 (非 ready 时顶部横条; 仅 1 栏 compact 模式显示 — ≥2 栏由左栏底部 TGConnBadge 承担,
      // 防断线时两处同时提示且该条盖住置顶横幅; 透明命中防吞消息首行点击)
      if (this.compact && this.connState !== 'ready' && this.connState !== 'empty') {
        TGChatConnBar({ state: this.connState })
          .width('100%')
          .position({ x: 0, y: 0 })
          .hitTestBehavior(HitTestMode.Transparent)
      }

      // 回底浮条 (compact: 保持外层 Column 相对定位; PC 已移入消息 Stack 内)
      if (this.compact) {
        // R64-2c: renderFloatBadge → FloatBadge 组件 (同目录 FloatBadge.ets)
        FloatBadge({
          selectMode: this.selectMode,
          hasReturn: this.replyReturnStack.length > 0,
          pendingNew: this.pendingNew,
          nearBottom: this.nearBottom,
          chatMentionsUnread: this.chatMentionsUnread,
          badgeText: this.unreadBadgeText(),
          onReturn: () => { this.returnToSource(); },
          onClearMentions: () => { this.clearAllMentions(); },
          onJumpUnread: () => { this.jumpToUnread(); }
        })
      }

      // 多选模式底部操作栏 / 输入框 (compact: 保持外层 Column 底部; PC 已移入下方输入区)
      if (this.compact) {
        this.renderInputArea()
      }

      // v3 手势路由 (契约 §2.5 / UI 手册 §2.1②): 1 栏聊天态 (viewMode=chat 且 showLeft=false,
      // 即 compact) 左缘 24vp 热区 — 透明 Column 宽 24vp + Horizontal Pan, 位移 >48vp 松手触发
      // 与顶栏 ← 同一返回动作 (BackDispatcher.handle('inapp') — inapp 跳过层 0 主动关层,
      // 顶栏 ←/Esc 同组; 系统返回才走 'system' 层 0)。禁止全屏 Pan;
      // HitTestMode.Transparent 让下方消息/输入区仍可点; 1 栏 dialogs 视图下列随父列
      // Visibility.Hidden 不可命中, 无副作用。查看器/Sheet/WebApp 打开时由 Dispatcher
      // 分层决策 (L3/L6/L5 优先消费), 本热区事件仍会进 Dispatcher 但不会跳过其分层。
      // R65-G4: → LeftEdgeBackZone 组件 (同目录 LeftEdgeBackZone.ets)
      if (this.compact && this.hasDialog) {
        LeftEdgeBackZone()
      }

      this.renderOverlays()
    }
    .width('100%')
    .height('100%')
    .backgroundColor($r('app.color.pc_header'))
  }
}

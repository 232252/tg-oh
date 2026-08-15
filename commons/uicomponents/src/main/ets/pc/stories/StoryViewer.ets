/**
 * 故事全屏查看器 (R12 FIX-Stories-查看器, 功能域 34 Stories 查看端首期)
 *
 * 对标 PC tdesktop media/stories/(Controller/View/Slider/Header) 的核心查看语义:
 *  - 全屏 Swiper: 图片用 Image / 视频用 XComponent + AVPlayer (实例池, 保留当前+下一项,
 *    预加载=提前下载媒体 + prepare, 参照 PC preloadNext); 关闭 autoPlay/loop 由业务接管
 *  - 分段进度条: 视频按真实时长 (AVPlayer durationUpdate/timeUpdate), 图片固定 5s
 *    (PC 图片故事同为定长展示; 安卓 StoriesController 同款); 点任意段跳转
 *  - 已读上报: openStory 即已读语义 (td_api.h:54694 → ok)。照片 5s 展示完成 / 视频
 *    播放完成 (completed) / 动图首轮循环完成 → openStory 一次 (会话内幂等);
 *    PC maybeMarkAsRead 语义 (视频进度驱动); 中途手动跳过不误报
 *  - 过期/删除跳过: 24h 过期 (date+86400, 安卓 EXPIRE_AFTER 同语义) / unsupported /
 *    媒体加载失败 → 自动跳下一张, 不阻塞浏览
 *  - 手势: 点击左 1/4 上一张、右 1/4 下一张、中 1/2 播放/暂停; 长按 350ms 暂停
 *    (松手恢复); 下滑关闭 (PanGesture 垂直方向, 与 Swiper 横向滑动天然不冲突,
 *    GesturePriority 默认=子组件优先, 页面内点按/长按不受根手势抢占)
 *  - 顶部: 分段进度 + 关闭 ✕ + 头像圆环 (未读描边) + 名称/相对时间/观看数
 *  - 底部: caption (≤2 行, 点击展开) + 快速反应行 (R49 F47: 内置 setStoryReaction,
 *    点击已选同款取消反应, 弹跳动画 + 计数; onReact 传入时由交互代理接管, 隐藏内置反应行)
 *    + 回复入口 chip + 回复输入条 (34-3 R35 FIX-A2: 内置 sendMessage
 *    reply_to=inputMessageReplyToStory 回复故事, 失败 toast; onReply 回调传入时由
 *    交互代理接管, 隐藏内置输入条)
 *  - 直播故事 (storyContentLive) 与不支持内容: 占位提示 + 自动跳过 (直播播放单独立项)
 *  - ⋯ 菜单 (R54 F09 扩展 + R55 F05 查看者 + R55 fix-58 补全门控): 举报 / 复制链接 / 查看者
 *    (仅本人故事, can_get_interactions 门控 — 列表侧摘要直开未补全时菜单打开先经 fetchStory
 *    补全再构建, 查看者项显隐随补全结果更新, 见 openStoryMenu; 弹层 = fix-04
 *    StoryViewersPanel, getStoryInteractions tl:13620 仅本人故事可查) / 转发 (sendMessage +
 *    inputMessageStory,
 *    td_api.h:13807, can_be_forwarded 门控; 会话选择器复用 Dialogs + PCDialogPickList) /
 *    置顶到资料页·取消置顶 (toggleStoryIsPostedToChatPage, td_api.h:63344,
 *    can_toggle_is_posted_to_chat_page 门控, 文案按 is_posted_to_chat_page 翻转) /
 *    编辑说明 / 删除我的故事。归档无菜单入口 — 本版 TDLib 无手动归档 mutation
 *    (归档=过期自动行为, getChatArchivedStories 仅读列表, 见 status-F08/F09.md)。
 *    本人故事全量 7 项超 showActionMenu 按钮上限 6, 按 ReportFlow 同款每页 5 项 + '更多…'
 *    翻页 (见 openStoryMenu/showStoryMenuPage)
 *
 * 数据契约 (R34 FIX-S2 更新): 调用方 (列表代理) 从 StoriesStore 取会话故事 —
 *  getSource/getStory 缓存直开 + ensureSource (getChatActiveStories) 兜底; TGStory
 *  经 StoryViewer.mapStory 静态映射为 StoryViewItem (字段一一对应, 见 StoryViewItem
 *  注释); 摘要缺失的条目 kind=unsupported, 由查看器激活时经 StoriesStore.fetchStory
 *  惰性补全 (媒体经 MediaStore 队列下载, 复用消息媒体同一链路)。
 *
 * 已读上报时机说明: 任务书「播放完成自动下一张+openStory 上报」= 完整观看才上报,
 * 与 StoriesStore.openStory 注释「打开即上报」为同一载荷的不同时机选择, 本查看器
 * 按任务书语义 (防误报/漏报, 见 survey §7-5); 圆环熄灭经 StoriesStore.openStory
 * 本地游标推进即时生效 + TDLib updateChatActiveStories 回推双通道 (R34 FIX-S2)。
 */
import { display, promptAction } from '@kit.ArkUI';
import { pasteboard } from '@kit.BasicServicesKit';
// R34 FIX-S2: 数据源接入 StoriesStore — 详情拉取 fetchStory / 已读上报 openStory /
// 关闭 closeStory 全部经 store 转发 TDLib (代际守卫/在途去重/本地游标在 store 内);
// TGStory/TGStoryContentType 为 store 缓存模型, mapStory 统一映射入查看器条目
// 文档 §15.1: StoryPlayerHandle 封装 AVPlayer, ets/ui 不直引 RawAVPlayer/@kit.MediaKit
import { MediaStore, StoryPlayerHandle, rs, StoriesStore, StoryPlaybackStopper, TDLibService, TGStory, TGStoryContentType } from '@tgoh/core';
import { ChatFacade } from '@tgoh/core';
import { MediaPlayer } from '@tgoh/video'; // R54 D3: 故事起播前停聊天媒体播放器 (双播放器互斥); R64-V3 迁 @tgoh/video
import { MediaViewerSession } from '@tgoh/video'; // v3 契约 §2.2/§2.3: 查看器唯一真源 — isOpen 守卫故事起播/照片计时 (让权, 闭环 #9/#10); R64-V3 迁 @tgoh/video
import { formatCount, toFileUri } from '@tgoh/utils';
// R54 F09: 转发目标会话选择器 — Dialogs 为会话列表 store (快照+load), 与 ForwardPanel 同款订阅
import { Dialogs, TGDialog } from '@tgoh/core';
import { TGVAvatar } from '../../ui/components/TGVAvatar';
import { showConfirmDialog } from '../common/PCConfirmDialog';
import { PCDialogPickList } from '../common/PCDialogPickList';
import { SYM_EYE, SYM_PAPERPLANE, SYM_PLAY, SYM_REPLY, SYM_XMARK } from '../common/PCSymbols';
import { ThemeManager } from '../../ui/theme/ThemeManager'; // R65-G3: 弹窗色走主题令牌 (深色适配)
// R55 F05: 查看者明细面板 (fix-04 并行新建; 契约见 StoryViewersPanel.ets:58-66 — 自取数据 +
// @Event onClose 通知宿主收起, 宿主仅传 storyId/chatId 挂载到覆盖层)
import { StoryViewersPanel } from './StoryViewersPanel';

/** 故事视频舞台尺寸 (坑 #10) — contain 布局计算结果 (宽/高 vp, 最小边 ≥1vp; ArkTS 禁内联对象字面量类型) */
interface StoryStageSize {
  w: number;
  h: number;
}

/** 照片故事定长展示时长 (秒; PC/安卓同款 5s) */
const PHOTO_DURATION: number = 5;
/** 故事有效期 (秒; TDLib story 无显式过期字段, date+24h, 安卓 EXPIRE_AFTER=1天同语义) */
const STORY_TTL_SECONDS: number = 86400;
/** 故事快速反应行 emoji 集 (对齐 Telegram 默认反应集头部; 点击已选同款 = 取消反应, 安卓 likeStory 同语义) */
const STORY_QUICK_REACTIONS: string[] = ['❤️', '👍', '🔥', '🥰', '👏', '😄'];
/** 下滑关闭阈值 (vp) / 松手速度阈值 (vp/s) */
const CLOSE_DRAG_THRESHOLD: number = 120;
const CLOSE_VELOCITY_THRESHOLD: number = 900;
/** XComponent surface id 实例唯一后缀计数器 (F25 CallScreen 同款: 模块级自增, 见
 *  CallScreen.ets:38-41 — XComponent id 需全 UI 唯一; R1 合并后故事查看器仅在 MainWindow
 *  窗口根单 Cover 挂载 (故事/媒体互斥, 同一时刻至多一个实例), 已无 DialogsScreen 覆盖层 +
 *  个人页故事环双宿主并存, 但 XComponent id 仍须全 UI 唯一 (与查看器视频 surface/通话
 *  surface 同窗并存), 自增序号拼入 id (xcIdSuffix) 防冲突) */
let storyXcSeq: number = 0;

/** 查看器条目 (列表/交互代理映射自 StoriesStore 的 TGStory, 字段语义一一对应:
 *  chatId←posterChatId, storyId←id, kind←contentType, photoFileId/videoFileId←media.fileId,
 *  thumbFileId←media.thumbFileId, duration←videoDuration, isAnimation←isAnimation,
 *  caption←caption, date←date, expires←expireDate, viewsCount←interaction.viewCount,
 *  isSeen←!isUnread; title/avatarUrl 由调用方按会话/用户解析) */
export interface StoryViewItem {
  /** storyFullId.poster_chat_id (TDLib int53; 定位/openStory/closeStory 载荷) */
  chatId: number;
  /** story.id (int32, poster_chat 内唯一) */
  storyId: number;
  /** 内容类型: photo / video / unsupported (含直播故事与未知类型) */
  kind: 'photo' | 'video' | 'unsupported';
  /** 主体 TDLib file.id (照片=最大尺寸 / 视频=storyVideo.video.file; 0=未知, 查看器 getStory 补全) */
  photoFileId?: number;
  videoFileId?: number;
  /** 视频封面/照片缩略图 TDLib file.id (0=无) */
  thumbFileId?: number;
  /** 视频时长 (秒; 照片=0) */
  duration?: number;
  /** storyVideo.is_animation (动图: 循环播放, 首轮完成即上报已读) */
  isAnimation?: boolean;
  caption: string;
  /** story.date (Unix 秒) */
  date: number;
  /** 过期时间戳 (Unix 秒; 缺省 date+24h) */
  expires?: number;
  /** story.interaction_info.view_count (顶部/底部展示, 0 不显示) */
  viewsCount: number;
  /** 是否已读 (列表侧 !isUnread; 未读时头部头像描边高亮) */
  isSeen: boolean;
  /** 发布者显示名 (会话标题/用户名) */
  title: string;
  /** 发布者头像 (http/资源路径/空=首字母占位) */
  avatarUrl: string;
  /** 本人故事可删除 (TDLib story.can_be_deleted; getStory 补全后有效, 列表侧摘要为 undefined) */
  canBeDeleted?: boolean;
  /** 本人故事可编辑 (TDLib story.can_be_edited; 未过期/非编辑中; getStory 补全后有效) */
  canBeEdited?: boolean;
  /** 当前用户所选反应 (story.chosen_reaction_type; ''=未选; 自定义反应时 emoji 空、见 customId) */
  chosenReaction?: string;
  /** 已选反应是否为自定义 (reactionTypeCustomEmoji; 快速反应行仅普通 emoji, 自定义显示为已选态) */
  chosenReactionIsCustom?: boolean;
  /** 已选自定义反应 id (int64 以 string 传防精度丢失; ''=非自定义) */
  chosenReactionCustomId?: string;
  /** story.interaction_info.reaction_count (反应总数; 快速反应行尾部计数展示) */
  reactionCount?: number;
  /** 本人故事可转发 (TDLib story.can_be_forwarded; getStory 补全后有效, ⋯ 菜单「转发」门控) */
  canBeForwarded?: boolean;
  /** 已发布到会话主页 (TDLib story.is_posted_to_chat_page; 「置顶到资料页」当前态) */
  isPostedToChatPage?: boolean;
  /** 可切换置顶态 (TDLib story.can_toggle_is_posted_to_chat_page; 仅本人故事, ⋯ 菜单
   *  「置顶/取消置顶」门控 — R54 F09) */
  canToggleIsPostedToChatPage?: boolean;
  /** 本人故事可查查看者列表 (TDLib story.can_get_interactions; getStoryViewers 仅当前用户
   *  自己发布的故事可查 (tl:13620), ⋯ 菜单「查看者」入口门控 — R55 F05; getStory 补全后
   *  有效, 列表侧摘要为 undefined) */
  canGetInteractions?: boolean;
}

/** 故事举报补充说明弹窗参数 (单对象收敛: @Builder 按引用传递要求恰好一个参数, 对齐 ReportFlow 弹窗模式) */
class StoryReportTextParams {
  isOptional: boolean = false;
  onSubmit: (text: string) => void = () => {};
  onCancel: () => void = () => {};
}

/** 故事说明编辑弹窗参数 (R34 FIX-S5; 同 StoryReportTextParams 单对象收敛模式) */
class StoryEditCaptionParams {
  onSubmit: (text: string) => void = () => {};
  onCancel: () => void = () => {};
}

/** XComponent surface 生命周期控制器 (范式同 MediaViewer.ViewerSurfaceController:
 *  ArkTS 禁止重赋值 XComponentController 方法, 官方方式为继承覆盖 onSurfaceCreated)。
 *  回调携带故事键 (chatId_storyId) 而非下标: 删除条目键平移后, 迟到的 onSurfaceCreated
 *  由查看器按故事键解析当前位自愈落位 (旧下标回调会写错位置/越界); 已删除故事键查无 → 丢弃。
 *  控制器在 XComponent 创建时绑定, 同一实例 onSurfaceCreated 只触发一次 (ForEach 按业务键
 *  复用组件实例, 见 removeStoryItem 注释) */
class StoryXcController extends XComponentController {
  private key: string = '';
  private cb: ((key: string, surfaceId: string) => void) | undefined = undefined;

  init(key: string, cb: (key: string, surfaceId: string) => void): void {
    this.key = key;
    this.cb = cb;
  }

  onSurfaceCreated(surfaceId: string): void {
    if (this.cb !== undefined && this.key.length > 0) {
      this.cb(this.key, surfaceId);
    }
  }
}

/** 故事相对时间 (PC 头部「5h」语义; 24h 有效期内的粗略相对时间) */
function storyRelativeTime(ts: number): string {
  if (ts <= 0) return '';
  const diff = Math.floor(Date.now() / 1000) - ts;
  if (diff < 60) return rs('time_just_now', '刚刚');
  if (diff < 3600) return rs('time_min_ago', '%1$d 分钟前', Math.floor(diff / 60));
  if (diff < 86400) return rs('time_hour_ago', '%1$d 小时前', Math.floor(diff / 3600));
  return rs('time_day_ago', '%1$d 天前', Math.floor(diff / 86400));
}

/**
 * 故事全屏查看器。使用方式: 调用方在覆盖层中构造本组件 (items=按序条目快照,
 * startIndex=打开的故事下标), 关闭经 onClose 回调通知上层移除。
 */
@ComponentV2
export struct StoryViewer {

  /** 构造入参: 查看器条目 (会话内按序; 快照语义, 查看器会话内不变) */
  @Param items: StoryViewItem[] = [];

  /** 打开时的初始故事下标 */
  @Param startIndex: number = 0;
  /** 关闭回调 (覆盖层移除本组件) */
  @Param onClose: () => void = () => {};
  /** R49 F47: 查看器内反应入口 (交互代理接管模式接入; 传入时头部❤/反应chip上抛, 隐藏内置
   *  快速反应行; 未传 = 查看器内置快速反应行直调 StoriesStore.setReaction — 34-3 内置条同款双模式) */
  onReact?: (item: StoryViewItem) => void;
  /** 34-3 (R35 FIX-A2): 回复/评论入口 — 交互代理接管时传入 (点击上抛, 内置回复条隐藏);
   *  未传 = 查看器内置回复输入条, 头部/底部回复 chip 点击聚焦输入条 */
  onReply?: (item: StoryViewItem) => void;

  /** 会话内条目副本 (@Local 化: getStory 补全后局部替换触发重渲染) */
  @Local viewItems: StoryViewItem[] = [];
  @Local curIndex: number = 0;
  /** 各条进度 (0~1; 照片=5s 计时, 视频=播放位置/时长) */
  @Local progress: number[] = [];
  /** 主体媒体本地路径 (''=未就绪) */
  @Local mediaPaths: string[] = [];
  /** 缩略图本地路径 (视频封面/加载占位) */
  @Local thumbPaths: string[] = [];
  @Local mediaReady: boolean[] = [];
  @Local mediaError: boolean[] = [];
  /** 视频是否已起播 (起播后隐藏封面缩略图) */
  @Local videoStarted: boolean[] = [];
  @Local videoPlayingState: boolean[] = [];
  /** XComponent 纵横比 (按 AVPlayer.width/height 校正; 默认 16:9) */
  @Local videoAspect: number[] = [];
  /** 查看器视口实测尺寸 (根 Stack onAreaChange 回填, vp; 0=未就绪 — MediaViewer B3 同款;
   *  视频舞台数值尺寸计算用 (坑 #10), @Local 化触发尺寸重算) */
  @Local storyViewW: number = 0;
  @Local storyViewH: number = 0;
  /** 下滑关闭拖动位移 (vp; 0=未拖动) */
  @Local dragDy: number = 0;
  /** caption 是否展开 */
  @Local captionExpanded: boolean = false;
  /** 手动暂停 (点击中间区切换) */
  @Local paused: boolean = false;
  @Local longPressing: boolean = false;
  /** 34-3 (R35 FIX-A2): 回复输入条内容 (发送成功后清空; 未传 onReply 时内置输入条在用) */
  @Local replyText: string = '';
  /** 回复发送中 (防连点; 失败 toast 提示后复位) */
  @Local replySending: boolean = false;
  /** R49 F47: 快速反应行点击弹跳动画运行 emoji (''=无; getUIContext().animateTo 驱动 scale 1→1.25→1) */
  @Local reactBounceEmoji: string = '';
  /** 弹跳回缩定时器 (teardown 清理, 防查看器销毁后回调) */
  private reactTimer: number = -1;

  private swiperCtl: SwiperController = new SwiperController();
  /** 本实例 XComponent id 唯一后缀 (aboutToAppear 取模块级自增序号; R1 合并后仅 MainWindow
   *  根 Cover 单实例挂载, 但 id 仍须全 UI 唯一 — 与查看器视频/通话 surface 同窗并存,
   *  F25 同款, 见模块级 storyXcSeq 注释) */
  @Local xcIdSuffix: string = '';
  private xcControllers: StoryXcController[] = [];
  /** 条目 surface (idx → surfaceId; 无需 @State, 播放为命令式驱动) */
  private surfaces: Map<number, string> = new Map();
  /** AVPlayer 实例池 (idx → StoryPlayerHandle; 保留当前+下一项, 其余释放)。
   *  独立场景例外 (REFERENCE §4.2 ④ 显式例外 — 故事全屏查看器): 故事全屏连续浏览按 PC
   *  preloadNext 语义预加载下一项, 池内视频 AVPlayer 至多 2 个 (当前+下一项), 与聊天单例
   *  视频播放器 (起播前已 stop, R54 D3) 并存时全局 ≤3; 滑动经 evictPlayers 收缩, 查看器
   *  关闭/销毁经 teardown 全量 release (StoryPlayerHandle.release 幂等, 含关 fd) —
   *  关闭即释放 */
  private videoPool: Map<number, StoryPlayerHandle> = new Map();
  /** 已上报已读 (chatId_storyId 幂等集) */
  private reportedRead: Set<string> = new Set();
  /** 完整观看标记 (照片计时完成/视频 completed/动图首轮完成; 关闭时补报) */
  private viewedFlags: boolean[] = [];
  /** 照片计时器 */
  private photoTimer: number = -1;
  private photoIdx: number = -1;
  /** 照片已流逝秒数结转值 (暂停/恢复时承载; 运行中实时值 = 结转值 + (now-photoStartTs) 差值) */
  private photoElapsed: number = 0;
  /** 照片计时基准时间戳 (startPhotoTimer 启动时记录; 进度按 Date.now() 差值计算, 见 photoElapsedNow) */
  private photoStartTs: number = 0;
  /** 媒体加载令牌 (防异步竞态: 过期完成不落地) */
  private mediaTokens: number[] = [];
  /** 视频播放器代际 (每次 ensureVideoPlayer 创建尝试 +1; 回调闭包捕获创建时代际, 到达时
   *  比对 — 创建在途期间切条/重建后, 旧实例迟到回调 (onReady/onTime/onCompleted/onError)
   *  全部失效, 防归零后的进度条被旧值填回 / 误跳下一张 / 误报错误; StoryPlayerSink 层
   *  release 也会卸载事件, 此为 UI 侧兜底) */
  private playerGens: number[] = [];
  /** 失败/过期自动跳过定时器 */
  private autoSkipTimer: number = -1;
  /** 激活去重 (Swiper onChange 与程序跳转双路径合一) */
  private lastActivated: number = -1;
  private destroyed: boolean = false;
  /** 拖动中 (暂停播放, 松开恢复) */
  private dragging: boolean = false;
  /** 举报向导进行中 (防连点; 向导启动暂停播放, 终态 (成功/失败/弹窗关闭) 恢复) */
  private storyReportBusy: boolean = false;
  /** 举报补充说明弹窗输入框内容 (开窗前复位, 关闭后清空; 与 ReportFlow 弹窗同范式) */
  private storyReportInput: string = '';
  /** 举报补充说明弹窗 id (一次仅一个; openCustomDialog 异步返回后写入, 供关闭) */
  private storyReportDialogId: number = 0;
  /** 编辑弹窗输入框内容 (开窗前以当前 caption 预填, 与举报补充说明弹窗同范式) */
  private storyEditInput: string = '';
  /** 编辑弹窗 id (一次仅一个; openCustomDialog 异步返回后写入, 供关闭) */
  private storyEditDialogId: number = 0;
  /** 编辑保存中 (防重复提交) */
  private storyEditBusy: boolean = false;
  /** ⋯ 菜单补全中 (R55 fix-58: openStoryMenu 异步补全门控数据期间防连点/重入) */
  private storyMenuBusy: boolean = false;

  // ===== R54 F09: 转发目标会话选择器 (转发到会话 = sendMessage + inputMessageStory) =====
  /** 转发选择器覆盖层显隐 */
  @Local showForwardPicker: boolean = false;
  /** 会话候选列表 (Dialogs store 快照; 订阅 onChanged 增量刷新, ForwardPanel 同款) */
  @Local forwardDialogs: TGDialog[] = [];
  /** 转发进行中 (防连点重复转发) */
  @Local forwardBusy: boolean = false;
  /** Dialogs 变更回调 (引用去重: Dialogs.sort 每次返回新 slice, 同引用跳过) */
  private forwardDialogsCb: (dialogs: TGDialog[]) => void = (dialogs: TGDialog[]) => {
    if (dialogs === this.forwardDialogs) return;
    this.forwardDialogs = dialogs;
  };

  // ===== v3 契约 §2.3 (查看器/单例让权): 媒体查看器打开即停故事 =====
  /** 查看器冲突停播回调 — StoriesStore.onViewerOpenStop 注册 (StoriesStore.ets:366-395:
   *  MediaViewerSession.isOpen 上升沿扇出一次; 查看器关闭不自动续播, 契约 §2.3 边界)。
   *  实现 = pauseCurrent 语义 (照片停表结转 + 当前视频 pause); destroyed 守卫防
   *  aboutToDisappear 退订前最后一拍轮询误触发。稳定箭头函数字段 (Set 去重/退订需
   *  同一引用, 同 forwardDialogsCb 范式 — 禁直传 this.pauseCurrent 方法引用) */
  private viewerOpenStopCb: StoryPlaybackStopper = (): void => {
    if (this.destroyed) return;
    // 与 playVideoWhenReady/startPhotoTimer 的 isOpen 阻塞分支同语义 (闭环 #9/#10):
    // 查看器打开停播后置 paused=true 标记「待用户手势恢复」— 只 pauseCurrent 不置位时,
    // 查看器关闭后中心点击首击走暂停分支空操作 (播放键已亮却要点两次才恢复)
    this.paused = true;
    this.pauseCurrent();
  };

  // ===== R55 F05: 查看者明细面板 (fix-04 StoryViewersPanel 弹层; 仅本人故事 ⋯ 菜单入口) =====
  /** 查看者面板覆盖层显隐 (打开暂停播放, 关闭恢复 — 浏览型表面, 与转发选择器 (快速动作
   *  不暂停) 区分, 参照举报向导暂停/恢复约定; 与 forward picker 覆盖层互斥: 同一 Stack
   *  顶层, 面板块在其后渲染 z 序更高) */
  @Local showViewersPanel: boolean = false;
  /** 面板目标故事 id (openStoryViewers 打开时快照 curItem; @Local 化驱动面板构造参数) */
  @Local viewersStoryId: number = 0;
  /** 面板目标故事发布者会话 id (契约入参, 同上快照) */
  @Local viewersChatId: number = 0;

  /** 全屏故事图解码上限宽 (vp): 显示尺寸 2x — display 屏幕 vp 尺寸 ×2 (sourceSize 官方语义:
   *  解码分辨率上限, 超限等比缩放; 全屏查看器显示尺寸=屏幕, 2x 覆盖高密度屏), 异常兜底 2048 */
  private storyCapW(): number {
    try {
      const d = display.getDefaultDisplaySync();
      return Math.round((d.width / Math.max(d.densityPixels, 1)) * 2);
    } catch (e) {
      return 2048;
    }
  }

  /** 全屏故事图解码上限高 (vp), 同 storyCapW 语义 */
  private storyCapH(): number {
    try {
      const d = display.getDefaultDisplaySync();
      return Math.round((d.height / Math.max(d.densityPixels, 1)) * 2);
    } catch (e) {
      return 2048;
    }
  }

  aboutToAppear(): void {
    // F25 同款: 生成实例唯一 surface id 后缀 (XComponent id 须全 UI 唯一 — 与查看器视频/
    // 通话 surface 同窗并存; R1 合并后仅 MainWindow 根 Cover 单实例, 自增仍防跨会话残留,
    // 参照 CallScreen.ets:194-196 模块级自增写法)
    storyXcSeq++;
    this.xcIdSuffix = String(storyXcSeq);
    this.viewItems = this.items.slice();
    const n = this.viewItems.length;
    this.progress = new Array<number>(n).fill(0);
    this.mediaPaths = new Array<string>(n).fill('');
    this.thumbPaths = new Array<string>(n).fill('');
    this.mediaReady = new Array<boolean>(n).fill(false);
    this.mediaError = new Array<boolean>(n).fill(false);
    this.videoStarted = new Array<boolean>(n).fill(false);
    this.videoPlayingState = new Array<boolean>(n).fill(false);
    this.videoAspect = new Array<number>(n).fill(16 / 9);
    this.viewedFlags = new Array<boolean>(n).fill(false);
    this.mediaTokens = new Array<number>(n).fill(0);
    this.playerGens = new Array<number>(n).fill(0);
    this.xcControllers = new Array<StoryXcController>(n);
    for (let i = 0; i < n; i++) {
      const c = new StoryXcController();
      c.init(this.storyKey(i), (key: string, sid: string) => {
        this.onSurfaceReady(key, sid);
      });
      this.xcControllers[i] = c;
    }
    if (n > 0) {
      this.curIndex = Math.max(0, Math.min(this.startIndex, n - 1));
      this.activate(this.curIndex);
    }
    Dialogs.getInstance().onChanged(this.forwardDialogsCb);
    // v3 契约 §2.3: 媒体查看器打开停故事 — 与 onChanged 同生命周期 (aboutToDisappear 退订);
    // R1 合并后查看器单 Cover 承载 (故事/媒体互斥, 同一时刻至多一个查看器实例), 订阅幂等
    StoriesStore.getInstance().onViewerOpenStop(this.viewerOpenStopCb);
  }

  aboutToDisappear(): void {
    this.teardown();
    Dialogs.getInstance().removeListener(this.forwardDialogsCb);
    // v3 契约 §2.3: 退订冲突停播回调 (与 onChanged 退订同生命周期; 幂等, 未注册时 delete 静默)
    StoriesStore.getInstance().removeViewerOpenStop(this.viewerOpenStopCb);
  }

  // ==================== 播放状态机 ====================

  /** 切换当前故事: 暂停旧条目 → 收缩实例池 (保留当前+下一项) → 起新条目媒体链路 */
  private activate(idx: number): void {
    if (idx === this.lastActivated || idx < 0 || idx >= this.viewItems.length) return;
    this.pauseCurrent();
    this.evictPlayers(idx);
    this.lastActivated = idx;
    this.curIndex = idx;
    // 切条即起播 (「每条从头播」语义, 见 ensureVideoPlayer 池内复用分支): 清除查看器冲突
    // 停播/手动暂停残留的 paused, 防下一条被旧标志阻塞不出声 (查看器关闭后滑动浏览恢复自动播放)
    this.paused = false;
    this.progress[idx] = 0;
    if (this.videoStarted[idx] && !this.videoPool.has(idx)) {
      // 回退/重建场景: 播放器不在池 (前进时被收缩), 重建期间恢复封面显示, 防黑帧
      this.videoStarted[idx] = false;
    }
    const item = this.viewItems[idx];
    if (item === undefined || item.kind === 'unsupported' || this.isExpired(item)) {
      // 过期/不支持: 短暂占位后自动跳过
      this.scheduleAutoSkip(idx, 150);
      return;
    }
    this.ensureMedia(idx);
    // 预加载下一项 (下载媒体; 视频项额外 prepare 播放器 — 参照 PC preloadNext)
    if (idx + 1 < this.viewItems.length) {
      this.ensureMedia(idx + 1);
    }
  }

  private isExpired(item: StoryViewItem): boolean {
    const exp = item.expires !== undefined ? item.expires : (item.date > 0 ? item.date + STORY_TTL_SECONDS : 0);
    return exp > 0 && Date.now() / 1000 > exp;
  }

  /** 条目媒体就绪链路: 缩略图 → 主体下载 (MediaStore 队列) → 照片起计时 / 视频建播放器。
   *  异步恢复点带「条目仍在原位」守卫 (令牌 + 业务键双校验): 删除/移动并发时位置漂移,
   *  在途完成一律丢弃 — 由 activate 按新位重建; 防相邻条目的媒体/播放器落错位
   *  (令牌为逐位计数, splice 后跨位可能撞号, 业务键校验兜底) */
  private async ensureMedia(idx: number): Promise<void> {
    const item = this.viewItems[idx];
    if (item === undefined || this.destroyed) return;
    const key = this.storyKey(idx);
    const token = ++this.mediaTokens[idx];
    try {
      if (item.kind === 'video' && (item.thumbFileId ?? 0) > 0 && this.thumbPaths[idx].length === 0) {
        const tp = await MediaStore.getInstance().download(item.thumbFileId ?? 0, 3);
        if (this.mediaTokens[idx] === token && !this.destroyed && this.idxByStoryKey(key) === idx) {
          this.thumbPaths[idx] = tp;
        }
      }
      let fileId = item.kind === 'video' ? (item.videoFileId ?? 0) : (item.photoFileId ?? 0);
      if (fileId <= 0) {
        // 列表侧仅有 storyInfo 摘要: getStory 补全内容 (td_api.h:52909 → story)
        const full = await this.fetchStoryContent(item);
        if (full !== null && this.idxByStoryKey(key) === idx) {
          this.updateItem(idx, full);
        }
        if (this.idxByStoryKey(key) !== idx || this.mediaTokens[idx] !== token) return;
        const it2 = this.viewItems[idx];
        if (it2 === undefined || it2.kind === 'unsupported') {
          if (idx === this.curIndex) this.scheduleAutoSkip(idx, 150);
          return;
        }
        fileId = it2.kind === 'video' ? (it2.videoFileId ?? 0) : (it2.photoFileId ?? 0);
      }
      if (fileId <= 0) return;
      const path = await MediaStore.getInstance().download(fileId, 2);
      if (this.mediaTokens[idx] !== token || this.destroyed || this.idxByStoryKey(key) !== idx) return;
      this.mediaPaths[idx] = path;
      this.mediaReady[idx] = true;
      if (idx === this.curIndex) {
        const cur = this.viewItems[idx];
        if (cur !== undefined && cur.kind === 'photo') {
          this.startPhotoTimer(idx, 0);
        } else if (cur !== undefined && cur.kind === 'video') {
          await this.ensureVideoPlayer(idx, path);
        }
      } else if (idx === this.curIndex + 1) {
        // 预加载下一项: 媒体已下载 → 提前 create+prepare 播放器 (参照 PC preloadNext,
        // 切换瞬间直接绑定 surface 起播, 免去 prepare 延迟)
        const next = this.viewItems[idx];
        if (next !== undefined && next.kind === 'video') {
          await this.ensureVideoPlayer(idx, path);
        }
      }
    } catch (e) {
      if (this.mediaTokens[idx] === token && !this.destroyed && this.idxByStoryKey(key) === idx) {
        this.mediaError[idx] = true;
        if (idx === this.curIndex) this.scheduleAutoSkip(idx, 5000);
      }
    }
  }

  /** 摘要条目媒体补全 (R34 FIX-S2: 经 StoriesStore.fetchStory 取数 — getStory 载荷
   *  td_api.h:52909 → story; store 内代际守卫 + 在途 Promise 复用, 查看器不直连 TDLib) */
  private async fetchStoryContent(item: StoryViewItem): Promise<StoryViewItem | null> {
    try {
      const st = await StoriesStore.getInstance().fetchStory(item.chatId, item.storyId);
      if (st === undefined) return null;
      return StoryViewer.mapStory(st, item);
    } catch (e) {
      return null;
    }
  }

  /** TGStory (StoriesStore 缓存模型) → StoryViewItem 媒体字段。单一映射点, 查看器
   *  fetchStoryContent 与 DialogsScreen 打开流 (缓存直开) 共用; storyContentPhoto/Video
   *  判别 (td_api.h:32905/32922), Live/Unsupported 保持 unsupported 由查看器占位+跳过 */
  static mapStory(st: TGStory, base: StoryViewItem): StoryViewItem {
    const out: StoryViewItem = {
      chatId: base.chatId,
      storyId: base.storyId,
      kind: 'unsupported',
      caption: st.caption,
      date: st.date,
      expires: st.expireDate > 0 ? st.expireDate : undefined,
      viewsCount: st.interaction.viewCount,
      isSeen: !st.isUnread,
      title: base.title,
      avatarUrl: base.avatarUrl,
      photoFileId: base.photoFileId,
      videoFileId: base.videoFileId,
      thumbFileId: base.thumbFileId,
      duration: st.videoDuration,
      isAnimation: st.isAnimation,
      canBeDeleted: st.canBeDeleted,
      canBeEdited: st.canBeEdited,
      canBeForwarded: st.canBeForwarded,
      isPostedToChatPage: st.isPostedToChatPage,
      canToggleIsPostedToChatPage: st.canToggleIsPostedToChatPage,
      canGetInteractions: st.canGetInteractions,
      chosenReaction: st.interaction.chosenReaction,
      chosenReactionIsCustom: st.interaction.chosenReactionIsCustom,
      chosenReactionCustomId: st.interaction.chosenReactionCustomId,
      reactionCount: st.interaction.reactionCount,
    };
    const m = st.media;
    if (m.thumbFileId > 0) out.thumbFileId = m.thumbFileId;
    if (st.contentType === TGStoryContentType.Photo && m.fileId > 0) {
      out.kind = 'photo';
      out.photoFileId = m.fileId;
    } else if (st.contentType === TGStoryContentType.Video && m.fileId > 0) {
      out.kind = 'video';
      out.videoFileId = m.fileId;
    }
    return out;
  }

  private updateItem(idx: number, item: StoryViewItem): void {
    const arr = this.viewItems.slice();
    arr[idx] = item;
    this.viewItems = arr;
  }

  /** 视频播放器池: 创建/准备 (无 surface 亦可 prepare; surface 就绪后绑定播放)。
   *  代际守卫: 创建尝试前 playerGens[idx]+1, 回调与落池均比对 — 创建在途期间切条/重建后,
   *  旧实例 (gen 过期) 的迟到回调与落池全部丢弃; 池内已有播放器 (预加载提前 create / 回退
   *  保留) 时不再重建, 由本函数兜底起播。落池另带业务键守卫 (gen 为逐位计数, 删除 splice
   *  后跨位可能撞号, 键校验兜底 — 条目移动/删除后在途实例一律释放, 由 activate 按新位重建) */
  private async ensureVideoPlayer(idx: number, path: string): Promise<void> {
    if (this.destroyed) return;
    if (this.videoPool.has(idx)) {
      // 池内已有播放器 (预加载提前 create / 回退场景保留, onReady 起播守卫在非当前时跳过):
      // 当前项进度已归零, 复位到开头从头起播, 与「每条从头播」语义一致 (防回切后停在旧位置
      // 只出暂停浮层不起播 — 进度条归零但播放器停留在旧进度的竞态)
      if (idx === this.curIndex) {
        const hp = this.videoPool.get(idx);
        if (hp !== undefined) hp.seekToStart();
        this.playVideoWhenReady(idx);
      }
      return;
    }
    const gen = ++this.playerGens[idx];
    const key = this.storyKey(idx);
    try {
      const p = await StoryPlayerHandle.create(path, {
        onReady: () => {
          if (this.destroyed || this.playerGens[idx] !== gen) return;
          const pr = this.videoPool.get(idx);
          if (pr !== undefined && pr.aspect > 0) {
            this.videoAspect[idx] = pr.aspect;
          }
          if (idx === this.curIndex) this.playVideoWhenReady(idx);
        },
        onPlaying: () => {
          if (this.destroyed || this.playerGens[idx] !== gen) return;
          if (idx === this.curIndex) this.setVideoPlaying(idx, true);
        },
        onPaused: () => {
          if (this.destroyed || this.playerGens[idx] !== gen) return;
          if (idx === this.curIndex) this.setVideoPlaying(idx, false);
        },
        onTime: (ms: number) => {
          if (this.destroyed || this.playerGens[idx] !== gen) return;
          this.onVideoTime(idx, ms);
        },
        onCompleted: () => {
          if (this.destroyed || this.playerGens[idx] !== gen) return;
          this.onVideoCompleted(idx);
        },
        onError: () => {
          if (this.destroyed || this.playerGens[idx] !== gen) return;
          this.onVideoError(idx);
        },
      });
      if (this.destroyed || this.playerGens[idx] !== gen || this.idxByStoryKey(key) !== idx
        || (idx !== this.curIndex && idx !== this.curIndex + 1)) {
        // 创建在途期间已切条/已重建/条目已移动/已被 evictPlayers 收缩 (非当前/下一项):
        // 丢弃过期播放器, 不落池 — 守住「池 ≤2 (当前+下一项)」不变量: 快速连滑时
        // 在途创建迟到落池会把池撑到 3+ 个 (旧实例仅占 AVPlayer/fd 资源, 无播放语义)
        p.release();
        return;
      }
      if (!p.prepared) {
        // 创建/准备失败 (create 内部已释放并触发 onError → 降级跳过), 不放入池,
        // 否则 retryMedia 因 has(idx) 短路无法重建
        return;
      }
      this.videoPool.set(idx, p);
      // onReady 在 create 返回 (落池) 前触发 — stateChange 事件先于 prepare() promise 决议,
      // onReady 内 videoPool.get(idx) 恒 undefined, aspect 校正无法经该分支落地; 在此确定性
      // 捕获 (坑 #10 舞台 contain 尺寸依赖正确宽高比; 与 onReady 分支同值, 幂等)
      if (p.aspect > 0) this.videoAspect[idx] = p.aspect;
      if (idx === this.curIndex) this.playVideoWhenReady(idx);
    } catch (e) {
      if (this.playerGens[idx] === gen && this.idxByStoryKey(key) === idx && idx === this.curIndex) {
        this.scheduleAutoSkip(idx, 2000);
      }
    }
  }

  /** 视频可播判定: 当前项 + 播放器 prepared + surface 就绪 → 绑定 surface 起播 */
  private playVideoWhenReady(idx: number): void {
    if (MediaViewerSession.getInstance().isOpen) {
      // v3 契约 §2.3 (闭环 #9): 查看器打开期间在途就绪 (下载完成/onReady/surface 迟到) 一律
      // 不起播 — 与 viewerOpenStopCb→pauseCurrent 同语义: 查看器关闭不自动续播; 标记待用户
      // 手势恢复 (中心点击 resumeCurrent 时 isOpen 已翻 false, 正常起播)
      this.paused = true;
      return;
    }
    if (this.destroyed || idx !== this.curIndex || this.dragging || this.longPressing || this.paused) return;
    const item = this.viewItems[idx];
    if (item === undefined || item.kind !== 'video' || this.mediaError[idx]) return;
    const p = this.videoPool.get(idx);
    const sid = this.surfaces.get(idx);
    if (p === undefined || !p.prepared || sid === undefined || sid.length === 0) return;
    if (this.videoPlayingState[idx]) return;
    // R54 D3: 故事起播前停掉聊天媒体播放器 — 故事播放器与 MediaPlayer 单例互不感知,
    // 不停止则聊天语音/视频与故事视频双音并发 (MediaPlayer.stop 幂等, 无播放时 no-op)
    MediaPlayer.getInstance().stop().catch(() => {});
    p.bindSurface(sid);
    p.play();
  }

  private onVideoTime(idx: number, ms: number): void {
    if (idx !== this.curIndex || this.destroyed) return;
    const p = this.videoPool.get(idx);
    const durMs = p !== undefined && p.durationMs > 0 ? p.durationMs : ((this.viewItems[idx]?.duration ?? 0) * 1000);
    if (durMs > 0) {
      this.progress[idx] = Math.min(1, ms / durMs);
    }
  }

  /** 视频播完: 动图循环 (首轮完成即上报已读) / 普通视频 → 已读 + 下一张 */
  private onVideoCompleted(idx: number): void {
    if (idx !== this.curIndex) return;
    const item = this.viewItems[idx];
    if (item === undefined) return;
    this.setVideoPlaying(idx, false);
    this.viewedFlags[idx] = true;
    this.reportRead(idx);
    if (item.isAnimation === true) {
      // 动图循环: seek(0)+play 从头重播 (MediaPlayer GIF 循环同款), 进度条重走一轮
      const p = this.videoPool.get(idx);
      if (p !== undefined) {
        p.seekToStart();
        p.play();
        this.progress[idx] = 0;
      }
    } else {
      this.advanceOrClose();
    }
  }

  private onVideoError(idx: number): void {
    if (this.destroyed) return;
    this.mediaError[idx] = true;
    this.setVideoPlaying(idx, false);
    if (idx === this.curIndex) this.scheduleAutoSkip(idx, 2000);
  }

  /** 条目故事键 (chatId_storyId; 与 ForEach keyGenerator / StoryXcController 同源,
   *  surface 回调定位用) */
  private storyKey(idx: number): string {
    const it = this.viewItems[idx];
    return it !== undefined ? it.chatId + '_' + it.storyId : '';
  }

  /** 故事键 → 条目当前下标 (-1=条目已不在列表; 删除 splice 后位置漂移, 异步恢复点以
   *  键比对当前位, 防过期回调/在途下载落错位) */
  private idxByStoryKey(key: string): number {
    return this.viewItems.findIndex((v: StoryViewItem): boolean => (v.chatId + '_' + v.storyId) === key);
  }

  /** XComponent surface 就绪回调 (故事键定位): 迟到回调按故事键解析当前下标 — 删除键平移
   *  后仍落位正确条目, 不写错/越界位置; 已删除故事键查无 → 丢弃 (防旧 surfaceId 覆盖新
   *  条目映射导致画面错乱/黑屏) */
  private onSurfaceReady(key: string, surfaceId: string): void {
    if (this.destroyed) return;
    const idx = this.idxByStoryKey(key);
    if (idx < 0) return;
    this.surfaces.set(idx, surfaceId);
    if (idx === this.curIndex) this.playVideoWhenReady(idx);
  }

  private setVideoPlaying(idx: number, playing: boolean): void {
    if (this.videoPlayingState[idx] === playing) return;
    const a = this.videoPlayingState.slice();
    a[idx] = playing;
    this.videoPlayingState = a;
    if (playing && idx === this.curIndex) {
      this.videoStarted[idx] = true;
    }
  }

  /** 照片定长计时: 5s 展示完成 → 已读 + 下一张。进度按 Date.now() 差值计算 (tick 仅刷新
   *  + 判定完成), 规避 setInterval 节流/后台挂起下 0.1s 累加与实际流逝漂移
   *  (31-pc-call-stories-intro.md:77; 挂起恢复后进度直接跳到真实位置, 不拖尾) */
  private startPhotoTimer(idx: number, elapsed: number): void {
    const viewerOpen: boolean = MediaViewerSession.getInstance().isOpen;
    if (viewerOpen || this.paused) {
      // v3 契约 §2.3 (闭环 #10): 查看器打开期间下载完成不启动照片计时 (照片推进撞查看器视频);
      // 已手动暂停同理 (与 playVideoWhenReady 的 paused 守卫同语义)。isOpen 阻塞时标记待用户
      // 手势恢复 — 查看器关闭不自动续播; mediaReady 已置位, resumeCurrent 时正常起表
      if (viewerOpen) this.paused = true;
      return;
    }
    if (this.photoTimer >= 0) clearInterval(this.photoTimer);
    this.photoIdx = idx;
    this.photoElapsed = elapsed;
    this.photoStartTs = Date.now();
    this.progress[idx] = Math.min(1, elapsed / PHOTO_DURATION);
    this.photoTimer = setInterval(() => {
      this.photoTick();
    }, 100);
  }

  /** 当前照片已流逝秒数 (定时器运行中 = 结转值 + Date.now() 差值; 已停止 = 结转值) */
  private photoElapsedNow(): number {
    if (this.photoTimer < 0) return this.photoElapsed;
    return this.photoElapsed + (Date.now() - this.photoStartTs) / 1000;
  }

  private photoTick(): void {
    if (this.photoTimer < 0 || this.photoIdx < 0 || this.longPressing || this.dragging || this.paused) return;
    const idx = this.photoIdx;
    const p = Math.min(1, this.photoElapsedNow() / PHOTO_DURATION);
    this.progress[idx] = p;
    if (p >= 1) {
      clearInterval(this.photoTimer);
      this.photoTimer = -1;
      this.viewedFlags[idx] = true;
      this.reportRead(idx);
      this.advanceOrClose();
    }
  }

  /** 暂停当前条目 (照片停表 / 视频 pause; 长按与下滑共用) */
  private pauseCurrent(): void {
    if (this.photoTimer >= 0) {
      // 停表前结转真实流逝 (Date.now() 差值), 防暂停瞬间累进进度丢失 — resumeCurrent 以
      // photoElapsed 为基准续走 (旧 0.1s 累加在节流下会在此处丢弃至多 100ms)
      this.photoElapsed = this.photoElapsedNow();
      clearInterval(this.photoTimer);
      this.photoTimer = -1;
    }
    const idx = this.curIndex;
    if (idx < 0) return;
    const p = this.videoPool.get(idx);
    if (p !== undefined && p.playing) {
      p.pause();
    }
    this.setVideoPlaying(idx, false);
  }

  /** 恢复当前条目播放 */
  private resumeCurrent(): void {
    if (this.dragging || this.longPressing || this.destroyed) return;
    const idx = this.curIndex;
    if (idx < 0) return;
    const item = this.viewItems[idx];
    if (item === undefined || item.kind === 'unsupported') return;
    if (item.kind === 'photo') {
      if (this.mediaReady[idx] && this.photoElapsed < PHOTO_DURATION) {
        this.startPhotoTimer(idx, this.photoElapsed);
      }
    } else {
      this.playVideoWhenReady(idx);
    }
  }

  /** 中间区点击: 失败条目=重试; 否则播放/暂停切换 */
  private centerTap(idx: number): void {
    if (idx !== this.curIndex) return;
    if (this.mediaError[idx]) {
      this.retryMedia(idx);
      return;
    }
    if (this.paused) {
      this.paused = false;
      this.resumeCurrent();
    } else {
      this.paused = true;
      this.pauseCurrent();
    }
  }

  private retryMedia(idx: number): void {
    if (idx !== this.curIndex) return;
    const old = this.videoPool.get(idx);
    if (old !== undefined) {
      // 丢弃失败播放器 (含 create 失败残留), 允许重建
      old.release();
      this.videoPool.delete(idx);
    }
    this.mediaError[idx] = false;
    this.ensureMedia(idx);
  }

  // ==================== 已读上报 ====================

  /** openStory 已读上报 (R34 FIX-S2: 经 StoriesStore 转发 TDLib — 载荷 td_api.h:54694
   *  → ok; store 内: 失败不阻塞查看 + 本地已读游标推进, 圆环即时熄灭不依赖回推;
   *  会话内幂等, 播放完成/5s 展示完成时调用) */
  private reportRead(idx: number): void {
    const item = this.viewItems[idx];
    if (item === undefined) return;
    const key = item.chatId + '_' + item.storyId;
    if (this.reportedRead.has(key)) return;
    this.reportedRead.add(key);
    StoriesStore.getInstance().openStory(item.chatId, item.storyId).catch(() => {
      // 上报失败静默 (断网等): 下次打开再报; 不阻塞查看
    });
  }

  // ==================== 故事举报 (39-5 旁支: reportStory 向导) ====================

  /** 举报向导终态收尾: 复位 busy + 恢复播放 (用户手动暂停 (this.paused) 时不强行恢复) */
  private resumeAfterReport(): void {
    this.storyReportBusy = false;
    if (!this.paused) {
      this.resumeCurrent();
    }
  }

  /** 举报当前故事 (reportStory td_api.h:56640-56662: story_poster_chat_id/story_id/
   *  option_id(bytes)/text → ReportStoryResult; 结果三态 td_api.h:28345-28392:
   *  Ok / OptionRequired (title+options) / TextRequired (option_id+is_optional)。
   *  复刻 ReportFlow 四态分派的前三态 — 故事结果类型族 (@type 前缀 reportStoryResult*)
   *  与 reportChat 不同, 由本查看器本地分派 (ReportFlow 归属 commons/core 超出本 FIX 所有权);
   *  消息级 MessagesRequired 态对故事不适用。向导启动暂停播放, 终态恢复) */
  private async reportCurrentStory(): Promise<void> {
    if (this.storyReportBusy) return;
    const it = this.curItem();
    if (it === undefined) return;
    this.storyReportBusy = true;
    this.pauseCurrent();
    try {
      const r = await TDLibService.getInstance().reportStory(it.chatId, it.storyId, '', '');
      await this.dispatchStoryReport(it, r);
    } catch (e) {
      this.resumeAfterReport();
      this.getUIContext().getPromptAction().showToast({ message: rs('report_failed', '举报失败') });
    }
  }

  /** 故事举报结果分派 (Ok → toast; OptionRequired → 原因分页选单; TextRequired → 补充说明弹窗) */
  private async dispatchStoryReport(it: StoryViewItem, r: Record<string, Object>): Promise<void> {
    const t = (r['@type'] as string) ?? '';
    if (t === 'reportStoryResultOk') {
      this.resumeAfterReport();
      this.getUIContext().getPromptAction().showToast({ message: rs('reported', '已举报') });
    } else if (t === 'reportStoryResultOptionRequired') {
      const options = (r['options'] as Object[]) ?? [];
      const labels: string[] = [];
      for (const o of options) {
        labels.push(String((o as Record<string, Object>)['text'] ?? ''));
      }
      if (labels.length === 0) {
        this.resumeAfterReport();
        this.getUIContext().getPromptAction().showToast({ message: rs('report_failed', '举报失败') });
        return;
      }
      this.showStoryOptionsMenu(it, options, labels, String(r['title'] ?? rs('report_reason_title', '选择举报原因')), 0);
    } else if (t === 'reportStoryResultTextRequired') {
      // 补充说明分支 (td_api.h:28377-28390): option_id 为 base64 串直传, is_optional 控制是否必填
      this.openStoryTextDialog(it, String(r['option_id'] ?? ''), (r['is_optional'] as boolean) ?? false);
    } else {
      this.resumeAfterReport();
      this.getUIContext().getPromptAction().showToast({ message: rs('reported', '已举报') });
    }
  }

  /** 故事举报原因分页选单 (showActionMenu 按钮上限 6: 每页 5 项 + '更多…' 翻页, 与 ReportFlow
   *  同范式; 选中后带 option_id 二次提交, 结果递归分派; 取消/关闭恢复播放) */
  private showStoryOptionsMenu(it: StoryViewItem, options: Object[], labels: string[], title: string, pageStart: number): void {
    const maxPerPage: number = 5;
    const pageCount: number = Math.min(labels.length - pageStart, maxPerPage);
    const hasMore: boolean = labels.length - pageStart > maxPerPage;
    const reasonBtns: [promptAction.Button, promptAction.Button?, promptAction.Button?, promptAction.Button?, promptAction.Button?, promptAction.Button?] = [
      { text: labels[pageStart], color: $r('app.color.pc_text') },
      pageCount > 1 ? { text: labels[pageStart + 1], color: $r('app.color.pc_text') } : undefined,
      pageCount > 2 ? { text: labels[pageStart + 2], color: $r('app.color.pc_text') } : undefined,
      pageCount > 3 ? { text: labels[pageStart + 3], color: $r('app.color.pc_text') } : undefined,
      pageCount > 4 ? { text: labels[pageStart + 4], color: $r('app.color.pc_text') } : undefined,
      hasMore ? { text: rs('more_ellipsis', '更多…'), color: $r('app.color.pc_accent') } : undefined
    ];
    this.getUIContext().getPromptAction().showActionMenu({
      title: title,
      buttons: reasonBtns,
    }).then(async (sel: promptAction.ActionMenuSuccessResponse) => {
      if (sel.index >= 0 && sel.index < pageCount) {
        const opt = options[pageStart + sel.index] as Record<string, Object> | undefined;
        if (opt === undefined) return;
        try {
          const r2 = await TDLibService.getInstance().reportStory(it.chatId, it.storyId, String(opt['id'] ?? ''), '');
          await this.dispatchStoryReport(it, r2);
        } catch (e) {
          this.resumeAfterReport();
          this.getUIContext().getPromptAction().showToast({ message: rs('report_failed', '举报失败') });
        }
      } else if (sel.index === 5 && hasMore) {
        // 翻到下一页 (末页无 '更多…' 项)
        this.showStoryOptionsMenu(it, options, labels, title, pageStart + maxPerPage);
      } else {
        // 取消 (index=-1 点外关闭): 恢复播放
        this.resumeAfterReport();
      }
    }).catch(() => {
      this.resumeAfterReport();
    });
  }

  /** 关闭举报补充说明弹窗 (id=0 静默跳过; 关闭后置 0 防重复关闭报错。点遮罩关闭 (autoCancel)
   *  后弹窗已销毁但 id 残留 — 下次打开被新 id 覆盖, 无副作用) */
  private closeStoryReportDialog(): void {
    if (this.storyReportDialogId > 0) {
      try {
        this.getUIContext().getPromptAction().closeCustomDialog(this.storyReportDialogId); // 12+: 同步关闭自定义弹窗
      } catch (e) {
        // 弹窗已销毁/关闭: 静默
      }
      this.storyReportDialogId = 0;
    }
  }

  /** 故事举报补充说明弹窗 (TextRequired 分支; 提交后带 option_id+文本二次提交, 结果递归分派) */
  private openStoryTextDialog(it: StoryViewItem, optionId: string, isOptional: boolean): void {
    this.storyReportInput = '';
    const p = new StoryReportTextParams();
    p.isOptional = isOptional;
    p.onSubmit = (text: string): void => {
      const t = text.trim();
      if (t.length === 0 && !isOptional) {
        this.getUIContext().getPromptAction().showToast({ message: rs('report_text_required', '请输入补充说明') });
        return;  // 必填时留驻弹窗等待输入
      }
      this.closeStoryReportDialog();
      this.submitStoryReportText(it, optionId, t);
    };
    p.onCancel = (): void => {
      this.closeStoryReportDialog();
      this.resumeAfterReport();
    };
    this.getUIContext().getPromptAction().openCustomDialog({ // 12+: 自定义弹窗
      builder: (): void => { this.storyReportTextContent(p) },
      autoCancel: true,
      width: 340,
      cornerRadius: 14,
    }).then((id: number) => {
      this.storyReportDialogId = id;
    }).catch(() => {
      // 打开失败 (极少): 恢复播放
      this.resumeAfterReport();
    });
  }

  /** 携带补充说明二次提交 (reportStory option_id+text, td_api.h:56653) */
  private async submitStoryReportText(it: StoryViewItem, optionId: string, text: string): Promise<void> {
    try {
      const r = await TDLibService.getInstance().reportStory(it.chatId, it.storyId, optionId, text);
      await this.dispatchStoryReport(it, r);
    } catch (e) {
      this.resumeAfterReport();
      this.getUIContext().getPromptAction().showToast({ message: rs('report_failed', '举报失败') });
    }
  }

  /** 故事举报补充说明弹窗内容 (TextArea + 取消/提交; 对齐 ReportFlow core 弹窗样式 —
   *  R65-G3: 颜色走 ThemeManager 令牌, 深色模式随主题切换 (原固定浅色 → 夜间模式白底刺眼) */
  @Builder
  storyReportTextContent(p: StoryReportTextParams) {
    Column() {
      Text(rs('report_text_title', '举报补充说明'))
        .fontSize(16)
        .fontWeight(FontWeight.Bold)
        .fontColor(ThemeManager.instance.colors.textPrimary)
        .margin({ bottom: 12 })

      TextArea({ text: this.storyReportInput, placeholder: p.isOptional ? rs('report_text_hint_optional', '请描述举报原因（可不填）...') : rs('report_text_hint', '请描述举报原因...') })
        .fontSize(14)
        .width('100%')
        .height(120)
        .borderRadius(8)
        .backgroundColor(ThemeManager.instance.colors.inputBg)
        .onChange((v: string) => { this.storyReportInput = v; })

      Row({ space: 12 }) {
        Button(rs('cancel', '取消'))
          .fontSize(14)
          .height(36)
          .layoutWeight(1)
          .backgroundColor(ThemeManager.instance.colors.surfaceHover)
          .fontColor(ThemeManager.instance.colors.textPrimary)
          .onClick(() => { p.onCancel(); })
        Button(rs('report_text_submit', '提交'))
          .fontSize(14)
          .height(36)
          .layoutWeight(1)
          .backgroundColor($r('app.color.pc_accent'))
          .fontColor(Color.White)
          .onClick(() => { p.onSubmit(this.storyReportInput); })
      }
      .width('100%')
      .margin({ top: 12 })
    }
    .width(300)
    // 分屏/折叠外屏 (<320vp) 兜底不溢出
    .constraintSize({ maxWidth: '90%' })
    .padding(20)
    .borderRadius(12)
    .backgroundColor(ThemeManager.instance.colors.surfaceElevated)
    .shadow({ radius: 16, color: 0x40000000, offsetX: 0, offsetY: 4 })
  }

  // ==================== 故事编辑/删除 (R34 FIX-S5: ⋯ 菜单 → 编辑说明/删除我的故事) ====================

  /** 删除当前故事 (deleteStory, td_api.tl:13553 → ok; 仅 can_be_deleted)。
   *  确认框 (PCConfirmDialog 通用二次确认, 点遮罩/返回键=取消) → 删除 → 成功 toast +
   *  条目移除 (索引数组重建, 见 removeStoryItem); 失败 toast 并恢复播放 */
  private async confirmDeleteCurrentStory(): Promise<void> {
    const it = this.curItem();
    if (it === undefined) return;
    this.pauseCurrent();
    const ok = await showConfirmDialog(this.getUIContext(), {
      title: rs('story_delete_confirm_title', '删除故事'),
      message: rs('story_delete_confirm_message', '删除后，故事将从你的个人页和所有联系人的视图中移除，且无法恢复。'),
      confirmText: rs('story_delete', '删除我的故事'),
      danger: true,
    });
    if (!ok) {
      // 取消: 恢复播放 (用户手动暂停 (this.paused) 时不强行恢复)
      if (!this.paused) {
        this.resumeCurrent();
      }
      return;
    }
    try {
      await TDLibService.getInstance().deleteStory(it.chatId, it.storyId);
      this.getUIContext().getPromptAction().showToast({ message: rs('story_deleted', '故事已删除') });
      this.removeStoryItem(this.curIndex);
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: rs('story_delete_failed', '删除失败，请重试') });
      if (!this.paused) {
        this.resumeCurrent();
      }
    }
  }

  /** 删除后条目剔除 (索引态数组全部 splice + 播放机制按位重建)。
   *  播放器池以 idx 为键 → release 全部后按新索引重建 (ensureVideoPlayer/evictPlayers
   *  均以新 idx 键入, 池重建后无陈旧句柄); surface 不能清空: StoryXcController 在
   *  XComponent 创建时绑定、onSurfaceCreated 只触发一次, 而 ForEach 按业务键
   *  (chatId_storyId) 复用组件实例 — 删除位之后已挂载页的 XComponent 不重建, 旧控制器
   *  回调不会再触发。故对 surfaces 做键平移 (k>idx → k-1; k==idx 丢弃; k<idx 不变),
   *  相邻视频页删除后仍能取到 surface 正常起播。控制器数组按新索引重建 (仅服务后续
   *  新挂载页; 已挂载页沿用创建时绑定的旧控制器, 其 surface 已随键平移落位) */
  private removeStoryItem(idx: number): void {
    if (this.photoTimer >= 0) {
      clearInterval(this.photoTimer);
      this.photoTimer = -1;
    }
    if (this.autoSkipTimer >= 0) {
      clearTimeout(this.autoSkipTimer);
      this.autoSkipTimer = -1;
    }
    this.videoPool.forEach((p: StoryPlayerHandle, _k: number) => {
      p.release();
    });
    this.videoPool.clear();
    // surface 键平移 (见函数头注释): 删除位之后的 surface id 前移一格, 被删条目丢弃,
    // 删除位之前不变 — 已挂载页 XComponent 不重建, 只能以旧键 surface 落新键
    const shiftedSurfaces = new Map<number, string>();
    this.surfaces.forEach((sid: string, k: number) => {
      if (k > idx) {
        shiftedSurfaces.set(k - 1, sid);
      } else if (k < idx) {
        shiftedSurfaces.set(k, sid);
      }
    });
    this.surfaces = shiftedSurfaces;
    this.viewItems = this.viewItems.filter((_v: StoryViewItem, i: number) => i !== idx);
    this.progress = this.progress.filter((_v: number, i: number) => i !== idx);
    this.mediaPaths = this.mediaPaths.filter((_v: string, i: number) => i !== idx);
    this.thumbPaths = this.thumbPaths.filter((_v: string, i: number) => i !== idx);
    this.mediaReady = this.mediaReady.filter((_v: boolean, i: number) => i !== idx);
    this.mediaError = this.mediaError.filter((_v: boolean, i: number) => i !== idx);
    this.videoStarted = this.videoStarted.filter((_v: boolean, i: number) => i !== idx);
    this.videoPlayingState = this.videoPlayingState.filter((_v: boolean, i: number) => i !== idx);
    this.videoAspect = this.videoAspect.filter((_v: number, i: number) => i !== idx);
    this.viewedFlags = this.viewedFlags.filter((_v: boolean, i: number) => i !== idx);
    this.mediaTokens = this.mediaTokens.filter((_v: number, i: number) => i !== idx);
    this.playerGens = this.playerGens.filter((_v: number, i: number) => i !== idx);
    const n = this.viewItems.length;
    // XComponent 控制器按新索引重建 (回调携带故事键, 按键解析当前位; 同 aboutToAppear 初始化
    // 范式; 仅服务后续新挂载页 — 已挂载页沿用创建时绑定的旧控制器, surface 已随上面键平移落位)
    this.xcControllers = [];
    for (let i = 0; i < n; i++) {
      const c = new StoryXcController();
      c.init(this.storyKey(i), (key: string, sid: string) => {
        this.onSurfaceReady(key, sid);
      });
      this.xcControllers.push(c);
    }
    if (n === 0) {
      // 全部删除: 关闭查看器
      this.closeViewer();
      return;
    }
    // 归位: 删前项 → curIndex 左移; 删当前项 → 同位置 (末位删除 → 前移)
    this.lastActivated = -1;
    if (idx < this.curIndex) {
      this.curIndex = this.curIndex - 1;
    }
    this.curIndex = Math.max(0, Math.min(this.curIndex, n - 1));
    this.progress[this.curIndex] = 0;
    this.activate(this.curIndex);
  }

  /** 打开编辑说明弹窗 (caption 编辑; 媒体替换范围评估见 report-R34-fix-s5.md §7, 本轮后置)。
   *  弹窗以当前 caption 预填, 提交 → editStory (content/areas=null 保持媒体与区域);
   *  与举报补充说明弹窗同范式 (openCustomDialog + 单参数 @Builder) */
  private openStoryEditDialog(): void {
    const it = this.curItem();
    if (it === undefined || this.storyEditBusy) return;
    this.storyEditInput = it.caption;
    const p = new StoryEditCaptionParams();
    p.onSubmit = (text: string): void => {
      const t = text.trim();
      if (t === it.caption) {
        // 未变更: 直接关闭并恢复 (不发请求)
        this.closeStoryEditDialog();
        this.resumeAfterReport();
        return;
      }
      this.closeStoryEditDialog();
      this.saveStoryCaption(it, t);
    };
    p.onCancel = (): void => {
      this.closeStoryEditDialog();
      this.resumeAfterReport();
    };
    this.pauseCurrent();
    this.getUIContext().getPromptAction().openCustomDialog({ // 12+: 自定义弹窗
      builder: (): void => { this.storyEditCaptionContent(p) },
      autoCancel: true,
      width: 340,
      cornerRadius: 14,
    }).then((id: number) => {
      this.storyEditDialogId = id;
    }).catch(() => {
      // 打开失败 (极少): 恢复播放
      this.resumeAfterReport();
    });
  }

  /** 关闭编辑弹窗 (id=0 静默跳过; 与 closeStoryReportDialog 同款防重关闭) */
  private closeStoryEditDialog(): void {
    if (this.storyEditDialogId > 0) {
      try {
        this.getUIContext().getPromptAction().closeCustomDialog(this.storyEditDialogId);
      } catch (e) {
        // 弹窗已销毁/关闭: 静默
      }
      this.storyEditDialogId = 0;
    }
  }

  /** 保存说明 (editStory caption-only: content/areas 传 null 保持当前媒体与区域,
   *  td_api.tl:13531; 成功 → 本地 caption 替换 + toast, 失败 toast, 均恢复播放) */
  private async saveStoryCaption(it: StoryViewItem, caption: string): Promise<void> {
    if (this.storyEditBusy) return;
    this.storyEditBusy = true;
    try {
      await TDLibService.getInstance().editStory(it.chatId, it.storyId, null, null, {
        '@type': 'formattedText',
        'text': caption,
        'entities': [],
      } as Record<string, Object>);
      // 本地 caption 替换 (显式逐字段拷贝, 对齐 mapStory 范式; ArkTS 禁对象展开)
      const upd: StoryViewItem = {
        chatId: it.chatId,
        storyId: it.storyId,
        kind: it.kind,
        caption: caption,
        date: it.date,
        expires: it.expires,
        viewsCount: it.viewsCount,
        isSeen: it.isSeen,
        title: it.title,
        avatarUrl: it.avatarUrl,
        photoFileId: it.photoFileId,
        videoFileId: it.videoFileId,
        thumbFileId: it.thumbFileId,
        duration: it.duration,
        isAnimation: it.isAnimation,
        canBeDeleted: it.canBeDeleted,
        canBeEdited: it.canBeEdited,
        canBeForwarded: it.canBeForwarded,
        isPostedToChatPage: it.isPostedToChatPage,
        canToggleIsPostedToChatPage: it.canToggleIsPostedToChatPage,
        canGetInteractions: it.canGetInteractions,
      };
      this.updateItem(this.curIndex, upd);
      this.getUIContext().getPromptAction().showToast({ message: rs('story_edit_saved', '已保存') });
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: rs('story_edit_failed', '保存失败，请重试') });
    }
    this.storyEditBusy = false;
    if (!this.paused) {
      this.resumeCurrent();
    }
  }

  /** 故事说明编辑弹窗内容 (TextArea 预填当前 caption + 取消/保存; 样式与举报补充说明弹窗同款) */
  @Builder
  storyEditCaptionContent(p: StoryEditCaptionParams) {
    Column() {
      Text(rs('story_edit_caption_title', '编辑说明'))
        .fontSize(16)
        .fontWeight(FontWeight.Bold)
        .fontColor(ThemeManager.instance.colors.textPrimary)
        .margin({ bottom: 12 })

      TextArea({ text: this.storyEditInput, placeholder: rs('story_caption_hint', '写点什么…') })
        .fontSize(14)
        .width('100%')
        .height(120)
        .borderRadius(8)
        .backgroundColor(ThemeManager.instance.colors.inputBg)
        .onChange((v: string) => { this.storyEditInput = v; })

      Row({ space: 12 }) {
        Button(rs('cancel', '取消'))
          .fontSize(14)
          .height(36)
          .layoutWeight(1)
          .backgroundColor(ThemeManager.instance.colors.surfaceHover)
          .fontColor(ThemeManager.instance.colors.textPrimary)
          .onClick(() => { p.onCancel(); })
        Button(rs('story_edit_submit', '保存'))
          .fontSize(14)
          .height(36)
          .layoutWeight(1)
          .backgroundColor($r('app.color.pc_accent'))
          .fontColor(Color.White)
          .onClick(() => { p.onSubmit(this.storyEditInput); })
      }
      .width('100%')
      .margin({ top: 12 })
    }
    .width(300)
    // 分屏/折叠外屏 (<320vp) 兜底不溢出
    .constraintSize({ maxWidth: '90%' })
    .padding(20)
    .borderRadius(12)
    .backgroundColor(ThemeManager.instance.colors.surfaceElevated)
    .shadow({ radius: 16, color: 0x40000000, offsetX: 0, offsetY: 4 })
  }

  // ==================== 故事链接分享 (R48 A34 F4) ====================

  /** 复制当前故事链接 (⋯ 菜单「复制链接」): 公开故事 (发布者有 username) 自拼
   *  https://t.me/<username>/s/<story_id> 复制到剪贴板 + toast; 私有会话/群组
   *  无 username → 无公开链接, toast 提示不可分享 (R48 A34 F4: TDLib 无
   *  getStoryLink 方法, URL 由客户端自拼; /s/ 为 t.me 故事深链固定路径段) */
  private async copyCurrentStoryLink(): Promise<void> {
    const it = this.curItem();
    if (it === undefined) return;
    const username: string = await this.resolveStoryPosterUsername(it.chatId);
    if (username.length === 0) {
      this.getUIContext().getPromptAction().showToast({ message: rs('story_share_private_only', '仅公开故事可分享链接') });
      return;
    }
    const url: string = 'https://t.me/' + username + '/s/' + it.storyId;
    try {
      // pasteboard (官方语义): createData(mime, value) 按 MIME 构造剪贴板记录
      // (MIMETYPE_TEXT_PLAIN=纯文本), getSystemPasteboard().setData() 异步写入系统剪贴板
      // (普通文本无需授权, 失败 reject → catch toast 兜底; 同 UserProfilePanel.copyText 写法)
      const data = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, url);
      await pasteboard.getSystemPasteboard().setData(data);
      this.getUIContext().getPromptAction().showToast({ message: rs('link_copied', '链接已复制') });
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: rs('copy_failed', '复制失败') });
    }
  }

  /** 解析故事发布者会话的公开 username (空串=无公开链接):
   *  chatTypePrivate → getUser(user_id); chatTypeSupergroup → getSupergroup
   *  (TDLibService 内部已解析 chatId → supergroup_id); 其余会话类型 (basicGroup 等)
   *  无 username 概念 → 空串。username 取 usernames.active_usernames 首个
   *  (1.8.66 user/supergroup 顶层 username 字段已不存在, Chat.ets:259 同款范式) */
  private async resolveStoryPosterUsername(chatId: number): Promise<string> {
    try {
      const chat = await TDLibService.getInstance().getChat(chatId);
      const type = chat['type'] as Record<string, Object> | undefined;
      if (type === undefined) return '';
      const t: string = String(type['@type'] ?? '');
      let poster: Record<string, Object> | undefined = undefined;
      if (t === 'chatTypePrivate') {
        poster = await ChatFacade.get().getUser(type['user_id'] as number);
      } else if (t === 'chatTypeSupergroup') {
        poster = await TDLibService.getInstance().getSupergroup(chatId);
      } else {
        return '';
      }
      const unames = poster['usernames'] as Record<string, Object> | undefined;
      if (unames === undefined) return '';
      const active = unames['active_usernames'] as Object[] | undefined;
      if (active !== undefined && active.length > 0) {
        return String(active[0]);
      }
      return '';
    } catch (e) {
      // 拉取失败 (断网/会话不存在): 按无链接处理, 不阻塞菜单
      return '';
    }
  }

  // ==================== 查看器 ⋯ 菜单 (R54 F09 + R55 F05) ====================

  /** ⋯ 菜单构建 (R54 F09 基础 + R55 F05 查看者 + R55 fix-58 补全门控): 动态按钮组 — 举报恒有;
   *  复制链接恒有; 本人故事可查查看者 (TDLib can_get_interactions, tl:13620 仅本人故事) → 查看者;
   *  可转发 → 转发; 可置顶 → 置顶到资料页/取消置顶 (文案按 isPostedToChatPage 翻转); 本人可编辑
   *  → 编辑说明; 本人可删除 → 删除我的故事 (红字)。归档无入口 — 本版 TDLib 无手动归档 mutation
   *  (归档 = 过期后自动行为, getChatArchivedStories 仅读, F08/F09 状态文件)。
   *  R55 fix-58 门控刷新: 打开时当前条目能力字段未补全 (canGetInteractions === undefined,
   *  列表侧摘要直开且 getStory 未返回) → 先经 StoriesStore.fetchStory 补全 (幂等: 已缓存直返/
   *  在途 Promise 复用, StoriesStore.ets:328-351), 完成后写回 viewItems 再构建菜单 — 查看者项
   *  显隐随补全结果更新, 消除 fix-05 §4-3 「需稍后重开」; 拉取失败回落当前条目 (与原惰性门控
   *  行为一致, 不阻塞菜单)。
   *  按钮与动作并行数组压入 (有效项连续从 0 起), 由 showStoryMenuPage 统一分页/分派 */
  private async openStoryMenu(): Promise<void> {
    if (this.storyMenuBusy) return;
    const idx = this.curIndex;
    const it0 = this.curItem();
    if (it0 === undefined) return;
    if (it0.canGetInteractions === undefined) {
      this.storyMenuBusy = true;
      try {
        const full = await this.fetchStoryContent(it0);
        if (this.destroyed) return;  // 补全等待期间查看器已关闭: 不再弹菜单
        if (full !== null) {
          // 写回打开时捕获的条目位 (等待期间照片计时/自动跳过可能已切条, curIndex 已漂移 —
          // 按捕获 idx 落位, 不误写当前展示位)
          this.updateItem(idx, full);
        }
      } finally {
        this.storyMenuBusy = false;
      }
    }
    const it = this.curItem();
    if (it === undefined) return;
    const canEdit: boolean = it.canBeEdited === true;
    const canDelete: boolean = it.canBeDeleted === true;
    const canForward: boolean = it.canBeForwarded === true;
    const canPin: boolean = it.canToggleIsPostedToChatPage === true;
    const canView: boolean = it.canGetInteractions === true;
    const items: promptAction.Button[] = [];
    const actions: (() => void)[] = [];
    items.push({ text: rs('report', '举报'), color: $r('app.color.pc_text') });
    actions.push((): void => { this.reportCurrentStory(); });
    items.push({ text: rs('copy_link', '复制链接'), color: $r('app.color.pc_text') });
    actions.push((): void => { this.copyCurrentStoryLink(); });
    if (canView) {
      items.push({ text: rs('story_viewers_title', '查看者'), color: $r('app.color.pc_text') });
      actions.push((): void => { this.openStoryViewers(); });
    }
    if (canForward) {
      items.push({ text: rs('story_forward', '转发'), color: $r('app.color.pc_text') });
      actions.push((): void => { this.openForwardPicker(); });
    }
    if (canPin) {
      items.push({
        text: it.isPostedToChatPage === true ? rs('story_unpin_profile', '取消置顶') : rs('story_pin_profile', '置顶到资料页'),
        color: $r('app.color.pc_text'),
      });
      actions.push((): void => { this.toggleStoryPinned(); });
    }
    if (canEdit) {
      items.push({ text: rs('story_edit', '编辑说明'), color: $r('app.color.pc_text') });
      actions.push((): void => { this.openStoryEditDialog(); });
    }
    if (canDelete) {
      items.push({ text: rs('story_delete', '删除我的故事'), color: $r('app.color.pc_red') });
      actions.push((): void => { this.confirmDeleteCurrentStory(); });
    }
    this.showStoryMenuPage(items, actions, 0);
  }

  /** showActionMenu 分页展示 (buttons 官方契约 6 元组 [Button×1+可选×5], 按钮上限 6 —
   *  ReportFlow.ets:201 同款批注): 项 ≤6 单页 (与 R54 行为一致), >6 (仅本人故事全量 7 项)
   *  时每页 5 项 + '更多…' 翻页。返回 index 即页内显示序号 (0 起), 经 actions 并行数组
   *  分派; 取消 (index=-1) 静默 */
  private showStoryMenuPage(items: promptAction.Button[], actions: (() => void)[], pageStart: number): void {
    const total: number = items.length;
    const paged: boolean = total > 6;
    const hasMore: boolean = paged && total - pageStart > 5;
    const pageCount: number = Math.min(total - pageStart, hasMore ? 5 : 6);
    const menuBtns: [promptAction.Button, promptAction.Button?, promptAction.Button?, promptAction.Button?, promptAction.Button?, promptAction.Button?] = [
      items[pageStart],
      pageCount > 1 ? items[pageStart + 1] : undefined,
      pageCount > 2 ? items[pageStart + 2] : undefined,
      pageCount > 3 ? items[pageStart + 3] : undefined,
      pageCount > 4 ? items[pageStart + 4] : undefined,
      hasMore ? { text: rs('more_ellipsis', '更多…'), color: $r('app.color.pc_accent') } : undefined
    ];
    // @kit.ArkUI promptAction.showActionMenu: 系统级动作菜单, 点遮罩/返回键取消时 reject →
    // catch 静默 (菜单已关闭无需处理, 与既有取消分支一致); 按钮上限 6 已由分页规避
    this.getUIContext().getPromptAction().showActionMenu({
      title: rs('a11y_more', '更多'),
      buttons: menuBtns,
    }).then((res: promptAction.ActionMenuSuccessResponse) => {
      if (res.index >= 0 && res.index < pageCount) {
        actions[pageStart + res.index]();
      } else if (res.index === 5 && hasMore) {
        // 翻到下一页 (末页无 '更多…' 项)
        this.showStoryMenuPage(items, actions, pageStart + 5);
      }
    }).catch(() => {});
  }

  /** 打开查看者明细面板 (R55 F05): 快照当前条目 storyId/chatId 入 @Local (面板打开期间
   *  暂停播放, 防照片 5s 计时/视频播完自动切张导致面板目标与当前展示错位 — 浏览型表面,
   *  与转发选择器 (快速动作不暂停) 区分, 参照举报向导暂停/恢复约定); 面板全屏自绘盖层
   *  (StoryViewersPanel 契约, fix-04), 关闭经其 @Event onClose 回调通知本节点收起 */
  private openStoryViewers(): void {
    const it = this.curItem();
    if (it === undefined) return;
    this.viewersStoryId = it.storyId;
    this.viewersChatId = it.chatId;
    this.showViewersPanel = true;
    this.pauseCurrent();
  }

  /** 收起查看者面板: 显隐置 false + 恢复播放 (用户手动暂停 (this.paused) 时不强行恢复,
   *  与 resumeAfterReport 同约定) */
  private closeStoryViewers(): void {
    this.showViewersPanel = false;
    if (!this.paused) {
      this.resumeCurrent();
    }
  }

  // ==================== 故事转发 / 置顶 (R54 F09) ====================

  /** 打开转发目标选择器: 会话列表快照 (空时先 load, ForwardPanel 同款) + 订阅已注册
   *  (aboutToAppear); 覆盖层收起/转发完成即关闭, 不暂停播放 (快速动作, 与举报向导区分) */
  private async openForwardPicker(): Promise<void> {
    const it = this.curItem();
    if (it === undefined || it.canBeForwarded !== true) return;
    const d = Dialogs.getInstance();
    if (d.getList().length === 0) {
      try {
        await d.load();
      } catch (e) {
        // 加载失败保持现状, onChanged 到达后仍会刷新
      }
    }
    this.forwardDialogs = d.getList();
    this.showForwardPicker = true;
  }

  /** 转发到选中会话 (StoriesStore.forwardStory: sendMessage + inputMessageStory,
   *  td_api.h:13807-13818 → MessageStory; 失败 toast 留在查看器, 不中断浏览)。
   *  TDLib 前置校验失败 (源故事 noforwards_ 等) 会 400 — toast 通用文案兜底 */
  private async doForwardStory(target: TGDialog): Promise<void> {
    if (this.forwardBusy) return;
    const it = this.curItem();
    if (it === undefined) return;
    this.forwardBusy = true;
    this.showForwardPicker = false;
    try {
      await StoriesStore.getInstance().forwardStory(it.chatId, it.storyId, target.id);
      this.getUIContext().getPromptAction().showToast({ message: rs('story_forwarded', '已转发') });
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: rs('forward_failed', '转发失败') });
    }
    this.forwardBusy = false;
  }

  /** 置顶/取消置顶当前故事到资料页 (toggleStoryIsPostedToChatPage, td_api.h:63344 →
   *  ok; StoriesStore.setPostedToChatPage 内部乐观回写 + notify — 失败吞错留痕不打断
   *  查看器, 与 setReaction 同模式)。菜单按 canToggleIsPostedToChatPage 显隐, 文案按
   *  isPostedToChatPage 翻转 (「置顶到资料页」/「取消置顶」) */
  private toggleStoryPinned(): void {
    const idx = this.curIndex;
    const it = this.viewItems[idx];
    if (it === undefined || it.canToggleIsPostedToChatPage !== true) return;
    const target: boolean = it.isPostedToChatPage !== true;
    // 本地乐观更新 (显式逐字段拷贝, 对齐 quickReact 范式; ArkTS 禁对象展开)
    const upd: StoryViewItem = {
      chatId: it.chatId,
      storyId: it.storyId,
      kind: it.kind,
      caption: it.caption,
      date: it.date,
      expires: it.expires,
      viewsCount: it.viewsCount,
      isSeen: it.isSeen,
      title: it.title,
      avatarUrl: it.avatarUrl,
      photoFileId: it.photoFileId,
      videoFileId: it.videoFileId,
      thumbFileId: it.thumbFileId,
      duration: it.duration,
      isAnimation: it.isAnimation,
      canBeDeleted: it.canBeDeleted,
      canBeEdited: it.canBeEdited,
      canBeForwarded: it.canBeForwarded,
      isPostedToChatPage: target,
      canToggleIsPostedToChatPage: it.canToggleIsPostedToChatPage,
      canGetInteractions: it.canGetInteractions,
      chosenReaction: it.chosenReaction,
      chosenReactionIsCustom: it.chosenReactionIsCustom,
      chosenReactionCustomId: it.chosenReactionCustomId,
      reactionCount: it.reactionCount,
    };
    this.updateItem(idx, upd);
    StoriesStore.getInstance().setPostedToChatPage(it.chatId, it.storyId, target);
    this.getUIContext().getPromptAction().showToast({
      message: target ? rs('story_pinned', '已置顶到资料页') : rs('story_unpinned', '已取消置顶'),
    });
  }

  // ==================== 导航 ====================

  private advanceOrClose(): void {
    if (this.curIndex + 1 < this.viewItems.length) {
      this.jumpTo(this.curIndex + 1);
    } else {
      this.closeViewer();
    }
  }

  private goPrev(): void {
    if (this.curIndex > 0) {
      this.jumpTo(this.curIndex - 1);
    }
  }

  private goNext(): void {
    if (this.curIndex + 1 < this.viewItems.length) {
      this.jumpTo(this.curIndex + 1);
    } else {
      // PC 语义: 末张点右/下滑 → 关闭查看器
      this.closeViewer();
    }
  }

  private jumpTo(i: number): void {
    if (i < 0 || i >= this.viewItems.length || i === this.curIndex) return;
    this.curIndex = i;
    this.activate(i);
    // .index(curIndex) 已绑定 Swiper; onChange 双路径由 lastActivated 去重
  }

  private onSwiperChange(i: number): void {
    this.activate(i);
  }

  /** 收缩视频播放器池: 仅保留当前与下一项 (含回退场景: 前一玩家保留不重建) */
  private evictPlayers(idx: number): void {
    const keep: Set<number> = new Set();
    keep.add(idx);
    keep.add(idx + 1);
    this.videoPool.forEach((p: StoryPlayerHandle, k: number) => {
      if (!keep.has(k)) {
        p.release();
        this.videoPool.delete(k);
      }
    });
  }

  private scheduleAutoSkip(idx: number, delayMs: number): void {
    if (this.autoSkipTimer >= 0) clearTimeout(this.autoSkipTimer);
    this.autoSkipTimer = setTimeout(() => {
      this.autoSkipTimer = -1;
      if (!this.destroyed && this.curIndex === idx) {
        this.advanceOrClose();
      }
    }, delayMs);
  }

  /** 关闭查看器: 清理播放资源 + closeStory (R34 FIX-S2: 经 StoriesStore 转发,
   *  载荷 td_api.h:43662 → ok) + 完整观看补报 */
  private closeViewer(): void {
    const idx = this.curIndex;
    const item = this.viewItems[idx];
    if (item !== undefined) {
      if (this.viewedFlags[idx]) {
        this.reportRead(idx);
      }
      StoriesStore.getInstance().closeStory(item.chatId, item.storyId).catch(() => {
        /* ignore */
      });
    }
    this.teardown();
    this.onClose();
  }

  private teardown(): void {
    if (this.destroyed) return;
    this.destroyed = true;
    if (this.photoTimer >= 0) {
      clearInterval(this.photoTimer);
      this.photoTimer = -1;
    }
    if (this.autoSkipTimer >= 0) {
      clearTimeout(this.autoSkipTimer);
      this.autoSkipTimer = -1;
    }
    if (this.reactTimer >= 0) {
      clearTimeout(this.reactTimer);
      this.reactTimer = -1;
    }
    this.videoPool.forEach((p: StoryPlayerHandle, _k: number) => {
      p.release();
    });
    this.videoPool.clear();
    this.surfaces.clear();
  }

  // ==================== 头部/进度/底部数据 ====================

  private curItem(): StoryViewItem | undefined {
    if (this.curIndex < 0 || this.curIndex >= this.viewItems.length) return undefined;
    return this.viewItems[this.curIndex];
  }

  private curTitle(): string {
    const it = this.curItem();
    return it !== undefined ? it.title : '';
  }

  private curAvatar(): string {
    const it = this.curItem();
    return it !== undefined ? it.avatarUrl : '';
  }

  private curTime(): string {
    const it = this.curItem();
    return it !== undefined ? storyRelativeTime(it.date) : '';
  }

  private curViews(): number {
    const it = this.curItem();
    return it !== undefined ? it.viewsCount : 0;
  }

  // C6b: 以下两个取值器用「局部绑定 + undefined 守卫」替代原 `curItem()!` 非空断言 (语义等价)
  private curChatId(): number {
    const it = this.curItem();
    return it !== undefined ? it.chatId : 0;
  }

  private curCaption(): string {
    const it = this.curItem();
    return it !== undefined ? it.caption : '';
  }

  /** 头像圆环色: 未读=主题蓝描边, 已读=灰 (对标会话行故事环语义) */
  private curRingColor(): string {
    const it = this.curItem();
    if (it === undefined || it.isSeen) return '#66FFFFFF';
    return '#2295E8';
  }

  private isVideoPausedNow(idx: number): boolean {
    return idx === this.curIndex && this.videoStarted[idx] && !this.videoPlayingState[idx]
      && !this.mediaError[idx] && this.viewItems[idx] !== undefined
      && this.viewItems[idx].kind === 'video';
  }

  private fireReact(): void {
    const it = this.curItem();
    if (it !== undefined && this.onReact !== undefined) {
      this.onReact(it);
    }
  }

  private fireReply(): void {
    const it = this.curItem();
    if (it !== undefined && this.onReply !== undefined) {
      this.onReply(it);
    }
  }

  /** 34-3 (R35 FIX-A2): 回复入口点击 — 交互代理接管时上抛, 否则聚焦内置回复输入条 */
  private replyEntryTap(): void {
    if (this.onReply !== undefined) {
      this.fireReply();
      return;
    }
    this.focusReplyInput();
  }

  /** 聚焦内置回复输入条 (UIContext 焦点控制器, SearchOverlay 同款范式) */
  private focusReplyInput(): void {
    try {
      this.getUIContext().getFocusController().requestFocus('storyReplyInput');
    } catch (e) {
      // 焦点请求失败不阻塞 (组件未挂载/条目切换中静默)
    }
  }

  /** 34-3 (R35 FIX-A2): 发送故事回复 — StoriesStore.replyStory (sendMessage
   *  reply_to=inputMessageReplyToStory, td_api.tl:3081); 空文本忽略, 发送中防连点,
   *  成功清空输入, 失败 (含频道故事不可回复) toast 提示。 */
  private sendStoryReply(): void {
    if (this.replySending) return;
    const text = this.replyText.trim();
    if (text.length === 0) return;
    const it = this.curItem();
    if (it === undefined) return;
    this.replySending = true;
    StoriesStore.getInstance().replyStory(it.chatId, it.storyId, text).then((): void => {
      this.replySending = false;
      this.replyText = '';
    }).catch((): void => {
      this.replySending = false;
      this.getUIContext().getPromptAction().showToast({ message: rs('story_reply_fail', '回复失败，请重试') });
    });
  }

  // ==================== R49 F47: 快速反应行 (内置 setStoryReaction) ====================

  /** 当前条目已选普通反应 (快速反应行高亮用; 自定义反应返回 '' — 行内无对应项) */
  private curChosenReaction(): string {
    const it = this.curItem();
    if (it === undefined || it.chosenReactionIsCustom === true) return '';
    return it.chosenReaction ?? '';
  }

  /** 当前条目反应总数 (快速反应行尾部计数 chip; 0 不显示) */
  private curReactionCount(): number {
    const it = this.curItem();
    return it !== undefined ? (it.reactionCount ?? 0) : 0;
  }

  /** 快速反应行点击 (R49 F47, 任务书"故事反应可达"): 已选同款 → 取消 (reaction_type=null,
   *  td_api.tl:13613 注释 "pass null to remove the reaction", 安卓 likeStory 同语义),
   *  否则设置/切换 (reactionTypeEmoji)。乐观更新查看器本地快照 (显式逐字段拷贝, 对齐
   *  saveStoryCaption 范式; ArkTS 禁对象展开) + 弹跳动画; StoriesStore.setReaction 成功
   *  后同步 store 模型 (chosen 三字段 + reactionCount, 服务端 updateStory 回推时以服务端为准)。 */
  private quickReact(emoji: string): void {
    const idx = this.curIndex;
    const it = this.viewItems[idx];
    if (it === undefined) return;
    const chosen: string = it.chosenReaction ?? '';
    const hasChosen: boolean = chosen.length > 0 || it.chosenReactionIsCustom === true;
    const remove: boolean = chosen === emoji;
    const upd: StoryViewItem = {
      chatId: it.chatId,
      storyId: it.storyId,
      kind: it.kind,
      caption: it.caption,
      date: it.date,
      expires: it.expires,
      viewsCount: it.viewsCount,
      isSeen: it.isSeen,
      title: it.title,
      avatarUrl: it.avatarUrl,
      photoFileId: it.photoFileId,
      videoFileId: it.videoFileId,
      thumbFileId: it.thumbFileId,
      duration: it.duration,
      isAnimation: it.isAnimation,
      canBeDeleted: it.canBeDeleted,
      canBeEdited: it.canBeEdited,
      canBeForwarded: it.canBeForwarded,
      isPostedToChatPage: it.isPostedToChatPage,
      canToggleIsPostedToChatPage: it.canToggleIsPostedToChatPage,
      canGetInteractions: it.canGetInteractions,
      chosenReaction: remove ? '' : emoji,
      chosenReactionIsCustom: false,
      chosenReactionCustomId: '',
      reactionCount: remove ? Math.max(0, (it.reactionCount ?? 0) - 1)
        : hasChosen ? (it.reactionCount ?? 0) : (it.reactionCount ?? 0) + 1,
    };
    this.updateItem(idx, upd);
    this.bounceReact(emoji);
    // null 分支由 StoriesStore.setReaction 清空已选 (send 载荷 reaction_type:null 同 editStory content:null 先例)
    let rt: Record<string, Object | null> | null = null;
    if (!remove) {
      rt = { '@type': 'reactionTypeEmoji', 'emoji': emoji } as Record<string, Object | null>;
    }
    StoriesStore.getInstance().setReaction(it.chatId, it.storyId, rt);
  }

  /** 快速反应行点击弹跳动画 (getUIContext().animateTo 隐式动画, TGDialogRow:455 同款范式;
   *  scale 1→1.25 弹起, 150ms 后回缩; 销毁后定时器回调由 destroyed 守卫) */
  private bounceReact(emoji: string): void {
    this.reactBounceEmoji = '';
    this.getUIContext().animateTo({ duration: 140, curve: Curve.EaseOut }, (): void => {
      this.reactBounceEmoji = emoji;
    });
    if (this.reactTimer >= 0) {
      clearTimeout(this.reactTimer);
    }
    this.reactTimer = setTimeout((): void => {
      this.reactTimer = -1;
      if (this.destroyed) return;
      this.getUIContext().animateTo({ duration: 180, curve: Curve.EaseInOut }, (): void => {
        this.reactBounceEmoji = '';
      });
    }, 150);
  }

  // ==================== 视图 ====================

  build() {
    Stack({ alignContent: Alignment.Bottom }) {
      // 纯黑背景 (全屏查看器; 渐变由上下浮层承担)
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor('#000000')

      // 媒体 Swiper (关自动播放/循环; 懒加载缓存相邻页; 索引与 curIndex 双向绑定)
      Swiper(this.swiperCtl) {
        ForEach(this.viewItems, (item: StoryViewItem, idx: number) => {
          this.storyPage(item, idx)
        }, (item: StoryViewItem) => item.chatId + '_' + item.storyId)
      }
      .index(this.curIndex)
      .loop(false)
      .autoPlay(false)
      .cachedCount(1)
      .indicator(false)
      .width('100%')
      .height('100%')
      .onChange((i: number) => {
        this.onSwiperChange(i);
      })

      // 顶部: 分段进度 + 头部信息
      Column() {
        Row({ space: 3 }) {
          ForEach(this.viewItems, (item: StoryViewItem, idx: number) => {
            Stack({ alignContent: Alignment.Start }) {
              Row()
                .width('100%')
                .height('100%')
                .borderRadius(2)
                .backgroundColor(idx === this.curIndex ? '#66FFFFFF' : '#33FFFFFF')
              Row()
                .width(this.progress[idx] * 100 + '%')
                .height('100%')
                .borderRadius(2)
                .backgroundColor('#FFFFFFFF')
            }
            .height(3)
            .layoutWeight(1)
            .onClick(() => {
              this.jumpTo(idx);
            })
          }, (item: StoryViewItem) => item.chatId + '_' + item.storyId)
        }
        .width('100%')
        .padding({ left: 10, right: 10, top: 12 })

        Row({ space: 10 }) {
          // 头像 + 未读圆环
          Stack() {
            this.storyAvatar(this.curTitle(), this.curAvatar(), this.curChatId())
          }
          .padding(2)
          .border({ width: 2, color: this.curRingColor() })
          .borderRadius(22)

          Column({ space: 2 }) {
            Text(this.curTitle())
              .fontSize(15)
              .fontColor(Color.White)
              .fontWeight(FontWeight.Medium)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
            Row({ space: 6 }) {
              Text(this.curTime())
                .fontSize(12)
                .fontColor('#B3FFFFFF')
              if (this.curViews() > 0) {
                Row({ space: 3 }) {
                  SymbolGlyph(SYM_EYE)
                    .fontSize(12)
                    .fontColor(['#B3FFFFFF'])
                  Text(formatCount(this.curViews()))
                    .fontSize(12)
                    .fontColor('#B3FFFFFF')
                }
              }
            }
          }
          .alignItems(HorizontalAlign.Start)
          .layoutWeight(1)

          // 反应入口 (交互代理接管模式; 未传 onReact 时由底部内置快速反应行承担, R49 F47)
          if (this.onReact !== undefined) {
            Row() {
              Text('❤')
                .fontSize(18)
                .fontColor(Color.White)
            }
            .width(36)
            .height(36)
            .justifyContent(FlexAlign.Center)
            .backgroundColor('#33000000')
            .borderRadius(18)
            .onClick(() => {
              this.fireReact();
            })
          }
          // 34-3 (R35 FIX-A2): 回复入口 (onReply 传入 → 上抛交互代理; 未传 → 聚焦内置回复条)
          Row() {
            SymbolGlyph(SYM_REPLY)
              .fontSize(18)
              .fontColor([Color.White])
          }
          .width(36)
          .height(36)
          .justifyContent(FlexAlign.Center)
          .backgroundColor('#33000000')
          .borderRadius(18)
          .onClick(() => {
            this.replyEntryTap();
          })
          // 举报/分享/转发/置顶/编辑/删除/查看者入口 (39-5 + R48 A34 F4 + R54 F09 + R55 F05:
          // ⋯ 菜单 → 举报向导/复制链接/查看者/转发/置顶到资料页/编辑/删除)
          Row() {
            Text('⋯')
              .fontSize(18)
              .fontColor(Color.White)
          }
          .width(36)
          .height(36)
          .justifyContent(FlexAlign.Center)
          .backgroundColor('#33000000')
          .borderRadius(18)
          .onClick(() => {
            // R55 F05: 菜单构建/分页/分派收敛到 openStoryMenu (「查看器 ⋯ 菜单」节;
            // 本人故事全量 7 项 (举报/复制链接/查看者/转发/置顶/编辑/删除) 超 showActionMenu
            // 6 按钮上限, 按 ReportFlow 同款每页 5 项 + '更多…' 翻页)
            // R55 fix-58: 打开时能力字段未补全先经 fetchStory 补全再构建 (查看者项随补全结果
            // 显隐; 分页逻辑不变), 见 openStoryMenu
            this.openStoryMenu();
          })
          .accessibilityText(rs('a11y_more', '更多'))
          // 关闭
          Row() {
            SymbolGlyph(SYM_XMARK)
              .fontSize(18)
              .fontColor([Color.White])
          }
          .width(36)
          .height(36)
          .justifyContent(FlexAlign.Center)
          .backgroundColor('#33000000')
          .borderRadius(18)
          .onClick(() => {
            this.closeViewer();
          })
        }
        .width('100%')
        .padding({ left: 14, right: 14, top: 14 })
      }
      .width('100%')
      .linearGradient({
        angle: 180,
        colors: [['#00000000', 0], ['#99000000', 1]]
      })
      // R6-8: .align(Alignment.Top) 在 Stack 子组件不生效 (顶栏被压到底与 caption 重叠);
      // 显式 position 顶部锚定 (宽 100% 仅需 y=0)
      .position({ x: 0, y: 0 })

      // 底部: caption + 快速反应行 (内置) + 回复 chip/输入条
      Column({ space: 8 }) {
        if (this.curCaption().length > 0) {
          Text(this.curCaption())
            .maxLines(this.captionExpanded ? 12 : 2)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .fontSize(14)
            .fontColor(Color.White)
            .width('100%')
            .onClick(() => {
              this.captionExpanded = !this.captionExpanded;
            })
        }
        // R49 F47: 快速反应行 (内置 setStoryReaction; onReact 传入时由交互代理接管, 不渲染 —
        // 34-3 内置回复条同款双模式)
        if (this.onReact === undefined) {
          this.quickReactionRow()
        }
        Row({ space: 10 }) {
          // 反应入口 (交互代理接管模式; 未传 onReact 时由内置快速反应行承担)
          if (this.onReact !== undefined) {
            Row({ space: 6 }) {
              Text('❤')
                .fontSize(18)
                .fontColor(Color.White)
              Text(rs('reaction', '反应'))
                .fontSize(13)
                .fontColor(Color.White)
            }
            .padding({ left: 12, right: 12, top: 6, bottom: 6 })
            .backgroundColor('#33000000')
            .borderRadius(16)
            .onClick(() => {
              this.fireReact();
            })
          }
          // 34-3 (R35 FIX-A2): 回复/评论入口 chip (onReply 传入 → 上抛; 未传 → 聚焦内置回复条)
          Row({ space: 6 }) {
            SymbolGlyph(SYM_REPLY)
              .fontSize(16)
              .fontColor([Color.White])
            Text(rs('comment', '评论'))
              .fontSize(13)
              .fontColor(Color.White)
          }
          .padding({ left: 12, right: 12, top: 6, bottom: 6 })
          .backgroundColor('#33000000')
          .borderRadius(16)
          .onClick(() => {
            this.replyEntryTap();
          })
        }
        .width('100%')
        // 34-3 (R35 FIX-A2): 回复输入条 (内置; onReply 传入时由交互代理接管, 隐藏输入条)
        if (this.onReply === undefined) {
          Row({ space: 8 }) {
            TextInput({ placeholder: rs('story_reply_ph', '回复故事…'), text: this.replyText })
              .id('storyReplyInput')
              .focusable(true)
              .layoutWeight(1)
              .height(38)
              .fontSize(14)
              .fontColor(Color.White)
              .placeholderColor('#80FFFFFF')
              .caretColor(Color.White)
              .backgroundColor('#33FFFFFF')
              .borderRadius(19)
              .padding({ left: 14, right: 14 })
              .onChange((v: string) => {
                this.replyText = v;
              })
              .onSubmit(() => {
                this.sendStoryReply();
              })
            Row() {
              SymbolGlyph(SYM_PAPERPLANE)
                .fontSize(18)
                .fontColor([Color.White])
            }
            .width(38)
            .height(38)
            .justifyContent(FlexAlign.Center)
            .backgroundColor('#33000000')
            .borderRadius(19)
            .onClick(() => {
              this.sendStoryReply();
            })
            .accessibilityText(rs('story_reply_ph', '回复故事…'))
          }
          .width('100%')
        }
      }
      .width('100%')
      .alignItems(HorizontalAlign.Start)
      .padding({ left: 16, right: 16, bottom: 18 })
      .linearGradient({
        angle: 180,
        colors: [['#00000000', 0], ['#99000000', 1]]
      })

      // R54 F09: 转发目标会话选择器覆盖层 (Stack 顶层, 全屏; 会话列表快照 + 搜索过滤,
      // PCDialogPickList 复用 ForwardPanel 同款组件; 点击会话即转发)
      if (this.showForwardPicker) {
        Column() {
          Row() {
            Text(rs('forward_to', '转发到…'))
              .fontSize(17)
              .fontColor('#FFFFFFFF')
              .fontWeight(FontWeight.Medium)
            Blank()
            Text('✕')
              .fontSize(20)
              .fontColor('#FFFFFFFF')
              .padding(8)
              .onClick(() => {
                this.showForwardPicker = false;
              })
          }
          .width('100%')
          .padding({ left: 20, right: 20, top: 12, bottom: 12 })

          PCDialogPickList({
            dialogs: this.forwardDialogs,
            onPick: (d: TGDialog) => {
              this.doForwardStory(d);
            },
            showDivider: true,
          })
          .layoutWeight(1)
        }
        .width('100%')
        .height('100%')
        .backgroundColor('#0D0D0D')
      }

      // R55 F05: 查看者明细面板覆盖层 (Stack 顶层, 与 forward picker 互斥 — 面板块在其后
      // 渲染 z 序更高; 面板全屏自绘 #0D0D0D 盖层 + 头部 ✕ (onClose), 宿主仅传目标故事
      // 标识并挂载; 打开即暂停播放, onClose 收起恢复, 见 openStoryViewers/closeStoryViewers)
      if (this.showViewersPanel) {
        StoryViewersPanel({
          storyId: this.viewersStoryId,
          chatId: this.viewersChatId,
          onClose: (): void => {
            this.closeStoryViewers();
          },
        })
      }
    }
    .width('100%')
    .height('100%')
    .translate({ y: this.dragDy })
    .opacity(1 - Math.min(1, this.dragDy / 500))
    // 视频舞台视口实测尺寸回填 (B3/MediaViewer 同款: onAreaChange 首帧即触发; 供
    // videoStageFit 按媒体宽高比 contain 计算 XComponent 数值尺寸, 坑 #10)
    .onAreaChange((_oldArea: Area, newArea: Area) => {
      const w = newArea.width as number;
      const h = newArea.height as number;
      if (w > 0 && Math.abs(w - this.storyViewW) > 0.5) this.storyViewW = w;
      if (h > 0 && Math.abs(h - this.storyViewH) > 0.5) this.storyViewH = h;
    })
    // 下滑关闭 (PanDirection.Vertical 与 Swiper 横向滑动互不抢占; 子组件点按/长按优先)
    .gesture(
      PanGesture({ fingers: 1, direction: PanDirection.Vertical })
        .onActionStart(() => {
          this.dragging = true;
          this.pauseCurrent();
        })
        .onActionUpdate((event: GestureEvent) => {
          const dy = event.offsetY;
          this.dragDy = dy > 0 ? dy : 0;
        })
        .onActionEnd((event: GestureEvent) => {
          this.dragging = false;
          if (this.dragDy > CLOSE_DRAG_THRESHOLD || event.velocityY > CLOSE_VELOCITY_THRESHOLD) {
            this.closeViewer();
          } else {
            this.dragDy = 0;
            this.resumeCurrent();
          }
        })
        .onActionCancel(() => {
          this.dragging = false;
          this.dragDy = 0;
          this.resumeCurrent();
        })
    )
  }

  /** 快速反应行 (R49 F47 内置; onReact 传入时由交互代理接管不渲染): 6 个常用 emoji +
   *  反应总数计数 chip; 已选同款浅底高亮 + 弹跳动画, 点击直调 StoriesStore.setReaction */
  @Builder
  quickReactionRow() {
    Row({ space: 8 }) {
      ForEach(STORY_QUICK_REACTIONS, (e: string) => {
        Text(e)
          .fontSize(20)
          .width(38)
          .height(38)
          .textAlign(TextAlign.Center)
          .backgroundColor(this.curChosenReaction() === e ? '#33FFFFFF' : '#33000000')
          .borderRadius(19)
          .scale(this.reactBounceEmoji === e ? { x: 1.25, y: 1.25 } : { x: 1, y: 1 })
          .onClick(() => {
            this.quickReact(e);
          })
          .accessibilityText(rs('reaction', '反应') + ' ' + e)
      }, (e: string) => e)
      if (this.curReactionCount() > 0) {
        Row({ space: 3 }) {
          Text('❤️')
            .fontSize(14)
          Text(formatCount(this.curReactionCount()))
            .fontSize(13)
            .fontColor(Color.White)
        }
        .padding({ left: 10, right: 10, top: 6, bottom: 6 })
        .backgroundColor('#33000000')
        .borderRadius(16)
      }
    }
    .width('100%')
  }

  /** 头部头像: TGAvatar 为 @ReusableV2, @Builder 内直接实例化 @ReusableV2 组件报 10905244
   *  (A custom component decorated with '@Component' cannot contain child components
   *  decorated with '@ReusableV2') — 换非 @ReusableV2 变体 TGVAvatar (C5/MessageRowContent 同款) */
  @Builder
  storyAvatar(name: string, uri: string, seed: number) {
    // R32 收口: @Builder 内实例化 @ReusableV2 组件同样被禁, 换非 @ReusableV2 变体 (C5 同款)
    TGVAvatar({
      name: name,
      uri: uri,
      seed: seed,
      avatarSize: 38
    })
  }

  /** 单故事页: 媒体层 + 点击分区 (左 1/4 上一张 / 中 1/2 播放暂停+失败重试 / 右 1/4 下一张) */
  @Builder
  storyPage(item: StoryViewItem, idx: number) {
    Stack() {
      if (item.kind === 'photo') {
        this.photoLayer(item, idx)
      } else if (item.kind === 'video') {
        this.videoLayer(item, idx)
      } else {
        this.unsupportedLayer()
      }

      Row() {
        Column()
          .layoutWeight(1)
          .height('100%')
          .onClick(() => {
            this.goPrev();
          })
        Column() {
          if (this.isVideoPausedNow(idx)) {
            SymbolGlyph(SYM_PLAY)
              .fontSize(56)
              .fontColor([Color.White])
              .opacity(0.9)
          } else if (this.mediaError[idx] && idx === this.curIndex) {
            Text(rs('export_retry', '重试'))
              .fontSize(14)
              .fontColor(Color.White)
              .padding({ left: 14, right: 14, top: 6, bottom: 6 })
              .backgroundColor('#66FFFFFF')
              .borderRadius(16)
          }
        }
        .layoutWeight(2)
        .height('100%')
        .justifyContent(FlexAlign.Center)
        .onClick(() => {
          this.centerTap(idx);
        })
        Column()
          .layoutWeight(1)
          .height('100%')
          .onClick(() => {
            this.goNext();
          })
      }
      .width('100%')
      .height('100%')
    }
    .width('100%')
    .height('100%')
    // 长按暂停 (松手/取消恢复); 与点击分区并存 (长按优先判定, 系统手势仲裁)
    .gesture(
      LongPressGesture({ duration: 350 })
        .onAction(() => {
          this.longPressing = true;
          this.pauseCurrent();
        })
        .onActionEnd(() => {
          this.longPressing = false;
          this.resumeCurrent();
        })
        .onActionCancel(() => {
          this.longPressing = false;
          this.resumeCurrent();
        })
    )
  }

  @Builder
  photoLayer(item: StoryViewItem, idx: number) {
    Stack({ alignContent: Alignment.Center }) {
      if (this.mediaReady[idx] && this.mediaPaths[idx].length > 0) {
        Image(toFileUri(this.mediaPaths[idx]))
          .width('100%')
          .height('100%')
          // sourceSize: 官方语义 — 解码分辨率上限, 内存按解码尺寸计; 全屏故事图按显示 2x 解码 (display 动态取值, 异常兜底 2048)
          .sourceSize({ width: this.storyCapW(), height: this.storyCapH() })
          .objectFit(ImageFit.Cover)
          .onError(() => {
            this.onMediaImageError(idx);
          })
      } else if (this.thumbPaths[idx].length > 0) {
        Image(toFileUri(this.thumbPaths[idx]))
          .width('100%')
          .height('100%')
          // sourceSize: 官方语义 — 解码分辨率上限, 内存按解码尺寸计; 全屏故事图按显示 2x 解码 (display 动态取值, 异常兜底 2048)
          .sourceSize({ width: this.storyCapW(), height: this.storyCapH() })
          .objectFit(ImageFit.Cover)
      } else if (this.mediaError[idx]) {
        Column() {
          Text(rs('load_fail', '加载失败'))
            .fontSize(15)
            .fontColor(Color.White)
        }
      } else {
        Column({ space: 10 }) {
          // LoadingProgress: 官方语义 — 系统加载指示 (内置转圈动画自动循环; width/height 控尺寸, color 设色)
          LoadingProgress()
            .width(40)
            .height(40)
            .color(Color.White)
          Text(rs('loading', '加载中…'))
            .fontSize(13)
            .fontColor('#B3FFFFFF')
        }
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor('#000000')
  }

  /** 视频舞台尺寸 (坑 #10): 外层根 Stack 铺满, 内层 XComponent 按媒体宽高比 contain
   *  居中, 最小边 ≥ 1vp — 禁止 100% 宽高 + aspectRatio 并存 (surface 面积可能算成 0);
   *  视口取根 Stack onAreaChange 实测值 (storyViewW/H, MediaViewer B3/videoStageFit 同款) */
  private videoStageFit(idx: number): StoryStageSize {
    const vw: number = this.storyViewW > 0 ? this.storyViewW : 1;
    const vh: number = this.storyViewH > 0 ? this.storyViewH : 1;
    const r: number = this.videoAspect[idx] > 0 ? this.videoAspect[idx] : 16 / 9;
    let w: number = vw;
    let h: number = vw / r;
    if (h > vh) {
      h = vh;
      w = vh * r;
    }
    if (w < 1) w = 1;
    if (h < 1) h = 1;
    const s: StoryStageSize = { w: w, h: h };
    return s;
  }

  private videoStageW(idx: number): number {
    return this.videoStageFit(idx).w;
  }

  private videoStageH(idx: number): number {
    return this.videoStageFit(idx).h;
  }

  @Builder
  videoLayer(item: StoryViewItem, idx: number) {
    Stack({ alignContent: Alignment.Center }) {
      // 视频渲染 surface (AVPlayer 绑定; 纵横比按 prepare 后 width/height 校正; id 拼入
      // 实例唯一后缀 xcIdSuffix, 保证全 UI 唯一 — 与查看器视频/通话 surface 同窗并存, F25 同款)
      XComponent({
        id: 'story-xc-' + idx + '_' + this.xcIdSuffix,
        type: XComponentType.SURFACE,
        controller: this.xcControllers[idx]
      })
        // 坑 #10: 外层 videoLayer Stack 铺满全屏, 本组件按视频宽高比 contain 居中 (Stack
        // 默认 Center), 最小边 ≥ 1vp — 禁止 100% 宽高 + aspectRatio 并存 (surface 面积可能
        // 算成 0); 尺寸随 onReady 校正后的 videoAspect 重算 (数值尺寸, MediaViewer 同款)
        .width(this.videoStageW(idx))
        .height(this.videoStageH(idx))
        .backgroundColor('#000000')
      if (this.thumbPaths[idx].length > 0 && !this.videoStarted[idx]) {
        // 起播前封面 (AVPlayer 就绪/下载间隙)
        Image(toFileUri(this.thumbPaths[idx]))
          .width('100%')
          .height('100%')
          // sourceSize: 官方语义 — 解码分辨率上限, 内存按解码尺寸计; 全屏故事封面按显示 2x 解码 (display 动态取值, 异常兜底 2048)
          .sourceSize({ width: this.storyCapW(), height: this.storyCapH() })
          .objectFit(ImageFit.Cover)
      } else if (this.thumbPaths[idx].length === 0 && !this.videoStarted[idx] && !this.mediaError[idx]) {
        // 封面未就绪: 加载指示 (视频文件通常大于封面, 先出缩略图)
        Column({ space: 10 }) {
          // LoadingProgress: 官方语义 — 系统加载指示 (内置转圈动画自动循环; width/height 控尺寸, color 设色)
          LoadingProgress()
            .width(40)
            .height(40)
            .color(Color.White)
          Text(rs('loading', '加载中…'))
            .fontSize(13)
            .fontColor('#B3FFFFFF')
        }
      }
      if (this.mediaError[idx]) {
        Column() {
          Text(rs('story_video_load_failed', '视频加载失败'))
            .fontSize(15)
            .fontColor(Color.White)
        }
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor('#000000')
  }

  @Builder
  unsupportedLayer() {
    Column({ space: 8 }) {
      Text(rs('story_unsupported', '暂不支持的故事'))
        .fontSize(15)
        .fontColor(Color.White)
      Text(rs('story_auto_next', '自动跳到下一条'))
        .fontSize(12)
        .fontColor('#B3FFFFFF')
    }
    .width('100%')
    .height('100%')
    .justifyContent(FlexAlign.Center)
    .backgroundColor('#000000')
  }

  /** 图片解码失败: 转媒体错误态 (占位提示 + 3s 自动跳过; 中心点击可重试) */
  private onMediaImageError(idx: number): void {
    if (this.destroyed || this.mediaError[idx]) return;
    this.mediaError[idx] = true;
    if (idx === this.curIndex) this.scheduleAutoSkip(idx, 3000);
  }
}

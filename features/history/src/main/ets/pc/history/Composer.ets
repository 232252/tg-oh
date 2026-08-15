import { History, ComposeState, rs } from '@tgoh/core';
import { Dialogs } from '@tgoh/core';
import { MediaStore } from '@tgoh/core';
import { TDLibService, TDUpdateCallback } from '@tgoh/core';
import { UploadTracker, UploadProgress } from '@tgoh/core';
import { tdMessageToTGMessage, tdInlineResultsToView } from '@tgoh/core';
import { NotificationCenter, TGEvent } from '@tgoh/core';
import { TGUser, TGDialog, TGWebPage, InlineBotItem, ChatMessageSender, createDefaultUser, TGMessage, ChatType } from '@tgoh/core';
import { StickerItem } from '@tgoh/core';
import { ChatThemeStore } from '@tgoh/core'; // R40 FIX-14: 会话主题缓存 (输入区背景 tint 消费)
import { GifItem } from './GifModels';
import { BotCommandItem } from '../../ui/panels/TGBotCommands';
// @kit 系统模块 (本文件全部鸿蒙 API 来源, 共 3 个):
//   @kit.AbilityKit common.Context — 宿主上下文 (getHostContext, :394);
//   @kit.ArkUI promptAction — 弹窗/轻提示 (经 getUIContext().getPromptAction(), :369/:398);
//   @kit.CoreFileKit fileIo — 同步文件操作 (statSync :2605 / unlinkSync :2804)
import { common } from '@kit.AbilityKit';
import { promptAction } from '@kit.ArkUI';
import { fileIo as fs } from '@kit.CoreFileKit';
import { VoiceRecorder } from '@tgoh/core';
import { PermissionManager } from '@tgoh/core';
import { RoundVideoRecorder, VIDEO_MAX_DURATION_MS } from '@tgoh/core';
import { PerfMonitor } from '@tgoh/core';
import { normalizeEmoji, parseRecentStickers,
  voiceTimeLabel, composeLabel, isChannelChat, isBotChat } from './ComposerUtils';
import { matchRecentStickers,
  findMentionAt, findEmojiColonAt, findHashtagAt,
  parseInlineUsername, isStickerSuggestText, isEmojiText } from './ComposerSuggest';
import { ComposerSuggestData } from './ComposerSuggestData';
// 03-4c: emoji 即时替换短码表 — 复用 EmojiData.ets 的 EMOJI_SUGGEST (经 EmojiSuggestData 转发),
// 与 ':' 联想面板同源同表, 保证"联想可选中 ⇔ 即时可替换"行为一致
import { EMOJI_SUGGEST } from './EmojiSuggestData';
import { isVoiceTooShort, isVoiceLockPan, voiceFinishAction, VoiceTimer, TGRecordMode } from '@tgoh/utils';
import { ThemeManager } from '@tgoh/uicomponents'; // R40 FIX-14: 深色轨判定 (同 MessageBubble)
import { TGMediaPanels } from '../../ui/panels/TGMediaPanels';
import { TGComposePanel } from '../../ui/panels/TGComposePanel';
import { TGComposeOverlays } from '../../ui/panels/TGComposeOverlays';
import { TGComposeTopBars } from '../../ui/panels/TGComposeTopBars';
// R21-35a: 位置发送面板 (GPS 定位 + 地图缩略图; 原手输坐标行入口迁入)
import { TGLinkPreviewPicker } from '../../ui/panels/TGLinkPreviewPicker';
import { ComposerAttach } from './ComposerAttach';
import { SendFilesBox, PendingSendFile, SendFilesOptions } from './SendFilesBox';
import { copyPickerUriToCache } from '@tgoh/utils';
import { SendMenuOptions, defaultSendMenuOptions } from '../../ui/panels/TGSendMenu';
import { ComposerDraftManager, DraftReplyRef } from './ComposerDraftManager';
import { ComposerOptions } from './ComposerOptions';
import { TGWebPagePreview } from '../../message/row/TGWebPagePreview';
import { UploadItem } from './UploadProgressRowView';
import { ComposerSendFlow, SlowModeBlockState } from './composer/ComposerSendFlow';
import { ComposerPermission } from './composer/ComposerPermission';
import { ComposerUploadProgressList } from './composer/ComposerUploadProgressList';
import { ComposerClearOverlay } from './composer/ComposerClearOverlay';
import { ComposerTtlButton } from './composer/ComposerTtlButton';
import { ComposerRecordTtlButton } from './composer/ComposerRecordTtlButton';

/** 预上传作业 (R2-1 impl-04: 文件 + 预声明 file_id; fid=0 声明失败, 由发送链路 TDLib 自动上传兜底)。
 *  具名接口替代内联对象类型 (ArkTS 严格模式禁 obj-literals-as-types) */
interface PreuploadJob {
  f: PendingSendFile;
  fid: number;
}

/**
 * 上传进度条目 (B7: 由 TDLib 上传进度事件流驱动, 见 Composer 上传进度追踪区)。
 * 发送本地文件 (inputFileLocal) 时 TDLib 内部自动上传, 经文件更新广播:
 *   file.remote.is_uploading_active / uploaded_size / is_uploading_completed;
 * 上传中 local.path 保留源路径 → 文件名可显示; 本地文件 file.id 对路径稳定。
 * UploadItem 类与 UploadProgressRowView 组件已移至 ./UploadProgressRowView (A08 P1 修复)。
 */

/**
 * 消息输入栏 (PC 风, tdesktop 对照)
 * 拆分历程: 附件菜单 → TGAttachMenu, 富文本格式条 → TGFormatBar,
 * 回复预览 → TGReplyPreviewBar, 权限提示 → TGPermissionBanner, emoji/贴纸/GIF 切换 → TGComposerToolbar,
 * 开关行 → TGComposerToggles, 慢速模式 → TGSlowModeIndicator, 发送按钮 → TGSendButton,
 * 录音态 → TGVoiceStatusBar, @提及 → TGMentionPanel, emoji 联想 → TGEmojiSuggest,
 * hashtag 联想 → TGHashtagSuggest, 投票 → TGPollPanel, Bot 命令菜单 → TGBotCommands
 * 模块化: emoji 短码联想表 → EmojiSuggestData, 纯函数 → ComposerUtils,
 * 联想/补全纯逻辑 → ComposerSuggest, 联想域纯数据/委托 → ComposerSuggestData,
 * 语音录制纯逻辑 → ComposerVoice,
 * 附件发送链路 → ComposerAttach, 草稿三态机 → ComposerDraftManager,
 * 选项域纯逻辑 (TTL/SendAs/慢速/一次性开关) → ComposerOptions,
 * 发送链/按键判定 → ComposerSendFlow, 写权限/禁言检查 → ComposerPermission,
 * 3 面板浮层 → TGMediaPanels, 输入行 → TGComposePanel, 浮层组 → TGComposeOverlays,
 * R65-G4: 内联 UI 块 → ComposerUploadProgressList / ComposerClearOverlay /
 * ComposerTtlButton / ComposerRecordTtlButton,
 * 投票创建全流程 → TGPollComposer
 */

/**
 * PC 风编辑框 (参照 tdesktop history/history_compose)
 * - 多行 TextArea + 贴纸按钮 + 附件按钮 + 发送按钮
 * - Enter 发送 (拦截换行), Shift+Enter 换行 (由 TextArea 默认行为接管)
 * - 回复/编辑预览条 (顶部)
 * - 附件: 相册(多选) / 文件
 */
@ComponentV2
export struct Composer {

  /** forceReply 键盘激活时输入区占位文案 (History 数据层代理; 纯字段读取无副作用。
   *  build 内不可声明局部变量 → 以方法取值, 每帧 build 求值一次, 与原内联调用语义一致) */
  private forceReplyPh(): string {
    return History.getInstance().getForceReplyPlaceholder();
  }

  // ===== R40 FIX-14: 输入区主题化 (会话表情主题消费; 主题数据面见 ChatThemeStore) =====

  /** 十六进制颜色按比例混合 (base 为底, over 覆盖 ratio; 结果 '#RRGGBB'; 纯数值运算,
   *  不依赖 Color 混色 API; 与 MessageBubble.mixHex 同实现 (两文件独立, 禁改清单约束) */
  private mixHex(base: string, over: string, ratio: number): string {
    const br = parseInt(base.substring(1, 3), 16);
    const bg = parseInt(base.substring(3, 5), 16);
    const bb = parseInt(base.substring(5, 7), 16);
    const or = parseInt(over.substring(1, 3), 16);
    const og = parseInt(over.substring(3, 5), 16);
    const ob = parseInt(over.substring(5, 7), 16);
    const r = Math.round(br + (or - br) * ratio);
    const g = Math.round(bg + (og - bg) * ratio);
    const b = Math.round(bb + (ob - bb) * ratio);
    return '#' + r.toString(16).padStart(2, '0') + g.toString(16).padStart(2, '0') + b.toString(16).padStart(2, '0');
  }

  /** 输入区背景色 (FIX-14: 会话表情主题优先 — 主题主色 (渐变 start) 低比例混入输入区底衬,
   *  玻璃输入行 (pc_header_glass) 透出淡主题色; 底衬 pc_header #F0F2F5/#171A1F 硬编码对应
   *  resources (输入行视觉在 TGComposePanel 组件内, 禁改清单外, 故以根 Stack 底衬 tint 承载);
   *  未知/未设置主题 → 透明回落既有底衬 (同 R39 FIX-04 回退语义);
   *  tick 为 @Local 依赖载体 (同 HistoryPanel.chatBgGradient 先例), 主题变更经 themeTick
   *  自增触发重渲染; 切会话/切号查表自然回落, 无残留) */
  private composerBgColor(tick: number): ResourceColor {
    const chatId = Dialogs.getInstance().getSelectedId();
    const g = ChatThemeStore.instance.gradientOf(chatId, ThemeManager.instance.isDark);
    if (g !== null) {
      return this.mixHex(ThemeManager.instance.isDark ? '#171A1F' : '#F0F2F5', g.start,
        ThemeManager.instance.isDark ? 0.25 : 0.18);
    }
    return Color.Transparent;
  }

  /** Y21 (R53, R52 遗留 P2 销项): 软键盘避让底部垫高 (vp) — 键盘弹起时输入区根 Stack
   *  margin 上移, 防 TextArea 被键盘遮挡 (沉浸式全屏窗口系统不自动避让, 见 EntryAbility
   *  setWindowLayoutFullScreen 批注)。数据源 = HistoryPanel 订阅 window.on('keyboardHeightChange')
   *  后经 keyboardInset() 计算下传 (compact 1 栏减底部 dock 高, 见 HistoryPanel 批注);
   *  0 = 键盘收起/非触屏。margin 而非 padding: 不改自身尺寸, Stack 内 position 锚点与
   *  onAreaChange 实测 (stackW/stackH) 均不受影响, 上方消息区 layoutWeight(1) 吸收高度差 */
  @Param bottomInset: number = 0;
  // R49 F27 (R48 A17 P2-1): 第 4 参 linkPreviewUrl — 手动选中预览 URL (linkPreviewManual 置位时
  // 非空), 发送侧显式锁定所选链接 (tdesktop WebPageDraft.manual 语义); 自动检测/编辑模式传空串
  // R55 FIX-07 (T1-4): 第 5 参 remindAt — 定时提醒时间 (unix 秒; 0=即时发送), 发送时透传
  // History.sendTextEx 第 5 参 (fix-06 契约, 默认 0 兼容旧调用); 由 HistoryPanel 绑定消费
  @Param sendText: (text: string, silent: boolean, disableLinkPreview: boolean, linkPreviewUrl: string, remindAt: number) => void = () => {};
  @Local text: string = '';
  /** 超长消息标记 (文本超过 4096 字符 → 显示『发送为文件』提示行) */
  @Local overLength: boolean = false;
  @Local showStickers: boolean = false;
  @Local showEmoji: boolean = false;
  @Local showGifs: boolean = false;
  @Local showAttachMenu: boolean = false;
  /** 附件发送确认框 (B6: 附件菜单选中后先确认再发送; 列表/移除/计数在 SendFilesBox 内, 确认后走现有发送链路;
   *  05-1: 确认框经 onSend 第二参回传发送选项 caption/sendAsPhoto/压缩/spoiler, 本组件合并后透传发送链) */
  @Local showSendFilesBox: boolean = false;
  /** 待确认发送文件 (附件选择后暂存; 发送/取消后清空) */
  @Local pendingFiles: PendingSendFile[] = [];
  /** 富文本格式条显隐 (附件菜单"格式排版"展开/收起; 用户要求格式工具收进扩展) */
  @Local showFormatBar: boolean = false;
  @Local composeState: ComposeState = { mode: 0, targetId: 0, targetText: '', targetName: '', quoteMode: false, quoteText: '' };
  /** 编辑态引用块透传 (R22 12-2b): 被编辑消息的服务端引用块片段 (replyQuoteText) 与偏移 —
   *  composeCb 编辑态 (mode=2) 按 targetId 反查捕获; 预览条 quoteText 优先显示引用片段
   *  (PC: 编辑带引用块回复的消息时预览条展示引用块本身); 非编辑态恒空串 */
  @Local editQuoteText: string = '';
  @Local editQuotePosition: number = 0;
  /** 编辑保存待确认标志: doSend 编辑模式置位, 等 History 编辑成功回流 (cancelCompose → composeCb mode 0) 后清空输入框;
   *  编辑失败时 History 保留编辑态不回流, 输入内容不丢 (修复"保存失败静默丢内容"); Esc 取消时先复位防误清空 */
  private editSavePending: boolean = false;
  // ==================== 输入历史 (03-5, tdesktop field_history 简化) ====================
  /** 本地已发送文本 (↑ 回溯源; 非编辑模式 doSend 记录, 相邻去重, 上限 50) */
  private sentHistory: string[] = [];
  /** 回溯游标 (0=最新, 递增=更旧; -1=未在回溯)。用户手动编辑回溯文本 → 复位 (见 onTextChange) */
  private histCursor: number = -1;
  // 投票创建面板状态 (面板内容状态/提交逻辑 → TGPollComposer)
  /** 投票面板显隐回调 (R57: 面板渲染上移到 HistoryPanel 根, 本处仅透传显隐) */
  @Param onPollOpen: () => void = () => {};
  @Param onPollClose: () => void = () => {};
  /** R21-35a/35b: 位置发送面板显隐回调 (R57: 面板渲染上移到 HistoryPanel 根, 本处仅透传) */
  @Param onLocationPanelOpen: () => void = () => {};
  @Param onLocationPanelClose: () => void = () => {};
  @Local recordingVoice: boolean = false;
  /** F15 (R49) / R50 A6: 录制起始会话锚定 (语音/视频录制开始快照 getSelectedId) — 发送前
   *  校验当前会话一致, 防 Composer 单例跨会话持久时 sendVoicePath/sendVideoNotePath 读新
   *  会话错发 (语音 R48 A08 §5-1 方案 A; 视频 R49-L5 观察项 c 同款接线) */
  private recordChatId: number = 0;
  /** 语音录制上滑锁定态 (锁定后松开不结束, 点击发送) */
  @Local voiceLocked: boolean = false;
  /** 录音时长 (ms, 录制计时显示) */
  @Local voiceDurationMs: number = 0;
  /** 当前按住手势是否已接管录音 (长按/上滑按下置位, 松手复位) */
  private voicePressActive: boolean = false;
  /** 录音开始时间戳 (计时用) */
  private voiceStartTs: number = 0;
  /** 录音计时器 (骨架 → ComposerVoice.VoiceTimer, 回调持有组件状态) */
  private voiceTimer: VoiceTimer = new VoiceTimer();
  /** 录音启动期间(权限申请等异步)已松手 → 启动后立即丢弃 */
  private voiceCancelPending: boolean = false;
  // ==================== 视频消息录制 (05-2/09-1, 与语音互斥状态机) ====================
  /** 当前录制类型 ('voice'|'video'; TGRecordButton 长按切换菜单上抛; P3: 持久化 recordVideoMessages) */
  @Local recordMode: TGRecordMode = 'voice';
  /** 视频消息录制中 (取景预览 XComponent 随此挂载) */
  @Local recordingVideo: boolean = false;
  /** 视频录制上滑锁定态 (语义同 voiceLocked) */
  @Local videoLocked: boolean = false;
  /** 视频录制时长 (ms, 计时显示) */
  @Local videoDurationMs: number = 0;
  /** 视频取景 surface 是否已接管 (语义同 voicePressActive) */
  private videoPressActive: boolean = false;
  /** 视频录制开始时间戳 (计时用) */
  private videoStartTs: number = 0;
  /** 视频录制计时器 (与 voiceTimer 互斥, 同时仅一个运行) */
  private videoTimer: VoiceTimer = new VoiceTimer();
  /** 视频录制启动期间(等待 surface/相机权限等异步)已松手 → 启动后立即停止丢弃 */
  private videoCancelPending: boolean = false;
  /** 60s 上限自动停止已触发 (R49 F16: 防计时器 500ms 粒度重入 + 松手取消竞态) */
  private videoAutoStopped: boolean = false;
  /** 视频取景 XComponent surface (TGRecordButton.onPreviewSurfaceReady 注入, 供 RoundVideoRecorder.start) */
  private videoSurfaceId: string = '';
  /** 会话写权限受限 (被禁言/仅管理员可发言时提示并拦截发送) */
  @Local writeRestricted: boolean = false;
  @Local writeRestrictText: string = '';
  /** 权限检查的会话守卫 (避免 dialogs 频繁变更时重复 RPC) */
  private lastPermChatId: number = -1;
  /** 最近一次权限评估的 can_send_basic_messages 结果 (与 lastPermChatId 配对; 权限回流
   *  事件/切会话重查共用基准, 值变化才更新横幅 — 禁言/解除禁言实时生效, 不必等切会话) */
  private lastPermCanSend: boolean = true;
  @Local showSchedule: boolean = false;
  /** 位置发送输入区 */
  @Local showLocationInput: boolean = false;
  @Local locLat: string = '';
  @Local locLng: string = '';
  /** 无声发送开关 (开启后发送的消息接收方不响铃, tdesktop SendMenu 能力) */
  @Local silentSend: boolean = false;
  /** 禁用链接预览开关 (tdesktop compose bar 选项) */
  @Local disableLinkPreview: boolean = false;
  /** R55 FIX-07 (T1-4): 待发送的定时提醒时间 (unix 秒; 0=即时发送)。
   *  生产者 = TGSendMenu「提醒我」选中 → onSend 第二参 options.remindAt (宿主 TGComposePanel
   *  透传接线属禁改清单, 未落地; 本组件 onSend 绑定已按 (text, options) 前向兼容接收, 接线后
   *  自动生效, 见 status-fix-07 报告)。一次性语义: doSend 发送后复位 (同 silentSend/链接预览) */
  private pendingRemindAt: number = 0;
  /** R9-17-1 链接实时预览: 当前正在预览的 URL (空=无预览卡)。
   *  输入 500ms 防抖提取 URL → getLinkPreview → 输入行上方预览卡 (复用 TGWebPagePreview
   *  removable 模式, ✕ 移除); 移除后同一 URL 不再自动请求 (tdesktop WebPageDraft.removed),
   *  发送时经 effectiveDisableLinkPreview 联动 link_preview_options.is_disabled (本条消息不带预览) */
  @Local linkPreviewUrl: string = '';
  /** 预览数据 (undefined=无预览卡/加载中; thumbPath 由 MediaStore 下载后回填) */
  @Local linkPreviewData: TGWebPage | undefined = undefined;
  /** getLinkPreview 请求在途 (加载态卡片: 链接 + "正在加载") */
  @Local linkPreviewLoading: boolean = false;
  /** 用户已移除预览 (tdesktop WebPageDraft.removed 语义): 同一 URL 不再自动请求, 换新链接才恢复 */
  private linkPreviewRemoved: boolean = false;
  /** R49 F27 (R48 A17 P2-1): 预览 URL 为用户手动选中 (tdesktop WebPageDraft.manual 语义) —
   *  预览卡循环切换/候选弹层选中置位, 自动检测回落/移除/全清复位; 发送时据此透传
   *  linkPreviewOptions.url 锁定所选链接 (否则服务端按文本首链重新生成预览, 多候选场景所见非所得) */
  private linkPreviewManual: boolean = false;
  /** 请求令牌 (过期响应丢弃: 连续输入/移除/切会话, inlineSeq 同款模式) */
  private linkPreviewSeq: number = 0;
  /** 防抖定时器 (500ms; getLinkPreview 官方注释 "Do not call this function too often" → 防抖是硬要求) */
  private linkPreviewTimer: number = -1;
  /** R30-17-5 二期: 链接预览候选弹层显隐 (预览卡序号前缀 badge 点击打开;
   *  ✕/选中切换/候选失效/预览卡消失 关闭; 与链接行行内循环切换并存, 双入口同走 loadLinkPreview) */
  @Local linkPickerVisible: boolean = false;
  /** R30-17-5 二期: 弹层候选预览缓存 (URL → webPage; 弹层行缩略图/标题展示)。
   *  getLinkPreview 频率受限 (tl:14588 "Do not call this function too often") → 弹层不预取全量候选,
   *  切换一次积累一条; 整体替换 Map 实例触发 @Local 刷新 (同 HistoryPanel.senderRoleCache 模式) */
  @Local previewCache: Map<string, TGWebPage> = new Map();
  /** R34-17-5 三期: 弹层候选加载失败集 (getLinkPreview 404/网络失败; tdesktop 失败缓存 null 语义
   *  的可见化 — 弹层行显示"无预览"提示, 供继续选择其它候选; 失败候选不自动重试, 仅显式再选重试
   *  (getLinkPreview 频率受限); 整体替换 Set 实例触发 @Local 刷新 (同 TGInlineKeyboard.pendingKeys) */
  @Local previewFailed: Set<string> = new Set();
  /** TTL (自动删除) 选择框展开态; ttlSeconds 为当前会话聊天级自动删除时间 (秒, 0=关闭/未选)。
   *  选择后经 setChatMessageAutoDeleteTime 落盘 (服务端持久), 本会话后续消息均按档位自动删除;
   *  未选/关闭 → 发送路径零改动 (G06 D42/D44) */
  @Local ttlMenuVisible: boolean = false;
  @Local ttlSeconds: number = 0;
  /** TTL 设置归属会话守卫 (异步失败回滚时防误伤新会话状态) */
  private ttlChatId: number = 0;
  /** 录音消息 (语音/视频) 逐条自毁 TTL: recordTtlSeconds 为本次录音待发送消息的
   *  self_destruct_time (秒, 0=关闭/默认; tdesktop 语音消息计时器语义)。
   *  入口仅私聊渲染 (History.sendVoicePath/sendVideoNotePath 内 messageSelfDestructTypeTimer
   *  仅私聊, td_api.tl:5785/6040); 发送/丢弃/切会话后重置为 0 — 一次性, 不跨消息记忆 */
  @Local recordTtlSeconds: number = 0;
  @Local recordTtlMenuVisible: boolean = false;
  /** 输入区 Stack 实测尺寸 (TTL 按钮锚定输入行顶部右侧定位用) */
  @Local stackW: number = 0;
  @Local stackH: number = 0;
  /** FIX-14 (R40): 会话表情主题变更 tick (ChatThemeStore.onChange 驱动; 仅当前选中会话变更时自增,
   *  经 composerBgColor 的 @Local 依赖 → 输入区背景重渲染; 主题按会话维度缓存于 ChatThemeStore,
   *  背景按当前会话 chatId 实时查表 → 切会话/切号天然回落默认, 无残留) */
  @Local themeTick: number = 0;
  /** FIX-14: 主题变更回调 — 事件会话 == 当前选中会话才自增 (输入区背景按当前会话查主题;
   *  回调比对选中会话 id, 非当前会话的主题变更不触发重渲染) */
  private themeCb: (chatId: number) => void = (chatId: number) => {
    if (chatId === Dialogs.getInstance().getSelectedId()) {
      this.themeTick++;
    }
  };
  /** 慢速模式倒计时 (秒, 0=可发送; 发消息后设为群慢速延时) */
  @Local slowModeCountdown: number = 0;
  /** 当前群慢速模式延时 (从 TGChat.slowModeDelay 获取) */
  @Local slowModeDelay: number = 0;
  /** Bot命令菜单 */
  @Local botCommandsVisible: boolean = false;
  @Local botCommands: BotCommandItem[] = [];
  /** X.5: 输入框控制器 (富文本标记按光标位置插入)。
   *  TextAreaController (官方语义): 须在 TextArea 组件内 bindController 绑定后调用其方法,
   *  未绑定/未挂载时调用抛异常 → 各调用点 try/catch 兜底 (getCursor :675 / insertFormatPair :2554) */
  private taController: TextAreaController = new TextAreaController();
  /** 输入行实测高度 (vp; TGComposePanel onAreaChange 跟踪, TextArea 多行撑高时 >64,
   *  默认 64 = TextArea minHeight 44 + 行 padding 20)。
   *  用途: ① ✕ 清空按钮覆盖层高度与定位 (y = stackH - inputRowHeight, 见 build 覆盖层);
   *  ② TGComposeOverlays / TTL 按钮等浮层以 y = stackH - inputRowHeight 锚定输入行顶。
   *  ③ TGMediaPanels 已改 bindSheet 承载 (R57 后), 不再消费本值 — 面板高由 Sheet 侧自算。
   *  @Local: onAreaChange 更新需触发重渲染, 覆盖层/浮层锚点才实时跟随 */
  @Local inputRowHeight: number = 64;
  // @提及成员选择
  @Local mentionVisible: boolean = false;
  @Local mentionMembers: TGUser[] = [];   // 过滤后的显示列表
  private mentionTimer: number = -1;
  // emoji 联想 (:前缀, 500ms 防抖)
  @Local emojiSuggestVisible: boolean = false;
  @Local emojiSuggestions: string[] = [];
  private emojiSuggestTimer: number = -1;
  // hashtag 联想 (#前缀, 从会话最近消息提取; 与 emoji ':' 联想互斥)
  @Local hashtagSuggestVisible: boolean = false;
  @Local hashtagSuggestions: string[] = [];
  private hashtagSuggestTimer: number = -1;
  // 贴纸建议 (tdesktop 语义: 整段文本为单个 emoji 且最近贴纸匹配 → 横条; 与 ':'/'#'/'@' 联想互斥)
  @Local stickerSuggestVisible: boolean = false;
  @Local stickerSuggestions: StickerItem[] = [];
  private stickerSuggestTimer: number = -1;
  /** 最近贴纸缓存 (会话级懒加载, 用户级数据非会话相关) */
  private recentStickers: StickerItem[] = [];
  private recentStickersLoaded: boolean = false;
  /** 贴纸建议请求令牌 (过期响应丢弃: 连续输入/互斥收起, inlineSeq 同款模式) */
  private stickerSeq: number = 0;
  // Inline bot 内联结果 (输入 @bot query, 浮层结果点击直接发送)
  @Local inlineVisible: boolean = false;
  @Local inlineItems: InlineBotItem[] = [];
  @Local inlineLoading: boolean = false;
  @Local inlineHasMore: boolean = false;
  private inlineBotUserId: number = 0;
  private inlineBotUsername: string = '';
  private inlineSeq: number = 0;        // 过期响应丢弃 (切换会话/连续输入)
  private inlineTimer: number = -1;
  /** 联想/建议/Inline 纯数据域 (拆分 → ComposerSuggestData: 成员全量缓存/查询词/分页游标与复位,
   *  无 UI 依赖; 面板可见性 @Local/防抖定时器/@Local 渲染数据仍留本组件) */
  private suggestData: ComposerSuggestData = new ComposerSuggestData();
  // SendAs 以其他身份发送 (超级群/频道多管理员)
  @Local sendAsVisible: boolean = false;
  @Local sendAsCurrent: number = 0;
  @Local sendAsSenders: ChatMessageSender[] = [];

  /** 修饰键跟踪 (Ctrl+Enter 反向发送; 切会话时清空防跨会话残留) */
  private keyMods: Set<number> = new Set<number>();
  /** Shift 修饰键跟踪 (Shift+Enter 恒换行; 与 keyMods 分离, 避免进入 Ctrl 的发送判定) */
  private shiftMods: Set<number> = new Set<number>();

  /** 发送链纯逻辑 (拆分 → ComposerSendFlow: doSend 文本主链 / onEditorKey 按键判定;
   *  键码常量 (KEY_ENTER/KEY_ESC/KEY_ARROW_*) 随判定逻辑迁入; @Local 读写与 UI 提示经回调注入,
   *  类自身无状态 — ComposerAttach/ComposerDraftManager/ComposerOptions 同款模式) */
  private sendFlow: ComposerSendFlow = new ComposerSendFlow({
    getText: (): string => this.text,
    setText: (text: string): void => { this.text = text; },
    setOverLength: (over: boolean): void => { this.overLength = over; },
    resetSuggestPanels: (): void => { this.resetSuggestPanels(); },
    closeInlinePanel: (): void => { this.closeInlinePanel(); },
    isWriteRestricted: (): boolean => this.writeRestricted,
    showToast: (message: string): void => {
      this.getUIContext().getPromptAction().showToast({ message: message });
    },
    rs: (key: string, fallback: string, ...args: Array<string | number>): string =>
      rs(key, fallback, ...args),
    slowModeBlockedState: (): SlowModeBlockState => this.options.slowModeBlockedState(),
    isEditing: (): boolean => this.composeState.mode === 2,
    setEditSavePending: (pending: boolean): void => { this.editSavePending = pending; },
    cancelChatAction: (): void => { this.cancelChatAction(); },
    sendTextCb: (text: string, silent: boolean, disableLinkPreview: boolean, linkPreviewUrl: string, remindAt: number): void => {
      this.sendText(text, silent, disableLinkPreview, linkPreviewUrl, remindAt);
    },
    getSilentSend: (): boolean => this.silentSend,
    effectiveDisableLinkPreview: (): boolean => this.effectiveDisableLinkPreview(),
    getLinkPreviewManual: (): boolean => this.linkPreviewManual,
    getLinkPreviewUrl: (): string => this.linkPreviewUrl,
    getPendingRemindAt: (): number => this.pendingRemindAt,
    setPendingRemindAt: (remindAt: number): void => { this.pendingRemindAt = remindAt; },
    clearLinkPreview: (): void => { this.clearLinkPreview(); },
    resetOneShotToggles: (): void => { this.options.resetOneShotToggles(); },
    pushSentHistory: (text: string): void => { this.pushSentHistory(text); },
    getSlowModeDelay: (): number => this.slowModeDelay,
    beginSlowModeCountdown: (delay: number): void => { this.options.beginSlowModeCountdown(delay); },
    invalidateDraftPending: (): void => { this.draftMgr.invalidatePending(); },
    clearCloudDraft: (chatId: number): void => { this.draftMgr.clearCloudDraft(chatId); },
    keyMods: this.keyMods,
    shiftMods: this.shiftMods,
    isAnyMediaPanelOpen: (): boolean => this.showEmoji || this.showStickers || this.showGifs,
    closeMediaPanels: (): void => {
      this.showEmoji = false;
      this.showStickers = false;
      this.showGifs = false;
    },
    historyBack: (): boolean => this.historyBack(),
    historyForward: (): boolean => this.historyForward(),
    getComposeMode: (): number => this.composeState.mode,
  });

  /** 附件发送链路 (拆分 → ComposerAttach; @Local 读写/UIContext 提示经回调注入, 类自身无状态) */
  private attach: ComposerAttach = new ComposerAttach({
    slowModeBlocked: (): boolean => this.slowModeBlocked(),
    rs: (key: string, fallback: string, ...args: Array<string | number>): string =>
      rs(key, fallback, ...args),
    // 轻提示 (代表位置, 全文件同款): 经 UIContext.getPromptAction() 组件内范式 (r34-lessons §5,
    // 优于 API 12+ 弃用的全局 promptAction); 官方语义: 同屏仅一条, 新调用顶掉未消失的旧提示
    showToast: (message: string): void => {
      this.getUIContext().getPromptAction().showToast({ message: message });
    },
    closeAttachMenu: (): void => { this.showAttachMenu = false; },
    // B6: 附件已选择 → 先转物理路径 (R2-C05, 见 convertPickerFiles) 再打开确认框, 不再直接发
    onFilesPicked: (files: PendingSendFile[]): void => {
      this.convertPickerFiles(files);
    },
    isWriteRestricted: (): boolean => this.writeRestricted,
    onTextSent: (id: number): void => {
      this.text = '';
      this.overLength = false;
      this.draftMgr.invalidatePending();
      // O-04: 发送为文件等外部直清路径统一走 clearCloudDraft (刷新落盘标记, 防旧回执闪回已发送文本)。
      // RS-5 回归修复: 判空用 !== 0 — chat_id 可为负 (群组/频道), 原 > 0 把群聊"发送为文件"
      // 后的云端草稿清除跳过 (旧代码无条件清, 拆分引入的回退)
      if (id !== 0) this.draftMgr.clearCloudDraft(id);
    },
    onLocationSent: (): void => {
      this.showLocationInput = false;
      this.locLat = '';
      this.locLng = '';
    },
    insertClipboardText: (text: string): void => { this.insertClipboardText(text); },
    // @kit.AbilityKit common.Context (官方语义): getHostContext() 返回 UIContext 宿主 Context
    // (API 12+), 组件未挂载时可能 undefined → 消费方须判空 (rs() 内已判); 此处断言到 common.Context
    getHostContext: (): common.Context => this.getUIContext().getHostContext() as common.Context,
    // promptAction.showActionMenu (官方语义): 弹操作菜单, resolve 返回 {index: 点中按钮下标,
    // isSuccessful}; 点空白/取消 → reject 错误码 13900010 (与 picker 同码, F18 须区分,
    // kit-arkui.md §4.1); buttons 上限 6 项 (ComposerAttach:461 先例)
    showActionMenu: (options: promptAction.ActionMenuOptions): Promise<promptAction.ShowDialogSuccessResponse> => {
      return this.getUIContext().getPromptAction().showActionMenu(options);
    },
  });

  // ==================== 上传进度追踪 (B7: 上传进度事件流) ====================
  /** 上传条目真源 (fileId → 条目; 上传进度回调实时更新, 非渲染数据) */
  private uploadMap: Map<number, UploadItem> = new Map<number, UploadItem>();
  /** 上传进度渲染快照 (100ms 节流整组替换触发重渲染) */
  @Local uploads: UploadItem[] = [];
  /** 渲染节流时间戳 (与上传进度高频事件解耦, 防每 ~50ms 一次整组渲染) */
  private lastUploadUiTs: number = 0;
  /** 已完成条目的待移除时间表 (fileId → 完成时间戳; 上传完成后延迟 1.2s 移除) */
  private uploadDoneAt: Map<number, number> = new Map<number, number>();
  private uploadDoneTimer: number = -1;
  /** R2-1 impl-04: 已进入发送阶段 (sendMessage/sendMessageAlbum 请求已发出) 的 fileId。
   *  cancelPreliminaryUploadFile 仅对 preliminaryUploadFile 预上传生效 (td_api.tl:13804 注释
   *  "Supported only for files uploaded by using preliminaryUploadFile"), 发送中取消会中断
   *  消息上传致发送失败 → 此类条目的取消按钮只做本地移除。条目移除时同步清理。 */
  private uploadSent: Set<number> = new Set<number>();
  /** R2-1 impl-04: 用户主动取消预上传的 fileId。等待上传完成后再发送的链路据此跳过
   *  对应文件 (防取消后 60s 超时兜底仍误发)。条目移除时同步清理。 */
  private uploadCancelled: Set<number> = new Set<number>();
  /** R49 F60 (B19-04): 在途上传动作轮询的停止函数集 (reportUploadProgress 的 1s
   *  setInterval; 切号时统一停止 — 轮询闭包捕获旧账号选中 chatId, 继续运行会经新账号
   *  连接向旧 chatId 发上传动作; 正常收尾的 stop 会自删, 防集合累积) */
  private uploadActionStops: Set<() => void> = new Set<() => void>();

  private composeCb: (s: ComposeState) => void = (s: ComposeState) => {
    // R29-17-2: 进入/退出编辑模式判定用上一态 (赋值后 this.composeState 已是新态)
    const prevMode: number = this.composeState.mode;
    this.composeState = s;
    // 编辑模式: 预填文本 (03-3: targetText 由消息行经 startEdit 直接携带 — 正文或媒体 caption,
    // 不再按 targetId 从 History.getMessages() 反查, 列表未加载时编辑框不再空白)
    if (s.mode === 2) {
      this.text = s.targetText;
      this.overLength = s.targetText.length > 4096;
      // R22 12-2b: 编辑态透传引用块 — 被编辑消息带服务端引用块 (replyQuoteText) 时捕获,
      // 预览条 quoteText 优先显示引用片段 (PC 语义); 消息不在当前窗口/无引用块 → 空
      const em = History.getInstance().getMessages().find((m: TGMessage): boolean => m.id === s.targetId);
      if (em !== undefined && em.replyQuoteText.length > 0) {
        this.editQuoteText = em.replyQuoteText;
        this.editQuotePosition = em.replyQuotePosition;
      } else {
        this.editQuoteText = '';
        this.editQuotePosition = 0;
      }
      // R29-17-2 编辑预览控制: 编辑带预览消息 → 保留原预览卡 (可 ✕ 移除, 发送时
      // editMessageText 带 link_preview_options.is_disabled=true); 原消息无预览 → 清空。
      // 编辑模式不做实时 getLinkPreview (预览仅保留/移除, 不重新生成 — tdesktop draft.manual 语义)。
      // 原 R9-17-1 此处直接 clearLinkPreview — 编辑链路无 link_preview_options 透传, 17-2 已接线。
      const wp: TGWebPage | undefined = em !== undefined ? em.webPage : undefined;
      if (wp !== undefined && wp.url.length > 0) {
        this.linkPreviewUrl = wp.url;
        this.linkPreviewData = wp;
        this.linkPreviewLoading = false;
        // 重置移除标记: 普通模式移除预览后直接进入编辑, 不继承"已移除" (编辑预览控制独立,
        // 原消息预览默认保留, 用户可再 ✕ 移除)
        this.linkPreviewRemoved = false;
      } else {
        this.clearLinkPreview();
      }
    } else {
      // R22 12-2b: 非编辑态复位引用块透传 (回复/引用态无编辑引用; 取消同样复位)
      this.editQuoteText = '';
      this.editQuotePosition = 0;
      if (s.mode === 0) {
        // 取消回复/编辑: 保留输入框已输入文本 (草稿独立于回复态, 防 Esc 取消把草稿清空)
        this.overLength = this.text.length > 4096;
        // 编辑保存成功回流清空: 仅"曾发出保存请求"且 History 已退出编辑态 (编辑成功才 cancelCompose) 才清空;
        // 失败保持编辑态不触发本分支, Esc 取消已先复位标志 → 两种场景均不清空, 内容不丢
        if (this.editSavePending) {
          this.editSavePending = false;
          this.text = '';
          // R9-17-1: 编辑成功清空文本时同步清预览卡 (程序化变更不触发 onTextChange)
          this.clearLinkPreview();
        }
        // R29-17-2: 退出编辑模式 (Esc 取消/失败取消) 清除编辑态预览卡 — 输入框文本保留,
        // 但原消息预览卡不残留 (发送成功路径 editSavePending 已清, 此处兜底取消路径)
        if (prevMode === 2) {
          this.clearLinkPreview();
        }
      }
    }
    // 文本程序化变更 (非 onChange) 不触发联想检测, 手动收起贴纸建议防残留
    this.stickerSuggestVisible = false;
  };

  aboutToAppear(): void {
    History.getInstance().onComposeStateChanged(this.composeCb);
    // 订阅会话切换, 切换时 flush 旧草稿 + 加载新草稿 (此前仅 aboutToAppear 加载, 切会话残留旧文本)
    this.draftMgr.lastDraftChatId = Dialogs.getInstance().getSelectedId();
    Dialogs.getInstance().onChanged(this.draftWatchCb);
    // 先加载草稿, 后订阅 ComposerPrefill — R27-FIX-L2 (R26-L2/R26-F4-1) 时序修复:
    // observe 时 sticky 补发同步执行 prefillCb (写 this.text), 若订阅在前则同帧 loadDraft()
    // 无条件 setText (无草稿清空/有草稿覆盖) 把预填吞掉 → 冷启动深链 tg://msg?text= 预填丢失。
    // 把 loadDraft 挪到 observe 之前, 由 NotificationCenter 的 sticky 补发机制在草稿加载之后
    // 重放预填 → 预填后写胜出 (候选 b「loadDraft 后重写」的零代码形态: observe 补发即重放)。
    // 热路径不受影响: postSticky 有订阅者时即时投递, 时点恒在 select 同步扇出的 loadDraft 之后。
    this.draftMgr.loadDraft();
    // bot_command 点击 → 预填命令到输入框 (sticky 补发晚于 loadDraft, 见上批注)
    // R28-FIX-N1: 类型断言清理 — prefillCb 签名 (text:Object)=>void 与 EventCallback
    // (...args:Object[])=>void 直接兼容 (对齐 pollCreateCb/switchAccountCb 无 cast 惯例)
    NotificationCenter.getInstance().observe(TGEvent.ComposerPrefill, this.prefillCb);
    // R13 23-3: 机器人键盘 requestPoll → 打开投票创建面板
    NotificationCenter.getInstance().observe(TGEvent.PollCreateRequest, this.pollCreateCb);
    // 多账号切换 → 重注册 Dialogs 监听 (切号 dispose 清空监听器, 见 switchAccountCb)
    NotificationCenter.getInstance().observe(TGEvent.SwitchAccount, this.switchAccountCb);
    // R50 A5 (R48 B07-1): 退后台/熄屏自动停止录音 + AVRecorder 意外中断 UI 复位
    // (发布侧: EntryAbility.onBackground/screenOffCb / VoiceRecorder error 回调; 退订见 aboutToDisappear)
    NotificationCenter.getInstance().observe(TGEvent.BackgroundVoiceStop, this.backgroundVoiceStopCb);
    NotificationCenter.getInstance().observe(TGEvent.RecordAborted, this.recordAbortedCb);
    // 初始化慢速模式延时
    const dlg = Dialogs.getInstance().getSelected();
    this.slowModeDelay = (dlg && dlg.__tdChat) ? dlg.__tdChat.slowModeDelay : 0;
    // SendAs 懒加载 (超级群/频道多管理员; 幂等)
    this.options.refreshSendAs();
    // 同步聊天级自动删除时间 (TTL 按钮回显)
    this.options.syncTtlState();
    // 初始化写权限检查
    this.checkWritePermission();
    // 订阅上传进度事件流 (B7 上传进度追踪; Set 语义天然去重, 重复 appear 不叠加)
    UploadTracker.getInstance().onProgress(this.uploadCb);
    // FIX-14: 订阅会话主题变更 (主题变更广播 chatId, 归属当前会话才自增 themeTick 重渲染;
    // 销毁配对 removeChangeListener, 见 aboutToDisappear)
    ChatThemeStore.instance.onChange(this.themeCb);
    // 订阅会话权限事件回流 (updateChatPermissions: 禁言/解除禁言/仅管理员可发言切换 → 会话
    // 打开期间实时更新 writeRestricted 横幅, 不必等切会话; 退订见 aboutToDisappear)
    TDLibService.getInstance().onUpdate(this.permUpdateCb);
    // R9 (v3 闭环 #16): 挂载置位 Dispatcher L6 (sheetOpen) 查询快照 + L6 (closeSheet) 关闭句柄 —
    // aboutToDisappear 配对复位, 查询/关闭与组件生命周期同步 (防模块级粘滞布尔空消费返回键, 坑 #7 同族;
    // in-app 入口 Esc/←/左缘经 closeComposeSheets 关 Composer 域 Sheet, 与系统返回同动作, 契约 §2.1)
    registerComposeSheetSnapshot(() => this.isAnyComposeSheetOpen(), () => this.closeAllComposeSheets());
  }

  /** 多账号切换 → Dialogs.dispose() 已清空全部监听器 (含本组件的 draftWatchCb),
   *  MainWindow Ready→Ready 切号不重建本组件 → 必须在此重注册, 否则切号后草稿/输入态断链
   *  (对齐 HistoryPanel.switchAccountCb 重注册 Dialogs 的修法)。
   *  事件在 AccountManager.switchTo 末尾 post (dispose 之后), 重注册不会被再次清掉。 */
  private switchAccountCb: (index: Object) => void = (index: Object) => {
    Dialogs.getInstance().onChanged(this.draftWatchCb);
    // R19: History.dispose() 清空 composeListeners → 回复/编辑回流断链 (PC 多栏切号不重建
    // Composer, 不重注册则切号后回复/编辑条永不回流), 与 Dialogs 重注册同源同修
    History.getInstance().onComposeStateChanged(this.composeCb);
    // 复位草稿会话守卫 + 作废未落盘快照 + 清落盘标记 + 停定时器 (R49 F60 / A49-02):
    // 新账号首个 Dialogs notify 强制走"会话切换"分支 (flush 旧号在途草稿 + 加载新号草稿),
    // 防新旧账号选中会话 id 相同 (如同一私聊) 时守卫误判未切换 → 草稿不重载; 在途快照
    // 不 flush (flushDraft 会经新账号连接写入, 同 chatId 串号), 直接丢弃内存态
    this.draftMgr.resetAccount();
    // 复位写权限提示条 (被禁言/仅管理员可发言): 切号后强制重查 — lastPermChatId 复位为哨兵 -1
    // (与初值一致, 真实 chatId 恒不等于 -1), 防两账号选中同一会话 (chatId 相同) 时
    // checkWritePermission:798 的 lastPermChatId 守卫早退 → 旧账号禁言条跨号残留
    // (新账号可能已是管理员/未受限, 反之亦然)
    this.writeRestricted = false;
    this.writeRestrictText = '';
    this.lastPermChatId = -1;
    this.lastPermCanSend = true;
    // 复位回复/编辑态: 旧账号 composeState 残留会让编辑发送拿旧账号 targetId 走 editMessage 失败
    this.composeState = { mode: 0, targetId: 0, targetText: '', targetName: '', quoteMode: false, quoteText: '' };
    // R22 12-2b: 切号同步复位编辑态引用块透传 (旧账号引用片段防串号残留)
    this.editQuoteText = '';
    this.editQuotePosition = 0;
    this.editSavePending = false;
    // R9-17-1: 切号清空链接预览状态 (旧账号在途 getLinkPreview 经令牌作废丢弃)
    this.clearLinkPreview();
    // 切号复位全部面板开关与联想/内联面板 (附件/三面板/确认框/格式条/定时/位置/SendAs/Bot 命令/
    // TTL 菜单; 旧账号面板残留防串号 — draftWatchCb 首个 notify 亦有同复位, 此处立即生效)
    this.resetAllPanels();
    this.resetSuggestPanels();
    this.closeInlinePanel();
    // R49 F60 (B19-04): 切号复位 typing 节流标记 — 旧账号 chatActionActive 残留会让后续
    // cancelChatAction 对新账号选中会话发空取消动作 (无害但语义错位); 不补发取消,
    // 旧账号动作由服务端 5s 自动过期。先复位标记再走下方 F15 录音取消 (其内 cancelChatAction
    // 因 chatActionActive=false 不再发网络请求)
    if (this.typingTimer >= 0) {
      clearTimeout(this.typingTimer);
      this.typingTimer = -1;
    }
    this.chatActionActive = false;
    // R49 F60 (B19-04): 上传映射按账号作废 (对齐 MediaStore.dispose 语义) — 清空条目/
    // 完成时间表/发送态/取消集 + 停完成移除定时器 + 停上传动作轮询 (轮询闭包捕获旧账号
    // 选中 chatId, 继续运行会经新账号连接向旧 chatId 发上传动作; 旧账号在途上传的上传进度
    // 事件切号后不再广播 (仅活跃账号), 不会重建条目)
    UploadTracker.getInstance().disposeAccount();
    this.stopUploadActionPolling();
    this.uploadMap.clear();
    this.uploadDoneAt.clear();
    this.uploadSent.clear();
    this.uploadCancelled.clear();
    this.uploads = [];
    if (this.uploadDoneTimer >= 0) {
      clearTimeout(this.uploadDoneTimer);
      this.uploadDoneTimer = -1;
    }
    // F15 (R49): 切号自动取消录音 — 旧账号录音不跨号发送 (recordChatId 锚定; 新账号
    // Dialogs 通知的 draftWatchCb 切会话分支亦会触发, 此处立即取消, 消除切换窗口麦克风挂起)
    this.cancelActiveVoiceRecord();
    // R50 A6 (R49-L5 观察项 c): 切号自动取消进行中录像 — 与语音同款 (相机/麦克风释放,
    // 防旧账号录像跨号发送, R49 F16 自动停止计时器一并停止)
    this.cancelActiveVideoRecord();
  };

  /** 输入框预填回调 (TGEvent 305): 原样消费投递方文本, 不追加空格。
   *  尾随空格由投递方按场景携带 — switchInline 内联查询 (KeyboardButtonHandler.ets:238)
   *  载荷带空格便于继续输入; tg://msg?text 深链为完整消息文本, 原样预填对齐
   *  tdesktop (R26-F4-2: 消费者统一加空格会让深链预填显示 'text ') */
  private prefillCb: (text: Object) => void = (text: Object) => {
    const cmd = String(text ?? '');
    if (cmd.length > 0) {
      this.text = cmd;
      // R28-FIX-N1: 预填属程序化文本变更 (不触发 onTextChange) — 同步超长标记/收贴纸建议;
      // 含 URL 时手动触发链接预览检测 (对齐草稿恢复模式 R9-17-1)
      this.overLength = cmd.length > 4096;
      this.stickerSuggestVisible = false;
      this.detectLinkPreview(this.text);
      // 程序化文本变更刷新草稿快照 (防切会话 flushDraft 存旧快照)
      this.draftMgr.saveDraftDebounced();
    }
  };

  /** R13 23-3: 机器人键盘 requestPoll → 打开投票创建面板。载荷 {forceQuiz} 预留
   *  (requestPoll quiz 强制模式; TGPollComposer 当前无预填 props, 面板打开后由用户手动切 quiz,
   *  原 if(forceQuiz)/else 两分支完全相同 — 死分支已合并, 预留参数待后续消费) */
  private pollCreateCb: (payload: Object) => void = (payload: Object) => {
    this.onPollOpen();
  };

  /** R50 A5 (R48 B07-1 ①): 退后台/熄屏自动停止录音回调 (EntryAbility.onBackground/
   *  screenOffCb 发布 BackgroundVoiceStop)。录音态守卫 — 空闲 no-op (事件无条件发布);
   *  录音中 (recordingVoice) 与权限申请窗口 in-flight (voicePressActive) 均取消复位,
   *  同切会话/切号 (cancelActiveVoiceRecord) 语义 */
  private backgroundVoiceStopCb: () => void = () => {
    if (!this.recordingVoice && !this.voicePressActive) return;
    // 丢弃录音文件 + 释放麦克风 + 结束聊天动作 + 复位全部录音态 (含代际作废 in-flight start)
    this.cancelActiveVoiceRecord();
    try {
      this.getUIContext().getPromptAction().showToast({ message: rs('composer_voice_stopped_bg', '录音已停止') });
    } catch (e) {
      // 后台窗口不可用时 toast 失败静默 (可见性由系统行为决定, 【真机】定案)
    }
  };

  /** R50 A5 (R48 B07-1 ②) + R52 F041 补强: AVRecorder 意外中断回调 (VoiceRecorder/RoundVideoRecorder
   *  error → RecordAborted; 损坏临时文件已由录制器删除, 此处仅复位 UI 丢弃, 防把不完整
   *  M4A/MP4 当有效发送)。语音/视频双分支: 原实现仅处理语音分支, 视频录制意外中断
   *  (系统中止采集/编码器故障/权限吊销, RoundVideoRecorder.ets:132-146) 后 recordingVideo
   *  残留 true → 取景/计时/锁定 UI 不复位; cancelActiveVideoRecord 幂等 (代际守卫 + 全
   *  try/catch, 录制器自身 error 路径已 cancel 后重复调用无副作用) */
  private recordAbortedCb: () => void = () => {
    if (this.recordingVoice) {
      this.cancelActiveVoiceRecord();
      try {
        this.getUIContext().getPromptAction().showToast({ message: rs('composer_voice_aborted', '录音已中断，已丢弃') });
      } catch (e) {
        // toast 失败静默
      }
    } else if (this.recordingVideo) {
      this.cancelActiveVideoRecord();
      try {
        // 资源 key composer_video_aborted 未入库 (base/en_US string.json), rs 缺失回退字面量 (ResText 语义)
        this.getUIContext().getPromptAction().showToast({ message: rs('composer_video_aborted', '录像已中断，已丢弃') });
      } catch (e) {
        // toast 失败静默
      }
    }
  };

  /** 草稿三态机 (拆分 → ComposerDraftManager: 防抖快照 pendingDraft* → 落盘 → 回执标记
   *  draftFlushed*; 输入框 @Local 读写经回调注入, 草稿标记读写均经 draftMgr 委托) */
  private draftMgr: ComposerDraftManager = new ComposerDraftManager({
    getText: (): string => this.text,
    setText: (text: string): void => { this.text = text; },
    setOverLength: (over: boolean): void => { this.overLength = over; },
    isEditing: (): boolean => this.composeState.mode === 2,
    // FIX-49-1: 草稿元数据 (回复引用/光标位置) 随草稿快照保存、loadDraft 恢复 —
    // 回复状态真源是 History.composeState (mode=1), 快照只读; 恢复经 startReply 回流
    getReply: (): DraftReplyRef | null => this.composeState.mode === 1
      ? { targetId: this.composeState.targetId, targetText: this.composeState.targetText,
          targetName: this.composeState.targetName, quoteMode: this.composeState.quoteMode }
      : null,
    setReply: (ref: DraftReplyRef | null): void => {
      // 编辑态不恢复回复 (编辑文本不是会话草稿, 与 isEditing 守卫同语义);
      // 同目标幂等 (startReply 重发同值 composeCb 无副作用), 仅目标变化/取消才动作
      if (this.composeState.mode === 2) return;
      if (ref) {
        if (this.composeState.mode !== 1 || this.composeState.targetId !== ref.targetId) {
          History.getInstance().startReply(ref.targetId, ref.targetText, ref.targetName, ref.quoteMode);
        }
      } else if (this.composeState.mode === 1) {
        History.getInstance().cancelCompose();
      }
    },
    getCursor: (): number => {
      // getCaretOffset() 返回 CaretOffset {index,x,y} 对象 (API 11+, 用法同 insertFormatPair:2554),
      // 取 .index; 组件未挂载/无焦点异常 → -1=未知 (草稿恢复时落到末尾)
      try {
        return this.taController.getCaretOffset().index;
      } catch (e) {
        return -1;
      }
    },
    setCursor: (pos: number): void => {
      // 恢复: pos 有效 (0..文本长度) 定位; 未知/越界 → 文本末尾 (tdesktop 恢复草稿光标在末尾);
      // TextArea 未挂载 (启动 aboutToAppear 早于渲染) 时 caretPosition 抛 → 静默,
      // 光标不恢复但文本已恢复 (切会话等主路径组件已挂载, 正常定位)
      const target = (pos >= 0 && pos <= this.text.length) ? pos : this.text.length;
      try {
        this.taController.caretPosition(target);
      } catch (e) {
        // 组件未挂载时忽略
      }
    },
  });
  /** 选项域纯逻辑 (拆分 → ComposerOptions: TTL 档位/SendAs/慢速倒计时/一次性开关;
   *  @Local 读写与轻提示经回调注入, Dialogs/TDLibService 直调 — ComposerDraftManager 同款模式) */
  private options: ComposerOptions = new ComposerOptions({
    rs: (key: string, fallback: string, ...args: Array<string | number>): string =>
      rs(key, fallback, ...args),
    getTtlSeconds: (): number => this.ttlSeconds,
    setTtlSeconds: (seconds: number): void => { this.ttlSeconds = seconds; },
    setTtlChatId: (chatId: number): void => { this.ttlChatId = chatId; },
    getTtlChatId: (): number => this.ttlChatId,
    setTtlMenuVisible: (visible: boolean): void => { this.ttlMenuVisible = visible; },
    setSendAsCurrent: (id: number): void => { this.sendAsCurrent = id; },
    setSendAsSenders: (senders: ChatMessageSender[]): void => { this.sendAsSenders = senders; },
    setSendAsVisible: (visible: boolean): void => { this.sendAsVisible = visible; },
    getSlowModeCountdown: (): number => this.slowModeCountdown,
    setSlowModeCountdown: (countdown: number): void => { this.slowModeCountdown = countdown; },
    getSilentSend: (): boolean => this.silentSend,
    setSilentSend: (on: boolean): void => { this.silentSend = on; },
    getDisableLinkPreview: (): boolean => this.disableLinkPreview,
    setDisableLinkPreview: (on: boolean): void => { this.disableLinkPreview = on; },
    showToast: (message: string): void => {
      this.getUIContext().getPromptAction().showToast({ message: message });
    },
  });
  private draftWatchCb: (dialogs: TGDialog[]) => void = () => {
    const id = Dialogs.getInstance().getSelectedId();
    const dlg = Dialogs.getInstance().getSelected();
    if (id !== this.draftMgr.lastDraftChatId) {
      // 会话切换: 先把未落盘的草稿存进旧会话, 再加载新会话草稿
      this.draftMgr.flushDraft();
      this.draftMgr.lastDraftChatId = id;
      // 切会话复位编辑保存待确认标志: History.open 切会话会 cancelCompose 回流 mode 0,
      // 不复位则旧会话"编辑保存中"的 editSavePending 会把新会话草稿误清空
      this.editSavePending = false;
      // 切会话重置修饰键跟踪: 防 Ctrl 按下未松开即切换 (Up 事件丢失) → 残留到新会话误触发发送
      this.keyMods.clear();
      this.shiftMods.clear();
      this.draftMgr.loadDraft();
      // 切换会话时重置慢速倒计时和Bot命令 (原第二处 if 因 lastDraftChatId 已赋值恒 false, 属死代码,
      // 已并入本块使其真正生效)
      this.options.resetSlowModeCountdown();
      // 切会话复位全部面板开关 (附件/三面板/确认框/格式条/定时/位置/SendAs/Bot 命令/TTL 菜单),
      // 防旧会话面板跨会话残留; 联想/内联面板另行 resetSuggestPanels/closeInlinePanel (见下)
      this.resetAllPanels();
      // 切会话重置录音逐条 TTL (一次性, 防跨会话误带; 语义同聊天级 TTL 选择框收起)
      this.recordTtlSeconds = 0;
      // F15 (R49): 切会话自动取消录音 — 本组件跨会话持久不重建 (录音不随会话销毁),
      // 录制中切换 → 取消并复位 (录音文件/麦克风/聊天动作), 防发送归属错发 (R48 A08 §5-1)
      this.cancelActiveVoiceRecord();
      // R50 A6 (R49-L5 观察项 c): 切会话自动取消进行中录像 — 与语音同款 (相机/文件/
      // 聊天动作复位, 防 sendVideoNotePath 读新会话错发)
      this.cancelActiveVideoRecord();
      // @提及成员缓存是会话级数据: 切会话清空全量缓存与浮层状态,
      // 防群 A 输入 @ 后切到群 B 弹出的是群 A 成员 (此前缓存无会话关联永不失效)
      this.suggestData.clearAllMentionMembers();
      // 统一复位全部联想面板与防抖定时器 (mention/emoji/hashtag/sticker + inline),
      // 防旧会话的挂起定时器在新会话 200-500ms 后触发 → 旧 bot username + 新草稿的垃圾 query/幽灵面板
      this.resetSuggestPanels();
      this.closeInlinePanel();
      // R9-17-1: 切会话清空链接预览 (预览卡按会话输入内容生成, 防旧会话预览残留新会话)
      this.clearLinkPreview();
      // 新会话是Bot时预加载命令
      if (dlg && dlg.__tdUser && dlg.__tdUser.isBot) {
        this.loadBotCommands();
      }
      // 切换会话强制刷新上传进度快照 (条目按发起会话过滤, 防旧会话上传/失败项残留显示)
      this.syncUploads(Date.now(), true);
    }
    // O-04 补强: 标记清除与恢复解耦 — 回执确认已提交 (chatId 匹配且文本一致) 即清除,
    // 与是否执行恢复/输入框是否一致无关; 防最常见路径 (flush 后未再输入) 标记残留
    // → 该会话后续他端草稿变化被旧标记守卫误拦截 (per-chat FIFO 保证无更旧回执)
    this.draftMgr.ackDraftFlushed(id, dlg);
    // 草稿恢复补强: 会话未切换但服务端草稿已变化 (本端 setChatDraft 回执 updateChatDraftMessage/
    // 他端改动) 时把 dlg.draft 同步回输入框 — 防"快速切回"时 loadDraft 读到旧值, 回执到达后
    // 输入框仍空/旧文本 (草稿看似丢失)。守卫: 无本地未落盘改动 (pending 已清) + 非编辑态
    // (编辑文本不是草稿) + 仅同步非空草稿 (R11-02: 本端发贴纸/媒体后服务端清空回执 '' 不抹掉
    // 未发送文本) + 与最近已提交文本比对 (draftFlushed 落盘标记保留至回执到达): 本会话
    // 有在途提交且回执文本 ≠ 最近已提交文本 → 旧草稿回执迟到, 跳过恢复, 防覆盖在途输入 (O-04)
    if (!this.draftMgr.hasPendingFor(id) && this.composeState.mode !== 2 && dlg
      && dlg.draft.length > 0
      && dlg.draft !== this.text
      && this.draftMgr.isFlushedMatch(id, dlg.draft)) {
      this.text = dlg.draft;
      this.overLength = dlg.draft.length > 4096;
      // 文本程序化变更 (非 onChange) 不触发联想检测, 手动收起贴纸建议防残留 (同 composeCb)
      this.stickerSuggestVisible = false;
      // R9-17-1: 草稿恢复含 URL → 手动触发链接预览检测 (程序化变更不触发 onTextChange)
      this.detectLinkPreview(this.text);
    }
    // 会话切换时重查写权限 (checkWritePermission 有 lastPermChatId 守卫)
    this.checkWritePermission();
    // 同步慢速模式延时
    this.slowModeDelay = (dlg && dlg.__tdChat) ? dlg.__tdChat.slowModeDelay : 0;
    // 会话切换刷新 SendAs (懒加载 + 同步当前)
    this.options.refreshSendAs();
    // 同步聊天级自动删除时间 (切会话/服务端回流 updateChatMessageAutoDeleteTime 均经此回显)
    this.options.syncTtlState();
  };

  /** 写权限/禁言检查纯逻辑 (拆分 → ComposerPermission: checkWritePermission RPC 检查 +
   *  updateChatPermissions 回流; 守卫 lastPermChatId/lastPermCanSend 与横幅 @Local 读写经回调
   *  注入, 类自身无状态 — ComposerAttach/ComposerOptions 同款模式) */
  private perm: ComposerPermission = new ComposerPermission({
    getLastPermChatId: (): number => this.lastPermChatId,
    setLastPermChatId: (chatId: number): void => { this.lastPermChatId = chatId; },
    getLastPermCanSend: (): boolean => this.lastPermCanSend,
    setLastPermCanSend: (canSend: boolean): void => { this.lastPermCanSend = canSend; },
    setWriteRestricted: (restricted: boolean): void => { this.writeRestricted = restricted; },
    setWriteRestrictText: (text: string): void => { this.writeRestrictText = text; },
    rs: (key: string, fallback: string, ...args: Array<string | number>): string =>
      rs(key, fallback, ...args),
  });

  /** 会话写权限检查 (被禁言/仅管理员可发言 → 提示条 + 发送拦截; 实现 → ComposerPermission) */
  private async checkWritePermission(): Promise<void> {
    return this.perm.checkWritePermission();
  }

  /** 会话权限事件回流订阅回调 (订阅见 aboutToAppear, 退订见 aboutToDisappear; 实现 → ComposerPermission.onPermissionsUpdate) */
  private permUpdateCb: TDUpdateCallback = (update: Record<string, Object>) => {
    this.perm.onPermissionsUpdate(update);
  };

  /** 发送 typing 状态 (节流: 每 5 秒最多一次) */
  private typingTimer: number = -1;
  /** 49-3: 已向服务端声明聊天动作 (typing/录制/上传) 且未取消 — 防重复发空动作取消请求 */
  private chatActionActive: boolean = false;
  private sendTypingDebounced(): void {
    if (this.typingTimer >= 0) return;
    const dlg = Dialogs.getInstance().getSelected();
    if (!dlg) return;
    TDLibService.getInstance().sendChatAction(dlg.id, 'chatActionTyping').catch(() => {});
    this.chatActionActive = true;
    this.typingTimer = setTimeout(() => {
      this.typingTimer = -1;
    }, 5000) as number;
  }

  /**
   * 49-3: 主动取消当前聊天动作 (输入清空/发送/录制结束/上传结束)。
   * sendChatAction 的 action 传 null 即取消当前动作 (td_api.tl:13000 官方注释
   * "pass null to cancel the currently active action") — 否则 typing/录制指示
   * 仅在服务端 5s 后自动过期, 输入框已清空仍显示"正在输入"。
   */
  private cancelChatAction(): void {
    if (this.typingTimer >= 0) {
      clearTimeout(this.typingTimer);
      this.typingTimer = -1;
    }
    if (!this.chatActionActive) return;
    this.chatActionActive = false;
    const dlg = Dialogs.getInstance().getSelected();
    if (!dlg) return;
    TDLibService.getInstance().sendChatAction(dlg.id, '').catch(() => {});
  }

  /**
   * 49-3: 录制开始 → 声明录制动作 (chatActionRecordingVoiceNote/VideoNote,
   * td_api.h:4037/4158); 与文本 typing 互斥 — 先取消 typing 再上报录制动作
   */
  private reportRecordAction(mode: 'voice' | 'video'): void {
    this.cancelChatAction();
    const dlg = Dialogs.getInstance().getSelected();
    if (!dlg) return;
    const act: string = mode === 'voice' ? 'chatActionRecordingVoiceNote' : 'chatActionRecordingVideoNote';
    TDLibService.getInstance().sendChatAction(dlg.id, act).catch(() => {});
    this.chatActionActive = true;
  }

  /**
   * 49-3: 上传动作进度上报 (chatActionUploadingVoiceNote/VideoNote 必填 progress 字段,
   * td_api.tl:6269-6299)。先发 0%, 上传期间 1s 轮询 uploadMap 刷新; 返回停止函数 —
   * waitUploadDone 结束后调用 (取消动作 + 停轮询), 服务端 5s 过期兜底。
   */
  private reportUploadProgress(fid: number, actionType: string): () => void {
    const dlg = Dialogs.getInstance().getSelected();
    if (!dlg) return (): void => {};
    let stopped: boolean = false;
    const send = (): void => {
      if (stopped) return;
      const item: UploadItem | undefined = this.uploadMap.get(fid);
      const pct: number = item !== undefined && item.size > 0
        ? Math.min(100, Math.floor(item.uploaded * 100 / item.size))
        : 0;
      TDLibService.getInstance().sendChatAction(dlg.id, actionType, pct).catch(() => {});
    };
    this.chatActionActive = true;
    send();
    const timer: number = setInterval(send, 1000) as number;
    // R49 F60 (B19-04): stop 函数登记入集 — 切号时 stopUploadActionPolling 统一停止,
    // 防轮询经新账号连接向旧 chatId 持续发上传动作; 正常收尾自删防集合累积
    const stop: () => void = (): void => {
      if (stopped) return;
      stopped = true;
      clearInterval(timer);
      this.uploadActionStops.delete(stop);
      // 上传结束 → 取消上传动作 (随后 sendMessage 自动接管消息发送)
      this.cancelChatAction();
    };
    this.uploadActionStops.add(stop);
    return stop;
  }

  /** R49 F60 (B19-04): 停止全部在途上传动作轮询 (切号时调用)。stop 内 cancelChatAction
   *  经 chatActionActive 守卫 — 切号复位已先置 false, 不产生对端动作请求 */
  private stopUploadActionPolling(): void {
    this.uploadActionStops.forEach((stop: () => void) => {
      try {
        stop();
      } catch (e) {
        // 单个轮询停止异常不影响其余清理
      }
    });
    this.uploadActionStops.clear();
  }

  aboutToDisappear(): void {
    // R9 (v3 闭环 #16): 卸载复位 Dispatcher L6 Sheet 查询快照 (与 aboutToAppear 配对) —
    // 查询立即回落 false, 防组件销毁后粘滞 true 让返回键被 L6 空消费
    unregisterComposeSheetSnapshot();
    History.getInstance().removeComposeListener(this.composeCb);
    // 退订会话切换监听 + 未落盘草稿立即保存
    Dialogs.getInstance().removeListener(this.draftWatchCb);
    this.draftMgr.flushDraft();
    // 退订命令预填
    // R28-FIX-N1: 退订同款无 cast (与 observe 成对, 见上方批注)
    NotificationCenter.getInstance().remove(TGEvent.ComposerPrefill, this.prefillCb);
    // 退订投票创建请求
    NotificationCenter.getInstance().remove(TGEvent.PollCreateRequest, this.pollCreateCb);
    // 退订多账号切换重注册回调
    NotificationCenter.getInstance().remove(TGEvent.SwitchAccount, this.switchAccountCb);
    // R50 A5: 退订录音后台兜底事件 (与 aboutToAppear 配对, 防监听器泄漏)
    NotificationCenter.getInstance().remove(TGEvent.BackgroundVoiceStop, this.backgroundVoiceStopCb);
    NotificationCenter.getInstance().remove(TGEvent.RecordAborted, this.recordAbortedCb);
    // 离开组件时停止并丢弃进行中的录音 (防麦克风/文件泄漏)
    if (this.recordingVoice) {
      this.recordingVoice = false;
      VoiceRecorder.getInstance().cancel().catch(() => {});
    }
    // 离开组件时停止并丢弃进行中的视频录制 (防相机/麦克风/文件泄漏; 先停相机再卸载取景 surface)
    if (this.recordingVideo) {
      this.recordingVideo = false;
      RoundVideoRecorder.getInstance().cancel().catch(() => {});
    }
    // 清理录音手势状态与计时器
    this.voiceTimer.stop();
    this.voicePressActive = false;
    this.voiceCancelPending = false;
    this.voiceLocked = false;
    this.voiceDurationMs = 0;
    // 清理视频录制手势状态与计时器
    this.videoTimer.stop();
    this.videoPressActive = false;
    this.videoCancelPending = false;
    this.videoLocked = false;
    this.videoDurationMs = 0;
    this.videoSurfaceId = '';
    // 卸载复位全部面板开关与联想/内联面板 (附件/三面板/确认框/格式条/定时/位置/SendAs/Bot 命令/
    // TTL 菜单; 防组件重建/复用后旧面板残留, 契约 §3-10 onDisappear 复位语义)
    this.resetAllPanels();
    this.resetSuggestPanels();
    this.closeInlinePanel();
    // 清除草稿定时器防泄漏 (防抖定时器已随 flushDraft 清理, dispose 兜底落盘标记定时器)
    this.draftMgr.dispose();
    // 清除定时器防泄漏
    if (this.typingTimer >= 0) {
      clearTimeout(this.typingTimer);
      this.typingTimer = -1;
    }
    if (this.mentionTimer >= 0) {
      clearTimeout(this.mentionTimer);
      this.mentionTimer = -1;
    }
    if (this.emojiSuggestTimer >= 0) {
      clearTimeout(this.emojiSuggestTimer);
      this.emojiSuggestTimer = -1;
    }
    if (this.hashtagSuggestTimer >= 0) {
      clearTimeout(this.hashtagSuggestTimer);
      this.hashtagSuggestTimer = -1;
    }
    if (this.stickerSuggestTimer >= 0) {
      clearTimeout(this.stickerSuggestTimer);
      this.stickerSuggestTimer = -1;
    }
    if (this.inlineTimer >= 0) {
      clearTimeout(this.inlineTimer);
      this.inlineTimer = -1;
    }
    // 停止慢速倒计时 (定时器已随 resetSlowModeCountdown 移入选项域, 统一清理防泄漏)
    this.options.resetSlowModeCountdown();
    // 退订上传进度 (B7; 上传在途时条目保留, 组件复用后继续显示)
    UploadTracker.getInstance().removeProgressListener(this.uploadCb);
    // FIX-14: 退订会话主题变更 (与 aboutToAppear 配对, 防监听器泄漏)
    ChatThemeStore.instance.removeChangeListener(this.themeCb);
    // 退订会话权限事件回流 (与 aboutToAppear 配对, 防监听器泄漏)
    TDLibService.getInstance().removeUpdateListener(this.permUpdateCb);
    if (this.uploadDoneTimer >= 0) {
      clearTimeout(this.uploadDoneTimer);
      this.uploadDoneTimer = -1;
    }
    // F83 (R48 A17 P3-1): 清理链接预览防抖定时器 (组件销毁后不再触发 getLinkPreview RPC —
    // 频率受限 API tl:14588 额度浪费) + 作废在途预览响应/缩略图回填 (linkPreviewSeq 代际)
    if (this.linkPreviewTimer >= 0) {
      clearTimeout(this.linkPreviewTimer);
      this.linkPreviewTimer = -1;
    }
    this.linkPreviewSeq++;
  }

  // ==================== @提及成员选择 (tdesktop: 输入 @ 弹成员列表) ====================

  /** 检测输入末尾的 @ 前缀 (空格/@ 后为查询词; 判定纯逻辑 → ComposerSuggest.findMentionAt) */
  private detectMention(v: string): void {
    const at: number = findMentionAt(v);
    if (at < 0) {
      this.mentionVisible = false;
      // 取消已挂起的 mention 定时器 (@ 已删除/移动; 对齐其余 detect* 入口先清, 防幽灵提及面板)
      if (this.mentionTimer >= 0) {
        clearTimeout(this.mentionTimer);
        this.mentionTimer = -1;
      }
      return;
    }
    this.suggestData.mentionAt = at;
    this.suggestData.mentionQuery = v.substring(at + 1);
    if (this.mentionTimer >= 0) {
      clearTimeout(this.mentionTimer);
    }
    this.mentionTimer = setTimeout(() => {
      this.loadMentionMembers();
    }, 200) as number;
  }

  /** 加载群成员 (缓存, 仅群聊; 会话令牌: await 期间切会话 → 旧响应丢弃, 防污染新会话 @ 面板) */
  private async loadMentionMembers(): Promise<void> {
    const dlg = Dialogs.getInstance().getSelected();
    if (!dlg || !dlg.isGroup) return;
    const chatId: number = dlg.id;
    if (this.suggestData.allMentionMembers.length === 0) {
      try {
        const res = await TDLibService.getInstance().getChatMembers(chatId, 100);
        // 竞态守卫: 等待期间会话已切换 → 丢弃旧会话成员列表
        if (Dialogs.getInstance().getSelectedId() !== chatId) return;
        const raw = res['members'] as Record<string, Object>[] | undefined;
        const list: TGUser[] = [];
        if (raw) {
          for (const m of raw) {
            const sender = m['member_id'] as Record<string, Object> | undefined;
            const uid = sender ? (sender['user_id'] as number) : 0;
            if (uid <= 0) continue;
            const u = createDefaultUser(uid);
            // chatMember 无名字字段 (原读 member_name 恒空 → 提及面板名字/用户名全空)。
            // 用 History 用户名缓存 (内部并发去重) 异步回填, 回填后重新过滤触发面板重渲染。
            History.getInstance().getUserName(uid, (name: string) => {
              if (name.length > 0 && Dialogs.getInstance().getSelectedId() === chatId) {
                u.firstName = name;
                if (this.mentionVisible) {
                  this.mentionMembers = this.suggestData.filterMembers();
                }
              }
            });
            list.push(u);
          }
        }
        this.suggestData.allMentionMembers = list;
      } catch (e) {
        this.suggestData.clearAllMentionMembers();
      }
    }
    // 过滤 (纯逻辑 → ComposerSuggestData.filterMembers, 委托 ComposerSuggest.filterMentionMembers)
    this.mentionMembers = this.suggestData.filterMembers();
    // 复核: 等待 getChatMembers 期间文本已变化 (@ 被删除/移动) → 收起, 防幽灵提及面板
    if (findMentionAt(this.text) < 0) {
      this.mentionVisible = false;
      return;
    }
    // 与 inline 面板互斥: inline 已开时不弹提及 (detectInlineBot 已同步收起 mentionVisible, 此处兜底)
    this.mentionVisible = !this.inlineVisible && this.mentionMembers.length > 0;
  }

  /** 加载Bot命令列表 (私聊bot时) */
  private async loadBotCommands(): Promise<void> {
    const dlg = Dialogs.getInstance().getSelected();
    if (!dlg) { this.botCommands = []; return; }
    // 仅私聊bot或有bot的群
    const isBotChat = dlg.__tdUser !== undefined && dlg.__tdUser.isBot;
    if (!isBotChat && !dlg.isGroup) { this.botCommands = []; return; }
    try {
      const res = await TDLibService.getInstance().getChatBotCommands(dlg.id);
      const cmds = res['commands'] as Record<string, Object>[] | undefined;
      const items: BotCommandItem[] = [];
      if (cmds) {
        for (const c of cmds) {
          items.push({
            command: '/' + String(c['command'] ?? ''),
            description: String(c['description'] ?? ''),
          });
        }
      }
      this.botCommands = items;
    } catch (e) {
      this.botCommands = [];
    }
  }

  /** 切换Bot命令菜单 */
  private toggleBotCommands(): void {
    if (this.botCommandsVisible) {
      this.botCommandsVisible = false;
      return;
    }
    if (this.botCommands.length === 0) {
      this.loadBotCommands().then(() => {
        this.botCommandsVisible = this.botCommands.length > 0;
      });
    } else {
      this.botCommandsVisible = true;
    }
  }

  /** 选中Bot命令 → 追加到输入框 */
  private pickBotCommand(cmd: BotCommandItem): void {
    this.text = this.text + cmd.command + ' ';
    this.botCommandsVisible = false;
    // 程序化文本变更刷新草稿快照 (对齐 pickMention/insertEmoji)
    this.draftMgr.saveDraftDebounced();
  }

  /** 选中成员: 替换 @query 为 @名字 */
  private pickMention(u: TGUser): void {
    if (this.suggestData.mentionAt < 0) return;
    const before: string = this.text.substring(0, this.suggestData.mentionAt);
    const after: string = this.text.substring(this.suggestData.mentionAt + 1 + this.suggestData.mentionQuery.length);
    const uname: string = u.username.length > 0 ? u.username : (u.firstName + ' ' + u.lastName).trim();
    this.text = before + '@' + uname + ' ' + after;
    this.mentionVisible = false;
    // 程序化文本变更刷新草稿快照 (对齐 insertEmoji/pickEmojiSuggest, 防切会话 flushDraft 存旧快照)
    this.draftMgr.saveDraftDebounced();
  }

  // ==================== emoji 自动补全 (:前缀联想) ====================

  /** 检测输入末尾的 ':' 前缀 (':短码' → 弹 emoji 联想, 500ms 防抖; 与 @ 提及浮层互不干扰;
   *  位置判定纯逻辑 → ComposerSuggest.findEmojiColonAt) */
  private detectEmojiSuggest(v: string): void {
    if (this.emojiSuggestTimer >= 0) {
      clearTimeout(this.emojiSuggestTimer);
      this.emojiSuggestTimer = -1;
    }
    const at: number = findEmojiColonAt(v);
    if (at < 0) {
      this.emojiSuggestVisible = false;
      return;
    }
    this.suggestData.emojiColonAt = at;
    this.suggestData.emojiQuery = v.substring(at + 1);
    this.emojiSuggestTimer = setTimeout(() => {
      this.emojiSuggestTimer = -1;
      this.computeEmojiSuggestions();
    }, 500) as number;
  }

  /** 按短码过滤内置表 (包含匹配, 前 8 个去重; 无匹配自动隐藏; 纯逻辑 → ComposerSuggestData.computeEmoji) */
  private computeEmojiSuggestions(): void {
    this.emojiSuggestions = this.suggestData.computeEmoji();
    this.emojiSuggestVisible = this.emojiSuggestions.length > 0;
  }

  /** 选中联想 emoji: 替换 :query 为 emoji + 空格 */
  private pickEmojiSuggest(e: string): void {
    if (this.suggestData.emojiColonAt < 0) return;
    const before: string = this.text.substring(0, this.suggestData.emojiColonAt);
    const after: string = this.text.substring(this.suggestData.emojiColonAt + 1 + this.suggestData.emojiQuery.length);
    this.text = before + e + ' ' + after;
    this.emojiSuggestVisible = false;
    this.draftMgr.saveDraftDebounced();
    this.sendTypingDebounced();
  }

  /**
   * 03-4c: emoji 即时替换 (tdesktop setInstantReplaces 等价物: 输入 ':smile:' → 😀)。
   * 触发条件 = 用户刚敲下闭合 ':' (v 恰为 prev + ':') — 冒号间短码在 EMOJI_SUGGEST 精确命中
   * (大小写不敏感) → 整段替换为 emoji, 光标自然落于 emoji 后继续输入。
   * 边界: 词首冒号规则与 findEmojiColonAt 一致 (前面须为空格/换行/开头), 避免 12:30: / ::smile: 误替换;
   * 删除/粘贴多字符变更不触发 (仅"即时键入冒号"语义, 防编辑中意外改写);
   * 未命中短码或上一刻文本与 v 差异超过末位 ':' → 原样返回, 走原有联想/原文本流程。
   * 与 ':' 联想面板共用 EMOJI_SUGGEST 同源表, 联想可选中 ⇔ 即时可替换, 无双份定义。
   */
  private tryInstantEmojiReplace(v: string): string {
    const prev: string = this.text;
    if (v.length <= prev.length) return v;                 // 删除/原地替换不触发
    if (v.charAt(v.length - 1) !== ':') return v;          // 刚输入的不是闭合 ':'
    if (v.substring(0, v.length - 1) !== prev) return v;   // 除末尾 ':' 外无其他变更 (粘贴不触发)
    if (prev.length < 2) return v;                         // 至少 ':a' → ':a:'
    const open: number = prev.lastIndexOf(':');
    if (open < 0 || open === prev.length - 1) return v;    // 短码前须有开冒号
    if (open > 0 && prev.charAt(open - 1) !== ' ' && prev.charAt(open - 1) !== '\n') return v; // 词首边界
    const emoji: string | undefined = EMOJI_SUGGEST[prev.substring(open + 1).toLowerCase()];
    if (emoji === undefined) return v;                     // 短码未命中 → 保持原文本 (联想面板可兜底)
    return prev.substring(0, open) + emoji;
  }

  // ==================== hashtag 自动补全 (#前缀联想) ====================

  /** 检测输入末尾的 '#' 前缀 ('#tag' → 弹最近话题联想, 500ms 防抖; 与 emoji ':' 联想互斥;
   *  位置判定纯逻辑 → ComposerSuggest.findHashtagAt) */
  private detectHashtagSuggest(v: string): void {
    if (this.hashtagSuggestTimer >= 0) {
      clearTimeout(this.hashtagSuggestTimer);
      this.hashtagSuggestTimer = -1;
    }
    const at: number = findHashtagAt(v);
    if (at < 0) {
      this.hashtagSuggestVisible = false;
      return;
    }
    this.suggestData.hashtagAt = at;
    this.suggestData.hashtagQuery = v.substring(at + 1);
    this.hashtagSuggestTimer = setTimeout(() => {
      this.hashtagSuggestTimer = -1;
      this.computeHashtagSuggestions();
    }, 500) as number;
  }

  /** 从当前会话最近消息提取 hashtag (text+mediaCaption, 最近优先去重取前 8; 无匹配自动隐藏;
   *  采集/过滤纯逻辑 → ComposerSuggestData.scanHashtag) */
  private computeHashtagSuggestions(): void {
    const out: string[] = this.suggestData.scanHashtag(History.getInstance().getMessages());
    this.hashtagSuggestions = out;
    this.hashtagSuggestVisible = out.length > 0;
  }

  /** 选中联想 hashtag: 替换 #query 为 #tag + 空格 (复用 pickEmojiSuggest 替换逻辑) */
  private pickHashtagSuggest(tag: string): void {
    if (this.suggestData.hashtagAt < 0) return;
    const before: string = this.text.substring(0, this.suggestData.hashtagAt);
    const after: string = this.text.substring(this.suggestData.hashtagAt + 1 + this.suggestData.hashtagQuery.length);
    this.text = before + '#' + tag + ' ' + after;
    this.hashtagSuggestVisible = false;
    this.draftMgr.saveDraftDebounced();
    this.sendTypingDebounced();
  }

  // ==================== 贴纸建议 (输入 emoji → 最近贴纸横条) ====================

  /**
   * 贴纸建议检测 (300ms 防抖)。
   * tdesktop 语义 (field_autocomplete.cpp updateStickersByEmoji): 仅当整段文本为一个 emoji 时
   * 才显示贴纸建议 (text.size() <= Find 长度), 故以"整段文本为单个 emoji 段"为门槛;
   * 匹配源 = 本地最近贴纸 + 含 emoji 时服务端 getStickers 补充 (见 computeStickerSuggestions);
   * 与 ':' emoji / '#' hashtag / '@' 提及 / inline 联想互斥。
   */
  private detectStickerSuggest(v: string): void {
    if (this.stickerSuggestTimer >= 0) {
      clearTimeout(this.stickerSuggestTimer);
      this.stickerSuggestTimer = -1;
    }
    // 互斥: 其他联想处于激活态时不弹 (各自 detect 已在本调用前同步收起, 此处兜底)
    if (this.emojiSuggestVisible || this.hashtagSuggestVisible || this.mentionVisible || this.inlineVisible) {
      this.stickerSuggestVisible = false;
      return;
    }
    // 快速排除: 空/含空格或换行 (非单 emoji 段) 不必起定时器 (判定 → ComposerSuggest.isStickerSuggestText)
    if (!isStickerSuggestText(v)) {
      this.stickerSuggestVisible = false;
      return;
    }
    this.stickerSuggestTimer = setTimeout(() => {
      this.stickerSuggestTimer = -1;
      this.computeStickerSuggestions();
    }, 300) as number;
  }

  /**
   * 计算贴纸建议: 本地最近贴纸 emoji 精确匹配 + 输入含 emoji 时服务端 getStickers 补充
   * (本地优先, 服务端结果补足并按 sticker id 去重, 上限 8; 服务端失败静默降级本地)。
   * 异步竞态: stickerSeq 请求令牌 + 文本归一化复核 + 其他联想面板互斥复查, 过期响应丢弃。
   */
  private async computeStickerSuggestions(): Promise<void> {
    const key: string = normalizeEmoji(this.text);
    if (key.length === 0) {
      this.stickerSuggestions = [];
      this.stickerSuggestVisible = false;
      return;
    }
    const seq: number = ++this.stickerSeq; // 请求令牌 (连续输入作废在途响应, inlineSeq 同款)
    if (!this.recentStickersLoaded) {
      try {
        const res = await TDLibService.getInstance().getRecentStickers();
        const raw: Record<string, Object>[] = (res['stickers'] as Record<string, Object>[]) ?? [];
        this.recentStickers = parseRecentStickers(raw);
      } catch (e) {
        this.recentStickers = [];
      }
      this.recentStickersLoaded = true;
    }
    // 过期响应丢弃: 等待期间文本已变化 → 收起 (最新 onChange 已重排)
    if (seq !== this.stickerSeq || normalizeEmoji(this.text) !== key) {
      this.stickerSuggestVisible = false;
      return;
    }
    // 本地匹配 (纯逻辑 → ComposerSuggest.matchRecentStickers; RPC 加载已在上方完成)
    const out: StickerItem[] = matchRecentStickers(this.recentStickers, key);
    // 服务端补充: 文本含 emoji 且本地未满 8 个 → getStickers 查询 (结构与 getRecentStickers 一致)
    if (isEmojiText(key) && out.length < 8) {
      let server: StickerItem[] = [];
      try {
        const res = await TDLibService.getInstance().searchStickersByEmoji(key, 100);
        const raw: Record<string, Object>[] = (res['stickers'] as Record<string, Object>[]) ?? [];
        server = parseRecentStickers(raw);
      } catch (e) {
        // 服务端失败 → 静默降级本地结果
      }
      // 异步竞态: 令牌过期 / 文本已变 / 其他联想面板已开 → 丢弃, 不覆盖新输入
      if (seq !== this.stickerSeq) return;
      if (normalizeEmoji(this.text) !== key
        || this.emojiSuggestVisible || this.hashtagSuggestVisible || this.mentionVisible || this.inlineVisible) {
        this.stickerSuggestVisible = false;
        return;
      }
      // 合并: 本地最近贴纸优先 (用户使用习惯), 服务端结果补足; 按 sticker id 去重, 上限 8
      const seen: Set<string> = new Set<string>();
      const merged: StickerItem[] = out.slice();
      for (const it of out) {
        seen.add(it.id);
      }
      for (const it of server) {
        if (seen.has(it.id)) continue;
        seen.add(it.id);
        merged.push(it);
        if (merged.length >= 8) break;
      }
      this.stickerSuggestions = merged;
      this.stickerSuggestVisible = merged.length > 0;
      return;
    }
    this.stickerSuggestions = out;
    this.stickerSuggestVisible = out.length > 0;
  }

  /** 骰子/彩蛋发送 (R13 10-A 接线: EmojiPanel 顶部骰子入口 → TGMediaPanels 透传 → 本方法)。
   *  直调 TDLibService.sendDice (R12 已封装: sendMessage + inputMessageDice, td_api.h:13692-13708;
   *  白名单校验在面板侧 DICE_EMOJI_DEFAULT, 超出时 TDLib 400 由 catch 兜底)。
   *  发送后关闭 emoji 面板; 消息回执由 updateNewMessage 回灌渲染 (同贴纸/GIF 链路), 无需本地占位 */
  private sendDiceEmoji(e: string): void {
    const dlg = Dialogs.getInstance().getSelected();
    if (!dlg) return;
    if (this.writeRestricted) {
      this.getUIContext().getPromptAction().showToast({ message: rs('no_send_permission', '您暂无发送权限') });
      return;
    }
    if (this.slowModeBlocked()) return;
    this.showEmoji = false;
    // v3 闭环 #15 (R9 同款范式): 骰子发送即消费回复态 — 快照回复目标显式透传 sendDice
    // 第 3 参 (TDLibSticker.sendDice 已支持 replyToMessageId>0 附 inputMessageReplyToMessage),
    // 随即 cancelCompose — 防回复条残留、下一条文本消息误挂旧 reply_to; 仅回复态 (mode===1)
    // 携带, 编辑态 (mode===2) 不得把被编辑消息 id 当 reply_to 误挂
    const replyToMsgId: number = this.composeState.mode === 1 ? this.composeState.targetId : 0;
    if (replyToMsgId > 0) {
      History.getInstance().cancelCompose();
    }
    TDLibService.getInstance().sendDice(dlg.id, e, replyToMsgId).catch(() => {
      // 发送失败 (离线/非白名单 emoji 400): 静默 — 消息列表无占位, 与贴纸发送失败同策略
    });
  }

  /** stake dice 发送 (R18B 38-5 接线: EmojiPanel stake 金额选择 → TGMediaPanels 透传 → 本方法)。
   *  直调 TDLibService.sendStakeDice (sendMessage + inputMessageStakeDice, td_api.h:13788-13805;
   *  state_hash 由服务侧前置 getStakeDiceState 缓存持有, 面板入口已按可用性门控)。
   *  发送后关闭 emoji 面板; 回执/失败策略同 sendDiceEmoji (静默) */
  private sendStakeDiceAmount(amount: number): void {
    const dlg = Dialogs.getInstance().getSelected();
    if (!dlg) return;
    if (this.writeRestricted) {
      this.getUIContext().getPromptAction().showToast({ message: rs('no_send_permission', '您暂无发送权限') });
      return;
    }
    if (this.slowModeBlocked()) return;
    this.showEmoji = false;
    // v3 闭环 #15 (同 sendDiceEmoji 范式): stake 骰子发送即消费回复态 — 快照透传
    // sendStakeDice 第 3 参 + cancelCompose (防回复条残留/下一条误挂旧 reply_to)
    const replyToMsgId: number = this.composeState.mode === 1 ? this.composeState.targetId : 0;
    if (replyToMsgId > 0) {
      History.getInstance().cancelCompose();
    }
    TDLibService.getInstance().sendStakeDice(dlg.id, amount, replyToMsgId).catch(() => {
      // 发送失败 (离线/state_hash 过期 400): 静默, 下次面板打开重新前置查询
    });
  }

  /**
   * R22 10-2b: 自定义 emoji 发送 (R14 10b 联动待办 #1 闭环: EmojiPanel customCell 点击 →
   * onSendCustomEmoji 上抛 → TGMediaPanels 透传 → 本方法)。
   * custom emoji 无法经纯文本 sendText 承载 (需 inputMessageText.formattedText 内嵌实体);
   * R53 Y02b: 载荷构造已收口 TDLibService.sendCustomEmoji (含 reply_to/topic_id, 与
   * History.sendTdMessage 对齐: text=' ' 占位 + textEntity{offset:0,length:1,type:
   * textEntityTypeCustomEmoji{custom_emoji_id}}; custom_emoji_id int64 以 string 传输防精度丢失,
   * 同 reactionTypeCustomEmoji td_api.h:27707 惯例); 渲染回灌由 updateNewMessage + mapper
   * (RichText.ets:72 已解析该实体) 闭环。
   * 回复态附带 reply_to (inputMessageReplyToMessage); 发送成功由服务端回执回灌渲染
   * (同 sendDiceEmoji 无本地占位策略)。
   * 收尾直清链: 关面板 + cancelChatAction + invalidatePending + clearCloudDraft
   * (对齐 pickStickerSuggest; R14-reg-49 §4-1 要求: 防 1s 防抖草稿定时器把旧文本写回)。
   */
  private sendCustomEmoji(id: string): void {
    if (id.length === 0) return;
    const dlg = Dialogs.getInstance().getSelected();
    if (!dlg) return;
    if (this.writeRestricted) {
      this.getUIContext().getPromptAction().showToast({ message: rs('no_send_permission', '您暂无发送权限') });
      return;
    }
    if (this.slowModeBlocked()) return;
    // 关面板 + typing 收尾 + 直清链 (发送前清草稿标记, 与 pickStickerSuggest 同序)
    this.showEmoji = false;
    this.cancelChatAction();
    this.draftMgr.invalidatePending();
    this.draftMgr.clearCloudDraft(dlg.id);
    // R53 Y02b: 载荷构造已收口 TDLibService.sendCustomEmoji (text=' ' 占位 + textEntityTypeCustomEmoji
    // 实体 + options/reply_to/topic_id 全部本层组装, 同 sendMessage 同款骨架);
    // 回复态附 inputMessageReplyToMessage, 话题线程附 messageTopicThread (与 sendTdMessage 对齐)
    // R56 B-04: 收敛至 History.sendCustomEmoji — 原直调封装无 PendingOutbox 离线挂起,
    // 离线误报"发送失败"; 现离线挂起入队 (远端文件引用回放安全), 真实失败才 toast
    // R9 (v3 闭环 #15): 发送即消费回复态 (对齐 pickInlineResult:1589-1592 范式) — 快照回复目标
    // 显式透传 sendCustomEmoji 第 2 参, 随即 cancelCompose — 防 customEmoji 发出后回复条残留,
    // 下一条文本消息误挂旧 reply_to; 仅回复态 (mode===1) 携带, 编辑态 (mode===2) 不得把
    // 被编辑消息 id 当 reply_to 误挂
    const replyToMsgId: number = this.composeState.mode === 1 ? this.composeState.targetId : 0;
    if (replyToMsgId > 0) {
      History.getInstance().cancelCompose();
    }
    History.getInstance().sendCustomEmoji(id, replyToMsgId).then((ok: boolean) => {
      if (!ok) {
        // 发送失败 (400/网络异常): 提示 — 输入框文本本方法不清空, 内容不丢
        // (面板已关, 重发入口为再点自定义 emoji)
        this.getUIContext().getPromptAction().showToast({ message: rs('send_failed', '发送失败') });
      }
    });
  }

  /** 点击建议贴纸 → 发送 + 清空输入 (tdesktop sendExistingDocument: 发送后 clearFieldText + 存草稿) */
  private async pickStickerSuggest(item: StickerItem): Promise<void> {
    const dlg = Dialogs.getInstance().getSelected();
    if (!dlg || item.fileId <= 0) return;
    if (this.writeRestricted) {
      this.getUIContext().getPromptAction().showToast({ message: rs('no_send_permission', '您暂无发送权限') });
      return;
    }
    if (this.slowModeBlocked()) return;
    // 发送后统一复位全部联想/内联面板与防抖定时器 (同 doSend, 防过期定时器触发幽灵面板)
    this.resetSuggestPanels();
    this.closeInlinePanel();
    // v3 闭环 #15 (同 sendCustomEmoji:1470 范式): 贴纸建议发送即消费回复态 — 快照回复目标显式
    // 透传 sendSticker 第 5 参 (History.sendSticker 已支持 replyToMessageId>0 附
    // inputMessageReplyToMessage), 随即 cancelCompose — 防回复条残留、下一条文本消息误挂旧
    // reply_to; 仅回复态 (mode===1) 携带, 编辑态 (mode===2) 不得把被编辑消息 id 当 reply_to 误挂
    const replyToMsgId: number = this.composeState.mode === 1 ? this.composeState.targetId : 0;
    if (replyToMsgId > 0) {
      History.getInstance().cancelCompose();
    }
    // 复用贴纸面板发送链路 (Composer StickerPanel.onSend 同款); Y14: 真失败 (400/网络) 时
    // 不清空输入 + toast 提示, 输入内容保留可重发 (原吞错无条件清空会丢输入)
    const sentOk = await History.getInstance().sendSticker(item.fileId, item.emoji, item.width, item.height, replyToMsgId);
    if (!sentOk) {
      this.getUIContext().getPromptAction().showToast({ message: rs('send_failed', '发送失败') });
      return;
    }
    this.text = '';
    // 49-3: 贴纸发送 → 结束 typing 状态
    this.cancelChatAction();
    // 清空草稿 (防 pendingDraft 快照在 1s 后把已发送的 emoji 重新写回; O-04 直清路径走统一入口)
    this.draftMgr.invalidatePending();
    this.draftMgr.clearCloudDraft(dlg.id);
  }

  // ==================== Inline bot 内联结果 =====================

  /** 输入检测: 文本首字符 @ → 解析 bot → 查询 inline 结果 (与 mention/emoji/hashtag 互斥;
   *  username 解析纯逻辑 → ComposerSuggest.parseInlineUsername) */
  private detectInlineBot(v: string): void {
    const username: string = parseInlineUsername(v);
    if (username.length === 0) {
      this.closeInlinePanel();
      return;
    }
    // 与 mention/emoji/hashtag 互斥
    this.mentionVisible = false;
    this.emojiSuggestVisible = false;
    this.hashtagSuggestVisible = false;
    // username 变化 → 重新解析 bot
    if (username !== this.inlineBotUsername) {
      this.inlineBotUsername = username;
      this.inlineBotUserId = 0;
      this.inlineItems = [];
      this.inlineHasMore = false;
    }
    if (this.inlineTimer >= 0) {
      clearTimeout(this.inlineTimer);
    }
    this.inlineTimer = setTimeout(() => {
      this.loadInlineResults();
    }, 200) as number;
  }

  /** 查询 inline 结果 (解析 bot → getInlineQueryResults → 渲染浮层) */
  private async loadInlineResults(offset: string = ''): Promise<void> {
    const username: string = this.inlineBotUsername;
    if (username.length === 0) return;
    const seq: number = ++this.inlineSeq;
    // 解析 bot userId (缓存; 非 bot/失败 → 关闭面板)
    if (this.inlineBotUserId <= 0) {
      let uid = 0;
      try {
        uid = await TDLibService.getInstance().resolveInlineBot(username);
      } catch (e) {
        // 解析失败 (网络/无此 bot) → 关闭 inline 面板
        this.closeInlinePanel();
        return;
      }
      if (uid <= 0 || seq !== this.inlineSeq) {
        this.closeInlinePanel();
        return;
      }
      this.inlineBotUserId = uid;
    }
    const dlg = Dialogs.getInstance().getSelected();
    if (!dlg) {
      this.closeInlinePanel();
      return;
    }
    // 查询词 = @username 之后的全部文本 (可为空串 → bot 初始结果)
    let query: string = '';
    const rest: string = this.text.substring(1 + username.length);
    query = rest.startsWith(' ') || rest.startsWith('\n') ? rest.substring(1) : rest;
    this.inlineLoading = true;
    try {
      const res = await TDLibService.getInstance().getInlineBotResults(this.inlineBotUserId, dlg.id, query, offset);
      if (seq !== this.inlineSeq) return; // 过期响应丢弃
      const view = tdInlineResultsToView(res);
      this.suggestData.setInlineCursor(view.queryId, view.nextOffset); // ⚠️ string 原样回传
      if (offset.length === 0) {
        this.inlineItems = view.items;
      } else {
        // V17 O1: 翻页 concat 前按 result_id (item.id) 去重 — 占用键集合防跨页重复 id 撞
        // LazyForEach key (TGInlineBotPanel 键 = inlineItemSig, V3-E13 改; 重复 key 告警/错更新)。
        // 语义对齐 TGStickerSetGrid.usedKeys 先例: 先到者 (已有页) 保留, 后到同 id 丢弃;
        // 空 id (mapper str() 兜底) 不参与占用判定, 原样保留 (与既有行为一致)
        const seen: Set<string> = new Set<string>();
        for (const it of this.inlineItems) {
          if (it.id.length > 0) seen.add(it.id);
        }
        const merged: InlineBotItem[] = this.inlineItems.slice();
        for (const it of view.items) {
          if (it.id.length > 0 && seen.has(it.id)) continue;
          if (it.id.length > 0) seen.add(it.id);
          merged.push(it);
        }
        this.inlineItems = merged;
      }
      this.inlineHasMore = view.nextOffset.length > 0;
      // 与 mention 面板互斥: 结果到达时兜底收起 (detectInlineBot 输入时已收, 防双浮层重叠)
      this.mentionVisible = false;
      this.inlineVisible = true;
      // 缩略图预载 (MediaStore 下载 fileId → 回填 thumbPath, 序号防护)
      this.preloadInlineThumbs(seq);
    } catch (e) {
      if (seq === this.inlineSeq) {
        this.closeInlinePanel();
      }
    } finally {
      if (seq === this.inlineSeq) {
        this.inlineLoading = false;
      }
    }
  }

  /** 点击结果 → sendInlineQueryResultMessage → 回填消息 → 清输入关面板 */
  private async pickInlineResult(item: InlineBotItem): Promise<void> {
    const dlg = Dialogs.getInstance().getSelected();
    if (!dlg || this.suggestData.inlineQueryId.length === 0) return;
    // 发送前会话守卫: 浮层结果按旧会话查询, 点击时若会话已切换 → 丢弃
    // (防旧会话 inline 结果发进新会话; 切会话已 closeInlinePanel, 此处兜底竞态窗口)
    if (History.getInstance().getDialogId() !== dlg.id) return;
    if (this.writeRestricted) {
      this.getUIContext().getPromptAction().showToast({ message: rs('no_send_permission', '您暂无发送权限') });
      return;
    }
    if (this.slowModeCountdown > 0) {
      this.getUIContext().getPromptAction().showToast({ message: rs('composer_slow_mode_wait', '慢速模式下请稍候') });
      return;
    }
    // 发送即消费回复态 (对齐 sendTextEx:4188 / sendAlbumPath:2175 范式): 快照回复目标显式
    // 透传 sendInlineBotResult 第 4 参, 随即 cancelCompose — 防 inline 结果发出后回复条残留,
    // 下一条文本消息误挂旧 reply_to; 仅回复态 (mode===1) 携带, 编辑态 (mode===2) 不得把
    // 被编辑消息 id 当 reply_to 误挂
    const replyToMsgId: number = this.composeState.mode === 1 ? this.composeState.targetId : 0;
    if (replyToMsgId > 0) {
      History.getInstance().cancelCompose();
    }
    try {
      const sent = await TDLibService.getInstance().sendInlineBotResult(
        dlg.id, this.suggestData.inlineQueryId, item.id, replyToMsgId, this.silentSend);
      // 回执后会话守卫: await 期间会话已切换 → 丢弃回执, 不插新会话消息/不清新会话输入
      // (对齐 checkWritePermission:795 / HistoryPanel:2424 异步竞态守卫范式)
      if (History.getInstance().getDialogId() !== dlg.id) return;
      const msg = tdMessageToTGMessage(sent, dlg.id);
      History.getInstance().appendIncoming(msg);
      // 清输入框 + 关闭面板 + 清草稿 (对照 doSend 收尾); 复位一次性开关 (R5-17: 与 doSend/onSchedulePick 同语义)
      this.text = '';
      this.options.resetOneShotToggles();
      this.closeInlinePanel();
      // R11-02: 作废 pendingDraft 快照 (doSend/clearInput/pickStickerSuggest/onTextSent 均有, 此处漏 —
      // 否则 1s 防抖定时器把已发送的 inline 查询写回云端并置标记, 回执到达后恢复分支把查询文本闪回输入框)
      this.draftMgr.invalidatePending();
      // O-04: 直清路径统一走 clearCloudDraft (刷新落盘标记, 防旧回执闪回已发送文本)
      this.draftMgr.clearCloudDraft(dlg.id);
      // R9-17-1: 发送后清空链接预览卡 (输入框已清, 程序化变更不触发 onTextChange)
      this.clearLinkPreview();
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: rs('send_failed', '发送失败') });
    }
  }

  /** 缩略图预载 (并发下载 thumbFileId → 回填 thumbPath; 序号过期丢弃)。
   *  并发上限 3 (与 MediaStore 全局 3 槽对齐): 原 for+await 串行, N 个缩略图逐个下载
   *  拖慢 inline 出图 (G 系列审计 P2)。回填按 id 只改自身项, 并发写安全 (每次读最新快照) */
  private async preloadInlineThumbs(seq: number): Promise<void> {
    const targets: InlineBotItem[] = this.inlineItems.filter((it: InlineBotItem): boolean => it.thumbFileId > 0 && it.thumbPath.length === 0);
    if (targets.length === 0) return;
    let cursor = 0;
    const worker = async (): Promise<void> => {
      while (cursor < targets.length) {
        const it = targets[cursor];
        cursor++;
        if (seq !== this.inlineSeq) return; // 过期: 停
        try {
          const p = await MediaStore.getInstance().download(it.thumbFileId, 8);   // 可见缩略图档 (对齐 TGPhotoBubble 8)
          if (seq !== this.inlineSeq || p.length === 0) continue;
          // 回填 (字段级复制触发重渲染; ArkTS 禁对象展开)
          const next = this.inlineItems.slice();
          const idx = next.findIndex((x: InlineBotItem): boolean => x.id === it.id);
          if (idx >= 0) {
            const src = next[idx];
            const upd: InlineBotItem = {
              type: src.type, id: src.id, title: src.title, description: src.description,
              thumbFileId: src.thumbFileId, thumbUrl: src.thumbUrl, thumbPath: p,
            };
            next[idx] = upd;
            this.inlineItems = next;
          }
        } catch (e) {
          // 单图失败跳过
        }
      }
    };
    const n = Math.min(3, targets.length);
    const tasks: Promise<void>[] = [];
    for (let i = 0; i < n; i++) {
      tasks.push(worker());
    }
    await Promise.all(tasks);
  }

  /** 关闭 inline 面板并清理 (切换会话/互斥/失败) */
  private closeInlinePanel(): void {
    this.inlineVisible = false;
    this.inlineItems = [];
    this.inlineLoading = false;
    this.inlineHasMore = false;
    this.inlineBotUsername = '';
    this.inlineBotUserId = 0;
    this.suggestData.resetInlineCursor();
    this.inlineSeq++;
    if (this.inlineTimer >= 0) {
      clearTimeout(this.inlineTimer);
      this.inlineTimer = -1;
    }
  }

  /** 统一复位联想面板与防抖定时器 (mention/emoji/hashtag/sticker 四个; inline 走 closeInlinePanel)。
   *  发送完成/会话切换时调用, 防过期定时器在新状态下触发 → 幽灵面板/垃圾 query。
   *  纯数据复位 (查询词/光标位置) → ComposerSuggestData.resetData; 面板可见性 @Local/
   *  @Local 渲染数据与防抖定时器仍在本方法 */
  private resetSuggestPanels(): void {
    this.mentionVisible = false;
    this.emojiSuggestVisible = false;
    this.hashtagSuggestVisible = false;
    this.stickerSuggestVisible = false;
    // 纯数据复位 (查询词/光标位置) → ComposerSuggestData.resetData
    this.suggestData.resetData();
    this.emojiSuggestions = [];
    this.hashtagSuggestions = [];
    this.stickerSuggestions = [];
    if (this.mentionTimer >= 0) {
      clearTimeout(this.mentionTimer);
      this.mentionTimer = -1;
    }
    if (this.emojiSuggestTimer >= 0) {
      clearTimeout(this.emojiSuggestTimer);
      this.emojiSuggestTimer = -1;
    }
    if (this.hashtagSuggestTimer >= 0) {
      clearTimeout(this.hashtagSuggestTimer);
      this.hashtagSuggestTimer = -1;
    }
    if (this.stickerSuggestTimer >= 0) {
      clearTimeout(this.stickerSuggestTimer);
      this.stickerSuggestTimer = -1;
    }
  }

  /** 复位全部输入区面板开关 (切会话/切号/卸载时调用; 联想/内联面板另行 resetSuggestPanels/
   *  closeInlinePanel 复位)。面板开关全部 @Local (契约 §3-5: 普通成员变量驱动 build 不刷新,
   *  且切会话后开关残留会把旧会话面板挂在新会话输入区上方)。
   *  数据随面板复位: pendingFiles (确认框待发文件, 防跨会话误发)、botCommands (旧会话/旧账号命令列表) */
  private resetAllPanels(): void {
    this.showAttachMenu = false;
    this.showEmoji = false;
    this.showStickers = false;
    this.showGifs = false;
    this.showSendFilesBox = false;
    this.pendingFiles = [];
    this.showFormatBar = false;
    this.showSchedule = false;
    this.showLocationInput = false;
    this.locLat = '';
    this.locLng = '';
    this.sendAsVisible = false;
    this.botCommandsVisible = false;
    this.botCommands = [];
    this.ttlMenuVisible = false;
    this.recordTtlMenuVisible = false;
  }

  /** Dispatcher L6 (sheetOpen) 查询实现 — hasComposeSheetOpen() 的实例侧真值:
   *  任一 Composer 域 bindSheet 开关为 true (附件菜单 TGComposePanel / 表情/贴纸/GIF
   *  TGMediaPanels / 附件确认框 SendFilesBox / 定时 TGComposeOverlays 四个承载组件)。
   *  用户路径收起 (遮罩点击/下滑/✕/返回键) 经 onClose/onDisappear 复位开关 → 自动回落 false。
   *  转发/投票/位置面板已迁 HistoryPanel 根 (R57), 归属聊天内浮层 (L7) 域, 不在此列。 */
  private isAnyComposeSheetOpen(): boolean {
    return this.showAttachMenu || this.showEmoji || this.showStickers || this.showGifs
      || this.showSendFilesBox || this.showSchedule;
  }

  /** Dispatcher L6 (closeSheet) 执行实现 — closeComposeSheets() 的实例侧动作:
   *  复位全部 Composer 域 bindSheet 驱动开关 (与 isAnyComposeSheetOpen 覆盖域完全一致:
   *  附件菜单 TGComposePanel / 表情·贴纸·GIF TGMediaPanels / 附件确认框 SendFilesBox /
   *  定时 TGComposeOverlays)。仅置驱动 @Local — 面板卸载 onDisappear 复位链自动收口内部状态
   *  (TGComposePanel attachSheetOpen @Monitor 跟随 / TGMediaPanels onClose 仅在父级开关仍为
   *  true 时上抛 — 程序化关闭不上抛 / SendFilesBox onDisappear→handleClose / TGComposeOverlays
   *  onDisappear→onScheduleClose), 不在此双写面板内部状态, 防程序化关闭与 onClose 上抛竞态。
   *  与 resetAllPanels 的差异: 本方法只关 L6 Sheet 域, 不碰 L7 聊天内浮层 (位置输入/SendAs/
   *  Bot 命令/TTL 菜单) — Dispatcher 分层一次只关一层 (契约 §2.1)。pendingFiles 随确认框
   *  复位 (用户路径 onClose 同款, 防关闭后残留待发文件跨会话误发)。 */
  private closeAllComposeSheets(): void {
    this.showAttachMenu = false;
    this.showEmoji = false;
    this.showStickers = false;
    this.showGifs = false;
    this.showSendFilesBox = false;
    this.pendingFiles = [];
    this.showSchedule = false;
  }

  // ==================== 链接实时预览 (R9-17-1: 输入防抖 getLinkPreview → 输入行上方预览卡) ====================
  /** URL 粗提取正则: http(s) 链接, 空白/尖括号/引号截断 (tdesktop MessageLinksParser 简化;
   *  无 scheme 的 www. 形态暂不识别 — 发送侧实体解析由 TDLib 兜底);
   *  R29-17-5: 全局模式提取全部候选 (多链接选择器候选集) */
  private static readonly LINK_URL_RE: RegExp = /https?:\/\/[^\s<>"']+/gi;

  /** 提取全部候选 URL 并去尾标点/去重 (tdesktop MessageLinksParser 同款: 链接尾随的
   *  . , ! ? ; : … 及闭合括号/引号不属链接本体; 17-5 多链接选择器候选集) */
  private extractPreviewUrls(text: string): string[] {
    const out: string[] = [];
    const re: RegExp = new RegExp(Composer.LINK_URL_RE.source, 'gi');
    // exec 结果类型由编译器推断 (显式标注 RegExpMatchArray 触发 arkts-no-structural-typing)
    let m = re.exec(text);
    while (m !== null) {
      const u: string = m[0].replace(/[.,!?;:…)\]}>"']+$/, '');
      if (u.length > 0 && out.indexOf(u) < 0) out.push(u);
      m = re.exec(text);
    }
    return out;
  }

  /** 当前预览链接在候选集中的序号 (0 起; 不在候选集 → 0, 多链接切换指示用) */
  private previewIndexIn(text: string): number {
    const i: number = this.extractPreviewUrls(text).indexOf(this.linkPreviewUrl);
    return i >= 0 ? i : 0;
  }

  /** 输入变化 → 链接预览检测 (500ms 防抖; getLinkPreview 有频率限制语义 — td_api.tl:14588
   *  官方注释 "Do not call this function too often", 防抖与请求令牌是硬要求) */
  private detectLinkPreview(v: string): void {
    if (this.linkPreviewTimer >= 0) {
      clearTimeout(this.linkPreviewTimer);
      this.linkPreviewTimer = -1;
    }
    // 编辑消息模式 (R29-17-2): 预览控制仅保留/移除原预览卡 (composeCb 进入编辑态时捕获),
    // 不做实时 getLinkPreview 请求 (tdesktop draft.manual 语义 — 编辑不重新生成预览)
    if (this.composeState.mode === 2) return;
    const urls: string[] = this.extractPreviewUrls(v);
    if (urls.length === 0) {
      // 无链接: 清预览并解除"已移除"标记 (链接从文本消失, 再输入可重新请求)
      this.clearLinkPreview();
      return;
    }
    // R30-17-5 二期: 候选集变化 → 弹层缓存同步裁剪 (防旧文本 URL 残留); 候选收敛到单个 → 收起弹层
    this.prunePreviewCache(urls);
    if (urls.length <= 1) {
      this.linkPickerVisible = false;
    }
    // R29-17-5: 已选预览链接仍在候选集 → 保持现状 (含"已移除"标记 — 移除后需输入新链接才恢复);
    // 不在候选集 (新链接/链接已删) → 复位到候选首个并重新请求
    if (this.linkPreviewUrl.length > 0 && urls.indexOf(this.linkPreviewUrl) >= 0) return;
    this.linkPreviewRemoved = false;
    // R49 F27: 回落自动检测 (候选首个) → 撤销手动选中标记 (发送侧不再锁定 URL)
    this.linkPreviewManual = false;
    this.linkPreviewUrl = '';
    const url: string = urls[0];
    // R34-17-5 三期: 候选首个在失败集 → 跳过自动请求 (弹层失败行"无预览"提示可见;
    // 显式再选才重试 — getLinkPreview 频率受限 tl:14588; 失败标记随候选集裁剪/全清生命周期)
    if (this.previewFailed.has(url)) return;
    this.linkPreviewTimer = setTimeout(() => {
      this.linkPreviewTimer = -1;
      this.loadLinkPreview(url);
    }, 500) as number;
  }

  /** R29-17-5 多链接选择器 (简化版): 预览卡链接行点击 → 循环切换到下一条候选链接并重新请求预览
   *  (tdesktop showLinkSelector 的轻量等价: 无弹层, 直接在预览卡上切换已选预览链接) */
  private switchPreviewUrl(): void {
    const urls: string[] = this.extractPreviewUrls(this.text);
    if (urls.length <= 1) return;
    const idx: number = urls.indexOf(this.linkPreviewUrl);
    const next: string = urls[(idx + 1) % urls.length];
    this.linkPreviewRemoved = false;
    // R49 F27: 手动切换 → 标记手动选中 (发送时锁定所选 URL)
    this.linkPreviewManual = true;
    this.loadLinkPreview(next);
  }

  /** R30-17-5 二期: 打开候选弹层 (预览卡序号前缀 badge 点击; 候选 ≤1/编辑模式无 badge 入口,
   *  此处仅防御 — 打开后与行内循环切换并存, 状态同步见 pickPreviewUrl) */
  private openLinkPicker(): void {
    this.linkPickerVisible = true;
  }

  /** R30-17-5 二期: 关闭候选弹层 (✕ / 点当前项 / 选中切换 / 候选失效 / 预览卡消失) */
  private closeLinkPicker(): void {
    this.linkPickerVisible = false;
  }

  /** R30-17-5 二期: 弹层选中候选 → 切换预览并收起弹层 (与行内 switchPreviewUrl 同链路
   *  loadLinkPreview, 双入口切换状态天然同步; 点当前项幂等仅关闭) */
  private pickPreviewUrl(url: string): void {
    this.linkPickerVisible = false;
    if (url === this.linkPreviewUrl) return;
    this.linkPreviewRemoved = false;
    // R49 F27: 弹层手动选中 → 标记手动选中 (发送时锁定所选 URL)
    this.linkPreviewManual = true;
    this.loadLinkPreview(url);
  }

  /** R30-17-5 二期: 弹层候选缓存写入 (整体替换 Map 实例触发 @Local 刷新,
   *  同 HistoryPanel.senderRoleCache 模式) */
  private cachePreview(url: string, wp: TGWebPage): void {
    const next: Map<string, TGWebPage> = new Map(this.previewCache);
    next.set(url, wp);
    this.previewCache = next;
  }

  /** R30-17-5 二期: 候选集变化 → 缓存裁剪 (仅保留当前候选集的条目, 防旧文本 URL 残留在弹层);
   *  R34-17-5 三期: 失败集同裁剪 — URL 离开候选集即解除失败标记 (重新输入可再自动请求) */
  private prunePreviewCache(urls: string[]): void {
    let changed: boolean = false;
    const next: Map<string, TGWebPage> = new Map();
    this.previewCache.forEach((wp: TGWebPage, u: string) => {
      if (urls.indexOf(u) >= 0) {
        next.set(u, wp);
      } else {
        changed = true;
      }
    });
    if (changed) {
      this.previewCache = next;
    }
    let fChanged: boolean = false;
    const fNext: Set<string> = new Set();
    this.previewFailed.forEach((u: string) => {
      if (urls.indexOf(u) >= 0) {
        fNext.add(u);
      } else {
        fChanged = true;
      }
    });
    if (fChanged) {
      this.previewFailed = fNext;
    }
  }

  /** 请求链接预览 (getLinkPreview, td_api.h class getLinkPreview: text:formattedText +
   *  link_preview_options:linkPreviewOptions = LinkPreview; tl 注释: "Returns a 404 error if
   *  the text has no link preview" → 无预览即 404 异常, catch 走失败候选语义 (tdesktop
   *  失败缓存 null 同款 — 预览卡收起, 弹层失败行提示"无预览")。
   *  R49-F05: 改走 TDLibService.getLinkPreview 封装 (30s 超时 — 弱网 HTTP 抓取不误标"无预览";
   *  封装内部 buildLinkPreviewOptions 补齐默认字段, 传空 options 语义等同默认不禁用) */
  private async loadLinkPreview(url: string): Promise<void> {
    const seq: number = ++this.linkPreviewSeq;
    this.linkPreviewUrl = url;
    // R34-17-5 三期: 弹层缓存命中 → 预览卡即刻同步 (切换无加载闪烁), 后台刷新续期;
    // 未缓存 → 加载态 (原逻辑)
    const cached: TGWebPage | undefined = this.previewCache.get(url);
    this.linkPreviewData = cached;
    this.linkPreviewLoading = cached === undefined;
    try {
      // R49-F05: 改走封装 getLinkPreview (30s 超时; 内部构造 formattedText + 补齐默认字段的
      // linkPreviewOptions), 不再直调 send 走默认 15s 超时 — 弱网下预览误标"无预览" (R48-B14)
      const res: Record<string, Object> = await TDLibService.getInstance().getLinkPreview(url);
      // 过期响应丢弃 (等待期间文本已变/已移除/已切会话 → 不覆盖新状态)
      if (seq !== this.linkPreviewSeq || url !== this.linkPreviewUrl) return;
      const wp: TGWebPage | undefined = this.linkPreviewToWebPage(res, url);
      if (wp === undefined) {
        // 解析不出预览 (防御分支) → 同失败语义; 当前展示缓存旧数据则保留 (数据仍有效)
        if (cached !== undefined) {
          this.linkPreviewLoading = false;
          return;
        }
        this.failPreviewUrl(url);
        return;
      }
      this.linkPreviewData = wp;
      this.linkPreviewLoading = false;
      // R30-17-5 二期: 成功结果入弹层候选缓存 (已加载候选带缩略图/标题, 未加载纯 URL 行)
      this.cachePreview(url, wp);
      // R34-17-5 三期: 加载成功 → 解除该候选失败标记 (行提示消失, 恢复自动请求资格)
      this.clearPreviewFailed(url);
      this.preloadPreviewThumb(seq, wp);
    } catch (e) {
      if (seq !== this.linkPreviewSeq) return;
      // R34-17-5 三期: 无预览 (404) / 网络失败 — 预览卡收起 (原 R9 静默收起语义), 弹层保留并
      // 标记失败候选 ("无预览"提示, 供继续选择其它候选); 展示缓存旧数据时保留卡片 (数据仍有效)
      if (cached !== undefined) {
        this.linkPreviewLoading = false;
        return;
      }
      this.failPreviewUrl(url);
    }
  }

  /** R34-17-5 三期: 候选加载失败 (404/网络) — 预览卡收起 (原 R9 静默收起语义), 弹层保留并标记
   *  失败候选 (行"无预览"提示, 供继续选择其它候选); 令牌自增作废在途响应/缩略图回填;
   *  失败 URL 不自动重试 (detectLinkPreview 跳过), 仅显式再选 (弹层点击/行内切换) 时重试 */
  private failPreviewUrl(url: string): void {
    this.linkPreviewSeq++;
    this.linkPreviewUrl = '';
    this.linkPreviewData = undefined;
    this.linkPreviewLoading = false;
    const next: Set<string> = new Set(this.previewFailed);
    next.add(url);
    this.previewFailed = next;
  }

  /** R34-17-5 三期: 失败标记解除 (加载成功; 整体替换 Set 实例触发 @Local 刷新) */
  private clearPreviewFailed(url: string): void {
    if (!this.previewFailed.has(url)) return;
    const next: Set<string> = new Set(this.previewFailed);
    next.delete(url);
    this.previewFailed = next;
  }

  /** getLinkPreview 响应 (linkPreview, td_api.h) → TGWebPage。
   *  字段映射与 commons/core mapper/Media.ets:506-532 的 message link_preview 分支一致
   *  (description 为 formattedText 对象); 缩略图 type 分派为 thumbFromLinkPreview
   *  (Media.ets:110) 的本地镜像 — Mapper 在 commons/core (本任务禁改), 无法导出复用,
   *  已登记联动待办 (抽公共"链接预览 → TGWebPage"映射下沉 commons) */
  private linkPreviewToWebPage(lp: Record<string, Object>, url: string): TGWebPage | undefined {
    const descRaw: Object | undefined = lp['description'];
    const descObj: Record<string, Object> | undefined =
      typeof descRaw === 'object' && descRaw !== null ? descRaw as Record<string, Object> : undefined;
    // R29-17-3/17-7: linkPreviewType 名入模型 (分型渲染) + type 对象内 minithumbnail 占位
    // (linkPreview 顶层无 minithumbnail, tl:4496; 与 mapper/Media.ets 消息路径映射一致)
    const typeRaw: Object | undefined = lp['type'];
    const typeObj: Record<string, Object> | undefined =
      typeof typeRaw === 'object' && typeRaw !== null ? typeRaw as Record<string, Object> : undefined;
    return {
      url: url,
      displayUrl: String(lp['display_url'] ?? url),
      siteName: String(lp['site_name'] ?? ''),
      title: String(lp['title'] ?? ''),
      description: descObj !== undefined ? String(descObj['text'] ?? '') : String(descRaw ?? ''),
      thumbFileId: this.previewThumbFileId(lp),
      thumbPath: '',
      author: String(lp['author'] ?? ''),
      instantViewVersion: Number(lp['instant_view_version'] ?? 0),
      hasLargeMedia: lp['has_large_media'] === true,
      type: typeObj !== undefined ? String(typeObj['@type'] ?? '') : '',
      minithumb: this.previewMinithumb(lp, typeObj),
    };
  }

  /** 预览缩略图占位 data (R29-17-7): linkPreview 顶层无 minithumbnail (tl:4496), 取 type 对象内
   *  photo 系承载的 minithumbnail.data (photo/cover/thumbnail/media.thumbnail — photo 对象带
   *  minithumbnail 字段, tl:581); 与 mapper/Media.ets minithumbFromLinkPreview 分派一致 (镜像原因同上);
   *  旧版 webPage 顶层 photo 兜底; 取不到返回空串 (无占位, 缩略图未就绪即纯文本卡) */
  private previewMinithumb(lp: Record<string, Object>, type: Record<string, Object> | undefined): string {
    const photoOf = (photoRaw: Object | undefined): string => {
      const photo: Record<string, Object> | undefined = photoRaw as Record<string, Object> | undefined;
      if (photo === undefined) return '';
      const mini: Record<string, Object> | undefined = photo['minithumbnail'] as Record<string, Object> | undefined;
      return mini !== undefined ? String(mini['data'] ?? '') : '';
    };
    if (type === undefined) return photoOf(lp['photo']);
    const t: string = String(type['@type'] ?? '');
    if (t === 'linkPreviewTypeArticle' || t === 'linkPreviewTypeApp' || t === 'linkPreviewTypeWebApp'
      || t === 'linkPreviewTypePhoto' || t === 'linkPreviewTypeUser' || t === 'linkPreviewTypeChat'
      || t === 'linkPreviewTypeDirectMessagesChat' || t === 'linkPreviewTypeChannelBoost'
      || t === 'linkPreviewTypeSupergroupBoost' || t === 'linkPreviewTypeVideoChat') {
      return photoOf(type['photo']);
    }
    if (t === 'linkPreviewTypeVideo') {
      return photoOf(type['cover']);
    }
    if (t === 'linkPreviewTypeEmbeddedAnimationPlayer' || t === 'linkPreviewTypeEmbeddedAudioPlayer'
      || t === 'linkPreviewTypeEmbeddedVideoPlayer') {
      return photoOf(type['thumbnail']);
    }
    let media: Record<string, Object> | undefined;
    if (t === 'linkPreviewTypeAnimation') media = type['animation'] as Record<string, Object> | undefined;
    else if (t === 'linkPreviewTypeAudio') media = type['audio'] as Record<string, Object> | undefined;
    else if (t === 'linkPreviewTypeDocument') media = type['document'] as Record<string, Object> | undefined;
    else if (t === 'linkPreviewTypeBackground') media = type['document'] as Record<string, Object> | undefined;
    else if (t === 'linkPreviewTypeVideoNote') media = type['video_note'] as Record<string, Object> | undefined;
    else if (t === 'linkPreviewTypeVoiceNote') media = type['voice_note'] as Record<string, Object> | undefined;
    else if (t === 'linkPreviewTypeSticker') media = type['sticker'] as Record<string, Object> | undefined;
    else if (t === 'linkPreviewTypeStickerSet') {
      const st: Record<string, Object>[] | undefined = type['stickers'] as Record<string, Object>[] | undefined;
      if (st !== undefined && st.length > 0) media = st[0];
    } else if (t === 'linkPreviewTypeTheme') {
      const docs: Record<string, Object>[] | undefined = type['documents'] as Record<string, Object>[] | undefined;
      if (docs !== undefined && docs.length > 0) media = docs[0];
    }
    if (media !== undefined) {
      const thumbRaw: Object | undefined = t === 'linkPreviewTypeAudio'
        ? media['album_cover_thumbnail'] : media['thumbnail'];
      return photoOf(thumbRaw);
    }
    return photoOf(lp['photo']);
  }

  /** 预览缩略图 file.id (linkPreview.type → LinkPreviewType 对象, td_api.h): photo/chatPhoto
   *  承载型取 photo.sizes; 视频预览封面在 cover:photo (tl:4464); Embedded*Player 取
   *  thumbnail photo.sizes; 媒体对象型取对象内 thumbnail.file (audio 为 album_cover_thumbnail,
   *  tl:564; voiceNote 无缩略图字段 → 恒 0); 兜底旧版 webPage.photo。
   *  与 mapper/Media.ets thumbFromLinkPreview 分派一致 (镜像原因同上) */
  private previewThumbFileId(lp: Record<string, Object>): number {
    const type: Record<string, Object> | undefined = lp['type'] as Record<string, Object> | undefined;
    if (type === undefined) return 0;
    const t: string = String(type['@type'] ?? '');
    const sizesOf = (photoRaw: Object | undefined): number => {
      const photo: Record<string, Object> | undefined = photoRaw as Record<string, Object> | undefined;
      if (photo === undefined) return 0;
      const sizes: Record<string, Object>[] | undefined = photo['sizes'] as Record<string, Object>[] | undefined;
      return sizes === undefined ? 0 : this.thumbFromSizes(sizes);
    };
    if (t === 'linkPreviewTypeArticle' || t === 'linkPreviewTypeApp' || t === 'linkPreviewTypeWebApp'
      || t === 'linkPreviewTypePhoto' || t === 'linkPreviewTypeUser' || t === 'linkPreviewTypeChat'
      || t === 'linkPreviewTypeDirectMessagesChat' || t === 'linkPreviewTypeChannelBoost'
      || t === 'linkPreviewTypeSupergroupBoost' || t === 'linkPreviewTypeVideoChat') {
      return sizesOf(type['photo']);
    }
    if (t === 'linkPreviewTypeVideo') {
      return sizesOf(type['cover']);
    }
    if (t === 'linkPreviewTypeEmbeddedAnimationPlayer' || t === 'linkPreviewTypeEmbeddedAudioPlayer'
      || t === 'linkPreviewTypeEmbeddedVideoPlayer') {
      return sizesOf(type['thumbnail']);
    }
    // 媒体对象型预览: 取对象内 thumbnail.file (tl:552 animation/575 document/593 sticker/616 videoNote)
    let media: Record<string, Object> | undefined;
    if (t === 'linkPreviewTypeAnimation') media = type['animation'] as Record<string, Object> | undefined;
    else if (t === 'linkPreviewTypeAudio') media = type['audio'] as Record<string, Object> | undefined;
    else if (t === 'linkPreviewTypeDocument') media = type['document'] as Record<string, Object> | undefined;
    else if (t === 'linkPreviewTypeBackground') media = type['document'] as Record<string, Object> | undefined;
    else if (t === 'linkPreviewTypeVideoNote') media = type['video_note'] as Record<string, Object> | undefined;
    else if (t === 'linkPreviewTypeVoiceNote') media = type['voice_note'] as Record<string, Object> | undefined;
    else if (t === 'linkPreviewTypeSticker') media = type['sticker'] as Record<string, Object> | undefined;
    else if (t === 'linkPreviewTypeStickerSet') {
      const st: Record<string, Object>[] | undefined = type['stickers'] as Record<string, Object>[] | undefined;
      if (st !== undefined && st.length > 0) media = st[0];
    } else if (t === 'linkPreviewTypeTheme') {
      const docs: Record<string, Object>[] | undefined = type['documents'] as Record<string, Object>[] | undefined;
      if (docs !== undefined && docs.length > 0) media = docs[0];
    }
    if (media !== undefined) {
      const thumbRaw: Object | undefined = t === 'linkPreviewTypeAudio'
        ? media['album_cover_thumbnail'] : media['thumbnail'];
      const thumb: Record<string, Object> | undefined = thumbRaw as Record<string, Object> | undefined;
      const f: Record<string, Object> | undefined =
        thumb !== undefined ? thumb['file'] as Record<string, Object> | undefined : undefined;
      return f !== undefined ? Number(f['id'] ?? 0) : 0;
    }
    // 兜底: 旧版 webPage 对象 (顶层 photo, tl:4488)
    return sizesOf(lp['photo']);
  }

  /** photo.sizes 最小可用缩略图 (type 优先级 s<m<x<y<w; mapper/Media.ets thumbFromSizes 镜像) */
  private thumbFromSizes(sizes: Record<string, Object>[]): number {
    const order: string[] = ['s', 'm', 'x', 'y', 'w'];
    let best: number = 0;
    let bestIdx: number = -1;
    for (const sz of sizes) {
      const t: string = String(sz['type'] ?? '');
      const idx: number = order.indexOf(t);
      if (idx >= 0 && (bestIdx < 0 || idx < bestIdx)) {
        const photo: Record<string, Object> | undefined = sz['photo'] as Record<string, Object> | undefined;
        if (photo !== undefined) {
          const fid: number = Number(photo['id'] ?? 0);
          if (fid > 0) {
            best = fid;
            bestIdx = idx;
          }
        }
      }
    }
    return best;
  }

  /** 预览缩略图下载回填 (消息预览 MessageBubble.ets:247 同款: MediaStore 下载 → thumbPath;
   *  失败静默保留无图卡片 — linkPreview 路径通常无 minithumb 占位, 无图即纯文本卡) */
  private async preloadPreviewThumb(seq: number, wp: TGWebPage): Promise<void> {
    if (wp.thumbFileId <= 0) return;
    try {
      const p: string = await MediaStore.getInstance().download(wp.thumbFileId, 4);
      // 过期响应丢弃 + 引用守卫 (卡片已被新预览替换/清除)
      if (seq !== this.linkPreviewSeq || this.linkPreviewData !== wp || p.length === 0) return;
      // 字段级复制触发重渲染 (ArkTS 禁对象展开)
      this.linkPreviewData = {
        url: wp.url, displayUrl: wp.displayUrl, siteName: wp.siteName, title: wp.title,
        description: wp.description, thumbFileId: wp.thumbFileId, thumbPath: p,
        author: wp.author, instantViewVersion: wp.instantViewVersion, minithumb: wp.minithumb,
        hasLargeMedia: wp.hasLargeMedia, type: wp.type,
      };
      // R30-17-5 二期: 缩略图就绪 → 同步弹层候选缓存 (行缩略图随之可见)
      this.cachePreview(wp.url, this.linkPreviewData as TGWebPage);
    } catch (e) {
      // 缩略图下载失败: 保留无图卡片 (消息预览同款静默)
    }
  }

  /** 加载态占位 webPage (TGWebPagePreview loading 模式仅消费 url 显示) */
  private loadingWebPage(url: string): TGWebPage {
    return {
      url: url, displayUrl: url, siteName: '', title: '', description: '',
      thumbFileId: 0, thumbPath: '',
    };
  }

  /** 用户移除预览 (✕ 点击; tdesktop WebPageDraft.removed 语义): 收起卡片, 同一 URL 不再自动请求;
   *  发送时 effectiveDisableLinkPreview 联动 link_preview_options.is_disabled=true (本条不带预览) */
  private removeLinkPreview(): void {
    this.linkPreviewSeq++;
    this.linkPreviewData = undefined;
    this.linkPreviewLoading = false;
    this.linkPreviewRemoved = true;
    // R49 F27: 移除预览 → 撤销手动选中标记 (发送走 is_disabled 禁用, 与 url 锁定无关)
    this.linkPreviewManual = false;
  }

  /** 发送时生效的链接预览禁用值: 用户手动开关 (TGSendMenu) 或 已移除预览 (本条消息不带预览);
   *  普通发送仅当文本仍含被移除的 URL 时才算禁用 — 链接已删/已换则预览恢复;
   *  R29-17-2 编辑模式: 移除预览 (✕) 直接禁用 (editMessageText 带 is_disabled=true, 与文本是否
   *  仍含链接无关 — 原预览链接不在文本时服务端忽略 is_disabled, 无副作用) */
  private effectiveDisableLinkPreview(): boolean {
    if (this.disableLinkPreview) return true;
    if (this.composeState.mode === 2) return this.linkPreviewRemoved;
    if (!this.linkPreviewRemoved || this.linkPreviewUrl.length === 0) return false;
    return this.extractPreviewUrls(this.text).indexOf(this.linkPreviewUrl) >= 0;
  }

  /** 清空预览状态 (无链接/发送完成/切会话/进入编辑): 令牌作废 + 定时器清理 + 解除移除标记;
   *  R30-17-5 二期: 预览卡消失 → 候选弹层收起 + 缓存清空 (候选随文本同生命周期);
   *  R34-17-5 三期: 失败集同清空 (会话级重置后失败标记不跨文本残留) */
  private clearLinkPreview(): void {
    this.linkPreviewSeq++;
    if (this.linkPreviewTimer >= 0) {
      clearTimeout(this.linkPreviewTimer);
      this.linkPreviewTimer = -1;
    }
    this.linkPreviewUrl = '';
    this.linkPreviewData = undefined;
    this.linkPreviewLoading = false;
    this.linkPreviewRemoved = false;
    // R49 F27: 全清 → 手动选中标记同步复位
    this.linkPreviewManual = false;
    this.linkPickerVisible = false;
    this.previewCache = new Map();
    this.previewFailed = new Set();
  }


  // ==================== 上传进度追踪 (B7: 上传进度事件流, 输入区上方进度条) ====================
  // 数据流: 发送本地文件 (inputFileLocal) 前先经 preliminaryUploadFile (td_api.tl:13801) 预声明上传,
  //   TDLib 经文件更新广播进度 (file.remote.is_uploading_active / uploaded_size /
  //   is_uploading_completed; 预上传完成即置位 — FileManager.cpp:4091 persistent_file_id 非空;
  //   上传中 local.path 保留源路径 → 文件名可显示; 本地文件 file.id 对路径稳定)。
  // 本组件订阅全局上传进度, 按 file.id 维护条目; 100ms 节流同步 @Local 渲染快照 (按发起会话过滤)。
  // 取消: 预上传阶段 cancelPreliminaryUploadFile (td_api.tl:13804, 仅对预上传生效, 走公开 send);
  //   发送阶段 TDLib 无公开取消 API → 仅本地移除条目。失败: 显示重试, 按扩展名推断类型重发。

  /** 上传进度事件回调 (订阅见 aboutToAppear, 退订见 aboutToDisappear) */
  private uploadCb: (p: UploadProgress) => void = (p: UploadProgress) => {
    const fid = p.fileId;
    if (fid <= 0) return;
    const now = Date.now();
    const active = p.active;
    const completed = p.completed;
    if (active) {
      // 上传进行中: 新建或更新条目 (TDLib 自动重传/网络恢复时 failed 条目恢复 uploading)
      const uploaded = p.uploaded;
      const item = this.uploadMap.get(fid);
      if (!item) {
        const srcPath = p.localPath;
        const size = p.size;
        const name = srcPath.length > 0 ? srcPath.substring(srcPath.lastIndexOf('/') + 1) : '';
        // @ObservedV2 class 必须 new 实例化 (对象字面量构造不具备被观测能力)
        const fresh: UploadItem = new UploadItem();
        fresh.fileId = fid;
        fresh.chatId = Dialogs.getInstance().getSelectedId();
        fresh.name = name.length > 0 ? name : rs('composer_uploading', '正在上传') + ' ' + fid;
        fresh.srcPath = srcPath;
        fresh.size = size > 0 ? size : 0;
        fresh.uploaded = uploaded;
        fresh.status = 'uploading';
        fresh.speed = 0;
        fresh.lastTs = now;
        fresh.lastUploaded = uploaded;
        this.uploadMap.set(fid, fresh);
      } else {
        // 速度平滑: 300ms 最小采样间隔 (高频上传进度下时间差过小噪声大), EMA 0.7/0.3 抗抖动
        if (item.status === 'failed') item.status = 'uploading';
        if (now - item.lastTs >= 300 && uploaded > item.lastUploaded) {
          const inst = (uploaded - item.lastUploaded) * 1000 / (now - item.lastTs);
          item.speed = item.speed > 0 ? Math.round(item.speed * 0.7 + inst * 0.3) : Math.round(inst);
        }
        item.uploaded = uploaded;
        item.lastTs = now;
        item.lastUploaded = uploaded;
        if (item.size <= 0) {
          const size = p.size;
          item.size = size;
        }
      }
      this.uploadDoneAt.delete(fid);
      this.syncUploads(now, false);
    } else if (completed) {
      // 上传完成: 进度拉满, 延迟移除 (消息落地视觉缓冲; 上传完成后 sendMessage 几乎必然成功)
      const item = this.uploadMap.get(fid);
      if (item && item.status !== 'completed') {
        item.status = 'completed';
        item.uploaded = Math.max(item.uploaded, p.size);
        this.uploadDoneAt.set(fid, now);
        this.scheduleUploadDone();
      }
      this.syncUploads(now, true);
    } else {
      // 非活动非完成: 本组件发起的取消 (条目已本地移除, 无需处理);
      // 否则 → 上传失败 (网络中断/TDLib 放弃) → 显示重试
      if (this.uploadMap.has(fid)) {
        const item = this.uploadMap.get(fid) as UploadItem;
        if (item.status === 'uploading') {
          item.status = 'failed';
          this.syncUploads(now, true);
        }
      }
    }
  };

  /** 渲染快照同步 (100ms 节流; force=true 强制立即刷新 — 取消/重试/移除等结构性变化)。
   *  快照按发起会话过滤: 上传条目 map 跨会话共享, 切会话后旧会话条目不再显示 (防误在
   *  新会话看到旧会话的上传失败项并重试 → 文件发错会话) */
  private syncUploads(now: number, force: boolean): void {
    if (!force && now - this.lastUploadUiTs < 100) return;
    this.lastUploadUiTs = now;
    const curChatId = Dialogs.getInstance().getSelectedId();
    const arr: UploadItem[] = [];
    this.uploadMap.forEach((it: UploadItem) => {
      if (it.chatId === curChatId) arr.push(it);
    });
    this.uploads = arr;
  }

  /** 完成条目的延迟移除 (uploadDoneAt: fileId → 完成时间戳; 每 1.2s 清理一批到期条目) */
  private scheduleUploadDone(): void {
    if (this.uploadDoneTimer >= 0) return;
    this.uploadDoneTimer = setTimeout(() => {
      this.uploadDoneTimer = -1;
      const now = Date.now();
      const done: number[] = [];
      this.uploadDoneAt.forEach((ts: number, fid: number) => {
        if (now - ts >= 1200) done.push(fid);
      });
      let changed = false;
      for (const fid of done) {
        this.uploadDoneAt.delete(fid);
        this.uploadMap.delete(fid);
        this.uploadSent.delete(fid);
        this.uploadCancelled.delete(fid);
        changed = true;
      }
      if (this.uploadDoneAt.size > 0) this.scheduleUploadDone();
      if (changed) this.syncUploads(now, true);
    }, 1200) as number;
  }

  /**
   * 取消上传 (R2-1 impl-04 修复): 原调用 TDLib 不存在的 cancelUploadFile (grep td_api.tl 无此方法,
   * 调用必失败被 catch 吞掉 → 取消按钮实际无效, 上传继续)。
   * 现按上传阶段分流: 预上传阶段 → cancelPreliminaryUploadFile (td_api.tl:13804, 仅对
   * preliminaryUploadFile 预上传生效 — Requests.cpp:6393 实现为 cancel_upload, 会中断该 file_id
   * 当前上传); 已进入发送阶段 → TDLib 无公开取消 API, 仅本地移除条目 (消息仍会发出)。
   * 本地立即移除条目, 防 TDLib 继续上传浪费流量。 */
  private cancelUpload(fid: number): void {
    if (!this.uploadMap.has(fid)) return;
    const sent: boolean = this.uploadSent.has(fid);
    this.uploadMap.delete(fid);
    this.uploadDoneAt.delete(fid);
    this.syncUploads(Date.now(), true);
    if (!sent) {
      // 预上传阶段: 记录取消 (发送等待循环据此跳过该文件), 并请求 TDLib 中止上传
      this.uploadCancelled.add(fid);
      // R53 Y02b: 收敛至 UploadTracker.cancelUpload (取消请求失败忽略:
      // 上传可能仍在继续, 后续上传进度会重建条目供再次取消)
      UploadTracker.getInstance().cancelUpload(fid).catch(() => {
        // 取消请求失败忽略: 上传可能仍在继续, 后续上传进度会重建条目供再次取消
      });
    }
  }

  /**
   * 预上传单文件 (R2-1 impl-04): preliminaryUploadFile 声明上传并立即返回 File{id} (td_api.tl:13801,
   *  签名 file:InputFile file_type:FileType priority:int32 = File; 实现 FileManager.cpp:5324 —
   *  get_input_file_id 归一为本地文件 id 后异步 upload, 立即返回 file 对象)。
   * - file: inputFileLocal{path} — 与后续 sendMessage 用同一路径时 TDLib 命中同一 file_id
   *   (本地文件 id 对路径稳定), 上传完成后 remote 已缓存 → 发送时直接复用不再重传
   * - file_type: kind 推断 (photo/video/audio/voice/document; 传 null 亦允许 — 官方注释
   *   "pass null if unknown", 仅影响 TDLib 内部文件分类) — R53 Y02b 起构造收口
   *   UploadTracker.predeclareUpload (含 priority=32 与 10s 超时, 本方法仅传 path/kind)
   * - 官方注释 (tl:13795-13797): 预上传适合"正在录制的语音/视频笔记"场景, 进度经文件更新
   *   广播; 上传完成前可经 cancelPreliminaryUploadFile 中止
   * 返回 file.id (0=声明失败, 调用方降级为直接发送由 TDLib 自动上传兜底)。 */
  private async predeclareUpload(path: string, kind: string): Promise<number> {
    try {
      return await UploadTracker.getInstance().predeclareUpload(path, kind);
    } catch (e) {
      // 声明失败 (路径不可读/参数错误): 返回 0, 由发送链路降级 (sendMessage 自动上传兜底)
      return 0;
    }
  }

  /**
   * 等待预上传完成 (轮询 uploadMap — 由 uploadCb 的上传进度事件驱动, 150ms 间隔)。
   * 结束条件: 完成 (is_uploading_completed 置位或 uploaded>=size) / 用户取消 / 上传失败 /
   * 静默就绪 (条目 3s 从未出现 — 极小文件/服务器缓存命中的预上传可能无 active 事件直接
   * completed, uploadCb 的 completed 分支不建条目, 无静默期会空等到超时) / 超时 (60s)。
   * 任何结束态都不阻塞后续发送 — 取消由调用方按 uploadCancelled 过滤, 失败/超时由
   * TDLib 发送时自动上传兜底 (同一 file_id 上传中断后续传, sendMessage 内部会等待就绪)。 */
  private waitUploadDone(fid: number, timeoutMs: number): Promise<boolean> {
    return new Promise<boolean>((resolve: (v: boolean) => void) => {
      const started: number = Date.now();
      const quiet: number = 3000;
      const poll = (): void => {
        if (this.uploadCancelled.has(fid)) {
          resolve(false);
          return;
        }
        const item: UploadItem | undefined = this.uploadMap.get(fid);
        if (item !== undefined) {
          if (item.status === 'completed' || (item.size > 0 && item.uploaded >= item.size)) {
            resolve(true);
            return;
          }
          if (item.status === 'failed') {
            // 上传失败 (网络中断等): 不阻塞发送, TDLib 发送时自动重试上传
            resolve(false);
            return;
          }
        }
        const elapsed: number = Date.now() - started;
        if (item === undefined && elapsed >= quiet) {
          // 静默就绪: 从未收到该 file_id 的上传进度 → TDLib 未实际上传 (太小/已缓存)
          resolve(true);
          return;
        }
        if (elapsed >= timeoutMs) {
          resolve(false);
          return;
        }
        setTimeout(poll, 150) as number;
      };
      poll();
    });
  }

  /** 失败重试: 按源路径扩展名推断消息类型, 重新走发送链路 (History.sendMediaPath);
   *  无源路径 (文件更新未携带) 时仅移除条目, 由用户重新选择发送。
   *  (R2-1 impl-04: 重试不再预上传 — 直接发送由 TDLib 自动上传, 上传失败恢复时
   *  上传进度重建条目; 同路径文件若之前已上传完成则复用 remote 不重传)
   *  R42 A2 (R41 B1 P3 销项): 重试语义对齐 resendMessage 五分支 — fromResend=true 显式
   *  传参覆盖, sendMediaPath 不读 composeState 兜底 (防失败重试误挂用户当前活跃回复并
   *  消费回复条, 同型误挂); replyToMsgId 取失败占位消息自身值 (相册失败占位
   *  mediaUrl===srcPath 且 status=Failed 时携带原回复引用, 与 resendMessage 用
   *  msg.replyToMsgId 同源; 单媒体链路无占位 → 0, 重试不带回复) */
  private retryUpload(fid: number): void {
    const item = this.uploadMap.get(fid);
    if (!item) return;
    const path = item.srcPath;
    this.uploadMap.delete(fid);
    this.uploadDoneAt.delete(fid);
    this.uploadSent.delete(fid);
    this.uploadCancelled.delete(fid);
    this.syncUploads(Date.now(), true);
    if (path.length === 0) return;
    // R42 A2: 失败占位反查 (取最迟一条同路径 Failed 媒体占位 — 相册占位 replyToMsgId
    // 携带原回复引用; 单媒体发送无占位, 反查落空 → 0, fromResend=true 下不读 composeState)
    // R45 A1 (R44 C1 G3 销项): 反查改调 History.findLatestFailedPlaceholder (R44 A5 helper
    // 公开化) — (date,id) 双键取最迟创建 (原尾部反向扫描 = 取最大负 id, 占位 id 随机,
    // 与「最迟」相反, 同 A5 修复前缺陷); 且 helper 扫 History 全量列表 (原 getMessages()
    // 为话题过滤视图, 占位在非当前话题时反查落空 → 回复引用丢失, report-R44-a5.md:49)
    const placeholder = History.getInstance().findLatestFailedPlaceholder(path);
    const replyToMsgId: number = placeholder !== undefined && placeholder.replyToMsgId > 0
      ? placeholder.replyToMsgId : 0;
    // R45 A1 (R44 C1 G2 销项): 重试失败补 toast — sendMediaPath 失败静默返回 false (不
    // reject, 内部全 catch), 原 .catch 实际永远不触发 → 重试失败完全静默; 检查返回值补
    // 提示 (复用 resend_failed key, R44 A6 已建; 失败时旧占位保留红圈可再重试, toast 与
    // resendMessage 四分支同口径)
    History.getInstance().sendMediaPath(path, this.inferRetryKind(path), '', replyToMsgId, {}, true)
      .then((ok: boolean): void => {
        if (!ok) {
          this.getUIContext().getPromptAction().showToast({ message: rs('resend_failed', '重发失败') });
        }
      }).catch(() => {
      // 防御兜底: sendMediaPath 内部全 catch 不 reject, 此分支理论不可达 (沿用原 .catch)
    });
  }

  /** 重试类型推断 (与原发送类型近似; 语音/相册等特殊链路降级为单文件重发) */
  private inferRetryKind(path: string): string {
    const lower = path.toLowerCase();
    if (lower.endsWith('.jpg') || lower.endsWith('.jpeg') || lower.endsWith('.png')
      || lower.endsWith('.webp') || lower.endsWith('.bmp') || lower.endsWith('.heic')) {
      return 'photo';
    }
    if (lower.endsWith('.mp4') || lower.endsWith('.mov') || lower.endsWith('.mkv')
      || lower.endsWith('.avi') || lower.endsWith('.webm') || lower.endsWith('.m4v')) {
      return 'video';
    }
    if (lower.endsWith('.m4a') || lower.endsWith('.mp3') || lower.endsWith('.ogg')
      || lower.endsWith('.opus') || lower.endsWith('.aac') || lower.endsWith('.wav')) {
      return 'audio';
    }
    return 'file';
  }

  /** 上传进度行 (B7): 组件化 → UploadProgressRowView (@Param + @ObservedV2 深度观察,
   *  uploaded/speed/status 属性变化实时刷新 — A08 P1 修复: 原 @Builder 按值传 +
   *  ForEach 同 key 不重建, 进度条卡在首帧; 百分比/状态/速度标签逻辑已随组件迁移) */

  // ==================== 输入历史 (03-5, tdesktop field_history 简化版) ====================
  /** 记录已发送文本 (非编辑模式 doSend 成功后调用): 相邻去重, 上限 50。
   *  仅记录纯文本发送 (贴纸/GIF/媒体 caption 不入历史 — tdesktop field_history 同语义) */
  private pushSentHistory(text: string): void {
    const t = text.trim();
    if (t.length === 0) return;
    if (this.sentHistory.length > 0 && this.sentHistory[this.sentHistory.length - 1] === t) return;
    this.sentHistory.push(t);
    if (this.sentHistory.length > 50) {
      this.sentHistory.shift();
    }
  }

  /** 空输入框 ↑: 逐条回溯本地已发送文本 (tdesktop: 输入框空时按 ↑ 遍历历史发送)。
   *  仅空输入框 + 非编辑模式触发 (编辑态 ↑ 用于光标移动); 回溯中继续 ↑ 取更旧一条;
   *  到底后保持最新一条 (不循环, tdesktop 语义)。返回是否消费按键 */
  private historyBack(): boolean {
    if (this.composeState.mode === 2) return false;
    if (this.text.length > 0) return false;
    if (this.sentHistory.length === 0) return false;
    if (this.histCursor < 0) {
      this.histCursor = this.sentHistory.length - 1;
    } else if (this.histCursor > 0) {
      this.histCursor--;
    }
    this.text = this.sentHistory[this.histCursor];
    this.overLength = this.text.length > 4096;
    // 程序化文本变更不触发 onTextChange → 手动收贴纸建议 (同 composeCb 模式)
    this.stickerSuggestVisible = false;
    return true;
  }

  /** 回溯中 ↓: 回到更新一条 (tdesktop: 往下遍历); 回到最新后清空输入框。
   *  非回溯态 ↓ 放行默认行为 (光标移到行尾)。返回是否消费按键 */
  private historyForward(): boolean {
    if (this.histCursor < 0) return false;
    if (this.histCursor < this.sentHistory.length - 1) {
      this.histCursor++;
      this.text = this.sentHistory[this.histCursor];
      this.overLength = this.text.length > 4096;
      this.stickerSuggestVisible = false;
    } else {
      this.text = '';
      this.overLength = false;
      this.histCursor = -1;
    }
    return true;
  }

  /** 回复/编辑预览条文本 (R22 12-2b): 引用片段优先 — 编辑带引用块 (replyQuoteText) 的
   *  消息时预览条显示引用片段本身 (PC 语义, tdesktop 编辑带引用的回复时预览条展示引用块);
   *  无引用块/非编辑态回退 targetText, 行为与旧版一致 */
  private quotePreviewText(): string {
    if (this.composeState.mode === 2 && this.editQuoteText.length > 0) {
      return this.editQuoteText;
    }
    return this.composeState.targetText;
  }

  /** R29-45-3: silentOverride 可选 — Ctrl+Shift+Enter 静默发送 (tdesktop 命令 SendSilentMessage,
   *  无默认键位按通用惯例绑定; 仅本次发送静默, 不改变 silentSend 开关, 一次性开关照常复位)。
   *  发送链纯逻辑 (写权限/慢速/超长拦截 → 编辑态/链接预览/提醒透传 → 输入清空/草稿作废)
   *  → ComposerSendFlow.doSend (状态经回调注入, 行为零变化) */
  private doSend(silentOverride?: boolean): void {
    this.sendFlow.doSend(silentOverride);
  }

  /**
   * ✕ 清空输入按钮 (PC_23, tdesktop history_compose 输入框右侧清除按钮): 清文本 + 收联想面板 + 光标归位。
   * 聚焦: TextArea 位于 TGComposePanel 组件内 (禁改), 无组件 id 无法 requestFocus
   * (SearchOverlay:73 同款聚焦需 id); 点击 ✕ 不转移焦点 (✕ 非 focusable) →
   * 输入中点击时焦点保持在输入框, caretPosition(0) 归位光标即可直接继续输入。
   * 清空收尾对齐 doSend/pickStickerSuggest: pendingDraft 快照作废 + 立即清云端草稿,
   * 防 1s 防抖定时器把旧文本重新写回。
   */
  private clearInput(): void {
    this.text = '';
    // 49-3: ✕ 清空输入 → 主动取消 typing 状态
    this.cancelChatAction();
    // 03-5: 清空即退出输入历史回溯态 (防回溯中 ✕ 后 ↑ 从旧游标继续而非最新一条)
    this.histCursor = -1;
    this.overLength = false;
    this.resetSuggestPanels();
    this.closeInlinePanel();
    // R9-17-1: 清空预览状态 (文本已清, 防残留预览卡挂在空输入行上方)
    this.clearLinkPreview();
    try {
      this.taController.caretPosition(0);
    } catch (e) {
      // 光标归位失败不阻塞
    }
    this.draftMgr.invalidatePending();
    const dlg = Dialogs.getInstance().getSelected();
    if (dlg) {
      // O-04: 直清路径统一走 clearCloudDraft (刷新落盘标记, 防旧回执闪回已发送文本)
      this.draftMgr.clearCloudDraft(dlg.id);
    }
  }

  /** 输入行窄屏判定 (与 TGComposePanel:590 同阈值 600vp; ✕ 覆盖层右侧占位宽度需与输入行同步) */
  private inputNarrow(): boolean {
    return this.stackW > 0 && this.stackW < 600;
  }

  /** 超长消息『发送为文件』(实现 → ComposerAttach.sendAsFile: 全文写入 cacheDir 临时 .txt 以文档发送, 完成后清理) */
  private sendAsFile(): Promise<void> {
    return this.attach.sendAsFile(this.text);
  }

  /** 慢速模式发送拦截 (倒计时中禁止发送; true=已拦截) — 各发送路径统一检查, 文案同 doSend */
  private slowModeBlocked(): boolean {
    const st = this.options.slowModeBlockedState();
    if (!st.blocked) return false;
    this.getUIContext().getPromptAction().showToast({ message: st.waitText });
    return true;
  }

  /** X.5: 在光标处插入成对富文本标记 (光标停在标记中间, 直接输入内容即可) */
  private insertFormatPair(mark: string): void {
    let pos = -1;
    try {
      // E11 修复: getCaretOffset() 返回 CaretOffset {index,x,y} 对象 (API 11+),
      // Number(对象)=NaN 导致光标位置失效 (插入跑到文本开头); 取 .index
      pos = this.taController.getCaretOffset().index;
    } catch (e) {
      pos = -1;
    }
    const t = this.text;
    const safe = pos >= 0 && pos <= t.length ? pos : t.length;
    // 下划线是 HTML 标签对: 开 <u> 闭 </u> (原实现同标记成对插入 <u><u> → 下划线格式永不生效)
    // 链接标记 [text](url) 不对称特判 (03-4b 收口): TGFormatBar 上抛完整 [url](url), 闭侧为空
    // (mark+mark 双份插入即"链接标记双阻断"第一环 — 输入框内出现双份链接, 参见 TGFormatBar:26-27)
    const isLink: boolean = mark.includes('](') && mark.endsWith(')');
    const close: string = isLink ? '' : (mark === '<u>' ? '</u>' : mark);
    this.text = t.substring(0, safe) + mark + close + t.substring(safe);
    try {
      // 链接光标停在 '[' 之后 (即输入链接文本位置); 其余停在开标记后 (成对标记中间)
      this.taController.caretPosition(safe + (isLink ? 1 : mark.length));
    } catch (e) {
      // 光标定位失败不阻塞输入
    }
    // 程序化文本变更刷新草稿快照 (防切会话 flushDraft 存旧快照; 编辑态由 saveDraftDebounced 守卫拦下)
    this.draftMgr.saveDraftDebounced();
  }

  /** 打开相册选择图片 (实现 → ComposerAttach.pickPhoto: PhotoViewPicker 相册选择 → 确认框确认后发送) */
  private pickPhoto(): Promise<void> {
    return this.attach.pickPhoto();
  }

  /** R2-C05 修复 (★ 必失败): PhotoViewPicker/DocumentViewPicker/CameraPicker 返回的
   *  file://media|docs URI 不是文件系统路径 — TDLib inputFileLocal 注册必经
   *  check_full_local_location realpath 校验 (FileLoaderUtils.cpp:273), 原样透传必
   *  error 400 "Can't find real file path" → 照片/视频/文件发送必失败。
   *  Picker 授权为临时只读 (官方 select-user-file.md:81: 退出应用后台即失效), 故 pick 后
   *  立即 copyPickerUriToCache 拷贝进沙箱 cacheDir 得物理路径, 后续确认框/预上传/发送
   *  全链使用物理路径 (已转物理路径时函数幂等直返, 零二次转换)。
   *  转换失败 (URI 不可读/授权过期) 的文件跳过并提示 (参照 ChatEditPanel 头像失败 toast
   *  模式, 不静默), 不阻塞其余文件。 */
  private async convertPickerFiles(files: PendingSendFile[]): Promise<void> {
    const converted: PendingSendFile[] = [];
    for (const f of files) {
      const path: string = await copyPickerUriToCache(f.uri, 'attach_', f.kind);
      if (path.length === 0) continue; // 拷贝失败: 该文件发送必失败, 跳过 (末尾统一提示)
      // 物理路径可正常 stat → 补全真实大小 (picker URI 上 statSync 常失败显示"大小未知")
      let size: number = f.size;
      // @kit.CoreFileKit fileIo.statSync (官方语义): 同步取文件 Stat (size/mtime 等), 路径无效/
      // 无权限抛异常 → catch 保留原值; 同步 API 阻塞主线程, 此处单文件取 size, 无性能问题
      try {
        const st = fs.statSync(path);
        if (st.size > 0) size = st.size;
      } catch (e) {
        // stat 失败保留原值 (仅影响确认框大小显示)
      }
      converted.push({ uri: path, name: f.name, size: size, kind: f.kind });
    }
    if (converted.length === 0) {
      this.getUIContext().getPromptAction().showToast({ message: rs('composer_file_read_failed', '文件读取失败') });
      return;
    }
    if (converted.length < files.length) {
      this.getUIContext().getPromptAction().showToast({ message: rs('composer_files_partial_skipped', '部分文件读取失败，已跳过') });
    }
    this.pendingFiles = converted;
    this.showSendFilesBox = true;
  }

  /** 05-1: 附件确认框发送选项与发送菜单选项合并 (TGSendMenu 联动契约)。
   *  确认框未回传选项 (options 为空) 时全取默认 → 行为与旧链路一致; 无声/链接预览
   *  以发送菜单开关 (silentSend/disableLinkPreview) 为准 — tdesktop 同款: SendMenu
   *  选项对确认框发送全局生效, 确认框内不重复展示这两项。 */
  private mergeBoxOptions(options: SendMenuOptions | undefined): SendMenuOptions {
    const d: SendMenuOptions = defaultSendMenuOptions();
    return {
      silent: this.silentSend || (options !== undefined ? options.silent : d.silent),
      disableLinkPreview: this.disableLinkPreview || (options !== undefined ? options.disableLinkPreview : d.disableLinkPreview),
      sendAsPhoto: options !== undefined ? options.sendAsPhoto : d.sendAsPhoto,
      compress: options !== undefined ? options.compress : d.compress,
      spoiler: options !== undefined ? options.spoiler : d.spoiler,
      caption: options !== undefined ? options.caption : d.caption,
      // R55 FIX-07 (T1-4): 提醒时间随选项合并透传 (确认框未回传时取默认 0=即时发送)
      remindAt: options !== undefined ? options.remindAt : 0,
    };
  }

  /** 05-1: 发送为照片/文件与压缩/高清在发送链的映射 (tdesktop SendFilesBox 语义)。
   *  sendAsPhoto=false (发送为文件) 或 compress=false (高清原图) 的照片 → 'file'
   *  (inputMessageDocument 原图直传); 其余类型 (video/audio/file) 不受影响。
   *  注意: History.sendMediaPath 照片分支恒走 preprocessPhoto 压缩 (>2560px → 1920px/q85),
   *  故"高清原图"只能落文档管线 (与 tdesktop "发送为文件" 行为一致) */
  private effectiveKind(kind: string, o: SendMenuOptions): string {
    if (kind === 'photo' && (!o.sendAsPhoto || !o.compress)) return 'file';
    return kind;
  }

  /** 附件确认框『发送』→ 预上传后走现有发送链路 (R2-1 impl-04: 发送前先 preliminaryUploadFile
   *  预声明上传, 上传阶段可真正取消; 原直接 sendMediaPath 的链路中 TDLib 自动上传不可取消 —
   *  旧代码调用的 cancelUploadFile 在 td_api.tl 中不存在, 取消按钮形同虚设)。
   *  与拆框前 ComposerAttach.pickPhoto 直接发送的行为一致, 仅增加"先上传、后发送"两步。
   *  发送收尾 (清草稿等) 沿用 sendMediaPath/sendAlbumPath 既有乐观占位与回执逻辑, 本处不重复处理。
   *  照片链路说明: sendMediaPath/sendAlbumPath 内部 preprocessPhoto 对需压缩/EXIF 旋转的图
   *  会生成新路径 (send_<ts>.jpg) → 新 file_id → TDLib 需重传压缩产物 (进度条出现第二条,
   *  完成后发送); 无需处理的照片/视频/音频/文件同路径命中同一 file_id → 复用已上传 remote 不重传。
   *  05-1: options 为确认框回传的发送选项 (caption/sendAsPhoto/压缩/spoiler), 未回传时全默认;
   *  相册合并前提为"多文件全照片 + 发送为照片 + 压缩" — 任一关闭降级逐张 (原图/文档无相册语义) */
  private sendPendingFiles(files: PendingSendFile[], options?: SendMenuOptions): void {
    if (files.length === 0) return;
    const o: SendMenuOptions = this.mergeBoxOptions(options);
    const allPhoto: boolean = files.length > 1
      && files.every((f: PendingSendFile): boolean => f.kind === 'photo')
      && o.sendAsPhoto && o.compress;
    // fire-and-forget: 内部 async 全流程 (预上传 → 等待 → 发送), 异常自兜底
    this.preuploadThenSend(files, allPhoto, o);
  }

  /** 预上传 → 等待完成 → 发送 (R2-1 impl-04; 详见 sendPendingFiles 注释; 05-1 增 options 透传) */
  private async preuploadThenSend(files: PendingSendFile[], allPhoto: boolean, o: SendMenuOptions): Promise<void> {
    // 1) 逐文件预上传声明 (串行 await 保证 file_id 分配顺序与选择顺序一致; 声明失败 fid=0
    //    的文件跳过等待, 发送时由 TDLib 自动上传兜底)
    const jobs: PreuploadJob[] = [];
    for (const f of files) {
      // R2-C05 兜底: 幂等转换 (上游 onFilesPicked 已转物理路径时零开销直返), 防任何绕过
      // 转换的 file:// URI 直达发送链 — predeclareUpload 与 sendMediaPath/sendAlbumPath
      // 必须使用同一物理路径 (impl-04 预上传 file_id 复用前提); 转换失败 (授权过期等)
      // 该文件发送必失败 → 跳过并提示, 不阻塞其余文件
      const path: string = await copyPickerUriToCache(f.uri, 'attach_', f.kind);
      if (path.length === 0) {
        this.getUIContext().getPromptAction().showToast({ message: rs('composer_file_read_skipped', '文件读取失败，已跳过') });
        continue;
      }
      const fid: number = await this.predeclareUpload(path, f.kind);
      jobs.push({ f: { uri: path, name: f.name, size: f.size, kind: f.kind }, fid: fid });
    }
    // 2) 等待全部预上传完成 (取消/失败/超时均不阻塞 — 取消在下一步过滤, 其余 TDLib 兜底)
    const waits: Promise<boolean>[] = jobs
      .filter((j: PreuploadJob): boolean => j.fid > 0)
      .map((j: PreuploadJob): Promise<boolean> => this.waitUploadDone(j.fid, 60000));
    if (waits.length > 0) await Promise.all(waits);
    // 3) 过滤用户取消的文件; 全部被取消则不发送
    const remaining: PreuploadJob[] = jobs
      .filter((j: PreuploadJob): boolean => j.fid <= 0 || !this.uploadCancelled.has(j.fid));
    if (remaining.length === 0) return;
    // 4) 标记进入发送阶段 (与发送请求同一同步块, 防 await 间隙取消按钮误伤发送中上传 —
    //    cancelPreliminaryUploadFile 会中断该 file_id 的上传致消息发送失败);
    //    同时清理 uploadCancelled (所有 waitUploadDone 已 resolve, 不再被读取, 防 Set 残留)
    for (const j of jobs) {
      if (j.fid > 0) {
        this.uploadSent.add(j.fid);
        this.uploadCancelled.delete(j.fid);
      }
    }
    // 5) 发送 (串行 await 保持请求发出顺序与选择顺序一致, 消息列表顺序稳定; 与原
    //    sendPendingFiles 同步 for 循环的发出顺序等价)
    // 05-1 caption 透传: 媒体 caption 上限为 TDLib 默认 1024 字符
    // (getOption('message_caption_length_max'), 超长报 400) → 发送前截断防失败
    const cap: string = o.caption.length > 1024 ? o.caption.substring(0, 1024) : o.caption;
    try {
      if (allPhoto && remaining.length === files.length) {
        // 相册完整 (无人取消) → sendMessageAlbum 合并; 任一被取消 → 降级逐张单发
        const uris: string[] = remaining.map((j: PreuploadJob): string => j.f.uri);
        // 相册 caption 仅附首图 (tdesktop send_files_box.cpp:2495-2500:
        // PhotoVideo 组取 files.front() 挂 caption; Telegram 相册消息仅展示一条 caption)
        const captions: string[] = uris.map((_: string, i: number): string => i === 0 ? cap : '');
        await History.getInstance().sendAlbumPath(uris, captions);
      } else {
        // 逐张单发: sendAsPhoto/压缩选项映射实际 kind; caption 挂末条 —
        // tdesktop 逐条发送时仅最后一组文件带 box caption (send_files_box.cpp:2495-2497 files.back())
        // R41 A2 (G2): 循环发送前快照回复态并逐张显式透传 replyToMsgId — 原链路首条
        // sendMediaPath 内部按 composeState mode===1 取 targetId 后 cancelCompose 消费,
        // 后续条目回复态已清 → 混合媒体仅首张携带回复引用 (R40 FIX-15 G2); 显式透传
        // (replyToMsgId>0) 时 sendMediaPath 不内部消费, 循环结束统一取消一次。
        // quote 字段不随媒体透传: sendMediaPath 第 4 参仅 message_id (R38 FIX-16 同款)
        const replyToMsgId: number = this.composeState.mode === 1 ? this.composeState.targetId : 0;
        for (let i = 0; i < remaining.length; i++) {
          const j = remaining[i];
          await History.getInstance().sendMediaPath(
            j.f.uri, this.effectiveKind(j.f.kind, o), i === remaining.length - 1 ? cap : '', replyToMsgId);
        }
        // 发送即消费回复态 (与文本 sendTextEx 语义一致): 循环结束统一取消, 单张路径同参同行为
        if (replyToMsgId > 0) {
          History.getInstance().cancelCompose();
        }
      }
    } catch (e) {
      // 发送异常静默: sendMediaPath/sendAlbumPath 内部已兜底 (返回 false / 占位标记失败)
    }
  }

  // ==================== 语音录制 (点击开始 → 上滑锁定 → 点击发送; 长按弹语音/视频切换) ====================
  // 状态机: 空闲 →(点击/上滑接管) 录音中 →(上滑 ≥60vp) 锁定 [松开不结束] →(点击) 停止发送
  //         录音中松手(未锁定) → 取消 (时长 <1s 同样取消); 锁定后仅点击停止发送
  // (R10: 长按入口已改为语音/视频切换菜单, 见 TGRecordButton; 录制开始仅经 点击/上滑 两路径)

  /** 开始录音 (点击/按住触发, 幂等; 权限失败提示) */
  private async beginVoiceRecord(): Promise<void> {
    if (this.recordingVoice) return;
    const ok = await VoiceRecorder.getInstance().start();
    if (!ok) {
      // R33 FIX-R6: 被拒引导 — 永久拒绝弹「去设置开启」确认框, 普通拒绝保持 toast
      // (ohos.permission.MICROPHONE: user_grant 敏感权限, 运行时授权, 官方权限分级; 与 CAMERA 同族)
      PermissionManager.getInstance().showDeniedGuide('ohos.permission.MICROPHONE',
        rs('composer_mic_permission', '需要麦克风权限才能录音'));
      return;
    }
    this.recordingVoice = true;
    // F15 (R49): 快照录制起始会话 — 发送归属锚定 (切会话回调自动取消 + 发送前校验双保险,
    // 防 sendVoicePath 读当前选中(新)会话错发, R48 A08 §5-1 方案 A)
    this.recordChatId = Dialogs.getInstance().getSelectedId();
    this.voiceLocked = false;
    this.voiceDurationMs = 0;
    // R29-FIX-A1: 每次录音从逐条 TTL=0 (关闭) 开始 — 一次性语义, 防上次未发送路径残留
    this.recordTtlSeconds = 0;
    this.recordTtlMenuVisible = false;
    this.voiceStartTs = Date.now();
    this.startVoiceTimer();
    // 49-3: 录音开始 → 声明"正在录制语音消息" (取代文本 typing)
    this.reportRecordAction('voice');
  }

  /** 停止录音: send=true 发送并删除临时文件 (过短空路径不发送并提示); false 丢弃
   *  (分支决策纯逻辑 → ComposerVoice.voiceFinishAction) */
  private async finishVoiceRecord(send: boolean): Promise<void> {
    if (!this.recordingVoice) return;
    this.recordingVoice = false;
    this.voicePressActive = false;
    this.voiceTimer.stop();
    const res = await VoiceRecorder.getInstance().stop();
    // 49-3: 录制结束 → 取消录制动作 (send 路径随后上报上传动作, 取消/过短路径动作到此终止)
    this.cancelChatAction();
    // F15 (R49): 发送归属锚定 — 录制起始会话快照 recordChatId vs 当前选中会话 (方案 A,
    // R48 A08 §5-1): 不等则 toast「已切换会话，录音已取消」并丢弃 (落入 discard 分支清理
    // 文件); 录音中切会话回调已自动取消 (draftWatchCb/switchAccountCb), 此处兜底竞态/漏回调
    let act: string = voiceFinishAction(send, res.path.length > 0);
    if (act === 'send' && this.recordChatId !== Dialogs.getInstance().getSelectedId()) {
      this.getUIContext().getPromptAction().showToast({ message: rs('composer_voice_chat_switched', '已切换会话，录音已取消') });
      act = 'discard';
    }
    if (act === 'send') {
      // 慢速模式/写权限受限: 与 doSend 同拦截, 防录音路径绕过发送限制; 停止录音但丢弃文件, 状态复位
      if (this.slowModeBlocked() || this.writeRestricted) {
        if (this.writeRestricted) {
          this.getUIContext().getPromptAction().showToast({ message: rs('no_send_permission', '您暂无发送权限') });
        }
        this.voiceLocked = false;
        this.voiceDurationMs = 0;
        // @kit.CoreFileKit fileIo.unlinkSync (官方语义): 同步删除文件, 不存在/被占用/无权限
        // 抛异常 → catch; 录音临时文件发送/丢弃后统一清理, 防 filesDir 累积
        try {
          fs.unlinkSync(res.path);
        } catch (e) {
          // 文件可能已不存在
        }
        return;
      }
      // 发送完成/失败后删除临时录音文件 (防 filesDir 累积)
      // R2-1 impl-04: 发送前先 preliminaryUploadFile 预上传 (官方注释 td_api.tl:13795 即为
      // "正在录制的语音/视频笔记"场景设计), 上传期间进度行可取消; 取消后跳过发送并删除临时文件
      try {
        const fid: number = await this.predeclareUpload(res.path, 'voice');
        if (fid > 0) {
          // 49-3: 预上传开始 → 声明"正在上传语音消息" (chatActionUploadingVoiceNote, td_api.h:4051)
          const stopAction: () => void = this.reportUploadProgress(fid, 'chatActionUploadingVoiceNote');
          await this.waitUploadDone(fid, 60000);
          stopAction();
          if (this.uploadCancelled.has(fid)) {
            // 用户在上传阶段取消 → 不发送 (文件预上传已中止, 仅需清理临时文件)
            this.uploadCancelled.delete(fid);
            try {
              fs.unlinkSync(res.path);
            } catch (e) {
              // 文件可能已不存在
            }
            return;
          }
          this.uploadSent.add(fid);
          this.uploadCancelled.delete(fid);
        }
        // R29-FIX-A1: 逐条 TTL 接线 — 录音中经浮层菜单选档 (recordTtlSeconds, 仅私聊入口),
        // 发送时透传 selfDestructSecs; 数据层 History.sendVoicePath 内部再兜底私聊判定
        // F15 (R49): 预上传/上传 await 窗口内再切会话 → 跳过发送 (sendVoicePath 读当前选中
        // 会话会错发; 替代 R48 A08 §5-1 可选方案 sendVoicePath chatId 参数, 改动收敛单文件)
        if (this.recordChatId !== Dialogs.getInstance().getSelectedId()) {
          this.getUIContext().getPromptAction().showToast({ message: rs('composer_voice_chat_switched', '已切换会话，录音已取消') });
        } else {
          await History.getInstance().sendVoicePath(res.path, res.durationMs, this.recordTtlSeconds);
        }
      } catch (e) {
        // History.sendVoicePath 失败上抛 reject → 此处补提示, 防静默失败
        this.getUIContext().getPromptAction().showToast({ message: rs('composer_voice_send_failed', '语音发送失败') });
      }
      try {
        fs.unlinkSync(res.path);
      } catch (e) {
        // 文件可能已不存在
      }
    } else if (act === 'short') {
      this.getUIContext().getPromptAction().showToast({ message: rs('voice_too_short', '录音太短') });
    } else if (act === 'discard') {
      // 取消/丢弃路径: 清理临时文件
      try {
        fs.unlinkSync(res.path);
      } catch (e) {
        // 文件可能已不存在
      }
    }
    this.voiceLocked = false;
    this.voiceDurationMs = 0;
    // R29-FIX-A1: 录音收尾 (发送/过短/丢弃全路径) 统一重置逐条 TTL — 一次性语义, 不跨消息记忆
    this.recordTtlSeconds = 0;
    this.recordTtlMenuVisible = false;
    // F15 (R49): 收尾统一复位录制会话锚定 (发送/过短/丢弃全路径)
    this.recordChatId = 0;
  }

  /** F15 (R49): 切会话/切号自动取消进行中录音 — Composer 单例跨会话持久, 录音不随会话销毁,
   *  发送时 sendVoicePath 读当前选中会话会错发 (tdesktop 锚定录制起始会话, R48 A08 §5-1;
   *  本端方案 A: 取消并复位)。与 aboutToDisappear 取消段同语义; 无条件 cancel 同时作废
   *  in-flight start (VoiceRecorder 代际令牌), 防权限申请窗口内切会话后录音悬空 */
  private cancelActiveVoiceRecord(): void {
    this.recordingVoice = false;
    this.voicePressActive = false;
    this.voiceCancelPending = false;
    this.voiceTimer.stop();
    this.voiceLocked = false;
    this.voiceDurationMs = 0;
    this.recordChatId = 0;
    // 丢弃录音文件并释放麦克风 (代际令牌作废 in-flight start; 空闲时无操作)
    VoiceRecorder.getInstance().cancel().catch(() => {});
    // 结束"正在录制语音消息"聊天动作 (td_api.tl:13000 传空取消; 空闲时无操作)
    this.cancelChatAction();
  }

  /** R50 A6 (R49-L5 观察项 c): 切会话/切号自动取消进行中录像 — 与语音同款 (F15
   *  cancelActiveVoiceRecord): Composer 单例跨会话持久, 录像不随会话销毁, 发送时
   *  sendVideoNotePath 读当前选中会话会错发 (tdesktop 锚定录制起始会话)。取消并复位
   *  (先停相机再卸载取景 surface, 与 aboutToDisappear 视频取消段同语义); 录制中切会话
   *  → recordingVideo 已置 true, 守卫放行; 空闲时无操作。videoCancelPending 置 true
   *  供 in-flight beginVideoRecord (surface 等待/相机启动期间) 在其检查点自行中止 */
  private cancelActiveVideoRecord(): void {
    if (!this.recordingVideo) return;
    this.recordingVideo = false;
    RoundVideoRecorder.getInstance().cancel().catch(() => {});
    this.videoTimer.stop();
    this.videoPressActive = false;
    this.videoCancelPending = true;
    this.videoLocked = false;
    this.videoDurationMs = 0;
    this.videoSurfaceId = '';
    this.videoAutoStopped = false;
    this.recordChatId = 0;
    // 结束"正在录制视频消息"聊天动作 (td_api.tl:13000 传空取消; 空闲时无操作)
    this.cancelChatAction();
  }

  /** R29-FIX-A1: 逐条 TTL 可用性判定 — 仅私聊显示入口 (messageSelfDestructTypeTimer 仅私聊,
   *  td_api.tl:5785/6040; 数据层 sendVoicePath/sendVideoNotePath 内部另有私聊兜底, 双保险) */
  private isRecordTtlChat(): boolean {
    const dlg = Dialogs.getInstance().getSelected();
    return dlg ? dlg.chatType === ChatType.Private : false;
  }

  /** FIX-W5: 密聊判定 (chatTypeSecret → ChatType.Secret, Chat.ets:46-55)。
   *  聊天级自动删除按钮不适用于密聊: 密聊 chat.message_auto_delete_time 语义为消息级自毁
   *  (秒档, 阅读后起算, td_api.tl:3585), 非「新消息自动删除 (发送日)」; 本工程未提供密聊
   *  秒档聊天级 TTL UI (TTL_OPTIONS 仅天档), 天档选单会破坏密聊自毁档位回显
   *  (他端设 30s 无勾选项) 且 toast 文案「新消息将自动删除」语义不符 → 密聊隐藏,
   *  与 InfoPanel 自动删除入口同款门控 (InfoPanel.ets:2790) */
  private isSecretChat(): boolean {
    const dlg = Dialogs.getInstance().getSelected();
    return dlg ? dlg.chatType === ChatType.Secret : false;
  }

  /** 点击 🎤/🎥 (兼容旧路径): 空闲→按 recordMode 开始语音/视频录制; 录制中(含锁定)→停止并发送 */
  private async toggleRecord(): Promise<void> {
    if (this.recordingVideo) {
      this.finishVideoRecord(true);
      return;
    }
    if (this.recordingVoice) {
      this.finishVoiceRecord(true);
      return;
    }
    if (this.recordMode === 'video') {
      this.beginVideoRecord();
    } else {
      this.beginVoiceRecord();
    }
  }

  /** 录制类型切换 (TGRecordButton 长按菜单上抛; 互斥: 录制中忽略; P3: 持久化默认类型) */
  private onRecordModeChange(mode: TGRecordMode): void {
    if (this.recordingVoice || this.recordingVideo) return;
    if (mode === this.recordMode) return;
    this.recordMode = mode;
    // 模式切换: 作废旧取景 surface 引用 (下次录制等待新 surface 就绪)
    this.videoSurfaceId = '';
  }

  /** 按住接管录音 (长按识别或上滑开始时调用; 幂等, 权限失败不接管) */
  private async onVoicePressStart(): Promise<void> {
    if (this.voicePressActive) return;
    this.voicePressActive = true;
    this.voiceCancelPending = false;
    if (this.recordingVoice) return;
    const ok = await VoiceRecorder.getInstance().start();
    if (!ok) {
      this.voicePressActive = false;
      this.getUIContext().getPromptAction().showToast({ message: rs('composer_mic_permission', '需要麦克风权限才能录音') });
      return;
    }
    if (this.voiceCancelPending) {
      // 启动异步期间已松手 → 启动后立即丢弃 (防录音悬空)
      this.voiceCancelPending = false;
      this.recordingVoice = true;
      // R29-FIX-A1: 同上, 长按接管路径同样从 TTL=0 开始
      this.recordTtlSeconds = 0;
      this.recordTtlMenuVisible = false;
      this.finishVoiceRecord(false);
      this.getUIContext().getPromptAction().showToast({ message: rs('voice_too_short', '录音太短') });
      return;
    }
    this.recordingVoice = true;
    // F15 (R49): 长按接管路径同样快照录制起始会话 (发送归属锚定, 同 beginVoiceRecord)
    this.recordChatId = Dialogs.getInstance().getSelectedId();
    this.voiceLocked = false;
    this.voiceDurationMs = 0;
    // R29-FIX-A1: 每次录音从逐条 TTL=0 (关闭) 开始 — 一次性语义, 防上次未发送路径残留
    this.recordTtlSeconds = 0;
    this.recordTtlMenuVisible = false;
    this.voiceStartTs = Date.now();
    this.startVoiceTimer();
    // 49-3: 录音开始 → 声明"正在录制语音消息" (取代文本 typing)
    this.reportRecordAction('voice');
  }

  /** 上滑超过阈值 → 锁定 (录音继续, 松开不结束; 一旦锁定不回退; 判定 → ComposerVoice.isVoiceLockPan)。
   *  GestureEvent.offsetY (官方语义): 手势累计纵向偏移 (vp, 相对手势起点, 非增量) */
  private onVoicePan(event: GestureEvent): void {
    if (!this.voicePressActive || !this.recordingVoice || this.voiceLocked) return;
    if (isVoiceLockPan(event.offsetY)) {
      this.voiceLocked = true;
    }
  }

  /** 松手: 未锁定 → 取消 (时长 <1s 同样取消); 锁定 → 录音继续 */
  private onVoicePressEnd(): void {
    if (!this.voicePressActive) return;
    this.voicePressActive = false;
    if (!this.recordingVoice) {
      // 录音尚未启动完成 (权限申请等异步) → 标记启动后立即取消
      this.voiceCancelPending = true;
      return;
    }
    if (this.voiceLocked) return;
    const tooShort: boolean = isVoiceTooShort(this.voiceDurationMs);
    this.finishVoiceRecord(false);
    this.getUIContext().getPromptAction().showToast({ message: tooShort ? rs('voice_too_short', '录音太短') : rs('composer_voice_cancelled', '已取消录音') });
  }

  /** 录音时长计时 (500ms 刷新, 秒级显示; 定时器骨架 → ComposerVoice.VoiceTimer) */
  private startVoiceTimer(): void {
    this.voiceTimer.start(500, () => {
      if (this.recordingVoice) {
        this.voiceDurationMs = Date.now() - this.voiceStartTs;
      }
    });
  }

  // ==================== 视频消息录制 (05-2/09-1, 与语音互斥状态机) ====================
  // 状态机与语音同构: 空闲 →(点击/上滑接管) 录制中 →(上滑 ≥60vp) 锁定 [松开不结束]
  // →(点击) 停止发送; 松手(未锁定) → 取消。差异: 取景 XComponent 随 recordingVideo
  // 挂载 (TGRecordButton 内), surface 就绪后才启动 CameraKit/AVRecorder。

  /** 等待取景 surface 就绪 (预览 XComponent 已随 recordingVideo 挂载; 轮询 videoSurfaceId) */
  private waitVideoSurface(timeoutMs: number): Promise<boolean> {
    return new Promise<boolean>((resolve: (v: boolean) => void) => {
      const started: number = Date.now();
      const poll = (): void => {
        if (this.videoSurfaceId.length > 0) {
          resolve(true);
          return;
        }
        if (Date.now() - started > timeoutMs) {
          resolve(false);
          return;
        }
        setTimeout(poll, 50) as number;
      };
      poll();
    });
  }

  /** 开始视频录制 (点击/上滑接管触发, 幂等; surface 未就绪/权限失败提示并复位) */
  private async beginVideoRecord(): Promise<void> {
    if (this.recordingVideo) return;
    this.videoCancelPending = false;   // 复位上次录制遗留的取消标记 (防误中止本次启动)
    this.videoAutoStopped = false;     // 复位 60s 自动停止标记 (R49 F16; 防上次自动停止残留误挡本次松手)
    // 先挂载取景预览 (recordingVideo 驱动 XComponent 渲染), 再等 surface 就绪
    this.recordingVideo = true;
    // R50 A6 (R49-L5 观察项 c): 录像开始快照录制起始会话 — 与语音同款锚定 (F15 recordChatId;
    // 防 sendVideoNotePath 读当前选中(新)会话错发; 上滑接管入口 onVideoPressStart 复用本方法)
    this.recordChatId = Dialogs.getInstance().getSelectedId();
    this.videoLocked = false;
    this.videoDurationMs = 0;
    // R29-FIX-A1: 每次录像从逐条 TTL=0 (关闭) 开始 — 一次性语义, 同语音路径
    this.recordTtlSeconds = 0;
    this.recordTtlMenuVisible = false;
    this.videoStartTs = Date.now();
    this.startVideoTimer();
    const surfaceOk: boolean = await this.waitVideoSurface(2500);
    if (!surfaceOk) {
      this.abortVideoRecord(rs('composer_camera_not_ready', '摄像头未就绪'));
      return;
    }
    if (this.videoCancelPending) {
      // 等待 surface 期间已松手 → 不启动相机 (防相机绑定已销毁的 surface), 直接复位
      this.videoCancelPending = false;
      this.abortVideoRecord(rs('composer_video_cancelled', '已取消录像'));
      return;
    }
    const ok: boolean = await RoundVideoRecorder.getInstance().start(this.videoSurfaceId);
    if (!ok) {
      // R49 F02: 被拒引导已上移 RoundVideoRecorder.start 内部 (相机+麦克风双权限按实际被拒者
      // 统一展示, 含 MICROPHONE; 此处仅复位, 不再重复弹 CAMERA 引导)
      this.abortVideoRecord(null);
      return;
    }
    // 49-3: 相机已启动 → 声明"正在录制视频消息" (chatActionRecordingVideoNote, td_api.h:4158)
    this.reportRecordAction('video');
    if (this.videoCancelPending) {
      // 相机启动期间已松手 → 启动后立即停止丢弃 (防录像悬空, 同语音 voiceCancelPending 语义)
      this.videoCancelPending = false;
      await RoundVideoRecorder.getInstance().cancel();
      this.abortVideoRecord(rs('video_too_short', '录像太短'));
    }
  }

  /** 视频录制启动失败/松手取消 → 复位全部视频态 (先卸载取景, 相机未启动或已释放)。
   *  message 传 null 表示不弹 toast (引导类提示已由调用方自行展示) */
  private abortVideoRecord(message: string | null): void {
    this.recordingVideo = false;
    this.videoPressActive = false;
    this.videoTimer.stop();
    this.videoLocked = false;
    this.videoDurationMs = 0;
    this.videoSurfaceId = '';
    // R50 A6 (R49-L5 观察项 c): 启动失败/中止路径复位会话锚定 (防陈旧锚定残留)
    this.recordChatId = 0;
    // 49-3: 录制中止 → 取消已声明的录制动作 (chatActionActive 守卫: 未声明则不发送)
    this.cancelChatAction();
    if (message !== null) {
      this.getUIContext().getPromptAction().showToast({ message: message });
    }
  }

  /** 停止视频录制: send=true 发送并删除临时文件 (过短空路径不发送并提示); false 丢弃。
   *  先停相机 (RoundVideoRecorder.stop 内部释放相机), 再卸载取景 surface — 顺序防
   *  surface 先行销毁导致相机 stop 失败。
   *  停止先置 videoCancelPending: 作废 in-flight beginVideoRecord (surface 等待/相机
   *  启动期间二次点击停止 → 启动流程完成后立即取消, 防相机绑到已销毁的 surface)。 */
  private async finishVideoRecord(send: boolean): Promise<void> {
    if (!this.recordingVideo) return;
    this.videoCancelPending = true;
    const res = await RoundVideoRecorder.getInstance().stop();
    this.recordingVideo = false;
    this.videoPressActive = false;
    this.videoTimer.stop();
    // 49-3: 录制结束 → 取消录制动作 (send 路径随后上报上传动作, 取消/过短路径动作到此终止)
    this.cancelChatAction();
    let act: string = voiceFinishAction(send, res.path.length > 0);
    // R50 A6 (R49-L5 观察项 c): 发送归属锚定 — 与语音同款 recordChatId 校验 (F15):
    // 录像起始会话 vs 当前选中会话不等 → toast「已切换会话，录像已取消」并丢弃 (落入 discard
    // 分支清理文件); 录像中切会话已由 cancelActiveVideoRecord 自动取消, 此处兜底竞态/漏回调
    if (act === 'send' && this.recordChatId !== Dialogs.getInstance().getSelectedId()) {
      this.getUIContext().getPromptAction().showToast({ message: rs('composer_video_chat_switched', '已切换会话，录像已取消') });
      act = 'discard';
    }
    if (act === 'send') {
      // 慢速模式/写权限受限: 与 doSend/语音同拦截, 防录像路径绕过发送限制; 停止录制但丢弃文件, 状态复位
      if (this.slowModeBlocked() || this.writeRestricted) {
        if (this.writeRestricted) {
          this.getUIContext().getPromptAction().showToast({ message: rs('no_send_permission', '您暂无发送权限') });
        }
        this.videoLocked = false;
        this.videoDurationMs = 0;
        try {
          fs.unlinkSync(res.path);
        } catch (e) {
          // 文件可能已不存在
        }
        return;
      }
      // 发送: 与语音同链路 — preliminaryUploadFile 预上传 (官方注释 td_api.tl:13795 即
      // "正在录制的语音/视频笔记"场景设计) → 上传完成 → inputMessageVideoNote 发送
      // R49 F17: okVN 在 try 外声明 — 发送结果供失败保留文件判定 (true=成功/挂起,
      // false=失败; catch 早退时保持 true 走原清理语义)
      let okVN: boolean = true;
      try {
        const fid: number = await this.predeclareUpload(res.path, 'video');
        if (fid > 0) {
          // 49-3: 预上传开始 → 声明"正在上传视频消息" (chatActionUploadingVideoNote, td_api.h:4172)
          const stopAction: () => void = this.reportUploadProgress(fid, 'chatActionUploadingVideoNote');
          await this.waitUploadDone(fid, 60000);
          stopAction();
          if (this.uploadCancelled.has(fid)) {
            // 用户在上传阶段取消 → 不发送 (文件预上传已中止, 仅需清理临时文件)
            this.uploadCancelled.delete(fid);
            try {
              fs.unlinkSync(res.path);
            } catch (e) {
              // 文件可能已不存在
            }
            return;
          }
          this.uploadSent.add(fid);
          this.uploadCancelled.delete(fid);
        }
        // R29-FIX-A1: 逐条 TTL 接线 — 同语音路径 (sendVoicePath 处注释); 数据层
        // History.sendVideoNotePath 内部再兜底私聊判定
        // R49 F17 (R48 A09 P2-2): sendVideoNotePath 失败语义改返回 boolean — 原上抛
        // reject 由下方 catch 提示后消息凭空消失; 现失败时占位已标 Failed (红圈可重发),
        // 此处补 toast (与 sendMediaPath 失败静默 + 调用方提示同范式)
        // R50 A6 (R49-L5 观察项 c): 预上传/上传 await 窗口内再切会话 → 跳过发送
        // (sendVideoNotePath 读当前选中会话会错发; 同语音 F15 双保险 — okVN 保持 true
        // 走下方成功清理路径)
        if (this.recordChatId !== Dialogs.getInstance().getSelectedId()) {
          this.getUIContext().getPromptAction().showToast({ message: rs('composer_video_chat_switched', '已切换会话，录像已取消') });
        } else {
          okVN = await History.getInstance().sendVideoNotePath(res.path, res.durationMs, res.lengthPx, this.recordTtlSeconds);
          if (!okVN) {
            this.getUIContext().getPromptAction().showToast({ message: rs('composer_video_send_failed', '视频消息发送失败') });
          }
        }
      } catch (e) {
        // 预上传/上传阶段异常 (predeclareUpload/waitUploadDone 内部已兜底, 此分支理论
        // 不可达): 补提示, 防静默失败 (发送失败已由 !okVN 分支提示, 两分支互斥)
        this.getUIContext().getPromptAction().showToast({ message: rs('composer_video_send_failed', '视频消息发送失败') });
      }
      // R49 F17: 发送失败 (okVN=false) 保留录制文件 — 失败占位 (红圈) 重发依赖源路径
      // 文件 (resendMessage videonote 分支按 mediaUrl 重传); 成功/挂起仍清理防 filesDir
      // 累积, 失败残留由 RoundVideoRecorder.cleanupOldFiles (>24h) 兜底回收
      if (okVN) {
        try {
          fs.unlinkSync(res.path);
        } catch (e) {
          // 文件可能已不存在
        }
      }
    } else if (act === 'short') {
      this.getUIContext().getPromptAction().showToast({ message: rs('video_too_short', '录像太短') });
    } else if (act === 'discard') {
      // 取消/丢弃路径: 清理临时文件
      try {
        fs.unlinkSync(res.path);
      } catch (e) {
        // 文件可能已不存在
      }
    }
    this.videoLocked = false;
    this.videoDurationMs = 0;
    this.videoSurfaceId = '';
    // R29-FIX-A1: 录像收尾 (发送/过短/丢弃全路径) 统一重置逐条 TTL — 一次性语义, 同语音路径
    this.recordTtlSeconds = 0;
    this.recordTtlMenuVisible = false;
    // R50 A6 (R49-L5 观察项 c): 收尾统一复位录制会话锚定 (发送/过短/丢弃全路径, 同语音 F15)
    this.recordChatId = 0;
  }

  /** 上滑接管视频录制 (幂等; 失败路径经 beginVideoRecord 复位) */
  private async onVideoPressStart(): Promise<void> {
    if (this.videoPressActive) return;
    this.videoPressActive = true;
    this.videoCancelPending = false;
    if (this.recordingVideo) return;
    await this.beginVideoRecord();
  }

  /** 上滑超过阈值 → 锁定 (录制继续, 松开不结束; 判定 → ComposerVoice.isVoiceLockPan) */
  private onVideoPan(event: GestureEvent): void {
    if (!this.videoPressActive || !this.recordingVideo || this.videoLocked) return;
    if (isVoiceLockPan(event.offsetY)) {
      this.videoLocked = true;
    }
  }

  /** 松手: 未锁定 → 取消 (时长 <1s 同样取消); 锁定 → 录制继续 */
  private onVideoPressEnd(): void {
    if (!this.videoPressActive) return;
    this.videoPressActive = false;
    if (!this.recordingVideo) {
      // 录制尚未启动完成 (surface 等待/权限申请等异步) → 标记启动后立即取消
      this.videoCancelPending = true;
      return;
    }
    if (this.videoLocked) return;
    if (this.videoAutoStopped) return;   // R49 F16: 60s 自动停止已接管发送 — 松手不再取消/提示 (防与自动停止竞态)
    const tooShort: boolean = isVoiceTooShort(this.videoDurationMs);
    this.finishVideoRecord(false);
    this.getUIContext().getPromptAction().showToast({ message: tooShort ? rs('video_too_short', '录像太短') : rs('composer_video_cancelled', '已取消录像') });
  }

  /** 视频录制时长计时 (500ms 刷新, 秒级显示; 与 voiceTimer 互斥, 同时仅一个运行)。
   *  R49 F16: 到 60s 上限自动停止并发送 (tdesktop kMaxDuration=60s 语义); videoAutoStopped
   *  先置位再触发 — 计时器仍在运行, 防 500ms 粒度重复进入 (finishVideoRecord 内部会 stop 计时器) */
  private startVideoTimer(): void {
    this.videoTimer.start(500, () => {
      if (this.recordingVideo) {
        this.videoDurationMs = Date.now() - this.videoStartTs;
        if (this.videoDurationMs >= VIDEO_MAX_DURATION_MS && !this.videoAutoStopped) {
          this.videoAutoStopped = true;
          this.getUIContext().getPromptAction().showToast({ message: rs('composer_video_max_duration', '已达 60 秒上限，已自动发送') });
          this.finishVideoRecord(true);
        }
      }
    });
  }

  /** 从剪贴板粘贴发送 (实现 → ComposerAttach.pasteImageFromClipboard: 图片 PixelMap/文件 URI/纯文本插入 三态检查)。
   *  剪贴板官方语义: 读取须应用在前台, 系统自动弹授权 (READ_PASTEBOARD 属受限权限不可声明,
   *  report-R32-verify-v5 §6 先例); 授权具时效性 — 退后台/复制新内容后读取可能失败 → onPasteError 提示 */
  private pasteImageFromClipboard(): Promise<void> {
    return this.attach.pasteImageFromClipboard();
  }

  /** 打开文件选择器 (实现 → ComposerAttach.pickFile: DocumentViewPicker 文件模式) */
  private pickFile(): Promise<void> {
    return this.attach.pickFile();
  }

  /** 拍照/录像发送 (实现 → ComposerAttach.pickCamera: CameraPicker 拍摄即发) */
  private pickCamera(): Promise<void> {
    return this.attach.pickCamera();
  }

  /** 分享联系人 (实现 → ComposerAttach.pickContact: 已存联系人 → sendContact) */
  private pickContact(): Promise<void> {
    return this.attach.pickContact();
  }

  /** 从输入的经纬度发送位置 (实现 → ComposerAttach.sendLocationInput) */
  private sendLocationInput(): Promise<void> {
    return this.attach.sendLocationInput(this.locLat, this.locLng);
  }

  /** 点击 emoji 插入输入框光标处 (PC 行为, 可连选多个; 不再点击即发) */
  private insertEmoji(e: string): void {
    let pos: number = -1;
    try {
      // E11 修复: getCaretOffset() 返回 CaretOffset {index,x,y} 对象, Number(对象)=NaN
      // → 光标位置失效 emoji 插到文本开头; 取 .index
      pos = this.taController.getCaretOffset().index;
    } catch (err) {
      pos = -1;
    }
    if (pos < 0 || pos > this.text.length) {
      pos = this.text.length;
    }
    this.text = this.text.substring(0, pos) + e + this.text.substring(pos);
    try {
      this.taController.caretPosition(pos + e.length);
    } catch (err) {
      // 光标恢复失败不影响文本
    }
    this.draftMgr.saveDraftDebounced();
    this.sendTypingDebounced();
    // R9-17-1: 程序化插入 (粘贴/emoji) 不触发 onTextChange → 手动触发链接预览检测
    // (emoji 插入光标处可能切断既有 URL, 粘贴可能引入新 URL)
    this.detectLinkPreview(this.text);
  }

  /** 剪贴板纯文本插入输入框光标处 (复用 insertEmoji 光标插入思路, PC 行为) */
  private insertClipboardText(text: string): void {
    let pos: number = -1;
    try {
      // E11 修复: getCaretOffset() 返回 CaretOffset {index,x,y} 对象, Number(对象)=NaN
      // → 光标位置失效文本插到文本开头; 取 .index
      pos = this.taController.getCaretOffset().index;
    } catch (err) {
      pos = -1;
    }
    if (pos < 0 || pos > this.text.length) {
      pos = this.text.length;
    }
    this.text = this.text.substring(0, pos) + text + this.text.substring(pos);
    try {
      this.taController.caretPosition(pos + text.length);
    } catch (err) {
      // 光标恢复失败不影响文本
    }
    this.draftMgr.saveDraftDebounced();
    this.sendTypingDebounced();
    // R9-17-1: 粘贴文本程序化变更不触发 onTextChange → 手动触发链接预览检测
    this.detectLinkPreview(this.text);
  }

  build() {
    Stack() {
      Column() {
      // 贴纸/表情/GIF 面板浮层 (组件化 → TGMediaPanels; 发送/插入逻辑仍在本回调)
      // 注: 挂载锚 (0 高透明) 渲染位置在 TGComposePanel 之后 (见下), 锚点贴输入行顶部;
      // 可见面板由系统 Sheet 弹层渲染, 与挂载点尺寸/位置无关 (承载细则见 TGMediaPanels 头注释)

      // 输入框上方提示条组 (组件化 → TGComposeTopBars: 回复/权限/格式/超长)
      TGComposeTopBars({
        showReply: this.composeState.mode > 0,
        replyLabel: composeLabel(this.composeState, (key: string, fallback: string): string => rs(key, fallback)),
        replySender: this.composeState.targetName,
        // R22 12-2b: 编辑态引用片段透传 (quotePreviewText — quoteText 优先于 targetText)
        replyText: this.quotePreviewText(),
        onJump: () => {
          if (this.composeState.targetId > 0) {
            History.getInstance().jumpToMessage(this.composeState.targetId);
          }
        },
        onCancelReply: () => {
          // 与 Esc 取消路径对齐 (见 KEY_ESC 分支): 编辑失败后点 X 取消不再误清空输入框 (回归复核 P2)
          this.editSavePending = false;
          History.getInstance().cancelCompose();
        },
        showPermission: this.writeRestricted,
        permissionText: this.writeRestrictText,
        showFormat: this.showFormatBar,
        onInsertFormat: (mark: string): void => { this.insertFormatPair(mark); },
        showOverLength: this.overLength,
        onSendAsFile: () => { this.sendAsFile(); }
      })

      // 上传进度列表 (B7: 发送中文件的上传进度; 输入行上方, 多文件并发列表展示;
      // 每项: 文件名+取消/重试 / 进度条 / 百分比+剩余时间+速度) → ComposerUploadProgressList
      if (this.uploads.length > 0) {
        ComposerUploadProgressList({
          uploads: this.uploads,
          onRetry: (fileId: number): void => { this.retryUpload(fileId); },
          onCancel: (fileId: number): void => { this.cancelUpload(fileId); }
        })
      }

      // R30-17-5 二期: 链接预览候选弹层 (预览卡序号前缀 badge 打开; 渲染在预览卡上方流式展开,
      // 与上传进度列表同族; 列表行=候选 URL + 已加载缩略图 + 当前项高亮, 点击切换 — 与预览卡
      // 链接行行内循环切换并存, 双入口同走 loadLinkPreview, 切换状态同步)
      // R34-17-5 三期: 渲染防御 — 候选收敛 ≤1 时入口隐藏 (badge 入口已随 switchCount 隐藏,
      // 此处兜底防任何路径残留; 失败候选行经 failed 集标记"无预览")
      if (this.linkPickerVisible && this.extractPreviewUrls(this.text).length > 1) {
        TGLinkPreviewPicker({
          urls: this.extractPreviewUrls(this.text),
          currentUrl: this.linkPreviewUrl,
          previews: this.previewCache,
          failed: this.previewFailed,
          onPick: (url: string): void => { this.pickPreviewUrl(url); },
          onClose: (): void => { this.closeLinkPicker(); },
        })
      }

      // 链接实时预览卡 (R9-17-1): 输入防抖 getLinkPreview 结果; 复用消息预览 TGWebPagePreview,
      // removable 模式 (顶部链接行 + ✕ 移除, 无 Open/点击跳转); loading 显示"正在加载";
      // R29-17-5: 多链接时链接行可点击切换 (switchable: 候选集 >1 且非编辑模式 —
      // 编辑模式预览为原消息预览, 不做切换); R30-17-5 二期: 序号前缀 badge 打开候选弹层
      if ((this.linkPreviewLoading && this.linkPreviewUrl.length > 0) || this.linkPreviewData !== undefined) {
        TGWebPagePreview({
          webPage: this.linkPreviewLoading
            ? this.loadingWebPage(this.linkPreviewUrl)
            : (this.linkPreviewData as TGWebPage),
          thumbPath: this.linkPreviewData !== undefined ? (this.linkPreviewData as TGWebPage).thumbPath : '',
          selectMode: false,
          removable: true,
          onRemove: (): void => { this.removeLinkPreview(); },
          loading: this.linkPreviewLoading,
          switchable: this.composeState.mode !== 2 && this.extractPreviewUrls(this.text).length > 1,
          switchIndex: this.previewIndexIn(this.text),
          switchCount: this.extractPreviewUrls(this.text).length,
          onSwitchUrl: (): void => { this.switchPreviewUrl(); },
          onOpenPicker: (): void => { this.openLinkPicker(); },
        })
      }

      // R10 23-1 (键盘-交互): forceReply 键盘激活时输入区占位文案 (tdesktop BotKeyboardView 语义)。
      // 数据源 = History.getForceReplyPlaceholder() ← updateChatReplyMarkup 解析 (数据层代理承接,
      // 契约见 report-R10-keyboard-interaction §4); 空串 = 无 forceReply, 走默认占位。
      // 取值提为方法 (build 内局部 const 触发 Only UI component syntax)

      // 输入行 (组件化 → TGComposePanel: Bot命令/附件/录音/面板切换/SendAs/输入框/开关/计数/慢速/发送)
      TGComposePanel({
        botShow: this.botCommands.length > 0 || isBotChat(),
        botVisible: this.botCommandsVisible,
        botCommands: this.botCommands,
        onBotToggle: () => { this.toggleBotCommands(); },
        onBotPick: (cmd: BotCommandItem) => { this.pickBotCommand(cmd); },
        attachMenuOpen: this.showAttachMenu,
        showLocation: this.showLocationInput,
        locLat: this.locLat,
        locLng: this.locLng,
        onToggleMenu: () => {
          this.showAttachMenu = !this.showAttachMenu;
          // 与 onEmoji/onSticker/onGif 一致: 打开附件菜单时关闭全部三个媒体面板
          this.showEmoji = false;
          this.showStickers = false;
          this.showGifs = false;
        },
        onPick: (type: string): void => {
          this.showAttachMenu = false;
          if (type === 'album') {
            this.pickPhoto();
          } else if (type === 'file') {
            this.pickFile();
          } else if (type === 'camera') {
            this.pickCamera();
          } else if (type === 'poll') {
            this.onPollOpen();
          } else if (type === 'contact') {
            this.pickContact();
          } else if (type === 'location') {
            // R21-35a/35b: 手输坐标行 (showLocationInput/locLat/locLng/TGAttachButton 旧链) →
            // 新位置发送面板 SendLocationPanel (GPS 定位 + 地图缩略图 + 场所/直播位置模式)
            this.onLocationPanelOpen();
          } else if (type === 'format') {
            // 格式排版: 展开/收起富文本格式条
            this.showFormatBar = !this.showFormatBar;
          }
        },
        onPaste: () => { this.pasteImageFromClipboard(); },
        onPasteError: () => { this.getUIContext().getPromptAction().showToast({ message: rs('proxy_clipboard_denied', '未获得剪贴板访问授权') }); },
        onLatChange: (v: string) => { this.locLat = v; },
        onLngChange: (v: string) => { this.locLng = v; },
        onSendLocation: () => { this.sendLocationInput(); },
        recording: this.recordingVoice || this.recordingVideo,
        timeLabel: voiceTimeLabel(this.recordingVideo ? this.videoDurationMs : this.voiceDurationMs),
        locked: this.recordingVideo ? this.videoLocked : this.voiceLocked,
        recordMode: this.recordMode,
        onModeChange: (mode: TGRecordMode): void => { this.onRecordModeChange(mode); },
        onPreviewSurfaceReady: (surfaceId: string): void => { this.videoSurfaceId = surfaceId; },
        onToggleRecord: () => { this.toggleRecord(); },
        onPressStart: () => { this.recordMode === 'video' ? this.onVideoPressStart() : this.onVoicePressStart(); },
        onPressEnd: () => { this.recordMode === 'video' ? this.onVideoPressEnd() : this.onVoicePressEnd(); },
        onPanStart: () => { this.recordMode === 'video' ? this.onVideoPressStart() : this.onVoicePressStart(); },
        onPanUpdate: (event: GestureEvent) => { this.recordMode === 'video' ? this.onVideoPan(event) : this.onVoicePan(event); },
        onPanEnd: () => { this.recordMode === 'video' ? this.onVideoPressEnd() : this.onVoicePressEnd(); },
        showEmoji: this.showEmoji,
        showStickers: this.showStickers,
        showGifs: this.showGifs,
        onEmoji: () => {
          this.showEmoji = !this.showEmoji;
          this.showStickers = false;
          this.showGifs = false;
          this.showAttachMenu = false;
          // 浮层面板展开动画 FPS 量化 (过渡 220ms, 采样 800ms 窗口)
          if (this.showEmoji) {
            PerfMonitor.getInstance().begin('emoji-panel-open');
            setTimeout(() => { PerfMonitor.getInstance().end(); }, 800) as number;
          }
        },
        onSticker: () => {
          this.showStickers = !this.showStickers;
          this.showEmoji = false;
          this.showGifs = false;
          this.showAttachMenu = false;
          if (this.showStickers) {
            PerfMonitor.getInstance().begin('sticker-panel-open');
            setTimeout(() => { PerfMonitor.getInstance().end(); }, 800) as number;
          }
        },
        onGif: () => {
          this.showGifs = !this.showGifs;
          this.showStickers = false;
          this.showEmoji = false;
          this.showAttachMenu = false;
        },
        sendAsSenders: this.sendAsSenders,
        sendAsCurrent: this.sendAsCurrent,
        sendAsVisible: this.sendAsVisible,
        onSendAsToggle: () => { this.sendAsVisible = !this.sendAsVisible; },
        onSendAsPick: (s: ChatMessageSender) => { this.options.pickSendAs(s); },
        taController: this.taController,
        text: this.text,
        placeholder: this.composeState.mode === 2 ? rs('composer_edit_msg', '编辑消息…')
          : (this.forceReplyPh().length > 0 ? this.forceReplyPh() : ($r('app.string.message_hint') as Resource)),
        onTextChange: (v: string) => {
          // 03-4c: emoji 即时替换 (tdesktop setInstantReplaces 等价物) — 命中 ':短码:' 时
          // 输入侧直接替换为 emoji; 后续检测/草稿基于替换后文本 (闭合 ':' 不再触发联想面板)
          const replaced: string = this.tryInstantEmojiReplace(v);
          this.text = replaced;
          // 03-5: 用户手动输入 → 退出输入历史回溯态 (游标复位, 再按 ↑ 从最新一条重新回溯;
          // 回溯填充为程序化赋值不触发 onChange, 不误复位)
          this.histCursor = -1;
          this.overLength = replaced.length > 4096;
          this.draftMgr.saveDraftDebounced();
          if (replaced.trim().length > 0) {
            this.sendTypingDebounced();
          } else {
            // 49-3: 输入框清空 → 主动取消 typing (否则服务端 5s 后才过期, 对方仍显示"正在输入")
            this.cancelChatAction();
          }
          this.detectMention(replaced);
          this.detectEmojiSuggest(replaced);
          this.detectHashtagSuggest(replaced);
          // Inline bot (首字符 @, 与三者互斥)
          this.detectInlineBot(replaced);
          // 贴纸建议 (整段文本为单个 emoji; 与 ':'/'#'/'@' 联想互斥)
          this.detectStickerSuggest(replaced);
          // 链接实时预览 (R9-17-1: 500ms 防抖提取 URL → getLinkPreview → 预览卡)
          this.detectLinkPreview(replaced);
        },
        onEditorKey: (event: KeyEvent): boolean => {
          // 按键判定 (修饰键跟踪/↑↓ 输入历史/Enter 发送族/Esc 面板与回复取消) → ComposerSendFlow
          return this.sendFlow.handleEditorKey(event);
        },
        showSilent: isChannelChat(),
        silentOn: this.silentSend,
        linkOn: !this.disableLinkPreview, // R29-17-6: 勾选=启用链接预览 (内部 disableLinkPreview 为禁用语义, 取反映射)
        onToggleSilent: () => { this.options.toggleSilent(); },
        onToggleLink: () => { this.options.toggleLinkPreview(); },
        textLength: this.text.length,
        slowModeCountdown: this.slowModeCountdown,
        slowModeDelay: this.slowModeDelay,
        sendLabel: this.options.sendButtonLabel(this.slowModeCountdown, this.composeState.mode === 2),
        sendEnabled: this.text.trim().length > 0 && this.slowModeCountdown <= 0,
        // FIX-W5: 密聊禁定时 (TDLib 密聊不支持定时消息, MessagesManager.cpp:31518 恢复路径佐证;
        //  tdesktop 密聊亦无定时入口 — 密聊消息即时自毁, 定时语义无意义)
        canSchedule: this.text.trim().length > 0 && this.composeState.mode !== 2 && !this.isSecretChat(),
        onSend: (_t: string, o: SendMenuOptions) => {
          // R55 FIX-07 (T1-4): 前向兼容接收 TGSendMenu「提醒我」第二参回传 — 现 TGComposePanel
          // onSend 为 0 参调用 (t/o 均 undefined), 待其透传 (text, options) 后自动生效:
          // options.remindAt > 0 置位待发提醒, 随后本次发送消费 (doSend 第 5 参透传后复位)
          if (o !== undefined && o.remindAt > 0) {
            this.pendingRemindAt = o.remindAt;
          }
          this.doSend();
        },
        onSchedule: () => {
          this.showSchedule = true;
        }
      })
      // 输入行高度实测 (TextArea 多行撑高, onAreaChange 实时): ✕ 清空按钮覆盖层高度与
      // TGComposeOverlays/TTL 等浮层锚点 (y = stackH - inputRowHeight) 按实际高度收紧;
      // TGMediaPanels 已迁 bindSheet (R57), 不再消费本值 — 面板高由 Sheet 侧自算 (见字段注释)
      // onAreaChange (官方语义): 组件布局尺寸变化回调, 仅变化时触发 (含首次布局), 尺寸单位 vp;
      // 布局变化走 onAreaChange, 窗口级监听走 on('windowSizeChange') (kit-arkui.md §1)
      .onAreaChange((_oldArea: Area, newArea: Area) => {
        const h = newArea.height as number;
        if (typeof h === 'number' && h > 0 && h !== this.inputRowHeight) {
          this.inputRowHeight = h;
        }
      })
      // 输入行失焦清空修饰键跟踪 (焦点移出输入行子树时 Shift/Ctrl 的 KeyUp 可能不送达 TextArea,
      // onKeyPreIme 收不到 Up → shiftMods 残留, 失焦后首次 Enter 被误判 Shift+Enter 换行而非发送;
      // keyMods 同步清理 (与切会话重置同处, 同源残留); 焦点在行内子组件间移动不触发本回调, 残留无害)
      .onBlur(() => {
        this.keyMods.clear();
        this.shiftMods.clear();
      })

      // ✕ 清空输入按钮覆盖层 (PC_23, tdesktop 输入框内部右侧清除按钮; 文本非空时显示,
      // 透明覆盖层 + 右侧占位复刻输入行元素宽度序列) → ComposerClearOverlay
      ComposerClearOverlay({
        textLength: this.text.length,
        narrow: this.inputNarrow(),
        hasSendAs: this.sendAsSenders.length > 0,
        channel: isChannelChat(),
        slowModeCountdown: this.slowModeCountdown,
        slowModeDelay: this.slowModeDelay,
        slowModeLabel: this.options.slowModeLabel(this.slowModeCountdown),
        stackH: this.stackH,
        inputRowHeight: this.inputRowHeight,
        onClear: () => { this.clearInput(); }
      })

      // 贴纸/表情/GIF 面板 (组件化 → TGMediaPanels; 发送/插入逻辑仍在本回调)
      // 承载: bindSheet 窗口级 Sheet 内页切换 (手机 detents 半屏/全屏; 平板/2in1 CENTER 固定宽
      // 380vp), 本处仅 0 高透明挂载锚 + .position 贴输入行顶 — 可见面板由系统弹层渲染,
      // 与挂载点尺寸/位置无关 (0 高锚惯例同 TGSendMenu/TGPollComposer; 细则见 TGMediaPanels 头注释)
      TGMediaPanels({
        showStickers: this.showStickers,
        showEmoji: this.showEmoji,
        showGifs: this.showGifs,
        onSendSticker: (item: StickerItem) => {
          if (this.slowModeBlocked()) return;
          // v3 闭环 #15 (同 sendCustomEmoji:1470 范式): 贴纸发送即消费回复态 — 快照回复目标显式
          // 透传 sendSticker 第 5 参 (History.sendSticker 已支持 replyToMessageId>0 附
          // inputMessageReplyToMessage), 随即 cancelCompose — 防回复条残留、下一条文本消息误挂旧
          // reply_to; 仅回复态 (mode===1) 携带, 编辑态 (mode===2) 不得把被编辑消息 id 当 reply_to 误挂
          const replyToMsgId: number = this.composeState.mode === 1 ? this.composeState.targetId : 0;
          if (replyToMsgId > 0) {
            History.getInstance().cancelCompose();
          }
          // Y14: 发送成败可感知 — 失败保留面板 (可重发) + toast; 成功才关面板 (原吞错无条件关面板)
          History.getInstance().sendSticker(item.fileId, item.emoji, item.width, item.height, replyToMsgId).then((ok: boolean) => {
            if (!ok) {
              this.getUIContext().getPromptAction().showToast({ message: rs('send_failed', '发送失败') });
              return;
            }
            this.showStickers = false;
          });
        },
        onSendEmoji: (e: string) => {
          // PC 行为为"点击插入输入框光标处"(可连选多个表情拼一句),
          // 不再点击即发; 面板保持打开, 由用户按 Enter/发送按钮发出
          this.insertEmoji(e);
        },
        onSendGif: (g: GifItem) => {
          if (this.slowModeBlocked()) return;
          // v3 闭环 #15 (同 sendCustomEmoji:1470 范式): GIF 发送即消费回复态 — 快照回复目标显式
          // 透传 sendGif 第 5 参 (History.sendGif 已支持 replyToMessageId>0 附
          // inputMessageReplyToMessage), 随即 cancelCompose — 防回复条残留、下一条文本消息误挂旧
          // reply_to; 仅回复态 (mode===1) 携带, 编辑态 (mode===2) 不得把被编辑消息 id 当 reply_to 误挂
          const replyToMsgId: number = this.composeState.mode === 1 ? this.composeState.targetId : 0;
          if (replyToMsgId > 0) {
            History.getInstance().cancelCompose();
          }
          // A1 已落地 (History.sendGif → Promise<boolean>): 发送成败可感知 — 失败保留 GIF
          // 面板 (可重发) + toast; 成功才关面板 (对齐上方 onSendSticker:3880-3886 范式, Y14 语义)
          History.getInstance().sendGif(g.fileId, g.width, g.height, g.duration, replyToMsgId).then((ok: boolean) => {
            if (!ok) {
              this.getUIContext().getPromptAction().showToast({ message: rs('send_failed', '发送失败') });
              return;
            }
            this.showGifs = false;
          });
        },
        // R13 10-A 骰子接线: EmojiPanel 顶部骰子入口 → TGMediaPanels 透传 → 此处发送
        onSendDice: (e: string) => {
          this.sendDiceEmoji(e);
        },
        // R18B 38-5 stake 接线: EmojiPanel stake 金额选择 → TGMediaPanels 透传 → 此处发送
        onSendStakeDice: (amount: number) => {
          this.sendStakeDiceAmount(amount);
        },
        // R22 10-2b 接线: EmojiPanel 自定义表情点击 → TGMediaPanels 透传 → 此处发送
        // (R14 10b 联动待办 #1 闭环; 发送实现见 sendCustomEmoji)
        onSendCustomEmoji: (id: string) => {
          this.sendCustomEmoji(id);
        },
        // 用户路径收起 (遮罩点击/下滑/✕/返回键) → TGMediaPanels onDisappear → 按父级开关现值
        // 上抛 onClose → 本处绝对置 false 复位三开关 (非 !toggle), 消除「父级残留 true → 再击仅
        // 复位按钮、三击才重开」的二次 toggle; 程序化关闭时父级开关已 false, 不上抛 (见 TGMediaPanels 头注释)
        onClose: () => {
          this.showEmoji = false;
          this.showStickers = false;
          this.showGifs = false;
        }
      })
      // 挂载锚贴输入行顶: 0 高透明锚 .position 仅定锚点位置 (y = stackH - inputRowHeight);
      // 可见面板由系统 Sheet 弹层渲染, 与挂载点尺寸/位置无关
      .position({ x: 0, y: this.stackH - this.inputRowHeight })

      // 调度/提及/联想/inline 浮层 (组件化 → TGComposeOverlays; 显隐与数据仍由本组件持有)
      TGComposeOverlays({
        showSchedule: this.showSchedule,
        onScheduleClose: () => { this.showSchedule = false; },
        // 注入慢速/写权限校验回调 → SchedulePanel 定时面板内双校验生效 (Composer 兜底校验仍在)
        slowModeBlocked: (): boolean => this.slowModeBlocked(),
        isWriteRestricted: (): boolean => this.writeRestricted,
        onSchedulePick: (unixSeconds: number, label: string, silent: boolean) => {
          // 定时路径补写权限/慢速校验 (参照 doSend; SchedulePanel 注入拦截回调前由本处兜底, 防定时绕过发送限制)
          if (this.writeRestricted) {
            this.getUIContext().getPromptAction().showToast({ message: rs('no_send_permission', '您暂无发送权限') });
            return;
          }
          if (this.slowModeBlocked()) return;
          // 静音透传 (silent → sendScheduled → sendMessage disable_notification)
          History.getInstance().sendScheduled(this.text.trim(), unixSeconds, silent).then((ok: boolean) => {
            if (ok) {
              // R9 (v3 闭环 #15): 定时发送成功同样消费回复条 (发送即消费 — 防回复条残留 +
              // 下一条文本消息误挂旧 reply_to)。引用不可保留: History.sendScheduled 无 reply
              // 参数 (载荷经 sendTdMessage, 不读 composeState), 保留需 core 层加参, 超出本波
              // 范围; 失败保留回复条 (与 text 保留同语义 — 可重试或转即时发送带回复)
              History.getInstance().cancelCompose();
              this.getUIContext().getPromptAction().showToast({ message: rs('composer_scheduled', '已定时') + ' ' + label + ' ' + rs('send', '发送') });
              this.text = '';
              // R9-17-1: 定时发送成功同样清预览卡 (对齐 doSend 收尾)
              this.clearLinkPreview();
              // 发送成功统一复位联想面板 + inline 浮层 (对齐 doSend 收尾; resetSuggestPanels 已含 stickerSuggestVisible
              // 与 mention/emoji/hashtag/sticker 四个防抖定时器清理, closeInlinePanel 清 inline 定时器,
              // 防定时发送后残留联想/inline 浮层, 或过期定时器到期弹幽灵面板)
              this.resetSuggestPanels();
              this.closeInlinePanel();
              // 定时发送为一次性动作: 复位无声/链接预览开关 (防残留到下次普通发送)
              this.options.resetOneShotToggles();
              // pendingDraft 快照作废, 防 1s 防抖定时器把已发送文本写回草稿
              this.draftMgr.invalidatePending();
            } else {
              this.getUIContext().getPromptAction().showToast({ message: rs('composer_schedule_failed', '定时发送失败') });
            }
          });
        },
        showMention: this.mentionVisible,
        mentionMembers: this.mentionMembers,
        onMentionPick: (u: TGUser) => { this.pickMention(u); },
        showEmojiSuggest: this.emojiSuggestVisible,
        emojiSuggestions: this.emojiSuggestions,
        emojiQuery: this.suggestData.emojiQuery,
        onEmojiSuggestPick: (e: string) => { this.pickEmojiSuggest(e); },
        showHashtag: this.hashtagSuggestVisible,
        hashtagTags: this.hashtagSuggestions,
        onHashtagPick: (tag: string) => { this.pickHashtagSuggest(tag); },
        showSticker: this.stickerSuggestVisible,
        stickerItems: this.stickerSuggestions,
        onStickerPick: (item: StickerItem) => { this.pickStickerSuggest(item); },
        showInline: this.inlineVisible,
        inlineItems: this.inlineItems,
        inlineLoading: this.inlineLoading,
        inlineHasMore: this.inlineHasMore,
        onInlinePick: (item: InlineBotItem) => { this.pickInlineResult(item); },
        onInlineLoadMore: () => { this.loadInlineResults(this.suggestData.inlineNextOffset); }
      })
      // 锚定输入行顶: 组件内部有固定 offset({x:0, y:-64}) (依赖旧流式位置, 见 TGComposeOverlays 头注释),
      // 根 Stack 默认居中会双重位移, 故 +64 抵消后实际绘制位置 = stackH - inputRowHeight (输入行顶)
      .position({ x: 0, y: this.stackH - this.inputRowHeight + 64 })

      // TTL 按钮 + TTLBox (聊天级自动删除, G06 D42/D44; 锚定输入行顶部右侧) → ComposerTtlButton
      if ((this.ttlSeconds > 0 || this.ttlMenuVisible) && !this.isSecretChat()) {
        ComposerTtlButton({
          ttlSeconds: this.ttlSeconds,
          ttlMenuVisible: this.ttlMenuVisible,
          stackW: this.stackW,
          stackH: this.stackH,
          inputRowHeight: this.inputRowHeight,
          ttlBoxHeight: this.options.ttlBoxHeight(),
          onToggleMenu: (): void => { this.ttlMenuVisible = !this.ttlMenuVisible; },
          onPickTtl: (seconds: number): void => { this.options.pickTtl(seconds); }
        })
      }

      // R29-FIX-A1: 录音逐条 TTL 按钮 + 档位菜单 (锚定输入行顶部右侧) → ComposerRecordTtlButton
      if ((this.recordingVoice || this.recordingVideo) && this.isRecordTtlChat()) {
        ComposerRecordTtlButton({
          recordTtlSeconds: this.recordTtlSeconds,
          recordTtlMenuVisible: this.recordTtlMenuVisible,
          stackW: this.stackW,
          stackH: this.stackH,
          inputRowHeight: this.inputRowHeight,
          onToggleMenu: (): void => { this.recordTtlMenuVisible = !this.recordTtlMenuVisible; },
          onPickTtl: (seconds: number): void => {
            // 仅本地记录待发档位, 发送时随消息逐条注入 (sendVoicePath/sendVideoNotePath
            // 第 N 参); 无需服务端调用, 故无失败回滚 — 与聊天级 pickTtl 不同
            this.recordTtlSeconds = seconds;
            this.recordTtlMenuVisible = false;
          }
        })
      }

      // 附件发送确认框 (B6: 附件菜单选中后先确认再发送; 确认后走 sendPendingFiles 现有链路; 关闭/发送统一复位状态)
      // R57 收敛完成: SendFilesBox 附件确认框已迁 bindSheet (SendFilesBox.ets:500, 0 高锚 +
      // detents 半屏/全屏, showClose/dragBar true, onDisappear 收口 handleClose) — 原
      // bindContentCover 挂 0 高非窗口根在本环境 (全屏窗口) 真机实证不显示 (TGPollComposer
      // R57 同款已改为组件内直接渲染, 根尺寸=窗口实测)。本文件仅持显隐与回调。
      // 05-1: onSend 第二参接收确认框回传的发送选项 (caption/发送方式/压缩/spoiler),
      // 未回传 (契约未落地) 时全默认 — 函数签名兼容两种接口, 见 sendPendingFiles
      if (this.showSendFilesBox) {
        SendFilesBox({
          files: this.pendingFiles,
          onClose: (): void => {
            this.showSendFilesBox = false;
            this.pendingFiles = [];
          },
          onSend: (files: PendingSendFile[], options: SendFilesOptions): void => {
            // SendFilesOptions (确认框契约) → SendMenuOptions (发送链契约) 字段映射;
            // hasSpoiler → spoiler 显式对齐 (原隐式透传把 SendFilesOptions 当 SendMenuOptions 用,
            // 字段名不同致 spoiler 恒 undefined, 勾选不生效 — 见 §7 行为变化点)
            const boxOptions: SendMenuOptions = {
              silent: options.silent,
              disableLinkPreview: options.disableLinkPreview,
              sendAsPhoto: options.sendAsPhoto,
              compress: options.compress,
              spoiler: options.hasSpoiler,
              caption: options.caption,
              // R55 FIX-07 (T1-4): 附件确认框无提醒入口, 恒即时发送 (结构体新增必填字段, 补默认)
              remindAt: 0,
            };
            this.sendPendingFiles(files, boxOptions);
            this.showSendFilesBox = false;
            this.pendingFiles = [];
          }
        })
      }
    }
    .width('100%')
    // FIX-14: 输入区背景随会话表情主题 (主题主色低比例 tint; 未知主题透明回落; themeTick 为依赖载体)
    .backgroundColor(this.composerBgColor(this.themeTick))
    // 输入区尺寸实测 (TTL 按钮右对齐/锚定输入行顶部用; 回复条显隐/输入行撑高时跟随)
    .onAreaChange((_oldArea: Area, newArea: Area) => {
      const w = newArea.width as number;
      const h = newArea.height as number;
      if (typeof w === 'number' && w > 0 && w !== this.stackW) {
        this.stackW = w;
      }
      if (typeof h === 'number' && h > 0 && h !== this.stackH) {
        this.stackH = h;
      }
    })
    // Y21: 键盘避让 — 键盘弹起时整块输入区上移 (margin 不参与自身尺寸/onAreaChange 实测,
    // Stack 内 position 绝对定位锚点 (stackH - inputRowHeight) 不受影响; 上方消息面板
    // layoutWeight(1) 自动吸收高度差, 输入区底边恰好落在键盘上缘)
    .margin({ bottom: this.bottomInset })
    // P0 底部安全区: 沉浸式全屏 (EntryAbility setWindowLayoutFullScreen) 下聊天列贴窗口底缘
    // (2+栏无 dock), 系统导航条/手势条区域会遮住输入行 — expandSafeArea(SYSTEM, BOTTOM) 由
    // 系统在底缘自动加避让 padding (内容上移 inset, 背景仍铺满覆盖导航条区域); 1栏手机模式
    // 输入区上方有 dock (dock 自身已同款处理, 见 MainWindowBottomDock.ets:85), 无相邻安全区
    // 即零效果。范式同 BottomDock/TGSidebarHeader (REFACTOR §2.2 安全区行, 禁止自算 inset 魔数)
    .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.BOTTOM])
    // 高度必须内容自适应 (不能 height('100%')): 输入区在 HistoryPanel 根 Column 中无固定高度,
    // 100% 会解析为父容器全高 → 输入区撑满整个屏幕、消息区 layoutWeight(1) 塌陷为 0
    // (用户反馈"发消息的栏占 90% / 中间栏不显示消息"的共同根因)。
    // 浮层 (TGComposeOverlays 等) 均为 position 绝对定位, 锚点 = 本 Stack 左上角, 不受影响。
  }
}
}

// ==================== Dispatcher L6 Sheet 查询/关闭 (v3 闭环 #16, 契约 §2.1 第 6 层) ====================

/**
 * Composer 域 bindSheet 显隐快照读取器 / 关闭句柄 — Dispatcher L6 (sheetOpen / closeSheet) 支撑。
 * 实例 aboutToAppear 注册 / aboutToDisappear 复位: 查询/关闭与组件生命周期同步, 杜绝模块级
 * 粘滞布尔 (UI 手册坑 #7 同族 — 切会话/销毁后残留 true 会让返回键被 L6 空消费)。
 * 读取器读实例 @Local 实时值: 用户路径收起 (遮罩点击/下滑/✕/返回键 → onClose/onDisappear
 * 复位开关) 自动回落 false, 无需逐点同步; 无实例挂载 (登录页/未进聊天) 恒 false。
 * 关闭器执行实例 closeAllComposeSheets (仅置驱动 @Local, 面板 onDisappear 复位链收口内部状态);
 * 无实例挂载时 closeComposeSheets no-op。
 * 覆盖: 附件菜单 (TGComposePanel bindSheet)、表情/贴纸/GIF 面板 (TGMediaPanels bindSheet)、
 * 附件确认框 (SendFilesBox bindSheet)、定时发送 (TGComposeOverlays bindSheet)。
 * 转发/投票/位置面板已迁 HistoryPanel 根 (R57), 归属聊天内浮层 (L7) 域, 不在此列。
 */
let composeSheetSnapshot: (() => boolean) | null = null;
let composeSheetCloser: (() => void) | null = null;

/** Composer 域是否有任一 bindSheet 展开 (附件菜单/表情/贴纸/GIF/附件确认框/定时)。
 *  供 MainWindow.backQuery 并入 L6 sheetOpen (接线在 MainWindow, 本文件只导出查询)。 */
export function hasComposeSheetOpen(): boolean {
  return composeSheetSnapshot !== null && composeSheetSnapshot();
}

/** Dispatcher L6 (closeSheet) 执行: 复位全部 Composer 域 bindSheet 开关
 *  (附件菜单/表情/贴纸/GIF/附件确认框/定时, 与 hasComposeSheetOpen 覆盖域一致)。
 *  in-app 返回入口 (Esc/←/左缘) 与系统返回同动作 — MainWindow execBackAction 'closeSheet'
 *  分支接线调用; 实例未挂载时 no-op (与 hasComposeSheetOpen 恒 false 同生命周期语义)。 */
export function closeComposeSheets(): void {
  if (composeSheetCloser !== null) {
    composeSheetCloser();
  }
}

/** 实例生命周期注册 (Composer.aboutToAppear 调用): 挂载即置位, 查询可命中/关闭可执行 */
function registerComposeSheetSnapshot(getter: () => boolean, closer: () => void): void {
  composeSheetSnapshot = getter;
  composeSheetCloser = closer;
}

/** 实例生命周期复位 (Composer.aboutToDisappear 调用): 卸载后查询恒 false、关闭 no-op */
function unregisterComposeSheetSnapshot(): void {
  composeSheetSnapshot = null;
  composeSheetCloser = null;
}
// @tgoh/core 统一导出（三层架构迁移 B0；由执行轮 B1 迁移的 42 个文件组成）

// 文档 §3 阶段A 网关抽象层 (UI-TDLIB-REBUILD.md)
export * from './bridge/TdBridge';
export * from './app/AppRuntime';
export * from './network/UpdateHub';
export * from './data/EntityStore';
export * from './service/AuthFacade';
export * from './service/ChatFacade'; // 文档 §3.11/§15.1: 聊天门面, UI 不直引 TDLibService
// 文档 §3 阶段B 文件注册表 (UI-TDLIB-REBUILD.md)
export * from './data/FileRegistry';
export * from './data/ByteRangeMap';
// 边下边看核心 (R6: ByteSource.ets 死路径已删除 — 波7 终裁后播放链唯一真源 = MediaPlayer
// 单例, dataSrc 回调自实现 (MediaPlayer.makeDataSrcCb, 自带 lseek), ByteSource 全仓零消费;
// HeaderProbe/PlaybackSession/PlaybackCoordinator/AvSessionHost 同批已删)
// 文档 §15.1/§16: 非展示图片操作 (复制/编辑/尺寸) — 视频封面抽帧平台层 (CoverExtractor)
// R64-V3 已迁 @tgoh/video (container/CoverExtractor), 本模块不再导出
// (P2: ImagePlan/ImageDirector/ImageDecoder 整链零 UI 消费, 已整链删除; 展示解码缓存唯一真源 = MediaStore.ImageDecodeCache)
export * from './platform/ImageUtil';
// 文档 §3 阶段D/E 播放器层 (AvPlayerSink; PlaybackCoordinator/AvSessionHost 已删 —
// 波6/波7 终裁: 双实现漂移清零, 全仓零引用未接线, 播放链唯一真源 = MediaPlayer 单例
// (REFACTOR §5 / REFERENCE §4: 查看器与气泡共用同一 MediaPlayer));
// R64-V3: 播放引擎整体迁出 @tgoh/video (core/data/MediaPlayer.ets、platform/AvPlayerSink.ets、
// system/PiPService.ets、state/MediaViewerSession.ets、data/MediaContainer.ets 已删),
// 本模块不再导出播放器符号 — 消费方改引 '@tgoh/video' (同名同签名, R64 对外 API 契约);
// AVSession 锁屏播控/控制中心命令/音频焦点由 AudioSession (system/) 承担
// (MediaPlayer.bindEvents → AudioSession.activate/onCommand), 后台 audioPlayback
// 长时任务由 EntryAbility.applyBgModes 按播放态并入
// 文档 §15.1: 故事视频播放器句柄 (封装 AVPlayer, ets/ui 不直引 RawAVPlayer)
export * from './platform/StoryPlayerSink';
// R64-V3: AVPlayer 创建唯一出口 (通知音/故事/预处理等非播放器用户; 播放引擎 @tgoh/video 经
// 本导出复用 — sink/RawPlayer.ets 的 AvPlayerSink.createRawPlayer 委托本工厂, 调用方无感)
export * from './platform/RawPlayerFactory';
// 文档 §3 阶段F 跳转单入口 (IntentRouter 已有; NavRouter 类与 NavCommand 族第 5 波已删,
// 波7 收官: MediaRef 媒体句柄声明随 PlaybackCoordinator 删除后零消费, NavRouter.ets
// 已整文件删除, 不再导出; WantHost/FileUriHost)
export * from './service/IntentRouter';
export * from './platform/WantHost';
export * from './platform/FileUriHost';
// 打开链唯一真源 (UiStore.openChat + generation; 契约 HARMONYOS-UI-REFACTOR.md §4.2)
export * from './state/UiStore';
// 授权/连接状态真源 (SessionStore; 登录页/连接条只读, 契约 HARMONYOS-UI-REFERENCE.md §1.2)
export * from './state/SessionStore';
// 媒体查看器唯一真源 (MediaViewerSession; 契约 HARMONYOS-LINK-REFACTOR.md §2.2/§4 —
// 各入口只写 Session, Cover 挂 MainWindow 根, 禁止再各自 if 挂 MediaViewer)。
// R64-V3: 已迁 @tgoh/video (session/MediaViewerSession), 本模块不再导出 — 消费方改引 '@tgoh/video'
// v3 返回栈唯一决策器 (BackDispatcher 族; 契约 §2.1 — 第 2 波 R1 自 features/mainwindow
// MainWindowBackNav.ets 下沉本模块, 纯逻辑仅依赖 core 内部符号; HistoryPanel 直引
// '@tgoh/core' 的编译修复即本导出; mainwindow 桶经 MainWindowBackNav.ets re-export 保
// '@tgoh/mainwindow' 旧消费方兼容)
export * from './service/BackDispatcher';

export * from './data/AccountManager';
export * from './data/AvatarLoader';
export * from './data/Dialogs';
export * from './data/History';
export * from './data/HistoryReply';
export * from './data/HistoryUtils';
export * from './data/EditHistoryStore'; // R54 F07: 编辑历史本地快照 (getMessageEditHistory 引擎不可达降级子集)
export * from './data/MediaStore';
// R38 FIX-01: 手机号格式化 (安卓 PhoneFormat 简化迁移, 登录/通讯录展示用)
export * from './data/PhoneFormat';
export * from './data/Session';
export * from './data/StoriesStore';
export * from './data/TextCleaner'; // R38 FIX-03 (A3): 消息文本净化纯函数 (RTL 控制符/多重变音符)
export * from './data/EmojiParser'; // R39 FIX-01 (R38-L3 补跑): Emoji 解析纯函数 (Android Emoji.parseEmojis 迁移, 代理对/键帽/肤色/ZWJ/FE0F)
export * from './data/EntityDetector'; // R38 FIX-04 (A4): 客户端 URL/实体兜底检测 (WEB_URL + @/#/$ 移植)

export * from './network/TDLibClient';
export * from './network/TDLibProxy';
// V166 (R54 F13): 贴纸/表情/骰子/动画域类 (TDLibService stickerOps 组合委托, 方法签名不变)
export * from './network/TDLibSticker';
export * from './network/TDLibService';
// R18B 38-5: 骰子/stake 纯函数 (载荷构造/TON 格式化/状态解析) 经 core 暴露给 features UI 层
export { DICE_EMOJI_DEFAULT, buildDiceContent, buildStakeDiceContent, formatTon,
  parseDiceEmojisFromConfig, parseStakeDiceState } from './network/tdtools/DiceConsts';
export * from './pc/common/ReportFlow';
export * from './pc/common/TGLinkRouter';
// R54 F11: 消息拖拽转发载荷 (UDMF ApplicationDefinedRecord; onDragStart/onDrop 两侧单一契约)
export * from './pc/common/MessageDragData';
// R49 F54 (A40-P2-1): 清空历史确认弹窗 (带「同时为对方删除」勾选) — 三入口共用
export * from './pc/common/ClearHistoryDialog';
export * from './pc/history/StickerModels';
export * from './pc/history/TGEmojiLoader';
export * from './pc/history/TGTextSegments';
export * from './pc/media/SharedMediaDataSource';
export * from './service/AppConfig';
// R33 FIX-W1: 应用级 UIAbilityContext 持有者 (替代全局 getContext(), EntryAbility 注入)
export * from './service/AppContext';
// FIX-42a-4c: 文案资源解析助手 (core/uicomponents 域 rs() 统一入口)
export * from './service/ResText';
export * from './service/PendingOutbox';
export * from './service/UploadTracker'; // 文档 §14 阶段G: UI 层上传进度抽象 (消除 raw updateFile 订阅)
export * from './service/ContactsLoader';
export * from './service/CrashRecorder';
export * from './service/NotificationCenter';
export * from './service/ShareSender';
// R54 F12: 文件拖放发送助手 (mainwindow 消息区 + dialogs 会话行拖放共用, 原 mainwindow 副本已删)
export * from './service/FileDropHelper';
export * from './util/FileShareUtil'; // R53 Y09: 分享/拖放公共工具 (ShareSender + FileDropHelper 共用)
export * from './service/LiveLocationManager';
// V168 下沉: emoji 主题名缓存 (原 TDLibService.emojiChatThemeNames 组; updateEmojiChatThemes tl:10829)
export * from './service/EmojiThemeCache';
// R39 FIX-04: 会话表情主题缓存 + 渐变映射 (updateChatTheme tl:10459 订阅消费侧; HistoryPanel 背景渲染)
export * from './service/ChatThemeStore';
export * from './service/mapper/Chat';
export * from './service/mapper/Media';
export * from './service/mapper/RichText';
// R49 F90: 服务消息文本模板渲染时取词 (mapper 存 key/字面量/参数, 渲染侧按当前语言重取词 R48 B20-1)
export { resolveServiceText } from './service/mapper/content/Other';
export * from './system/AudioSession';
export * from './system/CallController';
export * from './system/DeepLinkService';
export * from './system/DebugCodes';
export * from './system/FaceDetectService';
export * from './system/FileSaver';
export * from './system/FormCardUpdater';
export * from './system/FormRegistry';
export * from './system/GroupCallMediaSession';
export * from './system/GroupCallController';
export * from './system/Haptics';
export * from './system/LiveViewService';
export * from './system/Logger';
export * from './system/NetMonitor';
export * from './system/Notifier';
export * from './system/PerfMonitor';
export * from './system/PermissionManager';
export * from './system/LocationService';
export * from './system/VideoEffects';
// R64-V3: 画中画 (PiPService) 已迁 @tgoh/video (pip/PiPService), 本模块不再导出
export * from './system/PushKitService';
export * from './system/RoundVideoRecorder';
export * from './system/ScanService';
export * from './system/ScreenShareService';
export * from './system/StickerScheduler';
export * from './system/TTSService';
export * from './system/VoiceRecorder';
export * from './system/WantDispatcher';
// R55 回归修复: 模型类型统一导出 (TGMessage/TGDialog/TGUser/TGStory/ChatType 等 — R53 迁移遗漏,
// 下游 117 文件 import '@tgoh/core' 模型类型; 此前靠增量缓存未暴露, R55 第二轮 core 接口变化
// 触发下游全量重编译后一次性暴露; 显式导出消歧段 (下方 B5) 优先, 无同名冲突)
export * from './model/Models';
// B5 回归: 显式导出消歧 (ambiguous star export, 优先于 export *; 权威源如下)
export { TDAuthState } from './network/TDLibClient';
export { TDError } from './network/TDLibClient';
export { TDLibProxyItem, TDProxyConfig } from './network/TDLibProxy';
export { tdChatToTGDialog, tdUserToTGUser } from './service/mapper/Chat';
export { tdMessageToTGMessage, mediaTypeLabel } from './service/mapper/Media';
export { parseRichText, RichParseResult } from './service/mapper/RichText';
// R28 FIX-K2 (R27-L3): 保留的零消费导出 16 项 — 定义文件内部在用, 全局无 import (barrel 冗余,
// 清理成本>收益, 见 report-R27-reg-q6.md §2.3 Tier B): FaceRect / GlobalReportTextHandler /
// GroupCallMediaPhase / HistoryListener / LiveViewParams / LogLevel / RichParseResult /
// RoundVideoRecordResult / StoriesListener / StoryRingItemView / TDAuthStateCallback / TDUpdateCallback /
// VoiceRecordResult / groupCallMessageSender / savedMessagesTitle (RichParseResult 为 parseRichText
// 返回类型, 无法整删, 已由 Tier A 降级保留; MediaSendFn 随 R56 C2 删 TDLibMedia 类一并移除)
export * from './pc/mainwindow/ExternalLinkMods';
export * from './pc/settings/ChatWallpaper';

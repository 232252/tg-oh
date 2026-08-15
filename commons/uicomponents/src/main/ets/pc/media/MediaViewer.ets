import { FileSaver, rs, ImageUtil, Logger } from '@tgoh/core';
import { CoverExtractor } from '@tgoh/video'; // R64-V3: 封面抽帧平台层迁 @tgoh/video
import { MediaPlayer, PlayerProgressListener, PlayerState, PlayerStateListener } from '@tgoh/video'; // R64-V3: 播放器迁 @tgoh/video
import { PiPService } from '@tgoh/video'; // R64-V3: 画中画迁 @tgoh/video
import { TDLibService } from '@tgoh/core';
import { MediaStore, ImageDecodeCache, DownloadError, DownloadErrorCode } from '@tgoh/core';
import { MediaViewerSession } from '@tgoh/video'; // R64-V3: 查看器会话迁 @tgoh/video
import { MediaContainer } from '@tgoh/video'; // v5 契约 4.3: 容器头探测 (WebM/AVI 起播前拦截明确失败卡); R64-V3 迁 @tgoh/video
import { TGMessageEntity } from '@tgoh/core';
import { ViewerDocPreview } from './ViewerDocPreview';
import { ViewerVideoControls, ChapterMark } from './ViewerVideoControls';
import { ViewerImageControls } from './ViewerImageControls';
import { PhotoEditor } from './PhotoEditor';
import { MediaViewerController } from './MediaViewerController';
// R64-1c: 自包含块拆分 (行为零变化) — 转发 Sheet/右键菜单/spoiler 遮罩/信息行/胶片条/
// 导航箭头/视频舞台/图片舞台 各成独立组件, 根组件只保留数据流/键盘/生命周期/子组件编排
import { ViewerForwardSheet } from './ViewerForwardSheet';
import { ViewerContextMenu } from './ViewerContextMenu';
import { ViewerSpoilerOverlay } from './ViewerSpoilerOverlay';
import { ViewerCoverBadge } from './ViewerCoverBadge';
import { ViewerFilmstrip } from './ViewerFilmstrip';
import { ViewerNavArrows } from './ViewerNavArrows';
import { ViewerVideoStage } from './ViewerVideoStage';
import { ViewerPhotoStage } from './ViewerPhotoStage';
import { common } from '@kit.AbilityKit';
import { image } from '@kit.ImageKit';
import { deviceInfo, pasteboard } from '@kit.BasicServicesKit';
import { promptAction, UIContext, window } from '@kit.ArkUI';
import { fileIo as fs } from '@kit.CoreFileKit';
import { SYM_DOWNLOAD, SYM_XMARK } from '../common/PCSymbols';

/** 诊断日志 (2026-08-14 真机排查: 查看器打开后无提示, 本文件原无任何日志点) */
const L: Logger = Logger.module('MediaViewer');

// R64-1c: VideoStageSize/ViewerSurfaceController 迁 ViewerVideoStage.ets;
// FilmstripDataSource 迁 ViewerFilmstrip.ets (同目录独立文件)

// ==================== R55: 全屏大图解码 LRU 预算 (ImageDecodeCache 复用, 与 Image.sourceSize 对齐) ====================

/** 全屏大图解码预算上限 (与 build 内 Image.sourceSize 2560 解码上限一致: 2x 主流屏幕;
 *  命中缓存 PixelMap 尺寸不满足本预算视为未命中, 维持路径渲染防糊化) */
const VIEWER_FULL_DECODE_MAX: number = 2560;
/** 缓存解码请求尺寸 (ImageDecodeCache.decode 输出 = 请求值 × 2 = VIEWER_FULL_DECODE_MAX,
 *  与旧 sourceSize 2560 解码输出质量对齐) */
const VIEWER_CACHE_DECODE_SIZE: number = 1280;

/**
 * PC 风媒体查看器 (参照 tdesktop media/view)
 * - 图片: 全屏深色遮罩 + 单棵手势树 (捏合 0.2x-4x / 双击 1↔2.5 点哪放大哪 / zoom=1 单击关闭 /
 *   缩放=1 横滑翻页, 边界不环绕)
 * - 视频: XComponent + AVPlayer 全屏播放 (播放/暂停按钮)
 * - GIF 循环: 查看器按路径 .gif 扩展名判定, playVideo 传 loop → 播完 seek(0) 自动重播
 * - 视频支持画中画 (PiP) 小窗, 退后台/点击按钮 → PiPWindow 继续播放
 * - 视频音量滑杆 (0-100) + 静音按钮 (应用侧依赖 MediaPlayer setVolume, 缺口见 applyVideoVolume)
 * - 图片/视频帧复制到剪贴板 (图片读文件 PixelMap → pasteboard; 视频 createPixelMapFromSurface 抓 XComponent surface 当前帧, 失败降级 toast)
 * - 图片编辑 (PhotoEditor 浮层: 四角裁剪 + 1:1/3:2/16:9 比例档 + 90° 旋转; 确认后保存到下载目录,
 *   有消息上下文时直调 editMessageMedia 回传; 缩略图禁用编辑入口)
 * - Alt+Enter 窗口级全屏切换 (setWindowLayoutFullScreen, 失败回滚语义状态)
 * - 查看器首/末张边界停止 (PC 不环绕; 按钮禁用样式 + ←/→ 键盘边界不响应)
 * - 查看器右键菜单 (转发/删除; 消息上下文 chatId/messageId 由调用方传入, 缺省不启用)
 * - 文档预览 (document 消息: 类型图标 + 文件名/大小 + 底部 下载/另存为/转发/删除)
 * - B3: 图片放大后拖拽平移 (PanGesture, 平移夹取不超图片边界; 缩放/旋转后按新边界重夹取)
 * - B3: per-photo 旋转记忆 (按索引保存/恢复各自角度, 查看器会话内切换照片不串角度)
 * - B3: 中央下载/取消圆形按钮 (照片原图无本地缓存时居中显示; 点击下载 + 进度弧,
 *   下载中变取消; 完成后自动切换到原图显示)
 * - v3 (契约 §2.2): 查看器由 MainWindow 窗口根唯一 Cover 承载 — 本组件不再自带
 *   bindContentCover/挂载锚, 打开开关 = MediaViewerSession.isOpen; 视频走 DecisionGate
 *   (契约 §2.3: complete→fdSrc / 未下载→流式 / 失败必降级全量下载)
 */
@ComponentV2
export struct MediaViewer {

  @Param path: string = '';
  @Param isVideo: boolean = false;
  /** 媒体导航列表 (与 viewerFileIds 平行, 左右切换)。
   *  v3 契约 §2.2: MainWindow 将 session.items 逐项 path 无条件映射为本数组 —
   *  含未下载项 path='' (path 空 + viewerFileIds 同项 fileId>0 合法, 未下载也进导航列表);
   *  下载态以 path 是否非空 + MediaStore.isComplete 判定, 勿以本数组元素判「已下载」 */
  @Param paths: string[] = [];
  /** v3 契约 §2.2: 与 paths 平行的 TDLib fileId (MainWindow 逐项映射 session.items.fileId)。
   *  调用方约定: 未下载项 path='' + 本项 fileId>0 — 流式/直传下载入口 (视频 DecisionGate 流式,
   *  照片/文档中央下载钮 startDownloadOriginal); 已下载项可 0 (SharedMediaPanel) 或仍为真实
   *  fileId (HistoryPanel/Profile 恒填 tdFileId) — 下载态判定以 path/MediaStore.isComplete
   *  为准, 不依赖本值; 空数组 = 全路径播放兜底 (旧调用方行为不变) */
  @Param viewerFileIds: number[] = [];
  /** 初始索引 */
  @Param startIndex: number = 0;
  @Param onClose: () => void = () => {};
  /** 媒体消息 caption (调用方传入, 空串不显示; @Param 初值 + @Local 镜像: 导航时随 captions 数组同步) */
  @Param caption: string = '';
  /** V2 镜像: 导航同步写 @Local (caption 父传初值 + 内部导航更新) */
  @Local curCaption: string = '';
  // ===== 消息上下文 + 文档预览 (调用方按需传入; 缺省值保证旧调用方不传也能编译, 图片/视频流程不受影响) =====
  /** 所属会话 id (转发 fromChatId / 删除 chat_id; 0 = 不启用转发/删除, 群/频道负 id 合法)。
   *  @Param 初值 + @Local 镜像: 创建时由调用方初始化, 查看器会话内恒定 (单会话查看器), 导航仅同步 messageId */
  @Param chatId: number = 0;
  /** 当前媒体消息 id (转发/删除; <=0 = 不启用转发/删除)。
   *  @Param 初值 + @Local 镜像: 导航 (上一张/下一张) 时随 msgIds 同步更新 (P0-6 防转发/删除错目标) */
  @Param messageId: number = 0;
  /** V2 镜像: 导航同步写 @Local (messageId 父传初值 + 内部导航更新 — V2 @Param 只读, 普通方法不可写) */
  @Local curMessageId: number = 0;
  /** 媒体导航列表每项对应的消息 id (与 paths 平行; 0=无上下文; 缺省 [] = 调用方未提供逐项上下文) */
  @Param msgIds: number[] = [];
  /** 媒体导航列表每项对应的 caption (与 paths 平行; 缺省 [] = 调用方未提供逐项 caption, 导航时保持原值) */
  @Param captions: string[] = [];
  /** 媒体导航列表每项对应的 caption 富文本实体 (与 paths 平行; 06-3 章节跳章数据面 —
   *  caption 内 textEntityTypeMediaTimestamp 实体解析为章节刻度/Alt+←/→ 跳章;
   *  缺省 [] = 调用方未提供, 不启用章节) */
  @Param captionEntities: TGMessageEntity[][] = [];
  /** 媒体导航列表每项对应的文档名 (与 paths 平行, 文档模式; 缺省 [] = 保持原值) */
  @Param docNames: string[] = [];
  /** 媒体导航列表每项对应的文档大小 (与 paths 平行, 文档模式; 缺省 [] = 保持原值) */
  @Param docSizes: number[] = [];
  /** 媒体导航列表每项对应的文档 MIME (与 paths 平行, 文档模式; 缺省 [] = 保持原值) */
  @Param docMimes: string[] = [];
  /** 媒体导航列表每项对应的贴纸格式 (与 paths 平行; 'gif'|'webm'|'tgs'|'webp'|''; 缺省 [] = 仅按扩展名判定)。
   *  RB1-P2: 远端 GIFv (messageAnimation) 以 .mp4 存储, 本地路径无扩展名信号 → 由 HistoryPanel
   *  openViewerAt 收集 stickerFormat 传入, isGifMedia() 叠加判定实现循环播放。可选 prop, 旧调用方
   *  (UserProfilePanel/SharedMediaPanel) 不传时行为不变。 */
  @Param stickerFormats: string[] = [];
  /** 文档模式开关 (document 消息: 显示文件名/大小/类型图标 + 底部操作条) */
  @Param isDocument: boolean = false;
  /** 文档显示名 (消息 mediaFileName, 缺省用本地路径末段; @Param 初值 + @Local 镜像: 导航时随 docNames 同步) */
  @Param docName: string = '';
  /** V2 镜像: 导航同步写 @Local (docName 父传初值 + 内部导航更新) */
  @Local curDocName: string = '';
  /** 文档大小 (字节, 0 不显示; @Param 初值 + @Local 镜像: 导航时随 docSizes 同步) */
  @Param docSize: number = 0;
  /** V2 镜像: 导航同步写 @Local */
  @Local curDocSize: number = 0;
  /** 文档 MIME (副信息行显示用; @Param 初值 + @Local 镜像: 导航时随 docMimes 同步) */
  @Param docMime: string = '';
  /** V2 镜像: 导航同步写 @Local */
  @Local curDocMime: string = '';
  /** 删除成功后回调 (调用方刷新所属列表; 服务端 updateDeleteMessages 回灌已自动刷新, 此回调兜底) */
  @Param onDeleted: () => void = () => {};
  /** v5 契约 4.4 (坑 #87): 查看器顶栏 ⭳ → 打开下载管理 Sheet。
   *  Cover 在系统层, OpenSettings 的 modal 被压住 = 点了没反应; 由 MainWindow
   *  (Cover Builder 同层) 传入置位其 downloadsOpen 的回调, 在 Cover 内 bindSheet。
   *  uicomponents 不能直接引 settings 的 DownloadsPanel, 故只上抛事件。 */
  @Param onOpenDownloads: () => void = () => {};
  /** 头像照片举报上下文 (39-4/6 波 P1 媒体查看器入口: reportChatPhoto td_api.tl:15501 — TDLib
   *  语义: 仅「全图」可报 (chatPhoto.sizes 最大尺寸), 私聊/群/频道均可 (chat.can_be_reported
   *  服务端判定, 非管理操作); 由调用方传入 — 私聊资料页头像右键菜单 (reportPrivatePhoto) 与
   *  群/频道头像照片查看器 (InfoPanel.openGroupPhotoViewer) 均携带; chatId=所属会话 id
   *  (群/频道为负), fileId=头像全图 file.id; 0 = 不启用 (普通消息媒体查看器不显示举报照片项) */
  @Param reportPhotoChatId: number = 0;
  @Param reportPhotoFileId: number = 0;
  /** 头像照片逐项 file.id (与 paths 平行; 头像查看器多图左右导航时举报目标须随当前照片走 —
   *  仅固定 reportPhotoFileId 会在导航后举报错照片 (reportChatPhoto 的 file_id 即被报照片本身);
   *  缺省 [] = 回退固定 reportPhotoFileId, 旧调用方行为不变) */
  @Param reportPhotoFileIds: number[] = [];
  @Local zoomScale: number = 1;
  /** W1 (契约 §6 视频验收第 4 条 / UI 手册 §4.3「容器 scale 1–3」): 视频容器缩放 1-3 —
   *  容器级 scale 视觉放大 (≥1 的 contain↔cover 切换即可, 不强制像素级捏合视频帧,
   *  勿改 AVPlayer 分辨率); 参照照片 zoomScale clamp 模式, 但范围 1-3 且 zoom=1 时
   *  横滑翻页保留 (与照片分支 zoom<=1 语义一致)。@Local (坑 #27): 参与渲染必可追踪 —
   *  视频舞台 XComponent 的 .scale/.translate 直接消费 */
  @Local videoZoom: number = 1;
  /** W1: 视频容器平移偏移 (vp, videoZoom>1 时 PanGesture 驱动; 夹取与照片 clampPan 同范式,
   *  按视频宽高比边界 clamp; 0 = 居中未平移) */
  @Local videoPanX: number = 0;
  @Local videoPanY: number = 0;
  /** 文档缩放复位信号 (Ctrl+0 自增; 经 @Param @Monitor 下行, ViewerDocPreview.onDocReset
   *  将 docZoomPct 归 100; 原 .key 重建方案无效已废弃 — key 为测试标识不触发重建) */
  @Local docResetTick: number = 0;
  /** 视频缓冲中 (MediaPlayer Loading 状态驱动) */
  @Local buffering: boolean = false;
  /** 按下中的修饰键集合 (Ctrl/Alt 组合键判定, 与 MainWindow 同写法) */
  private keyMods: Set<number> = new Set<number>();
  /** R65-G1b: 进入查看器前的窗口方向 (横版视频锁横屏满屏, 关闭/切媒体时原样恢复) */
  private savedOrientation: window.Orientation = window.Orientation.UNSPECIFIED;
  /** R65-G1b: 横屏锁已生效 (恢复守卫; 仅当前媒体为横版视频时置位) */
  private orientationApplied: boolean = false;

  /** 全屏语义状态 (Alt+Enter 切换窗口级全屏: setWindowLayoutFullScreen 成功才翻转, 失败回滚, 详情见 onViewerKey) */
  @Local fullscreen: boolean = true;
  /** 图片旋转角度 (0/90/180/270) */
  @Local rotation: number = 0;
  /** B3: 图片拖拽平移偏移 (vp, 放大后 PanGesture 驱动; 0 = 居中未平移) */
  @Local panX: number = 0;
  @Local panY: number = 0;
  /** B3: 查看器视口实测尺寸 (根 Stack onAreaChange; 平移夹取边界计算用, 0 = 未就绪) */
  @Local viewW: number = 0;
  @Local viewH: number = 0;
  /** B3: per-photo 旋转记忆 (索引 → 0/90/180/270; 切换照片保存/恢复各自角度, 查看器会话内保持) */
  private rotByIndex: Map<number, number> = new Map<number, number>();
  // R64-1c: panStartX/panStartY/pinchStartScale 迁各舞台组件 (ViewerVideoStage/ViewerPhotoStage
  // 独立持有 — 舞台互斥共享字段安全); videoPanStartY + inVideoControlsBand + onTouch 落点记录
  // (R63-B1 三件套) 迁 ViewerVideoStage 逐字保留, 详见 docs/audit/r63/r63-device-bugs.md
  /** B3: 当前照片原图下载中 fileId (-1 = 未在下载; 中央按钮下载态/取消判定) */
  @Local dlFileId: number = -1;
  /** B3: 当前照片原图下载进度 0-1 (中央按钮进度弧; 仅 dlFileId>=0 时有效) */
  @Local dlProgress: number = 0;
  /** B3: 原图下载完成后覆盖显示的本地路径 (缩略图自动升级为原图; '' = 未下载完成) */
  @Local dlNewPath: string = '';
  /** B3: 下载进度退订函数 (settle/取消/导航/aboutToDisappear 调用, 防监听器泄漏) */
  private dlUnsub: () => void = () => {};
  /** R61: 缓冲水位订阅退订函数 (切段/关闭查看器调用; onDownloadProgress 返回的退订句柄) */
  private bufferedUnsub: () => void = () => {};
  /** R61: 已订阅的流式 fileId (-1=未订阅; 订阅切换去重, 防重复订阅/重复退订) */
  private bufferedFid: number = -1;
  /** V4 契约 2.4.2/2.5: 当前视频下载% (-1=未知/非下载态; @Local 驱动控制条『下载中 x%』) —
   *  PREFIX/STREAMING/FALLBACK 全程显示, 不再只在降级时出现 (坑 #42) */
  @Local videoDlPct: number = -1;
  /** V4: 当前视频是否下载中 (流式起播/兜底全量期间 true; 完成/本地完整 false) */
  @Local videoDownloading: boolean = false;
  /** V4: 视频下载进度订阅退订函数 (切段/关闭查看器调用, 防监听器泄漏) */
  private videoDlUnsub: () => void = () => {};
  /** B3: 中央按钮进度弧画布 (下载中挂载; 与 ChatStatsPanel 同范式字段初始化) */
  private dlCtx: CanvasRenderingContext2D = new CanvasRenderingContext2D(new RenderingContextSettings(true));
  /** B3: 图片宽高比记忆化 (curIndex → 消息媒体元数据宽高比; 与 aspectCacheKey/spoilerCacheIdx 同范式,
   *  防拖拽 60Hz 回调每帧全表扫描 History) */
  private imgAspectCacheIdx: number = -1;
  private imgAspectCacheVal: number = 1;
  /** B3: 中央下载按钮条件记忆化 (curIndex → 原图是否无本地缓存; 同范式防每帧全表扫描) */
  private dlNeedCacheIdx: number = -1;
  private dlNeedCacheVal: boolean = false;
  /** B3: 显示路径记忆化 (curIndex → 显示路径; 导航路径为缩略图但原图已缓存时自动升级为原图,
   *  避免每帧 build 全表扫描 History) */
  private dispPathCacheIdx: number = -1;
  private dispPathCacheVal: string = '';
  /** R55: 全屏大图解码 LRU 命中结果 (复用 ImageDecodeCache fileId→PixelMap 单例, R52 P2 基建;
   *  命中直接渲染 PixelMap 免 sourceSize 重新解码磁盘; undefined=未命中/不可缓存, 维持路径渲染) */
  @Local cachedPm: image.PixelMap | undefined = undefined;
  /** R55: 解码回填守卫序号 (导航/原图下载完成/组件销毁时自增, 在途 decode 完成回调按序作废,
   *  防切图瞬间旧解码结果回填串图 — 与 TGPhotoBubble.decodeSeq 同范式) */
  private decodeSeq: number = 0;
  @Local surfaceId: string = '';
  @Local videoPlaying: boolean = true;
  @Local curIndex: number = 0;
  /** M7: 已揭示的 spoiler 索引集 (键 = paths 数组索引; 整体赋新 Set 保证 @State 生效;
   *  查看器会话内保持, 组件销毁即随会话结束) */
  @Local revealedSpoilers: Set<number> = new Set<number>();
  /** spoiler 判定记忆化 (curIndex → 是否 spoiler; 经 ctl.curMediaMsg 反查 History,
   *  避免每次 build 全表扫描 — 与 aspectCache 同范式) */
  private spoilerCacheIdx: number = -1;
  private spoilerCacheVal: boolean = false;
  /** 转发面板 Sheet 开关 (ForwardPanel 由 bindSheet 窗口级承载, 覆盖在查看器 Cover 之上;
   *  契约 §2.1.A「转发目标 → bindSheet」; 系统遮罩/拖拽/关闭钮; onDisappear 复位) */
  @Local showForward: boolean = false;
  /** 图片编辑浮层开关 (PhotoEditor 覆盖在查看器之上; 编辑完成/取消后关闭) */
  @Local showEditor: boolean = false;
  /** 图片顶栏显隐 (手势树内单击切换: zoom>1 单击显隐顶栏, zoom===1 单击关查看器) */
  @Local controlsVisible: boolean = true;
  /** 视频失败态文案 (非空 = 失败卡显示: ViewerVideoControls 封面+重试; 空 = 无失败。
   *  v5: 文案 = mapPlayError 具体原因 (webm/容器/超时/默认), 由本组件生成并下行给
   *  ViewerVideoControls.failMsg 展示; toast 同文案一次性提示 (errorToastShown 防抖)) */
  @Local videoFailMsg: string = '';
  /** 播放意图代数: 每次起播/切段/重试自增, 异步回调按代数作废 (被新意图取代禁止 toast) */
  private intentGen: number = 0;
  /** R52 P1: 关闭防重入 (onWillDismiss 的 Esc/返回键与 onKeyEvent Esc 可能同帧双触发, 守卫防重复回调) */
  private closing: boolean = false;
  /** R64-1c: 视频舞台 surface 重试信号 (retryVideo 遇 surface 未就绪时自增;
   *  经 @Param retryTick 下行, ViewerVideoStage @Monitor 重起 100ms×50 兜底轮询;
   *  原 retrySurfaceId/控制器轮询迁 ViewerVideoStage) */
  @Local surfaceRetryTick: number = 0;
  /** surface 创建后是否已发起首次播放 (onSurfaceCreated 与 onLoad 双路径共用, 防重复播放) */
  private surfacePlayStarted: boolean = false;
  /** 主动 stop 防抖: nav/replayVideo 前置 stop() 引发的 Idle 被此标志消费, 不触发 Idle 自动重播 */
  private suppressIdleReplay: boolean = false;
  /** R61: 全量兜底下载在途 fileId (-1=无): 流式失败可从 startSurfacePlayback/replayVideo 双入口
   *  触发, 同文件去重防重复 toast/重复下载 (applyNav 切段/链落定时复位) */
  private fallbackFid: number = -1;
  /** Error 一次性 toast 防抖 (每次新播放尝试时复位) */
  private errorToastShown: boolean = false;
  /** P0-7: 缓冲中点暂停暂存 (Loading 态 MediaPlayer.pause() 是 no-op: 置标志, Playing 事件到达时立即暂停, 防 UI/播放失步) */
  private pendingPause: boolean = false;
  /** 未清理定时器句柄 (aboutToDisappear 统一清理, 防组件销毁后回调触达;
   *  surfaceRetryTimer 随 retrySurfaceId 迁 ViewerVideoStage, 由其 aboutToDisappear 清理) */
  private focusRetryTimer: number = -1;
  /** seek 节流: 定时器句柄 + 待生效尾值 (拖动高频回调合并 150ms 一次) */
  private seekTimer: number = -1;
  private seekPending: number = -1;
  /** 纯逻辑控制器 (S2 第三批拆分: 媒体类型判定/路径解析/格式化/缩放换算/导航计算下沉到
   *  MediaViewerController; 固定上下文构造注入, 可变的 @State 值经方法参数传入)。
   *  必须 aboutToAppear 内重建: 字段初始化时机调用方 props 尚未赋值, 此处只是空兜底 */
  private ctl: MediaViewerController = new MediaViewerController('', false, [], []);

  // 视频进度条状态
  @Local videoPos: number = 0;
  @Local videoDur: number = 0;
  /** 缓冲水位 ms (REFERENCE §3.6 缓冲条: 水位 = downloaded_prefix 映射时间; 0 = 无缓冲信息,
   *  不渲染缓冲段 — 经 updateVideoBufferedMs 由 MediaStore 任务记录折算, 仅流式项 (fileId>0) 有效) */
  @Local videoBufferedMs: number = 0;
  /** 06-3 章节标记 (当前媒体的 caption media_timestamp 实体解析; 导航/打开时 refreshChapters
   *  维护, 空数组 = 无章节; 仅视频模式解析, 图片/文档恒空) */
  @Local chapters: ChapterMark[] = [];
  /** 视频音量 0-100 (音量滑杆当前档位) */
  @Local videoVolume: number = 100;
  /** 视频静音开关 (静音时保留已记忆音量, 取消静音即恢复) */
  @Local videoMuted: boolean = false;
  /** 当前倍速档位索引: SDK PlaybackSpeed 支持的七档循环 (SPEEDS 表已下沉 MediaViewerController,
   *  经 ctl.nextSpeedIdx/speedAt 访问) */
  @Local speedIdx: number = 0;
  // ===== 06-4 胶片导航 (GroupThumbs 底部逐项缩略图条 + 视频进度条悬停帧预览) =====
  /** 逐项缩略图加载代数 (导航/打开时自增, 在途异步结果过期不落库, 与 loadSeq 同范式) */
  private filmSeq: number = 0;
  /** 逐项缩略图本地路径缓存 (索引 → 图片路径; 照片=导航路径本身, 视频=消息缩略图 thumbFileId 本地路径) */
  private filmThumbPaths: Map<number, string> = new Map<number, string>();
  /** 逐项抽帧 PixelMap 缓存 (索引 → AVImageGenerator 抽帧结果; 仅视频无消息缩略图时使用) */
  private filmThumbPms: Map<number, image.PixelMap> = new Map<number, image.PixelMap>();
  /** 胶片缩略图缓存版本号 (非 @State Map 变更后自增触发重渲, 与 rotByIndex 同范式;
   *  R64-1c: 经 @Param filmTick 下行 ViewerFilmstrip 驱动胶片条重渲) */
  @Local filmTick: number = 0;
  // R64-1c: filmScroller/filmDs 迁 ViewerFilmstrip (List/LazyForEach 随容器整体移动)
  /** 悬停预览请求代数 (onHoverEnd/切段时自增, 在途抽帧结果过期即弃) */
  private previewSeq: number = 0;
  /** 悬停预览抽帧节流定时器 (悬停移动 100ms 合并, 防高频抽帧拖慢 UI) */
  private previewTimer: number = -1;
  /** 当前展示的悬停预览帧 (下行 ViewerVideoControls.hoverFrame; undefined=无预览) */
  @Local hoverFramePm: image.PixelMap | undefined = undefined;
  /** 悬停预览时间点 (ms; -1 = 无预览; 对齐 500ms 时间桶防高频刷新) */
  @Local hoverMsShown: number = -1;
  /** 悬停预览帧缓存 (时间桶 → PixelMap; 仅当前视频有效, 切段/关闭查看器时整体释放) */
  private previewPms: Map<number, image.PixelMap> = new Map<number, image.PixelMap>();
  private progCb: PlayerProgressListener = (pos: number, dur: number) => {
    this.videoPos = pos;
    this.videoDur = dur;
  };
  /** 播放器状态变化 → 缓冲指示 (Loading 即缓冲中)。
   *  Ended/Error 同步播放按钮为 ▶: 否则 UI 停在 ⏸ 而 pause/resume 均 no-op, 视频播完即永久死锁;
   *  Error 附加一次性失败 toast (与 playVideo 失败提示一致, 防状态抖动反复弹);
   *  Idle (视频): surface 有效时自动重播, 恢复外部 stop/竞态导致的无声死锁;
   *  自身 nav/replayVideo 前置 stop 引发的 Idle 由 suppressIdleReplay 标志消费, 不误触发重播;
   *  Paused: 外部暂停 (锁屏/音频焦点抢占) 时同步播放按钮为 ▶, 防 toggle 与真实状态失步 */
  private stateCb: PlayerStateListener = (s: PlayerState, detail: string) => {
    this.buffering = s === PlayerState.Loading;
    if (s === PlayerState.Idle) {
      // 防抖: 自身主动 stop (nav/replayVideo) 引发的 Idle 被标志消费, 不自动重播
      if (this.suppressIdleReplay) {
        this.suppressIdleReplay = false;
        return;
      }
      if (this.isVideo && this.surfaceId.length > 0) {
        this.replayVideo();
      }
      return;
    }
    if (s === PlayerState.Paused) {
      // 外部暂停 (锁屏/音频焦点抢占等非本组件发起的 pause): 同步播放按钮为 ▶;
      // 否则 UI 停在 ⏸ 而 toggle 再点 pause() 是 no-op (已暂停), 按钮与真实状态失步
      this.videoPlaying = false;
      return;
    }
    if (s === PlayerState.Playing) {
      // R6: 打开期 stop 的 Idle 已不可能再迟到 — 复位一次性消费标志,
      // 后续真外部 stop (气泡让权等) 的 Idle 恢复正常自动重播
      this.suppressIdleReplay = false;
      // P0-7: 缓冲期点击的暂停此刻生效 (Loading 时 pause() no-op, 播放就绪立即暂停, 消除 UI/播放失步)
      if (this.pendingPause) {
        this.pendingPause = false;
        MediaPlayer.getInstance().pause();
      }
      return;
    }
    if (s === PlayerState.Ended) {
      this.videoPlaying = false;
      return;
    }
    if (s === PlayerState.Error) {
      // v5 契约 4.2 (坑 #62/#63/#64): Error 必须接 detail → 写 videoFailMsg 失败卡;
      // 同时拉倒 videoPlaying/buffering/videoDownloading — 否则失败卡被
      // playbackFailed && !buffering && !downloading 条件挡住, 舞台停黑
      this.videoPlaying = false;
      this.buffering = false;
      this.videoDownloading = false;
      this.videoDlPct = -1;
      this.showVideoFailure(this.mapPlayError(detail, this.resolvePlayPath(this.curFileId(), this.ctl.curPath(this.curIndex))));
    }
  };

  aboutToAppear(): void {
    this.closing = false;   // v3: 窗口根 Cover 内容随 isOpen 重建, 常驻写法下防首次 close 后锁死
    this.curMessageId = this.messageId;
    // W1: 打开查看器复位视频容器缩放 (bindContentCover 内容随开合销毁重建时 @Local 默认 1;
    // 常驻写法兜底防上次会话缩放残留)
    this.videoZoom = 1;
    this.resetVideoPan();
    // 重建控制器 (构造注入固定上下文): 字段初始化时机调用方 props 尚未赋值,
    // 此时 path/isVideo/paths/stickerFormats 才是调用方传入的真实值
    this.ctl = new MediaViewerController(this.path, this.isVideo, this.paths, this.stickerFormats);
    // R64-1c: 胶片条数据源随 paths 快照迁 ViewerFilmstrip (aboutToAppear 内 update)
    this.curIndex = this.startIndex;
    // W9 (B22): 初始项镜像同步 — 与 applyNav PC_53 段同逻辑 (captions/docNames/docSizes/docMimes
    // 与 paths 平行; 数组覆盖 startIndex 时取数组值, 否则保持 @Param 初值)。
    // 修复 startIndex>0 打开首屏 curDocName/curCaption/curDocSize/curDocMime 未从初始项取值:
    // 未下载文档显示通用「文件」、meta 行空、未下载 PDF 无「打开」按钮, 导航一次后才正确
    // (R6/R1 后 docNames 已携带真实文件名, 本缺口即暴露)。照片分支无同类镜像缺口 —
    // curMediaMsg/curIsThumb 为 ctl 按 curIndex 实时反查, 非 @Local 镜像, 首屏即正确。
    this.curCaption = this.caption;
    this.curDocName = this.docName;
    this.curDocSize = this.docSize;
    this.curDocMime = this.docMime;
    if (this.startIndex < this.captions.length) {
      this.curCaption = this.captions[this.startIndex];
    }
    if (this.startIndex < this.docNames.length) {
      this.curDocName = this.docNames[this.startIndex];
    }
    if (this.startIndex < this.docSizes.length) {
      this.curDocSize = this.docSizes[this.startIndex];
    }
    if (this.startIndex < this.docMimes.length) {
      this.curDocMime = this.docMimes[this.startIndex];
    }
    // 06-3: 打开即解析首项的章节标记 (caption media_timestamp 实体; 图片/文档/无实体恒空)
    this.refreshChapters(this.curIndex);
    // 06-4: 打开即加载胶片条当前窗口缩略图 (首项起)
    this.ensureFilmThumbs();
    // R55: 打开即解析当前大图解码缓存 (命中直接渲染 PixelMap, 免 sourceSize 磁盘解码;
    // 视频/文档模式由 ensureCachedImage 内部守卫恒摘除)
    this.ensureCachedImage();
    if (this.isVideo) {
      // 坑 #8: 打开查看器前 MediaPlayer.stop() — 交还气泡可能占用中的单例 (气泡主路径已改
      // 打开查看器, 旧占用残留仍可能持有)。
      // R6: 原假设「Idle 到达时 surfaceId 为空」不成立 — 流式分支 (B) 起播前有
      // awaitStreamPrefix 等待期, playGen 尚未前进, stop 的 Idle 守卫 (gen===playGen)
      // 放行, 而 onSurfaceCreated 已置 surfaceId → stateCb 误判"外部停止"触发
      // replayVideo 双起播链 (intentGen 前进还会丢弃在途链的失败结果 = 静默黑屏)。
      // 打开期的 Idle 一律由 suppressIdleReplay 消费; Playing 到达后复位 (真外部 stop 不受影响)
      this.suppressIdleReplay = true;
      L.info('viewer aboutToAppear video: idx=%{public}d fid=%{public}d path=%{public}s gen=%{public}d',
        this.curIndex, this.curFileId(), this.ctl.curPath(this.curIndex), MediaViewerSession.getInstance().generation);
      MediaPlayer.getInstance().stop().catch(() => {});
      MediaPlayer.getInstance().onProgress(this.progCb);
      MediaPlayer.getInstance().onStateChange(this.stateCb);
      // R61: 打开即订阅当前流式项下载进度 → 缓冲水位 (流式项 fileId>0; 已下载项自动清零)
      this.subscribeVideoBuffered(this.curFileId());
      // R65-G1b: 横版视频进查看器锁横屏满屏 (关闭/切媒体恢复)
      this.syncOrientationForMedia();
      // R64-1c: surface 就绪回调 (onSurfaceCreated handler 注入 + onLoad 兜底轮询) 迁
      // ViewerVideoStage (控制器随舞台组件持有); 就绪经 onSurfaceReady 上抛 → 本组件
      // surfaceId 回填 + startSurfacePlayback (原 aboutToAppear 内 xcController 挂 handler 同链)
    }
  }

  /** surface 就绪后发起首次播放 (onSurfaceCreated 与 onLoad 重试共用; surfacePlayStarted 幂等防抖) */
  private startSurfacePlayback(): void {
    L.info('viewer startSurfacePlayback: surfacePlayStarted=%{public}s sidLen=%{public}d',
      String(this.surfacePlayStarted), this.surfaceId.length);
    if (this.surfacePlayStarted || this.surfaceId.length === 0) {
      return;
    }
    // M7: spoiler 未揭示不启动播放 (防内容/声音泄露); 揭示后由 revealSpoiler 重入本方法
    if (this.curSpoilerBlocked()) {
      this.videoPlaying = false;
      return;
    }
    this.surfacePlayStarted = true;
    this.videoPlaying = true;
    this.errorToastShown = false;
    this.pendingPause = false;
    this.videoFailMsg = '';
    this.decisionGatePlay();
  }

  /** v3 契约 §2.3 DecisionGate: 每次起播/切段/重播/重试都走本方法 (禁止调用方自己 if 分流)。
   *  A. path 非空且文件完整 (MediaStore.isComplete(fileId) 或 fs.accessSync) → fdSrc playVideo (最快、可 seek);
   *  B. 否则 fileId>0 → 流式 playVideoStreaming, 失败/Error 必降级全量 download(priority=16,
   *  显式等待档, R8 #18 优先级翻转后数字大=高优) 完成自动 fdSrc (禁止只 toast);
   *  C. 都不行 → toast「文件不可用」+ 失败卡 (封面+重试), 禁止停在黑屏。 */
  private decisionGatePlay(): void {
    L.info('viewer decisionGatePlay: sidLen=%{public}d', this.surfaceId.length);
    if (this.surfaceId.length === 0) {
      return;   // surface 未就绪: 主路径等 onSurfaceCreated, getXComponentSurfaceId 仅 100ms×50 (5s) 兜底
    }
    const gen: number = ++this.intentGen;
    this.videoFailMsg = '';
    const idx: number = this.curIndex;
    const path: string = this.ctl.curPath(idx);
    const fid: number = this.curFileId();
    L.info('viewer decisionGatePlay: idx=%{public}d fid=%{public}d path=%{public}s complete=%{public}s',
      idx, fid, path, String(fid > 0 ? MediaStore.getInstance().isComplete(fid) : this.pathExists(path)));
    // V4 契约 2.4.2/2.5: 统一订阅当前视频下载进度 — A 分支 (本地完整) 自动清零下载态;
    // B 分支 (未下载) PREFIX/STREAMING/FALLBACK 全程显示下载% (坑 #42: 进度只在降级时出现)
    this.subscribeVideoDl(fid);
    const m = this.ctl.curMediaMsg(idx);
    const msgId: number = m !== undefined ? m.id : 0;
    const dialogId: number = m !== undefined ? m.dialogId : 0;
    // ⑦ GIF 循环: stickerFormat==='gif' 或 .gif 扩展名 → loop=true (ctl.isGifMedia 语义)
    const loop: boolean = this.ctl.isGifMedia(idx);
    if (path.length > 0 && (fid > 0 ? MediaStore.getInstance().isComplete(fid) : this.pathExists(path))) {
      // A. 本地完整 → fdSrc (已缓存 1s 出画, 可 seek; 契约 §2.3 主路径)
      // v5 契约 4.2 (坑 #61/#66): 完整标记可能是假的 (0 字节/路径失效/缓存路径已变) —
      // resolvePlayPath 取真源 (MediaStore.paths 完成时写入), pathHasBytes 拒 0 字节;
      // 假完整 → 当未完成走 B (fall through), 禁止 fdSrc 空文件 (起播即黑)
      const playPath: string = this.resolvePlayPath(fid, path);
      if (playPath.length > 0 && this.pathHasBytes(playPath)) {
        // v5 契约 4.3 (坑 #68): WebM/AVI 起播前拦截 — 明确失败卡, 不丢进 AVPlayer
        // 等 10-30s 看门狗 (unknown 不拦截, 交给 AVPlayer, 失败再失败卡)
        const kind = MediaContainer.probe(playPath);
        if (kind === 'webm' || kind === 'avi') {
          this.handlePlayResult(false, gen, playPath);
          return;
        }
        MediaPlayer.getInstance().playVideo(playPath, this.surfaceId, loop, false, msgId, dialogId)
          .then((ok: boolean) => this.handlePlayResult(ok, gen, playPath))
          .catch(() => this.handlePlayResult(false, gen, playPath));
        return;
      }
      // 假完整 (0 字节/路径失效): 落到 B 分支走未完成链
    }
    if (fid > 0) {
      // V4 契约 2.4.2 步骤 1: 点开即登记下载任务 (带真实文件名/大小 — 下载面板与查看器
      // 进度可见; download() 内部 recordTask('',0) 幂等补全, 不覆盖真实值)
      const vit = MediaViewerSession.getInstance().items[this.curIndex];
      MediaStore.getInstance().recordTask(fid,
        vit !== undefined ? (vit.fileName ?? '') : '',
        vit !== undefined ? vit.size : 0);
      // B. 未下载 → 流式 (边下边播); 失败必降级全量下载, 禁止停在 Error 只 toast
      MediaPlayer.getInstance().playVideoStreaming(fid, this.surfaceId, 0, loop, false, msgId, dialogId)
        .then((ok: boolean) => {
          this.applyVideoVolume();
          if (!ok && gen === this.intentGen) {
            this.fallbackToFullDownload(fid, idx, gen);
          }
        })
        .catch(() => {
          if (gen === this.intentGen) {
            this.fallbackToFullDownload(fid, idx, gen);
          }
        });
      return;
    }
    // C. 无本地文件且无远端引用: 失败卡 + toast, 禁止黑屏 (契约 §2.2 打开时已拦截, 此处兜底)
    this.showVideoFailure(rs('media_viewer_file_unavailable', '文件不可用'));
  }

  /** v5 契约 4.2: 所有起播入口统一结果处理 (Gate A / fallback 全量后 playVideo 共用,
   *  不要每个 then 复制一份)。
   *  ok=true → 音量回放 + 清失败态 + 消费气泡交接 seekMs (见 MediaViewerSession.consumeSeekMs);
   *  ok=false → 按最近错误 detail + 容器探测给明确失败卡文案 (坑 #61: playVideo
   *  resolve(false) 不 reject, 必须看 boolean; 坑 #62: stateCb 的 detail 别丢)。 */
  private handlePlayResult(ok: boolean, gen: number, pathForHint: string): void {
    if (gen !== this.intentGen) return;   // 被新意图取代: 禁止 toast / 状态串台
    if (ok) {
      this.applyVideoVolume();
      this.videoFailMsg = '';
      this.buffering = false;
      // v5 契约 4.1: 气泡内播 → ⛶ 交接的续播位置 (单次, consume 即清)
      const seek: number = MediaViewerSession.getInstance().consumeSeekMs();
      if (seek > 0) {
        MediaPlayer.getInstance().seek(seek);
      }
      return;
    }
    const detail: string = MediaPlayer.getInstance().getLastErrorDetail();
    this.showVideoFailure(this.mapPlayError(detail, pathForHint));
  }

  /** v5 契约 4.2/4.3: 失败文案按原因分支 (探测容器 → detail 归一 → 默认), 禁止千篇一律 */
  private mapPlayError(detail: string, path: string): string {
    const kind: string = MediaContainer.probe(path);
    if (kind === 'webm') {
      return rs('video_unsupported_webm', '当前系统不支持 WebM 视频');
    }
    if (kind === 'avi') {
      return rs('video_unsupported_container', '不支持的视频格式');
    }
    if (detail === 'opus-unsupported') {
      return rs('video_unsupported_opus', '当前系统不支持该音频编码');
    }
    if (detail === 'avplayer-start-timeout' || detail === 'avplayer-prepare-timeout'
      || detail === 'avplayer-init-timeout') {
      return rs('video_play_timeout', '播放器准备超时，请重试');
    }
    if (kind === 'unknown' && path.length > 0) {
      return rs('video_unsupported_container', '不支持的视频格式');
    }
    return rs('video_play_failed', '视频播放失败');
  }

  /** v5 契约 4.2 (坑 #66): 播真源 — 优先 MediaStore.paths 完成时写入的缓存路径
   *  (TDLib 完成时可能已改名), 不要用可能过期的 ViewerItem.path */
  private resolvePlayPath(fid: number, uiPath: string): string {
    if (fid > 0) {
      const cached: string = MediaStore.getInstance().getLocalPath(fid);
      if (cached.length > 0) {
        return cached;
      }
    }
    return uiPath;
  }

  /** v5 契约 4.2 (坑 #65): 0 字节 = 不能播 (isComplete 已拒, 此处兜底 path 直传场景) */
  private pathHasBytes(p: string): boolean {
    try {
      return fs.statSync(p).size > 0;
    } catch (e) {
      return false;
    }
  }

  /** 磁盘存在性校验 (契约 §2.3: fs.accessSync 兜底; 沙箱路径不存在/不可访问 → false) */
  private pathExists(p: string): boolean {
    if (p.length === 0) return false;
    try {
      return fs.accessSync(p);
    } catch (e) {
      return false;
    }
  }

  /** 视频失败卡 + 一次性 toast (文案按契约 §2.3 表: surface 超时 / 流式已降级 / 全量失败 /
   *  prepare 失败; 失败必须落在封面+重试舞台, 禁止只 toast 黑屏) */
  private showVideoFailure(msg: string): void {
    L.error('viewer showVideoFailure: %{public}s', msg);
    this.buffering = false;
    this.videoPlaying = false;
    this.videoFailMsg = msg;
    if (!this.errorToastShown) {
      this.errorToastShown = true;
      this.getUIContext().getPromptAction().showToast({ message: msg });
    }
  }

  /** 失败卡重试: 复位失败态 → 同一 surface 再走 Gate; surface 未就绪则重起 5s 兜底轮询
   *  (R64-1c: 轮询迁 ViewerVideoStage, 经 surfaceRetryTick 自增触发 @Monitor) */
  private retryVideo(): void {
    this.videoFailMsg = '';
    this.errorToastShown = false;
    if (this.surfaceId.length === 0) {
      this.surfaceRetryTick++;
      return;
    }
    this.videoPlaying = true;
    this.surfacePlayStarted = true;
    this.decisionGatePlay();
  }

  /** R61 (设计文档 §6.5) + v3 (契约 §2.3): 流式失败兜底链 — 全量下载 (TDLib 断点续传,
   *  已下前缀不浪费, priority=16 — R8 #18 优先级翻转后数字大=高优, 显式等待档, 见下方调用注释)
   *  → 完成自动 fdSrc 起播; 下载期间舞台显示『下载中』+
   *  缓冲转圈, toast 告知降级; 全程可取消: 关闭/切段/新意图 (gen 变化) 作废本链, 防播错段;
   *  下载失败 → 『视频下载失败』失败卡 (禁止只 toast 不降级 / 禁止黑屏)。 */
  private fallbackToFullDownload(fid: number, intentIndex: number, gen: number): void {
    L.info('viewer fallbackToFullDownload fid=%{public}d idx=%{public}d', fid, intentIndex);
    if (gen !== this.intentGen || !this.surfacePlayStarted) {
      return;   // 查看器已关闭/切段/被新意图取代
    }
    if (this.fallbackFid === fid) {
      return;   // 同文件兜底已在途 (流式失败可从多入口触发, 去重防双 toast/双下载)
    }
    this.fallbackFid = fid;
    // 下载期间维持可见状态: 播放器已停在 Idle, stateCb 把 buffering 置 false, 不显式置位则
    // 全量下载全程无可见指示 (黑屏 + 一次性 toast) — 控制条『下载中 x%』覆盖层 + 缓冲转圈
    this.buffering = true;
    // Idle 自动重播防抖: 失败流式链释放时发出的 Idle 由本标志消费, 不再发起流式重试与全量下载竞争
    this.suppressIdleReplay = true;
    this.getUIContext().getPromptAction().showToast({ message: rs('video_stream_fallback', '网络较慢, 切换为完整下载后播放') });
    const m = this.ctl.curMediaMsg(intentIndex);
    // R8 #18 优先级翻转同步 (数字大=高优, 对齐 TDLib 1-32 / 设计 §7.1 32>16>8>4>2):
    // 原 download(fid, 1) 在翻转后为最低档, 会排在头像 p2/预取 p4 之后 — 用户显式等待的
    // 降级全量必须优先于预取/后台档, 提至 p16 (与 TGPhotoBubble 原图/TGMediaInfoCard 等
    // 显式下载同档; 流式起播 p32 仍更高)
    MediaStore.getInstance().download(fid, 16).then((path: string) => {
      if (this.fallbackFid === fid) this.fallbackFid = -1;
      // V4 回归: 下载完成 → 下载态清零 (订阅完成回调为事件驱动, 兜底完成场景事件可能
      // 丢失 → 在此显式复位, 防 downloading 恒 true 挡住失败卡/残留下载指示)
      this.videoDownloading = false;
      this.videoDlPct = 100;
      // 下载期间用户切段/关闭/新意图 → 作废 (防播错段)
      if (gen !== this.intentGen || !this.surfacePlayStarted || this.curIndex !== intentIndex || this.surfaceId.length === 0) {
        return;
      }
      MediaPlayer.getInstance().playVideo(path, this.surfaceId, this.ctl.isGifMedia(intentIndex),
        false, m !== undefined ? m.id : 0, m !== undefined ? m.dialogId : 0)
        .then((ok: boolean) => {
          // v5 契约 4.2 (坑 #61): playVideo resolve(false) 不 reject — 必须看 boolean;
          // 下完再播失败 = 用户说的「下载成功了之后播放失败」, 必须出失败卡 (不能再黑)
          this.handlePlayResult(ok, gen, path);
        })
        .catch(() => {
          // 被新意图取代 (切段/关闭/新打开, gen 变): 禁止 toast (契约 §2.3 文案表)
          this.handlePlayResult(false, gen, path);
        });
    }).catch(() => {
      if (this.fallbackFid === fid) this.fallbackFid = -1;
      if (gen !== this.intentGen) return;   // 被新意图取代: 禁止 toast
      // V4 回归: 全量下载失败 → 下载态清零, 失败卡可显示 (否则 downloading 恒 true,
      // ViewerVideoControls 失败卡条件被 downloading 挡住 → 舞台停留"下载中"卡死)
      this.videoDownloading = false;
      this.videoDlPct = -1;
      // 全量兜底下载失败: 失败卡 + 「视频下载失败」(契约 §2.3 表), 不复位则缓冲转圈残留
      this.showVideoFailure(rs('video_download_failed', '视频下载失败'));
    });
  }

  /** 当前索引的 TDLib fileId (v3 契约 §2.2: 调用方约定 0 = 未提供远端引用, 走路径播放;
   *  已下载项也可能非 0 — HistoryPanel/Profile 恒填 tdFileId — 下载态判定走
   *  path/MediaStore.isComplete, 本值仅作流式/直传下载入口标记) */
  private curFileId(): number {
    if (this.curIndex >= 0 && this.curIndex < this.viewerFileIds.length) {
      return this.viewerFileIds[this.curIndex];
    }
    return 0;
  }

  /** R61: 缓冲水位折算 — downloaded_prefix_size 映射时间 (契约 §4.1-3: 只认连续前缀,
   *  不看 downloaded_size (可能有洞); 经 MediaStore 任务记录读取 (updateFile 回填,
   *  R62 ≤5Hz 节流); fid<=0 (本地全量/无流式标记) 或总大小未知 → 0 = 不渲染缓冲段) */
  private updateVideoBufferedMs(): void {
    const fid: number = this.curFileId();
    if (fid <= 0) {
      this.videoBufferedMs = 0;
      return;
    }
    let prefix: number = 0;
    let size: number = 0;
    const tasks = MediaStore.getInstance().getTasks();
    for (const t of tasks) {
      if (t.fileId === fid) {
        prefix = t.prefixSize;
        size = t.size;
        break;
      }
    }
    if (size <= 0) {
      this.videoBufferedMs = 0;
      return;
    }
    this.videoBufferedMs = this.videoDur > 0
      ? Math.floor(this.videoDur * Math.min(1, prefix / size)) : 0;
  }

  /** R61: 订阅当前流式文件下载进度 → 折算缓冲水位 (打开/切段时按当前 fileId 重订;
   *  onDownloadProgress 订阅即回推当前值且 ≤5Hz 节流, 契约 §4.5; fid<=0 退订并清零) */
  private subscribeVideoBuffered(fid: number): void {
    if (this.bufferedFid === fid) return;
    this.bufferedUnsub();
    this.bufferedUnsub = () => {};
    this.bufferedFid = fid;
    if (fid <= 0) {
      this.videoBufferedMs = 0;
      return;
    }
    this.bufferedUnsub = MediaStore.getInstance().onDownloadProgress(fid, () => {
      this.updateVideoBufferedMs();
    });
    this.updateVideoBufferedMs();
  }

  /** V4 契约 2.4.2/2.5: 订阅当前视频下载进度 → 控制条『下载中 x%』 (PREFIX/STREAMING/
   *  FALLBACK 全程; 坑 #42: 进度只在 fallback 降级时出现)。进度口径 = 广播的
   *  downloaded_prefix_size / size (MediaStore 已按契约 2.5 规则 1 只发前缀)。
   *  本地完整 (无任务/已完成) 或 fid<=0 → 退订并清零下载态。 */
  private subscribeVideoDl(fid: number): void {
    this.videoDlUnsub();
    this.videoDlUnsub = () => {};
    this.videoDlPct = -1;
    this.videoDownloading = false;
    if (fid <= 0) return;
    const tasks = MediaStore.getInstance().getTasks();
    let done: boolean = false;
    for (const t of tasks) {
      if (t.fileId === fid) {
        done = t.status === 1;
        break;
      }
    }
    if (done) return;   // 已下载完成 (A 分支 fdSrc) — 无下载态
    this.videoDownloading = true;
    this.videoDlUnsub = MediaStore.getInstance().onDownloadProgress(fid, (downloaded: number, size: number) => {
      this.videoDlPct = size > 0 ? Math.min(100, Math.floor(100 * downloaded / size)) : -1;
      // 完成 (前缀==大小) → 隐藏下载指示。热切换禁令 (坑 #46): dataSrc 播放中不换 fdSrc,
      // 本次播完、下次打开才走 fdSrc 秒开 — 这里只收 UI
      if (size > 0 && downloaded >= size) {
        this.videoDownloading = false;
      }
    });
  }

  /** 当前视频宽高比缓存 (按路径记忆: curMediaMsg 全量扫 History 消息 O(N), 进度回调 ~4次/秒
   *  触发 build 重算 → 记忆化避免每 tick 全表扫描, 蜂群回归 P2) */
  private aspectCacheKey: string = '';
  private aspectCacheVal: number = 0;

  /** 当前视频宽高比 (取媒体元数据, 缺省 16/9; 防竖屏/方形视频全屏拉伸裁切, 蜂群审计 P1) */
  private videoAspectRatio(): number {
    const p = this.ctl.curPath(this.curIndex);
    if (this.aspectCacheKey === p) return this.aspectCacheVal;
    const m = this.ctl.curMediaMsg(this.curIndex);
    const v = (m !== undefined && m.mediaWidth > 0 && m.mediaHeight > 0) ? m.mediaWidth / m.mediaHeight : 16 / 9;
    // R6-7: 钳制极端比 (元数据异常 → 舞台塌成一条线; 同 TGVideoBubble.videoAspect)
    const vc: number = Math.min(3, Math.max(0.35, v));
    this.aspectCacheKey = p;
    this.aspectCacheVal = vc;
    return vc;
  }

  /** M7: 当前媒体是否带 spoiler 标志 (从消息数据带入: 经 ctl.curMediaMsg 按路径反查 History 消息的
   *  mediaSpoiler; 非会话媒体/旧调用方无消息上下文 → false, 行为不变; ?? false 兼容解析未落地) */
  private curMediaSpoiler(): boolean {
    if (this.spoilerCacheIdx === this.curIndex) return this.spoilerCacheVal;
    const m = this.ctl.curMediaMsg(this.curIndex);
    const v: boolean = m !== undefined && (m.mediaSpoiler ?? false);
    this.spoilerCacheIdx = this.curIndex;
    this.spoilerCacheVal = v;
    return v;
  }

  /** M7: 当前媒体 spoiler 遮盖中 (带标志且本索引未揭示; 图片模糊+遮罩, 视频同时门控播放) */
  private curSpoilerBlocked(): boolean {
    return this.curMediaSpoiler() && !this.revealedSpoilers.has(this.curIndex);
  }

  /** M7: 查看器揭示 spoiler (只揭示不回退, tdesktop 语义; 视频揭示后若 surface 已就绪且未开播 → 立即开播) */
  private revealSpoiler(): void {
    const next = new Set<number>(this.revealedSpoilers);
    next.add(this.curIndex);
    this.revealedSpoilers = next;
    if (this.isVideo) {
      this.startSurfacePlayback();
    }
  }

  // ==================== B3: 中央下载/取消 + 平移 + 旋转记忆 ====================

  /** B3: 当前显示路径 — 中央下载完成后经 dlNewPath 直接覆盖; 其余情况按索引记忆化:
   *  导航路径为缩略图但原图已缓存 (如导航往返) 时自动升级显示原图, 质量不降级 */
  private curDisplayPath(): string {
    if (this.dlNewPath.length > 0) return this.dlNewPath;
    if (this.dispPathCacheIdx === this.curIndex) return this.dispPathCacheVal;
    let p: string = this.ctl.curPath(this.curIndex);
    const m = this.ctl.curMediaMsg(this.curIndex);
    if (m !== undefined && m.mediaFileRef !== undefined && m.mediaFileRef.tdFileId > 0) {
      const orig: string = MediaStore.getInstance().getLocalPath(m.mediaFileRef.tdFileId);
      if (orig.length > 0) p = orig;
    }
    this.dispPathCacheIdx = this.curIndex;
    this.dispPathCacheVal = p;
    return p;
  }

  /** B3: 当前是否显示缩略图 (显示路径 == 导航路径 且该路径为缩略图; 编辑入口判定用 —
   *  显示原图时编辑对象是原图, 应放开) */
  private curShowingThumb(): boolean {
    if (this.curDisplayPath() !== this.ctl.curPath(this.curIndex)) return false;
    return this.ctl.curIsThumb(this.curIndex);
  }

  // ==================== R55: 全屏大图解码 LRU 接线 (ImageDecodeCache 命中免解码) ====================

  /** R55: 当前显示图源对应的 TDLib fileId (ImageDecodeCache 缓存键, 内容寻址: 同 fileId 恒同内容):
   *  显示路径命中原图本地路径 → mediaFileRef.tdFileId; 命中缩略图本地路径 → thumbFileId;
   *  均不命中/无消息上下文 → 0 = 不可缓存 (维持路径渲染)。
   *  严格按显示路径匹配 (不依赖 curIsThumb): B3 原图下载完成后 curDisplayPath 已是原图路径,
   *  键随之切换为 tdFileId — 若沿用缩略图键会把缩略图解码串显到原图 */
  private currentCacheFid(): number {
    const m = this.ctl.curMediaMsg(this.curIndex);
    if (m === undefined) return 0;
    const ref = m.mediaFileRef;
    const full: number = ref !== undefined && ref !== null ? ref.tdFileId : 0;
    if (full > 0) {
      const fullPath: string = MediaStore.getInstance().getLocalPath(full);
      if (fullPath.length > 0 && fullPath === this.curDisplayPath()) return full;
    }
    if (m.thumbFileId > 0) {
      const thumbPath: string = MediaStore.getInstance().getLocalPath(m.thumbFileId);
      if (thumbPath.length > 0 && thumbPath === this.curDisplayPath()) return m.thumbFileId;
    }
    return 0;
  }

  /** R55: 命中 PixelMap 是否满足全屏解码预算 (缓存键仅 fileId 不含解码尺寸 — 聊天列表缩略图
   *  840²/头像小图可能先以同 fileId 入缓存, 尺寸不足直接全屏放大渲染会糊化, 视为未命中维持
   *  路径渲染, 质量与旧 sourceSize 2560 解码一致) */
  private async cacheHitAdequate(pm: image.PixelMap): Promise<boolean> {
    try {
      // 官方语义: PixelMap.getImageInfo() 返回解码实际尺寸 (ImageInfo.size), 异步调用;
      // 仅做尺寸判定不读取像素数据, 命中路径一次/图, 开销可忽略 (PhotoEditor 同款取尺寸范式)
      const info = await pm.getImageInfo();
      return info.size.width >= VIEWER_FULL_DECODE_MAX || info.size.height >= VIEWER_FULL_DECODE_MAX;
    } catch (e) {
      return false;   // 尺寸探测失败视为不合格, 走路径渲染 (解码结果不受影响)
    }
  }

  /** R55: 全屏大图解码 LRU 接线 — 当前显示图源查 ImageDecodeCache (fileId→PixelMap LRU 64):
   *  命中 (且尺寸满足全屏预算) 直接回填 PixelMap 渲染, 免每次打开/导航 sourceSize 重新解码磁盘;
   *  未命中异步 decode (解码尺寸 = 请求值 × 2 = 2560, 与旧 sourceSize 输出一致) 后回填,
   *  失败不缓存维持路径渲染。data:/http(s) 直链与 GIF (动画语义) 不可本地解码, 跳过。
   *  守卫: decodeSeq 在导航/原图下载完成/销毁时自增, 在途解码完成按序作废防串图。
   *  视频/文档模式无图片解码语义, 恒摘除缓存图 */
  private async ensureCachedImage(): Promise<void> {
    const seq = ++this.decodeSeq;
    if (this.isVideo || this.isDocument) {
      this.cachedPm = undefined;
      return;
    }
    const fid: number = this.currentCacheFid();
    if (fid <= 0) {
      this.cachedPm = undefined;
      return;
    }
    const cache = ImageDecodeCache.getInstance();
    const hit = cache.get(fid);
    if (hit !== undefined) {
      const ok: boolean = await this.cacheHitAdequate(hit);
      if (seq !== this.decodeSeq) return;   // 尺寸探测期间已导航/切图源: 丢弃
      this.cachedPm = ok ? hit : undefined;
      return;
    }
    const path: string = this.curDisplayPath();
    if (path.length === 0 || path.startsWith('data:') || path.startsWith('http://') ||
      path.startsWith('https://') || path.toLowerCase().endsWith('.gif')) {
      this.cachedPm = undefined;
      return;
    }
    const pm: image.PixelMap | undefined = await cache.decode(path, fid, VIEWER_CACHE_DECODE_SIZE);
    if (seq !== this.decodeSeq) return;   // 期间已导航/切图源: 丢弃旧解码结果
    this.cachedPm = pm;
  }

  /** R64-1c: imageSrc() 迁 ViewerPhotoStage (图源选择 = srcPm 命中缓存 PixelMap / 否则
   *  toFileUri(显示路径), 与调用点同语义; 本组件保留 curDisplayPath 供其余逻辑使用) */

  /** B3: 当前图片有效宽高比 (优先消息媒体元数据, 缺省 1:1; 已计入旋转: 90/270 交换宽高)。
   *  记忆化按索引缓存消息反查结果, 防拖拽 60Hz 回调每帧全表扫描 History (与 spoilerCacheIdx 同范式) */
  private curImageAspect(): number {
    if (this.imgAspectCacheIdx !== this.curIndex) {
      this.imgAspectCacheIdx = this.curIndex;
      let a = 1;
      const m = this.ctl.curMediaMsg(this.curIndex);
      if (m !== undefined && m.mediaWidth > 0 && m.mediaHeight > 0) {
        a = m.mediaWidth / m.mediaHeight;
      }
      this.imgAspectCacheVal = a;
    }
    const base: number = this.imgAspectCacheVal;
    if (this.rotation % 180 !== 0) return 1 / base;
    return base;
  }

  /** B3: 当前照片原图是否无本地缓存 (中央下载按钮显示条件; 记忆化同范式防每帧全表扫描) */
  private curNeedDownload(): boolean {
    if (this.dlNeedCacheIdx !== this.curIndex) {
      this.dlNeedCacheIdx = this.curIndex;
      let v = false;
      const m = this.ctl.curMediaMsg(this.curIndex);
      if (m !== undefined && m.mediaFileRef !== undefined && m.mediaFileRef.tdFileId > 0) {
        v = MediaStore.getInstance().getLocalPath(m.mediaFileRef.tdFileId).length === 0;
      }
      this.dlNeedCacheVal = v;
    }
    return this.dlNeedCacheVal;
  }

  /** R3 #14/#17: 当前项是否「path 空 + viewerFileIds 对应 fileId>0」的未下载直传项 —
   *  头像照片 (profile/info source, messageId=0) / 未下载文档反查不到 History 消息,
   *  中央下载按钮改按 fileId 直传 (MediaStore.download(fileId, 16) — 显式等待档, 见
   *  startDownloadOriginal; 契约 §2.2 ViewerItem 合同: path 空时 fileId 必 >0);
   *  已下载/无远端引用 → false */
  private curNeedFileIdDownload(): boolean {
    if (this.curFileId() <= 0) return false;
    return this.ctl.curPath(this.curIndex).length === 0;
  }

  /** B3: 中央下载/取消按钮可见性 (图片: 原图无缓存 或 未下载直传项; 文档: 仅未下载直传项;
   *  均须非 spoiler 遮盖且未下载完成) */
  private curShowDlButton(): boolean {
    if (this.isVideo) return false;
    if (this.dlNewPath.length > 0) return false;
    if (this.curSpoilerBlocked()) return false;   // spoiler 未揭示让位给揭示
    if (this.isDocument) {
      // R3 #14: 文档模式仅未下载项 (path 空 + fileId>0) 出中央下载钮 —
      // 已下载文档走 ViewerDocPreview 底部操作条 (打开/下载/另存为), 不出中央钮
      return this.curNeedFileIdDownload();
    }
    return this.curNeedDownload() || this.curNeedFileIdDownload();
  }

  /** B3: 中央按钮启动当前照片/文档下载 (完成后切换到原图/就绪文件显示)。
   *  R8 #18 优先级翻转同步 (数字大=高优, 设计 §7.1 32>16>8>4>2):
   *  未下载直传项 (path 空, 用户显式等待) p16 = 显式下载档, 与 TGPhotoBubble 原图/
   *  TGMediaInfoCard 同档, 优先于预取 p4 与头像 p2 — 原任务约定的 p1 在翻转后为最低档,
   *  会排在头像/预取之后 (与 fallbackToFullDownload 同因同修);
   *  消息上下文原图 p4 保持与相册开图 (AlbumBubble) 同档 (B3 既有语义, 非显式等待档)。
   *  R3 #14/#17: fid 来源双路径 — 本地路径非空时按消息上下文取原图 fileId (B3 既有,
   *  缩略图升级原图语义); 本地路径为空时无可靠消息反查 (头像/资料/未下载文档,
   *  messageId=0) → 直接取 viewerFileIds 当前项 fileId 下发 */
  private async startDownloadOriginal(): Promise<void> {
    if (this.dlFileId >= 0) return;   // 已在下载中 (按钮此时是取消态, 不会重入)
    const curPath: string = this.ctl.curPath(this.curIndex);
    let fid: number = 0;
    if (curPath.length > 0) {
      const m = this.ctl.curMediaMsg(this.curIndex);
      if (m !== undefined && m.mediaFileRef !== undefined && m.mediaFileRef.tdFileId > 0) {
        fid = m.mediaFileRef.tdFileId;
      }
    } else {
      fid = this.curFileId();
    }
    if (fid <= 0) return;
    const priority: number = curPath.length > 0 ? 4 : 16;
    this.dlFileId = fid;
    this.dlProgress = 0;
    this.dlUnsub = MediaStore.getInstance().onDownloadProgress(fid, (downloaded: number, size: number) => {
      if (this.dlFileId !== fid) return;   // 已取消/导航: 忽略陈旧进度
      this.dlProgress = size > 0 ? Math.min(1, downloaded / size) : 0;
      this.redrawDlRing();
    });
    try {
      const p: string = await MediaStore.getInstance().download(fid, priority);
      this.dlUnsub();
      if (this.dlFileId !== fid) return;   // 已取消: 不切换显示路径
      this.dlFileId = -1;
      this.dlProgress = 1;
      if (p.length > 0) {
        this.dlNewPath = p;
        // R55: 显示路径升级为原图 → 缓存键随之切换 (thumbFileId → tdFileId), 摘除旧图并重新解析
        this.cachedPm = undefined;
        this.ensureCachedImage();
        this.zoomScale = 1;
        this.resetPan();
      }
    } catch (e) {
      this.dlUnsub();
      if (this.dlFileId !== fid) return;   // 用户主动取消: 静默复位
      this.dlFileId = -1;
      this.dlProgress = 0;
      const err = e as DownloadError;
      if (err !== undefined && err !== null && err.code === DownloadErrorCode.Cancelled) return;
      this.getUIContext().getPromptAction().showToast({ message: rs('download_failed', '下载失败') });
    }
  }

  /** B3: 取消当前照片原图下载 (立即复位按钮态; 在途承诺以取消错误码 DownloadErrorCode.Cancelled
   *  落定 (R26-C7 方案 A), catch 内守卫已跳过) */
  private cancelDownloadOriginal(): void {
    if (this.dlFileId <= 0) return;
    const fid: number = this.dlFileId;
    this.dlFileId = -1;
    this.dlProgress = 0;
    MediaStore.getInstance().cancel(fid).catch(() => {
      // 取消失败忽略 (TDLib 会自然结束)
    });
  }

  /** B3: 重绘中央按钮进度弧 (底环 + 进度弧; 下载中 Canvas 挂载/进度更新时调用) */
  private redrawDlRing(): void {
    const ctx = this.dlCtx;
    const w = ctx.width;
    const h = ctx.height;
    if (w <= 0 || h <= 0) return;
    ctx.clearRect(0, 0, w, h);
    const cx = w / 2;
    const cy = h / 2;
    const r = Math.min(w, h) / 2 - 3;
    ctx.beginPath();
    ctx.fillStyle = 0x66000000;   // 半透明深色按钮底 (与 pc_overlay 风格一致)
    ctx.arc(cx, cy, r, 0, 2 * Math.PI);
    ctx.fill();
    if (this.dlProgress > 0) {
      ctx.beginPath();
      ctx.strokeStyle = 0xFFFFFFFF;
      ctx.lineWidth = 3;
      ctx.arc(cx, cy, r - 2, -Math.PI / 2, -Math.PI / 2 + 2 * Math.PI * this.dlProgress);
      ctx.stroke();
    }
  }

  /** B3: 平移复位 (缩放还原/切图/换原图时调用, 防 zoom=1 时残留偏移) */
  private resetPan(): void {
    this.panX = 0;
    this.panY = 0;
  }

  /** B3: 按当前边界重夹取平移 (缩放/旋转改变边界后调用, 防平移越界) */
  private clampCurrentPan(): void {
    const c = this.ctl.clampPan(this.panX, this.panY, this.zoomScale, this.viewW, this.viewH, this.curImageAspect());
    this.panX = c.x;
    this.panY = c.y;
  }

  // ==================== W1: 视频容器捏合缩放 (契约 §6 视频验收第 4 条 / UI 手册 §4.3) ====================

  /** W1: 视频容器缩放夹取 (1-3 范围, UI 手册 §4.3「容器 scale 1–3」; 与照片 ctl.clampZoom
   *  同模式但范围不同 — 视频仅放大不缩小, 勿低于 1 破坏 contain 基准) */
  private clampVideoZoom(s: number): number {
    return s > 3 ? 3 : (s < 1 ? 1 : s);
  }

  /** W1: 视频平移复位 (缩放还原/切段/重播时调用, 防 videoZoom=1 时残留偏移, 与照片 resetPan 同范式) */
  private resetVideoPan(): void {
    this.videoPanX = 0;
    this.videoPanY = 0;
  }

  /** W1: 按当前边界重夹取视频平移 (缩放改变边界后调用, 与照片 clampCurrentPan 同范式;
   *  clampPan 按 viewW/viewH/宽高比算 contain 盒 — 与 videoStageFit 同一数学, 直接用
   *  videoAspectRatio 作 aspect; viewW/viewH 未就绪时 clampPan 返回 (0,0), 平移保持居中) */
  private clampVideoPan(): void {
    const c = this.ctl.clampPan(this.videoPanX, this.videoPanY, this.videoZoom,
      this.viewW, this.viewH, this.videoAspectRatio());
    this.videoPanX = c.x;
    this.videoPanY = c.y;
  }

  // R64-1c: surfaceId 兜底轮询 (坑 #11) 已迁 ViewerVideoStage.startSurfaceRetry —
  // onSurfaceCreated 为主路径注入, getXComponentSurfaceId 仅作 100ms×50 (5s) 兜底;
  // 超时经 onSurfaceTimeout 上抛 → 本组件失败卡『无法创建播放画面, 请重试』

  /** 把当前音量/静音状态应用到播放器 (AVPlayer.setVolume 取值 0.0~1.0; MediaPlayer.setVolume 已实现) */
  private applyVideoVolume(): void {
    const v: number = (this.videoMuted || this.videoVolume <= 0) ? 0 : this.videoVolume / 100;
    MediaPlayer.getInstance().setVolume(v);
  }

  /** seek 节流: Slider 拖动/点击高频回调 → 合并 150ms 一次 (尾值生效), 防 AVPlayer 反复 seek 卡顿 */
  private throttledSeek(v: number): void {
    this.seekPending = v;
    if (this.seekTimer < 0) {
      this.seekTimer = setTimeout(() => {
        this.seekTimer = -1;
        if (this.seekPending >= 0) {
          const vv = this.seekPending;
          this.seekPending = -1;
          MediaPlayer.getInstance().seek(vv);
        }
      }, 150);
    }
  }

  /** 清理在途 seek 节流 (nav/replayVideo 切段重播时调用): 150ms 窗口内未生效的旧进度
   *  尾值不清会 seek 到新播放器 (旧进度落在新视频上, 进度条/播放错位) */
  private clearPendingSeek(): void {
    if (this.seekTimer >= 0) {
      clearTimeout(this.seekTimer);
      this.seekTimer = -1;
    }
    this.seekPending = -1;
  }

  // ==================== 06-3 视频章节 (caption media_timestamp 实体 → 刻度/跳章) ====================

  /** 解析当前媒体的章节标记 (tdesktop refreshTimestampDividers 同语义):
   *  - 数据面: caption 实体 type === 'media_timestamp' (TDLib textEntityTypeMediaTimestamp,
   *    tl:5701; RichText.ets 映射时落 mediaTimestamp 秒数), 数值须 > 0;
   *  - 实体须位于行首 (offset==0 或前一字符为换行): 行内链接不算章节;
   *  - label = 实体后本行余文, 去 "- " 前缀 (tdesktop 章节标题惯例, ViewerVideoControls 悬停 tooltip 消费);
   *  - 刻度位置 (ms/时长) 由 ViewerVideoControls 按 videoDur 实时计算, 此处只存毫秒。
   *  超时长的章节在渲染层过滤 (时长未知时总时长兜底 0 不渲染)。 */
  private refreshChapters(idx: number): void {
    this.chapters = [];
    if (!this.isVideo) return;
    const ents: TGMessageEntity[] = (idx >= 0 && idx < this.captionEntities.length)
      ? this.captionEntities[idx] : [];
    const cap: string = (idx >= 0 && idx < this.captions.length) ? this.captions[idx] : this.curCaption;
    if (ents.length === 0 || cap.length === 0) return;
    const marks: ChapterMark[] = [];
    for (const e of ents) {
      if (e.type !== 'media_timestamp' || e.mediaTimestamp <= 0) continue;
      if (e.offset > 0 && cap.charCodeAt(e.offset - 1) !== 10) continue; // 行首判定 (\n=10)
      let label: string = cap.substring(e.offset + e.length).split('\n')[0].trim();
      if (label.startsWith('- ')) {
        label = label.substring(2);
      } else if (label.startsWith('-')) {
        label = label.substring(1);
      }
      marks.push({ ms: e.mediaTimestamp * 1000, label: label });
    }
    // 按时间升序 (实体在 caption 中按文本顺序, 与时间序一致; 排序兜底防乱序源数据)
    marks.sort((a: ChapterMark, b: ChapterMark): number => a.ms - b.ms);
    this.chapters = marks;
  }

  /** Alt+←/→ 章节跳转 (tdesktop 语义): 上一章 = 小于当前播放位置的最大章, 下一章 = 大于的最小章;
   *  无章节/时长未知不响应 (返回 false 由调用方决定是否冒泡 — 本查看器内 Alt+←/→ 消费防误触翻页) */
  private jumpChapter(delta: number): boolean {
    if (this.chapters.length === 0 || this.videoDur <= 0) return false;
    let target: number = -1;
    if (delta < 0) {
      for (const c of this.chapters) {
        if (c.ms < this.videoPos - 50 && c.ms > target) target = c.ms;
      }
    } else {
      for (const c of this.chapters) {
        if (c.ms > this.videoPos + 50 && (target < 0 || c.ms < target)) target = c.ms;
      }
    }
    if (target > 0) {
      this.throttledSeek(target);
      return true;
    }
    return false;
  }

  // ==================== 06-4 胶片导航 (GroupThumbs 逐项缩略图通道 + 悬停帧预览) ====================

  /** 胶片条缩略图加载窗口 (当前项 ±1 增量加载, 防打开大量媒体时全量抽帧):
   *  - 照片项: 导航路径本身即本地图片, 同步落缓存;
   *  - 视频项: 优先消息缩略图 (thumbFileId → MediaStore 本地路径/下载, 与 TGVideoBubble
   *    封面同通道, priority 2), 无消息上下文/封面缺失 → AVImageGenerator 抽帧兜底 */
  private ensureFilmThumbs(): void {
    if (this.paths.length <= 1 || this.isDocument) return;
    const seq = ++this.filmSeq;
    const from = Math.max(0, this.curIndex - 1);
    const to = Math.min(this.paths.length - 1, this.curIndex + 2);
    for (let i = from; i <= to; i++) {
      if (this.filmThumbPaths.has(i) || this.filmThumbPms.has(i)) continue;
      if (!this.isVideo) {
        // 照片: 路径即图 (缩略图或原图), Image 限解码尺寸渲染
        this.filmThumbPaths.set(i, this.ctl.curPath(i));
        this.filmTick++;
        continue;
      }
      this.resolveVideoFilmThumb(i, seq);
    }
  }

  /** 视频项缩略图解析 (异步; 消息缩略图 → 兜底抽帧, 代数过期/失败静默) */
  private async resolveVideoFilmThumb(idx: number, seq: number): Promise<void> {
    const p: string = this.ctl.curPath(idx);
    const m = this.ctl.curMediaMsg(idx);
    if (m !== undefined && m.thumbFileId > 0 && m.thumbFileId !== m.mediaFileRef?.tdFileId) {
      let t: string = MediaStore.getInstance().getLocalPath(m.thumbFileId);
      if (t.length === 0) {
        try {
          t = await MediaStore.getInstance().download(m.thumbFileId, 2);
        } catch (e) {
          t = '';
        }
      }
      if (seq === this.filmSeq && t.length > 0) {
        this.filmThumbPaths.set(idx, t);
        this.filmTick++;
        return;
      }
    }
    // 无消息缩略图 (非会话媒体/下载失败): AVImageGenerator 本地抽帧兜底 (取 500ms 帧,
    // 避开头帧纯黑; 320px 宽限解码内存)
    const pm: image.PixelMap | undefined = await CoverExtractor.get().extractCover(p, 500);
    if (seq !== this.filmSeq || pm === undefined) {
      if (pm !== undefined) {
        try {
          await pm.release();
        } catch (e2) {
          // 释放失败忽略
        }
      }
      return;
    }
    this.filmThumbPms.set(idx, pm);
    this.evictFilmPms();
    this.filmTick++;
  }

  /** 抽帧缓存上限控制 (超 6 条释放非当前项, 防长会话反复导航堆积 PixelMap 内存) */
  private evictFilmPms(): void {
    while (this.filmThumbPms.size > 6) {
      let evict: number = -1;
      for (const k of this.filmThumbPms.keys()) {
        if (k !== this.curIndex) {
          evict = k;
          break;
        }
      }
      if (evict < 0) break;
      const pm = this.filmThumbPms.get(evict);
      if (pm !== undefined) {
        pm.release().catch(() => {
          // 释放失败忽略
        });
      }
      this.filmThumbPms.delete(evict);
    }
  }

  /** 胶片项缩略图路径 (无则空串; build 内取用, 与 filmThumbPm 同供 @Builder 双调) */
  private filmThumbPath(idx: number): string {
    const p = this.filmThumbPaths.get(idx);
    return p !== undefined ? p : '';
  }

  /** 胶片项抽帧 PixelMap (无则 undefined; @Builder 内判空后 Image 直接渲染) */
  private filmThumbPm(idx: number): image.PixelMap | undefined {
    return this.filmThumbPms.get(idx);
  }

  /** 06-4: 进度条悬停帧预览 — 悬停位置 → 500ms 时间桶 → 抽帧 (100ms 节流; 同桶缓存复用;
   *  GIF 循环动画无预览语义, 直接忽略) */
  private onHoverSeek(ms: number): void {
    if (this.videoDur <= 0 || this.ctl.isGifMedia(this.curIndex)) return;
    const bucket: number = Math.floor(Math.max(0, ms) / 500) * 500;
    if (bucket > this.videoDur) return;
    this.hoverMsShown = bucket;
    const cached = this.previewPms.get(bucket);
    if (cached !== undefined) {
      this.hoverFramePm = cached;
      return;
    }
    const seq = ++this.previewSeq;
    if (this.previewTimer >= 0) {
      clearTimeout(this.previewTimer);
    }
    this.previewTimer = setTimeout(() => {
      this.previewTimer = -1;
      this.fetchPreviewFrame(bucket, seq);
    }, 100);
  }

  /** 悬停帧异步抽取 (代数过期/失败: 丢弃并释放, 保持旧预览不闪断) */
  private async fetchPreviewFrame(bucket: number, seq: number): Promise<void> {
    const path: string = this.ctl.curPath(this.curIndex);
    const pm: image.PixelMap | undefined = await CoverExtractor.get().extractCover(path, bucket);
    if (seq !== this.previewSeq || pm === undefined) {
      if (pm !== undefined) {
        try {
          await pm.release();
        } catch (e2) {
          // 释放失败忽略
        }
      }
      return;
    }
    this.previewPms.set(bucket, pm);
    // 缓存上限 6 桶, 淘汰最旧 (Map 迭代序 = 插入序)
    while (this.previewPms.size > 6) {
      let first: number = -1;
      for (const k of this.previewPms.keys()) {
        first = k;
        break;
      }
      if (first < 0) break;
      const old = this.previewPms.get(first);
      if (old !== undefined) {
        try {
          await old.release();
        } catch (e3) {
          // 释放失败忽略
        }
      }
      this.previewPms.delete(first);
    }
    this.hoverFramePm = pm;
  }

  /** 悬停结束: 清展示帧与时间点 (缓存保留, 重新悬停同桶免抽帧) */
  private onHoverEnd(): void {
    this.previewSeq++;
    this.hoverMsShown = -1;
    this.hoverFramePm = undefined;
  }

  /** 悬停预览缓存整体失效 (切段/关闭查看器: 释放全部 PixelMap + 在途请求过期) */
  private clearPreviewCache(): void {
    this.previewSeq++;
    this.hoverMsShown = -1;
    this.hoverFramePm = undefined;
    if (this.previewTimer >= 0) {
      clearTimeout(this.previewTimer);
      this.previewTimer = -1;
    }
    for (const pm of this.previewPms.values()) {
      pm.release().catch(() => {
        // 释放失败忽略
      });
    }
    this.previewPms.clear();
  }

  /** 胶片条点击跳转 (与 ←/→ 导航同一 applyNav 链路, 目标即当前项/越界跳过) */
  private jumpTo(idx: number): void {
    if (idx === this.curIndex || idx < 0 || idx >= this.paths.length) return;
    this.applyNav(idx);
  }

  // R64-1c: scrollFilmToCurrent (06-4 导航后当前项滚入视野) 迁 ViewerFilmstrip —
  // curIndex 经 @Param 下行, 子组件 @Monitor('curIndex') 触发 (applyNav 内原同步调用等价)

  // ==================== 文档预览 + 查看器菜单 (转发/删除) ====================

  /** 打开转发面板 (ForwardPanel Sheet, fromChatId/messageIds 与 HistoryPanel 同款;
   *  $$ 双向绑定弹 Sheet — 系统遮罩点击/下滑/关闭钮/返回键均收起, onDisappear 复位) */
  private openForward(): void {
    // chatId 群/频道可为负, 仅拦 0 (会话未打开)
    if (this.chatId === 0 || this.curMessageId <= 0) return;
    this.showForward = true;
  }

  /** 转发面板 Sheet 形态 (契约 §2.1.A): 手机 LARGE 全屏 (P2 评估: ForwardPanel 卡片高 560/
   *  上限 85%, 固定内容区最坏 ~450vp 超 MEDIUM (~50% 屏高) 裁底 → 改 LARGE 全量容纳);
   *  平板/2in1 CENTER 固定宽 400vp (契约 360-420vp 区间; ForwardPanel 卡片 maxWidth 400 恰好铺满);
   *  showClose/dragBar true; onDisappear 复位开关 + 焦点收回 (契约 §3 #10 / 坑 #12);
   *  deviceInfo 读取防御 (惯例同 DialogsScreen.folderManagerSheetOptions): 异常回退手机形态 */
  private forwardSheetOptions(): SheetOptions {
    let isPhone: boolean = true;
    try {
      isPhone = deviceInfo.deviceType === 'phone';
    } catch (e) {
      // 读取失败 (异常环境): 回退手机形态 (detents 底部弹, 全形态可用)
    }
    if (isPhone) {
      return {
        detents: [SheetSize.LARGE],
        showClose: true,
        dragBar: true,
        onDisappear: (): void => {
          this.showForward = false;
          this.refocusRoot();
        },
      };
    }
    return {
      preferType: SheetType.CENTER,
      width: 400,
      height: 620,
      showClose: true,
      dragBar: true,
      onDisappear: (): void => {
        this.showForward = false;
        this.refocusRoot();
      },
    };
  }

  /** 转发面板 Sheet 内容 (R64-1c: 内容迁 ViewerForwardSheet — Column 居中 + ForwardPanel
   *  实例化; 本 thin builder 保留以承载 bindSheet 的 CustomBuilder: bindSheet 必须挂宿主
   *  组件成员 @Builder, 数据 (chatId/curMessageId) 与关闭回调在此下行;
   *  每次打开随 Sheet 重建实例, 转发相关 @Local 随卸载重置 — 二次打开无残留 (坑 #10)) */
  @Builder
  forwardSheetBuilder() {
    ViewerForwardSheet({
      chatId: this.chatId,
      messageId: this.curMessageId,
      onClose: () => { this.showForward = false; this.refocusRoot(); }
    })
  }

  /** 删除当前消息 (确认对话框: 撤回/仅本端二选一, 与消息菜单一致;
   *  删除后关闭查看器并回调 onDeleted 刷新所属列表; 服务端 updateDeleteMessages 回灌自动刷新本地列表) */
  private confirmDelete(): void {
    // chatId 群/频道可为负, 仅拦 0 (会话未打开)
    if (this.chatId === 0 || this.curMessageId <= 0) {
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
        // 仅本端: 失败同样不关闭查看器 (否则用户感知"删了"实际没删)
        try {
          await TDLibService.getInstance().deleteMessages(this.chatId, [this.curMessageId], false);
          this.afterDelete();
        } catch (e) {
          this.getUIContext().getPromptAction().showToast({ message: rs('delete_failed', '删除失败') });
        }
      } else if (res.index === 2) {
        try {
          await TDLibService.getInstance().deleteMessages(this.chatId, [this.curMessageId], true);
          this.afterDelete();
        } catch (e) {
          // 撤回失败: 保持查看器打开, 用户可重试 (原实现失败后仍关闭, 造成"删了实际没删"的错觉)
          this.getUIContext().getPromptAction().showToast({ message: rs('revoke_failed', '撤回失败, 消息可能已超时或无权限') });
        }
      }
    });
  }

  /** 删除完成收尾 (关闭查看器 + 通知调用方刷新) */
  private afterDelete(): void {
    this.closeViewer();
    this.onDeleted();
  }

  /** 查看器右键菜单 (转发/删除; 右键或长按弹出, 图片/视频/文档通用。
   *  R64-1c: 分支判定与菜单项迁 ViewerContextMenu — 本 thin builder 保留以承载
   *  bindContextMenu 的 CustomBuilder (必须为宿主组件成员 @Builder);
   *  举报目标 (curReportFileId) 与消息上下文在菜单弹出时按当前状态下行;
   *  无消息上下文 (如头像照片查看器) 时子组件 if 分支不渲染 → 空菜单, 防死项;
   *  39-4: 头像照片举报上下文 (reportPhotoChatId 且 逐项 reportPhotoFileIds 当前项/固定
   *  reportPhotoFileId 非零) 存在时优先显示「举报照片」) */
  @Builder
  viewerCtxMenu() {
    ViewerContextMenu({
      reportPhotoChatId: this.reportPhotoChatId,
      reportFileId: this.curReportFileId(),
      chatId: this.chatId,
      messageId: this.curMessageId,
      onForward: () => { this.openForward(); },
      onDelete: () => { this.confirmDelete(); },
      onReport: () => { this.reportChatPhotoAction(); }
    })
  }

  /** 当前照片的举报 file.id (逐项数组优先, 回退固定参数; 头像照片查看器导航后举报目标
   *  与当前显示照片一致 — reportChatPhoto 语义 file_id 须为被报照片本身) */
  private curReportFileId(): number {
    if (this.curIndex >= 0 && this.curIndex < this.reportPhotoFileIds.length) {
      return this.reportPhotoFileIds[this.curIndex];
    }
    return this.reportPhotoFileId;
  }

  /** 头像照片举报 (reportChatPhoto td_api.h:56525-56547: chat_id/file_id/reason(ReportReason
   *  对象)/text → ok; 39-9 载荷形态注意: reason 为对象而非选项 id, 非四态分派流程。
   *  原因选单四档 (垃圾/色情/暴力/版权), 返回 ok 直接 toast) */
  private reportChatPhotoAction(): void {
    const ui: UIContext = this.getUIContext();
    ui.getPromptAction().showActionMenu({
      title: rs('report_photo', '举报照片'),
      buttons: [
        { text: rs('report_reason_spam', '垃圾信息'), color: $r('app.color.pc_text') },
        { text: rs('report_reason_porn', '色情内容'), color: $r('app.color.pc_text') },
        { text: rs('report_reason_violence', '暴力'), color: $r('app.color.pc_text') },
        { text: rs('report_reason_copyright', '版权'), color: $r('app.color.pc_text') },
        { text: rs('cancel', '取消'), color: $r('app.color.pc_text_secondary') },
      ],
    }).then(async (res: promptAction.ActionMenuSuccessResponse) => {
      const REASONS: string[] = ['reportReasonSpam', 'reportReasonPornography', 'reportReasonViolence', 'reportReasonCopyright'];
      if (res.index < 0 || res.index >= REASONS.length) return;
      try {
        // TDLib reportReason* 载荷 (对象字面量直接匹配封装 Record<string, Object|null> 参数);
        // R56 C16 收敛至 reportChatPhoto 封装 (原直发 send 自拼载荷)
        const reason: Record<string, Object | null> = { '@type': REASONS[res.index] };
        await TDLibService.getInstance().reportChatPhoto(
          this.reportPhotoChatId, this.curReportFileId(), reason);
        ui.getPromptAction().showToast({ message: rs('reported', '已举报') });
      } catch (e) {
        ui.getPromptAction().showToast({ message: rs('report_failed', '举报失败') });
      }
    }).catch(() => {});
  }

  /** 保存当前媒体: 图片/视频优先存系统相册 (FileSaver.saveToGallery — showAssetsCreationDialog
   *  免权限弹窗; v5 三态: saved=已保存 / cancel=用户拒绝 (已 toast『已取消保存』, 不降级) /
   *  fail=系统或格式失败 → 降级 saveToDownloads 真路径 toast);
   *  文档走原保存链 (Download/TG → Picker)。
   *  结果 toast 均由 FileSaver 自弹 (真子目录 userVisibleDir, v5 坑 #80) — 本处不再重复,
   *  防双 toast (旧实现再弹一条含 /storage/Users/currentUser 原始全路径)。 */
  private async saveCurrentMedia(): Promise<void> {
    // 图片/视频查看器: 相册优先; 用户取消不降级 (v5 坑 #86); 媒体库失败降级 saveToDownloads
    if (!this.isDocument) {
      const r = await FileSaver.saveToGallery(this.curDisplayPath());
      if (r === 'saved' || r === 'cancel') return;
    }
    await FileSaver.saveToDownloads(this.curDisplayPath(),
      this.ctl.saveTargetName(this.isDocument, this.curDocName, this.curIndex));
  }

  /** 打开图片编辑器 (缩略图禁用: 编辑对象应是原图, 缩略图裁剪/旋转会放大糊化;
   *  B3: 中央下载完成/原图已缓存时显示的是原图, 编辑入口同步放开; 控制条侧 editDisabled 已禁用按钮, 此处守卫兜底) */
  private openEditor(): void {
    if (this.curShowingThumb()) {
      this.getUIContext().getPromptAction().showToast({ message: rs('viewer_thumb_no_edit', '缩略图不可编辑') });
      return;
    }
    this.showEditor = true;
  }

  /** 编辑完成回调: 保存到下载目录 + toast; 有消息上下文时直调 editMessageMedia 回传。
   *  R56 C5: 收敛至 editMessageMediaReplace 封装 (photo 走 preprocessPhoto EXIF 归一 +
   *  大图压缩 + 宽高探测, caption/spoiler 透传; 原自拼 editMessageMedia 载荷三份重复之一,
   *  与 History 媒体 caption 编辑同源收敛);
   *  回传失败不阻断保存结果, 仅 toast 提示; 服务端 updateMessageContent 回灌刷新本地消息, 需真机验证 */
  private async onEditDone(path: string): Promise<void> {
    // v5 契约 4.4: 结果 toast 由 FileSaver 自弹 (真子目录) — 不重复 toast
    // (旧实现再弹一条含 /storage/Users/currentUser 原始全路径, 双 toast + 路径不可念)
    await FileSaver.saveToDownloads(path);
    // chatId 群/频道可为负, 仅拦 0 (与 openForward/confirmDelete 守卫同源)
    if (this.chatId === 0 || this.curMessageId <= 0) {
      return;
    }
    try {
      // 保留原 caption (空 caption 会清空原文案); spoiler 取原消息 mediaSpoiler
      // (R52 P2: 原硬编码 false 会把带 spoiler 消息经编辑回传后标志清除)
      await TDLibService.getInstance().editMessageMediaReplace(this.chatId, this.curMessageId, 1,
        path, this.curCaption, this.curMediaSpoiler());
      this.getUIContext().getPromptAction().showToast({ message: rs('viewer_msg_updated', '已更新消息') });
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: rs('viewer_msg_update_failed', '更新消息失败') });
    }
  }

  /** 复制图片到系统剪贴板 (读本地文件 → PixelMap → pasteboard image 记录)。
   *  失败 toast 兜底, 不阻塞查看器。 */
  private async copyImage(): Promise<void> {
    const path: string = this.curDisplayPath();
    if (path.length === 0) {
      this.getUIContext().getPromptAction().showToast({ message: rs('copy_failed', '复制失败') });
      return;
    }
    try {
      // 经平台层 ImageUtil 全尺寸解码 PixelMap (剪贴板复制用; ImageSource 由 ImageUtil 内部
      // release, PixelMap 移交系统剪贴板持有, 应用侧不释放 — 与 StickerPanel.copyStaticImage 同款)
      const pm = await ImageUtil.get().createPixelMapForCopy(path);
      if (pm === undefined) {
        this.getUIContext().getPromptAction().showToast({ message: rs('copy_failed', '复制失败') });
        return;
      }
      // pasteboard: 官方语义 — createData(MIMETYPE_PIXELMAP, pm) 构造图片剪贴板记录 → setData
      // 异步写入系统剪贴板; PixelMap 记录移交系统持有, 应用侧不释放
      const data = pasteboard.createData(pasteboard.MIMETYPE_PIXELMAP, pm);
      await pasteboard.getSystemPasteboard().setData(data);
      this.getUIContext().getPromptAction().showToast({ message: rs('viewer_copied_image', '已复制图片') });
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: rs('copy_failed', '复制失败') });
    }
  }

  /** 复制视频当前帧到系统剪贴板。
   *  视频渲染在 XComponent surface, 组件截图 (componentSnapshot) 对 surface 内容不可用
   *  (官方文档: XComponent/Video 场景不建议组件截图), 改用官方推荐 ImageUtil.captureSurface(surfaceId)
   *  直接抓取 surface 当前帧 → PixelMap → pasteboard image 记录;
   *  surface 未就绪/抓帧失败 → 降级 toast『暂不支持视频帧复制』, 不阻塞播放。 */
  private async copyVideoFrame(): Promise<void> {
    const sid: string = this.surfaceId;
    if (sid.length === 0) {
      this.getUIContext().getPromptAction().showToast({ message: rs('viewer_video_frame_copy_ns', '暂不支持视频帧复制') });
      return;
    }
    let pm: image.PixelMap | undefined = undefined;
    try {
      pm = await ImageUtil.get().captureSurface(sid);
      const data = pasteboard.createData(pasteboard.MIMETYPE_PIXELMAP, pm);
      await pasteboard.getSystemPasteboard().setData(data);
      pm = undefined; // 已移交系统剪贴板持有, 不再释放 (与 copyImage 同约定)
      this.getUIContext().getPromptAction().showToast({ message: rs('viewer_copied_video_frame', '已复制视频帧') });
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: rs('viewer_video_frame_copy_ns', '暂不支持视频帧复制') });
    } finally {
      // 仅失败路径在此释放 (成功路径 pm 已置 undefined)
      if (pm !== undefined) {
        try {
          await pm.release();
        } catch (e) {
          // 释放失败忽略
        }
      }
    }
  }

  /** 重新向根节点请求键盘焦点 (编辑/转发浮层关闭后, 焦点可能落在被销毁的浮层组件上,
   *  不收回则 ←/→/Esc 冒泡到 MainWindow, Esc 会直接退出应用) */
  private refocusRoot(): void {
    try {
      this.getUIContext().getFocusController().requestFocus('mediaViewerRoot');
    } catch (e) {
      // 请求失败忽略 (点击查看器内容区亦可获焦)
    }
  }

  /** 单击 (坑 #16, 手势树内 Tap count:1): zoom===1 → 关查看器; zoom>1 → 显隐顶栏 (不关) */
  private onSingleTap(): void {
    if (this.zoomScale <= 1) {
      this.closeViewer();
    } else {
      this.controlsVisible = !this.controlsVisible;
    }
  }

  /** 双击 (坑 #15): zoom===1 → 以双击点为中心放大到 2.5 (点哪放大到哪); 否则 → 1 并清 pan */
  private onDoubleTap(event: GestureEvent): void {
    if (this.zoomScale > 1) {
      this.zoomScale = 1;
      this.resetPan();
      return;
    }
    const f: FingerInfo | undefined = event.fingerList.length > 0 ? event.fingerList[0] : undefined;
    const tx: number = f !== undefined ? f.localX : this.viewW / 2;
    const ty: number = f !== undefined ? f.localY : this.viewH / 2;
    const z: number = 2.5;
    this.zoomScale = z;
    // 以双击点为缩放中心: 平移补偿使该点保持原位 (C=视口中心, pan=(1-z)×(tap-C)), 再按图边界夹取
    this.panX = (1 - z) * (tx - this.viewW / 2);
    this.panY = (1 - z) * (ty - this.viewH / 2);
    this.clampCurrentPan();
  }

  /** 查看器统一关闭出口 (v3 契约 §2.2): 通知宿主经 MediaViewerSession.close 收起窗口根 Cover;
   *  所有 onClose 触发点 (按钮/Esc/删除/PiP/单击) 一律走本方法; closing 防同帧双触发 */
  private closeViewer(): void {
    if (this.closing) return;
    this.closing = true;
    this.onClose();
  }

  /** 查看器键盘快捷键 (←/→ 翻页, Esc 关闭, Ctrl+S 保存, Ctrl+0 还原缩放, Ctrl+C 复制图片/视频帧, Alt+Enter 全屏切换)。
   *  返回 true 表示已消费, 阻止冒泡到 MainWindow 全局快捷键。 */
  private onViewerKey(event: KeyEvent): boolean {
    const code: number = event.keyCode;
    if (event.type === KeyType.Down) {
      this.keyMods.add(code);
    } else if (event.type === KeyType.Up) {
      this.keyMods.delete(code);
      return false;
    } else {
      return false;
    }
    const ctrl: boolean = this.keyMods.has(2072) || this.keyMods.has(2073); // CtrlLeft/CtrlRight
    // Alt 修饰判定 (AltLeft=2045 / AltRight=2046), 供 Alt+Enter 全屏切换 (与 MainWindow 同写法)
    const alt: boolean = this.keyMods.has(2045) || this.keyMods.has(2046);
    // 编辑浮层打开时查看器快捷键失效 (Esc 例外: 交给下方 Esc 分支关闭浮层) —
    // 防 ←/→/Space 导航使编辑对象与查看器显示错位
    if (this.showEditor && code !== 2070) {
      return true;
    }
    if (ctrl && code === 2035) { // Ctrl+S: 保存当前媒体 (文档带原始文件名)
      this.saveCurrentMedia();
      return true;
    }
    if (ctrl && code === 2000) { // Ctrl+0: 还原缩放 1.0 (图片 zoomScale; 文档经 docResetTick 自增 → ViewerDocPreview @Monitor('docResetTick') 复位 docZoomPct 100)
      this.zoomScale = 1;
      this.resetPan();   // B3: 还原缩放同步复位平移
      if (this.isVideo) {
        // W1: 视频容器缩放同步还原 (Ctrl+0 统一还原语义)
        this.videoZoom = 1;
        this.resetVideoPan();
      }
      this.docResetTick++;
      return true;
    }
    if (ctrl && code === 2019) { // Ctrl+C: 复制图片/视频帧 (KEYCODE_C=2019; 图片走 copyImage, 视频走 copyVideoFrame, 文档无复制语义)
      if (this.isVideo) {
        this.copyVideoFrame();
      } else if (!this.isDocument) {
        this.copyImage();
      }
      return true;
    }
    // 06-3: Alt+←/→ 上一章/下一章 (tdesktop 章节时间戳跳章; 须先于普通 ←/→ 翻页分支判定;
    // 无章节时返回 false 交后续分支 — Alt+←/→ 不误触翻页/冒泡)
    if (alt && (code === 2014 || code === 2015)) { // ←=2014, →=2015
      if (this.jumpChapter(code === 2014 ? -1 : 1)) {
        return true;
      }
    }
    if (code === 2014) { // ←: 上一张 (首张边界 nav 内停止, 事件仍消费不冒泡)
      this.nav(-1);
      return true;
    }
    if (code === 2015) { // →: 下一张 (末张边界 nav 内停止, 事件仍消费不冒泡)
      this.nav(1);
      return true;
    }
    if (code === 2059) { // Space: 视频播放/暂停; 图片下一张 (tdesktop 语义)
      this.togglePlayPause();
      return true;
    }
    if (code === 2070) { // Esc: 关闭查看器 (编辑浮层打开时先关浮层, 防误关整个查看器)
      if (this.showEditor) {
        this.showEditor = false;
      } else {
        this.closeViewer();
      }
      return true;
    }
    if (alt && code === 2054) { // Alt+Enter: 全屏/退出全屏切换
      // 查看器本身已是全窗遮罩, Alt+Enter 切换的是"窗口级"全屏 (应用主窗口
      // setWindowLayoutFullScreen), 使查看器真正覆盖系统状态栏/任务栏区域 (与桌面端语义一致);
      // 先翻转语义状态 (即时反馈), getLastWindow/窗口设置失败时回滚 — 防 UI 显示已全屏而实际未生效
      this.fullscreen = !this.fullscreen;
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      window.getLastWindow(ctx).then((win: window.Window) => {
        win.setWindowLayoutFullScreen(this.fullscreen).catch(() => {
          this.fullscreen = !this.fullscreen;
        });
      }).catch(() => {
        // 取窗口失败 (早期/异常环境): 回滚, 下次按 Alt+Enter 重试
        this.fullscreen = !this.fullscreen;
      });
      return true;
    }
    return false;
  }

  private nav(delta: number): void {
    if (this.paths.length <= 1) return;
    // 首/末张边界停止 (PC 不环绕: 首张禁 ‹, 末张禁 ›; 键盘 ←/→ 在边界同样不响应)
    const idx = this.ctl.navTargetIndex(this.curIndex, delta, this.paths.length);
    if (idx < 0) return;
    this.applyNav(idx);
  }

  /** 应用导航到指定索引 (nav 与胶片条 jumpTo 共用; 含旋转记忆/下载态复位/上下文同步/视频切段全链路) */
  private applyNav(idx: number): void {
    const oldIdx: number = this.curIndex;
    this.curIndex = idx;
    // R3 #11: 内部导航回写真源 — MainWindow.mediaViewerBuilder 按 session.index 派生
    // @Param (path/isVideo/startIndex/caption/messageId), 不写则 builder 重跑时回到旧项,
    // 显示与 items[session.index] 脱节。直接赋值而非 session.nav(dir): 后者自带越界守卫,
    // 本方法已按 paths.length 越界守卫且语义等价; 该 @Trace 变更仅触发 builder 重跑刷新
    // @Param, 不重入本方法, 无循环
    MediaViewerSession.getInstance().index = idx;
    // v5 契约 4.5 (坑 #76): 左右滑相册/视频也要换 PlaySlot — 焦点跟随当前条目
    // (否则 PlaySlot 仍停在打开时那一条的 fileId, 大下载不换档)
    MediaStore.getInstance().setPlayFocus(this.curFileId());
    // R65-G1b: 切媒体重估窗口方向 (横版视频锁横屏; 切到竖版视频/图片立即恢复)
    this.syncOrientationForMedia();
    // B3: 旋转 per-photo 记忆 — 切换前保存当前照片角度, 切换后恢复目标照片角度 (会话内往返不串角度)
    if (oldIdx !== idx) {
      this.rotByIndex.set(oldIdx, this.rotation);
      this.rotation = this.rotByIndex.get(idx) ?? 0;
    }
    // B3: 导航切图复位中央下载态 (在途下载由 fid 守卫继续, 完成/失败不串到新图;
    // 下载未完成的照片导航回来时按钮恢复下载态, 已完成则因本地已缓存自动隐藏;
    // dlNewPath 一并清空 — 原图覆盖仅对下载时所在照片有效, 防止串到新图显示)
    this.dlFileId = -1;
    this.dlProgress = 0;
    this.dlNewPath = '';
    // B3: 失效显示路径/下载判定记忆化缓存 — 导航可能发生在原图下载完成之后, 单槽缓存仍持有
    // 下载前的缩略图/未缓存判定; 若不失效, 导航往返同一索引会命中陈旧缓存: 显示降级为缩略图
    // + 原图已缓存仍显示幽灵下载按钮。置 -1 强制下次 build 重新反查 (一次扫描/次, 非每帧)
    this.dispPathCacheIdx = -1;
    this.dlNeedCacheIdx = -1;
    this.dlUnsub();
    this.dlUnsub = () => {};
    // P0-6: 转发/删除目标随导航同步 — messageId 按当前媒体更新 (msgIds 与 paths 平行, 调用方按消息填充;
    // chatId 会话内恒定无需逐项同步); 调用方未提供逐项上下文时归零禁用转发/删除, 防误删他条
    if (idx < this.msgIds.length && this.msgIds[idx] > 0) {
      this.curMessageId = this.msgIds[idx];
    } else {
      this.curMessageId = 0;
    }
    // PC_53: caption/文档信息随导航同步 (captions/docNames/docSizes/docMimes 与 paths 平行;
    // 调用方未提供对应数组时保持原值, 与旧行为一致)
    if (idx < this.captions.length) {
      this.curCaption = this.captions[idx];
    }
    // 06-3: 章节标记随导航同步 (captionEntities 与 paths 平行; 调用方未提供时保持空章节)
    this.refreshChapters(idx);
    if (idx < this.docNames.length) {
      this.curDocName = this.docNames[idx];
    }
    if (idx < this.docSizes.length) {
      this.curDocSize = this.docSizes[idx];
    }
    if (idx < this.docMimes.length) {
      this.curDocMime = this.docMimes[idx];
    }
    if (this.isVideo) {
      // 视频切换 (契约 §2.3 / UI 手册 §4.3): 停止旧播放 → 复位 → 同一 surface 再走 DecisionGate
      // (不重建 XComponent, 除非 generation 变); 前置防抖标志: 本次主动 stop 引发的 Idle 被消费,
      // 不触发 Idle 自动重播 (随后 Gate 显式 play)
      this.suppressIdleReplay = true;
      // W1: 切段复位视频容器缩放 (suppressIdleReplay 同域 — 缩放/平移残留不串到下一段)
      this.videoZoom = 1;
      this.resetVideoPan();
      this.fallbackFid = -1;   // 切段作废在途全量兜底 (下载完成回程经 gen/curIndex 守卫丢弃, 防旧段兜底串播)
      this.pendingPause = false;
      this.clearPendingSeek();  // 切段丢弃在途 seek 尾值 (防旧进度 seek 到新播放器)
      MediaPlayer.getInstance().stop().catch(() => {});
      this.videoPos = 0;
      this.videoDur = 0;
      this.videoBufferedMs = 0;
      this.buffering = false;
      this.videoPlaying = true;
      this.errorToastShown = false;
      this.videoFailMsg = '';
      // R61: 切段重订缓冲水位订阅 (新流式项下载进度 → 缓冲条; 非流式项自动退订清零)
      this.subscribeVideoBuffered(this.curFileId());
      // V4: 切段重订下载%订阅 (新段进度; 决策链内 recordTask 已登记新段任务)
      this.subscribeVideoDl(this.curFileId());
      if (this.surfaceId.length > 0) {
        if (this.curSpoilerBlocked()) {
          // M7: 导航到 spoiler 未揭示项不播放 (surfacePlayStarted 复位, 揭示后经 revealSpoiler 开播)
          this.surfacePlayStarted = false;
          this.videoPlaying = false;
        } else {
          this.surfacePlayStarted = true;
          this.decisionGatePlay();
        }
      }
    } else {
      this.zoomScale = 1;
      this.resetPan();   // B3: 切图还原缩放同步复位平移
      // R55: 切图摘除旧图缓存结果并重新解析 (ensureCachedImage 首行自增 decodeSeq,
      // 在途旧解码按序作废, 防新图就绪瞬间旧图 PixelMap 串显)
      this.cachedPm = undefined;
      this.ensureCachedImage();
    }
    // 06-4: 胶片条增量加载当前窗口 (悬停预览缓存随切段整体失效; 当前项滚入视野由
    // ViewerFilmstrip @Monitor('curIndex') 负责 — 原同步调用 scrollFilmToCurrent 等价)
    this.clearPreviewCache();
    this.ensureFilmThumbs();
  }

  /** 重播: 播完/出错/Idle 后从头再播。Ended/Idle 态下 pause/resume 均 no-op, 需重建播放器 (stop + playVideo)。 */
  private replayVideo(): void {
    const mp = MediaPlayer.getInstance();
    if (this.surfaceId.length === 0) {
      // surface 未就绪 (首帧回调未到/5s 兜底已超时): 不能重建播放器; 停在暂停态,
      // surface 就绪后由 startSurfacePlayback 自动开播 (防 "播放中" 死锁空转, 蜂群审计 P1)
      this.videoPlaying = false;
      return;
    }
    // M7: spoiler 未揭示不重播 (防内容泄露; 揭示后经 revealSpoiler 开播)
    if (this.curSpoilerBlocked()) {
      this.videoPlaying = false;
      this.surfacePlayStarted = false;
      return;
    }
    this.videoPlaying = true;
    this.errorToastShown = false;
    this.pendingPause = false;
    this.clearPendingSeek();  // 重播丢弃在途 seek 尾值 (防旧进度 seek 到新播放器)
    // 防抖: 本方法也是 Idle 自动重播入口, stop 引发的 Idle 由标志消费, 避免 stop→Idle→重播 自激循环
    this.suppressIdleReplay = true;
    // W1: 重播复位视频容器缩放 (suppressIdleReplay 同域 — 重播从头看, 不保留上轮缩放)
    this.videoZoom = 1;
    this.resetVideoPan();
    mp.stop().catch(() => {});
    this.surfacePlayStarted = true;
    this.decisionGatePlay();   // 重播/Idle 自动重播: 同一 surface 再走 Gate (含流式失败必降级)
  }

  /** Space 播放/暂停 (视频) 或下一张 (图片, PC 语义)。按钮与键盘共用。
   *  播完 (Ended/Error) 或 Idle 态后点击 ▶ = 重播 (Idle 下播放器已释放, resume() 无对象可恢复, 必须重建)。 */
  private togglePlayPause(): void {
    if (!this.isVideo) {
      this.nav(1);
      return;
    }
    if (this.videoPlaying) {
      this.videoPlaying = false;
      if (MediaPlayer.getInstance().getState() === PlayerState.Loading) {
        // P0-7: 缓冲中 pause() 是 no-op (MediaPlayer 仅 Playing 生效) — 暂存 pending,
        // Playing 事件到达时立即暂停; 否则 UI 显示 ▶ 而视频继续播 (失步)
        this.pendingPause = true;
      } else {
        MediaPlayer.getInstance().pause();
      }
      return;
    }
    const st = MediaPlayer.getInstance().getState();
    if (st === PlayerState.Ended || st === PlayerState.Error || st === PlayerState.Idle) {
      this.replayVideo();
      return;
    }
    // 缓冲期二次点击 = 取消暂存的暂停 (继续播放)
    this.pendingPause = false;
    this.videoPlaying = true;
    MediaPlayer.getInstance().resume();
  }

  /** 进入画中画小窗 (视频播放中点击 PiP 按钮)。
   *  成功 → 关闭全屏查看器, 视频继续在 PiP 小窗播放;
   *  失败 → 保持全屏, 不影响播放。
   *  PiP 关闭时: 全屏查看器已在进入 PiP 时销毁 (其 surface 失效, 无法再绑回),
   *  直接停止播放器, 杜绝视频在无有效 surface 下继续"隐形播放" (僵尸播放)。 */
  private async enterPiP(): Promise<void> {
    const path: string = this.ctl.curPath(this.curIndex);
    if (path.length === 0) return;
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    // PiP 关闭回调: 停止播放器 (查看器已关闭, 无全屏 UI 可暂停/停止)
    const ok: boolean = await PiPService.getInstance().start(ctx, path, () => {
      MediaPlayer.getInstance().stop().catch(() => {});
    });
    if (ok) {
      // 成功进入 PiP: 关闭全屏遮罩 (视频已在小窗播放, 不停止 MediaPlayer)
      this.closeViewer();
    }
    // 失败: 静默保持全屏播放
  }

  aboutToDisappear(): void {
    // 统一清理未触发定时器 (焦点重试/seek 节流), 防组件销毁后回调触达;
    // surfaceRetryTimer 已随轮询迁 ViewerVideoStage (其 aboutToDisappear 清理)
    if (this.focusRetryTimer >= 0) {
      clearTimeout(this.focusRetryTimer);
      this.focusRetryTimer = -1;
    }
    if (this.seekTimer >= 0) {
      clearTimeout(this.seekTimer);
      this.seekTimer = -1;
    }
    // R55: 在途图片解码结果作废 (防销毁后回填已卸载组件状态)
    this.decodeSeq++;
    // B3: 退订中央下载进度监听 (下载本身留在 MediaStore 队列继续, 关闭查看器不打断)
    this.dlUnsub();
    // R61: 退订缓冲水位订阅 (防组件销毁后回调触达)
    this.bufferedUnsub();
    // V4: 退订视频下载%订阅 (下载本身留在 MediaStore 队列继续, 关闭查看器不打断)
    this.videoDlUnsub();
    // 06-4: 释放悬停预览缓存 + 胶片抽帧 PixelMap (在途请求经 previewSeq 过期即弃)
    this.clearPreviewCache();
    for (const pm of this.filmThumbPms.values()) {
      pm.release().catch(() => {
        // 释放失败忽略
      });
    }
    this.filmThumbPms.clear();
    // 关闭查看器时停止播放 (避免残留 surface 播放)
    // 现状说明: 关闭全屏后消息气泡不续播 (与 tdesktop 关闭全屏后气泡继续播放不同) — 已知差异, 本轮不扩展;
    // 例外: 若已进入 PiP 小窗, 视频仍在播放, 不停止 MediaPlayer (PiPService 接管生命周期)
    if (this.isVideo && !PiPService.getInstance().isInPiP()) {
      MediaPlayer.getInstance().removeProgressListener(this.progCb);
      MediaPlayer.getInstance().removeStateListener(this.stateCb);
      MediaPlayer.getInstance().stop().catch(() => {});
    } else if (this.isVideo) {
      // PiP 模式下仅移除进度监听, 保留播放器
      MediaPlayer.getInstance().removeProgressListener(this.progCb);
      MediaPlayer.getInstance().removeStateListener(this.stateCb);
    }
    // R65-G1b: 恢复进入查看器前的窗口方向 (横版视频锁横屏的逆向)
    this.restoreOrientation();
    // Alt+Enter 切到非全屏 (fullscreen=false, 初始 true 且仅 Alt+Enter 翻转) 时, 关闭查看器后恢复
    // 窗口全屏布局 — 否则窗口停留在非全屏状态, 与打开查看器前不一致 (tdesktop 语义: 查看器退出即还原)
    if (!this.fullscreen) {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      window.getLastWindow(ctx).then((win: window.Window) => {
        win.setWindowLayoutFullScreen(true).catch(() => {
          // 恢复失败: 静默, 窗口维持现状 (下次打开查看器可再按 Alt+Enter)
        });
      }).catch(() => {
        // 取窗口失败 (关闭时序/异常环境): 放弃恢复, 不阻塞销毁
      });
    }
  }

  // R64-1c: imgInfoRow (图片尺寸/大小信息行, L2099-2115) 迁 ViewerCoverBadge;
  // viewerSpoilerOverlay (M7 spoiler 遮罩, L2117-2140) 迁 ViewerSpoilerOverlay;
  // filmstripThumb (胶片条单项, L2142-2179) 迁 ViewerFilmstrip

  // ==================== v3: 视频舞台尺寸 (坑 #10) / 封面 / 下载百分比 ====================

  // R64-1c: fallbackViewVp/videoStageFit/videoStageW/videoStageH (坑 #10 contain 尺寸,
  // L2187-2226) 迁 ViewerVideoStage (aspect 经 @Param 下行); inVideoControlsBand +
  // videoPanStartY 落点条带守卫 (R63-B1, L2232-2240) 迁 ViewerVideoStage 逐字保留,
  // 详见 docs/audit/r63/r63-device-bugs.md

  // ==================== R65-G1b: 横版视频横屏满屏自适应 ====================

  /** R65-G1b: 当前媒体是否需要横屏锁 (视频且宽高比明显>1; 方形/竖版视频与图片不锁) */
  private wantsLandscape(): boolean {
    return this.isVideo && this.videoAspectRatio() >= 1.05;
  }

  /** R65-G1b: 打开查看器/切换媒体时按当前媒体同步窗口方向 — 横版视频锁随传感器横屏
   *  (AUTO_ROTATION_LANDSCAPE, 横屏双向), 竖屏设备上不再只在屏幕中部占一条 contain 窄带
   *  (真机: 竖屏放 2.35:1 电影仅占约 1/4 高); 切到竖版视频/图片时立即恢复进入前方向。 */
  private syncOrientationForMedia(): void {
    if (this.wantsLandscape()) {
      if (this.orientationApplied) {
        return;
      }
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      window.getLastWindow(ctx).then((win: window.Window) => {
        // 先存进入前方向 (应用/系统当前设置), 关闭时原样恢复
        this.savedOrientation = win.getPreferredOrientation();
        win.setPreferredOrientation(window.Orientation.AUTO_ROTATION_LANDSCAPE).then(() => {
          this.orientationApplied = true;
        }).catch(() => {
          // 设置失败: 维持现方向, 视频按 contain 居中播放 (不阻塞)
        });
      }).catch(() => {
        // 取窗口失败: 放弃方向适配 (不阻塞播放)
      });
    } else {
      this.restoreOrientation();
    }
  }

  /** R65-G1b: 恢复进入查看器前的窗口方向 (关闭查看器/切到非横版媒体) */
  private restoreOrientation(): void {
    if (!this.orientationApplied) {
      return;
    }
    this.orientationApplied = false;
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    window.getLastWindow(ctx).then((win: window.Window) => {
      win.setPreferredOrientation(this.savedOrientation).catch(() => {
        // 恢复失败: 静默 (方向维持横屏, 下次开/关再试)
      });
    }).catch(() => {
      // 取窗口失败: 静默
    });
  }

  /** 当前视频项封面 (失败卡用; 优先胶片缩略图路径, 其次消息缩略图本地路径, 无则空串 → 深色占位) */
  private curVideoCover(): string {
    const p: string = this.filmThumbPath(this.curIndex);
    if (p.length > 0) return p;
    const m = this.ctl.curMediaMsg(this.curIndex);
    if (m !== undefined && m.thumbFileId > 0) {
      const t: string = MediaStore.getInstance().getLocalPath(m.thumbFileId);
      if (t.length > 0) return t;
    }
    return '';
  }

  build() {
    // v3 (契约 §2.2): 本组件不再自带 bindContentCover / 0 高挂载锚 — 由 MainWindow 窗口根唯一
    // Cover Builder 直接渲染 (挂载开关 = MediaViewerSession.isOpen, onWillDismiss 由 MainWindow
    // 与 Session 负责: action.dismiss() → session.close()); 本 build 即全屏内容本身
    Stack() {
      this.viewerCover()
    }
    .width('100%')
    .height('100%')
    // 转发面板 Sheet (契约 §2.1.A「转发目标 → bindSheet」): Sheet 为窗口级模态, 随本组件挂载于
    // 窗口根 Cover 内同样生效; $$ 双向绑定 showForward, 系统遮罩/下滑/✕/返回键收起 →
    // onDisappear 复位 + 焦点收回 (forwardSheetOptions 内)
    .bindSheet($$this.showForward, this.forwardSheetBuilder, this.forwardSheetOptions())
  }

  /** 查看器全屏内容 (MainWindow 窗口根 Cover Builder 直接渲染; 全部 UI/手势/键盘焦点/
   *  上下文菜单在本 Builder 内; 转发面板由 build() 根 Stack 上的 bindSheet 承载, 叠于 Cover 之上) */
  @Builder
  viewerCover() {
    Stack() {
      if (this.isVideo) {
        // ===== 视频全屏播放 (v3 契约 §2.3 / UI 手册 §4.3) =====
        // R64-1c: 舞台整体迁 ViewerVideoStage — XComponent 容器 (坑 #9/#10/#11: id 带
        // generation / contain 尺寸 / surface 生命周期) + 手势树 GestureGroup Exclusive
        // (W1 捏合/平移/翻页/单击) + R63-B1 落点条带守卫 (videoPanStartY/inVideoControlsBand/
        // onTouch 逐字保留) 全部随组件移动, 注释详见新文件; 交互经回调上抛:
        // onSurfaceReady (surface 就绪 → surfaceId 回填 + startSurfacePlayback),
        // onSurfaceTimeout (5s 轮询超时 → 失败卡), onZoom/onPan (clamp 换算写回),
        // onNav (翻页), onTogglePlayPause (单击播/暂停)
        ViewerVideoStage({
          viewW: this.viewW,
          viewH: this.viewH,
          aspect: this.videoAspectRatio(),
          videoZoom: this.videoZoom,
          videoPanX: this.videoPanX,
          videoPanY: this.videoPanY,
          retryTick: this.surfaceRetryTick,
          onSurfaceReady: (sid: string): void => {
            L.info('viewer onSurfaceCreated sid=%{public}s len=%{public}d', sid, sid.length);
            this.surfaceId = sid;
            this.startSurfacePlayback();
          },
          onSurfaceTimeout: (): void => {
            this.showVideoFailure(rs('viewer_surface_timeout', '无法创建播放画面，请重试'));
          },
          onZoom: (z: number): void => {
            this.videoZoom = this.clampVideoZoom(z);
            this.clampVideoPan();
          },
          onPan: (x: number, y: number): void => {
            const c = this.ctl.clampPan(x, y, this.videoZoom, this.viewW, this.viewH, this.videoAspectRatio());
            this.videoPanX = c.x;
            this.videoPanY = c.y;
          },
          onNav: (d: number): void => { this.nav(d); },
          onTogglePlayPause: (): void => { this.togglePlayPause(); }
        })
        // M7: 视频 spoiler 遮罩 (未揭示: 深色半透明层 + 锁 + 『点击揭示』; 位于播放表面之上、
        // 控制条之下 — 控制条保持可达 (关闭/音量), 播放已由 curSpoilerBlocked 门控;
        // R64-1c: 迁 ViewerSpoilerOverlay, 内部 if 判定与原 builder 同语义)
        ViewerSpoilerOverlay({
          blocked: this.curSpoilerBlocked(),
          onReveal: () => { this.revealSpoiler(); }
        })
        // 视频控制层 (顶栏按钮行 + 缓冲指示 + 底部进度/静音/音量/倍速行):
        // 播放态 props 下行, 交互经回调上抛 (播放器/键盘逻辑保留在 MediaViewer)
        ViewerVideoControls({
          videoPlaying: this.videoPlaying,
          buffering: this.buffering,
          videoPos: this.videoPos,
          videoDur: this.videoDur,
          videoBufferedMs: this.videoBufferedMs,
          // v3 契约 §2.3/UI 手册 §4.3: 失败卡 (封面+重试) 与下载指示由控制条组件承载,
          // 本组件喂状态 — 禁止只 toast 黑屏 (V4: downloading 全程含流式阶段, 坑 #42)
          downloading: this.videoDownloading,
          downloadPct: this.videoDlPct,
          playbackFailed: this.videoFailMsg.length > 0,
          // v5 契约 4.2: 失败卡文案 = 具体原因 (webm/容器/超时/默认), 不千篇一律;
          // localPath 非空时失败卡出现「用其他应用打开」(WebM 时比重试有用)
          failMsg: this.videoFailMsg,
          localPath: this.resolvePlayPath(this.curFileId(), this.ctl.curPath(this.curIndex)),
          onOpenExternal: () => {
            const p: string = this.resolvePlayPath(this.curFileId(), this.ctl.curPath(this.curIndex));
            FileSaver.openWithSystem(p).catch(() => {});
          },
          coverThumb: this.filmThumbPm(this.curIndex),
          coverPath: this.curVideoCover(),
          onRetry: () => { this.retryVideo(); },
          // v5 契约 4.4 (坑 #87): ⭳ 不再 OpenSettings (Cover 压住设置) — 上抛开 Sheet
          onOpenDownloads: () => { this.onOpenDownloads(); },
          videoVolume: this.videoVolume,
          videoMuted: this.videoMuted,
          speedLabel: this.ctl.speedLabel(this.speedIdx),
          chapters: this.chapters,
          // 06-4: 进度条悬停帧预览 (父组件抽帧下行, 子组件仅展示)
          hoverFrame: this.hoverFramePm,
          hoverMs: this.hoverMsShown,
          onHoverSeek: (ms: number) => { this.onHoverSeek(ms); },
          onHoverEnd: () => { this.onHoverEnd(); },
          onCopy: () => { this.copyVideoFrame(); },
          onShare: () => { FileSaver.shareOut(this.ctl.curPath(this.curIndex), this.ctl.mimeOf(this.ctl.curPath(this.curIndex))); },
          onSave: () => { this.saveCurrentMedia(); },
          onPiP: () => { this.enterPiP(); },
          onTogglePlayPause: () => { this.togglePlayPause(); },
          onClose: () => { this.closeViewer(); },
          onSeek: (v: number) => { this.throttledSeek(v); },
          onToggleMute: () => { this.videoMuted = !this.videoMuted; this.applyVideoVolume(); },
          onVolumeChange: (v: number) => { this.videoVolume = v; this.videoMuted = false; this.applyVideoVolume(); },
          onSpeedClick: () => {
            this.speedIdx = this.ctl.nextSpeedIdx(this.speedIdx);
            MediaPlayer.getInstance().setSpeed(this.ctl.speedAt(this.speedIdx));
          }
        })
      } else if (this.isDocument) {
        // ===== 文档预览 (ViewerDocPreview 组件; 打开/下载/另存为 组件内自处理) =====
        ViewerDocPreview({
          // R3 #14: path 走 curDisplayPath — 中央下载完成后 dlNewPath 覆盖, 未下载文档
          // (path='') 经 fileId 直传下载后就绪, 预览区打开/下载/另存为按钮随之可用;
          // 已下载文档路径不变 (dlNewPath 空 → ctl.curPath)
          path: this.curDisplayPath(),
          docName: this.curDocName,
          docSize: this.curDocSize,
          docMime: this.curDocMime,
          // O-05: Ctrl+0 复位文档缩放 — docResetTick 经 @Param @Monitor 下行,
          // ViewerDocPreview 内 docZoomPct 归 100 (原 .key 重建为测试标识无效方案, 已废弃)
          docResetTick: this.docResetTick,
          onForward: () => { this.openForward(); },
          onDelete: () => { this.confirmDelete(); }
        })
      } else {
        // ===== 图片查看 =====
        // R64-1c: 图片舞台迁 ViewerPhotoStage — Image (R55 图源优先缓存 PixelMap + blur
        // spoiler 遮盖 + scale/rotate/translate) + 单棵手势树 (捏合 0.2x-4x / 双击 1↔2.5 /
        // 单击关/显隐 / 横滑翻页) 全部随组件移动; 交互经回调上抛, clamp 换算在本组件:
        // onZoom (ctl.clampZoom + clampCurrentPan), onPan (ctl.clampPan 夹取写回),
        // onSwipeNav (翻页), onDoubleTap (点哪放大到哪), onSingleTap (关/显隐)
        ViewerPhotoStage({
          srcPm: this.cachedPm,
          srcPath: this.curDisplayPath(),
          zoom: this.zoomScale,
          panX: this.panX,
          panY: this.panY,
          rotation: this.rotation,
          spoilerBlocked: this.curSpoilerBlocked(),
          onZoom: (z: number): void => {
            this.zoomScale = this.ctl.clampZoom(z);
            this.clampCurrentPan();
          },
          onPan: (x: number, y: number): void => {
            const c = this.ctl.clampPan(x, y, this.zoomScale, this.viewW, this.viewH, this.curImageAspect());
            this.panX = c.x;
            this.panY = c.y;
          },
          onSwipeNav: (d: number): void => { this.nav(d); },
          onDoubleTap: (e: GestureEvent): void => { this.onDoubleTap(e); },
          onSingleTap: (): void => { this.onSingleTap(); }
        })

        // M7: 图片 spoiler 遮罩 (位于手势树 Image 之上、控制条之下: 未揭示时点击仅揭示不关闭,
        // 控制条保持可达; R64-1c: 迁 ViewerSpoilerOverlay)
        ViewerSpoilerOverlay({
          blocked: this.curSpoilerBlocked(),
          onReveal: () => { this.revealSpoiler(); }
        })

        // 图片控制条 (v3 UI§4.1: [N/M] 计数 + 缩放 % + 复制/编辑/旋转/分享/保存/关闭; 交互经回调
        // 上抛, 缩放/旋转状态保留在 MediaViewer; 缩略图禁用编辑入口: 编辑对象应是原图;
        // 常驻挂载: 组件根 Transparent 不挡手势树, 隐藏经 opacity/enabled 淡出禁用 (与
        // ViewerVideoControls B4 同款), 3s 无操作经 onAutoHide 收回 + zoom>1 单击显隐)
        ViewerImageControls({
          index: this.curIndex,
          total: this.paths.length,
          zoomScale: this.zoomScale,
          controlsVisible: this.controlsVisible,
          onAutoHide: () => { this.controlsVisible = false; },
          onEdit: () => { this.openEditor(); },
          editDisabled: this.curShowingThumb(),
          onCopy: () => { this.copyImage(); },
          onRotate: () => {
            this.rotation = this.ctl.nextRotation(this.rotation);
            this.rotByIndex.set(this.curIndex, this.rotation);   // B3: 旋转持久化 (切换照片恢复各自角度)
            this.clampCurrentPan();   // B3: 旋转交换有效宽高比 → 平移重夹取
          },
          onShare: () => { FileSaver.shareOut(this.curDisplayPath(), this.ctl.mimeOf(this.curDisplayPath())); },
          // 查看器路径无原始文件名, 用路径末段
          onSave: () => { this.saveCurrentMedia(); },
          onClose: () => { this.closeViewer(); }
        })
      }

      // R3 #14/#17: 中央下载/取消圆形按钮 (上提至根 Stack, 图片与文档模式共用 —
      // 显示条件见 curShowDlButton: 照片原图无缓存 / 文档或头像 path 空 + fileId>0;
      // 点击下载 + 进度弧, 下载中变取消; 完成后按钮消失并自动切换到原图/就绪文件显示)
      if (this.curShowDlButton()) {
        Stack() {
          if (this.dlFileId >= 0) {
            // 下载中: 进度弧 (Canvas 底环 + 进度弧) + 中央 ✕ (点击取消)
            Canvas(this.dlCtx)
              .width(64)
              .height(64)
              .onReady(() => { this.redrawDlRing(); })
            Row() {
              SymbolGlyph(SYM_XMARK)
                .fontSize(20)
                .fontColor([Color.White])
            }
            .width(64)
            .height(64)
            .justifyContent(FlexAlign.Center)
          } else {
            // 未下载: 圆形下载按钮
            Row() {
              SymbolGlyph(SYM_DOWNLOAD)
                .fontSize(20)
                .fontColor([Color.White])
            }
            .width(64)
            .height(64)
            .justifyContent(FlexAlign.Center)
            .backgroundColor($r('app.color.pc_overlay'))
            .borderRadius(32)
          }
        }
        .width(64)
        .height(64)
        .position({ x: '50%', y: '50%' })
        .translate({ x: '-50%', y: '-50%' })
        .gesture(TapGesture().onAction(() => {
          // 手势消费点击 — 下载钮自身手势拦截, 防点击同时落入下层媒体手势树 (误触发关闭/翻页)
          if (this.dlFileId >= 0) {
            this.cancelDownloadOriginal();
          } else {
            this.startDownloadOriginal();
          }
        }))
        .accessibilityText(this.dlFileId >= 0 ? rs('cancel_download', '取消下载')
          : (this.isDocument ? rs('download', '下载') : rs('download_original', '下载原图')))
      }

      // 左右导航 + 'N of M' 计数 (R64-1c: 迁 ViewerNavArrows — 多图/多视频箭头与计数,
      // 首/末张边界停止 (canPrev/canNext 下行), 禁用样式 pc_text_hint + enabled 拦截点击;
      // 计数仅视频/文档模式显示 — 图片模式已由 ViewerImageControls 顶栏 [N/M] 计数承载,
      // 防双份计数叠显; 根 Stack Transparent 透传空区 + 子项 Block 拦截遮挡区, 同源语义)
      ViewerNavArrows({
        total: this.paths.length,
        curIndex: this.curIndex,
        showCount: this.isVideo || this.isDocument,
        canPrev: this.ctl.canGoPrev(this.curIndex),
        canNext: this.ctl.canGoNext(this.curIndex, this.paths.length),
        onNav: (d: number): void => { this.nav(d); }
      })

      // 关闭按钮 (右上角; 仅文档预览独立显示 — 图片/视频模式已纳入顶部控制条, 避免重复)
      if (this.isDocument) {
        Text('✕')
          .fontSize(22)
          .fontColor(Color.White)
          .width(40)
          .height(40)
          .textAlign(TextAlign.Center)
          .backgroundColor($r('app.color.pc_overlay'))
          .borderRadius(20)
          .position({ x: '100%', y: 24 })
          .translate({ x: -56 })
          .onClick(() => {
            this.closeViewer();
          })
          .accessibilityText(rs('close', '关闭'))
      }

      // 媒体 caption (消息文本, 底部显示; 视频时避开进度条;
      // R52 P2: 多图胶片条可见时上移至 84%, 为胶片条/信息行让出底部空间 — 原 90% 底缘
      // 与胶片条上缘 (96.5% - 28vp) 在 800vp 窗口已贴触, 信息行上移后必撞 caption)
      if (this.curCaption.length > 0) {
        Text(this.curCaption)
          .fontSize(12)
          .fontColor(Color.White)
          .maxLines(2)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .padding({ left: 16, right: 16, top: 8, bottom: 8 })
          .backgroundColor($r('app.color.pc_overlay'))
          .borderRadius(12)
          .constraintSize({ maxWidth: '80%' })
          .position({ x: '50%', y: this.isVideo ? '78%' : (this.isDocument ? '80%' : (this.paths.length > 1 ? '84%' : '90%')) })
          .translate({ x: '-50%', y: '-50%' })
      }

      // 06-4: 底部胶片导航条 (R64-1c: 迁 ViewerFilmstrip — GroupThumbs 语义: 逐项缩略图横条,
      // 点击跳转, 当前项白框高亮; 多张且非文档模式显示; 与左右箭头/N of M 计数并存;
      // 容器 HitTestMode.Transparent 逐字保留: 空白区点击穿透, 单项 click 正常消费;
      // 缩略图解析仍在父组件 (filmThumbPaths/filmThumbPms + filmTick 下行驱动重渲,
      // 与 ViewerVideoControls coverThumb 共用缓存), 滚入视野由子组件 @Monitor('curIndex'))
      if (this.paths.length > 1 && !this.isDocument) {
        ViewerFilmstrip({
          paths: this.paths,
          msgIds: this.msgIds,
          curIndex: this.curIndex,
          filmTick: this.filmTick,
          thumbPath: (idx: number): string => { return this.filmThumbPath(idx); },
          thumbPm: (idx: number): image.PixelMap | undefined => { return this.filmThumbPm(idx); },
          onJump: (idx: number): void => { this.jumpTo(idx); }
        })
      }

      // 图片尺寸/大小信息 (底部; N-12 PC_03: 从 TGMessage 媒体字段取, 非原图标注缩略图;
      // 视频/文档模式已有各自信息区, 不重复; 无消息上下文/尺寸缺失不显示 → ViewerCoverBadge 内判空)
      // 文本在调用处先算一次经 @Param 传入 — 原写法条件与渲染各调一次 imgInfoText (每渲染双调),
      // build 内禁局部变量声明, 入参等价"先取局部变量再条件判断/渲染" (R64-1c: imgInfoRow → ViewerCoverBadge)
      if (!this.isVideo && !this.isDocument) {
        ViewerCoverBadge({
          info: this.ctl.imgInfoText(this.curIndex, this.curShowingThumb()),
          multi: this.paths.length > 1
        })
      }

      // 图片编辑浮层 (PhotoEditor 自身即全屏覆盖层, 自带 #E6000000 背景, 无需再叠暗色遮罩 —
      // 原遮罩 Column 被其完全盖住, onClick 永不可达, 死代码已删; 置于根 Stack 最末 = z-order 置顶,
      // 盖住导航箭头/caption 等全部查看器 UI; 关闭入口为编辑器内 ✕/取消, Esc 由 onViewerKey 处理)
      if (this.showEditor) {
        PhotoEditor({
          src: this.curDisplayPath(),
          onClose: () => { this.showEditor = false; this.refocusRoot(); },
          onDone: (p: string) => {
            this.showEditor = false;
            this.refocusRoot();
            this.onEditDone(p);
          }
        })
      }
    }
    .id('mediaViewerRoot')
    .focusable(true)
    .focusOnTouch(true)   // 点击查看器任意区域即获焦, 防焦点未到手时 Esc/←/→ 冒泡到 MainWindow (Esc 直接退出应用)
    .onBlur(() => {
      // 失焦清空修饰键 (蜂群审计 P3): Ctrl/Alt 仅靠 KeyDown/Up 增减, 组件失焦 (点击按钮/
      // 浮层/系统弹窗) 时 KeyUp 丢失 → 修饰键卡住, Ctrl+S/Ctrl+C 在无 Ctrl 时误触发;
      // 失焦即清, 重新按键自然重建修饰集合
      this.keyMods.clear();
    })
    .width('100%')
    .height('100%')
    // R6-9: 全屏模态背景全不透明 — 原 90% 黑半透明会把底层聊天透出来 ("能看到消息又
    // 看不清"的遮挡感); 竖屏视频两侧黑边区 (~400vp) 尤其明显
    .backgroundColor('#FF000000')
    // B3: 视口实测尺寸回填 (平移夹取边界计算用; onAreaChange 首帧即触发)
    .onAreaChange((_oldArea: Area, newArea: Area) => {
      const w = newArea.width as number;
      const h = newArea.height as number;
      if (w > 0 && Math.abs(w - this.viewW) > 0.5) this.viewW = w;
      if (h > 0 && Math.abs(h - this.viewH) > 0.5) this.viewH = h;
    })
    .onAppear(() => {
      // 查看器出现后抢键盘焦点 (接收 ←/→/Esc/Ctrl 快捷键)
      // focusControl.requestFocus 已废弃, 改用 UIContext 焦点控制器; 被弹窗抢占/失败时延迟重试兜底
      try {
        this.getUIContext().getFocusController().requestFocus('mediaViewerRoot');
      } catch (e) {
        this.focusRetryTimer = setTimeout(() => {
          this.focusRetryTimer = -1;
          try {
            this.getUIContext().getFocusController().requestFocus('mediaViewerRoot');
          } catch (e2) {
            // 仍失败则放弃 (Esc/按钮仍可关闭查看器)
          }
        }, 200);
      }
    })
    // 鼠标滚轮缩放 (图片, 0.2x-4x 与捏合同一 zoomScale)
    .onAxisEvent((event: AxisEvent) => {
      if (this.isVideo || this.isDocument) return;
      const step: number = event.scrollStep ?? event.getVerticalAxisValue();
      if (step === 0) return;
      this.zoomScale = this.ctl.zoomByWheel(this.zoomScale, step);
      this.clampCurrentPan();   // B3: 缩放改变平移边界 → 重夹取
    })
    // 键盘快捷键 (←/→ 翻页, Esc 关闭, Ctrl+S 保存, Ctrl+0 还原缩放, Ctrl+C 复制, Alt+Enter 全屏切换)
    .onKeyEvent((event: KeyEvent) => {
      return this.onViewerKey(event);
    })
    // 查看器右键菜单 (转发/删除; 右键弹出, 图片/视频/文档通用; ResponseType 为枚举非位标志, 不可位或;
    // 触屏长按同菜单 — 契约 §3 #8 / REFERENCE §6.1 #9: 只绑 RightClick 触屏无框; SearchHistoryList/GifGrid 同型双绑先例)
    .bindContextMenu(this.viewerCtxMenu(), ResponseType.RightClick)
    .bindContextMenu(this.viewerCtxMenu(), ResponseType.LongPress)
  }
}

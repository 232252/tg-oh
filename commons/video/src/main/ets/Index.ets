/**
 * @tgoh/video — 音视频播放引擎模块 (R64 重建)
 *
 * 模块边界 (docs/redesign/r64-模块化重构.md 域A):
 *  - core/    播放器门面 + 状态机 + 事件
 *  - source/  dataSrc 流式字节源 + 决策器 + 水位策略
 *  - sink/    surface 绑定 + 宽高快照 + AVPlayer 创建
 *  - queue/   音频队列 (TGPlayerBar 语义)
 *  - pip/     画中画
 *  - session/ 查看器会话 (MediaViewerSession)
 *  - container/ 容器头探测 + 封面提取
 *
 * 依赖方向: video → core (MediaStore/FileRegistry/AudioSession/AppConfig 留守 core);
 * 被依赖: uicomponents (MediaViewer) / history (气泡/播放条) / entry。
 *
 * 对外 API 契约 (R64): 与旧 core 完全同名同签名 — 下一轮调用方只改 import 来源
 * ('@tgoh/core' → '@tgoh/video'), 符号名/签名零改动。
 * 旧 core 对应导出源: data/MediaPlayer.ets、system/PiPService.ets、
 * state/MediaViewerSession.ets、data/MediaContainer.ets、platform/CoverExtractor.ets、
 * platform/AvPlayerSink.ets。
 */
export { MediaPlayer } from './core/MediaPlayer';
export {
  PlayerState, PlayerStateListener, PlayerProgressListener, PlayerContextListener,
  PlayQueueItem, RepeatMode, OPUS_ERROR_DETAIL,
  isOpusUnsupportedPath, isOpusUnsupportedDetail, isPathComplete,
} from './core/PlayerEvents';
export { PiPService } from './pip/PiPService';
export { MediaViewerSession, ViewerItem, ViewerOpenSource, ViewerOpenParams } from './session/MediaViewerSession';
export { MediaContainer, ContainerKind } from './container/MediaContainer';
export { CoverExtractor } from './container/CoverExtractor';
export { AvPlayerSink, SinkState, RawAVPlayer } from './sink/RawPlayer';

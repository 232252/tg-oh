/**
 * PlayerEvents — 播放器公共类型/常量/纯函数 (R64 自 core/data/MediaPlayer.ets 重建)
 *
 * 迁移来源: commons/core/src/main/ets/data/MediaPlayer.ets (L16-302 段)
 * - PlayerState 枚举 / 监听器类型 / PlayQueueItem / RepeatMode (原 L16-80)
 * - OPUS_ERROR_DETAIL 常量与检测函数 / isPathComplete (原 L253-302)
 * 语义逐条保留, 仅 import 来源由 core 相对路径改为 '@tgoh/core' 包导入。
 *
 * 注: MediaPlayer 门面类保留同名静态成员 (委托本文件), 兼容"以类静态成员访问"
 * 与"裸符号导入"两种旧用法 (R64 下一轮调用方改 import 来源零改动)。
 */
import { deviceInfo } from '@kit.BasicServicesKit'; // sdkApiVersion: 运行时 API 版本判定 (OGG/Opus 低版本降级, 见 isOpusUnsupportedPath)
import { fileIo as fs } from '@kit.CoreFileKit'; // fs.accessSync: 本地完整文件存在性判定 (isPathComplete)

export enum PlayerState {
  Idle = 0,
  Loading = 1,
  Playing = 2,
  Paused = 3,
  Ended = 4,
  Error = 5,
}

export type PlayerStateListener = (state: PlayerState, detail: string) => void;
/**
 * 播放进度监听 (P1 遗留-13 补 bufferedToMs 分量, 对齐 REFERENCE §4.5 统一进度协议):
 * - positionMs/durationMs: 播放位置与总时长 (timeUpdate 驱动);
 * - bufferedToMs: 已缓冲可播水位 — dataSrc 流式链按磁盘已下字节/文件总大小折算,
 *   供查看器缓冲条 / 播放条"已缓存时间轴"渲染 (ViewerVideoControls.videoBufferedMs);
 *   本地/全量链 (fdSrc) 恒等于 durationMs (全量就绪)。
 */
export type PlayerProgressListener = (positionMs: number, durationMs: number, bufferedToMs: number) => void;
/** 当前播放项消息上下文变更监听 (消息 id/会话 id; 0=未知或未在播, 供 TGPlayerBar/后续跳转消费) */
export type PlayerContextListener = (msgId: number, dialogId: number) => void;

/**
 * 播放队列项 (FIX-36-1: 语音/音乐连播与上一首/下一首)。
 * tdFileId 惰性解析: 连播的下一条通常未下载, 起播前由 MediaPlayer 经 MediaStore 下载;
 * msgId/dialogId 供播放上下文回写与队列定位 (queueIndex)。
 */
export interface PlayQueueItem {
  tdFileId: number;
  msgId: number;
  dialogId: number;
}

/** 播放模式 (FIX-36-1: TGPlayerBar 循环/顺序按钮):
 * Sequential=顺序 (列表播完即止); RepeatAll=列表循环 (末位回绕首项);
 * RepeatOne=单曲循环 (播完重播当前项, seek(0)+play 复用本播放器) */
export enum RepeatMode {
  Sequential = 0,
  RepeatAll = 1,
  RepeatOne = 2,
}

/**
 * OGG/Opus 播放降级决策记录 (FIX-08-8, 评估结论: 转码不可行 → 降级方案):
 * - 现象: Telegram 语音消息为 OGG/Opus, 真机 API 23+ AVPlayer 可播, API 22 及以下直接 error。
 * - 依据 (harmonyos-docs/zh-cn/application-dev/media):
 *   ① avcodec/avcodec-support-formats.md 音频解码表 — ogg<sup>23+</sup> 仅 API 23+ 支持
 *     Vorbis/OPUS 解码 (解封装表同域), 即系统媒体栈 <23 时无 OGG/Opus 解封装/解码能力;
 *   ② media/media-kit-intro.md AVTranscoder 一节 — 转码源格式"依赖于系统解码器和解封装
 *     支持的格式"(与 AVPlayer 同一系统媒体栈), 需要转码的正是 API≤22 设备 → 输入即失败;
 *   ③ AVTranscoder 目标格式表仅 mp4/AVC(H.264)/AAC, 无纯音频 M4A 输出, 转码耗时且产出
 *     MP4 文件 (语音场景体积/时长均不匹配)。
 * - 结论: 采用降级方案 = 明确提示 + 建议系统播放器打开 (系统拉起走 FileSaver.openWithSystem,
 *   属 UI 层接线, 见报告联动待办); 本模块负责把该类失败的错误 detail 归一为
 *   OPUS_ERROR_DETAIL 标记, 供任意 UI 消费方 (气泡/播放条/共享列表) 无需解析原始错误即分支提示。
 */
export const OPUS_ERROR_DETAIL: string = 'opus-unsupported';

/** 路径是否属"低版本设备不可播"的 OGG/Opus (API 22 及以下, 仅按扩展名粗判);
 *  OGG 容器内也可能是 Vorbis (部分设备可播), 故本判定不拦截播放尝试,
 *  仅用于失败归一与 UI 预判; 精确 codec 判定以消息 mediaMimeType 为准 (UI 侧既有逻辑)。
 *  注: deviceInfo.sdkApiVersion 为运行时 API 版本 (兼容基线 22, 见 build-profile) */
export function isOpusUnsupportedPath(path: string): boolean {
  if (path.length === 0 || deviceInfo.sdkApiVersion >= 23) {
    return false;
  }
  const lower = path.toLowerCase();
  return lower.endsWith('.ogg') || lower.endsWith('.opus');
}

/** 错误 detail 是否为 OGG/Opus 降级标记 (UI 分支降级提示用, 与 OPUS_ERROR_DETAIL 强一致) */
export function isOpusUnsupportedDetail(detail: string): boolean {
  return detail === OPUS_ERROR_DETAIL;
}

/**
 * 本地完整文件判定 (视频决策 §2.3 分支 A): path 非空且文件存在即视为可 fdSrc 播放 —
 * 消息媒体 path 是 TDLib 完整下载路径 (渐进写盘至完成), 与流式 staging 部分文件不同源,
 * fs.accessSync 存在性即"完整"的充分判据 (契约原文: MediaStore.isComplete(fileId) 或
 * fs.accessSync(path) 二选一)。
 * 仅有 fileId 无 path 时请用 MediaStore.isComplete(fileId) (下载完成态判定, 含 paths
 * 缓存), 本模块不重复实现 fileId 语义。 */
export function isPathComplete(path: string): boolean {
  if (path.length === 0) {
    return false;
  }
  try {
    return fs.accessSync(path);
  } catch (e) {
    return false;
  }
}

import { TDLibService } from '../network/TDLibService';
import { fileIo as fs } from '@kit.CoreFileKit'; // 沙箱文件 IO: accessSync 缓存路径存在性校验 (R9-04)
import { util } from '@kit.ArkTS'; // Base64Helper: readFilePart 响应 base64 → 字节 (TDLib JSON 模式)
import { image } from '@kit.ImageKit'; // 解码级图片缓存: createImageSource/createPixelMap (R52 P2 16.4)
import { FileRegistry, FileEntry } from './FileRegistry'; // 文档 §3.2/§4.3: 进度事件唯一来源 (updateFile 单通道)
import { ByteRangeMapRegistry } from './ByteRangeMap'; // R8 #24: removeFile 联动清理流式 byte-range 表
import { Logger } from '../system/Logger'; // R6: 下载链路排障日志 (入队/命中/完成/失败/假完整)

const L: Logger = Logger.module('MediaStore');

/** 下载任务 (下载管理面板) */
export interface DownloadTask {
  fileId: number;
  fileName: string;
  size: number;          // 总字节 (可能为 0=未知)
  downloaded: number;    // 已下载字节
  /** 已下载前缀字节数 (FIX-07-9 流式播放: updateFile local.downloaded_prefix_size 回填) */
  prefixSize: number;
  path: string;          // 完成后的本地路径
  status: number;        // 0=下载中 1=完成 2=失败 3=已暂停
}

/**
 * 流式播放前缀就绪结果 (FIX-07-9): downloaded_prefix_size 检测 + 可读局部路径。
 * path: 当前可读局部路径 — 下载中为 TDLib 部分下载文件 (渐进写盘, 播放随下载继续),
 *       completed=true 时为全量路径; 前缀就绪但 TDLib 未暴露局部路径时为空串
 *       (调用方经 readFilePart 落盘 staging 播放)。
 * completed: 是否已全量下载完成 (完成后按非流式链播放, 无降级语义)。
 */
export interface StreamPrefix {
  path: string;
  size: number;
  prefixSize: number;
  completed: boolean;
}

/** 前缀水位监听回调 (坑19 续播, 契约 REFERENCE §4.2③/§6.2-19): 参数 = fileId +
 *  通知时刻最新已下载前缀字节数 (downloaded_prefix_size)。见 MediaStore.onPrefixWatermark。 */
export type PrefixWatermarkListener = (fileId: number, prefixSize: number) => void;

/** 队列项 (pump 调度用) */
interface QueuedItem {
  fileId: number;
  priority: number;
  /** 停滞跳过截止时间 (毫秒时间戳): > now 时 pump 跳过该任务, 到点自动重试 (F07-b) */
  skipUntil: number;
  /** 大文件槽域标记 (R40 FIX-08 G1): 入队时按 task.size > LARGE_FILE_THRESHOLD 冻结;
   *  大文件至多占 MAX_LARGE_CONCURRENT 槽, 防大视频占满并发槽饿死小文件 (媒体原图等) */
  large: boolean;
}

/** 前缀水位订阅项 (onPrefixWatermark, 坑19 续播): 阈值到达通知一次即移除;
 *  调用方收到通知后按新阈值重订 (瀑布式续播) */
interface WatermarkEntry {
  threshold: number;
  cb: PrefixWatermarkListener;
}

/** 下载承诺 (手动 resolve/reject, 由 pump 真正启动后落定) */
interface DownloadEntry {
  resolve: (path: string) => void;
  reject: (err: DownloadError) => void;
  started: boolean;
  /** 发起时优先级 (cancelPending 切会话按优先级取舍, F07-c) */
  priority: number;
  /** 停滞重试次数 (R07: 连续停滞超 STALL_MAX_RETRIES 次落定失败, 防永久停滞文件无限重试) */
  stallCount: number;
}

/** 等待句柄 (doDownload 驱动): promise 由 updateFile 事件/超时落定,
 *  外部可经 complete/fail 提前落定 (downloadFile 响应已 completed 时立即退订返回) */
interface FileWait {
  promise: Promise<string>;
  complete: (path: string) => void;
  fail: (err: DownloadError) => void;
}

/**
 * 下载错误码 (R26-C7 方案 A: 错误码优先判定, 替代 err.message 字符串契约 —
 * 外部消费方统一按 code 判别, message 仅作日志/兜底文案保留)。
 * 取值正数 1..7: 避开 TDLib 错误码 (400/401/500 系) 与仓库负数哨兵惯例
 * (TD_TIMEOUT_CODE=-3, TDLibClient.ets:42), 防跨体系混淆。
 */
export enum DownloadErrorCode {
  Cancelled = 1,
  Failed = 2,
  Stalled = 3,
  Timeout = 4,
  Invalid = 5,
  Switched = 6,
  NotDownloadable = 7,
}

/** 下载错误 (ArkTS 严格模式: 对象字面量需显式接口) */
export interface DownloadError {
  code: number;      // 错误码优先判定 (R26-C7 方案 A): 消费方按 code 判别, 不比对 message
  message: string;   // 中文说明 (UI 不直接展示, 仅供日志/契约兜底; 保留原文案防其他字符串消费方回归)
}

/** 进度节流暂存值 (契约 §4.5 / 坑 #22: updateFile 到 UI ≤5Hz, 200ms 合并广播用) */
interface ProgressDirty {
  downloaded: number;
  size: number;
}

// R26-C7 方案 A: 全部错误实例挂真实错误码 (此前 code:-1 预留未用, 消费方只能退化为 message 字符串比较)
const ERR_CANCELLED: DownloadError = { code: DownloadErrorCode.Cancelled, message: '已取消' };
const ERR_FAILED: DownloadError = { code: DownloadErrorCode.Failed, message: '下载失败' };
const ERR_STALLED: DownloadError = { code: DownloadErrorCode.Stalled, message: '下载停滞' };
const ERR_TIMEOUT: DownloadError = { code: DownloadErrorCode.Timeout, message: '下载超时' };
const ERR_INVALID: DownloadError = { code: DownloadErrorCode.Invalid, message: '无效文件' };
const ERR_SWITCHED: DownloadError = { code: DownloadErrorCode.Switched, message: '账号已切换' };

/**
 * 媒体下载调度器 (TDLib downloadFile 体系, 升级为全局队列)
 * - 全局并发槽位 (MAX_CONCURRENT=4): 所有调用方 (History/MediaBubble/StickerPanel/SharedMedia)
 *   共用同一队列, 不再各自节流/全量并发
 * - G1/G2 分域并发 (R40 FIX-08): 按大小分两类槽域 — 大文件 (>20MB) 至多 MAX_LARGE_CONCURRENT
 *   槽, 小文件至多 MAX_SMALL_CONCURRENT 槽; 防大视频占满并发槽饿死媒体原图; 总量 3→4 保守
 *   提升批量下载吞吐 (详见常量段注释)
 * - 优先级调度: pump 每次取 priority 最大 (数字大优先) 的任务, 同优先级 FIFO (对齐 TDLib
 *   语义: td_api priority 1-32 数字越大越先; 实际档位 32>16>8>5>4>3>2>1 — 流式起播/播放
 *   窗口 32, 显式等待 16, 可见缩略图 8, 网格/预取 5~4, 贴纸/壁纸/故事/导出批 3, 头像 2, 兜底 1;
 *   头像 p2 属后台档, 由 TDLib 全局优先级队列自然保活, 不靠 pump 反序插队)
 * - 防重复: 已完成缓存 + 队列中/下载中合并 (同一 fileId 只发一次 downloadFile);
 *   在途去重时新请求优先级更高则升级队列任务并解除停滞跳过 (pump 重扫自动重排, F07-a)
 * - 停滞驱逐: 下载中 60s 无进度 → 标记跳过 (skipUntil) 重排队列, 到点自动重试,
 *   防并发槽被死任务占满 (F07-b)
 * - 切会话 (cancelPending): 只取消未开始排队任务, 保留高优号段 p>=16 (p16 显式下载/打开原图
 *   + p32 流式起播追片) 排队与全部已开始任务, 防"点视频切走再回来又要重下" (F07-c);
 *   低号段未开始即出队 — 未开始任务从未发 downloadFile, 零字节损耗, 新会话槽位即时释放
 * - 失败状态正确传播: 下载失败/不可下载/超时 → reject + 任务标失败 (可手动重试)
 * - cancel(fileId): 真终止 (R49 F14) — 队列移除 + 任务记录删除 + TDLib cancelDownloadFile
 *   停止传输 + deleteFile 清除本地部分数据, 与 pause() 彻底分流 (pause 保留部分数据供 resume 续传)
 * - removeFile(fileId): 本地文件清理联动 (R49 F68, B03-11) — 删消息场景下清 TDLib 本地缓存 +
 *   移除 paths/tasks/pending 记录 (在途作废), 防过期引用致 UI 误判"已下载"
 *   (MediaViewer 中央下载按钮不显示的卡死点); updateFile 对"本地文件被外部清理"
 *   (optimizeStorage) 亦有感知分支自动移除 paths (见 ensureSubscribed)
 * - reset(): 多账号切换时清空缓存 (不同账号 fileId 可能重复)
 * - FIX-07-1 决策 (保守): TDLib 实有真暂停 toggleDownloadIsPaused (td_api.tl:13848),
 *   但仅对 addFileToDownloads 下载列表内文件生效; 而列表下载独立于 downloadFile
 *   ("independent of download using downloadFile", td_api.tl:13838), cancelDownloadFile
 *   无法停止 → 混用即双路下载竞争 (07-12)。故维持 cancelDownloadFile + status=3
 *   模拟暂停 (部分数据留缓存, resume 续传), 详细决策见 report-R11-fix07-1.md
 * - FIX-07-9 流式播放 (07-9): downloaded_prefix_size 检测 (updateFile 事件 + 专用方法
 *   getFileDownloadedPrefixSize 兜底探测) + readFilePart 前缀读取封装; awaitStreamPrefix
 *   供播放器"前缀就绪即起播" (边下边播), 失败降级现有等全量语义;
 *   onPrefixWatermark 水位到达通知 (坑19 续播: fdSrc 播增长文件提前 EOF 后补水位续播,
 *   ≤5Hz 合并, 见方法注释)
 */
export class MediaStore {
  private static instance: MediaStore;
  // R40 FIX-08 (G1/G2): 分队列并发 —— 总量 3→4 (G2 保守 +1), 按大小分两类槽域:
  // 大文件 (>20MB) 至多 2 槽, 小文件至多 3 槽 (V4 契约 2.4.3 规则 3: 1→2, 防两条自动
  // 大视频互相堵死; PlaySlot 仍必须有 — 播放焦点文件不占大槽计数 + p≥16 可抢占 p<16)。
  // 防大视频占满全部槽位饿死媒体原图 (Android 参考: 大 2 / 小 5 × 5 DC; 本端 TDLib
  // downloadFile 自带内部队列, 客户端槽位主要控 UI 回调压力, +1 保守不增加连接压力)
  private static readonly MAX_CONCURRENT: number = 4;
  private static readonly MAX_SMALL_CONCURRENT: number = 3;
  private static readonly MAX_LARGE_CONCURRENT: number = 2;
  /** G1 大文件阈值: 单文件 > 20MB 判大文件 (对齐 Android FileLoader.java:924), 走大槽域 */
  private static readonly LARGE_FILE_THRESHOLD: number = 20 * 1024 * 1024;
  // 单文件等待超时: 60s → 300s (用户反馈大文件/慢网 60s 内下不完被误判失败, 转圈/播放失败;
  // 超时后另有周期兜底查询与保留监听继续等待, 见 waitForFile; 自适应超时待后续优化)
  private static readonly WAIT_TIMEOUT_MS: number = 300000;
  // 停滞判定: 下载中 60s 无 updateFile 进度事件 → 视为停滞, 标记跳过重排队列 (F07-b)
  private static readonly STALL_DETECT_MS: number = 60000;
  // 停滞任务跳过时长: 释放槽位给其他任务, 到点自动重试
  private static readonly STALL_SKIP_MS: number = 30000;
  // 停滞重试上限: 连续停滞超限落定失败 (防永久停滞文件无限重试, R07)
  private static readonly STALL_MAX_RETRIES: number = 3;
  // FIX-07-9 流式前缀: 阈值下限 (小文件/未知大小文件的前缀门槛, 256KB)
  private static readonly STREAM_PREFIX_MIN: number = 256 * 1024;
  // FIX-07-9 流式前缀: 阈值上限 (大文件按 5% 计算后封顶 2MB, 防大视频等 100MB 才起播)
  private static readonly STREAM_PREFIX_MAX: number = 1024 * 1024;   // R6-9: 2MB→1MB — 对齐 DATASRC_HEAD_CHUNK, 起播水位即头窗口
  // FIX-07-9 流式前缀: 等待超时 (超时由调用方降级现有"等全量"语义, 防慢网/死任务悬挂)
  private static readonly STREAM_PREFIX_TIMEOUT_MS: number = 12000;   // R6-9: 8→12s — 慢网 (250KB/s) 下 1MB 阈值 8s 内下不满会被误降级全量
  // FIX-07-9 流式前缀: 兜底探测周期 (getFileDownloadedPrefixSize 轮询, 事件稀疏时用)
  private static readonly STREAM_PROBE_MS: number = 2000;
  // R63-B2 视频流式起播档 (真机塌线实锤): 阈值 = 文件大小 12%, 下限 3MB / 上限 64MB —
  // 音频/通用档 min(1MB, 5%) 对视频水位过低 → 播放追上下载 → dataSrc 回调连续无新字节
  // 返回 -2 → AVPlayer error → 播放器实例重链 (release 旧实例+重绑同一 surfaceId)
  // → 窗口 surface 几何退化 ("画面塌成一条线"); 视频档水位抬高到 12% 使下载保持领先
  private static readonly VIDEO_PREFIX_RATIO: number = 0.12;
  private static readonly VIDEO_PREFIX_MIN: number = 3 * 1024 * 1024;
  private static readonly VIDEO_PREFIX_MAX: number = 64 * 1024 * 1024;
  // R63-B2 视频档等待超时: 30s — 3MB 下限慢网 (250KB/s) 约需 12s, 给 30s 余量
  // (音频档 12s 对慢网大视频会误判超时降级全量, 故视频档独立超时)
  private static readonly VIDEO_PREFIX_TIMEOUT_MS: number = 30000;
  // R62 (契约 §4.5 / 坑 #22): updateFile → UI 进度节流间隔 (200ms = 5Hz,
  // 高频 updateFile 包合并为最新值广播, 防每包刷 UI)
  private static readonly PROGRESS_THROTTLE_MS: number = 200;

  private paths: Map<number, string> = new Map();                 // fileId → 本地路径 (完成)
  private pending: Map<number, Promise<string>> = new Map();      // 下载中/排队中 (调用方共享)
  private entries: Map<number, DownloadEntry> = new Map();        // 手动落定的承诺
  private queue: QueuedItem[] = [];                               // 全局调度队列
  /** V4 契约 2.4.3 PlaySlot: 播放焦点 fileId (-1=无焦点) — 当前正在播/查看器打开的文件
   *  不占普通大槽计数 (pump 豁免), 查看器打开期间暂停所有 p<16 在途大文件把带宽让给当前
   *  视频 (根因: p5 自动下载占住唯一大槽 → 用户点开的 p32 视频空转 "点下载没反应/缓存极慢") */
  private playFocusFileId: number = -1;
  private activeCount: number = 0;
  /** G1 分域并发计数 (R40 FIX-08): 大/小文件域各自已占用槽数, 与 activeCount 同步增减
   *  (pump 启动 +1, startDownload finally 释放 -1, reset 归零) */
  private activeLargeCount: number = 0;
  private activeSmallCount: number = 0;
  /** 停滞检测: fileId → 最近一次 updateFile 进度事件时间 (waitForFile 兜底探测用, F07-b) */
  private lastProgress: Map<number, number> = new Map();
  /** 停滞检测 (R56 M4): fileId → 最近一次观测的 downloaded_size 字节数。
   *  与 lastProgress 配合: 60s 无事件**且**字节无增长才判停滞 — 慢网下 TDLib 事件稀疏
   *  (下载仍在进行但事件间隔 >60s) 不再被误判停滞重排 (原 60s 无事件即停滞会误伤慢网大文件)。 */
  private lastBytes: Map<number, number> = new Map();
  /** 队列仅剩停滞跳过任务时的补位重试定时器 (pump 到点自唤醒, 单定时器复用) */
  private repumpTimer: number = -1;
  /** 账号代际: reset()/dispose() 递增; waitForFile 在途链按代际作废,
   *  防切号后旧链被新账号同号 fileId 的事件/兜底查询落定 (跨账号串路径) */
  private epoch: number = 0;
  private tasks: Map<number, DownloadTask> = new Map();           // 任务记录 (下载管理)
  private subscribed: boolean = false;
  /** FileRegistry 进度事件回调引用 (用于 dispose 退订, 防账号切换监听器泄漏) */
  private updateCb: (fileId: number, entry: FileEntry) => void = () => {};
  /** FileRegistry 进度事件取消函数 */
  private progressUnsub: (() => void) | null = null;
  /** tasks 记录上限 (质量红线 5: Map 必须有上限, 防长期累积) */
  private static readonly MAX_TASKS: number = 1000;
  /** paths 缓存上限 (同上) */
  private static readonly MAX_PATHS: number = 5000;
  /** 任务变更监听 (下载管理面板事件驱动, 替代 2s 轮询) */
  private taskListeners: Set<() => void> = new Set();
  /** 按 fileId 的下载进度监听 (气泡内百分比; key=fileId, value=回调) */
  private progressListeners: Map<number, Set<(downloaded: number, size: number) => void>> = new Map();
  /** R62 进度节流: fileId → 最新进度暂存 (200ms 合并广播; 终态立即冲刷) */
  private progressDirty: Map<number, ProgressDirty> = new Map();
  /** R62 进度节流: 合并广播定时器 (单定时器复用, 与 repumpTimer 同款) */
  private progressTimer: number = -1;
  /** 坑19 续播 (REFERENCE §4.2③/§6.2-19): fileId → 前缀水位订阅条目 —
   *  downloaded_prefix_size 到达阈值即通知 MediaPlayer 续播 (fdSrc 播增长文件提前 EOF=缓冲);
   *  一次一档触发即移除, 调用方收到后更新阈值重订; cancel/removeFile/pause/切号清理 */
  private watermarks: Map<number, WatermarkEntry[]> = new Map();
  /** 坑19 续播: 水位节流暂存 (fileId → 最新已下载前缀; 与进度节流同款 200ms=≤5Hz 合并,
   *  契约 §4.5/坑22; 终态立即冲刷) */
  private watermarkDirty: Map<number, number> = new Map();
  /** 坑19 续播: 水位合并广播定时器 (单定时器复用) */
  private watermarkTimer: number = -1;

  onTasksChanged(cb: () => void): void {
    this.taskListeners.add(cb);
  }

  removeTasksChanged(cb: () => void): void {
    this.taskListeners.delete(cb);
  }

  /** 订阅某 fileId 下载进度 (updateFile 事件驱动, 0-100% 展示用)。
   *  返回退订函数 (调用方 aboutToDisappear/aboutToReuse 必须调用, 防复用池泄漏)。 */
  onDownloadProgress(fileId: number, cb: (downloaded: number, size: number) => void): () => void {
    let set = this.progressListeners.get(fileId);
    if (!set) {
      set = new Set();
      this.progressListeners.set(fileId, set);
    }
    set.add(cb);
    // 立即回推一次当前值 (已有部分下载时 UI 首帧即有进度)
    const task = this.tasks.get(fileId);
    if (task) {
      cb(task.downloaded, task.size);
    }
    return () => {
      const s = this.progressListeners.get(fileId);
      if (s) {
        s.delete(cb);
        if (s.size === 0) this.progressListeners.delete(fileId);
      }
    };
  }

  /** 记录进度到节流暂存 (updateFile 回调中调用; 契约 §4.5 updateFile ≤5Hz —
   *  高频包只留最新值, 200ms 合并广播一次; 终态由 flushProgressNow 立即冲刷) */
  private notifyProgress(fileId: number, downloaded: number, size: number): void {
    this.progressDirty.set(fileId, { downloaded: downloaded, size: size });
    if (this.progressTimer < 0) {
      this.progressTimer = setTimeout(() => {
        this.progressTimer = -1;
        this.flushProgress();
      }, MediaStore.PROGRESS_THROTTLE_MS) as number;
    }
  }

  /** 冲刷暂存进度到监听者 (定时到点 / 终态立即调用) */
  private flushProgress(): void {
    const dirty = this.progressDirty;
    this.progressDirty = new Map();
    dirty.forEach((v: ProgressDirty, fid: number) => {
      this.broadcastProgress(fid, v.downloaded, v.size);
    });
  }

  /** 终态立即冲刷: 取消待触发定时器并广播暂存 (完成/失败不滞后一个节流周期) */
  private flushProgressNow(): void {
    if (this.progressTimer >= 0) {
      clearTimeout(this.progressTimer);
      this.progressTimer = -1;
    }
    this.flushProgress();
  }

  /** 实际派发到监听者 (onDownloadProgress 首帧直推与节流冲刷共用) */
  private broadcastProgress(fileId: number, downloaded: number, size: number): void {
    const set = this.progressListeners.get(fileId);
    if (!set) return;
    for (const cb of set) {
      try {
        cb(downloaded, size);
      } catch (e) {
        // 忽略单个监听器异常
      }
    }
  }

  private notifyTasks(): void {
    for (const cb of this.taskListeners) {
      try {
        cb();
      } catch (e) {
        // 忽略单个监听器异常
      }
    }
  }

  static getInstance(): MediaStore {
    if (!MediaStore.instance) {
      MediaStore.instance = new MediaStore();
    }
    return MediaStore.instance;
  }

  /** FileRegistry 进度事件订阅 (进度/完成/失败回填任务记录), 惰性一次。
   *  文档 §3.2: updateFile 唯一消费者是 FileRegistry; 下载队列经其进度事件取数,
   *  不再直订 TDLib update 流。回调存为实例字段, dispose() 可退订。 */
  private ensureSubscribed(): void {
    if (this.subscribed) return;
    this.subscribed = true;
    this.updateCb = (fileId: number, entry: FileEntry): void => {
      // R49 F68 (B03-11): 本地文件被外部清理感知 — optimizeStorage/deleteFile 后 TDLib
      // 回推 updateFile (path 清空 + is_downloading_completed 翻 false), 移除 paths/tasks
      // 记录: 防过期引用致 UI 误判"已下载" (MediaViewer.curNeedDownload 依赖 paths 判定,
      // 过期即中央下载按钮不显示, 用户无重新下载入口的卡死点); 在途下载 (active) 与本分支
      // 互斥, 不误伤进行中任务 (下载中路径可能暂为空, active=true 放行)
      const fCompleted = entry.isDownloadingCompleted;
      const fActive = entry.isDownloadingActive;
      const fPath = entry.localPath;
      // 前提声明 (03-tdlib-media-proxy R49 F68): 本分支仅对"此前已下载完成"的文件触发 —
      // path 清空 = 本地文件被外部清理 (optimizeStorage/deleteFile)。队列中未开始的任务
      // 必然无 paths 记录 (download() 入队前先删失效路径, 见 download L486-500), 且未开始
      // 任务不会有 updateFile 事件, 故此处 tasks.delete(fid) 不会误删排队中任务记录;
      // 若未来改为"入队时保留 paths", 需在本分支补队列扫描, 勿直接删除任务记录。
      if (!fCompleted && !fActive && fPath.length === 0 && this.paths.has(fileId)) {
        this.paths.delete(fileId);
        this.tasks.delete(fileId);
        // R61 (P1-1): 死代码修复 — 原为裸表达式 fid, lastProgress 只增不删 (内存泄漏)
        this.lastProgress.delete(fileId);
        this.lastBytes.delete(fileId);
        this.clearWatermarks(fileId);   // 坑19: 本地文件被外部清理 → 水位订阅作废 (防续播已删文件)
        this.notifyTasks();
        return;
      }
      const task = this.tasks.get(fileId);
      if (!task) return;
      task.downloaded = entry.downloadedSize;
      // FIX-07-9: 已下载前缀字节 (流式前缀判定; localFile 字段 td_api.h:18090)
      task.prefixSize = entry.downloadedPrefixSize;
      // 坑19 续播 (REFERENCE §6.2-19): downloaded_prefix_size 水位到达 → 通知播放器续播
      // (fdSrc 播增长文件提前 EOF=缓冲; 与进度同款 ≤5Hz 合并, 见 onPrefixWatermark)
      this.notifyWatermark(fileId);
      this.lastProgress.set(fileId, Date.now());   // 停滞检测: 有进度事件即视为有进度
      this.lastBytes.set(fileId, task.downloaded); // 停滞检测 (R56 M4): 记录当前字节, 与事件时间双基准
      if (task.size <= 0) {
        task.size = entry.size;   // size 未知时从条目回填
      }
      // V4 契约 2.5 规则 1: 进度广播只认 downloaded_prefix_size / expected_size —
      // 禁止 downloaded_size (多窗口/改区间后可能含洞虚高到 90% 却播不动); 本端单窗口
      // 顺序下载下两者等价, 消费方 (气泡/查看器/下载面板) 统一按前缀口径
      this.notifyProgress(fileId, task.prefixSize, task.size);  // V10 (V5-2)
      const completed = entry.isDownloadingCompleted;
      if (completed) {
        // R6: 完成前校验落盘字节数 = 期望 (task.size 优先, 缺省 FileRegistry expectedSize/size) —
        // TDLib 报 completed 但磁盘文件不完整 (被截断/窗口残留/复用 fileId) 会以"假完整"进入
        // DecisionGate A 分支 fdSrc → prepare 挂 30s 黑屏 ("下载成功但播放失败"的源头之一)。
        // 不匹配: 标失败 (下载面板可重试), 不写 paths (调用方按未完成走 B 分支重下)
        const diskSize: number = this.diskSizeOfComplete(fileId, entry.localPath);
        if (diskSize < 0) {
          L.warn('download 假完成 fid=%{public}d expected=%{public}d — 标失败待重下',
            fileId, task.size);
          task.status = 2;
          task.path = '';
          this.paths.delete(fileId);
          this.lastProgress.delete(fileId);
          this.lastBytes.delete(fileId);
          this.flushProgressNow();
          this.notifyTasks();
          return;
        }
        task.status = 1;
        task.path = entry.localPath;
        this.paths.set(fileId, task.path);
        this.trimPaths();
        L.info('download complete fid=%{public}d size=%{public}d path=%{public}s', fileId, diskSize, task.path);
        // R61 (P1-1): 死代码修复 — 完成后同步移除停滞基准 (lastProgress)
        this.lastProgress.delete(fileId);
        this.lastBytes.delete(fileId);   // 停滞检测: 完成后移除, 防 Map 无限增长
        this.flushProgressNow();   // R62: 终态立即冲刷 (100% 不滞后, 气泡/查看器即时收尾)
        this.flushWatermarksNow();   // 坑19: 完成即全量水位, 立即通知 (续播不滞后一个节流周期)
        this.notifyTasks();   // 完成事件驱动下载面板刷新
        return;
      }
      // 失败检测: 既不活动也未完成且不可下载 → 任务标记失败 (下载管理面板可重试)
      const active = entry.isDownloadingActive;
      const canDownload = entry.canBeDownloaded;
      if (!active && !canDownload && task.status === 0) {
        task.status = 2;
        L.warn('download failed fid=%{public}d dl=%{public}d/%{public}d (不可下载)', fileId, task.downloaded, task.size);
        // R61 (P1-1): 死代码修复 — 失败后移除停滞基准 (lastProgress)
        this.lastProgress.delete(fileId);
        this.lastBytes.delete(fileId);
        this.flushProgressNow();   // R62: 终态立即冲刷 (进度条收尾, 不挂 200ms 空档)
        this.notifyTasks();   // H15
      }
    };
    this.progressUnsub = FileRegistry.get().observeFileProgress(this.updateCb);
  }

  /** paths 缓存淘汰 (上限 MAX_PATHS, FIFO 淘汰最早) */
  private trimPaths(): void {
    while (this.paths.size > MediaStore.MAX_PATHS) {
      const firstKey = this.paths.keys().next();
      if (firstKey.done) break;
      this.paths.delete(firstKey.value);
    }
  }

  /** tasks 淘汰 (上限 MAX_TASKS, 淘汰最早已完成任务; 进行中的保留) */
  private trimTasks(): void {
    if (this.tasks.size <= MediaStore.MAX_TASKS) return;
    // 优先淘汰已完成(status===1)和失败(status===2)的最早任务
    const toRemove: number[] = [];
    this.tasks.forEach((task: DownloadTask, fid: number) => {
      if (task.status !== 0) toRemove.push(fid);
    });
    for (let i = 0; i < toRemove.length && this.tasks.size > MediaStore.MAX_TASKS; i++) {
      this.tasks.delete(toRemove[i]);
    }
  }

  /** 记录下载任务 (下载管理面板可见)。重复调用时补全缺失的名称/大小
   *  (download() 会先以空名/0 注册, 调用方随后补真实信息)。 */
  recordTask(fileId: number, fileName: string, size: number): void {
    if (fileId <= 0) return;
    this.ensureSubscribed();
    const existing = this.tasks.get(fileId);
    if (existing) {
      // 已注册 (download() 先行): 仅补全缺失的 fileName/size, 不覆盖已有值
      if (existing.fileName.length === 0 && fileName.length > 0) {
        existing.fileName = fileName;
      }
      if (existing.size <= 0 && size > 0) {
        existing.size = size;
      }
      return;
    }
    this.tasks.set(fileId, {
      fileId: fileId, fileName: fileName, size: size,
      downloaded: 0, prefixSize: 0, path: '', status: 0,
    });
    this.trimTasks();
  }

  /** 下载任务列表 (下载管理面板) */
  getTasks(): DownloadTask[] {
    const list: DownloadTask[] = [];
    this.tasks.forEach((t: DownloadTask) => {
      list.push(t);
    });
    return list;
  }

  /** 清除任务记录 */
  clearTasks(): void {
    this.tasks.clear();
  }

  /** 同步查询本地路径 (UI 绑定用), 未完成返回空串 */
  getLocalPath(fileId: number): string {
    return this.paths.get(fileId) ?? '';
  }

  /** V4 契约 2.4.5 规则 4: 当前已下载前缀字节 (seek 水位判定; 无任务 → 0) */
  prefixSizeOf(fileId: number): number {
    const t = this.tasks.get(fileId);
    return t !== undefined ? t.prefixSize : 0;
  }

  /** V4 契约 2.4.3 规则 4: 追 playhead 改下载区间 (单窗口语义 — 同一 fileId 只有一个下载,
   *  禁止多 offset 并行「当多线程」; 仅改 TDLib 下载窗口让目标字节先就绪, 不新建任务/承诺) */
  requestRange(fileId: number, offset: number, priority: number = 32): void {
    if (fileId <= 0) return;
    const ent = this.entries.get(fileId);
    if (ent !== undefined && ent.started) {
      TDLibService.getInstance().downloadFile(fileId, priority, offset, 0).catch(() => {});
    }
  }

  hasLocal(fileId: number): boolean {
    return this.paths.has(fileId);
  }

  /** 本地文件完整判定 (v3 契约 §2.3 视频决策链 DecisionGate): fileId 对应本地文件
   *  存在且已下载完成 — 供查看器"path 非空且文件 complete → fdSrc 播放"分流。
   *  与 hasLocal 的区别: hasLocal 仅查 paths 缓存 (自动下载跳过等快判定用), 本方法额外做
   *  磁盘存在性校验 (R9-04 同款 accessSync, 语义同 download 缓存命中校验): 沙箱清理/应用升级
   *  后缓存路径失效时返回 false 并顺手删缓存条目 (自愈, 防 DecisionGate 把已失效的本地
   *  文件拖进 fdSrc 播放 → "视频播放失败")。同步薄查询, 起播路径单次调用无碍。 */
  /** R6: 落盘完整性校验 — TDLib 报 completed 不代表磁盘文件完整可用。返回磁盘字节数;
   *  -1 = 不通过 (文件缺失/0 字节/与期望不符)。期望取 task.size → FileRegistry
   *  expectedSize/size (均未知时只做 >0 校验)。isComplete/updateCb/waitForFile 三处共用。 */
  private diskSizeOfComplete(fileId: number, path: string): number {
    if (path.length === 0) {
      return -1;
    }
    let expected = 0;
    const t = this.tasks.get(fileId);
    if (t !== undefined && t.size > 0) {
      expected = t.size;
    } else {
      const reg = FileRegistry.get().getEntry(fileId);
      if (reg !== undefined) {
        expected = reg.expectedSize > 0 ? reg.expectedSize : reg.size;
      }
    }
    try {
      const sz: number = fs.statSync(path).size;
      if (sz > 0 && (expected <= 0 || sz === expected)) {
        return sz;
      }
      L.warn('假完整 fid=%{public}d disk=%{public}d expected=%{public}d path=%{public}s',
        fileId, sz, expected, path);
      return -1;
    } catch (e) {
      L.warn('假完整 fid=%{public}d stat 失败 path=%{public}s', fileId, path);
      return -1;
    }
  }

  isComplete(fileId: number): boolean {
    const path = this.paths.get(fileId);
    if (path === undefined || path.length === 0) {
      return false;
    }
    // R6: 统一走 diskSizeOfComplete — 存在 + >0 字节 + 与期望一致 (v5 契约 4.2 坑 #65 的
    // 字节级强化, 0 字节/被截断均当未完成, 删缓存条目自愈, 调用方走未完成分支重下)
    if (this.diskSizeOfComplete(fileId, path) > 0) {
      return true;
    }
    this.paths.delete(fileId);
    return false;
  }

  /** 下载到本地, 返回本地路径 (失败 reject, 调用方自行 catch) */
  download(fileId: number, priority: number = 1): Promise<string> {
    if (fileId <= 0) {
      return Promise.reject(ERR_INVALID);
    }
    const done = this.paths.get(fileId);
    if (done !== undefined) {
      // R9-04: 缓存命中校验磁盘存在性 (沙箱清理/应用升级后路径失效, 直接返回会致调用方死循环) —
      // 失效则删缓存按新任务重下
      try {
        // 官方语义: fs.accessSync(path) 同步校验沙箱路径存在/可访问 (不存在或无权限
        // 抛错) — catch 视为缓存失效, 删缓存按新任务重下 (R9-04)
        if (fs.accessSync(done)) {
          L.info('download cache-hit fid=%{public}d pri=%{public}d', fileId, priority);
          return Promise.resolve(done);
        }
        this.paths.delete(fileId);
      } catch (e) {
        this.paths.delete(fileId);
      }
    }
    const inflight = this.pending.get(fileId);
    if (inflight !== undefined) {
      // 在途去重 (F07-a): 新请求优先级更高 (数字大) 则升级队列任务并解除停滞跳过 —
      // pump 按最大 priority 线性扫描, 改值即自动重排; 已开始 (started) 的任务维持当前请求
      const ent = this.entries.get(fileId);
      if (ent && !ent.started) {
        for (let i = 0; i < this.queue.length; i++) {
          if (this.queue[i].fileId === fileId && priority > this.queue[i].priority) {
            this.queue[i].priority = priority;
            this.queue[i].skipUntil = 0;   // 用户重新发起 → 解除停滞跳过, 立即恢复调度
            // R07 回归修复: 同步更新 entry.priority — cancelPending 按 ent.priority 判定
            // 保留策略 (p>=16), 旧值 (如 p8) 会让升级后的视频被切会话误取消
            ent.priority = priority;
            break;
          }
        }
      }
      this.pump();   // 升级/解除跳过后立即重调度 (有空槽则马上启动)
      return inflight;
    }
    // 新任务: 统一记录任务 (语音/音乐等此前无进度展示的文件也有百分比) → 建承诺 → 入队 → 触发调度
    this.recordTask(fileId, '', 0);
    L.info('download enqueue fid=%{public}d pri=%{public}d', fileId, priority);
    const entry = this.createEntry(priority);
    this.entries.set(fileId, entry);
    const promise = new Promise<string>((res: (p: string) => void, rej: (e: Object) => void) => {
      entry.resolve = res;
      entry.reject = rej;
    });
    this.pending.set(fileId, promise);
    // R40 FIX-08 G1: 入队即按已登记大小冻结大小域分类 (调用方多先 recordTask 带真实 size,
    // 如 History.ets:1477; 未知 (0) 归小文件域 — 小域槽多不饿死, 分类冻结不再随 size 回填漂移)
    const qTask = this.tasks.get(fileId);
    const qLarge = qTask !== undefined && qTask.size > MediaStore.LARGE_FILE_THRESHOLD;
    this.queue.push({ fileId: fileId, priority: priority, skipUntil: 0, large: qLarge });
    this.pump();
    return promise;
  }

  /**
   * 体验级流式 (F06/B01): 以指定优先级 (数字大优先) 发起/升级下载, 供"点击播放未下载视频"等即时播放诉求。
   * 队列未开始/已完成路径由 download 内在的"在途去重+优先级升级"机制覆盖 (F07-a);
   * 本方法补齐两处即时播放专属语义:
   * - 已在途 → 以新优先级重发 TDLib downloadFile 更新其内部优先级 (TDLib 对活动下载仅更新
   *   优先级不中断传输; 完成事件仍由原 waitForFile 监听落定), 复用同一承诺
   * - 已暂停 (status=3) → 恢复为下载中再发起 (对齐 resume 语义, 防下载面板任务永久显示"已暂停")
   * - 无在途任务 → 等价 download(fileId, priority)
   */
  upgrade(fileId: number, priority: number = 1): Promise<string> {
    const ent = this.entries.get(fileId);
    if (ent && ent.started) {
      // 已在途: 重发 downloadFile 更新 TDLib 内部优先级 (不中断传输)
      TDLibService.getInstance().downloadFile(fileId, priority).catch(() => {});
    }
    const task = this.tasks.get(fileId);
    if (task && task.status === 3) {
      task.status = 0;
    }
    return this.download(fileId, priority);
  }

  /** 重试失败任务 (下载管理面板/UI 重试按钮) — 用户显式等待, 默认显式档 p16
   *  (R8 翻转后数字大=高优先; p1 最低档留给背景/兜底; 调用方仅 DownloadsPanel/TGFileBubble) */
  retry(fileId: number, priority: number = 16): Promise<string> {
    const task = this.tasks.get(fileId);
    if (task) {
      task.status = 0;
      task.downloaded = 0;
      task.path = '';
    }
    return this.download(fileId, priority);
  }

  /**
   * 取消下载 (R49 F14): 真正终止任务, 与 pause() 彻底分流。
   * 旧实现与 pause() 同源 (R48 A07-1 面板注释自认): 仅置 status=3 "已暂停" + cancelDownloadFile,
   * "取消下载"落点与"暂停"无差别, 且部分数据残留缓存。本实现:
   * - 队列中未开始的直接移除; 已开始的调 TDLib cancelDownloadFile 停止传输
   * - 任务记录从面板移除 (不再有"已暂停"残留; 与 pause() 的 status=3 落点区分两态)
   * - 删除本地部分文件 (TDLib deleteFile 清缓存, 取消后不保留任何现场, 再点重新全量下载;
   *   P3: 删后同步 ImageDecodeCache.invalidate 失效解码缓存)
   * - 在途承诺统一落定 ERR_CANCELLED (调用方 catch 守卫不变, R26-C7 方案 A)
   * pause() 保留已下载字节供 resume() 续传, 本方法不保留。
   */
  async cancel(fileId: number): Promise<void> {
    this.queue = this.queue.filter((q: QueuedItem): boolean => q.fileId !== fileId);
    this.clearWatermarks(fileId);   // 坑19: 取消即终止下载, 水位订阅作废 (防续播死链)
    const task = this.tasks.get(fileId);
    if (task) {
      // 真终止: 任务记录直接从面板移除 (旧实现置 status=3 导致"取消下载"落点为"已暂停")
      this.tasks.delete(fileId);
    }
    const ent = this.entries.get(fileId);
    if (ent) {
      // 落定在途承诺 (调用方立即收到取消, 不再等下载超时) 并移除队列记录 —
      // 必须先于 TDLib 停止请求: waitForFile 的 isCancelled 判定依赖 entries/pending,
      // 否则停止请求返回前到达的 updateFile 事件被忽略, 在途链将悬挂至 WAIT_TIMEOUT_MS (R33)
      ent.reject(ERR_CANCELLED);
      this.pending.delete(fileId);
      this.entries.delete(fileId);
      // R61 (P1-1): 死代码修复 — 取消时移除停滞基准 (lastProgress)
      this.lastProgress.delete(fileId);
      this.lastBytes.delete(fileId);
    }
    if (ent && ent.started) {
      // 已开始: 通知 TDLib 停止 (only_if_pending=false 也中止活动下载);
      // 停止触发的 updateFile 事件会命中已移除的 entries → waitForFile 立即落定释放并发槽位
      try {
        await TDLibService.getInstance().cancelDownloadFile(fileId, false);
      } catch (e) {
        // 取消失败忽略 (TDLib 会自然结束)
      }
    }
    // 删本地部分文件: 任务未完成 (status 0/3 或记录已被清空) 时清除 TDLib 缓存中的部分数据 —
    // 已暂停任务 (status=3) 的缓存前缀一并清除 (取消=不保留任何现场, 续传语义只属于 pause);
    // 已完成 (status=1) 不删 (面板不提供已完成任务取消入口, 防误删已下载文件)
    if (task === undefined || task.status !== 1) {
      try {
        await TDLibService.getInstance().deleteFile(fileId);
      } catch (e) {
        // 删除失败忽略 (文件可能已被 TDLib 清理/无缓存)
      }
      // R52 P3: 本地文件已删 (或本就无缓存) → 解码级图片缓存同步失效 —
      // 释放该 fileId 全部档位 PixelMap (部分数据已清, 旧解码残留无意义; 幂等无副作用)
      ImageDecodeCache.getInstance().invalidate(fileId);
    }
    this.notifyTasks();
  }

  /**
   * 删除本地文件 (R49 F68, B03-11): 删消息联动清理入口 — 消息已不在会话内,
   * 本地缓存文件不可再触达, 一并清除 TDLib 缓存与客户端记录:
   * - paths 记录移除 (UI 立即恢复"未下载"判定: MediaViewer 中央下载按钮重新显示,
   *   SharedMediaPanel/TGVideoBubble/AlbumCell/hasLocal 跳过自动下载等不再误判"已下载")
   * - tasks/pending/entries/queue 移除, 在途下载作废 (与 cancel() 同款真终止语义:
   *   先落定在途承诺再发 TDLib 停止请求, 防在途链悬挂 R33)
   * - 调 TDLib deleteFile 清本地缓存 (已完成文件与部分数据一并清除)
   * 已完成文件也删除 (与 cancel 的"已完成不删"不同 — 删消息场景本地不留任何现场)。
   * 文件删除后同步 ImageDecodeCache.invalidate (P3 接线: 解码缓存不再持有已删文件的 PixelMap)
   * 与 ByteRangeMapRegistry.removeFile (R8 #24: 流式 byte-range 表随文件删除清理, 防已删文件
   * 的陈旧"已确认"区间被 ByteSource 误判命中继续读)。
   */
  async removeFile(fileId: number): Promise<void> {
    if (fileId <= 0) return;
    const ent = this.entries.get(fileId);
    if (ent) {
      // 与 cancel() 同序: 先落定在途承诺再发 TDLib 停止请求, 防在途链悬挂 (R33)
      ent.reject(ERR_CANCELLED);
      this.pending.delete(fileId);
      this.entries.delete(fileId);
      // R61 (P1-1): 死代码修复 — 取消/暂停时移除停滞基准 (lastProgress)
      this.lastProgress.delete(fileId);
      this.lastBytes.delete(fileId);
    }
    this.queue = this.queue.filter((q: QueuedItem): boolean => q.fileId !== fileId);
    this.clearWatermarks(fileId);   // 坑19: 文件已删, 水位订阅作废 (防续播已删文件)
    this.tasks.delete(fileId);
    this.paths.delete(fileId);   // B03-11: paths 记录必须同步移除, 否则 UI 误判"已下载"
    if (ent && ent.started) {
      try {
        await TDLibService.getInstance().cancelDownloadFile(fileId, false);
      } catch (e) {
        // 取消失败忽略 (TDLib 会自然结束)
      }
    }
    try {
      await TDLibService.getInstance().deleteFile(fileId);
    } catch (e) {
      // 删除失败忽略 (文件可能已被 TDLib 清理/无缓存)
    }
    // R52 P3: 本地文件已删除 (删消息场景) → 解码级图片缓存同步失效 —
    // 释放该 fileId 全部档位 PixelMap: 防陈旧解码残留驻留内存, 防 fileId 被 TDLib
    // 回收重新分配后旧解码串显; 消息已删, 无 UI 再绑定该 fileId, release 安全
    ImageDecodeCache.getInstance().invalidate(fileId);
    // R8 #24: 流式 byte-range 表随文件删除清理 (防 ByteSource 命中已删文件的陈旧"已确认"区间)
    ByteRangeMapRegistry.get().removeFile(fileId);
    this.notifyTasks();
  }

  /** 切会话: 取消未开始排队任务, 保留高优号段 p>=16 (p16 显式下载/打开原图 + p32 流式起播追片)
   *  排队任务与全部已开始任务 — 防"点视频切走再回来又要重下" (用户显式等待中的下载/播放中
   *  追片继续, 不中断)。低号段 (p1/p2/p4/p8) 未开始即出队: 未开始任务从未发 downloadFile,
   *  零字节损耗, 新会话槽位即时释放 (已开始任务不受影响, 不浪费已下字节)。
   *  被取消任务 resolve('') 落定 (调用方空路径走占位/无操作路径, 复用守卫保证不串状态)。 */
  cancelPending(): void {
    // 队列只保留 p>=16 高优号段排队任务 (p<16 未开始直接出队; 已开始任务本就不在队列)
    this.queue = this.queue.filter((q: QueuedItem): boolean => q.priority >= 16);
    // 落定所有被取消 (p<16 未开始) 任务的在途承诺并清理记录
    const toRemove: number[] = [];
    this.entries.forEach((ent: DownloadEntry, fid: number) => {
      if (ent.started || ent.priority >= 16) return;   // 已开始 / p>=16 高优号段: 保留
      // 未开始任务同步标为已暂停 (切会话专属语义, 与用户取消下载无关; R49 F14 后 cancel 不再置 status=3):
      // 否则下载面板该任务永久显示"下载中" (回归复核 P2)
      const task = this.tasks.get(fid);
      if (task && task.status === 0) {
        task.status = 3;
      }
      ent.resolve('');
      this.pending.delete(fid);
      toRemove.push(fid);
    });
    for (let i = 0; i < toRemove.length; i++) {
      this.entries.delete(toRemove[i]);
    }
    this.notifyTasks();
  }

  /**
   * 暂停下载 (FIX-07-1 决策: 保守方案, 模拟暂停语义; R49 F14 起与 cancel() 彻底分流 —
   * pause 保留部分数据供 resume 续传, cancel 走真终止删除任务与本地部分文件)。
   * 调研结论: TDLib 有 toggleDownloadIsPaused (td_api.tl:13848), 但仅对 addFileToDownloads
   * 下载列表内文件生效; 而列表下载与 downloadFile 独立 (td_api.tl:13838 官方注释
   * "The downloading is independent of download using downloadFile"), 即 cancelDownloadFile
   * 停不掉列表下载 → 混用会出现"暂停后仍在下载"的双路竞争 (07-12); 全量切换
   * addFileToDownloads 模型需 chat_id/message_id 契约改造 (现 47 处调用方仅传 fileId)
   * 与 TDLibService 封装, 超出本任务所有权 (仅 MediaStore.ets), 归 07-12 独立轮。
   * 故维持: cancelDownloadFile 停止传输 + 已下载字节留在 TDLib 本地缓存 + status=3 标记,
   * resume() 重新 downloadFile 时从已有偏移续传。队列中未开始的直接标暂停 (不发起下载)。
   */
  async pause(fileId: number): Promise<void> {
    this.queue = this.queue.filter((q: QueuedItem): boolean => q.fileId !== fileId);
    this.clearWatermarks(fileId);   // 坑19: 暂停即停止传输, 水位订阅作废 (resume 后按需重订)
    const task = this.tasks.get(fileId);
    if (task && task.status === 0) {
      task.status = 3;
      task.path = '';
    }
    const ent = this.entries.get(fileId);
    if (ent) {
      // 落定在途承诺 (调用方收到"暂停"错误, 由 UI 决定是否 resume) —
      // 与 cancel() 同款顺序: 先移除 entries/pending 再发 TDLib 停止请求, 防在途链悬挂 (R33)
      ent.reject(ERR_CANCELLED);
      this.pending.delete(fileId);
      this.entries.delete(fileId);
      // R61 (P1-1): 死代码修复 — 取消/暂停时移除停滞基准 (lastProgress)
      this.lastProgress.delete(fileId);
      this.lastBytes.delete(fileId);
    }
    if (ent && ent.started) {
      // 已开始: 取消 TDLib 下载请求 (文件部分数据留在 TDLib 缓存, resume 续传)
      try {
        await TDLibService.getInstance().cancelDownloadFile(fileId, false);
      } catch (e) {
        // 忽略
      }
    }
    this.notifyTasks();
  }

  /** 恢复下载 (已暂停任务)。重新 downloadFile, TDLib 从已下载偏移续传。 */
  resume(fileId: number, priority: number = 1): Promise<string> {
    const task = this.tasks.get(fileId);
    if (task && task.status === 3) {
      task.status = 0;
    }
    return this.download(fileId, priority);
  }

  // ==================== FIX-07-9 流式播放前缀 (07-9) ====================

  /**
   * 前缀水位到达通知 (坑19 续播, REFERENCE §4.2③ / §6.2-19 / §2 表 "fdSrc 播增长文件"):
   * fdSrc 的 length 在赋值时刻锚定文件大小, 播放增长中的 TDLib 部分文件会"提前 EOF" —
   * 调用方 (MediaPlayer) 把该 EOF 当缓冲而非失败, 以更高阈值重订本订阅,
   * downloaded_prefix_size 水位到达即收到回调 (prefixSize = 通知时刻最新已下载前缀),
   * 随后 reset/prepare 续播保留 position, 不再降级"等全量从头重播"。
   * - 事件驱动: 仅 updateFile 回填 downloaded_prefix_size 时判定 (契约 §1.1 单通道, 无轮询);
   *   订阅时前缀已越过阈值立即排队通知 (防"晚订错过水位")
   * - 一次一档: 每条订阅阈值到达通知一次后自动移除 — 续播后以下一档阈值重订 (瀑布式),
   *   同一 fileId 同一时刻只应持有一条生效订阅 (单条订阅路径通知 ≤5Hz)
   * - 节流: 与进度广播共用 PROGRESS_THROTTLE_MS (200ms = ≤5Hz, 契约 §4.5/坑22) 合并,
   *   高频 updateFile 只留最新水位; 下载完成立即冲刷 (全量水位)
   * - 清理: cancel/removeFile/pause/外部删文件/切号 (reset) 时订阅与暂存自动清除
   * @param threshold 水位阈值 (相对文件头 0 偏移的字节数; 建议 ≥ 已消费位置 + 一个缓冲段,
   *   如 256KB — 与 STREAM_PREFIX_MIN 同量级)
   * @returns 退订函数 (播放链释放/停止时必须调用, 防条目残留)
   */
  onPrefixWatermark(fileId: number, threshold: number, cb: PrefixWatermarkListener): () => void {
    if (fileId <= 0 || threshold <= 0) {
      return () => {};
    }
    let list: WatermarkEntry[] | undefined = this.watermarks.get(fileId);
    if (!list) {
      list = new Array<WatermarkEntry>();
      this.watermarks.set(fileId, list);
    }
    const entry: WatermarkEntry = { threshold: threshold, cb: cb };
    list.push(entry);
    this.notifyWatermark(fileId);   // 订阅即查: 前缀已越过阈值 (晚订) 立即排队通知
    return () => {
      const l = this.watermarks.get(fileId);
      if (l) {
        const idx = l.indexOf(entry);
        if (idx >= 0) {
          l.splice(idx, 1);
        }
        if (l.length === 0) {
          this.watermarks.delete(fileId);
        }
      }
    };
  }

  /** 水位判定与节流入队 (onPrefixWatermark 订阅即查 / updateFile 回填共用):
   *  存在阈值 ≤ 当前已下载前缀的条目 → 最新水位入暂存并 (重) 启 200ms 合并定时器 (≤5Hz)。
   *  仅事件驱动 (updateFile 唯一通道), 不做轮询。 */
  private notifyWatermark(fileId: number): void {
    const list = this.watermarks.get(fileId);
    if (!list || list.length === 0) return;
    const task = this.tasks.get(fileId);
    const prefix = task ? task.prefixSize : 0;
    if (prefix <= 0) return;
    let hit = false;
    for (const entry of list) {
      if (entry.threshold <= prefix) {
        hit = true;
        break;
      }
    }
    if (!hit) return;
    // 节流: 只留最新水位, 200ms 合并广播一次 (契约 §4.5/坑22, ≤5Hz)
    const prev = this.watermarkDirty.get(fileId) ?? 0;
    if (prefix > prev) {
      this.watermarkDirty.set(fileId, prefix);
    }
    if (this.watermarkTimer < 0) {
      this.watermarkTimer = setTimeout(() => {
        this.watermarkTimer = -1;
        this.flushWatermarks();
      }, MediaStore.PROGRESS_THROTTLE_MS) as number;
    }
  }

  /** 冲刷暂存水位到监听者 (定时到点 / 下载完成立即调用)。
   *  触发即移除条目 (一次一档); 倒序迭代 + splice, 回调内重订 (push 尾部) 不干扰本轮 —
   *  重订条目若阈值仍 ≤ 水位, 等下一轮事件/冲刷再通知 (5Hz 节流边界)。 */
  private flushWatermarks(): void {
    const dirty = this.watermarkDirty;
    this.watermarkDirty = new Map();
    dirty.forEach((prefix: number, fileId: number) => {
      const list = this.watermarks.get(fileId);
      if (!list || list.length === 0) return;
      for (let i = list.length - 1; i >= 0; i--) {
        if (list[i].threshold <= prefix) {
          const entry = list[i];
          list.splice(i, 1);
          try {
            entry.cb(fileId, prefix);
          } catch (e) {
            // 忽略单个监听器异常 (与进度广播同款)
          }
        }
      }
      if (list.length === 0) {
        this.watermarks.delete(fileId);
      }
    });
  }

  /** 终态立即冲刷: 取消待触发定时器并广播暂存 (下载完成时调用 — 播放器立即收到全量水位
   *  续播, 不滞后一个节流周期; 语义同 flushProgressNow) */
  private flushWatermarksNow(): void {
    if (this.watermarkTimer >= 0) {
      clearTimeout(this.watermarkTimer);
      this.watermarkTimer = -1;
    }
    this.flushWatermarks();
  }

  /** 清理某 fileId 水位订阅与暂存 (cancel/removeFile/pause/外部删文件: 下载被终止或文件
   *  已失效, 水位通知不得再触达播放器 — 防续播死链; 消费方播放链释放亦应自行退订) */
  private clearWatermarks(fileId: number): void {
    this.watermarks.delete(fileId);
    this.watermarkDirty.delete(fileId);
  }

  /**
   * 查询文件已下载前缀字节数 (td_api.tl:13792 getFileDownloadedPrefixSize → FileDownloadedPrefixSize{size},
   * td_api.h:49500; offset = 从该偏移起算的前缀长度, R54 D1 流式窗口探测用, 默认 0 = 全文件前缀)。
   * 失败回退 getFile → local.downloaded_prefix_size (localFile td_api.h:18090)。
   * 供 awaitStreamPrefix 兜底探测 (事件稀疏/丢失) 与外部消费方查询; 0=无可用前缀。
   */
  async getDownloadedPrefixSize(fileId: number, offset: number = 0): Promise<number> {
    if (fileId <= 0) {
      return 0;
    }
    try {
      const res = await TDLibService.getInstance().send('getFileDownloadedPrefixSize', {
        'file_id': fileId,
        'offset': offset,
      });
      const size = res['size'] as number;
      if (typeof size === 'number' && !isNaN(size)) {
        return size;
      }
    } catch (e) {
      // 旧 TDLib 无此方法/调用失败: 回退 getFile 字段
    }
    try {
      const f = await TDLibService.getInstance().getFile(fileId);
      const local = f['local'] as Record<string, Object> | undefined;
      if (local) {
        const p = local['downloaded_prefix_size'] as number;
        if (typeof p === 'number' && !isNaN(p)) {
          return p;
        }
      }
    } catch (e) {
      // ignore
    }
    return 0;
  }

  /**
   * 读取 TDLib 缓存文件段 (td_api.tl:13832 readFilePart → Data{data}, td_api.h:55319;
   * JSON 模式 bytes 为 base64 串, util.Base64Helper 解码)。
   * count=0 读 offset 起全部可用前缀; 前缀不足/文件不可读 (TDLib 400 "There is not enough
   * downloaded bytes in the file to read") → 返回空数组, 调用方按前缀读尽处理。
   */
  async readFilePart(fileId: number, offset: number, count: number): Promise<Uint8Array> {
    if (fileId <= 0 || offset < 0 || count < 0) {
      return new Uint8Array(0);
    }
    try {
      const res = await TDLibService.getInstance().send('readFilePart', {
        'file_id': fileId,
        'offset': offset,
        'count': count,
      });
      const b64 = res['data'] as string;
      if (typeof b64 === 'string' && b64.length > 0) {
        // 官方语义: Base64Helper.decodeSync 同步解码 base64 串 → Uint8Array;
        // 非法输入抛错 — 外层 catch 返回空数组 (前缀不可读按降级处理)
        return new util.Base64Helper().decodeSync(b64);
      }
    } catch (e) {
      // 前缀不足/文件不可读: 返回空数组
    }
    return new Uint8Array(0);
  }

  /** FIX-07-9: 前缀阈值 (size 的 5%, 下限 STREAM_PREFIX_MIN / 上限 STREAM_PREFIX_MAX; size 未知用下限) */
  private computeStreamThreshold(size: number): number {
    if (size <= 0) {
      return MediaStore.STREAM_PREFIX_MIN;
    }
    const pct = Math.floor(size / 20);
    return Math.max(MediaStore.STREAM_PREFIX_MIN, Math.min(MediaStore.STREAM_PREFIX_MAX, pct));
  }

  /** R63-B2: 视频流式起播阈值 (size 的 12%, 下限 VIDEO_PREFIX_MIN / 上限 VIDEO_PREFIX_MAX;
   *  size 未知用下限; 视频水位过低 → 播放追上下载 → dataSrc -2 → 播放器重链塌线, 见 R63 报告) */
  private computeVideoStreamThreshold(size: number): number {
    if (size <= 0) {
      return MediaStore.VIDEO_PREFIX_MIN;
    }
    const pct = Math.floor(size * MediaStore.VIDEO_PREFIX_RATIO);
    return Math.max(MediaStore.VIDEO_PREFIX_MIN, Math.min(MediaStore.VIDEO_PREFIX_MAX, pct));
  }

  /**
   * 等待文件下载前缀就绪 (FIX-07-9 流式播放入口, 边下边播):
   * - 检测 downloaded_prefix_size (updateFile 事件驱动 + getFileDownloadedPrefixSize 兜底探测);
   *   前缀达到阈值即 resolve 局部路径 — TDLib 部分下载文件渐进写盘 (LocalFileLocation::Partial,
   *   FileLocation.h:768), local.path 即部分文件路径, 播放器可直接起播并随下载继续
   * - 下载已完成 → 立即 resolve 全量路径 (completed=true, 调用方按非流式链播放)
   * - 前缀就绪但局部路径不可用 → resolve 空路径 (prefixSize 仍回传, 调用方 readFilePart 落盘)
   * - 超时/无效 → reject (ERR_TIMEOUT/ERR_INVALID), 调用方降级现有"等全量"语义
   * 本方法自身确保下载在途 (download 内在去重/缓存命中, 失败由超时覆盖)。
   * @param minBytes 前缀阈值覆盖 (0=按档位计算: 音频/通用 size×5% 封顶 2MB; 视频见 isVideo)
   * @param isVideo 视频流式档 (R63-B2): 阈值 size×12% 下限 3MB 上限 64MB, 默认超时 30s —
   *   音频档水位对视频过低 → 播放追上下载 → dataSrc 连续无新字节返回 -2 → 播放器 error
   *   → 实例重链 (release+重绑同一 surfaceId) → 窗口几何退化塌线
   * @param timeoutMs 前缀等待超时覆盖 (0=按档位默认: 视频 VIDEO_PREFIX_TIMEOUT_MS /
   *   其他 STREAM_PREFIX_TIMEOUT_MS; 传 >0 显式覆盖两档)
   */
  async awaitStreamPrefix(fileId: number, minBytes: number = 0, isVideo: boolean = false, timeoutMs: number = 0): Promise<StreamPrefix> {
    if (fileId <= 0) {
      return Promise.reject(ERR_INVALID);
    }
    // 已完成缓存命中 → 立即返回全量路径 (与 download 同款磁盘存在性校验)
    const done = this.paths.get(fileId);
    if (done !== undefined) {
      try {
        if (fs.accessSync(done)) {   // 官方语义同 download 处 (L493): 存在校验, 失效删缓存重下
          return { path: done, size: 0, prefixSize: 0, completed: true };
        }
        this.paths.delete(fileId);
      } catch (e) {
        this.paths.delete(fileId);
      }
    }
    // 确保下载在途 (在途去重/优先级升级由 download 内在机制覆盖; 失败由本方法超时兜底)
    // R8 #18: 起播下载优先级 1 → 32 (设计 §7.1: 播放中的文件追片=32, 数字大优先 — 翻转后
    // p1 为最低档, 流式起播不得排队在头像/预取之后, 提至最高档保证边下边播即时起播)
    this.download(fileId, 32).catch(() => {});
    const task = this.tasks.get(fileId);
    let size = task && task.size > 0 ? task.size : 0;
    // R56 M1: 任务未登记 size (未知大小文件) → getFile 补一次真实大小 —
    // 播放器 dataSrc 流式链要求 size>0 (fdSrc 链 size 未知时前缀播完 EOF 卡顿→全量重播);
    // 补不到 (getFile 失败/尚未回填) 保持 0, 调用方按旧 fdSrc 链降级
    if (size <= 0) {
      try {
        const f = await TDLibService.getInstance().getFile(fileId);
        const fsize = f['size'] as number ?? 0;
        if (fsize > 0) {
          size = fsize;
          if (task) task.size = fsize;   // 回填任务记录 (后续 updateFile 不再重复补查)
        }
      } catch (e) {
        // 补查失败: 保持 0 (等 updateFile 事件回填)
      }
    }
    // R63-B2: isVideo 走视频档阈值 (12%, 3MB~64MB); 音频/通用走原 5% 档 (行为不变)
    let threshold = minBytes > 0 ? minBytes : (isVideo ? this.computeVideoStreamThreshold(size) : this.computeStreamThreshold(size));
    if (size > 0 && threshold > size) {
      threshold = size;   // 小文件 (<3MB 视频/小音频): 阈值=全量 → 下载完成即返回 (不做无谓前缀等待)
    }
    // R63-B2 超时档位: 0=按档位默认 (视频 30s / 其他 12s, 慢网 250KB/s 下 3MB 下限约需 12s);
    // 显式传 >0 则覆盖两档默认
    const effTimeoutMs: number = timeoutMs > 0 ? timeoutMs :
      (isVideo ? MediaStore.VIDEO_PREFIX_TIMEOUT_MS : MediaStore.STREAM_PREFIX_TIMEOUT_MS);
    const tdl = TDLibService.getInstance();
    const ep = this.epoch;   // 账号代际快照: 切号后本链作废 (与 waitForFile 同款)
    const startTime = Date.now();
    let lastPath = '';
    let finished = false;
    let timer: number = -1;
    let resolveFn: (p: StreamPrefix) => void = () => {};
    let rejectFn: (e: DownloadError) => void = () => {};
    const promise = new Promise<StreamPrefix>((res: (p: StreamPrefix) => void, rej: (e: Object) => void) => {
      resolveFn = res;
      rejectFn = (err: DownloadError): void => {
        rej(err);
      };
    });
    const settle = (pre: StreamPrefix): void => {
      if (finished) return;
      if (ep !== this.epoch) {
        // 跨账号: 旧链作废 (同号 fileId 可能已属新账号) — 清理监听后落定, 防监听泄漏
        finished = true;
        if (timer >= 0) clearTimeout(timer);
        tdl.removeUpdateListener(cb);
        rejectFn(ERR_SWITCHED);
        return;
      }
      finished = true;
      if (timer >= 0) clearTimeout(timer);
      tdl.removeUpdateListener(cb);
      resolveFn(pre);
    };
    const fail = (err: DownloadError): void => {
      if (finished) return;
      finished = true;
      if (timer >= 0) clearTimeout(timer);
      tdl.removeUpdateListener(cb);
      rejectFn(err);
    };
    const cb = (update: Record<string, Object>): void => {
      if (finished) return;
      if (update['@type'] !== 'updateFile') return;
      const file = update['file'] as Record<string, Object> | undefined;
      if (!file || (file['id'] as number) !== fileId) return;
      const local = file['local'] as Record<string, Object> | undefined;
      if (!local) return;
      const path = local['path'] as string ?? '';
      const completed = local['is_downloading_completed'] as boolean;
      const prefix = local['downloaded_prefix_size'] as number ?? 0;
      if (completed && path.length > 0) {
        settle({ path: path, size: size, prefixSize: prefix, completed: true });
        return;
      }
      if (path.length > 0) {
        lastPath = path;   // 部分下载文件路径 (渐进写盘, 播放器直接起播)
      }
      if (prefix >= threshold) {
        settle({ path: path.length > 0 ? path : lastPath, size: size, prefixSize: prefix, completed: false });
        return;
      }
      // 不可下载文件快速失败 (与 waitForFile 同款判定, 防 20s 悬挂)
      const active = local['is_downloading_active'] as boolean;
      const canDownload = local['can_be_downloaded'] as boolean;
      if (!active && !canDownload) {
        fail(ERR_FAILED);
      }
    };
    const probe = async (): Promise<void> => {
      if (finished) return;
      if (ep !== this.epoch) {
        fail(ERR_SWITCHED);
        return;
      }
      // 兜底探测: 事件稀疏/丢失时经专用方法查前缀 (td_api.tl:13792)
      let prefix = 0;
      try {
        prefix = await this.getDownloadedPrefixSize(fileId);
      } catch (e) {
        prefix = 0;
      }
      if (finished) return;
      const t = this.tasks.get(fileId);
      const sizeNow = t && t.size > 0 ? t.size : size;
      if (t && t.status === 1 && t.path.length > 0) {
        settle({ path: t.path, size: sizeNow, prefixSize: prefix, completed: true });
        return;
      }
      if (prefix >= threshold) {
        let path = lastPath;
        if (path.length === 0) {
          // 事件未带路径: getFile 取当前局部路径
          try {
            const f = await tdl.getFile(fileId);
            const l = f['local'] as Record<string, Object> | undefined;
            path = l ? (l['path'] as string ?? '') : '';
          } catch (e) {
            path = '';
          }
        }
        if (finished) return;
        if (path.length > 0) {
          settle({ path: path, size: sizeNow, prefixSize: prefix, completed: false });
          return;
        }
        // 前缀就绪但局部路径不可用: 空路径返回, 调用方经 readFilePart 落盘 staging 播放
        settle({ path: '', size: sizeNow, prefixSize: prefix, completed: false });
        return;
      }
      if (Date.now() - startTime >= effTimeoutMs) {
        fail(ERR_TIMEOUT);
        return;
      }
      timer = setTimeout(() => {
        probe();
      }, MediaStore.STREAM_PROBE_MS) as number;
    };
    tdl.onUpdate(cb);
    probe();
    return promise;
  }

  /** 多账号切换: 清空缓存与队列 (不同账号 fileId 空间独立) */
  reset(): void {
    this.paths.clear();
    this.epoch++;   // 作废全部在途 waitForFile 旧链 (切号后同号 fileId 已属新账号)
    this.queue = [];
    this.lastProgress.clear();   // 停滞基准随账号作废
    this.lastBytes.clear();      // R56 M4: 字节基准同步作废
    if (this.repumpTimer >= 0) {
      clearTimeout(this.repumpTimer);
      this.repumpTimer = -1;
    }
    // 进度监听按账号失效 (fileId 空间独立), 调用方生命周期守卫自行退订
    this.progressListeners.clear();
    // R62: 进度节流暂存随账号作废 (防旧账号进度冲刷到新账号监听)
    if (this.progressTimer >= 0) {
      clearTimeout(this.progressTimer);
      this.progressTimer = -1;
    }
    this.progressDirty.clear();
    // 坑19 续播: 水位订阅随账号作废 (fileId 空间独立, 播放链已随切号终止)
    this.watermarks.clear();
    this.watermarkDirty.clear();
    if (this.watermarkTimer >= 0) {
      clearTimeout(this.watermarkTimer);
      this.watermarkTimer = -1;
    }
    // 落定所有在途承诺 (避免调用方永久挂起)
    this.entries.forEach((ent: DownloadEntry, fid: number) => {
      ent.reject(ERR_SWITCHED);
      this.pending.delete(fid);
    });
    this.entries.clear();
    this.activeCount = 0;
    this.activeLargeCount = 0;   // R40 FIX-08 G1: 分域计数随账号作废, 防旧域占用阻塞新账号调度
    this.activeSmallCount = 0;
  }

  /** 退订 FileRegistry 进度事件 + 清全部状态 (账号切换/登出时调用, 防泄漏)。
   *  AccountManager.switchTo 必须调 dispose() 而非仅 reset()。 */
  dispose(): void {
    if (this.subscribed) {
      if (this.progressUnsub !== null) {
        this.progressUnsub();
        this.progressUnsub = null;
      }
      this.subscribed = false;
    }
    this.reset();
    this.tasks.clear();
    this.pending.clear();
    // R53 F068 (47-perf-memory P2-1): 解码缓存随账号切换/登出清空 — dispose 即
    // AccountManager.switchTo (AccountManager.ets:346) 与登出 (Session.ets:96) 的共同落点,
    // 此处接线防旧账号解码 PixelMap 残留串显 (TDLib fileId 空间按账号隔离)
    ImageDecodeCache.getInstance().reset();
  }

  // ==================== 调度核心 ====================

  private createEntry(priority: number): DownloadEntry {
    return {
      resolve: (p: string) => { /* 占位, Promise executor 内替换 */ },
      reject: (e: DownloadError) => { /* 占位 */ },
      started: false,
      priority: priority,
      stallCount: 0,
    };
  }

  /** V4 契约 2.4.3 PlaySlot: 设置播放焦点 fileId (查看器打开/起播时由调用方告知;
   *  -1/0=清除)。焦点文件在 pump 中不占大槽计数 (豁免); fileId>0 时顺带暂停所有
   *  p<16 的在途大文件 (保留字节, resume 续传 — 自动下载 p5 首当其冲), 带宽让给当前视频 */
  setPlayFocus(fileId: number): void {
    this.playFocusFileId = fileId;
    if (fileId > 0) {
      const targets: number[] = [];
      this.entries.forEach((ent: DownloadEntry, fid: number) => {
        if (fid !== fileId && ent.started && ent.priority < 16 && this.isLargeTask(fid)) {
          targets.push(fid);
        }
      });
      for (const fid of targets) {
        this.pause(fid).catch(() => {});
      }
    }
    this.pump();
  }

  /** V4/v5: 当前播放焦点 fileId (-1=无; 气泡回收让权判定用, 见 TGVideoBubble.aboutToRecycle) */
  getPlayFocus(): number {
    return this.playFocusFileId;
  }

  /** 任务记录 size > 大文件阈值 (PlaySlot/抢占判定用; 未登记 size 视为小文件) */
  private isLargeTask(fileId: number): boolean {
    const t = this.tasks.get(fileId);
    return t !== undefined && t.size > MediaStore.LARGE_FILE_THRESHOLD;
  }

  /** V4 契约 2.4.3 规则 1: p>=16 大文件抢占 — 暂停一个 p<minPriority 且在途的大文件
   *  (保留字节, 不 deleteFile; pause 落定后槽位释放, startDownload finally 会再 pump) */
  private pauseLowerPriorityLarge(minPriority: number): void {
    let victim: number = -1;
    let victimP: number = Number.MAX_SAFE_INTEGER;
    this.entries.forEach((ent: DownloadEntry, fid: number) => {
      if (fid !== this.playFocusFileId && ent.started && ent.priority < minPriority &&
        ent.priority < victimP && this.isLargeTask(fid)) {
        victim = fid;
        victimP = ent.priority;
      }
    });
    if (victim >= 0) {
      this.pause(victim).catch(() => {});
    }
  }

  /** 并发槽位调度: 队列非空且有空槽 → 启动下载 (完成/失败后补位)。
   *  每次从队列中选 priority 最大 (数字大优先) 的任务出队, 同优先级保持 FIFO
   *  (线性扫描即可, 队列量级≤数百; 对齐 TDLib priority 语义: 1-32 数字越大越先 —
   *  设计文档 §7.1 32>16>8>4>2, 显式下载/可见缩略图先于预取/后台)。
   *  停滞任务 (skipUntil > now) 跳过让位, 仅剩跳过任务时到点自动补位重试 (F07-b)。
   *  R40 FIX-08 G1 分域槽位: 候选任务按其大小域核对并发上限 (大 ≤MAX_LARGE_CONCURRENT /
   *  小 ≤MAX_SMALL_CONCURRENT), 域满则本轮不参与 (另一域任务仍可调度) —
   *  单一队列 + 域上限, 等价于大小两队列 + 优先级仲裁, 防大视频占满槽饿死媒体原图。 */
  private pump(): void {
    while (this.activeCount < MediaStore.MAX_CONCURRENT) {
      const now = Date.now();
      let bestIdx = -1;
      let earliestSkip = -1;
      let preempted = false;   // V4: 本轮已抢占过 (每轮最多暂停一个低优大文件)
      for (let i = 0; i < this.queue.length; i++) {
        const q = this.queue[i];
        if (q.skipUntil > now) {
          // 停滞跳过: 记录最早可重试时刻, 本轮不参与调度
          if (earliestSkip < 0 || q.skipUntil < earliestSkip) earliestSkip = q.skipUntil;
          continue;
        }
        if (q.large) {
          // V4 PlaySlot: 播放焦点文件豁免大槽计数 (当前视频必须进槽 — 否则 p5 自动下载
          // 占住大槽时用户点开的 p32 视频空转, "点下载没反应/缓存极慢"的根因)
          if (q.fileId !== this.playFocusFileId &&
            this.activeLargeCount >= MediaStore.MAX_LARGE_CONCURRENT) {
            // V4 抢占 (契约 2.4.3 规则 1): p>=16 大文件暂停一个 p<16 在途大文件
            // (保留字节, 不 deleteFile; pause 落定后槽位释放, startDownload finally 再 pump)
            if (!preempted && q.priority >= 16) {
              this.pauseLowerPriorityLarge(q.priority);
              preempted = true;
            }
            continue;
          }
        } else {
          if (this.activeSmallCount >= MediaStore.MAX_SMALL_CONCURRENT) continue;
        }
        if (bestIdx < 0 || q.priority > this.queue[bestIdx].priority) {
          bestIdx = i;
        }
      }
      if (bestIdx < 0) {
        // 队列仅剩被跳过/域满任务: 到 earliestSkip 时补位重试 (防空转; 新任务/槽位释放仍会触发 pump)
        if (earliestSkip >= 0) this.scheduleRepump(earliestSkip - now);
        break;
      }
      const item = this.queue.splice(bestIdx, 1)[0];
      if (item === undefined) break;
      const ent = this.entries.get(item.fileId);
      if (!ent || ent.started) continue;
      ent.started = true;
      this.activeCount++;
      if (item.large) {
        this.activeLargeCount++;
      } else {
        this.activeSmallCount++;
      }
      this.lastProgress.set(item.fileId, Date.now());   // 停滞检测基准: 启动时刻
      this.lastBytes.set(item.fileId, 0);               // R56 M4: 字节基准 (首次探测 prevBytes=-1 不误判)
      this.startDownload(item.fileId, item.priority, ent).finally(() => {
        // 切号时 reset() 会把并发计数归零, 在途链落定后不能再减成负数
        // (负数会让并发上限失效, 峰值并发 = 4 + 在途数)
        this.activeCount = Math.max(0, this.activeCount - 1);
        if (item.large) {
          this.activeLargeCount = Math.max(0, this.activeLargeCount - 1);
        } else {
          this.activeSmallCount = Math.max(0, this.activeSmallCount - 1);
        }
        this.pump();
      });
    }
  }

  /** 队列仅剩停滞跳过任务时: 定时到点自唤醒补位重试 (单定时器复用, 重复调用自动续期) */
  private scheduleRepump(delayMs: number): void {
    if (this.repumpTimer >= 0) clearTimeout(this.repumpTimer);
    this.repumpTimer = setTimeout(() => {
      this.repumpTimer = -1;
      this.pump();
    }, Math.max(0, delayMs)) as number;
  }

  private async startDownload(fileId: number, priority: number, ent: DownloadEntry): Promise<void> {
    let stalled = false;   // 停滞重排: 跳过 finally 清理, 保留承诺供重试 (F07-b)
    try {
      const path = await this.doDownload(fileId, priority);
      if (this.entries.get(fileId) !== ent) return;   // 已被 cancel/pause 落定: 不写任务状态
      if (path.length > 0) {
        this.paths.set(fileId, path);
        const task = this.tasks.get(fileId);
        if (task) {
          task.status = 1;
          task.path = path;
          // 兜底完成 (updateFile 事件丢失 / downloadFile 响应即完成): 终态进度对齐 100%,
          // 防进度监听/下载面板显示停滞的旧百分比 (V4: 前缀口径同步打满, 见 notifyProgress 注释)
          if (task.size > 0) {
            task.downloaded = task.size;
            task.prefixSize = task.size;
          }
        }
        // R62 对齐 updateCb 完成分支: 完成若仅由 waitForFile 兜底探测 (事件丢失) 发现,
        // 无事件驱动更新 — 这里补冲刷终态进度 (监听收 100%) + 刷新任务面板 +
        // paths 上限淘汰, 防下载面板滞留"下载中" (状态残留)
        this.trimPaths();
        this.flushProgressNow();
        this.notifyTasks();
        ent.resolve(path);
      } else {
        const task = this.tasks.get(fileId);
        if (task) task.status = 2;
        // R62 对齐 updateCb 失败分支: 非事件驱动的失败同样冲刷终态进度并刷新面板
        this.flushProgressNow();
        this.notifyTasks();
        ent.reject(ERR_FAILED);
      }
    } catch (e) {
      if (this.entries.get(fileId) !== ent) return;   // 取消/暂停后旧链不覆盖任务状态 (保持已暂停)
      const err = e as DownloadError;
      if (err === ERR_STALLED) {
        // 停滞重排 (F07-b): 不落定调用方承诺, 任务标记跳过稍后自动重试 (槽位已释放, 防死任务占满)
        // R07 上限: 连续停滞超 STALL_MAX_RETRIES 次落定失败 (防永久停滞文件按 ~90s 周期无限重试)
        ent.stallCount++;
        if (ent.stallCount >= MediaStore.STALL_MAX_RETRIES) {
          const task = this.tasks.get(fileId);
          if (task) task.status = 2;
          // R62 对齐 updateCb 失败分支: 停滞超限落定失败同样刷新面板/冲刷进度 (无事件驱动)
          this.flushProgressNow();
          this.notifyTasks();
          ent.reject(ERR_STALLED);
          return;   // stalled 未置位 → finally 正常清理记录
        }
        ent.started = false;
        // R40 FIX-08 G1: 停滞重排即重新入队 — 按当前已登记 size 重新分类 (updateFile 可能已回填真实大小)
        const stTask = this.tasks.get(fileId);
        this.queue.push({ fileId: fileId, priority: priority,
          skipUntil: Date.now() + MediaStore.STALL_SKIP_MS,
          large: stTask !== undefined && stTask.size > MediaStore.LARGE_FILE_THRESHOLD });
        stalled = true;
        return;
      }
      const task = this.tasks.get(fileId);
      if (task) task.status = 2;
      // R62 对齐 updateCb 失败分支: 超时/不可下载等非事件驱动失败同样冲刷终态进度并刷新
      // 面板 (事件驱动失败已由 updateCb 处理, 此处幂等无副作用)
      this.flushProgressNow();
      this.notifyTasks();
      ent.reject(err);
    } finally {
      // 仅当本链仍是当前记录时清理 (防误删取消后重新发起的下载记录); 停滞重排时保留
      if (!stalled && this.entries.get(fileId) === ent) {
        this.pending.delete(fileId);
        this.entries.delete(fileId);
        // R61 (P1-1): 死代码修复 — 终态时移除停滞基准 (lastProgress)
        this.lastProgress.delete(fileId);
        this.lastBytes.delete(fileId);
      }
    }
  }

  /**
   * 执行单个文件下载。
   * 订阅竞态修复: 先注册 updateFile 监听 (waitForFile), 再发 downloadFile —— 避免
   * 下载完成事件早于监听注册而丢失 (头像等小文件极易秒完)。响应已 completed 则立即退订返回路径。
   */
  private async doDownload(fileId: number, priority: number): Promise<string> {
    const tdl = TDLibService.getInstance();
    // 1) 先建立监听, 再发起下载
    const wait = this.waitForFile(fileId, MediaStore.WAIT_TIMEOUT_MS, () => {
      return !this.entries.has(fileId) || !this.pending.has(fileId);
    });
    // 2) 发起 TDLib 下载
    let file: Record<string, Object>;
    try {
      file = await tdl.downloadFile(fileId, priority);
    } catch (e) {
      // downloadFile 请求失败: 兜底 getFile 查询一次, 已下完则返回路径, 否则标失败
      let got: Record<string, Object> | undefined = undefined;
      try {
        got = await tdl.getFile(fileId);
      } catch (e2) {
        got = undefined;
      }
      const gLocal = got ? (got['local'] as Record<string, Object> | undefined) : undefined;
      const gCompleted = gLocal ? (gLocal['is_downloading_completed'] as boolean) : false;
      if (gCompleted) {
        wait.complete(gLocal ? (gLocal['path'] as string) : '');
      } else {
        wait.fail(ERR_FAILED);
      }
      return await wait.promise;
    }
    const local = file['local'] as Record<string, Object> | undefined;
    if (local) {
      const completed = local['is_downloading_completed'] as boolean;
      const path = local['path'] as string;
      if (completed && path.length > 0) {
        // 响应即已完成 (本地缓存): 立即退订返回路径, 不再等事件
        wait.complete(path);
        return await wait.promise;
      }
      const canDownload = local['can_be_downloaded'] as boolean;
      if (!canDownload) {
        const err: DownloadError = { code: DownloadErrorCode.NotDownloadable, message: '文件不可下载' };
        wait.fail(err);
        return await wait.promise;
      }
    }
    // 异步下载: 等待 updateFile 事件 (取消/暂停即提前落定释放槽位; 超时 getFile 兜底)
    return await wait.promise;
  }

  /** 等待文件下载完成 (updateFile 事件驱动)。返回句柄, doDownload 在发 downloadFile 前调用,
   *  响应已 completed 时经 complete() 提前落定并退订。每 STALL_DETECT_MS 周期 getFile 兜底:
   *  实际已下完则返回路径而非失败 (防事件丢失导致的假超时); 仍在下载但长时间无进度 → 停滞落定
   *  ERR_STALLED (startDownload 重排队列稍后重试); 未活动且超总超时 → ERR_TIMEOUT 释放并发槽位。 */
  private waitForFile(fileId: number, timeoutMs: number, isCancelled: () => boolean): FileWait {
    const tdl = TDLibService.getInstance();
    const ep = this.epoch;   // 账号代际快照: 切号后本链作废 (跨账号旧链失效判定)
    const startTime = Date.now();   // 总超时基准: 本次等待链建立时刻
    let resolveFn: (p: string) => void = () => {};
    let rejectFn: (e: DownloadError) => void = () => {};
    const promise = new Promise<string>((res: (p: string) => void, rej: (e: Object) => void) => {
      resolveFn = res;
      rejectFn = (err: DownloadError): void => {
        rej(err);
      };
    });
    let finished = false;
    let timer: number = -1;
    const cb = (update: Record<string, Object>): void => {
      if (finished) return;
      if (isCancelled()) {
        // 已被取消/暂停: 提前落定并退订, 释放并发槽位 (不再等超时)
        settleReject(ERR_CANCELLED);
        return;
      }
      if (update['@type'] !== 'updateFile') return;
      const file = update['file'] as Record<string, Object> | undefined;
      if (!file || (file['id'] as number) !== fileId) return;
      const local = file['local'] as Record<string, Object> | undefined;
      const completed = local ? (local['is_downloading_completed'] as boolean) : false;
      if (completed) {
        settleResolve(local ? (local['path'] as string) : '');
        return;
      }
      // 失败中途上报: 不可下载 → 提前落定失败 (不等超时)
      if (local) {
        const active = local['is_downloading_active'] as boolean;
        const canDownload = local['can_be_downloaded'] as boolean;
        if (!active && !canDownload) {
          settleReject(ERR_FAILED);
        }
      }
    };
    const settleResolve = (path: string): void => {
      if (finished) return;
      if (ep !== this.epoch) {
        // 跨账号: 旧链作废, 不得回填 paths/落定 (同号 fileId 可能已属新账号, 落定即串号)
        settleReject(ERR_SWITCHED);
        return;
      }
      finished = true;
      if (timer >= 0) clearTimeout(timer);
      tdl.removeUpdateListener(cb);
      // R6: 假完整不回填 paths (播放侧 isComplete 拦截走 B 分支), 但仍落定路径 —
      // TDLib 视角已 completed, 拒绝只会让调用方无限重下同一个坏文件
      if (path.length > 0 && this.diskSizeOfComplete(fileId, path) > 0) {
        this.paths.set(fileId, path);
      }
      resolveFn(path);
    };
    const settleReject = (err: DownloadError): void => {
      if (finished) return;
      finished = true;
      if (timer >= 0) clearTimeout(timer);
      tdl.removeUpdateListener(cb);
      rejectFn(err);
    };
    if (isCancelled()) {
      // 请求已被 cancel/pause 移除: 立即落定, 不注册监听 (不占用并发槽位)
      rejectFn(ERR_CANCELLED);
      return { promise: promise, complete: settleResolve, fail: settleReject };
    }
    timer = setTimeout(() => {
      if (finished) return;
      // 停滞检测 (F07-b): 每 60s 周期兜底 — 仍在下载但超 STALL_DETECT_MS 无进度事件 → 停滞,
      // 落定 ERR_STALLED 由 startDownload 重排队列稍后重试 (防死任务占满并发槽);
      // 未活动时超总超时 (WAIT_TIMEOUT_MS) 才落定 ERR_TIMEOUT, 期间继续周期兜底 (TDLib 内部排队);
      // 原"超时后不立即失败, 保留监听继续等待"语义由 active 分支延续 (完成仍经 settleResolve 回填)。
      const probe = (): void => {
        if (finished) return;
        if (ep !== this.epoch) {
          settleReject(ERR_SWITCHED);   // 跨账号: 旧链作废, 不再兜底查询 (防新账号同号文件落定旧链)
          return;
        }
        tdl.getFile(fileId).then((f: Record<string, Object>) => {
          if (finished) return;
          const local = f['local'] as Record<string, Object> | undefined;
          const completed = local ? (local['is_downloading_completed'] as boolean) : false;
          if (completed) {
            settleResolve(local ? (local['path'] as string) : '');
            return;
          }
          const active = local ? (local['is_downloading_active'] as boolean) : false;
          if (active) {
            // 仍在下载: 无进度事件超阈值 → 停滞判定 (R56 M4 双基准: 事件时间 + 字节数,
            // 慢网事件稀疏但字节仍在增长不误判); 否则 60s 后再兜底
            const last = this.lastProgress.get(fileId) ?? 0;
            const curBytes = (local ? (local['downloaded_size'] as number) : 0) ?? 0;
            const prevBytes = this.lastBytes.get(fileId) ?? -1;
            if (Date.now() - last > MediaStore.STALL_DETECT_MS) {
              if (curBytes <= prevBytes) {
                // 60s 无事件且字节无增长 → 真停滞 (重排队列后续重试)
                settleReject(ERR_STALLED);
                return;
              }
              // 字节仍在增长 (事件稀疏): 更新基准, 继续等待, 不判停滞
              this.lastBytes.set(fileId, curBytes);
            } else {
              this.lastBytes.set(fileId, curBytes);
            }
            timer = setTimeout(probe, MediaStore.STALL_DETECT_MS) as number;
            return;
          }
          if (Date.now() - startTime >= timeoutMs) {
            // 下载已停止 (网络中断暂停/失败) 且超总超时: 不再空等, 落定超时释放并发槽位
            settleReject(ERR_TIMEOUT);
            return;
          }
          // TDLib 内部排队中/暂停且未超总超时: 继续周期兜底
          timer = setTimeout(probe, MediaStore.STALL_DETECT_MS) as number;
        }).catch(() => {
          // R61 (P1-4): 兜底查询异常同样受总超时闸门约束 — 原实现 catch 分支无超时检查,
          // getFile 持续失败 (客户端 close/TDLib 内部故障) 时每 60s 无限重排, 超过
          // timeoutMs 也不落定 ERR_TIMEOUT, 在途 entries/pending/定时器悬挂至进程结束
          if (Date.now() - startTime >= timeoutMs) {
            settleReject(ERR_TIMEOUT);
            return;
          }
          timer = setTimeout(probe, MediaStore.STALL_DETECT_MS) as number;   // 兜底查询异常: 60s 后重试
        });
      };
      probe();
    }, MediaStore.STALL_DETECT_MS) as number;
    tdl.onUpdate(cb);
    return { promise: promise, complete: settleResolve, fail: settleReject };
  }
}

// ==================== 解码级图片内存缓存 (R52 P2: 44-harmony-capability 16.4 / 49-perf-memory) ====================

/**
 * 解码级图片内存缓存 (fileId + 尺寸分档 → PixelMap, 三档独立配额 LRU, 按 2x 显示尺寸解码)。
 * 背景 (审计 16.4/49-perf, 迁移优先级=高): MediaStore.paths 仅缓存文件路径, 头像/缩略图/
 * 大图列表的 Image(sourceSize) 每次进入视口重新解码磁盘文件, 滚动千条媒体群反复解码产生
 * 卡顿与 GC 压力。本类为该链路的缓存基础设施 (独立单例, 与下载调度无耦合):
 * - 键分档 (R55 fix-43, 登记 fix-23/24 L7): 缓存键 = 'fileId@档位', 档位按请求尺寸最小覆盖取
 *   256/512/1024/2048/4096 (超 4096 封顶)。各消费方解码预算不同 (聊天缩略图 240² / 查看器
 *   全屏 2560² 等), 同 fileId 小档项不再命中大尺寸请求 — 大档请求重新解码并新增/替换档位项;
 *   解码输出 = 2x 请求尺寸 ≥ 2x 档位下界, 同档位项复用恒满足缩放质量
 * - 命中: get() 返回缓存 PixelMap (多 Image 组件可共享同一 PixelMap, 无拷贝开销);
 *   无尺寸参数的 get(fileId) 返回该 fileId 已缓存的最大档位 (质量最足防糊化, 大尺寸请求
 *   不受小档污染; 小尺寸展示下行缩放无质量损失)
 * - 未命中: 调用方异步 decode() 解码并缓存 (解码尺寸 = 显示尺寸 × 2, 审计建议)
 * - 在途去重 (R55 fix-43): 同键 (fileId+档位) 并发 decode 共享同一在途 Promise, 只解码一次;
 *   失败 (undefined) 不缓存且移除在途记录, 后续同键请求可重新解码
 * - 淘汰: Map 插入序近似 LRU (命中重插尾部), 分区独立记账: 项数超上限 (小/中 64, 大 16)
 *   或字节超配额 (32/64/96MB, R61) 时淘汰该分区最旧项并 release 其 PixelMap
 *   (归还解码内存, 防 GC 压力); 单张超分区配额不缓存 (防占位不可淘汰);
 *   分档后同 fileId 至多占 5 档 (每档单独计项)
 * - 租约决策 (P3 评估: 共享 PixelMap 被 LRU release 后视口内旧引用的处理 — 保持现状,
 *   不加引用计数/复制): 命中返回的 PixelMap 由本缓存独占管理, 消费方只持引用不 release
 *   (契约 §4.3「PixelMap 归缓存管, 行里不 leak」)。淘汰/失效/切号 release 后, 仍持旧引用
 *   的组件显示层可能短暂空白 — 风险已被三重机制压到工程可忽略:
 *   ① 命中即重插尾部 (近 LRU): 组件绑定 (aboutToAppear/aboutToReuse/ensureCachedImage) 必然
 *      先 get 命中, 可见项恒为分区内最近命中, 淘汰只先打视口外旧项 (小/中 64 项、大 16 项
 *      门槛, 可见窗口 ≤30 项, 需 64+ 个新解码才可能轮到仍在视口的项);
 *   ② 驱动淘汰的解码活动 (滚动/翻页/导航) 必然伴随组件重绑 — 重绑时重新 get/decode,
 *      旧引用随即被 aboutToReuse 清空丢弃, 空白自愈 (唯一残余: 底部照片洪流极限场景,
 *      64+ 新解码挤掉仍可见旧项, 表现短暂空白, 滚动即恢复);
 *   ③ 当前消费方最大请求尺寸 1280 (MediaViewer VIEWER_CACHE_DECODE_SIZE) → 解码输出
 *      2560²≈26MB < 大分区 96MB 配额, put 内「单张超配额立即 release 返回给调用方」
 *      的同帧竞态路径不可达; 大分区仅查看器独占 (其余消费方 ≤512 请求), 无跨消费方争抢。
 *   若未来引入大尺寸直入消费方或出现同帧释放竞态, 再升级为引用计数 (acquire/release):
 *   需 TGPhotoBubble/MediaViewer/SharedMediaGrid/TGAvatar/TgAsyncImage 五处消费方按
 *   绑定/解绑成对调用, 漏 release 即泄漏, 属跨文件契约改造, 非本文件可独立完成。
 * - 失效: 文件被删除时 invalidate() 单条 (清除该 fileId 全部档位) — P3 接线于
 *   MediaStore.removeFile (删消息) / cancel (取消并删部分文件) 的 deleteFile 之后;
 *   多账号切换 reset() 清空。外部清理 (optimizeStorage) 分支不接: TDLib fileId 内容寻址,
 *   磁盘文件被清时内存 PixelMap 仍有效 (见下方"缓存无需关心文件被外部清理"说明)
 *   (不同账号 fileId 空间独立, 与 MediaStore.reset 同语义 — R53 F068 已接线:
 *   MediaStore.dispose() 调用本 reset, 而 AccountManager.switchTo:346 / Session.ets:96
 *   均调 MediaStore.dispose, 切号/登出不再残留旧账号解码)
 * - 代际守卫 (R55 fix-43): reset() 递增 epoch, 在途解码完成时校验代际 — 切号期间完成的
 *   旧账号解码不回写新账号缓存 (防跨账号同号 fileId 串显)
 * 接线 (UI 消费方): HistoryPanel/History.ets/MediaViewer/SharedMediaPanel/TGAvatar/TGPhotoBubble 等
 * Image(src=本地路径) 调用点改为: get(fid) 命中 → Image(src=pixelMap); 未命中 →
 * decode(path, fid, size) 后回填 (异步解码期间继续用路径占位, 解码完成驱动刷新)。
 * TDLib fileId 内容寻址 (同 fileId 恒同内容), 故缓存无需关心文件被外部清理
 * (optimizeStorage 只删磁盘文件, 内存 PixelMap 仍有效)。
 */
export class ImageDecodeCache {
  private static instance: ImageDecodeCache;
  /** 每分区项数上限 (R61: 64 总上限改分区独立 — 大分区 16 项, 小/中 64 项) */
  private static readonly MAX_ENTRIES: number = 64;
  private static readonly MAX_ENTRIES_LARGE: number = 16;
  /** R61 分档分区配额 (设计文档 §10.2): 三档独立字节配额 — 查看器 4096 档大图
   *  (~64MB/张) 不再挤爆聊天缩略图小档 (旧实现共用 64 项上限, 一张全屏图即清空
   *  全部小图缓存 → 回列表全重解码, "越用越慢"主因)。峰值内存 ≤192MB 可预算 */
  private static readonly QUOTA_SMALL_BYTES: number = 32 * 1024 * 1024;
  private static readonly QUOTA_MEDIUM_BYTES: number = 64 * 1024 * 1024;
  private static readonly QUOTA_LARGE_BYTES: number = 96 * 1024 * 1024;
  /** 尺寸分档表 (R55 fix-43): 请求尺寸 → 最小覆盖档位, 超 4096 封顶 */
  private static readonly TIER_BUCKETS: number[] = [256, 512, 1024, 2048, 4096];
  /** 缓存键 = 'fileId@档位'; Map 插入序即近 LRU 序 (命中重插尾部, 淘汰头部最旧) */
  private cache: Map<string, image.PixelMap> = new Map();
  /** R61: key → 解码字节 (w*h*4), 分区配额记账 (淘汰/失效/重写时同步增减) */
  private sizes: Map<string, number> = new Map();
  /** 在途解码去重 (R55 fix-43): 键 = 'fileId@档位' → 在途 Promise, 同键并发只解码一次 */
  private inFlight: Map<string, Promise<image.PixelMap | undefined>> = new Map();
  /** 账号代际 (R55 fix-43): reset() 递增, 在途解码完成时校验, 防切号期间旧账号解码回填新缓存 */
  private epoch: number = 0;
  /** R61 分区计数 (small/medium/large 各自项数与字节, 淘汰/失效/重置时同步) */
  private countSmall: number = 0;
  private countMedium: number = 0;
  private countLarge: number = 0;
  private bytesSmall: number = 0;
  private bytesMedium: number = 0;
  private bytesLarge: number = 0;

  static getInstance(): ImageDecodeCache {
    if (!ImageDecodeCache.instance) {
      ImageDecodeCache.instance = new ImageDecodeCache();
    }
    return ImageDecodeCache.instance;
  }

  /** R61: 档位值 → 分区 ('small' ≤256 / 'medium' ≤1024 / 'large' >1024) */
  private static tierOfBucket(bucket: number): string {
    if (bucket <= 256) return 'small';
    if (bucket <= 1024) return 'medium';
    return 'large';
  }

  /** R61: 缓存键 → 档位值 ('fileId@档位' 尾部) */
  private static bucketOfKey(key: string): number {
    const at = key.lastIndexOf('@');
    if (at < 0) return 256;
    const v = parseInt(key.substring(at + 1));
    return isNaN(v) ? 256 : v;
  }

  private countOf(tier: string): number {
    if (tier === 'small') return this.countSmall;
    if (tier === 'medium') return this.countMedium;
    return this.countLarge;
  }

  private addCount(tier: string, v: number): void {
    if (tier === 'small') { this.countSmall += v; } else if (tier === 'medium') { this.countMedium += v; } else { this.countLarge += v; }
  }

  private bytesOf(tier: string): number {
    if (tier === 'small') return this.bytesSmall;
    if (tier === 'medium') return this.bytesMedium;
    return this.bytesLarge;
  }

  private addBytes(tier: string, v: number): void {
    if (tier === 'small') { this.bytesSmall += v; } else if (tier === 'medium') { this.bytesMedium += v; } else { this.bytesLarge += v; }
  }

  private subBytes(tier: string, v: number): void {
    if (tier === 'small') { this.bytesSmall -= v; } else if (tier === 'medium') { this.bytesMedium -= v; } else { this.bytesLarge -= v; }
    // 防御: 计数异常不入负
    if (this.bytesSmall < 0) this.bytesSmall = 0;
    if (this.bytesMedium < 0) this.bytesMedium = 0;
    if (this.bytesLarge < 0) this.bytesLarge = 0;
  }

  /** 同步查询 (UI 绑定用): 未命中/已淘汰返回 undefined, 调用方走 decode 异步路径。
   *  R55 fix-43 分档后同 fileId 可有多档缓存项: 无尺寸参数时返回最大档位 (质量最足 —
   *  大尺寸请求防糊化, 小尺寸展示下行缩放无质量损失; 精确档位查询由调用方经 decode 预算对齐) */
  get(fileId: number): image.PixelMap | undefined {
    // 自大档向下扫描固定档位表: 首个命中即最大已缓存档 (至多 5 次 get, 免字符串解析)
    for (let i = ImageDecodeCache.TIER_BUCKETS.length - 1; i >= 0; i--) {
      const key = `${fileId}@${ImageDecodeCache.TIER_BUCKETS[i]}`;
      const pm = this.cache.get(key);
      if (pm === undefined) continue;
      // 命中重插尾部: 最近使用的项不被先淘汰 (近 LRU)
      this.cache.delete(key);
      this.cache.set(key, pm);
      return pm;
    }
    return undefined;
  }

  /** 解码并缓存 (未命中路径): 按 2x 显示尺寸解码, 失败返回 undefined 不缓存 (调用方降级占位)。
   *  @param path 本地文件路径 (MediaStore.getLocalPath / AvatarLoader 路径)
   *  @param fileId 缓存键主部 (TDLib 内容寻址, 同 fileId 恒同内容)
   *  @param size 显示尺寸 (解码尺寸 = size × 2, 审计建议保证缩放质量; 档位 = 请求尺寸最小覆盖档)
   *  R55 fix-43: 大尺寸请求命中小档缓存项不再直接复用 (键含档位, 跨档必未命中) — 重新解码并
   *  新增/替换该档位项; 同键并发共享在途 Promise 只解码一次 (解码期间入缓存前 get 仍可能
   *  未命中, 调用方降级路径与在途共享双保险, 不阻塞 UI) */
  async decode(path: string, fileId: number, size: number): Promise<image.PixelMap | undefined> {
    if (fileId <= 0 || path.length === 0 || size <= 0) return undefined;
    const key = `${fileId}@${ImageDecodeCache.tierFor(size)}`;
    const cached = this.cache.get(key);
    if (cached !== undefined) {
      // 命中重插尾部: 最近使用的项不被先淘汰 (近 LRU)
      this.cache.delete(key);
      this.cache.set(key, cached);
      return cached;
    }
    // 在途去重: 同键解码在途 → 复用同一 Promise (并发只解码一次); 完成/失败后移除, 可重试
    const inflight = this.inFlight.get(key);
    if (inflight !== undefined) return inflight;
    const ep = this.epoch;   // 代际快照: 解码期间切号 (reset) 则完成时校验不回写
    const promise = this.doDecode(path, key, size, ep);
    this.inFlight.set(key, promise);
    promise.finally(() => {
      if (this.inFlight.get(key) === promise) {
        this.inFlight.delete(key);
      }
    });
    return promise;
  }

  /** 实际解码 (decode 的去重分支): 代际一致时成功回写缓存并返回 PixelMap; 失败返回 undefined */
  private async doDecode(path: string, key: string, size: number, ep: number): Promise<image.PixelMap | undefined> {
    let src: image.ImageSource | undefined = undefined;
    try {
      // 官方语义: image.createImageSource(path) 按路径创建解码源 (加载即持文件句柄,
      // 用后必须 release); 不支持/不可读抛异常 → catch 返回 undefined 不缓存
      src = image.createImageSource(path);
      // 官方语义: createPixelMap({desiredSize}) 按目标尺寸解码输出 (desiredSize 等比缩放,
      // 输出尺寸 = 2x 显示尺寸); 调用后 ImageSource 仍持句柄, 需下方 finally release
      const pm = await src.createPixelMap({
        desiredSize: { width: size * 2, height: size * 2 },
      });
      // 官方语义: createPixelMap 成功即非空 (对齐 TDLibService:2194 同款守卫, 防 pm! 断言)
      if (pm === undefined) return undefined;
      if (ep === this.epoch) {
        // 切号期间完成的旧账号解码不回写新账号缓存 (代际校验);
        // put 超分区配额时已 release 该 PixelMap 并返回 false — 此时不得把已释放对象交还调用方
        // (渲染已 release 的 PixelMap 是未定义行为), 返回 undefined 让调用方走路径渲染兜底
        const ok: boolean = this.put(key, pm);
        if (!ok) return undefined;
      } else {
        // 代际不匹配 (reset 切号后完成的旧账号解码): 不入缓存, 立即 release 防泄漏
        // (同 AvatarLoader.doDecodePm 代际守卫语义)
        pm.release().catch(() => {});
        return undefined;
      }
      return pm;
    } catch (e) {
      return undefined;   // 解码失败不缓存 (文件可能已失效, 调用方降级现有路径解码/占位)
    } finally {
      // 官方语义: ImageSource 用后 release 归还文件句柄 (R28-FIX-N3 同款, 防 fd 泄漏)
      if (src !== undefined) {
        try { await src.release(); } catch (e2) { /* 忽略释放失败 */ }
      }
    }
  }

  /** 请求尺寸 → 尺寸档位 (R55 fix-43): 最小覆盖档 (256/512/1024/2048/4096), 超 4096 封顶 */
  private static tierFor(size: number): number {
    for (let i = 0; i < ImageDecodeCache.TIER_BUCKETS.length; i++) {
      if (size <= ImageDecodeCache.TIER_BUCKETS[i]) {
        return ImageDecodeCache.TIER_BUCKETS[i];
      }
    }
    return ImageDecodeCache.TIER_BUCKETS[ImageDecodeCache.TIER_BUCKETS.length - 1];
  }

  /** 写入缓存并按分区配额淘汰最旧 (R61: 淘汰/失效/重写时同步记账; 单张超分区配额不缓存)。
   *  @returns 是否实际入缓存 (超配额已 release 返回 false, 调用方不得再使用该 PixelMap) */
  private put(key: string, pm: image.PixelMap): boolean {
    const tier: string = ImageDecodeCache.tierOfBucket(ImageDecodeCache.bucketOfKey(key));
    const quota: number = tier === 'small' ? ImageDecodeCache.QUOTA_SMALL_BYTES
      : tier === 'medium' ? ImageDecodeCache.QUOTA_MEDIUM_BYTES : ImageDecodeCache.QUOTA_LARGE_BYTES;
    // R61: 字节预算 (w*h*4; 拿不到尺寸按档位上限面积估算兜底, 防记账失真)
    let bytes: number = 0;
    try {
      const info = pm.getImageInfoSync();
      bytes = (info.size.width * info.size.height) * 4;
    } catch (e) {
      const b = ImageDecodeCache.bucketOfKey(key);
      bytes = b * b * 4;
    }
    if (bytes > quota) {
      // 单张超分区配额: 不缓存 (避免占位不可淘汰; 解码输出 = 2x 请求尺寸,
      // 请求 ≤2048 时输出 ≤4096²×4=64MB, 在大分区 96MB 配额内; 更大请求才拒缓存)
      pm.release().catch(() => {});
      return false;
    }
    if (this.cache.has(key)) {
      // 同 key 覆盖: 先移除旧项并撤销记账 (先取旧字节再删, 防记账失真)
      const old = this.cache.get(key);
      this.cache.delete(key);
      const oldBytes = this.sizes.get(key) ?? 0;
      this.sizes.delete(key);
      this.addCount(tier, -1);
      this.subBytes(tier, oldBytes);
      if (old !== undefined) {
        old.release().catch(() => {});
      }
    }
    // 淘汰: 分区项数超上限或字节超配额 → 淘汰该分区最旧项。全局 Map 插入序跨分区交错,
    // 只查头部会在头部属其他分区时 break, 本分区永不淘汰 → 配额被撑爆 (R62 修复:
    // 从头线性扫描取本分区最旧项, 分区内相对序保持近 LRU)
    const maxCount: number = tier === 'large' ? ImageDecodeCache.MAX_ENTRIES_LARGE : ImageDecodeCache.MAX_ENTRIES;
    while (this.countOf(tier) >= maxCount || this.bytesOf(tier) + bytes > quota) {
      let fk = '';
      for (const k of this.cache.keys()) {
        if (ImageDecodeCache.tierOfBucket(ImageDecodeCache.bucketOfKey(k)) === tier) {
          fk = k;
          break;
        }
      }
      if (fk.length === 0) break;   // 本分区已无项 (字节超配额仅可能由单张超配额导致, 已在上方拦截)
      const old = this.cache.get(fk);
      this.cache.delete(fk);
      const oldBytes = this.sizes.get(fk) ?? 0;
      this.sizes.delete(fk);
      this.addCount(tier, -1);
      this.subBytes(tier, oldBytes);
      if (old !== undefined) {
        // 官方语义: PixelMap 用后 release 归还解码内存 (异步释放, 失败忽略)
        old.release().catch(() => {});
      }
    }
    this.cache.set(key, pm);
    this.sizes.set(key, bytes);
    this.addCount(tier, 1);
    this.addBytes(tier, bytes);
    return true;
  }

  /** 失效单条 (文件被清理/内容替换时调用; 释放该 fileId 全部档位 PixelMap 防陈旧解码残留; 已接线于 MediaStore.removeFile/cancel 删文件路径) */
  invalidate(fileId: number): void {
    const prefix = `${fileId}@`;
    const toRemove: string[] = [];
    this.cache.forEach((pm: image.PixelMap, key: string) => {
      if (key.startsWith(prefix)) {
        toRemove.push(key);
      }
    });
    for (let i = 0; i < toRemove.length; i++) {
      const pm = this.cache.get(toRemove[i]);
      this.cache.delete(toRemove[i]);
      const tier: string = ImageDecodeCache.tierOfBucket(ImageDecodeCache.bucketOfKey(toRemove[i]));
      const oldBytes = this.sizes.get(toRemove[i]) ?? 0;
      this.sizes.delete(toRemove[i]);
      this.addCount(tier, -1);
      this.subBytes(tier, oldBytes);
      if (pm !== undefined) {
        // 官方语义: 同 put 淘汰项, PixelMap 用后 release (异步释放, 失败忽略)
        pm.release().catch(() => {});
      }
    }
  }

  /** 清空全部缓存 (多账号切换时调用; R53 F068 起已接线于 MediaStore.dispose —
   *  AccountManager.switchTo/Session 登出均经 dispose 落点, 无需消费方再手动调) */
  reset(): void {
    this.epoch++;   // 作废在途解码回写 (防切号期间旧账号解码完成回填新账号缓存)
    this.cache.forEach((pm: image.PixelMap) => {
      // 官方语义: 同 put 淘汰项, 批量归还解码内存
      pm.release().catch(() => {});
    });
    this.cache.clear();
    // R61: 分区记账随清空归零
    this.sizes.clear();
    this.countSmall = 0;
    this.countMedium = 0;
    this.countLarge = 0;
    this.bytesSmall = 0;
    this.bytesMedium = 0;
    this.bytesLarge = 0;
    this.inFlight.clear();   // 在途 promise 随账号作废 (新账号同键请求重新解码)
  }
}

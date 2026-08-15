/**
 * MediaPlayer — 音视频播放器门面 (R64 自 core/data/MediaPlayer.ets 重建)
 *
 * 迁移来源: commons/core/src/main/ets/data/MediaPlayer.ets (全文件, 2122 行)。
 * 结构: 本文件为门面类 (单例, 与旧类同名同公开方法签名), 承载状态机编排/事件绑定/
 * 监听广播/看门狗/位置记忆; 算法部件按 R64 目标结构迁入子模块:
 *   - core/PlayerEvents.ets        类型/常量/纯函数 (PlayerState/监听器/OPUS/isPathComplete)
 *   - core/PlayerStateMachine.ets  常量 + 状态守卫 (waitAvState/prepareWithWatchdog) + 代数规则
 *   - core/AudioFocus.ets          handleAudioInterrupt 迁入
 *   - source/StreamSource.ets      makeDataSrcCb 回调工厂
 *   - source/SourceStrategy.ets    moov 探测/窗口调度/staging/EOF 续播/全量兜底链
 *   - source/WatermarkPolicy.ets   视频/音频起播水位档
 *   - sink/RawPlayer.ets           AvPlayerSink 吸收 (createRawPlayer 出口)
 *   - sink/SizeTracker.ets         prepared 后宽高快照
 *   - queue/AudioQueue.ets         播放队列 (setQueue/playNext/playPrev/循环模式)
 * 子模块对门面私有状态经回调面 (DataSrcContext/StreamStrategyHost/AudioFocusHost/
 * AudioQueueHost) 访问, 门面公开成员与旧类逐一对齐; 语义逐条保留。
 *
 * 切号/停播反转 (R64): 旧 AccountManager.switchTo/addAccount 与 Session.logout 直接调
 * MediaPlayer.stop; 新门面在 getInstance() 时经 NotificationCenter 订阅
 * TGEvent.SwitchAccount (switchTo 末段 L368 广播覆盖) 与 TGEvent.PlaybackStopRequested
 * (R64-V3: addAccount/logout 等非切换路径) 自行 stop, 见 subscribeStopEvents。
 */
import { media } from '@kit.MediaKit'; // AVPlayer: 本地音视频播放 (fdSrc 数据源 + surfaceId 视频渲染 + 状态机事件, 陷阱见 kit-mediakit.md §2)
import { audio } from '@kit.AudioKit'; // 音频焦点事件类型 (InterruptEvent/ForceType/Hint, FIX-36-4)
import { fileIo as fs } from '@kit.CoreFileKit'; // 沙箱文件 IO: 播放 fd 打开/关闭与 statSync 探测
import { deviceInfo } from '@kit.BasicServicesKit'; // sdkApiVersion: dataSrc 链 API 12+ 判定 (playStreaming)
import { AppConfig, AudioSession, MediaStore, StreamPrefix, NotificationCenter, TGEvent, Logger } from '@tgoh/core';
import {
  PlayerState, PlayerStateListener, PlayerProgressListener, PlayerContextListener, PlayQueueItem, RepeatMode,
  OPUS_ERROR_DETAIL as OPUS_ERROR_DETAIL_CONST,
  isOpusUnsupportedPath as isOpusUnsupportedPathFn,
  isOpusUnsupportedDetail as isOpusUnsupportedDetailFn,
  isPathComplete as isPathCompleteFn,
} from './PlayerEvents';
import { PlayChainCtx, PlayerStateMachine } from './PlayerStateMachine';
import { AudioFocus, AudioFocusHost } from './AudioFocus';
import { DataSrcContext, StreamSource } from '../source/StreamSource';
import { SourceStrategy, StreamStrategyHost } from '../source/SourceStrategy';
import { WatermarkPolicy } from '../source/WatermarkPolicy';
import { SizeTracker } from '../sink/SizeTracker';
import { AudioQueue, AudioQueueHost } from '../queue/AudioQueue';
import { AvPlayerSink } from '../sink/RawPlayer';

const L: Logger = Logger.module('MediaPlayer');

/**
 * 音视频播放器 (AVPlayer, 本地文件) — 根治旧 AudioPlayer/媒体封装问题
 * - 视频: XComponent surface 渲染; 布局宽高比取消息媒体元数据 (MediaViewer
 *   aspectCacheKey, 缺省 16:9; 未接线 AVPlayer videoSizeChange 回调 — 见 R52 状态文件)
 * - 音频: 无 surface 直接播放
 * - 状态机: Loading/Playing/Paused/Ended/Error 事件驱动 UI
 * - 起播看门狗: play() 发出后长时间无 playing 事件 (文件损坏/解码卡死) → 明确错误态, 防无限转圈
 * - 播放来源 (FIX-07-9): 已下载文件直接本地播放; 未全量文件走流式前缀链 — MediaStore
 *   downloaded_prefix_size 检测 + 前缀就绪即起播部分文件 (TDLib 渐进写盘, 边下边播),
 *   失败自动降级"等全量后重播" (retryFullPlay, 仅一次); 前缀无局部路径时 readFilePart
 *   落盘 staging 播放。入口: playAudioStreaming/playVideoStreaming (fileId 语义) 与
 *   playQueueItem (语音/音乐连播自动启用); 既有 path 语义入口行为不变
 * - OGG/Opus 兼容降级 (FIX-08-8): Telegram 语音为 OGG/Opus, API 22 及以下设备 AVPlayer
 *   无法解封装/解码 (失败即 Error); AVTranscoder 转码不可行 (与 AVPlayer 同媒体栈,
 *   且目标格式仅 mp4/AVC/AAC, 见 OPUS_ERROR_DETAIL 决策注释) → 播放失败时把错误 detail
 *   归一为 'opus-unsupported', 供 UI 统一分支"明确提示 + 建议系统播放器打开"
 * - 音频焦点 (FIX-36-4): 链内 AVPlayer 监听 'audioInterrupt' (AVPlayer.on, API 9+),
 *   来电/VoIP/导航抢占焦点时 pause (系统 FORCE 已暂停本流, 同步状态), 焦点回归
 *   (SHARE RESUME) 自动续播 — 对齐 PC pauseOnCall
 */
export class MediaPlayer {
  private static instance: MediaPlayer;
  private player: media.AVPlayer | undefined;
  private state: PlayerState = PlayerState.Idle;
  private stateListeners: Set<PlayerStateListener> = new Set();
  private progressListeners: Set<PlayerProgressListener> = new Set();
  private currentPath: string = '';
  private fd: number = -1;
  /** 当前 this.fd 的归属代数 (与 playGen 联动, 见 discardChain 注释) */
  private fdGen: number = -1;
  /** P1 遗留-13: 当前链 dataSrc 流式文件总大小 (字节; 0=fdSrc/本地全量链) —
   *  timeUpdate 折算 bufferedToMs 用; 随 fd 归属生命周期登记/清除 (play 登记,
   *  releaseInternal/discardChain 归属方清零), 防旧链大小污染新链缓冲水位 */
  private streamTotalSize: number = 0;
  /** V4 契约 2.4.5 规则 4: 当前链流式 fileId (dataSrc 链 seek 水位判定; 0=非流式链) */
  private streamFileId: number = 0;
  /** 当前倍速 (0.5/0.75/1/1.25/1.75/2/3 七档, 见 setSpeed/toPlaybackSpeed; 启动时从本地存储恢复) */
  private speed: number = 1;
  /** 播放音量 (0-1, 持久化; 手动播放起播即用该音量, 自动播放静音不受影响) */
  private volume: number = 1;
  /** 语音位置记忆 (路径→毫秒, 上限 200; 暂停/中途停止后继续播) */
  private voicePos: Map<string, number> = new Map<string, number>();
  /** 视频续播位置记忆 (dialogId|msgId→毫秒, 蓝图四-P1; 重进查看器/重新点击播放恢复上次位置) */
  private videoPos: Map<string, number> = new Map<string, number>();
  /** 音量持久化防抖定时器 (滑杆拖动时合并写盘, 300ms 窗口) */
  private volumePersistTimer: number = -1;
  /** 当前是否为语音(纯音频)播放, 用于位置记忆 */
  private isVoiceCurrent: boolean = false;
  /** 播放代数: 每次 play/stop 递增, 用于作废在途的旧播放链 (快速连点防双音/错播/泄漏) */
  private playGen: number = 0;
  /** 调用方意图代数 (R53 F016 P1-1): 公开 play* 入口与 stop 递增; 流式链在等待前缀
   *  (awaitStreamPrefix/stagePrefixFile) 之后自检 — 期间被更新意图取代则放弃本链
   *  (不递增 playGen/不 emit 状态), 防"先点消息的迟到流式链压掉后点消息"(播错消息);
   *  消费方兜底播放前亦按此代数跳过被取代的意图 (防兜底链复活旧消息) */
  private intentGen: number = 0;
  /** 缓冲中(Loading)暂停待执行标记: playing 事件触发时立即暂停, 防缓冲期间点击暂停失效 */
  private pendingPause: boolean = false;
  /** 起播看门狗定时器: play() 已发出但长时间未收到 playing (文件损坏/解码卡死) →
   *  超时转明确错误态, 防 UI 无限缓冲转圈 (重试走新链释放卡死播放器) */
  private startWatchdog: number = -1;
  /** 当前播放是否循环 (GIF: completed 事件时 seek(0)+play 重播, 不触发 Ended/不撤销锁屏播控) */
  private loop: boolean = false;
  /** 最近一次已知总时长 ms (R53 F016 P3-3): AVPlayer.duration 仅 prepared 后可信,
   *  暂停瞬间偶发为 0 → 锁屏总时长缺失; 以最近一次 >0 的值兜底 */
  private lastKnownDuration: number = 0;
  /** 坑19: 最近一次 timeUpdate 播放位置 (ms) — error 后 av.currentTime 不可读时,
   *  提前 EOF 续播位置的兜底来源 (见 SourceStrategy.currentPositionMs) */
  private lastProgressMs: number = 0;
  /** v5 契约 4.2: 最近一次错误 detail (emitState(Error, d) 时登记; play 成功/空参
   *  入口直接置明文字符串) — 调用方在 play* 返回 false 后凭此给出明确失败文案
   *  (mapPlayError 分支: webm/opus/超时/容器未知/默认) */
  private lastErrorDetail: string = '';

  /** R40 FIX-11-2: 当前链流式 staging 文件 (stream_<fileId>.pre, stagePrefixFile 产物) —
   *  仅流式链登记; 链完结 (stop/被新链取代/播完/失败降级) 即删, 防累积 cacheDir
   *  依赖系统回收 (R39 FIX-31 G2)。单字段语义: 同一时刻仅一条当前链 (playGen 裁决) */
  private stagedPath: string = '';
  /** 音频焦点被抢占标记 (FIX-36-4): INTERRUPT_HINT_PAUSE 时置位 (系统已暂停本流, 临时失焦),
   *  收到 RESUME (共享提示) 时据此自动续播 — 对齐 PC pauseOnCall (来电/导航结束恢复);
   *  INTERRUPT_HINT_STOP (永久失焦) 与用户手动暂停均不置位 — 不自动续播用户主动停的内容 */
  private focusLost: boolean = false;
  /** 当前播放项的消息 id (0=未知; 由 TGPlayerBar 解析路径→消息后经 setCurrentContext 回写) */
  private currentMsgId: number = 0;
  /** 当前播放项所属会话 id (0=未知; 与 currentMsgId 成对) */
  private currentDialogId: number = 0;
  /** 播放项上下文变更监听 (M10 A7: 供 TGPlayerBar 等订阅; 切歌/停止时清 0 并广播) */
  private contextListeners: Set<PlayerContextListener> = new Set();

  // ===== R64 部件 (算法子模块, 见文件头注释) =====
  /** prepared 后视频宽高快照 (R6-7/R63-B2, 红线 5: 必须在 prepared 态读) */
  private readonly sizeTracker: SizeTracker = new SizeTracker();
  /** 流式决策与兜底链 (moov/窗口调度/staging/EOF 续播/全量降级) */
  private readonly strategy: SourceStrategy;
  /** 播放队列 (FIX-36-1: setQueue/playNext/playPrev/循环模式) */
  private readonly audioQueue: AudioQueue;

  /** V4 契约 2.4.5 规则 4: dataSrc 流式链 seek 水位 — 目标字节未下载时的待补发 seek (毫秒;
   *  -1=无; 前缀水位到达后自动补发, 边下边播拖进度条) */
  private pendingSeekMs: number = -1;
  /** R6-9: 水位等待超时句柄 (-1=无) — 目标区间下载停滞 20s 后放弃补发 (原实现永久悬挂,
   *  进度回跳观感"拖了没反应"; 对齐 EOF_REFILL_TIMEOUT_MS) */
  private seekWatermarkTimer: number = -1;
  /** R6-9: 缓冲/未 prepared 期落空的 seek (毫秒; -1=无) — Loading 态 av.seek 抛 5400102
   *  被 catch 吞掉 (静默失败), 记账后 playing 到达补发 (小窗进度条在缓冲期拖动的可用性前提) */
  private deferSeekMs: number = -1;

  // ===== 部件回调面 (闭包捕获私有字段, 判定式与旧内联逐条一致) =====
  /** StreamSource 上下文: dataSrc 回调代数守卫 + fd/streamFileId 读取 */
  private readonly dataSrcCtx: DataSrcContext = {
    isAlive: (gen: number): boolean => gen === this.playGen && this.fd >= 0 && this.fdGen === gen,
    getFd: (): number => this.fd,
    getStreamFileId: (): number => this.streamFileId,
  };
  /** SourceStrategy 上下文: 兜底链访问门面状态/入口 */
  private readonly strategyHost: StreamStrategyHost = {
    isPlayCurrent: (gen: number): boolean => gen === this.playGen,
    getCurrentPath: (): string => this.currentPath,
    setCurrentPath: (p: string): void => { this.currentPath = p; },
    getStagedPath: (): string => this.stagedPath,
    setStagedPath: (p: string): void => { this.stagedPath = p; },
    releaseInternal: (): Promise<void> => this.releaseInternal(),
    emitState: (s: PlayerState, detail: string): void => { this.emitState(s, detail); },
    setCurrentContext: (msgId: number, dialogId: number): void => { this.setCurrentContext(msgId, dialogId); },
    play: (path: string, surfaceId: string, loop: boolean, muted: boolean, msgId: number, dialogId: number,
      fileId: number, streaming: boolean, stagedPath: string, dataSize: number, resumeMs: number): Promise<boolean> =>
      this.play(path, surfaceId, loop, muted, msgId, dialogId, fileId, streaming, stagedPath, dataSize, resumeMs),
  };
  /** AudioFocus 上下文: 音频焦点处理访问门面状态/动作 */
  private readonly audioFocusHost: AudioFocusHost = {
    hasPlayer: (): boolean => this.player !== undefined,
    getState: (): PlayerState => this.state,
    getFocusLost: (): boolean => this.focusLost,
    setFocusLost: (v: boolean): void => { this.focusLost = v; },
    setPendingPause: (v: boolean): void => { this.pendingPause = v; },
    emitState: (s: PlayerState, detail: string): void => { this.emitState(s, detail); },
    stop: (): Promise<void> => this.stop(),
    resume: (): void => { this.resume(); },
  };
  /** AudioQueue 上下文: 队列访问门面上下文/意图代数/播放位置/起播入口 */
  private readonly audioQueueHost: AudioQueueHost = {
    getIntentGen: (): number => this.intentGen,
    getCurrentMsgId: (): number => this.currentMsgId,
    getCurrentDialogId: (): number => this.currentDialogId,
    playerCurrentTime: (): number => {
      if (!this.player) {
        return 0;
      }
      try {
        return this.player.currentTime;
      } catch (e) {
        return 0;
      }
    },
    seek: (ms: number): void => { this.seek(ms); },
    playAudioStreaming: (fileId: number, minBytes: number, msgId: number, dialogId: number): Promise<boolean> =>
      this.playAudioStreaming(fileId, minBytes, msgId, dialogId),
    playAudio: (path: string, msgId: number, dialogId: number): Promise<boolean> =>
      this.playAudio(path, msgId, dialogId),
  };
  /** 停播事件已订阅标记 (getInstance 时订阅, 单例生命周期内不退订) */
  private subscribedStopEvents: boolean = false;

  private constructor() {
    this.strategy = new SourceStrategy(this.strategyHost);
    this.audioQueue = new AudioQueue(this.audioQueueHost);
  }

  // ===== 公共静态 (与旧类同名同语义; 委托 PlayerEvents, 兼容类静态访问与裸符号导入) =====
  /** 错误 detail 归一标记 (FIX-08-8, 决策注释见 core/PlayerEvents.ets OPUS_ERROR_DETAIL) */
  static readonly OPUS_ERROR_DETAIL: string = OPUS_ERROR_DETAIL_CONST;

  /** 路径是否属"低版本设备不可播"的 OGG/Opus (API 22 及以下, 仅按扩展名粗判) */
  static isOpusUnsupportedPath(path: string): boolean {
    return isOpusUnsupportedPathFn(path);
  }

  /** 错误 detail 是否为 OGG/Opus 降级标记 */
  static isOpusUnsupportedDetail(detail: string): boolean {
    return isOpusUnsupportedDetailFn(detail);
  }

  /** 本地完整文件判定 (path 非空且 fs.accessSync 存在) */
  static isPathComplete(path: string): boolean {
    return isPathCompleteFn(path);
  }

  static getInstance(): MediaPlayer {
    if (!MediaPlayer.instance) {
      MediaPlayer.instance = new MediaPlayer();
      MediaPlayer.instance.loadPersistedPrefs();
      MediaPlayer.instance.subscribeStopEvents();
    }
    return MediaPlayer.instance;
  }

  /**
   * R64 切号/停播事件订阅: 旧 AccountManager.switchTo (core L368 post 广播前 stop) 的
   * 播放器停止语义改由本门面自订阅触发 — 两事件任一触发即 stop (幂等):
   *  - TGEvent.SwitchAccount: switchTo 末段广播覆盖;
   *  - TGEvent.PlaybackStopRequested (R64-V3): addAccount (core L255) 与 Session.logout
   *    (core L83) 等非切换路径, 发布方 core; switchTo 亦双发 (双事件 stop 幂等无副作用)。
   */
  private subscribeStopEvents(): void {
    if (this.subscribedStopEvents) {
      return;
    }
    this.subscribedStopEvents = true;
    NotificationCenter.getInstance().observe(TGEvent.SwitchAccount, (): void => {
      this.stop().catch(() => {});
    });
    NotificationCenter.getInstance().observe(TGEvent.PlaybackStopRequested, (): void => {
      this.stop().catch(() => {});
    });
  }

  /** 启动时从本地存储恢复音量/倍速 (AppConfig 通用键值, 同步 getSync; 未存储/非法值回落默认) */
  private loadPersistedPrefs(): void {
    const app = AppConfig.getInstance();
    const rawVol = app.getPreference(PlayerStateMachine.PREFS_KEY_VOLUME, '1');
    if (typeof rawVol === 'string') {
      const v = Number(rawVol);
      if (!isNaN(v) && v > 0 && v <= 1) {
        this.volume = v;
      }
    } else if (typeof rawVol === 'number') {
      if (!isNaN(rawVol) && rawVol > 0 && rawVol <= 1) {
        this.volume = rawVol;
      }
    }
    const rawSpd = app.getPreference(PlayerStateMachine.PREFS_KEY_SPEED, '1');
    if (typeof rawSpd === 'string') {
      const s = Number(rawSpd);
      if (!isNaN(s) && PlayerStateMachine.SPEED_VALUES.indexOf(s) >= 0) {
        this.speed = s;
      }
    } else if (typeof rawSpd === 'number') {
      if (!isNaN(rawSpd) && PlayerStateMachine.SPEED_VALUES.indexOf(rawSpd) >= 0) {
        this.speed = rawSpd;
      }
    }
  }

  /** 视频续播记忆键 (dialogId|msgId, 蓝图四-P1 指定; 仅当前播放上下文非 0 时使用) */
  private videoPosKey(): string {
    return this.currentDialogId + '|' + this.currentMsgId;
  }

  getState(): PlayerState {
    return this.state;
  }

  /** 当前播放文件路径 (用于 UI 判断"正在播放的是否是这条消息") */
  getCurrentPath(): string {
    return this.currentPath;
  }

  /** 当前播放项的消息 id (0=未知/未在播; TGPlayerBar 解析回写) */
  getCurrentMsgId(): number {
    return this.currentMsgId;
  }

  /** 当前播放项所属会话 id (0=未知/未在播) */
  getCurrentDialogId(): number {
    return this.currentDialogId;
  }

  /** 当前调用方意图代数 (R53 F016 P1-1): 流式播放失败 (返回 false) 后调用方凭此判定
   *  "真失败 (可兜底全量播放)" 还是 "等待期间已被更新意图取代 (须跳过兜底)" —
   *  调用方在 playAudioStreaming 返回后立即捕获, 与本值比较, 不等即被取代 */
  getIntentGen(): number {
    return this.intentGen;
  }

  /** 当前播放是否为音频 (无 surface; 供 TGPlayerBar"播完重播"判定 — 音频可直接 playAudio 重放) */
  getCurrentIsAudio(): boolean {
    return this.isVoiceCurrent;
  }

  // ================= FIX-36-1 播放队列 (语音连播/音乐列表, R64 迁 queue/AudioQueue) =================

  /** 设置当前播放队列 (TGPlayerBar 在新播放项起播后按会话内同类型连续消息构建;
   *  空数组=清空; index=当前播放项所在下标)。
   *  一致性守卫: 队列中心项必须与当前播放上下文一致, 否则拒绝 (防过期队列覆盖新播放) */
  setQueue(items: PlayQueueItem[], index: number): void {
    this.audioQueue.setQueue(items, index);
  }

  /** 队列长度 (0=无队列; TGPlayerBar 上一首/下一首可用性依据) */
  getQueueLength(): number {
    return this.audioQueue.getQueueLength();
  }

  /** 当前播放项在队列中的下标 (-1=当前项不在队列, 上一首/下一首禁用) */
  getQueueIndex(): number {
    return this.audioQueue.getQueueIndex();
  }

  /** 当前循环模式 (TGPlayerBar 循环按钮态) */
  getRepeatMode(): RepeatMode {
    return this.audioQueue.getRepeatMode();
  }

  /** 循环模式切换 (TGPlayerBar 循环按钮): 顺序 → 列表循环 → 单曲循环 → 顺序 */
  cycleRepeatMode(): RepeatMode {
    return this.audioQueue.cycleRepeatMode();
  }

  /** 下一首 (TGPlayerBar 按钮): 队列内前进; 队尾时仅 RepeatAll 回绕首项, 否则无操作。
   *  返回是否发起切换 */
  playNext(): boolean {
    return this.audioQueue.playNext();
  }

  /** 上一首 (tdesktop 语义: 播放超过 3s 先重播本项; 否则队列内回退, 队首时仅
   *  RepeatAll 回绕末项)。返回是否发起切换 */
  playPrev(): boolean {
    return this.audioQueue.playPrev();
  }

  /** 记录当前播放项的消息上下文 (TGPlayerBar 解析路径→消息后回写; 0=未知/未在播)。
   *  值未变化不重复广播, 防订阅方无谓刷新。 */
  setCurrentContext(msgId: number, dialogId: number): void {
    if (msgId === this.currentMsgId && dialogId === this.currentDialogId) {
      return;
    }
    this.currentMsgId = msgId;
    this.currentDialogId = dialogId;
    this.emitCurrentContext();
  }

  /** 订阅当前播放项上下文变更 (切歌/停止时收到 (0,0)) */
  onCurrentContextChange(cb: PlayerContextListener): void {
    this.contextListeners.add(cb);
  }

  removeCurrentContextListener(cb: PlayerContextListener): void {
    this.contextListeners.delete(cb);
  }

  private emitCurrentContext(): void {
    for (const cb of this.contextListeners) {
      try {
        cb(this.currentMsgId, this.currentDialogId);
      } catch (e) {
        // ignore
      }
    }
  }

  onStateChange(cb: PlayerStateListener): void {
    this.stateListeners.add(cb);
  }

  removeStateListener(cb: PlayerStateListener): void {
    this.stateListeners.delete(cb);
  }

  onProgress(cb: PlayerProgressListener): void {
    this.progressListeners.add(cb);
  }

  removeProgressListener(cb: PlayerProgressListener): void {
    this.progressListeners.delete(cb);
  }

  private emitState(s: PlayerState, detail: string): void {
    this.state = s;
    // v5 契约 4.2: Error 时登记 detail 供调用方 mapPlayError 用 (含看门狗/avplayer-error)
    if (s === PlayerState.Error) {
      this.lastErrorDetail = detail;
    }
    for (const cb of this.stateListeners) {
      try {
        cb(s, detail);
      } catch (e) {
        // ignore
      }
    }
  }

  /** v5 契约 4.2: 最近一次错误 detail (''=无/上次成功) — play* 返回 false 后调用方
   *  凭此分支文案 (webm/opus-unsupported/prepare 或 start 超时/默认) */
  getLastErrorDetail(): string {
    return this.lastErrorDetail;
  }

  private emitProgress(pos: number, dur: number, bufferedTo: number): void {
    for (const cb of this.progressListeners) {
      try {
        cb(pos, dur, bufferedTo);
      } catch (e) {
        // ignore
      }
    }
  }

  /** 播放视频 (本地完整文件, fdSrc 链 — 视频决策 §2.3 分支 A 专用入口): 仅"path 非空且
   *  文件 complete (MediaStore.isComplete / MediaPlayer.isPathComplete)"时调用, 最快、可 seek;
   *  未完整/未下载文件必须走 playVideoStreaming (分支 B), 禁止本入口播部分文件 (坑 #12/13 铁律
   *  不改 dataSrc/ByteSource, 分流只在调用侧)。
   *  surfaceId 来自 XComponent.onSurfaceCreated (UI 手册坑 #11: 禁止 getXComponentSurfaceId 当主路径);
   *  loop=true 播完自动从头循环 (GIF); muted=true 起播前即静音 (视口自动播放, 消除起播瞬间
   *  音频外放; 用户手动播放走默认音量); msgId/dialogId 可选消息上下文 (0=未知, 调用方按需传入,
   *  与 setCurrentContext 同源; chatId 只拒 0, 群/频道为负)。
   *  返回是否成功接管播放 (失败/被新播放取代返回 false)。
   *  边界: 查看器打开期间气泡禁止调用 — 调用方以 MediaViewerSession.isOpen 保证门控。 */
  async playVideo(path: string, surfaceId: string, loop: boolean = false, muted: boolean = false, msgId: number = 0, dialogId: number = 0): Promise<boolean> {
    // v5 契约 4.2: 空 path/surface 直接 false (不 createAVPlayer 空跑后失败), 记明确 detail
    if (path.length === 0 || surfaceId.length === 0) {
      this.lastErrorDetail = 'missing-path-or-surface';
      return false;
    }
    this.intentGen++;   // R53 F016 P1-1: 路径播放即作废在途流式意图 (晚到前缀链不得覆盖)
    return this.play(path, surfaceId, loop, muted, msgId, dialogId);
  }

  /** PiP: 迁移视频渲染 surface (不重建播放器)。
   *  AVPlayer.surfaceId 可重新赋值, 切到 PiP 小窗 XComponent 的 surface 继续渲染。
   *  适用场景: 全屏 MediaViewer → PiP 画中画小窗。返回当前是否成功重绑。 */
  updateSurface(newSurfaceId: string): boolean {
    if (!this.player || newSurfaceId.length === 0) {
      return false;
    }
    try {
      this.player.surfaceId = newSurfaceId;
      return true;
    } catch (e) {
      // 状态不允许或 surfaceId 无效 → 静默失败
      return false;
    }
  }

  /** PiP: 当前播放路径与目标路径是否一致 (判断是否可复用播放器做 PiP) */
  isPlayingPath(path: string): boolean {
    return this.currentPath === path && this.player !== undefined;
  }

  /** 播放音频 (语音消息/音乐, 无需 surface); msgId/dialogId 可选消息上下文 (0=未知);
   *  返回是否成功接管播放 (失败/被新播放取代返回 false) */
  async playAudio(path: string, msgId: number = 0, dialogId: number = 0): Promise<boolean> {
    this.intentGen++;   // R53 F016 P1-1: 同 playVideo — 路径播放作废在途流式意图
    return this.play(path, '', false, false, msgId, dialogId);
  }

  // ================= FIX-07-9 流式播放前缀 (07-9) =================

  /**
   * 流式播放入口 (音频/语音, 无需 surface; FIX-07-9): 未全量文件先播已下载前缀 (边下边播) —
   * WatermarkPolicy.awaitStreamPrefix 检测 downloaded_prefix_size, 前缀就绪即起播 TDLib 部分下载
   * 文件 (渐进写盘, 播放随下载继续); 起播/播放中失败自动降级"等全量后重播" (仅一次),
   * 仍失败走常规错误态。语音/音乐连播 (playQueueItem) 已内置启用。
   * @param fileId TDLib 文件 id (需已关联可下载文件)
   * @param minBytes 前缀阈值覆盖 (0=按文件大小 5% 计算, 封顶 2MB, 见 WatermarkPolicy)
   * @return 是否成功接管播放; false=前缀不可得/超时 (调用方按需降级全量等下载)
   */
  async playAudioStreaming(fileId: number, minBytes: number = 0, msgId: number = 0, dialogId: number = 0): Promise<boolean> {
    const intent = ++this.intentGen;   // R53 F016 P1-1: 登记本意图 (等待期间被新意图取代则放弃)
    return this.playStreaming(fileId, '', minBytes, false, false, msgId, dialogId, intent, false);
  }

  /**
   * 流式播放入口 (视频, 需 surface; FIX-07-9): 语义同 playAudioStreaming, 供视频查看器/
   * 视频气泡"点击播放未下载视频"接线 (既有 path 语义入口 playVideo 不变)。
   * 视频决策 §2.3 分支 B: 仅"path 空或文件未 complete"时调用 — 内部按 moov 决策走
   * dataSrc (API 12+) / fdSrc 前缀链, 铁律不改 (坑 #12: dataSrc 回调禁返回 0;
   * 坑 #13: 仅 offset≥size 才 -1)。返回 false = 前缀不可得/超时/moov 'back'
   * (已下完的本地完整文件绝不允许走本入口 — 会拖进 dataSrc 致 moov 尾/洞/超时 → "播放失败")。
   * R63-B2: 视频档起播阈值抬高 (12%/3MB/64MB, 见 WatermarkPolicy) —
   * 原 min(1MB, 5%) 水位过低 → 播放追上下载 → dataSrc -2 → 播放器重链塌线。
   * 调用方降级: false 时走 MediaStore.download(fileId, 16) 全量 (W8: 显式等待档,
   *  与查看器降级 p16 对齐; R8 翻转后数字大=高优先, p1 为最低档), 完成转 playVideo —
   * 禁止只 toast 停在黑屏 (契约失败文案: 流式失败降全量时用 video_stream_fallback)。
   * 边界: 查看器打开期间气泡禁止调用 (同上 playVideo, 调用方以 MediaViewerSession.isOpen 门控)。 */
  async playVideoStreaming(fileId: number, surfaceId: string, minBytes: number = 0, loop: boolean = false, muted: boolean = false, msgId: number = 0, dialogId: number = 0): Promise<boolean> {
    if (fileId <= 0 || surfaceId.length === 0) {
      return false;
    }
    const intent = ++this.intentGen;   // R53 F016 P1-1: 同 playAudioStreaming
    return this.playStreaming(fileId, surfaceId, minBytes, loop, muted, msgId, dialogId, intent, true);
  }

  /** FIX-07-9 内部: 前缀就绪 → 起播 (局部路径直播; 无局部路径时 readFilePart 落盘 staging)。
   *  前缀不可得 (超时/无效/失败) 返回 false, 调用方降级现有"等全量"语义。
   *  @param intent 入口登记的意图代数 (R53 F016 P1-1): 等待前缀期间被更新意图
   *  (用户点了其他消息/停止/路径播放) 取代时放弃本链 — 不递增 playGen、不 emit 状态,
   *  防"先点消息的迟到流式链压掉后点消息"(播错消息); 调用方凭返回 false + intentGen
   *  自检区分「真失败」与「已被取代」, 后者跳过兜底全量播放
   *  @param isVideo 视频流式档 (R63-B2): true 走视频起播阈值 (12%/3MB/64MB, 超时 30s,
   *  见 WatermarkPolicy.awaitStreamPrefix), 音频链 false 走原 5% 档行为完全不变 */
  private async playStreaming(fileId: number, surfaceId: string, minBytes: number, loop: boolean, muted: boolean, msgId: number, dialogId: number, intent: number, isVideo: boolean = false): Promise<boolean> {
    if (fileId <= 0) {
      return false;
    }
    let pre: StreamPrefix | undefined = undefined;
    try {
      pre = await WatermarkPolicy.awaitStreamPrefix(fileId, minBytes, isVideo);
    } catch (e) {
      pre = undefined;   // 超时/无效/切号: 调用方降级全量
    }
    if (pre === undefined) {
      return false;
    }
    if (intent !== this.intentGen) {
      // 等待前缀期间已被更新意图取代 (用户点了其他消息/停止): 放弃本链, 不触碰共享状态
      return false;
    }
    if (pre.path.length > 0) {
      // R54 D1: 局部路径可用 + 大小已知 + API 12+ → 尝试 dataSrc 流式链 (真边下边播):
      // moov 决策 (SourceStrategy.probeMoovPosition) 先行 — 头部/moov 窗口就绪后起播,
      // 回调直读渐进写盘的部分文件, 消费完前缀不断流; moov 在前时不做尾部预取
      // (保文件连续增长, 回调判据准确, 见 prefetchTail needTail 注释);
      // 失败由 play 内部降级链 (retryFullPlay) 兜底, 行为不劣于旧 fdSrc 链
      if (!pre.completed && pre.size > 0 && deviceInfo.sdkApiVersion >= 12) {
        // R61 (设计文档 §5.2): moov 决策 — moov 在 mdat 后且前部 ≥10MB 时 dataSrc 解析
        // 必失败 (AVPlayer 官方约束), 头尾窗口预取无法救 (原实现 prepare 挂 30s 看门狗
        // 后全量重下 — 用户体感"点开长时间不播"); 探测后直接走全量兜底链 (已有字节续传)
        const moovPos: string = await SourceStrategy.probeMoovPosition(fileId);
        if (intent !== this.intentGen) {
          return false;   // 探测期间被更新意图取代 (同上语义)
        }
        if (moovPos === 'back') {
          // R6-9 (用户"几百 MB 大视频必须边下边播"): 'back' (moov 在尾且 mdat≥10MB) 不再
          // 一刀切放弃 — 原实现直接全量下载, 几百 MB 视频要等下载完才能看 (最痛场景)。
          // dataSrc 声明完整 fileSize + 尾部窗口预取到 moov 后, prepare 大概率可行
          // ("moov 前字段<10M" 是 http 渐进播放的约束, 对 fileSize 已知的 dataSrc 场景
          // 未证实适用); 失败由 prepare 看门狗/错误链自然走 retryFullPlay 全量兜底,
          // 代价 = 一次尝试时间, 收益 = 大视频秒级起播。
          SourceStrategy.prefetchTail(fileId, pre.size, true);
          return this.play(pre.path, surfaceId, loop, muted, msgId, dialogId, fileId, true, '', pre.size);
        }
        if (moovPos !== 'unknown') {
          // 'front' (moov 在前): prepare 只需头部, 尾部窗口预取不必要且有害 —
          // TDLib 按绝对偏移写盘 (pwrite), 尾部先行会使局部文件 size 直接顶满而
          // 中段成洞; dataSrc 回调以 statSync(fd).size 判可用性会误判空洞为已就绪,
          // 读到零字节 → 解码错 → 误触发全量降级 ("边下边播" 实际只剩首 1-2MB)。
          // 只做头部+全量窗口: 文件从 0 连续增长, 回调判据恒准确。
          // 'tail' (mdat 在前且 <10MB): moov 在文件尾, 需尾部窗口预取供 prepare。
          SourceStrategy.prefetchTail(fileId, pre.size, moovPos === 'tail');
          return this.play(pre.path, surfaceId, loop, muted, msgId, dialogId, fileId, true, '', pre.size);
        }
        // 'unknown' (非 mp4 / 探测失败): 不进 dataSrc — REFERENCE §4.2② webm/mkv 行
        // 规定 fdSrc 前缀播 (线性播; seek 弱): 前缀水位 = awaitStreamPrefix 阈值
        // (R63-B2: 视频档 size×12% 下限 3MB 上限 64MB, 见 WatermarkPolicy;
        // 音频/通用 size×5% 下限 256KB 上限 2MB — 契约参考值 "1MB" 未单独实现,
        // 小 webm 以更低水位起播, 偏差见报告);
        // 解码前提: API<23 无 VP8/VP9 解码 (avcodec-support-formats 表, 兼容基线 22),
        // webm 视频在低版本设备不可播; 音频 (mp3/ogg 等无 moov 盒) 同走下方 fdSrc 前缀链
        // (REFERENCE §4.4② 前缀 256KB 即播, 与阈值下限一致);
        // 流式降级: fdSrc length=-1 锚定赋值时刻文件大小, 播完已下前缀即 EOF → 播放中
        // 错误 → 坑19 提前 EOF 判定 (文件仍在增长) → 记 position, 订阅前缀水位
        // (onPrefixWatermark, 见 SourceStrategy.waitRefill) 补足余量后 reset/prepare 续播
        // (retryFromError, §6.2 坑19 "提前 EOF=缓冲"); 下载停滞/续播失败 →
        // retryFullPlay 等全量后从头重播
      }
      // 局部路径可用: 直播部分下载文件 (TDLib 渐进写盘, 播放随下载继续);
      // completed=true 时非流式链 (全量文件, 无降级语义)
      return this.play(pre.path, surfaceId, loop, muted, msgId, dialogId, fileId, !pre.completed);
    }
    // 前缀就绪但 TDLib 未暴露局部路径: readFilePart 前缀落盘后播放 (流式链, 失败降级全量);
    // staged 传入 play 登记为 staging 文件 (R40 FIX-11-2: 链完结清理)
    const staged = await SourceStrategy.stagePrefixFile(fileId, pre.prefixSize);
    if (intent !== this.intentGen) {
      // 落盘期间被更新意图取代: 同上放弃 (staging 文件由本链登记后新链 play 清理/覆盖)
      return false;
    }
    if (staged.length > 0) {
      return this.play(staged, surfaceId, loop, muted, msgId, dialogId, fileId, true, staged);
    }
    return false;
  }

  /** 返回是否成功接管播放: true=本链成功播放; false=失败或已被更新的 play/stop 取代。
   *  fileId/streaming (FIX-07-9): 流式前缀链标记 — 起播失败自动降级"等全量后重播" (仅一次),
   *  详见 playStreaming/retryFullPlay; 非流式链 (fileId=0) 行为不变。
   *  dataSize (R54 D1): >0 时走 dataSrc 流式链 (直读渐进写盘的部分文件, 边下边播不断流),
   *  0=默认 fdSrc 链 (行为不变)。 */
  private async play(path: string, surfaceId: string, loop: boolean = false, muted: boolean = false, msgId: number = 0, dialogId: number = 0, fileId: number = 0, streaming: boolean = false, stagedPath: string = '', dataSize: number = 0, resumeMs: number = 0): Promise<boolean> {
    // 代数递增并登记本链 (后调用者胜出): 异步链在每个 await 点自检代数,
    // 过期立即释放自建 AVPlayer/fd — 根治快速连点"双音同时播/先点后播/泄漏"
    L.info('player.play enter: path=%{public}s sidLen=%{public}d fid=%{public}d streaming=%{public}s dataSize=%{public}d',
      path, surfaceId.length, fileId, String(streaming), dataSize);
    this.playGen++;
    this.pendingPause = false;   // 新播放链不继承旧链的待执行暂停
    this.focusLost = false;      // FIX-36-4: 新链不继承旧链的焦点抢占标记 (防误自动续播)
    // R40 FIX-11-2: 登记本链 staging (stagePrefixFile 产物) 并清理旧链 staging — 换链即删
    // 防累积 (R39 FIX-31 G2); 同路径 (同一 fileId 重播, stagePrefixFile 已 TRUNC 重写)
    // 跳过删除, 防误删本链刚落盘的 staging 文件
    const prevStaged: string = this.stagedPath;
    this.stagedPath = stagedPath;
    if (prevStaged.length > 0 && prevStaged !== stagedPath) {
      SourceStrategy.cleanupStagedPath(prevStaged);
    }
    const gen = this.playGen;
    await this.releaseInternal();
    if (gen !== this.playGen) {
      return false;   // 等待期间已被更新的 play/stop 取代 (非失败, 仅未接管)
    }
    this.currentPath = path;
    this.loop = loop;
    // P1 遗留-13: 登记本链流式总大小 (dataSize>0=dataSrc 链, timeUpdate 折算 bufferedToMs;
    // 0=fdSrc/本地全量链, 缓冲水位恒为全量)
    this.streamTotalSize = dataSize;
    // V4 契约 2.4.5 规则 4: 登记本链 fileId (seek 水位判定用; releaseInternal 同步清零)
    if (fileId > 0) {
      this.streamFileId = fileId;
    }
    // 上下文随播放起点同步 (调用方未传时为 0=未知; 与上一项的 (0,0) 相同则静默)
    this.setCurrentContext(msgId, dialogId);
    // FIX-36-1: 新播放项与队列中心不一致 (且上下文已知) → 作废队列, 防跨消息/跨会话
    // 串播 (语音气泡起播即传 msgId/dialogId, 重播同一条时上下文一致不清队列)
    this.audioQueue.invalidateIfMismatch(msgId, dialogId);
    this.emitState(PlayerState.Loading, '');
    let av: media.AVPlayer | undefined;
    let fd: number = -1;
    let registeredForShared: boolean = false;   // 本链 AVPlayer 是否已登记为共享 this.player (discardChain 双释放防护)
    try {
      // 官方语义: AVPlayer 实例创建后初始为 idle 态; 官方建议创建后
      // 先注册事件 (本链 bindEvents 在下方提前绑定) 再走状态机
      // (fdSrc → surfaceId → prepare)。创建失败抛错 (系统媒体服务不可用等),
      // 由本 catch 统一走 discardChain 清理
      av = await AvPlayerSink.createRawPlayer();
      if (gen !== this.playGen) {
        // 本链已过期: 立即释放, 不接管播放器
        await this.discardChain(av, fd, gen, registeredForShared);
        return false;
      }
      this.player = av;
      registeredForShared = true;   // 登记共享引用 (此后 discardChain 需按共享归属释放, 见 discardChain 注释)
      // FIX-07-9: 播放链上下文 (bindEvents 错误回调经闭包共享; 流式链失败降级等全量重播)
      const ctx: PlayChainCtx = {
        gen: gen, fileId: fileId, streaming: streaming, retried: false,
        fdAnchorSize: 0, resumeMs: 0,
        surfaceId: surfaceId, loop: loop, muted: muted, msgId: msgId, dialogId: dialogId,
      };
      this.bindEvents(av, ctx);
      this.isVoiceCurrent = surfaceId.length === 0;
      // AVPlayer 状态机顺序 (官方要求): idle 态先挂 fdSrc 进入 initialized,
      // 再在 initialized 态设置 surfaceId, 最后 prepare — 先设 surfaceId 会丢视频渲染
      fd = fs.openSync(path, fs.OpenMode.READ_ONLY).fd;
      // 尽早登记 fd 归属 (代数): discardChain 按代数判定是否由本链关闭,
      // 避免被后继链 releaseInternal 关闭后、fd 号复用导致误关新链的 fd (ABA)
      this.fd = fd;
      this.fdGen = gen;
      // 坑19: 记录本链 fdSrc 锚定大小 (fdSrc 赋值瞬间文件大小 = 播放器 EOF 窗口) —
      // 提前 EOF 判定基准 (isEarlyEof: error 时磁盘已增长超过本值 = 消费完锚定窗口,
      // 非真解码错误); dataSrc 链 (dataSize>0) 回调按 fileSize 语义无提前 EOF, 不记录
      if (dataSize > 0) {
        ctx.fdAnchorSize = 0;
      } else {
        try {
          ctx.fdAnchorSize = fs.statSync(fd).size;
        } catch (e) {
          ctx.fdAnchorSize = 0;   // statSync 失败: 无法判定 EOF 性质, 走常规降级
        }
      }
      // 官方语义: fdSrc 描述文件数据源 (fd/offset/length), length=-1 = 读到文件尾;
      // 仅 idle 态可设置, 设置后自动转入 initialized 态 (状态机顺序见上注释)
      // R54 D1: dataSize>0 走 dataSrc 流式链 — fdSrc 的 length=-1 在赋值时刻锚定文件大小,
      // TDLib 部分文件随下载增长, 消费完前缀必 EOF 报错 (边下边播中断);
      // dataSrc 回调直读同一 fd (fstatSync 实时探测), 短读不终止流, 有界等待超限走降级链
      if (dataSize > 0) {
        av.dataSrc = {
          fileSize: dataSize,
          callback: StreamSource.make(gen, dataSize, this.dataSrcCtx),
        } as media.AVDataSrcDescriptor;
      } else {
        av.fdSrc = { fd: fd, offset: 0, length: -1 };
      }
      // R6-4 (真机 5400102 实锤): 上述属性赋值后 idle→initialized 的状态转换是异步事件 —
      // 同步紧跟的 surfaceId 赋值在部分设备上发生在 idle 态, AVPlayer 以 5400102 (状态不允许)
      // 拒绝 → 本地完整视频"下载完成后播放必现失败" (且 fallbackToFullDownload 缓存命中后
      // 重放依旧失败, 失败卡循环)。等状态真正到 initialized 再设 surfaceId/prepare。
      if (!(await PlayerStateMachine.waitAvState(av, 'initialized', 2000))) {
        throw new Error('avplayer-init-timeout');
      }
      if (gen !== this.playGen) {
        await this.discardChain(av, fd, gen, registeredForShared);
        return false;
      }
      if (surfaceId.length > 0) {
        // 官方语义: surfaceId 为视频渲染目标 (XComponent.getXComponentSurfaceId),
        // 仅 initialized 态可设置; 纯音频播放 (空串) 不设置
        av.surfaceId = surfaceId;
      }
      // 官方语义: prepare() 异步准备 (解析媒体头/建立解码管线), 成功转入 prepared 态
      // (此后 duration/seek 可用), 失败触发 stateChange('error')/error 双信号 —
      // 由下方代数校验与 catch 路径统一处理
      // R56 M3: prepare 无官方超时事件 (流式前缀/损坏文件可挂起), 看门狗竞争 —
      // 超时抛错走 catch → retryFullPlay 全量降级 (防 UI 永久 Loading)。
      // R6: 预算按通道分档 — 本地完整文件 (dataSize=0, fdSrc) 15s; 流式 (dataSize>0,
      // dataSrc 边下边播) 保持 30s (慢网余量)
      await PlayerStateMachine.prepareWithWatchdog(av,
        dataSize > 0 ? PlayerStateMachine.PREPARE_WATCHDOG_MS : PlayerStateMachine.PREPARE_WATCHDOG_LOCAL_MS);
      if (gen !== this.playGen) {
        // 过期: 本链 fd/AVPlayer 立即释放, 不写共享状态
        await this.discardChain(av, fd, gen, registeredForShared);
        return false;
      }
      // R6-7 (真机"视频一条线"实锤): 消息元数据宽高可能缺失/异常 → 气泡 aspectRatio 塌陷,
      // 记录播放器读到的真实宽高供 UI 修正 (MediaPlayer.getVideoSize → TGVideoBubble
      // aspectOverride 覆盖)。R63-B2 快照移到此处 (prepare 成功=已 prepared): av.width/
      // height 仅 prepared 态有效, 原实现起播前 (initialized) 读恒 0 → getVideoSize 死
      // 代码 (aspectOverride 永不生效); 正确示范见 StoryPlayerSink stateChange 'prepared'
      // 分支; 本处 av 引用可达且属本代链 (上方 gen 校验通过)
      this.sizeTracker.snapshotFrom(av);
      // 应用当前倍速 (用户切视频后保持倍速设置)
      if (this.speed !== 1) {
        try {
          // 官方语义: setSpeed 需在 prepared 态之后设置 (播放中可即时调整);
          // 状态不允许时抛错 — catch 忽略保持默认倍速 (枚举七档见 toPlaybackSpeed)
          av.setSpeed(this.toPlaybackSpeed(this.speed));
        } catch (e) {
          // ignore
        }
      }
      // 位置恢复: 坑19 提前 EOF 续播位置优先 (本次播放链内部续播, 不依赖跨会话记忆;
      // 距结尾 500ms 内视为已播到头, 从头播 — 与新锚定窗口对应的时长比旧窗口更长,
      // 正常续播位置必 < 新 duration-500, 不触发); 之后才是语音/视频位置记忆恢复
      // (现状行为不变)
      if (resumeMs > 0) {
        // 官方语义: av.duration 为 prepared 后媒体总时长 (ms; 未就绪/未知时不可靠)
        if (av.duration > resumeMs + 500) {
          try {
            av.seek(resumeMs);
          } catch (e) {
            // seek 失败从头播
          }
        }
      } else if (this.isVoiceCurrent) {
        const mem = this.voicePos.get(path) ?? 0;
        // 官方语义: av.duration 为 prepared 后媒体总时长 (ms; 未就绪/未知时不可靠,
        // 判据 mem+500 兜底: 距结尾 500ms 内视为已听完)
        if (mem > 1000 && av.duration > mem + 500) {
          try {
            av.seek(mem);
          } catch (e) {
            // seek 失败从头播
          }
        }
      } else if (!this.loop && this.currentMsgId > 0 && this.currentDialogId !== 0) {
        // 视频续播位置记忆 (蓝图四-P1): 重进查看器/重新点击播放恢复上次中断位置;
        // GIF 循环 (loop) 不参与; 距结尾 500ms 内视为看完, 从头播
        const mem = this.videoPos.get(this.videoPosKey()) ?? 0;
        if (mem > 1000 && av.duration > mem + 500) {
          try {
            av.seek(mem);
          } catch (e) {
            // seek 失败从头播
          }
        }
      }
      // 自动播放静音 (M9): 起播前即静音, 消除起播瞬间的音频外放 (视口自动播放要求静音;
      // 静音只作用于本链 AVPlayer 实例, 即使随后被新链取代也不影响其他播放)
      if (muted) {
        try {
          // 官方语义: setVolume(0..1) 设置播放音量 (0=静音), 立即生效; 非法值/
          // 状态不允许抛错 — catch 降级 (音量持久化分支同款)
          av.setVolume(0);
        } catch (e) {
          // 静音失败降级: 起播后仍可能外放一声, 由调用方后续 setVolume(0) 兜底
        }
      } else if (this.volume < 1) {
        // 音量持久化 (B4): 手动播放起播即用上次记忆音量 (滑杆调过的音量跨会话/重启保留)
        try {
          av.setVolume(this.volume);
        } catch (e) {
          // 音量应用失败降级: 默认音量播放
        }
      }
      // 官方语义: play() 开始播放 (仅 prepared/paused 态可调, 播放中调用无效果),
      // 成功进入 playing 态并周期触发 timeUpdate; 失败触发 error — 起播看门狗
      // (START_WATCHDOG_MS) 兜底无 playing 事件的卡死场景
      await av.play();
      if (gen !== this.playGen) {
        // 播放启动瞬间被切走: 释放本链资源
        await this.discardChain(av, fd, gen, registeredForShared);
        return false;
      }
      // 起播看门狗 (F06/B01): play() 已发出但长时间未收到 playing 事件 → 转明确错误态
      // (文件损坏/解码卡死), 防 UI 无限缓冲转圈; playing 事件/释放路径清除
      this.clearStartWatchdog();
      this.startWatchdog = setTimeout(() => {
        this.startWatchdog = -1;
        // 代数/状态双守卫: 被新链取代或已进入 playing/error 后不再误报
        if (this.player === av && this.state === PlayerState.Loading) {
          this.emitState(PlayerState.Error, 'avplayer-start-timeout');
          AudioSession.getInstance().deactivate().catch(() => {});
          // R40 FIX-11-2: 看门狗超时即起播失败, 本链 staging 文件已无用 → 删除防残留
          // (与 catch 路径 L798 同款); 守卫 (this.player===av) 保证 playGen 未前进,
          // stagedPath 未被新链抢登记, 同步段内清理安全 (R52 P2)
          SourceStrategy.cleanupStagedPath(this.stagedPath);
          this.stagedPath = '';
          // R06: 超时链释放资源 (参照 catch 路径, discardChain 按代数关闭本链 AVPlayer/fd),
          // 防 fd/播放器泄漏与 currentPath 残留; 先 emit Error 再清 currentPath —
          // 状态回调内 isMine 判定依赖 currentPath (黑屏残留), 与 catch 路径顺序一致
          this.discardChain(av, fd, gen, registeredForShared).then(() => {
            // 竞态守卫 (R52 新增发现): .then 在 stopReleaseAv 完成后异步执行, 期间新链
            // 可能已接管 (playGen 前进) 并登记自己的 currentPath/上下文 — 仅本链仍是
            // 当前代时才清, 否则新链状态由新链自己负责 (与 catch 路径 recovered 语义对称)
            if (gen === this.playGen) {
              this.currentPath = '';
              this.setCurrentContext(0, 0);
            }
          });
        }
      }, PlayerStateMachine.START_WATCHDOG_MS);
      // v5 契约 4.2: 起播成功清错误 detail (上一失败信息不残留给下次调用方)
      this.lastErrorDetail = '';
      return true;
    } catch (e) {
      if (gen !== this.playGen) {
        // 过期链失败: 仅清理本链资源, 不写共享状态/不触发错误态
        await this.discardChain(av, fd, gen, registeredForShared);
        return false;
      }
      // 初始化失败立即释放本链创建的 AVPlayer/fd: fd 已尽早登记到 this.fd,
      // 本链仍是当前链时 discardChain 按代数关闭
      await this.discardChain(av, fd, gen, registeredForShared);
      // FIX-07-9: 流式链初始化失败 (部分文件不可解封装/损坏/前缀不足) → 降级等全量后重播
      // (retryFullPlay 内部仅一次, 成功则新链接管 — 不 emit Error, 防 UI 闪错)
      let recovered = false;
      if (streaming && fileId > 0) {
        recovered = await this.strategy.retryFullPlay(fileId, surfaceId, loop, muted, msgId, dialogId, gen);
      }
      if (recovered) {
        return true;
      }
      // R40 FIX-11-2: 起播失败且全量降级不可得 → 本链 staging 文件已无用, 删除防残留
      // (recovered=false 前提 = gen 仍为本链, stagedPath 未被新链抢登记, 安全)
      SourceStrategy.cleanupStagedPath(this.stagedPath);
      this.stagedPath = '';
      AudioSession.getInstance().deactivate().catch(() => {});
      // 失败落日志 (错误可见)
      L.error('MediaPlayer play failed, path=%{public}s, err=%{public}s', path, JSON.stringify(e));
      if (streaming && fileId > 0) {
        // R53 F016 P3-3: 流式链 init 失败 → 不发 Error 而发 Idle — 调用方契约上会继续
        // 兜底全量下载重播 (playStreaming 返回 false 即"降级全量"语义), 先 emit Error 会
        // 让 UI 短暂闪错再 Loading (气泡播放态/播放条闪断); 最终成败由兜底链自身状态负责
        // (兜底链仍失败时其非流式链 catch 正常 emit Error)。Error 保留给: 非流式链失败
        // (无兜底) 与起播看门狗/播放中失败 (调用方已拿到接管成功, 无后续兜底)。
        this.emitState(PlayerState.Idle, '');
      } else {
        // 先 emit Error 再清 currentPath — 状态回调内 isMine 判定依赖 currentPath,
        // 先清会让气泡 UI 收不到错误归属 (黑屏残留)
        // FIX-08-8: 低版本设备 OGG/Opus 播放失败 (AVPlayer 无解封装/解码能力, 转码不可行见
        // OPUS_ERROR_DETAIL 决策注释) → 错误 detail 归一 'opus-unsupported', UI 统一分支降级提示
        // R6-4: Error 实例取 message (JSON.stringify(Error) 为 '{}', 看门狗/init 超时文案丢失)
        const detailRaw: string = e instanceof Error ? e.message : JSON.stringify(e);
        this.emitState(PlayerState.Error, this.errorDetailFor(path, detailRaw));
      }
      this.currentPath = '';
      this.setCurrentContext(0, 0);
      return false;
    }
  }

  /** 错误详情归一 (FIX-08-8): 当前路径为低版本设备不可播的 OGG/Opus 时统一
   *  OPUS_ERROR_DETAIL 标记, 否则原样 fallback — UI 无需解析 AVPlayer 原始错误即可分支降级 */
  private errorDetailFor(path: string, fallback: string): string {
    return isOpusUnsupportedPathFn(path) ? OPUS_ERROR_DETAIL_CONST : fallback;
  }

  private bindEvents(av: media.AVPlayer, ctx: PlayChainCtx): void {
    // 控制中心命令 (AVSession play/pause/stop/seek)。R53 F016 P3-2: 每次 bindEvents
    // 覆盖赋值同一单例字段, 链释放时不解绑 — 旧链闭包滞留但命令路由无状态 (命令是
    // 全局意图, 不绑定具体链), 且 resume/pause/seek 内部有播放态/代数守卫, 迟到的
    // 控制中心命令不会作用到错误对象, 风险可忽略, 故不引入解绑路径
    AudioSession.getInstance().onCommand = (cmd: string, positionMs: number): void => {
      if (cmd === 'play') {
        this.resume();
      } else if (cmd === 'pause') {
        this.pause();
      } else if (cmd === 'stop') {
        this.stop().catch(() => {});
      } else if (cmd === 'seek') {
        this.seek(positionMs);
      }
    };
    // FIX-36-4: 音频焦点监听 (来电/导航打断 → pause/resume, 对齐 PC pauseOnCall);
    // 随播放链 AVPlayer 注册; 释放前由 stopReleaseAv 统一 off (R52 P3-4),
    // 另代数守卫 (this.player !== av) 兜底迟到事件, 双保险; 处理逻辑迁 core/AudioFocus
    av.on('audioInterrupt', (ev: audio.InterruptEvent) => {
      // 代数守卫: 旧链迟到的中断事件不得影响当前链 (与 stateChange/error 同款)
      if (this.player !== av) return;
      AudioFocus.handle(ev, this.audioFocusHost);
    });
    av.on('stateChange', (state: string) => {
      // 官方状态机事件: idle → initialized → prepared → playing → paused/completed
      // → stopped → released; error 为任意阶段失败的终态 (与 av.on('error') 双信号,
      // 见下方 error 分支)。回调内仅做状态转发与轻量动作 (起播/暂停/播控同步)
      // 代数守卫: 切歌/停止后旧播放器迟到的回调不得再写共享状态
      if (this.player !== av) return;
      if (state === 'playing') {
        this.clearStartWatchdog();   // 起播成功: 撤销看门狗
        // R6-7: 起播成功日志 (hilog 排障锚点 — 播放链是否真正到达解码输出)
        L.info('player playing: %{public}s', this.currentPath);
        // R6-9: 缓冲期落空的 seek 补发 (Loading 态 av.seek 不可调已记账)
        if (this.deferSeekMs >= 0) {
          const d: number = this.deferSeekMs;
          this.deferSeekMs = -1;
          try {
            this.player.seek(d);
          } catch (e) {
            // 补发失败放弃 (越界等)
          }
        }
        this.emitState(PlayerState.Playing, '');
        // 缓冲中点击的暂停: 恢复播放瞬间立即执行 (AVPlayer 缓冲态不可暂停)
        if (this.pendingPause) {
          this.pendingPause = false;
          // 官方语义: pause() 返回 Promise (仅 playing 态可调, 5400102 走 rejection) —
          // 状态竞态下拒绝属预期, catch 防 unhandled rejection (R52 P3)
          this.player.pause().catch(() => {});
        }
        // 注册锁屏播控 (标题=文件名, 位置=当前)
        const dur = this.player ? (this.player.duration as number) : 0;
        if (dur > 0) {
          this.lastKnownDuration = dur;
        }
        const title = this.currentPath.length > 0 ? this.currentPath.split('/').pop() ?? '' : '';
        AudioSession.getInstance().activate(title, dur, 0, true).catch(() => {});
      } else if (state === 'paused') {
        this.emitState(PlayerState.Paused, '');
        // 暂停态同步到控制中心 (R53 F016 P3-3: duration 可能为 0 — AVPlayer 仅 prepared
        // 后可信, 暂停瞬间偶发未就绪 → 回退最近一次已知时长, 防锁屏总时长缺失)
        const raw = this.player ? (this.player.duration as number) : 0;
        if (raw > 0) {
          this.lastKnownDuration = raw;
        }
        const dur = raw > 0 ? raw : this.lastKnownDuration;
        AudioSession.getInstance().activate('', dur, 0, false).catch(() => {});
      } else if (state === 'completed') {
        // GIF 循环: seek(0)+play 从头重播, 不触发 Ended/不撤销锁屏播控 (循环中 UI 保持播放态)
        if (this.loop) {
          try {
            // 官方语义: seek 同步返回 (仅 prepared/playing/paused/completed 可调, 越界抛错 —
            // 由 try/catch 兜底); play 返回 Promise (5400102 走 rejection, .catch 兜底 R52 P3)
            this.player.seek(0);
            this.player.play().catch(() => {});
          } catch (e) {
            // 循环 seek/play 失败 → 降级走正常结束路径 (防静默卡死);
            // R40 FIX-11-2: 循环链若为流式 staging (GIF 前缀), 结束即清临时文件
            SourceStrategy.cleanupStagedPath(this.stagedPath);
            this.stagedPath = '';
            this.emitState(PlayerState.Ended, '');
            AudioSession.getInstance().deactivate().catch(() => {});
          }
          return;
        }
        // 语音听完 → 清记忆位置 (下次从头播)
        if (this.isVoiceCurrent && this.currentPath.length > 0) {
          this.voicePos.delete(this.currentPath);
        }
        // 视频播完 → 清续播记忆 (下次从头播; 与语音听完对称, GIF 循环不经过本分支)
        if (!this.isVoiceCurrent && this.currentMsgId > 0 && this.currentDialogId !== 0) {
          this.videoPos.delete(this.videoPosKey());
        }
        // FIX-36-1: 播放队列自动连播 (语音连播/音乐列表; 队列仅语音/音乐构建, 见 TGPlayerBar):
        // RepeatOne 单曲循环 seek(0)+play 复用本播放器 (与 GIF 循环同款, 锁屏播控保持);
        // 推进下一项不 emit Ended (避免播放条/气泡闪结束态); 顺序模式播完列表尾 → 正常结束。
        // 守卫: 队列中心必须与当前播放上下文一致 (起播未带上下文的调用方 — 如共享媒体列表 —
        // 队列可能已过期, 不触发连播, 防串播)
        if (this.currentMsgId > 0 && this.audioQueue.centerMatches(this.currentMsgId, this.currentDialogId)) {
          if (this.audioQueue.isRepeatOne()) {
            try {
              // 官方语义: seek 同步 (同 GIF 循环); play 返回 Promise — .catch 兜底 rejection (R52 P3)
              this.player.seek(0);
              this.player.play().catch(() => {});
              return;
            } catch (e) {
              // 单曲循环 seek/play 失败 → 降级走队列推进 (防静默卡死)
            }
          }
          const next = this.audioQueue.nextIndexAfterEnd();
          if (next >= 0) {
            this.audioQueue.playQueueItem(next).catch(() => {
              // 连播失败 (下一段下载失败/文件损坏): 停在本项结尾, 走正常结束路径
              this.emitState(PlayerState.Ended, '');
              AudioSession.getInstance().deactivate().catch(() => {});
            });
            return;
          }
        }
        // R40 FIX-11-2: 播完即清流式 staging 文件 (R39 FIX-31 G2) — 队列推进/循环路径
        // 已提前 return, 走到本行即本条真正结束; 同步段内无并发抢登记风险
        SourceStrategy.cleanupStagedPath(this.stagedPath);
        this.stagedPath = '';
        this.emitState(PlayerState.Ended, '');
        AudioSession.getInstance().deactivate().catch(() => {});
      }
      else if (state === 'error') {
        // FIX-07-9: 流式链错误 (前缀不足/EOF/解码中断) → 降级等全量重播 (仅一次, 防递归);
        // 坑19: 提前 EOF (fdSrc 锚定窗口消费完, 文件仍在增长) 判为"缓冲"而非失败 —
        // 记续播位置, retryFromError 补水位后 reset/prepare 续播 (保留 position, 不从头)
        if (ctx.streaming && ctx.fileId > 0 && !ctx.retried) {
          ctx.retried = true;
          if (SourceStrategy.isEarlyEof(this.fd, ctx.fdAnchorSize)) {
            ctx.resumeMs = SourceStrategy.currentPositionMs(this.player, this.lastProgressMs);
          }
          this.strategy.retryFromError(av, ctx).catch(() => {});
          return;
        }
        if (ctx.retried) {
          return;   // 已走降级重试: 迟到的第二个错误信号忽略 (新链已接管/报错)
        }
        // FIX-08-8: OGG/Opus 低版本设备错误归一 (同 catch 路径, 见 OPUS_ERROR_DETAIL)
        this.emitState(PlayerState.Error, this.errorDetailFor(this.currentPath, 'avplayer-error'));
        AudioSession.getInstance().deactivate().catch(() => {});
      }
    });
    av.on('timeUpdate', (time: number) => {
      // 官方语义: timeUpdate 播放进度事件, 参数=当前播放位置 (ms), 仅 playing 态
      // 周期性触发; 本处以此驱动位置记忆/进度广播与锁屏播控同步 (AudioSession 内 5s 节流)
      // 代数守卫: 旧链迟到的进度事件不得污染新链的 voicePos/进度
      if (this.player !== av) return;
      // 坑19: 记录最近播放位置 (EOF 续播判定/兜底, 见 SourceStrategy.currentPositionMs)
      this.lastProgressMs = time;
      // R53 F016 P3-3 同款兜底 (见 paused 分支): duration 仅 prepared 后可信,
      // 暂停/切链瞬间偶发为 0 — 以最近一次已知时长兜底, 防 bufferedTo 瞬态归零
      // (缓冲条跳变) 与进度条总时长闪烁
      const raw = this.player ? (this.player.duration as number) : 0;
      if (raw > 0) {
        this.lastKnownDuration = raw;
      }
      const dur = raw > 0 ? raw : this.lastKnownDuration;
      // 语音位置记录 (供中断后恢复)
      if (this.isVoiceCurrent && this.currentPath.length > 0) {
        this.voicePos.set(this.currentPath, time);
        if (this.voicePos.size > PlayerStateMachine.VOICE_POS_MAX) {
          const firstKey = this.voicePos.keys().next();
          if (!firstKey.done) {
            this.voicePos.delete(firstKey.value);
          }
        }
      } else if (!this.isVoiceCurrent && !this.loop
        && this.currentMsgId > 0 && this.currentDialogId !== 0) {
        // 视频续播位置记录 (dialogId|msgId; GIF 循环不记, 播完在 completed 清除)
        this.videoPos.set(this.videoPosKey(), time);
        if (this.videoPos.size > PlayerStateMachine.VIDEO_POS_MAX) {
          const firstKey = this.videoPos.keys().next();
          if (!firstKey.done) {
            this.videoPos.delete(firstKey.value);
          }
        }
      }
      // 控制中心位置同步 (AudioSession 内部 5s 节流)
      AudioSession.getInstance().update(time, this.state === PlayerState.Playing).catch(() => {});
      // P1 遗留-13: 缓冲水位 (缓冲条数据源) — dataSrc 流式链按磁盘已下字节/文件总大小
      // 折算 (TDLib 渐进写盘, statSync 实时探测; 与 StreamSource 同一 fd 语义);
      // fdSrc/本地全量链 (streamTotalSize<=0) 视为全量就绪 → bufferedTo=duration
      let bufferedTo: number = dur;
      if (this.streamTotalSize > 0 && this.fd >= 0) {
        try {
          const haveBytes: number = fs.statSync(this.fd).size;
          const frac: number = Math.min(1, haveBytes / this.streamTotalSize);
          bufferedTo = dur * frac;
        } catch (e) {
          bufferedTo = dur;   // fd 竞态/文件被回收: 按全量就绪兜底 (不误报低水位)
        }
      }
      this.emitProgress(time, dur, bufferedTo);
    });
    av.on('error', () => {
      // 官方语义: error 事件在任意状态机阶段失败时触发 (无参数), 与 stateChange
      // 'error' 成对出现且顺序不定 — 两处共用 ctx.retried 防重复降级/双错误态
      // 代数守卫: 旧链迟到的 error 不得触发当前链错误态
      if (this.player !== av) return;
      // FIX-07-9: 流式链错误 → 降级等全量重播 (与 stateChange 'error' 同钩子, retried 防双信号);
      // 坑19: 提前 EOF 判定同 stateChange 'error' 分支 (retried 置位后双信号只判定一次)
      if (ctx.streaming && ctx.fileId > 0 && !ctx.retried) {
        ctx.retried = true;
        if (SourceStrategy.isEarlyEof(this.fd, ctx.fdAnchorSize)) {
          ctx.resumeMs = SourceStrategy.currentPositionMs(this.player, this.lastProgressMs);
        }
        this.strategy.retryFromError(av, ctx).catch(() => {});
        return;
      }
      if (ctx.retried) {
        return;
      }
      // FIX-08-8: OGG/Opus 低版本设备错误归一 (同 catch 路径, 见 OPUS_ERROR_DETAIL)
      this.emitState(PlayerState.Error, this.errorDetailFor(this.currentPath, 'avplayer-error'));
      AudioSession.getInstance().deactivate().catch(() => {});
    });
  }

  pause(): void {
    // 官方语义: pause() 仅 playing 态可调, 其他状态调用抛 5400102 Operation not
    // allowed (见 AudioFocus 注释) — 故先判状态; 缓冲中 (Loading) 未进入
    // playing 无法直接暂停 → 记 pendingPause, playing 事件到达时立即执行
    if (this.state === PlayerState.Playing && this.player) {
      // 官方语义: pause() 返回 Promise (仅 playing 态可调, 5400102 走 rejection) —
      // 状态守卫后仍有竞态窗口 (焦点事件/完成事件交错), .catch 防 unhandled rejection (R52 P3)
      this.player.pause().catch(() => {});
      this.pendingPause = false;
    } else if (this.state === PlayerState.Loading) {
      // 缓冲中 AVPlayer 未进入 playing, pause() 无效: 记待执行暂停, playing 事件时立即暂停
      this.pendingPause = true;
    }
  }

  resume(): void {
    // 取消缓冲期待执行暂停: Loading 期间 (控制中心 play 命令/播放条二次点击等) 发起的
    // resume 语义为"继续播放", 必须清除 pendingPause, 否则 playing 事件到达时仍被立即
    // 暂停 — 暂停/恢复不对称 (缓冲期点击暂停后无法取消)
    this.pendingPause = false;
    if (this.player && this.state === PlayerState.Paused) {
      // 官方语义: play() 仅 prepared/paused 态可调 — 先判状态防跨态调用;
      // play 返回 Promise (5400102 走 rejection), .catch 兜底竞态 (R52 P3)
      this.player.play().catch(() => {});
    }
  }

  seek(ms: number): void {
    if (this.player) {
      // R6-9: 缓冲中/未 prepared — av.seek 仅 prepared/playing/paused/completed 可调,
      // Loading 态调用抛错被吞 = 静默失败; 记 deferSeekMs, playing 事件到达补发
      if (this.state === PlayerState.Loading) {
        this.deferSeekMs = ms;
        return;
      }
      // V4 契约 2.4.5 规则 4 (seek 水位): dataSrc 流式链 seek 到未下载区间 → 不下发 seek
      // (AVPlayer seek 未就绪区间会失败/卡缓冲), 改请求该区间下载窗口 (单窗口改区间语义,
      // 契约 2.4.3 规则 4) + 订前缀水位, 目标字节到达后自动补发 seek
      if (this.streamTotalSize > 0 && this.streamFileId > 0) {
        const dur: number = this.player.duration as number;
        if (dur > 0 && ms > 0 && ms < dur) {
          const targetBytes: number = Math.floor((ms / dur) * this.streamTotalSize);
          const prefix: number = MediaStore.getInstance().prefixSizeOf(this.streamFileId);
          if (targetBytes > prefix) {
            this.pendingSeekMs = ms;
            // R6-9: 水位等待 20s 超时 — 下载停滞时放弃补发 (原实现永久悬挂), 保持当前播放
            if (this.seekWatermarkTimer >= 0) {
              clearTimeout(this.seekWatermarkTimer);
            }
            this.seekWatermarkTimer = setTimeout(() => {
              this.seekWatermarkTimer = -1;
              this.pendingSeekMs = -1;
            }, PlayerStateMachine.EOF_REFILL_TIMEOUT_MS) as number;
            MediaStore.getInstance().requestRange(this.streamFileId, targetBytes);
            // onPrefixWatermark: 阈值到达通知一次即自动移除 (与 waitRefill 同机制, updateFile 驱动)
            MediaStore.getInstance().onPrefixWatermark(this.streamFileId, targetBytes, (): void => {
              const p: number = this.pendingSeekMs;
              this.pendingSeekMs = -1;
              if (this.seekWatermarkTimer >= 0) {
                clearTimeout(this.seekWatermarkTimer);   // R6-9: 水位到达即撤超时
                this.seekWatermarkTimer = -1;
              }
              if (p >= 0 && this.state !== PlayerState.Idle) {
                const av = this.player;
                if (av !== undefined && av !== null) {
                  try {
                    av.seek(p);
                  } catch (e) {
                    // 忽略越界 seek
                  }
                }
              }
            });
            return;
          }
        }
      }
      try {
        // SDK AVPlayer.seek 返回 void (同步异常), 越界/非法值可能抛错 — 捕获防崩溃
        this.player.seek(ms);
      } catch (e) {
        // 忽略越界 seek
      }
    }
  }

  /** 设置播放音量 (0-1; AVPlayer.setVolume, 查看器音量/静音)。记忆并持久化:
   *  下次手动播放起播即用该音量 (B4); 0 (静音/滑杆归零) 仅实时生效不污染记忆音量 —
   *  静音状态由调用方独立管理, 静音关闭查看器后下次播放仍恢复上次音量;
   *  持久化 300ms 防抖合并写盘 (滑杆拖动不放大 IO) */
  setVolume(v: number): void {
    if (v > 0) {
      this.volume = v;
      if (this.volumePersistTimer >= 0) {
        clearTimeout(this.volumePersistTimer);
      }
      this.volumePersistTimer = setTimeout(() => {
        this.volumePersistTimer = -1;
        AppConfig.getInstance().setPreference(PlayerStateMachine.PREFS_KEY_VOLUME, String(this.volume));
      }, 300);
    }
    if (this.player) {
      try {
        this.player.setVolume(v);
      } catch (e) {
        L.error('setVolume failed %{public}s', JSON.stringify(e));
      }
    }
  }

  /** 当前记忆音量 (0-1; 查看器打开时可用作滑杆初值) */
  getVolume(): number {
    return this.volume;
  }

  /** v5 契约 4.1: 当前播放实例取消静音 (GIF 进视野自动静音 → 用户点画面 = 有声继续小框)。
   *  只实时生效, 不动记忆音量不持久化 — 与 setVolume 区分 (setVolume(1) 会污染用户记忆音量) */
  unmuteCurrent(): void {
    if (this.player) {
      try {
        this.player.setVolume(1);
      } catch (e) {
        // ignore: 静音取消失败保持现状 (不打扰用户操作)
      }
    }
  }

  /** 相对 seek (J/L 快捷键: ±10s): 基于当前播放位置偏移, clamp 到 [0, 总时长] */
  seekRelative(deltaMs: number): void {
    if (!this.player) return;
    let cur = 0;
    try {
      cur = this.player.currentTime;
    } catch (e) {
      return;
    }
    const dur = this.player.duration;   // this.player 已由上方 !this.player 早退保证非空
    const target = Math.max(0, Math.min(dur > 0 ? dur : cur, cur + deltaMs));
    this.seek(target);
  }

  /** 数值倍率 → SDK PlaybackSpeed 枚举 (API 26 支持 0.5/0.75/1/1.25/1.75/2/3 七档, 就近取档) */
  private toPlaybackSpeed(speed: number): media.PlaybackSpeed {
    if (speed <= 0.5) return media.PlaybackSpeed.SPEED_FORWARD_0_50_X;
    if (speed <= 0.75) return media.PlaybackSpeed.SPEED_FORWARD_0_75_X;
    if (speed < 1.1) return media.PlaybackSpeed.SPEED_FORWARD_1_00_X;
    if (speed < 1.5) return media.PlaybackSpeed.SPEED_FORWARD_1_25_X;
    if (speed < 2) return media.PlaybackSpeed.SPEED_FORWARD_1_75_X;
    if (speed < 2.5) return media.PlaybackSpeed.SPEED_FORWARD_2_00_X;
    return media.PlaybackSpeed.SPEED_FORWARD_3_00_X;
  }

  /** 设置倍速。扩展至 0.5/0.75/1/1.25/1.75/2/3 七档 (API 12+ 解锁 0.5x, API 13+ 解锁 3x)。
   *  播放中立即生效; 暂停时记录, resume 时已应用。倍速持久化 (B4): 重启后保留。 */
  setSpeed(speed: number): void {
    this.speed = speed;
    AppConfig.getInstance().setPreference(PlayerStateMachine.PREFS_KEY_SPEED, String(speed));
    if (this.player) {
      try {
        this.player.setSpeed(this.toPlaybackSpeed(speed));
      } catch (e) {
        // 状态不允许 (非 playing/paused) 时降级忽略
      }
    }
  }

  /** 查询倍速 */
  getSpeed(): number {
    return this.speed;
  }

  /** R6-7: 最近一次 prepared 读到的视频真实宽高 (0=未知; UI 用以修正气泡 aspect 塌陷) */
  getVideoSize(): number[] {
    return this.sizeTracker.get();
  }

  async stop(): Promise<void> {
    // 递增代数: 作废所有在途播放链 (其异步链自检过期后释放自建 AVPlayer)
    this.playGen++;
    // R53 F016 P1-1: 停止即作废在途流式意图 (晚到前缀链/兜底链不得在停止后复活播放)
    this.intentGen++;
    const gen = this.playGen;
    // 停止即清焦点抢占标记 (FIX-36-4): 用户主动停的内容不再自动续播
    this.focusLost = false;
    // R40 FIX-11-2: 停止即清当前链 staging 文件 (与本方法同步段内执行 —
    // 调用方不 await stop 即 play 时, 新链的登记发生在 stop 首个 await 之后, 不会误删新链文件)
    SourceStrategy.cleanupStagedPath(this.stagedPath);
    this.stagedPath = '';
    // 先清 currentPath 再等释放: 调用方 (MediaViewer nav/replay) 不 await 本方法就
    // 发起新 play, 若释放完成后才清会把新链刚登记的路径覆盖掉 (路径守卫全部失效)
    this.currentPath = '';
    // 停止即清播放上下文 (TGPlayerBar 收到 (0,0) 隐藏播放条; 与新链起点 setCurrentContext 配套)
    this.setCurrentContext(0, 0);
    await this.releaseInternal();
    // 仅当本 stop 仍是当前代才发 Idle: 调用方不 await stop 即 play 时, 新链已发
    // Loading/Playing, 本链 await 恢复后迟到的 Idle 不得覆盖新链状态 (与 play 链
    // 的 gen 自检同款守卫)
    if (gen === this.playGen) {
      this.emitState(PlayerState.Idle, '');
    }
  }

  /** 撤销起播看门狗 (幂等: playing 事件/释放/新链起播前调用, 防残留定时器误报) */
  private clearStartWatchdog(): void {
    if (this.startWatchdog >= 0) {
      clearTimeout(this.startWatchdog);
      this.startWatchdog = -1;
    }
  }

  /** 幂等停/释放 AVPlayer: state='released' 的实例跳过, 防止同一实例被 releaseInternal
   *  与过期链 discardChain 二次 stop/release (重复 release 触发 SDK 异常/警告) */
  private async stopReleaseAv(av: media.AVPlayer): Promise<void> {
    if (av.state === 'released') {
      return;
    }
    // R52 P3-4: 释放前统一取消 4 个事件监听 — 官方语义: off(type) 不传回调即取消该类型
    // 全部回调 (stateChange/error/timeUpdate/audioInterrupt 均 9+); 防异常路径下闭包
    // (捕获 ctx/this) 滞留, 与 bindEvents 内代数守卫 (this.player !== av) 双保险;
    // 已 release 实例由上方 state 判定跳过, 无需 off (事件随实例失效)
    try {
      av.off('audioInterrupt');
      av.off('stateChange');
      av.off('timeUpdate');
      av.off('error');
    } catch (e) {
      // ignore
    }
    try {
      await av.stop();
    } catch (e) {
      // ignore
    }
    try {
      await av.release();
    } catch (e) {
      // ignore
    }
  }

  /** 释放播放器与 fd (不重置状态; 供 stop 使用, 初始化失败清理走 discardChain)。
   *  fd 归属: 入口同步捕获当前 fd 并先解除注册 (置 -1) 再跨 await — 新播放链只有等各自
   *  releaseInternal 完成后才登记新 fd (见 play), 故此处关闭的旧 fd 不可能是新链的
   *  (防 ABA 误关); 过期链 discardChain 按代数 (this.fdGen!==gen) 跳过 fd 关闭 */
  private async releaseInternal(): Promise<void> {
    this.clearStartWatchdog();   // 播放器释放即撤销看门狗 (防释放后旧定时器误报)
    const fd = this.fd;
    this.fd = -1;
    this.fdGen = -1;
    this.streamTotalSize = 0;   // 流式总大小随 fd 一并失效 (P1 遗留-13)
    this.streamFileId = 0;      // V4: seek 水位链归属随释放失效
    this.pendingSeekMs = -1;    // V4: 待补发 seek 随链失效 (防旧链水位回调误 seek 新链)
    const p = this.player;
    this.player = undefined;
    if (p) {
      await this.stopReleaseAv(p);
    }
    if (fd >= 0) {
      try {
        fs.closeSync(fd);
      } catch (e) {
        // ignore
      }
    }
    // 播放器释放即撤销锁屏播控 (切消息/停止/失败共用)
    AudioSession.getInstance().deactivate().catch(() => {});
  }

  /** 过期播放链清理: 释放本链创建的 AVPlayer/fd; 共享引用仍指向本链资源时一并解除。
   *  fd 归属本链 (this.fdGen === gen) 时由本链关闭: 先登记归属再解除注册, 否则
   *  置 -1 后按 this.fdGen===gen 判定恒不成立 → closeSync 永不执行 (fd 泄漏)。
   *  已被后继链 releaseInternal 关闭时跳过, 防止 fd 号复用后误关新链文件 (ABA)。
   *  registeredForShared: 本链 av 是否曾登记为共享 this.player (登记前失败的链无人代管,
   *  必须由本链释放)。登记后仍为本链共享引用 (this.player===av, 本链仍为当前链、无人
   *  代管) 时同样由本链释放 — 判定必须先于置 undefined 求值, 否则当前链自身失败
   *  (初始化/起播异常、看门狗超时) 会跳过 stopReleaseAv 造成 AVPlayer 泄漏 (R52 P1);
   *  已被后继链 releaseInternal/discardChain 接管解除共享引用的链, 由后继链负责
   *  stopReleaseAv — 本链跳过, 防两链并发对同一 AVPlayer 双 stop/release */
  private async discardChain(av: media.AVPlayer | undefined, fd: number, gen: number, registeredForShared: boolean): Promise<void> {
    this.clearStartWatchdog();   // 本链被放弃: 撤销看门狗 (防旧定时器误报)
    // 先判定 av 归属再解除共享引用: 本链仍持有共享引用时必须由本链释放
    const isShared = this.player === av;
    if (isShared) {
      this.player = undefined;
    }
    // 先判定归属再解除注册: 归属本链的 fd 必须由本链关闭
    const isOwner = this.fd === fd && this.fdGen === gen;
    if (isOwner) {
      this.fd = -1;
      this.fdGen = -1;
      this.streamTotalSize = 0;   // 归属方关闭 fd 时同步清零流式总大小 (P1 遗留-13)
    }
    // 先停/释放播放器再关 fd, 与 releaseInternal 一致: 播放器释放前仍持有 fd 引用
    // 且可能正在读写文件, 先关 fd 会导致释放期异常; stopReleaseAv 内按 state 幂等,
    // 若本链 AVPlayer 已被 releaseInternal 释放则跳过 (防二次 stop/release)
    if (av && (!registeredForShared || isShared)) {
      await this.stopReleaseAv(av);
    }
    if (fd >= 0 && isOwner) {
      try {
        fs.closeSync(fd);
      } catch (e) {
        // ignore
      }
    }
  }
}

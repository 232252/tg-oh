/**
 * RawPlayer — 鸿蒙 AVPlayer 唯一持有者 AvPlayerSink 吸收 (R64 自 core/platform/AvPlayerSink.ets 重建)
 *
 * 迁移来源: commons/core/src/main/ets/platform/AvPlayerSink.ets (全文件逐字迁移,
 * 仅 Logger import 改为 '@tgoh/core')。
 * 职责:
 * - 播放链唯一真源 = MediaPlayer 单例 (自带 makeDataSrcCb); 本类只承载两件事:
 *   ① createRawPlayer — AVPlayer 创建唯一出口 (UI 层禁止直接 media.createAVPlayer()),
 *      R64-V3 起实现委托 @tgoh/core RawPlayerFactory (创建出口留守 core, 通知音/故事/
 *      预处理等非播放器用户复用, 调用方无感);
 *   ② 已完整下载文件的 fdSrc 降级播放 (bindFdPath, REFERENCE §4.2 ②)。
 * - 任何属性 (fdSrc/surfaceId) 只在 idle 设 (REFERENCE §4.2 ④)。
 * - 外部消费面 (createRawPlayer/RawAVPlayer/SinkState) 被 core 内 MediaPreprocess/
 *   StoryPlayerSink/AudioSession/Notifier 使用 — R64 Index.ets 全量导出, 下一轮
 *   处理这些调用点时仅改 import 来源。
 */
import { media } from '@kit.MediaKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { Logger } from '@tgoh/core';
import { createRawPlayer } from '@tgoh/core'; // R64-V3: AVPlayer 创建出口留守 core (RawPlayerFactory), 本类委托复用

const L: Logger = Logger.module('AvPlayerSink');

/** 播放器状态 (REFERENCE §4.2 ④ 状态机: idle -> initialized -> prepared -> playing) */
export type SinkState = 'idle' | 'initialized' | 'prepared' | 'playing' | 'paused' | 'completed' | 'released';

/** 裸 AVPlayer 实例类型 (供需要 fdSrc / 自定义状态机的高级场景做类型标注; 实例由调用方自管, AvPlayerSink 不接管) */
export type RawAVPlayer = media.AVPlayer;

/**
 * 鸿蒙 AVPlayer 的唯一持有者。一个 sink 一个 player。
 * 只接受: attach(surfaceId)、bindFdPath(path)、play/pause/seek、release。
 */
export class AvPlayerSink {
  /** AVPlayer 实例 (bindFdPath 时创建; release 后置空) */
  private player: media.AVPlayer | undefined = undefined;
  /** 已 attach 的视频 surfaceId (空串=音频, 无 surface) */
  private surfaceId: string = '';
  /** 当前状态 */
  private state: SinkState = 'idle';
  /** 是否已释放 (释放后拒绝后续操作, 防残留回调) */
  private released: boolean = false;
  /** 事件已注册标记 (release 时 off) */
  private eventsBound: boolean = false;
  /** fdSrc 模式持有的只读 fd (bindFdPath 打开, release 时关闭) */
  private fd: number = -1;

  /** 时长 ms (prepared 后有效; 0=未知) */
  private duration: number = 0;
  /** 最近一次 timeUpdate 位置 ms */
  private position: number = 0;

  // 用户回调
  private onStateChangedCb: ((state: SinkState) => void) | undefined = undefined;
  private onCompleteCb: (() => void) | undefined = undefined;
  private onErrorCb: ((code: number, msg: string) => void) | undefined = undefined;

  constructor() {}

  /**
   * 创建裸 AVPlayer 实例 (供需要 fdSrc / 实例池预加载等自定义状态机的高级场景, 如故事轮播)。
   * 返回的实例由调用方自行管理事件 / prepare / release; AvPlayerSink 不接管其生命周期。
   * REFERENCE §4.2 ④ 单例: AVPlayer 创建唯一出口 — UI 层禁止直接 media.createAVPlayer()。
   * R64-V3: 实现委托 @tgoh/core RawPlayerFactory (创建出口留守 core, 通知音/故事/预处理
   * 等非播放器用户复用), 调用方无感。
   */
  static async createRawPlayer(): Promise<media.AVPlayer> {
    return await createRawPlayer();
  }

  /**
   * 绑定 XComponent surface (视频用; 音频不调)。
   * 仅暂存 surfaceId, 实际赋值在 bindFdPath 的 initialized 态 (AVPlayer 状态机要求)。
   */
  attach(surfaceId: string): void {
    this.surfaceId = surfaceId;
  }

  /**
   * 降级播放: 绑定**已完整下载**的文件 (REFERENCE §4.2 ②: probe 失败降级「下完再播」,
   * 完整下载完成后可改用 fdSrc/fd://, 且仍能 seek)。
   * 状态机: idle ->(设 fdSrc)-> initialized -> prepared。
   * 只读 fd 由本 sink 持有, release 时关闭; 与 TdLib 写文件 fd 隔离。
   *
   * @param path 已 complete 的本地文件路径
   */
  async bindFdPath(path: string): Promise<void> {
    if (this.released) {
      throw new Error('AvPlayerSink already released');
    }
    if (path.length === 0) {
      throw new Error('bindFdPath: empty path');
    }
    // 开只读 fd (REFERENCE §4.2 ③: 禁止共享 fd; 播放 fd 与写 fd 隔离)
    const file = fs.openSync(path, fs.OpenMode.READ_ONLY);
    this.fd = file.fd;

    this.player = await media.createAVPlayer();
    if (this.released) {
      await this.releasePlayer();
      this.closeFd();
      return;
    }
    this.bindEvents();

    // REFERENCE §4.2 ④: 只在 idle 设源。fdSrc 用 AVFileDescriptor (SDK 类型), 与写 fd 隔离
    this.player.fdSrc = { fd: this.fd, offset: 0, length: -1 };
    if (this.surfaceId.length > 0) {
      this.player.surfaceId = this.surfaceId;
    }
    await this.player.prepare();
  }

  /** 播放 (仅 prepared/paused/completed 态可 play) */
  play(): void {
    const p: media.AVPlayer | undefined = this.player;
    if (p === undefined || this.released) {
      return;
    }
    p.play().catch((e: Object): void => {
      L.warn('play failed: %{public}s', String(e));
    });
  }

  /** 暂停 */
  pause(): void {
    const p: media.AVPlayer | undefined = this.player;
    if (p === undefined || this.released) {
      return;
    }
    p.pause().catch((e: Object): void => {
      L.warn('pause failed: %{public}s', String(e));
    });
  }

  /** 跳转 (ms)。fdSrc 完整文件可 seek (REFERENCE §4.2 ②: 完整下载后可 seek) */
  seek(ms: number): void {
    const p: media.AVPlayer | undefined = this.player;
    if (p === undefined || this.released) {
      return;
    }
    try {
      p.seek(ms);
    } catch (e) {
      L.warn('seek failed: %{public}s', String(e));
    }
  }

  /**
   * 释放: 断 fd/player/surface, 无残留回调 (REFERENCE §4.2 ④)。
   * - 清用户回调 (不再触发)
   * - off 全部事件 + release AVPlayer
   */
  release(): void {
    if (this.released) {
      return;
    }
    this.released = true;
    // 无残留回调: 清用户回调
    this.onStateChangedCb = undefined;
    this.onCompleteCb = undefined;
    this.onErrorCb = undefined;
    this.setState('released');
    // 断 player (off 事件 + release)
    this.releasePlayer();
    // fdSrc 模式的只读 fd 一并关闭 (REFERENCE §4.2 ④: release 后 fd/player/surface 都断)
    this.closeFd();
  }

  /** 状态: 'idle'|'initialized'|'prepared'|'playing'|'paused'|'completed'|'released' */
  getState(): SinkState {
    return this.state;
  }

  /** 时长 ms (prepared 后有效; 0=未知) */
  getDuration(): number {
    return this.duration;
  }

  /** 当前位置 ms (优先 AVPlayer.currentTime, 回退 timeUpdate 缓存) */
  getPosition(): number {
    const p: media.AVPlayer | undefined = this.player;
    if (p !== undefined && !this.released) {
      const t: number = p.currentTime;
      if (t >= 0) {
        return t;
      }
    }
    return this.position;
  }

  /** 设置状态变化回调 */
  setOnStateChanged(cb: (state: SinkState) => void): void {
    this.onStateChangedCb = cb;
  }

  /** 设置播放完成回调 */
  setOnComplete(cb: () => void): void {
    this.onCompleteCb = cb;
  }

  /** 设置错误回调 */
  setOnError(cb: (code: number, msg: string) => void): void {
    this.onErrorCb = cb;
  }

  // ── 内部 ──

  /** 注册 AVPlayer 事件 (stateChange/error/complete/timeUpdate) */
  private bindEvents(): void {
    const p: media.AVPlayer | undefined = this.player;
    if (p === undefined || this.eventsBound) {
      return;
    }
    this.eventsBound = true;
    // 状态机事件: idle → initialized → prepared → playing → paused/completed → stopped → released
    p.on('stateChange', (s: string): void => {
      if (this.released) {
        return;
      }
      if (s === 'playing') {
        this.setState('playing');
      } else if (s === 'paused') {
        this.setState('paused');
      } else if (s === 'completed') {
        this.setState('completed');
        // SDK 无独立 'complete' 事件: 完成经 stateChange 'completed' 上报 onCompleteCb
        const cb: (() => void) | undefined = this.onCompleteCb;
        if (cb !== undefined) {
          try {
            cb();
          } catch (err) {
            L.warn('onComplete 异常: %{public}s', String(err));
          }
        }
      } else if (s === 'prepared') {
        // duration 在 prepared 后可用
        const d: number = p.duration;
        this.duration = d > 0 ? d : 0;
        this.setState('prepared');
      } else if (s === 'initialized') {
        this.setState('initialized');
      } else if (s === 'idle') {
        this.setState('idle');
      } else if (s === 'error') {
        // error 为任意阶段终态 (与 on('error') 双信号); 转发错误, 不改 tracked state
        this.emitError(1, 'avplayer state error');
      }
      // 'stopped' 不在 REFERENCE §4.2 ④ 状态列表, 忽略
    });
    p.on('error', (): void => {
      if (this.released) {
        return;
      }
      // 官方语义: error 事件在任意状态机阶段失败时触发 (无参数), 与 stateChange 'error' 双信号
      this.emitError(2, 'avplayer error');
    });
    p.on('timeUpdate', (time: number): void => {
      if (this.released) {
        return;
      }
      this.position = time;
    });
  }

  private setState(s: SinkState): void {
    if (this.state === s) {
      return;
    }
    this.state = s;
    const cb: ((state: SinkState) => void) | undefined = this.onStateChangedCb;
    if (cb !== undefined) {
      try {
        cb(s);
      } catch (e) {
        L.warn('onStateChanged 异常: %{public}s', String(e));
      }
    }
  }

  private emitError(code: number, msg: string): void {
    L.warn('error code=%{public}d msg=%{public}s', code, msg);
    const cb: ((code: number, msg: string) => void) | undefined = this.onErrorCb;
    if (cb !== undefined) {
      try {
        cb(code, msg);
      } catch (e) {
        L.warn('onError 异常: %{public}s', String(e));
      }
    }
  }

  /** 释放底层 AVPlayer (off 事件 + release), 幂等 */
  private async releasePlayer(): Promise<void> {
    const p: media.AVPlayer | undefined = this.player;
    this.player = undefined;
    if (p === undefined) {
      return;
    }
    if (this.eventsBound) {
      this.eventsBound = false;
      try { p.off('stateChange'); } catch (e) { /* ignore */ }
      try { p.off('error'); } catch (e) { /* ignore */ }
      try { p.off('timeUpdate'); } catch (e) { /* ignore */ }
    }
    if (p.state !== 'released') {
      try {
        await p.release();
      } catch (e) {
        L.warn('release 异常: %{public}s', String(e));
      }
    }
  }

  /** 关闭 fdSrc 模式持有的只读 fd */
  private closeFd(): void {
    if (this.fd >= 0) {
      try {
        fs.closeSync(this.fd);
      } catch (e) {
        L.warn('closeFd 异常: %{public}s', String(e));
      }
      this.fd = -1;
    }
  }
}

/**
 * StoryPlayerSink — 故事视频播放器句柄 (文档 §3.16/§15.1)
 *
 * 职责: 封装故事视频的多实例 AVPlayer 操作 (fdSrc 模式, 完整文件播放),
 * 使 ets/ui 不直接引用 RawAVPlayer / @kit.MediaKit。
 * 与 AvPlayerSink (点播 dataSrc 边下边看) 互补: 故事视频为已下载完整文件,
 * 用 fdSrc 播放; 实例池管理 (当前+下一项预加载) 由调用方 (StoryViewer) 接管。
 *
 * 文档 §15.1: ets/ui 不引用 AVPlayer; 本类在 platform 层封装 AVPlayer,
 * UI 层只持有 StoryPlayerHandle, 不接触 RawAVPlayer。
 *
 * 线程: AVPlayer 状态机回调在主线程; release 幂等。
 */
import { fileIo as fs } from '@kit.CoreFileKit';
import { media } from '@kit.MediaKit';
import { createRawPlayer } from './RawPlayerFactory'; // R64-V3: AVPlayer 创建唯一出口留守 core (通知音/故事/预处理等非播放器用户)
import { Logger } from '../system/Logger';

const L: Logger = Logger.module('StoryPlayerSink');

/** 故事播放器回调 (UI 层通过此接口接收事件, 不接触 AVPlayer) */
export interface StoryPlayerCallbacks {
  onReady: () => void;
  onPlaying: () => void;
  onPaused: () => void;
  onTime: (ms: number) => void;
  onCompleted: () => void;
  onError: () => void;
}

/**
 * 故事视频播放器句柄。一个 handle 一个 AVPlayer + 一个 fd。
 * UI 层通过 create() 获取, 通过 play/pause/seekToStart/bindSurface 控制,
 * 通过 release() 释放。不暴露 RawAVPlayer 实例。
 */
export class StoryPlayerHandle {
  /** AVPlayer 实例 (create 成功后持有; release 置空) */
  private av: media.AVPlayer | undefined = undefined;
  private fd: number = -1;
  private _prepared: boolean = false;
  private _playing: boolean = false;
  private _durationMs: number = 0;
  private _aspect: number = 16 / 9;
  private _destroyed: boolean = false;

  /** 是否已准备 (prepared 状态) */
  get prepared(): boolean { return this._prepared; }
  /** 是否正在播放 */
  get playing(): boolean { return this._playing; }
  /** 时长 (ms, durationUpdate 后可读) */
  get durationMs(): number { return this._durationMs; }
  /** 视频宽高比 (prepared 后校正, 默认 16:9) */
  get aspect(): number { return this._aspect; }
  /** 是否已释放 */
  get destroyed(): boolean { return this._destroyed; }

  private constructor() {}

  /**
   * 创建并准备播放器 (工厂方法)。
   * 打开文件 fd → 设置 fdSrc → prepare; 成功后可通过 bindSurface 绑定渲染 surface。
   * 失败时自动 release 并回调 onError, 返回的 handle destroyed=true。
   */
  static async create(path: string, cbs: StoryPlayerCallbacks): Promise<StoryPlayerHandle> {
    const p = new StoryPlayerHandle();
    try {
      const av = await createRawPlayer();
      p.av = av;
      av.on('stateChange', (state: string) => {
        if (p._destroyed) return;
        if (state === 'prepared') {
          p._prepared = true;
          // AVPlayer.width/height 在 prepared 后可读 (校正 XComponent 纵横比)
          try {
            const w = av.width;
            const h = av.height;
            if (w > 0 && h > 0) {
              p._aspect = w / h;
            }
          } catch (e) {
            /* 属性不可读时保持默认比 */
          }
          cbs.onReady();
        } else if (state === 'playing') {
          p._playing = true;
          cbs.onPlaying();
        } else if (state === 'paused') {
          p._playing = false;
          cbs.onPaused();
        } else if (state === 'completed') {
          p._playing = false;
          cbs.onCompleted();
        }
      });
      av.on('timeUpdate', (time: number) => {
        if (!p._destroyed) cbs.onTime(time);
      });
      av.on('durationUpdate', (dur: number) => {
        if (!p._destroyed) p._durationMs = dur;
      });
      av.on('error', () => {
        if (!p._destroyed) cbs.onError();
      });
      p.fd = (await fs.open(path, fs.OpenMode.READ_ONLY)).fd;
      // fd 生命周期: fdSrc 不接管 fd 所有权, AVPlayer 播放全程持续读该 fd
      // AVPlayer 状态机顺序: idle 态先挂 fdSrc 进入 initialized, 再 prepare
      av.fdSrc = { fd: p.fd, offset: 0, length: -1 };
      await av.prepare();
      L.info('create ok path=%{public}s', path);
      return p;
    } catch (e) {
      L.warn('create failed path=%{public}s: %{public}s', path, String(e));
      p.release();
      cbs.onError();
      return p;
    }
  }

  /** 绑定渲染 surface (prepared 后调用; 同一 surface 幂等) */
  bindSurface(surfaceId: string): void {
    if (this.av === undefined || !this._prepared || this.av.surfaceId === surfaceId) return;
    try {
      this.av.surfaceId = surfaceId;
    } catch (e) {
      /* 状态不允许时静默, 播放尝试会再触发 */
    }
  }

  /** 播放 */
  async play(): Promise<void> {
    if (this.av === undefined || !this._prepared || this._playing) return;
    try {
      await this.av.play();
    } catch (e) {
      /* 起播失败由 error 事件兜底 */
    }
  }

  /** 暂停 */
  pause(): void {
    if (this.av === undefined || !this._prepared || !this._playing) return;
    try {
      this.av.pause();
    } catch (e) {
      /* ignore */
    }
  }

  /** 播完复位 (动图循环: completed → seek(0)+play) */
  seekToStart(): void {
    if (this.av === undefined || !this._prepared) return;
    try {
      this.av.seek(0);
    } catch (e) {
      /* ignore */
    }
  }

  /** 释放 (卸载事件 + release AVPlayer + 关闭 fd; 幂等) */
  release(): void {
    if (this._destroyed) return;
    this._destroyed = true;
    const av = this.av;
    this.av = undefined;
    if (av !== undefined) {
      try { av.off('stateChange'); } catch (e) { /* ignore */ }
      try { av.off('timeUpdate'); } catch (e) { /* ignore */ }
      try { av.off('durationUpdate'); } catch (e) { /* ignore */ }
      try { av.off('error'); } catch (e) { /* ignore */ }
      try { av.release(); } catch (e) { /* ignore */ }
    }
    if (this.fd >= 0) {
      try { fs.closeSync(this.fd); } catch (e) { /* ignore */ }
      this.fd = -1;
    }
  }
}

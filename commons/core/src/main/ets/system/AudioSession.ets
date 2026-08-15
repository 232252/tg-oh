import { avSession as AVSessionManager } from '@kit.AVSessionKit';
import { media } from '@kit.MediaKit';
import { audio } from '@kit.AudioKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { Logger } from './Logger';
import { rs } from '../service/ResText';
import { AppContext } from '../service/AppContext';
import { createRawPlayer } from '../platform/RawPlayerFactory'; // R64-V3: AVPlayer 创建唯一出口留守 core (通知音/故事/预处理等非播放器用户)

const L: Logger = Logger.module('AudioSession');

/**
 * 音频会话适配层 (system/ 职责: 鸿蒙 API 只允许出现在本层)
 * A. 锁屏/系统媒体控制面板播控 (harmonyos-docs: media/avsession/using-avsession-developer.md)
 *    - 语音/音频/视频播放时注册 AVSession ('audio'), 系统媒体中心可 播放/暂停/拖动进度
 *    - 元数据: 标题=文件名, 副标题=TGOH; 音乐消息可经 activate 尾参透传
 *      mediaArtist/mediaThumbPath (M12 消费层: 锁屏/媒体中心显示歌手与封面)
 *    - 无播放时销毁会话 (deactivate + destroy), 不残留锁屏卡片
 *    - 创建失败静默降级 (不影响正常播放)
 * B. 来电铃声播放 (R53 Y05: 前台来电响铃, tdesktop 语义 — 接听/挂断/通话结束停止)
 *    - startRingtone/stopRingtone: rawfile 铃声 → AVPlayer fdSrc 循环播放
 *      (STREAM_USAGE_RINGTONE 铃声流, 音量/焦点随系统铃声语义)
 *    - 铃声文件与 Notifier 通知铃声通道同源 (CallController 经 getGlobalSound 取), 无独立设置
 */
export class AudioSession {
  private static instance: AudioSession;
  private session: AVSessionManager.AVSession | undefined = undefined;
  private active: boolean = false;
  /** 距上次 setAVPlaybackState 的毫秒数 (位置更新节流: 锁屏进度 5s 一跳足够) */
  private lastSyncAt: number = 0;
  /** 控制方命令回调 (MediaPlayer 注册: 'play' | 'pause' | 'stop' | 'seek' + positionMs) */
  onCommand: (cmd: string, positionMs: number) => void = () => {};
  /** 来电铃声播放器 (AVPlayer 单实例; 与 Notifier 试听播放器相互独立, 互不干扰) */
  private ringPlayer: media.AVPlayer | undefined = undefined;
  /** 来电铃声 fd (stopRingtone 统一关闭; -1=无) */
  private ringFd: number = -1;

  static getInstance(): AudioSession {
    if (!AudioSession.instance) {
      AudioSession.instance = new AudioSession();
    }
    return AudioSession.instance;
  }

  /** 激活会话并同步元数据/播放状态 (幂等; 会话已存在仅更新)。
   *  artist/mediaImage 为锁屏/媒体中心元数据透传 (M12: 调用方可传 mediaArtist/封面路径;
   *  缺省沿用原行为: 副标题=TGOH, 无封面; 兼容现有 4 参调用方) */
  async activate(title: string, durationMs: number, positionMs: number, playing: boolean,
    artist: string = 'TGOH', mediaImage: string = ''): Promise<void> {
    try {
      if (!this.session) {
        // R33 FIX-W1: getContext() → AppContext (EntryAbility 注入; 异常由 catch 降级无锁屏播控)
        const ctx = AppContext.get();
        // 官方语义: createAVSession(context, tag, type) 创建媒体会话 — tag 为开发者
        // 自定义会话标签 ('TGOH'), type 为会话类型 ('audio'=音频播放, 官方另有
        // video/voiceCall 等); 创建失败抛错 → catch 静默降级 (无锁屏播控不影响播放)
        this.session = await AVSessionManager.createAVSession(ctx, 'TGOH', 'audio');
        // 官方语义: on('play'|'pause'|'stop'|'seek') 注册控制方命令事件 (系统媒体
        // 中心/耳机按键等), seek 回调参数=目标位置 ms; 回调仅转发命令给 MediaPlayer
        // (轻量操作), 不做耗时/UI 更新 (事件派发线程由系统控制, 官方不保证主线程)
        this.session.on('play', () => { this.onCommand('play', 0); });
        this.session.on('pause', () => { this.onCommand('pause', 0); });
        this.session.on('stop', () => { this.onCommand('stop', 0); });
        this.session.on('seek', (time: number) => { this.onCommand('seek', time); });
        L.info('AVSession 创建成功');
      }
      // 官方语义: activate() 激活会话 — 激活后才可接收控制命令并在系统媒体中心/
      // 锁屏展示; 后台播放需配 AVSession 才被系统认定为合法后台播放
      // (docs/pitfalls/kit-audio.md §1, 配合 BackgroundTasks audioPlayback)
      await this.session.activate();
      // 官方语义: setAVMetadata 设置媒体元数据 — assetId 必填资源标识, title 标题,
      // artist 艺术家, duration 媒体总时长(ms, 锁屏进度条/媒体中心据此显示总时长),
      // mediaImage 封面图 URI; 锁屏/媒体中心据此渲染 (M12 透传)
      const metadata: AVSessionManager.AVMetadata = {
        assetId: 'tg_audio',
        title: title.length > 0 ? title : rs('voice_message', '语音消息'),
        artist: artist.length > 0 ? artist : 'TGOH',
      };
      if (durationMs > 0) {
        // duration 仅传入已知时长; 直播/流式等未知时长省略该字段 (0 与缺失均视为
        // 未知, 避免系统按无效时长渲染进度条/总时长)
        metadata.duration = durationMs;
      }
      if (mediaImage.length > 0) {
        // mediaImage 为空串时省略字段 — 官方建议: 无效值时省略而非透传 (空串可能
        // 被系统当无效 URI 处理); 仅在有封面时透传 (M12 消费层传入封面文件路径)
        metadata.mediaImage = mediaImage;
      }
      await this.session.setAVMetadata(metadata);
      await this.syncState(positionMs, playing);
      this.active = true;
      this.lastSyncAt = Date.now();
    } catch (e) {
      // 会话创建/更新失败不影响播放 (降级: 无锁屏播控)
    }
  }

  /** 播放位置/状态同步 (节流: 5 秒一跳, 控制中心拖动时由 seek 命令驱动) */
  async update(positionMs: number, playing: boolean): Promise<void> {
    if (!this.session || !this.active) return;
    const now = Date.now();
    if (now - this.lastSyncAt < 5000) return;
    this.lastSyncAt = now;
    await this.syncState(positionMs, playing);
  }

  private async syncState(positionMs: number, playing: boolean): Promise<void> {
    if (!this.session) return;
    try {
      // 官方语义: AVPlaybackState 播放状态 — state 为播放/暂停枚举 (控制中心图标
      // 据此切换), position{elapsedTime, updateTime} 为播放位置与取样时刻 (进度条
      // 渲染依据, updateTime 取当前时间戳), speed 倍速; 更新过频触发系统限流,
      // 由调用方 5s 节流 (update)
      const state: AVSessionManager.AVPlaybackState = {
        state: playing ? AVSessionManager.PlaybackState.PLAYBACK_STATE_PLAY
          : AVSessionManager.PlaybackState.PLAYBACK_STATE_PAUSE,
        isFavorite: false,
        position: {
          elapsedTime: positionMs,
          updateTime: Date.now()
        },
        speed: 1,
      };
      await this.session.setAVPlaybackState(state);
    } catch (e) {
      // 状态同步失败忽略 (下次播放重试)
    }
  }

  /** 停止并销毁会话 (播放结束/停止/错误时) */
  async deactivate(): Promise<void> {
    if (!this.session) return;
    const s = this.session;
    this.session = undefined;
    this.active = false;
    try {
      // 官方语义: deactivate() 取消激活 (会话对象仍存在), destroy() 销毁会话
      // (不可再复用, 下次播放需重新 createAVSession); 销毁失败忽略 — 进程级会话
      // 由系统回收 (docs/pitfalls/kit-audio.md §1)
      await s.deactivate();
      await s.destroy();
    } catch (e) {
      // 销毁失败忽略 (进程级会话由系统回收)
    }
  }

  /**
   * 来电铃声播放 (R53 Y05: 前台来电持续响铃; fileName 为 rawfile 相对路径,
   * 如 'ringtones/chime.wav' — 与 Notifier 通知铃声通道同源, 经 getGlobalSound 传入)。
   * 实现: rawfile 字节 → 沙箱缓存文件 → AVPlayer fdSrc (fd 生命周期自持, 不依赖
   * resourceManager.getRawFd 的 fd 归属约定, 同 Notifier.previewRingtone 模式);
   * STREAM_USAGE_RINGTONE 铃声流 + loop 循环播放, 直至 stopRingtone (接听/挂断/通话结束)。
   */
  async startRingtone(fileName: string): Promise<void> {
    await this.stopRingtone();
    if (fileName.length === 0) return;
    // R33 FIX-W1: getContext() → AppContext (EntryAbility 注入; 异常由 catch 释放并降级)
    const ctx = AppContext.get();
    const cachePath = ctx.cacheDir + '/ring_call.wav';
    let fd: number = -1;
    // 失败路径释放句柄: AVPlayer 创建成功后与 av 同引用 (av 声明于 try 内块作用域,
    // catch 不可见; 成功路径仍由 stopRingtone 统一回收)
    let failedAv: media.AVPlayer | undefined = undefined;
    try {
      // 官方语义 (resourceManager): getRawFileContent(rawfilePath) 读 rawfile 全部字节
      // (路径相对 rawfile 根); fileIo: writeSync(fd, arrayBuffer) 同步写 (铃声文件小,
      // 同步可接受), CREATE|TRUNC 覆盖旧缓存; fd 由 finally closeSync 保证回收
      const bytes: Uint8Array = await ctx.resourceManager.getRawFileContent(fileName);
      const f = fs.openSync(cachePath, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
      try {
        fs.writeSync(f.fd, bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength));
      } finally {
        fs.closeSync(f);
      }
      const av = await createRawPlayer();
      failedAv = av;
      this.ringPlayer = av;
      // 出错/释放态统一回收 (回调晚到也幂等, 见 stopRingtone; 循环播放无 'completed')
      av.on('stateChange', (state: string): void => {
        if (this.ringPlayer !== av) return;
        if (state === 'error' || state === 'released') {
          this.stopRingtone().catch(() => {});
        }
      });
      fd = fs.openSync(cachePath, fs.OpenMode.READ_ONLY).fd;
      this.ringFd = fd;
      // 官方语义 (@kit.MediaKit): audioRendererInfo 须在 initialized 态 (fdSrc 赋值后、
      // prepare 前) 设置才生效 (media.d.ts @since 12); usage 置 STREAM_USAGE_RINGTONE
      // (系统按铃声流管理音量/焦点, 对齐通知/通话语义而非媒体流), rendererFlags 保留 0
      av.audioRendererInfo = { usage: audio.StreamUsage.STREAM_USAGE_RINGTONE, rendererFlags: 0 };
      // AVPlayer 状态机顺序 (官方要求): idle 态先挂 fdSrc 进入 initialized, 再 prepare
      av.fdSrc = { fd: fd, offset: 0, length: -1 };
      await av.prepare();
      // loop=true: 铃声循环播放 (tdesktop 来电持续响铃语义, 直至接听/挂断 stopRingtone;
      // 内置 WAV 均带自然衰减包络, 循环衔接无爆音)
      av.loop = true;
      await av.play();
    } catch (e) {
      // 失败路径统一回收 (prepare/play 抛错时 stateChange 回调不会触发, 漏释放会泄漏
      // AVPlayer; 且 ringFd 残留会导致后续 stopRingtone 重复关闭同一 fd)
      if (failedAv !== undefined && failedAv.state !== 'released') {
        try {
          await failedAv.release();
        } catch (e2) {
          // ignore
        }
      }
      if (fd >= 0) {
        try {
          fs.closeSync(fd);
        } catch (e2) {
          // ignore
        }
        this.ringFd = -1;
      }
      this.ringPlayer = undefined;
      L.warn('来电铃声播放失败: %{public}s', JSON.stringify(e));
    }
  }

  /** 停止来电铃声并释放播放器 (幂等; 接听/挂断/通话结束/播放失败共用) */
  async stopRingtone(): Promise<void> {
    const av = this.ringPlayer;
    this.ringPlayer = undefined;
    if (av !== undefined && av.state !== 'released') {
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
    if (this.ringFd >= 0) {
      const fd = this.ringFd;
      this.ringFd = -1;
      try {
        fs.closeSync(fd);
      } catch (e) {
        // ignore
      }
    }
  }
}

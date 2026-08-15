import { media } from '@kit.MediaKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { PermissionManager } from './PermissionManager';
import { Logger } from './Logger';
import { AppContext } from '../service/AppContext';
import { NotificationCenter, TGEvent } from '../service/NotificationCenter';
import { CallController, CallPhase } from './CallController';
import { GroupCallController, GroupCallPhase } from './GroupCallController';

const L: Logger = Logger.module('VoiceRecorder');

/**
 * 语音消息录制 (system/ 适配层, AVRecorder M4A 版)
 * 链路: 麦克风权限 → AVRecorder 采集 AAC/M4A → TDLib inputMessageVoiceNote (语音气泡)
 *
 * 替换原 AudioCapturer+手动WAV 方案, 改用 AVRecorder 原生编码 AAC/M4A,
 * TDLib 明确支持 M4A 格式走 inputMessageVoiceNote (tl:5785), 语音气泡+波形显示。
 * 好处: 体积更小(AAC vs PCM-WAV ≈1/10)、原生编码可靠、自动封装M4A容器。
 */
/** 录音结果 */
export interface VoiceRecordResult {
  path: string;
  durationMs: number;
}

export class VoiceRecorder {
  private static instance: VoiceRecorder;
  private recorder: media.AVRecorder | null = null;
  private audioFile: fs.File | null = null;
  private filePath: string = '';
  private startTime: number = 0;
  private recording: boolean = false;
  /** prepare 完成, 可 start */
  private prepared: boolean = false;
  /** 代际令牌: start 与 cancel 交错时作废 in-flight start (每次启动/取消递增) */
  private generation: number = 0;

  static getInstance(): VoiceRecorder {
    if (!VoiceRecorder.instance) {
      VoiceRecorder.instance = new VoiceRecorder();
    }
    return VoiceRecorder.instance;
  }

  isRecording(): boolean {
    return this.recording;
  }

  /**
   * 通话进行中检测 (麦克风冲突防护):
   * 1:1 通话 (CallController) 或群组通话 (GroupCallController) 持有 ADM/AudioCapturer 时,
   * 启动新的 AVRecorder 采集会并发抢麦克风, 导致录音失败/通话中断/系统级麦克风冲突。
   * - CallPhase: Calling/Incoming/Connecting/Talking 均视为通话活跃 (信令期 + 媒体期)
   * - GroupCallPhase: Creating/Joining/Joined 视为通话活跃 (Scheduled 定时未加入除外)
   */
  private isCallActive(): boolean {
    const cp: CallPhase = CallController.getInstance().getInfo().phase;
    if (cp === CallPhase.Calling || cp === CallPhase.Incoming
      || cp === CallPhase.Connecting || cp === CallPhase.Talking) {
      return true;
    }
    const gp: GroupCallPhase = GroupCallController.getInstance().getInfo().phase;
    if (gp === GroupCallPhase.Creating || gp === GroupCallPhase.Joining
      || gp === GroupCallPhase.Joined) {
      return true;
    }
    return false;
  }

  /** 开始录音 (需麦克风权限, 拒绝返回 false) */
  async start(): Promise<boolean> {
    if (this.recording) return true;
    // 通话进行中禁止录音 (WebRTC 持有 ADM/AudioCapturer, 并发抢麦克风会导致录音失败/通话中断/系统崩溃)
    if (this.isCallActive()) {
      L.warn('录音被拒绝: 通话进行中 (麦克风冲突防护)');
      return false;
    }
    const gen: number = ++this.generation;  // 本次启动代际 (cancel 递增后即作废)
    const ok = await PermissionManager.getInstance().requestMicrophone();
    if (!ok) return false;
    // 等待权限期间被 cancel → 放弃启动 (代际令牌校验)
    if (gen !== this.generation) return false;
    // 本代局部资源引用 (try 外声明: catch 分支也需按代释放; try 内 const 仅块内可见)
    let rec: media.AVRecorder | undefined = undefined;
    let af: fs.File | undefined = undefined;
    let fp: string = '';
    try {
      // 1. 创建 AVRecorder
      const recorder = await media.createAVRecorder();
      rec = recorder;
      // 立即持有 recorder: 后续任何失败路径 (prepare/start 异常、代际作废) 都能正确 release
      this.recorder = recorder;
      // 创建期间被 cancel → 释放刚创建的实例, 不再继续 (代际令牌校验; 不触碰共享字段)
      if (gen !== this.generation) {
        await this.releaseLocal(rec, undefined, '');
        return false;
      }

      // 2. 注册状态回调 (调试用)
      recorder.on('stateChange', (state: media.AVRecorderState, reason: media.StateChangeReason) => {
        L.info('AVRecorder state: %{public}s reason: %{public}s', state, String(reason));
      });
      recorder.on('error', (err: Error) => {
        L.error('AVRecorder error: %{public}s', JSON.stringify(err));
        // R50 A5 (R48 B07-1 ②): 录音意外中断 (系统中止采集/进程冻结/权限吊销) → 复位内部
        // 状态 + 释放实例 + 删除损坏临时文件 + 通知 UI 复位丢弃 — 防 finishVoiceRecord 把
        // 不完整 M4A 当有效发送 (A08 §5-4)。仅当共享字段仍指向本代实例才复位 (并发新代
        // 已持有新实例时不得误伤, 同 start 既有代际范式)
        if (this.recorder === rec) {
          this.generation++;   // 作废理论上在途的 in-flight start (防御性, 同 cancel 语义)
          this.recording = false;
          this.prepared = false;
          this.releaseRecorder().then(() => {
            this.closeFileAndRemove();
            NotificationCenter.getInstance().post(TGEvent.RecordAborted);
          });
        }
      });

      // 3. 创建输出文件 (局部句柄/路径: 代际作废时只释放本代资源, 不误伤并发新代)
      // R33 FIX-W1: getContext() → AppContext (EntryAbility 注入; 异常由 catch 释放并返回 false)
      const ctx = AppContext.get();
      fp = ctx.filesDir + '/voice_' + Date.now() + '.m4a';
      this.filePath = fp;
      af = fs.openSync(fp, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
      this.audioFile = af;

      // 4. 配置 AAC/M4A profile
      const avProfile: media.AVRecorderProfile = {
        audioBitrate: 64000,                             // 语音消息 64kbps 足够
        audioChannels: 1,                                 // 单声道
        audioCodec: media.CodecMimeType.AUDIO_AAC,       // AAC 编码
        audioSampleRate: 16000,                           // 16kHz (语音优化采样率)
        fileFormat: media.ContainerFormatType.CFT_MPEG_4A, // M4A 容器
      };
      const avConfig: media.AVRecorderConfig = {
        audioSourceType: media.AudioSourceType.AUDIO_SOURCE_TYPE_MIC,
        profile: avProfile,
        url: 'fd://' + this.audioFile.fd,
      };

      // 5. prepare → start (每个 await 窗口后补代际校验: cancel 竞争时放弃启动)
      await recorder.prepare(avConfig);
      if (gen !== this.generation) {
        // cancel 已接管 → 仅释放本代局部资源 (共享字段可能已被并发新代持有, 不得误伤)
        await this.releaseLocal(rec, af, fp);
        return false;
      }
      this.prepared = true;
      await recorder.start();
      // start 等待期间被 cancel → 不得置 recording=true (防录制状态僵尸化)
      if (gen !== this.generation) {
        await this.releaseLocal(rec, af, fp);
        return false;
      }

      this.startTime = Date.now();
      this.recording = true;

      // 顺带清理历史录音临时文件 (>24h)
      this.cleanupOldFiles();
      return true;
    } catch (e) {
      L.error('AVRecorder 录音启动失败: %{public}s', JSON.stringify(e));
      // 异常路径: 仅当共享字段仍指向本代实例才复位状态/释放 (并发新代已持有新实例时不得误伤)
      if (this.recorder === rec) {
        this.recording = false;
        this.prepared = false;
      }
      await this.releaseLocal(rec, af, fp);
      return false;
    }
  }

  /**
   * 释放本代局部资源 (recorder/文件), 不触碰共享字段。
   * 并发双 start 时共享字段可能已被新代持有: 仅当共享字段仍指向本代实例才走共享释放,
   * 否则直接释放局部句柄并删除本代文件 — 防误关新代 recorder/误删新代录音文件。
   */
  private async releaseLocal(rec: media.AVRecorder | undefined, file: fs.File | undefined, path: string): Promise<void> {
    if (rec !== undefined) {
      if (this.recorder === rec) {
        await this.releaseRecorder();
      } else {
        try { await rec.release(); } catch (e) { /* ignore */ }
      }
    }
    if (file !== undefined) {
      if (this.audioFile === file) {
        this.closeFileAndRemove();
      } else {
        try { fs.closeSync(file); } catch (e) { /* ignore */ }
        try { fs.unlinkSync(path); } catch (e) { /* ignore */ }
      }
    }
  }

  /** 停止录音, 返回 { path, durationMs }。过短(<1s)返回空路径。 */
  async stop(): Promise<VoiceRecordResult> {
    if (!this.recording || !this.recorder) {
      const empty: VoiceRecordResult = { path: '', durationMs: 0 };
      return empty;
    }
    const durationMs = Date.now() - this.startTime;
    this.recording = false;
    this.prepared = false;

    try {
      if (this.recorder.state === 'started' || this.recorder.state === 'paused') {
        await this.recorder.stop();
      }
    } catch (e) {
      L.error('AVRecorder stop 失败: %{public}s', JSON.stringify(e));
    }

    // 释放 recorder 后再关文件
    await this.releaseRecorder();

    if (durationMs < 1000) {
      this.closeFileAndRemove();
      const empty: VoiceRecordResult = { path: '', durationMs: durationMs };
      return empty;
    }

    // 关闭文件句柄
    if (this.audioFile) {
      try { fs.closeSync(this.audioFile); } catch (e) { /* ignore */ }
      this.audioFile = null;
    }

    const path: string = this.filePath;
    this.filePath = '';
    const result: VoiceRecordResult = { path: path, durationMs: durationMs };
    return result;
  }

  /** 取消录音 (丢弃) */
  async cancel(): Promise<void> {
    this.generation++;  // 代际递增: 作废 in-flight start (防其恢复后置 recording=true)
    if (!this.recording && !this.recorder) {
      this.closeFileAndRemove();
      return;
    }
    this.recording = false;
    this.prepared = false;

    try {
      if (this.recorder && (this.recorder.state === 'started' || this.recorder.state === 'paused')) {
        await this.recorder.stop();
      }
    } catch (e) {
      // 忽略
    }

    await this.releaseRecorder();
    this.closeFileAndRemove();
  }

  /** 释放 AVRecorder 实例 */
  private async releaseRecorder(): Promise<void> {
    if (this.recorder) {
      try {
        if (this.recorder.state !== 'released') {
          await this.recorder.release();
        }
      } catch (e) {
        // 释放失败忽略
      }
      this.recorder = null;
    }
  }

  /** 关闭文件并删除 (失败/取消场景) */
  private closeFileAndRemove(): void {
    if (this.audioFile) {
      try { fs.closeSync(this.audioFile); } catch (e) { /* ignore */ }
      this.audioFile = null;
    }
    if (this.filePath.length > 0) {
      try { fs.unlinkSync(this.filePath); } catch (e) { /* 文件可能不存在 */ }
      this.filePath = '';
    }
  }

  /** 清理 24 小时前的录音临时文件 (发送后由调用方删除, 这里是兜底) */
  private cleanupOldFiles(): void {
    try {
      // R33 FIX-W1: getContext() → AppContext (EntryAbility 注入; 异常由 catch 忽略)
      const ctx = AppContext.get();
      const names = fs.listFileSync(ctx.filesDir);
      const now = Date.now();
      for (const n of names) {
        // 兼容旧 WAV 和新 M4A 格式
        if (!n.startsWith('voice_')) continue;
        if (!n.endsWith('.m4a') && !n.endsWith('.wav')) continue;
        const p = ctx.filesDir + '/' + n;
        try {
          const st = fs.statSync(p);
          if (now - st.mtime > 24 * 3600 * 1000) {
            fs.unlinkSync(p);
          }
        } catch (e) {
          // 单个失败跳过
        }
      }
    } catch (e) {
      // 目录不可读忽略
    }
  }
}

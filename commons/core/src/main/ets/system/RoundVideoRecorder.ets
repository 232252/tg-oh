import { BusinessError } from '@kit.BasicServicesKit';
import { camera } from '@kit.CameraKit';
import { media } from '@kit.MediaKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { Logger } from './Logger';
import { PermissionManager } from './PermissionManager';
import { AppContext } from '../service/AppContext';
import { NotificationCenter, TGEvent } from '../service/NotificationCenter';
import { rs } from '../service/ResText';

const L: Logger = Logger.module('RoundVideoRecorder');

/**
 * 视频消息录制 (system/ 适配层, CameraKit + AVRecorder 版, 05-2/09-1)
 * 链路: 相机+麦克风权限 → CameraKit 预览/录像输出 (XComponent surface) + AVRecorder H.264+AAC 1:1 MP4
 * → TDLib inputMessageVideoNote (圆形视频气泡)
 *
 * 用法要点 (harmonyos-docs media/camera/camera-recording.md):
 * - AVRecorder 只做编码不做采集, 必须配合相机 VideoOutput surface 输入;
 * - AVRecorder.getInputSurface() 须在 prepare() 之后调用;
 * - 预览流与录像输出流分辨率宽高比必须一致 (文档明确) → 均取同一 1:1 尺寸
 *   (TDLib inputVideoNote.length 要求正方形视频, td_api.tl:5782);
 * - 状态机严格 (idle→prepared→started→paused), 跨态调用报错;
 * - url 仅支持 fd://; 输出 fileFormat CFT_MPEG_4 + videoCodec VIDEO_AVC (H.264, TDLib 硬性要求)
 *   + audioCodec AUDIO_AAC (音视频同录, using-avrecorder-for-recording.md 范式);
 * - 先 videoOutput.start() 再 avRecorder.start() (camera-recording.md 明确顺序);
 * - 录像旋转角度经 VideoOutput.getVideoRotation() 取实际值 (1:1 正方形无方向感, 此处不处理);
 * - 前置摄像头镜像显示未处理 (P3); 波形/时长精度: AVRecorder 无回调, 时长自计时 (P3 可换
 *   AVMetadataExtractor 校准); minithumbnail P3 可略。
 * - 60s 时长上限 (R49 F16): Composer 计时器到点自动停止发送 (PC kMaxDuration 语义),
 *   stop() 对超长结果防御性丢弃 (VIDEO_MAX_DURATION_MS)。
 * 仅 arm64 设备可用性: CameraKit 预览/录像依赖相机硬件, 模拟器/无摄像头设备启动失败
 * 返回 false, 由调用方提示 (设备能力不足, 非代码缺陷)。
 */
/** 视频消息录制结果 */
export interface RoundVideoRecordResult {
  path: string;
  durationMs: number;
  /** 正方形视频边长 (像素, 对应 inputVideoNote.length) */
  lengthPx: number;
}

/** 视频消息时长上限 (ms; tdesktop round_video_recorder.cpp:35 kMaxDuration = 60 * crl::time(1000),
 *  官方客户端均 1 分钟上限, 超长视频笔记服务端拒绝发送 — R49 F16)。
 *  UI 侧 (Composer.startVideoTimer) 到点自动停止发送; 此处供 stop() 防御校验兜底。 */
export const VIDEO_MAX_DURATION_MS: number = 60000;

export class RoundVideoRecorder {
  private static instance: RoundVideoRecorder;
  private recorder: media.AVRecorder | null = null;
  private file: fs.File | null = null;
  private filePath: string = '';
  private cameraManager: camera.CameraManager | null = null;
  private cameraInput: camera.CameraInput | null = null;
  private previewOutput: camera.PreviewOutput | null = null;
  private videoOutput: camera.VideoOutput | null = null;
  private session: camera.VideoSession | null = null;
  private startTime: number = 0;
  private recording: boolean = false;
  /** prepare 完成, 可 start */
  private prepared: boolean = false;
  /** 代际令牌: start 与 cancel 交错时作废 in-flight start (每次启动/取消递增, 同 VoiceRecorder) */
  private generation: number = 0;
  /** 实际录制边长 (由所选 1:1 videoProfile 决定) */
  private lengthPx: number = 0;

  static getInstance(): RoundVideoRecorder {
    if (!RoundVideoRecorder.instance) {
      RoundVideoRecorder.instance = new RoundVideoRecorder();
    }
    return RoundVideoRecorder.instance;
  }

  isRecording(): boolean {
    return this.recording;
  }

  /**
   * 开始录制 (需相机+麦克风权限, 任一被拒返回 false; 按实际被拒权限引导)。
   * @param surfaceId XComponent 圆形取景 surface (须先挂载 XComponent 并等 surface 就绪)
   */
  async start(surfaceId: string): Promise<boolean> {
    if (this.recording) return true;
    const gen: number = ++this.generation;  // 本次启动代际 (cancel 递增后即作废)
    // R49 F02: 音视频同录需相机+麦克风双权限 (任一被拒 → showDeniedGuide 对应权限 + 返回 false;
    // 引导在录制器内统一展示, 调用方仅复位不重复弹窗)
    const okCam = await PermissionManager.getInstance().requestCamera();
    if (!okCam) {
      PermissionManager.getInstance().showDeniedGuide('ohos.permission.CAMERA',
        rs('composer_camera_permission', '需要相机权限才能录制视频消息'));
      return false;
    }
    const okMic = await PermissionManager.getInstance().requestMicrophone();
    if (!okMic) {
      PermissionManager.getInstance().showDeniedGuide('ohos.permission.MICROPHONE',
        rs('composer_mic_permission', '需要麦克风权限才能录音'));
      return false;
    }
    // 等待权限期间被 cancel → 放弃启动 (代际令牌校验)
    if (gen !== this.generation) return false;
    if (surfaceId.length === 0) return false;
    // 本代局部资源引用 (try 外声明: catch 分支也需按代释放; try 内 const 仅块内可见)
    let rec: media.AVRecorder | undefined = undefined;
    let af: fs.File | undefined = undefined;
    let fp: string = '';
    let cm: camera.CameraManager | undefined = undefined;
    let ci: camera.CameraInput | undefined = undefined;
    let po: camera.PreviewOutput | undefined = undefined;
    let vo: camera.VideoOutput | undefined = undefined;
    let ss: camera.VideoSession | undefined = undefined;
    try {
      // 1. 输出文件 (沙箱 filesDir, 发送后由调用方删除)
      // R33 FIX-W1: getContext() → AppContext (EntryAbility 注入; 异常由 catch 释放并返回 false)
      const ctx = AppContext.get();
      fp = ctx.filesDir + '/roundvideo_' + Date.now() + '.mp4';
      af = fs.openSync(fp, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
      this.filePath = fp;
      this.file = af;

      // 2. 创建 AVRecorder (立即持有: 后续任何失败路径都能正确 release)
      const recorder = await media.createAVRecorder();
      rec = recorder;
      this.recorder = recorder;
      if (gen !== this.generation) {
        await this.releaseLocal(rec, af, fp, cm, ci, po, vo, ss);
        return false;
      }
      // 状态回调 (调试用)
      recorder.on('stateChange', (state: media.AVRecorderState, reason: media.StateChangeReason) => {
        L.info('RoundVideo AVRecorder state: %{public}s reason: %{public}s', state, String(reason));
      });
      recorder.on('error', (err: Error) => {
        L.error('RoundVideo AVRecorder error: %{public}s', JSON.stringify(err));
        // R52 F041 (17-av.md P1-02): 录像意外中断 (系统中止采集/编码器故障/权限吊销) →
        // 代际守卫复位 + cancel 释放全部 (相机/录制器, 同 UI 取消语义) + 删损坏临时文件 +
        // post RecordAborted 通知 UI 丢弃 — 防松手 stop() 把不完整 MP4 当有效文件发送
        // (服务端拒绝/对端播放损坏; 同 VoiceRecorder error 处理 R50 A5 ②)。仅当共享字段
        // 仍指向本代实例才复位 (并发新代已持有新实例时不得误伤, 同 start 既有代际范式)
        if (this.recorder === rec) {
          this.generation++;   // 作废理论上在途的 in-flight start (防御性, 同 cancel 语义)
          this.recording = false;
          this.prepared = false;
          this.cancel().then(() => {
            NotificationCenter.getInstance().post(TGEvent.RecordAborted);
          });
        }
      });

      // 3. 相机管理 (取后置摄像头, 无后置降级第一台; 无摄像头 → 失败)
      cm = camera.getCameraManager(ctx);
      this.cameraManager = cm;
      const devices: camera.CameraDevice[] = cm.getSupportedCameras();
      if (devices.length === 0) {
        await this.releaseLocal(rec, af, fp, cm, ci, po, vo, ss);
        return false;
      }
      let cam: camera.CameraDevice | undefined = devices.find(
        (d: camera.CameraDevice): boolean => d.cameraPosition === camera.CameraPosition.CAMERA_POSITION_BACK);
      if (!cam) cam = devices[0];

      // 4. 选择 1:1 录像 profile (TDLib 要求正方形; 优先 480×480, 无则取任一 1:1 档)
      // 注意: 部分设备 NORMAL_VIDEO 能力集无 1:1 尺寸 → 无法录制视频消息, 返回失败由调用方提示
      const capability: camera.CameraOutputCapability = cm.getSupportedOutputCapability(cam, camera.SceneMode.NORMAL_VIDEO);
      const vp: camera.VideoProfile | undefined = this.pickSquareVideoProfile(capability.videoProfiles);
      if (!vp) {
        await this.releaseLocal(rec, af, fp, cm, ci, po, vo, ss);
        return false;
      }
      this.lengthPx = vp.size.width;

      // 5. AVRecorder profile 与 videoProfile 宽高一致 (文档硬性要求) + H.264 视频轨 + AAC 音频轨 (音视频同录)
      const avProfile: media.AVRecorderProfile = {
        fileFormat: media.ContainerFormatType.CFT_MPEG_4,   // MP4 容器 (TDLib 仅支持 MPEG4)
        // 音频轨: AAC 单声道 48kHz/96kbps (R48 A09 P1-1 方案; 音视频同录范式见
        // using-avrecorder-for-recording.md; 采样率取 48kHz 视频同步基准, 语音轨 16kHz 为语音优化值)
        audioBitrate: 96000,
        audioChannels: 1,
        audioCodec: media.CodecMimeType.AUDIO_AAC,
        audioSampleRate: 48000,
        videoBitrate: 800000,                                 // 800kbps: 480×480 30fps 足够
        videoCodec: media.CodecMimeType.VIDEO_AVC,          // H.264 (TDLib inputVideoNote 硬性要求)
        videoFrameWidth: vp.size.width,
        videoFrameHeight: vp.size.height,
        videoFrameRate: 30,
      };
      const avConfig: media.AVRecorderConfig = {
        audioSourceType: media.AudioSourceType.AUDIO_SOURCE_TYPE_MIC, // 麦克风采集 (与视频轨同录, 同 VoiceRecorder)
        videoSourceType: media.VideoSourceType.VIDEO_SOURCE_TYPE_SURFACE_YUV, // 相机 Surface 输入
        profile: avProfile,
        url: 'fd://' + af.fd,
      };
      await recorder.prepare(avConfig);
      if (gen !== this.generation) {
        await this.releaseLocal(rec, af, fp, cm, ci, po, vo, ss);
        return false;
      }
      this.prepared = true;
      // getInputSurface 必须在 prepare 之后 (camera-recording.md 步骤2)
      const videoSurfaceId: string = await recorder.getInputSurface();

      // 6. 相机输入 + 预览/录像输出 (预览分辨率与录像同为 1:1, 宽高比一致)
      // 鸿蒙 SDK: camera 命名空间导出 Profile (previewProfiles 元素类型), 无 PreviewProfile
      // 运行时语义: Profile = { format: CameraFormat; size: Size }, size 对应相机分辨率宽高
      // (非输出图像实际尺寸); 先按宽高精确匹配预览档, 未命中降级同宽高比 (1:1 正方形) 档 —
      // R52 F041 (17-av.md P2-05): 不再兜底 previewProfiles[0] (可能非 1:1, 违反"预览流
      // 与录像输出流分辨率宽高比必须一致"官方硬性要求, camera-recording.md)
      let pp: camera.Profile | undefined =
        capability.previewProfiles.find((p: camera.Profile): boolean =>
          p.size.width === vp.size.width && p.size.height === vp.size.height);
      if (!pp) {
        pp = capability.previewProfiles.find((p: camera.Profile): boolean =>
          p.size.width === p.size.height);
      }
      // !pp 检查提前到 createCameraInput/open 之前: 无合规预览档时避免多一次开/关相机
      // (releaseLocal 会补关, 无泄漏, 仅省多余硬件往返)
      if (!pp) {
        // 无合规预览档 (宽高比必须与录像一致) → 启动失败释放, 由调用方提示设备能力不足
        await this.releaseLocal(rec, af, fp, cm, ci, po, vo, ss);
        return false;
      }
      ci = cm.createCameraInput(cam);
      this.cameraInput = ci;
      await ci.open();
      po = cm.createPreviewOutput(pp, surfaceId);
      this.previewOutput = po;
      vo = cm.createVideoOutput(vp, videoSurfaceId);
      this.videoOutput = vo;

      // 7. 视频会话 (NORMAL_VIDEO; createSession → beginConfig → addInput/addOutput → commitConfig → start)
      ss = cm.createSession(camera.SceneMode.NORMAL_VIDEO) as camera.VideoSession;
      this.session = ss;
      // 会话层错误兜底 (arkts-apis-camera-VideoSession.md on('error') 11+): 相机服务致命错误
      // (7400201)/设备被抢占/系统服务异常时若不监听, 会话错误无感知 → UI 显示录制中但实际
      // 已断流 (僵死), 松手 stop() 会把不完整 MP4 当有效文件发送。与 AVRecorder error 同语义
      // (R52 F041): 代际守卫 + 复位 + cancel 释放全部 + post RecordAborted 通知 UI 丢弃;
      // 官方注意: 回调内不得调用 off() 注销自身 (on('error') 注册后随 session 释放自动清理)。
      ss.on('error', (err: BusinessError) => {
        L.error('RoundVideo session error: %{public}s', JSON.stringify(err));
        if (this.session === ss) {
          this.generation++;   // 作废理论上在途的 in-flight start (防御性, 同 cancel 语义)
          this.recording = false;
          this.prepared = false;
          this.cancel().then(() => {
            NotificationCenter.getInstance().post(TGEvent.RecordAborted);
          });
        }
      });
      ss.beginConfig();
      ss.addInput(ci);
      ss.addOutput(po);
      ss.addOutput(vo);
      await ss.commitConfig();
      if (gen !== this.generation) {
        await this.releaseLocal(rec, af, fp, cm, ci, po, vo, ss);
        return false;
      }
      await ss.start();

      // 8. 录像输出流先 start, 再 avRecorder.start (camera-recording.md 明确顺序)
      await vo.start();
      await recorder.start();
      if (gen !== this.generation) {
        // cancel 已接管: 立即停止本代录制并释放 (防录制状态僵尸化)
        await this.stopLocal(rec, vo, ss);
        await this.releaseLocal(rec, af, fp, cm, ci, po, vo, ss);
        return false;
      }

      this.startTime = Date.now();
      this.recording = true;

      // 顺带清理历史视频消息临时文件 (>24h)
      this.cleanupOldFiles();
      return true;
    } catch (e) {
      L.error('RoundVideo 录制启动失败: %{public}s', JSON.stringify(e));
      // 异常路径: 仅当共享字段仍指向本代实例才复位状态/释放 (并发新代已持有新实例时不得误伤)
      if (this.recorder === rec) {
        this.recording = false;
        this.prepared = false;
      }
      await this.releaseLocal(rec, af, fp, cm, ci, po, vo, ss);
      return false;
    }
  }

  /**
   * 停止录制, 返回 { path, durationMs, lengthPx }。过短(<1s)返回空路径。
   * 停止顺序: avRecorder.stop → videoOutput.stop → session.stop → 释放全部 (camera-recording.md 步骤5)
   */
  async stop(): Promise<RoundVideoRecordResult> {
    if (!this.recording || !this.recorder) {
      return { path: '', durationMs: 0, lengthPx: 0 };
    }
    const durationMs = Date.now() - this.startTime;
    this.recording = false;
    this.prepared = false;

    try {
      if (this.recorder.state === 'started' || this.recorder.state === 'paused') {
        await this.recorder.stop();
      }
    } catch (e) {
      L.error('RoundVideo stop 失败: %{public}s', JSON.stringify(e));
    }
    try {
      if (this.videoOutput) {
        await this.videoOutput.stop();
      }
    } catch (e) {
      // 忽略
    }
    try {
      if (this.session) {
        await this.session.stop();
      }
    } catch (e) {
      // 忽略
    }

    await this.releaseAll();

    if (durationMs < 1000) {
      this.closeFileAndRemove();
      return { path: '', durationMs: durationMs, lengthPx: 0 };
    }
    // R49 F16: 60s 上限防御 (服务端拒绝超长视频笔记; 防绕过 UI 计时器的超长文件直发/重试链)。
    // 阈值 = 上限 + 1s 容差: Composer 计时器 500ms 粒度, 且录制器 startTime 恒晚于 UI
    // videoStartTs (surface 等待+相机启动耗时), 自动停止点录制器实测时长恒 < UI 计时时长 →
    // 容差仅覆盖计时粒度, 不放过真实超录。超长 → 返回空路径丢弃 (调用方按过短路径提示)。
    if (durationMs > VIDEO_MAX_DURATION_MS + 1000) {
      L.warn('RoundVideo 超长丢弃: %{public}d ms', durationMs);
      this.closeFileAndRemove();
      return { path: '', durationMs: durationMs, lengthPx: 0 };
    }

    // 关闭文件句柄 (recorder 已释放, 数据已落盘)
    if (this.file) {
      try { fs.closeSync(this.file); } catch (e) { /* ignore */ }
      this.file = null;
    }
    const path: string = this.filePath;
    this.filePath = '';
    return { path: path, durationMs: durationMs, lengthPx: this.lengthPx };
  }

  /** 取消录制 (丢弃) */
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
    try {
      if (this.videoOutput) {
        await this.videoOutput.stop();
      }
    } catch (e) {
      // 忽略
    }
    try {
      if (this.session) {
        await this.session.stop();
      }
    } catch (e) {
      // 忽略
    }

    await this.releaseAll();
    this.closeFileAndRemove();
  }

  // ==================== 内部工具 ====================

  /** 从能力集挑选 1:1 录像 profile (优先 480×480, 无则取首个正方形档) */
  private pickSquareVideoProfile(profiles: camera.VideoProfile[]): camera.VideoProfile | undefined {
    if (!profiles || profiles.length === 0) return undefined;
    let fallback: camera.VideoProfile | undefined = undefined;
    for (const p of profiles) {
      if (p.size.width === p.size.height) {
        if (p.size.width === 480) return p;
        if (!fallback) fallback = p;
      }
    }
    return fallback;
  }

  /** 停止本代录像输出/录制器 (start 中代际作废后调用; 不触碰共享字段) */
  private async stopLocal(rec: media.AVRecorder | undefined, vo: camera.VideoOutput | undefined,
    ss: camera.VideoSession | undefined): Promise<void> {
    try {
      if (rec && (rec.state === 'started' || rec.state === 'paused')) {
        await rec.stop();
      }
    } catch (e) {
      // 忽略
    }
    try {
      if (vo) await vo.stop();
    } catch (e) {
      // 忽略
    }
    try {
      if (ss) await ss.stop();
    } catch (e) {
      // 忽略
    }
  }

  /**
   * 释放本代局部资源, 不触碰共享字段 (同 VoiceRecorder.releaseLocal 语义)。
   * 并发双 start 时共享字段可能已被新代持有: 仅当共享字段仍指向本代实例才走共享释放,
   * 否则直接释放局部句柄并删除本代文件 — 防误关新代 recorder/相机/误删新代文件。
   */
  private async releaseLocal(rec: media.AVRecorder | undefined, file: fs.File | undefined, path: string,
    cm: camera.CameraManager | undefined, ci: camera.CameraInput | undefined,
    po: camera.PreviewOutput | undefined, vo: camera.VideoOutput | undefined,
    ss: camera.VideoSession | undefined): Promise<void> {
    // 会话 → 输入 → 输出 → recorder 逆序释放
    if (ss !== undefined) {
      if (this.session === ss) {
        await this.releaseSession();
      } else {
        try { await ss.release(); } catch (e) { /* ignore */ }
      }
    }
    if (ci !== undefined) {
      if (this.cameraInput === ci) {
        await this.releaseCameraInput();
      } else {
        try { await ci.close(); } catch (e) { /* ignore */ }
      }
    }
    if (po !== undefined) {
      if (this.previewOutput === po) {
        await this.releasePreviewOutput();
      } else {
        try { await po.release(); } catch (e) { /* ignore */ }
      }
    }
    if (vo !== undefined) {
      if (this.videoOutput === vo) {
        await this.releaseVideoOutput();
      } else {
        try { await vo.release(); } catch (e) { /* ignore */ }
      }
    }
    if (cm !== undefined && this.cameraManager === cm) {
      this.cameraManager = null;
    }
    if (rec !== undefined) {
      if (this.recorder === rec) {
        await this.releaseRecorder();
      } else {
        try { await rec.release(); } catch (e) { /* ignore */ }
      }
    }
    if (file !== undefined) {
      if (this.file === file) {
        this.closeFileAndRemove();
      } else {
        try { fs.closeSync(file); } catch (e) { /* ignore */ }
        try { fs.unlinkSync(path); } catch (e) { /* ignore */ }
      }
    }
  }

  /** 释放全部共享资源 (stop/cancel 路径) */
  private async releaseAll(): Promise<void> {
    await this.releaseSession();
    await this.releaseCameraInput();
    await this.releasePreviewOutput();
    await this.releaseVideoOutput();
    this.cameraManager = null;
    await this.releaseRecorder();
  }

  /** 释放视频会话 */
  private async releaseSession(): Promise<void> {
    if (this.session) {
      try { await this.session.release(); } catch (e) { /* 释放失败忽略 */ }
      this.session = null;
    }
  }

  /** 关闭相机输入 */
  private async releaseCameraInput(): Promise<void> {
    if (this.cameraInput) {
      try { await this.cameraInput.close(); } catch (e) { /* 释放失败忽略 */ }
      this.cameraInput = null;
    }
  }

  /** 释放预览输出 */
  private async releasePreviewOutput(): Promise<void> {
    if (this.previewOutput) {
      try { await this.previewOutput.release(); } catch (e) { /* 释放失败忽略 */ }
      this.previewOutput = null;
    }
  }

  /** 释放录像输出 */
  private async releaseVideoOutput(): Promise<void> {
    if (this.videoOutput) {
      try { await this.videoOutput.release(); } catch (e) { /* 释放失败忽略 */ }
      this.videoOutput = null;
    }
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
    if (this.file) {
      try { fs.closeSync(this.file); } catch (e) { /* ignore */ }
      this.file = null;
    }
    if (this.filePath.length > 0) {
      try { fs.unlinkSync(this.filePath); } catch (e) { /* 文件可能不存在 */ }
      this.filePath = '';
    }
  }

  /** 清理 24 小时前的视频消息临时文件 (发送后由调用方删除, 这里是兜底) */
  private cleanupOldFiles(): void {
    try {
      // R33 FIX-W1: getContext() → AppContext (EntryAbility 注入; 异常由 catch 忽略)
      const ctx = AppContext.get();
      const names = fs.listFileSync(ctx.filesDir);
      const now = Date.now();
      for (const n of names) {
        if (!n.startsWith('roundvideo_')) continue;
        if (!n.endsWith('.mp4')) continue;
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

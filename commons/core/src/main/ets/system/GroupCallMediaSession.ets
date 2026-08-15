import { Logger } from './Logger';
import { deviceInfo } from '@kit.BasicServicesKit';
import webrtc from '@ohos/webrtc';
import { PermissionManager } from './PermissionManager';
import { rs } from '../service/ResText';
import { GroupCallMedia } from './GroupCallController';

const L: Logger = Logger.module('GroupCallMediaSession');

/**
 * ============================================================================
 * 群通话媒体会话 (FIX-37d, Phase 3 R14 域 37 启动) — 语音聊天与直播的媒体管线
 *
 * 架构 (与 1:1 通话同源, 但独立文件/类 — 群通话媒体与 1:1 通话媒体
 * (WebRTCMediaSession) 互不 import; 对驱动方 GroupCallController (FIX-37b,
 * core/system) 仅类型级单向依赖 — 类头 import 其 GroupCallMedia 接口
 * (适配器 implements 用), 运行时无实例互引/无循环):
 *   TDLib 信令: joinVideoChat → 返回 tgcalls join payload (本 fork 签名:
 *   joinVideoChat 的 join_parameters 为入参 {audio_source_id, payload,
 *   is_muted, is_my_video_enabled}, 返回 text — td_api.h:54258/11495 核对)
 *           ↓ (payload 由 GroupCallController 消费/透传)
 *   GroupCallMediaSession (本文件)
 *           ↓
 *   @ohos/webrtc 管线 (与 WebRTCMediaSession 同构):
 *     - AudioDeviceModule (ADM): 采集 + 播放输出, 配置 VOICE_COMMUNICATION
 *       场景 — audioSource=7 (SOURCE_TYPE_VOICE_COMMUNICATION) +
 *       rendererUsage=6 (STREAM_USAGE_VOICE_COMMUNICATION), 系统 3A
 *       (AEC/NS/AGC) 自动启用, 无需自实现回声消除/降噪
 *     - MediaDevices.getUserMedia: 麦克风采集 (audio 约束开 3 项处理)
 *     - PeerConnectionFactory.createPeerConnection: 传输载体
 *     - ontrack: 远端音频轨由 ADM 内部 AudioRenderer 自动渲染 (VOICE_COMMUNICATION)
 *
 * 扬声器路由 (37h): 输出设备切换不属本文件 — 渲染流为 VOICE_COMMUNICATION,
 * 由 GroupCallPanel 经 @kit.AudioKit audio.getAudioManager().getRoutingManager()
 * setCommunicationDevice(CommunicationDeviceType.SPEAKER, active) 做系统级
 * 通信设备路由 (激活扬声器/交还默认); 官方标注该接口后续版本废弃, 迁移路径
 * (AudioSessionManager.setDefaultOutputDevice API 20+/AVCastPicker) 见面板注释。
 *
 * ⚠️ 互操作风险 (已知技术债, 与 1:1 相同且更甚 — 诚实标注):
 *   TDLib 的 joinVideoChat 返回的是 tgcalls 自定义 join payload (非标准 SDP),
 *   @ohos/webrtc 是标准 WebRTC (SDP/ICE/DTLS-SRTP), 无法直接解析 tgcalls
 *   payload → 与真实 Telegram 端 (tdesktop/Android, 群通话媒体走 tgcalls +
 *   Telegram 媒体服务器) 跨端互通需 tgcalls 协议兼容 (D4/D5/D7 决策从未落地,
 *   见 entry/src/main/cpp/CMakeLists.txt 注释)。本文件交付: 与 1:1 同构的
 *   标准 WebRTC 管线骨架, emitSignaling/handleSignalingData 已实现 (SDP/ICE
 *   交换), 但传输层未接线 (R33-FIX-R5 实证): TDLib 无群通话信令中转 API
 *   (sendCallSignalingData 仅 1:1 通话, 见 TDLibService 批注) — emitSignaling
 *   无注入点、handleSignalingData 无调用方, 同端联调需自建传输 (候选方案见
 *   report-R33-fix-r5.md); 跨端为技术债, 留 tgcalls 替换点 (GroupCallController
 *   换引擎即可, 会话接口不变)。
 *
 * 音量指示 (简化):
 *   - 远端聚合音量: 轮询 RTCRtpReceiver.getContributingSources() 取
 *     audioLevel (W3C RTCRtpContributingSource.audioLevel, 0..1) — 本 SDK
 *     webrtc.d.ts 无 MediaStreamTrack.getAudioLevel(), CSRC 轮询即
 *     "getAudioLevel" 语义 (250ms 周期)
 *   - 本地采集音量: ADM oncapturersamplesready (webrtc.d.ts 标注 debug
 *     用途回调) 原始 PCM 计算 RMS → 0..1, 节流 ~100ms 通知
 *
 * 生命周期: Idle → Starting → Active → (Failed | Ended); stop() 幂等。
 *
 * FIX-G5 代际守卫 (B3 遗留修复): 会话内代际字段 gen — start() 入口 (join 触发) 取
 *   快照, stop() 递增; start 的 await (权限/采集/offer) 期间本会话已被 stop()
 *   (挂断/结束/远端结束 → 控制器 finish() → stop()) 时, await 返回后凭快照比对
 *   自撤销 (释放已建资源, 不置 Active), 防挂断后迟到 start 复活媒体层。
 *   对齐 1:1 通话 WebRTCMediaSession 的 B03 代际先例 (CallController.mediaGen
 *   递增 + 会话 gen 快照比对, 见 CallController.ets B03 批注)。
 * ============================================================================
 */

/** 群通话媒体阶段 (GroupCallController/GroupCallPanel 展示用) */
export enum GroupCallMediaPhase {
  Idle = 0,      // 空闲
  Starting = 1,  // 采集/媒体链路启动中 (getUserMedia await)
  Active = 2,    // 媒体链路就绪 (采集+播放就位)
  Failed = 3,    // 启动失败 (native 不可用/权限被拒/采集异常)
  Ended = 4,     // 已停止 (leave/end 调用后)
}

/** 群通话媒体会话启动配置 (由 GroupCallController 构造) */
export interface GroupCallMediaConfig {
  /** 同端联调发起方标记: true = 本端生成 offer (与 1:1 is_offer 语义一致) */
  is_offer: boolean;
  /** 初始静音 (对齐 joinVideoChat join_parameters.is_muted; start 完成后生效) */
  is_muted: boolean;
  /** tgcalls 音频源标识 (groupCallJoinParameters.audio_source_id, td_api.h:11495;
   *  @ohos/webrtc 管线不消费 — 跨端技术债, 透传保留) */
  audio_source_id: number;
  /** ICE 服务器 (同端联调自建信令时使用; 跨端 tgcalls 场景为空) */
  ice_servers: GroupCallIceServer[];
  /** 3A 处理开关 (R55 L5 fix-02/03 参数化): 对齐 WebRTCMediaSession.startWithVideo
   *  既有通路 (config['audio_processing'] 整路开关) — true=开 (默认, 对齐原硬编码
   *  { echoCancellation:true, noiseSuppression:true, autoGainControl:true }),
   *  false=关 (ADM 硬件开关 + getUserMedia 约束同步关闭, 佩戴耳机场景可减少语音失真)。
   *  由 GroupCallController join 时读 AppConfig callAudioNoiseSuppression 传入
   *  (CallController.setAudioNoiseSuppression 写入的 1:1 降噪偏好, 跨通话共享同 key) */
  audio_processing: boolean;
}

/** ICE 服务器字面量 (ArkTS 对象字面量须显式接口) */
export interface GroupCallIceServer {
  urls: string[];
  username?: string;
  credential?: string;
}

/** 群通话媒体监听 (GroupCallController 订阅; 全部回调可选) */
export interface GroupCallMediaListener {
  /** 阶段变化 (启动/失败/结束; UI 状态机驱动) */
  onPhaseChange: (phase: GroupCallMediaPhase) => void;
  /** 本地采集音量 0..1 (麦克风电平指示; 未注册则不挂 ADM 采样回调) */
  onLocalAudioLevel?: (level: number) => void;
  /** 远端聚合音量 0..1 (CSRC 轮询; 未注册则不启动轮询) */
  onRemoteAudioLevel?: (level: number) => void;
}

/**
 * @ohos/webrtc 包 ArkTS 类型导出不完整 (native 值类型缺失, 同 CallController),
 * 本地声明轻量接口, 用类型断言访问 native 对象 (避免 any, 满足 ArkTS 严格模式)。
 */
interface WRtpContributingSource {
  audioLevel?: number;
}
interface WRtpReceiver {
  track: WMediaStreamTrack;
  getContributingSources(): WRtpContributingSource[];
}
interface WRTCPeerConnection {
  addTrack(track: object, stream: object): void;
  createOffer(): Promise<object>;
  createAnswer(): Promise<object>;
  setLocalDescription(desc: object): Promise<void>;
  setRemoteDescription(desc: object): Promise<void>;
  addIceCandidate(cand: object): Promise<void>;
  getReceivers(): WRtpReceiver[];
  ontrack: ((event: object) => void) | undefined;
  onicecandidate: ((event: object) => void) | undefined;
  close(): void;
}
interface WMediaStream {
  getAudioTracks(): WMediaStreamTrack[];
  getVideoTracks(): WMediaStreamTrack[];
}
interface WMediaStreamTrack {
  kind: string;
  enabled: boolean;
  stop(): void;
}
interface WMediaDevices {
  getUserMedia(constraints: object): Promise<WMediaStream>;
}
/** ADM 采集原始帧 (webrtc.d.ts AudioSamples: S16LE PCM) */
interface WAudioSamples {
  audioFormat: number;
  channelCount: number;
  sampleRate: number;
  data: ArrayBuffer;
}
/** ADM 原生接口子集 (本会话仅用静音 + 采样回调) */
interface WAudioDeviceModule {
  setMicrophoneMute(mute: boolean): void;
  oncapturersamplesready: ((event: object) => void) | undefined;
}
/** native 模块导出对象 (libohos_webrtc.so 注册的构造器; ArkTS 禁构造器签名, 用对象索引) */
interface WWebRtcModule {
  RTCPeerConnection: object;
  MediaDevices: object;
  PeerConnectionFactory: object;
  AudioDeviceModule: object;
}
/** 本地媒体约束字面量接口 */
interface GroupCallAudioConstraints {
  echoCancellation: boolean;
  noiseSuppression: boolean;
  autoGainControl: boolean;
}
/** 本地 getUserMedia 约束字面量接口 */
interface GroupCallUserMediaConstraints {
  audio: object;
  video: boolean;
}
/** 本地 PeerConnection 配置字面量接口 */
interface GroupCallRTCConfiguration {
  iceServers: GroupCallIceServer[];
}

/**
 * ArkTS 安全动态构造工厂 (同 CallController.NativeCtor): native 模块的构造器是
 * 运行时值 (类型 object), ArkTS 禁 `new (x)=>T` 签名, 用 apply 语义经 Function 调用。
 */
class GroupCallNativeCtor<T> {
  private ctor: Function;
  constructor(c: object) {
    this.ctor = c as Function;
  }
  create(arg: object | undefined): T {
    // eslint-disable-next-line @typescript-eslint/no-unsafe-call, @typescript-eslint/no-unsafe-return
    return (this.ctor as (a?: object) => T)(arg);
  }
}

/**
 * 群通话媒体会话 (标准 WebRTC 实现, @ohos/webrtc)。
 * 与 1:1 通话媒体 WebRTCMediaSession (独立文件, 由 CallController 驱动) 分离:
 * 群通话为多方场景, 由 GroupCallController (37b) 单独驱动; 两端互不 import,
 * 独立演进。
 */
export class GroupCallMediaSession {
  /** 信令发出回调 (同 1:1 emitSignaling 语义; R33-FIX-R5: 当前无注入点 — TDLib 无
   *  群通话信令中转 API, 传输层未接线, 保持默认空函数; 自建传输/tgcalls 替换时注入) */
  emitSignaling: (data: string) => void = () => {};
  private pc: WRTCPeerConnection | undefined = undefined;
  private localStream: WMediaStream | undefined = undefined;
  private adm: WAudioDeviceModule | undefined = undefined;
  private muted: boolean = false;
  private phase: GroupCallMediaPhase = GroupCallMediaPhase.Idle;
  private listener: GroupCallMediaListener | undefined = undefined;
  /** 远端音量轮询定时器 (仅注册 onRemoteAudioLevel 时启动) */
  private levelTimer: number = -1;
  /** 本地音量通知节流时间戳 */
  private lastLocalLevelAt: number = 0;
  private started: boolean = false;
  /** FIX-G5 会话代际: join() 触发 start() 时入口取快照, stop() 递增 — 在途 start() 的
   *  await (权限/采集/offer) 期间本会话已被 stop() (挂断/结束/远端结束 → 控制器
   *  finish() → stop()) 时, await 返回后凭快照比对识别自己被撤销, 自释放不复活
   *  媒体层 (B3 遗留: 原 start 无代际守卫, 迟到 start 会把 localStream/pc 复活) */
  private gen: number = 0;
  /** FIX-G2 ③: 本地播放音量镜像 (0..1; setVolume 降级存值, 见 setVolume 注释) */
  private playVolume: number = 1;
  // native 模块对象惰性加载 (同 CallController): 顶层字段初始化无法 try/catch,
  // 低版本/模拟器 (native 库缺失) 上求值可能抛错 → 移入 ensureMod() 内, 首次 start() 才加载
  private mod: WWebRtcModule | undefined = undefined;

  /** webrtc 能力静态探测 (同 CallController.isWebRtcSupported 语义 — @ohos/webrtc
   *  native 库仅 arm64-v8a 且包 compatibleSdkVersion=15; 供 GroupCallController
   *  在构造/进入群通话前门控, 不支持的设备直接提示降级) */
  static isWebRtcSupported(): boolean {
    try {
      const abi: string = deviceInfo.abiList;
      const sdk: number = deviceInfo.sdkApiVersion;
      return abi.indexOf('arm64') >= 0 && sdk >= 15;
    } catch (e) {
      L.warn('GroupCall: webrtc 能力探测失败 %{public}s', JSON.stringify(e));
      return false;
    }
  }

  /** 惰性加载 @ohos/webrtc 模块对象 (native 库缺失时返回 undefined, 由 start() catch 置 Failed) */
  private ensureMod(): WWebRtcModule | undefined {
    if (this.mod === undefined) {
      try {
        this.mod = webrtc as WWebRtcModule;
      } catch (e) {
        L.warn('GroupCall: webrtc 模块加载失败 %{public}s', JSON.stringify(e));
        return undefined;
      }
    }
    return this.mod;
  }

  /** 当前媒体阶段 (GroupCallController 查询用) */
  getPhase(): GroupCallMediaPhase {
    return this.phase;
  }

  /** 当前麦克风静音状态 (GroupCallController/面板初值同步) */
  isMuted(): boolean {
    return this.muted;
  }

  /**
   * 启动群通话媒体链路:
   *   ADM (VOICE_COMMUNICATION 3A) → getUserMedia 采集 → PeerConnection 传输。
   * 失败 (native 不可用/麦克风权限被拒/采集异常) 置 Failed 并抛错, 由
   * GroupCallController catch 后降级 (仅展示/信令, 不报错打断通话)。
   */
  async start(config: GroupCallMediaConfig): Promise<void> {
    // FIX-G5 在途代际快照: 本 start 启动时所属代际 — 权限 await / getUserMedia await /
    // offer await 期间本会话可能已被 stop() (挂断/结束/远端结束 → 控制器 finish() →
    // stop() 递增 this.gen), await 返回后凭快照比对识别自己被撤销 (见下方校验点),
    // 防挂断后迟到 start 复活媒体层 (B3 遗留; 对齐 1:1 B03 先例)
    const gen: number = this.gen;
    if (this.started) return; // 幂等: 重复 start 忽略 (rejoin 由 stop 后重建)
    this.setPhase(GroupCallMediaPhase.Starting);
    const mod: WWebRtcModule | undefined = this.ensureMod();
    if (!mod) {
      this.setPhase(GroupCallMediaPhase.Failed);
      // 【R42 A12 决策: 异常契约串不资源化】异常文本不进 UI — 消费方 GroupCallController:374
      // catch 仅 L.warn + 固定 rs('groupcall_media_silent') 降级 (R41 A16 ③类判定, 登记豁免)
      throw new Error('webrtc native 模块不可用');
    }
    // 麦克风权限前置校验: 群通话媒体必需; 被拒 → 启动失败, 控制器降级为
    // 只看模式 (静音加入, 不发起采集), 与 1:1 相机被拒降级语音语义一致
    const granted: boolean = await PermissionManager.getInstance().requestMicrophone();
    // FIX-G5 在途代际校验点①: 权限弹窗 await 期间本会话已挂断 (stop() 递增 gen) →
    // 早退 — 尚未创建任何资源, 无需释放 (防迟到 start 继续走媒体管线)
    if (gen !== this.gen) {
      this.setPhase(GroupCallMediaPhase.Ended);
      L.info('GroupCall: start 在途代际失效 (权限期间挂断), 已早退');
      return;
    }
    if (!granted) {
      this.setPhase(GroupCallMediaPhase.Failed);
      throw new Error(rs('groupcall_mic_denied', '麦克风权限被拒'));
    }
    // AudioDeviceModule: 采集 (audioSource=7 SOURCE_TYPE_VOICE_COMMUNICATION) +
    // 播放输出 (rendererUsage=6 STREAM_USAGE_VOICE_COMMUNICATION), 系统在
    // 通话场景自动启用 3A (AEC/NS/AGC); 硬 AEC/NS + 低延迟为官方推荐通话配置
    // (webrtc.d.ts AudioDeviceModuleOptions; 调研 §5.1)
    // R55 L5 (fix-02/03): 3A 整路开关参数化 — config.audio_processing (GroupCallController
    // 读 AppConfig callAudioNoiseSuppression 传入), 默认 true 对齐原硬编码; 关闭后
    // ADM 硬件 AEC/NS 与 getUserMedia 约束同步全停 (VOICE_COMMUNICATION 管线整体,
    // 语义对齐 WebRTCMediaSession.startWithVideo:314-321 既有通路)
    const audioProcessing: boolean = config.audio_processing !== false;
    const admCtor = new GroupCallNativeCtor<object>(mod.AudioDeviceModule);
    const admOptions: Record<string, Object> = {
      'audioSource': 7,
      'rendererUsage': 6,
      'useHardwareAcousticEchoCanceler': audioProcessing,
      'useHardwareNoiseSuppressor': audioProcessing,
      'useLowLatency': true,
    };
    const adm = admCtor.create(admOptions);
    this.adm = adm as WAudioDeviceModule;
    const factoryCtor = new GroupCallNativeCtor<object>(mod.PeerConnectionFactory);
    const factoryOptions: Record<string, Object> = { 'adm': adm };
    const factory = factoryCtor.create(factoryOptions);

    // 采集麦克风 (MediaDevices 实例方法 getUserMedia; 约束 3A 随 audio_processing
    // 开关同步 — ADM 3A 之外的 WebRTC 层兜底, 同 WebRTCMediaSession:385-387)
    const dev = new GroupCallNativeCtor<WMediaDevices>(mod.MediaDevices);
    const devInst: WMediaDevices = dev.create(undefined);
    const audioCfg: GroupCallAudioConstraints = {
      echoCancellation: audioProcessing, noiseSuppression: audioProcessing, autoGainControl: audioProcessing,
    };
    const constraints: GroupCallUserMediaConstraints = { audio: audioCfg as object, video: false };
    let stream: WMediaStream;
    try {
      stream = await devInst.getUserMedia(constraints as object);
    } catch (e) {
      // 采集失败 (麦克风被占用/设备异常) → 释放 ADM, 置 Failed 抛错由控制器降级
      L.warn('GroupCall: 麦克风采集失败 %{public}s', JSON.stringify(e));
      this.setPhase(GroupCallMediaPhase.Failed);
      // 项目惯例 (History.ets 同款): catch 变量不保证为 Error, 显式归一化后抛出
      throw e instanceof Error ? e : new Error(JSON.stringify(e));
    }
    // FIX-G5 在途代际校验点②: getUserMedia await 期间本会话已被 stop() (挂断/结束/
    // 远端结束 → 控制器 finish() → stop()) → 本 start 为迟到残留: 释放刚采集的轨并
    // 返回, 不写 this.localStream/this.pc — 否则挂断后迟到 start 会复活媒体层
    if (gen !== this.gen) {
      for (const t of stream.getAudioTracks()) {
        t.stop();
      }
      for (const t of stream.getVideoTracks()) {
        t.stop();
      }
      this.adm = undefined; // ADM 已被 stop() 置空; 幂等置空防残留引用
      this.setPhase(GroupCallMediaPhase.Ended);
      L.info('GroupCall: start 在途代际失效 (挂断后迟到), 已释放采集轨');
      return;
    }
    this.localStream = stream;

    // 通过 Factory 创建 PeerConnection (携带 ADM: 远端音频轨 ontrack 后自动渲染)
    const iceServers: GroupCallIceServer[] = config.ice_servers ?? [];
    const pcCfg: GroupCallRTCConfiguration = { iceServers: iceServers };
    const createPcFn = (factory as Record<string, Object>)['createPeerConnection'] as Function;
    this.pc = createPcFn(pcCfg) as WRTCPeerConnection;

    const tracks: WMediaStreamTrack[] = stream.getAudioTracks();
    if (tracks.length > 0 && this.pc) {
      this.pc.addTrack(tracks[0], stream);
    }
    // 远端音频轨 → ADM 内部 AudioRenderer 自动渲染 (VOICE_COMMUNICATION 播放输出);
    // 远端视频轨 (未来视频聊天) 上抛预留 — 本期仅语音, 暂不渲染
    this.pc.ontrack = (event: object): void => {
      try {
        const e = event as Record<string, Object>;
        const track = e['track'] as WMediaStreamTrack | undefined;
        if (track !== undefined && track.kind === 'audio') {
          L.info('GroupCall: onTrack remote audio auto-rendered by AudioDeviceModule');
        }
      } catch (err) {
        // 轨道解析失败忽略 (不影响其余信令处理)
      }
    };
    // ICE 候选收集 → 经自建信令通道发给对端 (同端联调; 跨端 tgcalls 无此路径)
    this.pc.onicecandidate = (event: object): void => {
      try {
        const e = event as Record<string, Object>;
        const cand = e['candidate'] as Record<string, Object> | undefined;
        if (cand !== undefined && cand !== null) {
          const sigObj: Record<string, Object> = { 'type': 'candidate', 'candidate': cand };
          this.emitSignaling(JSON.stringify(sigObj));
        }
      } catch (err) {
        // 候选解析失败忽略
      }
    };
    // 发起方自动生成 offer (is_offer 由 GroupCallController 传入 — 同 1:1 方向语义)
    if (config.is_offer === true) {
      const offer = await this.pc.createOffer();
      await this.pc.setLocalDescription(offer);
      this.emitSignaling(JSON.stringify(offer));
    }

    // 初始静音对齐 join_parameters.is_muted (track.enabled + ADM 麦克风静音)
    if (config.is_muted) {
      this.setMuted(true);
    }
    // 音量指示: 本地 (ADM 采样 RMS) + 远端 (CSRC 轮询), 按监听注册惰性启用
    this.attachLocalAudioLevel();
    this.startRemoteLevelPolling();

    // FIX-G5 完成前最终校验点③: offer await 期间挂断 → 释放 start 已写入 this 的
    // 资源 (localStream/pc/adm), 不置 Active — 保证任何迟到 start 都无法复活媒体层
    if (gen !== this.gen) {
      this.rollbackStart();
      L.info('GroupCall: start 完成前代际失效 (挂断后迟到), 已自撤销');
      return;
    }
    this.started = true;
    this.setPhase(GroupCallMediaPhase.Active);
  }

  /**
   * 传入对端信令 (同端联调: 对端也是本应用时 SDP/ICE 格式一致;
   * 跨端 tgcalls payload 非标准 SDP — 解析失败忽略, 不打断通话)
   * R33-FIX-R5: 当前无调用方 (TDLib 无群通话信令事件, 传输层未接线) —
   * 自建同端联调传输后, 在 GroupCallController 侧把收到的信令路由到本方法即可
   */
  async handleSignalingData(data: string): Promise<void> {
    if (!this.pc) return;
    try {
      const msg: Record<string, Object> = JSON.parse(data) as Record<string, Object>;
      const type = msg['type'] as string;
      if (type === 'offer') {
        await this.pc.setRemoteDescription(msg);
        const answer = await this.pc.createAnswer();
        await this.pc.setLocalDescription(answer);
        this.emitSignaling(JSON.stringify(answer));
      } else if (type === 'answer') {
        await this.pc.setRemoteDescription(msg);
      } else if (type === 'candidate') {
        await this.pc.addIceCandidate(msg['candidate'] as object);
      }
    } catch (e) {
      L.warn('GroupCall: handleSignalingData 失败 %{public}s', JSON.stringify(e));
    }
  }

  /** 静音/取消静音麦克风 (track.enabled + ADM 层麦克风硬静音双保险) */
  setMuted(muted: boolean): void {
    this.muted = muted;
    if (this.localStream) {
      for (const t of this.localStream.getAudioTracks()) {
        t.enabled = !muted;
      }
    }
    if (this.adm) {
      // ADM 麦克风静音 (采集层兜底: track.enabled 之外 native 侧同步)
      this.adm.setMicrophoneMute(muted);
    }
  }

  /**
   * FIX-G2 ③: 本地播放音量 0..1 (setGroupCallParticipantVolumeLevel 信令的媒体侧;
   * 逐参与者本地响度偏好, 0 = 本地静音该参与者)。
   * 降级说明 (webrtc.d.ts 核对属实): ADM 渲染流 (rendererUsage=6,
   * VOICE_COMMUNICATION) 内部 AudioRenderer 无公开增益接口 — AudioDeviceModule 仅
   * setSpeakerMute/setMicrophoneMute/setNoiseSuppressorEnabled (webrtc.d.ts:946-948),
   * AudioSource.setVolume (webrtc.d.ts:782) 为采集源接口非渲染 → 播放增益无法经
   * @ohos/webrtc 逐轨设置, 本实现降级为存值镜像 (音量语义由信令层跨端一致保证)。
   * 播放增益落地受阻两点 (下轮跨文件处理, 勿在本文件误修):
   *   ① 渲染增益接口在 native 层 — libohos_webrtc.so 为预编译产物 (仓库无源码),
   *      需上游包扩展 ADM 渲染增益接口或自建 NAPI 包装 (webrtc.d.ts 同步声明);
   *   ② v1 远端音频为单 ADM 聚合自动渲染, 无逐参与者音频轨分离 — 即便有接口也
   *      仅全局增益, 与逐参与者语义冲突 (0 值不映射全局 setSpeakerMute: 静音某
   *      参与者会误伤其他参与者); 逐轨增益待 v2 多 AudioRenderer 管线。
   * 技术债登记 R31 遗留。
   */
  setVolume(volume: number): void {
    this.playVolume = volume;
    L.info('GroupCall: 本地播放音量 %{public}f (ADM 无渲染增益接口, 降级存值)', volume);
  }

  /**
   * FIX-G2 ④: 我的视频采集启停 (toggleGroupCallIsMyVideoEnabled 信令的媒体侧)。
   * 降级说明: v1 媒体层无视频管线 — start() 采集 video:false、无 NativeVideoRenderer
   * 挂载/渲染 (群通话面板无视频画面, 同端联调未支持视频链路) → 采集启停注释降级,
   * 仅信令生效; 视频聊天 v2 落地时在此接线 (getUserMedia video 轨 + 渲染)。
   */
  setVideoEnabled(enabled: boolean): void {
    L.info('GroupCall: 视频采集 %{public}s (v1 无视频管线, 降级仅信令)', enabled ? 'on' : 'off');
  }

  /** 监听订阅 (toggle 语义: 传 undefined 退订; 音量回调缺省时不启用对应采集/轮询) */
  setListener(l: GroupCallMediaListener | undefined): void {
    this.listener = l;
  }

  /** 停止群通话媒体 (幂等; leave/end/会话切换时由 GroupCallController 调用) */
  async stop(): Promise<void> {
    // FIX-G5: 代际递增 — 使在途 start() 的入口快照失效 (挂断后迟到的 start 完成时
    // 凭比对自撤销, 不复活媒体层; 与 start() 入口快照 + 三处校验点配对, 见类头注释)
    this.gen++;
    this.stopRemoteLevelPolling();
    this.detachLocalAudioLevel();
    if (this.localStream) {
      for (const t of this.localStream.getAudioTracks()) {
        t.stop();
      }
      for (const t of this.localStream.getVideoTracks()) {
        t.stop();
      }
      this.localStream = undefined;
    }
    if (this.pc) {
      this.pc.close();
      this.pc = undefined;
    }
    this.adm = undefined;
    this.started = false;
    this.setPhase(GroupCallMediaPhase.Ended);
  }

  /** FIX-G5 自撤销: 在途 start() 代际校验失败 (stop() 已执行, 本 start 为迟到残留) —
   *  释放 start 期间已写入 this 的资源 (localStream/pc/adm/电平轮询), 保持 Ended
   *  (stop 已置; setPhase 同值短路), 不复活媒体层 */
  private rollbackStart(): void {
    this.stopRemoteLevelPolling();
    this.detachLocalAudioLevel();
    if (this.localStream) {
      for (const t of this.localStream.getAudioTracks()) {
        t.stop();
      }
      for (const t of this.localStream.getVideoTracks()) {
        t.stop();
      }
      this.localStream = undefined;
    }
    if (this.pc) {
      this.pc.close();
      this.pc = undefined;
    }
    this.adm = undefined;
    this.started = false;
    this.setPhase(GroupCallMediaPhase.Ended);
  }

  // ------------------------------------------------------------ 音量指示

  /**
   * 远端聚合音量轮询 (250ms): RTCRtpReceiver.getContributingSources() 取
   * audioLevel 最大值 — 本 SDK 无 MediaStreamTrack.getAudioLevel() (webrtc.d.ts
   * 已核对), CSRC audioLevel (W3C, 0..1) 即 "getAudioLevel 轮询" 的简化落地;
   * 仅注册 onRemoteAudioLevel 时启动, 降低空转开销
   */
  private startRemoteLevelPolling(): void {
    this.stopRemoteLevelPolling();
    if (!this.listener || !this.listener.onRemoteAudioLevel) return;
    this.levelTimer = setInterval(() => {
      this.pollRemoteAudioLevel();
    }, 250) as number;
  }

  private stopRemoteLevelPolling(): void {
    if (this.levelTimer >= 0) {
      clearInterval(this.levelTimer);
      this.levelTimer = -1;
    }
  }

  private pollRemoteAudioLevel(): void {
    const l: GroupCallMediaListener | undefined = this.listener;
    if (!l || !l.onRemoteAudioLevel || !this.pc) return;
    try {
      let maxLevel: number = 0;
      const receivers: WRtpReceiver[] = this.pc.getReceivers();
      for (const r of receivers) {
        if (r.track.kind !== 'audio') continue;
        const sources: WRtpContributingSource[] = r.getContributingSources();
        for (const s of sources) {
          const level: number = s.audioLevel ?? 0;
          if (level > maxLevel) {
            maxLevel = level;
          }
        }
      }
      l.onRemoteAudioLevel(maxLevel);
    } catch (e) {
      // 轮询异常忽略 (下周期重试; 不打断媒体)
    }
  }

  /**
   * 本地采集音量: ADM oncapturersamplesready (webrtc.d.ts 标注 debug 用途回调)
   * 原始 PCM 帧计算 RMS → 0..1, ~100ms 节流通知; 仅注册 onLocalAudioLevel 时挂载,
   * stop() 时卸载。采样回调频率高 (每采集帧), 不做节流会刷爆 UI 更新
   */
  private attachLocalAudioLevel(): void {
    if (!this.adm || !this.listener || !this.listener.onLocalAudioLevel) return;
    this.adm.oncapturersamplesready = (event: object): void => {
      const l: GroupCallMediaListener | undefined = this.listener;
      if (!l || !l.onLocalAudioLevel) return;
      try {
        const e = event as Record<string, Object>;
        const samples = e['samples'] as WAudioSamples | undefined;
        if (samples === undefined || samples.data.byteLength === 0) return;
        const now: number = Date.now();
        if (now - this.lastLocalLevelAt < 100) return; // 节流
        this.lastLocalLevelAt = now;
        l.onLocalAudioLevel(GroupCallMediaSession.rmsLevel(samples));
      } catch (err) {
        // 采样解析异常忽略 (仅电平指示, 不影响通话)
      }
    };
  }

  private detachLocalAudioLevel(): void {
    if (this.adm) {
      this.adm.oncapturersamplesready = undefined;
    }
    this.lastLocalLevelAt = 0;
  }

  /** S16LE PCM 帧 → 归一化音量 0..1 (RMS × 3 放大: 语音 RMS 通常远小于满幅) */
  private static rmsLevel(samples: WAudioSamples): number {
    try {
      const buf = new Int16Array(samples.data);
      if (buf.length === 0) return 0;
      let sum: number = 0;
      for (let i = 0; i < buf.length; i++) {
        const s: number = buf[i] / 32768;
        sum += s * s;
      }
      const rms: number = Math.sqrt(sum / buf.length);
      return Math.min(1, rms * 3);
    } catch (e) {
      return 0;
    }
  }

  private setPhase(p: GroupCallMediaPhase): void {
    if (this.phase === p) return;
    this.phase = p;
    const l: GroupCallMediaListener | undefined = this.listener;
    if (l) {
      try {
        l.onPhaseChange(p);
      } catch (e) {
        // 监听异常不影响媒体
      }
    }
  }
}

/**
 * GroupCallMedia 接口适配器 (R30-L2 接线闭环, R31 FIX-G2/G3):
 * 控制器注入的是 GroupCallMedia 抽象接口 (start(groupCallId,payload,isMuted)),
 * 而 GroupCallMediaSession.start 签名为 (config: GroupCallMediaConfig) — 接口与
 * 实现签名不一致 (R30 REG-W7 确认) → 本适配器桥接: 面板/入口 new 适配器后
 * setMediaSession 注入控制器; 同时把媒体层事件桥接给控制器注入的回调字段:
 *   onLocalAudioLevel (FIX-G2 ② 说话检测链) / onPhaseChange (FIX-G3 ③ 媒体降级
 *   回读) / onRemoteAudioLevel (FIX-G3 ② 说话高亮)。
 */
export class GroupCallMediaAdapter implements GroupCallMedia {
  private session: GroupCallMediaSession = new GroupCallMediaSession();
  /** 控制器注入的本地电平回调 (FIX-G2 ②; 媒体层采样 → 适配器 → 控制器检测) */
  onLocalAudioLevel: ((level: number) => void) | undefined = undefined;
  /** 控制器注入的媒体阶段回调 (FIX-G3 ③; Failed → 控制器媒体降级回读静音) */
  onPhaseChange: ((phase: number) => void) | undefined = undefined;
  /** 控制器注入的远端聚合电平回调 (FIX-G3 ②; CSRC 轮询 → 说话高亮广播) */
  onRemoteAudioLevel: ((level: number) => void) | undefined = undefined;

  /** 加入成功 (拿到 join payload) 后启动媒体 — 桥接接口签名到媒体会话 config
   *  @param audioProcessing 3A 处理开关 (R55 L5; undefined=默认开, 对齐原硬编码;
   *   由 GroupCallController join 读 AppConfig callAudioNoiseSuppression 传入) */
  start(groupCallId: number, payload: string, isMuted: boolean, audioProcessing?: boolean): Promise<void> {
    // 同端联调: 群通话加入方即 offer 发起方 (与 1:1 is_offer 语义对齐);
    // payload 为 tgcalls join payload — @ohos/webrtc 无法解析 (跨端技术债, 透传保留);
    // audio_source_id 由服务端 join payload 分配, 媒体管线不消费 (同 config 注释)
    const cfg: GroupCallMediaConfig = {
      is_offer: true,
      is_muted: isMuted,
      audio_source_id: 0,
      ice_servers: [],
      // 默认 true 对齐原硬编码 (undefined → !== false 判真); 关闭 3A 见
      // GroupCallMediaSession.start 内 audioProcessing 注释
      audio_processing: audioProcessing !== false,
    };
    // 桥接媒体层事件 → 控制器注入回调字段 (控制器 setMediaSession 时挂载;
    // 动态读字段: 挂载前后时序无约束)
    this.session.setListener({
      onPhaseChange: (p: GroupCallMediaPhase): void => {
        L.info('GroupCall: 媒体阶段 %{public}d', p);
        const cb = this.onPhaseChange;
        if (cb !== undefined) {
          cb(p as number);
        }
      },
      onLocalAudioLevel: (level: number): void => {
        const cb = this.onLocalAudioLevel;
        if (cb !== undefined) {
          cb(level);
        }
      },
      onRemoteAudioLevel: (level: number): void => {
        const cb = this.onRemoteAudioLevel;
        if (cb !== undefined) {
          cb(level);
        }
      },
    });
    return this.session.start(cfg);
  }

  /** 静音切换 (FIX-G2 ①: 本地采集静音 setMicrophoneMuted 在媒体会话内实现) */
  setMuted(muted: boolean): void {
    this.session.setMuted(muted);
  }

  /** 本地播放音量 (FIX-G2 ③; 媒体层降级存值, 见 GroupCallMediaSession.setVolume) */
  setVolume(volume: number): void {
    this.session.setVolume(volume);
  }

  /** 我的视频采集启停 (FIX-G2 ④; 媒体层降级仅信令, 见 setVideoEnabled 注释) */
  setVideoEnabled(enabled: boolean): void {
    this.session.setVideoEnabled(enabled);
  }

  /** 离开/结束 → 释放媒体资源 */
  stop(): Promise<void> {
    return this.session.stop();
  }
}

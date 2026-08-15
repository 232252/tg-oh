/**
 * WebRTC 媒体会话 (拆分自 system/CallController.ets, R37 FIX-18)。
 * 职责: 1:1 通话标准 WebRTC 媒体管线 (@ohos/webrtc 实现) — start/startAudioOnly/
 * startWithVideo (PeerConnectionFactory + AudioDeviceModule VOICE_COMMUNICATION 3A +
 * 相机采集/硬件编解码工厂), handleSignalingData 信令协商, switchCamera 切摄,
 * setMuted, stop 资源释放; B03 代际守卫 (start 在途被取代自撤销) + 信令缓存重放
 * (pc 未建时对端 offer 早到缓存, 建后按序重放) + R30-FIX-W4 视频降级事件回流。
 * 与 CallController.ets 的关系: 原文件 re-export MediaSession 保持外部 import
 * 路径不变; WebRTCMediaSession 由 CallController 惰性构造并注入回调
 * (emitSignaling/onRemoteVideoTrack/onLocalVideoTrack/onVideoDropped/gen 代际),
 * 是 MediaSession 的唯一实现 (tgcalls 替换点: 实现 MediaSession 即换引擎)。
 */
import { Logger } from './Logger';
import { PermissionManager } from './PermissionManager';
import webrtc from '@ohos/webrtc';

const L: Logger = Logger.module('WebRTCMediaSession');

/**
 * @ohos/webrtc 包 ArkTS 类型导出不完整 (native 值类型缺失), 本地声明轻量接口,
 * 用类型断言访问 native 对象 (避免 any, 满足 ArkTS 严格模式)。
 */
interface WRTCPeerConnection {
  /** 连接状态 (R49 F42: webrtc.d.ts:321 只读属性, onconnectionstatechange 回调内读取;
   *  'new'|'connecting'|'connected'|'disconnected'|'failed'|'closed') */
  readonly connectionState?: string;
  addTrack(track: object, stream: object): void;
  createOffer(options?: object): Promise<object>;
  createAnswer(): Promise<object>;
  setLocalDescription(desc: object): Promise<void>;
  setRemoteDescription(desc: object): Promise<void>;
  addIceCandidate(cand: object): Promise<void>;
  getSenders(): WRTCRtpSenderLike[];
  ontrack: ((event: object) => void) | undefined;
  onicecandidate: ((event: object) => void) | undefined;
  /** 连接状态变化回调 (R49 F42: webrtc.d.ts:336 声明存在, 断线/恢复监测用) */
  onconnectionstatechange: ((event: object) => void) | undefined;
  /** ICE restart (R49 F42: webrtc.d.ts:352 声明存在; native 是否真实派发 negotiationneeded
   *  未实证 — 本会话不依赖该事件, 用 createOffer({iceRestart:true}) 显式重协商) */
  restartIce(): void;
  close(): void;
}
interface WMediaStream {
  getAudioTracks(): WMediaStreamTrack[];
  getVideoTracks(): WMediaStreamTrack[];
  // FIX-B4: 切换摄像头换轨用 (d.ts:812-822 MediaStream.addTrack/removeTrack —
  // 本地流保持单一轨源, stop() 统一释放, 防换轨后新旧轨脱管)
  addTrack(track: WMediaStreamTrack): void;
  removeTrack(track: WMediaStreamTrack): void;
}
export interface WMediaStreamTrack {
  kind: string;
  enabled: boolean;
  stop(): void;
}
/** 本地 RTCRtpSender 轻量接口 (FIX-B4: 切换摄像头 replaceTrack 换发送轨用, webrtc.d.ts:452-462) */
interface WRTCRtpSenderLike {
  track: WMediaStreamTrack | null;
  replaceTrack(withTrack: WMediaStreamTrack | null): Promise<void>;
}
interface WMediaDevices {
  getUserMedia(constraints: object): Promise<WMediaStream>;
}
/** native 模块导出对象 (libohos_webrtc.so 注册的构造器; ArkTS 禁构造器签名, 用对象索引) */
interface WWebRtcModule {
  RTCPeerConnection: object;
  MediaDevices: object;
  PeerConnectionFactory: object;
  AudioDeviceModule: object;
  // 视频硬编/硬解工厂 (webrtc.d.ts: PeerConnectionFactoryOptions.videoEncoderFactory/videoDecoderFactory)
  HardwareVideoEncoderFactory: object;
  HardwareVideoDecoderFactory: object;
}

/**
 * ============================================================================
 * 通话控制器 — TDLib 信令状态机 + WebRTC 媒体管线
 *
 * 架构 (参照 C1 调研报告方案 A: @ohos/webrtc + TDLib 信令):
 *   TDLib createCall/acceptCall/discardCall (信令)
 *           ↓ updateCall 事件 (state 流转: pending → exchangingKeys → ready → discarded)
 *   CallController 状态机 (本文件)
 *           ↓
 *   @ohos/webrtc RTPPeerConnection (媒体协商 + SRTP, 包内 libohos_webrtc.so)
 *           ↓
 *   AudioCapturer/Renderer (音频采集/播放) — 语音; 视频走 Camera Kit (C3)
 *
 * ⚠️ 互操作风险 (重要, 诚实标注):
 *   TDLib 与真实 Telegram 客户端 (tdesktop/Android, 用 tgcalls) 之间的通话信令
 *   是 tgcalls 自定义二进制格式 (updateNewCallSignalingData), 且 callStateReady
 *   的 config/encryption_key 为 tgcalls 级密钥协商。@ohos/webrtc 是标准 WebRTC
 *   (SDP/ICE), 与 tgcalls 协议不直接互通。因此:
 *   - 同端联调 (两个本应用互呼): 媒体链路可用 (标准 WebRTC)
 *   - 视频: 仅同端联调, 跨端受 tgcalls 协议限制 (与语音同链路: 标准 WebRTC 视频轨)
 *   - 与真实 Telegram 用户互通: 需 tgcalls 级协议兼容 (方案 B 自编译 tgcalls),
 *     本文件信令/状态机/UI 已就绪, 媒体层替换为 tgcalls NAPI 即可
 *   本文件交付: 完整链路骨架 + 状态流转 + UI 驱动, 媒体层用 @ohos/webrtc 做
 *   标准 WebRTC 管线, 并留 tgcalls 替换点 (MediaSession 接口)。
 *
 * 状态机 (对齐 td_api CallState):
 *   idle → calling(呼出 pending) | incoming(来电) → connecting(exchangingKeys)
 *        → talking(ready) → ended(discarded/error)
 *   UI 订阅 via setListener; 来电经 Notifier 通知 + 应用内横幅。
 * ============================================================================
 */

/** 媒体会话抽象 (tgcalls 替换点: 实现 MediaSession 即换引擎) */
export interface MediaSession {
  /** 建立媒体会话 (标准 WebRTC: 采集+PeerConnection; tgcalls: 初始化引擎) */
  start(config: Record<string, Object>): Promise<void>;
  /** 传入对端信令 (SDP/ICE 或 tgcalls 二进制) */
  handleSignalingData(data: string): Promise<void>;
  /** 本地信令发出回调 (由 CallController 注入 → sendCallSignalingData) */
  emitSignaling: (data: string) => void;
  /** 远端视频轨回调 (视频通话; 由 CallController 注入缓存 → getRemoteVideoTrack 暴露给 CallScreen 渲染) */
  onRemoteVideoTrack?: (track: WMediaStreamTrack) => void;
  /** 本地视频轨回调 (FIX-B4: 视频通话; 采集完成/切换摄像头后上抛, CallController 缓存 →
   *  getLocalVideoTrack 暴露给 CallScreen 本地预览渲染) */
  onLocalVideoTrack?: (track: WMediaStreamTrack) => void;
  /** 视频降级事件回调 (R30-FIX-W4: 相机权限被拒等 → 媒体层静默降级纯语音 (startAudioOnly)
   *  时触发, 由 CallController 注入 → 回流 info.isVideo/mediaCfg 使 UI 文案/画面判定跟随;
   *  无回调 = 降级对上层不可见) */
  onVideoDropped?: () => void;
  /** 媒体连接断开回调 (R49 F42: connectionState 进入 disconnected/failed 时触发, 由
   *  CallController 注入 → 提示「网络已断开」; 与 NetMonitor 断网事件双通道, ICE 层自感知
   *  不依赖网络层事件) */
  onMediaDisconnected?: () => void;
  /** 媒体连接恢复回调 (R49 F42: connectionState 回到 connected 时触发, 由 CallController
   *  注入 → 清除断线提示; ICE 自愈或 restartIce 重协商成功均可达) */
  onMediaReconnected?: () => void;
  /** ICE restart 重协商 (R49 F42: 网络恢复后尝试重发 offer (iceRestart:true), 走现有
   *  信令通道; 返回 false = 媒体未就绪/API 不可用, 由调用方提示重呼) */
  restartIce(): Promise<boolean>;
  /** 切换摄像头 (FIX-B4: 视频通话; 前/后摄翻转, 失败抛错由调用方降级提示) */
  switchCamera(): Promise<void>;
  /** 会话代际 (B03): CallController 在 callStateReady/通话终结时同步; start() 入口取快照,
   *  getUserMedia await 返回后凭快照比对识别自己被挂断/新通话取代 — 陈旧 start 不得
   *  写 this.localStream/this.pc (防旧轨串入新通话) */
  gen: number;
  /** 静音/取消静音麦克风 */
  setMuted(muted: boolean): void;
  /** 本地摄像头开关 (F44/Q1-4: enabled=false 停发本地视频帧 — 发送轨 enabled=false,
   *  对端画面冻结, 本地预览同步隐藏; 轨道保留不销毁, 重开瞬时恢复; 接收不受影响;
   *  无视频轨时静默空操作) */
  setVideoEnabled(enabled: boolean): void;
  /** 背景虚化开关 (R54 F06): 帧级处理钩子接入前仅存状态不生效 (诚实降级, 见
   *  WebRTCMediaSession 实现注释与 VideoEffects.isCallStreamBlurSupported 门控) —
   *  tgcalls/自研传输 (本接口替换点) 落地视频帧处理器时由此消费状态 */
  setBackgroundBlur(enabled: boolean): void;
  /** 挂断/释放媒体资源 */
  stop(): Promise<void>;
}
/** 本地 ICE Server 字面量接口 (ArkTS 对象字面量须显式接口) */
interface RTCIceServerLike {
  urls: string[];
  username?: string;
  credential?: string;
}
/** 本地 getUserMedia 约束字面量接口 (audio: FIX-B4 切换摄像头时 false — 只重采集视频轨) */
interface UserMediaConstraintsLike {
  audio: object | boolean;
  video: object | boolean;
}
/** 本地视频采集约束字面量接口 (720p@30fps; 相机不支持的参数由 SDK user_media 模块按分辨率筛选;
 *  facingMode: FIX-B4 切换摄像头用 'user'(前置)/'environment'(后置), webrtc.d.ts:692) */
interface VideoConstraintsLike {
  width: number;
  height: number;
  frameRate: number;
  facingMode?: string;
}
/** 本地音频处理约束字面量接口 */
interface AudioConstraintsLike {
  echoCancellation: boolean;
  noiseSuppression: boolean;
  autoGainControl: boolean;
}
/** 本地 PeerConnection 配置字面量接口 */
interface RTCConfigurationLike {
  iceServers: RTCIceServerLike[];
}
/** 本地 createOffer 选项字面量接口 (R49 F42: ICE restart 用 iceRestart:true,
 *  webrtc.d.ts:304-306 RTCOfferOptions 声明存在) */
interface RTCOfferOptionsLike {
  iceRestart: boolean;
}

/**
 * ArkTS 安全动态构造工厂: native 模块的构造器是运行时值 (类型 object),
 * ArkTS 禁 `new (x)=>T` 签名, 用 apply 语义经 Function.prototype 调用。
 */
class NativeCtor<T> {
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
 * 标准 WebRTC 媒体会话 (@ohos/webrtc 实现)。
 * 使用 PeerConnectionFactory + AudioDeviceModule 确保远端音频播放。
 * AudioDeviceModule 内部管理 AudioRenderer (语音通话场景), ontrack 收到远端音轨后自动渲染。
 * 用于同端联调与媒体管线验证; 跨端互通需替换为 tgcalls 实现 (见类头注释)。
 */
export class WebRTCMediaSession implements MediaSession {
  private pc: WRTCPeerConnection | undefined = undefined;
  private localStream: WMediaStream | undefined = undefined;
  private muted: boolean = false;
  /** 本地摄像头开关状态 (F44/Q1-4: false = 发送轨 enabled=false 停发, 本地预览同步隐藏;
   *  切换摄像头换轨后按此状态应用新轨, 防已关闭的摄像头被新采集轨悄悄重开) */
  private videoEnabled: boolean = true;
  /** 背景虚化状态 (R54 F06): 帧级处理钩子未接入前仅存值不生效 — 与 audio_processing
   *  死通道不同, 本状态有明确消费点 (帧处理器接线位, 见 setBackgroundBlur 注释),
   *  门控/评估见 VideoEffects (commons/core/system/VideoEffects.ets) */
  private backgroundBlur: boolean = false;
  /** 远端视频轨回调 (CallController 注入 → 缓存后经 getRemoteVideoTrack 暴露; 视频通话才触发) */
  onRemoteVideoTrack: ((track: WMediaStreamTrack) => void) | undefined = undefined;
  /** 本地视频轨回调 (FIX-B4: CallController 注入 → 缓存后经 getLocalVideoTrack 暴露;
   *  采集完成/切换摄像头后触发, CallScreen 本地预览渲染用) */
  onLocalVideoTrack: ((track: WMediaStreamTrack) => void) | undefined = undefined;
  /** 视频降级事件回调 (R30-FIX-W4: startAudioOnly 静默降级时触发; CallController 注入后
   *  同步 info.isVideo 并广播, CallScreen 经 listener 重算 mediaVideoOn → 文案取消视频标记) */
  onVideoDropped: (() => void) | undefined = undefined;
  /** 媒体连接断开回调 (R49 F42: 见 MediaSession 接口注释; CallController 注入) */
  onMediaDisconnected: (() => void) | undefined = undefined;
  /** 媒体连接恢复回调 (R49 F42: 见 MediaSession 接口注释; CallController 注入) */
  onMediaReconnected: (() => void) | undefined = undefined;
  /** 媒体连接断开标记 (R49 F42: 状态防抖 — 连续 disconnected/failed 抖动只上抛一次断线,
   *  恢复 connected 时复位并上抛恢复; stop() 一并复位防残留跨通话) */
  private mediaDisconnected: boolean = false;
  /** 当前采集 facingMode ('user' 前置 / 'environment' 后置; FIX-B4 切换摄像头翻转) */
  private facingMode: string = 'user';
  /** 会话代际 (B03): CallController 在 callStateReady/通话终结时同步; start() 入口取快照,
   *  getUserMedia await 返回后比对 — 不等则本 start 已被取代, 丢弃刚采集的轨 (防陈旧流串台) */
  gen: number = 0;
  /** start() 完成前到达的对端信令缓存 (pc 未建时 handleSignalingData 直接丢弃 →
   *  来电方 getUserMedia await 期间对端 offer 早到即丢失, 永不 createAnswer,
   *  通话卡在 connecting 无声; pc 建立后按序重放, 见 startWithVideo 尾部) */
  private pendingSignals: string[] = [];
  /** 信令缓存上限 (防异常对端刷爆内存; 正常协商信令量级 ≤ 数十条) */
  private static readonly MAX_PENDING_SIGNALS: number = 32;
  // native 模块对象惰性加载: 顶层字段初始化无法 try/catch, 低版本/模拟器 (native 库缺失)
  // 上 `webrtc as WWebRtcModule` 求值可能抛错 → 移入 ensureMod() 内 try/catch, 首次 start() 才加载
  private mod: WWebRtcModule | undefined = undefined;

  /** 惰性加载 @ohos/webrtc 模块对象 (native 库缺失时返回 undefined, 由调用方 catch 降级) */
  private ensureMod(): WWebRtcModule | undefined {
    if (this.mod === undefined) {
      try {
        this.mod = webrtc as WWebRtcModule;
      } catch (e) {
        L.warn('Call: webrtc 模块加载失败 %{public}s', JSON.stringify(e));
        return undefined;
      }
    }
    return this.mod;
  }

  async start(config: Record<string, Object>): Promise<void> {
    // B03 在途代际快照: 本 start 启动时所属会话代际 — 相机权限 await / getUserMedia await
    // 期间本通话可能已挂断或新通话已接管 (CallController 递增 this.gen), await 返回后
    // 凭快照比对识别自己被取代 (见 startWithVideo), 防陈旧流写入当前会话媒体
    const gen: number = this.gen;
    // 视频通话标记: 决定是否采集视频轨/挂硬件编解码工厂
    const isVideo: boolean = (config['is_video'] as boolean) === true;
    if (isVideo) {
      // 相机权限前置校验: 被拒不中止通话 — 降级为纯语音续链 (R-11 回归修复: 原 throw 在
      // ADM/音频轨创建之前, 被拒即整条媒体链路失败 → 通话无声; 降级后跳过视频约束/编解码工厂/视频轨)
      const granted: boolean = await PermissionManager.getInstance().requestCamera();
      if (!granted) {
        L.warn('Call: 相机权限被拒, 降级为纯语音通话');
        // R30-FIX-W4: 降级事件回流 — 通知控制器同步 info.isVideo=false 并广播, CallScreen
        // 状态文案「📹 视频通话中」随降级取消视频标记 (R28-N4 仅覆盖信令终值修正场景;
        // 本地权限降级媒体层静默无回调 → info.isVideo 仍为信令层 true, 文案残留视频标记)
        if (this.onVideoDropped) {
          this.onVideoDropped();
        }
        return this.startAudioOnly(config, gen);
      }
    }
    await this.startWithVideo(config, isVideo, gen);
  }

  /** 纯语音媒体链路 (相机权限被拒时的降级路径; 与视频链路共用 ADM/PC/音频轨创建) */
  private async startAudioOnly(config: Record<string, Object>, gen: number): Promise<void> {
    // ArkTS 禁对象展开: 显式构造降级配置 (仅翻转 is_video, 其余字段原样透传)
    const cfg: Record<string, Object> = {
      'servers': config['servers'] ?? [],
      'is_offer': config['is_offer'] === true,
      'is_video': false,
      'audio_processing': config['audio_processing'] !== false,
    };
    await this.startWithVideo(cfg, false, gen);
  }

  /** 标准媒体链路 (isVideo=true 时含相机采集/硬件编解码工厂/视频轨) */
  private async startWithVideo(config: Record<string, Object>, isVideo: boolean, gen: number): Promise<void> {
    const mod: WWebRtcModule | undefined = this.ensureMod();
    if (!mod) {
      // native 模块不可用 (x86_64 模拟器等) → 抛错由 CallController 的 catch 降级处理
      // 【R42 A12 决策: 异常契约串不资源化】异常文本不进 UI — CallController:642 catch 仅
      // L.warn + 固定 rs('call_media_silent') 降级 (R41 A16 ③类判定, 登记豁免)
      throw new Error('webrtc native 模块不可用');
    }
    // 使用 PeerConnectionFactory + AudioDeviceModule
    // AudioDeviceModule 配置为 VOICE_COMMUNICATION 场景 (内置 AEC/NS/AGC + AudioRenderer)
    // P2-2 (清单 14.4「噪音消除」): 3A (回音消除/降噪/自动增益) 处理开关 — 默认开启
    // (现状不变), 经 config['audio_processing'] 可关: CallScreen 降噪开关 → CallController
    // 透传 (UI 接线为跨文件项, 本文件提供数据通路); 关闭后 3A 全停 (VOICE_COMMUNICATION
    // 管线整体, ADM 硬件开关与 getUserMedia 约束同步), 佩戴耳机场景可减少语音失真
    const audioProcessing: boolean = (config['audio_processing'] as boolean) !== false;
    const admCtor = new NativeCtor<object>(mod.AudioDeviceModule);
    const admOptions: Record<string, Object> = {
      'audioSource': 7,           // SOURCE_TYPE_VOICE_COMMUNICATION
      'rendererUsage': 6,         // STREAM_USAGE_VOICE_COMMUNICATION
      'useHardwareAcousticEchoCanceler': audioProcessing,
      'useHardwareNoiseSuppressor': audioProcessing,
      'useLowLatency': true,
    };
    const adm = admCtor.create(admOptions);
    const factoryCtor = new NativeCtor<object>(mod.PeerConnectionFactory);
    // 视频通话: 显式传入硬件编解码工厂 (H.264 硬编/硬解, 软编由 SDK 内部兜底)。
    // 需真机验证: rc2 包 (thirdparty/@ohos_webrtc) 默认工厂是否已启用硬件编解码 —
    // 若默认即硬件则可不传 (options 见 webrtc.d.ts PeerConnectionFactoryOptions)
    const factoryOptions: Record<string, Object> = { 'adm': adm };
    if (isVideo) {
      const hwEncCtor = new NativeCtor<object>(mod.HardwareVideoEncoderFactory);
      const hwDecCtor = new NativeCtor<object>(mod.HardwareVideoDecoderFactory);
      factoryOptions['videoEncoderFactory'] = hwEncCtor.create(undefined);
      factoryOptions['videoDecoderFactory'] = hwDecCtor.create(undefined);
    }
    const factory = factoryCtor.create(factoryOptions);

    // ICE 服务器配置
    const iceServers: RTCIceServerLike[] = [];
    const servers = config['servers'] as Record<string, Object>[] | undefined;
    if (servers) {
      for (const s of servers) {
        // TDLib callServer.type 分两类 (td_api.tl:6912/:6919):
        // callServerTypeWebrtc (username/password/supports_stun/supports_turn, 标准
        // STUN/TURN 中继) 与 callServerTypeTelegramReflector (tgcalls 私有 reflector
        // 协议, 标准 WebRTC 无法使用 — 跳过, 属 tgcalls 替换点技术债, 见类头互操作注释)
        const type = s['type'] as Record<string, Object> | undefined;
        if (type && type['@type'] === 'callServerTypeTelegramReflector') {
          continue;
        }
        // P1-1: 按 supports_stun/supports_turn 标志生成对应协议 URL — 真实 TURN 中继
        // 须用 turn: 前缀且带凭据; 一律硬编码 stun: 会把 TURN 中继当 STUN 用, 跨 NAT/
        // 防火墙通话媒体必然不通 (同端局域网联调恰好绕开此缺陷, 未暴露)
        const urls: string[] = [];
        if (type && (type['supports_turn'] as boolean) === true) {
          urls.push('turn:' + (s['ip_address'] as string) + ':' + String(s['port']));
        }
        // supports_stun 缺失时按旧行为默认补 stun (防御: type 字段异常不丢服务器)
        if (!type || (type['supports_stun'] as boolean) !== false) {
          urls.push('stun:' + (s['ip_address'] as string) + ':' + String(s['port']));
        }
        if (urls.length === 0) {
          continue;
        }
        iceServers.push({
          urls: urls,
          // username/password 仅 callServerTypeWebrtc 携带 (STUN 无需凭据, TURN 用)
          username: type ? (type['username'] as string) : undefined,
          credential: type ? (type['password'] as string) : undefined,
        } as RTCIceServerLike);
      }
    }
    // 通过 Factory 创建 PeerConnection (携带 AudioDeviceModule)
    const pcCfg: RTCConfigurationLike = { iceServers: iceServers };
    // eslint-disable-next-line @typescript-eslint/no-unsafe-call, @typescript-eslint/no-unsafe-return
    const createPcFn = (factory as Record<string, Object>)['createPeerConnection'] as Function;
    // RB-3 回归修复: pc 先存局部变量, gen 校验通过后才赋 this.pc — 原 :294 在 getUserMedia
    // await 之前写入 this.pc, 相机权限 await 期间挂断/新通话接管时, 陈旧 start 恢复后覆盖
    // 新会话的 this.pc (新会话绑定陈旧 pc + 真 pc 无 close 泄漏), 与下方代际校验注释契约矛盾
    const newPc: WRTCPeerConnection = createPcFn(pcCfg) as WRTCPeerConnection;

    // 采集麦克风 + (视频通话时) 摄像头 (MediaDevices 实例方法 getUserMedia)
    const dev = new NativeCtor<WMediaDevices>(mod.MediaDevices);
    const devInst: WMediaDevices = dev.create(undefined);
    const audioCfg: AudioConstraintsLike = {
      echoCancellation: audioProcessing,
      noiseSuppression: audioProcessing,
      autoGainControl: audioProcessing,
    };
    // 视频通话才请求视频轨 (相机权限已在上方前置校验); 语音通话 video: false 不进相机
    const videoCfg: VideoConstraintsLike = { width: 1280, height: 720, frameRate: 30 };
    const constraints: UserMediaConstraintsLike = {
      audio: audioCfg as object,
      video: isVideo ? (videoCfg as object) : false,
    };
    const stream: WMediaStream = await devInst.getUserMedia(constraints as object);
    // B03 在途代际校验: await 期间本通话已结束 (挂断/远端结束 → CallController 递增 gen)
    // 或新通话已接管 (新 callStateReady 递增) → 本 start 为在途残留, 立即释放刚采集的
    // 轨并返回, 不写 this.localStream / this.pc.addTrack — 否则陈旧流会覆盖新会话的
    // localStream (旧摄像头/麦克风常亮), 或把上一通的轨 addTrack 进新通话的 pc (串台)
    if (gen !== this.gen) {
      for (const t of stream.getAudioTracks()) {
        t.stop();
      }
      for (const t of stream.getVideoTracks()) {
        t.stop();
      }
      // 校验未通过: newPc 无人接管, 立即关闭防 PeerConnection 泄漏 (同步段, 无在途)
      newPc.close();
      this.pendingSignals = [];   // 本会话已被取代/终结: 旧信令缓存一并作废 (防污染新会话)
      L.info('Call: start 在途代际失效, 已释放采集轨');
      return;
    }
    this.pc = newPc;
    this.localStream = stream;
    // R49 F42: 连接状态监测 — 断线 (disconnected/failed) → onMediaDisconnected (CallController
    // 提示「网络已断开」); 恢复 (connected) → onMediaReconnected (清除提示)。闭包捕获 newPc
    // (局部快照, stop 后仍有效, close 后状态为 'closed' 不会误触发); 防抖: 状态抖动只上抛
    // 一次变化。ICE restart 重协商不在此自动触发 — 由 CallController 在网络恢复事件中驱动
    // (防 ICE 抖动风暴; restartIce 发起后连接恢复时本回调同样会收到 connected → 清提示)
    newPc.onconnectionstatechange = () => {
      const st: string = newPc.connectionState ?? '';
      if ((st === 'disconnected' || st === 'failed') && !this.mediaDisconnected) {
        this.mediaDisconnected = true;
        if (this.onMediaDisconnected) {
          this.onMediaDisconnected();
        }
      } else if (st === 'connected' && this.mediaDisconnected) {
        this.mediaDisconnected = false;
        if (this.onMediaReconnected) {
          this.onMediaReconnected();
        }
      }
    };
    const tracks: WMediaStreamTrack[] = stream.getAudioTracks();
    if (tracks.length > 0 && this.pc) {
      this.pc.addTrack(tracks[0], stream);
    }
    // 本地视频轨 → PeerConnection (远端经 ontrack 收到; 本地预览由 CallScreen 自行渲染)
    const vTracks: WMediaStreamTrack[] = stream.getVideoTracks();
    if (isVideo && vTracks.length > 0 && this.pc) {
      this.pc.addTrack(vTracks[0], stream);
      // FIX-B4: 本地预览轨上抛 (CallController 缓存 → CallScreen localVideoCtl 渲染;
      // 采集完成即上抛, surface 就绪与否由 CallScreen 侧缓存汇合, 时序无关)
      if (this.onLocalVideoTrack) {
        this.onLocalVideoTrack(vTracks[0]);
      }
    }
    // 远端轨: 音频 → AudioDeviceModule 自动渲染 (VOICE_COMMUNICATION 场景);
    // 视频 → 上抛 onRemoteVideoTrack (CallController 缓存, F17b 契约: CallScreen 经
    // getRemoteVideoTrack 获取后交给 NativeVideoRenderer 渲染)
    this.pc.ontrack = (event: object) => {
      try {
        const e = event as Record<string, Object>;
        const track = e['track'] as WMediaStreamTrack | undefined;
        if (track !== undefined) {
          if (track.kind === 'video') {
            if (this.onRemoteVideoTrack) {
              this.onRemoteVideoTrack(track);
            }
          } else {
            L.info('Call: onTrack remote audio auto-rendered by AudioDeviceModule');
          }
        }
      } catch (err) {
        // 轨道解析失败忽略 (不影响其余信令处理)
      }
    };
    // ICE 候选收集 → 经 TDLib 信令通道发给对端
    this.pc.onicecandidate = (event: object) => {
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
    // 发起方自动生成 offer (is_offer 由 CallController 传入)
    if ((config['is_offer'] as boolean) === true) {
      const offer = await this.pc.createOffer();
      await this.pc.setLocalDescription(offer);
      this.emitSignaling(JSON.stringify(offer));
    }
    // 重放 start 完成前缓存的对端信令 (pc 已建立; 来电方此前的 offer/ICE 在此补协商)。
    // 顺序处理, 单条失败忽略不阻断后续 (candidate 早于 offer 时 addIceCandidate 会报错,
    // 由 handleSignalingData 内部 try/catch 消化)
    if (this.pendingSignals.length > 0) {
      const buffered: string[] = this.pendingSignals;
      this.pendingSignals = [];
      for (const sig of buffered) {
        try {
          await this.handleSignalingData(sig);
        } catch (e) {
          L.warn('Call: 缓存信令重放失败 %{public}s', JSON.stringify(e));
        }
      }
    }
  }

  async handleSignalingData(data: string): Promise<void> {
    if (!this.pc) {
      // start() 完成前 (来电方 getUserMedia await 期间) 对端 offer/ICE 已到达:
      // 直接丢弃 → 协商失败 (来电方永不 createAnswer, 通话卡在 connecting 无声)。
      // 缓存到 pc 建立后按序重放 (startWithVideo 尾部); 上限防异常对端刷爆内存
      if (this.pendingSignals.length < WebRTCMediaSession.MAX_PENDING_SIGNALS) {
        this.pendingSignals.push(data);
      }
      return;
    }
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
      L.warn('Call: handleSignalingData 失败 %{public}s', JSON.stringify(e));
    }
  }

  /**
   * R49 F42: ICE restart 重协商 — 网络恢复后重发 offer (iceRestart:true) 走现有信令通道
   * (对端 handleSignalingData offer 分支 → answer → 本地 setRemoteDescription 完成重启;
   * candidate 流由 onicecandidate 继续收集)。显式 createOffer({iceRestart:true}) 为 W3C
   * 等价语义 (webrtc.d.ts:344/:304), 自包含不依赖 native 是否派发 onnegotiationneeded。
   * 返回 false = 媒体未就绪/pc 已关/API 不支持 — 由 CallController 提示用户重呼。
   * 标【真机】: native createOffer 是否支持 iceRestart 选项, 不支持时走 false 降级提示
   */
  async restartIce(): Promise<boolean> {
    const pc: WRTCPeerConnection | undefined = this.pc;
    if (!pc || pc.connectionState === 'closed') {
      return false;
    }
    try {
      const offerOpts: RTCOfferOptionsLike = { iceRestart: true };
      const offer = await pc.createOffer(offerOpts as object);
      await pc.setLocalDescription(offer);
      this.emitSignaling(JSON.stringify(offer));
      return true;
    } catch (e) {
      L.warn('Call: ICE restart 失败 %{public}s', JSON.stringify(e));
      return false;
    }
  }

  /**
   * FIX-B4: 切换摄像头 — 重采集翻转 facingMode (user ↔ environment) 并 replaceTrack 换轨。
   * 依赖 @ohos/webrtc d.ts 声明的 MediaTrackConstraints.facingMode (webrtc.d.ts:692),
   * native 相机模块是否真正按 facingMode 选摄由真机验证; 不支持的设备 getUserMedia
   * 抛错/返回同摄 → 上层 (CallScreen) 降级 toast 提示, 通话媒体不受影响。
   * 只重采集视频轨 (audio:false) — 避免二次采集麦克风造成双路音频/回声处理冲突。
   */
  async switchCamera(): Promise<void> {
    if (!this.pc || !this.localStream) {
      throw new Error('media not ready');
    }
    const mod: WWebRtcModule | undefined = this.ensureMod();
    if (!mod) {
      // 【R42 A12 决策: 异常契约串不资源化】异常文本不进 UI — CallController.switchCamera
      // 透传, CallScreen:345 catch 固定 toast rs('call_switch_camera_failed') 降级
      // (R41 A16 ③类判定, 登记豁免)
      throw new Error('webrtc native 模块不可用');
    }
    // pc 快照: await 采集期间挂断/新通话接管会重赋 this.pc, 凭快照比对识别陈旧切换
    const pc: WRTCPeerConnection = this.pc;
    // 找视频发送者 (sender.track.kind === 'video'); 无视频轨 (语音通话误入) 直接拒绝
    let videoSender: WRTCRtpSenderLike | undefined = undefined;
    for (const s of pc.getSenders()) {
      if (s.track !== null && s.track.kind === 'video') {
        videoSender = s;
        break;
      }
    }
    if (videoSender === undefined) {
      throw new Error('no video sender');
    }
    const next: string = this.facingMode === 'user' ? 'environment' : 'user';
    const videoCfg: VideoConstraintsLike = { width: 1280, height: 720, frameRate: 30, facingMode: next };
    const dev = new NativeCtor<WMediaDevices>(mod.MediaDevices);
    const devInst: WMediaDevices = dev.create(undefined);
    const constraints: UserMediaConstraintsLike = { audio: false, video: videoCfg as object };
    let stream: WMediaStream;
    try {
      stream = await devInst.getUserMedia(constraints as object);
    } catch (e) {
      // 切换失败 (facingMode 不受支持/相机被占): 原摄轨保持不动, 抛错由上层降级提示
      L.warn('Call: 切换摄像头失败 %{public}s', JSON.stringify(e));
      throw new Error('switch camera failed');
    }
    const vTracks: WMediaStreamTrack[] = stream.getVideoTracks();
    if (vTracks.length === 0) {
      throw new Error('no video track after switch');
    }
    const newTrack: WMediaStreamTrack = vTracks[0];
    // B03 竞态守卫: await 期间通话已挂断/新通话已接管 (stop() 清 pc/localStream 或
    // startWithVideo 重赋) → 释放刚采集的轨并拒绝, 防旧轨写入新会话 (同 startWithVideo 代际语义)
    if (pc !== this.pc || !this.localStream) {
      newTrack.stop();
      throw new Error('media released during switch');
    }
    // 换轨顺序: 先入本地流 (挂断竞态下 stop() 能覆盖新轨, 防切摄后立即挂断摄像头常亮)
    // → replaceTrack 换发送轨 (同编解码, libwebrtc 内部换源, 无需重协商) → 停旧轨移除
    this.localStream.addTrack(newTrack);
    await videoSender.replaceTrack(newTrack);
    // F44/Q1-4: 应用当前视频开关状态 — 新采集轨 enabled 默认 true, 摄像头已关闭时
    // 换轨不得悄悄重开 (对端/本地预览状态与开关按钮保持联动)
    newTrack.enabled = this.videoEnabled;
    for (const t of this.localStream.getVideoTracks()) {
      if (t !== newTrack) {
        t.stop();
        this.localStream.removeTrack(t);
      }
    }
    this.facingMode = next;
    // 本地预览更新 (CallScreen 经 CallController.localVideoTrackHandler 收到新轨重投喂)
    if (this.onLocalVideoTrack) {
      this.onLocalVideoTrack(newTrack);
    }
  }

  /** 信令发出回调 (由 CallController 注入 → sendCallSignalingData) */
  emitSignaling: (data: string) => void = () => {};

  setMuted(muted: boolean): void {
    this.muted = muted;
    if (this.localStream) {
      for (const t of this.localStream.getAudioTracks()) {
        t.enabled = !muted;
      }
    }
  }

  /**
   * F44/Q1-4: 本地摄像头开关 — 发送轨 enabled=false 停发视频帧 (libwebrtc 标准语义,
   * d.ts:794 MediaStreamTrack.enabled 可写实测), 对端画面冻结/黑屏; 轨道保留不销毁
   * (重开瞬时恢复, 无需重启采集); 接收侧不受影响 (远端画面保持); 本地预览轨同步
   * (CallScreen 本地小窗随开关隐藏); 无视频轨 (语音通话) 静默空操作。
   */
  setVideoEnabled(enabled: boolean): void {
    this.videoEnabled = enabled;
    if (!this.pc || !this.localStream) return;
    // 发送轨 enabled 控制 (RTCRtpSender.track 与采集轨同一对象, d.ts:791-794)
    for (const s of this.pc.getSenders()) {
      if (s.track !== null && s.track.kind === 'video') {
        s.track.enabled = enabled;
        break;
      }
    }
    // 本地预览轨同步 (本地小窗随发送开关隐藏/恢复)
    for (const t of this.localStream.getVideoTracks()) {
      t.enabled = enabled;
    }
  }

  /**
   * R54 F06: 背景虚化开关 — 帧级处理钩子接入前为诚实空操作 (存状态 + 日志, 不伪装生效)。
   * 评估结论 (详表见 docs/audit/r53/fix/status-F06.md): @ohos/webrtc 无视频帧级处理钩子
   * (webrtc.d.ts VideoSource 仅 oncapturerstarted/oncapturerstopped, :785-788; getUserMedia
   * 相机采集在 native 内部完成, 无帧回调/帧注入 API) → 逐帧「抠人+背景虚化」对发送流不可达;
   * CallScreen 虚化按钮随 VideoEffects.isCallStreamBlurSupported() 门控隐藏。
   * 消费点预留: 本状态字段在 tgcalls/自研传输 (MediaSession 替换点, 类头注释) 落地视频
   * 帧处理器时读取, 配合 VideoEffects.blurBackground 静态图管线逐帧复用 (真机性能评估项)。
   */
  setBackgroundBlur(enabled: boolean): void {
    this.backgroundBlur = enabled;
    L.info('Call: setBackgroundBlur(%{public}s) — 帧级处理钩子未接入, 仅存状态不生效 (F06 降级)',
      String(enabled));
  }

  async stop(): Promise<void> {
    this.pendingSignals = [];   // 会话结束: 缓存信令作废 (防重放进下一通)
    // F44/Q1-4: 摄像头开关状态复位 — 下一通话默认开启 (新采集轨 enabled 默认 true 一致)
    this.videoEnabled = true;
    // R49 F42: 断线标记复位 (防残留跨通话, 下一通重新监测)
    this.mediaDisconnected = false;
    if (this.localStream) {
      for (const t of this.localStream.getAudioTracks()) {
        t.stop();
      }
      // 视频轨一并释放 (停掉相机采集, 否则挂断后摄像头常亮)
      for (const t of this.localStream.getVideoTracks()) {
        t.stop();
      }
      this.localStream = undefined;
    }
    if (this.pc) {
      this.pc.close();
      this.pc = undefined;
    }
  }
}

import { TDLibService } from '../network/TDLibService';
import { Notifier } from './Notifier';
import { AudioSession } from './AudioSession';
import { Haptics } from './Haptics';
import { PermissionManager } from './PermissionManager';
import { LiveViewService } from './LiveViewService';
import { NetMonitor } from './NetMonitor';
import { AppConfig } from '../service/AppConfig';
import { NotificationCenter, TGEvent } from '../service/NotificationCenter';
import { Logger } from './Logger';
import { util } from '@kit.ArkTS';
import { deviceInfo } from '@kit.BasicServicesKit';
// 视频轨类型 (libohos_webrtc.so 导出; 与 CallScreen 同源, 供 remoteVideoTrackHandler 公开契约)
import { MediaStreamTrack } from 'libohos_webrtc.so';
import { rs } from '../service/ResText';
// R37 FIX-18: 媒体会话 (MediaSession 接口 + WebRTCMediaSession 实现) 已拆分至
// WebRTCMediaSession.ets, 本文件 re-export MediaSession 保持外部 import 路径不变;
// WMediaStreamTrack 仅供本类公开回调契约类型标注
import { MediaSession, WebRTCMediaSession, WMediaStreamTrack } from './WebRTCMediaSession';
import { ScreenShareService } from './ScreenShareService';
export { MediaSession } from './WebRTCMediaSession';

const L: Logger = Logger.module('CallController');

/** 通话状态 (UI 展示 + 控制器流转) */
export enum CallPhase {
  Idle = 0,        // 空闲
  Calling = 1,     // 呼出中 (callStatePending, is_outgoing)
  Incoming = 2,    // 来电 (callStatePending, !is_outgoing)
  Connecting = 3,  // 密钥交换中 (callStateExchangingKeys)
  Talking = 4,     // 通话中 (callStateReady)
  Ended = 5,       // 已结束 (callStateDiscarded/Error)
}

/** 通话信息 (UI 渲染所需) */
export interface CallInfo {
  phase: CallPhase;
  peerId: number;
  peerName: string;
  isVideo: boolean;
  isOutgoing: boolean;
  /** 麦克风静音状态 (FIX-B4: setMuted 写入并 emit, 供所有 CallScreen 实例图标联动) */
  muted: boolean;
  /** 本地摄像头开关状态 (F44/Q1-4: setVideoEnabled 写入并 emit, 供所有 CallScreen
   *  实例图标/本地小窗联动; 默认 true = 开启) */
  videoEnabled: boolean;
  /** 屏幕共享开关状态 (R54 F04: setScreenSharingEnabled 写入并 emit; 能力门控见
   *  screenShareSupported — 当前恒 false, 按钮不渲染, 字段仅作 UI 契约预留) */
  screenSharing: boolean;
  /** R55 fix-39: 本地降噪开关状态 (T1-2: setAudioNoiseSuppression 写入并 emit, 供所有
   *  CallScreen 实例跨屏联动 — fix-40 契约字段名 noiseSuppressionOn; 初值 true,
   *  callStateReady 惰性读取持久化偏好后按实际状态修正同步) */
  noiseSuppressionOn: boolean;
  durationSec: number;
  errorText: string;
}

/** 通话状态监听 (CallScreen 订阅) */
export interface CallListener {
  onStateChange: (info: CallInfo) => void;
  /** 通话反应 (1:1, R54 F05): 仅本端乐观发出 → UI 浮层展示 (sendReaction 内广播)。
   *  对端信令回放不走本回调 — 经 TGEvent.CallReactionReceived 全局事件通道独占
   *  (R55 fix-39 方案①: 事件通道回放/listener 乐观发送各司其职, 无双通道竞争)。
   *  可选回调 — 旧监听未实现时静默跳过 (同 GroupCallListener.onMediaSpeakingChange 范式) */
  onReactionReceived?: (emoji: string) => void;
}

/** 待接来电令牌: 呼出 createCall await 期间到达的新来电 (防 callId 被覆盖孤儿化) */
interface PendingIncoming {
  id: number;
  peerId: number;
  isVideo: boolean;
}

/**
 * 信令文本 → base64 (TDLib sendCallSignalingData.data 为 bytes 类型,
 * JSON 接口要求 base64 字符串; 参照 PinCrypto/AppConfig 的 util.Base64Helper 用法)
 */
function encodeSignaling(text: string): string {
  try {
    // 官方语义: TextEncoder.encodeInto 字符串 → UTF-8 字节; Base64Helper
    // .encodeToStringSync 字节 → base64 串 (均同步调用, 成功无异常返回)
    const bytes: Uint8Array = new util.TextEncoder().encodeInto(text);
    return new util.Base64Helper().encodeToStringSync(bytes);
  } catch (e) {
    L.warn('Call: 信令 base64 编码失败 %{public}s', JSON.stringify(e));
    return '';
  }
}

/** 信令 base64 → UTF-8 文本 (updateNewCallSignalingData.data 为 base64 字符串) */
function decodeSignaling(b64: string): string {
  try {
    // 官方语义: Base64Helper.decodeSync 解码 base64 → 字节 (非法输入抛错);
    // TextDecoder.create('utf-8') 建解码器, decodeToString(bytes) 字节 → 字符串
    const bytes: Uint8Array = new util.Base64Helper().decodeSync(b64);
    return util.TextDecoder.create('utf-8').decodeToString(bytes);
  } catch (e) {
    L.warn('Call: 信令 base64 解码失败 %{public}s', JSON.stringify(e));
    return '';
  }
}

/**
 * 通话控制器单例: 订阅 TDLib updateCall/updateNewCallSignalingData,
 * 驱动状态机 + 媒体会话, 向 UI (CallScreen) 广播状态。
 */
export class CallController {
  private static instance: CallController;
  /** 状态监听栈 (后挂载者在栈顶; 见 setListener) */
  private listeners: CallListener[] = [];
  private updateCb: (update: Record<string, Object>) => void = () => {};
  private info: CallInfo = {
    phase: CallPhase.Idle, peerId: 0, peerName: '', isVideo: false,
    isOutgoing: false, muted: false, videoEnabled: true, screenSharing: false,
    noiseSuppressionOn: true, durationSec: 0, errorText: '',
  };
  private callId: number = 0;
  // 媒体会话惰性构造: 首次 startCall/accept (实际在 callStateReady 才真正启动) 时才 new,
  // 避免 getInstance() 即触发 @ohos/webrtc 模块求值 (x86_64 模拟器 native 库缺失崩溃)
  private media: MediaSession | undefined = undefined;
  private timer: number = -1;
  /** 呼叫/响铃超时计时器 (P2 14-call.md:72: 呼出无超时机制 — Calling/Incoming 60s 兜底) */
  private ringTimer: number = -1;
  /** 来电响铃/振动运行标志 (防重复启动; 接听/挂断/通话结束/响铃超时停止) */
  private ringing: boolean = false;
  private subscribed: boolean = false;
  /** 麦克风静音状态 (PiP 控件初值同步用) */
  private muted: boolean = false;
  /** 本地摄像头开关状态 (F44/Q1-4: CallScreen 按钮初值同步用; 跨通话残留复位同 muted) */
  private videoEnabled: boolean = true;
  /** R55 T1-2: 本地降噪开关状态 (默认 true = 对齐原硬编码 3A 全开; 持久化 key
   *  callAudioNoiseSuppression, 惰性读取见 loadNoiseSuppressionPref — AppConfig.init
   *  (EntryAbility:265) 先于本控制器订阅 (:371) 完成, 但单例构造可能更早,
   *  首次消费点再读防取到缺省值) */
  private audioNoiseSuppression: boolean = true;
  /** 降噪偏好是否已从 AppConfig 读取 (惰性一次, 防反复 getPreference) */
  private noiseSuppressionPrefLoaded: boolean = false;
  /** 通话中降噪约束重建进行中 (防连点并发重启媒体; 见 restartMediaForAudioProcessing) */
  private mediaRestarting: boolean = false;
  /** 最近一次收到的远端视频轨缓存 (视频通话; 通话结束时置空, CallScreen 经 getRemoteVideoTrack 读取) */
  private remoteVideoTrack: WMediaStreamTrack | undefined = undefined;
  /** 公开契约 (F17b): 媒体实际视频配置快照 (callStateReady 时由 handleUpdateCall 写入; undefined = 未就绪) */
  mediaCfg: Record<string, Object> | undefined = undefined;
  /** 公开契约 (F17b): 远端视频轨上抛回调 (媒体层 ontrack 收到视频轨时调用; CallScreen 注册后
   *  surface 就绪汇合渲染; null 不调用 — 轨释放由媒体层 stop 处理) */
  remoteVideoTrackHandler: ((track: MediaStreamTrack | null) => void) | undefined = undefined;
  /** 最近一次采集的本地视频轨缓存 (FIX-B4: 视频通话; 通话结束时置空, CallScreen 本地预览
   *  经 getLocalVideoTrack 读取) */
  private localVideoTrack: WMediaStreamTrack | undefined = undefined;
  /** 公开契约 (FIX-B4): 本地视频轨上抛回调 (媒体层采集完成/切换摄像头时调用; CallScreen
   *  注册后 surface 就绪汇合渲染本地预览; 语义/多实例注销机制同 remoteVideoTrackHandler) */
  localVideoTrackHandler: ((track: MediaStreamTrack | null) => void) | undefined = undefined;
  /** 最近已结束/丢弃的通话 id (防迟到 updateCall 回灌被当作新通话收养) */
  private endedCallIds: Set<number> = new Set<number>();
  private static readonly MAX_ENDED_TRACK: number = 20;
  /** 呼叫/响铃超时时长 (ms; 对齐 tdesktop 呼出 ~60s 超时, P2 14-call.md:72) */
  private static readonly RING_TIMEOUT_MS: number = 60000;
  /** 来电响铃默认铃声 (rawfile 相对路径; 用户未配置全局通知铃声时兜底 — Notifier RINGTONES 内置之一) */
  private static readonly DEFAULT_RINGTONE: string = 'ringtones/classic.wav';
  /** 待接来电令牌: createCall await 期间到达的新来电 (见 adoptPendingIncoming) */
  private pendingIncoming: PendingIncoming | undefined = undefined;
  /** 媒体会话代际令牌: callStateReady 每次重启媒体自增; 上一通迟到的 start().then/catch
   *  凭代数识别自己已被取代 → 不触碰当前通话媒体 (防 A 迟到 then 拆掉 B 的媒体会话) */
  private mediaGen: number = 0;
  /** 通话反应信令载荷前缀 (R54 F05): 1:1 通话反应经 TDLib 信令通道
   *  (sendCallSignalingData/updateNewCallSignalingData) 传输, 载荷 = 前缀 + emoji 文本
   *  (如 "react:❤️", 整体 base64 编码同媒体信令)。⚠️ 自定信令, 仅本 fork 双端可解
   *  (真实 tgcalls 端无法解析该载荷 — 与本 fork 1:1 通话整体「同端联调」限制同源,
   *  见类头注释); tgcalls 替换点: 该通道改为 tgcalls reaction 信令时, 远端数据通道
   *  事件替换本前缀解析即可, 上层消费契约不变 (对端回放 → TGEvent.CallReactionReceived,
   *  本端乐观发出 → onReactionReceived; R55 fix-39 方案①) */
  private static readonly REACTION_PAYLOAD_PREFIX: string = 'react:';

  static getInstance(): CallController {
    if (!CallController.instance) {
      CallController.instance = new CallController();
    }
    return CallController.instance;
  }

  /** webrtc 能力静态探测: @ohos/webrtc 包 native 库仅 arm64-v8a (libohos_webrtc.so),
   *  且包 compatibleSdkVersion=15; cpuAbi 不含 arm64 或 sdkApiVersion < 15 的设备
   *  (x86_64 模拟器/低版本) 返回 false (风格同 Notifier.isApi23Plus) */
  private static isWebRtcSupported(): boolean {
    try {
      const abi: string = deviceInfo.abiList;
      const sdk: number = deviceInfo.sdkApiVersion;
      return abi.indexOf('arm64') >= 0 && sdk >= 15;
    } catch (e) {
      L.warn('Call: webrtc 能力探测失败 %{public}s', JSON.stringify(e));
      return false;
    }
  }

  /** 惰性构造媒体会话 — 首次真正需要媒体时才 new WebRTCMediaSession (startCall 门控通过后
   *  或来电 callStateReady); 其构造不再求值 webrtc native 模块 (mod 在 start() 内惰性加载) */
  private getMedia(): MediaSession {
    if (!this.media) {
      this.media = new WebRTCMediaSession();
    }
    return this.media;
  }

  /** B03 媒体代际失效: 通话终结 (本地挂断/远端结束) 时调用 — 自增代际使在途 start() 失效
   *  (会话内 getUserMedia await 返回后凭入口快照比对丢弃, 见 WebRTCMediaSession.startWithVideo);
   *  与 callStateReady 的 ++mediaGen 共用同一计数, 保持 then/catch 晚到守卫语义不变;
   *  同步到会话 this.media.gen, 使会话内快照比对能感知终结 (挂断后无新通话时也能触发) */
  private invalidateMediaGen(): void {
    this.mediaGen++;
    this.getMedia().gen = this.mediaGen;
  }

  /** 公开订阅入口 (T02): 幂等触发 ensureSubscribed — 供 EntryAbility 启动期
   *  (onWindowStageCreate, TDLib 恢复链之前) 调用, 解决冷启动未呼出过时来电整链路不可达。
   *  构造媒体会话不触发 webrtc native 模块求值 (mod 在 start() 内惰性加载), 低版本/
   *  模拟器上调用亦安全, 无需能力门控 */
  ensureSubscribedNow(): void {
    this.ensureSubscribed();
  }

  /** 订阅 updateCall/updateNewCallSignalingData (惰性一次)
   *  ⚠️ 来电可达性依赖 (T02): 订阅原仅在 startCall 触发 — 冷启动未呼出过时, 若应用由
   *  来电通知"接听"按钮拉起 (EntryAbility.onNewWant → processWant → accept()), 首条
   *  pending updateCall 到达时尚未订阅 → callId=0, accept() 早退, 来电接不起。
   *  已接线: EntryAbility.onWindowStageCreate (TDLib 恢复链之前) 调 ensureSubscribedNow()
   *  提前注册回调 (onUpdate 仅注册回调无副作用, 恢复前调用安全), 恢复期间到达的来电
   *  updateCall 即可被捕获; 本方法保持幂等, 后续 startCall 再触发时零开销 */
  private ensureSubscribed(): void {
    if (this.subscribed) return;
    this.subscribed = true;
    // 信令发出回调在订阅时统一注入 — 呼出/来电 (被叫) 路径共用,
    // 否则被叫侧 answer/ICE 候选永远发不出去 (emitSignaling 保持默认空函数)
    this.injectEmitSignaling();
    // 远端视频轨回调注入: 缓存最新轨 + 转调公开契约 handler (F17b: CallScreen 注册
    // remoteVideoTrackHandler 后经此实时收到视频轨; 未注册时仅缓存, 无副作用)
    this.getMedia().onRemoteVideoTrack = (track: WMediaStreamTrack): void => {
      this.remoteVideoTrack = track;
      if (this.remoteVideoTrackHandler !== undefined) {
        this.remoteVideoTrackHandler(track as MediaStreamTrack);
      }
    };
    // FIX-B4: 本地视频轨回调注入 — 缓存最新本地轨 + 转调公开契约 handler (CallScreen 注册
    // localVideoTrackHandler 后经此实时收到本地预览轨; 未注册时仅缓存, 供 getLocalVideoTrack 补读)
    this.getMedia().onLocalVideoTrack = (track: WMediaStreamTrack): void => {
      this.localVideoTrack = track;
      if (this.localVideoTrackHandler !== undefined) {
        this.localVideoTrackHandler(track as MediaStreamTrack);
      }
    };
    // R30-FIX-W4: 视频降级事件注入 — 相机权限被拒媒体层静默降级 (startAudioOnly) 时,
    // 同步 info.isVideo/mediaCfg.is_video 为 false 并广播: CallScreen listener 在 Talking
    // 分支重算 mediaVideoOn → 「📹 视频通话中」文案与 videoSurfaceOn 渲染判定统一按降级后
    // 配置 (R28-N4 L11d 遗留闭环; 幂等: isVideo 已为 false 时不再广播)
    this.getMedia().onVideoDropped = (): void => {
      if (this.info.isVideo) {
        this.info.isVideo = false;
        if (this.mediaCfg !== undefined) {
          this.mediaCfg['is_video'] = false;
        }
        this.emit();
      }
    };
    // R49 F42: 媒体连接状态回调注入 — ICE 层自感知断线/恢复 (与下方 NetMonitor 网络层
    // 事件双通道): 断线 → Talking 提示「网络已断开」; 恢复 (ICE 自愈或 restartIce 重协商
    // 成功) → 清除断线提示。仅 Talking 生效 (Connecting 期媒体未建立, 提示无意义;
    // 恢复时未断线过 (mediaDisconnected=false) 不会触发恢复回调)
    this.getMedia().onMediaDisconnected = (): void => {
      if (this.info.phase === CallPhase.Talking) {
        this.info.errorText = rs('call_network_lost', '网络已断开');
        this.emit();
      }
    };
    this.getMedia().onMediaReconnected = (): void => {
      if (this.info.phase === CallPhase.Talking) {
        this.info.errorText = '';
        this.emit();
      }
    };
    // R49 F42: 网络监听接线 (NetMonitor.start 由 EntryAbility 在 ensureSubscribedNow 之前
    // 调用, 事件可达; 单例常驻, 幂等注册一次) — 断网 → 提示; 网络恢复 → 尝试 ICE restart
    // 重协商 (媒体未就绪/native 不支持 → 提示重呼, R48 A32 Q1-2 修复)
    NetMonitor.getInstance().onLost(() => {
      if (this.info.phase === CallPhase.Talking) {
        this.info.errorText = rs('call_network_lost', '网络已断开');
        this.emit();
      }
    });
    NetMonitor.getInstance().onRestore(() => {
      if (this.info.phase !== CallPhase.Talking) return;
      this.getMedia().restartIce().then((ok: boolean) => {
        // ok=true: restartIce 已发起重协商, 恢复完成由 onMediaReconnected 清提示;
        // ok=false (pc 未就绪/API 不可用) → 提示重呼 (网络已恢复但通话可能已中断)
        if (!ok && this.info.phase === CallPhase.Talking) {
          this.info.errorText = rs('call_network_reconnect_failed', '网络已恢复，通话可能中断，请重新发起');
          this.emit();
        }
      });
    });
    this.updateCb = (update: Record<string, Object>): void => {
      const type = update['@type'];
      if (type === 'updateCall') {
        this.handleUpdateCall(update['call'] as Record<string, Object>);
      } else if (type === 'updateNewCallSignalingData') {
        const cid = update['call_id'] as number;
        const data = update['data'] as string;
        if (cid === this.callId && data.length > 0) {
          // data 为 base64 字符串 (TDLib bytes 序列化), 先解码再分诊:
          // F05 通话反应载荷 (react: 前缀, sendReaction 自定信令) → 直接广播 UI,
          // 不进入 WebRTC 管线 (按 SDP/ICE 解析会失败); 其余走标准媒体信令
          const text: string = decodeSignaling(data);
          if (text.length > 0) {
            if (text.startsWith(CallController.REACTION_PAYLOAD_PREFIX)) {
              const emoji: string = text.substring(CallController.REACTION_PAYLOAD_PREFIX.length);
              // R55 fix-39 方案① (fix-02 登记的 R55-L4 方案①): 对端反应回放 → 仅全局事件
              // 通道独占 (CallScreen 经 TGEvent.CallReactionReceived 订阅浮层; 非 CallScreen
              // 表面 — PiP/实况窗等 — 亦经同一事件消费); 不再 emitReaction — listener
              // onReactionReceived 仅服务本端乐观发出 (sendReaction), 双通道竞争消除,
              // CallScreen 侧 300ms 去重窗口失去触发场景 (见 fix-40 交接: 可随该轮拆除)
              const ctx: Record<string, Object> = { 'reaction': emoji };
              NotificationCenter.getInstance().post(TGEvent.CallReactionReceived, ctx);
              return;
            }
            this.getMedia().handleSignalingData(text).catch((e: Error) => {
              L.warn('Call: handleSignalingData 失败 %{public}s', JSON.stringify(e));
            });
          }
        }
      }
    };
    TDLibService.getInstance().onUpdate(this.updateCb);
  }

  /** 注入信令发出回调 → TDLib 通道 (tgcalls 替换点: 同端联调时对端收标准 SDP/ICE) */
  private injectEmitSignaling(): void {
    this.getMedia().emitSignaling = (data: string): void => {
      if (this.callId > 0) {
        // TDLib data 字段为 bytes, JSON 接口需 base64; 直接发原始 SDP 文本会解码失败
        const b64: string = encodeSignaling(data);
        if (b64.length > 0) {
          TDLibService.getInstance().sendCallSignalingData(this.callId, b64).catch((e: Error) => {
            L.warn('Call: sendCallSignalingData 失败 %{public}s', JSON.stringify(e));
          });
        }
      }
    };
  }

  /** 呼出: createCall → 状态机 → 等待 updateCall 推进 */
  async startCall(peerId: number, peerName: string, isVideo: boolean): Promise<boolean> {
    // 允许通话结束 (Ended) 后重呼 — CallScreen "再呼"按钮复用本方法
    if (this.info.phase !== CallPhase.Idle && this.info.phase !== CallPhase.Ended) return false;
    // 跨通话静音残留重置 (上一通静音不得带入新通话; 媒体层由 setMuted 同步)
    this.muted = false;
    if (this.media !== undefined) {
      this.media.setMuted(false);
    }
    // F44/Q1-4: 跨通话摄像头开关残留重置 (上一通关闭不得带入新通话 — 新通话摄像头默认开启;
    // 媒体层由 setVideoEnabled 同步, 新采集轨 enabled 默认 true 一致)
    this.videoEnabled = true;
    if (this.media !== undefined) {
      this.media.setVideoEnabled(true);
    }
    // webrtc 能力门控 (必须在 ensureSubscribed 之前 — 订阅会惰性构造媒体会话):
    // 不支持设备直接返回 false, 由调用方 (CallScreen/MainWindow) toast 提示
    if (!CallController.isWebRtcSupported()) {
      this.info.phase = CallPhase.Ended;
      this.info.errorText = rs('call_unsupported', '当前设备不支持通话');
      this.emit();
      return false;
    }
    this.ensureSubscribed();
    this.callId = 0;
    this.info = {
      phase: CallPhase.Calling, peerId: peerId, peerName: peerName,
      isVideo: isVideo, isOutgoing: true, muted: false, videoEnabled: true,
      screenSharing: false, noiseSuppressionOn: this.audioNoiseSuppression, durationSec: 0, errorText: '',
    };
    this.emit();
    try {
      const res = await TDLibService.getInstance().createCall(peerId, isVideo);
      const newId = (res['id'] as number) ?? 0;
      // 竞态防护: await 期间用户已挂断 (hangUp 置 phase=Ended/callId=0) →
      // 丢弃迟到的 callId 并回执 discardCall, 保持 Ended, 防止通话在 UI 上"复活"
      if (this.info.phase !== CallPhase.Calling) {
        if (newId > 0) {
          this.trackEndedCall(newId);
          // 回执视频标记用本次呼出 isVideo 快照 (P3 14-call.md:96): await 期间待接来电
          // 被收养 (adoptPendingIncoming) 会改写 info.isVideo, 迟到回执不得把新来电的
          // 视频类型记到本次呼出上 (影响服务端通话记录的视频类型标记)
          TDLibService.getInstance().discardCall(newId, false, false, 0, isVideo).catch(() => {});
        }
        return false;
      }
      // 待接来电令牌: await 期间到达新来电 → 本次呼出让位 (丢弃呼出, 转接来电),
      // 防止 this.callId = newId 覆盖来电 id 致其被孤儿化 (无人接听/拒接)
      if (this.pendingIncoming) {
        if (newId > 0) {
          this.trackEndedCall(newId);
          // 同上: 本次呼出的 isVideo 快照 (此时 info.isVideo 虽尚未被 adopt 改写,
          // 用局部值保证语义与后续实现顺序解耦)
          TDLibService.getInstance().discardCall(newId, false, false, 0, isVideo).catch(() => {});
        }
        this.adoptPendingIncoming();
        return true;
      }
      this.callId = newId;
      this.startTimer();
      // P2 14-call.md:72: 呼出超时兜底 — Calling 期 60s 无人接听自动挂断 (防对端永不
      // 响应/网络异常时 UI 永久「呼叫中」); await 期间 callStateReady 已提前到达
      // (转入 Talking) 时跳过, 防误启无效计时
      if (this.info.phase === CallPhase.Calling) {
        this.startRingTimer();
      }
      return true;
    } catch (e) {
      // createCall 失败: 若有待接来电则转接为来电 (不因失败丢弃)
      if (this.adoptPendingIncoming()) {
        return true;
      }
      this.info.phase = CallPhase.Ended;
      this.info.errorText = rs('call_start_failed', '无法发起通话');
      this.emit();
      return false;
    }
  }

  /** 接听来电 (CallScreen 接听按钮 / 来电通知接听按钮 → WantDispatcher) */
  async accept(): Promise<void> {
    const cid = this.callId;
    if (cid <= 0) return;
    // 状态守卫: 仅来电 (Incoming) 可接听 — 双击/通知与页面双路径重复触发时,
    // 第二次 acceptCall 会被 TDLib 以 400 拒绝, 且可能打断已接通的通话
    if (this.info.phase !== CallPhase.Incoming) return;
    // F80 (R48 B16-1): 来电接听麦克风预检 — 呼出预检范式 (MainWindow.openCallOverlay /
    // UserProfilePanel.startCallWith) 同步到来电侧: 未授权 → showDeniedGuide 引导
    // (永久拒绝弹「去设置开启」/普通拒绝 toast) 并中止接听 (来电保持响铃, 用户在系统
    // 设置开启后重按接听即可); 原实现无申请 → getUserMedia(audio) 无权限失败仅降级
    // 「媒体连接失败, 通话可能无声」文案, 无申请与引导
    const micGranted: boolean = await PermissionManager.getInstance().requestMicrophone();
    if (!micGranted) {
      PermissionManager.getInstance().showDeniedGuide('ohos.permission.MICROPHONE',
        rs('mic_permission_needed', '需要麦克风权限才能通话'));
      return;
    }
    // 预检 await 期间通话可能已结束 (对端取消) 或被新来电替换 → 凭入口快照重新校验,
    // 防 acceptCall 误接复用后的新 callId 或对已结束通话发信令 (400 → 误报接听失败)
    if (this.callId !== cid || this.info.phase !== CallPhase.Incoming) return;
    try {
      await TDLibService.getInstance().acceptCall(this.callId);
      this.info.phase = CallPhase.Connecting;
      this.stopRingTimer(); // 已接听 → 响铃超时取消 (P2 14-call.md:72)
      this.stopRinging();   // 已接听 → 停止来电铃声/振动 (R53 Y05)
      this.emit();
      this.startTimer();
      // 接听成功 → 清除通知栏来电通知 (含经通知按钮接听路径)
      Notifier.getInstance().cancelIncomingCall(this.info.peerId);
    } catch (e) {
      this.hangUp(rs('call_accept_failed', '接听失败'));
    }
  }

  /** 挂断 (本地挂断/拒绝来电/异常结束)。isBusy=true 表示拒接来电 (tdesktop 占线语义) */
  async hangUp(reason: string, isBusy: boolean = false): Promise<void> {
    const cid = this.callId;
    this.callId = 0;
    this.pendingIncoming = undefined;  // 挂断即作废待接令牌 (防陈旧令牌被后续呼出收养)
    this.remoteVideoTrack = undefined; // 通话结束 → 远端视频轨失效 (防 F17b 渲染旧帧)
    this.localVideoTrack = undefined;  // 通话结束 → 本地预览轨失效 (FIX-B4; 媒体 stop 已停采集)
    this.mediaCfg = undefined;         // 通话结束 → 媒体视频配置失效 (防新通话前读到旧快照)
    this.invalidateMediaGen();         // B03: 在途 start() 代际失效 (防陈旧流写入当前会话媒体)
    this.stopTimer();
    this.stopRingTimer();              // 挂断 → 响铃超时取消 (防超时回调对已结束通话重复挂断)
    this.stopRinging();                // 挂断 → 停止来电铃声/振动 (R53 Y05; 幂等)
    // 通话结束 → 停止通话 PiP + 清除来电通知 + 关闭通话实况窗 (R19; 幂等, 静默降级)。
    // R64-V3 去直连: 通话 PiP 停止改由 @tgoh/video PiPService 经 CallListener 感知本类
    // phase=Ended (emit) 自行收尾 — 本文件不再直连 PiP (core 禁止 import @tgoh/video)
    LiveViewService.getInstance().stopCallLiveView().catch(() => {});
    Notifier.getInstance().cancelIncomingCall(this.info.peerId);
    try {
      await this.getMedia().stop();
    } catch (e) {
      // 媒体释放失败忽略
    }
    if (cid > 0) {
      this.trackEndedCall(cid);
    }
    // 结束态先行落位 (须在 discardCall await 之前): 原实现 await 后才置 Ended —
    // await 期间新来电已被 handleUpdateCall 收养 (callId=0 → 收养置 Incoming),
    // 尾部 Ended 赋值会覆盖之 → 来电被吞 (无横幅且 callId 残留为新来电, 状态错乱)。
    // 提前落位后: 新来电正常接管, 旧 discardCall 返回不触碰通话状态
    this.info.phase = CallPhase.Ended;
    this.info.errorText = reason;
    this.emit();
    if (cid > 0) {
      try {
        await TDLibService.getInstance().discardCall(cid, isBusy, false, this.info.durationSec, this.info.isVideo);
      } catch (e) {
        // 挂断信令失败忽略 (TDLib 会超时自然结束)
      }
    }
  }

  /** 静音切换 (CallScreen 静音按钮 / PiP 控件) */
  setMuted(muted: boolean): void {
    this.muted = muted;
    this.info.muted = muted;
    this.getMedia().setMuted(muted);
    // R19 实况窗: 静音状态联动 (覆盖 UI 按钮与 PiP 控件两条写路径 — setMuted 为唯一
    // 写点, REG-31 §4); 未发布/未开通时服务内静默
    LiveViewService.getInstance().updateCallLiveView(this.info.durationSec, muted).catch(() => {});
    // FIX-B4: 静音状态广播 — PiP 控件/多通话实例改静音后, 所有 CallScreen 实例图标联动
    // (原实现仅本地 State 镜像, PiP 改静音回屏图标不刷新)
    this.emit();
  }

  /** 当前麦克风静音状态 (通话 PiP 控件初值同步) */
  isMuted(): boolean {
    return this.muted;
  }

  /**
   * 本地摄像头开关 (F44/Q1-4: CallScreen 摄像头按钮 / 通话中视频 off-on)。
   * 关闭 = 媒体层发送轨 enabled=false 停发 (对端画面冻结), 本地预览同步隐藏;
   * 开启 = 恢复发送 (轨道未销毁, 瞬时恢复)。无视频轨 (语音通话) 媒体层静默空操作,
   * 但状态照常广播 (防多通话实例图标分叉)。
   */
  setVideoEnabled(enabled: boolean): void {
    this.videoEnabled = enabled;
    this.info.videoEnabled = enabled;
    this.getMedia().setVideoEnabled(enabled);
    // 状态广播 — 多 CallScreen 实例 (MainWindow/UserProfilePanel 覆盖层) 图标/本地
    // 小窗联动 (同 setMuted 的 FIX-B4 广播语义; PiP/LiveView 无视频开关控件, 不联动)
    this.emit();
  }

  /** 当前摄像头开关状态 (CallScreen 按钮初值同步) */
  isVideoEnabled(): boolean {
    return this.videoEnabled;
  }

  /**
   * 背景虚化开关 (R54 F06: 通话背景虚化评估+降级方案)。
   * 透传媒体层存状态 — 帧级处理钩子未接入前为诚实空操作 (存值+日志, 不伪装生效);
   * CallScreen 虚化按钮随 VideoEffects.isCallStreamBlurSupported() 门控隐藏 (当前恒
   * false, 能力/降级详表见 docs/audit/r53/fix/status-F06.md)。本地 State 镜像由
   * CallScreen 持有 (同 toggleSpeaker 设备级状态范式, 不广播 — 无第二消费方)。
   */
  setBackgroundBlurEnabled(enabled: boolean): void {
    this.getMedia().setBackgroundBlur(enabled);
  }

  // ==================== 通话降噪开关 (R55 T1-2) ====================

  /**
   * 本地降噪开关 (CallScreen 通话设置「噪音消除」开关 → 本方法)。
   * 机制: WebRTCMediaSession.startWithVideo 在会话启动时一次性消费 3A 约束
   * (ADM useHardwareAcousticEchoCanceler/useHardwareNoiseSuppressor + getUserMedia
   * constraints, config['audio_processing'] 整路开关, 默认 true 对齐原硬编码
   * { echoCancellation:true, noiseSuppression:true, autoGainControl:true }), 通话中
   * 变更需重建媒体会话 (restartMediaForAudioProcessing) — 重启期音频短暂中断属预期;
   * 媒体会话不可达 (通话未建立/媒体未启动) 时仅存状态, 通话建立 (callStateReady
   * 构建 mediaCfg) 时应用。状态持久化到 AppConfig 通用 KV (跨进程重启保留)。
   */
  setAudioNoiseSuppression(enabled: boolean): void {
    this.loadNoiseSuppressionPref();
    const next: boolean = enabled === true;
    if (this.audioNoiseSuppression === next) return;
    this.audioNoiseSuppression = next;
    // 持久化: AppConfig 通用 KV (内存同步 + 落盘异步, 失败静默 — 轻量偏好不抛 UI)
    AppConfig.getInstance().setPreference('callAudioNoiseSuppression', next ? '1' : '0');
    // R55 fix-39: 降噪状态同步 info 并广播 — 供多 CallScreen 实例跨屏联动订阅
    // (fix-40 契约: CallInfo.noiseSuppressionOn, setAudioNoiseSuppression 更新并 emit;
    // 同 muted/videoEnabled 的 FIX-B4 广播范式, 无调用场景 (Idle) 亦广播, 监听侧按需消费)
    this.info.noiseSuppressionOn = next;
    this.emit();
    if (this.info.phase === CallPhase.Talking && this.mediaCfg !== undefined) {
      // 通话中媒体已建立: 重建媒体会话应用新约束 (对端经既有信令通道重协商)
      this.restartMediaForAudioProcessing();
    } else {
      // 媒体会话不可达 (Idle/Calling/Incoming/Connecting/Ended 或媒体未就绪):
      // 仅存状态 — callStateReady 构建 mediaCfg 时写入 audio_processing 生效
      L.info('Call: 降噪开关=%{public}s — 媒体会话不可达, 通话建立时应用', String(next));
    }
  }

  /** 当前降噪开关状态 (CallScreen 开关初值同步; 与 isMuted/isVideoEnabled 同范式) */
  isAudioNoiseSuppression(): boolean {
    this.loadNoiseSuppressionPref();
    return this.audioNoiseSuppression;
  }

  /** 惰性读取降噪偏好 (AppConfig KV; 未初始化/读取失败 → 默认 true, 与旧行为一致) */
  private loadNoiseSuppressionPref(): void {
    if (this.noiseSuppressionPrefLoaded) return;
    this.noiseSuppressionPrefLoaded = true;
    const v: string = AppConfig.getInstance().getPreference('callAudioNoiseSuppression', '1');
    this.audioNoiseSuppression = v !== '0';
  }

  /**
   * 通话中重建媒体会话应用新降噪约束。
   * 为什么重启: 3A 选项固化在 ADM 创建与 getUserMedia 约束 (会话启动一次),
   * @ohos/webrtc 无运行时切换 API → 唯一可达路径是 stop 旧会话 → start 新会话重建约束。
   * 重协商: 新 pc 以 is_offer=true 自发起 offer (callee 原始 is_offer=false 会等对端
   * offer 死等 — 对端认为通话已建立不会重发), 对端 pc 经既有 handleSignalingData
   * offer 分支重协商 (标准 renegotiation, createAnswer 回发)。
   * 守卫: ① mediaRestarting 防连点并发重启; ② ++mediaGen 使在途旧 start 回调失效
   * (同 callStateReady 代际语义, 防迟到 then 拆掉新会话); ③ stop→start 窗口内挂断/
   * 新通话接管 → 代际/阶段校验放弃重启。
   * ⚠️ 边界 (诚实标注): 双方同时切换可能互发 offer 碰撞 (SDP glare), 本轮无 glare
   * 消解; 重协商失败 → 状态栏提示重呼 (通话媒体可能无声); 视频通话重启会重走相机
   * 权限检查 (已授权时 PermissionManager.request 直接返回 true 不弹窗)。
   */
  private restartMediaForAudioProcessing(): void {
    const base: Record<string, Object> | undefined = this.mediaCfg;
    if (base === undefined || this.mediaRestarting) return;
    this.mediaRestarting = true;
    const gen: number = ++this.mediaGen;
    const media: MediaSession = this.getMedia();
    media.gen = gen;
    // 重建配置: 拷贝自 mediaCfg 快照 (is_video 已含视频降级回流), 不改写原快照
    // (F17b 契约: CallScreen 读 mediaCfg 判定视频渲染条件, is_offer 属信令终值)
    const cfg: Record<string, Object> = {
      'servers': base['servers'] ?? [],
      'is_offer': true,
      'is_video': base['is_video'] === true,
      'audio_processing': this.audioNoiseSuppression,
    };
    media.stop().catch(() => {}).then(() => {
      this.mediaRestarting = false;
      // stop 期间通话已结束/新通话接管 → 放弃重启 (媒体由新会话负责)
      if (this.info.phase !== CallPhase.Talking || gen !== this.mediaGen) {
        return;
      }
      // stop→start 窗口内可能再次切换 → 以最新状态重建约束 (连点场景)
      cfg['audio_processing'] = this.audioNoiseSuppression;
      media.start(cfg).then(() => {
        // 重启成功: 约束已按最新开关重建 (start 内代际守卫自处理通话中挂断)
        L.info('Call: 降噪开关媒体会话已重建');
      }).catch((e: Error) => {
        L.warn('Call: 降噪开关媒体重建失败 %{public}s', JSON.stringify(e));
        if (this.info.phase === CallPhase.Talking && gen === this.mediaGen) {
          this.info.errorText = rs('call_media_silent', '媒体连接失败，通话可能无声');
          this.emit();
        }
      });
    });
  }

  // ==================== 通话反应 (R54 F05) ====================

  /**
   * 发送通话反应 (1:1 CallScreen ❤️ 按钮入口)。
   * 机制 (对照官方客户端与 td_api.tl 核对结论, 见 GroupCallController.sendReaction
   * 注释同源): TDLib 无「通话反应」请求类 (td_api.tl 仅 starTransactionType*
   * PaidGroupCallReactionSend/Receive:2068/2074, 为星币流水类型非请求), 官方移动端
   * 经 tgcalls 信令通道传输反应; 本 fork 无 tgcalls, 复用既有 TDLib 信令通道
   * (sendCallSignalingData, tl:14017) 传自定载荷 「react:❤️」 — 仅同端联调可达
   * (对端为本 fork 时经 updateNewCallSignalingData 回放 → CallReactionReceived 事件
   * 通道, R55 fix-39 方案①; 真实端无法解析, 与本 fork 通话整体限制同源, 见类头注释)。
   * 本地乐观展示: 发出即广播 onReactionReceived (不等远端确认, 同静音乐观语义)。
   * 门控: 仅 Talking (通话建立后; Calling/Connecting 期服务端可能拒收信令)。
   */
  sendReaction(emoji: string): void {
    if (this.callId <= 0 || this.info.phase !== CallPhase.Talking) return;
    const e: string = emoji.trim();
    if (e.length === 0) return;
    const payload: string = CallController.REACTION_PAYLOAD_PREFIX + e;
    const b64: string = encodeSignaling(payload);
    if (b64.length > 0) {
      TDLibService.getInstance().sendCallSignalingData(this.callId, b64).catch((e: Error) => {
        L.warn('Call: 反应信令发送失败 %{public}s', JSON.stringify(e));
      });
    }
    // 本地乐观展示 (远端回放经 TGEvent.CallReactionReceived 事件通道, 双端浮层一致;
    // R55 fix-39 方案①: listener 仅服务本端乐观发出, 对端回放不再走 emitReaction)
    this.emitReaction(e);
  }

  /** 反应广播 (R55 fix-39 方案①: 仅本端乐观发出入口 — sendReaction; 对端回放已移交
   *  TGEvent.CallReactionReceived 事件通道; 可选回调守卫, 无监听时静默) */
  private emitReaction(emoji: string): void {
    for (const l of this.listeners) {
      try {
        if (l.onReactionReceived !== undefined) {
          l.onReactionReceived(emoji);
        }
      } catch (e) {
        // 单个监听异常不影响其他实例 (同 emit 范式)
      }
    }
  }

  /** R54 F04: 通话中屏幕共享能力门控 (透传 ScreenShareService — 调研结论: 系统通话中
   *  中断录屏 + ArkTS 录屏仅文件输出 + @ohos/webrtc 无外部帧注入 API, 当前恒 false;
   *  NAPI 桥落地后随服务闸门点亮, 上层 UI 无需改动)。CallScreen 据此决定「分享屏幕」
   *  按钮是否渲染 — 当前设备恒隐藏, 零 UX 回归 */
  screenShareSupported(): boolean {
    return ScreenShareService.getInstance().isInCallSharingSupported();
  }

  /**
   * R54 F04: 通话中屏幕共享开关 (CallScreen 分享屏幕按钮入口; 能力不足时降级提示,
   * 不破坏通话媒体)。当前实现: 能力门控 false → 置状态栏提示 (Talking 期 errorText
   * 显示「当前设备不支持屏幕共享」) 并返回 false; 未来 NAPI 桥落地后: 走
   * ScreenShareService.start/stopInCallScreenShare (C API 码流 → libwebrtc 帧注入 →
   * addTrack), 成功则同步 info.screenSharing 并广播。
   * @returns true=共享状态已切换; false=能力不足/调用失败 (提示已置位)
   */
  async setScreenSharingEnabled(enabled: boolean): Promise<boolean> {
    if (!this.screenShareSupported()) {
      if (this.info.phase === CallPhase.Talking) {
        this.info.errorText = rs('call_screen_share_unsupported', '当前设备不支持屏幕共享');
        this.emit();
      }
      return false;
    }
    if (enabled) {
      const ok: boolean = await ScreenShareService.getInstance().startInCallScreenShare();
      if (!ok) {
        this.info.errorText = rs('call_screen_share_unsupported', '当前设备不支持屏幕共享');
        this.emit();
        return false;
      }
    } else {
      await ScreenShareService.getInstance().stopInCallScreenShare();
    }
    this.info.screenSharing = enabled;
    this.emit();
    return true;
  }

  /** UI 订阅/退订。
   *  多实例共存 (MainWindow 通话覆盖层 + UserProfilePanel 通话覆盖层可同时挂载):
   *  订阅与退订都传 listener 实例 — 退订按 indexOf 对象删除, 不再栈式 pop():
   *  非 LIFO 销毁顺序 (先订阅者先销毁) 时 pop() 会误弹他人监听, 导致存活实例
   *  失联/已销毁实例残留; 订阅重复传同实例则为退订 (toggle 语义, 配合组件
   *  aboutToAppear/aboutToDisappear 成对调用)。undefined 仅作兼容 (退订最近加入者)。 */
  setListener(l: CallListener | undefined): void {
    if (l) {
      const idx = this.listeners.indexOf(l);
      if (idx >= 0) {
        // 按对象删除 (非 LIFO 销毁顺序不会误弹他人监听)
        this.listeners.splice(idx, 1);
      } else {
        this.listeners.push(l);
        this.emit();
      }
    } else {
      if (this.listeners.length > 0) {
        this.listeners.pop();
      }
    }
  }

  /** 当前监听实例数 (CallScreen 销毁兜底用: 退订后为 0 = 最后一个实例销毁) */
  listenerCount(): number {
    return this.listeners.length;
  }

  getInfo(): CallInfo {
    return this.info;
  }

  /** 远端视频轨 (视频通话; 供 CallScreen 渲染 — F17b 契约, 通话结束/未就绪返回 undefined) */
  getRemoteVideoTrack(): WMediaStreamTrack | undefined {
    return this.remoteVideoTrack;
  }

  /** 注销远端视频轨回调 (B03 单槽所有权校验): 仅当槽内仍是传入的 handler 时才清空。
   *  为什么: remoteVideoTrackHandler 为单槽公开字段, 多 CallScreen 实例共存 (MainWindow
   *  通话覆盖层 + UserProfilePanel 通话覆盖层) 时后注册者覆盖先注册者; 若先注册者销毁时
   *  无条件置 undefined, 会误清后注册者的回调 → 存活实例静默失去视频画面。传引用注销
   *  = 只清自己的槽位; 槽内已被他人接管 (引用不等) 时不动 */
  clearRemoteVideoTrackHandler(handler: ((track: MediaStreamTrack | null) => void) | undefined): void {
    if (handler !== undefined && this.remoteVideoTrackHandler === handler) {
      this.remoteVideoTrackHandler = undefined;
    }
  }

  /** 本地视频轨 (FIX-B4: 视频通话; 供 CallScreen 本地预览渲染 — 通话结束/未就绪返回 undefined) */
  getLocalVideoTrack(): MediaStreamTrack | undefined {
    const t = this.localVideoTrack;
    return t === undefined ? undefined : (t as MediaStreamTrack);
  }

  /** 注销本地视频轨回调 (FIX-B4: 单槽所有权校验, 语义同 clearRemoteVideoTrackHandler —
   *  多 CallScreen 实例共存时防误清后注册者的回调) */
  clearLocalVideoTrackHandler(handler: ((track: MediaStreamTrack | null) => void) | undefined): void {
    if (handler !== undefined && this.localVideoTrackHandler === handler) {
      this.localVideoTrackHandler = undefined;
    }
  }

  /** 切换摄像头 (FIX-B4: 前/后摄翻转; 媒体层重采集 facingMode + replaceTrack;
   *  失败/不支持时抛错, 由 CallScreen 降级 toast 提示) */
  async switchCamera(): Promise<void> {
    await this.getMedia().switchCamera();
  }

  /** 来电推送: 应用内通知 (Notifier) — 由 EntryAbility 冷启动消费 */
  /** 来电处理: 前台直接打开通话覆盖层 (CallOpen 事件), 后台弹系统通知 */
  private notifyIncoming(): void {
    const fg: boolean = AppConfig.getInstance().isForeground;
    if (fg) {
      // 前台: 打开通话覆盖层 (MainWindow 订阅 CallOpen)
      const ctx: Record<string, Object> = {
        'peerId': this.info.peerId,
        'peerName': this.info.peerName,
        'isVideo': this.info.isVideo,
      };
      NotificationCenter.getInstance().postSticky(TGEvent.CallOpen, ctx);
    } else {
      // 后台: 系统通知 + 接听/拒绝按钮 (来电通知开关关闭 → 跳过; 前台 CallOpen 覆盖层不受影响)
      if (AppConfig.getInstance().notifCallsEnabled) {
        Notifier.getInstance().notifyIncomingCall(this.info.peerId, this.info.peerName, this.info.isVideo);
      }
    }
  }

  /** 来电处理: 先异步解析用户名, 再推送 (前台 CallOpen / 后台系统通知), 避免空白名字 */
  private async notifyIncomingAsync(peerId: number): Promise<void> {
    try {
      const u = await TDLibService.getInstance().getUser(peerId);
      const first: string = (u['first_name'] as string) ?? '';
      const last: string = (u['last_name'] as string) ?? '';
      const name = (first + ' ' + last).trim();
      if (name.length > 0) {
        this.info.peerName = name;
        this.emit();
      }
    } catch (e) {
      // 用户名查询失败: 保持空名降级
    }
    // await 期间可能已接听/挂断 → 不再推送 (UI 已由 CallScreen 接管)
    if (this.info.phase !== CallPhase.Incoming || this.info.peerId !== peerId) return;
    this.notifyIncoming();
  }

  /** 来电响铃/振动启动 (R53 Y05: 前台来电响铃, tdesktop 语义 — 接听/挂断/结束停止)。
   *  铃声复用 Notifier 通知铃声通道 (getGlobalSound: 用户配置的全局通知铃声即来电铃声,
   *  空=未配置 → 内置 classic 兜底); 振动走 Haptics 来电节拍 (受 vibrateEnabled 总开关控制)。
   *  后台不本地响铃 — 后台来电由 Notifier.notifyIncomingCall 系统通知负责 (slot 声音/振动),
   *  本地 AVPlayer 再播会双音重复, 且后台无 AVSession/后台任务时播放可能被系统中断。
   *  Incoming 60s 响铃超时由调用点 (adoptPendingIncoming/handleUpdateCall) 的
   *  startRingTimer 负责 (P2 14-call.md:72), 本方法不重复启动 */
  private startRinging(): void {
    if (this.ringing || this.info.phase !== CallPhase.Incoming) return;
    if (!AppConfig.getInstance().isForeground) return;
    this.ringing = true;
    const ringtone: string = Notifier.getInstance().getGlobalSound();
    const file: string = ringtone.length > 0 ? ringtone : CallController.DEFAULT_RINGTONE;
    AudioSession.getInstance().startRingtone(file).catch((e: Error) => {
      L.warn('Call: 来电铃声播放失败 %{public}s', JSON.stringify(e));
    });
    Haptics.getInstance().startCallVibration();
  }

  /** 停止来电响铃/振动 (接听/挂断/通话结束/响铃超时; 幂等) */
  private stopRinging(): void {
    if (!this.ringing) return;
    this.ringing = false;
    AudioSession.getInstance().stopRingtone().catch(() => {});
    Haptics.getInstance().stopCallVibration();
  }

  /** 待接来电转接: 令牌来电提升为当前通话 (Incoming); 无令牌返回 false */
  private adoptPendingIncoming(): boolean {
    const tok: PendingIncoming | undefined = this.pendingIncoming;
    if (!tok) return false;
    this.pendingIncoming = undefined;
    this.callId = tok.id;
    this.info.phase = CallPhase.Incoming;
    this.info.peerId = tok.peerId;
    this.info.isVideo = tok.isVideo;
    this.info.isOutgoing = false;
    this.info.peerName = '';
    // 新通话计时归零 (防接听转 Talking 后从上一通旧值续算)
    this.info.durationSec = 0;
    this.emit();
    // P2 14-call.md:72: 令牌转正后同样受 60s 响铃超时约束 (此路径不经过
    // handleUpdateCall 的 Incoming 分支; 幂等, 重复转正令牌已清不会二次触发)
    this.startRingTimer();
    this.notifyIncomingAsync(tok.peerId);
    this.startRinging(); // 令牌来电提升为 Incoming → 前台响铃/振动 (R53 Y05)
    return true;
  }

  /** 记录已结束的通话 id (有上限, 防 Map/Set 无限增长) */
  private trackEndedCall(cid: number): void {
    if (cid <= 0) return;
    this.endedCallIds.add(cid);
    if (this.endedCallIds.size > CallController.MAX_ENDED_TRACK) {
      const first = this.endedCallIds.keys().next();
      if (!first.done) {
        this.endedCallIds.delete(first.value);
      }
    }
  }

  /** updateCall 事件处理 (TDLib 状态流转) */
  private handleUpdateCall(call: Record<string, Object>): void {
    if (!call) return;
    const cid = call['id'] as number;
    const state = call['state'] as Record<string, Object> | undefined;
    if (!state) return;
    const stateType = state['@type'] as string;
    // 非当前通话的来电 (cid 不同) — 空闲则切换为新来电, 忙则拒接
    if (this.callId !== 0 && cid !== this.callId) {
      const isOutgoing = (call['is_outgoing'] as boolean) === true;
      const isPending = stateType === 'callStatePending';
      if (!isOutgoing && isPending && this.info.phase !== CallPhase.Idle && this.info.phase !== CallPhase.Ended) {
        // 通话中/呼叫中收到新来电: 拒接 (busy), 不打断当前通话
        TDLibService.getInstance().discardCall(cid, true, false, 0, (call['is_video'] as boolean) === true).catch(() => {});
      }
      return;
    }
    if (this.callId === 0 && cid > 0) {
      // 迟到的旧通话 updateCall (刚挂断那通晚到的 discarded/pending 回灌) →
      // 丢弃, 不收养为新通话 (否则会误报来电横幅/UI 复活)
      if (this.endedCallIds.has(cid)) return;
      // 呼出 createCall await 期间 (phase=Calling, callId 仍为 0) 的来电:
      // 记入待接来电令牌, 不占 this.callId — 防止 createCall 返回后
      // this.callId = newId 覆盖来电 id 致其孤儿化; 令牌由 startCall 结束点转接
      // (呼出方自己的 pending 更新仍正常收养, 返回的 callId 同值覆盖, 无风险)
      if (this.info.phase === CallPhase.Calling && (call['is_outgoing'] as boolean) !== true) {
        if (stateType === 'callStatePending') {
          const tok: PendingIncoming | undefined = this.pendingIncoming;
          if (!tok) {
            const peerId: number = ((call['user_id'] as number) ?? 0) > 0 ? (call['user_id'] as number) : this.info.peerId;
            this.pendingIncoming = { id: cid, peerId: peerId, isVideo: (call['is_video'] as boolean) === true };
          } else if (tok.id !== cid) {
            // 已有待接令牌: 其他来电直接拒接 (busy), 令牌保持首个来电
            this.trackEndedCall(cid);
            TDLibService.getInstance().discardCall(cid, true, false, 0, (call['is_video'] as boolean) === true).catch(() => {});
          }
          // 同一来电的重复 pending update: 令牌已持有, 忽略
        } else {
          // 来电已结束 (对方取消): 丢弃并作废对应令牌
          this.trackEndedCall(cid);
          if (this.pendingIncoming && this.pendingIncoming.id === cid) {
            this.pendingIncoming = undefined;
          }
        }
        return;
      }
      this.callId = cid;
    }
    if (cid !== this.callId) return;  // 只处理当前通话

    // 来电识别: pending 且 !is_outgoing → Incoming
    if (stateType === 'callStatePending') {
      const isOutgoing: boolean = (call['is_outgoing'] as boolean) === true;
      const isVideo: boolean = (call['is_video'] as boolean) === true;
      const peerId: number = ((call['user_id'] as number) ?? 0) > 0 ? (call['user_id'] as number) : this.info.peerId;
      if (!isOutgoing && this.info.phase !== CallPhase.Calling && this.info.phase !== CallPhase.Incoming) {
        this.info.phase = CallPhase.Incoming;
        this.info.peerId = peerId;
        this.info.isVideo = isVideo;
        this.info.peerName = '';
        // 跨通话残留复位: 上一通可能为呼出 (isOutgoing=true)/已静音/带错误文案 —
        // 不清则污染本通: callStateReady 按 info.isOutgoing 定 is_offer 媒体方向,
        // 残留 true 使来电方反发 offer (协商失败); 静音残留使 UI 图标与实际麦克风
        // 状态不一致 (CallScreen 镜像 info.muted); errorText 残留显示在下一通 Ended
        // 界面 (复位语义同 startCall/adoptPendingIncoming)
        this.info.isOutgoing = false;
        this.muted = false;
        this.info.muted = false;
        this.getMedia().setMuted(false);
        // F44/Q1-4: 摄像头开关残留复位 (上一通关闭不得带入本通 — 来电接听默认开视频;
        // 媒体层 setVideoEnabled 同步, 与 startCall 重置语义一致)
        this.videoEnabled = true;
        this.info.videoEnabled = true;
        this.getMedia().setVideoEnabled(true);
        // R54 F04: 屏幕共享状态残留复位 (同 muted 跨通话复位语义; 当前恒 false, 字段契约预留)
        this.info.screenSharing = false;
        this.info.errorText = '';
        // 新来电计时归零 (防接听转 Talking 后从上一通旧值续算)
        this.info.durationSec = 0;
        // P2 14-call.md:72: 响铃超时兜底 — Incoming 期 60s 无人接听自动挂断 (防来电
        // 通知拉起后无人应答时 UI 永久「来电中」; accept/hangUp 取消, 幂等防重复)
        this.startRingTimer();
        // 来电用户名异步解析后再推送 (通知栏/通话页不显示空白名字);
        // emit 仅函数尾一次 (P3 16-call.md:92: 原此处与函数尾双 emit, 每事件广播两次),
        // notifyIncomingAsync 解析到名字后自行 emit
        this.notifyIncomingAsync(peerId);
        // R53 Y05: 前台来电 → 铃声 (Notifier 通知铃声通道) + 振动; 后台由系统来电通知负责
        this.startRinging();
      } else if (isOutgoing) {
        this.info.phase = CallPhase.Calling;
      }
      this.emit();
      return;
    }
    if (stateType === 'callStateExchangingKeys') {
      this.info.phase = CallPhase.Connecting;
      this.emit();
      return;
    }
    if (stateType === 'callStateReady') {
      this.info.phase = CallPhase.Talking;
      // 已接通 → 呼叫/响铃超时取消 (P2 14-call.md:72; 对端接听走本分支, 不经 accept())
      this.stopRingTimer();
      // FIX-N4: 信令终值同步回 info.isVideo (与下方 mediaCfg 同源) — ready 时 TDLib 对
      // is_video 的最终修正 (对端降级等) 必须回流, 否则 CallScreen 读 info.isVideo 判定
      // 媒体视频配置 (mediaVideoOn) 与信令层分叉, 视频画面/文案不一致
      this.info.isVideo = (call['is_video'] as boolean) === true;
      // 用 callStateReady 的 servers/config 初始化媒体会话 (tgcalls 替换点)
      const servers = state['servers'] as Record<string, Object>[] | undefined;
      // R55 T1-2: 通话建立前读取降噪偏好 (惰性一次; 默认 true 对齐原 3A 全开;
      // 通话建立后 setAudioNoiseSuppression 走媒体重建路径, 不在此处)
      this.loadNoiseSuppressionPref();
      // R55 fix-39: 偏好惰性读取完成 → 按实际状态修正 info.noiseSuppressionOn
      // (持久化 '0' 时 startCall 初值仍是缺省 true, 此处修正后随下方 emit 广播,
      // 防跨屏监听读到与媒体层 audio_processing 分叉的状态)
      this.info.noiseSuppressionOn = this.audioNoiseSuppression;
      const mediaCfg: Record<string, Object> = {
        'servers': servers ?? [],
        'is_offer': this.info.isOutgoing === true,
        // 视频通话标记 → WebRTCMediaSession.start 据此请求相机权限并采集视频轨
        'is_video': (call['is_video'] as boolean) === true,
        // R55 T1-2: 降噪开关状态 → 媒体会话 3A 整路 (WebRTCMediaSession.startWithVideo
        // 读 audio_processing: ADM 硬件开关 + getUserMedia 约束同步, 默认 true)
        'audio_processing': this.audioNoiseSuppression,
      };
      // F17b 契约: 媒体视频配置快照公开给 CallScreen (视频 surface 渲染条件判定用)
      this.mediaCfg = mediaCfg;
      // 媒体会话代际令牌: 每次 ready 自增, 晚到的 then/catch 凭代数识别自己是否已被新会话取代
      const gen: number = ++this.mediaGen;
      // B03: 代际同步到会话 — start() 入口取 this.gen 快照, getUserMedia await 返回后
      // 凭快照比对识别自己被取代 (挂断/新通话), 陈旧 start 不得写 localStream/pc
      const media: MediaSession = this.getMedia();
      media.gen = gen;
      media.start(mediaCfg).then(() => {
        // 媒体就绪: 保持 Talking (计时已由 startTimer 驱动)
        // 会话/代数校验: start() 异步期间通话已结束 (对端/本地挂断) →
        // 仅当自己仍是最新代数时才释放 start 过程中已获取的资源 (pc/麦克风),
        // 代数落后 = 新会话已接管 → 不触碰当前媒体 (防 A 迟到 then 拆掉 B 的媒体会话)
        if ((this.info.phase !== CallPhase.Talking || cid !== this.callId) && gen === this.mediaGen) {
          this.getMedia().stop().catch(() => {});
        }
      }).catch((e: Error) => {
        L.warn('Call: 媒体会话启动失败 %{public}s', JSON.stringify(e));
        if (this.info.phase === CallPhase.Talking && cid === this.callId && gen === this.mediaGen) {
          // 媒体失败 → 状态栏提示 (通话仍在信令层进行, 可继续挂断)
          this.info.errorText = rs('call_media_silent', '媒体连接失败，通话可能无声');
          this.emit();
        } else if (gen === this.mediaGen) {
          // 会话已失效且无新会话接管: start 过程中可能已获取 pc/麦克风 → 立即释放
          this.getMedia().stop().catch(() => {});
        }
        // gen 落后 = 已有新会话接管 → 不做处理, 媒体由新会话负责
      });
      this.emit();
      // R19 实况窗: 通话接通 (Talking) → 发布实况窗 (标题「通话中」; 时长/静音由
      // 计时器与 setMuted 联动更新, 结束由 hangUp/Discarded 分支关闭)。
      // 降级: canIUse 不支持/AGC 实况窗权益未开通/发布失败 → 服务内静默, 不影响通话
      // R41 A11: peerId/isVideo 注入 clickAction 跳转载荷 (实况窗点击 → 通话覆盖层)
      LiveViewService.getInstance().startCallLiveView(this.info.peerName, this.info.peerId, this.info.isVideo).catch(() => {});
      return;
    }
    if (stateType === 'callStateDiscarded' || stateType === 'callStateError' || stateType === 'callStateHangingUp') {
      this.stopTimer();
      this.stopRingTimer(); // 通话结束 (远端挂断/失败) → 呼叫/响铃超时取消 (防误挂已结束通话)
      this.stopRinging();   // 通话结束 → 停止来电铃声/振动 (R53 Y05; 远端取消/对方挂断路径)
      this.remoteVideoTrack = undefined; // 通话被远端结束 → 远端视频轨失效 (防 F17b 渲染旧帧)
      this.localVideoTrack = undefined;  // 通话被远端结束 → 本地预览轨失效 (FIX-B4)
      this.mediaCfg = undefined;         // 通话被远端结束 → 媒体视频配置失效 (防新通话前读到旧快照)
      this.invalidateMediaGen();         // B03: 在途 start() 代际失效 (防陈旧流写入当前会话媒体)
      this.getMedia().stop().catch(() => {});
      // 通话被远端结束 → 停止通话 PiP + 清除来电通知 + 关闭通话实况窗 (R19; 幂等, 静默降级)。
      // R64-V3 去直连: 通话 PiP 停止改由 @tgoh/video PiPService 经 CallListener 感知本类
      // phase=Ended (下方 emit) 自行收尾 — 本文件不再直连 PiP (core 禁止 import @tgoh/video)
      LiveViewService.getInstance().stopCallLiveView().catch(() => {});
      Notifier.getInstance().cancelIncomingCall(this.info.peerId);
      if (stateType === 'callStateError') {
        const err = state['error'] as Record<string, Object> | undefined;
        this.info.errorText = err ? (err['message'] as string) : rs('call_failed', '通话失败');
      } else {
        this.info.errorText = '';
      }
      this.info.phase = CallPhase.Ended;
      this.info.durationSec = this.tickingSec();
      this.trackEndedCall(this.callId);
      this.callId = 0;
      this.emit();
    }
  }

  /** 通话计时 */
  private startTimer(): void {
    this.stopTimer();
    this.timer = setInterval(() => {
      if (this.info.phase === CallPhase.Talking) {
        this.info.durationSec++;
        this.emit();
        // R19 实况窗: 时长计时同步 (复用 durationSec, 不另起计时器 — 与通话页/结束
        // 时长三方不错位, REG-31 §4); 服务内静默降级, 每秒一次低于限流 (1003500008)
        LiveViewService.getInstance().updateCallLiveView(this.info.durationSec, this.muted).catch(() => {});
      }
    }, 1000) as number;
  }

  private stopTimer(): void {
    if (this.timer >= 0) {
      clearInterval(this.timer);
      this.timer = -1;
    }
  }

  /** 呼叫/响铃超时计时 (P2 14-call.md:72): Calling/Incoming 期 60s 无人接听自动挂断 —
   *  防对端永不响应/无人接听时 UI 永久停留在「呼叫中/来电」; 期间已转 Talking (接通)
   *  或 Ended (结束) → 超时不动作。风格对齐 startTimer/stopTimer (start 先 stop 幂等) */
  private startRingTimer(): void {
    this.stopRingTimer();
    this.ringTimer = setTimeout(() => {
      this.ringTimer = -1;
      // 仅 Calling/Incoming 期生效 — 超时触发时已接通/已结束则跳过 (防误挂新通话);
      // hangUp 内部 stopRingTimer 看到 -1 无操作, 天然防重复触发
      if (this.info.phase === CallPhase.Calling || this.info.phase === CallPhase.Incoming) {
        const reason: string = this.info.phase === CallPhase.Calling
          ? rs('call_ring_timeout', '对方未接听')
          : rs('call_ring_timeout', '未接听');
        this.hangUp(reason).catch(() => {});
      }
    }, CallController.RING_TIMEOUT_MS) as number;
  }

  private stopRingTimer(): void {
    if (this.ringTimer >= 0) {
      clearTimeout(this.ringTimer);
      this.ringTimer = -1;
    }
  }

  private tickingSec(): number {
    return this.info.durationSec;
  }

  private emit(): void {
    for (const l of this.listeners) {
      try {
        l.onStateChange(this.info);
      } catch (e) {
        // 单个监听异常不影响其他实例
      }
    }
  }
}

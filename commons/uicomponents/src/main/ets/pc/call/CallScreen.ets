import { CallController, CallPhase, CallInfo, CallListener, NotificationCenter, rs, TGEvent, VideoEffects } from '@tgoh/core';
import { notificationManager } from '@kit.NotificationKit';
import { TDLibService } from '@tgoh/core';
import { SYM_PHONE, SYM_PHONE_DOWN, SYM_REFRESH, SYM_SPEAKER_SLASH, SYM_SPEAKER_WAVE, SYM_SWITCH_CAMERA, SYM_VIDEO, SYM_DESKTOP, SYM_PERSON_SQUARE_FILL, SYM_LOCK } from '../common/PCSymbols';
import { ThemeManager } from '../../ui/theme/ThemeManager';
import { avatarColor, avatarColorByName } from '../../ui/theme/AvatarColors';
import { VideoRenderController, ScalingMode } from '@ohos/webrtc';
// 视频轨类型 (libohos_webrtc.so 导出; 与 CallController 同源, 供远端/本地视频轨
// 上抛回调 remoteVideoTrackHandler/localVideoTrackHandler 的公开轨类型契约)
import { MediaStreamTrack } from 'libohos_webrtc.so';
// 扬声器路由 (R50-A1): audio.getAudioManager().getRoutingManager() — 通信设备激活/取消,
// 同群通话 GroupCallPanel.toggleSpeaker 范式 (37h 已落地核验; 官方标注该接口后续版本
// 废弃, 迁移路径见 toggleSpeaker 注释)
import { audio } from '@kit.AudioKit';
import { Logger } from '@tgoh/utils';
import { TGReactionBurst } from './TGReactionBurst';

const L: Logger = Logger.module('CallScreen');

/**
 * 通话视频 surface 控制器 — 复用 @ohos/webrtc 的 VideoRenderController (其
 * onSurfaceCreated 内部自动 renderer.init(surfaceId), onSurfaceDestroyed 自动 release),
 * 覆写 onSurfaceCreated 追加 surface 就绪通知 (仿 MediaViewer.ets:22-32 ViewerSurfaceController
 * 范式: ArkTS 禁方法重赋值, 官方方式为继承覆盖)。
 * 为什么: F17a 上抛的远端视频轨到达与 surface 就绪时序不定 (轨可能先到) →
 * 就绪事件 + 轨道缓存, 两者汇合时才 setVideoTrack 投喂。
 */
class CallVideoSurfaceController extends VideoRenderController {
  private onReadyHandler: ((surfaceId: string) => void) | undefined = undefined;
  setOnReadyHandler(cb: ((surfaceId: string) => void) | undefined): void {
    this.onReadyHandler = cb;
  }
  onSurfaceCreated(surfaceId: string): void {
    super.onSurfaceCreated(surfaceId);
    if (this.onReadyHandler) {
      this.onReadyHandler(surfaceId);
    }
  }
}

/** F25: XComponent id 需全 UI 唯一 — MainWindowOverlays 与 UserProfilePanel 可同时挂载两处
 *  CallScreen (同 peerId 通话), 固定 id 'call-video-remote/local' 会 surface 冲突;
 *  模块级自增序号 + peerId 拼出实例唯一后缀 (见 videoSurfaceIdSuffix) */
let callVideoSurfaceSeq: number = 0;

/** 通话反应浮层渲染项 (R54 F05; id 为实例内自增唯一键, emoji 为浮层文本) */
interface ReactionBurstItem {
  id: number;
  emoji: string;
}

/**
 * 通话界面 — 真实接线 (替代 C1 stub)
 * 状态机: calling → connecting → talking → ended (由 CallController 驱动)
 * 动作: 挂断 = discardCall; 接听 = acceptCall; 静音 = 媒体层静音
 * 说明: 跨端互通需 tgcalls 引擎 (见 CallController 头注释); 当前交付完整
 * 链路骨架 + 标准 WebRTC 媒体管线 (同端联调可用), UI 已是生产形态。
 * 视频通话 (F17b): 远端大画面 + 本地小窗 (XComponent + VideoRenderController),
 * 画面需两台 arm64 真机实机验证。
 * R54 F04 屏幕共享: 「分享屏幕」按钮 (Talking 态) 能力门控渲染 — 当前系统能力
 * 不足 (通话中录屏被系统中断 + ArkTS 录屏无码流输出 + webrtc 无帧注入 API) 恒隐藏,
 * 调研结论与 NAPI 桥解锁路径见 ScreenShareService 头注释。
 */
@ComponentV2
export struct CallScreen {

  /** 对方用户 ID */
  @Param peerId: number = 0;
  /** 对方显示名称 */
  @Param peerName: string = '';
  /** 是否视频通话 (R29-FIX-B2: MainWindow 挂载点已订阅 CallController 回流信令终值 —
   *  呼出 false→ready true 极端翻转后画面不丢; 视频渲染判定 videoSurfaceOn 的 prop 项
   *  以此为准, 与信令层分叉时画面不渲染。UserProfilePanel 挂载点未订阅, 见 R29 遗留) */
  @Param isVideo: boolean = false;
  /** 通话关闭回调 (UI 收起) */
  @Param onEnd: () => void = () => {};

  @Local callPhase: CallPhase = CallPhase.Calling;
  @Local callDuration: number = 0;
  @Local errorText: string = '';
  @Local muted: boolean = false;
  /** R50-A1 (R48 A31 N1 销项): 扬声器路由状态 — 本地乐观镜像, 同群通话
   *  GroupCallPanel.speakerOn; 路由是设备级系统状态, 不经 CallController (与静音不同:
   *  静音是通话语义需媒体层/实况窗联动, 扬声器是纯设备路由, 通话结束随媒体会话释放
   *  不主动复位 — 同群通话面板行为) */
  @Local speakerOn: boolean = false;
  /** F44/Q1-4: 本地摄像头开关渲染镜像 (控制器为唯一来源, 同 muted 范式 — listener
   *  同步 + aboutToAppear 读初值; false = 本地小窗隐藏 + 按钮强调色) */
  @Local videoEnabled: boolean = true;
  /** 背景虚化开关本地镜像 (R54 F06: 控制器透传媒体层, 帧级处理钩子未接入前为空操作;
   *  按钮随 VideoEffects.isCallStreamBlurSupported() 门控隐藏 — 当前恒 false 不可见,
   *  门控翻转后仅需开放此处, 见 toggleBackgroundBlur) */
  @Local backgroundBlurOn: boolean = false;
  /** R55 fix-40 (fix-02 遗留销项): 噪音消除开关本地渲染镜像 — 控制器为唯一来源
   *  (fix-39 契约: setAudioNoiseSuppression 写 CallInfo.noiseSuppressionOn 并 emit
   *  广播, 同 muted 范式 — 多 CallScreen 实例/后挂实例经 listener 同步联动, 跨通话
   *  保留上次状态, 持久化在控制器侧 AppConfig);
   *  初值经 aboutToAppear 读 isAudioNoiseSuppression() (同 muted 初值范式)。 */
  @Local noiseSuppressionOn: boolean = true;
  /** R54 F04: 屏幕共享渲染镜像 (控制器为唯一来源, 同 muted 范式; 当前能力门控恒
   *  false → 按钮不渲染, 字段随 listener 同步保持契约就绪) */
  @Local screenSharing: boolean = false;
  /** 通话结束自动关闭定时器 */
  private autoCloseTimer: number = -1;
  private listener: CallListener = {
    onStateChange: (info: CallInfo) => {
      this.callPhase = info.phase;
      this.callDuration = info.durationSec;
      this.errorText = info.errorText;
      // FIX-B4: 静音图标随控制器状态联动 — PiP 控件/多通话实例改静音 → setMuted emit →
      // 本屏同步 (控制器为静音唯一来源, 本地 State 仅作渲染镜像; 原仅 aboutToAppear 读初值)
      this.muted = info.muted;
      // F44/Q1-4: 摄像头开关图标/本地小窗随控制器状态联动 (多通话实例改开关 → emit →
      // 本屏同步, 同 muted 范式)
      this.videoEnabled = info.videoEnabled;
      // R54 F04: 屏幕共享图标随控制器状态联动 (同 muted 范式; 当前恒 false)
      this.screenSharing = info.screenSharing;
      // R55 fix-40 (fix-02 遗留销项): 噪音消除开关图标随控制器状态联动 — fix-39 契约:
      // CallInfo 增 noiseSuppressionOn 字段, setAudioNoiseSuppression 写入并 emit 广播
      // (同 muted 范式), 后挂 CallScreen 实例/多通话实例改开关 → 本屏同步 (原实现仅
      // 本地乐观镜像不广播, 后挂实例初值与先挂实例分叉)
      this.noiseSuppressionOn = info.noiseSuppressionOn;
      // 通话结束 5s 后自动关闭 (延长停留, 留出再呼时间)
      if (info.phase === CallPhase.Ended) {
        this.scheduleAutoClose();
      }
      // F17b: 进入 Talking 时按通话信息判定媒体视频配置 — 摄像头采集失败等场景媒体层
      // 按纯语音运行 (info.isVideo 为信令层标记; 本地相机权限被拒的静默降级已由
      // R30-FIX-W4 降级事件回流同步为 false, 与媒体层实际一致; 这里以 info.isVideo 为准,
      // 避免读 CallController.mediaCfg 的时序依赖)
      if (info.phase === CallPhase.Talking) {
        this.mediaVideoOn = info.isVideo === true;
      } else {
        // 离开 Talking (挂断/结束) → 复位视频渲染状态; surface 释放由 XComponent 卸载
        // → onSurfaceDestroyed → renderer.release() 自动完成, 此处不手动重复释放
        this.remoteVideoTrack = null;
        this.remoteSurfaceReady = false;
        this.videoActive = false;
        // FIX-B4: 本地预览轨/就绪一并复位 (轨引用随会话终结失效, 防下通话误投喂旧轨)
        this.localVideoTrack = null;
        this.localSurfaceReady = false;
      }
    },
    // R55 fix-40 (fix-02 遗留销项): 反应回显单通道 — fix-39 契约: 对端信令回放
    // (updateNewCallSignalingData react: 载荷) 已收敛为独占 TGEvent.CallReactionReceived
    // 事件通道 (不再 emitReaction), 本回调仅承载本端乐观发出 (sendReaction 内部广播,
    // 不走事件总线) — 恒直接入列, 无重复通道 (原 300ms 去重窗口已删除)
    onReactionReceived: (emoji: string): void => {
      this.pushReaction(emoji);
    },
  };

  // ===== F17b: 视频通话 surface =====
  /** 远端大画面 surface 控制器 (surface 就绪后投喂 F17a 上抛的远端视频轨) */
  private remoteVideoCtl: CallVideoSurfaceController = new CallVideoSurfaceController();
  /** 本地小窗 surface 控制器 (镜像预览 setMirror(true); FIX-B4: 本地预览轨由媒体层
   *  采集完成/切换摄像头后经 localVideoTrackHandler 上抛, 见 onLocalVideoTrack) */
  private localVideoCtl: CallVideoSurfaceController = new CallVideoSurfaceController();
  /** F25: 本实例 XComponent surface id 唯一后缀 (模块级自增 + peerId, 防多实例并存 surface 冲突) */
  @Local videoSurfaceIdSuffix: string = '';
  /** F17a 上抛的远端视频轨缓存 (surface 未就绪时暂存, 就绪后补投喂; null = 无轨) */
  private remoteVideoTrack: MediaStreamTrack | null = null;
  /** 本屏注册的远端视频轨回调引用 (F17b/B03): aboutToAppear 注册, aboutToDisappear 经
   *  clearRemoteVideoTrackHandler 传引用注销 — 多实例共存 (MainWindow/UserProfilePanel
   *  覆盖层) 时防误清后注册者的回调 (单槽覆盖语义下只清自己的槽位) */
  private remoteVideoTrackHandler: ((track: MediaStreamTrack | null) => void) | undefined = undefined;
  /** 远端 surface 是否已就绪 (onSurfaceCreated 到达; 通话结束复位) */
  private remoteSurfaceReady: boolean = false;
  /** 是否渲染视频画面 (远端视频轨到达才置位; 轨始终未到 → 静默降级纯语音 UI, 不崩) */
  @Local videoActive: boolean = false;
  /** F17a 契约: 媒体实际视频配置 (callStateReady 时由 CallController.mediaCfg.is_video 提供) */
  private mediaVideoOn: boolean = false;
  // ===== FIX-B4: 本地预览 (相机采集轨 → 本地小窗 surface) =====
  /** 本地视频轨缓存 (媒体层采集完成/切换摄像头后上抛; surface 未就绪时暂存, 就绪后补投喂) */
  private localVideoTrack: MediaStreamTrack | null = null;
  /** 本地小窗 surface 是否已就绪 (onSurfaceCreated 到达; 通话结束复位) */
  private localSurfaceReady: boolean = false;
  /** 本屏注册的本地视频轨回调引用 (B03 同远端: aboutToAppear 注册, aboutToDisappear 经
   *  clearLocalVideoTrackHandler 传引用注销 — 多实例共存时防误清后注册者的回调) */
  private localVideoTrackHandler: ((track: MediaStreamTrack | null) => void) | undefined = undefined;
  /** 切换摄像头防重入 (切换期间按钮半透明; 失败降级 toast, 不影响通话) */
  @Local switchingCamera: boolean = false;
  // ===== R54 F05: 通话反应浮层 (本端乐观发送 / 远端信令回放 → 上浮淡出) =====
  /** 反应浮层渲染列表 (TGReactionBurst 动画完成经 onDone 按 id 移除) */
  @Local reactionBursts: ReactionBurstItem[] = [];
  /** 浮层实例自增序号 (ForEach 唯一键) */
  private reactionSeq: number = 0;
  /** R55 fix-40 (fix-02 遗留销项): 通话反应回显事件观察回调 — fix-39 契约: 对端信令回放
   *  (updateNewCallSignalingData react: 载荷) 时 CallController post
   *  TGEvent.CallReactionReceived, 载荷 { reaction: string } (独占通道, 不再 emitReaction);
   *  本屏订阅播放浮层 (本端乐观发出不走事件, 由 onReactionReceived listener 负责)。
   *  aboutToAppear 注册 / aboutToDisappear 注销, 范式同 MainWindow callOpenCb (:615)。 */
  private reactionReceivedCb: (data: Object) => void = (data: Object) => {
    try {
      const p = data as Record<string, Object>;
      const emoji: string = (p['reaction'] as string) ?? '';
      if (emoji.length > 0) {
        this.pushReaction(emoji);
      }
    } catch (e) {
      // 载荷解析失败忽略 (事件总线回调异常不得中断其他订阅者, NotificationCenter 同契约)
    }
  };

  /** 结束后停留 5s 再自动关闭 (原 1.5s 延长, 留出再呼时间) */
  private scheduleAutoClose(): void {
    if (this.autoCloseTimer >= 0) return;
    this.autoCloseTimer = setTimeout(() => {
      this.autoCloseTimer = -1;
      this.onEnd();
    }, 5000) as number;
  }

  private clearAutoClose(): void {
    if (this.autoCloseTimer >= 0) {
      clearTimeout(this.autoCloseTimer);
      this.autoCloseTimer = -1;
    }
  }

  aboutToAppear(): void {
    // F25: 生成实例唯一 surface id 后缀 (两处 CallScreen 同时挂载时 XComponent id 防冲突)
    callVideoSurfaceSeq++;
    this.videoSurfaceIdSuffix = String(this.peerId) + '_' + String(callVideoSurfaceSeq);
    const ctl = CallController.getInstance();
    // 静音状态以控制器为唯一来源 (PiP/多通话实例共享): 读初始值, 防 PiP 切换静音后回屏图标不刷新
    this.muted = ctl.isMuted();
    // F44/Q1-4: 摄像头开关状态同样以控制器为唯一来源 (多通话实例共享): 读初始值
    this.videoEnabled = ctl.isVideoEnabled();
    // R55 fix-40 (fix-02 遗留销项): 噪音消除开关初值以控制器为唯一来源 (fix-39 契约
    // isAudioNoiseSuppression, AppConfig 持久化跨通话保留 — 上次关闭后重进通话
    // 开关与媒体层实际状态一致, 防图标与行为分叉; 同 muted 初值范式; 挂载后
    // 后续变更经 listener onStateChange 同步 info.noiseSuppressionOn)
    this.noiseSuppressionOn = ctl.isAudioNoiseSuppression();
    // 来电场景: 当前 phase=Incoming 且本屏 peerId 与来电一致 → 显示接听按钮
    const info = ctl.getInfo();
    if (info.phase === CallPhase.Incoming && info.peerId === this.peerId) {
      this.callPhase = CallPhase.Incoming;
    }
    // F17b: 注册远端视频轨上抛回调 (F17a 契约: CallController.remoteVideoTrackHandler 为公开
    // 可写回调字段, 媒体层 ontrack 收到远端视频轨时调用; 注入模式同 MediaSession.emitSignaling)。
    // B03: 先存引用再注册 — 销毁时经 clearRemoteVideoTrackHandler(引用) 注销, 防多实例共存时
    // 误清后注册者的回调 (单槽覆盖语义下只清自己的槽位)
    this.remoteVideoTrackHandler = (track: MediaStreamTrack | null): void => {
      this.onRemoteVideoTrack(track);
    };
    ctl.remoteVideoTrackHandler = this.remoteVideoTrackHandler;
    // F43: 补读远端视频轨初值 (对称本地轨补读, R48 A32 Q1-3) — 冷启动接听等场景轨先于本屏
    // 到达时上抛回调已错过, 不补读 → 远端画面静默丢失; 经 onRemoteVideoTrack 走同一套
    // 置位渲染 + 汇合投喂 (surface 未就绪时由就绪回调补投喂)
    const curRemote: MediaStreamTrack | undefined = ctl.getRemoteVideoTrack() as MediaStreamTrack | undefined;
    if (curRemote !== undefined) {
      this.onRemoteVideoTrack(curRemote);
    }
    // FIX-B4: 注册本地视频轨上抛回调 (媒体层采集完成/切换摄像头时调用; 契约同远端)。
    // 页面打开时若采集已完成 (Talking 后才挂载本屏) → getLocalVideoTrack 补读初值防漏投喂
    // (需真机验证: 补读轨在 surface 未就绪时由就绪回调补投喂, 见 localVideoCtl onSurfaceCreated)
    this.localVideoTrackHandler = (track: MediaStreamTrack | null): void => {
      this.onLocalVideoTrack(track);
    };
    ctl.localVideoTrackHandler = this.localVideoTrackHandler;
    const curLocal: MediaStreamTrack | undefined = ctl.getLocalVideoTrack();
    if (curLocal !== undefined) {
      this.localVideoTrack = curLocal;
    }
    // 视频 surface 就绪回调: 远端大画面就绪后投喂轨道 (轨可能先到, 由缓存补投喂);
    // 本地小窗就绪后设自拍镜像 + 等比适配 (需真机验证 setMirror/setScalingMode 生效)
    this.remoteVideoCtl.setOnReadyHandler((surfaceId: string): void => {
      this.remoteSurfaceReady = true;
      this.feedRemoteVideoTrack();
    });
    this.localVideoCtl.setOnReadyHandler((surfaceId: string): void => {
      this.localVideoCtl.setMirror(true);
      this.localVideoCtl.setScalingMode(ScalingMode.AspectFit);
      // FIX-B4: 就绪标记 + 汇合投喂 (采集完成可能早于挂载, 轨由缓存补投喂;
      // 切换摄像头后新轨经 handler 重投喂)
      this.localSurfaceReady = true;
      this.feedLocalVideoTrack();
    });
    ctl.setListener(this.listener);
    // R55 fix-40 (fix-02 遗留销项): 通话反应回显事件订阅 (fix-39 契约
    // TGEvent.CallReactionReceived 载荷 { reaction: string }, 仅对端信令回放发布 —
    // 本端乐观发出走 listener onReactionReceived, 两通道互不重复);
    // 观察回调经 as () => void 适配 EventCallback 变参签名, 范式同 MainWindow callOpenCb
    // 注册; 配对注销见 aboutToDisappear
    NotificationCenter.getInstance().observe(TGEvent.CallReactionReceived, this.reactionReceivedCb as () => void);
    // 主题取色: build 内直读 ThemeManager.instance.colors (全局 @ObservedV2+@Trace 单例,
    // colors 整对象替换自动驱动依赖组件刷新 — r52/22-theme 实测 V1 组件消费亦生效;
    // 原 1s setInterval 轮询兜底 (themeTag 死状态, build 未引用) 已移除)
  }

  aboutToDisappear(): void {
    this.clearAutoClose();
    const ctl = CallController.getInstance();
    // 退订传监听实例本身 (CallController 按 indexOf 对象删除, 非 LIFO 销毁顺序
    // 不会误弹他人监听; 传 undefined 的旧式栈退订已废弃)
    ctl.setListener(this.listener);
    // R55 fix-40 (fix-02 遗留销项): 通话反应回显事件退订 (与 aboutToAppear observe 成对,
    // 防组件销毁后事件进死对象; NotificationCenter.remove 按回调引用删除, 多实例共存
    // 时只清自己的槽位)
    NotificationCenter.getInstance().remove(TGEvent.CallReactionReceived, this.reactionReceivedCb as () => void);
    // 挂断兜底: 组件被销毁 (Esc/返回键/切号/关面板) 时通话仍活跃 → 主动挂断,
    // 防"无声无 UI"悬挂 (来电场景带 isBusy=true 占线语义)。
    // 仅当"最后一个"监听实例销毁 (监听栈已空) 才挂断 — 否则 UserProfilePanel
    // 关面板会把 MainWindow 正在显示的同 peerId 通话误挂 (本屏退订按对象删除,
    // 栈中还有主窗口实例时不动通话); 再校验本屏 peerId 与全局通话一致,
    // 防止旧屏销毁时误挂断新通话
    if (ctl.listenerCount() === 0) {
      const info = ctl.getInfo();
      if (info.peerId === this.peerId &&
        (info.phase === CallPhase.Calling || info.phase === CallPhase.Incoming ||
          info.phase === CallPhase.Connecting || info.phase === CallPhase.Talking)) {
        if (info.phase === CallPhase.Incoming) {
          this.cancelCallNotification();
        }
        ctl.hangUp('', info.phase === CallPhase.Incoming).catch(() => {});
      }
    }
    // F17b: 注销远端视频轨回调 (防组件销毁后回调进死对象) + 复位视频状态;
    // surface 资源由 XComponent 卸载 → onSurfaceDestroyed → renderer.release() 自动释放
    // B03: 传引用注销 (所有权校验) — 槽内已被后注册实例接管时不动, 防误清存活实例回调
    ctl.clearRemoteVideoTrackHandler(this.remoteVideoTrackHandler);
    this.remoteVideoTrack = null;
    this.remoteSurfaceReady = false;
    this.videoActive = false;
    // FIX-B4: 注销本地视频轨回调 (B03 同远端, 传引用) + 复位本地预览状态
    ctl.clearLocalVideoTrackHandler(this.localVideoTrackHandler);
    this.localVideoTrack = null;
    this.localSurfaceReady = false;
    // R54 F05: 反应浮层随本屏销毁清空 (动画 onDone 不再可达, 防残留实例)
    this.reactionBursts = [];
  }

  private stateLabel(): string {


    switch (this.callPhase) {
      case CallPhase.Calling: return rs('call_calling', '正在呼叫…');
      // 视频来电 📹 标注 (文案对齐 Notifier.ets:451 '📹 视频通话')
      case CallPhase.Incoming: return this.isVideo ? rs('call_video_incoming', '📹 视频通话来电…') : rs('call_incoming', '来电…');
      case CallPhase.Connecting: return rs('call_connecting', '正在连接…');
      case CallPhase.Talking: {
        // R49 F42: 断线/媒体失败提示优先 — 网络断开、媒体连接失败等 errorText 在通话中
        // 可见 (原实现仅 Ended 分支显示, Talking 期提示不可见, call_media_silent 同受
        // 影响; 断线提示经此状态行展示, 网络恢复后 errorText 清空自动还原)
        if (this.errorText.length > 0) {
          return this.errorText;
        }
        // 视频通话中标识 + 时长 (FIX-N4: 判定改用 mediaVideoOn 信令终值 — 与 videoSurfaceOn
        // 渲染条件同源, 防止信令 is_video 修正 (对端降级) 后文案仍显示视频标记; 呼出/来电
        // 阶段无 Talking 文案, mediaVideoOn 已由 listener 在 Talking 时同步, 无时序依赖)
        const t: string = this.fmtDuration(this.callDuration);
        return this.mediaVideoOn ? rs('call_video_talking', '📹 视频通话中 · ') + t : t;
      }
      case CallPhase.Ended: return this.errorText.length > 0 ? this.errorText : rs('call_ended', '通话已结束');
      default: return '';
    }
  }

  // ===== F17b: 视频 surface 渲染 =====
  /** 视频画面渲染条件 — 视频通话 + Talking + 媒体视频配置 + 远端轨可用
   *  (轨未到/媒体降级 → false → 静默降级纯语音 UI, 不崩) */
  private videoSurfaceOn(): boolean {
    return this.isVideo && this.mediaVideoOn && this.videoActive &&
      this.callPhase === CallPhase.Talking;
  }

  /** F17a 上抛的远端视频轨处理 — null = 轨释放 (降级纯语音); 有轨 → 置位渲染 + 补投喂。
   *  本地小窗轨道: F17a 契约仅上抛远端轨, 本地预览轨未提供 (需真机验证; 后续扩展) */
  private onRemoteVideoTrack(track: MediaStreamTrack | null): void {
    if (track === null) {
      this.remoteVideoTrack = null;
      this.videoActive = false;
      return;
    }
    this.remoteVideoTrack = track;
    // 轨到达 → 启用视频画面 (渲染条件还要求 isVideo/媒体视频配置/Talking, 见 videoSurfaceOn)
    this.videoActive = true;
    this.feedRemoteVideoTrack();
  }

  /** 远端 surface 就绪 + 轨道缓存汇合时投喂 (两者时序不定, 以缓存为准) */
  private feedRemoteVideoTrack(): void {
    if (this.remoteSurfaceReady && this.remoteVideoTrack !== null) {
      this.remoteVideoCtl.setVideoTrack(this.remoteVideoTrack);
    }
  }

  // ===== FIX-B4: 本地预览轨投喂 + 切换摄像头 =====
  /** 本地视频轨处理 — 媒体层采集完成/切换摄像头后上抛; null = 轨释放 (仅会话终结,
   *  由 listener 状态复位覆盖) */
  private onLocalVideoTrack(track: MediaStreamTrack | null): void {
    if (track === null) {
      this.localVideoTrack = null;
      return;
    }
    this.localVideoTrack = track;
    this.feedLocalVideoTrack();
  }

  /** 本地 surface 就绪 + 轨道缓存汇合时投喂 (镜像预览; 与远端渲染同套缓存汇合范式) */
  private feedLocalVideoTrack(): void {
    if (this.localSurfaceReady && this.localVideoTrack !== null) {
      this.localVideoCtl.setVideoTrack(this.localVideoTrack);
    }
  }

  /** 切换摄像头 (前后摄翻转; 媒体层重采集 facingMode + replaceTrack;
   *  失败/设备不支持 → 降级 toast 提示, 通话媒体不受影响) */
  private async switchCamera(): Promise<void> {
    if (this.switchingCamera) return;
    this.switchingCamera = true;
    try {
      await CallController.getInstance().switchCamera();
    } catch (e) {
      // getPromptAction().showToast: 官方语义 — UIContext 上下文轻提示 (组件内取上下文绑定本窗口,
      // 优于全局 promptAction.showToast, 其 API 12+ 弃用, kit-arkui.md §4.3); 同步 fire-and-forget,
      // 无返回语义, 窗口销毁后调用无 UI 输出 (本文件另有 2 处同款: 接听失败/再呼失败)
      this.getUIContext().getPromptAction().showToast({ message: rs('call_switch_camera_failed', '切换摄像头失败') });
    } finally {
      this.switchingCamera = false;
    }
  }

  private fmtDuration(sec: number): string {
    const h: number = Math.floor(sec / 3600);
    const mm: number = Math.floor((sec % 3600) / 60);
    const ss: number = sec % 60;
    // 超 1 小时用 h:mm:ss (PC 语义); 原 mm:ss 上限 99 分钟溢出 (100:00 分钟无前缀补零)
    if (h > 0) {
      return h + ':' + (mm < 10 ? '0' + mm : String(mm)) + ':' + (ss < 10 ? '0' + ss : String(ss));
    }
    return (mm < 10 ? '0' + mm : String(mm)) + ':' + (ss < 10 ? '0' + ss : String(ss));
  }

  private async hangUp(): Promise<void> {
    const wasIncoming = this.callPhase === CallPhase.Incoming;
    // 拒接来电 → discardCall(isBusy=true) (tdesktop 占线语义)
    await CallController.getInstance().hangUp('', wasIncoming);
    if (wasIncoming) {
      // 拒绝来电: 通知栏来电通知清除
      this.cancelCallNotification();
    }
    this.onEnd();
  }

  private acceptCall(): void {
    CallController.getInstance().accept().catch(() => {
      this.getUIContext().getPromptAction().showToast({ message: rs('call_accept_failed', '接听失败') });
    });
    this.cancelCallNotification();
  }

  private toggleMute(): void {
    // 控制器为静音唯一来源 (PiP 控件/多通话实例共享), 本地 State 仅作渲染镜像
    this.muted = !CallController.getInstance().isMuted();
    CallController.getInstance().setMuted(this.muted);
  }

  /** R50-A1 (R48 A31 N1 销项): 1:1 通话扬声器切换 — audioRoutingManager
   *  setCommunicationDevice(SPEAKER, active) 激活/取消通信设备, 通话音频
   *  (WebRTCMediaSession ADM 渲染流 STREAM_USAGE_VOICE_COMMUNICATION, rendererUsage=6)
   *  随系统路由到扬声器/交还默认 (无外设时默认听筒)。
   *  同群通话 GroupCallPanel.toggleSpeaker 范式 (:522-532, 37h 已落地核验): 路由为
   *  设备级状态, 本地 @State 乐观镜像即可 — 不经 CallController/媒体层 (与静音不同,
   *  静音是通话语义需 setMuted 联动实况窗)。失败 (设备不支持/系统拒绝) → toast 提示,
   *  通话媒体不受影响。
   *  ⚠️ 官方标注 setCommunicationDevice "因功能设计变化, 后续版本废弃, 不建议使用" —
   *  迁移路径: AudioSessionManager.setDefaultOutputDevice (API 20+, 应用级内置设备
   *  切换) / AVCastPicker (通话外设切换组件), 版本升级时评估。
   *  【真机】VOICE_COMMUNICATION 场景 setCommunicationDevice 路由生效性需真机验证
   *  (扬声器是否实际接管渲染流; 听筒/外放切换与 ADM 低延迟模式交互)。
   */
  private async toggleSpeaker(): Promise<void> {
    const target: boolean = !this.speakerOn;
    try {
      const mgr = audio.getAudioManager().getRoutingManager();
      await mgr.setCommunicationDevice(audio.CommunicationDeviceType.SPEAKER, target);
      this.speakerOn = target;
    } catch (e) {
      L.warn('CallScreen: 扬声器路由失败 %{public}s', JSON.stringify(e));
      this.getUIContext().getPromptAction().showToast({ message: rs('call_speaker_failed', '扬声器切换失败') });
    }
  }

  /** F44/Q1-4: 本地摄像头开关 (视频通话中; 关闭 = 发送轨 enabled=false 停发 +
   *  本地小窗隐藏, 对端画面冻结; 开启 = 恢复发送, 瞬时恢复 — 轨道未销毁)。
   *  控制器为唯一来源 (多通话实例共享), 本地 State 仅作渲染镜像, 同静音范式 */
  private toggleVideo(): void {
    this.videoEnabled = !CallController.getInstance().isVideoEnabled();
    CallController.getInstance().setVideoEnabled(this.videoEnabled);
  }

  /**
   * 背景虚化开关 (R54 F06): 控制器透传媒体层存状态 — 帧级处理钩子未接入前为诚实
   * 空操作 (不伪装生效); 按钮随能力门控显示 (当前 VideoEffects.isCallStreamBlurSupported()
   * 恒 false → 按钮不可见, 能力评估/降级方案见 docs/audit/r53/fix/status-F06.md)。
   * 本地 State 乐观镜像即可 (同 toggleSpeaker 设备级状态范式 — 无第二消费方, 不广播)。
   */
  private toggleBackgroundBlur(): void {
    this.backgroundBlurOn = !this.backgroundBlurOn;
    CallController.getInstance().setBackgroundBlurEnabled(this.backgroundBlurOn);
  }

  /**
   * R55 fix-40 (fix-02 遗留销项): 噪音消除开关 — 控制器透传媒体层重建 AudioConstraints
   * (fix-39 契约 CallController.setAudioNoiseSuppression(enabled): 写
   * CallInfo.noiseSuppressionOn → emit 广播 → 存状态 → AppConfig KV 持久化 → 媒体可达时
   * restartMediaForAudioProcessing 重建会话, 通话建立时经 mediaCfg['audio_processing']
   * 应用; getUserMedia constraints.noiseSuppression 动态切换)。
   * ⚠️ fix-03 已标注 (status-fix-03.md §3): Talking 期切换触发媒体会话重建 → 音频短暂
   * 中断; 重建失败 → 状态栏 call_media_silent 提示 (媒体可能无声); 反复相同值零副作用。
   * 控制器为唯一来源 (多 CallScreen 实例共享, 同静音范式), 本地 @State 仅作渲染镜像:
   * 本方法乐观覆写本地镜像 + 控制器广播回流覆盖 (emit → listener → 本镜像, 同值幂等,
   * 无回跳); Toggle.onChange 回调传开关终值, 以组件交互态为准。
   */
  private toggleNoiseSuppression(on: boolean): void {
    this.noiseSuppressionOn = on;
    CallController.getInstance().setAudioNoiseSuppression(on);
  }

  /**
   * R54 F04: 屏幕共享开关 — 控制器为唯一来源 (同静音/摄像头范式)。当前能力门控
   * (CallController.screenShareSupported, 透传 ScreenShareService.isInCallSharingSupported)
   * 恒 false → 按钮不渲染, 本方法仅作门控翻转后的执行路径; 能力不足时控制器已在
   * 状态栏置「当前设备不支持屏幕共享」提示 (Talking 期 errorText), 本地镜像不翻转
   * (listener 随 emit 同步, 与控制器保持一致)
   */
  private async toggleScreenShare(): Promise<void> {
    const ctl = CallController.getInstance();
    const target: boolean = !ctl.getInfo().screenSharing;
    const ok: boolean = await ctl.setScreenSharingEnabled(target);
    if (ok) {
      this.screenSharing = target;
    }
  }

  // ==================== 通话反应 (R54 F05) ====================

  /**
   * 发送通话反应 (❤️ 按钮): CallController.sendReaction — 经 TDLib 信令通道
   * (sendCallSignalingData) 传自定载荷, 仅同端联调可达 (真实端无法解析, 与本 fork
   * 通话整体限制同源, 见 CallController 头注释)。回显双通道 (R55 fix-40 收敛后):
   * 本端乐观发出 → 控制器内部广播 → 本屏 onReactionReceived (独占, 无去重窗口);
   * 对端 updateNewCallSignalingData 回放 → 控制器独占 post TGEvent.CallReactionReceived
   * (本屏 reactionReceivedCb, fix-39 契约已移除回放分支的 emitReaction)。本地乐观浮层
   * 由 sendReaction 内部广播触发, 不在此重复 push。 */
  private sendReaction(): void {
    CallController.getInstance().sendReaction('❤️');
  }

  /** 反应浮层入列 (本端乐观 + 远端回放共用; 动画完成经 onDone 按 id 移除, 防无限堆积) */
  private pushReaction(emoji: string): void {
    this.reactionSeq++;
    const item: ReactionBurstItem = { id: this.reactionSeq, emoji: emoji };
    const list: ReactionBurstItem[] = this.reactionBursts.slice();
    list.push(item);
    this.reactionBursts = list;
  }

  /** 反应浮层移除 (TGReactionBurst.onDone; 列表重建驱动 @Local 刷新) */
  private removeReaction(id: number): void {
    this.reactionBursts = this.reactionBursts.filter((it: ReactionBurstItem): boolean => it.id !== id);
  }

  /** 通话结束后再呼 — 复用 CallController.startCall 重新呼出 */
  private async redial(): Promise<void> {
    this.clearAutoClose();
    // 重呼前重置静音 — 上一通的静音状态不带到新通话 (控制器单源);
    // 与 startCall 门控同条件 (Idle/Ended) 才重置, 防误清其它进行中通话的静音
    const ctl = CallController.getInstance();
    const ph: CallPhase = ctl.getInfo().phase;
    if (ph === CallPhase.Idle || ph === CallPhase.Ended) {
      ctl.setMuted(false);
      this.muted = false;
    }
    const ok = await ctl.startCall(this.peerId, this.peerName, this.isVideo);
    if (!ok) {
      // 控制器非空闲 (如已有新通话抢占) → 提示并恢复自动关闭兜底
      this.getUIContext().getPromptAction().showToast({ message: rs('call_redial_failed', '当前无法重新呼叫') });
      this.scheduleAutoClose();
    }
  }

  private cancelCallNotification(): void {
    // 来电通知 id = 2000 + peerId%1000 (+ 账号偏移每账号 1000 槽, 与 Notifier.incomingCallId
    // 一致; R52 X33: 偏移 100000→1000, 原多账号段落入消息 hash 段会与消息通知互覆),
    // 接听/拒绝后清除
    const acct = TDLibService.getInstance().getActiveIndex();
    // notificationManager.cancel(id): 官方语义 — 按通知 id 取消已发布通知 (Promise<void>);
    // id 必须与发布时完全一致 (含账号偏移), 否则取消不生效; 失败 .catch 静默 (通知已消失场景)
    notificationManager.cancel(2000 + (this.peerId % 1000) + acct * 1000).catch(() => {});
  }

  build() {
    Stack() {
      // F17b: 视频画面 (视频通话 + Talking + 远端轨可用; 无轨静默降级纯语音 UI, 不崩)
      if (this.videoSurfaceOn()) {
        // 远端大画面 (全屏; F17a 上抛的远端视频轨 → surface 就绪后 setVideoTrack)
        XComponent({ id: 'call-video-remote_' + this.videoSurfaceIdSuffix, type: XComponentType.SURFACE, controller: this.remoteVideoCtl })
          .width('100%')
          .height('100%')
          .backgroundColor(Color.Black)
        // 本地小窗 (右上角; 镜像预览 setMirror(true); 等比适配防变形; 需真机验证)
        // F44/Q1-4: 摄像头关闭 (videoEnabled=false) 时本地小窗隐藏 — 与发送轨停发
        // 同步 (轨道 enabled=false 画面冻结, 保留小窗无意义)
        if (this.videoEnabled) {
          XComponent({ id: 'call-video-local_' + this.videoSurfaceIdSuffix, type: XComponentType.SURFACE, controller: this.localVideoCtl })
            .width(120)
            .height(160)
            // R6-8: 原 position({right,top}) 是 Edges 键混写被丢弃 → 小窗落正中;
            // markAnchor 右上角贴父容器右上, 内收 16vp (真机验证范式)
            .position({ x: '100%', y: 0 })
            .markAnchor({ x: '100%', y: 0 })
            .offset({ x: -16, y: 16 })
            .borderRadius(12)
            .clip(true)
            .backgroundColor(Color.Black)
        }
      }
      Column() {
        // 顶部: 对方头像 + 名称 + 状态 (视频画面模式下隐藏, 画面全屏)
        if (this.videoSurfaceOn()) {
          // 视频模式占位: 撑开让底部按钮区保持贴底
          Blank()
            .layoutWeight(1)
        } else {
          Column() {
            Text(this.peerName.length > 0 ? this.peerName.charAt(0).toUpperCase() : '?')
              .fontSize(48)
              .fontColor(Color.White)
              .width(120)
              .height(120)
              .textAlign(TextAlign.Center)
              .backgroundColor(this.peerId !== 0 ? avatarColor(this.peerId) : avatarColorByName(this.peerName))
              .borderRadius(60)
            Text(this.peerName.length > 0 ? this.peerName : rs('unknown_user', '未知用户'))
              .fontSize(24)
              .fontColor(ThemeManager.instance.colors.textPrimary)
              .margin({ top: 16 })
            Text(this.stateLabel())
              .fontSize(14)
              .fontColor($r('app.color.pc_text_secondary'))
              .margin({ top: 8 })
          }
          .layoutWeight(1)
          .justifyContent(FlexAlign.Center)
        }

        // ===== R55 fix-02/fix-40: 通话设置区 (仅 Talking 显示; 视频画面模式下悬浮于画面上方) =====
        // 加密指示 (T2-3): 1:1 通话端到端加密 — TDLib call 对象无 is_encrypted 字段
        // (td_api.tl:7185 call = id/unique_id/user_id/is_outgoing/is_video/state), 通话
        // 协议层恒 E2E 加密 (Telegram 通话本质), CallScreen 仅承载 1:1 私聊通话 →
        // 接通即展示锁 + 文案 (官方移动端通话屏同款); 群通话无此指示 (GroupCallPanel)
        if (this.callPhase === CallPhase.Talking) {
          Column() {
            Row({ space: 6 }) {
              SymbolGlyph(SYM_LOCK)
                .fontSize(13)
                .fontColor([$r('app.color.pc_text_secondary')])
              Text(rs('call_e2e_encrypted', '此通话是端到端加密的'))
                .fontSize(12)
                .fontColor($r('app.color.pc_text_secondary'))
            }
            .width('100%')
            .height(30)
            .justifyContent(FlexAlign.Center)
            Divider()
              .color($r('app.color.pc_divider'))
            // 噪音消除开关 (T1-2): 开关本地渲染镜像 + 控制器透传媒体层重建
            // AudioConstraints (fix-39 契约 setAudioNoiseSuppression + info.noiseSuppressionOn
            // emit 广播跨屏联动; 详见 toggleNoiseSuppression)
            Row({ space: 12 }) {
              Text(rs('call_noise_suppression', '噪音消除'))
                .fontSize(14)
                .fontColor(ThemeManager.instance.colors.textPrimary)
              Blank()
              // Toggle: 官方语义 — 开关组件, ToggleType.Switch 为胶囊样式; isOn 仅作初始值,
              // 交互后内部自持状态经 onChange(isOn) 回调终值 (组件交互态为唯一来源, 以回调
              // 覆写本地镜像); selectedColor 为开启态主题色
              Toggle({ type: ToggleType.Switch, isOn: this.noiseSuppressionOn })
                .onChange((on: boolean) => { this.toggleNoiseSuppression(on); })
                .selectedColor($r('app.color.pc_accent'))
                .accessibilityText(this.noiseSuppressionOn ? rs('call_noise_suppression_off', '关闭噪音消除') : rs('call_noise_suppression_on', '开启噪音消除'))
            }
            .width('100%')
            .height(42)
            .padding({ left: 16, right: 12 })
          }
          .width(280)
          .backgroundColor($r('app.color.pc_text_hint'))
          .borderRadius(14)
          .margin({ bottom: 28 })
        }

        // 底部按钮区
        Row({ space: 40 }) {
          // F44/Q1-4: 摄像头开关 (视频画面中才显示; 关闭 = 发送轨 enabled=false 停发 +
          // 本地小窗隐藏 (对端画面冻结); 开启 = 瞬时恢复。按钮范式同静音: 图标 +
          // 关闭态强调色底 + 白图标, 无 video_slash 符号 (SDK 符号表实测仅官方笔误
          // 'video_slasj_fill', 不可用 — PCSymbols 头注释惯例) )
          if (this.videoSurfaceOn()) {
            Row() {
              SymbolGlyph(SYM_VIDEO)
                .fontSize(28)
                .fontColor([this.videoEnabled ? ThemeManager.instance.colors.textPrimary : Color.White])
            }
            .width(64)
            .height(64)
            .justifyContent(FlexAlign.Center)
            .backgroundColor(this.videoEnabled ? $r('app.color.pc_text_hint') : $r('app.color.pc_accent'))
            .borderRadius(32)
            .onClick(() => { this.toggleVideo(); })
            .accessibilityText(this.videoEnabled ? rs('call_video_off', '关闭摄像头') : rs('call_video_on', '开启摄像头'))
          }
          // 切换摄像头 (视频画面中才显示; FIX-B4: 前后摄翻转, 切换期间半透明防重入)
          if (this.videoSurfaceOn()) {
            Row() {
              // SymbolGlyph: 官方语义 — 系统符号矢量渲染 (PCSymbols 导出的 $r('sys.symbol.*') 资源,
              // 符号名编译期校验); fontSize 控制符号尺寸, fontColor 数组单色着色随主题
              SymbolGlyph(SYM_SWITCH_CAMERA)
                .fontSize(28)
                .fontColor([ThemeManager.instance.colors.textPrimary])
                .opacity(this.switchingCamera ? 0.4 : 1)
            }
            .width(64)
            .height(64)
            .justifyContent(FlexAlign.Center)
            .backgroundColor($r('app.color.pc_text_hint'))
            .borderRadius(32)
            .onClick(() => { this.switchCamera(); })
            .accessibilityText(rs('call_switch_camera', '切换摄像头'))
          }
          // 背景虚化 (R54 F06: 视频画面中才显示 + 能力门控 — 通话媒体管线无帧级处理
          // 钩子 (webrtc.d.ts VideoSource 无帧回调/帧注入), 门控当前恒 false → 按钮
          // 不渲染, 属文档化降级 (评估详表 status-F06.md); 门控翻转 (媒体层帧处理器
          // 接线) 后按钮即现, 范式同上方切换摄像头按钮)
          if (this.videoSurfaceOn() && VideoEffects.isCallStreamBlurSupported()) {
            Row() {
              SymbolGlyph(SYM_PERSON_SQUARE_FILL)
                .fontSize(28)
                .fontColor([this.backgroundBlurOn ? Color.White : ThemeManager.instance.colors.textPrimary])
            }
            .width(64)
            .height(64)
            .justifyContent(FlexAlign.Center)
            .backgroundColor(this.backgroundBlurOn ? $r('app.color.pc_accent') : $r('app.color.pc_text_hint'))
            .borderRadius(32)
            .onClick(() => { this.toggleBackgroundBlur(); })
            .accessibilityText(this.backgroundBlurOn ? rs('call_blur_off', '关闭背景虚化') : rs('call_blur_on', '开启背景虚化'))
          }
          // 静音 (通话中才可操作)
          if (this.callPhase === CallPhase.Talking) {
            Row() {
              SymbolGlyph(this.muted ? SYM_SPEAKER_SLASH : SYM_SPEAKER_WAVE)
                .fontSize(28)
                // 未静音灰底 → 图标色随主题 (浅色下白图标不可读); 静音强调色底 → 白图标
                .fontColor([this.muted ? Color.White : ThemeManager.instance.colors.textPrimary])
            }
            .width(64)
            .height(64)
            .justifyContent(FlexAlign.Center)
            .backgroundColor(this.muted ? $r('app.color.pc_accent') : $r('app.color.pc_text_hint'))
            .borderRadius(32)
            .onClick(() => { this.toggleMute(); })
            .accessibilityText(this.muted ? rs('call_unmute', '取消静音') : rs('call_mute', '静音'))
          }
          // 扬声器 (R50-A1: 1:1 通话扬声器切换, 同群通话 GroupCallPanel 范式 — 开启
          // 强调色底 + 白图标, 关闭灰底 + 主题色图标; 仅 Talking 态显示, 同静音按钮)
          if (this.callPhase === CallPhase.Talking) {
            Row() {
              SymbolGlyph(SYM_SPEAKER_WAVE)
                .fontSize(28)
                .fontColor([this.speakerOn ? Color.White : ThemeManager.instance.colors.textPrimary])
            }
            .width(64)
            .height(64)
            .justifyContent(FlexAlign.Center)
            .backgroundColor(this.speakerOn ? $r('app.color.pc_accent') : $r('app.color.pc_text_hint'))
            .borderRadius(32)
            .onClick(() => { this.toggleSpeaker(); })
            .accessibilityText(rs('call_speaker', '扬声器'))
          }
          // R54 F04: 分享屏幕 (仅能力门控通过时渲染 — 当前恒隐藏, 零 UX 回归;
          // 调研结论与解锁路径见 ScreenShareService 头注释: 系统通话中断录屏 +
          // ArkTS 录屏仅文件输出 + webrtc 无外部帧注入, NAPI 桥落地后随
          // screenShareSupported() 自动点亮, 按钮范式同扬声器: 开启强调色底+白图标)
          if (this.callPhase === CallPhase.Talking && CallController.getInstance().screenShareSupported()) {
            Row() {
              SymbolGlyph(SYM_DESKTOP)
                .fontSize(28)
                .fontColor([this.screenSharing ? Color.White : ThemeManager.instance.colors.textPrimary])
            }
            .width(64)
            .height(64)
            .justifyContent(FlexAlign.Center)
            .backgroundColor(this.screenSharing ? $r('app.color.pc_accent') : $r('app.color.pc_text_hint'))
            .borderRadius(32)
            .onClick(() => { this.toggleScreenShare(); })
            .accessibilityText(this.screenSharing ? rs('call_screen_share_stop', '停止分享屏幕') : rs('call_screen_share', '分享屏幕'))
          }
          // 通话反应 (R54 F05: ❤️ 按钮 — 官方移动端通话屏同款; 控制器经 TDLib 信令
          // 通道发自定反应载荷 (仅同端联调可达, 见 sendReaction 注释); 仅 Talking
          // 显示, 同静音/扬声器按钮范式)
          if (this.callPhase === CallPhase.Talking) {
            Row() {
              Text('❤️')
                .fontSize(24)
            }
            .width(64)
            .height(64)
            .justifyContent(FlexAlign.Center)
            .backgroundColor($r('app.color.pc_text_hint'))
            .borderRadius(32)
            .onClick(() => { this.sendReaction(); })
            .accessibilityText(rs('call_reaction', '反应'))
          }
          // 挂断 (红色; 尺寸与同行其余按钮统一 64/32, 防 Ended 态 redial 顶替时跳变)
          Row() {
            SymbolGlyph(SYM_PHONE_DOWN)
              .fontSize(28)
              .fontColor([Color.White])
          }
          .width(64)
          .height(64)
          .justifyContent(FlexAlign.Center)
          .backgroundColor($r('app.color.pc_red'))
          .borderRadius(32)
          .onClick(() => { this.hangUp(); })
          .accessibilityText(rs('call_hangup', '挂断'))
          // 接听 (来电时显示; 尺寸与挂断统一 64/32, 与 Incoming 态同行按钮一致)
          if (this.callPhase === CallPhase.Incoming) {
            Row() {
              SymbolGlyph(SYM_PHONE)
                .fontSize(28)
                .fontColor([Color.White])
            }
            .width(64)
            .height(64)
            .justifyContent(FlexAlign.Center)
            .backgroundColor($r('app.color.pc_online'))
            .borderRadius(32)
            .onClick(() => { this.acceptCall(); })
            .accessibilityText(rs('call_answer', '接听'))
          }
          // 再呼 (Ended 态显示: 复用 startCall 重新呼出)
          if (this.callPhase === CallPhase.Ended) {
            Row() {
              SymbolGlyph(SYM_REFRESH)
                .fontSize(28)
                .fontColor([Color.White])
            }
            .width(64)
            .height(64)
            .justifyContent(FlexAlign.Center)
            .backgroundColor($r('app.color.pc_accent'))
            .borderRadius(32)
            .onClick(() => { this.redial(); })
            .accessibilityText(rs('call_redial', '再呼'))
          }
        }
        .margin({ bottom: 60 })
      }
      .width('100%')
      .height('100%')
      // 通话反应浮层 (R54 F05): 顶层覆盖, 居中上浮淡出; 列表非空才挂载 (空 = 零
      // 开销); hitTestBehavior(None) 不拦截下层按钮点击 (AlbumBubble.ets:377 同款)
      if (this.reactionBursts.length > 0) {
        Stack() {
          ForEach(this.reactionBursts, (item: ReactionBurstItem) => {
            TGReactionBurst({
              emoji: item.emoji,
              onDone: (): void => { this.removeReaction(item.id); },
            })
          }, (item: ReactionBurstItem) => String(item.id))
        }
        .width('100%')
        .height('100%')
        .alignContent(Alignment.Center)
        .hitTestBehavior(HitTestMode.None)
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor(ThemeManager.instance.colors.background)
  }
}

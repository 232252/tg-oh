import { TDLibService, TDError } from '../network/TDLibService';
import { TGGcParticipant } from '../model/Models';
import { NotificationCenter, TGEvent } from '../service/NotificationCenter';
import { AppConfig } from '../service/AppConfig';
import { LiveViewService } from './LiveViewService';
import { Logger } from './Logger';
import { rs } from '../service/ResText';
import { ScreenShareService } from './ScreenShareService';

const L: Logger = Logger.module('GroupCallController');

/**
 * ============================================================================
 * 群组通话控制器 (域37 语音聊天与直播, R14-37b) — 状态机 + 参与者列表 + 邀请/定时
 *
 * 定位: 对标 PC calls/group/calls_group_call.cpp 的纯信令/状态部分, 只做:
 *   生命周期 (createVideoChat/joinVideoChat/leaveGroupCall/endGroupCall)
 *   实况窗 (R19 LiveViewKit: Joined 发布「语音聊天」, 时长/成员数/静音联动更新, 离开/结束关闭)
 *   参与者列表 (loadGroupCallParticipants 分页 + updateGroupCallParticipant 维护)
 *   我的发言 (toggleGroupCallParticipantIsMuted 自静音 / PTT / 举手)
 *   邀请链接 (getVideoChatInviteLink, 本 fork 已由 getGroupCallInviteLink 改名)
 *   定时启动 (createVideoChat(start_date) + 倒计时 + startScheduledVideoChat)
 * 复用 CallController (system/CallController.ets) 的调用/事件范式 (单例 + listener
 * 栈 + onUpdate 订阅 + 计时器 emit), 不复制其 1:1 通话逻辑; 媒体管线 (37d
 * GroupCallMediaSession) 经 GroupCallMedia 接口注入, 本文件不 import 媒体实现。
 *
 * 信令依赖 (37a TDLibService 新增, 签名以 td_api.h 核对):
 *   createVideoChat(chatId,title,startDate,isRtmp) → {id}
 *   joinVideoChat(groupCallId,participantId,joinParameters,inviteHash) → {text}
 *   getGroupCall(groupCallId) / loadGroupCallParticipants(groupCallId,limit≤100)
 *   leaveGroupCall(groupCallId) / endGroupCall(groupCallId)
 *   toggleGroupCallParticipantIsMuted(groupCallId,participantId,isMuted)
 *   toggleGroupCallParticipantIsHandRaised(groupCallId,participantId,isHandRaised)
 *   setGroupCallParticipantVolumeLevel(groupCallId,participantId,volumeLevel)
 *   setGroupCallParticipantIsSpeaking(groupCallId,audioSourceId,isSpeaking)
 *   getVideoChatInviteLink(groupCallId,canSelfUnmute) → {url}
 *   getVideoChatRtmpUrl(chatId) → {url, stream_key} (RTMP 推流地址, Y06 收敛)
 *   startScheduledVideoChat / toggleVideoChatMuteNewParticipants
 *   toggleVideoChatEnabledStartNotification / setVideoChatTitle
 *   toggleGroupCallIsMyVideoEnabled / toggleGroupCallIsMyVideoPaused
 *
 * 事件订阅 (td_api.h 实际存在, 任务书提及的 updateGroupCallParticipantIsMuted
 * 不存在 — 参与者静音变化统一走 updateGroupCallParticipant, tl:10700):
 *   updateGroupCall / updateGroupCallParticipant / updateGroupCallParticipants
 *   / updateChatVideoChat (chat 级状态, 入口横幅用)
 *   ⚠️ updateNewCallSignalingData (tl:10738) 为 1:1 通话专用 (call_id), 群组通话
 *   媒体信令走 tgcalls join payload + 通话内数据通道, 不由 TDLib 中转, 不订阅。
 *   R33-FIX-R5 实证: td_api.tl 无群通话信令方法 (全文仅 sendCallSignalingData
 *   tl:14017 / updateNewCallSignalingData tl:10738, 均 1:1 call_id 绑定;
 *   sendVideoChatSignalingData 不存在, 见 report-R33-fix-r5.md §2)。同端联调
 *   信令通道 (emitSignaling/handleSignalingData 无传输层) 未接线 — 传输候选
 *   路径与 tgcalls 替换点说明见该报告 §7。
 *
 * 状态机 (对齐 PC GroupCall::State 裁剪):
 *   Idle → Creating(createVideoChat 已发) | Scheduled(定时已建, 倒计时)
 *        → Joining(joinVideoChat 已发) → Joined(updateGroupCall.is_joined)
 *   Joined/Joining → Ended (leave/end/updateGroupCall.is_active=false)
 *
 * ⚠️ 互操作风险 (与 1:1 通话同源, 诚实标注): @ohos/webrtc 与真实 Telegram 端
 * (tgcalls 二进制协议) 不互通, 群组通话媒体同样仅同端联调可用; 跨端互通需
 * tgcalls 协议兼容 (已知技术债, 见 37d 报告)。本文件为纯信令/状态层, 无媒体依赖,
 * 即使媒体层未接入也可先行联调状态机。
 * ============================================================================
 */

/** 群组通话阶段 (UI 展示 + 控制器流转) */
export enum GroupCallPhase {
  Idle = 0,       // 空闲 (无当前通话)
  Creating = 1,   // 创建中 (createVideoChat 已发, 未收到 updateGroupCall)
  Scheduled = 2,  // 定时通话已创建 (scheduled_start_date 未来, 倒计时中)
  Joining = 3,    // 加入中 (joinVideoChat 已发, 未确认 is_joined)
  Joined = 4,     // 通话中 (updateGroupCall.is_joined=true)
  Ended = 5,      // 已结束/离开
}

/** 群组通话快照 (GroupCallPanel 渲染 + 控制器状态) */
export interface GroupCallInfo {
  phase: GroupCallPhase;
  groupCallId: number;
  chatId: number;
  chatName: string;
  title: string;
  isVideoChat: boolean;   // 视频聊天载体 (群组语音聊天也在此协议内)
  isRtmpStream: boolean;  // 频道 RTMP 直播
  isOwned: boolean;       // 我是否组织者 (决定"结束"按钮显隐)
  canBeManaged: boolean;  // 我可管理 (全员静音/踢人等)
  /** 我的发送者 id (message_sender_id; 正=用户/负=频道; 0=服务端未回灌 — 静音/举手信令目标) */
  messageSenderId: number;
  isMuted: boolean;       // 我的麦克风静音 (UI 初值/同步)
  isHandRaised: boolean;  // 我是否举手
  isJoined: boolean;
  participantCount: number;
  scheduledStartDate: number;
  durationSec: number;
  /** 服务端录制已进行秒数 (groupCall.record_duration, td_api.tl:7052; >0=录制中,
   *  0=未录制; 仅视频聊天支持服务端录制)。R41-A12: updateGroupCall 回灌为权威,
   *  Joined 定时器本地逐秒递增兜底 — 修复 R40 FIX-25 G6 恒 0 (R14-fix37e §6 联动待办①) */
  recordDuration: number;
  /** 录制是否含视频 (groupCall.is_video_recorded; 录制状态条文案「视频/音频录制中」) */
  isVideoRecorded: boolean;
  errorText: string;
  /** 加入返回的 tgcalls join payload (37d 媒体层消费; 同端联调时为 WebRTC SDP 文本) */
  joinPayload: string;
  /** 最近一次拉到的邀请链接 (getVideoChatInviteLink; 空=未拉取) */
  inviteLink: string;
  /** 新参与者默认静音 (管理员设置; UI 开关初值) */
  muteNewParticipants: boolean;
  /** 参与者是否已全量加载 (loadGroupCallParticipants 分页判底; R30 REG-W7 补) */
  loadedAllParticipants: boolean;
  /** 我能否在通话中发消息/反应 (groupCall.can_send_messages, td_api.tl:7052;
   *  反应经「通话内消息」通道发送 — 官方客户端同机制, 见 sendReaction 注释;
   *  updateGroupCall 回灌前为 false, 反应按钮随回灌点亮) */
  canSendMessages: boolean;
}

/** 群组通话状态监听 (GroupCallPanel 订阅) */
export interface GroupCallListener {
  onStateChange: (info: GroupCallInfo) => void;
  /** 参与者列表变化 (增删/说话/静音/举手) — UI 网格刷新 */
  onParticipantsChange: () => void;
  /** 媒体层远端发言状态变化 (FIX-G3 ②: onRemoteAudioLevel 聚合电平 → 阈值滞回判定;
   *  未接线/无远端媒体时不触发) */
  onMediaSpeakingChange?: (speaking: boolean) => void;
}

/** RTMP 推流地址 (getVideoChatRtmpUrl 收敛包装; tl:7012 rtmpUrl: url=推流服务器,
 *  streamKey=推流密钥 — OBS 等外部工具「服务器/串流密钥」两栏分别填入, Y06) */
export interface GroupCallRtmpInfo {
  /** 推流服务器地址 (rtmpUrl.url, 空=未取到) */
  url: string;
  /** 推流密钥 (rtmpUrl.stream_key, 可能为空) */
  streamKey: string;
}

/**
 * 群组通话媒体会话抽象 (37d GroupCallMediaSession 经适配器 GroupCallMediaAdapter
 * 实现, 由面板 setMediaSession 注入 — R30-L2 接线闭环, R31 FIX-G2)。
 * 与 1:1 的 MediaSession (CallController.ets:118) 同构但独立: 群组通话加入时
 * 拿到 join payload 后才启动媒体, 不复制 1:1 的 SDP offer/answer 协商语义。
 * R33-FIX-R5 注: 本接口刻意不含信令管道 (无 emitSignaling/handleSignalingData) —
 * TDLib 无群通话信令中转 API (对照 td_api.tl, 见类头注释); 若自建同端联调传输,
 * 在媒体实现 GroupCallMediaSession 上注入 emitSignaling 并把对端信令路由到
 * handleSignalingData 即可 (tgcalls 替换点, 本接口不变)。
 */
export interface GroupCallMedia {
  /** 加入成功 (拿到 join payload) 后启动媒体 (采集/播放/3A)
   *  @param audioProcessing 3A 处理开关 (R55 L5; undefined=默认开, 对齐原硬编码;
   *   由本控制器 join 时读 AppConfig callAudioNoiseSuppression 传入 — 1:1 降噪开关
   *   同 key, 跨通话共享偏好, 见 CallController.setAudioNoiseSuppression) */
  start(groupCallId: number, payload: string, isMuted: boolean, audioProcessing?: boolean): Promise<void>;
  /** 静音切换 (麦克风轨 enabled 联动; 媒体层实现含 ADM setMicrophoneMute 本地采集静音) */
  setMuted(muted: boolean): void;
  /** FIX-G2 ③: 本地播放音量 0..1 (setGroupCallParticipantVolumeLevel 信令的媒体侧;
   *  @ohos/webrtc ADM 无播放增益接口 — 媒体层降级存值, 见 GroupCallMediaSession) */
  setVolume(volume: number): void;
  /** FIX-G2 ④: 我的视频采集启停 (toggleGroupCallIsMyVideoEnabled 信令的媒体侧;
   *  v1 媒体层无视频管线 — 注释降级仅信令, 见 GroupCallMediaSession) */
  setVideoEnabled(enabled: boolean): void;
  /** 降噪运行时切换 (R55 L5 扩展: 通话中切换降噪 — 媒体层支持时即时应用 ADM 约束
   *  重建, 不支持时控制器降级为「下次 join/rejoin 生效」; undefined=未实现, 调用方
   *  需判空 — 对齐 onLocalAudioLevel 等可选回调范式) */
  setNoiseSuppression?(enabled: boolean): void;
  /** FIX-G2 ②: 本地说话检测回调 (媒体层 onAudioLevel 事件注入, 控制器电平判定后
   *  经 setSpeaking 上报; 未注入=媒体层不挂采样回调) */
  onLocalAudioLevel?: (level: number) => void;
  /** FIX-G3 ①/③: 媒体阶段变化回调 (数值=GroupCallMediaPhase 枚举: 3=Failed/2=Active;
   *  Failed → 控制器媒体降级回读: 强制静音 + 网格 self 静音; Active → 降级复位) */
  onPhaseChange?: (phase: number) => void;
  /** FIX-G3 ②: 远端聚合音量回调 (0..1, CSRC 轮询; → 说话者高亮圈驱动) */
  onRemoteAudioLevel?: (level: number) => void;
  /** 离开/结束 → 释放媒体资源 */
  stop(): Promise<void>;
}

/**
 * 群组通话控制器单例: 订阅 updateGroupCall/updateGroupCallParticipant/
 * updateGroupCallParticipants/updateChatVideoChat, 驱动状态机 + 参与者表,
 * 向 UI (GroupCallPanel) 广播状态。
 */
export class GroupCallController {
  private static instance: GroupCallController;
  /** 状态监听栈 (后挂载者在栈顶; 语义同 CallController.setListener) */
  private listeners: GroupCallListener[] = [];
  private updateCb: (update: Record<string, Object>) => void = () => {};
  private info: GroupCallInfo = {
    phase: GroupCallPhase.Idle, groupCallId: 0, chatId: 0, chatName: '',
    title: '', isVideoChat: false, isRtmpStream: false, isOwned: false,
    canBeManaged: false, messageSenderId: 0, isMuted: false, isHandRaised: false,
    isJoined: false, participantCount: 0, scheduledStartDate: 0, durationSec: 0,
    recordDuration: 0, isVideoRecorded: false,
    errorText: '', joinPayload: '', inviteLink: '', muteNewParticipants: false,
    loadedAllParticipants: false, canSendMessages: false,
  };
  /** 当前通话参与者表 (key: participantId; updateGroupCallParticipant 维护) */
  private participants: Map<number, TGGcParticipant> = new Map();
  /** 参与者名解析缓存 (id → name; 防重复 getUser/getChat 请求) */
  private nameCache: Map<number, string> = new Map();
  /** 会话级 video chat 状态 (key: chatId; updateChatVideoChat 维护; 入口横幅判断活跃通话) */
  private chatVideoChats: Map<number, Record<string, Object>> = new Map();
  /** 最近已结束的通话 id (防迟到 updateGroupCall 回灌被当作当前通话) */
  private endedGroupCallIds: Set<number> = new Set();
  private static readonly MAX_ENDED_TRACK: number = 20;
  private timer: number = -1;
  private subscribed: boolean = false;
  /** 媒体会话 (37d 注入; undefined = 未注入, 状态机照常流转) */
  private media: GroupCallMedia | undefined = undefined;
  /** 分页加载中守卫 (并发去重) */
  private loadingParticipants: boolean = false;
  /** 我的音频源 id (本人参与者条目 audio_source_id; 发言上报用, 0=未收到) */
  private myAudioSourceId: number = 0;
  /** 说话检测: 已上报 speaking=true 的镜像 (防重复上报; 静音/停止说话防抖后复位) */
  private speakingReported: boolean = false;
  /** 说话停止防抖定时器 (电平持续低于阈值 SPEAKING_STOP_MS 后才上报 false) */
  private speakingStopTimer: number = -1;
  /** 说话检测电平阈值 (媒体层 ADM 采样 RMS×3 归一化 0..1; 经验值, 高于即为说话) */
  private static readonly SPEAKING_LEVEL_THRESHOLD: number = 0.1;
  /** 说话停止防抖时长 (ms; 电平连续低于阈值这么久才上报停止, 防抖动误报) */
  private static readonly SPEAKING_STOP_MS: number = 600;
  /** 媒体阶段数值 (GroupCallMediaPhase 枚举值, 经 onPhaseChange 回调透传 —
   *  控制器不 import 媒体实现, 数值契约见 GroupCallMediaSession.ets 定义) */
  private static readonly MEDIA_PHASE_ACTIVE: number = 2;
  private static readonly MEDIA_PHASE_FAILED: number = 3;
  /** 远端发言电平滞回阈值 (onRemoteAudioLevel 聚合电平 0..1; 已发言→低于 OFF 才关,
   *  静默→高于 ON 才开, 防 CSRC 轮询抖动翻转) */
  private static readonly REMOTE_SPEAK_ON: number = 0.08;
  private static readonly REMOTE_SPEAK_OFF: number = 0.03;
  /** 媒体降级标记 (FIX-G3 ③: 媒体层 Failed 后置位 — 麦克风不可用, 静音按钮拒解除,
   *  直到媒体 Active 复位/新通话重置) */
  private mediaFailed: boolean = false;
  /** 远端发言高亮状态 (FIX-G3 ②: 聚合电平滞回判定结果, 变化时经 onMediaSpeakingChange 广播) */
  private mediaSpeaking: boolean = false;
  /** rejoin 守卫 (need_rejoin 自动重连进行中, 防递归: join() await 期间服务端可能再次推
   *  need_rejoin=true, 守卫确保同一通话仅一个 rejoin 在途) */
  private rejoining: boolean = false;
  /** 参与者反应 (key: participantId; updateGroupCallParticipant.reaction 回灌;
   *  TGGcParticipant 模型无 reaction 字段 (Models.ets:740), 本控制器侧 Map 补 —
   *  UI 经 getParticipantReaction 读取, 变化时 onParticipantsChange 刷新) */
  private participantReactions: Map<number, string> = new Map();

  static getInstance(): GroupCallController {
    if (!GroupCallController.instance) {
      GroupCallController.instance = new GroupCallController();
    }
    return GroupCallController.instance;
  }

  /** 公开订阅入口 (幂等触发 ensureSubscribed; 供 EntryAbility 启动期调用, 范式同
   *  CallController.ensureSubscribedNow — 冷启动即有来电/通话事件可达) */
  ensureSubscribedNow(): void {
    this.ensureSubscribed();
  }

  /** 订阅群组通话事件 (惰性一次) */
  private ensureSubscribed(): void {
    if (this.subscribed) return;
    this.subscribed = true;
    this.updateCb = (update: Record<string, Object>): void => {
      const type = update['@type'] as string;
      if (type === 'updateGroupCall') {
        this.handleUpdateGroupCall(update['group_call'] as Record<string, Object>);
      } else if (type === 'updateGroupCallParticipant') {
        this.handleUpdateParticipant(update['group_call_id'] as number,
          update['participant'] as Record<string, Object>);
      } else if (type === 'updateGroupCallParticipants') {
        // 仅新 group call (直播故事等) 推送加密成员名单; 视频聊天不推送 (tl:10706)。
        // v1 仅记 id 供后续 banGroupCallParticipants 使用, 不展开为参与者条目
        this.handleUpdateParticipants(update['group_call_id'] as number,
          update['participant_user_ids'] as Object[] | undefined);
      } else if (type === 'updateChatVideoChat') {
        this.handleUpdateChatVideoChat(update['chat_id'] as number,
          update['video_chat'] as Record<string, Object> | undefined | null);
      }
    };
    TDLibService.getInstance().onUpdate(this.updateCb);
  }

  /** 注入媒体会话 (37d GroupCallMediaSession 经适配器注入; 同一会话可反复注入, 幂等)。
   *  FIX-G2 ②: 注入同时挂载本地说话检测回调 (媒体层 onAudioLevel 事件 → 电平判定 →
   *  setSpeaking 上报服务端), 未注入/未挂载则媒体层不启动采样回调。
   *  FIX-G3 ①/③: 挂载阶段变化回调 (Failed → 媒体降级回读: 强制静音 + 网格 self 静音;
   *  Active → 降级复位) 与远端聚合电平回调 (② → 说话高亮广播) */
  setMediaSession(media: GroupCallMedia | undefined): void {
    this.media = media;
    if (media !== undefined) {
      media.onLocalAudioLevel = (level: number): void => {
        this.handleLocalAudioLevel(level);
      };
      media.onPhaseChange = (phase: number): void => {
        if (phase === GroupCallController.MEDIA_PHASE_FAILED) {
          this.handleMediaFailed();
        } else if (phase === GroupCallController.MEDIA_PHASE_ACTIVE) {
          this.mediaFailed = false;
        }
      };
      media.onRemoteAudioLevel = (level: number): void => {
        this.handleRemoteAudioLevel(level);
      };
    }
  }

  /** 当前注入的媒体会话 (undefined=未注入; FIX-G2 注入点判空用, 面板重复挂载不重复 new) */
  getMediaSession(): GroupCallMedia | undefined {
    return this.media;
  }

  /**
   * 设置群通话降噪开关 (Fix 2: 降噪接线 — 群通话降噪与 1:1 共享 AppConfig 同 key
   * `callAudioNoiseSuppression`, 跨通话偏好一致; GroupCallPanel 开关入口直接调用)。
   *
   * 机制 (对齐 CallController.setAudioNoiseSuppression, 见 CallController.ets:565):
   *  - 持久化: AppConfig.setPreference 写入 (内存同步 + 落盘异步)
   *  - 即时应用: 通话中 (Joined) 且媒体层支持运行时切换 (GroupCallMedia.setNoiseSuppression
   *    可选方法存在) → 调用媒体层即时应用; 不支持 → 仅持久化, 下次 join/rejoin 时
   *    join() 读 AppConfig 传入 media.start(audioProcessing) 生效 (已接线, 见
   *    join() 内 audioProcessing 读取)
   *  - emit: 广播状态变化 (UI 开关同步, 同 CallController 范式)
   */
  setAudioNoiseSuppression(enabled: boolean): void {
    const next: boolean = enabled === true;
    AppConfig.getInstance().setPreference('callAudioNoiseSuppression', next ? '1' : '0');
    L.info('GroupCall: 降噪开关=%{public}s', String(next));
    // 通话中即时应用 (媒体层支持运行时切换时; 不支持则下次 join/rejoin 生效)
    if (this.info.phase === GroupCallPhase.Joined) {
      const media: GroupCallMedia | undefined = this.media;
      if (media !== undefined && media.setNoiseSuppression !== undefined) {
        try {
          media.setNoiseSuppression(next);
        } catch (e) {
          L.warn('GroupCall: 媒体层降噪切换失败 %{public}s', JSON.stringify(e));
        }
      }
    }
    this.emit();
  }

  /** 当前降噪开关状态 (GroupCallPanel 开关初值同步; 读 AppConfig 同 key, 默认 true) */
  isAudioNoiseSuppression(): boolean {
    return AppConfig.getInstance().getPreference('callAudioNoiseSuppression', '1') !== '0';
  }

  // ==================== 生命周期 ====================

  /**
   * 创建群组通话 (createVideoChat, td_api.h:44456)。
   * startDate>0 且为未来 → 定时通话 (Scheduled, 倒计时); 否则立即通话 (Creating)。
   * isRtmp=true 为频道 RTMP 直播 (37e 频道直播入口复用本方法)。
   */
  async create(chatId: number, chatName: string, title: string,
    startDate: number = 0, isRtmp: boolean = false): Promise<boolean> {
    if (this.info.phase !== GroupCallPhase.Idle && this.info.phase !== GroupCallPhase.Ended) {
      return false;
    }
    this.ensureSubscribed();
    this.resetCall(chatId, chatName);
    this.info.title = title;
    this.info.isVideoChat = true;
    this.info.isRtmpStream = isRtmp;
    this.info.scheduledStartDate = startDate;
    this.info.phase = startDate > Math.floor(Date.now() / 1000)
      ? GroupCallPhase.Scheduled : GroupCallPhase.Creating;
    this.emit();
    try {
      const res = await TDLibService.getInstance().createVideoChat(chatId, title, startDate, isRtmp);
      // 创建 await 期间用户已离开/结束 (finish → Ended) → 丢弃迟到 id, 不回灌状态;
      // ArkTS 对 info.phase 静态收窄 (上方赋值) 误判此比较无重叠, 经断言取全枚举规避
      const phaseAfterAwait: GroupCallPhase = this.info.phase as GroupCallPhase;
      if (phaseAfterAwait === GroupCallPhase.Idle || phaseAfterAwait === GroupCallPhase.Ended) {
        return false;
      }
      const newId = (res['id'] as number) ?? 0;
      if (newId > 0) {
        this.info.groupCallId = newId;
        // R34 FIX-O3: 同 id 历史结束标记清理 (TDLib 通话 id 不复用, 防御性对齐 join 路径)
        this.endedGroupCallIds.delete(newId);
      }
      // 定时通话: 已建 → 服务端回 updateGroupCall 确认 (is_active=true); 先按本地状态展示
      this.emit();
      this.startTimer();
      return newId > 0;
    } catch (e) {
      this.info.phase = GroupCallPhase.Ended;
      this.info.errorText = this.errorTextOf(e as TDError);
      this.emit();
      return false;
    }
  }

  /**
   * 加入通话 (joinVideoChat, td_api.h:54258; 返回 tgcalls join payload)。
   * participantId 可空 (null=以本人身份); inviteHash 来自 internalLinkTypeVideoChat
   * 深链/邀请链接; joinMuted 决定入会时是否静音。
   */
  async join(chatId: number, chatName: string, groupCallId: number,
    inviteHash: string = '', joinMuted: boolean = true,
    participantId: number | null = null): Promise<boolean> {
    if (this.info.phase === GroupCallPhase.Joined || this.info.phase === GroupCallPhase.Joining) {
      return false;
    }
    this.ensureSubscribed();
    this.resetCall(chatId, chatName);
    this.info.groupCallId = groupCallId;
    // R34 FIX-O3: 重入同一通话 → 清除历史结束标记 (leave/end 后用户可再次 join 同一
    // 通话; 不清理则 updateGroupCall 被 endedGroupCallIds 守卫吞掉, 永久卡 Joining)
    this.endedGroupCallIds.delete(groupCallId);
    this.info.phase = GroupCallPhase.Joining;
    this.info.isMuted = joinMuted;
    this.emit();
    try {
      // join_parameters: audio_source_id 由 tgcalls 分配 (v1 传 0, join payload 内含),
      // payload 为空 (服务端在返回的 join payload 中给出), is_my_video_enabled 视频未启用
      const joinParams: Record<string, Object> = {
        'audio_source_id': 0,
        'payload': '',
        'is_muted': joinMuted,
        'is_my_video_enabled': false,
      };
      // 参与身份参数: null=以本人身份加入 (joinVideoChat participant_id 可空);
      // senderOf 直产 Record (SenderLike 接口 '字段无合法点访问语法', 见 138 删除注记)
      const senderParam: Record<string, Object> | null = participantId === null ? null
        : GroupCallController.senderOf(participantId);
      const res = await TDLibService.getInstance().joinVideoChat(groupCallId, senderParam, joinParams, inviteHash);
      if (this.info.phase !== GroupCallPhase.Joining) return false; // await 期间已离开
      const payload: string = (res['text'] as string) ?? '';
      this.info.joinPayload = payload;
      this.info.errorText = '';
      // 媒体启动 (37d; 未注入时仅信令层流转, 静音状态由媒体层接管)
      // fire-and-forget: start 的 await 在途期间本会话被收口 (leave/end/远端结束 →
      // finish() → media.stop()) 时, 媒体会话内代际守卫自撤销 (FIX-G5)
      // FIX-G3 ④: RTMP 直播不挂媒体层 — 频道 RTMP 推流/观看走外部推流链路 (OBS),
      // 客户端无麦克风/媒体管线参与; join 时 isRtmpStream 未知 (服务端 updateGroupCall
      // 确认) 时的窗口期由 handleUpdateGroupCall 的 RTMP 确认门控兜底 (停媒体 + 代际撤销)
      const media: GroupCallMedia | undefined = this.media;
      if (media !== undefined && payload.length > 0 && !this.info.isRtmpStream) {
        // R55 L5 (fix-02/03): 3A 处理开关 — 读 AppConfig 同 key (callAudioNoiseSuppression,
        // CallController.setAudioNoiseSuppression 写入的 1:1 通话降噪偏好, '1'/'0',
        // 默认 '1' 对齐原硬编码; 群通话与 1:1 共享同 key, 用户偏好跨通话一致);
        // false=关 → 媒体层 ADM 硬件 AEC/NS + getUserMedia 约束同步关闭
        // (GroupCallMediaSession.start 内 audioProcessing 消费, 对齐
        // WebRTCMediaSession.startWithVideo 既有通路)。create() 不启动媒体
        // (仅 join 后 media.start), 故仅在 join 媒体启动点读取传入
        const audioProcessing: boolean =
          AppConfig.getInstance().getPreference('callAudioNoiseSuppression', '1') !== '0';
        // R31-G1: 入会静音传当前状态而非 join 时初值 — joinVideoChat await 期间用户
        // 可能已切换静音 (toggleMyMuted 已同步媒体层 setMuted), 传初值会在 start 完成
        // 后把用户刚解除的静音强制拉回 (媒体未启动前 setMuted 仅存标志)
        media.start(groupCallId, payload, this.info.isMuted, audioProcessing).catch((e: Error) => {
          L.warn('GroupCall: 媒体启动失败 %{public}s', JSON.stringify(e));
          // R31-G1 降级 (任务 ④): 媒体失败不阻断信令层 (通话继续, 仅提示可能听不到
          // 声音); 期间已离开/结束 (phase 非 Joining/Joined) 时不覆盖离开/结束原因文案
          if (this.info.phase === GroupCallPhase.Joining || this.info.phase === GroupCallPhase.Joined) {
            this.info.errorText = rs('groupcall_media_silent', '媒体连接失败，可能听不到声音');
            this.emit();
          }
        });
      }
      // is_joined=true 由 updateGroupCall 确认后转 Joined (见 handleUpdateGroupCall)
      this.emit();
      this.startTimer();
      // 首次拉取参与者 (服务端随后经 updateGroupCallParticipant 推送)
      this.loadParticipants();
      return true;
    } catch (e) {
      this.info.phase = GroupCallPhase.Ended;
      this.info.errorText = this.errorTextOf(e as TDError);
      // R34 FIX-O3: 加入失败 → 记入结束集合 (本会话未加入, 迟到 updateGroupCall 回灌
      // 不应覆盖失败文案/回灌状态; 用户重试 join 同 id 时入口 delete 清除, 无误拦)
      this.trackEnded(this.info.groupCallId);
      this.emit();
      return false;
    }
  }

  /**
   * 自动重连 (need_rejoin=true 触发; 重建信令 + 媒体会话)。
   *
   * 触发点: handleUpdateGroupCall 收到 group_call.need_rejoin=true (td_api.tl:7052
   * groupCall.need_rejoin:Bool) — 服务端判定媒体会话失效 (tgcalls 通道断/服务端
   * 内部重组), 要求客户端重新 join 获取新 join payload 重建媒体。
   *
   * 机制: 复用 join() 全流程 (joinVideoChat 信令 + media.start 媒体重建 + 参与者重拉),
   * 不另起独立路径 — join() 已含 audioProcessing 传入 (Fix 2 降噪接线)、代际守卫
   * (FIX-G5 在途 start 自撤销)、RTMP 门控等全部兜底。
   *
   * 守卫: rejoining 防递归 (join() await 期间服务端可能再推 need_rejoin=true);
   * 仅 Joined/Joining 阶段触发 (Idle/Creating/Scheduled/Ended 不接管);
   * chatId/chatName/groupCallId 从当前 info 快照取 (加入后这些字段已稳定)。
   *
   * 失败兜底: rejoin 失败 (网络不可达/权限丢失) → errorText 置位, phase 转 Ended,
   * 用户可手动重试 join; 不静默吞错 (原 need_rejoin 仅文案提示的缺陷即「静默无动作」)。
   */
  async rejoinVideoChat(): Promise<boolean> {
    if (this.rejoining) return false;
    const cid: number = this.info.groupCallId;
    const chatId: number = this.info.chatId;
    const chatName: string = this.info.chatName;
    if (cid <= 0 || chatId === 0) return false;
    // 仅 Joined/Joining 阶段触发 (其他阶段状态机不匹配, join() 内部守卫也会拦)
    if (this.info.phase !== GroupCallPhase.Joined && this.info.phase !== GroupCallPhase.Joining) {
      return false;
    }
    this.rejoining = true;
    L.info('GroupCall: need_rejoin 自动重连 cid=%{public}d', cid);
    // 预置文案 (join() 内 resetCall 会清 errorText, 此处先标, join 成功后清空)
    this.info.errorText = rs('groupcall_reconnecting', '连接已断开，正在重新连接…');
    this.emit();
    try {
      // 释放旧媒体会话 (stop 幂等 — FIX-G5 代递增使在途 start 自撤销; 防旧 payload
      // 残留媒体与新 join 媒体重叠)
      const oldMedia: GroupCallMedia | undefined = this.media;
      if (oldMedia !== undefined) {
        await oldMedia.stop().catch((e: Error) => {
          L.warn('GroupCall: rejoin 前旧媒体释放失败 %{public}s', JSON.stringify(e));
        });
      }
      // 转回 Joining 允许 join() 进入 (join() 守卫: Joined/Joining → return false,
      // 此处置 Joining 会被守卫拦; 需先转非 Joining/Joined — 用 Ended 过渡, join()
      // 内 resetCall 会重置 phase 为 Joining)
      this.info.phase = GroupCallPhase.Ended;
      // 重新加入 (joinMuted 沿用当前静音态 — 用户已 unmute 不应被重连强制静音;
      // inviteHash 空 — 重连不需要邀请哈希; participantId null — 以本人身份)
      const ok: boolean = await this.join(chatId, chatName, cid, '', this.info.isMuted, null);
      if (ok) {
        this.info.errorText = '';
        this.emit();
      }
      return ok;
    } catch (e) {
      L.warn('GroupCall: 自动重连失败 %{public}s', JSON.stringify(e));
      this.info.errorText = rs('groupcall_reconnect_failed', '重新连接失败，请手动重新加入');
      this.emit();
      return false;
    } finally {
      this.rejoining = false;
    }
  }

  /** 立即开始定时通话 (startScheduledVideoChat, td_api.h:62199; 组织者) */
  async startScheduled(): Promise<boolean> {
    if (this.info.groupCallId <= 0 || this.info.phase !== GroupCallPhase.Scheduled) return false;
    try {
      await TDLibService.getInstance().startScheduledVideoChat(this.info.groupCallId);
      // 开始后服务端回 updateGroupCall (is_active=true, scheduled 清空); 本地先行转 Creating
      this.info.phase = GroupCallPhase.Creating;
      this.emit();
      return true;
    } catch (e) {
      this.info.errorText = this.errorTextOf(e as TDError);
      this.emit();
      return false;
    }
  }

  /** 离开通话 (leaveGroupCall, td_api.h:54329; 不结束通话, 其他成员继续) */
  async leave(): Promise<void> {
    const cid = this.info.groupCallId;
    if (cid > 0) {
      try {
        await TDLibService.getInstance().leaveGroupCall(cid);
      } catch (e) {
        // 离开信令失败忽略 (TDLib 超时自然处理)
      }
    }
    this.finish(rs('groupcall_left', '已离开语音聊天'));
  }

  /** 结束通话 (endGroupCall, td_api.h:46717; 需组织者/可管理权限) */
  async end(): Promise<void> {
    const cid = this.info.groupCallId;
    if (cid > 0) {
      try {
        await TDLibService.getInstance().endGroupCall(cid);
      } catch (e) {
        this.info.errorText = this.errorTextOf(e as TDError);
        this.emit();
        return;
      }
    }
    this.finish(rs('groupcall_ended', '语音聊天已结束'));
  }

  /** 本地收口 (离开/结束/远端结束统一入口): 停计时/清参与者/释放媒体/置 Ended */
  private finish(reason: string): void {
    this.stopTimer();
    // FIX-G2 ②: 说话检测状态收口 (防抖定时器清理 + 上报镜像复位)
    this.cancelSpeakingStopTimer();
    this.speakingReported = false;
    // FIX-G3 ②/③: 远端发言高亮与媒体降级标记随通话收口复位 (新通话不残留旧状态)
    this.mediaSpeaking = false;
    this.mediaFailed = false;
    this.participants.clear();
    // Fix 3: 反应状态随通话收口清空 (防跨通话 stale 反应残留)
    this.participantReactions.clear();
    // Fix 1: rejoin 守卫复位 (通话终结后 rejoining 不残留, 新通话不受影响)
    this.rejoining = false;
    this.myAudioSourceId = 0;
    this.info.joinPayload = '';
    // R19 实况窗: 语音聊天结束 → 关闭实况窗 (幂等, 未发布时服务内静默; 不阻塞收口)
    LiveViewService.getInstance().stopGroupCallLiveView().catch(() => {});
    const media: GroupCallMedia | undefined = this.media;
    if (media !== undefined) {
      // FIX-G5: stop() 递增媒体会话代际 — join() 里 fire-and-forget 的 start() 若在途
      // (权限/采集 await 未归), 完成时凭代际快照比对自撤销, 不复活媒体层; 本收口为
      // leave/end/远端结束 (is_active=false)/join 失败后的统一媒体清理入口, 全覆盖
      media.stop().catch((e: Error) => {
        L.warn('GroupCall: 媒体释放失败 %{public}s', JSON.stringify(e));
      });
    }
    // R52 (16-call P1 修复, 替代 R31-G1 任务⑤「stop 后清注入」): 通话终结后保留
    // 媒体注入 — 原清注入后恢复点仅 EntryAbility 启动期/面板 aboutToAppear 两处,
    // 远端结束 → 面板 autoClose 前用户再次加入 (面板未重挂载) 时 join() 中
    // media===undefined, 纯信令加入全程无声。保留注入 = 同一会话跨通话复用:
    // stop() 已复位 started/localStream/pc/adm (GroupCallMediaSession.stop 幂等,
    // 见其实现), start() 可再次进入; FIX-G5 代际守卫只撤销上一通在途 start (新一轮
    // start 取新代际快照, 不受影响); 旧会话音量镜像 (playVolume = 用户偏好, 保留
    // 无害) 与电平回调 (指向控制器) 随对象保留, 静音态由新通话 is_muted 入参重校准。
    // 面板判空注入 (getMediaSession) 因此自然幂等, 无需改动。
    if (this.info.groupCallId > 0 && this.info.phase !== GroupCallPhase.Ended) {
      this.trackEnded(this.info.groupCallId);
    }
    this.info.phase = GroupCallPhase.Ended;
    this.info.isJoined = false;
    this.info.errorText = reason;
    this.emit();
  }

  // ==================== 我的发言 (静音/PTT/举手/视频) ====================

  /** 静音/取消静音我的麦克风 (toggleGroupCallParticipantIsMuted 目标=本人;
   *  乐观更新本地状态, 服务端经 updateGroupCallParticipant(is_current_user) 回灌确认;
   *  PTT 按住说话 = 快速 toggleMyMuted(false/true) 复用本方法;
   *  FIX-G2 ①: 媒体层 setMuted (本地采集静音 setMicrophoneMuted) + TDLib 信令双通道;
   *  FIX-G3 ①/③: 媒体层静音落地后同步参与者网格 self 磁贴静音位 (onParticipantsChange
   *  刷新, 不等服务端回灌); 媒体降级 (mediaFailed) 时拒解除静音 — 麦克风不可用,
   *  UI 保持回读静音态, 不假装可发言) */
  toggleMyMuted(muted: boolean): void {
    if (this.info.groupCallId <= 0) return;
    if (this.mediaFailed && !muted) {
      // 媒体降级回读: 拒绝解除静音 (采集链路已死, unmute 无意义), 状态行提示维持
      this.info.errorText = rs('groupcall_media_silent', '媒体连接失败，可能听不到声音');
      this.emit();
      return;
    }
    this.info.isMuted = muted;
    const media: GroupCallMedia | undefined = this.media;
    if (media !== undefined) {
      media.setMuted(muted);
    }
    // FIX-G3 ①: 媒体层静音状态 → 参与者网格立即刷新 (self 磁贴静音图标,
    // 与 info.isMuted 同源; 服务端 updateGroupCallParticipant 回灌仍为权威覆盖)
    this.syncSelfParticipantMuted(muted);
    this.emitParticipants();
    // 静音时立即终止说话上报 (电平防抖定时器归位, 防静音后仍报 speaking)
    if (muted) {
      this.cancelSpeakingStopTimer();
      if (this.speakingReported) {
        this.speakingReported = false;
        this.setSpeaking(false);
      }
    }
    // R19 实况窗: 我的静音状态即时联动 (不等待 1s 计时 tick)
    LiveViewService.getInstance().updateGroupCallLiveView(
      this.info.chatName, this.info.participantCount, this.info.durationSec,
      this.info.isMuted).catch(() => {});
    const myId: number = this.info.groupCallId > 0 ? this.mySenderId() : 0;
    if (myId !== 0) {
      TDLibService.getInstance().toggleGroupCallParticipantIsMuted(
        this.info.groupCallId, GroupCallController.senderOf(myId), muted).catch((e: Error) => {
          L.warn('GroupCall: 自静音失败 %{public}s', JSON.stringify(e));
        });
    }
    this.emit();
  }

  /** 发言状态上报 (setGroupCallParticipantIsSpeaking, td_api.h:60563; 仅信令 —
   *  音频检测在媒体层 (37d ADM 采样 RMS), FIX-G2 ②: 媒体层 onAudioLevel 事件 →
   *  handleLocalAudioLevel 电平判定 → 本方法把结果上报服务端) */
  setSpeaking(isSpeaking: boolean): void {
    if (this.info.groupCallId <= 0 || this.myAudioSourceId <= 0) return;
    TDLibService.getInstance().setGroupCallParticipantIsSpeaking(
      this.info.groupCallId, this.myAudioSourceId, isSpeaking).catch((e: Error) => {
        L.warn('GroupCall: 发言上报失败 %{public}s', JSON.stringify(e));
      });
  }

  /** 本地说话检测 (FIX-G2 ②; 媒体层 onAudioLevel 事件 → 电平判定 → setSpeaking 上报):
   *  电平 ≥ 阈值 → 上报 speaking=true (防抖: 仅状态翻转时上报, 不重复);
   *  电平持续低于阈值 SPEAKING_STOP_MS → 上报 false (防抖动误报)。
   *  myAudioSourceId 未就绪 (0) 时上报被 setSpeaking 守卫丢弃 — 服务端回灌
   *  updateGroupCallParticipant(is_current_user) 后自动恢复 */
  private handleLocalAudioLevel(level: number): void {
    if (level >= GroupCallController.SPEAKING_LEVEL_THRESHOLD) {
      this.cancelSpeakingStopTimer();
      if (!this.speakingReported) {
        this.speakingReported = true;
        this.setSpeaking(true);
      }
      return;
    }
    if (this.speakingReported && this.speakingStopTimer < 0) {
      this.speakingStopTimer = setTimeout(() => {
        this.speakingStopTimer = -1;
        this.speakingReported = false;
        this.setSpeaking(false);
      }, GroupCallController.SPEAKING_STOP_MS) as number;
    }
  }

  private cancelSpeakingStopTimer(): void {
    if (this.speakingStopTimer >= 0) {
      clearTimeout(this.speakingStopTimer);
      this.speakingStopTimer = -1;
    }
  }

  // ==================== 媒体层状态联动 (FIX-G3) ====================

  /**
   * 媒体降级处理 (FIX-G3 ③: 媒体层 onPhaseChange(Failed) 触发 — 麦克风采集链路
   * 不可用): UI 回读 = 强制静音 (info.isMuted + 参与者网格 self 磁贴静音位),
   * 静音按钮随后拒解除 (见 toggleMyMuted); 错误文案由媒体启动 catch 设置, 此处
   * 不重复。幂等: 多次 Failed 回调无副作用。
   */
  private handleMediaFailed(): void {
    this.mediaFailed = true;
    this.info.isMuted = true;
    this.syncSelfParticipantMuted(true);
    this.emitParticipants();
    this.emit();
  }

  /**
   * 远端聚合电平处理 (FIX-G3 ②: 媒体层 onRemoteAudioLevel 事件, CSRC 轮询 250ms):
   * 滞回阈值判定 (已发言 → 低于 OFF 才关; 静默 → 高于 ON 才开, 防抖动翻转),
   * 状态变化时经 onMediaSpeakingChange 广播给 UI (说话者高亮圈)。
   * 聚合电平无法区分具体说话人 (CSRC 无 participant 映射) — 高亮圈候选判定
   * 在面板 (非静音远端磁贴), 多人场景以 TDLib is_speaking 逐人权威为准。
   */
  private handleRemoteAudioLevel(level: number): void {
    let speaking: boolean = this.mediaSpeaking;
    if (this.mediaSpeaking) {
      if (level < GroupCallController.REMOTE_SPEAK_OFF) {
        speaking = false;
      }
    } else {
      if (level > GroupCallController.REMOTE_SPEAK_ON) {
        speaking = true;
      }
    }
    if (speaking === this.mediaSpeaking) return;
    this.mediaSpeaking = speaking;
    this.emitSpeaking(speaking);
  }

  /** 远端发言状态广播 (可选回调守卫; 无监听时静默) */
  private emitSpeaking(speaking: boolean): void {
    for (const l of this.listeners) {
      try {
        if (l.onMediaSpeakingChange !== undefined) {
          l.onMediaSpeakingChange(speaking);
        }
      } catch (e) {
        // 单个监听异常不影响其他实例
      }
    }
  }

  /** 媒体层静音状态 → 参与者网格 self 磁贴同步 (FIX-G3 ①: 静音位乐观镜像,
   *  服务端 updateGroupCallParticipant 回灌仍为权威覆盖; 无 self 条目时 no-op) */
  private syncSelfParticipantMuted(muted: boolean): void {
    this.participants.forEach((p: TGGcParticipant) => {
      if (p.isCurrentUser) {
        p.isMutedForAllUsers = muted;
        p.isMutedForCurrentUser = muted;
      }
    });
  }

  /** 举手/取消举手 (toggleGroupCallParticipantIsHandRaised; 仅视频聊天) */
  toggleMyHandRaised(): void {
    const cid = this.info.groupCallId;
    const myId: number = this.mySenderId();
    if (cid <= 0 || myId === 0) return;
    const target: boolean = !this.info.isHandRaised;
    this.info.isHandRaised = target;
    TDLibService.getInstance().toggleGroupCallParticipantIsHandRaised(
      cid, GroupCallController.senderOf(myId), target).catch((e: Error) => {
        L.warn('GroupCall: 举手失败 %{public}s', JSON.stringify(e));
      });
    this.emit();
  }

  /** 我的视频开关 (toggleGroupCallIsMyVideoEnabled, td_api.h:63119 — 任务书
   *  toggleGroupCallParticipantIsVideo 在本 fork 已改名; 视频聊天)。
   *  FIX-G2 ④: 信令 + 媒体层采集启停 (v1 媒体层无视频管线, 降级注释见
   *  GroupCallMediaSession.setVideoEnabled — 采集启停待同端联调视频链路落地) */
  setMyVideoEnabled(enabled: boolean): void {
    const cid = this.info.groupCallId;
    if (cid <= 0) return;
    const media: GroupCallMedia | undefined = this.media;
    if (media !== undefined) {
      media.setVideoEnabled(enabled);
    }
    TDLibService.getInstance().toggleGroupCallIsMyVideoEnabled(cid, enabled).catch((e: Error) => {
      L.warn('GroupCall: 视频开关失败 %{public}s', JSON.stringify(e));
    });
  }

  /** 我的视频暂停/恢复 (toggleGroupCallIsMyVideoPaused) */
  setMyVideoPaused(paused: boolean): void {
    const cid = this.info.groupCallId;
    if (cid <= 0) return;
    TDLibService.getInstance().toggleGroupCallIsMyVideoPaused(cid, paused).catch((e: Error) => {
      L.warn('GroupCall: 视频暂停失败 %{public}s', JSON.stringify(e));
    });
  }

  // ==================== 通话反应 (R54 F05) ====================

  /**
   * 发送群组通话反应 (GroupCallPanel 反应条入口)。
   * 机制 (R55 eval-04 复核, td_api.tl:14139-14145 核对结论): TDLib 有官方
   * sendGroupCallMessage (group_call_id:int32 + text:formattedText +
   * paid_message_star_count:int53 = Ok; schema 注释明确 Requires groupCall.
   * can_send_messages right)。官方客户端通话反应即经此通道 — Android
   * GroupCallActivity.onReactionClicked → sendGroupCallMessage (纯文本或自定义
   * emoji 实体, 输入载荷 inputMessageText:5988 同构 formattedText, 自定义表情实体
   * textEntityTypeCustomEmoji:5698), 通话内成员以浮层呈现。
   * R54 F05 当时走 sendMessage (TDLibService:1855 收口封装) — R55 eval-04 实证
   * 官方 method 存在 (属当时检索遗漏, 已修正): sendMessage 会把反应作为普通消息
   * 广播给会话全体 (含未入会者), sendGroupCallMessage 仅推送给通话内成员
   * (语义正确, 且由 TDLib 校验 can_send_messages 权限)。
   * 直发说明 (TDLibService:723 新代码约定「确需直发须在调用处注释理由」):
   * TDLibService 尚无 sendGroupCallMessage 类型化封装, 且 R55 fix-41 文件边界
   * 不含 TDLibService.ets → 本方法 svc.send 直发并批注; 封装收口为下轮扩展点。
   * 门控: Joined 且 can_send_messages (groupCall 回灌; 未开通 → 拒绝 + 错误文案)。
   * @param emoji 反应 emoji 文本 (❤️ 等; 发送后作为通话内消息出现, 官方同款)
   * @param customEmojiId 自定义表情 id (string 防 int64 精度丢失; 空=纯文本 emoji;
   *   实体 offset/length 按 UTF-16 码元 (emoji.length), 同 Android emoticon.length())
   * @returns true=已发出; false=门控拒绝/发送失败 (errorText 已置位, 面板 toast)
   */
  async sendReaction(emoji: string, customEmojiId: string = ''): Promise<boolean> {
    const cid = this.info.groupCallId;
    if (cid <= 0 || this.info.phase !== GroupCallPhase.Joined) return false;
    const e: string = emoji.trim();
    if (e.length === 0) return false;
    if (!this.info.canSendMessages) {
      this.info.errorText = rs('groupcall_reaction_forbidden', '当前通话不允许发送消息');
      this.emit();
      return false;
    }
    try {
      const entities: Object[] = [];
      if (customEmojiId.length > 0) {
        entities.push({
          '@type': 'textEntity',
          'offset': 0,
          'length': e.length,
          'type': { '@type': 'textEntityTypeCustomEmoji', 'custom_emoji_id': customEmojiId } as Record<string, Object>,
        } as Record<string, Object>);
      }
      // 直发 sendGroupCallMessage (td_api.tl:14145; 官方语义见方法头注释): formattedText
      // 载荷与 TDLibService.sendMessage 同款组装 (TDLibService:1861); paid_message_star_count
      // 非直播故事恒 0 (td_api.tl:14143 — for live stories only; 0-getOption 上限)
      const formatted: Record<string, Object> = { '@type': 'formattedText', 'text': e, 'entities': entities };
      const params: Record<string, Object> = {
        'group_call_id': cid,
        'text': formatted,
        'paid_message_star_count': 0,
      };
      await TDLibService.getInstance().send('sendGroupCallMessage', params);
      return true;
    } catch (e) {
      L.warn('GroupCall: 反应发送失败 %{public}s', JSON.stringify(e));
      this.info.errorText = rs('groupcall_reaction_failed', '反应发送失败');
      this.emit();
      return false;
    }
  }

  /**
   * 发送群组通话参与者反应 (Fix 3: 反应功能修复 — 使用 TDLib 官方
   * sendGroupCallParticipantReaction API, td_api.tl:14146
   * `sendGroupCallParticipantReaction chat_id:int53 group_call_id:int32
   * participant_id:MessageSender reaction:string = Ok`)。
   *
   * 与 sendReaction (sendGroupCallMessage 通道) 的区别: 本方法针对**特定参与者**
   * 发送反应 (participant_id 指定目标), 服务端经 updateGroupCallParticipant.reaction
   * 回灌该参与者的反应状态; sendReaction 为通话内广播消息 (无目标参与者)。
   *
   * 直发说明 (同 sendReaction 范式, TDLibService:723 新代码约定): TDLibService 尚无
   * sendGroupCallParticipantReaction 类型化封装, 且本任务文件边界不含 TDLibService.ets
   * → svc.send 直发并批注; 封装收口为下轮扩展点。
   *
   * @param participantId 目标参与者 id (正=用户/负=频道; 控制器内 senderOf 序列化)
   * @param reaction 反应文本 (emoji ❤️ 等; 自定义表情传 id 字符串, 由服务端解析)
   * @returns true=已发出; false=门控拒绝/发送失败
   */
  async sendParticipantReaction(participantId: number, reaction: string): Promise<boolean> {
    const cid = this.info.groupCallId;
    const chatId = this.info.chatId;
    if (cid <= 0 || chatId === 0 || this.info.phase !== GroupCallPhase.Joined) return false;
    if (participantId === 0) return false;
    const r: string = reaction.trim();
    if (r.length === 0) return false;
    try {
      const params: Record<string, Object> = {
        'chat_id': chatId,
        'group_call_id': cid,
        'participant_id': GroupCallController.senderOf(participantId),
        'reaction': r,
      };
      await TDLibService.getInstance().send('sendGroupCallParticipantReaction', params);
      return true;
    } catch (e) {
      L.warn('GroupCall: 参与者反应发送失败 %{public}s', JSON.stringify(e));
      this.info.errorText = rs('groupcall_reaction_failed', '反应发送失败');
      this.emit();
      return false;
    }
  }

  /** 取参与者当前反应 (updateGroupCallParticipant.reaction 回灌; 空=无反应) */
  getParticipantReaction(participantId: number): string {
    return this.participantReactions.get(participantId) ?? '';
  }

  // ==================== 参与者管理 (管理员) ====================

  /** 静音/解除静音某参与者 (toggleGroupCallParticipantIsMuted; 管理员全员静音) */
  toggleParticipantMuted(participantId: number, muted: boolean): void {
    const cid = this.info.groupCallId;
    if (cid <= 0) return;
    TDLibService.getInstance().toggleGroupCallParticipantIsMuted(
      cid, GroupCallController.senderOf(participantId), muted).catch((e: Error) => {
        L.warn('GroupCall: 全员静音失败 %{public}s', JSON.stringify(e));
      });
  }

  /** 设置参与者音量 (setGroupCallParticipantVolumeLevel, td_api.tl:14236 —
   *  volume_level 1..20000 units「in hundreds of percents」, 10000=100% 默认, 20000=200%)。
   *  FIX-G2 ③: 信令 + 本地播放音量 media.setVolume (音量滑杆经面板 →
   *  setParticipantVolumeLevel; 媒体层归一化 0..1 存值, 见 GroupCallMediaSession) */
  setParticipantVolumeLevel(participantId: number, volumeLevel: number): void {
    const cid = this.info.groupCallId;
    if (cid <= 0) return;
    const media: GroupCallMedia | undefined = this.media;
    if (media !== undefined) {
      // TDLib 量程 1..20000 units, 10000=100% 默认音量 (td_api.tl:14236,
      // GroupCallParticipant.h:32) → 归一化 0..1 播放增益 (/10000;
      // 20000=200% 超 1.0 由 clamp 收口, 100=1%)
      media.setVolume(Math.min(1, Math.max(0, volumeLevel / 10000)));
    }
    TDLibService.getInstance().setGroupCallParticipantVolumeLevel(
      cid, GroupCallController.senderOf(participantId), volumeLevel).catch((e: Error) => {
        L.warn('GroupCall: 音量设置失败 %{public}s', JSON.stringify(e));
      });
  }

  /** 新参与者默认静音开关 (toggleVideoChatMuteNewParticipants; 管理员) */
  toggleMuteNewParticipants(mute: boolean): void {
    const cid = this.info.groupCallId;
    if (cid <= 0) return;
    this.info.muteNewParticipants = mute;
    TDLibService.getInstance().toggleVideoChatMuteNewParticipants(cid, mute).catch((e: Error) => {
      L.warn('GroupCall: 新成员静音失败 %{public}s', JSON.stringify(e));
    });
    this.emit();
  }

  /** 修改通话标题 (setVideoChatTitle, td_api.h:62029; 上限 40 字符) */
  async setTitle(title: string): Promise<boolean> {
    const cid = this.info.groupCallId;
    if (cid <= 0) return false;
    try {
      await TDLibService.getInstance().setVideoChatTitle(cid, title);
      this.info.title = title;
      this.emit();
      return true;
    } catch (e) {
      this.info.errorText = this.errorTextOf(e as TDError);
      this.emit();
      return false;
    }
  }

  // ==================== 邀请链接 / 定时提醒 ====================

  /**
   * 拉取邀请链接 (getVideoChatInviteLink, td_api.h:53780 — 任务书
   * getGroupCallInviteLink 在本 fork 已改名, 见 survey §4.4 映射表)。
   * canSelfUnmute=true → 发言者链接 (受邀者入会后可自行解除静音);
   * false → 听众链接 (受邀者默认静音)。需 groupCall.can_be_managed 权限。
   */
  async getInviteLink(canSelfUnmute: boolean = true): Promise<string> {
    const cid = this.info.groupCallId;
    if (cid <= 0) return '';
    try {
      const res = await TDLibService.getInstance().getVideoChatInviteLink(cid, canSelfUnmute);
      const url: string = (res['url'] as string) ?? '';
      if (url.length > 0) {
        this.info.inviteLink = url;
        this.emit();
      }
      return url;
    } catch (e) {
      this.info.errorText = this.errorTextOf(e as TDError);
      this.emit();
      return '';
    }
  }

  /**
   * 获取 RTMP 直播推流地址 (getVideoChatRtmpUrl, td_api.h:53802; tl:14066
   * chat_id:int53 — 与邀请链接不同, 参数为**会话** id, 本控制器 info.chatId 持有;
   * 需频道 can_manage_video_chats 管理员权限, 面板以 canManage 门控入口)。
   * 返回 GroupCallRtmpInfo {url, streamKey}: url=推流服务器地址 (OBS「服务器」
   * 栏), streamKey=推流密钥 (OBS「串流密钥」栏); 失败/无权限 → null, 错误文案
   * 写入 errorText 供面板 toast (同 getInviteLink 范式)。主播端推流用外部工具
   * (OBS 等), 客户端不实现推流器 (37e)。
   */
  async getRtmpUrl(): Promise<GroupCallRtmpInfo | null> {
    const cid = this.info.chatId;
    if (cid === 0) return null;
    try {
      const res = await TDLibService.getInstance().getVideoChatRtmpUrl(cid);
      const url: string = (res['url'] as string) ?? '';
      if (url.length === 0) return null;
      const streamKey: string = (res['stream_key'] as string) ?? '';
      return { url: url, streamKey: streamKey };
    } catch (e) {
      this.info.errorText = this.errorTextOf(e as TDError);
      this.emit();
      return null;
    }
  }

  /** 订阅/取消订阅定时开始提醒 (toggleVideoChatEnabledStartNotification; 仅定时通话) */
  toggleStartNotification(enabled: boolean): void {
    const cid = this.info.groupCallId;
    if (cid <= 0) return;
    TDLibService.getInstance().toggleVideoChatEnabledStartNotification(cid, enabled).catch((e: Error) => {
      L.warn('GroupCall: 开始提醒失败 %{public}s', JSON.stringify(e));
    });
  }

  // ==================== 参与者列表 ====================

  /**
   * 分页加载参与者 (loadGroupCallParticipants, td_api.h:54441; limit≤100)。
   * 服务端允许重复调用加载更多批 (TDLibService:2042 同注), 每批 ≤100 人经
   * updateGroupCallParticipant 推送 (本控制器 upsert), 判底 =
   * updateGroupCall.loaded_all_participants=true — 连续加载直到判底或批数上界。
   * 并发去重 (loadingParticipants 守卫)。
   */
  async loadParticipants(): Promise<void> {
    const cid = this.info.groupCallId;
    if (cid <= 0 || this.loadingParticipants) return;
    this.loadingParticipants = true;
    try {
      // 批数上界 (每轮重算自适应): 总数已知 → 总数/100 向上取整 +2 批 (余量覆盖
      // 「判底 updateGroupCall 晚于本批响应到达」的探针轮, 与会者增长同步放大);
      // 总数未知 (join 早期, 服务端未回灌) → 固定 5 批 (500 人) 兜底 — 防服务端
      // 不回灌判底时无限请求空转; 剩余由 handleUpdateGroupCall 回灌总数后续拉
      const maxRounds = (): number => this.info.participantCount > 0
        ? Math.ceil(this.info.participantCount / 100) + 2
        : 5;
      let rounds: number = 0;
      while (cid === this.info.groupCallId && !this.info.loadedAllParticipants
        && rounds < maxRounds()) {
        await TDLibService.getInstance().loadGroupCallParticipants(cid, 100);
        rounds++;
        // 每批响应后成员经 updateGroupCallParticipant 异步推送 (同连接 FIFO, 先于
        // 下一批响应到达), 判底标记随 updateGroupCall 回灌 — 循环条件下一轮重读
        // 即自然退出, 原「while + 无条件 break」的单批写法已由真分页取代
      }
    } catch (e) {
      L.warn('GroupCall: 参与者加载失败 %{public}s', JSON.stringify(e));
    } finally {
      this.loadingParticipants = false;
    }
  }

  /** 参与者列表 (按 order 降序: TDLib 契约 大=靠前; 供 37c 网格渲染) */
  getParticipants(): TGGcParticipant[] {
    const list: TGGcParticipant[] = [];
    this.participants.forEach((p: TGGcParticipant) => {
      list.push(p);
    });
    // ArkTS 禁字符串比较运算符重载语义, 用 < 直接比较 (order 为定长 64 位 hex 字符串,
    // 字典序=数值序, TDLib GroupCallParticipantOrder 保证定长填充)
    list.sort((a: TGGcParticipant, b: TGGcParticipant): number => {
      if (a.order > b.order) return -1;
      if (a.order < b.order) return 1;
      return 0;
    });
    return list;
  }

  /** 取参与者 (不存在返回 undefined) */
  getParticipant(participantId: number): TGGcParticipant | undefined {
    return this.participants.get(participantId);
  }

  /** 会话级 video chat 状态 (updateChatVideoChat 维护; 入口横幅/消息点击判断活跃通话用) */
  getChatVideoChat(chatId: number): Record<string, Object> | undefined {
    return this.chatVideoChats.get(chatId);
  }

  /** 当前通话 id (UI 判断"通话中"用) */
  getGroupCallId(): number {
    return this.info.groupCallId;
  }

  /** 通话是否活跃 (VoiceRecorder 等外部模块查询: 麦克风采集/播放器路由是否需避让群通话;
   *  Joined/Joining = 活跃, 其他阶段 = 非活跃。对齐 CallController.isActive 范式) */
  isActive(): boolean {
    return this.info.phase === GroupCallPhase.Joined
      || this.info.phase === GroupCallPhase.Joining;
  }

  /** 定时剩余秒数 (倒计时; 非 Scheduled 返回 0) */
  getScheduledRemainSec(): number {
    if (this.info.phase !== GroupCallPhase.Scheduled || this.info.scheduledStartDate <= 0) {
      return 0;
    }
    const remain: number = this.info.scheduledStartDate - Math.floor(Date.now() / 1000);
    return remain > 0 ? remain : 0;
  }

  // ==================== UI 订阅 (范式同 CallController.setListener) ====================

  /**
   * UI 订阅/退订。多实例共存时按对象删除 (toggle 语义, 组件 aboutToAppear/
   * aboutToDisappear 成对调用); undefined 仅作兼容 (退订最近加入者)。
   */
  setListener(l: GroupCallListener | undefined): void {
    if (l) {
      const idx = this.listeners.indexOf(l);
      if (idx >= 0) {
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

  /** 当前监听实例数 (面板销毁兜底用) */
  listenerCount(): number {
    return this.listeners.length;
  }

  getInfo(): GroupCallInfo {
    return this.info;
  }

  // ==================== 事件处理 ====================

  /** updateGroupCall (tl:10695): 通话状态权威推送 */
  private handleUpdateGroupCall(gc: Record<string, Object>): void {
    if (!gc) return;
    const cid = this.info.groupCallId;
    const gcId = (gc['id'] as number) ?? 0;
    // 已结束通话的迟到回灌 → 一律忽略。守卫置于 id 比较之前: 结束集合对当前/非当前
    // id 同样生效 — 原实现在 gcId!==cid 分支内双路均 return, has() 恒不生效
    // (R33-L4/E1 观察): leave 后 info.groupCallId 仍为旧 id, 同 cid 迟到
    // is_active=false 会穿透守卫把「已离开」文案覆盖为「已结束」。
    if (this.endedGroupCallIds.has(gcId)) return;
    // 非当前通话 (多会话并发) v1 不接管
    if (gcId !== cid) return;
    // 通话结束 (is_active=false): 服务端权威结束信号 → 统一收口
    if ((gc['is_active'] as boolean) === false) {
      this.finish(rs('groupcall_ended', '语音聊天已结束'));
      return;
    }
    const title: string = (gc['title'] as string) ?? '';
    if (title.length > 0) this.info.title = title;
    const sched: number = (gc['scheduled_start_date'] as number) ?? 0;
    if (sched > 0) this.info.scheduledStartDate = sched;
    this.info.isVideoChat = (gc['is_video_chat'] as boolean) === true;
    this.info.isRtmpStream = (gc['is_rtmp_stream'] as boolean) === true;
    // FIX-G3 ④: RTMP 直播不挂媒体层 — 服务端确认 is_rtmp_stream=true 后门控保持:
    // 立即停媒体 (join 窗口期已启动的媒体在此收口; 在途 start 由媒体会话代际守卫
    // 自撤销, FIX-G5), 后续 updateGroupCall 重复到达 stop() 幂等无副作用
    if (this.info.isRtmpStream) {
      const media: GroupCallMedia | undefined = this.media;
      if (media !== undefined) {
        media.stop().catch((e: Error) => {
          L.warn('GroupCall: RTMP 门控停媒体失败 %{public}s', JSON.stringify(e));
        });
      }
    }
    this.info.isOwned = (gc['is_owned'] as boolean) === true;
    this.info.canBeManaged = (gc['can_be_managed'] as boolean) === true;
    this.info.participantCount = (gc['participant_count'] as number) ?? 0;
    this.info.loadedAllParticipants = (gc['loaded_all_participants'] as boolean) === true;
    // R52 (16-call P2): 分页续拉兜底 — join 早期总数未知时 loadParticipants 仅 5 批
    // 上限, 服务端回灌总数后仍缺员 (count > 本地已拉) 且未判底 → 再触发续拉补齐
    // (loadGroupCallParticipants 可重复调用; loadingParticipants 在途守卫去重,
    // 在途期间本触发跳过, 由批循环自适应上界兜底)
    if (!this.info.loadedAllParticipants && this.info.participantCount > this.participants.size) {
      this.loadParticipants();
    }
    this.info.muteNewParticipants = (gc['mute_new_participants'] as boolean) === true;
    // R54 F05: 通话内发消息/反应权限回灌 (groupCall.can_send_messages, td_api.tl:7052;
    // 反应按钮/发送门控以此为权威, 服务端可随时翻转)
    this.info.canSendMessages = (gc['can_send_messages'] as boolean) === true;
    // R41-A12: 服务端录制状态回灌 (groupCall.record_duration/is_video_recorded,
    // td_api.tl:7052; 录制开始/结束/进行中均经 updateGroupCall 推送 — TDLibService
    // startGroupCallRecording 注释同源)。服务端值为权威, 覆盖 Joined 定时器本地
    // 递增 (防推送稀疏/同端联调无回灌时漂移), 修复 R40 FIX-25 G6 录制时长恒 0
    this.info.recordDuration = (gc['record_duration'] as number) ?? 0;
    this.info.isVideoRecorded = (gc['is_video_recorded'] as boolean) === true;
    const mySender = gc['message_sender_id'] as Record<string, Object> | undefined;
    if (mySender) {
      this.info.messageSenderId = GroupCallController.senderIdOf(mySender);
    }
    // 定时通话被创建确认 (is_active=true 且 scheduled 未来) → Scheduled
    const now: number = Math.floor(Date.now() / 1000);
    if (this.info.phase === GroupCallPhase.Creating && sched > now) {
      this.info.phase = GroupCallPhase.Scheduled;
    }
    // 加入确认: is_joined=true → Joined (媒体已在 join() 启动)
    const joined: boolean = (gc['is_joined'] as boolean) === true;
    if (joined && (this.info.phase === GroupCallPhase.Joining ||
      this.info.phase === GroupCallPhase.Scheduled || this.info.phase === GroupCallPhase.Creating)) {
      this.info.phase = GroupCallPhase.Joined;
      this.info.isJoined = true;
      // R19 实况窗: 加入确认 (服务端权威 is_joined) → 发布「语音聊天」实况窗
      // (标题+成员数+时长; 降级: canIUse 不支持/AGC 权益未开通 → 服务内静默, 不影响通话;
      //  RTMP 频道直播不发布 — 非通话场景, 实况窗语义不符; 1:1 通话互斥由业务层保证,
      //  服务单槽位覆盖)
      if (!this.info.isRtmpStream) {
        // R41 A11: chatId 注入 clickAction 跳转载荷 (实况窗点击 → 群通话面板)
        LiveViewService.getInstance().startGroupCallLiveView(this.info.chatName, this.info.chatId).catch(() => {});
      }
    }
    // need_rejoin: 服务端要求重新加入 (媒体会话失效, td_api.tl:7052 groupCall.need_rejoin:Bool)
    // — 自动触发 rejoinVideoChat 重建信令 + 媒体会话 (Fix 1: 原仅文案提示, 用户需手动
    // 重连; 现自动 rejoin, rejoining 守卫防递归 — join await 期间迟到 need_rejoin 不重入)
    if ((gc['need_rejoin'] as boolean) === true && this.info.phase === GroupCallPhase.Joined) {
      this.info.errorText = rs('groupcall_reconnecting', '连接已断开，正在重新连接…');
      this.emit();
      this.rejoinVideoChat().catch((e: Error) => {
        L.warn('GroupCall: need_rejoin 自动重连异常 %{public}s', JSON.stringify(e));
      });
      return;
    }
    this.emit();
  }

  /** updateGroupCallParticipant (tl:10700): 参与者增删/说话/静音/举手/音量 — 统一入口 */
  private handleUpdateParticipant(groupCallId: number, p: Record<string, Object>): void {
    if (groupCallId !== this.info.groupCallId || !p) return;
    const sender = p['participant_id'] as Record<string, Object> | undefined;
    if (!sender) return;
    const id: number = GroupCallController.senderIdOf(sender);
    const order: string = (p['order'] as string) ?? '';
    if (id === 0) return;
    // order 空串 = TDLib 移除信号 (参照 GroupCallManager.cpp "not synced user, needs to be deleted");
    // 本人条目不移除 (TDLib 保证 is_self 恒保留)
    if (order.length === 0) {
      let changed: boolean = this.participants.delete(id);
      // Fix 3: 参与者移除时同步清理反应状态 (防 stale 反应残留)
      if (this.participantReactions.delete(id)) {
        changed = true;
      }
      if (changed) {
        this.emitParticipants();
      }
      return;
    }
    const isCurrentUser: boolean = (p['is_current_user'] as boolean) === true;
    const existing: TGGcParticipant | undefined = this.participants.get(id);
    const audioSourceId: number = (p['audio_source_id'] as number) ?? 0;
    const isSpeaking: boolean = (p['is_speaking'] as boolean) === true;
    const isHandRaised: boolean = (p['is_hand_raised'] as boolean) === true;
    const isMutedForAll: boolean = (p['is_muted_for_all_users'] as boolean) === true;
    const isMutedForMe: boolean = (p['is_muted_for_current_user'] as boolean) === true;
    const volumeLevel: number = (p['volume_level'] as number) ?? 0;
    const item: TGGcParticipant = {
      participantId: id,
      senderType: (sender['@type'] as string) ?? 'messageSenderUser',
      audioSourceId: audioSourceId,
      isCurrentUser: isCurrentUser,
      isSpeaking: isSpeaking,
      isHandRaised: isHandRaised,
      isMutedForAllUsers: isMutedForAll,
      isMutedForCurrentUser: isMutedForMe,
      canUnmuteSelf: (p['can_unmute_self'] as boolean) === true,
      canBeMutedForAllUsers: (p['can_be_muted_for_all_users'] as boolean) === true,
      canBeUnmutedForAllUsers: (p['can_be_unmuted_for_all_users'] as boolean) === true,
      canBeMutedForCurrentUser: (p['can_be_muted_for_current_user'] as boolean) === true,
      canBeUnmutedForCurrentUser: (p['can_be_unmuted_for_current_user'] as boolean) === true,
      volumeLevel: volumeLevel,
      order: order,
      name: existing ? existing.name : '',
    };
    this.participants.set(id, item);
    // Fix 3: 参与者反应回灌 (updateGroupCallParticipant.reaction 字段;
    // TGGcParticipant 模型无 reaction 字段 → 控制器侧 participantReactions Map 补;
    // 空 reaction = 反应已过期/取消 → delete; 变化时下方 emitParticipants 刷新 UI)
    const reaction: string = (p['reaction'] as string) ?? '';
    if (reaction.length > 0) {
      this.participantReactions.set(id, reaction);
    } else {
      this.participantReactions.delete(id);
    }
    // 本人条目 → 同步我的静音/举手/音频源 (服务端权威回灌, 覆盖乐观更新)
    if (isCurrentUser) {
      this.info.isMuted = isMutedForAll || isMutedForMe;
      this.info.isHandRaised = isHandRaised;
      this.myAudioSourceId = audioSourceId;
    }
    // 名字惰性解析 (缓存防重复请求; 仅首次出现时触发)
    if (!existing && item.name.length === 0) {
      this.resolveName(item);
    }
    this.emitParticipants();
  }

  /** updateGroupCallParticipants (tl:10706): 加密成员名单 (仅新 group call/直播故事)。
   *  v1 仅记录 ids (供 37a banGroupCallParticipants 联动), 不生成参与者条目 */
  private handleUpdateParticipants(groupCallId: number, ids: Object[] | undefined): void {
    if (groupCallId !== this.info.groupCallId || !ids) return;
    // 存为最近名单供后续联动 (无 UI 消费; 视频聊天不推送此事件)
    if (ids.length > 0) {
      L.info('GroupCall: 加密成员名单 %{public}d 人', ids.length);
    }
  }

  /** updateChatVideoChat (tl:10407): chat 级 video chat 状态 (入口横幅/服务消息点击判断) */
  private handleUpdateChatVideoChat(chatId: number,
    vc: Record<string, Object> | undefined | null): void {
    if (chatId === 0) return;
    // video_chat 为 null = 该会话无通话 (TDLib 以 null 清空 chat 级状态)
    if (vc === undefined || vc === null) {
      this.chatVideoChats.delete(chatId);
    } else {
      this.chatVideoChats.set(chatId, vc);
    }
    // R15-37g: 广播会话级通话状态变化 → 会话头部"语音聊天"入口实时显隐 (进行中/已结束即时切换)
    NotificationCenter.getInstance().post(TGEvent.GroupCallChatState, chatId);
    // 当前会话的 video chat 变化 → 同步本地 groupCallId (加入路径常以 chat 状态先行到达)
    if (chatId === this.info.chatId) {
      const gcId = (vc !== undefined && vc !== null ? (vc['group_call_id'] as number) : 0) ?? 0;
      if (gcId > 0 && this.info.groupCallId === 0) {
        this.info.groupCallId = gcId;
        this.emit();
      }
    }
  }

  // ==================== 录制 / 扬声器路由 (R15-37h) ====================
  // 服务端录制动作已收敛至控制器 (R53 任务卡 022/status-022-F022): 面板原直连
  // TDLibService 的录制入口 (GroupCallPanel.ets 唯一 TDLib 直连点) 切换为
  // startRecording/endRecording — 与 leave/end/静音等同消费范式; 组织者
  // can_be_managed 门控在面板 (仅视频聊天可用服务端录制, survey §4.4 R5)。
  // 扬声器路由仍为面板层能力 (audioRoutingManager setCommunicationDevice,
  // 与 TDLib 信令无关), 控制器不接管。
  // R41-A12 (R40 FIX-25 G6): 录制状态跟踪在控制器 — updateGroupCall 回灌
  // record_duration/is_video_recorded 进 GroupCallInfo (handleUpdateGroupCall),
  // Joined 定时器本地逐秒递增兜底 (startTimer), 供面板 buildLiveInfo 填充录制
  // 状态条 (R14-fix37e §6 联动待办① 的控制器侧完成, 面板填充为尾段待办)。

  /**
   * 开始服务端录制 (startGroupCallRecording, td_api.h:62124; 仅视频聊天可用,
   * 需 groupCall.can_be_managed — 权限门控在面板, 本方法仅守卫当前通话存在)。
   * 录制状态服务端经 updateGroupCall (record_duration/is_video_recorded) 回灌
   * (handleUpdateGroupCall 已跟踪, R41-A12), 返回 true 仅表示信令已发出。
   * @param title 录制标题 (空=默认标题)
   * @param recordVideo 同时录制视频
   * @param usePortraitOrientation 竖屏录制
   * @returns true=已发出; false=无通话/调用失败 (errorText 已置位)
   */
  async startRecording(title: string = '', recordVideo: boolean = false,
    usePortraitOrientation: boolean = false): Promise<boolean> {
    const cid = this.info.groupCallId;
    if (cid <= 0) return false;
    try {
      await TDLibService.getInstance().startGroupCallRecording(cid, title, recordVideo, usePortraitOrientation);
      return true;
    } catch (e) {
      this.info.errorText = this.errorTextOf(e as TDError);
      this.emit();
      return false;
    }
  }

  /** 结束服务端录制 (endGroupCallRecording, td_api.h:46738);
   *  @returns true=已发出; false=无通话/调用失败 (errorText 已置位) */
  async endRecording(): Promise<boolean> {
    const cid = this.info.groupCallId;
    if (cid <= 0) return false;
    try {
      await TDLibService.getInstance().endGroupCallRecording(cid);
      return true;
    } catch (e) {
      this.info.errorText = this.errorTextOf(e as TDError);
      this.emit();
      return false;
    }
  }

  // ==================== 工具 ====================

  /** 我的发送者 id (message_sender_id 摘要; 0=未知 — 服务端回 updateGroupCall 前不可用) */
  private mySenderId(): number {
    if (this.info.messageSenderId !== 0) return this.info.messageSenderId;
    // 兜底: 本人参与者条目
    let mine: number = 0;
    this.participants.forEach((p: TGGcParticipant) => {
      if (p.isCurrentUser && mine === 0) mine = p.participantId;
    });
    return mine;
  }

  /** MessageSender 对象 → 摘要 id (messageSenderUser.user_id / messageSenderChat.chat_id) */
  private static senderIdOf(s: Record<string, Object>): number {
    const t = s['@type'] as string;
    if (t === 'messageSenderUser') {
      return (s['user_id'] as number) ?? 0;
    }
    if (t === 'messageSenderChat') {
      return (s['chat_id'] as number) ?? 0;
    }
    return 0;
  }

  /** 摘要 id → MessageSender 对象 (正=用户/负=频道; 约定同 TDLibService.ets:1125);
   *  返回 Record 而非 SenderLike — '@type' 字段名无法点访问, 接口形态下索引访问被
   *  arkts-no-props-by-index 禁止 (R32 C15) */
  private static senderOf(id: number): Record<string, Object> {
    if (id > 0) {
      return { '@type': 'messageSenderUser', 'user_id': id };
    }
    return { '@type': 'messageSenderChat', 'chat_id': id };
  }

  /** 参与者名异步解析 (user → getUser; 频道 → getChat; 缓存防重) */
  private resolveName(p: TGGcParticipant): void {
    const cached: string | undefined = this.nameCache.get(p.participantId);
    if (cached !== undefined) {
      p.name = cached;
      this.emitParticipants();
      return;
    }
    const onDone = (name: string): void => {
      this.nameCache.set(p.participantId, name);
      const cur = this.participants.get(p.participantId);
      if (cur) {
        cur.name = name;
        this.emitParticipants();
      }
    };
    if (p.senderType === 'messageSenderChat') {
      TDLibService.getInstance().getChat(p.participantId).then((c: Record<string, Object>) => {
        onDone((c['title'] as string) ?? '');
      }).catch(() => {});
    } else {
      TDLibService.getInstance().getUser(p.participantId).then((u: Record<string, Object>) => {
        const first: string = (u['first_name'] as string) ?? '';
        const last: string = (u['last_name'] as string) ?? '';
        onDone((first + ' ' + last).trim());
      }).catch(() => {});
    }
  }

  /** 错误文案 (轻量分类; 深度错误码分类归 37a TDLibService 层) */
  private errorTextOf(e: TDError): string {
    const msg = (e.message ?? '') as string;
    if (msg.indexOf('VOICE_MESSAGES_FORBIDDEN') >= 0) return rs('groupcall_voice_forbidden', '无法在此会话发起语音聊天');
    if (msg.indexOf('GROUP_CALL_') >= 0 || msg.indexOf('VIDEO_CHAT_') >= 0) return rs('groupcall_op_failed', '语音聊天操作失败');
    if (msg.length > 0) return msg;
    return rs('action_failed', '操作失败');
  }

  /** 通话计时/倒计时 (Scheduled → 倒计时 emit; Joined → 时长累计; 范式同 CallController) */
  private startTimer(): void {
    this.stopTimer();
    this.timer = setInterval(() => {
      if (this.info.phase === GroupCallPhase.Scheduled) {
        // 倒计时归零 → 服务端应已转 is_active (回 updateGroupCall); 未收到则提示刷新
        if (this.getScheduledRemainSec() === 0 && this.info.scheduledStartDate > 0) {
          // 保持 Scheduled 由 updateGroupCall 权威推进 (本地不抢转, 防与服务端错位)
        }
        this.emit();
      } else if (this.info.phase === GroupCallPhase.Joined) {
        this.info.durationSec++;
        // R41-A12: 服务端录制进行中 (record_duration>0) → 本地逐秒递增录制时长
        // (对齐 durationSec 范式, 不另起计时器; 录制结束回灌 0 即停; 服务端
        // updateGroupCall 回灌为权威覆盖, 双通道保证录制状态条持续走动)
        if (this.info.recordDuration > 0) {
          this.info.recordDuration++;
        }
        this.emit();
        // R19 实况窗: 时长/成员数同步 (复用 durationSec 与 participantCount, 不另起计时器;
        // 每秒一次低于官方限流; 服务内静默降级)
        LiveViewService.getInstance().updateGroupCallLiveView(
          this.info.chatName, this.info.participantCount, this.info.durationSec,
          this.info.isMuted).catch(() => {});
      }
    }, 1000) as number;
  }

  private stopTimer(): void {
    if (this.timer >= 0) {
      clearInterval(this.timer);
      this.timer = -1;
    }
  }

  /** 会话级状态重置 (create/join 入口; 不重置 groupCallId — 由调用方赋值) */
  private resetCall(chatId: number, chatName: string): void {
    this.stopTimer();
    // FIX-G2 ②: 说话检测状态随会话重置 (防旧通话残留上报)
    this.cancelSpeakingStopTimer();
    this.speakingReported = false;
    // FIX-G3 ②/③: 媒体联动状态随会话重置 (远端高亮/降级标记不跨通话残留)
    this.mediaSpeaking = false;
    this.mediaFailed = false;
    this.participants.clear();
    // Fix 3: 反应状态随会话重置 (新通话不残留旧反应)
    this.participantReactions.clear();
    // Fix 1: rejoining 守卫不在 resetCall 中复位 — rejoinVideoChat() 调用 join()
    // → join() 调用 resetCall(), 若此处清 rejoining 会破坏 rejoinVideoChat 的 finally
    // 守卫 (join await 期间迟到 need_rejoin 可重入); rejoining 仅由 rejoinVideoChat
    // 的 finally 与 finish() 复位
    this.nameCache.clear();
    this.myAudioSourceId = 0;
    this.info = {
      phase: GroupCallPhase.Idle, groupCallId: 0, chatId: chatId, chatName: chatName,
      title: '', isVideoChat: false, isRtmpStream: false, isOwned: false,
      canBeManaged: false, messageSenderId: 0, isMuted: false, isHandRaised: false,
      isJoined: false, participantCount: 0, scheduledStartDate: 0, durationSec: 0,
      recordDuration: 0, isVideoRecorded: false,
      errorText: '', joinPayload: '', inviteLink: '', muteNewParticipants: false,
    loadedAllParticipants: false, canSendMessages: false,
    };
  }

  /** 记录已结束的通话 id (有上限, 防 Set 无限增长) */
  private trackEnded(cid: number): void {
    if (cid <= 0) return;
    this.endedGroupCallIds.add(cid);
    if (this.endedGroupCallIds.size > GroupCallController.MAX_ENDED_TRACK) {
      const first = this.endedGroupCallIds.keys().next();
      if (!first.done) {
        this.endedGroupCallIds.delete(first.value);
      }
    }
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

  private emitParticipants(): void {
    for (const l of this.listeners) {
      try {
        l.onParticipantsChange();
      } catch (e) {
        // 单个监听异常不影响其他实例
      }
    }
  }

  // ==================== 群通话屏幕共享 (R54 F04 群呼侧补全) ====================

  /** 屏幕共享开关状态 (R54 F04 群呼侧; 当前恒 false — 能力门控同 1:1 通话,
   *  ScreenShareService.isInCallSharingSupported 返回 false 时不可开启) */
  private screenSharing: boolean = false;

  /** R54 F04: 群通话屏幕共享能力门控 (透传 ScreenShareService — 同 1:1 通话三层阻断:
   *  系统通话中断录屏 / ArkTS 无码流输出 / @ohos/webrtc 无帧注入 API, 当前恒 false;
   *  NAPI 桥落地后随服务闸门点亮, GroupCallPanel 据此决定「分享屏幕」按钮是否渲染) */
  screenShareSupported(): boolean {
    return ScreenShareService.getInstance().isInCallSharingSupported();
  }

  /**
   * R54 F04: 群通话屏幕共享开关 (GroupCallPanel 分享屏幕按钮入口; 能力不足时降级提示,
   * 不破坏通话媒体)。当前实现: 能力门控 false → 置状态栏提示 (Joined 期 errorText 显示
   * 「当前设备不支持屏幕共享」) 并返回 false; 未来 NAPI 桥落地后: 调用
   * TDLibService.startGroupCallScreenSharing/endGroupCallScreenSharing + ScreenShareService
   * 启停屏幕采集与帧注入, 成功则同步 screenSharing 并广播。
   * @returns true=共享状态已切换; false=能力不足/调用失败 (提示已置位)
   */
  async setScreenSharingEnabled(enabled: boolean): Promise<boolean> {
    if (!this.screenShareSupported()) {
      if (this.info.phase === GroupCallPhase.Joined) {
        this.info.errorText = rs('call_screen_share_unsupported', '当前设备不支持屏幕共享');
        this.emit();
      }
      return false;
    }
    const cid = this.info.groupCallId;
    if (cid <= 0 || this.info.phase !== GroupCallPhase.Joined) return false;
    try {
      if (enabled) {
        await TDLibService.getInstance().startGroupCallScreenSharing(cid);
      } else {
        await TDLibService.getInstance().endGroupCallScreenSharing(cid);
      }
      this.screenSharing = enabled;
      this.emit();
      return true;
    } catch (e) {
      L.warn('GroupCall: 屏幕共享切换失败 %{public}s', JSON.stringify(e));
      this.info.errorText = rs('call_screen_share_unsupported', '当前设备不支持屏幕共享');
      this.emit();
      return false;
    }
  }

  /** 暂停/恢复群通话屏幕共享 (toggleGroupCallScreenSharingIsPaused; 仅屏幕共享进行中可调) */
  async toggleScreenSharingPaused(isPaused: boolean): Promise<boolean> {
    if (!this.screenSharing) return false;
    const cid = this.info.groupCallId;
    if (cid <= 0 || this.info.phase !== GroupCallPhase.Joined) return false;
    try {
      await TDLibService.getInstance().toggleGroupCallScreenSharingIsPaused(cid, isPaused);
      return true;
    } catch (e) {
      L.warn('GroupCall: 屏幕共享暂停切换失败 %{public}s', JSON.stringify(e));
      return false;
    }
  }

  /** 当前屏幕共享开关状态 (GroupCallPanel 按钮初值同步) */
  isScreenSharing(): boolean {
    return this.screenSharing;
  }
}

import { GroupCallController, GroupCallPhase, GroupCallInfo, TGGcParticipant, GroupCallListener, GroupCallMediaAdapter, rs } from '@tgoh/core';
import { ThemeManager, avatarColor, avatarColorByName } from '@tgoh/uicomponents';
import { GroupCallLiveView, GroupCallLiveInfo, TGReactionBurst } from '@tgoh/uicomponents';
import {
  SYM_MIC, SYM_SPEAKER_SLASH, SYM_SPEAKER_WAVE, SYM_LINK, SYM_MESSAGE,
  SYM_PHONE_DOWN, SYM_STOP, SYM_XMARK, SYM_VIDEO, SYM_HOURGLASS,
} from '@tgoh/uicomponents';
import { pasteboard } from '@kit.BasicServicesKit';
// 扬声器路由 (37h): audio.getAudioManager().getRoutingManager() — 通信设备激活/取消。
// 官方标注该接口"后续版本废弃", 迁移路径见 toggleSpeaker 注释 (harmonyos-docs
// arkts-apis-audio-AudioRoutingManager.md / audio-output-device-switcher.md)
import { audio } from '@kit.AudioKit';
import { Logger } from '@tgoh/utils';

const L: Logger = Logger.module('GroupCallPanel');

/**
 * 群组通话/直播面板 — 语音聊天与直播域 UI (FIX-37c)
 *
 * 挂载位置: features/history (会话域) — HistoryPanel.renderOverlays 内 bindSheet
 * 窗口级 Sheet (契约 §2.1.A/§3 #7: 平板/2in1 SheetType.CENTER 480×560, 手机
 * detents LARGE, 见 HistoryPanel.groupCallSheetOptions; 原 PCOverlay 居中卡片已随
 * 面板 Sheet 化迁移)。
 * 入口: ① 服务消息点击 (mapper video_chat_* serviceAction → MessageRow.onGroupCallClick
 * → HistoryPanel.handleGroupCallClick); ② 会话头部入口 (TGChatHeader/MainWindow 经
 * TGEvent.OpenGroupCall 分发 → HistoryPanel.groupCallOpenCb 打开, R15-37g 已落地)。
 *
 * 数据源 (37b core/system/GroupCallController.ets, 单例; 以实际 import 为准 — 本文件
 * 已按 37b 落地接口核对):
 *   GroupCallPhase (Idle/Creating/Scheduled/Joining/Joined/Ended)
 *   GroupCallInfo (phase/groupCallId/chatId/chatName/title/isVideoChat/isRtmpStream/
 *     isOwned/canBeManaged/isMuted/isJoined/participantCount/scheduledStartDate/
 *     durationSec/errorText/inviteLink/muteNewParticipants)
 *   TGGcParticipant (participantId/senderType/name/isSpeaking/isMutedForAllUsers/
 *     isHandRaised/isCurrentUser …)
 *   join(chatId, chatName, groupCallId, inviteHash?, joinMuted?, participantId?)
 *     → Promise<boolean>; leave()/end()/toggleMyMuted(muted)/getInviteLink()/
 *     getInfo()/getParticipants()/setListener(l)/listenerCount()
 *   面板只消费控制器, 不直接发 TDLib 请求 (R53 任务卡 022/status-022-F022 落地后
 *   已无例外: 录制信令 startRecording/endRecording 收敛至控制器, 见 toggleRecording
 *   注释; 参与者/状态由 listener 推送 (onParticipantsChange 无参回调, 列表经
 *   getParticipants() 拉取)。
 *
 * 已知技术债 (与 1:1 通话同源, CallController 头注释):
 *   - 媒体层走 37d GroupCallMediaSession (@ohos/webrtc VOICE_COMMUNICATION 3A);
 *     与真实 Telegram 端 (tgcalls 协议) 不互通, 仅同端联调 — 已知限制, 非本文件范围。
 *
 * R31 FIX-G3 媒体联动 (媒体层经 EntryAbility 注入 GroupCallMediaAdapter, 控制器
 * 为唯一驱动方, 面板只消费控制器状态):
 *   ① 静音网格: toggleMyMuted → media.setMuted + self 磁贴静音位同步 +
 *      onParticipantsChange 刷新 (媒体层静音状态 → 网格图标, 不等服务端回灌)
 *   ② 说话高亮: 媒体层 onRemoteAudioLevel (CSRC 聚合电平) → 控制器阈值滞回 →
 *      onMediaSpeakingChange → 磁贴绿圈 (与 TDLib is_speaking 叠加)
 *   ③ 静音双向: UI 点击 → 媒体 + TDLib 信令双通道; 媒体降级 (Failed) → 控制器
 *      强制静音回读 + 网格 self 静音, 拒解除直到媒体恢复
 *   ④ RTMP 门控: 频道 RTMP 直播不挂媒体层 (join 门控 + updateGroupCall 确认兜底停),
 *      静音/PTT 按钮在直播场景隐藏
 *   - 扬声器路由 (37h 已落地): @kit.AudioKit audioRoutingManager
 *     setCommunicationDevice(SPEAKER) — 官方标注后续版本废弃, 迁移
 *     AudioSessionManager.setDefaultOutputDevice (API 20+)/AVCastPicker 见 toggleSpeaker。
 *   - 服务端录制声明文案 (37e): 直播场景状态行提示, 服务端录制仅视频聊天可用;
 *     录制状态双通道 (R42-A1): 按钮态 recording 为乐观镜像, 状态条
 *     recordDuration/isVideoRecorded 由控制器回灌 (GroupCallInfo, R41-A12) 驱动。
 */

/** 参与者磁贴状态角标: 无角标 (普通) */
const PART_NONE: number = 0;
/** 参与者磁贴状态角标: 静音 */
const PART_MUTED: number = 1;
/** 参与者磁贴状态角标: 发言中 */
const PART_SPEAKING: number = 2;
/** 参与者磁贴状态角标: 举手 */
const PART_RAISED: number = 3;

/** 结束态停留秒数 (远端结束/失败后自动收起, 留出查看时长) */
const ENDED_AUTO_CLOSE_MS: number = 2500;

/** PTT 长按判定阈值 (毫秒; 按住超过视为"按住说话", 否则为点击切换静音) */
const PTT_HOLD_MS: number = 250;

/** 通话反应条 emoji 集 (R54 F05; 对齐官方客户端语音聊天反应行 — Android
 *  GroupCallActivity reactionsContainerLayout 同款; 反应=单 emoji 消息, 见
 *  GroupCallController.sendReaction 注释) */
const GROUP_CALL_REACTIONS: string[] = ['❤️', '👍', '👎', '🎉', '🔥', '😂'];

/** 通话反应浮层渲染项 (id 为实例内自增唯一键, emoji 为浮层文本) */
interface ReactionBurstItem {
  id: number;
  emoji: string;
}

/** 参与者磁贴 @Param 默认占位 (ArkTS 需默认初始化; LazyForEach 每次传入真实参与者,
 *  默认值仅占位 — CallLogPanel.BLANK_ROW 同款) */
const BLANK_PARTICIPANT: TGGcParticipant = {
  participantId: 0,
  senderType: 'messageSenderUser',
  audioSourceId: 0,
  isCurrentUser: false,
  isSpeaking: false,
  isHandRaised: false,
  isMutedForAllUsers: false,
  isMutedForCurrentUser: false,
  canUnmuteSelf: false,
  canBeMutedForAllUsers: false,
  canBeUnmutedForAllUsers: false,
  canBeMutedForCurrentUser: false,
  canBeUnmutedForCurrentUser: false,
  volumeLevel: 0,
  order: '',
  name: '',
};

/**
 * 参与者网格 LazyForEach 数据源 (R56 P1: 参与者可>50, 原 Scroll+Flex 全量构建 →
 * Grid 虚拟化只渲染可视区; 同 ReactionGridDataSource/GifDataSource 范式)。
 * 行组件渲染依赖的面板态 (音量滑杆展开/预览、媒体层远端发言、可管理) 由面板经
 * setItems/reload/refreshItem 通知刷新 — LazyForEach 不因父级 @Local 变化重跑
 * itemGenerator, 行组件 @Param 刷新必须走数据源通知 (HistoryDataSource 同款约定)。
 */
class GroupCallParticipantDataSource implements IDataSource {
  private items: TGGcParticipant[] = [];
  private listeners: DataChangeListener[] = [];

  totalCount(): number {
    return this.items.length;
  }

  getData(index: number): TGGcParticipant {
    return this.items[index];
  }

  registerDataChangeListener(listener: DataChangeListener): void {
    // 重复注册去重 (if/else 重建窗口期 LazyForEach 可能对同一实例重复注册, 对齐 HistoryDataSource)
    if (this.listeners.indexOf(listener) >= 0) {
      return;
    }
    this.listeners.push(listener);
  }

  unregisterDataChangeListener(listener: DataChangeListener): void {
    const idx = this.listeners.indexOf(listener);
    if (idx >= 0) {
      this.listeners.splice(idx, 1);
    }
  }

  /** 整表替换 (onParticipantsChange/加入同步; 全量 reload 与 ForEach 整表 diff 同语义) */
  setItems(items: TGGcParticipant[]): void {
    this.items = items;
    this.reload();
  }

  /** 全量通知 (影响多行的面板态: 发言聚合/可管理/音量展开互斥切换) */
  reload(): void {
    for (const l of this.listeners) {
      l.onDataReloaded();
    }
  }

  /** 单行通知 (音量滑杆拖动热路径: 仅刷新被拖动磁贴, 免整网格重建) */
  refreshItem(participantId: number): void {
    const idx = this.items.findIndex((it: TGGcParticipant): boolean => it.participantId === participantId);
    if (idx < 0) return;
    for (const l of this.listeners) {
      l.onDataChange(idx);
    }
  }
}

/**
 * 参与者磁贴 (R56 P1: 网格行组件, @ReusableV2 — 契约 §2.1.D; 零 @Local, 全部渲染
 * 派生自 @Param p 与面板态 @Param, 交互上抛 @Event, aboutToReuse 无 @Local 可重置)。
 * 原面板 @Builder participantTile 整体迁入 — @ReusableV2 组件禁止经 @Builder 实例化
 * (10905244, StoryViewer R32 收口), 行组件直接实例化于 LazyForEach itemGenerator
 * (CallLogRowView 同款); 行 @Param 刷新依赖数据源通知 (GroupCallParticipantDataSource)。
 * 头像=首字母+avatarColor 色块, 同 CallScreen 头像范式; 照片头像为后续增强。
 */
@ComponentV2
@ReusableV2
struct GroupCallParticipantTile {
  /** 参与者数据 (key=participantId 稳定键; 正=用户/负=频道, TDLib messageSender) */
  @Param p: TGGcParticipant = BLANK_PARTICIPANT;
  /** 我可管理 (管理员长按/右键静音菜单门控, 面板 @Local 经数据源通知刷新) */
  @Param canManage: boolean = false;
  /** 媒体层远端发言聚合态 (FIX-G3 ② 说话高亮兜底, 面板 @Local 同步) */
  @Param remoteSpeaking: boolean = false;
  /** 音量滑杆展开的参与者 id (面板单开互斥; 0=全部收起 — 同屏只展示一个滑杆) */
  @Param volumeOpenId: number = 0;
  /** 音量滑杆拖动中的本地预览值 (0..200 UI %; 松手/点击才提交信令, 不随拖动刷服务端) */
  @Param volumePreviewPct: number = 100;
  /** 音量行点击 → 展开/收起 (面板 toggleVolume) */
  @Event onToggleVolume: (p: TGGcParticipant) => void = () => {};
  /** 滑杆拖动/松手/点击 → 面板 (Moving 仅预览刷新, End/Click 提交信令) */
  @Event onVolumeChange: (p: TGGcParticipant, pct: number, mode: SliderChangeMode) => void = () => {};
  /** 管理员静音/解除静音 → 面板 setParticipantMuted */
  @Event onSetMuted: (p: TGGcParticipant, muted: boolean) => void = () => {};

  /** 参与者磁贴状态角标判定 (发言优先, 其次全员静音/举手) */
  private tileState(): number {
    if (this.p.isSpeaking) return PART_SPEAKING;
    if (this.p.isMutedForAllUsers) return PART_MUTED;
    if (this.p.isHandRaised) return PART_RAISED;
    return PART_NONE;
  }

  /** 参与者磁贴状态文案 */
  private tileStateText(): string {
    if (this.p.isSpeaking) return rs('groupcall_speaking', '发言中');
    if (this.p.isMutedForAllUsers) return rs('muted', '已静音');
    if (this.p.isHandRaised) return rs('groupcall_raise_hand', '举手');
    return '';
  }

  /**
   * 说话高亮圈判定 (FIX-G3 ②): TDLib is_speaking (updateGroupCallParticipant
   * 逐人权威, 多对多场景) 或 媒体层远端聚合电平 (remoteSpeaking, 同端联调无信令
   * 回灌时兜底)。聚合电平无法区分具体说话人 (CSRC 无 participant 映射, 37d 简化) —
   * 电平高亮应用于全部"可发言"远端候选 (非本人/非全员静音/有音频源);
   * 真实多人场景以 is_speaking 逐人准确高亮, 聚合电平仅作整体活跃指示。
   */
  private isTileSpeaking(): boolean {
    if (this.p.isSpeaking) return true;
    if (!this.remoteSpeaking) return false;
    return !this.p.isCurrentUser && !this.p.isMutedForAllUsers && !this.p.isMutedForCurrentUser
      && this.p.audioSourceId > 0;
  }

  /** 参与者收听音量百分比 (units 1..20000 → UI %, td_api.tl:14236「hundreds of percents」;
   *  0=未设置/服务端未回灌 → 默认 100) */
  private volPercentOf(): number {
    return this.p.volumeLevel > 0 ? this.p.volumeLevel / 100 : 100;
  }

  /**
   * 参与者管理菜单 (F52: R48-A37 A2 管理员静音参与者无 UI — toggleParticipantMuted
   * 0 消费方销项)。仅管理员可见 (canManage = groupCall.can_be_managed 门控),
   * 本人磁贴不挂 (自己静音走底部麦克风按钮); 菜单项按参与者权限字段显隐:
   *   canBeMutedForAllUsers   → 「静音」  (toggleParticipantMuted true)
   *   canBeUnmutedForAllUsers → 「取消静音」(toggleParticipantMuted false)
   * 两字段由控制器 updateGroupCallParticipant 回灌 (TDLib 权威), 静音结果再经
   * 回灌刷新磁贴角标 — 无本地乐观镜像。非管理员/本人/无权参与者 → if 分支不
   * 渲染 → 空 builder 不出菜单 (同 MediaViewer.viewerCtxMenu 范式)。
   * B6「为我说静音」(canBeMutedForCurrentUser) 维持 P3 登记, 未在本任务范围。
   */
  @Builder
  participantMenu(p: TGGcParticipant) {
    if (this.canManage && !p.isCurrentUser &&
      (p.canBeMutedForAllUsers || p.canBeUnmutedForAllUsers)) {
      Menu() {
        if (p.canBeMutedForAllUsers) {
          MenuItem({ content: rs('groupcall_mute_participant', '静音'), startIcon: SYM_SPEAKER_SLASH })
            .onClick(() => { this.onSetMuted(p, true); })
        }
        if (p.canBeUnmutedForAllUsers) {
          MenuItem({ content: rs('groupcall_unmute_participant', '取消静音'), startIcon: SYM_SPEAKER_WAVE })
            .onClick(() => { this.onSetMuted(p, false); })
        }
      }
    }
  }

  build() {
    Column() {
      Stack() {
        Text(this.p.name.length > 0 ? String.fromCodePoint(this.p.name.codePointAt(0) ?? 0x3F).toUpperCase() : '?')
          .fontSize(20)
          .fontColor(Color.White)
          .fontWeight(FontWeight.Medium)
          .textAlign(TextAlign.Center)
          .width(56)
          .height(56)
          .backgroundColor(this.p.participantId > 0 ? avatarColor(this.p.participantId) : avatarColorByName(this.p.name))
          .borderRadius(28)
        // 状态角标 (右下角): 静音/发言/举手
        if (this.tileState() === PART_MUTED) {
          SymbolGlyph(SYM_SPEAKER_SLASH)
            .fontSize(12)
            .fontColor([Color.White])
            .width(18)
            .height(18)
            .backgroundColor($r('app.color.pc_red'))
            .borderRadius(9)
            .position({ x: 40, y: 40 })   // R6-8: 原 {right,bottom}=-2 非法键 → 角标落中央; 56-18+2 右下外伸 2vp
        } else if (this.tileState() === PART_SPEAKING) {
          SymbolGlyph(SYM_SPEAKER_WAVE)
            .fontSize(12)
            .fontColor([Color.White])
            .width(18)
            .height(18)
            .backgroundColor($r('app.color.pc_online'))
            .borderRadius(9)
            .position({ x: 40, y: 40 })   // R6-8: 原 {right,bottom}=-2 非法键 → 角标落中央; 56-18+2 右下外伸 2vp
        } else if (this.tileState() === PART_RAISED) {
          Text('✋')
            .fontSize(11)
            .width(18)
            .height(18)
            .textAlign(TextAlign.Center)
            .backgroundColor($r('app.color.pc_accent'))
            .borderRadius(9)
            .position({ x: 40, y: 40 })   // R6-8: 原 {right,bottom}=-2 非法键 → 角标落中央; 56-18+2 右下外伸 2vp
        }
        // 自己徽标 (左上角; is_current_user)
        if (this.p.isCurrentUser) {
          Text(rs('groupcall_me', '我'))
            .fontSize(10)
            .fontColor(Color.White)
            .width(18)
            .height(18)
            .textAlign(TextAlign.Center)
            .backgroundColor($r('app.color.pc_accent'))
            .borderRadius(9)
            .position({ x: -2, y: -2 })   // R6-8: 原 {left,top}=-2 非法键; 左上外伸 2vp
        }
      }
      .width(56)
      .height(56)
      // FIX-G3 ②: 说话高亮圈 (is_speaking / 媒体层聚合电平 → 绿圈描边; 内缩 2px
      // 由 border 绘制, 头像底色不变)
      .border({ width: this.isTileSpeaking() ? 2 : 0, color: $r('app.color.pc_online') })
      .borderRadius(30)
      Text(this.p.name.length > 0 ? this.p.name : rs('groupcall_participants', '参与者'))
        .fontSize(13)
        .fontColor(ThemeManager.instance.colors.textPrimary)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .margin({ top: 8 })
      Text(this.tileStateText())
        .fontSize(11)
        // 发言中绿色强调, 其余灰
        .fontColor(this.p.isSpeaking ? $r('app.color.pc_online') : $r('app.color.pc_text_hint'))
        .margin({ top: 2 })
      // FIX-A3 (R34-L3 销项): 参与者收听音量 — 非本人磁贴音量行 (图标+百分比),
      // 点击展开 0..200% 滑杆 (单开互斥); 拖动(Moving)仅更新本地预览, 松手/点击
      // 才 commitVolume → 控制器 setParticipantVolumeLevel (TDLib 信令 + 媒体层
      // 播放增益, units=UI%×100, O4 换算)。本人音量无意义 (听自己), 不显示。
      if (!this.p.isCurrentUser) {
        Row() {
          SymbolGlyph(SYM_SPEAKER_WAVE)
            .fontSize(13)
            .fontColor([this.volumeOpenId === this.p.participantId ? $r('app.color.pc_accent') : $r('app.color.pc_text_hint')])
          Text(String(this.volumeOpenId === this.p.participantId ? this.volumePreviewPct : this.volPercentOf()) + '%')
            .fontSize(11)
            .fontColor(this.volumeOpenId === this.p.participantId ? $r('app.color.pc_accent') : $r('app.color.pc_text_hint'))
            .margin({ left: 3 })
        }
        .margin({ top: 4 })
        .onClick(() => { this.onToggleVolume(this.p); })
        .accessibilityText(rs('groupcall_volume', '音量'))
        if (this.volumeOpenId === this.p.participantId) {
          Slider({
            value: this.volumePreviewPct,
            min: 0,
            max: 200,
            step: 1,
            style: SliderStyle.InSet,
          })
            .blockColor(Color.White)
            .trackColor($r('app.color.pc_divider'))
            .selectedColor($r('app.color.pc_accent'))
            .margin({ top: 4 })
            .onChange((v: number, mode: SliderChangeMode) => {
              this.onVolumeChange(this.p, v, mode);
            })
            .accessibilityText(rs('groupcall_volume', '音量'))
        }
      }
    }
    // R56 P1: Grid 列宽固定 150vp (repeat(auto-fill, 150)) — 展开态不再加宽到 210,
    // 超出列宽会遮挡相邻磁贴; 滑杆在 134vp 内容宽内可正常操作
    .width(150)
    .padding({ top: 12, bottom: 12, left: 8, right: 8 })
    .backgroundColor($r('app.color.pc_bg'))
    .borderRadius(12)
    // F52 (R48-A37 A2): 管理员长按/右键 → 静音/取消静音管理菜单 (canManage 门控
    // 在 builder 内, 菜单项按参与者 canBeMutedForAllUsers/canBeUnmutedForAllUsers
    // 显隐; 非管理员/本人/无权参与者 → 空 builder 不弹菜单; 双 ResponseType 可
    // 共存于同一组件, 同 SearchHistoryList.ets:78-79 范式)
    .bindContextMenu(this.participantMenu(this.p), ResponseType.LongPress)
    .bindContextMenu(this.participantMenu(this.p), ResponseType.RightClick)
  }
}

@ComponentV2
export struct GroupCallPanel {
  /** 会话 id (群组/频道; 服务消息点击来源 msg.dialogId) */
  @Param chatId: number = 0;
  /** 群组通话 id (服务消息 messageVideoChatStarted/Scheduled 携带; 0=由控制器经 chat.video_chat 解析) */
  @Param groupCallId: number = 0;
  /** 会话标题 (入口传参; 控制器 getGroupCall.title 就绪后以其为准) */
  @Param title: string = '';
  /** 频道直播 (isChannel; 标题/角标文案区分直播 vs 语音聊天) */
  @Param isLiveStream: boolean = false;
  /** 定时通话预约时间 (unix 秒; 0=非定时; 服务消息 messageVideoChatScheduled 携带) */
  @Param scheduledDate: number = 0;
  /** R15-37g: 头部入口创建模式 (无活动时组织者"开始语音聊天" → 先 createVideoChat 再 join;
   *  服务消息点击/加入场景为 false) */
  @Param startMode: boolean = false;
  /** 关闭回调 (宿主置空本面板状态) */
  @Param onClose: () => void = () => {};

  @Local phase: GroupCallPhase = GroupCallPhase.Idle;
  @Local participants: TGGcParticipant[] = [];
  /** 参与者网格 LazyForEach 数据源 (R56 P1: 行组件 @Param 刷新依赖数据源通知, 见类注释) */
  private participantDs: GroupCallParticipantDataSource = new GroupCallParticipantDataSource();
  @Local participantCount: number = 0;
  @Local myMuted: boolean = false;
  @Local isOwned: boolean = false;
  @Local errorText: string = '';
  @Local durationSec: number = 0;
  @Local liveTitle: string = '';
  @Local countdownLabel: string = '';
  /** 频道 RTMP 直播 (GroupCallInfo.isRtmpStream 同步; 直播声明文案门控, 37e) */
  @Local isRtmpStream: boolean = false;
  /** 我可管理 (GroupCallInfo.canBeManaged 同步; RTMP 推流后置说明门控, 37e) */
  @Local canManage: boolean = false;
  /** 扬声器路由态 (37h: audioRoutingManager.setCommunicationDevice 成功后镜像) */
  @Local speakerOn: boolean = false;
  /** 服务端录制进行中 (37h; 本地乐观镜像 — 按钮态即时反馈, 不依赖回灌;
   *  权威录制状态见 recordDuration/isVideoRecorded, R42-A1) */
  @Local recording: boolean = false;
  /** 服务端录制已进行秒数 (GroupCallInfo.recordDuration 同步, R42-A1; >0=录制中,
   *  仅视频聊天支持 — GroupCallLiveView 录制状态条「音频/视频录制中 mm:ss」门控) */
  @Local recordDuration: number = 0;
  /** 录制是否含视频 (GroupCallInfo.isVideoRecorded 同步; 状态条文案「视频/音频」区分) */
  @Local isVideoRecorded: boolean = false;
  /** PTT 按住说话生效中 (长按≥PTT_HOLD_MS 临时解除静音, 松开恢复) */
  @Local pttActive: boolean = false;
  /** 我能否在通话中发消息/反应 (GroupCallInfo.canSendMessages 同步, R54 F05;
   *  updateGroupCall 回灌前 false — 反应条随回灌点亮) */
  @Local canSendMessages: boolean = false;
  /** 视频聊天载体 (GroupCallInfo.isVideoChat 同步; R55 举手按钮门控 — 语音聊天/
   *  RTMP 直播无举手语义, 见 toggleMyHandRaised 注释) */
  @Local isVideoChat: boolean = false;
  /** 我是否举手 (GroupCallInfo.isHandRaised 同步; 控制器乐观更新 + 服务端
   *  updateGroupCallParticipant 回灌 — 按钮态随回灌高亮) */
  @Local myHandRaised: boolean = false;
  /** 通话反应浮层渲染列表 (R54 F05; TGReactionBurst 动画完成经 onDone 按 id 移除) */
  @Local reactionBursts: ReactionBurstItem[] = [];
  /** 浮层实例自增序号 (ForEach 唯一键) */
  private reactionSeq: number = 0;
  /** 媒体层远端发言状态 (FIX-G3 ②: onMediaSpeakingChange 广播 → 说话者高亮圈;
   *  与 TDLib is_speaking 逐人权威叠加, 同端联调无信令回灌时兜底) */
  @Local remoteSpeaking: boolean = false;
  /** 音量滑杆展开的参与者 id (FIX-A3: 0=全部收起; 单开互斥 — 同屏只展示一个滑杆) */
  @Local volumeOpenId: number = 0;
  /** 音量滑杆拖动中的本地预览值 (0..200 UI %; 松手/点击才提交信令, 不随拖动刷服务端) */
  @Local volumePreviewPct: number = 100;
  /** 录制请求在途 (防连点重复 start/stop) */
  private recordingBusy: boolean = false;
  /** PTT 按下时间戳 (0=未按住; 区分点击 vs 长按) */
  private pttDownAt: number = 0;
  /** PTT 长按判定定时器 (静音中按下才启动) */
  private pttTimer: number = -1;
  /** PTT 按住前的静音状态 (松开恢复) */
  private pttWasMuted: boolean = false;
  /** 加入请求在途 (防双击重复 join) */
  private joining: boolean = false;
  /** 面板已销毁 (宿主遮罩可能在加入途中关闭; 完成后不再 setState/toast) */
  private destroyed: boolean = false;
  /** 结束态自动收起定时器 */
  private autoCloseTimer: number = -1;
  /** 定时倒计时 tick (1s; 预约场景刷新 countdownLabel) */
  private countdownTick: number = -1;
  private listener: GroupCallListener = {
    onStateChange: (info: GroupCallInfo): void => {
      this.applyInfo(info);
    },
    // 37b 契约: onParticipantsChange 无参回调 (参与者表在控制器内), 列表经 getParticipants 拉取
    onParticipantsChange: (): void => {
      if (!this.destroyed) {
        this.participants = GroupCallController.getInstance().getParticipants();
        // R56 P1: 整表替换 → 数据源通知 → 网格行刷新
        this.participantDs.setItems(this.participants);
      }
    },
    // FIX-G3 ②: 媒体层远端发言状态 (onRemoteAudioLevel 聚合电平 → 控制器阈值判定 →
    // 本回调) → 说话者高亮圈; 未接线时媒体层不轮询 (Session 惰性注册), 不触发
    onMediaSpeakingChange: (speaking: boolean): void => {
      if (!this.destroyed) {
        this.remoteSpeaking = speaking;
        // R56 P1: 行组件说话高亮读 @Param remoteSpeaking — LazyForEach 不响应父级
        // @Local 直改, 经数据源通知重跑 itemGenerator 刷新
        this.participantDs.reload();
      }
    },
  };

  /** 控制器信息 → 本地 State (参与者计数/静音/组织者/倒计时/错误/录制/结束自动收起) */
  private applyInfo(info: GroupCallInfo): void {
    if (this.destroyed) return;
    this.phase = info.phase;
    this.participantCount = info.participantCount;
    this.myMuted = info.isMuted;
    this.isOwned = info.isOwned;
    this.errorText = info.errorText;
    this.durationSec = info.durationSec;
    // R42-A1: 服务端录制回灌 (R41-A12 控制器 recordDuration 递增 + updateGroupCall 权威,
    // isVideoRecorded 同源) → 直播状态条「音频/视频录制中 mm:ss」生效
    this.recordDuration = info.recordDuration;
    this.isVideoRecorded = info.isVideoRecorded;
    this.isRtmpStream = info.isRtmpStream;
    this.canManage = info.canBeManaged;
    this.canSendMessages = info.canSendMessages;
    this.isVideoChat = info.isVideoChat;
    this.myHandRaised = info.isHandRaised;
    if (info.title.length > 0) {
      this.liveTitle = info.title;
    }
    // 定时通话: 未开始阶段显示倒计时 (37f; 控制器定时字段)
    if (info.scheduledStartDate > 0 && info.phase !== GroupCallPhase.Joined) {
      this.updateCountdown(info.scheduledStartDate);
    }
    // 通话已结束 (远端结束/失败) → 状态行展示后自动收起
    if (info.phase === GroupCallPhase.Ended) {
      this.scheduleAutoClose();
    }
    // R56 P1: 面板态 (canManage 等行组件 @Param 依赖项) 变化 → 数据源通知刷新网格行
    this.participantDs.reload();
  }

  /** 定时倒计时文案 (预约秒数 → "mm:ss 后开始"; 已到点 → 立即开始) */
  private updateCountdown(startDate: number): void {
    const remain: number = startDate - Math.floor(Date.now() / 1000);
    if (remain <= 0) {
      this.countdownLabel = rs('groupcall_starting', '正在开始…');
      return;
    }
    const h: number = Math.floor(remain / 3600);
    const m: number = Math.floor((remain % 3600) / 60);
    const s: number = remain % 60;
    if (h > 0) {
      this.countdownLabel = rs('groupcall_in_prefix', '还有') + ' ' + h + ' ' + rs('unit_hour', '小时') + ' ' + m + ' ' + rs('groupcall_mins_start', '分钟开始');
    } else {
      this.countdownLabel = rs('groupcall_in_prefix', '还有') + ' ' + (m < 10 ? '0' + m : String(m)) + ':' + (s < 10 ? '0' + s : String(s)) + ' ' + rs('groupcall_start', '开始');
    }
  }

  /** 定时倒计时是否已归零 (面板入参/控制器快照同源, 与 startCountdownTick 回退逻辑一致) */
  private countdownExpired(): boolean {
    const info = GroupCallController.getInstance().getInfo();
    const startDate: number = info.scheduledStartDate > 0 ? info.scheduledStartDate : this.scheduledDate;
    return startDate > 0 && startDate <= Math.floor(Date.now() / 1000);
  }

  /**
   * 定时倒计时归零后的加入/立即开始: 组织者 startScheduledVideoChat (立即开始),
   * 其余 joinVideoChat — PC calls_group_call.cpp 同语义 (控制器不自动转 Joined,
   * 由用户显式触发)。加入目标优先控制器当前通话 id, 服务消息场景 (控制器未跟踪,
   * groupCallId=0) 用面板入参 groupCallId。失败 toast 与 aboutToAppear 加入链同款。
   */
  private startAfterCountdown(): void {
    const ctl = GroupCallController.getInstance();
    this.joining = true;
    if (this.isOwned && ctl.getInfo().phase === GroupCallPhase.Scheduled) {
      ctl.startScheduled().then((ok: boolean): void => {
        this.joining = false;
        if (!ok && !this.destroyed) {
          const err = ctl.getInfo().errorText;
          this.getUIContext().getPromptAction().showToast({ message: err.length > 0 ? err : rs('groupcall_start_failed', '无法发起语音聊天') });
        }
      });
      return;
    }
    const cid: number = ctl.getInfo().groupCallId > 0 ? ctl.getInfo().groupCallId : this.groupCallId;
    if (cid <= 0) {
      this.joining = false;
      if (!this.destroyed) {
        this.getUIContext().getPromptAction().showToast({ message: rs('call_join_failed', '无法加入通话') });
      }
      return;
    }
    ctl.join(this.chatId, this.title, cid)
      .then((ok: boolean): void => {
        this.joining = false;
        if (!ok && !this.destroyed) {
          const err = ctl.getInfo().errorText;
          this.getUIContext().getPromptAction().showToast({ message: err.length > 0 ? err : rs('call_join_failed', '无法加入通话') });
        }
      })
      .catch((e: Object): void => {
        this.joining = false;
        if (!this.destroyed) {
          L.warn('GroupCall: 定时结束后加入失败 %{public}s', JSON.stringify(e));
          this.getUIContext().getPromptAction().showToast({ message: rs('call_join_failed', '无法加入通话') });
        }
      });
  }

  /** 加入/立即开始入口可见性: 定时倒计时归零且未入会/未结束/未在加入中 */
  private showJoinAfterCountdown(): boolean {
    return !this.joining && this.phase !== GroupCallPhase.Joined &&
      this.phase !== GroupCallPhase.Ended && this.phase !== GroupCallPhase.Joining &&
      this.countdownExpired();
  }

  private scheduleAutoClose(): void {
    if (this.autoCloseTimer >= 0) return;
    this.autoCloseTimer = setTimeout(() => {
      this.autoCloseTimer = -1;
      this.onClose();
    }, ENDED_AUTO_CLOSE_MS) as number;
  }

  private clearAutoClose(): void {
    if (this.autoCloseTimer >= 0) {
      clearTimeout(this.autoCloseTimer);
      this.autoCloseTimer = -1;
    }
  }

  private startCountdownTick(): void {
    this.stopCountdownTick();
    this.countdownTick = setInterval(() => {
      const ctl = GroupCallController.getInstance();
      const info = ctl.getInfo();
      // 服务消息点击场景: 控制器未跟踪该定时通话 (groupCallId/scheduledStartDate 均为 0,
      // updateGroupCall 被 handleUpdateGroupCall 按非当前通话忽略) → 回退面板入参
      // scheduledDate 驱动, 否则倒计时停在首帧不刷新
      const startDate: number = info.scheduledStartDate > 0 ? info.scheduledStartDate : this.scheduledDate;
      if (startDate > 0 && info.phase !== GroupCallPhase.Joined) {
        this.updateCountdown(startDate);
      }
    }, 1000) as number;
  }

  private stopCountdownTick(): void {
    if (this.countdownTick >= 0) {
      clearInterval(this.countdownTick);
      this.countdownTick = -1;
    }
  }

  aboutToAppear(): void {
    const ctl = GroupCallController.getInstance();
    // R30-L2 接线闭环 (FIX-G2): 群通话媒体层注入点 — 面板为群通话唯一 UI 载体,
    // 挂载即注入媒体适配器 (GroupCallMedia → 37d GroupCallMediaSession 桥接);
    // getMediaSession 判空: 面板多实例/重复挂载不重复 new (媒体会话控制器单例持有,
    // 生命周期与通话同步)。webrtc 能力不支持的设备由媒体会话 start() 内部降级
    // (Failed 阶段 + 控制器错误文案), 注入本身无副作用。
    if (ctl.getMediaSession() === undefined) {
      ctl.setMediaSession(new GroupCallMediaAdapter());
    }
    // 订阅范式同 CallScreen ↔ CallController (37b 复用 CallController 事件范式)
    ctl.setListener(this.listener);
    // 控制器空闲 → 加入 (面板为入口载体; 已在通话中 → 直接同步当前状态)。
    // 定时预约 (未来 startDate 的服务消息点击): 不 join (通话未开始, joinVideoChat 必失败),
    // 仅展示倒计时 — 由 countdownTick 按 scheduledDate 驱动 (37f 定时创建面板同源展示)
    const isFutureScheduled: boolean = this.scheduledDate > Math.floor(Date.now() / 1000);
    const cur = ctl.getInfo();
    if (isFutureScheduled) {
      this.updateCountdown(this.scheduledDate);
    } else if (cur.phase === GroupCallPhase.Idle || cur.phase === GroupCallPhase.Ended) {
      this.joining = true;
      if (this.startMode) {
        // R15-37g 创建模式: 无活动通话 → 先 createVideoChat 取得新通话 id, 再 join 加入。
        // create 期间服务端回 updateGroupCall (Creating→Joined), 与下方 join 天然串行不冲突;
        // 频道入口同样创建普通视频聊天 (isRtmp=false; RTMP 推流走 37e 专用入口)
        ctl.create(this.chatId, this.title, this.title)
          .then((created: boolean): void => {
            if (!created) {
              this.joining = false;
              if (!this.destroyed) {
                const err = ctl.getInfo().errorText;
                this.getUIContext().getPromptAction().showToast({ message: err.length > 0 ? err : rs('groupcall_start_failed', '无法发起语音聊天') });
              }
              return;
            }
            ctl.join(this.chatId, this.title, ctl.getInfo().groupCallId)
              .then((ok: boolean): void => {
                this.joining = false;
                if (!ok && !this.destroyed) {
                  const err = ctl.getInfo().errorText;
                  this.getUIContext().getPromptAction().showToast({ message: err.length > 0 ? err : rs('call_join_failed', '无法加入通话') });
                }
              })
              .catch((e: Object): void => {
                this.joining = false;
                if (!this.destroyed) {
                  L.warn('GroupCall: create 后 join 失败 %{public}s', JSON.stringify(e));
                  this.getUIContext().getPromptAction().showToast({ message: rs('call_join_failed', '无法加入通话') });
                }
              });
          })
          .catch((e: Object): void => {
            this.joining = false;
            if (!this.destroyed) {
              L.warn('GroupCall: create 失败 %{public}s', JSON.stringify(e));
              this.getUIContext().getPromptAction().showToast({ message: rs('groupcall_start_failed', '无法发起语音聊天') });
            }
          });
      } else {
        // 37b 契约: join(chatId, chatName, groupCallId, inviteHash?, joinMuted?, participantId?)
        // joinMuted 默认 true (入会即静音, PC 默认行为); 定时通话由控制器 Scheduled 态倒计时承接
        ctl.join(this.chatId, this.title, this.groupCallId)
          .then((ok: boolean): void => {
            this.joining = false;
            if (!ok && !this.destroyed) {
              // 加入失败 (无活动通话/权限/占用) → toast 提示, 面板保持展示错误态
              const err = ctl.getInfo().errorText;
              this.getUIContext().getPromptAction().showToast({ message: err.length > 0 ? err : rs('call_join_failed', '无法加入通话') });
            }
          })
          .catch((e: Object): void => {
            this.joining = false;
            if (!this.destroyed) {
              L.warn('GroupCall: join 失败 %{public}s', JSON.stringify(e));
              this.getUIContext().getPromptAction().showToast({ message: rs('call_join_failed', '无法加入通话') });
            }
          });
      }
    } else {
      this.applyInfo(cur);
      this.participants = ctl.getParticipants();
      // R56 P1: aboutToAppear 先于首次 build — 数据源预填防首帧空网格 (同 ReactionPickerPanel)
      this.participantDs.setItems(this.participants);
    }
    this.startCountdownTick();
  }

  aboutToDisappear(): void {
    this.destroyed = true;
    this.clearAutoClose();
    this.stopCountdownTick();
    this.clearPttTimer();
    // 退订传监听实例 (37b 按 indexOf 对象删除, 非 LIFO — 与 CallController 同约定)
    GroupCallController.getInstance().setListener(this.listener);
  }

  /** 顶部标题: 会话标题优先, 控制器通话标题次之, 空回落占位 */
  private displayTitle(): string {
    if (this.liveTitle.length > 0) return this.liveTitle;
    if (this.title.length > 0) return this.title;
    return this.isLiveStream ? rs('groupcall_live', '直播') : rs('voice_chat_join', '语音聊天');
  }

  /** 状态行文案: 直播/语音聊天/倒计时/错误/已结束 */
  private statusLabel(): string {
    if (this.errorText.length > 0) return this.errorText;
    if (this.phase === GroupCallPhase.Ended) return rs('groupcall_ended', '通话已结束');
    if (this.phase === GroupCallPhase.Joining || this.joining) return rs('connecting', '正在连接…');
    if (this.phase === GroupCallPhase.Joined) {
      const t: string = this.fmtDuration(this.durationSec);
      if (this.isLiveStream) {
        // 录制声明文案见下方 GroupCallLiveView 直播状态条 (37e): RTMP 直播无服务端录制
        return rs('groupcall_live_badge', '🔴 直播中 ·') + ' ' + t;
      }
      return rs('groupcall_voice_badge', '语音聊天中 ·') + ' ' + t;
    }
    if (this.countdownLabel.length > 0) return this.countdownLabel;
    return rs('connecting', '正在连接…');
  }

  private fmtDuration(sec: number): string {
    const h: number = Math.floor(sec / 3600);
    const mm: number = Math.floor((sec % 3600) / 60);
    const ss: number = sec % 60;
    if (h > 0) {
      return h + ':' + (mm < 10 ? '0' + mm : String(mm)) + ':' + (ss < 10 ? '0' + ss : String(ss));
    }
    return (mm < 10 ? '0' + mm : String(mm)) + ':' + (ss < 10 ? '0' + ss : String(ss));
  }

  /** 静音切换 (控制器为唯一静音来源, 本地 State 仅渲染镜像 — 同 CallScreen.toggleMute;
   *  toggleMyMuted 乐观更新 + updateGroupCallParticipant 服务端回灌) */
  private toggleMute(): void {
    const ctl = GroupCallController.getInstance();
    this.myMuted = !ctl.getInfo().isMuted;
    ctl.toggleMyMuted(this.myMuted);
  }

  /** 静音写入 (PTT/点击共用: 乐观镜像 + 控制器发信令 — 对齐 PC 按住说话语义) */
  private setMuteLocal(muted: boolean): void {
    this.myMuted = muted;
    GroupCallController.getInstance().toggleMyMuted(muted);
  }

  /**
   * 举手/放下切换 (37b 契约: 控制器 toggleMyHandRaised → toggleGroupCallParticipantIsHandRaised
   * 信令, 仅视频聊天; 控制器乐观更新 info.isHandRaised 后 emit 同步 → applyInfo
   * 刷新按钮态, 服务端 updateGroupCallParticipant 回灌为权威 — 无需本地镜像)
   */
  private toggleHandRaised(): void {
    GroupCallController.getInstance().toggleMyHandRaised();
  }

  // ==================== PTT 按住说话 (37h) ====================

  /**
   * PTT 按下 (TouchType.Down): 静音中 → 启动长按判定定时器, 到时 (仍按住)
   * 临时解除静音 toggleMyMuted(false); 非静音 → 仅记录时间戳, 不动作。
   * 实现选择: onTouch 而非 LongPressGesture — 手势与 onClick 存在识别竞争,
   * onTouch 全权处理 Down/Up/Cancel, 点击/长按语义自判, 无冲突。
   */
  private pttTouchDown(): void {
    this.pttDownAt = Date.now();
    this.pttWasMuted = GroupCallController.getInstance().getInfo().isMuted;
    this.pttActive = false;
    this.clearPttTimer();
    if (this.pttWasMuted) {
      this.pttTimer = setTimeout(() => {
        this.pttTimer = -1;
        // 定时器到期仍按住 (pttDownAt>0) → 进入按住说话
        if (this.pttDownAt > 0) {
          this.pttActive = true;
          this.setMuteLocal(false);
        }
      }, PTT_HOLD_MS) as number;
    }
  }

  /**
   * PTT 松开/取消 (TouchType.Up/Cancel):
   *   - 按住说话生效中 → 恢复按住前静音状态 (toggleMyMuted(true))
   *   - 长按 (≥PTT_HOLD_MS) 但原本未静音 → 保持现状 (按住不改变状态, 松开不静音)
   *   - 快速点击 (<PTT_HOLD_MS) → 常规静音切换 toggleMute()
   */
  private pttTouchUp(): void {
    const heldMs: number = Date.now() - this.pttDownAt;
    this.clearPttTimer();
    this.pttDownAt = 0;
    if (this.pttActive) {
      this.pttActive = false;
      if (this.pttWasMuted) {
        this.setMuteLocal(true);
      }
    } else if (heldMs < PTT_HOLD_MS) {
      this.toggleMute();
    }
  }

  private clearPttTimer(): void {
    if (this.pttTimer >= 0) {
      clearTimeout(this.pttTimer);
      this.pttTimer = -1;
    }
  }

  // ==================== 扬声器路由 (37h) ====================

  /**
   * 扬声器切换: @kit.AudioKit audio.getAudioManager().getRoutingManager() 的
   * setCommunicationDevice(SPEAKER, active) — 激活/取消通信设备, 通话音频
   * (37d ADM 渲染流 STREAM_USAGE_VOICE_COMMUNICATION, rendererUsage=6) 随系统
   * 路由到扬声器/交还默认 (无外设时默认听筒, 官方 audio-output-device-switcher.md)。
   * 核对结论: 接口存在可用 (API 9+, 跨平台 12+, 本 SDK compatibleSdkVersion=22);
   * ⚠️ 官方标注"因功能设计变化, 后续版本废弃, 不建议使用" — 迁移路径:
   * AudioSessionManager.setDefaultOutputDevice(DeviceType.SPEAKER, API 20+,
   * 应用级内置设备切换) / AVCastPicker (通话外设切换组件), 版本升级时评估切换。
   * 迁移前置 (官方 arkts-apis-audio-AudioSessionManager.md): setDefaultOutputDevice
   * 仅在激活 AudioSession 且 AudioSessionScene=VoIP 后生效, 且语义为"静态默认发声
   * 设备" — 外接设备 (蓝牙/有线) 接入时系统优先外接, 与本接口"会话内即时激活/取消
   * 路由"不同; 37d GroupCallMediaSession 未激活 AudioSession (媒体层协同为跨文件
   * 改动), 迁移需真机验证路由行为 — 维持现状, 迁移为排期项 (R53 任务 022 降级)。
   */
  private async toggleSpeaker(): Promise<void> {
    const target: boolean = !this.speakerOn;
    try {
      const mgr = audio.getAudioManager().getRoutingManager();
      await mgr.setCommunicationDevice(audio.CommunicationDeviceType.SPEAKER, target);
      this.speakerOn = target;
    } catch (e) {
      L.warn('GroupCall: 扬声器路由失败 %{public}s', JSON.stringify(e));
      this.getUIContext().getPromptAction().showToast({ message: rs('groupcall_speaker_failed', '扬声器切换失败') });
    }
  }

  // ==================== 服务端录制 (37h) ====================

  /**
   * 录制切换 (F51 可管理门控: 按钮仅 canManage/can_be_managed 且非 RTMP 直播时可见 —
   * 服务端录制仅视频聊天可用, 纯 RTMP 直播无录制, survey §4.4 R5; R48-A37 A1:
   * 权限是 can_be_managed 而非 is_owned, 管理员亦显示录制按钮)。
   * R53 任务卡 022 (status-022-F022) 落地: 信令收敛至控制器 startRecording/
   * endRecording (内部封装 startGroupCallRecording td_api.h:62124 /
   * endGroupCallRecording td_api.h:46738, GroupCallController.ets:1380/1396) —
   * 本文件不再直连 TDLibService (原唯一 TDLib 直连点已清零); 失败返回 false 且
   * 控制器已置 errorText, 面板 toast 范式同 join 失败。
   * 录制状态服务端经 updateGroupCall (record_duration/is_video_recorded,
   * td_api.h:11415) 推送 — R41-A12 后 GroupCallInfo 已暴露 (applyInfo 同步
   * recordDuration/isVideoRecorded, 直播状态条以回灌为权威, R42-A1); recording
   * 仍为本地乐观镜像 (按钮态即时反馈, 不等服务端回灌)。
   */
  private async toggleRecording(): Promise<void> {
    const ctl = GroupCallController.getInstance();
    if (ctl.getInfo().groupCallId <= 0 || this.recordingBusy) return;
    this.recordingBusy = true;
    const fail = (): void => {
      if (this.destroyed) return;
      const err = ctl.getInfo().errorText;
      this.getUIContext().getPromptAction().showToast({ message: err.length > 0 ? err : rs('groupcall_record_failed', '录制操作失败') });
    };
    try {
      let ok: boolean;
      if (!this.recording) {
        // title 空=默认标题; recordVideo=false=纯音频录制 (语音聊天场景)
        ok = await ctl.startRecording('', false, false);
      } else {
        ok = await ctl.endRecording();
      }
      if (ok) {
        this.recording = !this.recording;
      } else {
        fail();
      }
    } catch (e) {
      L.warn('GroupCall: 录制切换失败 %{public}s', JSON.stringify(e));
      fail();
    }
    this.recordingBusy = false;
  }

  /** 离开通话 (不结束, 组织者离开通话继续; 面板关闭) */
  private hangUp(): void {
    this.clearAutoClose();
    GroupCallController.getInstance().leave().catch((e: Object) => {
      L.warn('GroupCall: leave 失败 %{public}s', JSON.stringify(e));
    });
    this.onClose();
  }

  /** 结束通话 (仅组织者 isOwned; endGroupCall 全端结束) */
  private endCall(): void {
    this.clearAutoClose();
    GroupCallController.getInstance().end().catch((e: Object) => {
      L.warn('GroupCall: end 失败 %{public}s', JSON.stringify(e));
    });
    this.onClose();
  }

  /** 邀请: 复制邀请链接 (getVideoChatInviteLink 经控制器封装; 剪贴板范式同
   *  UserProfilePanel.ets:90 pasteboard setData) */
  private async copyInvite(): Promise<void> {
    try {
      const link: string = await GroupCallController.getInstance().getInviteLink();
      if (link.length === 0) {
        this.getUIContext().getPromptAction().showToast({ message: rs('no_invite_link', '暂无邀请链接') });
        return;
      }
      const data = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, link);
      // 官方语义: createData + setData 异步写系统剪贴板 (写免权限, 失败 reject → catch 提示;
      // 读剪贴板才需受限权限/PasteButton — 本处仅写, UserProfilePanel.ets:90 同款范式)
      await pasteboard.getSystemPasteboard().setData(data);
      this.getUIContext().getPromptAction().showToast({ message: rs('groupcall_invite_copied', '邀请链接已复制') });
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: rs('groupcall_invite_failed', '获取邀请链接失败') });
    }
  }

  /** 复制 RTMP 推流地址 (Y06: getVideoChatRtmpUrl 经 GroupCallController.getRtmpUrl
   *  收敛, 面板不直连服务层; 需 canManage 门控 — 见底部按钮)。OBS 等外部工具推流时
   *  「服务器/串流密钥」两栏分别填入 url 与 streamKey, 一并复制 (换行分隔) 供粘贴;
   *  剪贴板/失败 toast 范式同 copyInvite。 */
  private async copyRtmpUrl(): Promise<void> {
    try {
      const info = await GroupCallController.getInstance().getRtmpUrl();
      if (info === null || info.url.length === 0) {
        this.getUIContext().getPromptAction().showToast({ message: rs('groupcall_rtmp_failed', '获取推流地址失败') });
        return;
      }
      const text: string = info.streamKey.length > 0 ? info.url + '\n' + info.streamKey : info.url;
      const data = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, text);
      // 官方语义: createData + setData 异步写系统剪贴板 (写免权限; 读才需受限权限/
      // PasteButton — 本处仅写, 与 copyInvite 同款范式, 见其 :591 注释)
      await pasteboard.getSystemPasteboard().setData(data);
      this.getUIContext().getPromptAction().showToast({ message: rs('groupcall_rtmp_copied', '推流地址已复制') });
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: rs('groupcall_rtmp_failed', '获取推流地址失败') });
    }
  }

  // ==================== 通话反应 (R54 F05) ====================

  /**
   * 反应条点击 → 控制器 sendReaction (载荷核对与机制见 GroupCallController.sendReaction
   * 注释: TDLib 无群通话反应请求类, 官方机制=单 emoji 消息, 走 L3 sendMessage)。
   * 成功 → 本地乐观浮层 (反应消息由会话域 updateNewMessage 落会话, 面板浮层即时反馈);
   * 失败/无权限 → toast (errorText 已由控制器置位)。
   */
  private sendReaction(emoji: string): void {
    GroupCallController.getInstance().sendReaction(emoji).then((ok: boolean): void => {
      if (this.destroyed) return;
      if (ok) {
        this.pushReaction(emoji);
      } else {
        const err = GroupCallController.getInstance().getInfo().errorText;
        this.getUIContext().getPromptAction().showToast({
          message: err.length > 0 ? err : rs('groupcall_reaction_failed', '反应发送失败'),
        });
      }
    });
  }

  /** 反应浮层入列 (动画完成经 onDone 按 id 移除, 防无限堆积) */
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

  /** 直播状态条数据 (37e 直播部分): 从面板 State 构造 — R42-A1 后
   *  recordDuration/isVideoRecorded 经 applyInfo 同步控制器回灌 (R41-A12:
   *  updateGroupCall 权威 + Joined 定时器逐秒递增), 状态条 mm:ss 持续走动 */
  private buildLiveInfo(): GroupCallLiveInfo {
    return {
      title: this.liveTitle,
      chatName: this.title,
      isRtmp: this.isRtmpStream,
      isVideoChat: true,
      isActive: this.phase === GroupCallPhase.Joined,
      canManage: this.canManage,
      participantCount: this.participantCount,
      recordDuration: this.recordDuration,
      isVideoRecorded: this.isVideoRecorded,
      durationSec: this.durationSec
    };
  }

  /** 音量滑杆展开/收起 (单开互斥; 展开时预览值复位为当前权威音量; 面板 @Local 变化
   *  经数据源通知下发行组件 @Param — LazyForEach 不响应父级 @Local 直改) */
  private toggleVolume(p: TGGcParticipant): void {
    this.volumeOpenId = this.volumeOpenId === p.participantId ? 0 : p.participantId;
    this.volumePreviewPct = p.volumeLevel > 0 ? p.volumeLevel / 100 : 100;
    this.participantDs.reload();
  }

  /**
   * 音量滑杆交互 (行组件 @Event → 面板): Moving 仅更新本地预览值 (数据源单行通知,
   * 只刷新被拖动磁贴, 免整网格重建), 松手(End)/点击(Click)才提交信令 commitVolume
   */
  private onVolumeChange(p: TGGcParticipant, pct: number, mode: SliderChangeMode): void {
    this.volumePreviewPct = Math.round(pct);
    this.participantDs.refreshItem(p.participantId);
    if (mode !== SliderChangeMode.Moving) {
      this.commitVolume(p, Math.round(pct));
    }
  }

  /**
   * 音量提交 (UI 0..200% → TDLib units 1..20000, ×100; 0% 收敛为 1 unit 保持量程合法,
   * 200%=20000 上限)。经控制器 setParticipantVolumeLevel: TDLib 信令
   * setGroupCallParticipantVolumeLevel + 媒体层本地播放增益 media.setVolume
   * (units/10000, R34 O4 修正换算 — 10000=100% 默认)。
   */
  private commitVolume(p: TGGcParticipant, pct: number): void {
    const c: number = Math.max(0, Math.min(200, Math.round(pct)));
    this.volumePreviewPct = c;
    const units: number = c === 0 ? 1 : c * 100;
    GroupCallController.getInstance().setParticipantVolumeLevel(p.participantId, units);
  }

  /** 管理员静音/解除静音参与者 (F52: 面板 → 控制器 toggleParticipantMuted →
   *  TDLib toggleGroupCallParticipantIsMuted, td_api.tl:14106; 失败由控制器
   *  记日志, 服务端回灌刷新磁贴状态) */
  private setParticipantMuted(p: TGGcParticipant, muted: boolean): void {
    GroupCallController.getInstance().toggleParticipantMuted(p.participantId, muted);
  }

  build() {
    // 居中卡片 (bindSheet 内容: 平板/2in1 CENTER 居中展示, 手机 LARGE;
    // 尺寸/圆角对齐 ForwardPanel 卡片范式);
    // R54 F05: 根部改为 Stack — 叠加通话反应浮层 (全卡片居中, 上浮淡出)
    Stack() {
      Column() {
      // ===== 头部: 关闭 + 标题 + 状态 =====
      Row() {
        Text(this.isLiveStream ? rs('groupcall_live_short', '🔴 直播') : rs('groupcall_voice_short', '🎙️ 语音聊天'))
          .fontSize(14)
          .fontWeight(FontWeight.Medium)
          .fontColor(this.isLiveStream ? $r('app.color.pc_red') : $r('app.color.pc_accent'))
        Text(this.displayTitle())
          .fontSize(16)
          .fontWeight(FontWeight.Bold)
          .fontColor(ThemeManager.instance.colors.textPrimary)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .layoutWeight(1)
          .margin({ left: 10 })
        // 参与者计数
        Text(String(this.participantCount) + ' ' + rs('unit_people', '人'))
          .fontSize(12)
          .fontColor($r('app.color.pc_text_hint'))
          .margin({ right: 8 })
        // 通话内消息入口 (37h): 收起面板回会话 — 会话在面板遮罩下层, onClose 即返回
        Row() {
          SymbolGlyph(SYM_MESSAGE)
            .fontSize(14)
            .fontColor([$r('app.color.pc_accent')])
          Text(rs('send_message', '发消息'))
            .fontSize(12)
            .fontColor($r('app.color.pc_accent'))
            .margin({ left: 4 })
        }
        .padding({ left: 10, right: 10, top: 5, bottom: 5 })
        .backgroundColor($r('app.color.pc_bg'))
        .borderRadius(12)
        .onClick(() => { this.onClose(); })
        .accessibilityText(rs('send_message', '发消息'))
        .margin({ right: 8 })
        // 关闭 (✕)
        SymbolGlyph(SYM_XMARK)
          .fontSize(16)
          .fontColor([ThemeManager.instance.colors.textPrimary])
          .width(28)
          .height(28)
          .backgroundColor($r('app.color.pc_bg'))
          .borderRadius(14)
          .onClick(() => { this.onClose(); })
          .accessibilityText(rs('close', '关闭'))
      }
      .width('100%')
      .padding({ left: 16, right: 12, top: 12 })

      // 状态行 (直播中/语音聊天中/倒计时/错误)
      Text(this.statusLabel())
        .fontSize(12)
        .fontColor(this.errorText.length > 0 ? $r('app.color.pc_red') : $r('app.color.pc_text_hint'))
        .width('100%')
        .textAlign(TextAlign.Center)
        .margin({ top: 4, bottom: 10 })

      // ===== 直播专项状态条 (37e 直播部分): 服务端录制声明 / RTMP 推流后置说明 / 录制状态 =====
      // 嵌入时机: 仅频道直播 (isLiveStream) 且已加入; 文案按 groupCall 字段门控
      // (TDLib 服务端录制仅视频聊天可用, 纯 RTMP 直播不提供录制 — survey §4.4 R5)
      if (this.isLiveStream && this.phase === GroupCallPhase.Joined) {
        GroupCallLiveView({ live: this.buildLiveInfo() })
      }

      // ===== 参与者网格 (R56 P1: LazyForEach 虚拟化 — 参与者可>50, Grid 只渲染可视区;
      //  原 Scroll 包 Flex 全量构建, 虚拟化失效 (同 ReactionPickerPanel R38 FIX-08:
      //  外层 Scroll 不裁剪子高 → 去外层 Scroll, Grid 自身滚动); 空态分支各自
      //  layoutWeight(1) 撑满滚动区; key=participantId 稳定键 (禁 index) =====
      if (this.participants.length === 0) {
        // 未加入前无参与者 → 空态提示
        Column() {
          SymbolGlyph(this.isLiveStream ? SYM_VIDEO : SYM_HOURGLASS)
            .fontSize(32)
            .fontColor([$r('app.color.pc_text_hint')])
          Text(this.countdownLabel.length > 0 ? this.countdownLabel : rs('groupcall_joining', '正在加入通话…'))
            .fontSize(12)
            .fontColor($r('app.color.pc_text_hint'))
            .margin({ top: 8 })
        }
        .width('100%')
        .layoutWeight(1)
        .justifyContent(FlexAlign.Center)
      } else {
        Grid() {
          LazyForEach(this.participantDs, (p: TGGcParticipant) => {
            GridItem() {
              GroupCallParticipantTile({
                p: p,
                canManage: this.canManage,
                remoteSpeaking: this.remoteSpeaking,
                volumeOpenId: this.volumeOpenId,
                volumePreviewPct: this.volumePreviewPct,
                onToggleVolume: (pp: TGGcParticipant): void => { this.toggleVolume(pp); },
                onVolumeChange: (pp: TGGcParticipant, pct: number, mode: SliderChangeMode): void => {
                  this.onVolumeChange(pp, pct, mode);
                },
                onSetMuted: (pp: TGGcParticipant, muted: boolean): void => { this.setParticipantMuted(pp, muted); },
              })
            }
          }, (p: TGGcParticipant) => String(p.participantId))
        }
        .columnsTemplate('repeat(auto-fill, 150)')
        .width('100%')
        .layoutWeight(1)
        .scrollBar(BarState.Off)
        // 预渲染 ~3 行, 滑动不白块 (同 ReactionPickerPanel)
        .cachedCount(8)
      }

      // ===== 通话反应条 (R54 F05) =====
      // 官方客户端同机制: 反应 = 单 emoji 消息 (载荷核对见 GroupCallController.sendReaction
      // 注释); 门控: 已入会 + 非 RTMP 直播 + can_send_messages 回灌 (未回灌前不显示,
      // 不猜测权限); 点击 → 控制器发信令 + 本地乐观浮层
      if (this.phase === GroupCallPhase.Joined && !this.isRtmpStream && this.canSendMessages) {
        Row({ space: 14 }) {
          ForEach(GROUP_CALL_REACTIONS, (emoji: string) => {
            Text(emoji)
              .fontSize(22)
              .width(40)
              .height(40)
              .textAlign(TextAlign.Center)
              .backgroundColor($r('app.color.pc_bg'))
              .borderRadius(20)
              .onClick(() => { this.sendReaction(emoji); })
              .accessibilityText(rs('call_reaction', '反应'))
          }, (emoji: string) => emoji)
        }
        .width('100%')
        .justifyContent(FlexAlign.Center)
        .padding({ top: 10 })
      }

      // ===== 底部控制条 =====
      Row({ space: 24 }) {
        // 定时倒计时归零 → 加入/立即开始 (PC 语义: 倒计时结束后不自动入会, 显式入口;
        // 组织者 startScheduledVideoChat 立即开始, 其余 joinVideoChat 加入)
        if (this.showJoinAfterCountdown()) {
          Row() {
            Text(this.isOwned ? rs('groupcall_start_now', '立即开始') : rs('groupcall_join', '加入通话'))
              .fontSize(13)
              .fontColor(Color.White)
              .padding({ left: 16, right: 16, top: 9, bottom: 9 })
          }
          .backgroundColor($r('app.color.pc_accent'))
          .borderRadius(18)
          .onClick(() => { this.startAfterCountdown(); })
          .accessibilityText(this.isOwned ? rs('groupcall_start_now', '立即开始') : rs('groupcall_join', '加入通话'))
        }
        // 静音/按住说话 (37h: 点击=切换静音, 长按=临时解除静音 PTT; onTouch 全权处理)
        // FIX-G3 ④: RTMP 直播不显示 — 直播观看/推流均无客户端麦克风 (推流走 OBS 等
        // 外部工具), 控制器已门控不挂媒体层, 静音按钮无意义
        if (this.phase === GroupCallPhase.Joined && !this.isRtmpStream) {
          Stack() {
            SymbolGlyph(this.myMuted ? SYM_SPEAKER_SLASH : SYM_MIC)
              .fontSize(22)
              .fontColor([this.myMuted ? Color.White : ThemeManager.instance.colors.textPrimary])
            // PTT 生效中提示点 (右上角红点; 按住说话时 myMuted=false, 图标同色难辨)
            if (this.pttActive) {
              Text('●')
                .fontSize(8)
                .fontColor($r('app.color.pc_red'))
                .position({ x: 52, y: -4 })   // R6-8: 原 {right,top}=-4 非法键; 56-8+4 右上外伸 4vp
            }
          }
          .width(56)
          .height(56)
          .alignContent(Alignment.Center)
          .backgroundColor(this.myMuted ? $r('app.color.pc_accent') : $r('app.color.pc_bg'))
          .borderRadius(28)
          .onTouch((e: TouchEvent) => {
            if (e.type === TouchType.Down) {
              this.pttTouchDown();
            } else if (e.type === TouchType.Up || e.type === TouchType.Cancel) {
              this.pttTouchUp();
            }
          })
          .accessibilityText(rs('groupcall_mute_hint', '静音或按住说话'))
        }
        // 举手/放下 (37b: 控制器 toggleMyHandRaised → toggleGroupCallParticipantIsHandRaised,
        // 仅视频聊天 isVideoChat 显示 — 语音聊天/RTMP 直播无举手语义 (控制器 create
        // 时 RTMP 直播亦置 isVideoChat=true, 故叠加 !isRtmpStream 门控, 同静音按钮
        // FIX-G3 ④ 维度); 按钮态随控制器乐观更新/服务端回灌高亮, 图标同磁贴角标 ✋)
        if (this.phase === GroupCallPhase.Joined && this.isVideoChat && !this.isRtmpStream) {
          Row() {
            Text('✋')
              .fontSize(20)
              .fontColor(this.myHandRaised ? Color.White : ThemeManager.instance.colors.textPrimary)
          }
          .width(56)
          .height(56)
          .justifyContent(FlexAlign.Center)
          .backgroundColor(this.myHandRaised ? $r('app.color.pc_accent') : $r('app.color.pc_bg'))
          .borderRadius(28)
          .onClick(() => { this.toggleHandRaised(); })
          .accessibilityText(this.myHandRaised ? rs('groupcall_lower_hand', '放下') : rs('groupcall_raise_hand', '举手'))
        }
        // 扬声器路由 (37h: audioRoutingManager.setCommunicationDevice; 失败 toast 回退)
        if (this.phase === GroupCallPhase.Joined) {
          Row() {
            SymbolGlyph(SYM_SPEAKER_WAVE)
              .fontSize(22)
              .fontColor([this.speakerOn ? Color.White : ThemeManager.instance.colors.textPrimary])
          }
          .width(56)
          .height(56)
          .justifyContent(FlexAlign.Center)
          .backgroundColor(this.speakerOn ? $r('app.color.pc_accent') : $r('app.color.pc_bg'))
          .borderRadius(28)
          .onClick(() => { this.toggleSpeaker(); })
          .accessibilityText(rs('groupcall_speaker', '扬声器'))
        }
        // 录制 (37h: 可管理 can_be_managed 且非 RTMP 直播 — 服务端录制仅视频聊天可用; 乐观镜像)
        // F51: R48-A37 A1 门控 isOwned → canManage (startGroupCallRecording 权限=can_be_managed,
        // 组织者必可管理, 管理员 is_owned=false 也能录制)
        if (this.canManage && !this.isRtmpStream && this.phase === GroupCallPhase.Joined) {
          Row() {
            Text(this.recording ? '●' : '○')
              .fontSize(18)
              .fontColor(this.recording ? Color.White : $r('app.color.pc_red'))
          }
          .width(56)
          .height(56)
          .justifyContent(FlexAlign.Center)
          .backgroundColor(this.recording ? $r('app.color.pc_red') : $r('app.color.pc_bg'))
          .borderRadius(28)
          .onClick(() => { this.toggleRecording(); })
          .accessibilityText(this.recording ? rs('groupcall_stop_rec', '停止录制') : rs('groupcall_start_rec', '开始录制'))
        }
        // RTMP 推流地址 (Y06: getVideoChatRtmpUrl 经控制器收敛; 仅 RTMP 直播且可
        // 管理可见 — 主播端用 OBS 等外部工具推流, 复制「服务器地址+流密钥」供配置;
        // 观看端/无权限不显示, 与服务端录制按钮同门控维度)
        if (this.isRtmpStream && this.canManage && this.phase === GroupCallPhase.Joined) {
          Row() {
            SymbolGlyph(SYM_VIDEO)
              .fontSize(22)
              .fontColor([ThemeManager.instance.colors.textPrimary])
          }
          .width(56)
          .height(56)
          .justifyContent(FlexAlign.Center)
          .backgroundColor($r('app.color.pc_bg'))
          .borderRadius(28)
          .onClick(() => { this.copyRtmpUrl(); })
          .accessibilityText(rs('groupcall_copy_rtmp', '复制推流地址'))
        }
        // 邀请 (复制链接)
        Row() {
          SymbolGlyph(SYM_LINK)
            .fontSize(22)
            .fontColor([ThemeManager.instance.colors.textPrimary])
        }
        .width(56)
        .height(56)
        .justifyContent(FlexAlign.Center)
        .backgroundColor($r('app.color.pc_bg'))
        .borderRadius(28)
        .onClick(() => { this.copyInvite(); })
        .accessibilityText(rs('groupcall_copy_invite', '复制邀请链接'))
        // 挂断/离开
        Row() {
          SymbolGlyph(SYM_PHONE_DOWN)
            .fontSize(24)
            .fontColor([Color.White])
        }
        .width(60)
        .height(60)
        .justifyContent(FlexAlign.Center)
        .backgroundColor($r('app.color.pc_red'))
        .borderRadius(30)
        .onClick(() => { this.hangUp(); })
        .accessibilityText(rs('groupcall_leave', '离开'))
        // 结束 (仅组织者; endGroupCall 全端结束)
        if (this.isOwned && this.phase === GroupCallPhase.Joined) {
          Row() {
            SymbolGlyph(SYM_STOP)
              .fontSize(22)
              .fontColor([$r('app.color.pc_red')])
          }
          .width(56)
          .height(56)
          .justifyContent(FlexAlign.Center)
          .backgroundColor($r('app.color.pc_bg'))
          .borderRadius(28)
          .border({ width: 1, color: $r('app.color.pc_red') })
          .onClick(() => { this.endCall(); })
          .accessibilityText(rs('groupcall_end', '结束通话'))
        }
      }
      .width('100%')
      .justifyContent(FlexAlign.Center)
      .padding({ top: 14, bottom: 18 })
      }
      // 内层 Column 显式铺满卡片 (Stack 内无显式尺寸的 Column 为内容自适应 + Stack
      // 默认 Center 对齐: 参与者 Grid 的 layoutWeight 失效 (父主轴尺寸未确定) →
      // 网格不滚动、整簇内容垂直居中、底栏浮离卡片底部, 参与者多时溢出卡片;
      // 同 CallScreen 卡片范式 + HistoryPanel r51 List-in-Stack 塌陷修复同款)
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
    .width(480)
    .height(560)
    .backgroundColor($r('app.color.pc_header'))
    .borderRadius(12)
    .alignSelf(ItemAlign.Center)
  }
}

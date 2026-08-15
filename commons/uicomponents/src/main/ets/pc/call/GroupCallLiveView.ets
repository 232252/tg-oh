import { rs } from '@tgoh/core';
import { ThemeManager } from '../../ui/theme/ThemeManager';

/**
 * 群通话面板「直播部分」状态条 (FIX-37e, Phase 3 R14 域 37)
 *
 * 职责: 频道直播观看场景的直播专项状态条 — 服务端录制声明文案 + RTMP 推流后置说明
 * + 服务端录制状态 (record_duration>0 显示"录制中")。
 *
 * 定位: 纯展示层 (props 进), 由 GroupCallPanel (features/history, FIX-37c) 在
 * 直播分支 (isLiveStream && phase===Joined) 头部状态行下方嵌入; 加入/离开/静音/
 * 邀请等操作仍走面板底部控制条 (经 GroupCallController, 37b)。
 *
 * 服务端录制声明文案 (TDLib 约束, survey/feature-37 §4.4 R5):
 *   TDLib 服务端录制**仅视频聊天**可用 (is_video_chat=true 且 can_be_managed);
 *   纯 RTMP 直播 (is_rtmp_stream=true) / 新 group call (语音聊天 2.0) 无服务端录制。
 * 本组件按 groupCall 字段门控文案:
 *   - isRtmp=true (频道 RTMP 直播) → 声明「服务端录制仅限视频聊天, 本直播不提供录制」
 *   - isRtmp=false 的视频聊天直播 → 「内容可被录制」 (视频聊天服务端录制可用)
 *   - canManage && isRtmp → 追加「主播端推流后置」说明 (客户端不实现推流器, 与官方
 *     一致 — OBS 等外部工具推流到 TDLib 的 getVideoChatRtmpUrl 地址; R53 Y06 已补
 *     封装: TDLibService.getVideoChatRtmpUrl → GroupCallController.getRtmpUrl,
 *     面板底部「复制推流地址」入口 (isRtmpStream && canManage && Joined) 已接线)
 *
 * 主题: 与 CallScreen 同款 — build 直读 ThemeManager.instance.colors (@ObservedV2 属性,
 * 主题变更即触发重渲染)。R52 已移除 CallScreen 的 @State themeTag + 1s 轮询兜底
 * (themeTag 死状态, build 未引用), 本组件同步移除 (R53)。
 */

/** 直播状态快照 (由 GroupCallPanel 从 GroupCallInfo + groupCall 对象 (td_api.h:11380) 字段构造) */
export interface GroupCallLiveInfo {
  /** 通话/直播标题 (groupCall.title, 可空) */
  title: string;
  /** 所属频道/群组名 (UI 展示) */
  chatName: string;
  /** 纯 RTMP 直播 (groupCall.is_rtmp_stream) — 仅频道直播场景 */
  isRtmp: boolean;
  /** 视频聊天载体 (groupCall.is_video_chat; 频道直播/群组语音聊天均在此协议内) */
  isVideoChat: boolean;
  /** 通话是否活跃 (groupCall.is_active; false=已结束) */
  isActive: boolean;
  /** 我可管理 (groupCall.can_be_managed; 组织者/管理员 → 推流说明展示) */
  canManage: boolean;
  /** 参会人数 (groupCall.participant_count) */
  participantCount: number;
  /** 服务端录制已进行秒数 (groupCall.record_duration; >0 录制中; R42-A1 起已由
   *  GroupCallPanel.buildLiveInfo 从 GroupCallInfo.recordDuration 回灌填充) */
  recordDuration: number;
  /** 录制是否含视频 (groupCall.is_video_recorded) */
  isVideoRecorded: boolean;
  /** 通话已进行秒数 (groupCall.duration) */
  durationSec: number;
}

@ComponentV2
export struct GroupCallLiveView {

  /** 直播状态快照 (面板在每次 onStateChange 后重建传入) */
  @Param live: GroupCallLiveInfo = {
    title: '', chatName: '', isRtmp: false, isVideoChat: true, isActive: true,
    canManage: false, participantCount: 0, recordDuration: 0, isVideoRecorded: false, durationSec: 0
  };

  /** 录制时长 mm:ss 格式化 (recordDuration 秒) */
  private formatDuration(sec: number): string {
    const s: number = Math.max(0, Math.floor(sec));
    const m: number = Math.floor(s / 60);
    const r: number = s % 60;
    return `${m < 10 ? '0' + m : m}:${r < 10 ? '0' + r : r}`;
  }

  build() {
    Column() {
      // ---- 服务端录制状态 (record_duration>0 录制中; 仅活跃期展示) ----
      if (this.live.isActive && this.live.recordDuration > 0) {
        Row() {
          // R33-W3: Circle().fill 标注 @since 26 (compatible 22 真机不渲染) → 等轴 Ellipse 兼容 (fill/stroke since 7, 渲染等价)
          Ellipse({ width: 8, height: 8 })
            .fill('#E53935')
            .margin({ right: 6 })
          Text(rs('groupcall_recording', '%1$s录制中', this.live.isVideoRecorded ? rs('video', '视频') : rs('audio', '音频')) + ' ' + this.formatDuration(this.live.recordDuration))
            .fontSize(12)
            .fontColor('#E53935')
        }
        .width('100%')
        .padding({ left: 16, right: 16, top: 4 })
      }

      // ---- 服务端录制声明文案 (TDLib 服务端录制仅视频聊天; RTMP 直播不提供) ----
      if (this.live.isRtmp) {
        Row() {
          // R33-W3: Circle().fill 标注 @since 26 (compatible 22 真机不渲染) → 等轴 Ellipse 兼容 (fill/stroke since 7, 渲染等价)
          Ellipse({ width: 6, height: 6 })
            .fill(ThemeManager.instance.colors.textTertiary)
            .margin({ right: 6 })
          Text(rs('groupcall_rec_rtmp_unavail', '服务端录制仅限视频聊天，RTMP 直播不提供录制'))
            .fontSize(12)
            .fontColor(ThemeManager.instance.colors.textTertiary)
        }
        .width('100%')
        .padding({ left: 16, right: 16, top: 4 })
      } else if (this.live.isVideoChat && this.live.isActive) {
        Row() {
          // R33-W3: Circle().fill 标注 @since 26 (compatible 22 真机不渲染) → 等轴 Ellipse 兼容 (fill/stroke since 7, 渲染等价)
          Ellipse({ width: 6, height: 6 })
            .fill(ThemeManager.instance.colors.textTertiary)
            .margin({ right: 6 })
          Text(rs('groupcall_rec_notice', '内容可被录制'))
            .fontSize(12)
            .fontColor(ThemeManager.instance.colors.textTertiary)
        }
        .width('100%')
        .padding({ left: 16, right: 16, top: 4 })
      }

      // ---- RTMP 推流后置说明 (仅 RTMP 直播的管理员/组织者视角) ----
      if (this.live.isRtmp && this.live.canManage) {
        Row() {
          // R33-W3: Circle().fill 标注 @since 26 (compatible 22 真机不渲染) → 等轴 Ellipse 兼容 (fill/stroke since 7, 渲染等价)
          Ellipse({ width: 6, height: 6 })
            .fill(ThemeManager.instance.colors.textTertiary)
            .margin({ right: 6 })
          Text(rs('groupcall_rec_rtmp_push', '主播端推流后置：请使用 OBS 等外部工具推流（客户端不实现推流器）'))
            .fontSize(12)
            .fontColor(ThemeManager.instance.colors.textTertiary)
            .maxLines(2)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        .width('100%')
        .padding({ left: 16, right: 16, top: 4 })
      }
    }
    .width('100%')
  }
}

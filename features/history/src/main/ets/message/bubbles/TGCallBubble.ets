// R64-2a: 自 ui/panels/TGCallBubble.ets 迁入 (纯移动)
import { formatDuration } from '@tgoh/utils';
import { SYM_PHONE, SYM_PHONE_DOWN, SYM_VIDEO } from '@tgoh/uicomponents';
import { rs } from '@tgoh/core';

/**
 * 通话记录气泡 (📵/📹/📞 + 方向色 + 时长)。
 * 从 MediaBubble 通话记录分支抽出, 纯展示。
 * 未接来电/拒接/视频通话判定留在 MediaBubble (isMissedCallMsg/isDeclinedCallMsg/isVideoCallMsg) 经 props 传入。
 * props: isMissed (未接来电, 红色 📵, 优先级最高) / isDeclined (已拒接, 蓝色 📵, 默认 false 兼容旧调用方)
 *        / isVideo (视频通话, 📹) / duration (时长秒, >0 显示)。
 */
@ComponentV2
export struct TGCallBubble {

  @Param isMissed: boolean = false;
  @Param isDeclined: boolean = false;
  @Param isVideo: boolean = false;
  @Param duration: number = 0;
  /** 自定义状态文案 (M22: 出站已取消通话='已取消'; 非空时优先显示, 兜底 isMissed/isDeclined 派生文案) */
  @Param statusText: string = '';
  /** 点击气泡回调 (MediaBubble 透传: 回拨号码/打开通话记录; 默认空实现兼容未传调用方) */
  @Param onCallClick: () => void = () => {};
  /** 右键菜单「视频通话」回调 (R28 FIX-J3: 视频回拨入口, 对齐 R27-L11d TGChatHeader.CallMenu;
   *  经父级链透传到 HistoryPanel → startCall(peerId, title, true); 默认空实现兼容未传调用方) */
  @Param onCallVideo: () => void = () => {};

  /** 通话气泡右键菜单 (R28 FIX-J3, 对齐 R27-L11d showCallMenu 语义 — 左键点击直呼语音,
   *  右键菜单「语音通话」「视频通话」两项; 文案复用既有 voice_call/video_call 资源) */
  @Builder
  CallMenu() {
    Menu() {
      MenuItem({ content: '📞 ' + rs('voice_call', '语音通话') })
        .onClick(() => { this.onCallClick(); })
      MenuItem({ content: '📹 ' + rs('video_call', '视频通话') })
        .onClick(() => { this.onCallVideo(); })
    }
  }

  /** 状态文案: 显式 statusText 优先 (出站取消等 mapper 派生文案), 否则按 isMissed/isDeclined 派生 */
  private statusLabel(): string {
    if (this.statusText.length > 0) return this.statusText;
    if (this.isMissed) return rs('call_missed', '未接来电');
    if (this.isDeclined) return rs('call_declined', '已拒接');
    if (this.isVideo) return rs('video_call', '视频通话');
    return rs('call_voice', '语音通话');
  }

  build() {
    Row() {
      SymbolGlyph(this.isMissed || this.isDeclined ? SYM_PHONE_DOWN : (this.isVideo ? SYM_VIDEO : SYM_PHONE))
        .fontSize(18)
        .fontColor([this.isMissed ? $r('app.color.pc_red') : $r('app.color.pc_accent')])
      Column() {
        Text(this.statusLabel())
          .fontSize(13)
          .fontColor(this.isMissed ? $r('app.color.pc_red') : (this.isDeclined ? $r('app.color.pc_accent') : $r('app.color.pc_text')))
          .maxLines(1)
          // 超长状态文案 (自定义 callStatusText 兜底) 省略号截断, 防无提示硬裁
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        if (this.duration > 0) {
          Text(rs('call_duration', '时长 ') + formatDuration(this.duration))
            .fontSize(11)
            .fontColor($r('app.color.pc_text_hint'))
            .margin({ top: 2 })
        }
      }
      .layoutWeight(1)
      .margin({ left: 10 })
      .alignItems(HorizontalAlign.Start)
    }
    .width('100%')
    .padding({ top: 6, bottom: 6 })
    .onClick(() => { this.onCallClick(); })
    // R28 FIX-J3: 通话气泡右键菜单 (视频回拨入口; 气泡级绑定优先于消息行级右键菜单 —
    // 与 TGChatHeader 通话按钮 bindContextMenu 同模式, 行内其余区域右键仍走消息菜单)。
    // 链式双绑 (R6-09 位或不可用, 先例 SharedMediaGrid:146-149): 触屏长按通话气泡亦出本菜单,
    // 子级系统手势优先于行级 LongPressGesture, 不弹行级菜单
    .bindContextMenu(this.CallMenu, ResponseType.RightClick)
    .bindContextMenu(this.CallMenu, ResponseType.LongPress)
  }
}

// R65-G4: 自 HistoryPanel.ets 拆出 (纯移动; 原注释随迁)
// 职责: 跳转日期浮层 (MediaJumpCalendar 挂载; 点击日期吸顶胶囊打开)。
import { MediaJumpCalendar } from '../media/MediaJumpCalendar';

/**
 * 跳转到日期浮层 (R65-G4: 自 HistoryPanel.renderMessageStack 拆出, 行为零变化)
 *
 * props: initialTs 为初始预选日期 (宿主 floatingDateTs); onJump 上抛宿主
 * (关浮层 + pushReplyReturnAnchor + jumpToDay)。挂载条件 (宿主 showDateJump) 由宿主守卫。
 */
@ComponentV2
export struct DateJumpCalendar {
  /** 初始预选日期 (unix 秒; 宿主 floatingDateTs, 日期胶囊点击时更新) */
  @Param initialTs: number = 0;
  /** 关闭 (宿主 showDateJump=false + syncFloaterFlag) */
  @Param onClose: () => void = () => {};
  /** 跳转选定日期 (宿主 jumpToDay; ts=unix 秒) */
  @Param onJump: (ts: number) => void = () => {};

  build() {
    MediaJumpCalendar({
      initialTs: this.initialTs,
      onClose: () => {
        this.onClose();
      },
      onJump: (ts: number) => {
        this.onJump(ts);
      }
    })
  }
}

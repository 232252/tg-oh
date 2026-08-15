import { rs } from '@tgoh/core';
import { formatCount } from '@tgoh/utils';

/**
 * 回底浮条 (R64-2c: 从 HistoryPanel.ets 保守抽取, 行为零变化)
 *
 * 来源: HistoryPanel.ets 原 renderFloatBadge @Builder (行区间 4135-4203)
 *
 * 职责: 回底浮条 (compact 置于外层 Column / PC 分栏置于消息 Stack 内,
 * position 相对各自父级 82%)。三态 (优先级从高到低):
 * ① 有返回点 (hasReturn=replyReturnStack 非空) → 单胶囊「← 返回」, 点击回跳转来源
 *    (onReturn → 宿主 returnToSource, 回源弹栈后自然回落未读/滚底态);
 * ② 有未读 (pendingNew / 离开底部 / @未读) → 未读胶囊 (onJumpUnread → 宿主
 *    jumpToUnread, 无未读兜底滚底) + @ 聚合按钮 (onClearMentions → 宿主
 *    clearAllMentions 清除全部 @ 未读);
 * ③ 已到底且无未读 → 不显示浮条 (滚底语义由 ② 兜底)。
 * ArkUI 子节点 onClick 向父冒泡 → @ 按钮不嵌套在未读胶囊整行可点容器内,
 * 改 Row 并排双胶囊各自独立命中 (同原实现)。
 *
 * props: 全部宿主 @Local 快照 + @Event 动作; badgeText 由宿主 unreadBadgeText()
 * 预算 (chatUnread/pendingNew 取 max, >99 截断固定文案) — 与调用点求值时机一致。
 *
 * 命名说明: 本组件是「未读/返回胶囊」浮层, 非日期吸顶徽标; 日期吸顶条是
 * ui/panels/TGFloatDateBadge (renderMessageStack 内联使用, 未迁移)。原拆分方案
 * 文件名单词 (FloatDateBadge) 与实际职责不符, 见交付报告。
 *
 * M-01: 浮条出现动画 (透明度+位移 200ms, 对齐项目 TransitionEffect 风格), 逐字保留。
 */
@ComponentV2
export struct FloatBadge {
  /** 宿主多选态 (多选时浮条整组隐藏) */
  @Param selectMode: boolean = false;
  /** 有返回点 (宿主 replyReturnStack.length > 0) → 三态 ① */
  @Param hasReturn: boolean = false;
  /** 离开底部期间到达的新消息条数 (宿主 pendingNew) */
  @Param pendingNew: number = 0;
  /** 用户是否停留在列表底部 (false=向上翻看历史) */
  @Param nearBottom: boolean = true;
  /** 当前会话未读 @ 数 (宿主 chatMentionsUnread) */
  @Param chatMentionsUnread: number = 0;
  /** 未读胶囊文案 (宿主 unreadBadgeText 预算) */
  @Param badgeText: string = '';
  /** 三态 ①: 「← 返回」点击 → 回跳转来源 (宿主 returnToSource) */
  @Event onReturn: () => void = () => {};
  /** 三态 ②: @ 聚合按钮点击 → 清除全部 @ 未读 (宿主 clearAllMentions) */
  @Event onClearMentions: () => void = () => {};
  /** 三态 ②: 未读胶囊点击 → 跳未读定位分隔条, 无未读兜底滚底 (宿主 jumpToUnread) */
  @Event onJumpUnread: () => void = () => {};

  build() {
    if (!this.selectMode && this.hasReturn) {
      // 三态 ①: 有返回点 → 「← 返回」回跳转来源 (回源弹栈后自然回落未读/滚底态)
      Row() {
        Text(rs('history_back_arrow', '← 返回'))
          .fontSize(12)
          .fontColor(Color.White)
          .padding({ left: 14, right: 14, top: 6, bottom: 6 })
          .backgroundColor($r('app.color.pc_accent'))
          .borderRadius(14)
          .shadow({ radius: 10, color: $r('app.color.pc_shadow'), offsetY: 3 })
          .onClick(() => {
            this.onReturn();
          })
          .accessibilityText(rs('history_back_to_source', '返回跳转来源'))
      }
      .width('100%')
      .justifyContent(FlexAlign.Center)
      .position({ x: 0, y: '82%' })
      // M-01: 浮条出现动画 (透明度+位移 200ms, 对齐项目 TransitionEffect 风格)
      .transition(TransitionEffect.translate({ y: 16 }).combine(TransitionEffect.OPACITY).animation({ duration: 200, curve: Curve.EaseOut }))
    } else if (!this.selectMode && (this.pendingNew > 0 || !this.nearBottom || this.chatMentionsUnread > 0)) {
      // 三态 ②: 有未读 → 未读胶囊 (jumpToUnread: 有未读定位分隔条, 无未读兜底滚底) + @ 聚合按钮
      Row() {
        if (this.chatMentionsUnread > 0) {
          Text('@' + formatCount(this.chatMentionsUnread))
            .fontSize(12)
            .fontColor(Color.White)
            .padding({ left: 12, right: 12, top: 6, bottom: 6 })
            .backgroundColor($r('app.color.pc_accent'))
            .borderRadius(14)
            .shadow({ radius: 10, color: $r('app.color.pc_shadow'), offsetY: 3 })
            // 右侧胶囊 (未读跳转) 存在时才留间距, 单独显示时保持水平居中不偏移
            .margin({ right: (this.pendingNew > 0 || !this.nearBottom) ? 8 : 0 })
            .onClick(() => {
              this.onClearMentions();
            })
            .accessibilityText(rs('history_clear_mentions', '清除全部未读@'))
        }
        if (this.pendingNew > 0 || !this.nearBottom) {
          Text(this.badgeText)
            .fontSize(12)
            .fontColor(Color.White)
            .padding({ left: 14, right: 14, top: 6, bottom: 6 })
            .backgroundColor($r('app.color.pc_accent'))
            .borderRadius(14)
            .shadow({ radius: 10, color: $r('app.color.pc_shadow'), offsetY: 3 })
            .onClick(() => {
              this.onJumpUnread();
            })
            .accessibilityText(rs('history_jump_unread', '跳转到未读'))
        }
      }
      .width('100%')
      .justifyContent(FlexAlign.Center)
      .position({ x: 0, y: '82%' })
      // M-01: 浮条出现动画 (透明度+位移 200ms, 对齐项目 TransitionEffect 风格)
      .transition(TransitionEffect.translate({ y: 16 }).combine(TransitionEffect.OPACITY).animation({ duration: 200, curve: Curve.EaseOut }))
    }
  }
}

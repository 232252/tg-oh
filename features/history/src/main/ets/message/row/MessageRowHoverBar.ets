// R64-2a: 自 pc/history/MessageRowHoverBar.ets 迁入 (纯移动)
/**
 * MessageRow hover 快速反应条 (拆分自 pc/history/MessageRow.ets)。
 * 职责: 悬停时显示的快捷反应条 (emoji 快捷反应 + ➕完整选择器 + 回复/更多按钮),
 * 由 MessageRow 在 isHover && !selectMode 时挂载; 几何对齐 (position/translate) 与拆分前一致。
 */
import { TGMessage, createBlankMessage, rs } from '@tgoh/core';
import { QUICK_REACTIONS } from '../../pc/history/ReactionData';
import { SYM_MORE, SYM_PLUS, SYM_REPLY } from '@tgoh/uicomponents';

/** hover 快速反应条样式对象 (模块级复用, 避免每项渲染重复构造) */
const HOVER_SHADOW: ShadowOptions = { radius: 8, color: $r('app.color.pc_shadow'), offsetY: 2 };
const HOVER_BORDER: BorderOptions = { width: 1, color: $r('app.color.pc_divider') };

@ComponentV2
export struct MessageRowHoverBar {
  /** 当前消息 (onAddReaction/onOpenFullMenu 上送 id/msg 用; isOutgoing 决定条位) */
  @Param msg: TGMessage = createBlankMessage();
  /** 是否显示回复按钮 (仅群聊入站消息且会话可发送消息; 判定见 MessageRowMenus.canShowHoverReply) */
  @Param canShowReply: boolean = false;
  /** 快速添加 reaction (hover 快捷条)。参数: messageId, emoji */
  @Param onAddReaction: (messageId: number, emoji: string) => void = () => {};
  /** 打开完整菜单 (⋯/➕ 按钮 → 居中 MessageMenu) */
  @Param onOpenFullMenu: (msg: TGMessage) => void = () => {};
  /** 快捷动作 (reply/more; 与行级菜单动作同链路) */
  @Param onMenuAction: (type: string) => void = () => {};

  @Builder
  hoverBtn(icon: Resource | string, action: string) {
    Row() {
      if (typeof icon !== 'string') {
        SymbolGlyph(icon)
          .fontSize(14)
          .fontColor([$r('app.color.pc_text_secondary')])
      } else {
        Text(icon as string)
          .fontSize(14)
          .fontColor($r('app.color.pc_text_secondary'))
      }
    }
    // 与反应/➕ 按钮同尺寸同间距 (原 28x28 + left:4 与兄弟按钮 30x30 + 2/2 高差/间距不齐,
    // 同行混排视觉参差; r51 审计亦记录"28-30vp 高"异常)
    .width(30)
    .height(30)
    .justifyContent(FlexAlign.Center)
    .borderRadius(15)
    .backgroundColor($r('app.color.pc_header'))
    .shadow(HOVER_SHADOW)
    .border(HOVER_BORDER)
    .margin({ left: 2, right: 2 })
    .onClick(() => {
      if (action === 'more') {
        this.onOpenFullMenu(this.msg);
      } else {
        this.onMenuAction(action);
      }
    })
    .accessibilityText(action === 'more' ? rs('a11y_more', '更多') : rs('reply', '回复'))
  }

  build() {
    // 注: 原 position y:-34 悬在上一行上方会拦截上一行点击; 改为 y:0 行内最上层,
    // 不越出本行范围 (入站侧 x:'86%' 加 translate(-100%) 防止窄屏右侧溢出)
    // 注2: 回复/更多按钮原为同 x 区间第二条 Row (y:4), 与反应条完全叠放互相遮挡点击
    // (出站 👍/❤️、入站 😂/➕ 被按钮截获); 合并为同一行 (tdesktop hover 条布局)
    Row() {
      ForEach(QUICK_REACTIONS, (emoji: string) => {
        Text(emoji)
          .fontSize(16)
          .width(30)
          .height(30)
          .textAlign(TextAlign.Center)
          .borderRadius(15)
          .backgroundColor($r('app.color.pc_header'))
          .shadow(HOVER_SHADOW)
          .border(HOVER_BORDER)
          .margin({ left: 2, right: 2 })
          .onClick(() => {
            this.onAddReaction(this.msg.id, emoji);
          })
      }, (emoji: string) => emoji)
      Row() {
        SymbolGlyph(SYM_PLUS)
          .fontSize(12)
          .fontColor([$r('app.color.pc_text_secondary')])
      }
      .width(30)
      .height(30)
      .justifyContent(FlexAlign.Center)
      .borderRadius(15)
      .backgroundColor($r('app.color.pc_header'))
      .shadow(HOVER_SHADOW)
      .border(HOVER_BORDER)
      .margin({ left: 2, right: 2 })
      .onClick(() => {
        this.onOpenFullMenu(this.msg);
      })
      .accessibilityText(rs('a11y_more', '更多'))
      // 回复按钮仅群聊入站消息且会话可发送消息时显示 (M19, tdesktop 对照; 判定见 canShowHoverReply)
      if (this.canShowReply) {
        this.hoverBtn(SYM_REPLY, 'reply')
      }
      this.hoverBtn(SYM_MORE, 'more')
    }
    // R6-5: y 0→50% 垂直居中 — 原顶部对齐把图标行压在视频/图片气泡上缘 (用户"正上方很割裂");
    // markAnchor 自身中点贴行垂直中心, x 保持气泡右侧外缘 (入站) / 左缘 (出站)
    .position(this.msg.isOutgoing ? { x: 12, y: '50%' } : { x: '86%', y: '50%' })
    .translate(this.msg.isOutgoing ? { x: 0, y: '-50%' } : { x: '-100%', y: '-50%' })
  }
}

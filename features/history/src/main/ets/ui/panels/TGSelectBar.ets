import { rs } from '@tgoh/core';
/**
 * 多选模式底部操作栏 (从 HistoryPanel 抽出)
 *
 * 职责: 消息多选模式下的底部工具栏 (已选计数 + 全选 + 转发 + 删除 + 退出)。
 * 纯展示组件, 无业务状态 —— 计数与回调均由父级传入, 与 HistoryPanel 多选状态解耦。
 * 复位契约: 组件自身不持有任何会话/多选状态; 会话切换、取消选择等复位 (父级 exitSelectMode)
 * 由父组件触发, 本组件随父级 selectMode 卸载自动归零, 无需内部复位。
 *
 * props:
 * - count: 已选消息数
 * - allSelected: 当前消息是否已全选 (父级计算传入; true 时按钮显示「取消全选」)
 * - onSelectAll: 全选/取消全选回调
 * - onForward: 批量转发回调
 * - onDelete: 批量删除回调
 * - onMenu: 更多操作 (多选态右键菜单入口: 复制所选/清除选择等, 父级打开 MessageMenu 多选变体)
 * - onClose: 退出多选模式回调
 *
 * 缩放行为: 全宽 52vp 高, 内边距随窗口自适应; 文案右对齐 tdesktop 多选栏风格。
 * 性能: 无列表, 点击即回调; 按钮 hover 高亮 (pc_hover 圆角底, 120ms) 同 TGChatHeader,
 * 用途以 accessibilityText 标注 (无障碍朗读; 项目无浮层 tooltip 惯例)。
 */
@ComponentV2
export struct TGSelectBar {

  @Param count: number = 0;
  /** 全选态 (父级计算传入): true 时「全选」显示为「取消全选」 */
  @Param allSelected: boolean = false;
  @Param onSelectAll: () => void = () => {};
  @Param onForward: () => void = () => {};
  @Param onDelete: () => void = () => {};
  @Param onMenu: () => void = () => {};
  @Param onClose: () => void = () => {};
  @Local selectAllHover: boolean = false;
  @Local forwardHover: boolean = false;
  @Local deleteHover: boolean = false;
  @Local menuHover: boolean = false;
  @Local closeHover: boolean = false;

  build() {
    Row() {
      Text(rs('selectbar_count', '已选 %1$d', this.count))
        .fontSize(14)
        .fontColor($r('app.color.pc_accent'))
        // 窄屏多选栏固定高 52: 计数文本换行会破坏行高与按钮垂直居中对齐, 恒单行省略
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .layoutWeight(1)
      Text(this.allSelected ? rs('selectbar_clear_all', '取消全选') : rs('selectbar_select_all', '全选'))
        .fontSize(14)
        .fontColor($r('app.color.pc_accent'))
        .padding({ left: 16, right: 16 })
        .borderRadius(8)
        .backgroundColor(this.selectAllHover ? $r('app.color.pc_hover') : Color.Transparent)
        .onHover((h: boolean) => { this.selectAllHover = h; })
        .animation({ duration: 120, curve: Curve.EaseOut })
        .onClick(() => { this.onSelectAll(); })
        .accessibilityText(this.allSelected ? rs('selectbar_clear_all', '取消全选') : rs('selectbar_select_all', '全选'))
      Text(rs('forward', '转发'))
        .fontSize(14)
        .fontColor($r('app.color.pc_accent'))
        .padding({ left: 16, right: 16 })
        .borderRadius(8)
        .backgroundColor(this.forwardHover ? $r('app.color.pc_hover') : Color.Transparent)
        .onHover((h: boolean) => { this.forwardHover = h; })
        .animation({ duration: 120, curve: Curve.EaseOut })
        .onClick(() => { this.onForward(); })
        .accessibilityText(rs('forward', '转发'))
      Text(rs('delete', '删除'))
        .fontSize(14)
        .fontColor($r('app.color.pc_red'))
        .padding({ left: 16, right: 16 })
        .borderRadius(8)
        .backgroundColor(this.deleteHover ? $r('app.color.pc_hover') : Color.Transparent)
        .onHover((h: boolean) => { this.deleteHover = h; })
        .animation({ duration: 120, curve: Curve.EaseOut })
        .onClick(() => { this.onDelete(); })
        .accessibilityText(rs('delete', '删除'))
      Text('⋯')
        .fontSize(18)
        .fontColor(this.menuHover ? $r('app.color.pc_accent') : $r('app.color.pc_text_secondary'))
        .padding({ left: 16, right: 16 })
        .borderRadius(8)
        .backgroundColor(this.menuHover ? $r('app.color.pc_hover') : Color.Transparent)
        .onHover((h: boolean) => { this.menuHover = h; })
        .animation({ duration: 120, curve: Curve.EaseOut })
        .onClick(() => { this.onMenu(); })
        .accessibilityText(rs('selectbar_more', '更多操作'))
      Text('✕')
        .fontSize(18)
        .fontColor(this.closeHover ? $r('app.color.pc_accent') : $r('app.color.pc_text_secondary'))
        .padding({ left: 16, right: 16 })
        .borderRadius(8)
        .backgroundColor(this.closeHover ? $r('app.color.pc_hover') : Color.Transparent)
        .onHover((h: boolean) => { this.closeHover = h; })
        .animation({ duration: 120, curve: Curve.EaseOut })
        .onClick(() => { this.onClose(); })
        .accessibilityText(rs('close', '关闭'))
    }
    .width('100%')
    .height(52)
    .padding({ left: 16, right: 16 })
    .backgroundColor($r('app.color.pc_header'))
    .border({ width: { top: 1 }, color: $r('app.color.pc_divider') })
  }
}

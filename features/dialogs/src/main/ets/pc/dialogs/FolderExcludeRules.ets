/**
 * 文件夹排除规则行组件 (排除静音/已读/归档会话, 行式开关与列表项交互一致)
 * 三行同构: 标题 + ✓ 标记, hover 高亮
 * 纯展示组件: 点击经 onToggle 上报 (0=静音/1=已读/2=归档), 由父组件校验业务状态后翻转
 */
import { rs } from '@tgoh/core';
@ComponentV2
export struct FolderExcludeRules {
  @Param excludeMuted: boolean = false;
  @Param excludeRead: boolean = false;
  @Param excludeArchived: boolean = false;
  /** 行点击回调 (0=静音/1=已读/2=归档), 父组件校验 saving/ready 后翻转对应开关 */
  @Param onToggle: (index: number) => void = () => {};
  /** 排除规则行 hover (0=静音/1=已读/2=归档) */
  @Local hovered: number = -1;

  build() {
    Column() {
      Text(rs('exclude_rules', '排除规则'))
        .fontSize(12)
        .fontColor($r('app.color.pc_text_hint'))
        .width('100%')
        .padding({ left: 16, right: 16, top: 4, bottom: 2 })
      Row() {
        Text(rs('exclude_muted', '排除静音会话'))
          .fontSize(13)
          .fontColor($r('app.color.pc_text'))
          .layoutWeight(1)
        Text(this.excludeMuted ? '✓' : '')
          .fontSize(16)
          .fontColor($r('app.color.pc_accent'))
      }
      .width('100%')
      .height(34)
      .padding({ left: 16, right: 16 })
      .backgroundColor(this.hovered === 0 ? $r('app.color.pc_hover') : Color.Transparent)
      .onHover((h: boolean) => { this.hovered = h ? 0 : -1; })
      .onClick(() => { this.onToggle(0); })
      Divider().color($r('app.color.pc_divider')).margin({ left: 16, right: 16 })
      Row() {
        Text(rs('exclude_read', '排除已读会话'))
          .fontSize(13)
          .fontColor($r('app.color.pc_text'))
          .layoutWeight(1)
        Text(this.excludeRead ? '✓' : '')
          .fontSize(16)
          .fontColor($r('app.color.pc_accent'))
      }
      .width('100%')
      .height(34)
      .padding({ left: 16, right: 16 })
      .backgroundColor(this.hovered === 1 ? $r('app.color.pc_hover') : Color.Transparent)
      .onHover((h: boolean) => { this.hovered = h ? 1 : -1; })
      .onClick(() => { this.onToggle(1); })
      Divider().color($r('app.color.pc_divider')).margin({ left: 16, right: 16 })
      Row() {
        Text(rs('exclude_archived', '排除归档会话'))
          .fontSize(13)
          .fontColor($r('app.color.pc_text'))
          .layoutWeight(1)
        Text(this.excludeArchived ? '✓' : '')
          .fontSize(16)
          .fontColor($r('app.color.pc_accent'))
      }
      .width('100%')
      .height(34)
      .padding({ left: 16, right: 16 })
      .backgroundColor(this.hovered === 2 ? $r('app.color.pc_hover') : Color.Transparent)
      .onHover((h: boolean) => { this.hovered = h ? 2 : -1; })
      .onClick(() => { this.onToggle(2); })
    }
    .width('100%')
  }
}

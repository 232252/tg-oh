import { PCIcon } from './PCIcon';

/**
 * PC 通用列表行: 统一 图标+标题/副标题+右侧值+箭头 的行形态
 *
 * 收敛 AdvancedPanel.NavRow / SettingsPanel.SettingRow / InfoPanel.entryRow
 * / NotificationsPanel.switchRow 等 6+ 处同构 builder (~176 行 → 1 组件)。
 *
 * - icon: 行首图标 ($r('sys.symbol.xxx') 矢量 或 emoji 字符串; 传 '' 则无图标)
 * - label: 主标题
 * - desc: 副标题 (提供时自动切换为两行增高形态)
 * - value: 右侧文本 (如 '已启用' / 数量)
 * - chevron: 是否渲染右侧箭头 ›
 * - clickable: 是否可点击; 可点击才渲染 hover 高亮 (行内自持 hover 态, 无需父级索引)
 * - onRowClick: 点击回调 (命名避开 ArkUI 内置 onClick 通用属性)
 */
@ComponentV2
export struct PCRow {
  @Param icon: Resource | string = '';
  @Param label: Resource | string = '';
  @Param desc: Resource | string = '';
  @Param value: Resource | string = '';
  @Param chevron: boolean = false;
  @Param clickable: boolean = true;
  @Param onRowClick: () => void = () => {};
  @Local hovered: boolean = false;

  /** 图标为空字符串时视为无图标行 (不占图标槽位) */
  private get hasIcon(): boolean {
    return typeof this.icon === 'string' ? (this.icon as string).length > 0 : true;
  }

  build() {
    Row() {
      if (this.hasIcon) {
        PCIcon({ icon: this.icon, iconSize: 18 })
      }
      Column() {
        Text(this.label)
          .fontSize(14)
          .fontColor($r('app.color.pc_text'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .width('100%')
        if (this.desc !== '') {
          Text(this.desc)
            .fontSize(11)
            .fontColor($r('app.color.pc_text_hint'))
            .margin({ top: 2 })
            .width('100%')
        }
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)
      .margin({ left: this.hasIcon ? 8 : 0 })
      if (this.value !== '') {
        Text(this.value)
          .fontSize(12)
          .fontColor($r('app.color.pc_accent'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .margin({ left: 8 })
      }
      if (this.chevron) {
        Text('›')
          .fontSize(18)
          .fontColor($r('app.color.pc_text_hint'))
          .margin({ left: 8 })
      }
    }
    .width('100%')
    .height(this.desc !== '' ? 58 : 48)
    .padding({ left: 20, right: 20 })
    .backgroundColor(this.clickable && this.hovered ? $r('app.color.pc_hover') : Color.Transparent)
    .onHover((h: boolean) => { this.hovered = h; })
    .animation({ duration: 120, curve: Curve.EaseOut })
    .onClick(() => {
      if (this.clickable) {
        this.onRowClick();
      }
    })
  }
}

import { AppContext } from '@tgoh/core';
import { PCIcon } from './PCIcon';

/**
 * PC 通用开关行: 统一 图标+标题/副标题+Toggle 的开关行形态
 *
 * 收敛 ChatSettingsPanel 的 Enter 发送行 / NotificationsPanel.switchRow /
 * DataStoragePanel.switchRow 等 6+ 处同构 builder。
 *
 * - icon: 行首图标 ($r('sys.symbol.xxx') 矢量 或 emoji 字符串; 传 '' 则无图标)
 * - label: 主标题
 * - desc: 副标题 (提供时自动切换为两行增高形态)
 * - isOn: 开关当前状态 (受控, 由父级持有)
 * - onChange: 开关切换回调
 */
@ComponentV2
export struct PCSwitchRow {
  @Param icon: Resource | string = '';
  @Param label: Resource | string = '';
  @Param desc: Resource | string = '';
  @Param isOn: boolean = false;
  @Param onChange: (v: boolean) => void = () => {};

  /** 图标为空字符串时视为无图标行 (不占图标槽位) */
  private get hasIcon(): boolean {
    return typeof this.icon === 'string' ? (this.icon as string).length > 0 : true;
  }

  /** 无障碍朗读文本: string 直用, Resource 经资源管理器同步解析为字符串 */
  private a11yLabel(): string {
    const label = this.label;
    if (typeof label === 'string') {
      return label;
    }
    // AppContext.get().resourceManager.getStringSync: 官方同步资源解析 (API 9+);
    // 全局 getContext() API 12+ 弃用, 项目 R33 FIX-W1 统一走 AppContext (EntryAbility 注入);
    // 资源缺失抛 BusinessError — label 为编译期校验的 $r 资源, 正常不触发, catch 兜底空串防读屏异常
    try {
      return AppContext.get().resourceManager.getStringSync(label);
    } catch (e) {
      return '';
    }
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
      Toggle({ type: ToggleType.Switch, isOn: this.isOn })
        .onChange((v: boolean) => { this.onChange(v); })
        // accessibilityText: 官方语义 — 无障碍朗读文本; Toggle 自身无文字, 屏幕阅读器
        // 无法读出用途, 用行标签作描述. 注意: 该属性是 string/Resource 双重载 (API 12+,
        // 见 SDK component/common.d.ts), 不接收 Resource|string 联合类型, 须先经 a11yLabel() 收敛
        .accessibilityText(this.a11yLabel())
    }
    .width('100%')
    .height(this.desc !== '' ? 58 : 48)
    .padding({ left: 20, right: 20 })
  }
}

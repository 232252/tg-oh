import { PCSwitchRow } from '@tgoh/uicomponents';


 /**
 * 安静时段卡: 启用开关 + 快捷预设 + 开始/结束时间行 + 时段提示 (原 NotificationsPanel 安静时段卡整体迁入)。
 * 纯展示: 状态/持久化由父级持有, 切换与时间选择经回调上抛; 时间行 enabled 随开关联动,
 * 时段提示按父级计算值 inQuietNow 显示 (跨天/全天语义见 Notifier.isInQuietWindow 单源判定,
 * R54 F24 收敛后父级仅委托, 见 NotificationsPanel.isInQuietWindow)。
 * PC_47: 快捷预设 (夜间 22:00-07:00 / 午休 12:00-14:00) 点击经 onApplyPreset 直接设置起止;
 * "自定义"复用 onPickStart 进入开始时间选择, 结束时间由"结束时间"行调整。
 */
@ComponentV2
export struct QuietHoursCard {
  /** i18n: 按资源名取文案 (entry 资源库 base 中文/en_US 英文; 缺失回退中文字面量,
   *  动态占位经 %1$d/%1$s 由资源系统替换, 与 SettingsPanel.rs 同款) */
  private rs(key: string, fallback: string, ...args: Array<string | number>): string {
    try {
      const host = this.getUIContext().getHostContext();
      if (host) {
        return host.resourceManager.getStringByNameSync(key, ...args);
      }
    } catch (e) {
      // 资源缺失回退中文字面量
    }
    return fallback;
  }
  @Param quietEnabled: boolean = false;
  @Param startMinutes: number = 0;
  @Param endMinutes: number = 0;
  
  @Param inQuietNow: boolean = false;
  @Param onToggle: (v: boolean) => void = () => {};
  @Param onPickStart: () => void = () => {};
  @Param onPickEnd: () => void = () => {};
  
  @Param onApplyPreset: (start: number, end: number) => void = () => {};
  
  private static readonly NIGHT_START: number = 22 * 60;
  private static readonly NIGHT_END: number = 7 * 60;
  private static readonly LUNCH_START: number = 12 * 60;
  private static readonly LUNCH_END: number = 14 * 60;

  
  private fmtTime(minutes: number): string {
    const h = Math.floor(minutes / 60);
    const m = minutes % 60;
    const hh: string = h < 10 ? '0' + h : String(h);
    const mm: string = m < 10 ? '0' + m : String(m);
    return hh + ':' + mm;
  }

  
   /**
   * PC_47: 快捷预设 chip。start < 0 表示"自定义" (进入开始时间选择, 结束由"结束时间"行调整);
   * 否则点击直接设置起止时间。禁用态 (开关关) 颜色随 quietEnabled 联动。
   */
  @Builder
  PresetChip(label: string, start: number, end: number) {
    Text(label)
      .fontSize(12)
      .fontColor(this.quietEnabled ? $r('app.color.pc_text') : $r('app.color.pc_text_hint'))
      .padding({ left: 10, right: 10, top: 5, bottom: 5 })
      .borderRadius(8)
      .border({ width: 1, color: this.quietEnabled ? $r('app.color.pc_divider') : $r('app.color.pc_text_hint') })
      .margin({ right: 8 })
      .onClick(() => {
        if (start >= 0) {
          this.onApplyPreset(start, end);
        } else {
          this.onPickStart();
        }
      })
  }

  build() {
    Column() {
      Text(this.rs('quiet_title', '安静时段'))
        .fontSize(12)
        .fontColor($r('app.color.pc_text_secondary'))
        .width('100%')
        .padding({ left: 20, top: 10, bottom: 2 })

      PCSwitchRow({ label: this.rs('quiet_enable', '启用安静时段'), desc: this.rs('quiet_enable_desc', '指定时间段内不发出通知'), isOn: this.quietEnabled, onChange: (v: boolean) => {
        this.onToggle(v);
      } })

      Divider().color($r('app.color.pc_divider')).margin({ left: 20 })

      // PC_47: 快捷预设 (点击直接设置起止; 自定义进入开始时间选择, 结束由"结束时间"行调整)
      Row() {
        Text(this.rs('quiet_presets', '快捷预设'))
          .fontSize(14)
          .fontColor(this.quietEnabled ? $r('app.color.pc_text') : $r('app.color.pc_text_hint'))
          .layoutWeight(1)
        this.PresetChip(this.rs('quiet_night', '夜间 22:00-07:00'), QuietHoursCard.NIGHT_START, QuietHoursCard.NIGHT_END)
        this.PresetChip(this.rs('quiet_lunch', '午休 12:00-14:00'), QuietHoursCard.LUNCH_START, QuietHoursCard.LUNCH_END)
        this.PresetChip(this.rs('ring_custom', '自定义'), -1, -1)
      }
      .width('100%')
      .padding({ left: 20, right: 20, top: 10, bottom: 10 })
      .enabled(this.quietEnabled)

      Divider().color($r('app.color.pc_divider')).margin({ left: 20 })

      Row() {
        Text(this.rs('quiet_start', '开始时间'))
          .fontSize(14)
          .fontColor(this.quietEnabled ? $r('app.color.pc_text') : $r('app.color.pc_text_hint'))
          .layoutWeight(1)
        Text(this.fmtTime(this.startMinutes))
          .fontSize(14)
          .fontColor($r('app.color.pc_accent'))
      }
      .width('100%')
      .padding({ left: 20, right: 20, top: 10, bottom: 10 })
      .enabled(this.quietEnabled)
      .onClick(() => { this.onPickStart(); })

      Divider().color($r('app.color.pc_divider')).margin({ left: 20 })

      Row() {
        Text(this.rs('quiet_end', '结束时间'))
          .fontSize(14)
          .fontColor(this.quietEnabled ? $r('app.color.pc_text') : $r('app.color.pc_text_hint'))
          .layoutWeight(1)
        Text(this.fmtTime(this.endMinutes))
          .fontSize(14)
          .fontColor($r('app.color.pc_accent'))
      }
      .width('100%')
      .padding({ left: 20, right: 20, top: 10, bottom: 10 })
      .enabled(this.quietEnabled)
      .onClick(() => { this.onPickEnd(); })

      // 时段内状态提示 (实际通知拦截由 Notifier.isInQuietWindow 按同组键消费)
      if (this.quietEnabled && this.inQuietNow) {
        Text(this.rs('quiet_active_note', '当前处于安静时段 · 通知将静音 (结束早于开始视为次日)'))
          .fontSize(11)
          .fontColor($r('app.color.pc_accent'))
          .width('100%')
          .padding({ left: 20, right: 20, top: 4, bottom: 10 })
      }
    }
    .width('100%')
    .backgroundColor($r('app.color.pc_header'))
    .borderRadius(10)
    .margin({ top: 10 })
  }
}
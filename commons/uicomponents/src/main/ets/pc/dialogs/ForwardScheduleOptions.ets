import { rs } from '@tgoh/core';
import { SYM_ALARM, SYM_HOURGLASS } from '../common/PCSymbols';

/**
 * 转发定时发送选项 (从 ForwardPanel 拆出)
 * 定时入口行 + 快捷 2x2 (30 分钟后/1 小时后/2 小时后/明天此刻) + 自定义日期时间选择。
 * 状态上抛不内持: scheduledAt/label/expanded 由父组件持有,
 * 选定/取消/展开切换分别回调 onPick/onCancel/onToggleExpanded。
 * 静音发送开关留在父组件 (与发送流程耦合, 不在此)。
 */
@ComponentV2
export struct ForwardScheduleOptions {

  /** 定时发送时间 (unix 秒, 0=即时发送) */
  @Param scheduledAt: number = 0;
  /** 定时时间展示标签 (今天 14:00 等) */
  @Param label: string = '';
  /** 定时快捷选项展开 */
  @Param expanded: boolean = false;
  /** 选定定时时间 (ts + 格式化标签, 父组件落状态并收起) */
  @Param onPick: (ts: number, label: string) => void = (ts: number, label: string) => {};
  /** 取消定时 */
  @Param onCancel: () => void = () => {};
  /** 展开/收起切换 */
  @Param onToggleExpanded: () => void = () => {};

  /** 定时快捷选项时间 (30 分钟/1h/2h/明天此刻, 参照 SchedulePanel) */
  private quickScheduleTimes(): number[] {


    const now: number = Math.floor(Date.now() / 1000);
    const list: number[] = [];
    list.push(now + 1800);
    list.push(now + 3600);
    list.push(now + 7200);
    list.push(now + 86400);
    return list;
  }

  /** 定时时间展示 (今天/明天/M月D日 + HH:mm) */
  private fmtSchedule(t: number): string {
    const d = new Date(t * 1000);
    const hh: string = d.getHours() < 10 ? '0' + d.getHours() : String(d.getHours());
    const mm: string = d.getMinutes() < 10 ? '0' + d.getMinutes() : String(d.getMinutes());
    const today = new Date();
    if (d.getFullYear() === today.getFullYear() && d.getDate() === today.getDate() && d.getMonth() === today.getMonth()) {
      return rs('today', '今天') + ' ' + hh + ':' + mm;
    }
    const tomorrow = new Date();
    tomorrow.setDate(tomorrow.getDate() + 1);
    if (d.getFullYear() === tomorrow.getFullYear() && d.getDate() === tomorrow.getDate() && d.getMonth() === tomorrow.getMonth()) {
      return rs('tomorrow', '明天') + ' ' + hh + ':' + mm;
    }
    return (d.getMonth() + 1) + rs('unit_month', '月') + d.getDate() + rs('unit_day', '日') + ' ' + hh + ':' + mm;
  }

  /** 选定定时时间 (格式化标签后上抛) */
  private pickSchedule(ts: number): void {
    this.onPick(ts, this.fmtSchedule(ts));
  }

  /** 自定义精确时间 (日期选择 → 时间选择, 参照 SchedulePanel) */
  private showCustomSchedulePicker(): void {
    const now = new Date();
    const start = new Date(Date.now() - 86400 * 1000);
    const end = new Date(Date.now() + 365 * 86400 * 1000);
    // showDatePickerDialog: 官方语义 — UIContext 日期选择弹窗 (系统自管理生命周期,
    // 结果经 onDateAccept 回调返回选中 Date); start/end 界定可选区间, selected 为初始选中;
    // 日期/时间选择器无 Promise 形态, 取消走 onCancel 回调
    this.getUIContext().showDatePickerDialog({
      start: start,
      end: end,
      selected: now,
      onDateAccept: (date: Date) => {
        // showTimePickerDialog: 时间选择弹窗; TimePickerResult.hour/minute 为选中时/分
        // (useMilitaryTime=true 时 24 小时制); 确认回调 onAccept, 取消走 onCancel
        this.getUIContext().showTimePickerDialog({
          selected: date,
          useMilitaryTime: true,
          onAccept: (t: TimePickerResult) => {
            const target = new Date(date);
            target.setHours(t.hour, t.minute, 0, 0);
            const ts = Math.floor(target.getTime() / 1000);
            if (ts <= Math.floor(Date.now() / 1000)) {
              this.getUIContext().getPromptAction().showToast({ message: rs('schedule_future_only', '请选择未来时间') });
              return;
            }
            this.pickSchedule(ts);
          }
        });
      }
    });
  }

  build() {
    Column() {
      // 定时发送入口 (点击展开快捷选项/自定义)
      Row() {
        SymbolGlyph(this.scheduledAt > 0 ? SYM_ALARM : SYM_HOURGLASS)
          .fontSize(14)
          .width(24)
        if (this.scheduledAt > 0) {
          Text(rs('schedule_label_prefix', '定时 · ') + this.label)
            .fontSize(13)
            .fontColor($r('app.color.pc_accent'))
            .layoutWeight(1)
        } else {
          Text(rs('schedule_send', '定时发送'))
            .fontSize(13)
            .fontColor($r('app.color.pc_text'))
            .layoutWeight(1)
        }
        Text(this.expanded ? '▲' : '▼')
          .fontSize(11)
          .fontColor($r('app.color.pc_text_hint'))
      }
      .width('100%')
      .height(36)
      .padding({ left: 16, right: 16 })
      .onClick(() => { this.onToggleExpanded(); })

      // 定时快捷选项 (展开后显示)
      if (this.expanded) {
        // 已定时时提供取消
        if (this.scheduledAt > 0) {
          Row() {
            Text(rs('schedule_cancel', '取消定时'))
              .fontSize(13)
              .fontColor($r('app.color.pc_text_secondary'))
          }
          .width('100%')
          .height(32)
          .padding({ left: 40, right: 16 })
          .onClick(() => { this.onCancel(); })
        }
        // 快捷 2x2: 30 分钟后 / 1 小时后 / 2 小时后 / 明天此刻
        Row() {
          Text(rs('schedule_in_30m', '30 分钟后'))
            .fontSize(13)
            .fontColor($r('app.color.pc_text'))
            .textAlign(TextAlign.Center)
            .layoutWeight(1)
            .height(26)
            .margin({ right: 4 })
            .backgroundColor($r('app.color.pc_bg'))
            .borderRadius(6)
            .onClick(() => { this.pickSchedule(this.quickScheduleTimes()[0]); })
          Text(rs('schedule_in_1h', '1 小时后'))
            .fontSize(13)
            .fontColor($r('app.color.pc_text'))
            .textAlign(TextAlign.Center)
            .layoutWeight(1)
            .height(26)
            .margin({ left: 4 })
            .backgroundColor($r('app.color.pc_bg'))
            .borderRadius(6)
            .onClick(() => { this.pickSchedule(this.quickScheduleTimes()[1]); })
        }
        .width('100%')
        .height(32)
        .padding({ left: 40, right: 16 })
        Row() {
          Text(rs('schedule_in_2h', '2 小时后'))
            .fontSize(13)
            .fontColor($r('app.color.pc_text'))
            .textAlign(TextAlign.Center)
            .layoutWeight(1)
            .height(26)
            .margin({ right: 4 })
            .backgroundColor($r('app.color.pc_bg'))
            .borderRadius(6)
            .onClick(() => { this.pickSchedule(this.quickScheduleTimes()[2]); })
          Text(rs('schedule_tomorrow_now', '明天此刻'))
            .fontSize(13)
            .fontColor($r('app.color.pc_text'))
            .textAlign(TextAlign.Center)
            .layoutWeight(1)
            .height(26)
            .margin({ left: 4 })
            .backgroundColor($r('app.color.pc_bg'))
            .borderRadius(6)
            .onClick(() => { this.pickSchedule(this.quickScheduleTimes()[3]); })
        }
        .width('100%')
        .height(32)
        .padding({ left: 40, right: 16 })
        // 自定义时间 (日期选择 → 时间选择)
        Row() {
          SymbolGlyph(SYM_ALARM).fontSize(13)
          Text(rs('schedule_custom', '自定义时间'))
            .fontSize(13)
            .fontColor($r('app.color.pc_accent'))
            .margin({ left: 10 })
        }
        .width('100%')
        .height(32)
        .padding({ left: 40, right: 16 })
        .onClick(() => { this.showCustomSchedulePicker(); })
      }
    }
    .width('100%')
  }
}

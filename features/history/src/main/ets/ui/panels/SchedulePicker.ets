import { SYM_CLOCK, SYM_ALARM } from '@tgoh/uicomponents';
import { rs } from '@tgoh/core';

/**
 * 可选时间上限 (本地时区 2037-12-31 23:59:00): 定时提醒经 TDLib
 * messageSchedulingStateSendAtDate.send_date 下发, 该字段为 int32 秒 (td_api.tl:5821),
 * 超过 2147483647 (2038-01-19 03:14:07 UTC) 溢出为负会被 TDLib 拒绝 (fix-06 登记,
 * R55 FIX-56 UI 收口)。取整 2037-12-31 23:59 为安全上限, 较溢出点预留约 3 小时余量。
 */
const MAX_SELECTABLE_SCHEDULE_MS: number = new Date(2037, 11, 31, 23, 59, 0, 0).getTime();

/**
 * 提醒我时间选择弹层 (R55 FIX-07, T1-4 定时提醒 UI 链路)
 *
 * 职责: 「提醒我」时间选择 — 相对档位 (1 小时后/3 小时后/1 天后/3 天后) + 自定义未来时刻
 * (系统日期/时间选择弹窗链), 选中输出 unix 秒时间戳经 onPick 上抛, 由宿主决定发送链路
 * (当前宿主 TGSendMenu 以 bindSheet 呈现, 选中后经 onSend 第二参结构体回传 remindAt)。
 * 纯展示组件: 不持有遮罩/承载方式 (宿主决定弹层形态), 时间计算与文案资源化 (rs)。
 * 参照 SchedulePanel (定时发送面板) 的档位/弹窗链/样式惯例 — 两面板职责分离:
 * SchedulePanel=定时发送 (服务端调度), 本组件=提醒我 (随发送链路调度)。
 * 时间上限 (R55 FIX-56): send_date 为 TDLib int32, 所有可选时刻收口在
 * MAX_SELECTABLE_SCHEDULE_MS (2037-12-31 23:59) 之前 — 档位置灰禁用, 自定义路径
 * 由系统日期选择器 end 界定 (区间外日期自动置灰不可选), 详见下方实现。
 */
@ComponentV2
export struct SchedulePicker {
  /** 关闭 (宿主收起弹层; 选时完成/取消均由宿主处理) */
  @Param onClose: () => void = () => {};
  /** 时间选中上抛 (unix 秒; 自定义路径已校验为未来时刻, 档位路径恒为未来) */
  @Param onPick: (unixSeconds: number) => void = () => {};

  /** 相对档位偏移 (秒): 1 小时后/3 小时后/1 天后/3 天后 — 参照 tdesktop ScheduleBox
   *  相对档位语义 (选中时刻 = now + 偏移; 秒级精度与消息调度一致, 不取整) */
  private presetOffsets(): number[] {
    return [3600, 10800, 86400, 259200];
  }

  /** 档位文案 (相对偏移 → 资源 key; 中文为兜底, i18n 落盘由专门代理负责) */
  private presetLabel(offset: number): string {
    if (offset === 3600) return rs('remind_in_1h', '1 小时后');
    if (offset === 10800) return rs('remind_in_3h', '3 小时后');
    if (offset === 86400) return rs('remind_in_1d', '1 天后');
    return rs('remind_in_3d', '3 天后');
  }

  /** 档位目标时刻 (unix 秒): 可用性判定与点击上抛统一走同一基准, 避免两次取 now 不一致 */
  private presetTarget(offset: number): number {
    return Math.floor(Date.now() / 1000) + offset;
  }

  /** 档位可用性: 目标时刻须不越过 TDLib int32 上限 (send_date 溢出保护, R55 FIX-56) */
  private presetEnabled(offset: number): boolean {
    return this.presetTarget(offset) * 1000 <= MAX_SELECTABLE_SCHEDULE_MS;
  }

  /** 档位选中: 时间上抛 + 关弹层 (宿主在 onPick 中完成后续发送链路) */
  private pick(t: number): void {
    this.onPick(t);
    this.onClose();
  }

  /**
   * 自定义精确时间 (日期选择 → 时间选择 → 上抛; 与 SchedulePanel.showCustomPicker 同链同校验)
   * showDatePickerDialog/showTimePickerDialog (UIContext 实例方法, API 10+): 系统日期/时间
   * 选择弹窗 — 确认经 onDateAccept/onAccept 回调返回 Date/TimePickerResult, 用户取消无回调
   * (不 reject, 无需取消分支); start/end 界定可选日期区间 (本处下界 1 天前, 上界 1 年内
   * 且收口到 MAX_SELECTABLE_SCHEDULE_MS); TimePickerResult.hour/minute 为选中时/分,
   * useMilitaryTime=true 24 小时制;
   * 陷阱: 弹窗可选「今天已过时分」→ 须自行校验未来时刻 (schedule_future_only 提示);
   * 上限 (R55 FIX-56): end 收口到 int32 安全上限 — 日期选择器对区间外日期自动置灰不可选,
   * 「超限不可选」由系统弹窗天然保证 (TDLib send_date int32 溢出保护)
   */
  private showCustomPicker(): void {
    const now = new Date();
    const start = new Date(Date.now() - 86400 * 1000);
    // end: 常规 1 年窗口, 临近 2038 时收口到 MAX_SELECTABLE_SCHEDULE_MS (int32 上限保护)
    const end = new Date(Math.min(Date.now() + 365 * 86400 * 1000, MAX_SELECTABLE_SCHEDULE_MS));
    this.getUIContext().showDatePickerDialog({
      start: start,
      end: end,
      selected: now,
      onDateAccept: (date: Date) => {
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
            this.pick(ts);
          }
        });
      }
    });
  }

  build() {
    Column() {
      Text(rs('remind_title', '设置提醒'))
        .fontSize(12)
        .fontColor($r('app.color.pc_text_hint'))
        .width('100%')
        .padding({ left: 14, top: 10, bottom: 4 })

      ForEach(this.presetOffsets(), (offset: number) => {
        // R55 FIX-56: 超出 TDLib int32 上限的档位置灰 (opacity) 且禁用 (.enabled), 不可点选
        // (const 语句不允许在 build UI 语法块内, enabled 判定内联)
        Row() {
          SymbolGlyph(SYM_CLOCK).fontSize(14)
          Text(this.presetLabel(offset))
            .fontSize(14)
            .fontColor($r('app.color.pc_text'))
            .margin({ left: 10 })
          Blank()
        }
        .width('100%')
        .height(40)
        .padding({ left: 14, right: 14 })
        .opacity(this.presetEnabled(offset) ? 1 : 0.35)
        .enabled(this.presetEnabled(offset))
        .onClick(() => { this.pick(this.presetTarget(offset)); })
        .accessibilityText(this.presetLabel(offset))
      }, (offset: number) => String(offset))

      // 自定义时间 (PC ScheduleBox 精确日期时间同链)
      Row() {
        SymbolGlyph(SYM_ALARM).fontSize(14)
        Text(rs('remind_custom', '自定义时间'))
          .fontSize(14)
          .fontColor($r('app.color.pc_accent'))
          .margin({ left: 10 })
        Blank()
      }
      .width('100%')
      .height(40)
      .padding({ left: 14, right: 14 })
      .onClick(() => { this.showCustomPicker(); })
      .accessibilityText(rs('remind_custom', '自定义时间'))
    }
    .width('100%')
    .backgroundColor($r('app.color.pc_header'))
    .borderRadius(10)
    .shadow({ radius: 16, color: $r('app.color.pc_shadow'), offsetY: 4 })
    .border({ width: 1, color: $r('app.color.pc_divider') })
  }
}

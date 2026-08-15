import { TDLibService } from '@tgoh/core';
import { PCPageShell, PCSwitchRow } from '@tgoh/uicomponents';
import { i18n } from '@kit.LocalizationKit';

/**
 * 工作时间设置面板 (R54 F03: Business 设置 UI B 之一)
 *
 * 语义: Telegram Business 营业时间 (tdesktop Settings > Business > Opening hours)。
 * TDLib 链路 (L3 直连, 无引擎改动):
 * - 读: TDLibService.readMyBusinessInfo (R54 F03 新增) → businessInfo.opening_hours
 *   (td_api.tl:962 / td_api.h:2929: time_zone_id + opening_hours[]), 区间
 *   businessOpeningHoursInterval (tl:959 / td_api.h:2947): start_minute/end_minute 为
 *   自周一 00:00 (本地时区) 起的分钟偏移
 * - 写: TDLibService.setBusinessOpeningHours(timeZoneId, intervals) (tl:14665 / td_api.h:59454);
 *   空数组即清除营业时间
 *
 * 每周档位 UI (v1 MVP):
 * - 周一~周日 7 行, 每行 开关 + 起止时间 (系统时间选择器, 15 分钟粒度由用户自选)
 * - 每日仅 1 个档位 (午餐分段等复杂排期不在 v1 支持, 见降级说明)
 * - 时区跟随设备 IANA 时区 (i18n.getSystemTimezone), 只读展示
 *
 * 降级说明 (R54 F03):
 * - 每日多档位 (如 09:00-12:00 + 13:00-18:00) 未实现: v1 每日 1 档; 服务端同一分钟
 *   偏移可表达多区间, 后续可在本面板按 (start_minute,end_minute) 列表模型扩展
 * - 跨天档位 (如 22:00-02:00) 不表达: 按同日内 end>start 校验拦截, 官方客户端
 *   以跨日区间表达, 此处文档化降级
 * - 时区不可读时回退 'UTC' (设备时区 API 罕见失败场景), 面板文案提示
 * - 非订阅用户 set* 被 TDLib 拒绝 (403), 保存 toast 展示原始错误
 */
@ComponentV2
export struct BusinessHoursPanel {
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

  @Param onClose: () => void = () => {};

  /** 面板存活守卫 (R53 34-feature-settings-2 ⑤ 统一守卫范式; 异步回写前复查) */
  private disposed: boolean = false;

  @Local loaded: boolean = false;
  @Local loading: boolean = false;
  @Local busy: boolean = false;
  /** 营业时间总开关 (对应 opening_hours 非空/空) */
  @Local hoursOn: boolean = false;
  /** 时区 id (IANA, 如 'Asia/Shanghai'); 只读展示 + 保存原样回传 */
  @Local timeZoneId: string = '';
  /** 每日档位 (下标 0=周一, 6=周日): 开启标志 */
  @Local dayOn: boolean[] = [false, false, false, false, false, false, false];
  /** 每日档位开始分钟 (0-1439, 当日 00:00 起) */
  @Local startMin: number[] = [540, 540, 540, 540, 540, 540, 540];
  /** 每日档位结束分钟 (0-1439; 须 > startMin, 保存时校验) */
  @Local endMin: number[] = [1080, 1080, 1080, 1080, 1080, 1080, 1080];

  private static readonly DAY_NAMES: string[] = [
    'business_day_mon', 'business_day_tue', 'business_day_wed',
    'business_day_thu', 'business_day_fri', 'business_day_sat', 'business_day_sun',
  ];

  aboutToAppear(): void {
    this.disposed = false;
    this.load();
  }

  aboutToDisappear(): void {
    this.disposed = true;
  }

  private async load(): Promise<void> {
    if (this.loading) return;
    this.loading = true;
    try {
      const svc = TDLibService.getInstance();
      const biz = await svc.readMyBusinessInfo();
      if (biz !== null) {
        const oh = biz['opening_hours'] as Record<string, Object> | undefined;
        if (oh !== undefined && oh !== null) {
          this.timeZoneId = String(oh['time_zone_id'] ?? '');
          const intervals = oh['opening_hours'] as Record<string, Object>[] | undefined;
          if (Array.isArray(intervals) && intervals.length > 0) {
            this.hoursOn = true;
            for (let i = 0; i < intervals.length && i < 14; i++) {
              const it = intervals[i];
              const start: number = (it['start_minute'] as number) ?? 0;
              const end: number = (it['end_minute'] as number) ?? 0;
              // 周内分钟偏移 → 当日下标/当日分钟; 同日起止 (跨天档位不表达, 见降级说明)
              const dayIdx: number = Math.floor(start / 1440);
              if (dayIdx < 0 || dayIdx > 6) continue;
              // 同一天多档位: v1 取首个, 其余忽略 (文档化降级)
              if (this.dayOn[dayIdx]) continue;
              this.dayOn[dayIdx] = true;
              this.startMin[dayIdx] = start % 1440;
              this.endMin[dayIdx] = end % 1440;
            }
          }
        }
      }
      // 时区缺省: 跟随设备 IANA 时区 (面板内只读; 保存回传同一值)
      if (this.timeZoneId.length === 0) {
        this.timeZoneId = this.deviceTimeZone();
      }
      this.loaded = true;
    } catch (e) {
      if (!this.disposed) {
        this.getUIContext().getPromptAction().showToast(
          { message: this.rs('business_load_failed', '商业账户设置加载失败，请重试') });
      }
    } finally {
      this.loading = false;
    }
  }

  /** 设备 IANA 时区 id (鸿蒙 API: i18n.getTimeZone() — @kit.LocalizationKit 模块函数,
   *  API 7+, 返回系统时区 TimeZone 对象, getID() 取 IANA id 如 'Asia/Shanghai';
   *  无参数调用即系统时区; 异常/空值 try/catch 兜底 'UTC' 保证保存载荷合法。
   *  注: 旧版 getSystemTimezone 已从新 SDK 移除, 编译不可用, 勿再引用) */
  private deviceTimeZone(): string {
    try {
      const tz = i18n.getTimeZone();
      const id: string = tz.getID();
      return id.length > 0 ? id : 'UTC';
    } catch (e) {
      return 'UTC';
    }
  }

  /** 分钟 → 'HH:MM' (24 小时制) */
  private fmtTime(min: number): string {
    const h: number = Math.floor(min / 60);
    const m: number = min % 60;
    return `${h < 10 ? '0' + h : h}:${m < 10 ? '0' + m : m}`;
  }

  /** 分钟 → 时间选择器初始 Date (当日 00:00 + 分钟数; 时区跟随设备本地) */
  private toDate(min: number): Date {
    const d = new Date();
    d.setHours(0, 0, 0, 0);
    d.setMinutes(min);
    return d;
  }

  /** 系统时间选择弹窗 (鸿蒙 API: UIContext.showTimePickerDialog — 非 Promise,
   *  结果仅在 onAccept 回调可取 (TimePickerResult.hour/minute); useMilitaryTime=true
   *  24 小时制; 取消走 onCancel, 不做任何修改。NotificationsPanel.ets:1690 同款先例) */
  private pickTime(dayIdx: number, isStart: boolean): void {
    const current: number = isStart ? this.startMin[dayIdx] : this.endMin[dayIdx];
    this.getUIContext().showTimePickerDialog({
      selected: this.toDate(current),
      useMilitaryTime: true,
      onAccept: (t: TimePickerResult) => {
        const minutes: number = t.hour * 60 + t.minute;
        if (isStart) {
          this.startMin[dayIdx] = minutes;
        } else {
          this.endMin[dayIdx] = minutes;
        }
      }
    });
  }

  private async save(): Promise<void> {
    if (!this.loaded || this.busy) return;
    if (this.hoursOn) {
      let anyOn: boolean = false;
      for (let i = 0; i < 7; i++) {
        if (this.dayOn[i]) {
          anyOn = true;
          if (this.endMin[i] <= this.startMin[i]) {
            this.getUIContext().getPromptAction().showToast(
              { message: this.rs('business_hours_invalid', '结束时间须晚于开始时间') });
            return;
          }
        }
      }
      if (!anyOn) {
        this.getUIContext().getPromptAction().showToast(
          { message: this.rs('business_hours_need_day', '请至少选择一天') });
        return;
      }
    }
    this.busy = true;
    try {
      const intervals: Record<string, Object>[] = [];
      if (this.hoursOn) {
        for (let i = 0; i < 7; i++) {
          if (!this.dayOn[i]) continue;
          intervals.push({
            '@type': 'businessOpeningHoursInterval',
            'start_minute': i * 1440 + this.startMin[i],
            'end_minute': i * 1440 + this.endMin[i],
          });
        }
      }
      await TDLibService.getInstance().setBusinessOpeningHours(this.timeZoneId, intervals);
      if (!this.disposed) {
        this.getUIContext().getPromptAction().showToast(
          { message: this.rs('business_saved', '商业账户设置已保存') });
        this.onClose();
      }
    } catch (e) {
      // 非订阅 403 / 网络失败等: 展示 TDLib 原始错误便于诊断
      if (!this.disposed) {
        this.getUIContext().getPromptAction().showToast(
          { message: this.rs('business_save_failed', '保存失败: ') + JSON.stringify(e) });
      }
    } finally {
      this.busy = false;
    }
  }

  build() {
    Column() {
      PCPageShell({
        mode: 'back',
        title: this.rs('business_hours', '工作时间'),
        onBack: () => { this.onClose(); },
        contentBg: $r('app.color.pc_bg')
      }) {
        Column() {
          Text(this.rs('business_premium_hint', '商业账户功能需要 Telegram Business 订阅。'))
            .fontSize(11)
            .fontColor($r('app.color.pc_text_hint'))
            .width('100%')
            .padding({ left: 20, right: 20, top: 8 })

          PCSwitchRow({
            icon: '🕐',
            label: this.rs('business_hours_on', '显示工作时间'),
            desc: this.rs('business_hours_on_desc', '在你的资料页显示每周营业时间'),
            isOn: this.hoursOn,
            onChange: (v: boolean) => { this.hoursOn = v; }
          })

          if (this.hoursOn) {
            // 时区只读行 (营业时间按该时区展示; 跟随设备系统时区)
            Row() {
              Text(this.rs('business_hours_tz', '时区')).fontSize(14).fontColor($r('app.color.pc_text'))
              Blank()
              Text(this.timeZoneId).fontSize(13).fontColor($r('app.color.pc_text_secondary'))
            }
            .width('100%')
            .height(44)
            .padding({ left: 20, right: 20 })

            Divider().color($r('app.color.pc_divider'))

            Text(this.rs('business_hours_week_hint', '设置每周营业档位（每日一个档位）'))
              .fontSize(11)
              .fontColor($r('app.color.pc_text_hint'))
              .width('100%')
              .padding({ left: 20, right: 20, top: 8, bottom: 4 })

            ForEach([0, 1, 2, 3, 4, 5, 6], (dayIdx: number) => {
              Row() {
                // 日开关
                Text(this.rs(BusinessHoursPanel.DAY_NAMES[dayIdx], BusinessHoursPanel.DAY_NAMES[dayIdx]))
                  .fontSize(14)
                  .fontColor($r('app.color.pc_text'))
                  .layoutWeight(1)
                if (this.dayOn[dayIdx]) {
                  // 起止时间分开点选: 各弹系统时间选择器 (pickTime)
                  Text(this.fmtTime(this.startMin[dayIdx]))
                    .fontSize(13)
                    .fontColor($r('app.color.pc_accent'))
                    .padding({ right: 6 })
                    .onClick(() => { this.pickTime(dayIdx, true); })
                  Text('–')
                    .fontSize(13)
                    .fontColor($r('app.color.pc_text_hint'))
                    .padding({ right: 6 })
                  Text(this.fmtTime(this.endMin[dayIdx]))
                    .fontSize(13)
                    .fontColor($r('app.color.pc_accent'))
                    .padding({ right: 6 })
                    .onClick(() => { this.pickTime(dayIdx, false); })
                }
                Toggle({ type: ToggleType.Switch, isOn: this.dayOn[dayIdx] })
                  .selectedColor($r('app.color.pc_accent'))
                  .onChange((v: boolean) => { this.dayOn[dayIdx] = v; })
              }
              .width('100%')
              .height(46)
              .padding({ left: 20, right: 20 })
            }, (dayIdx: number) => String(dayIdx))
          }

          // 保存按钮 (加载完成前禁用: 防用默认值误覆盖服务端设置)
          Button(this.rs('contact_save', '保存'))
            .width('calc(100% - 32vp)')
            .height(44)
            .fontSize(15)
            .backgroundColor($r('app.color.pc_accent'))
            .enabled(this.loaded && !this.busy)
            .margin({ top: 20, bottom: 24 })
            .onClick(() => { this.save(); })
        }
        .width('100%')
        .padding({ top: 4, bottom: 8 })
      }
    }
    .width('92%')
    .constraintSize({ maxWidth: 440 })
    .height('85%')
    .constraintSize({ maxHeight: 640 })
    .backgroundColor($r('app.color.pc_header'))
    .borderRadius(12)
    .shadow({ radius: 32, color: $r('app.color.pc_shadow') })
    .clip(true)
  }
}

import { TDLibService, rs } from '@tgoh/core';

interface SchedulePreset {
  /** 预设档位文案的资源 key (rs 取词; 中英均为固定时长/日期文案) */
  label: string;
  deltaMs: number;
}

/**
 * 定时语音聊天/直播创建面板 (FIX-37f, 1:1 参照 PC ScheduleGroupCallBox L119-184)
 * 入口语义: 创建面板 (群/频道) 的「定时启动」选项 — 对已存在的 chat 排期创建视频聊天。
 *
 * TDLib 载荷核对 (td_api.tl:14055):
 *   createVideoChat chat_id:int53 title:string start_date:int32 is_rtmp_stream:Bool = GroupCallId
 *   - 任务书「scheduleDate 字段」在本 fork 不存在, 官方名为 start_date (unix 秒);
 *     注释约束: 至少 10 秒、至多 8 天之后 (PC 客户端 UI 用 12 秒, 以 TDLib 10 秒为准)。
 *   - title 空串 = 使用聊天标题; is_rtmp_stream=false 为普通语音聊天/直播 (RTMP 归 37e)。
 *   - 要求 can_manage_video_chats 管理员权限; 仅 basic group/supergroup/channel 可用。
 * 「将通知成员」= toggleVideoChatEnabledStartNotification (td_api.tl:14081, 仅定时视频聊天,
 *   且必须拿到 groupCallId 之后调用, 故不能随 createVideoChat 一并发送)。
 *
 * 倒计时显示: 选取中实时预览「X 后开始」; 创建成功后进入已定时态持续倒计时 (1s 节拍,
 * 对齐 PC calls_group_scheduled_labels.cpp StartsWhenText 实时倒计时)。
 */
@ComponentV2
export struct GroupCallSchedulePanel {
  /** 群/频道 chat_id (须已存在) */
  @Param chatId: number = 0;
  /** true=频道 (文案用「直播」) false=群 (文案用「语音聊天」) */
  @Param isChannel: boolean = false;
  /** 关闭 (取消; 已定时时点击 ✕ 亦视为放弃后续操作) */
  @Param onClose: () => void = () => {};
  /** 用户点「完成」时回调 (groupCallId, startDate unix 秒) */
  @Param onScheduled: (groupCallId: number, startDate: number) => void = (g: number, s: number) => {};

  /** 已定时 (createVideoChat 成功) */
  @Local scheduled: boolean = false;
  /** 定时创建请求中 */
  @Local busy: boolean = false;
  /** 通知成员 (创建成功后 toggleVideoChatEnabledStartNotification) */
  @Local notifyMembers: boolean = true;
  /** 当前选中的目标时间 (unix 毫秒) */
  @Local targetMs: number = 0;
  /** 预设档位下标; 等于 presets.length 时视为「自定义」 */
  @Local presetIdx: number = 1;
  /** 节拍器当前时刻 (驱动倒计时每秒刷新) */
  @Local nowMs: number = 0;

  private presets: SchedulePreset[] = [
    { label: 'duration_30m', deltaMs: 30 * 60 * 1000 },
    { label: 'duration_1h', deltaMs: 60 * 60 * 1000 },
    { label: 'duration_3h', deltaMs: 3 * 60 * 60 * 1000 },
    { label: 'tomorrow', deltaMs: 24 * 60 * 60 * 1000 },
  ];  /** 自定义日期 (年月日部分, 当日 00:00 的 unix 毫秒) — @Local 仅驱动 build 重算 selected 初值,
   *  选择器自管回显 (契约 §3#1: 渲染字段必须 @Local) */
  @Local pickDayMs: number = 0;
  @Local pickHour: number = 0;
  @Local pickMinute: number = 0;
  private ticker: number = -1;
  /** 创建成功后的 group call id / 开始时间 */
  private groupCallId: number = 0;
  @Local createdStartMs: number = 0;

  private kindLabel(): string {
    return this.isChannel ? rs('gcs_live', '直播') : rs('voice_chat_join', '语音聊天');
  }

  /** 预设档位文案 (label 为资源 key, 中英 fallback 固定) */
  private presetLabel(key: string): string {
    if (key === 'duration_30m') return rs('duration_30m', '30 分钟');
    if (key === 'duration_1h') return rs('duration_1h', '1 小时');
    if (key === 'duration_3h') return rs('duration_3h', '3 小时');
    return rs('tomorrow', '明天');
  }

  /** 目标时间计算: 预设=now+delta (随节拍推移仍有效); 自定义=日期+时分的本地时间 */
  private targetMsOf(idx: number): number {
    if (idx >= this.presets.length) {
      return this.pickDayMs + this.pickHour * 3600000 + this.pickMinute * 60000;
    }
    return Date.now() + this.presets[idx].deltaMs;
  }

  private selectPreset(idx: number): void {
    this.presetIdx = idx;
    this.targetMs = this.targetMsOf(idx);
  }

  /** 相对倒计时文案 (天/时/分/秒 分级, 对齐 PC StartsWhenText) */
  private fmtCountdown(ms: number): string {
    const total: number = Math.max(0, Math.floor(ms / 1000));
    const d: number = Math.floor(total / 86400);
    const h: number = Math.floor((total % 86400) / 3600);
    const m: number = Math.floor((total % 3600) / 60);
    const s: number = total % 60;
    if (d > 0) return rs('gcs_countdown_dhm', `${d} 天 ${h} 小时 ${m} 分`, d, h, m);
    if (h > 0) return rs('gcs_countdown_hm', `${h} 小时 ${m} 分`, h, m);
    if (m > 0) return rs('gcs_countdown_ms', `${m} 分 ${s} 秒`, m, s);
    return rs('gcs_countdown_s', `${s} 秒`, s);
  }

  /** 绝对时间文案: M月D日 HH:mm (先拆子串, rs 单行携带 fallback, 避免占位参数重复求值) */
  private fmtDateTime(ms: number): string {
    const d: Date = new Date(ms);
    const p = (n: number): string => (n < 10 ? '0' : '') + n;
    const m: number = d.getMonth() + 1;
    const day: number = d.getDate();
    const hm: string = p(d.getHours()) + ':' + p(d.getMinutes());
    return rs('gcs_date_time', `${m}月${day}日 ${hm}`, m, day, hm);
  }

  /** 倒计时预览文案 (build 内禁局部变量 → 方法取用; 语义同原 const 子串) */
  private countdownText(): string {
    return this.fmtCountdown(this.targetMs - this.nowMs);
  }

  /** 目标时间预览文案 (同上) */
  private dateTimeText(): string {
    return this.fmtDateTime(this.targetMs);
  }

  aboutToAppear(): void {
    // 初始: 自定义选择器默认 1 小时后 (日期与时分同源; pickDayMs 取本地午夜 —
    // 原取模 (now%86400000) 得 UTC 午夜, 非零时区下初始目标时间偏移 UTC 差, 选择器回显错位)
    const base: Date = new Date(this.targetMsOf(1));
    this.pickDayMs = new Date(base.getFullYear(), base.getMonth(), base.getDate()).getTime();
    this.pickHour = base.getHours();
    this.pickMinute = base.getMinutes();
    this.targetMs = this.targetMsOf(1);
    this.nowMs = Date.now(); // 首帧倒计时即正确 (节拍器首个 tick 在 1s 后)
    // 倒计时节拍: 每秒刷新 nowMs 驱动预览/已定时倒计时 (组件销毁须 clearInterval, 防泄漏)
    this.ticker = setInterval(() => { this.nowMs = Date.now(); }, 1000);
  }

  aboutToDisappear(): void {
    if (this.ticker >= 0) {
      clearInterval(this.ticker);
      this.ticker = -1;
    }
  }

  /** 定时启动: createVideoChat(start_date) → 可选 toggleVideoChatEnabledStartNotification */
  private async schedule(): Promise<void> {
    const nowS: number = Math.floor(Date.now() / 1000);
    const startS: number = Math.floor(this.targetMs / 1000);
    // TDLib 契约 (td_api.tl:14053): start_date 至少 10 秒、至多 8 天之后; 客户端先拦截
    if (startS < nowS + 10) {
      this.getUIContext().getPromptAction().showToast({ message: rs('gcs_start_soon', '开始时间须在 10 秒之后') });
      return;
    }
    if (startS > nowS + 8 * 86400) {
      this.getUIContext().getPromptAction().showToast({ message: rs('gcs_start_late', '开始时间不能超过 8 天') });
      return;
    }
    this.busy = true;
    try {
      // L3 信令经 TDLibService 37a 类型化封装 (td_api.h:44456), 不走裸 send;
      // title 空串 = 使用聊天标题, isRtmpStream=false 普通语音聊天/直播 (RTMP 归 37e)
      const res: Record<string, Object> = await TDLibService.getInstance().createVideoChat(
        this.chatId, '', startS, false);
      this.groupCallId = (res['id'] as number) ?? 0;
      if (this.groupCallId <= 0) {
        // 载荷缺失兜底: createVideoChat 成功响应未带 id (异常载荷) → 视作失败,
        // 不进已定时态 (否则 confirmDone 回调携带 0, 宿主无法定位通话)
        const msg: string = rs('gcs_retry_later', '请稍后重试');
        this.getUIContext().getPromptAction().showToast({ message: rs('gcs_schedule_failed', `定时${this.kindLabel()}失败：${msg}`, this.kindLabel(), msg) });
        return;
      }
      if (this.notifyMembers && this.groupCallId !== 0) {
        // 将通知成员: 仅对已创建的定时视频聊天可设, 必须在 createVideoChat 之后 (td_api.h:63613);
        // 同走 37a 类型化封装
        await TDLibService.getInstance().toggleVideoChatEnabledStartNotification(this.groupCallId, true);
      }
      this.createdStartMs = this.targetMs;
      this.scheduled = true;
    } catch (e) {
      // TDLib 错误 {code,message}; 错误码分类 (VOICE_MESSAGES_FORBIDDEN 等) 归 37a 信令代理
      const msg: string = String((e as Record<string, Object>)['message'] ?? rs('gcs_retry_later', '请稍后重试'));
      this.getUIContext().getPromptAction().showToast({ message: rs('gcs_schedule_failed', `定时${this.kindLabel()}失败：${msg}`, this.kindLabel(), msg) });
    } finally {
      this.busy = false;
    }
  }

  private confirmDone(): void {
    this.onScheduled(this.groupCallId, Math.floor(this.createdStartMs / 1000));
    this.onClose();
  }

  build() {
    Stack() {
      // 遮罩 (请求中禁关闭, 防回调在面板销毁后仍动作)
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor($r('app.color.pc_overlay'))
        .onClick(() => { if (!this.busy) { this.onClose(); } })

      // 卡片
      Column() {
        // ===== 头部 =====
        Row() {
          Text(rs('gcs_schedule_title', `定时${this.kindLabel()}`, this.kindLabel()))
            .fontSize(16)
            .fontWeight(FontWeight.Medium)
            .layoutWeight(1)
          Text('✕')
            .fontSize(18)
            .fontColor($r('app.color.pc_text_secondary'))
            .onClick(() => { if (!this.busy) { this.onClose(); } })
            .accessibilityText(rs('close', '关闭'))
        }
        .width('100%')
        .height(52)
        .padding({ left: 16, right: 16 })

        if (!this.scheduled) {
          // ===== 未定时: 时间选取 =====
          Column() {
            Text(rs('gcs_starts_hint', `将在所选时间开始${this.isChannel ? '直播' : '语音聊天'}，群成员可在开始前加入`, this.kindLabel()))
              .fontSize(12)
              .fontColor($r('app.color.pc_text_hint'))
              .width('84%')
              .textAlign(TextAlign.Center)

            // 预设档位
            Row({ space: 8 }) {
              ForEach(this.presets, (p: SchedulePreset, idx: number) => {
                Text(this.presetLabel(p.label))
                  .fontSize(12)
                  .fontColor(idx === this.presetIdx ? Color.White : $r('app.color.pc_text'))
                  .padding({ left: 10, right: 10, top: 6, bottom: 6 })
                  .backgroundColor(idx === this.presetIdx ? $r('app.color.pc_accent') : $r('app.color.pc_selected_bg'))
                  .borderRadius(14)
                  .onClick(() => { this.selectPreset(idx); })
              }, (p: SchedulePreset) => p.label)
              // 自定义档位 (下标 = presets.length)
              Text(rs('ring_custom', '自定义'))
                .fontSize(12)
                .fontColor(this.presetIdx === this.presets.length ? Color.White : $r('app.color.pc_text'))
                .padding({ left: 10, right: 10, top: 6, bottom: 6 })
                .backgroundColor(this.presetIdx === this.presets.length ? $r('app.color.pc_accent') : $r('app.color.pc_selected_bg'))
                .borderRadius(14)
                .onClick(() => { this.selectPreset(this.presets.length); })
            }
            .width('84%')
            .margin({ top: 16 })

            // 自定义: 日期 + 时间选择器
            // DatePicker start/end 限定可选区间 (今天 ~ 8 天后, 对齐 TDLib 上限);
            // onDateChange since 18 (替代 deprecated since 10 的 onChange; 回调参数由
            // DatePickerResult 变 Date): 取所选日 00:00 本地时间组装 pickDayMs —
            // getFullYear/getMonth/getDate 等价还原旧 onChange (year, month 0 基, day) 构造。
            // 兼容性: 项目 compatibleSdkVersion=22 ≥ 18, 兼容基线内全量设备可用 (R33 台账 §6 实证)
            if (this.presetIdx === this.presets.length) {
              Row() {
                DatePicker({
                  start: new Date(),
                  end: new Date(Date.now() + 8 * 86400000),
                  selected: new Date(this.pickDayMs + this.pickHour * 3600000 + this.pickMinute * 60000),
                })
                  .height(190)
                  .layoutWeight(3)
                  .onDateChange((d: Date) => {
                    this.pickDayMs = new Date(d.getFullYear(), d.getMonth(), d.getDate()).getTime();
                    this.targetMs = this.targetMsOf(this.presetIdx);
                  })
                TimePicker({
                  selected: new Date(this.pickDayMs + this.pickHour * 3600000 + this.pickMinute * 60000),
                })
                  .height(190)
                  .layoutWeight(2)
                  // TimePicker 无 min/max 约束, 组合时间在「定时启动」时按 TDLib 契约校验
                  .onChange((t: TimePickerResult) => {
                    this.pickHour = t.hour;
                    this.pickMinute = t.minute;
                    this.targetMs = this.targetMsOf(this.presetIdx);
                  })
              }
              .width('92%')
              .margin({ top: 8 })
            }

            // 倒计时预览 (节拍驱动; rs 单行携带 fallback 且不重复求值);
            // build 内禁局部变量 → 经方法取用 (Only UI component syntax)
            Text(rs('gcs_countdown_preview',
              `将在 ${this.countdownText()} 后开始（${this.dateTimeText()}）`,
              this.countdownText(), this.dateTimeText()))
              .fontSize(14)
              .fontColor($r('app.color.pc_accent'))
              .margin({ top: 10 })

            // 将通知成员
            Row() {
              Text(rs('gcs_notify_members', '将通知成员'))
                .fontSize(14)
                .fontColor($r('app.color.pc_text'))
                .layoutWeight(1)
              Toggle({ type: ToggleType.Switch, isOn: this.notifyMembers })
                .selectedColor($r('app.color.pc_accent'))
                .onChange((on: boolean) => { this.notifyMembers = on; })
            }
            .width('84%')
            .margin({ top: 18 })
            Text(rs('gcs_notify_members_desc', '成员将收到语音聊天开始的提醒'))
              .fontSize(11)
              .fontColor($r('app.color.pc_text_hint'))
              .width('84%')
              .textAlign(TextAlign.Start)
              .margin({ top: 2 })
          }
          .width('100%')
          .layoutWeight(1)
        } else {
          // ===== 已定时: 持续倒计时 =====
          Column() {
            Text(rs('gcs_scheduled', `${this.kindLabel()}已定时`, this.kindLabel()))
              .fontSize(16)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('app.color.pc_text'))
            Text(rs('gcs_starts_at', `${this.fmtDateTime(this.createdStartMs)} 开始`, this.fmtDateTime(this.createdStartMs)))
              .fontSize(13)
              .fontColor($r('app.color.pc_text_secondary'))
              .margin({ top: 8 })
            // 实时倒计时 (对齐 PC 定时标签 StartsWhenText: 今天/明天/日期+时间 + 相对剩余)
            Text(this.fmtCountdown(this.createdStartMs - this.nowMs))
              .fontSize(30)
              .fontWeight(FontWeight.Bold)
              .fontColor($r('app.color.pc_accent'))
              .margin({ top: 16 })
            Text(rs('gcs_starts_suffix', '后开始'))
              .fontSize(12)
              .fontColor($r('app.color.pc_text_hint'))
              .margin({ top: 2 })
            Text(this.notifyMembers ? rs('gcs_notify_on', '已开启开始提醒') : rs('gcs_notify_off', '未开启开始提醒'))
              .fontSize(11)
              .fontColor($r('app.color.pc_text_hint'))
              .margin({ top: 20 })
          }
          .width('100%')
          .layoutWeight(1)
          .justifyContent(FlexAlign.Center)
        }

        // ===== 底部按钮 =====
        Row({ space: 12 }) {
          Button(rs('cancel', '取消'))
            .layoutWeight(1)
            .height(44)
            .backgroundColor($r('app.color.pc_selected_bg'))
            .fontColor($r('app.color.pc_text'))
            .fontSize(15)
            .enabled(!this.busy)
            .onClick(() => { if (!this.busy) { this.onClose(); } })
          if (this.scheduled) {
            Button(rs('done', '完成'))
              .layoutWeight(1)
              .height(44)
              .backgroundColor($r('app.color.pc_accent'))
              .fontSize(15)
              .onClick(() => { this.confirmDone(); })
          } else {
            Button(this.busy ? rs('creating', '创建中…') : rs('gcs_schedule_btn', `定时启动${this.kindLabel()}`, this.kindLabel()))
              .layoutWeight(1)
              .height(44)
              .backgroundColor($r('app.color.pc_accent'))
              .fontSize(15)
              .enabled(!this.busy)
              .onClick(() => { this.schedule(); })
          }
        }
        .width('84%')
        .margin({ bottom: 24 })
      }
      .width('92%')
      .constraintSize({ maxWidth: 380 })
      .height('82%')
      .constraintSize({ maxHeight: 560 })
      .backgroundColor($r('app.color.pc_header'))
      .borderRadius(12)
      .shadow({ radius: 32, color: $r('app.color.pc_shadow') })
      .clip(true)
    }
    .width('100%')
    .height('100%')
  }
}

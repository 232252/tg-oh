import { TDLibService } from '@tgoh/core';
import { PCPageShell, PCSwitchRow } from '@tgoh/uicomponents';

/**
 * 离线消息设置面板 (R54 F03: Business 设置 UI B 之一)
 *
 * 语义: Telegram Business「离线消息」— 账号离线时向发来新消息的人自动回复
 * (官方客户端在 Away messages 内以 "Only when offline" 开关呈现)。
 *
 * TDLib 映射 (重要): 本版 TDLib 无独立 businessOfflineMessages 域 (官方已废弃,
 * 2024 年 Business 发布后客户端未保留独立开关), 离线消息 = businessAwayMessageSettings
 * 的 offline_only=true 形态 (td_api.tl:906 @offline_only "仅当账号最近 10 分钟未在线时
 * 发送"; td_api.h:2423)。因此本面板与 BusinessPanel (R54 F02) 的「自动回复」共用
 * 同一服务端字段 away_message_settings — 两侧保存为 last-write-wins, 交互互斥。
 *
 * TDLib 链路 (L3 直连, 无引擎改动):
 * - 读: TDLibService.readMyBusinessInfo → businessInfo.away_message_settings
 *   (tl:974/906) + 快捷回复消息文本 (getQuickReplyShortcutMessages tl:12421)
 * - 写: TDLibService.setBusinessAwaySettings(shortcutId, recipients, schedule,
 *   offlineOnly) (tl:14671 / td_api.h:59338), 消息文本经固定名快捷回复
 *   (addQuickReplyShortcutMessage tl:12433 / editQuickReplyMessage tl:12463),
 *   复用 TDLibService.resolveQuickReplyShortcut (tl:12408/10525)
 *
 * 降级说明 (R54 F03):
 * - 消息仅支持纯文本 (inputMessageText); 既有非文本消息读回为空串, 编辑时以新文本覆盖
 * - chat_ids/excluded_chat_ids 显式会话名单与 exclude_selected 不暴露 (v1 仅 4 类接收人勾选)
 * - 非订阅用户 set* 被 TDLib 拒绝 (403), 保存 toast 展示原始错误
 */
@ComponentV2
export struct BusinessOfflinePanel {
  /** i18n: 按资源名取文案 (entry 资源库 base 中文/en_US 英文; 缺失回退中文字面量) */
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

  /** 面板存活守卫 (异步回写前复查, R53 统一范式) */
  private disposed: boolean = false;

  @Local loaded: boolean = false;
  @Local loading: boolean = false;
  @Local busy: boolean = false;

  @Local offlineEnabled: boolean = false;
  @Local msgText: string = '';
  /** 接收人勾选组 (4 类; ArkTS 对象字面量类型约束: 独立 interface) */
  @Local recip: RecipientFlags = { contacts: false, nonContacts: false, existingChats: false, newChats: false };
  /** 时段: 'always' | 'outside' | 'custom' (businessAwayMessageSchedule* 三子类, tl:877-885) */
  @Local schedule: string = 'always';
  /** 仅离线时发送 (本面板核心语义, 恒 true 提交; 开关保留供用户显式确认) */
  @Local offlineOnly: boolean = true;
  /** 自定义时段起止 (Unix 秒) */
  @Local startTs: number = 0;
  @Local endTs: number = 0;

  // 快捷回复缓存 (保存时复用, 避免每次新建; 固定名 'Offline message' 与 F02 面板
  // 'Away message' 区分, 防跨面板误编辑对方快捷回复)
  private shortcutId: number = 0;
  private msgId: number = 0;
  private originalText: string = '';
  private static readonly SC_NAME: string = 'Offline message';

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
        const a = biz['away_message_settings'] as Record<string, Object> | undefined;
        if (a !== undefined && a !== null) {
          this.offlineEnabled = true;
          this.offlineOnly = ((a['offline_only'] as boolean) ?? false) === true;
          this.shortcutId = (a['shortcut_id'] as number) ?? 0;
          const sc = a['schedule'] as Record<string, Object> | undefined;
          if (sc !== undefined && sc !== null) {
            const st: string = sc['@type'] as string;
            if (st === 'businessAwayMessageScheduleOutsideOfOpeningHours') {
              this.schedule = 'outside';
            } else if (st === 'businessAwayMessageScheduleCustom') {
              this.schedule = 'custom';
              this.startTs = (sc['start_date'] as number) ?? 0;
              this.endTs = (sc['end_date'] as number) ?? 0;
            } else {
              this.schedule = 'always';
            }
          }
          const ar = a['recipients'] as Record<string, Object> | undefined;
          if (ar !== undefined && ar !== null) {
            this.recip = {
              contacts: ((ar['select_contacts'] as boolean) ?? false) === true,
              nonContacts: ((ar['select_non_contacts'] as boolean) ?? false) === true,
              existingChats: ((ar['select_existing_chats'] as boolean) ?? false) === true,
              newChats: ((ar['select_new_chats'] as boolean) ?? false) === true,
            };
          }
        }
      }
      if (this.shortcutId > 0) {
        const msgs = await svc.getQuickReplyShortcutMessages(this.shortcutId);
        if (msgs.length > 0) {
          this.msgId = (msgs[0]['id'] as number) ?? 0;
          this.msgText = svc.quickReplyTextOf(msgs[0]);
          this.originalText = this.msgText;
        }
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

  private hasRecipients(): boolean {
    return this.recip.contacts || this.recip.nonContacts || this.recip.existingChats || this.recip.newChats;
  }

  private async save(): Promise<void> {
    if (!this.loaded || this.busy) return;
    if (this.offlineEnabled) {
      if (this.msgText.trim().length === 0) {
        this.getUIContext().getPromptAction().showToast(
          { message: this.rs('business_msg_required', '请输入消息内容') });
        return;
      }
      if (!this.hasRecipients()) {
        this.getUIContext().getPromptAction().showToast(
          { message: this.rs('business_recip_required', '请至少选择一类接收人') });
        return;
      }
      if (this.schedule === 'custom' && this.endTs <= this.startTs) {
        this.getUIContext().getPromptAction().showToast(
          { message: this.rs('business_sched_invalid', '自定义时段结束时间须晚于开始时间') });
        return;
      }
    }
    this.busy = true;
    try {
      const svc = TDLibService.getInstance();
      if (!this.offlineEnabled) {
        // shortcut_id<=0 → 载荷 null 禁用 (官方注释 "pass null to disable", tl:14671)
        await svc.setBusinessAwaySettings(0, null, null, false);
      } else {
        const text: string = this.msgText.trim();
        let sid: number = this.shortcutId;
        let mid: number = this.msgId;
        let orig: string = this.originalText;
        if (sid <= 0) {
          const existing = await svc.resolveQuickReplyShortcut(BusinessOfflinePanel.SC_NAME);
          if (existing !== undefined) {
            sid = (existing['id'] as number) ?? 0;
            const fm = existing['first_message'] as Record<string, Object> | undefined;
            if (fm !== undefined && fm !== null) {
              mid = (fm['id'] as number) ?? 0;
              orig = svc.quickReplyTextOf(fm);
            }
          }
        }
        if (sid <= 0) {
          const created = await svc.addQuickReplyShortcutMessage(BusinessOfflinePanel.SC_NAME, text);
          sid = (created['id'] as number) ?? 0;
          const fm = created['first_message'] as Record<string, Object> | undefined;
          mid = fm !== undefined && fm !== null ? ((fm['id'] as number) ?? 0) : 0;
        } else {
          if (mid <= 0) {
            const msgs = await svc.getQuickReplyShortcutMessages(sid);
            if (msgs.length > 0) {
              mid = (msgs[0]['id'] as number) ?? 0;
              orig = svc.quickReplyTextOf(msgs[0]);
            }
          }
          if (mid > 0 && text !== orig) {
            await svc.editQuickReplyMessage(sid, mid, text);
          }
        }
        this.shortcutId = sid;
        this.msgId = mid;
        this.originalText = text;
        const recipients = svc.buildBusinessRecipients(
          this.recip.existingChats, this.recip.newChats, this.recip.contacts, this.recip.nonContacts);
        const schedule = svc.buildBusinessAwaySchedule(this.schedule, this.startTs, this.endTs);
        // offline_only 取开关状态 (本面板核心语义为离线才发, 开关默认 true 供用户显式确认)
        await svc.setBusinessAwaySettings(sid, recipients, schedule, this.offlineOnly);
      }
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

  /** Unix 秒 → YYYY-MM-DD (本地时区; 自定义时段按天粒度) */
  private fmtDate(ts: number): string {
    if (ts <= 0) return this.rs('business_date_unspecified', '未设置');
    const d = new Date(ts * 1000);
    const y: number = d.getFullYear();
    const m: number = d.getMonth() + 1;
    const day: number = d.getDate();
    return `${y}-${m < 10 ? '0' + m : m}-${day < 10 ? '0' + day : day}`;
  }

  /** 自定义时段日期选择 (起始/结束共用; 结束须晚于开始, 校验在 save)
   *  鸿蒙 API: UIContext.showDatePickerDialog — 系统日期选择弹窗 (官方语义):
   *  结果经 onDateAccept 回调返回选中 Date (无 Promise 形态, 取消走 onCancel) */
  private pickDate(isStart: boolean): void {
    const now = new Date();
    const base: number = isStart ? this.startTs : this.endTs;
    const selected: Date = base > 0 ? new Date(base * 1000) : now;
    this.getUIContext().showDatePickerDialog({
      start: new Date(now.getTime() - 365 * 86400 * 1000),
      end: new Date(now.getTime() + 365 * 86400 * 1000),
      selected: selected,
      onDateAccept: (date: Date) => {
        const ts: number = Math.floor(date.getTime() / 1000);
        if (isStart) {
          this.startTs = ts;
        } else {
          this.endTs = ts;
        }
      }
    });
  }

  /** 手绘复选框行 (项目无 Checkbox 组件先例, 16x16 圆角方框 + ✓; BusinessPanel 同款) */
  @Builder
  RecipRow(label: string, isOn: boolean, onToggle: (v: boolean) => void) {
    Row() {
      Stack() {
        if (isOn) {
          Text('✓')
            .fontSize(11)
            .fontColor(Color.White)
        }
      }
      .width(16)
      .height(16)
      .borderRadius(4)
      .backgroundColor(isOn ? $r('app.color.pc_accent') : Color.Transparent)
      .border({ width: 1.5, color: isOn ? $r('app.color.pc_accent') : $r('app.color.pc_text_hint') })
      Text(label)
        .fontSize(14)
        .fontColor($r('app.color.pc_text'))
        .margin({ left: 10 })
    }
    .width('100%')
    .height(40)
    .padding({ left: 20, right: 20 })
    .onClick(() => { onToggle(!isOn); })
  }

  /** 单选行 (时段选择; 手绘 radio: 外圈 + 选中内点; BusinessPanel 同款) */
  @Builder
  ScheduleRow(label: string, desc: string, selected: boolean, onSelect: () => void) {
    Row() {
      Stack() {
        if (selected) {
          Circle()
            .width(8)
            .height(8)
            .fill($r('app.color.pc_accent'))
        }
      }
      .width(16)
      .height(16)
      .borderRadius(8)
      .border({ width: 1.5, color: selected ? $r('app.color.pc_accent') : $r('app.color.pc_text_hint') })
      Column() {
        Text(label)
          .fontSize(14)
          .fontColor($r('app.color.pc_text'))
          .width('100%')
        if (desc.length > 0) {
          Text(desc)
            .fontSize(11)
            .fontColor($r('app.color.pc_text_hint'))
            .margin({ top: 2 })
            .width('100%')
        }
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)
      .margin({ left: 10 })
    }
    .width('100%')
    .height(desc.length > 0 ? 52 : 40)
    .padding({ left: 20, right: 20 })
    .onClick(() => { onSelect(); })
  }

  build() {
    Column() {
      PCPageShell({
        mode: 'back',
        title: this.rs('business_offline', '离线消息'),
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
            icon: '🌙',
            label: this.rs('business_offline_on', '离线时自动回复'),
            desc: this.rs('business_offline_on_desc', '不在线时向发来新消息的人发送自动回复'),
            isOn: this.offlineEnabled,
            onChange: (v: boolean) => { this.offlineEnabled = v; }
          })

          if (this.offlineEnabled) {
            PCSwitchRow({
              icon: '',
              label: this.rs('business_offline_only', '仅当账号离线时'),
              desc: this.rs('business_offline_only_desc', '最近 10 分钟未在线才发送自动回复'),
              isOn: this.offlineOnly,
              onChange: (v: boolean) => { this.offlineOnly = v; }
            })

            // ===== 接收人 =====
            Text(this.rs('business_recipients', '发送给'))
              .fontSize(12)
              .fontColor($r('app.color.pc_text_secondary'))
              .width('100%')
              .padding({ left: 20, right: 20, top: 10, bottom: 4 })
            this.RecipRow(this.rs('business_recip_contacts', '联系人'), this.recip.contacts,
              (v: boolean) => { this.recip = { contacts: v, nonContacts: this.recip.nonContacts, existingChats: this.recip.existingChats, newChats: this.recip.newChats }; })
            this.RecipRow(this.rs('business_recip_non_contacts', '非联系人'), this.recip.nonContacts,
              (v: boolean) => { this.recip = { contacts: this.recip.contacts, nonContacts: v, existingChats: this.recip.existingChats, newChats: this.recip.newChats }; })
            this.RecipRow(this.rs('business_recip_existing', '所有既有会话'), this.recip.existingChats,
              (v: boolean) => { this.recip = { contacts: this.recip.contacts, nonContacts: this.recip.nonContacts, existingChats: v, newChats: this.recip.newChats }; })
            this.RecipRow(this.rs('business_recip_new', '所有新会话'), this.recip.newChats,
              (v: boolean) => { this.recip = { contacts: this.recip.contacts, nonContacts: this.recip.nonContacts, existingChats: this.recip.existingChats, newChats: v }; })

            // ===== 时段 =====
            Text(this.rs('business_schedule', '回复时间'))
              .fontSize(12)
              .fontColor($r('app.color.pc_text_secondary'))
              .width('100%')
              .padding({ left: 20, right: 20, top: 10, bottom: 4 })
            this.ScheduleRow(this.rs('business_sched_always', '始终回复'), '', this.schedule === 'always',
              () => { this.schedule = 'always'; })
            this.ScheduleRow(this.rs('business_sched_outside', '仅非营业时间'),
              this.rs('business_sched_outside_desc', '需在商业位置中设置工作时间'),
              this.schedule === 'outside', () => { this.schedule = 'outside'; })
            this.ScheduleRow(this.rs('business_sched_custom', '自定义时间段'), '', this.schedule === 'custom',
              () => {
                if (this.schedule !== 'custom') {
                  const now: number = Math.floor(Date.now() / 1000);
                  this.startTs = now;
                  this.endTs = now + 7 * 86400;
                }
                this.schedule = 'custom';
              })
            if (this.schedule === 'custom') {
              // 日期行: 点击弹系统日期选择器 (showDatePickerDialog, 见 pickDate)
              Row() {
                Text(this.rs('business_sched_start', '开始日期')).fontSize(14).fontColor($r('app.color.pc_text'))
                Blank()
                Text(this.fmtDate(this.startTs)).fontSize(14).fontColor($r('app.color.pc_accent'))
              }
              .width('100%').height(40).padding({ left: 20, right: 20 })
              .onClick(() => { this.pickDate(true); })
              Row() {
                Text(this.rs('business_sched_end', '结束日期')).fontSize(14).fontColor($r('app.color.pc_text'))
                Blank()
                Text(this.fmtDate(this.endTs)).fontSize(14).fontColor($r('app.color.pc_accent'))
              }
              .width('100%').height(40).padding({ left: 20, right: 20 })
              .onClick(() => { this.pickDate(false); })
            }

            // ===== 消息内容 =====
            Text(this.rs('business_message', '消息内容'))
              .fontSize(12)
              .fontColor($r('app.color.pc_text_secondary'))
              .width('100%')
              .padding({ left: 20, right: 20, top: 10, bottom: 4 })
            TextArea({ placeholder: this.rs('business_message_ph', '输入消息内容…'), text: this.msgText })
              .height(96)
              .fontSize(14)
              .borderRadius(8)
              .backgroundColor($r('app.color.pc_input_bg'))
              .margin({ left: 20, right: 20 })
              .onChange((v: string) => { this.msgText = v; })

            // 与「自动回复」共用设置的提示 (last-write-wins 语义)
            Text(this.rs('business_offline_shared_hint', '与「自动回复」共用同一服务端设置，后保存者生效'))
              .fontSize(11)
              .fontColor($r('app.color.pc_text_hint'))
              .width('100%')
              .padding({ left: 20, right: 20, top: 8 })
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

/** 接收人勾选组 (ArkTS 对象字面量类型约束: 独立 interface) */
interface RecipientFlags {
  contacts: boolean;
  nonContacts: boolean;
  existingChats: boolean;
  newChats: boolean;
}

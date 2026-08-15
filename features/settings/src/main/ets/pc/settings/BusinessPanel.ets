import { TDLibService } from '@tgoh/core';
import { PCPageShell, PCSwitchRow, PCRow } from '@tgoh/uicomponents';
// R54 F03 + R55 fix-19: Business 设置 UI B 子面板 (工作时间/商业位置/离线消息/连接 Bot/快捷回复) —
// 由下方 subPage 路由挂载 (独立文件, 与 F02 问候语/自动回复表单并存)
import { BusinessHoursPanel } from './BusinessHoursPanel';
import { BusinessLocationPanel } from './BusinessLocationPanel';
import { BusinessOfflinePanel } from './BusinessOfflinePanel';
import { BusinessBotPanel } from './BusinessBotPanel';
import { BusinessQuickRepliesPanel } from './BusinessQuickRepliesPanel';

/**
 * 商业账户设置面板 (R54 F02 遗留销项: R53 41-harmony-capability.md:95 [P2] "Business 5 项全缺")
 *
 * 本面板覆盖问候语/自动回复 2 项 (F02), 并经 subPage 路由挂载 F03 的 5 项:
 * 工作时间 (BusinessHoursPanel) / 商业位置 (BusinessLocationPanel) /
 * 离线消息 (BusinessOfflinePanel) / 连接 Bot (BusinessBotPanel) /
 * 快捷回复 (BusinessQuickRepliesPanel, R55 fix-19)。
 *
 * TDLib 链路 (L3 直连, 无引擎改动):
 * - 读: getUserFullInfo → userFullInfo.business_info (tl:2450/974) → greeting/away_message_settings
 *   → shortcut_id 指 quick reply shortcut, 消息文本经 loadQuickReplyShortcutMessages (tl:12421)
 *   + updateQuickReplyShortcutMessages 事件回读 (TDLibService.getQuickReplyShortcutMessages)
 * - 写: setBusinessGreetingMessageSettings (tl:14668) / setBusinessAwayMessageSettings (tl:14671);
 *   文本经 quick reply shortcut 管理 (addQuickReplyShortcutMessage tl:12433 / editQuickReplyMessage tl:12463),
 *   固定 shortcut 名称复用, 避免每次保存新建 (quick_reply_shortcut_count_max 上限)
 * - 需 Telegram Business 订阅: 非订阅用户 set* 被 TDLib 拒绝 (403), 保存 toast 展示错误
 *
 * 降级说明 (R54 F02):
 * - 消息仅支持纯文本 (inputMessageText); 既有非文本消息 (媒体/清单) 读回为空串, 编辑时以新文本覆盖
 * - chat_ids/excluded_chat_ids 显式会话名单与 exclude_selected 不暴露 (v1 UI 仅 4 类接收人勾选)
 * - 工作时间未设置时 "非营业时间" 档位恒不触发 (TDLib 侧语义, 本面板不拦截)
 * - 关闭问候语/自动回复不删除其快捷回复 (跨档位/跨设备可能复用, 避免误删)
 * - 引用校验 (R55 fix-52): 快捷回复被删除后 TDLib 不校验引用, shortcut_id 悬空使
 *   问候语/自动回复失效 — 加载时经 getQuickReplyShortcuts 核对并标记 broken (卡片内
 *   提示条 + 重置), 保存时对未重置的 broken 清零缓存走新建分支自动重建
 */

/** 接收人勾选组 (ArkTS 对象字面量类型约束: 独立 interface) */
interface RecipientFlags {
  contacts: boolean;
  nonContacts: boolean;
  existingChats: boolean;
  newChats: boolean;
}

@ComponentV2
export struct BusinessPanel {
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

  // ===== 面板生命周期 =====
  /** 服务端状态加载完成 (加载失败保持 false → 保存按钮禁用, 防用默认值误覆盖服务端设置) */
  @Local loaded: boolean = false;
  @Local loading: boolean = false;
  /** 保存请求进行中 (防连点) */
  @Local busy: boolean = false;

  // ===== R54 F03 + R55 fix-19: Business 设置 UI B 子面板路由 (工作时间/商业位置/离线消息/连接 Bot/快捷回复) =====
  /** ''=本页 (问候语/自动回复表单) | hours | location | offline | bot | quick_replies */
  @Local subPage: string = '';

  // ===== 问候语 (greeting) 表单状态 =====
  @Local greetingEnabled: boolean = false;
  @Local greetingRecip: RecipientFlags = { contacts: false, nonContacts: false, existingChats: false, newChats: false };
  /** 非活跃天数 (TDLib 官方限定 7/14/21/28, tl:912) */
  @Local greetingDays: number = 7;
  @Local greetingText: string = '';

  // ===== 自动回复 (away) 表单状态 =====
  @Local awayEnabled: boolean = false;
  @Local awayRecip: RecipientFlags = { contacts: false, nonContacts: false, existingChats: false, newChats: false };
  /** 时段: 'always' | 'outside' | 'custom' (businessAwayMessageSchedule* 三子类, tl:877-885) */
  @Local awaySchedule: string = 'always';
  /** 仅当账号最近 10 分钟未在线时发送 (tl:906 @offline_only) */
  @Local awayOfflineOnly: boolean = false;
  /** 自定义时段起止 (Unix 秒) */
  @Local awayStartTs: number = 0;
  @Local awayEndTs: number = 0;
  @Local awayText: string = '';

  // ===== 引用有效性 (R55 fix-52) =====
  /** true = 问候语引用的快捷回复已被删除 (shortcut_id 悬空, TDLib 不校验引用), 卡片内提示可重置 */
  @Local greetingBroken: boolean = false;
  /** true = 自动回复引用的快捷回复已被删除 (shortcut_id 悬空) */
  @Local awayBroken: boolean = false;

  // ===== 快捷回复缓存 (保存时复用, 避免每次新建) =====
  private greetingShortcutId: number = 0;
  private greetingMsgId: number = 0;
  private greetingOriginalText: string = '';
  private awayShortcutId: number = 0;
  private awayMsgId: number = 0;
  private awayOriginalText: string = '';

  /** 固定快捷回复名称 (1-32 字符; 与 tdesktop 默认命名语义对齐) */
  private static readonly GREETING_SC_NAME: string = 'Greeting message';
  private static readonly AWAY_SC_NAME: string = 'Away message';

  aboutToAppear(): void {
    this.load();
  }

  /** 读服务端当前设置 (getUserFullInfo → business_info) + 两表单消息文本 */
  private async load(): Promise<void> {
    if (this.loading) return;
    this.loading = true;
    try {
      const svc = TDLibService.getInstance();
      const me = await svc.getMe();
      const myId: number = (me['id'] as number) ?? 0;
      if (myId <= 0) return;
      const full = await svc.getFullUser(myId);
      const biz = full['business_info'] as Record<string, Object> | undefined;
      const g = biz !== undefined && biz !== null
        ? biz['greeting_message_settings'] as Record<string, Object> | undefined : undefined;
      if (g !== undefined && g !== null) {
        this.greetingEnabled = true;
        this.greetingDays = (g['inactivity_days'] as number) ?? 7;
        this.greetingShortcutId = (g['shortcut_id'] as number) ?? 0;
        const gr = g['recipients'] as Record<string, Object> | undefined;
        if (gr !== undefined && gr !== null) {
          this.greetingRecip = this.recipFromJson(gr);
        }
      }
      const a = biz !== undefined && biz !== null
        ? biz['away_message_settings'] as Record<string, Object> | undefined : undefined;
      if (a !== undefined && a !== null) {
        this.awayEnabled = true;
        this.awayOfflineOnly = ((a['offline_only'] as boolean) ?? false) === true;
        this.awayShortcutId = (a['shortcut_id'] as number) ?? 0;
        const sc = a['schedule'] as Record<string, Object> | undefined;
        if (sc !== undefined && sc !== null) {
          const st: string = sc['@type'] as string;
          if (st === 'businessAwayMessageScheduleOutsideOfOpeningHours') {
            this.awaySchedule = 'outside';
          } else if (st === 'businessAwayMessageScheduleCustom') {
            this.awaySchedule = 'custom';
            this.awayStartTs = (sc['start_date'] as number) ?? 0;
            this.awayEndTs = (sc['end_date'] as number) ?? 0;
          } else {
            this.awaySchedule = 'always';
          }
        }
        const ar = a['recipients'] as Record<string, Object> | undefined;
        if (ar !== undefined && ar !== null) {
          this.awayRecip = this.recipFromJson(ar);
        }
      }
      // R55 fix-52: 校验 shortcut_id 有效性 — 快捷回复被删除后 TDLib 不校验引用,
      // greeting/away_message_settings.shortcut_id 悬空 (问候语/自动回复失效)。
      // getQuickReplyShortcuts (tl:12408 load + updateQuickReplyShortcut tl:10525
      // 事件聚合, TDLibService 既有封装) 返回 {id,name,...} 载荷列表核对;
      // 悬空 → 标记 broken (UI 提示条 + 重置), 保存时兜底清零重建。
      // 边界: 封装 5s 超时按已收集返回, 网络异常时可能返回空列表导致误判 —
      // 误判仅表现为多一条可手动消除的提示条, 不阻塞加载与保存
      if (this.greetingShortcutId > 0 || this.awayShortcutId > 0) {
        const shortcuts = await svc.getQuickReplyShortcuts();
        const shortcutIds: number[] = [];
        for (const sc of shortcuts) {
          const sid: number = (sc['id'] as number) ?? 0;
          if (sid > 0) shortcutIds.push(sid);
        }
        if (this.greetingShortcutId > 0 && shortcutIds.indexOf(this.greetingShortcutId) < 0) {
          this.greetingBroken = true;
        }
        if (this.awayShortcutId > 0 && shortcutIds.indexOf(this.awayShortcutId) < 0) {
          this.awayBroken = true;
        }
        if (this.greetingBroken || this.awayBroken) {
          this.getUIContext().getPromptAction().showToast(
            { message: this.rs('business_shortcut_broken', '问候语/自动回复引用的快捷回复已被删除，相关功能将失效') });
        }
      }
      // 消息文本回读 (shortcut_id 已知; 文本加载失败 → loaded 保持 false 禁保存,
      // 防用空文本误覆盖服务端既有消息; 悬空引用跳过 — 服务端已无该快捷回复)
      if (this.greetingShortcutId > 0 && !this.greetingBroken) {
        const msgs = await svc.getQuickReplyShortcutMessages(this.greetingShortcutId);
        if (msgs.length > 0) {
          this.greetingMsgId = (msgs[0]['id'] as number) ?? 0;
          this.greetingText = svc.quickReplyTextOf(msgs[0]);
          this.greetingOriginalText = this.greetingText;
        }
      }
      if (this.awayShortcutId > 0 && !this.awayBroken) {
        const msgs = await svc.getQuickReplyShortcutMessages(this.awayShortcutId);
        if (msgs.length > 0) {
          this.awayMsgId = (msgs[0]['id'] as number) ?? 0;
          this.awayText = svc.quickReplyTextOf(msgs[0]);
          this.awayOriginalText = this.awayText;
        }
      }
      this.loaded = true;
    } catch (e) {
      // 加载失败: 保持 loaded=false (保存按钮禁用, 不误覆盖), toast 提示可重开面板重试
      this.getUIContext().getPromptAction().showToast({ message: this.rs('business_load_failed', '商业账户设置加载失败，请重试') });
    } finally {
      this.loading = false;
    }
  }

  /** businessRecipients JSON → 勾选组 (缺省字段按 false 处理, TDLib JSON 缺省 Bool 解析为 false) */
  private recipFromJson(r: Record<string, Object>): RecipientFlags {
    return {
      contacts: ((r['select_contacts'] as boolean) ?? false) === true,
      nonContacts: ((r['select_non_contacts'] as boolean) ?? false) === true,
      existingChats: ((r['select_existing_chats'] as boolean) ?? false) === true,
      newChats: ((r['select_new_chats'] as boolean) ?? false) === true,
    };
  }

  /** 任一类接收人被勾选 */
  private hasRecipients(r: RecipientFlags): boolean {
    return r.contacts || r.nonContacts || r.existingChats || r.newChats;
  }

  // ==================== 保存 ====================

  private async save(): Promise<void> {
    if (!this.loaded || this.busy) return;
    // 表单校验 (任一节非法则整体中止, 不产生半保存状态)
    if (this.greetingEnabled) {
      if (this.greetingText.trim().length === 0) {
        this.getUIContext().getPromptAction().showToast({ message: this.rs('business_msg_required', '请输入消息内容') });
        return;
      }
      if (!this.hasRecipients(this.greetingRecip)) {
        this.getUIContext().getPromptAction().showToast({ message: this.rs('business_recip_required', '请至少选择一类接收人') });
        return;
      }
    }
    if (this.awayEnabled) {
      if (this.awayText.trim().length === 0) {
        this.getUIContext().getPromptAction().showToast({ message: this.rs('business_msg_required', '请输入消息内容') });
        return;
      }
      if (!this.hasRecipients(this.awayRecip)) {
        this.getUIContext().getPromptAction().showToast({ message: this.rs('business_recip_required', '请至少选择一类接收人') });
        return;
      }
      if (this.awaySchedule === 'custom' && this.awayEndTs <= this.awayStartTs) {
        this.getUIContext().getPromptAction().showToast({ message: this.rs('business_sched_invalid', '自定义时段结束时间须晚于开始时间') });
        return;
      }
    }
    // R55 fix-52: 保存时校验 shortcut_id 引用 — 加载标记的悬空引用若未在卡片内重置,
    // 清零本地缓存走新建分支 (resolveQuickReplyShortcut 按固定名称复用/新建),
    // 避免保存后引用仍悬空 (编辑分支对悬空 id 拉不到消息, set* 照旧写入无效引用)
    if (this.greetingBroken) {
      this.greetingShortcutId = 0;
      this.greetingMsgId = 0;
      this.greetingOriginalText = '';
      this.greetingBroken = false;
    }
    if (this.awayBroken) {
      this.awayShortcutId = 0;
      this.awayMsgId = 0;
      this.awayOriginalText = '';
      this.awayBroken = false;
    }
    this.busy = true;
    try {
      await this.saveGreeting();
      await this.saveAway();
      this.getUIContext().getPromptAction().showToast({ message: this.rs('business_saved', '商业账户设置已保存') });
      this.onClose();
    } catch (e) {
      // 非订阅 403 / 网络失败等: 展示 TDLib 原始错误便于诊断 (friendlyError 未覆盖 Business 域)
      this.getUIContext().getPromptAction().showToast({ message: this.rs('business_save_failed', '保存失败: ') + JSON.stringify(e) });
    } finally {
      this.busy = false;
    }
  }

  /** 保存问候语: 关闭 → set(0); 开启 → 复用/新建快捷回复 + 编辑文本 + set 设置 */
  private async saveGreeting(): Promise<void> {
    const svc = TDLibService.getInstance();
    if (!this.greetingEnabled) {
      // shortcut_id<=0 → 载荷 null 禁用 (官方注释 "pass null to disable the greeting message", tl:14668)
      await svc.setBusinessGreetingSettings(0, null, 7);
      return;
    }
    const text: string = this.greetingText.trim();
    let shortcutId: number = this.greetingShortcutId;
    let firstMsgId: number = this.greetingMsgId;
    let originalText: string = this.greetingOriginalText;
    if (shortcutId <= 0) {
      // 固定名称复用既有快捷回复 (跨设备创建的同名快捷回复同样命中)
      const existing = await svc.resolveQuickReplyShortcut(BusinessPanel.GREETING_SC_NAME);
      if (existing !== undefined) {
        shortcutId = (existing['id'] as number) ?? 0;
        const fm = existing['first_message'] as Record<string, Object> | undefined;
        if (fm !== undefined && fm !== null) {
          firstMsgId = (fm['id'] as number) ?? 0;
          originalText = svc.quickReplyTextOf(fm);
        }
      }
    }
    if (shortcutId <= 0) {
      const created = await svc.addQuickReplyShortcutMessage(BusinessPanel.GREETING_SC_NAME, text);
      shortcutId = (created['id'] as number) ?? 0;
      const fm = created['first_message'] as Record<string, Object> | undefined;
      firstMsgId = fm !== undefined && fm !== null ? ((fm['id'] as number) ?? 0) : 0;
    } else {
      // 文本加载失败兜底: 编辑前重拉一次 (防 firstMsgId=0 误编辑)
      if (firstMsgId <= 0) {
        const msgs = await svc.getQuickReplyShortcutMessages(shortcutId);
        if (msgs.length > 0) {
          firstMsgId = (msgs[0]['id'] as number) ?? 0;
          originalText = svc.quickReplyTextOf(msgs[0]);
        }
      }
      if (firstMsgId > 0 && text !== originalText) {
        await svc.editQuickReplyMessage(shortcutId, firstMsgId, text);
      }
    }
    this.greetingShortcutId = shortcutId;
    this.greetingMsgId = firstMsgId;
    this.greetingOriginalText = text;
    // 服务端可能返回旧版非 7/14/21/28 的 inactivity_days → 夹取到官方限定集合, 防 set 被拒
    let days: number = this.greetingDays;
    if (days !== 7 && days !== 14 && days !== 21 && days !== 28) days = 7;
    const recipients = svc.buildBusinessRecipients(this.greetingRecip.existingChats, this.greetingRecip.newChats,
      this.greetingRecip.contacts, this.greetingRecip.nonContacts);
    await svc.setBusinessGreetingSettings(shortcutId, recipients, days);
  }

  /** 保存自动回复: 关闭 → set(0); 开启 → 复用/新建快捷回复 + 编辑文本 + set 设置 */
  private async saveAway(): Promise<void> {
    const svc = TDLibService.getInstance();
    if (!this.awayEnabled) {
      await svc.setBusinessAwaySettings(0, null, null, false);
      return;
    }
    const text: string = this.awayText.trim();
    let shortcutId: number = this.awayShortcutId;
    let firstMsgId: number = this.awayMsgId;
    let originalText: string = this.awayOriginalText;
    if (shortcutId <= 0) {
      const existing = await svc.resolveQuickReplyShortcut(BusinessPanel.AWAY_SC_NAME);
      if (existing !== undefined) {
        shortcutId = (existing['id'] as number) ?? 0;
        const fm = existing['first_message'] as Record<string, Object> | undefined;
        if (fm !== undefined && fm !== null) {
          firstMsgId = (fm['id'] as number) ?? 0;
          originalText = svc.quickReplyTextOf(fm);
        }
      }
    }
    if (shortcutId <= 0) {
      const created = await svc.addQuickReplyShortcutMessage(BusinessPanel.AWAY_SC_NAME, text);
      shortcutId = (created['id'] as number) ?? 0;
      const fm = created['first_message'] as Record<string, Object> | undefined;
      firstMsgId = fm !== undefined && fm !== null ? ((fm['id'] as number) ?? 0) : 0;
    } else {
      if (firstMsgId <= 0) {
        const msgs = await svc.getQuickReplyShortcutMessages(shortcutId);
        if (msgs.length > 0) {
          firstMsgId = (msgs[0]['id'] as number) ?? 0;
          originalText = svc.quickReplyTextOf(msgs[0]);
        }
      }
      if (firstMsgId > 0 && text !== originalText) {
        await svc.editQuickReplyMessage(shortcutId, firstMsgId, text);
      }
    }
    this.awayShortcutId = shortcutId;
    this.awayMsgId = firstMsgId;
    this.awayOriginalText = text;
    const recipients = svc.buildBusinessRecipients(this.awayRecip.existingChats, this.awayRecip.newChats,
      this.awayRecip.contacts, this.awayRecip.nonContacts);
    const schedule = svc.buildBusinessAwaySchedule(this.awaySchedule, this.awayStartTs, this.awayEndTs);
    await svc.setBusinessAwaySettings(shortcutId, recipients, schedule, this.awayOfflineOnly);
  }

  // ==================== 工具 ====================

  // R55 fix-52: 重置悬空引用 — 清零本地 shortcut 缓存 (问候语/自动回复文本保留在表单),
  // 保存时走 resolveQuickReplyShortcut 固定名称复用/新建分支自动重建, 功能恢复
  private resetGreetingBroken(): void {
    this.greetingShortcutId = 0;
    this.greetingMsgId = 0;
    this.greetingOriginalText = '';
    this.greetingBroken = false;
    this.getUIContext().getPromptAction().showToast(
      { message: this.rs('business_shortcut_reset_done', '已重置引用，保存后将重新生效') });
  }

  private resetAwayBroken(): void {
    this.awayShortcutId = 0;
    this.awayMsgId = 0;
    this.awayOriginalText = '';
    this.awayBroken = false;
    this.getUIContext().getPromptAction().showToast(
      { message: this.rs('business_shortcut_reset_done', '已重置引用，保存后将重新生效') });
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

  /** 自定义时段日期选择 (起始/结束共用; 结束须晚于开始, 校验在 save) */
  private pickAwayDate(isStart: boolean): void {
    const now = new Date();
    const base: number = isStart ? this.awayStartTs : this.awayEndTs;
    const selected: Date = base > 0 ? new Date(base * 1000) : now;
    // 鸿蒙 API: UIContext.showDatePickerDialog — 系统日期选择弹窗 (官方语义):
    // 结果经 onDateAccept 回调返回选中 Date (无 Promise 形态, 取消走 onCancel);
    // start/end 界定可选区间 (日期选择器自身管理生命周期, 见 ForwardScheduleOptions 同款先例)
    this.getUIContext().showDatePickerDialog({
      start: new Date(now.getTime() - 365 * 86400 * 1000),
      end: new Date(now.getTime() + 365 * 86400 * 1000),
      selected: selected,
      onDateAccept: (date: Date) => {
        const ts: number = Math.floor(date.getTime() / 1000);
        if (isStart) {
          this.awayStartTs = ts;
        } else {
          this.awayEndTs = ts;
        }
      }
    });
  }

  // ==================== Builder ====================

  @Builder
  SectionTitle(title: string) {
    Text(title)
      .fontSize(12)
      .fontColor($r('app.color.pc_text_secondary'))
      .width('100%')
      .padding({ left: 20, top: 14, bottom: 4 })
  }

  /** 手绘复选框行 (项目无 Checkbox 组件先例, 16x16 圆角方框 + ✓ 与系统符号回退同思路) */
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

  /** 单选行 (时段选择; 手绘 radio: 外圈 + 选中内点) */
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

  /** 非活跃天数 chip (官方限定 7/14/21/28 天) */
  @Builder
  DayChip(days: number) {
    Text(this.rs('business_days_' + days, days + ' 天'))
      .fontSize(12)
      .fontColor(this.greetingDays === days ? $r('app.color.pc_accent') : $r('app.color.pc_text'))
      .padding({ left: 12, right: 12, top: 5, bottom: 5 })
      .borderRadius(12)
      .backgroundColor(this.greetingDays === days ? $r('app.color.pc_selected_bg') : $r('app.color.pc_input_bg'))
      .onClick(() => { this.greetingDays = days; })
  }

  build() {
    Column() {
      if (this.subPage === '') {
      PCPageShell({
        mode: 'close',
        title: this.rs('business_account', '商业账户'),
        onClose: () => { this.onClose(); },
        contentBg: $r('app.color.pc_bg')
      }) {
        Column() {
          // 订阅提示 (非订阅用户保存时 TDLib 403, 前置提示降低困惑)
          Text(this.rs('business_premium_hint', '商业账户功能需要 Telegram Business 订阅。'))
            .fontSize(11)
            .fontColor($r('app.color.pc_text_hint'))
            .width('100%')
            .padding({ left: 20, right: 20, top: 8 })

          // ===== 问候语卡 =====
          Column() {
            PCSwitchRow({
              icon: '👋',
              label: this.rs('business_greeting', '问候语'),
              desc: this.rs('business_greeting_desc', '新会话在一段时间未回复后，自动发送欢迎消息'),
              isOn: this.greetingEnabled,
              onChange: (v: boolean) => { this.greetingEnabled = v; }
            })
            if (this.greetingEnabled) {
              Divider().color($r('app.color.pc_divider'))
              // R55 fix-52: 引用悬空提示条 (快捷回复已删除; 重置 = 清零本地缓存, 保存时重建)
              if (this.greetingBroken) {
                Row() {
                  Text(this.rs('business_shortcut_broken_greeting', '引用的快捷回复已被删除，问候语将失效'))
                    .fontSize(11)
                    .fontColor($r('app.color.pc_red'))
                    .layoutWeight(1)
                  Text(this.rs('business_shortcut_reset', '重置'))
                    .fontSize(12)
                    .fontColor($r('app.color.pc_accent'))
                    .padding({ left: 8 })
                    .accessibilityText(this.rs('business_shortcut_reset', '重置'))
                    .onClick(() => { this.resetGreetingBroken(); })
                }
                .width('100%')
                .padding({ left: 20, right: 20, top: 8 })
              }
              this.SectionTitle(this.rs('business_recipients', '发送给'))
              this.RecipRow(this.rs('business_recip_contacts', '联系人'), this.greetingRecip.contacts, (v: boolean) => {
                this.greetingRecip = { contacts: v, nonContacts: this.greetingRecip.nonContacts, existingChats: this.greetingRecip.existingChats, newChats: this.greetingRecip.newChats };
              })
              this.RecipRow(this.rs('business_recip_non_contacts', '非联系人'), this.greetingRecip.nonContacts, (v: boolean) => {
                this.greetingRecip = { contacts: this.greetingRecip.contacts, nonContacts: v, existingChats: this.greetingRecip.existingChats, newChats: this.greetingRecip.newChats };
              })
              this.RecipRow(this.rs('business_recip_existing', '所有既有会话'), this.greetingRecip.existingChats, (v: boolean) => {
                this.greetingRecip = { contacts: this.greetingRecip.contacts, nonContacts: this.greetingRecip.nonContacts, existingChats: v, newChats: this.greetingRecip.newChats };
              })
              this.RecipRow(this.rs('business_recip_new', '所有新会话'), this.greetingRecip.newChats, (v: boolean) => {
                this.greetingRecip = { contacts: this.greetingRecip.contacts, nonContacts: this.greetingRecip.nonContacts, existingChats: this.greetingRecip.existingChats, newChats: v };
              })
              this.SectionTitle(this.rs('business_inactivity', '非活跃天数'))
              Row() {
                this.DayChip(7)
                this.DayChip(14)
                this.DayChip(21)
                this.DayChip(28)
              }
              .width('100%')
              .padding({ left: 20, right: 20, top: 4, bottom: 4 })
              this.SectionTitle(this.rs('business_message', '消息内容'))
              TextArea({ placeholder: this.rs('business_message_ph', '输入消息内容…'), text: this.greetingText })
                .height(88)
                .fontSize(14)
                .margin({ left: 16, right: 16 })
                .borderRadius(8)
                .backgroundColor($r('app.color.pc_input_bg'))
                .maxLength(4096)
                .onChange((v: string) => { this.greetingText = v; })
              Text(`${this.greetingText.length}/4096`)
                .fontSize(11)
                .fontColor(this.greetingText.length >= 4096 ? $r('app.color.pc_red') : $r('app.color.pc_text_hint'))
                .margin({ left: 20, top: 4 })
              Text(this.rs('business_greeting_foot', '仅对未开启自动回复的会话生效；开启自动回复后问候语不发送。'))
                .fontSize(11)
                .fontColor($r('app.color.pc_text_hint'))
                .padding({ left: 20, right: 20, top: 6, bottom: 12 })
                .width('100%')
            } else {
              // 关闭态保留展开位 (卡片高度稳定, 视觉不跳动)
              Column().height(8)
            }
          }
          .width('100%')
          .backgroundColor($r('app.color.pc_header'))
          .borderRadius(10)
          .margin({ left: 12, right: 12, top: 10 })

          // ===== 自动回复卡 =====
          Column() {
            PCSwitchRow({
              icon: '✈️',
              label: this.rs('business_away', '自动回复'),
              desc: this.rs('business_away_desc', '无法及时回复时自动发送消息'),
              isOn: this.awayEnabled,
              onChange: (v: boolean) => { this.awayEnabled = v; }
            })
            if (this.awayEnabled) {
              Divider().color($r('app.color.pc_divider'))
              // R55 fix-52: 引用悬空提示条 (自动回复同款, 见问候语卡)
              if (this.awayBroken) {
                Row() {
                  Text(this.rs('business_shortcut_broken_away', '引用的快捷回复已被删除，自动回复将失效'))
                    .fontSize(11)
                    .fontColor($r('app.color.pc_red'))
                    .layoutWeight(1)
                  Text(this.rs('business_shortcut_reset', '重置'))
                    .fontSize(12)
                    .fontColor($r('app.color.pc_accent'))
                    .padding({ left: 8 })
                    .accessibilityText(this.rs('business_shortcut_reset', '重置'))
                    .onClick(() => { this.resetAwayBroken(); })
                }
                .width('100%')
                .padding({ left: 20, right: 20, top: 8 })
              }
              this.SectionTitle(this.rs('business_recipients', '发送给'))
              this.RecipRow(this.rs('business_recip_contacts', '联系人'), this.awayRecip.contacts, (v: boolean) => {
                this.awayRecip = { contacts: v, nonContacts: this.awayRecip.nonContacts, existingChats: this.awayRecip.existingChats, newChats: this.awayRecip.newChats };
              })
              this.RecipRow(this.rs('business_recip_non_contacts', '非联系人'), this.awayRecip.nonContacts, (v: boolean) => {
                this.awayRecip = { contacts: this.awayRecip.contacts, nonContacts: v, existingChats: this.awayRecip.existingChats, newChats: this.awayRecip.newChats };
              })
              this.RecipRow(this.rs('business_recip_existing', '所有既有会话'), this.awayRecip.existingChats, (v: boolean) => {
                this.awayRecip = { contacts: this.awayRecip.contacts, nonContacts: this.awayRecip.nonContacts, existingChats: v, newChats: this.awayRecip.newChats };
              })
              this.RecipRow(this.rs('business_recip_new', '所有新会话'), this.awayRecip.newChats, (v: boolean) => {
                this.awayRecip = { contacts: this.awayRecip.contacts, nonContacts: this.awayRecip.nonContacts, existingChats: this.awayRecip.existingChats, newChats: v };
              })
              this.SectionTitle(this.rs('business_schedule', '回复时间'))
              this.ScheduleRow(this.rs('business_sched_always', '始终回复'), '', this.awaySchedule === 'always', () => { this.awaySchedule = 'always'; })
              this.ScheduleRow(this.rs('business_sched_outside', '仅非营业时间'), this.rs('business_sched_outside_desc', '需在商业位置中设置工作时间'), this.awaySchedule === 'outside', () => { this.awaySchedule = 'outside'; })
              this.ScheduleRow(this.rs('business_sched_custom', '自定义时间段'), '', this.awaySchedule === 'custom', () => {
                if (this.awaySchedule !== 'custom') {
                  // 首次进入自定义档: 预填 今天 ~ 一周后 (未设置时避免非法区间)
                  const now = Math.floor(Date.now() / 1000);
                  if (this.awayStartTs <= 0) this.awayStartTs = now;
                  if (this.awayEndTs <= 0) this.awayEndTs = now + 7 * 86400;
                }
                this.awaySchedule = 'custom';
              })
              if (this.awaySchedule === 'custom') {
                // 日期行: 点击弹系统日期选择器 (showDatePickerDialog, 见 pickAwayDate)
                Row() {
                  Text(this.rs('business_sched_start', '开始日期')).fontSize(14).fontColor($r('app.color.pc_text'))
                  Blank()
                  Text(this.fmtDate(this.awayStartTs)).fontSize(14).fontColor($r('app.color.pc_accent'))
                }
                .width('100%').height(40).padding({ left: 20, right: 20 })
                .onClick(() => { this.pickAwayDate(true); })
                Row() {
                  Text(this.rs('business_sched_end', '结束日期')).fontSize(14).fontColor($r('app.color.pc_text'))
                  Blank()
                  Text(this.fmtDate(this.awayEndTs)).fontSize(14).fontColor($r('app.color.pc_accent'))
                }
                .width('100%').height(40).padding({ left: 20, right: 20 })
                .onClick(() => { this.pickAwayDate(false); })
              }
              PCSwitchRow({
                icon: '',
                label: this.rs('business_offline_only', '仅当账号离线时'),
                desc: this.rs('business_offline_only_desc', '最近 10 分钟未在线才发送自动回复'),
                isOn: this.awayOfflineOnly,
                onChange: (v: boolean) => { this.awayOfflineOnly = v; }
              })
              this.SectionTitle(this.rs('business_message', '消息内容'))
              TextArea({ placeholder: this.rs('business_message_ph', '输入消息内容…'), text: this.awayText })
                .height(88)
                .fontSize(14)
                .margin({ left: 16, right: 16 })
                .borderRadius(8)
                .backgroundColor($r('app.color.pc_input_bg'))
                .maxLength(4096)
                .onChange((v: string) => { this.awayText = v; })
              Text(`${this.awayText.length}/4096`)
                .fontSize(11)
                .fontColor(this.awayText.length >= 4096 ? $r('app.color.pc_red') : $r('app.color.pc_text_hint'))
                .margin({ left: 20, top: 4 })
              Column().height(12)
            } else {
              Column().height(8)
            }
          }
          .width('100%')
          .backgroundColor($r('app.color.pc_header'))
          .borderRadius(10)
          .margin({ left: 12, right: 12, top: 10 })

          // ===== R54 F03 + R55 fix-19: Business 设置 UI B (工作时间/商业位置/离线消息/连接 Bot/快捷回复) =====
          // 5 项独立子面板入口 (subPage 路由; 子面板含自身读写/保存, 返回即回本页)
          Column() {
            this.SectionTitle(this.rs('business_more', '更多商业设置'))
            PCRow({
              icon: '🕐',
              label: this.rs('business_hours', '工作时间'),
              desc: this.rs('business_hours_desc', '设置每周营业时间，在资料页对外显示'),
              chevron: true,
              onRowClick: () => { this.subPage = 'hours'; }
            })
            Divider().color($r('app.color.pc_divider'))
            PCRow({
              icon: '📍',
              label: this.rs('business_location', '商业位置'),
              desc: this.rs('business_location_desc', '设置位置与地址，在资料页对外显示'),
              chevron: true,
              onRowClick: () => { this.subPage = 'location'; }
            })
            Divider().color($r('app.color.pc_divider'))
            PCRow({
              icon: '🌙',
              label: this.rs('business_offline', '离线消息'),
              desc: this.rs('business_offline_desc', '离线时自动回复新消息'),
              chevron: true,
              onRowClick: () => { this.subPage = 'offline'; }
            })
            Divider().color($r('app.color.pc_divider'))
            PCRow({
              icon: '⚡',
              label: this.rs('business_quick_replies', '快捷回复'),
              desc: this.rs('business_quick_replies_desc', '管理预置回复'),
              chevron: true,
              onRowClick: () => { this.subPage = 'quick_replies'; }
            })
            Divider().color($r('app.color.pc_divider'))
            PCRow({
              icon: '🤖',
              label: this.rs('business_bot', '连接 Bot'),
              desc: this.rs('business_bot_desc', '连接业务机器人代表账号操作'),
              chevron: true,
              onRowClick: () => { this.subPage = 'bot'; }
            })
          }
          .width('100%')
          .backgroundColor($r('app.color.pc_header'))
          .borderRadius(10)
          .margin({ left: 12, right: 12, top: 10 })

          // 保存按钮 (加载完成前禁用: 防用默认值误覆盖服务端设置)
          Button(this.rs('contact_save', '保存'))
            .width('100%')
            .height(44)
            .fontSize(15)
            .backgroundColor($r('app.color.pc_accent'))
            .enabled(this.loaded && !this.busy)
            .margin({ left: 16, right: 16, top: 20, bottom: 24 })
            .onClick(() => { this.save(); })
        }
        .width('100%')
        .padding({ top: 4, bottom: 8 })
      }
      } else if (this.subPage === 'hours') {
        // R54 F03 子面板 (独立文件; 返回 → subPage='' 回本页)
        BusinessHoursPanel({ onClose: () => { this.subPage = ''; } })
      } else if (this.subPage === 'location') {
        BusinessLocationPanel({ onClose: () => { this.subPage = ''; } })
      } else if (this.subPage === 'offline') {
        BusinessOfflinePanel({ onClose: () => { this.subPage = ''; } })
      } else if (this.subPage === 'bot') {
        BusinessBotPanel({ onClose: () => { this.subPage = ''; } })
      } else if (this.subPage === 'quick_replies') {
        BusinessQuickRepliesPanel({ onClose: () => { this.subPage = ''; } })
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

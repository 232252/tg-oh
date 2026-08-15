import { TDLibService, rs } from '@tgoh/core';
import { TGUser } from '@tgoh/core';
import { avatarColor } from '@tgoh/uicomponents';
import { loadContacts, peekContacts, invalidateContacts } from '@tgoh/core';
import { PCDialogDataSource } from '@tgoh/utils';
import { rsPlural } from '@tgoh/utils';
import { SYM_GROUP } from '@tgoh/uicomponents';
import { GroupCallSchedulePanel } from './GroupCallSchedulePanel';

/** 联系人缓存失效 (NewChatPanel 添加联系人成功后调用, 下次打开面板重新拉取; 账号归属一并失效) */
export function invalidateContactsCache(): void {
  invalidateContacts();
}

/**
 * 新建群组面板 (1:1 参照 Android GroupCreateActivity)
 * 选人 (step 0) → 群名 (step 1) → createNewBasicGroupChat → 经 onGroupCreated 上抛 chatId,
 * 由父级转 GroupInfoPanel 完善群信息 (头像/简介)
 * selectedIds/createdChatId 随本组件下沉 (跨步骤共享, 不再挂在父级)
 */
@ComponentV2
export struct GroupCreatePanel {
  @Param onClose: () => void = () => {};
  @Param onBack: () => void = () => {};
  @Param onGroupCreated: (chatId: number) => void = (chatId: number) => {};
  @Local step: number = 0; // 0=选联系人 1=输入群名
  @Local contacts: TGUser[] = [];
  /** 联系人拉取中 (首屏慢网下避免误显 "暂无联系人" 空态) */
  @Local contactsLoading: boolean = false;
  @Local selectedIds: Set<number> = new Set();
  /** 建群联系人列表数据源 (选中变化时全量 reload 刷新 ✓ 标记) */
  private contactDs: PCDialogDataSource<TGUser> = new PCDialogDataSource<TGUser>();
  @Local groupName: string = '';
  @Local busy: boolean = false;
  /** FIX-37f: 创建后定时启动语音聊天 (勾选则建群成功后弹定时面板) */
  @Local scheduleVoiceChat: boolean = false;
  /** 定时面板展示中 (建群成功拿到 chatId 后挂载, 确认/取消后统一走 finishCreate) */
  @Local showSchedule: boolean = false;
  private pendingChatId: number = 0;

  /** i18n: 复数文案取词 (rsPlural 三级回退; host 空守卫防 getHostContext()! 非空断言, 与 rs 同款模式) */
  private rsPluralText(key: string, n: number, fallback: string): string {
    const host = this.getUIContext().getHostContext();
    if (host) {
      return rsPlural(host.resourceManager, key, n, fallback);
    }
    return fallback;
  }

  aboutToAppear(): void {
    this.refreshContacts();
  }

  private async refreshContacts(): Promise<void> {
    // TTL 缓存 + 账号隔离在 ContactsLoader 内部 (ContactsPanel 同源, 打开面板不重复全量拉取)
    this.contactsLoading = true;
    try {
      this.contacts = await loadContacts();
      this.contactDs.update(this.contacts);
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: rs('contacts_load_failed_retry', '联系人加载失败，请重试') });
      // 失败回退到缓存, 避免空态 "暂无联系人" 误导 (仅同账号缓存可回退)
      const cached = peekContacts();
      if (cached !== undefined) {
        this.contacts = cached;
        this.contactDs.update(cached);
      }
    } finally {
      this.contactsLoading = false;
    }
  }

  private toggleSelect(id: number): void {
    if (this.selectedIds.has(id)) {
      this.selectedIds.delete(id);
    } else {
      this.selectedIds.add(id);
    }
    // 触发刷新 (LazyForEach 行选中标记需数据源通知; 只通知变化行, 避免全量 reload)
    const arr: number[] = Array.from(this.selectedIds) as number[];
    this.selectedIds = new Set<number>(arr);
    const idx: number = this.contacts.findIndex((c: TGUser): boolean => c.id === id);
    if (idx >= 0) {
      this.contactDs.notifyChange(idx);
    }
  }

  private fullName(u: TGUser): string {
    const n: string = (u.firstName + ' ' + u.lastName).trim();
    return n.length > 0 ? n : rs('user_tgoh', 'TGOH 用户');
  }

  /** 创建群组 (勾选定时语音聊天时, 建群成功后转定时面板, 由面板确认/取消统一收口) */
  private async createGroup(): Promise<void> {
    const ids: number[] = Array.from(this.selectedIds) as number[];
    if (ids.length === 0 || this.groupName.trim().length === 0) return;
    this.busy = true;
    try {
      const res = await TDLibService.getInstance().createBasicGroup(ids, this.groupName.trim());
      // createNewBasicGroupChat 返回 createdBasicGroupChat{chat_id,...}, 不是 {id} (原读 id 恒 0 → 建群成功但 UI 无反应)
      const chatId: number = (res['chat_id'] as number) ?? 0;
      if (chatId !== 0) {
        if (this.scheduleVoiceChat) {
          // FIX-37f: 建群已成功, 弹定时面板 (createVideoChat 需要已存在的 chat_id);
          // 面板内确认定时或取消后统一 finishCreate, 建群结果不受定时成败影响
          this.pendingChatId = chatId;
          this.showSchedule = true;
        } else {
          this.finishCreate(chatId);
        }
      }
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: rs('group_create_failed', '创建群组失败') });
    } finally {
      this.busy = false;
    }
  }

  /** 建群收口: 上抛 chatId 由父级转"完善群信息"步骤 (头像/简介), 不直接关闭 */
  private finishCreate(chatId: number): void {
    this.onGroupCreated(chatId);
    this.getUIContext().getPromptAction().showToast({ message: rs('group_created_hint', '群组已创建，可完善头像与简介') });
  }

  build() {
    Stack() {
      // 遮罩 (创建中禁关闭, 防回调在面板销毁后仍切流程)
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor($r('app.color.pc_overlay'))
        .onClick(() => { if (!this.busy) { this.onClose(); } })

      // 卡片
      Column() {
        if (this.step === 0) {
          // ===== 选联系人 =====
          Row() {
            Text('‹')
              .fontSize(20)
              .fontColor($r('app.color.pc_accent'))
              .width(36)
              .onClick(() => { this.onBack(); })
              .accessibilityText(rs('back', '返回'))
            Text(rs('select_members', '选择成员'))
              .fontSize(16)
              .fontWeight(FontWeight.Medium)
              .layoutWeight(1)
            Text(this.rsPluralText('group_selected_count', this.selectedIds.size, `已选 ${this.selectedIds.size}`))
              .fontSize(13)
              .fontColor($r('app.color.pc_accent'))
              .margin({ right: 8 })
            Text('✕')
              .fontSize(18)
              .fontColor($r('app.color.pc_text_secondary'))
              .onClick(() => { if (!this.busy) { this.onClose(); } })
              .accessibilityText(rs('close', '关闭'))
          }
          .width('100%')
          .height(52)
          .padding({ left: 12, right: 16 })

          // 选人列表 (拉取中显示加载态, 避免误显"暂无联系人"; 无联系人时显示空态, 对齐 ContactsPanel)
          if (this.contactsLoading) {
            Column() {
              Text(rs('loading', '加载中…'))
                .fontSize(14)
                .fontColor($r('app.color.pc_text_hint'))
            }
            .width('100%')
            .layoutWeight(1)
            .justifyContent(FlexAlign.Center)
          } else if (this.contacts.length === 0) {
            Column() {
              Text(rs('no_contacts', '暂无联系人'))
                .fontSize(14)
                .fontColor($r('app.color.pc_text_hint'))
            }
            .width('100%')
            .layoutWeight(1)
            .justifyContent(FlexAlign.Center)
          } else {
          List() {
            LazyForEach(this.contactDs, (u: TGUser) => {
              ListItem() {
                Row() {
                  // 选中标记
                  Text(this.selectedIds.has(u.id) ? '✓' : '')
                    .fontSize(16)
                    .fontColor($r('app.color.pc_accent'))
                    .width(24)
                  Text(this.fullName(u).charAt(0))
                    .width(36)
                    .height(36)
                    .fontSize(14)
                    .fontColor(Color.White)
                    .textAlign(TextAlign.Center)
                    .backgroundColor(avatarColor(u.id))
                    .borderRadius(18)
                  Text(this.fullName(u))
                    .fontSize(14)
                    .fontColor($r('app.color.pc_text'))
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .layoutWeight(1)
                    .margin({ left: 10 })
                }
                .width('100%')
                .height(52)
                .padding({ left: 16, right: 16 })
              }
              .onClick(() => { this.toggleSelect(u.id); })
            }, (u: TGUser) => String(u.id))
          }
          .layoutWeight(1)
          .divider({ strokeWidth: 0.5, color: $r('app.color.pc_divider') })
          .scrollBar(BarState.Auto)
          }

          if (this.selectedIds.size > 0) {
            Button(rs('login_next', '下一步'))
              .width('80%')
              .height(44)
              .backgroundColor($r('app.color.pc_accent'))
              .fontSize(15)
              .onClick(() => { this.step = 1; })
          }
        } else {
          // ===== 输入群名 =====
          Row() {
            Text('‹')
              .fontSize(20)
              .fontColor($r('app.color.pc_accent'))
              .width(36)
              .onClick(() => { this.step = 0; })
              .accessibilityText(rs('back', '返回'))
            Text(rs('group_info', '群组信息'))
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
          .padding({ left: 12, right: 16 })

          Column() {
            // 群头像占位
            Row() {
              SymbolGlyph(SYM_GROUP)
                .fontSize(32)
                .fontColor([$r('app.color.pc_text_secondary')])
            }
            .width(72)
            .height(72)
            .justifyContent(FlexAlign.Center)
            .backgroundColor($r('app.color.pc_selected_bg'))
            .borderRadius(36)
            .margin({ top: 20, bottom: 16 })

            Text(rs('group_name_label', '群名称')).fontSize(12).fontColor($r('app.color.pc_text_secondary')).margin({ bottom: 4 })
            TextInput({ placeholder: rs('group_name_hint', '输入群名称'), text: this.groupName })
              .width('80%')
              .height(44)
              .fontSize(15)
              .onChange((v: string) => { this.groupName = v; })

            Text(this.rsPluralText('group_member_count', this.selectedIds.size, `成员: ${this.selectedIds.size} 人`))
              .fontSize(12)
              .fontColor($r('app.color.pc_text_hint'))
              .margin({ top: 12 })

            // FIX-37f: 定时语音聊天创建入口 (对标 PC 聊天顶栏"定时视频聊天"菜单的建群快捷形态)
            Row() {
              Text(rs('group_schedule_voice', '创建后定时语音聊天'))
                .fontSize(14)
                .fontColor($r('app.color.pc_text'))
                .layoutWeight(1)
              // Toggle 开关: 开启后建群成功即弹定时面板 (createVideoChat 需已存在 chat_id)
              Toggle({ type: ToggleType.Switch, isOn: this.scheduleVoiceChat })
                .selectedColor($r('app.color.pc_accent'))
                .onChange((on: boolean) => { this.scheduleVoiceChat = on; })
            }
            .width('80%')
            .margin({ top: 14 })
            Text(rs('group_schedule_voice_desc', '创建群组后按所选时间自动开始语音聊天'))
              .fontSize(11)
              .fontColor($r('app.color.pc_text_hint'))
              .width('80%')
              .margin({ top: 2 })

            Button(rs('create_group', '创建群组'))
              .width('80%')
              .height(44)
              .backgroundColor($r('app.color.pc_accent'))
              .fontSize(15)
              .enabled(this.groupName.trim().length > 0 && !this.busy)
              .margin({ top: 24 })
              .onClick(() => { this.createGroup(); })
          }
          .width('100%')
          .layoutWeight(1)
          .alignItems(HorizontalAlign.Center)
        }
      }
      .width('92%')
      .constraintSize({ maxWidth: 380 })
      .height('85%')
      .constraintSize({ maxHeight: 560 })
      .backgroundColor($r('app.color.pc_header'))
      .borderRadius(12)
      .shadow({ radius: 32, color: $r('app.color.pc_shadow') })
      .clip(true)

      // FIX-37f: 定时语音聊天面板 (建群成功后挂载, 确认/取消后统一 finishCreate 收口)
      if (this.showSchedule) {
        GroupCallSchedulePanel({
          chatId: this.pendingChatId,
          isChannel: false, // 群 (频道侧定时直播入口归 ChannelCreatePanel 联动待办)
          onClose: () => {
            this.showSchedule = false;
            this.finishCreate(this.pendingChatId);
          },
        })
      }
    }
    .width('100%')
    .height('100%')
  }
}

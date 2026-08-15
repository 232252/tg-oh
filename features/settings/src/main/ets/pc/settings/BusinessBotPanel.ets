import { TDLibService, buildBusinessBotRights } from '@tgoh/core';
import { ChatFacade } from '@tgoh/core';
import { PCPageShell, PCSwitchRow, PCRow } from '@tgoh/uicomponents';

/**
 * 连接 Bot 设置面板 (R54 F03: Business 设置 UI B 之一)
 *
 * 语义: Telegram Business 业务机器人 (tdesktop Settings > Business > Bots) —
 * 为账号连接一个 Telegram Bot, 授予其代表账号回复消息/管理账号等权限。
 *
 * TDLib 链路 (L3 直连, 无引擎改动):
 * - 读: TDLibService.getBusinessConnectedBot (R54 F03 新增, tl:14699 /
 *   td_api.h:47538 → businessConnectedBotInfo{tl:942, td_api.h:2570}:
 *   bot{businessConnectedBot: bot_user_id/recipients/rights} + connection_date +
 *   device_model + location); 未连接时 TDLib 返回 404 错误 → 按"未连接"展示
 * - 写: TDLibService.setBusinessConnectedBot (tl:14702 / td_api.h:59361, 载荷
 *   businessConnectedBot{tl:935}); 断开 = deleteBusinessConnectedBot (tl:14708)
 * - 收件人构造: TDLibService.buildBusinessRecipients (实例方法, tl:899);
 *   权限构造: @tgoh/core 导出函数 buildBusinessBotRights (tl:929, 14 位布尔权限)
 *
 * 降级说明 (R54 F03):
 * - v1 权限暴露 5 项核心: 回复/读取消息/删除已发消息/删除全部消息/编辑资料
 *   (编辑资料 = can_edit_name/bio/profile_photo/username 四字段联动);
 *   其余 6 项 (礼物/星币/故事等) 恒不授予, 按官方权限面收敛 (后续轮可扩展)
 * - bot 选择经用户名文本输入 + searchPublicChat (tl:14384) 解析, 无机器人目录浏览;
 *   非 bot 用户 (is_bot=false) 拒绝连接
 * - 非订阅用户 set* 被 TDLib 拒绝 (403), 保存 toast 展示原始错误
 */
@ComponentV2
export struct BusinessBotPanel {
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
  /** 读取业务机器人状态失败 (非 404; 404=未连接属正常态) */
  private loadFailed: boolean = false;

  @Local loaded: boolean = false;
  @Local loading: boolean = false;
  @Local busy: boolean = false;

  // ===== 已连接机器人状态 =====
  @Local connected: boolean = false;
  @Local botUserId: number = 0;
  @Local botName: string = '';
  @Local botUsername: string = '';
  /** 连接日期 (Unix 秒; 0=未知) */
  @Local connDate: number = 0;
  @Local deviceModel: string = '';

  // ===== 连接表单 =====
  @Local botInput: string = '';
  /** 搜索解析出的候选机器人 (保存前确认) */
  private pendingBotId: number = 0;

  // ===== 收件人勾选组 =====
  @Local recip: RecipientFlags = { contacts: false, nonContacts: false, existingChats: false, newChats: false };

  // ===== 权限开关组 (5 项核心; 其余 9 项恒 false, 见降级说明) =====
  @Local canReply: boolean = true;
  @Local canReadMessages: boolean = true;
  @Local canDeleteSent: boolean = false;
  @Local canDeleteAll: boolean = false;
  /** 编辑资料联动 (name/bio/photo/username 四字段) */
  @Local canEditProfile: boolean = false;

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
      try {
        const info = await svc.getBusinessConnectedBot();
        const bot = info['bot'] as Record<string, Object> | undefined;
        if (bot !== undefined && bot !== null) {
          this.connected = true;
          this.botUserId = (bot['bot_user_id'] as number) ?? 0;
          this.connDate = (info['connection_date'] as number) ?? 0;
          this.deviceModel = String(info['device_model'] ?? '');
          const br = bot['recipients'] as Record<string, Object> | undefined;
          if (br !== undefined && br !== null) {
            this.recip = {
              contacts: ((br['select_contacts'] as boolean) ?? false) === true,
              nonContacts: ((br['select_non_contacts'] as boolean) ?? false) === true,
              existingChats: ((br['select_existing_chats'] as boolean) ?? false) === true,
              newChats: ((br['select_new_chats'] as boolean) ?? false) === true,
            };
          }
          const rights = bot['rights'] as Record<string, Object> | undefined;
          if (rights !== undefined && rights !== null) {
            this.canReply = ((rights['can_reply'] as boolean) ?? false) === true;
            this.canReadMessages = ((rights['can_read_messages'] as boolean) ?? false) === true;
            this.canDeleteSent = ((rights['can_delete_sent_messages'] as boolean) ?? false) === true;
            this.canDeleteAll = ((rights['can_delete_all_messages'] as boolean) ?? false) === true;
            this.canEditProfile = ((rights['can_edit_name'] as boolean) ?? false) === true ||
              ((rights['can_edit_bio'] as boolean) ?? false) === true ||
              ((rights['can_edit_profile_photo'] as boolean) ?? false) === true ||
              ((rights['can_edit_username'] as boolean) ?? false) === true;
          }
        }
      } catch (e) {
        // TDLib 404 = 未连接业务机器人 (send 失败 reject 载荷 {code, message}, 见
        // TDLibClient.ets:389); 其余错误置 loadFailed, 外层 catch 统一 toast
        const err = e as Record<string, Object>;
        if ((err['code'] as number) !== 404) this.loadFailed = true;
      }
      if (this.connected && this.botUserId > 0) {
        try {
          const u = await ChatFacade.get().getUser(this.botUserId);
          this.botName = String(u['first_name'] ?? '');
          const un = u['username'] as string | undefined;
          this.botUsername = un !== undefined && un !== null ? '@' + un : '';
        } catch (e) {
          // 机器人资料拉取失败不阻断 (名字留空, 展示 id)
        }
      }
      if (this.loadFailed) {
        // 非 404 读取失败: 保持 loaded=false (不误覆盖), 交由外层 catch 语义 toast
        this.getUIContext().getPromptAction().showToast(
          { message: this.rs('business_load_failed', '商业账户设置加载失败，请重试') });
        return;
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

  /** 按用户名解析候选机器人 (searchPublicChat tl:14384 → chat → user.is_bot 校验;
   *  非 bot 用户拒绝; 解析结果仅存 pendingBotId, 保存时再置入载荷) */
  private async searchBot(): Promise<void> {
    const name: string = this.botInput.trim();
    if (name.length === 0) {
      this.getUIContext().getPromptAction().showToast(
        { message: this.rs('business_bot_need_name', '请输入机器人用户名') });
      return;
    }
    this.busy = true;
    try {
      const chat = await TDLibService.getInstance().searchPublicChat(name);
      const type = chat['type'] as Record<string, Object> | undefined;
      const uid: number = type !== undefined && type !== null ? ((type['user_id'] as number) ?? 0) : 0;
      if (uid <= 0) {
        this.getUIContext().getPromptAction().showToast(
          { message: this.rs('business_bot_not_found', '未找到该用户名') });
        return;
      }
      const u = await ChatFacade.get().getUser(uid);
      if (((u['is_bot'] as boolean) ?? false) !== true) {
        this.getUIContext().getPromptAction().showToast(
          { message: this.rs('business_bot_not_bot', '该用户名不是机器人') });
        return;
      }
      this.pendingBotId = uid;
      const display: string = String(u['first_name'] ?? '') + ' @' + name.replace(/^@/, '');
      this.getUIContext().getPromptAction().showToast(
        { message: this.rs('business_bot_found', '已找到机器人: ') + display });
    } catch (e) {
      if (!this.disposed) {
        this.getUIContext().getPromptAction().showToast(
          { message: this.rs('business_bot_search_failed', '搜索失败: ') + JSON.stringify(e) });
      }
    } finally {
      this.busy = false;
    }
  }

  private async save(): Promise<void> {
    if (!this.loaded || this.busy) return;
    if (this.pendingBotId <= 0) {
      this.getUIContext().getPromptAction().showToast(
        { message: this.rs('business_bot_need_search', '请先搜索并确认机器人') });
      return;
    }
    if (!this.hasRecipients()) {
      this.getUIContext().getPromptAction().showToast(
        { message: this.rs('business_recip_required', '请至少选择一类接收人') });
      return;
    }
    this.busy = true;
    try {
      const svc = TDLibService.getInstance();
      const recipients = svc.buildBusinessRecipients(
        this.recip.existingChats, this.recip.newChats, this.recip.contacts, this.recip.nonContacts);
      // 权限: v1 暴露 5 项核心; 编辑资料联动 name/bio/photo/username 四字段,
      // 其余 9 项 (礼物/星币/故事等) 不传 → 服务端缺省 false (见降级说明)
      const rights = buildBusinessBotRights({
        canReply: this.canReply,
        canReadMessages: this.canReadMessages,
        canDeleteSentMessages: this.canDeleteSent,
        canDeleteAllMessages: this.canDeleteAll,
        canEditName: this.canEditProfile,
        canEditBio: this.canEditProfile,
        canEditProfilePhoto: this.canEditProfile,
        canEditUsername: this.canEditProfile,
      });
      await svc.setBusinessConnectedBot(this.pendingBotId, recipients, rights);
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

  /** 断开业务机器人 (确认弹窗后 deleteBusinessConnectedBot, tl:14708)
   *  鸿蒙 API: getPromptAction().showDialog — 系统确认弹窗 (官方语义; 异步 Promise
   *  reject = 用户取消, 静默) */
  private async disconnect(): Promise<void> {
    if (this.botUserId <= 0 || this.busy) return;
    try {
      const res = await this.getUIContext().getPromptAction().showDialog({
        title: this.rs('business_bot_disconnect', '断开机器人'),
        message: this.rs('business_bot_disconnect_confirm', '断开后机器人将无法再代表你的账号操作，确定断开？'),
        buttons: [
          { text: this.rs('common_cancel', '取消'), color: $r('app.color.pc_text_secondary') },
          { text: this.rs('common_disconnect', '断开'), color: $r('app.color.pc_red') },
        ],
      });
      if (res.index !== 1) return;
    } catch (e) {
      return; // 用户取消
    }
    this.busy = true;
    try {
      await TDLibService.getInstance().deleteBusinessConnectedBot(this.botUserId);
      if (!this.disposed) {
        this.connected = false;
        this.botUserId = 0;
        this.pendingBotId = 0;
        this.botName = '';
        this.botUsername = '';
        this.connDate = 0;
        this.deviceModel = '';
        this.getUIContext().getPromptAction().showToast(
          { message: this.rs('business_bot_disconnected', '已断开机器人') });
      }
    } catch (e) {
      if (!this.disposed) {
        this.getUIContext().getPromptAction().showToast(
          { message: this.rs('business_save_failed', '保存失败: ') + JSON.stringify(e) });
      }
    } finally {
      this.busy = false;
    }
  }

  /** Unix 秒 → 日期 (连接时间展示; 0=未知) */
  private fmtConnDate(ts: number): string {
    if (ts <= 0) return this.rs('business_date_unspecified', '未设置');
    const d = new Date(ts * 1000);
    return `${d.getFullYear()}-${d.getMonth() + 1}-${d.getDate()}`;
  }

  /** 手绘复选框行 (项目无 Checkbox 组件先例, 16x16 圆角方框 + ✓; BusinessPanel 同款) */
  @Builder
  CheckRow(label: string, isOn: boolean, onToggle: (v: boolean) => void) {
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

  build() {
    Column() {
      PCPageShell({
        mode: 'back',
        title: this.rs('business_bot', '连接 Bot'),
        onBack: () => { this.onClose(); },
        contentBg: $r('app.color.pc_bg')
      }) {
        Column() {
          Text(this.rs('business_premium_hint', '商业账户功能需要 Telegram Business 订阅。'))
            .fontSize(11)
            .fontColor($r('app.color.pc_text_hint'))
            .width('100%')
            .padding({ left: 20, right: 20, top: 8 })

          if (this.connected) {
            // ===== 当前已连接机器人 =====
            PCRow({
              icon: '🤖',
              label: this.botName.length > 0 ? this.botName : String(this.botUserId),
              value: this.botUsername,
            })
            Row() {
              Text(this.rs('business_bot_conn_date', '连接时间: ') + this.fmtConnDate(this.connDate))
                .fontSize(12)
                .fontColor($r('app.color.pc_text_hint'))
              Blank()
              if (this.deviceModel.length > 0) {
                Text(this.deviceModel).fontSize(12).fontColor($r('app.color.pc_text_hint'))
              }
            }
            .width('100%')
            .padding({ left: 20, right: 20, bottom: 6 })

            Divider().color($r('app.color.pc_divider'))

            // ===== 更换机器人: 用户名输入 + 搜索 =====
            Text(this.rs('business_bot_new', '更换机器人'))
              .fontSize(12)
              .fontColor($r('app.color.pc_text_secondary'))
              .width('100%')
              .padding({ left: 20, right: 20, top: 10, bottom: 4 })
          } else {
            Text(this.rs('business_bot_empty', '尚未连接业务机器人'))
              .fontSize(12)
              .fontColor($r('app.color.pc_text_hint'))
              .width('100%')
              .padding({ left: 20, right: 20, top: 10, bottom: 4 })
          }

          Row() {
            TextInput({ placeholder: this.rs('business_bot_ph', '机器人用户名，如 @BotFather'), text: this.botInput })
              .height(40)
              .fontSize(14)
              .borderRadius(8)
              .backgroundColor($r('app.color.pc_input_bg'))
              .layoutWeight(1)
              .onChange((v: string) => { this.botInput = v; })
            Button(this.rs('business_bot_search', '搜索'))
              .height(40)
              .fontSize(14)
              .backgroundColor($r('app.color.pc_accent'))
              .margin({ left: 8 })
              .enabled(!this.busy)
              .onClick(() => { this.searchBot(); })
          }
          .width('100%')
          .padding({ left: 20, right: 20, top: 4 })

          // ===== 收件人 =====
          Text(this.rs('business_recipients', '发送给'))
            .fontSize(12)
            .fontColor($r('app.color.pc_text_secondary'))
            .width('100%')
            .padding({ left: 20, right: 20, top: 10, bottom: 4 })
          this.CheckRow(this.rs('business_recip_contacts', '联系人'), this.recip.contacts,
            (v: boolean) => { this.recip = { contacts: v, nonContacts: this.recip.nonContacts, existingChats: this.recip.existingChats, newChats: this.recip.newChats }; })
          this.CheckRow(this.rs('business_recip_non_contacts', '非联系人'), this.recip.nonContacts,
            (v: boolean) => { this.recip = { contacts: this.recip.contacts, nonContacts: v, existingChats: this.recip.existingChats, newChats: this.recip.newChats }; })
          this.CheckRow(this.rs('business_recip_existing', '所有既有会话'), this.recip.existingChats,
            (v: boolean) => { this.recip = { contacts: this.recip.contacts, nonContacts: this.recip.nonContacts, existingChats: v, newChats: this.recip.newChats }; })
          this.CheckRow(this.rs('business_recip_new', '所有新会话'), this.recip.newChats,
            (v: boolean) => { this.recip = { contacts: this.recip.contacts, nonContacts: this.recip.nonContacts, existingChats: this.recip.existingChats, newChats: v }; })

          // ===== 权限 =====
          Text(this.rs('business_bot_rights', '机器人权限'))
            .fontSize(12)
            .fontColor($r('app.color.pc_text_secondary'))
            .width('100%')
            .padding({ left: 20, right: 20, top: 10, bottom: 4 })
          PCSwitchRow({
            icon: '',
            label: this.rs('business_bot_right_reply', '可回复消息'),
            desc: '',
            isOn: this.canReply,
            onChange: (v: boolean) => { this.canReply = v; }
          })
          PCSwitchRow({
            icon: '',
            label: this.rs('business_bot_right_read', '可读取消息'),
            desc: '',
            isOn: this.canReadMessages,
            onChange: (v: boolean) => { this.canReadMessages = v; }
          })
          PCSwitchRow({
            icon: '',
            label: this.rs('business_bot_right_del_sent', '可删除已发送消息'),
            desc: '',
            isOn: this.canDeleteSent,
            onChange: (v: boolean) => { this.canDeleteSent = v; }
          })
          PCSwitchRow({
            icon: '',
            label: this.rs('business_bot_right_del_all', '可删除全部消息'),
            desc: '',
            isOn: this.canDeleteAll,
            onChange: (v: boolean) => { this.canDeleteAll = v; }
          })
          PCSwitchRow({
            icon: '',
            label: this.rs('business_bot_right_edit', '可编辑资料'),
            desc: this.rs('business_bot_right_edit_desc', '名字、简介、头像与用户名'),
            isOn: this.canEditProfile,
            onChange: (v: boolean) => { this.canEditProfile = v; }
          })

          // 权限面提示 (v1 收敛 5 项, 其余 9 项不授予)
          Text(this.rs('business_bot_rights_hint', 'v1 仅暴露核心权限；礼物、星币与故事相关权限暂不授予'))
            .fontSize(11)
            .fontColor($r('app.color.pc_text_hint'))
            .width('100%')
            .padding({ left: 20, right: 20, top: 8 })

          // 保存按钮 (加载完成前禁用: 防用默认值误覆盖服务端设置)
          Button(this.rs('contact_save', '保存'))
            .width('calc(100% - 32vp)')
            .height(44)
            .fontSize(15)
            .backgroundColor($r('app.color.pc_accent'))
            .enabled(this.loaded && !this.busy)
            .margin({ top: 20, bottom: 8 })
            .onClick(() => { this.save(); })

          // 断开按钮 (仅已连接时)
          if (this.connected) {
            Button(this.rs('business_bot_disconnect', '断开机器人'))
              .width('calc(100% - 32vp)')
              .height(44)
              .fontSize(15)
              .backgroundColor(Color.Transparent)
              .fontColor($r('app.color.pc_red'))
              .enabled(!this.busy)
              .margin({ bottom: 24 })
              .onClick(() => { this.disconnect(); })
          } else {
            Column().height(24)
          }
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

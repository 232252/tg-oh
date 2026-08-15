import { TDLibService } from '@tgoh/core';
import { promptAction } from '@kit.ArkUI';
import { PCPageShell } from '@tgoh/uicomponents';
import { SYM_CROWN } from '@tgoh/uicomponents';


  /** 权限位定义 (tl:1091 chatAdministratorRights 全 17 位, tdesktop 管理员权限面板) */
interface RightDef {
  key: string;
  label: string;
}

const RIGHTS: RightDef[] = [
  { key: 'can_change_info', label: '修改群资料' },
  { key: 'can_delete_messages', label: '删除消息' },
  { key: 'can_invite_users', label: '邀请成员' },
  { key: 'can_restrict_members', label: '禁言/封禁成员' },
  { key: 'can_pin_messages', label: '置顶消息' },
  { key: 'can_manage_topics', label: '管理话题' },
  { key: 'can_promote_members', label: '添加管理员' },
  { key: 'can_manage_video_chats', label: '管理视频通话' },
  { key: 'can_post_stories', label: '发布动态' },
  { key: 'can_edit_stories', label: '编辑动态' },
  { key: 'can_delete_stories', label: '删除动态' },
  { key: 'can_manage_chat', label: '管理会话' },
  { key: 'can_post_messages', label: '发布消息' },
  { key: 'can_edit_messages', label: '编辑消息' },
  { key: 'can_manage_direct_messages', label: '管理直接消息' },
  { key: 'can_manage_tags', label: '管理标签' },
  { key: 'is_anonymous', label: '匿名发布' },
];


 /**
 * 管理员权限面板 (tdesktop 管理员权限对话框)
 * - 权限位: 单次 setChatMemberStatus administrator (嵌套 rights:chatAdministratorRights) + 头衔走 setChatMemberTag (chatMember.tag)
 * - 降权: setChatMemberStatus → chatMemberStatusMember (确认对话框, 成功后关闭刷新)
 * - 转让: transferChatOwnership (仅群主可见, 2FA 密码浮层)
 *
 * 骨架收敛: 顶栏 (‹+✕ 双关闭按钮) → PCPageShell mode='back' (onBack 调 onClose);
 * List 结构 → contentContainer 'plain' (List 不包 Scroll); 原根背景 pc_header → contentBg 铺满内容视口。
 */
@ComponentV2
export struct AdminRightsPanel {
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
  @Param chatId: number = 0;
  @Param userId: number = 0;
  @Param userName: string = '';
  @Param onClose: () => void = () => {};
  @Param onDone: () => void = () => {};
  @Local rights: Map<string, boolean> = new Map<string, boolean>();
  @Local busy: boolean = false;
  @Local rankTitle: string = '';        // 管理员头衔 (chatMember.tag, 最多 16 字)
  private origTitle: string = '';       // 预载原始头衔 (save 对比: 未改动不提交; 清空→提交空串删除, tl:13396 允许 0 字符)
  // 目标已是管理员 → 文案用"编辑"而非"设为管理员" (PC_38 降权误显);
  // @State: loadCurrentRights 异步置位须触发重渲染 (降权按钮/保存按钮文案/内容区标题) —
  // PCPageShell.title 为 init-once 普通属性无法随其更新, 动态标题下沉内容区渲染 (R52-26 P2)
  @Local alreadyAdmin: boolean = false;
  @Local isChannel: boolean = false;     // 频道 (chatTypeSupergroup.is_channel) → 隐藏群组专属权限位 (PC_38)
  @Local isSupergroup: boolean = false;  // 超群/频道 (chatTypeSupergroup) → can_manage_chat 恒 true (tl:1073 隐含语义)
  @Local loadFailed: boolean = false;   // 当前权限预载失败 → 禁用保存 (防提交全关默认值清空已有权限)
  @Local canTransfer: boolean = false;  // 操作者是群主 (可转让)
  @Local showTransfer: boolean = false; // 转让 2FA 密码输入区展开
  @Local transferPwd: string = '';
  @Local transferring: boolean = false;

  aboutToAppear(): void {
    const m = new Map<string, boolean>();
    for (const r of RIGHTS) {
      m.set(r.key, false);
    }
    m.set('can_manage_chat', true);
    this.rights = m;
    // 三个预载 (loadChatType/loadMyStatus/loadCurrentRights) 互不依赖 → Promise.all 并行省 2 RTT;
    // 各函数内部均已 try/catch 不外抛, .catch 兜底仅为防御 (R53-028 P3)
    Promise.all([this.loadChatType(), this.loadMyStatus(), this.loadCurrentRights()])
      .catch(() => {});
  }

  
   /**
   *  防保存无条件提交全关默认值清空已有权限; 普通成员/查询失败保持默认)
   *  权限位在 status.rights (tl:2482 chatMemberStatusAdministrator), 头衔在 chatMember.tag */
  private async loadCurrentRights(): Promise<void> {
    this.loadFailed = false;
    // 群/频道 chat_id 为负 (AdminRightsPanel 目标恒为群组), 仅 0 为非法 (契约 §4 执行规则 3)
    if (this.chatId === 0 || this.userId === 0) return;
    try {
      const res = await TDLibService.getInstance().getChatMember(this.chatId, this.userId);
      const status = res['status'] as Record<string, Object> | undefined;
      if (!status) return;
      const st: string = status ? (status['@type'] as string) : '';
      if (st === 'chatMemberStatusCreator') {
        // 目标为群主: chatMemberStatusCreator 无 rights 字段, 不预载 (防提交全关默认值误清权限), 禁用保存
        this.loadFailed = true;
        return;
      }
      if (st !== 'chatMemberStatusAdministrator') return;
      // 已是管理员 → 保存后提示"权限已更新", 内容区标题改"编辑管理员" (PC_38)
      this.alreadyAdmin = true;
      const rights = status['rights'] as Record<string, Object> | undefined;
      const m = new Map<string, boolean>();
      for (const r of RIGHTS) {
        m.set(r.key, rights ? ((rights[r.key] as boolean) === true) : false);
      }
      this.rights = m;
      this.rankTitle = String(res['tag'] ?? '');
      this.origTitle = this.rankTitle;
    } catch (e) {
      // 预载失败保持默认 (全关 + can_manage_chat); 禁用保存防误清空已有权限
      this.loadFailed = true;
    }
  }

  
  private async loadChatType(): Promise<void> {
    this.isChannel = false;
    this.isSupergroup = false;
    if (this.chatId === 0) return;
    try {
      const chat = await TDLibService.getInstance().getChat(this.chatId);
      const type = chat['type'] as Record<string, Object> | undefined;
      this.isSupergroup = type !== undefined && type['@type'] === 'chatTypeSupergroup';
      this.isChannel = this.isSupergroup && type !== undefined && (type['is_channel'] as boolean) === true;
    } catch (e) {
      this.isChannel = false;
    }
  }

  
   /**
   *  can_manage_tags/is_anonymous, tl:1081/1082/1089/1090); 群组隐藏频道专属项
   *  (can_post_messages/can_edit_messages/can_manage_direct_messages, tl:1076/1077/1088) */
  private visibleRights(): RightDef[] {
    // can_manage_chat 恒隐藏: tl:1073 "Implied by any other privilege" (tdesktop 面板亦不展示);
    // 可开关会保存出 can_manage_chat=false 的"无实权管理员" (其余权限位语义失效, R1-C37)
    const hidden: string[] = this.isChannel
      ? ['can_pin_messages', 'can_manage_topics', 'can_manage_tags', 'is_anonymous', 'can_manage_chat']
      : ['can_post_messages', 'can_edit_messages', 'can_manage_direct_messages', 'can_manage_chat'];
    return RIGHTS.filter((r: RightDef): boolean => hidden.indexOf(r.key) < 0);
  }

  
  private async loadMyStatus(): Promise<void> {
    this.canTransfer = false;
    // 群/频道 chat_id 为负 (AdminRightsPanel 目标恒为群组), 仅 0 为非法 (契约 §4 执行规则 3)
    if (this.chatId === 0 || this.userId === 0) return;
    try {
      const me = await TDLibService.getInstance().getMe();
      const myId: number = (me['id'] as number) ?? 0;
      if (myId <= 0 || myId === this.userId) return;   // 不能转让给自己
      const res = await TDLibService.getInstance().getChatMember(this.chatId, myId);
      const status = res['status'] as Record<string, Object> | undefined;
      const st: string = status ? (status['@type'] as string) : '';
      this.canTransfer = st === 'chatMemberStatusCreator';
    } catch (e) {
      this.canTransfer = false;
    }
  }

  private toggle(key: string): void {
    const m = new Map<string, boolean>(this.rights);
    m.set(key, !(m.get(key) ?? false));
    this.rights = m;
  }

  private async save(): Promise<void> {
    this.busy = true;
    try {
      const payload: Record<string, Object> = {};
      this.rights.forEach((v: boolean, k: string) => {
        payload[k] = v;
      });
      // 单次 setChatMemberStatus administrator: 权限位嵌套 status.rights (tl:2482/1091);
      // 仅提交本会话类型适用位 (visibleRights 过滤, 防频道/群组专属位误提交, PC_38)
      const rights: Record<string, Object> = {};
      for (const r of this.visibleRights()) {
        const v = payload[r.key];
        if (v !== undefined) {
          rights[r.key] = v;
        }
      }
      // can_manage_chat: 超群/频道隐含 true (tl:1073 "Implied by any other privilege"),
      // 基础群不适用该位 → 超群强制 true (tdesktop 隐含), 基础群不发送
      if (this.isSupergroup) {
        rights['can_manage_chat'] = true;
      }
      const sender: Record<string, Object> = { '@type': 'messageSenderUser', 'user_id': this.userId };
      const status: Record<string, Object> = {
        '@type': 'chatMemberStatusAdministrator',
        'can_be_edited': false,
        'rights': rights,
      };
      // Y02a 收敛: setChatMemberStatus schema 敏感 (member_id:MessageSender + status:ChatMemberStatus 变体),
      // 载荷构造留在面板 (权限位随本会话类型过滤), TDLibService 封装负责统一发送
      await TDLibService.getInstance().setChatMemberStatus(this.chatId, sender, status);
      // 头衔已移出 status (tl:2482 无 custom_title) → 独立 setChatMemberTag 提交 (tl:13397, 升管后生效)
      // 需操作者 can_manage_tags (tl:13393); 与 status 分流: 升管已成功时 tag 失败仅提示部分成功, 不误报整体失败
      // 空串合法: schema 注明 0-16 字符 (td_api.tl:13396) → 头衔清空即提交空串删除; 未改动/未预载时不提交避免无谓请求
      const title: string = this.rankTitle.trim();
      let tagOk: boolean = true;
      if (title !== this.origTitle) {
        try {
          // Y02a 收敛: setChatMemberTag 头衔独立提交 (升管成功时失败仅提示部分成功)
          await TDLibService.getInstance().setChatMemberTag(this.chatId, this.userId, title);
        } catch (e) {
          tagOk = false;
        }
      }
      const doneMsg: string = this.alreadyAdmin ? this.rs('rights_updated', '权限已更新') : this.rs('adminr_set_ok', '已设置为管理员');
      this.getUIContext().getPromptAction().showToast({ message: tagOk ? doneMsg : doneMsg + this.rs('adminr_title_pending', '（头衔未生效）') });
      this.onDone();
      this.onClose();
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: this.rs('infoact_op_failed_perm', '操作失败 (可能权限不足)') });
    } finally {
      this.busy = false;
    }
  }

  
  private confirmDemote(): void {
    // 鸿蒙 API: showDialog 二次确认 (降权不可逆) — 返回 Promise<ShowDialogSuccessResponse>,
    // res.index 为 buttons 下标 (取消=0/降权=1), 仅 index===1 执行 demote;
    // 外点取消/遮罩关闭 → reject, 必须 .catch 吞掉, 防 unhandled rejection 进 errorManager
    // → CrashRecorder → LastCrashedPanel「上次崩溃」误报 (与 PremiumPanel/DevicesPanel 同款收口)
    this.getUIContext().getPromptAction().showDialog({
      title: this.rs('adminr_demote', '降为普通成员'),
      message: this.rs('adminr_demote_confirm_tpl', '确定将「') + this.userName + this.rs('adminr_demote_confirm_suffix', '」降为普通成员？'),
      buttons: [
        { text: this.rs('infoact_dialog_cancel', '取消'), color: $r('app.color.pc_text_secondary') },
        { text: this.rs('adminr_demote_btn', '降权'), color: $r('app.color.pc_red') },
      ],
    }).then((res: promptAction.ShowDialogSuccessResponse) => {
      if (res.index === 1) {
        this.demote();
      }
    }).catch(() => {});
  }

  private async demote(): Promise<void> {
    this.busy = true;
    try {
      const sender: Record<string, Object> = { '@type': 'messageSenderUser', 'user_id': this.userId };
      const status: Record<string, Object> = { '@type': 'chatMemberStatusMember' };
      // Y02a 收敛: 降为普通成员 (chatMemberStatusMember), 同升管走封装
      await TDLibService.getInstance().setChatMemberStatus(this.chatId, sender, status);
      this.getUIContext().getPromptAction().showToast({ message: this.rs('adminr_demoted', '已降为普通成员') });
      this.onDone();
      this.onClose();
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: this.rs('infoact_op_failed_perm', '操作失败 (可能权限不足)') });
    } finally {
      this.busy = false;
    }
  }

  
  private async doTransfer(): Promise<void> {
    this.transferring = true;
    try {
      let pwd: string = this.transferPwd;
      try {
        const st = await TDLibService.getInstance().getPasswordState();
        if ((st['has_password'] as boolean) ?? false) {
          if (pwd.length === 0) {
            this.getUIContext().getPromptAction().showToast({ message: this.rs('adminr_2fa_required', '已开启两步验证，请输入密码') });
            this.transferring = false;
            return;
          }
        } else {
          pwd = '';
        }
      } catch (e) {
        // 查询 2FA 状态失败按无密码处理, 失败由 TDLib 报错提示
      }
      await TDLibService.getInstance().transferChatOwnership(this.chatId, this.userId, pwd);
      this.getUIContext().getPromptAction().showToast({ message: this.rs('adminr_ownership_transferred', '所有权已转让') });
      this.onDone();
      this.onClose();
    } catch (e) {
      const msg: string = String((e as Record<string, Object>)['message'] ?? '');
      this.getUIContext().getPromptAction().showToast({ message: msg.length > 0 ? this.rs('adminr_transfer_failed_prefix', '转让失败: ') + msg : this.rs('adminr_transfer_failed_confirm', '转让失败，请确认权限与密码') });
    } finally {
      this.transferring = false;
    }
  }

  build() {
    PCPageShell({
      mode: 'back',
      // 标题下沉内容区渲染: PCPageShell.title 为 init-once 普通属性, @State alreadyAdmin 异步置位
      // 后顶栏无法刷新 (PC_38 意图落空) → 顶栏保持无标题, 内容区首行动态显示"设为管理员/编辑管理员"
      title: '',
      onBack: () => { this.onClose(); },
      contentContainer: 'plain',
      // 原根背景 pc_header (白) → contentBg 铺满内容视口 (scroll/plain 容器均支持)
      contentBg: $r('app.color.pc_header')
    }) {
      Column() {
        // 标题下沉内容区 (PC_38): PCPageShell.title init-once 无法动态 → 由 @State alreadyAdmin
        // 驱动重渲染, 编辑已有管理员时显示"编辑管理员"而非"设为管理员"; 样式同仓内面板大标题范式
        Text(this.alreadyAdmin ? this.rs('adminr_edit_admin', '编辑管理员') : this.rs('make_admin', '设为管理员'))
          .fontSize(16)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.pc_text'))
          .width('100%')
          .padding({ left: 16, top: 4 })

        Text(this.rs('adminr_perms_for_tpl', '为「') + this.userName + this.rs('adminr_perms_for_suffix', '」选择权限'))
          .fontSize(12)
          .fontColor($r('app.color.pc_text_hint'))
          .width('100%')
          .padding({ left: 16, top: 8 })

        // 管理员头衔 (chatMember.tag, 最多 16 字; setChatMemberTag 提交)
        TextInput({ placeholder: this.rs('adminr_title_hint', '头衔（选填，最多 16 字）'), text: this.rankTitle })
          .maxLength(16)
          .fontSize(13)
          .height(36)
          .backgroundColor($r('app.color.pc_bg'))
          .margin({ left: 16, right: 16, top: 6, bottom: 6 })
          .onChange((v: string) => { this.rankTitle = v; })

        List() {
          ForEach(this.visibleRights(), (r: RightDef) => {
            ListItem() {
              Row() {
                Text(this.rs('adminr_' + r.key, r.label))
                  .fontSize(14)
                  .fontColor($r('app.color.pc_text'))
                  .layoutWeight(1)
                Toggle({ type: ToggleType.Switch, isOn: this.rights.get(r.key) ?? false })
                  .onChange(() => { this.toggle(r.key); })
              }
              .width('100%')
              .height(44)
              .padding({ left: 16, right: 16 })
            }
          }, (r: RightDef) => r.key)
        }
        .layoutWeight(1)
        .divider({ strokeWidth: 0.5, color: $r('app.color.pc_divider') })

        // 底部操作区 (转让所有权/降为普通成员/保存)
        Column() {
          // 仅群主可见: 转让所有权入口 + 2FA 密码输入浮层
          if (this.canTransfer) {
            Row() {
              SymbolGlyph(SYM_CROWN)
                .fontSize(14)
                .fontColor([$r('app.color.pc_text_secondary')])
                .margin({ right: 6 })
              Text(this.rs('transfer_ownership', '转让所有权'))
                .fontSize(14)
                .fontColor($r('app.color.pc_text'))
                .layoutWeight(1)
              Text(this.showTransfer ? '︿' : '›')
                .fontSize(16)
                .fontColor($r('app.color.pc_text_hint'))
            }
            .width('90%')
            .height(42)
            .margin({ top: 8 })
            .padding({ left: 8, right: 8 })
            .enabled(!this.busy && !this.transferring)
            .onClick(() => {
              this.showTransfer = !this.showTransfer;
              this.transferPwd = '';
            })
            if (this.showTransfer) {
              Row() {
                TextInput({ placeholder: this.rs('adminr_2fa_pwd_hint', '两步验证密码（未开启可留空）'), text: this.transferPwd })
                  .type(InputType.Password)
                  .fontSize(13)
                  .layoutWeight(1)
                  .height(36)
                  .backgroundColor($r('app.color.pc_bg'))
                  .onChange((v: string) => { this.transferPwd = v; })
                Button(this.transferring ? this.rs('adminr_transferring', '转让中…') : this.rs('confirm_transfer', '确认转让'))
                  .fontSize(12)
                  .backgroundColor($r('app.color.pc_red'))
                  .height(36)
                  .margin({ left: 8 })
                  .enabled(!this.transferring)
                  .onClick(() => { this.doTransfer(); })
              }
              .width('90%')
              .padding({ left: 8, right: 8, top: 4, bottom: 4 })
            }
          }
          // 仅目标已是管理员时显示降权入口 (PC_38 降级误显: 普通成员无可降权限)
          if (this.alreadyAdmin) {
            Button(this.rs('adminr_demote', '降为普通成员'))
              .width('90%')
              .height(40)
              .fontSize(14)
              .fontColor($r('app.color.pc_red'))
              .backgroundColor(Color.Transparent)
              .margin({ top: 8 })
              .enabled(!this.busy && !this.transferring)
              .onClick(() => { this.confirmDemote(); })
          }
          Button(this.alreadyAdmin ? this.rs('contact_save', '保存') : this.rs('make_admin', '设为管理员'))
            .width('90%')
            .height(42)
            .fontSize(15)
            .backgroundColor($r('app.color.pc_accent'))
            .enabled(!this.busy && !this.transferring && !this.loadFailed)
            .margin({ top: 8, bottom: 16 })
            .onClick(() => { this.save(); })
        }
      }
      .width('100%')
      .height('100%')
    }
  }
}
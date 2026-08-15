import { TDLibService } from '@tgoh/core';
import { SYM_STOP } from '@tgoh/uicomponents';
import { promptAction } from '@kit.ArkUI';


 /**
 * 成员限制面板 (18-3, tdesktop 群管理「限制」对话框)
 * - 权限开关 (true=允许; 与 chatPermissions 字段语义一致, td_api.h:6698):
 *   发送消息 can_send_basic_messages / 媒体聚合 (照片/视频/音频/文件/语音/视频消息/投票) /
 *   贴纸和动图 can_send_other_messages / 链接预览 can_add_link_previews / 表情反应 can_react_to_messages
 * - 限时时长 (1h/1天/1周/永久) → chatMemberStatusRestricted.restricted_until_date (td_api.h:6450)
 * - 解除限制 = setChatMemberStatus 为 chatMemberStatusMember
 * - 打开时 getChatMember 预载当前限制状态回显 (受限成员权限/时长)
 */
@ComponentV2
export struct RestrictPanel {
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
  @Param onDone: () => void = () => {};
  @Param onClose: () => void = () => {};

  @Local loading: boolean = true;      // 预载当前限制状态中
  @Local saving: boolean = false;      // 提交请求中 (防连点)
  // 权限开关 (默认全允许 = 无限制; 预载受限成员时按服务端权限回显)
  @Local canSendMessages: boolean = true;
  @Local canSendMedia: boolean = true;      // 聚合: can_send_photos/videos/audios/documents/voice_notes/video_notes/polls
  @Local canSendStickers: boolean = true;   // can_send_other_messages (贴纸/GIF/其他)
  @Local canAddLinkPreviews: boolean = true;
  @Local canReact: boolean = true;
  // 限时时长 (秒; 0=永久)
  @Local untilDate: number = 0;
  @Local durationLabel: string = '';  // 初始值在 aboutToAppear 经 rs() 取词 (@State 初始化器不调 getUIContext, 惯例)
  @Local currentlyRestricted: boolean = false;  // 当前是否处于限制态 (解除限制按钮可用)

  aboutToAppear(): void {
    // durationLabel 默认值移入此处取词 (@State 初始化器不调 getUIContext, 惯例); untilDate=0 → '永久'
    this.durationLabel = this.untilLabel(this.untilDate);
    this.loadCurrentStatus();
  }

  
  private async loadCurrentStatus(): Promise<void> {
    try {
      const m = await TDLibService.getInstance().getChatMember(this.chatId, this.userId);
      const status = m['status'] as Record<string, Object> | undefined;
      if (status && (status['@type'] as string) === 'chatMemberStatusRestricted') {
        this.currentlyRestricted = true;
        this.untilDate = (status['restricted_until_date'] as number) ?? 0;
        this.durationLabel = this.untilLabel(this.untilDate);
        const perms = status['permissions'] as Record<string, Object> | undefined;
        if (perms) {
          // 服务端回传 chatPermissions 全量位; TDLib 实证缺省字段=禁止
          // (DialogParticipant.cpp:224-238), 面板仅覆盖 11 位, 其余 5 位
          // (can_change_info/can_invite_users/can_pin_messages/can_create_topics/can_edit_tag)
          // 由 restrictChatMember 提交时显式传 true 保持未限制, 此处 ?? true 仅作读取兜底
          this.canSendMessages = (perms['can_send_basic_messages'] as boolean) ?? true;
          this.canSendMedia = ((perms['can_send_photos'] as boolean) ?? true) &&
            ((perms['can_send_videos'] as boolean) ?? true) &&
            ((perms['can_send_audios'] as boolean) ?? true) &&
            ((perms['can_send_documents'] as boolean) ?? true) &&
            ((perms['can_send_voice_notes'] as boolean) ?? true) &&
            ((perms['can_send_video_notes'] as boolean) ?? true) &&
            ((perms['can_send_polls'] as boolean) ?? true);
          this.canSendStickers = (perms['can_send_other_messages'] as boolean) ?? true;
          this.canAddLinkPreviews = (perms['can_add_link_previews'] as boolean) ?? true;
          this.canReact = (perms['can_react_to_messages'] as boolean) ?? true;
        }
      }
    } catch (e) {
      // 预载失败不阻塞 (默认全允许, 以保存为准)
    } finally {
      this.loading = false;
    }
  }

  
  private untilLabel(ts: number): string {
    if (ts <= 0) return this.rs('forever', '永久');
    const now = Math.floor(Date.now() / 1000);
    const d = Math.floor((ts - now) / 86400);
    if (d >= 7) return this.rs('infoact_autodel_1w', '1 周');
    if (d >= 1) return this.rs('infoact_autodel_1d', '1 天');
    return this.rs('duration_1h', '1 小时');
  }

  
  private showDurationMenu(): void {
    const now = Math.floor(Date.now() / 1000);
    // 鸿蒙 API: showActionMenu 限制时长选择 — 返回 Promise, res.index 为 buttons 下标, 与 untils 数组一一对应;
    // 点外关闭走 reject 由 catch 兜底 (下方 index 越界判断防 -1)
    this.getUIContext().getPromptAction().showActionMenu({
      title: this.rs('restrict_duration', '限制时长'),
      buttons: [
        { text: this.rs('duration_1h', '1 小时'), color: $r('app.color.pc_text_secondary') },
        { text: this.rs('infoact_autodel_1d', '1 天'), color: $r('app.color.pc_text_secondary') },
        { text: this.rs('infoact_autodel_1w', '1 周'), color: $r('app.color.pc_text_secondary') },
        { text: this.rs('forever', '永久'), color: $r('app.color.pc_text_secondary') },
      ],
    }).then((res: promptAction.ShowDialogSuccessResponse) => {
      const untils: number[] = [now + 3600, now + 86400, now + 604800, 0];
      if (res.index >= 0 && res.index < untils.length) {
        this.untilDate = untils[res.index];
        this.durationLabel = this.untilLabel(this.untilDate);
      }
    }).catch(() => {});
  }

  
  private buildPermissions(): Record<string, Object> {
    const p: Record<string, Object> = {
      'can_send_basic_messages': this.canSendMessages,
      'can_send_photos': this.canSendMedia,
      'can_send_videos': this.canSendMedia,
      'can_send_audios': this.canSendMedia,
      'can_send_documents': this.canSendMedia,
      'can_send_voice_notes': this.canSendMedia,
      'can_send_video_notes': this.canSendMedia,
      'can_send_polls': this.canSendMedia,
      'can_send_other_messages': this.canSendStickers,
      'can_add_link_previews': this.canAddLinkPreviews,
      'can_react_to_messages': this.canReact,
    };
    return p;
  }

  
  private async applyRestriction(): Promise<void> {
    if (this.saving) return;
    this.saving = true;
    try {
      await TDLibService.getInstance().restrictChatMember(this.chatId, this.userId, this.buildPermissions(), this.untilDate);
      this.getUIContext().getPromptAction().showToast({ message: this.rs('restrict_saved', '已保存限制') });
      this.onDone();
      this.onClose();
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: this.rs('infoact_op_failed_perm', '操作失败 (可能权限不足)') });
    } finally {
      this.saving = false;
    }
  }

  
  private async unrestrict(): Promise<void> {
    if (this.saving) return;
    this.saving = true;
    try {
      await TDLibService.getInstance().unrestrictChatMember(this.chatId, this.userId);
      this.getUIContext().getPromptAction().showToast({ message: this.rs('restrict_lifted', '已解除限制') });
      this.onDone();
      this.onClose();
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: this.rs('infoact_op_failed', '操作失败') });
    } finally {
      this.saving = false;
    }
  }

  @Builder
  permissionRow(label: string, desc: string, on: boolean, onChange: (v: boolean) => void) {
    Row() {
      Column() {
        Text(label).fontSize(14).fontColor($r('app.color.pc_text')).width('100%')
        if (desc.length > 0) {
          Text(desc).fontSize(11).fontColor($r('app.color.pc_text_secondary')).width('100%').margin({ top: 1 })
        }
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)
      Toggle({ type: ToggleType.Switch, isOn: on })
        .enabled(!this.saving)
        .onChange((v: boolean) => { onChange(v); })
    }
    .width('100%')
    .height(46)
  }

  build() {
    Stack() {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor($r('app.color.pc_overlay'))
        .onClick(() => { this.onClose(); })

      Column() {
        Text(this.rs('restrict_title', '限制「%1$s」', this.userName))
          .fontSize(16)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.pc_text'))

        if (this.loading) {
          Text(this.rs('loading', '加载中…'))
            .fontSize(12)
            .fontColor($r('app.color.pc_text_hint'))
            .margin({ top: 30 })
        } else {
          // 权限开关组 (true=允许; 取消勾选 = 限制该项)
          this.permissionRow(this.rs('restrict_send_messages', '发送消息'), this.rs('restrict_send_messages_desc', '取消勾选后该成员无法发送任何消息'), this.canSendMessages,
            (v: boolean) => { this.canSendMessages = v; })
          this.permissionRow(this.rs('restrict_send_media', '发送媒体'), this.rs('restrict_send_media_desc', '照片 / 视频 / 音频 / 文件 / 语音消息 / 视频消息 / 投票'), this.canSendMedia,
            (v: boolean) => { this.canSendMedia = v; })
          this.permissionRow(this.rs('restrict_stickers', '贴纸和动图'), this.rs('restrict_stickers_desc', '贴纸 / GIF / 其他消息'), this.canSendStickers,
            (v: boolean) => { this.canSendStickers = v; })
          this.permissionRow(this.rs('link_preview', '链接预览'), this.rs('restrict_link_previews', '消息中的链接实时预览'), this.canAddLinkPreviews,
            (v: boolean) => { this.canAddLinkPreviews = v; })
          this.permissionRow(this.rs('restrict_reactions', '表情反应'), this.rs('restrict_reactions_desc', '对消息添加表情反应'), this.canReact,
            (v: boolean) => { this.canReact = v; })

          // 限时时长 (1h/1天/1周/永久)
          Row() {
            Text(this.rs('restrict_duration', '限制时长')).fontSize(14).fontColor($r('app.color.pc_text'))
            Blank()
            Text(this.durationLabel).fontSize(13).fontColor($r('app.color.pc_text_secondary'))
            Text('›').fontSize(16).fontColor($r('app.color.pc_text_hint')).margin({ left: 4 })
          }
          .width('100%')
          // 高度对齐权限开关行 (46), 保持卡片内单元格行高一致
          .height(46)
          .onClick(() => { this.showDurationMenu(); })

          // 解除限制 (仅当前处于限制态时显示; 解除 = 恢复 chatMemberStatusMember)
          if (this.currentlyRestricted) {
            Row() {
              SymbolGlyph(SYM_STOP).fontSize(14).fontColor([$r('app.color.pc_red')])
              Text(this.rs('restrict_lift', '解除限制')).fontSize(14).fontColor($r('app.color.pc_red')).margin({ left: 6 })
            }
            .width('100%')
            .height(44)
            .justifyContent(FlexAlign.Center)
            .margin({ top: 6 })
            .backgroundColor($r('app.color.pc_bg'))
            .borderRadius(8)
            .onClick(() => { this.unrestrict(); })
          }
        }

        Button(this.saving ? this.rs('contact_saving', '保存中…') : this.rs('restrict_save', '保存限制'))
          .fontSize(14)
          .fontColor(Color.White)
          .backgroundColor($r('app.color.pc_accent'))
          .width('100%')
          .height(38)
          .margin({ top: 14 })
          .enabled(!this.saving && !this.loading)
          .onClick(() => { this.applyRestriction(); })
      }
      .width(320)
      .padding(20)
      .backgroundColor($r('app.color.pc_header'))
      .borderRadius(14)
      .shadow({ radius: 32, color: $r('app.color.pc_shadow') })
      .alignItems(HorizontalAlign.Start)
    }
    .width('100%')
    .height('100%')
  }
}
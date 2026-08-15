import { TDLibService } from '@tgoh/core';
import { promptAction } from '@kit.ArkUI';


export interface InviteLinkItem {
  link: string;
  name: string;
  memberCount: number;
  memberLimit: number;
  expirationDate: number;
  isRevoked: boolean;
  isPrimary: boolean;
  pendingJoinRequestCount: number;
  createsJoinRequest: boolean;
  date: number;   // 创建时间 (分页游标: 与 link 组成降序续页偏移)
}


 /**
 * 编辑链接浮层 (从 ChatInviteLinksPanel 拆出, F29)
 * - 名称/过期时间输入; 保存→人数上限选单 (showActionMenu); 撤销→确认对话框
 * - 表单字段/保存中状态由本组件持有 (面板 if 分支销毁重建 → 每次打开重置, 预填见 aboutToAppear)
 * - chatId/target 由面板 @Prop 传入; 保存/撤销成功回调上抛 (面板关闭浮层并 reload), 失败保留浮层与输入
 */
@ComponentV2
export struct InviteLinkEditOverlay {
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
  
  @Param target: InviteLinkItem = {
    link: '', name: '', memberCount: 0, memberLimit: 0, expirationDate: 0,
    isRevoked: false, isPrimary: false, pendingJoinRequestCount: 0,
    createsJoinRequest: false, date: 0,
  };
  
  @Param onCancel: () => void = () => {};
  
  @Param onSaved: () => void = () => {};
  
  @Param onRevoked: () => void = () => {};

  @Local editName: string = '';
  @Local editExpire: string = '';
  @Local editExpireTouched: boolean = false;
  @Local editSaving: boolean = false;

  aboutToAppear(): void {
    // 预填 (原面板 editLink): 名称取原值; 过期按剩余天数 (0=不过期; 已过期链接按 0 显示)
    this.editName = this.target.name;
    this.editExpireTouched = false;
    if (this.target.expirationDate > 0) {
      const remainDays = Math.ceil((this.target.expirationDate - Math.floor(Date.now() / 1000)) / 86400);
      this.editExpire = String(Math.max(remainDays, 0));
    } else {
      this.editExpire = '0';
    }
    this.editSaving = false;
  }

  
  private revokeEdit(): void {
    // 鸿蒙 API: showDialog 二次确认 (撤销链接立即失效且不可恢复) — res.index 为 buttons 下标 (取消=0/撤销=1)
    this.getUIContext().getPromptAction().showDialog({
      title: this.rs('invite_edit_revoke', '撤销链接'),
      message: this.rs('invite_edit_revoke_confirm', '撤销后该链接立即失效且不可恢复。确定撤销此链接？'),
      buttons: [
        { text: this.rs('infoact_dialog_cancel', '取消'), color: $r('app.color.pc_text_secondary') },
        { text: this.rs('invite_edit_revoke_btn', '撤销'), color: $r('app.color.pc_red') },
      ],
    }).then(async (res: promptAction.ShowDialogSuccessResponse) => {
      if (res.index !== 1) return;
      try {
        await TDLibService.getInstance().revokeChatInviteLink(this.chatId, this.target.link);
        this.getUIContext().getPromptAction().showToast({ message: this.rs('invite_edit_revoked', '已撤销') });
        this.onRevoked();
      } catch (e) {
        this.getUIContext().getPromptAction().showToast({ message: this.rs('infoact_op_failed', '操作失败') });
      }
    }).catch(() => {});
  }

  
  private saveEdit(): void {
    const now = Math.floor(Date.now() / 1000);
    // 过期输入未修改 → 沿用原过期时间 (仅改名/限额, 不给快过期链接续期)
    let newExpire = this.target.expirationDate;
    if (this.editExpireTouched) {
      const days = Number(this.editExpire);
      // 过期天数 >0 → now + 天数*86400; 否则不过期 (0)
      newExpire = (isNaN(days) || days <= 0) ? 0 : now + Math.floor(days) * 86400;
    }
    const newName = this.editName.trim();
    // 进入选单即置 saving (防连点叠开多个选单); 取消选单时恢复
    this.editSaving = true;
    // 审核链接 (creates_join_request=true) 服务端强制 member_limit=0 (与创建表单同约束,
    // 见 ChatInviteLinksPanel.submitCreate), 编辑时不弹限额选单, 直接以 0 保存
    if (this.target.createsJoinRequest) {
      this.applySave(newName, newExpire, 0);
      return;
    }
    // 鸿蒙 API: showActionMenu 选择人数上限 — 返回 Promise, res.index 为 buttons 下标 (点外/取消=-1 或 reject),
    // 下方 limits 越界防护复位 saving 防按钮卡死
    this.getUIContext().getPromptAction().showActionMenu({
      title: this.rs('invite_edit_limit', '人数上限'),
      buttons: [
        { text: this.rs('invite_limit_unlimited', '不限'), color: $r('app.color.pc_accent') },
        { text: this.rs('invite_limit_1', '1 人'), color: $r('app.color.pc_accent') },
        { text: this.rs('invite_limit_10', '10 人'), color: $r('app.color.pc_accent') },
        { text: this.rs('invite_limit_100', '100 人'), color: $r('app.color.pc_accent') },
      ],
    }).then(async (res: promptAction.ShowDialogSuccessResponse) => {
      const limits: number[] = [0, 1, 10, 100];
      if (res.index < 0 || res.index >= limits.length) {
        this.editSaving = false; // 取消选单: 恢复可编辑
        return;
      }
      await this.applySave(newName, newExpire, limits[res.index]);
    }).catch(() => {
      // 点外取消选单: 复位 saving, 恢复按钮可编辑
      this.editSaving = false;
    });
  }

  private async applySave(newName: string, newExpire: number, memberLimit: number): Promise<void> {
    try {
      // creates_join_request 沿用链接原值, 避免编辑保存把审核链接改成直接加入;
      // 审核链接限额恒为 0 (服务端强制), 直接链接沿用用户选单值
      await TDLibService.getInstance().editChatInviteLink(this.chatId, this.target.link,
        newName, newExpire, memberLimit, this.target.createsJoinRequest);
      this.getUIContext().getPromptAction().showToast({ message: this.rs('invite_edit_updated', '已更新') });
      this.onSaved();
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: this.rs('invite_edit_update_failed', '更新失败') });
    } finally {
      this.editSaving = false;
    }
  }

  build() {
    Stack() {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor($r('app.color.pc_overlay'))
        .onClick(() => { this.onCancel(); })
      Column() {
        Text(this.rs('invite_edit_title', '编辑链接'))
          .fontSize(16)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.pc_text'))

        Text(this.rs('link_name', '链接名称'))
          .fontSize(12)
          .fontColor($r('app.color.pc_text_hint'))
          .width('100%')
          .margin({ top: 14 })
        TextInput({ text: this.editName, placeholder: this.rs('link_name', '链接名称') })
          .width('100%')
          .height(38)
          .fontSize(14)
          .margin({ top: 4 })
          .onChange((v: string) => { this.editName = v; })

        Text(this.rs('invite_edit_expiry_hint', '过期时间 (天, 0=不过期, 不改=保持原值)'))
          .fontSize(12)
          .fontColor($r('app.color.pc_text_hint'))
          .width('100%')
          .margin({ top: 12 })
        TextInput({ text: this.editExpire, placeholder: this.rs('invite_edit_days_left', '剩余天数') })
          .width('100%')
          .height(38)
          .fontSize(14)
          .margin({ top: 4 })
          .onChange((v: string) => { this.editExpire = v; this.editExpireTouched = true; })

        Row() {
          Button(this.rs('invite_edit_revoke_btn', '撤销'))
            .fontSize(13)
            .height(36)
            .layoutWeight(1)
            .backgroundColor($r('app.color.pc_red'))
            .enabled(!this.editSaving)
            .onClick(() => { this.revokeEdit(); })
          Button(this.rs('infoact_dialog_cancel', '取消'))
            .fontSize(13)
            .height(36)
            .layoutWeight(1)
            .backgroundColor($r('app.color.pc_divider'))
            .fontColor($r('app.color.pc_text'))
            .margin({ left: 8 })
            .enabled(!this.editSaving)
            .onClick(() => { this.onCancel(); })
          Button(this.editSaving ? this.rs('contact_saving', '保存中…') : this.rs('contact_save', '保存'))
            .fontSize(13)
            .height(36)
            .layoutWeight(1)
            .backgroundColor($r('app.color.pc_accent'))
            .fontColor(Color.White)
            .margin({ left: 8 })
            .enabled(!this.editSaving)
            .onClick(() => { this.saveEdit(); })
        }
        .width('100%')
        .margin({ top: 16 })
      }
      .width('92%')
      .constraintSize({ maxWidth: 340 })
      .padding(20)
      .borderRadius(12)
      .backgroundColor($r('app.color.pc_header'))
    }
    .width('100%')
    .height('100%')
    .alignContent(Alignment.Center)
  }
}
import { TDLibService } from '@tgoh/core';
import { TGUser, UserStatus } from '@tgoh/core';
import { SYM_EDIT, SYM_PHONE } from '@tgoh/uicomponents';

/**
 * 编辑联系人面板 (FIX-21b, 对齐 tdesktop EditContactBox / PC 资料页「编辑联系人」)
 * 改名/改手机号 = 对同一 user_id 重调 addContact (TDLib 无独立 editContact 方法,
 * td_api.tl:14309 官方注释 "The contact to add or edit; phone number may be empty");
 * 载荷核对 td_api.h:41476: addContact(user_id, contact:importedContact, share_phone_number)。
 * share_phone_number=true 表示向对方共享本人手机号 (PC「对方可见我的手机号」选项,
 * 判断依据 userFullInfo.need_phone_number_privacy_exception, tl:14310)。
 * 21b: 入口在 ContactsPanel 右键菜单「编辑联系人」; 保存成功后由 onSaved 触发联系人列表刷新。
 */

@ComponentV2
export struct EditContactPanel {
  @Param user: TGUser = this.makeDefault();
  @Param onClose: () => void = () => {};
  @Param onSaved: () => void = () => {};
  @Local firstName: string = '';
  @Local lastName: string = '';
  @Local phone: string = '';
  /** 向对方共享本人手机号 (PC EditContactBox 勾选项, 默认关) */
  @Local sharePhone: boolean = false;
  /** 保存中 (防重复提交, 21-10 同款守卫) */
  @Local saving: boolean = false;

  private makeDefault(): TGUser {
    return {
      id: 0, firstName: '', lastName: '', username: '', phone: '',
      photoUrl: '', photoBigUrl: '', status: UserStatus.Empty, lastSeen: 0, isOnline: false,
      isBot: false, isVerified: false, isPremium: false, isContact: false,
      isMutualContact: false, isDeleted: false, isSelf: false, isSupport: false,
      bio: '', restrictionReason: '', hasVideoAvatar: false,
    };
  }

  aboutToAppear(): void {
    // 以当前联系人数据预填表单 (user 为普通成员变量, 直接初始化即可)
    this.firstName = this.user.firstName;
    this.lastName = this.user.lastName;
    this.phone = this.user.phone;
  }

  /** 保存: addContact 整体替换 contact (改名+改手机号合一, tdesktop api::saveContact 同款路径);
   *  phone_number 留空表示不改手机号; share_phone_number 透传共享选项 */
  private async doSave(): Promise<void> {
    const fn: string = this.firstName.trim();
    const ln: string = this.lastName.trim();
    if (fn.length === 0 && ln.length === 0) {
      this.getUIContext().getPromptAction().showToast({ message: $r('app.string.contact_require_name_phone') });
      return;
    }
    if (this.saving) return; // 防重复提交
    this.saving = true;
    try {
      await TDLibService.getInstance().addContact(this.user.id, fn, ln, this.phone.trim(), this.sharePhone);
      this.getUIContext().getPromptAction().showToast({ message: $r('app.string.contact_saved') });
      this.onSaved();
      this.onClose();
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: $r('app.string.contact_save_failed') });
    } finally {
      this.saving = false;
    }
  }

  build() {
    Stack() {
      // 遮罩 (点击关闭, 同 AddContactPanel)
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor($r('app.color.pc_overlay'))
        .onClick(() => { this.onClose(); })

      // 卡片
      Column() {
        Row() {
          SymbolGlyph(SYM_EDIT).fontSize(16).fontColor([$r('app.color.pc_text')])
          Text($r('app.string.contact_edit_title'))
            .fontSize(16)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.pc_text'))
            .margin({ left: 8 })
        }
        .width('100%')
        .margin({ bottom: 12 })

        TextInput({ text: this.firstName, placeholder: $r('app.string.contact_first_name') })
          .fontSize(14)
          .height(40)
          .maxLength(64)
          .onChange((v: string) => { this.firstName = v; })
        TextInput({ text: this.lastName, placeholder: $r('app.string.contact_last_name') })
          .fontSize(14)
          .height(40)
          .maxLength(64)
          .margin({ top: 8 })
          .onChange((v: string) => { this.lastName = v; })
        TextInput({ text: this.phone, placeholder: $r('app.string.contact_phone_hint') })
          .fontSize(14)
          .height(40)
          .type(InputType.PhoneNumber)
          .margin({ top: 8 })
          .onChange((v: string) => { this.phone = v; })

        // 共享手机号 (PC EditContactBox「让对方能通过手机号找到我」; share_phone_number 透传)
        Row() {
          SymbolGlyph(SYM_PHONE).fontSize(14).fontColor([$r('app.color.pc_text_secondary')])
          Column() {
            Text($r('app.string.contact_share_phone'))
              .fontSize(13)
              .fontColor($r('app.color.pc_text'))
              .width('100%')
            Text($r('app.string.contact_share_phone_hint'))
              .fontSize(11)
              .fontColor($r('app.color.pc_text_hint'))
              .margin({ top: 2 })
              .width('100%')
          }
          .layoutWeight(1)
          .alignItems(HorizontalAlign.Start)
          .margin({ left: 8 })
          Toggle({ type: ToggleType.Checkbox, isOn: this.sharePhone })
            .onChange((v: boolean) => { this.sharePhone = v; })
        }
        .width('100%')
        .padding({ top: 12 })

        Row({ space: 10 }) {
          Button($r('app.string.contact_cancel'))
            .layoutWeight(1)
            .height(36)
            .fontSize(13)
            .fontColor($r('app.color.pc_text_secondary'))
            .backgroundColor($r('app.color.pc_hover'))
            .onClick(() => { this.onClose(); })
          Button(this.saving ? $r('app.string.contact_saving') : $r('app.string.contact_save'))
            .layoutWeight(1)
            .height(36)
            .fontSize(13)
            .fontColor(Color.White)
            .backgroundColor($r('app.color.pc_accent'))
            .enabled(!this.saving)
            .onClick(() => { this.doSave(); })
        }
        .width('100%')
        .margin({ top: 16 })
      }
      .width('100%')
      .constraintSize({ maxWidth: 340 })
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

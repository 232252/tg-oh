import { TGUser, UserStatus, rs } from '@tgoh/core';
import { avatarColor } from '@tgoh/uicomponents';
import { SYM_TRASH } from '@tgoh/uicomponents';

/**
 * 反应者行 (头像 + 名字 + 管理员删除菜单)
 * 纯 props + 回调: user/canManage/onRemove; 右键 → 删除反应菜单 (非管理员时菜单为空)
 * C7: 补 @ReusableV2 (热门消息反应者可超 50, 契约 §2.1.D; 零 @Local, 无 aboutToReuse 重置需求)
 */
@ComponentV2
@ReusableV2
export struct ReactionUserRow {
  @Param user: TGUser = this.makeDefault();
  /** 当前用户是聊天管理员且消息非本人 → 行菜单显示删除反应 */
  @Param canManage: boolean = false;
  @Param onRemove: (u: TGUser) => void = () => {};

  private makeDefault(): TGUser {
    return {
      id: 0, firstName: '', lastName: '', username: '', phone: '',
      photoUrl: '', photoBigUrl: '', status: UserStatus.Empty, lastSeen: 0, isOnline: false,
      isBot: false, isVerified: false, isPremium: false, isContact: false,
      isMutualContact: false, isDeleted: false, isSelf: false, isSupport: false,
      bio: '', restrictionReason: '', hasVideoAvatar: false,
    };
  }

  /** 反应者行菜单 (仅管理员且消息非本人时显示删除反应) */
  @Builder
  rowMenu() {
    Menu() {
      if (this.canManage) {
        MenuItem({ content: rs('reaction_delete', '删除反应'), startIcon: SYM_TRASH })
          .onClick(() => { this.onRemove(this.user); })
      }
    }
  }

  private fullName(): string {
    const n: string = (this.user.firstName + ' ' + this.user.lastName).trim();
    return n.length > 0 ? n : rs('user_tgoh', 'TGOH 用户');
  }

  build() {
    Row() {
      Text(this.user.firstName.length > 0 ? this.user.firstName.charAt(0) : '?')
        .width(40)
        .height(40)
        .fontSize(16)
        .fontColor(Color.White)
        .fontWeight(FontWeight.Medium)
        .textAlign(TextAlign.Center)
        .backgroundColor(avatarColor(this.user.id))
        .borderRadius(20)
        .margin({ right: 12 })
      Column() {
        Text(this.fullName())
          .fontSize(15)
          .fontColor($r('app.color.pc_text'))
        if (this.user.username.length > 0) {
          Text('@' + this.user.username)
            .fontSize(12)
            .fontColor($r('app.color.pc_text_secondary'))
            .margin({ top: 2 })
        }
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)
    }
    .width('100%')
    .padding({ left: 16, right: 16, top: 8, bottom: 8 })
    // R6-09: ResponseType 非位标志, RightClick|LongPress 位或恒等 LongPress 不可用 —
    // 链式两次单值绑定 (先例 SharedMediaGrid:146-149), 触屏长按/桌面右键均出菜单
    .bindContextMenu(this.rowMenu(), ResponseType.RightClick)
    .bindContextMenu(this.rowMenu(), ResponseType.LongPress)
  }
}

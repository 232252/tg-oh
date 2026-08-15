import { TGLinkRouter, rs } from '@tgoh/core';
import { SYM_LINK } from '@tgoh/uicomponents';

/**
 * 通过邀请链接加入面板
 * R2-1 收敛: 加入统一走 TGLinkRouter.joinByInviteLink → joinInvite (joinChatByInviteLink 一步加入,
 * td_api.tl:13965); 原 importChatInviteLink 两步法 (checkChatInviteLink+joinChat) 对未加入会话
 * chat_id 恒 0 (td_api.tl:2666) 必误判 invalid, 已废弃不再使用
 * 自带遮罩卡片壳; 加入成功后由 TGLinkRouter.joinInvite 内部经 UiStore.openChat (deepLink:join,
 * 打开链唯一入口, 契约 REFACTOR §4.2) 打开会话并回调 onClose
 */
@ComponentV2
export struct JoinLinkPanel {
  @Param onClose: () => void = () => {};
  @Param onBack: () => void = () => {};
  @Local inviteLink: string = '';
  @Local busy: boolean = false;

  /** 通过邀请链接加入 (委托 TGLinkRouter 唯一入口; 加入/待审批 toast 与开会话均在内部处理) */
  private async joinByLink(): Promise<void> {
    const link: string = this.inviteLink.trim();
    if (link.length === 0) {
      this.getUIContext().getPromptAction().showToast({ message: rs('invite_link_required', '请输入邀请链接') });
      return;
    }
    this.busy = true;
    try {
      // joinByInviteLink 归一任意链接形式 → joinInvite (joinChatByInviteLink 一步加入, tl:13965);
      // 成功返回 true 时 joinInvite 已内部走 UiStore.openChat (deepLink:join) 开会话, 面板只需关闭;
      // 待审批 (chatJoinResultRequestSent, tl:2571) 也返回 true, 由 joinInvite 内部 toast 提示
      const ok: boolean = await TGLinkRouter.joinByInviteLink(link);
      if (ok) {
        this.onClose();
      } else {
        this.getUIContext().getPromptAction().showToast({ message: rs('link_invalid', '链接无效或已过期') });
      }
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: rs('link_invalid', '链接无效或已过期') });
    } finally {
      this.busy = false;
    }
  }

  build() {
    Stack() {
      // 遮罩 (加入中禁关闭/返回, 防回调在面板销毁后仍 select 切会话)
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor($r('app.color.pc_overlay'))
        .onClick(() => { if (!this.busy) { this.onClose(); } })

      // 卡片
      Column() {
        Row() {
          Text('‹')
            .fontSize(20)
            .fontColor($r('app.color.pc_accent'))
            .width(36)
            .onClick(() => { if (!this.busy) { this.onBack(); } })
            .accessibilityText(rs('back', '返回'))
          Text(rs('join_group', '加入群组'))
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
          Row() {
            SymbolGlyph(SYM_LINK)
              .fontSize(32)
              .fontColor([$r('app.color.pc_text_secondary')])
          }
          .width(72)
          .height(72)
          .justifyContent(FlexAlign.Center)
          .backgroundColor($r('app.color.pc_selected_bg'))
          .borderRadius(36)
          .margin({ top: 20, bottom: 16 })

          Text(rs('invite_link_label', '邀请链接 (tg://join?... 或 https://t.me/...)'))
            .fontSize(12)
            .fontColor($r('app.color.pc_text_secondary'))
            .margin({ bottom: 4 })
          TextInput({ placeholder: rs('invite_link_paste', '粘贴邀请链接'), text: this.inviteLink })
            .width('80%')
            .height(44)
            .fontSize(14)
            .onChange((v: string) => { this.inviteLink = v; })

          Button(rs('join_btn', '加入'))
            .width('80%')
            .height(44)
            .backgroundColor($r('app.color.pc_accent'))
            .fontSize(15)
            .enabled(this.inviteLink.trim().length > 0 && !this.busy)
            .margin({ top: 24 })
            .onClick(() => { this.joinByLink(); })
        }
        .width('100%')
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Center)
      }
      .width('92%')
      .constraintSize({ maxWidth: 380 })
      .height('85%')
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

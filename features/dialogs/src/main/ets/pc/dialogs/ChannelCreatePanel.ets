import { TDLibService, rs } from '@tgoh/core';
import { UiStore } from '@tgoh/core';
import { SYM_MESSAGE } from '@tgoh/uicomponents';

/**
 * 新建频道面板 (1:1 参照 Android DialogsActivity 浮动菜单"新建频道"分支)
 * 输入频道名称 → 选择类型 (私密默认 / 公开需设置 t.me 用户名 + 可选简介) → createSupergroup
 * 自带遮罩卡片壳; 创建成功后经 UiStore.openChat 打开会话并回调 onClose
 */
@ComponentV2
export struct ChannelCreatePanel {
  @Param onClose: () => void = () => {};
  @Param onBack: () => void = () => {};
  @Local channelName: string = '';
  /** 频道类型 0=私密(默认) 1=公开; 公开需设置 t.me 用户名 + 可选简介 */
  @Local channelType: number = 0;
  @Local channelUsername: string = '';
  @Local channelDescription: string = '';
  @Local busy: boolean = false;

  /** 创建频道 (输入名称后)。私密(默认) / 公开 (设置 t.me 用户名 + 可选简介) */
  private async createChannel(): Promise<void> {
    const title: string = this.channelName.trim();
    if (title.length === 0) return;
    const isPublic: boolean = this.channelType === 1;
    const username: string = this.channelUsername.trim();
    if (isPublic && !/^[a-z0-9_]{5,32}$/.test(username)) {
      this.getUIContext().getPromptAction().showToast({ message: rs('public_link_requirements', '公开链接需为 5-32 位小写字母、数字或下划线') });
      return;
    }
    this.busy = true;
    try {
      if (isPublic) {
        // 创建前服务端预检公开链接 (checkUsername: chat_id=0 即新频道校验; 'ok'|'taken'|'invalid'|'error')
        const chk = await TDLibService.getInstance().checkUsername(username);
        if (chk !== 'ok') {
          const msg: string = chk === 'taken' ? rs('public_link_taken', '公开链接已被占用，请更换')
            : (chk === 'invalid' ? rs('public_link_invalid', '公开链接不合法') : rs('public_link_check_failed', '公开链接检查失败，请重试'));
          this.getUIContext().getPromptAction().showToast({ message: msg });
          return; // finally 复位 busy, 面板停留可修改后重试
        }
      }
      const res = await TDLibService.getInstance().createSupergroup(title, true);
      // createNewSupergroupChat 返回 chat 对象; chat.id 为 int64, 本 fork TDLib JSON 层以字符串序列化
      // (tl_json.h:29-30), 官方 JSON 层可能下发 number — Number() 归一两种形态, 不依赖 fork 返回类型
      const chatId: number = Number(res['id'] ?? 0);
      if (chatId !== 0) {
        if (isPublic) {
          try {
            // 本库 TDLib (td_api.tl:14935) 无 setChatUsername, 用 setSupergroupUsername;
            // 注意 createNewSupergroupChat 返回的 chat.id 为负编码 (=-(10^12+supergroup_id)),
            // 不能直传 supergroup_id (否则 400 Supergroup not found);
            // 走封装 TDLibService.setSupergroupUsername 内部经 chat.type 取正 supergroup_id
            await TDLibService.getInstance().setSupergroupUsername(chatId, username);
            const desc: string = this.channelDescription.trim();
            if (desc.length > 0) {
              await TDLibService.getInstance().setChatDescription(chatId, desc);
            }
          } catch (e2) {
            // 打开链唯一入口 (契约 REFACTOR §4.2): 不再 Dialogs.select 直改选中,
            // 列表高亮/中栏/InfoPanel 全部只读 UiStore.selectedChatId + generation
            UiStore.getInstance().openChat(chatId, undefined, 'channel-created-link-failed');
            this.getUIContext().getPromptAction().showToast({ message: rs('channel_created_link_failed', '频道已创建，公开链接设置失败') });
            this.onClose();
            return;
          }
        }
        UiStore.getInstance().openChat(chatId, undefined, 'channel-created');
        this.getUIContext().getPromptAction().showToast({ message: rs('channel_created', '频道已创建') });
        this.onClose();
      }
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: rs('channel_create_failed', '创建频道失败') });
    } finally {
      this.busy = false;
    }
  }

  /** 频道表单完整性: 名称必填; 公开频道需合法用户名 (小写字母/数字/下划线 5-32 位) */
  private channelFormValid(): boolean {
    if (this.channelName.trim().length === 0) return false;
    if (this.channelType === 1) {
      return /^[a-z0-9_]{5,32}$/.test(this.channelUsername.trim());
    }
    return true;
  }

  /** 频道类型单选 (私密默认/公开引导) */
  @Builder
  TypeOption(label: string, type: number, desc: string) {
    Row() {
      Text(this.channelType === type ? '◉' : '○')
        .fontSize(14)
        .fontColor(this.channelType === type ? $r('app.color.pc_accent') : $r('app.color.pc_text_hint'))
      Column() {
        Text(label)
          .fontSize(14)
          .fontColor($r('app.color.pc_text'))
        Text(desc)
          .fontSize(10)
          .fontColor($r('app.color.pc_text_hint'))
      }
      .alignItems(HorizontalAlign.Start)
      .margin({ left: 6 })
    }
    .width('48%')
    .height(52)
    .padding({ left: 12 })
    .backgroundColor(this.channelType === type ? $r('app.color.pc_selected_bg') : $r('app.color.pc_header'))
    .borderRadius(8)
    .border({ width: 1, color: this.channelType === type ? $r('app.color.pc_accent') : $r('app.color.pc_divider') })
    .onClick(() => { this.channelType = type; })
  }

  build() {
    Stack() {
      // 遮罩 (创建中禁关闭/返回, 防回调在面板销毁后仍 openChat 切会话)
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
          Text(rs('channel_info', '频道信息'))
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

        Scroll() {
          Column() {
            // 频道图标占位
            // 📢 频道图标 → SYM_MESSAGE (megaphone 无等价物, 用消息符号)
            Row() {
              SymbolGlyph(SYM_MESSAGE)
                .fontSize(32)
                .fontColor([$r('app.color.pc_text_secondary')])
            }
            .width(72)
            .height(72)
            .justifyContent(FlexAlign.Center)
            .backgroundColor($r('app.color.pc_selected_bg'))
            .borderRadius(36)
            .margin({ top: 20, bottom: 16 })

            Text(rs('channel_name_label', '频道名称')).fontSize(12).fontColor($r('app.color.pc_text_secondary')).margin({ bottom: 4 })
            TextInput({ placeholder: rs('channel_name_hint', '输入频道名称'), text: this.channelName })
              .width('80%')
              .height(44)
              .fontSize(15)
              .onChange((v: string) => { this.channelName = v; })

            // 频道类型 (私密默认 / 公开需设置 t.me 用户名)
            Text(rs('channel_type_label', '频道类型')).fontSize(12).fontColor($r('app.color.pc_text_secondary')).margin({ top: 16, bottom: 4 })
            Row() {
              this.TypeOption(rs('private_label', '私密'), 0, rs('private_desc', '仅受邀用户可见'))
              this.TypeOption(rs('public_label', '公开'), 1, rs('public_desc', '所有人可见，可设置链接'))
            }
            .width('80%')
            .justifyContent(FlexAlign.SpaceBetween)

            if (this.channelType === 1) {
              Text(rs('public_link_label', '公开链接 (t.me/用户名)'))
                .fontSize(12)
                .fontColor($r('app.color.pc_text_secondary'))
                .margin({ top: 12, bottom: 4 })
              TextInput({ placeholder: rs('public_link_hint', '5-32 位小写字母、数字或下划线'), text: this.channelUsername })
                .width('80%')
                .height(44)
                .fontSize(14)
                .onChange((v: string) => { this.channelUsername = v; })

              Text(rs('about_optional', '简介 (可选)')).fontSize(12).fontColor($r('app.color.pc_text_secondary')).margin({ top: 12, bottom: 4 })
              TextInput({ placeholder: rs('channel_about_hint', '输入频道简介'), text: this.channelDescription })
                .width('80%')
                .height(44)
                .fontSize(14)
                .onChange((v: string) => { this.channelDescription = v; })
            }

            Text(rs('channel_after_create_hint', '频道创建后可设置头像与简介'))
              .fontSize(12)
              .fontColor($r('app.color.pc_text_hint'))
              .margin({ top: 12 })

            Button(rs('create_channel', '创建频道'))
              .width('80%')
              .height(44)
              .backgroundColor($r('app.color.pc_accent'))
              .fontSize(15)
              .enabled(this.channelFormValid() && !this.busy)
              .margin({ top: 24 })
              .onClick(() => { this.createChannel(); })
          }
          .width('100%')
          .alignItems(HorizontalAlign.Center)
          // 底部留白: 公开模式表单超高滚动时, 按钮不再紧贴圆角底边 (与顶部图标 margin top 20 呼应)
          .padding({ bottom: 16 })
        }
        .width('100%')
        .layoutWeight(1)
        .scrollBar(BarState.Off)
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

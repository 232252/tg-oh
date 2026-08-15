import { TDLibService, rs } from '@tgoh/core';
import { ChatFacade } from '@tgoh/core';
import { avatarColor } from '../../ui/theme/Theme';

/** 搜索结果 (公开用户) */
interface FoundUser {
  userId: number;
  name: string;
  username: string;
}

/**
 * 添加联系人面板 (tdesktop 添加联系人对话框)
 * 输入 @用户名 → searchPublicChat → 显示用户 → 点击添加 (addContact)
 */
@ComponentV2
export struct AddContactPanel {

  @Param onClose: () => void = () => {};
  @Param onAdded: () => void = () => {};
  @Local query: string = '';
  @Local found: FoundUser | undefined = undefined;
  @Local searching: boolean = false;
  /** 手机号添加模式 */
  @Local mode: string = 'username';   // 'username' | 'phone'
  @Local phone: string = '';
  @Local firstName: string = '';
  @Local lastName: string = '';
  @Local adding: boolean = false;

  private async doSearch(): Promise<void> {
    if (this.searching) return; // 请求序号守卫: 搜索期间重复触发直接忽略 (按钮已禁用, onSubmit 仍可触发)
    const q: string = this.query.trim();
    if (q.length === 0) {
      this.getUIContext().getPromptAction().showToast({ message: rs('contact_need_username', '请输入用户名') });
      return;
    }
    this.searching = true;
    this.found = undefined;
    try {
      const name: string = q.startsWith('@') ? q.substring(1) : q;
      const res = await TDLibService.getInstance().searchPublicChat(name);
      const type = res['type'] as Record<string, Object> | undefined;
      const tType: string = type ? String(type['@type'] ?? '') : '';
      if (tType !== 'chatTypePrivate') {
        // 区分文案: searchPublicChat 命中群组/频道时原提示"未找到该用户"与实情不符 (31-contacts.md 问题#6)
        this.getUIContext().getPromptAction().showToast({ message: rs('contact_not_private', '该用户名是群组或频道，无法添加为联系人') });
        return;
      }
      const uid = type ? (type['user_id'] as number) : 0;
      // chat 对象无 user 字段, 用 getUser 取名与 usernames (tl:2385)
      let fullName: string = String(res['title'] ?? '');
      let uname: string = '';
      if (uid > 0) {
        try {
          const user = await ChatFacade.get().getUser(uid);
          const got: string = String((user['first_name'] ?? '') + ' ' + (user['last_name'] ?? '')).trim();
          if (got.length > 0) fullName = got;
          const unames = user['usernames'] as Record<string, Object> | undefined;
          const active = unames ? unames['active_usernames'] as string[] | undefined : undefined;
          uname = active !== undefined && active.length > 0 ? active[0] : '';
        } catch (e2) { /* getUser 失败回退 chat title */ }
      }
      this.found = {
        userId: uid,
        name: fullName,
        username: uname,
      };
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: rs('user_not_found', '未找到该用户') });
    } finally {
      this.searching = false;
    }
  }

  private async doAdd(): Promise<void> {
    const u = this.found;
    if (!u) return;
    if (u.userId <= 0) {
      this.getUIContext().getPromptAction().showToast({ message: rs('contact_add_failed', '无法添加该用户') });
      return;
    }
    if (this.adding) return; // 与 doAddPhone 一致的防重复请求
    this.adding = true;
    try {
      // 全名拆分 firstName/lastName, 联系人列表姓名才规范
      const parts: string[] = u.name.split(' ');
      const last: string = parts.slice(1).join(' ').trim();
      await TDLibService.getInstance().addContact(u.userId, parts[0], last);
      this.getUIContext().getPromptAction().showToast({ message: rs('contact_added', '已添加联系人') });
      this.onAdded();
      this.onClose();
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: rs('add_failed', '添加失败') });
    } finally {
      this.adding = false;
    }
  }

  /** 按手机号添加联系人 (importContacts) */
  private async doAddPhone(): Promise<void> {
    const p = this.phone.trim();
    if (p.length === 0) {
      this.getUIContext().getPromptAction().showToast({ message: rs('contact_need_phone', '请输入手机号') });
      return;
    }
    this.adding = true;
    try {
      const res = await TDLibService.getInstance().importContact(p, this.firstName.trim(), this.lastName.trim());
      // importContacts 对未注册号码不抛错, 返回空 user_ids —
      // 不检查会误报"已添加联系人" (tdesktop 对应"未加入 Telegram"分支, add_contact_box.cpp:491-496)
      const ids = res['user_ids'] as number[] | undefined;
      if (ids === undefined || ids.length === 0) {
        this.getUIContext().getPromptAction().showToast({ message: rs('contact_not_on_tg', '该号码未加入 Telegram, 请核对后重试') });
        return; // 保留表单 (含已填号码), 用户可修改后重试
      }
      this.getUIContext().getPromptAction().showToast({ message: rs('contact_added', '已添加联系人') });
      this.onAdded();
      this.onClose();
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: rs('add_failed', '添加失败') });
    } finally {
      this.adding = false;
    }
  }

  build() {
    Stack() {
      // 遮罩
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor($r('app.color.pc_overlay'))
        .onClick(() => { this.onClose(); })

      // 卡片
      Column() {
        Text(rs('add_contact', '添加联系人'))
          .fontSize(16)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.pc_text'))
        // 用户名 / 手机号 切换
        Row() {
          Text(rs('username', '用户名'))
            .fontSize(13)
            .fontColor(this.mode === 'username' ? Color.White : $r('app.color.pc_text_secondary'))
            .backgroundColor(this.mode === 'username' ? $r('app.color.pc_accent') : $r('app.color.pc_hover'))
            .padding({ left: 14, right: 14, top: 5, bottom: 5 })
            .borderRadius(14)
            .onClick(() => {
              this.mode = 'username';
              // 切模式清另一模式输入与 found (31-contacts.md 问题#5: 残留旧结果点"添加"会加错用户)
              this.phone = '';
              this.firstName = '';
              this.lastName = '';
              this.found = undefined;
            })
          Text(rs('contact_phone_hint', '手机号'))
            .fontSize(13)
            .fontColor(this.mode === 'phone' ? Color.White : $r('app.color.pc_text_secondary'))
            .backgroundColor(this.mode === 'phone' ? $r('app.color.pc_accent') : $r('app.color.pc_hover'))
            .padding({ left: 14, right: 14, top: 5, bottom: 5 })
            .borderRadius(14)
            .margin({ left: 8 })
            .onClick(() => {
              this.mode = 'phone';
              // 切模式清另一模式输入与 found (31-contacts.md 问题#5)
              this.query = '';
              this.found = undefined;
            })
        }
        .width('100%')
        .margin({ top: 12 })

        if (this.mode === 'phone') {
          // 手机号+名+姓 表单 (tdesktop AddContactBox)
          TextInput({ text: this.phone, placeholder: rs('contact_phone_placeholder', '手机号 (含国家区号)') })
            .fontSize(14)
            .height(40)
            .margin({ top: 12 })
            .type(InputType.PhoneNumber)
            .onChange((v: string) => { this.phone = v; })
          TextInput({ text: this.firstName, placeholder: rs('contact_first_name', '名') })
            .fontSize(14)
            .height(40)
            .margin({ top: 8 })
            .onChange((v: string) => { this.firstName = v; })
          TextInput({ text: this.lastName, placeholder: rs('contact_last_name', '姓') })
            .fontSize(14)
            .height(40)
            .margin({ top: 8 })
            .onChange((v: string) => { this.lastName = v; })
          Button(this.adding ? rs('adding', '添加中…') : rs('add_contact', '添加联系人'))
            .fontSize(13)
            .fontColor(Color.White)
            .backgroundColor($r('app.color.pc_accent'))
            .width('100%')
            .height(36)
            .margin({ top: 10 })
            .enabled(!this.adding)
            .onClick(() => { this.doAddPhone(); })
        } else {
        TextInput({ text: this.query, placeholder: rs('contact_username_placeholder', '输入用户名 (如 @username)') })
          .fontSize(14)
          .height(40)
          .margin({ top: 12 })
          .onChange((v: string) => {
            this.query = v;
            // 改输入后旧搜索结果不得保留 (31-contacts.md 问题#5: 残留旧 found 点"添加"会加错用户)
            this.found = undefined;
          })
          .onSubmit(() => { this.doSearch(); })
        Button(this.searching ? rs('searching', '搜索中…') : rs('search_hint', '搜索'))
          .fontSize(13)
          .fontColor(Color.White)
          .backgroundColor($r('app.color.pc_accent'))
          .width('100%')
          .height(36)
          .margin({ top: 10 })
          .enabled(!this.searching)
          .onClick(() => { this.doSearch(); })

        // 搜索结果
        if (this.found !== undefined) {
          Row() {
            Text(this.found.name.length > 0 ? this.found.name.charAt(0) : '?')
              .width(36)
              .height(36)
              .fontSize(14)
              .fontColor(Color.White)
              .textAlign(TextAlign.Center)
              .backgroundColor(avatarColor(this.found.userId))
              .borderRadius(18)
            Column() {
              Text(this.found.name)
                .fontSize(14)
                .fontColor($r('app.color.pc_text'))
                .maxLines(1)
              Text(this.found.username.length > 0 ? '@' + this.found.username : '')
                .fontSize(11)
                .fontColor($r('app.color.pc_text_hint'))
                .maxLines(1)
            }
            .layoutWeight(1)
            .margin({ left: 10 })
            .alignItems(HorizontalAlign.Start)

            Text(rs('add', '添加'))
              .fontSize(12)
              .fontColor(Color.White)
              .padding({ left: 14, right: 14, top: 6, bottom: 6 })
              .backgroundColor($r('app.color.pc_accent'))
              .borderRadius(12)
              .onClick(() => { this.doAdd(); })
          }
          .width('100%')
          .padding({ top: 16 })
        }
        }
      }
      .width('100%')
      .constraintSize({ maxWidth: 340 })
      .padding(20)
      .backgroundColor($r('app.color.pc_header'))
      .borderRadius(12)
      .shadow({ radius: 32, color: $r('app.color.pc_shadow') })
      .alignItems(HorizontalAlign.Start)
    }
    .width('100%')
    .height('100%')
  }
}

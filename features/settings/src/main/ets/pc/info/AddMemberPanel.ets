import { TDLibService, TDError } from '@tgoh/core';
import { ChatFacade } from '@tgoh/core';
import { avatarColor } from '@tgoh/uicomponents';


interface SearchUser {
  userId: number;
  title: string;
  username: string;
}


interface ContactItem {
  userId: number;
  title: string;
  username: string;
}

/** 联系人列表数据源 (R38 FIX-10: LazyForEach 只渲染可视区, 联系人可达数百上千条; 整表替换经 update 同步) */
class ContactsDataSource implements IDataSource {
  private items: ContactItem[] = [];
  private listeners: DataChangeListener[] = [];

  totalCount(): number {
    return this.items.length;
  }

  getData(index: number): ContactItem {
    return this.items[index];
  }

  registerDataChangeListener(listener: DataChangeListener): void {
    // 重复注册去重 (if/else 重建窗口期 LazyForEach 可能对同一实例重复注册, 对齐 HistoryDataSource)
    if (this.listeners.indexOf(listener) >= 0) {
      return;
    }
    this.listeners.push(listener);
  }

  unregisterDataChangeListener(listener: DataChangeListener): void {
    const idx = this.listeners.indexOf(listener);
    if (idx >= 0) {
      this.listeners.splice(idx, 1);
    }
  }

  /** 整表同步 (loadContacts 完成/失败清空共用; onDataReloaded 仅重建可视区行) */
  update(items: ContactItem[]): void {
    this.items = items;
    for (const l of this.listeners) {
      l.onDataReloaded();
    }
  }
}

/** 搜索结果数据源 (清尾波: ForEach → LazyForEach, 契约 §2.1.D 搜索结果属必迁类别; 与 ContactsDataSource 同款, 整表替换经 update 同步) */
class SearchResultDataSource implements IDataSource {
  private items: SearchUser[] = [];
  private listeners: DataChangeListener[] = [];

  totalCount(): number {
    return this.items.length;
  }

  getData(index: number): SearchUser {
    return this.items[index];
  }

  registerDataChangeListener(listener: DataChangeListener): void {
    // 重复注册去重 (if/else 重建窗口期 LazyForEach 可能对同一实例重复注册, 对齐 ContactsDataSource)
    if (this.listeners.indexOf(listener) >= 0) {
      return;
    }
    this.listeners.push(listener);
  }

  unregisterDataChangeListener(listener: DataChangeListener): void {
    const idx = this.listeners.indexOf(listener);
    if (idx >= 0) {
      this.listeners.splice(idx, 1);
    }
  }

  /** 整表同步 (doSearch 完成/失败清空共用; onDataReloaded 仅重建可视区行) */
  update(items: SearchUser[]): void {
    this.items = items;
    for (const l of this.listeners) {
      l.onDataReloaded();
    }
  }
}

/** 联系人勾选行 (R38 FIX-10: LazyForEach 行组件 — hover 高亮自持;
 *  勾选态经 @Param selected 单向同步: 父 toggleSelect 更新 @Local selectedIds → 父重渲染 → 行 @Param 刷新;
 *  原 ForEach 行原样提取, 视觉/交互零变化; @ReusableV2 复用 (契约 §2.1.D), hover 随 aboutToReuse 清零) */
@ComponentV2
@ReusableV2
struct ContactRow {
  @Param item: ContactItem = { userId: 0, title: '', username: '' };
  @Param selected: boolean = false;
  @Param onToggle: () => void = () => {};
  @Local hovered: boolean = false;

  /** @ReusableV2 复用钩子: @Local 不随复用自动重置 (契约 §2.1.D aboutToReuse 全量重置) */
  aboutToReuse(): void {
    this.hovered = false;
  }

  build() {
    Row() {
      // 复选框
      Text(this.selected ? '✓' : '')
        .width(18)
        .height(18)
        .fontSize(12)
        .fontColor(Color.White)
        .textAlign(TextAlign.Center)
        .borderRadius(4)
        .border({ width: 1.5, color: this.selected ? $r('app.color.pc_accent') : $r('app.color.pc_text_hint') })
        .backgroundColor(this.selected ? $r('app.color.pc_accent') : Color.Transparent)
        .margin({ right: 10 })
      Text(this.item.title.length > 0 ? this.item.title.charAt(0) : '?')
        .width(36)
        .height(36)
        .fontSize(14)
        .fontColor(Color.White)
        .textAlign(TextAlign.Center)
        .backgroundColor(avatarColor(this.item.userId))
        .borderRadius(18)
      Column() {
        Text(this.item.title)
          .fontSize(13)
          .fontColor($r('app.color.pc_text'))
          .maxLines(1)
        Text(this.item.username.length > 0 ? '@' + this.item.username : '')
          .fontSize(11)
          .fontColor($r('app.color.pc_text_hint'))
          .maxLines(1)
      }
      .layoutWeight(1)
      .margin({ left: 10 })
      .alignItems(HorizontalAlign.Start)
    }
    .width('100%')
    .height(52)
    .padding({ left: 12, right: 12 })
    .backgroundColor(this.hovered ? $r('app.color.pc_hover') : Color.Transparent)
    .onHover((h: boolean) => { this.hovered = h; })
    .animation({ duration: 120, curve: Curve.EaseOut })
    .onClick(() => { this.onToggle(); })
  }
}


 /**
 * 添加成员面板 (tdesktop AddMember 对话框的鸿蒙实现)
 * - Tab「搜索」: 输入用户名/@链接 → searchContacts → 结果显示 → 点击添加 (addChatMember)
 * - Tab「联系人」: getContacts 联系人列表多选 → 循环 addChatMember 批量添加 (成功/失败计数)
 * - 隐私失败: USER_PRIVACY_RESTRICTED / GROUPS_TOO_PRIVACY_RESTRICTED 给出中文说明
 */
@ComponentV2
export struct AddMemberPanel {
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
  @Param onClose: () => void = () => {};
  @Param onAdded: () => void = () => {};
  @Local tab: number = 0;                    // 0=用户名搜索 1=联系人
  @Local query: string = '';
  @Local results: SearchUser[] = [];
  @Local searching: boolean = false;
  @Local hoveredId: number = -1;
  @Local contacts: ContactItem[] = [];
  @Local selectedIds: number[] = [];
  @Local loadingContacts: boolean = false;
  @Local contactsFailed: boolean = false;
  @Local batchAdding: boolean = false;
  
  /** 联系人 LazyForEach 数据源 (与 @State contacts 双写同步: contacts 驱动空态/批量添加, ds 驱动行渲染) */
  private contactsDs: ContactsDataSource = new ContactsDataSource();
  /** 搜索结果 LazyForEach 数据源 (与 @Local results 双写同步: results 驱动空态判断, ds 驱动行渲染) */
  private searchResultDs: SearchResultDataSource = new SearchResultDataSource();
  
  private contactsLoaded: boolean = false;
  
  private disposed: boolean = false;

  aboutToDisappear(): void {
    this.disposed = true;
  }

  
  private async loadContacts(): Promise<void> {
    if (this.loadingContacts) return;
    this.loadingContacts = true;
    this.contactsFailed = false;
    try {
      const res = await TDLibService.getInstance().getContacts();
      const userIds = res['user_ids'] as number[];
      const list: ContactItem[] = [];
      if (userIds && userIds.length > 0) {
        for (let i = 0; i < userIds.length; i += 16) {
          const batch: number[] = userIds.slice(i, i + 16);
          const promises: Promise<ContactItem | undefined>[] = batch.map(async (id: number): Promise<ContactItem | undefined> => {
            try {
              const u = await ChatFacade.get().getUser(id);
              const unames = u['usernames'] as Record<string, Object> | undefined;
              const active = unames ? unames['active_usernames'] as string[] | undefined : undefined;
              const firstName = String(u['first_name'] ?? '');
              const lastName = String(u['last_name'] ?? '');
              const title = (firstName + ' ' + lastName).trim();
              return {
                userId: id,
                title: title.length > 0 ? title : this.rs('unknown_user', '未知用户'),
                username: active !== undefined && active.length > 0 ? active[0] : '',
              };
            } catch (e2) {
              return undefined;
            }
          });
          const batchResult: (ContactItem | undefined)[] = await Promise.all(promises);
          for (const item of batchResult) {
            if (item !== undefined) list.push(item);
          }
        }
        list.sort((a: ContactItem, b: ContactItem): number => {
          return a.title.localeCompare(b.title);
        });
      }
      if (this.disposed) return; // getUser 分批解析期间面板可能已关闭: 写前复查 (doSearch 同款)
      this.contacts = list;
      this.contactsDs.update(this.contacts);
      this.contactsLoaded = true;
    } catch (e) {
      if (this.disposed) return; // 面板已关闭: 不再置失败态
      this.contactsFailed = true;
    } finally {
      if (!this.disposed) {
        this.loadingContacts = false;
      }
    }
  }

  private selectedCount(): number {
    return this.selectedIds.length;
  }

  private isSelected(userId: number): boolean {
    return this.selectedIds.indexOf(userId) >= 0;
  }

  private toggleSelect(userId: number): void {
    const idx = this.selectedIds.indexOf(userId);
    if (idx >= 0) {
      const next: number[] = this.selectedIds.slice();
      next.splice(idx, 1);
      this.selectedIds = next;
    } else {
      this.selectedIds = this.selectedIds.concat([userId]);
    }
  }

  
  private async addOne(userId: number): Promise<number> {
    try {
      await TDLibService.getInstance().addChatMember(this.chatId, userId);
      return 0;
    } catch (e) {
      const err = e as TDError;
      const msg: string = err !== undefined && err !== null ? (err.message ?? '') : '';
      if (msg.indexOf('USER_PRIVACY_RESTRICTED') >= 0 || msg.indexOf('GROUPS_TOO_PRIVACY_RESTRICTED') >= 0) {
        return 1;
      }
      return 2;
    }
  }

  private async doSearch(): Promise<void> {
    if (this.searching) return; // 回车/按钮连发守卫, 避免并发搜索旧响应覆盖新结果
    const q: string = this.query.trim();
    if (q.length === 0) return;
    this.searching = true;
    this.results = [];
    try {
      const name: string = q.startsWith('@') ? q.substring(1) : q;
      // F20: searchChats 仅搜本地已知会话 → searchContacts (tl:14324, 服务端联系人搜索;
      // 返回 Users{user_ids}, 直接得 userId, 不再用 chatId 冒充 userId 添加); Y02a 收敛走封装
      const res = await TDLibService.getInstance().searchContacts(name, 10);
      if (this.disposed) return; // 面板已关闭, 丢弃后续渲染/toast
      const userIds = res['user_ids'] as number[] | undefined;
      const list: SearchUser[] = [];
      if (userIds) {
        for (const uid of userIds.slice(0, 10)) {
          // H1b: 联系人搜索仅返回 id, getUser 解析姓名/usernames (tl:2385), 限制请求数
          let username: string = '';
          let title: string = this.rs('user', '用户 ') + String(uid);
          try {
            const u = await ChatFacade.get().getUser(uid);
            const unames = u['usernames'] as Record<string, Object> | undefined;
            const active = unames ? unames['active_usernames'] as string[] | undefined : undefined;
            username = active !== undefined && active.length > 0 ? active[0] : '';
            const firstName = String(u['first_name'] ?? '');
            const lastName = String(u['last_name'] ?? '');
            title = (firstName + ' ' + lastName).trim();
            if (title.length === 0) title = this.rs('user', '用户 ') + String(uid);
          } catch (e2) { /* 忽略 */ } 
          list.push({
            userId: uid,
            title: title,
            username: username,
          });
        }
      }
      if (this.disposed) return; // getUser 逐条解析循环期间面板可能已关闭: 写前复查, 丢弃结果 (G 系列双守卫范式)
      this.results = list;
      this.searchResultDs.update(list); // 双写同步, ds 驱动行渲染 (与联系人 tab 同款)
      if (list.length === 0) {
        this.getUIContext().getPromptAction().showToast({ message: this.rs('user_not_found', '未找到该用户') });
      }
    } catch (e) {
      if (this.disposed) return; // 面板已关闭: 不再弹 toast (GiftPanel 同款)
      this.getUIContext().getPromptAction().showToast({ message: this.rs('history_search_failed', '搜索失败') });
    } finally {
      if (!this.disposed) {
        this.searching = false;
      }
    }
  }

  
  private async doAdd(u: SearchUser): Promise<void> {
    const code = await this.addOne(u.userId);
    if (this.disposed) return; // addChatMember 在途期间面板已关闭: 丢弃 toast/回调 (GiftPanel 同款)
    if (code === 0) {
      this.getUIContext().getPromptAction().showToast({ message: this.rs('member_request_sent', '已发送添加请求') });
      this.onAdded();
      this.onClose();
    } else if (code === 1) {
      this.getUIContext().getPromptAction().showToast({ message: this.rs('member_privacy_blocked', '对方隐私设置不允许添加到该群组') });
    } else {
      this.getUIContext().getPromptAction().showToast({ message: this.rs('add_failed', '添加失败') });
    }
  }

  
  private async doBatchAdd(): Promise<void> {
    const targets: ContactItem[] = [];
    for (let i = 0; i < this.contacts.length; i++) {
      if (this.isSelected(this.contacts[i].userId)) {
        targets.push(this.contacts[i]);
      }
    }
    if (targets.length === 0) return;
    this.batchAdding = true;
    let ok = 0;
    let fail = 0;
    let privacy = 0;
    // 分片并发 (每批 8 个 addChatMember 并行, 缩短批量添加总时长; TDLib 内部自行排队限速,
    // 不会因并发打爆请求); 面板卸载时放弃后续批次 (同原串行逐条语义)
    const BATCH = 8;
    for (let i = 0; i < targets.length; i += BATCH) {
      if (this.disposed) return; // 面板已卸载, 停止后续添加
      const codes: number[] = await Promise.all(
        targets.slice(i, i + BATCH).map((t: ContactItem): Promise<number> => this.addOne(t.userId)));
      for (const code of codes) {
        if (code === 0) {
          ok++;
        } else {
          fail++;
          if (code === 1) privacy++;
        }
      }
    }
    if (this.disposed) return; // 最后一批 await 期间面板可能已卸载: 丢弃收尾状态/toast/onAdded
    this.selectedIds = [];
    this.batchAdding = false;
    if (ok > 0) this.onAdded();
    let msg = this.rs('added', '已添加 ') + ok + this.rs('unit_people', ' 人');
    if (fail > 0) msg += '，' + fail + this.rs('member_add_failed_suffix', ' 人失败');
    if (privacy > 0) msg += this.rs('member_privacy_partial', '（部分因隐私设置无法添加）');
    this.getUIContext().getPromptAction().showToast({ message: msg });
  }

  build() {
    Stack() {
      // 遮罩 (批量添加中禁用关闭, 避免中途关闭丢状态)
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor($r('app.color.pc_overlay'))
        .onClick(() => { if (!this.batchAdding) { this.onClose(); } })

      // 卡片
      Column() {
        Text(this.rs('member_add', '添加成员'))
          .fontSize(16)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.pc_text'))

        // 来源切换: 搜索 / 联系人
        Row() {
          Text(this.rs('search_hint', '搜索'))
            .fontSize(13)
            .fontColor(this.tab === 0 ? $r('app.color.pc_accent') : $r('app.color.pc_text_hint'))
            .fontWeight(this.tab === 0 ? FontWeight.Medium : FontWeight.Normal)
            .padding({ left: 14, right: 14, top: 6, bottom: 6 })
            .onClick(() => {
              this.tab = 0;
              this.hoveredId = -1; // 切换来源时清残留悬停高亮 (两 tab 共用 hoveredId)
            })
          Text(this.rs('contacts_title', '联系人'))
            .fontSize(13)
            .fontColor(this.tab === 1 ? $r('app.color.pc_accent') : $r('app.color.pc_text_hint'))
            .fontWeight(this.tab === 1 ? FontWeight.Medium : FontWeight.Normal)
            .padding({ left: 14, right: 14, top: 6, bottom: 6 })
            .onClick(() => {
              this.tab = 1;
              this.hoveredId = -1;
              // 懒加载: 首次切入才拉取联系人, 避免打开面板即大 IO
              if (!this.contactsLoaded) {
                this.loadContacts();
              }
            })
        }
        .width('100%')
        .margin({ top: 8 })

        if (this.tab === 0) {
          // ===== 用户名搜索 (原有流程) =====
          TextInput({ text: this.query, placeholder: this.rs('member_username_hint', '输入用户名 (如 @username)') })
            .fontSize(14)
            .height(40)
            .margin({ top: 12 })
            .onChange((v: string) => { this.query = v; })
            .onSubmit(() => { this.doSearch(); })
          Button(this.searching ? this.rs('searching', '搜索中…') : this.rs('search_hint', '搜索'))
            .fontSize(13)
            .fontColor(Color.White)
            .backgroundColor($r('app.color.pc_accent'))
            .width('100%')
            .height(36)
            .margin({ top: 10 })
            .enabled(!this.searching)
            .onClick(() => { this.doSearch(); })

          // 搜索结果 (清尾波: ForEach → LazyForEach, 契约 §2.1.D; 业务 key userId, 行内容原样, 视觉零变化)
          if (this.results.length > 0) {
            List() {
              LazyForEach(this.searchResultDs, (u: SearchUser) => {
                ListItem() {
                  Row() {
                    Text(u.title.length > 0 ? u.title.charAt(0) : '?')
                      .width(36)
                      .height(36)
                      .fontSize(14)
                      .fontColor(Color.White)
                      .textAlign(TextAlign.Center)
                      .backgroundColor(avatarColor(u.userId))
                      .borderRadius(18)
                    Column() {
                      Text(u.title)
                        .fontSize(13)
                        .fontColor($r('app.color.pc_text'))
                        .maxLines(1)
                      Text(u.username.length > 0 ? '@' + u.username : '')
                        .fontSize(11)
                        .fontColor($r('app.color.pc_text_hint'))
                        .maxLines(1)
                    }
                    .layoutWeight(1)
                    .margin({ left: 10 })
                    .alignItems(HorizontalAlign.Start)

                    Text(this.rs('add', '添加'))
                      .fontSize(12)
                      .fontColor(Color.White)
                      .padding({ left: 12, right: 12, top: 5, bottom: 5 })
                      .backgroundColor($r('app.color.pc_accent'))
                      .borderRadius(12)
                  }
                  .width('100%')
                  .height(52)
                  .padding({ left: 12, right: 12 })
                  .backgroundColor(this.hoveredId === u.userId ? $r('app.color.pc_hover') : Color.Transparent)
                  .onHover((h: boolean) => { this.hoveredId = h ? u.userId : -1; })
                  .animation({ duration: 120, curve: Curve.EaseOut })
                  .onClick(() => { this.doAdd(u); })
                }
              }, (u: SearchUser) => String(u.userId))
            }
            .width('100%')
            .height(240)
            .margin({ top: 10 })
            .scrollBar(BarState.Off)
          }
        } else {
          // ===== 联系人批量添加 =====
          if (this.loadingContacts) {
            Column() {
              Text(this.rs('loading', '加载中…'))
                .fontSize(14)
                .fontColor($r('app.color.pc_text_hint'))
            }
            .width('100%')
            .height(240)
            .justifyContent(FlexAlign.Center)
            .margin({ top: 10 })
          } else if (this.contactsFailed) {
            Column() {
              Text(this.rs('member_contacts_load_failed', '联系人加载失败，点击重试'))
                .fontSize(14)
                .fontColor($r('app.color.pc_text_hint'))
                .onClick(() => { this.loadContacts(); })
            }
            .width('100%')
            .height(240)
            .justifyContent(FlexAlign.Center)
            .margin({ top: 10 })
          } else if (this.contacts.length === 0) {
            Column() {
              Text(this.rs('no_contacts', '暂无联系人'))
                .fontSize(14)
                .fontColor($r('app.color.pc_text_hint'))
            }
            .width('100%')
            .height(240)
            .justifyContent(FlexAlign.Center)
            .margin({ top: 10 })
          } else {
            List() {
              LazyForEach(this.contactsDs, (c: ContactItem) => {
                ListItem() {
                  ContactRow({
                    item: c,
                    selected: this.isSelected(c.userId),
                    onToggle: () => { this.toggleSelect(c.userId); }
                  })
                }
              }, (c: ContactItem) => String(c.userId))
            }
            .width('100%')
            .height(240)
            .margin({ top: 10 })
            .scrollBar(BarState.Off)

            // 批量添加按钮 (添加中禁用防重复)
            Button(this.batchAdding ? this.rs('adding', '添加中…') : this.rs('add', '添加 ') + this.selectedCount() + this.rs('unit_people', ' 人'))
              .fontSize(13)
              .fontColor(Color.White)
              .backgroundColor($r('app.color.pc_accent'))
              .width('100%')
              .height(36)
              .margin({ top: 10 })
              .enabled(!this.batchAdding && this.selectedCount() > 0)
              .onClick(() => { this.doBatchAdd(); })
          }
        }
      }
      .width('90%')
      .constraintSize({ maxWidth: 340, minWidth: 300 })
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
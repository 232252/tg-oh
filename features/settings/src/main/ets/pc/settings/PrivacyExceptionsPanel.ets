import { TDLibService } from '@tgoh/core';
import { ChatFacade } from '@tgoh/core';
import { tdUserToTGUser } from '@tgoh/core';
import { TGUser } from '@tgoh/core';
import { avatarColor } from '@tgoh/uicomponents';


interface ExceptItem {
  userId: number;
  name: string;
}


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


/** 联系人勾选行 (悬停高亮自持: LazyForEach 行组件不随父级 @State 重渲染, 与 AddMemberPanel.ContactRow 同款;
 *  @ReusableV2 复用 (契约 §2.1.D), hover 随 aboutToReuse 清零) */
@ComponentV2
@ReusableV2
struct ExcContactRow {
  @Param item: ContactItem = { userId: 0, title: '', username: '' };
  @Param addLabel: string = '';
  @Param onAdd: () => void = () => {};
  @Local hovered: boolean = false;

  /** @ReusableV2 复用钩子: @Local 不随复用自动重置 (契约 §2.1.D aboutToReuse 全量重置) */
  aboutToReuse(): void {
    this.hovered = false;
  }

  build() {
    Row() {
      Text(this.item.title.length > 0 ? this.item.title.charAt(0) : '?')
        .width(30)
        .height(30)
        .fontSize(12)
        .fontColor(Color.White)
        .textAlign(TextAlign.Center)
        .backgroundColor(avatarColor(this.item.userId))
        .borderRadius(15)
      Column() {
        Text(this.item.title)
          .fontSize(13)
          .fontColor($r('app.color.pc_text'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        Text(this.item.username.length > 0 ? '@' + this.item.username : '')
          .fontSize(11)
          .fontColor($r('app.color.pc_text_hint'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .layoutWeight(1)
      .margin({ left: 10 })
      .alignItems(HorizontalAlign.Start)

      Text(this.addLabel)
        .fontSize(12)
        .fontColor(Color.White)
        .padding({ left: 12, right: 12, top: 5, bottom: 5 })
        .backgroundColor($r('app.color.pc_accent'))
        .borderRadius(12)
    }
    .width('100%')
    .height(48)
    .padding({ left: 8, right: 8 })
    .backgroundColor(this.hovered ? $r('app.color.pc_hover') : Color.Transparent)
    .onHover((h: boolean) => { this.hovered = h; })
    .animation({ duration: 120, curve: Curve.EaseOut })
    .onClick(() => { this.onAdd(); })
  }
}


/** 联系人 LazyForEach 数据源 (R38 FIX-10: 只渲染可视区, 与 AddMemberPanel 同款) */
class ExcContactsDataSource implements IDataSource {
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


/** 例外用户行 (原 ForEach 行视觉原样提取; 补 hover 高亮自持 (行级 @Local, 复用 aboutToReuse 手动清零),
 *  与同面板搜索/联系人行及 BlockedUsersPanel.BlockedUserRow 一致; @ReusableV2 复用 (契约 §2.1.D)) */
@ComponentV2
@ReusableV2
struct ExcItemRow {
  @Param item: ExceptItem = { userId: 0, name: '' };
  @Param removeLabel: string = '';
  @Param onRemove: () => void = () => {};
  @Local hovered: boolean = false;

  /** @ReusableV2 复用钩子: @Local 不随复用自动重置 (契约 §2.1.D aboutToReuse 全量重置) */
  aboutToReuse(): void {
    this.hovered = false;
  }

  build() {
    Row() {
      Text(this.item.name.length > 0 ? this.item.name.charAt(0) : '?')
        .width(30)
        .height(30)
        .fontSize(12)
        .fontColor(Color.White)
        .textAlign(TextAlign.Center)
        .backgroundColor(avatarColor(this.item.userId))
        .borderRadius(15)
      Text(this.item.name)
        .fontSize(13)
        .fontColor($r('app.color.pc_text'))
        .layoutWeight(1)
        .margin({ left: 10 })
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
      Text(this.removeLabel)
        .fontSize(12)
        .fontColor($r('app.color.pc_red'))
        .padding({ left: 10, right: 10, top: 5, bottom: 5 })
        .borderRadius(6)
        .backgroundColor($r('app.color.pc_hover'))
        .onClick(() => { this.onRemove(); })
    }
    .width('100%')
    .height(44)
    .padding({ left: 8, right: 8 })
    .backgroundColor(this.hovered ? $r('app.color.pc_hover') : Color.Transparent)
    .onHover((h: boolean) => { this.hovered = h; })
    .animation({ duration: 120, curve: Curve.EaseOut })
  }
}


/** 例外用户 LazyForEach 数据源 (契约 §2.1.D: 例外列表可超 50 条, 必过 LazyForEach 关;
 *  与面板 @Local items 双写同步 (items 驱动计数/空态, ds 驱动行渲染), 同 BlockedUsersPanel 先例;
 *  加载整表 onDataReloaded / 单条添加 onDataAdd / 移除 onDataDelete 增量通知) */
class ExcItemsDataSource implements IDataSource {
  private items: ExceptItem[] = [];
  private listeners: DataChangeListener[] = [];

  totalCount(): number {
    return this.items.length;
  }

  getData(index: number): ExceptItem {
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

  /** 整表替换 (loadRules 完成共用; onDataReloaded 仅重建可视区行) */
  update(items: ExceptItem[]): void {
    this.items = items;
    for (const l of this.listeners) {
      l.onDataReloaded();
    }
  }

  /** 尾部单条追加 (addToItems; onDataAdd 增量建行, 不重建既有行) */
  add(item: ExceptItem): void {
    this.items = this.items.concat([item]);
    for (const l of this.listeners) {
      l.onDataAdd(this.items.length - 1);
    }
  }

  /** 按 id 单条删除 (removeFromItems; onDataDelete 增量删除) */
  removeById(id: number): void {
    for (let i = 0; i < this.items.length; i++) {
      if (this.items[i].userId === id) {
        this.items.splice(i, 1);
        for (const l of this.listeners) {
          l.onDataDelete(i);
        }
        return;
      }
    }
  }
}


/**
 * 隐私例外编辑面板 (R49 F37, R48 A27 P2-2: 例外列表无本端编辑 UI)
 * - 例外极性随主规则: 主规则=RestrictAll (无人) → 例外=userPrivacySettingRuleAllowUsers (始终共享);
 *   否则 (所有人/联系人) → userPrivacySettingRuleRestrictUsers (永不共享) (tl:40339/40415, user_ids)
 * - 成员选择复用 AddMemberPanel 范式: Tab「搜索」(searchContacts) / Tab「联系人」(getContacts),
 *   单行点击即加入本地例外列表; 例外列表行「移除」; 编辑先本地后「保存」一次性提交
 * - 保存: setUserPrivacySettingRules 整体提交, 仅替换本极性用户例外规则, 保留主规则与
 *   其余例外 (反极性用户规则/AllowChatMembers 等), 与 PrivacyPanel.saveRule 合并语义一致
 */
@ComponentV2
export struct PrivacyExceptionsPanel {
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
  @Param setting: string = '';
  @Param settingLabel: string = '';
  @Param onClose: () => void = () => {};
  @Param onSaved: () => void = () => {};
  @Local items: ExceptItem[] = [];
  @Local loading: boolean = true;
  @Local loadFailed: boolean = false;
  @Local tab: number = 0;                    // 0=用户名搜索 1=联系人
  @Local query: string = '';
  @Local results: SearchUser[] = [];
  @Local searching: boolean = false;
  @Local hoveredId: number = -1;
  @Local contacts: ContactItem[] = [];
  @Local loadingContacts: boolean = false;
  @Local contactsFailed: boolean = false;
  @Local saving: boolean = false;

  /** 例外规则类型: 由主规则极性决定 (RestrictAll→AllowUsers, 其余→RestrictUsers);
   *  @Local 以便加载完成后说明文字随极性刷新 */
  @Local exceptionType: string = 'userPrivacySettingRuleRestrictUsers';

  private mainType: string = 'userPrivacySettingRuleAllowAll';

  /** 打开面板时拉取的规则集 (保存时合并用, 与 PrivacyPanel.ruleCache 同模式) */
  private loadedRules: Record<string, Object>[] = [];

  /** 联系人 LazyForEach 数据源 (与 AddMemberPanel 同款双写: contacts 驱动空态, ds 驱动行渲染) */
  private contactsDs: ExcContactsDataSource = new ExcContactsDataSource();

  /** 例外用户 LazyForEach 数据源 (双写同步: items 驱动计数/空态, excDs 驱动行渲染; 见类注释) */
  private excDs: ExcItemsDataSource = new ExcItemsDataSource();

  private contactsLoaded: boolean = false;

  private disposed: boolean = false;

  aboutToDisappear(): void {
    this.disposed = true;
  }

  aboutToAppear(): void {
    this.loadRules();
  }

  private async loadRules(): Promise<void> {
    this.loading = true;
    this.loadFailed = false;
    try {
      const res = await TDLibService.getInstance().getUserPrivacySettingRules(this.setting);
      if (this.disposed) return;
      this.loadedRules = (res['rules'] as Record<string, Object>[] | undefined) ?? [];
      // 主规则决定例外极性 (与 PrivacyPanel.ruleIndex 同款遍历: 例外规则混排时不取 rules[0])
      let main: string = 'userPrivacySettingRuleAllowAll';
      for (const r of this.loadedRules) {
        const t = r['@type'] as string;
        if (t === 'userPrivacySettingRuleAllowAll'
          || t === 'userPrivacySettingRuleAllowContacts'
          || t === 'userPrivacySettingRuleRestrictAll') {
          main = t;
          break;
        }
      }
      this.mainType = main;
      this.exceptionType = main === 'userPrivacySettingRuleRestrictAll'
        ? 'userPrivacySettingRuleAllowUsers'
        : 'userPrivacySettingRuleRestrictUsers';
      const ids: number[] = [];
      for (const r of this.loadedRules) {
        if ((r['@type'] as string) === this.exceptionType) {
          const uids = r['user_ids'] as number[] | undefined;
          if (uids) {
            for (const id of uids) ids.push(id);
          }
        }
      }
      const resolved = await this.resolveUsers(ids);
      if (this.disposed) return; // 面板已关闭: 丢弃解析结果, 避免关闭后无谓重渲染 (与 doSearch:320 同款复查)
      this.items = resolved;
      this.excDs.update(resolved); // 行渲染数据源同步 (双写, 见 excDs 注释)
    } catch (e) {
      this.loadFailed = true;
    } finally {
      this.loading = false;
    }
  }

  /** 批量取名 (getUser, 5 并发/批, 与 BlockedUsersPanel.resolveUsers 同款) */
  private async resolveUsers(ids: number[]): Promise<ExceptItem[]> {
    const list: ExceptItem[] = [];
    const B = 5;
    for (let i = 0; i < ids.length; i += B) {
      const batch: Promise<ExceptItem | null>[] = ids.slice(i, i + B).map(
        async (uid: number): Promise<ExceptItem | null> => {
          try {
            const u = await ChatFacade.get().getUser(uid);
            const tg: TGUser = tdUserToTGUser(u);
            const name: string = (tg.firstName + ' ' + tg.lastName).trim();
            return { userId: uid, name: name.length > 0 ? name : this.rs('user', '用户 ') + String(uid) };
          } catch (e) {
            return { userId: uid, name: this.rs('user', '用户 ') + String(uid) };
          }
        });
      const results: (ExceptItem | null)[] = await Promise.all(batch);
      for (const r of results) {
        if (r != null) list.push(r);
      }
    }
    return list;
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
      if (this.disposed) return; // 面板已关闭: 丢弃联系人结果 (与 resolveUsers 同款复查)
      this.contacts = list;
      this.contactsDs.update(this.contacts);
      this.contactsLoaded = true;
    } catch (e) {
      this.contactsFailed = true;
    } finally {
      this.loadingContacts = false;
    }
  }

  private isInItems(userId: number): boolean {
    for (const it of this.items) {
      if (it.userId === userId) return true;
    }
    return false;
  }

  private addToItems(userId: number, name: string): void {
    if (this.isInItems(userId)) {
      this.getUIContext().getPromptAction().showToast({ message: this.rs('privacy_exc_already', '该用户已在例外列表中') });
      return;
    }
    const item: ExceptItem = { userId: userId, name: name };
    this.items = this.items.concat([item]);
    this.excDs.add(item); // 行渲染数据源同步 (双写)
  }

  private removeFromItems(userId: number): void {
    this.items = this.items.filter((it: ExceptItem): boolean => it.userId !== userId);
    this.excDs.removeById(userId); // 行渲染数据源同步 (双写)
  }

  private async doSearch(): Promise<void> {
    if (this.searching) return; // 回车/按钮连发守卫, 避免并发搜索旧响应覆盖新结果
    const q: string = this.query.trim();
    if (q.length === 0) return;
    this.searching = true;
    this.results = [];
    try {
      const name: string = q.startsWith('@') ? q.substring(1) : q;
      // F20 同款: searchChats 仅搜本地已知会话 → searchContacts (tl:14324, 服务端联系人搜索;
      // 返回 Users{user_ids}, 直接得 userId, 不用 chatId 冒充); Y02a 收敛走封装
      const res = await TDLibService.getInstance().searchContacts(name, 10);
      if (this.disposed) return; // 面板已关闭, 丢弃后续渲染/toast
      const userIds = res['user_ids'] as number[] | undefined;
      const list: SearchUser[] = [];
      if (userIds) {
        for (const uid of userIds.slice(0, 10)) {
          // H1b 同款: 联系人搜索仅返回 id, getUser 解析姓名/usernames (tl:2385), 限制请求数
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
      this.results = list;
      if (list.length === 0) {
        this.getUIContext().getPromptAction().showToast({ message: this.rs('user_not_found', '未找到该用户') });
      }
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: this.rs('history_search_failed', '搜索失败') });
    } finally {
      this.searching = false;
    }
  }

  /** 保存: 整体提交规则集 (主规则 + 其余例外原样保留 + 本极性例外整体替换/清空) */
  private async save(): Promise<void> {
    this.saving = true;
    try {
      let merged: Record<string, Object>[] = [];
      let hasMain = false;
      for (const r of this.loadedRules) {
        const t = r['@type'] as string;
        if (t === 'userPrivacySettingRuleAllowAll'
          || t === 'userPrivacySettingRuleAllowContacts'
          || t === 'userPrivacySettingRuleRestrictAll') {
          merged.push(r);
          hasMain = true;
        } else if (t === this.exceptionType) {
          // 本极性用户例外规则: 由下方最新 items 整体替换 (含清空)
        } else {
          merged.push(r); // 保留其他例外 (反极性用户规则/AllowChatMembers 等)
        }
      }
      if (!hasMain) {
        merged = ([{ '@type': this.mainType }] as Record<string, Object>[]).concat(merged); // 兜底: 无主规则时补默认主规则
      }
      if (this.items.length > 0) {
        const ids: number[] = [];
        for (const it of this.items) ids.push(it.userId);
        merged.push({ '@type': this.exceptionType, 'user_ids': ids });
      }
      await TDLibService.getInstance().setUserPrivacySettingRules(this.setting, this.mainType, merged);
      this.getUIContext().getPromptAction().showToast({ message: this.rs('saved', '已保存') });
      this.onSaved();
      this.onClose();
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: this.rs('save_failed_short', '保存失败') });
    } finally {
      this.saving = false;
    }
  }

  build() {
    Stack() {
      // 遮罩 (保存中禁用关闭, 避免中途关闭丢状态)
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor($r('app.color.pc_overlay'))
        .onClick(() => { if (!this.saving) { this.onClose(); } })

      // 卡片
      Column() {
        Text(this.settingLabel)
          .fontSize(16)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.pc_text'))
        // 例外极性说明 (随主规则): RestrictAll→始终共享, 其余→永不共享
        Text(this.exceptionType === 'userPrivacySettingRuleAllowUsers'
          ? this.rs('privacy_exc_allow', '例外：始终共享')
          : this.rs('privacy_exc_restrict', '例外：永不共享'))
          .fontSize(12)
          .fontColor($r('app.color.pc_text_hint'))
          .margin({ top: 4 })

        // ===== 当前例外用户 =====
        Text(this.rs('privacy_exc_list_title', '例外用户') + ' (' + String(this.items.length) + ')')
          .fontSize(12)
          .fontColor($r('app.color.pc_text_hint'))
          .width('100%')
          .margin({ top: 12 })
        if (this.loading) {
          Column() {
            Text(this.rs('loading', '加载中…')).fontSize(12).fontColor($r('app.color.pc_text_hint'))
          }
          .width('100%')
          .height(110)
          .justifyContent(FlexAlign.Center)
        } else if (this.loadFailed) {
          Column() {
            Text(this.rs('privacy_exc_load_failed', '例外列表加载失败，点击重试'))
              .fontSize(12)
              .fontColor($r('app.color.pc_text_hint'))
              .onClick(() => { this.loadRules(); })
          }
          .width('100%')
          .height(110)
          .justifyContent(FlexAlign.Center)
        } else if (this.items.length === 0) {
          Column() {
            Text(this.rs('privacy_exc_empty', '暂无例外用户')).fontSize(12).fontColor($r('app.color.pc_text_hint'))
          }
          .width('100%')
          .height(110)
          .justifyContent(FlexAlign.Center)
        } else {
          List() {
            LazyForEach(this.excDs, (it: ExceptItem) => {
              ListItem() {
                ExcItemRow({
                  item: it,
                  removeLabel: this.rs('privacy_exc_remove', '移除'),
                  onRemove: () => { this.removeFromItems(it.userId); }
                })
              }
            }, (it: ExceptItem) => String(it.userId))
          }
          .width('100%')
          .height(110)
          .scrollBar(BarState.Off)
        }

        Divider().color($r('app.color.pc_divider')).margin({ top: 10 })

        // ===== 成员选择 (复用 AddMemberPanel 范式: 搜索/联系人) =====
        Row() {
          Text(this.rs('search_hint', '搜索'))
            .fontSize(13)
            .fontColor(this.tab === 0 ? $r('app.color.pc_accent') : $r('app.color.pc_text_hint'))
            .fontWeight(this.tab === 0 ? FontWeight.Medium : FontWeight.Normal)
            .padding({ left: 12, right: 12, top: 6, bottom: 6 })
            .onClick(() => {
              this.tab = 0;
              this.hoveredId = -1; // 切换来源时清残留悬停高亮 (两 tab 共用 hoveredId)
            })
          Text(this.rs('contacts_title', '联系人'))
            .fontSize(13)
            .fontColor(this.tab === 1 ? $r('app.color.pc_accent') : $r('app.color.pc_text_hint'))
            .fontWeight(this.tab === 1 ? FontWeight.Medium : FontWeight.Normal)
            .padding({ left: 12, right: 12, top: 6, bottom: 6 })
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
        .margin({ top: 6 })

        if (this.tab === 0) {
          // ===== 用户名搜索 =====
          TextInput({ text: this.query, placeholder: this.rs('member_username_hint', '输入用户名 (如 @username)') })
            .fontSize(14)
            .height(36)
            .margin({ top: 8 })
            .onChange((v: string) => { this.query = v; })
            .onSubmit(() => { this.doSearch(); })
          Button(this.searching ? this.rs('searching', '搜索中…') : this.rs('search_hint', '搜索'))
            .fontSize(12)
            .fontColor(Color.White)
            .backgroundColor($r('app.color.pc_accent'))
            .width('100%')
            .height(32)
            .margin({ top: 8 })
            .enabled(!this.searching)
            .onClick(() => { this.doSearch(); })

          // 搜索结果
          if (this.results.length > 0) {
            Scroll() {
              Column() {
                ForEach(this.results, (u: SearchUser) => {
                  Row() {
                    Text(u.title.length > 0 ? u.title.charAt(0) : '?')
                      .width(30)
                      .height(30)
                      .fontSize(12)
                      .fontColor(Color.White)
                      .textAlign(TextAlign.Center)
                      .backgroundColor(avatarColor(u.userId))
                      .borderRadius(15)
                    Column() {
                      Text(u.title)
                        .fontSize(13)
                        .fontColor($r('app.color.pc_text'))
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                      Text(u.username.length > 0 ? '@' + u.username : '')
                        .fontSize(11)
                        .fontColor($r('app.color.pc_text_hint'))
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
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
                  .height(48)
                  .padding({ left: 8, right: 8 })
                  .backgroundColor(this.hoveredId === u.userId ? $r('app.color.pc_hover') : Color.Transparent)
                  .onHover((h: boolean) => { this.hoveredId = h ? u.userId : -1; })
                  .animation({ duration: 120, curve: Curve.EaseOut })
                  .onClick(() => { this.addToItems(u.userId, u.title); })
                }, (u: SearchUser) => String(u.userId))
              }
              .width('100%')
            }
            .width('100%')
            .height(140)
            .margin({ top: 8 })
            .scrollBar(BarState.Off)
          }
        } else {
          // ===== 联系人 =====
          if (this.loadingContacts) {
            Column() {
              Text(this.rs('loading', '加载中…'))
                .fontSize(12)
                .fontColor($r('app.color.pc_text_hint'))
            }
            .width('100%')
            .height(140)
            .justifyContent(FlexAlign.Center)
            .margin({ top: 8 })
          } else if (this.contactsFailed) {
            Column() {
              Text(this.rs('member_contacts_load_failed', '联系人加载失败，点击重试'))
                .fontSize(12)
                .fontColor($r('app.color.pc_text_hint'))
                .onClick(() => { this.loadContacts(); })
            }
            .width('100%')
            .height(140)
            .justifyContent(FlexAlign.Center)
            .margin({ top: 8 })
          } else if (this.contacts.length === 0) {
            Column() {
              Text(this.rs('no_contacts', '暂无联系人'))
                .fontSize(12)
                .fontColor($r('app.color.pc_text_hint'))
            }
            .width('100%')
            .height(140)
            .justifyContent(FlexAlign.Center)
            .margin({ top: 8 })
          } else {
            List() {
              LazyForEach(this.contactsDs, (c: ContactItem) => {
                ListItem() {
                  ExcContactRow({
                    item: c,
                    addLabel: this.rs('add', '添加'),
                    onAdd: () => { this.addToItems(c.userId, c.title); }
                  })
                }
              }, (c: ContactItem) => String(c.userId))
            }
            .width('100%')
            .height(140)
            .margin({ top: 8 })
            .scrollBar(BarState.Off)
            .divider({ strokeWidth: 0.5, color: $r('app.color.pc_divider') })
          }
        }

        // ===== 保存 (编辑先本地, 一次性整体提交) =====
        Button(this.saving ? this.rs('poll_submitting', '提交中…') : this.rs('contact_save', '保存'))
          .fontSize(14)
          .fontColor(Color.White)
          .backgroundColor($r('app.color.pc_accent'))
          .width('100%')
          .height(38)
          .margin({ top: 14 })
          .enabled(!this.saving && !this.loading && !this.loadFailed)
          .onClick(() => { this.save(); })
      }
      .width('92%')
      .constraintSize({ maxWidth: 380 })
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

import { TDLibService, rs } from '@tgoh/core';
import { TGUser } from '@tgoh/core';
import { AvatarLoader } from '@tgoh/core';
import { UiStore } from '@tgoh/core';
import { TGVAvatar } from '@tgoh/uicomponents';
import { loadContacts, invalidateContacts } from '@tgoh/core';
import { subscribeContacts, unsubscribeContacts } from '@tgoh/core';
import { setContactsSortMode, getContactsSortMode } from '@tgoh/core';
import { CONTACTS_SORT_NAME, CONTACTS_SORT_ONLINE } from '@tgoh/core';
import { PCDialogDataSource } from '@tgoh/utils';
import { UserProfilePanel } from '@tgoh/uicomponents';
import { AddContactPanel } from '@tgoh/uicomponents';
import { EditContactPanel } from './EditContactPanel';
import { SYM_MESSAGE, SYM_PERSON, SYM_EDIT } from '@tgoh/uicomponents';
import { PCStatusBar } from '@tgoh/uicomponents';

/**
 * 联系人面板 (1:1 参照 Android ContactsActivity / PC ContactsBox)
 * - 搜索框 + 联系人列表 (按名字排序, 可切按在线: 在线优先 + 姓名序)
 * - 点击联系人: 打开与该用户的私聊会话
 * - 顶栏 ＋: 按用户名添加联系人; 排序芯片: 按在线/按名字切换
 * - 右键菜单: 发消息 / 查看资料 / 编辑联系人 (改名/改手机号)
 * - 21b: updateUserStatus 驱动在线重排 (2s 节流, ContactsLoader 内实现, 面板仅订阅快照)
 */

/**
 * 21-9: 联系人行头像 (真实头像接入)
 * - 自管理 AvatarLoader 用户头像链: 缓存命中即回填, 未命中 getUser → photo.small → download
 *   (下载失败由 AvatarLoader 退避重试, UI 保持首字母占位)
 * - TGAvatar 渲染: 就绪显图, 未就绪/加载失败内建首字母色块兜底 (avatarColor(userId) 8 色 id 哈希)
 */
@ComponentV2
struct ContactAvatar {
  /** 用户 id (AvatarLoader 用户头像链键控, 兼兜底色块种子) */
  @Param userId: number = 0;
  /** 显示名 (首字母兜底) */
  @Param name: string = '';
  /** 头像直径 (vp) — 命名避开 CustomComponent 基类保留属性 size */
  @Param avatarSize: number = 40;
  /** 头像本地路径 (TGAvatar uri; 空=首字母兜底) */
  @Local avatarUri: string = '';

  /** 头像加载: 缓存命中直接回填; 未命中触发后台下载 (AvatarLoader 内部去重, 弱网退避) */
  private loadAvatar(): void {
    const loader = AvatarLoader.getInstance();
    const uid: number = this.userId;
    const cached = loader.getUserAvatarPath(uid, this.name);
    if (cached.length > 0) {
      this.avatarUri = cached;
      return;
    }
    // 未命中: 异步下载完成后回填 (行重建/滚动复用时会重入, 缓存/去重保证不重复 RPC)
    loader.ensureUserAvatar(uid, this.name).then((path: string): void => {
      // 过期回填守卫: 下载期间行已复用换用户则丢弃 (uid 与当前 @Param 不一致; 该用户头像
      // 已在请求链中, 下次显示时 AvatarLoader 缓存命中即时回填, 不丢头像)
      if (uid === this.userId && path.length > 0) this.avatarUri = path;
    }).catch((): void => {
      // 下载失败: 保持首字母占位, 下次滚动/复用重试 (AvatarLoader 内部有退避)
    });
  }

  aboutToAppear(): void {
    this.loadAvatar();
  }

  /** 行复用换用户: @Param userId 变化时重载头像 (@ReusableV2 复用不重建子组件, aboutToAppear 不再触发;
   *  不清旧 URI 会短暂显示上一位联系人头像 — 先清再载, 缓存命中同步回填无闪烁;
   *  加载失败态保持首字母占位, 下次复用换用户时经本钩子重试) */
  @Monitor('userId')
  private onUserIdChanged(): void {
    this.avatarUri = '';
    this.loadAvatar();
  }

  build() {
    // 非复用变体 TGVAvatar (参数同名; @ReusableV2 TGAvatar 不嵌入本行组件)
    TGVAvatar({
      name: this.name,
      uri: this.avatarUri,
      seed: this.userId,
      avatarSize: this.avatarSize
    })
  }
}

/**
 * 联系人行 (@ReusableV2; 与 TGDialogRow 同范式)
 * - @Param 复用时自动更新; @Local 复用前由框架自动复位; 行内无普通可变字段
 * - 点击/右键菜单动作经 @Event 上抛, 目标用户由父级渲染闭包捕获 (H3: 不复用读行参数, 防串行)
 * - 右键 + 触屏长按双绑 (契约 §2.2)
 */
@ComponentV2
@ReusableV2
struct ContactRow {
  @Param userId: number = 0;
  @Param name: string = '';
  @Param statusText: string = '';
  @Param isOnline: boolean = false;
  @Param isMutual: boolean = false;
  @Event onOpen: () => void = () => {};
  @Event onProfile: () => void = () => {};
  @Event onEdit: () => void = () => {};
  /** 行悬停 (行实例自有; 不复用整面板布尔 — 组件级单例布尔会导致悬停一行全部高亮) */
  @Local hovered: boolean = false;

  /** @ReusableV2 复用钩子: 全量重置行内 @Local (框架复用前已自动复位, 显式重置双保险, 契约 §2.1.D) */
  aboutToReuse(): void {
    this.hovered = false;
  }

  /** 联系人右键菜单: 发消息 / 查看资料 / 编辑联系人 (动作经 @Event 上抛, 复用行不闭包旧用户) */
  @Builder
  ContactMenu() {
    Menu() {
      MenuItem({ content: rs('send_message', '发消息'), startIcon: SYM_MESSAGE })
        .onClick(() => { this.onOpen(); })
      MenuItem({ content: rs('view_profile', '查看资料'), startIcon: SYM_PERSON })
        .onClick(() => { this.onProfile(); })
      MenuItem({ content: rs('contact_edit_title', '编辑联系人'), startIcon: SYM_EDIT })
        .onClick(() => { this.onEdit(); })
    }
  }

  build() {
    Row() {
      // 21-9: 真实头像 (AvatarLoader 用户头像链 + TGAvatar 渲染; 未就绪/失败首字母兜底;
      //  在线状态由右侧 accent 文字体现, 兜底色块不再整圆变绿 — 对齐 tdesktop 联系人行)
      ContactAvatar({ userId: this.userId, name: this.name, avatarSize: 40 })

      Column() {
        Row() {
          Text(this.name)
            .fontSize(14)
            .fontColor($r('app.color.pc_text'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .layoutWeight(1)
          // P3-3: 互为联系人标识 (isMutualContact 已映射零展示 → 列表行徽标)
          if (this.isMutual) {
            Text(rs('contact_mutual_badge', '互为联系人'))
              .fontSize(10)
              .fontColor($r('app.color.pc_accent'))
              .padding({ left: 6, right: 6, top: 1, bottom: 1 })
              .borderRadius(6)
              .backgroundColor($r('app.color.pc_hover'))
              .margin({ left: 6 })
          }
        }
        .width('100%')
        Text(this.statusText)
          .fontSize(12)
          .fontColor(this.isOnline ? $r('app.color.pc_accent') : $r('app.color.pc_text_hint'))
          .margin({ top: 2 })
      }
      .layoutWeight(1)
      .margin({ left: 10 })
      .alignItems(HorizontalAlign.Start)
    }
    .width('100%')
    .height(56)
    .padding({ left: 16, right: 16 })
    .backgroundColor(this.hovered ? $r('app.color.pc_hover') : Color.Transparent)
    .onHover((h: boolean) => { this.hovered = h; })
    .animation({ duration: 120, curve: Curve.EaseOut })
    // 行点击: 直接打开与该联系人的私聊 (资料弹窗保留给右键菜单)
    .onClick(() => { this.onOpen(); })
    // 右键弹出联系人菜单 + 触屏长按同款菜单 (契约 §2.2: RightClick + LongPress 双绑, 对齐 TGDialogRow)
    .bindContextMenu(this.ContactMenu, ResponseType.RightClick)
    .bindContextMenu(this.ContactMenu, ResponseType.LongPress)
  }
}

@ComponentV2
export struct ContactsPanel {
  @Param onClose: () => void = () => {};
  @Local contacts: TGUser[] = [];
  /** 过滤结果走数据源 (原 ForEach 全量渲染) */
  private filteredDs: PCDialogDataSource<TGUser> = new PCDialogDataSource<TGUser>();
  @Local searchQuery: string = '';
  @Local loading: boolean = true;
  /** 加载失败标志 (失败显示失败态, 而非误报"暂无联系人") */
  @Local loadFailed: boolean = false;
  @Local profileUser: TGUser | undefined = undefined;
  @Local showAddContact: boolean = false;
  /** 编辑联系人面板目标用户 (undefined=关闭; 21b 右键菜单入口) */
  @Local editUser: TGUser | undefined = undefined;
  /** 排序模式 (按在线/按名字; 与 ContactsLoader 模块级模式同步, 面板打开时初始化) */
  @Local sortMode: string = CONTACTS_SORT_NAME;
  /** 状态栏高度 (vp): 沉浸式窗口顶栏避让 (PCOverlay 内无独立避让) */
  @Local statusBarTop: number = 0;
  /** 组件存活标志: 面板关闭后异步回调不再弹 toast (销毁组件上调用 UIContext 会抛错, 蜂群回归 P2) */
  private alive: boolean = true;
  /** 状态栏重测回调固定引用 (F21: 复用同一闭包, aboutToDisappear 注销防闭包持实例泄漏) */
  private statusBarCb: (top: number) => void = (top: number) => {
    this.statusBarTop = top;
  };
  /** 联系人列表订阅回调固定引用 (21b: 排序模式切换/updateUserStatus 重排后刷新;
   *  复用同一闭包, aboutToDisappear 注销防闭包持实例泄漏) */
  private contactsCb: (list: TGUser[]) => void = (list: TGUser[]) => {
    if (!this.alive) return;
    this.contacts = list;
    this.doFilter();
  };

  aboutToDisappear(): void {
    this.alive = false;
    // F21: 注销状态栏重测回调 (防闭包持实例泄漏)
    PCStatusBar.unregister(this.statusBarCb);
    // 21b: 注销联系人列表订阅 (防闭包持实例泄漏; 过滤器由 ContactsLoader 按订阅数管理)
    unsubscribeContacts(this.contactsCb);
  }

  aboutToAppear(): void {
    PCStatusBar.measure(this.getUIContext(), this.statusBarCb);
    // 21b: 订阅排序/在线重排通知; 初始化排序模式 UI (模块级模式跨打开保持)
    this.sortMode = getContactsSortMode();
    subscribeContacts(this.contactsCb);
    this.refreshContacts();
  }

  /** 21b: 排序模式切换 (按在线/按名字; 由 ContactsLoader 重排并通知, 此处同步 UI 态) */
  private toggleSort(): void {
    this.sortMode = setContactsSortMode(
      this.sortMode === CONTACTS_SORT_NAME ? CONTACTS_SORT_ONLINE : CONTACTS_SORT_NAME);
  }

  private async refreshContacts(): Promise<void> {
    this.loadFailed = false;
    try {
      // TTL 缓存 + 账号隔离 + 16 并发分批在 ContactsLoader 内部 (NewChatPanel 同源)
      this.contacts = await loadContacts((partial: TGUser[]) => {
        // 增量刷新 (每批 16 并发完成后刷新一次, 对齐原逐批更新); 经 doFilter 保持搜索过滤, 避免全量覆盖筛选结果
        this.contacts = partial;
        this.doFilter();
      });
      // 完成路径同样经 doFilter (搜索词非空时不被全量覆盖)
      this.doFilter();
    } catch (e) {
      this.loadFailed = true;
    } finally {
      this.loading = false;
    }
  }

  private doFilter(): void {
    const q: string = this.searchQuery.trim().toLowerCase();
    if (q.length === 0) {
      this.filteredDs.update(this.contacts);
      return;
    }
    const result: TGUser[] = [];
    for (let i = 0; i < this.contacts.length; i++) {
      const u: TGUser = this.contacts[i];
      const fullName: string = (u.firstName + ' ' + u.lastName).toLowerCase();
      // P3-2: 搜索加手机号维度 (本地全量联系人, 无性能风险; phone 空串时 indexOf 必 -1)
      if (fullName.indexOf(q) >= 0 || u.username.toLowerCase().indexOf(q) >= 0 || u.phone.indexOf(q) >= 0) {
        result.push(u);
      }
    }
    this.filteredDs.update(result);
  }

  private fullName(u: TGUser): string {
    const n: string = (u.firstName + ' ' + u.lastName).trim();
    return n.length > 0 ? n : rs('user_tgoh', 'TGOH 用户');
  }

  private statusText(u: TGUser): string {
    if (u.isBot) return 'bot';
    if (u.isOnline) return rs('online', '在线');
    if (u.lastSeen > 0) {
      const diff: number = Math.floor(Date.now() / 1000) - u.lastSeen;
      if (diff < 60) return rs('time_just_now', '刚刚');
      if (diff < 3600) return rs('time_min_ago', Math.floor(diff / 60) + ' 分钟前', Math.floor(diff / 60));
      if (diff < 86400) return rs('time_hour_ago', Math.floor(diff / 3600) + ' 小时前', Math.floor(diff / 3600));
      return rs('time_day_ago', Math.floor(diff / 86400) + ' 天前', Math.floor(diff / 86400));
    }
    return rs('offline', '离线');
  }

  /** 点击联系人行/右键菜单共用入口: 打开私聊会话 (见 openChatWith) */

  build() {
    Stack() {
    Column() {
      // 顶栏
      Row() {
        Text($r('app.string.contacts_title'))
          .fontSize(16)
          .fontWeight(FontWeight.Medium)
          .layoutWeight(1)
        Text(this.contacts.length > 0 ? String(this.contacts.length) : '')
          .fontSize(12)
          .fontColor($r('app.color.pc_text_secondary'))
          .margin({ right: 8 })
        // 排序模式切换 (21b: 按在线/按名字; 点击切换到另一种, 由 ContactsLoader 重排通知)
        Text(this.sortMode === CONTACTS_SORT_NAME
          ? $r('app.string.contacts_sort_name') : $r('app.string.contacts_sort_online'))
          .fontSize(12)
          .fontColor($r('app.color.pc_text_secondary'))
          .padding({ left: 10, right: 10, top: 4, bottom: 4 })
          .backgroundColor($r('app.color.pc_hover'))
          .borderRadius(10)
          .margin({ right: 8 })
          .onClick(() => { this.toggleSort(); })
          .accessibilityText(this.sortMode === CONTACTS_SORT_NAME ? rs('contacts_sort_name', '按名字排序') : rs('contacts_sort_online', '按在线排序'))
        // 添加联系人
        Text('＋')
          .fontSize(20)
          .fontColor($r('app.color.pc_accent'))
          .width(32)
          .height(32)
          .textAlign(TextAlign.Center)
          .onClick(() => { this.showAddContact = true; })
          .accessibilityText(rs('add_contact', '添加联系人'))
        Text('✕')
          .fontSize(18)
          .fontColor($r('app.color.pc_text_secondary'))
          .margin({ left: 4 })
          .onClick(() => { this.onClose(); })
          .accessibilityText(rs('close', '关闭'))
      }
      .width('100%')
      .height(52 + this.statusBarTop)
      .padding({ left: 16, right: 16, top: this.statusBarTop })

      // 搜索框
      TextInput({ placeholder: rs('search_contacts', '搜索联系人'), text: this.searchQuery })
        .height(40)
        .fontSize(14)
        .borderRadius(8)
        .backgroundColor($r('app.color.pc_bg'))
        .margin({ left: 16, right: 16, bottom: 8 })
        .onChange((v: string) => {
          this.searchQuery = v;
          this.doFilter();
        })

      // 联系人列表 (LazyForEach 懒加载)
      if (this.loading) {
        Column() {
          Text(rs('loading', '加载中…'))
            .fontSize(14)
            .fontColor($r('app.color.pc_text_secondary'))
        }
        .width('100%')
        .layoutWeight(1)
        .justifyContent(FlexAlign.Center)
      } else if (this.loadFailed) {
        Column() {
          Text(rs('contacts_load_failed', '联系人加载失败'))
            .fontSize(14)
            .fontColor($r('app.color.pc_text_hint'))
        }
        .width('100%')
        .layoutWeight(1)
        .justifyContent(FlexAlign.Center)
      } else if (this.contacts.length === 0) {
        Column() {
          Text(rs('no_contacts', '暂无联系人'))
            .fontSize(14)
            .fontColor($r('app.color.pc_text_hint'))
        }
        .width('100%')
        .layoutWeight(1)
        .justifyContent(FlexAlign.Center)
      } else if (this.filteredDs.getCount() === 0) {
        Column() {
          Text(rs('no_matching_contacts', '无匹配联系人'))
            .fontSize(14)
            .fontColor($r('app.color.pc_text_hint'))
        }
        .width('100%')
        .layoutWeight(1)
        .justifyContent(FlexAlign.Center)
      } else {
        List() {
          LazyForEach(this.filteredDs, (u: TGUser) => {
            ListItem() {
              ContactRow({
                userId: u.id,
                name: this.fullName(u),
                statusText: this.statusText(u),
                isOnline: u.isOnline,
                isMutual: u.isMutualContact,
                // H3: 目标用户由渲染闭包捕获 (快照), 行内不复用读参数 — 对齐 TGDialogRow onSelect 范式
                onOpen: () => { this.openChatWith(u); },
                onProfile: () => { this.profileUser = u; },
                onEdit: () => { this.editUser = u; }
              })
            }
          }, (u: TGUser) => String(u.id))
        }
        .layoutWeight(1)
        .divider({ strokeWidth: 0.5, color: $r('app.color.pc_divider'), startMargin: 66, endMargin: 16 })
        .scrollBar(BarState.Auto)
      }
    }
    .width('92%')
    .constraintSize({ maxWidth: 400 })
    .height('85%')
    .constraintSize({ maxHeight: 560 })
    .backgroundColor($r('app.color.pc_header'))
    .borderRadius(12)
    .shadow({ radius: 32, color: $r('app.color.pc_shadow') })
    .clip(true)

    // 用户资料弹窗 (全屏遮罩在 UserProfilePanel 内部)
    if (this.profileUser !== undefined) {
      this.profileModal(this.profileUser as TGUser)
    }
    // 添加联系人面板
    if (this.showAddContact) {
      AddContactPanel({
        onAdded: () => {
          // 刷新联系人列表 (先清缓存: TTL 缓存命中会吞掉新增联系人)
          invalidateContacts();
          this.refreshContacts();
        },
        onClose: () => {
          this.showAddContact = false;
        }
      })
    }
    // 编辑联系人面板 (21b: 右键菜单入口; 改名/改手机号后刷新列表)
    if (this.editUser !== undefined) {
      EditContactPanel({
        user: this.editUser as TGUser,
        onSaved: () => {
          invalidateContacts();
          this.refreshContacts();
        },
        onClose: () => {
          this.editUser = undefined;
        }
      })
    }
    }
    .width('100%')
    .height('100%')
  }

  /** 直接打开与联系人的会话 (createPrivateChat → 打开链唯一入口 UiStore.openChat) */
  private async openChatWith(u: TGUser): Promise<void> {
    try {
      const res = await TDLibService.getInstance().createPrivateChat(u.id);
      const chatId: number = (res['id'] as number) ?? 0;
      if (chatId !== 0) {
        // 打开链唯一入口: 列表高亮 / HistoryPanel / InfoPanel 全部只读 UiStore, 不再直改 Dialogs 选中
        UiStore.getInstance().openChat(chatId, undefined, 'ContactsPanel');
        this.onClose();
      }
    } catch (e) {
      // 创建失败 (弱网/连接未就绪): 提示而非静默, 防 "点了没反应" 假死 (蜂群审计 P2);
      // 面板已关闭则跳过 toast (销毁组件上调用 UIContext 会抛错, 蜂群回归 P2)
      if (!this.alive) return;
      this.getUIContext().getPromptAction().showToast({ message: rs('open_chat_failed', '无法打开会话') });
    }
  }

  @Builder
  profileModal(u: TGUser) {
    UserProfilePanel({
      user: u,
      onChatOpened: () => {
        this.onClose();
      },
      onClose: () => {
        this.profileUser = undefined;
        // P3-1: 资料页增删联系人后返回列表刷新 (先清 TTL 缓存, 与 AddContactPanel onAdded 同款刷新路径)
        invalidateContacts();
        this.refreshContacts();
      }
    })
  }
}

import { MemberEntry, MembersDataSource } from './MembersDataSource';
import { SYM_CROWN, SYM_EDIT, SYM_LOCK, SYM_PERSON, SYM_STOP } from '@tgoh/uicomponents';
import { avatarColor } from '@tgoh/uicomponents';
import { TGTabChips } from '@tgoh/uicomponents';


 /**
 * 成员列表展开区 (独立组件, 单一职责)
 * - 成员/管理员双 tab (tdesktop 群信息视图切换; 仅群组显示, 频道/私聊无)
 * - 群组搜索框 (searchChatMembers 服务端过滤; 仅成员 tab)
 * - 角色分组 (所有者/管理员/成员) + 在线绿点 + 角色徽标
 * - 右键菜单 (查看资料/设为管理员/编辑权限/限制成员/封禁/移除成员) + 管理员右键移除
 * - List + LazyForEach 增量分页 (onReachEnd 加载下一页; 管理员列表一次性)
 *
 * @Param query/loading/isAdmin/myId/activeTab/adminLoading: 父组件状态变化时刷新 (V2 @Param 单向同步)
 * memberDs/adminDs: IDataSource 对象引用 — LazyForEach 由 DataChangeListener 驱动, 无需响应式
 */
@ComponentV2
export struct InfoMembersSection {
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
  
  @Param isGroup: boolean = false;
  
  @Param memberDs: MembersDataSource = new MembersDataSource();
  
  @Param adminDs: MembersDataSource = new MembersDataSource();
  
  @Param activeTab: string = 'members';
  
  @Param adminLoading: boolean = false;
  
  @Param query: string = '';
  
  @Param loading: boolean = false;
  
  @Param isAdmin: boolean = false;
  
  @Param myId: number = 0;

  @Param onQueryChange: (v: string) => void = () => {};
  @Param onLoadMore: () => void = () => {};
  
  @Param onTabChange: (v: string) => void = () => {};
  
  @Param onProfile: (m: MemberEntry) => void = () => {};
  
  @Param onSetAdmin: (m: MemberEntry) => void = () => {};
  
  @Param onBan: (m: MemberEntry) => void = () => {};
  
  @Param onRestrict: (m: MemberEntry) => void = () => {};
  
  @Param onRemove: (m: MemberEntry) => void = () => {};

  
  private groupTitleOf(role: string): string {
    if (role === 'owner') return this.rs('member_owner', '所有者');
    if (role === 'admin') return this.rs('member_admin', '管理员');
    return this.rs('chatheader_members', '成员');
  }

  
  @Builder
  memberMenu(m: MemberEntry) {
    Menu() {
      MenuItem({ content: this.rs('view_profile', '查看资料'), startIcon: SYM_PERSON })
        .onClick(() => { this.onProfile(m); })
      if (this.isAdmin && m.user.id !== this.myId && m.role !== 'owner') {
        if (m.role !== 'admin') {
          MenuItem({ content: this.rs('make_admin', '设为管理员'), startIcon: SYM_LOCK })
            .onClick(() => { this.onSetAdmin(m); })
        } else {
          // F20: 已有管理员 → 编辑权限 (AdminRightsPanel 预载现有权限, 复用 onSetAdmin 通路)
          MenuItem({ content: this.rs('member_edit_rights', '编辑权限'), startIcon: SYM_EDIT })
            .onClick(() => { this.onSetAdmin(m); })
        }
        MenuItem({ content: this.rs('member_ban', '封禁'), startIcon: SYM_STOP })
          .onClick(() => { this.onBan(m); })
        // 图标: 🚫 限制成员 无 sys.symbol 等价物 (stop_circle 已用于封禁), 保留 emoji
        MenuItem({ content: this.rs('member_restrict', '🚫 限制成员') })
          .onClick(() => { this.onRestrict(m); })
        // 图标: 🚪 移除成员 无 sys.symbol 等价物 (door 无效), 保留 emoji
        MenuItem({ content: this.rs('member_remove', '🚪 移除成员') })
          .onClick(() => { this.onRemove(m); })
      }
    }
  }

  
  @Builder
  memberRow(m: MemberEntry, idx: number, ds: MembersDataSource) {
    Column() {
      // 角色分组分隔头 (所有者/管理员/成员; 组首渲染, 搜索态保持原序不分组; 管理员 tab 恒分组)
      if ((this.activeTab === 'admins' || this.query.trim().length === 0) &&
        (idx <= 0 || ds.getData(idx - 1).role !== m.role)) {
        Text(this.groupTitleOf(m.role))
          .fontSize(12)
          .fontColor($r('app.color.pc_accent'))
          .fontWeight(FontWeight.Medium)
          .width('100%')
          .padding({ left: 12, top: 8, bottom: 2 })
      }
      Row() {
        // H9f: 头像右下角在线绿点 (tdesktop 成员列表在线状态)
        Stack({ alignContent: Alignment.BottomEnd }) {
          Text((m.user.firstName + ' ' + m.user.lastName).trim().charAt(0))
            .width(32)
            .height(32)
            .fontSize(13)
            .fontColor(Color.White)
            .textAlign(TextAlign.Center)
            .backgroundColor(avatarColor(m.user.id))
            .borderRadius(16)
          if (m.user.isOnline) {
            // R33-W3: Circle().fill 标注 @since 26 (compatible 22 真机不渲染) → 等轴 Ellipse 兼容 (fill/stroke since 7, 渲染等价)
            Ellipse()
              .width(9)
              .height(9)
              .fill($r('app.color.pc_online'))
              .margin({ right: -1, bottom: -1 })
          }
        }
        Text((m.user.firstName + ' ' + m.user.lastName).trim())
          .fontSize(13)
          .fontColor($r('app.color.pc_text'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .layoutWeight(1)
          .margin({ left: 8 })
        // 角色徽标 (tdesktop: 创建者 👑 / 管理员 🛡)
        if (m.role === 'owner') {
          SymbolGlyph(SYM_CROWN).fontSize(13).margin({ left: 4 })
        } else if (m.role === 'admin') {
          // 管理员徽标 (已替换 SYM_LOCK, 原 🛡 无 shield 符号)
          SymbolGlyph(SYM_LOCK).fontSize(13).margin({ left: 4 })
        }
        Text('›').fontSize(16).fontColor($r('app.color.pc_text_hint')).margin({ left: 4 })
      }
      .width('100%')
      .height(40)
      .padding({ left: 12, right: 12 })
      .onClick(() => {
        this.onProfile(m);
      })
      // G3 v4.0: 成员菜单 (API22: ResponseType 不支持位或, 分两条链分别绑 RightClick + LongPress —
      // 契约 §3#8 触屏长按必须出菜单; 管理员移除入口已收敛到菜单, 不再独立手势防双触发)
      .bindContextMenu(this.memberMenu(m), ResponseType.RightClick)
      .bindContextMenu(this.memberMenu(m), ResponseType.LongPress)
    }
  }

  build() {
    List() {
      // 成员/管理员双 tab (tdesktop 群信息视图切换; 仅群组, 频道/私聊不显示)
      if (this.isGroup) {
        ListItem() {
          TGTabChips({
            tabs: [
              { key: 'members', label: this.rs('chatheader_members', '成员') },
              { key: 'admins', label: this.rs('member_admin', '管理员') },
            ],
            active: this.activeTab,
            onSelect: (v: string): void => { this.onTabChange(v); }
          })
        }
      }
      // 成员搜索框 (searchChatMembers query, 服务端过滤; 管理员 tab 无搜索)
      // PC_37: 搜索框内右侧 ✕ 清空按钮 (搜索词非空时显示; 点击清空 → onQueryChange('') → 父组件恢复全量列表)
      if (this.isGroup && this.activeTab === 'members') {
        ListItem() {
          Row() {
            TextInput({ placeholder: this.rs('member_search_hint', '搜索成员…'), text: this.query })
              .layoutWeight(1)
              .height(32)
              .fontSize(13)
              .backgroundColor($r('app.color.pc_header'))
              .borderRadius(16)
              .onChange((v: string) => { this.onQueryChange(v); })
            if (this.query.trim().length > 0) {
              Text('✕')
                .fontSize(13)
                .fontColor($r('app.color.pc_text_hint'))
                .width(28)
                .height(28)
                .textAlign(TextAlign.Center)
                .margin({ left: 2, right: 8 })
                .onClick(() => { this.onQueryChange(''); })
                .accessibilityText(this.rs('clear_search', '清空搜索'))
            }
          }
          .width('100%')
          .height(32)
          // 搜索胶囊与成员行内容对齐 (左右 12 同 TGTabChips/成员行内边距; 原 92% 左贴边不对称)
          .margin({ left: 12, right: 12, top: 6, bottom: 2 })
        }
      }
      if (this.activeTab === 'admins') {
        // 管理员列表 (getChatAdministrators 一次性拉取; 行渲染/菜单复用成员行)
        if (this.adminLoading && this.adminDs.totalCount() === 0) {
          ListItem() {
            Text(this.rs('loading', '加载中…'))
              .fontSize(12)
              .fontColor($r('app.color.pc_text_hint'))
              .padding(12)
          }
        } else {
          LazyForEach(this.adminDs, (m: MemberEntry, idx: number) => {
            ListItem() {
              this.memberRow(m, idx, this.adminDs)
            }
          }, (m: MemberEntry) => String(m.user.id))
        }
      } else if (this.loading && this.memberDs.totalCount() === 0) {
        ListItem() {
          Text(this.rs('loading', '加载中…'))
            .fontSize(12)
            .fontColor($r('app.color.pc_text_hint'))
            .padding(12)
        }
      } else if (this.memberDs.totalCount() === 0 && this.query.trim().length === 0) {
        // PC_37: 非搜索态空列表提示「暂无成员」; 搜索空态「未找到成员」由父组件 InfoPanel 叠加显示, 组件内不重复
        ListItem() {
          Text(this.rs('member_none', '暂无成员'))
            .fontSize(12)
            .fontColor($r('app.color.pc_text_hint'))
            .padding(12)
        }
      } else {
        LazyForEach(this.memberDs, (m: MemberEntry, idx: number) => {
          ListItem() {
            this.memberRow(m, idx, this.memberDs)
          }
        }, (m: MemberEntry) => String(m.user.id))
      }
    }
    .width('100%')
    .height(240)
    .margin({ top: 8 })
    .backgroundColor($r('app.color.pc_header'))
    .borderRadius(10)
    .scrollBar(BarState.Off)
    .onReachEnd(() => {
      // 管理员列表无分页 (一次性拉取), 仅成员 tab 触发下一页
      if (this.activeTab === 'members') {
        this.onLoadMore();
      }
    })
  }
}
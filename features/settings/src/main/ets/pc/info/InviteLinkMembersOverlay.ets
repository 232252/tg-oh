import { TDLibService } from '@tgoh/core';
import { ChatFacade } from '@tgoh/core';
import { avatarColor } from '@tgoh/uicomponents';
import { formatClock } from '@tgoh/utils';


interface InviteLinkMemberItem {
  userId: number;
  name: string;
  joinedDate: number;
}

/** 链接成员列表数据源 (R38 FIX-10: LazyForEach 只渲染可视区, 分页可达上千条;
 *  reset 整表替换 / 翻页 concat 追加均经 update 全量同步, 与 ReactionDataSource 同模式) */
class InviteLinkMemberDataSource implements IDataSource {
  private items: InviteLinkMemberItem[] = [];
  private listeners: DataChangeListener[] = [];

  totalCount(): number {
    return this.items.length;
  }

  getData(index: number): InviteLinkMemberItem {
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

  /** 整表同步 (reset 替换 / 翻页追加共用; onDataReloaded 仅重建可视区行) */
  update(items: InviteLinkMemberItem[]): void {
    this.items = items;
    for (const l of this.listeners) {
      l.onDataReloaded();
    }
  }
}

/** 链接成员行 (R38 FIX-10: LazyForEach 行组件 — hover 高亮自持 (行级 @Local, 原父级 hoveredMemberId 互斥语义等价);
 *  原 ForEach 行原样提取, 视觉/交互零变化; C7: 补 @ReusableV2 (邀请链接成员分页可超 50,
 *  契约 §2.1.D), aboutToReuse 全量重置 @Local) */
@ComponentV2
@ReusableV2
struct InviteLinkMemberRow {
  @Param item: InviteLinkMemberItem = { userId: 0, name: '', joinedDate: 0 };
  @Local hovered: boolean = false;

  /** @ReusableV2 复用钩子: @Local 不随复用自动重置 (契约 §2.1.D / REFERENCE §6.1#10) —
   *  防旧行 hover 高亮残留到新行 */
  aboutToReuse(): void {
    this.hovered = false;
  }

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

  build() {
    Row() {
      Text(this.item.name.charAt(0))
        .width(36)
        .height(36)
        .fontSize(14)
        .fontColor(Color.White)
        .textAlign(TextAlign.Center)
        .backgroundColor(avatarColor(this.item.userId))
        .borderRadius(18)
      Column() {
        Text(this.item.name)
          .fontSize(14)
          .fontColor($r('app.color.pc_text'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        Text(this.item.joinedDate > 0 ? this.rs('invite_members_joined_prefix', '加入于 ') + formatClock(this.item.joinedDate) : this.rs('invite_members_joined_unknown', '加入于 -'))
          .fontSize(11)
          .fontColor($r('app.color.pc_text_hint'))
          .margin({ top: 2 })
      }
      .layoutWeight(1)
      .margin({ left: 10 })
      .alignItems(HorizontalAlign.Start)
    }
    .width('100%')
    .padding({ left: 16, right: 16, top: 8, bottom: 8 })
    .backgroundColor(this.hovered ? $r('app.color.pc_hover') : Color.Transparent)
    .onHover((h: boolean) => { this.hovered = h; })
    .animation({ duration: 120, curve: Curve.EaseOut })
  }
}


 /**
 * 链接已加入用户浮层 (从 ChatInviteLinksPanel 拆出, F29; getChatInviteLinkMembers 分页)
 * - 成员列表 + 头像/名称/加入时间, onReachEnd 加载下一页
 * - 成员列表状态/请求序号/加载逻辑随组件内聚: 面板 if 分支销毁重建 → 每次打开自动重置
 * - chatId/link 由面板 @Prop 传入, 关闭回调上抛 (面板置 showMembers=false)
 */
@ComponentV2
export struct InviteLinkMembersOverlay {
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
  
  @Param link: string = '';
  
  @Param onClose: () => void = () => {};

  @Local members: InviteLinkMemberItem[] = [];
  @Local membersTotal: number = 0;
  @Local membersLoading: boolean = false;
  @Local membersEnd: boolean = false;
  @Local membersFailed: boolean = false;
  
  /** 成员列表 LazyForEach 数据源 (与 @State members 双写同步: members 驱动空态/分页偏移, ds 驱动行渲染) */
  private memberDs: InviteLinkMemberDataSource = new InviteLinkMemberDataSource();
  
  private membersSeq: number = 0;
  
   /**
   *  无意义且 catch 内 toast 落空 — 各 await 后复查, 与 WallpaperPanel.disappeared 同惯例) */
  private destroyed: boolean = false;

  aboutToAppear(): void {
    this.destroyed = false;
    // 浮层每次打开由面板 if 分支重建, @State 已回到初值; 序号从 1 起, 分页响应序号不符即丢弃
    this.loadMembers(true, ++this.membersSeq);
  }

  aboutToDisappear(): void {
    this.destroyed = true;
  }

  
  private async loadMembers(reset: boolean, seq?: number): Promise<void> {
    const s: number = seq !== undefined ? seq : this.membersSeq;
    // reset (首次打开/重试) 突破 in-flight 守卫, 旧请求由序号丢弃
    if (!reset && (this.membersLoading || this.membersEnd)) return;
    this.membersLoading = true;
    try {
      // ArkTS: 分页偏移对象先赋给 Record 变量再传
      const offset: Record<string, Object> = {};
      // D10 修复确认: 分页偏移取过滤后有效列表末项 — this.members 只含有效项 (下方 push 前跳过 null),
      // 且此处读取的是上一页 concat 完成后的列表 → 恒为末位有效成员, 不会指到被过滤的无效项
      if (!reset && this.members.length > 0) {
        const last = this.members[this.members.length - 1];
        // 服务端 (messages.getChatInviteImporters) 返回 offset 成员之后的数据 (不含 offset 本身,
        // tdesktop edit_peer_invite_link.cpp loadMoreRows 同款传上一页末项且无去重), 故不重复不遗漏
        offset['user_id'] = last.userId;
        offset['joined_chat_date'] = last.joinedDate;
      }
      const res = await TDLibService.getInstance().getChatInviteLinkMembers(
        this.chatId, this.link, offset, 100);
      if (s !== this.membersSeq || this.destroyed) return; // 重新加载/组件已销毁 → 丢弃过期响应
      this.membersFailed = false; // 请求成功: 复位失败态 (重试成功不再误显this.rs('load_fail', '加载失败'))
      this.membersTotal = Number(res['total_count'] ?? 0);
      const raw = res['members'] as Record<string, Object>[] | undefined;
      const list: InviteLinkMemberItem[] = [];
      if (raw) {
        // 并发批量取名 (原逐条串行 100 次往返 → 分片 Promise.all, 每片 20 并发)
        for (let i = 0; i < raw.length; i += 20) {
          const slice = raw.slice(i, i + 20);
          const batch = await Promise.all(slice.map(
            async (m: Record<string, Object>): Promise<InviteLinkMemberItem | null> => {
              const uid = Number(m['user_id'] ?? 0);
              if (uid <= 0) return null;
              let name = this.rs('user', '用户 ') + String(uid);
              try {
                const u = await ChatFacade.get().getUser(uid);
                name = String((u['first_name'] ?? '') + ' ' + (u['last_name'] ?? '')).trim();
                if (name.length === 0) name = this.rs('user', '用户 ') + String(uid);
              } catch (e) {
                // 取名失败用占位
              }
              return {
                userId: uid,
                name: name,
                joinedDate: Number(m['joined_chat_date'] ?? 0),
              };
            }));
          for (const it of batch) {
            if (it !== null) list.push(it);
          }
          if (s !== this.membersSeq || this.destroyed) return; // 重新加载/已销毁后丢弃剩余分片
        }
      }
      if (reset) {
        this.members = list;
      } else {
        this.members = this.members.concat(list);
      }
      this.memberDs.update(this.members);
      // 翻页终止: 空页/非整页/已达 total_count 任一即止; total_count 缺失或为 0 (异常响应) 时
      // 跳过总数比较 — 否则 members.length >= 0 恒真, 整页(恰 100 条)第一页后即提前终止, 后续页漏载
      this.membersEnd = list.length === 0 || list.length < 100
        || (this.membersTotal > 0 && this.members.length >= this.membersTotal);
    } catch (e) {
      if (s !== this.membersSeq || this.destroyed) return;
      this.membersFailed = true;
      this.getUIContext().getPromptAction().showToast({ message: this.rs('load_fail', '加载失败') });
    } finally {
      if (s === this.membersSeq && !this.destroyed) {
        this.membersLoading = false;
      }
    }
  }

  build() {
    Stack() {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor($r('app.color.pc_overlay'))
        .onClick(() => { this.onClose(); })
      Column() {
        Row() {
          Text(this.rs('invite_members_count_prefix', '已加入用户 (') + String(this.membersTotal) + ')')
            .fontSize(15)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.pc_text'))
            .layoutWeight(1)
          Text('✕')
            .fontSize(16)
            .fontColor($r('app.color.pc_text_secondary'))
            .onClick(() => { this.onClose(); })
            .accessibilityText(this.rs('infoact_close', '关闭'))
        }
        .width('100%')
        .padding({ left: 16, right: 16, bottom: 10 })
        if (this.membersLoading && this.members.length === 0) {
          Column() {
            Text(this.rs('loading', '加载中…')).fontSize(13).fontColor($r('app.color.pc_text_hint'))
          }
          .width('100%')
          .height(220)
          .justifyContent(FlexAlign.Center)
        } else if (this.membersFailed && this.members.length === 0) {
          Column() {
            Text(this.rs('load_fail', '加载失败')).fontSize(13).fontColor($r('app.color.pc_red'))
            Text(this.rs('click_retry', '点击重试'))
              .fontSize(12)
              .fontColor($r('app.color.pc_accent'))
              .margin({ top: 6 })
              .onClick(() => { this.loadMembers(true); })
          }
          .width('100%')
          .height(220)
          .justifyContent(FlexAlign.Center)
        } else if (this.members.length === 0) {
          Column() {
            Text(this.rs('invite_members_none', '暂无用户通过该链接加入')).fontSize(13).fontColor($r('app.color.pc_text_hint'))
          }
          .width('100%')
          .height(220)
          .justifyContent(FlexAlign.Center)
        } else {
          List() {
            LazyForEach(this.memberDs, (m: InviteLinkMemberItem) => {
              ListItem() {
                InviteLinkMemberRow({ item: m })
              }
            }, (m: InviteLinkMemberItem) => String(m.userId))
          }
          .layoutWeight(1)
          .divider({ strokeWidth: 0.5, color: $r('app.color.pc_divider') })
          .onReachEnd(() => { this.loadMembers(false); })
        }
      }
      .width('92%')
      .height('80%')
      .constraintSize({ maxWidth: 340, maxHeight: 420 })
      .borderRadius(12)
      .backgroundColor($r('app.color.pc_header'))
      .padding({ top: 14, bottom: 10 })
    }
    .width('100%')
    .height('100%')
    .alignContent(Alignment.Center)
  }
}
import { TDLibService } from '@tgoh/core';
import { ChatFacade } from '@tgoh/core';
import { tdUserToTGUser } from '@tgoh/core';
import { TGUser } from '@tgoh/core';
import { avatarColor } from '@tgoh/uicomponents';
import { PCPageShell } from '@tgoh/uicomponents';


/** 转让面板成员列表分页单页大小 (同 InfoPanel MEMBER_PAGE_SIZE) */
const TRANSFER_PAGE_SIZE: number = 100;
/** 分页封顶页数 (全滤页/首屏填充续拉防极端大群无限拉取; 上限 2000 原始行扫描) */
const TRANSFER_MAX_PAGES: number = 20;
/** 首屏填充下限 (续拉直至展示条数达到该值, 保证列表超出视口可滚动触发 onReachEnd 续页) */
const TRANSFER_MIN_FILL: number = 40;

interface TransferMember {
  userId: number;
  name: string;
}

/** 成员列表 LazyForEach 数据源 (R44 A2: ForEach → LazyForEach 渲染面虚拟化;
 *  R46 A3: 数据面游标分页 — 分页取回过滤后 append, 逐条 onDataAdd 增量刷新) */
class TransferMemberDataSource implements IDataSource {
  private items: TransferMember[] = [];
  private listeners: DataChangeListener[] = [];

  totalCount(): number {
    return this.items.length;
  }

  getData(index: number): TransferMember {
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

  /** 整表替换 (首屏加载完成 / 失败清空) */
  update(items: TransferMember[]): void {
    this.items = items;
    for (const l of this.listeners) {
      l.onDataReloaded();
    }
  }

  /** 追加一页 (onReachEnd 续拉, 逐条 onDataAdd 增量刷新仅新增区段, 对齐 ForumTopicsPanel 范式) */
  append(items: TransferMember[]): void {
    if (items.length === 0) return;
    for (const it of items) {
      this.items.push(it);
      for (const l of this.listeners) {
        l.onDataAdd(this.items.length - 1);
      }
    }
  }
}


 /**
 * 转让所有权面板 (阶段 F3, tdesktop 群设置"转让所有权"; R46 A3: 成员列表数据面游标分页)
 * - 成员列表 (getChatMembers 游标分页, 跳过自己; bot 直接过滤不可选) → 点击选中
 * - 密码输入 (TextInput Password) → 弹窗二次确认 (红字按钮) → 确认转让 (transferChatOwnership, tl:13413)
 * - bot/已删除用户不能作为转让目标 (tl:13413); 未开 2FA 时密码留空即可; 失败 toast 提示
 * - 分页语义: 下一页 offset 按「服务端已消费原始行数」推进 (含被滤行), 修复客户端过滤与 offset 分页冲突 (R45 D5-F3 阻塞点)
 */
@ComponentV2
export struct TransferOwnershipPanel {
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
  @Param onDone: () => void = () => {};   // 转让成功回调 (InfoPanel 刷新管理状态/成员角色; 可选, 旧调用方兼容)
  @Local members: TransferMember[] = [];
  /** 成员列表 LazyForEach 数据源 (R44 A2: 与 @State members 同源镜像, update/append 驱动) */
  private ds: TransferMemberDataSource = new TransferMemberDataSource();
  @Local loading: boolean = false;
  @Local selected: TransferMember | undefined = undefined;
  @Local password: string = '';
  @Local transferring: boolean = false;
  /** 自己的 id (转让目标不能是自己; 首屏查询一次, 分页复用) */
  private myId: number = 0;
  /** 分页游标: 服务端已消费原始行数 (含被滤的 bot/自己行) — 修复客户端过滤与 offset 分页冲突 (R45 D5-F3) */
  private memberOffset: number = 0;
  /** 是否还有下一页 (服务端页返回 == 单页大小视为有更多) */
  private membersHasMore: boolean = false;
  /** 已取页数 (全滤页/首屏填充续拉封顶, 防极端大群无限拉取) */
  private pagesFetched: number = 0;
  /** 已展示成员 id 集合 (防御去重: 分页间隔成员变动致服务端序漂移时跳过重复) */
  private seenIds: Set<number> = new Set<number>();
  /** 分页在途守卫 (防 onReachEnd 高频触发重复拉页) */
  private membersLoading: boolean = false;

  aboutToAppear(): void {
    this.loadMembers();
  }

  private async loadMembers(): Promise<void> {
    this.loading = true;
    try {
      // 自己的 id (转让目标不能是自己); 查询失败按 0 (过滤退化为仅 bot/无效行)
      let myId: number = 0;
      try {
        const me = await TDLibService.getInstance().getMe();
        myId = (me['id'] as number) ?? 0;
      } catch (e) {
        myId = 0;
      }
      this.myId = myId;
      this.memberOffset = 0;
      this.membersHasMore = true;
      this.pagesFetched = 0;
      this.seenIds.clear();
      this.members = [];
      this.ds.update([]);
      await this.fetchNextPage();
    } finally {
      this.loading = false;
    }
  }

  /** 拉取一页并追加展示 (R46 A3: 游标语义 — 下一页 offset 按「服务端已消费原始行数」推进,
   *  含被过滤的 bot/自己行, 而非展示条数; 修复 R45 D5-F3 阻塞点「客户端过滤与 offset 分页冲突」).
   *  全滤页 (整页 bot/无效行) 与首屏填充不足时循环续拉, TRANSFER_MAX_PAGES 封顶 */
  private async fetchNextPage(): Promise<void> {
    if (this.membersLoading || !this.membersHasMore) return;
    this.membersLoading = true;
    try {
      while (this.pagesFetched < TRANSFER_MAX_PAGES && this.membersHasMore
        && this.members.length < TRANSFER_MIN_FILL) {
        const res = await TDLibService.getInstance().getChatMembers(this.chatId, TRANSFER_PAGE_SIZE, '', this.memberOffset);
        const raw = res['members'] as Record<string, Object>[] | undefined;
        this.pagesFetched++;
        this.memberOffset += raw ? raw.length : 0;   // 游标按原始行数推进 (含被滤行)
        this.membersHasMore = raw !== undefined && raw.length >= TRANSFER_PAGE_SIZE;
        const page: TransferMember[] = [];
        if (raw) {
          // 16 并发取名 (同 InfoPanel 先例)
          const BATCH = 16;
          for (let i = 0; i < raw.length; i += BATCH) {
            const batch = raw.slice(i, i + BATCH);
            const results = await Promise.all(batch.map(async (m: Record<string, Object>): Promise<TransferMember | undefined> => {
              const sender = m['member_id'] as Record<string, Object> | undefined;
              const uid = sender ? (sender['user_id'] as number) : 0;
              // 去重守卫: 分页间隔成员变动可能致服务端序漂移, 已见 id 跳过 (游标正确时正常路径不触发)
              if (uid <= 0 || uid === this.myId || this.seenIds.has(uid)) return undefined;
              try {
                const u = await ChatFacade.get().getUser(uid);
                const tg: TGUser = tdUserToTGUser(u);
                // bot 不能作为转让目标 (tl:13413: 不可转给 bot 或已删除用户) → 过滤不可选
                if (tg.isBot) return undefined;
                this.seenIds.add(uid);
                const name: string = (tg.firstName + ' ' + tg.lastName).trim();
                return { userId: uid, name: name.length > 0 ? name : this.rs('user', '用户 ') + String(uid) } as TransferMember;
              } catch (e) {
                return undefined;
              }
            }));
            for (const r of results) {
              if (r !== undefined) page.push(r);
            }
          }
        }
        if (page.length > 0) {
          this.members = this.members.concat(page);
          this.ds.append(page);
        }
      }
      if (this.pagesFetched >= TRANSFER_MAX_PAGES) {
        this.membersHasMore = false;   // 封顶后停更 (后续 onReachEnd 短路)
      }
    } catch (e) {
      // 首屏失败清空 (原行为, 空态可重试); 追加页失败保留已加载列表并停更 (防滚动重复触发)
      if (this.members.length === 0) {
        this.members = [];
        this.ds.update([]);
      } else {
        // P3-01: 追加页失败静默停更无反馈 → 补 toast (同 ForumTopicsPanel/ChatInviteLinksPanel 先例, load_fail 键)
        this.membersHasMore = false;
        this.getUIContext().getPromptAction().showToast({ message: this.rs('load_fail', '加载失败') });
      }
    } finally {
      this.membersLoading = false;
    }
  }

  /** onReachEnd 触底续拉 (游标已推进到「已取原始行数」, 无需额外参数) */
  private async loadMoreMembers(): Promise<void> {
    await this.fetchNextPage();
  }

  
  private confirmDialog(title: string, message: string, confirmText: string): Promise<boolean> {
    return new Promise<boolean>((resolve: (v: boolean) => void) => {
      this.getUIContext().showAlertDialog({
        title: title,
        message: message,
        autoCancel: true,
        primaryButton: {
          value: this.rs('infoact_dialog_cancel', '取消'),
          action: () => { resolve(false); }
        },
        secondaryButton: {
          value: confirmText,
          fontColor: $r('app.color.pc_red'),
          action: () => { resolve(true); }
        }
      });
    });
  }

  private async doTransfer(): Promise<void> {
    if (this.selected === undefined) return;
    // 转让不可撤销 → 执行前弹窗二次确认
    const ok: boolean = await this.confirmDialog(
      this.rs('transfer_ownership', '转让所有权'),
      this.rs('transfer_confirm_tpl', '确定将本群的所有权转让给 ') + this.selected.name + this.rs('transfer_confirm_suffix', '？\n此操作不可撤销。'),
      this.rs('confirm_transfer', '确认转让'));
    if (!ok) return;
    this.transferring = true;
    try {
      // 2FA 已开启时需密码; 未开启传空串即可 (TDLib 语义)
      let pwd: string = this.password;
      try {
        const st = await TDLibService.getInstance().getPasswordState();
        if ((st['has_password'] as boolean) ?? false) {
          if (pwd.length === 0) {
            this.getUIContext().getPromptAction().showToast({ message: this.rs('adminr_2fa_required', '已开启两步验证，请输入密码') });
            this.transferring = false;
            return;
          }
        } else {
          pwd = '';
        }
      } catch (e) {
        // 查询 2FA 状态失败按无密码处理, 失败由 TDLib 报错提示
      }
      await TDLibService.getInstance().transferChatOwnership(this.chatId, this.selected.userId, pwd);
      this.getUIContext().getPromptAction().showToast({ message: this.rs('adminr_ownership_transferred', '所有权已转让') });
      this.onDone();   // 先回调刷新 (InfoPanel 管理状态/成员角色), 再关闭
      this.onClose();
    } catch (e) {
      const msg: string = String((e as Record<string, Object>)['message'] ?? '');
      this.getUIContext().getPromptAction().showToast({ message: msg.length > 0 ? this.rs('adminr_transfer_failed_prefix', '转让失败: ') + msg : this.rs('adminr_transfer_failed_confirm', '转让失败，请确认权限与密码') });
    } finally {
      this.transferring = false;
    }
  }

  build() {
    PCPageShell({
      mode: 'back',
      title: this.rs('transfer_ownership', '转让所有权'),
      onBack: () => { this.onClose(); },
      contentContainer: 'plain',
      contentBg: $r('app.color.pc_header')
    }) {
      Column() {
        Text(this.rs('transfer_pick_hint', '选择要转让给的成员（仅群主可操作；bot 不可转让）'))
          .fontSize(11)
          .fontColor($r('app.color.pc_text_hint'))
          .width('100%')
          .padding({ left: 16, top: 8, bottom: 4 })

      if (this.loading) {
        Column() {
          Text(this.rs('loading', '加载中…')).fontSize(13).fontColor($r('app.color.pc_text_hint'))
        }
        .width('100%')
        .layoutWeight(1)
        .justifyContent(FlexAlign.Center)
      } else if (this.members.length === 0) {
        Column() {
          Text(this.rs('transfer_none', '无可转让成员')).fontSize(13).fontColor($r('app.color.pc_text_hint'))
        }
        .width('100%')
        .layoutWeight(1)
        .justifyContent(FlexAlign.Center)
      } else {
        List() {
          LazyForEach(this.ds, (m: TransferMember) => {
            ListItem() {
              Row() {
                Text(m.name.charAt(0))
                  .width(34)
                  .height(34)
                  .fontSize(14)
                  .fontColor(Color.White)
                  .textAlign(TextAlign.Center)
                  .backgroundColor(this.selected !== undefined && this.selected.userId === m.userId
                    ? $r('app.color.pc_accent') : avatarColor(m.userId))
                  .borderRadius(17)
                Text(m.name)
                  .fontSize(14)
                  .fontColor($r('app.color.pc_text'))
                  .layoutWeight(1)
                  .margin({ left: 10 })
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                if (this.selected !== undefined && this.selected.userId === m.userId) {
                  Text('✓')
                    .fontSize(14)
                    .fontColor($r('app.color.pc_accent'))
                }
              }
              .width('100%')
              .padding({ left: 16, right: 16, top: 8, bottom: 8 })
              .backgroundColor(this.selected !== undefined && this.selected.userId === m.userId
                ? $r('app.color.pc_hover') : Color.Transparent)
              .onClick(() => {
                this.selected = m;
                this.password = '';
              })
            }
          }, (m: TransferMember) => String(m.userId))
        }
        .layoutWeight(1)
        .divider({ strokeWidth: 0.5, color: $r('app.color.pc_divider') })
        .onReachEnd(() => { this.loadMoreMembers(); })   // R46 A3: 触底续拉下一页 (游标按已取原始行数推进)

        // 底部: 选中成员后显示密码输入 + 确认
        if (this.selected !== undefined) {
          Column() {
            Row() {
              TextInput({ placeholder: this.rs('adminr_2fa_pwd_hint', '两步验证密码（未开启可留空）'), text: this.password })
                .type(InputType.Password)
                .fontSize(13)
                .layoutWeight(1)
                .height(36)
                .backgroundColor($r('app.color.pc_bg'))
                .onChange((v: string) => { this.password = v; })
              Button(this.transferring ? this.rs('adminr_transferring', '转让中…') : this.rs('confirm_transfer', '确认转让'))
                .fontSize(12)
                .backgroundColor($r('app.color.pc_red'))
                .height(36)
                .margin({ left: 8 })
                .enabled(!this.transferring)
                .onClick(() => { this.doTransfer(); })
            }
            .width('100%')
            .padding({ left: 16, right: 16, top: 10, bottom: 10 })
            .backgroundColor($r('app.color.pc_header'))
          }
        }
      }
      }
      .width('100%')
      .height('100%')
    }
  }
}
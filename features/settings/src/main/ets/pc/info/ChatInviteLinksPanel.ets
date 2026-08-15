import { TDLibService, WantHost } from '@tgoh/core';
import { promptAction } from '@kit.ArkUI';
import { pasteboard } from '@kit.BasicServicesKit';
import { formatDialogTime } from '@tgoh/utils';
import { PCPageShell } from '@tgoh/uicomponents';
// F29: 三个浮层拆为独立组件; InviteLinkItem 随编辑浮层下沉 (接口+组件同文件导出, 仿 FolderItemRow 模式避免循环依赖)
import { InviteLinkQrOverlay } from './InviteLinkQrOverlay';
import { InviteLinkMembersOverlay } from './InviteLinkMembersOverlay';
import { InviteLinkEditOverlay, InviteLinkItem } from './InviteLinkEditOverlay';


/** 邀请链接列表数据源 (第5波 P1: ForEach → LazyForEach 虚拟化 — 邀请链接翻页可达数百条,
 *  ForEach 一次性创建全部子项超 50 即卡顿; LazyForEach 按可视区懒渲染 + 离屏回收;
 *  update 整表同步 (onDataReloaded), 与 JoinRequestsPanel.JoinRequestsDataSource 同模式)
 *  LazyForEach 键 = 邀请链接串 (全局唯一业务 id, 与原 ForEach key 同源) */
class InviteLinkDataSource implements IDataSource {
  private items: InviteLinkItem[] = [];
  private listeners: DataChangeListener[] = [];

  totalCount(): number {
    return this.items.length;
  }

  getData(index: number): InviteLinkItem {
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

  /** 整表同步 (调用方先更新 @Local links/revoked 再回填当前 tab 数组; onDataReloaded 仅重建可视区行) */
  update(items: InviteLinkItem[]): void {
    this.items = items;
    for (const l of this.listeners) {
      l.onDataReloaded();
    }
  }
}


 /**
 * 邀请链接管理面板 (tdesktop 邀请链接管理对话框)
 * - 活跃/已撤销双 tab
 * - 操作: 复制 / 编辑 (名称/限额/过期) / 撤销 / 删除已撤销链接 / 恢复主链接
 * - 顶部显示使用统计 (getChatInviteLinkCounts)
 * - 权限门控: 非管理员或无 can_invite_users 权限时不显示 新建/换主链接/编辑 入口
 */
@ComponentV2
export struct ChatInviteLinksPanel {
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
  @Local links: InviteLinkItem[] = [];
  @Local revoked: InviteLinkItem[] = [];
  @Local tabRevoked: boolean = false;
  @Local loading: boolean = false;
  
  @Local failed: boolean = false;
  @Local linkCounts: string = '';
  @Local hoveredLink: string = '';
  
  @Local showQr: boolean = false;
  @Local qrLink: string = '';
  
  @Local showMembers: boolean = false;
  @Local membersLink: string = '';
  
  @Local loadingMore: boolean = false;
  private activeTotal: number = 0;
  private revokedTotal: number = 0;
  private activeEnded: boolean = false;
  private revokedEnded: boolean = false;
  
  @Local editTarget: InviteLinkItem | null = null;
  
  @Local showCreate: boolean = false;
  @Local createName: string = '';
  @Local createExpire: string = '';
  @Local createLimit: string = '';
  @Local createApproval: boolean = false;
  @Local createSaving: boolean = false;
  
  private linksSeq: number = 0;

  /** LazyForEach 数据源 (ForEach → LazyForEach 虚拟化; 每次 links/revoked 变更或 tab 切换后 update 同步) */
  private ds: InviteLinkDataSource = new InviteLinkDataSource();
  
  @Local canManage: boolean = false;
  private myId: number = 0;

  aboutToAppear(): void {
    this.reload();
    this.loadPermission();
  }

  private parseLink(raw: Record<string, Object>): InviteLinkItem {
    return {
      link: String(raw['invite_link'] ?? ''),
      name: String(raw['name'] ?? ''),
      memberCount: Number(raw['member_count'] ?? 0),
      memberLimit: Number(raw['member_limit'] ?? 0),
      expirationDate: Number(raw['expiration_date'] ?? 0),
      isRevoked: (raw['is_revoked'] as boolean) === true,
      isPrimary: (raw['is_primary'] as boolean) === true,
      pendingJoinRequestCount: Number(raw['pending_join_request_count'] ?? 0),
      createsJoinRequest: (raw['creates_join_request'] as boolean) === true,
      date: Number(raw['date'] ?? 0),
    };
  }

  
  private createNew(): void {
    this.createName = '';
    this.createExpire = '0';
    this.createLimit = '0';
    this.createApproval = false;
    this.createSaving = false;
    this.showCreate = true;
  }

  
  private async submitCreate(): Promise<void> {
    const now = Math.floor(Date.now() / 1000);
    const expireDays = Number(this.createExpire);
    const expiration = (isNaN(expireDays) || expireDays <= 0) ? 0 : now + Math.floor(expireDays) * 86400;
    const limitInput = Number(this.createLimit);
    const memberLimit = (isNaN(limitInput) || limitInput <= 0) ? 0 : Math.min(Math.floor(limitInput), 99999);
    this.createSaving = true;
    try {
      // Y02a 收敛: createChatInviteLink 全参封装 — 表单全参 (expiration_date/member_limit/
      // creates_join_request); 服务端要求审批链接 member_limit 必须为 0
      await TDLibService.getInstance().createChatInviteLink(this.chatId,
        this.createName.trim().slice(0, 32), expiration, this.createApproval ? 0 : memberLimit,
        this.createApproval);
      this.showCreate = false;
      this.getUIContext().getPromptAction().showToast({ message: this.rs('invite_created', '已创建新链接') });
      this.reload();
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: this.rs('create_failed', '创建失败') });
    } finally {
      this.createSaving = false;
    }
  }

  private async reload(): Promise<void> {
    this.linksSeq++;
    this.loading = true;
    this.loadingMore = false;
    this.activeTotal = 0;
    this.revokedTotal = 0;
    this.activeEnded = false;
    this.revokedEnded = false;
    try {
      const svc = TDLibService.getInstance();
      // 并行获取 (互不依赖, 原串行首屏 3 次 RTT)
      const results = await Promise.all([
        svc.getChatInviteLinks(this.chatId, false),
        svc.getChatInviteLinks(this.chatId, true),
        svc.getChatInviteLinkCounts(this.chatId),
      ]);
      const active = results[0];
      const revokedRes = results[1];
      const counts = results[2];
      const act = active['invite_links'] as Record<string, Object>[] | undefined;
      const rev = revokedRes['invite_links'] as Record<string, Object>[] | undefined;
      this.links = act !== undefined ? act.map((r: Record<string, Object>) => this.parseLink(r)) : [];
      this.revoked = rev !== undefined ? rev.map((r: Record<string, Object>) => this.parseLink(r)) : [];
      this.ds.update(this.tabRevoked ? this.revoked : this.links); // LazyForEach 整表同步
      this.activeTotal = Number(active['total_count'] ?? 0);
      this.revokedTotal = Number(revokedRes['total_count'] ?? 0);
      // tl:2621 chatInviteLinkCounts { invite_link_counts: vector<chatInviteLinkCount> };
      // tl:2618 元素 { user_id, invite_link_count, revoked_invite_link_count } —
      // 无顶层单数字段, 链接总数 = 各创建者 invite_link_count 求和 (原读 c['invite_link_count'] 恒 undefined)
      const c = counts as Record<string, Object>;
      const cArr = c['invite_link_counts'] as Record<string, Object>[] | undefined;
      let totalLinks = 0;
      if (cArr !== undefined) {
        for (const item of cArr) {
          totalLinks += Number(item['invite_link_count'] ?? 0);
        }
      }
      this.linkCounts = ' ' + String(totalLinks) + this.rs('invite_count_suffix', ' 个链接');
      this.failed = false;
    } catch (e) {
      this.failed = true; // 保留旧列表, 不置空伪装this.rs('no_invite_link', '暂无邀请链接')
      this.getUIContext().getPromptAction().showToast({ message: this.rs('load_fail', '加载失败') });
    } finally {
      this.loading = false;
    }
  }

  
   /**
   *  chat.permissions 仅含"非管理员默认权限" (tl:3562), 不能用于判断当前用户权利 */
  private async loadPermission(): Promise<void> {
    try {
      if (this.myId <= 0) {
        const me = await TDLibService.getInstance().getMe();
        this.myId = me['id'] as number;
      }
      if (this.myId <= 0) {
        this.canManage = false;
        return;
      }
      const res = await TDLibService.getInstance().getChatMember(this.chatId, this.myId);
      const status = res['status'] as Record<string, Object> | undefined;
      const st: string = status ? String(status['@type'] ?? '') : '';
      if (st === 'chatMemberStatusCreator') {
        this.canManage = true;
      } else if (st === 'chatMemberStatusAdministrator' && status !== undefined) {
        const rights = status['rights'] as Record<string, Object> | undefined;
        this.canManage = rights !== undefined && (rights['can_invite_users'] as boolean) === true;
      } else {
        this.canManage = false;
      }
    } catch (e) {
      this.canManage = false; // 身份查询失败按无权限处理, 不显示管理入口
    }
  }

  
  private async loadMoreLinks(): Promise<void> {
    if (this.loading || this.loadingMore) return;
    const revoked = this.tabRevoked;
    const list = revoked ? this.revoked : this.links;
    const total = revoked ? this.revokedTotal : this.activeTotal;
    const ended = revoked ? this.revokedEnded : this.activeEnded;
    if (list.length === 0 || ended || list.length >= total) return;
    const last = list[list.length - 1];
    const seq = this.linksSeq; // reload 会递增序号, 响应回来不符即丢弃
    this.loadingMore = true;
    try {
      const res = await TDLibService.getInstance().getChatInviteLinks(
        this.chatId, revoked, last.link, last.date, 50);
      if (seq !== this.linksSeq) return; // 期间 reload → 列表已重置, 丢弃过期响应防重复行
      const raw = res['invite_links'] as Record<string, Object>[] | undefined;
      const parsed = raw !== undefined ? raw.map((r: Record<string, Object>) => this.parseLink(r)) : [];
      if (parsed.length === 0) {
        // 服务端无更多数据: 终止翻页
        if (revoked) {
          this.revokedEnded = true;
        } else {
          this.activeEnded = true;
        }
      } else if (revoked) {
        this.revoked = this.revoked.concat(parsed);
        this.ds.update(this.tabRevoked ? this.revoked : this.links); // LazyForEach 整表同步 (追加后)
        if (this.revoked.length >= this.revokedTotal) this.revokedEnded = true;
      } else {
        this.links = this.links.concat(parsed);
        this.ds.update(this.tabRevoked ? this.revoked : this.links); // LazyForEach 整表同步 (追加后)
        if (this.links.length >= this.activeTotal) this.activeEnded = true;
      }
    } catch (e) {
      if (seq !== this.linksSeq) return; // 过期响应不弹错
      this.getUIContext().getPromptAction().showToast({ message: this.rs('load_fail', '加载失败') });
    } finally {
      if (seq === this.linksSeq) {
        this.loadingMore = false;
      }
    }
  }

  private async copyLink(link: string): Promise<void> {
    try {
      // 鸿蒙 API: pasteboard.createData(MIMETYPE_TEXT_PLAIN, text) + getSystemPasteboard().setData —
      // 写剪贴板无权限限制 (读须 PasteButton 授权, 同 R36 ProxySettingsPanel 先例)
      const data = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, link);
      await pasteboard.getSystemPasteboard().setData(data);
      this.getUIContext().getPromptAction().showToast({ message: this.rs('link_copied', '链接已复制') });
    } catch (e) {
      // 复制失败静默
    }
  }

  
   /**
   *  拉起失败降级为复制+提示 (PC_39 分享链接菜单) */
  private async shareLink(link: string): Promise<void> {
    if (link.length === 0) return;
    const ok = await WantHost.getInstance().shareText(link);
    if (!ok) {
      // 系统分享不可用: 复制链接并提示, 保证分享动作不落空
      await this.copyLink(link);
    }
  }

  
   /**
   *  删除不可逆, 先确认; 成功后本地清理条目并递减计数, 不触发全量 reload (E-04) */
  private deleteRevoked(item: InviteLinkItem): void {
    this.getUIContext().getPromptAction().showDialog({
      title: this.rs('invite_delete', '删除链接'),
      message: this.rs('invite_delete_confirm', '删除后该链接将从已撤销列表中移除。确定删除？'),
      buttons: [
        { text: this.rs('infoact_dialog_cancel', '取消'), color: $r('app.color.pc_text_secondary') },
        { text: this.rs('infoact_dialog_delete', '删除'), color: $r('app.color.pc_red') },
      ],
    }).then(async (res: promptAction.ShowDialogSuccessResponse) => {
      if (res.index !== 1) return;
      try {
        // Y02a 收敛: deleteRevokedChatInviteLink 封装 (tl:12570)
        await TDLibService.getInstance().deleteRevokedChatInviteLink(this.chatId, item.link);
        const idx = this.revoked.findIndex((l: InviteLinkItem): boolean => l.link === item.link);
        if (idx >= 0) {
          this.revoked.splice(idx, 1); // 本地清理条目 (@Local 数组 splice 触发 UI 刷新)
          this.revokedTotal = Math.max(this.revokedTotal - 1, 0);
          this.ds.update(this.tabRevoked ? this.revoked : this.links); // LazyForEach 整表同步 (单条移除后)
        }
        this.getUIContext().getPromptAction().showToast({ message: this.rs('infoact_deleted', '已删除') });
      } catch (e) {
        this.getUIContext().getPromptAction().showToast({ message: this.rs('infoact_op_failed', '操作失败') });
      }
    }).catch(() => {});
  }

  
  private editLink(item: InviteLinkItem): void {
    if (item.isRevoked) return; // 已撤销链接服务端拒绝编辑, 防御守卫 (行入口已隐藏)
    this.editTarget = item;
  }

  
  private replacePrimary(): void {
    this.getUIContext().getPromptAction().showDialog({
      title: this.rs('invite_replace_primary', '更换主链接'),
      message: this.rs('invite_replace_primary_confirm', '将撤销当前主链接并生成新的主链接，旧链接不可恢复。确定更换？'),
      buttons: [
        { text: this.rs('infoact_dialog_cancel', '取消'), color: $r('app.color.pc_text_secondary') },
        { text: this.rs('recovery_change', '更换'), color: $r('app.color.pc_accent') },
      ],
    }).then(async (res: promptAction.ShowDialogSuccessResponse) => {
      if (res.index !== 1) return;
      try {
        await TDLibService.getInstance().replacePrimaryChatInviteLink(this.chatId);
        this.getUIContext().getPromptAction().showToast({ message: this.rs('invite_primary_replaced', '主链接已更换') });
        this.reload();
      } catch (e) {
        this.getUIContext().getPromptAction().showToast({ message: this.rs('infoact_op_failed', '操作失败') });
      }
    }).catch(() => {});
  }

  
  private openQr(item: InviteLinkItem): void {
    this.qrLink = item.link;
    this.showQr = true;
  }

  
  private openMembers(item: InviteLinkItem): void {
    this.membersLink = item.link;
    this.showMembers = true;
  }

  @Builder
  linkRow(item: InviteLinkItem) {
    Row() {
      Column() {
        Row() {
          // 图标: ⭐ 主链接 主链接星标未列入映射表, 保留 emoji
          // R27 REG-R2: 修复 R25 批量替换粘连事故 (P0-1 同款, R26-L5 扫描发现): 原
          // `(itthis.rs('invite_link', ...)e.length` 系工具把 `item.name` 中间段误替换,
          // 编译必失败; 恢复 item.name.length 判定, 尾部硬编码 '邀请链接' 一并走 rs fallback
          Text(item.isPrimary ? this.rs('invite_primary_badge', '⭐ 主链接') : (item.name.length > 0 ? item.name : this.rs('invite_link', '邀请链接')))
            .fontSize(13)
            .fontColor($r('app.color.pc_text'))
            .layoutWeight(1)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          if (item.pendingJoinRequestCount > 0) {
            Text(' ' + String(item.pendingJoinRequestCount) + this.rs('invite_pending_suffix', ' 待审批'))
              .fontSize(11)
              .fontColor($r('app.color.pc_warning'))
          }
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)
        Text(item.link)
          .fontSize(11)
          .fontColor($r('app.color.pc_text_hint'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .margin({ top: 2 })
        Text(this.linkMeta(item))
          .fontSize(10)
          .fontColor($r('app.color.pc_text_hint'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .margin({ top: 2 })
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)
      Row() {
        // 已撤销链接: 二维码/编辑无意义且服务端拒绝编辑, 隐藏 (G08 PC_39-2)
        if (!item.isRevoked) {
          Text(this.rs('invite_qr', '二维码'))
            .fontSize(11)
            .fontColor($r('app.color.pc_accent'))
            .onClick(() => { this.openQr(item); })
        }
        Text(this.rs('copy', '复制'))
          .fontSize(11)
          .fontColor($r('app.color.pc_accent'))
          .margin({ left: 8 })
          .onClick(() => { this.copyLink(item.link); })
        // 已撤销链接无分享意义 (链接已失效), 与二维码/编辑同条件隐藏 (PC_39 分享链接)
        if (!item.isRevoked) {
          Text(this.rs('share', '分享'))
            .fontSize(11)
            .fontColor($r('app.color.pc_accent'))
            .margin({ left: 8 })
            .onClick(() => { this.shareLink(item.link); })
        }
        Text(this.rs('invite_joined_users', '已加入用户'))
          .fontSize(11)
          .fontColor($r('app.color.pc_text_secondary'))
          .margin({ left: 8 })
          .onClick(() => { this.openMembers(item); })
        if (this.canManage && !item.isRevoked) {
          Text(this.rs('edit', '编辑'))
            .fontSize(11)
            .fontColor($r('app.color.pc_text_secondary'))
            .margin({ left: 8 })
            .onClick(() => { this.editLink(item); })
        }
        // 已撤销链接: 彻底删除入口 (deleteRevokedChatInviteLink, 需管理权限; E-04)
        if (this.canManage && item.isRevoked) {
          Text(this.rs('infoact_dialog_delete', '删除'))
            .fontSize(11)
            .fontColor($r('app.color.pc_red'))
            .margin({ left: 8 })
            .onClick(() => { this.deleteRevoked(item); })
        }
      }
      .margin({ left: 8 })
    }
    .width('100%')
    .padding({ left: 16, right: 16, top: 10, bottom: 10 })
    .backgroundColor(this.hoveredLink === item.link ? $r('app.color.pc_hover') : Color.Transparent)
    .onHover((h: boolean) => { this.hoveredLink = h ? item.link : ''; })
    .animation({ duration: 120, curve: Curve.EaseOut })
  }

  private linkMeta(item: InviteLinkItem): string {
    const parts: string[] = [];
    parts.push(item.memberCount + this.rs('invite_joined_count_suffix', ' 人已加入'));
    if (item.memberLimit > 0) parts.push(this.rs('invite_limit_prefix', '上限 ') + String(item.memberLimit));
    if (item.expirationDate > 0) parts.push(formatDialogTime(item.expirationDate) + this.rs('invite_expires_suffix', ' 过期'));
    return parts.join(' · ');
  }

  build() {
    PCPageShell({
      mode: 'back',
      title: this.rs('invite_link', '邀请链接'),
      onBack: () => { this.onClose(); },
      contentContainer: 'plain',
      // 原根背景 pc_header (白) → contentBg 铺满内容视口 (scroll/plain 容器均支持)
      contentBg: $r('app.color.pc_header')
    }) {
      Column() {
        // 统计 + 操作 (创建/管理入口按权限门控; 顶栏 actionText 为 init-once 参数, 无法跟随 canManage, 故置于内容区)
        Row() {
          Text(this.linkCounts)
            .fontSize(11)
            .fontColor($r('app.color.pc_text_hint'))
            .layoutWeight(1)
          if (this.canManage) {
            Text(this.rs('invite_new', '+ 新建'))
              .fontSize(12)
              .fontColor($r('app.color.pc_accent'))
              .onClick(() => { this.createNew(); })
            Text(this.rs('invite_set_primary', '换主链接'))
              .fontSize(12)
              .fontColor($r('app.color.pc_accent'))
              .margin({ left: 12 })
              .onClick(() => { this.replacePrimary(); })
          }
        }
        .width('100%')
        .padding({ left: 16, right: 16, top: 8, bottom: 8 })

        // tab
        Row() {
          Text(this.rs('invite_active', '活跃'))
            .fontSize(13)
            .fontColor(this.tabRevoked ? $r('app.color.pc_text_secondary') : $r('app.color.pc_accent'))
            .fontWeight(this.tabRevoked ? FontWeight.Normal : FontWeight.Medium)
            .padding({ left: 16, right: 16, top: 6, bottom: 6 })
            .onClick(() => { this.tabRevoked = false; this.ds.update(this.links); })
          Text(this.rs('invite_edit_revoked', '已撤销'))
            .fontSize(13)
            .fontColor(this.tabRevoked ? $r('app.color.pc_accent') : $r('app.color.pc_text_secondary'))
            .fontWeight(this.tabRevoked ? FontWeight.Medium : FontWeight.Normal)
            .padding({ left: 16, right: 16, top: 6, bottom: 6 })
            .onClick(() => { this.tabRevoked = true; this.ds.update(this.revoked); })
        }
        .width('100%')
        .height(36)
        .backgroundColor($r('app.color.pc_hover'))

        // 列表 (空态按当前 tab 判断; 链接列表 onReachEnd 翻页)
        if (this.loading) {
          Column() {
            Text(this.rs('loading', '加载中…')).fontSize(13).fontColor($r('app.color.pc_text_hint'))
          }
          .width('100%')
          .layoutWeight(1)
          .justifyContent(FlexAlign.Center)
        } else if (this.failed && (this.tabRevoked ? this.revoked : this.links).length === 0) {
          Column() {
            Text(this.rs('load_fail', '加载失败')).fontSize(13).fontColor($r('app.color.pc_red'))
            Text(this.rs('click_retry', '点击重试'))
              .fontSize(12)
              .fontColor($r('app.color.pc_accent'))
              .margin({ top: 6 })
              .onClick(() => { this.reload(); })
          }
          .width('100%')
          .layoutWeight(1)
          .justifyContent(FlexAlign.Center)
        } else if ((this.tabRevoked ? this.revoked : this.links).length === 0) {
          Column() {
            Text(this.tabRevoked ? this.rs('invite_none_revoked', '暂无已撤销链接') : this.rs('no_invite_link', '暂无邀请链接'))
              .fontSize(13)
              .fontColor($r('app.color.pc_text_hint'))
          }
          .width('100%')
          .layoutWeight(1)
          .justifyContent(FlexAlign.Center)
        } else {
          List() {
            // 第5波 P1: ForEach → LazyForEach 虚拟化 (邀请链接翻页可达数百条, ForEach 一次性创建全部子项
            // 超 50 即卡顿; LazyForEach 按可视区懒渲染 + 离屏回收; 键 = 邀请链接串, 全局唯一业务 id)
            LazyForEach(this.ds, (item: InviteLinkItem) => {
              ListItem() {
                this.linkRow(item)
              }
            }, (item: InviteLinkItem) => item.link)
            if (this.loadingMore) {
              ListItem() {
                Text(this.rs('loading', '加载中…'))
                  .fontSize(12)
                  .fontColor($r('app.color.pc_text_hint'))
                  .width('100%')
                  .textAlign(TextAlign.Center)
                  .padding(10)
              }
            }
          }
          .layoutWeight(1)
          .divider({ strokeWidth: 0.5, color: $r('app.color.pc_divider') })
          .onReachEnd(() => { this.loadMoreLinks(); })
        }

        // 链接二维码浮层 (独立组件 InviteLinkQrOverlay; 复制回调上抛共用 copyLink)
        if (this.showQr) {
          InviteLinkQrOverlay({
            link: this.qrLink,
            onClose: () => { this.showQr = false; },
            onCopy: (link: string) => { this.copyLink(link); },
          })
        }

        // 链接已加入用户浮层 (独立组件 InviteLinkMembersOverlay; 分页/数据内聚于浮层, 打开自动重建)
        if (this.showMembers) {
          InviteLinkMembersOverlay({
            chatId: this.chatId,
            link: this.membersLink,
            onClose: () => { this.showMembers = false; },
          })
        }

        // 编辑链接浮层 (独立组件 InviteLinkEditOverlay; 保存/撤销成功回调关闭浮层+reload, 失败保留输入)
        if (this.editTarget) {
          InviteLinkEditOverlay({
            chatId: this.chatId,
            target: this.editTarget,
            onCancel: () => { this.editTarget = null; },
            onSaved: () => { this.editTarget = null; this.reload(); },
            onRevoked: () => { this.editTarget = null; this.reload(); },
          })
        }

        // 新建链接表单浮层 (tdesktop MakeCreateLinkButton: 标题/过期/限额/需审批; 提交走 submitCreate)
        if (this.showCreate) {
          Stack() {
            Column()
              .width('100%')
              .height('100%')
              .backgroundColor($r('app.color.pc_overlay'))
              .onClick(() => { this.showCreate = false; })
            Column() {
              Text(this.rs('invite_create', '创建链接'))
                .fontSize(16)
                .fontWeight(FontWeight.Medium)
                .fontColor($r('app.color.pc_text'))

              Text(this.rs('link_name', '链接名称'))
                .fontSize(12)
                .fontColor($r('app.color.pc_text_hint'))
                .width('100%')
                .margin({ top: 14 })
              TextInput({ text: this.createName, placeholder: this.rs('invite_name_hint', '链接名称 (0-32 字符)') })
                .width('100%')
                .height(38)
                .fontSize(14)
                .margin({ top: 4 })
                .maxLength(32)
                .onChange((v: string) => { this.createName = v; })

              Text(this.rs('invite_expiry_hint', '过期时间 (天, 0=不过期)'))
                .fontSize(12)
                .fontColor($r('app.color.pc_text_hint'))
                .width('100%')
                .margin({ top: 12 })
              TextInput({ text: this.createExpire, placeholder: '0' })
                .width('100%')
                .height(38)
                .fontSize(14)
                .margin({ top: 4 })
                .onChange((v: string) => { this.createExpire = v; })

              Text(this.rs('invite_limit_hint', '人数上限 (0=不限, 最多 99999)'))
                .fontSize(12)
                .fontColor($r('app.color.pc_text_hint'))
                .width('100%')
                .margin({ top: 12 })
              TextInput({ text: this.createLimit, placeholder: '0' })
                .width('100%')
                .height(38)
                .fontSize(14)
                .margin({ top: 4 })
                .onChange((v: string) => { this.createLimit = v; })

              // 需审批开关 (开启时服务端要求 member_limit=0, 提交时强制归零)
              Row() {
                Column() {
                  Text(this.rs('invite_need_approval', '需管理员审批'))
                    .fontSize(14)
                    .fontColor($r('app.color.pc_text'))
                  Text(this.rs('invite_need_approval_desc', '用户通过链接加入需管理员批准'))
                    .fontSize(11)
                    .fontColor($r('app.color.pc_text_hint'))
                    .margin({ top: 2 })
                }
                .layoutWeight(1)
                .alignItems(HorizontalAlign.Start)
                Toggle({ type: ToggleType.Switch, isOn: this.createApproval })
                  .onChange((v: boolean) => { this.createApproval = v; })
              }
              .width('100%')
              .margin({ top: 12 })

              Row() {
                Button(this.rs('infoact_dialog_cancel', '取消'))
                  .fontSize(13)
                  .height(36)
                  .layoutWeight(1)
                  .backgroundColor($r('app.color.pc_divider'))
                  .fontColor($r('app.color.pc_text'))
                  .enabled(!this.createSaving)
                  .onClick(() => { this.showCreate = false; })
                Button(this.createSaving ? this.rs('creating', '创建中…') : this.rs('create', '创建'))
                  .fontSize(13)
                  .height(36)
                  .layoutWeight(1)
                  .backgroundColor($r('app.color.pc_accent'))
                  .fontColor(Color.White)
                  .margin({ left: 8 })
                  .enabled(!this.createSaving)
                  .onClick(() => { this.submitCreate(); })
              }
              .width('100%')
              .margin({ top: 16 })
            }
            .width('92%')
            .constraintSize({ maxWidth: 340 })
            .padding(20)
            .borderRadius(12)
            .backgroundColor($r('app.color.pc_header'))
          }
          .width('100%')
          .height('100%')
          .alignContent(Alignment.Center)
        }
      }
      .width('100%')
      .height('100%')
    }
  }
}
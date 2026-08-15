import { TDLibService } from '@tgoh/core';
import { ChatFacade } from '@tgoh/core';
import { avatarColor } from '@tgoh/uicomponents';
import { formatDialogTime } from '@tgoh/utils';
import { PCPageShell } from '@tgoh/uicomponents';


interface JoinRequestItem {
  userId: number;
  name: string;
  date: number;
  bio: string;
  /** 申请所经邀请链接 (原始 chatJoinRequest.invite_link; 分页游标回填用) */
  inviteLink: string;
}


interface JoinRequestPage {
  items: JoinRequestItem[];
  rawCount: number;
}


interface LinkFilterOption {
  value: string;
  label: string;
}


const PAGE_SIZE: number = 50;


/** 申请列表数据源 (R52 FIX-071: ForEach → LazyForEach, 只渲染可视区行, 待审批上千条不卡顿;
 *  reload 整表替换 / loadMore 去重追加 / decide 单条移除 均经 update 全量同步 (onDataReloaded),
 *  与 EventLogPanel.EventLogDataSource 同模式; LazyForEach 键必须全局唯一 — 用 userId+date) */
class JoinRequestsDataSource implements IDataSource {
  private items: JoinRequestItem[] = [];
  private listeners: DataChangeListener[] = [];

  totalCount(): number {
    return this.items.length;
  }

  getData(index: number): JoinRequestItem {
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

  /** 整表同步 (调用方先更新 @State requests 再回填; onDataReloaded 仅重建可视区行) */
  update(items: JoinRequestItem[]): void {
    this.items = items;
    for (const l of this.listeners) {
      l.onDataReloaded();
    }
  }
}


/**
 * 入群申请审批面板 (tdesktop 群设置"待审批申请")
 * getChatJoinRequests → 列表 (申请人/时间/简介, 分页增量加载) → 通过/拒绝 (processChatJoinRequest)
 * 「全部通过」: processChatJoinRequests 按当前链接维度批量 (invite_link 空=全部待审批,
 *   指定=仅该链接; tl:13982), 确认框 + 结果 toast (R27-L8 二期)
 * 骨架收敛: 头栏 → PCPageShell (mode='back'), 动态计数下沉内容区顶部 (参照 BlockedUsersPanel)
 */
@ComponentV2
export struct JoinRequestsPanel {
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
  @Param onChanged: () => void = () => {};
  @Local requests: JoinRequestItem[] = [];
  @Local loading: boolean = false;
  @Local loadingMore: boolean = false;
  @Local noMore: boolean = false;
  
  @Local failed: boolean = false;
  
  @Local pendingUserId: number = -1;
  @Local hoveredId: number = -1;
  
  @Local linkFilters: LinkFilterOption[] = [];
  
  @Local filterLink: string = '';
  
  @Local approvingAll: boolean = false;   // 批量通过请求中 (防连点)

  private filterSeq: number = 0;

  /** LazyForEach 数据源 (ForEach → LazyForEach 虚拟化; 每次 @State requests 变更后 update 同步) */
  private ds: JoinRequestsDataSource = new JoinRequestsDataSource();

  aboutToAppear(): void {
    this.loadFilters();
    this.reload();
  }

  /** 加载当前管理员创建的未撤销邀请链接作筛选下拉 (getChatInviteLinks creator=自己);
   *  失败仅丢筛选, 不影响申请列表 */
  private async loadFilters(): Promise<void> {
    try {
      const me = await TDLibService.getInstance().getMe();
      const myId = me['id'] as number;
      // Y02a 收敛: getChatInviteLinks 封装 (H11 版本, creatorUserId 尾参=自己, 未撤销, 取首页)
      const res = await TDLibService.getInstance().getChatInviteLinks(this.chatId, false, '', 0, 50, myId);
      const raw = res['invite_links'] as Record<string, Object>[] | undefined;
      const opts: LinkFilterOption[] = [];
      if (raw) {
        for (const r of raw) {
          const link = String(r['invite_link'] ?? '');
          if (link.length === 0) continue;
          let label = String(r['name'] ?? '').trim();
          if (label.length === 0) label = link.replace('https://', '');
          if (label.length > 28) label = label.substring(0, 28) + '…';
          opts.push({ value: link, label: label });
        }
      }
      this.linkFilters = opts;
    } catch (e) {
      this.linkFilters = [];
    }
  }

  
  private filterLabel(): string {
    for (const f of this.linkFilters) {
      if (f.value === this.filterLink) return f.label;
    }
    return this.rs('joinreq_all', '全部申请');
  }

  
  private switchFilter(link: string): void {
    if (link === this.filterLink) return;
    this.filterLink = link;
    this.reload();
  }

  
  @Builder
  filterMenu() {
    Menu() {
      MenuItem({ content: this.rs('joinreq_all', '全部申请') })
        .onClick(() => { this.switchFilter(''); })
      ForEach(this.linkFilters, (f: LinkFilterOption) => {
        MenuItem({ content: f.label })
          .onClick(() => { this.switchFilter(f.value); })
      }, (f: LinkFilterOption) => f.value)
    }
  }

  
  private async parseRequest(r: Record<string, Object>): Promise<JoinRequestItem | undefined> {
    const uid = Number(r['user_id'] ?? 0);
    if (uid <= 0) return undefined;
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
      date: Number(r['date'] ?? 0),
      bio: String(r['bio'] ?? ''),
      inviteLink: String(r['invite_link'] ?? ''),
    };
  }

  
  private async fetchPage(offsetRequest: Record<string, Object> | null): Promise<JoinRequestPage> {
    // C-09: 按链接筛选需要 invite_link/query 参数 (tl:13973); R27 起 network 封装已暴露 → 走封装, 不再 send 直调
    const res = await TDLibService.getInstance().getChatJoinRequests(
      this.chatId, PAGE_SIZE, offsetRequest, this.filterLink, '');
    const raw = res['requests'] as Record<string, Object>[] | undefined;
    const list: JoinRequestItem[] = [];
    if (raw) {
      const BATCH = 8;
      for (let i = 0; i < raw.length; i += BATCH) {
        const batch: Record<string, Object>[] = raw.slice(i, i + BATCH);
        const results: (JoinRequestItem | undefined)[] = await Promise.all(batch.map(
          (r: Record<string, Object>): Promise<JoinRequestItem | undefined> => this.parseRequest(r)));
        for (const item of results) {
          if (item !== undefined) list.push(item);
        }
      }
    }
    return { items: list, rawCount: raw ? raw.length : 0 };
  }

  private async reload(): Promise<void> {
    this.filterSeq++;
    const seq = this.filterSeq;   // 快照: 快速连切筛选时旧响应不得覆盖新列表
    this.loading = true;
    this.failed = false;
    this.loadingMore = false;
    this.noMore = false;
    try {
      const page = await this.fetchPage(null);
      if (seq !== this.filterSeq) return;   // 过期响应丢弃 (守卫语义与 loadMore 一致)
      this.requests = page.items;
      this.ds.update(this.requests);   // LazyForEach 整表同步 (onDataReloaded)
      // noMore 用过滤前原始条数判定 (user_id<=0 的无效申请可能被滤掉)
      if (page.rawCount < PAGE_SIZE) {
        this.noMore = true;
      }
    } catch (e) {
      if (seq !== this.filterSeq) return;
      this.requests = [];
      this.ds.update(this.requests);   // LazyForEach 整表同步 (失败清空)
      this.failed = true;
    } finally {
      this.loading = false;
    }
  }

  
  private async loadMore(): Promise<void> {
    if (this.loading || this.loadingMore || this.noMore || this.requests.length === 0) {
      return;
    }
    const last = this.requests[this.requests.length - 1];
    // 游标补全 chatJoinRequest 全字段 (含 invite_link, 上一页最后一条原样回填):
    // 当前 td 引擎仅消费 date/user_id (td/td/telegram/DialogParticipantManager.cpp
    // get_dialog_join_requests, offset_request 只读 user_id_/date_), 补全字段保证未来
    // 引擎升级 (如官方 TDLib) 可复用, 同用户经多链接申请边界不因缺字段丢位
    const cursor: Record<string, Object> = {
      '@type': 'chatJoinRequest',
      'user_id': last.userId,
      'date': last.date,
      'bio': last.bio,
      'invite_link': last.inviteLink,
    };
    const seq = this.filterSeq; // 切换筛选会递增序号, 响应回来不符即丢弃 (防旧筛选增量混入新列表)
    this.loadingMore = true;
    try {
      const page = await this.fetchPage(cursor);
      if (seq !== this.filterSeq) return;
      if (page.rawCount === 0) {
        this.noMore = true;
      } else {
        // 去重键 userId+date (与 LazyForEach 键一致): 同用户可再次申请 (新 date 为独立条目), 不得按 userId 合并丢弃
        const known: Set<string> = new Set<string>(
          this.requests.map((x: JoinRequestItem): string => String(x.userId) + '_' + String(x.date)));
        const fresh: JoinRequestItem[] = page.items.filter(
          (x: JoinRequestItem): boolean => !known.has(String(x.userId) + '_' + String(x.date)));
        this.requests = this.requests.concat(fresh);
        this.ds.update(this.requests);   // LazyForEach 整表同步 (去重追加后)
        if (page.rawCount < PAGE_SIZE) {
          this.noMore = true;
        }
      }
    } catch (e) {
      if (seq !== this.filterSeq) return; // 过期响应不弹错
      this.getUIContext().getPromptAction().showToast({ message: this.rs('eventlog_load_more_failed', '加载更多失败') });
    } finally {
      this.loadingMore = false;
    }
  }

  private async decide(item: JoinRequestItem, approve: boolean): Promise<void> {
    if (this.pendingUserId >= 0 || this.approvingAll) return; // 已有审批/批量进行中, 防重复提交
    this.pendingUserId = item.userId;
    try {
      await TDLibService.getInstance().processChatJoinRequest(this.chatId, item.userId, approve);
      // 同用户可有多条申请 (不同 date): 仅移除本次审批的那条, 其余保留
      this.requests = this.requests.filter((x: JoinRequestItem): boolean => x.userId !== item.userId || x.date !== item.date);
      this.ds.update(this.requests);   // LazyForEach 整表同步 (单条移除后)
      this.getUIContext().getPromptAction().showToast({ message: approve ? this.rs('joinreq_approved', '已通过') : this.rs('joinreq_declined', '已拒绝') });
      this.onChanged();
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: this.rs('infoact_op_failed', '操作失败') });
    } finally {
      this.pendingUserId = -1;
    }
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

  private async approveAll(): Promise<void> {
    if (this.approvingAll || this.loading || this.failed || this.requests.length === 0) return;
    // 计数 = 当前列表条数 (已按筛选维度过滤); 批量动作服务端全量处理 (含未加载分页)
    const ok: boolean = await this.confirmDialog(
      this.rs('infopanel_join_requests', '入群申请'),
      this.rs('joinreq_approve_all_confirm', '确定通过全部 %1$d 条待审批申请？', this.requests.length),
      this.rs('joinreq_approve_all', '全部通过'));
    if (!ok) return;
    this.approvingAll = true;
    try {
      // 批量通过: processChatJoinRequests 按当前链接维度 (invite_link 空=全部待审批,
      // 指定=仅该链接产生的申请; tl:13982, tdesktop 同款语义), approve=true 全部通过
      await TDLibService.getInstance().processChatJoinRequests(this.chatId, this.filterLink, true);
      this.getUIContext().getPromptAction().showToast({ message: this.rs('joinreq_approve_all_done', '已通过全部申请') });
      this.reload();   // 服务端全量处理, 本地列表整体刷新
      this.onChanged();
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: this.rs('infoact_op_failed', '操作失败') });
    } finally {
      this.approvingAll = false;
    }
  }

  build() {
    PCPageShell({
      mode: 'back',
      title: this.rs('infopanel_join_requests', '入群申请'),
      onBack: () => { this.onClose(); },
      contentContainer: 'plain',
      // 原根背景 pc_header (白) → contentBg 铺满内容视口 (scroll/plain 容器均支持)
      contentBg: $r('app.color.pc_header')
    }) {
      // 动态计数 (原顶栏标题): PCPageShell title 为静态属性不随 @State 更新, 计数下沉为内容区顶部一行
      Column() {
        // R27 修复: R25 批量替换把模板字符串误改坏 (joinreq_count_prefix 资源已就位, 一直未接)
        // R28-L8: 「全部通过」按钮挂计数行右侧 (列表非空时显示, 批量期间禁用)
        Row() {
          Text(this.rs('joinreq_count_prefix', '入群申请 (') + String(this.requests.length) + ')')
            .fontSize(12)
            .fontColor($r('app.color.pc_text_secondary'))
            .layoutWeight(1)
          if (this.requests.length > 0) {
            Text(this.rs('joinreq_approve_all', '全部通过'))
              .fontSize(12)
              .fontColor(Color.White)
              .padding({ left: 10, right: 10, top: 5, bottom: 5 })
              .borderRadius(6)
              .backgroundColor($r('app.color.pc_accent'))
              .margin({ right: 20 })
              .enabled(!this.approvingAll && !this.loading)
              .onClick(() => { this.approveAll(); })
          }
        }
        .width('100%')
        .padding({ left: 20, top: 10, bottom: 6 })

        // 链接筛选下拉 (C-09 G08 PC_39-11: 按邀请链接查看待审批; 无活跃链接时隐藏)
        if (this.linkFilters.length > 0) {
          Text(this.filterLabel() + ' ▾')
            .fontSize(12)
            .fontColor($r('app.color.pc_accent'))
            .padding({ left: 10, right: 10, top: 5, bottom: 5 })
            .borderRadius(6)
            .backgroundColor($r('app.color.pc_hover'))
            .margin({ left: 20, bottom: 6 })
            .bindMenu(this.filterMenu)
            .accessibilityText(this.rs('joinreq_filter_by_link', '按邀请链接筛选'))
        }

        if (this.loading) {
          Column() {
            Text(this.rs('loading', '加载中…')).fontSize(13).fontColor($r('app.color.pc_text_hint'))
          }
          .width('100%')
          .layoutWeight(1)
          .justifyContent(FlexAlign.Center)
        } else if (this.failed) {
          Column() {
            Text(this.rs('load_fail', '加载失败')).fontSize(13).fontColor($r('app.color.pc_text_hint'))
            Text(this.rs('export_retry', '重试'))
              .fontSize(13)
              .fontColor($r('app.color.pc_accent'))
              .margin({ top: 8 })
              .onClick(() => { this.reload(); })
          }
          .width('100%')
          .layoutWeight(1)
          .justifyContent(FlexAlign.Center)
        } else if (this.requests.length === 0) {
          Column() {
            Text(this.rs('joinreq_none', '暂无待审批申请')).fontSize(13).fontColor($r('app.color.pc_text_hint'))
          }
          .width('100%')
          .layoutWeight(1)
          .justifyContent(FlexAlign.Center)
        } else {
          List() {
            // R52 FIX-071: ForEach → LazyForEach 虚拟化 (List 下 ForEach 一次性创建全部子项,
            // 待审批上千条时渲染卡顿; LazyForEach 按可视区懒渲染 + 离屏回收, 键须全局唯一)
            LazyForEach(this.ds, (item: JoinRequestItem) => {
              ListItem() {
                Column() {
                  Row() {
                    Text(item.name.charAt(0))
                      .width(36)
                      .height(36)
                      .fontSize(14)
                      .fontColor(Color.White)
                      .textAlign(TextAlign.Center)
                      .backgroundColor(avatarColor(item.userId))
                      .borderRadius(18)
                    Column() {
                      Text(item.name)
                        .fontSize(14)
                        .fontColor($r('app.color.pc_text'))
                        .maxLines(1)
                        // 长名省略号截断 (对齐 BlockedUsersPanel), 防硬切字符/顶开右侧操作按钮
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                      Text(this.rs('joinreq_requested_prefix', '申请于 ') + formatDialogTime(item.date))
                        .fontSize(11)
                        .fontColor($r('app.color.pc_text_hint'))
                        .margin({ top: 2 })
                    }
                    .layoutWeight(1)
                    .margin({ left: 10 })
                    .alignItems(HorizontalAlign.Start)
                    Text(this.rs('joinreq_decline', '拒绝'))
                      .fontSize(12)
                      .fontColor($r('app.color.pc_text_secondary'))
                      .padding({ left: 10, right: 10, top: 5, bottom: 5 })
                      .borderRadius(6)
                      .backgroundColor($r('app.color.pc_hover'))
                      .enabled(this.pendingUserId !== item.userId && !this.approvingAll)
                      .onClick(() => { this.decide(item, false); })
                    Text(this.rs('joinreq_approve', '通过'))
                      .fontSize(12)
                      .fontColor(Color.White)
                      .padding({ left: 10, right: 10, top: 5, bottom: 5 })
                      .borderRadius(6)
                      .backgroundColor($r('app.color.pc_accent'))
                      .margin({ left: 8 })
                      .enabled(this.pendingUserId !== item.userId && !this.approvingAll)
                      .onClick(() => { this.decide(item, true); })
                  }
                  .width('100%')
                  .padding({ left: 16, right: 16, top: 8, bottom: 8 })
                  if (item.bio.length > 0) {
                    Text(item.bio.length > 60 ? item.bio.substring(0, 60) + '…' : item.bio)
                      .fontSize(12)
                      .fontColor($r('app.color.pc_text_secondary'))
                      .width('100%')
                      .padding({ left: 62, right: 16, bottom: 8 })
                  }
                }
                .width('100%')
                .backgroundColor(this.hoveredId === item.userId ? $r('app.color.pc_hover') : Color.Transparent)
                .onHover((h: boolean) => { this.hoveredId = h ? item.userId : -1; })
                .animation({ duration: 120, curve: Curve.EaseOut })
              }
            // LazyForEach 键: userId+date, 同用户多次申请并存时不冲突 (与去重键 userId+date 一致)
            }, (item: JoinRequestItem) => String(item.userId) + '_' + String(item.date))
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
          .onReachEnd(() => { this.loadMore(); })
        }
      }
      .width('100%')
      .height('100%')
    }
  }
}
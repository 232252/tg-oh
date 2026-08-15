import { TDLibService } from '@tgoh/core';
import { ChatFacade } from '@tgoh/core';
import { tdUserToTGUser } from '@tgoh/core';
import { TGUser } from '@tgoh/core';
import { avatarColor } from '@tgoh/uicomponents';
import { PCPageShell } from '@tgoh/uicomponents';


interface BlockedItem {
  userId: number;
  name: string;
}

/** 黑名单 LazyForEach 数据源 (契约 §2.1.D: 黑名单可超 50 条, 必过 LazyForEach 关;
 *  参照 MembersDataSource 同型 — 分页 append 增量通知 + unblock 单条删除,
 *  id→索引 Map 缓存 O(1) 定位; 面板 @Local items 与数据源双写同步
 *  (items 驱动计数/空态, ds 驱动行渲染), 同 JoinRequestsPanel 先例) */
class BlockedUsersDataSource implements IDataSource {
  private items: BlockedItem[] = [];
  private listeners: DataChangeListener[] = [];
  private idIndex: Map<number, number> = new Map<number, number>();

  totalCount(): number {
    return this.items.length;
  }

  getData(index: number): BlockedItem {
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

  /** 整表替换 (首屏/重试) */
  reset(items: BlockedItem[]): void {
    this.items = items;
    this.rebuildIdIndex();
    for (const l of this.listeners) {
      l.onDataReloaded();
    }
  }

  /** 追加一页 (onReachEnd 续载; 与 MembersDataSource.append 同款 — 整页追加完成后
   *  一次 onDataReloaded 批量刷新, LazyForEach 按 key 复用可见行, 仅新增区段重建) */
  append(items: BlockedItem[]): void {
    if (items.length === 0) return;
    this.items = this.items.concat(items);
    this.rebuildIdIndex();
    for (const l of this.listeners) {
      l.onDataReloaded();
    }
  }

  /** 解除屏蔽单条删除 (id→索引 Map O(1) 定位; 删除点后索引整体前移) */
  removeById(id: number): void {
    const idx = this.idIndex.get(id);
    if (idx === undefined) return;
    this.items.splice(idx, 1);
    for (let i = idx; i < this.items.length; i++) {
      this.idIndex.set(this.items[i].userId, i);
    }
    for (const l of this.listeners) {
      l.onDataDelete(idx);
    }
  }

  private rebuildIdIndex(): void {
    this.idIndex.clear();
    for (let i = 0; i < this.items.length; i++) {
      this.idIndex.set(this.items[i].userId, i);
    }
  }
}

/** 黑名单行 (LazyForEach 行组件 — hover 高亮自持 (行级 @Local, 原父级 hoveredId 互斥语义等价),
 *  解除屏蔽回调上抛; 原 ForEach 行原样提取, 视觉/交互零变化; 同 AddMemberPanel.ContactRow 同型;
 *  @ReusableV2 复用 (契约 §2.1.D), hover 随 aboutToReuse 清零) */
@ComponentV2
@ReusableV2
struct BlockedUserRow {
  /** i18n: 按资源名取文案 (与 BlockedUsersPanel.rs 同款; 行组件独立取词) */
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
  @Param item: BlockedItem = { userId: 0, name: '' };
  @Param onUnblock: (item: BlockedItem) => void = () => {};
  @Local hovered: boolean = false;

  /** @ReusableV2 复用钩子: @Local 不随复用自动重置 (契约 §2.1.D aboutToReuse 全量重置) */
  aboutToReuse(): void {
    this.hovered = false;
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
      Text(this.item.name)
        .fontSize(14)
        .fontColor($r('app.color.pc_text'))
        .layoutWeight(1)
        .margin({ left: 10 })
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
      Text(this.rs('blocked_unblock', '解除屏蔽'))
        .fontSize(12)
        .fontColor($r('app.color.pc_accent'))
        .padding({ left: 10, right: 10, top: 5, bottom: 5 })
        .borderRadius(6)
        .backgroundColor($r('app.color.pc_hover'))
        .onClick(() => { this.onUnblock(this.item); })
    }
    .width('100%')
    .padding({ left: 16, right: 16, top: 8, bottom: 8 })
    .backgroundColor(this.hovered ? $r('app.color.pc_hover') : Color.Transparent)
    .onHover((h: boolean) => { this.hovered = h; })
    .animation({ duration: 120, curve: Curve.EaseOut })
  }
}


 /**
 * 已屏蔽用户面板 (阶段 L2, tdesktop 设置"隐私与安全 → 屏蔽用户")
 * - getBlockedMessageSenders (tl:14304) → 列表 (getUser 取名)
 * - 解除屏蔽: setMessageSenderBlockList 传 null (tl:14291)
 */
@ComponentV2
export struct BlockedUsersPanel {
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
  @Param onClose: () => void = () => {};
  @Local items: BlockedItem[] = [];
  /** 行渲染 LazyForEach 数据源 (与 items 双写同步; 见类注释) */
  private ds: BlockedUsersDataSource = new BlockedUsersDataSource();
  @Local loading: boolean = false;
  @Local loadingMore: boolean = false;
  @Local hasMore: boolean = false;
  // 加载失败态: 对齐 DevicesPanel.loadFailed 先例, 弱网不误显示「暂无屏蔽用户」
  @Local loadFailed: boolean = false;
  
  private loadOffset: number = 0;

  private static readonly PAGE_SIZE: number = 50;
  private static readonly BATCH: number = 5;
  // setMessageSenderBlocked(senderId, isUser, blocked) 调用参数命名化 (tl:14291 setMessageSenderBlockList):
  // 本面板仅列用户 → isUser 恒 true; blocked 传 false 即解除屏蔽 — 消除裸布尔参
  private static readonly IS_USER: boolean = true;
  private static readonly UNBLOCK: boolean = false;

  aboutToAppear(): void {
    this.reload();
  }

  private async reload(): Promise<void> {
    this.loading = true;
    this.loadFailed = false;
    this.loadOffset = 0;
    this.hasMore = false;
    try {
      const senders = await this.loadPage(0);
      const list = senders ? await this.resolveUsers(senders) : [];
      this.items = list;
      this.ds.reset(list);
      this.loadOffset = senders ? senders.length : 0;
      // 满页视为可能还有更多, 滚动到底部续载
      this.hasMore = senders !== undefined && senders.length >= BlockedUsersPanel.PAGE_SIZE;
    } catch (e) {
      // 加载失败: 保留已加载列表并置失败态 (对齐 DevicesPanel.loadFailed), 弱网不再误显示「暂无屏蔽用户」
      this.loadFailed = true;
    } finally {
      this.loading = false;
    }
  }

  
  private async loadPage(offset: number): Promise<Record<string, Object>[] | undefined> {
    const res = await TDLibService.getInstance().getBlockedMessageSenders(offset, BlockedUsersPanel.PAGE_SIZE);
    return res['senders'] as Record<string, Object>[] | undefined;
  }

  
  private async resolveUsers(senders: Record<string, Object>[]): Promise<BlockedItem[]> {
    const list: BlockedItem[] = [];
    const B = BlockedUsersPanel.BATCH;
    for (let i = 0; i < senders.length; i += B) {
      const batch: Promise<BlockedItem | null>[] = senders.slice(i, i + B).map(
        async (s: Record<string, Object>): Promise<BlockedItem | null> => {
          const uid = (s['user_id'] as number) ?? 0;
          if (uid <= 0) return null;
          try {
            const u = await ChatFacade.get().getUser(uid);
            const tg: TGUser = tdUserToTGUser(u);
            const name: string = (tg.firstName + ' ' + tg.lastName).trim();
            return { userId: uid, name: name.length > 0 ? name : this.rs('user', '用户 ') + String(uid) };
          } catch (e) {
            return { userId: uid, name: this.rs('user', '用户 ') + String(uid) };
          }
        });
      const results: (BlockedItem | null)[] = await Promise.all(batch);
      for (const r of results) {
        if (r != null) list.push(r);
      }
    }
    return list;
  }

  
  private async loadMore(): Promise<void> {
    if (this.loading || this.loadingMore || !this.hasMore) return;
    this.loadingMore = true;
    try {
      const senders = await this.loadPage(this.loadOffset);
      if (!senders || senders.length === 0) {
        this.hasMore = false; // 服务端无更多数据: 终止翻页
        return;
      }
      const next = await this.resolveUsers(senders);
      this.items = this.items.concat(next);
      this.ds.append(next);
      this.loadOffset += senders.length;
      this.hasMore = senders.length >= BlockedUsersPanel.PAGE_SIZE;
    } catch (e) {
      // 续载失败: 保留已加载列表, 滚动可再次触发
    } finally {
      this.loadingMore = false;
    }
  }

  private async unblock(item: BlockedItem): Promise<void> {
    try {
      await TDLibService.getInstance().setMessageSenderBlocked(item.userId, BlockedUsersPanel.IS_USER, BlockedUsersPanel.UNBLOCK);
      const removed: boolean = this.items.some((x: BlockedItem): boolean => x.userId === item.userId);
      this.items = this.items.filter((x: BlockedItem): boolean => x.userId !== item.userId);
      this.ds.removeById(item.userId);
      // 服务端 offset 语义 = 已加载 sender 数 (与已取 sender 数一致);
      // unblock 使服务端列表少一项, 若移除项在已加载范围内, 续载游标同步前移 1, 避免续载跳项
      if (removed) {
        this.loadOffset = Math.max(0, this.loadOffset - 1);
      }
      this.getUIContext().getPromptAction().showToast({ message: this.rs('blocked_unblocked', '已解除屏蔽') });
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: this.rs('infoact_op_failed', '操作失败') });
    }
  }

  build() {
    PCPageShell({
      mode: 'back',
      title: this.rs('blocked_title', '已屏蔽用户'),
      onBack: () => { this.onClose(); },
      contentContainer: 'plain',
      // 原根背景 pc_header (白) → contentBg 铺满内容视口 (scroll/plain 容器均支持)
      contentBg: $r('app.color.pc_header')
    }) {
      // 动态计数 (原顶栏标题): PCPageShell title 为静态属性不随 @State 更新, 计数下沉为内容区顶部一行
      Column() {
        Text(this.rs('blocked_count_prefix', '已屏蔽用户 (') + String(this.items.length) + ')')
          .fontSize(12)
          .fontColor($r('app.color.pc_text_secondary'))
          .width('100%')
          .padding({ left: 16, top: 10, bottom: 6 })

        if (this.loading) {
          Column() {
            Text(this.rs('loading', '加载中…')).fontSize(13).fontColor($r('app.color.pc_text_hint'))
          }
          .width('100%')
          .layoutWeight(1)
          .justifyContent(FlexAlign.Center)
        } else if (this.loadFailed) {
          // 失败态+重试 (对齐 DevicesPanel 先例): 弱网/超时不再误显示「暂无屏蔽用户」
          Column() {
            Text(this.rs('load_fail', '加载失败')).fontSize(13).fontColor($r('app.color.pc_text_hint'))
            Text(this.rs('click_retry', '点击重试')).fontSize(12).fontColor($r('app.color.pc_accent')).margin({ top: 8 })
              .onClick(() => { this.reload(); })
          }
          .width('100%')
          .layoutWeight(1)
          .justifyContent(FlexAlign.Center)
        } else if (this.items.length === 0) {
          Column() {
            Text(this.rs('blocked_none', '暂无屏蔽用户')).fontSize(13).fontColor($r('app.color.pc_text_hint'))
          }
          .width('100%')
          .layoutWeight(1)
          .justifyContent(FlexAlign.Center)
        } else {
          List() {
            LazyForEach(this.ds, (item: BlockedItem) => {
              ListItem() {
                BlockedUserRow({
                  item: item,
                  onUnblock: (it: BlockedItem): void => { this.unblock(it); }
                })
              }
            }, (item: BlockedItem) => String(item.userId))
            if (this.hasMore) {
              ListItem() {
                Text(this.loadingMore ? this.rs('blocked_loading_more', '加载更多中…') : this.rs('history_load_more', '加载更多'))
                  .fontSize(12)
                  .fontColor($r('app.color.pc_accent'))
                  .width('100%')
                  .textAlign(TextAlign.Center)
                  .padding({ top: 10, bottom: 10 })
                  .onClick(() => { this.loadMore(); })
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
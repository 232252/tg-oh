import { TGUser } from '@tgoh/core';

/**
 * 成员列表数据层 (独立模块, 单一职责)
 * - MemberEntry: 成员项 (含角色)
 * - MembersDataSource: LazyForEach 增量分页数据源 (参照 DialogsScreen.DataSource 模式;
 *   tdesktop 成员列表为无限滚动分页)
 * - 追加时按 所有者→管理员→成员(在线优先) 插位, 组内保持加载稳定序
 */

/** 成员项 (含角色) */
export interface MemberEntry {
  user: TGUser;
  role: string; // 'owner' | 'admin' | 'member'
}

/** 成员列表分页每页条数 (原一次性拉 100, 现为游标分页单页大小) */
export const MEMBER_PAGE_SIZE: number = 100;

/** 成员列表数据源 (LazyForEach 增量分页, 参照 DialogsScreen.DataSource 模式;
 *   tdesktop 成员列表为无限滚动分页)
 *   追加时按 所有者→管理员→成员(在线优先) 插位, 组内保持加载稳定序;
 *   插位二分查找 + id→索引 Map 缓存 (大列表免逐条线性扫描与 findIndex) */
export class MembersDataSource implements IDataSource {
  private items: MemberEntry[] = [];
  private listeners: DataChangeListener[] = [];
  /** 成员 id → 索引缓存 (removeById O(1) 定位, 替代 findIndex 线性扫描;
   *  reset/append 整表变更后重建; 重复 id 保留首个索引 = findIndex 语义) */
  private idIndex: Map<number, number> = new Map<number, number>();

  totalCount(): number {
    return this.items.length;
  }

  getData(index: number): MemberEntry {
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

  /** 追加一页 (onReachEnd 加载下一页; 插位完成后一次 onDataReloaded 批量刷新 —
   *  单页 100 条免 100 次 onDataAdd 通知; LazyForEach 按 key 复用可见行, 仅新增区段重建,
   *  同 EventLogPanel.update 模式) 按 所有者→管理员→成员(在线优先) 插位, 组内稳定序 (后加载排后) */
  append(items: MemberEntry[]): void {
    if (items.length === 0) return;
    for (const it of items) {
      const pos = this.findInsertPos(it);
      this.items.splice(pos, 0, it);
    }
    // 页级插入完成后重建索引缓存 (逐条维护与 splice 同阶, 整页重建更省)
    this.rebuildIdIndex();
    for (const l of this.listeners) {
      l.onDataReloaded();
    }
  }

  /** 角色组序 (owner=0 < admin=1 < member=2) */
  private roleRank(role: string): number {
    if (role === 'owner') return 0;
    if (role === 'admin') return 1;
    return 2;
  }

  /** 条目比较 (先角色组; 普通成员组内在线优先; 其余 0 = 保持稳定序) */
  private compareEntries(a: MemberEntry, b: MemberEntry): number {
    const ra = this.roleRank(a.role);
    const rb = this.roleRank(b.role);
    if (ra !== rb) return ra - rb;
    if (ra === 2) {
      const oa = a.user.isOnline ? 0 : 1;
      const ob = b.user.isOnline ? 0 : 1;
      if (oa !== ob) return oa - ob;
    }
    return 0;
  }

  /** 新条目插位下标 (首个 compare>0 处; 相等插后 = 稳定加载序)。
   *  列表按 compareEntries 有序 (追加式插位维持不变式) → 二分查找首个 >0 处:
   *  大列表逐条 O(n) 线性扫描 → O(log n) (页内 splice 位移仍 O(n), 属数组固有) */
  private findInsertPos(item: MemberEntry): number {
    let lo = 0;
    let hi = this.items.length;
    while (lo < hi) {
      const mid = (lo + hi) >> 1;
      if (this.compareEntries(this.items[mid], item) <= 0) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    return lo;
  }

  /** 整表替换 (首屏/搜索/切会话) */
  reset(items: MemberEntry[]): void {
    this.items = items;
    this.rebuildIdIndex();
    for (const l of this.listeners) {
      l.onDataReloaded();
    }
  }

  /** 重建 id→索引 缓存 (整表替换/页追加后调用, O(n); 重复 id 保留首个索引) */
  private rebuildIdIndex(): void {
    this.idIndex.clear();
    for (let i = 0; i < this.items.length; i++) {
      const id: number = this.items[i].user.id;
      if (!this.idIndex.has(id)) {
        this.idIndex.set(id, i);
      }
    }
  }

  /** 移除单个成员 (移除成员后同步; id→索引 Map O(1) 定位, 替代 findIndex 逐次扫描) */
  removeById(id: number): void {
    const idx = this.idIndex.get(id);
    if (idx === undefined) return;
    this.items.splice(idx, 1);
    // 删除点后索引整体前移 (splice 位移后缓存失配, 尾部局部重建 O(n-idx), 与 splice 同阶)
    for (let i = idx; i < this.items.length; i++) {
      this.idIndex.set(this.items[i].user.id, i);
    }
    for (const l of this.listeners) {
      l.onDataDelete(idx);
    }
  }
}

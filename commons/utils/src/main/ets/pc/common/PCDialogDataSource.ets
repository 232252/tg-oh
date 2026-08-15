/**
 * 通用 LazyForEach 数据源 (会话/联系人列表共用)
 * 合并自 ForwardPanel/SharePickPanel/ContactsPanel/NewChatPanel 的 4 个同构
 * IDataSource (原 ForwardDataSource/SharePickDataSource/ContactsDataSource/
 * ContactSelectDataSource), 千条列表只渲染可视区。
 * 用法: new PCDialogDataSource<TGDialog>() / new PCDialogDataSource<TGUser>()
 */
export class PCDialogDataSource<T> implements IDataSource {
  private items: T[] = [];
  private listeners: DataChangeListener[] = [];

  /** IDataSource 接口要求 (LazyForEach 数据量); 与 getCount 同义, 委托收敛重复实现 */
  totalCount(): number {
    return this.getCount();
  }

  getData(index: number): T {
    return this.items[index];
  }

  /** 过滤结果条数 (空态判断用, LazyForEach 数据源内部 items 不可直接读) */
  getCount(): number {
    return this.items.length;
  }

  /** 只通知单个下标变化 (选中行勾选标记), 避免每次点选都全量 reload (200+ 联系人) */
  notifyChange(index: number): void {
    for (const l of this.listeners) {
      l.onDataChange(index);
    }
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

  update(items: T[]): void {
    this.items = items;
    for (const l of this.listeners) {
      l.onDataReloaded();
    }
  }
}

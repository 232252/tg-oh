/**
 * 共享媒体列表数据源 (LazyForEach 虚拟化)
 * 从 SharedMediaPanel.ets 拆出, 供面板与其渲染子组件 (SharedMediaGrid/SharedVoiceList/SharedDocList/SharedLinkList) 共用
 * (子组件不可反向 import 面板文件 — ArkTS 禁止循环依赖, 数据源独立成文件)
 */
import { TGMessage } from '../../model/Models';

export class SharedMediaDataSource implements IDataSource {
  private items: TGMessage[] = [];
  private listeners: DataChangeListener[] = [];

  totalCount(): number {
    return this.items.length;
  }

  getData(index: number): TGMessage {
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

  update(items: TGMessage[]): void {
    this.items = items;
    for (const l of this.listeners) {
      l.onDataReloaded();
    }
  }

  /** 尾部追加分页数据 (HistoryDataSource 同款逐条 onDataAdd, 仅刷新新增区段, 免全量重建) */
  append(more: TGMessage[]): void {
    if (more.length === 0) return;
    const start: number = this.items.length;
    this.items = this.items.concat(more);
    for (const l of this.listeners) {
      // onDataAdd(index) = 在 index 处插入 1 条并下移后续行, 追加按最终位置升序逐个通知
      for (let i = start; i < this.items.length; i++) {
        l.onDataAdd(i);
      }
    }
  }
}

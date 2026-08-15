import { TGUser } from '@tgoh/core';

/** 反应 tab 项 (消息聚合 reactions 的 emoji/自定义表情 + 人数, 源 message.interaction_info.reactions.reactions[]) */
export class ReactionTab {
  emoji: string = '';
  /** 自定义表情反应 id (reactionTypeCustomEmoji.custom_emoji_id, int64 以 string 传输;
   *  非空 = 自定义反应 tab, 此时 emoji 恒为空串, tab 身份以 customEmojiId 为准) */
  customEmojiId: string = '';
  count: number = 0;
}

/** 反应者 LazyForEach 数据源 (千人反应者只渲染可视区, 同 ForwardPanel 模式) */
export class ReactionDataSource implements IDataSource {
  private items: TGUser[] = [];
  private listeners: DataChangeListener[] = [];

  totalCount(): number {
    return this.items.length;
  }

  getData(index: number): TGUser {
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

  update(items: TGUser[]): void {
    this.items = items;
    for (const l of this.listeners) {
      l.onDataReloaded();
    }
  }
}

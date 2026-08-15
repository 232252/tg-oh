// R64-2a(D1): 自 ui/screens/DialogsDataSource.ets 迁入 data/ (纯移动; 工作区携带 R63-B3b 未提交改动一并迁移)
import { TGDialog, Dialogs } from '@tgoh/core';

/**
 * 会话列表差分数据源 (从 DialogsScreen 拆出, 实现与语义原样保留)
 * 差分 diff (签名逐行 onDataChange) 为列表性能核心:
 * 同长度同键序列 → 逐行 onDataChange; 纯重排 (键不变仅顺序变) → onDataMove 序列;
 * 其余 → onDataReloaded 兜底全量刷新。
 *
 * R43 A8 (A11-G1 路径②): sigOf 不含 tdOrder → 位置事件 (updateChatPosition) 仅改序
 * 不改内容时原实现必落全量兜底 (误伤式全刷)。现同长度 + 同 (id,sig) 多重集 (键不变)
 * → onDataMove 相邻交换序列 (官方文档内用法: 键不变才可移动), 消除误伤;
 * R63 B3b: 新消息排序/键变 (move+change, 最高频场景) 由同 id 多重集路径承载 — 先
 * onDataMove 序列再逐位 onDataChange (真机复现实证: 原 onDataReloaded 全量重建与
 * @ReusableV2 行回收/cachedCount 预建行竞态产生瞬态双行, 危害大于文档外组合风险;
 * A11-G1 真机验证 gate 转为本次 R63 验收); 其余 (长度变/键集变) 维持 onDataReloaded。
 *
 * V4 坑 #34 (2026-08-14): key 只拼业务 id (DialogsScreen 侧 keyGenerator=String(item.id)),
 * 签名不再进 key — 签名进 key → updateNewMessage 狂刷 sig → key 变 → LazyForEach 删旧建新
 * 来不及回收 → 视觉双行。内容刷新改由双通道承担:
 *   1) TGDialog 为 @ObservedV2 类, 核心字段全 @Trace (Models.ets) — 行组件读取建立依赖,
 *      字段原地更新即自动刷新 (不依赖 key);
 *   2) 本类 update 差分: sig 变化 → onDataChange(i) 通知 LazyForEach 重建该行兜底。
 * 纯重排 (tryPureReorder) 行内容不变, onDataMove 后 aboutToReuse 复用即可。
 * sig 仍由 update 预计算 (O(1) 拼接成本保留), 仅不再进 key。
 */
export class DialogsDataSource implements IDataSource {
  /** R63-B3b 真机实证 (发消息=改序+改 sig 场景): onDataMove 序列后接同帧 onDataChange
   *  的 move+change 组合在本机 ArkUI 产生节点级双行 (同一 @Trace 实例被两个行节点渲染,
   *  数据层零重复/诊断日志全静默) → 默认关死走保守 onDataReloaded, 后续框架版本可重开验证 */
  private static readonly MOVE_THEN_CHANGE_ENABLED: boolean = false;

  private items: TGDialog[] = [];
  private sigs: string[] = [];
  private listeners: DataChangeListener[] = [];

  totalCount(): number {
    return this.items.length;
  }

  getData(index: number): TGDialog {
    return this.items[index];
  }

  /** 线性扫描指定会话 id 的行下标 (F11 ↑/↓ 切会话滚动联动用; 未命中返回 -1) */
  indexOf(id: number): number {
    for (let i = 0; i < this.items.length; i++) {
      if (this.items[i].id === id) {
        return i;
      }
    }
    return -1;
  }

  registerDataChangeListener(listener: DataChangeListener): void {
    // 重复注册去重 (if/else 重建窗口期 LazyForEach 可能对同一实例重复注册, 与 HistoryDataSource 同款)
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

  private sigOf(d: TGDialog): string {
    return [String(d.id), d.title, d.lastMessage, String(d.lastMessageDate),
      String(d.unreadCount), String(d.unreadMentionsCount), String(d.unreadReactionsCount),
      d.isPinned ? 'p' : '', d.isMuted ? 'm' : '', d.isDraft ? 'd' + d.draft : '',
      d.typingUsers.join(','), d.lastMessageIsOutgoing ? 'o' : '',
      d.lastMessageIsRead ? 'r' : '', d.photoUrl, d.markAsUnread ? 'u' : '',
      // 补全字段 (B04 终核): 已读游标前进/置顶消息/审批数/发送者变化也驱动行刷新
      String(d.readInboxMaxId), String(d.readOutboxMaxId),
      String(d.pinnedMessageId), String(d.pendingJoinRequests), String(d.messageSenderId),
      String(d.folderId), String(d.topMessageId),
      // B04 终核补全: isOnline/isVerified/secretChatState 三个字段变化也驱动行刷新 (Dialogs.extraSigOf)
      Dialogs.extraSigOf(d)].join('§');
  }

  /** 签名摘要 (FNV-1a 32位 → 8位十六进制): keyGenerator 内 O(n) 轻量哈希拼键。
   *  与 HistoryDataSource.hashSig 同算法同契约。 */
  static hashSig(sig: string | undefined): string {
    if (sig === undefined || sig.length === 0) {
      return '0';
    }
    let h = 0x811c9dc5;
    for (let i = 0; i < sig.length; i++) {
      h ^= sig.charCodeAt(i);
      h = (h * 0x01000193) >>> 0;
    }
    return h.toString(16);
  }

  update(items: TGDialog[]): void {
    // R63-B3b 诊断: 渲染层数据重复 id 扫描 (双行真因分 stage 定位 — 此处命中=数据层带入)
    const dupSeen: Set<number> = new Set<number>();
    for (const it of items) {
      if (dupSeen.has(it.id)) {
        console.warn('B3b DataSource dup id=' + it.id);
        break;
      }
      dupSeen.add(it.id);
    }
    const old = this.items;
    const oldSigs = this.sigs;
    this.items = items;
    const newSigs: string[] = [];
    for (const d of items) {
      const sig = this.sigOf(d);
      // 写回渲染项: keyGenerator 直接拼接 (键含签名 → 内容变键变 → 行重建);
      // sig 为 core 声明契约字段 (Models.ets TGDialog.sig: "ds.update 统一计算写入"),
      // core 侧无对象冻结 (全库无 Object.freeze), 直写安全 — R53 P3-6 核实不存在
      d.sig = sig;
      newSigs.push(sig);
    }
    this.sigs = newSigs;
    if (this.listeners.length === 0) return;
    // R63-B3b 追加快路径: 旧项是新项前缀 (渐进加载 load 5 条/批 fanout 场景) →
    // onDataAdd 批量 (官方语义, 纯新增零行重建) — 消除渐进加载期每批一次的
    // onDataReloaded 全量重建抖动 (首建+回收竞态的节点双行温床)
    if (items.length > old.length && old.length > 0) {
      let prefix = true;
      for (let i = 0; i < old.length; i++) {
        if (old[i].id !== items[i].id) {
          prefix = false;
          break;
        }
      }
      if (prefix) {
        for (const l of this.listeners) {
          // onDataAdd 单下标语义 (官方接口无批量形态): 逐个通知追加位
          for (let i = old.length; i < items.length; i++) {
            l.onDataAdd(i);
          }
        }
        return;
      }
    }
    if (items.length === old.length && items.length > 0) {
      let sameKeys = true;
      for (let i = 0; i < items.length; i++) {
        if (old[i].id !== items[i].id) {
          sameKeys = false;
          break;
        }
      }
      if (sameKeys) {
        const changed: number[] = [];
        for (let i = 0; i < items.length; i++) {
          if (oldSigs[i] !== newSigs[i]) {
            changed.push(i);
          }
        }
        if (changed.length === 0) return;
        if (changed.length <= 10) {
          for (const l of this.listeners) {
            for (const idx of changed) {
              l.onDataChange(idx);
            }
          }
          return;
        }
      } else if (this.tryPureReorder(old, oldSigs, items, newSigs)) {
        // 纯重排已由 onDataMove 序列完成 (行键不变, 零行重建), 不再全刷
        return;
      } else if (DialogsDataSource.MOVE_THEN_CHANGE_ENABLED &&
        this.tryMoveThenChange(old, oldSigs, items, newSigs)) {
        return;
      }
    }
    for (const l of this.listeners) {
      l.onDataReloaded();
    }
  }

  /** R43 A8: 纯重排差分路径 (A11-G1 路径②) — 同长度同 (id,sig) 多重集、仅顺序变化
   *  (updateChatPosition 位置事件, 内容未变 → 行键不变) → onDataMove 相邻交换序列。
   *  官方语义 (ts-rendering-control-lazyforeach.md:242/246): onDataMove 为 from/to
   *  交换, 移动前后键值必须保持不变, 键变应走删除/新增; 数据源先行交换、交换完成后
   *  调用 (arkts-rendering-control-lazyforeach.md:440 官方示例同款)。
   *  任一行 sig 变化 (新消息排序等 move+change) → 返回 false, 落 onDataReloaded
   *  (R63-B3b: tryMoveThenChange 曾尝试接管该场景, 真机实证节点双行后回退, 见 update 内注释)。 */
  private tryPureReorder(old: TGDialog[], oldSigs: string[], items: TGDialog[], newSigs: string[]): boolean {
    // sig 首字段即 id → sig 多重集相等 ⟺ (id,sig) 多重集相等且全部内容不变
    const counts = new Map<string, number>();
    for (let i = 0; i < oldSigs.length; i++) {
      counts.set(oldSigs[i], (counts.get(oldSigs[i]) ?? 0) + 1);
    }
    for (let i = 0; i < newSigs.length; i++) {
      const c = counts.get(newSigs[i]);
      if (c === undefined || c === 0) {
        return false;
      }
      counts.set(newSigs[i], c - 1);
    }
    // 副本模拟交换: 旧序副本起步, 逐位把目标项冒泡到位 (相邻交换, 每步 1 次
    // onDataMove(k, k+1)); 每步先同步数据源再通知 — getData 与框架视图演进逐帧一致
    // (A11-G1 实施要点 2; 副本不原地改旧数组, 防外部引用别名)
    const cur = old.slice();
    const curSigs = oldSigs.slice();
    this.items = cur;
    this.sigs = curSigs;
    for (let i = 0; i < cur.length; i++) {
      if (cur[i].id === items[i].id) {
        continue;
      }
      let j = i + 1;
      while (j < cur.length && cur[j].id !== items[i].id) {
        j++;
      }
      if (j >= cur.length) {
        return false;   // 防御: 多重集已校验同集, 理论不可达; 已发 move 由 onDataReloaded 兜底重建
      }
      for (let k = j - 1; k >= i; k--) {
        const t = cur[k];
        cur[k] = cur[k + 1];
        cur[k + 1] = t;
        const s = curSigs[k];
        curSigs[k] = curSigs[k + 1];
        curSigs[k + 1] = s;
        for (const l of this.listeners) {
          l.onDataMove(k, k + 1);
        }
      }
    }
    return true;
  }

  /** R63 B3b: move-then-change 差分路径 — 同长度 + id 多重集相等 (sig 允许变) 的
   *  最高频场景 (新消息到达 → 排序键变 → 行序变 + 行内容变): 原实现该组合落
   *  onDataReloaded 全量重建, 与 @ReusableV2 行回收/cachedCount 预建行竞态产生瞬态双行
   *  (真机 dump 实证, 危害大于文档外组合风险) → 本路径先按 id 匹配发相邻 onDataMove
   *  序列 (行键不变, 官方文档内用法, 与 tryPureReorder 同款模拟), move 全部完成后对
   *  sig 变化的下标补发 onDataChange (行重建读 getData 新内容)。
   *  任一行 id 匹配失败 → 返回 false, 调用方维持 onDataReloaded 兜底 (模拟期已发的
   *  move 由全量重建覆盖, 同 tryPureReorder 防御注释)。 */
  private tryMoveThenChange(old: TGDialog[], oldSigs: string[], items: TGDialog[], newSigs: string[]): boolean {
    // id 多重集相等校验 (仅按 id, sig 允许变 — 与 tryPureReorder 的 sig 多重集校验不同)
    const counts = new Map<number, number>();
    for (let i = 0; i < old.length; i++) {
      counts.set(old[i].id, (counts.get(old[i].id) ?? 0) + 1);
    }
    for (let i = 0; i < items.length; i++) {
      const c = counts.get(items[i].id);
      if (c === undefined || c === 0) {
        return false;
      }
      counts.set(items[i].id, c - 1);
    }
    // 副本模拟交换 (同 tryPureReorder: 相邻交换每步 1 次 onDataMove(k, k+1), 每步先同步
    // 数据源再通知 — getData 与框架视图演进逐帧一致; 携带 [id, oldSig] 对: id 匹配定位,
    // oldSig 随行移动, 供 move 完成后逐位 change 判定)
    const cur = old.slice();
    const curSigs = oldSigs.slice();
    this.items = cur;
    this.sigs = curSigs;
    for (let i = 0; i < cur.length; i++) {
      if (cur[i].id === items[i].id) {
        continue;
      }
      let j = i + 1;
      while (j < cur.length && cur[j].id !== items[i].id) {
        j++;
      }
      if (j >= cur.length) {
        return false;   // 防御: id 多重集已校验同集, 理论不可达; 已发 move 由 onDataReloaded 兜底重建
      }
      for (let k = j - 1; k >= i; k--) {
        const t = cur[k];
        cur[k] = cur[k + 1];
        cur[k + 1] = t;
        const s = curSigs[k];
        curSigs[k] = curSigs[k + 1];
        curSigs[k + 1] = s;
        for (const l of this.listeners) {
          l.onDataMove(k, k + 1);
        }
      }
    }
    // move 全部完成 → sigs 收敛为新序 (curSigs 为旧 sig 重排, 与 newSigs 不再等价),
    // 对 sig 变化的下标补发 onDataChange (行内容已由 Dialogs 保实例 @Trace 更新,
    // 此处兜底触发 LazyForEach 行重建读新内容; 未移动且 sig 未变的行零通知)
    this.sigs = newSigs;
    for (let i = 0; i < cur.length; i++) {
      if (curSigs[i] !== newSigs[i]) {
        for (const l of this.listeners) {
          l.onDataChange(i);
        }
      }
    }
    return true;
  }
}

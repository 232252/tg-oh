// R64-2a: 自 pc/history/HistoryDataSource.ets 迁入 (纯移动)
/**
 * 消息历史 LazyForEach 数据源 + 渲染项模型 (从 HistoryPanel.ets 抽出)
 *
 * 职责: 消息列表懒加载数据源 (鸿蒙懒加载: 只渲染可视区, 千条消息不卡)。
 * 从整表 onDataReloaded 升级为签名差分增量刷新:
 * - 尾部追加 (新消息到达, 最高频) → onDataAdd 逐条
 * - 末项同键延续 + 尾部追加 (相册合并进末项) → onDataChange(末项) + onDataAdd
 * - 头部插入 (loadOlder 翻页: 旧列表签名=新列表后缀) → 头部逐条 onDataAdd (从 0 递增)
 * - 同键序内容变化 (编辑/反应/引用回填/状态) → 逐行 onDataChange
 * - 其余 (切会话/删除/重排/头部插入但后缀不匹配) → onDataReloaded 兜底
 * 签名只取影响渲染的字段, 比较成本远低于组件重建。
 * 无 UI, 供 HistoryPanel (LazyForEach) 使用。
 * 修复: 相册项 msg 统一归一为组内首条消息 (appendItems 合并分支构造 msg=undefined,
 * 渲染点/键生成器/签名判键均依赖 msg; 首条消息 id 作相册键在合并前后保持稳定)。
 */
import { TGMessage, TGMessageEntity } from '@tgoh/core';

/** 渲染项: 日期分隔 | 未读分隔 | 消息 | 相册分组 */
export interface HistoryRenderItem {
  kind: string;   // 'date' | 'msg' | 'unread' | 'album'
  date: number;
  msg: TGMessage | undefined;
  /** 相册分组消息列表 (kind='album' 时非空) */
  album: TGMessage[] | undefined;
  /** 渲染签名摘要缓存 (64 位双 FNV-1a 摘要, sigOf 预计算写入)。V4 坑 #34 (契约 2.1 规则 1):
   *  key 只拼业务 id (HistoryPanel 侧 dlg+kind/msgId), 签名不进 key — 本字段仅供 update()
   *  差分比较 (逐行 sig diff → onDataChange), 不再参与 LazyForEach 键。内容刷新由
   *  @Trace 字段依赖 + onDataChange 双通道承担 (与 DialogsDataSource 同构)。
   *  可选: 构造点可不填, ds.update 统一计算写入 */
  sig?: string;
}

/** LazyForEach 数据源 (IDataSource/DataChangeListener 为 ArkUI 全局类型) */
export class HistoryDataSource implements IDataSource {
  private items: HistoryRenderItem[] = [];
  /** 行签名缓存 (与 items 同步, 增量 diff 用) */
  private sigs: string[] = [];
  private listeners: DataChangeListener[] = [];
  /** 待重放缓存队列上限: 未挂载窗口期 (单栏↔多栏 if/else 重建) 极端反复切换下防无界累积 —
   *  每次 update 全量入队 (快照数组最大 3000 引用), 无上限会堆积大量数组 (R52 P3)。
   *  满时压缩规则见 enqueuePending: 连续非空快照合并为最新一份、连续清空去重,
   *  空快照 (清空步骤) 绝不出队 — 保留 F4 语义。 */
  private static readonly MAX_PENDING: number = 8;
  /** 待重放缓存: LazyForEach 未挂载 (单栏↔多栏 if/else 重建窗口期) 时 update 的 items 暂存于此,
   *  挂载注册时按 update 流程重放, 避免静默丢弃致中栏空/旧。队列化 (F4 修复): 每次 update 全量
   *  入队 — 原"只存最后一次"会在切会话窗口期 (update([]) 被覆盖) 丢失清空步骤, 重放时与旧会话
   *  items 差分 → 同 id 行残留上一会话消息 ("点会话第二栏不刷新"实锤路径之一)。 */
  private pendingQueue: HistoryRenderItem[][] = [];

  totalCount(): number {
    return this.items.length;
  }

  /** LazyForEach 是否已挂载 (R04: 未挂载时 update 走 pendingQueue 缓存不应用 — 供 HistoryPanel
   *  的 totalCount 后置校验跳过缓存路径, 防误报"数据源不同步") */
  isMounted(): boolean {
    return this.listeners.length > 0;
  }

  /** R6-3 诊断: 未挂载窗口期积压的待重放快照数 (持续 >0 = LazyForEach 注册丢失, 渲染冻结) */
  pendingCount(): number {
    return this.pendingQueue.length;
  }

  getData(index: number): HistoryRenderItem {
    return this.items[index];
  }

  registerDataChangeListener(listener: DataChangeListener): void {
    // 重复注册去重 (if/else 重建窗口期 LazyForEach 可能对同一实例重复注册)
    if (this.listeners.indexOf(listener) >= 0) {
      return;
    }
    this.listeners.push(listener);
    if (this.pendingQueue.length > 0) {
      // 未挂载期间缓存的更新队列: 此刻挂载完成, 逐次按 update 流程重放 (F4 修复:
      // 队列保留每次 update 的 items, 含切会话的 update([]) 清空步骤 — 不再丢清空)
      const queue = this.pendingQueue;
      this.pendingQueue = [];
      for (const pending of queue) {
        this.applyUpdate(pending);
      }
    }
  }

  unregisterDataChangeListener(listener: DataChangeListener): void {
    const idx = this.listeners.indexOf(listener);
    if (idx >= 0) {
      this.listeners.splice(idx, 1);
    }
  }

  /** 诊断: LazyForEach 挂载数 (onChangeCb 在 LazyForEach 挂载前执行时 update 会缓存待重放) */
  listenerCount(): number {
    return this.listeners.length;
  }

  /** 待重放队列深度 (诊断: 未挂载窗口期缓存了几轮 update) */
  pendingDepth(): number {
    return this.pendingQueue.length;
  }

  /** 签名摘要算法 (R52 P2): 双 FNV-1a 32 位累加器 (不同初值) → 16 位 hex 摘要 — 与 hashSig 同族,
   *  但有效宽度 64 位, 相等误判概率 ≈ 2^-64, 可视为与全量字符串比较等价 (原地修改检测语义不变,
   *  见 applyUpdate 组6-3 注释)。字段字符流单次扫描, 免去原实现"数百字符大字符串拼接 + join +
   *  二次扫描哈希"的分配/GC 成本 (3000 条 × 150ms 节流下, 字符串构建为每次 fanout 的主要开销)。
   *  注意: 数字乘法在 JS number (2^53) 上可能有舍入, 但算法与既有 hashSig 完全一致 (同契约),
   *  变更检测仅依赖"同内容 → 同摘要 / 不同内容 → 不同摘要"的确定性, 不受影响。 */
  private static readonly SIG_H1: number = 0x811c9dc5; // FNV-1a 标准初值
  private static readonly SIG_H2: number = 0x9747b28c; // 独立初值 (双哈希降碰撞)
  private static readonly FNV_PRIME: number = 0x01000193;

  /** 字段串数组 → 64 位摘要: 逐字符混入双累加器, 字段间混入 '§' (= U+00A7, 与旧 join('§')
   *  字符流逐字符一致); 乘法后 >>>0 保持 uint32 语义。 */
  private static digestOf(parts: string[]): string {
    let h1 = HistoryDataSource.SIG_H1;
    let h2 = HistoryDataSource.SIG_H2;
    for (let p = 0; p < parts.length; p++) {
      if (p > 0) {
        h1 = ((h1 ^ 0xa7) * HistoryDataSource.FNV_PRIME) >>> 0;
        h2 = ((h2 ^ 0xa7) * HistoryDataSource.FNV_PRIME) >>> 0;
      }
      const s = parts[p];
      for (let i = 0; i < s.length; i++) {
        const c = s.charCodeAt(i);
        h1 = ((h1 ^ c) * HistoryDataSource.FNV_PRIME) >>> 0;
        h2 = ((h2 ^ c) * HistoryDataSource.FNV_PRIME) >>> 0;
      }
    }
    return h1.toString(16) + h2.toString(16);
  }

  /** 行签名摘要: 影响渲染的字段集合 (内容/媒体/状态/反应/引用/投票/语音转写/链接预览/浏览量)
   *  折叠为 64 位摘要 (R52 P2: 全量字符串拼接 → 直接哈希, 消除每次 fanout 的大字符串分配;
   *  仍为全量重算 — 数据层原地修改检测依赖全量重算, 不可按引用复用旧摘要) */
  private sigOf(item: HistoryRenderItem): string {
    if (item.kind === 'date') {
      return HistoryDataSource.digestOf(['d' + String(item.date)]);
    }
    if (item.kind === 'album') {
      // 相册组签名 (成员 id + 媒体路径 + 发送状态 + 缩略图 id + caption + 编辑标记 + 反应:
      // 缩略图回填驱动行级 onDataChange; 编辑 caption/加反应后同键行刷新不丢信息)
      const parts: string[] = ['album'];
      const arr = item.album;
      if (arr !== undefined) {
        for (const m of arr) {
          let member = String(m.id) + ':' + m.mediaUrl + ':' + String(m.status) + ':' + String(m.thumbFileId)
            + ':' + m.mediaCaption + ':' + (m.isEdited ? 'e' : '');
          for (const r of m.reactions) {
            member += ':' + r.emoji + String(r.count) + (r.chosen ? '*' : '');
          }
          parts.push(member);
        }
      }
      return HistoryDataSource.digestOf(parts);
    }
    if (item.kind !== 'msg') {
      return HistoryDataSource.digestOf([item.kind]);
    }
    const m = item.msg;
    if (m === undefined) {
      return HistoryDataSource.digestOf(['nil']);
    }
    let pollSig = '';
    const p = m.poll;
    if (p !== undefined) {
      pollSig = String(p.totalVoters) + ':' + (p.isClosed ? 'c' : 'o');
      for (const o of p.options) {
        pollSig += o.isChosen ? '1' : '0';
      }
    }
    let reactSig = '';
    for (const r of m.reactions) {
      reactSig += r.emoji + String(r.count) + (r.chosen ? '*' : '');
    }
    const ri = m.replyInfo;
    // R63 N-1: thumbUri 并入签名 (minithumbnail 同步可得; 防跨实现回填缺省)
    const replySig = ri !== undefined ? (ri.userName + '|' + ri.text + '|' + (ri.thumbUri ?? '')) : '';
    // 异步回填字段并入签名: 语音转写 (speechState/speechText)、链接预览 (webPage 内容/缩略图路径)、
    // 浏览量 (views/forwards/replies) — 回填完成后驱动同键行 onDataChange
    const wp = m.webPage;
    const webSig = wp !== undefined
      ? wp.url + '|' + wp.title + '|' + wp.siteName + '|' + wp.description
        + '|' + String(wp.thumbFileId) + '|' + wp.thumbPath
      : '';
    // 签名补全 (S1 修复): 此前缺媒体/语音/贴纸/校验/通话/引用折叠等渲染字段, 导致二次编辑
    // caption、语音波形回填、贴纸 emoji 等变化不触发 diff → 行不刷新 ("消息显示不全"根因之一)
    // 媒体字段平铺在 TGMessage 上 (无 media 嵌套对象), 全部并入签名
    return HistoryDataSource.digestOf([String(m.id), m.text, m.mediaUrl, String(m.thumbFileId), String(m.status),
      m.isPinned ? 'p' : '', m.isEdited ? 'e' : '', m.translationText,
      replySig, reactSig, pollSig, String(m.date),
      (m.attachPrev ? 'ap' : '') + (m.attachNext ? 'an' : ''),
      m.speechText, m.speechState, webSig,
      String(m.views), String(m.forwards), String(m.replies),
      // ===== 补全字段 (S1) =====
      m.mediaCaption, m.mediaEntities !== undefined ? m.mediaEntities.map((e: TGMessageEntity) => e.type + ':' + e.offset + ':' + e.length).join(',') : '',
      // B04 终核补充: 文本实体 m.entities (与 mediaEntities 同构; 纯实体编辑如链接预览回填
      // text 不变时也驱动行刷新), 位置/联系人/直播位置结构化字段 (坐标/方向/过期变化驱动刷新)
      m.entities !== undefined ? m.entities.map((e: TGMessageEntity) => e.type + ':' + e.offset + ':' + e.length).join(',') : '',
      String(m.mediaLatitude) + ':' + String(m.mediaLongitude) + ':' + (m.mediaVenueTitle ?? '')
        + ':' + (m.mediaVenueAddress ?? '') + ':' + (m.mediaContactPhone ?? '') + ':' + (m.mediaContactVcard ?? '')
        + (m.isLiveLocation ? 'l' : '') + ':' + String(m.mediaLivePeriod) + ':' + String(m.mediaLiveHeading)
        + ':' + String(m.mediaLiveExpiresIn),
      String(m.mediaWidth) + ':' + String(m.mediaHeight) + ':' + String(m.mediaDuration)
        + ':' + String(m.mediaSize) + ':' + String(m.mediaFileName) + ':' + String(m.mediaMimeType)
        + ':' + String(m.mediaTitle) + ':' + String(m.mediaArtist),
      m.voiceWaveform !== undefined ? m.voiceWaveform.join(',') : '',
      m.stickerEmoji !== undefined ? m.stickerEmoji : '',
      m.isBigEmoji ? 'b' : '',
      m.factCheckText !== undefined ? m.factCheckText : '',
      m.callStatusText !== undefined ? m.callStatusText : '',
      m.serviceTitle !== undefined ? m.serviceTitle : '',
      m.mediaSpoiler ? 'ms' : '',
      m.quoteCollapsed ? 'qc' : '',
      String(m.editDate)]);
  }

  /** 行键: 消息/相册用首条消息 id (相册合并后首条不变 → 键稳定), 日期/未读用 date */
  private keyOf(item: HistoryRenderItem): number {
    return item.msg !== undefined ? item.msg.id : item.date;
  }

  /** 签名摘要 (FNV-1a 32位 → 8位十六进制): keyGenerator 内做 O(n) 轻量哈希拼键,
   *  内容变化 → 摘要变化 → 键变 → 行重建。禁止在 keyGenerator 内做 JSON.stringify
   *  等耗时操作 (ts-rendering-control-lazyforeach.md:37), 本函数为纯整数运算。 */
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

  /** 数据更新: 签名差分 → 最小化刷新范围 */
  update(items: HistoryRenderItem[]): void {
    // LazyForEach 未挂载 (单栏↔多栏 if/else 重建窗口期): 本次 items 全量入队, 挂载时
    // registerDataChangeListener 按顺序逐次应用 (F4 修复: 队列保留 update([]) 清空步骤,
    // 不再"只存最后一次"导致重放丢清空 → 跨会话同 id 行残留旧内容)
    if (this.listeners.length === 0) {
      this.enqueuePending(items);
      return;
    }
    this.applyUpdate(items);
  }

  /** 未挂载窗口期入队 (带上限保护, R52 P3): 队列满时压缩而非丢弃 —
   *  连续非空快照合并为最新一份 (重放只关心最终状态, 中间快照跳过不影响终态);
   *  连续空快照去重 (首个空快照已执行清空, 后续 0→0 无操作);
   *  空快照 (清空步骤) 绝不出队 (F4: 丢清空 → 重放跨会话同 id 行残留旧内容) —
   *  仅当队满且新快照含清空步骤时, 丢弃最旧一个非空快照 (其与后续快照的差分
   *  在重放时直接合并计算, 终态不变)。 */
  private enqueuePending(items: HistoryRenderItem[]): void {
    const q = this.pendingQueue;
    if (q.length < HistoryDataSource.MAX_PENDING) {
      q.push(items);
      return;
    }
    const last = q[q.length - 1];
    if (last.length > 0 && items.length > 0) {
      q[q.length - 1] = items; // 连续非空: 合并为最新快照
      return;
    }
    if (last.length === 0 && items.length === 0) {
      return; // 连续清空去重
    }
    // 新快照含清空步骤 (非空→空) 或队尾为空需接新非空: 队满时丢最旧非空快照腾位
    let dropIdx = -1;
    for (let i = 0; i < q.length; i++) {
      if (q[i].length > 0) {
        dropIdx = i;
        break;
      }
    }
    if (dropIdx >= 0) {
      q.splice(dropIdx, 1);
    } else {
      q.shift(); // 全空 (连续空已去重, 理论上不可达), 防御性丢弃队首
    }
    q.push(items);
  }

  /** 实际应用一次 items 更新 (挂载时直接调用; 未挂载窗口期由重放队列逐次调用) */
  private applyUpdate(items: HistoryRenderItem[]): void {
    // 相册项归一: appendItems 合并分支构造的相册项 msg=undefined, 渲染点/键生成器/判键
    // 均依赖 msg — 统一补为组内首条消息 (组内方向一致, 首条 id 恒等于相册键)。
    // 就地补写 (items 与 HistoryPanel.items 同引用, 两端视图保持一致)。
    for (const it of items) {
      if (it.kind === 'album' && it.msg === undefined && it.album !== undefined && it.album.length > 0) {
        it.msg = it.album[0];
      }
    }
    const old = this.items;
    const oldSigs = this.sigs;
    this.items = items;
    // 组6-3: 签名必须全量重算, 不做"msg 引用未变即复用旧 sig"的优化 — History 数据层对消息对象
    // 原地修改 (status/reactions/text/mediaUrl/thumbFileId/isEdited/isPinned, 见 History.ets 的
    // 已读回执/updateMessageContent/editMessage 等处理), 同一对象引用在
    // 新一轮通知中字段可能已变; 按引用复用会使尾部追加前缀校验与行级 change 全部失效 (已读/反应/
    // 编辑实时刷新丢失), 四条增量路径均依赖全量重算检测原地修改, 故保持全量重算 (对齐
    // HistoryItemsBuilder.appendItems "不做对象身份签名复用" 的既有约定);
    // R52 P2 已将拼接改 64 位摘要直算 (sigOf/digestOf), 重算成本大幅下降, 语义不变。
    const newSigs: string[] = [];
    for (const it of items) {
      const sig = this.sigOf(it);
      it.sig = sig;   // 写入渲染项: keyGenerator 经 hashSig 拼摘要 (键含签名 → 内容变键变 → 行重建)
      newSigs.push(sig);
    }
    this.sigs = newSigs;
    // 0→0 空列表无需刷新
    if (items.length === 0 && old.length === 0) return;
    // 场景1 尾部追加: 旧列表签名是新列表前缀 (新消息到达)
    if (items.length > old.length && old.length > 0) {
      let prefixOk = true;
      for (let i = 0; i < old.length; i++) {
        if (oldSigs[i] !== newSigs[i]) {
          prefixOk = false;
          break;
        }
      }
      if (prefixOk) {
        for (const l of this.listeners) {
          for (let i = old.length; i < items.length; i++) {
            l.onDataAdd(i);
          }
        }
        return;
      }
      // 场景1b 末项同键延续 + 尾部新增: 相册合并进末项后末项签名必变 (成员增多),
      // 前缀校验失败但行键不变 (相册首条消息 id) → 末项 onDataChange + 新段 onDataAdd,
      // 免整表 reload (整表 reload 会丢失滚动位置)。
      let contOk = true;
      for (let i = 0; i < old.length - 1; i++) {
        if (oldSigs[i] !== newSigs[i]) {
          contOk = false;
          break;
        }
      }
      const oLast = old[old.length - 1];
      const nLast = items[old.length - 1];
      if (contOk && oLast.kind === nLast.kind && this.keyOf(oLast) === this.keyOf(nLast)) {
        for (const l of this.listeners) {
          if (oldSigs[old.length - 1] !== newSigs[old.length - 1]) {
            l.onDataChange(old.length - 1);
          }
          for (let i = old.length; i < items.length; i++) {
            l.onDataAdd(i);
          }
        }
        return;
      }
    }
    // 场景1c 头部插入 (loadOlder 翻页): 旧列表签名是新列表后缀 (新列表 = 头部新增 k 条 + 旧列表完全一致)。
    // onDataAdd(index) 表示在 index 处新增 1 条并下移后续行 — 按最终位置 0..k-1 升序逐个通知,
    // 旧行组件整体下移仍与各自数据对齐 (逆序通知会把已通知的新行组件挤到错误位置);
    // 头部逐条插入免整表 reload (reload 会丢滚动位置/重建可视行)。
    if (items.length > old.length && old.length > 0) {
      const headCount = items.length - old.length;
      let suffixOk = true;
      for (let i = 0; i < old.length; i++) {
        if (oldSigs[i] !== newSigs[i + headCount]) {
          suffixOk = false;
          break;
        }
      }
      if (suffixOk) {
        for (const l of this.listeners) {
          for (let i = 0; i < headCount; i++) {
            l.onDataAdd(i);
          }
        }
        return;
      }
    }
    // 场景2 同长度同键序: 逐行签名 diff → onDataChange (上限 10 行, 超过兜底 reload)
    if (items.length === old.length && items.length > 0) {
      let sameKeys = true;
      for (let i = 0; i < items.length; i++) {
        const a = old[i];
        const b = items[i];
        const ka = this.keyOf(a);
        const kb = this.keyOf(b);
        if (a.kind !== b.kind || ka !== kb) {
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
      }
    }
    // 兜底: 整表 reload (切会话/删除/重排/头部插入但后缀比对失败)
    for (const l of this.listeners) {
      l.onDataReloaded();
    }
  }
}

/**
 * FileRegistry — 所有 file.id 的本地状态表 (文档 §3.4)
 *
 * 职责: 下载进度、路径、窗口的唯一表。
 * 任何下载都经过 requestWindow(fileId, offset, limit, priority, owner)。
 * 同一 fileId 同一时刻只有一个窗口 (新窗口覆盖旧窗口, TdLib 语义)。
 *
 * 必须维护的字段 (文档 §3.4):
 * fileId, size/expectedSize, remoteUniqueId, localPath, canBeDownloaded,
 * isDownloadingActive, isDownloadingCompleted,
 * downloadOffset, limit, downloadedPrefixSize, downloadedSize,
 * activeOwner, priority
 * (limit 为本次请求的窗口长度, 0=到文件尾; 用于防抖判定 — 同 owner 同 offset
 *  但不同 limit 是不同窗口, 必须放行重发 downloadFile, 否则 [0,HEAD) 头部窗口
 *  会吞掉 [0,0) 全量窗口的请求)
 *
 * 关键合同 (文档 §3.4):
 * - localPath 存在 ≠ 区间可读。可读判定只认「该区间落在
 *   [downloadOffset, downloadOffset+downloadedPrefixSize), 或 isDownloadingCompleted」
 * - downloadedPrefixSize 不是从文件头算的, 是从 downloadOffset 算的
 * - downloadedSize 包含其它窗口留下的碎片, 不能当可读范围
 *
 * 消费 updateFile (通过 UpdateHub.register('updateFile')), 不允许页面监听 (文档 §3.2)。
 * downloadFile 只在此处调用 (阶段G验收: downloadFile( 只允许在 native/store)。
 */
import { TdBridge, TdRawEvent } from '../bridge/TdBridge';
import { UpdateHub } from '../network/UpdateHub';
import { ByteRangeMapRegistry } from './ByteRangeMap';
import { Logger } from '../system/Logger';

const L: Logger = Logger.module('FileRegistry');

/** 文件条目 (文档 §3.4 必须维护的字段) */
export interface FileEntry {
  fileId: number;
  size: number;
  expectedSize: number;
  remoteUniqueId: string;
  localPath: string;
  canBeDownloaded: boolean;
  isDownloadingActive: boolean;
  isDownloadingCompleted: boolean;
  /** 当前窗口起点 (download_offset) */
  downloadOffset: number;
  /** 当前窗口长度 (本次请求的 limit; 0=下载到文件尾) */
  limit: number;
  /** 从 downloadOffset 起连续可读字节 (downloaded_prefix_size) */
  downloadedPrefixSize: number;
  /** 只能用来画进度条, 不能用来判断可播 (downloaded_size) */
  downloadedSize: number;
  /** 当前窗口持有者 (PlaybackId / ImageRequestId / null) */
  activeOwner: string;
  /** 当前窗口优先级 */
  priority: number;
}

/** 窗口持有者标识 (owner 参数类型) */
export type FileOwner = string;

/** waitReadable 回调 */
type ReadableCallback = () => void;

/**
 * 文件状态注册表。单例。
 * 全应用唯一文件状态表; 下载窗口管理 + 可读性判定。
 */
export class FileRegistry {
  private static inst: FileRegistry | null = null;
  /** fileId → 条目 */
  private entries: Map<number, FileEntry> = new Map();
  /** fileId → waitReadable 等待者集合 */
  private waiters: Map<number, Set<ReadableCallback>> = new Map();
  /** 文件进度监听 (文档 §4.3 FileProgress: 只给进度条; updateFile 唯一消费者是 FileRegistry) */
  private progressListeners: Set<(fileId: number, entry: FileEntry) => void> = new Set();
  /** UpdateHub 取消函数 */
  private unsub: (() => void) | null = null;
  private started: boolean = false;

  private constructor() {}

  static get(): FileRegistry {
    if (FileRegistry.inst === null) {
      FileRegistry.inst = new FileRegistry();
    }
    return FileRegistry.inst;
  }

  /** 启动: 向 UpdateHub 注册 updateFile 处理器。幂等。 */
  start(): void {
    if (this.started) {
      return;
    }
    this.started = true;
    this.unsub = UpdateHub.get().register('updateFile', (e: TdRawEvent): void => {
      this.onUpdateFile(e);
    });
    L.info('FileRegistry started');
  }

  /** 停止 (销毁/测试用) */
  stop(): void {
    if (this.unsub !== null) {
      this.unsub();
      this.unsub = null;
    }
    this.started = false;
    this.entries.clear();
    this.waiters.clear();
    // R7 #24: 已确认区间表随注册表一并销毁 (销毁路径)。
    // 不清理则 maps 随 fileId 只增不删, 跨会话残留 (TDLib fileId 为 per-client
    // 命名空间, 旧区间可能给新会话同名 fileId 过早"已确认可读"判定)。
    ByteRangeMapRegistry.get().clear();
    L.info('FileRegistry stopped');
  }

  /**
   * 请求下载窗口 (文档 §3.4)。
   * 同一 fileId 同一时刻只有一个窗口; 新窗口覆盖旧窗口。
   *
   * @param fileId   文件 id
   * @param offset   窗口起点 (字节)
   * @param limit    窗口长度 (字节); 0=下载到文件尾
   * @param priority 优先级 (1-32; 32=最高, 播放窗口用 — 当前调用方 ByteSource/MediaPlayer
   * 均 32; 其余下载走 MediaStore.download 档位: 16 显式等待 / 8 可见缩略图 / 5~4 预取·网格
   * / 3 贴纸·壁纸·故事 / 2 头像 / 1 兜底)
   * @param owner    窗口持有者 (PlaybackId / ImageRequestId)
   */
  requestWindow(fileId: number, offset: number, limit: number,
    priority: number, owner: FileOwner): void {
    const entry: FileEntry = this.ensureEntry(fileId);

    // 防抖: 同一 owner 同窗口 (offset/limit/priority 均相同) 不重发 downloadFile,
    // 避免「播完再 prefetch 命中」场景下重复下载取消-重启自己的窗口。
    // limit 必须参与比较: 同 offset 不同 limit 是不同窗口 — 漏比 limit 会吞掉
    // [0,0) 全量窗口 (MediaPlayer prefetchTail 阶段3), 头部窗口下载完即停, 流式断流。
    if (entry.activeOwner === owner && entry.downloadOffset === offset &&
      entry.limit === limit && entry.priority === priority && entry.isDownloadingActive) {
      return;
    }

    const prevOwner: string = entry.activeOwner;
    // 窗口起点变化 → 旧 downloadedPrefixSize (对应旧 downloadOffset) 不再可靠,
    // 必须清 0, 等新窗口的 updateFile 到达 (文档 §3.4: prefix 从 downloadOffset 算)。
    // 否则存在「新 offset + 旧 prefix」过渡窗口, isReadable 误判 → 读空洞。
    if (entry.downloadOffset !== offset) {
      entry.downloadedPrefixSize = 0;
      // 窗口切换后 trim 已确认区间: 只保留仍落在新窗口内的 (文档 §3.5:
      // 不确定就当没有, 宁可多重下, 不要读空洞)。
      ByteRangeMapRegistry.get().forFile(fileId)
        .trimUnreliable(offset, offset + limit, entry.isDownloadingCompleted);
    }
    entry.downloadOffset = offset;
    entry.limit = limit;
    entry.activeOwner = owner;
    entry.priority = priority;
    entry.isDownloadingActive = true;

    if (prevOwner.length > 0 && prevOwner !== owner) {
      L.info('file win file=%{public}d owner=%{public}s→%{public}s off=%{public}d lim=%{public}d pri=%{public}d (覆盖旧窗口)',
        fileId, prevOwner, owner, offset, limit, priority);
    } else {
      L.info('file win file=%{public}d owner=%{public}s off=%{public}d lim=%{public}d pri=%{public}d',
        fileId, owner, offset, limit, priority);
    }

    // 调 TdLib downloadFile (唯一下载入口, 文档 §3.4 + 阶段G)
    TdBridge.get().sendCommand('downloadFile', {
      'file_id': fileId,
      'priority': priority,
      'offset': offset,
      'limit': limit,
      'synchronous': false,
    }).then((file: TdRawEvent): void => {
      // downloadFile 响应含最新 file 对象, 同步更新条目
      this.applyFileObject(fileId, file);
    }).catch((e: Object): void => {
      L.warn('downloadFile failed file=%{public}d: %{public}s', fileId, String(e));
      entry.isDownloadingActive = false;
    });
  }

  /**
   * 取消下载 (仅当 owner 是当前持有者)。
   * @param fileId  文件 id
   * @param owner   调用方 owner; 不匹配则 no-op (防误取消他人窗口)
   */
  cancelDownload(fileId: number, owner: FileOwner): void {
    const entry: FileEntry | undefined = this.entries.get(fileId);
    if (entry === undefined || entry.activeOwner !== owner) {
      return;
    }
    entry.isDownloadingActive = false;
    entry.activeOwner = '';
    // R7 #24: 单窗口语义 — 清掉 activeOwner 即"最后一个窗口移除", 联动删除该
    // fileId 的已确认区间表。区间只是缓存 (下次播放会重新标记/修剪), 删除只会
    // 回到"未确认"态, 不会读空洞; 而留着会让 maps 随 fileId 只增不删、跨账号残留
    // (旧账号区间可能给新账号同名 fileId 过早"已确认可读"判定 → 偶发多余降级)。
    // removeFile 幂等: 无该 fileId 时 delete 为 no-op。
    ByteRangeMapRegistry.get().removeFile(fileId);
    TdBridge.get().sendCommand('cancelDownloadFile', {
      'file_id': fileId,
      'only_if_pending': false,
    }).catch((e: Object): void => {
      L.warn('cancelDownloadFile failed file=%{public}d: %{public}s', fileId, String(e));
    });
    L.info('file cancel file=%{public}d owner=%{public}s', fileId, owner);
  }

  /**
   * 判断区间是否可读 (文档 §3.4 关键合同)。
   * localPath 存在 ≠ 可读; 可读判定只认区间落在 [downloadOffset, downloadOffset+downloadedPrefixSize)
   * 或 isDownloadingCompleted。
   */
  isReadable(fileId: number, offset: number, length: number): boolean {
    const entry: FileEntry | undefined = this.entries.get(fileId);
    if (entry === undefined) {
      return false;
    }
    // 已完成 → 全文件可读
    if (entry.isDownloadingCompleted) {
      return true;
    }
    // 区间落在 [downloadOffset, downloadOffset + downloadedPrefixSize) 内
    const winStart: number = entry.downloadOffset;
    const winEnd: number = winStart + entry.downloadedPrefixSize;
    return offset >= winStart && offset + length <= winEnd;
  }

  /**
   * 文件进度监听 (文档 §4.3 FileProgress: downloadedSize/expectedSize/completed 只给进度条)。
   * updateFile 的唯一消费者是本类; 其它模块 (下载队列/进度 UI) 一律经本事件取进度,
   * 禁止再直订 TDLib update 流 (文档 §3.2 单通道)。
   * @param cb 回调 (fileId, entry 快照); entry 为副本, 修改无效
   * @returns 取消函数
   */
  observeFileProgress(cb: (fileId: number, entry: FileEntry) => void): () => void {
    this.progressListeners.add(cb);
    return (): void => {
      this.progressListeners.delete(cb);
    };
  }

  /**
   * 等待区间可读 (给 ByteSource 用)。
   * 立即可读返回 true; 否则注册等待, updateFile 更新后重新检查; 超时返回 false。
   *
   * @param fileId   文件 id
   * @param offset   区间起点
   * @param length   区间长度
   * @param timeoutMs 超时 (默认 8s, 文档 §3.6 ByteSource 建议)
   * @returns true=可读, false=超时
   */
  waitReadable(fileId: number, offset: number, length: number,
    timeoutMs: number = 8000): Promise<boolean> {
    // 立即可读
    if (this.isReadable(fileId, offset, length)) {
      return Promise.resolve(true);
    }
    return new Promise<boolean>((resolve: (v: boolean) => void): void => {
      let done: boolean = false;
      let cb: ReadableCallback = (): void => {
        if (this.isReadable(fileId, offset, length)) {
          finish(true);
        }
      };
      const finish: (ok: boolean) => void = (ok: boolean): void => {
        if (done) {
          return;
        }
        done = true;
        this.removeWaiter(fileId, cb);
        resolve(ok);
      };
      this.addWaiter(fileId, cb);
      // 兜底 1: 主动查询 getFileDownloadedPrefixSize (文档 §3.4「必要时」)。
      // 该 RPC 不改窗口, 只问「从 offset 起连续可读多少字节」; 结果够长即视为可读。
      // 防止 updateFile 未推送 / 已停止推送时等待者饿死。
      TdBridge.get().sendCommand('getFileDownloadedPrefixSize',
        { 'file_id': fileId, 'offset': offset }, 5000).then((r: TdRawEvent): void => {
        const prefix: number = (r['prefix_size'] as number) ?? 0;
        if (!done && prefix >= length) {
          finish(true);
        }
      }).catch((e: Object): void => {
        L.warn('getFileDownloadedPrefixSize failed file=%{public}d: %{public}s',
          fileId, String(e));
      });
      // 兜底 2: 超时 (文档 §3.6: 建议 8s)
      setTimeout((): void => {
        finish(this.isReadable(fileId, offset, length));
      }, timeoutMs);
    });
  }

  /** 获取文件条目快照 (undefined=未见过的 fileId) */
  getEntry(fileId: number): FileEntry | undefined {
    const entry: FileEntry | undefined = this.entries.get(fileId);
    if (entry === undefined) {
      return undefined;
    }
    // 返回副本 (防外部修改)
    return {
      fileId: entry.fileId,
      size: entry.size,
      expectedSize: entry.expectedSize,
      remoteUniqueId: entry.remoteUniqueId,
      localPath: entry.localPath,
      canBeDownloaded: entry.canBeDownloaded,
      isDownloadingActive: entry.isDownloadingActive,
      isDownloadingCompleted: entry.isDownloadingCompleted,
      downloadOffset: entry.downloadOffset,
      limit: entry.limit,
      downloadedPrefixSize: entry.downloadedPrefixSize,
      downloadedSize: entry.downloadedSize,
      activeOwner: entry.activeOwner,
      priority: entry.priority,
    };
  }

  /**
   * 主动拉取文件状态 (getFile RPC), 更新条目。
   * 用于冷启动时恢复已知 fileId 的状态。
   */
  async fetchFile(fileId: number): Promise<FileEntry | undefined> {
    try {
      const file: TdRawEvent = await TdBridge.get().sendCommand('getFile', { 'file_id': fileId });
      this.applyFileObject(fileId, file);
      return this.getEntry(fileId);
    } catch (e) {
      L.warn('getFile failed file=%{public}d: %{public}s', fileId, String(e));
      return undefined;
    }
  }

  // ── updateFile 处理 (文档 §3.2: updateFile 只交给 FileRegistry) ──

  private onUpdateFile(event: TdRawEvent): void {
    const file: TdRawEvent | undefined = event['file'] as TdRawEvent | undefined;
    if (file === undefined) {
      return;
    }
    const fileId: number = (file['id'] as number) ?? 0;
    if (fileId === 0) {
      return;
    }
    this.applyFileObject(fileId, file);
  }

  /** 从 TdLib file 对象更新条目 + 唤醒等待者 */
  private applyFileObject(fileId: number, file: TdRawEvent): void {
    const entry: FileEntry = this.ensureEntry(fileId);
    entry.size = (file['size'] as number) ?? entry.size;
    entry.expectedSize = (file['expected_size'] as number) ?? entry.expectedSize;

    const local: TdRawEvent | undefined = file['local'] as TdRawEvent | undefined;
    if (local !== undefined) {
      entry.localPath = (local['path'] as string) ?? entry.localPath;
      entry.canBeDownloaded = (local['can_be_downloaded'] as boolean) ?? entry.canBeDownloaded;
      entry.isDownloadingActive = (local['is_downloading_active'] as boolean) ?? entry.isDownloadingActive;
      entry.isDownloadingCompleted = (local['is_downloading_completed'] as boolean) ?? entry.isDownloadingCompleted;
      entry.downloadOffset = (local['download_offset'] as number) ?? entry.downloadOffset;
      entry.downloadedPrefixSize = (local['downloaded_prefix_size'] as number) ?? entry.downloadedPrefixSize;
      entry.downloadedSize = (local['downloaded_size'] as number) ?? entry.downloadedSize;
    }

    const remote: TdRawEvent | undefined = file['remote'] as TdRawEvent | undefined;
    if (remote !== undefined) {
      entry.remoteUniqueId = (remote['unique_id'] as string) ?? entry.remoteUniqueId;
    }

    // 下载完成时清除 active owner (窗口已结束)
    if (entry.isDownloadingCompleted) {
      entry.isDownloadingActive = false;
    }

    L.info('td upd file=%{public}d off=%{public}d prefix=%{public}d dlSize=%{public}d completed=%{public}s',
      fileId, entry.downloadOffset, entry.downloadedPrefixSize, entry.downloadedSize,
      String(entry.isDownloadingCompleted));

    // 广播进度 (文档 §4.3 FileProgress; 只给进度条/下载队列, 不给页面)
    this.notifyProgress(fileId);

    // 唤醒 waitReadable 等待者
    this.notifyWaiters(fileId);
  }

  // ── 内部 ──

  private ensureEntry(fileId: number): FileEntry {
    let entry: FileEntry | undefined = this.entries.get(fileId);
    if (entry === undefined) {
      entry = {
        fileId: fileId,
        size: 0,
        expectedSize: 0,
        remoteUniqueId: '',
        localPath: '',
        canBeDownloaded: true,
        isDownloadingActive: false,
        isDownloadingCompleted: false,
        downloadOffset: 0,
        limit: 0,
        downloadedPrefixSize: 0,
        downloadedSize: 0,
        activeOwner: '',
        priority: 1,
      };
      this.entries.set(fileId, entry);
    }
    return entry;
  }

  private addWaiter(fileId: number, cb: ReadableCallback): void {
    let set: Set<ReadableCallback> | undefined = this.waiters.get(fileId);
    if (set === undefined) {
      set = new Set<ReadableCallback>();
      this.waiters.set(fileId, set);
    }
    set.add(cb);
  }

  private removeWaiter(fileId: number, cb: ReadableCallback): void {
    const set: Set<ReadableCallback> | undefined = this.waiters.get(fileId);
    if (set !== undefined) {
      set.delete(cb);
      if (set.size === 0) {
        this.waiters.delete(fileId);
      }
    }
  }

  private notifyWaiters(fileId: number): void {
    const set: Set<ReadableCallback> | undefined = this.waiters.get(fileId);
    if (set !== undefined) {
      set.forEach((cb: ReadableCallback): void => {
        try {
          cb();
        } catch (e) {
          L.warn('waiter callback 异常 file=%{public}d: %{public}s', fileId, String(e));
        }
      });
    }
  }

  /** 广播进度 (快照副本, 防监听器修改内部状态) */
  private notifyProgress(fileId: number): void {
    if (this.progressListeners.size === 0) {
      return;
    }
    const snap: FileEntry | undefined = this.getEntry(fileId);
    if (snap === undefined) {
      return;
    }
    this.progressListeners.forEach((cb: (fileId: number, entry: FileEntry) => void): void => {
      try {
        cb(fileId, snap);
      } catch (e) {
        L.warn('progress listener 异常 file=%{public}d: %{public}s', fileId, String(e));
      }
    });
  }

  /** 清空所有条目 (账号切换/登出用) */
  clear(): void {
    this.entries.clear();
    this.waiters.clear();
    // R7 #24: 已确认区间表同清 (账号切换/登出)。TDLib fileId 为 per-client
    // 命名空间, 旧账号残留区间可能给新账号同名 fileId 过早"已确认可读"判定,
    // 偶发多余降级; 此处清空即切断该路径。幂等 (maps.clear 空清为空)。
    ByteRangeMapRegistry.get().clear();
    L.info('FileRegistry cleared');
  }
}

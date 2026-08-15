/**
 * ByteRangeMap — 确认已读区间表 (文档 §3.5)
 *
 * 职责: 在 FileRegistry 的「单窗口」之上, 记我们**确认已经读成功**的区间。
 * 用于 ByteSource 读成功一段后标记, 播放器回读该段时直接命中, 不再重下。
 *
 * 合同 (文档 §3.5):
 * - 能回答 contains(offset, length)
 * - TdLib 单窗口限制: 不能同时下两个洞。Map 只是本地已确认缓存, 不是多连接下载器
 * - 窗口切换后, Map 里旧数据若仍在文件里且 TdLib 说 completed 或
 *   getFileDownloadedPrefixSize>0, 可以继续认。不确定就当没有, 重新下。
 *   宁可多重下, 不要读空洞。
 *
 * 验收 (文档 §3.5):
 * - 头 256K + 尾 1M 都 probe 过后, contains(0, 64K) 和 contains(size-64K, 64K) 为真
 * - 读一个从未请求的中间 offset, 返回 false, 不瞎编
 */

/** 区间 [start, end) (左闭右开) */
interface Range {
  start: number;
  end: number;
}

/**
 * 已确认已读区间表。
 * 每个 fileId 一个实例; 由 ByteSource 标记/查询, FileRegistry 窗口切换时修剪。
 */
export class ByteRangeMap {
  /** 有序区间列表 (按 start 升序, 互不重叠) */
  private ranges: Range[] = [];

  /**
   * 检查 [offset, offset+length) 是否完全落在某个已确认区间内。
   * 区间表始终按 start 升序且互不重叠/不相邻 (markRange 维护), 故二分查找
   * 唯一可能包含 offset 的区间 (最后一个 start<=offset), O(log n)。
   * @returns true=可读 (已确认), false=未确认 (需重新下)
   */
  contains(offset: number, length: number): boolean {
    if (length <= 0) {
      return true;
    }
    const end: number = offset + length;
    // 二分: 找最后一个 start <= offset 的区间 (互不重叠, 只有它可能包含 offset)
    let lo: number = 0;
    let hi: number = this.ranges.length - 1;
    let idx: number = -1;
    while (lo <= hi) {
      const mid: number = Math.floor((lo + hi) / 2);
      if (this.ranges[mid].start <= offset) {
        idx = mid;
        lo = mid + 1;
      } else {
        hi = mid - 1;
      }
    }
    if (idx < 0) {
      return false;
    }
    const r: Range = this.ranges[idx];
    return offset >= r.start && end <= r.end;
  }

  /**
   * 标记 [offset, offset+length) 为已确认可读。
   * 合并相邻/重叠区间, 保持有序无重叠。
   */
  markRange(offset: number, length: number): void {
    if (length <= 0) {
      return;
    }
    const newStart: number = offset;
    const newEnd: number = offset + length;

    // 找到合并后的区间: 遍历现有区间, 合并重叠/相邻的
    const merged: Range[] = [];
    let inserted: boolean = false;
    let curStart: number = newStart;
    let curEnd: number = newEnd;

    for (const r of this.ranges) {
      if (r.end < curStart) {
        // r 完全在新区间之前
        merged.push(r);
      } else if (r.start > curEnd) {
        // r 完全在新区间之后
        if (!inserted) {
          merged.push({ start: curStart, end: curEnd });
          inserted = true;
        }
        merged.push(r);
      } else {
        // r 与新区间重叠/相邻, 合并
        curStart = Math.min(curStart, r.start);
        curEnd = Math.max(curEnd, r.end);
      }
    }
    if (!inserted) {
      merged.push({ start: curStart, end: curEnd });
    }
    this.ranges = merged;
  }

  /**
   * 窗口切换后清理不可靠的区间 (文档 §3.5: 不确定就当没有)。
   * 保留 [keepStart, keepEnd) 内的区间, 清除外部。
   * 调用方 (FileRegistry.requestWindow) 传入新窗口 [offset, offset+limit):
   * 只有仍落在新窗口内的旧确认区间才可信 (字节仍在盘上且新窗口会再覆盖),
   * 之外一律丢弃, 宁可多重下, 不要读空洞。
   *
   * @param keepStart 保留区间起点
   * @param keepEnd   保留区间终点
   * @param fileCompleted  文件是否已完成 (完成则全保留)
   */
  trimUnreliable(keepStart: number, keepEnd: number, fileCompleted: boolean): void {
    if (fileCompleted) {
      // 文件已完成, 全部区间可信
      return;
    }
    this.ranges = this.ranges.filter((r: Range): boolean => {
      // 只保留完全落在 [keepStart, keepEnd) 内的区间
      return r.start >= keepStart && r.end <= keepEnd;
    });
  }

  /** 清空所有区间 */
  clear(): void {
    this.ranges = [];
  }

  /** 已确认区间数量 (诊断用) */
  count(): number {
    return this.ranges.length;
  }

  /** 总已确认字节数 (诊断用) */
  totalBytes(): number {
    let sum: number = 0;
    for (const r of this.ranges) {
      sum += r.end - r.start;
    }
    return sum;
  }
}

/**
 * ByteRangeMap 管理器: 每个 fileId 一个 ByteRangeMap。
 * 由 ByteSource / FileRegistry 使用。
 */
export class ByteRangeMapRegistry {
  private static inst: ByteRangeMapRegistry | null = null;
  private maps: Map<number, ByteRangeMap> = new Map();

  private constructor() {}

  static get(): ByteRangeMapRegistry {
    if (ByteRangeMapRegistry.inst === null) {
      ByteRangeMapRegistry.inst = new ByteRangeMapRegistry();
    }
    return ByteRangeMapRegistry.inst;
  }

  /** 获取 (或创建) fileId 的 ByteRangeMap */
  forFile(fileId: number): ByteRangeMap {
    let map: ByteRangeMap | undefined = this.maps.get(fileId);
    if (map === undefined) {
      map = new ByteRangeMap();
      this.maps.set(fileId, map);
    }
    return map;
  }

  /** 清除 fileId 的 ByteRangeMap */
  removeFile(fileId: number): void {
    this.maps.delete(fileId);
  }

  /** 清空所有 (账号切换/登出用) */
  clear(): void {
    this.maps.clear();
  }
}

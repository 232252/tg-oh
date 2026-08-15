import { formatFileSize } from '@tgoh/core';

/**
 * 格式化工具 (R37 FIX-21: 合并 DataStoragePanel/DataUsagePanel 同款实现)。
 * 字节格式化 (B/KB/MB/GB), 语义对齐 Android AndroidUtilities.formatFileSize 默认变体 (R39 FIX-12):
 * 0 → '0 KB'; B 整数; KB/MB 恒 1 位小数; MB 上限 1000 MiB; GB = 整数 MB / 1000, 恒 2 位小数。
 * R40 FIX-07: 收敛为 @tgoh/core Models.formatFileSize 单源转发 (公式实现仅存 core 一处) */
export function formatSize(bytes: number): string {
  return formatFileSize(bytes);
}

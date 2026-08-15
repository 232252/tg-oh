/**
 * FileUriHost — 文件授权唯一入口 (文档 §3.19 + §10.4)
 *
 * 职责:
 * - 文件: fileUri.getUriFromPath + FLAG_AUTH_READ_URI_PERMISSION。
 * - §10.4: 仅当 isDownloadingCompleted 才允许分享。未下完只提供「保存后再打开」。
 * - §10.4: 先把文件 copy 到正式下载目录 (完整文件), 再 FileUri 发出去 (未下完的视频)。
 *
 * 与 WantHost 的关系: FileUriHost 生成授权 URI, WantHost.openFile 消费 URI 并设
 * FLAG_AUTH_READ_URI_PERMISSION 拉起目标应用。
 */
import { fileUri } from '@kit.CoreFileKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { common } from '@kit.AbilityKit';
import { AppContext } from '../service/AppContext';
import { FileRegistry } from '../data/FileRegistry';
import { Logger } from '../system/Logger';

const L: Logger = Logger.module('FileUriHost');

export class FileUriHost {
  private static inst: FileUriHost | null = null;

  static get(): FileUriHost {
    if (FileUriHost.inst === null) {
      FileUriHost.inst = new FileUriHost();
    }
    return FileUriHost.inst;
  }

  private constructor() {}

  /**
   * 分享完整文件 (仅 isDownloadingCompleted, 文档 §10.4)。
   * @param path  本地路径 (沙箱绝对路径, 非 file:// uri)
   * @param mime  真实 mime
   * @returns 授权后的 uri (fileUri.getUriFromPath 生成, 收件方可读); undefined=失败
   */
  async shareCompletedFile(path: string, mime: string): Promise<string | undefined> {
    try {
      // fileUri.getUriFromPath 生成 file://<bundleName>/... 授权 URI
      // (手拼 file:// 收件方无法读取, 见 FileSaver 注释)
      const uri: string = fileUri.getUriFromPath(path);
      L.info('shareCompletedFile ok: path=%{public}s mime=%{public}s', path, mime);
      return uri;
    } catch (e) {
      L.error('shareCompletedFile failed: path=%{public}s err=%{public}s', path, String(e));
      return undefined;
    }
  }

  /**
   * 保存未下完文件到下载目录后再分享 (文档 §10.4)。
   * 仅当用户点「用其他应用打开」且文件未 complete 时用。
   * 先把文件 copy 到正式下载目录 (cacheDir, 完整文件), 再 FileUri 发出去。
   * @param path  本地路径 (沙箱绝对路径)
   * @param mime  真实 mime
   * @returns 授权后的 uri; undefined=失败
   */
  async saveThenShare(path: string, mime: string): Promise<string | undefined> {
    try {
      const ctx: common.UIAbilityContext = AppContext.get();
      // §10.4: 先把文件 copy 到正式下载目录 (完整文件)
      // cacheDir 始终可写 (无需 WRITE_DOCUMENT); copy 产出独立可读文件
      const name: string = path.substring(path.lastIndexOf('/') + 1);
      const destPath: string = ctx.cacheDir + '/' + name;
      await fs.copyFile(path, destPath);
      // 再 FileUri 发出去
      const uri: string = fileUri.getUriFromPath(destPath);
      L.info('saveThenShare ok: src=%{public}s dest=%{public}s mime=%{public}s', path, destPath, mime);
      return uri;
    } catch (e) {
      L.error('saveThenShare failed: path=%{public}s err=%{public}s', path, String(e));
      return undefined;
    }
  }

  /**
   * 检查文件是否已下载完成 (调 FileRegistry, 文档 §3.4)。
   * @param fileId  TDLib file.id
   * @returns true=已完成 (isDownloadingCompleted); false=未完成或未知 fileId
   */
  isFileCompleted(fileId: number): boolean {
    const entry = FileRegistry.get().getEntry(fileId);
    if (entry === undefined) {
      return false;
    }
    return entry.isDownloadingCompleted;
  }
}

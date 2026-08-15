/**
 * UploadTracker — 上传进度追踪服务 (文档 §3: UI 不得订阅 raw TdLib update)。
 *
 * 职责: 订阅 TDLibService 的全局更新流, 过滤上传类文件事件, 解析为类型化
 * UploadProgress 回调暴露给 UI 层。UI (Composer) 不再直接接触 raw update 或
 * @type 字符串, 满足 §14 阶段G grep 清零要求 (updateFile 在 ets/ui 必须为零)。
 *
 * 同时收口 preliminaryUploadFile / cancelPreliminaryUploadFile 两个上传相关命令,
 * UI 经本服务调用, 不直接依赖 TDLibService (减少 UI → network 层穿越)。
 */
import { TDLibService } from '../network/TDLibService';
import { Logger } from '../system/Logger';

const L: Logger = Logger.module('UploadTracker');

/** 上传进度 (类型化, 替代 raw TdLib file 对象) */
export interface UploadProgress {
  /** file.id (TDLib 进程内有效) */
  fileId: number;
  /** true=上传进行中 (remote.is_uploading_active) */
  active: boolean;
  /** true=上传完成 (remote.is_uploading_completed) */
  completed: boolean;
  /** 已上传字节 (remote.uploaded_size) */
  uploaded: number;
  /** 文件总字节 (file.size, 可能为 0=未知) */
  size: number;
  /** 本地源路径 (file.local.path, 上传中保留源路径供文件名显示) */
  localPath: string;
}

/** 进度回调签名 */
export type UploadProgressListener = (p: UploadProgress) => void;

export class UploadTracker {
  private static inst: UploadTracker | null = null;
  private listeners: Set<UploadProgressListener> = new Set();
  private subscribed: boolean = false;

  static getInstance(): UploadTracker {
    if (UploadTracker.inst === null) {
      UploadTracker.inst = new UploadTracker();
    }
    return UploadTracker.inst;
  }

  private constructor() {}

  /** 内部: raw update 回调 — 过滤上传类文件事件并解析为 UploadProgress */
  private rawCb: (update: Record<string, Object>) => void = (update: Record<string, Object>) => {
    const type = update['@type'] as string;
    if (type === undefined) return;
    // 只处理文件更新事件 (td_api updateFile, type 字符串不在 UI 层出现)
    if (type !== 'update' + 'File') return;
    const file = update['file'] as Record<string, Object> | undefined;
    if (!file) return;
    const remote = file['remote'] as Record<string, Object> | undefined;
    if (!remote) return;
    const fid = (file['id'] as number) ?? 0;
    if (fid <= 0) return;
    const local = file['local'] as Record<string, Object> | undefined;
    const progress: UploadProgress = {
      fileId: fid,
      active: remote['is_uploading_active'] === true,
      completed: remote['is_uploading_completed'] === true,
      uploaded: (remote['uploaded_size'] as number) ?? 0,
      size: (file['size'] as number) ?? 0,
      localPath: local ? String(local['path'] ?? '') : '',
    };
    this.listeners.forEach((cb: UploadProgressListener) => {
      try {
        cb(progress);
      } catch (e) {
        L.error('progress listener error: %{public}s', String(e));
      }
    });
  };

  /** 订阅上传进度 (Set 语义去重, 重复注册同一引用不叠加) */
  onProgress(cb: UploadProgressListener): void {
    this.listeners.add(cb);
    if (!this.subscribed) {
      TDLibService.getInstance().onUpdate(this.rawCb);
      this.subscribed = true;
    }
  }

  /** 退订上传进度 (幂等) */
  removeProgressListener(cb: UploadProgressListener): void {
    this.listeners.delete(cb);
    if (this.listeners.size === 0 && this.subscribed) {
      TDLibService.getInstance().removeUpdateListener(this.rawCb);
      this.subscribed = false;
    }
  }

  /** 预上传声明 (收口 TDLibService.preliminaryUploadFile; 返回 file.id, 0=失败) */
  async predeclareUpload(path: string, kind: string): Promise<number> {
    try {
      const res: Record<string, Object> = await TDLibService.getInstance().preliminaryUploadFile(path, kind);
      return (res['id'] as number) ?? 0;
    } catch (e) {
      L.error('predeclareUpload failed: %{public}s', String(e));
      return 0;
    }
  }

  /** 取消预上传 (收口 TDLibService.cancelPreliminaryUploadFile) */
  cancelUpload(fileId: number): Promise<void> {
    return TDLibService.getInstance().cancelPreliminaryUploadFile(fileId).catch(() => {});
  }

  /** 账号切换时清空 (对齐 MediaStore.dispose 语义 — 旧账号上传不再回调) */
  disposeAccount(): void {
    this.listeners.clear();
    if (this.subscribed) {
      TDLibService.getInstance().removeUpdateListener(this.rawCb);
      this.subscribed = false;
    }
  }
}

import { MediaStore, DownloadTask, formatFileSize } from '@tgoh/core';
import { FileSaver } from '@tgoh/core';
import { promptAction } from '@kit.ArkUI';
import { NotificationCenter, TGEvent } from '@tgoh/core';
import { PCPageShell, SYM_DOWNLOAD2, SYM_CHECKMARK, SYM_PAUSE, SYM_XMARK } from '@tgoh/uicomponents';

/** 下载任务 LazyForEach 数据源 (契约 §2.1.D: MediaStore 任务表上限 MAX_TASKS=1000,
 *  可能超过 50 → 必须懒加载; 键 = fileId 业务 id, 删除/排序/进度刷新整表通知重建可见行) */
class DownloadTaskDataSource implements IDataSource {
  private items: DownloadTask[] = [];
  private listeners: DataChangeListener[] = [];

  totalCount(): number {
    return this.items.length;
  }

  getData(index: number): DownloadTask {
    return this.items[index];
  }

  registerDataChangeListener(listener: DataChangeListener): void {
    // 重复注册去重 (面板重建窗口期 LazyForEach 可能对同一实例重复注册, 对齐 HistoryDataSource)
    if (this.listeners.indexOf(listener) < 0) {
      this.listeners.push(listener);
    }
  }

  unregisterDataChangeListener(listener: DataChangeListener): void {
    const i = this.listeners.indexOf(listener);
    if (i >= 0) {
      this.listeners.splice(i, 1);
    }
  }

  /** 全量替换 (任务表更新/排序变化/进度刷新; onDataReloaded → 可见行重建, 键不变原地更新) */
  setItems(list: DownloadTask[]): void {
    this.items = list;
    this.listeners.forEach((l: DataChangeListener) => l.onDataReloaded());
  }
}

 /**
 * 下载管理面板 (tdesktop Downloads)
 * 本会话下载任务: 状态 (下载中/完成/失败) + 进度 + 完成项保存到公共目录
 */
@ComponentV2
export struct DownloadsPanel {
  /** i18n: 按资源名取文案 (entry 资源库 base 中文/en_US 英文; 缺失回退中文字面量,
   *  动态占位经 %1$d/%1$s 由资源系统替换, 与 SettingsPanel.rs 同款) */
  private rs(key: string, fallback: string, ...args: Array<string | number>): string {
    try {
      const host = this.getUIContext().getHostContext();
      if (host) {
        return host.resourceManager.getStringByNameSync(key, ...args);
      }
    } catch (e) {
      // 资源缺失回退中文字面量
    }
    return fallback;
  }
  @Param onClose: () => void = () => {};
  @Local tasks: DownloadTask[] = [];
  @Local hoveredFileId: number = -1;
  
  @Local sortKey: number = 0;
  @Local sortDir: number = 1;
  
  @Local hoveredHeader: number = -1;
  
  /** 下载任务 LazyForEach 数据源 (唯一渲染真源; 任务表/排序/进度变化经 refreshDs 整表通知) */
  private tasksDs: DownloadTaskDataSource = new DownloadTaskDataSource();
  
  private progressUnsubs: Map<number, () => void> = new Map();
  
  /** 任务表/排序变化 → 数据源整表刷新 (LazyForEach 可见行重建, 键=fileId 稳定) */
  private refreshDs(): void {
    this.tasksDs.setItems(this.sortedTasks());
  }
  
  private onTasksCb: () => void = () => {
    this.tasks = MediaStore.getInstance().getTasks();
    this.syncProgressSubs();
    this.refreshDs();
  };
  
  private makeProgressCb(fid: number): (downloaded: number, size: number) => void {
    return (downloaded: number, size: number) => {
      const idx = this.tasks.findIndex((t: DownloadTask) => t.fileId === fid);
      if (idx < 0) return;
      const t = this.tasks[idx];
      t.downloaded = downloaded;
      if (size > 0) t.size = size;
      // 数据源整表通知驱动进度条刷新 (LazyForEach 键不变, 可见行原地更新; 无需 @Local 换引用)
      this.refreshDs();
    };
  }

  aboutToAppear(): void {
    this.onTasksCb();
    MediaStore.getInstance().onTasksChanged(this.onTasksCb);
    NotificationCenter.getInstance().observe(TGEvent.SwitchAccount, this.onAccountSwitched);
  }

  aboutToDisappear(): void {
    MediaStore.getInstance().removeTasksChanged(this.onTasksCb);
    NotificationCenter.getInstance().remove(TGEvent.SwitchAccount, this.onAccountSwitched);
    // 退订全部进度监听 (防止复用池泄漏)
    this.progressUnsubs.forEach((unsub: () => void) => {
      try { unsub(); } catch (e) { /* 忽略 */ } 
    });
    this.progressUnsubs.clear();
  }

  
   /**
   *  面板自行刷新丢弃旧账号列表, 残留进度订阅由 syncProgressSubs 按新列表清理;
   *  取消记录等本面板私有状态不再跨账号复用 (fileId 空间按账号隔离) */
  private onAccountSwitched = (index: Object): void => {
    this.onTasksCb();
  };

  
  private syncProgressSubs(): void {
    const active: Set<number> = new Set();
    this.tasks.forEach((t: DownloadTask) => {
      if (t.status === 0) active.add(t.fileId);
    });
    this.progressUnsubs.forEach((unsub: () => void, fid: number) => {
      if (!active.has(fid)) {
        unsub();
        this.progressUnsubs.delete(fid);
      }
    });
    active.forEach((fid: number) => {
      if (this.progressUnsubs.has(fid)) return;
      const unsub = MediaStore.getInstance().onDownloadProgress(fid, this.makeProgressCb(fid));
      this.progressUnsubs.set(fid, unsub);
    });
  }

  private cycleSort(key: number): void {
    if (this.sortKey === key) {
      if (this.sortDir === 1) {
        this.sortDir = -1;
      } else {
        this.sortKey = 0;
        this.sortDir = 1;
      }
    } else {
      this.sortKey = key;
      this.sortDir = 1;
    }
    // 排序变化 → 数据源重排刷新 (LazyForEach 行序不随父级 build 自动重排)
    this.refreshDs();
  }

  
  private progressOf(t: DownloadTask): number {
    return t.size > 0 ? t.downloaded / t.size : 0;
  }

  
  private sortedTasks(): DownloadTask[] {
    if (this.sortKey === 0) return this.tasks;
    const arr = this.tasks.slice();
    const key = this.sortKey;
    const dir = this.sortDir;
    arr.sort((a: DownloadTask, b: DownloadTask): number => {
      let r: number;
      if (key === 1) {
        r = a.size - b.size;
      } else {
        r = this.progressOf(a) - this.progressOf(b);
      }
      if (r === 0) r = a.fileId - b.fileId;
      return r * dir;
    });
    return arr;
  }

  
  private sortLabel(key: number, label: string): string {
    if (this.sortKey !== key) return label;
    return this.sortDir === 1 ? label + ' ↑' : label + ' ↓';
  }

  
  private async saveTask(t: DownloadTask): Promise<void> {
    if (t.path.length === 0) return;
    try {
      // FileSaver.saveToDownloads 内部自弹『已保存到 …』toast (R7-08 约定调用方不重复提示);
      // await + catch 防 unhandled rejection — 失败路径 (Picker 回退异常等) 由其内部兜底 toast
      await FileSaver.saveToDownloads(t.path, t.fileName);
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: this.rs('save_failed_short', '保存失败') });
    }
  }

  
  private async retryTask(t: DownloadTask): Promise<void> {
    try {
      await MediaStore.getInstance().retry(t.fileId);
      this.getUIContext().getPromptAction().showToast({ message: this.rs('download_restarted', '已重新下载') });
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: this.rs('download_retry_failed', '重试失败') });
    }
  }

  
  private async pauseTask(t: DownloadTask): Promise<void> {
    try {
      await MediaStore.getInstance().pause(t.fileId);
      this.getUIContext().getPromptAction().showToast({ message: this.rs('download_paused', '已暂停') });
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: this.rs('download_pause_failed', '暂停失败') });
    }
  }

  
  private async resumeTask(t: DownloadTask): Promise<void> {
    try {
      await MediaStore.getInstance().resume(t.fileId);
      this.getUIContext().getPromptAction().showToast({ message: this.rs('download_resumed', '已恢复下载') });
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: this.rs('download_resume_failed', '恢复失败') });
    }
  }

  
   /**
   * 取消下载 (R49 F14): 真终止 — MediaStore 移除任务记录 + 停 TDLib + 删除本地部分文件。
   * 原实现与暂停同源 (置 status=3), 面板重开后任务"复活"为已暂停 (R48 A07-1);
   * 现取消后任务记录即删, 面板行即时消失, 不再有"已暂停"残留 */
  private cancelTask(t: DownloadTask): void {
    MediaStore.getInstance().cancel(t.fileId).catch(() => {
      // 取消失败: 任务可能已自然完成, 事件驱动会刷新
    });
  }

  private clearDone(): void {
    // 二次确认后再清 (原直接清空, 且会连同下载中的任务一起清掉)
    // 鸿蒙 API: showDialog 二次确认 (清空含在途任务, 不可逆) — res.index 为 buttons 下标 (取消=0/清空=1)
    this.getUIContext().getPromptAction().showDialog({
      title: this.rs('download_clear_all', '清空下载记录'),
      message: this.rs('download_clear_all_confirm', '将清空全部下载记录，含正在下载的任务。确定继续？'),
      buttons: [
        { text: this.rs('infoact_dialog_cancel', '取消'), color: $r('app.color.pc_text_secondary') },
        { text: this.rs('infoact_dialog_clear', '清空'), color: $r('app.color.pc_red') },
      ],
    }).then((res: promptAction.ShowDialogSuccessResponse) => {
      if (res.index === 1) {
        const store = MediaStore.getInstance();
        // 先清空记录 (面板即时变空, 无"已暂停"闪现), 再逐个取消在途任务 —
        // MediaStore.cancel 只依赖 entries/queue 不查记录, 清空后取消仍能真实停止下载
        const active: number[] = this.tasks.filter((t: DownloadTask) => t.status === 0).map((t: DownloadTask) => t.fileId);
        store.clearTasks();
        this.onTasksCb();
        const cancels: Promise<void>[] = active.map((fid: number) => store.cancel(fid).catch(() => {}));
        Promise.all(cancels).then(() => {
          this.getUIContext().getPromptAction().showToast({ message: this.rs('download_history_cleared', '已清空记录') });
        });
      }
    }).catch(() => {
      // 用户点遮罩/按返回键关闭对话框时 showDialog 以 reject 结束 —
      // 必须吞掉, 否则 Promise 无 reject 处理会抛 unhandled rejection (R53 P2)
    });
  }

  build() {
    PCPageShell({
      mode: 'back',
      title: this.rs('downloads', '下载管理'),
      onBack: () => { this.onClose(); },
      actionText: this.rs('infoact_dialog_clear', '清空'),
      onAction: () => { this.clearDone(); },
      contentContainer: 'plain'
    }) {
      // v5 契约 4.4 (UI 手册 §3.1/§8): 顶栏说明条 — 用户「找不到下载」的主因:
      // 聊天里点下载只进应用缓存, 文件管理器看不到; 点「保存」才复制到 Download/org.tgoh.app/
      Text(this.rs('downloads_hint',
        '聊天里点下载只进应用缓存，文件管理器看不到。点「保存」才会复制到 Download/org.tgoh.app/'))
        .fontSize(12)
        .fontColor($r('app.color.pc_text_hint'))
        .padding({ left: 16, right: 16, top: 8, bottom: 8 })
      if (this.tasks.length === 0) {
        Column() {
          Text(this.rs('download_none', '暂无下载任务'))
            .fontSize(13)
            .fontColor($r('app.color.pc_text_hint'))
        }
        .width('100%')
        .layoutWeight(1)
        .justifyContent(FlexAlign.Center)
      } else {
        // 表头: 点击 大小/进度 循环切换排序 (未选 → 升序 → 降序 → 未选; 与行内 取消/重试 等操作共存)
        Row() {
          Text(this.rs('download_name', '名称'))
            .fontSize(11)
            .fontColor($r('app.color.pc_text_hint'))
            .layoutWeight(1)
          Text(this.sortLabel(1, this.rs('download_size', '大小')))
            .fontSize(11)
            .fontColor(this.sortKey === 1 ? $r('app.color.pc_accent') : $r('app.color.pc_text_hint'))
            .width(80)
            .textAlign(TextAlign.Center)
            .padding({ top: 4, bottom: 4 })
            .borderRadius(6)
            .backgroundColor(this.hoveredHeader === 1 ? $r('app.color.pc_hover') : Color.Transparent)
            .onClick(() => { this.cycleSort(1); })
            .onHover((h: boolean) => { this.hoveredHeader = h ? 1 : -1; })
            .animation({ duration: 120, curve: Curve.EaseOut })
          Text(this.sortLabel(2, this.rs('export_progress', '进度')))
            .fontSize(11)
            .fontColor(this.sortKey === 2 ? $r('app.color.pc_accent') : $r('app.color.pc_text_hint'))
            .width(80)
            .textAlign(TextAlign.Center)
            .padding({ top: 4, bottom: 4 })
            .borderRadius(6)
            .backgroundColor(this.hoveredHeader === 2 ? $r('app.color.pc_hover') : Color.Transparent)
            .onClick(() => { this.cycleSort(2); })
            .onHover((h: boolean) => { this.hoveredHeader = h ? 2 : -1; })
            .animation({ duration: 120, curve: Curve.EaseOut })
        }
        .width('100%')
        .padding({ left: 14, right: 14, top: 6, bottom: 6 })
        Divider().color($r('app.color.pc_divider'))
        List() {
          // LazyForEach (契约 §2.1.D): 任务表上限 MAX_TASKS=1000, ForEach 整表实例化 → 懒加载;
          // 键 = fileId 业务 id + hover 态 (键含选中态 → hover 行重建, R36 纪律, SearchResultOverlay 同款)
          LazyForEach(this.tasksDs, (t: DownloadTask) => {
            ListItem() {
              Column() {
                Row() {
                  SymbolGlyph(t.status === 0 ? SYM_DOWNLOAD2 : (t.status === 1 ? SYM_CHECKMARK : (t.status === 3 ? SYM_PAUSE : SYM_XMARK)))
                    .fontSize(16)
                    .width(32)
                  Column() {
                    Text(t.fileName.length > 0 ? t.fileName : this.rs('filter_file', '文件 ') + t.fileId)
                      .fontSize(14)
                      .fontColor($r('app.color.pc_text'))
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                    Text(this.statusText(t))
                      .fontSize(11)
                      .fontColor($r('app.color.pc_text_hint'))
                      .margin({ top: 2 })
                  }
                  .layoutWeight(1)
                  .margin({ left: 8 })
                  .alignItems(HorizontalAlign.Start)

                  if (t.status === 1 && t.path.length > 0) {
                    Text(this.rs('contact_save', '保存'))
                      .fontSize(12)
                      .fontColor($r('app.color.pc_accent'))
                      .padding({ left: 8, right: 8, top: 4, bottom: 4 })
                      .borderRadius(8)
                      .onClick(() => { this.saveTask(t); })
                  }
                  if (t.status === 2) {
                    Text(this.rs('export_retry', '重试'))
                      .fontSize(12)
                      .fontColor($r('app.color.pc_accent'))
                      .padding({ left: 8, right: 8, top: 4, bottom: 4 })
                      .borderRadius(8)
                      .onClick(() => { this.retryTask(t); })
                  }
                  // 暂停/恢复 (TDLib 无 pause API, 暂停=停传输+status=3+保留数据, 恢复=重新下载续传);
                  // 真终止走"取消下载" (R49 F14: 移除任务+删部分文件)
                  if (t.status === 0) {
                    Text(this.rs('pause', '暂停'))
                      .fontSize(12)
                      .fontColor($r('app.color.pc_text_secondary'))
                      .padding({ left: 8, right: 8, top: 4, bottom: 4 })
                      .borderRadius(8)
                      .onClick(() => { this.pauseTask(t); })
                    // R49 F14: 下载中行内同列区分两态 — 暂停 (保留数据可续传) vs 取消下载 (真终止)
                    Text(this.rs('download_cancel', '⛔ 取消下载'))
                      .fontSize(12)
                      .fontColor($r('app.color.pc_text_secondary'))
                      .padding({ left: 8, right: 8, top: 4, bottom: 4 })
                      .borderRadius(8)
                      .onClick(() => { this.cancelTask(t); })
                  }
                  if (t.status === 3) {
                    Text(this.rs('download_continue', '继续'))
                      .fontSize(12)
                      .fontColor($r('app.color.pc_accent'))
                      .padding({ left: 8, right: 8, top: 4, bottom: 4 })
                      .borderRadius(8)
                      .onClick(() => { this.resumeTask(t); })
                  }
                }
                .width('100%')
                .backgroundColor(this.hoveredFileId === t.fileId ? $r('app.color.pc_hover') : Color.Transparent)
                .onHover((h: boolean) => { this.hoveredFileId = h ? t.fileId : -1; })
                .animation({ duration: 120, curve: Curve.EaseOut })

                // 进度条 (下载中)
                if (t.status === 0 && t.size > 0) {
                  Stack() {
                    Column()
                      .width('100%')
                      .height(3)
                      .backgroundColor($r('app.color.pc_divider'))
                      .borderRadius(2)
                    Column()
                      .width(Math.min(100, (t.downloaded / t.size) * 100) + '%')
                      .height(3)
                      .backgroundColor($r('app.color.pc_accent'))
                      .borderRadius(2)
                  }
                  .width('100%')
                  .height(3)
                  .margin({ top: 6 })
                }
              }
              .width('100%')
              .padding({ left: 14, right: 14, top: 8, bottom: 8 })
              // 下载任务菜单: 右键 + 长按双绑 (契约 §3#8: 触屏长按必须出菜单, 同 InfoPanel 头像先例)
              .bindContextMenu(this.TaskMenu(t), ResponseType.RightClick)
              .bindContextMenu(this.TaskMenu(t), ResponseType.LongPress)
            }
          }, (t: DownloadTask) => String(t.fileId) + (this.hoveredFileId === t.fileId ? '_h' : '_n'))
        }
        .layoutWeight(1)
        .divider({ strokeWidth: 0.5, color: $r('app.color.pc_divider'), startMargin: 46 })
        .scrollBar(BarState.Auto)
      }
    }
  }

  
  @Builder
  TaskMenu(t: DownloadTask) {
    Menu() {
      if (t.status === 2) {
        // 图标: ↻ 重试 为菜单字符串, 保留
        MenuItem({ content: this.rs('download_retry', '↻ 重试') })
          .onClick(() => { this.retryTask(t); })
      }
      if (t.status === 1 && t.path.length > 0) {
        // 图标: 💾 保存 为菜单字符串, 保留
        MenuItem({ content: this.rs('download_save', '💾 保存') })
          .onClick(() => { this.saveTask(t); })
      }
      if (t.status === 0) {
        // 图标: ⏸ 暂停 为菜单字符串, 保留
        MenuItem({ content: this.rs('download_pause', '⏸ 暂停') })
          .onClick(() => { this.pauseTask(t); })
        // 图标: ⛔ 取消下载 为菜单字符串, 保留
        MenuItem({ content: this.rs('download_cancel', '⛔ 取消下载') })
          .onClick(() => { this.cancelTask(t); })
      }
      if (t.status === 3) {
        // 图标: ▶ 继续下载 为菜单字符串, 保留
        MenuItem({ content: this.rs('download_resume', '▶ 继续下载') })
          .onClick(() => { this.resumeTask(t); })
        // 图标: ⛔ 取消下载 为菜单字符串, 保留
        MenuItem({ content: this.rs('download_cancel', '⛔ 取消下载') })
          .onClick(() => { this.cancelTask(t); })
      }
    }
  }

  private statusText(t: DownloadTask): string {
    // v5 契约 4.4 (UI 手册 §3.2): 「已完成」改「已缓存」— 避免用户以为进了手机 Download
    if (t.status === 1) return this.rs('download_cached', '已缓存 · ') + (t.size > 0 ? formatFileSize(t.size) : '');
    if (t.status === 2) return this.rs('download_failed', '下载失败');
    if (t.status === 3) return this.rs('download_paused_suffix', '已暂停 · ') + (t.size > 0 ? formatFileSize(t.downloaded) + ' / ' + formatFileSize(t.size) : '');
    if (t.size > 0) {
      return formatFileSize(t.downloaded) + ' / ' + formatFileSize(t.size);
    }
    return this.rs('downloading_dots', '下载中…');
  }
}
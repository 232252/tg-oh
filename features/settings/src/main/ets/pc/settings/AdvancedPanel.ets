import { TDLibService, FileSaver } from '@tgoh/core';
import { ExportService, ExportProgress, ExportResult } from './ExportService';
import { ProxySettingsPanel } from './ProxySettingsPanel';
import { DataStoragePanel } from './DataStoragePanel';
import { DownloadsPanel } from './DownloadsPanel';
import { AboutPanel } from './AboutPanel';
import { PCPageShell } from '@tgoh/uicomponents';
import { PCRow } from '@tgoh/uicomponents';
import { PCSwitchRow } from '@tgoh/uicomponents';
import { PCOverlay } from '@tgoh/uicomponents';
import { SYM_STORAGE, SYM_DOWNLOAD2, SYM_INFO, SYM_BOLT, SYM_LINK, SYM_DOC } from '@tgoh/uicomponents';


 /**
 * 高级设置面板 (tdesktop Settings > Advanced 语义)
 * 聚合: 连接(代理) / 数据与存储 / 下载管理 / 归档 / 关于 / 性能
 *
 * 骨架收敛 (范式):
 * - 顶栏+滚动 → PCPageShell, 导航行 → PCRow, 覆盖层 → PCOverlay
 * - 子面板路由: 4 个布尔标志 → 单一 currentPage (互斥 + 统一返回)
 * - 性能区: AppConfig 无独立性能开关 (图片降采样/动画), 以只读说明行呈现
 */
@ComponentV2
export struct AdvancedPanel {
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
  
  @Local currentPage: string = '';
  
  @Local archiveAndMuteNew: boolean = false;
  @Local keepUnmutedArchived: boolean = true;
  @Local keepFoldersArchived: boolean = false;

  // ===== 导出 (FIX-40 MVP): 状态镜像 ExportService 进度回调, 覆盖层销毁后状态保留 =====
  
  @Local exportStatus: string = 'idle';
  
  @Local exportPhase: string = '';
  @Local exportChatTitle: string = '';
  @Local exportChatIndex: number = 0;
  @Local exportChatTotal: number = 0;
  @Local exportChatMessages: number = 0;
  @Local exportTotalMessages: number = 0;
  @Local exportPath: string = '';
  @Local exportChatCount: number = 0;
  @Local exportMessageCount: number = 0;
  @Local exportDurationMs: number = 0;
  @Local exportError: string = '';
  // R35 FIX-A10 (40-5/40-6 评估落地): 媒体文件导出开关 + 统计镜像
  @Local exportMedia: boolean = false;
  // R55 FIX-17 (T3-3): 导出参数 — HTML 格式开关 + 仅我的消息过滤 (运行中隐藏, 同媒体开关语义;
  // 日期范围 UI 为跨文件复杂控件, 登记待下一轮, 服务层 ExportOptions 已全量支持)
  @Local exportHtml: boolean = false;
  @Local exportMyOnly: boolean = false;
  @Local exportMediaDone: number = 0;
  @Local exportMediaTotal: number = 0;
  @Local exportMediaCount: number = 0;
  @Local exportMediaSkipped: number = 0;
  // R49 F55 (R48 A40-P2-2): 打包产物 zip 路径 (空串 = 未打包, 分享/展示回退单 JSON)
  @Local exportZipPath: string = '';

  @Builder
  SectionHeader(title: string) {
    Text(title)
      .fontSize(12)
      .fontColor($r('app.color.pc_accent'))
      .fontWeight(FontWeight.Medium)
      .width('100%')
      .padding({ left: 20, top: 16, bottom: 6 })
  }

  // R53 F045 P1: 面板存活守卫 — ExportService 为进程级单例长任务, 导出中本面板销毁后
  // 进度/完成/异常回调仍会触发; disposed 置位后回调首部复查并丢弃在途写回 (GiftPanel 同款先例)
  private disposed: boolean = false;

  aboutToAppear(): void {
    this.disposed = false;
    this.loadArchiveSettings();
  }

  // 组件生命周期回调: 面板销毁时置位 disposed, 防导出回调写已销毁 @State / 弹无效 toast
  // (aboutToDisappear 与 aboutToAppear 对称配对, 组件重建时由 aboutToAppear 复位)
  aboutToDisappear(): void {
    this.disposed = true;
  }

  
  private async loadArchiveSettings(): Promise<void> {
    try {
      const res = await TDLibService.getInstance().getArchiveSettings();
      this.archiveAndMuteNew = String(res['archive_and_mute_new_chats_from_unknown_users']) === 'true';
      this.keepUnmutedArchived = String(res['keep_unmuted_chats_archived']) === 'true';
      this.keepFoldersArchived = String(res['keep_chats_from_folders_archived']) === 'true';
    } catch (e) {
      // 拉取失败保留缺省
    }
  }

  
  private async toggleArchive(idx: number, v: boolean): Promise<void> {
    const prevAndMute = this.archiveAndMuteNew;
    const prevKeepUnmuted = this.keepUnmutedArchived;
    const prevKeepFolders = this.keepFoldersArchived;
    if (idx === 0) {
      this.archiveAndMuteNew = v;
    } else if (idx === 1) {
      this.keepUnmutedArchived = v;
    } else {
      this.keepFoldersArchived = v;
    }
    try {
      await TDLibService.getInstance().setArchiveSettings(
        this.archiveAndMuteNew, this.keepUnmutedArchived, this.keepFoldersArchived);
      this.getUIContext().getPromptAction().showToast({ message: this.rs('saved_toast', '设置已保存') });
    } catch (e) {
      // 写失败: 仅回滚本次开关 (并发切换时整体回滚会覆盖其它开关已成功的值, G 系列审计 P2;
      // setArchiveSettings 三值原子提交, 本次失败即服务端未写入本次提交, 其余开关值不受影响)
      if (idx === 0) {
        this.archiveAndMuteNew = prevAndMute;
      } else if (idx === 1) {
        this.keepUnmutedArchived = prevKeepUnmuted;
      } else {
        this.keepFoldersArchived = prevKeepFolders;
      }
      this.getUIContext().getPromptAction().showToast({ message: this.rs('save_failed', '保存失败, 请检查网络') });
    }
  }

  // ==================== 导出 (FIX-40 MVP: JSON 导出 + 进度 + 取消) ====================

  
  /**
   * 导出入口 (R27-FIX-L11a 安全提示): 先弹确认框 (会话数动态拼入 %1$d), 用户确认后才启动导出。
   * 计数用 getChats(100) 已载入列表长度 — 毫秒级, 不做完整预载 (ExportService.collectChats
   * 才是导出范围的权威来源); 确认框取消则中止流程。
   */
  private async startExport(): Promise<void> {
    if (ExportService.getInstance().isRunning()) return;
    let loaded: number = 0;
    try {
      // getChats: TDLib 1.8.66 已删除 offset 参数 (签名保留兼容调用方), 返回已载入主列表开头,
      // 长度即当前可导出会话数下限 (与 ExportService.collectChats 同源)
      const res = await TDLibService.getInstance().getChats(100);
      const ids = res['chat_ids'] as number[] | null;
      if (ids !== null && ids !== undefined) loaded = ids.length;
    } catch (e) {
      // 计数失败 (网络瞬断): 不阻塞确认流程, 以 0 兜底 ("全部会话"语义不变)
    }
    const ok: boolean = await this.confirmExport(loaded);
    if (!ok) return;
    this.exportStatus = 'running';
    this.exportPhase = '';
    this.exportChatTitle = '';
    this.exportChatIndex = 0;
    this.exportChatTotal = 0;
    this.exportChatMessages = 0;
    this.exportTotalMessages = 0;
    this.exportPath = '';
    this.exportError = '';
    this.exportDurationMs = 0;
    this.exportMediaDone = 0;
    this.exportMediaTotal = 0;
    this.exportMediaCount = 0;
    this.exportMediaSkipped = 0;
    this.exportZipPath = '';
    ExportService.getInstance().start((p: ExportProgress) => {
      if (this.disposed) return;   // 面板已销毁: 丢弃进度写回 (导出本体在进程级服务继续)
      // 进度回调: 直接镜像到 @State (每页/每会话一次, 刷新开销可接受)
      this.exportPhase = p.phase;
      this.exportChatTitle = p.chatTitle;
      this.exportChatIndex = p.chatIndex;
      this.exportChatTotal = p.chatTotal;
      this.exportChatMessages = p.chatMessages;
      this.exportTotalMessages = p.totalMessages;
      this.exportMediaDone = p.mediaDone;
      this.exportMediaTotal = p.mediaTotal;
    }, this.exportMedia, 0, {
      // R55 FIX-17: 导出参数接线 — 格式 + 仅我的消息; 日期范围 UI 待下一轮 (0 = 不限)
      format: this.exportHtml ? 'html' : 'json',
      fromDate: 0,
      toDate: 0,
      myMessagesOnly: this.exportMyOnly,
    }).then((r: ExportResult) => {
      if (this.disposed) return;   // 面板已销毁: 丢弃完成态写回与 toast
      this.exportPath = r.path;
      this.exportChatCount = r.chatCount;
      this.exportMessageCount = r.messageCount;
      this.exportDurationMs = r.durationMs;
      this.exportError = r.error;
      this.exportMediaCount = r.mediaCount;
      this.exportMediaSkipped = r.mediaSkipped;
      this.exportZipPath = r.zipPath;
      if (r.status === 'done') {
        this.exportStatus = 'done';
        // 成功 toast (R27-FIX-L11a): 模板 key 的 %1$d 由资源系统替换为实际消息数
        this.getUIContext().getPromptAction().showToast(
          { message: this.rs('export_done_toast_tpl', '导出完成: %1$d 条消息', this.exportMessageCount) });
      } else if (r.status === 'cancelled') {
        this.exportStatus = 'cancelled';
        this.getUIContext().getPromptAction().showToast({ message: this.rs('export_cancelled', '导出已取消') });
      } else {
        this.exportStatus = 'error';
        if (r.status === 'busy') this.exportError = this.rs('export_busy', '已有导出任务进行中');
      }
    }).catch(() => {
      if (this.disposed) return;   // 面板已销毁: 丢弃异常态写回与 toast
      // 防御 (P3 确认框流程): start 异常时落错误态, 防状态永久卡 running
      // (ExportService 内部已全量 try/catch, 正常不可达; 双保险消费侧兜底)
      this.exportStatus = 'error';
      this.exportError = this.rs('export_failed', '导出失败');
    });
  }

  /**
   * 导出前确认对话框 (R27-FIX-L11a): 明示 ①范围 (会话数 %1$d 动态拼入 + 消息与媒体元数据)
   * ②媒体边界 (R53 F045 P2: 随 exportMedia 开关联动 — 开启明示"包含媒体文件本体", 关闭"不含")
   * ③目录可见性 (沙箱内仅本机可访问, 完成后可手动分享),
   * 二次确认防误触大流量导出。按钮复用 export_start_btn / cancel。
   */
  private async confirmExport(chatCount: number): Promise<boolean> {
    try {
      // R53 F045 P2: 媒体边界文案与 exportMedia 开关联动 — 开启用 with_media 键明示"包含媒体文件本体",
      // 关闭维持"不含" (资源 export_confirm_msg 值已为中性"可选包含"; with_media 键缺失时回退中文字面量,
      // 资源补充列入跨文件轮)
      const mediaMsgKey: string = this.exportMedia ? 'export_confirm_msg_with_media' : 'export_confirm_msg';
      const mediaMsgFallback: string = this.exportMedia
        ? '将导出主聊天列表中的全部会话（当前 %1$d 个），包含消息、媒体元数据与媒体文件本体。文件保存在应用沙箱内，仅本机可访问，完成后可手动分享。'
        : '将导出主聊天列表中的全部会话（当前 %1$d 个），包含消息与媒体元数据，不含媒体文件本体。文件保存在应用沙箱内，仅本机可访问，完成后可手动分享。';
      const res = await this.getUIContext().getPromptAction().showDialog({
        title: this.rs('export_confirm_title', '确认导出'),
        message: this.rs(mediaMsgKey, mediaMsgFallback, chatCount),
        buttons: [
          { text: this.rs('cancel', '取消'), color: $r('app.color.pc_text_secondary') },
          { text: this.rs('export_start_btn', '开始导出'), color: $r('app.color.pc_accent') },
        ],
      });
      // res.index === 1 = 确认按钮 (与 SettingsPanel.doLogout 同范式)
      return res.index === 1;
    } catch (e) {
      // 对话框非按钮关闭 (遮罩/系统返回) 走 reject, 一律视为取消
      return false;
    }
  }

  private cancelExport(): void {
    ExportService.getInstance().cancel();
  }

  
  private shareExport(): void {
    // R49 F55: 媒体导出完成时优先分享 zip (JSON/HTML + media/ 一体, exported_media 引用有效);
    // 无 zip (未含媒体/打包失败) 回退分享单文件 (R55 FIX-17: HTML 产物按 text/html 分享)
    const path: string = this.exportZipPath.length > 0 ? this.exportZipPath : this.exportPath;
    if (path.length > 0) {
      const mime: string = path.endsWith('.zip') ? 'application/zip'
        : (path.endsWith('.html') ? 'text/html' : 'application/json');
      FileSaver.shareOut(path, mime);
    }
  }

  
  private exportProgressPercent(): number {
    if (this.exportPhase === 'collecting' || this.exportChatTotal <= 0 || this.exportChatIndex <= 0) {
      return 0;
    }
    return Math.min(100, Math.round((this.exportChatIndex - 1) / this.exportChatTotal * 100));
  }

  
  private exportPhaseText(): string {
    if (this.exportPhase === 'collecting') return this.rs('export_collecting', '正在收集会话列表…');
    // R49 F55: 完成态打包阶段 (JSON 已闭合, zip 生成中; 大导出媒体多时耗时可见)
    if (this.exportPhase === 'packing') return this.rs('export_packing', '正在打包导出产物…');
    if (this.exportChatTotal > 0) {
      return this.rs('export_progress_prefix', '正在导出: ') + this.exportChatTitle + ' (' + this.exportChatIndex.toString() + '/' +
        this.exportChatTotal.toString() + ')';
    }
    return this.rs('export_running', '正在导出…');
  }

  @Builder
  ExportActionButton(label: string, color: Resource, onClick: () => void) {
    Text(label)
      .fontSize(13)
      .fontColor(color)
      .padding({ left: 20, right: 20, top: 8, bottom: 8 })
      .backgroundColor($r('app.color.pc_bg'))
      .borderRadius(8)
      .onClick(onClick)
  }

  
  @Builder
  ExportPanelContent() {
    // 说明
    Column() {
      // R55 FIX-17: 说明文案随格式切换 (JSON/HTML), 避免误导
      Text(this.exportHtml
        ? this.rs('export_desc_html', '将主聊天列表中的全部会话消息导出为自包含 HTML 网页, 浏览器可直接打开。')
        : this.rs('export_desc_json', '将主聊天列表中的全部会话消息导出为 JSON 文件。'))
        .fontSize(13)
        .fontColor($r('app.color.pc_text'))
        .width('100%')
      Text(this.rs('export_desc_media', '媒体文件可选包含; 输出保存在应用沙箱, 完成后可"分享文件"发送到系统。'))
        .fontSize(11)
        .fontColor($r('app.color.pc_text_hint'))
        .width('100%')
        .margin({ top: 6 })
      // R35 FIX-A10: 媒体本体导出开关 (运行中隐藏, 避免导出中误切换; 值在 start 时已捕获)
      if (this.exportStatus !== 'running') {
        PCSwitchRow({
          label: this.rs('export_media_include', '包含媒体文件'),
          desc: this.rs('export_media_include_desc', '下载照片、视频与文件等媒体本体到导出目录'),
          isOn: this.exportMedia,
          onChange: (v: boolean) => { this.exportMedia = v; }
        })
        // R55 FIX-17: 格式开关 (HTML 自包含网页 / JSON 机读) + 仅我的消息过滤
        PCSwitchRow({
          label: this.rs('export_format_html', '导出为 HTML'),
          desc: this.rs('export_format_html_desc', '生成自包含网页, 可在浏览器中直接打开'),
          isOn: this.exportHtml,
          onChange: (v: boolean) => { this.exportHtml = v; }
        })
        PCSwitchRow({
          label: this.rs('export_my_only', '仅我的消息'),
          desc: this.rs('export_my_only_desc', '只导出自己发送的消息'),
          isOn: this.exportMyOnly,
          onChange: (v: boolean) => { this.exportMyOnly = v; }
        })
      }
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
    .padding(20)
    .backgroundColor($r('app.color.pc_header'))
    .borderRadius(10)
    .margin({ top: 8 })

    // 进度 / 结果
    Column() {
      if (this.exportStatus === 'idle') {
        Text(this.rs('export_not_started', '未开始'))
          .fontSize(14)
          .fontColor($r('app.color.pc_text'))
        Text(this.rs('export_desc_cancel', '点击下方按钮开始导出。导出期间可随时取消, 取消后保留已导出部分。'))
          .fontSize(11)
          .fontColor($r('app.color.pc_text_hint'))
          .width('100%')
          .margin({ top: 6 })
        Row() {
          this.ExportActionButton(this.rs('export_start_btn', '开始导出'), $r('app.color.pc_accent'), () => { this.startExport(); })
        }
        .width('100%')
        .justifyContent(FlexAlign.End)
        .margin({ top: 14 })
      } else if (this.exportStatus === 'running') {
        Text(this.exportPhaseText())
          .fontSize(13)
          .fontColor($r('app.color.pc_text'))
          .width('100%')
        Progress({ value: this.exportProgressPercent(), total: 100, type: ProgressType.Linear })
          .width('100%')
          .height(4)
          .color($r('app.color.pc_accent'))
          .backgroundColor($r('app.color.pc_divider'))
          .margin({ top: 10 })
        // R27-FIX-L11a: 还原 R25 批量替换事故损坏行 (变量名被工具污染 → 恢复正常拼接)
        Text(this.rs('export_exported_prefix', '已导出 ') + this.exportTotalMessages.toString() +
          this.rs('history_msg_count_suffix', '条消息'))
          .fontSize(12)
          .fontColor($r('app.color.pc_text_secondary'))
          .width('100%')
          .margin({ top: 8 })
        // R35 FIX-A10: 媒体导出进度 (开关开启时显示; mediaTotal 为已发现媒体数, 随分页递增)
        if (this.exportMedia && this.exportMediaTotal > 0) {
          Text(this.rs('export_media_progress_tpl', '媒体 %1$d/%2$d', this.exportMediaDone, this.exportMediaTotal))
            .fontSize(12)
            .fontColor($r('app.color.pc_text_secondary'))
            .width('100%')
            .margin({ top: 4 })
        }
        Row() {
          this.ExportActionButton(this.rs('export_cancel_btn', '取消导出'), $r('app.color.pc_red'), () => { this.cancelExport(); })
        }
        .width('100%')
        .justifyContent(FlexAlign.End)
        .margin({ top: 14 })
      } else if (this.exportStatus === 'done') {
        Text(this.rs('export_done', '导出完成'))
          .fontSize(14)
          .fontColor($r('app.color.pc_text'))
        Text(this.exportChatCount.toString() + this.rs('export_chats_suffix', ' 个会话 · ') + this.exportMessageCount.toString() +
          this.rs('export_msgs_suffix', ' 条消息 · 用时 ') + this.exportDurationText())
          .fontSize(12)
          .fontColor($r('app.color.pc_text_secondary'))
          .width('100%')
          .margin({ top: 6 })
        // R35 FIX-A10: 媒体文件统计 (仅开启过媒体导出时显示)
        if (this.exportMedia || this.exportMediaCount > 0) {
          Text(this.exportMediaStatsLine())
            .fontSize(12)
            .fontColor($r('app.color.pc_text_secondary'))
            .width('100%')
            .margin({ top: 4 })
        }
        // R49 F55: 完成态产物路径 — 有 zip 显示 zip (JSON + media/ 一体), 否则显示 JSON
        Text(this.exportZipPath.length > 0 ? this.exportZipPath : this.exportPath)
          .fontSize(11)
          .fontColor($r('app.color.pc_text_hint'))
          .width('100%')
          .maxLines(3)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .margin({ top: 8 })
        Row({ space: 8 }) {
          this.ExportActionButton(this.rs('export_restart_btn', '重新导出'), $r('app.color.pc_accent'), () => { this.startExport(); })
          this.ExportActionButton(this.rs('export_share_btn', '分享文件'), $r('app.color.pc_accent'), () => { this.shareExport(); })
        }
        .width('100%')
        .justifyContent(FlexAlign.End)
        .margin({ top: 14 })
      } else {
        // error / cancelled
        Text(this.exportStatus === 'cancelled' ? this.rs('export_cancelled', '导出已取消') : this.rs('export_failed', '导出失败'))
          .fontSize(14)
          .fontColor(this.exportStatus === 'cancelled' ? $r('app.color.pc_text') : $r('app.color.pc_red'))
        if (this.exportError.length > 0) {
          Text(this.exportError)
            .fontSize(12)
            .fontColor($r('app.color.pc_red'))
            .width('100%')
            .margin({ top: 6 })
        }
        Text(this.rs('export_partial_kept', '已保留部分导出文件'))
          .fontSize(11)
          .fontColor($r('app.color.pc_text_hint'))
          .width('100%')
          .margin({ top: 6 })
        Text(this.exportPath)
          .fontSize(11)
          .fontColor($r('app.color.pc_text_hint'))
          .width('100%')
          .maxLines(3)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .margin({ top: 6 })
        Row() {
          this.ExportActionButton(this.rs('export_restart_btn', '重新导出'), $r('app.color.pc_accent'), () => { this.startExport(); })
        }
        .width('100%')
        .justifyContent(FlexAlign.End)
        .margin({ top: 14 })
      }
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
    .padding(20)
    .backgroundColor($r('app.color.pc_header'))
    .borderRadius(10)
    .margin({ top: 8 })
  }

  private exportDurationText(): string {
    if (this.exportDurationMs <= 0) return '';
    const secs: number = Math.round(this.exportDurationMs / 1000);
    if (secs < 60) return secs.toString() + this.rs('unit_sec', ' 秒');
    const mins: number = Math.floor(secs / 60);
    const rem: number = secs % 60;
    return mins.toString() + this.rs('export_minutes_suffix', ' 分 ') + rem.toString() + this.rs('unit_sec', ' 秒');
  }

  /** R35 FIX-A10: 导出完成媒体统计行 (跳过数 >0 时追加) — @Builder 内不可写语句, 收敛为方法 */
  private exportMediaStatsLine(): string {
    let line: string = this.rs('export_media_stats_tpl', '媒体文件 %1$d 个', this.exportMediaCount);
    if (this.exportMediaSkipped > 0) {
      line += this.rs('export_media_skipped_tpl', '（跳过 %1$d 个）', this.exportMediaSkipped);
    }
    return line;
  }

  build() {
    Stack() {
      PCPageShell({
        mode: 'back',
        title: this.rs('advanced_settings', '高级设置'),
        onBack: () => { this.onClose(); }
      }) {
        // ===== 连接区 =====
        this.SectionHeader(this.rs('advanced_connection', '连接'))
        // 已替换 SYM_LINK (代理设置; globe 无等价物, link 近似)
        PCRow({ icon: SYM_LINK, label: this.rs('proxy_settings', '代理设置'), chevron: true, onRowClick: () => { this.currentPage = 'proxy'; } })
        Divider().color($r('app.color.pc_divider'))

        // ===== 数据与存储 =====
        this.SectionHeader(this.rs('advanced_data_storage', '数据与存储'))
        PCRow({ icon: SYM_STORAGE, label: $r('app.string.settings_data'), chevron: true, onRowClick: () => { this.currentPage = 'dataStorage'; } })
        Divider().color($r('app.color.pc_divider'))
        PCRow({ icon: SYM_DOWNLOAD2, label: this.rs('downloads', '下载管理'), chevron: true, onRowClick: () => { this.currentPage = 'downloads'; } })
        Divider().color($r('app.color.pc_divider'))
        // 导出入口 (FIX-40 MVP): tdesktop 13.1 树中归属「数据和存储」节点, 收敛进本分区 —
        // 原独立「导出」分区与行文案重复 (38-entry-pc-settings.md:141); 行文案用全称区分上下行
        PCRow({ icon: SYM_DOC, label: this.rs('export_title', '数据导出'), chevron: true, onRowClick: () => { this.currentPage = 'export'; } })
        Divider().color($r('app.color.pc_divider'))

        // ===== 关于 =====
        this.SectionHeader(this.rs('settings_about', '关于'))
        PCRow({ icon: SYM_INFO, label: $r('app.string.settings_about'), chevron: true, onRowClick: () => { this.currentPage = 'about'; } })
        Divider().color($r('app.color.pc_divider'))

        // ===== 归档 =====
        this.SectionHeader(this.rs('archive', '归档'))
        PCSwitchRow({ label: this.rs('advanced_unknown_archive_mute', '未知用户的新会话归档并静音'), desc: this.rs('advanced_unknown_archive_mute_desc', '来自未知用户的新会话自动归档并静音'), isOn: this.archiveAndMuteNew, onChange: (v: boolean) => { this.toggleArchive(0, v); } })
        Divider().color($r('app.color.pc_divider'))
        PCSwitchRow({ label: this.rs('advanced_keep_unmuted_archived', '保留已归档的未静音会话'), desc: this.rs('advanced_keep_unmuted_archived_desc', '已归档会话解除静音后仍留在归档'), isOn: this.keepUnmutedArchived, onChange: (v: boolean) => { this.toggleArchive(1, v); } })
        Divider().color($r('app.color.pc_divider'))
        PCSwitchRow({ label: this.rs('advanced_keep_folder_archived', '保留已归档的文件夹会话'), desc: this.rs('advanced_keep_folder_archived_desc', '已归档会话加入文件夹后仍留在归档'), isOn: this.keepFoldersArchived, onChange: (v: boolean) => { this.toggleArchive(2, v); } })

        // ===== 性能区 (只读说明行) =====
        this.SectionHeader(this.rs('advanced_performance', '性能'))
        PCRow({
          icon: SYM_BOLT,
          label: this.rs('advanced_auto_optimize', '自动优化'),
          desc: this.rs('advanced_auto_optimize_desc', '图片降采样与动画渲染由系统自动管理。'),
          value: this.rs('advanced_enabled', '已启用'),
          clickable: false
        })
      }

      // ===== 子面板覆盖层: 单一路由状态, 一次渲染 =====
      if (this.currentPage !== '') {
        PCOverlay({
          onClose: () => { this.currentPage = ''; }
        }) {
          if (this.currentPage === 'proxy') {
            ProxySettingsPanel({ onClose: () => { this.currentPage = ''; } })
          } else if (this.currentPage === 'dataStorage') {
            DataStoragePanel({ onClose: () => { this.currentPage = ''; } })
          } else if (this.currentPage === 'downloads') {
            DownloadsPanel({ onClose: () => { this.currentPage = ''; } })
          } else if (this.currentPage === 'about') {
            AboutPanel({ onClose: () => { this.currentPage = ''; } })
          } else if (this.currentPage === 'export') {
            PCPageShell({ mode: 'back', title: this.rs('export_title', '导出 Telegram 数据'), onBack: () => { this.currentPage = ''; } }) {
              this.ExportPanelContent()
            }
          }
        }
      }
    }
    .width('100%')
    .height('100%')
  }
}
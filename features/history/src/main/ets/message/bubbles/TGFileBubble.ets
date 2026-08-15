// R64-2a: 自 ui/panels/TGFileBubble.ets 迁入 (纯移动)
/**
 * 文件消息气泡 (📎 文件名 + 大小/类型 + 打开/保存)。
 * 从 MediaBubble 文件分支抽出, 自持"先下载再保存"流程。
 * 下载状态机: 未下载/下载中 (进度环+百分比+取消) / 失败 (无法下载文件+重试) / 已下载。
 * props: msg (文件消息), selectMode (多选模式), onOpenDocument (『打开』内置查看回调, 父级路由查看器文档预览)。
 * 『打开』按钮 → 打开菜单: 『打开』(系统应用优先, 失败回退内置查看) / 『用系统应用打开』(强制系统应用) /
 * 『保存到文件』/ 『取消』; 危险扩展名任一打开路径先弹红色确认框。
 * 生命周期: aboutToAppear/aboutToReuse 刷新状态并递增 loadSeq (防旧下载回调覆写新消息状态);
 * aboutToRecycle/aboutToDisappear 退订下载进度监听 (防复用池泄漏)。
 * 长按气泡: 气泡级『另存为』菜单 (行级统一菜单 MessageMenu 无文件专属动作;
 * 手势 build 内联构造, 见 build 内 .gesture(LongPressGesture(...)) 注释)。
 */
import { TGMessage, createDefaultMessage, formatFileSize, rs } from '@tgoh/core';
import { MediaStore, DownloadError, DownloadErrorCode } from '@tgoh/core';
import { FileSaver } from '@tgoh/core';
import { SYM_PAPERCLIP, SYM_DOWNLOAD2, SYM_DOC, SYM_DESKTOP } from '@tgoh/uicomponents';
import { showConfirmDialog } from '@tgoh/uicomponents';

/** 危险扩展名 (可执行/脚本/安装包: tdesktop kExecutable 高频项 + apk 安装包):
 *  任一『打开』路径先弹确认框, 红字『仍要打开』; 无扩展名不拦截 (R5-12 补充 js/jar/dll/sh/py 等) */
const DANGEROUS_FILE_EXTS: string[] = ['apk', 'bat', 'cmd', 'com', 'cpl', 'dll', 'exe', 'gadget', 'hta', 'inf', 'ins', 'inx', 'isu', 'jar', 'job', 'js', 'jse', 'lnk', 'msc', 'msi', 'msp', 'mst', 'paf', 'pif', 'ps1', 'ps2', 'py', 'reg', 'rgs', 'scr', 'sct', 'sh', 'shb', 'shs', 'u3p', 'url', 'vb', 'vbe', 'vbs', 'vxd', 'wsc', 'wsf', 'wsh'];

@ReusableV2
@ComponentV2
export struct TGFileBubble {

  @Param msg: TGMessage = createDefaultMessage(0, '', false);
  /** 多选模式: 内容点击让位给行 onClick 切换选中 */
  @Param selectMode: boolean = false;
  /** 文件消息『打开』→ 查看器文档预览 (父级负责找本地路径并传 docName/docSize) */
  @Param onOpenDocument: () => void = () => {};
  /** 本地下载路径 (打开/保存前按需下载) */
  @Local mediaPath: string = '';
  /** 文件状态机 (进度/取消/失败): 0=未下载 1=下载中 2=失败 3=已下载 */
  @Local fileStatus: number = 0;
  /** 下载进度百分比 (0-100, fileStatus=1 时进度环/文本展示) */
  @Local progress: number = 0;
  /** 保存中 (下载 + 复制到下载目录; 『保存』按钮 LoadingProgress 替代文字并禁连点) */
  @Local saving: boolean = false;
  /** 长按『另存为』菜单显隐 (bindContextMenu isShown 受控; onDisappear/生命周期复位) */
  @Local fileMenuShown: boolean = false;
  /** 『打开』菜单显隐 (『打开』按钮点击置位; bindContextMenu isShown 受控, 同 fileMenuShown 生命周期复位) */
  @Local openMenuShown: boolean = false;
  /** 复用过期守卫, 防止旧下载回调覆写新消息状态 */
  private loadSeq: number = 0;
  /** 下载进度监听退订函数 (生命周期守卫: aboutToRecycle/aboutToDisappear 必须调用, 防复用池泄漏) */
  private unsubProgress: (() => void) | undefined = undefined;

  aboutToAppear(): void {
    this.refreshForMsg();
  }

  /** 复用钩子: 父行 @Reusable 复用时 aboutToAppear 不再触发, 必须按新 msg 重置全部状态 */
  aboutToReuse(): void {
    this.refreshForMsg();
  }

  /** 入缓存池/销毁: 退订下载进度监听 (防复用池泄漏) */
  aboutToRecycle(): void {
    this.fileMenuShown = false;   // 入池: 关闭可能残留的长按菜单 (菜单 overlay 随实例销毁)
    this.openMenuShown = false;   // 入池: 关闭可能残留的『打开』菜单
    this.unsubscribeProgress();
  }

  aboutToDisappear(): void {
    this.fileMenuShown = false;   // 卸载: 关闭可能残留的长按菜单
    this.openMenuShown = false;   // 卸载: 关闭可能残留的『打开』菜单
    this.unsubscribeProgress();
  }

  /** 按当前 msg 重置交互态 (aboutToAppear/aboutToReuse 共用) */
  private refreshForMsg(): void {
    this.loadSeq++;
    this.mediaPath = '';
    this.fileStatus = 0;
    this.progress = 0;
    this.saving = false;
    this.fileMenuShown = false;   // 复用重置: 关闭可能残留的长按菜单
    this.openMenuShown = false;   // 复用重置: 关闭可能残留的『打开』菜单
    this.unsubscribeProgress();   // 复用重置时清旧下载进度订阅
  }

  /** 退订下载进度监听 (幂等; 下载链 finally 只退订本链订阅, 见 fetchLocalFile) */
  private unsubscribeProgress(): void {
    if (this.unsubProgress !== undefined) {
      this.unsubProgress();
      this.unsubProgress = undefined;
    }
  }

  /**
   * 下载到本地 (『保存』/『重试』共用): 进度环 + 取消/失败状态机。
   * - 订阅 MediaStore.onDownloadProgress (下载进度事件驱动, 首帧立即回推当前值)
   * - 成功 → fileStatus=3 (已下载); 用户取消 → fileStatus=0 (回未下载, TDLib 留缓存可续传);
   *   其他错误 → fileStatus=2 (失败, UI 显示重试)
   * - useRetry=true 走 MediaStore.retry (重置失败任务记录后重新下载)
   * 返回本地路径; 取消/失败返回空串 (状态已回写 fileStatus)。
   */
  private async fetchLocalFile(useRetry: boolean = false): Promise<string> {
    const ref = this.msg.mediaFileRef;
    if (!ref || ref.tdFileId <= 0) return '';   // 无 TDLib 文件引用: 无可下载内容
    const seq = this.loadSeq;   // 复用过期守卫
    const store = MediaStore.getInstance();
    this.fileStatus = 1;
    this.progress = 0;
    // 订阅下载进度; 本链 finally 只退订本链订阅 (实例字段由生命周期/复用重置统一清, 防旧链误删新链订阅)
    this.unsubscribeProgress();
    const localUnsub = store.onDownloadProgress(ref.tdFileId, (d: number, s: number) => {
      if (seq !== this.loadSeq) return;   // 复用过期: 旧下载进度不覆写新消息状态
      this.progress = s > 0 ? Math.min(100, Math.floor((d * 100) / s)) : 0;
    });
    this.unsubProgress = localUnsub;
    try {
      const p = useRetry ? await store.retry(ref.tdFileId) : await store.download(ref.tdFileId, 16);   // 显式等待: 用户点击下载
      if (seq === this.loadSeq && p.length > 0) {
        this.fileStatus = 3;   // 已下载
      }
      return p;
    } catch (e) {
      if (seq !== this.loadSeq) return '';   // 复用过期: 旧下载失败不覆写新消息状态
      const err = e as DownloadError;
      if (err !== undefined && err !== null && err.code === DownloadErrorCode.Cancelled) {
        // 用户主动取消 (MediaStore ERR_CANCELLED): 静默回未下载态, 不弹失败提示
        this.fileStatus = 0;
      } else {
        // 下载失败/超时/不可下载/切号 (ERR_FAILED/ERR_TIMEOUT/ERR_INVALID/ERR_SWITCHED): 失败态
        this.fileStatus = 2;
        this.getUIContext().getPromptAction().showToast({ message: rs('file_download_failed', '文件下载失败') });
      }
      return '';
    } finally {
      localUnsub();   // 退订本链 (幂等: 生命周期已退订时无副作用)
    }
  }

  /** 下载中取消: 通知 MediaStore 取消 (在途承诺落定后 fetchLocalFile 收到『已取消』回未下载态) */
  private cancelDownload(): void {
    const ref = this.msg.mediaFileRef;
    if (!ref || ref.tdFileId <= 0) return;
    MediaStore.getInstance().cancel(ref.tdFileId);
  }

  /** 失败重试: 重新走下载流程 (MediaStore.retry 重置失败记录; 成功后仅落盘本地, 保存由用户再触发) */
  private async retryDownload(): Promise<void> {
    if (this.selectMode) return;   // 多选模式: 重试让位给切换选中
    if (this.saving) return;       // 防连点
    this.saving = true;
    const seq = this.loadSeq;
    try {
      const p = await this.fetchLocalFile(true);
      if (seq === this.loadSeq && p.length > 0) {
        this.mediaPath = p;
      }
    } finally {
      if (seq === this.loadSeq) {
        this.saving = false;
      }
    }
  }

  /** 保存文件 (v5 契约 4.4): 未下载先下载 (TDLib, 下载中显示进度+取消), 再静默复制到
   *  Download/org.tgoh.app/ (FileSaver.saveToDownloads, DOWNLOAD 模式免界面);
   *  toast 由 FileSaver 带真实子目录。『保存/保存到文件』走这里。 */
  private async saveDocument(): Promise<void> {
    if (this.selectMode) return;   // 多选模式: 保存让位给切换选中
    if (this.saving) return;       // 保存中 (下载/复制): 禁连点
    this.saving = true;
    const seq = this.loadSeq;   // 复用过期守卫
    try {
      if (this.mediaPath.length === 0) {
        const p = await this.fetchLocalFile();
        if (seq !== this.loadSeq) return;   // 复用过期: 旧下载不覆写新消息状态
        if (p.length === 0) return;   // 取消/失败: fetchLocalFile 已回写 fileStatus (取消=0/失败=2)
        this.mediaPath = p;
      }
      if (seq !== this.loadSeq) return;   // 复用过期: 下载期间可能被复用
      try {
        const saved = await FileSaver.saveToDownloads(this.mediaPath, this.msg.mediaFileName);
        if (seq !== this.loadSeq) return;
        if (saved.length > 0) {
          // R7-08: FileSaver 内部已弹『已保存到 …』toast, 此处不再重复提示 (对齐 ViewerDocPreview 惯例)
        }
      } catch (e) {
        if (seq === this.loadSeq) {
          this.getUIContext().getPromptAction().showToast({ message: rs('save_failed_short', '保存失败') });
        }
      }
    } catch (e) {
      // 兜底 (fetchLocalFile 内部已消化下载异常, 理论不可达)
      if (seq === this.loadSeq) {
        this.fileStatus = 2;
        this.getUIContext().getPromptAction().showToast({ message: rs('file_download_failed', '文件下载失败') });
      }
    } finally {
      if (seq === this.loadSeq) {
        this.saving = false;
      }
    }
  }

  /** v5 契约 4.4 (坑 #83): 另存为 — 未下载先下载, 再走 FileSaver.saveAsWithPicker
   *  (默认 DocumentViewPicker.save() 弹系统保存框, 用户自选位置; 与『保存』的
   *  DOWNLOAD 静默模式区分 — 不要混成同一个按钮) */
  private async saveDocumentAs(): Promise<void> {
    if (this.selectMode) return;
    if (this.saving) return;
    this.saving = true;
    const seq = this.loadSeq;
    try {
      if (this.mediaPath.length === 0) {
        const p = await this.fetchLocalFile();
        if (seq !== this.loadSeq) return;
        if (p.length === 0) return;
        this.mediaPath = p;
      }
      if (seq !== this.loadSeq) return;
      try {
        await FileSaver.saveAsWithPicker(this.mediaPath, this.msg.mediaFileName);
      } catch (e) {
        if (seq === this.loadSeq) {
          this.getUIContext().getPromptAction().showToast({ message: rs('save_failed_short', '保存失败') });
        }
      }
    } catch (e) {
      if (seq === this.loadSeq) {
        this.fileStatus = 2;
        this.getUIContext().getPromptAction().showToast({ message: rs('file_download_failed', '文件下载失败') });
      }
    } finally {
      if (seq === this.loadSeq) {
        this.saving = false;
      }
    }
  }

  /** 打开前二次确认 (危险扩展名): 弹确认框, 红字『仍要打开』; 确认/非危险返回 true */
  private async confirmDangerousOpen(): Promise<boolean> {
    if (!this.isDangerousExt()) return true;
    const ok: boolean = await showConfirmDialog(this.getUIContext(), {
      title: rs('file_open', '打开文件'),
      message: rs('file_danger_prefix', '该文件（') + this.msg.mediaFileName + rs('file_danger_suffix', '）可能是可执行或脚本文件，打开可能对设备造成安全风险。'),
      confirmText: rs('file_open_anyway', '仍要打开'),
      danger: true,
    });
    return ok;
  }

  /** 确保本地已下载 (打开类动作共用): 未下载先走 fetchLocalFile; 返回本地路径 (取消/失败返回空串) */
  private async ensureLocalFile(): Promise<string> {
    if (this.mediaPath.length > 0) return this.mediaPath;
    return this.fetchLocalFile();
  }

  /** 菜单『打开』: 危险确认 → 按需下载 → 优先系统应用 (viewData), 无应用可开回退内置查看器 */
  private async openWithSystemFirst(): Promise<void> {
    if (this.selectMode || this.saving) return;   // 多选让位 / 下载中防并发
    const seq = this.loadSeq;   // 复用过期守卫: 确认框 await 期间行可能被复用
    if (!(await this.confirmDangerousOpen())) return;
    if (seq !== this.loadSeq) return;   // 复用过期: 确认期间已绑定新消息, 放弃旧链
    this.saving = true;   // 复用 busy 标志: 下载期间显示进度且防连点
    try {
      const p = await this.ensureLocalFile();
      if (seq !== this.loadSeq || p.length === 0) return;   // 取消/失败: fetchLocalFile 已回写 fileStatus
      this.mediaPath = p;
      const ok: boolean = await FileSaver.openWithSystem(p, this.msg.mediaMimeType);
      if (seq !== this.loadSeq) return;
      if (!ok) {
        // 无系统应用可打开 → 回退内置查看器 (本地已就绪, 父级 getLocalPath 直开不重复下载)
        this.onOpenDocument();
      }
    } finally {
      if (seq === this.loadSeq) {
        this.saving = false;
      }
    }
  }

  /** 菜单『用系统应用打开』: 危险确认 → 按需下载 → 强制系统应用 (无内置回退, 失败 toast) */
  private async openWithSystemOnly(): Promise<void> {
    if (this.selectMode || this.saving) return;
    const seq = this.loadSeq;   // 复用过期守卫: 确认框 await 期间行可能被复用
    if (!(await this.confirmDangerousOpen())) return;
    if (seq !== this.loadSeq) return;   // 复用过期: 确认期间已绑定新消息, 放弃旧链
    this.saving = true;
    try {
      const p = await this.ensureLocalFile();
      if (seq !== this.loadSeq || p.length === 0) return;
      this.mediaPath = p;
      const ok: boolean = await FileSaver.openWithSystem(p, this.msg.mediaMimeType);
      if (seq !== this.loadSeq) return;
      if (!ok) {
        this.getUIContext().getPromptAction().showToast({ message: rs('file_no_app', '没有找到可打开该文件的应用') });
      }
    } finally {
      if (seq === this.loadSeq) {
        this.saving = false;
      }
    }
  }

  /** 危险扩展名判定 (exe/bat/scr 等可执行/脚本文件) */
  private isDangerousExt(): boolean {
    const name = this.msg.mediaFileName;
    const dot = name.lastIndexOf('.');
    if (dot <= 0 || dot === name.length - 1) return false;   // 无扩展名/空扩展名不拦截
    return DANGEROUS_FILE_EXTS.indexOf(name.substring(dot + 1).toLowerCase()) >= 0;
  }

  /** R63 N-4: 扩展名徽标文案 (大写; >5 字符的超长扩展名不渲染徽标回退纸夹, 防 26×26 格溢出) */
  private fileExtBadge(): string {
    const name = this.msg.mediaFileName;
    const dot = name.lastIndexOf('.');
    if (dot <= 0 || dot === name.length - 1) return '';
    const ext = name.substring(dot + 1).toUpperCase();
    if (ext.length === 0 || ext.length > 5) return '';
    return ext;
  }

  /** R63 N-4: 扩展名徽标配色 (tdesktop 同款按类型色块; 未知类型中性灰蓝) */
  private fileExtBadgeColor(): string {
    const ext = this.fileExtBadge();
    if (ext === 'PDF') return '#E5534B';
    if (ext === 'ZIP' || ext === 'RAR' || ext === '7Z' || ext === 'TAR' || ext === 'GZ') return '#E5A53B';
    if (ext === 'MP3' || ext === 'FLAC' || ext === 'WAV' || ext === 'OGG' || ext === 'M4A') return '#8E5AD8';
    if (ext === 'MP4' || ext === 'MKV' || ext === 'MOV' || ext === 'AVI' || ext === 'WEBM') return '#3B7DE5';
    if (ext === 'APK') return '#4CAF50';
    if (ext === 'DOC' || ext === 'DOCX') return '#2B6CB0';
    if (ext === 'XLS' || ext === 'XLSX' || ext === 'CSV') return '#2E9E4F';
    if (ext === 'PPT' || ext === 'PPTX') return '#D9662E';
    if (ext === 'TXT' || ext === 'MD') return '#7A8899';
    return '#6B7B8D';
  }

  /** 长按文件气泡菜单: 『另存为』— v5 契约 4.4 (坑 #83): 必须走系统保存框
   *  (saveAsWithPicker), 与『保存』的 DOWNLOAD 静默区分开 (用户自选位置) */
  @Builder
  fileCtxMenu() {
    Menu() {
      MenuItem({ content: rs('file_save_as', '另存为'), startIcon: SYM_DOWNLOAD2 })
        .onClick(() => { this.saveDocumentAs(); })
    }
  }

  /** 『打开』菜单 (『打开』按钮点击弹出, 对齐 tdesktop 文件右键菜单):
   *  『打开』系统应用优先/失败回退内置查看; 『用系统应用打开』强制系统应用;
   *  『保存到文件』与『保存』按钮同链路; 『取消』仅收菜单 (MenuItem 点击自动收起)。
   *  危险扩展名由各打开动作内部 confirmDangerousOpen 拦截。 */
  @Builder
  openMenu() {
    Menu() {
      MenuItem({ content: rs('open_btn', '打开'), startIcon: SYM_DOC })
        .onClick(() => {
          if (this.selectMode) return;   // 多选模式: 打开让位给切换选中
          this.openWithSystemFirst();
        })
      MenuItem({ content: rs('file_open_system', '用系统应用打开'), startIcon: SYM_DESKTOP })
        .onClick(() => {
          if (this.selectMode) return;
          this.openWithSystemOnly();
        })
      MenuItem({ content: rs('file_save_to', '保存到文件'), startIcon: SYM_DOWNLOAD2 })
        .onClick(() => {
          if (this.selectMode) return;
          this.saveDocument();
        })
      MenuItem({ content: rs('cancel', '取消') })
        .onClick(() => {})
    }
  }

  build() {
    // ===== 文件 (『打开』→ 打开菜单: 系统应用优先/强制系统/保存, 对齐 tdesktop 文件右键) =====
    Row() {
      // 图标状态机: 下载中 → 进度环, 有扩展名 → R63 N-4 类型色块徽标, 其余 → 纸夹
      if (this.fileStatus === 1) {
        Progress({ value: this.progress, total: 100, type: ProgressType.Ring })
          .width(18)
          .height(18)
          .color($r('app.color.pc_accent'))
          .style({ strokeWidth: 2 })
      } else if (this.fileExtBadge().length > 0) {
        // R63 N-4: 扩展名徽标 (tdesktop 文件气泡色块; 26×26 圆角色块 + 白色扩展名缩写)
        Column() {
          Text(this.fileExtBadge())
            .fontSize(this.fileExtBadge().length > 3 ? 7 : 8)
            .fontWeight(FontWeight.Bold)
            .fontColor(Color.White)
            .maxLines(1)
        }
        .width(26)
        .height(26)
        .borderRadius(6)
        .backgroundColor(this.fileExtBadgeColor())
        .justifyContent(FlexAlign.Center)
        .alignItems(HorizontalAlign.Center)
      } else {
        // pc_text_secondary 同附件按钮纸夹 (SymbolGlyph 缺省黑色, 深色气泡下不可见)
        SymbolGlyph(SYM_PAPERCLIP).fontSize(18).fontColor([$r('app.color.pc_text_secondary')])
      }
      Column() {
        Text(this.msg.mediaFileName.length > 0 ? this.msg.mediaFileName : rs('placeholder_file', '[文件]'))
          .fontSize(13)
          .fontColor($r('app.color.pc_text'))
          .maxLines(1)
          // 长文件名省略号截断 + 限宽, 防文字撑出气泡/压到右侧操作按钮 (用户反馈文件显示超界)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        // 状态文本行: 下载中→百分比 / 失败→无法下载文件 / 其余→大小或类型
        if (this.fileStatus === 1) {
          Text(this.progress + '%')
            .fontSize(11)
            .fontColor($r('app.color.pc_accent'))
        } else if (this.fileStatus === 2) {
          Text(rs('file_dl_failed', '无法下载文件'))
            .fontSize(11)
            .fontColor($r('app.color.pc_red'))
        } else {
          Text(this.msg.mediaSize > 0 ? formatFileSize(this.msg.mediaSize) : this.msg.mediaMimeType)
            .fontSize(11)
            .fontColor($r('app.color.pc_text_hint'))
            // MIME 兜底文案可能超长: 单行省略, 与文件名行一致防气泡被撑高/文本溢出
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
      }
      .layoutWeight(1)
      .margin({ left: 8 })
      .alignItems(HorizontalAlign.Start)

      Text(rs('open_btn', '打开'))
        .fontSize(12)
        .fontColor($r('app.color.pc_accent'))
        .padding({ left: 8, right: 8, top: 4, bottom: 4 })
        .borderRadius(8)
        .onClick(() => {
          if (this.selectMode) return;   // 多选模式: 打开让位给切换选中
          if (this.saving) return;       // 下载/保存/打开中: 禁弹菜单 (菜单项动作均被 saving 守卫挡)
          this.openMenuShown = true;
        })
        // 『打开』菜单 (isShown 受控: 按钮点击置位; 点外关闭/消失经 onDisappear 复位)
        .bindContextMenu(this.openMenuShown, this.openMenu, {
          onDisappear: () => { this.openMenuShown = false; }
        })

      // 右侧按钮状态机: 下载中→取消 / 失败→重试 / 保存中→LoadingProgress / 其余→保存
      if (this.fileStatus === 1) {
        Text(rs('cancel', '取消'))
          .fontSize(12)
          .fontColor($r('app.color.pc_text_hint'))
          .padding({ left: 8, right: 8, top: 4, bottom: 4 })
          .borderRadius(8)
          .onClick(() => {
            if (this.selectMode) return;   // 多选模式: 取消让位给切换选中
            this.cancelDownload();
          })
      } else if (this.fileStatus === 2) {
        Text(rs('export_retry', '重试'))
          .fontSize(12)
          .fontColor($r('app.color.pc_red'))
          .padding({ left: 8, right: 8, top: 4, bottom: 4 })
          .borderRadius(8)
          .onClick(() => {
            if (this.selectMode) return;   // 多选模式: 重试让位给切换选中
            this.retryDownload();
          })
      } else if (this.saving) {
        // 保存中: LoadingProgress 替代文字并禁点击 (防连点)
        LoadingProgress()
          .width(14)
          .height(14)
          .color($r('app.color.pc_accent'))
          .padding({ left: 8, right: 8, top: 4, bottom: 4 })
      } else {
        Text(rs('contact_save', '保存'))
          .fontSize(12)
          .fontColor($r('app.color.pc_accent'))
          .padding({ left: 8, right: 8, top: 4, bottom: 4 })
          .borderRadius(8)
          .onClick(() => {
            if (this.selectMode) return;   // 多选模式: 保存让位给切换选中
            if (this.saving) return;       // 保存中: 禁连点
            this.saveDocument();
          })
      }
    }
    .width('100%')
    // 长按『另存为』菜单 (isShown 受控: 气泡长按手势置位; 点外关闭/消失经 onDisappear 复位)
    .bindContextMenu(this.fileMenuShown, this.fileCtxMenu, {
      onDisappear: () => { this.fileMenuShown = false; }
    })
    // 长按『另存为』菜单手势 (build 内联: 生命周期回调中构造手势对象返回 undefined 会闪退,
    // @Reusable 复用路径下字段初始化器不重跑, 手势必须内联在 build 中;
    // 300ms 短于行级统一菜单 400ms: 同型手势子级优先 + 先识别 → 长按气泡弹文件菜单而非行级菜单)
    .gesture(LongPressGesture({ repeat: false, duration: 300 })
      .onAction(() => {
        if (this.selectMode) return;   // 多选模式: 长按让位给行 onClick 切换选中
        if (this.saving) return;       // 保存/下载中: 不弹菜单 (saveDocument 内亦有防重入)
        this.fileMenuShown = true;
      }))
  }
}

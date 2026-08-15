import { FileSaver, formatFileSize, rs, WantHost } from '@tgoh/core';
import {
  SYM_BOOK, SYM_DOC, SYM_DOC_TEXT, SYM_DOWNLOAD2, SYM_FILM, SYM_MUSIC_NOTE, SYM_REFRESH, SYM_STORAGE, SYM_TRASH
} from '../common/PCSymbols';

/**
 * 文档预览区 (从 MediaViewer.ets 移出, 单一职责)
 * 类型图标 + 文件名/大小 + 底部操作条
 * - 打开 (PDF → 系统查看器 startAbility) / 下载 / 另存为… 组件内自处理
 * - 转发 / 删除 依赖消息上下文 (chatId/messageId 在父组件), 经回调上抛
 *
 * - path: 本地文件路径 (未就绪时下载/另存为 toast 提示)
 * - docName/docSize/docMime: 消息媒体信息 (调用方传入, 缺省用路径末段)
 */
@ComponentV2
export struct ViewerDocPreview {

  @Param path: string = '';
  @Param docName: string = '';
  @Param docSize: number = 0;
  /** 文档 MIME (@Param 单向同步父组件; @Monitor 变化即切换文档 → 缩放复位) */
  @Param docMime: string = '';
  /** 文档缩放复位信号 (父组件 Ctrl+0 自增; @Monitor 变化 → 缩放归 100。O-05 回归修复:
   *  原 .key 重建方案无效 — key 为测试用组件标识, 值变化不触发销毁重建; 改 @Param @Monitor 同款机制) */
  @Param docResetTick: number = 0;
  /** 转发 (父组件需 chatId/messageId 上下文) */
  @Param onForward: () => void = () => {};
  /** 删除 (父组件 confirmDelete 对话框) */
  @Param onDelete: () => void = () => {};

  /** 文档预览缩放百分比 (加减按钮 50%-300%, 默认 100; 作用于中央内容区 scale) */
  @Local docZoomPct: number = 100;
  /** 文档内容旋转角度 (旋转按钮 90° 步进: 0/90/180/270; 作用于中央内容区 rotate) */
  @Local docRotation: number = 0;

  /** 文档类型图标 (有 sys.symbol 等价物返回 Resource, 否则 emoji 回退)
   *  名称信号优先级: docName (R6/R1 后为 ViewerItem.fileName 原始文件名, MainWindow
   *  docNames 已接 fileName 透传) → 本地路径末段; 两者皆缺 (未下载文档 path='' 且 docName
   *  暂缺) → MIME 兜底归类, 防图标恒为通用 doc。初始项镜像已由 MediaViewer.aboutToAppear
   *  (W9) 从 startIndex 同步, 此兜底仅留作防御 (极端时序 / 未填 fileName 的调用方)。
   *  与 isPdf() 同源同因 (见 isPdf 注释)。 */
  private docIcon(): Resource | string {
    const n = (this.docName.length > 0 ? this.docName : this.path).toLowerCase();
    if (n.endsWith('.pdf')) return SYM_BOOK;
    // 压缩包 (已替换 SYM_STORAGE, 原 📦 无 shippingbox 符号)
    if (n.endsWith('.zip') || n.endsWith('.rar') || n.endsWith('.7z') || n.endsWith('.tar') || n.endsWith('.gz')) return SYM_STORAGE;
    if (n.endsWith('.mp3') || n.endsWith('.ogg') || n.endsWith('.opus') || n.endsWith('.m4a') || n.endsWith('.wav') || n.endsWith('.flac')) return SYM_MUSIC_NOTE;
    if (n.endsWith('.mp4') || n.endsWith('.mkv') || n.endsWith('.mov') || n.endsWith('.webm') || n.endsWith('.avi')) return SYM_FILM;
    if (n.endsWith('.txt') || n.endsWith('.md') || n.endsWith('.doc') || n.endsWith('.docx') || n.endsWith('.rtf')) return SYM_DOC_TEXT;
    // 图标: 📊 表格 无 sys.symbol 等价物 (chart_bar 无效), 保留 emoji
    if (n.endsWith('.xls') || n.endsWith('.xlsx') || n.endsWith('.csv')) return '📊';
    // 图标: 📽 演示 无 sys.symbol 等价物, 保留 emoji
    if (n.endsWith('.ppt') || n.endsWith('.pptx')) return '📽';
    // MIME 兜底 (TDLib document.mime_type 恒随消息下行, 名称缺失时可靠归类)
    const m = this.docMime.toLowerCase();
    if (m === 'application/pdf' || m === 'application/x-pdf') return SYM_BOOK;
    if (m.indexOf('excel') >= 0 || m.indexOf('spreadsheet') >= 0 || m.indexOf('csv') >= 0) return '📊';
    if (m.indexOf('powerpoint') >= 0 || m.indexOf('presentation') >= 0) return '📽';
    if (m.indexOf('word') >= 0 || m.indexOf('rtf') >= 0) return SYM_DOC_TEXT;
    if (m.startsWith('audio/')) return SYM_MUSIC_NOTE;
    if (m.startsWith('video/')) return SYM_FILM;
    if (m.startsWith('text/')) return SYM_DOC_TEXT;
    if (m.indexOf('zip') >= 0 || m.indexOf('compressed') >= 0 || m.indexOf('tar') >= 0 || m.indexOf('gzip') >= 0) return SYM_STORAGE;
    return SYM_DOC;
  }

  /** 文档显示名 (优先 docName — R6/R1 后为 ViewerItem.fileName 原始文件名; 缺省用本地路径末段;
   *  未下载文档 (path='' 且 docName 暂缺) → 通用占位, 防文件名行空白 — 与 docIcon/isPdf
   *  同因兜底: 初始项镜像已由 MediaViewer.aboutToAppear (W9) 同步, 兜底仅防未填 fileName
   *  的调用方 / 极端时序) */
  private displayDocName(): string {
    if (this.docName.length > 0) return this.docName;
    const slash = this.path.lastIndexOf('/');
    if (slash >= 0) return this.path.substring(slash + 1);
    if (this.path.length > 0) return this.path;
    return rs('file', '文件');
  }

  /** 文档副信息行 (大小 · MIME, 两者皆空返回空串; R40 FIX-07: 原 fmtSize 内联已删,
   *  改调公共 formatFileSize — 0 边界 (<=0 不显示) 在调用侧守卫, 与旧语义一致) */
  private docMetaLine(): string {
    const size = this.docSize > 0 ? formatFileSize(this.docSize) : '';
    if (this.docMime.length > 0 && size.length > 0) return size + ' · ' + this.docMime;
    if (size.length > 0) return size;
    return this.docMime;
  }

  /** 文档切换时缩放/旋转复位 (父组件切换文档 → docMime 变化触发; @Monitor 不触发于初始化, 初始恒 100/0;
   *  注: 同 MIME 文档切换不触发 (键控 MIME 非文档身份), 与图片 nav 复位语义近似, 已注释说明) */
  @Monitor('docMime')
  onDocMimeChange(): void {
    this.docZoomPct = 100;
    this.docRotation = 0;
  }

  /** 文档缩放复位 (父组件 Ctrl+0 触发; 仅复位缩放, 旋转保留 — 与图片查看器 Ctrl+0 语义对齐) */
  @Monitor('docResetTick')
  onDocReset(): void {
    this.docZoomPct = 100;
  }

  /** PDF 系统预览: 原 📕 emoji 占位 → startAbility viewData 拉起系统查看器。
   *  R56 M5: 打开失败时明确提示"系统未安装 PDF 查看器" — 鸿蒙普遍无内置 PDF 应用,
   *  startAbility 无匹配应用会 reject, 原 catch 文案"请先下载后查看"误导 (文件已就绪);
   *  区分文案让用户知道是系统缺查看器而非文件未就绪 */
  private isPdf(): boolean {
    // 名称信号: docName (R6/R1 后为 ViewerItem.fileName 原始文件名) → 本地路径末段 (docName 空时路径带 .pdf 亦算 PDF)
    const n = (this.docName.length > 0 ? this.docName : this.path).toLowerCase();
    if (n.endsWith('.pdf')) return true;
    // MIME 兜底: 名称信号缺失 (未下载文档 path='' 且 docName 暂缺) 时按 MIME 判定 (TDLib
    // document.mime_type='application/pdf' 恒随消息下行); 初始项镜像已由 MediaViewer.aboutToAppear
    // (W9) 同步, 此兜底仅留作防御 (未填 fileName 的调用方), 否则 PDF『打开』按钮在查看器内不显示
    const m = this.docMime.toLowerCase();
    return m === 'application/pdf' || m === 'application/x-pdf';
  }

  private async openDoc(): Promise<void> {
    if (!this.isPdf()) return;
    if (this.path.length === 0) {
      this.getUIContext().getPromptAction().showToast({ message: rs('doc_not_ready', '文件尚未就绪，请先下载') });
      return;
    }
    // §3.16/§3.19: 文件打开经 WantHost 单入口 (UI 层禁止直接 startAbility);
    // openFile 内部 fileUri.getUriFromPath 授权 + queryAbilityInfo 判定有无 PDF 查看器
    let ok: boolean = false;
    try {
      ok = await WantHost.getInstance().openFile(this.path, 'application/pdf');
    } catch (e) {
      // WantHost 取上下文失败等同步异常 → 视为打开失败, 走下方 toast 提示
    }
    if (!ok) {
      this.getUIContext().getPromptAction().showToast({ message: rs('doc_pdf_no_viewer', '系统未安装 PDF 查看器，请下载后查看') });
    }
  }

  /** 下载当前文档 (FileSaver.saveToDownloads 带原始文件名;
   *  无 WRITE_DOCUMENT 权限时自动回退系统 Picker 保存对话框, 即路径选择/另存为) */
  private saveDoc(): void {
    if (this.path.length === 0) {
      this.getUIContext().getPromptAction().showToast({ message: rs('doc_need_download_save', '文件未下载, 无法保存') });
      return;
    }
    FileSaver.saveToDownloads(this.path, this.displayDocName());
  }

  /** v5 契约 4.4 (坑 #83): 另存为… — 走带界面的系统保存框 (FileSaver.saveAsWithPicker,
   *  默认 DocumentViewPicker.save(), 用户自选位置), 不再与『保存』混成 DOWNLOAD 静默 */
  private saveDocAs(): void {
    if (this.path.length === 0) {
      this.getUIContext().getPromptAction().showToast({ message: rs('doc_need_download_saveas', '文件未下载, 无法另存') });
      return;
    }
    FileSaver.saveAsWithPicker(this.path, this.displayDocName()).catch(() => {});
  }

  build() {
    Stack() {
      Column() {
        // 类型图标: 有 sys.symbol 等价物用矢量, 否则 emoji 回退
        if (typeof this.docIcon() !== 'string') {
          SymbolGlyph(this.docIcon() as Resource)
            .fontSize(72)
            .fontColor([Color.White])
        } else {
          Text(this.docIcon() as string)
            .fontSize(72)
            .fontColor(Color.White)
        }
        Text(this.displayDocName())
          .fontSize(16)
          .fontColor(Color.White)
          .maxLines(2)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .textAlign(TextAlign.Center)
          .constraintSize({ maxWidth: '70%' })
          .margin({ top: 16 })
        Text(this.docMetaLine())
          .fontSize(12)
          .fontColor($r('app.color.pc_text_hint'))
          .margin({ top: 8 })
      }
      .width('100%')
      .justifyContent(FlexAlign.Center)
      .position({ x: '50%', y: '42%' })
      .translate({ x: '-50%', y: '-50%' })
      // 文档缩放 (加减按钮 50%-300%, 与图片查看器 zoomScale 同 scale 应用方式)
      .scale({ x: this.docZoomPct / 100, y: this.docZoomPct / 100 })
      // 文档内容旋转 (旋转按钮 90° 步进, 与图片查看器 rotation 同 rotate 应用方式)
      .rotate({ angle: this.docRotation })

      // 文档缩放控件 (−/+ 加减 50%-300% + 内容旋转 90° 步进, 顶部居中;
      //  百分比胶囊与图片查看器 zoom 指示同风格, 旋转按钮与图片查看器同款)
      Row({ space: 6 }) {
        Text('−')
          .fontSize(18)
          .fontColor(Color.White)
          .width(40)
          .height(40)
          .textAlign(TextAlign.Center)
          .backgroundColor($r('app.color.pc_overlay'))
          .borderRadius(20)
          .onClick(() => { this.docZoomPct = Math.max(50, this.docZoomPct - 10); })
          .accessibilityText(rs('zoom_out', '缩小'))
        Text(this.docZoomPct + '%')
          .fontSize(12)
          .fontColor(Color.White)
          .height(24)
          .padding({ left: 10, right: 10 })
          .textAlign(TextAlign.Center)
          .backgroundColor($r('app.color.pc_overlay'))
          .borderRadius(12)
        Text('+')
          .fontSize(18)
          .fontColor(Color.White)
          .width(40)
          .height(40)
          .textAlign(TextAlign.Center)
          .backgroundColor($r('app.color.pc_overlay'))
          .borderRadius(20)
          .onClick(() => { this.docZoomPct = Math.min(300, this.docZoomPct + 10); })
          .accessibilityText(rs('zoom_in', '放大'))
        // 旋转按钮 (文档内容, 每次 90°, 与图片查看器旋转按钮同风格)
        Row() {
          SymbolGlyph(SYM_REFRESH)
            .fontSize(18)
            .fontColor([Color.White])
        }
        .width(40)
        .height(40)
        .justifyContent(FlexAlign.Center)
        .backgroundColor($r('app.color.pc_overlay'))
        .borderRadius(20)
        .onClick(() => { this.docRotation = (this.docRotation + 90) % 360; })
        .accessibilityText(rs('rotate', '旋转'))
      }
      .position({ x: '50%', y: 64 })
      .translate({ x: '-50%', y: '-50%' })

      // 底部操作条: 打开(PDF) / 下载 / 另存为… / 转发 / 删除 (浮动胶囊样式, 与右上角按钮同风格)
      Row() {
      if (this.isPdf()) {
        Row() {
          SymbolGlyph(SYM_BOOK)
            .fontSize(13)
            .fontColor([Color.White])
            .margin({ right: 6 })
          Text(rs('open_btn', '打开'))
            .fontSize(13)
            .fontColor(Color.White)
        }
        .height(40)
        .padding({ left: 14, right: 14 })
        .justifyContent(FlexAlign.Center)
        .backgroundColor($r('app.color.pc_overlay'))
        .borderRadius(20)
        .margin({ right: 10 })
        .onClick(() => { this.openDoc(); })
      }
      Row() {
        SymbolGlyph(SYM_DOWNLOAD2)
          .fontSize(13)
          .fontColor([Color.White])
          .margin({ right: 6 })
        Text(rs('download', '下载'))
          .fontSize(13)
          .fontColor(Color.White)
      }
      .height(40)
      .padding({ left: 14, right: 14 })
      .justifyContent(FlexAlign.Center)
      .backgroundColor($r('app.color.pc_overlay'))
      .borderRadius(20)
      .margin({ right: 10 })
      .onClick(() => { this.saveDoc(); })
      Row() {
        SymbolGlyph(SYM_DOWNLOAD2)
          .fontSize(13)
          .fontColor([Color.White])
          .margin({ right: 6 })
        Text(rs('doc_save_as', '另存为…'))
          .fontSize(13)
          .fontColor(Color.White)
      }
      .height(40)
      .padding({ left: 14, right: 14 })
      .justifyContent(FlexAlign.Center)
      .backgroundColor($r('app.color.pc_overlay'))
      .borderRadius(20)
      .margin({ right: 10 })
      .onClick(() => { this.saveDocAs(); })
      Text(rs('forward_icon', '↪ 转发'))
        .fontSize(13)
        .fontColor(Color.White)
        .height(40)
        .padding({ left: 14, right: 14 })
        .textAlign(TextAlign.Center)
        .backgroundColor($r('app.color.pc_overlay'))
        .borderRadius(20)
        .margin({ right: 10 })
        .onClick(() => { this.onForward(); })
      Row() {
        SymbolGlyph(SYM_TRASH)
          .fontSize(13)
          .fontColor([$r('app.color.pc_red')])
          .margin({ right: 6 })
        Text(rs('delete', '删除'))
          .fontSize(13)
          .fontColor($r('app.color.pc_red'))
      }
      .height(40)
      .padding({ left: 14, right: 14 })
      .justifyContent(FlexAlign.Center)
      .backgroundColor($r('app.color.pc_overlay'))
      .borderRadius(20)
      .onClick(() => { this.onDelete(); })
      }
      .position({ x: '50%', y: '93%' })
      .translate({ x: '-50%', y: '-50%' })
    }
    // 根 Stack 必须全窗尺寸: 子元素全部为 position 绝对定位, 若不设宽高则本层按 (0,0) 测算,
    // 且子元素 position/width 百分比 (50%/42%/93%/'70%') 全部相对 0 解析 → 整块内容堆叠在
    // MediaViewer 根 Stack 的居中点上 (拆分回归; 补齐后与 V1 全窗根 Stack 行为一致)
    .width('100%')
    .height('100%')
  }
}

/**
 * 附件发送确认框 (B6, tdesktop SendFilesBox 对照)
 * 附件菜单 (相册/文件/拍照) 选中后不再直接发送 → 本框确认: 待发送文件列表
 * (类型图标/名称/大小/移除按钮) + 计数 + 底部『发送』『取消』。
 * 确认后由 Composer 走现有 sendMediaPath/sendAlbumPath 链路 (相册合并判断在发送侧, 本框不感知)。
 * 承载: bindSheet 窗口级 Sheet (契约 §2.1.A 弹层 → Sheet; 全库已验证惯例 — TGPollComposer /
 * SendLocationPanel 同款, 全屏窗口实测可用)。本组件仅作 0 高挂载锚 (Sheet 内容由系统弹层渲染,
 * 与锚点尺寸/位置无关; 0 高容器不承载可见框 — 契约 §3 #4 清零), 关闭统一走 handleClose/handleSend
 * → onClose/onSend (父级复位状态)。形态: 手机 detents 半屏/全屏, 平板/2in1 CENTER 固定宽
 * (sheetOptions, 同 TGPollComposer/SendLocationPanel)。
 * 卡片样式参照 PCModal (pc_header_glass 毛玻璃 + BLOCK_HIERARCHY 防点击穿透)。
 *
 * R9 (05-1) 确认框能力补齐 (tdesktop send_files_box.cpp 对照):
 * - caption 输入: 待发送文件说明文字; 多文件/相册发送时仅附首条 (tdesktop 语义, 由发送链路实现)
 * - 发送方式: 『发送为照片』切换 (sendAsPhoto 语义 = tdesktop SendFilesWay "上传为照片/文件") —
 *   全 photo/video 选择时显示; 关闭 → 照片/视频改走 inputMessageDocument (tdesktop "上传为文件")
 * - 压缩/高清: 『压缩』切换 — 全照片选择时显示; 关闭 = 高清原图直传 (跳过 preprocessPhoto
 *   2560→1920 压缩, 载荷构造在 History 发送侧)
 * - spoiler 勾选: has_spoiler 字段 (td_api.h inputMessagePhoto/Video 成员; inputMessageDocument
 *   无此字段 — td/td/generate/auto/td/telegram/td_api.h:13488, 故仅照片/视频且照片方式时显示)
 * - TGSendMenu 选项联动: 无声发送初值由父级注入 (silentOn), 确认框内可改, 发送随
 *   SendFilesOptions.silent 回传 (→ messageSendOptions.disable_notification, td_api.h:21303);
 *   链接预览禁用状态经 disableLinkPreviewOn 透传 (文档 caption 含链接时生效)
 * - 发送选项统一收进 SendFilesOptions 随文件列表上抛; 载荷构造 (输入分支/压缩开关/spoiler/silent)
 *   在 Composer → History 发送链路侧落地 — 联动待办见 report-R9-confirmbox.md
 */
import { fileIo as fs } from '@kit.CoreFileKit';
import { deviceInfo } from '@kit.BasicServicesKit'; // 平板/2in1 判定 (Sheet 形态, 同 TGPollComposer/SendLocationPanel)
import { formatFileSize, rs } from '@tgoh/core';
import { SYM_CAMERA, SYM_FILM, SYM_MUSIC_NOTE, SYM_DOC_TEXT, SYM_BOOK } from '@tgoh/uicomponents';

/** 待确认发送文件 (确认后走现有发送链路; kind 与 History.sendMediaPath 一致: photo/video/audio/file) */
export interface PendingSendFile {
  /** 文件 URI/路径 (相册/相机 file://media/...、文件选择器 file://docs/...、缓存目录实路径) */
  uri: string;
  /** 显示名 (URI 末段) */
  name: string;
  /** 字节大小 (0=未知, statSync 失败降级 — 仅影响显示) */
  size: number;
  /** 发送类型 (photo/video/audio/file, 与 sendMediaPath kind 对齐) */
  kind: string;
}

/**
 * 确认框发送选项 (R9 05-1: 确认框内配置, 随文件列表经 onSend 上抛, 由 Composer 发送链路
 * 透传至 History 发送方法; 各字段对应载荷构造见 td_api.h 签名核对, 本组件只收集不构造)。
 */
export interface SendFilesOptions {
  /** 媒体说明文字 (formattedText.text; 多文件/相册发送时仅附首条 — tdesktop 语义) */
  caption: string;
  /** 发送为照片/视频 (true → inputMessagePhoto/Video; false → 全走 inputMessageDocument 上传为文件) */
  sendAsPhoto: boolean;
  /** 照片压缩 (true=超 2560px 压缩到 1920/q85; false=高清原图直传; 仅 sendAsPhoto 且全照片时可选) */
  compress: boolean;
  /** 加遮罩 spoiler (has_spoiler; 仅照片/视频, inputMessageDocument 无此字段) */
  hasSpoiler: boolean;
  /** 无声发送 (TGSendMenu 无声选项联动 → messageSendOptions.disable_notification) */
  silent: boolean;
  /** 禁用链接预览透传 (TGSendMenu 链接预览联动; 文档 caption 含链接时生效) */
  disableLinkPreview: boolean;
}

/** 由 URI 构建待确认文件 (名称取 URI 末段; 大小 statSync 读取, 失败降级 0) */
export function buildPendingFile(uri: string, kind: string): PendingSendFile {
  const name: string = uri.substring(uri.lastIndexOf('/') + 1);
  let size: number = 0;
  try {
    // fs.statSync (官方语义): 同步取文件状态 {size 字节}; 仅应用沙箱路径/可访问 URI 可读,
    // 沙箱外临时授权 URI 越权访问抛异常 → size 降级 0, 不影响发送
    const st = fs.statSync(uri);
    size = st.size;
  } catch (e) {
    // stat 失败 (URI 不可直接 stat 等): 大小未知, 不影响发送
    size = 0;
  }
  const f: PendingSendFile = { uri: uri, name: name, size: size, kind: kind };
  return f;
}

@ComponentV2
export struct SendFilesBox {
  /** 待确认文件 (父级注入; 每次打开重新挂载, aboutToAppear 拷贝进内部列表) */
  @Param files: PendingSendFile[] = [];
  /** 取消 (点遮罩/✕/Esc/移除全部) → 父级复位状态, 不发送 */
  @Param onClose: () => void = () => {};
  /** 确认发送 (列表以本框内移除后的为准; options 为确认框内配置的发送选项) → 父级走发送链路 */
  @Param onSend: (files: PendingSendFile[], options: SendFilesOptions) => void = () => {};
  /** 父级注入: 输入区 TGSendMenu 无声发送当前态 (联动: 确认框内可改, 发送随载荷回传) */
  @Param silentOn: boolean = false;
  /** 父级注入: 输入区 TGSendMenu 链接预览禁用当前态 (联动: 原样透传至发送载荷) */
  @Param disableLinkPreviewOn: boolean = false;
  /** 确认框内列表 (可移除; 发送以本列表为准) */
  @Local list: PendingSendFile[] = [];
  /** 全窗口浮层显隐 (挂载即弹出; 关闭先收浮层再通知父级) — TGPollComposer 同款 */
  @Local coverVisible: boolean = false;
  /** caption 输入内容 (R9 05-1) */
  @Local caption: string = '';
  /** 发送方式: 发送为照片/视频 (默认, tdesktop SendFilesWay=Compressed 语义) 或上传为文件 */
  @Local sendAsPhoto: boolean = true;
  /** 照片压缩 (默认压缩, 同 tdesktop 默认 Compressed; 关闭 = 高清原图) */
  @Local compress: boolean = true;
  /** spoiler 遮罩勾选 (has_spoiler) */
  @Local hasSpoiler: boolean = false;
  /** 无声发送 (初值 = 父级 TGSendMenu 状态) */
  @Local silent: boolean = false;

  aboutToAppear(): void {
    this.list = this.files.slice();
    // TGSendMenu 选项联动: 确认框内无声发送初值 = 输入区无声发送当前态 (确认框内可再切换)
    this.silent = this.silentOn;
    this.coverVisible = true;
  }

  /** 移除单个文件 (发送列表以当前 list 为准; 移除全部 → 视同取消, tdesktop 同语义) */
  private removeFile(idx: number): void {
    if (idx < 0 || idx >= this.list.length) return;
    const next: PendingSendFile[] = this.list.slice();
    next.splice(idx, 1);
    this.list = next;
    if (this.list.length === 0) {
      this.handleClose();
    }
  }

  /** 确认发送: 先收浮层, 再上抛最终列表 + 确认框内发送选项 */
  private handleSend(): void {
    this.coverVisible = false;
    const options: SendFilesOptions = {
      caption: this.caption,
      sendAsPhoto: this.sendAsPhoto,
      compress: this.compress,
      hasSpoiler: this.hasSpoiler,
      silent: this.silent,
      disableLinkPreview: this.disableLinkPreviewOn,
    };
    this.onSend(this.list, options);
  }

  /** 取消/关闭统一入口 (点遮罩/✕/返回键/Esc/移除全部) */
  private handleClose(): void {
    this.coverVisible = false;
    this.onClose();
  }

  /** 平板/2in1 判断 (deviceInfo 设备类型; 手机恒 detents 形态 — 契约 §2.1.A;
   *  同模块惯例 TGPollComposer.ets:947 / SendLocationPanel.ets:300) */
  private isTabletOr2in1(): boolean {
    const t: string = deviceInfo.deviceType;
    return t === 'tablet' || t === '2in1';
  }

  /** Sheet 形态 (契约 §2.1.A): 手机 detents 半屏/全屏; 平板/2in1 CENTER 固定宽 420vp (契约
   *  360-420vp 区间上限, 同模块 TGPollComposer/SendLocationPanel 同款) + 定高 620vp —
   *  内容 (标题+列表+caption+选项行+按钮 ≈590vp) 整体在 Sheet 内滚动 (外层 Scroll 兜底) */
  private sheetOptions(): SheetOptions {
    if (this.isTabletOr2in1()) {
      return {
        preferType: SheetType.CENTER,
        width: 420,
        height: 620,
        showClose: true,
        dragBar: true,
        // 契约 §3 #10: Sheet 关闭必复位 — 系统收起 (遮罩/下滑/✕/返回键) 后 onDisappear
        // 统一收口 handleClose (父级复位状态); @Local 随组件销毁, 二次打开全新状态无残留
        onDisappear: () => { this.handleClose(); }
      };
    }
    return {
      detents: [SheetSize.MEDIUM, SheetSize.LARGE],
      showClose: true,
      dragBar: true,
      // 契约 §3 #10: Sheet 关闭必复位 — onDisappear 统一收口 handleClose (父级复位状态);
      // @Local 随组件销毁, 二次打开全新状态无残留
      onDisappear: () => { this.handleClose(); }
    };
  }

  /** 标题: 单文件 → 按类型 (发送图片/视频/音频/文件); 多文件 → 全图 '发送图片', 否则 '发送文件'; 恒带计数 */
  private titleLabel(): string {
    if (this.list.length === 1) {
      return rs('send', '发送') + this.typeLabel(this.list[0]) + ' (1)';
    }
    let allPhoto: boolean = true;
    for (const f of this.list) {
      if (f.kind !== 'photo') {
        allPhoto = false;
        break;
      }
    }
    return (allPhoto ? rs('sendbox_send_photo', '发送图片') : rs('sendbox_send_file', '发送文件')) + ' (' + String(this.list.length) + ')';
  }

  /** 类型图标 (图片/视频/音频; 文档按扩展名细分: pdf → 书, 其余 → 文本文档) */
  private iconFor(f: PendingSendFile): Resource {
    if (f.kind === 'photo') return SYM_CAMERA;
    if (f.kind === 'video') return SYM_FILM;
    if (f.kind === 'audio') return SYM_MUSIC_NOTE;
    const lower: string = f.name.toLowerCase();
    if (lower.endsWith('.pdf')) return SYM_BOOK;
    if (lower.endsWith('.mp3') || lower.endsWith('.m4a') || lower.endsWith('.wav')
      || lower.endsWith('.ogg') || lower.endsWith('.flac') || lower.endsWith('.aac')) {
      return SYM_MUSIC_NOTE;
    }
    if (lower.endsWith('.mp4') || lower.endsWith('.mov') || lower.endsWith('.mkv')) {
      return SYM_FILM;
    }
    return SYM_DOC_TEXT;
  }

  /** 类型标签 (与发送链路的真实类型对应) */
  private typeLabel(f: PendingSendFile): string {
    if (f.kind === 'photo') return rs('sendbox_photo', '图片');
    if (f.kind === 'video') return rs('filter_video', '视频');
    if (f.kind === 'audio') return rs('filter_audio', '音频');
    return rs('filter_file', '文件');
  }

  /** 大小文案 (0=未知) */
  private sizeText(size: number): string {
    return size > 0 ? formatFileSize(size) : rs('sendbox_size_unknown', '大小未知');
  }

  /** 选择中是否含照片/视频 (spoiler 开关仅照片/视频可选 — inputMessageDocument 无 has_spoiler) */
  private hasPhotoVideo(): boolean {
    for (const f of this.list) {
      if (f.kind === 'photo' || f.kind === 'video') return true;
    }
    return false;
  }

  /** 选择是否全为照片/视频 (『发送为照片』切换仅全媒体选择时显示, tdesktop SendFilesWay 同语义) */
  private allPhotoVideo(): boolean {
    if (this.list.length === 0) return false;
    for (const f of this.list) {
      if (f.kind !== 'photo' && f.kind !== 'video') return false;
    }
    return true;
  }

  /** 选择是否全为照片 (『压缩』切换仅全照片时显示; 压缩 = preprocessPhoto 2560→1920/q85) */
  private allPhoto(): boolean {
    if (this.list.length === 0) return false;
    for (const f of this.list) {
      if (f.kind !== 'photo') return false;
    }
    return true;
  }

  /** 文件行 (图标 + 名称/大小 + 移除按钮) */
  @Builder
  fileRow(f: PendingSendFile, idx: number) {
    Row() {
      // 类型图标 (40×40 圆角底)
      Row() {
        SymbolGlyph(this.iconFor(f))
          .fontSize(18)
          .fontColor([$r('app.color.pc_text_secondary')])
      }
      .width(40)
      .height(40)
      .justifyContent(FlexAlign.Center)
      .borderRadius(8)
      .backgroundColor($r('app.color.pc_hover'))

      // 名称 + 大小/类型
      Column() {
        Text(f.name)
          .fontSize(13)
          .fontColor($r('app.color.pc_text'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        Text(this.typeLabel(f) + ' · ' + this.sizeText(f.size))
          .fontSize(11)
          .fontColor($r('app.color.pc_text_hint'))
          .margin({ top: 2 })
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)
      .margin({ left: 10 })

      // 移除按钮
      Text('✕')
        .fontSize(13)
        .fontColor($r('app.color.pc_text_secondary'))
        .width(28)
        .height(28)
        .textAlign(TextAlign.Center)
        .borderRadius(14)
        .onClick(() => { this.removeFile(idx); })
        .accessibilityText(rs('remove', '移除'))
    }
    .width('100%')
    .height(52)
    .padding({ left: 16, right: 8 })
  }

  // ==================== R9 05-1: 选项切换行 (TGSendMenu 同款: 文字 + ✓ 选中标记) ====================

  /** 『发送为照片』切换 (全 photo/video 选择时显示; 关闭 → 上传为文件 inputMessageDocument) */
  @Builder
  sendAsPhotoRow() {
    if (this.allPhotoVideo()) {
      Row() {
        Text(this.sendAsPhoto ? rs('sendbox_as_photo_on', '发送为照片 ✓') : rs('sendbox_as_photo', '发送为照片'))
          .fontSize(13)
          .fontColor(this.sendAsPhoto ? $r('app.color.pc_accent') : $r('app.color.pc_text'))
      }
      .padding({ left: 10, right: 10 })
      .height(28)
      .justifyContent(FlexAlign.Center)
      .borderRadius(6)
      .backgroundColor(this.sendAsPhoto ? $r('app.color.pc_selected_bg') : Color.Transparent)
      .onClick(() => { this.sendAsPhoto = !this.sendAsPhoto; })
      .accessibilityText(rs('sendbox_as_photo', '发送为照片'))
    }
  }

  /** 『压缩』切换 (全照片且发送为照片时显示; 关闭 = 高清原图直传) */
  @Builder
  compressRow() {
    if (this.allPhoto() && this.sendAsPhoto) {
      Row() {
        Text(this.compress ? rs('sendbox_compress_on', '压缩 ✓') : rs('sendbox_compress', '压缩'))
          .fontSize(13)
          .fontColor(this.compress ? $r('app.color.pc_accent') : $r('app.color.pc_text'))
      }
      .padding({ left: 10, right: 10 })
      .height(28)
      .justifyContent(FlexAlign.Center)
      .borderRadius(6)
      .backgroundColor(this.compress ? $r('app.color.pc_selected_bg') : Color.Transparent)
      .onClick(() => { this.compress = !this.compress; })
      .accessibilityText(rs('sendbox_compress_photo', '压缩照片'))
    }
  }

  /** 『加遮罩』切换 (spoiler, 照片/视频且发送为照片时显示; has_spoiler 仅照片/视频支持) */
  @Builder
  spoilerRow() {
    if (this.hasPhotoVideo() && this.sendAsPhoto) {
      Row() {
        Text(this.hasSpoiler ? rs('sendbox_mask_on', '加遮罩 ✓') : rs('sendbox_mask', '加遮罩'))
          .fontSize(13)
          .fontColor(this.hasSpoiler ? $r('app.color.pc_accent') : $r('app.color.pc_text'))
      }
      .padding({ left: 10, right: 10 })
      .height(28)
      .justifyContent(FlexAlign.Center)
      .borderRadius(6)
      .backgroundColor(this.hasSpoiler ? $r('app.color.pc_selected_bg') : Color.Transparent)
      .onClick(() => { this.hasSpoiler = !this.hasSpoiler; })
      .accessibilityText(rs('sendbox_mask', '加遮罩'))
    }
  }

  /** 『无声发送』切换 (TGSendMenu 选项联动: 初值来自父级, 确认框内可改) */
  @Builder
  silentRow() {
    Row() {
      Text(this.silent ? rs('sendbox_silent_on', '无声发送 ✓') : rs('send_silently', '无声发送'))
        .fontSize(13)
        .fontColor(this.silent ? $r('app.color.pc_accent') : $r('app.color.pc_text'))
    }
    .padding({ left: 10, right: 10 })
    .height(28)
    .justifyContent(FlexAlign.Center)
    .borderRadius(6)
    .backgroundColor(this.silent ? $r('app.color.pc_selected_bg') : Color.Transparent)
    .onClick(() => { this.silent = !this.silent; })
    .accessibilityText(rs('send_silently', '无声发送'))
  }

  /** Sheet 内容: 确认卡片 (卡片本体; 遮罩/关闭钮/拖拽条由 bindSheet 系统承载 —
   *  原自绘全屏遮罩与卡片外点击关闭弃用: Sheet 点遮罩/下滑/关闭钮即关, 表单内不再误触关闭) */
  @Builder
  sendFilesCover() {
    Scroll() {
      Column() {
        // 卡片: 标题(计数) + 文件列表(可移除, 超出滚动) + caption + 选项行 + 底部发送/取消
        Column() {
          Row() {
            Text(this.titleLabel())
              .fontSize(16)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('app.color.pc_text'))
            Blank()
            Text('✕')
              .fontSize(18)
              .fontColor($r('app.color.pc_text_secondary'))
              .width(32)
              .height(32)
              .textAlign(TextAlign.Center)
              .borderRadius(16)
              .accessibilityText(rs('close', '关闭'))
              .onClick(() => { this.handleClose(); })
          }
          .width('100%')
          .height(52)
          .padding({ left: 20, right: 12 })

          Divider().color($r('app.color.pc_divider'))

          // 文件列表 (最多 6 行可见, 超出内部滚动)
          Scroll() {
            Column() {
              ForEach(this.list, (f: PendingSendFile, idx: number) => {
                this.fileRow(f, idx)
              }, (f: PendingSendFile) => f.uri)
            }
            .width('100%')
          }
          .width('100%')
          // 列表高 = 内容高 (≤6 行, maxHeight 兜底): 外层为内容自适应 Column,
          // layoutWeight 无剩余空间可分配 (会塌为 0), 故仅用 constraintSize 限高
          .constraintSize({ maxHeight: 6 * 52 })
          .scrollBar(BarState.Off)

          Divider().color($r('app.color.pc_divider'))

          // R9 05-1: caption 输入 (tdesktop send_files_box 底部说明字段; 发送载荷在发送链路构造)
          TextArea({ text: this.caption, placeholder: rs('sendbox_caption_hint', '添加说明…') })
            .fontSize(13)
            .fontColor($r('app.color.pc_text'))
            .placeholderColor($r('app.color.pc_text_hint'))
            .height(56)
            .maxLines(3)
            // caption 上限 1024 (TDLib 对 caption 的硬限制, 超限发送返回 400)
            .maxLength(1024)
            .backgroundColor($r('app.color.pc_hover'))
            .borderRadius(8)
            .margin({ left: 16, right: 16, top: 8 })
            .onChange((v: string): void => { this.caption = v; })

          // R9 05-1: 发送选项行 (发送为照片/压缩/spoiler/无声发送; 窄宽自动换行)
          // Row 无 flexWrap → 换用 Flex(wrap) 容器 (方向默认 Row, 子项与对齐语义不变)
          Flex({ wrap: FlexWrap.Wrap }) {
            this.sendAsPhotoRow()
            this.compressRow()
            this.spoilerRow()
            this.silentRow()
            Blank()
          }
          .width('100%')
          // 高度不固定: wrap 换行时行数增多, 固定高会溢出压叠下方 Divider/按钮行 (单行时内容高仍为 28+top4)
          .padding({ left: 8, right: 8, top: 4 })

          Divider().color($r('app.color.pc_divider'))

          // 底部按钮行 (取消 + 发送(计数))
          Row() {
            Blank()
            Text(rs('cancel', '取消'))
              .fontSize(14)
              .fontColor($r('app.color.pc_text_secondary'))
              .padding({ left: 16, right: 16, top: 7, bottom: 7 })
              .borderRadius(8)
              .onClick(() => { this.handleClose(); })
            Button(rs('send', '发送') + (this.list.length > 0 ? ' (' + String(this.list.length) + ')' : ''))
              .height(34)
              .backgroundColor($r('app.color.pc_accent'))
              .fontSize(14)
              .margin({ left: 8, right: 12 })
              .onClick(() => { this.handleSend(); })
          }
          .width('100%')
          .height(52)
          .padding({ left: 16, right: 8 })
        }
        .width('92%')
        .constraintSize({ maxWidth: 420, maxHeight: '80%' })
        // 拦截点击穿透: 卡片内点击不落到底层遮罩误关弹窗 (PCModal 同款 BLOCK_HIERARCHY)
        .hitTestBehavior(HitTestMode.BLOCK_HIERARCHY)
        .borderRadius(12)
        // 卡片毛玻璃: 半透明底 + COMPONENT_REGULAR 模糊 (PCModal 同款)
        .backgroundColor($r('app.color.pc_header_glass'))
        .backgroundBlurStyle(BlurStyle.COMPONENT_REGULAR)
        .shadow({ radius: 32, color: $r('app.color.pc_shadow'), offsetY: 8 })
      }
      .width('100%')
      .padding({ top: 16, bottom: 24 })
    }
    .width('100%')
    .height('100%')
    .scrollBar(BarState.Off)
  }

  build() {
    // 挂载点 = 0 高透明锚 (项目内已验证惯例 TGSendMenu / TGPollComposer / SendLocationPanel):
    // Sheet 内容由系统弹层渲染, 与锚点尺寸/位置无关 — 原 bindContentCover 在本环境不显示
    // 浮层 (R57 结论, SendLocationPanel 同款遗留), 附件确认框不可见 → 迁 bindSheet 窗口级 Sheet。
    // 0 高容器仅作锚, 不承载可见框 (契约 §3 #4 清零: 无子内容 + Transparent 不拦截)。
    // 关闭: 点遮罩/下滑/关闭钮 → 系统收 Sheet ($$ 复位 coverVisible) → onDisappear → handleClose;
    // 发送/取消走 handleSend/handleClose 编程式关闭 ($$ 同步复位)。
    // P2 自适应: 形态判定 deviceInfo 设备类型 (同模块惯例, 非窗口宽度魔数) — 手机 detents
    // 半屏/全屏; 平板/2in1 CENTER 固定宽 420vp (sheetOptions, 契约 §2.1.A)。
    Stack()
      .width('100%')
      .height(0)
      .hitTestBehavior(HitTestMode.Transparent)
      .bindSheet($$this.coverVisible, () => { this.sendFilesCover(); }, this.sheetOptions())
  }
}

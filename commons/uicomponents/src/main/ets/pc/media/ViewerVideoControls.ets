import { rs } from '@tgoh/core';
import { toFileUri } from '@tgoh/utils';
import { SYM_PAUSE, SYM_PLAY, SYM_SPEAKER_SLASH, SYM_SPEAKER_WAVE } from '../common/PCSymbols';
import { image } from '@kit.ImageKit';

/** 视频章节标记 (06-3: caption media_timestamp 实体解析, tdesktop TimestampData 对应物)。
 *  ms = 章节时间点 (毫秒, 实体秒数×1000); label = 章节行余文 (悬停 tooltip 标题, R30-FIX-W3 消费)。 */
export interface ChapterMark {
  ms: number;
  label: string;
}

/**
 * PC 风媒体查看器 — 视频控制层 (从 MediaViewer.ets 移出, 单一职责)
 * 顶栏按钮行 (复制/分享/保存/画中画/播放暂停/关闭) + 缓冲/全量下载指示 + 失败卡 (封面+
 * 『播放失败』+ [重试], 契约 §2.3 / UI §4.3 — 禁止只 toast 黑屏) + 底部进度 (06-5 缓冲条,
 * 水位 = downloaded_prefix 映射时间) /静音/音量/倍速行
 * - 纯 props/回调驱动: 播放状态由 MediaViewer 持有, 播放器 (MediaPlayer) 与键盘逻辑保留在 MediaViewer;
 *   本组件只展示状态、上抛交互, 不直接读写全局单例
 * - 根 Stack HitTestMode.Transparent: 舞台手势 (缩放=1 横滑翻页/捏合/单击暂停) 绑在下方
 *   XComponent 容器 (MediaViewer 手势树), 本控制层必须透传 — Default 会阻塞兄弟节点触摸,
 *   舞台永远收不到手势 (坑 #2 同族); 按钮/滑杆为子节点 Default, 自身点击不受影响
 * - 根 Stack 全窗尺寸 + 子元素显式 position (百分比相对本组件解析; 拆分回归: 根 Stack 缺
 *   宽高时整层 0×0 被 MediaViewer 根 Stack 居中, 全部百分比解析为 0, 内容堆叠在窗口中心 —
 *   已补 width/height 100%, 见 build() 内注释)
 */
@ComponentV2
export struct ViewerVideoControls {

  // ===== 播放态 props (MediaViewer @Local 下行) =====
  /** 播放中 (播放/暂停按钮 ▶/⏸ 图标切换; @Param 单向同步 + @Monitor('videoPlaying')
   *  驱动自动隐藏计时) */
  @Param videoPlaying: boolean = false;
  /** 控制条可见性 (B4 控件自动隐藏: 播放中 3s 无操作隐藏, 触摸/鼠标移动重新显示; 暂停时恒显) */
  @Local controlsVisible: boolean = true;
  /** 自动隐藏计时器句柄 (-1=无在途计时) */
  private hideTimer: number = -1;
  /** Ctrl 键按住状态 (J/L seek 排除 Ctrl 组合: Ctrl+J 联系人/Ctrl+L 锁屏是 MainWindow 全局快捷键, 不劫持;
   *  与 MediaViewer keyMods 同款跟踪惯例) */
  private ctrlHeld: boolean = false;
  /** 视频缓冲中 (MediaPlayer Loading 状态驱动, 显示转圈 + 半透明提示) */
  @Param buffering: boolean = false;
  /** 已播放位置 ms (进度条 + 已播时间) */
  @Param videoPos: number = 0;
  /** 总时长 ms (进度条上限 + 剩余时间) */
  @Param videoDur: number = 0;
  /** 06-5 缓冲水位 ms (已缓存时间轴: 父组件按 downloaded_prefix_size 折算 → 时间下行,
   *  0 = 无缓冲信息, 不渲染缓冲段) */
  @Param videoBufferedMs: number = 0;
  /** 全量下载兜底在途 (流式失败 → 全量下载: 显示『下载中 37%』, UI §4.3; 与 buffering 同时
   *  为 true 时下载文案优先 — 契约 §2.3 失败必降级, 下载期间舞台必须有可见进度) */
  @Param downloading: boolean = false;
  /** 下载字节百分比 0-100 (downloaded_prefix_size / size × 100; <0 = 总大小未知, 只显『下载中…』) */
  @Param downloadPct: number = -1;
  /** 播放失败 (fdSrc 起播 Error / 流式失败后全量下载失败 / 下载完成起播失败): 舞台显示
   *  封面 + 『播放失败』+ [重试], 禁止纯黑 — 契约 §2.3 失败文案边界 / UI §4.3 失败框线;
   *  缓冲/下载在途时让位转圈 (防重试瞬间旧卡残留闪断) */
  @Param playbackFailed: boolean = false;
  /** v5 契约 4.2: 失败卡原因文案 (父组件 mapPlayError 产出; 空串回退通用文案) */
  @Param failMsg: string = '';
  /** v5 契约 4.2 (UI 手册 §2.2): 本地真路径 — 非空时失败卡显示「用其他应用打开」
   *  (WebM/容器不支持时比重试有用; 空则不画第二钮) */
  @Param localPath: string = '';
  /** v5 契约 4.2: 「用其他应用打开」回调 (父组件 FileSaver.openWithSystem(resolvePlayPath)) */
  @Param onOpenExternal: () => void = () => {};
  /** v5 契约 4.4 (坑 #87): 顶栏 ⭳ 打开下载管理 (不再 OpenSettings — Cover 压住设置) */
  @Param onOpenDownloads: () => void = () => {};
  /** 失败卡封面: 优先 PixelMap (查看器胶片缓存命中), 否则 coverPath 本地路径, 均空则深色占位 */
  @Param coverThumb: image.PixelMap | undefined = undefined;
  /** 失败卡封面本地路径 (coverThumb 未命中时兜底) */
  @Param coverPath: string = '';
  /** 重试 (父组件复位播放决策标志后重走 DecisionGate — 禁止只 toast 停在黑屏) */
  @Param onRetry: () => void = () => {};
  /** 视频音量 0-100 (音量滑杆当前档位) */
  @Param videoVolume: number = 100;
  /** 视频静音开关 (静音时滑杆禁用并显示 0) */
  @Param videoMuted: boolean = false;
  /** 倍速按钮文案 (父组件按 speedIdx 计算, 如 '倍速'/'1.5x') */
  @Param speedLabel: string = '';
  /** 06-3 章节标记 (caption media_timestamp 实体解析, 父组件按当前媒体维护; 空数组=无章节) */
  @Param chapters: ChapterMark[] = [];
  // ===== 06-4 进度条悬停帧预览 (父组件 AVImageGenerator 抽帧, 本组件仅展示/上抛) =====
  /** 悬停预览帧 (undefined = 无预览; 父组件按悬停位置抽帧后下行, 重渲即刷新) */
  @Param hoverFrame: image.PixelMap | undefined = undefined;
  /** 悬停预览时间点 ms (<=0 = 无预览; 父组件对齐 500ms 时间桶) */
  @Param hoverMs: number = -1;
  /** 悬停位置上报 (ms; 父组件节流抽帧) */
  @Param onHoverSeek: (ms: number) => void = () => {};
  /** 悬停结束 (父组件清预览帧) */
  @Param onHoverEnd: () => void = () => {};
  /** 06-3a 悬停章节刻度 (ms, -1=无): 章节刻度悬停 tooltip 显示时间点+标题 (R30-FIX-W3) */
  @Local hoveredChapterMs: number = -1;
  /** 06-4 悬停层窗口位置/宽度 (onAreaChange 捕获: Area.globalPosition = 组件相对窗口左上角,
   *  MouseEvent.windowX 同为窗口相对 → 相减即层内 x, 坐标空间一致标题栏偏移相互抵消) */
  private hoverLayerX: number = 0;
  private hoverLayerW: number = 0;
  // ===== 回调 (父组件持有播放器与业务逻辑) =====
  /** 复制视频当前帧 (surface 抓帧 → 剪贴板) */
  @Param onCopy: () => void = () => {};
  /** 分享 (拉起系统分享面板) */
  @Param onShare: () => void = () => {};
  /** 保存 (保存到公共 Download/TG) */
  @Param onSave: () => void = () => {};
  /** 画中画 (PiP 小窗) */
  @Param onPiP: () => void = () => {};
  /** 播放/暂停 (与 Space 键共用 togglePlayPause) */
  @Param onTogglePlayPause: () => void = () => {};
  /** 关闭查看器 */
  @Param onClose: () => void = () => {};
  /** 进度拖动 (ms) */
  @Param onSeek: (ms: number) => void = () => {};
  /** 静音开关 (父组件记忆/恢复音量) */
  @Param onToggleMute: () => void = () => {};
  /** 音量滑杆 (0-100) */
  @Param onVolumeChange: (v: number) => void = () => {};
  /** 倍速循环 (下一档) */
  @Param onSpeedClick: () => void = () => {};

  /** 毫秒 → mm:ss / hh:mm:ss (视频时间文案, 移自 MediaViewer) */
  private fmtMs(ms: number): string {
    const s: number = Math.floor(ms / 1000);
    const hh: number = Math.floor(s / 3600);
    const mm: number = Math.floor((s % 3600) / 60);
    const ss: number = s % 60;
    const mmS: string = mm < 10 ? '0' + mm : String(mm);
    const ssS: string = ss < 10 ? '0' + ss : String(ss);
    if (hh > 0) {
      return hh + ':' + mmS + ':' + ssS;
    }
    return mmS + ':' + ssS;
  }

  /** 下载中文案: 已知总大小显『下载中 37%』 (downloaded_prefix_size 字节水位 → 百分比,
   *  与 videoBufferedMs 同源同口径); 总大小未知 (size<=0) 显『下载中…』 */
  private downloadLabel(): string {
    if (this.downloadPct >= 0) {
      const p: number = Math.min(100, Math.max(0, Math.floor(this.downloadPct)));
      // rs('downloading') 资源值自带尾空格 ("下载中 "), fallback 字面量同样带尾空格 — 两径一致
      return rs('downloading', '下载中 ') + p + '%';
    }
    return rs('downloading', '下载中') + '…';
  }

  // ===== B4 控件自动隐藏 (播放中 3s 无操作隐藏, 交互重新显示; 暂停时恒显) =====
  aboutToAppear(): void {
    this.resetHideTimer();
  }

  aboutToDisappear(): void {
    if (this.hideTimer >= 0) {
      clearTimeout(this.hideTimer);
      this.hideTimer = -1;
    }
  }

  /** 播放状态变化 (起播/暂停/停播) → 重置隐藏计时: 起播后 3s 无操作自动隐藏, 暂停立即常显 */
  @Monitor('videoPlaying')
  private onVideoPlayingChanged(): void {
    this.resetHideTimer();
  }

  /** 任意交互 (触摸/鼠标移动) → 恢复显示并重置 3s 计时 */
  private showControls(): void {
    this.controlsVisible = true;
    this.resetHideTimer();
  }

  /** 播放中设定 3s 自动隐藏; 非播放态取消计时并强制显示 */
  private resetHideTimer(): void {
    if (this.hideTimer >= 0) {
      clearTimeout(this.hideTimer);
      this.hideTimer = -1;
    }
    if (this.videoPlaying) {
      this.hideTimer = setTimeout(() => {
        this.hideTimer = -1;
        this.controlsVisible = false;
      }, 3000);
    } else {
      this.controlsVisible = true;
    }
  }

  /** 06-3 章节刻度: 进度条轨道上的半透明竖线 (x% = ms/总时长; 超时长章节不画; 刻度层
   *  HitTestMode.Transparent 命中穿透 — 不拦截 Slider 点击/拖动 seek, 刻度仅视觉标记,
   *  点击跳章仍走进度条本身)。label 为章节行余文, 悬停刻度显示时间点 tooltip (R30-FIX-W3);
   *  命中区扩为 16vp (2vp 刻度线居中), 鼠标悬停宽容度更高, Slider 点击/seek 不受影响。 */
  @Builder
  private chapterTicks() {
    if (this.chapters.length > 0 && this.videoDur > 0) {
      Row() {
        ForEach(this.chapters, (c: ChapterMark) => {
          if (c.ms > 0 && c.ms <= this.videoDur) {
            Column() {
              Column()
                .width(2)
                .height(12)
                .borderRadius(1)
                .backgroundColor('#99FFFFFF')
            }
            .width(16)
            .height(12)
            .justifyContent(FlexAlign.Center)
            .position({ x: (c.ms / this.videoDur * 100).toFixed(1) + '%', y: 0 })
            // 06-3a 悬停: 16vp 命中区收 hover 事件 (控件自动隐藏时不弹 tooltip), 点击仍穿透给 Slider
            .onHover((h: boolean) => {
              this.hoveredChapterMs = (h && this.controlsVisible) ? c.ms : -1;
            })
          }
        }, (c: ChapterMark): string => String(c.ms) + '_' + c.label)
      }
      .width('92%')
      .height(12)
      .hitTestBehavior(HitTestMode.Transparent)
    }
  }

  /** 06-3a 章节悬停 tooltip: 刻度悬停显示时间点 (如 12:34) + 章节标题 (label 预留面);
   *  半透明浮层 (pc_overlay) 锚定刻度上方: x 按 ms/时长折算 Slider 92% 宽内的全宽坐标并
   *  边界钳制, translate -50%/-115% 使 tooltip 水平居中、底缘贴刻度顶 */
  @Builder
  private chapterTooltip() {
    Column() {
      Text(this.fmtMs(this.hoveredChapterMs))
        .fontSize(11)
        .fontColor(Color.White)
      if (this.hoveredLabel().length > 0) {
        Text(this.hoveredLabel())
          .fontSize(10)
          .fontColor('#B3FFFFFF')
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .constraintSize({ maxWidth: 220 })
          .margin({ top: 2 })
      }
    }
    .padding({ left: 8, right: 8, top: 4, bottom: 4 })
    .backgroundColor($r('app.color.pc_overlay'))
    .borderRadius(6)
    .position({ x: this.tooltipX(), y: 4 })
    .translate({ x: '-50%', y: '-115%' })
  }

  /** 悬停 tooltip 水平锚点 (%): 章节 ms/总时长 → Slider 92% 宽内坐标 + 左侧 4% 留白,
   *  钳制 [18, 82] 防窄窗下 tooltip 半宽越界 */
  private tooltipX(): string {
    const f: number = Math.min(1, Math.max(0, this.hoveredChapterMs / Math.max(1, this.videoDur)));
    const c: number = Math.min(82, Math.max(18, 4 + 92 * f));
    return c.toFixed(1) + '%';
  }

  /** 06-4 悬停预览水平锚点 (%): 与章节 tooltip 同折算 (悬停 ms/总时长 → Slider 92% 宽内坐标),
   *  钳制 [18, 82] 防窄窗下预览框半宽越界 */
  private previewX(): string {
    const f: number = Math.min(1, Math.max(0, this.hoverMs / Math.max(1, this.videoDur)));
    const c: number = Math.min(82, Math.max(18, 4 + 92 * f));
    return c.toFixed(1) + '%';
  }

  /** 06-5 缓冲水位百分比 (0-100, 相对 Slider 92% 宽; 钳制防超长/时长未知除零) */
  private bufferPct(): string {
    if (this.videoDur <= 0) return '0.0';
    const f: number = Math.min(1, Math.max(0, this.videoBufferedMs / this.videoDur));
    return (f * 100).toFixed(1);
  }

  /** 悬停章节标题 (ChapterMark.label, 无则空串; 章节数小, 线性查找) */
  private hoveredLabel(): string {
    for (const c of this.chapters) {
      if (c.ms === this.hoveredChapterMs) {
        return c.label;
      }
    }
    return '';
  }

  build() {
    Stack() {
      // 顶部控制条 (弹性 Row 靠右: 窄屏 360vp 按钮不重叠/不越界, 宽屏贴右上角, 与 tdesktop 一致;
      // 音量滑杆/静音移入底部时间行)
      Row({ space: 6 }) {
        // 复制按钮 (视频帧 → 系统剪贴板 image 记录; surface 抓帧失败降级 toast)
        Text(rs('copy', '复制'))
          .fontSize(13)
          .fontColor(Color.White)
          .height(40)
          .padding({ left: 14, right: 14 })
          .textAlign(TextAlign.Center)
          .backgroundColor($r('app.color.pc_overlay'))
          .borderRadius(20)
          .onClick(() => {
            this.onCopy();
          })

        // 分享按钮 (视频, 拉起系统分享面板)
        Text(rs('share', '分享'))
          .fontSize(13)
          .fontColor(Color.White)
          .height(40)
          .padding({ left: 14, right: 14 })
          .textAlign(TextAlign.Center)
          .backgroundColor($r('app.color.pc_overlay'))
          .borderRadius(20)
          .onClick(() => {
            this.onShare();
          })

        // 保存按钮 (视频, 保存到公共 Download/TG)
        Text(rs('contact_save', '保存'))
          .fontSize(13)
          .fontColor(Color.White)
          .height(40)
          .padding({ left: 14, right: 14 })
          .textAlign(TextAlign.Center)
          .backgroundColor($r('app.color.pc_overlay'))
          .borderRadius(20)
          .onClick(() => {
            this.onSave();
          })

        // 画中画按钮 (播放/暂停左侧, 点击进入 PiP 小窗)
        // 图标: ◰ 画中画 无 sys.symbol 等价物, 保留文本图标
        Text('◰')
          .fontSize(18)
          .fontColor(Color.White)
          .width(40)
          .height(40)
          .textAlign(TextAlign.Center)
          .backgroundColor($r('app.color.pc_overlay'))
          .borderRadius(20)
          .onClick(() => {
            this.onPiP();
          })
          .accessibilityText(rs('pip', '画中画'))

        // 播放/暂停 (与 Space 键共用 togglePlayPause: 播完点击 = 重播)
        Row() {
          SymbolGlyph(this.videoPlaying ? SYM_PAUSE : SYM_PLAY)
            .fontSize(18)
            .fontColor([Color.White])
        }
        .width(40)
        .height(40)
        .justifyContent(FlexAlign.Center)
        .backgroundColor($r('app.color.pc_overlay'))
        .borderRadius(20)
        .onClick(() => {
          this.onTogglePlayPause();
        })
        .accessibilityText(rs('play_pause', '播放/暂停'))

        // v5 契约 4.4 (坑 #87): 查看器顶栏下载管理入口 — Cover 在系统层, OpenSettings 的
        // modal 被压住 = 点了没反应; 改上抛 onOpenDownloads, 由 MediaViewer → MainWindow
        // 在 Cover Builder 同层 bindSheet (v2 铁律: 浮层用 Sheet)
        Text('⭳')
          .fontSize(20)
          .fontColor(Color.White)
          .width(40)
          .height(40)
          .textAlign(TextAlign.Center)
          .backgroundColor($r('app.color.pc_overlay'))
          .borderRadius(20)
          .margin({ right: 10 })
          .onClick(() => {
            this.onOpenDownloads();
          })
          .accessibilityText(rs('downloads', '下载管理'))

        // 关闭按钮 (右上角)
        Text('✕')
          .fontSize(22)
          .fontColor(Color.White)
          .width(40)
          .height(40)
          .textAlign(TextAlign.Center)
          .backgroundColor($r('app.color.pc_overlay'))
          .borderRadius(20)
          .onClick(() => {
            this.onClose();
          })
          .accessibilityText(rs('close', '关闭'))
      }
      .width('100%')
      // 显式顶定位: 本组件根 Stack 默认 alignContent=Center, 顶栏行无定位会渲染在窗口垂直居中
      // (拆分回归; y=24 与 V1 顶栏按钮 (y:24) 及 MediaViewer 文档关闭按钮 (y:24) 对齐)
      .position({ x: 0, y: 24 })
      .padding({ left: 12, right: 12 })
      .justifyContent(FlexAlign.End)
      // B4 控件自动隐藏: 播放中 3s 无操作淡出并禁用交互 (隐藏时 enabled=false 点击穿透);
      // R63-B1: 原 controlsVisible?Block:None — Block 语义阻塞【子节点】命中测试, 顶栏全部
      // 按钮 (复制/分享/保存/✕) 被挡死 (真机全点不了); 改 Transparent 与图片控制条
      // (ViewerImageControls) 同款 — 子节点恢复命中, 隐藏态由 enabled(false) 承担穿透。
      // 条带透传到舞台手势的竞态 (拖进度条同翻页/点按钮同播暂停) 由 MediaViewer 舞台
      // 手势的落点条带守卫兜住 (inVideoControlsBand), 不在本层再上 Block。
      .hitTestBehavior(HitTestMode.Transparent)
      .opacity(this.controlsVisible ? 1 : 0)
      .enabled(this.controlsVisible)
      .animation({ duration: 200, curve: Curve.EaseOut })

      // 失败卡 (播放失败: 封面 + 『播放失败』+ [重试]; 契约 §2.3 / UI §4.3 — 禁止只 toast 黑屏,
      // 舞台必须有内容; toast 由父组件保留; 缓冲/下载在途时让位转圈, 防重试瞬间旧卡闪断)
      if (this.playbackFailed && !this.buffering && !this.downloading) {
        Column() {
          // 封面 (PixelMap → 本地路径 → 深色占位 + ▶; 无论如何不许纯黑)
          Stack() {
            if (this.coverThumb !== undefined) {
              // Image(src: PixelMap): 官方语义 — 直接渲染内存位图 (免落盘/免重解码)
              Image(this.coverThumb)
                .width('100%')
                .height('100%')
                .objectFit(ImageFit.Contain)
            } else if (this.coverPath.length > 0) {
              Image(toFileUri(this.coverPath))
                .width('100%')
                .height('100%')
                .objectFit(ImageFit.Contain)
                // sourceSize: 官方语义 — 解码分辨率上限 (失败卡封面 252×158, 960 上限防整图解码浪费)
                .sourceSize({ width: 960, height: 960 })
            } else {
              Column() {
                Text('▶')
                  .fontSize(34)
                  .fontColor('#66FFFFFF')
              }
              .width('100%')
              .height('100%')
              .justifyContent(FlexAlign.Center)
              .backgroundColor('#FF141414')
            }
          }
          .width(252)
          .height(158)
          .borderRadius(10)
          .clip(true)
          Text(this.failMsg.length > 0 ? this.failMsg : rs('video_play_failed', '视频播放失败'))
            .fontSize(15)
            .fontColor(Color.White)
            .margin({ top: 14 })
          // 重试按钮 (重试 = 父组件复位播放决策标志后重走 DecisionGate; 与顶栏 ▶ 的
          // Error 态重播语义互为冗余入口)
          Text(rs('retry', '重试'))
            .fontSize(13)
            .fontColor(Color.White)
            .height(36)
            .padding({ left: 22, right: 22 })
            .textAlign(TextAlign.Center)
            .backgroundColor($r('app.color.pc_overlay'))
            .borderRadius(18)
            .margin({ top: 14 })
            .onClick(() => {
              this.onRetry();
            })
            .accessibilityText(rs('retry', '重试'))
          // v5 契约 4.2 (UI 手册 §2.2/§7): 本地文件存在时提供「用其他应用打开」 —
          // WebM/容器不支持时比重试有用 (系统可能有第三方播放器)
          if (this.localPath.length > 0) {
            Text(rs('open_with_other_app', '用其他应用打开'))
              .fontSize(13)
              .fontColor(Color.White)
              .height(36)
              .padding({ left: 22, right: 22 })
              .textAlign(TextAlign.Center)
              .backgroundColor($r('app.color.pc_overlay'))
              .borderRadius(18)
              .margin({ top: 10 })
              .onClick(() => {
                this.onOpenExternal();
              })
              .accessibilityText(rs('open_with_other_app', '用其他应用打开'))
          }
        }
        .padding({ left: 26, right: 26, top: 18, bottom: 18 })
        .backgroundColor($r('app.color.pc_overlay'))
        .borderRadius(18)
        .position({ x: '50%', y: '50%' })
        .translate({ x: '-50%', y: '-50%' })
      }

      // 全量下载指示 (流式失败 → 全量下载兜底: 转圈 + 『下载中 37%』; UI §4.3 —
      // 未缓存视频 3s 内必须出现进度或画面, 禁止无状态黑屏)
      if (this.downloading) {
        Column() {
          // LoadingProgress: 官方语义 — 系统加载指示 (内置转圈动画自动循环; width/height 控尺寸, color 设色; 同 TGButton 口径)
          LoadingProgress()
            .width(36)
            .height(36)
            .color(Color.White)
          Text(this.downloadLabel())
            .fontSize(12)
            .fontColor(Color.White)
            .margin({ top: 8 })
        }
        .padding({ left: 24, right: 24, top: 16, bottom: 16 })
        .backgroundColor($r('app.color.pc_overlay'))
        .borderRadius(16)
        .position({ x: '50%', y: '50%' })
        .translate({ x: '-50%', y: '-50%' })
      } else if (this.buffering) {
        // 缓冲指示 (流式加载 Loading 状态: 转圈 + 半透明提示)
        Column() {
          LoadingProgress()
            .width(36)
            .height(36)
            .color(Color.White)
          Text(rs('buffering', '缓冲中…'))
            .fontSize(12)
            .fontColor(Color.White)
            .margin({ top: 8 })
        }
        .padding({ left: 24, right: 24, top: 16, bottom: 16 })
        .backgroundColor($r('app.color.pc_overlay'))
        .borderRadius(16)
        .position({ x: '50%', y: '50%' })
        .translate({ x: '-50%', y: '-50%' })
      }

      // 视频进度条 + 时间 (底部, tdesktop 全屏进度; 06-3 章节刻度叠加在轨道上)
      Column() {
        Stack({ alignContent: Alignment.Center }) {
          // 06-5 缓冲条 (水位 = downloaded_prefix 映射时间; tdesktop 全屏播放器同款分层):
          // 底层未播轨自绘 (Slider trackColor 置透明, 轨道三层全部自绘, 防缓冲信息有无切换时
          // 轨道色条件跳变); 缓冲段 0..水位 浅色, 已播部分由 Slider 白色覆盖其上 (先绘 = 被后绘 Slider 盖住)
          Row()
            .width('92%')
            .height(3)
            .borderRadius(1.5)
            .backgroundColor('#40FFFFFF')
            .hitTestBehavior(HitTestMode.Transparent)
          if (this.videoBufferedMs > 0 && this.videoDur > 0) {
            Row() {
              Column()
                .width(this.bufferPct() + '%')
                .height(3)
                .borderRadius(1.5)
                .backgroundColor('#59FFFFFF')
            }
            .width('92%')
            .height(3)
            .hitTestBehavior(HitTestMode.Transparent)
          }
          Slider({
            value: this.videoPos,
            min: 0,
            max: Math.max(1, this.videoDur),
            style: SliderStyle.OutSet,
          })
            .width('92%')
            .height(20)
            .trackThickness(3)
            .trackColor(Color.Transparent)
            .selectedColor(Color.White)
            .blockColor('#FFFFFF')
            // V4 坑 #54: 时长未知 (dur=0, 流式前缀未解析出 duration) → 禁用拖动
            .enabled(this.controlsVisible && this.videoDur > 0)
            .onChange((v: number, mode: SliderChangeMode) => {
              if (mode === SliderChangeMode.Moving || mode === SliderChangeMode.Click) {
                this.onSeek(v);
              }
            })
          this.chapterTicks()
          // 06-3a 悬停 tooltip (刻度上方, 仅悬停刻度时渲染; 位置由 tooltipX 折算, 内容=时间点+标题)
          if (this.hoveredChapterMs > 0) {
            this.chapterTooltip()
          }
          // 06-4 悬停层: 透明全宽层覆盖进度条 (HitTestMode.Transparent 与章节刻度同款 —
          // 自身收悬停/鼠标移动, 点击仍穿透给 Slider seek)。坐标换算:
          // MouseEvent.windowX (窗口相对 vp) − Area.globalPosition.x (层窗口相对 vp) = 层内 x
          Column()
            .width('92%')
            .height(20)
            .hitTestBehavior(HitTestMode.Transparent)
            .onAreaChange((_o: Area, n: Area) => {
              const gp = n.globalPosition;
              const w = typeof n.width === 'number' ? n.width : 0;
              // Position.x 声明为 number | string (vp 数值或 '…vp' 字符串), 统一收窄为 vp 数值
              if (gp !== undefined && gp.x !== undefined) {
                this.hoverLayerX = typeof gp.x === 'number' ? gp.x : (typeof gp.x === 'string' ? parseFloat(gp.x) : 0);
              }
              if (w > 0) this.hoverLayerW = w;
            })
            .onHover((h: boolean) => {
              if (!h && this.controlsVisible) {
                this.onHoverEnd();
              }
            })
            .onMouse((e: MouseEvent) => {
              if (e.action === MouseAction.Move && this.controlsVisible &&
                this.hoverLayerW > 0 && this.videoDur > 0) {
                const f: number = Math.min(1, Math.max(0,
                  (e.windowX - this.hoverLayerX) / this.hoverLayerW));
                this.onHoverSeek(f * this.videoDur);
              }
            })
          // 06-4 悬停帧预览气泡 (悬停中 + 帧已抽得 + 控件可见时渲染; 位置由 previewX 折算,
          // translate 上移贴进度条顶, 与章节 tooltip 同范式; 帧由父组件 AVImageGenerator 抽取)
          if (this.hoverMs > 0 && this.hoverFrame !== undefined && this.controlsVisible) {
            Column({ space: 4 }) {
              // Image(src: PixelMap): 官方语义 — 直接渲染内存位图 (免落盘/免重解码); 帧由父组件抽帧缓存, 切段/关闭整体释放
              Image(this.hoverFrame)
                .width(144)
                .height(80)
                .objectFit(ImageFit.Contain)
                .borderRadius(6)
              Text(this.fmtMs(this.hoverMs))
                .fontSize(11)
                .fontColor(Color.White)
            }
            .padding({ left: 6, right: 6, top: 5, bottom: 5 })
            .backgroundColor($r('app.color.pc_overlay'))
            .borderRadius(8)
            .position({ x: this.previewX(), y: 0 })
            .translate({ x: '-50%', y: '-130%' })
          }
        }
        .width('100%')
        Row() {
          Text(this.fmtMs(this.videoPos))
            .fontSize(11)
            .fontColor(Color.White)
          Blank()
          // 静音按钮 (保留在底栏; 音量滑杆 R6-9 移到右缘竖放 — 原横向贴底与舞台横滑翻页
          // 手势区完全重合, 拖音量会误触翻页/被翻页手势抢走)
          Row() {
            SymbolGlyph(this.videoMuted || this.videoVolume === 0 ? SYM_SPEAKER_SLASH : SYM_SPEAKER_WAVE)
              .fontSize(14)
              .fontColor([Color.White])
          }
          .width(28)
          .height(28)
          .justifyContent(FlexAlign.Center)
          .backgroundColor($r('app.color.pc_overlay'))
          .borderRadius(14)
          .margin({ right: 6 })
          .onClick(() => {
            this.onToggleMute();
          })
          .accessibilityText(rs('ring_off', '静音'))
          // 倍速按钮: 循环 1x → 1.25x → 1.75x → 2x → 3x → 0.5x → 0.75x → 1x (与父组件 SPEEDS 七档一致)
          Text(this.speedLabel)
            .fontSize(12)
            .fontColor(Color.White)
            .width(44)
            .height(24)
            .textAlign(TextAlign.Center)
            .borderRadius(12)
            .backgroundColor($r('app.color.pc_overlay'))
            .margin({ right: 12 })
            .onClick(() => {
              this.onSpeedClick();
            })
          // 右侧显示剩余时间 (tdesktop -MM:SS); V4 坑 #54: 时长未知显示「加载时长…」
          if (this.videoDur > 0) {
            Text('-' + this.fmtMs(Math.max(0, this.videoDur - this.videoPos)))
              .fontSize(11)
              .fontColor(Color.White)
          } else {
            Text(rs('video_duration_loading', '加载时长…'))
              .fontSize(11)
              .fontColor(Color.White)
          }
        }
        .width('92%')
      }
      .width('100%')
      .alignItems(HorizontalAlign.Center)
      // V4 坑 #45 → R6-8 真机实锤修正: position 只认 {x,y} 键, bottom 属 Edges 体系 —
      // 混写被运行期静默丢弃且 y 缺省 0 → 整条底栏钉到页面顶部 ("全屏控件全在最上面")。
      // markAnchor 左下角贴父容器底缘, 上移 16vp (真机已验证的角标范式)
      .position({ x: 0, y: '100%' })
      .markAnchor({ x: 0, y: '100%' })
      .offset({ y: -16 })
      // R6-9: 底栏命中 — 原根 Transparent 透传下, 底栏区域的横滑同时命中舞台 PanGesture
      // (翻页) 与 Slider (拖动) 竞态, 故曾上 Block; R63-B1 实锤 Block 阻塞【子节点】命中,
      // Slider/静音/倍速全死 → 改 Transparent (同顶栏/图片控制条), 竞态改由 MediaViewer
      // 舞台手势落点条带守卫 (inVideoControlsBand) 承担; 隐藏态 enabled(false) 穿透。
      .hitTestBehavior(HitTestMode.Transparent)
      // B4 控件自动隐藏: 与顶部控制条同步淡出/禁用 (进度条/音量/倍速一并隐藏)
      .opacity(this.controlsVisible ? 1 : 0)
      .enabled(this.controlsVisible)
      .animation({ duration: 200, curve: Curve.EaseOut })

      // R6-9: 音量竖条 (右缘垂直居中) — direction(Vertical)+reverse(true) 值大在上;
      // 竖滑方向与舞台横滑翻页 (水平为主判定) 垂直, 彻底避开手势竞态; 静音时禁用
      Slider({
        value: this.videoMuted ? 0 : this.videoVolume,
        min: 0,
        max: 100,
        style: SliderStyle.OutSet,
        direction: Axis.Vertical,
        reverse: true,
      })
        .width(40)
        .height(140)
        .trackThickness(3)
        .selectedColor(Color.White)
        .trackColor('#59FFFFFF')
        .blockColor('#FFFFFF')
        .enabled(!this.videoMuted && this.controlsVisible)
        .onChange((v: number, mode: SliderChangeMode) => {
          if (mode === SliderChangeMode.Moving || mode === SliderChangeMode.Click) {
            this.onVolumeChange(v);
          }
        })
        .position({ x: '100%', y: '50%' })
        .markAnchor({ x: '100%', y: '50%' })
        .offset({ x: -28 })
        .opacity(this.controlsVisible && !this.videoMuted ? 1 : 0)
        .animation({ duration: 200, curve: Curve.EaseOut })
        .accessibilityText(rs('volume', '音量'))
    }
    .width('100%')
    .height('100%')
    // 舞台手势让位 (契约 §2.5 查看器相册 / UI §4.3 视频): 缩放=1 横滑翻页、捏合 1-3x、单击
    // 暂停均绑在下方 XComponent 容器 (MediaViewer 手势树); 本控制层根必须 Transparent —
    // Default 会阻塞兄弟节点触摸, XComponent 永远收不到手势; 按钮/滑杆为子节点 (Default)
    // 自身截获点击, 不受透传影响; onTouch/onMouse 收 B4 显隐 (Transparent 自身及子节点仍响应)
    .hitTestBehavior(HitTestMode.Transparent)
    // B4 控件自动隐藏: 触摸按下/拖动 → 恢复显示并重置 3s 计时 (Move 覆盖拖动滑杆场景 —
    // 手指按住拖动进度/音量滑杆 >3s 不中断; 触摸不消费, 不影响下层点击)
    .onTouch((event: TouchEvent) => {
      if (event.type === TouchType.Down || event.type === TouchType.Move) {
        this.showControls();
      }
    })
    .onMouse((event: MouseEvent) => {
      if (event.action === MouseAction.Move || event.action === MouseAction.Press) {
        this.showControls();
      }
    })
    // B4 J/L seek: 后退/前进 10s (tdesktop 语义)。本组件可聚焦: 点击查看器后获焦,
    // 未消费的键返回 false 冒泡到 MediaViewer 根 (←/→/Space/Esc 等快捷键链路不受影响)
    .focusable(true)
    .focusOnTouch(true)
    .onBlur(() => {
      // 失焦清空 Ctrl 修饰 (与 MediaViewer 根 onBlur 清 keyMods 同范式): 失焦时 KeyUp 丢失,
      // ctrlHeld 卡 true 会使随后的 J/L seek 被误判为 Ctrl+J/L 组合 (全局快捷键) 而失效
      this.ctrlHeld = false;
    })
    .onKeyEvent((event: KeyEvent): boolean => {
      if (event.type === KeyType.Down) {
        // Ctrl 修饰跟踪: Ctrl+J/Ctrl+L 是 MainWindow 全局快捷键 (联系人/锁屏), J/L seek 不劫持组合键
        if (event.keyCode === 2072 || event.keyCode === 2073) { // CtrlLeft/CtrlRight
          this.ctrlHeld = true;
        }
        if (!this.ctrlHeld) {
          if (event.keyCode === 2026) { // KeyCode.KEYCODE_J: 后退 10s
            this.onSeek(Math.max(0, this.videoPos - 10000));
            return true;
          }
          if (event.keyCode === 2028) { // KeyCode.KEYCODE_L: 前进 10s
            if (this.videoDur > 0) { // 时长未知 (未加载/加载失败) 不 seek, 冒泡给上层
              this.onSeek(Math.min(Math.max(1, this.videoDur), this.videoPos + 10000));
              return true;
            }
          }
        }
      } else if (event.type === KeyType.Up) {
        if (event.keyCode === 2072 || event.keyCode === 2073) {
          this.ctrlHeld = false;
        }
      }
      return false;
    })
  }
}

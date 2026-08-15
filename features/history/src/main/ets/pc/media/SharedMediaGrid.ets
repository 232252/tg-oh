import { TGMessage, MessageType, createDefaultMessage, rs } from '@tgoh/core';
import { MediaStore, ImageDecodeCache } from '@tgoh/core';
import { toFileUri } from '@tgoh/utils';
import { SYM_CAMERA, SYM_FILM, SYM_PLAY, SYM_ARROW_UP, SYM_FORWARD, SYM_TRASH } from '@tgoh/uicomponents';
import { SharedMediaDataSource } from '@tgoh/core';
// F24 解码级图片缓存: 本文件仅类型引用 image.PixelMap, 实际解码 API 调用全部收敛于
// ImageDecodeCache (commons/core MediaStore.ets:1222, 批注已齐) — 本文件无 @kit.ImageKit 调用点
import { image } from '@kit.ImageKit';

/**
 * 共享媒体 - 媒体网格 (从 SharedMediaPanel.ets 拆出, 单一职责)
 * - Grid + LazyForEach 缩略图网格 (Grid 自带滚动, 移除 Scroll+固定高度全量渲染)
 * - 列数 3↔4↔5 随 Ctrl+滚轮/Ctrl± 调整 (gridCols 状态本组件持有)
 * - 缩略图: 优先 thumbFileId (仅 Photo 允许回退本体; 视频无缩略图显示 SYM_FILM 占位,
 *   避免为网格封面全量下载数百 MB 视频文件); 下载任务事件 thumbTick 自增驱动重渲染
 * - 缩略图解码级 LRU (R55 F24): 网格项渲染拆入 SharedMediaThumbItem, 图源命中
 *   ImageDecodeCache (fileId→PixelMap LRU 64) 直接渲染免解码, 与 TGPhotoBubble (R53 F18) 同款接线
 * - scroller 由父组件传入 (日期定位 scrollToIndex 定位到结果首项)
 * - 抢焦点仅面板首次出现 (onGridAppeared 上抛, 父组件 gridFocused 守卫防 loading 重建反复抢焦点)
 * - 网格项右键菜单 (跳消息/转发/删除, PC_43): 动作经回调 (onJumpToMessage/onForward/onDelete) 上抛,
 *   与语音行右键菜单同款 (父组件接线 forwardVoice/confirmVoiceDelete 即复用既有转发/删除逻辑)
 */
@ComponentV2
export struct SharedMediaGrid {

  @Param ds: SharedMediaDataSource = new SharedMediaDataSource();
  /** 网格滚动器 (父组件持有, 跳转后 scrollToIndex 定位到结果首项) */
  @Param scroller: Scroller = new Scroller();
  /** 缩略图下载事件计数 (父组件 @Local 单向同步: 自增经 @Param 下行到 SharedMediaThumbItem,
   *  @Monitor('tick') 重查缓存/路径 — 缩略图落盘立即显示, 消除占位图永不刷新的"加载慢"观感) */
  @Param thumbTick: number = 0;
  /** Grid 首次出现回调 (父组件抢一次键盘焦点, 防 loading 重建 Grid 反复触发 onAppear 打断搜索输入) */
  @Param onGridAppeared: () => void = () => {};
  /** 网格项点击 (父组件: 直接 MediaViewerSession.open 开查看器 — 契约 §2.2 不再先下载后打开,
   *  未下载项 path='' + fileId>0 合法入列, 由查看器侧下载按钮/流式接管) */
  @Param onOpenMedia: (m: TGMessage) => void = () => {};
  /** 网格项右键菜单「跳消息」(父组件: History.jumpToMessage 定位, 与语音行回调同款) */
  @Param onJumpToMessage: (m: TGMessage) => void = () => {};
  /** 网格项右键菜单「转发」(父组件: 拉起 ForwardPanel 浮层) */
  @Param onForward: (m: TGMessage) => void = () => {};
  /** 网格项右键菜单「删除」(父组件: 撤回/仅本端确认对话框 + 重载列表) */
  @Param onDelete: (m: TGMessage) => void = () => {};
  /** 滚动到底加载下一页 */
  @Param onLoadMore: () => void = () => {};

  /** 媒体网格列数 (Ctrl+滚轮/Ctrl± 3↔4↔5, 默认 3) */
  @Local gridCols: number = 3;
  /** 按下中的修饰键集合 (Ctrl± 键盘判定, 与 MediaViewer/MainWindow keyMods 同写法) */
  private gridKeyMods: Set<number> = new Set<number>();
  /** 最近一次被本组件消费的按键码 (KeyUp 配对消费: 已消费按键的抬起事件不再漏泡) */
  private gridKeyConsumed: number = 0;
  private static readonly GRID_COLS: number[] = [3, 4, 5];

  /** 网格缩略图项 (解码级 LRU 接线拆入 SharedMediaThumbItem: 命中 ImageDecodeCache 免解码,
   *  thumbTick 经 @Param 下行 + @Monitor('tick') 监听 — 下载事件自增 → 重查缓存/路径, 缩略图落盘立即显示) */
  @Builder
  thumbItem(m: TGMessage) {
    SharedMediaThumbItem({
      m: m,
      tick: this.thumbTick,
      onOpenMedia: this.onOpenMedia
    })
  }

  /** 网格项右键菜单: 跳消息 + 转发 + 删除 (PC_43; 动作经回调上抛, 由父组件接线) */
  @Builder
  gridMenu(m: TGMessage) {
    Menu() {
      MenuItem({ content: rs('shared_jump_msg', '跳消息'), startIcon: SYM_ARROW_UP })
        .onClick(() => { this.onJumpToMessage(m); })
      MenuItem({ content: rs('forward', '转发'), startIcon: SYM_FORWARD })
        .onClick(() => { this.onForward(m); })
      MenuItem({ content: rs('delete', '删除'), startIcon: SYM_TRASH })
        .onClick(() => { this.onDelete(m); })
    }
  }

  /** 网格列模板 (3/4/5 列, gridCols @Local 驱动) */
  private gridTemplate(): string {
    return '1fr '.repeat(this.gridCols).trim();
  }

  /** Ctrl+滚轮 → 列数 3↔4↔5 限幅 (MediaViewer onAxisEvent 同款取步长; 非 Ctrl 直接放行滚动)。
   *  返回 true 表示已消费事件 (防改列数时网格同时纵向滚动) */
  private onGridAxis(event: AxisEvent): boolean {
    if (event.getModifierKeyState === undefined || !event.getModifierKeyState(['Ctrl'])) return false;
    const step: number = event.scrollStep ?? event.getVerticalAxisValue();
    if (step === 0) return false;
    this.stepGridCols(step > 0 ? 1 : -1);
    return true;
  }

  /** 网格列数 ±1 (3↔4↔5 限幅, Ctrl+滚轮 / Ctrl± 键盘共用) */
  private stepGridCols(dir: number): void {
    const idx: number = SharedMediaGrid.GRID_COLS.indexOf(this.gridCols);
    if (dir > 0) {
      this.gridCols = SharedMediaGrid.GRID_COLS[Math.min(SharedMediaGrid.GRID_COLS.length - 1, idx + 1)];
    } else {
      this.gridCols = SharedMediaGrid.GRID_COLS[Math.max(0, idx - 1)];
    }
  }

  /** 网格键盘 Ctrl± 缩放列数 (=/+ 放大, - 缩小; 键码: =2058 +2066 小键盘+2116 -2057 小键盘-2115)。
   *  返回 true 表示已消费, 未处理按键放行冒泡 (MainWindow 全局快捷键不受影响);
   *  已消费按键的抬起事件配对消费 (gridKeyConsumed), 完整按压周期不漏泡。 */
  private onGridKey(event: KeyEvent): boolean {
    const code: number = event.keyCode;
    if (event.type === KeyType.Down) {
      this.gridKeyMods.add(code);
    } else if (event.type === KeyType.Up) {
      this.gridKeyMods.delete(code);
      // 已消费按键的 KeyUp 同样返回 true (与按下配对; 未消费按键放行, MainWindow 修饰键跟踪不受影响)
      if (this.gridKeyConsumed === code) {
        this.gridKeyConsumed = 0;
        return true;
      }
      return false;
    } else {
      return false;
    }
    const ctrl: boolean = this.gridKeyMods.has(2072) || this.gridKeyMods.has(2073); // CtrlLeft/CtrlRight
    if (!ctrl) return false;
    if (code === 2058 || code === 2066 || code === 2116) { // Ctrl+=/+: 放大
      this.gridKeyConsumed = code;
      this.stepGridCols(1);
      return true;
    }
    if (code === 2057 || code === 2115) { // Ctrl+-: 缩小
      this.gridKeyConsumed = code;
      this.stepGridCols(-1);
      return true;
    }
    return false;
  }

  build() {
    // 媒体网格 (缩略图, LazyForEach 虚拟化; Grid 自带滚动, 移除原 Scroll+固定高度全量渲染)
    // 列数 3↔4↔5 随 Ctrl+滚轮调整 (gridCols @Local 驱动, 本组件持有)
    // scroller 绑定父组件传入 gridScroller (跳转后 scrollToIndex 定位到结果首项)
    Grid(this.scroller) {
      LazyForEach(this.ds, (m: TGMessage) => {
        GridItem() {
          this.thumbItem(m)
        }
        // 网格项右键菜单 (跳消息/转发/删除, 动作经回调上抛; 与语音行右键菜单同款)
        // R6-09: ResponseType 非位标志 (RightClick=0, LongPress=1), RightClick|LongPress 位或恒等 LongPress
        // → 桌面右键不触发。触屏长按与桌面右键双绑必须链式两次 bindContextMenu
        // (TGChatHeader/GifGrid/StickerGrid/TGPollBubble 同款范式), 桌面右键 + 触屏长按都出菜单
        .bindContextMenu(this.gridMenu(m), ResponseType.RightClick)
        .bindContextMenu(this.gridMenu(m), ResponseType.LongPress)
      }, (m: TGMessage) => String(m.id))
    }
    .columnsTemplate(this.gridTemplate())
    .columnsGap(4)
    .rowsGap(4)
    // Ctrl± 键盘缩放 — 网格可聚焦并在出现时抢焦点 (仅媒体网格 tab; 参照 MediaViewer focusable+requestFocus 范式)
    .id('sharedMediaGrid')
    .focusable(true)
    .onKeyEvent((event: KeyEvent) => {
      return this.onGridKey(event);
    })
    .onAppear(() => {
      // 仅面板首次出现抢一次焦点 (loading 结束重建 Grid 会再次触发 onAppear,
      // 不再抢, 避免打断搜索框输入 / 切 tab 后强制抢焦点) — 守卫状态在父组件
      this.onGridAppeared();
    })
    .onBlur(() => {
      // 失焦清空修饰键集合与消费配对标记 (防 Ctrl 在网格外松开后 KeyUp 不送达 → 粘滞误判 Ctrl 组合)
      this.gridKeyMods.clear();
      this.gridKeyConsumed = 0;
    })
    .width('100%')
    .layoutWeight(1)
    .cachedCount(8)
    // Ctrl+滚轮调整列数 (MediaViewer onAxisEvent 同款取步长; 非 Ctrl 滚轮不拦截; 与 onGridKey 共用 stepGridCols 限幅)
    .onAxisEvent((event: AxisEvent) => {
      return this.onGridAxis(event);
    })
    .onReachEnd(() => { this.onLoadMore(); })
  }
}

/**
 * 网格缩略图项 (从 SharedMediaGrid.thumbItem 拆出, 承载解码级 LRU 接线 R55 F24):
 * - F18 16.4 图片解码 LRU: 图源优先查 ImageDecodeCache (fileId→PixelMap, LRU 64) — 命中直接
 *   渲染 PixelMap, 免每次滚回视口 sourceSize 重新解码磁盘文件 (千条媒体群滚动反复解码的
 *   卡顿/GC 压力源, 与 TGPhotoBubble R53 F18 同款接线)
 * - 未命中: 异步 decode (解码尺寸 = 显示预算 ×2, 对齐旧 sourceSize 240) 后回填, 解码期间
 *   维持路径渲染, 失败不缓存回占位 (不阻塞 UI)
 * - 守卫: decodeSeq 在消息/路径刷新时递增, 在途 decode 完成按序作废 (防缩略图落盘瞬间
 *   路径切换旧结果串图); 组件滚出视口销毁后在途回填 @Local 无副作用
 * - tick @Monitor('tick'): 父网格 thumbTick 下载事件自增 → 重查缓存/路径 (缩略图落盘立即显示,
 *   保持原「thumbTick 依赖重渲染」语义)
 * - 缓存键内容寻址 (TDLib fileId 恒同内容); 多账号清空由 ImageDecodeCache.reset 统一负责
 *   (已接线 MediaStore.dispose, 本组件无需感知账号)
 */
@ComponentV2
struct SharedMediaThumbItem {
  /** 网格项消息 (LazyForEach 键 String(m.id): 同键不换消息; 换会话整表重载 → onDataReloaded
   *  重建实例走 aboutToAppear, 无残留) */
  @Param m: TGMessage = createDefaultMessage(0, '', false);
  /** 下载事件计数 (父网格 thumbTick 单向同步; @Monitor('tick') 变化 → 重查缓存/路径, 缩略图落盘即显) */
  @Param tick: number = 0;
  /** 网格项点击 (透传父网格 onOpenMedia → 父组件 MediaViewerSession.open 直接开查看器:
   *  契约 §2.2 不再先下载后打开, 未下载项 path='' + fileId>0 合法入列, 由查看器侧
   *  下载按钮 (照片/文档) / 流式+降级全量 (视频) 接管) */
  @Param onOpenMedia: (m: TGMessage) => void = () => {};
  /** F18 16.4: 缓存命中回填的解码结果 (undefined=未命中/不可缓存, 维持路径渲染) */
  @Local cachedPm: image.PixelMap | undefined = undefined;
  /** 解码回填守卫序号 (消息/路径刷新递增, 在途 decode 按序作废, 防串图) */
  private decodeSeq: number = 0;

  aboutToAppear(): void {
    this.refreshThumb();
  }

  /** 下载事件到达 (thumbTick 自增): 重查缓存/路径 — 缩略图落盘 → 路径就绪 → 解码入缓存 → 回填渲染 */
  @Monitor('tick')
  private onTickChange(): void {
    this.refreshThumb();
  }

  /** 按当前消息重置解码态并重查缓存 (aboutToAppear / tick 变化共用) */
  private refreshThumb(): void {
    this.cachedPm = undefined;
    this.ensureCachedImage();
  }

  /** 网格封面路径 (与拆出前父网格 thumbPath 同逻辑: 优先 thumbFileId, 仅 Photo 允许回退本体;
   *  视频无缩略图 → '' 走 SYM_FILM 占位, 避免为网格封面全量下载数百 MB 视频文件) */
  private thumbPath(): string {
    if (this.m.thumbFileId > 0) {
      const t = MediaStore.getInstance().getLocalPath(this.m.thumbFileId);
      if (t.length > 0) return t;
    }
    if (!this.m.mediaFileRef || this.m.mediaFileRef.tdFileId <= 0) return '';
    return MediaStore.getInstance().getLocalPath(this.m.mediaFileRef.tdFileId);
  }

  /** 当前路径对应的 TDLib fileId (解码缓存键, 内容寻址: 同 fileId 恒同内容):
   *  缩略图路径 → thumbFileId; 照片本体路径 → 本体 fileId; 其余 (视频无缩略图路径等,
   *  不可图片解码) → 0 跳过缓存, 维持原路径渲染 */
  private currentFid(path: string): number {
    if (this.m.thumbFileId > 0) {
      if (MediaStore.getInstance().getLocalPath(this.m.thumbFileId) === path) return this.m.thumbFileId;
    }
    if (this.isPhoto(this.m) && this.m.mediaFileRef && this.m.mediaFileRef.tdFileId > 0) {
      if (MediaStore.getInstance().getLocalPath(this.m.mediaFileRef.tdFileId) === path) return this.m.mediaFileRef.tdFileId;
    }
    return 0;
  }

  private isPhoto(m: TGMessage): boolean {
    return m.mediaType === MessageType.Photo;
  }

  private isVideo(m: TGMessage): boolean {
    return m.mediaType === MessageType.Video;
  }

  /**
   * F18 16.4 图片解码 LRU 查询/回填: 命中 ImageDecodeCache 直接回填渲染 (免解码);
   * 未命中异步 decode (解码预算 240×240 = 显示 ~120vp × 2, 对齐旧 sourceSize 240) 后回填,
   * 失败不缓存维持路径渲染。守卫: decodeSeq 在 refreshThumb 递增, 在途结果按序作废。
   */
  private async ensureCachedImage(): Promise<void> {
    const seq = ++this.decodeSeq;
    const path = this.thumbPath();
    if (path.length === 0) {
      this.cachedPm = undefined;
      return;
    }
    const fid = this.currentFid(path);
    if (fid <= 0) {
      this.cachedPm = undefined;
      return;
    }
    const cache = ImageDecodeCache.getInstance();
    const hit = cache.get(fid);
    if (hit !== undefined) {
      this.cachedPm = hit;
      return;
    }
    const pm = await cache.decode(path, fid, 120);
    if (seq !== this.decodeSeq) return;   // 期间已刷新图源/复用: 丢弃旧解码结果 (防串图)
    this.cachedPm = pm;
  }

  /** 渲染图源: 缓存命中 → PixelMap (免解码); 未命中 → 本地路径 (toFileUri 规范 URI, 同旧行为) */
  private imageSrc(): image.PixelMap | string {
    return this.cachedPm !== undefined ? this.cachedPm : toFileUri(this.thumbPath());
  }

  build() {
    Stack() {
      // tick 依赖: 下载任务事件自增经 @Monitor('tick') 下行重查缓存/路径 (缩略图落盘立即显示, 不再停留占位图标)
      if (this.cachedPm !== undefined || this.thumbPath().length > 0) {
        // 图源优先缓存 PixelMap (命中免 sourceSize 重复解码; sourceSize 仅对路径源生效,
        // PixelMap 已解码不受影响, 保留无副作用 — TGPhotoBubble R53 F18 同款)
        Image(this.imageSrc())
          .width('100%')
          .height('100%')
          .objectFit(ImageFit.Cover)
          // 共享媒体网格缩略图降采样 (格 ~100vp → 200px @2x)
          .sourceSize({ width: 240, height: 240 })
      } else {
        Column() {
          // 类型图标: 🖼 → SYM_CAMERA; 🎬 → SYM_FILM
          if (this.isPhoto(this.m)) {
            SymbolGlyph(SYM_CAMERA)
              .fontSize(20)
          } else {
            SymbolGlyph(SYM_FILM)
              .fontSize(20)
          }
        }
        .width('100%')
        .height('100%')
        .justifyContent(FlexAlign.Center)
        .backgroundColor($r('app.color.pc_hover'))
      }
      if (this.isVideo(this.m)) {
        // 播放图标覆盖层 (全格容器居中: 原百分比 position 在 3/4/5 列可变格宽下无法精确居中,
        // 列数变化时图标漂移 — 改容器居中, 与 TGVideoCoverView 播放钮同款范式)
        Column() {
          SymbolGlyph(SYM_PLAY)
            .fontSize(16)
            .fontColor([$r('app.color.pc_selected_text')])
        }
        .width('100%')
        .height('100%')
        .justifyContent(FlexAlign.Center)
        // 播放图标不拦截点击 (点击统一走外层 Stack onClick)
        .hitTestBehavior(HitTestMode.None)
      }
    }
    .width('100%')
    .height(90)
    .borderRadius(4)
    .clip(true)
    .backgroundColor($r('app.color.pc_hover'))
    // 点击统一挂 Stack: 占位块分支与图片分支都走 openMedia (原仅图片分支有 onClick)
    .onClick(() => {
      this.onOpenMedia(this.m);
    })
  }
}

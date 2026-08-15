import { MediaViewerSession } from '@tgoh/video';
import { Logger } from '@tgoh/core';
import { display } from '@kit.ArkUI';

/** 诊断日志 (R64-1c: 舞台组件独立模块名; 原 MediaViewer 日志文本不变) */
const L: Logger = Logger.module('ViewerVideoStage');

/** 视频舞台尺寸 (坑 #10) — contain 布局计算结果 (宽/高 vp, 最小边 ≥1vp; ArkTS 禁内联对象字面量类型)。
 *  移自 MediaViewer.ets L27-31, R64-1c */
interface VideoStageSize {
  w: number;
  h: number;
}

/** 视频 XComponent surface 生命周期控制器 (范式同 system/PiPService.ets PipSurfaceController:
 *  ArkTS 禁止直接重赋值 XComponentController 方法 (arkts-no-method-reassignment),
 *  官方方式为继承覆盖 onSurfaceCreated — surface 就绪回调在此注入, 不再依赖 getXComponentSurfaceId 轮询;
 *  移自 MediaViewer.ets L33-46, R64-1c) */
class ViewerSurfaceController extends XComponentController {
  private onSurfaceCreatedHandler: ((surfaceId: string) => void) | undefined = undefined;
  setOnSurfaceCreatedHandler(cb: ((surfaceId: string) => void) | undefined): void {
    this.onSurfaceCreatedHandler = cb;
  }
  onSurfaceCreated(surfaceId: string): void {
    if (this.onSurfaceCreatedHandler) {
      this.onSurfaceCreatedHandler(surfaceId);
    }
  }
}

/**
 * PC 风媒体查看器 — 视频舞台 (从 MediaViewer.ets 移出, R64-1c)
 * 来源: MediaViewer.ets L2181-2240 (舞台尺寸/落点条带) + L2282-2374 (XComponent 容器/手势树/onTouch)
 * - XComponent 容器: 按媒体宽高比 contain 居中 (videoStageW/H), 最小边 ≥1vp (坑 #10);
 *   scale/translate 为视觉变换 (W1 容器缩放 1-3, 铁律 §1.4) — videoZoom/videoPanX/videoPanY
 *   由父组件 @Local 下行 (坑 #27 参与渲染必可追踪)
 * - 手势树: GestureGroup Exclusive 逐字保留 (双指捏合→父组件 clamp/重夹取; 单指
 *   videoZoom>1 平移 / <=1 横滑翻页; 单击播放/暂停) — 交互经 @Param 事件上抛,
 *   缩放/平移状态与播放器逻辑保留在 MediaViewer
 * - R63-B1 三件套 (videoPanStartY 字段 / inVideoControlsBand() / onTouch 记录落点 +
 *   条带守卫判定) 逐字保留 — 控制条 Transparent 后舞台手势与条内控件跨分支并存,
 *   落点条带守卫替代 Block 阻塞 (详见 docs/audit/r63/r63-device-bugs.md)
 * - surface 生命周期: 控制器随本组件持有 (坑 #11: onSurfaceCreated 主路径注入 +
 *   getXComponentSurfaceId 100ms×50 兜底轮询), 就绪经 onSurfaceReady 上抛父组件
 *   发起播放 (startSurfacePlayback); 父组件 retryVideo 无 surface 时自增 retryTick
 *   经 @Monitor 重起轮询; 5s 超时经 onSurfaceTimeout 上抛 (失败卡文案由父组件出)
 */
@ComponentV2
export struct ViewerVideoStage {

  // ===== 舞台几何/变换 (父组件 @Local 下行; 默认值防父初始化冲突) =====
  /** 查看器视口实测宽度 vp (根 Stack onAreaChange 回填; 舞台 contain 计算用) */
  @Param viewW: number = 0;
  /** 查看器视口实测高度 vp (舞台 contain 计算 + 控制条带判定共用) */
  @Param viewH: number = 0;
  /** 当前视频宽高比 (父组件 videoAspectRatio 产出: 媒体元数据, 缺省 16/9, 钳制 [0.35, 3]) */
  @Param aspect: number = 16 / 9;
  /** 视频容器缩放 1-3 (W1; .scale 直接消费) */
  @Param videoZoom: number = 1;
  /** 视频容器平移偏移 vp (W1; .translate 直接消费, 0 = 居中未平移) */
  @Param videoPanX: number = 0;
  @Param videoPanY: number = 0;
  /** 重试信号 (父组件 retryVideo 遇 surface 未就绪时自增 → @Monitor 重起 100ms×50 轮询) */
  @Param retryTick: number = 0;

  // ===== 事件上抛 (播放/状态逻辑保留在 MediaViewer) =====
  /** surface 就绪 (父组件: surfaceId 回填 + startSurfacePlayback; onSurfaceCreated 与轮询共用) */
  @Param onSurfaceReady: (surfaceId: string) => void = (surfaceId: string): void => {};
  /** 5s 兜底轮询超时 (父组件: 失败卡『无法创建播放画面, 请重试』, 禁止纯黑) */
  @Param onSurfaceTimeout: () => void = () => {};
  /** 捏合缩放 (pinchStartScale × event.scale 原始值; 父组件 clampVideoZoom + clampVideoPan) */
  @Param onZoom: (scale: number) => void = (scale: number): void => {};
  /** 平移 (panStart+offset 绝对目标; 父组件按视频宽高比边界 clampPan 后写回) */
  @Param onPan: (x: number, y: number) => void = (x: number, y: number): void => {};
  /** 横滑翻页 (父组件 nav; 边界不环绕由 nav 内守卫) */
  @Param onNav: (delta: number) => void = (delta: number): void => {};
  /** 单击播放/暂停 (父组件 togglePlayPause) */
  @Param onTogglePlayPause: () => void = () => {};

  /** 视频 XComponent surface 生命周期控制器 (surface 就绪回调在 aboutToAppear 注入) */
  private xcController: ViewerSurfaceController = new ViewerSurfaceController();
  /** R63-B1: 视频舞台触摸落点 windowY (onTouch Down 记录; 起手在控件条带内的横滑
   *  不翻页、Tap 不切播放 — 控制条改 Transparent 后 Slider/按钮与舞台手势跨分支
   *  并存, 落点条带守卫替代原 Block 阻塞 (Block 连子节点按钮一起杀死, 真机全点不了)。
   *  逐字保留, 详见 docs/audit/r63/r63-device-bugs.md */
  private videoPanStartY: number = -1;
  /** 捏合手势起点缩放 (PinchGesture scale 为相对手势起点的比例, 与起点相乘实现跨手势/轮滚缩放累积;
   *  移自 MediaViewer.ets L313-314 — 与照片舞台互斥共享字段安全, 拆分后各舞台独立持有) */
  private pinchStartScale: number = 1;
  /** PanGesture 起点平移 (手势开始瞬间记录, update 累加 offsetX/Y) */
  private panStartX: number = 0;
  private panStartY: number = 0;
  /** surface 兜底轮询定时器句柄 (aboutToDisappear 清理, 防组件销毁后回调触达) */
  private surfaceRetryTimer: number = -1;

  /** surface 就绪回调注入 (坑 #11 主路径; onSurfaceCreated 自带 surfaceId 直接上抛 —
   *  早于 onLoad 时即发起播放) */
  aboutToAppear(): void {
    this.xcController.setOnSurfaceCreatedHandler((sid: string): void => {
      if (sid.length > 0) {
        this.onSurfaceReady(sid);
      }
    });
  }

  /** 卸载 → 清理在途轮询定时器 (防幽灵回调) */
  aboutToDisappear(): void {
    if (this.surfaceRetryTimer >= 0) {
      clearTimeout(this.surfaceRetryTimer);
      this.surfaceRetryTimer = -1;
    }
  }

  /** 父组件重试信号 (retryVideo 遇 surface 未就绪): 重起 5s 兜底轮询 */
  @Monitor('retryTick')
  private onRetryTickChanged(): void {
    this.startSurfaceRetry(0);
  }

  /** surfaceId 兜底轮询 (坑 #11): onSurfaceCreated 为主路径注入, getXComponentSurfaceId 仅作
   *  100ms×50 (5s) 兜底; 超时 → 上抛 onSurfaceTimeout (父组件『无法创建播放画面, 请重试』失败卡,
   *  禁止纯黑/播放态死锁)。移自 MediaViewer.ets L1154-1171 (retrySurfaceId) */
  private startSurfaceRetry(count: number): void {
    if (count >= 50) {
      L.error('viewer surface timeout after 5s');
      this.onSurfaceTimeout();
      return;
    }
    this.surfaceRetryTimer = setTimeout(() => {
      this.surfaceRetryTimer = -1;
      const sid: string = this.xcController.getXComponentSurfaceId();
      if (sid.length > 0) {
        this.onSurfaceReady(sid);
      } else {
        this.startSurfaceRetry(count + 1);
      }
    }, 100);
  }

  // ==================== v3: 视频舞台尺寸 (坑 #10) / 封面 / 下载百分比 ====================

  /** 视频舞台尺寸 (坑 #10): 外层根 Stack 铺满 Cover, 内层 XComponent 按媒体宽高比 contain
   *  居中, 最小边 ≥ 1vp — 禁止 100% 宽高 + aspectRatio 并存 (surface 面积可能算成 0)。
   *  R6-8 (真机"正中一条黑线"实锤): viewW/viewH 唯一写入是 onAreaChange, Cover 打开时序
   *  未送达正值时恒 0 → 原实现钳出 1×1 黑点舞台。补 display 尺寸兜底 (全屏 Cover ≈ 屏幕大小) */
  private fallbackViewVp(): number[] {
    try {
      const d = display.getDefaultDisplaySync();
      const density = d.densityPixels > 0 ? d.densityPixels : 1;
      return [d.width / density, d.height / density];
    } catch (e) {
      return [0, 0];
    }
  }

  private videoStageFit(): VideoStageSize {
    let vw: number = this.viewW;
    let vh: number = this.viewH;
    if (vw <= 0 || vh <= 0) {
      const fb = this.fallbackViewVp();
      if (vw <= 0 && fb[0] > 0) vw = fb[0];
      if (vh <= 0 && fb[1] > 0) vh = fb[1];
    }
    if (vw <= 0) vw = 1;
    if (vh <= 0) vh = 1;
    const r: number = this.aspect;
    let w: number = vw;
    let h: number = vw / r;
    if (h > vh) {
      h = vh;
      w = vh * r;
    }
    if (w < 1) w = 1;
    if (h < 1) h = 1;
    const s: VideoStageSize = { w: w, h: h };
    return s;
  }

  private videoStageW(): number {
    return this.videoStageFit().w;
  }

  private videoStageH(): number {
    return this.videoStageFit().h;
  }

  /** R63-B1: 落点是否在视频控制条带内 (顶栏 y<64 / 底栏 y>viewH-130, 含余量) —
   *  控制条 Transparent 后舞台手势与条内控件跨分支并存, 起手在条带内的 Tap/横滑
   *  归控件 (按钮/Slider), 舞台不播暂停/不翻页; 控件隐藏时触摸必先经根 onTouch
   *  showControls (按下即可见), 故纯落点判定已覆盖隐藏瞬间场景。
   *  逐字保留, 详见 docs/audit/r63/r63-device-bugs.md */
  private inVideoControlsBand(globalY: number): boolean {
    if (globalY < 64) {
      return true;
    }
    if (this.viewH > 0 && globalY > this.viewH - 130) {
      return true;
    }
    return false;
  }

  build() {
    // ===== 视频全屏播放 (v3 契约 §2.3 / UI 手册 §4.3) =====
    // v3 舞台手势 (UI 手册 §4.3 ② / ViewerVideoControls 根 Transparent 注释 — 控制层已
    // 让位, 手势树必须绑舞台容器): W1 双指捏合 (容器 scale 1-3, videoZoom>1 时单指平移 /
    // videoZoom===1 时横滑翻页, 位移>60vp 且水平为主, 边界不环绕由 nav 内守卫)
    // + 单击画面播放/暂停 (视频单击不关查看器, 关用 ✕/系统返回 — 与照片单击语义不同);
    // 手势绑铺满容器而非窄高比 XComponent, 黑边区 (letterbox) 同样可滑, 与照片全屏
    // 手势行为对齐 (坑 #2 同族: 控制层 Transparent 透传)
    Stack() {
      XComponent({
        // 坑 #9: id 携带 MediaViewerSession.generation — 二次打开 surface 必重新回调
        id: 'viewer-video-' + MediaViewerSession.getInstance().generation,
        type: XComponentType.SURFACE,
        controller: this.xcController
      })
        // 坑 #10: 外层根 Stack 铺满 Cover, 本组件按媒体宽高比居中 (Stack 默认 Center),
        // 最小边 ≥ 1vp — 禁止 100% 宽高 + aspectRatio 并存 (surface 面积可能算成 0)
        .width(this.videoStageW())
        .height(this.videoStageH())
        .backgroundColor('#000000')
        // W1 (契约 §6 视频验收第 4 条 / UI 手册 §4.3「容器 scale 1–3」): 视频容器捏合缩放 —
        // scale/translate 为视觉变换不改布局 (铁律 §1.4), 容器级放大 (GIF kind='gif' 同一
        // 分支同样享受), 不强制像素级捏合视频帧 / 勿改 AVPlayer 分辨率;
        // videoZoom/videoPanX/videoPanY 均 @Param (坑 #27 参与渲染必可追踪, 父组件 @Local 下行)
        .scale({ x: this.videoZoom, y: this.videoZoom })
        .translate({ x: this.videoPanX, y: this.videoPanY })
        .onLoad(() => {
          // 坑 #11: onSurfaceCreated 为主路径注入 (aboutToAppear 已挂 handler),
          // getXComponentSurfaceId 仅作 100ms×50 (5s) 兜底轮询
          const sid: string = this.xcController.getXComponentSurfaceId();
          if (sid.length > 0) {
            this.onSurfaceReady(sid);
          } else {
            this.startSurfaceRetry(0);
          }
        })
    }
    .width('100%')
    .height('100%')
    .gesture(
      // W1 (契约 §6 视频验收第 4 条 / UI 手册 §4.3 ②「捏合: 容器 scale 1–3」):
      // 单棵手势树 (坑 #1, 禁止连续 .gesture()) — 双指捏合 (容器缩放 1-3, 参照照片
      // Pinch 实现) + 单指 (videoZoom>1 平移夹取 / videoZoom<=1 横滑翻页, 与照片分支
      // zoom<=1 语义一致) + 单击播放/暂停; 缩放>1 时单击不关 (视频单击本就是播放/暂停,
      // 不冲突); GIF (kind='gif') 同一容器同享缩放
      GestureGroup(GestureMode.Exclusive,
        PinchGesture({ fingers: 2 })
          .onActionStart(() => {
            // 记录捏合起点缩放: event.scale 为相对手势起点的比例, 与起点相乘实现跨手势累积
            // (与照片分支 pinchStartScale 同范式, 两分支互斥共享字段安全)
            this.pinchStartScale = this.videoZoom;
          })
          .onActionUpdate((event: GestureEvent) => {
            // 上抛原始值 → 父组件 clampVideoZoom(clamp(start × scale, 1, 3)) + clampVideoPan
            this.onZoom(this.pinchStartScale * event.scale);
          }),
        PanGesture({ fingers: 1 })
          .onActionStart(() => {
            this.panStartX = this.videoPanX;
            this.panStartY = this.videoPanY;
          })
          .onActionUpdate((event: GestureEvent) => {
            // videoZoom>1: 平移跟手 (上抛绝对目标 → 父组件按视频宽高比边界 clampPan 夹取,
            // 与照片 clampPan 同范式); videoZoom<=1: 不跟手, 由 onActionEnd 判定横滑翻页
            if (this.videoZoom > 1) {
              this.onPan(this.panStartX + event.offsetX, this.panStartY + event.offsetY);
            }
          })
          .onActionEnd((event: GestureEvent) => {
            // 横滑翻页 (videoZoom===1 且位移>60vp, 水平为主; 边界不环绕由 nav 内守卫);
            // R63-B1: 起手在控制条带内 (拖进度条) 不翻页 (详见 docs/audit/r63/r63-device-bugs.md)
            if (this.videoZoom <= 1 && Math.abs(event.offsetX) > 60 &&
              Math.abs(event.offsetX) > Math.abs(event.offsetY) &&
              !this.inVideoControlsBand(this.videoPanStartY)) {
              this.onNav(event.offsetX > 0 ? -1 : 1);
            }
          }),
        TapGesture({ count: 1 })
          .onAction(() => {
            // 单击画面: 播放/暂停 (UI 手册 §4.3 ② — 视频单击不关查看器;
            // 缩放>1 时单击同样只播/暂停, 与照片 zoom>1 单击不关语义对齐);
            // R63-B1: 落点在控制条带内 (顶/底栏按钮, videoPanStartY 由 onTouch Down
            // 记录) 不切播放 — 按钮点击与舞台 Tap 跨分支并存, 防点"复制/保存"同时暂停
            // (详见 docs/audit/r63/r63-device-bugs.md)
            if (!this.inVideoControlsBand(this.videoPanStartY)) {
              this.onTogglePlayPause();
            }
          })
      )
    )
    // R63-B1: 记录触摸落点 windowY — 控制条 Transparent 后舞台手势与条内控件跨分支
    // 并存, 起手在条带内的 Tap/横滑归控件 (inVideoControlsBand 守卫播暂停/翻页);
    // GestureEvent 无坐标字段, 经 TouchEvent.touches[0].windowY (与 MessageRow 同范式)。
    // 逐字保留, 详见 docs/audit/r63/r63-device-bugs.md
    .onTouch((event: TouchEvent) => {
      if (event.type === TouchType.Down && event.touches.length > 0) {
        this.videoPanStartY = event.touches[0].windowY;
      }
    })
  }
}

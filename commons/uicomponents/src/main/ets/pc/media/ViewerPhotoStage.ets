import { toFileUri } from '@tgoh/utils';
import { image } from '@kit.ImageKit';

/**
 * PC 风媒体查看器 — 图片舞台 (从 MediaViewer.ets 移出, R64-1c)
 * 来源: MediaViewer.ets L2446-2510 (Image + 手势树)
 * - 图片: 全屏深色遮罩 + 单棵手势树 (捏合 0.2x-4x / 双击 1↔2.5 点哪放大哪 / zoom=1 单击关闭 /
 *   缩放=1 横滑翻页, 边界不环绕) — 手势树 GestureGroup Exclusive 逐字保留
 * - 状态上行: 缩放/平移由父组件 @Local 持有 (zoomScale/panX/panY/rotation 参与渲染必可追踪,
 *   坑 #27), 手势回调只上抛原始意图 (捏合 scale / 平移绝对目标 / 横滑方向 / 双击事件),
 *   父组件完成 clamp 换算与写回 (ctl.clampZoom/clampPan, 双击点放大补偿, 单击关/显隐)
 * - 图源下行: R55 缓存 PixelMap (cachedPm 命中免 sourceSize 重复解码) 或本地路径
 *   (toFileUri 规范 URI) — 与父组件 imageSrc() 同语义
 * - M7 spoiler 未揭示时高斯模糊遮盖 (blur(0)=不模糊, 揭示后正常显示) — blocked 经 @Param 下行
 */
@ComponentV2
export struct ViewerPhotoStage {

  // ===== 图源/渲染态 (父组件 @Local 下行; 默认值防父初始化冲突) =====
  /** R55 缓存 PixelMap (命中直接渲染, 免 sourceSize 磁盘解码; undefined = 未命中走路径) */
  @Param srcPm: image.PixelMap | undefined = undefined;
  /** 显示路径 (srcPm 未命中时经 toFileUri 渲染; 中央下载完成后父组件自动升级为原图路径) */
  @Param srcPath: string = '';
  /** 图片缩放 (0.2x-4x; .scale 直接消费) */
  @Param zoom: number = 1;
  /** 拖拽平移偏移 vp (B3: 放大后 PanGesture 驱动; .translate 直接消费, 0 = 居中未平移) */
  @Param panX: number = 0;
  @Param panY: number = 0;
  /** 图片旋转角度 (0/90/180/270; .rotate 直接消费, per-photo 记忆由父组件维护) */
  @Param rotation: number = 0;
  /** M7: spoiler 未揭示 (高斯模糊遮盖, blur 24) */
  @Param spoilerBlocked: boolean = false;

  // ===== 事件上抛 (缩放/平移/关闭/导航逻辑保留在 MediaViewer) =====
  /** 捏合缩放 (pinchStartScale × event.scale 原始值; 父组件 ctl.clampZoom + clampCurrentPan) */
  @Param onZoom: (scale: number) => void = (scale: number): void => {};
  /** 平移 (panStart+offset 绝对目标; 父组件按图边界 clampPan 后写回) */
  @Param onPan: (x: number, y: number) => void = (x: number, y: number): void => {};
  /** 横滑翻页 (zoom===1 且位移>60vp 水平为主; 父组件 nav, 边界不环绕由 nav 内守卫) */
  @Param onSwipeNav: (delta: number) => void = (delta: number): void => {};
  /** 双击 (父组件 onDoubleTap: zoom===1 以双击点为中心放大到 2.5 并补偿平移, 否则还原 1) */
  @Param onDoubleTap: (event: GestureEvent) => void = (event: GestureEvent): void => {};
  /** 单击 (父组件 onSingleTap: zoom===1 关查看器, zoom>1 显隐顶栏) */
  @Param onSingleTap: () => void = () => {};

  /** 捏合手势起点缩放 (PinchGesture scale 为相对手势起点的比例, 与起点相乘实现跨手势累积;
   *  移自 MediaViewer.ets L313-314 — 与视频舞台互斥共享字段安全, 拆分后各舞台独立持有) */
  private pinchStartScale: number = 1;
  /** PanGesture 起点平移 (手势开始瞬间记录, update 累加 offsetX/Y) */
  private panStartX: number = 0;
  private panStartY: number = 0;

  build() {
    // ===== 图片查看 =====
    // R55: 图源优先缓存 PixelMap (srcPm 命中免 sourceSize 重复解码磁盘;
    // sourceSize 仅对路径/资源源生效, PixelMap 已解码不受影响, 保留无副作用 — 同 TGPhotoBubble)
    Image(this.srcPm !== undefined ? this.srcPm : toFileUri(this.srcPath))
      .width('100%')
      .height('100%')
      .objectFit(ImageFit.Contain)
      // 全屏大图限制解码尺寸 (2560²≈2x 主流屏幕), 原图整张解码 20MP≈80MB RGBA;
      // 与父组件 R55 缓存解码预算 VIEWER_FULL_DECODE_MAX 同值, 路径渲染/缓存渲染质量一致
      .sourceSize({ width: 2560, height: 2560 })
      // M7: spoiler 未揭示时高斯模糊遮盖 (blur(0)=不模糊, 揭示后正常显示)
      .blur(this.spoilerBlocked ? 24 : 0)
      .scale({ x: this.zoom, y: this.zoom })
      // 图片旋转 (tdesktop 旋转按钮)
      .rotate({ angle: this.rotation })
      // B3: 拖拽平移 (放大后跟手, 平移由父组件 clampPan 夹取不越图边界; zoom=1 时手势禁用平移量为 0)
      .translate({ x: this.panX, y: this.panY })
      // v3 (UI 手册 §1.1/§1.2/坑 #1/#2): 一棵手势树 — 捏合(双指) + 单指(平移/横滑翻页) +
      // 双击/单击, 禁止连续 .gesture() 覆盖; 全屏透明 onClick 点击层已删, 单击关闭并入本树。
      // zoom/panX/panY 均 @Param (坑 #27: 参与渲染必可追踪, 父组件 @Local 下行)
      .gesture(
        GestureGroup(GestureMode.Exclusive,
          PinchGesture({ fingers: 2 })
            .onActionStart(() => {
              // 记录捏合起点缩放: event.scale 为相对手势起点的比例, 与起点相乘实现跨手势累积
              this.pinchStartScale = this.zoom;
            })
            .onActionUpdate((event: GestureEvent) => {
              // 上抛原始值 → 父组件 ctl.clampZoom(clamp(startScale × scale, 0.2, 4)) + clampCurrentPan
              this.onZoom(this.pinchStartScale * event.scale);
            }),
          PanGesture({ fingers: 1 })
            .onActionStart(() => {
              this.panStartX = this.panX;
              this.panStartY = this.panY;
            })
            .onActionUpdate((event: GestureEvent) => {
              // zoom>1: 平移跟手 (上抛绝对目标 → 父组件 clampPan 夹取); zoom===1: 不跟手,
              // 由 onActionEnd 判定横滑翻页
              if (this.zoom > 1) {
                this.onPan(this.panStartX + event.offsetX, this.panStartY + event.offsetY);
              }
            })
            .onActionEnd((event: GestureEvent) => {
              // 横滑翻页 (zoom===1 且位移>60vp, 水平为主; 边界不环绕由 nav 内守卫)
              if (this.zoom <= 1 && Math.abs(event.offsetX) > 60 &&
                Math.abs(event.offsetX) > Math.abs(event.offsetY)) {
                this.onSwipeNav(event.offsetX > 0 ? -1 : 1);
              }
            }),
          GestureGroup(GestureMode.Exclusive,
            TapGesture({ count: 2 })
              .onAction((event: GestureEvent) => {
                this.onDoubleTap(event);
              }),
            TapGesture({ count: 1 })
              .onAction(() => {
                this.onSingleTap();
              })
          )
        )
      )
  }
}

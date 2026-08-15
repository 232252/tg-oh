import { MediaStore, ImageUtil } from '@tgoh/core';
import { image } from '@kit.ImageKit';
import { StickerScheduler } from '@tgoh/core';
import { SYM_REFRESH } from '@tgoh/uicomponents';

// lottie_napi (rlottie 引擎桥, liblottie.so)
// 接口: loadFromPath(path)->handle / getInfo(handle)->{frameCount,frameRate}
//       renderFrame(handle,frame,w,h,outBuffer?)->RGBA ArrayBuffer / release(handle)
//       (第 5 参 outBuffer 可选, 向后兼容: 传入可复用 ArrayBuffer 时 native 直接写回
//       并返回原引用, 免每帧分配 + memcpy; 未传/容量不足回落原分配路径, 见 renderNextFrame 批注)
import lottie from 'liblottie.so';

/** 实例唯一标识 (复用池实例身份, 调度器注册键) */
let stickerViewSeq: number = 0;

/**
 * TGS 动画贴纸通用组件 (StickerBubble/StickerPanel/DiceBubble 共用)
 * 下载 tgs 文件 → rlottie 逐帧渲染 → PixelMap 循环播放
 * (每帧替换前释放旧 PixelMap + 滚出视野暂停渲染, 控制内存与主线程占用)
 * 渲染改走 StickerScheduler 全局调度 (单定时器+预算轮转, 播放帧率节流保持原速,
 * 上限 30fps 控制帧级 PixelMap 重建开销)
 * 扩展: playOnce/stopOnLastFrame 单次播放停在最后一帧 (骰子成功动画); localPath 本地路径直渲
 */
@ReusableV2
@ComponentV2
export struct StickerAnimView {
  /** TDLib file.id (tgs 文件; @Prop 保证父级同位置重渲染时新值同步) */
  @Param fileId: number = 0;
  /** 贴纸原始宽高 (比例) */
  @Param mediaWidth: number = 512;
  @Param mediaHeight: number = 512;
  /** 显示尺寸 (宽, 高按比例) */
  @Param displaySize: number = 140;
  /** 单次播放: 播到最后一帧停住不再循环 (骰子成功动画等一次性结果帧; 重新播放由父级重建/复用组件触发) */
  @Param playOnce: boolean = false;
  /** 播到最后一帧停住 (与 playOnce 同语义的显式表达, 任一为 true 即单次播放; 供骰子成功帧场景成对使用) */
  @Param stopOnLastFrame: boolean = false;
  /** 贴纸本地路径直渲 (非空时跳过 fileId 下载, 直接走 rlottie 渲染链路; 供骰子等映射层已下载完成的场景, 空=走 fileId 下载;
   *  @Prop+@Watch: 父级同位置切路径 (骰子点击滚动→结果) 时重载动画) */
  @Param localPath: string = '';
  @Local pm: image.PixelMap | undefined = undefined;

  private handle: number = -1;
  private frameCount: number = 0;
  private frameRate: number = 30;
  private frame: number = 0;
  /** 调度器注册键 (0=未注册) */
  private instanceKey: number = 0;
  /** 帧节流 (保持原播放帧率) */
  private lastTick: number = 0;
  private frameIntervalMs: number = 33;
  private renderW: number = 256;
  private renderH: number = 256;
  /** createPixelMapSync 构造参数 (成员复用: 渲染尺寸在 startTgs 固定后仅重建一次,
   *  避免帧循环每帧重复分配 InitializationOptions 对象 — 帧级分配链裁剪, 见 renderNextFrame 批注) */
  private pmOpts: image.InitializationOptions = {
    size: { width: 256, height: 256 },
    pixelFormat: ImageUtil.FORMAT_RGBA_8888,
  };
  /** native outBuffer 复用 (R53 P2 lottie_napi.cpp renderFrame 第 5 参): 帧渲染直接写回本
   *  buffer, 免每帧 napi_create_arraybuffer + memcpy; 渲染尺寸在 startTgs 固定后重建一次
   *  (容量 = renderW*renderH*4), 复用池内尺寸变化时按需重分配; 普通 ArrayBuffer 随组件 GC,
   *  stopTgs 无需释放 */
  private renderBuf: ArrayBuffer | undefined = undefined;
  /** 滚出视野时暂停 (onVisibleAreaChange), 回到视野恢复 */
  private paused: boolean = false;
  /** 单次播放已停帧标志 (playOnce/stopOnLastFrame 播到最后一帧停住后, 回视野不重播) */
  private finishedOnce: boolean = false;
  /** 复用过期守卫 */
  private loadSeq: number = 0;

  aboutToAppear(): void {
    this.tryLoad();
  }

  /** 复用钩子: 停止旧动画并按新 fileId 重载 */
  aboutToReuse(): void {
    this.stopTgs();
    this.frame = 0;
    this.paused = false;
    this.finishedOnce = false;
    this.tryLoad();
  }

  /** 入缓存池时停止渲染并释放 rlottie native handle (入池不触发 aboutToDisappear) */
  aboutToRecycle(): void {
    this.loadSeq++;
    this.stopTgs();
    this.frame = 0;
  }

  aboutToDisappear(): void {
    // 与 aboutToRecycle 一致: 递增 loadSeq 使 in-flight 下载的守卫
    // (seq === this.loadSeq) 失效, 防止组件销毁后下载完成仍 startTgs →
    // 调度器永不注销 + rlottie 句柄泄漏 + 每帧渲染循环
    this.loadSeq++;
    this.stopTgs();
  }

  /** 参数变化重载: 父级同位置重渲染改 localPath/fileId 时 (骰子点击滚动→结果动画切换、消息更新换文件),
   *  aboutToAppear/aboutToReuse 生命周期钩子不触发, 必须监听参数同步重载 (重置与 aboutToReuse 同款) */
  @Monitor('localPath')
  private onLocalPathChanged(): void {
    this.stopTgs();
    this.frame = 0;
    this.paused = false;
    this.finishedOnce = false;
    this.tryLoad();
  }

  @Monitor('fileId')
  private onFileIdChanged(): void {
    this.onLocalPathChanged();
  }

  private async tryLoad(): Promise<void> {
    // 本地路径直渲 (映射层已下载完成): 无需再走 MediaStore 下载
    if (this.localPath.length > 0) {
      this.startTgs(this.localPath);
      return;
    }
    if (this.fileId <= 0) return;
    const seq = this.loadSeq;   // 复用过期守卫
    try {
      const p = await MediaStore.getInstance().download(this.fileId, 2);
      if (seq === this.loadSeq && p.length > 0) {
        this.startTgs(p);
      }
    } catch (e) {
      // 下载失败: 保留占位
    }
  }

  private startTgs(p: string): void {
    try {
      const h = lottie.loadFromPath(p) as number;
      // native 契约: LoadFromPath 失败返回 null (非 -1), 统一按 <= 0 判定 (同 StickerPanel.ets:880, 防失败句柄进入渲染)
      if (h <= 0) return;
      this.handle = h;
      // 新动画加载成功: 复位单次播放停帧标志 (重载后重新循环/播放)
      this.finishedOnce = false;
      const info = lottie.getInfo(h) as Record<string, Object>;
      this.frameCount = (info['frameCount'] as number) ?? 0;
      const fr = (info['frameRate'] as number) ?? 30;
      this.frameRate = fr > 0 ? fr : 30;
      if (this.frameCount <= 0) {
        this.stopTgs();
        return;
      }
      // 渲染尺寸: 保持比例, 上限 256
      const w = this.mediaWidth > 0 ? this.mediaWidth : 512;
      const hh = this.mediaHeight > 0 ? this.mediaHeight : 512;
      const scale = Math.min(1, 256 / Math.max(w, hh));
      this.renderW = Math.max(64, Math.round(w * scale));
      this.renderH = Math.max(64, Math.round(hh * scale));
      // 渲染尺寸已定: 重建一次 PixelMap 构造参数 (成员复用, 帧循环不再每帧 new opts)
      this.pmOpts = {
        size: { width: this.renderW, height: this.renderH },
        pixelFormat: ImageUtil.FORMAT_RGBA_8888,
      };
      // 同步重建 outBuffer (容量恰为 W*H*4, native 侧不足时回落分配路径): 尺寸不变沿用
      // 既有 buffer 零分配; 尺寸变化 (复用池换贴纸) 时仅重分配一次, 帧循环无分配
      const need = this.renderW * this.renderH * 4;
      if (this.renderBuf === undefined || this.renderBuf.byteLength < need) {
        this.renderBuf = new ArrayBuffer(need);
      }
      // 注册到全局调度器 (替代实例 setInterval); 帧节流保持原播放帧率。
      // 源帧率 ≤30fps 精确保持 (1000/帧率, 相位误差由 tickFrame 累积推进吸收;
      // 24/25fps 不再取整降速到 48ms/帧 ≈20.8fps);
      // >30fps 源封顶 30fps (32ms): 每帧 createPixelMapSync 高频, 降频控制主线程/native 对象开销 (60fps 源减半)
      this.frameIntervalMs = this.frameRate > 30 ? 32 : 1000 / this.frameRate;
      this.lastTick = 0;
      this.renderNextFrame();
      this.registerScheduler();
    } catch (e) {
      this.stopTgs();
    }
  }

  /** 帧级节流 — 调度器 tick 到来时按贴纸帧率决定是否真正渲染。
   *  按帧间隔累积推进 (而非 Date.now 差值覆盖), 长时间运行相位不漂移, 播放速度稳定 */
  private tickFrame(): void {
    if (this.handle < 0) return;
    const now = Date.now();
    if (now - this.lastTick < this.frameIntervalMs) return;
    this.lastTick += this.frameIntervalMs;
    this.renderNextFrame();
  }

  private registerScheduler(): void {
    if (this.instanceKey > 0 || this.paused || this.handle < 0) return;
    this.instanceKey = ++stickerViewSeq;
    StickerScheduler.getInstance().register(this.instanceKey, () => { this.tickFrame(); });
  }

  private unregisterScheduler(): void {
    if (this.instanceKey > 0) {
      StickerScheduler.getInstance().unregister(this.instanceKey);
      this.instanceKey = 0;
    }
  }

  private releasePm(): void {
    if (this.pm !== undefined) {
      try {
        this.pm.release();
      } catch (e) {
        // 释放失败忽略
      }
      this.pm = undefined;
    }
  }

  private renderNextFrame(): void {
    if (this.handle < 0) return;
    try {
      // outBuffer 复用 (第 5 参, R53 P2 native 侧已支持): native 直接写回 renderBuf 并
      // 返回原引用 — 免每帧 napi_create_arraybuffer + memcpy; 容量不足/未传时 native
      // 回落分配路径返回新 ArrayBuffer (兼容, 本组件尺寸固定不会触发);
      // 帧级剩余分配仅 createPixelMapSync 的 PixelMap 构造 (同步拷贝 buffer, 构造完成
      // 后内部数据独立, 下一帧覆盖 renderBuf 不影响已生成 PixelMap — 官方同步语义, 复用安全)
      const buf = lottie.renderFrame(this.handle, this.frame, this.renderW, this.renderH, this.renderBuf) as ArrayBuffer;
      if (buf && buf.byteLength > 0) {
        // 经平台层 ImageUtil 由 RGBA buffer 同步构造 PixelMap (文档 §15.1/§16: UI 不直调
        // ImageKit 工厂方法); 高频逐帧调用有主线程开销 — 渲染尺寸上限 256 + 30fps 帧节流已控
        // (见 startTgs 注释); opts 已提升为成员复用 (尺寸不变时不再逐帧新建对象)
        const next = ImageUtil.get().createPixelMapFromBuffer(buf, this.pmOpts);
        // 替换前释放旧 PixelMap (避免逐帧累积 native 内存)
        this.releasePm();
        this.pm = next;
      }
    } catch (e) {
      // 单帧失败跳过
    }
    this.frame++;
    if (this.frame >= this.frameCount) {
      if (this.playOnce || this.stopOnLastFrame) {
        // 单次播放: 停在最后一帧 (pm 已渲染为最后一帧), 注销调度器停止渲染;
        // 回视野恢复时 finishedOnce 拦截重播 (见 onVisChanged)
        this.frame = this.frameCount - 1;
        this.finishedOnce = true;
        this.unregisterScheduler();
        return;
      }
      this.frame = 0;
    }
  }

  private stopTgs(): void {
    // 注销调度器 (替代 stopTimer)
    this.unregisterScheduler();
    this.releasePm();
    if (this.handle >= 0) {
      try {
        lottie.release(this.handle);
      } catch (e) {
        // ignore
      }
      this.handle = -1;
    }
  }

  private aspect(): number {
    const w = this.mediaWidth;
    const h = this.mediaHeight;
    if (w > 0 && h > 0) return w / h;
    return 1;
  }

  build() {
    if (this.pm !== undefined) {
      Image(this.pm)
        .width(this.displaySize)
        .aspectRatio(this.aspect())
        .objectFit(ImageFit.Contain)
        .onVisibleAreaChange([0.0], (isVisible: boolean, currentRatio: number) => {
          this.onVisChanged(isVisible);
        })
    } else {
      Row() {
        SymbolGlyph(SYM_REFRESH)
          .fontSize(24)
          .fontColor([$r('app.color.pc_text_secondary')])
      }
      // 占位盒与加载后 Image 同几何 (宽 displaySize, 高按宽高比), 防非方形贴纸占位→实图跳变错位
      .width(this.displaySize)
      .height(this.displaySize / this.aspect())
      .justifyContent(FlexAlign.Center)
      .onVisibleAreaChange([0.0], (isVisible: boolean, currentRatio: number) => {
        this.onVisChanged(isVisible);
      })
    }
  }

  /** 视野变化: 滚出视野暂停渲染 (省 CPU/内存), 回到视野恢复 (注册/注销调度器) */
  private onVisChanged(isVisible: boolean): void {
    if (isVisible) {
      this.paused = false;
      // 单次播放已停在最后一帧: 回视野不重播 (成功动画结果保持静止)
      if (this.finishedOnce) return;
      // 重置帧节流基准: 暂停期间 lastTick 陈旧, 直接恢复会逐 tick 补帧 (动画快进)
      this.lastTick = Date.now();
      this.registerScheduler();
    } else {
      this.paused = true;
      this.unregisterScheduler();
    }
  }
}

/**
 * 贴纸显示宽度自适应 (StickerBubble/DiceBubble 共用): 按贴纸原始宽高比计算显示宽度,
 * 最长边不超过默认 140vp, 且不超消息可用宽度 maxWidth, 不拉伸变形
 * (高度由调用方 aspectRatio 按比例撑开; 返回保底 48vp, 不会为 0)。
 * - 宽/方贴纸: 宽取基准边, 高自动 < 基准边
 * - 高贴纸: 高取基准边, 宽 = 高 × 宽高比 (窄条贴纸保底 48vp, 防不可见)
 * - 原始宽高缺失 (0): 按 512 等比 (与 stickerAnimSize 同款兜底)
 */
export function computeStickerSize(mediaWidth: number, mediaHeight: number, maxWidth: number): number {
  const w = mediaWidth > 0 ? mediaWidth : 512;
  const h = mediaHeight > 0 ? mediaHeight : 512;
  // 基准边: 默认贴纸上限 140vp; 消息可用宽更窄时收缩到消息宽
  const maxSide = maxWidth > 0 ? Math.min(140, maxWidth) : 140;
  if (w >= h) {
    // 宽/方贴纸: 宽取基准边 (高度按比例 < 基准边)
    return Math.max(48, maxSide);
  }
  // 高贴纸: 高取基准边, 宽=高×宽高比 (不拉伸变形), 保底 48vp
  return Math.max(48, Math.round(maxSide * w / h));
}

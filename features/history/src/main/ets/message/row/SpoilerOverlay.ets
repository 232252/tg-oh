// R64-2a: 自 pc/history/SpoilerOverlay.ets 迁入 (纯移动)
/**
 * SpoilerOverlay — spoiler 揭示粒子动画 (MESSAGE_RICHIFY_PLAN M6)
 * 真实文本垫底 + Canvas 灰色斑点粒子遮罩; 点击揭示时整体灰罩快速淡出,
 * 随后斑点粒子逐个延迟消散 + 向外微漂移 (参考 tdesktop spoiler dissolve:
 * 灰块/噪点剥落露出正文), 约 1.5s 结束回调父级真正揭示并移除本组件。
 * - 性能: 单实例一枚 setInterval (30fps, 与 StickerAnimView 帧率上限一致);
 *   结束/暂停/复用/销毁全路径释放定时器
 * - 列表滚动: onVisibleAreaChange[0.0] 滚出视野暂停 (释放定时器), 回视野恢复,
 *   暂停期间时间冻结 (accMs 累计) 不跳变 (同 StickerAnimView 滚出暂停惯例)
 * - 点击粒子层 = 跳过动画立即揭示 (TapGesture 消费点击, 同时防冒泡到行)
 * - 低端机降级 (P1): isSpoilerAnimSupported() 判定无 Canvas 硬件加速能力
 *   (内存 <4GB 或 CPU low 档) → 父级直接揭示不挂本组件
 */

/** 帧间隔 (ms): 30fps 足够粒子消散观感, 省主线程 */
const FRAME_INTERVAL_MS: number = 33;
/** 粒子密度 (每 100vp² 粒子数) */
const PARTICLE_DENSITY: number = 9;
/** 粒子最大漂移距离 (vp): 消散时向外扩散 */
const MAX_DRIFT_VP: number = 3.5;
/** 灰色整体遮罩淡出时长 (ms): 由"灰字遮盖"过渡到斑点粒子 */
const MASK_FADE_MS: number = 400;
/** 粒子色兜底 (pc_text_hint 亮色值; 资源解析失败时用) */
const FALLBACK_GRAY: number = 0xFF9AA0A6;

/** 低端机判定缓存 (模块级静态, 一次性判定) */
let lowEndChecked: boolean = false;
let lowEndResult: boolean = false;

/**
 * 低端机降级判定 (P1): 无 Canvas 硬件加速能力 (内存 <4GB 或 CPU low 档) → 不播粒子动画。
 * 当前 SDK 无内存/CPU 档位查询 API (display.getHardwareCapability 不存在), 恒返回 true —
 * 粒子为软渲染, 低端机仅更慢不会崩; 后续 SDK 提供能力后在此扩展
 */
export function isSpoilerAnimSupported(): boolean {
  if (lowEndChecked) return lowEndResult;
  lowEndChecked = true;
  lowEndResult = true;
  return lowEndResult;
}

/** 单粒子状态 (动画启动时生成一次, 运行期只读) */
class SpoilerParticle {
  x: number = 0;
  y: number = 0;
  radius: number = 1;
  /** 消散开始延迟 (ms): 分批剥落形成斑驳感 */
  delayMs: number = 0;
  /** 消散时长 (ms) */
  durMs: number = 400;
  /** 漂移方向 (归一化) */
  dx: number = 0;
  dy: number = 0;
}

@ReusableV2
@ComponentV2
export struct SpoilerOverlay {
  /** 被遮盖的 spoiler 文本 (真实文本垫底, 其布局尺寸 = 本组件尺寸) */
  @Param text: string = '';
  /** 正文字号 (与消息气泡一致) */
  @Param fontSize: number = 14;
  /** 行高 (与消息气泡一致) */
  @Param lineHeight: number = 20;
  /** 动画总时长 (ms): tdesktop spoiler 消散约 1.5s (蓝图 M6: 1~2s) */
  @Param durationMs: number = 1500;
  /** 动画结束回调 (父级真正揭示文本并移除本组件; 点击粒子层跳过动画也会触发) */
  @Param onFinished: () => void = () => {};
  /** Canvas 上下文 (成员持有; 类型为 SDK 全局声明, 与 ChatStatsPanel 同惯例) */
  private ctx: CanvasRenderingContext2D = new CanvasRenderingContext2D(new RenderingContextSettings(true));
  /** 组件实际尺寸 (vp, onAreaChange 取; 0 = 未布局/复用复位) */
  @Local sizeW: number = 0;
  @Local sizeH: number = 0;
  /** 粒子色 (pc_text_hint ARGB, 动画启动时解析一次) */
  private particleColor: number = FALLBACK_GRAY;
  private particles: SpoilerParticle[] = [];
  /** 帧定时器 (结束/暂停/复用/销毁全路径释放; -1 = 未运行) */
  private timerId: number = -1;
  /** 累计已运行时长 (ms): 暂停期间冻结, 恢复后动画不跳变 */
  private accMs: number = 0;
  private lastTickTime: number = 0;
  /** 动画生命周期闩锁 */
  private started: boolean = false;
  private finished: boolean = false;
  /** 视野可见性 (onVisibleAreaChange[0.0]; 滚出视野暂停) */
  private visible: boolean = true;

  aboutToAppear(): void {
    // 首次挂载 Canvas 就绪前可能先到 aboutToAppear, 各入口幂等调用 tryStart
    this.tryStart();
  }

  aboutToReuse(): void {
    // 复用重挂: 停止旧动画并复位 (onReady 可能不重触发; sizeW/H 保留上次布局值 —
    // 新文本尺寸相同则直接可用, 不同则由 onAreaChange 更新并重生成粒子)
    this.stopTimer();
    this.started = false;
    this.finished = false;
    this.visible = true;
    this.accMs = 0;
    this.particles = [];
    this.tryStart();
  }

  /** 入缓存池: 停止渲染 (入池不触发 aboutToDisappear; 揭示提交由父级复用钩子负责) */
  aboutToRecycle(): void {
    this.stopTimer();
  }

  aboutToDisappear(): void {
    this.stopTimer();
  }

  /** 启动动画 (幂等): 需尺寸就绪 + Canvas 已挂载 + 可见; 粒子在首帧按当时尺寸惰性生成 */
  private tryStart(): void {
    if (this.started || this.finished) return;
    if (this.sizeW <= 0 || this.sizeH <= 0) return;
    if (!this.visible) return;
    this.started = true;
    this.particleColor = this.colorOf($r('app.color.pc_text_hint'));
    this.particles = [];
    this.accMs = 0;
    this.lastTickTime = Date.now();
    this.timerId = setInterval((): void => { this.tick(); }, FRAME_INTERVAL_MS) as number;
  }

  private genParticles(): void {
    const list: SpoilerParticle[] = [];
    const area = this.sizeW * this.sizeH;
    const count = Math.min(64, Math.max(10, Math.round(area / 100 * PARTICLE_DENSITY)));
    for (let i = 0; i < count; i++) {
      const p: SpoilerParticle = new SpoilerParticle();
      p.x = Math.random() * this.sizeW;
      p.y = Math.random() * this.sizeH;
      p.radius = 1.0 + Math.random() * 1.2;
      p.delayMs = Math.random() * 650;
      p.durMs = 300 + Math.random() * 350;
      const ang = Math.random() * Math.PI * 2;
      p.dx = Math.cos(ang);
      p.dy = Math.sin(ang);
      list.push(p);
    }
    this.particles = list;
  }

  /** 已运行时长 (暂停冻结: 暂停期间不累计) */
  private elapsedMs(): number {
    return this.accMs + (Date.now() - this.lastTickTime);
  }

  private tick(): void {
    try {
      if (this.finished) return;
      const elapsed = this.elapsedMs();
      if (elapsed >= this.durationMs) {
        this.finishAnimation();
        return;
      }
      this.drawFrame(elapsed);
    } catch (e) {
      // 上下文未就绪/尺寸异常: 跳过本帧不中断动画
    }
  }

  /** 终帧清空遮罩后回调父级揭示 (幂等; 点击粒子层跳过动画同样走此路径) */
  private finishAnimation(): void {
    if (this.finished) return;
    this.finished = true;
    this.stopTimer();
    try {
      this.ctx.clearRect(0, 0, this.sizeW, this.sizeH);
    } catch (e) {
      // 终帧清理失败忽略
    }
    this.onFinished();
  }

  private stopTimer(): void {
    if (this.timerId >= 0) {
      clearInterval(this.timerId);
      this.timerId = -1;
    }
  }

  /** 视野变化: 滚出视野暂停 (释放定时器), 回视野恢复 (时间冻结不跳变)。
   *  挂载时不可见 (size 未就绪被 tryStart 跳过) 后回视野: 未启动过则补启动 */
  private onVisChanged(isVisible: boolean): void {
    if (isVisible) {
      this.visible = true;
      if (this.finished) return;
      if (!this.started) {
        this.tryStart();
        return;
      }
      if (this.timerId < 0) {
        this.lastTickTime = Date.now();
        this.timerId = setInterval((): void => { this.tick(); }, FRAME_INTERVAL_MS) as number;
      }
    } else {
      this.visible = false;
      if (this.started && !this.finished && this.timerId >= 0) {
        this.accMs = this.elapsedMs();
        this.stopTimer();
      }
    }
  }

  private onAreaChanged(oldArea: Area, newArea: Area): void {
    const w = newArea.width;
    const h = newArea.height;
    if (typeof w !== 'number' || typeof h !== 'number') return;
    if (Math.abs(w - this.sizeW) > 0.5 || Math.abs(h - this.sizeH) > 0.5) {
      this.sizeW = w;
      this.sizeH = h;
      // 尺寸变化: 置空粒子集, 下帧按新区域重新生成
      // (首次布局 = 触发 tryStart; 复用/行重排 = 遮罩跟随新区域)
      this.particles = [];
    }
    this.tryStart();
  }

  /** 解析资源色为 ARGB number (Canvas 用; 同 ChatStatsPanel.colorOf 惯例, resourceManager 自动适配深浅色) */
  private colorOf(res: Resource): number {
    const host = this.getUIContext().getHostContext();
    if (host) {
      try {
        return host.resourceManager.getColorSync(res.id);
      } catch (e) {
        // 资源解析失败: 回退灰
      }
    }
    return FALLBACK_GRAY;
  }

  private drawFrame(elapsed: number): void {
    const w = this.sizeW;
    const h = this.sizeH;
    if (w <= 0 || h <= 0) return;
    // 粒子惰性生成: 首帧按当前尺寸生成 (尺寸变化时 onAreaChanged 已置空重生成)
    if (this.particles.length === 0) this.genParticles();
    const ctx = this.ctx;
    ctx.clearRect(0, 0, w, h);
    // 阶段 1: 灰色整体遮罩快速淡出 (由"灰字遮盖"过渡到斑点粒子)
    const maskAlpha = 1 - Math.min(1, elapsed / MASK_FADE_MS);
    if (maskAlpha > 0) {
      ctx.globalAlpha = 0.32 * maskAlpha;
      ctx.fillStyle = this.particleColor;
      ctx.fillRect(0, 0, w, h);
    }
    // 阶段 2: 斑点粒子逐个延迟消散 + 向外微漂移 (tdesktop 噪点剥落)
    for (let i = 0; i < this.particles.length; i++) {
      const p = this.particles[i];
      const t = (elapsed - p.delayMs) / p.durMs;
      let alpha = 0;
      if (t <= 0) {
        alpha = 0.9;
      } else if (t < 1) {
        alpha = 0.9 * (1 - t);
      }
      if (alpha <= 0) continue;
      const drift = Math.min(1, Math.max(0, t)) * MAX_DRIFT_VP;
      ctx.globalAlpha = alpha;
      ctx.fillStyle = this.particleColor;
      ctx.beginPath();
      ctx.arc(p.x + p.dx * drift, p.y + p.dy * drift, p.radius, 0, Math.PI * 2);
      ctx.fill();
    }
    ctx.globalAlpha = 1;
  }

  build() {
    Stack({ alignContent: Alignment.Center }) {
      // 真实文本垫底 (正常色; 动画期间被粒子遮罩盖住, 消散后露出)
      Text(this.text)
        .fontSize(this.fontSize)
        .lineHeight(this.lineHeight)
        .fontColor($r('app.color.pc_text'))
      // 尺寸就绪后才挂 Canvas (组件尺寸由文本布局决定, onAreaChange 回填)
      if (this.sizeW > 0 && this.sizeH > 0) {
        Canvas(this.ctx)
          .width(this.sizeW)
          .height(this.sizeH)
          .onReady((): void => { this.tryStart(); })
          // 点击粒子层 = 跳过动画立即揭示; TapGesture 同时消费点击防冒泡到行 (项目惯例)
          .gesture(TapGesture().onAction((): void => { this.finishAnimation(); }))
      }
    }
    .onAreaChange((oldArea: Area, newArea: Area): void => { this.onAreaChanged(oldArea, newArea); })
    .onVisibleAreaChange([0.0], (isVisible: boolean, currentRatio: number): void => {
      this.onVisChanged(isVisible);
    })
  }
}

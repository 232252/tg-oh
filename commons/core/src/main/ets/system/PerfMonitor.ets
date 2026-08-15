import { Logger } from './Logger';
import { displaySync } from '@kit.ArkGraphics2D';
import { AppConfig } from '../service/AppConfig';

const L: Logger = Logger.module('PerfMonitor');

/**
 * 性能量化基准采集器 (displaySync 帧回调 + onScrollIndex 事件级采样)
 *
 * 用途: 消息列表滚动 / 会话列表滚动 / 浮层动画的 FPS 量化测量, 消息渲染构建耗时打点。
 * 方法: ① displaySync.on('frame') 逐帧回调 (API 11+), 统计窗口内帧间隔,
 *       计算 avgFps / emaFps (EMA 指数移动平均平滑瞬时抖动) / minFps /
 *       p95 帧耗时 / jank 数 (帧间隔 > 2× 中位数);
 *       ② scrollIndexTick/scrollIndexEnd — List.onScrollIndex 事件间隔统计,
 *       无 displaySync 依赖的滚动节奏代理指标 (事件级, 与帧统计互补);
 *       ③ timeIt('build-items', () => buildItems(...)) — 消息渲染构建耗时。
 * 输出: 统一 Logger (tag=TGOH/PerfMonitor), 设备侧 `hdc shell hilog | grep TGOH/PerfMonitor` 即可采集。
 * 成本: 仅在 begin()/end() 等窗口内计数, 常态零开销; 回调仅做时间戳差值。
 * 门控 (R49 F89, R30 FIX-W6 同款): AppConfig.debugEnabled=false (发布版) 时全部采集/
 * 日志入口 no-op — 不创建 displaySync、不采样、不输出, 滚动/构建热路径零遥测开销。
 * 参考: tdesktop 120Hz 平滑滚动 / TMessagesProj 90fps 目标 → 阈值见 docs 性能基准报告。
 */
export class PerfMonitor {
  private static instance: PerfMonitor;
  private sync: displaySync.DisplaySync | undefined = undefined;
  private active: boolean = false;
  private scenario: string = '';
  private startTime: number = 0;
  private frameCount: number = 0;
  private minInterval: number = Number.MAX_VALUE;
  private maxInterval: number = 0;
  private intervals: number[] = [];
  /** 是否已打印 displaySync 初始化失败告警 (防刷屏) */
  private warned: boolean = false;
  /** 链路计时起点表 (跨异步场景: key→时间戳, 如消息发送→回显 send-start→send-echo) */
  private markStarts: Map<string, number> = new Map();
  /** 帧间隔采样上限 (防超长窗口内存/统计膨胀, 滚动场景可达数千帧) */
  private static readonly MAX_SAMPLES: number = 6000;
  /** 真实窗口开始时刻 (end 时计算含首帧/尾帧的真实时长) */
  private windowStartMs: number = 0;
  // ---- onScrollIndex 事件级采样 (列表滚动节奏代理指标, 与 displaySync 帧统计互补) ----
  private idxActive: boolean = false;
  private idxStartMs: number = 0;
  private idxWindowStartMs: number = 0;
  private idxIntervals: number[] = [];
  private idxMinInterval: number = Number.MAX_VALUE;
  private idxMaxInterval: number = 0;

  static getInstance(): PerfMonitor {
    if (!PerfMonitor.instance) {
      PerfMonitor.instance = new PerfMonitor();
    }
    return PerfMonitor.instance;
  }

  /** 开始测量场景 (幂等: 已激活时忽略重复 begin) */
  begin(scenario: string): void {
    // R49 F89 调试门控: 发布版 (debugEnabled=false) 不创建 displaySync、不采集 —
    // end() 随 active=false 自然 no-op (R30 FIX-W6 门控同款, 先例 TDLibService:310)
    if (!AppConfig.getInstance().debugEnabled) return;
    if (this.active) return;
    if (this.sync === undefined) {
      try {
        this.sync = displaySync.create();
        // 帧回调: 记录帧间隔 (ns → ms), 计 jank (帧间隔 > 2× 中位数为一次卡顿)
        this.sync.on('frame', (info: displaySync.IntervalInfo): void => {
          if (!this.active) return;
          this.frameCount++;
          const nowMs = info.timestamp / 1000000;
          if (this.frameCount > 1) {
            const interval = nowMs - this.startTime;
            if (interval > 0) {
              if (interval < this.minInterval) this.minInterval = interval;
              if (interval > this.maxInterval) this.maxInterval = interval;
              // 采样截断 (超上限停止记录, 帧率统计保持有效)
              if (this.intervals.length < PerfMonitor.MAX_SAMPLES) {
                this.intervals.push(interval);
              }
            }
          }
          this.startTime = nowMs;
        });
      } catch (e) {
        if (!this.warned) {
          this.warned = true;
          L.warn('displaySync 初始化失败, 性能测量不可用: %{public}s', JSON.stringify(e));
        }
        return;
      }
    }
    this.active = true;
    this.scenario = scenario;
    this.frameCount = 0;
    this.minInterval = Number.MAX_VALUE;
    this.maxInterval = 0;
    this.intervals = [];
    this.startTime = 0;
    // 记录真实窗口起点 (end 时计算含首帧/尾帧时长)
    this.windowStartMs = Date.now();
    try {
      this.sync.start();
    } catch (e) {
      this.active = false;
    }
  }

  /** 结束测量并输出统计 (Logger tag=TGOH/PerfMonitor) */
  end(): void {
    if (!this.active) return;
    this.active = false;
    try {
      this.sync?.stop();
    } catch (e) {
      // 停止失败忽略 (下轮 begin 会重新 start)
    }
    const scenario = this.scenario;
    if (this.intervals.length === 0) {
      L.info('{"scenario":"%{public}s","frames":0,"note":"no-frame"}', scenario);
      return;
    }
    // windowMs 用真实窗口时长 (begin→end, 含首帧/尾帧), 帧间隔和仅用于 avgFps 推导
    const windowMs = Math.max(1, Date.now() - this.windowStartMs);
    this.reportStats(scenario, windowMs, this.intervals, this.minInterval, this.maxInterval);
    // 清空大数组引用 (防窗口数据残留)
    this.intervals = [];
    this.startTime = 0;
  }

  /** 共享统计输出 (帧回调 / onScrollIndex 事件级采样共用, JSON schema 一致:
   *  avgFps/emaFps/minFps/maxFps/p95Ms/p99Ms/jank/jankRatio, frames=采样点数) */
  private reportStats(scenario: string, windowMs: number, intervals: number[],
    minIntervalMs: number, maxIntervalMs: number): void {
    // 排序取中位数 (p50) 与 p95/p99 (ArkTS 无内置百分位)
    const sorted = intervals.slice().sort((a: number, b: number): number => a - b);
    const mid = sorted[Math.floor(sorted.length / 2)];
    const p95 = sorted[Math.min(sorted.length - 1, Math.floor(sorted.length * 0.95))];
    // p99 (长尾卡顿更敏感)
    const p99 = sorted[Math.min(sorted.length - 1, Math.floor(sorted.length * 0.99))];
    // jank: 帧间隔 > 2× 中位数 (典型帧耗时翻倍即视为卡顿帧)
    let jank = 0;
    for (const it of sorted) {
      if (it > mid * 2) jank++;
    }
    // 窗口总时长 = 采样间隔之和; 平均 FPS = 采样点数 / 总时长
    let durationMs = 0;
    for (const it of intervals) {
      durationMs += it;
    }
    const avgFps = durationMs > 0 ? (intervals.length * 1000) / durationMs : 0;
    // EMA 指数移动平均 (对帧间隔序列平滑, alpha=0.2 ≈ 5 帧等效窗口; 首值=首个采样):
    // 输出 emaFps 反映窗口末端平滑后的瞬时 FPS, 抗单帧尖峰抖动; 长尾卡顿仍看 p95/p99
    let emaInterval = intervals.length > 0 ? intervals[0] : 0;
    const alpha = 0.2;
    for (let i = 1; i < intervals.length; i++) {
      emaInterval = alpha * intervals[i] + (1 - alpha) * emaInterval;
    }
    const emaFps = emaInterval > 0 ? 1000 / emaInterval : 0;
    // hilog 不支持 %{public}.1f 精度修饰 (占位符解析失败原样输出); 浮点统一走 %{public}s + toFixed(1)
    const minFps = maxIntervalMs > 0 ? 1000 / maxIntervalMs : 0;
    const maxFps = minIntervalMs > 0 && minIntervalMs < Number.MAX_VALUE ? 1000 / minIntervalMs : 0;
    const jankRatio = intervals.length > 0 ? (jank * 100 / intervals.length) : 0;
    L.info(
      '{"scenario":"%{public}s","windowMs":%{public}d,"frames":%{public}d,"avgFps":%{public}s,"emaFps":%{public}s,"minFps":%{public}s,"maxFps":%{public}s,"p95Ms":%{public}s,"p99Ms":%{public}s,"jank":%{public}d,"jankRatio":%{public}s}',
      scenario, windowMs, intervals.length, avgFps.toFixed(1),
      emaFps.toFixed(1), minFps.toFixed(1), maxFps.toFixed(1), p95.toFixed(1), p99.toFixed(1), jank, jankRatio.toFixed(1));
  }

  // ---------- onScrollIndex 事件级采样 (消息列表滚动节奏代理指标) ----------
  /** 滚动索引事件采样: 消息列表 List.onScrollIndex 每次回调调用一次。
   *  onScrollIndex 仅在首/末可见项下标变化时触发, 手指拖动滚动时约每帧一次 —
   *  统计的是 UI 线程"列表响应节奏"而非渲染帧率 (渲染帧率看 displaySync 的
   *  chat-list-scroll); 无 displaySync 依赖, 环境受限时可回退使用。
   *  幂等: 采样中重复调用续采, 结束后再次调用自动重新开窗。 */
  scrollIndexTick(): void {
    // R49 F89 调试门控: 发布版不采样 (onScrollIndex 热路径零开销; scrollIndexEnd 随 idxActive=false 自然 no-op)
    if (!AppConfig.getInstance().debugEnabled) return;
    const now = Date.now();
    if (!this.idxActive) {
      this.idxActive = true;
      this.idxIntervals = [];
      this.idxMinInterval = Number.MAX_VALUE;
      this.idxMaxInterval = 0;
      this.idxWindowStartMs = now;
    } else {
      const interval = now - this.idxStartMs;
      if (interval > 0) {
        if (interval < this.idxMinInterval) this.idxMinInterval = interval;
        if (interval > this.idxMaxInterval) this.idxMaxInterval = interval;
        // 采样截断 (超上限停止记录, 统计保持有效)
        if (this.idxIntervals.length < PerfMonitor.MAX_SAMPLES) {
          this.idxIntervals.push(interval);
        }
      }
    }
    this.idxStartMs = now;
  }

  /** 结束索引间隔采样并输出统计 (调用方在 List.onScrollStop 时调用; 输出与帧统计同 JSON schema,
   *  frames=索引事件数; scenario='chat-list-scroll-idx') */
  scrollIndexEnd(): void {
    if (!this.idxActive) return;
    this.idxActive = false;
    const scenario = 'chat-list-scroll-idx';
    if (this.idxIntervals.length === 0) {
      L.info('{"scenario":"%{public}s","frames":0,"note":"no-index-tick"}', scenario);
      return;
    }
    const windowMs = Math.max(1, Date.now() - this.idxWindowStartMs);
    this.reportStats(scenario, windowMs, this.idxIntervals, this.idxMinInterval, this.idxMaxInterval);
    this.idxIntervals = [];
    this.idxMinInterval = Number.MAX_VALUE;
    this.idxMaxInterval = 0;
  }

  /** 一次性耗时打点 (数据层加载/首屏渲染等, 非帧率场景); 消息渲染构建固定用 'build-items' 场景 key */
  mark(scenario: string, durationMs: number): void {
    // R49 F89 调试门控: 发布版不输出遥测日志
    if (!AppConfig.getInstance().debugEnabled) return;
    L.info('{"scenario":"%{public}s","durationMs":%{public}d}', scenario, Math.round(durationMs));
  }

  /** 同步函数耗时打点包装: 执行 fn 并输出耗时 (消息渲染构建 buildItems 计时标准入口,
   *  与手写 t0/mark 等价; fn 异常原样外抛, 打点语义不影响调用结果) */
  timeIt<T>(scenario: string, fn: () => T): T {
    // R49 F89 调试门控: 发布版跳过计时直接执行 fn (打点语义不影响调用结果)
    if (!AppConfig.getInstance().debugEnabled) return fn();
    const t0 = Date.now();
    const r = fn();
    this.mark(scenario, Date.now() - t0);
    return r;
  }

  /** 链路计时起点 (仅记录时间戳不输出; 同名重复调用覆盖, 防重入残留)。
   *  场景: 消息发送→本端回显 — History.sendTextEx 起点 'send-start',
   *        TDLib 回执消息替换乐观占位 (回显完成) 打 'send-echo'。 */
  markStart(key: string): void {
    // R49 F89 调试门控: 发布版不记录计时起点 (markEnd 随 map 空自然 no-op)
    if (!AppConfig.getInstance().debugEnabled) return;
    this.markStarts.set(key, Date.now());
  }

  /** 链路计时终点: 计算耗时并输出 TGOH_PERF JSON (与 mark() 同格式; 无起点则静默忽略) */
  markEnd(key: string): void {
    // R49 F89 调试门控: 发布版跳过 (与 markStart 门控配套, 零查表零输出)
    if (!AppConfig.getInstance().debugEnabled) return;
    const t0 = this.markStarts.get(key);
    if (t0 === undefined) return;
    this.markStarts.delete(key);
    this.mark(key, Date.now() - t0);
  }

  /** 丢弃未完成的计时起点 (失败路径兜底, 不输出) */
  markAbort(key: string): void {
    this.markStarts.delete(key);
  }
}

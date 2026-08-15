/**
 * StickerScheduler: 全局 TGS 贴纸渲染调度器
 *
 * 取代"每可见贴纸一个 setInterval 主线程逐帧同步渲染"的旧模式
 * (旧模式同屏 N 贴纸 = N 路定时器, 且多贴纸可能突发同一帧渲染,
 * 10 贴纸同帧 ≈ 10×1ms 主线程成本 → 滚动卡顿)。
 *
 * - 单一 tick (16ms; 活跃≥6 时提频到 8ms) 驱动所有活跃贴纸 (系统定时器 N → 1)
 * - 每帧渲染预算 BUDGET=3 个贴纸 (轮转): 同屏贴纸多时把"突发多贴纸同帧渲染"
 *   摊平到多帧, 主线程单帧成本 ≤ BUDGET×单贴纸成本
 * - 活跃贴纸 ≥6 时轮转周期 = 16×⌈active/3⌉ ≥ 32ms 播放降速 → 提高 tick 频率
 *   到 8ms, 轮转周期减半恢复全速 (单 tick 渲染成本不变, 仅定时器频率翻倍)
 * - 活跃贴纸 ≤ BUDGET 时每 tick 全渲染 (单贴纸场景帧率零损失)
 * - 贴纸自身播放帧率节流由 StickerAnimView.tickFrame 负责 (播放速度不变)
 *
 * 注册协议: StickerAnimView startTgs 注册 / stopTgs 注销 / 滚出视野注销。
 */
export class StickerScheduler {
  private static sInstance: StickerScheduler = new StickerScheduler();

  static getInstance(): StickerScheduler {
    return StickerScheduler.sInstance;
  }

  /** 每帧渲染预算 (贴纸数): 超过则轮转摊平 */
  private static readonly BUDGET: number = 3;
  /** 调度 tick 间隔 (ms) */
  private static readonly TICK_MS: number = 16;
  /** 活跃贴纸数 ≥ 此值时切高频 tick (16ms 轮转下单贴纸周期 = 16×⌈active/3⌉, active=6 即 32ms 播放降速) */
  private static readonly HIGH_ACTIVE_THRESHOLD: number = 6;
  /** 高频 tick 间隔 (ms): 轮转周期减半, 单贴纸恢复 ≈16ms 全速播放 */
  private static readonly HIGH_TICK_MS: number = 8;

  private ticks: Map<number, () => void> = new Map();
  private order: number[] = [];
  private cursor: number = 0;
  private timer: number = -1;
  /** 当前定时器间隔 (活跃数跨阈值时需重建定时器改周期) */
  private tickMs: number = StickerScheduler.TICK_MS;

  register(key: number, tick: () => void): void {
    if (this.ticks.has(key)) return;
    this.ticks.set(key, tick);
    this.order.push(key);
    this.ensureTimer();
  }

  unregister(key: number): void {
    if (!this.ticks.has(key)) return;
    this.ticks.delete(key);
    this.order = this.order.filter((k: number): boolean => k !== key);
    if (this.order.length === 0) {
      this.stopTimer();
      this.cursor = 0;
    } else if (this.cursor >= this.order.length) {
      this.cursor = 0;
    }
  }

  private ensureTimer(): void {
    const tickMs = this.tickInterval();
    if (this.timer >= 0) {
      // 活跃数跨阈值 → tick 间隔变化, 重建定时器 (setInterval 不支持改周期)
      if (this.tickMs !== tickMs) {
        clearInterval(this.timer);
        this.timer = setInterval(() => { this.tickAll(); }, tickMs) as number;
        this.tickMs = tickMs;
      }
      return;
    }
    this.timer = setInterval(() => { this.tickAll(); }, tickMs) as number;
    this.tickMs = tickMs;
  }

  /** 按活跃贴纸数选 tick 间隔: ≥6 时提高频率 (8ms), 轮转周期减半防播放降速 */
  private tickInterval(): number {
    return this.order.length >= StickerScheduler.HIGH_ACTIVE_THRESHOLD
      ? StickerScheduler.HIGH_TICK_MS
      : StickerScheduler.TICK_MS;
  }

  private stopTimer(): void {
    if (this.timer >= 0) {
      clearInterval(this.timer);
      this.timer = -1;
    }
  }

  /** 单 tick: 按预算渲染 (≤BUDGET 全渲染; 超过按连续窗口轮转) */
  private tickAll(): void {
    const active = this.order.length;
    if (active === 0) return;
    // 连续窗口: 每 tick 渲染 order[cursor .. cursor+budget) 连续段,
    // cursor 每 tick 平移 budget → 窗口在环上首尾相接滑动,
    // 任何 active 都能在一轮内覆盖所有下标 (active=4, BUDGET=3 时
    // 窗口依次为 [0,3), [3,2), [2,1), [1,0), 无"游标永远落不到的下标")
    const budget = Math.min(active, StickerScheduler.BUDGET);
    for (let i = 0; i < budget; i++) {
      const key = this.order[(this.cursor + i) % active];
      const fn = this.ticks.get(key);
      if (fn !== undefined) {
        fn();
      }
    }
    this.cursor = (this.cursor + budget) % active;
  }
}

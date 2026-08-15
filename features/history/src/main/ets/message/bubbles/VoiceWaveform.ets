// R64-2a: 自 ui/panels/VoiceWaveform.ets 迁入 (纯移动)
/**
 * 语音波形纯函数集 (从 TGVoiceBubble 拆出, 无 UI 无组件状态)。
 * - buildWaveformBars: waveform 样本 → waveBars 根竖条 (tdesktop PaintWaveform 1D grid
 *   算法, 值域 0-31; 详见下方注释)
 * - estimateWaveformBars: 无真实 waveform 数据时估算波形 (tdesktop FillWaveform 同语义
 *   随机条, 确定性种子跨重渲染稳定)
 * - barHeight: 波形条高度 (px): 0-31 → 3-30
 * - playedRatio: 已播比例 0-1 (波形着色: 前 N 根蓝, 其余灰)
 * 模块级缓存: 以波形数组引用为键 (每条消息持独立数组, 不会串消息),
 * 播放进度变化触发重渲染时不重复聚合。
 *
 * R24 FIX-05-4: 聚合算法对齐 tdesktop PaintWaveform (history_view_document.cpp:253-328):
 *   累积误差分段 + 段内取 max + 按全局峰值 wavemax 归一化。修旧「均匀分段取 max」
 *   (seg=ceil(100/33)=4) 在真实波形 100 样本 → 33 根时第 25 根起样本越界塌 0
 *   (右 1/4 平线) 的问题; 归一化基准由固定 31 改为 wavemax+1 (说话轻的录音整体放大,
 *   说话响的录音钳制, 与 PC 端视觉一致)。
 */

/** 波形聚合缓存 (模块级, 最多持有一份最近聚合结果) */
let lastWaveSrc: number[] | undefined = undefined;
let waveCache: number[] = [];

/**
 * 波形聚合: waveform 样本 → waveBars 根竖条 (输出值域 0-31, 0 = 最低条)。
 * 算法翻译自 tdesktop PaintWaveform (history_view_document.cpp:253-328):
 * - 根数 barCount = min(waveBars, 样本数) (样本少于目标根数时每样本一根)
 * - 样本分段走累积误差 (sum += barCount - 样本数), 每根条取段内 max, 段边界样本
 *   落入下一根条前半区时计入该条 (与 tdesktop sum 阈值 (barCount+1)/2 一致)
 * - 归一化: barNormValue = wavemax+1 (全局峰值+1), 条值 = (max*31 + norm/2) / norm
 *   (整数取整与 tdesktop floor 语义一致, maxDelta=31 对应 barHeight 值域)
 */
export function buildWaveformBars(src: number[], waveBars: number): number[] {
  if (src === lastWaveSrc) {
    return waveCache;
  }
  if (src.length === 0) {
    lastWaveSrc = src;
    waveCache = [];
    return waveCache;
  }
  let wavemax = 0;
  for (let k = 0; k < src.length; k++) {
    const v = src[k];
    if (v > wavemax) wavemax = v;
  }
  const norm = wavemax + 1;
  const barCount = Math.min(waveBars, src.length);
  const halfThreshold = Math.floor((barCount + 1) / 2);
  const bars: number[] = [];
  let sum = 0;
  let maxValue = 0;
  for (let i = 0; i < src.length; i++) {
    const value = src[i];
    if (sum + barCount < src.length) {
      // 样本不属于本根条的结束区 → 累计段内峰值
      if (value > maxValue) maxValue = value;
      sum += barCount;
      continue;
    }
    // 画一根条 (tdesktop: sum = sum + barCount - wfSize)
    sum = sum + barCount - src.length;
    if (sum < halfThreshold && value > maxValue) {
      maxValue = value;   // 边界样本落入本根条后半区 → 计入
    }
    // 归一化 (tdesktop: ((maxValue*maxDelta) + (barNormValue/2)) / barNormValue)
    bars.push(Math.floor((maxValue * 31 + norm / 2) / norm));
    // 重置段内峰值 (tdesktop: 下根条前半区仍有样本则用当前样本作初值)
    maxValue = (sum < halfThreshold) ? 0 : value;
  }
  lastWaveSrc = src;
  waveCache = bars;
  return bars;
}

/**
 * 估算波形 (无真实 waveform 数据时兜底, tdesktop FillWaveform 同语义随机条,
 * history_view_document.cpp:210-226; 与发送侧 HistoryUtils.generateEstimatedWaveform
 * 视觉风格一致 — 开头渐强/中间平稳/结尾渐弱包络)。
 * 确定性种子由时长派生 → 同一消息跨重渲染/复用波形稳定 (不闪变);
 * 返回 waveBars 根 (值域 0-31, 直接可渲染, 不经聚合)。
 */
export function estimateWaveformBars(durationSec: number, waveBars: number): number[] {
  let seed = Math.max(1, Math.round(durationSec * 1000)) & 0xFFFF;
  if (seed <= 0) seed = 42;   // 时长缺失兜底种子 (防全 0 平条)
  const nextRand = (): number => {
    seed = (seed * 1103515245 + 12345) & 0x7FFFFFFF;
    return (seed >> 16) & 0x1F;   // 0-31
  };
  const bars: number[] = [];
  for (let i = 0; i < waveBars; i++) {
    const progress = i / waveBars;
    // 包络: 开始渐强, 中间平稳, 结尾渐弱
    let envelope = 1.0;
    if (progress < 0.1) {
      envelope = progress / 0.1;
    } else if (progress > 0.85) {
      envelope = (1.0 - progress) / 0.15;
    }
    envelope = Math.max(0.1, Math.min(1.0, envelope));
    const raw = nextRand();
    // 混合: 70% 包络缩放 + 30% 随机
    const value = Math.min(31, Math.round(raw * envelope * 0.7 + nextRand() * 0.3));
    bars.push(Math.max(2, value));   // 最小 2 避免静音感
  }
  return bars;
}

/** 波形条高度 (px): 0-31 → 3-30 */
export function barHeight(v: number): number {
  const h = Math.round(3 + (v / 31) * 27);
  return h;
}

/** 已播比例 0-1 (用于波形着色: 前 N 根蓝, 其余灰) */
export function playedRatio(pos: number, dur: number): number {
  if (dur <= 0) return 0;
  return Math.min(1, pos / dur);
}

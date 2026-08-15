/**
 * PlayerStateMachine — 播放状态机守卫与代数封装 (R64 自 core/data/MediaPlayer.ets 重建)
 *
 * 迁移来源: commons/core/src/main/ets/data/MediaPlayer.ets
 * - 引擎常量 (看门狗/流式窗口/staging/位置记忆/偏好键) 原 L184-242
 * - tailChunkOf (原 L244-251)、waitAvState (原 L794-811)、prepareWithWatchdog (原 L813-827)
 * - PlayChainCtx 播放链上下文 (原 L48-71)
 * - 代数规则 (playGen/intentGen/fdGen) 的规范判定函数 — 门面 MediaPlayer 与各组件
 *   (StreamSource/AudioQueue/SourceStrategy) 共用, 语义与旧内联判定逐条一致。
 *
 * 代数机制 (切链竞态防护, R64 红线 8 保留):
 * - playGen: 每次 play/stop 递增, 作废在途旧播放链 (异步链在每个 await 点自检代数);
 * - intentGen: 公开 play* 入口与 stop 递增, 流式链等待前缀后自检 (防"先点消息的迟到
 *   流式链压掉后点消息");
 * - fdGen: 当前 this.fd 的归属代数, discardChain 按代数判定是否由本链关闭 fd (防 ABA)。
 */
import { media } from '@kit.MediaKit';
import { Logger } from '@tgoh/core';

const L: Logger = Logger.module('PlayerStateMachine');

/**
 * 播放链上下文 (FIX-07-9: 起播链与 bindEvents 闭包共享; 链内可变 retried, 按代数作废 —
 * 新链/stop 后本链迟到的错误回调自检 gen 不匹配即忽略)。
 * fileId/streaming: 流式前缀链 (边下边播) 标记 — 失败自动降级"等全量后重播", 仅一次防递归。
 */
export interface PlayChainCtx {
  gen: number;
  /** 流式链关联的 TDLib 文件 id (0=非流式链, 失败走常规错误路径) */
  fileId: number;
  /** 是否流式前缀链 (失败自动降级等全量重播) */
  streaming: boolean;
  /** 本链是否已触发降级重试 (error 双信号/异常路径防重复) */
  retried: boolean;
  /** 坑19: 本链 fdSrc 锚定时的文件大小 (fdSrc 赋值瞬间, 播放器 EOF 窗口;
   *  0=dataSrc 链/未知 — 提前 EOF 判定基准, 见 isEarlyEof) */
  fdAnchorSize: number;
  /** 坑19: 提前 EOF 续播位置 (ms; 0=未判定, 走常规"等全量后从头播"降级) */
  resumeMs: number;
  surfaceId: string;
  loop: boolean;
  muted: boolean;
  msgId: number;
  dialogId: number;
}

/**
 * 播放状态机常量与守卫 (旧 MediaPlayer 私有静态成员, R64 集中于此)。
 * 各数值/语义与旧实现逐条一致, 变更须对照 core/data/MediaPlayer.ets 原值。
 */
export class PlayerStateMachine {
  private constructor() {}   // 纯静态工具类, 禁止实例化

  // ===== 位置记忆/偏好 (原 MediaPlayer L184-191) =====
  static readonly VOICE_POS_MAX: number = 200;
  static readonly VIDEO_POS_MAX: number = 200;
  /** 音量持久化偏好键 (AppConfig 通用键值, 值 0-1 字符串) */
  static readonly PREFS_KEY_VOLUME: string = 'mediaVolume';
  /** 倍速持久化偏好键 (值如 '1.25' 字符串) */
  static readonly PREFS_KEY_SPEED: string = 'mediaSpeed';
  /** 合法倍速集合 (持久化恢复校验用, 与 toPlaybackSpeed 七档一致) */
  static readonly SPEED_VALUES: number[] = [0.5, 0.75, 1, 1.25, 1.75, 2, 3];

  // ===== 看门狗 (原 MediaPlayer L192-206) =====
  /** 起播看门狗超时: 本地文件起播通常秒级; play() 发出后超时仍未进入 playing → 判播放失败
   *  (文件损坏/解码卡死), 10s 覆盖慢解码余量 */
  static readonly START_WATCHDOG_MS: number = 10000;
  /** R56 M3: prepare 看门狗超时 — AVPlayer.prepare() 在流式前缀/慢网下可能挂起无任何事件
   *  (无超时事件, 官方仅 error/stateChange 双信号), 30s 未转 prepared → 抛错走现有
   *  retryFullPlay 全量降级链 (防 UI 永久 Loading) */
  static readonly PREPARE_WATCHDOG_MS: number = 30000;
  /** R6: 本地完整文件 (fdSrc 通道) prepare 预算 — 文件已在磁盘, prepare 挂 15s 即属
   *  异常 (损坏/格式问题), 提前走失败卡/降级链, 用户不再干等 30s 黑屏转圈 */
  static readonly PREPARE_WATCHDOG_LOCAL_MS: number = 15000;
  /** 坑19: 提前 EOF 补水位等待超时 (ms) — 播放器消费完 fdSrc 锚定窗口后, 等待下载
   *  前缀补足续播余量 (经 MediaStore.onPrefixWatermark 事件订阅, updateFile 驱动
   *  ≤5Hz 合并, 见 waitRefill); 超时放弃续播走"等全量后重播"降级 (REFERENCE §4.5
   *  一切 waitForFile 必须有绝对截止, 20s 与 MediaStore.STREAM_PREFIX_TIMEOUT_MS 对齐) */
  static readonly EOF_REFILL_TIMEOUT_MS: number = 20000;

  // ===== FIX-07-9 流式播放前缀 (07-9, 原 MediaPlayer L207-213) =====
  /** readFilePart 前缀落盘: 单段读取上限 (TDLib readFilePart 无硬性上限, 256KB/次平衡网络往返) */
  static readonly STREAM_STAGE_CHUNK: number = 256 * 1024;
  /** readFilePart 前缀落盘: 读取总量上限 (防无界读 TDLib 缓存) */
  static readonly STREAM_STAGE_MAX: number = 2 * 1024 * 1024;
  /** readFilePart 前缀落盘: 最小可播字节 (过小拒绝 — 防播放即 EOF 闪断, 调用方走全量降级) */
  static readonly STREAM_STAGE_MIN: number = 256 * 1024;

  // ===== R54 D1: dataSrc 流式链 (AVPlayer.dataSrc 边下边播, API 12+, 原 L215-242) =====
  /** 头部窗口字节数 (downloadFile limit, 到量自动取消; 起播前须就绪) */
  static readonly DATASRC_HEAD_CHUNK: number = 1024 * 1024;
  /** 尾部窗口基准字节数 (mp4 moov 预取 — moov 通常在文件尾, 官方约束 "moov 前字段 <10M",
   *  尾部窗口就绪即可 prepare, 否则 prepare 阻塞至全量下载完 = 边下边播失效)。
   *  R56 M2: 实际窗口按文件大小动态放大 (tailChunkOf, 上限 DATASRC_TAIL_CHUNK_MAX),
   *  固定 1MB 对 >50MB 视频的 moov 头 (>10MB) 不够 → prepare 仍阻塞至全量 */
  static readonly DATASRC_TAIL_CHUNK: number = 1024 * 1024;
  /** R56 M2: 尾部窗口动态上限 (4MB) — 超过后 moov 头字段 >10MB 的概率极低, 防大文件无谓多下 */
  static readonly DATASRC_TAIL_CHUNK_MAX: number = 4 * 1024 * 1024;
  /** R56 M2: 尾部窗口按文件大小缩放比例 (size×2%) — 50MB→1MB(基准), 100MB→2MB, 200MB→4MB(封顶) */
  static readonly DATASRC_TAIL_RATIO: number = 0.02;
  /** 回调单片有界等待 (ms): 未就绪区间忙等上限 — 分片返回, 防单次调用长时间阻塞 UI 线程 */
  static readonly DATASRC_WAIT_SLICE_MS: number = 30;
  /** 回调累计等待上限 (ms): 超限返回 -2 → 现有 retryFromError 全量降级链兜底, 绝不无限挂起。
   *  R6-6 (真机 20:20 appfreeze 实锤): 该回调在部分设备跑在 JS 主线程 — 长忙等把 UI 卡死
   *  6s+ → 系统 THREAD_BLOCK_6S 直接杀进程 ("点视频几秒后闪退")。R6-9 再降至 500ms:
   *  正常消费时下载前缀领先 (罕见忙等); R6-9 区间表判据消灭"空洞误判读零"后, -2 频率大幅
   *  下降, 500ms 预算只在真停滞时触发降级。
   *  R63-B2 (真机塌线实锤): 500ms → 3000ms — 视频起播水位抬高到 12% 后播放可能短暂追平
   *  /超过下载速度, 慢网抖动下回调连续无新字节 <3s 属正常回补窗口; 原 500ms 在此窗口返回
   *  -2 → AVPlayer error → 播放器实例重链 (release 旧实例 + 新实例重绑同一 surfaceId)
   *  → 窗口 surface 几何退化 ("画面塌成一条线")。3s 预算只在真停滞 (断网/取消) 触发降级;
   *  忙等分片 (DATASRC_WAIT_SLICE_MS=30ms) 不变, R6-6 主线程卡死风险不回归 (单次调用
   *  最多 30ms 阻塞, 累计等待分布在回调间, 不构成连续长忙等)。 */
  static readonly DATASRC_WAIT_TOTAL_MS: number = 3000;
  /** 尾部窗口就绪轮询超时 (ms) */
  static readonly DATASRC_TAIL_TIMEOUT_MS: number = 15000;

  /** R56 M2: moov 尾部窗口按文件大小动态取值 (max(基准1MB, min(4MB, size×2%))).
   *  修复: 固定 1MB 对 moov 头 >10MB 的大视频无效 — prepare 会阻塞至全量下载完
   *  (边下边播失效), 窗口放大后 prepare 可提前完成 */
  static tailChunkOf(size: number): number {
    const scaled: number = Math.floor(size * PlayerStateMachine.DATASRC_TAIL_RATIO);
    return Math.max(PlayerStateMachine.DATASRC_TAIL_CHUNK,
      Math.min(PlayerStateMachine.DATASRC_TAIL_CHUNK_MAX, scaled));
  }

  // ===== 代数规则 (playGen/intentGen/fdGen 规范判定, 语义同旧内联) =====

  /** 播放链代数存活: gen 仍为当前 playGen (异步链 await 点自检用) */
  static isPlayAlive(gen: number, playGen: number): boolean {
    return gen === playGen;
  }

  /** dataSrc 回调代数存活: 链未过期 且 fd 在册 且 fd 归属本链 (对应旧
   *  `gen !== playGen || fd < 0 || fdGen !== gen` 的取反) */
  static isFdAlive(fd: number, fdGen: number, gen: number, playGen: number): boolean {
    return fd >= 0 && fdGen === gen && gen === playGen;
  }

  /** fd 归属本链 (discardChain/releaseInternal 关闭判据: this.fd === fd && this.fdGen === gen) */
  static isFdOwner(fd: number, fdGen: number, gen: number): boolean {
    return fd === fdGen && fdGen === gen;
  }

  // ===== AVPlayer 状态守卫 (原 MediaPlayer 私有方法逐字迁移) =====

  /** R6-4: 轮询等待 AVPlayer 到达目标状态 — fdSrc/dataSrc 属性赋值后的状态转换
   *  (idle→initialized) 是异步事件, 同步读 av.state 可能仍是旧态。10ms 间隔, 超时 false。 */
  static async waitAvState(av: media.AVPlayer, want: string, timeoutMs: number): Promise<boolean> {
    const deadline: number = Date.now() + timeoutMs;
    while (Date.now() < deadline) {
      let st: string = '';
      try {
        st = av.state;
      } catch (e) {
        return false;   // 实例已失效
      }
      if (st === want) {
        return true;
      }
      await new Promise<void>((resolve) => setTimeout(resolve, 10));
    }
    return false;
  }

  /** R56 M3: prepare 看门狗 — AVPlayer.prepare() 无官方超时事件 (流式前缀/损坏文件可挂起),
   *  超 PREPARE_WATCHDOG_MS 未转 prepared → reject, 由 play() catch 走 retryFullPlay
   *  全量降级链 (防 UI 永久 Loading; 与 START_WATCHDOG_MS 起播看门狗互补) */
  static prepareWithWatchdog(av: media.AVPlayer, timeoutMs: number = PlayerStateMachine.PREPARE_WATCHDOG_MS): Promise<void> {
    return new Promise<void>((resolve: () => void, reject: (e: Object) => void) => {
      const timer: number = setTimeout(() => {
        L.warn('prepare 看门狗超时 %{public}dms state=%{public}s', timeoutMs, av.state);
        reject(new Error('avplayer-prepare-timeout'));
      }, timeoutMs);
      av.prepare().then(() => {
        clearTimeout(timer);
        resolve();
      }).catch((e: Object) => {
        clearTimeout(timer);
        reject(e);
      });
    });
  }
}

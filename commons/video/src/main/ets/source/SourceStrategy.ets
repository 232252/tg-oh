/**
 * SourceStrategy — 流式数据源决策与兜底链 (R64 自 core/data/MediaPlayer.ets 重建)
 *
 * 迁移来源: commons/core/src/main/ets/data/MediaPlayer.ets
 * - probeMoovPosition (L904-944) — moov 位置探测 (红线 2: mdat 前 ≥10MB → 'back' 直走全量)
 * - prefetchTail / waitPrefixAtLeast (L946-1002) — dataSrc 链窗口调度 (头/尾预取+恢复全量)
 * - stagePrefixFile / cleanupStagedPath (L1004-1073) — readFilePart 前缀落盘 (staging)
 * - retryFullPlay (L1378-1401) / retryFromError / waitRefill (L1447-1526) — 流式失败兜底链
 *   (红线 4: 全量下载+自动起播) 与坑19 提前 EOF 续播 (fdSrc 锚定窗口消费完=缓冲)
 * - isEarlyEof (L1409-1418) / currentPositionMs (L1420-1434)
 *
 * 与门面的状态隔离: 需要门面私有字段/方法的路径经 StreamStrategyHost 回调注入
 * (门面以闭包捕获私有字段实现), 判定式与旧内联逐条一致; 纯函数 (不触门面状态)
 * 以 static 承载。门面 bindEvents 错误分支只负责判型 (isEarlyEof/currentPositionMs)
 * 与调用, 兜底链本身全部在本类。
 */
import { media } from '@kit.MediaKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { AppContext, AudioSession, FileRegistry, MediaStore } from '@tgoh/core';
import { PlayerState } from '../core/PlayerEvents';
import { PlayChainCtx, PlayerStateMachine } from '../core/PlayerStateMachine';

/**
 * 兜底链访问门面的回调面 (门面以闭包实现, 捕获私有字段, 不暴露公开成员):
 * - isPlayCurrent(gen): 播放链代数存活 (gen === playGen);
 * - get/setCurrentPath / get/setStagedPath: 链路径与 staging 文件登记;
 * - releaseInternal: 幂等释放当前播放器/fd/看门狗/锁屏播控;
 * - emitState / setCurrentContext: 状态与上下文广播 (含 lastErrorDetail 登记);
 * - play: 门面私有起播链 (全参, 语义同旧 this.play)。
 */
export interface StreamStrategyHost {
  isPlayCurrent: (gen: number) => boolean;
  getCurrentPath: () => string;
  setCurrentPath: (p: string) => void;
  getStagedPath: () => string;
  setStagedPath: (p: string) => void;
  releaseInternal: () => Promise<void>;
  emitState: (s: PlayerState, detail: string) => void;
  setCurrentContext: (msgId: number, dialogId: number) => void;
  play: (path: string, surfaceId: string, loop: boolean, muted: boolean, msgId: number, dialogId: number,
    fileId: number, streaming: boolean, stagedPath: string, dataSize: number, resumeMs: number) => Promise<boolean>;
}

export class SourceStrategy {
  private readonly host: StreamStrategyHost;

  constructor(host: StreamStrategyHost) {
    this.host = host;
  }

  // ================= 纯函数 (不触门面状态, static) =================

  /** R61 (设计文档 §5.2): mp4 moov 位置探测 — 读头部 64KB 解析盒结构:
   *  'front' = moov 在头部可见 (moov 在 mdat 前) — dataSrc 可解析, prepare 只需头部,
   *            无需尾部预取;
   *  'tail'  = mdat 在前且 <10MB — moov 在文件尾, 官方约束内 dataSrc 仍可解析,
   *            prepare 需尾部窗口预取 (见 prefetchTail);
   *  'back'  = mdat 在前且 ≥10MB (AVPlayer 官方约束: moov 前数据 ≥10MB 时解析必失败 →
   *            跳过 dataSrc 直接全量下载, 避免 prepare 挂 30s 看门狗);
   *  'unknown' = 非 mp4 (webm/音频等, 头无 moov/mdat) / 读取失败 / 头部窗口不足 —
   *            不进 dataSrc, 走 fdSrc 前缀链 (REFERENCE §4.2② webm 行)。
   *  mp4 盒: 8 字节头 (size:uint32 BE + type:4cc), size 含盒头自身; 大盒 (mdat) 超出
   *  头部窗口时以 4cc 判定后停止解析。 */
  static async probeMoovPosition(fileId: number): Promise<string> {
    try {
      const head = await MediaStore.getInstance().readFilePart(fileId, 0, 65536);
      if (head.length < 24) {
        return 'unknown';
      }
      let off: number = 0;
      while (off + 8 <= head.length) {
        const size = ((head[off] << 24) | (head[off + 1] << 16) | (head[off + 2] << 8) | head[off + 3]) >>> 0;
        const type = String.fromCharCode(head[off + 4], head[off + 5], head[off + 6], head[off + 7]);
        if (size < 8) {
          break;   // 非法盒: 停止解析
        }
        if (type === 'moov') {
          return 'front';   // moov 在头部可见 → dataSrc 可解析, prepare 只需头部
        }
        if (type === 'mdat') {
          // mdat 在前: 按官方约束判定 (moov 前数据 ≥10MB 解析必失败)
          return size >= 10 * 1024 * 1024 ? 'back' : 'tail';
        }
        if (size > 65536) {
          break;   // 超头部窗口的大盒 (mdat 已处理, 其余不可解)
        }
        off += size;
      }
      return 'unknown';
    } catch (e) {
      return 'unknown';
    }
  }

  /** R54 D1: dataSrc 链窗口调度 (头部/moov 预取 + 恢复全量):
   *  头部窗口 [0,HEAD) → (needTail 时) 尾部窗口 [size-TAIL,size) → 全量 [0,0) 续传 (填充中间段)。
   *  TDLib 新 downloadFile 请求替换旧请求 (tl:13789), 已下载字节保留 (FileManager
   *  续传语义), 尾部重复下载可接受。全部失败静默 — dataSrc 链自身有界等待
   *  与降级链兜底, 窗口调度只是加速。
   *  R56 M2: 尾部窗口按文件大小动态放大 (tailChunkOf) — 大视频 moov 头 >1MB 时
   *  固定 1MB 窗口 prepare 仍阻塞至全量, 边下边播失效。
   *  needTail=false (moov 在前, 见 probeMoovPosition 'front'): 跳过尾部窗口 —
   *  TDLib 按绝对偏移写盘, 尾部先行使局部文件 size 顶满而中段成洞 (回调读洞得零字节
   *  → 解码错 → 误降级全量), 且 prepare 本就不需要尾部; 保持从 0 连续增长,
   *  回调 statSync(fd).size 判据才准确。 */
  static async prefetchTail(fileId: number, size: number, needTail: boolean): Promise<void> {
    // 文档 §3.4: 任何下载都经过 FileRegistry.requestWindow (单窗口语义, 阶段G 收敛)。
    // owner 用稳定播放意图代数 (同一次播放的窗口可互相覆盖, 不误伤他人窗口)。
    // W8 档位: 播放窗口必须用最高档 p32 (FileRegistry 契约 "32=播放用", 与 ByteSource
    // PLAYBACK_PRIORITY=32 同档) — 单窗口语义下本窗口请求会覆盖 awaitStreamPrefix 在途的
    // p32 全量下载 (tl:13789), 若沿用旧 p1 (R8 翻转前最高档, 翻转后为最低档) 会把正在
    // 流式播放的下载压到头像 p2/预取 p4/显式 p16 之后 → 头/尾窗口就绪变慢, prepare 挂
    // 30s 看门狗 → 边下边播退化为先下完再播 (W8 提档目的落空)。
    const reg: FileRegistry = FileRegistry.get();
    const owner: string = 'playback:' + String(fileId);
    try {
      // 阶段1: 头部窗口 (limit 到量自动取消; 已下载前缀命中时立即完成)
      reg.requestWindow(fileId, 0, PlayerStateMachine.DATASRC_HEAD_CHUNK, 32, owner);
      await SourceStrategy.waitPrefixAtLeast(fileId, 0, PlayerStateMachine.DATASRC_HEAD_CHUNK,
        PlayerStateMachine.DATASRC_TAIL_TIMEOUT_MS);
      // 阶段2: 尾部窗口 (moov 预取; 仅 moov 在文件尾的文件需要 — needTail; 大视频按 tailChunk 放大)
      if (needTail) {
        const tailChunk: number = PlayerStateMachine.tailChunkOf(size);
        if (size > PlayerStateMachine.DATASRC_HEAD_CHUNK + tailChunk) {
          const tailStart: number = size - tailChunk;
          reg.requestWindow(fileId, tailStart, tailChunk, 32, owner);
          await SourceStrategy.waitPrefixAtLeast(fileId, tailStart, tailChunk,
            PlayerStateMachine.DATASRC_TAIL_TIMEOUT_MS);
        }
      }
    } catch (e) {
      // 窗口调度失败不影响 dataSrc 主链 (回调有界等待 + 降级链兜底)
      return;
    }
    // 阶段3: 恢复全量下载 (从已下载前缀续传填充中间段; 失败静默, 回调侧超时兜底)
    reg.requestWindow(fileId, 0, 0, 32, owner);
  }

  /** R54 D1: 轮询等待指定偏移处前缀达到阈值 (getFileDownloadedPrefixSize, 事件稀疏兜底)。
   *  返回 true=就绪 / false=超时 (调用方自行降级)。 */
  static async waitPrefixAtLeast(fileId: number, offset: number, need: number, timeoutMs: number): Promise<boolean> {
    const deadline: number = Date.now() + timeoutMs;
    while (Date.now() < deadline) {
      const p: number = await MediaStore.getInstance().getDownloadedPrefixSize(fileId, offset);
      if (p >= need) {
        return true;
      }
      await new Promise<void>((resolve: () => void): void => {
        setTimeout(resolve, 400);
      });
    }
    return false;
  }

  /**
   * FIX-07-9: readFilePart 前缀落盘 (staging) — 前缀就绪但无局部路径时的播放兜底:
   * 经 TDLib readFilePart 读取已下载前缀写入 cacheDir staging 文件 (td_api.tl:13827,
   * 前缀不足即读到读尽为止); 可读字节低于 STREAM_STAGE_MIN 拒绝 (防播放即 EOF 闪断),
   * 调用方走全量降级。staging 文件留存应用 cacheDir, 由系统缓存策略回收。
   */
  static async stagePrefixFile(fileId: number, prefixSize: number): Promise<string> {
    if (fileId <= 0) {
      return '';
    }
    let outPath = '';
    let outFd = -1;
    try {
      // R33 FIX-W1: getContext() → AppContext (EntryAbility 注入; 异常由 catch 返回 '' 降级)
      const ctx = AppContext.get();
      outPath = ctx.cacheDir + '/stream_' + fileId + '.pre';
      // 官方语义: openSync 打开/创建文件返回 File 对象 (fd 为文件句柄);
      // READ_WRITE|CREATE|TRUNC = 可读写/不存在则创建/打开即清空 (staging 重写语义)
      outFd = fs.openSync(outPath, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC).fd;
      const store = MediaStore.getInstance();
      // R53 F016 P3-1: prefixSize>0 时外层 min 已封顶, 内层三目仅 prefixSize<=0 分支
      // 生效 (回退 STREAM_STAGE_MAX) — 简化为单层 min
      const total = prefixSize > 0 ? Math.min(prefixSize, PlayerStateMachine.STREAM_STAGE_MAX)
        : PlayerStateMachine.STREAM_STAGE_MAX;
      let offset = 0;
      while (offset < total) {
        const part = await store.readFilePart(fileId, offset,
          Math.min(PlayerStateMachine.STREAM_STAGE_CHUNK, total - offset));
        if (part.length === 0) {
          break;   // 前缀已读尽 (竞态: 下载端无更多可用数据)
        }
        // 官方语义: writeSync(fd, buffer) 同步写入并返回写入字节数; 参数为
        // ArrayBuffer 视图切片 (readFilePart 解码后的 TDLib 前缀字节),
        // slice 保证只写当前段的有效范围
        fs.writeSync(outFd, part.buffer.slice(part.byteOffset, part.byteOffset + part.byteLength));
        offset += part.length;
      }
      fs.closeSync(outFd);
      outFd = -1;
      if (offset < PlayerStateMachine.STREAM_STAGE_MIN) {
        fs.unlinkSync(outPath);   // 官方语义: unlinkSync 同步删除文件 (staging 不足可播阈值时清残留)
        return '';
      }
      return outPath;
    } catch (e) {
      if (outFd >= 0) {
        try {
          fs.closeSync(outFd);
        } catch (e2) {
          // ignore
        }
      }
      // R52 P3: 半途失败 (readFilePart/writeSync 异常) 清理 TRUNC 创建的半截 staging 文件,
      // 防残留 cacheDir (cleanupStagedPath 幂等, 文件不存在/已回收静默)
      SourceStrategy.cleanupStagedPath(outPath);
      return '';
    }
  }

  /** R40 FIX-11-2: 删除流式 staging 文件 (stream_<fileId>.pre, 幂等, 不存在/已回收静默)。
   *  时机说明: 换链时在旧链播放器释放前 unlink 是安全的 — 旧链 AVPlayer 仍持有文件 fd,
   *  unlink 仅移除目录项, 已打开 fd 的数据不失效 (POSIX 语义), 播放器释放后文件才真正回收 */
  static cleanupStagedPath(p: string): void {
    if (p.length === 0) {
      return;
    }
    try {
      fs.unlinkSync(p);
    } catch (e) {
      // 文件已被系统缓存策略回收/不存在, 忽略
    }
  }

  /** 坑19: 提前 EOF 判定 (fdSrc 流式链) — 当前 fd 对应文件大小已超过本链 fdSrc 锚定
   *  大小 → 播放器已消费完锚定窗口 (REFERENCE §6.2 坑19 "fdSrc length 钉死当时文件大小,
   *  提前 EOF=缓冲"), 错误性质为"缓冲"而非解码失败; 文件未增长 (下载停滞/断网/全量
   *  真结尾) 判非 EOF, 走常规降级。dataSrc 链 (fdAnchorSize=0) 恒 false — 回调按
   *  fileSize 语义, 无提前 EOF。错误双信号 (stateChange/av.error) 由 ctx.retried 保证
   *  只判定一次, 调用方须在 releaseInternal 之前同步调用 (fd 仍有效)。 */
  static isEarlyEof(fd: number, anchorSize: number): boolean {
    if (anchorSize <= 0 || fd < 0) {
      return false;
    }
    try {
      return fs.statSync(fd).size > anchorSize;
    } catch (e) {
      return false;   // fd 失效 (文件被清理/回收): 不可恢复, 走常规降级
    }
  }

  /** 坑19: 当前播放位置 (ms) — error 后 AVPlayer.currentTime 可能不可读/归零,
   *  优先实时读取, 失败回退最后 timeUpdate 位置 (lastProgressMs, 0=从头) */
  static currentPositionMs(player: media.AVPlayer | undefined, lastProgressMs: number): number {
    if (player) {
      try {
        const t: number = player.currentTime;
        if (t > 0) {
          return t;
        }
      } catch (e) {
        // ignore: 回退 lastProgressMs
      }
    }
    return lastProgressMs;
  }

  /** 坑19: 提前 EOF 补水位 — 等待下载前缀达到「锚定大小 + 续播余量」: 新链 fdSrc
   *  重新锚定后至少能连续播满一个余量窗口 (STREAM_STAGE_MIN=256KB, 与 MediaStore
   *  STREAM_PREFIX_MIN 同值, 契约"前缀 256KB 即播"下限)。只认 downloaded_prefix_size
   *  (REFERENCE §4.1 铁律3: 连续前缀, downloaded_size 可能有洞)。
   *  事件驱动: 订阅 MediaStore.onPrefixWatermark — updateFile 事件通道, ≤5Hz 合并,
   *  下载完成立即冲刷; 订阅即查 (晚订时前缀已越过阈值立即排队通知); 一次一档,
   *  到达即移除。取代原 400ms 间隔 getDownloadedPrefixSize 轮询 (TDLib 查询循环,
   *  且响应滞后一个轮询周期 — 事件化后更快且零查询, 对齐 §6.2 坑22 事件化取向)。
   *  绝对截止 (坑28/REFERENCE §4.5): 下载停滞/断网无事件 → timeoutMs 超时返回 false,
   *  调用方等全量从头播。下载在途由 awaitStreamPrefix 已确保, 本方法只订水位不发起下载。
   *  退订: 成功/超时双路径必调返回的退订函数, 防 MediaStore 条目残留。 */
  static async waitRefill(fileId: number, anchorSize: number, timeoutMs: number): Promise<boolean> {
    if (fileId <= 0 || anchorSize <= 0) {
      return Promise.resolve(false);   // 参数非法: 立即落定 false (调用方等全量从头播)
    }
    const need: number = anchorSize + PlayerStateMachine.STREAM_STAGE_MIN;
    return new Promise<boolean>((resolve: (v: boolean) => void) => {
      let done: boolean = false;
      let timer: number = -1;
      // 回调参数仅信息性 (MediaStore 保证到达即 ≥ need, 见 onPrefixWatermark 语义)
      const off: () => void = MediaStore.getInstance().onPrefixWatermark(fileId, need, (): void => {
        if (done) {
          return;   // 已按先到事件/超时落定
        }
        done = true;
        if (timer >= 0) {
          clearTimeout(timer);
        }
        off();   // 幂等退订 (成功路径 MediaStore 已移除条目, 兜底防重)
        resolve(true);
      });
      timer = setTimeout(() => {
        if (done) {
          return;
        }
        done = true;
        off();   // 超时退订 (下载停滞/断网/任务被取消; MediaStore 侧亦会清理, 双保险)
        resolve(false);
      }, timeoutMs);
    });
  }

  // ================= 兜底链 (经 host 访问门面状态) =================

  /**
   * FIX-07-9: 流式链降级 — 等全量下载后以完整文件重播 (新链, streaming=false, 失败由新链
   * 自身走常规错误路径, 不递归)。返回 true=状态已由本链/新链接管 (调用方无需再 emit);
   * false=全量不可得 (未起播、未报错, 调用方走原错误路径)。
   * 代数守卫: 等待下载期间被新链/stop 取代 → 返回 true (新链负责自身状态)。
   */
  async retryFullPlay(fileId: number, surfaceId: string, loop: boolean, muted: boolean, msgId: number, dialogId: number, oldGen: number): Promise<boolean> {
    let path = '';
    try {
      // 与 awaitStreamPrefix 发起的在途下载同一承诺 (去重), 完成即返回全量路径。
      // W8: 显式等待档 p16 — 与查看器降级 p16 对齐; 去重只升不降, 与在途 p32 合并时有效档位保持
      path = await MediaStore.getInstance().download(fileId, 16);
    } catch (e) {
      path = '';
    }
    if (!this.host.isPlayCurrent(oldGen)) {
      return true;   // 已被新链/stop 取代: 状态由新链负责
    }
    if (path.length === 0) {
      return false;   // 全量不可得: 由调用方走错误路径
    }
    await this.host.play(path, surfaceId, loop, muted, msgId, dialogId, 0, false, '', 0, 0);
    return true;   // 新链已启动 (成败均由新链 emit, 防双 Error)
  }

  /**
   * FIX-07-9: 播放中错误 (流式链: EOF/解码中断/前缀不足) — 释放本链播放器后:
   * 坑19 提前 EOF (fdSrc 锚定窗口消费完, 文件仍在增长) 先补水位, 前缀补足后以新链
   * reset/prepare 续播 (seek 回续播位置, 保留播放进度); 非 EOF 或补水位超时/续播
   * 起播失败 → 降级等全量重播 (retryFullPlay); 期间 UI 保持 Loading (缓冲转圈);
   * 降级失败 emit 明确错误态 (防无限转圈)。
   */
  async retryFromError(av: media.AVPlayer, ctx: PlayChainCtx): Promise<void> {
    await this.host.releaseInternal();   // 释放当前播放器/fd/看门狗/锁屏播控 (幂等)
    if (!this.host.isPlayCurrent(ctx.gen)) {
      return;   // 期间已被新链/stop 取代: 新链负责状态
    }
    // R40 FIX-11-2: 播放中失败 (EOF/解码中断/前缀不足) → staging 文件已无用
    // (降级等全量), 删除防残留 (gen 匹配 = stagedPath 未被新链抢登记, 安全)
    SourceStrategy.cleanupStagedPath(this.host.getStagedPath());
    this.host.setStagedPath('');
    this.host.emitState(PlayerState.Loading, 'stream-prefix-fallback');
    // 坑19: 提前 EOF 续播 — 补水位 (下载前缀 ≥ 锚定大小+续播余量) 后以新链重播同一
    // 局部路径并 seek 回续播位置 (fdSrc 重新锚定到增长后的文件, 播完续播窗口再 EOF 时
    // 新链同样判定续播, 直至全量); 水位超时 (下载停滞/断网) / 续播起播失败 → 等全量
    if (ctx.resumeMs > 0) {
      const topped: boolean = await SourceStrategy.waitRefill(ctx.fileId, ctx.fdAnchorSize,
        PlayerStateMachine.EOF_REFILL_TIMEOUT_MS);
      if (!this.host.isPlayCurrent(ctx.gen)) {
        return;   // 补水位期间被新链/stop 取代: 新链负责状态
      }
      if (topped && this.host.getCurrentPath().length > 0) {
        const resumed: boolean = await this.host.play(this.host.getCurrentPath(), ctx.surfaceId, ctx.loop,
          ctx.muted, ctx.msgId, ctx.dialogId, ctx.fileId, true, '', 0, ctx.resumeMs);
        if (resumed) {
          return;   // 续播成功: 状态由新链 emit
        }
        if (!this.host.isPlayCurrent(ctx.gen)) {
          return;   // 续播等待/起播期间被新链/stop 取代
        }
        // 续播起播失败 (局部路径被 TDLib 改名/解码失败): 恢复 Loading 防 Idle 闪烁
        // (play 对流式链起播失败 emit Idle), 再落等全量兜底
        this.host.emitState(PlayerState.Loading, 'stream-prefix-fallback');
      }
    }
    const ok = await this.retryFullPlay(ctx.fileId, ctx.surfaceId, ctx.loop, ctx.muted, ctx.msgId, ctx.dialogId, ctx.gen);
    if (ok) {
      return;
    }
    // 全量降级失败: 明确错误态 (与常规 error 路径同序: 先 emit 再清 currentPath)
    AudioSession.getInstance().deactivate().catch(() => {});
    this.host.emitState(PlayerState.Error, 'stream-prefix-unavailable');
    this.host.setCurrentPath('');
    this.host.setCurrentContext(0, 0);
  }
}

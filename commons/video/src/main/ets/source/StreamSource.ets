/**
 * StreamSource — dataSrc 流式回调工厂 (R64 自 core/data/MediaPlayer.ets 重建)
 *
 * 迁移来源: commons/core/src/main/ets/data/MediaPlayer.ets makeDataSrcCb (L829-902)。
 * AVPlayer.dataSrc (API 12+) 边播边缓存官方回调: 直读 TDLib 渐进写盘的部分文件。
 *
 * 红线 1 (R63-B2): 回调禁返回 0 (预算内持续等待); 忙等分片 30ms; 停滞容忍总时长
 * 3000ms (DATASRC_WAIT_TOTAL_MS, PlayerStateMachine 常量) — 逐字保留:
 * - 已就绪区间: 立即 fs.readSync 返回 (零等待);
 * - 未就绪区间: 有界忙等分片 (≤DATASRC_WAIT_SLICE_MS/次, statSync 探测增长),
 *   有数据即返回部分;
 * - 超时语义 (R54 F3): 按「连续无数据时长」判定 — lastDataAt 在每次成功返回数据时
 *   刷新, 仅当当前读点连续 DATASRC_WAIT_TOTAL_MS 无任何新字节才返回 -2;
 * - fd 失效 / 链已释放 → -2; pos ≥ fileSize → -1 (EOF)。
 *
 * 与门面的状态隔离: 代数守卫与 fd/streamFileId 读取经 DataSrcContext 回调注入
 * (门面以闭包捕获私有字段实现, 不暴露公开成员; 判定式与旧内联逐条一致)。
 */
import { fileIo as fs } from '@kit.CoreFileKit';
import { FileRegistry } from '@tgoh/core';
import { PlayerStateMachine } from '../core/PlayerStateMachine';

/**
 * dataSrc 回调运行期上下文 (由门面 MediaPlayer 以闭包实现, 捕获私有字段):
 * - isAlive(gen): 链代数存活 — 对应旧 `gen === playGen && fd >= 0 && fdGen === gen`;
 * - getFd(): 当前链 fd (回调全程单次打开, 无并发读者);
 * - getStreamFileId(): 当前链流式 fileId (0=非流式, 回调不触发)。
 * 注: 成员用函数类型属性声明 (arkts-no-untyped-obj-literals: 对象字面量须对应
 * 显式类/接口, 方法简写声明在字段初始化字面量场景不参与上下文定型, 见 R64 编译修复)。
 */
export interface DataSrcContext {
  isAlive: (gen: number) => boolean;
  getFd: () => number;
  getStreamFileId: () => number;
}

export class StreamSource {
  private constructor() {}   // 纯静态工厂, 禁止实例化

  /**
   * R54 D1: dataSrc 流式回调工厂 (AVPlayer.dataSrc, API 12+ 边播边缓存官方 API)。
   * 直读 TDLib 渐进写盘的部分文件 (fd 在播放链打开, 跨 TDLib 完成改名/清理存活)。
   * @param gen 本链播放代数 (门面 playGen)
   * @param size 文件总大小 (dataSrc 声明 fileSize)
   * @param ctx 状态访问上下文 (代数守卫 + fd + streamFileId)
   */
  static make(gen: number, size: number, ctx: DataSrcContext): (buffer: ArrayBuffer, length: number, pos?: number) => number {
    // 上次成功返回数据的时间戳 (R54 F3: 每次 got>0 刷新; 连续无数据超时判定基准)
    let lastDataAt: number = Date.now();
    return (buffer: ArrayBuffer, length: number, pos?: number): number => {
      // 代数守卫: 本链已被释放/取代 (fd 已关/换链) → 不可恢复
      if (!ctx.isAlive(gen)) {
        return -2;
      }
      const start: number = pos !== undefined && pos >= 0 ? pos : 0;
      if (start >= size) {
        return -1;   // EOF
      }
      const want: number = Math.min(length, size - start);
      const fd: number = ctx.getFd();
      let avail: number = -1;
      // R61 (设计文档 §6.3): 回调禁返回 0 — 官方契约仅定义「正数=填充长度 / -1=EOS /
      // -2=不可恢复错误」, 对 0 无定义 (SDK 可能按零填充/EOF 处理); 原实现在单片
      // (DATASRC_WAIT_SLICE_MS=30ms) 未等到数据时返回 0, 慢网下流式链断流被误判。
      // 改为在「连续无数据超时」总预算内持续忙等 (回调运行在播放器线程, 阻塞不卡 UI;
      // TDLib 下载线程独立写盘, 忙等可探测到增长): 有数据返回实际长度, 停滞超时 -2
      // (触发 retryFullPlay 降级全量), 绝不返回 0。
      const deadline: number = lastDataAt + PlayerStateMachine.DATASRC_WAIT_TOTAL_MS;
      while (avail < want) {
        try {
          // R6-9: 可用性判据优先走 FileRegistry 区间表 — 尾部窗口预取会使 TDLib 部分文件
          // size 直接顶满而中段有洞, statSync(fd).size 会把洞误判为已就绪 → 读零 → 解码错
          // → 误降级全量。区间表只认真实下载区间; 无条目 (staging 等场景) 回退 statSync。
          const sfid: number = ctx.getStreamFileId();
          const regEntry = sfid > 0
            ? FileRegistry.get().getEntry(sfid) : undefined;
          if (regEntry !== undefined && !regEntry.isDownloadingCompleted) {
            avail = FileRegistry.get().isReadable(sfid, start, want) ? want : -1;
          } else {
            avail = fs.statSync(fd).size - start;
          }
        } catch (e) {
          return -2;   // fd 失效 (文件被清理/回收): 不可恢复
        }
        if (avail >= want) {
          break;
        }
        if (Date.now() >= deadline) {
          break;   // 连续无数据超时 → 下方 -2
        }
        // 忙等分片: Date.now 微轮询 (无同步 sleep API; 下载线程独立写盘, 不依赖本线程)
        const t0: number = Date.now();
        while (Date.now() - t0 < PlayerStateMachine.DATASRC_WAIT_SLICE_MS) {
          // spin: 单片粒度探测 (DATASRC_WAIT_SLICE_MS, 与常量/注释一致)
        }
      }
      if (avail <= 0) {
        // 连续无数据超时 (下载停滞/断网/取消) → 不可恢复, 降级链兜底;
        // 慢网持续有数据 (lastDataAt 不断刷新, deadline 随之顺延) 不触发, 边下边播保持
        return -2;
      }
      const readLen: number = Math.min(want, avail);
      let got: number = 0;
      try {
        // 坑 (P2, 与 ByteSource.read 同款规避): SDK ReadOptions.offset 是
        // 「filePointer + offset」相对语义, 不是绝对位置 — fd 每链只 open 一次,
        // 指针随读前进, 第二次起的随机读 (播放器 seek/乱序回调) 必然错位
        // (读错字节喂解码器)。每次读前 lseek 绝对定位 (lseek 默认 SEEK_SET,
        // whence 省略, 与 ByteSource 同款); 本 fd 属当前链专用 (fdGen 守卫,
        // 无并发读者), lseek 无副作用。
        fs.lseek(fd, start);
        got = fs.readSync(fd, buffer, { length: readLen });
      } catch (e) {
        return -2;
      }
      if (got > 0) {
        lastDataAt = Date.now();   // 有数据返回: 刷新停滞计时 (R54 F3)
      }
      return got > 0 ? got : -2;
    };
  }
}

/**
 * AudioQueue — 音频播放队列 (R64 自 core/data/MediaPlayer.ets 重建)
 *
 * 迁移来源: commons/core/src/main/ets/data/MediaPlayer.ets FIX-36-1 播放队列段
 * (setQueue L375-403 / getQueueLength L405-412 / getQueueIndex L410-413 /
 * getRepeatMode/cycleRepeatMode L415-430 / playNext L432-443 / playPrev L445-470 /
 * nextQueueIndexAfterEnd L472-480 / playQueueItem L482-522)。
 * 语义逐条保留: 队列中心项一致性守卫、RepeatAll 回绕、RepeatOne 单曲、上一首
 * ">3s 重播本项"、意图代数 (intentGen) 防"迟到流式链压掉后点消息"。
 *
 * 与门面的状态隔离: 当前播放上下文/意图代数/播放器位置与起播入口经 AudioQueueHost
 * 回调注入 (门面以闭包捕获私有字段实现); 队列本身 (queue/queueIndex/repeatMode)
 * 完全由本类持有。
 */
import { MediaStore } from '@tgoh/core';
import { PlayQueueItem, RepeatMode } from '../core/PlayerEvents';

/**
 * 队列访问门面的回调面:
 * - getIntentGen(): 当前调用方意图代数 (R53 F016 P1-1);
 * - getCurrentMsgId/getCurrentDialogId: 当前播放上下文 (setQueue 中心守卫用);
 * - playerCurrentTime(): 当前播放位置 (ms; 无播放器/读取失败 → 0, playPrev 判定用);
 * - seek(ms): 门面 seek (playPrev ">3s 重播本项" 用);
 * - playAudioStreaming/playAudio: 门面公开流式/本地起播入口 (playQueueItem 用)。
 * 注: 成员用函数类型属性声明 (arkts-no-untyped-obj-literals, 见 StreamSource.DataSrcContext 注释)。
 */
export interface AudioQueueHost {
  getIntentGen: () => number;
  getCurrentMsgId: () => number;
  getCurrentDialogId: () => number;
  playerCurrentTime: () => number;
  seek: (ms: number) => void;
  playAudioStreaming: (fileId: number, minBytes: number, msgId: number, dialogId: number) => Promise<boolean>;
  playAudio: (path: string, msgId: number, dialogId: number) => Promise<boolean>;
}

export class AudioQueue {
  private readonly host: AudioQueueHost;
  /** FIX-36-1 播放队列 (语音/音乐连播; 由 TGPlayerBar 在新播放项起播时按会话内
   *  同类型消息构建, 空数组=清空; 元素见 PlayQueueItem) */
  private queue: PlayQueueItem[] = [];
  /** 当前播放项在队列中的下标 (-1=当前项不在队列, 如视频/GIF/跨会话播放 — prev/next 禁用) */
  private queueIndex: number = -1;
  /** 播放模式 (顺序=播完即止 / 列表循环=末位回绕 / 单曲循环=播完重播; TGPlayerBar
   *  循环/顺序按钮切换, 默认顺序) */
  private repeatMode: RepeatMode = RepeatMode.Sequential;

  constructor(host: AudioQueueHost) {
    this.host = host;
  }

  /** 设置当前播放队列 (TGPlayerBar 在新播放项起播后按会话内同类型连续消息构建;
   *  空数组=清空; index=当前播放项所在下标)。
   *  一致性守卫: 队列中心项必须与当前播放上下文一致, 否则拒绝 (防过期队列覆盖新播放) */
  setQueue(items: PlayQueueItem[], index: number): void {
    if (items.length === 0) {
      this.queue = [];
      this.queueIndex = -1;
      return;
    }
    if (index < 0 || index >= items.length) {
      // 调用方未给中心下标 → 按当前播放上下文在队列内定位
      index = -1;
      if (this.host.getCurrentMsgId() > 0) {
        for (let i = 0; i < items.length; i++) {
          if (items[i].msgId === this.host.getCurrentMsgId()
            && items[i].dialogId === this.host.getCurrentDialogId()) {
            index = i;
            break;
          }
        }
      }
    }
    if (index < 0 || index >= items.length) return;   // 队列内无当前项: 拒绝
    const center = items[index];
    if (center.msgId !== this.host.getCurrentMsgId()
      || center.dialogId !== this.host.getCurrentDialogId()) return;
    this.queue = items;
    this.queueIndex = index;
  }

  /** 队列长度 (0=无队列; TGPlayerBar 上一首/下一首可用性依据) */
  getQueueLength(): number {
    return this.queue.length;
  }

  /** 当前播放项在队列中的下标 (-1=当前项不在队列, 上一首/下一首禁用) */
  getQueueIndex(): number {
    return this.queueIndex;
  }

  /** 当前循环模式 (TGPlayerBar 循环按钮态) */
  getRepeatMode(): RepeatMode {
    return this.repeatMode;
  }

  /** 循环模式切换 (TGPlayerBar 循环按钮): 顺序 → 列表循环 → 单曲循环 → 顺序 */
  cycleRepeatMode(): RepeatMode {
    if (this.repeatMode === RepeatMode.Sequential) {
      this.repeatMode = RepeatMode.RepeatAll;
    } else if (this.repeatMode === RepeatMode.RepeatAll) {
      this.repeatMode = RepeatMode.RepeatOne;
    } else {
      this.repeatMode = RepeatMode.Sequential;
    }
    return this.repeatMode;
  }

  /** 下一首 (TGPlayerBar 按钮): 队列内前进; 队尾时仅 RepeatAll 回绕首项, 否则无操作。
   *  返回是否发起切换 */
  playNext(): boolean {
    if (this.queue.length === 0 || this.queueIndex < 0) return false;
    let n = this.queueIndex + 1;
    if (n >= this.queue.length) {
      if (this.repeatMode !== RepeatMode.RepeatAll) return false;
      n = 0;
    }
    this.playQueueItem(n).catch(() => {});
    return true;
  }

  /** 上一首 (tdesktop 语义: 播放超过 3s 先重播本项; 否则队列内回退, 队首时仅
   *  RepeatAll 回绕末项)。返回是否发起切换 */
  playPrev(): boolean {
    if (this.queue.length === 0 || this.queueIndex < 0) return false;
    const cur = this.host.playerCurrentTime();
    if (cur > 3000) {
      this.host.seek(0);
      return true;
    }
    let p = this.queueIndex - 1;
    if (p < 0) {
      if (this.repeatMode !== RepeatMode.RepeatAll) return false;
      p = this.queue.length - 1;
    }
    this.playQueueItem(p).catch(() => {});
    return true;
  }

  /** 播完后的下一项下标 (-1=无下一项; RepeatAll 末位回绕首项; RepeatOne 返回当前项,
   *  由 completed 分支先行处理 seek(0)+play, 本方法兜底) */
  private nextQueueIndexAfterEnd(): number {
    if (this.queue.length === 0 || this.queueIndex < 0) return -1;
    if (this.repeatMode === RepeatMode.RepeatOne) return this.queueIndex;
    const n = this.queueIndex + 1;
    if (n < this.queue.length) return n;
    return this.repeatMode === RepeatMode.RepeatAll ? 0 : -1;
  }

  /** 播放队列第 index 项 (自动连播/上一首/下一首共用): 未下载先经 MediaStore 下载
   *  (已完成缓存命中直接返回本地路径), 起播前先定队列位置, 再走 playAudio 带消息
   *  上下文 (供气泡/播放条按上下文联动)。
   *  FIX-07-9: 优先流式前缀播放 (边下边播, playAudioStreaming), 失败 (前缀不可得/
   *  超时/不可播) 自动降级现有"等全量"语义 — 语音/音乐连播不再等整段下完才起播 */
  async playQueueItem(index: number): Promise<boolean> {
    if (index < 0 || index >= this.queue.length) return false;
    const item = this.queue[index];
    // R53 F016 P1-1: 意图代数快照 — playAudioStreaming 入口将 +1; 流式等待期间用户
    // 新操作 (点其他消息播放/停止) 会再次 +1 → 凭代数判定"被取代则放弃兜底"
    const intent0 = this.host.getIntentGen();
    if (item.tdFileId > 0) {
      this.queueIndex = index;
      const ok = await this.host.playAudioStreaming(item.tdFileId, 0, item.msgId, item.dialogId);
      if (ok) {
        return true;
      }
      if (this.host.getIntentGen() !== intent0 + 1) {
        // 流式等待期间被更新意图取代: 放弃兜底, 防连播旧项压掉用户新操作
        return false;
      }
    }
    let path = '';
    if (item.tdFileId > 0) {
      try {
        // W8: 显式等待档 p16 (R8 翻转后数字大=高优先; 与 MediaViewer 降级 p16 对齐,
        // 流式起播 p32 不变 — 去重只升不降, p16 请求不会压低在途 p32)
        path = await MediaStore.getInstance().download(item.tdFileId, 16);
      } catch (e) {
        path = '';
      }
    }
    if (path.length === 0) return false;
    if (this.host.getIntentGen() !== intent0 + 1) {
      // 流式等待/下载期间被更新意图取代: 放弃兜底起播 (tdFileId<=0 时 path 必为空,
      // 上面已返回, 不会误判)
      return false;
    }
    this.queueIndex = index;
    return this.host.playAudio(path, item.msgId, item.dialogId);
  }

  // ===== 门面 bindEvents/play 协作面 (语义同旧内联) =====

  /** 队列中心项是否与当前播放上下文一致 (completed 分支自动连播守卫;
   *  含队列非空/下标有效前置 — 对应旧 `queue.length > 0 && queueIndex >= 0` 双条件) */
  centerMatches(msgId: number, dialogId: number): boolean {
    if (this.queue.length === 0 || this.queueIndex < 0) {
      return false;
    }
    const center = this.queue[this.queueIndex];
    return center.msgId === msgId && center.dialogId === dialogId;
  }

  /** 是否单曲循环 (completed 分支先行 seek(0)+play 判定) */
  isRepeatOne(): boolean {
    return this.repeatMode === RepeatMode.RepeatOne;
  }

  /** 播完后的下一项下标 (completed 分支自动连播; -1=无下一项) */
  nextIndexAfterEnd(): number {
    return this.nextQueueIndexAfterEnd();
  }

  /** 新播放项与队列中心不一致 (且上下文已知) → 作废队列, 防跨消息/跨会话串播
   *  (语音气泡起播即传 msgId/dialogId, 重播同一条时上下文一致不清队列) */
  invalidateIfMismatch(msgId: number, dialogId: number): void {
    if (msgId > 0 && this.queue.length > 0 && this.queueIndex >= 0) {
      const center = this.queue[this.queueIndex];
      if (center.msgId !== msgId || center.dialogId !== dialogId) {
        this.queue = [];
        this.queueIndex = -1;
      }
    }
  }
}

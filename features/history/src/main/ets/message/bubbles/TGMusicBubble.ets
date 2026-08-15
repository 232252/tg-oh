// R64-2a: 自 ui/panels/TGMusicBubble.ets 迁入 (纯移动)
import { TGMessage, MessageType, createDefaultMessage, rs } from '@tgoh/core';
import { MediaStore } from '@tgoh/core';
import { MediaPlayer, PlayerState, PlayerProgressListener, PlayerStateListener } from '@tgoh/video'; // R64-V3: 播放器迁 @tgoh/video
import { formatDuration, formatPlayed, formatPosMs } from '@tgoh/utils';
import { SYM_PAUSE, SYM_PLAY, SYM_FORWARD, SYM_TRASH, SYM_DOWNLOAD2, SYM_MUSIC_NOTE } from '@tgoh/uicomponents';
import { toFileUri } from '@tgoh/utils';
import { deviceInfo } from '@kit.BasicServicesKit';

/**
 * 已听标记: 本地会话级播放历史 (G02 PC_08 A6 — TDLib messageAudio 无 is_listened 字段,
 * tl:5120 的 is_listened 仅属 messageVoiceNote; 上报侧需 openMessageContent tl:13035, 待 network/ 放开)。
 * 以 tdFileId 为 key, 文件级作用域跨 @Reusable 实例共享, 进程生命周期内有效 (重启后重置)。
 */
const listenedAudioIds: Set<number> = new Set<number>();

/**
 * 音频文件消息气泡 (封面缩略图/默认音符底 + 播放/暂停圆钮 + 标题/歌手 + 简易进度条 + 时间)。
 * 从 MediaBubble 音频分支抽出: 无波形/无倍速, 简易进度条支持点击/拖动 seek。
 * 封面/标题/歌手读 msg.mediaThumbPath/mediaTitle/mediaArtist (M12; 模型层已加字段,
 * 无封面时渐变底 + 音符图标占位, 无标题回退文件名)。
 * 播放态归属/播放器订阅/复用守卫同 TGVoiceBubble:
 * - 仅"正在播放的路径 == 本消息路径"时才显示播放态 (修多音频气泡同屏进度互串)
 * - 先流式前缀播放 (playAudioStreaming, 边下边播) 再降级"先下载到本地再播放" (R49 F13);
 *   loadSeq 守卫防旧下载回调覆写新消息状态
 * - 多选模式: 播放/seek 全部让位给行级 onClick 切换选中
 * props: msg (音频文件消息) / selectMode (多选模式) / onForward/onDelete/onSaveAs (右键菜单动作上抛)。
 * 右键菜单: 删除/转发/另存为 (PC_08; 动作经回调上抛由父级接线, 同 SharedVoiceList/SharedMediaGrid 模式)。
 * 与行级右键菜单互斥声明 (R53 30-4 P2, 对齐 TGCallBubble 先例): 行级统一菜单 MessageRowContextMenu
 * 无『另存为』动作, 故本气泡保留气泡级右键菜单 — 按 ArkUI 就近命中规则, 气泡区域右键仅弹本菜单
 * (删除/转发/另存为), 行内其余区域右键仍弹行级完整菜单 (复制/回复/引用/多选等), 两者互斥不双弹;
 * 若行级菜单将来补『另存为』/对 Audio 排除, 本气泡绑定需随之移除 (见 status-F058.md)。
 */
@ComponentV2
@ReusableV2
export struct TGMusicBubble {

  @Param msg: TGMessage = createDefaultMessage(0, '', false);
  @Param selectMode: boolean = false;
  /** 右键菜单「转发」(父组件: 拉起 ForwardPanel 浮层; 动作上抛, 同 SharedVoiceList/SharedMediaGrid 模式) */
  @Param onForward: () => void = () => {};
  /** 右键菜单「删除」(父组件: 撤回/仅本端确认对话框 + 列表刷新) */
  @Param onDelete: () => void = () => {};
  /** 右键菜单「另存为」(父组件: MediaStore 下载 + FileSaver 保存, 同 TGFileBubble 保存链路) */
  @Param onSaveAs: () => void = () => {};
  /** 音频本地路径 ('' = 未下载, 首次播放前先下载) */
  @Local mediaPath: string = '';
  /** 音乐标题 (msg.mediaTitle, M12; 空=未解析出, 显示回退文件名) */
  @Local mediaTitle: string = '';
  /** 音乐歌手 (msg.mediaArtist, M12; 空=无歌手信息, 不显示歌手行) */
  @Local mediaArtist: string = '';
  /** 音乐封面缩略图本地路径 (msg.mediaThumbPath, M12; 空=无封面, 渐变底+音符图标占位) */
  @Local mediaThumbPath: string = '';
  /** 下载中 (不展示, 与 MediaBubble 一致仅作状态位) */
  @Local loading: boolean = false;
  /** 本气泡是否处于播放态 (多气泡同步: 仅播放目标气泡为 true) */
  @Local audioPlaying: boolean = false;
  @Local audioPos: number = 0;
  @Local audioDur: number = 0;
  /** 拖动 seek 中 (进度条以手指位置为准, 播放进度回调暂停覆写) */
  @Local seeking: boolean = false;
  /** 进度条实际宽度 (onAreaChange 记录, 点击 seek 比例换算用) */
  @Local seekBarWidth: number = 0;
  /** 本消息是否已本地播放过 (已听 → 时间右侧蓝点, tdesktop 已听标记样式) */
  @Local listened: boolean = false;
  /** 复用过期守卫, 防止旧下载回调覆写新消息状态 */
  private loadSeq: number = 0;
  private progCb: PlayerProgressListener = (pos: number, dur: number) => {
    // 仅当本气泡是播放目标时更新 (修多音频气泡同屏进度互串);
    // R49 F13: 流式播放中 currentPath 为部分下载路径 (本气泡未知), 按消息上下文联动
    const mp = MediaPlayer.getInstance();
    if (!this.isPlayTarget(mp)) return;
    if (this.seeking) return;   // 拖动 seek 中: 进度以手指位置为准, 播放回调不覆写
    this.audioPos = pos;
    this.audioDur = dur;
    this.markListened();   // 播放过即记为已听 (本地历史, 蓝点显示依据)
  };
  private stateCb: PlayerStateListener = (state: PlayerState) => {
    // 多气泡同步: 只有"正在播放的路径 == 本消息路径"时才显示播放态;
    // R49 F13: 流式播放 (currentPath=部分下载路径, 本气泡未知) 以消息上下文判定 (isPlayTarget)
    const mp = MediaPlayer.getInstance();
    const isMine: boolean = this.isPlayTarget(mp);
    if (state === PlayerState.Idle) {
      // 播放器被外部 stop (锁屏停止/他处 stop) → 清本气泡播放态
      // (修: 停播后按钮卡播放中的死锁)
      this.audioPlaying = false;
      return;
    }
    if (state === PlayerState.Playing) {
      this.audioPlaying = isMine;
    } else if (state === PlayerState.Paused) {
      if (isMine) this.audioPlaying = false;
    } else if (state === PlayerState.Loading) {
      // 音频 Loading 极短暂不展示
    } else if (state === PlayerState.Ended || state === PlayerState.Error) {
      // 仅清本气泡播放态 (其他气泡的 Ended/Error 不干扰本气泡显示)
      if (isMine) this.audioPlaying = false;
      if (isMine && state === PlayerState.Error && this.isOpusUnsupported()) {
        // OGG/Opus: 真机 API 23+ 支持, API 22 及以下 AVPlayer 不识别 → 明确提示
        // 08-8 (R11) 降级: 音乐气泡走行级菜单"打开"(FileSaver.openWithSystem 分流),
        // 此处仅强化文案; AVTranscoder 转码不可行决策见 report-R11-08-8.md
        this.getUIContext().getPromptAction().showToast({ message: rs('music_opus_unsupported', '当前设备不支持 Opus 播放，可右键菜单用系统播放器打开') });
      }
    }
  };

  aboutToAppear(): void {
    this.refreshForMsg();
  }

  /** 复用钩子: 父行 MessageRow @Reusable 复用时 aboutToAppear 不再触发,
   *  必须在此重置全部 @State 并按新 msg 重新加载, 否则播放器/进度状态串数据 */
  aboutToReuse(): void {
    this.refreshForMsg();
  }

  /** 入缓存池时退订播放器 (池化实例不再收进度/状态回调) */
  aboutToRecycle(): void {
    this.unsubscribePlayer();
  }

  /** 组件销毁: 退订播放器 (防复用池泄漏) */
  aboutToDisappear(): void {
    this.unsubscribePlayer();
  }

  /** 按当前 msg 重置全部交互态并重新订阅播放器 (aboutToAppear/aboutToReuse 共用) */
  private refreshForMsg(): void {
    this.loadSeq++;
    this.mediaPath = '';
    this.loading = false;
    this.audioPlaying = false;
    this.audioPos = 0;
    this.audioDur = 0;
    this.seeking = false;
    this.seekBarWidth = 0;
    // 封面/标题/歌手 (M12): 复用换消息时必须按新 msg 重读
    this.mediaTitle = this.msg.mediaTitle;
    this.mediaArtist = this.msg.mediaArtist;
    this.mediaThumbPath = this.msg.mediaThumbPath;
    // 已听蓝点: 按 tdFileId 查询本地播放历史 (会话级)
    const fid = this.msg.mediaFileRef?.tdFileId ?? 0;
    this.listened = fid > 0 && listenedAudioIds.has(fid);
    // 先退订再订阅, 防重复
    this.unsubscribePlayer();
    MediaPlayer.getInstance().onProgress(this.progCb);
    MediaPlayer.getInstance().onStateChange(this.stateCb);
  }

  private unsubscribePlayer(): void {
    MediaPlayer.getInstance().removeProgressListener(this.progCb);
    MediaPlayer.getInstance().removeStateListener(this.stateCb);
  }

  /** 播放过即标记已听 (本地播放历史, 文件级 Set 跨复用实例共享) */
  private markListened(): void {
    const fid = this.msg.mediaFileRef?.tdFileId ?? 0;
    if (fid > 0 && !this.listened) {
      listenedAudioIds.add(fid);
      this.listened = true;
    }
  }

  /** R49 F13: 播放目标判定 — 路径匹配 (全量下载后 currentPath=本消息文件) 或消息上下文匹配
   *  (流式播放中 currentPath=部分下载路径/本气泡未知, 以播放器当前上下文 msgId/dialogId
   *  联动播放态/进度/seek; 对齐 TGVoiceBubble.isPlayTarget 模式) */
  private isPlayTarget(mp: MediaPlayer): boolean {
    if (this.mediaPath.length > 0 && mp.getCurrentPath() === this.mediaPath) return true;
    return this.msg.id > 0 && this.msg.dialogId !== 0   // 群/频道 dialogId 为负, 仅 0 视为未打开会话
      && mp.getCurrentMsgId() === this.msg.id && mp.getCurrentDialogId() === this.msg.dialogId;
  }

  /** 音频文件: 播放/暂停切换 (未下载先试流式前缀播放, 降级先下载再播放) */
  private async toggleAudio(): Promise<void> {
    if (this.selectMode) return;   // 多选模式: 播放/暂停让位给切换选中
    const mp = MediaPlayer.getInstance();
    if (this.audioPlaying) {
      mp.pause();
      this.audioPlaying = false;
      return;
    }
    if (mp.getState() === PlayerState.Paused && this.isPlayTarget(mp)) {
      // 仅当暂停的正是本消息的音频时才 resume; 否则视为点击新消息 → 走正常播放分支
      // (修: 暂停另一条音频后点本音频, 旧 player 被错误恢复的错播)
      // R49 F13: isPlayTarget 含消息上下文匹配 — 流式播放 (mediaPath 未就绪) 暂停后
      // 点击同样走 resume, 不重起新链 (位置保留)
      mp.resume();
      this.audioPlaying = true;
      return;
    }
    const ref = this.msg.mediaFileRef;
    if (!ref) return;
    // R11-08-8: API 22 及以下 AVPlayer 不识别 OGG/Opus — 不发起注定失败的播放/流式前缀
    // 下载 (对齐 TGVoiceBubble 同款拦截), 直接提示; 行级菜单"打开"走系统播放器分流
    if (this.isOpusUnsupported()) {
      this.getUIContext().getPromptAction().showToast({ message: rs('music_opus_unsupported', '当前设备不支持 Opus 播放，可右键菜单用系统播放器打开') });
      return;
    }
    if (this.mediaPath.length === 0) {
      if (this.loading) return;   // 下载中防重入 (连点: 并发下载/重复播放)
      this.loading = true;
      const seq = this.loadSeq;   // 复用过期守卫
      // R54 F16: 意图代数快照 (同 TGVoiceBubble R53 F016 P1-1 范式) — playAudioStreaming
      // 入口将 +1; 流式等待/全量下载期间用户点了其他消息/停止会再次 +1 → 凭代数判定
      // "被更新意图取代", 跳过兜底全量播放 (防复活旧消息压掉用户当前播放/停止)
      const intent0 = mp.getIntentGen();
      try {
        // R49 F13 流式接线: 未下载先试流式前缀播放 (playAudioStreaming → awaitStreamPrefix,
        // 前缀就绪即起播, 内在确保全量下载在途 — 边下边播; 播放中失败自动降级等全量重播)
        let streamed = false;
        try {
          streamed = await mp.playAudioStreaming(ref.tdFileId, 0, this.msg.id, this.msg.dialogId);
        } catch (e) {
          streamed = false;   // 前缀不可得/异常: 降级全量下载
        }
        if (seq !== this.loadSeq) return;   // 复用过期: 旧链不覆写新消息状态
        if (streamed) {
          // 流式链已接管播放 (成功才置播放态, 同下方全量路径; 播放态由 stateCb 同步)
          this.loading = false;
          this.audioPlaying = true;
          this.markListened();   // 播放成功即记为已听 (蓝点显示依据)
          return;
        }
        if (mp.getIntentGen() !== intent0 + 1) {
          // R54 F16: 流式等待期间被更新意图取代 (用户点了其他消息/停止) →
          // 复位下载态并跳过兜底全量播放 (防复活旧消息压掉用户当前播放/停止)
          this.loading = false;
          return;
        }
        // 流式不可得 → 降级现有"等全量下载后播放" (流式已确保下载在途, 同一承诺去重)
        // L5: 用户显式点播音乐 → 显式等待档 p16 (与 MediaPlayer 连播兜底 W8/查看器降级 R3 同档;
        // R8 翻转后数字大=高优先, 不再落默认 p1 最低档排在头像 p2/预取 p4 之后)
        const p = await MediaStore.getInstance().download(ref.tdFileId, 16);
        if (seq !== this.loadSeq) return;   // 复用过期: 旧下载不覆写新消息状态
        if (mp.getIntentGen() !== intent0 + 1) {
          // R54 F16: 下载期间被更新意图取代 → 复位下载态并跳过兜底全量播放 (同上)
          this.loading = false;
          return;
        }
        this.loading = false;
        if (p.length === 0) {
          this.getUIContext().getPromptAction().showToast({ message: rs('audio_download_failed', '音频下载失败') });
          return;
        }
        this.mediaPath = p;
      } catch (e) {
        // seq 守卫: 复用后旧下载失败不再误弹新消息上下文的提示
        if (seq === this.loadSeq) {
          this.loading = false;
          this.getUIContext().getPromptAction().showToast({ message: rs('audio_download_failed', '音频下载失败') });
        }
        return;
      }
    }
    try {
      // FIX-36-1: 起播即带消息上下文 (msgId/dialogId) — 播放条/连播队列按上下文定位,
      // 亦供流式播放态上下文联动 (isPlayTarget)
      const ok = await mp.playAudio(this.mediaPath, this.msg.id, this.msg.dialogId);
      if (!ok) {
        // 失败或被新播放取代: 失败时 MediaPlayer 已 emit Error (stateCb 弹提示), 被取代则不弹
        const st = mp.getState();
        if (st === PlayerState.Error && !this.isOpusUnsupported()) {
          this.getUIContext().getPromptAction().showToast({ message: rs('play_failed', '播放失败') });
        }
        return;
      }
      // 成功接管播放才置播放态 (不依赖 getState: 快速连点下 getState 可能反映后继链)
      this.audioPlaying = true;
      this.markListened();   // 播放成功即记为已听 (蓝点显示依据)
    } catch (e) {
      // 播放失败 (文件损坏/权限): 不静默, 提示用户
      this.getUIContext().getPromptAction().showToast({ message: rs('play_failed', '播放失败') });
    }
  }

  /** 点击/拖动进度条 → 跳转播放位置 (tdesktop 音频条 seek; 拖动在抬起时执行)。
   *  未播放时先走播放逻辑 (下载+播放) 再 seek 到目标位置 (原: player 为空时 seek 是 no-op)。 */
  private async seekAudio(ratio: number): Promise<void> {
    // audioDur 为毫秒 (MediaPlayer 进度回调), mediaDuration 为秒 — 统一转毫秒再 seek
    const dur = this.audioDur > 0 ? this.audioDur : this.msg.mediaDuration * 1000;
    if (dur <= 0) return;
    const target = Math.max(0, Math.min(1, ratio)) * dur;
    this.audioPos = target;
    const mp = MediaPlayer.getInstance();
    // M11: 补 Ended 同路径分支 — 播完态点/拖进度条应"从该位置重播" (tdesktop 语义),
    // 原仅 Idle/路径不符走 toggleAudio, Ended+同路径直接 seek 停在结尾不生效
    if (mp.getState() === PlayerState.Idle || mp.getState() === PlayerState.Ended
      || !this.isPlayTarget(mp)) {
      await this.toggleAudio();
      // toggleAudio 下载失败会提前 return, 此时仍在 Idle, seek 无意义
      if (mp.getState() === PlayerState.Idle) return;
      // toggleAudio 异步窗口内若被新播放链取代 (currentPath 已指向其他文件): 不得把
      // 本消息的目标位置 seek 到他人正在播放的文件上 (R6 回归: 竞态错 seek;
      // R49 F13: 流式链以消息上下文判定, 同 isPlayTarget)
      if (!this.isPlayTarget(mp)) return;
    }
    mp.seek(target);
  }

  /** 总时长 (毫秒): audioDur (播放器回调) 优先, 否则 msg.mediaDuration (秒) 兜底 */
  private totalMs(): number {
    return this.audioDur > 0 ? this.audioDur : this.msg.mediaDuration * 1000;
  }

  /** 时间文本三态 (tdesktop, 同 TGVoiceWaveformBar): 播放中显示位置,
   *  暂停显示 已播/总时长 (formatPlayedText 语义), 结束/未播显示总时长 */
  private timeText(): string {
    if (this.audioPlaying) {
      return formatPosMs(this.audioPos);
    }
    const total = this.totalMs();
    if (this.audioPos > 0 && this.audioPos < total) {
      return formatPlayed(this.audioPos, total);
    }
    return total > 0 ? formatPosMs(total) : formatDuration(this.msg.mediaDuration);
  }

  /** 进度条触摸: 按下起拖/移动实时预览进度/抬起执行 seek (点击 = 按下+抬起, 同样生效)。
   *  拖动中不实时 seek 播放器 — 避免 Move 高频 seek 冲击 AVPlayer, 抬起时一次性 seek。 */
  private onSeekTouch(e: TouchEvent): void {
    if (this.selectMode) return;   // 多选模式: seek 让位给切换选中
    if (this.seekBarWidth <= 0) return;
    const ratio = Math.max(0, Math.min(1, this.touchX(e) / this.seekBarWidth));
    if (e.type === TouchType.Down) {
      this.seeking = true;
      this.updateDragPos(ratio);
    } else if (e.type === TouchType.Move) {
      if (this.seeking) this.updateDragPos(ratio);   // 拖动中实时预览进度
    } else if (e.type === TouchType.Up) {
      if (this.seeking) {
        this.seeking = false;
        this.seekAudio(ratio);
      }
    } else if (e.type === TouchType.Cancel) {
      this.seeking = false;   // 触摸被手势/系统打断: 仅取消拖动态, 不 seek
    }
  }

  /** 拖动触点 x (相对进度条左上角): 按下/移动取 touches[0], 抬起取 changedTouches[0] */
  private touchX(e: TouchEvent): number {
    if (e.touches.length > 0) return e.touches[0].x;
    if (e.changedTouches.length > 0) return e.changedTouches[0].x;
    return 0;   // 无触点 (异常事件): 回落 0 即起点
  }

  /** 拖动中: 仅更新本地进度显示 (实际 seek 在抬起时由 seekAudio 执行, 时长毫秒) */
  private updateDragPos(ratio: number): void {
    const dur = this.audioDur > 0 ? this.audioDur : this.msg.mediaDuration * 1000;
    if (dur <= 0) return;
    this.audioPos = Math.max(0, Math.min(1, ratio)) * dur;
  }

  /** OGG/Opus 音频: 真机 API 23+ 支持, API 22 及以下 AVPlayer 不识别 (播放 Error 时提示)。
   *  sdkApiVersion 为运行时 API 版本 — 官方建议用其做 API 判断而非编译常量
   *  (docs/pitfalls/kit-mediakit.md §2 陷阱1: ogg/Opus 仅 API 23+ 可播, ≤22 直接 error) */
  private isOpusUnsupported(): boolean {
    return (this.msg.mediaType === MessageType.Voice || this.msg.mediaType === MessageType.Audio)
      && this.msg.mediaMimeType.toLowerCase().indexOf('ogg') >= 0
      && deviceInfo.sdkApiVersion < 23;
  }

  /** 音乐气泡右键菜单: 删除/转发/另存为 (PC_08; 动作经回调上抛由父组件接线,
   *  同 SharedVoiceList/SharedMediaGrid 右键菜单模式; 多选模式动作让位给行 onClick 切换选中) */
  @Builder
  musicCtxMenu() {
    Menu() {
      MenuItem({ content: rs('delete', '删除'), startIcon: SYM_TRASH })
        .onClick(() => {
          if (this.selectMode) return;   // 多选模式: 删除让位给行 onClick 切换选中
          this.onDelete();
        })
      MenuItem({ content: rs('forward', '转发'), startIcon: SYM_FORWARD })
        .onClick(() => {
          if (this.selectMode) return;
          this.onForward();
        })
      MenuItem({ content: rs('file_save_as', '另存为'), startIcon: SYM_DOWNLOAD2 })
        .onClick(() => {
          if (this.selectMode) return;
          this.onSaveAs();
        })
    }
  }

  build() {
    Row() {
      // 封面缩略图 (M12: 读 msg.mediaThumbPath; 无封面 → 渐变底 + 音符图标占位, tdesktop 音乐气泡样式)
      Stack() {
        if (this.mediaThumbPath.length > 0) {
          Image(toFileUri(this.mediaThumbPath))
            .width(36)
            .height(36)
            // sourceSize: 官方语义 — 解码分辨率上限, 内存按解码尺寸计; 封面按显示 2x 解码
            .sourceSize({ width: 72, height: 72 })
            .objectFit(ImageFit.Cover)
            .borderRadius(6)
        } else {
          Stack() {
            SymbolGlyph(SYM_MUSIC_NOTE)
              .fontSize(15)
              .fontColor([Color.White])
          }
          .width(36)
          .height(36)
          .alignContent(Alignment.Center)
          .linearGradient({
            direction: GradientDirection.Bottom,
            colors: [['#5B8DEF', 0.0], ['#7C6FD0', 1.0]],
          })
          .borderRadius(6)
        }
      }
      .width(36)
      .height(36)
      .borderRadius(6)
      .margin({ right: 8 })
      // 播放/暂停圆钮 (同 TGVoiceBubble 样式, tdesktop 风格)
      Row() {
        SymbolGlyph(this.audioPlaying ? SYM_PAUSE : SYM_PLAY)
          .fontSize(16)
          .fontColor([Color.White])
      }
      .width(36)
      .height(36)
      .justifyContent(FlexAlign.Center)
      .backgroundColor(this.audioPlaying ? $r('app.color.pc_accent') : $r('app.color.pc_text_hint'))
      .borderRadius(18)
      .onClick(() => {
        this.toggleAudio();
      })
      .accessibilityText(this.audioPlaying ? rs('pause', '暂停') : rs('play', '播放'))
      Column() {
        // 标题行: 音乐标题优先, 无标题回退文件名 (均无时占位)
        Text(this.mediaTitle.length > 0 ? this.mediaTitle
          : (this.msg.mediaFileName.length > 0 ? this.msg.mediaFileName : rs('music_audio_file', '音频文件')))
          .fontSize(13)
          .fontColor($r('app.color.pc_text'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        // 歌手行 (M12: 无歌手信息不占位)
        if (this.mediaArtist.length > 0) {
          Text(this.mediaArtist)
            .fontSize(11)
            .fontColor($r('app.color.pc_text_hint'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        // 简易进度条 + 时间
        Row() {
          Stack() {
            Column()
              .width('100%')
              .height(3)
              .backgroundColor($r('app.color.pc_divider'))
              .borderRadius(2)
            Column()
              .width(this.totalMs() > 0 ? (this.audioPos / this.totalMs()) * 100 + '%' : '0%')
              .height(3)
              .backgroundColor($r('app.color.pc_accent'))
              .borderRadius(2)
          }
          // 进度条与右侧时间文本同处一行: 不能 width('100%') (会占满整行把时间/已听蓝点挤出
          // 气泡右缘), 改 layoutWeight(1) 占剩余宽度, 时间文本才落在行内右侧
          .layoutWeight(1)
          .height(3)
          // 记录实际宽度 + 触摸 seek (点击=按下+抬起, 拖动=按下+移动+抬起)
          .onAreaChange((_oldArea: Area, newArea: Area) => {
            this.seekBarWidth = newArea.width as number;
          })
          .onTouch((event: TouchEvent) => {
            this.onSeekTouch(event);
          })
          // 时间: 三态 (播放中位置 / 暂停 已播+总时长 / 结束及未播 总时长, tdesktop 行为)
          Text(this.timeText())
            .fontSize(11)
            .fontColor($r('app.color.pc_text_hint'))
            .margin({ left: 8 })
          // 已听蓝点 (tdesktop 已听标记样式, 本地播放历史驱动)
          if (this.listened) {
            Column()
              .width(6)
              .height(6)
              .borderRadius(3)
              .backgroundColor($r('app.color.pc_accent'))
              .margin({ left: 6 })
              .accessibilityText(rs('music_played', '已播放'))
          }
        }
        .width('100%')
        .margin({ top: 4 })
      }
      .layoutWeight(1)
      .margin({ left: 10 })
    }
    .width('100%')
    .padding({ top: 6, bottom: 6 })
    // 音乐消息右键菜单 (删除/转发/另存为, 动作经回调上抛; 行级统一菜单 MessageRow 无『另存为』动作,
    // 故气泡级菜单, 子级优先仅气泡区域触发; R6-09: ResponseType 非位标志, 位或不可用 — 链式两次单值绑定,
    // 先例 SharedMediaGrid:146-149; 触屏长按音乐气泡出本菜单, 行内其余区域仍走行级长按菜单)
    .bindContextMenu(this.musicCtxMenu, ResponseType.RightClick)
    .bindContextMenu(this.musicCtxMenu, ResponseType.LongPress)
  }
}

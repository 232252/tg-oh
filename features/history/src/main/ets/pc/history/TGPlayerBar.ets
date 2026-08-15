import { TGMessage, MessageType, rs } from '@tgoh/core';
import { History } from '@tgoh/core';
import { MediaStore } from '@tgoh/core';
import { MediaPlayer, PlayerState, PlayerStateListener, PlayerProgressListener, PlayerContextListener, PlayQueueItem, RepeatMode } from '@tgoh/video'; // R64-V3: 播放器迁 @tgoh/video
import { SYM_PLAY, SYM_PAUSE, SYM_XMARK, SYM_MIC, SYM_MUSIC_NOTE, SYM_FILM, SYM_REFRESH, SYM_CHEVRON_RIGHT, PCStatusBar } from '@tgoh/uicomponents';
import { formatPosMs } from '@tgoh/utils';

/**
 * M10 A7: 全局播放条 (消息列表底部迷你播放器, tdesktop mini player 语义)
 *
 * 职责: 展示当前播放项 (语音/音乐/视频) 的 播放/暂停、可拖动进度条 (seek)、关闭按钮;
 * 无播放项时整条隐藏, 有播放项时显示。
 * 底部安全区: 沉浸式全屏下播放条贴窗口底, 底垫 = 56vp 基础 + 底部系统 inset
 * (PCStatusBar.measure 底部测量: TYPE_SYSTEM 导航条与手势条取大, 缓存 + 旋转/分屏重测,
 * 测量失败保持 0 同现状)。
 *
 * FIX-36-1 播放列表 (域 36 唯一未清零 P1):
 * - 上一首/下一首/循环按钮: 队列 (同会话连续 语音(同发送者)/音乐) 内切换与循环模式
 *   (顺序/列表循环/单曲循环, 权威在 MediaPlayer); 无队列时上一首/下一首置灰
 * - 队列构建: refreshItem 解析当前消息后按连续同类型消息双向扩展 (ensureQueue),
 *   队列中心一致性由 MediaPlayer.setQueue 守卫; 播完自动连播由 MediaPlayer completed
 *   分支推进 (下一段未下载经 MediaStore 下载), 本组件随上下文/状态事件刷新
 * - 语音连播联动 (气泡侧): TGVoiceBubble 按播放上下文 (msgId/dialogId) 同步播放态,
 *   自动连播的下一段无需在气泡内下载即可显示进度/已听 (见 TGVoiceBubble.isPlayTarget)
 *
 * 数据流:
 * - 自订阅 MediaPlayer 状态/进度/上下文三路事件 (aboutToAppear 注册, aboutToDisappear 退订);
 * - 可见性 & 标题: 状态变更时按 currentPath 在 History 当前会话消息中解析出 TGMessage
 *   (路径 → mediaFileRef.tdFileId → MediaStore.getLocalPath 反查), 解析失败回落文件名;
 *   GIF 循环 (Video 类型 + stickerFormat='gif') 不占播放条 (tdesktop 语义, 自动播放不弹条);
 * - 消息上下文回写: 解析出消息后经 MediaPlayer.setCurrentContext(msgId, dialogId) 回写,
 *   供播放器上下文状态与后续批次 (A6a 自动播放/跳转) 消费;
 * - 播完 (Ended) 保持显示: 音频可经 playAudio 重播, 视频重播需 surface 由气泡/查看器负责。
 *
 * 挂载: HistoryPanel.renderMessageStack 底部 (compact 与 PC 分栏共用单点, 见 HistoryPanel)。
 */
@ComponentV2
export struct TGPlayerBar {
  /** 是否有播放项 (currentPath 非空且非 GIF 循环; 驱动整条显隐) */
  @Local visible: boolean = false;
  /** 当前播放器状态 (驱动播放/暂停图标) */
  @Local playerState: PlayerState = PlayerState.Idle;
  /** 当前播放项标题 (消息解析: 语音/音乐标题/视频文件名; 未解析回落文件 base 名) */
  @Local title: string = '';
  /** 当前播放项类型图标 (语音/音乐/视频) */
  @Local typeIcon: Resource = SYM_MUSIC_NOTE;
  /** 播放位置 (ms, MediaPlayer 进度回调; 拖动期间冻结, 显示 dragPos) */
  @Local posMs: number = 0;
  /** 总时长 (ms; 0=未知) */
  @Local durMs: number = 0;
  /** 拖动中的滑块位置 (ms; 松手/点击才 seek) */
  @Local dragPos: number = 0;
  /** 拖动中标记: 进度回调不覆写滑块位置 */
  @Local dragging: boolean = false;
  @Local closeHover: boolean = false;
  @Local prevHover: boolean = false;
  @Local nextHover: boolean = false;
  @Local repeatHover: boolean = false;
  /** 当前播放路径 (最近一次刷新时的快照; 空=无播放项) */
  private currentPath: string = '';
  /** 当前播放项消息上下文 (MediaPlayer 回读/回写; 0=未知) */
  private curMsgId: number = 0;
  private curDialogId: number = 0;
  /** FIX-36-1: 当前循环模式 (MediaPlayer 权威, 按钮点击切换后本 State 同步) */
  @Local repeatMode: RepeatMode = RepeatMode.Sequential;
  /** FIX-36-1: 当前播放项是否在播放队列内 (驱动上一首/下一首可用性) */
  @Local hasQueue: boolean = false;
  /** FIX-36-1: 已构建队列的播放项上下文 (幂等守卫, 防同一播放项反复重建) */
  private lastQueuedMsgId: number = 0;
  private lastQueuedDialogId: number = 0;

  // ===== 底部安全区 (沉浸式全屏窗口: 播放条贴消息区底, 系统手势条/导航条会遮住底垫按钮区) =====
  /** 底部系统 inset (vp): PCStatusBar 底部测量 (TYPE_SYSTEM 导航条与手势条取大), 加到底垫 */
  @Local bottomInset: number = 0;
  /** PCStatusBar 重测通知回调引用 (旋转/分屏/折叠时刷新; aboutToDisappear 注销, 同引用去重) */
  private insetCb: (top: number, bottom: number) => void = (_top: number, bottom: number) => {
    this.bottomInset = bottom;
  };

  private stateCb: PlayerStateListener = (state: PlayerState) => {
    this.playerState = state;
    this.refreshItem();
  };

  private progCb: PlayerProgressListener = (pos: number, dur: number) => {
    // 拖动中不覆写滑块位置 (松手时按 dragPos seek, 避免进度回调与拖动打架)
    if (this.dragging) return;
    this.posMs = pos;
    if (dur > 0) {
      this.durMs = dur;
    }
  };

  private ctxCb: PlayerContextListener = (msgId: number, dialogId: number) => {
    // 上下文快照 (供重播回传; 渲染信息以路径解析为准, 无需 @State)
    this.curMsgId = msgId;
    this.curDialogId = dialogId;
    // (0,0) = 停止/播放失败清上下文: 此二者路径清空均在上下文清空前完成, 但 play 失败
    // catch 先 emitState(Error)(此刻 currentPath 未清 → 播放条已亮起) 后不再发状态事件 —
    // 补一次 refreshItem 防失败路径播放条残留卡死; stop 路径幂等 (路径已空, 重复隐藏无害)
    if (msgId === 0 && dialogId === 0) {
      this.refreshItem();
    }
  };

  aboutToAppear(): void {
    const mp = MediaPlayer.getInstance();
    mp.onStateChange(this.stateCb);
    mp.onProgress(this.progCb);
    mp.onCurrentContextChange(this.ctxCb);
    this.repeatMode = mp.getRepeatMode();   // 挂载时同步循环模式 (跨会话保留)
    // 挂载时已有播放项 (如会话切换前播放中) → 立即同步一次
    this.refreshItem();
    // 底部系统 inset 测量 (PCStatusBar 单例: 缓存 + avoidAreaChange 旋转/分屏重测, 失败保持 0)
    PCStatusBar.measure(this.getUIContext(), this.insetCb);
  }

  aboutToDisappear(): void {
    const mp = MediaPlayer.getInstance();
    mp.removeStateListener(this.stateCb);
    mp.removeProgressListener(this.progCb);
    mp.removeCurrentContextListener(this.ctxCb);
    // PCStatusBar 重测通知注销 (防组件销毁后闭包持实例泄漏, F21 范式)
    PCStatusBar.unregister(this.insetCb);
  }

  /** 按当前播放路径刷新可见性/标题/图标, 并回写消息上下文 (状态变更时调用) */
  private refreshItem(): void {
    const mp = MediaPlayer.getInstance();
    const path = mp.getCurrentPath();
    if (path.length === 0) {
      // 停止/播放失败 → 隐藏播放条
      this.currentPath = '';
      this.visible = false;
      this.hasQueue = false;
      this.lastQueuedMsgId = 0;
      this.lastQueuedDialogId = 0;
      return;
    }
    if (path !== this.currentPath) {
      // 新播放项: 重置进度 (等待新链首个 timeUpdate)
      this.currentPath = path;
      this.posMs = 0;
      this.durMs = 0;
      this.dragging = false;
    }
    const m = this.resolveMsg(path);
    if (m === undefined) {
      // 解析失败 (跨会话播放/消息不在当前窗口): 回落文件名展示。
      // R6-9: '/videos/' 路径启发对"流式播放"失效 (currentPath 是 TDLib 部分文件/staging
      // temp 路径, 不含 /videos/) → 播放条误弹盖住消息列表底部。改用播放器权威判定:
      // isVoiceCurrent (有无 surface) — 视频必有 surface → 不弹条, 只有音频弹条
      this.title = this.fileName(path);
      this.typeIcon = SYM_MUSIC_NOTE;
      this.visible = mp.getCurrentIsAudio();
      this.hasQueue = false;
      return;
    }
    if (m.stickerFormat === 'gif') {
      // GIF 循环自动播放不占全局播放条 (tdesktop 语义; GIF 以 Video 类型 + stickerFormat='gif' 标识)
      this.visible = false;
      return;
    }
    // R6-5: 普通视频/videonote 不占全局播放条 — tdesktop/安卓语义: 视频的控制与进度属于
    // 气泡小窗与全屏查看器; 全局条只服务语音/音乐连播 (弹条还会盖住小窗画面)
    if (m.mediaType === MessageType.Video) {
      this.visible = false;
      return;
    }
    this.title = this.titleFor(m, path);
    this.typeIcon = this.iconFor(m);
    this.visible = true;
    // 回写消息上下文 (MediaPlayer 状态 + 后续批次消费; 值未变时 setCurrentContext 静默)
    if (this.curMsgId !== m.id || this.curDialogId !== m.dialogId) {
      mp.setCurrentContext(m.id, m.dialogId);
    }
    // FIX-36-1: 语音/音乐 → 构建/保持播放队列 (上一首/下一首/循环/播完连播);
    // 其他类型 (视频/GIF) 无队列, 上一首/下一首禁用
    if (m.mediaType === MessageType.Voice || m.mediaType === MessageType.Audio) {
      this.ensureQueue(m);
    } else {
      this.hasQueue = false;
    }
  }

  /** FIX-36-1: 为新播放项构建播放队列 (幂等: 同一播放项只构建一次)。
   *  规则: 当前会话内 连续 的 语音 (限定同发送者 — 语音连播语义) / 音乐 (不限发送者)
   *  消息双向扩展为队列, 当前消息为队列中心; 队列中心一致性由 MediaPlayer.setQueue 守卫。 */
  private ensureQueue(m: TGMessage): void {
    if (this.lastQueuedMsgId === m.id && this.lastQueuedDialogId === m.dialogId) {
      // 同一播放项: 队列已构建 (自动连播推进后由 MediaPlayer 更新 queueIndex)
      this.hasQueue = MediaPlayer.getInstance().getQueueIndex() >= 0;
      return;
    }
    const msgs = History.getInstance().getMessages();
    const isVoice = m.mediaType === MessageType.Voice;
    const isQueueable = (x: TGMessage): boolean => {
      if (x.dialogId !== m.dialogId || x.mediaType !== m.mediaType) return false;
      if (isVoice && x.fromId !== m.fromId) return false;
      return true;
    };
    let center = -1;
    for (let i = 0; i < msgs.length; i++) {
      if (msgs[i].id === m.id && msgs[i].dialogId === m.dialogId) {
        center = i;
        break;
      }
    }
    if (center < 0) {
      this.hasQueue = false;
      return;
    }
    let lo = center;
    while (lo > 0 && isQueueable(msgs[lo - 1])) {
      lo--;
    }
    let hi = center;
    while (hi < msgs.length - 1 && isQueueable(msgs[hi + 1])) {
      hi++;
    }
    const items: PlayQueueItem[] = [];
    for (let i = lo; i <= hi; i++) {
      const fid = msgs[i].mediaFileRef?.tdFileId ?? 0;
      if (fid > 0) {
        items.push({ tdFileId: fid, msgId: msgs[i].id, dialogId: msgs[i].dialogId });
      }
    }
    let idx = -1;
    for (let i = 0; i < items.length; i++) {
      if (items[i].msgId === m.id && items[i].dialogId === m.dialogId) {
        idx = i;
        break;
      }
    }
    if (idx < 0) {
      this.hasQueue = false;
      return;
    }
    this.lastQueuedMsgId = m.id;
    this.lastQueuedDialogId = m.dialogId;
    MediaPlayer.getInstance().setQueue(items, idx);
    this.hasQueue = MediaPlayer.getInstance().getQueueIndex() >= 0;
  }

  /** 路径 → 当前会话消息 (mediaFileRef.tdFileId 的本地路径反查; 未命中返回 undefined) */
  private resolveMsg(path: string): TGMessage | undefined {
    const msgs = History.getInstance().getMessages();
    for (let i = 0; i < msgs.length; i++) {
      const m = msgs[i];
      const fid = m.mediaFileRef?.tdFileId ?? 0;
      if (fid > 0 && MediaStore.getInstance().getLocalPath(fid) === path) {
        return m;
      }
    }
    return undefined;
  }

  /** 播放项标题 (消息语义优先, 未解析回落文件 base 名) */
  private titleFor(m: TGMessage, path: string): string {
    if (m.mediaType === MessageType.Voice) {
      return rs('voice_message', '语音消息');
    }
    if (m.mediaType === MessageType.Audio) {
      if (m.mediaTitle.length > 0) return m.mediaTitle;
      if (m.mediaFileName.length > 0) return m.mediaFileName;
      return rs('shared_music_tab', '音乐');
    }
    if (m.mediaType === MessageType.Video) {
      return m.mediaFileName.length > 0 ? m.mediaFileName : rs('filter_video', '视频');
    }
    return this.fileName(path);
  }

  /** 播放项类型图标 (语音/音乐/视频; 未识别回落音乐) */
  private iconFor(m: TGMessage): Resource {
    if (m.mediaType === MessageType.Voice) return SYM_MIC;
    if (m.mediaType === MessageType.Audio) return SYM_MUSIC_NOTE;
    if (m.mediaType === MessageType.Video) return SYM_FILM;
    return SYM_MUSIC_NOTE;
  }

  private fileName(path: string): string {
    const name = path.split('/').pop() ?? '';
    return name.length > 0 ? name : rs('player_now_playing', '正在播放');
  }

  /** 播放/暂停切换: Playing/Loading → 暂停; Paused → 续播; Ended/Error → 音频重播 */
  private togglePlay(): void {
    const mp = MediaPlayer.getInstance();
    const st = mp.getState();
    if (st === PlayerState.Playing || st === PlayerState.Loading) {
      mp.pause();
    } else if (st === PlayerState.Paused) {
      mp.resume();
    } else if (st === PlayerState.Ended || st === PlayerState.Error) {
      // 播完/出错重播: 音频可直接 playAudio 重放 (视频重播需 surface 重建, 由气泡/查看器负责;
      // Error 态 currentPath 仍有效, 音频重试可覆盖瞬时不可读/解码失败)
      if (this.currentPath.length > 0 && mp.getCurrentIsAudio()) {
        mp.playAudio(this.currentPath, this.curMsgId, this.curDialogId).catch(() => {});
      }
    }
  }

  /** 关闭: 停止播放 (stop 清路径 → 状态回调 → 播放条自隐藏) */
  private closeBar(): void {
    MediaPlayer.getInstance().stop().catch(() => {});
  }

  /** 进度条拖动: 拖动期间本地置位, 松手/点击才 seek (与 ViewerVideoControls 拖动语义一致) */
  private onSliderChange(v: number, mode: SliderChangeMode): void {
    if (mode === SliderChangeMode.Begin) {
      this.dragging = true;
      this.dragPos = v;
    } else if (mode === SliderChangeMode.Moving) {
      this.dragPos = v;
    } else if (mode === SliderChangeMode.Click) {
      this.dragging = false;
      this.dragPos = v;
      MediaPlayer.getInstance().seek(v);
    } else if (mode === SliderChangeMode.End) {
      this.dragging = false;
      this.dragPos = v;
      MediaPlayer.getInstance().seek(v);
    }
  }

  build() {
    if (this.visible) {
      Row() {
        // 关闭按钮 (停止播放并隐藏播放条)
        Row() {
          SymbolGlyph(SYM_XMARK)
            .fontSize(15)
            .fontColor([this.closeHover ? $r('app.color.pc_text') : $r('app.color.pc_text_hint')])
        }
        .width(32)
        .height(32)
        .justifyContent(FlexAlign.Center)
        .backgroundColor(this.closeHover ? $r('app.color.pc_hover') : Color.Transparent)
        .borderRadius(16)
        .onHover((h: boolean) => { this.closeHover = h; })
        .animation({ duration: 120, curve: Curve.EaseOut })
        .onClick(() => { this.closeBar(); })
        .accessibilityText(rs('player_close', '关闭播放'))

        // FIX-36-1: 上一首按钮 (队列内回退; 无队列置灰禁用; 队列构建见 ensureQueue)
        Row() {
          SymbolGlyph($r('sys.symbol.chevron_left'))
            .fontSize(15)
            .fontColor([this.hasQueue ? $r('app.color.pc_text_secondary') : $r('app.color.pc_text_hint')])
        }
        .width(32)
        .height(32)
        .justifyContent(FlexAlign.Center)
        .backgroundColor(this.prevHover && this.hasQueue ? $r('app.color.pc_hover') : Color.Transparent)
        .borderRadius(16)
        .onHover((h: boolean) => { this.prevHover = h; })
        .animation({ duration: 120, curve: Curve.EaseOut })
        .onClick(() => {
          if (this.hasQueue) {
            MediaPlayer.getInstance().playPrev();
          }
        })
        .accessibilityText(rs('player_prev', '上一首'))

        // 播放/暂停按钮 (Loading 时图标为播放, 点击进入待执行暂停)
        Row() {
          SymbolGlyph(this.playerState === PlayerState.Playing ? SYM_PAUSE : SYM_PLAY)
            .fontSize(16)
            .fontColor([Color.White])
        }
        .width(36)
        .height(36)
        .justifyContent(FlexAlign.Center)
        .backgroundColor($r('app.color.pc_accent'))
        .borderRadius(18)
        .margin({ left: 4 })
        .onClick(() => { this.togglePlay(); })
        .accessibilityText(this.playerState === PlayerState.Playing ? rs('pause', '暂停') : rs('play', '播放'))

        // FIX-36-1: 下一首按钮 (队列内前进; 无队列置灰禁用)
        Row() {
          SymbolGlyph(SYM_CHEVRON_RIGHT)
            .fontSize(15)
            .fontColor([this.hasQueue ? $r('app.color.pc_text_secondary') : $r('app.color.pc_text_hint')])
        }
        .width(32)
        .height(32)
        .justifyContent(FlexAlign.Center)
        .backgroundColor(this.nextHover && this.hasQueue ? $r('app.color.pc_hover') : Color.Transparent)
        .borderRadius(16)
        .onHover((h: boolean) => { this.nextHover = h; })
        .animation({ duration: 120, curve: Curve.EaseOut })
        .onClick(() => {
          if (this.hasQueue) {
            MediaPlayer.getInstance().playNext();
          }
        })
        .accessibilityText(rs('player_next', '下一首'))

        // 标题 + 进度条 + 时间
        Column() {
          Row() {
            SymbolGlyph(this.typeIcon)
              .fontSize(13)
              .fontColor([$r('app.color.pc_text_secondary')])
            Text(this.title)
              .fontSize(13)
              .fontColor($r('app.color.pc_text'))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .layoutWeight(1)
              .margin({ left: 6 })
              .accessibilityText(rs('player_current_prefix', '当前播放:') + this.title)
          }
          .width('100%')

          Row() {
            Slider({
              value: this.dragging ? this.dragPos : this.posMs,
              min: 0,
              max: Math.max(1, this.durMs),
              style: SliderStyle.OutSet,
            })
              .layoutWeight(1)
              .height(20)
              .trackThickness(3)
              .selectedColor($r('app.color.pc_accent'))
              .blockColor($r('app.color.pc_accent'))
              // V4 坑 #54 同类: 时长未知 (durMs=0) 禁用拖动 (max 已兜底 1, 拖了也 seek 无意义)
              .enabled(this.durMs > 0)
              .onChange((v: number, mode: SliderChangeMode) => {
                this.onSliderChange(v, mode);
              })
              .accessibilityText(rs('player_progress', '播放进度'))
            Text(this.dragging ? formatPosMs(this.dragPos) : formatPosMs(this.posMs))
              .fontSize(11)
              .fontColor($r('app.color.pc_text_secondary'))
              .margin({ left: 8 })
            Text('/ ' + formatPosMs(this.durMs))
              .fontSize(11)
              .fontColor($r('app.color.pc_text_hint'))
              .margin({ left: 4 })
          }
          .width('100%')
        }
        .layoutWeight(1)
        .margin({ left: 10, right: 4 })

        // FIX-36-1: 循环模式按钮 (顺序 → 列表循环 → 单曲循环; 顺序=灰, 循环=强调色,
        // 单曲=强调色+1 角标; 模式权威在 MediaPlayer, 跨会话/重启保留)
        Stack() {
          SymbolGlyph(SYM_REFRESH)
            .fontSize(14)
            .fontColor([this.repeatMode === RepeatMode.Sequential
              ? $r('app.color.pc_text_hint') : $r('app.color.pc_accent')])
          if (this.repeatMode === RepeatMode.RepeatOne) {
            Text('1')
              .fontSize(8)
              .fontColor(Color.White)
              .height(12)
              .padding({ left: 3, right: 3 })
              .borderRadius(6)
              .backgroundColor($r('app.color.pc_accent'))
              .position({ x: 18, y: -2 })
          }
        }
        .width(32)
        .height(32)
        .backgroundColor(this.repeatHover ? $r('app.color.pc_hover') : Color.Transparent)
        .borderRadius(16)
        .onHover((h: boolean) => { this.repeatHover = h; })
        .animation({ duration: 120, curve: Curve.EaseOut })
        .onClick(() => {
          this.repeatMode = MediaPlayer.getInstance().cycleRepeatMode();
        })
        .accessibilityText(this.repeatMode === RepeatMode.Sequential ? rs('player_mode_sequence', '顺序播放')
          : (this.repeatMode === RepeatMode.RepeatAll ? rs('player_mode_list_loop', '列表循环') : rs('player_mode_single_loop', '单曲循环')))
      }
      .width('100%')
      // 底垫 56vp 基础 + 底部系统 inset: 沉浸式全屏窗口下播放条贴窗口底, 手势条/导航条区域
      // 由背景色覆盖, 内容区 (按钮/进度条) 随 bottomInset 上移不被遮挡; inset 为 0 时与现状一致
      .height(56 + this.bottomInset)
      .padding({ left: 8, right: 12, top: 6, bottom: 6 + this.bottomInset })
      .backgroundColor($r('app.color.pc_header'))
      .border({ width: { top: 1 }, color: $r('app.color.pc_divider') })
      .shadow({ radius: 8, color: $r('app.color.pc_shadow'), offsetY: -2 })
    }
  }
}

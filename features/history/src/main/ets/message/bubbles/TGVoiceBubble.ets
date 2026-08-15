// R64-2a: 自 ui/panels/TGVoiceBubble.ets 迁入 (纯移动)
import { TGMessage, MessageType, createDefaultMessage, rs } from '@tgoh/core';
import { MediaStore, DownloadError, DownloadErrorCode } from '@tgoh/core';
import { ChatFacade } from '@tgoh/core';
import { FileSaver } from '@tgoh/core';
import { MediaPlayer, PlayerState, PlayerProgressListener, PlayerStateListener } from '@tgoh/video'; // R64-V3: 播放器迁 @tgoh/video
import { TTSService } from '@tgoh/core';
import { SYM_PAUSE, SYM_PLAY, SYM_FORWARD, SYM_BOOKMARK, SYM_TRASH, SYM_XMARK, SYM_SPEAKER } from '@tgoh/uicomponents';
import { deviceInfo } from '@kit.BasicServicesKit';
import { buildWaveformBars, estimateWaveformBars, playedRatio } from './VoiceWaveform';
import { TGVoiceWaveformBar } from './TGVoiceWaveformBar';
import { onSpeechTrialChange, getSpeechTrialState } from '../../pc/history/HistoryActions';

/**
 * 已听标记: 服务端 messageVoiceNote.is_listened tl:5120 字段 (mapper 映射入 msg.voiceListened)
 * 优先 + 本地会话级播放历史兜底 (以 tdFileId 为 key, 进程生命周期内有效);
 * 播放成功即上报 openMessageContent tl:13035 同步服务端已听。
 * 与 TGMusicBubble 同模式: 以 tdFileId 为 key, 文件级作用域跨 @Reusable 实例共享。
 */
const listenedVoiceIds: Set<number> = new Set<number>();

/**
 * 语音消息气泡 (波形条 + 倍速 + 点击 seek + 识别文本)。
 * 从 MediaBubble 语音分支抽出, 自持 MediaPlayer 订阅 (多气泡播放态/进度同步)。
 * 波形条渲染/seek 换算/时间文本下沉到 TGVoiceWaveformBar, 波形聚合纯函数在 VoiceWaveform。
 * - 波形: tdesktop 风格 33 根竖条, 点击 seek; 着色三态 (未听全蓝/已听未播全灰/
 *   播放暂停中已播蓝未播灰) 下沉 TGVoiceWaveformBar, 依据 listened 本地已听标记
 * - R24 05-4 真实波形: TDLib voiceNote.waveform (td_api.h:40997 waveform_ bytes;
 *   td_api.tl:3392 "5-bit format") 经 mapper 解码为 0-31 样本 (Audio.ets, 位序与
 *   tdesktop documentWaveformDecode 一致), 聚合算法对齐 tdesktop PaintWaveform
 *   (累积误差分段 + 段内 max + wavemax 归一化, 见 VoiceWaveform); 无 waveform 时
 *   估算波形兜底 (estimateWaveformBars, tdesktop FillWaveform 同语义随机条)
 *   — 估算为视觉近似非真实 PCM 采样 (15-av P3-05 在案; 发送侧同款估算见
 *   HistoryUtils.generateEstimatedWaveform:62, 均为注释在案的 P3 已知项)
 * - 倍速: 0.5x~3x 七档循环 (播放中显示当前倍率, 未播放显示"倍速"; 长尾); 位置由 MediaPlayer 记忆续播
 * - 播放态归属: 仅"正在播放的路径 == 本消息路径"时才显示播放态 (修多语音气泡同屏互串);
 *   FIX-36-1 连播: 自动连播的下一段未在本气泡下载, 播放态/进度按播放上下文
 *   (msgId/dialogId, 见 isPlayTarget) 联动 — 连播中下一气泡显示播放态/进度/已听
 * - 已听上报: 播放成功即调 ChatFacade.openMessageContent (服务端落 is_listened; 每消息一次)
 * - 语音识别文本: recognizeSpeech 触发, updateMessageContent 回填 speechState/speechText;
 *   33c 转写按钮 (PC transcribe 按钮语义, 上抛行级 'speech' 动作 → HistoryActions 分类弹窗),
 *   试用余量经 updateSpeechRecognitionTrial 订阅实时显示 (td_api.h:38657)
 * - R14 33-f 转写试用额度全闭环: 订阅回调内读 getSpeechTrialState 全量快照 (onSpeechTrialChange
 *   仅推 left) 补 weekly/max_duration/next_reset_date; 展示三态 — 有余量 (剩 N 次 + 单条最长
 *   M 秒) / 已用完 (本周试用已用完 + N 天后重置, 仍可点击 → Premium 引导) / 未知 (-1 无提示,
 *   premium 用户服务端不下发该 update); 次数递减由服务端权威推送驱动, 无本地乐观递减 (防双扣)
 * - 复用三件套: aboutToAppear/aboutToReuse → refreshForMsg; aboutToRecycle/aboutToDisappear
 *   退订播放器/进度监听; loadSeq 守卫防旧下载回调覆写新消息状态
 * - 多选模式: 播放/倍速/seek 全部让位给行级 onClick 切换选中
 * - 已听蓝点: 服务端 is_listened (mapper 映射) 优先, 本地播放历史 (tdFileId 文件级 Set, 同 TGMusicBubble) 兜底
 * - 语音专属菜单 (PC_07): 长按 300ms/右键弹出 转发/保存/删除, 动作经 onMenuAction 上抛
 *   (默认空函数, 父级未接线零影响; 语义与行级 MenuActionType 'forward'/'save'/'delete' 一致, 后续批次可直连)
 * - R19 FIX-TTS-UI: 语音菜单加「朗读转写文本」 (仅 speechState='text' 且文本非空时显示;
 *   点击朗读/再点停止, 标签随 TTSService 状态订阅切换; 与语音播放互斥 — 朗读前暂停
 *   MediaPlayer, 播放/续播语音前先 TTSService.stop(); 引擎不可用静默降级仅轻提示)
 * props: msg (语音消息) / selectMode (多选模式) / onMenuAction (菜单动作上抛)。
 */
@ReusableV2
@ComponentV2
export struct TGVoiceBubble {

  @Param msg: TGMessage = createDefaultMessage(0, '', false);
  @Param selectMode: boolean = false;
  /** 语音专属菜单动作上抛 (PC_07): 'forward'/'save'/'delete' (与行级 MenuActionType 同名语义,
   *  后续批次可直接路由 HistoryActions); 默认空函数 — 父级未接线时动作静默 (安全方案) */
  @Param onMenuAction: (action: string) => void = () => {};
  /** 音频本地路径 ('' = 未下载, 首次播放前先下载) */
  @Local mediaPath: string = '';
  /** 下载中 (不展示进度, 仅显示取消按钮; 取消后静默回未下载态, 再点播放重新下载) */
  @Local loading: boolean = false;
  /** 本气泡是否处于播放态 (多气泡同步: 仅播放目标气泡为 true) */
  @Local audioPlaying: boolean = false;
  @Local audioPos: number = 0;
  @Local audioDur: number = 0;
  /** 语音倍速档位索引 (长尾: SDK PlaybackSpeed 支持的档位循环) */
  @Local voiceSpeedIdx: number = 0;
  /** 本消息是否已本地播放过 (已听 → 时间右侧蓝点, tdesktop 已听标记样式) */
  @Local listened: boolean = false;
  /** 语音专属菜单显隐 (PC_07: 长按 300ms 触发, bindContextMenu isShown 受控; onDisappear/生命周期复位) */
  @Local voiceMenuShown: boolean = false;
  /** 语音转写试用剩余次数 (33c: updateSpeechRecognitionTrial 订阅同步, td_api.h:38657;
   *  -1 = 未收到试用状态 (premium 用户服务端不下发该 update, 恒为 -1 不显示提示); 复用/卸载需注销) */
  @Local trialLeft: number = -1;
  /** 周限额 (updateSpeechRecognitionTrial.weekly_count, 展示参考; R14 33-f 全量快照) */
  @Local trialWeekly: number = 0;
  /** 单条语音最长秒数 (updateSpeechRecognitionTrial.max_media_duration; 有余量时随"剩 N 次"展示) */
  @Local trialMaxDuration: number = 0;
  /** 周重置日期 (Unix 秒, updateSpeechRecognitionTrial.next_reset_date; 已用完时展示倒计时) */
  @Local trialResetDate: number = 0;
  /** 波形条数 (tdesktop 语音消息约 33 根竖条; 聚合实现见 VoiceWaveform.buildWaveformBars) */
  private waveBars: number = 33;
  /** 语音倍速循环列表 (0.5x~3x 七档; 0.5x/3x 需 API 12/13+, 低版本 SDK 侧降级, 见 MediaPlayer) */
  private static readonly VOICE_SPEEDS: number[] = [1, 1.25, 1.75, 2, 3, 0.5, 0.75];
  /** 复用过期守卫, 防止旧下载回调覆写新消息状态 */
  private loadSeq: number = 0;
  /** 转写试用订阅注销函数 (onSpeechTrialChange 返回; 复用/卸载时注销, 防监听器泄漏) */
  private trialUnsub: () => void = () => {};
  /** R19 FIX-TTS-UI: 朗读转写文本进行中 (TTSService 状态订阅驱动; 菜单标签切换依据) */
  @Local ttsSpeaking: boolean = false;
  /** R19: 朗读状态订阅注销函数 (TTSService.onStateChange 返回; 复用/卸载注销) */
  private ttsUnsub: () => void = () => {};
  /** openMessageContent 已上报守卫 (每消息实例仅上报一次; 复用/刷新重置) */
  private openedReported: boolean = false;
  /** 进度监听退订 (MediaPlayer.onProgress 订阅, aboutToRecycle/aboutToDisappear 必须调用, 防复用池泄漏) */
  private progCb: PlayerProgressListener = (pos: number, dur: number) => {
    // 仅当本气泡是播放目标时更新 (修多语音气泡同屏进度互串);
    // FIX-36-1: 自动连播的下一段未在本气泡下载 (mediaPath=''), 按播放上下文判定 —
    // MediaPlayer.playQueueItem 起播即带 msgId/dialogId (setCurrentContext 同步)
    const mp = MediaPlayer.getInstance();
    if (!this.isPlayTarget(mp)) return;
    this.audioPos = pos;
    this.audioDur = dur;
    this.markListened();   // 播放过即记为已听 (本地历史, 蓝点显示依据)
    this.reportOpened();   // 播放过即上报已打开 (服务端 is_listened; 手动/连播统一, 每消息一次)
  };
  private stateCb: PlayerStateListener = (state: PlayerState) => {
    // 多气泡同步: 只有"正在播放的路径 == 本消息路径"时才显示播放态
    // FIX-36-1: 判定扩展至播放上下文 (自动连播的下一段路径在本气泡未知, 见 isPlayTarget)
    const mp = MediaPlayer.getInstance();
    const isMine: boolean = this.isPlayTarget(mp);
    if (state === PlayerState.Idle) {
      // 播放器被外部 stop (锁屏停止/他处 stop) → 清本气泡播放态
      // (修: 语音停播后按钮卡播放中的死锁)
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
        // 语音 OGG/Opus: 真机 API 23+ 支持, API 22 及以下 AVPlayer 不识别 → 明确提示
        // 08-8 (R11): 降级方案=提示+建议系统播放器打开 (菜单项 openWithSystemPlayer 落地;
        // AVTranscoder 转码不可行决策见 report-R11-08-8.md)
        this.getUIContext().getPromptAction().showToast({ message: rs('voice_opus_unsupported', '当前设备不支持 Opus 播放，可在语音菜单中用系统播放器打开') });
      }
    }
  };

  aboutToAppear(): void {
    this.refreshForMsg();
  }

  /** 复用钩子: 父行 MessageRow @Reusable 复用时 aboutToAppear 不再触发,
   *  必须在此重置全部 @State 并按新 msg 重新加载, 否则播放器/波形状态串数据 */
  aboutToReuse(): void {
    this.refreshForMsg();
  }

  /** 入缓存池时退订播放器 (池化实例不再收进度/状态回调) */
  aboutToRecycle(): void {
    this.voiceMenuShown = false;   // 入池: 关闭可能残留的语音菜单 (菜单 overlay 随实例销毁)
    this.unsubscribePlayer();
    this.unsubTrial();
    this.unsubTts();   // R19: 退订朗读状态 (TTSService 单例订阅, 防池化实例泄漏)
  }

  /** 组件销毁: 退订播放器与进度监听 (防复用池泄漏) */
  aboutToDisappear(): void {
    this.voiceMenuShown = false;   // 卸载: 关闭可能残留的语音菜单
    this.unsubscribePlayer();
    this.unsubTrial();
    this.unsubTts();   // R19: 退订朗读状态 (同上)
  }

  /** 按当前 msg 重置全部交互态并重新订阅播放器 (aboutToAppear/aboutToReuse 共用) */
  private refreshForMsg(): void {
    this.loadSeq++;
    this.mediaPath = '';
    this.loading = false;
    this.audioPlaying = false;
    this.audioPos = 0;
    this.audioDur = 0;
    this.openedReported = false;   // 上报守卫重置 (复用后新消息重新上报)
    this.voiceMenuShown = false;   // 复用重置: 关闭可能残留的语音菜单
    // 33c/33-f: 转写试用重订阅 (先注销旧的, 防止复用实例监听器堆积; 已有状态立即回推一次)。
    // R14 33-f: 回调内读全量快照补齐 weekly/max_duration/reset_date (onSpeechTrialChange 仅推
    // left; 服务端权威, 每次转写消耗后 updateSpeechRecognitionTrial 推送递减 → 实时刷新)
    this.trialLeft = -1;
    this.trialWeekly = 0;
    this.trialMaxDuration = 0;
    this.trialResetDate = 0;
    this.unsubTrial();
    this.trialUnsub = onSpeechTrialChange((left: number) => {
      this.trialLeft = left;
      const st = getSpeechTrialState();
      this.trialWeekly = st ? (st['weekly'] ?? 0) : 0;
      this.trialMaxDuration = st ? (st['max_duration'] ?? 0) : 0;
      this.trialResetDate = st ? (st['reset_date'] ?? 0) : 0;
    });
    // R19: 朗读状态重订阅 (TTSService 单例, onStateChange 订阅即回推当前态
    // → 复用实例菜单标签即时同步, 无空窗)
    this.unsubTts();
    this.ttsUnsub = TTSService.getInstance().onStateChange((speaking: boolean) => {
      this.ttsSpeaking = speaking;
    });
    // 已听蓝点: 服务端 is_listened 优先 (他端/跨会话已听), 本地播放历史 (会话级 tdFileId Set) 兜底
    const fid = this.msg.mediaFileRef?.tdFileId ?? 0;
    this.listened = this.msg.voiceListened || (fid > 0 && listenedVoiceIds.has(fid));
    // 先退订再订阅, 防重复
    this.unsubscribePlayer();
    MediaPlayer.getInstance().onProgress(this.progCb);
    MediaPlayer.getInstance().onStateChange(this.stateCb);
    // 同步当前播放器倍速 (多气泡一致)
    const cur = MediaPlayer.getInstance().getSpeed();
    const idx = TGVoiceBubble.VOICE_SPEEDS.indexOf(cur);
    this.voiceSpeedIdx = idx >= 0 ? idx : 0;
  }

  private unsubscribePlayer(): void {
    MediaPlayer.getInstance().removeProgressListener(this.progCb);
    MediaPlayer.getInstance().removeStateListener(this.stateCb);
  }

  /** 注销转写试用订阅 (幂等: 空函数注销后置空, 重复调用安全) */
  private unsubTrial(): void {
    this.trialUnsub();
    this.trialUnsub = () => {};
  }

  /** R19: 注销朗读状态订阅 (幂等, 同 unsubTrial 模式) */
  private unsubTts(): void {
    this.ttsUnsub();
    this.ttsUnsub = () => {};
  }

  /** 播放过即标记已听 (本地播放历史, 文件级 Set 跨复用实例共享; 服务端字段映射的补充) */
  private markListened(): void {
    const fid = this.msg.mediaFileRef?.tdFileId ?? 0;
    if (fid > 0 && !this.listened) {
      listenedVoiceIds.add(fid);
      this.listened = true;
    }
  }

  /** 上报消息内容已打开 (openMessageContent tl:13035): 服务端据此落已听状态 (is_listened)。
   *  播放成功时调用, 每消息实例仅上报一次 (复用/刷新重置); 失败静默 — 本地已听标记不受影响。 */
  private reportOpened(): void {
    if (this.openedReported) return;
    this.openedReported = true;
    const chatId = this.msg.dialogId;
    const mid = this.msg.id;
    if (chatId !== 0 && mid > 0) {
      ChatFacade.get().openMessageContent(chatId, mid).catch(() => {
        // 上报失败不阻塞播放体验 (本地已听标记仍生效)
      });
    }
  }

  private isVoice(): boolean {
    return this.msg.mediaType === MessageType.Voice;
  }

  /** FIX-36-1 连播联动: 本气泡是否为当前播放目标 —
   *  路径匹配 (手动播放, mediaPath 已下载) 或 消息上下文匹配 (自动连播的下一段在
   *  本气泡未下载, mediaPath='', 以 MediaPlayer 当前上下文 msgId/dialogId 判定;
   *  连播起播即 setCurrentContext, 供播放态/进度/已听/上报联动) */
  private isPlayTarget(mp: MediaPlayer): boolean {
    if (this.mediaPath.length > 0 && mp.getCurrentPath() === this.mediaPath) return true;
    return this.msg.id > 0 && this.msg.dialogId !== 0   // 群/频道 dialogId 为负, 仅 0 视为未打开会话
      && mp.getCurrentMsgId() === this.msg.id && mp.getCurrentDialogId() === this.msg.dialogId;
  }

  /** 语音倍速标签 (PC_07): 播放中显示当前倍率 (1x/1.25x/...), 未播放显示"倍速"入口 */
  private voiceSpeedLabel(): string {
    const s = TGVoiceBubble.VOICE_SPEEDS[this.voiceSpeedIdx];
    return this.audioPlaying ? (s + 'x') : rs('voice_speed', '倍速');
  }

  /** 转写按钮标签 (33c, 与行级菜单 speech 项文案一致: MessageMenuItems.ets:124-135) */
  private transcribeLabel(): string {
    if (this.msg.speechState === 'text') return rs('speech_re_recognize', '重新识别');
    if (this.msg.speechState === 'error') return rs('speech_retry', '转文字(重试)');
    return rs('speech_transcribe', '转文字');
  }

  /** 试用重置倒计时天数 (next_reset_date - now 向上取整; 过期/缺失兜底 1, R14 33-f) */
  private trialResetDays(): number {
    if (this.trialResetDate <= 0) return 1;
    const days = Math.ceil((this.trialResetDate - Math.floor(Date.now() / 1000)) / 86400);
    return days > 0 ? days : 1;
  }

  private cycleVoiceSpeed(): void {
    if (this.selectMode) return;   // 多选模式: 倍速切换让位给切换选中
    this.voiceSpeedIdx = (this.voiceSpeedIdx + 1) % TGVoiceBubble.VOICE_SPEEDS.length;
    MediaPlayer.getInstance().setSpeed(TGVoiceBubble.VOICE_SPEEDS[this.voiceSpeedIdx]);
  }

  /** 波形聚合: TDLib 真实 waveform 样本 → waveBars 根竖条 (聚合实现/模块级缓存见
   *  VoiceWaveform); R24 05-4: 服务端未下发 waveform (空数组) 时估算波形兜底
   *  (tdesktop FillWaveform 同语义随机条, 确定性种子 → 复用/重渲染稳定)。
   *  已知限制 (15-av P3-05 在案): 估算为视觉近似, 非真实 PCM 采样 — 与发送侧
   *  HistoryUtils.generateEstimatedWaveform (5-bit 打包 base64) 同为注释在案的 P3 已知项 */
  private waveformBars(): number[] {
    if (this.msg.voiceWaveform.length === 0) {
      return estimateWaveformBars(this.msg.mediaDuration, this.waveBars);
    }
    return buildWaveformBars(this.msg.voiceWaveform, this.waveBars);
  }

  /** 语音: 播放/暂停切换 (未下载先试流式前缀播放, 降级先下载再播放) */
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
      // (修: 暂停另一条语音后点本语音, 旧 player 被错误恢复的错播)
      // R49 F13: isPlayTarget 含消息上下文匹配 — 流式播放 (mediaPath 未就绪) 暂停后
      // 点击同样走 resume, 不重起新链 (位置/焦点状态保留)
      // R19 互斥: 续播语音前先停朗读 (用户可暂停语音→朗读→再点播放, 两音源不得并存)
      TTSService.getInstance().stop();
      mp.resume();
      this.audioPlaying = true;
      return;
    }
    const ref = this.msg.mediaFileRef;
    if (!ref) return;
    // R11-08-8: API 22 及以下 AVPlayer 不识别 OGG/Opus — 不发起注定失败的播放/流式前缀
    // 下载 (避免 prepare 失败/起播看门狗空等/白下前缀), 直接降级提示; 系统播放器入口在语音菜单
    if (this.isOpusUnsupported()) {
      this.getUIContext().getPromptAction().showToast({ message: rs('voice_opus_unsupported', '当前设备不支持 Opus 播放，可在语音菜单中用系统播放器打开') });
      return;
    }
    if (this.mediaPath.length === 0) {
      if (this.loading) return;   // 下载中防重入 (连点: 并发下载/重复播放)
      this.loading = true;
      const seq = this.loadSeq;   // 复用过期守卫
      try {
        // R49 F13 流式接线: 未下载先试流式前缀播放 (playAudioStreaming → awaitStreamPrefix,
        // 前缀就绪即起播, 内在确保全量下载在途 — 边下边播; 播放中失败自动降级等全量重播)。
        // R19 互斥: 流式起播前同样先停朗读 (与下方全量路径同款)
        TTSService.getInstance().stop();
        // R53 F016 P1-1: 意图代数快照 — playAudioStreaming 入口将 +1; 流式等待期间
        // 用户点了其他消息/停止会再次 +1 → 凭代数判定"被更新意图取代", 跳过兜底全量
        // 播放 (防复活旧消息压掉用户当前播放/停止)
        const intent0 = mp.getIntentGen();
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
          this.reportOpened();   // 播放成功即上报已打开 (服务端 is_listened; 每消息一次)
          return;
        }
        if (mp.getIntentGen() !== intent0 + 1) return;   // 流式等待期间被更新意图取代
        // 流式不可得 → 降级现有"等全量下载后播放" (流式已确保下载在途, 同一承诺去重)
        // L5: 用户显式点播语音 → 显式等待档 p16 (与 TGMusicBubble L5 同档/MediaPlayer 连播
        // 兜底 W8 同档; R8 翻转后数字大=高优先, 不再落默认 p1 最低档)
        const p = await MediaStore.getInstance().download(ref.tdFileId, 16);
        if (seq !== this.loadSeq) return;   // 复用过期: 旧下载不覆写新消息状态
        if (mp.getIntentGen() !== intent0 + 1) return;   // 下载期间被更新意图取代: 跳过兜底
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
          const err = e as DownloadError;
          if (err !== undefined && err !== null && err.code === DownloadErrorCode.Cancelled) {
            // M8: 用户主动取消下载: 静默回未下载态, 不弹失败提示
            return;
          }
          this.getUIContext().getPromptAction().showToast({ message: rs('audio_download_failed', '音频下载失败') });
        }
        return;
      }
    }
    try {
      // R19 互斥: 播放语音前先停朗读 (TTS 与 MediaPlayer 播放互斥; 朗读中播语音 → 先停 TTS)
      TTSService.getInstance().stop();
      // FIX-36-1: 起播即带消息上下文 (msgId/dialogId) — 播放条/连播队列按上下文定位,
      // MediaPlayer 亦凭此作废跨消息的过期队列 (play 内一致性校验)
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
      this.reportOpened();   // 播放成功即上报已打开 (服务端 is_listened; 每消息一次)
    } catch (e) {
      // 播放失败 (文件损坏/权限): 不静默, 提示用户
      this.getUIContext().getPromptAction().showToast({ message: rs('play_failed', '播放失败') });
    }
  }

  /** M8: 取消语音下载 (首次播放触发的下载; MediaStore.cancel: 队列移除 + TDLib 停止;
   *  在途承诺落定 ERR_CANCELLED 后 toggleAudio catch 静默回未下载态) */
  private cancelDownload(): void {
    const ref = this.msg.mediaFileRef;
    if (!ref || ref.tdFileId <= 0) return;
    MediaStore.getInstance().cancel(ref.tdFileId).catch(() => {
      // 取消失败忽略 (TDLib 会自然结束)
    });
  }

  /** 点击波形/进度条 → 跳转播放位置 (tdesktop 语音条点击 seek)。
   *  未播放时先走播放逻辑 (下载+播放) 再 seek 到目标位置 (原: player 为空时 seek 是 no-op)。
   *  坐标 → 比例换算在 TGVoiceWaveformBar (onSeekTap 回调入参为进度比例 0-1)。 */
  private async seekAudio(ratio: number): Promise<void> {
    // audioDur 为毫秒 (MediaPlayer 进度回调, 播放器自计时), mediaDuration 为秒
    // (服务端 voiceNote.duration 权威字段, 播放器未起播/时长未知时兜底) — 统一转毫秒再 seek。
    // 录制侧时长自计时 (AVRecorder 无 duration 回调, Date.now() 差值, 未用 AVMetadataExtractor
    // 校准) 为注释在案的 P3 已知项, 登记于 RoundVideoRecorder.ets:28-29 (15-av P3-05)
    const dur = this.audioDur > 0 ? this.audioDur : this.msg.mediaDuration * 1000;
    if (dur <= 0) return;
    const target = Math.max(0, Math.min(1, ratio)) * dur;
    this.audioPos = target;
    const mp = MediaPlayer.getInstance();
    // FIX-36-1: 播放目标判定含上下文 (自动连播的下一段 mediaPath 为空, 见 isPlayTarget)
    const isTarget = this.isPlayTarget(mp);
    // R11-01: 补 Paused/Ended 同路径分支 — 暂停或播完态点波形应"从该位置播放/续播" (tdesktop 语义),
    // 原仅 Idle/路径不符走 toggleAudio, Paused+同路径直接 seek 保持暂停, Ended+同路径 seek 不恢复播放
    if (mp.getState() === PlayerState.Idle || mp.getState() === PlayerState.Paused
      || mp.getState() === PlayerState.Ended || !isTarget) {
      await this.toggleAudio();
      // toggleAudio 下载失败会提前 return, 此时仍在 Idle, seek 无意义
      if (mp.getState() === PlayerState.Idle) return;
      // toggleAudio 异步窗口内若被新播放链取代: 不得把本消息的目标位置 seek 到他人
      // 正在播放的文件上 (R6 回归: 竞态错 seek; 未下载气泡按上下文判定)
      if (!this.isPlayTarget(mp)) return;
    }
    mp.seek(target);
  }

  /** OGG/Opus 语音: 真机 API 23+ 支持, API 22 及以下 AVPlayer 不识别。
   *  降级链路: toggleAudio 播放前拦截提示 + Error 态兜底提示 + 语音菜单"系统播放器打开"
   *  (openWithSystemPlayer); AVTranscoder OGG→M4A 转码不可行 (系统解封装矩阵 ogg 仅声明
   *  Vorbis/未声明 Opus, 且 API≤22 实测不识别 OGG/Opus — 转码输入同样不可解析),
   *  决策与依据见 report-R11-08-8.md; sdkApiVersion 为运行时 API 版本, 官方建议用其判断而非
   *  编译常量 (docs/pitfalls/kit-mediakit.md §2 陷阱1) */
  private isOpusUnsupported(): boolean {
    return (this.msg.mediaType === MessageType.Voice || this.msg.mediaType === MessageType.Audio)
      && this.msg.mediaMimeType.toLowerCase().indexOf('ogg') >= 0
      && deviceInfo.sdkApiVersion < 23;
  }

  /** 08-8 (R11) 降级: 系统播放器打开 OGG/Opus 语音 (未下载先下载再打开; 失败提示不静默) */
  private async openWithSystemPlayer(): Promise<void> {
    let path = this.mediaPath;
    if (path.length === 0) {
      const ref = this.msg.mediaFileRef;
      if (!ref || this.loading) return;
      this.loading = true;
      try {
        // L5: 用户显式选"系统播放器打开" → 显式等待档 p16 (先下载再交给系统播放器;
        // R8 翻转后数字大=高优先, 不再落默认 p1 最低档排在头像 p2/预取 p4 之后)
        path = await MediaStore.getInstance().download(ref.tdFileId, 16);
      } catch (e) {
        // 用户主动取消: 静默回未下载态 (同 toggleAudio 语义); 真失败 → 下方提示
        const err = e as DownloadError;
        if (err !== undefined && err !== null && err.code === DownloadErrorCode.Cancelled) {
          return;
        }
      } finally {
        this.loading = false;
      }
      if (path.length === 0) {
        this.getUIContext().getPromptAction().showToast({ message: rs('audio_download_failed', '音频下载失败') });
        return;
      }
    }
    const ok = await FileSaver.openWithSystem(path, 'audio/ogg');
    if (!ok) {
      this.getUIContext().getPromptAction().showToast({ message: rs('voice_sysplayer_failed', '系统播放器打开失败') });
    }
  }

  /** R19 FIX-TTS-UI: 朗读转写文本 开关 (菜单项点击: 朗读中→停止, 否则→朗读)。
   *  仅 speechState='text' 且文本非空时菜单显示该项 (build 内条件)。
   *  互斥: 朗读前暂停正在播放的语音 (MediaPlayer 无 stop 接口, pause 足够 —
   *  stateCb 收到 Paused 即清本气泡播放态); 反向 (播放语音) 在 toggleAudio 停 TTS */
  private async toggleTtsReadAloud(): Promise<void> {
    if (this.selectMode) return;   // 多选模式: 朗读让位给切换选中
    const tts = TTSService.getInstance();
    if (tts.isSpeaking()) {
      tts.stop();
      return;
    }
    const text = this.msg.speechText.trim();
    if (text.length === 0) return;
    // 互斥: 语音播放中 → 先暂停 (TTS 引擎出声与 MediaPlayer 不得并存)
    const mp = MediaPlayer.getInstance();
    if (mp.getState() === PlayerState.Playing) {
      mp.pause();
    }
    // 引擎创建失败/设备不支持: 静默降级仅轻提示 (不弹错, 不阻塞消息浏览)
    const ok = await tts.speak(text);
    if (!ok) {
      this.getUIContext().getPromptAction().showToast({ message: rs('voice_readaloud_unavailable', '朗读暂不可用') });
    }
  }

  /** 语音专属菜单 (PC_07): 转发/保存/删除 (行级 MessageMenu 覆盖全消息动作, 语音专属菜单取其高频三项;
   *  动作经 onMenuAction 上抛, 语义与行级 MenuActionType 'forward'/'save'/'delete' 一致, 后续批次可直连;
   *  删除红色 danger 置末, 对齐行级菜单惯例;
   *  R19 FIX-TTS-UI: 加「朗读转写文本」 (仅转写文本存在时显示, 见 toggleTtsReadAloud)) */
  @Builder
  voiceCtxMenu() {
    Menu() {
      MenuItem({ content: rs('forward', '转发'), startIcon: SYM_FORWARD })
        .onClick(() => { this.onMenuAction('forward'); })
      MenuItem({ content: rs('contact_save', '保存'), startIcon: SYM_BOOKMARK })
        .onClick(() => { this.onMenuAction('save'); })
      // R19 FIX-TTS-UI: 朗读转写文本 (仅 speechState='text' 且文本非空时显示; 朗读中标签切
      // 「停止朗读」, 点击再点即停; 引擎不可用静默降级轻提示 — 见 toggleTtsReadAloud)
      if (this.msg.speechState === 'text' && this.msg.speechText.trim().length > 0) {
        MenuItem({ content: this.ttsSpeaking ? rs('voice_readaloud_stop', '停止朗读') : rs('voice_readaloud_transcript', '朗读转写文本'), startIcon: SYM_SPEAKER })
          .onClick(() => { this.toggleTtsReadAloud(); })
      }
      // 08-8 (R11) 降级: 仅 OGG/Opus 且 API 22 及以下 (AVPlayer 不识别) 时提供系统播放器入口
      // (局部能力直接调用, 不走 onMenuAction 上抛 — 父级不识别该动作, 见 openWithSystemPlayer)
      if (this.isOpusUnsupported()) {
        MenuItem({ content: rs('voice_sysplayer_open', '系统播放器打开') })
          .onClick(() => { this.openWithSystemPlayer(); })
      }
      MenuItem({ content: rs('delete', '删除'), startIcon: SYM_TRASH })
        .onClick(() => { this.onMenuAction('delete'); })
    }
  }

  build() {
    Column() {
      Row() {
        // 播放/暂停圆钮 (tdesktop 风格)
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
        // M8: 语音下载中 (首次播放触发) → 圆形取消按钮 (取消后回未下载态, 再点播放重新下载)
        if (this.loading) {
          Row() {
            SymbolGlyph(SYM_XMARK)
              .fontSize(12)
              .fontColor([$r('app.color.pc_text_secondary')])
          }
          .width(24)
          .height(24)
          .justifyContent(FlexAlign.Center)
          .borderRadius(12)
          .backgroundColor($r('app.color.pc_hover'))
          .margin({ left: 6 })
          .onClick(() => {
            if (this.selectMode) return;   // 多选模式: 取消让位给切换选中
            this.cancelDownload();
          })
          .accessibilityText(rs('cancel_download', '取消下载'))
        }
        // 语音倍速 (长尾: 1x→1.25x→1.75x→2x→3x→0.5x→0.75x 循环; 位置由 MediaPlayer 记忆续播)
        if (this.isVoice()) {
          Text(this.voiceSpeedLabel())
            .fontSize(11)
            .fontColor($r('app.color.pc_text_secondary'))
            .width(36)
            .height(24)
            .textAlign(TextAlign.Center)
            .borderRadius(12)
            .backgroundColor($r('app.color.pc_hover'))
            .margin({ left: 6 })
            .onClick(() => {
              this.cycleVoiceSpeed();
            })
        }
        Column() {
          // 波形条/进度条 + 时间 (渲染/seek 换算/时间文本在 TGVoiceWaveformBar)
          TGVoiceWaveformBar({
            bars: this.waveformBars(),
            playedRatio: playedRatio(this.audioPos, this.audioDur),
            isVoice: this.isVoice(),
            audioPos: this.audioPos,
            audioDur: this.audioDur,
            duration: this.msg.mediaDuration,
            selectMode: this.selectMode,
            audioPlaying: this.audioPlaying,
            listened: this.listened,   // 未听全蓝/已听未播全灰着色依据
            onSeekTap: (ratio: number): void => {
              this.seekAudio(ratio);
            }
          })
        }
        .layoutWeight(1)
        .margin({ left: 10 })
        // 已听蓝点 (tdesktop 已听标记样式, 本地播放历史驱动; 位于波形行时间文本之后)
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
      .padding({ top: 6, bottom: 6 })
      // 33c/33-f: 转写按钮 (PC 语音气泡 transcribe 按钮语义, history_view_transcribe_button.cpp;
      // 点击上抛行级 'speech' 动作 → HistoryActions.transcribeVoice 分类: 403/PREMIUM
      // 弹 Premium 限制弹窗 (特性名+说明+升级按钮), 识别中 (pending) 隐藏防重复触发;
      // 试用额度经 updateSpeechRecognitionTrial 订阅实时显示 (仅非 premium 且服务端下发
      // 试用状态时显示, premium 恒 -1 无提示); R14 33-f 三态: 有余量 (剩 N 次+单条最长 M 秒) /
      // 已用完 (提示+重置倒计时, 仍可点击 → 403 → Premium 引导) / 未知无提示;
      // selectMode 点击让位给切换选中)
      if (this.isVoice() && this.msg.speechState !== 'pending') {
        Row() {
          Text(this.transcribeLabel())
            .fontSize(11)
            .fontColor($r('app.color.pc_accent'))
          if (this.trialLeft >= 0 && this.msg.speechState === '') {
            if (this.trialLeft > 0) {
              Text(rs('voice_trial_left_prefix', '· 剩 ') + this.trialLeft + rs('voice_trial_times', ' 次试用')
                + (this.trialMaxDuration > 0 ? rs('voice_trial_max_prefix', '（单条最长 ') + this.trialMaxDuration + rs('voice_trial_max_suffix', ' 秒）') : ''))
                .fontSize(11)
                .fontColor($r('app.color.pc_text_hint'))
                .margin({ left: 4 })
            } else {
              // 已用完: 弱提示 (不置灰 — 点击仍可重试, 服务端 403 → HistoryActions 分类弹窗引导)
              Text(rs('voice_trial_used_prefix', '· 本周试用已用完，') + this.trialResetDays() + rs('voice_trial_reset_suffix', ' 天后重置'))
                .fontSize(11)
                .fontColor($r('app.color.pc_text_hint'))
                .margin({ left: 4 })
            }
          }
        }
        .height(24)
        .padding({ left: 10, right: 10 })
        .borderRadius(12)
        .backgroundColor($r('app.color.pc_hover'))
        .margin({ left: 14, bottom: 8 })
        .onClick(() => {
          if (this.selectMode) return;   // 多选模式: 转写让位给切换选中
          this.onMenuAction('speech');
        })
        .accessibilityText(rs('speech_transcribe_name', '语音转文字'))
      }
      // 语音识别文本 (recognizeSpeech 触发, updateMessageContent 回填 speechState/speechText)
      if (this.isVoice() && (this.msg.speechState === 'text' || this.msg.speechState === 'pending')) {
        Text(this.msg.speechText)
          .fontSize(12)
          .fontColor(this.msg.speechState === 'pending' ? $r('app.color.pc_text_hint') : $r('app.color.pc_text_secondary'))
          .width('100%')
          .padding({ left: 14, right: 14, bottom: 8 })
      }
    }
    .alignItems(HorizontalAlign.Start)
    // 语音专属菜单 (PC_07): 长按 300ms (build 内联长按手势置位) 弹出 转发/保存/删除;
    // isShown 受控 + onDisappear 复位 (同 TGFileBubble)。
    // 右键不在此处理 (R9-06): 行级 MessageRow 已绑 RightClick 菜单 (MessageRow.ets:927),
    // onMouse 手动置位无法阻止行级菜单冒泡双弹 → 右键走行级菜单兜底 (删除/转发/回复齐全),
    // 长按 (子级 300ms 先识别) 弹语音专属菜单, 两入口互不冲突
    .bindContextMenu(this.voiceMenuShown, this.voiceCtxMenu, {
      onDisappear: () => { this.voiceMenuShown = false; }
    })
    // 长按弹语音菜单手势 (build 内联, 原因见 TGFileBubble 同款注释;
    // 300ms 短于行级统一菜单 400ms: 同型手势子级优先 + 先识别 → 长按气泡弹语音菜单)
    .gesture(LongPressGesture({ repeat: false, duration: 300 })
      .onAction(() => {
        if (this.selectMode) return;   // 多选模式: 长按让位给行 onClick 切换选中
        this.voiceMenuShown = true;
      }))
  }
}

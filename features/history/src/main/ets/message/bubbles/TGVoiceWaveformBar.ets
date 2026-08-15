// R64-2a: 自 ui/panels/TGVoiceWaveformBar.ets 迁入 (纯移动)
import { formatDuration, formatPlayed, formatPosMs } from '@tgoh/utils';
import { barHeight } from './VoiceWaveform';

/** 波形条固有总宽: 33 根 × (3vp 宽 + 左右 1.5vp 边距) = 198vp (tdesktop 对齐) */
const WAVE_BAR_TOTAL_WIDTH = 33 * 6;

/**
 * 语音波形条 (从 TGVoiceBubble 拆出)。
 * - 波形: tdesktop 风格 33 根竖条, 点击 seek; 着色三态 (tdesktop 未读媒体语义,
 *   history_view_document.cpp:997-1009): 播放/暂停中已播蓝/未播灰, 未听且未播放全蓝,
 *   已听且未播放全灰
 * - 无波形数据时退化为简易进度条 (同样支持点击 seek)
 * - 时间: 播放中显示位置, 暂停显示 已播/总时长, 结束/未播显示总时长 (tdesktop 行为)
 * - seek 换算: onAreaChange 记录实际宽度; 波形分支按条区宽 198vp 钳制 (条块固定不随
 *   layoutWeight 拉伸, 点击落在条区右缘外按 100% 计), 简易进度条按容器宽, x / 宽 → 比例
 * 纯展示 + 点击换算, 播放器交互 (播放/seek 执行) 由父组件 TGVoiceBubble 持有。
 * props: bars (波形聚合结果, 33 根) / playedRatio (已播比例 0-1) / isVoice /
 *        audioPos / audioDur (毫秒) / duration (秒, 总时长兜底) / selectMode /
 *        audioPlaying (播放中时间文本显示位置) / listened (已听标记, 波形灰着色依据) /
 *        onSeekTap (进度比例 0-1)。
 */
@ComponentV2
export struct TGVoiceWaveformBar {
  /** 波形条聚合结果 (空数组 = 无波形数据, 走简易进度条) */
  @Param bars: number[] = [];
  /** 已播比例 0-1 (波形着色: 前 N 根蓝, 其余灰) */
  @Param playedRatio: number = 0;
  @Param isVoice: boolean = false;
  /** 播放位置 (毫秒) */
  @Param audioPos: number = 0;
  /** 总时长 (毫秒, MediaPlayer 进度回调) */
  @Param audioDur: number = 0;
  /** 总时长 (秒, msg.mediaDuration; audioDur 为 0 时兜底显示) */
  @Param duration: number = 0;
  @Param selectMode: boolean = false;
  /** 播放中时间文本显示位置, 否则显示总时长 */
  @Param audioPlaying: boolean = false;
  /** 本消息已听标记 (父级本地播放历史/服务端字段; 波形灰着色依据: 已听且未播放全灰) */
  @Param listened: boolean = false;
  /** 点击 seek 回调: 参数为进度比例 0-1 (多选模式不触发) */
  @Param onSeekTap: (ratio: number) => void = () => {};
  /** 波形/进度条实际宽度 (onAreaChange 记录, 点击 seek 比例换算用) */
  @Local seekBarWidth: number = 0;

  /** 复用链递归调用 (与是否 @Reusable 无关): 重置本组件局部态, 宽度由 onAreaChange 重新测量 */
  aboutToReuse(): void {
    this.seekBarWidth = 0;
  }

  /** 点击坐标 → 进度比例 (event.x 相对组件左上角); 多选模式让位给切换选中 */
  private handleTap(x: number): void {
    if (this.selectMode) return;
    if (this.seekBarWidth > 0) {
      this.onSeekTap(x / this.seekBarWidth);
    }
  }

  /** 波形条分支点击换算: 容器被 layoutWeight 拉伸但条块固定 198vp 左对齐,
   *  以条区宽为分母, 条区右缘外 (空白区) 点击按 100% 计 — 视觉末端即 seek 终点 */
  private handleWaveTap(x: number): void {
    if (this.selectMode) return;
    if (this.seekBarWidth > 0) {
      const barArea = Math.min(WAVE_BAR_TOTAL_WIDTH, this.seekBarWidth);
      this.onSeekTap(Math.min(1, x / barArea));
    }
  }

  /** 总时长 (毫秒): audioDur (播放器回调) 优先, 否则 duration (msg.mediaDuration 秒) 换算兜底 */
  private totalMs(): number {
    return this.audioDur > 0 ? this.audioDur : this.duration * 1000;
  }

  /** 是否处于播放/暂停中 (暂停保留已播着色 — tdesktop 暂停态 playback 对象仍存续,
   *  波形 progress 停留在暂停位置; 仅当 pos 落在 (0, total) 才视为暂停过) */
  private isInPlayback(): boolean {
    const total = this.totalMs();
    return this.audioPlaying || (this.audioPos > 0 && this.audioPos < total);
  }

  /** 波形条着色三态 (tdesktop 未读媒体语义, history_view_document.cpp:997-1009):
   *  - 播放/暂停中: 已播蓝 / 未播灰 (progress 跟随位置)
   *  - 未听且未播放: 全蓝 (未读媒体 → progress=1)
   *  - 已听且未播放: 全灰 (progress=0) */
  private waveBarColor(idx: number): ResourceColor {
    if (this.isInPlayback()) {
      return this.playedRatio * this.bars.length > idx + 0.5
        ? $r('app.color.pc_accent') : $r('app.color.pc_text_hint');
    }
    return this.listened ? $r('app.color.pc_text_hint') : $r('app.color.pc_accent');
  }

  /** 时间文本三态 (tdesktop): 播放中显示位置, 暂停显示 已播/总时长 (FormatPlayedText),
   *  结束/未播显示总时长 */
  private timeText(): string {
    if (this.audioPlaying) {
      return formatPosMs(this.audioPos);
    }
    const total = this.totalMs();
    if (this.audioPos > 0 && this.audioPos < total) {
      return formatPlayed(this.audioPos, total);
    }
    return total > 0 ? formatPosMs(total) : formatDuration(this.duration);
  }

  build() {
    Row() {
      // 波形条 (有波形数据时) 或 简易进度条
      if (this.isVoice && this.bars.length > 0) {
        Row() {
          ForEach(this.bars, (v: number, idx: number) => {
            Column()
              .width(3)
              .height(barHeight(v))
              .borderRadius(2)
              // 着色三态见 waveBarColor (未听全蓝 / 已听未播全灰 / 播放暂停中按已播比例)
              .backgroundColor(this.waveBarColor(idx))
              .margin({ left: 1.5, right: 1.5 })
          }, (v: number, idx: number) => String(idx))
        }
        .alignItems(VerticalAlign.Center)
        .height(32)
        // 宽度撑满气泡剩余空间: 波形固有 33×6=198vp 条块仍左对齐固定宽, seek 换算按条区钳制
        .layoutWeight(1)
        // 记录实际宽度 + 点击 seek (波形分支按条区宽换算, 见 handleWaveTap)
        .onAreaChange((_oldArea: Area, newArea: Area) => {
          this.seekBarWidth = newArea.width as number;
        })
        .onClick((event: ClickEvent) => {
          this.handleWaveTap(event.x);
        })
      } else {
        Stack() {
          Column()
            .width('100%')
            .height(3)
            .backgroundColor($r('app.color.pc_divider'))
            .borderRadius(2)
          Column()
            .width(this.audioDur > 0 ? (this.audioPos / this.audioDur) * 100 + '%' : '0%')
            .height(3)
            .backgroundColor($r('app.color.pc_accent'))
            .borderRadius(2)
        }
        // 占剩余宽 (同波形分支 layoutWeight 语义): 旧 width('100%') 吃掉整行宽,
        // 时间文本被挤出 Row 右缘 (溢出到气泡外)
        .layoutWeight(1)
        .height(3)
        // 简易进度条同样支持点击 seek
        .onAreaChange((_oldArea: Area, newArea: Area) => {
          this.seekBarWidth = newArea.width as number;
        })
        .onClick((event: ClickEvent) => {
          this.handleTap(event.x);
        })
      }
      // 时间: 播放中位置 / 暂停 已播/总时长 / 结束及未播 总时长 (tdesktop 行为, 见 timeText)
      Text(this.timeText())
        .fontSize(11)
        .fontColor($r('app.color.pc_text_hint'))
        .margin({ left: 8 })
    }
    .width('100%')
  }
}

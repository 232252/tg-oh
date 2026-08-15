/**
 * 录音按钮 + 手势 + 录制类型切换 (从 Composer 抽出; R10 视频消息录制UI)
 *
 * 职责: 输入栏左侧圆形录制入口按钮, 交互对齐 tdesktop:
 * - 短按: 开始/停止录音 (onToggle; 录音中(含锁定)点击=停止并发送, 语义不变)
 * - 按住 ≥RECORD_MODE_HOLD_MS (空闲态): 弹出 语音消息/视频消息 切换菜单
 *   (PC 交互: tdesktop 按住语音按钮切换视频消息, survey 09-9; 选定经 onModeChange
 *   上抛, 父级持久化; 录音中长按不响应 — 互斥状态机)
 * - 录制中上滑 ≥60vp: 锁定 (onPanStart/onPanUpdate/onPanEnd; 锁定时松开不结束, 点击发送)
 * - 视频消息录制中: 圆形取景预览 (XComponent surface 就绪经 onPreviewSurfaceReady 上抛,
 *   由父级管线 CameraKit/AVRecorder 绑定; 本组件不持有相机)
 *
 * 互斥状态机 (与父级): recording 由父级持有 (VoiceRecorder/VideoRecorder 单例互斥),
 * mode 决定当前录制类型与按钮图标; 切换菜单仅空闲态可弹出。
 *
 * props:
 * - recording: 是否录音中 (决定 ⏹/🎤 图标与红色态)
 * - timeLabel: 录制时长标签 (如 '12s' / '1:05')
 * - locked: 上滑锁定态 (传给状态条)
 * - mode: 当前录制类型 ('voice'|'video'; 默认 'voice' 兼容旧调用方)
 * - onModeChange: 切换菜单选定后上抛 (父级持久化并切换录音管线)
 * - onPreviewSurfaceReady: 视频预览 XComponent surface 就绪上抛 (父级绑定相机预览)
 * - onToggle: 点击按钮回调 (父级切换录音)
 * - onPressStart / onPressEnd: 长按开始/结束
 * - onPanStart / onPanUpdate / onPanEnd: 垂直滑动接管 (仅向上)
 *
 * 圆形取景预览 (视频消息):
 * - XComponent+CameraKit 仅 arm64 真机可用 (需 CAMERA 权限; x86_64 模拟器无相机,
 *   surface 回调可能永不触发 → 预览区保持占位, 由父级管线决定降级提示);
 * - surfaceId 经 BubbleSurfaceController.onSurfaceCreated 注入 (XComponent.onLoad
 *   内 getXComponentSurfaceId 恒空 — 同 TGVideoBubble 范式), 200ms×10 兜底轮询
 *   (2s 窗口, 范式同 MediaViewer.retrySurfaceId)。
 *
 * 缩放行为: 按钮 36×36vp 圆形 + 4vp 垂直居中 (对齐输入栏行高 44vp); 状态条/预览/菜单浮于按钮上方。
 * 性能: 无列表/动画, 手势事件直接回调。
 */
import { TGVoiceStatusBar } from './TGVoiceStatusBar';
import { BubbleSurfaceController } from '../../message/bubbles/BubbleSurfaceController';
import { SYM_MIC, SYM_CAMERA } from '@tgoh/uicomponents';
import { TGRecordMode, RECORD_MODE_HOLD_MS } from '@tgoh/utils';
import { rs } from '@tgoh/core';

/** XComponent id 实例唯一后缀序号 (多实例并存防 surface id 冲突, 范式同 CallScreen F25) */
let recordSurfaceSeq: number = 0;

@ComponentV2
export struct TGRecordButton {

  @Param recording: boolean = false;
  @Param timeLabel: string = '';
  @Param locked: boolean = false;
  @Param mode: TGRecordMode = 'voice';
  @Param onModeChange: (mode: TGRecordMode) => void = () => {};
  @Param onPreviewSurfaceReady: (surfaceId: string) => void = () => {};
  @Param onToggle: () => void = () => {};
  @Param onPressStart: () => void = () => {};
  @Param onPressEnd: () => void = () => {};
  @Param onPanStart: () => void = () => {};
  @Param onPanUpdate: (event: GestureEvent) => void = () => {};
  @Param onPanEnd: () => void = () => {};
  // pan 是否已向上接管 (onActionStart 仅在识别瞬间回调一次, 向下滑再反向上滑时靠此补触发)
  private panArmed: boolean = false;
  /** 语音/视频切换菜单展开态 (仅空闲态可弹出; 选定/点击按钮/滑动接管/点外部关闭) */
  @Local menuOpen: boolean = false;
  /** 视频预览 surface 是否已就绪 (就绪后隐藏占位图标, 展示相机画面) */
  @Local previewReady: boolean = false;
  /** 视频预览 surface 控制器 (onSurfaceCreated 注入 surfaceId, 范式同 TGVideoBubble) */
  private previewSurfaceCtl: BubbleSurfaceController = new BubbleSurfaceController();
  /** 视频预览 surface 兜底轮询计数 (200ms×10, 2s 窗口) */
  private surfaceRetries: number = 0;
  private surfaceRetryTimer: number = -1;
  /** XComponent id 实例唯一后缀 */
  @Local surfaceIdSuffix: string = '';

  aboutToAppear(): void {
    this.surfaceIdSuffix = 'rec' + String(recordSurfaceSeq++);
    this.previewSurfaceCtl.setOnSurfaceCreatedHandler((surfaceId: string): void => {
      this.handlePreviewSurface(surfaceId);
    });
  }

  aboutToDisappear(): void {
    this.previewSurfaceCtl.setOnSurfaceCreatedHandler(undefined);
    if (this.surfaceRetryTimer >= 0) {
      clearTimeout(this.surfaceRetryTimer);
      this.surfaceRetryTimer = -1;
    }
  }

  /** 预览 surface 就绪 (经控制器 onSurfaceCreated 注入; 上抛父级绑定相机预览) */
  private handlePreviewSurface(surfaceId: string): void {
    if (surfaceId.length === 0) return;
    this.surfaceRetries = 10; // 已就绪, 终止兜底轮询
    this.previewReady = true;
    this.onPreviewSurfaceReady(surfaceId);
  }

  /** surfaceId 空值兜底: onSurfaceCreated 未及回调时 200ms 轮询 getXComponentSurfaceId,
   *  最多 10 次 (2s 窗口, 对齐 TGVideoBubble/MediaViewer); 超时保留占位, 由父级管线降级 */
  private retryPreviewSurface(): void {
    if (this.surfaceRetries >= 10) return;
    this.surfaceRetries++;
    this.surfaceRetryTimer = setTimeout(() => {
      this.surfaceRetryTimer = -1;
      const sid: string = this.previewSurfaceCtl.getXComponentSurfaceId();
      if (sid.length > 0) {
        this.handlePreviewSurface(sid);
      } else {
        this.retryPreviewSurface();
      }
    }, 200) as number;
  }

  /** 滑动接管统一入口: 关切换菜单 + 复位预览就绪标记 + 上抛开始 (幂等, 父级有守卫) */
  private takePanStart(): void {
    this.menuOpen = false;
    this.previewReady = false;
    this.onPanStart();
  }

  build() {
    Stack({ alignContent: Alignment.TopStart }) {
      // 语音/视频切换菜单 (样式对齐 TGSendMenu: pc_header 底/圆角/描边/阴影)
      if (this.menuOpen && !this.recording) {
        Column() {
          Row() {
            SymbolGlyph(SYM_MIC)
              .fontSize(14)
              .fontColor([$r('app.color.pc_text')])
            Text(rs('voice_message', '语音消息'))
              .fontSize(13)
              .fontColor($r('app.color.pc_text'))
              .margin({ left: 6 })
            if (this.mode === 'voice') {
              Text('✓')
                .fontSize(13)
                .fontColor($r('app.color.pc_accent'))
                .margin({ left: 6 })
            }
          }
          .width('100%')
          .height(36)
          .justifyContent(FlexAlign.Center)
          .onClick(() => {
            this.menuOpen = false;
            this.onModeChange('voice');
          })
          .accessibilityText(rs('voice_message', '语音消息'))
          Row() {
            SymbolGlyph(SYM_CAMERA)
              .fontSize(14)
              .fontColor([$r('app.color.pc_text')])
            Text(rs('record_video_msg', '视频消息'))
              .fontSize(13)
              .fontColor($r('app.color.pc_text'))
              .margin({ left: 6 })
            if (this.mode === 'video') {
              Text('✓')
                .fontSize(13)
                .fontColor($r('app.color.pc_accent'))
                .margin({ left: 6 })
            }
          }
          .width('100%')
          .height(36)
          .justifyContent(FlexAlign.Center)
          .onClick(() => {
            this.menuOpen = false;
            this.onModeChange('video');
          })
          .accessibilityText(rs('record_video_msg', '视频消息'))
        }
        .width(140)
        .padding({ top: 4, bottom: 4 })
        .backgroundColor($r('app.color.pc_header'))
        .borderRadius(8)
        .shadow({ radius: 12, color: $r('app.color.pc_shadow') })
        .border({ width: 1, color: $r('app.color.pc_divider') })
        .position({ x: -52, y: -86 })
        .zIndex(10)
      }

      // 视频消息录制: 圆形取景预览 (替代语音状态条; 相机由父级管线经 surfaceId 绑定)
      if (this.mode === 'video' && this.recording) {
        Stack() {
          XComponent({
            id: 'record-video-preview_' + this.surfaceIdSuffix,
            type: XComponentType.SURFACE,
            controller: this.previewSurfaceCtl
          })
            .width('100%')
            .height('100%')
            // onLoad 时刻 surface 尚未创建, getXComponentSurfaceId 恒空 →
            // surfaceId 经控制器 onSurfaceCreated 注入, 此处启动兜底轮询
            .onLoad(() => {
              this.retryPreviewSurface();
            })
          // surface 未就绪前的相机占位 (就绪后由相机画面覆盖)
          if (!this.previewReady) {
            SymbolGlyph(SYM_CAMERA)
              .fontSize(26)
              .fontColor([Color.White])
              .opacity(0.55)
          }
          // 底部录制态胶囊: 时长 + 上滑锁定/点击发送提示 (视觉对齐 TGVoiceStatusBar)
          Row() {
            Text('●')
              .fontSize(10)
              .fontColor($r('app.color.pc_red'))
            Text(this.timeLabel)
              .fontSize(11)
              .fontColor($r('app.color.pc_text'))
              .margin({ left: 4 })
            Text(this.locked ? rs('record_tap_send', '点击发送') : rs('record_lock_hint', '上滑锁定'))
              .fontSize(11)
              .fontColor(this.locked ? $r('app.color.pc_accent') : $r('app.color.pc_text_secondary'))
              .margin({ left: 6 })
              // 胶囊宽 86 (内容最宽约 83vp: ●+时长+提示), 防提示文本换行被圆形 clip 裁切; 超宽时 ellipsis 兜底
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
          .height(22)
          .width(86)
          .justifyContent(FlexAlign.Center)
          .backgroundColor($r('app.color.pc_header'))
          .borderRadius(11)
          .position({ x: 5, y: 68 })
        }
        .width(96)
        .height(96)
        .borderRadius(48)
        .clip(true)
        .backgroundColor($r('app.color.pc_shadow'))
        .position({ x: -30, y: -104 })
      }

      // 录音态提示浮层 (语音模式; 视频模式由上方圆形预览承载计时)
      if (this.recording && this.mode !== 'video') {
        TGVoiceStatusBar({
          timeLabel: this.timeLabel,
          locked: this.locked
        })
      }

      // 圆形录制入口按钮 (36×36 圆 + 4vp 垂直居中; 录音中红色圆底 + 白色停止方块)
      Stack() {
        if (this.recording) {
          Column() {
            Column()
              .width(10)
              .height(10)
              .borderRadius(2)
              .backgroundColor(Color.White)
          }
          .width(20)
          .height(20)
          .justifyContent(FlexAlign.Center)
        } else {
          SymbolGlyph(this.mode === 'video' ? SYM_CAMERA : SYM_MIC)
            .fontSize(17)
            .fontColor([$r('app.color.pc_text_secondary')])
        }
      }
      .width(36)
      .height(36)
      .borderRadius(18)
      .backgroundColor(this.recording ? $r('app.color.pc_red') : $r('app.color.pc_header'))
      .border({ width: this.recording ? 0 : 1, color: $r('app.color.pc_divider') })
      .margin({ top: 4, bottom: 4 })
      .alignContent(Alignment.Center)
      .onClick(() => {
        this.menuOpen = false;
        this.previewReady = false;
        this.onToggle();
      })
      .accessibilityText(this.mode === 'video' ? rs('record_video_recording', '视频消息录制') : rs('record_voice_recording', '语音消息录制'))
        .gesture(
          // 按住(空闲态)→弹语音/视频切换菜单 (PC 交互: tdesktop 按住语音按钮切换视频消息);
          // 录制中长按不响应 (互斥); 不再从长按触发录音 — 录音开始仅经 点击/上滑 两路径,
          // 故 onActionEnd/onActionCancel 不复位父级手势 (防误取消上滑已接管的录音)
          GestureGroup(GestureMode.Parallel,
            LongPressGesture({ repeat: false, duration: RECORD_MODE_HOLD_MS })
              .onAction(() => {
                // 仅空闲态弹切换菜单 (录制中长按不响应 — 互斥状态机);
                // 松手 (onActionEnd) 不关菜单: 用户松手后可点选菜单项
                if (!this.recording) {
                  this.menuOpen = true;
                }
              }),
            PanGesture({ direction: PanDirection.Vertical, distance: 20 })
              .onActionStart((event: GestureEvent) => {
                // 仅向上滑动接管 (向下拖拽忽略, 不触发录音)
                this.panArmed = event.offsetY < 0;
                if (this.panArmed) {
                  this.takePanStart();
                }
              })
              .onActionUpdate((event: GestureEvent) => {
                // onActionStart 只在识别瞬间回调一次: 先向下滑 (offsetY≥0 未接管)
                // 再反向上滑时, 由这里在首次 offsetY<0 补触发接管
                if (!this.panArmed && event.offsetY < 0) {
                  this.panArmed = true;
                  this.takePanStart();
                }
                this.onPanUpdate(event);
              })
              .onActionEnd(() => {
                this.panArmed = false;
                this.onPanEnd();
              })
              .onActionCancel(() => {
                // 滑动被系统打断 → 按松手处理, 防手势状态机卡死
                this.panArmed = false;
                this.onPanEnd();
              })
          )
        )

      // 切换菜单点击外部关闭层 (Block: 自身收点击关菜单, 同时阻塞下层按钮防误触录音;
      // 声明在按钮之后 = z 序位于按钮上方, 命中测试优先于按钮, 菜单开启时点按钮只关菜单不触发录音;
      // 菜单 zIndex(10) 仍高于本层, 菜单项不受阻塞; 范式同 TGComposePanel 发送菜单遮罩)
      if (this.menuOpen && !this.recording) {
        Column()
          .width(400)
          .height(400)
          .position({ x: -200, y: -300 })
          .hitTestBehavior(HitTestMode.Block)
          .onClick(() => {
            this.menuOpen = false;
          })
      }
    }
    .width(36)
    .height(44)
  }
}

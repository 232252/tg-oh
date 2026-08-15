// R64-2a: 自 ui/panels/TGVideoPlayerSurface.ets 迁入 (纯移动)
/**
 * 视频/GIF/videonote 气泡播放态: XComponent + 缓冲指示 + 下载等待进度 + 全屏按钮 + 圆形裁剪。
 * 纯 props 驱动展示组件: surface 生命周期经 BubbleSurfaceController 注入,
 * ⛶ 按钮经 onFullscreen 上抛 (永远=全屏), 点画面经 onSurfaceTap 上抛 (v5: 父组件按
 * 媒体类型分流 — 普通视频/videonote 全屏交接, GIF 取消静音继续小框), 播放器订阅/下载
 * 编排由父级 TGVideoBubble 持有。
 */
import { BubbleSurfaceController } from './BubbleSurfaceController';
import { rs } from '@tgoh/core';

@ComponentV2
export struct TGVideoPlayerSurface {

  /** XComponent surface 生命周期控制器 (onSurfaceCreated → surfaceId 注入) */
  @Param controller: BubbleSurfaceController = new BubbleSurfaceController();
  /** XComponent id (唯一性由父组件保证: video_ + msg.id) */
  @Param xcId: string = '';
  /** XComponent surfaceId (经 BubbleSurfaceController.onSurfaceCreated 注入, 供父组件就绪判定) */
  @Param surfaceId: string = '';
  /** 视频缓冲中 (播放器 Loading → 缓冲指示; Playing/Ended/Error → 清除) */
  @Param buffering: boolean = false;
  /** 下载等待期 (点击播放后文件未下载完成: 播放 surface 已挂载, 覆盖层显示下载进度, 完成自动起播) */
  @Param downloading: boolean = false;
  /** 下载等待期进度百分比 (0-100; -1=未知大小仅显示动画; 仅 downloading 时有效) */
  @Param downloadPct: number = -1;
  /** R6-9: 迷你进度条 — 当前播放位置 (ms; dur>0 时显示, 底部可拖 seek) */
  @Param posMs: number = 0;
  /** R6-9: 迷你进度条 — 总时长 (ms; 0=未就绪不显示) */
  @Param durMs: number = 0;
  /** R6-9: 迷你进度条拖动/点击 → 父组件 seek (ms) */
  @Param onSeek: (ms: number) => void = () => {};
  /** 视频宽高比 (w/h) */
  @Param aspect: number = 16 / 9;
  /** 圆形视频 (videonote) 圆形蒙版渲染 */
  @Param isVideoNote: boolean = false;
  /** 多选模式: 全屏/点画面让位给行 onClick 切换选中 */
  @Param selectMode: boolean = false;
  /** 全屏/⛶ 按钮 → 打开查看器 */
  @Param onFullscreen: () => void = () => {};
  /** v5 契约 4.1: 点视频画面 (⛶ 按钮之外) 的行为 — 由父组件按媒体类型分流
   *  (普通视频/videonote: 与 ⛶ 同 = 全屏交接; GIF: 取消静音继续小框, 不跳全屏)。
   *  与 onFullscreen 分离: ⛶ 永远是全屏, 画面点击可被 GIF 覆写 (坑 #91) */
  @Param onSurfaceTap: () => void = () => {};
  /** XComponent onLoad 回调 (surfaceId 兜底轮询入口, 由父组件提供) */
  @Param onLoad: () => void = () => {};
  /** ⛶ 全屏按钮点击消费标志: 子 onClick 先于 Stack onClick 执行置位 (ClickEvent 无
   *  stopPropagation, 冒泡双触发时 Stack 侧消费不再重复 onFullscreen — 同 R8-10 范式) */
  private fullscreenTapConsumed: boolean = false;

  build() {
    Stack() {
      XComponent({
        id: this.xcId,
        type: XComponentType.SURFACE,
        controller: this.controller
      })
        .width('100%')
        // R6-7: minHeight 兜底 — aspect 异常 (元数据缺失/极端比) 时高度塌成 1px"一条线"
        .constraintSize({ maxWidth: 430, maxHeight: '60%', minHeight: 96 })
        .aspectRatio(this.aspect)
        .backgroundColor('#000000')
        .onLoad(() => {
          // onLoad 回调内 getXComponentSurfaceId() 恒为空 (surface 尚未就绪),
          // surfaceId 经 BubbleSurfaceController.onSurfaceCreated 注入 (同 PiPService 范式);
          // 兜底: surfaceId 未就绪时 100ms 轮询 ≤3 次 (个别机型回调晚到)
          this.onLoad();
        })

      // 视频缓冲/下载等待指示 (播放器 Loading 或点击播放后下载中 → 显示; Playing/Ended/Error → 清除);
      // 下载等待期追加实时进度百分比 (体验级流式等待期反馈, 复用 MediaStore 任务进度回调);
      // 纯指示遮罩 HitTestMode.None: 缓冲期间点画面不吞点击 (打开查看器仍可用)
      if (this.buffering || this.downloading) {
        Column({ space: 6 }) {
          LoadingProgress().width(28).height(28).color(Color.White)
          if (this.downloading && this.downloadPct >= 0) {
            Text(this.downloadPct + '%')
              .fontSize(11)
              .fontColor(Color.White)
          }
        }
        .width('100%')
        .constraintSize({ maxWidth: 430, maxHeight: '60%' })
        .aspectRatio(this.aspect)
        .justifyContent(FlexAlign.Center)
        .borderRadius(6)
        .backgroundColor($r('app.color.pc_overlay'))
        .hitTestBehavior(HitTestMode.None)
      }

      // 全屏查看 (视频播放中; 下载等待期隐藏 — 本地路径未就绪, 打开查看器无意义, 且避让取消下载按钮;
      // videonote 隐藏 — 圆形蒙版内右下角无安全位置 (position 左缘锚定必被圆边裁切), 点画面即开查看器)
      if (!this.downloading && !this.isVideoNote) {
        Text('⛶')
          .fontSize(14)
          .fontColor(Color.White)
          .width(32)
          .height(32)
          .textAlign(TextAlign.Center)
          .backgroundColor($r('app.color.pc_overlay'))
          .borderRadius(16)
          // R6-5: 原 .align(Alignment.BottomEnd) 在 Stack 子组件不生效 (落默认 Center);
          // markAnchor 锚定自身右下角 → position 100% 落父容器右下角, offset 内收 8/10vp
          .position({ x: '100%', y: '100%' })
          .markAnchor({ x: '100%', y: '100%' })
          .offset({ x: -8, y: -10 })
          .onClick(() => {
            if (this.selectMode) return;   // 多选模式: 全屏让位给切换选中
            // 置位消费标志: Stack onClick 冒泡双触发时跳过重复 onFullscreen
            this.fullscreenTapConsumed = true;
            this.onFullscreen();
          })
          .accessibilityText(rs('video_fullscreen', '全屏'))
      }

      // R6-9: 迷你进度条 (底部居中, 仅普通视频 + 时长已知 + 非下载等待期) —
      // 原小窗无任何进度/seek 控件 ("没法往回拉"); posMs/durMs 由父组件 progCb 实时喂,
      // 松手/点击才 seek (MediaPlayer.seek 自带流式水位/缓冲期补发)
      if (!this.isVideoNote && !this.downloading && this.durMs > 0) {
        Slider({
          value: Math.min(this.posMs, this.durMs),
          min: 0,
          max: Math.max(1, this.durMs),
          style: SliderStyle.OutSet,
        })
          .width('86%')
          .height(16)
          .trackThickness(3)
          .selectedColor(Color.White)
          .trackColor('#59FFFFFF')
          .blockColor(Color.White)
          .onChange((v: number, mode: SliderChangeMode) => {
            if (mode === SliderChangeMode.End || mode === SliderChangeMode.Click) {
              this.onSeek(v);
            }
          })
          .position({ x: '50%', y: '100%' })
          .markAnchor({ x: '50%', y: '100%' })
          .offset({ y: -6 })
          .accessibilityText(rs('player_progress', '播放进度'))
      }
    }
    // 圆形视频 (videonote) 圆形蒙版渲染
    .width(this.isVideoNote ? 180 : '100%')
    .constraintSize({ maxWidth: 430, maxHeight: '60%' })
    .aspectRatio(this.isVideoNote ? 1 : this.aspect)
    .borderRadius(this.isVideoNote ? 90 : 0)
    .clip(this.isVideoNote)
    // 点击视频画面 → 父组件分流 (v5: 普通视频/videonote 打开查看器; GIF 取消静音继续小框)
    .onClick(() => {
      // ⛶ 按钮已处理本次点击 → 消费标志不再重复触发 (子先于父执行置位)
      if (this.fullscreenTapConsumed) {
        this.fullscreenTapConsumed = false;
        return;
      }
      if (this.selectMode) return;   // 多选模式: 点画面让位给切换选中
      this.onSurfaceTap();
    })
  }
}

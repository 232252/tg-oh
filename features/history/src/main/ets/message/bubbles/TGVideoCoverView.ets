// R64-2a: 自 ui/panels/TGVideoCoverView.ets 迁入 (纯移动)
/**
 * 视频/GIF/videonote 气泡封面态: 缩略图/黑占位 + 播放钮 + 下载进度层 + 时长角标 + 圆角裁剪。
 * 纯 props 驱动展示组件 (缩略图降采样/圆形蒙版原样保留), 点击播放经 onPlay 上抛,
 * 下载编排/播放器订阅由父级 TGVideoBubble 持有。
 */
import { formatDuration } from '@tgoh/utils';
import { toFileUri } from '@tgoh/utils';
import { SYM_PLAY } from '@tgoh/uicomponents';
import { rs } from '@tgoh/core';

@ComponentV2
export struct TGVideoCoverView {

  /** 视频缩略图本地路径 (空 → 黑色占位) */
  @Param thumb: string = '';
  /** 视频下载中 */
  @Param loading: boolean = false;
  /** 视频下载进度百分比 (0-100; -1=未知大小仅显示动画) */
  @Param pct: number = -1;
  /** 视频时长 (ms, 与 formatDuration 调用原样透传) */
  @Param duration: number = 0;
  /** 圆形视频 (videonote) 圆形蒙版渲染 */
  @Param isVideoNote: boolean = false;
  /** 视频宽高比 (w/h) */
  @Param aspect: number = 16 / 9;
  /** 多选模式: 播放让位给行 onClick 切换选中 */
  @Param selectMode: boolean = false;
  /** 点击播放按钮 (父组件编排: 下载 → 挂载 surface → 播放) */
  @Param onPlay: () => void = () => {};

  build() {
    Stack() {
      // 视频封面 (缩略图, 无则黑色占位)
      if (this.thumb.length > 0) {
        Image(toFileUri(this.thumb))
          .width('100%')
          .constraintSize({ maxWidth: 430, maxHeight: '60%' })
          .aspectRatio(this.aspect)
          .objectFit(ImageFit.Cover)
          .borderRadius(6)
          // 视频封面降采样 (媒体上限 430vp, 2x DPI → 840px 预算)
          .sourceSize({ width: 840, height: 840 })
      } else {
        Column()
          .width('100%')
          .constraintSize({ maxWidth: 430, maxHeight: '60%' })
          .aspectRatio(this.aspect)
          .backgroundColor($r('app.color.pc_chat_bg_start'))
          .borderRadius(6)
      }
      // 播放按钮
      Column() {
        SymbolGlyph(SYM_PLAY).fontSize(36).fontColor([Color.White])
      }
      .width('100%')
      .constraintSize({ maxWidth: 430, maxHeight: '60%' })
      .aspectRatio(this.aspect)
      .justifyContent(FlexAlign.Center)
      .borderRadius(6)
      .onClick(() => {
        if (this.selectMode) return;   // 多选模式: 播放让位给切换选中
        this.onPlay();
      })
      .accessibilityText(rs('play', '播放'))

      // 视频下载中进度覆盖层 (点击播放后未完成时显示百分比)
      if (this.loading) {
        Column({ space: 6 }) {
          LoadingProgress().width(22).height(22).color(Color.White)
          Text(this.pct >= 0 ? this.pct + '%' : rs('downloading', '下载中'))
            .fontSize(11)
            .fontColor(Color.White)
        }
        .width('100%')
        .constraintSize({ maxWidth: 430, maxHeight: '60%' })
        .aspectRatio(this.aspect)
        .justifyContent(FlexAlign.Center)
        .borderRadius(6)
        .backgroundColor($r('app.color.pc_overlay'))
      }

      // 时长角标 (仅普通视频/GIF; videonote 圆形蒙版内无安全角位 — 180vp 圆内右上角
      // 被圆边裁掉大半个角标, tdesktop 圆片不画时长角标 history_view_gif.cpp:719-720,
      // 同播放态剩余时间角标对 videonote 隐藏的理由)
      if (!this.isVideoNote) {
        Text(formatDuration(this.duration))
          .fontSize(11)
          .fontColor(Color.White)
          .backgroundColor($r('app.color.pc_overlay'))
          .borderRadius(8)
          .padding({ left: 6, right: 6, top: 2, bottom: 2 })
          // R6-5: 原 .align(Alignment.TopEnd) 在 Stack 子组件不生效 (落默认 Center);
          // markAnchor 右上角锚定 + position 100%/0 → 父容器右上角, offset 内收 8vp
          .position({ x: '100%', y: 0 })
          .markAnchor({ x: '100%', y: 0 })
          .offset({ x: -8, y: 8 })
          .hitTestBehavior(HitTestMode.None)   // 纯显示角标: 穿透到下方播放层, 不吞点击
      }
    }
    // 圆形视频 (videonote) 封面态圆形蒙版
    .width(this.isVideoNote ? 180 : '100%')
    .constraintSize({ maxWidth: 430, maxHeight: '60%' })
    .aspectRatio(this.isVideoNote ? 1 : this.aspect)
    .borderRadius(this.isVideoNote ? 90 : 0)
    .clip(this.isVideoNote)
  }
}

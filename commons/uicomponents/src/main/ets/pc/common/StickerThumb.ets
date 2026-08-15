/**
 * PC 贴纸缩略图公共纯展示组件 (F24 收敛: pc/history/StickerGrid + pc/settings/StickerGrid 共用)
 *
 * 职责: 已下载的本地缩略图 → Image (降采样), 未下载完成 → emoji 占位。
 * 纯 props 收数据, 无业务逻辑/交互 (hover/点击/动画分支由调用方容器处理)。
 */
import { toFileUri } from '@tgoh/utils';

/** 贴纸缩略图 (webp/静态图 + emoji 占位) */
@ComponentV2
export struct StickerThumbItem {
  /** 缩略图本地路径 (空串 → emoji 占位; 非 file:// 前缀由 toFileUri 补齐) */
  @Param path: string = '';
  /** 占位 emoji (path 空时显示; 空 emoji 由调用方自行兜底, 如 '🎭') */
  @Param emoji: string = '';
  /** 显示尺寸 vp (默认 64, 与两处贴纸网格单元格一致) */
  @Param thumbSize: number = 64;

  build() {
    if (this.path.length > 0) {
      // 已下载: 本地路径 → Image; 缩略图降采样 (64vp → 128px @2x, 与旧两处网格同款)
      Image(toFileUri(this.path))
        .width(this.thumbSize)
        .height(this.thumbSize)
        .objectFit(ImageFit.Contain)
        // sourceSize: 官方语义 — 解码分辨率上限, 超出按比例降采样, 内存按解码尺寸计
        // (缩略图无需原图整张解码, 128px 足够 64vp 显示, 同 PCAvatar:90 口径)
        .sourceSize({ width: 128, height: 128 })
    } else {
      // 未下载完成: emoji 占位 (与旧两处网格同款: 28fp 居中)
      Text(this.emoji)
        .fontSize(28)
        .width(this.thumbSize)
        .height(this.thumbSize)
        .textAlign(TextAlign.Center)
    }
  }
}

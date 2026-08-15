// R64-2a: 自 ui/panels/AlbumCell.ets 迁入 (纯移动)
import { TGMessage, MessageType, createDefaultMessage } from '@tgoh/core';
import { MediaStore } from '@tgoh/core';
import { toFileUri } from '@tgoh/utils';
import { SYM_PLAY } from '@tgoh/uicomponents';

/**
 * 相册单格 (从 AlbumBubble 抽出)
 *
 * 自持缩略图路径 @State + 独立下载: 下载完成只重渲染本格。
 * 原 AlbumBubble 由父级维护 thumbs 数组, 任一格完成 → 整 Grid 重渲染
 * (10 格相册最多 10 次全网格刷新); 拆分后每格独立刷新。
 *
 * - msg: 本格消息 (缩略图加载: 仅 thumbFileId>0 时下载缩略图, 优先级 2; thumbFileId==0 不拉原图)
 * - onOpen: 点击回调 (带当前缩略图路径, 供父级原图下载失败时兜底打开)
 */
@ReusableV2
@ComponentV2
export struct AlbumCell {
  @Param msg: TGMessage = createDefaultMessage(0, '', false);
  @Param onOpen: (thumb: string) => void = () => {};
  /** 本格缩略图本地路径 ('' = 加载中/失败) */
  @Local path: string = '';
  /** 复用过期守卫 */
  private loadSeq: number = 0;

  aboutToAppear(): void {
    this.startLoad();
  }

  /** 复用回用: 重置缩略图按新消息重新加载 (缓存命中同步赋值, 避免闪一帧占位色块) */
  aboutToReuse(): void {
    const m = this.msg;
    const fid = m.thumbFileId > 0 ? m.thumbFileId : 0;
    if (fid > 0 && MediaStore.getInstance().hasLocal(fid)) {
      this.loadSeq++;   // 复用守卫: 缓存命中分支同样递增, 作废旧消息在途下载回调
      this.path = MediaStore.getInstance().getLocalPath(fid);
      return;
    }
    this.path = '';
    this.startLoad();
  }

  private startLoad(): void {
    const m = this.msg;
    // 缩略图优先级 2 (与 MediaBubble 一致, 不挤占用户主动打开的原图下载);
    // thumbFileId==0 时不下原图当缩略图 (对齐 MediaBubble 守卫, 避免把整个原视频拉下来当 180vp 格图)
    const fid = m.thumbFileId > 0 ? m.thumbFileId : 0;
    if (fid <= 0) return;
    const seq = ++this.loadSeq;
    MediaStore.getInstance().download(fid, 2).then((p: string): void => {
      if (seq !== this.loadSeq) return;   // 数据已更换 (复用), 丢弃过期结果
      if (p.length > 0) {
        this.path = p;
      }
    }).catch(() => {
      // 单格失败保留占位色块
    });
  }

  build() {
    Stack() {
      if (this.path.length > 0) {
        Image(toFileUri(this.path))
          .width('100%')
          .aspectRatio(1)
          .objectFit(ImageFit.Cover)
          // 相册格降采样 (格宽 = albumWidth/cols, 2列时最大 180vp → 360px @2x)
          .sourceSize({ width: 360, height: 360 })
      } else {
        Column()
          .width('100%')
          .aspectRatio(1)
          .backgroundColor($r('app.color.pc_chat_bg_start'))
      }
      // 视频角标 (下沉左下: 左上角预留给多选勾选框, 避免 selectMode 下两者重叠)
      if (this.msg.mediaType === MessageType.Video) {
        Row() {
          SymbolGlyph(SYM_PLAY)
            .fontSize(12)
            .fontColor([Color.White])
        }
        .width(22)
        .height(22)
        .justifyContent(FlexAlign.Center)
          .borderRadius(11)
          .backgroundColor($r('app.color.pc_overlay'))
          .position({ x: 4, y: '78%' })
      }
    }
    .width('100%')
    .aspectRatio(1)
    .onClick(() => {
      this.onOpen(this.path);
    })
  }
}

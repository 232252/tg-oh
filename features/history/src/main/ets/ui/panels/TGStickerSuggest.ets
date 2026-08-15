/**
 * 贴纸建议横条
 * 输入框文本为单个 emoji 且最近贴纸中有匹配项时, 输入框上方浮现横条, 点击即发送。
 * 纯展示 + 预览自载 (仿 TGEmojiSuggest 浮层结构):
 * - webp 懒下载本体, webm 懒下载缩略图, tgs 由 StickerAnimView 自行下载播放
 * - 预览未就绪时以贴纸自身 emoji 占位
 * 匹配计算与发送由 Composer 持有。
 */
import { StickerItem } from '@tgoh/core';
import { MediaStore } from '@tgoh/core';
import { StickerAnimView } from '../../pc/history/StickerAnimView';
import { toFileUri } from '@tgoh/utils';

interface StickerSuggestPreview {
  id: string;
  path: string;
}

@ComponentV2
export struct TGStickerSuggest {
  /** 匹配的最近贴纸列表 (emoji 精确匹配) */
  @Param items: StickerItem[] = [];
  /** 点击贴纸回调 (Composer 负责发送 + 清空输入) */
  @Param onPick: (item: StickerItem) => void = () => {};

  @Local previewPaths: StickerSuggestPreview[] = [];
  private previewMap: Map<string, string> = new Map<string, string>();
  /** 组件已销毁 (浮层收起后防在途下载回调写 @State) */
  private disposed: boolean = false;

  aboutToAppear(): void {
    // 浮层随条件渲染反复创建/销毁, 复用实例须重置销毁标记, 否则 visibility 切换后预览永久不下载
    this.disposed = false;
  }

  aboutToDisappear(): void {
    this.disposed = true;
  }

  /** 懒下载预览: webp 本体 / webm 缩略图 (tgs 由 StickerAnimView 内部下载; 失败静默; 幂等) */
  private ensurePreview(item: StickerItem): void {
    if (item.format === 'tgs' || this.previewMap.has(item.id)) return;
    const fid: number = item.format === 'webm' ? item.thumbFileId : item.fileId;
    if (fid <= 0) return;
    MediaStore.getInstance().download(fid, 3).then((p: string) => {
      if (this.disposed || p.length === 0 || this.previewMap.has(item.id)) return;
      // 容量上限 (最近贴纸数量有限, 200 兜底防极端集); 逐出时同步清理 previewPaths 保持一致
      if (this.previewMap.size >= 200) {
        const firstKey = this.previewMap.keys().next();
        if (!firstKey.done) {
          this.previewMap.delete(firstKey.value);
          this.previewPaths = this.previewPaths.filter((pp: StickerSuggestPreview): boolean => pp.id !== firstKey.value);
        }
      }
      const next: StickerSuggestPreview[] = this.previewPaths.filter((pp: StickerSuggestPreview): boolean => pp.id !== item.id);
      next.push({ id: item.id, path: p });
      this.previewMap.set(item.id, p);
      this.previewPaths = next;
    }).catch(() => {});
  }

  private previewOf(id: string): string {
    const p = this.previewMap.get(id);
    return p !== undefined ? p : '';
  }

  build() {
    Column() {
      List({ space: 4 }) {
        ForEach(this.items, (item: StickerItem) => {
          ListItem() {
            Stack() {
              if (item.format === 'tgs') {
                // tgs 动画预览 (rlottie 循环播放, 与 StickerPanel 网格同款)
                StickerAnimView({
                  fileId: item.fileId,
                  mediaWidth: item.width > 0 ? item.width : 512,
                  mediaHeight: item.height > 0 ? item.height : 512,
                  displaySize: 48,
                })
              } else if (this.previewOf(item.id).length > 0) {
                Image(toFileUri(this.previewOf(item.id)))
                  .width(48)
                  .height(48)
                  .objectFit(ImageFit.Contain)
                  // 横条小图降采样 (48vp → 96px @2x, 与 StickerPanel sourceSize 同款思路)
                  .sourceSize({ width: 96, height: 96 })
              } else {
                Text(item.emoji.length > 0 ? item.emoji : '📄')
                  .fontSize(22)
                  .width(48)
                  .height(48)
                  .textAlign(TextAlign.Center)
              }
            }
            .width(56)
            .height(56)
            .borderRadius(8)
            .onClick(() => { this.onPick(item); })
            .onAppear(() => { this.ensurePreview(item); })
          }
        }, (item: StickerItem) => item.id)
      }
      .listDirection(Axis.Horizontal)
      .width('100%')
      .height(56)
      .padding({ left: 6, right: 6 })
      .scrollBar(BarState.Off)
    }
    .width('100%')
    .backgroundColor($r('app.color.pc_header'))
    .borderRadius(10)
    .shadow({ radius: 16, color: $r('app.color.pc_shadow'), offsetY: 4 })
    .border({ width: 1, color: $r('app.color.pc_divider') })
    .position({ x: 8, y: -62 })
  }
}

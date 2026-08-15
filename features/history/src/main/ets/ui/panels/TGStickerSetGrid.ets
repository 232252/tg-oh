/**
 * 贴纸集详情网格 (从 TGStickerSetDetail.ets 抽出)
 *
 * 职责: 贴纸网格渲染 (LazyForEach 懒加载) + 单格 tgs/静态/emoji 占位 + fileId≤0
 * 拦截 + webp 本体/webm 缩略图预览懒下载缓存。纯 props 收数据 (ds/items/columnsTemplate),
 * 点击经 onSend 上抛。预览下载在单格 onAppear 时懒触发 (仿 TGStickerSuggest,
 * 替代原挂载时全量预下载, 免大集首屏卡顿与整网格重建),
 * 组件销毁后丢弃在途下载回调。LazyForEach 键与预览缓存键统一走 keyOf
 * (正常取 sticker.id; 缺失/重复时按 item 引用兜底唯一化), 保证键唯一稳定且两侧对齐。
 */
import { MediaStore, rs } from '@tgoh/core';
import { toFileUri } from '@tgoh/utils';
import { StickerAnimView } from '../../pc/history/StickerAnimView';
import { SetPreviewPath, SetStickerDataSource, SetStickerItem } from './StickerSetData';

/** 贴纸集详情网格 (懒加载数据源; 空集 → 暂无贴纸占位) */
@ComponentV2
export struct TGStickerSetGrid {

  /** 懒加载数据源 (grid) */
  @Param ds: SetStickerDataSource = new SetStickerDataSource();
  /** 贴纸列表 (空 = 暂无贴纸占位; @Prop 使父级变更下传, 单格 onAppear 懒下载预览) */
  @Param items: SetStickerItem[] = [];
  /** 网格列模板 (由父级按面板宽编排, '1fr ' × 列数; @Prop 使列数自适应下传) */
  @Param columnsTemplate: string = '';
  /** 点击贴纸 → 发送 (父级回调) */
  @Param onSend: (item: SetStickerItem) => void = () => {};

  /** key→path 索引 (O(1) 取预览; key 由 keyOf 统一生成, 与 LazyForEach 键对齐) */
  private previewMap: Map<string, string> = new Map<string, string>();
  /** @State 数组驱动预览重渲染 (同 StickerPanel 模式) */
  @Local previewPaths: SetPreviewPath[] = [];
  /** 组件已销毁 (面板收起后防在途下载回调写 @State) */
  private disposed: boolean = false;
  /** 已占用的键集合 (防缺失/重复 sticker id 撞键, 保证 LazyForEach 键唯一) */
  private usedKeys: Set<string> = new Set<string>();
  /** item → 兜底键 (缺失/重复 id 时分配; 同一 item 幂等, 保证键跨重绘稳定) */
  private keyByItem: Map<SetStickerItem, string> = new Map<SetStickerItem, string>();
  /** 兜底键自增序号 */
  private keySeq: number = 0;

  aboutToAppear(): void {
    this.disposed = false;
  }

  aboutToDisappear(): void {
    this.disposed = true;
  }

  /** 网格统一键: 正常取 sticker.id (TDLib 同集内唯一); id 缺失 (parseStickers 对无 id
   * 字段返回 'undefined'/'null'/空串) 或与其他贴纸重复 (int64 经 JSON number 精度丢失碰撞)
   * 时, 按 item 引用兜底唯一化。LazyForEach keyGenerator 与预览缓存键共用,
   * 保证键唯一稳定且两侧对齐 (同一 item 幂等, 重复调用返回同一键) */
  private keyOf(item: SetStickerItem): string {
    const cached = this.keyByItem.get(item);
    if (cached !== undefined) return cached;
    const id = item.id;
    if (id.length > 0 && id !== 'undefined' && id !== 'null' && !this.usedKeys.has(id)) {
      this.usedKeys.add(id);
      this.keyByItem.set(item, id);
      return id;
    }
    this.keySeq += 1;
    const k = id + '_' + this.keySeq;
    this.keyByItem.set(item, k);
    return k;
  }

  /** 单格懒下载预览: webp 下本体, webm 下缩略图 (tgs 由 StickerAnimView 内部下载; 失败静默; 幂等) */
  private ensurePreview(item: SetStickerItem): void {
    if (item.format === 'tgs' || this.previewMap.has(this.keyOf(item))) return;
    const fid = item.format === 'webm' ? item.thumbFileId : item.fileId;
    if (fid <= 0) return;
    MediaStore.getInstance().download(fid, 3).then((p: string) => {
      if (this.disposed || p.length === 0 || this.previewMap.has(this.keyOf(item))) return;
      this.cachePreview(this.keyOf(item), p);
    }).catch(() => {});
  }

  /** 写入预览缓存 (上限 500; 逐出最旧时同步清理 previewPaths, 保持 @State 与索引一致) */
  private cachePreview(id: string, path: string): void {
    if (this.previewMap.has(id)) return;
    if (this.previewMap.size >= 500) {
      const firstKey = this.previewMap.keys().next();
      if (!firstKey.done) {
        this.previewMap.delete(firstKey.value);
        this.previewPaths = this.previewPaths.filter((pp: SetPreviewPath) => pp.id !== firstKey.value);
      }
    }
    this.previewMap.set(id, path);
    const next: SetPreviewPath[] = this.previewPaths.filter((pp: SetPreviewPath) => pp.id !== id);
    next.push({ id: id, path: path });
    this.previewPaths = next;
  }

  private previewOf(id: string): string {
    const p = this.previewMap.get(id);
    return p !== undefined ? p : '';
  }

  /** 单格预览路径 (已下载 webp/webm 缩略图路径, 未就绪空串; 供 @Builder 内联调用, 避免局部声明) */
  private previewPathOf(item: SetStickerItem): string {
    return this.previewOf(this.keyOf(item));
  }

  /** 单格占位 emoji (预览未就绪时展示; 空 emoji 回退文件符) */
  private previewEmojiOf(item: SetStickerItem): string {
    return item.emoji.length > 0 ? item.emoji : '📄';
  }

  /** 贴纸预览: 已下载 webp 显示图片, 否则 emoji 占位 */
  @Builder
  stickerPreview(item: SetStickerItem) {
    if (this.previewPathOf(item).length > 0) {
      Image(toFileUri(this.previewPathOf(item)))
        .width(64)
        .height(64)
        .objectFit(ImageFit.Contain)
        .sourceSize({ width: 128, height: 128 })
    } else {
      Text(this.previewEmojiOf(item))
        .fontSize(26)
        .width(64)
        .height(64)
        .textAlign(TextAlign.Center)
    }
  }

  build() {
    if (this.items.length === 0) {
      Column() {
        Text(rs('sticker_none', '暂无贴纸'))
          .fontSize(14)
          .fontColor($r('app.color.pc_text_hint'))
      }
      .width('100%')
      .height(300)
      .justifyContent(FlexAlign.Center)
    } else {
      Grid() {
        LazyForEach(this.ds, (item: SetStickerItem) => {
          GridItem() {
            if (item.format === 'tgs') {
              // tgs 动画预览 (rlottie 循环播放)
              StickerAnimView({
                fileId: item.fileId,
                mediaWidth: item.width > 0 ? item.width : 512,
                mediaHeight: item.height > 0 ? item.height : 512,
                displaySize: 64,
              })
            } else {
              // webp 本体 / webm 缩略图 (onAppear 懒下载; 未就绪时 emoji 占位)
              this.stickerPreview(item)
            }
          }
          .width(72)
          .height(72)
          .borderRadius(8)
          .onAppear(() => {
            // 进入可视区才触发该格预览下载 (懒加载网格只下载可见格, 大集不整网格预下载)
            this.ensurePreview(item);
          })
          .onClick(() => {
            // fileId 缺失 (parseStickers 对无 file 字段返回 0) → sendSticker(0) 会静默失败, 拦截并提示
            if (item.fileId <= 0) {
              this.getUIContext().getPromptAction().showToast({ message: rs('stickergrid_unavailable', '贴纸不可用') });
              return;
            }
            this.onSend(item);
          })
        }, (item: SetStickerItem) => this.keyOf(item))
      }
      .columnsTemplate(this.columnsTemplate)
      .columnsGap(4)
      .rowsGap(4)
      .width('100%')
      .height(300)
      .padding(10)
      .scrollBar(BarState.Off)
      .cachedCount(8)
    }
  }
}

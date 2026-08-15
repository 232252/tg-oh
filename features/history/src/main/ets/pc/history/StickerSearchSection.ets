/**
 * StickerPanel 贴纸搜索模式 (从 StickerPanel.ets 抽出)
 *
 * 职责: 搜索框 + 热门贴纸市场列表 + 贴纸包搜索结果 / emoji 贴纸结果视图。
 * 纯 props 收数据, 搜索输入/返回/安装卸载/发送等动作经回调上抛。
 */
import { hasEmoji } from './StickerPanelUtil';
import { SearchSetResult, StickerDataSource, StickerItem, rs } from '@tgoh/core';
import { StickerWebmPlayer } from './StickerWebmPlayer';
import { StickerGrid } from './StickerGrid';
import { SYM_CHECKMARK, SYM_STORAGE } from '@tgoh/uicomponents';
import { deviceInfo } from '@kit.BasicServicesKit';
import { TGStickerSetDetail } from '../../ui/panels/TGStickerSetDetail';
import { SetStickerItem } from '../../ui/panels/StickerSetData';

/** 命中词高亮分段 (ChatSearchResults.highlightParts 同款) */
interface HighlightPart {
  text: string;
  hit: boolean;
}

/**
 * 贴纸包搜索结果数据源 (契约 §2.1.D: 数据量可能 >50 的列表必须 LazyForEach —
 *  searchStickerSets 未传 limit, TDLib 默认返回 100 条, 全量 ForEach 渲染违规)。
 * 整表替换经 update 同步 (onDataReloaded 重建可视区行; 结果集每次搜索整体替换, 无增量场景)。
 */
export class SearchSetDS implements IDataSource {
  private items: SearchSetResult[] = [];
  private listeners: DataChangeListener[] = [];

  totalCount(): number {
    return this.items.length;
  }

  getData(index: number): SearchSetResult {
    return this.items[index];
  }

  registerDataChangeListener(listener: DataChangeListener): void {
    if (this.listeners.indexOf(listener) >= 0) {
      return;
    }
    this.listeners.push(listener);
  }

  unregisterDataChangeListener(listener: DataChangeListener): void {
    const i: number = this.listeners.indexOf(listener);
    if (i >= 0) {
      this.listeners.splice(i, 1);
    }
  }

  /** 整表替换 (所有写路径收敛于此, 保证 LazyForEach 与父级 @Param searchResults 视图同步) */
  update(list: SearchSetResult[]): void {
    this.items = list;
    for (const l of this.listeners) {
      l.onDataReloaded();
    }
  }
}

/** 贴纸搜索模式视图 (搜索框 + 热门市场 + 搜索/emoji 结果) */
@ComponentV2
export struct StickerSearchSection {
  /** 搜索关键词 (受控 TextInput) */
  @Param searchQuery: string = '';
  /** 搜索进行中 (400ms 防抖期也置位, 不误显"未找到") */
  @Param searching: boolean = false;
  /** 热门贴纸加载中 */
  @Param trendingLoading: boolean = false;
  /** 热门贴纸 (搜索模式空关键词时展示, 贴纸市场) */
  @Param trendingSets: SearchSetResult[] = [];
  /** 贴纸包搜索结果 */
  @Param searchResults: SearchSetResult[] = [];
  /** 贴纸包搜索结果 LazyForEach 数据源 (父级双写同步: searchResults 驱动空态, ds 驱动行渲染) */
  @Param searchResultsDs: SearchSetDS = new SearchSetDS();
  /** emoji 搜索结果贴纸 (长度 0 → 未找到空态) */
  @Param emojiResults: StickerItem[] = [];
  /** emoji 搜索结果数据源 (独立数据源, 避免覆盖已安装集网格) */
  @Param emojiDs: StickerDataSource = new StickerDataSource();
  /** webm 播放控制 (emoji 结果网格透传) */
  @Param webmPlayer: StickerWebmPlayer = new StickerWebmPlayer();
  /** 预览路径查询 (透传网格) */
  @Param previewOf: (id: string) => string = (id: string): string => '';
  /** 是否已收藏 (透传网格菜单) */
  @Param isFavorite: (item: StickerItem) => boolean = (item: StickerItem): boolean => false;
  /** 搜索输入 (面板 400ms 防抖) */
  @Param onSearchInput: (v: string) => void = (v: string): void => {};
  /** 返回键 (退出搜索模式) */
  @Param onBack: () => void = (): void => {};
  /** 安装/卸载贴纸包 */
  @Param onToggleInstall: (set: SearchSetResult) => void = (set: SearchSetResult): void => {};
  /** 点击贴纸发送 (emoji 结果网格) */
  @Param onSend: (item: StickerItem) => void = (item: StickerItem): void => {};
  /** 长按/右键 收藏/取消收藏 (emoji 结果网格) */
  @Param onToggleFavorite: (item: StickerItem) => void = (item: StickerItem): void => {};
  /** 长按/右键 复制贴纸 (emoji 结果网格) */
  @Param onCopySticker: (item: StickerItem) => void = (item: StickerItem): void => {};
  /** 长按/右键 打开所属贴纸集 (emoji 结果网格) */
  @Param onOpenSet: (item: StickerItem) => void = (item: StickerItem): void => {};
  /** 贴纸集详情浮层 (bindSheet 窗口级 Sheet 承载, 契约 §3#3: 原 bindContentCover 挂
   *  搜索结果列非窗口根有全屏不显示风险, 面板语义改 Sheet — 与 StickerBubble 同款机制) */
  @Local showDetail: boolean = false;
  /** 详情集 id (SearchSetResult.id = stickerSet.id, int64 字符串透传) */
  @Local detailSetId: string = '';

  /** 搜索结果行点击 → 打开贴纸集详情 (复用 TGStickerSetDetail) */
  private openSetDetail(set: SearchSetResult): void {
    this.detailSetId = set.id;
    this.showDetail = true;
  }

  /** 命中词高亮分段 (大小写不敏感, 首个命中; ChatSearchResults 同款) */
  private highlightTitleParts(title: string): HighlightPart[] {
    const q: string = this.searchQuery.trim();
    if (q.length === 0) {
      return [{ text: title, hit: false }];
    }
    const idx = title.toLowerCase().indexOf(q.toLowerCase());
    if (idx < 0) {
      return [{ text: title, hit: false }];
    }
    const parts: HighlightPart[] = [];
    if (idx > 0) parts.push({ text: title.substring(0, idx), hit: false });
    parts.push({ text: title.substring(idx, idx + q.length), hit: true });
    if (idx + q.length < title.length) {
      parts.push({ text: title.substring(idx + q.length), hit: false });
    }
    return parts;
  }

  /** 详情内点击贴纸即发 (SetStickerItem → 透传的 StickerItem 发送链路) */
  private sendFromSet(item: SetStickerItem): void {
    this.onSend({
      id: item.id,
      fileId: item.fileId,
      thumbFileId: item.thumbFileId,
      setId: '',
      emoji: item.emoji,
      width: item.width,
      height: item.height,
      format: item.format,
    });
    this.showDetail = false;
  }

  /** 贴纸集详情浮层 builder (bindSheet 窗口级 Sheet 承载) */
  @Builder
  stickerSetCover() {
    TGStickerSetDetail({
      setId: this.detailSetId,
      onClose: (): void => { this.showDetail = false; },
      onSend: (item: SetStickerItem): void => { this.sendFromSet(item); }
    })
  }

  /** 平板/2in1 判断 (deviceInfo 设备类型; 契约 §2.1.A 平板 CENTER — TGMediaPanels 同款惯例) */
  private isTabletOr2in1(): boolean {
    const t: string = deviceInfo.deviceType;
    return t === 'tablet' || t === '2in1';
  }

  /** 详情 Sheet 形态 (契约 §2.1.A / §3#3): 手机 LARGE 全屏 (P2 评估: TGStickerSetDetail
   *  卡片定高 420, 超 MEDIUM (~50% 屏高) 裁底 → 改 LARGE 全量容纳, 底栏 分享/复制链接 恒可达);
   *  平板/2in1 CENTER 固定宽 420 (详情面板 92%/max480, 420 内完整容纳) */
  private detailSheetOptions(): SheetOptions {
    if (this.isTabletOr2in1()) {
      return {
        preferType: SheetType.CENTER,
        width: 420,
        showClose: true,
        dragBar: true,
        // 契约 §3 #10: Sheet 关闭 (遮罩/下滑/✕/返回键) 必复位 — $$ 双向绑定已同步, onDisappear 兜底
        onDisappear: () => { this.showDetail = false; }
      };
    }
    return {
      detents: [SheetSize.LARGE],
      showClose: true,
      dragBar: true,
      onDisappear: () => { this.showDetail = false; }
    };
  }

  build() {
    Column() {
      // ===== 贴纸包搜索模式 =====
      Row() {
        Text('‹')
          .fontSize(18)
          .fontColor($r('app.color.pc_accent'))
          .width(30)
          .onClick(() => {
            // 退出搜索 (面板侧停 emoji 结果网格 webm 播放并清空搜索态)
            this.onBack();
          })
          .accessibilityText(rs('back', '返回'))
        TextInput({ placeholder: rs('stickersearch_hint', '搜索贴纸包…'), text: this.searchQuery })
          .layoutWeight(1)
          .height(32)
          .fontSize(13)
          .backgroundColor($r('app.color.pc_bg'))
          .borderRadius(16)
          .onChange((v: string) => { this.onSearchInput(v); })
      }
      .width('100%')
      .padding({ left: 8, right: 8, top: 6 })
      if (this.searching) {
        Text(rs('searching', '搜索中…')).fontSize(12).fontColor($r('app.color.pc_text_hint')).padding(16)
      } else if (this.searchQuery.trim().length === 0) {
        // 贴纸市场 — 空关键词显示热门贴纸
        if (this.trendingLoading) {
          Text(rs('stickersearch_loading_trending', '加载热门贴纸…')).fontSize(12).fontColor($r('app.color.pc_text_hint')).padding(16)
        } else if (this.trendingSets.length === 0) {
          Column() {
            // 图标: 🔥 热门贴纸 无 sys.symbol 等价物, 保留
            Text(rs('stickersearch_trending_title', '🔥 热门贴纸'))
              .fontSize(13)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('app.color.pc_text'))
            Text(rs('stickersearch_failed', '搜索或稍后重试'))
              .fontSize(11)
              .fontColor($r('app.color.pc_text_hint'))
              .margin({ top: 4 })
          }
          .width('100%')
          .layoutWeight(1)
          .justifyContent(FlexAlign.Center)
        } else {
          Column() {
            Row() {
              // 图标: 🔥 热门 无 sys.symbol 等价物, 保留
              Text(rs('stickersearch_trending', '🔥 热门'))
                .fontSize(12)
                .fontWeight(FontWeight.Medium)
                .fontColor($r('app.color.pc_text_secondary'))
                .padding({ left: 12 })
              Blank()
            }
            .width('100%')
            .padding({ top: 4, bottom: 2 })
            List() {
              ForEach(this.trendingSets, (set: SearchSetResult) => {
                ListItem() {
                  Row() {
                    // 左部: 图标 + 标题 → 点击打开贴纸集详情 (与右按钮分开挂 onClick,
                    // 结构上隔离为唯一无冒泡目标的路径, 避免按钮点击误开详情; 与搜索结果行同款)
                    Row() {
                      // ✅/📦 官方标记 → SYM_CHECKMARK / SYM_STORAGE
                      if (set.official) {
                        SymbolGlyph(SYM_CHECKMARK)
                          .fontSize(14)
                          .fontColor([$r('app.color.pc_text_secondary')])
                      } else {
                        SymbolGlyph(SYM_STORAGE)
                          .fontSize(14)
                          .fontColor([$r('app.color.pc_text_secondary')])
                      }
                      Text(set.title)
                        .fontSize(13)
                        .fontColor($r('app.color.pc_text'))
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                        .layoutWeight(1)
                        .margin({ left: 4 })
                    }
                    .layoutWeight(1)
                    .height('100%')
                    .onClick(() => { this.openSetDetail(set); })
                    Text(set.installed ? rs('remove', '移除') : rs('add', '添加'))
                      .fontSize(12)
                      .fontColor(set.installed ? $r('app.color.pc_text_secondary') : $r('app.color.pc_accent'))
                      .onClick(() => { this.onToggleInstall(set); })
                  }
                  .width('100%')
                  .height(42)
                  .padding({ left: 12, right: 12 })
                }
              }, (set: SearchSetResult) => set.id)
            }
            .layoutWeight(1)
            .divider({ strokeWidth: 0.5, color: $r('app.color.pc_divider') })
          }
          .width('100%')
          .layoutWeight(1)
        }
      } else if (hasEmoji(this.searchQuery.trim())) {
        // 按 emoji 搜贴纸 → 贴纸网格 (替代贴纸包列表)
        if (this.emojiResults.length === 0) {
          Column() {
            Text(rs('stickersearch_no_match', '未找到匹配的贴纸'))
              .fontSize(12)
              .fontColor($r('app.color.pc_text_hint'))
          }
          .width('100%')
          .layoutWeight(1)
          .justifyContent(FlexAlign.Center)
        } else {
          StickerGrid({
            ds: this.emojiDs,
            webmPlayer: this.webmPlayer,
            previewOf: this.previewOf,
            isFavorite: this.isFavorite,
            onSend: this.onSend,
            onToggleFavorite: this.onToggleFavorite,
            onCopySticker: this.onCopySticker,
            onOpenSet: this.onOpenSet,
          })
        }
      } else if (this.searchResults.length === 0) {
        Column() {
          Text(this.searchQuery.trim().length > 0 ? rs('stickersearch_no_pack', '未找到贴纸包') : rs('stickersearch_input_hint', '输入关键词搜索贴纸包'))
            .fontSize(12)
            .fontColor($r('app.color.pc_text_hint'))
        }
        .width('100%')
        .layoutWeight(1)
        .justifyContent(FlexAlign.Center)
      } else {
        List() {
          LazyForEach(this.searchResultsDs, (set: SearchSetResult) => {
            ListItem() {
              Row() {
                // 左部: 图标 + 标题 → 点击打开贴纸集详情 (与右按钮分开挂 onClick,
                // 结构上隔离为唯一无冒泡目标的路径, 避免按钮点击误开详情; TGArchiveBar 同款)
                Row() {
                  // ✅/📦 官方标记 → SYM_CHECKMARK / SYM_STORAGE
                  if (set.official) {
                    SymbolGlyph(SYM_CHECKMARK)
                      .fontSize(14)
                      .fontColor([$r('app.color.pc_text_secondary')])
                  } else {
                    SymbolGlyph(SYM_STORAGE)
                      .fontSize(14)
                      .fontColor([$r('app.color.pc_text_secondary')])
                  }
                  Text() {
                    // 命中词高亮分段渲染 (Span 分段, 与 ChatSearchResults 同款)
                    ForEach(this.highlightTitleParts(set.title), (p: HighlightPart) => {
                      Span(p.text)
                        .fontColor(p.hit ? $r('app.color.pc_accent') : $r('app.color.pc_text'))
                        .fontWeight(p.hit ? FontWeight.Medium : FontWeight.Normal)
                    }, (p: HighlightPart) => p.text + String(p.hit))
                  }
                  .fontSize(13)
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                  .layoutWeight(1)
                  .margin({ left: 4 })
                }
                .layoutWeight(1)
                .height('100%')
                .onClick(() => { this.openSetDetail(set); })
                Text(set.installed ? rs('remove', '移除') : rs('add', '添加'))
                  .fontSize(12)
                  .fontColor(set.installed ? $r('app.color.pc_text_secondary') : $r('app.color.pc_accent'))
                  .onClick(() => { this.onToggleInstall(set); })
              }
              .width('100%')
              .height(42)
              .padding({ left: 12, right: 12 })
            }
          }, (set: SearchSetResult) => set.id)
        }
        .layoutWeight(1)
        .divider({ strokeWidth: 0.5, color: $r('app.color.pc_divider') })
      }
    }
    .width('100%')
    .layoutWeight(1)
    // 搜索结果行点击打开的贴纸集详情浮层 (bindSheet 窗口级 Sheet, 与 StickerBubble 同款;
    // 契约 §3#3: 原 bindContentCover 挂非窗口根有全屏不显示风险)
    .bindSheet($$this.showDetail, () => { this.stickerSetCover(); }, this.detailSheetOptions())
  }
}

/**
 * 贴纸管理设置页的展开贴纸网格 (从 StickerManagerPanel.ets 抽出, 拆分轮 C4)
 *
 * 职责: 已展开贴纸集的缩略图网格渲染 (Grid + LazyForEach 懒加载; 未下载完成显示 emoji 占位)。
 * 纯 props 收数据 (previewOf 查询路径), 无业务逻辑。
 *
 * C7 收官: 原 Flex+ForEach 整表实例化 — 贴纸集上限 120 贴 (Telegram stickerSet 容量),
 * 违反契约 §2.1.D「>50 贴纸列表必须 LazyForEach」; 迁 Grid + IDataSource + 业务 id key
 * (st.id), 高度封顶 5 行, 超出网格内滚动 (与历史贴纸面板 StickerGrid 同型虚拟化)。
 */
import { StickerItem } from './StickerTypes';
import { StickerThumbItem } from '@tgoh/uicomponents';

/** 贴纸集展开网格数据源 (转发 @Param stickers, 键 = st.id 业务 id 稳定唯一) */
class StickerGridDataSource implements IDataSource {
  private items: StickerItem[] = [];
  private listeners: DataChangeListener[] = [];

  totalCount(): number {
    return this.items.length;
  }

  getData(index: number): StickerItem {
    return this.items[index];
  }

  registerDataChangeListener(listener: DataChangeListener): void {
    if (this.listeners.indexOf(listener) < 0) {
      this.listeners.push(listener);
    }
  }

  unregisterDataChangeListener(listener: DataChangeListener): void {
    const i = this.listeners.indexOf(listener);
    if (i >= 0) {
      this.listeners.splice(i, 1);
    }
  }

  /** 全量替换 (@Param stickers 变化时调用; onDataReloaded → 可见项重建) */
  setItems(list: StickerItem[]): void {
    this.items = list;
    this.listeners.forEach((l: DataChangeListener) => l.onDataReloaded());
  }
}

/** 贴纸缩略图网格 (展开的贴纸集内容; 网格虚拟化 + 内部滚动, 120 贴大集不整表实例化) */
@ComponentV2
export struct StickerGrid {
  /** 当前展开贴纸集的贴纸列表 */
  @Param stickers: StickerItem[] = [];
  /** 贴纸缩略图本地路径查询 (空=未下载完成, 显示 emoji 占位) */
  @Param previewOf: (id: number) => string = (id: number): string => '';
  /** 展开网格最大可视高 (5 行 × 84vp; 超出网格内滚动 — 大贴纸集不撑爆页面行高) */
  private static readonly GRID_MAX_H: number = 420;
  /** 单元格节距 (76 贴纸 + 8 间隙, 与 rowsGap/columnsGap 一致) */
  private static readonly CELL_PITCH: number = 84;
  /** 列数估算 (repeat(auto-fill) 实际列数随宽度; 仅用于高度封顶估算, 偏差只影响空白余量) */
  private static readonly COLS_EST: number = 4;

  private ds: StickerGridDataSource = new StickerGridDataSource();

  aboutToAppear(): void {
    this.ds.setItems(this.stickers);
  }

  /** 展开其他贴纸集 → @Param stickers 新数组 → 数据源整表替换 */
  @Monitor('stickers')
  onStickersChanged(): void {
    this.ds.setItems(this.stickers);
  }

  build() {
    Grid() {
      LazyForEach(this.ds, (st: StickerItem) => {
        GridItem() {
          Column() {
            // 公共缩略图组件: 已下载 → 图片, 否则 emoji 占位 (无关联 emoji → '🎭' 兜底)
            StickerThumbItem({
              path: this.previewOf(st.id),
              emoji: st.emoji.length > 0 ? st.emoji : '🎭',
            })
          }
          .width(76)
          .height(76)
        }
      }, (st: StickerItem) => String(st.id))
    }
    // repeat(auto-fill, 84vp): 按可用宽度自动填充列数, 单元格节距与旧 Flex 换行一致 (自适应不丢)
    .columnsTemplate('repeat(auto-fill, 84vp)')
    .rowsGap(8)
    .columnsGap(8)
    .width('100%')
    .height(Math.min(StickerGrid.GRID_MAX_H,
      Math.ceil(this.stickers.length / StickerGrid.COLS_EST) * StickerGrid.CELL_PITCH))
    .padding({ left: 12, right: 12, top: 4, bottom: 8 })
    .scrollBar(BarState.Off)
    // 预渲染两行, 滑动不白块
    .cachedCount(6)
  }
}

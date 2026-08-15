import { WallpaperItem, colorToHex, hasFillColor } from './WallpaperItem';
import { toFileUri } from '@tgoh/utils';
import { MediaStore, rs } from '@tgoh/core';


 /**
 * 云端壁纸网格 (自 WallpaperPanel 拆出; R54 F30: Flex wrap + ForEach → Grid + LazyForEach 渲染面分页)。
 * 缩略图/渐变回退渲染 + 选中描边 + 右上角删除 ✕; 数据与动作经 props/回调注入。
 *
 * 分页语义 (降级说明): TDLib getInstalledBackgrounds (tl:15352) 一次性全量返回、无 offset 分页,
 * 服务端无法分页拉取 → 「分页加载」降级为渲染面分页: 数据源持有全量列表 + 可见窗口,
 * 初始仅 PAGE_SIZE 条进入渲染 (首屏填充至撑满视口), onReachEnd 触底递增窗口。
 * LazyForEach 虚拟化: 视口外条目不建节点, 大列表 (数百张) 滚动不卡。
 */


/**
 * 云端壁纸 LazyForEach 数据源 (R44 渲染面虚拟化范式; MembersDataSource/TransferMemberDataSource 同型)。
 * - 全量数据已在本端 (getInstalledBackgrounds 无 offset), 分页=可见窗口递增 (setItems 后仅前 N 条渲染)
 * - 全量替换 (加载/搜索/删除/重置) 走 setItems; 窗口递增走 increaseVisible (封顶返回 false 停更)
 * - 就地突变 (缩略图合并 stripThumbMerges / 选中态刷新) 走 notify — LazyForEach 项仅在数据
 *   通知时才重建, props 直推不触发重建 (SharedMediaGrid thumbTick 同向经验)
 */
export class WallpaperCloudDataSource implements IDataSource {
  private items: WallpaperItem[] = [];
  /** 可见窗口大小 (仅前 visible 条进入渲染; setItems 时由调用方给初值) */
  private visible: number = 0;
  private listeners: DataChangeListener[] = [];

  totalCount(): number {
    return this.visible;
  }

  getData(index: number): WallpaperItem {
    return this.items[index];
  }

  registerDataChangeListener(listener: DataChangeListener): void {
    // 重复注册去重 (if/else 重建窗口期 LazyForEach 可能对同一实例重复注册, 对齐 HistoryDataSource)
    if (this.listeners.indexOf(listener) >= 0) {
      return;
    }
    this.listeners.push(listener);
  }

  unregisterDataChangeListener(listener: DataChangeListener): void {
    const idx = this.listeners.indexOf(listener);
    if (idx >= 0) {
      this.listeners.splice(idx, 1);
    }
  }

  /** 当前可见窗口大小 (面板首屏填充/续页判定用) */
  visibleCount(): number {
    return this.visible;
  }

  /** 全量替换 (加载完成/搜索插入/删除/重置), 窗口重置为入参值 (越界钳制到全量) */
  setItems(items: WallpaperItem[], visible: number): void {
    this.items = items;
    this.visible = Math.min(items.length, Math.max(0, visible));
    for (const l of this.listeners) {
      l.onDataReloaded();
    }
  }

  /** 窗口递增一页 (onReachEnd 续页); 返回是否实际增加 (已达全量 → false, 调用方停更) */
  increaseVisible(step: number): boolean {
    const next = Math.min(this.items.length, this.visible + step);
    if (next === this.visible) {
      return false;
    }
    this.visible = next;
    for (const l of this.listeners) {
      l.onDataReloaded();
    }
    return true;
  }

  /** 窗口一次设置到目标值 (首屏填充用 — 大窗口多页一次补齐, 单次通知防逐页重建) */
  setVisible(n: number): void {
    const next = Math.min(this.items.length, Math.max(0, n));
    if (next === this.visible) {
      return;
    }
    this.visible = next;
    for (const l of this.listeners) {
      l.onDataReloaded();
    }
  }

  /** 就地突变后通知重渲染 (item 对象属性被改 — 缩略图合并清 documentPath / 选中描边刷新) */
  notify(): void {
    for (const l of this.listeners) {
      l.onDataReloaded();
    }
  }
}


/**
 * 云端壁纸单项 (H-09 hover 放大预览, StickerGrid 同款模式)
 * 独立组件: LazyForEach 项内自持 hover 态 (hover 放大随项局部更新, 防整网格重渲染),
 * hover → 1.15x 放大 + 120ms 隐式动画, zIndex 提升浮层不被相邻项遮盖。
 * C7: 补 @ReusableV2 (云端壁纸列表可超 50, 契约 §2.1.D), aboutToReuse 全量重置
 * @Local (hovered/thumbPath) + 重触发缩略图下载。
 */
@ComponentV2
@ReusableV2
struct WallpaperCloudGridItem {
  @Param item: WallpaperItem = {
    id: '', name: '', type: '',
    primaryColor: 0, secondaryColor: 0, rotationAngle: 0,
    documentPath: '', rawType: {},
    isBlurred: false, isMoving: false,
  };
  
  @Param isSelected: boolean = false;
  
  @Param onSelect: (item: WallpaperItem) => void = (item: WallpaperItem): void => {};
  
  @Param onRemove: (item: WallpaperItem) => void = (item: WallpaperItem): void => {};
  @Local hovered: boolean = false;
  
  @Local thumbPath: string = '';
  
  /** 组件销毁守卫 (LazyForEach 滚动回收项/面板关闭后异步回调不再写 @Local, R52 P2-12 同型修复;
   *  aboutToAppear 复位, 滚回视野重新触发下载 — MediaStore 已完成缓存去重, 无重复流量) */
  private disposed: boolean = false;

  /** 缩略图自动下载: 原图未下载 (documentPath 空) 且 parseBackground 保留了文件 id 时,
   *  经 MediaStore 全局队列拉取小图 (自限流/已完成缓存去重, 与面板侧 preload 同 fileId 不重复下载);
   *  失败保持 thumbPath 空 → 渐变占位 (保守兜底, 不阻塞网格渲染) */
  private ensureThumb(): void {
    const fid = this.item.documentFileId ?? 0;
    if (this.item.documentPath.length > 0 || this.thumbPath.length > 0 || fid <= 0) return;
    MediaStore.getInstance().download(fid, 3).then((p: string) => {
      if (this.disposed) return; // 项已销毁 (滚出视野/面板关闭), 不再写 @Local
      if (p.length > 0 && this.thumbPath.length === 0) {
        this.thumbPath = p;
      }
    }).catch(() => {});
  }

  aboutToAppear(): void {
    this.disposed = false;
    this.ensureThumb();
  }

  /** @ReusableV2 复用钩子: @Local 不随复用自动重置 (契约 §2.1.D / REFERENCE §6.1#10) —
   *  清旧项 hover 放大/缩略图残留, 恢复销毁守卫并重触发新项缩略图下载 (MediaStore 缓存去重) */
  aboutToReuse(): void {
    this.hovered = false;
    this.thumbPath = '';
    this.disposed = false;
    this.ensureThumb();
  }

  aboutToDisappear(): void {
    this.disposed = true;
  }

  build() {
    Stack({ alignContent: Alignment.TopEnd }) {
      Column() {
        // 壁纸预览缩略图: 原图已下载 (documentPath) 优先, 否则缩略图下载路径 (thumbPath);
        // fill/pattern 类型回退填充色块 (按类型判定颜色有效性 — 纯黑 0 合法, 值比较会被 falsy 吞,
        // R52 P2-9 同源); 图片壁纸未下载 (类型无颜色语义) 回退占位灰
        if (this.item.documentPath.length > 0 || this.thumbPath.length > 0) {
          Image(toFileUri(this.item.documentPath.length > 0 ? this.item.documentPath : this.thumbPath))
            .width(80)
            .height(120)
            // sourceSize: 官方语义 — 解码分辨率上限, 内存按解码尺寸计; 壁纸原图常为整屏分辨率, 缩略格按显示 2x 解码
            .sourceSize({ width: 160, height: 240 })
            .borderRadius(8)
            .objectFit(ImageFit.Cover)
            .border({
              width: this.isSelected ? 3 : 1,
              color: this.isSelected ? $r('app.color.pc_accent') : $r('app.color.pc_divider'),
            })
        } else if (hasFillColor(this.item)) {
          // fill/pattern: 填充色恒有效 (backgroundTypeFill/Pattern.fill 为 TDLib 必填字段), 渐变或纯色
          Column()
            .width(80)
            .height(120)
            .borderRadius(8)
            .linearGradient(this.item.secondaryColor > 0 ? {
              direction: this.item.rotationAngle > 45 ? GradientDirection.Right : GradientDirection.Bottom,
              colors: [[colorToHex(this.item.primaryColor), 0.0], [colorToHex(this.item.secondaryColor), 1.0]],
            } : undefined)
            .backgroundColor(this.item.secondaryColor === 0 ? colorToHex(this.item.primaryColor) : $r('app.color.empty_list_placeholder'))
            .border({
              width: this.isSelected ? 3 : 1,
              color: this.isSelected ? $r('app.color.pc_accent') : $r('app.color.pc_divider'),
            })
        } else {
          // wallpaper 图片类型且未下载/下载失败: 占位灰 (无颜色语义, 不误用默认色)
          Column()
            .width(80)
            .height(120)
            .borderRadius(8)
            .backgroundColor($r('app.color.empty_list_placeholder'))
            .border({
              width: this.isSelected ? 3 : 1,
              color: this.isSelected ? $r('app.color.pc_accent') : $r('app.color.pc_divider'),
            })
        }
        Text(this.item.name.length > 8 ? this.item.name.substring(0, 8) + '…' : this.item.name)
          .fontSize(10)
          .fontColor($r('app.color.pc_text_hint'))
          .margin({ top: 4 })
          .maxLines(1)
          // 名称宽度收敛到缩略图宽 (8 汉字 + … 在 10fp 下可达 ~90vp, 不限宽会溢入列间沟槽)
          .width(80)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .onClick(() => { this.onSelect(this.item); })

      // 删除入口: 右上角 ✕ (移除已安装壁纸)
      Text('✕')
        .fontSize(11)
        .width(16)
        .height(16)
        .borderRadius(8)
        .textAlign(TextAlign.Center)
        .backgroundColor($r('app.color.pc_divider'))
        .fontColor($r('app.color.pc_text_hint'))
        .margin(4)
        .onClick(() => { this.onRemove(this.item); })
        .accessibilityText(rs('wallpaper_delete', '删除壁纸'))
    }
    .margin(4)
    // H-09: hover 放大预览 (120ms 隐式动画; zIndex 保证浮于相邻项上层)
    .scale(this.hovered ? { x: 1.15, y: 1.15 } : { x: 1, y: 1 })
    .zIndex(this.hovered ? 1 : 0)
    .onHover((h: boolean) => {
      this.hovered = h;
    })
    .animation({ duration: 120, curve: Curve.EaseOut })
  }
}

@ComponentV2
export struct WallpaperCloudGrid {
  /** LazyForEach 数据源 (面板持有; 分页窗口/全量替换/选中与合并刷新均经 ds API 驱动 —
   *  与 SharedMediaGrid.ds 同款面板侧数据源注入) */
  @Param ds: WallpaperCloudDataSource = new WallpaperCloudDataSource();
  
  @Param selectedId: string = '';
  
  @Param onSelect: (item: WallpaperItem) => void = () => {};
  
  @Param onRemove: (item: WallpaperItem) => void = () => {};
  
  /** 触底续页 (面板: ds.increaseVisible(PAGE_SIZE), 封顶由 ds 短路) */
  @Param onLoadMore: () => void = () => {};
  
  /** 网格视口实测尺寸上报 (面板首屏填充/列数计算用) */
  @Param onArea: (w: number, h: number) => void = () => {};
  
  /** 自适应列数 (按实测宽度 88vp/列 — 80 项宽 + 2×4 margin, 与旧 Flex wrap 视觉一致; 余宽留白) */
  @Local cols: number = 4;
  
  /** 上次实测宽度 (防 onAreaChange 尺寸抖动重复改列数) */
  private lastW: number = 0;

  build() {
    Grid() {
      LazyForEach(this.ds, (item: WallpaperItem) => {
        GridItem() {
          WallpaperCloudGridItem({
            item: item,
            isSelected: this.selectedId === item.id,
            onSelect: (it: WallpaperItem): void => { this.onSelect(it); },
            onRemove: (it: WallpaperItem): void => { this.onRemove(it); },
          })
        }
        // 选中/数据刷新经 ds.notify 驱动重建 (LazyForEach 项仅在数据通知时重建,
        // 面板 props 直推不触发 — 与 WallpaperCloudDataSource.notify 注释同源)
      }, (item: WallpaperItem) => item.id)
    }
    .columnsTemplate(this.colTemplate())
    .columnsGap(0)
    .rowsGap(0)
    .width('100%')
    .layoutWeight(1)
    .padding({ left: 10, right: 10 })
    // 预渲染约一行, 滑动不白块 (StickerGrid 同参)
    .cachedCount(8)
    .scrollBar(BarState.Auto)
    .onReachEnd(() => { this.onLoadMore(); })
    // 鸿蒙 API: onAreaChange — 组件尺寸变化回调 (首次布局 + 窗口缩放触发);
    // 陷阱: 首帧宽度未定时不更新列数 (0 跳过), 后续真实宽度到达即自适应
    .onAreaChange((oldV: Area, newV: Area) => {
      const w = newV.width as number;
      const h = newV.height as number;
      if (w > 0 && Math.abs(w - this.lastW) > 1) {
        this.lastW = w;
        const c = Math.max(1, Math.floor(w / 88));
        if (c !== this.cols) {
          this.cols = c;
        }
      }
      this.onArea(w, h);
    })
  }

  /** 88vp 固定列模板 (余宽留白, 与 Flex wrap 右缘留白同视觉) */
  private colTemplate(): string {
    return Array(this.cols).fill('88vp').join(' ');
  }
}

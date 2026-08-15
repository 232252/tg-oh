import { GifItem, GifPreviewPath } from './GifModels';
import { toFileUri } from '@tgoh/utils';
import { MediaStore, rs } from '@tgoh/core';
import { fileIo as fs } from '@kit.CoreFileKit';

/** GIF 网格 LazyForEach 数据源 (配合虚拟化: 大列表只渲染可视区, 原 ForEach 全量渲染滚动卡顿; 同 StickerDataSource 范式) */
class GifDataSource implements IDataSource {
  private items: GifItem[] = [];
  private listeners: DataChangeListener[] = [];

  totalCount(): number {
    return this.items.length;
  }

  getData(index: number): GifItem {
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

  update(items: GifItem[]): void {
    this.items = items;
    for (const l of this.listeners) {
      l.onDataReloaded();
    }
  }

  /** 按 body fileId 定位下标 (增量通知定位用; 未命中 -1 → 调用方跳过通知) */
  indexOf(fileId: number): number {
    return this.items.findIndex((g: GifItem): boolean => g.fileId === fileId);
  }

  /** 单条增量通知 (键 String(fileId) 不变 → LazyForEach 项原地重渲染不重建, Video 播放不中断; 替代整表 onDataReloaded) */
  notifyItemChanged(index: number): void {
    if (index < 0 || index >= this.items.length) return;
    for (const l of this.listeners) {
      l.onDataChange(index);
    }
  }
}

/**
 * GIF 网格 (自 GifPanel 拆出)。
 * 网格 + 加载/空态 + 搜索分页 onReachEnd; 纯展示, 数据与动作经 props/回调注入。
 * 网格预览循环: 项生成 (onAppear) 时惰性下载 GIF 本体 (LazyForEach 虚拟化只生成视口+预渲染窗内项,
 * 滚入视口再经 onVisibleAreaChange 补发重试), mp4/webm 用 Video 静音循环, image/gif 用 Image 原生循环;
 * 本体超 20MB 或本体解码失败 (image/gif onError) 跳过播放, 降级缩略图/占位;
 * 视野外暂停, 离开视口 stop() 释放, 面板销毁停播 (范式同 StickerGrid webm 贴纸)。
 */

/**
 * GIF 网格动画播放控制 (仿 StickerWebmPlayer: 惰性下载本体 + VideoController 复用 + 视野暂停)
 * - GridItem 生成 (onAppear) 即按 fileId 惰性下载 GIF 本体 (虚拟化只生成视口+预渲染窗内项; 下载失败静默或本体超 20MB 时保留缩略图静态兜底)
 * - 下载完成经 onPathsChange 回写 (携带变更 fileId), GifGrid 按项增量通知网格项重求值
 *   (键 String(fileId) 不变 → 项原地重渲染不重建, 其他播放中 Video 不重播; 替代整表 onDataReloaded)
 * - 本体解码失败 (image/gif Image onError → markBodyFailed): 剔除路径/控制器/请求标记并增量通知,
 *   网格回退缩略图/占位 (同 StickerWebmPlayer.markPlayFailed 范式; 有界记录默认不重试, 超限淘汰最早失败项后可重试)
 * - 视野外暂停/回视野恢复; 面板销毁 dispose 使在途下载回调失效 (防写已销毁组件状态)
 */
class GifAnimPlayer {
  /** GIF 本体文件大小上限 (20MB): 超限跳过播放只显缩略图 (防大文件解码压力; F15) */
  private static readonly MAX_BODY_BYTES: number = 20 * 1024 * 1024;
  /** 下载路径数组变更回调 (携带本次变更 fileId 供 GifGrid 定位下标做按项增量通知; 键不变 → Video 不重播) */
  onPathsChange: (paths: GifPreviewPath[], changedFileIds: number[]) => void = () => {};
  /** 已下载路径数组 (fileId→path, 与索引同步镜像后回写回调) */
  private paths: GifPreviewPath[] = [];
  /** fileId→path 索引 */
  private map: Map<number, string> = new Map<number, string>();
  /** 已发起下载的 fileId (防重复/失败静默) */
  private requested: Set<number> = new Set<number>();
  /** GIF 本体 Video 控制器 (按 fileId 复用, GridItem 重建不丢状态) */
  private ctrls: Map<number, VideoController> = new Map<number, VideoController>();
  /** 本体解码失败 fileId (image/gif Image onError 上报; 命中时路径已剔除且 ensureBody 跳过重下; 有界记录, 超限淘汰最早失败项 → 该项可重试) */
  private playFailed: number[] = [];
  /** 面板销毁标记 (防在途下载回调写已销毁组件状态) */
  private disposed: boolean = false;

  private emitPaths(changedFileIds: number[]): void {
    this.onPathsChange(this.paths, changedFileIds);
  }

  /** GIF 本体惰性下载 (项生成/滚入视口时触发; 内部按 fileId 去重防重复下载; 失败静默或本体超 20MB 上限 → 保留缩略图静态兜底) */
  ensureBody(item: GifItem): void {
    if (item.fileId <= 0) return;
    if (this.map.has(item.fileId) || this.requested.has(item.fileId)) return;
    if (this.playFailed.includes(item.fileId)) return;   // 本体解码失败过: 会话内不再重试 (损坏文件重下仍同字节; 有界淘汰后自然获得重试机会)
    this.requested.add(item.fileId);
    MediaStore.getInstance().download(item.fileId, 2).then((p: string) => {
      if (this.disposed) return;   // 面板已销毁: 不再写状态
      if (p.length > 0 && !this.isTooLarge(p)) {
        // 本次变更集合: 新就绪本体 + (命中上限时)被淘汰项, 均需按项增量通知重渲染
        const changedFileIds: number[] = [item.fileId];
        // 同款上限淘汰 (GIF 本体较大, 收紧到 100; 数组/请求标记/控制器同步剔除)
        if (this.map.size >= 100) {
          const firstKey = this.map.keys().next();
          if (!firstKey.done) {
            changedFileIds.push(firstKey.value);
            this.map.delete(firstKey.value);
            this.ctrls.delete(firstKey.value);
            this.requested.delete(firstKey.value);
            this.paths = this.paths.filter((pp: GifPreviewPath) => pp.fileId !== firstKey.value);
          }
        }
        const next: GifPreviewPath[] = this.paths.filter((pp: GifPreviewPath) => pp.fileId !== item.fileId);
        next.push({ fileId: item.fileId, path: p });
        this.paths = next;
        this.map.set(item.fileId, p);
        this.emitPaths(changedFileIds);
      } else {
        // 返回空串(下载失败) 或 本体超 20MB 上限(跳过播放只显缩略图) → 移除请求标记, 允许后续重试/重判
        this.requested.delete(item.fileId);
      }
    }).catch(() => {
      if (this.disposed) return;
      // 下载失败 → 移除请求标记 (防"失败/被淘汰后永不重试")
      this.requested.delete(item.fileId);
    });
  }

  /** 本体解码失败降级 (image/gif Image onError 上报: 剔除路径/控制器/请求标记 + 增量通知 → 网格回退缩略图/占位, 防空白格;
   *  同 StickerWebmPlayer.markPlayFailed 范式; 有界记录, 超限淘汰最早失败项 → 该项经 ensureBody 可重试) */
  markBodyFailed(fileId: number): void {
    if (fileId <= 0 || this.playFailed.includes(fileId)) return;
    // 有界: 与本体缓存索引同上限, 超限淘汰最早失败项 (异常场景防无界累积; 被淘汰项后续可重试)
    if (this.playFailed.length >= 100) {
      this.playFailed = this.playFailed.slice(1);
    }
    this.playFailed = this.playFailed.concat(fileId);
    this.map.delete(fileId);
    this.ctrls.delete(fileId);
    this.requested.delete(fileId);
    this.paths = this.paths.filter((pp: GifPreviewPath) => pp.fileId !== fileId);
    this.emitPaths([fileId]);
  }

  /** 已下载本体大小是否超限 (>20MB 跳过播放只显缩略图; stat 失败按超限处理, 防异常路径播放) */
  private isTooLarge(path: string): boolean {
    try {
      // fs.statSync (官方语义): 同步取文件状态 {size 等}; 文件不存在/不可读抛异常 →
      // catch 按超限处理 (防异常路径进入播放分支)
      return fs.statSync(path).size > GifAnimPlayer.MAX_BODY_BYTES;
    } catch (e) {
      return true;
    }
  }

  /** 已下载本体路径 (未就绪返回空串 → 网格降级缩略图) */
  of(fileId: number): string {
    const p = this.map.get(fileId);
    return p !== undefined ? p : '';
  }

  /** 按 fileId 复用 Video 控制器 (GridItem 重建不丢状态) */
  ctrl(fileId: number): VideoController {
    let c = this.ctrls.get(fileId);
    if (c === undefined) {
      c = new VideoController();
      this.ctrls.set(fileId, c);
    }
    return c;
  }

  /** 视野变化: 滚出暂停, 回到视野恢复 (与贴纸网格 webm 同款暂停逻辑) */
  onVisChanged(fileId: number, isVisible: boolean): void {
    const c = this.ctrls.get(fileId);
    if (c === undefined) return;
    try {
      if (isVisible) {
        c.start();
      } else {
        c.pause();
      }
    } catch (e) {
      // 播放器未就绪/已销毁时忽略
    }
  }

  /** 项离开视口 (含缓存区): 若 Video 在播调 stop() 释放解码资源 (滚出可视区仅 pause, 真正离开才 stop; 回到视野由 onAppear 重建项重播) */
  onDisAppear(fileId: number): void {
    const c = this.ctrls.get(fileId);
    if (c === undefined) return;
    try {
      c.stop();
    } catch (e) {
      // 播放器未就绪/已销毁时忽略
    }
  }

  /** 全部 GIF 暂停 (面板销毁/切搜索时停掉旧网格播放) */
  pauseAll(): void {
    this.ctrls.forEach((c: VideoController) => {
      try {
        c.pause();
      } catch (e) {
        // 忽略
      }
    });
  }

  /** 面板销毁标记 (使在途下载回调不再回写面板状态) */
  dispose(): void {
    this.disposed = true;
  }
}

@ComponentV2
export struct GifGrid {
  /** 当前显示列表 (有搜索词→搜索结果, 否则收藏库; @Monitor('items') 同步进懒加载数据源) */
  @Param items: GifItem[] = [];
  /** 父级缩略图批次就绪信号 (GifPanel.preloadThumbs 每批 previewPaths 提交后自增; @Monitor('reloadTick') 显式触发缩略图就绪扫描按项通知, 不押注父重渲染触发 aboutToUpdate) */
  @Param reloadTick: number = 0;
  /** 加载/搜索中 (显示加载态, 整网格替换) */
  @Param busy: boolean = false;
  /** 分页加载中 (不清空网格/不重建 Grid, 仅底部加载条, 保留滚动位置) */
  @Param appending: boolean = false;
  /** 搜索态 (决定空态文案) */
  @Param searchMode: boolean = false;
  /** 缩略图本地路径查询 (fileId → path; 父级 Map 索引 O(1), 路径就绪经 reloadTick @Monitor 触发就绪扫描后按项增量通知可见) */
  @Param thumbOf: (fileId: number) => string = () => '';
  /** 该 GIF 是否已在收藏库 (按 fileId; 右键菜单文案) */
  @Param isSaved: (g: GifItem) => boolean = () => false;
  /** 收藏/取消收藏 (右键菜单动作) */
  @Param onToggleSave: (g: GifItem) => void = () => {};
  /** 点击 GIF 发送 */
  @Param onSend: (g: GifItem) => void = () => {};
  /** 滚动到底加载更多 (搜索分页) */
  @Param onLoadMore: () => void = () => {};

  /** 缩略图解码失败 fileId (Image onError 记录; 命中时该格显示 🎞 emoji 占位, 防空白格; 经按项增量通知可见) */
  @Local failedThumbs: number[] = [];
  /** GIF 本体惰性下载 + 播放控制 (仿 StickerWebmPlayer: 下载完成回写按项增量通知; 控制器/请求标记/上限淘汰均在播放器内) */
  private player: GifAnimPlayer = new GifAnimPlayer();
  /** GIF 网格懒加载数据源 (LazyForEach 虚拟化: 大列表只渲染可视区, 原 ForEach 全量渲染滚动卡顿; 与 items 同步更新, 见 onItemsChange) */
  private ds: GifDataSource = new GifDataSource();
  /** 已就绪并通知过的缩略图 thumbFileId (增量去重: 就绪扫描只通知新就绪项; items 结构性变化时清空) */
  private notifiedThumbs: Set<number> = new Set<number>();
  /** 缩略图就绪扫描节流定时器 (reloadTick/父重渲染经 120ms 合并, 幂等去重; 结构性 items 变化不走此定时器, 见 onItemsChange) */
  private thumbScanTimer: number = -1;
  /** 面板销毁标记 (使节流扫描/在途下载回写失效) */
  private disposed: boolean = false;

  aboutToAppear(): void {
    // 初始值同步 (@Monitor 不触发于初始化; 列表晚到由 onItemsChange 兜底)
    this.ds.update(this.items);
    // 绑定本体下载完成回写 (按项增量通知: 键 String(fileId) 不变 → 项原地重渲染, Video 不重播; 替代整表 onDataReloaded; 面板销毁后 dispose 使在途回写失效)
    this.player.onPathsChange = (paths: GifPreviewPath[], changedFileIds: number[]): void => {
      for (const fid of changedFileIds) {
        const idx = this.ds.indexOf(fid);
        if (idx >= 0) {
          this.ds.notifyItemChanged(idx);
        }
      }
    };
  }

  aboutToDisappear(): void {
    // 面板销毁: 停掉网格播放 + 作废在途下载回写/节流扫描 (disposed 守卫防写已销毁组件状态)
    this.player.pauseAll();
    this.player.dispose();
    this.disposed = true;
  }

  /**
   * 父级重渲染钩子 (补充, 保留): 缩略图批次就绪已由 reloadTick @Monitor 显式触发,
   * 此处兜底其余父级 @State 变化 (缩略图就绪扫描按项增量通知, 不再整表重载 → 播放中 Video 不中断;
   * 与 onReloadTick 共用 120ms 节流, 幂等合并)
   */
  aboutToUpdate(): void {
    this.scheduleThumbScan();
  }

  /** 记录缩略图解码失败 (Image onError; 去重记录 + 按项增量通知重渲染为 🎞 占位; 不整表重载 → 其他播放中 Video 不中断;
   *  数据源与 items 同步, 直接按 items 下标通知) */
  private markThumbFailed(fileId: number): void {
    if (!this.failedThumbs.includes(fileId)) {
      // 有界: 与缩略图索引同上限, 超限淘汰最早 (防搜索翻页后无界累积)
      if (this.failedThumbs.length >= 500) {
        this.failedThumbs = this.failedThumbs.slice(1);
      }
      this.failedThumbs = this.failedThumbs.concat(fileId);
      // 按项增量通知 (thumbFileId 定位下标; 已切换列表未命中则跳过)
      const idx = this.items.findIndex((g: GifItem): boolean => g.thumbFileId === fileId);
      if (idx >= 0) {
        this.ds.notifyItemChanged(idx);
      }
    }
  }

  /** items 变化 (父级搜索/收藏库更新 = 结构性增删/替换) → 立即同步数据源 (整表重建)
   *  即时生效不节流: 搜索/收藏刷新与 busy 切换同帧到达, 若延后 120ms, Grid 重建首帧从旧数据源取数 → 旧列表闪现;
   *  结构性变化天然低频 (网络往返/用户操作间隔), 无合并收益; 同 StickerPanel/EmojiPanel 结构性路径显式 update 范式
   *  (120ms 节流仅保留给 aboutToUpdate 的非结构性缩略图就绪扫描, 见 thumbScanTimer) */
  @Monitor('items')
  onItemsChange(): void {
    // 列表本身增删/替换: 清空缩略图就绪去重 (新列表项重走就绪扫描)
    this.notifiedThumbs.clear();
    this.ds.update(this.items);
  }

  /** reloadTick 变化 (父级缩略图批次提交完成) → 节流扫描新就绪缩略图按项增量通知 (替代整表重载: 键不变 → 播放中 Video 不中断) */
  @Monitor('reloadTick')
  onReloadTick(): void {
    this.scheduleThumbScan();
  }

  /** 节流扫描新就绪缩略图 → 按项增量通知 (120ms 合并批次; notifiedThumbs 去重防重复通知) */
  private scheduleThumbScan(): void {
    if (this.thumbScanTimer >= 0) return;
    this.thumbScanTimer = setTimeout(() => {
      this.thumbScanTimer = -1;
      if (this.disposed) return;   // 面板已销毁: 扫描无意义
      this.scanReadyThumbs();
    }, 120) as number;
  }

  /** 扫描新就绪缩略图并增量通知 (thumbOf 直读父级 previewMap, 无需父级重渲染; 键 String(fileId) 不变 → 项原地重渲染, 播放中 Video 不中断;
   *  数据源与 items 在 onItemsChange 同步更新, 下标恒一致, 无需再对齐) */
  private scanReadyThumbs(): void {
    for (let i = 0; i < this.items.length; i++) {
      const g = this.items[i];
      if (g.thumbFileId > 0 && this.thumbOf(g.thumbFileId).length > 0 && !this.notifiedThumbs.has(g.thumbFileId)) {
        this.notifiedThumbs.add(g.thumbFileId);
        this.ds.notifyItemChanged(i);
      }
    }
  }

  /** GIF 项右键/长按菜单 (收藏/取消收藏) */
  @Builder
  gifMenu(g: GifItem) {
    Menu() {
      MenuItem({ content: this.isSaved(g) ? rs('gif_unfavorite_btn', '★ 取消收藏') : rs('gif_favorite_btn', '☆ 收藏') })
        .onClick(() => { this.onToggleSave(g); })
    }
  }

  build() {
    Column() {
      if (this.busy) {
        Column() {
          Text(rs('loading', '加载中…'))
            .fontSize(13)
            .fontColor($r('app.color.pc_text_secondary'))
        }
        .width('100%')
        .layoutWeight(1)
        .justifyContent(FlexAlign.Center)
      } else if (this.items.length === 0) {
        // R61 (00-VERIFY P2): 空态加视觉主体 (大图标+文案组), 填充网格区留白,
        // 不再"两行小字贴中留白巨大"
        Column() {
          Text(this.searchMode ? '🔍' : '🎬')
            .fontSize(40)
          Text(this.searchMode ? rs('gif_no_match', '未找到相关 GIF') : rs('gif_no_favorites', '暂无已收藏 GIF'))
            .fontSize(13)
            .fontColor($r('app.color.pc_text_secondary'))
            .margin({ top: 12 })
          if (!this.searchMode) {
            Text(rs('gif_fav_hint', '右键/长按发送的 GIF 可收藏到此处'))
              .fontSize(11)
              .fontColor($r('app.color.pc_text_secondary'))
              .margin({ top: 4 })
          }
        }
        .width('100%')
        .layoutWeight(1)
        .justifyContent(FlexAlign.Center)
      } else {
        // GIF 网格 (3 列, 16:10 等比缩略图; LazyForEach 虚拟化, 大列表滚动不卡)
        Grid() {
          LazyForEach(this.ds, (g: GifItem) => {
            GridItem() {
              Stack() {
                if (this.player.of(g.fileId).length > 0) {
                  // GIF 本体已就绪: 网格预览循环播放 (mp4/webm → Video 静音循环; image/gif → Image 原生循环)
                  // 文档 UI-TDLIB-REBUILD §7.7: animation 小文件可 complete 后 fdSrc —
                  // 此处 path 来自 GifPlayer (MediaStore.download 完成返回), 等价 fdSrc 语义,
                  // 禁止把未下完的空洞 temp 路径喂给 Video (禁令 3)。
                  if (g.mimeType === 'image/gif') {
                    Image(toFileUri(this.player.of(g.fileId)))
                      .width('100%')
                      .height('100%')
                      .objectFit(ImageFit.Cover)
                      .borderRadius(6)
                      // 本体解码失败 (文件损坏/格式不支持): onError 上报剔除路径 → 增量通知重渲染降级缩略图/占位, 防空白格
                      // (同 StickerGrid.ets:124 webm Video.onError → markPlayFailed 范式)
                      .onError(() => { this.player.markBodyFailed(g.fileId); })
                  } else {
                    Video({ src: toFileUri(this.player.of(g.fileId)), controller: this.player.ctrl(g.fileId) })
                      .width('100%')
                      .height('100%')
                      .controls(false)
                      .autoPlay(true)
                      .loop(true)
                      .muted(true)
                      .objectFit(ImageFit.Cover)
                      .borderRadius(6)
                      // 视野外暂停, 回视野恢复 (与贴纸网格 webm 同款暂停逻辑)
                      .onVisibleAreaChange([0.0], (isVisible: boolean, currentRatio: number) => {
                        this.player.onVisChanged(g.fileId, isVisible);
                      })
                  }
                } else if (this.thumbOf(g.thumbFileId).length > 0 && this.failedThumbs.includes(g.thumbFileId)) {
                  // 缩略图解码失败 (Image onError): 🎞 emoji 占位, 防空白格 (GIF 本体就绪后仍会被播放分支替换)
                  Column() {
                    Text('🎞')
                      .fontSize(14)
                  }
                  .width('100%')
                  .height('100%')
                  .backgroundColor($r('app.color.pc_hover'))
                  .borderRadius(6)
                  .justifyContent(FlexAlign.Center)
                } else if (this.thumbOf(g.thumbFileId).length > 0) {
                  Image(toFileUri(this.thumbOf(g.thumbFileId)))
                    .width('100%')
                    .height('100%')
                    .objectFit(ImageFit.Cover)
                    .borderRadius(6)
                    // GIF 缩略图降采样 (面板宽 320, 3列格 ~100vp → 200px @2x)
                    // sourceSize (官方语义): 解码尺寸上限, 解码后缩至该尺寸 — 网格项
                    // 小尺寸解码控内存 (解码内存 ≈ 宽×高×4B, 长列表复用场景必限)
                    .sourceSize({ width: 240, height: 150 })
                    // 解码失败 (文件损坏/格式不支持): 记录 fileId → 重渲为 🎞 emoji 占位
                    .onError(() => { this.markThumbFailed(g.thumbFileId); })
                } else {
                  Column() {
                    Text('GIF')
                      .fontSize(10)
                      .fontColor($r('app.color.pc_text_hint'))
                  }
                  .width('100%')
                  .height('100%')
                  .backgroundColor($r('app.color.pc_hover'))
                  .borderRadius(6)
                  .justifyContent(FlexAlign.Center)
                }
              }
              // 本体下载视口补发: 项真实进入视口时再触发 (预渲染窗内请求失败/未完成 → 滚入视口重试;
              // ensureBody 按 fileId 去重, 已下载/在途自动跳过; 与 Video 视野暂停事件同款写法)
              .onVisibleAreaChange([0.0], (isVisible: boolean, currentRatio: number) => {
                if (isVisible) {
                  this.player.ensureBody(g);
                }
              })
              .width('100%')
              .aspectRatio(1.6)
            }
            .onClick(() => { this.onSend(g); })
            // R43 A2: 补 LongPress 双绑 — 触屏长按弹收藏菜单 (原仅 RightClick, 触屏收藏入口不可达);
            // ResponseType 非位标志不可 RightClick|LongPress 或位或 (R6-09: 恒等 LongPress), 须分两行单值绑定
            // (先例 SearchHistoryList.ets:78-79 同款双绑)
            .bindContextMenu(this.gifMenu(g), ResponseType.RightClick)
            .bindContextMenu(this.gifMenu(g), ResponseType.LongPress)
            .onAppear(() => {
              // 网格项生成时惰性请求 GIF 本体 (builder 内不能放语句, 挂 onAppear);
              // LazyForEach 虚拟化只生成视口+预渲染窗内项 → 任意 GIF 滚入即触发下载播放 (原 idx<8 硬编码
              // 只下载首屏前 8 项, 第 9 项起滚动进视口永不播放; 快速滚动压力由播放器内去重/上限淘汰控制, 同 StickerGrid)
              this.player.ensureBody(g);
            })
            .onDisAppear(() => {
              // 项离开视口 (含缓存区): 若 Video 在播调 stop() 释放解码资源
              this.player.onDisAppear(g.fileId);
            })
          }, (g: GifItem) => String(g.fileId))
        }
        .columnsTemplate('1fr 1fr 1fr')
        .rowsGap(6)
        .columnsGap(6)
        .padding(8)
        .width('100%')
        .layoutWeight(1)
        // 预渲染两行, 滑动不白块 (同 StickerGrid)
        .cachedCount(8)
        .onReachEnd(() => { this.onLoadMore(); })
        // 分页加载中: 不清空网格不重建 Grid (保留滚动位置), 仅底部提示
        if (this.appending) {
          Row() {
            LoadingProgress().width(14).height(14)
            Text(rs('loading', '加载中…'))
              .fontSize(11)
              .fontColor($r('app.color.pc_text_secondary'))
              .margin({ left: 6 })
          }
          .width('100%')
          .justifyContent(FlexAlign.Center)
          .padding({ top: 4, bottom: 6 })
        }
      }
    }
    .width('100%')
    .layoutWeight(1)
  }
}

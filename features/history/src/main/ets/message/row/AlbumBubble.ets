// R64-2a: 自 pc/history/AlbumBubble.ets 迁入 (纯移动)
import { TGMessage, MessageType, MessageStatus, rs } from '@tgoh/core';
import { MediaStore, DownloadError, DownloadErrorCode } from '@tgoh/core';
// 查看器唯一真源 (契约 §2.2 / §4): 相册格点击必须走 MediaViewerSession.open,
// 禁止再经 onOpenViewer → HistoryPanel.openViewerAt 旧链 (W5 侧收口)
import { MediaViewerSession, ViewerItem } from '@tgoh/video'; // R64-V3: 查看器会话迁 @tgoh/video
import { SYM_LOCK, SYM_XMARK, SYM_DOWNLOAD } from '@tgoh/uicomponents';
import { AlbumCell } from '../bubbles/AlbumCell';
import { TGBubbleStatusRow, computeMessageStatusText } from '../meta/TGBubbleStatusRow';
import { TGReactionsRow } from '../meta/TGReactionsRow';
import { isPrivateChat } from './MessageRowResolver';

/**
 * 相册分组气泡 (参照 tdesktop media_grouped)
 * - 相邻同 media_album_id 的图片/视频消息合并为网格 (buildItems 分组)
 * - 缩略图分级加载 (thumbFileId 优先), 点击 → MediaViewerSession.open 全屏查看器
 *   (W34: items=组内全部同类媒体, 未下载项 path='' + fileId>0 合法进列表, 查看器内下载/流式;
 *   原「先下载原图再打开」舍弃 — 点格 ≤300ms 进全屏;
 *   kind 逐项标注 (点照片只翻照片, 视频/GIF 同桶各自标注) — 同 TGVideoBubble/SharedMediaPanel;
 *   path='' && fileId===0 的非点击脏项不入集合, 防 Session.open 整组拒开 (契约 §2.2))
 * - 列数: ≤4 张 2 列, ≥5 张 3 列 (tdesktop 近似)
 * - @Reusable: 复用由框架自动重传参数; 内部仅 downloadingFileId/dlProgress 标记 B3
 *   中央下载按钮在途状态 (回收/进多选复位, 由标记守卫作废在途落定)
 * - 缩略图加载下沉到 AlbumCell (每格独立 @State + 下载, 完成只重渲染本格;
 *   原父级 thumbs 数组驱动整 Grid 重渲染, 10 格相册最多 10 次全网格刷新)。
 * - 行高按组内媒体宽高比动态计算 (PC_03 简化版): 行内取最小宽高比 (夹 [1,2]) → 行高 ∈ [0.5, 1]×格宽;
 *   横图行收缩、竖图/无尺寸行保持正方形; gridHeight 与格行高同源, 多选/选中态不改变网格高度。
 * - B3: 原图未缓存时格中央圆形下载按钮 (点击下载 + 进度弧, 下载中变取消; 与 M8 右上角
 *   小取消按钮共存, 共用 downloadingFileId 标记; 完成后原图缓存即按钮自动消失)
 */
@ReusableV2
@ComponentV2
export struct AlbumBubble {
  @Param msgs: TGMessage[] = [];
  /** 多选模式开关 (selectMode 下点击格子切换选中, 不打开查看器);
   *  @Monitor('selectMode'): 进入多选时清 B3 下载标记, 在途下载由 downloadingFileId 守卫作废 */
  @Param selectMode: boolean = false;
  /** 相册整组是否已全部选中 (selectedIds 为空时的兜底勾选状态) */
  @Param isSelected: boolean = false;
  /** 逐格选中集合 (HistoryPanel.selectedIds; 每格左上角勾选框按格内消息 id 独立判定) */
  @Param selectedIds: Set<number> = new Set<number>();
  /** 多选模式点击格子 → 切换该格消息选中 */
  @Param onToggle: (id: number) => void = () => {};
  /** 点击反应 emoji → 打开反应者列表 (messageId, emoji, customEmojiId 与 TGReactionsRow 契约一致) */
  @Param onReactionClick: (messageId: number, emoji: string, customEmojiId: string) => void = () => {};
  /** 状态行点击路由: 失败重发 (msgId) / 出站已读看读者 (chatId, messageId); 由父级注入 */
  @Param onResend: (msgId: number) => void = () => {};
  /** ✓✓ 已读 → 查看已读者列表 */
  @Param onShowReaders: (chatId: number, messageId: number) => void = () => {};
  /** 相册实际渲染宽度 (Grid onAreaChange 实测; 首帧回退 360 供 gridHeight 初始计算) */
  @Local albumWidth: number = 360;
  /** M8: 正在下载原图的格 (按 tdFileId 标记; >0 时该格叠加取消按钮, 取消/完成/失败/回收后复位) */
  @Local downloadingFileId: number = -1;
  /** B3: 中央按钮下载进度 0-1 (仅 downloadingFileId 对应格下载中有效; 进度弧绘制用) */
  @Local dlProgress: number = 0;
  /** B3: 中央按钮进度弧画布 (下载中挂载; 与 ChatStatsPanel 同范式字段初始化) */
  private dlCtx: CanvasRenderingContext2D = new CanvasRenderingContext2D(new RenderingContextSettings(true));
  /** B3: 下载进度退订函数 (settle/取消/回收/销毁调用, 防复用池监听器泄漏) */
  private dlUnsub: () => void = () => {};
  /** M7: 已揭示 spoiler 的格消息 id 集 (整体赋新 Set 保证 @State 生效; 会话内滚动往返不重置揭示) */
  @Local revealedSpoilers: Set<number> = new Set<number>();
  /** spoiler 揭示状态组级缓存 (组身份 key → 已揭示消息 id 集; 滚动复用换组后按组恢复,
   *  不清空仅上限淘汰最旧: 同实例二次滚回原组仍恢复, 防池化实例长期持有旧组缓存) */
  private spoilerCache: Map<string, Set<number>> = new Map<string, Set<number>>();

  /** 本格是否选中 (优先逐格集合, 集合为空时回退整组 isSelected) */
  private cellChecked(m: TGMessage): boolean {
    if (this.selectedIds.size > 0) return this.selectedIds.has(m.id);
    return this.isSelected;
  }

  private cols(): number {
    return this.msgs.length >= 5 ? 3 : 2;
  }

  /** 实际格宽 = (总宽 - 列间 gap) / 列数 (1fr 分剩余空间; 扣除列间距, 与 Grid columnsTemplate 一致) */
  private cellWidth(): number {
    const c = this.cols();
    const gap = 2; // 与 Grid columnsGap/rowsGap 一致
    return (this.albumWidth - (c - 1) * gap) / c;
  }

  /** 媒体宽高比 (无尺寸信息按 1:1 兜底, 同 StickerBubble.aspect) */
  private mediaAspect(m: TGMessage): number {
    const w = m.mediaWidth;
    const h = m.mediaHeight;
    if (w > 0 && h > 0) return w / h;
    return 1;
  }

  /**
   * 行高: 由该行媒体的最小宽高比 (行内最矮的格) 决定, 行内各格等高 (Grid 行高取本行最高格)。
   * 宽高比夹在 [1, 2] → 行高 ∈ [0.5×格宽, 格宽]:
   * - 下限 1 (行高 ≤ 格宽): AlbumCell 内部固定 1:1 正方形, 行高超过格宽会露出上下空隙 (PC_03 备注)
   * - 上限 2 (行高 ≥ 0.5×格宽): 超宽全景行不塌成细条
   */
  private rowHeight(row: number): number {
    const c = this.cols();
    const start = row * c;
    const end = Math.min(start + c, this.msgs.length);
    let minAspect = 1;
    for (let i = start; i < end; i++) {
      const a = this.mediaAspect(this.msgs[i]);
      if (a < minAspect) minAspect = a;
    }
    minAspect = Math.max(1, Math.min(2, minAspect));
    return this.cellWidth() / minAspect;
  }

  /**
   * 网格总高 = 各行动态行高之和 + 行间距; 与每格实际渲染高度同源 (rowHeight),
   * 多选/选中态只叠加勾选框、不改格子尺寸, 网格高度在两种状态下保持一致。
   */
  private gridHeight(): number {
    if (this.msgs.length === 0) return 0;
    const rows = Math.ceil(this.msgs.length / this.cols());
    const gap = 2; // 与 Grid rowsGap 一致
    let h = 0;
    for (let r = 0; r < rows; r++) h += this.rowHeight(r);
    return h + (rows - 1) * gap;
  }

  /** 入缓存池: B3 中央按钮在途下载由 downloadingFileId 守卫作废 (回收/复用后旧下载完成
   *  不复位新格标记); 同时退订中央按钮进度监听 (防复用池监听器泄漏) */
  aboutToRecycle(): void {
    this.downloadingFileId = -1;   // M8: 回收清下载标记 (在途下载由 downloadingFileId 守卫作废)
    this.dlProgress = 0;           // B3: 回收清进度弧
    this.dlUnsub();                // B3: 退订进度监听 (防复用池泄漏)
    this.dlUnsub = () => {};       // B3: 复位字段, 防旧在途落定经字段退掉复用后的新订阅
  }

  /** B3: 组件销毁退订进度监听 (与 aboutToRecycle 同防御) */
  aboutToDisappear(): void {
    this.dlUnsub();
  }

  /** 复用回用: 按新组恢复 spoiler 揭示态 (缓存命中按组恢复; 不清空仅上限淘汰, 见 spoilerCache 注) */
  aboutToReuse(): void {
    this.revealedSpoilers = this.spoilerCache.get(this.spoilerGroupKey()) ?? new Set<number>();
    // 缓存不清空: 同实例后续再次滚回旧组仍按缓存恢复 (复用即清只保第一次往返,
    // 第二次滚动回原组时揭示态丢失被重新遮盖); 仅超上限淘汰最旧防池化实例长期累积
    if (this.spoilerCache.size > 64) {
      const firstKey = this.spoilerCache.keys().next();
      if (!firstKey.done) this.spoilerCache.delete(firstKey.value);
    }
  }

  /** spoiler 缓存键 (组身份: 首条消息 id + 组内条数; 同组复用直接命中, 换组自然失效) */
  private spoilerGroupKey(): string {
    if (this.msgs.length === 0) return '';
    return String(this.msgs[0].id) + '|' + String(this.msgs.length);
  }

  /** M7: 本格 spoiler 遮盖中 (消息带 spoiler 标志且未揭示; ?? false 兼容解析未落地) */
  private cellSpoilerCovered(m: TGMessage): boolean {
    return (m.mediaSpoiler ?? false) && !this.revealedSpoilers.has(m.id);
  }

  /** M7: 点击揭示本格 spoiler (整体赋新 Set 保证 @State 生效; 组级缓存保持滚动往返) */
  private revealCellSpoiler(m: TGMessage): void {
    if (this.selectMode) return;   // 多选模式: 揭示让位给格点击切换选中
    const next = new Set<number>(this.revealedSpoilers);
    next.add(m.id);
    this.revealedSpoilers = next;
    this.spoilerCache.set(this.spoilerGroupKey(), next);
  }

  /** 进入多选模式: 清 B3 中央按钮下载标记 (在途下载继续, 完成/失败由 downloadingFileId
   *  守卫作废, 不复位新格标记); 点格不再打开查看器 (openAt 短路)
   *  @Monitor('selectMode') 监听 @Param 变化 (V2 替代 V1 @Watch, 见契约 §7) */
  @Monitor('selectMode')
  onSelectModeChange(): void {
    if (this.selectMode) {
      this.downloadingFileId = -1;   // M8: 进入多选清下载标记 (在途下载由 downloadingFileId 守卫作废)
    }
  }

  /** 点击格子 → 打开全屏查看器 (W34: 契约 §2.2 / UI 手册 §3.3)
   *  - items = 组内全部同类媒体, 含未下载项 (path='' + fileId>0, 契约 §2.2 合法态, 左右翻不丢项);
   *  - kind 按组内类型过滤 (同类互翻): 点照片只翻照片, 视频/GIF 同桶 — 与旧 openViewerAt
   *    「GIF 映射为 Video 随视频」语义一致; 胶片条翻页覆盖组内全部同类项;
   *    逐项 kind 各自标注 (photo/video/gif): MainWindow 按当前项 kind 判定 isVideo
   *    (kind==='video' || kind==='gif', MainWindow L286-287 — R1 已把 gif 计入视频判定),
   *    统一标 want 会把桶内真实视频在点 GIF 时误标为 gif (同 TGVideoBubble/SharedMediaPanel);
   *  - 脏项守卫: path='' && fileId===0 的非点击项不入集合, 防 Session.open 整组拒开
   *    (契约 §2.2 非法态); 点击项自身脏时保留, 由 Session 校验 toast「文件不可用」;
   *  - 原「先下载原图再打开」舍弃: 查看器内自行下载/流式, 点格即进全屏 (验收 ≤300ms);
   *  - 多选/spoiler 未揭示由调用方短路, 此处仅兜底防御。 */
  private openAt(idx: number): void {
    if (idx < 0 || idx >= this.msgs.length) return;
    // 多选模式: 不打开查看器 (点击已由外层容器切换选中, 此处短路)
    if (this.selectMode) return;
    const clicked: TGMessage = this.msgs[idx];
    // M7: spoiler 未揭示不打开查看器 (遮罩层拦截点击, 此处兜底; 揭示后正常打开)
    if (this.cellSpoilerCovered(clicked)) return;
    const want = this.viewerKindOf(clicked);
    if (want === '') return;   // 组内非媒体项 (分组约束仅图/视频, 防御)
    const items: ViewerItem[] = [];
    let index: number = 0;
    for (const m of this.msgs) {
      const k = this.viewerKindOf(m);
      if (k === '' || !this.kindMatches(want, m)) continue;
      const ref = m.mediaFileRef;
      const fid: number = ref !== undefined && ref.tdFileId > 0 ? ref.tdFileId : 0;
      let path: string = '';
      if (fid > 0) {
        // 已下载 → 本地完整路径; 未下载 → path='' + fileId>0 (查看器内下载, 不阻塞打开)
        path = MediaStore.getInstance().getLocalPath(fid);
      } else if (m.mediaUrl.length > 0) {
        // 无 TDLib 引用 (发送中占位): mediaUrl = 本地源路径, 兜底可显示
        path = m.mediaUrl;
      }
      // 脏项守卫 (契约 §2.2: path==='' && fileId===0 非法): 无本地文件且无远端引用的
      // 非点击项不入集合 — Session.open 校验任一非法项即整体拒开, 不能放单条脏数据进去
      // (同 TGPhotoBubble/TGVideoBubble); 点击项自身脏时保留, 由 Session 校验 toast「文件不可用」
      if (path.length === 0 && fid === 0 && m.id !== clicked.id) continue;
      const item: ViewerItem = {
        // 逐项 kind (每项按自身类型标注): 点照片只翻照片; 视频/GIF 同桶但各自标注 —
        // MainWindow isVideo 按当前项 kind 判定 (kind==='video' || kind==='gif', L286-287,
        // R1 已把 gif 计入视频判定), 统一标 want 会把桶内真实视频在点 GIF 时误标为 gif;
        // 逐项标注与 TGVideoBubble/SharedMediaPanel 一致
        kind: k,
        path: path,
        fileId: fid,
        messageId: m.id,
        chatId: m.dialogId,      // 群/频道为负, 只拒 0
        width: m.mediaWidth,
        height: m.mediaHeight,
        caption: m.mediaCaption,
        mime: m.mediaMimeType,
        size: m.mediaSize,
        spoiler: m.mediaSpoiler ?? false,
        stickerFormat: m.stickerFormat,
      };
      if (m.id === clicked.id) index = items.length;
      items.push(item);
    }
    if (items.length === 0) return;
    // 唯一真源入口 (契约 §2.2): 非法项 (path='' && fileId===0) 由 Session 校验拒绝并 toast
    MediaViewerSession.getInstance().open({
      items: items,
      index: index,
      chatId: clicked.dialogId,
      messageId: clicked.id,
      source: 'history',
    });
  }

  /** 组内媒体 → ViewerItem.kind (GIF 由 stickerFormat 区分, 与 fillAnimation 映射一致;
   *  相册分组约束仅图/视频, 非媒体返回 '' 不打开) */
  private viewerKindOf(m: TGMessage): 'photo' | 'video' | 'gif' | '' {
    if (m.mediaType === MessageType.Photo) return 'photo';
    if (m.mediaType === MessageType.Video) return m.stickerFormat === 'gif' ? 'gif' : 'video';
    return '';
  }

  /** 同类互翻判定: 视频与 GIF 同桶 (查看器均按视频渲染, 循环信号走 stickerFormat) */
  private kindMatches(want: 'photo' | 'video' | 'gif', m: TGMessage): boolean {
    const k = this.viewerKindOf(m);
    if (want === 'video' || want === 'gif') return k === 'video' || k === 'gif';
    return k === want;
  }

  /** M8: 本格原图是否下载中 (叠加取消按钮判定) */
  private cellDownloading(m: TGMessage): boolean {
    if (this.downloadingFileId <= 0) return false;
    const ref = m.mediaFileRef;
    if (ref === undefined) return false;
    return ref.tdFileId === this.downloadingFileId;
  }

  /** M8: 取消本格原图下载 (MediaStore.cancel: 队列移除 + TDLib 停止; 立即复位下载标记,
   *  在途承诺以取消错误码 DownloadErrorCode.Cancelled 落定 (R26-C7 方案 A) 后
   *  startCellDownload 的 catch 守卫已跳过, 不重复复位) */
  private cancelCellDownload(): void {
    if (this.downloadingFileId <= 0) return;
    const fid = this.downloadingFileId;
    this.downloadingFileId = -1;
    this.dlProgress = 0;
    MediaStore.getInstance().cancel(fid).catch(() => {
      // 取消失败忽略 (TDLib 会自然结束)
    });
  }

  /** B3: 本格原图是否无本地缓存 (中央下载按钮显示条件) */
  private cellNeedDownload(m: TGMessage): boolean {
    const ref = m.mediaFileRef;
    if (ref === undefined || ref.tdFileId <= 0) return false;
    return MediaStore.getInstance().getLocalPath(ref.tdFileId).length === 0;
  }

  /** B3: 中央按钮启动本格原图下载 (优先级 4 与开图同档; 下载标记与 M8 右上角取消按钮共用
   *  downloadingFileId → 两者共存; 完成/取消后复位, 原图缓存即按钮自动消失) */
  private async startCellDownload(m: TGMessage): Promise<void> {
    if (this.selectMode) return;
    const ref = m.mediaFileRef;
    if (ref === undefined || ref.tdFileId <= 0) return;
    const fid: number = ref.tdFileId;
    if (this.cellDownloading(m)) return;   // 已在下载 (按钮此时是取消态, 不会重入)
    this.downloadingFileId = fid;
    this.dlProgress = 0;
    // 局部持有退订函数: 复用/换格后旧在途落定只退订本次订阅, 不得经字段退掉新消息的进度订阅
    const unsub = MediaStore.getInstance().onDownloadProgress(fid, (downloaded: number, size: number) => {
      if (this.downloadingFileId !== fid) return;   // 已取消/切到别格: 忽略陈旧进度
      this.dlProgress = size > 0 ? Math.min(1, downloaded / size) : 0;
      this.redrawCellRing();
    });
    this.dlUnsub = unsub;
    try {
      const p: string = await MediaStore.getInstance().download(fid, 4);
      unsub();
      if (this.downloadingFileId !== fid) return;   // 已被更新点击/取消/回收覆写: 不复位其标记
      this.downloadingFileId = -1;
      this.dlProgress = 1;
      if (p.length <= 0) this.dlProgress = 0;
    } catch (e) {
      unsub();
      if (this.downloadingFileId !== fid) return;
      this.downloadingFileId = -1;
      this.dlProgress = 0;
      const err = e as DownloadError;
      if (err !== undefined && err !== null && err.code === DownloadErrorCode.Cancelled) return;   // 用户取消: 静默回缩略图态
      this.getUIContext().getPromptAction().showToast({ message: rs('download_failed', '下载失败') });
    }
  }

  /** B3: 重绘本格中央按钮进度弧 (底环 + 进度弧; 下载中 Canvas 挂载/进度更新时调用) */
  private redrawCellRing(): void {
    const ctx = this.dlCtx;
    const w = ctx.width;
    const h = ctx.height;
    if (w <= 0 || h <= 0) return;
    ctx.clearRect(0, 0, w, h);
    const cx = w / 2;
    const cy = h / 2;
    const r = Math.min(w, h) / 2 - 2;
    ctx.beginPath();
    ctx.fillStyle = 0x66000000;   // 半透明深色按钮底 (与 pc_overlay 风格一致)
    ctx.arc(cx, cy, r, 0, 2 * Math.PI);
    ctx.fill();
    if (this.dlProgress > 0) {
      ctx.beginPath();
      ctx.strokeStyle = 0xFFFFFFFF;
      ctx.lineWidth = 2.5;
      ctx.arc(cx, cy, r - 1.5, -Math.PI / 2, -Math.PI / 2 + 2 * Math.PI * this.dlProgress);
      ctx.stroke();
    }
  }

  /** 相册 caption: 组内首条非空 mediaCaption (相册 caption 通常挂在最后一张, 取首条非空即可) */
  private albumCaption(): string {
    for (const m of this.msgs) {
      if (m.mediaCaption.length > 0) return m.mediaCaption;
    }
    return '';
  }

  /** 相册反应来源: 组内首条带反应的消息 (undefined = 整组无反应, 不渲染反应行) */
  private reactionsMsg(): TGMessage | undefined {
    for (const m of this.msgs) {
      if (m.reactions.length > 0) return m;
    }
    return undefined;
  }

  /** 反应行 (组件化拆分 → TGReactionsRow; messageId 指向带反应的首条消息) */
  @Builder
  ReactionsSection(rm: TGMessage | undefined) {
    if (rm !== undefined) {
      TGReactionsRow({
        messageId: rm.id,
        reactions: rm.reactions,
        // R35 FIX-A1: 多选模式让位切换选中 (反应点击/长按均不响应)
        selectMode: this.selectMode,
        onReactionClick: (messageId: number, emoji: string, customEmojiId: string): void => {
          this.onReactionClick(messageId, emoji, customEmojiId);
        }
      })
    }
  }

  build() {
    Column() {
      Grid() {
        ForEach(this.msgs, (m: TGMessage, idx: number) => {
          GridItem() {
            Stack() {
              AlbumCell({
                msg: m,
                onOpen: (thumb: string) => { this.openAt(idx); }
              })
              // M7: 本格 spoiler 遮罩 (全格深色半透明层 + 锁 + 『点击揭示』; 相册格无独立 blur 能力,
              // 以深色层遮盖; 点击揭示不打开查看器, 揭示后格子恢复正常)
              // 多选模式不渲染: 让位给格点击切换选中 (手势不冒泡, 渲染层隔离)
              if (this.cellSpoilerCovered(m) && !this.selectMode) {
                Column({ space: 6 }) {
                  SymbolGlyph(SYM_LOCK)
                    .fontSize(18)
                    .fontColor([Color.White])
                  Text(rs('click_to_reveal', '点击揭示'))
                    .fontSize(11)
                    .fontColor(Color.White)
                }
                .width('100%')
                .height('100%')
                .justifyContent(FlexAlign.Center)
                .backgroundColor('#66000000')
                .gesture(TapGesture().onAction(() => {
                  // 手势消费点击 (不冒泡到格子 onClick, 防揭示与下载/打开同帧触发)
                  this.revealCellSpoiler(m);
                }))
                .accessibilityText(rs('click_to_reveal', '点击揭示'))
              }
              // 多选模式: 左上角勾选框 (HitTestMode.None — 点击穿透到外层容器统一切换选中, 防双触发)
              if (this.selectMode) {
                Text(this.cellChecked(m) ? '☑' : '☐')
                  .fontSize(14)
                  .fontColor(Color.White)
                  .width(22)
                  .height(22)
                  .textAlign(TextAlign.Center)
                  .backgroundColor(this.cellChecked(m) ? $r('app.color.pc_accent') : $r('app.color.pc_overlay'))
                  .borderRadius(11)
                  .position({ x: 4, y: 4 })
                  .hitTestBehavior(HitTestMode.None)
              }
              // M8: 原图下载中 → 本格右上角圆形取消按钮 (取消后回缩略图态, 再点格子重新下载;
              // 多选模式不渲染 — TapGesture 不冒泡, 保留会吞掉格 onClick 切换选中, 渲染层隔离)
              if (this.cellDownloading(m) && !this.selectMode) {
                Row() {
                  SymbolGlyph(SYM_XMARK)
                    .fontSize(12)
                    .fontColor([Color.White])
                }
                .width(26)
                .height(26)
                .justifyContent(FlexAlign.Center)
                .backgroundColor($r('app.color.pc_overlay'))
                .borderRadius(13)
                .position({ x: '100%', y: 0 })   // R6-5: align(TopEnd) 不生效, markAnchor 右上锚定
                .markAnchor({ x: '100%', y: 0 })
                .offset({ x: -4, y: 4 })
                .gesture(TapGesture().onAction(() => {
                  // 手势消费点击 (不冒泡到格子 onClick 打开查看器/下载)
                  if (this.selectMode) return;   // 多选模式: 取消让位给切换选中
                  this.cancelCellDownload();
                }))
                .accessibilityText(rs('cancel_download', '取消下载'))
              }
              // B3: 中央下载/取消圆形按钮 (原图无本地缓存时格中央显示, 与 M8 右上角小取消按钮共存;
              // 点击下载 + 进度弧, 下载中变取消; 下载完成后原图已缓存按钮自动消失)
              if (!this.selectMode && !this.cellSpoilerCovered(m) && this.cellNeedDownload(m)) {
                Stack() {
                  if (this.cellDownloading(m)) {
                    // 下载中: 进度弧 (Canvas 底环 + 进度弧) + 中央 ✕ (点击取消)
                    Canvas(this.dlCtx)
                      .width(40)
                      .height(40)
                      .onReady(() => { this.redrawCellRing(); })
                    Row() {
                      SymbolGlyph(SYM_XMARK)
                        .fontSize(13)
                        .fontColor([Color.White])
                    }
                    .width(40)
                    .height(40)
                    .justifyContent(FlexAlign.Center)
                  } else {
                    // 未下载: 圆形下载按钮
                    Row() {
                      SymbolGlyph(SYM_DOWNLOAD)
                        .fontSize(13)
                        .fontColor([Color.White])
                    }
                    .width(40)
                    .height(40)
                    .justifyContent(FlexAlign.Center)
                    .backgroundColor($r('app.color.pc_overlay'))
                    .borderRadius(20)
                  }
                }
                .width(40)
                .height(40)
                .gesture(TapGesture().onAction(() => {
                  // 手势消费点击 (不冒泡到格子 onClick 打开查看器, 防下载与开图同帧触发)
                  if (this.selectMode) return;   // 多选模式: 下载让位给切换选中
                  if (this.cellDownloading(m)) {
                    this.cancelCellDownload();
                  } else {
                    this.startCellDownload(m);
                  }
                }))
                .accessibilityText(this.cellDownloading(m) ? rs('cancel_download', '取消下载') : rs('download_original', '下载原图'))
              }
            }
            .width('100%')
            // 动态行高: 行内各格等高 (本行最小媒体宽高比 → 行高, 见 rowHeight); 行高 ≤ 格宽时
            // 正方形 AlbumCell 内容上下居中裁切 (等效 Cover), 竖图/无尺寸行保持正方形
            .height(this.rowHeight(Math.floor(idx / this.cols())))
            .clip(true)
            .onClick(() => {
              // 多选模式: 点击格子切换选中 (不打开查看器; AlbumCell 内部 onOpen 已短路)
              if (this.selectMode) {
                this.onToggle(m.id);
              }
            })
          }
        }, (m: TGMessage) => String(m.id))
      }
      .columnsTemplate(this.cols() === 3 ? '1fr 1fr 1fr' : '1fr 1fr')
      .columnsGap(2)
      .rowsGap(2)
      // 弹性宽度: 100% 填满可用宽度, 430vp 上限 (tdesktop historyGroupWidthMax; 宽屏钉宽, 窄屏自适应)
      .width('100%')
      .height(this.gridHeight())
      // 实测宽度回填 albumWidth (gridHeight 按真实格宽+媒体宽高比重算行高, 首帧 360 兜底; albumWidth 为实测值,
      // 容器受 430vp 约束时格宽随之收缩, Grid 按实测宽度重算高度, 不溢出不挤压)
      .onAreaChange((_oldArea: Area, newArea: Area) => {
        const w = newArea.width as number;
        if (w > 0 && Math.abs(w - this.albumWidth) > 0.5) this.albumWidth = w;
      })
      .borderRadius(6)
      .clip(true)

      if (this.msgs.length > 0) {
        // 相册 caption (组内消息 mediaCaption 非空时在网格下方渲染纯文本; 样式与 MediaBubble 文本说明一致)
        if (this.albumCaption().length > 0) {
          Text(this.albumCaption())
            .fontSize(14)
            .fontColor($r('app.color.pc_text'))
            .margin({ top: 4 })
        }
        // 反应行 (组内首条带反应的消息为准)
        this.ReactionsSection(this.reactionsMsg())
        // 时间/状态行 (组件化拆分 → TGBubbleStatusRow; 编辑/浏览量/转发/回复/TTL 及状态均取组内首条消息,
        // 时间文案用 computeMessageStatusText — 入站显示时间, 出站私聊显示 ✓✓/✓/发送中/发送失败
        // (F62: 群聊/频道出站仅时间戳, 不显示回执勾)
        TGBubbleStatusRow({
          edited: this.msgs[0].isEdited,
          views: this.msgs[0].views,
          forwards: this.msgs[0].forwards,
          replies: this.msgs[0].replies,
          ttl: this.msgs[0].ttl,
          statusText: computeMessageStatusText(this.msgs[0], false, isPrivateChat(this.msgs[0].dialogId)),
          isOutgoing: this.msgs[0].isOutgoing,
          isRead: this.msgs[0].isOutgoing && (this.msgs[0].isRead || this.msgs[0].status === MessageStatus.Read),
          isFailed: this.msgs[0].status === MessageStatus.Failed,
          onStatusClick: (): void => {
            if (this.selectMode) return;
            if (this.msgs[0].status === MessageStatus.Failed) {
              this.onResend(this.msgs[0].id);
            } else if (this.msgs[0].isOutgoing && (this.msgs[0].isRead || this.msgs[0].status === MessageStatus.Read)) {
              this.onShowReaders(this.msgs[0].dialogId, this.msgs[0].id);
            }
          }
        })
      }
    }
    .constraintSize({ maxWidth: 430 })
    .alignItems(HorizontalAlign.Start)
    // 长按由父级 HistoryPanel 行级手势统一处理 (子级同型手势会竞争吞掉父级, 故不在本组件挂 LongPressGesture)
  }
}

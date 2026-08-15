import { TDLibService, rs } from '@tgoh/core';
import { MediaStore } from '@tgoh/core';
import { Dialogs } from '@tgoh/core';
import { TGDialog } from '@tgoh/core';
import { UpdateHub } from '@tgoh/core';
import { GifItem, GifPreviewPath } from './GifModels';
import { GifGrid } from './GifGrid';

/**
 * GIF 面板 (搜索升级)
 * - 收藏库: TDLib getSavedAnimations (对应 Android MediaDataController.savedGifs)
 * - 搜索: inlineQuery 官方 @gif bot (tdesktop: 走 inline bot), 350ms 防抖
 * - 缩略图: animation.thumbnail.file 下载后 Image 预览
 * - 点击发送: History.sendGif (数据层内联 inputMessageAnimation, 引用远端 file 无需上传)
 * - 网格/加载/空态/分页渲染在 GifGrid, 数据模型在 GifModels
 *
 * 参照 tdesktop: chat_helpers/gifs_list_widget (GIF 面板) + media/view/media_clip (播放)
 */

@ComponentV2
export struct GifPanel {
  @Param onSend: (item: GifItem) => void = () => {};
  @Local gifs: GifItem[] = [];
  /** 缩略图批次提交信号 (每批缩略图下载提交后自增 → GifGrid @Prop @Watch 显式触发就绪扫描按项增量通知; 防 aboutToUpdate 不触发时缩略图/🎞 分支永不生效) */
  @Local reloadTick: number = 0;
  /** fileId→path 索引 (原 thumbPath 每格线性扫描, 渲染 O(n²)) */
  private previewMap: Map<number, string> = new Map<number, string>();
  @Local loading: boolean = false;
  /** 搜索 */
  @Local searchQuery: string = '';
  @Local searchResults: GifItem[] = [];
  @Local searching: boolean = false;
  /** 搜索分页加载中 (与 searching 拆开: 分页不清空网格, 底部加载条) */
  @Local appending: boolean = false;
  /** GIF 搜索分页游标 (inlineQuery next_offset, 空=无更多) */
  @Local searchNextOffset: string = '';
  private searchTimer: number = -1;
  /** 搜索序号 (防过期响应覆盖新结果) */
  private searchSeq: number = 0;
  /** 搜索态所属会话 id (onChanged 切会话比对; 会话切换 → clearSearch 复位, 防旧会话搜索结果误发到新会话) */
  private searchChatId: number = 0;
  /** 收藏库代际 (aboutToDisappear 自增; 作废在途 loadGifs/toggleSave 响应, 防销毁后写已销毁组件) */
  private gifsSeq: number = 0;
  /** UpdateHub 订阅回调 (updateSavedAnimations → 收藏库外部变更, 重拉同步; 文档 §3.2 不订 raw 流) */
  private updateCb: (update: Record<string, Object>) => void = () => {};
  /** UpdateHub 取消函数 (aboutToDisappear 退订) */
  private updateUnsub: (() => void) | null = null;
  /** 会话切换监听 (参照 Composer draftWatchCb 订阅模式; 退订在 aboutToDisappear):
   *  切会话复位搜索态 (词/结果/游标 + 作废在途搜索/分页), 防旧会话搜索结果残留被误发到新会话 */
  private dialogsCb: (dialogs: TGDialog[]) => void = () => {
    const id = Dialogs.getInstance().getSelectedId();
    if (id === this.searchChatId) return;   // 同会话通知 (选中刷新等) 跳过, 仅切会话复位
    this.searchChatId = id;
    this.clearSearch();
  };
  /** 面板容器高 (vp): R57 起由父级 TGMediaPanels 统一计算下发 (锚点偏移与面板高度一致) */
  @Param panelHeight: number = 370;

  aboutToAppear(): void {
    // 收藏库外部变更订阅 (消息菜单等收藏/取消收藏 → updateSavedAnimations → 重拉同步;
    // 文档 §3.2: 经 UpdateHub 按类型订阅, 不订 raw update 流)
    this.updateCb = (update: Record<string, Object>): void => {
      if (update['@type'] === 'updateSavedAnimations') {
        this.loadGifs();
      }
    };
    this.updateUnsub = UpdateHub.get().register('updateSavedAnimations', this.updateCb);
    // 会话切换订阅 (参照 Composer draftWatchCb): 切会话 → clearSearch 复位搜索态
    this.searchChatId = Dialogs.getInstance().getSelectedId();
    Dialogs.getInstance().onChanged(this.dialogsCb);
    this.loadGifs();
  }

  // 面板销毁时清理搜索防抖定时器 (防关闭后过期回调)
  aboutToDisappear(): void {
    if (this.updateUnsub !== null) {
      this.updateUnsub();
      this.updateUnsub = null;
    }
    Dialogs.getInstance().removeListener(this.dialogsCb);   // 退订会话切换监听
    if (this.searchTimer >= 0) {
      clearTimeout(this.searchTimer);
      this.searchTimer = -1;
    }
    this.searchSeq += 1;   // 作废所有在途搜索响应
    this.gifsSeq += 1;     // 作废在途收藏库加载/收藏写回 (防销毁后写已销毁组件)
  }

  /** 加载已收藏 GIF 列表 (getSavedAnimations → Animations.animations[]) */
  private async loadGifs(): Promise<void> {
    const seq = this.gifsSeq;   // 代际守卫: 组件销毁后 (aboutToDisappear 自增) 丢弃在途响应
    // 已有数据时静默刷新 (订阅触发的收藏变更重拉, 不清 loading 防网格闪"加载中…"丢滚动位置)
    const hasData = this.gifs.length > 0;
    if (!hasData) {
      this.loading = true;
    }
    try {
      const res = await TDLibService.getInstance().getSavedAnimations();
      if (seq !== this.gifsSeq) return;   // 组件已销毁: 丢弃结果 (防写已销毁组件)
      const rawAnims: Record<string, Object>[] = (res['animations'] as Record<string, Object>[]) ?? [];
      const list: GifItem[] = [];
      for (const a of rawAnims) {
        const item = this.parseAnimation(a);
        // fileId=0 防下载: animation.file 缺失的脏项直接丢弃 (与搜索结果同策略, 防网格 onAppear 对无效 fileId 发起下载)
        if (item.fileId > 0) {
          list.push(item);
        }
      }
      // 收藏列表有界化: 服务端收藏 GIF 上限 500, 超限截断 (防全量重拉后列表无界增长)
      const capped = list.slice(0, 500);
      this.gifs = capped;
      // 批量预下载缩略图 (低优先级, 不阻塞)
      this.preloadThumbs(capped);
    } catch (e) {
      if (seq !== this.gifsSeq) return;
      if (!hasData) {
        this.gifs = [];
      }
      // 已有数据时失败保留旧结果 (订阅重拉失败不清空收藏库)
    } finally {
      if (seq !== this.gifsSeq) return;
      if (!hasData) {
        this.loading = false;
      }
    }
  }

  /** TDLib Animation 对象 → GifItem */
  private parseAnimation(a: Record<string, Object>): GifItem {
    const fileObj = a['animation'] as Record<string, Object> | undefined;
    const thumb = a['thumbnail'] as Record<string, Object> | undefined;
    const thumbFile = thumb ? (thumb['file'] as Record<string, Object> | undefined) : undefined;
    const item: GifItem = {
      fileId: fileObj ? Number(fileObj['id']) : 0,
      width: Number(a['width'] ?? 0),
      height: Number(a['height'] ?? 0),
      duration: Number(a['duration'] ?? 0),
      mimeType: String(a['mime_type'] ?? 'video/mp4'),
      thumbFileId: thumbFile ? Number(thumbFile['id']) : 0,
    };
    return item;
  }

  /** 复位搜索态: 作废在途搜索/分页响应 + 清防抖定时器 + 清词/结果/游标
   *  (空词清空 & 切会话 dialogsCb 共用; 防旧会话/旧词响应回填清空后的列表) */
  private clearSearch(): void {
    if (this.searchTimer >= 0) {
      clearTimeout(this.searchTimer);
      this.searchTimer = -1;
    }
    this.searchSeq += 1;   // 作废在途搜索/分页响应 (防旧会话响应回填清空后的列表)
    this.searchQuery = '';
    this.searchResults = [];
    this.searchNextOffset = '';
    this.searching = false;
    this.appending = false;
  }

  /** 搜索输入 (350ms 防抖) */
  private onSearchInput(v: string): void {
    this.searchQuery = v;
    if (this.searchTimer >= 0) {
      clearTimeout(this.searchTimer);
    }
    const q = v.trim();
    if (q.length === 0) {
      this.clearSearch();   // 清空输入 → 复位搜索态
      return;
    }
    this.searchTimer = setTimeout(() => {
      this.doSearch(q);
    }, 350) as number;
  }

  /** inlineQuery @gif bot */
  private async doSearch(query: string): Promise<void> {
    this.searchSeq += 1;
    const seq = this.searchSeq;
    this.searching = true;
    try {
      const chatId = Dialogs.getInstance().getSelectedId();
      if (chatId === 0) {
        this.searching = false;
        return;
      }
      const res = await TDLibService.getInstance().searchGifs(chatId, query);
      if (seq !== this.searchSeq) return;   // 过期响应丢弃
      if (Dialogs.getInstance().getSelectedId() !== chatId) return;   // 会话已切换: 旧会话结果丢弃
      const rawResults: Record<string, Object>[] = (res['results'] as Record<string, Object>[]) ?? [];
      // 结果去重 (按 fileId): inline query 首页结果可能重复, 防 Grid ForEach key 冲突 (与分页 loadMoreSearch 同策略)
      const seen: Set<number> = new Set<number>();
      const list: GifItem[] = [];
      for (const r of rawResults) {
        const anim = r['animation'] as Record<string, Object> | undefined;
        if (anim !== undefined) {
          const item = this.parseAnimation(anim);
          if (item.fileId > 0 && !seen.has(item.fileId)) {
            seen.add(item.fileId);
            list.push(item);
          }
        }
      }
      this.searchResults = list;
      // 记录分页游标
      this.searchNextOffset = String(res['next_offset'] ?? '');
      this.preloadThumbs(list);
    } catch (e) {
      // 搜索失败保留旧结果 (不置空, 用户可重试或换词)
    } finally {
      if (seq === this.searchSeq) {
        this.searching = false;
      }
    }
  }

  /**
   * GIF 搜索分页 (next_offset 拉下一页, 追加到搜索结果)
   * 收藏模式无分页: TDLib getSavedAnimations (td_api.tl:14563) 无 offset/limit 参数,
   * 一次性返回全量 Animations (animations:vector<animation>), 服务端不支持分页;
   * 收藏变更靠 updateSavedAnimations → loadGifs 全量重拉同步, 故无搜索词时 guard 直接返回
   * (GifGrid onReachEnd 滚动到底仍会调用, 此处静默拦截, 无副作用)
   */
  private async loadMoreSearch(): Promise<void> {
    const q = this.searchQuery.trim();
    if (q.length === 0 || this.searchNextOffset.length === 0 || this.appending) return;
    const seq = this.searchSeq;
    this.appending = true;
    try {
      const chatId = Dialogs.getInstance().getSelectedId();
      if (chatId === 0) {
        this.appending = false;
        return;
      }
      const res = await TDLibService.getInstance().searchGifs(chatId, q, this.searchNextOffset);
      if (seq !== this.searchSeq) return;   // 过期响应丢弃 (新搜索已开始)
      if (this.searchQuery.trim() !== q) return;   // 防抖窗口内输入已变: 新词+旧 offset 的分页过期, 丢弃防混入旧列表
      if (Dialogs.getInstance().getSelectedId() !== chatId) return;   // 会话已切换: 旧会话结果丢弃
      const rawResults: Record<string, Object>[] = (res['results'] as Record<string, Object>[]) ?? [];
      // 按 fileId 去重: inline query 跨页可能重复, 防 Grid ForEach key 冲突
      const seen: Set<number> = new Set(this.searchResults.map((x: GifItem): number => x.fileId));
      const more: GifItem[] = [];
      for (const r of rawResults) {
        const anim = r['animation'] as Record<string, Object> | undefined;
        if (anim !== undefined) {
          const item = this.parseAnimation(anim);
          if (item.fileId > 0 && !seen.has(item.fileId)) {
            seen.add(item.fileId);
            more.push(item);
          }
        }
      }
      this.searchResults = this.searchResults.concat(more);
      this.searchNextOffset = String(res['next_offset'] ?? '');
      this.preloadThumbs(more);
    } catch (e) {
      // 分页失败静默 (已有结果保留)
    } finally {
      // 代际守卫: 组件销毁后 (aboutToDisappear 自增 searchSeq) 不再写已销毁组件的状态;
      // 清空搜索/切会话路径已由 clearSearch 复位 appending, 此处仅恢复同代分页标志 (防底部加载条卡死)
      if (seq === this.searchSeq) {
        this.appending = false;
      }
    }
  }

  /** 批量预下载缩略图 (6 并发, 复用 MediaStore 全局下载调度) */
  private async preloadThumbs(list: GifItem[]): Promise<void> {
    const seq = this.gifsSeq;   // 代际守卫: 组件销毁后丢弃在途缩略图下载结果 (防写已销毁组件)
    const store = MediaStore.getInstance();
    let inflight = 0;
    const queue: GifItem[] = list.filter((g: GifItem): boolean => g.thumbFileId > 0 && this.thumbPath(g.thumbFileId).length === 0);
    const concurrency = 6;
    let cursor = 0;
    // 批量提交缓存: 凑满一批才 flush 自增 reloadTick, 避免逐张提交触发 GifGrid 增量扫描 O(n²)
    const batch: GifPreviewPath[] = [];
    const flushBatch = (): void => {
      if (seq !== this.gifsSeq) return;   // 组件已销毁: 批次整体丢弃 (防写已销毁组件)
      if (batch.length > 0) {
        batch.length = 0;
        // 批次提交完成 → 自增信号: GifGrid @Prop @Watch 显式触发就绪扫描按项通知 (缩略图/🎞 分支经单条增量通知可见, 不整表重载 → 播放中 Video 不重播; 不押注父重渲染触发 aboutToUpdate)
        this.reloadTick += 1;
      }
    };

    const runOne = async (g: GifItem): Promise<void> => {
      try {
        const path = await store.download(g.thumbFileId, 16);
        if (seq !== this.gifsSeq) return;   // 组件已销毁: 丢弃下载结果 (防写已销毁组件)
        if (path.length > 0) {
          const entry: GifPreviewPath = { fileId: g.thumbFileId, path: path };
          // Map 索引同步 (上限 500, 超限淘汰最早)
          if (this.previewMap.size >= 500) {
            const firstKey = this.previewMap.keys().next();
            if (!firstKey.done) {
              const evicted = firstKey.value;
              this.previewMap.delete(evicted);
            }
          }
          this.previewMap.set(g.thumbFileId, path);
          batch.push(entry);
          if (batch.length >= 8) {
            flushBatch();
          }
        }
      } catch (e) {
        // 单个失败不阻塞
      }
    };

    while (cursor < queue.length || inflight > 0) {
      while (inflight < concurrency && cursor < queue.length) {
        inflight++;
        const g = queue[cursor++];
        runOne(g).then(() => { inflight--; }).catch(() => { inflight--; });
      }
      // 让出事件循环
      await new Promise<void>((resolve: () => void): void => { setTimeout(resolve, 30); });
    }
    flushBatch();   // 收尾: 提交不满一批的尾项
  }

  /** 查缩略图本地路径 (thumbFileId → path)。Map O(1) */
  private thumbPath(fileId: number): string {
    const p = this.previewMap.get(fileId);
    return p !== undefined ? p : '';
  }

  /** 该 GIF 是否已在收藏库 (按 fileId) */
  private isSaved(g: GifItem): boolean {
    return this.gifs.some((x: GifItem) => x.fileId === g.fileId);
  }

  /** 收藏/取消收藏 (长按/右键 GIF 项; 修复"长按发送的 GIF 可收藏"空态文案的误导) */
  private async toggleSave(g: GifItem): Promise<void> {
    const tdl = TDLibService.getInstance();
    const seq = this.gifsSeq;
    // 成功后更新列表 (失败时列表不变, 与服务器一致, 无脏状态需回滚); 组件销毁后写回丢弃
    try {
      if (this.isSaved(g)) {
        await tdl.removeSavedAnimation(g.fileId);
        if (seq !== this.gifsSeq) return;   // 组件已销毁: 不再更新 UI
        this.gifs = this.gifs.filter((x: GifItem) => x.fileId !== g.fileId);
        this.getUIContext().getPromptAction().showToast({ message: rs('gif_unfavorited', '已取消收藏') });
      } else {
        await tdl.addSavedAnimation(g.fileId);
        if (seq !== this.gifsSeq) return;   // 组件已销毁: 不再更新 UI
        // 原地前插 (免整库重拉导致网格闪"加载中…"); 已收藏项移回队首
        // 有界化: 服务端收藏上限 500, 满额前插后截断 (与 loadGifs 截断一致, 防本地列表超限)
        this.gifs = [g, ...this.gifs.filter((x: GifItem) => x.fileId !== g.fileId)].slice(0, 500);
        this.preloadThumbs([g]);
        this.getUIContext().getPromptAction().showToast({ message: rs('favorited', '已收藏') });
      }
    } catch (e) {
      if (seq !== this.gifsSeq) return;
      this.getUIContext().getPromptAction().showToast({ message: rs('action_failed', '操作失败') });
    }
  }

  /** 当前显示列表: 有搜索词→搜索结果, 否则收藏库 */
  private displayList(): GifItem[] {
    return this.searchQuery.trim().length > 0 ? this.searchResults : this.gifs;
  }

  build() {
    Column() {
      // 头部
      Row() {
        Text('GIF')
          .fontSize(13)
          .fontColor($r('app.color.pc_text_secondary'))
          .margin({ left: 12 })
        Blank()
        Text(this.searchQuery.trim().length > 0 ? rs('gif_search_results', '搜索结果 ') + this.searchResults.length : rs('gif_favorited_count', '已收藏 ') + this.gifs.length)
          .fontSize(11)
          .fontColor($r('app.color.pc_text_secondary'))
          .margin({ right: 12 })
      }
      .width('100%')
      .height(32)
      .backgroundColor($r('app.color.pc_header'))

      // 搜索框 (@gif bot inline query)
      Row() {
        TextInput({ placeholder: rs('gif_search_hint', '搜索 GIF…'), text: this.searchQuery })
          // layoutWeight(1): 搜索框铺满整行 (Row 内无显式宽度时 TextInput 按内容收缩,
          // ✕ 按钮会紧贴短输入框而非行尾; 同 StickerSearchSection 搜索行范式)
          .layoutWeight(1)
          .height(30)
          .fontSize(13)
          .backgroundColor($r('app.color.pc_bg'))
          .borderRadius(15)
          .onChange((v: string) => {
            this.onSearchInput(v);
          })
        if (this.searchQuery.length > 0) {
          Text('✕')
            .fontSize(13)
            .fontColor($r('app.color.pc_text_hint'))
            .margin({ left: 6 })
            .onClick(() => {
              this.onSearchInput('');
            })
            .accessibilityText(rs('close', '关闭'))
        }
      }
      .width('100%')
      .padding({ left: 8, right: 8, top: 6, bottom: 2 })

      // GIF 网格 (加载/空态/网格+分页 在 GifGrid)
      GifGrid({
        items: this.displayList(),
        reloadTick: this.reloadTick,
        busy: this.loading || this.searching,
        appending: this.appending,
        searchMode: this.searchQuery.trim().length > 0,
        thumbOf: (fileId: number): string => { return this.thumbPath(fileId); },
        isSaved: (g: GifItem): boolean => { return this.isSaved(g); },
        onToggleSave: (g: GifItem): void => { this.toggleSave(g); },
        onSend: (g: GifItem): void => { this.onSend(g); },
        onLoadMore: (): void => { this.loadMoreSearch(); }
      })
    }
    .width('100%')
    // 弹性宽: 窄屏铺满输入区, 宽屏封顶 (与 Emoji/Sticker 面板同宽策略, 防 3 列 GIF 格被拉得过宽)
    .constraintSize({ maxWidth: 520 })
    .height(this.panelHeight)
    .backgroundColor($r('app.color.pc_header'))
    .borderRadius(8)
    .shadow({ radius: 16, color: $r('app.color.pc_shadow') })
    .clip(true)
    .transition(TransitionEffect.translate({ y: 16 }).combine(TransitionEffect.OPACITY).animation({ duration: 220, curve: Curve.EaseOut }))
  }
}

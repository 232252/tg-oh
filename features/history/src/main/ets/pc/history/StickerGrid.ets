/**
 * StickerPanel 贴纸网格 (从 StickerPanel.ets 抽出)
 *
 * 职责: 贴纸网格渲染 (LazyForEach 懒加载), tgs/webm/webp 三分支预览,
 * 右键/长按菜单 (收藏/取消收藏/复制/打开贴纸集), 网格项 hover 放大预览,
 * 收藏 tab 内 hover ✕ 删除角标 (单击取消收藏)。
 * 纯 props 收数据, 动作经回调上抛。
 */
import { toFileUri } from '@tgoh/utils';
import { StickerAnimView } from './StickerAnimView';
import { stickerAnimSize } from './StickerPanelUtil';
import { StickerDataSource, StickerItem, rs } from '@tgoh/core';
import { StickerWebmPlayer } from './StickerWebmPlayer';
import { StickerThumbItem } from '@tgoh/uicomponents';

/**
 * 贴纸网格单项 (C-04 hover 悬浮预览)
 *
 * 独立组件: LazyForEach 网格项不随父级 @State 变化重求值 (StickerPanel 注释已声明),
 * hover 态必须项内自持 (PCRow 同款行内 hover 模式)。
 * hover 且预览内容已加载 → 1.15x 放大预览, 120ms 隐式动画; emoji 占位/未加载不放大。
 * C7: 补 @ReusableV2 (贴纸集上限 120 贴, 契约 §2.1.D), aboutToReuse 全量重置 @Local。
 */
@ComponentV2
@ReusableV2
struct StickerGridItem {
  @Param item: StickerItem = { id: '', fileId: 0, thumbFileId: 0, setId: '', emoji: '', width: 0, height: 0, format: '' };
  /** webm 播放控制 (惰性下载本体/控制器复用/视野暂停) */
  @Param webmPlayer: StickerWebmPlayer = new StickerWebmPlayer();
  /** 预览路径查询 (previewPaths id→path; 空串 → emoji 占位) */
  @Param previewOf: (id: string) => string = (id: string): string => '';
  /** 是否已收藏 (菜单文案 收藏/取消收藏) */
  @Param isFavorite: (item: StickerItem) => boolean = (item: StickerItem): boolean => false;
  /** 点击贴纸 → 发送 */
  @Param onSend: (item: StickerItem) => void = (item: StickerItem): void => {};
  /** 右键 → 收藏/取消收藏 */
  @Param onToggleFavorite: (item: StickerItem) => void = (item: StickerItem): void => {};
  /** 右键 → 复制贴纸 */
  @Param onCopySticker: (item: StickerItem) => void = (item: StickerItem): void => {};
  /** 右键 → 打开所属贴纸集 */
  @Param onOpenSet: (item: StickerItem) => void = (item: StickerItem): void => {};
  /** 收藏 tab (true → hover 显示 ✕ 删除角标; 非收藏 tab/搜索网格不显示) */
  @Param inFavoriteTab: boolean = false;
  @Local hovered: boolean = false;

  /** @ReusableV2 复用钩子: @Local 不随复用自动重置 (契约 §2.1.D / REFERENCE §6.1#10) —
   *  防旧项 hover 放大态残留到新贴纸 (防滚动串格) */
  aboutToReuse(): void {
    this.hovered = false;
  }

  /** 预览内容是否已加载 (webp/webm 预览路径就绪, tgs 动画视图常驻) — emoji 占位不放大 */
  private hasPreview(): boolean {
    if (this.item.format === 'tgs') return true;
    if (this.item.format === 'webm' && this.webmPlayer.of(this.item.id).length > 0) return true;
    return this.previewOf(this.item.id).length > 0;
  }

  /** 网格 tgs 显示宽: 高贴纸按宽高比收缩, 最长边 ≤64vp (与 webm/webp 64×64 contain 预览同口径;
   *  防高贴纸高度 64/aspect > 72vp 单元格而溢出压住相邻行) */
  private gridStickerSize(): number {
    const w = stickerAnimSize(this.item.width);
    const h = stickerAnimSize(this.item.height);
    if (w > 0 && h > w) {
      return Math.max(1, Math.round(64 * w / h));
    }
    return 64;
  }

  /** 贴纸右键菜单 (收藏/取消收藏; 复制贴纸/打开贴纸集; 收藏 tab 内为取消收藏) */
  @Builder
  stickerMenu(item: StickerItem) {
    Menu() {
      MenuItem({ content: this.isFavorite(item) ? rs('gif_unfavorite_btn', '★ 取消收藏') : rs('gif_favorite_btn', '☆ 收藏') })
        .onClick(() => { this.onToggleFavorite(item); })
      MenuItem({ content: rs('sticker_copy', '复制贴纸') })
        .onClick(() => { this.onCopySticker(item); })
      MenuItem({ content: rs('sticker_open_set', '打开贴纸集') })
        .onClick(() => { this.onOpenSet(item); })
    }
  }

  /** 贴纸预览: 已下载 webp 显示图片, 否则 emoji 占位 (公共组件 StickerThumbItem) */
  @Builder
  stickerPreview(item: StickerItem) {
    // 无关联 emoji → '📄' 兜底 (原 SYM_DOC 符号分支并入公共组件, 语义不变)
    StickerThumbItem({
      path: this.previewOf(item.id),
      emoji: item.emoji.length > 0 ? item.emoji : '📄',
    })
  }

  /** 网格项无障碍标签 (R46 A5, R45 C4 §5 #2 销项): 贴纸名(关联 emoji, 来自数据) + 静态提示 key;
   *  贴纸无 name 字段, emoji 即读屏可读名称 (ReactionTabs.ets:101 同款以 emoji 作名称先例);
   *  emoji 空 → 仅读操作提示, 不拼空名 */
  private stickerA11yLabel(item: StickerItem): string {
    const name = item.emoji.trim();
    const hint = rs('sticker_item_hint', '点击发送，右键或长按更多');
    return name.length > 0 ? name + ' ' + hint : hint;
  }

  build() {
    Column() {
      if (this.item.format === 'tgs') {
        // tgs 动画预览 (rlottie 循环播放)
        StickerAnimView({
          fileId: this.item.fileId,
          mediaWidth: stickerAnimSize(this.item.width),
          mediaHeight: stickerAnimSize(this.item.height),
          displaySize: this.gridStickerSize(),
        })
      } else if (this.item.format === 'webm') {
        // webm 动画 → 惰性下载本体 Video 静音循环 (VP8/VP9); 未就绪/失败降级静态缩略图。
        // 平台说明 (文档 UI-TDLIB-REBUILD §7.7/§13.6): 鸿蒙无独立 webm 贴纸解码器,
        // Video 组件是唯一官方途径; path 来自 download 完成 (webmPlayer.of), 等价 fdSrc,
        // 不喂空洞 temp 路径 (禁令 3)。
        if (this.webmPlayer.of(this.item.id).length > 0) {
          Video({ src: toFileUri(this.webmPlayer.of(this.item.id)), controller: this.webmPlayer.ctrl(this.item.id) })
            .width(64)
            .height(64)
            .controls(false)
            .autoPlay(true)
            .loop(true)
            .muted(true)
            .objectFit(ImageFit.Contain)
            // 视野外暂停, 回视野恢复 (与 tgs StickerAnimView 同款暂停逻辑)
            .onVisibleAreaChange([0.0], (isVisible: boolean, currentRatio: number) => {
              this.webmPlayer.onVisChanged(this.item.id, isVisible);
            })
            // 播放失败 → markPlayFailed 从可播索引剔除并 emitPaths 驱动重渲染 → 回退静态缩略图 (无黑屏;
            // R15 10c 联动已接线, markPlayFailed 见 StickerWebmPlayer.ets:103)
            .onError(() => {
              this.webmPlayer.markPlayFailed(this.item.id);
            })
        } else {
          this.stickerPreview(this.item)
        }
      } else {
        // webp 本体静态预览 (previewPaths 已按格式预下载)
        this.stickerPreview(this.item)
      }
      // A5 (R42): 收藏 tab 内 hover → 右上角 ✕ 删除角标 (tdesktop stickerHasDeleteButton
      // 语义: 仅收藏区段显示; 单击即取消收藏 — onToggleFavorite 在收藏 tab 恒走
      // removeFavoriteSticker 分支, 缓存作废/网格移除/失败守卫与右键菜单同链)
      if (this.inFavoriteTab && this.hovered) {
        Text('✕')
          .fontSize(10)
          .width(18)
          .height(18)
          .textAlign(TextAlign.Center)
          .fontColor(Color.White)
          .backgroundColor($r('app.color.pc_red'))
          .borderRadius(9)
          // R6-8: 原 {top,right} 非法键 → 角标落格中央; 右上角贴格 (markAnchor 范式)
          .position({ x: '100%', y: 0 })
          .markAnchor({ x: '100%', y: 0 })
          .offset({ x: -2, y: 2 })
          // 角标自身 onClick 消费点击, 不触发父级 Column 的 onSend (ArkUI 点击不冒泡)
          .onClick(() => { this.onToggleFavorite(this.item); })
          .accessibilityText(rs('gif_unfavorite_btn', '★ 取消收藏'))
      }
    }
    // C8: 贴纸项宽度自适应单元格 (消息栏最窄 260vp 时 4 列格宽仅 ~58vp, 固定 72 溢出 14vp):
    // 100% 随格宽收缩, constraintSize maxWidth 72 保正常面板宽度下与旧 72 尺寸一致
    .width('100%')
    .constraintSize({ maxWidth: 72 })
    .height(72)
    .borderRadius(8)
    .justifyContent(FlexAlign.Center)
    // hover 且预览已加载 → 放大预览 (120ms 隐式动画; emoji 占位/未加载不放大)
    .scale(this.hovered && this.hasPreview() ? { x: 1.15, y: 1.15 } : { x: 1, y: 1 })
    .onHover((h: boolean) => {
      this.hovered = h;
    })
    .animation({ duration: 120, curve: Curve.EaseOut })
    .onClick(() => {
      this.onSend(this.item);
    })
    // R46 A5: 网格项本体无障碍标签 (R45 C4 §5 #2 登记销项) — 贴纸名 + 操作提示,
    // 读屏用户无需 hover ✕ 角标/手势即可直达点击发送与右键(长按)更多入口
    .accessibilityText(this.stickerA11yLabel(this.item))
    // 右键/长按 → 收藏/取消收藏 (R43 A3: 补 LongPress 双绑打通触屏收藏入口;
    // 双 ResponseType 可共存于同一组件, SearchHistoryList.ets:78-79 同款先例;
    // GifPanel 同款交互)
    .bindContextMenu(this.stickerMenu(this.item), ResponseType.RightClick)
    .bindContextMenu(this.stickerMenu(this.item), ResponseType.LongPress)
  }
}

/** 贴纸网格 (已安装集 / emoji 搜索结果共用渲染, 懒加载数据源) */
@ComponentV2
export struct StickerGrid {
  /** 贴纸网格懒加载数据源 */
  @Param ds: StickerDataSource = new StickerDataSource();
  /** webm 播放控制 (惰性下载本体/控制器复用/视野暂停) */
  @Param webmPlayer: StickerWebmPlayer = new StickerWebmPlayer();
  /** 预览路径查询 (previewPaths id→path; 空串 → emoji 占位) */
  @Param previewOf: (id: string) => string = (id: string): string => '';
  /** 是否已收藏 (菜单文案 收藏/取消收藏) */
  @Param isFavorite: (item: StickerItem) => boolean = (item: StickerItem): boolean => false;
  /** 点击贴纸 → 发送 */
  @Param onSend: (item: StickerItem) => void = (item: StickerItem): void => {};
  /** 右键 → 收藏/取消收藏 */
  @Param onToggleFavorite: (item: StickerItem) => void = (item: StickerItem): void => {};
  /** 右键 → 复制贴纸 */
  @Param onCopySticker: (item: StickerItem) => void = (item: StickerItem): void => {};
  /** 右键 → 打开所属贴纸集 */
  @Param onOpenSet: (item: StickerItem) => void = (item: StickerItem): void => {};
  /** 收藏 tab (透传 StickerGridItem: hover 显示 ✕ 删除角标; 非收藏 tab/搜索网格默认 false) */
  @Param inFavoriteTab: boolean = false;

  build() {
    Grid() {
      LazyForEach(this.ds, (item: StickerItem) => {
        GridItem() {
          // 项内容/菜单/hover 放大均在 StickerGridItem 内 (hover 态项内自持, 防整网格重渲染)
          StickerGridItem({
            item: item,
            webmPlayer: this.webmPlayer,
            previewOf: (id: string): string => this.previewOf(id),
            isFavorite: (it: StickerItem): boolean => this.isFavorite(it),
            onSend: (it: StickerItem): void => { this.onSend(it); },
            onToggleFavorite: (it: StickerItem): void => { this.onToggleFavorite(it); },
            onCopySticker: (it: StickerItem): void => { this.onCopySticker(it); },
            onOpenSet: (it: StickerItem): void => { this.onOpenSet(it); },
            inFavoriteTab: this.inFavoriteTab,
          })
        }
        // C8: 网格项不固定 72 宽 (默认撑满单元格, 窄消息栏时随格宽收缩), 72 上限由内部
        // StickerGridItem 根 Column 的 constraintSize 控制 — 与 StickerPanel 骨架屏同款自适应
        .onAppear(() => {
          // 网格项可见时惰性请求 webm 本体 (builder 内不能放语句, 挂 onAppear)
          this.webmPlayer.ensureBody(item);
        })
        .height(72)
      }, (item: StickerItem) => item.id)
    }
    .columnsTemplate('1fr 1fr 1fr 1fr')
    .columnsGap(4)
    .rowsGap(4)
    .width('100%')
    .layoutWeight(1)
    .padding(8)
    .scrollBar(BarState.Off)
    // 预渲染两行, 滑动不白块
    .cachedCount(8)
  }
}

import { InlineBotItem, rs } from '@tgoh/core';
import { toFileUri } from '@tgoh/utils';
import { SYM_DOC, SYM_EDIT, SYM_FILM, SYM_LINK, SYM_MIC, SYM_MUSIC_NOTE, SYM_PALETTE, SYM_PERSON } from '@tgoh/uicomponents';

/**
 * Inline bot 结果浮层
 * 输入 @bot query 弹出 bot 内联查询结果网格, 点击直接发送。
 * 纯展示组件: 结果列表/加载态/分页由 Composer 持有, 点击经回调上抛。
 *
 * - items: 查询结果列表
 * - loading: 查询中
 * - hasMore: nextOffset 非空 (可继续分页)
 * - onPick: 点击结果回调 (Composer 负责 sendInlineQueryResultMessage)
 * - onLoadMore: 滚动到底回调 (Composer 负责拉 next_offset);
 *   结果较少无法滚动 (onReachEnd 不触发) 时, 面板底部另有"加载更多"兜底按钮
 *
 * 38-8 游戏结果 (inlineQueryResultGame, td_api.h:12187): 与其余类型同链路 —
 * 点击 onPick → Composer.pickInlineResult → sendInlineQueryResultMessage
 * (td_api.h:58454, result_id 原样直发, 与 article/photo 无差别); 客户端无需构造
 * inputInlineQueryResultGame (该构造器属 bot 应答侧枚举, td_api.h:13141, 用户端零引用为正确形态)。
 * 游戏结果顶层无 title/description 字段 (标题在 game_.title 内嵌对象), mapper 未上提 →
 * 本面板对 game 类型兜底显示「游戏」标签 (下标题行)。
 */

/** 渲染签名 (LazyForEach key 与数据源差分共用; 键含签名 → 内容变键变 → onDataChange 必重建该项,
 *  对齐 DialogsDataSource / Models.ets:759 B04 教训 "同键 onDataChange 不刷新") */
function inlineItemSig(item: InlineBotItem): string {
  return item.id + '#' + item.thumbFileId + '#' + item.thumbPath + '#' + item.title + '#' + item.type;
}

/**
 * Inline 结果网格 LazyForEach 数据源 (契约§5.2: 结果可能 >50 时禁止 ForEach 全量建行;
 * 对齐 TGMentionPanel.MentionDataSource 同族范式: 数据由父组件 @Param 透传, @Monitor 回调同步)。
 * V3-E13 (V17 O2): update 按 id 序列差分 — 旧序列为新序列前缀 → 逐项签名 diff (onDataChange) +
 * 尾部 onDataAdd (翻页追加), 免整表 onDataReloaded 重建可视窗 (Composer.preloadInlineThumbs
 * 每次下载完成回填即整表通知, 50 项≈50 次整窗重建); 结构变 (新查询替换/重排) 兜底 onDataReloaded。
 */
class InlineBotDataSource implements IDataSource {
  private items: InlineBotItem[] = [];
  private listeners: DataChangeListener[] = [];

  totalCount(): number {
    return this.items.length;
  }

  getData(index: number): InlineBotItem {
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

  /** 同步数据源 (父组件更新 items 时由 @Monitor 调用; 差分增量通知, 仅结构变走 onDataReloaded) */
  update(items: InlineBotItem[]): void {
    const prev = this.items;
    this.items = items;
    if (this.listeners.length === 0) {
      return;
    }
    // 首次填充 (aboutToAppear 初值 / 空→非空): LazyForEach 首建即读当前数据, 无需通知
    if (prev.length === 0) {
      return;
    }
    // 旧 id 序列必须为新序列前缀 (同序同 id): 翻页追加/原地回填; 否则结构变 (新查询替换) → 整表
    let prefixOk: boolean = prev.length <= items.length;
    if (prefixOk) {
      for (let i = 0; i < prev.length; i++) {
        if (prev[i].id !== items[i].id) {
          prefixOk = false;
          break;
        }
      }
    }
    if (!prefixOk) {
      for (const l of this.listeners) {
        l.onDataReloaded();
      }
      return;
    }
    // 前缀稳定: 逐项签名 diff → onDataChange (仅变项重建, 键含签名保证必刷新);
    // 尾部新增 → 升序逐条 onDataAdd (对齐 SharedMediaDataSource/HistoryDataSource, 保滚动位)
    for (let i = 0; i < prev.length; i++) {
      if (inlineItemSig(prev[i]) !== inlineItemSig(items[i])) {
        for (const l of this.listeners) {
          l.onDataChange(i);
        }
      }
    }
    for (let i = prev.length; i < items.length; i++) {
      for (const l of this.listeners) {
        l.onDataAdd(i);
      }
    }
  }
}

@ComponentV2
export struct TGInlineBotPanel {

  @Param items: InlineBotItem[] = [];
  @Param loading: boolean = false;
  @Param hasMore: boolean = false;
  @Param onPick: (item: InlineBotItem) => void = () => {};
  @Param onLoadMore: () => void = () => {};

  /** 结果网格 LazyForEach 数据源 */
  private ds: InlineBotDataSource = new InlineBotDataSource();

  aboutToAppear(): void {
    // 首次挂载不触发 @Monitor, 手动同步初值
    this.ds.update(this.items);
  }

  /** @Monitor: 父组件更新 items (新查询/翻页追加) 时同步数据源 */
  @Monitor('items')
  private syncItems(): void {
    this.ds.update(this.items);
  }

  private rowHeight(): number {
    // 收紧 (原 +40): 内容 ≤2 行时网格仍不可滚动, onReachEnd 不触发 → 分页靠下方"加载更多"按钮兜底
    // 单元格高 78 (缩略图 64 + 标题行 12 + 上边距 2); 行距 6 + 内边距 16 → r 行网格高 = r*84+10,
    // 原 r*96+20 高估 22~42vp, 网格底与"加载更多"按钮间出现空洞且浮层整体偏高;
    // 空态 (查询中/无结果) 内容高 120 与空值兜底一致 (第 6 波对齐, 防 24vp 浮高)
    return Math.min(240, this.items.length > 0 ? Math.ceil(this.items.length / 3) * 84 + 10 : 120);
  }

  /** 面板总高 (网格 + "加载更多"行), 用于绝对定位 */
  private panelHeight(): number {
    return this.rowHeight() + (this.hasMore && this.items.length > 0 ? 34 : 0);
  }

  build() {
    Column() {
      if (this.loading && this.items.length === 0) {
        Column() {
          Text(rs('inline_searching', '正在查询…')).fontSize(12).fontColor($r('app.color.pc_text_hint'))
        }
        .width('100%')
        .height(120)
        .justifyContent(FlexAlign.Center)
      } else if (this.items.length === 0) {
        Column() {
          Text(rs('no_results', '无结果')).fontSize(12).fontColor($r('app.color.pc_text_hint'))
        }
        .width('100%')
        .height(120)
        .justifyContent(FlexAlign.Center)
      } else {
        Grid() {
          LazyForEach(this.ds, (item: InlineBotItem) => {
            GridItem() {
              Column() {
                if (item.thumbFileId > 0 && this.thumbPathOf(item).length > 0) {
                  Image(toFileUri(this.thumbPathOf(item)))
                    .width('100%')
                    .height(64)
                    .objectFit(ImageFit.Cover)
                    .borderRadius(4)
                    .sourceSize({ width: 120, height: 80 })
                } else {
                  Column() {
                    // 类型图标: 有 sys.symbol 等价物用矢量, 否则 emoji 回退
                    if (typeof this.typeIcon(item.type) !== 'string') {
                      SymbolGlyph(this.typeIcon(item.type) as Resource)
                        .fontSize(22)
                    } else {
                      Text(this.typeIcon(item.type) as string)
                        .fontSize(22)
                    }
                  }
                  .width('100%')
                  .height(64)
                  .backgroundColor($r('app.color.pc_hover'))
                  .borderRadius(4)
                  .justifyContent(FlexAlign.Center)
                }
                Text(item.title.length > 0 ? item.title : (item.type === 'game' ? rs('game', '游戏') : item.type))
                  .fontSize(10)
                  .fontColor($r('app.color.pc_text'))
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                  .width('100%')
                  .margin({ top: 2 })
              }
              .width('100%')
              .onClick(() => { this.onPick(item); })
            }
          }, (item: InlineBotItem) => inlineItemSig(item))
        }
        .columnsTemplate('1fr 1fr 1fr')
        .rowsGap(6)
        .columnsGap(6)
        .padding(8)
        .width('100%')
        .height(this.rowHeight())
        .onReachEnd(() => {
          if (this.hasMore && !this.loading) {
            this.onLoadMore();
          }
        })
        // 兜底"加载更多": 结果较少时 Grid 内容不足, onReachEnd 永不触发, 分页只能靠此按钮;
        // 分页加载中显示"加载中…" (Composer 拉 next_offset 期间复用此行做加载指示)
        if (this.hasMore) {
          Text(this.loading ? rs('loading', '加载中…') : rs('inline_load_more', '加载更多…'))
            .fontSize(12)
            .fontColor(this.loading ? $r('app.color.pc_text_hint') : $r('app.color.pc_accent'))
            .width('100%')
            .height(30)
            .margin({ top: 4 })
            .textAlign(TextAlign.Center)
            .onClick(() => {
              if (!this.loading) {
                this.onLoadMore();
              }
            })
        }
      }
    }
    .width(320)
    .backgroundColor($r('app.color.pc_header'))
    .borderRadius(10)
    .shadow({ radius: 16, color: $r('app.color.pc_shadow'), offsetY: 4 })
    .border({ width: 1, color: $r('app.color.pc_divider') })
    .position({ x: 12, y: -this.panelHeight() - 6 })
  }

  /** 类型图标 (有 sys.symbol 等价物返回 Resource, 否则返回 emoji 字符串) */
  private typeIcon(type: string): Resource | string {
    switch (type) {
      case 'article': return SYM_LINK;
      // 图标: 🖼 相册 无 sys.symbol 等价物 (photo 无效), 保留 emoji
      case 'photo': return '🖼';
      case 'sticker': return SYM_PALETTE;
      // 图标: 🎞 动画 无 sys.symbol 等价物, 保留 emoji
      case 'animation': return '🎞';
      // GIF 结果: bot 透传 gif/mpeg4gif (TDLib 通常归一为 animation), 与动画同用 🎞, 不再回退编辑笔
      case 'gif': return '🎞';
      case 'mpeg4gif': return '🎞';
      case 'audio': return SYM_MUSIC_NOTE;
      // 语音留言 (inlineQueryResultVoiceNote → 小写 voicenote)
      case 'voicenote': return SYM_MIC;
      case 'video': return SYM_FILM;
      case 'document': return SYM_DOC;
      // 图标: 📍 位置 无 sys.symbol 等价物 (location 无效), 保留 emoji
      case 'location': return '📍';
      case 'contact': return SYM_PERSON;
      // 图标: 🏛 地点 无 sys.symbol 等价物, 保留 emoji
      case 'venue': return '🏛';
      // 图标: 🎮 游戏 无 sys.symbol 等价物, 保留 emoji
      case 'game': return '🎮';
      default: return SYM_EDIT;
    }
  }

  private thumbPathOf(item: InlineBotItem): string {
    // 缩略图路径已由 Composer.preloadInlineThumbs 下载回填 (thumbFileId > 0 时)
    return item.thumbPath;
  }
}

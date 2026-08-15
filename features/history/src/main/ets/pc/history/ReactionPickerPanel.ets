import { AppConfig, rs } from '@tgoh/core';
import { TDLibService } from '@tgoh/core';
import { History, TGMessage, TGReaction } from '@tgoh/core';
import { TGEmojiLoader, EmojiCellState, TextSegment } from '@tgoh/core';
import { SYM_BOLT, SYM_CLOCK, SYM_SEARCH } from '@tgoh/uicomponents';
import { Logger } from '@tgoh/utils';
import { toFileUri } from '@tgoh/utils';
import { StickerAnimView } from './StickerAnimView';
import { EMOJI_CATEGORIES, TAB_ICONS } from './ReactionData';
// R24 15-7: 选中反应飞出动画 (ReactionFlyView 共享帧 + getEmojiReaction TGS 拉取, 同 TGReactionsRow 链路)
import { ReactionFlyView, fetchEmojiReactionTgs } from '../../message/meta/TGReactionsRow';

const L: Logger = Logger.module('ReactionPickerPanel');

/** 反应主网格 LazyForEach 数据源 (R38 FIX-08 虚拟化: 数百 emoji 只渲染可视区; 同 GifDataSource 范式)。
 *  整体替换 update() → onDataReloaded 全量重建; key = emoji 序列本身 (分类表内唯一性已核验,
 *  recentEmojis 前插去重, 见 report-R38-fix-08) */
class ReactionGridDataSource implements IDataSource {
  private items: string[] = [];
  private listeners: DataChangeListener[] = [];

  totalCount(): number {
    return this.items.length;
  }

  getData(index: number): string {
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

  update(items: string[]): void {
    this.items = items;
    for (const l of this.listeners) {
      l.onDataReloaded();
    }
  }
}

/**
 * 完整表情反应选择面板
 * 从 TDLib getMessageAvailableReactions 获取聊天可用反应 + 内置常见 emoji 分类
 * 点击 emoji → 回调 onPick(emoji) → 调用 History.toggleReaction
 * 首 Tab 最近使用 (AppConfig 持久化, 过滤到可用集合内) + 顶部搜索框
 * R22 10-2b: 自定义反应区 — getMessageAvailableReactions.allow_custom_emoji (td_api.h:1537)
 * 为 true 时在搜索框下方渲染自定义 emoji 候选横条 (已装 emoji 贴纸集收集, 同 EmojiPanel
 * loadCustomEmojis 直调模式; 渲染复用 TGEmojiLoader 元数据/下载管线), 点击 toggle 自定义反应
 * (reactionTypeCustomEmoji, td_api.h:27707; 已选 → removeMessageReaction, 未选 →
 * setMessageReaction customEmojiId 分支; 面板内闭环, 不依赖 MessageMenu 接线)
 */
@ComponentV2
export struct ReactionPickerPanel {
  @Param chatId: number = 0;
  @Param messageId: number = 0;
  @Param onPick: (emoji: string) => void = () => {};
  @Param onClose: () => void = () => {};

  @Local serverEmojis: string[] = [];
  @Local activeTab: number = 0;
  @Local loading: boolean = false;
  /** 搜索关键词 (非空时网格走 searchResults) */
  @Local searchQuery: string = '';
  // ===== R22 10-2b: 自定义反应区 (allow_custom_emoji 门控) =====
  /** 会话允许自定义反应 (availableReactions.allow_custom_emoji, td_api.h:1537; false=无自定义区) */
  @Local allowCustomEmoji: boolean = false;
  /** 自定义反应候选 (已装 emoji 贴纸集 custom_emoji_id 收集, 同 EmojiPanel.loadCustomEmojis 直调模式) */
  @Local customEmojiIds: string[] = [];
  /** 自定义表情贴纸已下载路径 (TGEmojiLoader 回调整体赋值触发重渲染; 键=custom_emoji_id) */
  @Local emojiPaths: Map<string, string> = new Map<string, string>();
  /** 当前消息已选自定义反应 id (打开时从 History 消息模型查询; 普通 emoji 反应不影响) */
  @Local chosenCustom: string = '';
  /** 自定义表情加载器 (getCustomEmojiStickers 元数据 + 下载缓存, 同 MessageBubble/ReactionListPanel 模式) */
  private emojiLoader: TGEmojiLoader = new TGEmojiLoader((paths: Map<string, string>): void => {
    this.emojiPaths = paths;
  }, (): Map<string, string> => this.emojiPaths);
  /** 已装 emoji 贴纸集拉取进行中 (防重复加载) */
  private customLoading: boolean = false;
  /** 已装 emoji 贴纸集拉取完成 (成功/失败均置位; 失败保持空列表 → 区域隐藏) */
  private customLoaded: boolean = false;

  // ===== R24 15-7: 选中反应飞出动画 (面板内反馈; 占位先行, TGS 素材异步替换) =====
  /** 飞出动画运行键 (空=无动画; 新点击递增覆盖旧动画) */
  @Local flyKey: string = '';
  /** 飞出动画 emoji (占位模式主体) */
  @Local flyEmoji: string = '';
  /** 飞出动画 TGS 本地路径 (空=渐变缩放占位) */
  @Local flyTgs: string = '';
  /** 动画代数 (点击自增; 异步素材就绪按代数守卫, 防旧动画串新帧) */
  private flySeq: number = 0;
  /** 选择后延迟关闭定时器 (给飞层留可见窗口 ~500ms) */
  private flyTimer: number = -1;
  /** R38 FIX-08: 主网格懒加载数据源 (currentEmojis 分类/最近/服务器/搜索共用; LazyForEach 虚拟化) */
  private gridDs: ReactionGridDataSource = new ReactionGridDataSource();

  aboutToAppear(): void {
    this.loadServerReactions();
    // 已选自定义反应高亮 (消息在本地模型中; 未加载按未选处理)
    this.syncChosenCustom();
    // R38 FIX-08: LazyForEach 初始数据同步 (aboutToAppear 先于首次 build, 防首帧空网格)
    this.gridDs.update(this.currentEmojis());
  }

  aboutToDisappear(): void {
    if (this.flyTimer > 0) {
      clearTimeout(this.flyTimer);
      this.flyTimer = -1;
    }
  }

  /** 选择反应: 占位动画先行 (渐变缩放), 素材异步就绪后替换为 TGS 播放 */
  private startFly(emoji: string, customId: string): void {
    const seq = ++this.flySeq;
    this.flyKey = String(seq);
    this.flyEmoji = emoji.length > 0 ? emoji : '✨';
    this.flyTgs = '';
    this.loadFlyAsset(seq, emoji, customId);
  }

  /** 异步加载动画素材: 自定义反应复用已下载贴纸, 普通 emoji 走 getEmojiReaction */
  private async loadFlyAsset(seq: number, emoji: string, customId: string): Promise<void> {
    let path = '';
    if (customId.length > 0) {
      // 自定义反应: 复用候选区已下载贴纸 (仅 tgs 可 rlottie 播放; webp/webm 保持占位)
      const st = this.cellOf(customId);
      if (st.format === 'tgs' && st.path.length > 0) {
        path = st.path;
      }
    } else {
      // 普通 emoji: appear/activate 动画贴纸 (仅 tgs; 无素材时保持占位)
      path = await fetchEmojiReactionTgs(emoji);
    }
    if (path.length > 0 && this.flyKey === String(seq)) {
      this.flyTgs = path;
    }
  }

  /** 选择后延迟关闭: 反应已即时下发 (onPick/直调 TDLib), 面板留 ~500ms 展示飞出动画 */
  private closeDelayed(): void {
    if (this.flyTimer > 0) {
      clearTimeout(this.flyTimer);
      this.flyTimer = -1;
    }
    this.flyTimer = setTimeout((): void => {
      this.flyTimer = -1;
      this.onClose();
    }, 500);
  }

  private async loadServerReactions(): Promise<void> {
    if (this.chatId === 0 || this.messageId <= 0) return;
    this.loading = true;
    try {
      const res = await TDLibService.getInstance().getMessageAvailableReactions(this.chatId, this.messageId);
      // availableReactions{top_reactions, recent_reactions, popular_reactions, allow_custom_emoji, are_tags} (td_api.tl:7228)
      // 原读 res['reactions'] — 该字段不存在 → 服务器反应 tab 恒空, 链路实际被硬编码分类绕过。
      // 面板取 top_reactions ("List of reactions to be shown at the top", 官方建议首屏集合);
      // 每个 availableReaction{type:ReactionType, needs_premium} (tl:7219), 内层 type 解析保持原样。
      // 踩坑: recent/popular 为排序补充集 (PC 端选择器分区展示), 平面网格先只取 top, 合并方案见 impl_02.md。
      const reactions = res['top_reactions'] as Object[] | undefined;
      const list: string[] = [];
      if (reactions && Array.isArray(reactions)) {
        for (let i = 0; i < reactions.length; i++) {
          const item = reactions[i] as Record<string, Object>;
          const type = item['type'] as Record<string, Object> | undefined;
          if (type && (type['@type'] as string) === 'reactionTypeEmoji') {
            const e = type['emoji'] as string;
            if (e.length > 0) {
              list.push(e);
            }
          }
        }
      }
      this.serverEmojis = list;
      // R22 10-2b: allow_custom_emoji 门控自定义反应区 (td_api.h:1537);
      // 允许时后台懒加载已装 emoji 贴纸集候选 (失败降级: 区域隐藏, 不影响普通反应)
      this.allowCustomEmoji = (res['allow_custom_emoji'] as boolean) === true;
      if (this.allowCustomEmoji) {
        this.loadCustomEmojis();
      }
    } catch (e) {
      // 服务器反应加载失败，仍可使用内置分类
      L.warn('loadServerReactions failed: %{public}s', JSON.stringify(e));
    } finally {
      // 槽位消失统一修正: 加载失败或加载成功但集合为空, 服务器 tab 槽位都消失,
      // activeTab 相应前移 (原 catch 仅修 >1 漏了停在服务器 tab 的 activeTab=1 情形,
      // 且成功返回空时完全不修 → 高亮与内容错位)
      if (this.serverEmojis.length === 0 && this.activeTab > 0) {
        this.activeTab -= 1;
      }
      this.loading = false;
      // R38 FIX-08: 服务器反应就绪/activeTab 修正 → 主网格 LazyForEach 数据源同步
      this.gridDs.update(this.currentEmojis());
    }
  }

  // ===== R22 10-2b: 自定义反应区逻辑 =====

  /** 已选自定义反应高亮同步 (History 消息模型 TGReaction.isCustom/customEmojiId/chosen) */
  private syncChosenCustom(): void {
    const msg = History.getInstance().getMessages().find((m: TGMessage): boolean => m.id === this.messageId);
    if (msg === undefined) {
      this.chosenCustom = '';
      return;
    }
    for (const r of msg.reactions) {
      if (r.isCustom && r.chosen) {
        this.chosenCustom = r.customEmojiId;
        return;
      }
    }
    this.chosenCustom = '';
  }

  /** 懒加载已装 emoji 贴纸集 (getInstalledStickerSets sticker_type=stickerTypeCustomEmoji →
   *  逐集 getStickerSet 收集 full_type.custom_emoji_id 跨集去重; R53 Y02b 收敛至
   *  TDLibService.getInstalledStickerSets(stickerType) 可选参)。
   *  集数上限 6 / id 上限 100 (每集一次 getStickerSet RPC, 顺序拉取限流, 平铺横条控渲染规模) */
  private async loadCustomEmojis(): Promise<void> {
    if (this.customLoading || this.customLoaded) return;
    this.customLoading = true;
    try {
      const stickerType: Record<string, Object> = { '@type': 'stickerTypeCustomEmoji' };   // td_api.h:32287
      const res = await TDLibService.getInstance().getInstalledStickerSets(stickerType);
      const sets = (res['sets'] as Record<string, Object>[]) ?? [];
      const seen: Set<string> = new Set<string>();
      const ids: string[] = [];
      for (let i = 0; i < sets.length && i < 6 && ids.length < 100; i++) {
        const setId: string = (sets[i]['id'] as string) ?? '';
        if (setId.length === 0) continue;
        try {
          const detail = await TDLibService.getInstance().getStickerSet(setId);
          const stickers = (detail['stickers'] as Record<string, Object>[]) ?? [];
          for (const s of stickers) {
            // custom_emoji_id 在 sticker.full_type (stickerFullTypeCustomEmoji, td_api.h:32137) 内, 非顶层
            const fullType = s['full_type'] as Record<string, Object> | undefined;
            const ceId = fullType ? String(fullType['custom_emoji_id'] ?? '') : '';
            if (ceId.length > 0 && !seen.has(ceId)) {
              seen.add(ceId);
              ids.push(ceId);
              if (ids.length >= 100) break;
            }
          }
        } catch (e) {
          // 单集拉取失败: 跳过该集, 不影响其余集 (降级展示已拉到部分)
        }
      }
      if (ids.length > 0) {
        this.customEmojiIds = ids;
        // 批量拉取贴纸元数据/下载 (loader 内部去重与账号前缀缓存, 渲染无需等待)
        const segs: TextSegment[] = [];
        for (const cid of ids) {
          segs.push(this.emojiSegOf(cid));
        }
        this.emojiLoader.loadCustomEmojis(segs);
      }
    } catch (e) {
      // 已装列表拉取失败: 保持空 → 区域隐藏 (静默, 不阻塞面板)
      L.warn('loadCustomEmojis failed: %{public}s', JSON.stringify(e));
    } finally {
      this.customLoading = false;
      this.customLoaded = true;
    }
  }

  /** 渲染状态解析用段 (cellState 仅取 customEmojiId, 复用加载器缓存; 同 ReactionListPanel.emojiSegOf) */
  private emojiSegOf(cid: string): TextSegment {
    return {
      text: '', bold: false, italic: false, code: false, strikethrough: false,
      underline: false, spoiler: false, isLink: false, url: '', isBlockquote: false,
      isCustomEmoji: true, customEmojiId: cid, kind: '', value: ''
    };
  }

  /** 渲染状态解析 (缓存查询集中在渲染前, 避免 builder 内多次 Map 访问; 同 ReactionListPanel 模式) */
  private cellOf(cid: string): EmojiCellState {
    return this.emojiLoader.cellState(this.emojiSegOf(cid), this.emojiPaths);
  }

  /** 自定义反应点击: toggle 语义 (已选 → removeMessageReaction, 未选 → add)。
   *  History.toggleReaction 仅承载文本 emoji (commons/core 禁改), 本处按同款载荷闭环:
   *  已选判定经 History 消息模型 (消息未加载 → 按未选处理, add 幂等);
   *  未选走 TDLibService.setMessageReaction customEmojiId 分支 (reactionTypeCustomEmoji,
   *  td_api.h:27707, int64 以 string 传输防精度丢失); 已选走 TDLibService.removeMessageReaction
   *  (R53 Y02b 收敛, 载荷同 History.toggleReaction 取消分支)。结果由 updateMessageInteractionInfo
   *  事件回流 (本 fork updateMessageReactions 为 bot 专属事件, 普通用户收不到, 见 r48-a15 §3.8) */
  private pickCustom(cid: string): void {
    if (cid.length === 0) return;
    const msg = History.getInstance().getMessages().find((m: TGMessage): boolean => m.id === this.messageId);
    const chosen = msg !== undefined && msg.reactions.some((r: TGReaction): boolean =>
      r.isCustom && r.customEmojiId === cid && r.chosen);
    if (chosen) {
      // R53 Y02b: 收敛至 TDLibService.removeMessageReaction (customEmojiId 分支, reactionType
      // 载荷收口 network 层; 载荷同 History.toggleReaction 取消分支)
      TDLibService.getInstance().removeMessageReaction(this.chatId, this.messageId, '', cid).catch(() => {
        // 取消失败静默 (对齐 History.toggleReaction 调用方 catch 模式)
      });
    } else {
      TDLibService.getInstance().setMessageReaction(this.chatId, this.messageId, '', false, cid).catch(() => {
        // 添加失败静默 (403 非 premium 等; 面板关闭后由调用方行为兜底)
      });
    }
    // R24 15-7: 选中自定义反应飞出动画 (复用已下载贴纸; 无 tgs/未就绪 → 渐变缩放占位)
    this.startFly('', cid);
    this.closeDelayed();
  }

  /** 自定义反应格 (tgs → StickerAnimView 动画, webp 本体/webm 缩略图 → Image, 未就绪 → 占位;
   *  已选高亮: pc_hover 背景 + accent 描边; 渲染模式同 EmojiPanel.stickerCell/ReactionListPanel.HeaderEmoji) */
  @Builder
  customCell(cid: string, st: EmojiCellState) {
    Stack({ alignContent: Alignment.Center }) {
      if (st.format === 'tgs' && st.fileId > 0) {
        StickerAnimView({
          fileId: st.fileId,
          mediaWidth: st.width,
          mediaHeight: st.height,
          displaySize: 40,
        })
      } else if (st.path.length > 0) {
        Image(toFileUri(st.path))
          .width(36)
          .height(36)
          .objectFit(ImageFit.Contain)
          .sourceSize({ width: 72, height: 72 })
      } else {
        Text('✨')
          .fontSize(18)
      }
    }
    .width(40)
    .height(40)
    .borderRadius(8)
    .backgroundColor(this.chosenCustom === cid ? $r('app.color.pc_hover') : Color.Transparent)
    .border({ width: 1, color: this.chosenCustom === cid ? $r('app.color.pc_accent') : Color.Transparent })
    .onClick(() => {
      this.pickCustom(cid);
    })
    .accessibilityText(rs('custom_emoji_reaction', '自定义表情反应'))
  }

  /** 服务器反应 tab 索引 (无服务器反应时为 -1)。
   *  加载完成前也保留槽位 (返回 1): 分类 tab 的索引计算在加载前后保持一致,
   *  否则 serverEmojis 从空→非空瞬间全部分类 tab 右移一位, 已点中的 tab 错位 */
  private serverTabIndex(): number {
    return (this.serverEmojis.length > 0 || this.loading) ? 1 : -1;
  }

  /** 本面板可用反应集合 (server + 内置分类), 缓存避免每帧重建 */
  private availableCacheKey: string = '';
  private availableCache: Set<string> = new Set<string>();
  private availableSet(): Set<string> {
    const key = this.serverEmojis.length + '|' + this.serverEmojis.join('');
    if (key !== this.availableCacheKey) {
      const s: Set<string> = new Set<string>(this.serverEmojis);
      for (const cat of EMOJI_CATEGORIES) {
        for (const e of cat) {
          s.add(e);
        }
      }
      this.availableCacheKey = key;
      this.availableCache = s;
    }
    return this.availableCache;
  }

  /** 最近使用 tab 数据源 (AppConfig 通用 emoji, 过滤到本面板可用集合内) */
  private recentAvailable(): string[] {
    const avail = this.availableSet();
    return AppConfig.getInstance().recentEmojis.filter((e: string): boolean => avail.has(e));
  }

  /** 搜索: 可用反应按 reaction 文本子串匹配 */
  private searchResults(): string[] {
    const q = this.searchQuery.trim().toLowerCase();
    if (q.length === 0) return [];
    const avail: string[] = Array.from(this.availableSet());
    const out: string[] = [];
    for (const e of avail) {
      if (e.toLowerCase().includes(q)) {
        out.push(e);
      }
    }
    return out;
  }

  private currentEmojis(): string[] {
    // 搜索态优先返回过滤结果
    if (this.searchQuery.trim().length > 0) {
      return this.searchResults();
    }
    // tab 0 = 最近使用
    if (this.activeTab === 0) {
      return this.recentAvailable();
    }
    if (this.activeTab === this.serverTabIndex()) {
      return this.serverEmojis;
    }
    const idx = this.activeTab - (this.serverTabIndex() >= 0 ? 2 : 1);
    if (idx >= 0 && idx < EMOJI_CATEGORIES.length) {
      return EMOJI_CATEGORIES[idx];
    }
    return this.recentAvailable();
  }

  build() {
    Stack({ alignContent: Alignment.Top }) {
      Column() {
      // 顶栏
      Row() {
        Text(rs('reaction', '反应'))
          .fontSize(15)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.pc_text'))
          .layoutWeight(1)
        Text('✕')
          .fontSize(18)
          .fontColor($r('app.color.pc_text_secondary'))
          .onClick(() => { this.onClose(); })
          .accessibilityText(rs('close', '关闭'))
      }
      .width('100%')
      .height(44)
      .padding({ left: 12, right: 12 })

      // 搜索框 (非空时网格走 searchResults)
      Row() {
        SymbolGlyph(SYM_SEARCH)
          .fontSize(13)
          .width(20)
          .fontColor([$r('app.color.pc_text_hint')])
        TextInput({ text: this.searchQuery, placeholder: rs('reaction_search_hint', '搜索反应') })
          .fontSize(12)
          .backgroundColor(Color.Transparent)
          .layoutWeight(1)
          .padding({ left: 2, right: 4 })
          .onChange((v: string) => {
            this.searchQuery = v;
            // R38 FIX-08: 搜索过滤结果 → 主网格 LazyForEach 数据源同步
            this.gridDs.update(this.currentEmojis());
          })
        if (this.searchQuery.length > 0) {
          Text('✕')
            .fontSize(12)
            .width(20)
            .textAlign(TextAlign.Center)
            .fontColor($r('app.color.pc_text_hint'))
            .onClick(() => {
              this.searchQuery = '';
              // R38 FIX-08: 清空搜索回分类视图 → 主网格数据源同步
              this.gridDs.update(this.currentEmojis());
            })
            .accessibilityText(rs('close', '关闭'))
        }
      }
      .width('100%')
      .height(30)
      .padding({ left: 8, right: 8 })
      .alignItems(VerticalAlign.Center)

      // R22 10-2b: 自定义反应区 (allow_custom_emoji 门控; 搜索态隐藏让出空间, 对齐分类栏行为)。
      // 候选横条: 标题 + 水平滚动网格; 点击 toggle 自定义反应 (pickCustom), 已选高亮
      if (this.searchQuery.trim().length === 0 && this.allowCustomEmoji && this.customEmojiIds.length > 0) {
        Row() {
          Text(rs('ring_custom', '自定义'))
            .fontSize(11)
            .fontColor($r('app.color.pc_text_hint'))
            .margin({ left: 8, right: 4 })
          Scroll() {
            Row({ space: 4 }) {
              ForEach(this.customEmojiIds, (cid: string) => {
                this.customCell(cid, this.cellOf(cid))
              }, (cid: string) => cid)
            }
            .padding({ left: 4, right: 4 })
          }
          .scrollable(ScrollDirection.Horizontal)
          .scrollBar(BarState.Off)
          .layoutWeight(1)
        }
        .width('100%')
        .height(46)
        .alignItems(VerticalAlign.Center)
      }

      // emoji 网格 (R38 FIX-08: LazyForEach 虚拟化 — 数百 emoji 只渲染可视区; 原 Scroll 包 Grid:
      // 外层 Scroll 不裁剪子高 → 网格全量撑开, LazyForEach 虚拟化失效 → 去掉外层 Scroll,
      // Grid 自身滚动; loading/空态分支各自 layoutWeight(1) 撑满滚动区)
      if (this.loading && this.activeTab === this.serverTabIndex() && this.serverTabIndex() >= 0) {
        Text(rs('loading', '加载中…'))
          .fontSize(13)
          .fontColor($r('app.color.pc_text_hint'))
          .width('100%')
          .textAlign(TextAlign.Center)
          .margin({ top: 24 })
          .layoutWeight(1)
      } else if (this.currentEmojis().length > 0) {
        Grid() {
          LazyForEach(this.gridDs, (emoji: string) => {
            GridItem() {
              Text(emoji)
                .fontSize(24)
                .width(40)
                .height(40)
                .textAlign(TextAlign.Center)
                .borderRadius(8)
                .onClick(() => {
                  // 选择反应写入最近使用
                  AppConfig.getInstance().addRecentEmoji(emoji);
                  // R24 15-7: 选中反应飞出动画 (占位先行, TGS 就绪替换; 延迟关闭展示)
                  this.startFly(emoji, '');
                  this.onPick(emoji);
                  this.closeDelayed();
                })
            }
          }, (emoji: string) => emoji)
        }
        .columnsTemplate('1fr 1fr 1fr 1fr 1fr 1fr 1fr 1fr')
        .rowsGap(2)
        .columnsGap(2)
        .width('100%')
        .layoutWeight(1)
        .scrollBar(BarState.Auto)
        .padding({ left: 8, right: 8 })
        // 预渲染两行, 滑动不白块 (同 StickerGrid)
        .cachedCount(8)
      } else if (this.searchQuery.trim().length > 0) {
        // 搜索无结果
        Text(rs('reaction_no_match', '未找到匹配的反应'))
          .fontSize(13)
          .fontColor($r('app.color.pc_text_hint'))
          .width('100%')
          .textAlign(TextAlign.Center)
          .margin({ top: 24 })
          .layoutWeight(1)
      } else if (this.activeTab === 0) {
        // 最近使用为空
        Text(rs('reaction_no_recent', '暂无最近使用的反应'))
          .fontSize(13)
          .fontColor($r('app.color.pc_text_hint'))
          .width('100%')
          .textAlign(TextAlign.Center)
          .margin({ top: 24 })
          .layoutWeight(1)
      }

      // 分类标签栏 (最前为最近使用 tab, 搜索态隐藏)
      if (this.searchQuery.trim().length === 0) {
        Row() {
          // 最近使用 tab
          Row() {
            SymbolGlyph(SYM_CLOCK)
              .fontSize(18)
              .fontColor([this.activeTab === 0 ? $r('app.color.pc_accent') : $r('app.color.pc_text_secondary')])
          }
          .width(36)
          .height(36)
          .justifyContent(FlexAlign.Center)
          .borderRadius(8)
          .backgroundColor(this.activeTab === 0 ? $r('app.color.pc_hover') : Color.Transparent)
          .onClick(() => { this.activeTab = 0; this.gridDs.update(this.currentEmojis()); })
          .accessibilityText(rs('reaction_recent', '最近使用'))
          // 服务器可用反应 tab (加载中/已加载均显示槽位; 仅加载完成后可点击)
          if (this.serverEmojis.length > 0 || this.loading) {
            Row() {
              SymbolGlyph(SYM_BOLT)
                .fontSize(18)
                .fontColor([this.activeTab === 1 ? $r('app.color.pc_accent') : $r('app.color.pc_text_secondary')])
            }
            .width(36)
            .height(36)
            .justifyContent(FlexAlign.Center)
            .borderRadius(8)
            .backgroundColor(this.activeTab === 1 ? $r('app.color.pc_hover') : Color.Transparent)
            .enabled(this.serverEmojis.length > 0)
            .onClick(() => { this.activeTab = 1; this.gridDs.update(this.currentEmojis()); })
            .accessibilityText(rs('reaction_server', '服务器反应'))
          }
          ForEach(TAB_ICONS, (icon: string, idx: number) => {
            Text(icon)
              .fontSize(18)
              .width(36)
              .height(36)
              .textAlign(TextAlign.Center)
              .borderRadius(8)
              .backgroundColor((this.serverTabIndex() >= 0 ? this.activeTab - 2 : this.activeTab - 1) === idx ? $r('app.color.pc_hover') : Color.Transparent)
              .onClick(() => {
                this.activeTab = this.serverTabIndex() >= 0 ? idx + 2 : idx + 1;
                // R38 FIX-08: 分类切换 → 主网格 LazyForEach 数据源同步
                this.gridDs.update(this.currentEmojis());
              })
              .accessibilityText([rs('emoji', '表情'), rs('reaction_tab_gestures', '手势'), rs('reaction_tab_hearts', '爱心'), rs('tab_animals', '动物'), rs('tab_food', '食物')][idx])
          }, (icon: string, idx: number) => 'tab_' + idx)
        }
        .width('100%')
        .height(44)
        .justifyContent(FlexAlign.Center)
        .padding({ left: 4, right: 4 })
      }
    }
      .width('100%')
      .height(400)
      .backgroundColor($r('app.color.pc_header'))
      .borderRadius(12)
      .shadow({ radius: 32, color: $r('app.color.pc_shadow') })
      .clip(true)

      // R24 15-7: 选中反应飞出动画 (面板顶部居中反馈, 延迟关闭留可见窗口 ~500ms)
      if (this.flyKey.length > 0) {
        ReactionFlyView({
          emoji: this.flyEmoji,
          tgsPath: this.flyTgs,
        })
        .margin({ top: 64 })
      }
    }
    .width('90%')
    .constraintSize({ maxWidth: 360 })
  }
}

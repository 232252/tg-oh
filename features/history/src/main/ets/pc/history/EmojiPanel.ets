/**
 * PC 风 Emoji 面板 (tdesktop 编辑框 emoji 面板语义)
 * 分类 Tab (最近/笑脸/动物/食物/活动/旅行/物品/符号/旗帜) + 网格, 点击插入输入框光标处 (2c#11 修复)
 * 首 Tab 为"最近使用" (AppConfig 持久化, 前插去重, 面板读取截断至 24 条;
 *   AppConfig 存储上限 30 为表情/反应/贴纸共享字段, 保持不变)
 * 顶部搜索框, 输入关键词跨分类过滤 (内置中英文关键词表)
 * 顶部骰子入口 (R12 10-A + R15 10c): 搜索框下方白名单骰子行 (🎲🎯🏀⚽🎰🎳, emojies_send_dice
 *   appConfig 默认值), 白名单动态渲染 — getApplicationConfig 拉取 emojies_send_dice 成功或
 *   updateDiceEmojis 事件 (td_api.h:38694) 到达后, TDLibService 通知本面板重赋值重渲染;
 *   点击经 onSendDice 上抛直接发送骰子消息 (不入"最近使用" — 骰子是消息动作非 emoji 插入)
 * 分类/关键词数据表在 EmojiData.ets
 * R13 33-d: statusMode 状态选择模式 — 面板复用为"设置状态表情"选择器 (PC EmojiStatusPanel 语义,
 *   info_profile_emoji_status_panel.cpp): 候选 = 最近使用 + getDefaultEmojiStatuses 默认状态,
 *   渲染经 getCustomEmojiStickers 元数据 (tgs→StickerAnimView, webp 本体/webm 缩略图→Image);
 *   premium 点击直接 setEmojiStatus, 非 premium 点击上抛 onRequirePremium (升级引导);
 *   当前状态高亮 + 清除按钮 (setEmojiStatus(null))
 * R14 33-f: 状态模式完整接线 — ① 当前状态/到期自拉: 原 currentStatusId 由调用方传入但全仓
 *   无调用方传值 (死参数) → 打开面板时 getMe 经完整 mapper 链 (tdUserToTGUser → applyUserSelfFlag
 *   → tdEmojiStatusToTGEmojiStatus) 自行解析, 高亮/预览不再依赖外部; ② 状态时长选择
 *   (永久/1小时/1天/7天/30天, PC EmojiStatusPanel 时长语义) → setEmojiStatus(expiration_date,
 *   td_api.h:60374 核对该字段在 emojiStatus 对象内, TDLibService.setEmojiStatus 已支持);
 *   ③ 设置/清除成功后重拉候选 (服务端 recents 更新, 新状态前插, PC Recent 区语义)。
 *   mapper 补 user.emoji_status/is_self 映射即本文件消费链 (Media.ets 导出, 见 33-f 报告)。
 * R14 10b: 自定义表情分类 tab (发送模式) — 懒加载已装 emoji 贴纸集 (getInstalledStickerSets
 *   sticker_type=stickerTypeCustomEmoji → 逐集 getStickerSet 收集 custom_emoji_id → getCustomEmojiStickers
 *   元数据, 渲染管线与状态候选共用), 点击经 onSendCustomEmoji 上抛 (由 Composer 接
 *   inputMessageText + messageEntityCustomEmoji; 纯文本 onSend 无法承载 custom emoji)
 */
import { AppConfig, TDLibService, MediaStore, EmojiSticker, rs } from '@tgoh/core';
import { tdUserToTGUser, tdEmojiStatusToTGEmojiStatus, applyUserSelfFlag, TGStakeDiceState, formatTon } from '@tgoh/core';
import { toFileUri, Logger } from '@tgoh/utils';
import { SYM_SEARCH } from '@tgoh/uicomponents';
import { EmojiCategory, EMOJI_CATEGORIES, EMOJI_KEYWORDS, SKINABLE_EMOJI } from './EmojiData';
import { StickerAnimView } from './StickerAnimView';

const L: Logger = Logger.module('EmojiPanel');

/** 状态时长选项条目 (R14 33-f, PC EmojiStatusPanel 时长选择语义; 秒偏移, 0=永久;
 *  命名接口供 STATUS_DURATIONS 数组与 ForEach 参数显式声明, arkts-no-obj-literals-as-types) */
interface StatusDuration {
  /** 界面回退文案 (rs 资源缺失时显示) */
  label: string;
  /** 资源 key (rs 取词, 缺失回退 label) */
  key: string;
  /** 秒偏移, 0=永久 */
  seconds: number;
}

/** 状态时长选项 (R14 33-f, PC EmojiStatusPanel 时长选择语义; 秒偏移, 0=永久)。
 *  emoji_dur_* key 字段经 rs(opt.key, opt.label) 变量取词 (本文件 :663 ForEach 渲染) —
 *  check_dead_keys 判存疑属预期 (变量取词不可静态枚举), 不得删除。 */
const STATUS_DURATIONS: StatusDuration[] = [
  { label: '永久', key: 'forever', seconds: 0 },
  { label: '1小时', key: 'emoji_dur_1h', seconds: 3600 },
  { label: '1天', key: 'emoji_dur_1d', seconds: 86400 },
  { label: '7天', key: 'emoji_dur_7d', seconds: 604800 },
  { label: '30天', key: 'emoji_dur_30d', seconds: 2592000 },
];

/** 贴纸文件下载任务 (loadStatusMeta 内收集 webp 本体/webm 缩略图下载项;
 *  命名接口供 downloads 数组显式声明, arkts-no-obj-literals-as-types) */
interface StickerDownload {
  /** custom_emoji_id (下载完成后写入 statusPaths 的键) */
  id: string;
  /** TDLib 文件 id (MediaStore.download 参数) */
  fid: number;
}

/** emoji 网格 LazyForEach 数据源 (R38 FIX-08 虚拟化: 数百 emoji 只渲染可视区; 同 GifDataSource 范式)。
 *  整体替换 update() → onDataReloaded 全量重建 — 单元格无内部状态, 重建无副作用;
 *  key = emoji 序列本身 (分类表内唯一性已核验, 见 report-R38-fix-08) */
class EmojiGridDataSource implements IDataSource {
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

@ComponentV2
export struct EmojiPanel {

  /** 分类 tab 无障碍文案 (标签在 EmojiData 数据表, 展示走图标; a11y 经资源解析)。
   *  tab_* key 经 keys[idx] 数组索引变量取词 (本文件 :846 accessibilityText 消费) —
   *  check_dead_keys 判存疑属预期 (变量取词不可静态枚举), 不得删除。 */
  private emojiTabLabel(idx: number): string {
    const keys: string[] = ['tab_recent', 'tab_emoji', 'tab_animals', 'tab_food',
      'tab_activities', 'tab_travel', 'tab_objects', 'tab_symbols', 'tab_flags'];
    const fb: string[] = ['最近', '表情', '动物', '食物', '活动', '旅行', '物品', '符号', '旗帜'];
    return rs(keys[idx], fb[idx]);
  }
  @Param onSend: (emoji: string) => void = () => {};
  /** 骰子发送回调 (R12 10-A): 点击顶部骰子入口上抛 emoji, 由 Composer 接 TDLibService.sendDice + 关面板 */
  @Param onSendDice: (emoji: string) => void = () => {};
  /** stake dice 发送回调 (R18B 38-5): 金额选择器选额上抛押注金额 (nanoTON), 由 Composer 接
   *  TDLibService.sendStakeDice + 关面板 (未接时静默, 同 onSendDice 默认空回调模式) */
  @Param onSendStakeDice: (amount: number) => void = () => {};
  /** 自定义 emoji 发送回调 (R14 10b): 自定义分类 tab 点击上抛 custom_emoji_id。
   *  纯文本 onSend 无法承载 (需 inputMessageText 的 formattedText 内嵌 messageEntityCustomEmoji),
   *  由 Composer/上层接发送链路 + 关面板 (未接时静默, 同 onSendDice 默认空回调模式) */
  @Param onSendCustomEmoji: (id: string) => void = () => {};
  /** 骰子白名单 (R15 10c 动态化): 初始 = 服务端默认 (DICE_EMOJI_DEFAULT), getApplicationConfig
   *  拉取 emojies_send_dice 成功 / updateDiceEmojis 事件 (td_api.h:38694) 到达后经
   *  onDiceEmojisChange 整体重赋值驱动骰子行重渲染 */
  @Local diceEmojis: string[] = TDLibService.getInstance().getDiceEmojis();
  /** 骰子白名单变更监听 (aboutToAppear 挂载 / aboutToDisappear 卸载; 成员函数引用身份稳定可配对移除)。
   *  R20 38-4b 消费确认: ① 订阅 (aboutToAppear → onDiceEmojisChange) ② 事件消费 (此处整体
   *  重赋值驱动 ForEach 重渲染, key=emoji 自身, 增删均生效) ③ 卸载 (aboutToDisappear →
   *  removeDiceEmojisChangeListener) 三环节闭环; TDLibService 侧 refreshDiceEmojis 幂等挂
   *  updateDiceEmojis 事件订阅 (td_api.h:38694 字段 emojis, 解析见 :2684-2690) + getApplicationConfig
   *  拉取兜底, 面板关闭期间事件到达的增量由本面板下次打开时的 @State 初始化
   *  (getDiceEmojis 同步取缓存) 收敛 — 无缺口, 无需改动 */
  private diceListener: (list: string[]) => void = (list: string[]): void => {
    this.diceEmojis = list;
  };
  // ==================== R18B 38-5: stake dice 入口 ====================
  /** stake dice 状态 (getStakeDiceState 前置查询缓存 + updateStakeDiceState 事件刷新;
   *  stateHash 非空时骰子区展示 stake 入口, 不可用 (null/空哈希) 隐藏) */
  @Local stakeState: TGStakeDiceState | null = TDLibService.getInstance().getStakeDiceStateCached();
  /** stake 金额选择器展开 (选额行替换入口 chip; 取消/选额后收起) */
  @Local stakePicking: boolean = false;
  /** stake 状态变更监听 (aboutToAppear 挂载 / aboutToDisappear 卸载; 成员函数引用身份稳定可配对移除) */
  private stakeListener: (s: TGStakeDiceState | null) => void = (s: TGStakeDiceState | null): void => {
    this.stakeState = s;
  };
  // ==================== R13 33-d: 状态选择模式 ====================
  /** 状态选择模式开关: 置 true 时本面板变为"设置状态表情"选择器 (发送模式参数忽略) */
  @Param statusMode: boolean = false;
  /** 当前已设置的状态 custom_emoji_id (状态模式高亮; 空=未设置) */
  @Local currentStatusId: string = '';
  /** 非 premium 点击候选 → 上抛升级引导 (上层弹 Premium 引导; 未接时静默) */
  @Param onRequirePremium: () => void = () => {};
  /** 状态设置/清除成功 → 上抛 (上层刷新自身状态展示) */
  @Param onStatusChanged: (id: string) => void = () => {};
  /** 状态模式关闭 → 上抛 (上层收起面板) */
  @Param onCloseStatus: () => void = () => {};
  /** 状态候选 (最近使用优先 + getDefaultEmojiStatuses 兜底, 去重; custom_emoji_id 数组) */
  @Local statusCandidates: string[] = [];
  /** 当前账号是否 premium (打开状态模式时 getMe 判定, 驱动点击行为与底部提示) */
  @Local statusIsPremium: boolean = false;
  /** 当前状态到期时间 (Unix 秒, 0=永不过期; R14 33-f 自拉: getMe.emoji_status.expiration_date
   *  经 tdEmojiStatusToTGEmojiStatus 映射; 预览行展示到期文案) */
  @Local currentStatusExpiration: number = 0;
  /** 状态时长选择 (秒偏移, 0=永久; R14 33-f: 选候选时随 setEmojiStatus 提交 expiration_date,
   *  对齐 PC EmojiStatusPanel 时长区语义; 默认永久 = R13 行为不变) */
  @Local statusDuration: number = 0;
  /** 候选贴纸元数据 (id → EmojiSticker; getCustomEmojiStickers 解析, 键=custom_emoji_id) */
  private statusMeta: Map<string, EmojiSticker> = new Map<string, EmojiSticker>();
  /** 候选贴纸已下载路径 (webp 本体/webm 缩略图; tgs 由 StickerAnimView 内部下载不入本表) */
  @Local statusPaths: Map<string, string> = new Map<string, string>();
  // ==================== R14 10b: 自定义表情分类 (发送模式) ====================
  /** 自定义表情分类 tab 的 custom_emoji_id 列表 (已装 emoji 贴纸集内全部, 跨集去重) */
  @Local customEmojiIds: string[] = [];
  /** 已装 emoji 贴纸集拉取完成 (成功/失败均置位; 失败保持空列表 → tab 隐藏);
   *  @Local: 参与 customTabShown() 渲染判定 (契约 §3 #1/坑 #5, 普通字段不触发刷新) */
  @Local customLoaded: boolean = false;
  /** 已装 emoji 贴纸集拉取进行中 (防重复加载) */
  private customLoading: boolean = false;
  /** 状态设置请求进行中 (防连点) */
  private statusBusy: boolean = false;
  @Local curTab: number = 0;
  /** 最近使用 (首 Tab 动态数据源) */
  @Local recentList: string[] = [];
  /** 搜索关键词 (非空时网格走 matchedEmojis() 跨分类过滤) */
  @Local searchQuery: string = '';
  /** curEmojis 缓存 (build 内双调 + 搜索时每帧重算 matchedEmojis) */
  private curEmojisCacheKey: string = '';
  private curEmojisCache: string[] = [];
  /** 面板容器高 (vp): R57 起由父级 TGMediaPanels 统一计算下发 (锚点偏移与面板高度一致) */
  @Param panelHeight: number = 200;
  /** 网格滚动器 (PC_26: 切分类 tab 时网格回到顶部 — 各分类内容高度不同, 保留原滚动偏移无意义, 对齐 tdesktop; 搜索命中后同样回顶定位首个命中项) */
  private scroller: Scroller = new Scroller();
  /** R38 FIX-08: 发送模式主网格懒加载数据源 (curEmojis 分类/搜索/最近/自定义共用; LazyForEach 虚拟化) */
  private emojiDs: EmojiGridDataSource = new EmojiGridDataSource();
  /** R38 FIX-08: 状态模式候选网格懒加载数据源 (statusCandidates) */
  private statusDs: EmojiGridDataSource = new EmojiGridDataSource();
  /** 数据源重载节流定时器 (aboutToUpdate 兜底: 网格内容依赖的 @State 变化经 120ms 节流合并, 同 StickerPanel scheduleDsReload 范式) */
  private dsReloadTimer: number = -1;

  aboutToAppear(): void {
    this.recentList = AppConfig.getInstance().recentEmojis.slice(0, 24);
    // R15 10c: 骰子动态白名单 — 订阅服务端变更 + 触发一次 appConfig 拉取 (幂等, 会话内一次;
    // 状态选择模式无骰子行, 不订阅不拉取, 保持 R13 33-d 路径零改动)
    if (!this.statusMode) {
      TDLibService.getInstance().onDiceEmojisChange(this.diceListener);
      TDLibService.getInstance().refreshDiceEmojis();
      // R18B 38-5: stake dice 前置查询 — 订阅状态变更 + 幂等触发 getStakeDiceState (成功/失败
      // 均通知, 面板据 stateHash 门控 stake 入口; 状态选择模式无骰子行, 一并跳过)
      TDLibService.getInstance().onStakeDiceStateChange(this.stakeListener);
      TDLibService.getInstance().refreshStakeDiceState();
    }
    // R13 33-d: 状态选择模式挂载时加载候选 + premium 判定 (发送模式无副作用)
    if (this.statusMode) {
      this.loadStatusPanel();
    } else {
      // R14 10b: 发送模式后台懒加载自定义表情候选 (状态模式无自定义 tab, 不加载)
      this.loadCustomEmojis();
    }
    // R38 FIX-08: LazyForEach 初始数据同步 (aboutToAppear 先于首次 build, 防首帧空网格;
    // 状态模式 statusCandidates 尚为异步加载, 空数组先行, 完成路径再 update)
    this.emojiDs.update(this.curEmojis());
    this.statusDs.update(this.statusCandidates);
  }

  aboutToDisappear(): void {
    // R15 10c: 卸载骰子白名单监听 (未订阅时为无害 no-op; 防跨面板实例泄漏)
    TDLibService.getInstance().removeDiceEmojisChangeListener(this.diceListener);
    // R18B 38-5: 卸载 stake 状态监听 (配对 onStakeDiceStateChange)
    TDLibService.getInstance().removeStakeDiceStateChangeListener(this.stakeListener);
    // R38 FIX-08: 清理数据源重载节流定时器 (防回调写已销毁组件)
    if (this.dsReloadTimer >= 0) {
      clearTimeout(this.dsReloadTimer);
      this.dsReloadTimer = -1;
    }
  }

  /** R38 FIX-08: 父级重渲染钩子 — LazyForEach 项不随父 @State 变化重求值 (StickerGrid 注释已声明),
   *  网格内容依赖的状态 (statusPaths 贴纸下载完成 / currentStatusId 高亮) 变化触发 build 时,
   *  经 120ms 节流重载数据源让可视项重求值 (同 GifGrid aboutToUpdate 兜底 + StickerPanel
   *  scheduleDsReload 范式); 结构性变化 (tab/搜索/最近) 已在各路径显式 update 即时生效 */
  aboutToUpdate(): void {
    if (this.dsReloadTimer >= 0) return;
    this.dsReloadTimer = setTimeout((): void => {
      this.dsReloadTimer = -1;
      this.emojiDs.update(this.curEmojis());
      this.statusDs.update(this.statusCandidates);
    }, 120) as number;
  }

  // ==================== R18B 38-5: stake dice 逻辑 ====================

  /** stake 建议金额列表 (nanoTON): 服务端 suggested_stake_gram_amounts 优先, 空时用当前默认
   *  押注金额兜底 (stakeDiceState 字段, td_api.h:30718); 均无返回空 → 金额选择行自动隐藏 */
  private stakeAmounts(): number[] {
    const s = this.stakeState;
    if (s === null) return [];
    const sugg = s.suggestedStakeGramAmounts;
    if (sugg.length > 0) return sugg;
    return s.stakeGramAmount > 0 ? [s.stakeGramAmount] : [];
  }

  // ==================== R13 33-d: 状态选择模式逻辑 ====================

  /** 打开状态面板: getMe 经完整 mapper 链 (tdUserToTGUser → applyUserSelfFlag →
   *  tdEmojiStatusToTGEmojiStatus, R14 33-f 映射落地消费) 取 premium/当前状态/到期 —
   *  原 currentStatusId 依赖调用方传入但全仓无调用方传值 → 自拉补全高亮与预览;
   *  并行拉取默认/最近候选 (失败降级: 空候选仅提示) */
  private loadStatusPanel(): void {
    TDLibService.getInstance().getMe().then((res: Record<string, Object>) => {
      const tg = tdUserToTGUser(res);
      // is_self 无 TDLib 字段 (td_api.h:39925), id 对比判定 (getMe 必为自身, 断言链路正确性)
      applyUserSelfFlag(tg, AppConfig.getInstance().currentUserId);
      this.statusIsPremium = tg.isPremium;
      // 当前状态经 emoji_status 映射 (custom emoji / 升级礼物符号), 无 → 未设置
      const es = tdEmojiStatusToTGEmojiStatus(res['emoji_status'] as Record<string, Object> | undefined);
      this.currentStatusId = es ? es.customEmojiId : '';
      this.currentStatusExpiration = es ? es.expirationDate : 0;
    }).catch(() => {
      // 未登录/拉取失败: 按非 premium 处理 (点击走升级引导, 不会误发)
      this.statusIsPremium = false;
    });
    this.loadStatusCandidates();
  }

  /** 候选列表: 最近使用优先 (PC Recent 区语义), 默认状态兜底; 去重后触发贴纸元数据拉取 */
  private async loadStatusCandidates(): Promise<void> {
    try {
      // 顺序 await 替代 Promise.all+解构 (arkts-no-destruct-decls; 任一失败均走 catch, 与并行语义同结果)
      const defs: string[] = await TDLibService.getInstance().getDefaultEmojiStatuses();
      const recents: string[] = await TDLibService.getInstance().getRecentEmojiStatuses();
      const seen: Set<string> = new Set<string>();
      const list: string[] = [];
      for (const id of recents.concat(defs)) {
        if (id.length > 0 && !seen.has(id)) {
          seen.add(id);
          list.push(id);
        }
      }
      this.statusCandidates = list;
      // R38 FIX-08: 候选网格 LazyForEach 数据源同步 (onDataReloaded 全量重建可视项)
      this.statusDs.update(list);
      this.loadStatusMeta(list);
    } catch (e) {
      // 拉取失败: 面板仅显示提示 (不阻塞面板打开)
    }
  }

  /** 批量解析候选贴纸元数据 (getCustomEmojiStickers → EmojiSticker) 并下载可渲染文件
   *  (webp 本体 / webm 缩略图入 statusPaths; tgs 由 StickerAnimView 内部下载) */
  private async loadStatusMeta(ids: string[]): Promise<void> {
    const nums: number[] = [];
    for (const id of ids) {
      const n = Number(id);
      if (Number.isFinite(n) && n > 0 && !this.statusMeta.has(id)) nums.push(n);
    }
    if (nums.length === 0) return;
    try {
      const res = await TDLibService.getInstance().getCustomEmojiStickers(nums);
      const stickers = (res['stickers'] as Record<string, Object>[]) ?? [];
      const downloads: StickerDownload[] = [];
      for (const s of stickers) {
        // custom_emoji_id 在 sticker.full_type (stickerFullTypeCustomEmoji) 内, 非顶层 (同 TGEmojiLoader 解析)
        const fullType = s['full_type'] as Record<string, Object> | undefined;
        const ceId = fullType ? String(fullType['custom_emoji_id'] ?? '') : '';
        if (ceId.length === 0) continue;
        const fmt = s['format'] as Record<string, Object> | undefined;
        const fType = fmt ? (fmt['@type'] as string) : '';
        const st = s['sticker'] as Record<string, Object> | undefined;
        const thumb = s['thumbnail'] as Record<string, Object> | undefined;
        const thumbFile = thumb ? (thumb['file'] as Record<string, Object> | undefined) : undefined;
        const fmtName: string = fType === 'stickerFormatTgs' ? 'tgs' : (fType === 'stickerFormatWebm' ? 'webm' : 'webp');
        this.statusMeta.set(ceId, {
          fileId: st ? (st['id'] as number) : 0,
          thumbFileId: thumbFile ? (thumbFile['id'] as number) : 0,
          width: (s['width'] as number) || 512,
          height: (s['height'] as number) || 512,
          format: fmtName,
        });
        if (fmtName !== 'tgs') {
          // webm 本体 Image 不支持 → 缩略图 (同 TGEmojiLoader.downloadEmoji)
          const fid = fmtName === 'webm' ? (thumbFile ? (thumbFile['id'] as number) : 0) : (st ? (st['id'] as number) : 0);
          if (fid > 0) {
            // 显式接口对象再入数组 (arkts-no-untyped-obj-literals)
            const item: StickerDownload = { id: ceId, fid: fid };
            downloads.push(item);
          }
        }
      }
      for (const d of downloads) {
        try {
          const path = await MediaStore.getInstance().download(d.fid, 2);
          if (path.length > 0) {
            const next = new Map<string, string>(this.statusPaths);
            next.set(d.id, path);
            this.statusPaths = next;
          }
        } catch (e) {
          // 单贴纸下载失败: 保留占位
        }
      }
    } catch (e) {
      // 元数据拉取失败: 全部保留占位
    }
  }

  // ==================== R14 10b: 自定义表情分类逻辑 ====================

  /** 自定义表情分类是否显示 (已加载且非空; 未装任何 emoji 贴纸集/加载失败 → 隐藏 tab) */
  private customTabShown(): boolean {
    return this.customLoaded && this.customEmojiIds.length > 0;
  }

  /** 懒加载已装 emoji 贴纸集: getInstalledStickerSets (sticker_type=stickerTypeCustomEmoji, tl:50205)
   *  → 逐集 getStickerSet 取全部 stickers → 解析 full_type.custom_emoji_id (tl:32137) 跨集去重
   *  → 复用 loadStatusMeta 拉取元数据/下载。
   *  R53 Y02b: 收敛至 TDLibService.getInstalledStickerSets(stickerType) 可选参 (默认
   *  stickerTypeRegular, 本处传自定义类型; 同 TGLinkRouter.ets:513 先例)。
   *  集数上限 6 (每集一次 getStickerSet RPC, 顺序拉取限流; 平铺网格 id 上限 100 控渲染规模) */
  private async loadCustomEmojis(): Promise<void> {
    if (this.customLoading || this.customLoaded) return;
    this.customLoading = true;
    try {
      const stickerType: Record<string, Object> = { '@type': 'stickerTypeCustomEmoji' };   // tl:421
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
            const fullType = s['full_type'] as Record<string, Object> | undefined;
            const ceId = fullType ? String(fullType['custom_emoji_id'] ?? '') : '';
            if (ceId.length > 0 && !seen.has(ceId)) {
              seen.add(ceId);
              ids.push(ceId);
              if (ids.length >= 100) break;
            }
          }
        } catch (e) {
          // 单集拉取失败: 跳过该集, 不影响其余集 (面板降级展示已拉到部分)
        }
      }
      if (ids.length > 0) {
        this.customEmojiIds = ids;
        // R38 FIX-08: 主网格数据源同步 (curEmojis 缓存 key 已含 customEmojiIds, 见 curEmojis 注释;
        // 当前在自定义 tab 时网格立即刷新)
        this.emojiDs.update(this.curEmojis());
        this.loadStatusMeta(ids);   // 复用状态候选的元数据/下载管线 (statusMeta 表)
      }
    } catch (e) {
      // 已装列表拉取失败: 保持空 → tab 隐藏 (静默, 不阻塞面板)
      L.warn('loadCustomEmojis failed: %{public}s', JSON.stringify(e));
    } finally {
      this.customLoading = false;
      this.customLoaded = true;
    }
  }

  /** 自定义表情点击: 上抛 custom_emoji_id (发送链路在 Composer 侧, 见 onSendCustomEmoji 注释)。
   *  不入"最近使用" (recentEmojis 为文本 emoji 共享字段, 混入 custom_emoji_id 会污染反应/表情面板) */
  private sendCustomEmoji(id: string): void {
    if (id.length === 0) return;
    this.onSendCustomEmoji(id);
  }

  /** 候选点击: premium 直接 setEmojiStatus (带所选时长, R14 33-f); 非 premium 上抛升级引导
   *  (不发起请求)。成功后: 本地立即置当前状态/到期 + 上抛 onStatusChanged +
   *  重拉候选 (服务端 recents 已更新, 新状态前插, PC Recent 区语义) */
  private pickStatus(id: string): void {
    if (this.statusBusy || id.length === 0) return;
    if (!this.statusIsPremium) {
      this.onRequirePremium();
      return;
    }
    this.statusBusy = true;
    TDLibService.getInstance().setEmojiStatus(id, this.statusDuration).then(() => {
      this.statusBusy = false;
      this.currentStatusId = id;
      // 本地补到期时间 (服务端为准; updateUser 驱动的全局刷新在 Dialogs 侧, 面板自持一致)
      this.currentStatusExpiration = this.statusDuration > 0 ?
        Math.floor(Date.now() / 1000) + this.statusDuration : 0;
      this.onStatusChanged(id);
      this.getUIContext().getPromptAction().showToast({ message: rs('emoji_status_set', '状态表情已设置') });
      this.loadStatusCandidates();
    }).catch(() => {
      // 设置失败 (403 等): 视为非 premium 兜底走升级引导
      this.statusBusy = false;
      this.onRequirePremium();
    });
  }

  /** 清除状态 (setEmojiStatus(null) 语义, td_api.h:60374 emoji_status 可空); 成功后重拉候选 */
  private clearStatus(): void {
    if (this.statusBusy) return;
    this.statusBusy = true;
    TDLibService.getInstance().setEmojiStatus('').then(() => {
      this.statusBusy = false;
      this.currentStatusId = '';
      this.currentStatusExpiration = 0;
      this.onStatusChanged('');
      this.getUIContext().getPromptAction().showToast({ message: rs('emoji_status_cleared', '已清除状态表情') });
      this.loadStatusCandidates();
    }).catch(() => {
      this.statusBusy = false;
    });
  }

  /** 当前状态到期文案 (R14 33-f; 0=永不过期; 剩余时长人化: <1h 分钟 / <24h 小时 / 其余天) */
  private statusExpiryLabel(): string {
    if (this.currentStatusExpiration <= 0) return rs('forever', '永久');
    const remain = this.currentStatusExpiration - Math.floor(Date.now() / 1000);
    if (remain <= 0) return rs('emoji_status_expired', '已到期');
    if (remain < 3600) return rs('approx', '约') + ' ' + Math.max(1, Math.floor(remain / 60)) + ' ' + rs('emoji_status_mins_left', '分钟后到期');
    if (remain < 86400) return rs('approx', '约') + ' ' + Math.floor(remain / 3600) + ' ' + rs('emoji_status_hours_left', '小时后到期');
    return rs('approx', '约') + ' ' + Math.floor(remain / 86400) + ' ' + rs('emoji_status_days_left', '天后到期');
  }

  /** 贴纸格共用渲染 (tgs→StickerAnimView 动画, webp 本体/webm 缩略图→Image, 未就绪/失败→占位)。
   *  状态候选与自定义表情两处复用; 高亮/无障碍文案/点击行为由调用方注入
   *  (无障碍文案经参数而非调用后链式附加 — 项目无 @Builder 链式先例, 规避编译风险) */
  @Builder
  stickerCell(id: string, highlighted: boolean, label: string, onTap: () => void) {
    Stack({ alignContent: Alignment.Center }) {
      if (this.statusMeta.get(id)?.format === 'tgs') {
        StickerAnimView({
          fileId: this.statusMeta.get(id)?.fileId ?? 0,
          mediaWidth: this.statusMeta.get(id)?.width ?? 512,
          mediaHeight: this.statusMeta.get(id)?.height ?? 512,
          displaySize: 40,
        })
      } else if ((this.statusPaths.get(id) ?? '').length > 0) {
        Image(toFileUri(this.statusPaths.get(id) ?? ''))
          .width(40)
          .height(40)
          // sourceSize: 官方语义 — 解码分辨率上限, 内存按解码尺寸计; 状态 emoji 按显示 2x 解码
          .sourceSize({ width: 80, height: 80 })
          .objectFit(ImageFit.Contain)
      } else {
        Text('✨')
          .fontSize(20)
      }
    }
    .width(44)
    .height(44)
    .borderRadius(8)
    .backgroundColor(highlighted ? $r('app.color.pc_hover') : Color.Transparent)
    .onClick(() => {
      onTap();
    })
    .accessibilityText(label)
  }

  /** 状态候选格 (stickerCell + 当前状态高亮 + 设置点击) */
  @Builder
  statusCell(id: string) {
    this.stickerCell(id, this.currentStatusId === id, rs('set_status_emoji', '设置状态表情'), () => {
      this.pickStatus(id);
    })
  }

  /** 自定义表情格 (stickerCell + 发送点击; 无高亮) */
  @Builder
  customCell(id: string) {
    this.stickerCell(id, false, rs('emoji_send_custom', '发送自定义表情'), () => {
      this.sendCustomEmoji(id);
    })
  }

  /** 点击发送: 记录最近使用 */
  private sendEmoji(e: string): void {
    AppConfig.getInstance().addRecentEmoji(e);
    this.recentList = AppConfig.getInstance().recentEmojis.slice(0, 24);
    // R38 FIX-08: 最近列表变化 → 主网格 LazyForEach 数据源同步 (最近 tab 立即反映新序列)
    this.emojiDs.update(this.curEmojis());
    this.onSend(e);
  }

  /** 长按中的基础 emoji (非空时显示肤色变体行) */
  @Local skinBase: string = '';

  /** 是否可肤色化 (白名单判定: 仅支持肤色变体的人物/手势 emoji 弹肤色行;
   *  VS16 变体/无变体形式/不支持项一律不弹, 避免无效肤色项) */
  private isSkinable(e: string): boolean {
    return SKINABLE_EMOJI.has(e);
  }

  /** 5 种肤色变体 (base + U+1F3FB..FF) */
  private skinVariants(): string[] {
    const tones: string[] = ['\uD83C\uDFFB', '\uD83C\uDFFC', '\uD83C\uDFFD', '\uD83C\uDFFE', '\uD83C\uDFFF'];
    const out: string[] = [];
    for (const t of tones) {
      out.push(this.skinBase + t);
    }
    return out;
  }

  /** 跨分类搜索结果 (关键词包含匹配, 命中前 60 个; 源 = 最近使用 + 关键词表全集, 与 EMOJI_KEYWORDS 同源) */
  private matchedEmojis(): string[] {
    const q: string = this.searchQuery.trim().toLowerCase();
    if (q.length === 0) return [];
    const km: Map<string, string> = EMOJI_KEYWORDS;
    const out: string[] = [];
    const visited: Set<string> = new Set();
    // 先扫最近使用 (优先级高), 再扫关键词表全集 (不受分类表覆盖限制, 表内条目均可搜到)
    for (const e of this.recentList) {
      if (visited.has(e)) continue;
      visited.add(e);
      const kw: string | undefined = km.get(e);
      if (kw !== undefined && kw.toLowerCase().includes(q)) {
        out.push(e);
        if (out.length >= 60) return out;
      }
    }
    for (const e of km.keys()) {
      if (visited.has(e)) continue;
      visited.add(e);
      const kw: string | undefined = km.get(e);
      if (kw !== undefined && kw.toLowerCase().includes(q)) {
        out.push(e);
        if (out.length >= 60) break;
      }
    }
    return out;
  }

  private curEmojis(): string[] {
    // 按 tab+搜索词+最近列表(长度+首尾元素)+自定义列表(长度+首元素)缓存, build 内双调/每帧重渲染不重算。
    // 首尾元素参与 key: 最近列表满 24 后换入换出只改首/尾元素, 仅用长度做 key 会永不失效
    // (最近使用不刷新 bug)
    // R38 FIX-08: customEmojiIds 参与 key — 自定义 tab 懒加载异步完成 (loadCustomEmojis) 后
    // 缓存需失效, 否则 LazyForEach 数据源 update 拿到旧列表 (自定义 tab 网格恒空/旧集)
    const key = this.curTab + '|' + this.searchQuery + '|' + this.recentList.length
      + '|' + (this.recentList.length > 0 ? this.recentList[0] : '')
      + '|' + (this.recentList.length > 0 ? this.recentList[this.recentList.length - 1] : '')
      + '|' + this.customEmojiIds.length
      + '|' + (this.customEmojiIds.length > 0 ? this.customEmojiIds[0] : '');
    if (key === this.curEmojisCacheKey) {
      return this.curEmojisCache;
    }
    const list = this.computeCurEmojis();
    this.curEmojisCacheKey = key;
    this.curEmojisCache = list;
    return list;
  }

  private computeCurEmojis(): string[] {
    // 搜索态优先返回匹配结果
    if (this.searchQuery.trim().length > 0) {
      return this.matchedEmojis();
    }
    // 首 Tab = 最近使用 (无记录回退内置热门集)
    if (this.curTab === 0 && this.recentList.length > 0) {
      return this.recentList;
    }
    if (this.curTab >= 0 && this.curTab < EMOJI_CATEGORIES.length) {
      return EMOJI_CATEGORIES[this.curTab].emojis;
    }
    // R14 10b: 末位自定义表情分类 (tab 仅在 customTabShown() 时可见, 非空保证)
    if (this.curTab === EMOJI_CATEGORIES.length && this.customTabShown()) {
      return this.customEmojiIds;
    }
    return EMOJI_CATEGORIES[0].emojis;
  }

  /** 搜索命中后网格回到顶部定位首个命中项 (匹配列表首项 = index 0 = 顶部; 清空搜索回分类视图同样复位)。
   *  R7-09: Scroller.scrollToIndex 仅支持 List/Grid (Scroll 上静默 no-op) → 与切 tab 同用 scrollEdge(Edge.Top);
   *  网格不在场 (搜索无结果) 时跳过 */
  private scrollToFirstHit(): void {
    if (this.curEmojis().length > 0) {
      this.scroller.scrollEdge(Edge.Top);
    }
  }

  build() {
    Column() {
      Stack({ alignContent: Alignment.Bottom }) {
        Column() {
      // ==================== R13 33-d: 状态选择模式 (PC EmojiStatusPanel 语义) ====================
      if (this.statusMode) {
        // 标题行: 当前状态清除 + 关闭
        Row() {
          Text(rs('set_status_emoji', '设置状态表情'))
            .fontSize(13)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.pc_text'))
          Blank()
          if (this.currentStatusId.length > 0) {
            Text(rs('emoji_clear_status', '清除状态'))
              .fontSize(12)
              .fontColor($r('app.color.pc_accent'))
              .padding({ left: 8, right: 8 })
              .onClick(() => {
                this.clearStatus();
              })
              .accessibilityText(rs('emoji_clear_status_emoji', '清除状态表情'))
          }
          Text('✕')
            .fontSize(12)
            .width(28)
            .height(28)
            .textAlign(TextAlign.Center)
            .fontColor($r('app.color.pc_text_hint'))
            .onClick(() => {
              this.onCloseStatus();
            })
            .accessibilityText(rs('close', '关闭'))
        }
        .width('100%')
        .height(34)
        .padding({ left: 12, right: 6 })

        // 当前状态预览行 (R14 33-f: 附到期文案, 0=永久; 状态经 getMe 自拉映射, 不再依赖外部传参)
        Row() {
          Text(rs('emoji_current_status', '当前状态'))
            .fontSize(12)
            .fontColor($r('app.color.pc_text_secondary'))
          Blank()
          if (this.currentStatusId.length > 0) {
            Text(this.statusExpiryLabel())
              .fontSize(11)
              .fontColor($r('app.color.pc_text_hint'))
              .margin({ right: 8 })
            this.statusCell(this.currentStatusId)
          } else {
            Text(rs('not_set', '未设置'))
              .fontSize(12)
              .fontColor($r('app.color.pc_text_hint'))
              .margin({ right: 12 })
          }
        }
        .width('100%')
        // 行高 = statusCell 格高 (stickerCell 44×44): 原 40 使格子上/下各溢出 2vp, 高亮底色外溢相邻行
        .height(44)
        .padding({ left: 12, right: 12 })

        // 状态时长选择 (R14 33-f: PC EmojiStatusPanel 时长区语义; 点击选候选时随 setEmojiStatus
        // 提交 expiration_date; 默认永久 = R13 行为不变; space 6 与 stake 金额 chip 行间距一致)
        Row({ space: 6 }) {
          Text(rs('emoji_status_duration', '状态时长'))
            .fontSize(12)
            .fontColor($r('app.color.pc_text_secondary'))
          Blank()
          ForEach(STATUS_DURATIONS, (opt: StatusDuration) => {
            Text(rs(opt.key, opt.label))
              .fontSize(11)
              .fontColor(this.statusDuration === opt.seconds ? $r('app.color.pc_accent') : $r('app.color.pc_text_secondary'))
              .height(22)
              .padding({ left: 8, right: 8 })
              .borderRadius(11)
              .backgroundColor(this.statusDuration === opt.seconds ? $r('app.color.pc_hover') : Color.Transparent)
              .onClick(() => {
                this.statusDuration = opt.seconds;
              })
              .accessibilityText(rs('emoji_status_duration', '状态时长') + ' ' + rs(opt.key, opt.label))
          }, (opt: StatusDuration) => opt.label)
        }
        .width('100%')
        .height(30)
        .padding({ left: 12, right: 12 })
        .alignItems(VerticalAlign.Center)

        // 候选网格 (最近使用 + 默认状态; 点击直接设置; R38 FIX-08: LazyForEach 虚拟化 —
        // 原 Scroll+Flex 组合不支持 LazyForEach (Flex 非懒加载容器) → 转 Grid 自身滚动)
        if (this.statusCandidates.length > 0) {
          Grid(this.scroller) {
            LazyForEach(this.statusDs, (id: string) => {
              GridItem() {
                this.statusCell(id)
              }
            }, (id: string) => id)
          }
          .columnsTemplate('1fr 1fr 1fr 1fr 1fr 1fr 1fr 1fr')
          .rowsGap(2)
          .columnsGap(2)
          .width('100%')
          .padding({ left: 8, right: 8, top: 4, bottom: 8 })
          .layoutWeight(1)
          .scrollBar(BarState.Off)
          // 预渲染两行, 滑动不白块 (同 StickerGrid)
          .cachedCount(8)
        } else {
          Text(rs('emoji_status_none', '暂无可用的状态表情'))
            .fontSize(12)
            .fontColor($r('app.color.pc_text_hint'))
            .width('100%')
            .textAlign(TextAlign.Center)
            .padding({ top: 24 })
            .layoutWeight(1)
        }

        // 底部提示 (premium 态驱动; 非 premium 引导升级)
        Text(this.statusIsPremium ? rs('emoji_status_tap_hint', '点击选择状态表情') : rs('emoji_status_premium', '状态表情是 Telegram Premium 功能，升级后可设置'))
          .fontSize(11)
          .fontColor(this.statusIsPremium ? $r('app.color.pc_text_secondary') : $r('app.color.pc_accent'))
          .width('100%')
          .textAlign(TextAlign.Center)
          .padding({ top: 4, bottom: 8 })
      } else {
      // 搜索框 (非空时网格走跨分类匹配, 覆盖分类 Tab)
      Row() {
        SymbolGlyph(SYM_SEARCH)
          .fontSize(13)
          .width(20)
          .fontColor([$r('app.color.pc_text_hint')])
        TextInput({ text: this.searchQuery, placeholder: rs('emoji_search_hint', '搜索 emoji (如 笑/love/咖啡)') })
          .fontSize(12)
          .height(30)
          .backgroundColor(Color.Transparent)
          .layoutWeight(1)
          .padding({ left: 2, right: 4 })
          .onChange((v: string) => {
            this.searchQuery = v;
            // 搜索态变化: 关闭肤色选择行
            this.skinBase = '';
            // R38 FIX-08: 搜索过滤结果 → 主网格 LazyForEach 数据源同步
            this.emojiDs.update(this.curEmojis());
            // PC_26: 搜索命中后网格回到顶部定位首个命中项 (内容切换偏移不跨态保留)
            this.scrollToFirstHit();
          })
        if (this.searchQuery.length > 0) {
          Text('✕')
            .fontSize(12)
            .width(20)
            .textAlign(TextAlign.Center)
            .fontColor($r('app.color.pc_text_hint'))
            .onClick(() => {
              this.searchQuery = '';
              this.skinBase = '';
              // R38 FIX-08: 清空搜索回分类视图 → 主网格数据源同步
              this.emojiDs.update(this.curEmojis());
              // PC_26: 清空搜索回分类视图, 网格同样回到顶部
              this.scrollToFirstHit();
            })
            .accessibilityText(rs('close', '关闭'))
        }
      }
      .width('100%')
      .height(30)
      .padding({ left: 8, right: 8 })
      .alignItems(VerticalAlign.Center)

      // 分类 Tab (搜索态隐藏, 让出空间给结果)
      if (this.searchQuery.trim().length === 0) {
        // 骰子入口行 (R12 10-A + R15 10c): 顶部入口, 白名单动态渲染 — 初始 DICE_EMOJI_DEFAULT,
        // getApplicationConfig emojies_send_dice 拉取成功 / updateDiceEmojis 事件 (td_api.h:38694)
        // 到达后经 TDLibService.onDiceEmojisChange 重赋值 (aboutToAppear 幂等触发拉取)。
        // 点击直接经 onSendDice 上抛发送骰子消息 (Composer 接 sendDice + 关面板), 不进"最近使用"
        Row() {
          ForEach(this.diceEmojis, (e: string) => {
            Text(e)
              .fontSize(20)
              .width(34)
              .height(34)
              .textAlign(TextAlign.Center)
              .borderRadius(17)
              .onClick(() => {
                this.onSendDice(e);
              })
              .accessibilityText(rs('emoji_send_dice', '发送骰子') + ' ' + e)
          }, (e: string) => e)
        }
        .width('100%')
        .height(38)
        .padding({ left: 6, right: 6 })
        .alignItems(VerticalAlign.Center)

        // stake dice 入口 (R18B 38-5): 骰子行下方 — getStakeDiceState 前置查询成功且 stateHash
        // 非空时展示 (pc_hover chip); 点击展开建议金额选择 (suggested_stake_gram_amounts,
        // nanoTON → formatTon 1e9 精度), 选额经 onSendStakeDice 上抛 (Composer 接
        // TDLibService.sendStakeDice + 关面板); 不可用/未查询时整行隐藏
        if (this.stakeState !== null && this.stakeState.stateHash.length > 0) {
          if (this.stakePicking) {
            Row({ space: 6 }) {
              ForEach(this.stakeAmounts(), (amt: number, idx: number) => {
                Text(formatTon(amt) + ' TON')
                  .fontSize(13)
                  .padding({ left: 9, right: 9, top: 4, bottom: 4 })
                  .backgroundColor($r('app.color.pc_hover'))
                  .borderRadius(12)
                  .onClick(() => {
                    this.stakePicking = false;
                    this.onSendStakeDice(amt);
                  })
                  .accessibilityText('Stake ' + formatTon(amt) + ' TON')
              }, (amt: number, idx: number) => String(idx) + '_' + String(amt))
              Text('✕')
                .fontSize(12)
                .width(24)
                .textAlign(TextAlign.Center)
                .fontColor($r('app.color.pc_text_hint'))
                .onClick(() => {
                  this.stakePicking = false;
                })
                .accessibilityText(rs('cancel', '取消'))
            }
            .width('100%')
            .height(34)
            .padding({ left: 6, right: 6 })
            .alignItems(VerticalAlign.Center)
          } else {
            Row() {
              Text('💎 Stake')
                .fontSize(13)
                .padding({ left: 9, right: 9, top: 4, bottom: 4 })
                .backgroundColor($r('app.color.pc_hover'))
                .borderRadius(12)
                .onClick(() => {
                  this.stakePicking = true;
                })
                .accessibilityText(rs('emoji_dice_stake', 'Stake 押注骰子'))
            }
            .width('100%')
            .height(34)
            .padding({ left: 6, right: 6 })
            .alignItems(VerticalAlign.Center)
          }
        }

        Row() {
          ForEach(EMOJI_CATEGORIES, (cat: EmojiCategory, idx: number) => {
            Text(cat.icon)
              .fontSize(16)
              .width(34)
              .height(34)
              .textAlign(TextAlign.Center)
              .borderRadius(17)
              .backgroundColor(this.curTab === idx ? $r('app.color.pc_hover') : Color.Transparent)
              .onClick(() => {
                this.curTab = idx;
                // 切 Tab: 关闭肤色选择行
                this.skinBase = '';
                // R38 FIX-08: 分类切换 → 主网格 LazyForEach 数据源同步
                this.emojiDs.update(this.curEmojis());
                // PC_26: 切分类 Tab 网格回到顶部 (内容切换后偏移不做跨分类保留)
                this.scroller.scrollEdge(Edge.Top);
              })
              .accessibilityText(this.emojiTabLabel(idx))
          }, (cat: EmojiCategory, idx: number) => String(idx))
          // R14 10b: 自定义表情分类 tab (末位; 仅在已装 emoji 贴纸集非空时显示)
          if (this.customTabShown()) {
            Text('✨')
              .fontSize(16)
              .width(34)
              .height(34)
              .textAlign(TextAlign.Center)
              .borderRadius(17)
              .backgroundColor(this.curTab === EMOJI_CATEGORIES.length ? $r('app.color.pc_hover') : Color.Transparent)
              .onClick(() => {
                this.curTab = EMOJI_CATEGORIES.length;
                this.skinBase = '';
                // R38 FIX-08: 切自定义 tab → 主网格数据源同步 (customEmojiIds)
                this.emojiDs.update(this.curEmojis());
                this.scroller.scrollEdge(Edge.Top);
              })
              .accessibilityText(rs('custom_emoji', '自定义表情'))
          }
        }
        .width('100%')
        .height(40)
        .padding({ left: 6, right: 6 })
        .alignItems(VerticalAlign.Center)
      }

      // emoji 网格 (R38 FIX-08: LazyForEach 虚拟化 — 数百 emoji 只渲染可视区; 原 Scroll+Flex
      // 组合不支持 LazyForEach (Flex 非懒加载容器) → 转 Grid 自身滚动 (去掉外层 Scroll,
      // 否则 Scroll 不裁剪子高 → 网格全量撑开, 虚拟化失效); scroller 绑定切 tab 回顶部用, PC_26;
      // 8 列 columnsTemplate 对齐 ReactionPickerPanel 先例; GridItem 内按当前 tab 分支渲染
      // (自定义 tab → customCell, 其余 → 文本 emoji), onDataReloaded 重求值时读最新 curTab)
      if (this.curEmojis().length > 0) {
        Grid(this.scroller) {
          LazyForEach(this.emojiDs, (e: string) => {
            GridItem() {
              // R14 10b: 自定义表情 tab 的网格走贴纸格渲染 (customCell), 其余 tab 为文本 emoji
              if (this.curTab === EMOJI_CATEGORIES.length && this.customTabShown()) {
                this.customCell(e)
              } else {
                Text(e)
                  .fontSize(22)
                  .width(36)
                  .height(36)
                  .textAlign(TextAlign.Center)
                  .borderRadius(6)
                  .onClick(() => {
                    // 点网格 emoji: 关闭肤色选择行再发送
                    this.skinBase = '';
                    this.sendEmoji(e);
                  })
                  // 长按可肤色化 emoji → 显示肤色变体行
                  .gesture(
                    LongPressGesture({ repeat: false, duration: 400 })
                      .onAction(() => {
                        if (this.isSkinable(e)) {
                          this.skinBase = e;
                        }
                      })
                  )
              }
            }
          }, (e: string) => e)
        }
        .columnsTemplate('1fr 1fr 1fr 1fr 1fr 1fr 1fr 1fr')
        .rowsGap(2)
        .columnsGap(2)
        .width('100%')
        .padding({ left: 8, right: 8, top: 4, bottom: 8 })
        .layoutWeight(1)
        .scrollBar(BarState.Off)
        // 预渲染两行, 滑动不白块 (同 StickerGrid)
        .cachedCount(8)
      } else if (this.searchQuery.trim().length > 0) {
        // 搜索无结果提示
        Text(rs('emoji_no_match', '未找到匹配的 emoji'))
          .fontSize(12)
          .fontColor($r('app.color.pc_text_hint'))
          .width('100%')
          .textAlign(TextAlign.Center)
          .padding({ top: 24 })
      }
      } // else 发送模式分支结束 (R13 33-d)
        }
        .width('100%')
        .height('100%')

        // 肤色选择行 (覆盖层: 长按后显示 5 种肤色变体 + 取消; 不挤压网格高度)
        if (this.skinBase.length > 0) {
        Row() {
          ForEach(this.skinVariants(), (v: string) => {
            Text(v)
              .fontSize(20)
              .width(36)
              .height(36)
              .textAlign(TextAlign.Center)
              .borderRadius(6)
              .onClick(() => {
                this.sendEmoji(v);
                this.skinBase = '';
              })
          }, (v: string) => v)
          Text('✕')
            .fontSize(12)
            .fontColor($r('app.color.pc_text_hint'))
            .width(28)
            .height(36)
            .textAlign(TextAlign.Center)
            .onClick(() => { this.skinBase = ''; })
            .accessibilityText(rs('close', '关闭'))
        }
        .width('100%')
        .padding({ left: 8, right: 8, top: 6, bottom: 6 })
        .backgroundColor($r('app.color.pc_header'))
        .border({ width: { top: 1 }, color: $r('app.color.pc_divider') })
      }
      }
      .width('100%')
      .height('100%')
    }
    .width('100%')
    .height(this.panelHeight)
    .backgroundColor($r('app.color.pc_header'))
    .borderRadius(8)
    .shadow({ radius: 16, color: $r('app.color.pc_shadow') })
    .clip(true)
    .border({ width: { top: 1 }, color: $r('app.color.pc_divider') })
    .transition(TransitionEffect.translate({ y: 16 }).combine(TransitionEffect.OPACITY).animation({ duration: 220, curve: Curve.EaseOut }))
  }
}

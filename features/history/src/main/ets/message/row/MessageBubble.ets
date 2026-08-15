// R64-2a: 自 pc/history/MessageBubble.ets 迁入 (纯移动)
import { TGMessage, MessageStatus, rs } from '@tgoh/core';
import { NotificationCenter, TGEvent } from '@tgoh/core';
import { AppConfig } from '@tgoh/core';
import { MediaStore } from '@tgoh/core';
import { History } from '@tgoh/core';
import { RenderRow, TextSegment, TGTextSegments, buildRenderRows } from '@tgoh/core';
import { EmojiCellState, TGEmojiLoader } from '@tgoh/core';
import { ChatThemeStore } from '@tgoh/core'; // R40 FIX-14: 会话主题缓存 (气泡主题色消费)
import { TGEntityActions } from '../../pc/history/TGEntityActions';
import { ThemeManager } from '@tgoh/uicomponents';
import { pasteboard } from '@kit.BasicServicesKit';
import { isSpoilerAnimSupported } from './SpoilerOverlay';
import { TextContentBuilder, textCollapsed, foldedTextHeight, quoteFolded, quoteFoldedHeight } from './MessageTextBuilder';
import { CallMediaBlockBuilder, TranslationBlockBuilder, FactCheckBlockBuilder, WebPreviewBlockBuilder, ReactionsBlockBuilder, StatusBlockBuilder, MessageMetaParams } from './MessageMetaBuilder';
import { isPrivateChat } from './MessageRowResolver';

/**
 * PC 风消息气泡 (参照 tdesktop history/message)
 * - 出站: 浅绿气泡右对齐 + 状态 (Sending✓/Sent✓/Read✓✓)
 * - 入站: 白色气泡左对齐 + 时间戳
 * - 富文本实体渲染: 粗体/斜体/代码/删除线/下划线/链接/提及/Spoiler/引用块
 * - 文本切分算法 → TGTextSegments; 自定义 emoji 加载 → TGEmojiLoader; 实体动作路由 → TGEntityActions
 * - 渲染层拆分: 文本渲染链 → MessageTextBuilder (文件级 @Builder, MessageTextParams);
 *   底部元信息区块 → MessageMetaBuilder (文件级 @Builder, MessageMetaParams)
 */

// ===== R40 FIX-14: 气泡主题化 (会话表情主题消费; 主题数据面见 ChatThemeStore) =====
// R41 A9: 原私有方法 (themeMainColor/mixHex/bubbleBgColor) 上移为模块函数并导出
// bubbleBgColorOf — 分发层小尾巴 (MessageRowContent.BubbleTail) 与气泡本体共用同一
// 取色函数, 尾巴色恒等于气泡底色 (无接缝), 主题逻辑单点维护 (A9 小尾巴主题化)。

/** 会话主题主色 (渐变 start; 未设置/未知主题 → null, 调用方回落默认气泡色;
 *  深色轨随 ThemeManager.isDark) */
function bubbleThemeMainColorOf(msg: TGMessage): string | null {
  const g = ChatThemeStore.instance.gradientOf(msg.dialogId, ThemeManager.instance.isDark);
  return g !== null ? g.start : null;
}

/** 十六进制颜色按比例混合 (base 为底, over 覆盖 ratio; 结果 '#RRGGBB'; 纯数值运算,
 *  不依赖 Color 混色 API; 底衬色硬编码与 resources 对应 (pc_bubble_in/out, 深浅双轨) */
function bubbleMixHex(base: string, over: string, ratio: number): string {
  const br = parseInt(base.substring(1, 3), 16);
  const bg = parseInt(base.substring(3, 5), 16);
  const bb = parseInt(base.substring(5, 7), 16);
  const or = parseInt(over.substring(1, 3), 16);
  const og = parseInt(over.substring(3, 5), 16);
  const ob = parseInt(over.substring(5, 7), 16);
  const r = Math.round(br + (or - br) * ratio);
  const g = Math.round(bg + (og - bg) * ratio);
  const b = Math.round(bb + (ob - bb) * ratio);
  return '#' + r.toString(16).padStart(2, '0') + g.toString(16).padStart(2, '0') + b.toString(16).padStart(2, '0');
}

/** 气泡背景色 (FIX-14: 会话表情主题优先 — 出站气泡覆盖为主题主色 (渐变 start, 完整渐变成本高用主色);
 *  入站气泡默认底色向主题主色低比例 tint (tdesktop 入站白底语义 + 主题可辨识度, 深浅轨底衬
 *  pc_bubble_in #FFFFFF/#171A1F 硬编码对应 resources);
 *  未知/未设置主题 → 回落 pc_bubble_out/in (同 R39 FIX-04 chatBgGradient 回退语义)。
 *  R41 A9: 导出供 MessageRowContent 小尾巴复用 (尾巴色==气泡底色, 无接缝) */
export function bubbleBgColorOf(msg: TGMessage): ResourceColor {
  const theme = bubbleThemeMainColorOf(msg);
  if (theme !== null) {
    if (msg.isOutgoing) {
      return theme;
    }
    return bubbleMixHex(ThemeManager.instance.isDark ? '#171A1F' : '#FFFFFF', theme, 0.12);
  }
  return msg.isOutgoing ? $r('app.color.pc_bubble_out') : $r('app.color.pc_bubble_in');
}

@ReusableV2
@ComponentV2
export struct MessageBubble {
  @Param msg: TGMessage = this.makeDefault();
  /** hover 时显示完整时间 (tdesktop: 状态✓✓ → hover 显示时间) */
  @Param showTime: boolean = false;
  /** 点击某 reaction emoji 时触发 (打开反应者列表)。
   *  参数: messageId, emoji, customEmojiId (自定义反应贴纸 id, 普通 emoji 为空串) */
  @Param onReactionClick: (messageId: number, emoji: string, customEmojiId: string) => void = () => {};
  /** 失败消息点击重发 (tdesktop 点击红圈行为) */
  @Param onResend: (msgId: number) => void = () => {};
  /** 实体动作路由 (mention/hashtag/bot_command 由 HistoryPanel 处理; url/email/phone 本组件直接开浏览器/拨号) */
  @Param onEntityAction: (kind: string, value: string) => void = () => {};
  /** 点击✓✓已读标记 → 查看已读者列表 (chatId, messageId) */
  @Param onShowReaders: (chatId: number, messageId: number) => void = () => {};
  /** F07: 点击「已编辑」标记 → 打开编辑历史面板 (chatId, messageId; TDLib 无
   *  getMessageEditHistory, 面板展示 EditHistoryStore 本地快照时间线) */
  @Param onEditHistory: (chatId: number, messageId: number) => void = () => {};
  /** R56 H1: 频道帖评论入口 (msg.replies>0 时显示"💬 评论"按钮, 点击跳转关联讨论群线程;
   *  与 MediaBubble.openComments 同链, 父级按 getSupergroupFullInfo.linked_chat_id 路由) */
  @Param onOpenComments: (msg: TGMessage) => void = () => {};
  /** 通话记录气泡点击回拨 (透传 TGCallBubble onClick; TGCallBubble 侧 onCallClick prop 由 F40 批次落地) */
  @Param onCallClick: (msg: TGMessage) => void = () => {};
  /** 通话气泡右键菜单「视频通话」→ 视频回拨 (R28 FIX-J3: 透传 TGCallBubble onCallVideo → 父级路由) */
  @Param onCallVideoClick: (msg: TGMessage) => void = () => {};
  /** 多选模式 (行内点击让位给切换选中, 文本链接/实体/spoiler 点击不响应) */
  @Param selectMode: boolean = false;
  /** 12-3: 文本选区变化上抛 (全文偏移; 宿主记录供菜单「引用」优先消费) */
  @Param onSelChange: (start: number, end: number) => void = () => {};
  /** 12-3: 选择菜单「引用所选」(全文偏移; 父级按选区截取原文作 quote 片段并进入回复态) */
  @Param onQuoteSel: (start: number, end: number) => void = () => {};
  /** 12-3: 本消息当前文本选区全文偏移 (onTextSelectionChange 写入; 无选区=0,0) */
  @Local selStart: number = 0;
  @Local selEnd: number = 0;
  /** 12-3 (R34): 跨行选区收集表 (行号 → 全文 [start, end]; 各渲染行独立报告,
   *  拼接结果写 selStart/selEnd — 跨行拖选时最后交互行覆盖全局值的单值记录会丢选区) */
  private selRanges: Map<number, number[]> = new Map<number, number[]>();
  /** 链接预览缩略图本地路径 (mapper 只填 thumbFileId, 懒下载后回填) */
  @Local webThumbPath: string = '';
  /** 复用过期守卫 (下载回调不覆写新消息) */
  private webThumbSeq: number = 0;
  /** 已揭示的 spoiler 片段索引集 (键 = buildSegments 片段绝对索引);
   *  点击遮盖文本切换明文/遮盖; 整体赋值触发 UI 刷新 (Set 原地增删不被 @State 观察);
   *  持久化在 History 会话级缓存 (M5: 滚动往返/切会话不丢), 此处仅当前消息快照 */
  @Local revealedSpans: Set<number> = new Set<number>();
  /** 揭示动画中的 spoiler 片段索引集 (键同 revealedSpans 绝对索引; M6: 动画结束移入
   *  revealedSpans; 滚动复用/销毁时未完成动画直接提交揭示 (见 commitAnimatingSpoilers)) */
  @Local animatingSpans: Set<number> = new Set<number>();
  /** 揭示动画归属消息缓存键 (动画启动时快照; 复用/销毁提交揭示用, 空串 = 无动画中) */
  private animKey: string = '';
  /** 长文本 (>600 字符) 是否已展开 (M3: 展开后不折叠; 换消息/文本编辑自然失效) */
  @Local textExpanded: boolean = false;
  /** 引用块是否已展开 (M4: 展开后保持; 换消息/文本编辑自然失效) */
  @Local quoteExpanded: boolean = false;
  /** 自定义 emoji 贴纸已下载路径 (customEmojiId → path); 整体赋值触发 UI 刷新 */
  @Local emojiPaths: Map<string, string> = new Map<string, string>();
  /** 当前悬停链接段的绝对片段索引 (-1 = 无; Span/Text 级 onHover 驱动, bindPopup 手动 show) */
  @Local hoveredLinkIdx: number = -1;
  /** 右键复制链接目标快照 (悬停态在菜单弹起/指针移向菜单项时可能复位, 以进入悬停瞬间的 URL 为准) */
  @Local linkCtxUrl: string = '';
  /** 状态行日期点击高亮 (点击反馈: 日期文本短暂变 accent 色; 400ms 后自动复位) */
  @Local dateFlash: boolean = false;
  /** FIX-14 (R40): 会话表情主题变更 tick (ChatThemeStore.onChange 驱动; 仅本消息所属会话变更时自增,
   *  经 bubbleBgColor 的 @State 依赖 → 气泡背景色重渲染; 气泡按 msg.dialogId 实时查主题表,
   *  切会话/换消息经 aboutToReuse 复位 msg 后查表回落默认, 无残留) */
  @Local themeTick: number = 0;
  /** X16: 消息字号变更哨兵 (Ctrl+=/Ctrl+- 快捷键调整 AppConfig.fontSize 后自增;
   *  V2 替代 @StorageProp: @Local + aboutToAppear/aboutToReuse 读 AppStorage 当前值
   *  (气泡重建/复用时读取最新 tick 作依赖载体, 经 msgFontSize 注册依赖);
   *  与 ChatSettingsPanel 滑杆共用同一字号真源 (AppConfig.fontSize), 滑杆侧无即时刷新属既有行为) */
  @Local fontTick: number = 0;
  /** FIX-14: 主题变更回调 — 事件会话 == 本消息会话才自增 (池实例复用后 msg 已换,
   *  回调读最新 this.msg → 归属判断恒正确, 其它会话主题变更不触发本气泡重渲染) */
  private themeCb: (chatId: number) => void = (chatId: number) => {
    if (chatId === this.msg.dialogId) {
      this.themeTick++;
    }
  };
  /** 文本切分记忆化缓存 (消息级; 复用即清) */
  private textSegments: TGTextSegments = new TGTextSegments();
  /** 引用块存在性记忆化: 键与 textSegments 缓存键语义一致 (消息身份+文本长+实体数+editDate),
   *  换消息/文本编辑自动失效, 与渲染真相源 (segments) 完全同步; 复用即清 */
  private bqCacheKey: string = '';
  private bqCache: boolean = false;
  /** 自定义 emoji 贴纸加载器 (元数据拉取/下载缓存; 复用即清) */
  private emojiLoader: TGEmojiLoader = new TGEmojiLoader((paths: Map<string, string>): void => {
    this.emojiPaths = paths;
  }, (): Map<string, string> => this.emojiPaths);
  /** 实体动作路由 (段级点击/正文兜底/开链接; 同帧互斥标记随复用复位) */
  private entityActions: TGEntityActions = new TGEntityActions(
    () => this.getUIContext(),
    (): boolean => this.selectMode,
    (): TGMessage => this.msg,
    (): TextSegment[] => this.buildSegments(),
    (kind: string, value: string): void => {
      this.onEntityAction(kind, value);
    }
  );

  /** 链接预览缩略图懒下载 (复用池实例复用时不重复下载) */
  aboutToAppear(): void {
    // X16 V2: 复用池实例重建时读取最新字号 tick (原 @StorageProp 订阅语义的替代)
    this.fontTick = AppStorage.get<number>('chat_font_size_tick') ?? 0;
    this.loadWebThumb();
    // 批量拉取消息内自定义 emoji 贴纸
    this.loadCustomEmojis();
    // FIX-14: 订阅会话主题变更 (主题变更广播 chatId, 归属本消息会话才自增 themeTick 重渲染;
    // 池实例与销毁均配对 removeChangeListener, 见 aboutToDisappear)
    ChatThemeStore.instance.onChange(this.themeCb);
  }

  aboutToReuse(): void {
    // X16 V2: 复用池实例换消息时刷新字号 tick (原 @StorageProp 订阅语义的替代)
    this.fontTick = AppStorage.get<number>('chat_font_size_tick') ?? 0;
    // V1 语义: 回调先于新属性赋值触发, 此刻 this.msg 仍是旧消息值 → 先用 params 同步新值
    // (框架回调返回后赋相同值, 等价), 使下方 spoilerKey/缩略图/emoji 恢复均按新消息执行
    // M6: 揭示动画未完成即滚动复用 → 直接提交揭示 (防"点击了但回来仍遮盖";
    // 键用动画启动时快照 — 复用后 msg 已换, spoilerKey() 指向新消息)
    this.commitAnimatingSpoilers();
    this.animatingSpans = new Set<number>();
    this.animKey = '';
    this.webThumbPath = '';
    this.webThumbSeq++;
    // spoiler 揭示状态按消息恢复 (M5: History 会话级缓存, 滚动往返/切会话不丢; 未命中空集)
    this.revealedSpans = History.getInstance().getRevealedSpoilers(this.spoilerKey()) ?? new Set<number>();
    // 长文本展开状态按消息恢复 (M3: 默认折叠; 会话级缓存同 spoilerKey 语义 — 池实例共享,
    // 滚动复用往返保持展开, 换消息/文本编辑 key 变化自然失效)
    this.textExpanded = History.getInstance().getMessageFlag(this.spoilerKey() + '|textExpand');
    // 引用块展开状态按消息恢复 (M4: 默认按 quoteCollapsed 折叠; 同上)
    this.quoteExpanded = History.getInstance().getMessageFlag(this.spoilerKey() + '|quoteExpand');
    // 复用池实例缓存按消息身份作废 (segCache 键含 msg id 本可命中, 但池化实例
    // 长期持有多份旧缓存, 千条群滚动时内存累积; 复用即清)
    this.textSegments.reset();
    // 引用块标志缓存随消息身份作废 (同 textSegments 理由)
    this.bqCacheKey = '';
    // 复用即清自定义 emoji 缓存引用 (池化实例长期持有多份旧消息贴纸缓存, 复用作废)
    this.emojiLoader.reset();
    this.emojiPaths = new Map<string, string>();
    // 同帧互斥标记随复用复位 (旧消息点击残留不得吞新消息点击)
    this.entityActions.reset();
    // 悬停态随复用复位 (旧消息悬停残留不得影响新消息渲染/弹层)
    this.hoveredLinkIdx = -1;
    // 右键复制链接快照随复用复位
    this.linkCtxUrl = '';
    // 日期点击高亮随复用复位
    this.dateFlash = false;
    // 12-3 (R34): 选区状态随复用复位 — 池实例残留旧消息选区会污染新消息
    // 菜单「复制/引用所选」(偏移错位截取原文) 与宿主 selMap
    this.selRanges.clear();
    this.selStart = 0;
    this.selEnd = 0;
    this.loadWebThumb();
    this.loadCustomEmojis();
  }

  aboutToDisappear(): void {
    // M6: 组件销毁 (非复用路径) 时未完成揭示动画直接提交揭示
    // (动画侧定时器已由 SpoilerOverlay aboutToDisappear/Recycle 释放)
    this.commitAnimatingSpoilers();
    // FIX-14: 退订会话主题变更 (与 aboutToAppear 配对, 防监听器泄漏)
    ChatThemeStore.instance.removeChangeListener(this.themeCb);
  }

  /** spoiler 缓存键 (账号前缀 + 消息身份 + 文本长度; 账号前缀防多账号串号 (同 MessageRow.serviceActorCacheKey);
   *  文本长度区分本地草稿消息, 编辑后揭示状态自然失效) */
  private spoilerKey(): string {
    return String(AppConfig.getInstance().currentUserId) + '|' + this.msg.dialogId + '|' + this.msg.id + '|' + this.msg.text.length;
  }

  private loadWebThumb(): void {
    const wp = this.msg.webPage;
    if (!wp || wp.thumbFileId <= 0) return;
    if (wp.thumbPath.length > 0) {
      this.webThumbPath = wp.thumbPath;
      return;
    }
    const seq = this.webThumbSeq;
    MediaStore.getInstance().download(wp.thumbFileId, 4).then((p: string) => {
      if (seq !== this.webThumbSeq) return;
      if (p.length > 0) {
        wp.thumbPath = p;
        this.webThumbPath = p;
      }
    }).catch(() => {
      // 缩略图下载失败不影响卡片文字
    });
  }

  /** 批量拉取消息内自定义 emoji 贴纸 (元数据拉取 + 下载缓存 → TGEmojiLoader) */
  private loadCustomEmojis(): void {
    this.emojiLoader.loadCustomEmojis(this.buildSegments());
  }

  private makeDefault(): TGMessage {
    return this.blankMsg();
  }

  private blankMsg(): TGMessage {
    const m = new TGMessage();
    m.mediaSpoiler = false;
    m.quoteCollapsed = false;
    return m;
  }

  /** segments 记忆化缓存入口 (按消息身份命中; 切分算法与缓存实现 → TGTextSegments) */
  private buildSegments(): TextSegment[] {
    return this.textSegments.buildSegments(this.msg.dialogId, this.msg.id, this.msg.text, this.msg.entities, this.msg.editDate);
  }

  /** 片段按 isBlockquote 连续分组为渲染行 (引用块独占一行容器, 竖线/底色整行贯通) */
  private buildRenderRows(): RenderRow[] {
    return buildRenderRows(this.buildSegments());
  }

  /** 12-3: 每行渲染行的全文起始字符偏移表 (与 buildRenderRows 同源同序派生;
   *  行文本长度 = 行内各段 text 长度之和) */
  private buildRowStarts(): number[] {
    const rows = this.buildRenderRows();
    const starts: number[] = [0];
    let acc: number = 0;
    for (let i = 0; i < rows.length; i++) {
      const segs = rows[i].segs;
      for (let j = 0; j < segs.length; j++) {
        acc += segs[j].text.length;
      }
      starts.push(acc);
    }
    return starts;
  }

  /** 12-3: 选择菜单「复制」— 选区文本写系统剪贴板 (无有效选区静默; 受保护内容由父级
   *  消息级拦截, 此处仅按偏移截取) */
  private copySelection(start: number, end: number): void {
    if (start < 0 || end <= start || end > this.msg.text.length) return;
    const text = this.msg.text.substring(start, end);
    try {
      // pasteboard (官方语义): createData(mimeType, 内容) 构造剪贴板数据;
      // getSystemPasteboard().setData 异步写入系统剪贴板 (跨进程系统调用), 失败走 reject → catch 静默
      const data = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, text);
      pasteboard.getSystemPasteboard().setData(data).catch(() => {
        // 剪贴板写入失败静默 (系统级失败, 无重试价值)
      });
    } catch (e) {
      // 创建剪贴板数据失败静默
    }
  }

  /** 12-3: 选择菜单「引用所选」— 经 prop 上抛 (父级截取选区文本 → startReply quote 片段) */
  private quoteSelection(start: number, end: number): void {
    if (start < 0 || end <= start || end > this.msg.text.length) return;
    this.onQuoteSel(start, end);
  }

  /** 12-3 (R34): 行选区变化处理 — 收集跨行选区并拼接为连续区间写 selStart/selEnd 上抛。
   *  ArkUI 各渲染行 Text 独立报告选区: 行 A 拖到行 C 时 A/C 分别回调, 仅存最后交互行
   *  会丢 A 行选区 → 按行聚合取 [最小起点, 最大终点] 连续区间, 拖选路径上的行间文本
   *  一并包含 (与 PC 跨行拖选语义一致); 行失选回调 (end<=start) 时移除该行 */
  private handleRowSelChange(rowIdx: number, start: number, end: number): void {
    if (end <= start) {
      this.selRanges.delete(rowIdx);
    } else {
      this.selRanges.set(rowIdx, [start, end]);
    }
    let minStart: number = -1;
    let maxEnd: number = -1;
    this.selRanges.forEach((r: number[]): void => {
      if (minStart < 0 || r[0] < minStart) minStart = r[0];
      if (r[1] > maxEnd) maxEnd = r[1];
    });
    if (minStart < 0 || maxEnd <= minStart) {
      minStart = 0;
      maxEnd = 0;
    }
    this.selStart = minStart;
    this.selEnd = maxEnd;
    this.onSelChange(minStart, maxEnd);
  }

  /** 消息文本是否含引用块片段 (扫描结果按消息身份记忆化, 避免每帧重扫;
   *  键与 buildSegments 缓存键一致, 换消息/文本编辑自动失效) */
  private hasBlockquote(): boolean {
    const key = this.msg.dialogId + '|' + this.msg.id + '|' + this.msg.text.length + '|'
      + this.msg.entities.length + '|' + this.msg.editDate;
    if (key !== this.bqCacheKey) {
      this.bqCacheKey = key;
      const segs = this.buildSegments();
      let found: boolean = false;
      for (let i = 0; i < segs.length; i++) {
        if (segs[i].isBlockquote) {
          found = true;
          break;
        }
      }
      this.bqCache = found;
    }
    return this.bqCache;
  }

  // ===== M3: 长文本折叠 (tdesktop: 超长消息折叠为前几行 + 展开链接) =====
  // 折叠判定/高度/底色 → MessageTextBuilder 模块函数 (textCollapsed/foldedTextHeight/bubbleBgColor)

  /** 点击展开长文本 (会话级持久: 滚动往返不重置, 换消息/文本编辑自然失效) */
  private expandText(): void {
    this.textExpanded = true;
    History.getInstance().setMessageFlag(this.spoilerKey() + '|textExpand', true);
  }

  // ===== M4: 折叠引用块 (expandable_blockquote) =====
  // 折叠判定/高度 → MessageTextBuilder 模块函数 (quoteCollapsed/quoteFolded/quoteFoldedHeight)

  /** 点击展开折叠引用块 (会话级持久: 滚动往返不重置, 换消息/文本编辑自然失效) */
  private expandQuote(): void {
    this.quoteExpanded = true;
    History.getInstance().setMessageFlag(this.spoilerKey() + '|quoteExpand', true);
  }

  /** 点击 spoiler 片段切换揭示/遮盖 (整体赋新 Set 保证 @State 生效; 消息级缓存保持滚动往返)。
   *  M6: 未揭示文本段点击 → 粒子消散动画 (动画结束才写入 revealedSpans);
   *  低端机/行内 emoji spoiler 直接揭示; 已揭示点击重新遮盖 (不播动画) */
  private toggleSpoiler(segIdx: number): void {
    // 多选模式: spoiler 点击让位给切换选中 (不揭示)
    if (this.selectMode) return;
    // 动画中: 点击已由粒子层消费 (跳过动画直接揭示), 此处兜底防双击竞态
    if (this.animatingSpans.has(segIdx)) return;
    const next = new Set<number>(this.revealedSpans);
    if (next.has(segIdx)) {
      // 已揭示 → 点击重新遮盖 (直接切换, 与 tdesktop 一致)
      next.delete(segIdx);
      this.revealedSpans = next;
      History.getInstance().setRevealedSpoilers(this.spoilerKey(), next);
    } else if (isSpoilerAnimSupported() && !this.isEmojiSpoiler(segIdx)) {
      // 未揭示文本段 → 粒子消散动画 (替代纯灰文字直接变正文); 动画结束回调真正揭示
      this.startSpoilerAnim(segIdx);
    } else {
      // 低端机降级 (P1: 无 Canvas 硬件加速能力) / 行内 emoji spoiler (动画仅覆盖文本段): 直接揭示
      next.add(segIdx);
      this.revealedSpans = next;
      History.getInstance().setRevealedSpoilers(this.spoilerKey(), next);
    }
    // Span onClick 与 Text onClick 同帧互斥: 点击遮盖文本时不再触发实体动作 (下个事件循环自动复位)
    this.entityActions.spoilerTogglePending = true;
    setTimeout(() => { this.entityActions.spoilerTogglePending = false; }, 0);
  }

  /** 启动 spoiler 揭示粒子动画 (记录归属消息缓存键快照, 复用/销毁时提交未完成动画) */
  private startSpoilerAnim(segIdx: number): void {
    const next = new Set<number>(this.animatingSpans);
    next.add(segIdx);
    this.animatingSpans = next;
    this.animKey = this.spoilerKey();
  }

  /** 粒子动画结束回调 (幂等): 移出动画集 + 真正揭示并持久化 (M5 会话级缓存) */
  private onSpoilerAnimFinished(segIdx: number): void {
    const anim = new Set<number>(this.animatingSpans);
    anim.delete(segIdx);
    this.animatingSpans = anim;
    if (anim.size === 0) this.animKey = '';
    const next = new Set<number>(this.revealedSpans);
    next.add(segIdx);
    this.revealedSpans = next;
    History.getInstance().setRevealedSpoilers(this.spoilerKey(), next);
  }

  /** 动画未完成即滚动复用/销毁: 直接提交揭示到会话缓存 (防"点击了但回来仍遮盖";
   *  键用动画启动时快照 — 复用后 msg 已换, spoilerKey() 指向新消息) */
  private commitAnimatingSpoilers(): void {
    if (this.animKey.length === 0 || this.animatingSpans.size === 0) return;
    const committed = History.getInstance().getRevealedSpoilers(this.animKey) ?? new Set<number>();
    const merged = new Set<number>(committed);
    this.animatingSpans.forEach((i: number): void => { merged.add(i); });
    History.getInstance().setRevealedSpoilers(this.animKey, merged);
    this.animKey = '';
  }

  /** 该片段是否为行内 emoji spoiler (M6 动画仅覆盖文本段; emoji 段点击直接揭示) */
  private isEmojiSpoiler(segIdx: number): boolean {
    const segs = this.buildSegments();
    return segIdx >= 0 && segIdx < segs.length && segs[segIdx].isCustomEmoji;
  }

  /** 行内渲染状态解析 (缓存查询集中在渲染前, 避免 @Builder 内多次 Map 访问) */
  private emojiCellState(seg: TextSegment): EmojiCellState {
    return this.emojiLoader.cellState(seg, this.emojiPaths);
  }

  /** 链接段 onHover 回调: 记录悬停段绝对索引 ('' 无 url 的链接段悬停仅记索引, 不变色不弹层);
   *  K-09: 悬停瞬间快照复制目标 URL —— 菜单弹起/指针移向菜单项时悬停态可能复位, 复制仍用快照 */
  private setLinkHover(absIdx: number, h: boolean): void {
    this.hoveredLinkIdx = h ? absIdx : -1;
    if (h) {
      this.linkCtxUrl = this.hoveredLinkUrl();
    }
  }

  /** 链接段字体色: 悬停中且带 URL → 悬停色, 否则 accent (tdesktop: 悬停链接加深/提亮 accent) */
  private linkFontColor(seg: TextSegment, absIdx: number): ResourceColor {
    return seg.url.length > 0 && this.hoveredLinkIdx === absIdx
      ? this.linkHoverColor()
      : $r('app.color.pc_accent');
  }

  /** 链接段悬停色 (无专用色资源 → 按主题取字面量: 浅色加深 accent, 深色提亮 accent) */
  private linkHoverColor(): string {
    return ThemeManager.instance.isDark ? '#86C8FF' : '#1B77BA';
  }

  /** 当前悬停链接段 URL (未悬停/非 url 段返回 '') */
  private hoveredLinkUrl(): string {
    if (this.hoveredLinkIdx < 0) return '';
    const segs = this.buildSegments();
    return this.hoveredLinkIdx < segs.length ? segs[this.hoveredLinkIdx].url : '';
  }

  /** 悬停链接段是否属于本行 (多行渲染时 bindPopup 只在该行弹, 防同消息多弹层) */
  private rowHasHoveredLink(row: RenderRow): boolean {
    const idx = this.hoveredLinkIdx;
    if (idx < 0) return false;
    const end = row.baseIdx + row.segs.length;
    return idx >= row.baseIdx && idx < end;
  }

  /** 复制链接到系统剪贴板 + toast (K-09; pasteboard 写法同 TGChatHeader.copyText;
   *  右键菜单 UI → MessageTextBuilder.LinkCtxMenuBuilder) */
  private async copyLink(url: string): Promise<void> {
    if (url.length === 0) return;
    try {
      // pasteboard 写法同 copySelection (createData + setData); await 变体, 失败走 catch 提示
      const data = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, url);
      await pasteboard.getSystemPasteboard().setData(data);
      this.getUIContext().getPromptAction().showToast({ message: rs('link_copied', '链接已复制') });
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: rs('copy_failed', '复制失败') });
    }
  }

  /** 消息正文字号 (聊天设置页可调, 非法值回退 14) */
  private msgFontSize(): number {
    // X16: 读取 fontTick 注册 @StorageProp 依赖 — 快捷键调字号后 AppStorage tick 自增
    // → 本方法重算 → 气泡重渲染 (值本身无意义, 仅作依赖载体, 同 themeTick 先例)
    const tick: number = this.fontTick;
    const s = AppConfig.getInstance().fontSize;
    return s >= 12 && s <= 22 ? s : 14;
  }

  // ===== R40 FIX-14: 气泡主题化 (会话表情主题消费; 主题数据面见 ChatThemeStore) =====

  /** 气泡背景色 (FIX-14 主题优先逻辑见模块函数 bubbleBgColorOf; 本方法仅为 @State 依赖
   *  载体 — tick 在 build 实参位被读取注册依赖, 主题变更经 themeTick 自增触发重渲染
   *  (同 Composer.composerBgColor(tick) 先例); 切会话/换消息查表自然回落, 无残留) */
  private bubbleBgColor(tick: number): ResourceColor {
    return bubbleBgColorOf(this.msg);
  }

  /** 状态行日期点击: 发布 OpenDateJump=327 事件 (载荷 {date} = 本消息时间戳 unix 秒) →
   *  HistoryPanel 打开日期跳转浮层并预填本日消息日期 (复用 MediaJumpCalendar → jumpToDay 按日期定位)。
   *  R38 FIX-14 接线 (原 R37 G2 半成品: 仅闪烁无动作); 闪烁保留作点击反馈 (浮层打开前瞬间高亮)。
   *  多选模式让位给切换选中 (同其它行内点击守卫) */
  private onDateTap(): void {
    if (this.selectMode) return;
    this.dateFlash = true;
    setTimeout(() => { this.dateFlash = false; }, 400);
    // ArkTS: 对象字面量载荷需显式 Record 类型 (同 OpenStories/OpenGiftPanel 发布写法)
    const payload: Record<string, Object> = { 'date': this.msg.date };
    NotificationCenter.getInstance().post(TGEvent.OpenDateJump, payload);
  }

  /** L5 消息组件化: 元信息区块参数已改为调用点对象字面量直传 (按引用 — arkts-builder.md:119),
   *  本方法删除 (方法返回值属按值传递不刷新 :210) */

  build() {
    Column() {
      // 通话记录气泡 / 媒体占位 (组件化拆分 → MessageMetaBuilder.CallMediaBlockBuilder)
      // 对象字面量直传 (按引用 — arkts-builder.md:119): 方法返回值属按值传递不刷新 (:210),
      // 字面量字段直接引用本组件状态/回调, 消息更新后 @Builder 内 UI 跟随最新值
      CallMediaBlockBuilder({
        rs: (key: string, fallback: string): string => rs(key, fallback),
        msg: this.msg,
        showTime: this.showTime,
        selectMode: this.selectMode,
        webThumbPath: this.webThumbPath,
        dateFlash: this.dateFlash,
        isPrivate: isPrivateChat(this.msg.dialogId),
        onCallClick: (): void => { this.onCallClick(this.msg); },
        onCallVideoClick: (): void => { this.onCallVideoClick(this.msg); },
        onReactionClick: (messageId: number, emoji: string, customEmojiId: string): void => {
          this.onReactionClick(messageId, emoji, customEmojiId);
        },
        onStatusClick: (): void => {
          if (this.msg.status === MessageStatus.Failed) {
            this.onResend(this.msg.id);
          } else if (this.msg.isOutgoing && (this.msg.isRead || this.msg.status === MessageStatus.Read)) {
            // ✓✓ 已读 → 查看已读者列表
            this.onShowReaders(this.msg.dialogId, this.msg.id);
          }
        },
        // F07: 已编辑标记 → 编辑历史面板 (HistoryPanel 路由; 与 Reactions/Status 块同链)
        onEditHistoryClick: (): void => {
          this.onEditHistory(this.msg.dialogId, this.msg.id);
        },
        onDateTap: (): void => { this.onDateTap(); }
      })

      // 富文本 (M3: 长文本 >600 字符自动折叠为前 6 行 + 展开按钮, 展开后不折叠;
      // 渲染链 → MessageTextBuilder.TextContentBuilder, 状态/动作经 MessageTextParams 注入)
      // 12-3 (R34): 折叠态为整文本渲染 + clip 视觉截断 — Text 组件内容与原文一致,
      // 选区偏移与原文对齐, 行偏移表全量传入 (R31 曾折叠态传 [] 禁跟踪, 致多行引用
      // 消息折叠态下「引用所选」偏移错位; clip 语义澄清后修正)
      if (this.msg.text.length > 0) {
        TextContentBuilder({
          rs: (key: string, fallback: string): string => rs(key, fallback),
          // R55 fix-13: pre 块语言标签 — TDLib pre.language 尚未经 computeSegments 透传,
          // 默认 '' 不显示标签 (上游透传后此处注入生效, 见 MessageTextBuilder.ets preLanguageOf 注释)
          preLanguageOf: (seg: TextSegment): string => '',
          renderRows: this.buildRenderRows(),
          hasBlockquote: this.hasBlockquote(),
          fallbackSegs: this.buildSegments(),
          quoteFolded: quoteFolded(this.msg, this.quoteExpanded),
          quoteFoldedHeight: quoteFoldedHeight(this.msgFontSize()),
          textCollapsed: textCollapsed(this.msg.text.length, this.textExpanded),
          foldedTextHeight: foldedTextHeight(this.msgFontSize()),
          // R49 F90: 遮罩终点色与气泡本体同源 bubbleBgColorOf (主题优先) — 主题化会话折叠
          // 长文本底部渐隐与气泡底色无接缝 (R48 B20-3/A29-N2; 原 bubbleBgColor V1 资源色已删)
          bubbleBgColor: bubbleBgColorOf(this.msg),
          revealedSpans: this.revealedSpans,
          animatingSpans: this.animatingSpans,
          hoveredLinkIdx: this.hoveredLinkIdx,
          hoveredLinkUrl: this.hoveredLinkUrl(),
          linkCtxUrl: this.linkCtxUrl,
          selStart: this.selStart,
          selEnd: this.selEnd,
          rowStarts: this.buildRowStarts(),
          onSelChange: (rowIdx: number, start: number, end: number): void => {
            this.handleRowSelChange(rowIdx, start, end);
          },
          onQuoteSel: (start: number, end: number): void => { this.quoteSelection(start, end); },
          copySelText: (start: number, end: number): void => { this.copySelection(start, end); },
          msgFontSize: (): number => this.msgFontSize(),
          emojiCellState: (seg: TextSegment): EmojiCellState => this.emojiCellState(seg),
          toggleSpoiler: (segIdx: number): void => { this.toggleSpoiler(segIdx); },
          onSpoilerAnimFinished: (segIdx: number): void => { this.onSpoilerAnimFinished(segIdx); },
          expandQuote: (): void => { this.expandQuote(); },
          expandText: (): void => { this.expandText(); },
          setLinkHover: (absIdx: number, hover: boolean): void => { this.setLinkHover(absIdx, hover); },
          linkFontColor: (seg: TextSegment, absIdx: number): ResourceColor => this.linkFontColor(seg, absIdx),
          rowHasHoveredLink: (row: RenderRow): boolean => this.rowHasHoveredLink(row),
          copyLink: (url: string): void => { this.copyLink(url); },
          onEntityClick: (): void => { this.entityActions.handleEntityClick(); },
          onSegmentClick: (seg: TextSegment): void => { this.entityActions.handleSegmentClick(seg); }
        })
      }

      // 翻译文本 / fact check / 链接预览 / Reactions / 状态行 (组件化拆分 → MessageMetaBuilder)
      // 对象字面量直传 (按引用 — arkts-builder.md:119): 见上方 CallMediaBlockBuilder 注释
      TranslationBlockBuilder({
        rs: (key: string, fallback: string): string => rs(key, fallback),
        msg: this.msg,
        showTime: this.showTime,
        selectMode: this.selectMode,
        webThumbPath: this.webThumbPath,
        dateFlash: this.dateFlash,
        isPrivate: isPrivateChat(this.msg.dialogId),
        onCallClick: (): void => { this.onCallClick(this.msg); },
        onCallVideoClick: (): void => { this.onCallVideoClick(this.msg); },
        onReactionClick: (messageId: number, emoji: string, customEmojiId: string): void => {
          this.onReactionClick(messageId, emoji, customEmojiId);
        },
        onStatusClick: (): void => {
          if (this.msg.status === MessageStatus.Failed) {
            this.onResend(this.msg.id);
          } else if (this.msg.isOutgoing && (this.msg.isRead || this.msg.status === MessageStatus.Read)) {
            // ✓✓ 已读 → 查看已读者列表
            this.onShowReaders(this.msg.dialogId, this.msg.id);
          }
        },
        // F07: 已编辑标记 → 编辑历史面板
        onEditHistoryClick: (): void => {
          this.onEditHistory(this.msg.dialogId, this.msg.id);
        },
        onDateTap: (): void => { this.onDateTap(); }
      })
      FactCheckBlockBuilder({
        rs: (key: string, fallback: string): string => rs(key, fallback),
        msg: this.msg,
        showTime: this.showTime,
        selectMode: this.selectMode,
        webThumbPath: this.webThumbPath,
        dateFlash: this.dateFlash,
        isPrivate: isPrivateChat(this.msg.dialogId),
        onCallClick: (): void => { this.onCallClick(this.msg); },
        onCallVideoClick: (): void => { this.onCallVideoClick(this.msg); },
        onReactionClick: (messageId: number, emoji: string, customEmojiId: string): void => {
          this.onReactionClick(messageId, emoji, customEmojiId);
        },
        onStatusClick: (): void => {
          if (this.msg.status === MessageStatus.Failed) {
            this.onResend(this.msg.id);
          } else if (this.msg.isOutgoing && (this.msg.isRead || this.msg.status === MessageStatus.Read)) {
            // ✓✓ 已读 → 查看已读者列表
            this.onShowReaders(this.msg.dialogId, this.msg.id);
          }
        },
        // F07: 已编辑标记 → 编辑历史面板
        onEditHistoryClick: (): void => {
          this.onEditHistory(this.msg.dialogId, this.msg.id);
        },
        onDateTap: (): void => { this.onDateTap(); }
      })
      WebPreviewBlockBuilder({
        rs: (key: string, fallback: string): string => rs(key, fallback),
        msg: this.msg,
        showTime: this.showTime,
        selectMode: this.selectMode,
        webThumbPath: this.webThumbPath,
        dateFlash: this.dateFlash,
        isPrivate: isPrivateChat(this.msg.dialogId),
        onCallClick: (): void => { this.onCallClick(this.msg); },
        onCallVideoClick: (): void => { this.onCallVideoClick(this.msg); },
        onReactionClick: (messageId: number, emoji: string, customEmojiId: string): void => {
          this.onReactionClick(messageId, emoji, customEmojiId);
        },
        onStatusClick: (): void => {
          if (this.msg.status === MessageStatus.Failed) {
            this.onResend(this.msg.id);
          } else if (this.msg.isOutgoing && (this.msg.isRead || this.msg.status === MessageStatus.Read)) {
            // ✓✓ 已读 → 查看已读者列表
            this.onShowReaders(this.msg.dialogId, this.msg.id);
          }
        },
        // F07: 已编辑标记 → 编辑历史面板
        onEditHistoryClick: (): void => {
          this.onEditHistory(this.msg.dialogId, this.msg.id);
        },
        onDateTap: (): void => { this.onDateTap(); }
      })
      ReactionsBlockBuilder({
        rs: (key: string, fallback: string): string => rs(key, fallback),
        msg: this.msg,
        showTime: this.showTime,
        selectMode: this.selectMode,
        webThumbPath: this.webThumbPath,
        dateFlash: this.dateFlash,
        isPrivate: isPrivateChat(this.msg.dialogId),
        onCallClick: (): void => { this.onCallClick(this.msg); },
        onCallVideoClick: (): void => { this.onCallVideoClick(this.msg); },
        onReactionClick: (messageId: number, emoji: string, customEmojiId: string): void => {
          this.onReactionClick(messageId, emoji, customEmojiId);
        },
        onStatusClick: (): void => {
          if (this.msg.status === MessageStatus.Failed) {
            this.onResend(this.msg.id);
          } else if (this.msg.isOutgoing && (this.msg.isRead || this.msg.status === MessageStatus.Read)) {
            // ✓✓ 已读 → 查看已读者列表
            this.onShowReaders(this.msg.dialogId, this.msg.id);
          }
        },
        // F07: 已编辑标记 → 编辑历史面板 (HistoryPanel 路由)
        onEditHistoryClick: (): void => {
          this.onEditHistory(this.msg.dialogId, this.msg.id);
        },
        onDateTap: (): void => { this.onDateTap(); }
      })
      StatusBlockBuilder({
        rs: (key: string, fallback: string): string => rs(key, fallback),
        msg: this.msg,
        // F62: 会话类型门控 (群聊/频道出站仅时间戳, 经 Dialogs 缓存查 chat 类型)
        isPrivate: isPrivateChat(this.msg.dialogId),
        showTime: this.showTime,
        selectMode: this.selectMode,
        webThumbPath: this.webThumbPath,
        dateFlash: this.dateFlash,
        onCallClick: (): void => { this.onCallClick(this.msg); },
        onCallVideoClick: (): void => { this.onCallVideoClick(this.msg); },
        onReactionClick: (messageId: number, emoji: string, customEmojiId: string): void => {
          this.onReactionClick(messageId, emoji, customEmojiId);
        },
        onStatusClick: (): void => {
          if (this.msg.status === MessageStatus.Failed) {
            this.onResend(this.msg.id);
          } else if (this.msg.isOutgoing && (this.msg.isRead || this.msg.status === MessageStatus.Read)) {
            // ✓✓ 已读 → 查看已读者列表
            this.onShowReaders(this.msg.dialogId, this.msg.id);
          }
        },
        // F07: 已编辑标记 → 编辑历史面板 (HistoryPanel 路由)
        onEditHistoryClick: (): void => {
          this.onEditHistory(this.msg.dialogId, this.msg.id);
        },
        onDateTap: (): void => { this.onDateTap(); }
      })
      // R56 H1: 频道帖评论入口 (文本消息有讨论串 replies>0 时显示, 与 MediaBubble 同款;
      // 多选模式让位给行级切换选中 — 对齐其余内容动作惯例)
      if (this.msg.replies > 0 && !this.selectMode) {
        Row() {
          Text(rs('media_comments_btn', '💬 评论'))
            .fontSize(12)
            .fontColor($r('app.color.pc_accent'))
            .padding({ left: 10, right: 10, top: 4, bottom: 4 })
            .borderRadius(10)
            .backgroundColor($r('app.color.pc_hover'))
            .onClick(() => { this.onOpenComments(this.msg); })
        }
        .width('100%')
        .justifyContent(FlexAlign.Start)
        .margin({ top: 4 })
      }
    }
    .padding({ left: 10, right: 10, top: 7, bottom: 5 })
    // FIX-14: 会话表情主题优先 (主题主色/tint; 未知主题回落 pc_bubble_out/in; themeTick 为依赖载体)
    .backgroundColor(this.bubbleBgColor(this.themeTick))
    .borderRadius(12)
    // 02-21: 气泡最大宽度 72% → 430vp 固定上限 (tdesktop msgMaxWidth: 430px, chat.style:14;
    // 语义 = min(430, 可用宽) — 窄行由外层行约束自然收窄, 宽窗不再随窗等比放大)
    .constraintSize({ maxWidth: 430 })
    .alignItems(HorizontalAlign.Start)
  }
}

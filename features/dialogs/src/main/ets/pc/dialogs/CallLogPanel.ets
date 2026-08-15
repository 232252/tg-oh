import { TDLibService, rs } from '@tgoh/core';
import { ChatFacade } from '@tgoh/core';
import { Dialogs } from '@tgoh/core';
import { NotificationCenter } from '@tgoh/core';
import { TGEvent } from '@tgoh/core';
import { TGCallLog } from '@tgoh/core';
import { CallType } from '@tgoh/core';
import { TGUser } from '@tgoh/core';
import { tdUserToTGUser } from '@tgoh/core';
import { AvatarLoader } from '@tgoh/core';
// P0 打开链 (契约 §4.2): 打开会话唯一入口 UiStore.openChat (selectedChatId + generation + jumpMessageId 真源)
import { UiStore } from '@tgoh/core';
import { SYM_PHONE, SYM_PHONE_DOWN, SYM_VIDEO, TGVAvatar } from '@tgoh/uicomponents';
import { formatDuration, formatDialogTime } from '@tgoh/utils';

/**
 * 通话记录行 = TGCallLog + 行渲染细分派生 (呼出/拒接, 判定同 mapper content/Other.ets messageCall;
 *  isPrivate: 私聊通话标记 — 群呼/频道呼记录仅能打开会话定位, 无 1:1 对端可回拨 (P1 修复:
 *  旧实现 userId 兜底为负 chatId, 回拨 post 负 peerId 呼叫必失败, 群呼行回拨按钮据此禁用) */
interface CallLogRow {
  item: TGCallLog;
  isOutgoing: boolean;
  isDeclined: boolean;
  /** 私聊通话 (chatTypePrivate): 仅私聊允许 1:1 语音回拨 (群呼/频道呼为 false) */
  isPrivate: boolean;
}

/** 行组件 @Param 默认值 (ArkTS 需初始化; LazyForEach 每次传入真实行, 默认值仅占位) */
const BLANK_ROW: CallLogRow = {
  item: {
    id: 0, userId: 0, userName: '', type: CallType.Incoming, date: 0,
    duration: 0, isVideo: false, isReasonMissed: false, chatId: 0
  },
  isOutgoing: false,
  isDeclined: false,
  isPrivate: false
};

/** CallBackOpen 事件载荷 (MainWindow.callBackOpenCb 按 Record 解析 peerId/peerName/isVideo;
 *  显式接口以满足 ArkTS 对象字面量规则, 原 `as Object` 不合法) */
interface CallBackPayload {
  peerId: number;
  peerName: string;
  isVideo: boolean;
}

/**
 * 通话记录列表数据源 (R44 A1: ForEach → LazyForEach 虚拟化, 只渲染可视区;
 *  分页续拉经尾部逐条 onDataAdd 增量追加 — 已渲染行与滚动位置保留,
 *  整表 onDataReloaded 会重建可视区丢滚动位置; 仅 reload 首屏整表替换用 onDataReloaded)
 */
class CallLogDataSource implements IDataSource {
  private items: CallLogRow[] = [];
  private listeners: DataChangeListener[] = [];

  totalCount(): number {
    return this.items.length;
  }

  getData(index: number): CallLogRow {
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

  /** 首屏整表替换 (reload; 列表为空时无需通知, 无监听消费) */
  reset(rows: CallLogRow[]): void {
    this.items = rows;
    for (const l of this.listeners) {
      l.onDataReloaded();
    }
  }

  /** 尾部追加一页 (onReachEnd 续拉, 逐条 onDataAdd 增量通知, 保留已渲染行与滚动位置) */
  append(rows: CallLogRow[]): void {
    if (rows.length === 0) return;
    const start = this.items.length;
    this.items = this.items.concat(rows);
    for (const l of this.listeners) {
      for (let i = 0; i < rows.length; i++) {
        l.onDataAdd(start + i);
      }
    }
  }
}

/**
 * 通话记录面板 (31-5, R29 FIX-A6; tdesktop CallsBox 1:1 — 主菜单"通话"入口 → 居中模态列表)
 * - 数据源: TDLib searchCallMessages (聊天历史里的 messageCall, 与 MediaBubble 渲染管线同源,
 *   无需本地持久化; 任务前提"TDLib 无通话历史 API"不成立, td_api.tl:11763 现成)
 * - 行点击 (R30 FIX-W2 二期): 打开对端会话并定位到该条通话消息 — foundMessages 消息体自带
 *   message id, 经 UiStore.openChat(chatId, messageId) 唯一入口 (打开链契约 §4.2), 附带
 *   messageId 写入 jumpMessageId, HistoryPanel 首屏完成后消费定位 (同 EventLogPanel 语义);
 *   行右侧呼叫按钮: 语音回拨 (仅私聊行可用 — 群呼/频道呼行禁用, 见 resolveOne isPrivate 与
 *   CallLogRowView 按钮双态; TGEvent.CallBackOpen → MainWindow 弹 CallScreen, 与历史气泡
 *   回拨同一链路)
 * - 头像 (R30 FIX-W2 二期): 对端头像真图 — 经 AvatarLoader 用户头像链加载 (CallLogAvatar,
 *   ContactsPanel.ContactAvatar 同款; 未就绪 TGAvatar 内建首字母色块兜底)
 * - 分页: foundMessages.next_offset 游标续拉 (onReachEnd, BlockedUsersPanel 同款)
 * - 虚拟化 (R44 A1): List>LazyForEach 只渲染可视区 (原 ForEach 全量构建, 数百条整表挂载);
 *   分页续拉经数据源尾部逐条 onDataAdd 增量追加, 已渲染行与滚动位置保留 (非整表 reload);
 *   行抽为 CallLogRowView @ReusableV2 复用 (契约 §2.1.D), @Local 随 aboutToReuse 手动重置
 * - 未接来电行红色 (tdesktop CallsBox 语义: 呼入未接=红, 拒接=蓝, 呼出取消=灰)
 */
@ComponentV2
@ReusableV2
struct CallLogAvatar {
  /** 对端用户 id (AvatarLoader 用户头像链键控, 兼 TGAvatar 底色种子) */
  @Param userId: number = 0;
  /** 对端显示名 (首字母兜底) */
  @Param name: string = '';
  /** 头像本地路径 (TGAvatar uri; 空=首字母兜底; 行复用时 aboutToReuse 清空重载) */
  @Local avatarUri: string = '';

  /** 异步下载令牌: 每次加载/复用自增, 旧行的在途下载回调作废 (防滚动复用串头像) */
  private loadTick: number = 0;

  /** 头像加载: 缓存命中直接回填; 未命中触发后台下载 (AvatarLoader 内部去重, 弱网退避) */
  private loadAvatar(): void {
    const tick = ++this.loadTick;
    const loader = AvatarLoader.getInstance();
    const cached = loader.getUserAvatarPath(this.userId, this.name);
    if (cached.length > 0) {
      this.avatarUri = cached;
      return;
    }
    // 未命中: 异步 getUser → photo.small → download, 完成后回填 (行重建/滚动重入时
    // 会再触发, 缓存/去重保证不重复 RPC; 复用后旧行回调经 loadTick 校验丢弃)
    loader.ensureUserAvatar(this.userId, this.name).then((path: string): void => {
      if (path.length > 0 && this.loadTick === tick) this.avatarUri = path;
    }).catch((): void => {
      // 下载失败: 保持首字母占位, 下次滚动/复用重试 (AvatarLoader 内部有退避)
    });
  }

  aboutToAppear(): void {
    this.loadAvatar();
  }

  /** @ReusableV2 复用钩子: @Local 不随复用自动重置 (契约 §2.1.D aboutToReuse 全量重置) —
   *  先清空头像防旧行头像残留串行, 再按新行 userId/name 重新加载 (缓存命中 loadAvatar
   *  内同步回填, 首帧占位仅缓存未命中场景) */
  aboutToReuse(): void {
    this.avatarUri = '';
    this.loadAvatar();
  }

  build() {
    TGVAvatar({ name: this.name, uri: this.avatarUri, seed: this.userId, avatarSize: 36 })
  }
}

/**
 * 通话记录行 (@ReusableV2: 契约 §2.1.D — 长列表行组件复用, 滚动只重建可视区;
 *  @Local hovered/suppressClick 由 aboutToReuse 手动清零 (V2 复用不自动重置);
 *  @Param row 由框架在复用前同步新行数据)
 */
@ComponentV2
@ReusableV2
struct CallLogRowView {
  /** 行数据 (key = chatId+messageId 复合键, 稳定不随分页变化) */
  @Param row: CallLogRow = BLANK_ROW;
  /** 行点击 → 打开对端会话并定位到该条通话消息 (父级 openChatAt) */
  @Event onOpen: () => void = () => {};
  /** 行右侧呼叫按钮 → 语音回拨 (父级 callBack) */
  @Event onCallBack: () => void = () => {};
  /** 行 hover 高亮 (行内自持; 复用 aboutToReuse 手动清零 — 契约 §2.1.D) */
  @Local hovered: boolean = false;
  /** 呼叫按钮点击标志: 拦截按钮 onClick 冒泡到行容器 (ClickEvent 无 stopPropagation;
   *  行内自持, 复用 aboutToReuse 手动清零防跨行残留) */
  @Local suppressClick: boolean = false;

  /** @ReusableV2 复用钩子: @Local 不随复用自动重置, 必须手动清零 (契约 §2.1.D /
   *  REFERENCE §6.1#10) — 防旧行 hover 高亮残留到新行、呼叫按钮点击拦截标志
   *  suppressClick 串到新行导致新行首次行点击被误吞 (跳过 onOpen) */
  aboutToReuse(): void {
    this.hovered = false;
    this.suppressClick = false;
  }

  /** 行状态文案 (mapper 判定同源: 拒接→已拒接 / 呼出未接→已取消 / 呼入未接→未接来电 / 正常→通话|视频通话) */
  private statusText(): string {
    if (this.row.isDeclined) return rs('svc_call_declined_plain', '已拒接');
    if (this.row.isOutgoing && this.row.item.isReasonMissed) return rs('svc_call_cancelled', '已取消');
    if (this.row.item.isReasonMissed) return rs('svc_call_missed_plain', '未接来电');
    if (this.row.item.isVideo) return rs('video_call', '视频通话');
    return rs('calls_title', '通话');
  }

  /** 未接红: 呼入且未接通且非拒接 (tdesktop CallsBox 红色行语义; 拒接蓝色行走 pc_accent) */
  private isMissedRed(): boolean {
    return !this.row.isOutgoing && this.row.item.isReasonMissed && !this.row.isDeclined;
  }

  /** 行图标 (贴 TGCallBubble: 未接/拒接 📵, 视频 📹, 语音 📞) */
  private rowIcon(): Resource {
    if (this.row.item.isReasonMissed) return SYM_PHONE_DOWN;
    if (this.row.item.isVideo) return SYM_VIDEO;
    return SYM_PHONE;
  }

  build() {
    Row() {
      CallLogAvatar({ userId: this.row.item.userId, name: this.row.item.userName })
      Column() {
        Text(this.row.item.userName)
          .fontSize(14)
          .fontColor($r('app.color.pc_text'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        Row() {
          SymbolGlyph(this.rowIcon())
            .fontSize(12)
            .fontColor([this.isMissedRed() ? $r('app.color.pc_red') : $r('app.color.pc_accent')])
          Text(this.statusText())
            .fontSize(12)
            .fontColor(this.isMissedRed() ? $r('app.color.pc_red') : $r('app.color.pc_text_hint'))
            .margin({ left: 4 })
          if (this.row.item.duration > 0) {
            Text(' · ' + formatDuration(this.row.item.duration))
              .fontSize(12)
              .fontColor($r('app.color.pc_text_hint'))
              .margin({ left: 4 })
          }
          Text(' · ' + formatDialogTime(this.row.item.date))
            .fontSize(12)
            .fontColor($r('app.color.pc_text_hint'))
            .margin({ left: 4 })
        }
        .margin({ top: 2 })
      }
      .layoutWeight(1)
      .margin({ left: 10 })
      .alignItems(HorizontalAlign.Start)

      // 行右侧呼叫按钮 (tdesktop CallsBox rowRightActionClicked 语义: 语音回拨)
      // 私聊行: 可回拨; 群呼/频道呼行: 禁用 (P1 修复 — 群呼 userId 兜底负 chatId,
      // post 负 peerId 呼叫必失败; 本文件无群通话入口链路, 转群通话入口需
      // OpenGroupCall 事件 + GroupCallController, 超出本面板职责, 按 REFERENCE §3.10
      // 「真实群通话降级提示」语义禁用按钮, 行点击仍可打开群会话定位该条通话消息)
      if (this.row.isPrivate) {
        SymbolGlyph(SYM_PHONE)
          .fontSize(18)
          // SymbolGlyph fontColor 仅接受数组形式 (Text 单值重载不适用)
          .fontColor([$r('app.color.pc_accent')])
          .width(32)
          .height(32)
          .onClick(() => {
            // ClickEvent 无 stopPropagation (API 26 d.ts), 以行内标志拦截按钮冒泡到行容器;
            // 运行时语义: 按钮先记 suppressClick 再 callBack, 行容器 onClick 命中即跳过
            // onOpen 并重置; 面板关闭组件销毁无跨次残留, 行复用时由 aboutToReuse 手动清零
            this.suppressClick = true;
            this.onCallBack();
          })
          .accessibilityText(rs('call_back', '回拨'))
      } else {
        SymbolGlyph(SYM_PHONE)
          .fontSize(18)
          .fontColor([$r('app.color.pc_text_hint')])
          .width(32)
          .height(32)
          .enabled(false)
          .accessibilityText(rs('call_log_group_callback_disabled', '群通话暂不支持回拨'))
      }
    }
    .width('100%')
    .height(56)
    .padding({ left: 16, right: 16 })
    .backgroundColor(this.hovered ? $r('app.color.pc_hover') : Color.Transparent)
    .onHover((h: boolean) => { this.hovered = h; })
    .onClick(() => {
      // 呼叫按钮已处理本行 (冒泡到行容器), 跳过打开会话
      if (this.suppressClick) {
        this.suppressClick = false;
        return;
      }
      this.onOpen();
    })
    .animation({ duration: 120, curve: Curve.EaseOut })
  }
}

@ComponentV2
export struct CallLogPanel {
  @Param onClose: () => void = () => {};
  /** 列表行数 (数据源非响应式, 行数驱动空态/列表分支; 行渲染由 dataSource 驱动) */
  @Local rowCount: number = 0;
  /** LazyForEach 数据源 (R44 A1: 虚拟化只渲染可视区; 分页续拉尾部 onDataAdd 增量追加保滚动位置) */
  private dataSource: CallLogDataSource = new CallLogDataSource();
  @Local loading: boolean = false;
  @Local loadingMore: boolean = false;
  @Local hasMore: boolean = false;
  /** 首页加载失败 (区别于空数据: 失败显示提示文案, 可重开面板重试) */
  @Local failed: boolean = false;

  /** foundMessages.next_offset 续拉游标 (空串=无更多) */
  private nextOffset: string = '';
  /** 组件存活标志 (异步回调后 toast/关闭守卫; ContactsPanel 同款) */
  private alive: boolean = true;

  private static readonly PAGE_SIZE: number = 50;
  private static readonly BATCH: number = 5;

  aboutToAppear(): void {
    this.reload();
  }

  aboutToDisappear(): void {
    this.alive = false;
  }

  private async reload(): Promise<void> {
    this.loading = true;
    this.failed = false;
    this.nextOffset = '';
    this.hasMore = false;
    this.rowCount = 0;
    this.dataSource.reset([]);
    try {
      const res = await this.loadPage('');
      const messages = res['messages'] as Record<string, Object>[] | undefined;
      if (messages === undefined || messages.length === 0) {
        this.rowCount = 0;
        this.dataSource.reset([]);
        this.hasMore = false;
      } else {
        const rows = await this.resolveRows(messages);
        this.rowCount = rows.length;
        this.dataSource.reset(rows);
        this.nextOffset = (res['next_offset'] as string) ?? '';
        // 满页且游标非空视为可能还有更多, 滚动到底部续载
        this.hasMore = this.nextOffset.length > 0;
      }
    } catch (e) {
      this.rowCount = 0;
      this.dataSource.reset([]);
      this.failed = true;
    } finally {
      this.loading = false;
    }
  }

  private async loadMore(): Promise<void> {
    if (this.loading || this.loadingMore || !this.hasMore) return;
    this.loadingMore = true;
    try {
      const res = await this.loadPage(this.nextOffset);
      const messages = res['messages'] as Record<string, Object>[] | undefined;
      if (messages === undefined || messages.length === 0) {
        this.hasMore = false; // 服务端无更多数据: 终止翻页
        return;
      }
      const rows = await this.resolveRows(messages);
      this.rowCount += rows.length;
      this.dataSource.append(rows); // 尾部增量追加 (逐条 onDataAdd), 已渲染行与滚动位置保留
      this.nextOffset = (res['next_offset'] as string) ?? '';
      this.hasMore = this.nextOffset.length > 0;
    } catch (e) {
      // 续载失败: 保留已加载列表, 滚动可再次触发
    } finally {
      this.loadingMore = false;
    }
  }

  private async loadPage(offset: string): Promise<Record<string, Object>> {
    return await TDLibService.getInstance().searchCallMessages(offset, CallLogPanel.PAGE_SIZE, false);
  }

  /** message[] → CallLogRow[] (分批并发解析对端, BlockedUsersPanel.resolveUsers 同款) */
  private async resolveRows(messages: Record<string, Object>[]): Promise<CallLogRow[]> {
    const list: CallLogRow[] = [];
    const B = CallLogPanel.BATCH;
    for (let i = 0; i < messages.length; i += B) {
      const batch: Promise<CallLogRow | null>[] = messages.slice(i, i + B).map(
        async (m: Record<string, Object>): Promise<CallLogRow | null> => this.resolveOne(m));
      const results: (CallLogRow | null)[] = await Promise.all(batch);
      for (const r of results) {
        if (r != null) list.push(r);
      }
    }
    return list;
  }

  /** 单条 message → CallLogRow (messageCall 字段派生 + 对端解析) */
  private async resolveOne(m: Record<string, Object>): Promise<CallLogRow | null> {
    const content = m['content'] as Record<string, Object> | undefined;
    if (content === undefined || content['@type'] !== 'messageCall') return null;
    const chatId = (m['chat_id'] as number) ?? 0;
    // 通话消息可来自群组/频道 (chat_id 恒负, td_api.tl:11954 chat_id 注释), 仅 0 视为
    // 未解析非法行; chatId<=0 会把群呼/频道呼记录整体误滤 (第 5 波 chatId 守卫契约)
    if (chatId === 0) return null;
    const msgId = (m['id'] as number) ?? 0;
    const isOutgoing = (m['is_outgoing'] as boolean) ?? false;
    const date = (m['date'] as number) ?? 0;
    const isVideo = (content['is_video'] as boolean) ?? false;
    const duration = (content['duration'] as number) ?? 0;
    // discard_reason 判定 (tl:5203) — 与 mapper content/Other.ets messageCall 完全同源:
    //   Missed→未接 / Declined→拒接(蓝) / HungUp/Disconnected/UpgradeToGroupCall→正常 /
    //   Empty/缺失→呼入且时长 0 近似未接 (兼容旧 TDLib)
    const dr = content['discard_reason'] as Record<string, Object> | undefined;
    const discardType: string = dr !== undefined ? ((dr['@type'] as string) ?? '') : '';
    let isReasonMissed: boolean = false;
    let isDeclined: boolean = false;
    if (discardType === 'callDiscardReasonMissed') {
      isReasonMissed = true;
    } else if (discardType === 'callDiscardReasonDeclined') {
      isReasonMissed = true;
      isDeclined = true;
    } else if (discardType !== 'callDiscardReasonHungUp'
      && discardType !== 'callDiscardReasonDisconnected'
      && discardType !== 'callDiscardReasonUpgradeToGroupCall') {
      isReasonMissed = !isOutgoing && duration === 0;
    }
    // 对端解析: Dialogs 缓存优先 (startCallBack peerId 同款), 未命中 getChat → chatTypePrivate
    // .user_id → getUser 取名 (getChat 封装见 TDLibService.ets:1733);
    // isPrivate 显式按会话类型判定 (非 userId>0 隐含): 私聊才允许回拨, 群呼/频道呼禁用回拨按钮
    let userId = 0;
    let userName = '';
    let isPrivate = false;
    const dlg = Dialogs.getInstance().getById(chatId);
    if (dlg !== undefined) {
      userId = (dlg.__tdUser !== undefined && dlg.__tdUser !== null) ? dlg.__tdUser.id : chatId;
      userName = dlg.title;
      isPrivate = dlg.__tdUser !== undefined && dlg.__tdUser !== null;
    } else {
      try {
        const chat = await TDLibService.getInstance().getChat(chatId);
        const type = chat['type'] as Record<string, Object> | undefined;
        if (type !== undefined && type['@type'] === 'chatTypePrivate') {
          userId = (type['user_id'] as number) ?? 0;
          isPrivate = true;
        }
        if (userId > 0) {
          const u = await ChatFacade.get().getUser(userId);
          const tg: TGUser = tdUserToTGUser(u);
          userName = (tg.firstName + ' ' + tg.lastName).trim();
        }
      } catch (e) {
        // 弱网解析失败: 名字兜底, 行仍可打开会话定位 (回拨按钮按 isPrivate 门控, 不影响)
      }
      // userId 兜底负 chatId 仅作头像 seed / 打开会话用, 不再参与回拨 (回拨由 isPrivate 门控)
      if (userId <= 0) userId = chatId;
      if (userName.length === 0) userName = rs('user_tgoh', 'TGOH 用户');
    }
    // CallType 派生 (CallType 枚举见 Models.ets:56; 视频变体随 is_video)
    let type: CallType;
    if (isOutgoing) {
      type = isVideo ? CallType.OutgoingVideo : CallType.Outgoing;
    } else if (isReasonMissed) {
      type = isVideo ? CallType.MissedVideo : CallType.Missed;
    } else {
      type = isVideo ? CallType.IncomingVideo : CallType.Incoming;
    }
    const log: TGCallLog = {
      id: msgId, userId: userId, userName: userName, type: type, date: date,
      duration: duration, isVideo: isVideo, isReasonMissed: isReasonMissed, chatId: chatId
    };
    return { item: log, isOutgoing: isOutgoing, isDeclined: isDeclined, isPrivate: isPrivate };
  }

  /** 行点击: 打开对端会话并定位到该条通话消息 (R30 FIX-W2 二期;
   *  searchCallMessages 消息体自带 message id → UiStore.openChat 附带 messageId 写入
   *  jumpMessageId, HistoryPanel 首屏完成后消费定位 (P0 打开链契约 §4.2: 打开会话唯一
   *  入口; 不再经 History.jumpToMessage 的 Dialogs.select + History.open 绕链 — 该同链在
   *  commons/core History.ets:1520-1523 仍保留, 供 HistoryPanel 同会话跳转消费 jumpMessageId);
   *  相比原 createPrivateChat + select: 直接使用消息体 chatId, 省一次 RPC 且群呼行同样可跳) */
  private openChatAt(row: CallLogRow): void {
    // P0 打开链 (契约 §4.2): 唯一入口 UiStore.openChat — generation 自增触发 HistoryPanel
    // 重开, jumpMessageId 首屏完成后跳消息; 面板直接关闭不等待跳转完成 (在途结果由
    // HistoryPanel 代次守卫兜底, 不会串台)
    UiStore.getInstance().openChat(row.item.chatId, row.item.id, 'call-log-row');
    if (this.alive) this.onClose();
  }

  /** 行右侧呼叫按钮: 语音回拨 (TGEvent.CallBackOpen → MainWindow 弹 CallScreen 并发起呼出;
   *  与历史气泡回拨同链路, 先关面板再发事件, 避免模态层与通话覆盖层叠加;
   *  P1 修复: 仅私聊行可达 (UI 按钮已按 isPrivate 门控), 此处双保险 — 群呼行 userId 兜底为
   *  负 chatId, 直发负 peerId 呼叫必失败 (MainWindow.callBackOpenCb 的 peerId>0 守卫会静默
   *  丢弃, 表现为面板关闭无反应) */
  private callBack(row: CallLogRow): void {
    if (!row.isPrivate) return;
    this.onClose();
    const payload: CallBackPayload = {
      peerId: row.item.userId,
      peerName: row.item.userName,
      isVideo: false
    };
    NotificationCenter.getInstance().post(TGEvent.CallBackOpen, payload);
  }

  build() {
    Stack() {
      Column() {
        // 顶栏
        Row() {
          Text(rs('call_log_title', '通话记录'))
            .fontSize(16)
            .fontWeight(FontWeight.Medium)
            .layoutWeight(1)
          Text('✕')
            .fontSize(18)
            .fontColor($r('app.color.pc_text_secondary'))
            .margin({ left: 4 })
            .onClick(() => { this.onClose(); })
            .accessibilityText(rs('close', '关闭'))
        }
        .width('100%')
        .height(52)
        .padding({ left: 16, right: 16 })

        if (this.loading) {
          Column() {
            Text(rs('loading', '加载中…')).fontSize(14).fontColor($r('app.color.pc_text_secondary'))
          }
          .width('100%')
          .layoutWeight(1)
          .justifyContent(FlexAlign.Center)
        } else if (this.rowCount === 0) {
          Column() {
            Text(this.failed ? rs('call_log_load_failed', '通话记录加载失败')
              : rs('call_log_empty', '暂无通话记录'))
              .fontSize(13)
              .fontColor($r('app.color.pc_text_hint'))
          }
          .width('100%')
          .layoutWeight(1)
          .justifyContent(FlexAlign.Center)
        } else {
          List() {
            LazyForEach(this.dataSource, (row: CallLogRow) => {
              ListItem() {
                CallLogRowView({
                  row: row,
                  onOpen: (): void => { this.openChatAt(row); },
                  onCallBack: (): void => { this.callBack(row); }
                })
              }
            // key 稳定唯一: message id 仅 chat 内唯一 (td_api.tl: "Message identifier; unique for
            // the chat to which the message belongs"), searchCallMessages 跨 chat 搜索可返回同 id
            // 不同 chat 的消息 → chatId+id 复合键 (call id = message id, 稳定不随分页变化)
            }, (row: CallLogRow) => String(row.item.chatId) + '_' + String(row.item.id))
            if (this.hasMore) {
              ListItem() {
                Text(this.loadingMore ? rs('loading', '加载中…') : rs('history_load_more', '加载更多'))
                  .fontSize(12)
                  .fontColor($r('app.color.pc_accent'))
                  .width('100%')
                  .textAlign(TextAlign.Center)
                  .padding({ top: 10, bottom: 10 })
                  .onClick(() => { this.loadMore(); })
              }
            }
          }
          .layoutWeight(1)
          // 分隔线缩进对齐文本起点: 16 (行 padding) + 36 (头像 AVATAR_S) + 10 (文本列 margin) = 62
          .divider({ strokeWidth: 0.5, color: $r('app.color.pc_divider'), startMargin: 62, endMargin: 16 })
          .scrollBar(BarState.Auto)
          .onReachEnd(() => { this.loadMore(); })
        }
      }
      .width('92%')
      .constraintSize({ maxWidth: 400 })
      .height('85%')
      .constraintSize({ maxHeight: 560 })
      .backgroundColor($r('app.color.pc_header'))
      .borderRadius(12)
      .shadow({ radius: 32, color: $r('app.color.pc_shadow') })
      .clip(true)
    }
    .width('100%')
    .height('100%')
  }
}

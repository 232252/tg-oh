import { TDLibService } from '@tgoh/core';
import { ChatFacade } from '@tgoh/core';
import { avatarColor } from '@tgoh/uicomponents';
import { formatClock } from '@tgoh/utils';
import { History } from '@tgoh/core';
import { Dialogs } from '@tgoh/core';
import { UiStore } from '@tgoh/core';
import { PCPageShell } from '@tgoh/uicomponents';
import { SYM_SEARCH } from '@tgoh/uicomponents';


/** 最近动作项 (tl:7833 chatEvent) */
interface EventItem {
  id: string;
  date: number;
  actorId: number;
  
  actorChatId: number;
  actorName: string;
  text: string;
  
  messageId: number;
}


/** 一页解析结果 (items 为过滤后列表; rawCount 为过滤前原始条数, 用于分页 noMore 判定) */
interface EventLogPage {
  items: EventItem[];
  rawCount: number;
}


/** 事件类别 chips 定义 (key = chatEventLogFilters 字段名; '' = 全部;
 *  文案经 rs('eventlogf_'+key) 取资源, 资源键 eventlogf_* 齐备 (string.json:3896-3956),
 *  不另存中文字面量, 避免双份文案) */
interface FilterDef {
  key: string;
}


/** 单页条数 */
const PAGE_SIZE: number = 50;

/** 搜索防抖毫秒 */
const SEARCH_DEBOUNCE: number = 300;

/** 最近动作列表数据源 (R38 FIX-10: LazyForEach 只渲染可视区, 事件日志分页可上千条;
 *  reload 整表替换 / loadMore 去重追加均经 update 全量同步 (onDataReloaded), 与 ReactionDataSource 同模式) */
class EventLogDataSource implements IDataSource {
  private items: EventItem[] = [];
  private listeners: DataChangeListener[] = [];

  totalCount(): number {
    return this.items.length;
  }

  getData(index: number): EventItem {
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

  /** 整表同步 (reload 替换 / loadMore 追加共用; onDataReloaded 仅重建可视区行) */
  update(items: EventItem[]): void {
    this.items = items;
    for (const l of this.listeners) {
      l.onDataReloaded();
    }
  }
}

/** 最近动作行 (R38 FIX-10: LazyForEach 行组件 — hover 高亮自持 (行级 @Local, 原父级 hoveredId 互斥语义等价),
 *  动作经回调上抛; 原 ForEach 行原样提取, 视觉/交互零变化; C7: 补 @ReusableV2 (事件日志可超 50 条,
 *  契约 §2.1.D), aboutToReuse 全量重置 @Local) */
@ComponentV2
@ReusableV2
struct EventLogRow {
  @Param item: EventItem = { id: '', date: 0, actorId: 0, actorChatId: 0, actorName: '', text: '', messageId: 0 };
  @Param onOpen: () => void = () => {};
  @Param onActor: () => void = () => {};
  @Local hovered: boolean = false;

  /** @ReusableV2 复用钩子: @Local 不随复用自动重置 (契约 §2.1.D / REFERENCE §6.1#10) —
   *  防旧行 hover 高亮残留到新行 */
  aboutToReuse(): void {
    this.hovered = false;
  }

  build() {
    Row() {
      if (this.item.actorId > 0 || this.item.actorChatId !== 0) {
        // @ReusableV2 行内不嵌 @ReusableV2 子组件 (TGAvatar 复用层限制, MessageRow 同款先例),
        // 用行内首字母头像
        Text(this.item.actorName.length > 0 ? this.item.actorName.substring(0, 1) : '?')
          .fontSize(12)
          .fontColor(Color.White)
          .width(28)
          .height(28)
          .textAlign(TextAlign.Center)
          .borderRadius(14)
          .backgroundColor(avatarColor(this.item.actorId > 0 ? this.item.actorId : this.item.actorChatId))
          .margin({ right: 8 })
      }
      Column() {
        if (this.item.actorChatId !== 0 && this.item.actorName.length > 0) {
          // PC_40: 频道/群操作者名做成链接 (点击进入该会话), 动作文案保持原色; 行内其余区域点击仍跳关联消息
          Text() {
            Span(this.item.actorName)
              .fontColor($r('app.color.pc_accent'))
              .decoration({ type: TextDecorationType.Underline })
              .onClick(() => { this.onActor(); })
            Span(this.item.text.length > 0 ? ' ' + this.item.text : '')
          }
          .fontSize(13)
          .fontColor($r('app.color.pc_text'))
          .maxLines(2)
        } else {
          Text(this.item.actorName.length > 0 ? this.item.actorName + ' ' + this.item.text : this.item.text)
            .fontSize(13)
            .fontColor($r('app.color.pc_text'))
            .maxLines(2)
        }
        Text(formatClock(this.item.date))
          .fontSize(10)
          .fontColor($r('app.color.pc_text_hint'))
          .margin({ top: 2 })
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)
    }
    .width('100%')
    .padding({ left: 16, right: 16, top: 8, bottom: 8 })
    .backgroundColor(this.hovered ? $r('app.color.pc_hover') : Color.Transparent)
    .onHover((h: boolean) => { this.hovered = h; })
    .onClick(() => { this.onOpen(); })
    .animation({ duration: 120, curve: Curve.EaseOut })
  }
}


const FILTER_DEFS: FilterDef[] = [
  { key: '' },
  { key: 'message_edits' },
  { key: 'message_deletions' },
  { key: 'message_pins' },
  { key: 'member_joins' },
  { key: 'member_leaves' },
  { key: 'member_invites' },
  { key: 'member_promotions' },
  { key: 'member_restrictions' },
  { key: 'member_tag_changes' },
  { key: 'info_changes' },
  { key: 'setting_changes' },
  { key: 'invite_link_changes' },
  { key: 'video_chat_changes' },
  { key: 'forum_changes' },
  { key: 'subscription_extensions' },
];


 /**
 * 最近动作日志面板 (H11, tdesktop 管理员"最近操作")
 * getChatEventLog → chatEvents.events[] → chatEvent.action (ChatEventAction 各子类型)
 * 分页增量加载 / 类别过滤 / 搜索 / 点击跳原消息 / 操作者头像
 */
@ComponentV2
export struct EventLogPanel {
  /** i18n: 按资源名取文案 (entry 资源库 base 中文/en_US 英文; 缺失回退中文字面量,
   *  动态占位经 %1$d/%1$s 由资源系统替换, 与 SettingsPanel.rs 同款) */
  private rs(key: string, fallback: string, ...args: Array<string | number>): string {
    try {
      const host = this.getUIContext().getHostContext();
      if (host) {
        return host.resourceManager.getStringByNameSync(key, ...args);
      }
    } catch (e) {
      // 资源缺失回退中文字面量
    }
    return fallback;
  }
  @Param chatId: number = 0;
  @Param onClose: () => void = () => {};
  @Local events: EventItem[] = [];
  @Local loading: boolean = false;
  @Local loadingMore: boolean = false;
  @Local noMore: boolean = false;
  
  @Local failed: boolean = false;
  @Local filterKey: string = '';
  @Local query: string = '';
  private searchTimer: number = -1;
  private reloadSeq: number = 0;
  /** 事件列表 LazyForEach 数据源 (与 @State events 双写同步: events 驱动空态/分页逻辑, ds 驱动行渲染) */
  private eventDs: EventLogDataSource = new EventLogDataSource();

  aboutToAppear(): void {
    this.reload();
  }

  aboutToDisappear(): void {
    if (this.searchTimer >= 0) {
      clearTimeout(this.searchTimer);
      this.searchTimer = -1;
    }
  }

  
  private async reload(): Promise<void> {
    const seq = ++this.reloadSeq;
    this.loading = true;
    this.loadingMore = false;
    this.noMore = false;
    this.failed = false;
    try {
      const res = await TDLibService.getInstance().getChatEventLog(
        this.chatId, PAGE_SIZE, '0', this.query, this.buildFilters());
      if (seq !== this.reloadSeq) return;
      const page = await this.parseEvents(res);
      this.events = page.items;
      this.eventDs.update(this.events);
      // noMore 用过滤前原始条数判定, 避免未知 action 被滤掉后提前终止分页
      if (page.rawCount < PAGE_SIZE) {
        this.noMore = true;
      }
    } catch (e) {
      if (seq !== this.reloadSeq) return;
      this.events = [];
      this.eventDs.update(this.events);
      this.failed = true;
    } finally {
      if (seq === this.reloadSeq) {
        this.loading = false;
      }
    }
  }

  
  private async loadMore(): Promise<void> {
    if (this.loading || this.loadingMore || this.noMore || this.events.length === 0) {
      return;
    }
    const seq = this.reloadSeq;
    const from = this.events[this.events.length - 1].id;
    this.loadingMore = true;
    try {
      const res = await TDLibService.getInstance().getChatEventLog(
        this.chatId, PAGE_SIZE, from, this.query, this.buildFilters());
      if (seq !== this.reloadSeq) return; // reload 已重置列表, 丢弃过期分页
      const more = await this.parseEvents(res);
      if (more.rawCount === 0) {
        this.noMore = true;
      } else {
        // 去重: from_event_id 边界可能带回已见条目
        const known: Set<string> = new Set<string>(this.events.map((e: EventItem): string => e.id));
        const fresh: EventItem[] = more.items.filter((e: EventItem): boolean => !known.has(e.id));
        this.events = this.events.concat(fresh);
        this.eventDs.update(this.events);
        if (more.rawCount < PAGE_SIZE) {
          this.noMore = true;
        }
      }
    } catch (e) {
      if (seq !== this.reloadSeq) return;
      this.getUIContext().getPromptAction().showToast({ message: this.rs('eventlog_load_more_failed', '加载更多失败') });
    } finally {
      if (seq === this.reloadSeq) {
        this.loadingMore = false;
      }
    }
  }

  
  private async parseEvents(res: Record<string, Object>): Promise<EventLogPage> {
    const raw = res['events'] as Record<string, Object>[] | undefined;
    const list: EventItem[] = [];
    if (raw) {
      const BATCH = 5;
      for (let i = 0; i < raw.length; i += BATCH) {
        const batch = raw.slice(i, i + BATCH);
        const results = await Promise.all(batch.map(async (e: Record<string, Object>): Promise<EventItem> => {
          const actor = e['member_id'] as Record<string, Object> | undefined;
          const actorType: string = actor ? String(actor['@type'] ?? '') : '';
          const actorId = actor && actorType === 'messageSenderUser' ? (actor['user_id'] as number) : 0;
          // messageSenderChat 存 chat_id: 群/频道为负 dialog-id (TDLibMappers:1421), 0 表示无
          const actorChatId: number = actor && actorType === 'messageSenderChat' ? Number(actor['chat_id'] ?? 0) : 0;
          let actorName: string = '';
          if (actorId > 0) {
            try {
              const u = await ChatFacade.get().getUser(actorId);
              actorName = String((u['first_name'] ?? '') + ' ' + (u['last_name'] ?? '')).trim();
            } catch (e2) {
              actorName = '';
            }
          } else if (actorChatId !== 0) {
            // 用 getChat 解析频道/群标题 (失败或空回退"频道"); 注意 chat_id 为负, chatId > 0 守卫会恒假
            try {
              const c = await TDLibService.getInstance().getChat(actorChatId);
              actorName = String((c['title'] as string) ?? '').trim();
            } catch (e2) {
              actorName = '';
            }
            if (actorName.length === 0) {
              actorName = this.rs('infoact_channel', '频道');
            }
          }
          const action = e['action'] as Record<string, Object> | undefined;
          const at: string = action ? String(action['@type'] ?? '') : '';
          const text: string = this.actionText(at, action);
          // 未知 action 保留为「未知操作」行: 既可见又计入条数, 避免整页未知时误判为空
          const display: string = text.length > 0 ? text : this.rs('eventlog_unknown_action', '未知操作');
          return {
            id: String(e['id'] ?? ''),
            date: Number(e['date'] ?? 0),
            actorId: actorId,
            actorChatId: actorChatId,
            actorName: actorName,
            text: display,
            messageId: this.actionMessageId(at, action),
          };
        }));
        for (const r of results) {
          list.push(r);
        }
      }
    }
    return { items: list, rawCount: raw ? raw.length : 0 };
  }

  
  private buildFilters(): Record<string, Object> | undefined {
    if (this.filterKey.length === 0) {
      return undefined;
    }
    const f: Record<string, Object> = { '@type': 'chatEventLogFilters' };
    for (const d of FILTER_DEFS) {
      if (d.key.length > 0) {
        f[d.key] = d.key === this.filterKey;
      }
    }
    return f;
  }

  private selectFilter(key: string): void {
    if (this.filterKey === key) return;
    // 取消未触发的搜索防抖, 避免切 chip 后旧 query 的防抖回调再用新 query 重复重载
    if (this.searchTimer >= 0) {
      clearTimeout(this.searchTimer);
      this.searchTimer = -1;
    }
    this.filterKey = key;
    this.reload();
  }

  
  private onSearch(v: string): void {
    if (this.searchTimer >= 0) {
      clearTimeout(this.searchTimer);
      this.searchTimer = -1;
    }
    if (v.trim().length === 0) {
      if (this.query.length > 0) {
        this.query = '';
        this.reload();
      }
      return;
    }
    this.searchTimer = setTimeout(() => {
      this.searchTimer = -1;
      this.query = v.trim();
      this.reload();
    }, SEARCH_DEBOUNCE) as number;
  }

  
  private openMessage(ev: EventItem): void {
    if (ev.messageId <= 0) return;
    if (History.getInstance().getDialogId() === this.chatId) {
      History.getInstance().jumpToMessage(ev.messageId);
      this.onClose();
    } else {
      // 面板属于另一会话: P0 打开链 (契约 REFACTOR §4.2) — UiStore.openChat 唯一入口
      // (附带 messageId → HistoryPanel 首屏完成后消费 jumpMessageId 跳消息), 再 open 作串行
      // 等待链 (同 ChatSearchPanel.jumpTo/SearchOverlay.selectMsg 范式; 双跳转幂等,
      // open 在途去重与 HistoryPanel 共享首屏加载); 先 select 会让联动 open 与这里在途去重
      // 短路, then 里跳转丢失 → select 仅作列表高亮, 放 open 完成后
      // F16: open 在途期间用户可能已切走 → 陈旧 select 会覆盖新选中, then 内先校验
      // 当前选中仍为发起会话 (点击时的选中) 才执行跳转
      UiStore.getInstance().openChat(this.chatId, ev.messageId, 'EventLogPanel.openMessage');
      const fromSel = Dialogs.getInstance().getSelected();
      const fromChatId: number = fromSel !== undefined ? fromSel.id : 0;
      History.getInstance().open(this.chatId).then(() => {
        // 竞态保护: 在途期间已切走则丢弃陈旧跳转 (防覆盖新选中)
        const curSel = Dialogs.getInstance().getSelected();
        if (curSel === undefined || curSel.id !== fromChatId) return;
        History.getInstance().jumpToMessage(ev.messageId);
        Dialogs.getInstance().select(this.chatId);
        this.onClose();
      }).catch(() => {
        // 打开失败: 关面板并提示, 避免停留在旧会话日志上无反馈
        this.getUIContext().getPromptAction().showToast({ message: this.rs('jump_failed', '跳转失败') });
        this.onClose();
      });
    }
  }

  
  private openActorChat(ev: EventItem): void {
    if (ev.actorChatId === 0) return;
    // P0 打开链 (契约 REFACTOR §4.2): UiStore.openChat 唯一入口, open 作串行等待链;
    // select 仅作列表高亮 (同 openMessage 范式)
    UiStore.getInstance().openChat(ev.actorChatId, undefined, 'EventLogPanel.openActorChat');
    History.getInstance().open(ev.actorChatId).then(() => {
      Dialogs.getInstance().select(ev.actorChatId);
      this.onClose();
    }).catch(() => {
      // 打开失败: 关面板并提示, 避免停留在旧会话日志上无反馈 (同 openMessage 失败语义)
      this.getUIContext().getPromptAction().showToast({ message: this.rs('jump_failed', '跳转失败') });
      this.onClose();
    });
  }

  
  private actionMessageId(at: string, action: Record<string, Object> | undefined): number {
    if (!action) return 0;
    const mid = (m: Object | undefined): number => {
      if (m === undefined) return 0;
      const id = (m as Record<string, Object>)['id'];
      return id !== undefined ? Number(id) : 0;
    };
    switch (at) {
      case 'chatEventMessageEdited': {
        const n = mid(action['new_message']);
        return n > 0 ? n : mid(action['old_message']);
      }
      case 'chatEventMessageDeleted':
      case 'chatEventMessagePinned':
      case 'chatEventMessageUnpinned':
      case 'chatEventPollStopped':
        return mid(action['message']);
      default:
        return 0;
    }
  }

  
  private actionText(at: string, action: Record<string, Object> | undefined): string {
    const arg = (k: string): string => {
      const v = action ? action[k] : undefined;
      return v !== undefined ? String(v) : '';
    };
    switch (at) {
      case 'chatEventMessageEdited':
        return this.rs('eventlog_msg_edited', '编辑了一条消息');
      case 'chatEventMessageDeleted':
        return this.rs('eventlog_msg_deleted', '删除了一条消息');
      case 'chatEventMessagePinned':
        return this.rs('eventlog_msg_pinned', '置顶了一条消息');
      case 'chatEventMessageUnpinned':
        return this.rs('eventlog_msg_unpinned', '取消置顶了一条消息');
      case 'chatEventPollStopped':
        return this.rs('eventlog_poll_ended', '结束了投票');
      case 'chatEventMemberJoined':
        return this.rs('join_group', '加入群组');
      case 'chatEventMemberJoinedByInviteLink':
        return this.rs('eventlog_joined_invite', '通过邀请链接加入');
      case 'chatEventMemberJoinedByRequest':
        return this.rs('eventlog_joined_request', '通过申请加入');
      case 'chatEventMemberInvited':
        return this.rs('eventlog_member_invited', '邀请了一位成员');
      case 'chatEventMemberLeft':
        return this.rs('eventlog_member_left', '离开群组');
      case 'chatEventMemberPromoted':
        return this.rs('eventlog_member_promoted', '设置为管理员');
      case 'chatEventMemberRestricted':
        return this.rs('eventlog_member_restricted', '限制了成员权限');
      case 'chatEventMemberTagChanged': {
        const tag = arg('new_tag');
        return tag.length > 0 ? this.rs('eventlog_member_tag_tpl', '修改了成员标签为「') + tag + this.rs('quote_close', '」') : this.rs('eventlog_member_tag', '修改了成员标签');
      }
      case 'chatEventMemberSubscriptionExtended':
        return this.rs('eventlog_member_subscription', '续期了成员订阅');
      case 'chatEventAvailableReactionsChanged':
        return this.rs('eventlog_reactions_changed', '修改了可用表情回应');
      case 'chatEventBackgroundChanged':
        return this.rs('eventlog_wallpaper_changed', '更换了聊天背景');
      case 'chatEventDescriptionChanged':
        return this.rs('eventlog_desc_changed', '修改了群简介');
      case 'chatEventEmojiStatusChanged':
        return this.rs('eventlog_emoji_status', '修改了表情状态');
      case 'chatEventLinkedChatChanged':
        return this.rs('eventlog_linked_channel', '修改了关联频道');
      case 'chatEventLocationChanged':
        return this.rs('eventlog_location_changed', '修改了群定位');
      case 'chatEventMessageAutoDeleteTimeChanged':
        return this.rs('eventlog_autodelete_changed', '修改了自动删除时间');
      case 'chatEventPermissionsChanged':
        return this.rs('eventlog_permissions_changed', '修改了群权限');
      case 'chatEventPhotoChanged':
        return this.rs('eventlog_avatar_changed', '更换了群头像');
      case 'chatEventSlowModeDelayChanged':
        return this.rs('eventlog_slowmode_changed', '修改了慢速模式');
      case 'chatEventStickerSetChanged':
        return this.rs('eventlog_sticker_set_changed', '更换了群贴纸');
      case 'chatEventCustomEmojiStickerSetChanged':
        return this.rs('eventlog_custom_emoji_changed', '更换了自定义表情贴纸');
      case 'chatEventTitleChanged':
        return this.rs('eventlog_title_change_tpl', '修改群名为「') + arg('new_title') + this.rs('quote_close', '」');
      case 'chatEventUsernameChanged':
        return this.rs('eventlog_link_changed', '修改了群链接');
      case 'chatEventActiveUsernamesChanged':
        return this.rs('eventlog_links_changed', '修改了群链接列表');
      case 'chatEventAccentColorChanged':
        return this.rs('eventlog_theme_changed', '修改了主题色');
      case 'chatEventProfileAccentColorChanged':
        return this.rs('eventlog_profile_theme', '修改了个人页主题色');
      case 'chatEventHasProtectedContentToggled':
        return this.rs('eventlog_protection_toggled', '切换了内容保护');
      case 'chatEventInvitesToggled':
        return this.rs('eventlog_invite_perms', '修改了邀请权限');
      case 'chatEventIsAllHistoryAvailableToggled':
        return this.rs('eventlog_history_visibility', '修改了新成员可见历史记录');
      case 'chatEventHasAggressiveAntiSpamEnabledToggled':
        return this.rs('eventlog_antispam_toggled', '切换了反垃圾消息');
      case 'chatEventSignMessagesToggled':
        return this.rs('eventlog_signature_toggled', '切换了消息签名');
      case 'chatEventShowMessageSenderToggled':
        return this.rs('eventlog_sender_toggled', '切换了发送者显示');
      case 'chatEventAutomaticTranslationToggled':
        return this.rs('eventlog_translate_toggled', '切换了自动翻译');
      case 'chatEventInviteLinkEdited':
        return this.rs('eventlog_invite_edited', '编辑了邀请链接');
      case 'chatEventInviteLinkRevoked':
        return this.rs('eventlog_invite_revoked', '撤销了邀请链接');
      case 'chatEventInviteLinkDeleted':
        return this.rs('eventlog_invite_deleted', '删除了邀请链接');
      case 'chatEventVideoChatCreated':
        return this.rs('eventlog_call_started', '发起了群组通话');
      case 'chatEventVideoChatEnded':
        return this.rs('eventlog_call_ended', '结束了群组通话');
      case 'chatEventVideoChatMuteNewParticipantsToggled':
        return this.rs('eventlog_call_mute_new', '切换了通话新成员静音');
      case 'chatEventVideoChatParticipantIsMutedToggled':
        return this.rs('eventlog_call_mute_all', '切换了通话参与者静音');
      case 'chatEventVideoChatParticipantVolumeLevelChanged':
        return this.rs('eventlog_call_volume', '调整了通话参与者音量');
      case 'chatEventIsForumToggled':
        return this.rs('eventlog_topics_toggled', '切换了话题模式');
      case 'chatEventForumTopicCreated':
        return this.rs('eventlog_topic_created', '创建了话题');
      case 'chatEventForumTopicEdited':
        return this.rs('eventlog_topic_edited', '编辑了话题');
      case 'chatEventForumTopicToggleIsClosed':
        return this.rs('eventlog_topic_closed', '开闭了话题');
      case 'chatEventForumTopicToggleIsHidden':
        return this.rs('eventlog_topic_hidden', '切换了话题隐藏');
      case 'chatEventForumTopicDeleted':
        return this.rs('eventlog_topic_deleted', '删除了话题');
      case 'chatEventForumTopicPinned':
        return this.rs('eventlog_topic_pinned', '置顶了话题');
      default:
        return '';
    }
  }

  build() {
    PCPageShell({
      mode: 'back',
      title: this.rs('eventlog_title', '最近动作'),
      onBack: () => { this.onClose(); },
      contentContainer: 'plain',
      contentBg: $r('app.color.pc_header')
    }) {
      Column() {
        // 搜索框 (query 参数, 防抖 300ms; 原顶栏下, 迁移后位于内容区顶部)
        Row() {
          SymbolGlyph(SYM_SEARCH)
            .fontSize(12)
            .fontColor([$r('app.color.pc_text_hint')])
            .margin({ right: 6 })
          TextInput({ placeholder: this.rs('eventlog_search_hint', '搜索事件或操作者…') })
            .fontSize(13)
            .height(28)
            .layoutWeight(1)
            .backgroundColor(Color.Transparent)
            .onChange((v: string) => { this.onSearch(v); })
        }
        .width('100%')
        .height(32)
        .padding({ left: 10, right: 10 })
        .backgroundColor($r('app.color.pc_hover'))
        .borderRadius(14)
        .margin({ left: 12, right: 12, top: 6, bottom: 2 })

        // 类别 chips (单选, 切换后重载)
        Scroll() {
          Row() {
            ForEach(FILTER_DEFS, (d: FilterDef) => {
              Text(this.rs('eventlogf_' + (d.key.length > 0 ? d.key : 'all'), ''))
                .fontSize(12)
                .fontColor(this.filterKey === d.key ? Color.White : $r('app.color.pc_text_secondary'))
                .backgroundColor(this.filterKey === d.key ? $r('app.color.pc_accent') : $r('app.color.pc_hover'))
                .padding({ left: 12, right: 12, top: 4, bottom: 4 })
                .borderRadius(11)
                .margin({ right: 8 })
                .onClick(() => { this.selectFilter(d.key); })
            }, (d: FilterDef) => d.key)
          }
          .height(40)
          .padding({ left: 12, right: 12 })
          .alignItems(VerticalAlign.Center)
        }
        .width('100%')
        .height(40)
        .scrollable(ScrollDirection.Horizontal)
        .scrollBar(BarState.Off)

        if (this.loading) {
          Column() {
            Text(this.rs('loading', '加载中…')).fontSize(13).fontColor($r('app.color.pc_text_hint'))
          }
          .width('100%')
          .layoutWeight(1)
          .justifyContent(FlexAlign.Center)
        } else if (this.failed) {
          Column() {
            Text(this.rs('load_fail', '加载失败')).fontSize(13).fontColor($r('app.color.pc_text_hint'))
            Text(this.rs('export_retry', '重试'))
              .fontSize(13)
              .fontColor($r('app.color.pc_accent'))
              .margin({ top: 8 })
              .onClick(() => { this.reload(); })
          }
          .width('100%')
          .layoutWeight(1)
          .justifyContent(FlexAlign.Center)
        } else if (this.events.length === 0) {
          Column() {
            Text(this.rs('eventlog_none', '暂无操作记录')).fontSize(13).fontColor($r('app.color.pc_text_hint'))
          }
          .width('100%')
          .layoutWeight(1)
          .justifyContent(FlexAlign.Center)
        } else {
          List() {
            LazyForEach(this.eventDs, (ev: EventItem) => {
              ListItem() {
                EventLogRow({
                  item: ev,
                  onOpen: () => { this.openMessage(ev); },
                  onActor: () => { this.openActorChat(ev); }
                })
              }
            }, (ev: EventItem) => ev.id)
            if (this.loadingMore) {
              ListItem() {
                Text(this.rs('loading', '加载中…'))
                  .fontSize(12)
                  .fontColor($r('app.color.pc_text_hint'))
                  .width('100%')
                  .textAlign(TextAlign.Center)
                  .padding(10)
              }
            }
          }
          .layoutWeight(1)
          .divider({ strokeWidth: 0.5, color: $r('app.color.pc_divider') })
          .onReachEnd(() => { this.loadMore(); })
        }
      }
      .width('100%')
      .height('100%')
    }
  }
}
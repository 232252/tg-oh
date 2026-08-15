import { TDLibService, rs } from '@tgoh/core';
import { History } from '@tgoh/core';
import { SavedMessagesTopic, SavedMessagesTopicType } from '@tgoh/core';
import { SavedSearchBridge } from '@tgoh/history';
import { promptAction } from '@kit.ArkUI';
import { PCPageShell } from '@tgoh/uicomponents';
import { SYM_BOOKMARK, SYM_PIN, SYM_MESSAGE, SYM_PERSON, SYM_MUSIC_NOTE } from '@tgoh/uicomponents';

/**
 * 已保存消息子区 (Saved Messages topics) 列表面板 (FIX-24b, R13; tdesktop Section::SavedSublists 简化版)
 * - 数据源: History 数据层缓存 (R52 F045): loadSavedMessagesTopics (tl:11641) 仅返回 ok 无列表载荷,
 *   列表由 updateSavedMessagesTopic (tl:36927) 回灌到 History.savedTopics, 面板读
 *   History.getSavedTopics() (与数据层注释「24b 子区列表页消费」契约一致), 不再解析 TDLib 响应
 * - 三类子区 (PC 语义简化): My Notes「我的笔记」/ Author Hidden「隐藏作者」/ Saved From Chat「来自某会话」(含 chat 标题解析)
 * - 点击行 → 切子区 (History 数据层按 topic_id 过滤, 契约见 switchTopic; 0=全部已保存)
 * - 行操作: 置顶 (toggleSavedMessagesTopicIsPinned, td_api.h:63256) / 已读 (viewMessages, td_api.h:64012) /
 *   删除 (deleteSavedMessagesTopicHistory, td_api.h:45400, 确认弹窗)
 * - updateSavedMessagesTopic / updateSavedMessagesTopicCount (td_api.h:36927/36944) → 面板可见期增量刷新
 * - 标题本地化: $r('app.string.saved_messages') (24-1; TDLib self user firstName 恒为英文, 不用)
 * - 24-3b 搜索统一入口: 顶部搜索框 → SavedSearchBridge → HistoryPanel 'savedsearch' 浮层
 *   (与收藏夹内搜索栏同链路, 范围按当前子区过滤)
 * - 24-3b Saved Music 占位行: 列表末项, 点击弹 Premium 引导文案 (tdesktop data_saved_music
 *   音乐标签页为 Premium 专属, 完整功能待后续版本接线)
 * 入口: 收藏夹会话顶栏子区按钮 (MainWindow.onOpenSavedTopics → modalPage='savedTopics')
 */

/** 子区行本地模型 (UI 自用; 由数据层 SavedMessagesTopic (Models.ets:833) 映射而来, R52 F045) */
interface SavedTopicItem {
  /** 子区 id (savedMessagesTopic.id, td_api.h:29244) */
  id: number;
  /** 子区类型: 'myNotes' | 'authorHidden' | 'savedFromChat' (savedMessagesTopic.type 变体) */
  kind: string;
  /** savedFromChat 子区来源会话 id (savedMessagesTopicTypeSavedFromChat.chat_id, td_api.h:29298) */
  chatId: number;
  /** 来源会话标题 (getChat 异步解析, 失败为空) */
  chatTitle: string;
  /** 置顶标记 (savedMessagesTopic.is_pinned) */
  isPinned: boolean;
  /** 最后一条消息 id (已读上报用; 0=无消息) */
  lastMessageId: number;
  /** 最后消息文本预览 (messageText 提取, 非文本消息为空串) */
  lastText: string;
  /** 草稿文本 (draftMessage.text) */
  draftText: string;
}

/** 已保存子区 LazyForEach 数据源 (R44 A2: ForEach → LazyForEach 渲染面虚拟化;
 *  数据面 loadSavedMessagesTopics limit 100 一次全量, 整表替换驱动) */
class SavedTopicDataSource implements IDataSource {
  private items: SavedTopicItem[] = [];
  private listeners: DataChangeListener[] = [];

  totalCount(): number {
    return this.items.length;
  }

  getData(index: number): SavedTopicItem {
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

  /** 整表替换 (重拉 / 标题异步解析回填) */
  update(items: SavedTopicItem[]): void {
    this.items = items;
    for (const l of this.listeners) {
      l.onDataReloaded();
    }
  }
}

@ComponentV2
export struct SavedTopicsPanel {
  /** 关闭面板 (MainWindow modalPage='' 回调) */
  @Param onClose: () => void = () => {};
  @Local topics: SavedTopicItem[] = [];
  /** 子区列表 LazyForEach 数据源 (R44 A2: 与 @State topics 同源镜像, update 驱动) */
  private ds: SavedTopicDataSource = new SavedTopicDataSource();
  @Local loading: boolean = false;
  @Local failed: boolean = false;
  /** 行 hover id (高亮; -1=无, -2=全部已保存行, -3=Saved Music 占位行, 其余=子区 id) */
  @Local hoveredId: number = -1;
  /** 操作进行中 (置顶/已读/删除, 防连点) */
  @Local busy: boolean = false;
  /** 24-3b: 子区条搜索框输入 (统一入口: 提交 → SavedSearchBridge 交给 HistoryPanel
   *  打开 'savedsearch' 浮层, 范围默认按当前子区过滤 — 与收藏夹内搜索栏同链路) */
  @Local searchQuery: string = '';
  /** reload 代数守卫 (防过期响应覆盖新列表) */
  private topicsSeq: number = 0;
  /** 收藏夹会话 id (viewMessages 用; 面板由收藏夹顶栏进入, History.getDialogId() 即该会话) */
  private savedChatId: number = 0;
  /** TDLib update 监听 (updateSavedMessagesTopic → 可见期增量刷新) */
  private updateCb: (update: Record<string, Object>) => void = () => {};

  aboutToAppear(): void {
    // 订阅 updateSavedMessagesTopic / updateSavedMessagesTopicCount (td_api.h:36927/36944):
    // 子区变更 (加载完成下发/转发后新增/置顶变更) → 重拉列表; 销毁时移除
    this.updateCb = (update: Record<string, Object>): void => {
      const t = update['@type'];
      if (t === 'updateSavedMessagesTopic' || t === 'updateSavedMessagesTopicCount') {
        this.reload();
      }
    };
    TDLibService.getInstance().onUpdate(this.updateCb);
    this.savedChatId = History.getInstance().getDialogId();
    this.reload();
    // 数据保鲜: 会话打开时 History 已拉取过一次; 面板重开补拉一次 (loadSavedMessagesTopics 幂等,
    // tl:11641), 结果经 updateSavedMessagesTopic 回灌 History → updateCb → reload, 防缓存陈旧
    TDLibService.getInstance().loadSavedMessagesTopics(100).catch(() => {});
  }

  aboutToDisappear(): void {
    TDLibService.getInstance().removeUpdateListener(this.updateCb);
  }

  private async reload(): Promise<void> {
    const seq = ++this.topicsSeq;
    this.loading = true;
    try {
      // 子区列表读 History 数据层缓存 (R52 F045): loadSavedMessagesTopics (tl:11641) 仅返回 ok,
      // 列表由 updateSavedMessagesTopic (tl:36927) 回灌 History.savedTopics (upsertSavedTopic);
      // 面板不再直连 TDLib 解析 (旧 parseTopics(res['topics']) 恒空 — 功能失效根因)
      const parsed = this.mapTopics(History.getInstance().getSavedTopics());
      if (seq !== this.topicsSeq) return;
      this.topics = parsed;
      this.ds.update(parsed); // R44 A2: 整表替换进 LazyForEach 数据源
      this.failed = false;
      // savedFromChat 子区的来源会话标题异步解析 (getChat; 失败保持空串不阻塞列表)
      this.resolveChatTitles();
    } catch (e) {
      if (seq !== this.topicsSeq) return;
      // 加载失败: 保留旧列表, 不置空伪装"暂无子区" (同 ForumTopicsPanel)
      this.failed = true;
    } finally {
      if (seq === this.topicsSeq) {
        this.loading = false;
      }
    }
  }

  /** 映射 History 数据层缓存 → 面板本地行模型 (SavedMessagesTopic, Models.ets:833;
   *  类型三态 tl:29264/29278/29292; lastText 数据层已含媒体占位标签, draftText 数据层未维护
   *  恒空串 — 行预览退化为最近消息文本) */
  private mapTopics(list: SavedMessagesTopic[]): SavedTopicItem[] {
    const items: SavedTopicItem[] = [];
    for (const st of list) {
      let kind = 'savedFromChat';
      if (st.type === SavedMessagesTopicType.MyNotes) {
        kind = 'myNotes';
      } else if (st.type === SavedMessagesTopicType.AuthorHidden) {
        kind = 'authorHidden';
      }
      const chatId = st.type === SavedMessagesTopicType.SavedFromChat ? st.sourceChatId : 0;
      items.push({
        id: st.topicId,
        kind: kind,
        chatId: chatId,
        chatTitle: '',
        isPinned: st.isPinned,
        lastMessageId: st.lastMessageId,
        lastText: st.lastMessageText,
        draftText: '',
      });
    }
    return items;
  }

  /** savedFromChat 子区来源会话标题解析 (getChat, td_api.h:11456; 批量并发, 失败保留空串) */
  private resolveChatTitles(): void {
    const needs: SavedTopicItem[] = [];
    for (const t of this.topics) {
      if (t.kind === 'savedFromChat' && t.chatId !== 0) needs.push(t);
    }
    if (needs.length === 0) return;
    const titles: Map<number, string> = new Map<number, string>();
    // Promise.all 批量解析 (子区数量少, 并发无压力)
    Promise.all(needs.map(async (it: SavedTopicItem): Promise<void> => {
      try {
        // 复用 core 类型封装 (TDLibService.ets:1850), 替代裸 send (R52 F045)
        const c = await TDLibService.getInstance().getChat(it.chatId);
        titles.set(it.chatId, String((c['title'] as string) ?? ''));
      } catch (e) {
        // 解析失败: 保持空标题, 行内显示类型兜底文案
      }
    })).then(() => {
      // @State 数组元素属性修改不触发刷新: 重建数组整体赋值
      const fresh: SavedTopicItem[] = [];
      for (const t of this.topics) {
        if (t.chatId !== 0 && titles.has(t.chatId)) {
          fresh.push({
            id: t.id, kind: t.kind, chatId: t.chatId,
            chatTitle: titles.get(t.chatId) ?? '',
            isPinned: t.isPinned, lastMessageId: t.lastMessageId,
            lastText: t.lastText, draftText: t.draftText,
          });
        } else {
          fresh.push(t);
        }
      }
      this.topics = fresh;
      this.ds.update(fresh); // R44 A2: 标题回填整表替换 (键不变, 行原地更新)
    });
  }

  /** 子区类型显示名 (PC 语义: My Notes「我的笔记」/ Author Hidden「隐藏作者」/ Saved From Chat「来自某会话」) */
  private kindName(t: SavedTopicItem): string {
    if (t.kind === 'myNotes') return rs('history_my_notes', '我的笔记');
    if (t.kind === 'authorHidden') return rs('history_hide_author', '隐藏作者');
    if (t.chatTitle.length > 0) return t.chatTitle;
    return rs('savedtopic_from_chat', '来自会话');
  }

  /** 行预览文案 (草稿优先, 其次最后消息; 空=无消息) */
  private previewText(t: SavedTopicItem): string {
    if (t.draftText.length > 0) return rs('draft_prefix', '草稿:') + ' ' + t.draftText;
    if (t.lastText.length > 0) return t.lastText;
    return rs('empty_messages', '暂无消息');
  }

  /**
   * 点击行 → 切换子区 (0=全部已保存)。
   * 契约 (FIX-24a 联动): History 数据层提供 setCurrentSavedTopic(topicId), 走
   * getSavedMessagesTopicHistory 加载并按 topic_id 过滤。该方法已在 core History 落地,
   * 原「as unknown as 双重断言 + typeof 运行期探测 + .call() 二次断言」已收敛为
   * 编译期直调 (C6b; 契约注释「终态对齐后该探测可移除」已兑现)。
   */
  private switchTopic(id: number): void {
    History.getInstance().setCurrentSavedTopic(id);
    this.onClose();
  }

  /** 24-3b: 提交子区条搜索 — 与收藏夹内搜索栏统一走 HistoryPanel 'savedsearch' 浮层
   *  (SavedSearchBridge.request → HistoryPanel 预填 query 打开浮层, 范围默认当前子区)。
   *  桥无消费者 (本面板由收藏夹顶栏进入, 常规必有; 手机 1 栏或收藏夹会话未打开时兜底提示)。 */
  private submitSearch(): void {
    const q = this.searchQuery.trim();
    if (q.length === 0) {
      // getUIContext().getPromptAction().showToast: 组件内经 UIContext 取 promptAction 弹短暂提示
      // (绑定当前组件上下文, 优于全局 promptAction, 见 docs/pitfalls/kit-arkui.md)
      this.getUIContext().getPromptAction().showToast({ message: rs('history_search_input', '请输入搜索内容') });
      return;
    }
    if (SavedSearchBridge.request(q)) {
      this.onClose();
    } else {
      this.getUIContext().getPromptAction().showToast({ message: rs('savedtopic_search_need_chat', '请先打开收藏夹会话再搜索') });
    }
  }

  /** 24-3b: Saved Music 占位 (tdesktop data_saved_music 音乐标签页为 Premium 专属,
   *  本版本占位: 点击弹 Premium 引导文案, 完整功能待后续版本接线) */
  private showSavedMusicPlaceholder(): void {
    // showDialog: 经 UIContext 弹确认框; 成功回调 index=0 基按钮下标, 取消/点遮罩/返回键 → Promise
    // reject (此处不判 index 且 .catch 静默, 对话框关闭即无动作)
    this.getUIContext().getPromptAction().showDialog({
      title: rs('saved_music', '保存的音乐'),
      message: rs('saved_music_premium_desc', '「保存的音乐」是 Telegram Premium 专属功能（收藏夹内音乐标签页：音乐列表/播放/搜索）。当前版本尚未开放，可在设置中了解 Telegram Premium。'),
      buttons: [
        { text: rs('got_it', '知道了'), color: $r('app.color.pc_text_secondary') },
      ],
    }).then(() => {}).catch(() => {
      // 对话框取消/关闭: 静默
    });
  }

  /** 置顶开关 (toggleSavedMessagesTopicIsPinned, td_api.h:63256) */
  private async togglePin(t: SavedTopicItem): Promise<void> {
    if (this.busy) return;
    this.busy = true;
    try {
      // 复用 core 类型封装 (TDLibService.ets:4138; 载荷已核对, 替代裸 send — R52 F045)
      await TDLibService.getInstance().toggleSavedMessagesTopicIsPinned(t.id, !t.isPinned);
      await this.reload();
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: rs('action_failed', '操作失败') });
    } finally {
      this.busy = false;
    }
  }

  /**
   * 标为已读 (viewMessages, td_api.h:64012)。
   * 注: 本 TDLib 版本无 messageSourceSavedMessagesTopicHistory 变体 (已核 td_api.h,
   * 仅有 messageSourceChatHistory/MessageThread/ForumTopic/DirectMessages 等), 用
   * messageSourceChatHistory + 子区最后消息 id 上报 (服务端按消息 id 推进已读,
   * 覆盖该子区); 子区切换加载时的已读上报由 FIX-24a History 层负责, 本按钮为显式入口。
   */
  private async markTopicRead(t: SavedTopicItem): Promise<void> {
    if (this.busy) return;
    if (t.lastMessageId <= 0) {
      this.getUIContext().getPromptAction().showToast({ message: rs('savedtopic_no_messages', '该子区暂无消息') });
      return;
    }
    this.busy = true;
    try {
      let chatId = this.savedChatId;
      // 判据必须为 === 0 (未设置哨兵) 而非 <= 0 (R53 P2): TDLib chat id 对群组/频道为负值合法,
      // 误用 <= 0 会在正常路径每次多发一次 createSavedMessagesChat RPC, 且该 RPC 失败
      // 会吞掉本可成功的标已读 (chatId 本已合法)
      if (chatId === 0) {
        // 面板非从收藏夹会话进入的兜底: 复用两步封装 (getOption my_id → createPrivateChat)
        const chat = await TDLibService.getInstance().createSavedMessagesChat();
        chatId = Number((chat['id'] as number) ?? 0);
        this.savedChatId = chatId;
      }
      // R53 Y02b (R52 F045/P3 挂账闭环): 收敛至 TDLibService.viewMessages 封装并传 forceRead=true
      // (封装已增可选参, source/force_read 载荷本层组装) — 子区已读须越过聊天内其他子区更新消息
      // 强制推进读指针 (force_read=true)
      await TDLibService.getInstance().viewMessages(chatId, [t.lastMessageId], true);
      this.getUIContext().getPromptAction().showToast({ message: rs('marked_read_toast', '已标为已读') });
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: rs('action_failed', '操作失败') });
    } finally {
      this.busy = false;
    }
  }

  /** 删除子区历史 (deleteSavedMessagesTopicHistory, td_api.h:45400; 确认弹窗) */
  private removeTopic(t: SavedTopicItem): void {
    if (this.busy) return;
    // showDialog 成功回调 ShowDialogSuccessResponse.index = 按钮声明顺序下标 (0=取消/1=删除);
    // 点遮罩/返回键取消 → Promise reject, 由下方 .catch(() => {}) 吞掉
    this.getUIContext().getPromptAction().showDialog({
      title: rs('savedtopic_delete', '删除子区'),
      message: rs('savedtopic_clear_confirm', `确定清空子区「${this.kindName(t)}」的全部消息？此操作不可撤销。`, this.kindName(t)),
      buttons: [
        { text: rs('cancel', '取消'), color: $r('app.color.pc_text_secondary') },
        { text: rs('delete', '删除'), color: $r('app.color.pc_red') },
      ],
    }).then(async (res: promptAction.ShowDialogSuccessResponse) => {
      if (res.index === 1) {
        this.busy = true;
        try {
          // 数据层正解路径: History.deleteSavedTopic (内部走 core 类型封装
          // deleteSavedMessagesTopicHistory TDLibService.ets:4132) + 本地缓存移除 + 当前子区复位,
          // 替代裸 send + reload (R52 F045; reload 读缓存, 不删缓存将残留已删子区)
          await History.getInstance().deleteSavedTopic(t.id);
          this.getUIContext().getPromptAction().showToast({ message: rs('savedtopic_deleted', '子区已删除') });
          await this.reload();
        } catch (e) {
          this.getUIContext().getPromptAction().showToast({ message: rs('delete_failed', '删除失败') });
        } finally {
          this.busy = false;
        }
      }
    }).catch(() => {});
  }

  /** 子区行 (图标/名称/预览 + hover 操作: 置顶/已读/删除)。
   *  注: ClickEvent 无 stopPropagation (同 TGMediaInfoCard 范式), 切换点击挂在
   *  主体 Column (叶子) 而非父 Row, 行内操作按钮不会冒泡触发切子区。 */
  @Builder
  TopicRow(t: SavedTopicItem) {
    Row() {
      SymbolGlyph(t.kind === 'myNotes' ? SYM_BOOKMARK : (t.kind === 'authorHidden' ? SYM_PERSON : SYM_MESSAGE))
        .fontSize(16)
        .width(32)
      Column() {
        Row() {
          Text(this.kindName(t))
            .fontSize(14)
            .fontColor($r('app.color.pc_text'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          if (t.isPinned) {
            SymbolGlyph(SYM_PIN)
              .fontSize(11)
              .fontColor([$r('app.color.pc_text_hint')])
              .margin({ left: 6 })
          }
        }
        Text(this.previewText(t))
          .fontSize(11)
          .fontColor($r('app.color.pc_text_hint'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .margin({ top: 2 })
      }
      .layoutWeight(1)
      .margin({ left: 8 })
      .alignItems(HorizontalAlign.Start)
      // 切换点击挂主体 (叶子 Column) 而非父 Row: 防操作按钮点击冒泡双触发
      .onClick(() => { this.switchTopic(t.id); })

      // 行操作 (hover 显示; 简化版不做操作菜单, 直接行内按钮)
      if (this.hoveredId === t.id) {
        Text(t.isPinned ? rs('unpin', '取消置顶') : rs('pinned_header', '置顶'))
          .fontSize(12)
          .fontColor($r('app.color.pc_text_secondary'))
          .padding({ left: 10, right: 10, top: 5, bottom: 5 })
          .borderRadius(6)
          .backgroundColor($r('app.color.pc_hover'))
          .margin({ right: 6 })
          .onClick(() => { this.togglePin(t); })
        Text(rs('marked_read', '已读'))
          .fontSize(12)
          .fontColor($r('app.color.pc_text_secondary'))
          .padding({ left: 10, right: 10, top: 5, bottom: 5 })
          .borderRadius(6)
          .backgroundColor($r('app.color.pc_hover'))
          .margin({ right: 6 })
          .onClick(() => { this.markTopicRead(t); })
        Text(rs('delete', '删除'))
          .fontSize(12)
          .fontColor($r('app.color.pc_red'))
          .padding({ left: 10, right: 10, top: 5, bottom: 5 })
          .borderRadius(6)
          .backgroundColor($r('app.color.pc_hover'))
          .onClick(() => { this.removeTopic(t); })
      }
    }
    .width('100%')
    .padding({ left: 16, right: 16, top: 10, bottom: 10 })
    .backgroundColor(this.hoveredId === t.id ? $r('app.color.pc_hover') : Color.Transparent)
    .onHover((h: boolean) => { this.hoveredId = h ? t.id : -1; })
    .animation({ duration: 120, curve: Curve.EaseOut })
  }

  build() {
    Stack() {
      PCPageShell({
        mode: 'back',
        // 24-1: 收藏夹标题本地化 (saved_messages 资源; TDLib self user firstName 恒为英文不用)
        title: $r('app.string.saved_messages'),
        onBack: () => { this.onClose(); },
        contentContainer: 'plain',
        contentBg: $r('app.color.pc_header')
      }) {
        Column() {
          // 动态计数 (原顶栏标题): PCPageShell title 静态不随 @State 更新, 计数下沉为内容区顶部一行 (同 ForumTopicsPanel)
          Text(rs('savedtopic_count', '子区 (' + String(this.topics.length) + ')', this.topics.length))
            .fontSize(12)
            .fontColor($r('app.color.pc_text_secondary'))
            .width('100%')
            // 与下方列表行左缘 (16) 及同族 ForumTopicsPanel 计数行一致, 避免计数行相对列表缩进错位
            .padding({ left: 16, top: 10, bottom: 6 })

          // 24-3b: 子区条搜索框 (PC Saved Sublists 顶部搜索框; 统一入口 — 与收藏夹内搜索栏
          // 同链路: 提交 → SavedSearchBridge → HistoryPanel 'savedsearch' 浮层, 范围按当前子区)
          Row() {
            TextInput({ placeholder: rs('history_saved_search_hint', '搜索已保存的消息…'), text: this.searchQuery })
              .height(30)
              .fontSize(14)
              .borderRadius(15)
              .backgroundColor($r('app.color.pc_bg'))
              .layoutWeight(1)
              .onChange((v: string) => { this.searchQuery = v; })
              .onSubmit(() => { this.submitSearch(); })
              .accessibilityText(rs('history_saved_search_label', '搜索已保存的消息'))
            Text(rs('search_hint', '搜索'))
              .fontSize(13)
              .fontColor(Color.White)
              .height(30)
              .padding({ left: 14, right: 14 })
              .borderRadius(15)
              .backgroundColor($r('app.color.pc_accent'))
              .margin({ left: 8 })
              .onClick(() => { this.submitSearch(); })
              .accessibilityText(rs('search_hint', '搜索'))
          }
          .width('100%')
          .height(36)
          .padding({ left: 10, right: 10 })
          .backgroundColor($r('app.color.pc_header'))
          .border({ width: { bottom: 1 }, color: $r('app.color.pc_divider') })

          if (this.loading && this.topics.length === 0) {
            Column() {
              Text(rs('loading', '加载中…')).fontSize(13).fontColor($r('app.color.pc_text_hint'))
            }
            .width('100%')
            .layoutWeight(1)
            .justifyContent(FlexAlign.Center)
          } else if (this.failed && this.topics.length === 0) {
            Column() {
              Text(rs('load_fail', '加载失败')).fontSize(13).fontColor($r('app.color.pc_red'))
              Text(rs('click_retry', '点击重试'))
                .fontSize(12)
                .fontColor($r('app.color.pc_accent'))
                .margin({ top: 6 })
                .onClick(() => { this.reload(); })
            }
            .width('100%')
            .layoutWeight(1)
            .justifyContent(FlexAlign.Center)
          } else {
            List() {
              // 置顶行: 全部已保存 (切回 0=全部, 关闭子区过滤)
              ListItem() {
                Row() {
                  SymbolGlyph(SYM_BOOKMARK)
                    .fontSize(16)
                    .width(32)
                  Column() {
                    Text(rs('savedtopic_all', '全部已保存'))
                      .fontSize(14)
                      .fontColor($r('app.color.pc_text'))
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                    Text(rs('savedtopic_all_desc', '不按子区过滤，显示全部已保存消息'))
                      .fontSize(11)
                      .fontColor($r('app.color.pc_text_hint'))
                      .margin({ top: 2 })
                  }
                  .layoutWeight(1)
                  .margin({ left: 8 })
                  .alignItems(HorizontalAlign.Start)
                }
                .width('100%')
                .padding({ left: 16, right: 16, top: 10, bottom: 10 })
                .backgroundColor(this.hoveredId === -2 ? $r('app.color.pc_hover') : Color.Transparent)
                .onHover((h: boolean) => { this.hoveredId = h ? -2 : -1; })
                .onClick(() => { this.switchTopic(0); })
                .animation({ duration: 120, curve: Curve.EaseOut })
              }
              if (this.topics.length === 0) {
                ListItem() {
                  Column() {
                    Text(rs('no_topics', '暂无子区')).fontSize(13).fontColor($r('app.color.pc_text_hint'))
                  }
                  .width('100%')
                  .padding(24)
                  .alignItems(HorizontalAlign.Center)
                }
              } else {
                LazyForEach(this.ds, (t: SavedTopicItem) => {
                  ListItem() {
                    this.TopicRow(t)
                  }
                }, (t: SavedTopicItem) => String(t.id))
              }
              // 24-3b: Saved Music 占位行 (tdesktop 已保存子区列表末项; Premium 专属功能
              // 本版本占位 → 点击弹 Premium 引导文案, 完整功能待后续版本接线)
              ListItem() {
                Row() {
                  SymbolGlyph(SYM_MUSIC_NOTE)
                    .fontSize(16)
                    .width(32)
                  Column() {
                    Text(rs('saved_music', '保存的音乐'))
                      .fontSize(14)
                      .fontColor($r('app.color.pc_text'))
                    Text(rs('premium_feature', 'Telegram Premium 专属功能'))
                      .fontSize(11)
                      .fontColor($r('app.color.pc_text_hint'))
                      .margin({ top: 2 })
                  }
                  .layoutWeight(1)
                  .margin({ left: 8 })
                  .alignItems(HorizontalAlign.Start)
                }
                .width('100%')
                .padding({ left: 16, right: 16, top: 10, bottom: 10 })
                .backgroundColor(this.hoveredId === -3 ? $r('app.color.pc_hover') : Color.Transparent)
                .onHover((h: boolean) => { this.hoveredId = h ? -3 : -1; })
                .onClick(() => { this.showSavedMusicPlaceholder(); })
                .animation({ duration: 120, curve: Curve.EaseOut })
              }
            }
            .layoutWeight(1)
            .divider({ strokeWidth: 0.5, color: $r('app.color.pc_divider') })
          }
        }
        .width('100%')
        .height('100%')
      }
    }
    .width('100%')
    .height('100%')
  }
}

import { TDLibService } from '@tgoh/core';
import { tdForumTopicsToInfoList } from '@tgoh/core';
import { ForumTopicInfo } from '@tgoh/core';
import { MediaStore } from '@tgoh/core';
import { promptAction } from '@kit.ArkUI';
import { PCPageShell } from '@tgoh/uicomponents';
import { SYM_PIN, SYM_MESSAGE } from '@tgoh/uicomponents';
import { rsPlural } from '@tgoh/utils';


 /**
 * 论坛话题管理面板 (阶段 F, tdesktop 群设置"话题")
 * - getForumTopics → 话题列表 (名称/未读/关闭标记)
 * - 顶部输入框 + 创建按钮 → createForumTopic (可选默认自定义 emoji 图标)
 * - 每话题: 编辑 (editForumTopic: 改名 + 换默认图标) + 关闭/重开 (toggleForumTopicIsClosed) + 删除 (deleteForumTopic)
 * - General 话题不可编辑/关闭/删除 (TDLib 限制)
 * - 图标说明: TDLib 无照片图标通道, 仅支持颜色/自定义 emoji (editForumTopic icon_custom_emoji_id);
 *   可用图标来自 getForumTopicDefaultIcons
 */


interface TopicIconOption {
  id: number;
  path: string;
}

/** 话题列表 LazyForEach 数据源 (R44 A2: ForEach → LazyForEach 虚拟化, 分页 concat 免整表重建;
 *  追加走 SharedMediaDataSource 同款逐条 onDataAdd, 未读角标走 replaceItem 单条刷新) */
class TopicDataSource implements IDataSource {
  private items: ForumTopicInfo[] = [];
  private listeners: DataChangeListener[] = [];

  totalCount(): number {
    return this.items.length;
  }

  getData(index: number): ForumTopicInfo {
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

  /** 整表替换 (reload: 首屏/创建/删除/开关后重拉) */
  update(items: ForumTopicInfo[]): void {
    this.items = items;
    for (const l of this.listeners) {
      l.onDataReloaded();
    }
  }

  /** 分页追加 (onReachEnd 加载下一页, 逐条 onDataAdd 增量刷新仅新增区段) */
  append(more: ForumTopicInfo[]): void {
    if (more.length === 0) return;
    const start: number = this.items.length;
    this.items = this.items.concat(more);
    for (const l of this.listeners) {
      for (let i = start; i < this.items.length; i++) {
        l.onDataAdd(i);
      }
    }
  }

  /** 单条替换 (updateForumTopicInfo 未读角标; 键 String(topicId) 不变 → 项原地重渲染不重建) */
  replaceItem(index: number, item: ForumTopicInfo): void {
    this.items[index] = item;
    for (const l of this.listeners) {
      l.onDataChange(index);
    }
  }
}

@ComponentV2
export struct ForumTopicsPanel {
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

  /** i18n: 复数文案取词 (rsPlural 三级回退; host 空守卫防 getHostContext()! 非空断言, 与 rs 同款模式) */
  private rsPluralText(key: string, n: number, fallback: string): string {
    const host = this.getUIContext().getHostContext();
    if (host) {
      return rsPlural(host.resourceManager, key, n, fallback);
    }
    return fallback;
  }
  @Param chatId: number = 0;
  @Param onClose: () => void = () => {};
  @Param onChanged: () => void = () => {};
  @Local topics: ForumTopicInfo[] = [];
  @Local loading: boolean = false;
  @Local creating: boolean = false;
  @Local newName: string = '';
  @Local newIconId: number = -1;
  @Local hoveredId: number = -1;
  // 编辑话题浮层状态 (editTopic 非空时显示)
  @Local editTopic: ForumTopicInfo | null = null;
  @Local editName: string = '';
  @Local editIconId: number = -1;
  @Local editSaving: boolean = false;
  // 默认话题图标 (getForumTopicDefaultIcons → 自定义 emoji 贴纸)
  @Local iconOptions: TopicIconOption[] = [];
  @Local iconLoading: boolean = false;
  private iconLoadStarted: boolean = false;
  
  @Local loadingMore: boolean = false;
  @Local topicsEnded: boolean = false;
  private topicsSeq: number = 0;
  /** 服务端话题总数 (build 计数行直接消费 — 契约 §3 #5: 渲染字段必须 @Local, 加载完成赋值才刷计数) */
  @Local topicsTotal: number = 0;
  private nextOffsetDate: number = 0;
  private nextOffsetMessageId: number = 0;
  private nextOffsetForumTopicId: number = 0;
  /** 话题列表 LazyForEach 数据源 (R44 A2: 与 @State topics 同源镜像, 刷新经 update/append/replaceItem 驱动) */
  private ds: TopicDataSource = new TopicDataSource();
  
  @Local failed: boolean = false;
  
   /**
   * 未读角标本地增量维护 (PC_21 B3): 面板打开/翻页加载时记录话题 id 为已读
   * (unreadCount 清零, 打开即已读, 不上报 TDLib); 面板可见期间收到
   * updateForumTopicInfo 事件 → 该话题未读 +1。TDLib 事件 payload
   * forumTopicInfo (tl:3911) 无 unread_count 字段 (已核实), 无法取真实值。
   */
  private readTopicIds: number[] = [];
  
  private updateCb: (update: Record<string, Object>) => void = () => {};

  aboutToAppear(): void {
    // 订阅 updateForumTopicInfo: 面板存在期间 (=可见) 增量维护未读角标, 销毁时移除
    this.updateCb = (update: Record<string, Object>): void => {
      if (update['@type'] === 'updateForumTopicInfo') {
        this.onTopicUpdated(update);
      }
    };
    TDLibService.getInstance().onUpdate(this.updateCb);
    this.reload();
    this.loadIconOptions();
  }

  aboutToDisappear(): void {
    TDLibService.getInstance().removeUpdateListener(this.updateCb);
  }

  private async reload(): Promise<void> {
    this.loading = true;
    this.topicsSeq++;
    this.loadingMore = false;
    this.topicsEnded = false;
    this.nextOffsetDate = 0;
    this.nextOffsetMessageId = 0;
    this.nextOffsetForumTopicId = 0;
    try {
      const res = await this.fetchTopicsPage(0, 0, 0);
      const parsed = tdForumTopicsToInfoList(res);
      this.markTopicsRead(parsed); // 打开面板即已读: 清零角标 + 记录已读 id
      this.topics = parsed;
      this.ds.update(parsed); // R44 A2: 整表替换进 LazyForEach 数据源
      this.topicsTotal = Number(res['total_count'] ?? 0);
      this.applyNextOffset(res);
      this.failed = false;
    } catch (e) {
      this.failed = true; // 保留旧列表, 不置空伪装this.rs('forumtopic_none', '暂无话题')
    } finally {
      this.loading = false;
    }
  }

  
   /**
   * 取一页话题 (getForumTopics, tl:12510; limit 50)。
   * Y02a (R53-044 收口): 已改走封装 — TDLibService.getForumTopics 增补
   * offsetDate/offsetMessageId/offsetForumTopicId 可选参 (默认 0 取首页), 直呼 send 收口。
   */
  private async fetchTopicsPage(offsetDate: number, offsetMessageId: number,
    offsetForumTopicId: number): Promise<Record<string, Object>> {
    return await TDLibService.getInstance().getForumTopics(this.chatId, 50,
      offsetDate, offsetMessageId, offsetForumTopicId);
  }

  
  private applyNextOffset(res: Record<string, Object>): void {
    this.nextOffsetDate = Number(res['next_offset_date'] ?? 0);
    this.nextOffsetMessageId = Number(res['next_offset_message_id'] ?? 0);
    this.nextOffsetForumTopicId = Number(res['next_offset_forum_topic_id'] ?? 0);
    if (this.nextOffsetDate === 0 && this.nextOffsetMessageId === 0 && this.nextOffsetForumTopicId === 0) {
      this.topicsEnded = true;
    }
  }

  
  private markTopicsRead(ts: ForumTopicInfo[]): void {
    for (const t of ts) {
      if (this.readTopicIds.indexOf(t.topicId) < 0) {
        this.readTopicIds.push(t.topicId);
      }
      t.unreadCount = 0;
    }
  }

  
   /**
   * updateForumTopicInfo 事件 (仅面板可见期订阅): 本地增量维护未读角标。
   * forumTopicInfo (tl:3911) 无 unread_count 字段 (已核实), 事件只能确认该话题
   * 有更新 → 未读 +1; 话题不在当前列表 (未加载/已删除) 忽略。
   */
  private onTopicUpdated(update: Record<string, Object>): void {
    const info = update['info'] as Record<string, Object> | undefined;
    if (!info) return;
    if (Number(info['chat_id']) !== this.chatId) return;
    const tid = Number(info['forum_topic_id']);
    const idx = this.topics.findIndex((t: ForumTopicInfo): boolean => t.topicId === tid);
    if (idx < 0) return;
    const t = this.topics[idx];
    // @State 数组元素属性修改不触发刷新: 重建数组整体赋值
    const fresh: ForumTopicInfo[] = [];
    for (let i = 0; i < this.topics.length; i++) {
      if (i === idx) {
        fresh.push({
          topicId: t.topicId,
          name: t.name,
          isGeneral: t.isGeneral,
          isClosed: t.isClosed,
          isHidden: t.isHidden,
          unreadCount: t.unreadCount + 1,
        });
      } else {
        fresh.push(this.topics[i]);
      }
    }
    this.topics = fresh;
    // R44 A2: 单条替换进数据源 (键 String(topicId) 不变 → 该项原地重渲染, 其余行不重建)
    this.ds.replaceItem(idx, fresh[idx]);
  }

  
  private async loadMoreTopics(): Promise<void> {
    if (this.loading || this.loadingMore || this.topicsEnded) return;
    if (this.topics.length === 0 || (this.topicsTotal > 0 && this.topics.length >= this.topicsTotal)) {
      this.topicsEnded = true;
      return;
    }
    const seq = this.topicsSeq; // reload 会递增序号, 响应回来不符即丢弃
    this.loadingMore = true;
    try {
      const res = await this.fetchTopicsPage(
        this.nextOffsetDate, this.nextOffsetMessageId, this.nextOffsetForumTopicId);
      if (seq !== this.topicsSeq) return; // 期间 reload → 列表已重置, 丢弃过期响应防重复行
      const parsed = tdForumTopicsToInfoList(res);
      if (parsed.length === 0) {
        this.topicsEnded = true;
      } else {
        // 按 topicId 去重后追加 (与 reload 并发时防重复行)
        const ids: number[] = [];
        for (const t of this.topics) ids.push(t.topicId);
        const fresh: ForumTopicInfo[] = [];
        for (const t of parsed) {
          if (ids.indexOf(t.topicId) < 0) fresh.push(t);
        }
        this.markTopicsRead(fresh); // 翻页新加载的话题同样记录为已读
        this.topics = this.topics.concat(fresh);
        this.ds.append(fresh); // R44 A2: 逐条 onDataAdd 增量刷新新增区段, 免整表重建
        this.topicsTotal = Number(res['total_count'] ?? this.topicsTotal);
        this.applyNextOffset(res);
        if (this.topicsTotal > 0 && this.topics.length >= this.topicsTotal) this.topicsEnded = true;
      }
    } catch (e) {
      if (seq !== this.topicsSeq) return;
      this.getUIContext().getPromptAction().showToast({ message: this.rs('load_fail', '加载失败') });
    } finally {
      if (seq === this.topicsSeq) {
        this.loadingMore = false;
      }
    }
  }

  
  private async loadIconOptions(): Promise<void> {
    if (this.iconLoadStarted) return;
    this.iconLoadStarted = true;
    this.iconLoading = true;
    try {
      const res = await TDLibService.getInstance().getForumTopicDefaultIcons();
      const raw = (res['stickers'] as Record<string, Object>[]) ?? [];
      const opts: TopicIconOption[] = [];
      for (const s of raw) {
        // custom_emoji_id 在 sticker.full_type (stickerFullTypeCustomEmoji) 内, 非顶层
        const fullType = s['full_type'] as Record<string, Object> | undefined;
        const ceId = fullType ? (fullType['custom_emoji_id'] as number) : 0;
        if (!ceId || ceId <= 0) continue;
        const st = s['sticker'] as Record<string, Object> | undefined;
        const fid = st ? (st['id'] as number) : 0;
        if (fid <= 0) continue;
        const path = await MediaStore.getInstance().download(fid, 16);   // 显式等待: 话题图标需立即可见
        if (path.length > 0) {
          opts.push({ id: ceId, path: path });
        }
      }
      this.iconOptions = opts;
    } catch (e) {
      // 图标加载失败: 保留默认色图标, 不阻塞话题管理
    } finally {
      this.iconLoading = false;
    }
  }

  private async createTopic(): Promise<void> {
    const name: string = this.newName.trim();
    if (name.length === 0) {
      this.getUIContext().getPromptAction().showToast({ message: this.rs('forumtopic_name_required', '请输入话题名称') });
      return;
    }
    if (name.length > 128) {
      this.getUIContext().getPromptAction().showToast({ message: this.rs('forumtopic_name_max', '话题名称最长 128 字符') });
      return;
    }
    this.creating = true;
    try {
      // createForumTopic 支持 icon 自定义 emoji (newIconId=-1 用默认色)
      await TDLibService.getInstance().createForumTopic(this.chatId, name, this.newIconId);
      this.newName = '';
      this.newIconId = -1;
      this.getUIContext().getPromptAction().showToast({ message: this.rs('forumtopic_created', '话题已创建') });
      await this.reload();
      this.onChanged();
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: this.rs('forumtopic_create_failed', '创建失败，可能没有管理权限') });
    } finally {
      this.creating = false;
    }
  }

  private async toggleClosed(t: ForumTopicInfo): Promise<void> {
    try {
      await TDLibService.getInstance().toggleForumTopicIsClosed(this.chatId, t.topicId, !t.isClosed);
      await this.reload();
      this.onChanged();
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: this.rs('infoact_op_failed', '操作失败') });
    }
  }

  private removeTopic(t: ForumTopicInfo): void {
    // 鸿蒙 API: showDialog 二次确认 (删话题连消息一并删除, 不可逆) — res.index 为 buttons 下标 (取消=0/删除=1)
    this.getUIContext().getPromptAction().showDialog({
      title: this.rs('forumtopic_delete', '删除话题'),
      message: this.rs('forumtopic_delete_confirm', '确定删除话题「%1$s」？话题内消息会一并删除，此操作不可撤销。', t.name),
      buttons: [
        { text: this.rs('infoact_dialog_cancel', '取消'), color: $r('app.color.pc_text_secondary') },
        { text: this.rs('infoact_dialog_delete', '删除'), color: $r('app.color.pc_red') },
      ],
    }).then(async (res: promptAction.ShowDialogSuccessResponse) => {
      if (res.index === 1) {
        try {
          await TDLibService.getInstance().deleteForumTopic(this.chatId, t.topicId);
          this.getUIContext().getPromptAction().showToast({ message: this.rs('forumtopic_deleted', '话题已删除') });
          await this.reload();
          this.onChanged();
        } catch (e) {
          this.getUIContext().getPromptAction().showToast({ message: this.rs('delete_failed', '删除失败') });
        }
      }
    }).catch(() => {});
  }

  
  private openEdit(t: ForumTopicInfo): void {
    this.editTopic = t;
    this.editName = t.name;
    this.editIconId = -1;   // -1=保持当前图标
  }

  
  private async saveEdit(): Promise<void> {
    const t = this.editTopic;
    if (!t) return;
    const name: string = this.editName.trim();
    if (name.length > 128) {
      this.getUIContext().getPromptAction().showToast({ message: this.rs('forumtopic_name_max', '话题名称最长 128 字符') });
      return;
    }
    this.editSaving = true;
    try {
      await TDLibService.getInstance().editForumTopic(this.chatId, t.topicId, name, this.editIconId);
      this.getUIContext().getPromptAction().showToast({ message: this.rs('forumtopic_updated', '话题已更新') });
      this.editTopic = null;
      await this.reload();
      this.onChanged();
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: this.rs('forumtopic_save_failed', '保存失败，可能没有管理权限') });
    } finally {
      this.editSaving = false;
    }
  }

  
  @Builder iconPickerRow(selectedId: number, defaultValue: number, onPick: (id: number) => void) {
    Row() {
      Text(this.rs('forumtopic_default', '默认'))
        .fontSize(11)
        .fontColor(selectedId === defaultValue ? Color.White : $r('app.color.pc_text_secondary'))
        .backgroundColor(selectedId === defaultValue ? $r('app.color.pc_accent') : $r('app.color.pc_hover'))
        .padding({ left: 10, right: 10, top: 5, bottom: 5 })
        .borderRadius(14)
        .margin({ right: 8 })
        .onClick(() => { onPick(defaultValue); })
      if (this.iconOptions.length > 0) {
        ForEach(this.iconOptions, (opt: TopicIconOption) => {
          Image(opt.path)
            .width(30)
            .height(30)
            // R49 F82: 话题图标选择读屏标注 (R48 B08-05; 图标无名称字段, 统一语义标签)
            .accessibilityText(this.rs('topic_icon', '话题图标'))
            // sourceSize: 官方语义 — 解码分辨率上限, 内存按解码尺寸计; 话题图标按显示 2x 解码
            .sourceSize({ width: 60, height: 60 })
            .borderRadius(6)
            .border({ width: selectedId === opt.id ? 2 : 1, color: selectedId === opt.id ? $r('app.color.pc_accent') : $r('app.color.pc_divider') })
            .margin({ right: 8 })
            .onClick(() => { onPick(opt.id); })
        }, (opt: TopicIconOption) => String(opt.id))
      } else {
        Text(this.iconLoading ? this.rs('forumtopic_icon_loading', '图标加载中…') : this.rs('forumtopic_no_icon', '无可用图标'))
          .fontSize(11)
          .fontColor($r('app.color.pc_text_hint'))
      }
    }
    .width('100%')
    .alignItems(VerticalAlign.Center)
  }

  build() {
    Stack() {
      PCPageShell({
        mode: 'back',
        title: this.rs('forumtopic_title', '话题管理'),
        onBack: () => { this.onClose(); },
        contentContainer: 'plain',
        contentBg: $r('app.color.pc_header')
      }) {
        // 动态计数 (原顶栏标题): PCPageShell title 为静态属性不随 @State 更新, 计数下沉为内容区顶部一行
        Column() {
          // 计数用 topicsTotal (服务端总数, 翻页后不偏小); 未加载/失败时回退已加载数
          Text(this.rs('forumtopic_count_prefix', '话题管理 (') + String(this.topicsTotal > 0 ? this.topicsTotal : this.topics.length) + ')')
            .fontSize(12)
            .fontColor($r('app.color.pc_text_secondary'))
            .width('100%')
            .padding({ left: 16, top: 10, bottom: 6 })

          // 新建话题输入条
          Row() {
            TextInput({ placeholder: this.rs('forumtopic_new_name', '新话题名称'), text: this.newName })
              .fontSize(13)
              .layoutWeight(1)
              .height(34)
              .backgroundColor($r('app.color.pc_bg'))
              .onChange((v: string) => { this.newName = v; })
            Button(this.creating ? this.rs('creating', '创建中…') : this.rs('create', '创建'))
              .fontSize(12)
              .backgroundColor($r('app.color.pc_accent'))
              .height(34)
              .margin({ left: 8 })
              .enabled(!this.creating)
              .onClick(() => { this.createTopic(); })
          }
          .width('100%')
          .padding({ left: 12, right: 12, top: 10, bottom: 10 })
          .backgroundColor($r('app.color.pc_header'))

          // 图标选择 (默认自定义 emoji 图标, TDLib 无照片图标通道)
          Column() {
            Row() {
              Text(this.rs('forumtopic_icon', '图标'))
                .fontSize(12)
                .fontColor($r('app.color.pc_text_hint'))
              Blank()
            }
            .width('100%')
            .margin({ bottom: 6 })
            this.iconPickerRow(this.newIconId, -1, (id: number) => { this.newIconId = id; })
          }
          .width('100%')
          .padding({ left: 12, right: 12, top: 6, bottom: 10 })
          .backgroundColor($r('app.color.pc_header'))

          if (this.loading) {
            Column() {
              Text(this.rs('loading', '加载中…')).fontSize(13).fontColor($r('app.color.pc_text_hint'))
            }
            .width('100%')
            .layoutWeight(1)
            .justifyContent(FlexAlign.Center)
          } else if (this.failed && this.topics.length === 0) {
            Column() {
              Text(this.rs('load_fail', '加载失败')).fontSize(13).fontColor($r('app.color.pc_red'))
              Text(this.rs('click_retry', '点击重试'))
                .fontSize(12)
                .fontColor($r('app.color.pc_accent'))
                .margin({ top: 6 })
                .onClick(() => { this.reload(); })
            }
            .width('100%')
            .layoutWeight(1)
            .justifyContent(FlexAlign.Center)
          } else if (this.topics.length === 0) {
            Column() {
              Text(this.rs('forumtopic_none', '暂无话题')).fontSize(13).fontColor($r('app.color.pc_text_hint'))
            }
            .width('100%')
            .layoutWeight(1)
            .justifyContent(FlexAlign.Center)
          } else {
            List() {
              LazyForEach(this.ds, (t: ForumTopicInfo) => {
                ListItem() {
                  Row() {
                    SymbolGlyph(t.isGeneral ? SYM_PIN : SYM_MESSAGE)
                      .fontSize(16)
                      .width(32)
                    Column() {
                      Row() {
                        Text(t.name)
                          .fontSize(14)
                          .fontColor($r('app.color.pc_text'))
                          .maxLines(1)
                          .textOverflow({ overflow: TextOverflow.Ellipsis })
                        if (t.isGeneral) {
                          Text('General')
                            .fontSize(10)
                            .fontColor($r('app.color.pc_text_hint'))
                            .padding({ left: 6, right: 6, top: 1, bottom: 1 })
                            .margin({ left: 6 })
                            .borderRadius(8)
                            .backgroundColor($r('app.color.pc_hover'))
                        }
                        if (t.isClosed) {
                          Text(this.rs('forumtopic_closed', '已关闭'))
                            .fontSize(10)
                            .fontColor($r('app.color.pc_warning'))
                            .padding({ left: 6, right: 6, top: 1, bottom: 1 })
                            .margin({ left: 6 })
                            .borderRadius(8)
                            .backgroundColor($r('app.color.pc_hover'))
                        }
                      }
                      if (t.unreadCount > 0) {
                        Text(this.rsPluralText('forum_topic_unread', t.unreadCount,
                          String(t.unreadCount) + this.rs('history_unread_suffix', ' 条未读')))
                          .fontSize(11)
                          .fontColor($r('app.color.pc_text_hint'))
                          .margin({ top: 2 })
                      }
                    }
                    .layoutWeight(1)
                    .margin({ left: 8 })
                    .alignItems(HorizontalAlign.Start)
                    // 编辑话题 (General 话题不可编辑, 与关闭/删除一致不显示)
                    if (!t.isGeneral) {
                      Text(this.rs('edit', '编辑'))
                        .fontSize(12)
                        .fontColor($r('app.color.pc_text_secondary'))
                        .padding({ left: 10, right: 10, top: 5, bottom: 5 })
                        .borderRadius(6)
                        .backgroundColor($r('app.color.pc_hover'))
                        .margin({ right: 8 })
                        .onClick(() => { this.openEdit(t); })
                      Text(t.isClosed ? this.rs('forumtopic_reopen', '重开') : this.rs('infoact_close', '关闭'))
                        .fontSize(12)
                        .fontColor($r('app.color.pc_text_secondary'))
                        .padding({ left: 10, right: 10, top: 5, bottom: 5 })
                        .borderRadius(6)
                        .backgroundColor($r('app.color.pc_hover'))
                        .onClick(() => { this.toggleClosed(t); })
                      Text(this.rs('infoact_dialog_delete', '删除'))
                        .fontSize(12)
                        .fontColor($r('app.color.pc_red'))
                        .padding({ left: 10, right: 10, top: 5, bottom: 5 })
                        .borderRadius(6)
                        .backgroundColor($r('app.color.pc_hover'))
                        .margin({ left: 8 })
                        .onClick(() => { this.removeTopic(t); })
                    }
                  }
                  .width('100%')
                  .padding({ left: 16, right: 16, top: 10, bottom: 10 })
                  .backgroundColor(this.hoveredId === t.topicId ? $r('app.color.pc_hover') : Color.Transparent)
                  .onHover((h: boolean) => { this.hoveredId = h ? t.topicId : -1; })
                  .animation({ duration: 120, curve: Curve.EaseOut })
                }
              }, (t: ForumTopicInfo) => String(t.topicId))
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
            .onReachEnd(() => { this.loadMoreTopics(); })
          }
        }
        .width('100%')
        .height('100%')
      }

      // 编辑话题浮层 (遮罩 + 卡片, 同 ChatEditPanel / ScheduledMessagesPanel)
      if (this.editTopic) {
        Column()
          .width('100%')
          .height('100%')
          .backgroundColor($r('app.color.pc_overlay'))
          .onClick(() => { this.editTopic = null; })
        Column() {
          Text(this.rs('forumtopic_edit', '编辑话题'))
            .fontSize(16)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.pc_text'))

          Text(this.rs('forumtopic_name', '话题名称'))
            .fontSize(12)
            .fontColor($r('app.color.pc_text_hint'))
            .width('100%')
            .margin({ top: 14 })
          TextInput({ text: this.editName, placeholder: this.rs('forumtopic_name', '话题名称') })
            .width('100%')
            .height(38)
            .fontSize(14)
            .margin({ top: 4 })
            .onChange((v: string) => { this.editName = v; })

          Text(this.rs('forumtopic_change_icon', '更换图标'))
            .fontSize(12)
            .fontColor($r('app.color.pc_text_hint'))
            .width('100%')
            .margin({ top: 12 })
          Column() {
            this.iconPickerRow(this.editIconId, 0, (id: number) => { this.editIconId = id; })
          }
          .width('100%')
          .margin({ top: 6 })

          Row() {
            Button(this.rs('infoact_dialog_cancel', '取消'))
              .fontSize(13)
              .height(36)
              .layoutWeight(1)
              .backgroundColor($r('app.color.pc_divider'))
              .fontColor($r('app.color.pc_text'))
              .onClick(() => { this.editTopic = null; })
            Button(this.editSaving ? this.rs('contact_saving', '保存中…') : this.rs('contact_save', '保存'))
              .fontSize(13)
              .height(36)
              .layoutWeight(1)
              .backgroundColor($r('app.color.pc_accent'))
              .fontColor(Color.White)
              .margin({ left: 8 })
              .enabled(!this.editSaving)
              .onClick(() => { this.saveEdit(); })
          }
          .width('100%')
          .margin({ top: 16 })
        }
        .width(340)
        .padding(20)
        .backgroundColor($r('app.color.pc_header'))
        .borderRadius(14)
        .shadow({ radius: 32, color: $r('app.color.pc_shadow') })
        .alignItems(HorizontalAlign.Start)
      }
    }
    .width('100%')
    .height('100%')
  }
}
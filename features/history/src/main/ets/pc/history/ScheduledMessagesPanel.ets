import { TDLibService, rs } from '@tgoh/core';
import { tdMessageToTGMessage } from '@tgoh/core';
import { MessageType, TGMessage } from '@tgoh/core';
import { promptAction } from '@kit.ArkUI';
import { formatClock } from '@tgoh/utils';
import { PCPageShell } from '@tgoh/uicomponents';
import { SYM_CLOCK } from '@tgoh/uicomponents';

/**
 * 定时消息列表数据源 (契约 §2.1.D: 数据量可能 >50 的列表必须 LazyForEach —
 *  getChatScheduledMessages 无 limit 参数, TDLib 默认返回 100 条, 全量 ForEach 渲染超 50 条违规)。
 * 整表替换经 update 同步 (加载/删除/发送后全量 onDataReloaded; 行数少, 重建可视区无感知)。
 */
class ScheduledMsgDS implements IDataSource {
  private items: TGMessage[] = [];
  private listeners: DataChangeListener[] = [];

  totalCount(): number {
    return this.items.length;
  }

  getData(index: number): TGMessage {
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
    const i: number = this.listeners.indexOf(listener);
    if (i >= 0) {
      this.listeners.splice(i, 1);
    }
  }

  /** 整表替换 (所有写路径收敛于此, 保证 LazyForEach 与 @Local messages 视图同步) */
  update(list: TGMessage[]): void {
    this.items = list;
    for (const l of this.listeners) {
      l.onDataReloaded();
    }
  }
}

/**
 * 定时消息管理面板 (H14, tdesktop 定时消息抽屉)
 * - 列出会话全部定时消息 (时间 + 预览)
 * - 每条可删除 (deleteScheduledMessages) / 改期 (editMessageSchedulingState); 文本及媒体 caption 可编辑 (editMessageText / editMessageMediaCaption)
 * - 可立即发送 (sendScheduledMessages); 已到点由 TDLib 自动发送
 *
 * 骨架收敛: 顶栏 → PCPageShell (mode='back', contentContainer='plain', contentBg=pc_header);
 * 动态计数下沉内容区顶部; 文本编辑浮层保留在 Stack 层 (覆盖含骨架顶栏的整个面板)。
 */
@ComponentV2
export struct ScheduledMessagesPanel {
  @Param chatId: number = 0;
  @Param onClose: () => void = () => {};
  @Local messages: TGMessage[] = [];
  /** 定时消息 LazyForEach 数据源 (与 @Local messages 双写同步: messages 驱动空态/计数, ds 驱动行渲染) */
  private ds: ScheduledMsgDS = new ScheduledMsgDS();
  @Local loading: boolean = false;
  /** 正在编辑文本的定时消息 (undefined=未在编辑)。
   *  R55: @ObservedV2 类不能作 @State — 改普通字段; 赋值恒伴随 editText/messages
   *  等 @State 写入驱动重渲染 (startEdit/saveEdit 均已配对) */
  @Local editing: TGMessage | undefined = undefined;
  @Local editText: string = '';

  aboutToAppear(): void {
    this.reload();
  }

  private async reload(): Promise<void> {
    this.loading = true;
    try {
      const res = await TDLibService.getInstance().getChatScheduledMessages(this.chatId);
      const raw = res['messages'] as Record<string, Object>[] | undefined;
      const list: TGMessage[] = [];
      if (raw) {
        for (const m of raw) {
          const tg = tdMessageToTGMessage(m, this.chatId);
          // 定时消息是 is_outgoing, date 为计划发送时间
          list.push(tg);
        }
      }
      this.messages = list;
      this.ds.update(list);
    } catch (e) {
      this.messages = [];
      this.ds.update([]);
    } finally {
      this.loading = false;
    }
  }

  private preview(m: TGMessage): string {
    if (m.text.length > 0) return m.text.length > 40 ? m.text.substring(0, 40) + '…' : m.text;
    if (m.mediaCaption.length > 0) return rs('placeholder_image', '[图]') + ' ' + m.mediaCaption;
    if (m.mediaFileName.length > 0) return rs('placeholder_file', '[文件]') + ' ' + m.mediaFileName;
    return rs('placeholder_media', '[媒体]');
  }

  /** 立即发送定时消息 (sendScheduledMessages) */
  private async sendNow(m: TGMessage): Promise<void> {
    try {
      await TDLibService.getInstance().sendScheduledMessages(this.chatId, [m.id]);
      this.messages = this.messages.filter((x: TGMessage): boolean => x.id !== m.id);
      this.ds.update(this.messages);
      this.getUIContext().getPromptAction().showToast({ message: rs('scheduled_sent_now', '已立即发送') });
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: rs('action_failed', '操作失败') });
    }
  }

  /** 改期 (日期选择 → 时间选择 → 时间戳(秒) → editMessageSchedulingState) */
  private reschedule(m: TGMessage): void {
    const now = new Date();
    const start = new Date(Date.now() - 86400 * 1000);
    const end = new Date(Date.now() + 365 * 86400 * 1000);
    // 官方语义: UIContext.showDatePickerDialog/showTimePickerDialog 为系统日期/时间选择弹窗,
    // 确认经 onDateAccept/onAccept 回调返回 Date/TimePickerResult; 用户取消无回调 (不 reject) — 无需取消分支
    this.getUIContext().showDatePickerDialog({
      start: start,
      end: end,
      selected: now,
      onDateAccept: (date: Date) => {
        this.getUIContext().showTimePickerDialog({
          selected: date,
          useMilitaryTime: true,
          onAccept: (t: TimePickerResult) => {
            const target = new Date(date);
            target.setHours(t.hour, t.minute, 0, 0);
            const ts = Math.floor(target.getTime() / 1000);
            if (ts <= Math.floor(Date.now() / 1000)) {
              this.getUIContext().getPromptAction().showToast({ message: rs('schedule_future_only', '请选择未来时间') });
              return;
            }
            this.applyReschedule(m, ts);
          }
        });
      }
    });
  }

  private async applyReschedule(m: TGMessage, ts: number): Promise<void> {
    try {
      await TDLibService.getInstance().editMessageSchedulingState(this.chatId, m.id, ts);
      await this.reload();
      this.getUIContext().getPromptAction().showToast({ message: rs('scheduled_rescheduled', '已改期') });
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: rs('action_failed', '操作失败') });
    }
  }

  /** 打开文本编辑浮层 (文本消息预填正文; 媒体消息预填 caption, 无正文时编辑 caption) */
  private startEdit(m: TGMessage): void {
    this.editing = m;
    // 媒体消息 text 为空, 预填 caption 便于直接修改 (与全 app 编辑能力对齐)
    this.editText = m.text.length > 0 ? m.text : m.mediaCaption;
  }

  /** 保存文本编辑 (媒体消息 caption 走 editMessageMediaCaption; 其余走 editMessageText) */
  private async saveEdit(): Promise<void> {
    const m = this.editing;
    if (!m) return;
    if (this.editText.trim().length === 0) {
      this.getUIContext().getPromptAction().showToast({ message: rs('scheduled_empty_content', '内容不能为空') });
      return;
    }
    try {
      // 媒体 caption 编辑: 原文件引用 (inputFileId) 改 caption 不重新上传, 判定与
      // History.ets editMessage 一致 (F09 后收 Photo/Video/Document/Audio 四类)
      // R50 A6 (R49-L5 观察项 d): 白名单补 Audio — 与 F09 同款; 载荷走 editMessageMediaCaption
      // kind=3 Audio 分支 (TDLibService.ets:3345), 原缺 Audio → 落 editMessageText 必 400
      const ref = m.mediaFileRef;
      if (m.isMedia && ref !== undefined && ref.tdFileId > 0
        && (m.mediaType === MessageType.Photo || m.mediaType === MessageType.Video
          || m.mediaType === MessageType.Document || m.mediaType === MessageType.Audio)) {
        await TDLibService.getInstance().editMessageMediaCaption(this.chatId, m.id, this.editText,
          m.mediaType, ref.tdFileId, m.mediaWidth, m.mediaHeight, m.mediaDuration);
      } else {
        await TDLibService.getInstance().editMessageText(this.chatId, m.id, this.editText);
      }
      this.editing = undefined;
      await this.reload();
      this.getUIContext().getPromptAction().showToast({ message: rs('scheduled_edited', '已编辑') });
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: rs('action_failed', '操作失败') });
    }
  }

  private async removeOne(m: TGMessage): Promise<void> {
    this.getUIContext().getPromptAction().showDialog({
      title: rs('scheduled_delete', '删除定时消息'),
      message: rs('scheduled_delete_confirm', '确定取消这条定时发送？'),
      buttons: [
        // R28-FIX-N1: 按钮文案走 rs 资源化 (原裸中文字面量 en_US 不本地化)
        { text: rs('cancel', '取消'), color: $r('app.color.pc_text_secondary') },
        { text: rs('delete', '删除'), color: $r('app.color.pc_red') },
      ],
    }).then(async (res: promptAction.ShowDialogSuccessResponse) => {
      if (res.index === 1) {
        try {
          await TDLibService.getInstance().deleteScheduledMessages(this.chatId, [m.id]);
          this.messages = this.messages.filter((x: TGMessage): boolean => x.id !== m.id);
          this.ds.update(this.messages);
          this.getUIContext().getPromptAction().showToast({ message: rs('cancelled', '已取消') });
        } catch (e) {
          this.getUIContext().getPromptAction().showToast({ message: rs('action_failed', '操作失败') });
        }
      }
    });
  }

  build() {
    Stack() {
      PCPageShell({
        mode: 'back',
        title: rs('scheduled_title', '定时消息'),
        onBack: () => { this.onClose(); },
        contentContainer: 'plain',
        // 原根背景 pc_header (白) → contentBg 铺满内容视口 (scroll/plain 容器均支持)
        contentBg: $r('app.color.pc_header')
      }) {
        // 动态计数 (原顶栏标题): PCPageShell title 为静态属性, 计数下沉为内容区顶部一行
        Text(rs('scheduled_count_prefix', '定时消息 (') + String(this.messages.length) + ')')
          .fontSize(12)
          .fontColor($r('app.color.pc_text_secondary'))
          .width('100%')
          .padding({ left: 20, top: 10, bottom: 6 })

        if (this.loading) {
          Column() {
            // R28-FIX-N1: 加载文案走 rs 资源化 (原裸中文字面量 en_US 不本地化)
            Text(rs('loading', '加载中…')).fontSize(13).fontColor($r('app.color.pc_text_hint'))
          }
          .width('100%')
          .layoutWeight(1)
          .justifyContent(FlexAlign.Center)
        } else if (this.messages.length === 0) {
          Column() {
            Text(rs('scheduled_empty', '暂无定时消息')).fontSize(13).fontColor($r('app.color.pc_text_hint'))
            Text(rs('scheduled_hint', '长按发送按钮可设置定时发送'))
              .fontSize(11)
              .fontColor($r('app.color.pc_text_hint'))
              .margin({ top: 4 })
          }
          .width('100%')
          .layoutWeight(1)
          .justifyContent(FlexAlign.Center)
        } else {
          List() {
            LazyForEach(this.ds, (m: TGMessage) => {
              ListItem() {
                Row() {
                  Column() {
                    Text(this.preview(m))
                      .fontSize(13)
                      .fontColor($r('app.color.pc_text'))
                      .maxLines(2)
                      // 40 字截断不保证 2 行内放下 (预览列窄 + 右侧 4 个操作文字), 缺 ellipsis → 第 2 行硬裁
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                    Row() {
                      SymbolGlyph(SYM_CLOCK)
                        .fontSize(11)
                        .fontColor([$r('app.color.pc_text_secondary')])
                        .margin({ right: 6 })
                      Text(formatClock(m.date))
                        .fontSize(11)
                        .fontColor($r('app.color.pc_text_hint'))
                    }
                    .margin({ top: 3 })
                  }
                  .layoutWeight(1)
                  .alignItems(HorizontalAlign.Start)
                  // 文本或媒体 (Audio/Voice 无 caption 编辑能力, 隐藏) 可编辑
                  if (m.text.length > 0 || (m.isMedia && m.mediaType !== MessageType.Audio
                    && m.mediaType !== MessageType.Voice)) {
                    Text(rs('edit', '编辑'))
                      .fontSize(12)
                      .fontColor($r('app.color.pc_text_secondary'))
                      .margin({ left: 8 })
                      .onClick(() => { this.startEdit(m); })
                  }
                  Text(rs('scheduled_reschedule', '改期'))
                    .fontSize(12)
                    .fontColor($r('app.color.pc_text_secondary'))
                    .margin({ left: 8 })
                    .onClick(() => { this.reschedule(m); })
                  Text(rs('scheduled_send_now', '立即发送'))
                    .fontSize(12)
                    .fontColor($r('app.color.pc_accent'))
                    .margin({ left: 8 })
                    .onClick(() => { this.sendNow(m); })
                  Text(rs('cancel', '取消'))
                    .fontSize(12)
                    .fontColor($r('app.color.pc_red'))
                    .margin({ left: 8 })
                    .onClick(() => { this.removeOne(m); })
                }
                .width('100%')
                .padding({ left: 16, right: 16, top: 10, bottom: 10 })
              }
            }, (m: TGMessage) => String(m.id))
          }
          .layoutWeight(1)
          .divider({ strokeWidth: 0.5, color: $r('app.color.pc_divider') })
        }
      }

      // 文本编辑浮层 (TextArea)
      if (this.editing) {
        Column()
          .width('100%')
          .height('100%')
          .backgroundColor($r('app.color.pc_overlay'))
          .onClick(() => { this.editing = undefined; })
        Column() {
          Text(rs('scheduled_edit', '编辑定时消息'))
            .fontSize(16)
            .fontWeight(FontWeight.Bold)
            .fontColor($r('app.color.pc_text'))
            .margin({ bottom: 12 })

          TextArea({ text: this.editText, placeholder: rs('scheduled_input_hint', '输入新内容…') })
            .fontSize(14)
            .width('100%')
            .height(120)
            .borderRadius(8)
            .backgroundColor($r('app.color.pc_bg'))
            .onChange((v: string) => { this.editText = v; })

          Row({ space: 12 }) {
            Button(rs('cancel', '取消'))
              .fontSize(14)
              .height(36)
              .layoutWeight(1)
              .backgroundColor($r('app.color.pc_divider'))
              .fontColor($r('app.color.pc_text'))
              .onClick(() => { this.editing = undefined; })
            Button(rs('contact_save', '保存'))
              .fontSize(14)
              .height(36)
              .layoutWeight(1)
              .backgroundColor($r('app.color.pc_accent'))
              .fontColor(Color.White)
              .onClick(() => { this.saveEdit(); })
          }
          .width('100%')
          .margin({ top: 12 })
        }
        .width(300)
        .padding(20)
        .borderRadius(12)
        .backgroundColor($r('app.color.pc_header'))
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor($r('app.color.pc_header'))
  }
}

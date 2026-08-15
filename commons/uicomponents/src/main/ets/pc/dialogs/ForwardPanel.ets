import { TDLibService, rs, UiStore } from '@tgoh/core';
import { TGDialog, TGMessage } from '@tgoh/core';
import { Dialogs } from '@tgoh/core';
import { History } from '@tgoh/core';
import { PCAvatar } from '../common/PCAvatar';
import { SYM_ALARM } from '../common/PCSymbols';
import { PCDialogPickList } from '../common/PCDialogPickList';
import { ForwardScheduleOptions } from './ForwardScheduleOptions';
import { SavedTagsPicker } from './SavedTagsPicker';

/**
 * 转发目标选择面板 (1:1 参照 Android ShareActivity / ForwardTargetChooser)
 * 显示会话列表 → 选择目标 → forwardMessages
 */

@ComponentV2
export struct ForwardPanel {

  @Param onClose: () => void = () => {};
  /** 转发完成回调 (批量转发成功且面板未被宿主关闭后触发; 默认空实现, 供宿主退出多选态等) */
  @Param onDone: () => void = () => {};
  @Param fromChatId: number = 0;
  @Param messageIds: number[] = [];
  @Local dialogs: TGDialog[] = [];
  /** X.6: 隐藏原发送者 (send_copy, tdesktop 转发选项) */
  @Local hideSender: boolean = false;
  /** 去除媒体标题 (remove_caption, tdesktop 转发选项) */
  @Local removeCaption: boolean = false;
  /** 多选勾选的目标会话 id 集合 (PC MultiSelect 批量转发) */
  @Local selectedIds: Set<number> = new Set<number>();
  /** 附加评论 (默认收起, 发送时作为独立文本消息追加到目标会话) */
  @Local comment: string = '';
  @Local commentExpanded: boolean = false;
  /** 静音发送 (forwardMessages options.disable_notification, 默认关) */
  @Local silent: boolean = false;
  /** 定时发送时间 (unix 秒, 0=即时发送) */
  @Local scheduledAt: number = 0;
  /** 定时时间展示标签 (今天 14:00 等) */
  @Local scheduleLabel: string = '';
  /** 定时快捷选项展开 */
  @Local scheduleExpanded: boolean = false;
  /** 转发进行中守卫 (防双击重复转发同一批消息) */
  @Local busy: boolean = false;
  /** 标签选择器浮层 (24c: 转发到收藏夹成功后弹出, 简化 PC SelfForwardsTagger) */
  @Local showTagPicker: boolean = false;
  /** 面板已销毁 (宿主遮罩可能在转发中关闭面板; 完成后不再 select 切会话) */
  private destroyed: boolean = false;
  /** 当前账号 id (getMe 缓存, 用于识别收藏夹目标; 0=未就绪, 退化为无标签选择) */
  private myId: number = 0;
  /** 转发到收藏夹后的新消息 id (标签应用目标; 仅随 showTagPicker 一起写入, @Local 保持可追踪) */
  @Local pendingTagMsgIds: number[] = [];
  /** 收藏夹会话 id (self chat; 同上) */
  @Local savedChatId: number = 0;

  /** 会话列表变更回调 (订阅 Dialogs.onChanged, 列表加载完成/新会话到达时刷新;
   *  过滤由 PCDialogPickList 内部 @Monitor dialogs 保持, 列表不瞬闪回全量) */
  private onChangeCb: (dialogs: TGDialog[]) => void = (dialogs: TGDialog[]) => {
    // 引用去重: Dialogs.sort 每次返回新 slice, 同引用跳过, 防列表每 250ms 全量重建滚动跳变
    if (dialogs === this.dialogs) return;
    this.dialogs = dialogs;
  };

  aboutToAppear(): void {
    this.loadDialogs();
    this.loadMyId();
    Dialogs.getInstance().onChanged(this.onChangeCb);
  }

  aboutToDisappear(): void {
    this.destroyed = true;
    Dialogs.getInstance().removeListener(this.onChangeCb);
  }

  private async loadDialogs(): Promise<void> {
    const d = Dialogs.getInstance();
    // 会话列表未加载时先触发 load (getList 只是快照, 空快照下面板无兜底会一直空白)
    if (d.getList().length === 0) {
      try {
        await d.load();
      } catch (e) {
        // 加载失败保持现状, onChanged 到达后仍会刷新
      }
    }
    this.dialogs = d.getList();
  }

  /** 缓存当前账号 id (getMe 直调; 失败保持 0 → 收藏夹目标无法识别, 标签选择器不弹出) */
  private async loadMyId(): Promise<void> {
    try {
      const me = await TDLibService.getInstance().getMe() as Record<string, Object>;
      this.myId = (me['id'] as number) ?? 0;
    } catch (e) {
      this.myId = 0;
    }
  }

  /** 行点击切换勾选 (PC MultiSelect) */
  private toggleSelect(target: TGDialog): void {
    const next = new Set<number>(this.selectedIds);
    if (next.has(target.id)) {
      next.delete(target.id);
    } else {
      next.add(target.id);
    }
    this.selectedIds = next;
  }

  /** 批量转发到勾选的多个会话 (原点击即转发单个, 改勾选+确认) */
  private async forwardSelected(): Promise<void> {
    if (this.busy) {
      // 发送中守卫: 防双击重复转发 (同一批消息发送两次)
      return;
    }
    // chat_id 可为负 (TDLib 群/频道为负 id), <=0 会误拦从群转发; 仅 0 视为非法
    if (this.messageIds.length === 0 || this.fromChatId === 0) {
      this.getUIContext().getPromptAction().showToast({ message: rs('forward_no_msg', '转发失败: 无消息') });
      this.onClose();
      return;
    }
    const targets = this.dialogs.filter((d: TGDialog) => this.selectedIds.has(d.id));
    if (targets.length === 0) {
      this.getUIContext().getPromptAction().showToast({ message: rs('forward_need_target', '请选择要转发的会话') });
      return;
    }
    this.busy = true;
    let ok = 0;
    const comment = this.comment.trim();
    // 静音/定时发送选项 (静音=disable_notification, 定时=scheduling_state)
    const silent = this.silent;
    const scheduleTs = this.scheduledAt;
    // 转发到收藏夹 (self chat) 后的新消息 id 集合 (24c 标签选择器应用目标)
    const savedMsgIds: number[] = [];
    for (const t of targets) {
      try {
        if (t.id === this.myId) {
          // 收藏夹目标: 直调取返回新消息 id (forwardMessages 返回 messages[], 供打标签);
          // 定时转发到收藏夹 (消息未实际发出) 时不收集 id, 标签选择器不弹出 (简化, 注释见 24c)
          const ids: number[] = scheduleTs > 0 ? [] : await this.forwardWithOptions(t.id, silent, scheduleTs);
          savedMsgIds.push(...ids);
        } else if (scheduleTs > 0 || silent) {
          // 带发送选项的转发 (静音/定时; TDLib forwardMessages 的 options 直传, 不走 History 默认封装)
          await this.forwardWithOptions(t.id, silent, scheduleTs);
        } else {
          // 即时转发保持原主流程 (History 封装; 返回 false 视为失败, 走 catch 不计数)
          const fwdOk: boolean = await History.getInstance().forwardMessages(this.fromChatId, this.messageIds, t.id, this.hideSender, this.removeCaption);
          if (!fwdOk) {
            throw new Error('forward failed');
          }
        }
        // 转发成功即计数 (评论发送独立 try, 失败不影响转发结果计数)
        ok++;
      } catch (e) {
        // 单个转发失败继续下一个 (评论随转发跳过)
        continue;
      }
      // 附加评论 — TDLib forwardMessages 无 comment 参数, 评论非空时转发后追加发送一条文本消息到目标会话
      // 静音/定时时评论与转发保持一致 (sendMessage 带 scheduleDate/disableNotification)
      if (comment.length > 0) {
        try {
          await TDLibService.getInstance().sendMessage(t.id, comment, 0, scheduleTs, silent);
        } catch (e) {
          // 评论失败仅提示, 不影响"已转发到 N 个会话"计数
          // P1: await 后面板可能已被宿主关闭, getUIContext 已失效, 先判 destroyed 再弹 toast
          if (!this.destroyed) {
            this.getUIContext().getPromptAction().showToast({ message: rs('forward_comment_failed', '评论发送失败') });
          }
        }
      }
    }
    if (ok === 0) {
      // 全部目标转发失败: 提示失败且不关闭面板, 允许重试
      // P1: 转发循环 await 期间面板可能被宿主关闭, destroyed 后不再触碰 UI
      if (!this.destroyed) {
        this.getUIContext().getPromptAction().showToast({ message: rs('forward_failed', '转发失败') });
      }
      this.busy = false;
      return;
    }
    if (!this.destroyed) {
      // P1: 面板销毁后异步回调不再弹 toast (getUIContext 已失效); 下方 select/onClose 收尾原本已被 destroyed 守卫
      this.getUIContext().getPromptAction().showToast({ message: rs('forward_done', '已转发到 %1$d 个会话', ok) });
    }
    // 收藏夹转发成功且面板存活: 弹出标签选择器 (24c), 原收尾 (select/onClose/onDone) 延迟到选择器关闭
    if (savedMsgIds.length > 0 && !this.destroyed) {
      this.savedChatId = this.myId;
      this.pendingTagMsgIds = savedMsgIds;
      this.busy = false;
      this.showTagPicker = true;
      return;
    }
    if (!this.destroyed) {
      // P0 打开链 (契约 §4.2): 切目标会话走唯一入口 UiStore.openChat — generation 自增 →
      // 中栏 @Monitor('uiStore.generation') 重开 (同目标重复转发也生效); Dialogs.select 保留
      // 同步左栏高亮/InfoPanel (select fanout 双向对齐见 MainWindow.onChangeCb, 此时两源已一致,
      // 不再走 'fanout-sync' 回填路径)
      UiStore.getInstance().openChat(targets[0].id, undefined, 'forward');
      Dialogs.getInstance().select(targets[0].id);
      // 面板若已被宿主遮罩关闭 (destroyed), 不再 onClose/onDone, 防转发回调打断用户当前操作
      this.onClose();
      // 通知宿主转发完成 (默认空实现; 接线方退出多选态, 见 B2-16)
      this.onDone();
    }
    this.busy = false;
  }

  /** 标签选择器关闭后的收尾 (24c: 切收藏夹会话 + 关面板 + 通知宿主) */
  private finishForwardWithTags(): void {
    this.showTagPicker = false;
    if (this.destroyed) {
      return;
    }
    // P0 打开链 (契约 §4.2): 切收藏夹会话同走唯一入口 (与 forwardSelected 收尾同款)
    UiStore.getInstance().openChat(this.savedChatId, undefined, 'forward:tags');
    Dialogs.getInstance().select(this.savedChatId);
    this.onClose();
    this.onDone();
  }

  /** 带发送选项的转发 (静音/定时; R56 C16 收敛至 TDLibService.forwardMessages 封装
   *  silent/scheduleTs 参数, 载荷本层组装不再自拼)
   *  返回转发后新消息 id 列表 (24c: 收藏夹目标的标签应用目标; 非收藏夹调用方忽略) */
  private async forwardWithOptions(toChatId: number, silent: boolean, scheduleTs: number): Promise<number[]> {
    const td = TDLibService.getInstance();
    // 批量转发防 TDLib 400 (R2-C07): forwardMessages 要求 message_ids 严格递增 (td_api.tl:12092),
    // 封装内部已 slice 排序 (不修改源数组); 此处仍传原始 ids, 排序由封装承担
    const res = await td.forwardMessages(this.fromChatId, this.messageIds, toChatId,
      this.hideSender, this.removeCaption, silent, scheduleTs) as Record<string, Object>;
    // forwardMessages 返回 messages[] (td_api.h:12092); 取新消息 id 供标签选择器应用
    const msgs = (res['messages'] ?? []) as Record<string, Object>[];
    return msgs.map((m: Record<string, Object>): number => Number(m['id'] ?? 0)).filter((id: number): boolean => id > 0);
  }

  /** 按 messageIds 反查所选消息 (当前会话本地历史; 会话不匹配或未命中返回空, 显隐条件退化为不显示) */
  private selectedMsgs(): TGMessage[] {
    if (this.fromChatId !== History.getInstance().getDialogId()) {
      return [];
    }
    const idSet: Set<number> = new Set<number>(this.messageIds);
    return History.getInstance().getMessages().filter((m: TGMessage): boolean => idSet.has(m.id));
  }

  /** 跨会话转发 (源会话非当前会话): 本地历史无源消息, 无法判断发送者/媒体标题, 选项不可用 */
  private isCrossChat(): boolean {
    return this.fromChatId !== History.getInstance().getDialogId();
  }

  /** "隐藏发送者名称" 显隐 (PC: 多发送者或含转发才显示) */
  private canHideSenders(): boolean {
    const msgs = this.selectedMsgs();
    if (msgs.length === 0) {
      return false;
    }
    for (const m of msgs) {
      if (m.fwdFrom !== undefined) {
        return true;
      }
    }
    const senders: Set<number> = new Set<number>();
    for (const m of msgs) {
      senders.add(m.fromId);
    }
    return senders.size > 1;
  }

  /** "去除媒体标题" 显隐 (PC: 所选消息含带标题的媒体才显示) */
  private canRemoveCaption(): boolean {
    for (const m of this.selectedMsgs()) {
      if (m.mediaCaption.trim().length > 0) {
        return true;
      }
    }
    return false;
  }

  /** 会话行内容 (PCDialogPickList 行槽; 勾选/定时标记读父状态, 悬停高亮在骨架内) */
  @Builder
  ForwardRow(d: TGDialog) {
    Row() {
      // 多选勾选框
      // 图标: ☑/☐ 为复选框字符, 保留文本
      Text(this.selectedIds.has(d.id) ? '☑' : '☐')
        .fontSize(16)
        .fontColor(this.selectedIds.has(d.id) ? $r('app.color.pc_accent') : $r('app.color.pc_text_hint'))
        .width(24)
      PCAvatar({ dialogId: d.id, title: d.title, avatarSize: 36 })
      Column() {
        Text(d.title)
          .fontSize(14)
          .fontColor($r('app.color.pc_text'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .layoutWeight(1)
      .margin({ left: 10 })
      .alignItems(HorizontalAlign.Start)
      // 定时转发的目标会话行显示 ⏰ 标记 (P2 契约 §2.2: 条件渲染用 if/else 替代 Visibility.None)
      if (this.scheduledAt > 0 && this.selectedIds.has(d.id)) {
        SymbolGlyph(SYM_ALARM)
          .fontSize(12)
          .margin({ left: 6 })
      }
    }
    .width('100%')
    .height(52)
    .padding({ left: 16, right: 16 })
  }

  build() {
    Column() {
      // 顶栏
      Row() {
        Text(rs('forward_to', '转发到…'))
          .fontSize(16)
          .fontWeight(FontWeight.Medium)
          .layoutWeight(1)
        Text('✕')
          .fontSize(18)
          .fontColor($r('app.color.pc_text_secondary'))
          .onClick(() => { if (!this.busy) { this.onClose(); } })
          .accessibilityText(rs('close', '关闭'))
      }
      .width('100%')
      .height(52)
      .padding({ left: 16, right: 16 })

      // 转发选项 (tdesktop: 隐藏发送者名称 + 去除媒体标题)
      // 按 PC 规则显隐 — 多发送者/含转发才显示"隐藏发送者", 含带标题媒体才显示"去除媒体标题"; 默认均不勾选
      Column() {
        // 跨会话转发: 本地历史无源消息, 显隐条件无从判断, 显式提示而非静默失效 (isCrossChat 时 canHideSenders/canRemoveCaption 恒 false)
        if (this.isCrossChat()) {
          Text(rs('forward_crosschat_unavail', '跨会话转发: 隐藏发送者 / 去除媒体标题选项不可用'))
            .fontSize(12)
            .fontColor($r('app.color.pc_text_hint'))
            .width('100%')
            .height(32)
            .padding({ left: 16, right: 16 })
        }
        if (this.canHideSenders()) {
          Row() {
            // 图标: ☑/☐ 为复选框字符, 保留文本
            Text(this.hideSender ? '☑' : '☐')
              .fontSize(16)
              .fontColor(this.hideSender ? $r('app.color.pc_accent') : $r('app.color.pc_text_hint'))
              .width(24)
            Text(rs('forward_hide_sender', '隐藏发送者名称'))
              .fontSize(13)
              .fontColor($r('app.color.pc_text'))
              .layoutWeight(1)
          }
          .width('100%')
          .height(36)
          .padding({ left: 16, right: 16 })
          .onClick(() => {
            this.hideSender = !this.hideSender;
          })
        }
        if (this.canRemoveCaption()) {
          Row() {
            // 图标: ☑/☐ 为复选框字符, 保留文本
            Text(this.removeCaption ? '☑' : '☐')
              .fontSize(16)
              .fontColor(this.removeCaption ? $r('app.color.pc_accent') : $r('app.color.pc_text_hint'))
              .width(24)
            Text(rs('forward_remove_caption', '去除媒体标题'))
              .fontSize(13)
              .fontColor($r('app.color.pc_text'))
              .layoutWeight(1)
          }
          .width('100%')
          .height(36)
          .padding({ left: 16, right: 16 })
          .onClick(() => {
            this.removeCaption = !this.removeCaption;
          })
        }
      }

      // 会话列表 (PCDialogPickList: 搜索 + 过滤 + LazyForEach 懒加载, 千会话面板不卡)
      // 行内容在下方 ForwardRow (勾选/定时标记读父状态), 点击走 toggleSelect
      PCDialogPickList({
        dialogs: this.dialogs,
        onPick: (d: TGDialog) => { this.toggleSelect(d); },
        rowBuilder: (d: TGDialog) => { this.ForwardRow(d); }
      })
      .layoutWeight(1)

      // 附加评论 (底部常显可选展开的行; 展开后输入, 发送时追加到每个目标会话)
      Column() {
        if (this.commentExpanded) {
          Row() {
            Text(rs('forward_comment', '附加评论'))
              .fontSize(13)
              .fontColor($r('app.color.pc_text'))
              .layoutWeight(1)
            Text(rs('collapse', '收起'))
              .fontSize(13)
              .fontColor($r('app.color.pc_text_secondary'))
              .onClick(() => { this.commentExpanded = false; })
          }
          .width('100%')
          .height(32)
          .padding({ left: 16, right: 16 })
          TextArea({ placeholder: rs('forward_comment_hint', '添加评论…'), text: this.comment })
            .height(40)
            .fontSize(14)
            .borderRadius(8)
            .backgroundColor($r('app.color.pc_bg'))
            .margin({ left: 16, right: 16, bottom: 4 })
            .onChange((v: string) => { this.comment = v; })
        } else {
          Row() {
            // 图标: ✎/➕ 评论 为图标+文案行, 保留
            Text(this.comment.trim().length > 0 ? rs('forward_comment_edit', '✎ 评论') : rs('forward_comment_add', '➕ 评论'))
              .fontSize(13)
              .fontColor($r('app.color.pc_text_secondary'))
          }
          .width('100%')
          .height(32)
          .padding({ left: 16, right: 16 })
          .onClick(() => { this.commentExpanded = true; })
        }
      }

      // 底部发送选项 (静音发送 + 定时发送)
      Column() {
        // 静音发送 (options.disable_notification, 默认关)
        Row() {
          // 图标: ☑/☐ 为复选框字符, 保留文本
          Text(this.silent ? '☑' : '☐')
            .fontSize(16)
            .fontColor(this.silent ? $r('app.color.pc_accent') : $r('app.color.pc_text_hint'))
            .width(24)
          Text(rs('schedule_silent', '静音发送'))
            .fontSize(13)
            .fontColor($r('app.color.pc_text'))
            .layoutWeight(1)
        }
        .width('100%')
        .height(36)
        .padding({ left: 16, right: 16 })
        .onClick(() => { this.silent = !this.silent; })

        // 定时发送 (入口/快捷 2x2/自定义时间/取消已拆到 ForwardScheduleOptions, 状态上抛回调落回)
        ForwardScheduleOptions({
          scheduledAt: this.scheduledAt,
          label: this.scheduleLabel,
          expanded: this.scheduleExpanded,
          onPick: (ts: number, label: string) => {
            this.scheduledAt = ts;
            this.scheduleLabel = label;
            this.scheduleExpanded = false;
          },
          onCancel: () => {
            this.scheduledAt = 0;
            this.scheduleLabel = '';
            this.scheduleExpanded = false;
          },
          onToggleExpanded: () => {
            this.scheduleExpanded = !this.scheduleExpanded;
          }
        })
      }

      // 批量转发确认按钮 (勾选 ≥1 时显示)
      if (this.selectedIds.size > 0) {
        // 图标: ⏰ 定时标记 为拼进 Button 的字符串前缀, 保留
        Button((this.scheduledAt > 0 ? '⏰ ' : '') + rs('forward_to_n', '转发到 %1$d 个会话', this.selectedIds.size))
          .width('100%')
          .height(44)
          .backgroundColor($r('app.color.pc_accent'))
          .fontSize(15)
          .margin({ left: 16, right: 16, bottom: 12, top: 8 })
          .enabled(!this.busy)
          .onClick(() => { this.forwardSelected(); })
      }

      // 标签选择器浮层 (24c: 转发到收藏夹成功后覆盖面板; 关闭后走 finishForwardWithTags 收尾)
      // P3 (第 6 波): ForwardPanel 由宿主 bindSheet 承载, Sheet 系统遮罩即唯一遮罩层 —
      // 原内层全屏 pc_overlay 仅加深面板底色, 移除 (SavedTagsPicker 自带居中卡片容器,
      // 与 SavedTagsPicker.ets 第 5 波同款清理); hitTestBehavior(Block) 保留原遮罩的
      // 拦截语义: 选择器打开时面板下层 (转发列表/按钮) 不可点, 跳过选择走卡片 ✕ (onClose)
      if (this.showTagPicker) {
        Stack() {
          SavedTagsPicker({
            savedChatId: this.savedChatId,
            messageIds: this.pendingTagMsgIds,
            onClose: () => { this.finishForwardWithTags(); },
            onDone: () => { this.finishForwardWithTags(); }
          })
        }
        .width('100%')
        .height('100%')
        .position({ x: 0, y: 0 })
        .hitTestBehavior(HitTestMode.Block)
      }
    }
    .width('92%')
    .constraintSize({ maxWidth: 400 })
    .height(560)
    .constraintSize({ maxHeight: '85%' })
    .backgroundColor($r('app.color.pc_header'))
    .borderRadius(12)
    .shadow({ radius: 32, color: $r('app.color.pc_shadow') })
    .clip(true)
  }
}

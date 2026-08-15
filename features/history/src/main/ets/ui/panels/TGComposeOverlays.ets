/**
 * 输入栏浮层组 (从 Composer.build 抽出)
 *
 * 职责: 输入栏上方的联想/调度浮层集合 —— 定时发送 (bindSheet 窗口级 Sheet)、@提及 (TGMentionPanel)、
 * emoji 短码联想 (TGEmojiSuggest)、hashtag 联想 (TGHashtagSuggest)、贴纸建议 (TGStickerSuggest)、
 * Inline bot 结果 (TGInlineBotPanel)。各浮层显隐与数据由 Composer 持有, 交互经 onXxx 回调上抛。
 * 组件仅按序渲染 —— 顺序与原 Composer 内联一致, 保证 Stack 内 z 轴层级不变。
 * 投票面板 (TGPollComposer) 不在本组件 — 由 HistoryPanel 在聊天区根 Stack 条件渲染
 * (HistoryPanel.ets:4281, 组件内自持 bindSheet), Composer 仅持显隐;
 * 视频剪辑 (VideoTrimmer) 已不在 Composer — 单视频剪辑入口已移除 (ComposerAttach.trimUnavailable 恒 true),
 * 原面板文件 pc/media/VideoTrimmer.ets 已随入口一并删除。
 *
 * 承载形态 (P1/P2 重构, 契约 REFACTOR §2.1.A / §3 #2#4#10 / §3.11):
 * - 定时发送 → bindSheet 窗口级 Sheet (发送长按 → TGSendMenu「定时发送」→ Composer.showSchedule):
 *   系统弹层承载, 与挂载点 (0 高锚) 尺寸/位置无关; 遮罩外点击/下滑/✕/选中均收起,
 *   onDisappear 复位本组件全部 @Local 并上抛 onScheduleClose 同步 Composer, 二次打开无残留。
 *   原 SchedulePanel (pc/history/SchedulePanel.ets) 内部为「全屏遮罩 + 负偏移 position」设计
 *   (专为 0 高 Stack 锚点打造, 遮罩依赖窗口实测高), 内容入 Sheet 即被裁切不可复用 →
 *   面板内容在本文件内自包含重建 (scheduleSheetBuilder, 档位/静音/自定义链路与旧面板逐行对应);
 *   SchedulePanel.ets 已删除 (第 4 波收尾清理), 无死代码遗留。
 *   Sheet 形态 (契约 §2.1.A): 手机 detents 半屏/全屏; 平板/2in1 SheetType.CENTER 固定宽
 *   380vp (360-420vp 区间) — 见 scheduleSheetOptions()。
 * - 其余 5 个联想浮层 (mention/emoji 短码/hashtag/贴纸建议/inline): 输入联动锚定浮层
 *   (autocomplete 语义, tdesktop 同款), 保留 Stack + position 锚定 — 根显式 clip(false)
 *   防裁切, 已稳定显示; 根容器在任一浮层可见时给出真实高度 (overlayHostHeight()),
 *   「0 高父容器承载可见框」清零 (契约 §3 #4 / §3.11); 本组件在 Composer 中为 position
 *   绝对定位 (Composer.ets:3852, 脱离流式布局), 高度不参与输入区 Column 尺寸, 无塌陷风险。
 *
 * 定位约束 (仅联想浮层): 各浮层子组件以 .position() 相对父容器左上角绝对定位 (如 y: -62 浮于输入框上方),
 * 锚点 = 根容器左上角; 根容器 (100% 宽, 见 build 尾部) 在父级 Column 中流式顶边 =
 * 输入行 (TGComposePanel) 底边, 故以 .offset() 整体上移输入行高 (64 = TextArea minHeight 44 +
 * 行内 padding 20) 修正锚点到输入行顶 — 与 TGMediaPanels 同款, 否则浮层底会落进输入行内
 * 盖住整条输入行 (TGMentionPanel/TGEmojiSuggest/TGHashtagSuggest/TGStickerSuggest/
 * TGInlineBotPanel 共 5 个浮层均受此锚点约束)。position 子浮层可越界渲染
 * (根显式 clip(false) 防裁剪);
 * 根容器设置 HitTestMode.Transparent 保证空区域点击透传至下方输入行, 子组件正常响应。
 * (注: Composer.ets:3852 以 .position 把本组件锚定在输入行顶, 组件已脱离 Column 流式布局,
 * offset(-64) 与 Composer 侧 +64 抵消后锚点 = 输入行顶; 根容器高度见 overlayHostHeight,
 * 承载可见框时非 0 高, 不参与输入区尺寸。)
 *
 * props: showXxx 显隐 + 各浮层数据 + onXxx 选择/加载回调 (详见各字段注释)。
 */
import { TGUser, InlineBotItem, rs } from '@tgoh/core';
import { StickerItem } from '@tgoh/core';
import { SYM_CLOCK, SYM_ALARM, SYM_BELL_SLASH } from '@tgoh/uicomponents';
import { deviceInfo } from '@kit.BasicServicesKit';
import { TGMentionPanel } from './TGMentionPanel';
import { TGEmojiSuggest } from './TGSuggestPanel';
import { TGHashtagSuggest } from './TGSuggestPanel';
import { TGStickerSuggest } from './TGStickerSuggest';
import { TGInlineBotPanel } from './TGInlineBotPanel';

@ComponentV2
export struct TGComposeOverlays {
  // 定时发送面板
  @Param showSchedule: boolean = false;
  @Param onScheduleClose: () => void = () => {};
  @Param onSchedulePick: (unixSeconds: number, label: string, silent: boolean) => void = () => {};
  // 定时发送双校验拦截回调 (慢速模式倒计时/会话写权限受限; 由 Composer 注入, 在档位/自定义
  // 选中前调用, 未注入默认放行, 发送侧兜底)
  @Param slowModeBlocked: () => boolean = () => false;
  @Param isWriteRestricted: () => boolean = () => false;
  // @提及成员浮层
  @Param showMention: boolean = false;
  @Param mentionMembers: TGUser[] = [];
  @Param onMentionPick: (u: TGUser) => void = () => {};
  // emoji 短码联想浮层
  @Param showEmojiSuggest: boolean = false;
  @Param emojiSuggestions: string[] = [];
  @Param emojiQuery: string = '';
  @Param onEmojiSuggestPick: (e: string) => void = () => {};
  // hashtag 联想浮层
  @Param showHashtag: boolean = false;
  @Param hashtagTags: string[] = [];
  @Param onHashtagPick: (tag: string) => void = () => {};
  // 贴纸建议横条
  @Param showSticker: boolean = false;
  @Param stickerItems: StickerItem[] = [];
  @Param onStickerPick: (item: StickerItem) => void = () => {};
  // Inline bot 结果浮层
  @Param showInline: boolean = false;
  @Param inlineItems: InlineBotItem[] = [];
  @Param inlineLoading: boolean = false;
  @Param inlineHasMore: boolean = false;
  @Param onInlinePick: (item: InlineBotItem) => void = () => {};
  @Param onInlineLoadMore: () => void = () => {};

  /** 定时面板静音发送开关 (disable_notification 透传; 一次性语义: Sheet 关闭/选中后复位, 防残留) */
  @Local scheduleSilent: boolean = false;

  /** 快捷档位 (1 小时后 / 今晚 21:00 / 明早 9:00 / 明天 21:00; 与旧 SchedulePanel.scheduleOptions 同表) */
  private scheduleOptions(): number[] {
    const now: number = Math.floor(Date.now() / 1000);
    const list: number[] = [];
    // 1 小时后
    list.push(now + 3600);
    // 今晚 21:00 (若已过则明天)
    list.push(this.nextAt(21, 0));
    // 明早 9:00
    list.push(this.nextAtAfter(9, 0, 1));
    // 明天 21:00
    list.push(this.nextAtAfter(21, 0, 1));
    return list;
  }

  /** 下一个 HH:mm (今天若已过则明天) */
  private nextAt(hour: number, minute: number): number {
    return this.nextAtAfter(hour, minute, 0);
  }

  private nextAtAfter(hour: number, minute: number, daysLater: number): number {
    const d = new Date();
    d.setDate(d.getDate() + daysLater);
    d.setHours(hour, minute, 0, 0);
    let t = Math.floor(d.getTime() / 1000);
    if (daysLater === 0 && t < Math.floor(Date.now() / 1000)) {
      t += 86400;
    }
    return t;
  }

  /** 档位文案 (今天/明天/月日, 与旧 SchedulePanel.fmt 同实现) */
  private fmt(t: number): string {
    const d = new Date(t * 1000);
    const hh: string = d.getHours() < 10 ? '0' + d.getHours() : String(d.getHours());
    const mm: string = d.getMinutes() < 10 ? '0' + d.getMinutes() : String(d.getMinutes());
    const today = new Date();
    if (d.getDate() === today.getDate() && d.getMonth() === today.getMonth()) {
      return rs('today', '今天 ') + hh + ':' + mm;
    }
    const tomorrow = new Date();
    tomorrow.setDate(tomorrow.getDate() + 1);
    if (d.getDate() === tomorrow.getDate() && d.getMonth() === tomorrow.getMonth()) {
      return rs('tomorrow', '明天') + ' ' + hh + ':' + mm;
    }
    return (d.getMonth() + 1) + rs('unit_month', '月') + d.getDate() + rs('unit_day', '日') + ' ' + hh + ':' + mm;
  }

  /** 档位/自定义选中: 慢速/写权限双校验 (与旧 SchedulePanel.pick 同链) → 上抛 → 复位静音并收 Sheet。
   *  注意: Composer.onSchedulePick 成功/失败均不复位 showSchedule (失败留面板重试), 收 Sheet 由
   *  本处负责 (onScheduleClose → Composer.showSchedule=false), 与旧面板「选中即关」行为一致 */
  private schedulePick(t: number): void {
    // 定时路径补慢速/写权限校验 (参照普通发送路径 doSend: 倒计时中/被禁言均拦截, 防定时绕过发送限制)
    if (this.slowModeBlocked()) return;
    if (this.isWriteRestricted()) {
      this.getUIContext().getPromptAction().showToast({ message: rs('no_send_permission', '您暂无发送权限') });
      return;
    }
    // 透传静音开关状态
    this.onSchedulePick(t, this.fmt(t), this.scheduleSilent);
    // 定时发送后静音复位 (一次性语义, 与普通发送 silentSend 复位行为一致)
    this.scheduleSilent = false;
    this.onScheduleClose();
  }

  /** 自定义精确时间 (日期选择 → 时间选择 → 发送; 与旧 SchedulePanel.showCustomPicker 同链同校验) */
  private showScheduleCustomPicker(): void {
    const now = new Date();
    const start = new Date(Date.now() - 86400 * 1000);
    const end = new Date(Date.now() + 365 * 86400 * 1000);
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
            this.schedulePick(ts);
          }
        });
      }
    });
  }

  /** 平板/2in1 判断 (deviceInfo 设备类型; 手机恒 detents 形态, 契约 §2.1.A;
   *  同模块惯例见 TGMediaPanels / TGPollComposer / TGSendAsButton / SendLocationPanel) */
  private isTabletOr2in1(): boolean {
    const t: string = deviceInfo.deviceType;
    return t === 'tablet' || t === '2in1';
  }

  /** 定时发送 Sheet 形态 (契约 §2.1.A): 手机 detents 半屏/全屏 (第 2 波既定形态, 保持兼容);
   *  平板/2in1 SheetType.CENTER 固定宽 380vp (契约 360-420vp 区间) + 定高 300
   *  (内容 ~278vp: 标题 26 + 档位/自定义/静音 6 行 ×40 + 上下 padding 12, 300 含余量)。
   *  关闭路径统一: 遮罩外点击/下滑/✕/选中 → 弹层收起 → onDisappear 复位全部 @Local
   *  并上抛 onScheduleClose 同步 Composer, 二次打开全新状态 (契约 §3 #10) */
  private scheduleSheetOptions(): SheetOptions {
    if (this.isTabletOr2in1()) {
      return {
        preferType: SheetType.CENTER,
        width: 380,
        height: 300,
        showClose: true,
        dragBar: true,
        onDisappear: () => {
          this.scheduleSilent = false;
          this.onScheduleClose();
        }
      };
    }
    return {
      detents: [SheetSize.MEDIUM, SheetSize.LARGE],
      showClose: true,
      dragBar: true,
      onDisappear: () => {
        this.scheduleSilent = false;
        this.onScheduleClose();
      }
    };
  }

  /** 根容器高度 (vp): 任一联想浮层可见 → 非 0 真实高度, 「0 高父容器承载可见框」清零
   *  (契约 §3 #4 / §3.11); 全部收起 → 0。取 300 = 5 个浮层向上伸展的最大范围覆盖值
   *  (inline 280 为最大: rowHeight ≤240 + 加载更多 34 + 间隙 6; mention ≤220+6、
   *  emoji/hashtag ≤180+6、sticker 56+6 均 ≤280)。高度值不影响浮层渲染 (子组件均为
   *  position 绝对定位 + 固定尺寸, 越界由 clip(false) 承载), 仅为「父容器非 0 高」承载语义;
   *  本组件在 Composer 中 position 绝对定位 (Composer.ets:3852) 脱离流式布局,
   *  高度不参与输入区 Column 尺寸, 消息区无塌陷。若未来改为流式挂载, 该高度会占据布局空间,
   *  需改回 0 或改用 Sheet 承载。 */
  private overlayHostHeight(): number {
    if (!this.showMention && !this.showEmojiSuggest && !this.showHashtag && !this.showSticker && !this.showInline) {
      return 0;
    }
    return 300;
  }

  /** 定时发送 Sheet 内容 (自包含面板列; 遮罩/拖拽条/关闭钮由 bindSheet 系统承载) */
  @Builder
  scheduleSheetBuilder() {
    Column() {
      Text(rs('schedule_send', '定时发送'))
        .fontSize(12)
        .fontColor($r('app.color.pc_text_hint'))
        .width('100%')
        .padding({ left: 14, top: 10, bottom: 4 })

      // 快捷档位 (固定 4 项短列表 → ForEach 合规, 契约 §2.1.D; key=时间戳稳定)
      ForEach(this.scheduleOptions(), (t: number) => {
        Row() {
          SymbolGlyph(SYM_CLOCK).fontSize(14)
          Text(this.fmt(t))
            .fontSize(14)
            .fontColor($r('app.color.pc_text'))
            .margin({ left: 10 })
          Blank()
        }
        .width('100%')
        .height(40)
        .padding({ left: 14, right: 14 })
        .onClick(() => { this.schedulePick(t); })
      }, (t: number) => String(t))

      // 自定义时间 (PC ScheduleBox 精确日期时间; 系统日期/时间选择弹窗链)
      Row() {
        SymbolGlyph(SYM_ALARM).fontSize(14)
        Text(rs('schedule_custom', '自定义时间'))
          .fontSize(14)
          .fontColor($r('app.color.pc_accent'))
          .margin({ left: 10 })
        Blank()
      }
      .width('100%')
      .height(40)
      .padding({ left: 14, right: 14 })
      .onClick(() => { this.showScheduleCustomPicker(); })

      // 静音发送开关 (disable_notification 透传, 默认关; 一次性语义, 关闭/选中后复位)
      Row() {
        SymbolGlyph(SYM_BELL_SLASH).fontSize(14)
        Text(rs('schedule_silent', '静音发送'))
          .fontSize(14)
          .fontColor($r('app.color.pc_text'))
          .margin({ left: 10 })
        Blank()
        Text(this.scheduleSilent ? '☑' : '☐')
          .fontSize(14)
          .fontColor($r('app.color.pc_accent'))
          .margin({ left: 10 })
      }
      .width('100%')
      .height(40)
      .padding({ left: 14, right: 14 })
      .onClick(() => { this.scheduleSilent = !this.scheduleSilent; })
    }
    .width('100%')
    .padding({ top: 4, bottom: 8 })
  }

  build() {
    Stack() {
      // 定时发送已迁出 0 高容器 (遗留 #14): 见根容器 bindSheet — 本 Stack 不再承载可见的定时面板;
      // 以下 5 个联想浮层保留锚定承载, 根容器在浮层可见时给出真实高度 (见下方 overlayHostHeight,
      // 「0 高父容器承载可见框」清零, 契约 §3 #4 / §3.11)。

      // @提及成员浮层 (tdesktop: 输入 @ 弹成员列表, 点击替换; TGMentionPanel)
      if (this.showMention) {
        TGMentionPanel({
          members: this.mentionMembers,
          onPick: (u: TGUser) => { this.onMentionPick(u); }
        })
      }

      // emoji 联想浮层 (输入 :短码 → 点击替换; 与 @ 提及浮层互斥, 无匹配自动隐藏; TGEmojiSuggest)
      if (this.showEmojiSuggest) {
        TGEmojiSuggest({
          suggestions: this.emojiSuggestions,
          query: this.emojiQuery,
          onPick: (e: string) => { this.onEmojiSuggestPick(e); }
        })
      }

      // hashtag 联想浮层 (输入 #前缀 → 点击替换; 与 emoji 联想互斥, 无匹配自动隐藏; TGHashtagSuggest)
      if (this.showHashtag) {
        TGHashtagSuggest({
          tags: this.hashtagTags,
          onPick: (tag: string) => { this.onHashtagPick(tag); }
        })
      }

      // 贴纸建议横条 (整段文本为单个 emoji 且最近贴纸匹配 → 点击即发送; 与 ':'/'#'/'@' 联想互斥)
      if (this.showSticker) {
        TGStickerSuggest({
          items: this.stickerItems,
          onPick: (item: StickerItem) => { this.onStickerPick(item); }
        })
      }

      // Inline bot 结果浮层 (输入 @bot query → 结果网格点击直接发送)
      if (this.showInline) {
        TGInlineBotPanel({
          items: this.inlineItems,
          loading: this.inlineLoading,
          hasMore: this.inlineHasMore,
          onPick: (item: InlineBotItem) => { this.onInlinePick(item); },
          onLoadMore: () => { this.onInlineLoadMore(); }
        })
      }
    }
    .width('100%')
    // 根容器高度: 任一联想浮层可见 → 300 (非 0 真实高度, 「0 高父容器承载可见框」清零,
    // 契约 §3 #4 / §3.11); 全部收起 → 0。本组件在 Composer 中 position 绝对定位
    // (Composer.ets:3852) 脱离流式布局, 高度不参与输入区 Column 尺寸 — 消息区塌陷根因
    // (100% 高解析为父容器全高) 与本容器无关; 联想浮层子组件均 position 定位, 锚点 =
    // 本容器左上角, 高度不影响其渲染 (覆盖值说明见 overlayHostHeight)
    .height(this.overlayHostHeight())
    // 锚点修正: 本容器紧随输入行之后渲染, 流式顶边 = 输入行底边; offset(-64) 整体上移输入行高
    // 使锚点落在输入行顶, 浮层底贴输入行顶上方 6vp。TGMediaPanels 的 inputRowHeight 已支持父级
    // 传入实测高度 (多行撑高时收紧间隙), 此处仍取固定默认 64 = TextArea minHeight 44 + 行内 padding 20
    // (保守兜底): 输入行随 TextArea 撑高 (>64) 时浮层只会更靠上, 不会回遮输入行
    .offset({ x: 0, y: -64 })
    // 显式不裁剪: position 子浮层越界渲染 (Stack 默认即不裁剪, 此处显式声明防版本差异)
    .clip(false)
    // 空区域点击透传至下方输入行 (子浮层卡片正常响应)
    .hitTestBehavior(HitTestMode.Transparent)
    // 定时发送 Sheet (契约 §2.1.A「定时选择 → bindSheet」/ §3.11「定时发送/提醒我 → bindSheet」;
    // 框不显示根因族 #2#4 清零): bindSheet 窗口级弹层, 与挂载点 (0 高锚) 尺寸/位置无关 —
    // 项目内已验证惯例 (TGPollComposer.ets:988 / TGSendMenu.ets:248 同款挂载, 全屏窗口实测可用)。
    // 关闭路径: 遮罩外点击/下滑/✕/选中 → 弹层收起 → onDisappear 复位 @Local 并上抛 onScheduleClose
    // 同步 Composer (showSchedule=false), 二次打开全新状态 (契约 §3 #10)。
    // 形态见 scheduleSheetOptions(): 手机 detents 半屏/全屏 (契约 §2.1.A);
    // 平板/2in1 SheetType.CENTER 固定宽 380vp (P2 项, 同 TGMediaPanels 惯例)
    .bindSheet(this.showSchedule, this.scheduleSheetBuilder(), this.scheduleSheetOptions())
  }
}

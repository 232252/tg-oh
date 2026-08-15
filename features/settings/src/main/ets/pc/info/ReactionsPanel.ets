import { TDLibService } from '@tgoh/core';
import { PCPageShell } from '@tgoh/uicomponents';

/**
 * 可用反应配置面板 (R31 15-11/20-3, setChatAvailableReactions, tl:13323-13326)
 *
 * 对标 tdesktop 群设置-权限-反应 (tdesktop 在群设置 Reactions 里配置全部/指定 emoji)。
 * TDLib 语义 (tl:3517-3524):
 *  - chatAvailableReactionsAll{max_reaction_count} — 全部反应可用 (除付费反应与频道自定义反应)
 *  - chatAvailableReactionsSome{reactions, max_reaction_count} — 仅指定反应可用
 *    (reactions 为空列表 = 关闭反应; 显式指定的 emoji 反应必须处于激活状态)
 *  - max_reaction_count 范围 1-11 (每条消息最多可添加的反应数, 本面板固定上限 11)
 * 适用: basic groups / supergroups / channels, 需 can_change_info 成员权限
 * (入口由 InfoPanel isAdmin 门控, 面板内不重复校验)。
 * 当前配置读取: chat.available_reactions (tl:3596 chat 对象字段, 无独立 getter)。
 * 设置成功后 TDLib 推送 updateChatAvailableReactions (tl:10427), 反应选择器即时生效。
 */

/** 自定义档候选 emoji 集 (对齐 Telegram 默认反应集 20 个) */
const REACT_CANDIDATES: string[] = [
  '❤️', '👍', '👎', '🔥', '🥰', '😄', '🎉', '🤯', '⚡', '🐳',
  '🎃', '💯', '👏', '😢', '😮', '😈', '💔', '🕊', '🤝', '🙏',
];

/** 每条消息最多可添加的反应数 (ChatAvailableReactions.max_reaction_count 上限, tl:3520/3524: 1-11) */
const REACT_MAX_COUNT: number = 11;

@ComponentV2
export struct ReactionsPanel {
  /** i18n: 按资源名取文案 (entry 资源库 base 中文/en_US 英文; 缺失回退中文字面量,
   *  动态占位经 %1$d/%1$s 由资源系统替换, 与 ChatPermissionsPanel.rs 同款) */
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

  /** 档位: 'all'=全部反应 / 'custom'=自定义 emoji / 'none'=关闭反应 (Some+空列表) */
  @Local mode: string = 'all';
  /** 自定义档已选 emoji 列表 (加载时从 chat.available_reactions 回填) */
  @Local selected: string[] = [];
  @Local loading: boolean = true;
  @Local loadFailed: boolean = false;
  @Local saving: boolean = false;
  @Local changed: boolean = false;

  aboutToAppear(): void {
    this.load();
  }

  /** 读取当前配置 (chat.available_reactions, tl:3596; 无独立 getter, 走 getChat) */
  private async load(): Promise<void> {
    this.loading = true;
    this.loadFailed = false;
    try {
      const chat = await TDLibService.getInstance().getChat(this.chatId);
      const ar = chat['available_reactions'] as Record<string, Object> | undefined;
      if (ar === undefined || ar === null) {
        // 老会话缺字段 (TDLib 未回填) 或显式 null: 按默认全部反应处理 (R35 A6 补 null 防御)
        this.mode = 'all';
        this.selected = [];
        return;
      }
      const t = String(ar['@type'] ?? '');
      if (t === 'chatAvailableReactionsSome') {
        const reactions = (ar['reactions'] ?? []) as Record<string, Object>[];
        const list: string[] = [];
        for (const r of reactions) {
          // 自定义 emoji 反应 (reactionTypeCustomEmoji) 不进入本面板候选 (普通 emoji 专属)
          if (r['@type'] === 'reactionTypeEmoji') {
            const e = String(r['emoji'] ?? '');
            if (e.length > 0) list.push(e);
          }
        }
        this.selected = list;
        this.mode = list.length > 0 ? 'custom' : 'none';
      } else {
        this.mode = 'all';
        this.selected = [];
      }
    } catch (e) {
      // 读取失败: 标记禁用保存 (防误提交"全部反应")
      this.loadFailed = true;
    } finally {
      this.loading = false;
    }
  }

  private isSel(emoji: string): boolean {
    return this.selected.indexOf(emoji) >= 0;
  }

  private toggleEmoji(emoji: string): void {
    const idx = this.selected.indexOf(emoji);
    if (idx >= 0) {
      const next: string[] = this.selected.slice();
      next.splice(idx, 1);
      this.selected = next;
    } else {
      if (this.selected.length >= REACT_MAX_COUNT) {
        // 超上限: toast 提示已选数量 (不静默截断)
        this.getUIContext().getPromptAction().showToast({
          message: this.rs('react_set_custom_hint', '已选 %1$d/11', REACT_MAX_COUNT),
        });
        return;
      }
      this.selected = this.selected.concat([emoji]);
    }
    this.changed = true;
  }

  /** 已选 emoji → ReactionType 载荷数组 (reactionTypeEmoji, tl:2897; R35 A6 校正原 2822 行号笔误) */
  private reactionList(): Record<string, Object>[] {
    const list: Record<string, Object>[] = [];
    for (const e of this.selected) {
      list.push({ '@type': 'reactionTypeEmoji', 'emoji': e });
    }
    return list;
  }

  private async save(): Promise<void> {
    if (this.saving) {
      return;
    }
    if (this.loadFailed) {
      this.getUIContext().getPromptAction().showToast({ message: this.rs('react_set_load_failed', '反应设置读取失败，请重试') });
      return;
    }
    if (!this.changed) {
      this.onClose();
      return;
    }
    this.saving = true;
    try {
      const payload: Record<string, Object> = this.mode === 'all'
        ? { '@type': 'chatAvailableReactionsAll', 'max_reaction_count': REACT_MAX_COUNT }
        : {
          '@type': 'chatAvailableReactionsSome',
          'reactions': this.reactionList(),
          'max_reaction_count': REACT_MAX_COUNT,
        };
      await TDLibService.getInstance().setChatAvailableReactions(this.chatId, payload);
      this.getUIContext().getPromptAction().showToast({ message: this.rs('react_set_saved', '反应设置已保存') });
      this.onClose();
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: this.rs('react_set_failed', '保存失败，请重试') });
    } finally {
      this.saving = false;
    }
  }

  build() {
    PCPageShell({
      mode: 'back',
      title: this.rs('react_set_title', '可用反应'),
      onBack: () => { this.onClose(); },
      actionText: this.rs('contact_save', '保存'),
      onAction: () => { this.save(); },
      contentContainer: 'plain',
    }) {
      Column() {
        if (this.loading) {
          Text(this.rs('loading', '加载中…'))
            .fontSize(13)
            .fontColor($r('app.color.pc_text_hint'))
            .layoutWeight(1)
            .textAlign(TextAlign.Center)
        } else if (this.loadFailed) {
          Column() {
            Text(this.rs('react_set_load_failed', '反应设置读取失败，请重试')).fontSize(13).fontColor($r('app.color.pc_red'))
            Text(this.rs('chatperm_close_panel', '请关闭面板后重试')).fontSize(12).fontColor($r('app.color.pc_text_hint')).margin({ top: 4 })
          }
          .width('100%')
          .layoutWeight(1)
          .justifyContent(FlexAlign.Center)
        } else {
          Scroll() {
            Column({ space: 12 }) {
              Text(this.rs('react_set_hint', '选择会话内可用的反应（仅管理员可设置）'))
                .fontSize(12)
                .fontColor($r('app.color.pc_text_hint'))
                .width('100%')
                .padding({ left: 16, top: 10, bottom: 2 })

              // 三档单选 (全部 / 自定义 / 关闭)
              Row({ space: 10 }) {
                this.modeButton('all', this.rs('react_set_all', '全部反应'))
                this.modeButton('custom', this.rs('react_set_custom', '自定义'))
                this.modeButton('none', this.rs('react_set_none', '关闭反应'))
              }
              .width('100%')
              .padding({ left: 16, right: 16 })

              if (this.mode === 'custom') {
                // 自定义档: 候选 emoji 网格多选 (上限 11)
                Text(this.rs('react_set_custom_hint', '已选 %1$d/11', this.selected.length))
                  .fontSize(12)
                  .fontColor($r('app.color.pc_text_hint'))
                  .width('100%')
                  .padding({ left: 16, top: 6 })
                this.emojiGrid()
              }
            }
            .width('100%')
            .alignItems(HorizontalAlign.Start)
          }
          .layoutWeight(1)
          .scrollBar(BarState.Auto)
        }
      }
      .width('100%')
      .height('100%')
    }
  }

  @Builder
  modeButton(m: string, label: string) {
    Button(label)
      .fontSize(13)
      // 选中态改用主题资源: pc_accent(蓝, dark 为亮蓝)+Color.White 文字, 与 GroupCallSchedulePanel
      // 档位按钮同款; 不沿用 pc_selected_bg: dark 下为浅色 #E9EDF1, 配白/黑字对比度均不足
      .fontColor(this.mode === m ? Color.White : $r('app.color.pc_text'))
      .backgroundColor(this.mode === m ? $r('app.color.pc_accent') : $r('app.color.pc_input_bg'))
      .borderRadius(16)
      .height(32)
      .padding({ left: 14, right: 14 })
      .onClick(() => {
        if (this.mode !== m) {
          this.mode = m;
          this.changed = true;
        }
      })
  }

  @Builder
  emojiGrid() {
    Flex({ wrap: FlexWrap.Wrap, justifyContent: FlexAlign.Start }) {
      ForEach(REACT_CANDIDATES, (emoji: string) => {
        Text(emoji)
          .fontSize(24)
          .width(48)
          .height(48)
          .textAlign(TextAlign.Center)
          .borderRadius(24)
          .backgroundColor(this.isSel(emoji) ? $r('app.color.pc_selected_bg') : $r('app.color.pc_input_bg'))
          .margin({ left: 6, top: 6 })
          .onClick(() => {
            this.toggleEmoji(emoji);
          })
      }, (emoji: string): string => emoji)
    }
    .width('100%')
    .padding({ left: 10, right: 10, top: 2 })
  }
}

import { TDLibService, rs } from '@tgoh/core';

/**
 * 收藏夹标签选择器 (24c, 简化版 PC SelfForwardsTagger / EditTagBox)
 * 转发到收藏夹成功后弹出: 标签列表 (服务层 getSavedMessagesTags) + 新建 (预置 emoji + 命名)。
 * 标签本质 = 已保存消息上的 reaction (messageReactions.are_tags=true, tl:2964):
 *  - 打标签 = addMessageReaction (td_api.h:41669) 应用到刚转发到收藏夹的消息
 *  - 命名 = setSavedMessagesTagLabel (td_api.h:61426, label 0-12 字符, 空串=删除名)
 * 三处 TDLib 调用均收敛至 TDLibService 服务层封装 (getSavedMessagesTags / setSavedMessagesTagLabel /
 * setMessageReaction), 本文件不再直调 send (第 3 波 P1, 取代旧「任务 24-8 不新增 core 封装」直调)。
 * Premium 特性 (tl:8030 premiumFeatureSavedMessagesTags): 非 Premium 账号
 * getSavedMessagesTags 返回空列表, 面板仅剩"新建"入口 (引导在宿主侧), 不阻塞。
 */

/** 标签本地模型 (savedMessagesTag 简化映射: tag:ReactionType + label + count, tl:3531)。
 *  F35 导出: 收藏夹搜索浮层标签 chip 行 (HistoryPanel) 复用同模型 */
export interface SavedTagItem {
  /** reactionTypeEmoji.emoji (custom emoji 标签为空串) */
  emoji: string;
  /** reactionTypeCustomEmoji.custom_emoji_id (int64 以 string 传输防精度丢失; 空串=emoji 标签) */
  customEmojiId: string;
  /** 标签名 (0-12 字符; 空=无名称标签) */
  label: string;
  /** 使用次数 */
  count: number;
}

/** 新建标签预置 emoji (简化版替代 PC reaction 选择器; 标签 identity=ReactionType, 不同 emoji=不同标签) */
const NEW_TAG_EMOJIS: string[] = ['⭐', '🔥', '❤️', '📌', '✅', '💡'];

/** 拉取收藏夹标签列表 (经 TDLibService.getSavedMessagesTags, td_api.h:52307;
 *  saved_messages_topic_id=0 表示整个收藏夹; 非 Premium 返回空 tags; 失败返回空列表不抛 —
 *  调用方按空列表降级)。
 *  F35 (24-A24-01): 从 SavedTagsPicker.loadTags 抽为导出函数, 选择器与收藏夹搜索
 *  浮层标签 chip 行 (HistoryPanel.loadSavedSearchTags) 共用同源解析 */
export async function fetchSavedTags(): Promise<SavedTagItem[]> {
  try {
    const res = await TDLibService.getInstance().getSavedMessagesTags();
    const list = (res['tags'] ?? []) as Record<string, Object>[];
    const items: SavedTagItem[] = [];
    for (const t of list) {
      const tag = (t['tag'] ?? {}) as Record<string, Object>;
      // ReactionType 多态解析 (tl:2897/2900): reactionTypeEmoji{emoji} / reactionTypeCustomEmoji{custom_emoji_id}
      const isCustom = tag['@type'] === 'reactionTypeCustomEmoji';
      items.push({
        emoji: isCustom ? '' : String(tag['emoji'] ?? '⭐'),
        customEmojiId: isCustom ? String(tag['custom_emoji_id'] ?? '') : '',
        label: String(t['label'] ?? ''),
        count: Number(t['count'] ?? 0),
      });
    }
    return items;
  } catch (e) {
    // 拉取失败返回空列表 (仅剩新建入口/无标签过滤), 不阻塞调用方收尾
    return [];
  }
}

@ComponentV2
export struct SavedTagsPicker {

  /** 关闭 (跳过选择; 宿主收尾) */
  @Param onClose: () => void = () => {};
  /** 已应用标签 (宿主收尾) */
  @Param onDone: () => void = () => {};
  /** 收藏夹会话 id (self chat) */
  @Param savedChatId: number = 0;
  /** 刚转发到收藏夹的消息 id 列表 (标签应用目标) */
  @Param messageIds: number[] = [];
  /** 标签列表 (getSavedMessagesTags 结果) */
  @Local tags: SavedTagItem[] = [];
  /** 标签加载中 */
  @Local loading: boolean = true;
  /** 新建标签名输入 */
  @Local newName: string = '';
  /** 新建标签所选 emoji (预置行) */
  @Local newEmoji: string = NEW_TAG_EMOJIS[0];
  /** 打标签进行中守卫 (防双击重复打标) */
  @Local busy: boolean = false;
  /** 面板已销毁 (宿主可能在请求中关闭面板) */
  private destroyed: boolean = false;

  aboutToAppear(): void {
    this.destroyed = false; // 宿主开关浮层可能复用本实例, 复位销毁标记防二次打开漏回调
    this.loadTags();
  }

  aboutToDisappear(): void {
    this.destroyed = true;
    // 契约 §3 #10: 关闭必复位 @Local (宿主开关浮层可能复用本实例, 防 Sheet 二次打开残留旧内容)
    this.tags = [];
    this.loading = true;
    this.newName = '';
    this.newEmoji = NEW_TAG_EMOJIS[0];
    this.busy = false;
  }

  /** 拉取标签列表 (fetchSavedTags 共用解析, 见文件头导出函数) */
  private async loadTags(): Promise<void> {
    this.tags = await fetchSavedTags();
    this.loading = false;
  }

  /** 选中已有标签: 对全部目标消息打 reaction (即加标签) */
  private async applyTag(item: SavedTagItem): Promise<void> {


    if (this.busy) {
      return;
    }
    this.busy = true;
    try {
      await this.tagAllMessages(item.emoji, item.customEmojiId);
      this.getUIContext().getPromptAction().showToast({ message: rs('tag_added', '已添加标签') }); // 鸿蒙 UI 能力: 轻提示
      if (!this.destroyed) {
        this.onDone();
      }
    } catch (e) {
      // 打标失败 (如消息已删除): 提示后可重试
      this.getUIContext().getPromptAction().showToast({ message: rs('tag_add_failed', '添加标签失败') }); // 鸿蒙 UI 能力: 轻提示
      this.busy = false;
    }
  }

  /** 新建标签: 先打 reaction (产生标签使用) 再 setSavedMessagesTagLabel 命名 (td_api.h:61426) */
  private async createTag(): Promise<void> {
    if (this.busy) {
      return;
    }
    const name = this.newName.trim();
    this.busy = true;
    try {
      await this.tagAllMessages(this.newEmoji, '');
      if (name.length > 0) {
        try {
          // 命名/重命名标签 (label 0-12 字符; 空串=删除名 — 新建路径已保证非空)
          await TDLibService.getInstance().setSavedMessagesTagLabel(this.newEmoji, '', name);
        } catch (e) {
          // 命名失败与打标失败语义分离 (R53-23-uc-pc-dialogs): 打标已成功仅命名失败,
          // 提示"标签已添加，命名失败"并保留面板 (busy 复位), 重试只补命名, 不误报"创建标签失败"
          this.getUIContext().getPromptAction().showToast({ message: rs('tag_added_name_failed', '标签已添加，命名失败') }); // 鸿蒙 UI 能力: 轻提示
          this.busy = false;
          return;
        }
      }
      this.getUIContext().getPromptAction().showToast({ message: rs('tag_created', '已创建标签') }); // 鸿蒙 UI 能力: 轻提示
      if (!this.destroyed) {
        this.onDone();
      }
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: rs('tag_create_failed', '创建标签失败') }); // 鸿蒙 UI 能力: 轻提示
      this.busy = false;
    }
  }

  /** 对全部目标消息打同一标签 (经 TDLibService.setMessageReaction → addMessageReaction,
   *  td_api.h:41669; update_recent_reactions 不置位 — 本端 recent tab 走本地 AppConfig.recentEmojis,
   *  服务端 recent 无消费方, 与 History.toggleReaction 同款取舍 (History.ets:4553))。
   *  限并发批量打标 (R53-23-uc-pc-dialogs: 原串行 20+ 请求过慢): 并发 5, 单条失败跳过继续,
   *  全部失败才抛错 (调用方按整体失败提示可重试) */
  private async tagAllMessages(emoji: string, customEmojiId: string): Promise<void> {
    const td = TDLibService.getInstance();
    const mids = this.messageIds;
    if (mids.length === 0) {
      return;
    }
    const CONCURRENCY = 5; // 打标限并发数
    let failed = 0;
    let idx = 0;
    const worker = async (): Promise<void> => {
      while (idx < mids.length) {
        const mid = mids[idx++];
        try {
          await td.setMessageReaction(this.savedChatId, mid, emoji, false, customEmojiId);
        } catch (e) {
          failed++; // 单条失败跳过, 不中断其余消息打标
        }
      }
    };
    const workers: Promise<void>[] = [];
    for (let i = 0; i < Math.min(CONCURRENCY, mids.length); i++) {
      workers.push(worker());
    }
    await Promise.all(workers);
    if (failed === mids.length) {
      // 全部失败才视为整体失败 (提示可重试); 部分失败已静默跳过
      throw new Error('addMessageReaction failed for all messages');
    }
  }

  /** 标签行显示文本 (命名标签显示名称, 无名称显示 emoji) */
  private tagDisplay(item: SavedTagItem): string {
    if (item.label.length > 0) {
      return item.label;
    }
    return item.customEmojiId !== '' ? rs('tag_placeholder', '#标签') : item.emoji;
  }

  /** 标签行前缀图标 (custom emoji 无本地渲染管线, 用统一标记替代) */
  private tagIcon(item: SavedTagItem): string {
    return item.customEmojiId !== '' ? '✨' : item.emoji;
  }

  /** 面板外壳 (居中圆角卡片; 无自绘遮罩 — HistoryPanel 宿主走 Sheet 系统遮罩,
   *  ForwardPanel 宿主走面板内 Stack hitTestBehavior 拦截, 详见 build()) */
  @Builder
  PickerCard() {
    Column() {
      // 顶栏
      Row() {
        Text(rs('tag_add_to_saved', '添加到收藏夹标签'))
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

      // 标签列表 (getSavedMessagesTags 结果; 数量少直接 ForEach; P2: 标签行多时固定卡片
      // (高 400) 内会裁底, 外层 Scroll 兜底滚动可达)
      Scroll() {
        Column() {
          if (this.loading) {
            Text(rs('loading', '加载中…'))
              .fontSize(13)
              .fontColor($r('app.color.pc_text_hint'))
              .width('100%')
              .height(64)
              .textAlign(TextAlign.Center)
          } else if (this.tags.length === 0) {
            Text(rs('tag_none_premium', '暂无标签 (标签为 Premium 功能)'))
              .fontSize(13)
              .fontColor($r('app.color.pc_text_hint'))
              .width('100%')
              .height(64)
              .textAlign(TextAlign.Center)
          } else {
            ForEach(this.tags, (item: SavedTagItem) => {
              Row() {
                Text(this.tagIcon(item))
                  .fontSize(20)
                  .width(32)
                Column() {
                  Text(this.tagDisplay(item))
                    .fontSize(14)
                    .fontColor($r('app.color.pc_text'))
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                }
                .layoutWeight(1)
                .margin({ left: 10 })
                .alignItems(HorizontalAlign.Start)
                Text('×' + item.count)
                  .fontSize(12)
                  .fontColor($r('app.color.pc_text_hint'))
              }
              .width('100%')
              .height(44)
              .padding({ left: 16, right: 16 })
              .onClick(() => { this.applyTag(item); })
            }, (item: SavedTagItem) => item.customEmojiId !== '' ? 'c' + item.customEmojiId : 'e' + item.emoji)
          }
        }
        .width('100%')
      }
      .width('100%')
      .layoutWeight(1)
      .scrollBar(BarState.Off)

      // 新建标签 (简化 EditTagBox: 预置 emoji 行 + 名称输入 + 创建)
      Column() {
        // 预置 emoji 选择行 (PC 用 reaction 选择器, 简化版固定集合; 不同 emoji=不同标签)
        Row() {
          ForEach(NEW_TAG_EMOJIS, (e: string) => {
            Text(e)
              .fontSize(20)
              .width(36)
              .height(36)
              .textAlign(TextAlign.Center)
              .backgroundColor(this.newEmoji === e ? $r('app.color.pc_accent') : $r('app.color.pc_bg'))
              .borderRadius(8)
              .margin({ right: 6 })
              .onClick(() => { this.newEmoji = e; })
          }, (e: string) => e)
        }
        .width('100%')
        .height(40)
        .padding({ left: 16, right: 16 })

        Row() {
          TextInput({ placeholder: rs('tag_name_hint', '标签名称 (≤12 字符)'), text: this.newName })
            // 鸿蒙 TextInput: 名称限长 12 (td_api.h:61434 label 0-12 字符)
            .maxLength(12)
            .fontSize(14)
            .height(36)
            .layoutWeight(1)
            .backgroundColor($r('app.color.pc_bg'))
            .borderRadius(8)
            .onChange((v: string) => { this.newName = v; })
          Button(rs('create', '创建'))
            .height(36)
            .fontSize(14)
            .backgroundColor($r('app.color.pc_accent'))
            .margin({ left: 8 })
            .enabled(!this.busy)
            .onClick(() => { this.createTag(); })
        }
        .width('100%')
        .height(44)
        .padding({ left: 16, right: 16, bottom: 8 })
      }
      .width('100%')
    }
    .width('92%')
    .constraintSize({ maxWidth: 400 })
    .height(400)
    .constraintSize({ maxHeight: '85%' })
    .backgroundColor($r('app.color.pc_header'))
    .borderRadius(12)
    .shadow({ radius: 32, color: $r('app.color.pc_shadow') })
    .clip(true)
  }

  build() {
    // 本组件只画居中卡片, 无自绘遮罩。两处宿主承载形态不同 (P3: 注释与代码一致):
    //  - HistoryPanel: panelSheetBuilder 经 bindSheet 窗口级 Sheet 承载 (契约 §2.1.A / §3 #7);
    //    点遮罩/下滑/关闭钮由 Sheet 系统行为收起 → 宿主 $$panelSheetOpen 自动复位,
    //    宿主 onDisappear 兜底复位 overlayPage (坑 #12); 点外部跳过选择由系统遮罩保留。
    //  - ForwardPanel: 选择器叠在其卡片内 Stack (hitTestBehavior(Block) 拦截下层点击,
    //    无遮罩), 关闭仅走卡片 ✕ → onClose 收尾, 无外部点击跳过语义。
    //  两处原内层全屏透明遮罩均已移除 (SavedTagsPicker 第 5 波 / ForwardPanel 第 6 波),
    //  Sheet 系统遮罩或 hitTestBehavior 即唯一拦截层。
    Column() {
      this.PickerCard()
    }
    .width('100%')
    .height('100%')
    .justifyContent(FlexAlign.Center)
  }
}

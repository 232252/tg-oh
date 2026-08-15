// R64-2a: 自 ui/panels/TGReactionsRow.ets 迁入 (纯移动)
/**
 * 消息反应行 (底部 emoji 反应胶囊 + 计数)。
 * 从 MessageBubble 抽出, 供文本/媒体/贴纸/相册气泡共用。
 * props: messageId + reactions + selectMode (多选模式让位切换选中) + onReactionClick
 *        (R35 FIX-A1: 长按打开反应者列表, 由调用方路由; 自定义反应 customEmojiId
 *        一并透传, 调用方可传给 ReactionListPanel)。
 * 自定义 emoji 反应贴纸经 TGEmojiLoader 懒加载缩略图 (webp 本体/webm 缩略图),
 * 未就绪/失败 👍 兜底; 样式与 MessageBubble 原实现逐像素一致。
 * R24 15-7: 点反应时气泡上方飞出动画 — 普通 emoji 经 getEmojiReaction 拉 appear/activate
 * 动画贴纸 (td_api.h:49376/emojiReaction:9296-9298) 下载后走 rlottie (StickerAnimView)
 * 播放; 自定义 emoji 复用行内已下载 tgs 贴纸; 素材缺失/非 tgs → 渐变缩放占位。
 * R35 FIX-A1: 点击反应 = 切换反应 (tdesktop HistoryItem::toggleReaction 同语义):
 * 未选 → ChatFacade.setMessageReaction 添加, 已选 → 取消 (removeMessageReaction);
 * 结果由 TDLib updateMessageInteractionInfo 回灌 (History.ets:3270 分支, 见报告
 * report-R35-fix-a1.md §3); 飞出动画保持 (TGS 缺失渐变占位 = 动画回退)。
 */
import { TGReaction, TGEmojiLoader, TextSegment, MediaStore, ChatFacade, History } from '@tgoh/core';
import { toFileUri } from '@tgoh/utils';
import { StickerAnimView } from '../../pc/history/StickerAnimView';

/** 反应飞出动画常驻时长 (ms): 覆盖 appear/activate 动画长度, 到时移除飞层 */
const FLY_LIFETIME_MS: number = 1700;

/**
 * R24 15-7: 拉取普通 emoji 反应动画贴纸。
 * getEmojiReaction (td_api.h:49376) → emojiReaction.appear_animation/activate_animation
 * (均为 sticker, td_api.h:9296-9298): appear 为「点反应时飞出」素材优先, activate 兜底
 * (部分反应仅提供其一); 仅 stickerFormatTgs 可经 rlottie 播放 (webp/webm 跳过)。
 * 返回下载后的本地路径; 无素材/拉取失败返回 '' (调用方保持渐变缩放占位)。
 */
export async function fetchEmojiReactionTgs(emoji: string): Promise<string> {
  if (emoji.length === 0) return '';
  try {
    // R53 Y02b: 收敛至 ChatFacade.getEmojiReaction 封装
    const res = await ChatFacade.get().getEmojiReaction(emoji);
    const fields: string[] = ['appear_animation', 'activate_animation'];
    for (const field of fields) {
      const st = res[field] as Record<string, Object> | undefined;
      if (st === undefined) continue;
      const fmt = st['format'] as Record<string, Object> | undefined;
      if (fmt === undefined || (fmt['@type'] as string) !== 'stickerFormatTgs') continue;
      const file = st['sticker'] as Record<string, Object> | undefined;
      const fid = file !== undefined ? (file['id'] as number) : 0;
      if (fid <= 0) continue;
      const p = await MediaStore.getInstance().download(fid, 2);
      if (p.length > 0) return p;
    }
  } catch (e) {
    // 素材拉取/下载失败: 静默, 调用方保持渐变缩放占位
  }
  return '';
}

/**
 * R24 15-7: 反应飞出动画帧 (点反应时在气泡上方/面板内播放)。
 * tgsPath 非空 → StickerAnimView (rlottie) 单次播放 TGS; 空 → 渐变缩放占位。
 * 动画: 上移 + 淡出 + 放大, onAppear 延迟一帧用 getUIContext().animateTo 驱动
 * (onAppear 立即改状态会被首帧合并, 动画不可见)。
 */
@ComponentV2
export struct ReactionFlyView {
  /** 展示 emoji (占位模式主体; 自定义反应无字面量时 '✨') */
  @Param emoji: string = '';
  /** TGS 本地路径 (rlottie 直渲; 空 = 占位模式) */
  @Param tgsPath: string = '';
  /** 飞出位移 (vp, 负=上移) */
  @Param flyDy: number = -30;
  /** 淡出透明度终值 */
  @Param flyOpacity: number = 0;
  /** 放大终值 */
  @Param flyScale: number = 1.2;
  @Local op: number = 1;
  @Local dy: number = 0;
  /** 缩放动画值 — 命名避开 CustomComponent 基类保留属性 scale */
  @Local animScale: number = 0.6;
  /** 动画已触发标志 (onAppear 重复触发时不再启动第二次) */
  private started: boolean = false;
  /** 组件存活守卫 (延迟动画触发时组件可能已被父级移除) */
  private alive: boolean = true;

  aboutToDisappear(): void {
    this.alive = false;
  }

  build() {
    Stack({ alignContent: Alignment.Center }) {
      if (this.tgsPath.length > 0) {
        // 复用 rlottie 链路: playOnce 播到最后一帧停住 (飞出动画为一次性效果)
        StickerAnimView({
          localPath: this.tgsPath,
          mediaWidth: 128,
          mediaHeight: 128,
          displaySize: 52,
          playOnce: true,
        })
      } else {
        // 无素材占位: 渐变圆底 + emoji 主体, 随整体上移淡出放大
        Text(this.emoji.length > 0 ? this.emoji : '✨')
          .fontSize(24)
          .fontWeight(FontWeight.Medium)
      }
    }
    .width(52)
    .height(52)
    .borderRadius(26)
    .linearGradient({
      angle: 135,
      colors: [[$r('app.color.pc_accent'), 0.0], [$r('app.color.pc_selected_bg'), 1.0]],
    })
    .opacity(this.op)
    .translate({ y: this.dy })
    .scale({ x: this.animScale, y: this.animScale })
    .onAppear(() => {
      if (this.started) return;
      this.started = true;
      setTimeout(() => {
        if (!this.alive) return;
        this.getUIContext().animateTo({ duration: 620, curve: Curve.EaseOut }, () => {
          this.op = this.flyOpacity;
          this.dy = this.flyDy;
          this.animScale = this.flyScale;
        });
      }, 30);
    })
    .hitTestBehavior(HitTestMode.Block)
  }
}

@ReusableV2
@ComponentV2
export struct TGReactionsRow {
  @Param messageId: number = 0;
  /** 反应列表 (@Param 下传; 原地更新经 @Monitor('reactions') 按自定义 emoji 集合变化重拉,
   *  复用池实例换消息走 aboutToReuse 全量重置 — V2 无 @Watch, 装饰器矩阵 §7) */
  @Param reactions: TGReaction[] = [];
  /** R35 FIX-A1: 多选模式 (行内反应点击让位给切换选中; 各气泡构造点透传) */
  @Param selectMode: boolean = false;
  /** R35 FIX-A1: 长按反应 → 打开反应者列表 (原点击语义让位给切换反应) */
  @Param onReactionClick: (messageId: number, emoji: string, customEmojiId: string) => void = () => {};

  /** 自定义 emoji 反应贴纸已下载路径 (customEmojiId → path); 整体赋值触发 UI 刷新 */
  @Local emojiPaths: Map<string, string> = new Map<string, string>();
  /** 自定义 emoji 加载器 (元数据拉取 + 下载缓存; 复用即清) */
  private emojiLoader: TGEmojiLoader = new TGEmojiLoader((paths: Map<string, string>): void => {
    this.emojiPaths = paths;
  }, (): Map<string, string> => this.emojiPaths);
  /** 当前 reactions 自定义 emoji id 集签名 (排序拼接; @Monitor 比对用 — 集合未变不重置贴纸缓存) */
  private lastCustomSig: string = '';

  // ===== R24 15-7: 反应飞出动画 =====
  /** 飞出动画运行键 (空=无动画; 新点击递增覆盖旧动画) */
  @Local flyKey: string = '';
  /** 飞出动画 emoji (占位模式主体) */
  @Local flyEmoji: string = '';
  /** 飞出动画 TGS 本地路径 (空=渐变缩放占位) */
  @Local flyTgs: string = '';
  /** 动画代数 (点击自增; 异步素材就绪/到时清除均按代数守卫, 防旧动画串新帧) */
  private flySeq: number = 0;
  /** 动画移除定时器 */
  private flyTimer: number = -1;

  aboutToAppear(): void {
    this.refreshCustomEmojis();
  }

  aboutToReuse(): void {
    // 复用池实例换消息: 全量重置 — 清旧消息贴纸缓存并重拉, 防旧图串到新行;
    // 飞出动画整体复位, 在途素材拉取按代数作废 (防旧消息动画残留/串帧)
    if (this.flyTimer > 0) {
      clearTimeout(this.flyTimer);
      this.flyTimer = -1;
    }
    this.flyKey = '';
    this.flyEmoji = '';
    this.flyTgs = '';
    this.flySeq++;
    this.refreshCustomEmojis();
  }

  aboutToDisappear(): void {
    if (this.flyTimer > 0) {
      clearTimeout(this.flyTimer);
      this.flyTimer = -1;
    }
  }

  /** 反应列表原地更新 (计数/选中变化): 自定义 emoji 集合未变则贴纸缓存续用 (不重置免闪),
   *  集合变化 → 全量重置重拉 (复用换消息的 @Monitor 兜底, 主路径见 aboutToReuse) */
  @Monitor('reactions')
  onReactionsChange(): void {
    if (this.customEmojiSig() === this.lastCustomSig) return;
    this.refreshCustomEmojis();
  }

  /** 重置贴纸缓存并重拉当前消息自定义反应 (aboutToAppear/aboutToReuse/@Monitor 共用) */
  private refreshCustomEmojis(): void {
    this.emojiLoader.reset();
    this.emojiPaths = new Map<string, string>();
    this.lastCustomSig = this.customEmojiSig();
    this.loadCustomEmojis();
  }

  /** 当前 reactions 中自定义 emoji id 集签名 (排序拼接; 空集 = 无自定义反应) */
  private customEmojiSig(): string {
    const ids: string[] = [];
    for (const r of this.reactions) {
      if (r.isCustom && r.customEmojiId.length > 0) {
        ids.push(r.customEmojiId);
      }
    }
    ids.sort();
    return ids.join(',');
  }

  /** 收集反应中的自定义 emoji 段 (普通 emoji 反应不入列) */
  private buildEmojiSegs(): TextSegment[] {
    const segs: TextSegment[] = [];
    for (const r of this.reactions) {
      if (r.isCustom && r.customEmojiId.length > 0) {
        segs.push(this.segOf(r.customEmojiId));
      }
    }
    return segs;
  }

  /** 单段构造 (自定义 emoji 段; cellState 查询/批量拉取共用) */
  private segOf(customId: string): TextSegment {
    return {
      text: '', bold: false, italic: false, code: false, strikethrough: false,
      underline: false, spoiler: false, isLink: false, url: '', isBlockquote: false,
      isCustomEmoji: true, customEmojiId: customId, kind: '', value: ''
    };
  }

  /** 批量拉取自定义反应 emoji 贴纸 (TGEmojiLoader 元数据拉取 + 下载缓存; 失败静默, 👍 兜底) */
  private loadCustomEmojis(): void {
    this.emojiLoader.loadCustomEmojis(this.buildEmojiSegs());
  }

  private customEmojiPath(id: string): string {
    const p = this.emojiPaths.get(id);
    return p !== undefined ? p : '';
  }

  // ===== R24 15-7: 飞出动画触发与素材加载 =====

  /** 点击反应: 占位动画先行 (渐变缩放), 素材异步就绪后替换为 TGS 播放 */
  private startFly(r: TGReaction): void {
    const seq = ++this.flySeq;
    this.flyKey = String(seq);
    this.flyEmoji = r.emoji.length > 0 ? r.emoji : '👍';
    this.flyTgs = '';
    this.scheduleFlyClear(seq);
    this.loadFlyAsset(seq, r);
  }

  /** 到时移除飞层 (按代数守卫: 期间新点击会自增覆盖, 旧定时器不再生效) */
  private scheduleFlyClear(seq: number): void {
    if (this.flyTimer > 0) {
      clearTimeout(this.flyTimer);
      this.flyTimer = -1;
    }
    this.flyTimer = setTimeout((): void => {
      this.flyTimer = -1;
      if (this.flyKey === String(seq)) {
        this.flyKey = '';
      }
    }, FLY_LIFETIME_MS);
  }

  /** 异步加载动画素材: 自定义 emoji 复用行内已下载贴纸, 普通 emoji 走 getEmojiReaction */
  private async loadFlyAsset(seq: number, r: TGReaction): Promise<void> {
    let path = '';
    if (r.isCustom && r.customEmojiId.length > 0) {
      // 自定义 emoji 反应: 复用行内已下载贴纸 (仅 tgs 可 rlottie 播放; webp/webm 保持占位)
      const st = this.emojiLoader.cellState(this.segOf(r.customEmojiId), this.emojiPaths);
      if (st.format === 'tgs' && st.path.length > 0) {
        path = st.path;
      }
    } else {
      // 普通 emoji: appear/activate 动画贴纸 (仅 tgs; 无素材时保持占位)
      path = await fetchEmojiReactionTgs(r.emoji);
    }
    if (path.length > 0 && this.flyKey === String(seq)) {
      this.flyTgs = path;
    }
  }

  // ===== R35 FIX-A1: 反应条点击切换 (R34-L4 接线点, setMessageReaction 零调用方销项) =====

  /** 切换反应: 已选 → 取消, 未选 → 添加。
   *  chatId 取当前会话 (History.getDialogId — 反应行仅渲染于当前会话消息行, 行组件
   *  无 chatId prop 的历史设计);
   *  - 添加走 ChatFacade.setMessageReaction 封装 (emoji/customEmojiId 载荷由其构造:
   *    reactionTypeEmoji / reactionTypeCustomEmoji, td_api.h:41669/27707, 自定义 int64
   *    以 string 传输防精度丢失) — 即 R34-L4「setReaction 零调用方」的接线点;
   *  - 取消直发 removeMessageReaction (td_api.h:12610) 仅移除所点反应类型, 与
   *    ReactionPickerPanel.pickCustom 取消分支 / History.toggleReaction 同载荷;
   *    ChatFacade.setMessageReaction 的取消分支 (emoji='' && customEmojiId='')
   *    会反查并移除自身全部反应, 与 tdesktop 逐反应 toggle 语义不符, 故取消不走该封装;
   *  失败静默 (对齐 hover 快捷条 .catch(() => {}) 与 picker 取消分支模式)。
   *  结果回灌: TDLib 本地立即变更 + 推送 updateMessageInteractionInfo (MessagesManager
   *  add_message_reaction/remove_message_reaction → update_message_interaction_info),
   *  History.ets:3847 分支 (3866-3867 带守卫替换 reactions 快照) → @Param 下传刷新 UI。 */
  private toggleReaction(r: TGReaction): void {
    const chatId = History.getInstance().getDialogId();
    if (chatId === 0) return; // R57-W05: 仅 0=未打开会话; 群/频道 chatId 恒为负, <=0 会误杀
    if (r.chosen) {
      // R53 Y02b: 收敛至 ChatFacade.removeMessageReaction (emoji/customEmojiId 参数化,
      // reactionType* 载荷收口 network 层)
      ChatFacade.get().removeMessageReaction(chatId, this.messageId, r.emoji,
        r.isCustom ? r.customEmojiId : '').catch(() => {
        // 取消失败静默 (同 picker 取消分支模式; 下次点击重试)
      });
    } else {
      ChatFacade.get().setMessageReaction(chatId, this.messageId,
        r.emoji, false, r.isCustom ? r.customEmojiId : '').catch(() => {
        // 添加失败静默 (403 非 premium 自定义反应等; TDLib 400 载荷非法同吞)
      });
    }
  }

  /** 反应表情: 自定义 emoji 用已下载贴纸缩略图, 未就绪/失败 👍 兜底; 普通 emoji 原文 */
  @Builder
  reactionEmoji(r: TGReaction) {
    if (r.isCustom && r.customEmojiId.length > 0 && this.customEmojiPath(r.customEmojiId).length > 0) {
      Image(toFileUri(this.customEmojiPath(r.customEmojiId)))
        .width(16)
        .height(16)
        .objectFit(ImageFit.Contain)
        .sourceSize({ width: 32, height: 32 })
    } else {
      Text(r.emoji.length > 0 ? r.emoji : '👍')
        .fontSize(13)
        .fontColor(r.chosen ? $r('app.color.pc_accent') : $r('app.color.pc_text_secondary'))
    }
  }

  build() {
    Stack({ alignContent: Alignment.TopStart }) {
      Flex({ wrap: FlexWrap.Wrap }) {
        ForEach(this.reactions, (r: TGReaction) => {
          Row() {
            this.reactionEmoji(r)
            if (r.count > 0) {
              Text(' ' + String(r.count))
                .fontSize(13)
                .fontColor(r.chosen ? $r('app.color.pc_accent') : $r('app.color.pc_text_secondary'))
            }
          }
          .padding({ left: 6, right: 6, top: 2, bottom: 2 })
          .margin({ right: 4, top: 2 })
          .backgroundColor(r.chosen ? $r('app.color.pc_selected_bg') : $r('app.color.pc_hover'))
          .borderRadius(10)
          .borderWidth(r.chosen ? 1 : 0)
          .borderColor($r('app.color.pc_accent'))
          .onClick(() => {
            // R35 FIX-A1: 点反应 = 切换反应 (未选 → setMessageReaction 添加, 已选 → 取消);
            // 多选模式让位给行级切换选中 (与 hover 快捷条/双击 react 同门);
            // 动画先行 (R24 15-7: 占位飞出 → TGS 就绪替换 = 动画回退)
            if (this.selectMode) return;
            this.startFly(r);
            this.toggleReaction(r);
          })
          // R35 FIX-A1: 长按反应 → 打开反应者列表 (原点击语义让位给切换反应)。
          // ArkUI 同类型手势父子竞争子组件优先 → 反应胶囊区长按不再弹消息菜单,
          // 反应区外长按仍走行级菜单 (与媒体/文本气泡各胶囊区行为一致)
          .gesture(LongPressGesture({ repeat: false, duration: 400 })
            .onAction(() => {
              if (this.selectMode) return;
              this.onReactionClick(this.messageId, r.emoji, r.customEmojiId);
            }))
        }, (r: TGReaction) => r.emoji + '|' + r.customEmojiId + '|' + r.count)
      }
      .width('100%')
      .margin({ top: 4 })

      // R24 15-7: 飞出动画 (锚定反应行上方, 覆盖气泡底部向上飞出; 父级无 clip,
      // MessageBubble 仅 borderRadius — 动画完整可见; 极端窄气泡时部分贴边可接受)
      if (this.flyKey.length > 0) {
        ReactionFlyView({
          emoji: this.flyEmoji,
          tgsPath: this.flyTgs,
        })
        .position({ x: 14, y: -56 })   // R6-8: 原 {top,left} 非法键 → 动画落行下方; x/y 支持负值
      }
    }
    .width('100%')
  }
}

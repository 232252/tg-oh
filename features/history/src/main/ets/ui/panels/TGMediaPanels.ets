/**
 * 贴纸/表情/GIF 面板浮层组 (从 Composer.build 抽出)
 *
 * 职责: 输入栏上方的三个媒体面板 (StickerPanel / EmojiPanel / GifPanel) 的 Sheet 承载。
 * 纯展示 + 转发: 面板展开请求由父级 (Composer) 持有 (@Local showXxx → 本组件 @Param),
 * 选中项经 onSendXxx 回调上抛, 发送与关闭逻辑 (History.sendSticker/sendGif/insertEmoji +
 * showXxx 复位) 留在 Composer。
 *
 * props:
 * - showStickers / showEmoji / showGifs: 对应面板展开请求 (父级互斥切换, 任一时刻至多一个 true)
 * - onSendSticker(item): 贴纸选中 (Composer 发送 + 关闭面板)
 * - onSendEmoji(e): emoji 选中 (Composer 插入输入框光标处, 面板保持打开)
 * - onSendGif(g): GIF 选中 (Composer 发送 + 关闭面板)
 * - onSendDice(emoji): 骰子选中上抛 (R13 10-A: EmojiPanel 顶部骰子入口 → Composer 接
 *   ChatFacade 发送 + 关面板; 链路 EmojiPanel → TGMediaPanels → Composer)
 * - onSendStakeDice(amount): stake dice 金额上抛 (R18B 38-5, 同透传模式)
 * - onSendCustomEmoji(id): 自定义 emoji 上抛 (R22 10-2b, 同透传模式; R14 10b 联动待办 #1
 *   预登记的本文件透传, 未接前点击静默)
 * - onClose(): 用户路径收起同步 (父级 Composer 绝对置 false 复位三开关, 见下承载节)
 *
 * 承载 (契约 REFACTOR §2.1.A / §3 #4 #5 #10): bindSheet 窗口级 Sheet, 弃用原「0 高 Stack +
 * offset 负偏移绝对定位」浮层 (框不显示根因族: 0 高父容器承载可见框 / 显隐不可追踪)。
 * - 单一 bindSheet 内页切换: @Local activePanel 决定弹层内渲染三面板之一; 面板展开请求
 *   (@Param showXxx) 经 @Monitor 镜像到 @Local sheetOpen — 关闭路径按 activePanel 身份判定,
 *   父级互斥切换批量赋值时 @Monitor 回调顺序不定亦安全 (任意顺序终态一致);
 *   aboutToAppear 兜底「挂载时请求已为 true」(@Monitor 不触发于初始化, 与 CountrySelectPanel
 *   同范式)。
 * - onDisappear (遮罩点击/下滑/关闭钮/返回键) 复位全部 @Local, 二次打开无残留 (契约 §3 #10)。
 *   用户路径收起后父级开关仍为 true, 而其切换为 !toggle 语义 → 首击仅复位按钮高亮、再击重开;
 *   本组件在 onDisappear 按父级开关现值判定上抛 onClose (父级绝对置 false 复位三开关),
 *   再击即重开, 无二次 toggle; 程序化关闭 (onSendXxx 先置 false) 不上抛, 无时序依赖。
 * - 形态: 手机 detents 半屏/全屏 ([SheetSize.MEDIUM, SheetSize.LARGE]), 面板高经
 *   onHeightDidChange 跟随 Sheet 实际高 (拖拽切档无缝填充); 平板/2in1 SheetType.CENTER
 *   固定宽 380vp (契约 360-420vp), 面板高 clampPanelHeight 固定 (CENTER 定高一致)。
 * - 挂载点 = 0 高透明锚 (项目内已验证惯例 TGSendMenu / TGPollComposer): Sheet 内容由系统
 *   弹层渲染, 与挂载点尺寸/位置无关; 父级 .position 锚定与输入行布局不受影响。
 */
import { StickerPanel } from '../../pc/history/StickerPanel';
import { StickerItem } from '@tgoh/core';
import { GifPanel } from '../../pc/history/GifPanel';
import { GifItem } from '../../pc/history/GifModels';
import { EmojiPanel } from '../../pc/history/EmojiPanel';
import { clampPanelHeight } from '../../pc/history/StickerPanelUtil';
import { window } from '@kit.ArkUI';
import { common } from '@kit.AbilityKit';
import { deviceInfo } from '@kit.BasicServicesKit';

/** 弹层内页: 当前展开的面板 (单一 bindSheet 内页切换; None = 无面板) */
enum MediaPanelKind {
  None = 0,
  Stickers = 1,
  Emoji = 2,
  Gifs = 3
}

@ComponentV2
export struct TGMediaPanels {
  /** 面板展开请求 (父级 Composer @Local showXxx 传入, 经 @Monitor 镜像到 @Local sheetOpen) */
  @Param showStickers: boolean = false;
  @Param showEmoji: boolean = false;
  @Param showGifs: boolean = false;
  @Param onSendSticker: (item: StickerItem) => void = () => {};
  @Param onSendEmoji: (e: string) => void = () => {};
  @Param onSendGif: (g: GifItem) => void = () => {};
  /** 骰子发送回调 (R13 10-A): EmojiPanel 顶部骰子入口 → 本组件透传 → Composer 接 sendDice + 关面板 */
  @Param onSendDice: (emoji: string) => void = () => {};
  /** stake dice 发送回调 (R18B 38-5): EmojiPanel stake 金额选择 → 本组件透传 → Composer 接 sendStakeDice + 关面板 */
  @Param onSendStakeDice: (amount: number) => void = () => {};
  /** 自定义 emoji 发送回调 (R22 10-2b): EmojiPanel 自定义表情点击 → 本组件透传 → Composer 接
   *  sendCustomEmoji (inputMessageText + textEntityTypeCustomEmoji) + 关面板 */
  @Param onSendCustomEmoji: (id: string) => void = () => {};
  /** 面板收起同步回调 (父级 Composer 接线): 用户路径收起 (遮罩点击/下滑/✕/返回键) 且父级
   *  开关仍为 true 时, onDisappear 上抛 — 父级绝对置 false 复位三开关, 消除「父级残留 true
   *  → 再击仅复位按钮、三击才重开」的二次 toggle; 程序化关闭时父级开关已 false, 不上抛 */
  @Param onClose: () => void = () => {};

  /** Sheet 显隐 (bindSheet $$ 双向绑定 — 遮罩点击/下滑/关闭钮收起自动复位; 开/关由
   *  @Param showXxx 经 @Monitor 驱动, onDisappear 复位) */
  @Local sheetOpen: boolean = false;
  /** 当前展开面板 (单一 bindSheet 内页切换; onDisappear 复位为 None) */
  @Local activePanel: MediaPanelKind = MediaPanelKind.None;
  /** 面板高 (vp): 手机 = Sheet 当前高 (半屏/全屏 detents 经 onHeightDidChange 同步);
   *  平板/2in1 = clampPanelHeight 固定 (CENTER 定高, 与 Sheet 高度一致) */
  @Local panelHeight: number = 320;

  aboutToAppear(): void {
    // R9 (v3 闭环 #16): 挂载置位 Dispatcher L6 Sheet 查询快照 (aboutToDisappear 配对复位) —
    // 查询与组件生命周期同步, 防模块级粘滞布尔 (坑 #7 同族) 空消费返回键
    mediaSheetSnapshot = () => this.sheetOpen;
    // 挂载即测量窗口高 → 面板高初始对齐 (异步, 早于用户首次点击)
    this.refreshPanelHeight();
    // 初始同步 (@Monitor 不触发于初始化 — 与 CountrySelectPanel 同范式; 父级挂载时已展开的兜底)
    if (this.showStickers) {
      this.openPanel(MediaPanelKind.Stickers);
    } else if (this.showEmoji) {
      this.openPanel(MediaPanelKind.Emoji);
    } else if (this.showGifs) {
      this.openPanel(MediaPanelKind.Gifs);
    }
  }

  aboutToDisappear(): void {
    // R9 (v3 闭环 #16): 卸载复位 Sheet 查询快照 — 查询恒 false, 防残留 true 空消费返回键
    mediaSheetSnapshot = null;
  }

  /** 父级贴纸面板请求变化 → 镜像到 Sheet 显隐 */
  @Monitor('showStickers')
  onShowStickersChanged(): void {
    this.syncPanel(MediaPanelKind.Stickers, this.showStickers);
  }

  /** 父级 emoji 面板请求变化 → 镜像到 Sheet 显隐 */
  @Monitor('showEmoji')
  onShowEmojiChanged(): void {
    this.syncPanel(MediaPanelKind.Emoji, this.showEmoji);
  }

  /** 父级 GIF 面板请求变化 → 镜像到 Sheet 显隐 */
  @Monitor('showGifs')
  onShowGifsChanged(): void {
    this.syncPanel(MediaPanelKind.Gifs, this.showGifs);
  }

  /** 请求同步: 开 → 展开对应面板; 关 → 仅当该面板正展开才收起。父级互斥切换为批量赋值,
   *  @Monitor 回调顺序不定 — 按 activePanel 身份判定, 任意顺序下终态一致 (不会误关新开的面板) */
  private syncPanel(kind: MediaPanelKind, open: boolean): void {
    if (open) {
      this.openPanel(kind);
    } else if (this.activePanel === kind) {
      this.sheetOpen = false;
      this.activePanel = MediaPanelKind.None;
    }
  }

  private openPanel(kind: MediaPanelKind): void {
    this.activePanel = kind;
    this.sheetOpen = true;
    // 每次打开重测窗口高 → 手机初始面板高与半屏 detent 精确对齐 (窗口尺寸变化后仍准)
    this.refreshPanelHeight();
  }

  /** 平板/2in1 判断 (deviceInfo 设备类型; 手机恒 detents 形态, 契约 §2.1.A;
   *  同模块惯例见 TGMusicBubble.ets / TGVoiceBubble.ets) */
  private isTabletOr2in1(): boolean {
    const t: string = deviceInfo.deviceType;
    return t === 'tablet' || t === '2in1';
  }

  /** 窗口高 → 面板高: 手机 = 半屏 (MEDIUM detent 精确对齐, 下界 160 防横屏矮窗裁剪);
   *  平板/2in1 = clampPanelHeight (CENTER 定高; 原三面板内部计算同款)。失败保留默认 320 */
  private refreshPanelHeight(): void {
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      window.getLastWindow(ctx).then((win: window.Window) => {
        try {
          const rect = win.getWindowProperties().windowRect;
          const h: number = this.getUIContext().px2vp(rect.height);
          if (h > 0) {
            this.panelHeight = this.isTabletOr2in1()
              ? clampPanelHeight(h)
              : Math.max(160, Math.round(h / 2));
          }
        } catch (e) {
          // 单位换算异常: 保留默认高度
        }
      }).catch(() => {
        // getLastWindow 失败 (早期/异常环境): 保留默认高度
      });
    } catch (e) {
      // 保留默认高度
    }
  }

  /** Sheet 内容: 当前展开的面板 (单一 bindSheet 内页切换, 任一时刻至多一个) */
  @Builder
  sheetContentBuilder() {
    Column() {
      if (this.activePanel === MediaPanelKind.Stickers) {
        StickerPanel({
          panelHeight: this.panelHeight,
          onSend: (item: StickerItem) => {
            this.onSendSticker(item);
          }
        })
      } else if (this.activePanel === MediaPanelKind.Emoji) {
        EmojiPanel({
          panelHeight: this.panelHeight,
          onSend: (e: string) => {
            this.onSendEmoji(e);
          },
          // R13 10-A: 骰子入口上抛 (透传而非本组件处理, 与贴纸/GIF 同模式)
          onSendDice: (e: string) => {
            this.onSendDice(e);
          },
          // R18B 38-5: stake 选额上抛 (同透传模式)
          onSendStakeDice: (amount: number) => {
            this.onSendStakeDice(amount);
          },
          // R22 10-2b: 自定义表情上抛 (同透传模式; R14 10b 联动待办 #1 预登记的本文件透传)
          onSendCustomEmoji: (id: string) => {
            this.onSendCustomEmoji(id);
          }
        })
      } else if (this.activePanel === MediaPanelKind.Gifs) {
        GifPanel({
          panelHeight: this.panelHeight,
          onSend: (g: GifItem) => {
            this.onSendGif(g);
          }
        })
      }
    }
    .width('100%')
    .height('100%')
  }

  /** Sheet 形态 (契约 §2.1.A): 手机 detents 半屏/全屏 + onHeightDidChange 同步面板高;
   *  平板/2in1 CENTER 固定宽 380vp + 定高 (内容与 Sheet 高度一致) */
  private sheetOptions(): SheetOptions {
    if (this.isTabletOr2in1()) {
      return {
        preferType: SheetType.CENTER,
        width: 380,
        height: this.panelHeight,
        showClose: true,
        dragBar: true,
        // 契约 §3 #10: 关闭必复位 — 遮罩点击/下滑/关闭钮/返回键收起, 复位全部 @Local,
        // 二次打开全新状态无残留; 用户路径收起时父级开关仍为 true → 上抛 onClose 同步复位
        // (程序化关闭父级开关已 false, 不上抛; 时序判定同 TGComposePanel 附件 Sheet 范式)
        onDisappear: () => {
          this.sheetOpen = false;
          this.activePanel = MediaPanelKind.None;
          if (this.showStickers || this.showEmoji || this.showGifs) {
            this.onClose();
          }
        }
      };
    }
    return {
      detents: [SheetSize.MEDIUM, SheetSize.LARGE],
      showClose: true,
      dragBar: true,
      // 面板高跟随 Sheet 实际高 (拖拽切档 MEDIUM↔LARGE 无缝填充, 底部无空档)
      onHeightDidChange: (newHeight: number) => {
        this.panelHeight = Math.max(160, newHeight);
      },
      // 契约 §3 #10: 关闭必复位 (同上)
      onDisappear: () => {
        this.sheetOpen = false;
        this.activePanel = MediaPanelKind.None;
        if (this.showStickers || this.showEmoji || this.showGifs) {
          this.onClose();
        }
      }
    };
  }

  build() {
    // 挂载点 = 0 高透明锚 (项目内已验证惯例 TGSendMenu / TGPollComposer): Sheet 内容由系统
    // 弹层渲染, 与挂载点尺寸/位置无关 — 根治「0 高 Stack + offset 承载可见框被裁切/不显示」
    // 框不可见根因族 (契约 REFACTOR §3 #4 #5); 父级 .position 锚定与输入行布局不受影响
    Stack()
      .width('100%')
      .height(0)
      .hitTestBehavior(HitTestMode.Transparent)
      .bindSheet($$this.sheetOpen, this.sheetContentBuilder(), this.sheetOptions())
  }
}

// ==================== Dispatcher L6 Sheet 查询 (v3 闭环 #16, 契约 §2.1 第 6 层) ====================
// 本组件承载表情/贴纸/GIF 面板 bindSheet (@Local sheetOpen = 框架弹层真实显隐)。
// 实例 aboutToAppear 注册 / aboutToDisappear 复位, 查询与组件生命周期同步 (防模块级
// 粘滞布尔, 坑 #7 同族); 卸载后恒 false。
// 注: Composer.hasComposeSheetOpen() 已含三面板请求开关 (showEmoji/showStickers/showGifs),
// 本查询为框架层 sheetOpen 真值, 供 MainWindow.backQuery 二选一并入 L6 sheetOpen。

let mediaSheetSnapshot: (() => boolean) | null = null;

/** 表情/贴纸/GIF 面板 Sheet 是否展开 (框架 bindSheet 真值)。 */
export function isMediaSheetOpen(): boolean {
  return mediaSheetSnapshot !== null && mediaSheetSnapshot();
}

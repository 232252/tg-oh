/**
 * 输入栏主体行 (从 Composer.build 抽出)
 *
 * 职责: 输入行整行 —— Bot 命令按钮 (TGBotCommands) + 附件 (TGAttachButton) + 录音 (TGRecordButton)
 * + 面板切换 (TGComposerToolbar) + SendAs (TGSendAsButton) + TextArea 输入框 + 开关行
 * (TGComposerToggles) + 字符计数 + 慢速指示 (TGSlowModeIndicator) + 发送 (TGSendButton)。
 * 纯展示 + 转发: 文本/面板显隐/录音态等全部受控于父级 (Composer), 变更经 onXxx 回调上抛;
 * 例外: 慢速模式指示 (TGSlowModeIndicator) 在父级未接线 (slowModeDelay=0) 时自行从
 * Dialogs.getSelected().__tdChat.slowModeDelay 读取并本地倒计时 (B36 P2-07 手机端恒 0 回归修复);
 * 输入框的 onChange/onKeyPreIme 业务体 (草稿/联想检测/Enter 发送/Esc 关面板) 由 Composer 持有,
 * 本组件仅绑定转发。
 *
 * props/回调 (全部必传):
 * - botShow/botVisible/botCommands + onBotToggle/onBotPick: Bot 命令菜单
 * - attachMenuOpen/showLocation/locLat/locLng + onToggleMenu/onPick/onPaste/onPasteError/onLatChange/onLngChange/onSendLocation: 附件按钮
 * - recording/timeLabel/locked/recordMode + onModeChange/onPreviewSurfaceReady
 *   + onToggleRecord/onPressStart/onPressEnd/onPanStart/onPanUpdate/onPanEnd: 语音/视频录制
 *   (recordMode 切换经 onModeChange 上抛; 视频取景 surface 就绪经 onPreviewSurfaceReady 上抛)
 * - showEmoji/showStickers/showGifs + onEmoji/onSticker/onGif: 面板切换
 * - sendAsSenders/sendAsCurrent/sendAsVisible + onSendAsToggle/onSendAsPick: SendAs
 * - taController/text/placeholder + onTextChange/onEditorKey: 输入框
 * - showSilent/silentOn/linkOn + onToggleSilent/onToggleLink: 无声/链接预览开关
 * - textLength: 字符计数; slowModeCountdown/slowModeDelay: 慢速指示
 * - sendLabel/sendEnabled/canSchedule + onSend/onSchedule: 发送按钮
 *
 * 样式与 Composer 原实现逐像素一致 (未知主题/默认外观零变化; R41 A10 起 TextArea 底色/边框
 * 随会话表情主题 tint, 未设主题时回落原像素一致外观)。
 */
import { TGBotCommands, BotCommandItem } from './TGBotCommands';
import { TGAttachButton } from './TGAttachButton';
import { TGAttachMenuLayer } from './TGAttachMenuLayer';
import { TGRecordButton } from './TGRecordButton';
import { TGComposerToolbar } from './TGComposerToolbar';
import { TGSendAsButton } from './TGSendAsButton';
import { TGComposerToggles } from './TGComposerToggles';
import { TGSlowModeIndicator } from './TGSlowModeIndicator';
import { TGSendButton } from './TGSendButton';
import { TGSendMenu, SendMenuOptions, defaultSendMenuOptions } from './TGSendMenu';
import { Dialogs, rs } from '@tgoh/core';
import { ChatMessageSender, TGDialog } from '@tgoh/core';
import { TGRecordMode } from '@tgoh/utils';
import { avatarColor } from '@tgoh/uicomponents';
import { SYM_STAR } from '@tgoh/uicomponents';
import { ChatThemeStore } from '@tgoh/core'; // R41 A10: 会话主题缓存 (输入行 TextArea 底色/边框消费)
import { ThemeManager } from '@tgoh/uicomponents'; // R41 A10: 深色轨判定 (同 MessageBubble/Composer)
import { deviceInfo } from '@kit.BasicServicesKit'; // 平板/2in1 判定 (附件菜单 Sheet 形态, 同 TGSendAsButton/TGMediaPanels)

@ComponentV2
export struct TGComposePanel {

  // Bot 命令菜单
  @Param botShow: boolean = false;
  @Param botVisible: boolean = false;
  @Param botCommands: BotCommandItem[] = [];
  @Param onBotToggle: () => void = () => {};
  @Param onBotPick: (cmd: BotCommandItem) => void = () => {};
  // 附件按钮
  @Param attachMenuOpen: boolean = false;
  @Param showLocation: boolean = false;
  @Param locLat: string = '';
  @Param locLng: string = '';
  @Param onToggleMenu: () => void = () => {};
  @Param onPick: (type: string) => void = () => {};
  @Param onPaste: () => void = () => {};
  @Param onPasteError: () => void = () => {};
  @Param onLatChange: (v: string) => void = () => {};
  @Param onLngChange: (v: string) => void = () => {};
  @Param onSendLocation: () => void = () => {};
  // 语音录音按钮
  @Param recording: boolean = false;
  @Param timeLabel: string = '';
  @Param locked: boolean = false;
  /** 录制类型 (05-2/09-1: 'voice'|'video'; 切换菜单选定后上抛父级, 父级切换采集管线) */
  @Param recordMode: TGRecordMode = 'voice';
  @Param onModeChange: (mode: TGRecordMode) => void = () => {};
  /** 视频取景 XComponent surface 就绪上抛 (父级绑定 CameraKit/AVRecorder) */
  @Param onPreviewSurfaceReady: (surfaceId: string) => void = () => {};
  @Param onToggleRecord: () => void = () => {};
  @Param onPressStart: () => void = () => {};
  @Param onPressEnd: () => void = () => {};
  @Param onPanStart: () => void = () => {};
  @Param onPanUpdate: (event: GestureEvent) => void = () => {};
  @Param onPanEnd: () => void = () => {};
  // emoji/贴纸/GIF 面板切换按钮 (@Param 单向下行: 父级 Composer @Local 开关变化自动传导刷新,
  // 开关高亮与面板渲染同源 — V2 装饰器矩阵见契约 §7)
  @Param showEmoji: boolean = false;
  @Param showStickers: boolean = false;
  @Param showGifs: boolean = false;
  @Param onEmoji: () => void = () => {};
  @Param onSticker: () => void = () => {};
  @Param onGif: () => void = () => {};
  // SendAs 发送者选择
  @Param sendAsSenders: ChatMessageSender[] = [];
  @Param sendAsCurrent: number = 0;
  @Param sendAsVisible: boolean = false;
  @Param onSendAsToggle: () => void = () => {};
  @Param onSendAsPick: (s: ChatMessageSender) => void = () => {};
  // 输入框
  @Param taController: TextAreaController = new TextAreaController();
  @Param text: string = '';
  @Param placeholder: string | Resource = '';
  @Param onTextChange: (v: string) => void = () => {};
  @Param onEditorKey: (event: KeyEvent) => boolean = () => false;
  // 无声发送/链接预览开关
  @Param showSilent: boolean = false;
  @Param silentOn: boolean = false;
  @Param linkOn: boolean = false;
  @Param onToggleSilent: () => void = () => {};
  @Param onToggleLink: () => void = () => {};
  // 字符计数
  @Param textLength: number = 0;
  // 慢速模式指示
  @Param slowModeCountdown: number = 0;
  @Param slowModeDelay: number = 0;
  /** 本地慢速延时兜底 (父级 slowModeDelay 为 0 时从当前会话 TGChat.slowModeDelay 读取; B36 P2-07) */
  @Local localSlowModeDelay: number = 0;
  /** 本地慢速倒计时兜底 (父级未接管时发送后自行启动, 参照 pc/history/Composer.startSlowModeCountdown) */
  @Local localCountdown: number = 0;
  private slowModeTimer: number = -1;
  /** 本地慢速状态会话守卫 (切会话重置, 防跨会话残留) */
  private lastSlowChatId: number = 0;
  // 发送按钮
  @Param sendLabel: string = '';
  @Param sendEnabled: boolean = false;
  @Param canSchedule: boolean = false;
  /** R55 FIX-07 (T1-4): 发送回调 — 第二参结构体模式 (与 TGSendMenu 同契约; 无提醒时以默认选项调用) */
  @Param onSend: (text: string, options: SendMenuOptions) => void = () => {};
  @Param onSchedule: () => void = () => {};
  /** 窄宽度标记 (输入行宽 < 600vp 时隐藏计数/慢速/SendAs 等次要元素, 保证 TextArea 与发送按钮不被挤出屏幕;
   *  无声/链接预览开关不隐藏, 折叠进发送按钮长按菜单, 手机模式功能不可达问题见下方 TGSendButton 区块) */
  @Local narrow: boolean = false;
  /** 发送按钮长按折叠菜单展开态 (长按发送按钮弹出, 含定时发送/无声发送/链接预览; 宽窄屏共用, 对齐 PC) */
  @Local sendMenuOpen: boolean = false;
  /** 附件菜单 Sheet 显隐 (bindSheet $$ 双向绑定 — 遮罩点击/下滑/关闭钮/返回键收起自动复位;
   *  打开经 @Monitor('attachMenuOpen') 跟随父级 Composer.showAttachMenu; 收起经 onDisappear
   *  复位并按 attachMenuOpen 现值上抛 onToggleMenu 同步宿主, 二次打开无残留 (契约 §3 #10)) */
  @Local attachSheetOpen: boolean = false;
  /** R41 A10: 会话表情主题变更 tick (ChatThemeStore.onChange 驱动; 仅当前选中会话变更时自增,
   *  经 inputBgColor/inputBorderColor 的 @State 依赖 → TextArea 底色/边框随主题重渲染;
   *  主题按会话维度缓存于 ChatThemeStore, 输入行按当前会话 chatId 实时查表 → 切会话/切号天然回落, 无残留) */
  @Local themeTick: number = 0;
  /** R41 A10: 主题变更回调 — 事件会话 == 当前选中会话才自增 (输入行按当前会话查主题;
   *  回调比对选中会话 id, 非当前会话的主题变更不触发重渲染) */
  private themeCb: (chatId: number) => void = (chatId: number) => {
    if (chatId === Dialogs.getInstance().getSelectedId()) {
      this.themeTick++;
    }
  };

  /** 窄屏 SendAs 面板底贴发送菜单 Sheet 顶上方 6vp: TGSendMenu bindSheet 高 260 − 发送按钮
   *  Stack 顶到窗口底 106 (dock 52 + 行上 padding 10 + 按钮 44) + 间距 6 = 160。
   *  TGSendMenu 已 Sheet 化 (不再占输入行内流式空间), 旧 sendMenuHeight() 镜像公式作废:
   *  面板直接锚 Sheet 顶 — 无空隙、不被 Sheet 遮挡; 多行输入/无 dock 时面板仅上移, 不裁切 */
  private readonly sendAsSheetClearance: number = 160;

  /** 窄屏 SendAs 面板高度 (行数*44 + padding 8; 限高 240, 同 TGSendAsButton) */
  private sendAsPanelHeight(): number {
    return Math.min(240, this.sendAsSenders.length * 44 + 8);
  }

  /** 附件菜单 Sheet 显隐跟随父级 (Composer.showAttachMenu → @Param attachMenuOpen 变化
   *  → 本字段同步 → 弹层开合; 程序化关闭 (onPick 父级先置 false) 先于 onDisappear,
   *  用户收起时仍为 true → onDisappear 上抛 onToggleMenu, 无时序依赖 (契约 §3 #10)) */
  @Monitor('attachMenuOpen')
  private syncAttachSheetFromParam(): void {
    this.attachSheetOpen = this.attachMenuOpen;
  }

  /** 平板/2in1 判断 (deviceInfo 设备类型; 手机恒 detents 底部弹 — 契约 §2.1.A;
   *  同模块惯例见 TGSendAsButton / TGMediaPanels / TGComposeOverlays) */
  private isTabletOr2in1(): boolean {
    const t: string = deviceInfo.deviceType;
    return t === 'tablet' || t === '2in1';
  }

  /** 附件菜单 Sheet 形态 (契约 §2.1.A / REFERENCE §3.11「附件菜单 7 项 → bindSheet, 挂聊天根,
   *  高度内容自适应」; TGAttachMenuLayer 头注释定案): 手机 detents 半屏/全屏;
   *  平板/2in1 SheetType.CENTER 固定宽 420vp (契约 360-420vp 区间) + 定高 340
   *  (内容高上限 320, 340 内不溢出)。关闭路径统一: 遮罩外点击/下滑/✕/返回键 → 弹层收起 →
   *  onDisappear 复位 @Local 并按 attachMenuOpen 现值上抛 onToggleMenu 同步父级
   *  (程序化关闭父级开关已 false 不上抛; 契约 §3 #10 二次打开无残留) */
  private attachSheetOptions(): SheetOptions {
    if (this.isTabletOr2in1()) {
      return {
        preferType: SheetType.CENTER,
        width: 420,
        height: 340,
        showClose: true,
        dragBar: true,
        onDisappear: () => {
          this.attachSheetOpen = false;
          if (this.attachMenuOpen) {
            this.onToggleMenu();
          }
        }
      };
    }
    return {
      detents: [SheetSize.MEDIUM, SheetSize.LARGE],
      showClose: true,
      dragBar: true,
      onDisappear: () => {
        this.attachSheetOpen = false;
        if (this.attachMenuOpen) {
          this.onToggleMenu();
        }
      }
    };
  }

  /** 附件菜单 Sheet 内容 (TGAttachMenuLayer: 7 项 + PasteButton 免权限粘贴 + 位置输入区;
   *  挂载条件与 attachSheetOpen 同步 — Sheet 弹出期间恒在, 收起后随父级复位卸载) */
  @Builder
  attachSheetBuilder() {
    if (this.attachMenuOpen) {
      TGAttachMenuLayer({
        showLocation: this.showLocation,
        locLat: this.locLat,
        locLng: this.locLng,
        onPick: (type: string): void => {
          this.onPick(type);
        },
        onPaste: () => { this.onPaste(); },
        onPasteError: () => { this.onPasteError(); },
        onLatChange: (v: string) => { this.onLatChange(v); },
        onLngChange: (v: string) => { this.onLngChange(v); },
        onSendLocation: () => { this.onSendLocation(); },
        onClose: () => { this.onToggleMenu(); }
      })
    }
  }

  aboutToAppear(): void {
    // 附件菜单 Sheet 防御性同步 (父级恒以 attachMenuOpen=false 挂载本组件; 防极端初始 true 时弹层不弹)
    this.attachSheetOpen = this.attachMenuOpen;
    // 慢速模式本地兜底: 订阅会话变化同步延时 (参照 pc/history/Composer.draftWatchCb 时机)
    Dialogs.getInstance().onChanged(this.slowModeWatchCb);
    this.syncLocalSlowMode();
    // R41 A10: 订阅会话主题变更 (输入行 TextArea 底色/边框随主题; 销毁配对 removeChangeListener, 见 aboutToDisappear)
    ChatThemeStore.instance.onChange(this.themeCb);
  }

  aboutToDisappear(): void {
    Dialogs.getInstance().removeListener(this.slowModeWatchCb);
    // R41 A10: 退订会话主题变更 (与 aboutToAppear 配对, 防监听器泄漏)
    ChatThemeStore.instance.removeChangeListener(this.themeCb);
    if (this.slowModeTimer >= 0) {
      clearInterval(this.slowModeTimer);
      this.slowModeTimer = -1;
    }
  }

  /** 会话变化回调: 同步本地慢速延时, 切会话重置本地倒计时 */
  private slowModeWatchCb: (dialogs: TGDialog[]) => void = () => {
    this.syncLocalSlowMode();
  };

  /** 从当前会话同步本地慢速延时 (父级 slowModeDelay 为 0 时兜底; 切会话重置倒计时防跨会话残留) */
  private syncLocalSlowMode(): void {
    const dlg = Dialogs.getInstance().getSelected();
    const id = dlg ? dlg.id : 0;
    if (id !== this.lastSlowChatId) {
      this.lastSlowChatId = id;
      this.localCountdown = 0;
      if (this.slowModeTimer >= 0) {
        clearInterval(this.slowModeTimer);
        this.slowModeTimer = -1;
      }
    }
    this.localSlowModeDelay = (dlg && dlg.__tdChat) ? dlg.__tdChat.slowModeDelay : 0;
  }

  /** 发送后启动本地慢速倒计时 (参照 pc/history/Composer.doSend → startSlowModeCountdown;
   *  父级已接管 (slowModeDelay>0) 或倒计时已运行时跳过, 防双计时器竞争) */
  private startLocalCountdown(): void {
    if (this.slowModeDelay > 0 || this.localCountdown > 0) return;
    const delay = this.localSlowModeDelay;
    if (delay <= 0) return;
    this.localCountdown = delay;
    if (this.slowModeTimer >= 0) {
      clearInterval(this.slowModeTimer);
    }
    this.slowModeTimer = setInterval(() => {
      if (this.localCountdown > 0) {
        this.localCountdown--;
      }
      if (this.localCountdown <= 0) {
        clearInterval(this.slowModeTimer);
        this.slowModeTimer = -1;
      }
    }, 1000) as number;
  }

  // ===== R41 A10: 输入行 TextArea 主题化 (会话表情主题消费; 主题数据面见 ChatThemeStore) =====

  /** 当前会话主题主色 (渐变 start; 未设置/未知主题 → null, 调用方回落默认;
   *  深色轨随 ThemeManager.isDark; 消费模式同 MessageBubble.themeMainColor/Composer.composerBgColor) */
  private themeMainColor(): string | null {
    const g = ChatThemeStore.instance.gradientOf(Dialogs.getInstance().getSelectedId(), ThemeManager.instance.isDark);
    return g !== null ? g.start : null;
  }

  /** 十六进制颜色按比例混合 (base 为底, over 覆盖 ratio; 结果 '#RRGGBB'; 纯数值运算,
   *  不依赖 Color 混色 API; 与 MessageBubble/Composer 同实现 — 任务范围仅本文件, 不做跨文件导出;
   *  底衬色硬编码与 resources 对应 (pc_header/pc_divider, 深浅双轨)) */
  private mixHex(base: string, over: string, ratio: number): string {
    const br = parseInt(base.substring(1, 3), 16);
    const bg = parseInt(base.substring(3, 5), 16);
    const bb = parseInt(base.substring(5, 7), 16);
    const or = parseInt(over.substring(1, 3), 16);
    const og = parseInt(over.substring(3, 5), 16);
    const ob = parseInt(over.substring(5, 7), 16);
    const r = Math.round(br + (or - br) * ratio);
    const g = Math.round(bg + (og - bg) * ratio);
    const b = Math.round(bb + (ob - bb) * ratio);
    return '#' + r.toString(16).padStart(2, '0') + g.toString(16).padStart(2, '0') + b.toString(16).padStart(2, '0');
  }

  /** TextArea 底色 (R41 A10: 主题主色低比例 tint 入 pc_header 底衬 (12%, 同入站气泡 tint 比例;
   *  底衬 #F0F2F5/#171A1F 硬编码对应 resources pc_header, 深浅双轨);
   *  未知/未设置主题 → 回落 pc_header 资源 (零变化, 同 R39 FIX-04 chatBgGradient 回退语义);
   *  tick 为 @State 依赖载体 (同 Composer.composerBgColor 先例), 主题变更经 themeTick 自增触发重渲染) */
  private inputBgColor(tick: number): ResourceColor {
    const theme = this.themeMainColor();
    if (theme !== null) {
      return this.mixHex(ThemeManager.instance.isDark ? '#171A1F' : '#F0F2F5', theme, 0.12);
    }
    return $r('app.color.pc_header');
  }

  /** TextArea 边框色 (R41 A10: 主题激活时主题主色 50% 混入 pc_divider 底衬
   *  (#E0E2E5/#2A2F36 硬编码对应 resources pc_divider) 的 1vp 实线 — 主题可辨识且与
   *  输入区边框语义同族; 未知主题 → 回落 ArkUI TextArea/TextInput 默认边框色 #33182431
   *  (1vp 实线, 深浅色模式同值 — 与未设 .border 时框架默认逐像素一致, 零变化回退)) */
  private inputBorderColor(tick: number): ResourceColor {
    const theme = this.themeMainColor();
    if (theme !== null) {
      return this.mixHex(ThemeManager.instance.isDark ? '#2A2F36' : '#E0E2E5', theme, 0.5);
    }
    return '#33182431';
  }

  build() {
    Row() {
      // Bot命令菜单 (TGBotCommands)
      if (this.botShow) {
        TGBotCommands({
          visible: this.botVisible,
          commands: this.botCommands,
          onToggle: () => { this.onBotToggle(); },
          onPick: (cmd: BotCommandItem) => { this.onBotPick(cmd); }
        })
      }

      // 附件按钮 (TGAttachButton: 📎; 菜单浮层已 Sheet 化, 见本文件 attachSheetBuilder)
      TGAttachButton({
        onToggleMenu: () => {
          this.onToggleMenu();
        }
      })

      // 语音/视频消息按钮 (TGRecordButton: 点击开始/停止 → 上滑锁定 → 点击发送; 长按切换语音/视频)
      TGRecordButton({
        recording: this.recording,
        timeLabel: this.timeLabel,
        locked: this.locked,
        mode: this.recordMode,
        onModeChange: (mode: TGRecordMode): void => { this.onModeChange(mode); },
        onPreviewSurfaceReady: (surfaceId: string): void => { this.onPreviewSurfaceReady(surfaceId); },
        onToggle: () => { this.onToggleRecord(); },
        onPressStart: () => { this.onPressStart(); },
        onPressEnd: () => { this.onPressEnd(); },
        onPanStart: () => { this.onPanStart(); },
        onPanUpdate: (event: GestureEvent) => { this.onPanUpdate(event); },
        onPanEnd: () => { this.onPanEnd(); }
      })
      // emoji/贴纸/GIF 面板切换按钮 (TGComposerToolbar)
      TGComposerToolbar({
        showEmoji: this.showEmoji,
        showStickers: this.showStickers,
        showGifs: this.showGifs,
        onEmoji: () => {
          this.onEmoji();
        },
        onSticker: () => {
          this.onSticker();
        },
        onGif: () => {
          this.onGif();
        }
      })

      // SendAs 发送者选择 (超级群/频道多管理员; 无可用发送者或窄宽度时隐藏 — 窄屏折叠进发送按钮长按菜单)
      if (!this.narrow && this.sendAsSenders.length > 0) {
        TGSendAsButton({
          senders: this.sendAsSenders,
          currentId: this.sendAsCurrent,
          visible: this.sendAsVisible,
          onToggle: () => { this.onSendAsToggle(); },
          onPick: (s: ChatMessageSender) => { this.onSendAsPick(s); }
        })
      }

      TextArea({ text: this.text, placeholder: this.placeholder, controller: this.taController })
        .layoutWeight(1)
        // 固定 height(44) 改自适应撑高 (多行输入不再被裁剪; ArkUI TextArea 无固定 height 随内容增高)
        .constraintSize({ minHeight: 44, maxHeight: 160 })
        .fontSize(15)
        .backgroundColor(this.inputBgColor(this.themeTick))
        .borderRadius(10)
        // R41 A10: 主题激活时 1vp 主题色边框 (主题主色 50% 混入 pc_divider); 未知主题回落框架默认边框色 #33182431
        .border({ width: 1, color: this.inputBorderColor(this.themeTick) })
        .padding({ left: 12, right: 12 })
        // 不再用 maxLength 硬截断 — 允许输入超长文本, 超过 4096 时提示『发送为文件』
        // (doSend 对超长文本拦截, 防被服务器拒绝; 计数器同步显示实际长度)
        .onChange((v: string) => {
          this.onTextChange(v);
        })
        // Enter/Esc 消费改用 onKeyPreIme (API 12+): onKeyEvent 的 boolean 返回值被框架丢弃,
        // Enter 发送后 TextArea 仍会插入 \n 残留空行并污染草稿; onKeyPreIme 在事件传给输入法
        // 之前回调, 对 Enter/Esc 返回 true 可真正消费 (普通字符返回 false 正常放行输入)
        .onKeyPreIme((event: KeyEvent): boolean => {
          return this.onEditorKey(event);
        })

      // 无声发送/链接预览开关 (TGComposerToggles)
      // 窄宽度 (<600vp) 不渲染内联开关 (固定宽子项 附件 40+录音 36+工具条 108+开关 84+发送~68
      // 会挤到 TextArea 宽度归零, 频道会话 (showSilent=true) 输入框直接消失);
      // 功能折叠进发送按钮长按菜单 (见下方 TGSendButton 区块), 手机模式保持可达
      if (!this.narrow) {
        TGComposerToggles({
          showSilent: this.showSilent,
          silentOn: this.silentOn,
          linkOn: this.linkOn,
          onToggleSilent: () => {
            this.onToggleSilent();
          },
          onToggleLink: () => {
            this.onToggleLink();
          }
        })
      }

      // 字符计数 (PC CharactersLimitLabel; 超 90% 变红提示接近上限; 窄宽度隐藏防挤出发送按钮)
      if (!this.narrow && this.textLength > 0) {
        Text(this.textLength + '/4096')
          .fontSize(11)
          .fontColor(this.textLength > 3600 ? $r('app.color.pc_red') : $r('app.color.pc_text_hint'))
          .margin({ left: 4 })
      }

      // 慢速模式倒计时指示 (TGSlowModeIndicator; 窄宽度隐藏, 发送按钮标签已带倒计时;
      // countdown/delay 父级传入优先, 为 0 时用本地兜底值 — 父级未接线也非恒 0)
      if (!this.narrow) {
        TGSlowModeIndicator({
          countdown: this.slowModeCountdown > 0 ? this.slowModeCountdown : this.localCountdown,
          delay: this.slowModeDelay > 0 ? this.slowModeDelay : this.localSlowModeDelay
        })
      }

      // 发送按钮 (TGSendButton) — 长按弹出折叠菜单 (对齐 PC: tdesktop 长按/右键发送按钮弹出发送菜单,
      // 含定时发送/无声发送/链接预览); 窄屏下内联开关/计数/慢速/SendAs 已隐藏, 功能全部折叠到此菜单,
      // 手机模式功能不再不可达; 宽屏开关仍内联, 长按菜单与内联并存 (tdesktop 同款)
      Stack({ alignContent: Alignment.BottomEnd }) {
        TGSendButton({
          label: this.sendLabel,
          isEnabled: this.sendEnabled,
          canSchedule: this.canSchedule,
          onLongPressMenu: () => {
            this.sendMenuOpen = !this.sendMenuOpen;
          },
          onSend: () => {
            this.sendMenuOpen = false;
            // R55 FIX-07 (T1-4): 普通发送按钮 0 参 → 默认选项转发 (remindAt=0 即时发送)
            this.onSend('', defaultSendMenuOptions());
            // 慢速模式本地兜底: 发送后启动倒计时 (父级未接管时手机端指示不恒 0)
            this.startLocalCountdown();
          },
          onSchedule: () => {
            this.sendMenuOpen = false;
            this.onSchedule();
          }
        })
        if (this.sendMenuOpen) {
          // 发送菜单 (TGSendMenu: 定时发送/无声发送/链接预览, 点击先关菜单再执行; 宽窄屏长按发送按钮均弹出)
          TGSendMenu({
            canSchedule: this.canSchedule,
            showSilent: this.showSilent,
            silentOn: this.silentOn,
            linkOn: this.linkOn,
            onClose: () => { this.sendMenuOpen = false; },
            // R55 FIX-07 (T1-4): 发送菜单「提醒我」选中时间经第二参 options.remindAt 透传父级
            onSend: (t: string, o: SendMenuOptions) => { this.onSend(t, o); },
            onSchedule: () => {
              this.sendMenuOpen = false;
              this.onSchedule();
            },
            onToggleSilent: () => {
              this.sendMenuOpen = false;
              this.onToggleSilent();
            },
            onToggleLink: () => {
              this.sendMenuOpen = false;
              this.onToggleLink();
            }
          })
          // 窄屏 SendAs 折叠进发送菜单: 内联 TGSendAsButton 已隐藏, 发送者列表锚定在发送
          // 菜单 Sheet 顶上方供切换 (多管理员频道手机模式可切换身份; 行样式同 TGSendAsButton)
          if (this.narrow && this.sendAsSenders.length > 0) {
            Column() {
              List() {
                ForEach(this.sendAsSenders, (s: ChatMessageSender) => {
                  ListItem() {
                    Row() {
                      Text(s.senderName.charAt(0).toUpperCase())
                        .width(28)
                        .height(28)
                        .fontSize(12)
                        .fontColor(Color.White)
                        .textAlign(TextAlign.Center)
                        .backgroundColor(avatarColor(s.senderId))
                        .borderRadius(14)
                      Text(s.senderName)
                        .fontSize(13)
                        .fontColor($r('app.color.pc_text'))
                        .maxLines(1)
                        .layoutWeight(1)
                        .margin({ left: 8 })
                      if (s.senderId === this.sendAsCurrent) {
                        Text('✓')
                          .fontSize(14)
                          .fontColor($r('app.color.pc_accent'))
                      } else if (s.needsPremium) {
                        SymbolGlyph(SYM_STAR)
                          .fontSize(11)
                          .fontColor([$r('app.color.pc_accent')])
                      }
                    }
                    .width('100%')
                    .height(44)
                    .padding({ left: 10, right: 10 })
                    .onClick(() => {
                      this.sendMenuOpen = false;
                      this.onSendAsPick(s);
                    })
                  }
                }, (s: ChatMessageSender) => String(s.senderId))
              }
              .width('100%')
              .height(this.sendAsPanelHeight() - 8)
              .scrollBar(BarState.Off)
            }
            .width(220)
            .backgroundColor($r('app.color.pc_header'))
            .borderRadius(10)
            .shadow({ radius: 16, color: $r('app.color.pc_shadow'), offsetY: 4 })
            .border({ width: 1, color: $r('app.color.pc_divider') })
            // 面板底贴发送菜单 Sheet 顶上方 6vp (TGSendMenu 已 Sheet 化, 不再有输入行内
            // 菜单可堆叠 — y = sendAsSheetClearance + 面板高, 见常量注释; 旧 sendMenuHeight
            // 镜像公式会随会话类型/文本态产生空隙或被 Sheet 遮挡);
            // 右缘对齐发送按钮右缘 (按钮占宽 72 = minWidth 64 + margin 8, 同 TGSendMenu 定位约定):
            // 220 宽面板左移 148 (=220-72); 原 -48 与菜单左缘对齐会把面板右缘推出屏幕约 100vp
            // (✓/星标指示符与发送者名右侧被窗口裁掉), 窄屏下更严重
            .position({ x: -148, y: -(this.sendAsSheetClearance + this.sendAsPanelHeight()) })
            .zIndex(10)
            .accessibilityText(rs('composer_pick_sender', '选择发送者'))
          }
        }
      }

      // 附件菜单 Sheet 锚点 (零尺寸占位, 不参与输入行布局): 弹层为窗口级面板 —
      // 根治「菜单画进 40×44 按钮容器内被父容器裁切」框不可见 (契约 §3 #2/#4);
      // 内容见 attachSheetBuilder, 形态/关闭路径见 attachSheetOptions
      // (同文件 TGSendMenu / 同模块 TGMediaPanels 已验证挂载惯例)
      Column()
        .width(0)
        .height(0)
        .bindSheet($$this.attachSheetOpen, this.attachSheetBuilder(), this.attachSheetOptions())
    }
    .width('100%')
    .padding({ left: 8, right: 12, top: 10, bottom: 10 })
    // 毛玻璃输入栏 (半透明底 + COMPONENT_ULTRA_THIN 材质)
    .backgroundColor($r('app.color.pc_header_glass'))
    .backgroundBlurStyle(BlurStyle.COMPONENT_ULTRA_THIN)
    .border({ width: { top: 1 }, color: $r('app.color.pc_divider') })
    // 输入行宽度跟踪: 窄屏 (<600vp) 隐藏次要按钮, 防 TextArea 塌陷/发送按钮挤出屏幕
    .onAreaChange((oldValue: Area, newValue: Area) => {
      // Area.width 类型为 Length (number|string|Resource), 非 number 时不做窄屏判定
      const w = newValue.width as number;
      const n = typeof w === 'number' && w > 0 && w < 600;
      if (n !== this.narrow) {
        this.narrow = n;
        // 恢复宽屏时收起折叠菜单, 防旋转/分栏切换后菜单残留
        if (!n) {
          this.sendMenuOpen = false;
        }
      }
    })
  }
}

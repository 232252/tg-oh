import { TGDialog, ChatType } from '@tgoh/core';
import { NotificationCenter, TGEvent } from '@tgoh/core';
import { ExternalLinkMods, SelectModeState } from '@tgoh/core';

// ==================== 全局键盘快捷键 (tdesktop core/shortcuts 子集) ====================
// keyCode 常量: ↑2012 ↓2013 F2022 J2026 K2027 L2028 M2029 E2021 ,2043 1..9=2001..2009 Enter2054 Esc2070 CtrlLeft2072 CtrlRight2073 ShiftLeft2047 ShiftRight2048
// 数字键 KEYCODE_1..9=2001..2009 (2017..2025 实为 KEYCODE_A..I, 勿用于数字快捷键)
// PgUp2068 PgDn2069: Ctrl+PgUp/PgDn=切换会话; AltLeft2045 AltRight2046: Alt+↑/↓=切换会话
// M2029: Ctrl+M=窗口最小化 / Ctrl+Shift+M=静音当前会话
// B11 多选态 (SelectModeState.active): Ctrl+C(2019)=复制选中 / Delete(2071)/退格(2055)=删除选中 / Esc=退出多选
// 陷阱: 2056 实为 KEYCODE_GRAVE('`'), 非 Delete; Delete 键 = KEYCODE_FORWARD_DEL=2071 (R52 修正, 原误记 2056)

/** 按键码具名常量 (对照 SDK @kit.InputKit KeyCode 官方命名; 数值自 API 9 起稳定 —
 *  项目惯例: 数值+KEYCODE_* 注释, 不 import KeyCode 枚举 (同 Composer/PCIconButton/SearchOverlay, R37-14 已核验跳过)) */
const KEY_UP: number = 2012;            // KEYCODE_DPAD_UP: ↑
const KEY_DOWN: number = 2013;          // KEYCODE_DPAD_DOWN: ↓
const KEY_F: number = 2022;             // KEYCODE_F
const KEY_K: number = 2027;             // KEYCODE_K
const KEY_J: number = 2026;             // KEYCODE_J (Ctrl+J 打开联系人)
const KEY_L: number = 2028;             // KEYCODE_L (Ctrl+L 锁屏)
const KEY_M: number = 2029;             // KEYCODE_M
const KEY_E: number = 2021;             // KEYCODE_E
const KEY_COMMA: number = 2043;         // KEYCODE_COMMA: ,
const KEY_1: number = 2001;             // KEYCODE_1
const KEY_9: number = 2009;             // KEYCODE_9
const KEY_0: number = 2000;             // KEYCODE_0
const KEY_ESC: number = 2070;           // KEYCODE_ESCAPE
const KEY_CTRL_LEFT: number = 2072;     // KEYCODE_CTRL_LEFT
const KEY_CTRL_RIGHT: number = 2073;    // KEYCODE_CTRL_RIGHT
const KEY_SHIFT_LEFT: number = 2047;    // KEYCODE_SHIFT_LEFT
const KEY_SHIFT_RIGHT: number = 2048;   // KEYCODE_SHIFT_RIGHT
const KEY_ALT_LEFT: number = 2045;      // KEYCODE_ALT_LEFT
const KEY_ALT_RIGHT: number = 2046;     // KEYCODE_ALT_RIGHT
const KEY_PGUP: number = 2068;          // KEYCODE_PAGE_UP
const KEY_PGDN: number = 2069;          // KEYCODE_PAGE_DOWN
const KEY_W: number = 2039;             // KEYCODE_W (Ctrl+W 关闭窗口)
const KEY_Q: number = 2033;             // KEYCODE_Q (Ctrl+Q 退出应用)
const KEY_R: number = 2034;             // KEYCODE_R (Ctrl+R 标为已读)
const KEY_S: number = 2035;             // KEYCODE_S (Ctrl+Shift+S 定时消息列表, R29-45-3)
const KEY_MOVE_HOME: number = 2081;     // KEYCODE_MOVE_HOME (Ctrl+Alt+Home 会话列表首)
const KEY_MOVE_END: number = 2082;      // KEYCODE_MOVE_END (Ctrl+Alt+End 会话列表尾)
const KEY_BACKSLASH: number = 2061;     // KEYCODE_BACKSLASH: \ (Ctrl+\ 聊天菜单降级)
const KEY_C: number = 2019;             // KEYCODE_C (Ctrl+C: 多选态复制选中文本)
const KEY_DEL: number = 2055;           // KEYCODE_DEL = 退格键 (多选态删除兜底; Ctrl+Backspace=删除会话)
const KEY_FORWARD_DEL: number = 2071;   // KEYCODE_FORWARD_DEL = Delete 键 (多选态删除;
                                        //  原误记 2056(=KEYCODE_GRAVE '`'), R52 修正; Ctrl+Shift+Delete=清除历史)
const KEY_A: number = 2017;             // KEYCODE_A (Ctrl+A: 多选全选, X16)
const KEY_D: number = 2020;             // KEYCODE_D (Ctrl+D: 按日期搜索入口, X16)
const KEY_N: number = 2030;             // KEYCODE_N (Ctrl+N: 新建聊天, X16)
const KEY_P: number = 2032;             // KEYCODE_P (Ctrl+Shift+P: 置顶/取消置顶, X16)
const KEY_MINUS: number = 2057;         // KEYCODE_MINUS: - (Ctrl+-: 字号缩小, X16)
const KEY_EQUALS: number = 2058;        // KEYCODE_EQUALS: = (Ctrl+=: 字号放大, X16; 同 tdesktop ctrl+=)
const KEY_PLUS: number = 2066;          // KEYCODE_PLUS: + 独立加号键 (Ctrl++: 字号放大, X16)

/** 快捷键动作 (id 见 ShortcutManager; index/delta 按动作类型携带参数) */
export interface ShortcutAction {
  id: string;
  index?: number;
  delta?: number;
}

/** P1 外链确认 Ctrl 跳过 / B11 选择模式静态标志:
 *  ExternalLinkMods / SelectModeState 已下沉 commons/core (三层架构 B3, D15),
 *  见 @tgoh/core 的 pc/mainwindow/ExternalLinkMods.ets; 本文件保留 ShortcutManager 等其余内容。 */

/** 快捷键判断所需 UI 状态 (Ctrl+F 会话内搜索判定 / 方向键切换会话的浮层判定; MainWindow 注入, 调用时求值) */
export interface ShortcutContext {
  selectedTitle: string;
  showLeft: boolean;
  viewMode: string;
  anyModal: boolean;
  /** X16: PC 形态门控 (MainWindow 注入: 手机/折叠展开 forceSingleColumn=true → false)。
   *  规范 19.2 标注快捷键为「PC 专属 lg/xl」, 手机接外接键盘时组合键不触发 (43 ③.3 门控缺失 P3) */
  isPcMode: boolean;
}

/**
 * 全局快捷键按键判断 (tdesktop core/shortcuts 子集; 从 MainWindow.onGlobalKey 拆出)。
 * 按键组合 → 动作 id, 动作执行留在 MainWindow (见 MainWindow.onGlobalKey 的 switch 分发)。
 */
export class ShortcutManager {
  /** 按键修饰状态 (ArkUI KeyEvent 无修饰键字段, 跟踪 Ctrl/Shift/Alt 键按下/抬起) */
  private keyMods: Set<number> = new Set();
  private ctx: () => ShortcutContext;

  constructor(ctx: () => ShortcutContext) {
    this.ctx = ctx;
  }

  /** 失焦清理按键修饰残留 (焦点移出窗口/进入输入框时 Ctrl/Shift/Alt 的 KeyUp 可能丢失,
   *  残留修饰位会让后续组合键误判; MainWindow 根节点 onBlur 调用) */
  clearMods(): void {
    this.keyMods.clear();
    ExternalLinkMods.ctrlDown = false;   // 外链 Ctrl 跳过标志同步复位 (防 KeyUp 丢失后误跳过确认)
  }

  /**
   * 全局按键处理 (挂根 Stack, MainWindow.onGlobalKey 调用)。
   * 返回 null = 不消费; 非 null = 消费 (调用方按 id 执行动作)。
   * 锁定态只更新 keyMods, 不产生动作。
   */
  handle(event: KeyEvent, locked: boolean): ShortcutAction | null {
    const code: number = event.keyCode;
    if (event.type === KeyType.Down) {
      this.keyMods.add(code);
      if (code === KEY_CTRL_LEFT || code === KEY_CTRL_RIGHT) {
        ExternalLinkMods.ctrlDown = true;   // 外链确认 Ctrl 跳过标志 (点击瞬间读取, 见 ExternalLinkMods)
      }
    } else if (event.type === KeyType.Up) {
      this.keyMods.delete(code);
      if (code === KEY_CTRL_LEFT || code === KEY_CTRL_RIGHT) {
        ExternalLinkMods.ctrlDown = false;
      }
      return null;
    } else {
      return null;
    }
    // 锁定态吞掉全部全局快捷键 (防 Ctrl+K/Ctrl+, 等操作锁屏背后的主界面)
    if (locked) {
      return null;
    }
    const ctx = this.ctx();
    const ctrl: boolean = this.keyMods.has(KEY_CTRL_LEFT) || this.keyMods.has(KEY_CTRL_RIGHT);
    // Shift 修饰判定 (ShiftLeft=2047 / ShiftRight=2048), 供 Ctrl+Shift+M / Ctrl+Shift+E 共用
    const shift: boolean = this.keyMods.has(KEY_SHIFT_LEFT) || this.keyMods.has(KEY_SHIFT_RIGHT);
    // Alt 修饰判定 (AltLeft=2045 / AltRight=2046), 供 Alt+↑/↓ 切换会话
    const alt: boolean = this.keyMods.has(KEY_ALT_LEFT) || this.keyMods.has(KEY_ALT_RIGHT);
    // B11: 选择模式快捷键 (tdesktop 多选语义; SelectModeState.active 由 HistoryPanel 上报):
    // Ctrl+C 复制选中文本 / Delete(或退格) 删除选中(确认对话框) / Esc 退出多选。
    // 执行经 NotificationCenter 广播由 HistoryPanel 消费 — MainWindow switch 无对应分支
    // (default 返回 true 仅消费按键, 防落入下方 ↑/↓ 切会话等无修饰分支误触发)。
    // X16: 本块 + Esc 分支置于断点门控之前 — 手机形态 (非 PC) 仍保留多选快捷键与 Esc 兜底
    // (手机 Esc 映射系统返回语义), 其余 PC 专属组合键全部被门控跳过。
    if (SelectModeState.active) {
      if (ctrl && code === KEY_C) {
        NotificationCenter.getInstance().post(TGEvent.SelectCopyRequested);
        return { id: 'selectCopy' };
      }
      if (code === KEY_DEL || code === KEY_FORWARD_DEL) {
        NotificationCenter.getInstance().post(TGEvent.SelectDeleteRequested);
        return { id: 'selectDelete' };
      }
      if (code === KEY_ESC) {
        // v3 契约 §2.1: Esc 退出多选并入 BackDispatcher — MainWindow escape 动作调
        // BackDispatcher.handle('inapp'), 第 7 层经 isAnyChatOverlayOpen() 查询 (含
        // selectMode 多选态) → closeChatOverlay → HistoryPanel.closeTopChatOverlay 退出
        // 多选, 一次 Esc 只关一层。不再 post(BackRequested) 总线转发: 旧消费方
        // (HistoryPanel.backCb) 已随 v3 删除, 转发无接收方会成死键 (F10 注释见旧实现)。
        // 返回 'escape' 与普通 Esc 同入口, 由 Dispatcher 统一分层。
        return { id: 'escape' };
      }
    }
    if (code === KEY_ESC) {
      // Esc: 逐级关闭浮层/返回
      return { id: 'escape' };
    }
    // X16: 断点门控 (43 ③.3 门控缺失 P3) — 规范 19.2 标注快捷键为「PC 专属 lg/xl」, 手机/
    // 折叠展开形态 (MainWindow forceSingleColumn=true) 接外接键盘也会到达本入口, 原代码全局
    // 生效属越界。isPcMode 由 MainWindow 注入 (WindowWidthSync.evaluateForm 判定:
    // deviceInfo.deviceType==='phone' 或屏幕 vp < 大屏阈值 → 非 PC)。非 PC 形态仅保留上方
    // 多选态块与 Esc 兜底, 其余 PC 专属组合键全部跳过 (返回 null 不消费, 按键继续冒泡)。
    if (!ctx.isPcMode) {
      return null;
    }
    if (ctrl && code === KEY_K) {
      // Ctrl+K: 聚焦全局搜索
      return { id: 'searchFocus' };
    }
    if (ctrl && code === KEY_F) {
      // Ctrl+F — 已选会话时开会话内搜索; 列表页(未选会话/1栏回到会话列表)时聚焦全局搜索
      if (ctx.selectedTitle.length > 0 && (ctx.showLeft || ctx.viewMode === 'chat')) {
        return { id: 'chatSearch' };
      }
      return { id: 'searchFocus' };
    }
    if (ctrl && code === KEY_J) {
      // Ctrl+J 打开联系人 (tdesktop 标准快捷键, KEYCODE_J=2026)
      return { id: 'contacts' };
    }
    if (ctrl && shift && code === KEY_M) {
      // Ctrl+Shift+M — 静音/取消静音当前会话 (tdesktop 快捷键; 原 Ctrl+M 已改为最小化)
      return { id: 'muteToggle' };
    }
    if (ctrl && !shift && code === KEY_M) {
      // Ctrl+M — 窗口最小化 (tdesktop 快捷键; minimize 失败 toast 兜底)
      return { id: 'minimize' };
    }
    if (ctrl && code === KEY_L) {
      // Ctrl+L 立即锁屏 (tdesktop 标准快捷键, KEYCODE_L=2028; 未设密码锁时无效果)
      return { id: 'lock' };
    }
    // Ctrl+, 打开设置 (tdesktop 标准快捷键, KEYCODE_COMMA=2043)
    if (ctrl && code === KEY_COMMA) {
      return { id: 'settings' };
    }
    // R29-45-3: 文件夹快捷键组 (tdesktop 标准, 默认键位见 tdesktop shortcuts.cpp fillDefaults):
    // Ctrl+Shift+↑/↓ — 上一/下一文件夹 (FolderPrevious/FolderNext, KEYCODE_UP=2012/DOWN=2013);
    // Ctrl+Shift+1..8 — 1=全部会话 (ShowAllChats), 2..7=文件夹 1..6 (ShowFolder1..6), 8=最后文件夹
    //   (ShowFolderLast) (kShowFolder 顺序 zip 1..n; 与原 Ctrl+1..8 置顶会话不冲突 — shift 区分)。
    // 执行经 NotificationCenter 广播 → DialogsScreen 订阅调其私有 switchFolder (R29-45-3 已接线);
    // 无文件夹时消费侧忽略, 浮层打开时消费但不切换 (anyModal 哨兵, 与 Ctrl+PgUp 同款)。
    if (ctrl && shift && (code === KEY_UP || code === KEY_DOWN)) {
      return { id: 'folderDelta', delta: ctx.anyModal ? 0 : (code === KEY_UP ? -1 : 1) };
    }
    if (ctrl && shift && code >= KEY_1 && code <= KEY_1 + 7) {
      return { id: 'folderIndex', index: ctx.anyModal ? 0 : (code - KEY_1 + 1) };
    }
    // Ctrl+Shift+S — 打开定时消息列表 (tdesktop 命令 ShowScheduled, 无默认键位, 按通用惯例绑定;
    //  KEYCODE_S=2035; 执行经 ShowScheduledRequested → HistoryPanel 打开定时面板, R29-45-3)
    if (ctrl && shift && code === KEY_S) {
      return { id: 'showScheduled' };
    }
    // Ctrl+1..8 切换置顶会话第 N 个 / Ctrl+9 打开归档 (tdesktop 标准快捷键;
    //  KEYCODE_1=2001..KEYCODE_9=2009, 对照 SDK @ohos.multimodalInput.keyCode —
    //  原 2017..2025 实为 KEYCODE_A..I, 修复后不再误触 Ctrl+A..I;
    //  index 语义 = 按置顶过滤后的第 N 个置顶会话 (非置顶不占位), 执行侧 MainWindow
    //  selectIndex 分支同样按 isPinned 过滤, 两侧必须保持一致)
    if (ctrl && code >= KEY_1 && code <= KEY_1 + 7) {
      return { id: 'selectIndex', index: code - KEY_1 };
    }
    if (ctrl && code === KEY_9) {
      // Ctrl+9 打开归档 (归档区展开为 DialogsScreen 内部状态, 降级实现见 ChatActions.openArchive)
      return { id: 'openArchive' };
    }
    if (ctrl && code === KEY_0) {
      // Ctrl+0 打开收藏/已存消息 (tdesktop 标准快捷键, KEYCODE_0=2000)
      return { id: 'openSaved' };
    }
    // Ctrl+Shift+E 归档/取消归档当前会话 (tdesktop 快捷键, KEYCODE_E=2021)
    if (ctrl && shift && code === KEY_E) {
      return { id: 'archiveToggle' };
    }
    if (ctrl && !shift && code === KEY_W) {
      // Ctrl+W — 关闭窗口 (tdesktop 标准快捷键, KEYCODE_W=2039; 执行侧 terminateSelf — 主窗口
      //  不支持 destroyWindow, 见 MainWindow.closeWindow 注释; 与 Ctrl+Q 同链路)
      return { id: 'closeWindow' };
    }
    if (ctrl && !shift && code === KEY_Q) {
      // Ctrl+Q — 退出应用 (tdesktop 标准快捷键, KEYCODE_Q=2033; 执行侧 terminateSelf)
      return { id: 'terminate' };
    }
    if (ctrl && code === KEY_R) {
      // Ctrl+R — 标记当前会话已读 (tdesktop 标准快捷键, KEYCODE_R=2034; 执行侧 History.markRead)
      return { id: 'markRead' };
    }
    if (ctrl && alt && (code === KEY_MOVE_HOME || code === KEY_MOVE_END)) {
      // Ctrl+Alt+Home/End — 跳到会话列表首/尾 (tdesktop 标准快捷键,
      //  KEYCODE_MOVE_HOME=2081 / KEYCODE_MOVE_END=2082; 执行侧 selectFirst/selectLast)
      return { id: code === KEY_MOVE_HOME ? 'selectFirst' : 'selectLast' };
    }
    if (ctrl && code === KEY_BACKSLASH) {
      // Ctrl+\ — tdesktop 打开聊天菜单; 无等价菜单触发 API, 降级为会话详情覆盖层切换 (执行侧 showInfoOverlay)
      return { id: 'chatMenu' };
    }
    // Ctrl+] (KEYCODE_RIGHT_BRACKET=2060) — tdesktop 默认键位为 ShowChatPreview (聊天预览浮层,
    //  见 shortcuts.cpp fillDefaults; feature-45 survey §3.3 曾记为"贴纸面板"有误): 本仓无聊天预览
    //  浮层等价 UI, 不实现 (归档 decision-list 45 域, 随 45-1 改键体系或预览浮层实现后再评估)。
    // ===== X16 新增 PC 专属组合键 (规范 19.2; tdesktop fillDefaults 无默认绑定者为规范自有键位) =====
    // 新建三连: 执行侧 MainWindow modalPage='newChat' + newChatMode 初始模式直达
    // (NewChatPanel PanelMode: 1=建群 3=建频道), 仿上方 'contacts' case。
    if (ctrl && shift && code === KEY_N) {
      // Ctrl+Shift+N — 新建群组 (直达 NewChatPanel 建群模式)
      return { id: 'newChatGroup' };
    }
    if (ctrl && !shift && code === KEY_N) {
      // Ctrl+N — 新建聊天 (打开 NewChatPanel 主菜单)
      return { id: 'newChat' };
    }
    if (ctrl && shift && code === KEY_C) {
      // Ctrl+Shift+C — 新建频道 (直达 NewChatPanel 频道模式; 多选态下 Ctrl+Shift+C 已被上方
      // SelectModeState 块的 ctrl+C 分支消费为复制选中, 本分支不可达 — 维持原多选复制语义)
      return { id: 'newChatChannel' };
    }
    // Ctrl+Shift+P — 置顶/取消置顶当前会话 (执行侧 ChatActions.togglePinChat, 同
    // Ctrl+Shift+E archiveToggle 链: 先查服务端最新置顶态再取反 + toast)
    if (ctrl && shift && code === KEY_P) {
      return { id: 'pinToggle' };
    }
    // Ctrl+D — 按日期搜索入口 (执行侧 modalPage='chatSearch' + chatSearchFocusDate=true →
    // ChatSearchPanel 展开高级筛选日期区)
    if (ctrl && code === KEY_D) {
      return { id: 'chatSearchDate' };
    }
    // Ctrl+A — 消息全选/取消全选 (tdesktop 聊天内 SelectAll 语义; 发布 SelectAllRequested →
    // HistoryPanel 消费: 非多选态进入多选并全选, 无可选消息忽略; 输入框聚焦时 Ctrl+A 被
    // TextInput 消费 (全选文本), 不会到达本入口 — 与 Ctrl+C/V 同款承载)
    if (ctrl && code === KEY_A) {
      NotificationCenter.getInstance().post(TGEvent.SelectAllRequested);
      return { id: 'selectAll' };
    }
    // Ctrl+Backspace — 删除当前会话 / Ctrl+Shift+Delete — 清除历史 (执行侧 ChatActions
    // deleteChat/clearChatHistory 自带确认对话框; 置于多选块之后: 多选态 Backspace/Delete
    // 优先触发批量删除选中)。输入框聚焦时 Backspace/Ctrl 组合被 TextInput 消费 (退格删字),
    // 不会到达本入口 — 与 Ctrl+W/Ctrl+Q 同款承载假设。
    if (ctrl && !shift && code === KEY_DEL) {
      return { id: 'deleteChat' };
    }
    if (ctrl && shift && code === KEY_FORWARD_DEL) {
      return { id: 'clearHistory' };
    }
    // Ctrl+= / Ctrl++ (独立加号键) — 字号放大, Ctrl+- — 字号缩小 (AppConfig.fontSize 12..22,
    // 同 ChatSettingsPanel 滑杆域; Ctrl+0 已绑定打开收藏夹 (tdesktop ChatSelf), 重置键不实现)
    if (ctrl && (code === KEY_EQUALS || code === KEY_PLUS)) {
      return { id: 'fontDelta', delta: 1 };
    }
    if (ctrl && code === KEY_MINUS) {
      return { id: 'fontDelta', delta: -1 };
    }
    if (ctrl && (code === KEY_PGUP || code === KEY_PGDN)) {
      // Ctrl+PgUp/Ctrl+PgDn — 切换会话 (tdesktop 标准快捷键, KEYCODE_PAGE_UP=2068 / KEYCODE_PAGE_DOWN=2069)
      // 浮层打开时消费但不切换 (delta=0 哨兵, 动作侧跳过)
      return { id: 'selectRelative', delta: ctx.anyModal ? 0 : (code === KEY_PGUP ? -1 : 1) };
    }
    if (alt && (code === KEY_UP || code === KEY_DOWN)) {
      // Alt+↑/↓ — 切换会话 (与下方无修饰 ↑/↓ 行为一致)
      return { id: 'selectRelative', delta: ctx.anyModal ? 0 : (code === KEY_UP ? -1 : 1) };
    }
    if (code === KEY_UP || code === KEY_DOWN) {
      // ↑/↓: 切换会话 (无修饰行为不变; 输入框聚焦时方向键被 TextInput 消费, 不会到这里)
      // Ctrl+Shift+↑/↓ 文件夹切换已在上面分支处理: 带 Shift 直接 return 不处理,
      // 防止降级落入本分支误触发会话切换
      if (shift) {
        return null;
      }
      return { id: 'selectRelative', delta: ctx.anyModal ? 0 : (code === KEY_UP ? -1 : 1) };
    }
    return null;
  }
}

/** 私聊标题 @username 前缀拼接 (tdesktop: 标题含 @, 会话行同款; 从 MainWindow.onChangeCb 标题逻辑拆出) */
export function composeSelectedTitle(d: TGDialog | undefined): string {
  let title = d ? d.title : '';
  if (d && d.chatType === ChatType.Private && d.__tdUser && d.__tdUser.username && d.__tdUser.username.length > 0) {
    const u = '@' + d.__tdUser.username;
    if (title.length > 0 && title !== u && title.indexOf('@') !== 0) {
      title = title + ' (' + u + ')';
    } else if (title.length === 0) {
      title = u;
    }
  }
  return title;
}

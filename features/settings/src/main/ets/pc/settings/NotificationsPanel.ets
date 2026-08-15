import { AppConfig } from '@tgoh/core';
import { Notifier } from '@tgoh/core';
import { RingtoneItem } from '@tgoh/core';
import { ChatNotifOverride } from '@tgoh/core';
import { ChatOverrideEntry } from '@tgoh/core';
import { TDLibService } from '@tgoh/core';
import { Dialogs } from '@tgoh/core';
import { notificationManager } from '@kit.NotificationKit';
import { deviceInfo } from '@kit.BasicServicesKit';
import { common } from '@kit.AbilityKit';
import { Logger } from '@tgoh/utils';
import { promptAction } from '@kit.ArkUI';
import { PCPageShell, PCSwitchRow, PCRow } from '@tgoh/uicomponents';
import { ScopeSettingsCard } from './ScopeSettingsCard';
import { QuietHoursCard } from './QuietHoursCard';

const L: Logger = Logger.module('NotificationsPanel');


 /**
 * PC 风通知设置页 (阶段五S.1: 对齐 tdesktop settings_notifications + settings_notifications_type)
 * - 消息通知总开关 (控制 Notifier 本地通知)
 * - 分域设置: 私聊/群组/频道 各自的通知开关 + 内容预览开关 (服务端源 TDLib scopeNotificationSettings;
 *   关闭"启用通知"弹静音时长菜单 1h/8h/2天/永久/自定义(1-720小时, PC_47), 仿 InfoPanel.showMuteMenu;
 *   分域卡下方按 mute_for 剩余秒数展示"剩余 X 天/小时/分" (B2-20; E-07: 面板打开期间
 *   每秒递减, 归零自动恢复行状态, 仅显示层不动服务端; F016: 行内 muteForBase 保留服务端
 *   原始值, 所有写回 setScopeNotificationSettings 用 base, 防展示递减值泄漏缩短服务端静音)
 * - 会话级静音在右侧详情列"通知"开关 (setChatNotificationSettings)
 * - 安静时段: 指定时间段内本地静音 (AppConfig 通用键值持久化; R54 F24 起
 *   Notifier.isInQuietWindow 单源判定, 本面板私有方法仅委托, 跨天/时钟逻辑不再双份)
 * - R21 FIX-25b 设置细分:
 *   · 显示内容三档 (预览/仅名称/关, 每域): 档位持久化 Notifier.setContentLevel KV;
 *     服务端仅两态 (show_preview: 预览=true, 仅名称/关=false), 「关」为本地显示语义;
 *     分域卡"显示消息预览"开关为快切 (开=预览, 关=仅名称)
 *   · 域级铃声 (每域菜单: 默认/柔和/静音/自定义 rawfile 文件名): Notifier.setScopeSoundMode
 *     接线 setCustomSound (25-5); 柔和=横幅+锁屏静默 (API 26+), 静音=域级不响铃
 *   · 服务端例外列表消费 (25-2): getChatNotificationSettingsExceptions 拉取每域例外会话数,
 *     展开显示会话标题 (Dialogs 缓存 → getChat); 本地三开关语义修正为「本地覆盖」
 *     (本机提醒正常/本机静音该域, 仅本机生效, 与服务端设置独立)
 *   · 多账号 notifyFromAll (25-8): 语义锚点持久化, 消费见 Notifier.isNotifyFromAll;
 *     R49 F39 起面板不再暴露可切换开关 (架构上仅活跃账号事件达 UI, 两档行为一致),
 *     改为只读行标注「开发中」(见通知选项卡内注释)
 *   · 锁屏隐藏内容开关 (25-4 补充): API 26+ 生效, 低版本提示不支持
 * - R53 Y07 (域30-5 D5 遗留): 设置按账号隔离 — 分域静音/预览/铃声/显示内容/全局铃声/
 *   锁屏隐藏/安静时段 KV 均经 Notifier 账号分区访问器读写 (键带 '<acct>_' 后缀, 账号 0
 *   回落旧全局键); 面板不再直读 AppConfig 通知 KV; 多账号后台扇出 (notifFromAll 真语义)
 *   接线见 Notifier.onBackgroundEvent + PushKitService 到达按账号唤醒, 本面板零改动。
 * - R22 FIX-30-2b 全局铃声选择器 (30-2 终态):
 *   · "通知选项"卡"全局铃声"行 → 内置 rawfile 清单浮层 (系统默认/4 内置, 每行试听);
 *     选择持久化 Notifier.setCustomSound (KV notifGlobalSound)
 *   · 发布时铃声解析: 域级自定义 > 全局 > 系统默认 (Notifier.notifyChatMessage)
 * - R23 FIX-30-3b 静音到期展示 (30-3 终态):
 *   · 面板内倒计时实时: E-07 ticker 每秒递减 muteFor, 归零自动恢复行态 (已有, 本轮核验)
 *   · 取消静音菜单: 已静音域点开"启用通知" → 菜单首项「取消静音 (剩余 X)」
 *     (X=紧凑时长 2d/3h/45m, 见 muteRemainShort); 永久静音显示裸「取消静音」;
 *     其余为换时长选项 (选中后受控开关回弹为静音态); 未静音域开关行为不变
 *     (开=立即解除, 关=弹时长菜单)
 * - R24 FIX-30-1b 静音时长菜单统一 (30-1 终态):
 *   · 分域菜单 (pickMuteAction) 与会话级菜单 (TGDialogMenu.showDialogMuteMenu) 同构:
 *     最近使用 (mutePeriods 记忆, 非预设档) + 四档预设 + 自定义 (1-720h)
 *   · 最近使用记忆共用契约: AppConfig KV 'mutePeriods' (逗号分隔秒数, 最近在前, 上限 4),
 *     仅记自定义时长 (预设档常驻菜单不重复); 本面板与 TGDialogMenu 同 key 读写
 *   · 自定义时长确认后入记忆 (rememberMutePeriod), 下次两处菜单均直接可选
 * - X25 (R52 通知分组, 43-doc-consistency 14.7 P1) + R53 Y08 接入终态:
 *   per-chat 分组 (tdesktop NotificationsBox) — 本页「会话分组」卡: 会话选择器
 *   (Dialogs 主列表搜索过滤, 排除已分组会话) + 每会话三字段菜单 (静音: 跟随域级/
 *   静音本会话/例外放行; 铃声: 跟随域级/默认/柔和/静音/自定义 rawfile; 内容: 跟随域级/
 *   预览/仅名称/关) + 移除 (恢复域级默认); 数据源/写入为 Notifier 分组机制
 *   (getChatOverride 回显 / setChatOverride 写入 / clearChatOverride 移除, 类型
 *   ChatNotifOverride: muted/soundMode/contentLevel, 覆盖域级默认, notifyChatMessage
 *   消费优先级 覆盖>参数>域级); R54 F28 起覆盖经 KV 持久化 (Notifier 账号分区单键,
 *   重启恢复, 见 status-F28.md; Y08 遗留销项)。
 *   注: muted 三态中「例外放行」(false) 在域级静音时仍通知; @提及在静音会话仍放行
 *   (B06-02 语义, 与域级静音一致)。
 *
 * 骨架收敛: 头栏 → PCPageShell, 开关行 → PCSwitchRow, 说明/入口行 → PCRow;
 * 分域卡 → ScopeSettingsCard, 安静时段卡 → QuietHoursCard (均纯展示, 状态由本面板持有)。
 */


interface ScopeRow {
  key: string;      // 本地键 (Notifier 缓存用)
  label: string;    // 显示名
  tdScope: string;  // TDLib NotificationSettingsScope @type
  notifyOn: boolean;
  previewOn: boolean;
  
  muteFor: number;      // 展示递减值 (E-07 面板打开期间每秒递减, 仅显示层)
  muteForBase: number;  // 服务端原始剩余秒数 (永不被 ticker 递减; F016 P1: 所有写回
  // setScopeNotificationSettings 的路径用此值, 防展示递减值泄漏导致服务端静音被意外缩短)
  loadFailed: boolean;  // P2 (F016): 分域拉取失败标记 → 卡片显示失败提示+重试 (原静默保留默认态)
}


interface ExceptionRow {
  key: string;      // 'private'|'group'|'channel' (与 ScopeRow.key 对齐)
  label: string;    // 显示名
  on: boolean;
}

// R32 FIX-C7: 静音菜单选项 (arkts-no-obj-literals-as-types 修复: 原内联对象类型改为命名接口)
interface MuteOption {
  label: string;    // 菜单项文案
  sec: number;      // 0=取消静音, >0=时长秒, -1=自定义
}

// R53 Y08 (X25 接入): 会话分组行模型 — 三字段 undefined=跟随域级 (不覆盖,
// 回落域级/全局默认, 与 ChatNotifOverride 可选字段语义一致)
interface ChatGroupRow {
  chatId: number;
  title: string;
  muted: boolean | undefined;
  soundMode: string | undefined;
  contentLevel: number | undefined;
}

// R53 Y08: 会话选择器候选行 (自 Dialogs.getList 派生, 不依赖 TGDialog 类型导入)
interface ChatPickerRow {
  chatId: number;
  title: string;
}

@ComponentV2
export struct NotificationsPanel {
  @Param onClose: () => void = () => {};
  @Local notifyEnabled: boolean = true;
  @Local rows: ScopeRow[] = [];
  
  @Local scopesLoading: boolean = false;
  // F016 (P2): 首次拉取成功标记 — 事件驱动重拉 (updateScopeNotificationSettings) 时静默刷新,
  // 不闪"正在同步"提示 (仅首拉/手动重试前展示 loading 文案)
  @Local scopesLoadedOnce: boolean = false;
  
  @Local notifSound: boolean = true;
  @Local notifEvents: boolean = true;
  @Local notifCalls: boolean = true;
  @Local notifBadge: boolean = true;
  /** 48-5 (R31 FIX-K2): 归档未读角标含静音口径 (PC _includeMutedCounterFolders 等价;
   *  true=含静音 (PC 默认), false=仅非静音; 消费: DialogsScreen.countArchivedUnread) */
  @Local badgeIncludeMuted: boolean = true;
  
  @Local exceptions: ExceptionRow[] = [];
  
  @Local contentLevels: Record<string, number> = {};
  
  @Local soundModes: Record<string, string> = {};
  
  @Local exceptionIds: Record<string, number[]> = {};
  
  @Local exceptionTitles: Record<string, string[]> = {};
  
  @Local expandedScope: string = '';
  
  @Local exceptionsLoading: boolean = false;
  @Local titlesLoading: boolean = false;
  
  @Local lockScreenHide: boolean = false;
  
  @Local customSoundOpen: boolean = false;
  private customSoundScopeKey: string = '';
  /** 域级自定义铃声输入框值 (build 中 TextInput text 消费 — 契约 §3 #5: 渲染字段必须 @Local) */
  @Local customSoundInput: string = '';
  private customSoundResolve: ((v: string | undefined) => void) | undefined = undefined;
  
  @Local globalSound: string = '';
  
  @Local globalSoundOpen: boolean = false;

  // R53 Y08 (X25 接入): 会话分组卡状态 — chatGroupRows 为覆盖表镜像 (三字段 undefined=跟随域级);
  // chatPicker* 为会话选择器浮层; chatCustomSound* 为会话级自定义铃声输入浮层 (镜像域级 customSound*)
  @Local chatGroupRows: ChatGroupRow[] = [];
  @Local chatPickerOpen: boolean = false;
  @Local chatPickerQuery: string = '';
  @Local chatCustomSoundOpen: boolean = false;
  private chatCustomSoundId: number = 0;
  private chatCustomSoundResolve: ((v: string | undefined) => void) | undefined = undefined;
  /** 会话级自定义铃声输入框值 (build 中 TextInput text 消费 — 契约 §3 #5: 渲染字段必须 @Local) */
  @Local chatCustomSoundInput: string = '';
  
  @Local quietEnabled: boolean = false;
  @Local quietStart: number = 22 * 60;
  @Local quietEnd: number = 8 * 60;
  
  @Local sysNotifySummary: string = '';
  
  @Local sysSettingBusy: boolean = false;
  
  private scopeLoadVersion: number = 0;
  
  private static readonly MUTE_FOREVER: number = 2147483647;
  
  private static readonly MUTE_1H: number = 3600;
  private static readonly MUTE_8H: number = 28800;
  private static readonly MUTE_2D: number = 172800;
  
  // R24 FIX-30-1b: 最近使用静音时长记忆 (共用契约: AppConfig KV key 'mutePeriods', 逗号分隔秒数,
  // 最近在前, 去重, 上限 4, 仅记自定义时长 — 预设档常驻菜单无需记忆; TGDialogMenu 同 key 读写,
  // 会话级与分域级菜单共用同一份最近使用)
  private static readonly KEY_MUTE_PERIODS: string = 'mutePeriods';
  private static readonly MUTE_PERIODS_CAP: number = 4;

  // R53 Y07: KEY_QUIET_* / KEY_LOCKSCREEN_HIDE / QUIET_DEFAULT_* 常量已删 —
  // 安静时段与锁屏隐藏开关读写统一走 Notifier 账号分区访问器 (单源, 见
  // Notifier.isQuietEnabled/setQuietEnabled/getQuietStart/setQuietStart/
  // getQuietEnd/setQuietEnd/setQuietRange/isLockScreenHide/setLockScreenHide)。
  
  private static readonly EXCEPTION_TITLE_LIMIT: number = 8;
  
  private muteTickId: number = -1;

  // P2 (F016): updateScopeNotificationSettings 事件订阅回调 (他端/本端修改分域设置后重拉行态;
  // 同 InfoPanel.memberUpdateCb / ForumTopicsPanel.updateCb 的 onUpdate 订阅先例, 面板销毁退订)
  private scopeUpdateCb: ((update: Record<string, Object>) => void) | undefined = undefined;

  // P2 (R53): 事件驱动重拉节流定时器 (-1=空闲) — 本端写回 (setScopeNotificationSettings 回包)
  // 与他端推送均触发 updateScopeNotificationSettings, 无节流时高频操作积压串行
  // getScopeNotificationSettings; 见 scheduleScopeReload
  private scopeReloadTimer: number = -1;

  
   /**
   *  与 MessageRowMenus.rsText 同款; 动态占位经 %1$d/%1$s 由资源系统替换) */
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

  aboutToAppear(): void {
    const cfg = AppConfig.getInstance();
    this.notifyEnabled = cfg.notificationsEnabled;
    // 扩展选项与例外从 AppConfig 回读 (缺省 true, 兼容存量用户)
    this.notifSound = cfg.notifSoundEnabled;
    this.notifEvents = cfg.notifEventsEnabled;
    this.notifCalls = cfg.notifCallsEnabled;
    this.notifBadge = cfg.notifBadgeEnabled;
    // 48-5 (R31 FIX-K2): 归档角标含静音口径回读 (缺省 true 兼容存量用户)
    this.badgeIncludeMuted = cfg.includeMutedCounterFolders;
    this.exceptions = this.defaultExceptions();
    this.rows = this.defaultRows();
    this.loadScopes();
    this.loadQuietFromConfig();
    this.loadSysNotificationSetting();
    // R21 25b: 回读每域显示内容档位/铃声档 (Notifier KV), 锁屏隐藏开关
    this.loadContentAndSound();
    this.lockScreenHide = Notifier.getInstance().isLockScreenHide();
    // R22 FIX-30-2b: 回读全局铃声 (Notifier KV 单源)
    this.globalSound = Notifier.getInstance().getGlobalSound();
    this.loadExceptions();
    // R53 Y08 (X25 接入): 回读会话分组覆盖表 (Notifier 单源; R54 F28 起 KV 持久化,
    // listChatOverrides 惰性加载恢复, 重启不丢)
    this.loadChatGroups();
    // E-07: 静音到期自动解除 (面板打开期间每秒检查, 归零刷新行状态)
    this.startMuteTicker();
    // P2 (F016): 订阅分域通知设置变更事件 — 他端修改 (服务端 updateNotifySettings 推送) 或
    // 本端写回 (setScopeNotificationSettings 回包) 均下发 updateScopeNotificationSettings,
    // 面板订阅后重拉行态, 防显示陈旧值 (TDLibService routeEvent 已刷新 Notifier 缓存, R49 F92;
    // 本订阅仅刷新面板自身, loadScopes 版本号守卫防并发覆盖)
    this.scopeUpdateCb = (update: Record<string, Object>): void => {
      if ((update['@type'] as string) === 'updateScopeNotificationSettings') {
        this.scheduleScopeReload();
      }
    };
    TDLibService.getInstance().onUpdate(this.scopeUpdateCb);
  }

  /**
   * P2 (R53): 事件驱动重拉节流 (trailing 300ms) — 本端写回回包与他端推送可能连续下发多次
   * updateScopeNotificationSettings, 无节流时每次回调都触发 loadScopes (串行 3 次
   * getScopeNotificationSettings), 弱网下高频操作积压请求 (版本号守卫仅防覆盖不取消);
   * 窗口内合并为最后一次实际拉取, 面板销毁时由 aboutToDisappear 清理 (防悬空回调)。
   */
  private scheduleScopeReload(): void {
    if (this.scopeReloadTimer !== -1) return;
    this.scopeReloadTimer = setTimeout(() => {
      this.scopeReloadTimer = -1;
      this.loadScopes();
    }, 300);
  }

  aboutToDisappear(): void {
    // E-07: 面板销毁时清理静音倒计时定时器
    this.stopMuteTicker();
    // P2 (F016): 面板销毁退订分域设置变更事件 (防悬空回调)
    if (this.scopeUpdateCb !== undefined) {
      TDLibService.getInstance().removeUpdateListener(this.scopeUpdateCb);
      this.scopeUpdateCb = undefined;
    }
    // P2 (R53): 清理事件驱动重拉节流定时器 (防面板销毁后触发 loadScopes)
    if (this.scopeReloadTimer !== -1) {
      clearTimeout(this.scopeReloadTimer);
      this.scopeReloadTimer = -1;
    }
    // R22 FIX-30-2b: 面板销毁时停止铃声试听 (防浮层残留播放)
    Notifier.getInstance().stopPreview();
  }


  
   /**
   * 读取系统通知设置状态 (getNotificationSetting 函数 @since 20; 返回字段
   * bannerEnabled/lockScreenEnabled/badgeNumberEnabled 均 @since 26.0.0)。
   * 兼容基线 API 22: sdkApiVersion < 26 时跳过回读, 直接显示默认文案。
   */
  private loadSysNotificationSetting(): void {
    // 完整字段 @since 26.0.0, 低版本回读无可用字段, 跳过 (保持 sysNotifySummary 默认)
    if (deviceInfo.sdkApiVersion < 26) return;
    notificationManager.getNotificationSetting().then((setting: notificationManager.NotificationSetting) => {
      const parts: string[] = [];
      if (setting.bannerEnabled !== undefined) parts.push(setting.bannerEnabled ? this.rs('banner_on', '横幅开') : this.rs('banner_off', '横幅关'));
      if (setting.lockScreenEnabled !== undefined) parts.push(setting.lockScreenEnabled ? this.rs('lockscreen_show', '锁屏显示') : this.rs('lockscreen_hide', '锁屏隐藏'));
      if (setting.badgeNumberEnabled !== undefined) parts.push(setting.badgeNumberEnabled ? this.rs('badge_on', '角标开') : this.rs('badge_off', '角标关'));
      if (parts.length > 0) {
        this.sysNotifySummary = parts.join(' · ');
      }
    }).catch((e: Error) => {
      L.warn('getNotificationSetting 失败: %{public}s', JSON.stringify(e));
    });
  }

  
   /**
   * 打开系统通知设置半模态 (openNotificationSettingsWithResult @since 26.0.0)。
   * 返回后重新回读状态摘要。兼容基线 API 22: 低版本回退 openNotificationSettings (@since 13,
   * 无结果回读, 仅打开设置页)。
   * R33 FIX-W4 (R32-L2 收口): 能力检测降级 + 失败 toast 兜底。
   * 真机验证点: SDK 22~25 设备 → 点击直接打开系统设置页 (无回读, 摘要保持默认文案);
   * SDK 26+ 设备 → 半模态打开, 返回后摘要自动刷新; 失败分支均有 toast 提示。
   */
  private openSysNotificationSetting(): void {
    if (this.sysSettingBusy) return;
    this.sysSettingBusy = true;
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    // 特性检测 (API 26+ 才有 WithResult 变体; 低版本走基础版, 避免调用不存在的方法)
    if (deviceInfo.sdkApiVersion >= 26) {
      notificationManager.openNotificationSettingsWithResult(ctx).then(() => {
        this.loadSysNotificationSetting();
        this.sysSettingBusy = false;
      }).catch((e: Error) => {
        L.warn('openNotificationSettingsWithResult 失败: %{public}s', JSON.stringify(e));
        // R33 FIX-W4: 失败可见提示 (801 能力不支持 / 1600001 / 1600003 / 1600018)
        this.getUIContext().getPromptAction().showToast({ message: this.rs('notif_sys_open_failed', '无法打开系统通知设置') });
        this.sysSettingBusy = false;
      });
    } else {
      notificationManager.openNotificationSettings(ctx).then(() => {
        this.sysSettingBusy = false;
      }).catch((e: Error) => {
        L.warn('openNotificationSettings 失败: %{public}s', JSON.stringify(e));
        // R33 FIX-W4: 失败可见提示 (801 能力不支持 / 1600001 / 1600003 / 1600018)
        this.getUIContext().getPromptAction().showToast({ message: this.rs('notif_sys_open_failed', '无法打开系统通知设置') });
        this.sysSettingBusy = false;
      });
    }
  }

  private defaultRows(): ScopeRow[] {
    // G1.3 v4.0 核验修正: 群/频道域类型名按 td_api.tl:3313,3316 为
    // notificationSettingsScopeGroupChats / notificationSettingsScopeChannelChats
    // (原 ScopeSupergroupChats / ScopeChannels 均非 TDLib 类型, 读写必失败)
    const list: ScopeRow[] = [
      { key: 'private', label: this.rs('scope_private', '私聊'), tdScope: 'notificationSettingsScopePrivateChats', notifyOn: true, previewOn: true, muteFor: 0, muteForBase: 0, loadFailed: false },
      { key: 'group', label: this.rs('scope_group', '群组'), tdScope: 'notificationSettingsScopeGroupChats', notifyOn: true, previewOn: true, muteFor: 0, muteForBase: 0, loadFailed: false },
      { key: 'channel', label: this.rs('scope_channel', '频道'), tdScope: 'notificationSettingsScopeChannelChats', notifyOn: true, previewOn: true, muteFor: 0, muteForBase: 0, loadFailed: false },
    ];
    return list;
  }

  
  private async loadScopes(): Promise<void> {
    const version = ++this.scopeLoadVersion;
    this.scopesLoading = true;
    const list: ScopeRow[] = this.rows.slice();
    for (let i = 0; i < list.length; i++) {
      try {
        const res = await TDLibService.getInstance().getScopeNotificationSettings(list[i].tdScope);
        const muteFor = (res['mute_for'] as number) ?? 0;
        const preview = ((res['show_preview'] as boolean) ?? true) === true;
        const r = this.cloneRow(list[i]);
        r.notifyOn = muteFor <= 0;
        r.previewOn = preview;
        // F016 P1: 服务端原始剩余秒数入 muteForBase (展示递减值 muteFor 同源初始化,
        // 此后仅 ticker 递减展示值; 所有写回用 base)
        r.muteFor = muteFor;
        r.muteForBase = muteFor;
        r.loadFailed = false;
        list[i] = r;
      } catch (e) {
        // P2 (F016): 单域失败标记 loadFailed → 卡片下显示"同步失败+重试" (原实现静默保留
        // 默认"响铃"态, 弱网下显示假状态; 旧值保留, 重试成功即恢复)
        const r = this.cloneRow(list[i]);
        r.loadFailed = true;
        list[i] = r;
      }
    }
    if (version !== this.scopeLoadVersion) return; // 过期结果丢弃, 由最新拉取管理 loading
    this.rows = list;
    this.scopesLoading = false;
    this.scopesLoadedOnce = true;
  }

  private cloneRow(r: ScopeRow): ScopeRow {
    const c: ScopeRow = {
      key: r.key, label: r.label, tdScope: r.tdScope,
      notifyOn: r.notifyOn, previewOn: r.previewOn, muteFor: r.muteFor,
      muteForBase: r.muteForBase, loadFailed: r.loadFailed,
    };
    return c;
  }

  
   /**
   * 静音剩余时长文案 (分域卡下展示; B2-20)。
   * TDLib scopeNotificationSettings.mute_for 为"距解除静音的剩余秒数" (td:3339/3348),
   * 面板打开期间由 startMuteTicker 每秒递减 muteFor 作展示倒计时 (E-07)。
   * - muteFor <= 0: 未静音, 返回空串 (不展示)
   * - muteFor >= MUTE_FOREVER: 永久静音
   * - 其余: "剩余 X 天 / X 小时 [Y 分] / X 分"
   */
  private muteRemainText(muteFor: number): string {
    if (muteFor <= 0) return '';
    if (muteFor >= NotificationsPanel.MUTE_FOREVER) return this.rs('mute_forever', '已永久静音');
    const days = Math.floor(muteFor / 86400);
    const hours = Math.floor((muteFor % 86400) / 3600);
    const mins = Math.floor((muteFor % 3600) / 60);
    if (days > 0) return this.rs('mute_left_days', '剩余 %1$d 天', days);
    if (hours > 0) return mins > 0 ? this.rs('mute_left_hours_min', '剩余 %1$d 小时 %2$d 分', hours, mins) : this.rs('mute_left_hours', '剩余 %1$d 小时', hours);
    return this.rs('mute_left_min', '剩余 %1$d 分', mins);
  }

  
   /**
   * E-07: 面板打开期间静音到期自动解除 (仅显示层, 不动服务端)。
   * 每秒检查分域行 muteFor: 剩余时长递减; 归零时恢复行状态 notifyOn=true
   * (与 loadScopes 的 notifyOn = muteFor <= 0 语义一致), "剩余 X" 文案随之隐藏。
   * 未静音行 (muteFor <= 0) 与永久静音行 (>= MUTE_FOREVER) 不参与。
   * F016 P1: 仅递减展示值 muteFor; muteForBase (服务端原始值) 不受影响,
   * 写回 setScopeNotificationSettings 一律用 muteForBase (见 toggleScope/setContentLevelOf/syncScopeSoundToServer)。
   */
  private startMuteTicker(): void {
    if (this.muteTickId !== -1) return;
    this.muteTickId = setInterval(() => {
      let changed = false;
      const list: ScopeRow[] = this.rows.slice();
      for (let i = 0; i < list.length; i++) {
        const m = list[i].muteFor;
        if (m <= 0 || m >= NotificationsPanel.MUTE_FOREVER) continue;
        const r = this.cloneRow(list[i]);
        r.muteFor = m - 1;
        if (r.muteFor <= 0) {
          r.muteFor = 0;
          r.notifyOn = true; // 静音到期: 显示层恢复响铃态 (仅展示, 服务端静音由 TDLib 到期事件另行重拉)
        }
        list[i] = r;
        changed = true;
      }
      if (changed) this.rows = list;
    }, 1000);
  }

  
  private stopMuteTicker(): void {
    if (this.muteTickId !== -1) {
      clearInterval(this.muteTickId);
      this.muteTickId = -1;
    }
  }

  private toggleNotify(v: boolean): void {
    this.notifyEnabled = v;
    AppConfig.getInstance().notificationsEnabled = v;
    AppConfig.getInstance().save();
    Notifier.getInstance().setEnabled(v);
    // P3 权限拒绝路径: 总开关只控制 Notifier 本地使能, 系统级通知被关闭 (设置页/首次授权弹窗拒绝)
    // 时发布仍失败且原实现无任何反馈 → 开启时回读系统状态, 关闭则提示引导上方"系统通知设置"行。
    // 开关本身仍翻转: 本地使能态持久化, 用户后续在系统设置开启后无需回设 (与 setEnabled 语义一致)。
    // 授权请求时机: requestEnableNotification (系统授权弹窗) 在登录后统一申请 (R33 权限引导,
    // 登录后申请 + 永久拒绝引导 showDeniedGuide), 本面板只回读不重复请求 — 拒绝后系统弹窗不再
    // 出现, 只能经 openNotificationSettings 引导重开 (docs/pitfalls/kit-notificationkit.md §1 官方建议)。
    if (v) {
      try {
        // 鸿蒙 API: isNotificationEnabledSync 同步查询本应用通知使能 (@since 9, 无权限要求)
        if (!notificationManager.isNotificationEnabledSync()) {
          this.getUIContext().getPromptAction().showToast({ message: this.rs('notif_sys_disabled_hint', '系统通知已关闭，请到系统通知设置中开启') });
          return;
        }
      } catch (e) {
        // 查询失败 (异常环境): 静默, 不阻塞开关
      }
    }
    this.getUIContext().getPromptAction().showToast({ message: this.rs('saved_toast', '设置已保存') });
  }

  
  private async toggleScope(idx: number, isNotify: boolean, v: boolean): Promise<void> {
    if (idx >= this.rows.length) return;
    // P2 (F016): 分域拉取失败时禁止写服务端 (行内为默认值, 写回会覆盖真实设置), 提示先重试
    if (this.rows[idx].loadFailed) {
      this.getUIContext().getPromptAction().showToast({ message: this.rs('scope_not_synced', '分域设置未同步，请先重试') });
      return;
    }
    // 本地切换优先于服务端拉取: 作废在途 loadScopes, 防止旧结果覆盖本次切换
    ++this.scopeLoadVersion;
    this.scopesLoading = false;
    const r = this.cloneRow(this.rows[idx]);
    if (isNotify) {
      r.notifyOn = v;
    } else {
      r.previewOn = v;
      // R21 25b (25-4): 卡片"显示消息预览"开关 = 内容档位快切 (开=预览2, 关=仅名称1);
      // 档位 0 (关) 仅经三档行选择。同步 KV (Notifier 单源) 与面板镜像。
      const levels: Record<string, number> = {};
      // R32 FIX-C7: arkts-no-for-in — Object.keys 迭代 (仓内 AppConfig.ets:614 同款)
      for (const k of Object.keys(this.contentLevels)) levels[k] = this.contentLevels[k];
      levels[r.key] = v ? 2 : 1;
      this.contentLevels = levels;
      Notifier.getInstance().setContentLevel(r.key, v ? 2 : 1);
    }
    // 关闭"启用通知"即静音该域: 先弹时长菜单 (R24 30-1b 统一: 最近使用+1h/8h/2天/永久+自定义,
    // 仿 InfoPanel.showMuteMenu; 菜单结构见 pickMuteAction);
    // 取消菜单则不写服务端, 受控开关回弹保持原状。
    // 仅"启用通知"开关重算 mute_for; 切"显示预览"等其它开关保留服务端原始值
    // muteForBase (行内 muteFor 为面板打开期间的展示递减值, F07 R9: 防限时静音被
    // MUTE_FOREVER 整体覆写; F016 P1: 防展示递减值泄漏把服务端静音意外缩短)。
    let muteFor: number = r.muteFor;
    if (isNotify) {
      // FIX-30-3b: 已静音域 (muteFor>0) 再点"启用通知" → 弹取消静音菜单 (首项
      // 「取消静音 (剩余 X)」显示剩余时长, 见 pickMuteAction); 未静音域开关行为不变
      // (开=立即解除, 关=弹时长菜单)。
      if (v && muteFor <= 0) {
        muteFor = 0;
      } else {
        const picked = await this.pickMuteAction(muteFor);
        if (picked === undefined) {
          // R6-10: 外点取消菜单 → 开关无状态变更不重渲染, 受控 Toggle 停在点击位 → 强制刷新行回弹
          this.rows = this.rows.slice();
          return;
        }
        muteFor = picked;
      }
    }
    try {
      // R2-C20: 显式传 sound_id (语义 tl:3348: 0=禁用声音, -1=app 默认声音, >0=自定义铃声 NotificationSound.id)。
      // 踩坑: 旧实现不传该字段被 TDLib 解析为 0 → 每次写分域设置都把声音关掉 (封装注释同上, R1-C16);
      // R49 F40: sound_id 随域级铃声档映射跨端同步 (off→0 禁用, 其余→-1 app 默认;
      // 自定义 rawfile 本地音无服务端 id, 映射边界见 Notifier.soundModeToSoundId), 不再恒定 -1。
      // F016 P1: 非"启用通知"切换写 muteForBase (服务端原始剩余秒数); isNotify 分支 muteFor
      // 为重算结果 (0/新时长), 两者皆不可能是展示递减值。
      await TDLibService.getInstance().setScopeNotificationSettings(
        r.tdScope, isNotify ? muteFor : r.muteForBase, r.previewOn,
        Notifier.soundModeToSoundId(this.soundModes[r.key] ?? 'default'));
      // 写成功后再提交 UI + Notifier 缓存 (基于最新行, 防并发切换互相覆盖)
      if (idx >= this.rows.length) return;
      const list: ScopeRow[] = this.rows.slice();
      const cur = this.cloneRow(list[idx]);
      if (isNotify) {
        // FIX-30-3b: notifyOn 由 muteFor 推导 (muteFor<=0 响铃), 与 loadScopes 语义一致 —
        // 已静音域菜单选中其它时长时开关保持关闭态 (受控回弹), 取消静音 (muteFor=0) 才置开
        cur.notifyOn = muteFor <= 0;
        cur.muteFor = muteFor;      // 行内同步新静音值, 后续切预览沿用
        cur.muteForBase = muteFor;  // F016 P1: 服务端已接受该值, 写回基准同步
      } else {
        cur.previewOn = v;
      }
      list[idx] = cur;
      this.rows = list;
      Notifier.getInstance().updateScopeCache(cur.key, !cur.notifyOn, cur.previewOn);
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: this.rs('save_failed', '保存失败, 请检查网络') });
    }
  }

  
   /**
   * 静音/取消静音菜单 (仿 InfoPanel.showMuteMenu: showActionMenu, 按钮无图标)。
   * FIX-30-3b: 已静音域 (muteFor>0) 首项为「取消静音 (剩余 X)」(返回 0, 剩余时长见
   * unmuteMenuLabel), 其余时长选项 index 顺延; 未静音域 (muteFor<=0) 为四档预设 +
   * "自定义" (PC_47)。
   * R24 FIX-30-1b: 菜单统一 — 四档预设前插入最近使用 (getMutePeriods, 非预设档,
   * 与 TGDialogMenu 共用 mutePeriods 记忆); 选项以 opts 数组驱动, 索引直接映射,
   * 自定义走 pickCustomMuteHours 弹输入框 (小时数 1-720 钳制, 合法值入最近使用记忆)。
   * 返回所选时长秒数 (0=取消静音); 取消返回 undefined (调用方不写服务端)。
   */
  private pickMuteAction(muteFor: number): Promise<number | undefined> {
    const isMuted = muteFor > 0;
    // opts: MuteOption — sec: 0=取消静音, >0=时长秒, -1=自定义
    // (R32 FIX-C7: 内联对象类型 Array<{label,sec}> → 命名接口 MuteOption)
    const opts: MuteOption[] = [];
    if (isMuted) {
      opts.push({ label: this.unmuteMenuLabel(muteFor), sec: 0 });
    }
    for (const r of this.getMutePeriods()) {
      opts.push({ label: this.muteRemainShort(r), sec: r });
    }
    opts.push(
      { label: this.rs('mute_1h', '静音 1 小时'), sec: NotificationsPanel.MUTE_1H },
      { label: this.rs('mute_8h', '静音 8 小时'), sec: NotificationsPanel.MUTE_8H },
      { label: this.rs('mute_2d', '静音 2 天'), sec: NotificationsPanel.MUTE_2D },
      { label: this.rs('mute_forever_btn', '永久静音'), sec: NotificationsPanel.MUTE_FOREVER },
      { label: this.rs('custom', '自定义'), sec: -1 },
    );
    // R32 FIX-C7: buttons 显式类型 promptAction.Button (原内联 {text,color} 类型报
    // arkts-no-obj-literals-as-types / arkts-no-untyped-obj-literals;
    // showActionMenu 入参为 6 元组 [Button, Button?,...,Button?], 动态数组经 openBtns 映射,
    // 模式对齐 TGEntityActions.ets:206-222 (R31 FIX-K4 已验证编译))
    const buttons: promptAction.Button[] = [];
    for (const o of opts) {
      buttons.push({ text: o.label, color: o.sec === 0 || o.sec === NotificationsPanel.MUTE_FOREVER ? $r('app.color.pc_accent') : $r('app.color.pc_text') });
    }
    const openBtns: [promptAction.Button, promptAction.Button?, promptAction.Button?, promptAction.Button?, promptAction.Button?, promptAction.Button?] = [
      buttons[0],
      buttons.length > 1 ? buttons[1] : undefined,
      buttons.length > 2 ? buttons[2] : undefined,
      buttons.length > 3 ? buttons[3] : undefined,
      buttons.length > 4 ? buttons[4] : undefined,
      buttons.length > 5 ? buttons[5] : undefined
    ];
    // R33 FIX-W5 核验: 实例方法 getUIContext().getPromptAction().showActionMenu (since 11) 非弃用 ——
    // R32 C7 已自模块级 promptAction.showActionMenu (deprecated since 18) 迁移, 弃用 WARN 消除
    return this.getUIContext().getPromptAction().showActionMenu({
      title: this.rs('mute_duration_title', '静音时长'),
      buttons: openBtns,
    }).then((res: promptAction.ActionMenuSuccessResponse) => {
      if (res.index < 0 || res.index >= opts.length) return undefined; // 外点取消菜单: 不再落入自定义输入框
      const o = opts[res.index];
      if (o.sec === 0) return 0; // 取消静音
      if (o.sec === -1) return this.pickCustomMuteHours(); // 自定义 → 输入框
      return o.sec;
    }).catch(() => {
      return undefined;
    });
  }

  // ==================== R24 FIX-30-1b: 最近使用静音时长记忆 (mutePeriods) ====================
  
   /**
   * 读取最近使用静音时长 (秒数组, 最近在前; 过滤非法值/预设档/重复, 上限 MUTE_PERIODS_CAP)。
   * 共用契约与 TGDialogMenu 同 key 同格式 (AppConfig KV 'mutePeriods', 逗号分隔秒数)。
   */
  private getMutePeriods(): number[] {
    const raw: string = String(AppConfig.getInstance().getPreference(NotificationsPanel.KEY_MUTE_PERIODS, ''));
    const out: number[] = [];
    if (raw.length === 0) return out;
    for (const s of raw.split(',')) {
      const v: number = Number(s);
      if (!Number.isFinite(v) || v <= 0 || v >= NotificationsPanel.MUTE_FOREVER) continue;
      if (v === NotificationsPanel.MUTE_1H || v === NotificationsPanel.MUTE_8H || v === NotificationsPanel.MUTE_2D) continue;
      if (out.indexOf(v) >= 0) continue;
      out.push(v);
      if (out.length >= NotificationsPanel.MUTE_PERIODS_CAP) break;
    }
    return out;
  }

  /** 记录最近使用 (自定义时长; 置顶+去重, 上限 MUTE_PERIODS_CAP; 预设档直接忽略)。 */
  private rememberMutePeriod(sec: number): void {
    if (!Number.isFinite(sec) || sec <= 0 || sec >= NotificationsPanel.MUTE_FOREVER) return;
    if (sec === NotificationsPanel.MUTE_1H || sec === NotificationsPanel.MUTE_8H || sec === NotificationsPanel.MUTE_2D) return;
    const next: number[] = [sec];
    for (const v of this.getMutePeriods()) {
      if (v === sec) continue;
      next.push(v);
      if (next.length >= NotificationsPanel.MUTE_PERIODS_CAP) break;
    }
    AppConfig.getInstance().setPreference(NotificationsPanel.KEY_MUTE_PERIODS, next.join(','));
  }

  
   /**
   * FIX-30-3b: 紧凑剩余时长 (菜单项用, 如 2d / 3h / 3h 25m / 45m)。
   * 未静音或永久静音返回 '' (调用方回退裸「取消静音」文案, 不拼"( 剩余)")。
   */
  private muteRemainShort(muteFor: number): string {
    if (muteFor <= 0 || muteFor >= NotificationsPanel.MUTE_FOREVER) return '';
    const days = Math.floor(muteFor / 86400);
    const hours = Math.floor((muteFor % 86400) / 3600);
    const mins = Math.floor((muteFor % 3600) / 60);
    if (days > 0) return days + 'd';
    if (hours > 0) return mins > 0 ? hours + 'h ' + mins + 'm' : hours + 'h';
    return Math.max(mins, 1) + 'm';
  }

  
  private unmuteMenuLabel(muteFor: number): string {
    const remain = this.muteRemainShort(muteFor);
    if (remain.length === 0) return this.rs('unmute_btn', '取消静音');
    // fallback 直接拼好剩余值 (rs 的占位替换仅资源命中时生效, 见 rs 注释)
    return this.rs('unmute_remain', '取消静音 (%1$s 剩余)', remain);
  }

  
   /**
   * PC_47: 自定义静音时长 (菜单末项"自定义"进入; R24 30-1b: 最近使用记忆后菜单项位置
   * 随记忆条数浮动, 见 pickMuteAction opts 数组)。
   * 手写浮层输入框 (SDK ShowDialogOptions 无 input 字段, promptAction 不支持带输入对话框):
   * 输入小时数, 非法/空输入提示后返回 undefined; 合法值向下取整并钳制到 1-720 小时, 换算秒返回。
   * 取消 (点遮罩/取消按钮) 返回 undefined (调用方不写服务端)。
   */
  @Local customMuteOpen: boolean = false;
  private customMuteResolve: ((v: number | undefined) => void) | undefined = undefined;
  /** 静音时长输入框值 (build 中 TextInput text 消费 — 契约 §3 #5: 渲染字段必须 @Local) */
  @Local customMuteInput: string = '';

  private pickCustomMuteHours(): Promise<number | undefined> {
    return new Promise<number | undefined>((resolve: (v: number | undefined) => void) => {
      this.customMuteResolve = resolve;
      this.customMuteInput = '';
      this.customMuteOpen = true;
    });
  }

  private confirmCustomMute(): void {
    const hours = Number(this.customMuteInput.trim());
    const r = this.customMuteResolve;
    this.customMuteResolve = undefined;
    this.customMuteOpen = false;
    if (!Number.isFinite(hours) || hours <= 0) {
      this.getUIContext().getPromptAction().showToast({ message: this.rs('mute_hours_invalid', '请输入 1-720 内的小时数') });
      if (r !== undefined) r(undefined);
      return;
    }
    const clamped = Math.min(Math.max(Math.floor(hours), 1), 720);
    // R24 FIX-30-1b: 自定义时长入最近使用记忆 (与 TGDialogMenu 共用 mutePeriods; 预设档过滤在内部)
    this.rememberMutePeriod(clamped * 3600);
    if (r !== undefined) r(clamped * 3600);
  }

  private cancelCustomMute(): void {
    const r = this.customMuteResolve;
    this.customMuteResolve = undefined;
    this.customMuteOpen = false;
    if (r !== undefined) r(undefined);
  }

  
  @Builder
  customMuteCover() {
    Stack() {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor($r('app.color.pc_overlay'))
        .onClick(() => { this.cancelCustomMute(); })
      Column() {
        Text(this.rs('custom_mute_title', '自定义静音时长'))
          .fontSize(16)
          .fontColor($r('app.color.pc_text'))
        Text(this.rs('custom_mute_hint', '输入小时数 (1-720)'))
          .fontSize(12)
          .fontColor($r('app.color.pc_text_hint'))
          .margin({ top: 4 })
        TextInput({ placeholder: this.rs('hours_ph', '小时数'), text: this.customMuteInput })
          .fontSize(14)
          .height(40)
          .margin({ top: 12 })
          .type(InputType.Number)
          .onChange((v: string) => { this.customMuteInput = v; })
          .onSubmit(() => { this.confirmCustomMute(); })
        Row() {
          Text(this.rs('cancel', '取消'))
            .fontSize(14)
            .fontColor($r('app.color.pc_text_secondary'))
            .padding({ left: 20, right: 20, top: 10, bottom: 10 })
            .onClick(() => { this.cancelCustomMute(); })
          Text(this.rs('confirm_ok', '确定'))
            .fontSize(14)
            .fontColor($r('app.color.pc_accent'))
            .padding({ left: 20, right: 20, top: 10, bottom: 10 })
            .onClick(() => { this.confirmCustomMute(); })
        }
        .margin({ top: 8 })
      }
      .width('80%')
      .constraintSize({ maxWidth: 420 })
      .padding(16)
      .borderRadius(12)
      .backgroundColor($r('app.color.pc_bg'))
    }
    .width('100%')
    .height('100%')
  }

  
  private defaultExceptions(): ExceptionRow[] {
    const cfg = AppConfig.getInstance();
    return [
      { key: 'private', label: this.rs('scope_private', '私聊'), on: cfg.notifExceptionPrivate },
      { key: 'group', label: this.rs('scope_group', '群组'), on: cfg.notifExceptionGroup },
      { key: 'channel', label: this.rs('scope_channel', '频道'), on: cfg.notifExceptionChannel },
    ];
  }

  // ==================== R21 25b: 显示内容三档 / 域级铃声 / 例外列表 / 多账号 / 锁屏隐藏 ====================

  
  private loadContentAndSound(): void {
    const notif = Notifier.getInstance();
    const levels: Record<string, number> = {};
    const modes: Record<string, string> = {};
    const list: ScopeRow[] = this.rows.slice();
    for (let i = 0; i < list.length; i++) {
      levels[list[i].key] = notif.getContentLevel(list[i].key);
      modes[list[i].key] = notif.getScopeSoundMode(list[i].key);
    }
    this.contentLevels = levels;
    this.soundModes = modes;
  }

  

  
  private soundModeDesc(mode: string): string {
    if (mode === 'gentle') return this.rs('ring_gentle', '柔和提醒');
    if (mode === 'off') return this.rs('ring_off', '静音');
    if (mode === 'default' || mode.length === 0) return this.rs('ring_default', '默认铃声');
    return this.rs('ring_custom', '自定义');
  }

  
   /**
   * R21 25b (25-4): 显示内容三档设置 (预览/仅名称/关)。
   * 服务端仅两态 (show_preview: 预览=true, 仅名称/关=false), 「关」为本地显示语义
   * (Notifier 发布时标题=应用名+正文=新消息, 服务端无对应字段)。
   * 乐观更新 UI, 服务端写失败仅提示 (与 toggleScope 同策略); 分域卡"显示消息预览"
   * 开关为快切 (开=预览2, 关=仅名称1, 见 toggleScope preview 分支)。
   */
  private async setContentLevelOf(idx: number, level: number): Promise<void> {
    if (idx < 0 || idx >= this.rows.length) return;
    // P2 (F016): 分域拉取失败时禁止写服务端, 提示先重试
    if (this.rows[idx].loadFailed) {
      this.getUIContext().getPromptAction().showToast({ message: this.rs('scope_not_synced', '分域设置未同步，请先重试') });
      return;
    }
    // 本地切换优先于服务端拉取: 作废在途 loadScopes
    ++this.scopeLoadVersion;
    this.scopesLoading = false;
    const r = this.cloneRow(this.rows[idx]);
    r.previewOn = level >= 2;
    const list: ScopeRow[] = this.rows.slice();
    list[idx] = r;
    this.rows = list;
    const levels: Record<string, number> = {};
    // R32 FIX-C7: arkts-no-for-in → Object.keys
    for (const k of Object.keys(this.contentLevels)) levels[k] = this.contentLevels[k];
    levels[r.key] = level;
    this.contentLevels = levels;
    Notifier.getInstance().setContentLevel(r.key, level);
    try {
      // R49 F40: sound_id 随域级铃声档映射 (off→0 / 其余→-1, 见 Notifier.soundModeToSoundId)
      // F016 P1: mute_for 写 r.muteForBase (服务端原始剩余秒数), 非展示递减值 muteFor
      await TDLibService.getInstance().setScopeNotificationSettings(r.tdScope, r.muteForBase, level >= 2,
        Notifier.soundModeToSoundId(this.soundModes[r.key] ?? 'default'));
      Notifier.getInstance().updateScopeCache(r.key, !r.notifyOn, level >= 2);
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: this.rs('save_failed', '保存失败, 请检查网络') });
    }
  }

  
  private pickScopeSound(idx: number): void {
    if (idx < 0 || idx >= this.rows.length) return;
    // P2 (F016): 分域拉取失败时禁止改铃声 (写回会基于默认值覆盖服务端设置), 提示先重试
    if (this.rows[idx].loadFailed) {
      this.getUIContext().getPromptAction().showToast({ message: this.rs('scope_not_synced', '分域设置未同步，请先重试') });
      return;
    }
    const row = this.rows[idx];
    this.getUIContext().getPromptAction().showActionMenu({
      title: this.rs('ring_title', '铃声') + ' · ' + row.label,
      buttons: [
        { text: this.rs('ring_default', '默认铃声'), color: $r('app.color.pc_text') },
        { text: this.rs('ring_gentle', '柔和提醒'), color: $r('app.color.pc_text') },
        { text: this.rs('ring_off', '静音'), color: $r('app.color.pc_text') },
        { text: this.rs('ring_custom', '自定义'), color: $r('app.color.pc_text') },
      ],
    }).then((res: promptAction.ActionMenuSuccessResponse) => {
      if (res.index < 0) return; // 外点取消
      if (res.index < 3) {
        const modes: string[] = ['default', 'gentle', 'off'];
        this.applyScopeSound(idx, modes[res.index]);
      } else {
        this.pickCustomSoundName(idx);
      }
    }).catch(() => {
    });
  }

  
  private applyScopeSound(idx: number, mode: string): void {
    const row = this.rows[idx];
    if (!row) return;
    const modes: Record<string, string> = {};
    // R32 FIX-C7: arkts-no-for-in → Object.keys
    for (const k of Object.keys(this.soundModes)) modes[k] = this.soundModes[k];
    modes[row.key] = mode;
    this.soundModes = modes;
    Notifier.getInstance().setScopeSoundMode(row.key, mode);
    // R49 F40: 铃声档变更即同步服务端 sound_id (off→0 / 其余→-1, 跨端一致; 失败仅 toast)
    this.syncScopeSoundToServer(row.key);
    this.getUIContext().getPromptAction().showToast({ message: this.rs('ring_saved', '铃声设置已保存') });
  }

  /**
   *   R49 F40: 域级铃声档变更后同步服务端 sound_id (整份写, 复用行内当前 muteForBase/previewOn,
   *   与 toggleScope 同语义防覆盖其它域设置; 本地档已保存, 服务端失败仅 toast)。
   * 映射见 Notifier.soundModeToSoundId — TDLib 无静态铃声枚举, 仅 'off'→0 (禁用声音)
   * 有明确服务端语义, 其余档 (default/gentle/自定义 rawfile) → -1 (app 默认);
   * 服务端自定义铃声库集成 (getSavedNotificationSounds) 记扩展 (R48 A30 N2 建议②)。
   */
  private syncScopeSoundToServer(key: string): void {
    for (let i = 0; i < this.rows.length; i++) {
      if (this.rows[i].key !== key) continue;
      const row = this.rows[i];
      // F016 P1: mute_for 写 row.muteForBase (服务端原始剩余秒数), 非展示递减值 muteFor —
      // 防铃声同步把静音意外缩短 (面板开得越久泄漏越严重, 跨端可见)
      TDLibService.getInstance().setScopeNotificationSettings(
        row.tdScope, row.muteForBase, row.previewOn,
        Notifier.soundModeToSoundId(this.soundModes[key] ?? 'default')).catch(() => {
        this.getUIContext().getPromptAction().showToast({ message: this.rs('save_failed', '保存失败, 请检查网络') });
      });
      return;
    }
  }

  
   /**
   * 自定义铃声: 输入 rawfile 音频文件名 (25-5 本地铃声选择简化 —
   * 不做服务端 NotificationSound 列表集成; 需先将音频文件放入 entry resources/rawfile/)。
   */
  private pickCustomSoundName(idx: number): Promise<string | undefined> {
    const row = this.rows[idx];
    if (!row) return Promise.resolve(undefined);
    return new Promise<string | undefined>((resolve: (v: string | undefined) => void) => {
      this.customSoundResolve = resolve;
      this.customSoundScopeKey = row.key;
      this.customSoundInput = '';
      this.customSoundOpen = true;
    });
  }

  private confirmCustomSound(): void {
    const name = this.customSoundInput.trim();
    const r = this.customSoundResolve;
    this.customSoundResolve = undefined;
    this.customSoundOpen = false;
    if (name.length === 0) {
      this.getUIContext().getPromptAction().showToast({ message: this.rs('ring_name_hint', '请输入 rawfile 中的音频文件名') });
      if (r !== undefined) r(undefined);
      return;
    }
    const modes: Record<string, string> = {};
    // R32 FIX-C7: arkts-no-for-in → Object.keys
    for (const k of Object.keys(this.soundModes)) modes[k] = this.soundModes[k];
    modes[this.customSoundScopeKey] = name;
    this.soundModes = modes;
    Notifier.getInstance().setScopeSoundMode(this.customSoundScopeKey, name);
    // R49 F40: 自定义档 → 服务端 -1 (app 默认); 若此前为 'off' (服务端 0) 需同步回落, 防跨端残留静音
    this.syncScopeSoundToServer(this.customSoundScopeKey);
    this.getUIContext().getPromptAction().showToast({ message: this.rs('ring_saved', '铃声设置已保存') });
    if (r !== undefined) r(name);
  }

  private cancelCustomSound(): void {
    const r = this.customSoundResolve;
    this.customSoundResolve = undefined;
    this.customSoundOpen = false;
    if (r !== undefined) r(undefined);
  }

  // ==================== R22 FIX-30-2b: 全局铃声选择器 (30-2 终态) ====================

  
  private globalSoundDesc(): string {
    const v = this.globalSound;
    if (v.length === 0) return this.rs('ring_system_default', '系统默认');
    const list = Notifier.getInstance().getRingtoneList();
    for (let i = 0; i < list.length; i++) {
      if (list[i].file === v) {
        return this.rs(list[i].nameKey, list[i].file);
      }
    }
    return v;
  }

  
  private openGlobalSound(): void {
    this.globalSoundOpen = true;
  }

  
  private selectGlobalSound(value: string): void {
    this.globalSound = value;
    Notifier.getInstance().setCustomSound(value);
    this.getUIContext().getPromptAction().showToast({ message: this.rs('ring_saved', '铃声设置已保存') });
    this.globalSoundOpen = false;
  }

  
  private previewGlobalSound(file: string): void {
    Notifier.getInstance().previewRingtone(file);
  }

  
  private closeGlobalSound(): void {
    this.globalSoundOpen = false;
    Notifier.getInstance().stopPreview();
  }

  
  @Builder
  globalSoundCover() {
    Stack() {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor($r('app.color.pc_overlay'))
        .onClick(() => { this.closeGlobalSound(); })
      Column() {
        Text(this.rs('ring_global_title', '选择全局铃声'))
          .fontSize(16)
          .fontColor($r('app.color.pc_text'))
        // 系统默认行 (''=通知 slot 默认音)
        Row() {
          Text(this.rs('ring_system_default', '系统默认'))
            .fontSize(14)
            .fontColor($r('app.color.pc_text'))
            .layoutWeight(1)
          if (this.globalSound.length === 0) {
            Text('✓').fontSize(14).fontColor($r('app.color.pc_accent'))
          }
        }
        .width('100%')
        .padding({ top: 12, bottom: 12 })
        .onClick(() => { this.selectGlobalSound(''); })
        // 内置铃声清单 (Notifier 数据源; 行点选=选择, "试听"=仅播放不关闭)
        ForEach(Notifier.getInstance().getRingtoneList(), (item: RingtoneItem) => {
          Row() {
            Text(this.rs(item.nameKey, item.file))
              .fontSize(14)
              .fontColor($r('app.color.pc_text'))
              .layoutWeight(1)
            if (this.globalSound === item.file) {
              Text('✓').fontSize(14).fontColor($r('app.color.pc_accent'))
            }
            Text(this.rs('ring_preview', '试听'))
              .fontSize(12)
              .fontColor($r('app.color.pc_accent'))
              .padding({ left: 10, right: 6, top: 4, bottom: 4 })
              .onClick(() => { this.previewGlobalSound(item.file); })
          }
          .width('100%')
          .padding({ top: 6, bottom: 6 })
          .onClick(() => { this.selectGlobalSound(item.file); })
        }, (item: RingtoneItem) => item.file)
        Row() {
          Text(this.rs('cancel', '取消'))
            .fontSize(14)
            .fontColor($r('app.color.pc_text_secondary'))
            .padding({ left: 20, right: 20, top: 10, bottom: 10 })
            .onClick(() => { this.closeGlobalSound(); })
        }
        .margin({ top: 8 })
      }
      .width('80%')
      .constraintSize({ maxWidth: 420 })
      .padding(16)
      .borderRadius(12)
      .backgroundColor($r('app.color.pc_bg'))
    }
    .width('100%')
    .height('100%')
  }

  
  @Builder
  customSoundCover() {
    Stack() {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor($r('app.color.pc_overlay'))
        .onClick(() => { this.cancelCustomSound(); })
      Column() {
        Text(this.rs('ring_custom_title', '自定义铃声'))
          .fontSize(16)
          .fontColor($r('app.color.pc_text'))
        Text(this.rs('ring_custom_desc', '输入 rawfile 中的音频文件名 (如 notify.mp3)'))
          .fontSize(12)
          .fontColor($r('app.color.pc_text_hint'))
          .margin({ top: 4 })
        TextInput({ placeholder: this.rs('ring_custom_placeholder', '音频文件名'), text: this.customSoundInput })
          .fontSize(14)
          .height(40)
          .margin({ top: 12 })
          .onChange((v: string) => { this.customSoundInput = v; })
          .onSubmit(() => { this.confirmCustomSound(); })
        Row() {
          Text(this.rs('cancel', '取消'))
            .fontSize(14)
            .fontColor($r('app.color.pc_text_secondary'))
            .padding({ left: 20, right: 20, top: 10, bottom: 10 })
            .onClick(() => { this.cancelCustomSound(); })
          Text(this.rs('confirm_ok', '确定'))
            .fontSize(14)
            .fontColor($r('app.color.pc_accent'))
            .padding({ left: 20, right: 20, top: 10, bottom: 10 })
            .onClick(() => { this.confirmCustomSound(); })
        }
        .margin({ top: 8 })
      }
      .width('80%')
      .constraintSize({ maxWidth: 420 })
      .padding(16)
      .borderRadius(12)
      .backgroundColor($r('app.color.pc_bg'))
    }
    .width('100%')
    .height('100%')
  }

  
   /**
   * R21 25b (25-2): 拉取三域服务端例外会话列表 (getChatNotificationSettingsExceptions 消费;
   * TDLib 载荷核对见 Notifier.getChatNotificationSettingsExceptions)。串行拉取, 单域失败回落空。
   */
  private async loadExceptions(): Promise<void> {
    this.exceptionsLoading = true;
    const ids: Record<string, number[]> = {};
    const list: ScopeRow[] = this.rows.slice();
    for (let i = 0; i < list.length; i++) {
      ids[list[i].key] = await Notifier.getInstance().getChatNotificationSettingsExceptions(list[i].tdScope);
    }
    this.exceptionIds = ids;
    this.exceptionsLoading = false;
  }

  
  /** R32 收口: 例外会话计数 (ArkTS build 内禁 const 局部) */
  private exceptionCount(key: string): number {
    return this.exceptionIds[key]?.length ?? 0;
  }

  /** R32 收口: 例外 desc 文案 */
  private exceptionDesc(key: string): string {
    const count = this.exceptionCount(key);
    return count > 0 ? this.rs('exception_count', '%1$d 个例外会话', count) : '';
  }

  private toggleExpand(scope: string): void {
    if (this.expandedScope === scope) {
      this.expandedScope = '';
      return;
    }
    this.expandedScope = scope;
    const ids = this.exceptionIds[scope] ?? [];
    if (ids.length === 0) return;
    this.titlesLoading = true;
    const top: number[] = ids.slice(0, NotificationsPanel.EXCEPTION_TITLE_LIMIT);
    Promise.all(top.map((id: number) => Notifier.getInstance().getExceptionChatTitle(id))).then((titles: string[]) => {
      const ts: Record<string, string[]> = {};
      // R32 FIX-C7: arkts-no-for-in → Object.keys
      for (const k of Object.keys(this.exceptionTitles)) ts[k] = this.exceptionTitles[k];
      ts[scope] = titles.filter((t: string) => t.length > 0);
      this.exceptionTitles = ts;
      this.titlesLoading = false;
    }).catch(() => {
      this.titlesLoading = false;
    });
  }

  
  private toggleLockScreenHide(v: boolean): void {
    if (v && deviceInfo.sdkApiVersion < 26) {
      this.getUIContext().getPromptAction().showToast({ message: this.rs('os_unsupported', '当前系统版本不支持') });
      this.lockScreenHide = false; // 受控开关回弹
      return;
    }
    this.lockScreenHide = v;
    // R53 Y07: 经 Notifier 写账号分区 KV (面板不再直写旧全局键)
    Notifier.getInstance().setLockScreenHide(v);
    this.getUIContext().getPromptAction().showToast({ message: this.rs('saved_toast', '设置已保存') });
  }

  
   /**
   * 通知扩展选项切换 (声音/事件/来电/角标)。
   * 消费方: Notifier.notifyChatMessage/notifyIncomingCall 读 notifSoundEnabled
   * (false → soundEnabled TYPE_CLOSE 静音); Notifier.notifyChatMessage 读
   * notifEventsEnabled (serviceAction 非空事件消息过滤); CallController.notifyIncoming
   * 读 notifCallsEnabled (后台来电跳过); Notifier.setBadge 读 notifBadgeEnabled
   * (false → 强制清零, 本处关闭时即时清零, 重新开启后由 Dialogs 未读变化恢复)。
   */
  private toggleNotifOption(kind: string, v: boolean): void {
    const cfg = AppConfig.getInstance();
    if (kind === 'sound') {
      this.notifSound = v;
      cfg.notifSoundEnabled = v;
    } else if (kind === 'events') {
      this.notifEvents = v;
      cfg.notifEventsEnabled = v;
    } else if (kind === 'calls') {
      this.notifCalls = v;
      cfg.notifCallsEnabled = v;
    } else if (kind === 'badge') {
      this.notifBadge = v;
      cfg.notifBadgeEnabled = v;
      // 角标关闭: 立即清零桌面角标 (重新开启后由 Dialogs 未读变化 setBadge 恢复)
      if (!v) {
        Notifier.getInstance().setBadge(0);
      }
    }
    cfg.save();
    this.getUIContext().getPromptAction().showToast({ message: this.rs('saved_toast', '设置已保存') });
  }

  /**
   * 48-5 (R31 FIX-K2): 归档未读角标含静音口径切换 (PC _includeMutedCounterFolders 等价,
   * 纯本地显示语义, 数据层零成本 — 消费方 DialogsScreen.countArchivedUnread 按开关过滤;
   * 切换后经 Dialogs.requestNotify 触发归档角标立即重算, 不等下次列表 notify)。
   */
  private toggleBadgeIncludeMuted(v: boolean): void {
    this.badgeIncludeMuted = v;
    const cfg = AppConfig.getInstance();
    cfg.includeMutedCounterFolders = v;
    cfg.save();
    Dialogs.getInstance().requestNotify();
    this.getUIContext().getPromptAction().showToast({ message: this.rs('saved_toast', '设置已保存') });
  }

  
   /**
   *  Notifier.notifyChatMessage 按 scope 消费: 关闭的域通知本地静音) */
  private toggleException(idx: number, v: boolean): void {
    if (idx < 0 || idx >= this.exceptions.length) return;
    const list: ExceptionRow[] = this.exceptions.slice();
    const r: ExceptionRow = { key: list[idx].key, label: list[idx].label, on: v };
    list[idx] = r;
    this.exceptions = list;
    const cfg = AppConfig.getInstance();
    if (r.key === 'private') {
      cfg.notifExceptionPrivate = v;
    } else if (r.key === 'group') {
      cfg.notifExceptionGroup = v;
    } else {
      cfg.notifExceptionChannel = v;
    }
    cfg.save();
    this.getUIContext().getPromptAction().showToast({ message: this.rs('exception_saved', '例外设置已保存') });
  }

  // ==================== R53 Y08 (X25 接入): 会话分组 (per-chat 通知分组 UI) ====================

  /**
   * 回读 Notifier 覆盖表 (listChatOverrides, R53 Y08 新增枚举接口) → 行镜像。
   * 标题先走 Dialogs 缓存, miss 异步回填 (getExceptionChatTitle → getChat)。
   * R54 F28: 覆盖已 KV 持久化 (Notifier 惰性加载恢复), 重启不丢 (Y08 遗留销项, 见 status-F28)。
   */
  private loadChatGroups(): void {
    const entries: ChatOverrideEntry[] = Notifier.getInstance().listChatOverrides();
    const list: ChatGroupRow[] = [];
    for (const e of entries) {
      const ov = e.override;
      list.push({ chatId: e.chatId, title: this.chatGroupTitle(e.chatId), muted: ov.muted, soundMode: ov.soundMode, contentLevel: ov.contentLevel });
      this.resolveChatGroupTitle(e.chatId);
    }
    this.chatGroupRows = list;
  }

  /** 会话标题: Dialogs 缓存优先, miss 返回占位 "会话 #id" (异步回填见 resolveChatGroupTitle) */
  private chatGroupTitle(chatId: number): string {
    const dlg = Dialogs.getInstance().getById(chatId);
    if (dlg !== undefined && dlg.title.length > 0) return dlg.title;
    return this.rs('chat_group_untitled', '会话 %1$d', chatId);
  }

  /** 会话标题异步回填 (Dialogs 缓存 miss 时 getChat 拉取; 成功更新对应行, 失败静默) */
  private resolveChatGroupTitle(chatId: number): void {
    const dlg = Dialogs.getInstance().getById(chatId);
    if (dlg !== undefined && dlg.title.length > 0) return;
    Notifier.getInstance().getExceptionChatTitle(chatId).then((title: string) => {
      if (title.length === 0) return;
      const list: ChatGroupRow[] = this.chatGroupRows.slice();
      let changed = false;
      for (let i = 0; i < list.length; i++) {
        if (list[i].chatId === chatId) {
          const r = this.cloneChatGroupRow(list[i]);
          r.title = title;
          list[i] = r;
          changed = true;
        }
      }
      if (changed) this.chatGroupRows = list;
    }).catch(() => {
    });
  }

  private cloneChatGroupRow(r: ChatGroupRow): ChatGroupRow {
    const c: ChatGroupRow = {
      chatId: r.chatId, title: r.title,
      muted: r.muted, soundMode: r.soundMode, contentLevel: r.contentLevel,
    };
    return c;
  }

  // ---- 三字段 desc 文案 (undefined=跟随域级) ----

  private chatGroupMutedDesc(m: boolean | undefined): string {
    if (m === undefined) return this.rs('chat_group_follow', '跟随域级');
    return m ? this.rs('chat_group_muted', '已静音') : this.rs('chat_group_allow', '例外放行');
  }

  private chatGroupSoundDesc(mode: string | undefined): string {
    if (mode === undefined) return this.rs('chat_group_follow', '跟随域级');
    return this.soundModeDesc(mode);
  }

  private chatGroupContentDesc(lv: number | undefined): string {
    if (lv === undefined) return this.rs('chat_group_follow', '跟随域级');
    if (lv === 2) return this.rs('content_preview', '预览');
    if (lv === 1) return this.rs('content_name_only', '仅名称');
    return this.rs('content_off', '关');
  }

  // ---- 三字段菜单 (showActionMenu; 首项均"跟随域级"=清除该字段覆盖) ----

  private pickChatMuted(chatId: number): void {
    this.getUIContext().getPromptAction().showActionMenu({
      title: this.rs('chat_group_muted_title', '会话静音'),
      buttons: [
        { text: this.rs('chat_group_follow', '跟随域级'), color: $r('app.color.pc_text') },
        { text: this.rs('chat_group_mute_chat', '静音本会话'), color: $r('app.color.pc_text') },
        { text: this.rs('chat_group_allow_chat', '例外放行'), color: $r('app.color.pc_text') },
      ],
    }).then((res: promptAction.ActionMenuSuccessResponse) => {
      if (res.index < 0) return; // 外点取消
      if (res.index === 1) {
        this.applyChatMuted(chatId, true);
      } else if (res.index === 2) {
        this.applyChatMuted(chatId, false);
      } else {
        this.applyChatMuted(chatId, undefined);
      }
      this.getUIContext().getPromptAction().showToast({ message: this.rs('saved_toast', '设置已保存') });
    }).catch(() => {
    });
  }

  private pickChatSound(chatId: number): void {
    this.getUIContext().getPromptAction().showActionMenu({
      title: this.rs('chat_group_ring_title', '会话铃声'),
      buttons: [
        { text: this.rs('chat_group_follow', '跟随域级'), color: $r('app.color.pc_text') },
        { text: this.rs('ring_default', '默认铃声'), color: $r('app.color.pc_text') },
        { text: this.rs('ring_gentle', '柔和提醒'), color: $r('app.color.pc_text') },
        { text: this.rs('ring_off', '静音'), color: $r('app.color.pc_text') },
        { text: this.rs('ring_custom', '自定义'), color: $r('app.color.pc_text') },
      ],
    }).then((res: promptAction.ActionMenuSuccessResponse) => {
      if (res.index < 0) return; // 外点取消
      if (res.index < 4) {
        const modes: Array<string | undefined> = [undefined, 'default', 'gentle', 'off'];
        this.applyChatSound(chatId, modes[res.index]);
        this.getUIContext().getPromptAction().showToast({ message: this.rs('ring_saved', '铃声设置已保存') });
      } else {
        this.pickChatCustomSoundName(chatId); // 自定义 rawfile 文件名输入 (浮层见 chatCustomSoundCover)
      }
    }).catch(() => {
    });
  }

  private pickChatContent(chatId: number): void {
    this.getUIContext().getPromptAction().showActionMenu({
      title: this.rs('chat_group_content_title', '会话内容'),
      buttons: [
        { text: this.rs('chat_group_follow', '跟随域级'), color: $r('app.color.pc_text') },
        { text: this.rs('content_preview', '预览'), color: $r('app.color.pc_text') },
        { text: this.rs('content_name_only', '仅名称'), color: $r('app.color.pc_text') },
        { text: this.rs('content_off', '关'), color: $r('app.color.pc_text') },
      ],
    }).then((res: promptAction.ActionMenuSuccessResponse) => {
      if (res.index < 0) return; // 外点取消
      const levels: Array<number | undefined> = [undefined, 2, 1, 0];
      this.applyChatContent(chatId, levels[res.index]);
      this.getUIContext().getPromptAction().showToast({ message: this.rs('saved_toast', '设置已保存') });
    }).catch(() => {
    });
  }

  // ---- 写覆盖 (保留未改动字段; 全 undefined 自动清除条目) ----

  private applyChatMuted(chatId: number, v: boolean | undefined): void {
    const cur = Notifier.getInstance().getChatOverride(chatId);
    const next: ChatNotifOverride = {};
    if (v !== undefined) next.muted = v;
    if (cur !== undefined && cur.soundMode !== undefined) next.soundMode = cur.soundMode;
    if (cur !== undefined && cur.contentLevel !== undefined) next.contentLevel = cur.contentLevel;
    this.writeChatOverride(chatId, next);
  }

  private applyChatSound(chatId: number, mode: string | undefined): void {
    const cur = Notifier.getInstance().getChatOverride(chatId);
    const next: ChatNotifOverride = {};
    if (mode !== undefined) next.soundMode = mode;
    if (cur !== undefined && cur.muted !== undefined) next.muted = cur.muted;
    if (cur !== undefined && cur.contentLevel !== undefined) next.contentLevel = cur.contentLevel;
    this.writeChatOverride(chatId, next);
  }

  private applyChatContent(chatId: number, lv: number | undefined): void {
    const cur = Notifier.getInstance().getChatOverride(chatId);
    const next: ChatNotifOverride = {};
    if (lv !== undefined) next.contentLevel = lv;
    if (cur !== undefined && cur.muted !== undefined) next.muted = cur.muted;
    if (cur !== undefined && cur.soundMode !== undefined) next.soundMode = cur.soundMode;
    this.writeChatOverride(chatId, next);
  }

  /** 统一写入口: 三字段全 undefined (= 全部跟随域级) → clearChatOverride + 移除行;
   *  否则 setChatOverride (保留其它字段) + upsert 行镜像 */
  private writeChatOverride(chatId: number, next: ChatNotifOverride): void {
    const notif = Notifier.getInstance();
    if (next.muted === undefined && next.soundMode === undefined && next.contentLevel === undefined) {
      notif.clearChatOverride(chatId);
      this.removeChatGroupRow(chatId);
      return;
    }
    notif.setChatOverride(chatId, next);
    this.upsertChatGroupRow(chatId, next);
  }

  private upsertChatGroupRow(chatId: number, ov: ChatNotifOverride): void {
    const list: ChatGroupRow[] = this.chatGroupRows.slice();
    let found = false;
    for (let i = 0; i < list.length; i++) {
      if (list[i].chatId === chatId) {
        const r = this.cloneChatGroupRow(list[i]);
        r.muted = ov.muted;
        r.soundMode = ov.soundMode;
        r.contentLevel = ov.contentLevel;
        list[i] = r;
        found = true;
        break;
      }
    }
    if (!found) {
      list.push({ chatId: chatId, title: this.chatGroupTitle(chatId), muted: ov.muted, soundMode: ov.soundMode, contentLevel: ov.contentLevel });
      this.resolveChatGroupTitle(chatId);
    }
    this.chatGroupRows = list;
  }

  private removeChatGroupRow(chatId: number): void {
    const list: ChatGroupRow[] = [];
    for (const r of this.chatGroupRows) {
      if (r.chatId !== chatId) list.push(r);
    }
    this.chatGroupRows = list;
  }

  /** 移除整行分组 (恢复域级默认; 行内"移除"按钮) */
  private removeChatGroup(chatId: number): void {
    Notifier.getInstance().clearChatOverride(chatId);
    this.removeChatGroupRow(chatId);
    this.getUIContext().getPromptAction().showToast({ message: this.rs('chat_group_removed', '已恢复域级默认') });
  }

  // ---- 会话选择器 (浮层 chatPickerCover; 候选 = Dialogs 主列表, 排除已分组, 标题过滤) ----

  private openChatPicker(): void {
    this.chatPickerQuery = '';
    this.chatPickerOpen = true;
  }

  private pickerCandidates(): ChatPickerRow[] {
    const q = this.chatPickerQuery.trim().toLowerCase();
    const taken: Set<number> = new Set<number>();
    for (const r of this.chatGroupRows) taken.add(r.chatId);
    const out: ChatPickerRow[] = [];
    const list = Dialogs.getInstance().getList();
    for (let i = 0; i < list.length; i++) {
      const d = list[i];
      if (taken.has(d.id)) continue;
      const t = d.title.length > 0 ? d.title : this.rs('chat_group_untitled', '会话 %1$d', d.id);
      if (q.length > 0 && t.toLowerCase().indexOf(q) < 0) continue;
      out.push({ chatId: d.id, title: t });
      if (out.length >= 50) break;
    }
    return out;
  }

  private addChatGroup(chatId: number, title: string): void {
    for (const r of this.chatGroupRows) {
      if (r.chatId === chatId) {
        this.chatPickerOpen = false;
        return;
      }
    }
    // 空覆盖行 (三字段跟随域级) 暂不写 Notifier — 配置任一字段时由 writeChatOverride 落表,
    // 全默认行与"无覆盖"等价, 不占覆盖表条目
    const list: ChatGroupRow[] = this.chatGroupRows.slice();
    list.push({ chatId: chatId, title: title, muted: undefined, soundMode: undefined, contentLevel: undefined });
    this.chatGroupRows = list;
    this.resolveChatGroupTitle(chatId);
    this.chatPickerOpen = false;
  }

  // ---- 会话级自定义铃声输入 (镜像域级 customSound 浮层) ----

  private pickChatCustomSoundName(chatId: number): Promise<string | undefined> {
    return new Promise<string | undefined>((resolve: (v: string | undefined) => void) => {
      this.chatCustomSoundResolve = resolve;
      this.chatCustomSoundId = chatId;
      this.chatCustomSoundInput = '';
      this.chatCustomSoundOpen = true;
    });
  }

  private confirmChatCustomSound(): void {
    const name = this.chatCustomSoundInput.trim();
    const r = this.chatCustomSoundResolve;
    this.chatCustomSoundResolve = undefined;
    this.chatCustomSoundOpen = false;
    if (name.length === 0) {
      this.getUIContext().getPromptAction().showToast({ message: this.rs('ring_name_hint', '请输入 rawfile 中的音频文件名') });
      if (r !== undefined) r(undefined);
      return;
    }
    this.applyChatSound(this.chatCustomSoundId, name);
    this.getUIContext().getPromptAction().showToast({ message: this.rs('ring_saved', '铃声设置已保存') });
    if (r !== undefined) r(name);
  }

  private cancelChatCustomSound(): void {
    const r = this.chatCustomSoundResolve;
    this.chatCustomSoundResolve = undefined;
    this.chatCustomSoundOpen = false;
    if (r !== undefined) r(undefined);
  }

  @Builder
  chatPickerCover() {
    Stack() {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor($r('app.color.pc_overlay'))
        .onClick(() => { this.chatPickerOpen = false; })
      Column() {
        Text(this.rs('chat_group_add_title', '添加会话分组'))
          .fontSize(16)
          .fontColor($r('app.color.pc_text'))
        TextInput({ placeholder: this.rs('chat_group_search_ph', '搜索会话'), text: this.chatPickerQuery })
          .fontSize(14)
          .height(40)
          .margin({ top: 12 })
          .onChange((v: string) => { this.chatPickerQuery = v; })
        Scroll() {
          Column() {
            if (this.pickerCandidates().length === 0) {
              Text(this.rs('chat_group_no_chats', '无匹配会话'))
                .fontSize(12)
                .fontColor($r('app.color.pc_text_hint'))
                .width('100%')
                .padding({ top: 12, bottom: 12 })
            } else {
              ForEach(this.pickerCandidates(), (row: ChatPickerRow) => {
                Row() {
                  Text(row.title)
                    .fontSize(14)
                    .fontColor($r('app.color.pc_text'))
                    .layoutWeight(1)
                }
                .width('100%')
                .padding({ top: 8, bottom: 8 })
                .onClick(() => { this.addChatGroup(row.chatId, row.title); })
              }, (row: ChatPickerRow) => 'c' + row.chatId)
            }
          }
          .width('100%')
        }
        .constraintSize({ maxHeight: 360 })
        .margin({ top: 8 })
        .scrollBar(BarState.Off)
        Row() {
          Text(this.rs('cancel', '取消'))
            .fontSize(14)
            .fontColor($r('app.color.pc_text_secondary'))
            .padding({ left: 20, right: 20, top: 10, bottom: 10 })
            .onClick(() => { this.chatPickerOpen = false; })
        }
        .margin({ top: 8 })
      }
      .width('80%')
      .constraintSize({ maxWidth: 420 })
      .padding(16)
      .borderRadius(12)
      .backgroundColor($r('app.color.pc_bg'))
    }
    .width('100%')
    .height('100%')
  }

  @Builder
  chatCustomSoundCover() {
    Stack() {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor($r('app.color.pc_overlay'))
        .onClick(() => { this.cancelChatCustomSound(); })
      Column() {
        Text(this.rs('ring_custom_title', '自定义铃声'))
          .fontSize(16)
          .fontColor($r('app.color.pc_text'))
        Text(this.rs('ring_custom_desc', '输入 rawfile 中的音频文件名 (如 notify.mp3)'))
          .fontSize(12)
          .fontColor($r('app.color.pc_text_hint'))
          .margin({ top: 4 })
        TextInput({ placeholder: this.rs('ring_custom_placeholder', '音频文件名'), text: this.chatCustomSoundInput })
          .fontSize(14)
          .height(40)
          .margin({ top: 12 })
          .onChange((v: string) => { this.chatCustomSoundInput = v; })
          .onSubmit(() => { this.confirmChatCustomSound(); })
        Row() {
          Text(this.rs('cancel', '取消'))
            .fontSize(14)
            .fontColor($r('app.color.pc_text_secondary'))
            .padding({ left: 20, right: 20, top: 10, bottom: 10 })
            .onClick(() => { this.cancelChatCustomSound(); })
          Text(this.rs('confirm_ok', '确定'))
            .fontSize(14)
            .fontColor($r('app.color.pc_accent'))
            .padding({ left: 20, right: 20, top: 10, bottom: 10 })
            .onClick(() => { this.confirmChatCustomSound(); })
        }
        .margin({ top: 8 })
      }
      .width('80%')
      .constraintSize({ maxWidth: 420 })
      .padding(16)
      .borderRadius(12)
      .backgroundColor($r('app.color.pc_bg'))
    }
    .width('100%')
    .height('100%')
  }

  
  private loadQuietFromConfig(): void {
    // R53 Y07: 安静时段读写统一走 Notifier (账号分区 KV 单源; 面板不再直读 AppConfig 旧全局键)
    const notif = Notifier.getInstance();
    this.quietEnabled = notif.isQuietEnabled();
    this.quietStart = notif.getQuietStart();
    this.quietEnd = notif.getQuietEnd();
  }

  
  /** 当前是否处于安静时段 — R54 F24 单源收敛: 委托 Notifier.isInQuietWindow (唯一实现,
   *  按账号分区 KV + quietMinutes 钳制读取; 跨天/全天语义见 Notifier 注释), 本面板不再
   *  自持时钟/跨天逻辑。消费方: toggleQuiet (启用时 toast 判定) 与 QuietHoursCard inQuietNow
   *  (时段提示; 卡片侧另有 quietEnabled && 条件, 与 Notifier 内部启用判定结果一致)。 */
  private isInQuietWindow(): boolean {
    return Notifier.getInstance().isInQuietWindow();
  }

  
  private toggleQuiet(v: boolean): void {
    this.quietEnabled = v;
    // R53 Y07: 经 Notifier 写账号分区 KV (面板不再直写旧全局键)
    Notifier.getInstance().setQuietEnabled(v);
    if (v && this.isInQuietWindow()) {
      this.getUIContext().getPromptAction().showToast({ message: this.rs('quiet_active_toast', '当前处于安静时段, 通知将保持静音') });
    } else {
      this.getUIContext().getPromptAction().showToast({ message: this.rs('saved_toast', '设置已保存') });
    }
  }

  
  private pickQuietTime(isStart: boolean): void {
    const cur = isStart ? this.quietStart : this.quietEnd;
    const base = new Date();
    base.setHours(Math.floor(cur / 60), cur % 60, 0, 0);
    // 鸿蒙 API: UIContext.showTimePickerDialog — 系统时间选择弹窗 (官方语义): 非 Promise,
    // 结果仅在 onAccept/onCancel 回调内可取 (TimePickerResult.hour/minute); useMilitaryTime=true 24 小时制。
    // 确认即经 Notifier 写账号分区 KV (R53 Y07; Notifier.isInQuietWindowOf 消费)。
    this.getUIContext().showTimePickerDialog({
      selected: base,
      useMilitaryTime: true,
      onAccept: (t: TimePickerResult) => {
        const minutes = t.hour * 60 + t.minute;
        if (isStart) {
          this.quietStart = minutes;
          Notifier.getInstance().setQuietStart(minutes);
        } else {
          this.quietEnd = minutes;
          Notifier.getInstance().setQuietEnd(minutes);
        }
        this.getUIContext().getPromptAction().showToast({ message: this.rs('saved_toast', '设置已保存') });
      }
    });
  }

  
  private applyQuietPreset(start: number, end: number): void {
    this.quietStart = start;
    this.quietEnd = end;
    // R53 Y07: 经 Notifier 写账号分区 KV (面板不再直写旧全局键)
    Notifier.getInstance().setQuietRange(start, end);
    this.getUIContext().getPromptAction().showToast({ message: this.rs('saved_toast', '设置已保存') });
  }

  build() {
    Stack() {
      PCPageShell({
        mode: 'back',
        title: $r('app.string.settings_notifications'),
        onBack: () => { this.onClose(); },
        contentTopPadding: 8,
        scrollBar: BarState.Off
      }) {
      // ===== 总开关卡 =====
      Column() {
        PCSwitchRow({ label: this.rs('notif_messages', '消息通知'), desc: this.rs('notif_messages_desc', '新消息到达时显示系统通知'), isOn: this.notifyEnabled, onChange: (v: boolean) => {
          this.toggleNotify(v);
        } })
        Divider().color($r('app.color.pc_divider'))
        PCRow({ label: this.rs('notif_chat_mute', '会话静音'), desc: this.rs('notif_chat_mute_desc', '在右侧详情列"通知"开关可单独静音某会话'), clickable: false })
        Divider().color($r('app.color.pc_divider'))
        // 系统通知设置入口 (API 26.0.0 半模态 + 状态回读; 低版本回退授权弹窗)
        PCRow({
          label: this.rs('notif_sys_settings', '系统通知设置'),
          desc: this.sysNotifySummary.length > 0 ? this.sysNotifySummary : this.rs('notif_sys_settings_desc', '打开系统设置页管理横幅/锁屏/角标'),
          chevron: true,
          onRowClick: () => { this.openSysNotificationSetting(); }
        })
      }
      .width('100%')
      .backgroundColor($r('app.color.pc_header'))
      .borderRadius(10)

      // ===== 通知选项 (多账号/声音/事件/来电/角标/锁屏隐藏) =====
      Column() {
        // R21 25b (25-8): 多账号通知 — 语义锚点持久化, 消费见 Notifier.isNotifyFromAll
        // R49 F39: 原可切换开关两档行为一致 (架构上仅活跃账号事件达 UI, TDLibService
        // 事件路由过滤; 非活跃账号仅更新后台快照 46-5 不触发 UI) = 纯 UI 占位,
        // 无法接线实际差异 (非活跃账号通知扇出属大工程另行排期) → 移除开关,
        // 改为只读行标注「开发中」, 消除误导性两档切换; 锚点 KV 保留供扇出接入后消费
        PCRow({
          label: this.rs('notif_from_all', '所有账号提醒'),
          desc: this.rs('notif_from_all_desc', '多账号后台提醒开发中，当前仅当前账号的新消息提醒'),
          clickable: false
        })
        Divider().color($r('app.color.pc_divider'))
        PCSwitchRow({ label: this.rs('notif_sound', '声音'), desc: this.rs('notif_sound_desc', '通知到达时播放提示音'), isOn: this.notifSound, onChange: (v: boolean) => {
          this.toggleNotifOption('sound', v);
        } })
        Divider().color($r('app.color.pc_divider'))
        // R22 FIX-30-2b (30-2 终态): 全局铃声 — 内置 rawfile 清单选择器 + 试听 (浮层见 globalSoundCover)
        PCRow({
          label: this.rs('ring_global', '全局铃声'),
          desc: this.globalSoundDesc(),
          chevron: true,
          onRowClick: () => { this.openGlobalSound(); }
        })
        Divider().color($r('app.color.pc_divider'))
        PCSwitchRow({ label: this.rs('notif_events', '事件通知'), desc: this.rs('notif_events_desc', '加群、入群等系统事件提醒'), isOn: this.notifEvents, onChange: (v: boolean) => {
          this.toggleNotifOption('events', v);
        } })
        Divider().color($r('app.color.pc_divider'))
        PCSwitchRow({ label: this.rs('notif_calls', '来电通知'), desc: this.rs('notif_calls_desc', '后台收到语音/视频来电时提醒'), isOn: this.notifCalls, onChange: (v: boolean) => {
          this.toggleNotifOption('calls', v);
        } })
        Divider().color($r('app.color.pc_divider'))
        PCSwitchRow({ label: this.rs('notif_badge', '未读角标'), desc: this.rs('notif_badge_desc', '桌面图标显示未读消息数'), isOn: this.notifBadge, onChange: (v: boolean) => {
          this.toggleNotifOption('badge', v);
        } })
        Divider().color($r('app.color.pc_divider'))
        // 48-5 (R31 FIX-K2): 归档角标含静音口径 — PC _includeMutedCounterFolders 等价
        // (默认 true=含静音, 与现状口径一致; 关闭后归档条未读徽章仅计非静音会话,
        //  消费方 DialogsScreen.countArchivedUnread, 见 toggleBadgeIncludeMuted)
        PCSwitchRow({
          label: this.rs('notif_badge_include_muted', '归档角标含静音'),
          // R34 FIX-K4: 说明文案补齐 (R31-K2 按 1 key 口径未加 desc; 语义澄清 —
          // 开关仅作用于归档条未读徽章口径, 桌面角标 (notif_badge) 不受影响)
          desc: this.rs('notif_badge_include_muted_desc', '仅影响归档条未读徽章，不影响桌面角标'),
          isOn: this.badgeIncludeMuted,
          onChange: (v: boolean) => {
            this.toggleBadgeIncludeMuted(v);
          }
        })
        Divider().color($r('app.color.pc_divider'))
        // R21 25b (25-4 补充): 锁屏隐藏内容 (API 26+ 生效; 低版本切换提示不支持, 见 toggleLockScreenHide)
        PCSwitchRow({ label: this.rs('notif_lock_hide', '锁屏隐藏内容'), desc: this.rs('notif_lock_hide_desc', '锁屏时通知不显示消息内容'), isOn: this.lockScreenHide, onChange: (v: boolean) => {
          this.toggleLockScreenHide(v);
        } })
      }
      .width('100%')
      .backgroundColor($r('app.color.pc_header'))
      .borderRadius(10)
      .margin({ top: 10 })

      // ===== 分域设置 (阶段五S.1; 预览行 enabled/颜色随 notifyOn 联动, 见 ScopeSettingsCard) =====
      // F016 (P2): 仅首拉/手动重试前展示 loading; 事件驱动重拉静默 (scopesLoadedOnce)
      if (this.scopesLoading && !this.scopesLoadedOnce) {
        Text(this.rs('notif_scopes_loading', '正在同步分域通知设置…'))
          .fontSize(11)
          .fontColor($r('app.color.pc_text_hint'))
          .width('100%')
          .padding({ left: 20, top: 10 })
      }
      ForEach(this.rows, (row: ScopeRow, idx: number) => {
        Column() {
          ScopeSettingsCard({
            label: row.label,
            notifyOn: row.notifyOn,
            previewOn: row.previewOn,
            onNotifyChange: (v: boolean) => { this.toggleScope(idx, true, v); },
            onPreviewChange: (v: boolean) => { this.toggleScope(idx, false, v); }
          })
          // P2 (F016): 分域拉取失败 → 卡片下显示失败提示 + 点按重试 (原实现静默保留默认
          // "响铃"态, 弱网下显示假状态; 失败域所有写入口已拦截, 见 toggleScope/setContentLevelOf/pickScopeSound)
          if (row.loadFailed) {
            Text(this.rs('scope_sync_failed', '同步失败，点此重试'))
              .fontSize(11)
              .fontColor($r('app.color.pc_accent'))
              .width('100%')
              .padding({ left: 20, top: 4 })
              .onClick(() => { this.loadScopes(); })
          }
          // R21 25b (25-4): 显示内容三档 (预览/仅名称/关) — 选中高亮; 卡片"显示消息预览"为快切
          Row() {
            Text(this.rs('content_label', '显示内容'))
              .fontSize(12)
              .fontColor($r('app.color.pc_text_secondary'))
              .layoutWeight(1)
            Text(this.rs('content_preview', '预览'))
              .fontSize(13)
              .fontColor(this.contentLevels[row.key] === 2 ? $r('app.color.pc_accent') : $r('app.color.pc_text_hint'))
              .fontWeight(this.contentLevels[row.key] === 2 ? FontWeight.Medium : FontWeight.Normal)
              .padding({ left: 10, right: 10, top: 4, bottom: 4 })
              .onClick(() => { this.setContentLevelOf(idx, 2); })
            Text(this.rs('content_name_only', '仅名称'))
              .fontSize(13)
              .fontColor(this.contentLevels[row.key] === 1 ? $r('app.color.pc_accent') : $r('app.color.pc_text_hint'))
              .fontWeight(this.contentLevels[row.key] === 1 ? FontWeight.Medium : FontWeight.Normal)
              .padding({ left: 10, right: 10, top: 4, bottom: 4 })
              .onClick(() => { this.setContentLevelOf(idx, 1); })
            Text(this.rs('content_off', '关'))
              .fontSize(13)
              .fontColor(this.contentLevels[row.key] === 0 ? $r('app.color.pc_accent') : $r('app.color.pc_text_hint'))
              .fontWeight(this.contentLevels[row.key] === 0 ? FontWeight.Medium : FontWeight.Normal)
              .padding({ left: 10, right: 10, top: 4, bottom: 4 })
              .onClick(() => { this.setContentLevelOf(idx, 0); })
          }
          .width('100%')
          .padding({ left: 20, right: 20, top: 6, bottom: 2 })

          Divider().color($r('app.color.pc_divider')).margin({ left: 20 })

          // R21 25b (25-5): 域级铃声 (默认/柔和/静音/自定义 rawfile 文件名; 菜单见 pickScopeSound)
          PCRow({
            label: this.rs('ring_label', '铃声'),
            desc: this.soundModeDesc(this.soundModes[row.key] ?? 'default'),
            chevron: true,
            onRowClick: () => { this.pickScopeSound(idx); }
          })

          // 静音剩余时长 (B2-20): mute_for 为剩余秒数, E-07 面板打开期间每秒递减, 归零自动隐藏
          if (row.muteFor > 0) {
            Text(this.muteRemainText(row.muteFor))
              .fontSize(11)
              .fontColor($r('app.color.pc_text_hint'))
              .width('100%')
              .padding({ left: 20, top: 4 })
          }
        }
      }, (row: ScopeRow) => row.key)

      // ===== 会话分组 (R53 Y08: X25 接入 — per-chat 通知分组; 会话选择器 + 每会话三字段,
      // 数据源/写入 Notifier chatOverrides (setChatOverride 等), 消费优先级 覆盖>参数>域级) =====
      Column() {
        Row() {
          Text(this.rs('chat_group_card', '会话分组'))
            .fontSize(12)
            .fontColor($r('app.color.pc_text_secondary'))
            .layoutWeight(1)
          if (this.chatGroupRows.length > 0) {
            Text(this.rs('chat_group_count', '%1$d 个会话', this.chatGroupRows.length))
              .fontSize(11)
              .fontColor($r('app.color.pc_text_hint'))
          }
        }
        .width('100%')
        .padding({ left: 20, right: 20, top: 10, bottom: 2 })

        PCRow({
          label: this.rs('chat_group_add', '添加会话'),
          desc: this.rs('chat_group_add_desc', '为单个会话设置静音/铃声/内容覆盖'),
          chevron: true,
          onRowClick: () => { this.openChatPicker(); }
        })
        Divider().color($r('app.color.pc_divider')).margin({ left: 20 })

        ForEach(this.chatGroupRows, (row: ChatGroupRow) => {
          Column() {
            Row() {
              Text(row.title)
                .fontSize(13)
                .fontColor($r('app.color.pc_text'))
                .layoutWeight(1)
              Text(this.rs('chat_group_reset', '移除'))
                .fontSize(12)
                .fontColor($r('app.color.pc_accent'))
                .padding({ left: 10, top: 4, bottom: 4 })
                .onClick(() => { this.removeChatGroup(row.chatId); })
            }
            .width('100%')
            .padding({ left: 20, right: 20, top: 6, bottom: 2 })

            // 三字段行: 每项菜单首项"跟随域级"=清除该字段覆盖 (三字段全清除自动移除行)
            PCRow({ label: this.rs('chat_group_muted_label', '静音'), desc: this.chatGroupMutedDesc(row.muted), chevron: true, onRowClick: () => { this.pickChatMuted(row.chatId); } })
            Divider().color($r('app.color.pc_divider')).margin({ left: 20 })
            PCRow({ label: this.rs('chat_group_ring_label', '铃声'), desc: this.chatGroupSoundDesc(row.soundMode), chevron: true, onRowClick: () => { this.pickChatSound(row.chatId); } })
            Divider().color($r('app.color.pc_divider')).margin({ left: 20 })
            PCRow({ label: this.rs('chat_group_content_label', '内容'), desc: this.chatGroupContentDesc(row.contentLevel), chevron: true, onRowClick: () => { this.pickChatContent(row.chatId); } })
          }
        }, (row: ChatGroupRow) => 'g' + row.chatId)
      }
      .width('100%')
      .backgroundColor($r('app.color.pc_header'))
      .borderRadius(10)
      .margin({ top: 10 })

      // ===== 例外 (R21 25b: 服务端例外会话列表 + 本地覆盖; 语义修正: 本地三开关为本地静音覆盖,
      // 非服务端例外 — 服务端例外经 getChatNotificationSettingsExceptions 拉取展示) =====
      Column() {
        Text(this.rs('notif_exceptions', '例外'))
          .fontSize(12)
          .fontColor($r('app.color.pc_text_secondary'))
          .width('100%')
          .padding({ left: 20, top: 10, bottom: 2 })

        // 服务端例外列表 (25-2): 每域例外会话数, 点击展开会话标题
        if (this.exceptionsLoading) {
          Text(this.rs('exceptions_loading', '正在加载例外列表…'))
            .fontSize(11)
            .fontColor($r('app.color.pc_text_hint'))
            .width('100%')
            .padding({ left: 20, top: 4, bottom: 6 })
        } else {
          ForEach(this.rows, (row: ScopeRow) => {
            PCRow({
              label: row.label,
              desc: this.exceptionDesc(row.key),
              chevron: this.exceptionCount(row.key) > 0,
              onRowClick: () => { this.toggleExpand(row.key); }
            })
            if (this.expandedScope === row.key) {
              // 例外会话标题 (展开时异步拉取, 上限 EXCEPTION_TITLE_LIMIT 条; 失败静默)
              if (this.titlesLoading) {
                Text(this.rs('exceptions_loading', '正在加载例外列表…'))
                  .fontSize(11)
                  .fontColor($r('app.color.pc_text_hint'))
                  .width('100%')
                  .padding({ left: 36, top: 4, bottom: 4 })
              } else {
                ForEach(this.exceptionTitles[row.key] ?? [], (t: string, ti: number) => {
                  Text('• ' + t)
                    .fontSize(12)
                    .fontColor($r('app.color.pc_text'))
                    .width('100%')
                    .padding({ left: 36, top: 2, bottom: 2 })
                }, (t: string, ti: number) => 't' + ti)
                if ((this.exceptionIds[row.key]?.length ?? 0) > NotificationsPanel.EXCEPTION_TITLE_LIMIT) {
                  Text(this.rs('exception_more', '等 %1$d 个会话', (this.exceptionIds[row.key]?.length ?? 0) - NotificationsPanel.EXCEPTION_TITLE_LIMIT))
                    .fontSize(11)
                    .fontColor($r('app.color.pc_text_hint'))
                    .width('100%')
                    .padding({ left: 36, top: 2, bottom: 4 })
                }
              }
            }
          }, (row: ScopeRow) => row.key)
        }

        Divider().color($r('app.color.pc_divider')).margin({ top: 6 })

        // 本地覆盖 (25-2 语义修正: 本机静音覆盖, 仅本机生效, 与服务端设置独立)
        Text(this.rs('local_override', '本地覆盖'))
          .fontSize(12)
          .fontColor($r('app.color.pc_text_secondary'))
          .width('100%')
          .padding({ left: 20, top: 8, bottom: 2 })

        ForEach(this.exceptions, (row: ExceptionRow, idx: number) => {
          // R21 25b 语义修正: 新 key (local_override_*) 承载"本地覆盖"文案 —
          // 旧 key notif_exception_* 值仍为"作为例外保持开启"旧语义, 不复用
          PCSwitchRow({ label: row.label, desc: row.on ? this.rs('local_override_on', '本机提醒正常') : this.rs('local_override_off', '本机静音该域'), isOn: row.on, onChange: (v: boolean) => {
            this.toggleException(idx, v);
          } })
          if (idx < this.exceptions.length - 1) {
            Divider().color($r('app.color.pc_divider')).margin({ left: 20 })
          }
        }, (row: ExceptionRow) => row.key)
      }
      .width('100%')
      .backgroundColor($r('app.color.pc_header'))
      .borderRadius(10)
      .margin({ top: 10 })

      // ===== 安静时段 (指定时间段内本地静音; 时间行 enabled 联动与时段提示见 QuietHoursCard) =====
      QuietHoursCard({
        quietEnabled: this.quietEnabled,
        startMinutes: this.quietStart,
        endMinutes: this.quietEnd,
        inQuietNow: this.isInQuietWindow(),
        onToggle: (v: boolean) => { this.toggleQuiet(v); },
        onPickStart: () => { this.pickQuietTime(true); },
        onPickEnd: () => { this.pickQuietTime(false); },
        onApplyPreset: (s: number, e: number) => { this.applyQuietPreset(s, e); }
      })
    }
    // PC_47: 自定义静音时长输入浮层 (仅 customMuteOpen 时叠加)
    if (this.customMuteOpen) {
      this.customMuteCover()
    }
    // R21 25b (25-5): 自定义铃声输入浮层 (仅 customSoundOpen 时叠加)
    if (this.customSoundOpen) {
      this.customSoundCover()
    }
    // R22 FIX-30-2b (30-2): 全局铃声选择浮层 (仅 globalSoundOpen 时叠加)
    if (this.globalSoundOpen) {
      this.globalSoundCover()
    }
    // R53 Y08 (X25 接入): 会话分组浮层 — 会话选择器 / 会话级自定义铃声输入 (仅对应 open 时叠加)
    if (this.chatPickerOpen) {
      this.chatPickerCover()
    }
    if (this.chatCustomSoundOpen) {
      this.chatCustomSoundCover()
    }
    }
    .width('100%')
    .height('100%')
  }
}
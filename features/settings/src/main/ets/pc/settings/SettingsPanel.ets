import { Session } from '@tgoh/core';
import { TDLibService } from '@tgoh/core';
import { AccountManager, AccountInfo } from '@tgoh/core';
import { AppConfig } from '@tgoh/core';
import { CrashRecorder } from '@tgoh/core';
import { IntentRouter } from '@tgoh/core';
import { promptAction } from '@kit.ArkUI';
import { deviceInfo } from '@kit.BasicServicesKit';
import { common, ConfigurationConstant, bundleManager } from '@kit.AbilityKit';
import { EditProfilePanel } from './EditProfilePanel';
import { DataStoragePanel } from './DataStoragePanel';
import { DataUsagePanel } from './DataUsagePanel';
import { NotificationsPanel } from './NotificationsPanel';
import { ChatSettingsPanel } from './ChatSettingsPanel';
import { LanguageSelectPanel } from './LanguageSelectPanel';
import { DevicesPanel } from './DevicesPanel';
import { PrivacyPanel } from './PrivacyPanel';
import { AccountSwitchPanel } from './AccountSwitchPanel';
import { DownloadsPanel } from './DownloadsPanel';
import { AboutPanel } from './AboutPanel';
import { StickerManagerPanel } from './StickerManagerPanel';
import { WallpaperPanel } from './WallpaperPanel';
import { PasscodePanel } from './PasscodePanel';
import { AdvancedPanel } from './AdvancedPanel';
import { LastCrashedPanel } from './LastCrashedPanel';
import { PremiumPanel } from './PremiumPanel';
import { BusinessPanel } from './BusinessPanel';
import { AccountHeaderRow } from './AccountHeaderRow';
import { ProxyQuickEditor } from './ProxyQuickEditor';
import { applyAppTheme } from '@tgoh/uicomponents';
import { PCIcon } from '@tgoh/uicomponents';
import { SYM_BELL, SYM_LOCK, SYM_KEY, SYM_PHONE, SYM_MESSAGE, SYM_STORAGE, SYM_DOWNLOAD2, SYM_PALETTE, SYM_QUESTION, SYM_TEXTFORMAT, SYM_ARROW_UP_RIGHT, SYM_CAMERA, SYM_DOC_TEXT, SYM_LINK, SYM_SMILE, SYM_EDIT, SYM_CLOCK, SYM_STAR, SYM_INFO, SYM_PAPERPLANE, SYM_HOURGLASS } from '@tgoh/uicomponents';


 /**
 * PC 风设置面板 (1:1 参照 Android SettingsActivity 分组结构)
 * 分组: 账号 / 设置(通知/隐私/数据/聊天/外观/语言/设备) / 代理 / 退出
 * 子页: 全部 18 个面板均为真实实现 (实证, 无占位入口)
 */


// ===== BackDispatcher 分层查询 (契约 §2.1 第 6 层: 设置子页 Sheet) =====
// 子面板开合状态经查询函数暴露给 BackDispatcher, 不再经 onSubPanelChange 上抛写
// MainWindowBackNav 模块级 settingsSubPanelOpen 粘滞布尔 (契约强制规则: 禁止粘滞布尔
// 当分层输入 — 粘滞 = 面板销毁/子页被系统关闭后标志仍残留 true, 返回键被空放行)。
// 实现: 组件生命周期注册 getter/closer, 面板卸载 (aboutToDisappear) 即注销, 查询恒 false,
// 无脏残留; 设置抽屉单实例 (modalPage='settings' 互斥渲染), 模块级注册安全。
let settingsSubPanelGetter: (() => boolean) | null = null;
let settingsSubPanelCloser: (() => void) | null = null;

/** BackDispatcher 分层查询: 设置抽屉子面板 (bindSheet) 当前是否打开 */
export function hasSettingsSubPanel(): boolean {
  return settingsSubPanelGetter !== null && settingsSubPanelGetter();
}

/** BackDispatcher 第 6 层执行: 关闭当前设置子页 (currentPage 复位 → 关联 Sheet 收起); 面板未挂载时 no-op */
export function closeSettingsSubPanel(): void {
  if (settingsSubPanelCloser !== null) {
    settingsSubPanelCloser();
  }
}


interface SettingRowDef {
  // R27-FIX-Q1: 完整列表与搜索索引共用同一行定义 (消除双布局 20 行重复定义)
  id: string;
  // 列表分组: account=账号区 / main=设置组 / help=帮助组 (仅完整列表渲染用, 搜索态忽略)
  section: string;
  icon: Resource | string;
  label: Resource | string;
  // 搜索索引串 (含英文界面显示名; 不参与渲染)
  desc: string;
  // 双行样式副标题 (仅界面缩放行); 其余行为空串走单行样式
  infoDesc: string;
  value: string;
  // 是否进设置搜索索引 (账号区行/编辑资料=false)
  searchable: boolean;
  onClick: () => void;
}

@ComponentV2
export struct SettingsPanel {
  @Param onClose: () => void = () => {};
  
  // onSubPanelChange 已废 (第 2 波 R4): SettingsScreen/MainWindowOverlays 均已删透传,
  // 全仓无调用方, 本 @Param 一并移除 — 子面板开合状态改由 hasSettingsSubPanel() 查询
  // (契约 §2.1), 旧上抛链 (SettingsScreen onSubPanelChange → MainWindowOverlays →
  // setSettingsSubPanelOpen) 已整体删除

  
  // R61: @Local → @Param — 父组件 (SettingsScreen) 需初始化直达子页参数;
  // 内部"一次性消费"改由 consumedInitialPage 标志承担 (@Param 只读, 不可自清)
  @Param initialPage: string = '';
  @Local consumedInitialPage: boolean = false;
  
  // 悬停行 id (按 row.id 而非组内下标: 跨分组共用 ForEach 下标会串高亮, R53-F030)
  @Local hoveredId: string = '';
  
  @Local searchText: string = '';
  @Local darkMode: boolean = false;
  /** 减少动画开关镜像 (AppConfig.reduceMotion; 行值/行动画降级即时刷新) */
  @Local reduceMotion: boolean = false;
  
  @Local appVersion: string = '';
  
  @Local lastCrashTs: number = 0;
  
   /**
   *  取值: ''=无 | editProfile | accountSwitch | dataStorage | dataUsage | downloads | notifications |
   *  chatSettings | about | stickerManager | wallpaper | language | devices | privacy | passcode |
   *  advanced | premium | business | lastCrashed */
  @Local currentPage: string = '';
  
  /** 子页 Sheet 显隐 ($$ 双向绑定 bindSheet: 系统关闭 — 点遮罩/下滑/右上 ✕/返回键 — 自动回写 false) */
  @Local subPageOpen: boolean = false;

  /** 本实例注册到模块级的查询/关闭句柄 (身份守卫: 注销时仅当模块级句柄仍指向本实例才清空 —
   *  形态切换 Sheet↔左抽屉互切 时 旧实例 aboutToDisappear 可能晚于 新实例 aboutToAppear,
   *  无条件清空会误删新实例注册 → hasSettingsSubPanel 恒 false, 子面板返回失效直至抽屉重开) */
  private registeredGetter: (() => boolean) | null = null;
  private registeredCloser: (() => void) | null = null;

  aboutToAppear(): void {
    this.darkMode = AppConfig.getInstance().darkMode;
    this.reduceMotion = AppConfig.getInstance().reduceMotion;
    // FIX-47b: 刷新上次崩溃时间戳 (记录可能在启动后被采集到, 打开设置时重读)
    this.lastCrashTs = CrashRecorder.getInstance().getLastCrash()?.ts ?? 0;
    // 版本号从 bundle 读取 (与 AboutPanel 一致)
    try {
      // 鸿蒙 API: bundleManager.getBundleInfoForSelfSync — 同步获取本应用 bundle 信息
      // (@kit.AbilityKit; GET_BUNDLE_INFO_DEFAULT 仅含基础字段, versionName 即应用版本号;
      // 同步 API 失败抛异常须 catch)
      const info = bundleManager.getBundleInfoForSelfSync(bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT);
      this.appVersion = info.versionName;
    } catch (e) {
      this.appVersion = '';
    }
    // 外部直达 (TGEvent.OpenSettings): 打开即跳到指定子面板; 一次性消费后复位 —
    // 抽屉常驻期间再次打开 (条件重建) 或下次普通打开均不残留跳转。
    // R61: @Param 只读, 消费标志代替自清 (面板实例重建时标志复位, 语义等价)
    if (this.initialPage.length > 0 && !this.consumedInitialPage) {
      this.currentPage = this.initialPage;
      this.consumedInitialPage = true;
    }
    // 子面板开合查询注册 (BackDispatcher 分层查询, 契约 §2.1 第 6 层); 本面板不再
    // observe(BackRequested) 消化返回 — 返回键消费已并入 BackDispatcher, 面板只暴露
    // 状态查询与关闭句柄 (子页 Sheet 归本面板所有, 必须由本面板落层)
    this.registeredGetter = (): boolean => this.currentPage !== '' || this.subPageOpen;
    this.registeredCloser = (): void => { this.currentPage = ''; };
    settingsSubPanelGetter = this.registeredGetter;
    settingsSubPanelCloser = this.registeredCloser;
  }

  aboutToDisappear(): void {
    // 注销查询注册 (防泄漏; 抽屉关闭后 hasSettingsSubPanel/closeSettingsSubPanel 恒 no-op,
    // 不产生"子面板已关但标志残留 true"的粘滞)。身份守卫: 仅清空本实例注册的句柄 —
    // 形态切换 (折叠展开/窗口跨大屏阈值) 旧实例销毁与新实例挂载同帧进行, 顺序不确定,
    // 若旧实例 afterDisappear 晚于新实例 aboutToAppear 执行, 无条件清空会误删新实例注册
    if (settingsSubPanelGetter === this.registeredGetter) {
      settingsSubPanelGetter = null;
    }
    if (settingsSubPanelCloser === this.registeredCloser) {
      settingsSubPanelCloser = null;
    }
  }


  
  @Monitor('currentPage')
  private onCurrentPageChanged(): void {
    // 行点击 / 初始直达只写 currentPage, Sheet 显隐经本 monitor 双向同步 (防双变量错位);
    // 开合状态由 BackDispatcher 经 hasSettingsSubPanel() 查询 (契约 §2.1), 不再上抛
    // onSubPanelChange — 模块级 settingsSubPanelOpen 粘滞布尔作为返回输入已废除
    const open: boolean = this.currentPage !== '';
    if (open !== this.subPageOpen) {
      this.subPageOpen = open;
    }
  }

  @Monitor('subPageOpen')
  private onSubPageOpenChanged(): void {
    // Sheet 被系统关闭 (点遮罩/下滑/右上 ✕/系统返回键) → 复位 currentPage:
    // 行路由与 Sheet 显隐保持一致, 二次打开无残留 (契约 §3 第 10 条)
    if (!this.subPageOpen && this.currentPage !== '') {
      this.currentPage = '';
    }
  }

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

  
  private themeLabel(): string {
    const m = AppConfig.getInstance().themeMode;
    if (m === 'auto') return this.rs('theme_follow_system', '跟随系统');
    return m === 'dark' ? this.rs('theme_dark', '深色') : this.rs('theme_light', '浅色');
  }

  
  private passcodeLabel(): string {
    const h = AppConfig.getInstance().passcodeHash;
    return (h !== undefined && h.length > 0) ? this.rs('passcode_enabled', '已开启') : '';
  }

  
  private relTime(ts: number): string {
    const diff = Math.floor(Date.now() / 1000) - Math.floor(ts / 1000);
    if (diff < 60) return this.rs('time_just_now', '刚刚');
    if (diff < 3600) return this.rs('time_min_ago', Math.floor(diff / 60) + ' 分钟前', Math.floor(diff / 60));
    if (diff < 86400) return this.rs('time_hour_ago', Math.floor(diff / 3600) + ' 小时前', Math.floor(diff / 3600));
    return this.rs('time_day_ago', Math.floor(diff / 86400) + ' 天前', Math.floor(diff / 86400));
  }

  private cycleTheme(): void {
    const cfg = AppConfig.getInstance();
    const modes: string[] = ['auto', 'dark', 'light'];
    const cur: string = cfg.themeMode === 'auto' ? 'auto' : (cfg.themeMode === 'dark' ? 'dark' : 'light');
    const idx = modes.indexOf(cur);
    const next: string = modes[(idx + 1) % modes.length];
    cfg.themeMode = next;
    if (next === 'auto') {
      // 跟随系统: 用系统当前 colorMode 立即生效
      // 鸿蒙 API: UIAbilityContext.config.colorMode — 系统当前色彩模式 (ConfigurationConstant
      // .ColorMode.COLOR_MODE_DARK/LIGHT; 仅"跟随系统"档读取, 深/浅色档直接写死, 官方语义)
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      cfg.darkMode = ctx.config.colorMode === ConfigurationConstant.ColorMode.COLOR_MODE_DARK;
    } else {
      cfg.darkMode = next === 'dark';
    }
    cfg.save().catch(() => {});
    this.applyTheme();
  }

  
  private applyTheme(): void {
    const dark = AppConfig.getInstance().darkMode;
    this.darkMode = dark;
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    // 主题双轨应用已收敛至 ThemeApplier.applyAppTheme (uicomponents, R52 X22):
    // V1 setColorMode + 系统栏内容色 + V2 ThemeManager tokens 一份实现, 与主菜单
    // 夜间快捷开关 (TGSidebarHeader) 共用; 鸿蒙 API 批注随实现迁移至该文件
    applyAppTheme(ctx, AppConfig.getInstance().themeMode, dark);
  }

  
  private reduceMotionLabel(): string {
    return AppConfig.getInstance().reduceMotion ? this.rs('reduce_motion_enabled', '已开启') : '';
  }

  /** 减少动画开关 (spec §14.7): 点击切换 + 持久化; 行动画/过渡时长降级见 animDuration */
  private toggleReduceMotion(): void {
    const cfg = AppConfig.getInstance();
    cfg.reduceMotion = !cfg.reduceMotion;
    this.reduceMotion = cfg.reduceMotion;
    cfg.save().catch(() => {});
  }

  /** 动画时长 (reduceMotion 开启 → 0 即时切换, 动画时长降级链首处消费; 全仓体系后续轮接入) */
  private animDuration(): number {
    return this.reduceMotion ? 0 : 120;
  }

  
  private async openFaq(): Promise<void> {
    await IntentRouter.getInstance().route('https://telegram.org/faq', { from: 'settings' });
  }

  
   /**
   *  双账号场景确认切换语义 (tdesktop logoutWithChecks): 注册表还有其他账号时, 确认文案
   *  明示"退出后切换到其他账号", 登出后经 AccountManager.switchTo 切到剩余账号 (其客户端仍
   *  Ready, switchAccount 广播授权态, Index 据此回主窗口), 不回登录页; 单账号场景回登录页。 */
  private async doLogout(): Promise<void> {
    // 打开确认框时快照"其他注册账号" (登出/移除只作用于当前账号, 该集合在对话框期间不变;
    // 与 AccountSwitchPanel 的账号列表同源)
    const remaining: AccountInfo[] = AccountManager.getInstance().getAccounts()
      .filter((a: AccountInfo): boolean => a.index !== TDLibService.getInstance().getActiveIndex());
    this.getUIContext().getPromptAction().showDialog({
      title: this.rs('logout', '退出登录'),
      message: remaining.length > 0 ? this.rs('logout_confirm_multi', '退出后将切换到其他账号，确定退出当前账号吗？') : this.rs('logout_confirm_single', '确定要退出当前账号吗？'),
      buttons: [
        { text: this.rs('cancel', '取消'), color: $r('app.color.pc_text_secondary') },
        { text: this.rs('logout_confirm', '退出'), color: $r('app.color.pc_red') },
      ],
    }).then(async (res: promptAction.ShowDialogSuccessResponse) => {
      if (res.index === 1) {
        try {
          // await 登出完成 (TDLib 授权撤销 + 数据层重置) 后再移除注册表:
          // 若登出失败账号仍保留在注册表, 不会出现"注册表已删但服务器会话仍有效"的不一致
          await Session.getInstance().logout();
          // 从多账号注册表移除 (重启后不再恢复该账号)
          AccountManager.getInstance().unregister(TDLibService.getInstance().getActiveIndex());
          // 双账号场景确认切换语义落地: 登出后自动切到剩余账号 (与 AccountSwitchPanel.switchTo
          // 同路径; 单账号场景 remaining 为空, 保持原行为回登录页)
          if (remaining.length > 0) {
            AccountManager.getInstance().switchTo(remaining[0].index);
          }
        } catch (e) {
          // 登出链任一步失败: 提示后保持现状 — 账号仍保留在注册表, 不产生
          // "注册表已删但服务器会话仍有效"不一致; 抽屉保持打开可重试
          // (参照 DeleteAccountPanel 收尾链 try/catch 样板; settings 模块无 exit_failed 资源, 走 fallback)
          this.getUIContext().getPromptAction().showToast({ message: this.rs('exit_failed', '退出失败，请稍后重试') });
          return;
        }
        this.onClose();
      }
    }).catch(() => {});
  }

  
  private doClearData(): void {
    this.getUIContext().getPromptAction().showDialog({
      title: this.rs('clear_local_data', '清除本地数据'),
      message: this.rs('clear_data_confirm', '将删除本设备的登录授权和全部本地缓存（账号数据在服务器端不受影响），并回到登录页。确定继续？'),
      buttons: [
        { text: this.rs('cancel', '取消'), color: $r('app.color.pc_text_secondary') },
        { text: this.rs('clear_btn', '清除'), color: $r('app.color.pc_red') },
      ],
    }).then(async (res: promptAction.ShowDialogSuccessResponse) => {
      if (res.index === 1) {
        try {
          // 收敛至 Session.clearLocalDataAndLogout 单一入口 (R52 X22 / F048 P2):
          // 串行 await 防并发语义原样保留 (logout 后 clearLocalData 再 close+删库+重建)
          await Session.getInstance().clearLocalDataAndLogout();
        } catch (e) {
          // 清除失败: 数据层已回退, 提示后保持现状不关抽屉 (用户可重试)
          this.getUIContext().getPromptAction().showToast({ message: this.rs('infopanel_clear_failed', '清除失败，请稍后重试') });
          return;
        }
        this.onClose();
      }
    }).catch(() => {});
  }

  
   /**
   *  清空 AppConfig.searchHistory 并持久化。SearchOverlay 在 aboutToAppear 重新读取,
   *  常驻浮层内存态经重新聚焦 (onFocus/onFocusTick) 回读同步 (见 report-R12-搜索 联动待办) */
  private clearSearchHistory(): void {
    this.getUIContext().getPromptAction().showDialog({
      title: this.rs('clear_search_history', '清空搜索历史'),
      message: this.rs('clear_search_history_confirm', '确定清空所有最近搜索记录？'),
      buttons: [
        { text: this.rs('cancel', '取消'), color: $r('app.color.pc_text_secondary') },
        { text: this.rs('clear_btn', '清空'), color: $r('app.color.pc_red') },
      ],
    }).then((res: promptAction.ShowDialogSuccessResponse) => {
      if (res.index === 1) {
        AppConfig.getInstance().searchHistory = [];
        AppConfig.getInstance().save();
      }
    }).catch(() => {});
  }

  @Builder
  SettingRow(row: SettingRowDef) {
    Row() {
      PCIcon({ icon: row.icon, iconSize: 18 })
      Text(row.label)
        .fontSize(14)
        .fontColor($r('app.color.pc_text'))
        .layoutWeight(1)
        // 与 PCRow 同款: 单行 + 省略号, 防长标签换行撑破固定 48 高行导致 value/箭头垂直错位
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
      if (row.value.length > 0) {
        Text(row.value)
          .fontSize(12)
          .fontColor($r('app.color.pc_text_secondary'))
          // 与 PCRow 同款: 值文本与标签/箭头间补 8 间距 (此前贴标签导致挤连)
          .margin({ left: 8 })
      }
      Text('›').fontSize(18).fontColor($r('app.color.pc_text_hint')).margin({ left: 8 })
    }
    .width('100%')
    .height(48)
    .padding({ left: 20, right: 20 })
    .backgroundColor(this.hoveredId === row.id ? $r('app.color.pc_hover') : Color.Transparent)
    .onHover((h: boolean) => { this.hoveredId = h ? row.id : ''; })
    .animation({ duration: this.animDuration(), curve: Curve.EaseOut })
    .onClick(() => { row.onClick(); })
  }

  
  @Builder
  InfoRow(id: string, icon: Resource | string, label: Resource | string, desc: string, onClick: () => void) {
    Row() {
      PCIcon({ icon: icon, iconSize: 18 })
      Column() {
        Text(label)
          .fontSize(14)
          .fontColor($r('app.color.pc_text'))
        Text(desc)
          .fontSize(11)
          .fontColor($r('app.color.pc_text_hint'))
          .margin({ top: 2 })
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)
    }
    .width('100%')
    .height(56)
    .padding({ left: 20, right: 20 })
    .backgroundColor(this.hoveredId === id ? $r('app.color.pc_hover') : Color.Transparent)
    .onHover((h: boolean) => { this.hoveredId = h ? id : ''; })
    .animation({ duration: this.animDuration(), curve: Curve.EaseOut })
    // onClick 由调用方传入 (R27-FIX-Q1: 界面缩放行经行定义 onClick 提示在系统设置调整, 与搜索态同源)
    .onClick(() => { onClick(); })
  }

  // 行渲染分发 (R27-FIX-Q1): infoDesc 非空 → 双行样式 (InfoRow), 否则单行 (SettingRow);
  // 完整列表 (账号区/设置组/帮助组) 经本分发渲染; 搜索态按设计仅单行渲染 (SettingRow,
  // 见 zoom 行注释: 搜索结果单行 label 命中), 不经过本分发; 悬停高亮按 row.id 判定 (跨分组不串行)
  @Builder
  SettingRowItem(row: SettingRowDef) {
    if (row.infoDesc.length > 0) {
      this.InfoRow(row.id, row.icon, row.label, row.infoDesc, row.onClick)
    } else {
      this.SettingRow(row)
    }
  }

  @Builder
  SectionHeader(title: Resource | string) {
    Text(title)
      .fontSize(12)
      .fontColor($r('app.color.pc_accent'))
      .fontWeight(FontWeight.Medium)
      .width('100%')
      .padding({ left: 20, top: 16, bottom: 6 })
  }

  
  private langLabel(): string {
    return AppConfig.getInstance().language === 'en' ? 'English' : this.rs('lang_zh_hans', '简体中文');
  }

  
   /**
   * 全量行定义单一数据源 (R27-FIX-Q1): 完整列表与搜索索引同源, 消除双布局 20 行重复定义。
   * - section 分组: account=账号区 / main=设置组 / help=帮助组 (仅完整列表渲染用, 搜索态忽略)
   * - searchable=false 的行 (账号区行/编辑资料) 只出现在完整列表, 不进设置搜索索引 —
   *   与 AccountHeaderRow/退出行同规则; 例外: premium 行可被搜索 (tdesktop settings_search.cpp:254-259
   *   明确 main/premium 可被搜索, 带星标)
   * - value 动态取值 (密码锁/主题/语言/版本/崩溃时间), 每次调用实时生成
   * - desc 是搜索索引: 追加英文界面下的渲染显示名 (en_US string.json 取值), 使英文界面按显示名可搜;
   *   中文/英文别名均不参与渲染 (SettingRow 只用 icon/label/value, InfoRow 用 icon/label/infoDesc)
   * - infoDesc 非空 → 完整列表以双行样式 (InfoRow) 渲染, 其余行单行样式
   */
  private settingRows(): SettingRowDef[] {
    const rows: SettingRowDef[] = [
      // Telegram Premium 入口 (33b, tdesktop 账号区 BuildPremiumSection 语义: 星标样式,
      // 设置主菜单 Premium 项可被搜索 — 见上方 searchable 例外说明)
      // 已替换 SYM_STAR (Premium 星标; sys.symbol.star 矢量)
      { id: 'premium', section: 'account', icon: SYM_STAR, label: 'Telegram Premium', desc: this.rs('settings_search_premium', 'Telegram Premium 订阅 升级 高级功能 会员 特性 星标 Premium'), infoDesc: '', value: '', searchable: true, onClick: () => { this.currentPage = 'premium'; } },
      // 商业账户入口 (R54 F02 遗留销项: 41-harmony-capability.md:95 "Business 5 项全缺" —
      // BusinessPanel 覆盖问候语/自动回复两表单; 图标 emoji 回退: 无等价系统符号
      // (building/suitcase 均无效, 同 PCSymbols 缺省回退思路; 位置: tdesktop 账号区
      // Premium 之下 Business 语义)
      { id: 'business', section: 'account', icon: '💼', label: this.rs('business_account', '商业账户'), desc: this.rs('settings_search_business', '商业账户 问候语 自动回复 离线 商务 营业 Business Greeting Away'), infoDesc: '', value: '', searchable: true, onClick: () => { this.currentPage = 'business'; } },
      // 编辑资料入口 (EditProfilePanel 直达; 与 AccountSwitchPanel 内 onEditProfile 入口并存,
      // 账号区行不参与设置搜索索引 — 与 AccountHeaderRow/退出行同规则)
      { id: 'editProfile', section: 'account', icon: SYM_EDIT, label: this.rs('edit_profile', '编辑资料'), desc: this.rs('settings_search_edit_profile', '编辑资料 资料 名字 头像 用户名 简介'), infoDesc: '', value: '', searchable: false, onClick: () => { this.currentPage = 'editProfile'; } },
      // 试点 SymbolGlyph 矢量图标 (经 PCSymbols 目录, 构建校验通过)
      { id: 'notifications', section: 'main', icon: SYM_BELL, label: $r('app.string.settings_notifications'), desc: this.rs('settings_kw_notifications', '通知和声音 通知 声音 消息提醒 免打扰 铃声 Notifications'), infoDesc: '', value: '', searchable: true, onClick: () => { this.currentPage = 'notifications'; } },
      { id: 'privacy', section: 'main', icon: SYM_LOCK, label: $r('app.string.settings_privacy'), desc: this.rs('settings_kw_privacy', '隐私和安全 隐私 安全 权限 黑名单 双重验证 Privacy and Security'), infoDesc: '', value: '', searchable: true, onClick: () => { this.currentPage = 'privacy'; } },
      // 清空最近搜索 (13-4, tdesktop 隐私设置 recent searches 对标: 本地搜索历史清空入口;
      // 图标 SYM_CLOCK = 历史语义, 与 SearchHistoryList 一致)
      { id: 'clearSearchHistory', section: 'main', icon: SYM_CLOCK, label: this.rs('clear_recent_searches', '清空最近搜索'), desc: this.rs('settings_search_clear_recent', '清空最近搜索 搜索历史 最近搜索 记录 隐私 清理 Clear Recent Searches'), infoDesc: '', value: '', searchable: true, onClick: () => { this.clearSearchHistory(); } },
      // 密码锁设置入口 (PasscodePanel 阶段D.2 功能此前无入口, 属功能缺失修复)
      { id: 'passcode', section: 'main', icon: SYM_KEY, label: this.rs('passcode_label', '密码锁'), desc: this.rs('settings_search_passcode', '密码锁 本地密码 锁定 解锁'), infoDesc: '', value: this.passcodeLabel(), searchable: true, onClick: () => { this.currentPage = 'passcode'; } },
      { id: 'dataStorage', section: 'main', icon: SYM_STORAGE, label: $r('app.string.settings_data'), desc: this.rs('settings_kw_data', '数据和存储 数据 存储 缓存 清理 空间 Data and Storage'), infoDesc: '', value: '', searchable: true, onClick: () => { this.currentPage = 'dataStorage'; } },
      // 网络使用入口 (FIX-46-8, tdesktop Data Usage 对标: 数据与存储组内紧随其后;
      // 图标已替换 SYM_PAPERPLANE (流量; chart 无等价物, paperplane 近似)
      { id: 'dataUsage', section: 'main', icon: SYM_PAPERPLANE, label: this.rs('datausage_title', '网络使用'), desc: this.rs('settings_kw_datausage', '网络使用 流量 数据用量 统计 上行 下行 Data Usage'), infoDesc: '', value: '', searchable: true, onClick: () => { this.currentPage = 'dataUsage'; } },
      { id: 'downloads', section: 'main', icon: SYM_DOWNLOAD2, label: this.rs('downloads', '下载管理'), desc: this.rs('settings_search_downloads', '下载管理 下载 路径 任务'), infoDesc: '', value: '', searchable: true, onClick: () => { this.currentPage = 'downloads'; } },
      { id: 'chatSettings', section: 'main', icon: SYM_MESSAGE, label: $r('app.string.settings_chat'), desc: this.rs('settings_kw_chat', '聊天设置 聊天 消息 键盘 粘贴 Chat Settings'), infoDesc: '', value: '', searchable: true, onClick: () => { this.currentPage = 'chatSettings'; } },
      // 界面缩放说明 (鸿蒙系统界面缩放自动生效, 全部 vp 布局随档位缩放; 无应用内开关);
      // 完整列表以双行样式渲染 (infoDesc 副标题), 搜索态仅以单行 label 命中
      { id: 'zoom', section: 'main', icon: SYM_TEXTFORMAT, label: this.rs('zoom_label', '界面缩放'), desc: this.rs('settings_search_scale', '界面缩放 缩放 显示 字体 大小 跟随系统界面缩放 0.85x 1.3x'), infoDesc: this.rs('zoom_desc', '跟随系统界面缩放 (0.85x–1.3x)'), value: '', searchable: true, onClick: () => { this.getUIContext().getPromptAction().showToast({ message: this.rs('zoom_toast', '已在系统设置-显示中调整') }); } },
      // 贴纸管理入口 (tdesktop Settings > Stickers)
      // 已替换 SYM_SMILE (贴纸; theatermasks 无等价物, face_smiling 近似)
      { id: 'stickerManager', section: 'main', icon: SYM_SMILE, label: this.rs('sticker_manager', '贴纸管理'), desc: this.rs('settings_search_stickers', '贴纸管理 贴纸 表情包'), infoDesc: '', value: '', searchable: true, onClick: () => { this.currentPage = 'stickerManager'; } },
      // 壁纸库入口 (tdesktop Settings > Chat Background)
      // 已替换 SYM_CAMERA (壁纸; photo 无等价物, camera 近似)
      { id: 'wallpaper', section: 'main', icon: SYM_CAMERA, label: this.rs('wallpapers', '壁纸库'), desc: this.rs('settings_search_wallpapers', '壁纸库 壁纸 聊天背景 背景'), infoDesc: '', value: '', searchable: true, onClick: () => { this.currentPage = 'wallpaper'; } },
      { id: 'appearance', section: 'main', icon: SYM_PALETTE, label: this.rs('appearance', '外观'), desc: this.rs('settings_search_appearance', '外观 主题 深色 浅色 暗色 跟随系统'), infoDesc: '', value: this.themeLabel(), searchable: true, onClick: () => { this.cycleTheme(); } },
      // 减少动画 (spec §14.7 动画速度/减少动画; 点击开关即时生效并持久化, 行值镜像状态;
      // 行动画/子面板过渡降级见 animDuration, 全仓动画时长体系 16.5 后续轮接入)
      { id: 'reduceMotion', section: 'main', icon: SYM_HOURGLASS, label: this.rs('reduce_motion', '减少动画'), desc: this.rs('settings_search_reduce_motion', '减少动画 动画 动效 过渡 性能 无障碍 减负 Reduce Motion'), infoDesc: '', value: this.reduceMotionLabel(), searchable: true, onClick: () => { this.toggleReduceMotion(); } },
      // 已替换 SYM_LINK (语言; globe 无等价物, link 近似)
      { id: 'language', section: 'main', icon: SYM_LINK, label: $r('app.string.settings_language'), desc: this.rs('settings_kw_language', '语言 English 简体中文 英文 Language'), infoDesc: '', value: this.langLabel(), searchable: true, onClick: () => { this.currentPage = 'language'; } },
      { id: 'devices', section: 'main', icon: SYM_PHONE, label: $r('app.string.settings_devices'), desc: this.rs('settings_kw_devices', '设备 在线设备 会话 活跃 Devices'), infoDesc: '', value: '', searchable: true, onClick: () => { this.currentPage = 'devices'; } },
      // 高级设置入口 (tdesktop Settings > Advanced, 聚合 代理/数据/下载/关于/性能)
      // 已替换 SYM_ARROW_UP_RIGHT (高级设置; rocket 无等价物, arrow_up_right 近似)
      { id: 'advanced', section: 'main', icon: SYM_ARROW_UP_RIGHT, label: this.rs('advanced_settings', '高级设置'), desc: this.rs('settings_search_advanced', '高级设置 代理 实验性 优化'), infoDesc: '', value: '', searchable: true, onClick: () => { this.currentPage = 'advanced'; } },
      { id: 'faq', section: 'help', icon: SYM_QUESTION, label: 'Telegram FAQ', desc: this.rs('settings_search_faq', 'Telegram FAQ 帮助 常见问题'), infoDesc: '', value: '', searchable: true, onClick: () => { this.openFaq(); } },
      // 已替换 SYM_DOC_TEXT (关于; clipboard 无等价物, doc_text 近似)
      { id: 'about', section: 'help', icon: SYM_DOC_TEXT, label: $r('app.string.settings_about'), desc: this.rs('settings_kw_about', '关于 版本 更新 信息 About'), infoDesc: '', value: this.appVersion, searchable: true, onClick: () => { this.currentPage = 'about'; } },
    ];
    // FIX-47b: 上次崩溃行 (仅存在崩溃记录时入列表/搜索索引; PC LastCrashedWindow 简化版入口,
    // 采集链路见 commons/core service/CrashRecorder, 面板见 LastCrashedPanel)
    if (this.lastCrashTs > 0) {
      rows.push({ id: 'lastCrashed', section: 'main', icon: SYM_INFO, label: this.rs('last_crash', '上次崩溃'), desc: this.rs('settings_search_last_crash', '上次崩溃 崩溃 异常 恢复 日志 Last Crash'), infoDesc: '', value: this.relTime(this.lastCrashTs), searchable: true, onClick: () => { this.currentPage = 'lastCrashed'; } });
    }
    return rows;
  }

  // 完整列表按分组取行 (R27-FIX-Q1: 渲染与搜索共用 settingRows 单一数据源)
  private sectionRows(section: string): SettingRowDef[] {
    return this.settingRows().filter((r: SettingRowDef): boolean => r.section === section);
  }

  // 按 id 取行定义 (分组内需插分隔线的行用, 如帮助组 faq/about 之间; id 必存在于 settingRows)
  private rowById(id: string): SettingRowDef {
    const found: SettingRowDef | undefined = this.settingRows().find((r: SettingRowDef): boolean => r.id === id);
    return found as SettingRowDef;
  }

  private filteredRows(): SettingRowDef[] {
    const q = this.searchText.trim().toLowerCase();
    if (q.length === 0) return [];
    return this.settingRows().filter((r: SettingRowDef): boolean => {
      // 账号区行不进搜索索引 (与 AccountHeaderRow/退出行同规则)
      if (!r.searchable) return false;
      // 硬编码中文 label 直接参与匹配; 资源 label 由 desc 全称覆盖
      if (r.desc.toLowerCase().includes(q)) return true;
      if (typeof r.label === 'string') return r.label.toLowerCase().includes(q);
      return false;
    });
  }

  /**
   * 子页 Sheet 内容 (根 Stack bindSheet 承载): 18 个子面板按 currentPage 路由 —
   * 与旧全窗覆盖层同链 (天然互斥, 统一返回), 仅承载从「自绘遮罩+卡片层」换为系统 Sheet;
   * 面板实例随 currentPage if/else 挂载, Sheet 关闭即卸载, 二次打开无残留数据
   */
  @Builder
  SubPageContent() {
    Column() {
      if (this.currentPage === 'editProfile') {
        EditProfilePanel({
          onClose: () => { this.currentPage = ''; }
        })
      } else if (this.currentPage === 'accountSwitch') {
        AccountSwitchPanel({
          // onClose 仅收起切换面板 (点遮罩/取消/点当前账号行)
          onClose: () => { this.currentPage = ''; },
          // 真正切换/添加账号成功后关闭整个设置抽屉 (界面数据已重置)
          onSwitched: () => { this.onClose(); },
          onEditProfile: () => { this.currentPage = 'editProfile'; }
        })
      } else if (this.currentPage === 'dataStorage') {
        DataStoragePanel({ onClose: () => { this.currentPage = ''; } })
      } else if (this.currentPage === 'dataUsage') {
        DataUsagePanel({ onClose: () => { this.currentPage = ''; } })
      } else if (this.currentPage === 'downloads') {
        DownloadsPanel({ onClose: () => { this.currentPage = ''; } })
      } else if (this.currentPage === 'notifications') {
        NotificationsPanel({ onClose: () => { this.currentPage = ''; } })
      } else if (this.currentPage === 'chatSettings') {
        ChatSettingsPanel({ onClose: () => { this.currentPage = ''; } })
      } else if (this.currentPage === 'about') {
        AboutPanel({ onClose: () => { this.currentPage = ''; } })
      } else if (this.currentPage === 'stickerManager') {
        StickerManagerPanel({ onClose: () => { this.currentPage = ''; } })
      } else if (this.currentPage === 'wallpaper') {
        WallpaperPanel({ onClose: () => { this.currentPage = ''; } })
      } else if (this.currentPage === 'language') {
        LanguageSelectPanel({ onClose: () => { this.currentPage = ''; } })
      } else if (this.currentPage === 'devices') {
        DevicesPanel({ onClose: () => { this.currentPage = ''; } })
      } else if (this.currentPage === 'privacy') {
        PrivacyPanel({
          onClose: () => { this.currentPage = ''; },
          // 删除账号成功收尾后关闭整个设置抽屉 (数据已重置, 与 onSwitched 同语义)
          onCloseSettings: () => { this.onClose(); }
        })
      } else if (this.currentPage === 'passcode') {
        PasscodePanel({ onClose: () => { this.currentPage = ''; } })
      } else if (this.currentPage === 'advanced') {
        AdvancedPanel({ onClose: () => { this.currentPage = ''; } })
      } else if (this.currentPage === 'lastCrashed') {
        LastCrashedPanel({
          // 清除记录后同步刷新行状态 (记录清空 → 行隐藏)
          onClose: () => {
            this.currentPage = '';
            this.lastCrashTs = CrashRecorder.getInstance().getLastCrash()?.ts ?? 0;
          }
        })
      } else if (this.currentPage === 'premium') {
        PremiumPanel({ onClose: () => { this.currentPage = ''; } })
      } else if (this.currentPage === 'business') {
        BusinessPanel({ onClose: () => { this.currentPage = ''; } })
      }
    }
    .width('100%')
    .height('100%')
  }

  /** 形态判定 (契约 §2.1.A): 手机 → detents 底部弹; 平板/2in1 → SheetType.CENTER 居中固定宽
   *  (deviceInfo 读取防御回退手机形态, 惯例同 ProxySettingsPanel.sheetOptions:605) */
  private isPhone(): boolean {
    try {
      return deviceInfo.deviceType === 'phone';
    } catch (e) {
      // 读取失败 (异常环境): 回退手机形态 (detents 底部弹, 全形态可用)
      return true;
    }
  }

  /** 子页 Sheet 形态 (契约 §2.1.A): 手机 detents 全屏 (子面板为整页); 平板/2in1 CENTER
   *  居中固定宽 420vp + '85%' 高 (内容区自带 Scroll, 同 ProxySettingsPanel.sheetOptions
   *  惯例); showClose/dragBar true; onDisappear 复位 currentPage (契约 §3 #10) */
  private subPageSheetOptions(): SheetOptions {
    if (this.isPhone()) {
      return {
        detents: [SheetSize.LARGE],
        showClose: true,
        dragBar: true,
        onDisappear: () => { this.currentPage = ''; }
      };
    }
    return {
      preferType: SheetType.CENTER,
      width: 420,
      height: '85%',
      showClose: true,
      dragBar: true,
      onDisappear: () => { this.currentPage = ''; }
    };
  }

  build() {
    Stack() {
    Column() {
      // 顶栏
      Row() {
        Text($r('app.string.settings_title'))
          .fontSize(18)
          .fontWeight(FontWeight.Medium)
          .layoutWeight(1)
        Text('✕')
          .fontSize(18)
          .fontColor($r('app.color.pc_text_secondary'))
          .onClick(() => { this.onClose(); })
          .accessibilityText(this.rs('a11y_close', '关闭'))
      }
      .width('100%')
      .height(52)
      .padding({ left: 16, right: 16 })

      // 设置搜索框 (PC_44: 按标题/描述过滤设置行; 空输入显示完整分组列表)
      TextInput({ placeholder: this.rs('search_settings_ph', '搜索设置'), text: this.searchText })
        .height(40)
        .fontSize(14)
        .borderRadius(8)
        .backgroundColor($r('app.color.pc_bg'))
        .margin({ left: 16, right: 16, bottom: 8 })
        .onChange((v: string) => {
          this.searchText = v;
          // 过滤视图行集合与完整列表不同, 切换时清除悬停残留
          this.hoveredId = '';
        })

      Scroll() {
        Column() {
          if (this.searchText.trim().length > 0) {
            // ===== 搜索态 (PC_44): 仅渲染匹配设置行 =====
            if (this.filteredRows().length === 0) {
              // 无结果提示
              Column() {
                Text(this.rs('no_settings_found', '未找到相关设置'))
                  .fontSize(14)
                  .fontColor($r('app.color.pc_text_hint'))
              }
              .width('100%')
              .padding({ top: 64 })
            } else {
              ForEach(this.filteredRows(), (row: SettingRowDef) => {
                this.SettingRow(row)
              }, (row: SettingRowDef) => row.id)
            }
          } else {
            // ===== 账号区 =====
            AccountHeaderRow({
              onHeaderClick: () => { this.currentPage = 'accountSwitch'; }
            })
            // 账号区行 (premium 星标入口 + 编辑资料直达; 行定义见 settingRows 单一数据源,
            // 渲染经 SettingRowItem 分发 — R27-FIX-Q1 消除双布局重复定义)
            ForEach(this.sectionRows('account'), (row: SettingRowDef) => {
              this.SettingRowItem(row)
            }, (row: SettingRowDef) => row.id)

            Divider().color($r('app.color.pc_divider'))

            // ===== 设置分组 =====
            this.SectionHeader($r('app.string.settings_title'))
            ForEach(this.sectionRows('main'), (row: SettingRowDef) => {
              this.SettingRowItem(row)
            }, (row: SettingRowDef) => row.id)

            Divider().color($r('app.color.pc_divider')).margin({ top: 8 })

            // ===== 代理区 =====
            ProxyQuickEditor()

            // ===== 帮助 =====
            // 帮助组: FAQ 行拉起 telegram.org/faq (tdesktop 帮助语义); "关于"入口收敛为帮助组唯一一处 (带版本号);
            // faq/about 之间保留分隔线, 故按 id 取定义单行渲染
            this.SectionHeader(this.rs('help_section', '帮助'))
            this.SettingRowItem(this.rowById('faq'))
            Divider().color($r('app.color.pc_divider'))
            this.SettingRowItem(this.rowById('about'))

            Divider().color($r('app.color.pc_divider')).margin({ top: 8, bottom: 8 })

            // ===== 退出 =====
            Row() {
              Text(this.rs('clear_local_data', '清除本地数据'))
                .fontSize(14)
                .fontColor($r('app.color.pc_warning'))
            }
            .width('100%')
            .height(48)
            .padding({ left: 20 })
            .onClick(() => { this.doClearData(); })

            Row() {
              Text(this.rs('logout', '退出登录'))
                .fontSize(14)
                .fontColor($r('app.color.pc_red'))
            }
            .width('100%')
            .height(48)
            .padding({ left: 20 })
            .onClick(() => { this.doLogout(); })
          }
        }
        .width('100%')
      }
      .layoutWeight(1)
      .scrollBar(BarState.Auto)
    }
    // 左侧抽屉样式: 全高 + 左对齐 (tdesktop 汉堡菜单抽屉化)
    // R61 (00-VERIFY P2): 大屏抽屉过窄 — maxWidth 420→500 (1280vp 窗口约 39%, 内容列可用宽提升)
    .width('88%')
    .constraintSize({ maxWidth: 500 })
    .height('100%')
    .backgroundColor($r('app.color.pc_header'))
    // R6-8: .align(Start) 在 Stack 子组件不生效 (抽屉水平居中悬浮); 显式左上锚定
    .position({ x: 0, y: 0 })
    .shadow({ radius: 24, color: $r('app.color.pc_shadow') })
    .clip(true)

    }
    .width('100%')
    .height('100%')
    // 子页 Sheet 栈 (契约 §2.1.A「设置子页」/ REFERENCE §3.9): 单一 currentPage 路由不变,
    // 18 个子面板经 bindSheet 承载 (SubPageContent builder) — 系统遮罩点按/下滑/右上 ✕/
    // 返回键均一次即关 (全屏遮罩挡主列表、点两次才能关的现状清零); 关闭复位经 $$ 双向绑定
    // + onDisappear 双保险 (契约 §3 第 10 条: Sheet 关闭必复位 @Local);
    // 平板/2in1 居中固定宽见 subPageSheetOptions (契约 §2.1.A)
    .bindSheet($$this.subPageOpen, this.SubPageContent(), this.subPageSheetOptions())
  }
}
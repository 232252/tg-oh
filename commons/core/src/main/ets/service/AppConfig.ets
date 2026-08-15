// 全局状态管理 - 对应源码 SharedConfig.java + UserConfig.java
import { preferences } from '@kit.ArkData'; // KV 偏好存储: getPreferences 取实例, putSync/getSync 同步读写内存, flush 显式落盘 (js-apis-data-preferences.md)
import { asset } from '@kit.AssetStoreKit'; // 本地口令哈希安全存储 (27-2): AES256-GCM 密文存 TEE
import { common } from '@kit.AbilityKit'; // UIAbilityContext: 偏好实例归属 (getPreferences(context, name) 同 context 同 name 返回同一实例)
import { cryptoFramework } from '@kit.CryptoArchitectureKit'; // createRandom/generateRandom: 数据库加密密钥安全随机数 (≥32B)
import { util } from '@kit.ArkTS'; // TextEncoder/TextDecoder/Base64Helper: 资产字节编解码与 base64 持久化
import { Logger } from '../system/Logger';

/** AssetStoreKit 抛错形状 (仅取 code 判定; 完整错误码见 js-apis-asset.md ErrorCode) */
const L: Logger = Logger.module('AppConfig');
interface AssetStoreErr {
  code: number;
}

export class AppConfig {
  private static instance: AppConfig;
  private store: preferences.Preferences | null = null;
  /** save 并发合并状态: 当前落盘任务 + 待重跑标记 (防 fire-and-forget 调用交错覆盖) */
  private saveInFlight: Promise<void> | null = null;
  private saveQueued: boolean = false;
  /** 上次落盘快照 (键→值): doSaveInner 只写与快照不同的脏 key, 避免全量 50+ put */
  private savedSnapshot: Map<string, preferences.ValueType> = new Map<string, preferences.ValueType>();
  /** addRecentEmoji 防抖写定时器 (500ms 窗口) */
  private saveTimer: number = -1;

  // 用户状态 (currentUserId 供 AccountManager 多账号登录流消费;
  // 其余旧登录流字段 isLoggedIn/currentUserFirstName~Bio/currentUserPhotoUrl/
  // currentDcId/connectionState/sessionAuthKey* 已于 R34 FIX-O5 清除 —
  // 全仓零消费确认 (R33-L4), 登录态/连接态判定走 TDLib authState 与 TDLibClient)
  currentUserId: number = 0;

  // 设置 (默认浅色模式: 白底黑字简洁风; 'auto' 时跟随系统)
  darkMode: boolean = false;
  /** 外观模式 'auto'=跟随系统 | 'light' | 'dark' (darkMode 为实际生效值, auto 时随系统)
   *  默认 'light': 白底黑字简洁风优先; 用户可在设置切换 auto/dark */
  themeMode: string = 'light';
  /** 减少动画 (ui-design-spec §14.7 动画速度/减少动画; 设置页「减少动画」开关, R52 X22)。
   *  动画时长降级链的用户开关: 本端先行消费 SettingsPanel 行动画/子面板过渡,
   *  全仓动画时长体系 (data-flow-pipeline 16.5) 后续轮统一接入 */
  reduceMotion: boolean = false;
  // 自动下载策略 (数据和存储设置页)
  autoDownloadPhoto: boolean = true;
  /** 14-3 删除弹窗「记住我的选择」: true=上次选择「仅本端」, false=上次选择「撤回」
   *  (PC rememberedDeleteMessageOnlyForYou 同语义, delete_messages_box.cpp; 默认撤回) */
  deleteRevokeRememberedOnlyForYou: boolean = false;
  autoDownloadVideo: boolean = true;
  autoDownloadFile: boolean = false;
  autoDownloadWifiOnly: boolean = false;
  /** 自动下载大小阈值 (MB; 0=不限制; History.autoDownloadMedia 消费, FIX-07-4)。
   *  默认对齐 PC 语义 (R11 任务 spec): 照片不限制 / 视频 10MB / 文件 1MB。
   *  注: tdesktop 源默认 (data_auto_download.cpp kDefaultMaxSize) 为 8MB (photo/voice/file,
   *  频道 file=0=禁用); 本端 0=不限制 与 tdesktop 0=禁用 语义不同 —— 本端已有 autoDownload*
   *  布尔总开关承担禁用语义, 故 0 作"不限制"安全 (决策记录 report-R11-fix-07-4)。 */
  autoDownloadPhotoMaxMB: number = 0;
  autoDownloadVideoMaxMB: number = 10;
  autoDownloadFileMaxMB: number = 1;
  /** 自动下载按会话类型总开关 (私聊/群/频道; 与媒体类型三项开关共同生效, 下载消费方当前读媒体类型三项) */
  autoDownloadPrivate: boolean = true;
  autoDownloadGroup: boolean = true;
  autoDownloadChannel: boolean = true;
  /** 自动播放视频开关 (M9: 普通视频进入视野时静音自动播放; GIF 不受此开关影响始终自动播放) */
  autoPlayVideo: boolean = true;
  /** 保持媒体时长 (天, 0=永久; 设置预留, 清理动作由 TDLib optimizeStorage 路径执行) */
  keepMediaDays: number = 0;
  enterToSend: boolean = true;
  fontSize: number = 16;
  /** 聊天背景风格索引 (0=默认蓝灰 1=深绿 2=浅紫; HistoryPanel 消费) */
  chatBgIndex: number = 0;
  /** 壁纸名称 (bgIndex=-1 时使用云端壁纸) */
  wallpaperName: string = '';
  /** 壁纸类型 (backgroundTypeFill/Wallpaper/Pattern) */
  wallpaperType: string = '';
  /** 壁纸填充主色 */
  wallpaperPrimaryColor: number = 0;
  /** 壁纸填充副色 (0=纯色) */
  wallpaperSecondaryColor: number = 0;
  /** 渐变旋转角度 */
  wallpaperRotationAngle: number = 0;
  /** 图片壁纸本地路径 */
  wallpaperDocumentPath: string = '';
  /** 应用是否在前台 (EntryAbility onForeground/onBackground 维护; 来电前台直开覆盖层) */
  isForeground: boolean = true;
  notificationsEnabled: boolean = true;
  /** 振动反馈开关 (发送/接收消息/长按等场景的触觉反馈) */
  vibrateEnabled: boolean = true;
  /** 通知声音开关 (false=静默通知; 当前通知声音走系统 slot 默认, 由 Notifier 后续消费) */
  notifSoundEnabled: boolean = true;
  /** 事件通知开关 (加群/入群等系统事件提醒; 事件通知链路后续接入) */
  notifEventsEnabled: boolean = true;
  /** 来电通知开关 (后台语音/视频来电系统通知; 由 CallController/Notifier 消费) */
  notifCallsEnabled: boolean = true;
  /** 桌面未读角标开关 (false 时关闭系统角标, Notifier.setBadge 应用) */
  notifBadgeEnabled: boolean = true;
  /** 归档未读角标含静音口径 (48-5, PC _includeMutedCounterFolders 等价:
   *  true=归档条未读角标计入静音会话 (PC 默认口径, 维持现状);
   *  false=仅非静音会话计入。消费方: DialogsScreen.countArchivedUnread,
   *  设置入口: NotificationsPanel "归档角标含静音" 开关) */
  includeMutedCounterFolders: boolean = true;
  /** 例外 — 分域常开 (私聊/群组/频道, 本地覆盖标记) */
  notifExceptionPrivate: boolean = true;
  notifExceptionGroup: boolean = true;
  notifExceptionChannel: boolean = true;
  /** 本地密码锁口令哈希 (PBKDF2 加盐; 空串=未设置)。
   *  27-2 迁移: 持久化走 AssetStoreKit (passcodeHashStored 镜像), 不再落 preferences
   *  (明文文件可离线爆破); 本字段仅作运行时内存镜像, 读写入口见 setPasscodeHash/
   *  clearPasscodeHash/loadPasscodeFromAsset */
  passcodeHash: string = '';
  /** 自动锁定时长 (分钟, 0=不自动锁) */
  autoLockMinutes: number = 5;
  /** 生物识别解锁开关 (41-P3-2: PC passcode/biometrics、安卓 useFingerprintLock 对标;
   *  false=锁屏不显示指纹/面容入口, 仅密码解锁; 默认 true 兼容存量用户) */
  useBioUnlock: boolean = true;
  /** PIN 连续错误次数 (≥5 触发指数退避锁定: 30s→60s→120s… 上限 300s, 防暴力尝试) */
  pinWrongAttempts: number = 0;
  /** PIN 锁定截止时间戳 (秒, 0=未锁定) */
  pinLockUntil: number = 0;
  /** R29 41-11: 系统锁屏即锁应用标记 (安卓 appLocked 语义)。
   *  内存字段不持久化: SCREEN_OFF 订阅 (EntryAbility) / 手动锁 (MainWindow lockCb) 置位,
   *  解锁 (MainWindow onUnlock) 或关闭密码后清零; Notifier 发布时消费 (41-8 锁态通知内容隐藏)。 */
  appLocked: boolean = false;
  /** R30 FIX-W6: 调试能力门控 (调试码 + TDLib 详细日志)。
   *  发布版置 false (与 apiId/apiHash 发布前赋值同纪律, H12)。true 时:
   *  DebugCodes 三调试码 (debugmode/crashplease/unpacklog) 可用 + TDLib 日志默认级别 4
   *  (DEBUG, 含请求序列化内容 — 见 Td.cpp:288 VLOG(td_requests) to_string(function),
   *  消息文本可入日志); false 时: 调试码一律拒绝执行 (dbg_disabled 提示) +
   *  TDLib 日志级别 1 (仅错误, 无消息内容)。运行时字段, 不持久化。 */
  debugEnabled: boolean = true;
  /** TDLib 本地数据库加密密钥 (base64, 首次启动生成; tl setTdlibParameters.database_encryption_key)。
   *  R52 F025: 持久化走 AssetStoreKit, 不再落 preferences 明文 (明文与加密库同盘, 离线攻击者
   *  可一并取走, 加密形同虚设); 本字段仅作运行时内存镜像, 读写入口见 loadDbKeyFromAsset */
  dbEncryptionKey: string = '';
  /** 最近一次退后台时间戳 (秒, 运行时字段不持久化; 自动锁判断) */
  lastBackgroundAt: number = 0;
  language: string = 'zh-hans';   // 界面语言 (语言选择页持久化, 重启后生效)
  /** 最近搜索记录 (顶栏搜索历史, 最多 10 条) */
  searchHistory: string[] = [];
  /** 最近使用的 emoji (Emoji 面板首 Tab, 最多 30 条) */
  recentEmojis: string[] = [];
  /** 双击消息快捷动作 (15-2, PC core_settings chatQuickAction 三选:
   *  'reply'=回复 (默认) | 'react'=切换收藏反应 | 'none'=无动作; MessageRow 双击手势消费) */
  doubleClickAction: string = 'reply';
  /** 快捷反应收藏 (15-2/15-5: 双击 React 模式与反应选择器收藏位首选;
   *  默认规范心形码点 REACTION_HEART — 服务器按可用反应集合字符串匹配, 不带 VS16) */
  favoriteReaction: string = '❤';

  // 代理配置 (登录前可设置, 用于连接 Telegram 服务器)
  // 注 (R41 A14 评估): proxySecret/proxyPassword 维持 preferences 明文, 不迁 AssetStoreKit —
  //   低敏: 用户自配代理凭据, MTProto secret 本就随 tg://proxy 链接公开分享 (无保密价值);
  //   且 proxy_list_v2 列表 (含每项 password/secret) 亦整体明文, 单字段迁移无法覆盖暴露面;
  //   资产库仅保留 passcodeHash (可离线爆破且保护本端隐私)。评估表见 report-R41-a14.md
  proxyEnabled: boolean = false;
  proxyHost: string = '';
  proxyPort: number = 1080;
  proxyType: string = 'SOCKS5';   // 'SOCKS5' | 'MTProto' | 'HTTP'
  proxySecret: string = '';        // MTProto 专用 secret
  proxyUsername: string = '';
  proxyPassword: string = '';

  // ==================== 本地锁口令哈希安全存储 (27-2) ====================
  // passcodeHash 原明文存 preferences (可离线爆破, survey feature-27 §5.4 遗留),
  // 现迁移 AssetStoreKit (@kit.AssetStoreKit, API 11+ 满足 compileSdk 26 / compatible 22 基线):
  //   - 容量: PBKDF2 哈希 ~75B << 1KB SECRET 上限; 口令锁为全局设置, 单条资产即可
  //   - 访问控制: ACCESSIBILITY=DEVICE_FIRST_UNLOCKED (未设锁屏密码等价开机后可访问,
  //     与"无系统锁仍可用应用锁"语义一致) + AUTH_TYPE=NONE (认证由 PinCrypto 自校验)
  //   - 卸载策略: 不设 IS_PERSISTENT (默认 false) → 卸载清除 → 与 PC 端
  //     "重新安装后本地锁失效" 对齐 (设 true 需 STORE_PERSISTENT_DATA 权限, 弃用)
  //   - 失败策略: 开启/修改/关闭时资产写入失败即抛 → 调用方回滚+提示, 防"假开启";
  //     启动迁移失败 (资产服务不可用) 保留 preferences 旧值仅告警, 下次启动重试
  private static readonly PASSCODE_ALIAS: string = 'tgoh_passcode_hash';
  /** 资产库中已持久化的口令哈希镜像 (对齐 savedSnapshot 脏写机制, 仅变化时写资产) */
  private passcodeHashStored: string = '';
  /** 数据库加密密钥资产别名 (对齐 PASSCODE_ALIAS 策略: DEVICE_FIRST_UNLOCKED + AUTH_TYPE=NONE) */
  private static readonly DB_KEY_ALIAS: string = 'tgoh_db_enc_key';

  static getInstance(): AppConfig {
    if (!AppConfig.instance) {
      AppConfig.instance = new AppConfig();
    }
    return AppConfig.instance;
  }

  async init(context: common.UIAbilityContext): Promise<void> {
    // 官方语义 (@kit.ArkData preferences): getPreferences(context, name) 获取偏好实例 (内存缓存 + 异步落盘);
    // 同 name 同 context 返回同一实例; 写操作需显式 flush 才持久化 (js-apis-data-preferences.md)
    this.store = await preferences.getPreferences(context, 'telegram_config');
    await this.load();
    // R52 F025: 数据库加密密钥优先读资产库 (含 preferences 旧值迁移/明文残留清理)。
    // 必须在 TDLib setup (setTdlibParameters) 前完成 — 密钥与既有加密库绑定,
    // 空值/变更会令 TDLib 无法打开已加密库
    await this.loadDbKeyFromAsset();
    // 27-2: 口令哈希优先读资产库 (含 preferences 旧值迁移/明文残留清理)。
    // 必须在 loadContent 前完成 — 冷启动锁判定 (MainWindow passcodeHash 非空即锁) 依赖此值
    await this.loadPasscodeFromAsset();
  }

  private async load(): Promise<void> {
    if (!this.store) return;
    // getAll 一次取回替代 30+ 串行 get 往返 (启动优化)
    //     getAll 返回 Object, 转 Record 才能索引访问 (arkts-no-props-by-index)
    const all = (await this.store.getAll()) as Record<string, Object>;
    this.currentUserId = (all['currentUserId'] ?? 0) as number;
    // R34 FIX-O5: 旧登录流键 (isLoggedIn/firstName/lastName/phone/username/bio/dcId/
    // sessionAuthKey/sessionAuthKeyId/sessionServerSalt) 已停止读写 — 存量遗留值无消费方,
    // 无害驻留 (卸载即清), 不引入清理逻辑 (零消费确认, 最小改动)
    this.darkMode = (all['darkMode'] ?? false) as boolean;
    this.themeMode = (all['themeMode'] ?? 'light') as string;
    this.reduceMotion = (all['reduceMotion'] ?? false) as boolean;
    // 14-3: 删除弹窗「记住我的选择」持久化 (默认撤回; PC rememberedDeleteMessageOnlyForYou 同语义)
    this.deleteRevokeRememberedOnlyForYou = (all['deleteRevokeRememberedOnlyForYou'] ?? false) as boolean;
    // 首次升级到白底黑字版本, 强制浅色主题一次 (覆盖旧版 darkMode=true/auto 持久化)
    //   后续用户在设置里的主动选择 (light/dark/auto) 会被尊重, 不再覆盖
    if (all['themePrefV2'] === undefined) {
      this.themeMode = 'light';
      this.darkMode = false;
      await this.store.put('themePrefV2', true);
      await this.store.flush(); // 迁移标记立即落盘, 避免进程被杀后下次启动重复强制浅色
    }
    this.autoDownloadPhoto = (all['autoDownloadPhoto'] ?? true) as boolean;
    this.autoDownloadVideo = (all['autoDownloadVideo'] ?? true) as boolean;
    this.autoDownloadFile = (all['autoDownloadFile'] ?? false) as boolean;
    this.autoDownloadWifiOnly = (all['autoDownloadWifiOnly'] ?? false) as boolean;
    this.autoDownloadPrivate = (all['autoDownloadPrivate'] ?? true) as boolean;
    this.autoDownloadGroup = (all['autoDownloadGroup'] ?? true) as boolean;
    this.autoDownloadChannel = (all['autoDownloadChannel'] ?? true) as boolean;
    this.autoDownloadPhotoMaxMB = (all['autoDownloadPhotoMaxMB'] ?? 0) as number;
    this.autoDownloadVideoMaxMB = (all['autoDownloadVideoMaxMB'] ?? 10) as number;
    this.autoDownloadFileMaxMB = (all['autoDownloadFileMaxMB'] ?? 1) as number;
    this.autoPlayVideo = (all['autoPlayVideo'] ?? true) as boolean;
    this.keepMediaDays = (all['keepMediaDays'] ?? 0) as number;
    this.enterToSend = (all['enterToSend'] ?? true) as boolean;
    this.vibrateEnabled = (all['vibrateEnabled'] ?? true) as boolean;
    this.notificationsEnabled = (all['notificationsEnabled'] ?? true) as boolean;
    // 通知扩展选项与例外 (缺省 true, 兼容存量用户无字段数据)
    this.notifSoundEnabled = (all['notifSoundEnabled'] ?? true) as boolean;
    this.notifEventsEnabled = (all['notifEventsEnabled'] ?? true) as boolean;
    this.notifCallsEnabled = (all['notifCallsEnabled'] ?? true) as boolean;
    this.notifBadgeEnabled = (all['notifBadgeEnabled'] ?? true) as boolean;
    // 48-5: 归档角标含静音口径 (PC _includeMutedCounterFolders 等价, 缺省 true 兼容存量用户)
    this.includeMutedCounterFolders = (all['includeMutedCounterFolders'] ?? true) as boolean;
    this.notifExceptionPrivate = (all['notifExceptionPrivate'] ?? true) as boolean;
    this.notifExceptionGroup = (all['notifExceptionGroup'] ?? true) as boolean;
    this.notifExceptionChannel = (all['notifExceptionChannel'] ?? true) as boolean;
    // 旧版明文键 (27-2 迁移源): 资产库无记录时由此值迁移; 迁移成功即删除该键
    this.passcodeHash = (all['passcodeHash'] ?? '') as string;
    this.autoLockMinutes = (all['autoLockMinutes'] ?? 5) as number;
    this.useBioUnlock = (all['useBioUnlock'] ?? true) as boolean;
    this.pinWrongAttempts = (all['pinWrongAttempts'] ?? 0) as number;
    this.pinLockUntil = (all['pinLockUntil'] ?? 0) as number;
    this.fontSize = (all['fontSize'] ?? 16) as number;
    this.chatBgIndex = (all['chatBgIndex'] ?? 0) as number;
    this.wallpaperName = (all['wallpaperName'] ?? '') as string;
    this.wallpaperType = (all['wallpaperType'] ?? '') as string;
    this.wallpaperPrimaryColor = (all['wallpaperPrimaryColor'] ?? 0) as number;
    this.wallpaperSecondaryColor = (all['wallpaperSecondaryColor'] ?? 0) as number;
    this.wallpaperRotationAngle = (all['wallpaperRotationAngle'] ?? 0) as number;
    this.wallpaperDocumentPath = (all['wallpaperDocumentPath'] ?? '') as string;
    this.language = (all['language'] ?? 'zh-hans') as string;
    const hist = (all['searchHistory'] ?? '') as string;
    this.searchHistory = this.parseStringArray(hist);
    const recent = (all['recentEmojis'] ?? '') as string;
    this.recentEmojis = this.parseStringArray(recent);
    this.doubleClickAction = (all['doubleClickAction'] ?? 'reply') as string;
    // 收藏反应空值/损坏回退默认心形 — 收藏位不可悬空 (双击 React 与选择器收藏位依赖)
    this.favoriteReaction = ((all['favoriteReaction'] ?? '❤') as string) || '❤';
    this.proxyEnabled = (all['proxyEnabled'] ?? false) as boolean;
    this.proxyHost = (all['proxyHost'] ?? '') as string;
    this.proxyPort = (all['proxyPort'] ?? 1080) as number;
    this.proxyType = (all['proxyType'] ?? 'SOCKS5') as string;
    this.proxySecret = (all['proxySecret'] ?? '') as string;
    this.proxyUsername = (all['proxyUsername'] ?? '') as string;
    this.proxyPassword = (all['proxyPassword'] ?? '') as string;
    // 旧版明文键 (R52 F025 资产库迁移源): 资产库无记录时由此值原样迁移 — 密钥与既有
    // TDLib 加密库绑定, 不可重新生成 (否则库无法打开); 生成/持久化见 loadDbKeyFromAsset
    this.dbEncryptionKey = (all['dbEncryptionKey'] ?? '') as string;
  }

  /** 解析持久化的字符串数组; 数据损坏时回退空数组 (偏好损坏不应阻断启动) */
  private parseStringArray(raw: string): string[] {
    if (raw.length === 0) return [];
    try {
      return JSON.parse(raw) as string[];
    } catch (_e) {
      return [];
    }
  }

  async save(): Promise<void> {
    if (!this.store) return;
    // 并发合并: save 进行中再请求时只置脏标记, 当前轮完成后基于最新状态重跑一次,
    //   避免两个 save 按 put 粒度交错, 旧快照覆盖新值 (addRecentEmoji 等 fire-and-forget 调用)
    const inFlight = this.saveInFlight;
    if (inFlight) {
      this.saveQueued = true;
      await inFlight;
      if (this.saveQueued) {
        this.saveQueued = false;
        await this.save();
      }
      return;
    }
    const run = this.doSave();
    this.saveInFlight = run;
    try {
      await run;
    } finally {
      this.saveInFlight = null;
    }
  }

  /** 实际落盘; 异常内部兜底 (偏好写入失败不中断设置流程, 仅留日志) */
  private async doSave(): Promise<void> {
    if (!this.store) return;
    try {
      await this.doSaveInner();
    } catch (e) {
      L.warn('AppConfig save 失败: %{public}s', JSON.stringify(e));
    }
  }

  /** 仅当值与上次快照不同才写 (脏 key): putSync 只更新内存, 由 doSaveInner 末尾统一 flush */
  private putIfChanged(key: string, value: preferences.ValueType): void {
    if (!this.store) return;
    if (this.savedSnapshot.get(key) !== value) {
      this.store.putSync(key, value);
      this.savedSnapshot.set(key, value);
    }
  }

  /** 逐 key 落盘 (save 主体): 与上次快照比对仅写脏 key (首次 save 快照为空, 全量写);
   *  putSync 连续写内存 + 单次 flush, 替代全量 50+ 次异步 put 往返 */
  private async doSaveInner(): Promise<void> {
    if (!this.store) return;
    this.putIfChanged('currentUserId', this.currentUserId);
    this.putIfChanged('darkMode', this.darkMode);
    this.putIfChanged('themeMode', this.themeMode);
    this.putIfChanged('reduceMotion', this.reduceMotion);
    this.putIfChanged('deleteRevokeRememberedOnlyForYou', this.deleteRevokeRememberedOnlyForYou);
    this.putIfChanged('autoDownloadPhoto', this.autoDownloadPhoto);
    this.putIfChanged('autoDownloadVideo', this.autoDownloadVideo);
    this.putIfChanged('autoDownloadFile', this.autoDownloadFile);
    this.putIfChanged('autoDownloadWifiOnly', this.autoDownloadWifiOnly);
    this.putIfChanged('autoDownloadPrivate', this.autoDownloadPrivate);
    this.putIfChanged('autoDownloadGroup', this.autoDownloadGroup);
    this.putIfChanged('autoDownloadChannel', this.autoDownloadChannel);
    this.putIfChanged('autoDownloadPhotoMaxMB', this.autoDownloadPhotoMaxMB);
    this.putIfChanged('autoDownloadVideoMaxMB', this.autoDownloadVideoMaxMB);
    this.putIfChanged('autoDownloadFileMaxMB', this.autoDownloadFileMaxMB);
    this.putIfChanged('autoPlayVideo', this.autoPlayVideo);
    this.putIfChanged('keepMediaDays', this.keepMediaDays);
    this.putIfChanged('enterToSend', this.enterToSend);
    this.putIfChanged('vibrateEnabled', this.vibrateEnabled);
    this.putIfChanged('notificationsEnabled', this.notificationsEnabled);
    this.putIfChanged('notifSoundEnabled', this.notifSoundEnabled);
    this.putIfChanged('notifEventsEnabled', this.notifEventsEnabled);
    this.putIfChanged('notifCallsEnabled', this.notifCallsEnabled);
    this.putIfChanged('notifBadgeEnabled', this.notifBadgeEnabled);
    this.putIfChanged('includeMutedCounterFolders', this.includeMutedCounterFolders);
    this.putIfChanged('notifExceptionPrivate', this.notifExceptionPrivate);
    this.putIfChanged('notifExceptionGroup', this.notifExceptionGroup);
    this.putIfChanged('notifExceptionChannel', this.notifExceptionChannel);
    // 注意: passcodeHash 自 27-2 起不再经 preferences 落盘 (明文可离线爆破),
    // 持久化走 AssetStoreKit — 见 setPasscodeHash/clearPasscodeHash
    this.putIfChanged('autoLockMinutes', this.autoLockMinutes);
    this.putIfChanged('useBioUnlock', this.useBioUnlock);
    this.putIfChanged('pinWrongAttempts', this.pinWrongAttempts);
    this.putIfChanged('pinLockUntil', this.pinLockUntil);
    // 注意: dbEncryptionKey 自 R52 F025 起不再经 preferences 落盘 (明文与加密库同盘,
    // 离线攻击者可一并取走, 加密形同虚设) — 持久化走 AssetStoreKit, 见 loadDbKeyFromAsset
    this.putIfChanged('fontSize', this.fontSize);
    this.putIfChanged('chatBgIndex', this.chatBgIndex);
    this.putIfChanged('wallpaperName', this.wallpaperName);
    this.putIfChanged('wallpaperType', this.wallpaperType);
    this.putIfChanged('wallpaperPrimaryColor', this.wallpaperPrimaryColor);
    this.putIfChanged('wallpaperSecondaryColor', this.wallpaperSecondaryColor);
    this.putIfChanged('wallpaperRotationAngle', this.wallpaperRotationAngle);
    this.putIfChanged('wallpaperDocumentPath', this.wallpaperDocumentPath);
    this.putIfChanged('language', this.language);
    this.putIfChanged('searchHistory', JSON.stringify(this.searchHistory));
    this.putIfChanged('recentEmojis', JSON.stringify(this.recentEmojis));
    this.putIfChanged('doubleClickAction', this.doubleClickAction);
    this.putIfChanged('favoriteReaction', this.favoriteReaction);
    this.putIfChanged('proxyEnabled', this.proxyEnabled);
    this.putIfChanged('proxyHost', this.proxyHost);
    this.putIfChanged('proxyPort', this.proxyPort);
    this.putIfChanged('proxyType', this.proxyType);
    this.putIfChanged('proxySecret', this.proxySecret);
    this.putIfChanged('proxyUsername', this.proxyUsername);
    this.putIfChanged('proxyPassword', this.proxyPassword);
    await this.store.flush();
  }

  // ==================== 口令哈希资产库读写 (27-2) ====================
  // AssetStoreKit 约束 (js-apis-asset.md): SECRET ≤1KB (哈希 ~75B ✓); 单条资产无需分批;
  // 错误码 NOT_FOUND=24000002 (删除不存在的资产视为成功)。

  /** 启动加载: 口令哈希优先读资产库; 资产缺失时迁移 preferences 旧值并清理明文残留 */
  private async loadPasscodeFromAsset(): Promise<void> {
    try {
      const q: asset.AssetMap = new Map<asset.Tag, asset.Value>();
      // 官方语义 (@kit.AssetStoreKit): 资产 Tag 值为字节数组; util.TextEncoder.encodeInto 将字符串编码为 UTF-8 字节
      q.set(asset.Tag.ALIAS, new util.TextEncoder().encodeInto(AppConfig.PASSCODE_ALIAS));
      q.set(asset.Tag.RETURN_TYPE, asset.ReturnType.ALL); // 返回明文 (SECRET) 以恢复哈希
      // @kit.AssetStoreKit: query 按 ALIAS 检索, RETURN_TYPE=ALL 需解密返回明文
      const res: Array<asset.AssetMap> = await asset.query(q);
      if (res.length > 0) {
        const secret: Uint8Array = res[0].get(asset.Tag.SECRET) as Uint8Array;
        if (secret !== undefined && secret !== null && secret.length > 0) {
          // 官方语义: util.TextDecoder.decodeToString 解码资产 SECRET 字节为 UTF-8 字符串 (与 encodeInto 互逆)
          this.passcodeHash = new util.TextDecoder().decodeToString(secret);
          this.passcodeHashStored = this.passcodeHash;
          this.removeLegacyPasscodePref(); // 资产已有 → 清 preferences 明文残留
          return;
        }
      }
    } catch (e) {
      // 资产服务不可用 (如 24000001): 保留 load() 已读旧值 (可用性优先), 下次启动重试迁移
      L.warn('AppConfig 资产库读取失败, 保留 preferences 旧值: %{public}s', JSON.stringify(e));
      return;
    }
    // 资产库无记录 → 迁移 preferences 旧值 (仅存在时写)
    const legacy: string = this.passcodeHash;
    if (legacy.length > 0) {
      try {
        await this.writePasscodeAsset(legacy);
        this.passcodeHashStored = legacy;
        this.removeLegacyPasscodePref();
      } catch (e) {
        L.warn('AppConfig 口令哈希资产迁移失败, 暂留 preferences: %{public}s', JSON.stringify(e));
      }
    }
  }

  /** 14-3: 删除弹窗「记住我的选择」读取 (true=记住「仅本端」; false=「撤回」, 与 PC
   *  rememberedDeleteMessageOnlyForYou 同语义) */
  getDeleteRevokeRememberedOnlyForYou(): boolean {
    return this.deleteRevokeRememberedOnlyForYou;
  }

  /** 14-3: 记录删除弹窗偏好并落盘 (选择与记忆不同时才写, 弹窗每次选择后调用) */
  async setDeleteRevokeRememberedOnlyForYou(v: boolean): Promise<void> {
    this.deleteRevokeRememberedOnlyForYou = v;
    await this.save();
  }

  /** 设置口令哈希: 先写资产库 (成功才更新内存镜像), 再清 preferences 明文残留。
   *  资产写入失败抛异常 → 调用方回滚内存并提示, 防"UI 已开启但重启失效"假开启 */
  async setPasscodeHash(hash: string): Promise<void> {
    if (hash.length === 0) {
      await this.clearPasscodeHash();
      return;
    }
    if (hash === this.passcodeHashStored) {
      this.passcodeHash = hash; // 幂等: 资产已是最新, 仅清可能残留的明文键
      this.removeLegacyPasscodePref();
      return;
    }
    await this.writePasscodeAsset(hash);
    this.passcodeHash = hash;
    this.passcodeHashStored = hash;
    this.removeLegacyPasscodePref();
  }

  /** 关闭口令锁: 删除资产库记录 (不存在视为成功) + 清内存镜像 + 清明文残留。
   *  删除失败抛异常 → 调用方回滚提示 (口令实际仍有效)。
   *  注意: 不依赖 passcodeHashStored 镜像非空才删 — 启动时资产查询失败 (服务暂不可用)
   *  会令镜像为空而资产仍在, 跳过删除将导致「清除后重启口令复活」; NOT_FOUND 已按成功处理 */
  async clearPasscodeHash(): Promise<void> {
    try {
      const q: asset.AssetMap = new Map<asset.Tag, asset.Value>();
      q.set(asset.Tag.ALIAS, new util.TextEncoder().encodeInto(AppConfig.PASSCODE_ALIAS));
      await asset.remove(q);
    } catch (e) {
      const err = e as AssetStoreErr;
      if (err === undefined || err === null || err.code !== asset.ErrorCode.NOT_FOUND) {
        throw e as Error; // 真失败 → 口令仍有效, 调用方回滚 (ArkTS: 仅允许抛 Error; 原对象原样上抛)
      }
      // NOT_FOUND = 资产本就不存在, 视为删除成功
    }
    this.passcodeHash = '';
    this.passcodeHashStored = '';
    this.removeLegacyPasscodePref();
  }

  /** 口令哈希写入资产库 (add+OVERWRITE 覆盖旧值; 失败抛, 由调用方回滚) */
  private async writePasscodeAsset(hash: string): Promise<void> {
    const attr: asset.AssetMap = new Map<asset.Tag, asset.Value>();
    attr.set(asset.Tag.ALIAS, new util.TextEncoder().encodeInto(AppConfig.PASSCODE_ALIAS));
    attr.set(asset.Tag.SECRET, new util.TextEncoder().encodeInto(hash));
    attr.set(asset.Tag.ACCESSIBILITY, asset.Accessibility.DEVICE_FIRST_UNLOCKED);
    attr.set(asset.Tag.AUTH_TYPE, asset.AuthType.NONE);
    attr.set(asset.Tag.SYNC_TYPE, asset.SyncType.NEVER);
    attr.set(asset.Tag.CONFLICT_RESOLUTION, asset.ConflictResolution.OVERWRITE); // 别名已存在时覆盖
    // @kit.AssetStoreKit: 不设 IS_PERSISTENT (默认 false) → 卸载清资产 → PC 语义对齐
    await asset.add(attr);
  }

  /** 清除 preferences 中的口令明文残留 (迁移/写入成功后调用); 失败仅告警 —
   *  残留键仅在资产库无记录时被 load 读取, 不影响安全态 */
  private removeLegacyPasscodePref(): void {
    if (!this.store) return;
    try {
      this.store.deleteSync('passcodeHash'); // 同步删内存键, flush 落盘
      this.store.flush().catch(() => {});
    } catch (e) {
      L.warn('AppConfig 清除口令明文残留失败: %{public}s', JSON.stringify(e));
    }
  }

  // ==================== 数据库加密密钥资产库读写 (R52 F025) ====================
  // 密钥原明文落 preferences (与加密库同盘, 离线攻击者可一并取走 — 44-harmony-capability P1),
  // 现对齐 passcodeHash 范式迁 AssetStoreKit (AES256-GCM 密文存 TEE):
  //   - 启动优先读资产; 资产缺失时迁移 preferences 旧值 — 密钥与既有 TDLib 加密库绑定,
  //     必须原样迁移不可重新生成 (生成会令库无法打开, 本地数据视为丢失)
  //   - 访问控制/卸载策略与口令哈希一致: DEVICE_FIRST_UNLOCKED + AUTH_TYPE=NONE,
  //     不设 IS_PERSISTENT → 卸载清资产 → 与 TDLib 库同生命周期
  //   - 资产服务不可用 (如 24000001): 保留 preferences 旧值仅告警, 下次启动重试

  /** 启动加载数据库加密密钥: 资产库优先 → preferences 旧值迁移 → 首次生成 (写资产库)。
   *  在 load() 之后调用 (迁移源依赖 load 读出的 preferences 旧值) */
  private async loadDbKeyFromAsset(): Promise<void> {
    try {
      const q: asset.AssetMap = new Map<asset.Tag, asset.Value>();
      // 官方语义 (@kit.AssetStoreKit): 资产 Tag 值为字节数组; util.TextEncoder.encodeInto 将字符串编码为 UTF-8 字节
      q.set(asset.Tag.ALIAS, new util.TextEncoder().encodeInto(AppConfig.DB_KEY_ALIAS));
      q.set(asset.Tag.RETURN_TYPE, asset.ReturnType.ALL); // 返回明文 (SECRET) 以恢复密钥
      // @kit.AssetStoreKit: query 按 ALIAS 检索, RETURN_TYPE=ALL 需解密返回明文
      const res: Array<asset.AssetMap> = await asset.query(q);
      if (res.length > 0) {
        const secret: Uint8Array = res[0].get(asset.Tag.SECRET) as Uint8Array;
        if (secret !== undefined && secret !== null && secret.length > 0) {
          // 官方语义: util.TextDecoder.decodeToString 解码资产 SECRET 字节为 UTF-8 字符串 (与 encodeInto 互逆)
          this.dbEncryptionKey = new util.TextDecoder().decodeToString(secret);
          this.removeLegacyDbKeyPref(); // 资产已有 → 清 preferences 明文残留
          return;
        }
      }
    } catch (e) {
      // 资产服务不可用: 保留 preferences 旧值 (密钥与已加密库绑定, 丢即库不可开),
      // 仅告警, 下次启动重试迁移 — 与 passcodeHash 迁移同策略
      L.warn('AppConfig 数据库加密密钥资产读取失败, 保留 preferences 值: %{public}s', JSON.stringify(e));
      return;
    }
    // 资产库无记录 → 迁移 preferences 旧值 (密钥与既有库绑定, 必须原样迁移)
    const legacy: string = this.dbEncryptionKey;
    if (legacy.length > 0) {
      try {
        await this.writeDbKeyAsset(legacy);
        this.removeLegacyDbKeyPref();
      } catch (e) {
        L.warn('AppConfig 数据库加密密钥资产迁移失败, 暂留 preferences: %{public}s', JSON.stringify(e));
      }
      return;
    }
    // 首次启动: 无任何密钥 → 生成新密钥写资产库 (TDLib 将以该密钥新建加密库)
    try {
      // 官方语义 (@kit.CryptoArchitectureKit): createRandom 创建随机源; generateRandom(32) 生成 32 字节
      // 安全随机数 (密钥材料, 官方建议 ≥32B); util.Base64Helper.encodeToStringSync 编码 base64
      const rand = cryptoFramework.createRandom();
      const blob = await rand.generateRandom(32);
      const key = new util.Base64Helper().encodeToStringSync(blob.data);
      await this.writeDbKeyAsset(key);
      this.dbEncryptionKey = key;
    } catch (e) {
      // 生成/写入失败保持空 (数据库不加密, 可用性优先), 留日志供故障排查
      L.warn('AppConfig 数据库加密密钥生成/写入失败, 数据库降级不加密: %{public}s', JSON.stringify(e));
    }
  }

  /** 数据库加密密钥写入资产库 (add+OVERWRITE 覆盖旧值; 失败抛, 由调用方降级) */
  private async writeDbKeyAsset(key: string): Promise<void> {
    const attr: asset.AssetMap = new Map<asset.Tag, asset.Value>();
    attr.set(asset.Tag.ALIAS, new util.TextEncoder().encodeInto(AppConfig.DB_KEY_ALIAS));
    attr.set(asset.Tag.SECRET, new util.TextEncoder().encodeInto(key));
    attr.set(asset.Tag.ACCESSIBILITY, asset.Accessibility.DEVICE_FIRST_UNLOCKED);
    attr.set(asset.Tag.AUTH_TYPE, asset.AuthType.NONE);
    attr.set(asset.Tag.SYNC_TYPE, asset.SyncType.NEVER);
    attr.set(asset.Tag.CONFLICT_RESOLUTION, asset.ConflictResolution.OVERWRITE); // 别名已存在时覆盖
    // @kit.AssetStoreKit: 不设 IS_PERSISTENT (默认 false) → 卸载清资产 → 与 TDLib 库同生命周期
    await asset.add(attr);
  }

  /** 清除 preferences 中的数据库加密密钥明文残留 (迁移成功后调用); 失败仅告警 —
   *  残留键仅在资产库无记录时被 loadDbKeyFromAsset 读取, 不影响安全态 */
  private removeLegacyDbKeyPref(): void {
    if (!this.store) return;
    try {
      this.store.deleteSync('dbEncryptionKey'); // 同步删内存键, flush 落盘
      this.store.flush().catch(() => {});
    } catch (e) {
      L.warn('AppConfig 清除数据库加密密钥明文残留失败: %{public}s', JSON.stringify(e));
    }
  }

  /** 通用键值存储 (供各页面存储轻量配置) */
  setPreference(key: string, value: string): void {
    if (!this.store) return;
    // put 完成后再 flush, 失败静默 (轻量偏好写入失败不应抛给 UI / 产生 unhandled rejection)
    this.store.put(key, value).then((): void => {
      this.store?.flush().catch(() => {});
    }).catch(() => {});
  }

  getPreference(key: string, defaultValue: string): string {
    if (this.store) {
      try {
        // 官方语义: getSync 同步读内存缓存 (js-apis-data-preferences.md — putSync 后未 flush 也可读);
        // 键不存在返回 defaultValue; getSync 返回 ValueType, 本通道约定只存 string, 断言收敛返回类型
        return this.store.getSync(key, defaultValue) as string;
      } catch (_e) {
        return defaultValue;
      }
    }
    return defaultValue;
  }

  /** 待发送队列持久化通道 (PendingOutbox 使用; 走独立 key 不入 save 快照,
   *  putSync 同步写内存保证同 key 写序, flush 异步落盘失败静默 —— 队列内存可重建) */
  getOutboxQueue(): string {
    if (!this.store) return '';
    try {
      return this.store.getSync('outboxQueue', '') as string;
    } catch (_e) {
      return '';
    }
  }

  setOutboxQueue(json: string): void {
    if (!this.store) return;
    this.store.putSync('outboxQueue', json);
    this.store.flush().catch(() => {});
  }

  /** 记录最近使用 emoji: 前插去重, 上限 30 条 */
  addRecentEmoji(e: string): void {
    const list = this.recentEmojis.filter((x: string): boolean => x !== e);
    list.unshift(e);
    this.recentEmojis = list.slice(0, 30);
    // 防抖写: 表情面板连点合并为一次落盘 (500ms 窗口), 配合 save() 并发合并防写放大
    if (this.saveTimer >= 0) {
      clearTimeout(this.saveTimer);
    }
    this.saveTimer = setTimeout((): void => {
      this.saveTimer = -1;
      this.save().catch(() => {});
    }, 500);
  }

  /** 设置当前账号用户 id (R48 B05-01 修复写入点):
   *  登录 Ready 链 (Session.loadMe 成功: 启动恢复/首次登录/新账号登录) 与切号刷新写 me.id,
   *  切号/登出过渡期 (Session.resetMe) 清 0 — 多账号草稿本地兜底 key/展示缓存 key/
   *  收藏夹标题本地化消费方按账号隔离 (此前全仓无写入点恒 0 → 串号)。持久化失败静默 */
  setCurrentUserId(id: number): void {
    this.currentUserId = id;
    this.save().catch(() => {});
  }

  /** 设置双击快捷动作 ('reply'|'react'|'none', 15-2 设置项消费)。持久化失败静默
   *  (偏好写入失败不抛给 UI — 同 setPreference 语义); 设置即时生效, 无需重启 */
  setDoubleClickAction(action: string): void {
    this.doubleClickAction = action;
    this.save().catch(() => {});
  }

  /** 设置收藏反应 (双击 React / 反应选择器收藏位首选, 15-2/15-5)。空串回退规范心形,
   *  防收藏位悬空; 持久化失败静默 (同上) */
  setFavoriteReaction(emoji: string): void {
    this.favoriteReaction = emoji.length > 0 ? emoji : '❤';
    this.save().catch(() => {});
  }
}

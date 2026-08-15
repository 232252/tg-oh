import { notificationManager } from '@kit.NotificationKit';
import { Logger } from './Logger';
import { wantAgent } from '@kit.AbilityKit';
import { image } from '@kit.ImageKit';
import { deviceInfo } from '@kit.BasicServicesKit';
import { media } from '@kit.MediaKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { TDLibService, TDAuthState, TDAuthStateCallback } from '../network/TDLibService';
import { AppConfig } from '../service/AppConfig';
import { Dialogs } from '../data/Dialogs';
import { ChatType, TGMessage } from '../model/Models';
import { rs } from '../service/ResText';
import { AppContext } from '../service/AppContext';
import { tdMessageToTGMessage, mediaTypeLabel } from '../service/mapper/Media';
import { createRawPlayer } from '../platform/RawPlayerFactory'; // R64-V3: AVPlayer 创建唯一出口留守 core (通知音/故事/预处理等非播放器用户)
import { ImageUtil } from '../platform/ImageUtil';

const L: Logger = Logger.module('Notifier');

/**
 * NotificationFlagStatus 枚举不通过 @kit.NotificationKit 导出,
 * 直接用数值常量 (0=TYPE_NONE, 1=TYPE_OPEN, 2=TYPE_CLOSE) 替代。
 * API 26 基线后 TYPE_CLOSE (2) 是 gentle 会话唯一合法值。
 */
const FLAG_STATUS_CLOSE: number = 2;

/**
 * 系统通知适配层 (system/ 适配层职责: 鸿蒙 API 只允许出现在本层)
 * - init(): 请求通知授权
 * - notifyChatMessage(): 新消息本地通知 (标题=会话名, 文本=消息)
 * - 分域 (私聊/群组/频道) 静音与预览开关, 服务端源 TDLib scopeNotificationSettings
 * - 通知体验升级 (API 22-26 新特性):
 *   · overlayIcon (API 23): 通知 overlay 图标 = 品牌图标, 仅 SOCIAL_COMMUNICATION slot 生效
 *   · getBadgeNumber (API 22): 读取应用角标数 (与 setBadgeNumber 对称, 用于校验/设置页显示)
 *   · notificationFlags.bannerEnabled/lockScreenEnabled (API 26, 仅 TYPE_CLOSE 生效):
 *     免打扰会话静默横幅+锁屏 (gentle 提醒模式, 非完全跳过; @since 26.0.0)
 *   · sound (API 12): 自定义通知铃声 (rawfile 资源 或 uri::{沙箱文件})
 * - 通知开关消费接线 (AppConfig.notif*, 全部默认开, 关闭即收敛行为):
 *   · notificationsEnabled → init() 授权成功后恢复总开关 (重启保持用户设置, 不无条件开启)
 *   · notifSoundEnabled=false → notificationFlags.soundEnabled TYPE_CLOSE 静音 (不应用自定义铃声)
 *   · notifEventsEnabled=false → serviceAction 非空 (加群/入群等服务消息) 跳过
 *   · notifException*=false → 对应域 (私聊/群/频道) 通知本地静音 (跳过)
 *   · notifBadgeEnabled=false → setBadge 强制清零 (Dialogs.fanout 等全部写入路径收敛于此)
 *   · notifQuietEnabled/notifQuietStart/notifQuietEnd → 安静时段内跳过消息/来电通知
 *   · notifCallsEnabled 由 CallController.notifyIncoming 消费 (后台来电跳过)
 * - R21 FIX-25b 设置细分 (AppConfig 通用 KV 持久化, 键前缀见常量):
 *   · 显示内容三档 (notifContentLevel_<scope>: 0=关 1=仅名称 2=预览): 服务端仅两态
 *     (show_preview), 「关」为本地显示语义 (标题=应用名, 正文=新消息); 见 getContentLevel
 *   · 域级铃声档 (notifSoundMode_<scope>: default/gentle/off/自定义 rawfile 文件名):
 *     gentle=柔和提醒 (横幅+锁屏静默, API 26+), off=域静音 (soundEnabled TYPE_CLOSE);
 *     自定义档发布时优先于全局铃声生效 (R22 FIX-30-2b 语义, 见 notifyChatMessage)
 *   · 锁屏隐藏内容 (notifLockScreenHide, API 26+): lockScreenEnabled TYPE_CLOSE
 *   · 多账号 (notifFromAll): isNotifyFromAll 语义锚点 — 扇出总闸 (R53 Y07 已消费:
 *     后台账号事件经 TDLibService 钩子 → onBackgroundEvent, 关闭时后台账号零消费);
 *     该判定为后台账号通知扇出接入后的过滤落点 (发布前按事件源账号判定)
 *   · 服务端例外列表 (25-2): getChatNotificationSettingsExceptions 消费, 见
 *     getChatNotificationSettingsExceptions/getExceptionChatTitle
 * - R53 Y07 (R17 域30-5 D5 遗留): 通知设置账号分区 + 多账号后台扇出
 *   · 分域缓存 (scopeMuted/scopePreview/scopeMentionOff) 按账号分区 — 键 '<acct>|<scope>'
 *     复合 (scopeCacheKey), 后台账号由 onBackgroundEvent 消费 updateScopeNotificationSettings
 *     保持新鲜; 切号时 resetForAccountSwitch 顺带按新账号重拉 (旧账号缓存保留供扇出)
 *   · KV 键账号分区 (前缀 + '<acct>_', 同 PushKitService pushToken_<acct> 范式):
 *     显示内容档/域级铃声/全局铃声/锁屏隐藏/安静时段; 读时账号 0 回落旧全局键
 *     (存量单账号设置不丢), 写一律新键; 扇出总闸 notifFromAll 保持全局
 *   · 后台扇出 (notifFromAll 真语义): TDLibService.routeEvent 对非活跃账号补分发
 *     (onBackgroundEvent), Notifier 按事件源账号分域设置判定 → notifyChatMessage(acct)
 *     本地通知 (标题走后台会话标题缓存 + getChat 兜底, 正文同活跃路径回落链);
 *     PushKitService 到达唤醒按 receiverId 归属账号, 后台账号推送唤醒其客户端事件流
 *   · 会话级静音/提及默认 (Dialogs 缓存仅活跃账号) 后台扇出不判定 — 见 fanoutNewMessage
 * - R22 FIX-30-2b 全局铃声选择器 (30-2 P2 终态):
 *   · 内置 rawfile 铃声清单 (ringtones/*.wav, 见 RINGTONES) — 全局选择器数据源,
 *     同时兼容存量域级自定义档 (域级 rawfile 文件名)
 *   · 全局铃声 KV (notifGlobalSound, setCustomSound/getGlobalSound): 空=系统默认
 *   · 发布时生效铃声解析: 域级自定义档 > 全局铃声 > 系统默认 (slot 默认音)
 *   · 试听 previewRingtone/stopPreview (AVPlayer 单实例, 播毕/失败/超时自动释放)
 * 后台离线推送 (Push Kit) 为远期目标, 当前仅前台/后台存活时的本地通知。
 */

/** R22 FIX-30-2b: 内置铃声条目 (rawfile/ringtones 下; 名称文案经 nameKey 走 entry 资源) */
export interface RingtoneItem {
  /** 名称资源 key (entry base/en_US string; 面板 rs(nameKey) 取文案) */
  nameKey: string;
  /** rawfile 相对路径 (通知 req.sound 与试听 getRawFileContent 共用) */
  file: string;
}

/** 内置铃声清单 (rawfile/ringtones/*.wav; 全局铃声选择器数据源, 面板只读)。
 *  ringtone_* 名称文案经 nameKey 变量取词 (NotificationsPanel.rs(item.nameKey),
 *  NotificationsPanel.ets:827/886) — check_dead_keys 判存疑属预期 (变量取词不可静态枚举), 不得删除。 */
const RINGTONE_DIR: string = 'ringtones/';
const RINGTONES: RingtoneItem[] = [
  { nameKey: 'ringtone_chime', file: RINGTONE_DIR + 'chime.wav' },
  { nameKey: 'ringtone_classic', file: RINGTONE_DIR + 'classic.wav' },
  { nameKey: 'ringtone_soft', file: RINGTONE_DIR + 'soft.wav' },
  { nameKey: 'ringtone_pulse', file: RINGTONE_DIR + 'pulse.wav' },
];

/**
 * X25 (R52 通知分组): per-chat 通知分组本地覆盖 (tdesktop NotificationsBox 语义 — 每个会话
 * 一条"渠道"分组配置, 独立覆盖 静音/铃声/预览; 未覆盖字段回落域级 (scope) 默认)。
 * 值语义与域级档位一致:
 * - muted: true=本会话静音 (等效会话 mute_for>0); false=放行通知 (即使域级静音, 例外语义)
 * - soundMode: 'default'|'gentle'|'off'|自定义 rawfile 文件名 (同 KEY_SOUND_MODE_PREFIX 档位)
 * - contentLevel: 0=关 1=仅名称 2=预览 (同 KEY_CONTENT_LEVEL_PREFIX 档位)
 * 消费优先级: 会话显式覆盖 > 调用方参数 (Dialogs 会话级 isMuted) > 域级默认 (scopeMuted/
 * scopePreview) > 全局。消费点: Notifier.notifyChatMessage。
 * R53 Y08: 设置面板 UI 已接入 (NotificationsPanel「会话分组」卡: 会话选择器 + 每会话
 * 静音/铃声/内容三字段, 读写本表三接口), 本表即面板数据源。
 * R54 F28: 覆盖经 KV 持久化 (账号分区单键 JSON, 写穿透 + 按账号惰性加载, 见
 * setChatOverride/ensureOverridesLoaded) — Y08 遗留「仅内存, 重启清空」销项。无覆盖
 * 条目时行为与分组接入前完全一致 (回归零影响)。
 * R53 F011: 键已按账号维度混合派生 (Notifier.overrideKey, 与 notifyId 同源散列) —
 * chatId 按账号空间独立, 键带账号限定防跨账号覆盖混淆; UI 按当前账号读写即正确。
 */
export interface ChatNotifOverride {
  muted?: boolean;
  soundMode?: string;
  contentLevel?: number;
}

/** X25: 覆盖表条目 (listChatOverrides 返回; 键为 overrideKey 散列不可逆, 原始 chatId
 *  随条目保存, 面板枚举/回显用)。R53 Y08 新增 — 原覆盖表仅三方法读写, 无枚举接口,
 *  面板 aboutToAppear 无法回显既有覆盖。
 *  R54 F28: 新增 acct (归属账号序号) — 覆盖持久化按账号分区 (chatOverridesKey),
 *  条目 JSON 落盘/回读; 面板枚举按活跃账号过滤, 跨账号条目不串显。 */
export interface ChatOverrideEntry {
  chatId: number;
  /** 归属账号序号 (写入时=活跃账号; 持久化分区与跨账号过滤依据, R54 F28) */
  acct: number;
  override: ChatNotifOverride;
}
export class Notifier {
  private static instance: Notifier;
  private enabled: boolean = false;
  // 按会话独立节流: 同一 (账号, chatId) 10 秒内只发一条, 避免多会话消息风暴时"漏通知"
  // (原全局单计数器导致多活跃会话 10s 内仅首条出通知); R53 Y07 键带账号限定 —
  // 多账号 chatId 空间独立, 后台扇出与活跃账号同 chatId 不互相节流 (见 throttleKey)
  private lastNotifyByChat: Map<string, number> = new Map<string, number>();
  /** 分域通知缓存: 键 '<acct>|<scope>' → 静音/预览 (R53 Y07 起按账号分区, 见 scopeCacheKey;
   *  后台账号由 onBackgroundEvent 消费 updateScopeNotificationSettings 保持新鲜) */
  private scopeMuted: Map<string, boolean> = new Map<string, boolean>();
  private scopePreview: Map<string, boolean> = new Map<string, boolean>();
  /** 分域「关闭@提及通知」默认 (scopeNotificationSettings.disable_mention_notifications;
   *  R49 F92 B06-02: 静音会话提及放行的域级闸门, 会话级显式覆盖优先)。
   *  未加载/未知 = 未关闭 (提及放行, 与 TDLib 缺省语义一致) */
  private scopeMentionOff: Map<string, boolean> = new Map<string, boolean>();
  /** updateScopeNotificationSettings 事件自订阅已挂标记 (R54 F25, 只挂一次; 走公开 onUpdate
   *  通道, 不改 routeEvent — 同 TDLibService 内部过滤器先例; 挂载点 getInstance() 为运行期
   *  调用, 规避 TDLibService↔Notifier 模块级循环 — 同本类既有「运行期函数内延迟取用」纪律) */
  private scopeEventSubscribed: boolean = false;

  /** R53 Y07 (域30-5 D5): 分域缓存复合键 — 账号序号 + 分域 key, 多账号各自独立
   *  (账号切换不再互相污染; 后台账号缓存保留供扇出消费)。acct<0 回落活跃账号 */
  private static scopeCacheKey(scope: string, acct: number): string {
    return acct + '|' + scope;
  }
  private static readonly THROTTLE_SEC: number = 10;
  private static readonly MAX_TRACK: number = 500;
  /** X25: 会话通知分组前缀 (groupName 机器键命名空间; R54 F28 常量抽取 — 非展示文案,
   *  恒定保证跨语言切换/会话改名不漂移分组, 见 notifyChatMessage 分组注释) */
  private static readonly CHAT_GROUP_PREFIX: string = 'chat_';
  /** 安静时段 AppConfig 通用键值前缀 (分钟制 0..1439; R53 Y07 起键为前缀+'<acct>_',
   *  旧全局键为升级前残留, 读回落见 kvRead) */
  private static readonly KEY_QUIET_ENABLED: string = 'notifQuietEnabled';
  private static readonly KEY_QUIET_START: string = 'notifQuietStart';
  private static readonly KEY_QUIET_END: string = 'notifQuietEnd';
  /** 安静时段缺省起止 (22:00-08:00, 分钟制; 持久值非法时回落) */
  private static readonly QUIET_DEFAULT_START: number = 22 * 60;
  private static readonly QUIET_DEFAULT_END: number = 8 * 60;
  /** R21 25b: 显示内容档位 KV 键前缀 (值 '0'=关 '1'=仅名称 '2'=预览; 缺省=按服务端 show_preview 推导) */
  private static readonly KEY_CONTENT_LEVEL_PREFIX: string = 'notifContentLevel_';
  /** R21 25b: 域级铃声档 KV 键前缀 (值 'default'|'gentle'|'off'|自定义 rawfile 文件名) */
  private static readonly KEY_SOUND_MODE_PREFIX: string = 'notifSoundMode_';
  /** R21 25b: 多账号通知开关 KV 键 (true=所有账号提醒, false=仅当前账号; 缺省 true)。
   *  R53 Y07: 扇出总闸, 保持全局键 (tdesktop ShowNotificationsFor 为全局语义) */
  private static readonly KEY_NOTIFY_FROM_ALL: string = 'notifFromAll';
  /** R21 25b: 锁屏隐藏内容 KV 键前缀 (true=锁屏不显示通知内容, 仅 API 26+ 生效; 缺省 false;
   *  R53 Y07 起键为 'notifLockScreenHide<acct>_', 旧全局键为升级前残留) */
  private static readonly KEY_LOCKSCREEN_HIDE: string = 'notifLockScreenHide';
  /** R22 FIX-30-2b: 全局铃声 KV 键前缀 (值=rawfile 相对路径, 空=系统默认; 缺省 '';
   *  R53 Y07 起键为 'notifGlobalSound<acct>_', 旧全局键为升级前残留) */
  private static readonly KEY_GLOBAL_SOUND: string = 'notifGlobalSound';
  /** R54 F28: 会话覆盖持久化 KV 键前缀 (值=覆盖条目 JSON 数组, 见 ChatOverrideEntry;
   *  键经 acctKey 账号分区 — 与 overrideKey 账号维度配套, 各账号覆盖独立落盘)。
   *  覆盖持久化为 F28 首次引入, 无旧键, 无升级迁移负担 */
  private static readonly KEY_CHAT_OVERRIDES: string = 'notifChatOverrides';

  /** R53 Y07 (域30-5 D5): KV 键账号分区 — 前缀 + '<acct>_' (同 PushKitService
   *  pushToken_<acct> 范式; 账号序号与数据库目录/notifyId 号位同源)。
   *  旧全局键 (无后缀) 为升级前残留, 写一律新键, 读经 kvRead 仅账号 0 回落旧键
   *  (存量单账号用户设置不丢; 多账号旧键语义归属不明, 不回退) */
  private static acctKey(prefix: string, acct: number): string {
    return prefix + acct + '_';
  }

  /** R53 Y07: 账号分区 KV 读取 (新键 → 账号 0 旧键回落 → 默认值) */
  private static kvRead(acct: number, key: string, legacyKey: string, def: string): string {
    const v = AppConfig.getInstance().getPreference(key, '') as string;
    if (v.length > 0) return v;
    if (acct === 0) {
      return AppConfig.getInstance().getPreference(legacyKey, def) as string;
    }
    return def;
  }
  /** 显示内容档位常量 (25-4 语义: 0=关 1=仅名称 2=预览) */
  private static readonly CONTENT_OFF: number = 0;
  private static readonly CONTENT_NAME_ONLY: number = 1;
  private static readonly CONTENT_PREVIEW: number = 2;

  /** 会话散列 (Murmur3 终结段风格 32 位混合哈希): chatId (int53) 与正负号位混合,
   *  均匀散列到 0..2^32-1。供 notifyId / 通知按钮 wantAgent requestCode 共用,
   *  消除取模碰撞面 — 原 (|chatId|%500000) 使相差 50 万的同号会话必碰撞
   *  (如 +123 与 +500123, 私聊 id 相邻段即可能互相覆盖; 每账号仅 50 万
   *  slot, 万级会话即高概率碰撞);
   *  R52 X33: 高位折叠 — chatId 为 int53 (频道/超群 -1e12 量级), 仅取低 32 位
   *  会引入新的确定性碰撞: 1e12 mod 2^32 = 3567587328, 频道 -(1e12+c) 与
   *  普通群 -(3567587328+c) 低 32 位同值 → hash 相同 → 通知 id 互覆。
   *  故 int53 高位部分经黄金比常数折叠进散列 (高位参与后两值必不同),
   *  残留碰撞面仅剩纯概率碰撞 (均匀散列, 见 notifyId 碰撞率分析);
   *  确定性 (同输入同输出), 跨重启 cancelForChat 仍可派生同一 id */
  private static hashChat(chatId: number): number {
    const abs = Math.abs(chatId);
    let h = (abs >>> 0) ^ (chatId < 0 ? 0x80000000 : 0);
    // int53 高位部分 (1e12 量级 → 高 21 位以内): 折叠进低 32 位, 防截断同值碰撞
    const hi = Math.floor(abs / 4294967296) >>> 0;
    h = (h ^ Math.imul(hi, 0x9e3779b1)) >>> 0;
    h = Math.imul(h ^ (h >>> 16), 0x85ebca6b);
    h = Math.imul(h ^ (h >>> 13), 0xc2b2ae35);
    h = (h ^ (h >>> 16)) >>> 0;
    return h;
  }

  /** 通知节流复合键 (账号 + chatId): 多账号 chatId 空间独立, 同 chatId 跨账号不互相节流 */
  private static throttleKey(chatId: number, acct: number): string {
    return acct + ':' + chatId;
  }

  /** 通知 id: chatId + 账号号位混合散列派生 (群/频道为负 chatId 也各自独立,
   *  不再共用单 id 互相覆盖)。账号号位经黄金比常数散列参与 (多账号 chatId
   *  空间独立, 任意账号数不溢出 int32); 输出段 10000..2146999999, 保留尾段
   *  2147000000..2^31-1 供 chatId=0 匿名通知 fallback id 专用 (互不重叠);
   *  偏移 10000 避开近端残留的 1001 段, 与来电通知段 (2000..9999, 每账号
   *  1000 槽, R52 X33) 不冲突。
   *  R53 Y07: acct 参数支持后台扇出 — 事件源账号号位入散列, 后台账号通知 id
   *  与活跃账号同 chatId 不互覆 (acct<0 回落活跃账号, 活跃路径行为不变)。
   *  官方语义 (@kit.NotificationKit): 通知 id 取值范围 [0, 2^31-1], 同 id 发布
   *  覆盖旧通知; 散列后碰撞: 千会话量级 <0.1%, 万会话 ~2%, 10 万会话 ~2 次
   *  期望碰撞 (int32 固定空间理论下限), 远优于原 50 万 slot 的确定性碰撞 */
  private static notifyId(chatId: number, acct: number = -1): number {
    const a: number = acct >= 0 ? acct : TDLibService.getInstance().getActiveIndex();
    const h = (Notifier.hashChat(chatId) ^ Math.imul(a + 1, 0x9e3779b1)) >>> 0;
    return 10000 + (h % 2146990000);
  }

  /** 取模归一到 [0, 1000) — JS/ArkTS 取模保留符号, peerId<0 时 peerId%1000 为负值,
   *  直接相加会跌破段下界 (如 70000-456=69544, 来电 wantAgent 段式错乱);
   *  归一后负 peerId 同样落入槽位 0..999 (R53 F011) */
  private static mod1000(v: number): number {
    return ((v % 1000) + 1000) % 1000;
  }

  /** 来电通知 id (公式与 CallScreen.cancelCallNotification 一致, 勿单独改动)。
   *  R52 X33: 账号偏移 100000 → 1000 — 原 acct*100000 使 acct≥1 的来电段
   *  (如 102000-102999) 落入消息 hash 段 [10000, 2146999999] (hash 方案扩展
   *  消息段后的段重叠回归), 来电通知可能被消息通知同 id 覆盖。
   *  现按账号 1000 槽细分: acct 0..7 来电段 2000..9999, 全部低于消息段起点
   *  10000 且高于近端 1001 段, 与消息/匿名段互不重叠 (账号 ≥8 时理论落入
   *  消息段为概率碰撞, 现实中账号数 ≤ 3-5 不触发);
   *  peerId 槽位经 mod1000 归一, 负值不跌破 2000 段下界 (R53 F011) */
  private static incomingCallId(peerId: number): number {
    return 2000 + Notifier.mod1000(peerId) + TDLibService.getInstance().getActiveIndex() * 1000;
  }

  /** 取消来电通知 (接听/挂断/通话结束后调用, 防通知栏残留) */
  cancelIncomingCall(peerId: number): void {
    if (peerId <= 0) return;
    try {
      // 官方语义 (@kit.NotificationKit): cancel(id) 按通知 id 取消; 通知不存在时返回 1600004 错误,
      // 属预期 (可能已被用户点开/清除), 故 .catch 静默 (见 docs/pitfalls/kit-notificationkit.md §1)
      notificationManager.cancel(Notifier.incomingCallId(peerId)).catch(() => {});
    } catch (e) {
      // 静默
    }
  }

  /** API 23+ 判断 (兼容基线 API 22: overlayIcon 为 API 23 字段) */
  private isApi23Plus(): boolean {
    return deviceInfo.sdkApiVersion >= 23;
  }

  /** API 26+ 判断 (bannerEnabled/lockScreenEnabled 实为 @since 26.0.0 字段;
   *  API 23~25 设备上守卫 >=23 会误放行, 字段赋值静默无效) */
  private isApi26Plus(): boolean {
    return deviceInfo.sdkApiVersion >= 26;
  }

  /** overlayIcon 品牌图标 PixelMap 缓存 (API 23+, 通知栏状态栏叠加图标) */
  private overlayIconPm: image.PixelMap | undefined = undefined;
  /** overlayIcon 在途加载 Promise (E-08 并发修复: 并发通知共享同一加载, await 等待完成而非直接跳过) */
  private overlayIconPromise: Promise<void> | undefined = undefined;
  /** R22 FIX-30-2b: 铃声试听 AVPlayer (单实例守卫: 新试听先停旧, 防双音并发/泄漏) */
  private previewPlayer: media.AVPlayer | undefined = undefined;
  /** 试听 fd (stopPreview 统一关闭; -1=无) */
  private previewFd: number = -1;
  /** 试听兜底定时器句柄 (15s 未播毕强制回收; -1=未启动) */
  private previewWatchdog: number = -1;
  /** gentle (免打扰提醒) 会话集合 — 横幅+锁屏静默 (通知仍进通知中心, 不弹横幅)
   *  TDLib mute_for>0 的会话: 完全静音 (scopeMuted 跳过); 本集合为"提醒但不打扰"的会话 */
  private gentleChats: Set<number> = new Set<number>();

  static getInstance(): Notifier {
    if (!Notifier.instance) {
      Notifier.instance = new Notifier();
    }
    // R54 F25 (R48 B02 §3.3 建议「不膨胀 routeEvent」): updateScopeNotificationSettings 特判
    // 移出 TDLibService.routeEvent → 本类自订阅 (活跃账号侧; 后台账号仍由 routeEvent 的
    // onBackgroundEvent 钩子按事件源账号消费, 两路不重叠)。运行期调用, 规避模块级循环依赖
    // (同 onScopeNotificationSettingsUpdate 注释); 首次 getInstance 即挂, 早于任何登录后事件
    Notifier.instance.ensureScopeEventSubscribed();
    return Notifier.instance;
  }

  /** 挂载 updateScopeNotificationSettings 内部过滤器 (R54 F25; 走公开 onUpdate 通道 —
   *  仅活跃账号事件达 updateCallbacks, 与旧 routeEvent 分支语义一致; 只挂一次) */
  private ensureScopeEventSubscribed(): void {
    if (this.scopeEventSubscribed) return;
    this.scopeEventSubscribed = true;
    TDLibService.getInstance().onUpdate((update: Record<string, Object>) => {
      if (update['@type'] !== 'updateScopeNotificationSettings') return;
      this.onScopeNotificationSettingsUpdate(update);
    });
  }

  /** 请求通知授权 (R33 FIX-R6: 延迟到登录后申请 — 首启在登录屏上不弹系统授权框,
   *  用户登录进入主界面后再弹, 授权时机对齐 Telegram Android 首启 onboarding 体验)。
   *  已登录 → 立即申请; 未登录 → 订阅登录态, Ready 后申请一次并注销监听
   *  (onAuthState 注册时立即回调当前状态; removeAuthStateListener 防重复触发 —
   *  已授权后系统不再弹窗, 无需重复申请)。
   *  授权成功后按 AppConfig.notificationsEnabled 恢复总开关 — 修复重启失效:
   *  此前无条件置 true, 用户关闭"消息通知"后杀进程重启, 通知照发且与设置不一致。
   *  AppConfig 已在 EntryAbility.onWindowStageCreate 先行 await 加载 (init 仅此一处调用点),
   *  此处直接读内存字段安全; 授权失败仍保持 false (静默降级)。 */
  async init(): Promise<void> {
    if (TDLibService.getInstance().getAuthState() === TDAuthState.Ready) {
      await this.requestEnable();
      return;
    }
    // 未登录: 等登录态 Ready 后再申请 (登录期间/未登录不弹窗)
    const cb: TDAuthStateCallback = (state: TDAuthState) => {
      if (state === TDAuthState.Ready) {
        TDLibService.getInstance().removeAuthStateListener(cb);
        this.requestEnable().catch(() => {});
      }
    };
    TDLibService.getInstance().onAuthState(cb);
  }

  /** 实际请求系统通知授权并恢复总开关 (授权失败静默降级, 不阻塞启动) */
  private async requestEnable(): Promise<void> {
    try {
      // R33 FIX-W1: getContext() → AppContext (EntryAbility 注入; 异常由 catch 静默降级)
      const ctx = AppContext.get();
      // 官方语义 (@kit.NotificationKit): requestEnableNotification(context) 请求系统通知授权
      // (用户可拒绝); 实际授权态以 isNotificationEnabled() 复核为准, 本处仅按结果静默降级
      await notificationManager.requestEnableNotification(ctx);
      this.enabled = AppConfig.getInstance().notificationsEnabled;
    } catch (e) {
      this.enabled = false;
      L.warn('通知授权失败: %{public}s', JSON.stringify(e));
    }
  }

  /** 通知总开关 (设置页"通知"控制) */
  setEnabled(v: boolean): void {
    this.enabled = v;
  }

  /** 清除某会话的通知 (进入会话/标记已读后调用, 防已读通知残留通知栏)。
   *  群/频道 chatId 为负值也要清除, 不再提前 return */
  cancelForChat(chatId: number): void {
    if (chatId === 0) return;
    try {
      // 官方语义: cancel(id) 按通知 id 取消 (进入会话/已读后清通知栏); 通知不存在 (1600004) 属预期, catch 静默
      notificationManager.cancel(Notifier.notifyId(chatId)).catch(() => {});
    } catch (e) {
      // 静默
    }
    // R53 Y07: 节流键已含账号限定 (throttleKey), 清除按活跃账号派生
    this.lastNotifyByChat.delete(Notifier.throttleKey(chatId, TDLibService.getInstance().getActiveIndex()));
  }

  /** 账号切换时清理通知状态 (per-chat 节流表; 不同账号 chatId 空间独立)。
   *  R53 Y07: 顺带按新账号重拉分域设置 (旧账号复合键缓存保留, 后台扇出继续消费;
   *  切换前活跃账号的分域缓存可能过期 — 本账号曾为后台时无 UI 事件刷新) */
  resetForAccountSwitch(): void {
    this.lastNotifyByChat.clear();
    this.loadScopeSettings();
  }

  /** 桌面角标同步未读总数 (setBadgeNumber API10+, HarmonyOS 商用 SDK API;
   *  开源 OpenHarmony 仅系统级 setBadgeNumberByBundle, 本工程面向华为设备编译), 数值未变不重复调用 */
  private lastBadge: number = -1;
  setBadge(count: number): void {
    // 未读角标开关消费 — 关闭时强制清零 (Dialogs.fanout 未读变化等全部写入路径统一收敛到此;
    // 重新开启后由 Dialogs 未读变化自动恢复正确计数)
    if (!AppConfig.getInstance().notifBadgeEnabled) {
      count = 0;
    }
    const c = Math.max(0, count);
    if (c === this.lastBadge) return;
    this.lastBadge = c;
    try {
      notificationManager.setBadgeNumber(c).catch(() => {});
    } catch (e) {
      // 静默
    }
  }

  /** 读取应用当前角标数 (API 22+, 用于设置页/校验与 setBadgeNumber 对称) */
  async getBadge(): Promise<number> {
    try {
      return await notificationManager.getBadgeNumber();
    } catch (e) {
      return this.lastBadge;
    }
  }

  /**
   * R22 FIX-30-2b: 设置全局铃声并持久化 (30-2 接线: 全局选择器唯一写入入口)。
   * 空=系统默认 (通知走 slot 默认音); rawfile: 传相对路径 (如 'ringtones/chime.wav',
   * 系统从 resources/rawfile/ 读取); 沙箱: 'uri::file://{bundleName}/data/storage/el1/base/files/xxx.mp3'
   * (下载铃声用)。支持 M4A/AAC/MP3/OGG/WAV/FLAC/AMR。发布时生效铃声解析见 notifyChatMessage
   * (域级自定义档 > 全局铃声 > 系统默认)。
   */
  setCustomSound(sound: string): void {
    // R53 Y07: 全局铃声键账号分区 (旧全局键 notifGlobalSound 为升级前残留, 读回落见 kvRead)
    AppConfig.getInstance().setPreference(
      Notifier.acctKey(Notifier.KEY_GLOBAL_SOUND, TDLibService.getInstance().getActiveIndex()), sound);
  }

  /** 读取全局铃声 (KV 单源; ''=系统默认; 账号分区, 账号 0 回落旧全局键) */
  getGlobalSound(): string {
    return this.globalSoundOf(TDLibService.getInstance().getActiveIndex());
  }

  /** 全局铃声读取 (事件源账号维度, 后台扇出发布时用) */
  private globalSoundOf(acct: number): string {
    return Notifier.kvRead(acct, Notifier.acctKey(Notifier.KEY_GLOBAL_SOUND, acct),
      Notifier.KEY_GLOBAL_SOUND, '');
  }

  /** 内置铃声清单 (rawfile/ringtones; 全局铃声选择器数据源, 面板只读) */
  getRingtoneList(): RingtoneItem[] {
    return RINGTONES;
  }

  /**
   * R22 FIX-30-2b: 试听内置铃声 (全局选择器"试听")。
   * 实现: rawfile 字节 → 沙箱缓存文件 → AVPlayer fdSrc 播放 (fd 生命周期自持,
   * 不依赖 resourceManager.getRawFd 的 fd 归属约定); 播毕/失败/超时 (15s 兜底) 自动释放。
   * fileName 为 RINGTONES 条目 file 字段 (如 'ringtones/chime.wav')。
   */
  async previewRingtone(fileName: string): Promise<void> {
    await this.stopPreview();
    if (fileName.length === 0) return;
    // R33 FIX-W1: getContext() → AppContext (EntryAbility 注入; 异常由 catch 释放并降级)
    const ctx = AppContext.get();
    const cachePath = ctx.cacheDir + '/ring_preview.wav';
    let fd: number = -1;
    // 失败路径释放句柄: AVPlayer 创建成功后与 av 同引用 (av 声明于 try 内块作用域,
    // catch 不可见; 成功路径仍由 stopPreview 统一回收)
    let failedAv: media.AVPlayer | undefined = undefined;
    try {
      // 官方语义 (resourceManager): getRawFileContent(rawfilePath) 读 rawfile 全部字节 (路径相对 rawfile 根);
      // fileIo: writeSync(fd, arrayBuffer) 同步写 (试听文件小, 同步可接受), CREATE|TRUNC 覆盖旧缓存;
      // fd 由 finally closeSync 保证回收
      const bytes: Uint8Array = await ctx.resourceManager.getRawFileContent(fileName);
      const f = fs.openSync(cachePath, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
      try {
        fs.writeSync(f.fd, bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength));
      } finally {
        fs.closeSync(f);
      }
      const av = await createRawPlayer();
      failedAv = av;
      this.previewPlayer = av;
      // 播毕/出错/释放态统一回收 (回调晚到也幂等, 见 stopPreview)
      av.on('stateChange', (state: string): void => {
        if (this.previewPlayer !== av) return;
        if (state === 'completed' || state === 'error' || state === 'released') {
          this.stopPreview().catch(() => {});
        }
      });
      fd = fs.openSync(cachePath, fs.OpenMode.READ_ONLY).fd;
      this.previewFd = fd;
      // AVPlayer 状态机顺序 (官方要求): idle 态先挂 fdSrc 进入 initialized, 再 prepare
      av.fdSrc = { fd: fd, offset: 0, length: -1 };
      await av.prepare();
      await av.play();
      // 兜底: 15s 未播毕强制回收 (异常场景防 AVPlayer/fd 泄漏)
      this.previewWatchdog = setTimeout(() => {
        this.stopPreview().catch(() => {});
      }, 15000);
    } catch (e) {
      // 失败路径统一回收 (prepare/play 抛错时 stateChange 回调不会触发, 原实现漏释放
      // AVPlayer; 且 previewFd 残留会导致后续 stopPreview 重复关闭同一 fd)
      if (failedAv !== undefined && failedAv.state !== 'released') {
        try {
          await failedAv.release();
        } catch (e2) {
          // ignore
        }
      }
      if (fd >= 0) {
        try {
          fs.closeSync(fd);
        } catch (e2) {
          // ignore
        }
        this.previewFd = -1;
      }
      this.previewPlayer = undefined;
      L.warn('铃声试听失败: %{public}s', JSON.stringify(e));
    }
  }

  /** 停止并释放试听播放器 (幂等; 面板消失/切换试听/播毕共用) */
  async stopPreview(): Promise<void> {
    if (this.previewWatchdog !== -1) {
      clearTimeout(this.previewWatchdog);
      this.previewWatchdog = -1;
    }
    const av = this.previewPlayer;
    this.previewPlayer = undefined;
    if (av !== undefined && av.state !== 'released') {
      try {
        await av.stop();
      } catch (e) {
        // ignore
      }
      try {
        await av.release();
      } catch (e) {
        // ignore
      }
    }
    if (this.previewFd >= 0) {
      const fd = this.previewFd;
      this.previewFd = -1;
      try {
        fs.closeSync(fd);
      } catch (e) {
        // ignore
      }
    }
  }

  /**
   * R21 25b: 域级铃声档设置并持久化 (25-5, 分域声音)。
   * mode 语义: 'default'=系统默认铃声 / 'gentle'=柔和提醒 (仍响铃, 横幅+锁屏静默, API 26+) /
   * 'off'=域静音 (不响铃) / 其它非保留值=自定义 rawfile 文件名。
   * 自定义档不再覆写全局铃声 (R22 FIX-30-2b: 发布时按
   * "域级自定义 > 全局铃声 > 系统默认" 解析, 见 notifyChatMessage)。
   * R49 F40: 本档同时映射服务端 sound_id 跨端同步 (见 soundModeToSoundId) —
   * 面板保存路径 (NotificationsPanel toggleScope/setContentLevelOf/铃声档变更)
   * 按映射写 TDLib, 不再恒定 -1 (R48 A30 N2 修复)。
   */
  setScopeSoundMode(scope: string, mode: string): void {
    // R53 Y07: 键账号分区 (前缀 + '<acct>_' + scope; 旧全局键回落见 kvRead)
    AppConfig.getInstance().setPreference(
      Notifier.acctKey(Notifier.KEY_SOUND_MODE_PREFIX, TDLibService.getInstance().getActiveIndex()) + scope, mode);
  }

  /** 读取域级铃声档 (缺省 'default'; KV 无值时回落默认; 账号分区, 账号 0 回落旧全局键) */
  getScopeSoundMode(scope: string): string {
    return this.scopeSoundModeOf(scope, TDLibService.getInstance().getActiveIndex());
  }

  /** 域级铃声档读取 (事件源账号维度, 后台扇出发布时用) */
  private scopeSoundModeOf(scope: string, acct: number): string {
    return Notifier.kvRead(acct, Notifier.acctKey(Notifier.KEY_SOUND_MODE_PREFIX, acct) + scope,
      Notifier.KEY_SOUND_MODE_PREFIX + scope, 'default');
  }

  /**
   * R49 F40: 域级铃声档 → 服务端 sound_id 映射 (跨端同步, R48 A30 N2 修复)。
   * 字段实测 (td_api.tl:3348 scopeNotificationSettings.sound_id:int64; C++ 侧
   * NotificationSound.cpp:216-224 get_notification_sound): -1=app 默认音 /
   * 0=禁用声音 / >0=服务端保存铃声 NotificationSound.id。
   * TDLib 无静态内置铃声枚举 — 铃声 id 为账号级服务端动态值 (getSavedNotificationSounds
   * 拉取 / updateSavedNotificationSounds 事件), 本地 rawfile 铃声 (RINGTONES) 与服务端
   * id 无静态对应, 故映射边界登记:
   *   · 'off' (域静音) → 0 (禁用声音, 唯一有明确服务端语义的本地档, 他端同步静音)
   *   · 'default' / 'gentle' / 自定义 rawfile → -1 (app 默认; 自定义本地音无法映射服务端 id)
   * 服务端自定义铃声库集成 (getSavedNotificationSounds + 选择器 + 上传) 记扩展
   * (R48 A30 N2 建议②, 工作量中); 全局铃声 (KEY_GLOBAL_SOUND) 为纯本地选择, 不走服务端。
   */
  static soundModeToSoundId(mode: string): number {
    return mode === 'off' ? 0 : -1;
  }

  /**
   * R21 25b: 显示内容档位设置并持久化 (25-4)。
   * 档位: 0=关 (标题=应用名, 正文=新消息 — 服务端无对应字段, 纯本地显示语义) /
   * 1=仅名称 (标题=会话名, 正文=新消息) / 2=预览 (正文=消息内容)。
   * 服务端映射: 档位 2 → show_preview=true; 0/1 → show_preview=false (TDLib 仅两态)。
   */
  setContentLevel(scope: string, level: number): void {
    // R53 Y07: 键账号分区 (前缀 + '<acct>_' + scope)
    AppConfig.getInstance().setPreference(
      Notifier.acctKey(Notifier.KEY_CONTENT_LEVEL_PREFIX, TDLibService.getInstance().getActiveIndex()) + scope, String(level));
  }

  /** 读取显示内容档位 (KV 缺省: 按服务端 show_preview 推导 — true=预览, false=仅名称;
   *  账号分区, 账号 0 回落旧全局键) */
  getContentLevel(scope: string): number {
    return this.contentLevelOf(scope, TDLibService.getInstance().getActiveIndex());
  }

  /** 显示内容档位读取 (事件源账号维度, 后台扇出发布时用) */
  private contentLevelOf(scope: string, acct: number): number {
    const v = Notifier.kvRead(acct, Notifier.acctKey(Notifier.KEY_CONTENT_LEVEL_PREFIX, acct) + scope,
      Notifier.KEY_CONTENT_LEVEL_PREFIX + scope, '');
    if (v === '0' || v === '1' || v === '2') {
      return Number(v);
    }
    return this.scopePreview.get(Notifier.scopeCacheKey(scope, acct)) === false ? Notifier.CONTENT_NAME_ONLY : Notifier.CONTENT_PREVIEW;
  }

  /**
   * R21 25b: 多账号通知开关语义锚点 (25-8 notifyFromAll)。
   * true=所有账号提醒; false=仅当前账号提醒 (KV notifFromAll, 缺省 true)。
   * R49 F39: 设置面板已不再暴露可切换开关 — 当前架构仅活跃账号事件分发到 UI
   * (TDLibService 事件路由: 非活跃账号仅更新后台快照 46-5, 不触发 updateCallbacks),
   * 全部通知均源自活跃账号, 原开关两档行为一致 (纯 UI 占位), 面板改为只读行标注
   * 「开发中」; 本判定保留为后台账号通知扇出接入后的正确过滤落点 (发布前按事件源
   * 账号判定)。零调用方属预期 (扇出未接入), 不得删除。
   */
  /**
   * R21 25b: 多账号通知开关语义锚点 (25-8 notifyFromAll)。
   * true=所有账号提醒; false=仅当前账号提醒 (KV notifFromAll, 缺省 true)。
   * R53 Y07: 扇出总闸已消费 — onBackgroundEvent (后台账号事件钩子) 与
   * PushKitService 后台账号推送唤醒均以本判定为闸门; false 时后台账号零通知
   * (仅活跃账号事件达 UI, 与 R49 F39 前的行为一致)。全局语义, 不随账号分区。
   */
  isNotifyFromAll(): boolean {
    return (AppConfig.getInstance().getPreference(Notifier.KEY_NOTIFY_FROM_ALL, 'true') as string) !== 'false';
  }

  /** R21 25b: 锁屏隐藏内容开关 (25-4 补充, API 26+ 生效; lockScreenEnabled @since 26.0.0, 低版本静默无效;
   *  R53 Y07: 键账号分区, 账号 0 回落旧全局键) */
  isLockScreenHide(): boolean {
    return this.lockHideOf(TDLibService.getInstance().getActiveIndex());
  }

  /** R53 Y07: 锁屏隐藏开关写入 (账号分区 KV; NotificationsPanel 唯一写入入口, 替代面板直写旧全局键) */
  setLockScreenHide(v: boolean): void {
    AppConfig.getInstance().setPreference(
      Notifier.acctKey(Notifier.KEY_LOCKSCREEN_HIDE, TDLibService.getInstance().getActiveIndex()),
      v ? 'true' : 'false');
  }

  /** 锁屏隐藏开关读取 (事件源账号维度, 后台扇出发布时用) */
  private lockHideOf(acct: number): boolean {
    return Notifier.kvRead(acct, Notifier.acctKey(Notifier.KEY_LOCKSCREEN_HIDE, acct),
      Notifier.KEY_LOCKSCREEN_HIDE, 'false') === 'true';
  }

  /** X25 (R52 通知分组): per-chat 分组覆盖表 — 定义见模块级 ChatNotifOverride /
   *  ChatOverrideEntry; 消费点 notifyChatMessage (覆盖 > 调用方参数 > 域级默认)。
   *  R53 F011: 键经 overrideKey 派生 (账号维度混合散列, 见下) — 多账号 chatId 空间独立,
   *  键带账号限定防跨账号覆盖混淆 (原键裸 chatId, 后台号覆盖会污染活跃号同名会话)。
   *  R53 Y08: 值改存 ChatOverrideEntry (原始 chatId + override) — 键为散列不可逆,
   *  listChatOverrides 枚举需原始 chatId 供面板回显; 三方法读写保持原语义。
   *  R54 F28: 条目含归属账号 (acct), KV 写穿透持久化 (persistChatOverrides) +
   *  按账号惰性加载 (ensureOverridesLoaded) — 内存态仍是消费单源, 持久化仅镜像。 */
  private chatOverrides: Map<number, ChatOverrideEntry> = new Map<number, ChatOverrideEntry>();

  /** R54 F28: 已从 KV 恢复覆盖的账号集合 (惰性加载守卫 — 每账号首次访问覆盖数据前
   *  恢复持久化条目; 幂等去重, 见 ensureOverridesLoaded) */
  private overridesLoadedAccts: Set<number> = new Set<number>();

  /** X25: 覆盖表键 — 账号维度混合派生 (与 notifyId 同源散列: 通知空间内 (acct, chatId)
   *  一一对应; 段偏移 10000 对键值无意义但无害)。账号切换后旧账号条目保留但不可达
   *  (键含 acct), 与 lastNotifyByChat 的切换清空语义互补 — 覆盖为配置态, 不随切换丢失。
   *  R53 Y07: acct 参数供后台扇出按事件源账号取覆盖 (acct<0 回落活跃账号) */
  private static overrideKey(chatId: number, acct: number = -1): number {
    const a: number = acct >= 0 ? acct : TDLibService.getInstance().getActiveIndex();
    return (Notifier.hashChat(chatId) ^ Math.imul(a + 1, 0x9e3779b1)) >>> 0;
  }

  /** R54 F28: 覆盖持久化 KV 键 (账号分区, 同 acctKey 范式 — 前缀 + '<acct>_') */
  private static chatOverridesKey(acct: number): string {
    return Notifier.acctKey(Notifier.KEY_CHAT_OVERRIDES, acct);
  }

  /** R54 F28: 覆盖表惰性加载 (账号维度) — 首次访问该账号覆盖前从 KV 恢复持久化条目
   *  (Y08 遗留销项: 原仅内存, 重启清空)。值=ChatOverrideEntry JSON 数组 (含原始 chatId);
   *  条目经 overrideKey(chatId, acct) 重新入表, 与写侧键契约一致 (跨账号键空间独立,
   *  旧账号内存条目不受影响)。解析失败/无数据静默等价空表 (下次写入覆盖损坏数据);
   *  单账号加载上限 MAX_TRACK (防恶意/损坏数据撑爆, 质量红线 5)。
   *  AppConfig 已在 EntryAbility.onWindowStageCreate 先行 await 加载, 此处同步读安全。 */
  private ensureOverridesLoaded(acct: number): void {
    if (this.overridesLoadedAccts.has(acct)) return;
    this.overridesLoadedAccts.add(acct);
    try {
      const raw = AppConfig.getInstance().getPreference(Notifier.chatOverridesKey(acct), '') as string;
      if (raw.length === 0) return;
      const arr = JSON.parse(raw) as Record<string, Object>[];
      let loaded: number = 0;
      for (const e of arr) {
        if (loaded >= Notifier.MAX_TRACK) break;
        const chatId: number = Number(e['chatId'] ?? 0);
        const ov = e['override'] as Record<string, Object> | undefined;
        if (chatId === 0 || ov === undefined) continue;
        const override: ChatNotifOverride = {};
        if (typeof ov['muted'] === 'boolean') override.muted = ov['muted'] as boolean;
        if (typeof ov['soundMode'] === 'string') override.soundMode = ov['soundMode'] as string;
        if (typeof ov['contentLevel'] === 'number') override.contentLevel = ov['contentLevel'] as number;
        const entry: ChatOverrideEntry = { chatId: chatId, acct: acct, override: override };
        this.chatOverrides.set(Notifier.overrideKey(chatId, acct), entry);
        loaded++;
      }
    } catch (e) {
      // 解析失败静默 (等价空表; 下一次写入覆盖损坏数据)
    }
  }

  /** R54 F28: 覆盖表持久化 (写穿透) — 变更后按当前活跃账号全量重写该账号 KV 键。
   *  条目含归属账号 (entry.acct), 只序列化本账号条目 (旧账号条目保留在各自键下);
   *  单键原子写, ≤MAX_TRACK 条目小对象, 全量重写开销可忽略。 */
  private persistChatOverrides(): void {
    const acct: number = TDLibService.getInstance().getActiveIndex();
    const out: ChatOverrideEntry[] = [];
    const it = this.chatOverrides.values();
    let n = it.next();
    while (!n.done) {
      if (n.value.acct === acct) out.push(n.value);
      n = it.next();
    }
    AppConfig.getInstance().setPreference(Notifier.chatOverridesKey(acct), JSON.stringify(out));
  }

  /** X25: 设置会话级通知分组覆盖 (渠道分组机制写入口; 调用方 NotificationsPanel 会话分组卡)。
   *  字段 undefined=不覆盖 (回落域级/全局)。上限保护 (质量红线 5: Map 必须有上限) 同
   *  lastNotifyByChat 模式: 超 MAX_TRACK 淘汰最早写入条目。
   *  R54 F28: 写穿透持久化 (账号分区 KV) — 重启后经 ensureOverridesLoaded 恢复,
   *  覆盖不随进程消亡 (Y08 遗留「仅内存」销项)。 */
  setChatOverride(chatId: number, override: ChatNotifOverride): void {
    // R54 F28: 写前先加载持久化条目 (否则首次写入的全量重写会丢弃该账号既有持久化条目)
    const acct: number = TDLibService.getInstance().getActiveIndex();
    this.ensureOverridesLoaded(acct);
    const entry: ChatOverrideEntry = { chatId: chatId, acct: acct, override: override };
    this.chatOverrides.set(Notifier.overrideKey(chatId, acct), entry);
    if (this.chatOverrides.size > Notifier.MAX_TRACK) {
      const firstKey = this.chatOverrides.keys().next();
      if (!firstKey.done) {
        this.chatOverrides.delete(firstKey.value);
      }
    }
    // 写穿透持久化 (重启后经 ensureOverridesLoaded 恢复)
    this.persistChatOverrides();
  }

  /** X25: 清除会话级分组覆盖 (恢复域级/全局默认; R54 F28: 同步持久化移除) */
  clearChatOverride(chatId: number): void {
    const acct: number = TDLibService.getInstance().getActiveIndex();
    this.ensureOverridesLoaded(acct);
    if (this.chatOverrides.delete(Notifier.overrideKey(chatId, acct))) {
      this.persistChatOverrides();
    }
  }

  /** X25: 读取会话级分组覆盖 (undefined=无覆盖; 面板回显数据源;
   *  R54 F28: 首次读取前惰性加载持久化条目) */
  getChatOverride(chatId: number): ChatNotifOverride | undefined {
    const acct: number = TDLibService.getInstance().getActiveIndex();
    this.ensureOverridesLoaded(acct);
    return this.chatOverrides.get(Notifier.overrideKey(chatId, acct))?.override;
  }

  /** X25 (R53 Y08): 枚举当前活跃账号的覆盖条目 (原始 chatId + 覆盖; 面板 aboutToAppear
   *  回显数据源, 键为散列不可逆故条目内嵌 chatId)。数组顺序即 Map 写入序 (越早写入越靠前)。
   *  R54 F28: 按活跃账号过滤 (entry.acct) — 跨账号条目不串显, 与 getChatOverride 账号
   *  维度一致; 首次枚举前惰性加载持久化条目。 */
  listChatOverrides(): ChatOverrideEntry[] {
    const acct: number = TDLibService.getInstance().getActiveIndex();
    this.ensureOverridesLoaded(acct);
    const out: ChatOverrideEntry[] = [];
    const it = this.chatOverrides.values();
    let n = it.next();
    while (!n.done) {
      if (n.value.acct === acct) out.push(n.value);
      n = it.next();
    }
    return out;
  }

  /** 标记会话为 gentle (免打扰提醒) — 通知仍进通知中心, 但不弹横幅/不亮锁屏。
   *  与 mute 区别: mute 完全不通知; gentle 通知静默到达 (tdesktop "柔和提醒"音量档)。
   *  add=false 时移除 (恢复默认提醒)。 */
  setGentleChat(chatId: number, gentle: boolean): void {
    if (gentle) {
      this.gentleChats.add(chatId);
    } else {
      this.gentleChats.delete(chatId);
    }
  }

  /** 获取 overlayIcon 构建 Promise (API 23+, 品牌图标, 通知栏状态栏叠加)。
   *  已缓存 → 立即完成; 加载中 → 返回同一在途 Promise 等待其完成 (E-08 并发修复:
   *  此前 loading 标志直接 return, 并发通知不等待即继续发通知, 首条并发通知缺图标);
   *  未开始 → 发起加载。失败静默降级 (overlayIcon 留空=系统默认行为, 下次可重试)。 */
  private ensureOverlayIcon(): Promise<void> {
    if (this.overlayIconPm !== undefined) {
      return Promise.resolve();
    }
    if (this.overlayIconPromise === undefined) {
      this.overlayIconPromise = this.buildOverlayIcon();
    }
    return this.overlayIconPromise;
  }

  /** 实际构建 overlayIcon PixelMap: 从 resources/base/media/app_icon.png 读取字节 → decodeFromBuffer。
   *  结果缓存于 overlayIconPm (图标不变), 完成后清空在途 Promise 供下次重试。
   *  文档 §3.18/§阶段G: image.createImageSource 经 ImageUtil.decodeFromBuffer 单入口, 不在 Notifier 直调 */
  private async buildOverlayIcon(): Promise<void> {
    try {
      // R33 FIX-W1: getContext() → AppContext (EntryAbility 注入; 异常由 catch 静默降级)
      const ctx = AppContext.get();
      // $r('app.media.app_icon') → resourceManager.getMediaContent 取字节
      const bytes: Uint8Array = await ctx.resourceManager.getMediaContent($r('app.media.app_icon').id);
      // Uint8Array → ArrayBuffer (decodeFromBuffer 要求 ArrayBuffer)
      const ab: ArrayBuffer = bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength);
      // 经平台层 ImageUtil.decodeFromBuffer 解码 (ImageSource 内部创建并 release, 调用方只拿 PixelMap)
      this.overlayIconPm = await ImageUtil.get().decodeFromBuffer(ab, {
        desiredPixelFormat: ImageUtil.FORMAT_RGBA_8888,
        desiredSize: { width: 128, height: 128 }
      });
    } catch (e) {
      L.warn('overlayIcon 构建失败: %{public}s', JSON.stringify(e));
    } finally {
      this.overlayIconPromise = undefined;
    }
  }

  /** 从 TDLib 加载分域通知设置 (登录后调用; 失败静默降级为全开)。
   *  R53 Y07: 按当前活跃账号写入复合键缓存 (账号各自独立); 切号时
   *  resetForAccountSwitch 顺带重拉, 后台账号分域缓存由 primeScopeFor 补齐 */
  loadScopeSettings(): void {
    const acct: number = TDLibService.getInstance().getActiveIndex();
    const keys: string[] = ['private', 'group', 'channel'];
    // 群/频道域类型名按 td_api.tl:3313,3316 (非 ScopeSupergroupChats/ScopeChannels)
    const tdScopes: string[] = [
      'notificationSettingsScopePrivateChats',
      'notificationSettingsScopeGroupChats',
      'notificationSettingsScopeChannelChats',
    ];
    for (let i = 0; i < keys.length; i++) {
      const key = keys[i];
      const tdScope = tdScopes[i];
      TDLibService.getInstance().getScopeNotificationSettings(tdScope)
        .then((res: Record<string, Object>): void => {
          const muteFor = (res['mute_for'] as number) ?? 0;
          const preview = ((res['show_preview'] as boolean) ?? true) === true;
          this.scopeMuted.set(Notifier.scopeCacheKey(key, acct), muteFor > 0);
          this.scopePreview.set(Notifier.scopeCacheKey(key, acct), preview);
          // R49 F92 (B06-02): 域级@提及通知默认 (静音会话提及放行的域级闸门; 会话级覆盖优先)
          this.scopeMentionOff.set(Notifier.scopeCacheKey(key, acct),
            ((res['disable_mention_notifications'] as boolean) ?? false) === true);
        }).catch(() => {
          // 未登录/网络失败: 保持默认全开
        });
    }
  }

  /** TDLib 分域类型名 → 本地分域 key ('private'|'group'|'channel'); 未知返回空串 */
  private static scopeKeyOf(tdScope: string): string {
    if (tdScope === 'notificationSettingsScopePrivateChats') return 'private';
    if (tdScope === 'notificationSettingsScopeGroupChats') return 'group';
    if (tdScope === 'notificationSettingsScopeChannelChats') return 'channel';
    return '';
  }

  /** 设置页切换后同步缓存。
   *  mentionOff 可选 (undefined=不清域级@提及默认): 设置页 setScopeNotificationSettings 载荷
   *  不含 disable_mention_notifications (TDLibService.ets:1797-1809), 面板侧刷新不得覆盖该值。
   *  R53 Y07: acct 参数 — 默认当前活跃账号; 后台账号由 onBackgroundEvent 传事件源账号 */
  updateScopeCache(scope: string, muted: boolean, preview: boolean, mentionOff?: boolean, acct: number = -1): void {
    const a: number = acct >= 0 ? acct : TDLibService.getInstance().getActiveIndex();
    const key: string = Notifier.scopeCacheKey(scope, a);
    this.scopeMuted.set(key, muted);
    this.scopePreview.set(key, preview);
    if (mentionOff !== undefined) {
      this.scopeMentionOff.set(key, mentionOff);
    }
  }

  /** R49 F92 (A25 P3-25-1): updateScopeNotificationSettings 事件消费 — 分域缓存跨端/跨入口刷新。
   *  TDLib 在 ①本端 setScopeNotificationSettings 回包、②服务端 updateNotifySettings 推送
   *  (NotificationSettingsManager.cpp:836-848 on_update_scope_notify_settings, 他端修改/服务端
   *  同步均经此更新) 下发本事件; 原实现仅登录 loadScopeSettings + 面板手动 updateScopeCache,
   *  其他端修改分域设置后本端 scopeMuted/scopePreview/scopeMentionOff 过期, 直到面板再操作
   *  才自愈。R54 F25: 由本类自订阅分发 (ensureScopeEventSubscribed, 活跃账号经公开 onUpdate
   *  通道; 后台账号经 TDLibService.routeEvent → onBackgroundEvent 传事件源账号, 见 :1223)。
   *  载荷: scope: NotificationSettingsScope + notification_settings: scopeNotificationSettings
   *  (td_api.tl:10555) */
  onScopeNotificationSettingsUpdate(event: Record<string, Object>, acct: number = -1): void {
    const scopeObj = event['scope'] as Record<string, Object> | undefined;
    const ns = event['notification_settings'] as Record<string, Object> | undefined;
    if (!scopeObj || !ns) return;
    const key = Notifier.scopeKeyOf((scopeObj['@type'] as string) ?? '');
    if (key.length === 0) return;
    this.updateScopeCache(key,
      ((ns['mute_for'] as number) ?? 0) > 0,
      ((ns['show_preview'] as boolean) ?? true) === true,
      ((ns['disable_mention_notifications'] as boolean) ?? false) === true,
      acct);
  }

  /**
   * R21 25b (25-2): 服务端例外列表消费 — 返回某域下通知设置异于域默认的会话 chat_id 列表。
   * TDLib 载荷核对 (td_api.h:48365 getChatNotificationSettingsExceptions):
   * 参数 scope_ (notificationSettingsScope*) + compare_sound_ (bool);
   * 返回 chats (td_api.h:7423: total_count_ int32 + chat_ids_ array<int53>)。
   * compare_sound=false: 比较静音/预览等设置但不比较声音, 与 PC 例外列表语义一致。
   * 失败静默返回空列表 (未登录/网络失败, 设置页按空展示)。
   */
  async getChatNotificationSettingsExceptions(scope: string, compareSound: boolean = false): Promise<number[]> {
    try {
      const scopeObj: Record<string, Object> = { '@type': scope };
      const res = await TDLibService.getInstance().send('getChatNotificationSettingsExceptions', {
        'scope': scopeObj,
        'compare_sound': compareSound,
      });
      const ids = res['chat_ids'] as number[] | undefined;
      return ids !== undefined ? ids : [];
    } catch (e) {
      return [];
    }
  }

  /**
   * R21 25b (25-2): 例外会话标题解析 — Dialogs 缓存优先 (会话已载入), miss 走
   * getChat 拉取 (TDLibService.getChat 封装); 失败返回空串 (调用方过滤展示)。
   */
  async getExceptionChatTitle(chatId: number): Promise<string> {
    const dlg = Dialogs.getInstance().getById(chatId);
    if (dlg !== undefined && dlg.title.length > 0) {
      return dlg.title;
    }
    try {
      const chat = await TDLibService.getInstance().getChat(chatId);
      const t = chat['title'];
      return typeof t === 'string' ? t : '';
    } catch (e) {
      return '';
    }
  }

  // ==================== R53 Y07: 安静时段账号分区读写 (面板/发布单源) ====================
  // 面板不再直读 AppConfig 旧全局键 (NotificationsPanel.KEY_QUIET_* 已删), 统一经本组
  // 访问器 — 键带账号后缀, 账号 0 回落旧全局键 (存量单账号设置不丢)。

  /** 安静时段启用 (账号分区 KV; 旧全局键回落见 kvRead) */
  isQuietEnabled(): boolean {
    const acct: number = TDLibService.getInstance().getActiveIndex();
    return Notifier.kvRead(acct, Notifier.acctKey(Notifier.KEY_QUIET_ENABLED, acct),
      Notifier.KEY_QUIET_ENABLED, 'false') === 'true';
  }

  /** 安静时段开始分钟 (0..1439; 持久值非法回落缺省 22:00) */
  getQuietStart(): number {
    return Notifier.quietMinutes(TDLibService.getInstance().getActiveIndex(),
      Notifier.KEY_QUIET_START, Notifier.QUIET_DEFAULT_START);
  }

  /** 安静时段结束分钟 (0..1439; 持久值非法回落缺省 08:00) */
  getQuietEnd(): number {
    return Notifier.quietMinutes(TDLibService.getInstance().getActiveIndex(),
      Notifier.KEY_QUIET_END, Notifier.QUIET_DEFAULT_END);
  }

  /** 安静时段启用写入 (账号分区 KV; NotificationsPanel 唯一写入入口) */
  setQuietEnabled(v: boolean): void {
    const cfg = AppConfig.getInstance();
    cfg.setPreference(Notifier.acctKey(Notifier.KEY_QUIET_ENABLED,
      TDLibService.getInstance().getActiveIndex()), v ? 'true' : 'false');
  }

  /** 安静时段开始分钟写入 (账号分区 KV) */
  setQuietStart(minutes: number): void {
    AppConfig.getInstance().setPreference(Notifier.acctKey(Notifier.KEY_QUIET_START,
      TDLibService.getInstance().getActiveIndex()), String(minutes));
  }

  /** 安静时段结束分钟写入 (账号分区 KV) */
  setQuietEnd(minutes: number): void {
    AppConfig.getInstance().setPreference(Notifier.acctKey(Notifier.KEY_QUIET_END,
      TDLibService.getInstance().getActiveIndex()), String(minutes));
  }

  /** 安静时段预设档写入 (起止同写, 账号分区 KV; 面板预设按钮用) */
  setQuietRange(start: number, end: number): void {
    const cfg = AppConfig.getInstance();
    const acct: number = TDLibService.getInstance().getActiveIndex();
    cfg.setPreference(Notifier.acctKey(Notifier.KEY_QUIET_START, acct), String(start));
    cfg.setPreference(Notifier.acctKey(Notifier.KEY_QUIET_END, acct), String(end));
  }

  /** 分钟制读取并钳制 (持久值非法回落缺省; 供 getQuietStart/End 与时段判定共用) */
  private static quietMinutes(acct: number, prefix: string, def: number): number {
    const v = Number(Notifier.kvRead(acct, Notifier.acctKey(prefix, acct), prefix, String(def)));
    return (v >= 0 && v < 1440) ? v : def;
  }

  /** 安静时段判定 (活跃账号) — isInQuietWindow 单源 (R54 F24: 收敛 NotificationsPanel 双实现,
   *  面板/发布侧统一委托本方法, 跨天/时钟逻辑不再双份维护)。
   *  启用且当前分钟落在时段内 → true (调用方跳过发布)。分钟制比较, 时区/跨天简单处理。
   *  跨天: 结束<开始 视为次日 (如 22:00→08:00 为昨晚 22:00 至今日 08:00);
   *  开始==结束 视为全天静音。持久值非法 (非 0..1439) 回落缺省 22:00-08:00。
   *  消费方: Notifier.notifyChatMessage/notifyIncomingCall (发布前按同组键跳过通知);
   *  NotificationsPanel.toggleQuiet (启用时 toast 判定) 与 QuietHoursCard inQuietNow
   *  (时段提示, 委托调用本方法, 见 R54 F24)。 */
  isInQuietWindow(): boolean {
    return this.isInQuietWindowOf(TDLibService.getInstance().getActiveIndex());
  }

  /** 安静时段判定 (事件源账号维度 — 后台扇出按后台账号自己的安静时段过滤) */
  private isInQuietWindowOf(acct: number): boolean {
    const cfg = AppConfig.getInstance();
    if (Notifier.kvRead(acct, Notifier.acctKey(Notifier.KEY_QUIET_ENABLED, acct),
      Notifier.KEY_QUIET_ENABLED, 'false') !== 'true') return false;
    const s = Notifier.quietMinutes(acct, Notifier.KEY_QUIET_START, Notifier.QUIET_DEFAULT_START);
    const e = Notifier.quietMinutes(acct, Notifier.KEY_QUIET_END, Notifier.QUIET_DEFAULT_END);
    const d = new Date();
    const nowMin = d.getHours() * 60 + d.getMinutes();
    if (s === e) return true;
    if (e > s) return nowMin >= s && nowMin < e;
    return nowMin >= s || nowMin < e;
  }

  /** 新消息本地通知。节流: 同一 (账号, chatId) 10 秒内只发一条, 防止消息风暴刷屏通知栏。
   *  muted=true 时直接跳过 (会话已静音); scope 域静音/预览按服务端设置执行。
   *  X25 (R52 通知分组): per-chat 分组覆盖 (chatOverrides, 见模块级 ChatNotifOverride) 消费 —
   *  会话显式覆盖 (muted/soundMode/contentLevel) 优先于本参数/域级默认; 无覆盖行为同旧版。
   *  mention=true (R49 F92 B06-02): @提及消息放行 muted/scopeMuted — PC/安卓静音会话内
   *  提及仍通知 (TDLib mention 通知组独立于 mute, MessagesManager.cpp); disable_mention_
   *  notifications 闸门在下方消费 (会话级显式覆盖 > 域级默认, 缓存外会话按域级)。
   *  chatId 非 0 时通知点击 → 打开应用并跳转该会话 (EntryAbility onNewWant 消费;
   *  私聊正/群频道负均跳转, 仅 0=未绑定会话不跳)。
   *  NotificationSlot(IM渠道) + groupName 分组 + actionButton(快捷回复/已读)。
   *  messageId 参数 → 通知点击跳转到具体消息。
   *  isSecret=true → 密聊/逐条自毁 (TTL) 消息: 正文强制脱敏为"新密聊消息",
   *  不携带消息内容 (与 scopePreview 预览开关独立, 密聊内容永不进通知, tdesktop 语义);
   *  默认 false 时按会话类型自查: chatTypeSecret 会话同样强制脱敏。
   *  acct (R53 Y07): 事件源账号序号 — 后台扇出 (onBackgroundEvent → fanoutNewMessage)
   *  传后台账号; 缺省/负数回落活跃账号 (History 等活跃路径行为不变)。内部按 srcAcct
   *  取分域设置/铃声/安静时段/通知 id/节流键/wantAgent 归属, 会话级数据 (Dialogs 缓存
   *  仅活跃账号) 在 acct 非活跃时跳过查表 (密聊自查/提及默认回落域级)。 */
  async notifyChatMessage(title: string, text: string, chatId: number = 0, muted: boolean = false, scope: string = 'private', messageId: number = 0, serviceAction: string = '', isSecret: boolean = false, mention: boolean = false, acct: number = -1): Promise<void> {
    if (!this.enabled) return;
    // R53 Y07: 事件源账号解析 — 后台扇出传显式 acct, 活跃路径回落当前活跃账号
    const srcAcct: number = acct >= 0 ? acct : TDLibService.getInstance().getActiveIndex();
    const isActiveAcct: boolean = srcAcct === TDLibService.getInstance().getActiveIndex();
    // X25 (R52 通知分组): per-chat 分组覆盖消费 — 会话显式覆盖优先于调用方参数与域级默认
    // (覆盖定义见模块级 ChatNotifOverride): muted=true=本会话静音; muted=false=放行通知
    // (即使域级静音, tdesktop 例外语义); 无覆盖回落调用方参数 (Dialogs isMuted) + 域级默认。
    // R53 Y08: 键经 overrideKey 派生读取 (F011 键带账号维度后, 原裸 chatId 查表必 miss,
    // 覆盖永不生效 — 与 setChatOverride 写侧一致); 条目值含原始 chatId 的 override 字段。
    // R53 Y07: 后台扇出按事件源账号取覆盖 (overrideKey 带 acct 号位)
    // R54 F28: 事件源账号覆盖惰性加载 — 后台账号首次发布前从 KV 恢复 (幂等, 热路径 O(1))
    if (chatId !== 0) this.ensureOverridesLoaded(srcAcct);
    const chatOv = chatId !== 0 ? this.chatOverrides.get(Notifier.overrideKey(chatId, srcAcct))?.override : undefined;
    if (chatOv !== undefined && chatOv.muted !== undefined) {
      // B06-02 (R49 F92): @提及放行静音 — mention=true 跳过静音早退 (PC/安卓语义)
      if (chatOv.muted && !mention) return;
    } else {
      // B06-02 (R49 F92): @提及放行静音 — mention=true 跳过会话级/域级静音早退 (PC/安卓语义)
      if (muted && !mention) return;
      // 域级静音跳过 (账号维度缓存); 关闭预览时内容脱敏
      if (this.scopeMuted.get(Notifier.scopeCacheKey(scope, srcAcct)) === true && !mention) return;
    }
    // B06-02 (R49 F92): disable_mention_notifications 闸门 — 会话级显式覆盖 > 域级默认。
    // · 会话在缓存且显式覆盖 (use_default=false): 以会话 disableMentionNotifications 为准
    //   (TDLib 合并语义 is_dialog_mention_notifications_disabled, MessagesManager.cpp:16491);
    // · 其余 (会话不在缓存 / 沿用域默认): 按域级 scopeMentionOff (loadScopeSettings /
    //   updateScopeNotificationSettings 事件刷新);
    // · 非提及消息恒不触发 (mention=false), 行为与旧版一致。
    // R53 Y07: 会话级查表仅活跃账号有效 (Dialogs 缓存按活跃账号); 后台扇出回落域级默认
    if (mention) {
      let mentionOff = this.scopeMentionOff.get(Notifier.scopeCacheKey(scope, srcAcct)) === true;
      if (chatId !== 0 && isActiveAcct) {
        const dlg = Dialogs.getInstance().getById(chatId);
        if (dlg !== undefined && dlg.useDefaultDisableMentionNotifications === false) {
          mentionOff = dlg.disableMentionNotifications === true;
        }
      }
      if (mentionOff) return;
    }
    // 通知开关消费 — 事件通知 (serviceAction 非空: 加群/入群等服务消息) 按
    // notifEventsEnabled 过滤; 例外: 目标会话所在域例外关闭 (notifException*=false) → 本地静音跳过
    // (AppConfig 结构字段为全局语义, 多账号共用; R53 Y07 分区范围见 status-Y07)
    const cfg = AppConfig.getInstance();
    if (serviceAction.length > 0 && !cfg.notifEventsEnabled) return;
    if ((scope === 'private' && !cfg.notifExceptionPrivate)
      || (scope === 'group' && !cfg.notifExceptionGroup)
      || (scope === 'channel' && !cfg.notifExceptionChannel)) {
      return;
    }
    // 安静时段 — 启用且当前处于时段内则跳过发布 (按事件源账号时段判定;
    // 位于 enabled/muted/scopeMuted/serviceAction/例外 之后、节流之前, 时段内不更新节流表)
    if (this.isInQuietWindowOf(srcAcct)) return;
    // 22-5 (R11): 密聊通知去预览收敛 — 密聊 (chatTypeSecret) 会话通知永不携带正文,
    // 强制脱敏为"新密聊消息" (与 scopePreview 预览开关独立: 预览开也不带正文, tdesktop 语义)。
    // 会话级判定走 Dialogs 缓存 (tdChatToTGDialog 映射 chatTypeSecret→ChatType.Secret,
    // 密聊会话在 dialogs 主列表); 缓存未命中 (会话未载入) 时保守降级为普通分支, 不臆断。
    // 消息级逐条自毁 (self_destruct, 普通私聊 TTL 消息) 由调用方按 tgMsg.ttl>0 传 isSecret=true
    // (mapper/Media.ets:1465 self_destruct_in→ttl); History.ets:2437 调用点联动见 report-R11-fix-22-5.
    // R53 Y07: 密聊会话自查仅活跃账号有效 (Dialogs 缓存按活跃账号); 后台扇出仅消息级 ttl 判定
    if (!isSecret && chatId !== 0 && isActiveAcct) {
      const dlg = Dialogs.getInstance().getById(chatId);
      isSecret = dlg !== undefined && dlg.chatType === ChatType.Secret;
    }
    let body = text;
    let notifTitle = title;
    // R21 25b (25-4): 显示内容三档 — 0=关 (标题=应用名, 正文=新消息, 不携带会话名/内容;
    // 服务端无对应字段, 纯本地显示语义) / 1=仅名称 (标题=会话名, 正文=新消息) / 2=预览 (正文=消息内容)。
    // 服务端 show_preview=false 为兜底 (档位 0/1 均写 false), 见 getContentLevel。
    // X25: per-chat 覆盖 contentLevel 优先 (未覆盖回落域级 getContentLevel)。
    // R53 Y07: 域级档按事件源账号读取 (contentLevelOf)
    const contentLevel = (chatOv !== undefined && chatOv.contentLevel !== undefined)
      ? chatOv.contentLevel
      : this.contentLevelOf(scope, srcAcct);
    if (isSecret) {
      body = rs('notif_new_secret', '新密聊消息');
    } else if (contentLevel === Notifier.CONTENT_OFF) {
      notifTitle = 'TGOH';
      body = rs('notif_new_message', '新消息');
    } else if (contentLevel === Notifier.CONTENT_NAME_ONLY || this.scopePreview.get(Notifier.scopeCacheKey(scope, srcAcct)) === false) {
      body = rs('notif_new_message', '新消息');
    }
    // R29 41-8 (R28-L3 A 档): 应用锁联动 — 锁定时 (appLocked) 通知内容全脱敏:
    // 标题=应用名, 正文=新消息 (会话名/内容均不携带; 比 CONTENT_OFF 档更强, 与锁屏
    // 隐藏开关 notifLockScreenHide (系统锁屏显隐) 独立, 本判定管应用锁期间的机密性)
    if (cfg.appLocked) {
      notifTitle = 'TGOH';
      body = rs('notif_new_message', '新消息');
    }
    // 锁屏/横幅两态: 鸿蒙横幅与锁屏通知文本同源 (NotificationRequest.content.normal.text),
    // 正文脱敏后两态均不携带消息内容, 无需额外 flags (lockScreenEnabled/bannerEnabled 只控制显隐)
    const now = Math.floor(Date.now() / 1000);
    // R53 Y07: 节流键含账号限定 (throttleKey) — 后台扇出与活跃账号同 chatId 互不节流
    const tkey: string = Notifier.throttleKey(chatId, srcAcct);
    const last = this.lastNotifyByChat.get(tkey) ?? 0;
    if (now - last < Notifier.THROTTLE_SEC) return;
    this.lastNotifyByChat.set(tkey, now);
    // 上限保护: 防止 Map 无限增长 (质量红线 5: Map 必须有上限)
    if (this.lastNotifyByChat.size > Notifier.MAX_TRACK) {
      const firstKey = this.lastNotifyByChat.keys().next();
      if (!firstKey.done) {
        this.lastNotifyByChat.delete(firstKey.value);
      }
    }
    // 一次性创建 IM 消息 Slot (按会话分组, 横幅级别)
    await this.ensureImSlot();
    // 异步构建 overlayIcon 品牌图标 (首次通知触发, 后续缓存复用)
    await this.ensureOverlayIcon();
    try {
      const req: notificationManager.NotificationRequest = {
        // 通知 id 一律按 chatId 派生 (群/频道负 chatId 也有独立 id, 不再共用单 id 互相覆盖);
        // chatId=0 匿名通知走保留尾段 (2147000000+ 账号*1000, 与 hash 派生段 10000-2146999999
        // 及来电段 2000..9999 (每账号 1000 槽) 均不重叠 — 原 1001+账号*100000 落点会进入 hash 派生段)
        // R53 Y07: 通知 id 按事件源账号号位 (后台扇出与活跃账号同 chatId 不互覆)
        id: chatId !== 0 ? Notifier.notifyId(chatId, srcAcct) : (2147000000 + srcAcct * 1000),
        // X25: 通知渠道分组 — groupName 按会话分组 (系统通知中心折叠维度: 同会话多条通知
        // 折叠为一组, 点开组内每条仍可独立跳转/操作; SDK NotificationRequest 无 groupKey
        // 字段, 同组须各条 groupName 一致 — 本端每条均按 chatId 派生, 跨端通知不参与分组)。
        // chatId=0 匿名通知 (无会话归属) 统一归默认组, 不参与会话折叠。
        // R54 F28: 分组名资源化 — 会话组名 = CHAT_GROUP_PREFIX + chatId 机器键: 分组契约
        // 要求同组各条字符串恒定一致, 前缀资源化会在切换语言时分裂在途分组, 且折叠组展示
        // 名取组内最新通知内容标题 (会话名, 已本地化), 前缀非展示文案故保持机器键;
        // 匿名组名经 rs(notif_group_default) 本地化 (通知中心折叠摘要可见, i18n-keys.md 登记)。
        groupName: chatId !== 0 ? (Notifier.CHAT_GROUP_PREFIX + chatId) : rs('notif_group_default', '通知'),
        // notificationSlotType: API 11+ 替代已废弃的 slotType
        notificationSlotType: notificationManager.SlotType.SOCIAL_COMMUNICATION,
        content: {
          notificationContentType: notificationManager.ContentType.NOTIFICATION_CONTENT_BASIC_TEXT,
          normal: {
            title: notifTitle,
            text: body.length > 80 ? body.substring(0, 80) + '…' : body,
          },
        },
      };
      // overlayIcon (API 23+, 仅 SOCIAL_COMMUNICATION slot 生效, 状态栏叠加品牌图标)
      if (this.isApi23Plus() && this.overlayIconPm !== undefined) {
        req.overlayIcon = this.overlayIconPm;
      }
      // 铃声/flags 消费 (R21 25b 重构, 字面量分支保持 NotificationFlags 结构推断, 与旧分支同构):
      // · soundOff: 全局声音关 (notifSoundEnabled=false) 或域级铃声档"静音" (mode='off') → soundEnabled TYPE_CLOSE
      // · gentle: 会话级 setGentleChat 或域级铃声档"柔和" (mode='gentle') → banner+lock TYPE_CLOSE (API 26+,
      //   非 26+ 无此字段保持响铃, 与旧 gentle 分支语义一致)
      // · lockHide: 全局"锁屏隐藏内容" (25-4) → lockScreenEnabled TYPE_CLOSE (API 26+)
      // bannerEnabled/lockScreenEnabled @since 26.0.0 (API 22~25 字段静默无效);
      // 声音开关关闭时同样不应用自定义铃声 (仅响铃路径生效)
      // X25: per-chat 覆盖 soundMode 优先 (未覆盖回落域级 getScopeSoundMode)。
      // R53 Y07: 域级铃声档按事件源账号读取 (scopeSoundModeOf)
      const scopeSoundMode = (chatOv !== undefined && chatOv.soundMode !== undefined)
        ? chatOv.soundMode
        : this.scopeSoundModeOf(scope, srcAcct);
      const soundOff = !cfg.notifSoundEnabled || scopeSoundMode === 'off';
      // 群/频道 chatId 恒为负, 仅 0 视为未打开 (chatId>0 会让群/频道柔和铃声永不生效)
      const gentleChat = chatId !== 0 && this.gentleChats.has(chatId);
      const gentleScope = scopeSoundMode === 'gentle';
      const lockHide = this.lockHideOf(srcAcct);
      if (soundOff && (gentleScope || gentleChat)) {
        req.notificationFlags = this.isApi26Plus()
          ? { soundEnabled: FLAG_STATUS_CLOSE, bannerEnabled: FLAG_STATUS_CLOSE, lockScreenEnabled: FLAG_STATUS_CLOSE }
          : { soundEnabled: FLAG_STATUS_CLOSE };
      } else if (soundOff) {
        req.notificationFlags = lockHide && this.isApi26Plus()
          ? { soundEnabled: FLAG_STATUS_CLOSE, lockScreenEnabled: FLAG_STATUS_CLOSE }
          : { soundEnabled: FLAG_STATUS_CLOSE };
      } else if (gentleScope || gentleChat) {
        if (this.isApi26Plus()) {
          req.notificationFlags = { bannerEnabled: FLAG_STATUS_CLOSE, lockScreenEnabled: FLAG_STATUS_CLOSE };
        }
      } else if (lockHide) {
        if (this.isApi26Plus()) {
          req.notificationFlags = { lockScreenEnabled: FLAG_STATUS_CLOSE };
        }
      }
      // R22 FIX-30-2b: 生效铃声解析 — 域级自定义档 (rawfile 文件名) 优先于全局铃声
      // (getGlobalSound, KV 单源); 全局为空 (系统默认) 不设置 sound 字段, 通知走 slot 默认音。
      // R53 Y07: 全局铃声按事件源账号读取 (globalSoundOf)
      const scopeSoundCustom = scopeSoundMode !== 'default' && scopeSoundMode !== 'gentle' && scopeSoundMode !== 'off';
      const effSound = scopeSoundCustom ? scopeSoundMode : this.globalSoundOf(srcAcct);
      if (!soundOff && effSound.length > 0) {
        req.sound = effSound;
      }
      if (chatId !== 0) {
        try {
          // R33 FIX-W1: getContext() → AppContext (EntryAbility 注入; 异常由 catch 降级纯通知)
          const ctx = AppContext.get();
          const info: wantAgent.WantAgentInfo = {
            wants: [
              {
                bundleName: ctx.applicationInfo.name,
                abilityName: 'EntryAbility',
                // R53 F011 (45-e2e-flow): 载荷携带归属账号 — 后台号收到消息发布通知时, 点击须
                // 先切回归属账号再开会话 (WantDispatcher.processWant 消费, accountIndex 优先于
                // chatId 生效, 键名与 onSaveState 崩溃恢复链一致); 缺省时活跃账号打开错账号
                // chatId 会话 (不存在/空会话/串号); R53 Y07: 归属账号 = 事件源账号 (后台扇出)
                parameters: { 'chatId': chatId, 'messageId': messageId, 'accountIndex': srcAcct },
              },
            ],
            actionType: wantAgent.OperationType.START_ABILITY,
            // requestCode 混合哈希派生 (与 notifyId 同源散列): 原 |chatId|%10000 使相差
            // 1 万的会话共享 requestCode (与通知 id 碰撞同源); wantAgent 以
            // (requestCode, want) 共同标识 (同码异 want 互不覆盖, 官方语义),
            // 段重叠仅为命名, 无功能耦合; 回复/已读按钮 +50000/+60000 保持
            // 同一通知内三码互异
            requestCode: 10000 + (Notifier.hashChat(chatId) % 100000000),
          };
          req.wantAgent = await wantAgent.getWantAgent(info);
          // 快捷回复按钮 (通知栏直接输入文字回复)
          // wantAgent 必须用 START_ABILITY 回 UIAbility (SEND_COMMON_EVENT 无订阅者会石沉大海)
          // NotificationActionButton 合法字段: title/wantAgent/userInput{inputKey} (无 autoCancel/userInputs)
          req.actionButtons = [
            {
              title: rs('reply', '回复'),
              userInput: { inputKey: 'reply_text' },
              wantAgent: await wantAgent.getWantAgent({
                wants: [{
                  bundleName: ctx.applicationInfo.name,
                  abilityName: 'EntryAbility',
                  // R53 F011: 同主体通知 — 回复也须在归属账号上下文执行 (WantDispatcher 先切号后 quickReply);
                  // R53 Y07: 归属账号 = 事件源账号 (后台扇出)
                  parameters: { 'chatId': chatId, 'quickReply': true, 'accountIndex': srcAcct },
                }],
                actionType: wantAgent.OperationType.START_ABILITY,
                requestCode: 10000 + (Notifier.hashChat(chatId) % 100000000) + 50000,
              }),
            },
            {
              title: rs('read', '已读'),
              wantAgent: await wantAgent.getWantAgent({
                wants: [{
                  bundleName: ctx.applicationInfo.name,
                  abilityName: 'EntryAbility',
                  // R53 F011: 同主体通知 — 已读按钮在归属账号上下文执行 (WantDispatcher 先切号后 markRead);
                  // R53 Y07: 归属账号 = 事件源账号 (后台扇出)
                  parameters: { 'chatId': chatId, 'markRead': true, 'accountIndex': srcAcct },
                }],
                actionType: wantAgent.OperationType.START_ABILITY,
                requestCode: 10000 + (Notifier.hashChat(chatId) % 100000000) + 60000,
              }),
            },
          ];
        } catch (e) {
          // actionButton 构造失败不影响通知本身 (降级为纯通知)
        }
      }
      // 官方语义: publish(req) 发布通知; 失败静默降级 — slot 未创建/创建失败时系统自动回退默认 slot,
      // 通知仍可达 (docs/pitfalls/kit-notificationkit.md §1)
      await notificationManager.publish(req);
    } catch (e) {
      // 通知失败静默降级
    }
  }

  // ==================== R53 Y07: 多账号后台扇出 (域30-5 D5 / notifFromAll 真语义) ====================
  // 数据流: TDLibService.routeEvent 对非活跃账号补分发 → 本组方法。仅维护后台账号
  // 通知侧缓存 (分域设置/会话标题) 并按事件源账号发布本地通知; 数据层 (Dialogs/History)
  // 仍按活跃账号, 后台账号 UI 数据不在此维护 (切号后由既有重载链恢复)。

  /** 后台账号会话标题缓存 (扇出通知标题数据源; 键 '<acct>|<chatId>', 上限 MAX_TRACK) */
  private bgChatTitles: Map<string, string> = new Map<string, string>();
  /** 后台账号分域设置在途拉取去重 (同账号并发消息共享一次 getScopeNotificationSettings 组) */
  private primingAccts: Set<number> = new Set<number>();

  private static bgChatKey(acct: number, chatId: number): string {
    return acct + '|' + chatId;
  }

  /** 标题缓存上限保护 (质量红线 5: Map 必须有上限; 淘汰范式同 lastNotifyByChat) */
  private trimTitles(): void {
    if (this.bgChatTitles.size <= Notifier.MAX_TRACK) return;
    const firstKey = this.bgChatTitles.keys().next();
    if (!firstKey.done) {
      this.bgChatTitles.delete(firstKey.value);
    }
  }

  /** 非活跃账号事件钩子 (TDLibService.routeEvent 分发, 每事件一次; 调用方仅活跃账号
   *  判断后转发)。闸门: isNotifyFromAll()=false 时后台账号零消费 (扇出总闸)。
   *  只处理通知侧轻量事件, 其余 @type 直接忽略 (事件风暴下开销为一次类型比较) */
  onBackgroundEvent(acct: number, event: Record<string, Object>): void {
    if (!this.isNotifyFromAll()) return;
    const t = event['@type'] as string;
    if (t === 'updateScopeNotificationSettings') {
      // 后台账号分域设置变更 (他端修改/本端写回) → 刷新该账号复合键缓存
      this.onScopeNotificationSettingsUpdate(event, acct);
      return;
    }
    if (t === 'updateChatTitle') {
      // 后台账号会话标题变更 → 标题缓存更新 (扇出通知标题数据源)
      const chatId: number = Number(event['chat_id'] ?? 0);
      const title: string = String(event['title'] ?? '');
      if (chatId !== 0 && title.length > 0) {
        this.bgChatTitles.set(Notifier.bgChatKey(acct, chatId), title);
        this.trimTitles();
      }
      return;
    }
    if (t === 'updateChat') {
      // 后台账号会话更新 (含标题) → 标题缓存更新 (覆盖首拉 getChat 前的窗口)
      const chatObj = event['chat'] as Record<string, Object> | undefined;
      const chatId: number = chatObj ? Number(chatObj['id'] ?? 0) : 0;
      const title: string = chatObj ? String(chatObj['title'] ?? '') : '';
      if (chatId !== 0 && title.length > 0) {
        this.bgChatTitles.set(Notifier.bgChatKey(acct, chatId), title);
        this.trimTitles();
      }
      return;
    }
    if (t === 'updateNewMessage') {
      this.fanoutNewMessage(acct, event).catch((e: Object) => {
        L.warn('后台账号 %{public}d 扇出失败: %{public}s', acct, JSON.stringify(e));
      });
      return;
    }
  }

  /** 后台账号新消息扇出: 按该账号分域设置判定 → 本地通知 (标题=会话名, 正文=消息文本)。
   *  - 域判定: 标题缓存 miss 时经 getChat 顺带解析会话类型 (私聊/群组/频道);
   *    getChat 失败回落 chatId 符号粗判 (负=group);
   *  - 分域设置缓存未加载 (本进程内未活跃过) → 先 primeScopeFor 拉取 (在途去重);
   *  - 会话级静音/提及默认/密聊自查 (Dialogs 缓存仅活跃账号) 不判定 —
   *    与活跃路径的差异登记 status-Y07 遗留; 点击通知经 accountIndex 归位会话;
   *  - 发布复用 notifyChatMessage(acct) — 通知 id/节流/铃声/安静时段/wantAgent 均按事件源账号 */
  private async fanoutNewMessage(acct: number, event: Record<string, Object>): Promise<void> {
    const client = TDLibService.getInstance().getAccount(acct);
    if (!client || client.authState !== TDAuthState.Ready) return;
    const msgObj = event['message'] as Record<string, Object> | undefined;
    if (!msgObj) return;
    const chatId: number = Number(msgObj['chat_id'] ?? 0);
    if (chatId === 0) return;
    if (msgObj['is_outgoing'] === true) return;
    const tg: TGMessage = tdMessageToTGMessage(msgObj, chatId);
    if (tg.isOutgoing) return;
    // 会话类型/标题解析: 缓存 miss → getChat (本地库常驻, 3s 上限防离线挂起)
    let scope: string = chatId < 0 ? 'group' : 'private';
    let title: string = this.bgChatTitles.get(Notifier.bgChatKey(acct, chatId)) ?? '';
    if (title.length === 0) {
      try {
        const chat: Record<string, Object> = await client.send('getChat', { 'chat_id': chatId }, 3000);
        const typeObj = chat['type'] as Record<string, Object> | undefined;
        if (typeObj) {
          const tt: string = (typeObj['@type'] as string) ?? '';
          if (tt === 'chatTypeChannel' || (tt === 'chatTypeSupergroup' && typeObj['is_channel'] === true)) {
            scope = 'channel';
          } else if (tt === 'chatTypeBasicGroup' || tt === 'chatTypeSupergroup') {
            scope = 'group';
          }
        }
        const t2: string = String(chat['title'] ?? '');
        if (t2.length > 0) {
          title = t2;
          this.bgChatTitles.set(Notifier.bgChatKey(acct, chatId), t2);
          this.trimTitles();
        }
      } catch (e) {
        // getChat 失败: 标题回落通用文案, 域按符号粗判 (通知仍发布, 点击经 accountIndex 归位)
      }
    }
    // 分域设置: 该账号该域未加载 → 先拉取 (在途去重; 失败回落默认=不静音)
    if (!this.scopeMuted.has(Notifier.scopeCacheKey(scope, acct))) {
      await this.primeScopeFor(acct);
    }
    if (this.scopeMuted.get(Notifier.scopeCacheKey(scope, acct)) === true) return;
    if (title.length === 0) title = 'TGOH';
    // 正文: 同 History.notifyIncomingMessage 回落链 (文本/媒体占位; 群/频道发送者前缀
    // 需用户缓存, 后台扇出不拼 — 差异见 status-Y07 遗留)
    let text: string = tg.text;
    if (text.length === 0) {
      if (tg.mediaCaption.length > 0) {
        text = rs('placeholder_image', '[图]') + ' ' + tg.mediaCaption;
      } else if (tg.mediaFileName.length > 0) {
        text = rs('placeholder_file', '[文件]') + ' ' + tg.mediaFileName;
      } else {
        text = '[' + mediaTypeLabel(tg.mediaType) + ']';
      }
    }
    await this.notifyChatMessage(title, text, chatId, false, scope, tg.id, tg.serviceAction,
      tg.ttl > 0, tg.containsMention === true, acct);
  }

  /** 后台账号分域设置拉取 (扇出判定数据源; 在途去重, 单域失败静默回落默认=不静音。
   *  仅后台账号需要 — 活跃账号由 loadScopeSettings/updateScopeNotificationSettings 维护) */
  private async primeScopeFor(acct: number): Promise<void> {
    if (this.primingAccts.has(acct)) return;
    const client = TDLibService.getInstance().getAccount(acct);
    if (!client) return;
    this.primingAccts.add(acct);
    try {
      const scopes: string[][] = [
        ['private', 'notificationSettingsScopePrivateChats'],
        ['group', 'notificationSettingsScopeGroupChats'],
        ['channel', 'notificationSettingsScopeChannelChats'],
      ];
      for (let i = 0; i < scopes.length; i++) {
        const key: string = scopes[i][0];
        const tdScope: string = scopes[i][1];
        try {
          // R32 C7 范式: 内联对象字面量须对应显式类型 (arkts-no-untyped-obj-literals)
          const scopeObj: Record<string, Object> = { '@type': tdScope };
          const res: Record<string, Object> = await client.send(
            'getScopeNotificationSettings', { 'scope': scopeObj }, 5000);
          const muteFor: number = Number(res['mute_for'] ?? 0);
          const preview: boolean = (res['show_preview'] as boolean) ?? true;
          this.updateScopeCache(key, muteFor > 0, preview === true, undefined, acct);
        } catch (e) {
          // 单域拉取失败静默 (保持默认)
        }
      }
    } finally {
      this.primingAccts.delete(acct);
    }
  }

  /** 一次性创建 IM 消息 Slot (SOCIAL_COMMUNICATION 类型, 高优先级横幅) */
  private slotReady: boolean = false;
  private async ensureImSlot(): Promise<void> {
    if (this.slotReady) return;
    try {
      // 官方语义: addSlot(SlotType) 注册通知槽 (SOCIAL_COMMUNICATION=IM 会话, 高优先级横幅);
      // 失败可忽略 — 未注册 slot 时 publish 自动用默认 slot (docs/pitfalls/kit-notificationkit.md §1)
      await notificationManager.addSlot(notificationManager.SlotType.SOCIAL_COMMUNICATION);
      // 仅在 addSlot 成功后置位; 失败保留 false, 下次调用可重试
      this.slotReady = true;
    } catch (e) {
      // Slot 创建失败静默 (后续 publish 会自动用默认 slot)
    }
  }

  /**
   * 来电通知 (应用后台/未打开通话页时提醒)。
   * 点击通知打开通话页; 附"接听/拒绝"操作按钮 (START_ABILITY 带 callAction 参数,
   * EntryAbility.onNewWant 消费后转发 CallController)。
   */
  async notifyIncomingCall(peerId: number, peerName: string, isVideo: boolean): Promise<void> {
    if (!this.enabled) return;
    // 安静时段 — 来电通知按静音处理, 取"时段内跳过发布"。
    // 取舍说明: 来电规范语义为静音提醒 (不跳过, 防漏接), 但安静时段 UI 文案为"不发出通知",
    // 与消息通知行为保持一致取跳过; 若后续要保留来电提醒仅静音, 改此处于时段内
    // 设置 soundEnabled=TYPE_CLOSE 而非 return 即可 (结构同下方 notifSoundEnabled 分支)。
    if (this.isInQuietWindow()) return;
    await this.ensureImSlot();
    await this.ensureOverlayIcon();
    try {
      // R33 FIX-W1: getContext() → AppContext (EntryAbility 注入; 异常由 catch 静默降级)
      const ctx = AppContext.get();
      // R29 41-8: 应用锁期间来电通知不携带对方名称 (标题=通话类型, 防锁定时泄露联系人)
      const peerLocked = AppConfig.getInstance().appLocked;
      const req: notificationManager.NotificationRequest = {
        id: Notifier.incomingCallId(peerId),
        notificationSlotType: notificationManager.SlotType.SOCIAL_COMMUNICATION,
        content: {
          notificationContentType: notificationManager.ContentType.NOTIFICATION_CONTENT_BASIC_TEXT,
          normal: {
            title: (isVideo ? rs('video_call', '📹 视频通话') : rs('voice_call', '📞 语音通话')) + (peerLocked ? '' : ' · ' + peerName),
            text: rs('notif_call_answer_hint', '接听或拒绝来电'),
          },
        },
      };
      if (this.isApi23Plus() && this.overlayIconPm !== undefined) {
        req.overlayIcon = this.overlayIconPm;
      }
      // 声音开关 — notifSoundEnabled=false 时来电通知静音 (soundEnabled TYPE_CLOSE 全版本可用)
      if (!AppConfig.getInstance().notifSoundEnabled) {
        req.notificationFlags = { soundEnabled: FLAG_STATUS_CLOSE };
      }
      req.wantAgent = await wantAgent.getWantAgent({
        wants: [{
          bundleName: ctx.applicationInfo.name,
          abilityName: 'EntryAbility',
          parameters: { 'callOpen': true, 'peerId': peerId, 'peerName': peerName, 'isVideo': isVideo },
        }],
        actionType: wantAgent.OperationType.START_ABILITY,
        // 来电 requestCode 保持 70000/71000/72000 段式 — 与 LiveViewService
        // (73000/74000 段) 为跨文件协同约定; 单路通话并发≤1, peerId%1000 实际
        // 碰撞面小, 不随消息按钮迁移散列 (段式重排需两文件协同, 见跨文件轮);
        // 槽位经 mod1000 归一 — 负 peerId 取模为负会跌破 70000 段下界 (R53 F011)
        requestCode: 70000 + Notifier.mod1000(peerId),
      });
      req.actionButtons = [
        {
          title: rs('call_answer', '接听'),
          wantAgent: await wantAgent.getWantAgent({
            wants: [{
              bundleName: ctx.applicationInfo.name,
              abilityName: 'EntryAbility',
              parameters: { 'callAction': 'accept', 'peerId': peerId, 'peerName': peerName, 'isVideo': isVideo },
            }],
            actionType: wantAgent.OperationType.START_ABILITY,
            requestCode: 71000 + Notifier.mod1000(peerId),
          }),
        },
        {
          title: rs('call_decline', '拒绝'),
          wantAgent: await wantAgent.getWantAgent({
            wants: [{
              bundleName: ctx.applicationInfo.name,
              abilityName: 'EntryAbility',
              parameters: { 'callAction': 'reject', 'peerId': peerId, 'peerName': peerName, 'isVideo': isVideo },
            }],
            actionType: wantAgent.OperationType.START_ABILITY,
            requestCode: 72000 + Notifier.mod1000(peerId),
          }),
        },
      ];
      // 官方语义: publish(req) 发布来电通知; 失败静默降级 (同 notifyChatMessage, 见 kit-notificationkit.md §1)
      await notificationManager.publish(req);
    } catch (e) {
      // 来电通知失败静默降级
    }
  }
}

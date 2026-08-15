import { TGDialog, ChatType, TGUser, AppConfig, FileSaver } from '@tgoh/core';
import { UiStore } from '@tgoh/core'; // 打开链唯一入口 (契约 §4.2): 打开会话直调 UiStore.openChat
import { ChatFacade } from '@tgoh/core';
import { Dialogs } from '@tgoh/core';
import { History } from '@tgoh/core';
import { AvatarLoader } from '@tgoh/core';
import { MediaStore } from '@tgoh/core';
import { TDLibService } from '@tgoh/core';
import { tdUserToTGUser } from '@tgoh/core';
import { tdBoostStatusToView } from '@tgoh/core';
import { BoostStatusView } from '@tgoh/core';
import { toFileUri } from '@tgoh/utils';
import { PCAvatar } from '@tgoh/uicomponents';
import { TGVAvatar } from '@tgoh/uicomponents';
// v3 (契约 §2.2): 查看器唯一真源 — 本面板不再本地挂 MediaViewer, 只写 Session (MainWindow 根 Cover)
import { MediaViewerSession, ViewerItem } from '@tgoh/video'; // R64-V3: 查看器会话迁 @tgoh/video
import { MemberEntry, MembersDataSource, MEMBER_PAGE_SIZE } from './MembersDataSource';
import { InfoMembersSection } from './InfoMembersSection';
import { InfoPanelActions } from './InfoPanelActions';
// R49 F56 (R48 A40-P2-3): 单会话导出 — 复用 ExportService 单会话模式 (start 第三参 chatId)
import { ExportService, ExportProgress, ExportResult } from '../settings/ExportService';
import { promptAction, UIContext } from '@kit.ArkUI';
import { pasteboard } from '@kit.BasicServicesKit';
import { util } from '@kit.ArkTS'; // Base64Helper: getSecretChat.key_hash (JSON bytes=base64) → 字节
import { UserProfilePanel } from '@tgoh/uicomponents';
import { PCSwitchRow } from '@tgoh/uicomponents';
// 多账号切换事件订阅 (切号后重注册 Dialogs 监听器, 见 switchAccountCb)
import { NotificationCenter, TGEvent } from '@tgoh/core';
import { AddMemberPanel } from './AddMemberPanel';
import { ChatEditPanel } from './ChatEditPanel';
import { DiscussionLinkPanel } from './DiscussionLinkPanel';
import { ChatPermissionsPanel } from './ChatPermissionsPanel';
import { ChatInviteLinksPanel } from './ChatInviteLinksPanel';
import { EventLogPanel } from './EventLogPanel';
import { AdminRightsPanel } from './AdminRightsPanel';
import { JoinRequestsPanel } from './JoinRequestsPanel';
import { ReactionsPanel } from './ReactionsPanel';
import { ForumTopicsPanel } from './ForumTopicsPanel';
import { ChatStatsPanel } from './ChatStatsPanel';
// R55 FIX-12 (T2-1): 群组 Boost 确认弹窗 (fix-11 并行新建; @ComponentV2 + @Param 回调契约:
// onConfirm(count) / onCancel(), 全列覆盖渲染同 emojiStatusOpen/chatThemeOpen 先例)
import { BoostConfirmDialog } from './BoostConfirmDialog';
import { TransferOwnershipPanel } from './TransferOwnershipPanel';
import { SimilarChatsPanel } from './SimilarChatsPanel'; // R56 F-H3: 相似频道推荐
import { RestrictPanel } from './RestrictPanel';
import {
  SYM_BELL, SYM_CAMERA, SYM_CROWN, SYM_DOC, SYM_DOC_TEXT, SYM_EDIT, SYM_ENVELOPE, SYM_GEAR, SYM_GROUP,
  SYM_HOURGLASS, SYM_LINK, SYM_LOCK, SYM_MESSAGE, SYM_PIN, SYM_PLUS, SYM_SEARCH, SYM_STAR,
  SYM_STOP, SYM_TRASH
} from '@tgoh/uicomponents';


 /**
 * PC 风右侧详情列 (参照 tdesktop info/profile)
 * 宽屏渲染: 选中会话的头像/名称/类型/入口
 * - 群组: 成员列表 (角色徽标 + 点击弹资料 + 管理员移除成员 + 添加成员)
 * - 会话操作: 静音/置顶/清空历史/邀请链接/删除会话
 */


/** R39 FIX-05: 密聊密钥指纹 emoji 索引表 — Android EmojiData.emojiSecret (333 项)
 *  逐字移植; IdenticonActivity.java:194-215 同款算法: key_hash[16..35] 每 4 字节取
 *  低 31 位 % 333 得 5 个 emoji, 与官方客户端指纹可对拍 */
const SECRET_KEY_EMOJI: string[] = [
  '😉', '😍', '😛', '😭', '😱', '😡', '😎', '😴', '😵', '😈', '😬', '😇', '😏', '👮', '👷', '💂', '👶', '👨', '👩', '👴', '👵', '😻', '😽', '🙀', '👺', '🙈', '🙉', '🙊', '💀', '👽', '💩', '🔥', '💥', '💤', '👂', '👀', '👃', '👅', '👄', '👍', '👎', '👌', '👊', '✌', '✋', '👐', '👆', '👇', '👉', '👈', '🙏', '👏', '💪', '🚶', '🏃', '💃', '👫', '👪', '👬', '👭', '💅', '🎩', '👑', '👒', '👟', '👞', '👠', '👕', '👗', '👖', '👙', '👜', '👓', '🎀', '💄', '💛', '💙', '💜', '💚', '💍', '💎', '🐶', '🐺', '🐱',
  '🐭', '🐹', '🐰', '🐸', '🐯', '🐨', '🐻', '🐷', '🐮', '🐗', '🐴', '🐑', '🐘', '🐼', '🐧', '🐥', '🐔', '🐍', '🐢', '🐛', '🐝', '🐜', '🐞', '🐌', '🐙', '🐚', '🐟', '🐬', '🐋', '🐐', '🐊', '🐫', '🍀', '🌹', '🌻', '🍁', '🌾', '🍄', '🌵', '🌴', '🌳', '🌞', '🌚', '🌙', '🌎', '🌋', '⚡', '☔', '❄', '⛄', '🌀', '🌈', '🌊', '🎓', '🎆', '🎃', '👻', '🎅', '🎄', '🎁', '🎈', '🔮', '🎥', '📷', '💿', '💻', '☎', '📡', '📺', '📻', '🔉', '🔔', '⏳', '⏰', '⌚', '🔒', '🔑', '🔎', '💡', '🔦', '🔌', '🔋', '🚿', '🚽',
  '🔧', '🔨', '🚪', '🚬', '💣', '🔫', '🔪', '💊', '💉', '💰', '💵', '💳', '✉', '📫', '📦', '📅', '📁', '✂', '📌', '📎', '✒', '✏', '📐', '📚', '🔬', '🔭', '🎨', '🎬', '🎤', '🎧', '🎵', '🎹', '🎻', '🎺', '🎸', '👾', '🎮', '🃏', '🎲', '🎯', '🏈', '🏀', '⚽', '⚾', '🎾', '🎱', '🏉', '🎳', '🏁', '🏇', '🏆', '🏊', '🏄', '☕', '🍼', '🍺', '🍷', '🍴', '🍕', '🍔', '🍟', '🍗', '🍱', '🍚', '🍜', '🍡', '🍳', '🍞', '🍩', '🍦', '🎂', '🍰', '🍪', '🍫', '🍭', '🍯', '🍎', '🍏', '🍊', '🍋', '🍒', '🍇', '🍉', '🍓',
  '🍑', '🍌', '🍐', '🍍', '🍆', '🍅', '🌽', '🏡', '🏥', '🏦', '⛪', '🏰', '⛺', '🏭', '🗻', '🗽', '🎠', '🎡', '⛲', '🎢', '🚢', '🚤', '⚓', '🚀', '✈', '🚁', '🚂', '🚋', '🚎', '🚌', '🚙', '🚗', '🚕', '🚛', '🚨', '🚔', '🚒', '🚑', '🚲', '🚠', '🚜', '🚦', '⚠', '🚧', '⛽', '🎰', '🗿', '🎪', '🎭', '🇯🇵', '🇰🇷', '🇩🇪', '🇨🇳', '🇺🇸', '🇫🇷', '🇪🇸', '🇮🇹', '🇷🇺', '🇬🇧', '1⃣', '2⃣', '3⃣', '4⃣', '5⃣', '6⃣', '7⃣', '8⃣', '9⃣', '0⃣', '🔟', '❗', '❓', '♥', '♦', '💯', '🔗', '🔱', '🔴', '🔵', '🔶', '🔷',
];

/** R39 FIX-05: 密聊 id 偏移 — TDLib ZERO_SECRET_CHAT_ID=-2000000000000
 *  (DialogId.h:26, DialogId.cpp:90-96: chat.id = ZERO_SECRET_CHAT_ID + secretChatId,
 *  故 getSecretChat 入参 = chatId + 2000000000000) */
const SECRET_CHAT_ID_OFFSET: number = 2000000000000;

class ReportMsgIdParams {
  title: string = '';
  onSubmit: () => void = () => {};
  onCancel: () => void = () => {};
}

/** 状态贴纸下载任务 (custom_emoji_id → sticker file.id; loadStatusStickerPaths 分批下载) */
interface StatusStickerDownload {
  id: string;
  fid: number;
}

@ComponentV2
export struct InfoPanel {
  /** i18n: 按资源名取文案 (entry 资源库 base 中文/en_US 英文; 缺失回退中文字面量,
   *  动态占位经 %1$d/%1$s 由资源系统替换, 与 SettingsPanel.rs 同款) */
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
  @Event onClose: () => void = () => {};
  
  @Event onOpenSharedMedia: () => void = () => {};
  
  @Event onOpenChatSearch: () => void = () => {};
  /** 当前资料会话 (V2: @Local 持有 @ObservedV2 对象, 赋值即触发重渲染 —
   *  根治 P0-1: V1 普通字段赋值不渲染, 首次选会话时 infoTick 变化检测全等值不触发,
   *  右栏永久停在 "详情" 占位分支) */
  @Local dialog: TGDialog | undefined = undefined;
  @Local isMuted: boolean = false;
  // 48-9/48-13: 会话级通知细项开关态 (loadNotifDetails 读取; muteStories=故事静音,
  // disableMention/disablePinned=关闭提及/置顶消息通知, 与 TDLib 字段同名语义)
  @Local muteStories: boolean = false;
  @Local disableMention: boolean = false;
  @Local disablePinned: boolean = false;
  
   /**
   *  切换为消息视图后仍保留论坛身份, ⋯ 菜单"以主题查看"入口不消失) */
  private isForumChat: boolean = false;
  
  @Local viewAsTopics: boolean = false;
  @Local showMembers: boolean = false;
  @Local membersLoading: boolean = false;
  
   /**
   *  fetchMembersPage 首行 loading 守卫静默丢弃 → 置位等加载完成后补拉 (见 fetchMembersPage finally) */
  private pendingMembersReset: boolean = false;
  
  /** 成员搜索补跑待办: 在途分页/搜索会静默丢弃新搜索 (fetchMembersPage 首行 loading 守卫) →
   *  记录待办, 加载完成后补跑 (与 pendingMembersReset 互斥: 新搜索接管时作废旧清空恢复) */
  private pendingSearchQuery: string = '';
  
  /** 成员/管理员用户解析去重缓存 (userId → 在途/已完成解析 Promise; 见 resolveMemberUser) */
  private memberUserResolveCache: Map<number, Promise<TGUser | undefined>> = new Map<number, Promise<TGUser | undefined>>();
  
  private memberDs: MembersDataSource = new MembersDataSource();
  
  private memberOffset: number = 0;
  
  @Local membersHasMore: boolean = true;
  
  @Local memberQuery: string = '';
  
   /**
   *  失败置位 → 成员区显示权限提示而非空列表; 收起再展开复位重试) */
  @Local membersForbidden: boolean = false;
  
  private memberSearchTimer: number = -1;
  
  @Local memberTab: string = 'members';
  
  private adminDs: MembersDataSource = new MembersDataSource();
  
  private adminLoaded: boolean = false;
  
  @Local adminLoading: boolean = false;
  
  @Local isAdmin: boolean = false;
  
   /**
   *  判定: creator 全权恒 true (tl:2475); administrator 看 rights.can_invite_users (tl:2482/1091);
   *  普通成员 false。chat 对象无顶层 can_invite_users, 故随 getChatMember status 解析) */
  @Local canInviteUsers: boolean = false;
  
  @Local profileUser: TGUser | undefined = undefined;
  
   /**
   *  值域: '' | 'addMember' | 'chatEdit' | 'permissions' | 'reactions' | 'inviteLinks' | 'joinRequests' | 'eventLog' | 'forumTopics' | 'stats' | 'transferOwnership'
   *  注意: showMembers(L134) 是内联成员区展开切换, 非页面路由, 保持布尔。 */
  @Local infoPage: string = '';
  
  @Local adminTarget: MemberEntry | undefined = undefined;
  
  @Local restrictTarget: MemberEntry | undefined = undefined;
  
  @Local userBio: string = '';
  
  @Local headerUser: TGUser | undefined = undefined;
  // ==================== R13 33-d: 自己的 emoji 状态 (资料页设置入口) ====================
  
   /**
   *  mapper 未映射 user.emoji_status, 设置成功后重拉刷新; 空=未设置) */
  @Local myEmojiStatusId: string = '';
  
  @Local myEmojiStatusExpiration: number = 0;
  
  @Local emojiStatusOpen: boolean = false;
  
  @Local statusCandidates: string[] = [];
  
  @Local statusPaths: Map<string, string> = new Map<string, string>();
  
  @Local statusPremium: boolean = false;
  
  private statusBusy: boolean = false;
  
  private statusTgs: Set<string> = new Set<string>();

  // ==================== FIX-K7: 聊天 emoji 主题 (资料页入口 → 全列覆盖面板; 仅私聊) ====================
  /** 表情主题选择面板展开标志 (对齐 emojiStatusOpen 同款全列覆盖渲染) */
  @Local chatThemeOpen: boolean = false;
  /** 当前会话主题 emoji (chat.theme → chatThemeEmoji.name, tl:8400; 空=默认主题/未设置;
   *  chatThemeGift tl:8403 无 emoji 名, 按未设置展示) */
  @Local chatThemeName: string = '';
  // R39 FIX-05: 密聊加密密钥指纹 (getSecretChat.key_hash 解码后; 空=未加载/非 ready)
  @Local secretKeyHex: string = '';
  @Local secretKeyEmoji: string = '';
  @Local secretKeyDisplay: string = '';
  /** 可选 emoji 主题列表 (TDLibService 缓存, updateEmojiChatThemes 事件驱动; 空=事件未到/无主题) */
  @Local themeCandidates: string[] = [];
  /** 设置/清除防并发重入 */
  private themeBusy: boolean = false;
  /** 候选列表事件回调 (稳定引用供 onEmojiChatThemesChange/remove 配对, 防泄漏) */
  private themeListCb: (list: string[]) => void = (list: string[]) => {
    this.themeCandidates = list.slice();
  };
  
  @Local headerVideoPath: string = '';
  
  private reportMsgDialogId: number = 0;
  
  /** 举报消息 ID 输入框值 (reportMsgIdDialogContent builder 读取 — 契约 §3 #5: 渲染字段必须 @Local) */
  @Local reportMsgInput: string = '';
  
  private reportMsgKind: string = '';
  
  private reportMsgSgId: number = 0;
  
   /**
   *  引用不变不触发重渲染) → onChangeCb 按值变化 bump 本 tick 强制重渲染计数标签
   *  (同 HistoryPanel.chatBgTick 手法, 标签方法经参数读取建立 @State 依赖) */
  @Local infoTick: number = 0;
  
  private lastMemberCount: number = -1;
  private lastOnlineCount: number = -1;
  
  private lastDescription: string = '';
  
  private lastPinned: boolean = false;
  
  private lastPendingJoinRequests: number = -1;
  
  private lastTitle: string = '';
  
  private lastPhotoUrl: string = '';
  
  @Local myId: number = 0;
  
  private myIdRetry: number = 0;
  
  private myIdRetryTimer: number = -1;
  
  private lastInfoChatId: number = 0;
  
   /**
   *  id 相同 (同一群/频道双账号) 使重置分支被跳过 → 右栏残留旧账号数据 */
  private forceResetOnSwitch: boolean = false;

  // ==================== R49 F56 (R48 A40-P2-3): 单会话导出 (资料页入口 → ExportService 单会话模式) ====================
  /** 单会话导出进度镜像 (ExportService.start 进度回调直写; 经 openCustomDialog 覆盖层展示) */
  @Local exportChatStatus: string = 'idle';
  @Local exportChatPhase: string = '';
  @Local exportChatTitle: string = '';
  @Local exportChatMessages: number = 0;
  @Local exportChatMediaDone: number = 0;
  @Local exportChatMediaTotal: number = 0;
  @Local exportChatPath: string = '';
  @Local exportChatMessageCount: number = 0;
  /** 单会话导出进度弹窗 id (openCustomDialog; >0 = 打开中) */
  private exportChatDialogId: number = 0;
  
   /**
   *  @State 写入与 UIContext 提示经回调注入, ComposerAttach 同款回调模式 (Composer.ets:192)) */
  private actions: InfoPanelActions = new InfoPanelActions({
    isActive: (chatId: number): boolean => this.dialog !== undefined && this.dialog.id === chatId,
    showToast: (message: string): void => {
      this.getUIContext().getPromptAction().showToast({ message: message });
    },
    // 鸿蒙 API: UIContext.getPromptAction().showDialog/showActionMenu — 组件内取 UIContext 绑定上下文, 优于全局 promptAction
    // (docs/pitfalls/kit-arkui.md §4.3); 均返回 Promise, 结果 res.index 为 buttons 下标 (点外/取消关闭走 reject 须 catch)
    showDialog: (options: promptAction.ShowDialogOptions): Promise<promptAction.ShowDialogSuccessResponse> => {
      return this.getUIContext().getPromptAction().showDialog(options);
    },
    showActionMenu: (options: promptAction.ActionMenuOptions): Promise<promptAction.ActionMenuSuccessResponse> => {
      return this.getUIContext().getPromptAction().showActionMenu(options);
    },
    getUiContext: (): UIContext => this.getUIContext(),
    onMuteChanged: (muted: boolean): void => { this.isMuted = muted; },
    onNotifFieldChanged: (field: string, value: boolean): void => {
      // 48-9/48-13: 细项开关回写 (与 InfoPanelActions.setChatNotifField 契约; 未匹配字段忽略)
      if (field === 'stories') {
        this.muteStories = value;
      } else if (field === 'mention') {
        this.disableMention = value;
      } else if (field === 'pinned') {
        this.disablePinned = value;
      }
    },
    onSlowModeChanged: (seconds: number): void => { this.slowModeSeconds = seconds; },
    onAutoDeleteChanged: (seconds: number): void => { this.autoDeleteSeconds = seconds; },
  });
  /** R49 F66 (B02-3): 成员变更事件回调 (aboutToAppear 订阅 / aboutToDisappear 退订, 面板打开期间) */
  private memberUpdateCb: (update: Record<string, Object>) => void = () => {};

  /** R53 007 P3: 切会话复位回调体 — 从 onChangeCb 巨型回调拆分 (原 100+ 行 30+ 字段复位
   *  内联, 纯维护性重构, 语义零变化); 触发条件仍在 onChangeCb (forceResetOnSwitch/会话 id 变化) */
  private resetForChatChange(id: number): void {
    this.forceResetOnSwitch = false;
    this.lastInfoChatId = id;
    this.showMembers = false;
    // 切会话重置分页数据源与游标 (isAdmin 按新会话累计判定)
    this.memberDs.reset([]);
    this.memberOffset = 0;
    this.membersHasMore = true;
    // 切会话复位加载中标志 (慢网下旧会话在途请求不得阻塞新会话成员首屏)
    this.membersLoading = false;
    // 切会话作废待办的清空恢复 (防旧会话残留标志误触发新会话重复拉全量)
    this.pendingMembersReset = false;
    // 切会话作废在途搜索补跑待办 (防旧会话搜索词补跑进新会话列表)
    this.pendingSearchQuery = '';
    // 切会话清空成员用户解析缓存 (防旧会话用户资料残留新会话列表)
    this.memberUserResolveCache.clear();
    // 切会话重置成员区 tab 与管理员缓存 (懒加载数据随之作废)
    this.memberTab = 'members';
    this.adminDs.reset([]);
    this.adminLoaded = false;
    this.adminLoading = false;  // 同上: 旧会话在途管理员请求不得阻塞新会话懒加载
    this.isAdmin = false;
    this.canInviteUsers = false; // 切会话复位邀请权限 (防旧会话权限残留新会话)
    this.userBio = '';
    this.headerUser = undefined;  // 切会话重置私聊头部用户
    this.headerVideoPath = '';    // 切会话重置私聊视频头像 (防 A 的视频头像残留到 B)
    this.memberQuery = '';        // 切会话重置成员搜索词 (防旧关键词过滤新会话成员)
    this.membersForbidden = false; // 切会话复位无权限标记 (防旧会话权限态残留新会话)
    this.clearMemberSearch();     // 并清掉在途防抖定时器 (防旧搜索作用于新会话)
    this.infoPage = '';           // 切会话关闭子面板
    this.emojiStatusOpen = false; // R13 33-d: 切会话关闭状态表情面板
    // FIX-K7: 切会话关闭表情主题面板 + 退订候选列表监听 (防旧会话面板/监听残留)
    this.chatThemeOpen = false;
    this.chatThemeName = '';
    TDLibService.getInstance().removeEmojiChatThemesChangeListener(this.themeListCb);
    this.adminTarget = undefined; // 切会话关闭升管面板
    this.restrictTarget = undefined; // R20 18-3b: 切会话关闭限制面板 (防旧会话限制目标残留新会话)
    this.profileUser = undefined; // 切会话关闭成员资料弹窗
    this.reportMsgSgId = 0;       // 39-5: 切会话作废举报目标超级群缓存 (防旧群消息 ID 误报新群)
    this.isMuted = false;         // 切会话先复位静音显示, RPC 返回后再更正
    // 48-9/48-13: 切会话复位细项开关 (防旧会话开关态残留新会话, loadNotifDetails 返回后更正)
    this.muteStories = false;
    this.disableMention = false;
    this.disablePinned = false;
    // R39 FIX-05: 切会话复位密聊密钥指纹 (防旧会话指纹残留新会话, loadSecretChat 返回后更正)
    this.secretKeyHex = '';
    this.secretKeyEmoji = '';
    this.secretKeyDisplay = '';
    // 切会话复位论坛身份/主题视图镜像 (⋯ 菜单"以主题查看/以消息查看"; 论坛超群默认主题视图, tl:3596)
    this.isForumChat = this.dialog ? this.dialog.isForum : false;
    this.viewAsTopics = this.dialog ? this.dialog.isForum : false;
    this.slowModeSeconds = 0;     // 切会话复位慢速模式/自动删除, 按新会话 __tdChat 重载
    this.autoDeleteSeconds = 0;
    this.secretTtlSeconds = 0;    // R41 A4: 切会话复位密聊自毁计时器 (loadSecretChat 返回后按 getSecretChat.ttl 更正)
    this.lastMemberCount = -1;    // 切会话失效计数缓存 (下次 fanout 按新会话值重刷)
    this.lastOnlineCount = -1;
    this.lastDescription = '';    // 切会话失效群描述缓存
    this.lastPinned = false;      // 切会话失效置顶态缓存 (防同值会话漏刷置顶文案, 见 onChangeCb infoTick 条件)
    this.lastPendingJoinRequests = -1; // 切会话失效入群申请数缓存 (同上)
    this.lastTitle = '';          // 切会话失效标题缓存 (防同值会话漏刷标题, 同上)
    this.lastPhotoUrl = '';       // 切会话失效头像缓存 (同上)
    this.boostStatus = undefined; // R55 FIX-12: 切会话复位 Boost 现状 (loadBoostStatus 返回后更正)
    this.boostDialogOpen = false; // R55 FIX-12: 切会话关闭 Boost 弹窗 (防旧会话弹窗残留新会话)
    if (this.dialog) {
      if (this.dialog.__tdChat) {
        this.slowModeSeconds = this.dialog.__tdChat.slowModeDelay;
        this.autoDeleteSeconds = this.dialog.__tdChat.messageAutoDeleteTime;
      }
      this.loadNotifDetails(id);
      this.checkMembership();   // 切会话重测成员身份
      this.loadBio(id);         // 私聊加载 Bio
      this.loadHeaderUser(id);  // 私聊加载头部用户 (徽章 + 在线态)
      this.loadChatTheme(id);   // FIX-K7: 私聊加载当前表情主题 (入口行值, 非私聊内部复位)
      this.loadBoostStatus(id); // R55 FIX-12: 加载群组 Boost 现状 (仅超群/频道发 RPC)
      // R39 FIX-05: 密聊加载密钥指纹 (getSecretChat.key_hash; 密聊会话仅此一处数据源)
      if (this.dialog.chatType === ChatType.Secret) {
        this.loadSecretChat(id);
      }
    }
  }

  private onChangeCb: () => void = () => {
    this.dialog = Dialogs.getInstance().getSelected();
    const id = this.dialog ? this.dialog.id : 0;
    if (this.forceResetOnSwitch || id !== this.lastInfoChatId) {
      this.resetForChatChange(id);
    }
    // 同会话内数据原地变更 (成员数/在线数/群描述/标题/头像/置顶态/入群申请数, TGDialog 非 @Observed → @State
    // dialog 引用不变不触发重渲染): 值变化时 bump infoTick 强制刷新"X 成员 · Y 在线"/头部副标题/群描述/
    // 标题/头像/置顶文案/入群申请角标
    // R26: tdChat 门控拆开 — isPinned/pendingJoinRequests/title/photoUrl 属 dlg 不依赖 tdChat, 原合并条件
    // 在非群/频道会话 (tdChat 空) 时永远不触发 → 置顶文案/入群申请角标不刷新
    const dlg = this.dialog;
    const tdChat = dlg ? dlg.__tdChat : undefined;
    if (tdChat && (tdChat.memberCount !== this.lastMemberCount || tdChat.onlineMemberCount !== this.lastOnlineCount
      || tdChat.description !== this.lastDescription)) {
      this.lastMemberCount = tdChat.memberCount;
      this.lastOnlineCount = tdChat.onlineMemberCount;
      this.lastDescription = tdChat.description;
      this.infoTick++;
    }
    // F16: title/photoUrl 原地变更 (updateChatTitle/updateChatPhoto 改 dlg 字段且引用不变) →
    // 加入变化检测, 否则改名/换头像后第三栏标题/头像不刷新
    if (dlg && (dlg.isPinned !== this.lastPinned || dlg.pendingJoinRequests !== this.lastPendingJoinRequests
      || dlg.title !== this.lastTitle || dlg.photoUrl !== this.lastPhotoUrl)) {
      this.lastPinned = dlg.isPinned;
      this.lastPendingJoinRequests = dlg.pendingJoinRequests;
      this.lastTitle = dlg.title;
      this.lastPhotoUrl = dlg.photoUrl;
      this.infoTick++;
    }
  };

  
   /**
   *  MainWindow Ready→Ready 切号不重建本组件 → 重注册 + 强制复位 + 立即重读 getSelected(),
   *  否则右栏冻结在旧账号 (对齐 HistoryPanel.switchAccountCb);
   *  事件在 AccountManager.switchTo 末尾 post (dispose 之后), 重注册不会被再次清掉。 */
  private switchAccountCb: (index: Object) => void = (index: Object) => {
    Dialogs.getInstance().onChanged(this.onChangeCb);
    this.forceResetOnSwitch = true;
    this.onChangeCb();  // 复位面板状态 (成员/管理员/搜索/Bio/头部用户/子面板等) + 立即重读 getSelected()
    this.loadMyId();    // myId 账号级 (getMe): 切号后重取, 防旧账号身份影响新账号角色判断
  };

  aboutToAppear(): void {
    Dialogs.getInstance().onChanged(this.onChangeCb);
    this.dialog = Dialogs.getInstance().getSelected();
    this.lastInfoChatId = this.dialog ? this.dialog.id : 0;
    // 初始化论坛身份/主题视图镜像 (⋯ 菜单"以主题查看/以消息查看"; 论坛超群默认主题视图, tl:3596)
    this.isForumChat = this.dialog ? this.dialog.isForum : false;
    this.viewAsTopics = this.dialog ? this.dialog.isForum : false;
    if (this.dialog) {
      this.loadNotifDetails(this.dialog.id);
      this.loadHeaderUser(this.dialog.id);   // 私聊加载头部用户 (徽章 + 在线态)
      this.loadChatTheme(this.dialog.id);    // FIX-K7: 私聊加载当前表情主题 (入口行值)
      this.loadBoostStatus(this.dialog.id);  // R55 FIX-12: 加载群组 Boost 现状 (仅超群/频道发 RPC)
      // 41-entry-pc-call-info-intro P2-3: 与 onChangeCb 初始化对称 — 详情列收起再展开重建
      // 时 onChangeCb 不再触发, 缺这两处调用则私聊 Bio 行不显示、密聊指纹区永久卡"正在获取…"
      this.loadBio(this.dialog.id);          // 私聊加载 Bio (非私聊内部复位, 零 RPC)
      if (this.dialog.chatType === ChatType.Secret) {
        this.loadSecretChat(this.dialog.id); // R39 FIX-05: 密聊加载密钥指纹 (仅密聊发 RPC)
      }
      // 私聊视频头像 (hasVideoAvatar 时拉取动画)
      if (this.dialog.chatType === ChatType.Private && this.dialog.__tdUser && this.dialog.__tdUser.hasVideoAvatar) {
        // R53 007 P3: ensureUserVideoAvatar 入参为显式 user id (getUserProfilePhotos 键控),
        // 直传 __tdUser.id 免依赖 chat_id==user_id 恒等式 (对齐 DialogsScreen R52 P3-06);
        // 竞态保护仍按会话 id 比较 (私聊 chat.id==user_id 下二者等价)
        const vChatId = this.dialog.id;
        const vUserId = this.dialog.__tdUser.id;
        AvatarLoader.getInstance().ensureUserVideoAvatar(vUserId).then((p: string) => {
          // 竞态保护: 期间切了会话则丢弃 (旧会话视频头像不得写入新会话)
          if (this.dialog === undefined || this.dialog.id !== vChatId) return;
          if (p.length > 0) {
            this.headerVideoPath = p;
          }
        }).catch(() => {});
      }
      // 从 TGChat 初始化慢速模式和自动删除
      if (this.dialog.__tdChat) {
        this.slowModeSeconds = this.dialog.__tdChat.slowModeDelay;
        this.autoDeleteSeconds = this.dialog.__tdChat.messageAutoDeleteTime;
      }
    }
    this.loadMyId();
    // 多账号切换 → 重注册 Dialogs 监听器并复位面板 (dispose 已清空监听器; 见 switchAccountCb)
    NotificationCenter.getInstance().observe(TGEvent.SwitchAccount, this.switchAccountCb);
    // R49 F66 (B02-3): 成员变更实时订阅 (updateChatMember tl:11078 经 onUpdate 全量广播自行过滤,
    // 同 ForumTopicsPanel/GroupCallController 先例; 面板存在期间 = 成员列表可消费, 销毁退订)
    this.memberUpdateCb = (update: Record<string, Object>): void => {
      this.handleMemberUpdate(update);
    };
    TDLibService.getInstance().onUpdate(this.memberUpdateCb);
  }

  private async loadMyId(): Promise<void> {
    try {
      const me = await TDLibService.getInstance().getMe();
      this.myId = me['id'] as number;
      this.myIdRetry = 0;
      this.checkMembership();
    } catch (e) {
      this.myId = 0;
      // 网络抖动延迟重试 (失败 3 次后放弃; 定时器登记, 面板销毁时清理)
      if (this.myIdRetry < 3) {
        this.myIdRetry++;
        this.myIdRetryTimer = setTimeout(() => { this.loadMyId(); }, 3000) as number;
      }
    }
  }

  
  @Local canJoin: boolean = false;

  
   /**
   *  主动查询 isAdmin (原仅成员列表加载时累计判定, 列表未展开/自己不在已加载页时管理入口不可达) */
  private async checkMembership(): Promise<void> {
    if (this.myId <= 0 || this.dialog === undefined) {
      this.canJoin = false;
      this.isAdmin = false;
      this.canInviteUsers = false;
      return;
    }
    if (!this.dialog.isGroup && !this.dialog.isChannel) {
      this.canJoin = false;
      this.isAdmin = false;
      this.canInviteUsers = false;
      return;
    }
    const chatId = this.dialog.id;
    try {
      const res = await TDLibService.getInstance().getChatMember(chatId, this.myId);
      // 竞态保护: 期间切了会话则丢弃
      if (this.dialog === undefined || this.dialog.id !== chatId) return;
      const status = res['status'] as Record<string, Object> | undefined;
      const st: string = status ? (status['@type'] as string) : '';
      this.canJoin = st === 'chatMemberStatusLeft';
      this.isAdmin = st === 'chatMemberStatusCreator' || st === 'chatMemberStatusAdministrator';
      // can_invite_users 判定 (PC_37 权限矩阵简化): creator 全权恒可邀请; administrator 看
      // rights.can_invite_users (chatAdministratorRights tl:2482/1091); 普通成员 false
      let invite: boolean = false;
      if (st === 'chatMemberStatusCreator') {
        invite = true;
      } else if (st === 'chatMemberStatusAdministrator' && status !== undefined) {
        const rights = status['rights'] as Record<string, Object> | undefined;
        invite = rights !== undefined && (rights['can_invite_users'] as boolean) === true;
      }
      this.canInviteUsers = invite;
    } catch (e) {
      this.canJoin = false;
      this.isAdmin = false;
      this.canInviteUsers = false;
    }
  }

  
  private async joinChatAction(): Promise<void> {
    if (this.dialog === undefined) return;
    try {
      const res = await TDLibService.getInstance().joinChat(this.dialog.id);
      this.canJoin = false;
      const t = (res['@type'] as string) ?? '';
      if (t === 'chatJoinResultRequestSent') {
        this.getUIContext().getPromptAction().showToast({ message: this.rs('infopanel_join_req_sent', '已发送加入申请，等待管理员批准') });
      } else {
        this.getUIContext().getPromptAction().showToast({ message: this.rs('infopanel_joined', '已加入') });
      }
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: this.rs('infopanel_join_failed', '加入失败') });
    }
  }

  aboutToDisappear(): void {
    Dialogs.getInstance().removeListener(this.onChangeCb);
    // 退订多账号切换重注册 (与 aboutToAppear 配对, 防泄漏)
    NotificationCenter.getInstance().remove(TGEvent.SwitchAccount, this.switchAccountCb);
    this.clearMemberSearch();   // 清理成员搜索定时器
    this.clearMyIdRetry();      // 清理 getMe 重试定时器
    this.closeExportChatDialog(); // R49 F56: 关闭单会话导出进度弹窗 (导出任务由 ExportService 独立续跑, 完成态经 toast 收尾)
    // R49 F66 (B02-3): 退订成员变更事件 (与 aboutToAppear 订阅配对, 防泄漏)
    TDLibService.getInstance().removeUpdateListener(this.memberUpdateCb);
    // FIX-K7: 退订表情主题候选列表监听 (与 openChatThemePanel 配对, 防泄漏)
    TDLibService.getInstance().removeEmojiChatThemesChangeListener(this.themeListCb);
  }

  /** 48-9/48-13: 会话级通知细项加载 (getChatNotificationDetails 一次 RPC 读全量:
   *  静音态 + 故事静音 + 提及/置顶通知开关; 替代原 isChatMuted 单查) */
  private async loadNotifDetails(chatId: number): Promise<void> {
    try {
      const detail = await TDLibService.getInstance().getChatNotificationDetails(chatId);
      // 竞态保护: 期间切了会话则丢弃 (比较入参 chatId, 旧会话响应不得写入新会话)
      if (this.dialog === undefined || this.dialog.id !== chatId) return;
      this.isMuted = (detail.muteFor ?? 0) > 0;
      this.muteStories = detail.muteStories ?? false;
      this.disableMention = detail.disableMention ?? false;
      this.disablePinned = detail.disablePinned ?? false;
    } catch (e) {
      if (this.dialog === undefined || this.dialog.id !== chatId) return;
      this.isMuted = false;
      this.muteStories = false;
      this.disableMention = false;
      this.disablePinned = false;
    }
  }

  /** R39 FIX-05: 密聊密钥指纹加载 — getSecretChat 返回 key_hash (36 字节指纹,
   *  JSON 模式 bytes=base64); 算法与 Android IdenticonActivity.java:194-215 完全同款:
   *  - hex: 前 32 字节转 64 位十六进制 (复制用完整串; 显示按 8 字节换行/4 字节空格分组)
   *  - emoji: key_hash[16..35] 每 4 字节取低 31 位 % 333 得 5 个 emoji (SECRET_KEY_EMOJI)
   *  非密聊/state 非 ready 时 key_hash 为空串 → 展示区显示加载占位文案。 */
  private async loadSecretChat(chatId: number): Promise<void> {
    try {
      // 密聊 chat.id 与 secretChat.id 差 ZERO_SECRET_CHAT_ID (DialogId.h:26), getSecretChat 需正数 id
      const res = await TDLibService.getInstance().getSecretChat(chatId + SECRET_CHAT_ID_OFFSET);
      // 竞态保护: 期间切了会话则丢弃 (比较入参 chatId, 旧会话响应不得写入新会话)
      if (this.dialog === undefined || this.dialog.id !== chatId) return;
      // R41 A4: 密聊自毁计时器初始值 — getSecretChat.ttl (tl:11392, 秒; 0=关闭) 为权威源
      // (fork 密聊分支不改 chat.message_auto_delete_time, 不可复用 __tdChat.messageAutoDeleteTime)
      const ttl = res['ttl'] as number;
      this.secretTtlSeconds = (typeof ttl === 'number' && ttl > 0) ? ttl : 0;
      const hashB64 = res['key_hash'] as string;
      if (typeof hashB64 !== 'string' || hashB64.length === 0) {
        this.secretKeyHex = '';
        this.secretKeyEmoji = '';
        return;
      }
      const bytes: Uint8Array = new util.Base64Helper().decodeSync(hashB64);
      if (bytes.length < 36) {
        this.secretKeyHex = '';
        this.secretKeyEmoji = '';
        return;
      }
      const n = SECRET_KEY_EMOJI.length;
      let emojis: string = '';
      for (let a = 0; a < 5; a++) {
        const num = ((bytes[16 + a * 4] & 0x7f) << 24) | ((bytes[16 + a * 4 + 1] & 0xff) << 16)
          | ((bytes[16 + a * 4 + 2] & 0xff) << 8) | (bytes[16 + a * 4 + 3] & 0xff);
        if (a !== 0) emojis += ' ';
        emojis += SECRET_KEY_EMOJI[num % n];
      }
      // hex: 前 32 字节 → 64 位 hex; 显示按 Android 同款分组 (8 字节换行 + 4 字节空格 + 字节间空格)
      let hex: string = '';
      let display: string = '';
      for (let a = 0; a < 32; a++) {
        const b: string = bytes[a].toString(16).padStart(2, '0');
        hex += b;
        if (a % 8 === 0 && a !== 0) display += '\n';
        else if (a % 4 === 0 && a !== 0) display += ' ';
        display += b + ' ';
      }
      this.secretKeyHex = hex;
      this.secretKeyEmoji = emojis;
      this.secretKeyDisplay = display;
    } catch (e) {
      if (this.dialog === undefined || this.dialog.id !== chatId) return;
      this.secretKeyHex = '';
      this.secretKeyEmoji = '';
      this.secretKeyDisplay = '';
    }
  }

  /** R39 FIX-05: 复制密聊密钥指纹 (完整 hex 64 位, 无显示分组) 到剪贴板 */
  private copySecretKey(): void {
    if (this.secretKeyHex.length === 0) return;
    const data = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, this.secretKeyHex);
    // 鸿蒙 API: pasteboard.getSystemPasteboard().setData — 系统剪贴板写入返回 Promise,
    // 权限/系统拦截等失败 reject (罕见); R53 收口规范: 补 catch 防未处理 rejection
    pasteboard.getSystemPasteboard().setData(data).then(() => {
      this.getUIContext().getPromptAction().showToast({ message: this.rs('infopanel_secret_key_copied', '已复制到剪贴板') });
    }).catch(() => {
      // 写剪贴板失败: 静默 (复制非关键路径)
    });
  }

  /** R40 FIX-04: 开始密聊 (对齐 HistoryActions.startSecretChat 全流程 — 防重复先扫
   *  Dialogs 缓存找该用户既有密聊 (chatType===Secret 且 __tdUser.id 匹配; mapper
   *  Chat.ets:83-88 密聊分支已挂 user.id, :246 统一挂载 __tdUser, 零 RPC),
   *  命中则提示并打开既有会话; 未命中调 createNewSecretChat (td_api.tl:13139,
   *  TDLibService.ets:1881, R39 FIX-02 封装) 成功后 UiStore.openChat 跳转
   *  新会话 (打开链唯一入口, 契约 §4.2; 替代原 postSticky(OpenChat) 扇出)) */
  private async startSecretChat(userId: number): Promise<void> {
    if (userId <= 0) return;
    const list = Dialogs.getInstance().getList();
    for (const d of list) {
      if (d.chatType === ChatType.Secret && d.__tdUser !== undefined && d.__tdUser.id === userId) {
        this.getUIContext().getPromptAction().showToast({ message: this.rs('secret_chat_exists', '该用户已有密聊会话，已为你打开') });
        UiStore.getInstance().openChat(d.id, undefined, 'InfoPanel.startSecretChat:existing');
        return;
      }
    }
    try {
      const chatId = await TDLibService.getInstance().createNewSecretChat(userId);
      // 密聊 chat.id 为负 (ZERO_SECRET_CHAT_ID=-2e12 + secretId, DialogId.h:26), 只拒绝 0
      if (chatId !== 0) {
        this.getUIContext().getPromptAction().showToast({ message: this.rs('secret_chat_created', '密聊会话已创建') });
        UiStore.getInstance().openChat(chatId, undefined, 'InfoPanel.startSecretChat:created');
      } else {
        this.getUIContext().getPromptAction().showToast({ message: this.rs('secret_chat_create_failed', '创建密聊失败') });
      }
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: this.rs('secret_chat_create_failed', '创建密聊失败') });
    }
  }

  
  private async loadBio(chatId: number): Promise<void> {
    if (!this.dialog || this.dialog.chatType !== ChatType.Private) {
      this.userBio = '';
      return;
    }
    try {
      // TDLib: 私聊 chat.id == user_id
      const full = await TDLibService.getInstance().getFullUser(chatId);
      // 竞态保护: 期间切了会话则丢弃 (比较入参 chatId, 旧会话 Bio 不得写入新会话)
      if (this.dialog === undefined || this.dialog.id !== chatId) return;
      this.userBio = (full['bio'] as string) ?? '';
    } catch (e) {
      if (this.dialog === undefined || this.dialog.id !== chatId) return;
      this.userBio = '';
    }
  }

  
  private async loadHeaderUser(chatId: number): Promise<void> {
    this.headerUser = undefined;
    if (!this.dialog || this.dialog.chatType !== ChatType.Private) return;
    try {
      const raw = await ChatFacade.get().getUser(chatId);
      // 竞态保护: 期间切了会话则丢弃 (比较入参 chatId, 旧会话头部用户不得显示在新会话)
      if (this.dialog === undefined || this.dialog.id !== chatId) return;
      const tg = tdUserToTGUser(raw);
      this.headerUser = tg;
      // R13 33-d: 解析自己的状态表情 (mapper 未映射 user.emoji_status → 此处原始解析;
      //  判定自己: 私聊 chat.id == user_id == AppConfig.currentUserId, tdUserToTGUser 未映射 is_self)
      if (chatId === AppConfig.getInstance().currentUserId) {
        const es = raw['emoji_status'] as Record<string, Object> | undefined;
        if (es) {
          const esType = es['type'] as Record<string, Object> | undefined;
          this.myEmojiStatusId = esType ? String(esType['custom_emoji_id'] ?? '') : '';
          this.myEmojiStatusExpiration = (es['expiration_date'] as number) ?? 0;
        } else {
          this.myEmojiStatusId = '';
          this.myEmojiStatusExpiration = 0;
        }
      }
    } catch (e) {
      if (this.dialog === undefined || this.dialog.id !== chatId) return;
      this.headerUser = undefined;
    }
  }

  
   /**
   *  群 chat_id 为负不可用), 取当前头像最大尺寸 (chatPhoto.sizes 最大项, tl:1030; 数据源
   *  supergroupFullInfo.photo tl:2774 / basicGroupFullInfo.photo tl:2696) →
   *  MediaViewerSession.open 全屏查看器 (v3 契约 §2.2: 窗口根 Cover, 本面板不再本地挂 MediaViewer)。
   *  不预下载: 未下载项也进 items (path 空 + fileId>0 合法, 查看器内中央下载钮兜底)。
   *  无头像/RPC 失败 → 静默不打开 (保持原头像点击无操作) */
  private async openGroupPhotoViewer(): Promise<void> {
    if (!this.dialog || (!this.dialog.isGroup && !this.dialog.isChannel)) return;
    const chatId = this.dialog.id; // await 前捕获 (期间切会话不得污染新会话)
    try {
      const chat = await TDLibService.getInstance().getChat(chatId);
      const type = chat['type'] as Record<string, Object> | undefined;
      const t: string = type ? (type['@type'] as string) : '';
      let photo: Record<string, Object> | undefined = undefined;
      if (t === 'chatTypeSupergroup') {
        // 超群/频道: 已有公开封装 (TDLibService:2683, 内部从 chat.type 取正 supergroup_id)
        const full = await TDLibService.getInstance().getSupergroupFullInfo(chatId);
        photo = full['photo'] as Record<string, Object> | undefined;
      } else if (t === 'chatTypeBasicGroup') {
        // 基础群: getBasicGroupFullInfo 封装 (Y02a 补; bgId 取自 chat.type)
        const bgId: number = type ? (type['basic_group_id'] as number) : 0;
        const full = await TDLibService.getInstance().getBasicGroupFullInfo(bgId);
        photo = full['photo'] as Record<string, Object> | undefined;
      }
      // chatPhoto.sizes 同一张照片多尺寸 → 取最大尺寸 (与 UserProfilePanel.openPhotoViewer 同逻辑)
      const sizes = (photo ? (photo['sizes'] as Record<string, Object>[]) : undefined) ?? [];
      let bestId = 0;
      let bestW = 0;
      let bestH = 0;
      for (const sz of sizes) {
        const w = (sz['width'] as number) ?? 0;
        const h = (sz['height'] as number) ?? 0;
        if (w > bestW && h > bestH) {
          const pf = sz['photo'] as Record<string, Object> | undefined;
          const fid = pf ? ((pf['id'] as number) ?? 0) : 0;
          if (fid > 0) {
            bestId = fid;
            bestW = w;
            bestH = h;
          }
        }
      }
      if (bestId <= 0) return; // 无头像/无尺寸: 静默
      // 竞态保护: 期间切了会话则丢弃 (旧会话头像不得打开新会话查看器)
      if (this.dialog === undefined || this.dialog.id !== chatId) return;
      // v3: 头像照片无消息上下文 → messageId=0 (查看器不启用转发/删除);
      // W16 (E11 O1): 群头像「举报照片」接回 — 逐项 reportFileId 携带头像全图 file.id,
      // MainWindow 映射 MediaViewer reportPhoto* 参数 → 查看器右键/长按恢复「举报照片」
      const item: ViewerItem = {
        kind: 'photo',
        path: '',       // 不预下载: 空 path + fileId>0 合法, 查看器内下载 (契约 §2.2)
        fileId: bestId,
        messageId: 0,
        chatId: chatId, // 群/频道为负, 只拒 0 (v2 红线)
        width: bestW,
        height: bestH,
        caption: '',
        mime: '',
        size: 0,
        spoiler: false,
        stickerFormat: '',
        reportFileId: bestId, // W16: 头像全图 file.id → 查看器「举报照片」(reportChatPhoto)
      };
      MediaViewerSession.getInstance().open({
        items: [item],
        index: 0,
        chatId: chatId,
        messageId: 0,
        source: 'info'
      });
    } catch (e) {
      // 失败静默 (群头像查看非关键路径)
    }
  }

  // ==================== 39-4: 私聊头像举报 (资料页头像右键菜单) ====================

  
   /**
   *  reportChatPhoto(chat_id/file_id/reason(ReportReason 对象)/text → ok; td_api.tl:15501) —
   *  39-9 载荷形态注意: reason 为对象而非选项 id, 非四态分派。
   *  语义: 仅"全图"可报 (chatPhoto.sizes 最大尺寸), 私聊/群/频道均可向审核举报
   *  (chat.can_be_reported 服务端判定, 非管理操作); 群/频道头像照片查看器「举报照片」
   *  已按 ViewerItem.reportFileId 接回 (W16, MainWindow 映射 MediaViewer reportPhoto*),
   *  本菜单维持私聊入口 (群/频道头像右键菜单不渲染 — 群/频道经 ⋯ 菜单「举报会话」+ 查看器举报照片);
   *  头像 file.id 取 chat.photo.sizes 最大尺寸 (同 openGroupPhotoViewer 选取逻辑) */
  private async reportPrivatePhoto(): Promise<void> {
    if (!this.dialog || this.dialog.chatType !== ChatType.Private) return;
    const chatId = this.dialog.id; // await 前捕获 (期间切会话不得污染新会话)
    try {
      const chat = await TDLibService.getInstance().getChat(chatId);
      const photo = chat['photo'] as Record<string, Object> | undefined;
      const sizes = (photo ? (photo['sizes'] as Record<string, Object>[]) : undefined) ?? [];
      let bestId = 0;
      let bestW = 0;
      let bestH = 0;
      for (const sz of sizes) {
        const w = (sz['width'] as number) ?? 0;
        const h = (sz['height'] as number) ?? 0;
        if (w > bestW && h > bestH) {
          const pf = sz['photo'] as Record<string, Object> | undefined;
          const fid = pf ? ((pf['id'] as number) ?? 0) : 0;
          if (fid > 0) {
            bestId = fid;
            bestW = w;
            bestH = h;
          }
        }
      }
      // 竞态保护: 期间切了会话则丢弃 (旧会话头像不得举报新会话)
      if (this.dialog === undefined || this.dialog.id !== chatId) return;
      if (bestId <= 0) {
        this.getUIContext().getPromptAction().showToast({ message: this.rs('infopanel_no_photo', '无头像可举报') });
        return;
      }
      const ui = this.getUIContext();
      ui.getPromptAction().showActionMenu({
        title: this.rs('infopanel_report_photo', '举报照片'),
        buttons: [
          { text: this.rs('report_spam', '垃圾信息'), color: $r('app.color.pc_text') },
          { text: this.rs('report_porn', '色情内容'), color: $r('app.color.pc_text') },
          { text: this.rs('report_violence', '暴力'), color: $r('app.color.pc_text') },
          { text: this.rs('report_copyright', '版权'), color: $r('app.color.pc_text') },
          { text: this.rs('infoact_dialog_cancel', '取消'), color: $r('app.color.pc_text_secondary') },
        ],
      }).then(async (res: promptAction.ActionMenuSuccessResponse) => {
        const REASONS: string[] = ['reportReasonSpam', 'reportReasonPornography', 'reportReasonViolence', 'reportReasonCopyright'];
        if (res.index < 0 || res.index >= REASONS.length) return;
        try {
          const reason: Record<string, Object | null> = { '@type': REASONS[res.index] };
          // Y02a 收敛: reportChatPhoto 封装 (reason 为 reportReason* 变体, 面板构造)
          await TDLibService.getInstance().reportChatPhoto(chatId, bestId, reason, '');
          this.getUIContext().getPromptAction().showToast({ message: this.rs('infopanel_reported', '已举报') });
        } catch (e) {
          this.getUIContext().getPromptAction().showToast({ message: this.rs('report_failed', '举报失败') });
        }
      }).catch(() => {});
    } catch (e) {
      // 拉取失败静默 (头像举报非关键路径)
    }
  }

  
  @Builder
  avatarCtxMenu() {
    if (this.dialog !== undefined && this.dialog.chatType === ChatType.Private) {
      Menu() {
        MenuItem({ content: this.rs('infopanel_report_photo', '举报照片') })
          .onClick(() => { this.reportPrivatePhoto(); })
      }
    }
  }

  // ==================== R13 33-d: emoji 状态设置 (资料页入口 → 全列覆盖面板) ====================

  
  private async openEmojiStatusPanel(): Promise<void> {
    if (!this.dialog || this.emojiStatusOpen) return;
    this.emojiStatusOpen = true;
    this.statusBusy = false;
    // premium 判定 (getMe.is_premium; 失败按非 premium → 点击走升级引导, 不会误发请求)
    TDLibService.getInstance().getMe().then((res: Record<string, Object>) => {
      this.statusPremium = (res['is_premium'] as boolean) === true;
    }).catch(() => {
      this.statusPremium = false;
    });
    try {
      const statusLists: Array<Array<string>> = await Promise.all([
        TDLibService.getInstance().getDefaultEmojiStatuses(),
        TDLibService.getInstance().getRecentEmojiStatuses(),
      ]);
      const defs: string[] = statusLists[0];
      const recents: string[] = statusLists[1];
      const seen: Set<string> = new Set<string>();
      const list: string[] = [];
      // 最近使用优先 (PC Recent 区语义), 默认状态兜底
      for (const id of recents.concat(defs)) {
        if (id.length > 0 && !seen.has(id)) {
          seen.add(id);
          list.push(id);
        }
      }
      this.statusCandidates = list;
      this.loadStatusStickerPaths(list);
    } catch (e) {
      // 拉取失败: 面板仅显示空候选提示 (不阻塞打开)
    }
  }

  
   /**
   *  解析逻辑同 TGEmojiLoader (custom_emoji_id 在 sticker.full_type 内, 非顶层) */
  private async loadStatusStickerPaths(ids: string[]): Promise<void> {
    const nums: number[] = [];
    for (const id of ids) {
      const n = Number(id);
      if (Number.isFinite(n) && n > 0 && !this.statusPaths.has(id) && !this.statusTgs.has(id)) nums.push(n);
    }
    if (nums.length === 0) return;
    try {
      const res = await TDLibService.getInstance().getCustomEmojiStickers(nums);
      const stickers = (res['stickers'] as Record<string, Object>[]) ?? [];
      const downloads: StatusStickerDownload[] = [];
      for (const s of stickers) {
        const fullType = s['full_type'] as Record<string, Object> | undefined;
        const ceId = fullType ? String(fullType['custom_emoji_id'] ?? '') : '';
        if (ceId.length === 0) continue;
        const fmt = s['format'] as Record<string, Object> | undefined;
        const fType = fmt ? (fmt['@type'] as string) : '';
        if (fType === 'stickerFormatTgs') {
          this.statusTgs.add(ceId);
          continue;
        }
        const st = s['sticker'] as Record<string, Object> | undefined;
        const thumb = s['thumbnail'] as Record<string, Object> | undefined;
        const thumbFile = thumb ? (thumb['file'] as Record<string, Object> | undefined) : undefined;
        // webm 本体 Image 不支持 → 缩略图 (同 TGEmojiLoader.downloadEmoji)
        const fid = fType === 'stickerFormatWebm' ? (thumbFile ? (thumbFile['id'] as number) : 0) : (st ? (st['id'] as number) : 0);
        if (fid > 0) downloads.push({ id: ceId, fid: fid } as StatusStickerDownload);
      }
      for (const d of downloads) {
        try {
          const path = await MediaStore.getInstance().download(d.fid, 2);
          if (path.length > 0) {
            const next = new Map<string, string>(this.statusPaths);
            next.set(d.id, path);
            this.statusPaths = next;
          }
        } catch (e) {
          // 单贴纸下载失败: 保留占位
        }
      }
    } catch (e) {
      // 元数据拉取失败: 全部保留占位
    }
  }

  
  private pickEmojiStatus(id: string): void {
    if (this.statusBusy || id.length === 0) return;
    if (!this.statusPremium) {
      this.showPremiumGuide();
      return;
    }
    this.statusBusy = true;
    TDLibService.getInstance().setEmojiStatus(id).then(() => {
      this.statusBusy = false;
      this.myEmojiStatusId = id;
      this.emojiStatusOpen = false;
      this.getUIContext().getPromptAction().showToast({ message: this.rs('emoji_status_set', '状态表情已设置') });
      this.refreshMyEmojiStatus();
    }).catch(() => {
      // 设置失败 (403 等): 兜底走升级引导
      this.statusBusy = false;
      this.showPremiumGuide();
    });
  }

  
  private clearMyEmojiStatus(): void {
    if (this.statusBusy) return;
    this.statusBusy = true;
    TDLibService.getInstance().setEmojiStatus('').then(() => {
      this.statusBusy = false;
      this.myEmojiStatusId = '';
      this.emojiStatusOpen = false;
      this.getUIContext().getPromptAction().showToast({ message: this.rs('emoji_status_cleared', '已清除状态表情') });
      this.refreshMyEmojiStatus();
    }).catch(() => {
      this.statusBusy = false;
      this.getUIContext().getPromptAction().showToast({ message: this.rs('infopanel_clear_failed', '清除失败，请稍后重试') });
    });
  }

  
  private async refreshMyEmojiStatus(): Promise<void> {
    if (!this.dialog || this.dialog.chatType !== ChatType.Private) return;
    const chatId = this.dialog.id; // await 前捕获 (期间切会话不得污染)
    try {
      const raw = await ChatFacade.get().getUser(chatId);
      if (this.dialog === undefined || this.dialog.id !== chatId) return;
      const es = raw['emoji_status'] as Record<string, Object> | undefined;
      if (es) {
        const esType = es['type'] as Record<string, Object> | undefined;
        this.myEmojiStatusId = esType ? String(esType['custom_emoji_id'] ?? '') : '';
        this.myEmojiStatusExpiration = (es['expiration_date'] as number) ?? 0;
      } else {
        this.myEmojiStatusId = '';
        this.myEmojiStatusExpiration = 0;
      }
    } catch (e) {
      // 刷新失败: 保持本地乐观值
    }
  }

  
   // ==================== FIX-K7: 聊天 emoji 主题 (资料页入口 → 全列覆盖面板; 仅私聊) ====================

  /** 私聊当前表情主题加载 (chat.theme → chatThemeEmoji.name, tl:8400; 原始解析同 emoji_status 先例,
   *  mapper 未映射 chat.theme; 仅私聊, 非私聊复位空; 失败静默按未设置) */
  private async loadChatTheme(chatId: number): Promise<void> {
    if (!this.dialog || this.dialog.chatType !== ChatType.Private) {
      this.chatThemeName = '';
      return;
    }
    try {
      const chat = await TDLibService.getInstance().getChat(chatId);
      // 竞态保护: 期间切了会话则丢弃 (旧会话主题不得写入新会话)
      if (this.dialog === undefined || this.dialog.id !== chatId) return;
      // chat.theme 可选 (tl:3596); chatThemeEmoji(tl:8400) 取 name, chatThemeGift(tl:8403) 按未设置
      const theme = chat['theme'] as Record<string, Object> | undefined;
      let themeName: string = '';
      if (theme !== undefined) {
        const tType = theme['@type'] as string;
        if (tType === 'chatThemeEmoji') {
          themeName = String(theme['name'] ?? '');
        }
      }
      this.chatThemeName = themeName;
    } catch (e) {
      if (this.dialog === undefined || this.dialog.id !== chatId) return;
      this.chatThemeName = '';
    }
  }

  /** 打开表情主题选择面板: 重读当前主题 + 订阅候选列表 (TDLibService 缓存;
   *  updateEmojiChatThemes 事件驱动, 无主动拉取 RPC; 缓存空时面板显示空态, 事件到达即刷新) */
  private openChatThemePanel(): void {
    if (!this.dialog || this.chatThemeOpen) return;
    this.chatThemeOpen = true;
    this.themeBusy = false;
    const svc = TDLibService.getInstance();
    this.themeCandidates = svc.getEmojiChatThemes();
    svc.onEmojiChatThemesChange(this.themeListCb);
    this.loadChatTheme(this.dialog.id);
  }

  /** 关闭表情主题选择面板 (退订候选列表监听, 与 openChatThemePanel 配对) */
  private closeChatThemePanel(): void {
    this.chatThemeOpen = false;
    TDLibService.getInstance().removeEmojiChatThemesChangeListener(this.themeListCb);
  }

  /** 应用表情主题 (setChatTheme, tl:13286; themeName 空串 → null 恢复默认主题, tl:13285) */
  private pickChatTheme(name: string): void {
    if (this.themeBusy || !this.dialog || name.length === 0) return;
    this.themeBusy = true;
    const chatId = this.dialog.id; // await 前捕获 (期间切会话不得污染新会话)
    TDLibService.getInstance().setChatTheme(chatId, name).then(() => {
      this.themeBusy = false;
      this.chatThemeName = name;
      this.closeChatThemePanel();
      this.getUIContext().getPromptAction().showToast({ message: this.rs('chattheme_applied', '表情主题已应用') });
    }).catch(() => {
      this.themeBusy = false;
      this.getUIContext().getPromptAction().showToast({ message: this.rs('chattheme_set_failed', '设置失败，请稍后重试') });
    });
  }

  /** 清除表情主题 (setChatTheme 传 null 恢复默认) */
  private clearChatTheme(): void {
    if (this.themeBusy || !this.dialog) return;
    this.themeBusy = true;
    const chatId = this.dialog.id; // await 前捕获 (期间切会话不得污染新会话)
    TDLibService.getInstance().setChatTheme(chatId, '').then(() => {
      this.themeBusy = false;
      this.chatThemeName = '';
      this.closeChatThemePanel();
      this.getUIContext().getPromptAction().showToast({ message: this.rs('chattheme_cleared', '已清除表情主题') });
    }).catch(() => {
      this.themeBusy = false;
      this.getUIContext().getPromptAction().showToast({ message: this.rs('infopanel_clear_failed', '清除失败，请稍后重试') });
    });
  }

  /** 表情主题单元格 (主题名即 emoji 字符, 文本直渲, 对齐 statusCell 选中高亮) */
  @Builder
  chatThemeCell(emoji: string) {
    Column() {
      Text(emoji)
        .fontSize(26)
        .width(44)
        .height(44)
        .textAlign(TextAlign.Center)
        .borderRadius(8)
        .backgroundColor(this.chatThemeName === emoji ? $r('app.color.pc_hover') : Color.Transparent)
        .onClick(() => {
          this.pickChatTheme(emoji);
        })
        .accessibilityText(this.rs('chattheme_title', '表情主题'))
    }
    .width(44)
    .height(44)
    .justifyContent(FlexAlign.Center)
  }

  /** 表情主题选择面板 (全列覆盖, 对齐 statusPickerPanel 结构: 标题/当前主题/候选网格/底部提示) */
  @Builder
  chatThemePickerPanel() {
    Column() {
      // 标题行
      Row() {
        Text(this.rs('chattheme_title', '表情主题'))
          .fontSize(14)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.pc_text'))
        Blank()
        if (this.chatThemeName.length > 0) {
          Text(this.rs('chattheme_clear', '清除主题'))
            .fontSize(12)
            .fontColor($r('app.color.pc_accent'))
            .padding({ left: 8, right: 8 })
            .onClick(() => {
              this.clearChatTheme();
            })
            .accessibilityText(this.rs('chattheme_clear', '清除主题'))
        }
        Text('✕')
          .fontSize(14)
          .width(32)
          .height(32)
          .textAlign(TextAlign.Center)
          .fontColor($r('app.color.pc_text_hint'))
          .onClick(() => {
            this.closeChatThemePanel();
          })
          .accessibilityText(this.rs('infoact_close', '关闭'))
      }
      .width('100%')
      .height(42)
      .padding({ left: 12, right: 6 })

      // 当前主题行
      Row() {
        Text(this.rs('chattheme_current', '当前主题'))
          .fontSize(12)
          .fontColor($r('app.color.pc_text_secondary'))
        Blank()
        if (this.chatThemeName.length > 0) {
          Text(this.chatThemeName)
            .fontSize(20)
            .margin({ right: 12 })
        } else {
          Text(this.rs('not_set', '未设置'))
            .fontSize(12)
            .fontColor($r('app.color.pc_text_hint'))
            .margin({ right: 12 })
        }
      }
      .width('100%')
      .height(44)
      .padding({ left: 12, right: 12 })

      // 候选网格
      if (this.themeCandidates.length > 0) {
        Scroll() {
          Flex({ wrap: FlexWrap.Wrap, justifyContent: FlexAlign.Start }) {
            ForEach(this.themeCandidates, (emoji: string) => {
              this.chatThemeCell(emoji)
            }, (emoji: string) => emoji)
          }
          .width('100%')
          .padding({ left: 8, right: 8, top: 4, bottom: 8 })
        }
        .layoutWeight(1)
        .width('100%')
        .scrollBar(BarState.Off)
      } else {
        Text(this.rs('chattheme_none', '暂无可用的表情主题'))
          .fontSize(12)
          .fontColor($r('app.color.pc_text_hint'))
          .width('100%')
          .textAlign(TextAlign.Center)
          .padding({ top: 24 })
          .layoutWeight(1)
      }

      // 底部提示
      Text(this.rs('chattheme_hint', '点击选择表情主题'))
        .fontSize(11)
        .fontColor($r('app.color.pc_text_secondary'))
        .width('100%')
        .textAlign(TextAlign.Center)
        .padding({ top: 4, bottom: 10 })
    }
    .width('100%')
    .height('100%')
    .backgroundColor($r('app.color.pc_header'))
  }

  /**
   *  联动待办: 其开放打开入口事件后此处可跳转, 当前提示语引导) */
  private showPremiumGuide(): void {
    // R33 FIX-W5: 模块级 promptAction.showDialog deprecated since 18 (useinstead UIContext.PromptAction#showDialog);
    // 实例方法 since 11 在 compatible 22 内, 直接迁移 (InfoPanel 内 getPromptAction().showActionMenu 同款范式)
    this.getUIContext().getPromptAction().showDialog({
      title: this.rs('infopanel_emoji_status', '状态表情'),
      message: this.rs('infopanel_emoji_status_premium', '状态表情是 Telegram Premium 专属功能。升级 Premium 后即可设置。'),
      buttons: [
        { text: this.rs('report_got_it', '知道了'), color: $r('app.color.pc_accent') },
      ],
    }).catch(() => {
      // 弹窗被系统拦截: 静默
    });
  }

  
  @Builder
  statusCell(id: string) {
    Stack({ alignContent: Alignment.Center }) {
      if ((this.statusPaths.get(id) ?? '').length > 0) {
        Image(toFileUri(this.statusPaths.get(id) ?? ''))
          .width(40)
          .height(40)
          // sourceSize: 官方语义 — 解码分辨率上限, 内存按解码尺寸计; 状态 emoji 按显示 2x 解码
          .sourceSize({ width: 80, height: 80 })
          .objectFit(ImageFit.Contain)
      } else {
        Text('✨')
          .fontSize(20)
      }
    }
    .width(44)
    .height(44)
    .borderRadius(8)
    .backgroundColor(this.myEmojiStatusId === id ? $r('app.color.pc_hover') : Color.Transparent)
    .onClick(() => {
      this.pickEmojiStatus(id);
    })
    .accessibilityText(this.rs('set_status_emoji', '设置状态表情'))
  }

  
  @Builder
  statusPickerPanel() {
    Column() {
      // 标题行
      Row() {
        Text(this.rs('set_status_emoji', '设置状态表情'))
          .fontSize(14)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.pc_text'))
        Blank()
        if (this.myEmojiStatusId.length > 0) {
          Text(this.rs('emoji_clear_status', '清除状态'))
            .fontSize(12)
            .fontColor($r('app.color.pc_accent'))
            .padding({ left: 8, right: 8 })
            .onClick(() => {
              this.clearMyEmojiStatus();
            })
            .accessibilityText(this.rs('emoji_clear_status_emoji', '清除状态表情'))
        }
        Text('✕')
          .fontSize(14)
          .width(32)
          .height(32)
          .textAlign(TextAlign.Center)
          .fontColor($r('app.color.pc_text_hint'))
          .onClick(() => {
            this.emojiStatusOpen = false;
          })
          .accessibilityText(this.rs('infoact_close', '关闭'))
      }
      .width('100%')
      .height(42)
      .padding({ left: 12, right: 6 })

      // 当前状态行
      Row() {
        Text(this.rs('emoji_current_status', '当前状态'))
          .fontSize(12)
          .fontColor($r('app.color.pc_text_secondary'))
        Blank()
        if (this.myEmojiStatusId.length > 0) {
          this.statusCell(this.myEmojiStatusId)
        } else {
          Text(this.rs('not_set', '未设置'))
            .fontSize(12)
            .fontColor($r('app.color.pc_text_hint'))
            .margin({ right: 12 })
        }
      }
      .width('100%')
      .height(44)
      .padding({ left: 12, right: 12 })

      // 候选网格
      if (this.statusCandidates.length > 0) {
        Scroll() {
          Flex({ wrap: FlexWrap.Wrap, justifyContent: FlexAlign.Start }) {
            ForEach(this.statusCandidates, (id: string) => {
              this.statusCell(id)
            }, (id: string) => id)
          }
          .width('100%')
          .padding({ left: 8, right: 8, top: 4, bottom: 8 })
        }
        .layoutWeight(1)
        .width('100%')
        .scrollBar(BarState.Off)
      } else {
        Text(this.rs('emoji_status_none', '暂无可用的状态表情'))
          .fontSize(12)
          .fontColor($r('app.color.pc_text_hint'))
          .width('100%')
          .textAlign(TextAlign.Center)
          .padding({ top: 24 })
          .layoutWeight(1)
      }

      // 底部提示 (premium 态驱动; 非 premium 引导升级)
      Text(this.statusPremium ? this.rs('emoji_status_premium', '状态表情是 Telegram Premium 功能，升级后可设置') : this.rs('emoji_status_tap_hint', '点击选择状态表情'))
        .fontSize(11)
        .fontColor(this.statusPremium ? $r('app.color.pc_text_secondary') : $r('app.color.pc_accent'))
        .width('100%')
        .textAlign(TextAlign.Center)
        .padding({ top: 4, bottom: 10 })
    }
    .width('100%')
    .height('100%')
    .backgroundColor($r('app.color.pc_header'))
  }

  
  private headerStatusText(): string {
    return this.actions.headerStatusText(this.headerUser);
  }

  
  private showMuteMenu(): void {
    // 委托 InfoPanelActions: 菜单/静音 RPC/竞态保护在 actions 内, 结果经 onMuteChanged 回写 isMuted
    if (!this.dialog) return;
    this.actions.showMuteMenu(this.dialog.id);
  }

  
  private async togglePin(): Promise<void> {
    if (!this.dialog) return;
    await this.actions.togglePin(this.dialog.id, this.dialog.isPinned);
  }

  
  private clearHistory(): void {
    if (!this.dialog) return;
    this.actions.clearHistory(this.dialog.id, this.dialog.title);
  }

  
  private async createInviteLink(): Promise<void> {
    if (!this.dialog) return;
    await this.actions.createInviteLink(this.dialog.id);
  }

  
  private deleteChat(): void {
    if (!this.dialog) return;
    this.actions.deleteChat(this.dialog.id, this.dialog.title);
  }

  
   /**
   *  改为游标分页首屏 (数据源 LazyForEach, onReachEnd 加载下一页) */
  private async loadMembers(forceExpand: boolean = false): Promise<void> {
    // 群/频道 chat_id 为负, 仅 0 为非法 (契约 §4 执行规则 3) — 与 loadMoreMembers/doMemberSearch/resetMembersToFullList 同款守卫
    if (!this.dialog || this.dialog.id === 0) return;
    // forceExpand: 添加成员/升管成功回调直接展开 (跳过 toggle, 否则展开态被翻回收起)
    if (!forceExpand) this.showMembers = !this.showMembers;
    // 加载中仍允许收起/再点开 (toggle 先于 loading 守卫处理, 慢网下连续点击有视觉反馈)
    if (this.membersLoading) return;
    // 上次无权限失败 → 收起再展开复位重试 (权限可能已变化; 若仍失败再次置位)
    this.membersForbidden = false;
    if (this.memberDs.totalCount() > 0) return;
    // isAdmin 由 checkMembership 主动查询维护 (原此处重置会清掉查询结果)
    const q = this.memberQuery.trim();
    if (q.length > 0) {
      // 保留搜索态: 收起再展开且存在搜索词时重跑搜索 (防搜索空结果被全量列表覆盖)
      this.memberDs.reset([]);
      this.memberOffset = 0;
      this.membersHasMore = false;
      await this.fetchMembersPage(this.dialog.id, 0, q);
      return;
    }
    this.memberDs.reset([]);
    this.memberOffset = 0;
    this.membersHasMore = true;
    await this.fetchMembersPage(this.dialog.id, 0);
  }

  
  /** 成员/管理员用户解析去重 (userId → 解析 Promise; 在途合并 + 结果缓存, 防同一用户
   *  跨 tab/跨页/事件回写重复 getUser IPC — TDLib 无批量 getUsers (td_api.tl 11374 仅
   *  getUser), 本地去重为最小可行削减; 解析失败不缓存, 下次重试; 切会话整体清空) */
  private resolveMemberUser(uid: number): Promise<TGUser | undefined> {
    const cached = this.memberUserResolveCache.get(uid);
    if (cached !== undefined) return cached;
    const p: Promise<TGUser | undefined> = ChatFacade.get().getUser(uid).then(
      (u: Record<string, Object>): TGUser | undefined => tdUserToTGUser(u)
    ).catch((): TGUser | undefined => {
      this.memberUserResolveCache.delete(uid);
      return undefined;
    });
    this.memberUserResolveCache.set(uid, p);
    return p;
  }

  
  private async fetchMembersPage(chatId: number, offset: number, query: string = ''): Promise<void> {
    if (this.membersLoading) return;
    this.membersLoading = true;
    try {
      const res = await TDLibService.getInstance().getChatMembers(chatId, MEMBER_PAGE_SIZE, query, offset);
      const rawMembers = res['members'] as Record<string, Object>[] | undefined;
      const list: MemberEntry[] = [];
      let foundAdmin: boolean = false;
      if (rawMembers) {
        // 串行 await getUser(N 次) 改 16 并发分批 (大群 200+ 成员原需 5-10s, 现 <1s);
        // getUser 经 memberUserResolveCache 去重 (在途合并 + 跨 tab/事件回写复用, 零额外 RPC)
        const BATCH = 16;
        for (let i = 0; i < rawMembers.length; i += BATCH) {
          const batch = rawMembers.slice(i, i + BATCH);
          const results = await Promise.all(batch.map(async (m: Record<string, Object>): Promise<MemberEntry | undefined> => {
            const sender = m['member_id'] as Record<string, Object> | undefined;
            const uid = sender ? (sender['user_id'] as number) : 0;
            if (uid <= 0) return undefined;
            const tg = await this.resolveMemberUser(uid);
            if (tg === undefined) return undefined;
            // 角色: status 的 @type 前缀 → creator/administrator/member
            const st = m['status'] as Record<string, Object> | undefined;
            const stType: string = st ? String(st['@type'] ?? '') : '';
            let role: string = 'member';
            if (stType === 'chatMemberStatusCreator') role = 'owner';
            else if (stType === 'chatMemberStatusAdministrator') role = 'admin';
            return { user: tg, role: role } as MemberEntry;
          }));
          for (const r of results) {
            if (r) {
              // isAdmin 基于已加载的累计成员集合 (非仅首页; 大群自己可能在后续页)
              if (r.user.id === this.myId) {
                if (r.role === 'owner' || r.role === 'admin') foundAdmin = true;
              }
              list.push(r);
            }
          }
        }
      }
      // 竞态保护: 期间切了会话则丢弃
      if (this.dialog === undefined || this.dialog.id !== chatId) return;
      if (query.length > 0) {
        // 搜索结果整表替换 (过期搜索丢弃)
        if (this.memberQuery.trim() !== query) return;
        this.memberDs.reset(list);
        this.membersHasMore = false;
        if (foundAdmin) this.isAdmin = true;   // 搜索结果中发现自己是管理员同样累计
      } else {
        // 追加一页 + 游标推进 (期间用户开始搜索则丢弃, 由搜索整表替换)
        if (this.memberQuery.trim().length > 0) return;
        this.memberDs.append(list);
        this.memberOffset += list.length;
        this.membersHasMore = list.length >= MEMBER_PAGE_SIZE;
        if (foundAdmin) this.isAdmin = true;
      }
    } catch (e) {
      // 竞态保护: 期间切了会话则丢弃 (旧会话失败不污染新会话)
      if (this.dialog === undefined || this.dialog.id !== chatId) return;
      // 权限类错误 (频道/私密大群成员名单不向普通成员开放) → 成员区显示权限提示而非空列表
      if (this.isMemberListForbidden(e)) {
        this.membersForbidden = true;
      } else if (query.length > 0) {
        // 搜索失败保留原列表
      } else {
        this.getUIContext().getPromptAction().showToast({ message: this.rs('infopanel_members_load_failed', '成员加载失败') });
      }
    } finally {
      // 竞态保护: 期间切了会话则不清标志 (防旧会话 finally 误清新会话在途加载)
      if (this.dialog !== undefined && this.dialog.id === chatId) {
        this.membersLoading = false;
        // 清空搜索的恢复请求曾被首行 loading 守卫丢弃 → 加载完成后补拉全量首页
        if (this.pendingMembersReset) {
          if (this.memberQuery.trim().length > 0) {
            // 等待期间用户又输入了新搜索词 → 由新搜索接管, 作废待办恢复 (防其覆盖新搜索态)
            this.pendingMembersReset = false;
          } else {
            this.pendingMembersReset = false;
            await this.resetMembersToFullList();
          }
        } else if (this.pendingSearchQuery.length > 0) {
          // 搜索请求曾被首行 loading 守卫静默丢弃 → 加载完成后补跑 (防搜索框已更新而列表停旧结果);
          // 补跑期间的新输入由 doMemberSearch 重新登记, 逐级收敛到最新词
          const q = this.pendingSearchQuery;
          this.pendingSearchQuery = '';
          await this.fetchMembersPage(this.dialog.id, 0, q);
        }
      }
    }
  }

  
  private async loadMoreMembers(): Promise<void> {
    // 群/频道 chat_id 为负, 仅 0 为非法 (契约 §4 执行规则 3)
    if (!this.dialog || this.dialog.id === 0) return;
    if (this.memberQuery.trim().length > 0) return; // 搜索结果态不分页
    if (!this.membersHasMore || this.membersLoading) return;
    await this.fetchMembersPage(this.dialog.id, this.memberOffset);
  }

  
  private onMemberTabChange(v: string): void {
    this.memberTab = v;
    if (v === 'admins' && this.dialog && !this.adminLoaded && !this.adminLoading) {
      this.loadAdministrators(this.dialog.id);
    }
  }

  
   /**
   *  解析参照 fetchMembersPage: member_id.user_id + status 角色 (creator→owner) */
  private async loadAdministrators(chatId: number): Promise<void> {
    if (this.adminLoading) return;
    this.adminLoading = true;
    try {
      const res = await TDLibService.getInstance().getChatAdministrators(chatId);
      const rawMembers = res['members'] as Record<string, Object>[] | undefined;
      const list: MemberEntry[] = [];
      if (rawMembers) {
        // 管理员通常已随成员列表解析过 (memberUserResolveCache 命中零 RPC); 未命中同款去重解析
        for (const m of rawMembers) {
          const sender = m['member_id'] as Record<string, Object> | undefined;
          const uid = sender ? (sender['user_id'] as number) : 0;
          if (uid <= 0) continue;
          const tg = await this.resolveMemberUser(uid);
          if (tg === undefined) continue; // 单个用户解析失败跳过
          const st = m['status'] as Record<string, Object> | undefined;
          const stType: string = st ? String(st['@type'] ?? '') : '';
          // 管理员过滤器下只会是 creator/administrator
          const role: string = stType === 'chatMemberStatusCreator' ? 'owner' : 'admin';
          list.push({ user: tg, role: role } as MemberEntry);
        }
      }
      // 竞态保护: 期间切了会话则丢弃
      if (this.dialog === undefined || this.dialog.id !== chatId) return;
      this.adminDs.reset(list);
      this.adminLoaded = true;
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: this.rs('infopanel_admins_load_failed', '管理员加载失败') });
    } finally {
      // 竞态保护: 期间切了会话则不清标志 (防旧会话 finally 误清新会话在途加载)
      if (this.dialog !== undefined && this.dialog.id === chatId) {
        this.adminLoading = false;
      }
    }
  }

  
  private onMemberQuery(v: string): void {
    this.memberQuery = v;
    if (this.memberSearchTimer >= 0) {
      clearTimeout(this.memberSearchTimer);
    }
    const q = v.trim();
    this.memberSearchTimer = setTimeout(() => {
      this.doMemberSearch(q);
    }, 300) as number;
  }

  
  private async doMemberSearch(q: string): Promise<void> {
    // 群/频道 chat_id 为负, 仅 0 为非法 (契约 §4 执行规则 3)
    if (!this.dialog || this.dialog.id === 0) return;
    if (q.length > 0) {
      // 新搜索接管, 作废尚未执行的清空恢复 (防其完成后重复拉全量)
      this.pendingMembersReset = false;
      if (this.membersLoading) {
        // 上一轮分页/搜索仍在途: 直接重拉会被 fetchMembersPage 首行 loading 守卫静默丢弃,
        // 记录待办等加载完成后补跑 (否则搜索框已更新而列表停旧结果)
        this.pendingSearchQuery = q;
        return;
      }
      await this.fetchMembersPage(this.dialog.id, 0, q);
    } else {
      // 清空搜索 → 恢复分页列表 (重置游标从首页重新加载); 先作废在途搜索补跑 (防旧词补跑覆盖全量列表)
      this.pendingSearchQuery = '';
      if (this.membersLoading) {
        // 上一轮搜索仍在途: 直接重拉会被 fetchMembersPage 首行 loading 守卫静默丢弃,
        // 置标志等加载完成后补拉 (否则搜索框已空而列表仍停旧结果, 且 totalCount>0 早退也无法恢复)
        this.pendingMembersReset = true;
        return;
      }
      await this.resetMembersToFullList();
    }
  }

  
  private async resetMembersToFullList(): Promise<void> {
    // 群/频道 chat_id 为负, 仅 0 为非法 (契约 §4 执行规则 3)
    if (!this.dialog || this.dialog.id === 0) return;
    this.memberDs.reset([]);
    this.memberOffset = 0;
    this.membersHasMore = true;
    await this.fetchMembersPage(this.dialog.id, 0);
  }

  
   /**
   *  频道与私密大群对普通成员不开放成员名单, 服务端以此拒绝 getSupergroupMembers/searchChatMembers) */
  private isMemberListForbidden(e: Object): boolean {
    return this.actions.isMemberListForbidden(e);
  }

  
  private clearMemberSearch(): void {
    if (this.memberSearchTimer >= 0) {
      clearTimeout(this.memberSearchTimer);
      this.memberSearchTimer = -1;
    }
    // 一并作废搜索补跑/清空恢复待办 (切会话/面板销毁路径, 防残留标志触发旧会话请求)
    this.pendingSearchQuery = '';
    this.pendingMembersReset = false;
  }

  
  private clearMyIdRetry(): void {
    if (this.myIdRetryTimer >= 0) {
      clearTimeout(this.myIdRetryTimer);
      this.myIdRetryTimer = -1;
    }
  }

  
  @Local slowModeSeconds: number = 0;
  
  @Local autoDeleteSeconds: number = 0;
  // R41 A4: 密聊自毁计时器秒数 (0=关闭; 数据源 getSecretChat.ttl — fork 密聊分支不改
  // chat.message_auto_delete_time, __tdChat 无权威值; 选择后本地回写, loadSecretChat 重载更正)
  @Local secretTtlSeconds: number = 0;

  
   /**
   *  入参 tick (infoTick 值) 由 build 读取建立 @State 依赖:
   *  __tdChat 计数原地变更 (TGDialog 非 @Observed) 时 onChangeCb bump tick 强制重渲染 */
  private memberCountLabel(tick: number): string {
    return this.actions.memberCountLabel(this.dialog, this.showMembers, tick);
  }

  private slowModeLabel(): string {
    return this.actions.slowModeLabel(this.slowModeSeconds);
  }

  
  private showSlowModeMenu(): void {
    // 委托 InfoPanelActions: 选单/慢速 RPC/竞态保护在 actions 内, 结果经 onSlowModeChanged 回写
    if (!this.dialog) return;
    this.actions.showSlowModeMenu(this.dialog.id);
  }

  
  private autoDeleteLabel(): string {
    return this.actions.autoDeleteLabel(this.autoDeleteSeconds);
  }

  
  private showAutoDeleteMenu(): void {
    // 委托 InfoPanelActions: 选单/自动删除 RPC/竞态保护在 actions 内, 结果经 onAutoDeleteChanged 回写
    if (!this.dialog) return;
    this.actions.showAutoDeleteMenu(this.dialog.id);
  }

  /** R41 A4: 密聊自毁计时器当前值文案 (档位 关闭/1 秒/5 秒/1 分钟/1 小时/1 天, R49 F33 扩展) */
  private secretTtlLabel(): string {
    if (this.secretTtlSeconds <= 0) return this.rs('infoact_close', '关闭');
    if (this.secretTtlSeconds === 1) return this.rs('infoact_1s', '1 秒');
    if (this.secretTtlSeconds === 5) return this.rs('infoact_5s', '5 秒');
    if (this.secretTtlSeconds === 60) return this.rs('infoact_1m', '1 分钟');
    if (this.secretTtlSeconds === 3600) return this.rs('infoact_1h', '1 小时');
    if (this.secretTtlSeconds === 86400) return this.rs('infoact_1d', '1 天');
    // 非档位值 (他端可设 2-15s/30s 等, 跨端回流) 直显秒数兜底, 不落错误档位文案;
    // i18n: 经 rs('infoact_secs', '%1$d 秒') 资源取词 (X07 登记, X11 落盘 base/en_US)
    return this.rs('infoact_secs', '%1$d 秒', this.secretTtlSeconds);
  }

  /** R41 A4: 密聊自毁计时器选单 → setChatMessageAutoDeleteTime (密聊 chat.id 直传)。
   *  档位 关闭/1 秒/5 秒/1 分钟/1 小时/1 天 (0/1/5/60/3600/86400, R49 F33 扩展至
   *  tdesktop 对齐 6 档); 聊天级密聊 TTL 在 TDLib 侧零约束 (MessagesManager.cpp:30239
   *  仅 ttl<0 校验、:30267 SecretChat break 秒级直透; SecretChatsManager.cpp:159-164
   *  send_set_ttl_message 无档位校验 — R48 A22 实证), 走 R40 FIX-03 双路径① — fork 既有
   *  公开方法已可对密聊生效 (Requests.cpp:5708 → set_dialog_message_ttl 密聊分支 :30268-30292 →
   *  SecretChatsManager::send_set_ttl_message), 零 fork 依赖 (setChatMessageTtl 新封装
   *  即 A3 未落地, 登记见报告 §五); 60s 硬上限 (MessageSelfDestructType.cpp:47-50
   *  MAX_PRIVATE_MESSAGE_TTL=60, R30-W5 实证) 仅约束逐条媒体自毁 (RECORD_TTL_OPTIONS),
   *  与本聊天级 TTL 档位语义分离 */
  private showSecretTtlMenu(): void {
    if (!this.dialog) return;
    const chatId = this.dialog.id; // 弹窗前捕获 (确认期间切会话 dialog 会变)
    this.getUIContext().getPromptAction().showActionMenu({
      title: this.rs('infopanel_secret_ttl', '自毁计时器'),
      buttons: [
        { text: this.rs('infoact_close', '关闭'), color: $r('app.color.pc_accent') },
        { text: this.rs('infoact_1s', '1 秒'), color: $r('app.color.pc_accent') },
        { text: this.rs('infoact_5s', '5 秒'), color: $r('app.color.pc_accent') },
        { text: this.rs('infoact_1m', '1 分钟'), color: $r('app.color.pc_accent') },
        { text: this.rs('infoact_1h', '1 小时'), color: $r('app.color.pc_accent') },
        { text: this.rs('infoact_1d', '1 天'), color: $r('app.color.pc_accent') },
      ],
    }).then(async (res: promptAction.ActionMenuSuccessResponse) => {
      const times: number[] = [0, 1, 5, 60, 3600, 86400];
      if (res.index >= 0 && res.index < times.length) {
        const secs = times[res.index];
        try {
          await TDLibService.getInstance().setChatMessageAutoDeleteTime(chatId, secs);
          // 竞态保护: await 期间切了会话则丢弃 (旧会话 TTL 结果不得写入新会话)
          if (this.dialog === undefined || this.dialog.id !== chatId) return;
          this.secretTtlSeconds = secs;
          this.getUIContext().getPromptAction().showToast({
            message: secs > 0 ? this.rs('infopanel_secret_ttl_on', '自毁计时器已开启') : this.rs('infopanel_secret_ttl_off', '自毁计时器已关闭')
          });
        } catch (e) {
          if (this.dialog === undefined || this.dialog.id !== chatId) return;
          this.getUIContext().getPromptAction().showToast({ message: this.rs('infoact_op_failed', '操作失败') });
        }
      }
    }).catch(() => {});
  }

  
  private banMember(m: MemberEntry): void {
    this.getUIContext().getPromptAction().showActionMenu({
      title: this.rs('infopanel_ban_tpl', '封禁「') + (m.user.firstName + ' ' + m.user.lastName).trim() + this.rs('quote_close', '」'),
      buttons: [
        { text: this.rs('infoact_dialog_cancel', '取消'), color: $r('app.color.pc_text_secondary') },
        { text: this.rs('duration_1h', '1 小时'), color: $r('app.color.pc_red') },
        { text: this.rs('infoact_autodel_1d', '1 天'), color: $r('app.color.pc_red') },
        { text: this.rs('infoact_autodel_1w', '1 周'), color: $r('app.color.pc_red') },
        { text: this.rs('forever', '永久'), color: $r('app.color.pc_red') },
      ],
    }).then(async (res: promptAction.ShowDialogSuccessResponse) => {
      const now = Math.floor(Date.now() / 1000);
      const untils: number[] = [0, now + 3600, now + 86400, now + 604800, 0];
      if (res.index > 0 && res.index < untils.length && this.dialog) {
        try {
          await TDLibService.getInstance().banChatMember(this.dialog.id, m.user.id, untils[res.index]);
          this.getUIContext().getPromptAction().showToast({ message: this.rs('infopanel_banned', '已封禁') });
        } catch (e) {
          this.getUIContext().getPromptAction().showToast({ message: this.rs('infoact_op_failed_perm', '操作失败 (可能权限不足)') });
        }
      }
    }).catch(() => {});
  }

  
  private removeMember(m: MemberEntry): void {
    if (!this.dialog) return;
    const name: string = (m.user.firstName + ' ' + m.user.lastName).trim();
    const chatId = this.dialog.id; // 弹窗前捕获 (确认期间切会话 dialog 会变)
    // PC_37: 超级群踢人须 banned 语义 (chatMemberStatusBanned, tl:2499); 基础群保持 left
    this.getUIContext().getPromptAction().showDialog({
      title: this.rs('infopanel_remove_member', '移除成员'),
      message: this.rs('infopanel_remove_member_confirm', '确定将「%1$s」移出群组？', name),
      buttons: [
        { text: this.rs('infoact_dialog_cancel', '取消'), color: $r('app.color.pc_text_secondary') },
        { text: this.rs('remove', '移除'), color: $r('app.color.pc_red') },
      ],
    }).then(async (res: promptAction.ShowDialogSuccessResponse) => {
      if (res.index === 1) {
        try {
          if (this.dialog !== undefined && this.dialog.chatType === ChatType.Supergroup) {
            // 超级群踢人: removeChatMember 固定 Left (TDLibService) 会被服务端拒绝/语义错误
            // → Y02a 收敛: setChatMemberStatus 封装 + banned 语义 (chatMemberStatusBanned, tl:2499)
            const sender: Record<string, Object> = { '@type': 'messageSenderUser', 'user_id': m.user.id };
            const status: Record<string, Object> = { '@type': 'chatMemberStatusBanned', 'banned_until_date': 0 };
            await TDLibService.getInstance().setChatMemberStatus(chatId, sender, status);
          } else {
            // 基础群: left 语义 (成员可被重新添加)
            await TDLibService.getInstance().removeChatMember(chatId, m.user.id);
          }
          this.memberDs.removeById(m.user.id);   // 数据源同步移除
          this.adminDs.removeById(m.user.id);    // 管理员列表同步移除 (已加载时)
          this.getUIContext().getPromptAction().showToast({ message: this.rs('removed', '已移除') });
        } catch (e) {
          this.getUIContext().getPromptAction().showToast({ message: this.rs('infopanel_remove_failed', '移除失败') });
        }
      }
    }).catch(() => {});
  }

  /**
   * R49 F66 (B02-3): 成员变更实时回写 (updateChatMember tl:11078; 载荷 chat_id + old_chat_member/
   * new_chat_member:chatMember{member_id:MessageSender, status:ChatMemberStatus} tl:2508)。
   * 原零消费 → 成员加入/离开/升管不实时, 群成员列表仅本端操作后本地回写 (见 removeMember)。
   * 他端/他设备变更即时刷新: 移除/封禁删行, 加入/角色变更删旧插新 (append 按角色组插位)。
   * 仅处理当前会话; 成员数角标由 Dialogs updateBasicGroup/updateSupergroupFullInfo/
   * updateChatOnlineMemberCount 增量维护 (R49-F67), 本分支不重复。 */
  private handleMemberUpdate(update: Record<string, Object>): void {
    if (this.dialog === undefined) return;
    if ((update['chat_id'] as number) !== this.dialog.id) return;  // 仅当前会话成员变更
    const newMember = update['new_chat_member'] as Record<string, Object> | undefined;
    if (!newMember) return;
    const sender = newMember['member_id'] as Record<string, Object> | undefined;
    const uid: number = sender ? (sender['user_id'] as number) : 0;
    if (uid <= 0) return;  // 仅用户成员 (渠道/未知 id 忽略)
    const st = newMember['status'] as Record<string, Object> | undefined;
    const stType: string = st ? String(st['@type'] ?? '') : '';
    const oldSt = update['old_chat_member'] as Record<string, Object> | undefined;
    const oldStatus = oldSt ? (oldSt['status'] as Record<string, Object> | undefined) : undefined;
    const oldType: string = oldStatus ? String(oldStatus['@type'] ?? '') : '';
    if (oldType === stType) return;  // 状态未变 (邀请人/日期等元数据变更) → 列表无影响
    if (stType === 'chatMemberStatusLeft' || stType === 'chatMemberStatusBanned') {
      // 移除/封禁: 成员 + 管理员列表同步删除 (id→索引 O(1))
      this.memberDs.removeById(uid);
      this.adminDs.removeById(uid);
      if (uid === this.myId) this.checkMembership();  // 自己被移除 → 重测加入/管理态
      return;
    }
    // 加入/角色变更 (Member/Administrator/Creator): 搜索态由服务端过滤整表接管, 增量回写跳过
    if (this.memberQuery.trim().length > 0) return;
    this.upsertMemberEntry(uid, stType);
  }

  /** R49 F66 (B02-3): 加入/角色变更增量回写 — 取用户后删旧插新 (append 按角色组排序插位;
   *  用户经 memberUserResolveCache 解析, 列表内用户零 RPC) */
  private async upsertMemberEntry(uid: number, stType: string): Promise<void> {
    const chatId = this.dialog ? this.dialog.id : 0;
    try {
      const tg = await this.resolveMemberUser(uid);
      if (tg === undefined) return;
      // 竞态保护: 期间切了会话/进入搜索态则丢弃 (旧会话成员不得写入新会话)
      if (this.dialog === undefined || this.dialog.id !== chatId) return;
      if (this.memberQuery.trim().length > 0) return;
      // 角色映射对齐 fetchMembersPage: creator→owner / administrator→admin / 其余 member
      const role: string = stType === 'chatMemberStatusCreator' ? 'owner'
        : (stType === 'chatMemberStatusAdministrator' ? 'admin' : 'member');
      const entry: MemberEntry = { user: tg, role: role };
      this.memberDs.removeById(uid);   // 已在列表 (角色变更): 先删, append 重新插位
      this.memberDs.append([entry]);   // 不在列表 (新加入): 直接按角色组补入
      if (this.adminLoaded) {          // 管理员 tab 已加载 → 同步增删
        this.adminDs.removeById(uid);
        if (role === 'admin' || role === 'owner') {
          this.adminDs.append([entry]);
        }
      }
      if (uid === this.myId) this.checkMembership();  // 自己被升管/降管 → 重测管理态
    } catch (e) {
      // 用户拉取失败: 放弃增量回写 (下次展开重拉全量自愈)
    }
  }

  
  private leaveChat(): void {
    if (!this.dialog) return;
    this.actions.leaveChat(this.dialog.id, this.dialog.isChannel, this.dialog.title);
  }

  
   /**
   *  已读 → markChatAsRead :2345 清真实未读; 未读 → toggleChatUnread :2363 标记未读) */
  private async toggleMarkUnread(): Promise<void> {
    if (!this.dialog) return;
    await this.actions.toggleMarkUnread(this.dialog.id, this.dialog.unreadCount > 0 || this.dialog.markAsUnread);
  }

  
  private async toggleViewAsTopics(): Promise<void> {
    if (!this.dialog) return;
    const chatId = this.dialog.id; // await 前捕获 (期间切会话不得污染新会话)
    const next: boolean = !this.viewAsTopics;
    try {
      // Y02a 收敛: toggleChatViewAsTopics 封装 (tl:10562)
      await TDLibService.getInstance().toggleChatViewAsTopics(chatId, next);
      // 竞态保护: 期间切了会话则丢弃 (旧会话切换结果不得写入新会话)
      if (this.dialog === undefined || this.dialog.id !== chatId) return;
      this.viewAsTopics = next;
      // 同步共享 TGDialog 论坛标志 (本应用以 view_as_topics 代论坛判定, TDLibMappers:1613):
      // 消息视图隐藏话题条/话题管理入口, 主题视图恢复 (History.loadTopicsIfForum 按 isForum 分流)
      this.dialog.isForum = next;
      History.getInstance().loadTopicsIfForum(chatId);
      this.getUIContext().getPromptAction().showToast({ message: next ? this.rs('infopanel_view_topics', '已切换为主题视图') : this.rs('infopanel_view_messages', '已切换为消息视图') });
    } catch (e) {
      if (this.dialog === undefined || this.dialog.id !== chatId) return;
      this.getUIContext().getPromptAction().showToast({ message: this.rs('infoact_op_failed', '操作失败') });
    }
  }

  
  /** 升级基础群为超级群 (upgradeBasicGroupChatToSupergroupChat, tl:12562; 群主操作)。
   *  成功后服务端推 updateBasicGroup{upgraded_to_supergroup_id} (Dialogs 移除旧会话) +
   *  updateChat(新 supergroup chat); 据返回 Chat.id 经 UiStore.openChat 跳转新会话
   *  (打开链唯一入口, 契约 §4.2; 与 startSecretChat :675 同链路, 替代原 postSticky 扇出)。 */
  private async upgradeBasicGroup(): Promise<void> {
    if (!this.dialog) return;
    const chatId = this.dialog.id;
    try {
      const newChat = await TDLibService.getInstance().upgradeBasicGroupChatToSupergroupChat(chatId);
      // 竞态保护: 期间切了会话则仅 toast 不跳转
      if (this.dialog === undefined || this.dialog.id !== chatId) return;
      this.getUIContext().getPromptAction().showToast({ message: this.rs('infopanel_upgrade_done', '已升级为超级群组') });
      // 旧 basic_group 会话由 Dialogs updateBasicGroup 分支移除; 新 supergroup 会话由
      // updateChat 添加。据返回 Chat.id 触发会话切换 (UiStore.openChat 唯一入口, 同值重开也生效)
      // 新 supergroup chat.id 为负 (超级群/频道 ≤ -1e12), 只拒绝 0 (契约 §4 执行规则 3)
      const newId = newChat['id'] as number;
      if (newId !== undefined && newId !== null && newId !== 0) {
        UiStore.getInstance().openChat(newId, undefined, 'InfoPanel.upgradeBasicGroup');
      }
    } catch (e) {
      if (this.dialog === undefined || this.dialog.id !== chatId) return;
      this.getUIContext().getPromptAction().showToast({ message: this.rs('infoact_op_failed', '操作失败') });
    }
  }

  /** 切换超级群论坛身份 (toggleSupergroupIsForum, tl:19337; 管理员操作, 仅超级群非频道)。
   *  开启后 supergroup.is_forum=true, 服务端自动创建 General 话题; 关闭后已存在话题保留但视图退回普通消息流。
   *  成功后乐观更新 dialog.isForum/isForumChat, 服务端经 updateSupergroup + updateChat 回灌最终态
   *  (chat.view_as_topics 随 is_forum 同步, mapper:72 据 view_as_topics 设 isForum)。 */
  private async toggleForum(): Promise<void> {
    if (!this.dialog) return;
    const chatId = this.dialog.id;
    const next: boolean = !this.dialog.isForum;
    try {
      await TDLibService.getInstance().toggleSupergroupIsForum(chatId, next);
      // 竞态保护: 期间切了会话则丢弃
      if (this.dialog === undefined || this.dialog.id !== chatId) return;
      this.dialog.isForum = next;
      this.isForumChat = next;
      this.getUIContext().getPromptAction().showToast({
        message: next ? this.rs('infopanel_forum_enabled', '已开启论坛') : this.rs('infopanel_forum_disabled', '已关闭论坛')
      });
    } catch (e) {
      if (this.dialog === undefined || this.dialog.id !== chatId) return;
      this.getUIContext().getPromptAction().showToast({ message: this.rs('infoact_op_failed', '操作失败') });
    }
  }

  private async reportChatAction(): Promise<void> {
    if (!this.dialog) return;
    await this.actions.reportChatAction(this.dialog.id);
  }

  
   /**
   *  39-5: 超级群管理员追加 举报滥用/反垃圾误报 (reportSupergroupSpam/reportSupergroupAntiSpamFalsePositive
   *  均需管理员权限, td_api.h:56664/56686);
   *  以主题查看仅论坛超群显示 (isForumChat 持久身份, 切换消息视图后仍可切回); 文案按当前状态动态渲染;
   *  showActionMenu 按钮上限 6: 论坛超群管理员 6 项为满额, 其余 ≤5, 多余槽位 undefined) */
  private showMoreMenu(): void {
    if (!this.dialog) return;
    const d = this.dialog;
    const isForum: boolean = this.isForumChat;
    // 超级群管理员 (群主/管理员) 可见滥用举报与反垃圾误报
    // (TGDialog 无 isSupergroup 字段, 以 chatType 判定; mapper: chatTypeSupergroup&&!isChannel → ChatType.Supergroup)
    const sgAdmin: boolean = d.chatType === ChatType.Supergroup && this.isAdmin;
    const exitLabel: string = d.isChannel ? this.rs('infoact_leave_channel', '退订频道') : this.rs('infoact_leave_group', '退出群组');
    const items: string[] = [exitLabel, d.unreadCount > 0 || d.markAsUnread ? this.rs('mark_read', '标为已读') : this.rs('mark_unread', '标为未读')];
    if (isForum) items.push(this.viewAsTopics ? this.rs('infopanel_view_as_messages', '以消息查看') : this.rs('infopanel_view_as_topics', '以主题查看'));
    items.push(this.rs('infopanel_report_chat', '举报会话'));
    if (sgAdmin) {
      items.push(this.rs('infopanel_report_abuse', '举报滥用'));
      items.push(this.rs('infopanel_report_spam_mistake', '反垃圾误报'));
    }
    // showActionMenu 按钮上限 6: 论坛超群管理员 6 项为满额, 其余 ≤5, 多余槽位 undefined。
    // buttons 参数类型为 SDK 固定 6 元组 (末 5 位可空): 槽 0 恒有值 (items 恒 ≥2 项,
    // 原槽 0 条件表达式含 undefined 分支 → 不兼容非可空 Button, 故直接赋值),
    // 空槽传 undefined 即不渲染 (ArkTS 元组可空槽位 + 上下文类型接受对象字面量)
    // R53 007 P3: tdesktop 惯例仅危险操作红字 — 槽 0 (退出/退订) 红, 举报类槽位常规色
    const buttons: [promptAction.Button, promptAction.Button?, promptAction.Button?, promptAction.Button?, promptAction.Button?, promptAction.Button?] = [
      { text: items[0], color: $r('app.color.pc_red') },
      items.length > 1 ? { text: items[1], color: $r('app.color.pc_text') } : undefined,
      items.length > 2 ? { text: items[2], color: $r('app.color.pc_text') } : undefined,
      items.length > 3 ? { text: items[3], color: $r('app.color.pc_text') } : undefined,
      items.length > 4 ? { text: items[4], color: $r('app.color.pc_text') } : undefined,
      items.length > 5 ? { text: items[5], color: $r('app.color.pc_text') } : undefined,
    ];
    this.getUIContext().getPromptAction().showActionMenu({
      title: this.rs('a11y_more', '更多'),
      buttons: buttons,
    }).then(async (res: promptAction.ActionMenuSuccessResponse) => {
      // 动作按 items 扁平索引对齐: 0 退出 / 1 标为已读未读 / [2 主题切换(仅论坛)] / 举报会话 / 举报滥用 / 反垃圾误报
      let idx: number = res.index;
      if (idx < 0 || idx >= items.length) return;
      if (idx === 0) {
        this.leaveChat();
        return;
      }
      idx -= 1;
      if (idx === 0) {
        await this.toggleMarkUnread();
        return;
      }
      idx -= 1;
      if (isForum) {
        if (idx === 0) {
          await this.toggleViewAsTopics();
          return;
        }
        idx -= 1;
      }
      if (idx === 0) {
        await this.reportChatAction();
      } else if (idx === 1 && sgAdmin) {
        await this.openReportMsgDialog('abuse');
      } else if (idx === 2 && sgAdmin) {
        await this.openReportMsgDialog('falsePositive');
      }
    }).catch(() => {});
  }

  // ==================== 39-5: 超级群滥用举报 / 反垃圾误报 (消息 ID 输入弹窗) ====================

  
   /**
   *  message_ids[]; reportSupergroupAntiSpamFalsePositive td_api.h:56664: supergroup_id + message_id;
   *  均需管理员权限, 返回 ok 直接, 非四态分派。群菜单无消息上下文 (PC 端为消息菜单入口),
   *  简化弹窗输入 message_id; 先解析 supergroup_id (chat.type, 同 ChatPermissionsPanel 范式) */
  private async openReportMsgDialog(kind: string): Promise<void> {
    if (!this.dialog || this.dialog.chatType !== ChatType.Supergroup || !this.isAdmin) return;
    const chatId = this.dialog.id; // await 前捕获 (期间切会话不得污染新会话)
    try {
      const chat = await TDLibService.getInstance().getChat(chatId);
      const type = chat['type'] as Record<string, Object> | undefined;
      const sgId: number = (type !== undefined && type['@type'] === 'chatTypeSupergroup') ? ((type['supergroup_id'] as number) ?? 0) : 0;
      // 竞态保护: 期间切了会话则丢弃
      if (this.dialog === undefined || this.dialog.id !== chatId) return;
      if (sgId === 0) {
        this.getUIContext().getPromptAction().showToast({ message: this.rs('infopanel_chat_info_failed', '无法获取群信息') });
        return;
      }
      this.reportMsgSgId = sgId;
      this.reportMsgKind = kind;
      this.reportMsgInput = '';
      const p = new ReportMsgIdParams();
      p.title = kind === 'abuse' ? this.rs('infopanel_report_abuse_msg', '举报滥用消息') : this.rs('infopanel_report_spam_mistake', '反垃圾误报');
      p.onSubmit = (): void => { this.submitReportMsgAction(); };
      p.onCancel = (): void => { this.closeReportMsgDialog(); };
      this.getUIContext().getPromptAction().openCustomDialog({ // 12+: 自定义弹窗
        builder: (): void => { this.reportMsgIdDialogContent(p) },
        autoCancel: true,
        width: 340,
        cornerRadius: 14,
      }).then((id: number) => {
        this.reportMsgDialogId = id;
      }).catch(() => {
        // 打开失败 (极少): 静默
      });
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: this.rs('infoact_op_failed', '操作失败') });
    }
  }

  
  private async submitReportMsgAction(): Promise<void> {
    const ui = this.getUIContext();
    const idText: string = this.reportMsgInput.trim();
    const msgId: number = Number(idText);
    if (!/^\d+$/.test(idText) || !Number.isSafeInteger(msgId) || msgId <= 0) {
      ui.getPromptAction().showToast({ message: this.rs('infopanel_msg_id_invalid', '请输入有效的消息 ID') });
      return;
    }
    if (this.reportMsgSgId === 0) {
      this.closeReportMsgDialog();
      return;
    }
    try {
      if (this.reportMsgKind === 'abuse') {
        // Y02a 收敛: reportSupergroupSpam 封装 (tl:13391)
        await TDLibService.getInstance().reportSupergroupSpam(this.reportMsgSgId, [msgId]);
      } else {
        // Y02a 收敛: reportSupergroupAntiSpamFalsePositive 封装 (tl:13428)
        await TDLibService.getInstance().reportSupergroupAntiSpamFalsePositive(this.reportMsgSgId, msgId);
      }
      this.closeReportMsgDialog();
      ui.getPromptAction().showToast({ message: this.rs('infopanel_reported', '已举报') });
    } catch (e) {
      ui.getPromptAction().showToast({ message: this.rs('report_failed', '举报失败') });
    }
  }

  
  private closeReportMsgDialog(): void {
    if (this.reportMsgDialogId > 0) {
      try {
        this.getUIContext().getPromptAction().closeCustomDialog(this.reportMsgDialogId); // 12+: 同步关闭自定义弹窗
      } catch (e) {
        // 弹窗已销毁/关闭: 静默
      }
      this.reportMsgDialogId = 0;
    }
  }

  
   /** 举报消息 ID 输入弹窗 (openCustomDialog 自绘卡片; 背景/文字随主题资源, 与面板 pc_* 同源,
   *  双主题自适应 — R52 复核: 原固定浅色在深色模式下与整体割裂, 已资源化) */
  @Builder
  reportMsgIdDialogContent(p: ReportMsgIdParams) {
    Column() {
      Text(p.title)
        .fontSize(16)
        .fontWeight(FontWeight.Bold)
        .fontColor($r('app.color.pc_text'))
        .margin({ bottom: 12 })

      TextInput({ text: this.reportMsgInput, placeholder: this.rs('infopanel_msg_id_hint', '输入消息 ID') })
        .type(InputType.Number)
        .fontSize(14)
        .width('100%')
        .height(40)
        .borderRadius(8)
        .backgroundColor($r('app.color.pc_input_bg'))
        .onChange((v: string) => { this.reportMsgInput = v; })

      Row({ space: 12 }) {
        Button(this.rs('infoact_dialog_cancel', '取消'))
          .fontSize(14)
          .height(36)
          .layoutWeight(1)
          .backgroundColor($r('app.color.pc_input_bg'))
          .fontColor($r('app.color.pc_text'))
          .onClick(() => { p.onCancel(); })
        Button(this.rs('report_text_submit', '提交'))
          .fontSize(14)
          .height(36)
          .layoutWeight(1)
          .backgroundColor($r('app.color.pc_accent'))
          .fontColor(Color.White)
          .onClick(() => { p.onSubmit(); })
      }
      .width('100%')
      .margin({ top: 12 })
    }
    .width(300)
    // 分屏/折叠外屏 (<320vp) 兜底不溢出
    .constraintSize({ maxWidth: '90%' })
    .padding(20)
    .borderRadius(12)
    .backgroundColor($r('app.color.pc_bg'))
    .shadow({ radius: 16, color: $r('app.color.pc_shadow'), offsetX: 0, offsetY: 4 })
  }

  private typeLabel(): string {
    return this.actions.typeLabel(this.dialog);
  }

  
   /**
   *  入参 tick 同 memberCountLabel (infoTick @State 依赖, 计数原地变更时强制重渲染) */
  private headerSubtitleLabel(tick: number): string {
    return this.actions.headerSubtitleLabel(this.dialog, tick);
  }

  
   /**
   *  updateChatDescription/updateSupergroupFullInfo 维护写入 (Dialogs.ets);
   *  经 Dialogs.getById 读最新值 (live 兜底, 归档/文件夹会话亦可命中), 非空才返回。
   *  入参 tick 同 headerSubtitleLabel (infoTick @State 依赖, 描述原地变更时强制重渲染) */
  private chatDescriptionLabel(tick: number): string {
    return this.actions.chatDescriptionLabel(this.dialog, tick);
  }

  // ==================== R49 F56: 单会话导出 (对齐 PC 会话菜单「导出聊天记录」) ====================

  /**
   * 单会话导出入口: 快照 chatId/title → 确认框 (R27-FIX-L11a 安全提示同款语义: 范围/沙箱可见性)
   * → ExportService.start(chatId) 单会话模式 → 进度覆盖层 (取消按钮) → 完成分享/取消/失败收尾。
   * 复用导出链 (ExportService 进度回调 + ExportResult), 与 AdvancedPanel 全量导出同引擎;
   * 密聊无导出语义 (PC 同), 入口已按 chatType 隐藏。
   */
  private startChatExport(): void {
    if (!this.dialog || this.dialog.chatType === ChatType.Secret) return;
    if (ExportService.getInstance().isRunning()) {
      this.getUIContext().getPromptAction().showToast({ message: this.rs('export_busy', '已有导出任务进行中') });
      return;
    }
    const chatId: number = this.dialog.id;   // 弹窗前快照: 确认期间切会话不误导新会话
    const title: string = this.dialog.title;
    this.getUIContext().getPromptAction().showDialog({
      title: this.rs('export_chat_confirm_title', '导出该会话'),
      message: this.rs('export_chat_confirm_msg',
        '将导出「%1$s」的全部消息与媒体元数据为 JSON 文件。文件保存在应用沙箱内，仅本机可访问，完成后可分享。',
        title),
      buttons: [
        { text: this.rs('infoact_dialog_cancel', '取消'), color: $r('app.color.pc_text_secondary') },
        { text: this.rs('export_start_btn', '开始导出'), color: $r('app.color.pc_accent') },
      ],
    }).then(async (res: promptAction.ShowDialogSuccessResponse) => {
      if (res.index !== 1) return;
      // 导出启动: 复位进度镜像 + 打开进度覆盖层 (autoCancel=false 防误触关闭丢进度 UI)
      this.exportChatStatus = 'running';
      this.exportChatPhase = '';
      this.exportChatTitle = title;
      this.exportChatMessages = 0;
      this.exportChatMediaDone = 0;
      this.exportChatMediaTotal = 0;
      this.exportChatPath = '';
      this.exportChatMessageCount = 0;
      this.getUIContext().getPromptAction().openCustomDialog({ // 12+: 自定义弹窗
        builder: (): void => { this.exportChatProgressContent() },
        autoCancel: false,
        width: 340,
        cornerRadius: 14,
      }).then((id: number) => {
        this.exportChatDialogId = id;
      }).catch(() => {
        // 弹窗打开失败 (极少): 导出继续, 完成态经 toast + 分享弹窗收尾
      });
      ExportService.getInstance().start((p: ExportProgress) => {
        // 进度回调: 直接镜像到 @State (每页/每会话一次, 刷新开销可接受)
        this.exportChatPhase = p.phase;
        this.exportChatTitle = p.chatTitle;
        this.exportChatMessages = p.chatMessages;
        this.exportChatMediaDone = p.mediaDone;
        this.exportChatMediaTotal = p.mediaTotal;
      }, false, chatId).then((r: ExportResult) => {
        this.closeExportChatDialog();
        if (r.status === 'done') {
          this.exportChatStatus = 'done';
          this.exportChatPath = r.path;
          this.exportChatMessageCount = r.messageCount;
          // 成功 toast + 分享弹窗 (文件在应用沙箱, 分享是取回产物的路径)
          this.getUIContext().getPromptAction().showToast(
            { message: this.rs('export_done_toast_tpl', '导出完成: %1$d 条消息', r.messageCount) });
          this.askShareChatExport(r.path, r.messageCount);
        } else if (r.status === 'cancelled') {
          this.exportChatStatus = 'cancelled';
          this.getUIContext().getPromptAction().showToast({ message: this.rs('export_cancelled', '导出已取消') });
        } else {
          this.exportChatStatus = 'error';
          if (r.status === 'busy') {
            this.getUIContext().getPromptAction().showToast({ message: this.rs('export_busy', '已有导出任务进行中') });
          } else {
            this.getUIContext().getPromptAction().showToast({ message: this.rs('export_failed', '导出失败') });
          }
        }
      }).catch(() => {
        // 防御 (P3 确认框流程): start 异常时关闭覆盖层 + 落错误态, 防状态永久卡 running
        // (ExportService 内部已全量 try/catch, 正常不可达; 双保险消费侧兜底)
        this.closeExportChatDialog();
        this.exportChatStatus = 'error';
        this.getUIContext().getPromptAction().showToast({ message: this.rs('export_failed', '导出失败') });
      });
    }).catch(() => {});
  }

  /** 关闭单会话导出进度弹窗 (幂等; 弹窗未打开/已关闭静默) */
  private closeExportChatDialog(): void {
    if (this.exportChatDialogId > 0) {
      try {
        this.getUIContext().getPromptAction().closeCustomDialog(this.exportChatDialogId); // 12+: 同步关闭
      } catch (e) {
        // 弹窗已销毁/关闭: 静默
      }
      this.exportChatDialogId = 0;
    }
  }

  /** 单会话导出完成分享确认 (文件在应用沙箱, 分享是取回产物的路径; 关闭则文件保留沙箱内) */
  private askShareChatExport(path: string, count: number): void {
    this.getUIContext().getPromptAction().showDialog({
      title: this.rs('export_done', '导出完成'),
      message: this.rs('export_chat_share_msg',
        '已导出 %1$d 条消息。文件保存在应用沙箱内，可分享到系统后另存。', count),
      buttons: [
        { text: this.rs('infoact_dialog_cancel', '关闭'), color: $r('app.color.pc_text_secondary') },
        { text: this.rs('export_share_btn', '分享文件'), color: $r('app.color.pc_accent') },
      ],
    }).then((res: promptAction.ShowDialogSuccessResponse) => {
      if (res.index === 1) {
        FileSaver.shareOut(path, 'application/json');
      }
    }).catch(() => {});
  }

  private cancelChatExport(): void {
    ExportService.getInstance().cancel();
  }

  /**
   * 单会话导出进度覆盖层: 阶段/会话标题 + LoadingProgress (不定进度, 单会话无总数可预估)
   * + 已导出消息数 + 取消按钮。取消仅作用于本次导出 (ExportService 单飞语义);
   * 取消后保留部分文件 (与全量导出一致)。
   */
  @Builder
  exportChatProgressContent() {
    Column() {
      Text(this.rs('export_chat_progress_title', '正在导出该会话…'))
        .fontSize(16)
        .fontWeight(FontWeight.Bold)
        .fontColor($r('app.color.pc_text'))
        .margin({ bottom: 12 })
      Text(this.exportChatPhase === 'collecting' ? this.rs('export_collecting', '正在收集会话列表…')
        : (this.exportChatTitle.length > 0 ? this.exportChatTitle : this.rs('export_running', '正在导出…')))
        .fontSize(13)
        .fontColor($r('app.color.pc_text_secondary'))
        .width('100%')
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
      LoadingProgress()
        .width(28)
        .height(28)
        .color($r('app.color.pc_accent'))
        .margin({ top: 12 })
      Text(this.rs('export_exported_prefix', '已导出 ') + this.exportChatMessages.toString() +
        this.rs('history_msg_count_suffix', '条消息'))
        .fontSize(12)
        .fontColor($r('app.color.pc_text_hint'))
        .width('100%')
        .margin({ top: 10 })
      Row({ space: 12 }) {
        Button(this.rs('export_cancel_btn', '取消导出'))
          .fontSize(14)
          .height(36)
          .layoutWeight(1)
          .backgroundColor($r('app.color.pc_input_bg'))
          .fontColor($r('app.color.pc_text'))
          .onClick(() => { this.cancelChatExport(); })
      }
      .width('100%')
      .margin({ top: 14 })
    }
    .width(300)
    // 分屏/折叠外屏 (<320vp) 兜底不溢出
    .constraintSize({ maxWidth: '90%' })
    .padding(20)
    .borderRadius(12)
    .backgroundColor($r('app.color.pc_bg'))
    .shadow({ radius: 16, color: $r('app.color.pc_shadow'), offsetX: 0, offsetY: 4 })
  }

  // ==================== R55 FIX-12 (T2-1): 群组 Boost 操作入口 ====================
  /** 群/频道 Boost 现状 (getChatBoostStatus tl:13721 → BoostStatusView; 入口行值,
   *  加载失败/非超群频道 = undefined → entryRow 不渲染值; boostChat 仅超群/频道可用, tl:13726) */
  @Local boostStatus: BoostStatusView | undefined = undefined;

  /** Boost 确认弹窗展开标志 (fix-11 BoostConfirmDialog 为 @ComponentV2 全列覆盖弹窗, 非系统弹窗 —
   *  与 emojiStatusOpen/chatThemeOpen 同款渲染: Scroll 后并列 + position 绝对定位 + zIndex 置顶;
   *  遮罩/取消按钮在组件内部经 onCancel 回调复位本标志) */
  @Local boostDialogOpen: boolean = false;

  /** 群/频道 Boost 现状加载 (tl:13721; 超群/频道任意成员可查, 无需管理员 — 仅 getChatBoosters
   *  tl:13734 需管理权限; 竞态保护: 期间切了会话则丢弃, 旧会话状态不得写入新会话) */
  private async loadBoostStatus(chatId: number): Promise<void> {
    if (this.dialog === undefined) return;
    if (this.dialog.chatType !== ChatType.Supergroup) {
      this.boostStatus = undefined;
      return;
    }
    try {
      const res = await TDLibService.getInstance().getChatBoostStatus(chatId);
      // 竞态保护: 期间切了会话则丢弃 (旧会话 Boost 状态不得写入新会话)
      if (this.dialog === undefined || this.dialog.id !== chatId) return;
      this.boostStatus = tdBoostStatusToView(res);
    } catch (e) {
      if (this.dialog === undefined || this.dialog.id !== chatId) return;
      this.boostStatus = undefined;
    }
  }

  /** 入口行值: Boost 等级 · 数量 (无数据返回空串, entryRow 值区不渲染) */
  private boostStatusLabel(): string {
    const b = this.boostStatus;
    if (b === undefined) return '';
    return this.rs('boost_status_short', 'Lv %1$d · %2$d 个 Boost', b.level, b.boostCount);
  }

  /** 打开 Boost 确认弹窗 (全列覆盖渲染, 组件内遮罩/取消经 onCancel 复位标志; 确认后 onConfirm(count)) */
  private openBoostDialog(): void {
    if (!this.dialog) return;
    this.boostDialogOpen = true;
  }

  /** 确认提升 (fix-10 契约: getAvailableChatBoostSlots → 过滤可用槽位 → boostChat(chatId, slotIds);
   *  boostChat tl:13726 官方参数为 slot_ids 数组而非 count, 想 boost N 次即传 N 个未占用槽位 id;
   *  槽位 = Premium 每月可用 boost 次数, 非 Premium 用户 slots 为空数组 (tl:6857-6863);
   *  可用 = 未占用 (currently_boosted_chat_id==0, tl:6859) 且非冷却 (cooldown_until_date==0) —
   *  fix-53 弹窗侧裁剪口径与本侧一致; 提交瞬间槽位仍可能变化 (被占用/进入冷却), 此处
   *  Math.min 按实际可用数执行为最终防线 (弹窗内可选项已按打开时槽位裁剪, 正常路径不会触发);
   *  成功 toast + 重拉现状 (等级/计数可能变化); 失败 toast 覆盖非 Premium/无可用槽位等场景) */
  private async submitBoost(count: number): Promise<void> {
    if (!this.dialog || count <= 0) return;
    const chatId = this.dialog.id; // await 前捕获 (期间切会话不得污染新会话)
    try {
      const slots = await TDLibService.getInstance().getAvailableChatBoostSlots();
      const raw = slots['slots'] as Record<string, Object>[] | undefined;
      const freeIds: number[] = [];
      for (const s of raw ?? []) {
        // 仅未占用且非冷却中槽位可提交 (currently_boosted_chat_id==0, tl:6859;
        // cooldown_until_date==0 表示可立即使用 — 冷却中槽位不可用, 提交会被 TDLib 拒绝)
        if (((s['currently_boosted_chat_id'] as number) ?? 0) === 0
          && ((s['cooldown_until_date'] as number) ?? 0) === 0) {
          const id = (s['slot_id'] as number) ?? 0;
          if (id > 0) freeIds.push(id);
        }
      }
      if (freeIds.length === 0) {
        this.getUIContext().getPromptAction().showToast({ message: this.rs('boost_no_slots', '没有可用的 Boost 槽位') });
        return;
      }
      const apply: number = Math.min(count, freeIds.length);
      await TDLibService.getInstance().boostChat(chatId, freeIds.slice(0, apply));
      // 竞态保护: 期间切了会话则丢弃 (旧会话结果不得写入新会话)
      if (this.dialog === undefined || this.dialog.id !== chatId) return;
      // 鸿蒙 API: UIContext.getPromptAction().showToast — 组件内取 UIContext 绑定上下文, 优于全局
      // promptAction (docs/pitfalls/kit-arkui.md §4.3); 文案经 rs 资源化, %1$d 由资源系统替换
      this.getUIContext().getPromptAction().showToast({ message: this.rs('boost_success_tpl', '已提升 %1$d 次 Boost', apply) });
      this.loadBoostStatus(chatId);
    } catch (e) {
      if (this.dialog === undefined || this.dialog.id !== chatId) return;
      this.getUIContext().getPromptAction().showToast({ message: this.rs('boost_failed', '提升失败，请稍后重试') });
    }
  }

  build() {
    if (this.dialog === undefined) {
      Column() {
        Text(this.rs('report_detail', '详情')).fontSize(13).fontColor($r('app.color.pc_text_secondary'))
      }
      .width('100%')
      .height('100%')
      .justifyContent(FlexAlign.Center)
      .backgroundColor($r('app.color.pc_bg'))
    } else {
      Scroll() { Column() {
        // 顶部收起按钮 (tdesktop info 收起)
        Row() {
          Blank()
          // PC_17: 群/频道 ⋯ 更多菜单 (退出群组/标为已读未读/以主题查看/举报会话; 私聊无群级操作不显示)
          if (this.dialog.isGroup || this.dialog.isChannel) {
            Text('⋯')
              .fontSize(16)
              .fontColor($r('app.color.pc_text_secondary'))
              .width(32)
              .height(32)
              .textAlign(TextAlign.Center)
              .borderRadius(16)
              .onClick(() => {
                this.showMoreMenu();
              })
              .accessibilityText(this.rs('a11y_more', '更多'))
          }
          Text('✕')
            .fontSize(16)
            .fontColor($r('app.color.pc_text_secondary'))
            .width(32)
            .height(32)
            .textAlign(TextAlign.Center)
            .borderRadius(16)
            .onClick(() => {
              this.onClose();
            })
            .accessibilityText(this.rs('infoact_close', '关闭'))
        }
        .width('100%')
        .padding({ right: 8, top: 4 })

        // 头像 + 名称
        Column() {
          // 私聊视频头像 (资料头部; 无动画/非私聊保留 PCAvatar)
          if (this.dialog.chatType === ChatType.Private && this.headerVideoPath.length > 0) {
            TGVAvatar({
              name: this.dialog.title,
              uri: (this.headerUser && this.headerUser.photoUrl.length > 0) ? this.headerUser.photoUrl : '',
              videoUri: this.headerVideoPath,
              seed: this.dialog.id,
              avatarSize: 96,
              onTap: () => {
                if (this.headerUser) {
                  this.profileUser = this.headerUser;
                }
              }
            })
              // 39-4: 私聊头像右键菜单 (举报照片; ResponseType 为枚举非位标志, 不可位或;
              // 触屏无右键 → 同时绑 LongPress, 契约 §3#8)
              .bindContextMenu(this.avatarCtxMenu(), ResponseType.RightClick)
              .bindContextMenu(this.avatarCtxMenu(), ResponseType.LongPress)
          } else {
            PCAvatar({ dialogId: this.dialog.id, title: this.dialog.title, avatarSize: 96, photoUrl: this.dialog.photoUrl })
              .onClick(() => {
                // PC_36: 群/频道头像点击 → 照片查看器; 私聊与视频头像 onTap 同逻辑 → 打开资料
                if (this.dialog !== undefined && (this.dialog.isGroup || this.dialog.isChannel)) {
                  this.openGroupPhotoViewer();
                } else if (this.headerUser) {
                  this.profileUser = this.headerUser;
                }
              })
              // 39-4: 私聊头像右键菜单 (举报照片; 群/频道头像经 ⋯ 菜单举报会话, 菜单内不渲染;
              // 触屏无右键 → 同时绑 LongPress, 契约 §3#8)
              .bindContextMenu(this.avatarCtxMenu(), ResponseType.RightClick)
              .bindContextMenu(this.avatarCtxMenu(), ResponseType.LongPress)
          }
          // 标题旁认证/机器人/Premium 徽章 (tdesktop 资料头部; 数据源 TGUser, 私聊才有)
          Row() {
            Text(this.dialog.title)
              .fontSize(17)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('app.color.pc_text'))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
            if (this.headerUser && this.headerUser.isVerified) {
              Text('✓')
                .fontSize(14)
                .fontWeight(FontWeight.Bold)
                .fontColor($r('app.color.pc_accent'))
                .margin({ left: 4 })
            }
            if (this.headerUser && this.headerUser.isBot) {
              Text(this.rs('infopanel_bot', '机器人'))
                .fontSize(10)
                .fontColor(Color.White)
                .backgroundColor($r('app.color.pc_accent'))
                .borderRadius(8)
                .padding({ left: 6, right: 6, top: 1, bottom: 1 })
                .margin({ left: 6 })
            }
            if (this.headerUser && this.headerUser.isPremium) {
              Text('Premium')
                .fontSize(10)
                .fontColor(Color.White)
                .backgroundColor($r('app.color.pc_text_hint'))
                .borderRadius(8)
                .padding({ left: 6, right: 6, top: 1, bottom: 1 })
                .margin({ left: 6 })
            }
          }
          .justifyContent(FlexAlign.Center)
          .margin({ top: 10 })
          Text(this.headerSubtitleLabel(this.infoTick))
            .fontSize(12)
            .fontColor($r('app.color.pc_text_secondary'))
            .margin({ top: 4 })
          // 私聊头部在线态 (online 绿点 / offline last seen 相对时间)
          if (this.headerUser) {
            Row() {
              if (this.headerUser.isOnline) {
                Row()
                  .width(8)
                  .height(8)
                  .borderRadius(4)
                  .backgroundColor($r('app.color.pc_online'))
                  .margin({ right: 5 })
              }
              Text(this.headerStatusText())
                .fontSize(12)
                .fontColor(this.headerUser.isOnline ? $r('app.color.pc_online') : $r('app.color.pc_text_secondary'))
            }
            .justifyContent(FlexAlign.Center)
            .margin({ top: 4 })
          }
          // 用户 Bio (私聊时显示, tdesktop profile bio 行)
          if (this.userBio.length > 0) {
            Text(this.userBio)
              .fontSize(12)
              .fontColor($r('app.color.pc_text_secondary'))
              .margin({ top: 4, left: 16, right: 16 })
              .maxLines(3)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .textAlign(TextAlign.Center)
          }
          // 群描述 (群/频道资料区, PC_36: tdesktop group info 描述行; 非空才显示, 超 3 行截断)
          if ((this.dialog.isGroup || this.dialog.isChannel) && this.chatDescriptionLabel(this.infoTick).length > 0) {
            Text(this.chatDescriptionLabel(this.infoTick))
              .fontSize(12)
              .fontColor($r('app.color.pc_text_secondary'))
              .margin({ top: 4, left: 16, right: 16 })
              .maxLines(3)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .textAlign(TextAlign.Center)
          }
        }
        .width('100%')
        .padding({ top: 28, bottom: 20 })

        // 入口列表
        Column() {
          // R39 FIX-05: 密聊加密密钥指纹展示区 (getSecretChat.key_hash; emoji 对 + 十六进制,
          // 可复制; 对齐 tdesktop 密聊设置页 Encryption key 区, emoji/hex 算法同 Android
          // IdenticonActivity.java:194-215 — 与官方客户端指纹可对拍核验端到端加密)
          if (this.dialog.chatType === ChatType.Secret) {
            Divider().color($r('app.color.pc_divider'))
            this.secretKeyFingerprintArea()
            // R41 A4: 密聊自毁计时器 (指纹区后; 档位 关闭/1 秒/5 秒/1 分钟/1 小时/1 天,
            // R49 F33 扩展; 秒级 TTL 仅密聊存在 — td_api.tl:13253 注释豁免密聊 86400 整除
            // 约束; 走 setChatMessageAutoDeleteTime 密聊 chat.id 直传 (R40 FIX-03 双路径①),
            // 见 showSecretTtlMenu)
            Divider().color($r('app.color.pc_divider'))
            this.entryRow(SYM_HOURGLASS, this.rs('infopanel_secret_ttl', '自毁计时器'), this.secretTtlLabel(), () => {
              this.showSecretTtlMenu();
            })
          }
          // R40 FIX-04: 开始密聊快捷入口 (仅私聊, 非密聊 chat; 调 createNewSecretChat →
          // UiStore.openChat 跳转, 全流程对齐 HistoryActions.startSecretChat:
          // 先扫既有密聊防重复, 命中直接打开)
          this.secretChatEntry()
          // R13 33-d: 状态表情入口 (仅自己私聊资料页; PC EditProfile 状态行/主菜单徽章语义的鸿蒙落点)
          if (this.dialog.chatType === ChatType.Private
            && this.dialog.id === AppConfig.getInstance().currentUserId) {
            Divider().color($r('app.color.pc_divider'))
            this.entryRow('⭐', this.myEmojiStatusId.length > 0 ? this.rs('infopanel_set', '已设置') : this.rs('not_set', '未设置'), '', () => {
              this.openEmojiStatusPanel();
            })
          }
          // FIX-K7: 表情主题入口 (仅私聊; setChatTheme 仅私聊/密聊支持, tl:13285; 值=当前主题 emoji)
          if (this.dialog.chatType === ChatType.Private) {
            Divider().color($r('app.color.pc_divider'))
            this.entryRow('🎨', this.rs('chattheme_title', '表情主题'),
              this.chatThemeName.length > 0 ? this.chatThemeName : this.rs('not_set', '未设置'), () => {
                this.openChatThemePanel();
              })
          }
          this.entryRow(SYM_CAMERA, this.rs('shared_title', '共享媒体'), '', () => {
            this.onOpenSharedMedia();
          })
          Divider().color($r('app.color.pc_divider'))
          this.entryRow(SYM_SEARCH, this.rs('search_messages', '搜索消息'), '', () => {
            this.onOpenChatSearch();
          })
          Divider().color($r('app.color.pc_divider'))
          // R53 007 P2: 未静音态不再复用 passcode_enabled (密码锁资源键, 语义与通知无关 +
          // 与 PasscodePanel 共用, 未来文案变更互相污染); 置空不显示值 (notify_enabled 新键
          // 需跨文件资源, 已登记状态文件, 第二轮合并处理)
          this.entryRow(SYM_BELL, this.rs('notify_label', '通知'), this.isMuted ? this.rs('infoact_muted', '已静音') : '', () => {
            this.showMuteMenu();
          })
          // 48-9/48-13: 会话级通知细项开关 (故事静音/提及通知/置顶消息通知, PCSwitchRow 行式,
          // 对齐 PC Info 面板通知区例外开关; 单字段整份读写见 InfoPanelActions.setChatNotifField)
          Divider().color($r('app.color.pc_divider'))
          PCSwitchRow({
            icon: SYM_STAR,
            label: this.rs('notif_detail_stories', '故事通知'),
            isOn: !this.muteStories,
            onChange: (v: boolean) => {
              // P2 (第 7 波): 闭包内三元 dialog 变 undefined 会落 0 → setChatNotificationDetails(0) 理论失败 RPC; 守卫后直传真实 id
              if (this.dialog === undefined) return;
              this.actions.setChatNotifField(this.dialog.id, 'stories', !v);
            }
          })
          Divider().color($r('app.color.pc_divider'))
          PCSwitchRow({
            icon: SYM_MESSAGE,
            label: this.rs('notif_detail_mention', '提及通知'),
            isOn: !this.disableMention,
            onChange: (v: boolean) => {
              // P2 (第 7 波): 闭包内三元 dialog 变 undefined 会落 0 → setChatNotificationDetails(0) 理论失败 RPC; 守卫后直传真实 id
              if (this.dialog === undefined) return;
              this.actions.setChatNotifField(this.dialog.id, 'mention', !v);
            }
          })
          Divider().color($r('app.color.pc_divider'))
          PCSwitchRow({
            icon: SYM_PIN,
            label: this.rs('notif_detail_pinned', '置顶消息通知'),
            isOn: !this.disablePinned,
            onChange: (v: boolean) => {
              // P2 (第 7 波): 闭包内三元 dialog 变 undefined 会落 0 → setChatNotificationDetails(0) 理论失败 RPC; 守卫后直传真实 id
              if (this.dialog === undefined) return;
              this.actions.setChatNotifField(this.dialog.id, 'pinned', !v);
            }
          })
          Divider().color($r('app.color.pc_divider'))
          this.entryRow(SYM_PIN, this.dialog.isPinned ? this.rs('unpin', '取消置顶') : this.rs('pin_chat', '置顶会话'), '', () => {
            this.togglePin();
          })
          if (this.dialog.isGroup || this.dialog.isChannel) {
            Divider().color($r('app.color.pc_divider'))
            // 成员入口显示 "X 成员 · Y 在线" (updateChatOnlineMemberCount 驱动)
            this.entryRow(SYM_GROUP, this.rs('chatheader_members', '成员'), this.memberCountLabel(this.infoTick), () => {
              this.loadMembers();
            })
            if (this.isAdmin) {
              // 添加成员入口按 can_invite_users 门控 (PC_37 权限矩阵简化: 无邀请权限不显示)
              if (this.canInviteUsers) {
                Divider().color($r('app.color.pc_divider'))
                this.entryRow(SYM_PLUS, this.rs('member_add', '添加成员'), '', () => {
                  this.infoPage = 'addMember';
                })
              }
              Divider().color($r('app.color.pc_divider'))
              this.entryRow(SYM_EDIT, this.rs('edit_profile', '编辑资料'), '', () => {
                this.infoPage = 'chatEdit';
              })
              // 群升级: 基础群 → 超级群 (upgradeBasicGroupChatToSupergroupChat, tl:12562)
              // 仅基础群群主可操作 (成员上限 200 → 超级群无上限 + 管理员/历史可见度等高级特性)
              if (this.dialog.chatType === ChatType.BasicGroup) {
                Divider().color($r('app.color.pc_divider'))
                this.entryRow('🚀', this.rs('infopanel_upgrade_to_supergroup', '升级为超级群组'), '', () => {
                  this.upgradeBasicGroup();
                })
              }
              if (this.dialog.isGroup) {
                Divider().color($r('app.color.pc_divider'))
                this.entryRow(SYM_GEAR, this.rs('chatperm_title', '群组权限'), '', () => {
                  this.infoPage = 'permissions';
                })
              }
              // 可用反应 (15-11/20-3; setChatAvailableReactions 适用 basic groups/supergroups/
              // channels, 需 can_change_info — 入口随 isAdmin 门控, 与群组权限行同判据)
              if (this.dialog.isGroup || this.dialog.isChannel) {
                Divider().color($r('app.color.pc_divider'))
                // 图标: ❤️ 反应无 sys.symbol 等价物, 保留 emoji
                this.entryRow('❤️', this.rs('react_set_title', '可用反应'), '', () => {
                  this.infoPage = 'reactions';
                })
              }
              // 群管套件入口 (tdesktop 管理员菜单)
              Divider().color($r('app.color.pc_divider'))
              this.entryRow(SYM_LINK, this.rs('invite_link', '邀请链接'), '', () => {
                this.infoPage = 'inviteLinks';
              })
              // 讨论组关联 (19-2; 仅广播频道可设讨论组, tdesktop EditDiscussionLinkBox)
              if (this.dialog.isChannel) {
                Divider().color($r('app.color.pc_divider'))
                // 图标: 💬 讨论组 无 sys.symbol 等价物 (message 已被话题管理占用), 保留 emoji
                this.entryRow('💬', this.rs('discussion_title', '讨论组'), '', () => {
                  this.infoPage = 'discussion';
                })
                // R56 F-H3: 相似频道推荐 (getChatSimilarChats; 官方各端频道页均有, 内容发现刚需)
                Divider().color($r('app.color.pc_divider'))
                // 图标: 🧲 相似频道 无 sys.symbol 等价物, 保留 emoji
                this.entryRow('🧲', this.rs('infopanel_similar_channels', '相似频道'), '', () => {
                  this.infoPage = 'similarChats';
                })
              }
              // 入群申请审批 (仅群组, 带待审批数角标)
              if (this.dialog.isGroup) {
                Divider().color($r('app.color.pc_divider'))
                this.entryRow(SYM_ENVELOPE, this.rs('infopanel_join_requests', '入群申请'),
                  this.dialog.pendingJoinRequests > 0 ? String(this.dialog.pendingJoinRequests) : '', () => {
                  this.infoPage = 'joinRequests';
                })
              }
              Divider().color($r('app.color.pc_divider'))
              // 最近动作 (已替换 SYM_DOC_TEXT, 原 📋 无 clipboard 符号)
              this.entryRow(SYM_DOC_TEXT, this.rs('eventlog_title', '最近动作'), '', () => {
                this.infoPage = 'eventLog';
              })
              if (this.dialog.isGroup) {
                Divider().color($r('app.color.pc_divider'))
                // 图标: 🐢 慢速模式 无 sys.symbol 等价物, 保留 emoji
                this.entryRow('🐢', this.rs('infopanel_slow_mode', '慢速模式'), this.slowModeLabel(), () => {
                  this.showSlowModeMenu();
                })
              }
              // 论坛开关: 开启/关闭论坛身份 (toggleSupergroupIsForum, tl:19337)
              // 仅超级群(非频道)管理员可操作; 频道不能转为论坛
              if (this.dialog.chatType === ChatType.Supergroup && !this.dialog.isChannel) {
                Divider().color($r('app.color.pc_divider'))
                this.entryRow('🏷️', this.dialog.isForum
                  ? this.rs('infopanel_disable_forum', '关闭论坛')
                  : this.rs('infopanel_enable_forum', '开启论坛'), '', () => {
                  this.toggleForum();
                })
              }
              // 阶段 F: 话题管理入口 (仅论坛超级群)
              if (this.dialog.isForum) {
                Divider().color($r('app.color.pc_divider'))
                this.entryRow(SYM_MESSAGE, this.rs('forumtopic_title', '话题管理'), '', () => {
                  this.infoPage = 'forumTopics';
                })
              }
              // 阶段 F2: 群统计入口 (超群/频道; TDLib getChatStatistics 仅超群/频道可用,
              // ChatStatsPanel 已实现频道分支 (chatStatisticsChannel), 基础群不显示入口)
              if (this.dialog.chatType === ChatType.Supergroup) {
                Divider().color($r('app.color.pc_divider'))
                // 图标: 📊 群统计 无 sys.symbol 等价物 (chart_bar 无效), 保留 emoji
                this.entryRow('📊', this.rs('stats_title', '群统计'), '', () => {
                  this.infoPage = 'stats';
                })
              }
              // 阶段 F3: 转让所有权 (群/频道; 仅群主可操作, 面板内校验)
              if (this.dialog.isGroup || this.dialog.isChannel) {
                Divider().color($r('app.color.pc_divider'))
                this.entryRow(SYM_CROWN, this.rs('transfer_ownership', '转让所有权'), '', () => {
                  this.infoPage = 'transferOwnership';
                })
              }
            }
          }
          // 消息自动删除 (群/频道/私聊均可设置; 原在 isAdmin 块内私聊不可达, 移至此通用区)
          if (this.dialog.isGroup || this.dialog.isChannel || this.dialog.chatType === ChatType.Private) {
            Divider().color($r('app.color.pc_divider'))
            this.entryRow(SYM_HOURGLASS, this.rs('infopanel_auto_delete', '消息自动删除'), this.autoDeleteLabel(), () => {
              this.showAutoDeleteMenu();
            })
          }
          // 创建邀请链接 (仅群/频道; 私聊无邀请链接概念)
          if (this.dialog.isGroup || this.dialog.isChannel) {
            Divider().color($r('app.color.pc_divider'))
            this.entryRow(SYM_LINK, this.rs('infopanel_create_invite', '创建邀请链接'), '', () => {
              this.createInviteLink();
            })
          }
          // R55 FIX-12 (T2-1): 群组 Boost 入口 (仅超群/频道 — boostChat tl:13726 仅此两类可用;
          // 任意成员可操作 (需 Premium), 非管理员亦可; 现状值经 getChatBoostStatus 展示, 无需管理权限)
          if (this.dialog.chatType === ChatType.Supergroup) {
            Divider().color($r('app.color.pc_divider'))
            // 图标: ⚡ Boost 无 sys.symbol 等价物, 保留 emoji (同 📊/🐢 先例; 服务消息同款 ⚡️)
            this.entryRow('⚡️',
              this.dialog.isChannel ? this.rs('infoact_boost_channel', '提升频道') : this.rs('infoact_boost_group', '提升群组'),
              this.boostStatusLabel(), () => {
                this.openBoostDialog();
              })
          }
          Divider().color($r('app.color.pc_divider'))
          this.entryRow(SYM_TRASH, this.rs('infoact_clear_history', '清空历史'), '', () => {
            this.clearHistory();
          })
          // R49 F56 (R48 A40-P2-3): 单会话导出 — 对齐 PC 会话菜单「导出聊天记录」; 密聊无导出语义隐藏
          if (this.dialog.chatType !== ChatType.Secret) {
            Divider().color($r('app.color.pc_divider'))
            this.entryRow(SYM_DOC, this.rs('export_chat_entry', '导出该会话'), '', () => {
              this.startChatExport();
            })
          }
          if (this.dialog.isGroup || this.dialog.isChannel) {
            Divider().color($r('app.color.pc_divider'))
            if (this.canJoin) {
              // 非成员显示加入入口 (tdesktop 预览态 Join 按钮)
              this.entryRow(SYM_PLUS, this.dialog.isChannel ? this.rs('infopanel_subscribe', '订阅频道') : this.rs('join_group', '加入群组'), '', () => {
                this.joinChatAction();
              })
            } else {
              // 图标: 🚪 退出群组 无 sys.symbol 等价物 (door 无效), 保留 emoji
              this.entryRow('🚪', this.dialog.isChannel ? this.rs('infoact_leave_channel', '退订频道') : this.rs('infoact_leave_group', '退出群组'), '', () => {
                this.leaveChat();
              })
            }
          }
          Divider().color($r('app.color.pc_divider'))
          // 删除会话/删除密聊 (R41 A4: 密聊资料面板为「删除密聊」语义, 对齐 tdesktop SecretChatInfo
          // Delete secret chat; deleteChat 封装在案 TDLibService:3826 / InfoPanelActions:192 已接线,
          // 密聊删除无独立 API — 通用删除链直用, 有则接线)
          this.entryRow(SYM_STOP,
            this.dialog.chatType === ChatType.Secret ? this.rs('infoact_delete_secret_chat', '删除密聊') : this.rs('infoact_delete_chat', '删除会话'), '', () => {
              this.deleteChat();
            })
        }
        .width('100%')
        .backgroundColor($r('app.color.pc_header'))
        .borderRadius(10)
        .padding({ left: 8, right: 8 })

        // 成员列表展开区 (移至 InfoMembersSection 组件; 数据源/菜单/分页同组件内)
        if (this.showMembers) {
          if (this.membersForbidden) {
            Column() {
              SymbolGlyph(SYM_LOCK).fontSize(28).margin({ bottom: 8 })
              Text(this.rs('infopanel_members_forbidden', '无权限查看成员列表'))
                .fontSize(13)
                .fontColor($r('app.color.pc_text_hint'))
              Text(this.rs('infopanel_members_private', '该群未向你开放成员名单'))
                .fontSize(11)
                .fontColor($r('app.color.pc_text_secondary'))
                .margin({ top: 4 })
            }
            .width('100%')
            .height(240)
            .justifyContent(FlexAlign.Center)
            .backgroundColor($r('app.color.pc_header'))
            .borderRadius(10)
            .margin({ top: 8 })
          } else {
            Stack({ alignContent: Alignment.Top }) {
              InfoMembersSection({
                isGroup: this.dialog.isGroup,
                memberDs: this.memberDs,
                adminDs: this.adminDs,
                activeTab: this.memberTab,
                adminLoading: this.adminLoading,
                query: this.memberQuery,
                loading: this.membersLoading,
                isAdmin: this.isAdmin,
                myId: this.myId,
                onTabChange: (v: string) => { this.onMemberTabChange(v); },
                onQueryChange: (v: string) => { this.onMemberQuery(v); },
                onLoadMore: () => { this.loadMoreMembers(); },
                onProfile: (m: MemberEntry) => { this.profileUser = m.user; },
                onSetAdmin: (m: MemberEntry) => { this.adminTarget = m; },
                onBan: (m: MemberEntry) => { this.banMember(m); },
                onRestrict: (m: MemberEntry) => { this.restrictTarget = m; },
                onRemove: (m: MemberEntry) => { this.removeMember(m); }
              })
              if (this.memberQuery.trim().length > 0 && !this.membersLoading && this.memberDs.totalCount() === 0
                && this.memberTab === 'members') {
                Column() {
                  Text(this.rs('infopanel_member_not_found', '未找到成员'))
                    .fontSize(13)
                    .fontColor($r('app.color.pc_text_hint'))
                  Text(this.rs('infopanel_try_other_keyword', '换个关键词试试'))
                    .fontSize(11)
                    .fontColor($r('app.color.pc_text_secondary'))
                    .margin({ top: 4 })
                }
                .width('100%')
                .height(240)
                .justifyContent(FlexAlign.Center)
                .hitTestBehavior(HitTestMode.None)
                .margin({ top: 8 })
              }
            }
            .width('100%')
          }
        }
      }
      .width('100%')
      .constraintSize({ minHeight: '100%' })
      .alignItems(HorizontalAlign.Center)
      .backgroundColor($r('app.color.pc_bg'))
      }
      .width('100%')
      .height('100%')
      .scrollBar(BarState.Auto)
      .edgeEffect(EdgeEffect.Spring)

      // 成员资料弹窗
      if (this.profileUser !== undefined) {
        UserProfilePanel({
          user: this.profileUser,
          onChatOpened: () => {
            this.profileUser = undefined;
          },
          onClose: () => {
            this.profileUser = undefined;
          }
        })
      }
      // 子面板路由收敛 — 单 infoPage 互斥路由 10 个子面板, onClose 统一置空
      // P2 复核 (第 7 波): 各子面板 chatId 传参 `this.dialog ? this.dialog.id : 0` 的理论 0 路径评估 —
      // 本块仅于 build() else 分支 (dialog 非空) 渲染; 切会话/清选经 onChangeCb→resetForChatChange
      // 同一 JS 任务内同步置空 infoPage 卸载子面板, 无中间渲染帧, 子面板不可能持 0 渲染;
      // 三元写法仅为 ArkTS 闭包内 this.dialog 收窄兜底, 无需逐处守卫
      if (this.infoPage !== '') {
        if (this.infoPage === 'addMember') {
          AddMemberPanel({
            chatId: this.dialog ? this.dialog.id : 0,
            onAdded: () => {
              // 刷新成员列表 (重置数据源与游标后重拉首页)
              this.memberDs.reset([]);
              this.memberOffset = 0;
              this.membersHasMore = true;
              this.showMembers = true;
              this.loadMembers(true);   // forceExpand: 直接展开不 toggle
            },
            onClose: () => {
              this.infoPage = '';
            }
          })
        } else if (this.infoPage === 'chatEdit') {
          ChatEditPanel({
            chatId: this.dialog ? this.dialog.id : 0,
            onSaved: () => {
              // 刷新会话信息 (标题/头像): onChangeCb 仅 id 变化才重拉, 同会话编辑后主动重载资料字段
              const chatId = this.dialog ? this.dialog.id : 0;
              this.dialog = Dialogs.getInstance().getSelected();
              this.loadHeaderUser(chatId);
              this.loadBio(chatId);
            },
            onClose: () => {
              this.infoPage = '';
            }
          })
        } else if (this.infoPage === 'discussion') {
          DiscussionLinkPanel({
            chatId: this.dialog ? this.dialog.id : 0,
            onChanged: () => {
              // 关联/解除后无需本地刷新 (讨论组状态仅本面板消费; 评论跳转走实时 getChat.linked_chat_id)
            },
            onClose: () => {
              this.infoPage = '';
            }
          })
        } else if (this.infoPage === 'permissions') {
          ChatPermissionsPanel({
            chatId: this.dialog ? this.dialog.id : 0,
            onClose: () => {
              this.infoPage = '';
            }
          })
        } else if (this.infoPage === 'reactions') {
          // 15-11/20-3: 可用反应配置 (群/频道管理员, setChatAvailableReactions)
          ReactionsPanel({
            chatId: this.dialog ? this.dialog.id : 0,
            onClose: () => {
              this.infoPage = '';
            }
          })
        } else if (this.infoPage === 'inviteLinks') {
          ChatInviteLinksPanel({
            chatId: this.dialog ? this.dialog.id : 0,
            onClose: () => {
              this.infoPage = '';
            }
          })
        } else if (this.infoPage === 'eventLog') {
          EventLogPanel({
            chatId: this.dialog ? this.dialog.id : 0,
            onClose: () => {
              this.infoPage = '';
            }
          })
        } else if (this.infoPage === 'joinRequests') {
          JoinRequestsPanel({
            chatId: this.dialog ? this.dialog.id : 0,
            onChanged: () => {
              // 审批后刷新 (无副作用; 成员列表懒加载)
            },
            onClose: () => {
              this.infoPage = '';
            }
          })
        } else if (this.infoPage === 'forumTopics') {
          ForumTopicsPanel({
            chatId: this.dialog ? this.dialog.id : 0,
            onChanged: () => {
              // 话题变更后刷新 History 顶栏条 (P2: dialog 非空才刷新, 防理论 chatId 0 入数据层)
              if (this.dialog !== undefined) {
                History.getInstance().loadTopicsIfForum(this.dialog.id);
              }
            },
            onClose: () => {
              this.infoPage = '';
            }
          })
        } else if (this.infoPage === 'stats') {
          ChatStatsPanel({
            chatId: this.dialog ? this.dialog.id : 0,
            onClose: () => {
              this.infoPage = '';
            }
          })
        } else if (this.infoPage === 'similarChats') {
          // R56 F-H3: 相似频道推荐 (仅频道入口; 点击 openChatSimilarChat 上报 + OpenChat 跳转)
          SimilarChatsPanel({
            chatId: this.dialog ? this.dialog.id : 0,
            onClose: () => {
              this.infoPage = '';
            }
          })
        } else if (this.infoPage === 'transferOwnership') {
          TransferOwnershipPanel({
            chatId: this.dialog ? this.dialog.id : 0,
            onClose: () => {
              this.infoPage = '';
            },
            onDone: () => {
              // 转让成功: 关闭子页并刷新管理状态/成员角色 (新群主不再显示"转让所有权"入口)
              this.infoPage = '';
              this.infoTick++;
              // P2 (第 7 波): dialog 非空才重载通知细项 (防理论 chatId 0 → getChatNotificationDetails(0))
              if (this.dialog !== undefined) {
                this.loadNotifDetails(this.dialog.id);
              }
              // 成员区已加载过时数据 (loadMembers 有 totalCount>0 早退守卫): 先重置数据源/游标再重拉
              this.memberDs.reset([]);
              this.memberOffset = 0;
              this.membersHasMore = true;
              this.loadMembers(true);
              // 转让后自己不再是管理员: 重测身份回置 isAdmin (防管理入口残留)
              this.checkMembership();
            }
          })
        }
      }
      // 管理员权限面板 (升管) — 独立路由 (adminTarget 非空), 与 infoPage 互斥
      if (this.adminTarget !== undefined) {
        AdminRightsPanel({
          chatId: this.dialog ? this.dialog.id : 0,
          userId: this.adminTarget.user.id,
          userName: (this.adminTarget.user.firstName + ' ' + this.adminTarget.user.lastName).trim(),
          onDone: () => {
            // 刷新成员列表角色 (重置数据源与游标后重拉首页)
            this.memberDs.reset([]);
            this.memberOffset = 0;
            this.membersHasMore = true;
            this.adminDs.reset([]);   // 升管后管理员缓存失效, 下次进入重拉
            this.adminLoaded = false;
            this.showMembers = true;
            this.loadMembers(true);   // forceExpand: 直接展开不 toggle
          },
          onClose: () => {
            this.adminTarget = undefined;
          }
        })
      }
      // 成员限制面板 (R20 18-3b) — 独立路由 (restrictTarget 非空), 与 infoPage/adminTarget 互斥
      if (this.restrictTarget !== undefined) {
        RestrictPanel({
          chatId: this.dialog ? this.dialog.id : 0,
          userId: this.restrictTarget.user.id,
          userName: (this.restrictTarget.user.firstName + ' ' + this.restrictTarget.user.lastName).trim(),
          onDone: () => {
            // 限制/解除不改变成员角色徽标, 成员列表无需重拉; 面板状态由 getChatMember 预载自更新
          },
          onClose: () => {
            this.restrictTarget = undefined;
          }
        })
      }
      // 群/频道头像照片查看器: v3 起走 MediaViewerSession (MainWindow 根 Cover, 契约 §2.2),
      // 打开点在 openGroupPhotoViewer, 此处不再本地挂 MediaViewer (契约 §7 该舍就舍)
      // R13 33-d: 状态表情选择面板 (全列覆盖, 与 Scroll 并列后渲染置顶; 仅自己私聊资料页打开)
      if (this.emojiStatusOpen) {
        Column() {
          this.statusPickerPanel()
        }
        .width('100%')
        .height('100%')
        .position({ x: 0, y: 0 })
        .zIndex(2)
      }
      // FIX-K7: 聊天表情主题选择面板 (全列覆盖, 与 Scroll 并列后渲染置顶; 仅私聊)
      if (this.chatThemeOpen) {
        Column() {
          this.chatThemePickerPanel()
        }
        .width('100%')
        .height('100%')
        .position({ x: 0, y: 0 })
        .zIndex(2)
      }
      // R55 FIX-12 (T2-1): Boost 确认弹窗 (fix-11 BoostConfirmDialog @ComponentV2 全列覆盖,
      // 与 emojiStatusOpen/chatThemeOpen 同款包裹渲染; 遮罩/取消组件内回调, 确认后 submitBoost;
      // fix-53: 传 isChannel 供弹窗标题取词 提升群组/提升频道 — build else 分支内 dialog 非空)
      if (this.boostDialogOpen) {
        Column() {
          BoostConfirmDialog({
            isChannel: this.dialog.isChannel,
            onConfirm: (count: number): void => {
              this.boostDialogOpen = false;
              this.submitBoost(count);
            },
            onCancel: (): void => {
              this.boostDialogOpen = false;
            },
          })
        }
        .width('100%')
        .height('100%')
        .position({ x: 0, y: 0 })
        .zIndex(2)
      }
    }
  }

  @Builder
  entryRow(icon: Resource | string, label: string, value: string, onClick: () => void) {
    Row() {
      if (typeof icon !== 'string') {
        SymbolGlyph(icon)
          .fontSize(16)
          .width(28)
      } else {
        Text(icon as string).fontSize(16).width(28)
      }
      Text(label).fontSize(14).fontColor($r('app.color.pc_text'))
      Blank()
      if (value.length > 0) {
        Text(value)
          .fontSize(12)
          .fontColor($r('app.color.pc_text_secondary'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      Text('›').fontSize(18).fontColor($r('app.color.pc_text_hint'))
    }
    .width('100%')
    .height(46)
    .padding({ left: 8, right: 8 })
    .onClick(() => { onClick(); })
  }

  /** R40 FIX-04: 开始密聊快捷入口 (@Builder — build 内禁局部变量声明, 守卫移入方法体;
   *  仅私聊 chat 显示; 回调内非空断言由外层 if 收窄保证) */
  @Builder
  secretChatEntry() {
    if (this.dialog !== undefined && this.dialog.chatType === ChatType.Private) {
      Divider().color($r('app.color.pc_divider'))
      this.entryRow(SYM_LOCK, this.rs('start_secret_chat', '开始密聊'), '', () => {
        this.startSecretChat(this.dialog!.id)
      })
    }
  }

  /** R39 FIX-05: 密聊加密密钥指纹展示区 — 标题行 (锁图标 + 复制按钮) +
   *  emoji 对 (5 个, 32px) + 十六进制 (分组显示, 点击亦可复制) + 比对提示 */
  @Builder
  secretKeyFingerprintArea() {
    Column() {
      Row() {
        SymbolGlyph(SYM_LOCK).fontSize(16).width(28)
        Text(this.rs('infopanel_secret_key_title', '加密密钥指纹'))
          .fontSize(14)
          .fontColor($r('app.color.pc_text'))
        Blank()
        if (this.secretKeyHex.length > 0) {
          Text(this.rs('infopanel_secret_key_copy', '复制指纹'))
            .fontSize(12)
            .fontColor($r('app.color.pc_accent'))
            .onClick(() => { this.copySecretKey(); })
        }
      }
      .width('100%')
      .height(46)
      .padding({ left: 8, right: 8 })
      if (this.secretKeyEmoji.length > 0) {
        Text(this.secretKeyEmoji)
          .fontSize(26)
          .margin({ top: 4 })
        Text(this.secretKeyDisplay)
          .fontSize(12)
          .fontColor($r('app.color.pc_text_secondary'))
          .fontFamily('monospace')
          .textAlign(TextAlign.Center)
          .margin({ top: 6 })
          .onClick(() => { this.copySecretKey(); })
        Text(this.rs('infopanel_secret_key_hint', '将此指纹与对方设备上的指纹比对，确认端到端加密安全。'))
          .fontSize(11)
          .fontColor($r('app.color.pc_text_hint'))
          .textAlign(TextAlign.Center)
          .margin({ top: 6, bottom: 10 })
      } else {
        // F31 (R49): 密聊建立状态分态文案 (updateSecretChat 驱动 → dialog.secretChatState;
        // 非 ready 无 key_hash → 显示建立状态而非误导性"加载中"; 其余保持加载占位)
        if (this.dialog !== undefined && this.dialog.secretChatState === 'pending') {
          Text(this.rs('infopanel_secret_state_pending', '正在建立密聊，等待对方确认…'))
            .fontSize(12)
            .fontColor($r('app.color.pc_text_secondary'))
            .margin({ top: 2, bottom: 10 })
        } else if (this.dialog !== undefined && this.dialog.secretChatState === 'closed') {
          Text(this.rs('infopanel_secret_state_closed', '该密聊已关闭，无法获取密钥指纹'))
            .fontSize(12)
            .fontColor($r('app.color.pc_text_secondary'))
            .margin({ top: 2, bottom: 10 })
        } else {
          Text(this.rs('infopanel_secret_key_loading', '正在获取加密密钥指纹…'))
            .fontSize(12)
            .fontColor($r('app.color.pc_text_secondary'))
            .margin({ top: 2, bottom: 10 })
        }
      }
    }
    .width('100%')
  }
}
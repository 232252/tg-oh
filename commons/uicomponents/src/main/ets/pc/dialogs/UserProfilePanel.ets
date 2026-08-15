import { TGUser, TGDialog, UserStatus, rs } from '@tgoh/core';
import { TDLibService } from '@tgoh/core';
import { NotificationCenter, TGEvent } from '@tgoh/core';
import { UiStore } from '@tgoh/core';
import { AvatarLoader } from '@tgoh/core';
import { MediaStore } from '@tgoh/core';
import { TGVAvatar } from '../../ui/components/TGVAvatar';
import { MediaViewerSession, ViewerItem } from '@tgoh/video'; // R64-V3: 查看器会话迁 @tgoh/video
import { pasteboard, deviceInfo } from '@kit.BasicServicesKit';
import { CallScreen } from '../call/CallScreen';
import { CallController } from '@tgoh/core';
import { PermissionManager } from '@tgoh/core';
import { SYM_PHONE, SYM_EDIT, SYM_PERSON, SYM_STOP, SYM_GROUP, SYM_DOC_TEXT, SYM_LINK } from '../common/PCSymbols';
import { reportChatWizard } from '@tgoh/core';
import { tdChatToTGDialog } from '@tgoh/core';
import { PCAvatar } from '../common/PCAvatar';
import { showConfirmDialog } from '../common/PCConfirmDialog';

/** 共同群组 LazyForEach 数据源 (R44 A2: getGroupsInCommon 分页循环 → 逐页 append,
 *  onDataAdd 增量渲染, 免整批拉完后一次性全量构建 ListItem) */
class CommonGroupsDataSource implements IDataSource {
  private items: TGDialog[] = [];
  private listeners: DataChangeListener[] = [];

  totalCount(): number {
    return this.items.length;
  }

  getData(index: number): TGDialog {
    return this.items[index];
  }

  registerDataChangeListener(listener: DataChangeListener): void {
    // 重复注册去重 (if/else 重建窗口期 LazyForEach 可能对同一实例重复注册, 对齐 HistoryDataSource)
    if (this.listeners.indexOf(listener) >= 0) {
      return;
    }
    this.listeners.push(listener);
  }

  unregisterDataChangeListener(listener: DataChangeListener): void {
    const idx = this.listeners.indexOf(listener);
    if (idx >= 0) {
      this.listeners.splice(idx, 1);
    }
  }

  /** 整表替换 (加载失败清空 → 失败态可收起重试) */
  update(items: TGDialog[]): void {
    this.items = items;
    for (const l of this.listeners) {
      l.onDataReloaded();
    }
  }

  /** 分页追加 (每页 getChat 解析就绪逐条 onDataAdd, 仅刷新新增区段) */
  append(more: TGDialog[]): void {
    if (more.length === 0) return;
    const start: number = this.items.length;
    this.items = this.items.concat(more);
    for (const l of this.listeners) {
      for (let i = start; i < this.items.length; i++) {
        l.onDataAdd(i);
      }
    }
  }
}

/**
 * 用户资料面板 (tdesktop info profile 用户侧; 对齐 REFERENCE §3.7 框线图, 平板 380/85% 高)
 * 从联系人/会话打开: 名称/@username/手机号/在线状态 + 发消息
 * 增加拉黑/加联系人/举报操作 (对齐 tdesktop 用户资料面板)
 * P0 承载 (契约 §2.1.A / REFERENCE §3.7): 自定义全屏遮罩 → bindSheet 官方 Sheet
 * (手机 detents 半屏/全屏; 平板/2in1 CENTER 380×85% — profileSheetOptions);
 * 打开会话走 UiStore.openChat 唯一入口 (契约 §4.2); 全屏浮层 (通话/头像照片查看器)
 * 打开前收起 Sheet, 关闭后恢复。
 * 头像照片查看器 (v3 契约 §2.2): 本地不再挂 MediaViewer, 打开只调 MediaViewerSession.open
 * (MainWindow 窗口根唯一 bindContentCover 承载, 手机全屏形态可绘); Sheet 恢复由
 * @Monitor('viewerSession.isOpen') 驱动。CallScreen 资料页呼出与 MainWindowOverlays
 * 窗口根挂载 (来电/顶栏呼出) 为两处独立挂载点, 可同时存在 — XComponent 冲突由实例
 * 唯一 surface id 规避 (F25, CallScreen.ets:41)。
 */
@ComponentV2
export struct UserProfilePanel {

  @Param user: TGUser = this.makeDefault();
  @Param onClose: () => void = () => {};
  /** 打开私聊后关闭 (通知外层同步关闭会话列表浮层) */
  @Param onChatOpened: () => void = () => {};
  /** 通话面板覆盖层 */
  @Local showCall: boolean = false;
  /** 当前通话是否视频 (R28 FIX-J3: 通话按钮右键菜单「视频通话」置 true, 驱动 CallScreen isVideo) */
  @Local callIsVideo: boolean = false;
  /** 拉黑状态 (本地缓存, 操作后更新) */
  @Local isBlocked: boolean = false;
  /** 联系人状态副本 (user 是普通成员变量, 原地改 user.isContact 不触发重渲染; 进入时从 user 初始化) */
  @Local isContact: boolean = false;
  /** 视频头像本地路径 (hasVideoAvatar 时拉取) */
  @Local videoPath: string = '';
  /** 通话可用性 (userFullInfo.can_be_called, tl:2450; G09 通话按钮条件收窄判定) */
  @Local canBeCalled: boolean = false;
  /** 媒体查看器会话单例 (v3 契约 §2.2): 本地不再挂 MediaViewer, 打开/关闭全走 Session —
   *  MainWindow 窗口根唯一 bindContentCover 承载。@Local 持有 @ObservedV2 实例 +
   *  @Monitor 观察 isOpen (HistoryPanel @Monitor('uiStore.generation') 同款先例):
   *  查看器关闭 (✕/返回键/横滑) 后恢复资料 Sheet */
  @Local viewerSession: MediaViewerSession = MediaViewerSession.getInstance();
  /** 共同群组数量 (PC_41: getGroupsInCommon tl:11678 → Chats.total_count; -1=不可用/加载失败 → 隐藏行) */
  @Local commonGroupsCount: number = -1;
  /** 共同群组版本号 (R53 P3-05: 去掉 @State commonGroups 双份镜像 — 数据源为唯一事实源,
   *  append/清空后自增驱动重渲染; LazyForEach 行渲染由数据源 onDataAdd/onDataReloaded 驱动) */
  @Local commonGroupsVersion: number = 0;
  /** 共同群组 LazyForEach 数据源 (唯一事实源; append 增量 onDataAdd) */
  private commonGroupsDs: CommonGroupsDataSource = new CommonGroupsDataSource();
  /** 共同群组区展开开关 */
  @Local commonGroupsOpen: boolean = false;
  /** 共同群组列表加载中 (展开区显示加载态) */
  @Local commonGroupsLoading: boolean = false;
  /** 共同群组列表加载失败 (展开区显示失败文案, 可收起再展开重试) */
  @Local commonGroupsFailed: boolean = false;
  /** 资料页 bio 文本 (@Local 副本: user 为普通成员变量, 原地改不触发重渲染。
   *  初始取缓存值 (updateUserFullInfo 事件回填的 __tdUser.bio), aboutToAppear 主动拉取后覆盖 — 30-profile.md 问题#3) */
  @Local profileBio: string = '';
  /** 用户备注文本 (getUserNote → userFullInfo.note.text, tl:2450; 备注仅自己可见, 面板打开时拉取) */
  @Local profileNote: string = '';
  /** 备注编辑弹窗开关 (信息区备注行点击打开) */
  @Local noteEditOpen: boolean = false;
  /** 备注编辑草稿 (打开时取当前备注, 取消不改) */
  @Local noteDraft: string = '';
  /** 备注长度上限 (getOption user_note_text_length_max, 默认 128; 输入截断与计数) */
  @Local noteLimit: number = 128;
  /** 备注保存中 (防重复提交) */
  @Local noteSaving: boolean = false;
  /** 个人二维码浮层开关 (R52 X26: 43-doc-consistency-spec.md ⑤ 联系人/个人二维码未实现 →
   *  信息区下方入口行点击打开; 链接与显隐同面板生命周期, 关闭即销毁) */
  @Local qrOpen: boolean = false;
  /** 资料 Sheet 显隐 (挂载即弹出; 打开全屏浮层时临时收起, 浮层关闭后恢复) */
  @Local showSheet: boolean = true;
  /** 关闭守卫 (✕/遮罩/onDisappear 多路径只通知外部一次, 防 onClose 重复触发外层刷新) */
  private closed: boolean = false;
  /** Sheet 被程序收起 (打开全屏浮层) — onDisappear 区分「用户关闭」与「浮层暂收」 */
  private sheetDismissedByFloater: boolean = false;
  /** W20/L2: 外部来电 (TGEvent.CallOpen=310) 订阅回调 — 收资料 Sheet 防压住 MainWindow
   *  窗口根来电覆盖层 (bindSheet 系统弹层恒置顶, 无法 zIndex 解决; MainWindow.ets:871 A5
   *  同源处理)。A5/W20 语义: 来电打断资料页, 挂断后不恢复 (用户可重开; 与自身呼出路径
   *  startCallWith → openFloater + 挂断 restoreSheet 的恢复语义区分)。
   *  实现 = closePanel(): showSheet=false 触发 Sheet onDisappear → onSheetDisappear 未置
   *  sheetDismissedByFloater → 走用户关闭路径通知外部卸载, 面板整体关闭 — 无僵尸实例、
   *  无恢复路径; closed 守卫 (closePanel 内部) 防来电广播重复/与关闭竞态。
   *  不置 showCall: 外部来电由 MainWindow 窗口根 CallScreen 承载 (文件头注释两处独立
   *  挂载点), 本面板自身 CallScreen 仅由面板呼出路径驱动 — CallController 单通话状态机,
   *  通话中到达的新来电先入 pendingIncoming, 当前通话结束后才收养并发 CallOpen
   *  (CallController.ets:913/927), 不存在「面板自身 CallScreen 显示中又收 CallOpen」
   *  的双覆盖窗口 */
  private callOpenCb: (ctx: Object) => void = (ctx: Object) => {
    try {
      const c = ctx as Record<string, Object>;
      const peerId = (c['peerId'] as number) ?? 0;
      if (peerId > 0) {
        this.closePanel();
      }
    } catch (e) {
      // 参数解析失败忽略 (对齐 MainWindow.callOpenCb)
    }
  };

  private makeDefault(): TGUser {
    return {
      id: 0, firstName: '', lastName: '', username: '', phone: '',
      photoUrl: '', photoBigUrl: '', status: UserStatus.Empty, lastSeen: 0, isOnline: false,
      isBot: false, isVerified: false, isPremium: false, isContact: false,
      isMutualContact: false, isDeleted: false, isSelf: false, isSupport: false,
      bio: '', restrictionReason: '', hasVideoAvatar: false,
    };
  }

  aboutToAppear(): void {
    // Sheet 挂载即弹出 (外部 if 挂载销毁, 每次进入是新实例; 复位防异常路径残留)
    this.showSheet = true;
    this.closed = false;
    this.isContact = this.user.isContact;
    // 先显示缓存值 (避免空白闪烁), 再异步拉取覆盖 — 原实现仅依赖 updateUserFullInfo 事件回填,
    // 打开面板时不主动拉取 → bio 行通常空白 (30-profile.md 问题#3)
    this.profileBio = this.user.bio;
    // R52 F054: 原 loadProfileBio + loadCallAbility 各调一次 getFullUser (共 2 个 TDLib 请求),
    // 合并为单次拉取同时取 bio + can_be_called, 面板打开请求数 6 → 5
    this.loadFullUserInfo();
    this.loadBlockStatus();
    this.loadCommonGroupsCount();
    this.loadProfileNote();
    this.loadNoteLimit();
    // 视频头像 (hasVideoAvatar 时拉取动画文件; 无动画/失败静默静态兜底)
    if (this.user.id > 0 && this.user.hasVideoAvatar) {
      AvatarLoader.getInstance().ensureUserVideoAvatar(this.user.id).then((p: string) => {
        if (p.length > 0) {
          this.videoPath = p;
        }
      });
    }
    // W20/L2: 订阅外部来电 (CallOpen, 粘性) — 面板打开期间来电 → 收 Sheet 关面板
    // (挂断后不恢复, A5 语义); aboutToDisappear 对称退订 (组件销毁后不再收广播)
    NotificationCenter.getInstance().observe(TGEvent.CallOpen, this.callOpenCb as () => void);
  }

  aboutToDisappear(): void {
    // W20/L2: CallOpen 订阅对称退订 (对齐 MainWindow.aboutToDisappear 同事件退订范式;
    // 防已销毁组件收来电广播调 closePanel 写已卸载 @Local/重复通知外部卸载)
    NotificationCenter.getInstance().remove(TGEvent.CallOpen, this.callOpenCb as () => void);
  }

  /** 关闭资料面板 (✕/遮罩点击/Sheet onDisappear 多路径只通知外部一次;
   *  防 onClose 重复触发外层列表刷新等副作用) */
  private closePanel(): void {
    if (this.closed) return;
    this.closed = true;
    this.showSheet = false;
    // W9: 终态关闭复位内层弹窗 (备注编辑/二维码) — 防来电/✕ 关闭后重开面板残留内层覆盖层
    // (openFloater 恢复路径不经过本方法, 全屏浮层关闭后内层状态按"回到原现场"保留)
    this.noteEditOpen = false;
    this.qrOpen = false;
    this.onClose();
  }

  /** Sheet 关闭回调 (用户关闭/程序收起都触发): 程序收起 (打开全屏浮层) 不通知外部,
   *  浮层关闭后由 restoreSheet() 恢复; 用户关闭 (遮罩/返回键) → 关面板通知外部卸载 */
  private onSheetDisappear(): void {
    this.showSheet = false;
    if (this.sheetDismissedByFloater) {
      this.sheetDismissedByFloater = false;
      return;
    }
    this.closePanel();
  }

  /** 打开全屏浮层 (通话/头像照片查看器): 先收起资料 Sheet, 防止系统 Sheet 遮挡全屏浮层 */
  private openFloater(): void {
    this.sheetDismissedByFloater = true;
    this.showSheet = false;
  }

  /** 全屏浮层关闭: 重新弹出资料 Sheet (组件未销毁, 面板 @Local 状态保留)。
   *  R57 竞态防护: 面板已被用户关闭 (closed=true) → 不再弹回 Sheet —
   *  防「关闭资料页后查看器/通话才结束」时僵尸重弹 (Sheet 与 Cover 状态竞争) */
  private restoreSheet(): void {
    if (this.closed) return;
    this.showSheet = true;
  }

  /** 查看器会话开关观察 (v3 契约 §2.2): isOpen → false (MainWindow 根 Cover 关闭:
   *  ✕/返回键/横滑) 时恢复资料 Sheet — 替代旧 MediaViewer onClose 回调;
   *  打开瞬间 isOpen→true 不动作 (Sheet 已在 openPhotoViewer 里先收起) */
  @Monitor('viewerSession.isOpen')
  private onViewerSessionChanged(propName: string): void {
    if (!this.viewerSession.isOpen) {
      this.restoreSheet();
    }
  }

  /** 复制文本到剪贴板 (用户名/手机号等) */
  private async copyText(text: string, label: string): Promise<void> {
    try {
      // pasteboard: 官方语义 — createData(mime, value) 按 MIME 构造剪贴板记录 (TEXT_PLAIN=纯文本),
      // getSystemPasteboard().setData() 异步写入系统剪贴板 (Promise, 失败 reject → catch toast 兜底)
      const data = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, text);
      await pasteboard.getSystemPasteboard().setData(data);
      this.getUIContext().getPromptAction().showToast({ message: label + rs('chatheader_copied', '已复制') });
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: rs('copy_failed', '复制失败') });
    }
  }

  private fullName(): string {
    return (this.user.firstName + ' ' + this.user.lastName).trim();
  }

  /** 个人二维码内容 (R52 X26): 用户公开资料链接 — 有 username 用 t.me 短链 (浏览器/扫码
   *  通用), 无 username 用 tg://user?id= (仅 Telegram 客户端可扫, 与 tdesktop 无 username
   *  用户分享链接同款)。本地构造, 等价 getDeepLinkInfo 目标链接, 免网络往返; 用户 id 恒 >0
   *  由调用方保证 (makeDefault id=0 仅兜底, 入口点击时面板必然已载入真实用户) */
  private profileLink(): string {
    if (this.user.username.length > 0) {
      return 'https://t.me/' + this.user.username;
    }
    return 'tg://user?id=' + this.user.id;
  }

  private statusText(): string {
    if (this.user.isOnline) return rs('online', '在线');
    if (this.user.lastSeen > 0) {
      const diff = Math.floor(Date.now() / 1000) - this.user.lastSeen;
      // diff<60 秒: 原实现落入 <3600 分支显示"0 分钟前上线", 补"刚刚上线"分支 (R53 P3-05)
      if (diff < 60) return rs('chatheader_seen_just_now', '刚刚上线');
      if (diff < 3600) return Math.floor(diff / 60) + ' ' + rs('chatheader_seen_min_ago', '分钟前上线');
      if (diff < 86400) return Math.floor(diff / 3600) + ' ' + rs('chatheader_seen_hour_ago', '小时前上线');
      return rs('offline', '离线');
    }
    return '';
  }

  /** 加载拉黑状态 (含 bot: 已拉黑 bot 需显示徽标才能取消拉黑, 不再提前 return) */
  private async loadBlockStatus(): Promise<void> {
    if (this.user.isSelf) return;
    try {
      const chat = await TDLibService.getInstance().createPrivateChat(this.user.id);
      const blockStatus = chat['is_blocked'];
      this.isBlocked = blockStatus === true;
    } catch (e) {
      // 无法获取, 默认未拉黑
    }
  }

  /** 加载他人资料完整信息 (单次 getFullUser 同时取 bio + can_be_called — R52 F054:
   *  合并原 loadProfileBio/loadCallAbility 两次调用, 减 1 个 TDLib 请求)。
   *  bio 为 formattedText 对象 (td:2450) 取 .text (范式同 Dialogs.ets:2055-2057);
   *  非空才覆盖缓存值 (空 bio 不覆盖, 避免拉取竞态清掉缓存, 30-profile.md 问题#3);
   *  通话可用性: 非 bot/self 才判定 (原 loadCallAbility 条件), 失败保持 false 隐藏通话入口。
   *  单用户模态面板, 关闭即销毁, 无竞态保护需求 */
  private async loadFullUserInfo(): Promise<void> {
    if (this.user.id <= 0) return;
    try {
      const full = await TDLibService.getInstance().getFullUser(this.user.id);
      const bioObj = full['bio'] as Record<string, Object> | undefined;
      const bio = bioObj ? (bioObj['text'] as string ?? '') : '';
      if (bio.length > 0) {
        this.profileBio = bio;
      }
      if (!this.user.isBot && !this.user.isSelf) {
        this.canBeCalled = full['can_be_called'] === true;
      }
    } catch (e) {
      // 拉取失败: bio 保留缓存值 (this.user.bio), canBeCalled 保持 false, 静默
    }
  }

  /** 加载用户备注 (getUserNote → userFullInfo.note.text, td_api.h:40013; 备注仅自己可见)。
   *  与 bio 不同: 空备注是合法常态, 拉取成功即整体覆盖 (含清空场景);
   *  失败静默保留初始空值。单用户模态面板, 关闭即销毁, 无竞态保护需求 */
  private async loadProfileNote(): Promise<void> {
    if (this.user.id <= 0 || this.user.isSelf) return;
    try {
      this.profileNote = await TDLibService.getInstance().getUserNote(this.user.id);
    } catch (e) {
      // 拉取失败: 保持空, 静默
    }
  }

  /** 加载备注长度上限 (getOption("user_note_text_length_max"); 失败用 TDLib 默认 128) */
  private async loadNoteLimit(): Promise<void> {
    try {
      this.noteLimit = await TDLibService.getInstance().getUserNoteLengthLimit();
    } catch (e) {
      // 回退默认 128
    }
  }

  /** 打开备注编辑弹窗 (草稿取当前备注; 空备注 → 草稿空串即"添加备注") */
  private openNoteEdit(): void {
    this.noteDraft = this.profileNote;
    this.noteEditOpen = true;
  }

  /** 保存备注 (空串 = 清除备注 → setUserNote note=null; 成功后回填并关闭弹窗) */
  private async saveNote(): Promise<void> {
    if (this.noteSaving) return;
    const text = this.noteDraft.trim();
    if (text.length > this.noteLimit) {
      this.getUIContext().getPromptAction().showToast({ message: rs('note_too_long', '备注过长 (上限 %1$d 字符)', this.noteLimit) });
      return;
    }
    this.noteSaving = true;
    try {
      await TDLibService.getInstance().setUserNote(this.user.id, text);
      this.profileNote = text;
      this.noteEditOpen = false;
      this.getUIContext().getPromptAction().showToast({ message: text.length > 0 ? rs('note_saved', '备注已保存') : rs('note_cleared', '备注已清除') });
    } catch (e) {
      // E'12 守卫 (同 startChat 范式): 保存在途面板已关 (组件销毁) → 跳过 toast (getUIContext 会抛错)
      if (this.closed) return;
      this.getUIContext().getPromptAction().showToast({ message: rs('save_failed_short', '保存失败') });
    } finally {
      this.noteSaving = false;
    }
  }

  /** 加载共同群组数量 (getGroupsInCommon tl:11678 → Chats.total_count; 经 TDLibService
   *  getGroupsInCommon 类型化封装调用, 不 send 直调。自己/不可用 → 保持 -1 不显示行) */
  private async loadCommonGroupsCount(): Promise<void> {
    if (this.user.id <= 0 || this.user.isSelf) return;
    try {
      const res = await TDLibService.getInstance().getGroupsInCommon(this.user.id, 0, 100);
      this.commonGroupsCount = (res['total_count'] as number) ?? 0;
    } catch (e) {
      this.commonGroupsCount = -1;
    }
  }

  /** 展开/收起共同群组列表 (首次展开才拉取; 失败后可收起再展开重试) */
  private toggleCommonGroups(): void {
    this.commonGroupsOpen = !this.commonGroupsOpen;
    if (this.commonGroupsOpen && !this.commonGroupsLoading && this.commonGroupsDs.totalCount() === 0) {
      this.loadCommonGroupList();
    }
  }

  /** 拉取共同群组列表: getGroupsInCommon 分页 (offset_chat_id=上批末位 chat_id) →
   *  每页并发 getChat 取标题/头像 (tdChatToTGDialog; 单个会话失败跳过) →
   *  页就绪即 append 进 LazyForEach 数据源 (R44 A2: 分页 onDataAdd, 首屏不等全量)。
   *  R53 P3-05: 死循环防护 — 跨页 chat_id 去重 (重复 id 页 → offset 停滞即终止) +
   *  offset 未推进检测 + 最大页数上限 (100 页 × 100/页, 服务端异常也不卡死) */
  private async loadCommonGroupList(): Promise<void> {
    this.commonGroupsLoading = true;
    this.commonGroupsFailed = false;
    const seenIds: Set<number> = new Set<number>();
    try {
      let offset = 0;
      let lastOffset = -1;
      let pages = 0;
      while (true) {
        // TDLib 异常返回重复分页键: offset 不变 → 死循环; 页数封顶双保险
        if (offset === lastOffset || pages >= 100) break;
        lastOffset = offset;
        pages++;
        const res = await TDLibService.getInstance().getGroupsInCommon(this.user.id, offset, 100);
        const rawBatch: number[] = (res['chat_ids'] as number[]) ?? [];
        // 页内 + 跨页去重 (重复 chat_id 只渲染一次; 整页重复时 rawBatch 满页会继续翻,
        // 下一轮 offset 未推进 → 顶部 guard 终止)
        const batch: number[] = [];
        for (const id of rawBatch) {
          if (id > 0 && !seenIds.has(id)) {
            seenIds.add(id);
            batch.push(id);
          }
        }
        if (batch.length === 0) {
          if (rawBatch.length < 100) break;   // 不满页: 服务端已给完
          offset = rawBatch[rawBatch.length - 1];
          continue;
        }
        // 页内按原序收集 (下标槽位填充, 与 getChat 完成序解耦 — 原全量 Promise.all 按完成序 push 即乱序)
        const page: TGDialog[] = new Array<TGDialog>(batch.length);
        await Promise.all(batch.map(async (chatId: number, i: number): Promise<void> => {
          try {
            page[i] = tdChatToTGDialog(await TDLibService.getInstance().getChat(chatId));
          } catch (e) {
            // 单个会话失败跳过
          }
        }));
        const dialogs: TGDialog[] = [];
        for (const d of page) {
          if (d !== undefined) dialogs.push(d);
        }
        if (dialogs.length > 0) {
          this.commonGroupsDs.append(dialogs);
          this.commonGroupsVersion++;   // 数据源 append 通知 LazyForEach, 版本号驱动条件区重渲染
        }
        if (rawBatch.length < 100) break;
        offset = rawBatch[rawBatch.length - 1];
      }
    } catch (e) {
      // 失败: 清空已加载部分 → 失败态 (收起再展开可重试, 与全量加载失败行为一致)
      this.commonGroupsDs.update([]);
      this.commonGroupsVersion++;
      this.commonGroupsFailed = true;
    } finally {
      this.commonGroupsLoading = false;
    }
  }

  /** 打开共同群组会话 (P0 打开链, 契约 §4.2: UiStore.openChat 唯一入口 + generation;
   *  会话可不在主列表, MainWindowColumns 读 selectedChatId 直开; 列表高亮由
   *  MainWindow 桥接 Dialogs.select 同步 — MainWindow.ets:892) */
  private openCommonGroup(chatId: number): void {
    if (chatId === 0) return;
    UiStore.getInstance().openChat(chatId, undefined, 'profile:commonGroup');
    this.onChatOpened();
    this.closePanel();
  }

  /** 头像照片查看器 (v3 契约 §2.2): getUserProfilePhotos (tl:14390) → 每张取最大尺寸
   *  photoSize.photo file → ViewerItem[] (path 取本地缓存, 未下载项 fileId>0 + path=''
   *  也进列表, 由查看器内按需下载 — 契约「未下载项也要进列表, 左右翻不丢」) →
   *  MediaViewerSession.open (MainWindow 窗口根唯一 Cover)。
   *  无照片/RPC 失败 → 回退开会话 (保持原头像点击行为) */
  private async openPhotoViewer(): Promise<void> {
    if (this.user.id <= 0) {
      this.startChat();
      return;
    }
    try {
      const res = await TDLibService.getInstance().getUserProfilePhotos(this.user.id, 0, 100);
      const photos = (res['photos'] as Record<string, Object>[]) ?? [];
      // R57 竞态防护 (Sheet/Cover 状态竞争): getUserProfilePhotos 拉取窗口期面板已被用户
      // 关闭 (✕/下滑/返回键, closed=true) → 放弃本次打开 — 否则 await 之后仍会
      // Session.open 弹出窗口根全屏查看器, 用户「关了资料页却跳出照片全屏」
      if (this.closed) return;
      // 私聊头像举报上下文 (第 7 波 P1 保留): reportChatPhoto 的 chat_id 必须是私聊会话 id
      // (user.id 是 user_id, 经 createPrivateChat 转 chat.id — 同 reportUser 范式);
      // 自己资料页/拉取失败 → 0, 查看器不显示举报照片项, 浏览不受影响
      // W16 (E11 O1): 查看器「举报照片」接回 — reportChatId 非零时逐项携带 reportFileId
      // (头像全图 file.id), MainWindow 映射 MediaViewer reportPhoto* 参数启用菜单
      let reportChatId: number = 0;
      if (!this.user.isSelf) {
        try {
          const chat = await TDLibService.getInstance().createPrivateChat(this.user.id);
          reportChatId = (chat['id'] as number) ?? 0;
        } catch (e) {
          // 静默: 无举报上下文, 查看器正常浏览
        }
      }
      const items: ViewerItem[] = [];
      for (const photo of photos) {
        const sizes = (photo['sizes'] as Record<string, Object>[]) ?? [];
        let bestId = 0;
        let bestW = 0;
        let bestH = 0;
        let bestSize = 0;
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
              bestSize = pf ? ((pf['size'] as number) ?? 0) : 0;
            }
          }
        }
        if (bestId > 0) {
          items.push({
            kind: 'photo',
            path: MediaStore.getInstance().getLocalPath(bestId),
            fileId: bestId,
            messageId: 0,
            chatId: reportChatId,
            width: bestW,
            height: bestH,
            caption: '',
            mime: '',
            size: bestSize,
            spoiler: false,
            stickerFormat: '',
            // W16: 头像全图 file.id → 查看器「举报照片」(reportChatPhoto); 无举报上下文 (自己) 不填
            reportFileId: reportChatId !== 0 ? bestId : 0,
          });
        }
      }
      if (items.length === 0) {
        // R57 竞态防护 (与 catch 分支同款): 无照片回退开会话前再查一次面板关闭 —
        // createPrivateChat (举报上下文) 拉取窗口期面板已关 (closed=true) 时放弃回退,
        // 防「关了资料页却跳出会话」僵尸开 (第 1 波 #17 四守卫之外的空照片兜底路径)
        if (this.closed) return;
        this.startChat();
        return;
      }
      // R52 F054 保留: 浏览上限前 20 张 (100 张全量胶片条过重; 头像照片 20 张浏览足够。
      // 与旧实现差异: 不再预先下载 — 未下载项只进列表, 查看器内按需下载, 无浪费流量)
      const limited: ViewerItem[] = items.slice(0, 20);
      // createPrivateChat (举报上下文) 拉取窗口期面板已关 → 放弃打开 (同 R57 竞态防护:
      // 不收起 Sheet、不 Session.open, 防关闭后误弹全屏查看器)
      if (this.closed) return;
      // 全屏查看器打开前先收起资料 Sheet (防系统 Sheet 遮挡窗口根 cover; 关闭后由
      // @Monitor('viewerSession.isOpen') → restoreSheet 恢复)
      this.openFloater();
      MediaViewerSession.getInstance().open({
        items: limited,
        index: 0,
        chatId: reportChatId,
        messageId: 0,
        source: 'profile'
      });
    } catch (e) {
      // 拉取失败且面板已关 → 不再回退开会话 (防关闭后误开会话, 同 R57 竞态防护)
      if (this.closed) return;
      this.startChat();
    }
  }

  /** 开始私聊: createPrivateChat → UiStore.openChat 唯一入口打开 (P0 打开链, 契约 §4.2;
   *  generation 自增保证同会话重复打开也生效; 列表高亮由 MainWindow 桥接 Dialogs.select
   *  同步 — MainWindow.ets:892)
   *  E'12 第 6 处 closed 守卫 (第 1 波 #17 四守卫 + R14 第 5 守卫之外): 发消息按钮与
   *  头像无照片回退共用本方法, createPrivateChat 拉取窗口期面板已被用户关闭 →
   *  放弃开会话, 防「关了资料页却跳出会话」僵尸开 — UiStore.openChat 是全局副作用,
   *  不随面板销毁而取消; catch 分支同理, 销毁组件上 getUIContext() 会抛错
   *  (ContactsPanel.ets:456 同款防护先例) */
  private async startChat(): Promise<void> {
    try {
      const res = await TDLibService.getInstance().createPrivateChat(this.user.id);
      if (this.closed) return;
      const chatId = res['id'] as number;
      if (chatId !== 0) {
        UiStore.getInstance().openChat(chatId, undefined, 'profile:startChat');
        this.onChatOpened();
        this.closePanel();
      }
    } catch (e) {
      // 面板已关 (组件销毁) → 跳过 toast (getUIContext 在销毁组件上调用会抛错)
      if (this.closed) return;
      this.getUIContext().getPromptAction().showToast({ message: rs('open_chat_failed', '无法打开会话') });
    }
  }

  /** 发起通话 → CallController.startCall → CallScreen 覆盖层 (R28 FIX-J3: 通话按钮左键
   *  直呼语音, 右键菜单可选语音/视频; isVideo 对齐 R27-L11d startHeaderCall(isVideo) 模式 —
   *  视频无需前置相机申请, 媒体层内部申请+被拒不中止通话自动降级纯语音) */
  private startCallWith(isVideo: boolean): void {
    PermissionManager.getInstance().requestMicrophone().then((granted: boolean) => {
      if (!granted) {
        // R33 FIX-R6: 被拒引导 — 永久拒绝弹「去设置开启」确认框, 普通拒绝保持 toast
        PermissionManager.getInstance().showDeniedGuide('ohos.permission.MICROPHONE',
          rs('profile_need_mic', '需要麦克风权限才能通话'));
        return;
      }
      this.callIsVideo = isVideo;
      // 通话覆盖层全屏, 先收起资料 Sheet (防遮挡; 挂断后 CallScreen onEnd → restoreSheet 恢复)
      this.openFloater();
      this.showCall = true;
      CallController.getInstance().startCall(this.user.id, this.fullName(), isVideo).then((ok: boolean) => {
        if (!ok) {
          this.showCall = false;
          // 发起失败: 恢复资料 Sheet (openFloater 已收起)
          this.restoreSheet();
          this.getUIContext().getPromptAction().showToast({ message: rs('call_start_failed', '通话发起失败') });
        }
      });
    });
  }

  /** 通话按钮右键菜单 (R28 FIX-J3, 对齐 R27-L11d TGChatHeader.CallMenu — 左键直呼语音,
   *  右键弹菜单「语音通话」「视频通话」两项; 文案复用既有 voice_call/video_call 资源) */
  @Builder
  CallMenu() {
    Menu() {
      MenuItem({ content: '📞 ' + rs('voice_call', '语音通话') })
        .onClick(() => { this.startCallWith(false); })
      MenuItem({ content: '📹 ' + rs('video_call', '视频通话') })
        .onClick(() => { this.startCallWith(true); })
    }
  }

  /** 拉黑/取消拉黑 (拉黑为破坏性操作弹确认框; 取消拉黑直接执行) */
  private async toggleBlock(): Promise<void> {
    if (!this.isBlocked) {
      const ok: boolean = await showConfirmDialog(this.getUIContext(), {
        title: rs('profile_block_title', '拉黑用户'),
        message: rs('profile_block_confirm_msg', '拉黑后该用户将无法再联系你，确定拉黑？'),
        confirmText: rs('profile_block_confirm', '拉黑'),
        danger: true,
      });
      if (!ok) return;
    }
    try {
      const newBlocked = !this.isBlocked;
      // user.id 即正 user_id, 直接走 setMessageSenderBlocked (isUser=true), 不经过 createPrivateChat 的 chat.id 中转
      await TDLibService.getInstance().setMessageSenderBlocked(this.user.id, true, newBlocked);
      this.isBlocked = newBlocked;
      this.getUIContext().getPromptAction().showToast({ message: newBlocked ? rs('profile_blocked', '已拉黑该用户') : rs('profile_unblocked', '已取消拉黑') });
    } catch (e) {
      // E'12 守卫 (同 startChat 范式): 操作在途面板已关 (组件销毁) → 跳过 toast (getUIContext 会抛错)
      if (this.closed) return;
      this.getUIContext().getPromptAction().showToast({ message: rs('action_failed', '操作失败') });
    }
  }

  /** 添加/删除联系人 (删除弹确认框; 添加直接执行) */
  private async toggleContact(): Promise<void> {
    if (this.user.isContact) {
      const ok: boolean = await showConfirmDialog(this.getUIContext(), {
        title: rs('profile_remove_contact_title', '移除联系人'),
        message: rs('profile_remove_contact_msg', '确定将该用户从联系人中移除？'),
        confirmText: rs('remove', '移除'),
        danger: true,
      });
      if (!ok) return;
    }
    try {
      if (this.user.isContact) {
        await TDLibService.getInstance().removeContacts([this.user.id]);
        this.user.isContact = false;
        this.isContact = false;
        this.getUIContext().getPromptAction().showToast({ message: rs('profile_contact_removed', '已从联系人中移除') });
      } else {
        await TDLibService.getInstance().addContact(this.user.id, this.user.firstName, this.user.lastName);
        this.user.isContact = true;
        this.isContact = true;
        this.getUIContext().getPromptAction().showToast({ message: rs('add_to_contacts', '已添加到联系人') });
      }
    } catch (e) {
      // E'12 守卫 (同 startChat 范式): 操作在途面板已关 (组件销毁) → 跳过 toast (getUIContext 会抛错)
      if (this.closed) return;
      this.getUIContext().getPromptAction().showToast({ message: rs('action_failed', '操作失败') });
    }
  }

  /** 举报用户 (原因向导见 pc/common/ReportFlow: 首调 reportChat → 原因列表 → 选中原因二次提交) */
  private async reportUser(): Promise<void> {
    try {
      const chat = await TDLibService.getInstance().createPrivateChat(this.user.id);
      const chatId = chat['id'] as number;
      await reportChatWizard(TDLibService.getInstance(), chatId, this.getUIContext());
    } catch (e) {
      // E'12 守卫 (同 startChat 范式): 举报在途面板已关 (组件销毁) → 跳过 toast (getUIContext 会抛错)
      if (this.closed) return;
      this.getUIContext().getPromptAction().showToast({ message: rs('report_failed', '举报失败') });
    }
  }

  build() {
    // P0 承载重构 (契约 §2.1.A / §5.3「资料 → Sheet」): 资料页不再自绘全屏遮罩,
    // 改 bindSheet 官方 Sheet (手机 detents 半屏/全屏; 平板 CENTER 380×85% —
    // profileSheetOptions, 对齐 REFERENCE §3.7 框线图);
    // 根 Stack 仅为透明挂载点 + 通话覆盖层承载; 全屏浮层 (通话/头像照片查看器) 打开
    // 前先收起 Sheet (onDisappear 经 sheetDismissedByFloater 区分, 不误关面板),
    // 浮层关闭后 restoreSheet() 重新弹出 (查看器关闭由 @Monitor('viewerSession.isOpen') 驱动)。
    Stack() {
      // 通话覆盖层 (全屏, 浮于资料面板之上; isVideo 由发起路径驱动 — R28 FIX-J3:
      // 左键语音=false, 右键菜单「视频通话」=true; 打开前 openFloater 收起 Sheet)
      if (this.showCall) {
        CallScreen({
          peerId: this.user.id,
          peerName: this.fullName(),
          isVideo: this.callIsVideo,
          onEnd: () => {
            this.showCall = false;
            this.restoreSheet();
          }
        })
      }
      // 头像照片查看器 (v3 契约 §2.2): 本地不再挂 MediaViewer — 打开走
      // MediaViewerSession.open (openPhotoViewer), 承载在 MainWindow 窗口根唯一
      // bindContentCover; 关闭后 Sheet 恢复由 @Monitor('viewerSession.isOpen') 驱动
    }
    .width('100%')
    .height('100%')
    // 挂载点透明不拦截点击 (Sheet/全屏浮层独立承载; 子组件命中不受影响)
    .hitTestBehavior(HitTestMode.None)
    .bindSheet(this.showSheet, () => { this.ProfileSheet(); }, this.profileSheetOptions())
  }

  /** 资料 Sheet 形态 (契约 §2.1.A / REFERENCE §3.7「手机 Sheet / 宽屏可弹层」):
   *  手机 detents 半屏/全屏 (资料长内容两档切换); 平板/2in1 SheetType.CENTER 固定宽
   *  380vp (契约 360-420vp 区间, 同 DialogsScreen.storyPostSheetOptions 惯例) + '85%' 高
   *  (REFERENCE §3.7 框线图); showClose/dragBar true (契约强制);
   *  deviceInfo 读取防御 (惯例同 LoginScreen.countrySheetOptions): 异常回退手机形态。
   *  onWillDismiss 内层弹窗优先拦截; onDisappear 区分浮层暂收/用户关闭 (坑 #12) */
  private profileSheetOptions(): SheetOptions {
    let isPhone: boolean = true;
    try {
      isPhone = deviceInfo.deviceType === 'phone';
    } catch (e) {
      // 读取失败 (异常环境): 回退手机形态 (detents 底部弹, 全形态可用)
    }
    if (isPhone) {
      return {
        detents: [SheetSize.MEDIUM, SheetSize.LARGE],
        showClose: true,
        dragBar: true,
        onWillDismiss: (action: DismissSheetAction) => {
          // 内层弹窗 (备注编辑/二维码) 打开时点遮罩只关内层, 对齐现状「弹窗遮罩点击只关弹窗」
          if (this.noteEditOpen) {
            this.noteEditOpen = false;
            return;
          }
          if (this.qrOpen) {
            this.qrOpen = false;
            return;
          }
          action.dismiss();
          this.closePanel();
        },
        onDisappear: () => { this.onSheetDisappear(); }
      };
    }
    return {
      preferType: SheetType.CENTER,
      width: 380,
      height: '85%',
      showClose: true,
      dragBar: true,
      onWillDismiss: (action: DismissSheetAction) => {
        // 内层弹窗 (备注编辑/二维码) 打开时点遮罩只关内层, 对齐现状「弹窗遮罩点击只关弹窗」
        if (this.noteEditOpen) {
          this.noteEditOpen = false;
          return;
        }
        if (this.qrOpen) {
          this.qrOpen = false;
          return;
        }
        action.dismiss();
        this.closePanel();
      },
      onDisappear: () => { this.onSheetDisappear(); }
    };
  }

  /** 资料面板 Sheet 内容 (原面板主体 Column; 内层弹窗 备注编辑/二维码 以 Sheet 内容全屏覆盖保留) */
  @Builder
  ProfileSheet() {
    Stack() {
      Column() {
        // 关闭
        Row() {
          Blank()
          Text('✕')
            .fontSize(16)
            .fontColor($r('app.color.pc_text_secondary'))
            .width(32)
            .height(32)
            .textAlign(TextAlign.Center)
            .borderRadius(16)
            .onClick(() => { this.closePanel(); })
            .accessibilityText(rs('close', '关闭'))
        }
        .width('100%')
        .padding({ right: 8, top: 8 })

        // 内容区: 可滚动 (R52 F054: 面板高度不足时底部操作按钮 发消息/通话/举报
        // 溢出裁剪不可达; Sheet 85% 高内 Scroll 滚动, 底部按钮始终可达)
        Scroll() {
          Column() {
        // 头像 (视频头像优先, 静态照片/首字母兜底; 点击打开头像照片查看器, 无照片回退开会话)
        TGVAvatar({
          name: (this.user.firstName + ' ' + this.user.lastName).trim(),
          uri: this.user.photoUrl,
          videoUri: this.videoPath,
          seed: this.user.id,
          avatarSize: 96,
          showOnline: this.user.isOnline,
          onTap: () => { this.openPhotoViewer(); }
        })
        .margin({ top: 12 })

        // 名称 + 状态
        Text(this.fullName())
          .fontSize(18)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.pc_text'))
          .margin({ top: 12 })
        if (this.user.username.length > 0) {
          Text('@' + this.user.username)
            .fontSize(13)
            .fontColor($r('app.color.pc_accent'))
            .margin({ top: 4 })
            // 点击复制用户名
            .onClick(() => { this.copyText('@' + this.user.username, rs('username', '用户名')); })
        }
        if (this.statusText().length > 0) {
          Text(this.statusText())
            .fontSize(12)
            .fontColor($r('app.color.pc_text_hint'))
            .margin({ top: 4 })
        }
        // 互为联系人标识 (R49 F91/P3-3: isMutualContact 已映射零展示 → 名称区徽标; 互加=双方互为联系人)
        if (this.user.isMutualContact && !this.user.isSelf) {
          Text('✓ ' + rs('profile_mutual_contact', '互为联系人'))
            .fontSize(11)
            .fontColor(Color.White)
            .backgroundColor($r('app.color.pc_accent'))
            .borderRadius(8)
            .padding({ left: 8, right: 8, top: 2, bottom: 2 })
            .margin({ top: 4 })
        }
        if (this.user.isBot) {
          Text(rs('bot', '机器人'))
            .fontSize(11)
            .fontColor(Color.White)
            .backgroundColor('#6B7280')
            .borderRadius(8)
            .padding({ left: 8, right: 8, top: 2, bottom: 2 })
            .margin({ top: 4 })
        }
        // 拉黑状态标识
        if (this.isBlocked) {
          Text(rs('profile_blocked_badge', '已拉黑'))
            .fontSize(11)
            .fontColor(Color.White)
            .backgroundColor($r('app.color.pc_red'))
            .borderRadius(8)
            .padding({ left: 8, right: 8, top: 2, bottom: 2 })
            .margin({ top: 4 })
        }

        // 信息区
        Column() {
          if (this.user.phone.length > 0) {
            Row() {
              SymbolGlyph(SYM_PHONE).fontSize(14).width(32)
              Text(this.user.phone).fontSize(14).fontColor($r('app.color.pc_text'))
              Blank()
            }
            .width('100%')
            .height(44)
            .padding({ left: 12, right: 12 })
            // 点击复制手机号
            .onClick(() => { this.copyText(this.user.phone, rs('contact_phone_hint', '手机号')); })
            Divider().color($r('app.color.pc_divider'))
          }
          if (this.profileBio.length > 0) {
            Row() {
              SymbolGlyph(SYM_EDIT).fontSize(14).width(32)
              Text(this.profileBio)
                .fontSize(13)
                .fontColor($r('app.color.pc_text_secondary'))
                .maxLines(3)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .layoutWeight(1)
            }
            .width('100%')
            .padding({ left: 12, right: 12, top: 8, bottom: 8 })
            .alignItems(VerticalAlign.Top)
          }
          // 备注行 (FIX-21a: userFullInfo.note 映射展示; 非自己恒显示, 空备注显示"添加备注"占位,
          // 点击打开编辑弹窗 — PC 资料页 Note 入口)
          if (!this.user.isSelf) {
            Row() {
              SymbolGlyph(SYM_DOC_TEXT).fontSize(14).width(32)
              Text(this.profileNote.length > 0 ? this.profileNote : rs('profile_add_note', '添加备注'))
                .fontSize(13)
                .fontColor(this.profileNote.length > 0 ? $r('app.color.pc_text_secondary') : $r('app.color.pc_text_hint'))
                .maxLines(2)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .layoutWeight(1)
              Text('›')
                .fontSize(14)
                .fontColor($r('app.color.pc_text_hint'))
            }
            .width('100%')
            .padding({ left: 12, right: 12, top: 8, bottom: 8 })
            .alignItems(VerticalAlign.Top)
            .onClick(() => { this.openNoteEdit(); })
          }
        }
        .width('100%')
        .backgroundColor($r('app.color.pc_bg'))
        .borderRadius(10)
        .margin({ top: 16, left: 16, right: 16 })

        // 个人二维码入口 (R52 X26: 43-doc-consistency-spec.md ⑤ 联系人/个人二维码未实现 →
        // 与共同群组行同款骨架; 自己与他人均显示 — 二维码内容为用户资料链接, 可分享本人或联系人主页)
        Column() {
          Row() {
            SymbolGlyph(SYM_LINK).fontSize(14).width(32)
            Text(rs('profile_qr_entry', '二维码'))
              .fontSize(14)
              .fontColor($r('app.color.pc_text'))
              .layoutWeight(1)
            Text('›')
              .fontSize(14)
              .fontColor($r('app.color.pc_text_hint'))
          }
          .width('100%')
          .height(44)
          .padding({ left: 12, right: 12 })
          .onClick(() => { this.qrOpen = true; })
        }
        .width('100%')
        .backgroundColor($r('app.color.pc_bg'))
        .borderRadius(10)
        .margin({ top: 12, left: 16, right: 16 })

        // 共同群组 (PC_41: getGroupsInCommon 数量行 + 点击展开列表; 无共同群组/失败不显示)
        if (this.commonGroupsCount > 0) {
          Column() {
            Row() {
              SymbolGlyph(SYM_GROUP).fontSize(14).width(32)
              Text(rs('profile_common_groups', '共同群组'))
                .fontSize(14)
                .fontColor($r('app.color.pc_text'))
                .layoutWeight(1)
              Text(String(this.commonGroupsCount))
                .fontSize(12)
                .fontColor($r('app.color.pc_text_secondary'))
                .margin({ right: 4 })
              Text(this.commonGroupsOpen ? '▾' : '›')
                .fontSize(14)
                .fontColor($r('app.color.pc_text_hint'))
            }
            .width('100%')
            .height(44)
            .padding({ left: 12, right: 12 })
            .onClick(() => { this.toggleCommonGroups(); })

            if (this.commonGroupsOpen) {
              Divider().color($r('app.color.pc_divider'))
              // R44 A2: 分页追加期间已有行 → 直接渲染列表 (行随页到达增量出现); 空时按态显示加载中/失败/暂无
              if (this.commonGroupsLoading && this.commonGroupsDs.totalCount() === 0) {
                Text(rs('loading', '加载中…'))
                  .fontSize(12)
                  .fontColor($r('app.color.pc_text_hint'))
                  .width('100%')
                  .height(40)
                  .textAlign(TextAlign.Center)
              } else if (this.commonGroupsFailed && this.commonGroupsDs.totalCount() === 0) {
                Text(rs('load_fail', '加载失败'))
                  .fontSize(12)
                  .fontColor($r('app.color.pc_text_hint'))
                  .width('100%')
                  .height(40)
                  .textAlign(TextAlign.Center)
              } else if (this.commonGroupsDs.totalCount() === 0) {
                Text(rs('profile_no_common_groups', '暂无共同群组'))
                  .fontSize(12)
                  .fontColor($r('app.color.pc_text_hint'))
                  .width('100%')
                  .height(40)
                  .textAlign(TextAlign.Center)
              } else {
                List() {
                  LazyForEach(this.commonGroupsDs, (g: TGDialog) => {
                    ListItem() {
                      Row() {
                        PCAvatar({ dialogId: g.id, title: g.title, avatarSize: 32 })
                        Text(g.title)
                          .fontSize(13)
                          .fontColor($r('app.color.pc_text'))
                          .maxLines(1)
                          .textOverflow({ overflow: TextOverflow.Ellipsis })
                          .layoutWeight(1)
                          .margin({ left: 10 })
                      }
                      .width('100%')
                      .height(40)
                      .padding({ left: 12, right: 12 })
                      .onClick(() => { this.openCommonGroup(g.id); })
                    }
                  }, (g: TGDialog) => String(g.id))
                }
                .height(Math.min(this.commonGroupsDs.totalCount() * 40, 200))
                .scrollBar(BarState.Auto)
              }
            }
          }
          .width('100%')
          .backgroundColor($r('app.color.pc_bg'))
          .borderRadius(10)
          .margin({ top: 12, left: 16, right: 16 })
        }

        // 操作按钮: 发消息 + 通话
        Row({ space: 10 }) {
          // G09: 通话按钮条件收窄 (原仅排除 bot/self 过宽) — isDeleted (inaccessible 判定) +
          // canBeCalled (userFullInfo.can_be_called, tl:2450): 不可呼/已注销用户不显示通话入口
          if (!this.user.isBot && !this.user.isSelf && !this.user.isDeleted && this.canBeCalled) {
            // 图标: 📞 通话 为图标+文案按钮字符串, 保留
            Button(rs('profile_call', '📞 通话'))
              .layoutWeight(1)
              .height(42)
              .backgroundColor($r('app.color.pc_header'))
              .fontSize(15)
              .fontColor($r('app.color.pc_accent'))
              .onClick(() => {
                this.startCallWith(false);
              })
              // R28 FIX-J3: 通话按钮右键弹「语音通话」「视频通话」菜单 (视频通话入口;
              // 对齐 R27-L11d TGChatHeader 通话按钮 bindContextMenu 模式, 左键直呼不受影响;
              // P0 坑 #8: RightClick + LongPress 双绑, 触屏长按同样出菜单)
              .bindContextMenu(this.CallMenu, ResponseType.RightClick)
              .bindContextMenu(this.CallMenu, ResponseType.LongPress)
          }
          Button(rs('send_message', '发消息'))
            .layoutWeight(1)
            .height(42)
            .backgroundColor($r('app.color.pc_accent'))
            .fontSize(15)
            .onClick(() => {
              this.startChat();
            })
        }
        .width('100%')
        .padding({ left: 16, right: 16, top: 16 })

        // 更多操作 (非自己时显示)
        if (!this.user.isSelf) {
          Column() {
            // 加/删联系人 (非机器人)
            if (!this.user.isBot) {
              Row() {
                // 已替换 SYM_PERSON: 👤 添加/移除联系人
                Row() {
                  SymbolGlyph(SYM_PERSON)
                    .fontSize(14)
                    .fontColor([$r('app.color.pc_text_secondary')])
                    .margin({ right: 6 })
                  Text(this.isContact ? rs('profile_remove_contact', '从联系人移除') : rs('add_to_contacts', '添加到联系人'))
                    .fontSize(14)
                    .fontColor($r('app.color.pc_text'))
                    .layoutWeight(1)
                }
              }
              .width('100%')
              .height(44)
              .padding({ left: 16, right: 16 })
              .onClick(() => { this.toggleContact(); })
              Divider().color($r('app.color.pc_divider'))
            }

            // 拉黑/取消拉黑 (非机器人)
            if (!this.user.isBot) {
              Row() {
                // 已替换 SYM_STOP: 🚫 拉黑/取消拉黑
                Row() {
                  SymbolGlyph(SYM_STOP)
                    .fontSize(14)
                    .fontColor([$r('app.color.pc_text_secondary')])
                    .margin({ right: 6 })
                  Text(this.isBlocked ? rs('profile_unblock', '取消拉黑') : rs('profile_block_title', '拉黑用户'))
                    .fontSize(14)
                    .fontColor(this.isBlocked ? $r('app.color.pc_text') : $r('app.color.pc_red'))
                    .layoutWeight(1)
                }
              }
              .width('100%')
              .height(44)
              .padding({ left: 16, right: 16 })
              .onClick(() => { this.toggleBlock(); })
              Divider().color($r('app.color.pc_divider'))
            }

            // 停止机器人 (机器人专属)
            if (this.user.isBot) {
              Row() {
                // 图标: ⏹ 停止机器人 为图标+文案行, 保留
                Text(rs('profile_stop_bot', '⏹ 停止机器人'))
                  .fontSize(14)
                  .fontColor($r('app.color.pc_red'))
                  .layoutWeight(1)
              }
              .width('100%')
              .height(44)
              .padding({ left: 16, right: 16 })
              .onClick(() => { this.toggleBlock(); })
              Divider().color($r('app.color.pc_divider'))
            }

            // 举报
            Row() {
              // 保留: ⚠ 为文本样式单色字符 (U+26A0 无 U+FE0F), 黑白渲染不替换
              Text(rs('profile_report', '⚠ 举报'))
                .fontSize(14)
                .fontColor($r('app.color.pc_red'))
                .layoutWeight(1)
            }
            .width('100%')
            .height(44)
            .padding({ left: 16, right: 16 })
            .onClick(() => { this.reportUser(); })
          }
          .width('100%')
          .backgroundColor($r('app.color.pc_bg'))
          .borderRadius(10)
          .margin({ top: 12, left: 16, right: 16 })
        }
          }
          .width('100%')
          .alignItems(HorizontalAlign.Center)
        }
        .width('100%')
        .layoutWeight(1)
        .scrollBar(BarState.Auto)
      }
      .width(320)
      // Sheet 高由 SheetOptions.height='85%' 承载, 面板内容撑满后内部 Scroll 滚动
      .height('100%')
      .padding({ left: 8, right: 8, bottom: 16 })
      .backgroundColor($r('app.color.pc_header'))
      .borderRadius(14)
      .alignItems(HorizontalAlign.Center)
      .clip(true)

      // 个人二维码浮层 (R52 X26: 内置 QRCode 组件 API 8+, 与 InviteLinkQrOverlay/LoginQrStep 同款 —
      // 用法要点: QRCode(value) 按字符串渲染二维码, 白底保留扫码对比度, 圆角+边框弱化深色模式硬边;
      // 链接较长时自动升级版本, 180vp 尺寸对 t.me 短链/原生 tg:// 均足够)
      if (this.qrOpen) {
        Column()
          .width('100%')
          .height('100%')
          .backgroundColor($r('app.color.pc_overlay'))
          .onClick(() => { this.qrOpen = false; })
        Column() {
          Row() {
            Text(rs('profile_qr_title', '个人二维码'))
              .fontSize(15)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('app.color.pc_text'))
              .layoutWeight(1)
            Text('✕')
              .fontSize(13)
              .fontColor($r('app.color.pc_text_hint'))
              .width(22)
              .height(22)
              .textAlign(TextAlign.Center)
              .borderRadius(11)
              .backgroundColor($r('app.color.pc_hover'))
              .onClick(() => { this.qrOpen = false; })
          }
          .width('100%')
          QRCode(this.profileLink())
            .width(180)
            .height(180)
            .color(Color.Black)
            .backgroundColor(Color.White)
            .borderRadius(8)
            .border({ width: 1, color: $r('app.color.pc_divider') })
            .margin({ top: 14 })
          Text(this.profileLink())
            .fontSize(11)
            .fontColor($r('app.color.pc_text_hint'))
            .maxLines(2)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .margin({ top: 10 })
          Text(rs('copy_link', '复制链接'))
            .fontSize(12)
            .fontColor($r('app.color.pc_accent'))
            .padding({ left: 16, right: 16, top: 6, bottom: 6 })
            .borderRadius(8)
            .backgroundColor($r('app.color.pc_hover'))
            .margin({ top: 12 })
            .onClick(() => { this.copyText(this.profileLink(), rs('profile_qr_entry', '二维码')); })
        }
        .width(280)
        .padding(20)
        .borderRadius(12)
        .backgroundColor($r('app.color.pc_header'))
      }

      // 备注编辑弹窗 (FIX-21a: 覆盖于资料面板之上; TextArea 输入 + 长度计数 + 清除/保存)
      if (this.noteEditOpen) {
        Column()
          .width('100%')
          .height('100%')
          .backgroundColor($r('app.color.pc_overlay'))
          .onClick(() => { this.noteEditOpen = false; })
        Column() {
          Text(rs('profile_edit_note', '编辑备注'))
            .fontSize(16)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.pc_text'))
          TextArea({ text: this.noteDraft, placeholder: rs('profile_note_hint', '输入备注…') })
            .fontSize(14)
            .height(90)
            .maxLength(this.noteLimit)
            .borderRadius(8)
            .backgroundColor($r('app.color.pc_bg'))
            .margin({ top: 12 })
            .onChange((v: string) => { this.noteDraft = v; })
          Row() {
            Text(this.noteDraft.length + '/' + this.noteLimit)
              .fontSize(12)
              .fontColor(this.noteDraft.length > this.noteLimit ? $r('app.color.pc_red') : $r('app.color.pc_text_hint'))
            Blank()
            if (this.profileNote.length > 0) {
              Text(rs('clear_btn', '清除'))
                .fontSize(14)
                .fontColor($r('app.color.pc_red'))
                .onClick(() => {
                  this.noteDraft = '';
                  this.saveNote();
                })
                .margin({ right: 16 })
            }
            Text(rs('cancel', '取消'))
              .fontSize(14)
              .fontColor($r('app.color.pc_text_secondary'))
              .onClick(() => { this.noteEditOpen = false; })
              .margin({ right: 16 })
            Text(rs('contact_save', '保存'))
              .fontSize(14)
              .fontColor(this.noteSaving ? $r('app.color.pc_text_hint') : $r('app.color.pc_accent'))
              .onClick(() => { this.saveNote(); })
          }
          .width('100%')
          .margin({ top: 12 })
        }
        .width(300)
        .padding(16)
        .backgroundColor($r('app.color.pc_header'))
        .borderRadius(14)
      }
    }
    .width('100%')
    .height('100%')
  }
}

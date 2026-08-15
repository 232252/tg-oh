import { TGDialog, MessageType, ChatType, rs, FileDropHelper } from '@tgoh/core';
// R54 F11: 消息拖拽载荷解析 (ApplicationDefinedRecord; onDrop 分诊消息转发)
import { MessageDragData, MessageDragPayload } from '@tgoh/core';
import { Dialogs } from '@tgoh/core';
import { StoriesStore } from '@tgoh/core';
import { unifiedDataChannel } from '@kit.ArkData'; // R54 F12: 会话行拖拽载荷 (PlainText UDMF 记录)
import { formatDialogTime, formatCount } from '@tgoh/utils';
import { SYM_BELL_SLASH, SYM_PIN, SYM_LOCK, SYM_FOLDER } from '@tgoh/uicomponents';
import { ThemeManager, ThemeMetrics } from '@tgoh/uicomponents';
import { TGAvatar } from '@tgoh/uicomponents';
import { TGVAvatar } from '@tgoh/uicomponents';
import { TGBadge } from '@tgoh/uicomponents';
import { TGDialogMenu } from './TGDialogMenu';
import { TGSwipeActionIndicator } from './TGSwipeActionIndicator';
import { TGDialogMediaIcon } from './TGDialogMediaIcon';

/** 会话操作类型 (与旧 DialogRow 对齐; 'block'/'leave' 为 B2-14 右键菜单新增) */
export type TGDialogAction = 'pin' | 'unpin' | 'mute' | 'unmute' | 'muteoptions' | 'read' | 'unread' | 'archive' | 'unarchive' | 'delete' | 'clearhistory' | 'folder' | 'selectmode' | 'copytitle' | 'addcontact' | 'block' | 'leave';

/** 会话行故事环渐变 (与 DialogsScreen.STORIES_GRADIENT 同源: tdesktop/Android StoryGradient 蓝→青→粉→紫, 45° 斜向) */
const STORY_RING_GRADIENT: string[] = ['#6AB5FF', '#19B5FF', '#DE6FA1', '#B26AF2'];

/**
 * 会话行 (UI v2: @ComponentV2 + @ReusableV2)
 * - 布局: 头像 | 标题+时间 / 预览+徽标
 * - 右键菜单 (TGDialogMenu 文件级 @Builder 薄转发) + 水平滑动手势 (右滑置顶/左滑已读)
 * - V2 复用: @Local 不随复用自动重置, aboutToReuse 必须显式清零 (hovered/dropHover/pressed/
 *   swipeOffset, 坑#28; 参照 MessageRow:105-140 标杆注释)
 */
@ComponentV2
@ReusableV2
export struct TGDialogRow {
  @Param @Require dialog: TGDialog = TGDialogRow.blank();
  @Param isSelected: boolean = false;
  /** 是否在归档视图中渲染 (菜单显示"取消归档") */
  @Param inArchive: boolean = false;
  /** 会话多选模式 (右键菜单进入; 点击切换勾选, 不再打开会话) */
  @Param selectMode: boolean = false;
  /** 当前会话是否被勾选 (多选模式) */
  @Param checked: boolean = false;
  /** 会话静音态 (未读角标灰色变体) */
  @Param isMuted: boolean = false;
  /** 视频头像本地路径 (私聊 hasVideoAvatar 时由 DialogsScreen 懒加载; 空=静态) */
  @Param videoUri: string = '';
  @Event onSelect: () => void = () => {};
  @Event onAction: (action: TGDialogAction, chatId: number) => void = () => {};
  /** 多选模式勾选切换 (selectMode 下点击触发) */
  @Event onToggleSelect: (id: number) => void = () => {};
  /** 头像故事环点击 → 打开该会话故事查看器 (仅未读故事时渲染/触发; 由父级消费) */
  @Event onStoryTap: (chatId: number) => void = () => {};
  /** R54 F12: 文件拖放到本行 → 直接发送到该会话 (UDMF 解析+发送在 FileDropHelper,
   *  本行只做命中判定与上抛 — 内部会话行拖拽载荷 (CHAT_DRAG_TAG) 已在此过滤不回调) */
  @Event onRowDrop: (event: DragEvent) => void = () => {};
  /** R54 F11: 消息拖拽到本行 → 转发到该会话 (MessageDragData 载荷解析在行内 onDrop 分诊,
   *  目标会话 id 由父级渲染行闭包捕获, 同 onSelect H3 模式; 转发执行在 DialogsScreen) */
  @Event onMessageDrop: (payload: MessageDragPayload) => void = () => {};

  @Local hovered: boolean = false;
  /** R54 F12: 文件拖入行范围高亮 (会话行拖拽经过不高亮 — 载荷前缀判定, 见 onDragEnter) */
  @Local dropHover: boolean = false;
  /** 滑动手势偏移量 (右滑置顶/左滑已读) */
  @Local swipeOffset: number = 0;
  /** 行按压反馈 (PCIconButton 同款 pressed+onTouch+scale, 全树无 ripple 先例) */
  @Local pressed: boolean = false;
  /** 滑动回弹屏蔽截止时间戳 (onActionEnd 位移超 8vp 时记 now+180; onClick 校验, 防回弹期误开会话) */
  private bounceUntil: number = 0;
  /** 头像/故事环点击消费标记 (普通字段, 同 bounceUntil 不随 V2 复用自动重置, aboutToReuse 清零):
   *  头像/环 onClick 先触发再冒泡到行 onClick — ClickEvent 无 stopPropagation (API 26 d.ts, 项目惯例),
   *  置位后行 onClick 见标记跳过并复位, 防冒泡双触发 (同 CallLogPanel 行内标志拦截先例) */
  private avatarTapPending: boolean = false;
  /**
   * 行级未读故事数 (StoriesStore 订阅驱动, R34 FIX-S4):
   * >0 → 头像渐变故事环 + 点击打开查看器; 全已读/无故事 → 不渲染环。
   * 行必须自订阅而非父组件透传: LazyForEach 行按 key (id+sig) 复用, 故事状态变化不换 key,
   * 父 @Local 重渲染不会重跑行渲染 (LazyForEach 文档: key 不变的子组件不刷新), 行内自持才能
   * 随 StoriesStore.onChanged 扇出 (updateStory/updateChatActiveStories/openStory 已读上报均驱动) 实时消失。
   */
  @Local storyUnread: number = 0;

  /** 视频头像重建令牌 (普通字段, 不随 V2 复用自动重置): 行复用自增并作 TGVAvatar 的 key 强制重建 —
   *  V1 子组件在 V2 父树复用不触发其 aboutToReuse, 旧实例播放/闩锁无法复位 */
  private avatarReuseTick: number = 0;

  /** 行级故事刷新回调 (StoriesStore.onChanged; 250ms 节流扇出, 单次回调内一次 Map 查 + 计数) */
  private storyCb: () => void = () => {
    this.storyUnread = StoriesStore.getInstance().unreadCount(this.dialog.id);
  };

  /** 故事环状态重算 + 幂等订阅 (挂载/复用两路共用; Set 去重, 重复注册无副作用) */
  private refreshStory(): void {
    this.storyUnread = StoriesStore.getInstance().unreadCount(this.dialog.id);
    StoriesStore.getInstance().onChanged(this.storyCb);
  }

  aboutToAppear(): void {
    this.refreshStory();
  }

  aboutToDisappear(): void {
    // 退订故事监听 — 仅组件真正销毁时触发 (@ReusableV2 官方生命周期: 滑出视口只回收进池
    // 调 aboutToRecycle, 不销毁不退订; 池中冻结期回调不改 UI 无副作用, 复用重挂由 aboutToReuse 幂等重订)
    StoriesStore.getInstance().removeListener(this.storyCb);
  }

  /** @ReusableV2 复用钩子: 自增令牌 → TGVAvatar key 变化 → 重建 (旧实例 aboutToDisappear
   *  暂停播放, 新实例按当前参数清闩锁, 懒加载 videoUri 回填生效);
   *  普通字段不随 V2 复用自动重置 (官方: 无装饰器字段视作常量): bounceUntil 不清零会让旧行
   *  滑动的回弹屏蔽窗残留到新行, 复用瞬间点击被误吞 (约 180ms 窗口, 表现为部分会话行点不响应);
   *  avatarTapPending 不清零会让旧行最后一次头像点击的消费标记吞掉新行第一次行点击;
   *  @Local 亦不随复用自动重置 (坑#28): hovered/dropHover/pressed/swipeOffset 残留会让复用行
   *  悬停/拖放高亮与滑动位移串到新行 → 必须显式清零 (参照 MessageRow:105-140 标杆注释);
   *  storyUnread 保留旧值 → 此处按新行会话重算覆盖 (含幂等重订订阅) */
  aboutToReuse(): void {
    this.avatarReuseTick++;
    this.bounceUntil = 0;
    this.avatarTapPending = false;
    // 坑#28: @Local 复用残留清零 (悬停/拖放高亮/按压/滑位移), 防复用行「歪着」/高亮残留到新行
    this.hovered = false;
    this.dropHover = false;
    this.pressed = false;
    this.swipeOffset = 0;
    this.refreshStory();
  }

  /** 头像点击 (TGAvatar/TGVAvatar onTap 上抛; 分支与行 onClick 对齐含 bounce/多选守卫):
   *  未读故事 → 打开故事查看器; 无故事 → 回退行语义 (多选勾选 / 打开会话 — 修复头像区域点击无响应的历史盲区)。
   *  点击消费置 avatarTapPending: 头像 onClick 先触发再冒泡到行 onClick, 行见标记跳过 —
   *  防止「打开故事同时开会话」/「多选勾选两次相消」/「openChat 重复」双触发 */
  private avatarTap(): void {
    if (Date.now() < this.bounceUntil) return;
    this.avatarTapPending = true;
    if (this.selectMode) {
      this.onToggleSelect(this.dialog.id);
      return;
    }
    if (this.storyUnread > 0) {
      this.onStoryTap(this.dialog.id);
      return;
    }
    this.onSelect();
  }

  static blank(): TGDialog {
    const d = new TGDialog();
    d.lastMessageIsRead = false;
    return d;
  }

  /** 会话预览文本: typing > 草稿 > 最后消息 (出站消息加 "我: " 前缀) */
  private preview(): string {
    if (this.dialog.typingUsers.length > 0) {
      // R49 F90: 渲染时取词 (每次 build 查资源) — 语言切换后随重渲染取新词 (R48 B20-2)
      return rs('chatheader_typing', '正在输入…');
    }
    if (this.dialog.isDraft && this.dialog.draft.length > 0) return rs('draft_prefix', '草稿') + ': ' + this.dialog.draft;
    const m = this.dialog.lastMessage;
    return this.dialog.lastMessageIsOutgoing ? rs('me_prefix', '我: ') + m : m;
  }

  private isPrivateChat(): boolean {
    return !this.dialog.isGroup && !this.dialog.isChannel;
  }

  private peerOnline(): boolean {
    const u = this.dialog.__tdUser;
    if (u === undefined || u === null) return false;
    return u.isOnline;
  }

  /** hover 背景加深色 (PC_31: 在 surfaceHover token 基础上加深一档, 保证悬停反馈在浅/深列表底上均明显) */
  private hoverBg(): ResourceColor {
    return ThemeManager.instance.isDark ? '#232830' : '#DEE2E6';
  }

  /** 受限会话原因 (chat/user restriction_reason, 空=未受限) */
  private restrictionReason(): string {
    const u = this.dialog.__tdUser;
    if (u !== undefined && u !== null && u.restrictionReason.length > 0) return u.restrictionReason;
    const c = this.dialog.__tdChat;
    if (c !== undefined && c !== null && c.restrictionReason.length > 0) return c.restrictionReason;
    return '';
  }

  /** R54 F12: 会话行拖拽跟随缩略图 (拖到文件夹 chips 时显示; 简化: 圆角卡 + 文件夹
   *  图标 + 标题, 不携带头像/未读 — 与 tdesktop 会话行拖拽跟随缩略同语义);
   *  onDragStart 返回 CustomBuilder (官方: builder 须经闭包包一层保证 this 绑定,
   *  ts-universal-events-drag-drop.md DragItemInfo.builder 说明);
   *  命名避开内置属性 dragPreview (universal attribute, 与 @Builder 同名编译冲突) */
  @Builder
  chatDragPreview() {
    Row() {
      SymbolGlyph(SYM_FOLDER)
        .fontSize(16)
        .fontColor([ThemeManager.instance.colors.primary])
        .margin({ right: 8 })
      Text(this.dialog.title)
        .fontSize(ThemeMetrics.FONT_14)
        .fontWeight(FontWeight.Medium)
        .fontColor(ThemeManager.instance.colors.textPrimary)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .layoutWeight(1)
    }
    .width(240)
    .height(48)
    .padding({ left: 14, right: 14 })
    .backgroundColor(ThemeManager.instance.colors.surface)
    .borderRadius(10)
    .shadow({ radius: 12, color: $r('app.color.pc_shadow'), offsetY: 4 })
  }

  /** 右键菜单 (薄转发: 文件级 @Builder TGDialogMenu 单对象按引用传参,
   *  弹出时读到 dialog 最新状态; 菜单内禁止改参数属性, 动作全部经 onAction 上抛) */
  @Builder
  DialogMenu() {
    TGDialogMenu({
      dialog: this.dialog,
      selectMode: this.selectMode,
      inArchive: this.inArchive,
      ui: this.getUIContext(),
      // 菜单回调动作字符串收窄为 TGDialogAction 后走统一事件分发
      onAction: (a: string, id: number) => { this.onAction(a as TGDialogAction, id); },
    })
  }

  build() {
    Stack() {
      // 左右滑背景指示条 (纯展示; 淡入淡出动画在指示器内部)
      TGSwipeActionIndicator({
        isPinned: this.dialog.isPinned,
        unreadCount: this.dialog.unreadCount,
        swipeOffset: this.swipeOffset,
      })
      // 纯展示层: 自身不参与命中测试, 防指示条滑出时拦截行点击/滑动 (指示条渲染在行内容下层, 但兄弟节点默认也接收触摸)
      .hitTestBehavior(HitTestMode.None)

      Row() {
        // 多选模式勾选框 (左侧)
        if (this.selectMode) {
          Text(this.checked ? '✓' : '')
            .fontSize(14)
            .fontColor(Color.White)
            .width(22)
            .height(22)
            .textAlign(TextAlign.Center)
            .backgroundColor(this.checked ? ThemeManager.instance.colors.primary : Color.Transparent)
            .border({ width: 2, color: this.checked ? ThemeManager.instance.colors.primary : ThemeManager.instance.colors.textTertiary })
            .borderRadius(11)
            .margin({ right: 8 })
        }
        // 头像 (+ 私聊在线绿点 + 未读故事渐变环)
        // 环 54 = 头像 48 + 2×3vp 间隙, 居中溢出 Stack 48 边界 (Stack 不裁剪, 布局槽位与无环行
        // 完全一致 — 标题列/徽标位置零位移); 未读故事才渲染, 全已读即消失 (tdesktop 会话列表语义)
        Stack() {
          if (this.storyUnread > 0) {
            // 与顶部 Stories 横条同款 Telegram 渐变四色环 (DialogsScreen.STORIES_GRADIENT 同源);
            // linearGradient 渲染不受 R33-W3 Circle().fill @since 26 限制
            Circle()
              .width(54)
              .height(54)
              .linearGradient({
                angle: 45,
                colors: [[STORY_RING_GRADIENT[0], 0.0],
                  [STORY_RING_GRADIENT[1], 0.34],
                  [STORY_RING_GRADIENT[2], 0.67],
                  [STORY_RING_GRADIENT[3], 1.0]]
              })
              // 环缘点击同开查看器 (环区 3vp 缘在头像外, 不挂 onClick 会落回行点击打开会话;
              // 挂上后 avatarTap 置消费标记, 冒泡到行 onClick 被拦, 不会重复开会话)
              .onClick(() => { this.avatarTap(); })
          }
          // 视频头像 (私聊且 videoUri 就绪时用 TGVAvatar; 其余保留 TGAvatar 静态)
          if (this.videoUri.length > 0) {
            TGVAvatar({
              name: this.dialog.title,
              uri: this.dialog.photoUrl,
              videoUri: this.videoUri,
              seed: this.dialog.id,
              avatarSize: 48,
              showOnline: this.isPrivateChat() && this.peerOnline(),
              onTap: () => { this.avatarTap(); },
            })
            // 行复用 (aboutToReuse) 自增令牌作 key: 强制重建视频头像 (V1 子组件在 V2 父树复用不触发 aboutToReuse)
            .key('vg-avatar-' + this.avatarReuseTick)
          } else {
            TGAvatar({
              name: this.dialog.title,
              uri: this.dialog.photoUrl,
              // F18 16.4 图片解码 LRU: TDLib 文件 id 作缓存键 (AvatarLoader 解析后回填,
              // 未就绪=0 保持路径解码, 下载完成 photoUrl 更新时随 uri 变化重新查缓存)
              fileId: this.dialog.__tdPhotoFileId ?? 0,
              seed: this.dialog.id,
              avatarSize: 48,
              showOnline: this.isPrivateChat() && this.peerOnline(),
              onTap: () => { this.avatarTap(); },
            })
          }
        }
        .width(48)
        .height(48)

        // 文本区
        Column() {
          Row() {
            // 密聊锁形标识 (tdesktop lng_dialogs_lock 语义: 锁在标题前; 判定链
            // chatTypeSecret → ChatType.Secret, 见 mapper/Chat.ets:83 + TGDialogMenu.ets:50)
            if (this.dialog.chatType === ChatType.Secret) {
              SymbolGlyph(SYM_LOCK)
                .fontSize(11)
                .fontColor([$r('app.color.pc_text_hint')])
                .margin({ right: 4 })
                // R49 F82: 密聊锁读屏标注 (R48 B08-04; 同 R46 A4 徽标链范式)
                .accessibilityText(rs('secret_chat', '密聊会话'))
            }
            Text(this.dialog.title)
              .fontSize(ThemeMetrics.FONT_14)
              .fontWeight(FontWeight.Medium)
              .fontColor(this.isSelected ? ThemeManager.instance.colors.primary : ThemeManager.instance.colors.textPrimary)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .layoutWeight(1)
            // 已验证徽标 (tdesktop 蓝色 ✓; isVerified 字段此前未渲染; R46 A4: 补读屏标注)
            if (this.dialog.isVerified) {
              Text('✓')
                .fontSize(12)
                .fontWeight(FontWeight.Bold)
                .fontColor(ThemeManager.instance.colors.primary)
                .margin({ left: 4 })
                .accessibilityText(rs('verified', '已认证'))
            }
            // 受限会话提示 (tdesktop 标题旁红色 ⚠; chat/user restriction_reason; R46 A4: 补读屏标注)
            if (this.restrictionReason().length > 0) {
              Text('⚠')
                .fontSize(11)
                .fontColor(ThemeManager.instance.colors.danger)
                .margin({ left: 4 })
                .accessibilityText(rs('restricted', '受限'))
            }
            // 标记未读蓝点 (tdesktop unread mark 语义: 会话被 toggleChatIsMarkedAsUnread 标记后
            // 标题旁小圆点; 数据面已闭环: Chat.ets:173 映射 is_marked_as_unread → Dialogs
            // 消费 updateChatIsMarkedAsUnread → DialogsDataSource sig 'u' 驱动行重建刷新;
            // R46 A4: 补读屏标注, 修复 markAsUnread 状态读屏不可见 (R45 C4 登记))
            if (this.dialog.markAsUnread) {
              // R33-W3 同款规避: Circle 专属 fill 重载 @since 26.0.0 (SDK 26 circle.d.ts 核实),
              // compatibleSdkVersion=22 设备不渲染 → 等轴 Ellipse 兼容 (ShapeAttribute.fill since 7, 渲染等价; 同 DialogsScreen:919)
              Ellipse()
                .width(8)
                .height(8)
                .fill(ThemeManager.instance.colors.primary)
                .margin({ left: 4 })
                .accessibilityText(rs('marked_unread', '已标记未读'))
            }
            if (this.dialog.isMuted) {
              // 🔕 静音图标 (isMuted 由 TDLib mute_for>0 映射; 灰色, 与未读徽标 TGBadge muted 变体共存; R46 A4: 补读屏标注)
              SymbolGlyph(SYM_BELL_SLASH)
                .fontSize(11)
                .fontColor([$r('app.color.pc_text_hint')])
                .margin({ left: 4 })
                .accessibilityText(rs('muted', '已静音'))
            }
            if (this.dialog.isPinned) {
              // 📌 置顶图标 (R46 A4: 补读屏标注)
              SymbolGlyph(SYM_PIN)
                .fontSize(11)
                // 尾随图标间距统一 4 (与 verified/受限/未读点/静音同值, 原 2 偏紧)
                .margin({ left: 4 })
                .accessibilityText(rs('pinned', '已置顶'))
            }
            Text(formatDialogTime(this.dialog.lastMessageDate))
              .fontSize(ThemeMetrics.FONT_12)
              .fontColor(this.isSelected ? ThemeManager.instance.colors.textSecondary : ThemeManager.instance.colors.textTertiary)
              .margin({ left: 6 })
          }
          .width('100%')

          Row() {
            if (this.dialog.lastMessageIsOutgoing && this.dialog.lastMessage.length > 0) {
              Text(this.dialog.lastMessageIsRead ? '✓✓' : '✓')
                .fontSize(ThemeMetrics.FONT_12)
                .fontColor(ThemeManager.instance.colors.textTertiary)
                .margin({ right: 3 })
            }
            // 媒体类型图标 (对照 tdesktop: 图片/视频/语音/文件等有类型图标)
            // 有对应矢量符号优先 SymbolGlyph, 无符号回退 emoji
            if (this.dialog.lastMessageMediaType !== MessageType.Text) {
              TGDialogMediaIcon({ mediaType: this.dialog.lastMessageMediaType })
            }
            Text(this.preview())
              .fontSize(ThemeMetrics.FONT_13)
              .fontColor(ThemeManager.instance.colors.textSecondary)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .layoutWeight(1)
            if (this.dialog.unreadMentionsCount > 0) {
              Text('@' + formatCount(this.dialog.unreadMentionsCount))
                .fontSize(11)
                .fontColor(Color.White)
                .backgroundColor(ThemeManager.instance.colors.online)
                .borderRadius(10)
                .padding({ left: 6, right: 6, top: 1, bottom: 1 })
                .margin({ left: 6 })
            }
            if (this.dialog.unreadReactionsCount > 0) {
              Text('❤' + formatCount(this.dialog.unreadReactionsCount))
                .fontSize(11)
                .fontColor(Color.White)
                .backgroundColor(ThemeManager.instance.colors.reactionBg)
                .borderRadius(10)
                .padding({ left: 6, right: 6, top: 1, bottom: 1 })
                .margin({ left: 6 })
            }
            // R24 16-7 未读投票闭环: 会话徽标 (updateChatUnreadPollVoteCount 事件态
            // 存 Dialogs.unreadPollVotesById, 打开会话/标记已读本地清零; 与未读反应同视觉族)
            if (Dialogs.getInstance().getUnreadPollVotes(this.dialog.id) > 0) {
              Text('📊' + formatCount(Dialogs.getInstance().getUnreadPollVotes(this.dialog.id)))
                .fontSize(11)
                .fontColor(Color.White)
                .backgroundColor(ThemeManager.instance.colors.reactionBg)
                .borderRadius(10)
                .padding({ left: 6, right: 6, top: 1, bottom: 1 })
                .margin({ left: 6 })
            }
            if (this.dialog.unreadCount > 0) {
              TGBadge({ count: this.dialog.unreadCount, dot: false, muted: this.isMuted })
                .margin({ left: 6 })
            }
          }
          .width('100%')
          .margin({ top: 3 })
        }
        .layoutWeight(1)
        .margin({ left: 10 })
        .alignItems(HorizontalAlign.Start)
      }
      .width('100%')
      .height(66)
      .padding({ left: 10, right: 12 })
      .alignItems(VerticalAlign.Center)
      // R54 F12: 拖放高亮 (文件拖入行范围) 与选中/悬停同视觉族 (primarySoft)
      .backgroundColor(this.isSelected || this.dropHover ? ThemeManager.instance.colors.primarySoft : (this.hovered ? this.hoverBg() : Color.Transparent))
      .onHover((h: boolean) => {
        this.hovered = h;
      })
      // 行按压反馈 (pressed+onTouch+scale, PCIconButton 同款; 不参与手势/不占布局)
      // 注意: 整行不再挂 .animation — swipeOffset 由手势每帧驱动必须跟手,
      //   隐式动画会让行偏移滞后 120ms 发飘; 回弹由 onActionEnd 的 animateTo 显式处理
      // onTouch (官方语义): 高频回调 (每帧/每次触摸事件), 回调内仅写布尔状态/轻量计算 —
      // 不挂业务逻辑与资源读取, 防滚动跟手性劣化
      .onTouch((e: TouchEvent) => {
        this.pressed = e.type === TouchType.Down;
      })
      .scale(this.pressed ? { x: 0.98, y: 0.98 } : { x: 1, y: 1 })
      .onClick(() => {
        // 头像/故事环点击已在 avatarTap 消费并置标记, 冒泡到此跳过并复位 (ClickEvent
        // 无 stopPropagation, 同 CallLogPanel 行内标志拦截先例) — 防双触发
        if (this.avatarTapPending) {
          this.avatarTapPending = false;
          return;
        }
        // 回弹动画期(180ms)行未归位时屏蔽点击, 防滑动回弹误开会话
        // (animateTo 闭包内 swipeOffset 立即归 0, 无法以 offset≠0 判定窗口, 改用时间戳)
        if (Date.now() < this.bounceUntil) return;
        // 多选模式点击切换勾选; 普通模式打开会话
        // H3 修复: onSelect 无参 — 目标会话 id 由父级渲染行时闭包捕获 (快照),
        // 不再读 this.dialog.id (@ReusableV2 复用/列表重排时可能为旧行数据,
        // 导致"点第2个会话打开第1个会话"、中栏显示上一个会话消息)
        if (this.selectMode) {
          this.onToggleSelect(this.dialog.id);
        } else {
          this.onSelect();
        }
      })
      // bindContextMenu (API 8+, 官方语义): 绑定右键菜单; builder 于菜单显示时构建 → 弹出即读最新状态;
      // 契约 REFACTOR §3 #8: RightClick + LongPress 双绑 — 只绑 RightClick 时触屏长按不出菜单
      // (手机/2in1 长按是菜单主入口; 同 SearchHistoryList/GifGrid/StickerGrid 双绑先例)
      .bindContextMenu(this.DialogMenu, ResponseType.RightClick)
      .bindContextMenu(this.DialogMenu, ResponseType.LongPress)
      .gesture(
        // 多选模式禁用滑动快捷操作 (避免误触)
        // SDK 26 gesture() 参数不接受 undefined、手势对象无 .enabled(), 用
        // PanDirection.None (永不匹配任何方向) 实现真禁用; 普通模式注册横向滑动
        this.selectMode
          ? PanGesture({ direction: PanDirection.None, distance: 1000 })
          : PanGesture({ direction: PanDirection.Horizontal, distance: 48 })
            .onActionUpdate((e: GestureEvent) => {
              this.swipeOffset = Math.max(-80, Math.min(80, e.offsetX));
            })
            .onActionEnd((e: GestureEvent) => {
              if (this.swipeOffset > 50) {
                this.onAction(this.dialog.isPinned ? 'unpin' : 'pin', this.dialog.id);
              } else if (this.swipeOffset < -50) {
                // 已读判定兼容 markAsUnread: 标记未读的会话 (unreadCount=0) 也可左滑改回已读
                this.onAction(this.dialog.unreadCount > 0 || this.dialog.markAsUnread ? 'read' : 'unread', this.dialog.id);
              }
              // 回弹: 先记屏蔽窗口 (与动画时长 180ms 对齐), 再 animateTo 平滑归位 (写法参照 DialogsScreen 归档条动画)
              // F3 修复: 仅当滑动位移超过 8vp 才置 bounceUntil — 轻滑(结束时位移≈0)后立即点击不再被屏蔽窗误吞
              if (Math.abs(this.swipeOffset) > 8) {
                this.bounceUntil = Date.now() + 180;
              }
              this.getUIContext().animateTo({ duration: 180, curve: Curve.EaseOut }, () => {
                this.swipeOffset = 0;
              });
            })
            .onActionCancel(() => {
              // 手势被父级 List 滚动抢占中断时复位, 防止行卡在偏移位
              this.swipeOffset = 0;
            })
      )
      .offset({ x: this.swipeOffset })
    }
    // R54 F12 拖拽 B: 会话行 = 拖拽源 (→文件夹 chips 移入文件夹) + 文件拖放目标 (→直接发送)。
    // 拖拽源: onDragStart 经 event.setData 发布 UDMF PlainText 载荷 (CHAT_DRAG_TAG + chatId,
    // 官方范式: 先建 PlainText 记录 setData 再返回预览 builder, ts-universal-events-drag-drop.md
    // 示例3); 同窗拖拽目标 (文件夹 chips) getData 同步可读, 跨窗拖出不产生泄露。
    // 拖放目标: 仅文件/外部文本可落 (内部会话行拖拽载荷经 chatIdFromDrag 判定后忽略 — 行
    // 不是会话拖拽目标); onDragEnter/Leave 高亮开关 (官方: 仅挂 onDrop 的组件才收到 enter)。
    // 降级/权衡 (状态文件 status-F12.md): onDragStart 挂整行后, PC 鼠标拖行 (>1vp) 变为
    // 会话拖拽, 原鼠标滑动置顶/已读手势 (PanGesture 48vp 阈值) 让位 — 触屏长按 500ms 阈值
    // 不变, 手机滑动手势不受影响; PC 置顶/已读仍可经右键菜单/触屏滑动完成 (tdesktop PC 同源)。
    .onDragStart((event: DragEvent) => {
      const rec = new unifiedDataChannel.PlainText();
      rec.textContent = FileDropHelper.CHAT_DRAG_TAG + this.dialog.id;
      event.setData(new unifiedDataChannel.UnifiedData(rec));
      return (): void => { this.chatDragPreview(); };
    })
    .onDragEnter((event: DragEvent) => {
      if (FileDropHelper.chatIdFromDrag(event) !== 0) return;
      this.dropHover = true;
    })
    .onDragLeave(() => {
      this.dropHover = false;
    })
    .onDrop((event: DragEvent) => {
      this.dropHover = false;
      // R54 F11 分诊: 消息拖拽载荷优先 (ApplicationDefinedRecord, getData 无数据抛
      // 190001/190002 — try/catch 防御同 chatIdFromDrag 范式) → 转发上抛, 不落文件链路
      let msgPayload: MessageDragPayload | null = null;
      try {
        msgPayload = MessageDragData.parse(event.getData());
      } catch (e) {
        msgPayload = null;
      }
      if (msgPayload !== null) {
        this.onMessageDrop(msgPayload);
        return;
      }
      if (FileDropHelper.chatIdFromDrag(event) !== 0) return;
      this.onRowDrop(event);
    })
    .width('100%')
    .height(66)
    .clip(true)
  }
}

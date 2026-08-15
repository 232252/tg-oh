// R65-G4: 自 HistoryPanel.ets 拆出 (纯移动; 原注释随迁)
// 职责: 消息区顶部横幅组 — 论坛话题条/会话操作条/定时消息条/置顶横幅/密聊建立状态条
// (原 renderMessageStack 内联块; y 纵向累加口径与宿主 bannerOffset 同源, 防横幅覆盖首条消息)。
import { ForumTopicInfo, TGChatActionBar, rs } from '@tgoh/core';
import { TGTopicBar } from '../../ui/panels/TGTopicBar';
import { TGScheduledBanner } from '../../ui/panels/TGScheduledBanner';
import { TGPinnedBar } from '../../ui/panels/TGPinnedBar';
import { ChatActionBar } from '../../ui/panels/ChatActionBar';

/** 置顶消息条目 (多条置顶 bar 横向滚动) */
export interface PinnedItem {
  msgId: number;
  text: string;   // 预览文本 (含媒体类型前缀)
}

/**
 * 消息区顶部横幅组 (R65-G4: 自 HistoryPanel.renderMessageStack 拆出, 行为零变化)
 *
 * props: 全部宿主状态快照下行; 交互经回调上抛 (切话题/子区长按管理/定时查看关闭/置顶
 * 翻页跳转关闭)。y 偏移口径与宿主 bannerOffset() 一致 — 话题条 36 / 操作条 30 / 定时条 30 /
 * 置顶条 30, 按"实际可见项"纵向累加, 防同原点互叠盖死。
 */
@ComponentV2
export struct ChatBanners {
  /** 论坛话题/收藏夹子区切换条数据 (topics 空=非话题会话, 条隐藏) */
  @Param topics: ForumTopicInfo[] = [];
  /** 当前选中话题/子区 id */
  @Param activeTopicId: number = 0;
  /** 收藏夹模式 (子区条; 由 History.isSavedChatMode 判定) */
  @Param isSavedChat: boolean = false;
  /** 会话操作条 (chat.action_bar; undefined=无; InviteMembers/JoinRequest 不渲染) */
  @Param actionBar: TGChatActionBar | undefined = undefined;
  /** 会话是否有定时消息 (入口条显示) */
  @Param hasScheduled: boolean = false;
  /** 置顶消息横幅 (多条横向滚动) */
  @Param pinnedItems: PinnedItem[] = [];
  /** 当前展示的置顶索引 */
  @Param pinnedIdx: number = 0;
  /** 密聊建立状态 ('pending'|'closed' 显示顶部状态条; 'ready'/'' 隐藏) */
  @Param secretChatState: string = '';
  /** 话题/子区切换 (宿主 History.setCurrentSavedTopic/setCurrentTopic) */
  @Param onSelectTopic: (id: number) => void = () => {};
  /** 子区长按管理菜单 (宿主 showSavedTopicMenu; 论坛话题长按无菜单) */
  @Param onTopicLongPress: (id: number) => void = () => {};
  /** 定时消息入口条查看 (宿主 overlayPage='scheduled') */
  @Param onScheduledView: () => void = () => {};
  /** 定时消息入口条关闭 (宿主 hasScheduled=false) */
  @Param onScheduledClose: () => void = () => {};
  /** 置顶横幅上一项 */
  @Param onPinnedPrev: () => void = () => {};
  /** 置顶横幅下一项 */
  @Param onPinnedNext: () => void = () => {};
  /** 置顶项跳转 (宿主 pushReplyReturnAnchor + History.jumpToMessage) */
  @Param onPinnedJump: (msgId: number) => void = () => {};
  /** 置顶横幅关闭 (宿主 pinnedItems=[]) */
  @Param onPinnedClose: () => void = () => {};

  /** R31-21-5: 会话操作条高度 (30vp, 话题条/收藏夹搜索栏下方)。
   *  InviteMembers/JoinRequest 不渲染 (renderMessageStack 守卫, 见 2830-2832 批注) → 不计偏移。
   *  统一口径: bannerOffset / TGScheduledBanner.y / TGPinnedBar.y 三处共用,
   *  防横幅位置与列表留白不一致 (R35-FIX-A9 核验发现: 定时条/置顶条曾无条件 +30,
   *  InviteMembers/JoinRequest + 定时/置顶并存时横幅覆盖列表首行) */
  private actionBarOffset(): number {
    if (this.actionBar !== undefined
      && this.actionBar.type !== 'chatActionBarInviteMembers'
      && this.actionBar.type !== 'chatActionBarJoinRequest') return 30;
    return 0;
  }

  build() {
    Stack() {
      // 论坛话题切换条 (isForum 会话顶部横排 chips, tdesktop 风格; 拆分 → TGTopicBar)
      // 注: 三横幅在 renderMessageList() 之后渲染 — 横幅需覆盖在消息之上, 保持 List → 横幅顺序
      // (背景渐变/壁纸由外层 Stack 承担, List 背景透明; 横幅置于 List 之后即可见)
      // 注: 三横幅内部均 position(0,0), 此处按"实际可见项"纵向累加 y 偏移 (话题条 36 / 定时条 30 /
      // 置顶条 30), 防同原点互叠盖死 (原实现全部 y:0, 置顶条盖住定时/话题条 → 入口不可点)
      if (this.topics.length > 0) {
        TGTopicBar({
          topics: this.topics,
          activeId: this.activeTopicId,
          onSelect: (id: number) => {
            this.onSelectTopic(id);
          },
          onLongPress: (id: number) => {
            this.onTopicLongPress(id);
          }
        })
      }
      // R31-21-5: 会话操作条 (chat.action_bar, 联系人域: 添加到联系人/共享手机号/拉黑/举报;
      // 位于话题条/收藏夹搜索栏下方、定时条上方; ✕/动作完成由 updateChatActionBar 驱动消失。
      // chatActionBarInviteMembers(新群邀请) / chatActionBarJoinRequest(入群申请) 不属
      // 21-5 联系人域范围 → 不渲染 (见 report-R31-fix-k3 §7))
      if (this.actionBar !== undefined
        && this.actionBar.type !== 'chatActionBarInviteMembers'
        && this.actionBar.type !== 'chatActionBarJoinRequest') {
        // chatId 由组件内部取 History 数据源 (见 ChatActionBar.curChatId), 防 props 陈旧
        ChatActionBar({
          bar: this.actionBar
        })
          .position({ x: 0, y: (this.topics.length > 0 ? 36 : 0) + (this.isSavedChat ? 36 : 0) })
      }
      // 定时消息入口条 (updateChatHasScheduledMessages 驱动, 话题条下方; 拆分 → TGScheduledBanner)
      if (this.hasScheduled) {
        TGScheduledBanner({
          onView: () => {
            this.onScheduledView();
          },
          onClose: () => { this.onScheduledClose(); }
        })
          .position({ x: 0, y: (this.topics.length > 0 ? 36 : 0) + (this.isSavedChat ? 36 : 0)
            + this.actionBarOffset() })
      }
      // 置顶消息横幅 (tdesktop: 顶栏下方 📌 点击跳转; 拆分 → TGPinnedBar)
      if (this.pinnedItems.length > 0) {
        TGPinnedBar({
          items: this.pinnedItems,
          index: this.pinnedIdx,
          onPrev: () => {
            this.onPinnedPrev();
          },
          onNext: () => {
            this.onPinnedNext();
          },
          onJump: (msgId: number) => {
            this.onPinnedJump(msgId);
          },
          onClose: () => { this.onPinnedClose(); }
        })
          .position({
            x: 0,
            y: (this.topics.length > 0 ? 36 : 0) + (this.isSavedChat ? 36 : 0)
              + this.actionBarOffset() + (this.hasScheduled ? 30 : 0)
          })
      }
      // F31 (R49): 密聊建立状态条 (updateSecretChat 驱动; pending/closed 显示, ready/'' 隐藏)。
      // 密聊会话无话题条/收藏夹搜索栏/操作条/定时条 (密聊禁定时发送, Composer.ets:3413),
      // 位置 y:0 不与既有横幅冲突; 列表顶部留白计入 bannerOffset
      if (this.secretChatState === 'pending' || this.secretChatState === 'closed') {
        Row() {
          Text(this.secretChatState === 'pending'
            ? rs('secret_state_pending', '正在建立密聊，等待对方确认…')
            : rs('secret_state_closed', '该密聊已关闭，仅能查看历史消息'))
            .fontSize(12)
            .fontColor($r('app.color.pc_text_secondary'))
            .textAlign(TextAlign.Center)
            .width('100%')
        }
        .width('100%')
        .height(30)
        .backgroundColor($r('app.color.pc_header'))
        .border({ width: { bottom: 1 }, color: $r('app.color.pc_divider') })
        .position({ x: 0, y: 0 })
      }
    }
    .width('100%')
    .height('100%')
    // 横幅组仅覆盖可视条区域, 透明命中不拦截消息列表点击 (与 TGChatConnBar 同范式)
    .hitTestBehavior(HitTestMode.Transparent)
  }
}

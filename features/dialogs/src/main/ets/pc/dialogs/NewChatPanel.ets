import { TDLibService, rs, UiStore } from '@tgoh/core';
import { AddContactPanel } from '@tgoh/uicomponents';
import { SYM_BOOKMARK, SYM_GROUP, SYM_LINK, SYM_MESSAGE, SYM_PERSON } from '@tgoh/uicomponents';
import { ChannelCreatePanel } from './ChannelCreatePanel';
import { JoinLinkPanel } from './JoinLinkPanel';
import { GroupCreatePanel, invalidateContactsCache } from './GroupCreatePanel';
import { GroupInfoPanel } from './GroupInfoPanel';

/**
 * 新建聊天面板 (菜单 + 编排 + 收藏夹; 1:1 参照 Android DialogsActivity 浮动菜单)
 * 子流程均为独立面板 (自带遮罩卡片壳):
 * - GroupCreatePanel: 选人+群名 (selectedIds/createdChatId 随其下沉, 创建成功经 onGroupCreated 上抛)
 * - ChannelCreatePanel: 频道表单 (createChannel)
 * - JoinLinkPanel: 通过链接加入 (importChatInviteLink)
 * - GroupInfoPanel: 完善群信息 (头像/简介, createdChatId 由父级转交)
 * H9e: "新建秘密聊天"原为边界项 (v6.0 明确不做) 已从菜单移除; 密聊创建已由 R39 FIX-02
 * 在私聊会话行级菜单落地 ("开始密聊" → HistoryActions.startSecretChat);
 * 本面板无"新建私聊"入口行, 无二级动作可挂新建密聊, 维持不挂 (R40 FIX-18 复核登记);
 * "添加联系人"改为内嵌 AddContactPanel 真实现 (原为占位 toast)
 */

/** 子面板模式 (原魔法数字 0/1/3/4/5 枚举化, R52 P3-06; 2 空缺为历史遗留不复用) */
enum PanelMode {
  Menu = 0,          // 主菜单
  CreateGroup = 1,   // 选联系人+群名 (建群)
  CreateChannel = 3, // 输入频道名
  JoinByLink = 4,    // 通过链接加入
  GroupInfo = 5,     // 完善群信息 (头像/简介)
}

@ComponentV2
export struct NewChatPanel {
  @Param onClose: () => void = () => {};
  /** X16: 直达子模式 (0=主菜单 1=建群 3=建频道; 与 PanelMode 对齐, Ctrl+Shift+N/C 快捷键由
   *  MainWindow 经 newChatMode 传入; 面板每次打开重建, aboutToAppear 一次性消费) */
  @Param initialMode: number = 0;
  @Local mode: PanelMode = PanelMode.Menu;
  @Local showAddContact: boolean = false;
  @Local busy: boolean = false;
  /** 建群成功后的 chatId (GroupCreatePanel 经 onGroupCreated 上抛, 转交 GroupInfoPanel 设置头像/简介) */
  @Local createdChatId: number = 0;

  /** X16: 快捷键直达子模式消费 (initialMode 仅首次打开生效, 面板重建时重读; 主菜单入口
   *  传 0 不受影响) */
  aboutToAppear(): void {
    if (this.initialMode === 1) {
      this.mode = PanelMode.CreateGroup;
    } else if (this.initialMode === 3) {
      this.mode = PanelMode.CreateChannel;
    }
  }

  /** 打开收藏夹 (Saved Messages): getMe → createPrivateChat(myId) → UiStore.openChat。
   *  TDLib 中每个用户的 Saved Messages chat 即"与自己的私聊", chat_id = my_user_id。 */
  private async openSavedMessages(): Promise<void> {
    if (this.busy) return; // 防双击并发 (菜单项无 enabled 绑定)
    this.busy = true;
    try {
      const me = await TDLibService.getInstance().getMe();
      const myId: number = (me['id'] as number) ?? 0;
      if (myId > 0) {
        const chat = await TDLibService.getInstance().createPrivateChat(myId);
        const chatId: number = (chat['id'] as number) ?? 0;
        if (chatId !== 0) {
          UiStore.getInstance().openChat(chatId, undefined, 'NewChatPanel.openSavedMessages');
          this.onClose();
        }
      }
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: rs('open_saved_failed', '打开收藏夹失败') });
    } finally {
      this.busy = false;
    }
  }

  @Builder
  MenuItem(icon: Resource | string, label: Resource | string, onClick: () => void) {
    Row() {
      if (typeof icon !== 'string') {
        SymbolGlyph(icon)
          .fontSize(20)
          .width(36)
      } else {
        Text(icon as string).fontSize(20).width(36)
      }
      Text(label)
        .fontSize(15)
        .fontColor($r('app.color.pc_text'))
        .layoutWeight(1)
    }
    .width('100%')
    .height(52)
    .padding({ left: 20 })
    .onClick(() => { onClick(); })
  }

  build() {
    Stack() {
      if (this.mode === PanelMode.Menu) {
        // ===== 菜单卡片 =====
        // openSavedMessages 在飞时禁切菜单/关闭 (防其完成回调 select+onClose 打断建群等新流程)
        Column() {
          Row() {
            Text(rs('new_chat', '新建'))
              .fontSize(16)
              .fontWeight(FontWeight.Medium)
              .layoutWeight(1)
            Text('✕')
              .fontSize(18)
              .fontColor($r('app.color.pc_text_secondary'))
              .onClick(() => { if (!this.busy) { this.onClose(); } })
              .accessibilityText(rs('close', '关闭'))
          }
          .width('100%')
          .height(52)
          .padding({ left: 16, right: 16 })

          this.MenuItem(SYM_GROUP, $r('app.string.new_group'), () => { if (!this.busy) { this.mode = PanelMode.CreateGroup; } })
          Divider().color($r('app.color.pc_divider'))
          // 📢 新频道 → SYM_MESSAGE (megaphone 无等价物, 用消息符号)
          this.MenuItem(SYM_MESSAGE, $r('app.string.new_channel'), () => { if (!this.busy) { this.mode = PanelMode.CreateChannel; } })
          Divider().color($r('app.color.pc_divider'))
          this.MenuItem(SYM_PERSON, rs('add_contact', '添加联系人'), () => {
            if (!this.busy) {
              this.showAddContact = true;
            }
          })
          Divider().color($r('app.color.pc_divider'))
          this.MenuItem(SYM_BOOKMARK, $r('app.string.saved_messages'), () => { this.openSavedMessages(); })
          Divider().color($r('app.color.pc_divider'))
          this.MenuItem(SYM_LINK, rs('join_by_link', '通过链接加入'), () => { if (!this.busy) { this.mode = PanelMode.JoinByLink; } })
        }
        .width('92%')
        .constraintSize({ maxWidth: 380 })
        .height('85%')
        .constraintSize({ maxHeight: 560 })
        .backgroundColor($r('app.color.pc_header'))
        .borderRadius(12)
        .shadow({ radius: 32, color: $r('app.color.pc_shadow') })
        .clip(true)
      } else if (this.mode === PanelMode.CreateGroup) {
        // ===== 建群 (选人+群名, 内部 step 切换) =====
        GroupCreatePanel({
          onClose: () => { this.onClose(); },
          onBack: () => { this.mode = PanelMode.Menu; },
          onGroupCreated: (chatId: number) => {
            this.createdChatId = chatId;
            this.mode = PanelMode.GroupInfo;
          },
        })
      } else if (this.mode === PanelMode.CreateChannel) {
        // ===== 频道表单 =====
        ChannelCreatePanel({
          onClose: () => { this.onClose(); },
          onBack: () => { this.mode = PanelMode.Menu; },
        })
      } else if (this.mode === PanelMode.JoinByLink) {
        // ===== 通过链接加入 =====
        JoinLinkPanel({
          onClose: () => { this.onClose(); },
          onBack: () => { this.mode = PanelMode.Menu; },
        })
      } else if (this.mode === PanelMode.GroupInfo) {
        // ===== 完善群信息 (创建成功拿到 chatId 后设置头像/简介) =====
        GroupInfoPanel({
          createdChatId: this.createdChatId,
          onClose: () => { this.onClose(); },
        })
      }
      // H9e: 添加联系人 (内嵌 AddContactPanel, 原占位 toast 入口)
      if (this.showAddContact) {
        AddContactPanel({
          onClose: () => { this.showAddContact = false; },
          onAdded: () => {
            this.showAddContact = false;
            invalidateContactsCache(); // 联系人已变化, 下次打开面板重新拉取 (账号归属一并失效)
            this.onClose();
          },
        })
      }
    }
    .width('100%')
    .height('100%')
  }
}

/**
 * 相似频道推荐面板 (R56 F-H3)
 * getChatSimilarChats → 相似频道列表 (标题/成员数/公开链接), 点击 openChatSimilarChat 后跳转;
 * 骨架收敛: 头栏 → PCPageShell (mode='back'), 列表行 → 简单 ForEach (相似频道数量有限, ≤20)
 */
import { TDLibService, UiStore } from '@tgoh/core';
import { PCPageShell, PCAvatar } from '@tgoh/uicomponents';

interface SimilarChatItem {
  chatId: number;
  title: string;
  /** 成员数展示文本 (群成员/频道订阅者; ''=未知) */
  memberLabel: string;
  /** 公开链接 (username 或空) */
  username: string;
}

@ComponentV2
export struct SimilarChatsPanel {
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
  @Param chatId: number = 0;
  @Param onClose: () => void = () => {};
  @Local items: SimilarChatItem[] = [];
  @Local loading: boolean = true;
  @Local failed: boolean = false;

  aboutToAppear(): void {
    this.load();
  }

  private async load(): Promise<void> {
    this.loading = true;
    this.failed = false;
    try {
      const res = await TDLibService.getInstance().getChatSimilarChats(this.chatId);
      const chats = (res['chats'] as Record<string, Object>[]) ?? [];
      const list: SimilarChatItem[] = [];
      for (const raw of chats) {
        const id: number = Number(raw['id'] ?? 0);
        // chat_id 群/频道为负 (TDLib ChatId 编码: 超级群/频道 ≤ -1e12), 只拒绝 0 (契约 §4 执行规则 3)
        if (id === 0) continue;
        const title: string = String(raw['title'] ?? '');
        // 成员数: chat.member_count 字段 1.8.66 不存在 — 从 chat 对象取不到, 留空由标题行展示
        const usernames = raw['usernames'] as Record<string, Object> | undefined;
        let username: string = '';
        if (usernames !== undefined) {
          const active = usernames['active_usernames'] as Object[] | undefined;
          if (active !== undefined && active.length > 0) {
            username = String(active[0] ?? '');
          }
        }
        list.push({ chatId: id, title: title, memberLabel: '', username: username });
      }
      this.items = list;
      if (list.length === 0) {
        this.getUIContext().getPromptAction().showToast(
          { message: this.rs('similar_chats_none', '暂无相似频道') });
      }
    } catch (e) {
      this.failed = true;
    } finally {
      this.loading = false;
    }
  }

  /** 点击相似频道: openChatSimilarChat 上报 (等价用户点击推荐, 影响后续推荐) + 跳转打开 */
  private openChat(item: SimilarChatItem): void {
    TDLibService.getInstance().openChatSimilarChat(this.chatId, item.chatId).catch(() => {
      // 上报失败不阻断打开 (推荐上报为辅助语义)
    });
    // 打开链唯一入口 (契约 §4.2): 不 post(OpenChat), 直接走 UiStore.openChat
    UiStore.getInstance().openChat(item.chatId, undefined, 'similar-chats');
    this.onClose();
  }

  build() {
    PCPageShell({
      mode: 'back',
      title: this.rs('infopanel_similar_channels', '相似频道'),
      onBack: () => { this.onClose(); },
      contentContainer: 'plain',
    }) {
      Column() {
        if (this.loading) {
          Column() {
            Text(this.rs('loading', '加载中…')).fontSize(13).fontColor($r('app.color.pc_text_hint'))
          }
          .width('100%')
          .layoutWeight(1)
          .justifyContent(FlexAlign.Center)
        } else if (this.failed) {
          Column() {
            Text(this.rs('similar_chats_failed', '相似频道加载失败')).fontSize(13).fontColor($r('app.color.pc_red'))
            Text(this.rs('infopanel_close_panel', '请关闭面板后重试')).fontSize(12).fontColor($r('app.color.pc_text_hint')).margin({ top: 4 })
          }
          .width('100%')
          .layoutWeight(1)
          .justifyContent(FlexAlign.Center)
        } else {
          List() {
            ForEach(this.items, (it: SimilarChatItem) => {
              ListItem() {
                Row() {
                  PCAvatar({
                    dialogId: it.chatId,
                    title: it.title,
                    avatarSize: 40,
                  })
                  Column() {
                    Text(it.title)
                      .fontSize(14)
                      .fontColor($r('app.color.pc_text'))
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                      .width('100%')
                    Text(it.username.length > 0 ? '@' + it.username : (it.memberLabel.length > 0 ? it.memberLabel : this.rs('similar_chats_channel', '频道')))
                      .fontSize(12)
                      .fontColor($r('app.color.pc_text_hint'))
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                      .width('100%')
                      .margin({ top: 2 })
                  }
                  .layoutWeight(1)
                  .alignItems(HorizontalAlign.Start)
                  .margin({ left: 10 })
                  Text('›')
                    .fontSize(18)
                    .fontColor($r('app.color.pc_text_hint'))
                }
                .width('100%')
                .height(56)
                .padding({ left: 16, right: 16 })
                .onClick(() => { this.openChat(it); })
              }
            }, (it: SimilarChatItem): string => 'similar:' + it.chatId)
          }
          .layoutWeight(1)
          .divider({ strokeWidth: 0.5, color: $r('app.color.pc_divider'), startMargin: 16 })
          .scrollBar(BarState.Auto)
        }
      }
      .width('100%')
      .height('100%')
    }
  }
}

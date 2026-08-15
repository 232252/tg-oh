import { TDLibService, rs } from '@tgoh/core';
import { ChatFacade } from '@tgoh/core';
import { TGDialog } from '@tgoh/core';
import { Dialogs } from '@tgoh/core';
import { pasteboard } from '@kit.BasicServicesKit';
import { PCAvatar } from '@tgoh/uicomponents';
import { PCDialogPickList } from '@tgoh/uicomponents';

/**
 * 分享游戏目标选择面板 (域 38-3, PC tdesktop share_box 语义; FIX-38-3)。
 * 会话列表 → 选择目标 → TDLibService.sendGame (sendMessage + inputMessageGame,
 * td_api.h:13710) 发送游戏消息。
 * - 权限过滤: 目标会话 can_send_other_messages=false 时不可发送 — 该权限位映射在
 *   TGChat.canSendStickers (Dialogs updateChatPermissions 注释: 贴纸/动画/游戏归
 *   can_send_other_messages), 行内显示"此会话不允许"并拒绝发送。
 * - 复制链接: 构造 tg://?game=<short_name>&bot=<username> 深链
 *   (DeepLinkService game 分支可解析打开, 与 GameBubble 打开链路同源)。
 * - bot id 兜底规则与 GameBubble.openGame 同款 (viaBotId 优先, fromId 兜底, 由宿主传入)。
 */
@ComponentV2
export struct ShareGamePanel {
  /** 游戏 bot 的用户 id (宿主已按 viaBotId→fromId 兜底解析) */
  @Param botUserId: number = 0;
  /** game.short_name (打开链接与 GameBubble 同源) */
  @Param gameShortName: string = '';
  /** 游戏标题 (展示用) */
  @Param gameTitle: string = '';
  /** 关闭回调 (宿主置空 overlayPage) */
  @Param onClose: () => void = () => {};
  /** 会话列表 (订阅 Dialogs.onChanged 刷新; 与 ForwardPanel 同范式) */
  @Local dialogs: TGDialog[] = [];
  /** 发送进行中守卫 (防双击重复发送) */
  @Local busy: boolean = false;
  /** 面板已销毁 (宿主遮罩可能在发送中关闭面板; 完成后不再回调 onClose 以外的动作) */
  private destroyed: boolean = false;

  /** 会话列表变更回调 (引用去重: Dialogs.sort 每次返回新 slice, 同引用跳过防滚动跳变) */
  private onChangeCb: (dialogs: TGDialog[]) => void = (dialogs: TGDialog[]) => {
    if (dialogs === this.dialogs) return;
    this.dialogs = dialogs;
  };

  aboutToAppear(): void {
    this.loadDialogs();
    Dialogs.getInstance().onChanged(this.onChangeCb);
  }

  aboutToDisappear(): void {
    this.destroyed = true;
    Dialogs.getInstance().removeListener(this.onChangeCb);
  }

  private async loadDialogs(): Promise<void> {
    const d = Dialogs.getInstance();
    // 会话列表未加载时先触发 load (getList 只是快照, 空快照下面板无兜底会一直空白)
    if (d.getList().length === 0) {
      try {
        await d.load();
      } catch (e) {
        // 加载失败保持现状, onChanged 到达后仍会刷新
      }
    }
    this.dialogs = d.getList();
  }

  /** 目标会话是否允许发送游戏: can_send_other_messages 位 (映射于 TGChat.canSendStickers;
   *  会话数据缺失时保守放行 — 与菜单 chat 缺省语义一致) */
  private canSendGame(d: TGDialog): boolean {
    if (d.__tdChat === undefined) return true;
    return d.__tdChat.canSendStickers !== false;
  }

  /** 行点击: 权限过滤 + busy 守卫 → 发送游戏消息 (inputMessageGame) */
  private async pickTarget(d: TGDialog): Promise<void> {
    if (this.busy) return;
    if (!this.canSendGame(d)) {
      this.getUIContext().getPromptAction().showToast({ message: rs('sharegame_chat_denied', '此会话不允许分享游戏') });
      return;
    }
    if (this.botUserId <= 0 || this.gameShortName.length === 0) {
      this.getUIContext().getPromptAction().showToast({ message: rs('sharegame_incomplete', '游戏信息不完整, 无法分享') });
      return;
    }
    this.busy = true;
    try {
      await TDLibService.getInstance().sendGame(d.id, this.botUserId, this.gameShortName);
      if (!this.destroyed) {
        this.getUIContext().getPromptAction().showToast({ message: rs('sharegame_sent', '已发送游戏消息') });
        this.onClose();
      }
    } catch (e) {
      this.busy = false;
      if (!this.destroyed) {
        this.getUIContext().getPromptAction().showToast({ message: rs('send_failed_retry', '发送失败, 请重试') });
      }
    }
  }

  /** 复制游戏深链 (与 DeepLinkService game 分支同源): 构造 tg://?game=<short_name>&bot=<username>,
   *  bot username 经 getUser 解析 */
  private async copyGameLink(): Promise<void> {
    const ui: UIContext = this.getUIContext();
    if (this.botUserId <= 0 || this.gameShortName.length === 0) {
      ui.getPromptAction().showToast({ message: rs('sharegame_copy_incomplete', '游戏信息不完整, 无法复制链接') });
      return;
    }
    try {
      const u: Record<string, Object> = await ChatFacade.get().getUser(this.botUserId);
      const un: string = (u['username'] as string) ?? '';
      if (un.length === 0) {
        ui.getPromptAction().showToast({ message: rs('sharegame_link_failed', '无法获取游戏链接') });
        return;
      }
      const link: string = 'tg://?game=' + this.gameShortName + '&bot=' + un;
      // 官方语义: createData + getSystemPasteboard().setData 异步写系统剪贴板 (写免权限, 失败 reject → catch 提示)
      const data = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, link);
      await pasteboard.getSystemPasteboard().setData(data);
      ui.getPromptAction().showToast({ message: rs('sharegame_link_copied', '游戏链接已复制') });
    } catch (e) {
      ui.getPromptAction().showToast({ message: rs('sharegame_link_failed', '无法获取游戏链接') });
    }
  }

  /** 会话行内容 (PCDialogPickList 行槽; 权限禁用标记读目标会话, 悬停高亮在骨架内) */
  @Builder
  GameRow(d: TGDialog) {
    Row() {
      PCAvatar({ dialogId: d.id, title: d.title, avatarSize: 36 })
      Column() {
        Text(d.title)
          .fontSize(14)
          .fontColor(this.canSendGame(d) ? $r('app.color.pc_text') : $r('app.color.pc_text_hint'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        // 权限禁用提示 (can_send_other_messages=false, 与 pickTarget 拒绝语义同源)
        if (!this.canSendGame(d)) {
          Text(rs('sharegame_send_denied', '此会话不允许发送游戏'))
            .fontSize(11)
            .fontColor($r('app.color.pc_text_hint'))
            .margin({ top: 2 })
        }
      }
      .layoutWeight(1)
      .margin({ left: 10 })
      .alignItems(HorizontalAlign.Start)
    }
    .width('100%')
    .height(52)
    .padding({ left: 16, right: 16 })
    .opacity(this.canSendGame(d) ? 1 : 0.6)
  }

  build() {
    Column() {
      // 顶栏: 标题 + 复制链接 + 关闭
      Row() {
        Column() {
          Text(rs('share_game', '分享游戏'))
            .fontSize(16)
            .fontWeight(FontWeight.Medium)
          Text(this.gameTitle.length > 0 ? this.gameTitle : this.gameShortName)
            .fontSize(12)
            .fontColor($r('app.color.pc_text_hint'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)
        // 复制链接 (构造 tg://?game= 深链, 与 DeepLinkService game 分支同源)
        Text(rs('chatheader_copy_link', '🔗 复制链接'))
          .fontSize(13)
          .fontColor($r('app.color.pc_accent'))
          .onClick(() => { this.copyGameLink(); })
          .accessibilityText(rs('copy_game_link', '复制游戏链接'))
          .margin({ right: 14 })
        Text('✕')
          .fontSize(18)
          .fontColor($r('app.color.pc_text_secondary'))
          .onClick(() => { if (!this.busy) { this.onClose(); } })
          .accessibilityText(rs('close', '关闭'))
      }
      .width('100%')
      .height(60)
      .padding({ left: 16, right: 16 })

      // 会话列表 (PCDialogPickList: 搜索 + 过滤 + LazyForEach 懒加载, 与 ForwardPanel 同款)
      PCDialogPickList({
        dialogs: this.dialogs,
        onPick: (d: TGDialog) => { this.pickTarget(d); },
        rowBuilder: (d: TGDialog) => { this.GameRow(d); }
      })
      // 列表撑满面板剩余高度 (定高 560 Column 内必须 layoutWeight, 与 ForwardPanel.ets:402 同款;
      // 缺失时列表根 Column 按内容高度撑开, 会顶出面板底部)
      .layoutWeight(1)
    }
    .width(420)
    .height(560)
    .backgroundColor($r('app.color.pc_bg'))
    .borderRadius(12)
    .shadow({ radius: 24, color: '#33000000', offsetY: 8 })
    // 圆角面板裁剪内容 (与 ForwardPanel.ets:520 同款; 列表滚动条/hover 高亮不画出圆角外)
    .clip(true)
    .transition(TransitionEffect.OPACITY.animation({ duration: 180, curve: Curve.EaseOut }))
  }
}

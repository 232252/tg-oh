// R64-2a: 自 pc/history/GameBubble.ets 迁入 (纯移动)
import { TGMessage, MessageStatus, createBlankMessage, rs } from '@tgoh/core';
import { ChatFacade } from '@tgoh/core';
import { TDLibService } from '@tgoh/core';
import { MediaStore } from '@tgoh/core';
import { NotificationCenter, TGEvent } from '@tgoh/core';
import { toFileUri } from '@tgoh/utils';
import { showConfirmDialog } from '@tgoh/uicomponents';
import { TGBubbleStatusRow, computeMessageStatusText } from '../meta/TGBubbleStatusRow';
import { TGReactionsRow } from '../meta/TGReactionsRow';
import { isPrivateChat } from './MessageRowResolver';

/** 游戏卡片附件缩略图最大高度 (vp; game.photo 展示, 横向铺满卡片宽度) */
const GAME_THUMB_MAX_HEIGHT: number = 160;
/** 附件缩略图圆角 (vp; 卡片内嵌图, 与 TGPhotoBubble 同款视觉) */
const GAME_THUMB_RADIUS: number = 8;

/**
 * PC 风游戏消息卡片 (messageGame, 域 38; FIX-38-1/2)。
 * 数据源: mapper/Other.ets messageGame 分支 — text='🎮 '+title (第二行=描述,
 * R20 FIX-mapper 映射 game.text/description), gameShortName, thumbFileId=game.photo
 * sizes 最小可用 file.id (无 photo 时 animation.thumbnail 兜底), isMedia=true,
 * viaBotId 回填; 附件缩略图按 thumbFileId>0 条件渲染 (见 report-R20-fix-mapper.md)。
 * 交互:
 * - 整卡点击 /『开始游戏』按钮 → B8 确认链 (showConfirmDialog 安全确认, 与键盘 url
 *   按钮确认同款) → 应用内 WebAppPanel 打开 https://t.me/<bot>?game=<short_name>
 *   (TGEvent.WebAppOpen; 与键盘 game 按钮共用同一挂载链路, 链接格式 tdesktop share_box 同款)
 * - 多选模式: 点击让位给行级切换选中 (与其余气泡惯例一致)
 * - 反应行 / 状态行 (失败重发/已读看读者) 与文本/媒体气泡同路由
 */
@ReusableV2
@ComponentV2
export struct GameBubble {
  @Param msg: TGMessage = createBlankMessage();
  /** 多选模式: 内容动作 (打开游戏/反应/状态) 让位给切换选中 */
  @Param selectMode: boolean = false;
  /** 点击某 reaction emoji → 打开反应者列表 (messageId, emoji, customEmojiId) */
  @Param onReactionClick: (messageId: number, emoji: string, customEmojiId: string) => void = () => {};
  /** 失败消息点击重发 (tdesktop 点击红圈行为) */
  @Param onResend: (msgId: number) => void = () => {};
  /** 点击✓✓已读标记 → 查看已读者列表 (chatId, messageId) */
  @Param onShowReaders: (chatId: number, messageId: number) => void = () => {};
  /** F07: 点击「已编辑」标记 → 打开编辑历史面板 (chatId, messageId; TDLib 无
   *  getMessageEditHistory, 面板展示 EditHistoryStore 本地快照时间线) */
  @Param onEditHistory: (chatId: number, messageId: number) => void = () => {};
  /** 附件缩略图本地路径 ('' = 无附件/加载中/失败; 下载范式同 AlbumCell: 仅 thumbFileId>0 下载) */
  @Local thumbPath: string = '';
  /** 复用过期守卫 (下载回调不覆写新消息) */
  private loadSeq: number = 0;

  aboutToAppear(): void {
    this.startThumb();
  }

  /** 复用钩子: 父行 @Reusable 复用时按新消息重载缩略图 (缓存命中同步赋值, 避免闪占位) */
  aboutToReuse(): void {
    this.startThumb();
  }

  private startThumb(): void {
    const fid: number = this.msg.thumbFileId > 0 ? this.msg.thumbFileId : 0;
    if (fid <= 0) {
      // 无附件 (game 无 photo/animation) 或缩略图不可用: 不作任何下载
      this.thumbPath = '';
      return;
    }
    if (MediaStore.getInstance().hasLocal(fid)) {
      this.loadSeq++;   // 复用守卫: 缓存命中分支同样递增, 作废旧消息在途下载回调
      this.thumbPath = MediaStore.getInstance().getLocalPath(fid);
      return;
    }
    this.thumbPath = '';
    const seq: number = ++this.loadSeq;
    // 缩略图优先级 2 (与 MediaBubble/AlbumCell 一致, 不挤占用户主动打开的原图下载)
    MediaStore.getInstance().download(fid, 2).then((p: string): void => {
      if (seq !== this.loadSeq) return;   // 数据已更换 (复用), 丢弃过期结果
      if (p.length > 0) {
        this.thumbPath = p;
      }
    }).catch(() => {
      // 单格失败保留无附件态 (卡片不渲染缩略图区)
    });
  }

  /** 游戏标题: mapper 拼接 text='🎮 '+title (R20 起第二行附描述), 剥离角标前缀取
   *  首行标题 ('🎮 ' 为 3 个 UTF-16 码元: 代理对 2 码元 + 空格 1 码元, substring 按码元切) */
  private gameTitle(): string {
    const t: string = this.msg.text;
    if (!t.startsWith('🎮 ')) return t;
    const nl: number = t.indexOf('\n');
    return nl >= 0 ? t.substring(3, nl) : t.substring(3);
  }

  /** 游戏描述: mapper 附入 text 第二行 (game.text/description, R20 FIX-mapper);
   *  无描述返回 '' (次级信息行回退显示短名) */
  private gameDescription(): string {
    const t: string = this.msg.text;
    const nl: number = t.indexOf('\n');
    return nl >= 0 ? t.substring(nl + 1) : '';
  }

  /**
   * 打开游戏: B8 确认链 (与键盘 url 按钮确认同款 — bot 提供的游戏入口一律先经用户确认) →
   * 应用内 WebAppPanel 打开。bot id 优先 viaBotId (inline 模式消息), bot 直发消息时
   * via_bot_user_id=0, mapper 回填的 fromId 才是 bot (与键盘 game 分支同款兜底)。
   */
  private async openGame(): Promise<void> {
    if (this.selectMode) return;
    const ui: UIContext = this.getUIContext();
    const shortName: string = this.msg.gameShortName ?? '';
    const botId: number = this.msg.viaBotId > 0 ? this.msg.viaBotId : (this.msg.fromId > 0 ? this.msg.fromId : 0);
    if (shortName.length === 0 || botId <= 0) {
      ui.getPromptAction().showToast({ message: rs('game_unsupported', 'TGOH 暂不支持游戏，请在其他客户端打开') });
      return;
    }
    // 38-7: 开始游戏前上报「正在玩游戏」动作 (chatActionStartPlayingGame, td_api.h:4144
    // 无字段; 对方标题/列表状态显示「正在玩游戏」, 服务端 5s 自动过期 — 一次上报即可,
    // 与键盘 game 按钮 KeyboardButtonHandler.ets:270 同款; 整卡点击已接线 — :209/:248-250 onClick → openGame)
    TDLibService.getInstance().reportPlayingGame(this.msg.dialogId).catch(() => {});
    try {
      const u: Record<string, Object> = await ChatFacade.get().getUser(botId);
      const un: string = (u['username'] as string) ?? '';
      if (un.length === 0) {
        ui.getPromptAction().showToast({ message: rs('game_unsupported', 'TGOH 暂不支持游戏，请在其他客户端打开') });
        return;
      }
      const url: string = 'https://t.me/' + un + '?game=' + shortName;
      const ok: boolean = await showConfirmDialog(ui, {
        title: rs('open_game_confirm_title', '打开游戏?'),
        message: '「' + this.gameTitle() + rs('game_open_suffix', '」将打开游戏页面:\n') + url,
        confirmText: rs('open_btn', '打开'),
        danger: false
      });
      if (ok) {
        NotificationCenter.getInstance().post(TGEvent.WebAppOpen, url);
      }
    } catch (e) {
      ui.getPromptAction().showToast({ message: rs('game_unsupported', 'TGOH 暂不支持游戏，请在其他客户端打开') });
    }
  }

  /** 状态行点击 (失败重发/已读看读者; 路由与 MessageBubble/MediaBubble 一致) */
  private onStatusClick(): void {
    if (this.selectMode) return;
    if (this.msg.status === MessageStatus.Failed) {
      this.onResend(this.msg.id);
    } else if (this.msg.isOutgoing && (this.msg.isRead || this.msg.status === MessageStatus.Read)) {
      // ✓✓ 已读 → 查看已读者列表
      this.onShowReaders(this.msg.dialogId, this.msg.id);
    }
  }

  build() {
    Column({ space: 6 }) {
      // ===== 头部: 🎮 角标 + 标题 + 次级信息行 (tdesktop 游戏消息: 角标/标题/描述;
      //       描述经 R20 FIX-mapper 映射 game.text/description, 无描述时回退短名) =====
      Row({ space: 8 }) {
        Text('🎮')
          .fontSize(18)
        Column({ space: 2 }) {
          Text(this.gameTitle())
            .fontSize(14)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.pc_text'))
            // 超长标题单行省略 (tdesktop 游戏卡标题同款; 与描述行 ellipsis 风格一致,
            // 防标题多行撑高头部、角标与按钮区错位)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          if (this.gameDescription().length > 0) {
            Text(this.gameDescription())
              .fontSize(11)
              .fontColor($r('app.color.pc_text_hint'))
              .maxLines(2)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          } else if (this.msg.gameShortName !== undefined && this.msg.gameShortName.length > 0) {
            Text(this.msg.gameShortName)
              .fontSize(11)
              .fontColor($r('app.color.pc_text_hint'))
          }
        }
        .alignItems(HorizontalAlign.Start)
      }
      .alignItems(VerticalAlign.Center)
      .constraintSize({ maxWidth: '100%' })

      // ===== 附件: game.photo 缩略图 (thumbFileId>0 条件渲染; 无 photo/animation 时不占位) =====
      if (this.thumbPath.length > 0) {
        Image(toFileUri(this.thumbPath))
          .width('100%')
          .constraintSize({ maxHeight: GAME_THUMB_MAX_HEIGHT })
          .objectFit(ImageFit.Cover)
          .borderRadius(GAME_THUMB_RADIUS)
      }

      // ===== 开始游戏按钮 (整卡点击同 openGame; 独立按钮保证无键盘消息也有明确入口) =====
      Row() {
        Text(rs('game_start', '▶ 开始游戏'))
          .fontSize(13)
          .fontColor($r('app.color.pc_accent'))
          .padding({ top: 5, bottom: 5 })
      }
      .width('100%')
      .justifyContent(FlexAlign.Center)
      .backgroundColor($r('app.color.pc_hover'))
      .borderRadius(8)
      .onClick(() => {
        if (this.selectMode) return;
        this.openGame();
      })

      // ===== 反应行 (空列表守卫不可省: TGReactionsRow 无空列表守卫) =====
      if (this.msg.reactions.length > 0) {
        TGReactionsRow({
          messageId: this.msg.id,
          reactions: this.msg.reactions,
          // R35 FIX-A1: 多选模式让位切换选中 (反应点击/长按均不响应)
          selectMode: this.selectMode,
          onReactionClick: (messageId: number, emoji: string, customEmojiId: string): void => {
            if (this.selectMode) return;
            this.onReactionClick(messageId, emoji, customEmojiId);
          }
        })
      }

      // ===== 时间/状态行 (与文本/媒体气泡同款) =====
      TGBubbleStatusRow({
        edited: this.msg.isEdited,
        views: this.msg.views,
        forwards: this.msg.forwards,
        replies: this.msg.replies,
        ttl: this.msg.ttl,
        statusText: computeMessageStatusText(this.msg, false, isPrivateChat(this.msg.dialogId)),
        isOutgoing: this.msg.isOutgoing,
        isRead: this.msg.isOutgoing && (this.msg.isRead || this.msg.status === MessageStatus.Read),
        isFailed: this.msg.status === MessageStatus.Failed,
        onStatusClick: (): void => { this.onStatusClick(); },
        // F07: 已编辑标记 → 编辑历史面板 (HistoryPanel 路由; 仅已编辑消息挂可点击, 同 MessageMetaBuilder 范式)
        onEditHistoryClick: this.msg.isEdited ? ((): void => {
          if (this.selectMode) return;
          this.onEditHistory(this.msg.dialogId, this.msg.id);
        }) : undefined
      })
    }
    .padding({ left: 10, right: 10, top: 7, bottom: 5 })
    .backgroundColor(this.msg.isOutgoing ? $r('app.color.pc_bubble_out') : $r('app.color.pc_bubble_in'))
    .borderRadius(12)
    // 02-21: 气泡最大宽度 72% → 430vp 固定上限 (tdesktop msgMaxWidth: 430px; 窄行由外层约束收窄)
    .constraintSize({ maxWidth: 430 })
    .alignItems(HorizontalAlign.Start)
    .onClick(() => {
      // 整卡点击 = 打开游戏 (多选模式让位切换选中; 开始按钮自身 onClick 已守卫, 双层无冲突)
      this.openGame();
    })
  }
}

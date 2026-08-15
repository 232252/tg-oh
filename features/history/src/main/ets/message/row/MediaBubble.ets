// R64-2a: 自 pc/history/MediaBubble.ets 迁入 (纯移动)
import { TGMessage, MessageStatus, createBlankMessage, rs } from '@tgoh/core';
import { TDLibService } from '@tgoh/core';
import { MediaStore } from '@tgoh/core';
import { FileSaver } from '@tgoh/core';
import { UiStore } from '@tgoh/core';
import { TGCaptionText } from '../meta/TGCaptionText';
import { TGBubbleStatusRow, computeMessageStatusText } from '../meta/TGBubbleStatusRow';
import { TGReactionsRow } from '../meta/TGReactionsRow';
import { MediaBubbleContent } from './MediaBubbleContent';
import { isPrivateChat } from './MessageRowResolver';

/**
 * PC 风媒体消息分发器 (图片/视频/语音/音频/文件/投票/位置/联系人/通话)。
 * 各媒体主体已拆分为独立可复用构件 (ui/panels/):
 * - 图片 → TGPhotoBubble (分级下载/进度/查看器)
 * - 视频/GIF/videonote → TGVideoBubble (XComponent+AVPlayer/封面/缓冲/全屏)
 * - 语音 → TGVoiceBubble (波形/倍速/seek/转写文本)
 * - 音频 → TGMusicBubble (简易进度条/文件名)
 * - 文件 → TGFileBubble (打开/保存)
 * 本组件保留: 悬停时间态 (isHover)、评论跳转 (openComments)、音乐『另存为』下载保存链路
 * (saveMusicAs + 代际守卫)、caption 富文本 (TGCaptionText)、reactions 行、底部状态行、
 * 评论按钮; 媒体主体分派链 (含投票分支) 下沉 MediaBubbleContent, 投票交互 (勾选/提交/
 * 结束/查看投票者 + TGPollController) 下沉 MediaBubblePollSection (content 内部渲染)。
 */
@ReusableV2
@ComponentV2
export struct MediaBubble {
  @Param msg: TGMessage = createBlankMessage();
  /** 文件消息『打开』→ 查看器文档预览 (父级负责找本地路径并传 docName/docSize) */
  @Param onOpenDocument: () => void = () => {};
  /** 失败消息点击重发 (tdesktop 点击红圈行为; 路由同 MessageBubble.onResend) */
  @Param onResend: (msgId: number) => void = () => {};
  /** 点击✓✓已读标记 → 查看已读者列表 (chatId, messageId; 路由同 MessageBubble.onShowReaders) */
  @Param onShowReaders: (chatId: number, messageId: number) => void = () => {};
  /** 通话记录气泡点击 → 回拨 (透传 TGCallBubble onClick; 路由同 MessageBubble.onCallClick) */
  @Param onCallClick: (msg: TGMessage) => void = () => {};
  /** 通话气泡右键菜单「视频通话」→ 视频回拨 (R28 FIX-J3: 透传 TGCallBubble onCallVideo → 父级路由) */
  @Param onCallVideoClick: (msg: TGMessage) => void = () => {};
  /** 媒体气泡专属菜单动作 (F10): 语音 转发/保存/删除、音乐 删除/转发/另存为 中与行级菜单重合的动作
   *  ('forward'/'save'/'delete', 语义与行级 MenuActionType 一致) 经此上抛直连行级菜单动作;
   *  音乐『另存为』(保存到文件) 行级菜单无对应动作, 由本组件内部走下载保存链路 (saveMusicAs) */
  @Param onMenuAction: (type: string) => void = () => {};
  /** 点击某 reaction emoji (打开反应者列表)。参数: messageId, emoji (路由同 MessageBubble.onReactionClick) */
  @Param onReactionClick: (messageId: number, emoji: string, customEmojiId: string) => void = () => {};
  /** 多选模式: 内容动作 (投票/保存/长按菜单) 让位给行 onClick 切换选中 */
  @Param selectMode: boolean = false;
  /** 另存为代际守卫 (F10): 音乐『另存为』下载/保存 await 期间行可能被复用, 复用后旧链作废 */
  private saveSeq: number = 0;
  /** hover 时状态行显示完整时间 (tdesktop: 状态✓✓ → hover 显示时间; 与文本消息 MessageBubble.showTime 行为一致)。
   *  因 MessageRow 悬停态为其内部状态 (禁改), 本组件自行维护; 与 MessageRow.onHover 互不冲突 */
  @Local isHover: boolean = false;

  aboutToAppear(): void {
    this.refreshForMsg();
  }

  /** 复用钩子: 父行 MessageRow @Reusable 复用时 aboutToAppear 不再触发, 在此复位本组件状态
   *  (投票态由 MediaBubblePollSection 自身 aboutToReuse 复位; 媒体子组件各自处理自身状态) */
  aboutToReuse(): void {
    this.refreshForMsg();
  }

  /** 按当前 msg 复位本组件交互态 */
  private refreshForMsg(): void {
    this.isHover = false;   // 复用时复位悬停时间态 (对齐 MessageBubble.showTime 默认)
    this.saveSeq++;         // 另存为代际递增: 复用后旧下载/保存链作废 (防旧链 toast/保存串到新消息)
    this.savingMusic = false; // 回归 P2: 复用中在途保存链阻塞新消息另存为 (finally 兜底解除, 此处提前复位)
  }

  /** 打开评论讨论串: getSupergroupFullInfo 取 linked_chat_id (关联讨论群组) → UiStore.openChat
   *  跳转线程根消息 (契约 HARMONYOS-UI-REFACTOR.md §4.2: 打开会话唯一入口, 禁止 post(OpenChat)
   *  扇出; 本组件渲染期调用, 无冷启动/窗口期丢失问题, 无需 sticky)。
   *  R56 H1 修复: linked_chat_id 字段在 supergroupFullInfo (tl:2774) 而非 chat 对象 (tl:3596) —
   *  原从 chat['linked_chat_id'] 读取恒为 0, 频道帖评论按钮必 toast "未关联讨论群组";
   *  讨论群内线程根消息 id 与频道帖 id 相同 (Telegram 约定, t.me/...?thread= 同规则) */
  private openComments(): void {
    if (this.selectMode) return;
    const chatId: number = this.msg.dialogId;
    TDLibService.getInstance().getSupergroupFullInfo(chatId).then((full: Record<string, Object>): void => {
      const linked: number = (full['linked_chat_id'] as number) ?? 0;
      // 只拒绝 0 (无关联讨论群): 群/频道 chatId 恒为负, linked 有效时必 < 0 (同
      // DiscussionLinkPanel 惯例 linked !== 0 判已关联; 原 <= 0 误杀有效负值 → 评论按钮必 toast)
      if (linked === 0) {
        this.getUIContext().getPromptAction().showToast({ message: rs('media_no_discussion', '该频道未关联讨论群组') });
        return;
      }
      UiStore.getInstance().openChat(linked, this.msg.id, 'media:comments');
    }).catch((): void => {
      this.getUIContext().getPromptAction().showToast({ message: rs('media_comments_failed', '无法打开评论') });
    });
  }

  /** 音乐气泡『另存为』(F10): 下载到本地缓存 → 复制到公共 Download 目录 (同 TGFileBubble.saveDocument
   *  链路: MediaStore.download + FileSaver.saveToDownloads; FileSaver 内部弹『已保存到 …』toast,
   *  R7-08 同款约定不再重复提示)。saveSeq 代际守卫: await 期间行被复用到新消息则放弃旧链;
   *  savingMusic 防连点重入 (R10: 双击会并发两条保存链, TGFileBubble.saveDocument 同款 saving 模式) */
  private savingMusic: boolean = false;

  private async saveMusicAs(): Promise<void> {
    if (this.savingMusic) return;
    this.savingMusic = true;
    const ref = this.msg.mediaFileRef;
    if (!ref || ref.tdFileId <= 0) {
      this.savingMusic = false;
      return;
    }
    const seq = this.saveSeq;
    try {
      // L5: 用户显式『另存为』 → 显式等待档 p16 (先下载再复制到公共 Download 目录;
      // R8 翻转后数字大=高优先, 不再落默认 p1 最低档排在头像 p2/预取 p4 之后)
      const p = await MediaStore.getInstance().download(ref.tdFileId, 16);
      if (seq !== this.saveSeq) return;   // 复用过期: 旧下载不继续保存
      if (p.length === 0) {
        this.getUIContext().getPromptAction().showToast({ message: rs('audio_download_failed', '音频下载失败') });
        return;
      }
      await FileSaver.saveToDownloads(p, this.msg.mediaFileName);
    } catch (e) {
      // 复用过期: 旧链失败不误弹新消息上下文的提示
      if (seq === this.saveSeq) {
        this.getUIContext().getPromptAction().showToast({ message: rs('save_failed_short', '保存失败') });
      }
    } finally {
      this.savingMusic = false;
    }
  }

  build() {
    Column() {
      // ===== 媒体主体分派 (图片/视频/投票/位置/联系人/语音/音频/通话/文件, 子组件 MediaBubbleContent;
      //       selectMode 守卫统一收敛在本层 wrapper) =====
      MediaBubbleContent({
        msg: this.msg,
        selectMode: this.selectMode,
        onOpenDocument: (): void => {
          if (this.selectMode) return;
          this.onOpenDocument();
        },
        onMenuAction: (action: string): void => {
          if (this.selectMode) return;
          this.onMenuAction(action);
        },
        onCallClick: (m: TGMessage): void => {
          if (this.selectMode) return;
          this.onCallClick(m);
        },
        onCallVideoClick: (m: TGMessage): void => {
          if (this.selectMode) return;
          this.onCallVideoClick(m);
        },
        onSaveAs: (): void => {
          if (this.selectMode) return;
          this.saveMusicAs();
        }
      })

      // caption 富文本: 实体分段渲染 (粗/斜/下划线/删除线/代码/链接), 链接点击自包含;
      // 空文本守卫在 TGCaptionText 内部 (build 根 if text.length>0), 无需外层条件
      TGCaptionText({
        text: this.msg.mediaCaption ?? '',
        entities: this.msg.mediaEntities ?? [],
        selectMode: this.selectMode
      })

      // Reactions 行 (媒体消息底部反应 emoji + 计数; 点击打开反应者列表)
      // 注意: TGReactionsRow 无空列表守卫 (空 Flex 会占 100% 宽 + margin), 外层条件不可省
      if (this.msg.reactions.length > 0) {
        TGReactionsRow({
          messageId: this.msg.id,
          reactions: this.msg.reactions,
          // R35 FIX-A1: 多选模式让位切换选中 (反应点击/长按均不响应)
          selectMode: this.selectMode,
          // customEmojiId 一并透传 (自定义反应贴纸 id, 普通 emoji 为空串; 长按路由反应者列表)
          onReactionClick: (messageId: number, emoji: string, customEmojiId: string): void => {
            if (this.selectMode) return;   // 多选模式: 反应点击让位给切换选中
            this.onReactionClick(messageId, emoji, customEmojiId);
          }
        })
      }

      // 时间/状态行 (出站状态/入站时间戳, 失败重发与已读看读者路由同 MessageBubble.onStatusClick)
      TGBubbleStatusRow({
        edited: this.msg.isEdited,
        views: this.msg.views,
        forwards: this.msg.forwards,
        replies: this.msg.replies,
        ttl: this.msg.ttl,
        // hover 显示完整时间 (与文本消息 MessageBubble 一致; computeMessageStatusText 非出站恒返回时间)
        // F62: 群聊/频道出站仅时间戳 (isPrivateChat 经 Dialogs 缓存查 chat 类型)
        statusText: computeMessageStatusText(this.msg, this.isHover, isPrivateChat(this.msg.dialogId)),
        isOutgoing: this.msg.isOutgoing,
        isRead: this.msg.isOutgoing && (this.msg.isRead || this.msg.status === MessageStatus.Read),
        isFailed: this.msg.status === MessageStatus.Failed,
        onStatusClick: (): void => {
          // 回归 P2: 多选模式让位切换选中 (与其余内容动作守卫惯例对齐)
          if (this.selectMode) return;
          if (this.msg.status === MessageStatus.Failed) {
            this.onResend(this.msg.id);
          } else if (this.msg.isOutgoing && (this.msg.isRead || this.msg.status === MessageStatus.Read)) {
            // ✓✓ 已读 → 查看已读者列表
            this.onShowReaders(this.msg.dialogId, this.msg.id);
          }
        }
      })
      // 评论按钮 (B10): 有讨论串 (replies>0, 频道帖) 时显示, 点击跳转关联讨论群组线程;
      // 多选模式让位给行级切换选中 (对齐其余内容动作惯例)
      if (this.msg.replies > 0 && !this.selectMode) {
        Row() {
          Text(rs('media_comments_btn', '💬 评论'))
            .fontSize(12)
            .fontColor($r('app.color.pc_accent'))
            .padding({ left: 10, right: 10, top: 4, bottom: 4 })
            .borderRadius(10)
            .backgroundColor($r('app.color.pc_hover'))
            .onClick(() => { this.openComments(); })
        }
        .width('100%')
        .justifyContent(FlexAlign.Start)
        // 与同 Column 兄弟块间距一致 (TGCaptionText/TGReactionsRow/TGBubbleStatusRow 均 top 4)
        .margin({ top: 4 })
      }
    }
    .alignItems(HorizontalAlign.Start)
    // 02-21: 气泡最大宽度 72% → 430vp 固定上限 (tdesktop msgMaxWidth: 430px; 窄行由外层约束收窄)
    .constraintSize({ maxWidth: 430 })
    .onHover((isHover: boolean): void => {
      this.isHover = isHover;
    })
  }
}

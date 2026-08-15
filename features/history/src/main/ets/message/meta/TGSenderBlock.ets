// R64-2a: 自 ui/panels/TGSenderBlock.ets 迁入 (纯移动)
/**
 * 消息发送者信息块 (发送者名 + 回复引用条 + 转发条 + via @bot)。
 * 从 MessageRow 抽出, 纯展示 + 3 个跳转回调。
 * 样式与 MessageRow 原实现逐像素一致。
 * 角色徽标: 👑→SYM_CROWN / ⚙→SYM_GEAR 矢量。
 * R22 12-2b: 引用条增 quoteText/quotePosition — 服务端引用块片段优先显示 (原文匹配
 * 高亮, 陈旧降级灰字); 调用方 (MessageRow) 透传 TGMessage.replyQuoteText/replyQuotePosition。
 */
import { SYM_CROWN, SYM_GEAR, SYM_CAMERA, SYM_DOC, SYM_LINK, SYM_MIC, SYM_MUSIC_NOTE, SYM_PERSON, SYM_PIN, SYM_VIDEO, ThemeManager } from '@tgoh/uicomponents';
import { rs, MessageType } from '@tgoh/core';
import { toFileUri } from '@tgoh/utils';

@ComponentV2
export struct TGSenderBlock {

  @Param senderName: string = '';
  /** 02-20 发送者名 7 色板色值 (PC senderNameColor 算法, MessageRow 计算传入; 空串=回退 pc_accent) */
  @Param senderNameColor: string = '';
  /** 群成员角色标识 ('owner'|'admin'|rank文本|''), 空=普通成员/未知不渲染 */
  @Param senderRole: string = '';
  /** R63 N-3: 发送者已认证徽标 (tdesktop 蓝色 ✓, 同 TGDialogRow/InfoPanel 口径) */
  @Param senderVerified: boolean = false;
  /** R63 N-3: 发送者 Premium 徽标 (★) */
  @Param senderPremium: boolean = false;
  @Param fromId: number = 0;
  @Param isOutgoing: boolean = false;
  @Param hasReply: boolean = false;
  @Param replyUserName: string = '';
  /** 被回复消息预览文本 (引用块为空时引用条显示此项; 由调用方传 replyInfo.text) */
  @Param replyText: string = '';
  /** 引用块片段 (TGMessage.replyQuoteText, 服务端 textQuote; R22 12-2b: 非空时优先于
   *  replyText 显示 — tdesktop 同款, 带引用块的回复条展示引用片段本身) */
  @Param quoteText: string = '';
  /** 引用片段在被回复消息原文中的偏移 (replyQuotePosition, UTF-16 code units; 0=未知) */
  @Param quotePosition: number = 0;
  @Param replyToMsgId: number = 0;
  /** R63 N-1: 被回复源消息媒体类型 (MessageType.Text=纯文本回复, 不渲染媒体视觉) */
  @Param replyMediaType: MessageType = MessageType.Text;
  /** R63 N-1: 源消息内嵌微缩图 data URI (Photo/Video; 空=回退类型图标) */
  @Param replyThumbUri: string = '';
  /** 回复故事 (messageReplyToStory, R49 F07): 无消息 id/无 replyInfo, 不走上方引用条,
   *  回复条渲染「📱 Story」chip (accent 竖线 + 文案, 与引用条同构), 点击 → onReplyStoryJump */
  @Param hasReplyStory: boolean = false;
  /** 回复故事的发布者会话 id (replyStoryRef.posterChatId, storyFullId 定位, 查看器打开用) */
  @Param replyStoryPosterChatId: number = 0;
  /** 回复故事 id (replyStoryRef.storyId) */
  @Param replyStoryId: number = 0;
  @Param hasForward: boolean = false;
  @Param fwdFromName: string = '';
  /** 频道帖子作者签名 (messageOriginChannel.author_signature, 空=无) */
  @Param fwdSignature: string = '';
  @Param hasViaBot: boolean = false;
  @Param viaBotName: string = '';
  @Param onSenderClick: (userId: number) => void = () => {};
  @Param onReplyJump: () => void = () => {};
  /** 回复故事 chip 点击 → 打开故事查看器 (MessageRow 内 post TGEvent.OpenStories=318) */
  @Param onReplyStoryJump: () => void = () => {};
  @Param onForwardJump: () => void = () => {};

  /** 引用块匹配态 ('none'=无引用块, 'match'=与原文匹配, 'stale'=引用陈旧)。
   *  原文取 replyText (被回复消息预览); 无引用块恒 'none' (显示回退文本, 不高亮,
   *  与旧版行为一致)。 */
  private quoteMatchState(): string {
    if (this.quoteText.length === 0) return 'none';
    return this.quoteMatchesOriginal() ? 'match' : 'stale';
  }

  /** 原文匹配 (R22 12-2b): quoteText 与 replyText 是否匹配。
   *  position 优先做大小写不敏感定位 (服务端 textQuote.position 语义), 失败回退全文检索
   *  (被回复消息被编辑后偏移漂移); 均失败 = 引用陈旧 → 不高亮 (防高亮内容与原文不符)。
   *  与 TGReplyPreviewBar.quoteMatchesOriginal 同构 (同层同语义, 面板内独立实现)。 */
  private quoteMatchesOriginal(): boolean {
    const t: string = this.replyText;
    if (t.length === 0) return false;
    const q: string = this.quoteText.toLowerCase();
    const pos: number = this.quotePosition;
    if (pos >= 0 && pos + this.quoteText.length <= t.length &&
      t.substring(pos, pos + this.quoteText.length).toLowerCase() === q) {
      return true;
    }
    return t.toLowerCase().indexOf(q) >= 0;
  }

  /** 引用条显示文本 (R22 12-2b): 引用片段优先, 截断防超长布局开销; 无引用块回退 replyText */
  private quoteSnippet(): string {
    const MAX_QUOTE_LEN: number = 200;
    const q: string = this.quoteText.length > 0 ? this.quoteText : this.replyText;
    return q.length > MAX_QUOTE_LEN ? q.substring(0, MAX_QUOTE_LEN) + '…' : q;
  }

  /** 引用片段高亮内边距 (匹配态才加内缩 — 无引用块回退文本零变化, 旧布局不回归) */
  private quotePad(): Padding {
    return this.quoteMatchState() === 'match' ? { left: 4, right: 4 } : { left: 0, right: 0 };
  }

  /** R63 N-1: 回复条媒体类型矢量符号 (映射同 dialogs/TGDialogMediaIcon — 跨 feature 不可引, 同构副本;
   *  无符号类型返回 null → emoji 回退/不渲染) */
  private replyMediaSymbol(): Resource | null {
    switch (this.replyMediaType) {
      case MessageType.Photo: return SYM_CAMERA;
      case MessageType.Video: return SYM_VIDEO;
      case MessageType.Voice: return SYM_MIC;
      case MessageType.Audio: return SYM_MUSIC_NOTE;
      case MessageType.Document: return SYM_DOC;
      case MessageType.Location: return SYM_PIN;
      case MessageType.Contact: return SYM_PERSON;
      case MessageType.WebPage: return SYM_LINK;
      default: return null;
    }
  }

  /** R63 N-1: 无符号类型 emoji 兜底 (同 TGDialogMediaIcon; 空=不渲染) */
  private replyMediaIcon(): string {
    if (this.replyMediaType === MessageType.Poll || this.replyMediaType === MessageType.Quiz) return '📊';
    if (this.replyMediaType === MessageType.Game) return '🎮';
    if (this.replyMediaType === MessageType.Sticker || this.replyMediaType === MessageType.AnimatedSticker) return '🎲';
    return '';
  }

  /** R63 N-1: 回复条是否渲染媒体视觉 (纯文本/服务类不渲染, 保持旧行为零回归) */
  private hasReplyMediaVisual(): boolean {
    return this.replyMediaType !== MessageType.Text
      && this.replyMediaType !== MessageType.Service
      && this.replyMediaType !== MessageType.ChatChange
      && this.replyMediaType !== MessageType.Call
      && this.replyMediaType !== MessageType.VideoCall
      && this.replyMediaType !== MessageType.MissedCall;
  }

  build() {
    Column() {
      // 发送者名 (点击查看资料, tdesktop 行为) + 群成员角色徽标
      if (!this.isOutgoing && this.senderName.length > 0) {
        Row() {
          Text(this.senderName)
            .fontSize(12)
            // 02-20: 7 色板色值优先, 未传 (空串) 回退 pc_accent (旧行为)
            .fontColor(this.senderNameColor.length > 0 ? this.senderNameColor : $r('app.color.pc_accent'))
            .constraintSize({ maxWidth: 240 })
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .onClick(() => {
              this.onSenderClick(this.fromId);
            })
          // R63 N-3: 已认证徽标 (tdesktop 蓝色 ✓; 样式同 TGDialogRow, ThemeManager 主色)
          if (this.senderVerified) {
            Text('✓')
              .fontSize(11)
              .fontWeight(FontWeight.Bold)
              .fontColor(ThemeManager.instance.colors.primary)
              .margin({ left: 4 })
              .accessibilityText(rs('verified', '已认证'))
          }
          // R63 N-3: Premium 徽标 (★, 同 InfoPanel 资料页口径; 次级色不抢发送者名)
          if (this.senderPremium && !this.senderVerified) {
            Text('★')
              .fontSize(10)
              .fontColor($r('app.color.pc_text_secondary'))
              .margin({ left: 4 })
              .accessibilityText(rs('premium', 'Premium'))
          }
          // owner→👑 / admin→⚙ / 自定义 rank→小字灰标签 (maxWidth+省略)
          if (this.senderRole === 'owner') {
            SymbolGlyph(SYM_CROWN)
              .fontSize(10)
              .margin({ left: 3 })
          } else if (this.senderRole === 'admin') {
            SymbolGlyph(SYM_GEAR)
              .fontSize(10)
              .margin({ left: 3 })
          } else if (this.senderRole !== undefined && this.senderRole.length > 0) {
            Text(this.senderRole)
              .fontSize(10)
              .fontColor($r('app.color.pc_text_secondary'))
              .constraintSize({ maxWidth: 80 })
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .margin({ left: 4 })
          }
        }
        .alignItems(VerticalAlign.Center)
        .margin({ bottom: 2 })
      }
      // 回复引用预览
      if (this.hasReply) {
        Row() {
          Column()
            .width(3)
            .height(28)
            .backgroundColor($r('app.color.pc_accent'))
            .borderRadius(2)
          // R63 N-1: 媒体回复缩略图 (Photo/Video → minithumb data URI 28×28 小图; 无缩略图 → 类型图标)
          if (this.hasReplyMediaVisual()) {
            if (this.replyThumbUri.length > 0) {
              Image(toFileUri(this.replyThumbUri))
                .width(28)
                .height(28)
                .borderRadius(4)
                .objectFit(ImageFit.Cover)
                .margin({ left: 6, right: 6 })
                .alignSelf(ItemAlign.Start)
            } else if (this.replyMediaSymbol() !== null) {
              SymbolGlyph(this.replyMediaSymbol() as Resource)
                .fontSize(13)
                .fontColor([$r('app.color.pc_text_hint')])
                .margin({ left: 6, right: 4 })
            } else if (this.replyMediaIcon().length > 0) {
              Text(this.replyMediaIcon())
                .fontSize(12)
                .margin({ left: 6, right: 4 })
            }
          }
          Column() {
            Text(this.replyUserName)
              .fontSize(11)
              .fontColor($r('app.color.pc_accent'))
              .fontWeight(FontWeight.Medium)
            // 引用块片段 (R22 12-2b): quoteText 优先 — 原文匹配高亮 (pc_hover 淡底+accent
            // 文字, tdesktop 引用块同款), 陈旧降级灰字; 无引用块回退 replyText 旧行为
            Text(this.quoteSnippet())
              .fontSize(11)
              .fontColor(this.quoteMatchState() === 'match' ? $r('app.color.pc_accent') : $r('app.color.pc_text_secondary'))
              .backgroundColor(this.quoteMatchState() === 'match' ? $r('app.color.pc_hover') : Color.Transparent)
              .borderRadius(4)
              .padding(this.quotePad())
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
          .margin({ left: this.hasReplyMediaVisual() ? 0 : 6 })
          .alignItems(HorizontalAlign.Start)
        }
        .padding({ left: 4, top: 2, bottom: 2 })
        .onClick(() => {
          if (this.replyToMsgId > 0) {
            this.onReplyJump();
          }
        })
      }
      // 回复故事 (R49 F07): messageReplyToStory 无消息 id/无 replyInfo → hasReply=false,
      // 不走上方引用条; 此处渲染「📱 Story」chip (accent 竖线 + svc_story 文案,
      // 样式与引用条同构), 点击 → onReplyStoryJump (打开故事查看器, storyFullId 定位)
      if (this.hasReplyStory) {
        Row() {
          Column()
            .width(3)
            .height(28)
            .backgroundColor($r('app.color.pc_accent'))
            .borderRadius(2)
          Text(rs('svc_story', '📱 故事'))
            .fontSize(11)
            .fontColor($r('app.color.pc_accent'))
            .fontWeight(FontWeight.Medium)
            .margin({ left: 6 })
        }
        .padding({ left: 4, top: 2, bottom: 2 })
        .onClick(() => {
          this.onReplyStoryJump();
        })
      }
      // 转发标记 (点击跳转原始聊天/消息; 频道帖子作者签名独立显示, tdesktop 同款)
      if (this.hasForward) {
        Row() {
          Text(rs('sender_forwarded_from', '转发自'))
            .fontSize(11)
            .fontColor($r('app.color.pc_text_secondary'))
          Text(this.fwdFromName)
            .fontSize(11)
            .fontColor($r('app.color.pc_accent'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          if (this.fwdSignature.length > 0) {
            Text(' · ' + this.fwdSignature)
              .fontSize(11)
              .fontColor($r('app.color.pc_text_secondary'))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
        }
        .onClick(() => { this.onForwardJump(); })
        .margin({ bottom: 2 })
      }
      // via @bot 标记 (tdesktop 内联机器人消息)
      if (this.hasViaBot && this.viaBotName.length > 0) {
        Row() {
          Text('via ')
            .fontSize(11)
            .fontColor($r('app.color.pc_text_secondary'))
          Text('@' + this.viaBotName)
            .fontSize(11)
            .fontColor($r('app.color.pc_accent'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        .margin({ bottom: 2 })
      }
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
  }
}

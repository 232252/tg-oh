import { MessageType } from '@tgoh/core';
import { ThemeManager, ThemeMetrics } from '@tgoh/uicomponents';
import { SYM_CAMERA, SYM_DOC, SYM_LINK, SYM_MIC, SYM_MUSIC_NOTE, SYM_PERSON, SYM_PHONE, SYM_PHONE_DOWN, SYM_PIN, SYM_VIDEO } from '@tgoh/uicomponents';

/**
 * 会话行媒体类型图标 (纯展示, 从 TGDialogRow 拆出)
 * - 有对应矢量符号优先 SymbolGlyph, 无符号回退 emoji (📊 投票/🎮 游戏)
 * - build 内不做局部变量声明 (ArkTS 10905209): mediaSymbol/mediaIcon 为纯函数可重复调用
 */
@ComponentV2
export struct TGDialogMediaIcon {
  /** 媒体消息类型 (MessageType.Text 不渲染, 由调用方判断) */
  @Param mediaType: MessageType = MessageType.Text;

  /** 媒体消息类型图标 emoji 兜底 (对照 tdesktop 会话行预览图标; 矢量符号见 mediaSymbol, 无符号时回退此函数)。
   *  图标黑白灰: 仅剩无 sys.symbol 等价物的类型 (📊 投票/🎮 游戏)。 */
  private mediaIcon(): string {
    switch (this.mediaType) {
      // 图标: 📊 投票 无 sys.symbol 等价物 (chart_bar 无效), 保留 emoji
      case MessageType.Poll: return '📊';
      // 图标: 🎮 游戏 无 sys.symbol 等价物, 保留 emoji
      case MessageType.Game: return '🎮';
      default: return '';
    }
  }

  /** 媒体类型矢量符号 (PCSymbols 已注册时优先; 无对应符号返回 null 由调用方回退 emoji)。
   *  图标黑白灰: 补 音频/位置/网页/未接来电 四项符号, 仅 投票/游戏 回退 emoji。 */
  private mediaSymbol(): Resource | null {
    switch (this.mediaType) {
      case MessageType.Photo: return SYM_CAMERA;
      case MessageType.Video: return SYM_VIDEO;
      case MessageType.Voice: return SYM_MIC;
      case MessageType.Audio: return SYM_MUSIC_NOTE;
      case MessageType.Document: return SYM_DOC;
      case MessageType.Location: return SYM_PIN;
      case MessageType.Contact: return SYM_PERSON;
      case MessageType.WebPage: return SYM_LINK;
      case MessageType.Call:
      case MessageType.VideoCall:
      case MessageType.PhoneCall: return SYM_PHONE;
      case MessageType.MissedCall:
      case MessageType.DeclinedCall: return SYM_PHONE_DOWN;
      default: return null;
    }
  }

  build() {
    if (this.mediaSymbol() !== null) {
      SymbolGlyph(this.mediaSymbol() as Resource)
        .fontSize(ThemeMetrics.FONT_12)
        .fontColor([$r('app.color.pc_text_hint')])
        .margin({ right: 3 })
    } else if (this.mediaIcon().length > 0) {
      Text(this.mediaIcon())
        .fontSize(ThemeMetrics.FONT_12)
        .fontColor(ThemeManager.instance.colors.textTertiary)
        .margin({ right: 3 })
    }
  }
}

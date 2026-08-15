/**
 * 回复/编辑预览条 (模式标签 + 发送者名 + 目标文本 + 彩色左条 + ✕ 取消)。
 * 从 Composer build() 抽出 (回复/编辑预览条);
 * 补发送者名 + 点击跳转原消息 (tdesktop 行为)。
 * props: label (回复/编辑) / senderName (被回复消息发送者) / text (目标文本) /
 *        onJump (点击条跳转原消息) / onCancel。
 * 可见性由调用方 if (composeState.mode > 0) 控制; 样式与 Composer 原实现逐像素一致。
 *
 * J-18 (PC_29): 左色条可点击跳转原消息; 回复/引用模式加引用图标;
 * mediaThumb = 被回复消息媒体缩略图本地路径 (mediaFileRef 存在时由调用方解析传入,
 * 空=无媒体不渲染; 当前 TGComposeTopBars 未传此参, 待调用方接线后生效)。
 *
 * R10 12-2 收尾 (quote 渲染): 引用片段显示与高亮。
 * - quoteText: 被回复消息的引用块文本 (TGMessage.replyQuoteText, 服务端 textQuote;
 *   空=无引用块 → 显示 text)。非空时优先于 text 显示, tdesktop 同款: 回复带引用块的
 *   消息时预览条展示引用片段本身。
 * - quotePosition: 引用片段在目标消息原文中的偏移 (replyQuotePosition, UTF-16; 0=未知)。
 * - 原文匹配 (quoteMatchesOriginal): quoteText 非空时校验其与 text (目标消息全文) 的
 *   匹配 — position 优先做大小写不敏感定位, 失败回退全文检索; 匹配成功才高亮, 失败
 *   (目标消息被编辑导致引用陈旧) 降级显示 text 不高亮, 防引用高亮与原文不符误导。
 * - 本地引用模式 (label==='引用', 菜单「引用」发起): 整段 text 即引用文本, 直接高亮。
 * - 高亮样式: pc_hover 淡底 + pc_accent 文字 + 圆角 (tdesktop 引用块同款浅色块)。
 * 接线: quoteText/quotePosition 由调用方 (TGComposeTopBars/Composer) 透传被回复消息的
 * TGMessage.replyQuoteText/replyQuotePosition; 未传 (默认空/0) 时行为与旧版一致。
 */
import { SYM_REPLY } from '@tgoh/uicomponents';
import { rs } from '@tgoh/core';

@ComponentV2
export struct TGReplyPreviewBar {

  @Param label: string = '';
  @Param senderName: string = '';
  @Param text: string = '';
  /** 被回复消息媒体缩略图本地路径 (mediaFileRef 存在时由调用方解析传入; 空=无媒体不渲染) */
  @Param mediaThumb: string = '';
  /** 引用片段 (被回复消息 replyQuoteText, 服务端 textQuote; 空=无引用块, 显示 text) */
  @Param quoteText: string = '';
  /** 引用片段在目标消息原文中的偏移 (replyQuotePosition, UTF-16 code units; 0=未知) */
  @Param quotePosition: number = 0;
  @Param onJump: () => void = () => {};
  @Param onCancel: () => void = () => {};

  /** 是否引用态: 本地引用模式 (label '引用', 菜单「引用」发起) 或服务端引用块 (quoteText 非空) */
  private isQuoteMode(): boolean {
    return this.label === rs('quote', '引用') || this.quoteText.length > 0;
  }

  /** 引用片段截断 (手动上限防超长文本布局开销; 显示层 maxLines(1)+ellipsis 兜底) */
  private quoteSnippet(): string {
    const MAX_QUOTE_LEN: number = 200;
    const q: string = this.quoteText.length > 0 ? this.quoteText : this.text;
    return q.length > MAX_QUOTE_LEN ? q.substring(0, MAX_QUOTE_LEN) + '…' : q;
  }

  /** 原文匹配: quoteText 与 text (目标消息全文) 是否匹配。
   *  position 优先 (服务端 textQuote.position, 大小写不敏感); 失败回退全文检索
   *  (目标消息被编辑后偏移漂移); 均失败 = 引用陈旧 → 不高亮, 防高亮内容与原文不符。 */
  private quoteMatchesOriginal(): boolean {
    if (this.quoteText.length === 0) return true;   // 本地引用: 整段 text 即引用, 恒匹配
    const t: string = this.text;
    if (t.length === 0) return false;
    const q: string = this.quoteText.toLowerCase();
    const pos: number = this.quotePosition;
    if (pos >= 0 && pos + this.quoteText.length <= t.length &&
      t.substring(pos, pos + this.quoteText.length).toLowerCase() === q) {
      return true;
    }
    return t.toLowerCase().indexOf(q) >= 0;
  }

  build() {
    Row() {
      Column()
        .width(3)
        .height(32)
        .backgroundColor($r('app.color.pc_accent'))
        .borderRadius(2)
        // 左色条可点击: 定位被回复消息 (J-18/PC_29)
        .onClick(() => { this.onJump(); })
        .accessibilityText(rs('replybar_locate', '定位被回复消息'))
      // 被回复消息媒体缩略图 (J-18/PC_29: mediaFileRef 存在时调用方传 mediaThumb)
      if (this.mediaThumb.length > 0) {
        Image(this.mediaThumb)
          .width(36)
          .height(36)
          // sourceSize: 官方语义 — 解码分辨率上限, 内存按解码尺寸计; 回复媒体缩略图按显示 2x 解码
          .sourceSize({ width: 72, height: 72 })
          .borderRadius(4)
          .objectFit(ImageFit.Cover)
          .margin({ left: 6 })
          .onClick(() => { this.onJump(); })
      }
      Column() {
        Row() {
          // 引用图标 (仅回复/引用模式; 编辑模式不显示, J-18/PC_29)
          if (this.label !== rs('edit', '编辑')) {
            SymbolGlyph(SYM_REPLY)
              .fontSize(11)
              .fontColor([$r('app.color.pc_accent')])
              .margin({ right: 4 })
          }
          Text(this.label)
            .fontSize(11)
            .fontColor($r('app.color.pc_accent'))
            .fontWeight(FontWeight.Medium)
        }
        Row() {
          if (this.senderName.length > 0) {
            Text(this.senderName)
              .fontSize(11)
              .fontColor($r('app.color.pc_text'))
              .fontWeight(FontWeight.Medium)
              .margin({ right: 4 })
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
          if (this.isQuoteMode()) {
            // 引用块高亮 (tdesktop 引用块同款: pc_hover 浅色底 + pc_accent 文字 + 圆角);
            // 原文匹配失败 (引用陈旧) → 回退普通灰字不高亮 (quoteMatchesOriginal 判定)
            Text(this.quoteSnippet())
              .fontSize(12)
              .fontColor(this.quoteMatchesOriginal() ? $r('app.color.pc_accent') : $r('app.color.pc_text_secondary'))
              .backgroundColor(this.quoteMatchesOriginal() ? $r('app.color.pc_hover') : Color.Transparent)
              .borderRadius(6)
              .padding({ left: 6, right: 6, top: 2, bottom: 2 })
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .layoutWeight(1)
          } else {
            Text(this.text)
              .fontSize(12)
              .fontColor($r('app.color.pc_text_secondary'))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .layoutWeight(1)
          }
        }
        .width('100%')
      }
      .layoutWeight(1)
      .margin({ left: 6 })
      .alignItems(HorizontalAlign.Start)
      .onClick(() => { this.onJump(); })

      Text('✕')
        .fontSize(16)
        .fontColor($r('app.color.pc_text_secondary'))
        .padding({ left: 8, right: 8 })
        .onClick(() => { this.onCancel(); })
        .accessibilityText(rs('close', '关闭'))
    }
    .width('100%')
    .padding({ left: 12, right: 12, top: 6, bottom: 6 })
    .backgroundColor($r('app.color.pc_input_bg'))
    .border({ width: { bottom: 1 }, color: $r('app.color.pc_divider') })
  }
}

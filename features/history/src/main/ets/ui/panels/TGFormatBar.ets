/**
 * 富文本格式条 (标记在发送时解析为 entities)。
 * 从 Composer 抽出, 纯展示 + 回调, 无业务逻辑。
 * props: onInsert(mark) — 点击格式按钮时回调插入标记对 (粗体双星/斜体双下划线/删除线双波浪/代码反引号)。
 * 样式与 Composer 原实现逐像素一致。
 * 03-4: 新增链接标记按钮 — 展开简化版 EditLinkBox (单输入框), 确认后经 onInsert 上抛完整
 *       [url](url) 标记 (以 URL 自身为链接文本); 弹层显隐/输入态均为本组件内状态。
 */
import { SYM_LINK } from '@tgoh/uicomponents';
import { rs } from '@tgoh/core';

@ComponentV2
export struct TGFormatBar {

  @Param onInsert: (mark: string) => void = () => {};
  @Local linkOpen: boolean = false;
  @Local linkUrl: string = '';

  /** 链接输入确认: 空 URL 不插入并提示; 合法则上抛完整 [url](url) 标记 */
  private confirmLink(): void {
    const url = this.linkUrl.trim();
    if (url.length === 0) {
      // 鸿蒙 API: 空 URL 校验提示 (保持输入框打开, 不插入)
      this.getUIContext().getPromptAction().showToast({ message: rs('format_url_required', '请输入链接 URL') });
      return;
    }
    // 链接标记为完整 [url](url) 形式 (单输入框无独立文本域, 以 URL 自身为链接文本, 与常见客户端一致);
    // 注意: Composer.insertFormatPair 对非 <u> 标记按成对复制 (mark+mark), 链接标记需其联动特判
    // (close=''), 见 report-R12-editb 联动待办 1 — 未特判时输入框内会现双份, 勿误判为本文件缺陷
    this.onInsert('[' + url + '](' + url + ')');
    this.linkOpen = false;
    this.linkUrl = '';
  }

  build() {
    Column() {
      Row() {
        Text('B')
          .fontSize(13)
          .fontWeight(FontWeight.Bold)
          .fontColor($r('app.color.pc_text_secondary'))
          .width(28)
          .height(22)
          .textAlign(TextAlign.Center)
          .borderRadius(4)
          .onClick(() => { this.onInsert('**'); })
        Text('I')
          .fontSize(13)
          .fontStyle(FontStyle.Italic)
          .fontColor($r('app.color.pc_text_secondary'))
          .width(28)
          .height(22)
          .textAlign(TextAlign.Center)
          .borderRadius(4)
          .margin({ left: 2 })
          .onClick(() => { this.onInsert('__'); })
        Text('S')
          .fontSize(13)
          .fontColor($r('app.color.pc_text_secondary'))
          .decoration({ type: TextDecorationType.LineThrough })
          .width(28)
          .height(22)
          .textAlign(TextAlign.Center)
          .borderRadius(4)
          .margin({ left: 2 })
          .onClick(() => { this.onInsert('~~'); })
        Text('</>')
          .fontSize(11)
          .fontColor($r('app.color.pc_text_secondary'))
          .width(32)
          .height(22)
          .textAlign(TextAlign.Center)
          .borderRadius(4)
          .margin({ left: 2 })
          .onClick(() => { this.onInsert('`'); })
        // 补下划线 (HTML <u>) 与 Spoiler (||) 标记
        Text('U')
          .fontSize(13)
          .fontColor($r('app.color.pc_text_secondary'))
          .decoration({ type: TextDecorationType.Underline })
          .width(28)
          .height(22)
          .textAlign(TextAlign.Center)
          .borderRadius(4)
          .margin({ left: 2 })
          .onClick(() => { this.onInsert('<u>'); })
        Text('Spoiler')
          .fontSize(11)
          .fontColor($r('app.color.pc_text_secondary'))
          .width(48)
          .height(22)
          .textAlign(TextAlign.Center)
          .borderRadius(4)
          .margin({ left: 2 })
          .onClick(() => { this.onInsert('||'); })
        // 链接标记按钮 (03-4): 展开/收起简化版 EditLinkBox (单输入框); 打开态底色标识
        Row() {
          SymbolGlyph(SYM_LINK)
            .fontSize(14)
            .fontColor([$r('app.color.pc_text_secondary')])
        }
        .width(28)
        .height(22)
        .justifyContent(FlexAlign.Center)
        .borderRadius(4)
        .margin({ left: 2 })
        .backgroundColor(this.linkOpen ? $r('app.color.pc_selected_bg') : Color.Transparent)
        .onClick(() => {
          this.linkOpen = !this.linkOpen;
          this.linkUrl = '';
        })
        .accessibilityText(rs('format_insert_link', '插入链接'))
        // 提示文案占剩余空间, 窄屏省略号截断防横向溢出
        Text(rs('format_markdown_help', '标记在发送时生效: **粗体** __斜体__ ~~删除线~~ `代码` <u>下划线</u> ||spoiler|| [链接](url)'))
          .fontSize(10)
          .fontColor($r('app.color.pc_text_hint'))
          .layoutWeight(1)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .width('100%')
      .height(24)
      .padding({ left: 12, right: 12 })

      // 简化版 EditLinkBox (03-4): 单输入框 (URL) + 确认/取消; 背景+底分隔线与同组 TGLongTextBanner 统一
      if (this.linkOpen) {
        Row() {
          TextInput({ placeholder: rs('format_url_hint', '链接 URL, 如 https://t.me/') })
            .layoutWeight(1)
            .height(26)
            .fontSize(12)
            .fontColor($r('app.color.pc_text'))
            .placeholderColor($r('app.color.pc_text_hint'))
            .backgroundColor($r('app.color.pc_input_bg'))
            .borderRadius(6)
            .onChange((v: string) => { this.linkUrl = v; })
          Text(rs('confirm', '确认'))
            .fontSize(12)
            .fontColor($r('app.color.pc_accent'))
            .padding({ left: 8, right: 8 })
            .onClick(() => { this.confirmLink(); })
          Text('✕')
            .fontSize(12)
            .fontColor($r('app.color.pc_text_secondary'))
            .padding({ left: 8, right: 8 })
            .onClick(() => {
              this.linkOpen = false;
              this.linkUrl = '';
            })
        }
        .width('100%')
        .constraintSize({ minHeight: 32 })
        .padding({ left: 12, right: 12, top: 2, bottom: 2 })
        .backgroundColor($r('app.color.pc_input_bg'))
        .border({ width: { bottom: 1 }, color: $r('app.color.pc_divider') })
      }
    }
    .width('100%')
  }
}

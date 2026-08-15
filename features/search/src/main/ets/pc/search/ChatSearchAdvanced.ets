import { rs } from '@tgoh/core';
import { SYM_CALENDAR, SYM_PERSON } from '@tgoh/uicomponents';

/**
 * 会话内搜索高级筛选区 (日期范围 + 发送者)
 * 受控展示: 值经 @Param 传入并 $$ 双向绑定 (输入直接同步父组件状态变量), 应用/查找/清除经回调上抛,
 * 由 ChatSearchPanel 持有状态并触发搜索 (ChatSearchPanel 'chatSearchInput' 同款 $$ 范式)
 */
@ComponentV2
export struct ChatSearchAdvanced {
  /** X16: 初始展开标志 (Ctrl+D 日期搜索入口; 面板每次打开重建, aboutToAppear 一次性消费) */
  @Param initialExpanded: boolean = false;
  @Param fromDateStr: string = '';
  @Param toDateStr: string = '';
  @Param senderInput: string = '';
  @Param senderId: number = 0;
  @Param onFromDateChange: (v: string) => void = () => {};
  @Param onToDateChange: (v: string) => void = () => {};
  @Param onSenderChange: (v: string) => void = () => {};
  /** 应用日期范围 → 触发搜索 */
  @Param onApply: () => void = () => {};
  /** 查找发送者 (username/user_id 解析) → 触发搜索 */
  @Param onSenderConfirm: () => void = () => {};
  /** 清除全部高级筛选 → 触发搜索 */
  @Param onClear: () => void = () => {};
  /** 高级筛选展开 (日期/发送者) */
  @Local showAdvanced: boolean = false;

  /** X16: 初始展开消费 (Ctrl+D 日期搜索入口; 面板每次打开重建, aboutToAppear 一次性生效) */
  aboutToAppear(): void {
    this.showAdvanced = this.initialExpanded;
  }

  build() {
    Column() {
      // 高级筛选展开条 (日期范围 + 发送者)
      Row() {
        Text(this.showAdvanced ? '▼' : '▶')
          .fontSize(10)
          .fontColor($r('app.color.pc_text_secondary'))
          .width(16)
        Text(rs('advanced_filter', '高级筛选'))
          .fontSize(12)
          .fontColor($r('app.color.pc_text_secondary'))
          .layoutWeight(1)
        if (this.fromDateStr.length > 0 || this.toDateStr.length > 0 || this.senderId > 0 || this.senderInput.length > 0) {
          Text(rs('clear_btn', '清除'))
            .fontSize(12)
            .fontColor($r('app.color.pc_accent'))
            .onClick(() => { this.onClear(); })
        }
      }
      .width('100%')
      .height(28)
      .padding({ left: 12, right: 12 })
      .backgroundColor($r('app.color.pc_header'))
      .onClick(() => { this.showAdvanced = !this.showAdvanced; })

      // 高级筛选面板 (展开时)
      if (this.showAdvanced) {
        Column() {
          // 日期范围
          Row() {
            Row() {
              SymbolGlyph(SYM_CALENDAR)
                .fontSize(12)
                .fontColor([$r('app.color.pc_text_secondary')])
                .margin({ right: 4 })
              Text(rs('date_from', '从'))
                .fontSize(12)
                .fontColor($r('app.color.pc_text_secondary'))
            }
            .width(60)
            TextInput({ text: $$this.fromDateStr, placeholder: 'yyyy-mm-dd' })
              .fontSize(12)
              .layoutWeight(1)
              .height(32)
              .onChange((v: string) => { this.onFromDateChange(v.trim()); })
            Text(rs('date_to', '到'))
              .fontSize(12)
              .fontColor($r('app.color.pc_text_secondary'))
              .width(24)
              .margin({ left: 8 })
            TextInput({ text: $$this.toDateStr, placeholder: 'yyyy-mm-dd' })
              .fontSize(12)
              .layoutWeight(1)
              .height(32)
              .onChange((v: string) => { this.onToDateChange(v.trim()); })
            Text(rs('date_apply', '应用'))
              .fontSize(12)
              .fontColor($r('app.color.pc_accent'))
              .width(40)
              .margin({ left: 8 })
              .onClick(() => { this.onApply(); })
          }
          .width('100%')
          .padding({ left: 12, right: 12, top: 4, bottom: 4 })

          // 发送者筛选
          Row() {
            Row() {
              SymbolGlyph(SYM_PERSON)
                .fontSize(12)
                .fontColor([$r('app.color.pc_text_secondary')])
                .margin({ right: 4 })
              Text(rs('sender_label', '发送者'))
                .fontSize(12)
                .fontColor($r('app.color.pc_text_secondary'))
            }
            .width(60)
            TextInput({ text: $$this.senderInput, placeholder: rs('sender_placeholder', '@username 或 user_id') })
              .fontSize(12)
              .layoutWeight(1)
              .height(32)
              .onChange((v: string) => { this.onSenderChange(v); })
            Text(rs('sender_find', '查找'))
              .fontSize(12)
              .fontColor($r('app.color.pc_accent'))
              .width(40)
              .margin({ left: 8 })
              .onClick(() => { this.onSenderConfirm(); })
          }
          .width('100%')
          .padding({ left: 12, right: 12, top: 4, bottom: 8 })
        }
        .width('100%')
        .backgroundColor($r('app.color.pc_input_bg'))
        .border({ width: { bottom: 1 }, color: $r('app.color.pc_divider') })
      }
    }
    .width('100%')
  }
}

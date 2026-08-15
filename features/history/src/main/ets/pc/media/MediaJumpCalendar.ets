/**
 * 日历定位浮层 (从 SharedMediaPanel.ets 移出, 单一职责)
 * 快捷日期 (今天/昨天/近7天/近30天, 点击立即定位) + CalendarPicker 按日定位;
 * 深色随应用 colorMode 自适应 (样式不匹配时可只用快捷日期兜底, TGStickerSetDetail 弹层同款:
 * 透明遮罩 Block 下层交互)。
 *
 * - initialTs: 打开时预选日期 (unix 秒; <=0 默认今天)
 * - onClose: 取消/✕
 * - onJump: 定位 (快捷日期立即回调; CalendarPicker 由『定位到该日』确认回调)
 */
import { rs } from '@tgoh/core';
@ComponentV2
export struct MediaJumpCalendar {

  @Param initialTs: number = 0;
  @Param onClose: () => void = () => {};
  @Param onJump: (ts: number) => void = () => {};

  /** CalendarPicker 选中日期 (unix 秒, 当日 0 点) */
  @Local pick: number = 0;

  aboutToAppear(): void {
    this.pick = this.initialTs > 0 ? this.initialTs : this.dayStart(Date.now() / 1000);
  }

  /** 某天的 0 点 (unix 秒, 本地时区) */
  private dayStart(ts: number): number {
    const d = new Date(ts * 1000);
    return Math.floor(new Date(d.getFullYear(), d.getMonth(), d.getDate()).getTime() / 1000);
  }

  /** 距今 daysAgo 天的本地 0 点 (unix 秒; 日期组件构造, DST 切换日不偏移) */
  private presetDay(daysAgo: number): number {
    const d = new Date();
    d.setDate(d.getDate() - daysAgo);
    return this.dayStart(d.getTime() / 1000);
  }

  /** 快捷日期 (点击立即定位; 同步 pick, 保持日历高亮与跳转日期一致) */
  private jumpPreset(daysAgo: number): void {
    // 按日期组件归一化而非 86400 秒减法: DST 切换日减法结果不在 0 点, 定位会偏 1 小时
    this.pick = this.presetDay(daysAgo);
    this.onJump(this.pick);
  }

  build() {
    Stack() {
      // 透明遮罩: 点击浮层外部关闭 (TGStickerSetDetail 同款, 面板内 Column onClick 消费不冒泡)
      Column()
        .width('100%')
        .height('100%')
        .onClick(() => {
          this.onClose();
        })
      Column() {
        Row() {
          Text(rs('mjump_by_date', '按日期定位'))
            .fontSize(14)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.pc_text'))
            .layoutWeight(1)
          Text('✕')
            .fontSize(16)
            .fontColor($r('app.color.pc_text_secondary'))
            .width(28)
            .height(28)
            .textAlign(TextAlign.Center)
            .borderRadius(14)
            .onClick(() => {
              this.onClose();
            })
            .accessibilityText(rs('close', '关闭'))
        }
        .width('100%')
        .height(36)
        .alignItems(VerticalAlign.Center)

        // 快捷日期 (点击立即定位; CalendarPicker 样式不匹配时的兜底选择)
        Row() {
          Text(rs('today', '今天'))
            .fontSize(13)
            .fontColor($r('app.color.pc_text'))
            .backgroundColor($r('app.color.pc_hover'))
            .padding({ left: 12, right: 12, top: 5, bottom: 5 })
            .borderRadius(12)
            .margin({ right: 8 })
            .onClick(() => {
              this.jumpPreset(0);
            })
          Text(rs('yesterday', '昨天'))
            .fontSize(13)
            .fontColor($r('app.color.pc_text'))
            .backgroundColor($r('app.color.pc_hover'))
            .padding({ left: 12, right: 12, top: 5, bottom: 5 })
            .borderRadius(12)
            .margin({ right: 8 })
            .onClick(() => {
              this.jumpPreset(1);
            })
          Text(rs('mjump_7d', '近7天'))
            .fontSize(13)
            .fontColor($r('app.color.pc_text'))
            .backgroundColor($r('app.color.pc_hover'))
            .padding({ left: 12, right: 12, top: 5, bottom: 5 })
            .borderRadius(12)
            .margin({ right: 8 })
            .onClick(() => {
              this.jumpPreset(6);
            })
          Text(rs('mjump_30d', '近30天'))
            .fontSize(13)
            .fontColor($r('app.color.pc_text'))
            .backgroundColor($r('app.color.pc_hover'))
            .padding({ left: 12, right: 12, top: 5, bottom: 5 })
            .borderRadius(12)
            .onClick(() => {
              this.jumpPreset(29);
            })
        }
        .width('100%')
        .height(34)
        .alignItems(VerticalAlign.Center)
        .margin({ top: 4, bottom: 6 })

        // CalendarPicker (API 10+, 本项目 API 12+): onChange 记录选中日期, 由『定位到该日』确认;
        // start/end 边界按日期组件取本地 0 点 (DST 安全): end=今天 (未来无媒体可定位), start=10 年前
        CalendarPicker({
          start: new Date(this.presetDay(3650) * 1000),
          end: new Date(this.presetDay(0) * 1000),
        })
          .onChange((v: Date) => {
            this.pick = this.dayStart(v.getTime() / 1000);
          })

        Row() {
          Text(rs('cancel', '取消'))
            .fontSize(13)
            .fontColor($r('app.color.pc_text_secondary'))
            .padding({ left: 16, right: 16, top: 6, bottom: 6 })
            .borderRadius(8)
            .onClick(() => {
              this.onClose();
            })
          Blank()
          Text(rs('mjump_go', '定位到该日'))
            .fontSize(13)
            .fontColor(Color.White)
            .backgroundColor($r('app.color.pc_accent'))
            .padding({ left: 16, right: 16, top: 6, bottom: 6 })
            .borderRadius(8)
            .onClick(() => {
              if (this.pick > 0) {
                this.onJump(this.pick);
              }
            })
        }
        .width('100%')
        .height(40)
        .margin({ top: 8 })
      }
      .width('92%')
      .backgroundColor($r('app.color.pc_header'))
      .borderRadius(12)
      .padding(12)
      .shadow({ radius: 32, color: $r('app.color.pc_shadow') })
      .clip(true)
      .onClick(() => {})   // 面板内点击消费掉, 不冒泡 (TGStickerSetDetail 同款)
    }
    .width('100%')
    .height('100%')
    .alignContent(Alignment.Center)
    .hitTestBehavior(HitTestMode.Block)
  }
}

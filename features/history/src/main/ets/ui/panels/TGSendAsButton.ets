import { ChatMessageSender, rs } from '@tgoh/core';
import { SYM_STAR, SYM_PERSON } from '@tgoh/uicomponents';
import { avatarColor } from '@tgoh/uicomponents';
import { deviceInfo } from '@kit.BasicServicesKit'; // 平板/2in1 判定 (Sheet 形态, 同 TGMediaPanels)

/**
 * SendAs 发送者选择
 * 输入栏旁发送者入口按钮: 显示当前发送者首字母, 点击/长按弹可用发送者列表选择。
 * 纯展示组件: 列表/当前 id/显隐由 Composer 持有, 选择经回调上抛。
 *
 * - senders: 可用发送者列表 (空 = 隐藏入口)
 * - currentId: 当前发送者 id (正=用户/负=频道; 0=默认)
 * - visible: 弹层展开态 (父级 Composer.sendAsVisible @Local 唯一真源; 本组件经
 *   @Monitor('visible') 同步到 sheetOpen)
 * - onToggle: 点击/长按入口回调 (Composer 翻转 visible; 发送者懒加载在会话打开/切换时
 *   由 ComposerOptions.refreshSendAs 完成, 蜂群回归 P2 注释修正)
 * - onPick: 选择发送者回调 (Composer 调 setChatMessageSender + 回显 + 置 visible=false 关面板)
 *
 * 承载: bindSheet 窗口级弹层 (契约 REFACTOR §2.1A「选择面板 → bindSheet」)。
 * 原实现把面板画在 32×32 按钮 Stack 内并负偏移上弹 — 属 REFACTOR §3 #2
 * 「菜单画在 40×44 按钮容器内被父容器裁切」框不显示根因族 (输入行内任意父容器 clip
 * 都会裁掉上弹面板; TGComposePanel 附件菜单同款问题 R57 已确认「从未正常显示」), 已弃。
 * 形态: 手机定高底部弹; 平板/2in1 SheetType.CENTER 固定宽 400vp (契约 §2.1.A, 360-420vp)。
 * 弹层显隐经 $$sheetOpen 双向绑定 (遮罩/下滑/关闭钮收起自动复位) + @Monitor 跟随父级;
 * onDisappear 复位 @Local 并回同步父级 (契约 §3 #5/#10 二次打开无残留)。
 */
@ComponentV2
export struct TGSendAsButton {

  @Param senders: ChatMessageSender[] = [];
  @Param currentId: number = 0;
  @Param visible: boolean = false;
  @Param onToggle: () => void = () => {};
  @Param onPick: (s: ChatMessageSender) => void = () => {};

  /** 发送者选择弹层显隐 (bindSheet $$ 双向绑定 — 遮罩点击/下滑/关闭钮/返回键收起自动复位;
   *  打开经 @Monitor('visible') 跟随父级: 入口点击/长按 → 父级翻转 visible → 本字段同步
   *  → 弹层开合; 收起经 onDisappear 复位并回同步父级, 二次打开无残留) */
  @Local sheetOpen: boolean = false;

  /** 当前发送者首字母 (未选择/未知发送者返回空 → 渲染人形占位符号) */
  private currentName(): string {
    if (this.currentId === 0) return '';
    for (const s of this.senders) {
      if (s.senderId === this.currentId) return s.senderName.charAt(0).toUpperCase();
    }
    return '';
  }

  /** 发送者列表内容高 (行数*44 + 上下 padding 8, 上限 240 — 原浮层面板同值) */
  private listContentHeight(): number {
    return Math.min(240, this.senders.length * 44 + 8);
  }

  /** 弹层总高 (内容 + 40 预留 dragBar/关闭钮区域, 同 TGSendMenu height:260 承载约定) */
  private sheetHeight(): number {
    return this.listContentHeight() + 40;
  }

  /** 平板/2in1 判断 (deviceInfo 设备类型; 手机恒 detents/定高底部弹 — 契约 §2.1.A;
   *  同模块惯例见 TGMediaPanels / TGComposePanel) */
  private isTabletOr2in1(): boolean {
    const t: string = deviceInfo.deviceType;
    return t === 'tablet' || t === '2in1';
  }

  /** Sheet 形态 (契约 §2.1.A): 手机定高底部弹; 平板/2in1 CENTER 固定宽 400vp (契约 360-420vp)
   *  + 定高 (内容高度一致) */
  private sheetOptions(): SheetOptions {
    if (this.isTabletOr2in1()) {
      return {
        preferType: SheetType.CENTER,
        width: 400,
        height: this.sheetHeight(),
        showClose: true,
        dragBar: true,
        // 弹层收起 (遮罩/下滑/关闭钮/返回键): 复位 @Local; 父级仍以为展开时上抛 onToggle
        // 同步 (父级翻转 visible=false → @Monitor 回落, 不回弹; 契约 §3 #10 二次打开无残留)
        onDisappear: () => {
          this.sheetOpen = false;
          if (this.visible) {
            this.onToggle();
          }
        }
      };
    }
    return {
      height: this.sheetHeight(),
      showClose: true,
      dragBar: true,
      onDisappear: () => {
        this.sheetOpen = false;
        if (this.visible) {
          this.onToggle();
        }
      }
    };
  }

  aboutToAppear(): void {
    // 防御性同步 (父级恒以 visible=false 挂载本组件; 防极端初始 true 时弹层不弹)
    this.sheetOpen = this.visible;
  }

  @Monitor('visible')
  private syncSheetFromVisible(): void {
    this.sheetOpen = this.visible;
  }

  @Builder
  sheetContentBuilder() {
    Column() {
      List() {
        ForEach(this.senders, (s: ChatMessageSender) => {
          ListItem() {
            Row() {
              Text(s.senderName.charAt(0).toUpperCase())
                .width(28)
                .height(28)
                .fontSize(12)
                .fontColor(Color.White)
                .textAlign(TextAlign.Center)
                .backgroundColor(avatarColor(s.senderId))
                .borderRadius(14)
              Text(s.senderName)
                .fontSize(13)
                .fontColor($r('app.color.pc_text'))
                .maxLines(1)
                .layoutWeight(1)
                .margin({ left: 8 })
              if (s.senderId === this.currentId) {
                Text('✓')
                  .fontSize(14)
                  .fontColor($r('app.color.pc_accent'))
              } else if (s.needsPremium) {
                SymbolGlyph(SYM_STAR)
                  .fontSize(11)
                  .fontColor([$r('app.color.pc_accent')])
              }
            }
            .width('100%')
            .height(44)
            .padding({ left: 10, right: 10 })
            .onClick(() => { this.onPick(s); })
          }
        }, (s: ChatMessageSender) => String(s.senderId))
      }
      .width('100%')
      .height(this.listContentHeight() - 8)
      .scrollBar(BarState.Off)
    }
    .width('100%')
    .padding({ top: 4, bottom: 4 })
    .backgroundColor($r('app.color.pc_header'))
    .borderRadius(10)
    .shadow({ radius: 16, color: $r('app.color.pc_shadow'), offsetY: 4 })
    .border({ width: 1, color: $r('app.color.pc_divider') })
  }

  build() {
    Stack({ alignContent: Alignment.BottomStart }) {
      if (this.currentName().length > 0) {
        Text(this.currentName())
          .fontSize(12)
          .fontColor($r('app.color.pc_text'))
          .width(32)
          .height(32)
          .textAlign(TextAlign.Center)
          .backgroundColor($r('app.color.pc_hover'))
          .borderRadius(16)
          .onClick(() => { this.onToggle(); })
          // 长按弹出身份切换菜单 (build 内联: 生命周期回调中构造手势对象会闪退,
          // 字段复用对象在 @Reusable 路径下会失效; 手势必须内联在 build 中)
          .gesture(LongPressGesture({ repeat: false, duration: 400 })
            .onAction(() => {
              if (!this.visible) {
                this.onToggle();
              }
            }))
      } else {
        // 未选择发送者: 人形占位符号 (已替换 👤)
        Row() {
          SymbolGlyph(SYM_PERSON)
            .fontSize(16)
            .fontColor([$r('app.color.pc_text')])
        }
        .width(32)
        .height(32)
        .justifyContent(FlexAlign.Center)
        .backgroundColor($r('app.color.pc_hover'))
        .borderRadius(16)
        .onClick(() => { this.onToggle(); })
        .gesture(LongPressGesture({ repeat: false, duration: 400 })
          .onAction(() => {
            if (!this.visible) {
              this.onToggle();
            }
          }))
        .accessibilityText(rs('composer_pick_sender', '选择发送者'))
      }
    }
    .width(32)
    .height(32)
    // 承载: bindSheet 窗口级弹层 (契约 REFACTOR §2.1A「选择面板 → bindSheet」; 弹层为
    // 窗口级面板, 不参与输入行布局 — 根治「菜单画在按钮 Stack 内被父容器裁切」框不可见
    // (REFACTOR §3 #2/#4); 显隐 $$ 双向绑定, 遮罩/下滑/关闭钮收起自动复位;
    // 形态: 手机定高底部弹, 平板/2in1 SheetType.CENTER 固定宽 400vp (契约 §2.1.A)）
    .bindSheet($$this.sheetOpen, this.sheetContentBuilder(), this.sheetOptions())
  }
}


 /**
 * 链接二维码浮层 (从 ChatInviteLinksPanel 拆出, F29)
 * - 遮罩+卡片, 内置 QRCode 组件 (API 8+)
 * - 链接与显隐状态由面板持有 (@Prop 单向同步), 复制回调上抛 (面板 copyLink 与列表行共用)
 */
@ComponentV2
export struct InviteLinkQrOverlay {
  /** i18n: 按资源名取文案 (entry 资源库 base 中文/en_US 英文; 缺失回退中文字面量,
   *  动态占位经 %1$d/%1$s 由资源系统替换, 与 SettingsPanel.rs 同款) */
  private rs(key: string, fallback: string, ...args: Array<string | number>): string {
    try {
      const host = this.getUIContext().getHostContext();
      if (host) {
        return host.resourceManager.getStringByNameSync(key, ...args);
      }
    } catch (e) {
      // 资源缺失回退中文字面量
    }
    return fallback;
  }
  
  @Param link: string = '';
  
  @Param onClose: () => void = () => {};
  
  @Param onCopy: (link: string) => void = () => {};

  build() {
    Stack() {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor($r('app.color.pc_overlay'))
        .onClick(() => { this.onClose(); })
      Column() {
        Row() {
          Text(this.rs('invite_qr_title', '邀请链接二维码'))
            .fontSize(15)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.pc_text'))
            .layoutWeight(1)
          Text('✕')
            .fontSize(13)
            .fontColor($r('app.color.pc_text_hint'))
            .width(22)
            .height(22)
            .textAlign(TextAlign.Center)
            .borderRadius(11)
            .backgroundColor($r('app.color.pc_hover'))
            .onClick(() => { this.onClose(); })
        }
        .width('100%')
        QRCode(this.link)
          .width(180)
          .height(180)
          .color(Color.Black)
          .backgroundColor(Color.White)
          .borderRadius(8)
          .border({ width: 1, color: $r('app.color.pc_divider') })
          .margin({ top: 14 })
          // 白底保留 (扫码对比度), 加圆角+边框弱化深色模式下的刺眼硬边 (R1-O215)
        Text(this.link)
          .fontSize(11)
          .fontColor($r('app.color.pc_text_hint'))
          .maxLines(2)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .margin({ top: 10 })
        Text(this.rs('copy_link', '复制链接'))
          .fontSize(12)
          .fontColor($r('app.color.pc_accent'))
          .padding({ left: 16, right: 16, top: 6, bottom: 6 })
          .borderRadius(8)
          .backgroundColor($r('app.color.pc_hover'))
          .margin({ top: 12 })
          .onClick(() => { this.onCopy(this.link); })
      }
      .width(280)
      .padding(20)
      .borderRadius(12)
      .backgroundColor($r('app.color.pc_header'))
    }
    .width('100%')
    .height('100%')
    .alignContent(Alignment.Center)
  }
}
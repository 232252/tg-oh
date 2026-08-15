
 /**
 * 分域设置卡: 单域 启用通知开关 + 内容预览开关 (原 NotificationsPanel 分域卡整体迁入)。
 * 纯展示: 状态由父级持有, 切换经回调上抛; 预览行 enabled/颜色随 notifyOn 联动。
 */
@ComponentV2
export struct ScopeSettingsCard {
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
  @Param label: string = '';
  @Param notifyOn: boolean = false;
  @Param previewOn: boolean = false;
  @Param onNotifyChange: (v: boolean) => void = () => {};
  @Param onPreviewChange: (v: boolean) => void = () => {};

  build() {
    Column() {
      Text(this.label)
        .fontSize(12)
        .fontColor($r('app.color.pc_text_secondary'))
        .width('100%')
        .padding({ left: 20, top: 10, bottom: 2 })

      Row() {
        Text(this.rs('notif_enable', '启用通知'))
          .fontSize(14)
          .fontColor($r('app.color.pc_text'))
          .layoutWeight(1)
        Toggle({ type: ToggleType.Switch, isOn: this.notifyOn })
          .onChange((v: boolean) => { this.onNotifyChange(v); })
      }
      .width('100%')
      .padding({ left: 20, right: 20, top: 6, bottom: 6 })

      Divider().color($r('app.color.pc_divider')).margin({ left: 20 })

      Row() {
        Column() {
          Text(this.rs('scope_show_preview', '显示消息预览'))
            .fontSize(14)
            .fontColor(this.notifyOn ? $r('app.color.pc_text') : $r('app.color.pc_text_hint'))
          Text(this.rs('scope_show_preview_desc', '关闭后通知仅显示"新消息"'))
            .fontSize(11)
            .fontColor($r('app.color.pc_text_hint'))
            .margin({ top: 2 })
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)
        Toggle({ type: ToggleType.Switch, isOn: this.previewOn })
          .enabled(this.notifyOn)
          .onChange((v: boolean) => { this.onPreviewChange(v); })
      }
      .width('100%')
      .padding({ left: 20, right: 20, top: 6, bottom: 10 })
    }
    .width('100%')
    .backgroundColor($r('app.color.pc_header'))
    .borderRadius(10)
    .margin({ top: 10 })
  }
}
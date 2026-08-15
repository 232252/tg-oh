
 /**
 * 两步验证面板的恢复邮箱区 (从 SetPasswordPanel.ets 抽出, 拆分轮 C4)
 *
 * 职责: 恢复邮箱 4 态渲染 (loading/待确认/已设置/未设置) + 邮箱输入 + 保存恢复邮箱按钮。
 * 纯 props 收状态, 动作 (保存/清除/确认/取消/切换编辑) 经回调上抛, 业务逻辑与 toast 留在父面板。
 */
@ComponentV2
export struct RecoveryEmailSection {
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
  
  @Param stateLoading: boolean = false;
  
  @Param emailPendingConfirm: boolean = false;
  
  @Param hasRecoveryEmail: boolean = false;
  
  @Param recoveryPattern: string = '';
  
  @Param editingRecovery: boolean = false;
  
  @Param recoveryBusy: boolean = false;
  
  @Param confirmBusy: boolean = false;
  
  @Param recoveryEmail: string = '';
  
  @Param recoveryCode: string = '';
  
  @Param onEmailChange: (v: string) => void = (v: string): void => {};
  
  @Param onCodeChange: (v: string) => void = (v: string): void => {};
  
  @Param onSaveRecovery: () => void = (): void => {};
  
  @Param onClearRecovery: () => void = (): void => {};
  
  @Param onConfirmRecovery: () => void = (): void => {};
  
  @Param onCancelRecovery: () => void = (): void => {};
  
  @Param onToggleEditing: (editing: boolean) => void = (editing: boolean): void => {};

  build() {
    Column() {
      Text(this.rs('recovery_title', '恢复邮箱（选填）'))
        .fontSize(12)
        .fontColor($r('app.color.pc_text_hint'))
        .width('100%')
        .margin({ top: 10 })

      if (this.stateLoading) {
        Text(this.rs('recovery_reading', '读取恢复邮箱状态…'))
          .fontSize(12)
          .fontColor($r('app.color.pc_text_hint'))
          .width('100%')
          .margin({ top: 4 })
      } else if (this.emailPendingConfirm) {
        Text(this.recoveryPattern.length > 0 ? this.rs('recovery_code_sent', '验证码已发送至恢复邮箱') : this.rs('recovery_code_hint', '输入邮件验证码'))
          .fontSize(12)
          .fontColor($r('app.color.pc_text'))
          .width('100%')
          .margin({ top: 4 })
        TextInput({ text: this.recoveryCode, placeholder: this.rs('recovery_code_hint', '输入邮件验证码') })
          .width('100%')
          .height(36)
          .fontSize(13)
          .margin({ top: 4 })
          .onChange((v: string) => { this.onCodeChange(v); })
        Button(this.confirmBusy ? this.rs('recovery_confirming', '确认中…') : this.rs('recovery_confirm', '确认验证码'))
          .fontSize(13)
          .fontColor(Color.White)
          .backgroundColor($r('app.color.pc_accent'))
          .width('100%')
          .height(32)
          .margin({ top: 6 })
          .enabled(!this.confirmBusy)
          .onClick(() => { this.onConfirmRecovery(); })
        Text(this.rs('recovery_cancel', '取消确认'))
          .fontSize(12)
          .fontColor($r('app.color.pc_text_hint'))
          .width('100%')
          .margin({ top: 8 })
          .onClick(() => { this.onCancelRecovery(); })
      } else if (this.hasRecoveryEmail) {
        Row() {
          Text(this.recoveryPattern.length > 0 ? (this.rs('recovery_set_prefix', '已设置 ') + this.recoveryPattern) : this.rs('recovery_set_done', '已设置恢复邮箱'))
            .fontSize(12)
            .fontColor($r('app.color.pc_text'))
            .layoutWeight(1)
          if (this.editingRecovery) {
            Text(this.rs('infoact_dialog_cancel', '取消'))
              .fontSize(12)
              .fontColor($r('app.color.pc_text_hint'))
              .onClick(() => {
                this.onToggleEditing(false);
              })
          } else {
            Text(this.rs('recovery_change', '更换'))
              .fontSize(12)
              .fontColor($r('app.color.pc_accent'))
              .onClick(() => {
                this.onToggleEditing(true);
              })
            Text(this.rs('clear_btn', '清除'))
              .fontSize(12)
              .fontColor($r('app.color.pc_red'))
              .margin({ left: 12 })
              .onClick(() => { this.onClearRecovery(); })
          }
        }
        .width('100%')
        .margin({ top: 4 })
      } else {
        Text(this.rs('recovery_not_set', '未设置恢复邮箱'))
          .fontSize(12)
          .fontColor($r('app.color.pc_text_hint'))
          .width('100%')
          .margin({ top: 4 })
      }

      if ((!this.hasRecoveryEmail && !this.emailPendingConfirm) || this.editingRecovery) {
        TextInput({ text: this.recoveryEmail, placeholder: this.rs('recovery_hint', '用于找回密码的邮箱（可留空）') })
          .width('100%')
          .height(36)
          .fontSize(13)
          .margin({ top: 4 })
          .onChange((v: string) => { this.onEmailChange(v); })
      }

      // 未设置态输入框常显, 同样补保存按钮 (纯加邮箱走 onSaveRecovery, 不必改密码)
      if (this.editingRecovery || (!this.hasRecoveryEmail && !this.emailPendingConfirm)) {
        Button(this.recoveryBusy ? this.rs('contact_saving', '保存中…') : this.rs('recovery_save', '保存恢复邮箱'))
          .fontSize(13)
          .fontColor(Color.White)
          .backgroundColor($r('app.color.pc_accent'))
          .width('100%')
          .height(32)
          .margin({ top: 6 })
          .enabled(!this.recoveryBusy)
          .onClick(() => { this.onSaveRecovery(); })
      }
    }
    .width('100%')
  }
}
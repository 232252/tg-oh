import { TDLibService } from '@tgoh/core';
import { promptAction } from '@kit.ArkUI';
import { RecoveryEmailSection } from './RecoveryEmailSection';


 /**
 * 两步验证密码设置面板 (tdesktop 隐私→两步验证)
 * - 首次设置: 新密码 + 确认 + 提示
 * - 已设置: 需输入当前密码 (改密码/关闭)
 * - 恢复邮箱: 可选填设置/更换/清除; 新邮箱需邮件验证码确认 (emailPendingConfirm 态)
 */
@ComponentV2
export struct SetPasswordPanel {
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
  @Param onClose: () => void = () => {};
  @Local oldPwd: string = '';
  @Local newPwd: string = '';
  @Local confirmPwd: string = '';
  @Local hint: string = '';
  @Local busy: boolean = false;
  @Local recoveryEmail: string = '';
  @Local hasRecoveryEmail: boolean = false;
  @Local recoveryPattern: string = '';
  @Local editingRecovery: boolean = false;
  @Local recoveryBusy: boolean = false;
  @Local recoveryCode: string = '';
  @Local emailPendingConfirm: boolean = false;
  @Local confirmBusy: boolean = false;
  @Local stateLoading: boolean = true;
  
  @Local hasPassword: boolean = false;

  /**
   * TDLib 两步验证错误码 → 本地化文案 (错误经 err.message 以英文错误码透传, 直接 toast 体验差;
   * 未命中回退原始 message; 资源键未落库时 rs 回退中文字面量, 资源轮可补 setpwd_err_* 键)
   */
  private localizePwdError(msg: string): string {
    if (msg.includes('PASSWORD_HASH_INVALID')) return this.rs('setpwd_err_wrong_pwd', '当前密码不正确');
    if (msg.includes('PASSWORD_TOO_SHORT')) return this.rs('setpwd_err_too_short', '新密码过短');
    if (msg.includes('PASSWORD_TOO_WEAK')) return this.rs('setpwd_err_too_weak', '新密码强度不足');
    if (msg.includes('PASSWORD_TOO_FRESH')) return this.rs('setpwd_err_too_fresh', '新密码不能与当前密码相同');
    if (msg.includes('EMAIL_INVALID')) return this.rs('setpwd_err_email_invalid', '邮箱地址无效');
    if (msg.includes('EMAIL_ADDRESS_OCCUPIED')) return this.rs('setpwd_err_email_occupied', '该邮箱已被其他账号使用');
    if (msg.includes('EMAIL_NOT_SET')) return this.rs('setpwd_err_email_not_set', '未设置恢复邮箱');
    if (msg.includes('RECOVERY_CODE_INVALID')) return this.rs('setpwd_err_code_invalid', '验证码无效或已过期');
    if (msg.includes('HINT_INVALID')) return this.rs('setpwd_err_hint_invalid', '密码提示无效');
    return msg;
  }

  private async doSave(): Promise<void> {
    if (this.newPwd.length < 1) {
      this.getUIContext().getPromptAction().showToast({ message: this.rs('setpwd_new_pwd_required', '请输入新密码') });
      return;
    }
    if (this.newPwd !== this.confirmPwd) {
      this.getUIContext().getPromptAction().showToast({ message: this.rs('setpwd_pwd_mismatch', '两次输入的密码不一致') });
      return;
    }
    const email: string = this.recoveryEmail.trim();
    if (email.length > 0 && !/^[^@\s]+@[^@\s]+$/.test(email)) {
      this.getUIContext().getPromptAction().showToast({ message: this.rs('setpwd_email_invalid', '请输入有效的恢复邮箱地址') });
      return;
    }
    this.busy = true;
    try {
      await TDLibService.getInstance().setPassword(this.oldPwd, this.newPwd, this.hint);
      // 密码已启用: 同步状态 (后续邮箱确认/邮箱失败分支面板保持打开, 提示区不再恒显"未开启")
      this.hasPassword = true;
      if (email.length > 0) {
        try {
          // setPassword 后 newPwd 即当前密码; 新邮箱需确认时 TDLib 不抛 EMAIL_UNCONFIRMED, 成功返回并以
          // passwordState.recovery_email_address_code_info 透出待确认状态, 需重新拉取状态判断
          await TDLibService.getInstance().setRecoveryEmailAddress(this.newPwd, email);
          const st = await TDLibService.getInstance().getPasswordState();
          const info = st['recovery_email_address_code_info'] as Record<string, Object> | null | undefined;
          if (info != null) {
            // 进入确认流程: 未确认不标记已设置, 面板保持打开等待输入验证码
            this.emailPendingConfirm = true;
            this.hasRecoveryEmail = (st['has_recovery_email_address'] as boolean) ?? false;
            this.recoveryPattern = String(info['email_address_pattern'] ?? '');
            this.oldPwd = this.newPwd; // 密码已启用, 取消确认后再次保存可直接复用当前密码
            this.editingRecovery = false;
            this.recoveryEmail = '';
            this.getUIContext().getPromptAction().showToast({ message: this.rs('setpwd_code_sent_old', '验证码已发送至恢复邮箱，请输入验证码完成确认') });
            return;
          }
          this.hasRecoveryEmail = true;
          this.recoveryPattern = '';
          this.editingRecovery = false;
          this.recoveryEmail = '';
        } catch (e) {
          // setPassword 已成功 → newPwd 即当前密码: 失败分支先同步 oldPwd,
          // 重试保存邮箱时不再误提示"请输入当前密码" (26-feature-settings.md:163)
          this.oldPwd = this.newPwd;
          const err = e as Record<string, Object>;
          const msg: string = String(err['message'] ?? this.rs('setpwd_email_set_failed', '恢复邮箱设置失败'));
          if (msg.includes('EMAIL_UNCONFIRMED')) {
            // 兼容旧 TDLib: 确认需求以 EMAIL_UNCONFIRMED 错误透出时同样进入待确认流程
            this.emailPendingConfirm = true;
            this.hasRecoveryEmail = false;
            this.editingRecovery = false;
            this.recoveryEmail = '';
            this.getUIContext().getPromptAction().showToast({ message: this.rs('setpwd_code_sent_old', '验证码已发送至恢复邮箱，请输入验证码完成确认') });
            return;
          }
          this.getUIContext().getPromptAction().showToast({ message: this.rs('setpwd_pwd_saved_email_pending', '密码已保存，恢复邮箱未生效: ') + this.localizePwdError(msg) });
          // 邮箱设置失败不关面板: 密码已生效, 留在面板便于重试邮箱或手动关闭
          return;
        }
      }
      this.getUIContext().getPromptAction().showToast({ message: this.rs('setpwd_enabled', '两步验证已启用') });
      this.onClose();
    } catch (e) {
      const err = e as Record<string, Object>;
      const msg: string = String(err['message'] ?? this.rs('setting_failed', '设置失败'));
      this.getUIContext().getPromptAction().showToast({ message: this.localizePwdError(msg) });
    } finally {
      this.busy = false;
    }
  }

  
  private async doDisable(): Promise<void> {
    if (this.oldPwd.length === 0) {
      this.getUIContext().getPromptAction().showToast({ message: this.rs('enter_current_password', '请输入当前密码') });
      return;
    }
    // 鸿蒙 API: showDialog 二次确认 (关闭两步验证不可逆) — res.index 为 buttons 下标 (取消=0/关闭=1), 仅 index===1 执行;
    // 点遮罩/系统返回关闭对话框时 promise 以 reject 结束, 必须 catch 吞掉, 否则抛 unhandled rejection
    this.getUIContext().getPromptAction().showDialog({
      title: this.rs('setpwd_disable', '关闭两步验证'),
      message: this.rs('setpwd_disable_confirm', '确定关闭？之后登录将不再需要密码。'),
      buttons: [
        { text: this.rs('infoact_dialog_cancel', '取消'), color: $r('app.color.pc_text_secondary') },
        { text: this.rs('infoact_close', '关闭'), color: $r('app.color.pc_red') },
      ],
    }).then(async (res: promptAction.ShowDialogSuccessResponse) => {
      if (res.index === 1) {
        this.busy = true;
        try {
          await TDLibService.getInstance().setPassword(this.oldPwd, '', '');
          this.getUIContext().getPromptAction().showToast({ message: this.rs('setpwd_disabled', '两步验证已关闭') });
          this.onClose();
        } catch (e) {
          const err = e as Record<string, Object>;
          const msg: string = String(err['message'] ?? this.rs('infoact_op_failed', '操作失败'));
          this.getUIContext().getPromptAction().showToast({ message: this.localizePwdError(msg) });
        } finally {
          this.busy = false;
        }
      }
    }).catch(() => { /* 忽略: 点遮罩/返回键取消对话框 (reject) */ });
  }

  aboutToAppear(): void {
    this.loadRecoveryState();
  }

  
   /**
   *  未确认的新邮箱以 recovery_email_address_code_info 透出, 重开面板时恢复待确认流程) */
  private async loadRecoveryState(): Promise<void> {
    this.stateLoading = true;
    try {
      const st = await TDLibService.getInstance().getPasswordState();
      this.hasPassword = (st['has_password'] as boolean) ?? false;
      this.hasRecoveryEmail = (st['has_recovery_email_address'] as boolean) ?? false;
      const info = st['recovery_email_address_code_info'] as Record<string, Object> | null | undefined;
      this.recoveryPattern = info ? String(info['email_address_pattern'] ?? '') : '';
      this.emailPendingConfirm = info != null;
    } catch (e) {
      // 读取失败不阻塞面板, 恢复邮箱区按未设置展示
    } finally {
      this.stateLoading = false;
    }
  }

  
  private async doSaveRecovery(): Promise<void> {
    const email: string = this.recoveryEmail.trim();
    if (email.length === 0) {
      this.getUIContext().getPromptAction().showToast({ message: this.rs('setpwd_email_required', '请输入恢复邮箱') });
      return;
    }
    if (!/^[^@\s]+@[^@\s]+$/.test(email)) {
      this.getUIContext().getPromptAction().showToast({ message: this.rs('setpwd_email_format', '请输入有效的邮箱地址') });
      return;
    }
    if (this.oldPwd.length === 0) {
      this.getUIContext().getPromptAction().showToast({ message: this.rs('enter_current_password', '请输入当前密码') });
      return;
    }
    this.recoveryBusy = true;
    try {
      await TDLibService.getInstance().setRecoveryEmailAddress(this.oldPwd, email);
      // 新邮箱需确认时 TDLib 不抛 EMAIL_UNCONFIRMED, 成功返回并以 passwordState.recovery_email_address_code_info 透出待确认状态
      const st = await TDLibService.getInstance().getPasswordState();
      const info = st['recovery_email_address_code_info'] as Record<string, Object> | null | undefined;
      if (info != null) {
        // 未确认不标记已设置: 进入待确认流程, 等待输入邮件验证码
        this.emailPendingConfirm = true;
        this.hasRecoveryEmail = (st['has_recovery_email_address'] as boolean) ?? false;
        this.recoveryPattern = String(info['email_address_pattern'] ?? '');
        this.editingRecovery = false;
        this.recoveryEmail = '';
        this.getUIContext().getPromptAction().showToast({ message: this.rs('setpwd_code_sent_new', '验证码已发送至新邮箱，请输入验证码完成确认') });
        return;
      }
      this.hasRecoveryEmail = true;
      this.recoveryPattern = '';
      this.editingRecovery = false;
      this.recoveryEmail = '';
      this.getUIContext().getPromptAction().showToast({ message: this.rs('setpwd_email_saved', '恢复邮箱已保存') });
    } catch (e) {
      const err = e as Record<string, Object>;
      const msg: string = String(err['message'] ?? this.rs('save_failed_short', '保存失败'));
      if (msg.includes('EMAIL_UNCONFIRMED')) {
        // 兼容旧 TDLib: 确认需求以 EMAIL_UNCONFIRMED 错误透出时同样进入待确认流程
        this.emailPendingConfirm = true;
        this.hasRecoveryEmail = false;
        this.editingRecovery = false;
        this.recoveryEmail = '';
        this.getUIContext().getPromptAction().showToast({ message: this.rs('setpwd_code_sent_new', '验证码已发送至新邮箱，请输入验证码完成确认') });
        return;
      }
      this.getUIContext().getPromptAction().showToast({ message: this.localizePwdError(msg) });
    } finally {
      this.recoveryBusy = false;
    }
  }

  
  private async doClearRecovery(): Promise<void> {
    if (this.oldPwd.length === 0) {
      this.getUIContext().getPromptAction().showToast({ message: this.rs('enter_current_password', '请输入当前密码') });
      return;
    }
    this.recoveryBusy = true;
    try {
      await TDLibService.getInstance().setRecoveryEmailAddress(this.oldPwd, '');
      this.hasRecoveryEmail = false;
      this.recoveryPattern = '';
      this.editingRecovery = false;
      this.recoveryEmail = '';
      this.getUIContext().getPromptAction().showToast({ message: this.rs('setpwd_email_cleared', '已清除恢复邮箱') });
    } catch (e) {
      const err = e as Record<string, Object>;
      const msg: string = String(err['message'] ?? this.rs('setpwd_email_clear_failed', '清除失败'));
      this.getUIContext().getPromptAction().showToast({ message: this.localizePwdError(msg) });
    } finally {
      this.recoveryBusy = false;
    }
  }

  
  private async doConfirmRecovery(): Promise<void> {
    const code: string = this.recoveryCode.trim();
    if (code.length === 0) {
      this.getUIContext().getPromptAction().showToast({ message: this.rs('setpwd_code_required', '请输入邮件验证码') });
      return;
    }
    this.confirmBusy = true;
    try {
      await TDLibService.getInstance().checkRecoveryEmailAddressCode(code);
      const st = await TDLibService.getInstance().getPasswordState();
      const info = st['recovery_email_address_code_info'] as Record<string, Object> | null | undefined;
      if (info != null) {
        this.recoveryCode = '';
        this.getUIContext().getPromptAction().showToast({ message: this.rs('setpwd_code_invalid', '验证码错误或已过期，请重试') });
        return;
      }
      this.hasRecoveryEmail = (st['has_recovery_email_address'] as boolean) ?? true;
      this.recoveryPattern = '';
      this.emailPendingConfirm = false;
      this.recoveryCode = '';
      this.editingRecovery = false;
      this.recoveryEmail = '';
      this.getUIContext().getPromptAction().showToast({ message: this.rs('setpwd_email_confirmed', '恢复邮箱已确认') });
    } catch (e) {
      const err = e as Record<string, Object>;
      const msg: string = String(err['message'] ?? this.rs('setpwd_confirm_failed', '确认失败'));
      this.getUIContext().getPromptAction().showToast({ message: this.localizePwdError(msg) });
    } finally {
      this.confirmBusy = false;
    }
  }

  
   /**
   *  对齐 account.cancelPasswordEmail), 避免 unconfirmed 残留重开面板死循环回待确认; 失败仅 toast, 保持待确认态 */
  private async cancelRecoveryConfirm(): Promise<void> {
    try {
      await TDLibService.getInstance().cancelRecoveryEmailAddressVerification();
      this.emailPendingConfirm = false;
      this.recoveryCode = '';
      this.recoveryPattern = '';
      this.editingRecovery = false;
      this.recoveryEmail = '';
    } catch (e) {
      const err = e as Record<string, Object>;
      const msg: string = String(err['message'] ?? this.rs('setpwd_cancel_failed', '取消确认失败'));
      this.getUIContext().getPromptAction().showToast({ message: this.localizePwdError(msg) });
    }
  }

  
  private toggleRecoveryEditing(editing: boolean): void {
    this.editingRecovery = editing;
    this.recoveryEmail = '';
  }

  build() {
    Stack() {
      // 遮罩
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor($r('app.color.pc_overlay'))
        .onClick(() => { this.onClose(); })

      // 卡片 (内容包 Scroll: 小窗/键盘弹出时约 500vp 内容可滚动, 底部按钮不被裁)
      Column() {
        Scroll() {
          Column() {
            Text(this.rs('login_password', '两步验证'))
              .fontSize(16)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('app.color.pc_text'))

            Text(this.hasPassword ? this.rs('setpwd_current_pwd_note', '当前已开启两步验证，修改或关闭需填写当前密码。') : this.rs('setpwd_enable_note', '开启后，登录新设备需要输入密码。'))
              .fontSize(12)
              .fontColor($r('app.color.pc_text_hint'))
              .margin({ top: 6 })

        Text(this.rs('setpwd_current_pwd', '当前密码（已设置时必填）'))
          .fontSize(12)
          .fontColor($r('app.color.pc_text_hint'))
          .width('100%')
          .margin({ top: 14 })
        TextInput({ text: this.oldPwd, placeholder: this.rs('setpwd_empty_first_time', '留空表示首次设置') })
          .width('100%')
          .height(36)
          .fontSize(13)
          .margin({ top: 4 })
          .type(InputType.Password)
          .onChange((v: string) => { this.oldPwd = v; })

        Text(this.rs('setpwd_new_pwd', '新密码'))
          .fontSize(12)
          .fontColor($r('app.color.pc_text_hint'))
          .width('100%')
          .margin({ top: 10 })
        TextInput({ text: this.newPwd, placeholder: this.rs('setpwd_min_1', '至少 1 个字符') })
          .width('100%')
          .height(36)
          .fontSize(13)
          .margin({ top: 4 })
          .type(InputType.Password)
          .onChange((v: string) => { this.newPwd = v; })

        Text(this.rs('setpwd_confirm_pwd', '确认新密码'))
          .fontSize(12)
          .fontColor($r('app.color.pc_text_hint'))
          .width('100%')
          .margin({ top: 10 })
        TextInput({ text: this.confirmPwd, placeholder: this.rs('setpwd_reenter', '再次输入') })
          .width('100%')
          .height(36)
          .fontSize(13)
          .margin({ top: 4 })
          .type(InputType.Password)
          .onChange((v: string) => { this.confirmPwd = v; })

        Text(this.rs('setpwd_hint_label', '密码提示（选填）'))
          .fontSize(12)
          .fontColor($r('app.color.pc_text_hint'))
          .width('100%')
          .margin({ top: 10 })
        TextInput({ text: this.hint, placeholder: this.rs('setpwd_hint_desc', '忘记密码时的提示') })
          .width('100%')
          .height(36)
          .fontSize(13)
          .margin({ top: 4 })
          .onChange((v: string) => { this.hint = v; })

        RecoveryEmailSection({
          stateLoading: this.stateLoading,
          emailPendingConfirm: this.emailPendingConfirm,
          hasRecoveryEmail: this.hasRecoveryEmail,
          recoveryPattern: this.recoveryPattern,
          editingRecovery: this.editingRecovery,
          recoveryBusy: this.recoveryBusy,
          confirmBusy: this.confirmBusy,
          recoveryEmail: this.recoveryEmail,
          recoveryCode: this.recoveryCode,
          onEmailChange: (v: string) => { this.recoveryEmail = v; },
          onCodeChange: (v: string) => { this.recoveryCode = v; },
          onSaveRecovery: () => { this.doSaveRecovery(); },
          onClearRecovery: () => { this.doClearRecovery(); },
          onConfirmRecovery: () => { this.doConfirmRecovery(); },
          onCancelRecovery: () => { this.cancelRecoveryConfirm(); },
          onToggleEditing: (editing: boolean) => { this.toggleRecoveryEditing(editing); }
        })

        Button(this.busy ? this.rs('poll_submitting', '提交中…') : this.rs('contact_save', '保存'))
          .fontSize(14)
          .fontColor(Color.White)
          .backgroundColor($r('app.color.pc_accent'))
          .width('100%')
          .height(38)
          .margin({ top: 16 })
          .enabled(!this.busy && !this.emailPendingConfirm)
          .onClick(() => { this.doSave(); })

        Text(this.rs('setpwd_disable', '关闭两步验证'))
          .fontSize(13)
          .fontColor($r('app.color.pc_red'))
          .margin({ top: 12 })
          .onClick(() => { this.doDisable(); })
          }
          .width('100%')
        }
        .width('100%')
        .layoutWeight(1)
        .scrollBar(BarState.Auto)
      }
      .width('92%')
      .constraintSize({ maxWidth: 400 })
      .padding(20)
      .height('85%')
      .constraintSize({ maxHeight: 640 })
      .backgroundColor($r('app.color.pc_header'))
      .borderRadius(14)
      .shadow({ radius: 32, color: $r('app.color.pc_shadow') })
      .alignItems(HorizontalAlign.Start)
    }
    .width('100%')
    .height('100%')
  }
}
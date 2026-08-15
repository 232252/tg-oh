import { TDLibService } from '@tgoh/core';
import { Session } from '@tgoh/core';
import { AccountManager, AccountInfo } from '@tgoh/core';


 /**
 * 删除账号面板 (tdesktop 隐私设置→Delete my account 语义, R48 A26/26-01)
 * - 强二次确认: 警告"不可恢复" + 原因输入 (可选) + 两步验证密码 (已开启 2FA 时必填)
 * - 成功后参照登出链收尾 (SettingsPanel.doLogout 同序): Session.logout (数据层 dispose +
 *   TDLib 授权清理) → unregister (注册表移除) → 有剩余账号 switchTo 自动切回
 */
@ComponentV2
export struct DeleteAccountPanel {
  /** i18n: 按资源名取文案 (entry 资源库 base 中文/en_US 英文; 缺失回退中文字面量,
   *  动态占位经 %1$d/%1$s 由资源系统替换, 与 SetPasswordPanel.rs 同款) */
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
  // 删除成功且本地收尾完成后回调 (父面板据此关闭整个设置抽屉)
  @Param onDeleted: () => void = () => {};
  @Local reason: string = '';
  @Local password: string = '';
  @Local busy: boolean = false;
  @Local hasPassword: boolean = false;

  aboutToAppear(): void {
    this.refreshPasswordState();
  }

  /** 两步验证状态独立加载 (与 SetPasswordPanel 同模式; 查询失败按"未开启"处理, 不阻塞面板) */
  private async refreshPasswordState(): Promise<void> {
    try {
      const st = await TDLibService.getInstance().getPasswordState();
      this.hasPassword = (st['has_password'] as boolean) ?? false;
    } catch (e) {
      // 查询失败保持默认"未开启"
    }
  }

  private async doDelete(): Promise<void> {
    if (this.busy) return;
    // 已开启 2FA 时必须提供密码 (deleteAccount 密码错误时 TDLib 返回错误, 面板保持打开可重输)
    if (this.hasPassword && this.password.length === 0) {
      this.getUIContext().getPromptAction().showToast({ message: this.rs('delete_account_pwd_required', '请输入两步验证密码') });
      return;
    }
    this.busy = true;
    try {
      await TDLibService.getInstance().deleteAccount(this.reason.trim(), this.password);
    } catch (e) {
      this.busy = false;
      const err = e as Record<string, Object>;
      const msg: string = String(err['message'] ?? this.rs('delete_account_failed', '删除失败'));
      this.getUIContext().getPromptAction().showToast({ message: msg });
      return;
    }
    // 成功收尾: 参照登出链 (SettingsPanel.doLogout 同序) —
    // Session.logout: 数据层 dispose + TDLib logOut (deleteAccount 后客户端已 Closed,
    // logOut 失败由 clearAccountData 回退 close+删库+重建 → WaitPhoneNumber);
    // unregister: 注册表移除 (重启不再恢复该账号); 剩余账号自动切回
    // 收尾链整体 try/finally 兜底: 任一步抛异常不得阻塞 onDeleted (否则 UI 永久"删除中…",
    // busy 恒 true), 且注册表清理必须继续执行, 避免残留已删账号;
    // unregister/switchTo 失败仅告警不阻断 (showToast 为全局提示, 抽屉关闭后仍可见)
    try {
      try {
        await Session.getInstance().logout();
      } catch (e) {
        // 数据层收尾失败仅告警: 客户端已 Closed, 注册表移除仍须继续
        this.getUIContext().getPromptAction().showToast({ message: this.rs('delete_account_finish_failed', '账号已删除，本地收尾失败') });
      }
      try {
        AccountManager.getInstance().unregister(TDLibService.getInstance().getActiveIndex());
      } catch (e) {
        // 注册表移除失败仅告警: 重启可能恢复该账号, 但不阻断 UI 收尾
        this.getUIContext().getPromptAction().showToast({ message: this.rs('delete_account_unregister_failed', '注册表清理失败，重启后可能恢复该账号') });
      }
      const remaining: AccountInfo[] = AccountManager.getInstance().getAccounts()
        .filter((a: AccountInfo): boolean => a.index !== TDLibService.getInstance().getActiveIndex());
      if (remaining.length > 0) {
        try {
          AccountManager.getInstance().switchTo(remaining[0].index);
        } catch (e) {
          // 自动切号失败不阻断: 面板正常关闭, 用户可经账号切换面板手动切换
        }
      }
    } finally {
      this.onDeleted();
    }
  }

  build() {
    Stack() {
      // 遮罩
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor($r('app.color.pc_overlay'))
        .onClick(() => { this.onClose(); })

      // 卡片 (内容包 Scroll: 小窗/键盘弹出时内容可滚动, 底部按钮不被裁)
      Column() {
        Scroll() {
          Column() {
            Text(this.rs('delete_account', '删除账号'))
              .fontSize(16)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('app.color.pc_text'))

            Text(this.rs('delete_account_warn', '删除账号将永久删除您的 Telegram 账号，包括全部消息、联系人和群组，此操作不可恢复。确定继续？'))
              .fontSize(12)
              .fontColor($r('app.color.pc_red'))
              .margin({ top: 6 })

            Text(this.rs('delete_account_reason', '删除原因（可选）'))
              .fontSize(12)
              .fontColor($r('app.color.pc_text_hint'))
              .width('100%')
              .margin({ top: 14 })
            TextInput({ text: this.reason, placeholder: this.rs('delete_account_reason_ph', '告诉我们您离开的原因') })
              .width('100%')
              .height(36)
              .fontSize(13)
              .margin({ top: 4 })
              .onChange((v: string) => { this.reason = v; })

            if (this.hasPassword) {
              Text(this.rs('delete_account_pwd', '两步验证密码'))
                .fontSize(12)
                .fontColor($r('app.color.pc_text_hint'))
                .width('100%')
                .margin({ top: 10 })
              TextInput({ text: this.password, placeholder: '' })
                .width('100%')
                .height(36)
                .fontSize(13)
                .margin({ top: 4 })
                .type(InputType.Password)
                .onChange((v: string) => { this.password = v; })
            }

            Button(this.busy ? this.rs('delete_account_deleting', '删除中…') : this.rs('delete_account_btn', '删除账号'))
              .fontSize(14)
              .fontColor(Color.White)
              .backgroundColor($r('app.color.pc_red'))
              .width('100%')
              .height(38)
              .margin({ top: 16 })
              .enabled(!this.busy)
              .onClick(() => { this.doDelete(); })

            Text(this.rs('cancel', '取消'))
              .fontSize(13)
              .fontColor($r('app.color.pc_text_secondary'))
              .margin({ top: 12 })
              .onClick(() => { this.onClose(); })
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

import { AppConfig } from '@tgoh/core';
import { PinCrypto } from '@tgoh/utils';
import { PCSwitchRow } from '@tgoh/uicomponents';
import { promptAction } from '@kit.ArkUI';


 /**
 * 本地密码锁面板 (阶段D.2)
 * - 设置任意口令 (至少 4 位, PBKDF2 加盐哈希存储, 不存明文; 任意口令替代 4 位 PIN)
 * - 修改口令 (需先验证旧口令)
 * - 关闭口令
 * - 自动锁时长 (1/5/15/60 分钟 / 不自动锁)
 *
 * 启动锁校验已由 pages/Index + LockScreen 接入 (阶段四H.1):
 * 冷启动/后台超时弹锁屏; 生物识别解锁在 LockScreen 集成 (阶段四H.2)。
 */
@ComponentV2
export struct PasscodePanel {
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
  @Local mode: number = 0;  // 0=菜单 1=设置新口令 2=确认新口令 3=验证旧口令
  @Local pendingDisable: boolean = false;  // mode=3 验证通过后为 true → 走关闭密码锁确认流程
  @Local inputPin: string = '';
  @Local newPin: string = '';
  @Local busy: boolean = false;
  
  @Local passcodeOn: boolean = false;
  @Local autoLockMinutes: number = 5;
  /** 生物识别解锁开关镜像 (41-P3-2, PC passcode/biometrics、安卓 useFingerprintLock 对标) */
  @Local useBioUnlock: boolean = true;

  aboutToAppear(): void {
    const c = AppConfig.getInstance();
    this.passcodeOn = c.passcodeHash.length > 0;
    this.autoLockMinutes = c.autoLockMinutes;
    this.useBioUnlock = c.useBioUnlock;
  }

  private autoLockOptions: number[] = [0, 1, 5, 15, 60];

  private autoLockLabel(m: number): string {
    if (m === 0) return this.rs('passcode_no_lock', '不自动锁定');
    if (m === 1) return this.rs('infoact_1m', '1 分钟');
    if (m === 60) return this.rs('duration_1h', '1 小时');
    return m + this.rs('infoact_minutes_suffix', ' 分钟');
  }

  private async submitPin(): Promise<void> {
    if (this.mode !== 3 && this.inputPin.length < 4) {
      // 鸿蒙 API: getPromptAction().showToast — 轻提示 (无返回值; 用于输入校验失败即时反馈)
      this.getUIContext().getPromptAction().showToast({ message: this.rs('passcode_min_4', '密码长度至少 4 位') });
      return;
    }
    if (this.mode === 3 && this.inputPin.length === 0) {
      this.getUIContext().getPromptAction().showToast({ message: this.rs('enter_current_password', '请输入当前密码') });
      return;
    }
    this.busy = true;
    try {
      if (this.mode === 3) {
        // 验证旧口令 (与 LockScreen 解锁同一套校验), 通过后才允许后续操作
        const cfg = AppConfig.getInstance();
        const res = await PinCrypto.verify(this.inputPin, cfg.passcodeHash);
        if (res.ok) {
          if (res.legacy) {
            // 旧格式哈希验证成功后自动升级为 PBKDF2 加盐 → 写入资产库
            // (失败自愈: 内存仍持旧值, 下次启动 loadPasscodeFromAsset 重试迁移)
            cfg.setPasscodeHash(await PinCrypto.makeStoredHash(this.inputPin)).catch(() => {});
          }
          cfg.save().catch(() => {});
          this.inputPin = '';
          if (this.pendingDisable) {
            this.showDisableConfirm();
          } else {
            this.mode = 1;
          }
        } else {
          this.getUIContext().getPromptAction().showToast({ message: this.rs('passcode_wrong', '密码错误') });
          this.inputPin = '';
        }
      } else if (this.mode === 1) {
        // 设置新口令第一步: 记录, 进入确认
        this.newPin = this.inputPin;
        this.inputPin = '';
        this.mode = 2;
      } else if (this.mode === 2) {
        // 确认新口令
        if (this.inputPin !== this.newPin) {
          this.getUIContext().getPromptAction().showToast({ message: this.rs('passcode_mismatch', '两次输入不一致') });
          this.inputPin = '';
          this.mode = 1;
          this.newPin = '';
          return;
        }
        const cfg = AppConfig.getInstance();
        // 41-P3-1: 新口令与旧口令相同拦截 (PC lng_passcode_is_same 对标);
        // 未开启密码锁时 passcodeHash 为空, verify 恒 false, 天然放行
        const same = await PinCrypto.verify(this.newPin, cfg.passcodeHash);
        if (same.ok) {
          this.getUIContext().getPromptAction().showToast({ message: this.rs('passcode_is_same', '新密码与旧密码相同') });
          this.newPin = '';
          this.inputPin = '';
          this.mode = 1;
          return;
        }
        const hash = await PinCrypto.makeStoredHash(this.newPin);   // PBKDF2 加盐
        const oldHash = cfg.passcodeHash;
        const oldAttempts = cfg.pinWrongAttempts;
        const oldLockUntil = cfg.pinLockUntil;
        cfg.pinWrongAttempts = 0;
        cfg.pinLockUntil = 0;
        try {
          // 27-2: 先写资产库 (成功才改内存镜像), 失败即抛 → 下方回滚;
          // save() 仅落盘尝试计数/锁止时间 (passcodeHash 不再走 preferences)
          await cfg.setPasscodeHash(hash);
          await cfg.save();
        } catch (e) {
          // 保存失败: 回滚内存值, 保持原状态 (否则 UI 显示已开启但重启后失效)
          cfg.passcodeHash = oldHash;
          cfg.pinWrongAttempts = oldAttempts;
          cfg.pinLockUntil = oldLockUntil;
          this.getUIContext().getPromptAction().showToast({ message: this.rs('save_failed_retry', '保存失败，请重试') });
          this.newPin = '';
          this.inputPin = '';
          this.mode = 1;
          return;
        }
        this.passcodeOn = true;  // 同步状态镜像 → UI 刷新
        this.getUIContext().getPromptAction().showToast({ message: this.rs('passcode_enabled_toast', '密码锁已开启') });
        this.newPin = '';
        this.inputPin = '';
        this.mode = 0;
      }
    } finally {
      this.busy = false;
    }
  }

  
  private showDisableConfirm(): void {
    // 鸿蒙 API: getPromptAction().showDialog — 系统确认对话框 (res.index 按钮下标, 本项目约定
    // 下标 1=确认操作; 外点取消 → reject, 此处未接 catch 依赖 then 分支幂等, 官方语义)
    this.getUIContext().getPromptAction().showDialog({
      title: this.rs('passcode_disable', '关闭密码锁'),
      message: this.rs('passcode_disable_confirm', '确定要关闭密码锁吗？关闭后进入应用不再需要密码。'),
      buttons: [
        { text: this.rs('infoact_dialog_cancel', '取消'), color: $r('app.color.pc_text_secondary') },
        { text: this.rs('infoact_close', '关闭'), color: $r('app.color.pc_red') },
      ],
    }).then((res: promptAction.ShowDialogSuccessResponse) => {
      if (res.index === 1) {
        this.disablePasscode();
      } else {
        this.mode = 0;
        this.pendingDisable = false;
      }
    });
  }

  private async disablePasscode(): Promise<void> {
    const cfg = AppConfig.getInstance();
    const oldHash = cfg.passcodeHash;
    try {
      // 27-2: 资产库删除成功才清内存镜像; 失败抛 → 回滚 (口令实际仍有效)
      await cfg.clearPasscodeHash();
    } catch (e) {
      // 保存失败: 回滚内存镜像, 保持开启状态 (否则 UI 显示已关闭但下次启动仍锁屏)
      cfg.passcodeHash = oldHash;
      this.getUIContext().getPromptAction().showToast({ message: this.rs('save_failed_retry', '保存失败，请重试') });
      return;
    }
    this.passcodeOn = false;  // 同步状态镜像 → UI 刷新
    this.pendingDisable = false;
    this.inputPin = '';
    this.mode = 0;
    this.getUIContext().getPromptAction().showToast({ message: this.rs('passcode_disabled', '密码锁已关闭') });
  }

  private async selectAutoLock(m: number): Promise<void> {
    const cfg = AppConfig.getInstance();
    const oldMinutes = cfg.autoLockMinutes;
    cfg.autoLockMinutes = m;
    try {
      await cfg.save();
    } catch (e) {
      // 保存失败: 回滚内存镜像, 勾选态不变
      cfg.autoLockMinutes = oldMinutes;
      this.getUIContext().getPromptAction().showToast({ message: this.rs('save_failed_retry', '保存失败，请重试') });
      return;
    }
    this.autoLockMinutes = m;  // 同步状态镜像 → 勾选态刷新
  }

  private async selectBioUnlock(v: boolean): Promise<void> {
    const cfg = AppConfig.getInstance();
    const old = cfg.useBioUnlock;
    cfg.useBioUnlock = v;
    try {
      await cfg.save();
    } catch (e) {
      // 保存失败: 回滚内存镜像, 开关态不变
      cfg.useBioUnlock = old;
      this.getUIContext().getPromptAction().showToast({ message: this.rs('save_failed_retry', '保存失败，请重试') });
      return;
    }
    this.useBioUnlock = v;  // 同步状态镜像 → 开关态刷新
  }

  build() {
    Column() {
      // 顶栏
      Row() {
        if (this.mode !== 0) {
          Text('‹')
            .fontSize(20)
            .fontColor($r('app.color.pc_accent'))
            .width(36)
            .onClick(() => {
              if (this.busy) return;  // 验证/保存进行中禁止返回, 防异步回调错乱
              this.mode = 0; this.inputPin = ''; this.newPin = ''; this.pendingDisable = false;
            })
            .accessibilityText(this.rs('back', '返回'))
        }
        Text(this.rs('passcode', '密码锁'))
          .fontSize(16)
          .fontWeight(FontWeight.Medium)
          .layoutWeight(1)
        Text('✕')
          .fontSize(18)
          .fontColor($r('app.color.pc_text_secondary'))
          .onClick(() => { this.onClose(); })
          .accessibilityText(this.rs('infoact_close', '关闭'))
      }
      .width('100%')
      .height(52)
      .padding({ left: 16, right: 16 })

      if (this.mode === 0) {
        // ===== 菜单 =====
        Scroll() {
          Column() {
            // 开启/修改密码
            Row() {
              Column() {
                Text(this.passcodeOn ? this.rs('passcode_change', '修改密码') : this.rs('passcode_enable', '开启密码锁'))
                  .fontSize(15)
                  .fontColor($r('app.color.pc_text'))
                Text(this.rs('passcode_any_hint', '任意口令 (至少 4 位)'))
                  .fontSize(12)
                  .fontColor($r('app.color.pc_text_hint'))
                  .margin({ top: 2 })
              }
              .alignItems(HorizontalAlign.Start)
              .layoutWeight(1)
              Text('›')
                .fontSize(18)
                .fontColor($r('app.color.pc_text_hint'))
            }
            .width('100%')
            .height(56)
            .padding({ left: 16, right: 16 })
            .onClick(() => {
              // 未开启时直接设置新口令 (跳过旧口令验证, 否则空 hash 恒验证失败死锁);
              // 已开启时修改密码需先验证当前密码
              if (this.passcodeOn) {
                this.mode = 3;
              } else {
                this.mode = 1;
              }
              this.pendingDisable = false;
            })
            Divider().color($r('app.color.pc_divider'))

            // 关闭密码锁 (仅已开启时显示)
            if (this.passcodeOn) {
              Row() {
                Text(this.rs('passcode_disable', '关闭密码锁'))
                  .fontSize(15)
                  .fontColor($r('app.color.pc_red'))
                  .layoutWeight(1)
              }
              .width('100%')
              .height(48)
              .padding({ left: 16, right: 16 })
              .onClick(() => { this.mode = 3; this.pendingDisable = true; })
              Divider().color($r('app.color.pc_divider'))
              // 生物识别解锁开关 (41-P3-2: PC passcode/biometrics、安卓 useFingerprintLock 对标;
              // 仅已开启密码锁时显示, 无锁则无从生物解锁)
              PCSwitchRow({
                label: this.rs('passcode_bio_unlock', '生物识别解锁'),
                desc: this.rs('passcode_bio_unlock_desc', '使用指纹或面容解锁'),
                isOn: this.useBioUnlock,
                onChange: (v: boolean) => { this.selectBioUnlock(v); }
              })
              Divider().color($r('app.color.pc_divider'))
            }

            // 自动锁时长
            Text(this.rs('passcode_auto_lock', '自动锁定'))
              .fontSize(12)
              .fontColor($r('app.color.pc_text_secondary'))
              .width('100%')
              .margin({ left: 16, top: 16, bottom: 4 })
            ForEach(this.autoLockOptions, (m: number, idx: number) => {
              Row() {
                Text(this.autoLockLabel(m))
                  .fontSize(15)
                  .fontColor($r('app.color.pc_text'))
                  .layoutWeight(1)
                if (this.autoLockMinutes === m) {
                  Text('✓')
                    .fontSize(16)
                    .fontColor($r('app.color.pc_accent'))
                }
              }
              .width('100%')
              .height(48)
              .padding({ left: 16, right: 16 })
              .onClick(() => { this.selectAutoLock(m); })
              // 末行不渲染尾分隔线 (菜单底缘多余横线)
              if (idx < this.autoLockOptions.length - 1) {
                Divider().color($r('app.color.pc_divider'))
              }
            }, (m: number) => String(m))
          }
          .width('100%')
        }
        .layoutWeight(1)
        .scrollBar(BarState.Auto)
      } else {
        // ===== 口令输入 =====
        Column() {
          Text(this.mode === 3 ? this.rs('enter_current_password', '请输入当前密码') : (this.mode === 1 ? this.rs('passcode_new_hint', '请输入新密码 (至少 4 位)') : this.rs('passcode_new_again', '请再次输入新密码')))
            .fontSize(14)
            .fontColor($r('app.color.pc_text_secondary'))
            .margin({ top: 40, bottom: 24 })

          // 密码输入框 (任意口令, 不再限制 4 位数字)
          TextInput({ text: this.inputPin, placeholder: this.mode === 3 ? this.rs('passcode_current', '当前密码') : this.mode === 1 ? this.rs('passcode_set_new', '设置新密码') : this.rs('passcode_confirm_new', '再次输入新密码') })
            .width('80%')
            .height(40)
            .fontSize(14)
            .type(InputType.Password)
            .backgroundColor($r('app.color.pc_input_bg'))
            .fontColor($r('app.color.pc_text'))
            .placeholderColor($r('app.color.pc_text_hint'))
            .onChange((v: string) => { this.inputPin = v; })
            .onSubmit(() => { this.submitPin(); })

          Button(this.busy ? this.rs('contact_saving', '保存中…') : this.rs('confirm', '确认'))
            .fontSize(14)
            .fontColor(Color.White)
            .backgroundColor($r('app.color.pc_accent'))
            .width('80%')
            .height(38)
            .margin({ top: 24 })
            .enabled(!this.busy)
            .onClick(() => { this.submitPin(); })
        }
        .width('100%')
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Center)
      }
    }
    .width('92%')
    .constraintSize({ maxWidth: 440 })
    .height('85%')
    .constraintSize({ maxHeight: 640 })
    .backgroundColor($r('app.color.pc_header'))
    .borderRadius(12)
    .shadow({ radius: 32, color: $r('app.color.pc_shadow') })
    .clip(true)
  }
}
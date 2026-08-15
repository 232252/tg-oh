import { AppConfig, rs } from '@tgoh/core';
import { promptAction, window } from '@kit.ArkUI';
import { common } from '@kit.AbilityKit';
import { PinCrypto } from '@tgoh/utils';
import { Session } from '@tgoh/core';
import { userAuth } from '@kit.UserAuthenticationKit';
// 41-5: 生物识别挑战值随机源 (createRandom API 9+, 兼容 API 22 起所有设备)
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { SYM_LOCK } from '../common/PCSymbols';

/**
 * 启动/后台密码锁屏 (阶段四H.1+H.2)
 * - 冷启动: passcodeHash 非空即锁 (Index 接入)
 * - 后台回来: 离开时长 ≥ autoLockMinutes 由 EntryAbility 广播 LockNeeded 触发
 * - 解锁方式: 任意口令 (创建端 PasscodePanel 限制至少 4 位; 解锁侧不限制长度,
 *   短口令直接提交校验失败并计入错误退避 — 与实现一致) + 生物识别 (指纹/面容, userAuth Kit)
 * - 连续错误 5 次起指数退避锁定 (30s→60s→120s→240s, 上限 300s), 防暴力尝试
 *   (R29 41-11: 原固定 30s 无退避; 计数跨锁定累计, 解锁成功清零)
 * - R23 41-9: 横竖屏适配 — window 窗口尺寸监听 (getLastWindow + on('windowSizeChange'),
 *   范式同 TGSidebarHeader/PCStatusBar; 本 SDK 无 onWindowSizeChange 组件属性), 键盘/输入框/按钮宽度
 *   按窗口自适应 (kbdW 上限 320vp), 竖屏居中; 横屏 (winW>winH) 压缩上下留白并
 *   整体包 Scroll, 内容超高可滚动 (短高横屏不裁切)
 * - R23 42a-4: 全部 UI 文案经 rs() 取词 (entry 资源库 base 中文/en_US 英文,
 *   缺失回退中文字面量; 新 key 入 entry + uicomponents 模块 resources)
 */
@ComponentV2
export struct LockScreen {
  @Param onUnlock: () => void = () => {};
  @Local inputPin: string = '';
  @Local busy: boolean = false;
  @Local bioAvailable: boolean = false;
  /** 密码明文/密文切换 */
  @Local showPin: boolean = false;
  /** 生物识别进行中 (防重入) */
  @Local bioAuthing: boolean = false;
  /** 生物识别失败冷却截止时间 (ms) */
  private bioCooldownUntil: number = 0;
  private destroyed: boolean = false;
  /** 可用的生物识别类型 (UserAuthType 值; 默认指纹 — detectBio 探测后按实机覆盖) */
  @Local bioType: number = userAuth.UserAuthType.FINGERPRINT;
  /** 检测到的可用信任等级 (tryBioLevel 设置, startBioAuth 消费)。
   * 修复原硬编码 ATL4 导致 ATL3-only 设备认证必失败的 bug。 */
  private bioLevel: number = 0;
  /** 当前生物识别认证实例 (startBioAuth 记录, aboutToDisappear 时 off 防泄漏) */
  private bioInst: userAuth.UserAuthInstance | null = null;
  /** 数字键盘 1-9 三行布局 (阶段PC_46; keyTap: -1=退格, -2=清除) */
  private keyRows: Array<Array<number>> = [[1, 2, 3], [4, 5, 6], [7, 8, 9]];
  /** R23 41-9: 窗口尺寸 (vp, windowSizeChange 回调; 0=尚未回调, 按竖屏默认布局) */
  @Local winW: number = 0;
  @Local winH: number = 0;
  /** 窗口尺寸监听句柄 (aboutToDisappear 解除; off 必须带同引用, 防误清同窗其他监听 — ARKUI_API_USAGE L10) */
  private winRef: window.Window | undefined = undefined;
  /** 窗口尺寸回调固定引用 (window.Size 单位为 px, 转 vp 后写入 winW/winH) */
  private sizeCb: (sz: window.Size) => void = (sz: window.Size) => {
    if (this.destroyed) return;
    this.winW = this.getUIContext().px2vp(sz.width);
    this.winH = this.getUIContext().px2vp(sz.height);
  };

  /** R23 41-9: 横屏判定 (窗口宽>高; 未收到回调前按竖屏) */
  private isLandscape(): boolean {
    return this.winH > 0 && this.winW > this.winH;
  }

  /** R23 41-9: 锁屏内容区宽度 (输入行/解锁按钮/键盘行共用; 窗口宽自适应, 上限 320vp) */
  private kbdW(): number {
    const w = this.winW > 0 ? this.winW : 360;
    return Math.min(320, Math.max(224, w - 64));
  }

  /** R23 41-9: 单个数字键宽度 (两处间距摊分后均分; 横屏间距 6+6, 竖屏 10+10, 按实际间距计算防键区与输入行/按钮错位) */
  private keyW(): number {
    return (this.kbdW() - (this.isLandscape() ? 12 : 20)) / 3;
  }

  /** R23 41-9: 顶部锁图标留白 (横屏压缩) */
  private topPad(): number {
    return this.isLandscape() ? 20 : 60;
  }

  aboutToAppear(): void {
    this.detectBio();
    this.bindWindowSize();
  }

  aboutToDisappear(): void {
    this.destroyed = true;
    if (this.winRef !== undefined) {
      try {
        this.winRef.off('windowSizeChange', this.sizeCb);
      } catch (e) {
        // 监听解除失败: 忽略
      }
      this.winRef = undefined;
    }
    if (this.bioInst !== null) {
      this.bioInst.off('result');
      this.bioInst = null;
    }
  }

  /** R23 41-9: 注册窗口尺寸监听 (旋转/分屏 → winW/winH 刷新自适应布局; getLastWindow
   *  异步, destroyed 守卫防销毁后注册; 取窗/注册失败保持默认竖屏布局 — 范式同 TGSidebarHeader/PCStatusBar) */
  private bindWindowSize(): void {
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      window.getLastWindow(ctx).then((win: window.Window) => {
        if (this.destroyed) return;
        this.winRef = win;
        try {
          win.on('windowSizeChange', this.sizeCb);
        } catch (e) {
          // 监听注册失败: 保持默认布局
        }
      }).catch(() => {
        // 取窗失败: 保持默认竖屏布局
      });
    } catch (e) {
      // 取窗失败: 保持默认竖屏布局
    }
  }

  /** 探测生物识别可用性: 指纹优先, 面容兜底 (阶段四H.2) */
  private detectBio(): void {
    if (this.tryBioLevel(userAuth.UserAuthType.FINGERPRINT)) {
      this.bioType = userAuth.UserAuthType.FINGERPRINT;
      this.bioAvailable = true;
      return;
    }
    if (this.tryBioLevel(userAuth.UserAuthType.FACE)) {
      this.bioType = userAuth.UserAuthType.FACE;
      this.bioAvailable = true;
    }
  }

  private tryBioLevel(t: userAuth.UserAuthType): boolean {
    try {
      // getAvailableStatus: 官方语义 — 同步探测认证方式+信任等级是否可用, 不可用抛异常 (非返回 false);
      // 捕获后 ATL4→ATL3 降级重试, 禁硬编码信任等级 (kit-userauth.md §1)
      userAuth.getAvailableStatus(t, userAuth.AuthTrustLevel.ATL4);
      this.bioLevel = userAuth.AuthTrustLevel.ATL4;   // 记录检测到的等级
      return true;
    } catch (e) {
      // 高安全等级不支持时降一级再试
    }
    try {
      userAuth.getAvailableStatus(t, userAuth.AuthTrustLevel.ATL3);
      this.bioLevel = userAuth.AuthTrustLevel.ATL3;   // 记录降级后的等级
      return true;
    } catch (e) {
      return false;
    }
  }

  /** 拉起系统生物识别 (阶段四H.2); 防重入 + 失败 5s 冷却 */
  private async startBioAuth(): Promise<void> {
    if (this.bioAuthing || this.destroyed) return;
    const now = Date.now();
    if (now < this.bioCooldownUntil) {
      this.getUIContext().getPromptAction().showToast({ message: rs('lock_bio_retry_later', '验证失败，请稍后再试') });
      return;
    }
    this.bioAuthing = true;
    try {
      // 41-5: challenge 必须为非空随机值 — userAuth 官方建议认证挑战用 32B 随机数,
      // 空数组 (Uint8Array(0)) 在部分版本/机型上会被拒绝导致生物识别不可用
      // cryptoFramework.createRandom() 创建随机源 (API 9+); generateRandom(len) 异步生成随机字节
      let challenge = new Uint8Array(0);
      try {
        const rand = cryptoFramework.createRandom();
        const blob = await rand.generateRandom(32);
        challenge = blob.data;
      } catch (e) {
        // 随机源异常时兜底空数组 (与修复前行为一致, 可用性优先)
      }
      const types: userAuth.UserAuthType[] =
        this.bioType === userAuth.UserAuthType.FACE
          ? [userAuth.UserAuthType.FACE]
          : [userAuth.UserAuthType.FINGERPRINT];
      const param: userAuth.AuthParam = {
        challenge: challenge,
        authType: types,
        // 用检测到的等级 (ATL4 优先, ATL3 兜底), 而非硬编码 ATL4
        authTrustLevel: this.bioLevel > 0 ? this.bioLevel : userAuth.AuthTrustLevel.ATL4,
      };
      const widget: userAuth.WidgetParam = {
        title: rs('lock_bio_title', '解锁 TGOH'),
      };
      const inst = userAuth.getUserAuthInstance(param, widget);
      this.bioInst = inst;   // 记录实例, aboutToDisappear 时 off 防泄漏
      // IAuthCallback 为对象接口 { onResult(result) } (非函数回调)
      const cb: userAuth.IAuthCallback = {
        onResult: (result: userAuth.UserAuthResult): void => {
          this.bioAuthing = false;
          if (this.destroyed) return;
          if (result.result === userAuth.UserAuthResultCode.SUCCESS) {
            this.onUnlock();
          } else {
            this.bioCooldownUntil = Date.now() + 5000;
            this.getUIContext().getPromptAction().showToast({ message: rs('lock_bio_failed_hint', '验证未通过, 请输入密码') });
          }
        }
      };
      inst.on('result', cb);
      inst.start();
    } catch (e) {
      this.bioAuthing = false;
      this.getUIContext().getPromptAction().showToast({ message: rs('lock_bio_unavailable', '生物识别不可用') });
    }
  }

  /** 数字键盘点击: 追加数字, -1 退格, -2 清除 (阶段PC_46) */
  private keyTap(key: number): void {
    if (this.busy) return;
    if (key === -2) {
      this.inputPin = '';
    } else if (key === -1) {
      this.inputPin = this.inputPin.substring(0, this.inputPin.length - 1);
    } else {
      this.inputPin += key.toString();
    }
  }

  private async submitPin(): Promise<void> {
    if (this.inputPin.length === 0 || this.busy) return;
    // 暴力破解退避 —— 锁定期间拒绝校验
    const cfg = AppConfig.getInstance();
    const nowSec = Math.floor(Date.now() / 1000);
    if (cfg.pinLockUntil > nowSec) {
      this.getUIContext().getPromptAction().showToast({ message: rs('lock_too_many_retry', '错误次数过多，请 %1$d 秒后再试', cfg.pinLockUntil - nowSec) });
      this.inputPin = '';
      return;
    }
    this.busy = true;
    try {
      const res = await PinCrypto.verify(this.inputPin, cfg.passcodeHash);
      if (res.ok) {
        cfg.pinWrongAttempts = 0;
        cfg.pinLockUntil = 0;
        if (res.legacy) {
          // 旧格式哈希解锁成功后自动升级为 PBKDF2 加盐 → 写入资产库
          // (失败自愈: 内存仍持旧值, 下次启动 loadPasscodeFromAsset 重试迁移)
          cfg.setPasscodeHash(await PinCrypto.makeStoredHash(this.inputPin)).catch(() => {});
        }
        cfg.save().catch(() => {});
        this.onUnlock();
      } else {
        // R29 41-11 (R28-L3 A 档): 指数退避 — 连续错误 ≥5 次锁定, 时长按累计次数递增
        // (5→30s, 6→60s, 7→120s, 8→240s, ≥9→300s 封顶; 跨锁定不重置计数, 解锁成功
        // 才清零 — 与安卓 passcodeRetryInMs 语义对齐: 越错锁越久, 防暴力破解)
        const attempts = cfg.pinWrongAttempts + 1;
        if (attempts >= 5) {
          const lockSecs = Math.min(300, 30 * Math.pow(2, attempts - 5));
          cfg.pinWrongAttempts = attempts;
          cfg.pinLockUntil = nowSec + lockSecs;
          this.getUIContext().getPromptAction().showToast({ message: rs('lock_locked_secs', '错误次数过多，锁定 %1$d 秒', lockSecs) });
        } else {
          cfg.pinWrongAttempts = attempts;
          this.getUIContext().getPromptAction().showToast({ message: rs('lock_wrong_pin', '密码错误') });
        }
        cfg.save().catch(() => {});
        this.inputPin = '';
      }
    } finally {
      this.busy = false;
    }
  }

  /** 密码遗忘时的退出兜底 —— 确认后清数据层, 授权状态变 Closed
   *  由 Index 的 onAuthState 分发自动回到 LoginScreen (无需额外事件)。 */
  private confirmLogout(): void {
    // showDialog: 官方语义 — Promise 化: res.index = 被点按钮在 buttons 数组的下标 (0 起),
    // 本组件约定 [取消,退出] → index===1 即确认 (同 PCConfirmDialog 口径, kit-arkui.md §4.3)
    this.getUIContext().getPromptAction().showDialog({
      title: rs('logout', '退出登录'),
      message: rs('lock_logout_confirm', '确定要退出当前账号吗？退出后需重新登录。'),
      buttons: [
        { text: rs('cancel', '取消'), color: $r('app.color.pc_text_secondary') },
        { text: rs('logout_confirm', '退出'), color: $r('app.color.pc_red') },
      ],
    }).then((res: promptAction.ShowDialogSuccessResponse) => {
      if (res.index === 1) {
        Session.getInstance().logout();
      }
    });
  }

  build() {
    // R23 41-9: 整体包 Scroll — 横屏短高时内容超高可滚动; constraintSize(minHeight:100%)
    // 保证内容不足一屏时仍垂直居中 (justifyContent Center 生效)
    Scroll() {
      Column() {
        SymbolGlyph(SYM_LOCK)
          .fontSize(40)
          .margin({ top: this.topPad(), bottom: this.isLandscape() ? 8 : 12 })
        Text('TGOH')
          .fontSize(20)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.pc_text'))
        Text(rs('lock_enter_pin_hint', '请输入密码'))
          .fontSize(13)
          .fontColor($r('app.color.pc_text_secondary'))
          .margin({ top: 6, bottom: this.isLandscape() ? 16 : 28 })

        // 密码输入框 (任意口令解锁, 不再限制 4 位数字) + 明文/密文切换
        Row() {
          TextInput({ text: this.inputPin, placeholder: rs('lock_pin_placeholder', '输入密码') })
            .layoutWeight(1)
            .height(40)
            .fontSize(14)
            .type(this.showPin ? InputType.Normal : InputType.Password)
            .backgroundColor($r('app.color.pc_input_bg'))
            .fontColor($r('app.color.pc_text'))
            .placeholderColor($r('app.color.pc_text_hint'))
            .onChange((v: string) => { this.inputPin = v; })
            .onSubmit(() => { this.submitPin(); })
          Text(this.showPin ? rs('lock_hide', '隐藏') : rs('lock_show', '显示'))
            .fontSize(13)
            .fontColor($r('app.color.pc_text_secondary'))
            .margin({ left: 10 })
            .onClick(() => { this.showPin = !this.showPin; })
        }
        .width(this.kbdW())

        // 数字键盘 (阶段PC_46: 0-9 点击输入/退格/清除, 替代纯物理键盘依赖, 与生物识别共存)
        Column({ space: this.isLandscape() ? 6 : 10 }) {
          ForEach(this.keyRows, (row: Array<number>) => {
            Row({ space: this.isLandscape() ? 6 : 10 }) {
              ForEach(row, (k: number) => {
                Text(k.toString())
                  .fontSize(18)
                  .fontWeight(FontWeight.Medium)
                  .fontColor($r('app.color.pc_text'))
                  .width(this.keyW())
                  .height(this.isLandscape() ? 38 : 42)
                  .textAlign(TextAlign.Center)
                  .backgroundColor($r('app.color.pc_input_bg'))
                  .borderRadius(10)
                  .onClick(() => { this.keyTap(k); })
              }, (k: number) => 'k' + k)
            }
          }, (row: Array<number>) => row.join(''))
          // 末行: 清除 / 0 / 退格
          Row({ space: this.isLandscape() ? 6 : 10 }) {
            Text(rs('clear_btn', '清除'))
              .fontSize(13)
              .fontColor($r('app.color.pc_text_secondary'))
              .width(this.keyW())
              .height(this.isLandscape() ? 38 : 42)
              .textAlign(TextAlign.Center)
              .backgroundColor($r('app.color.pc_input_bg'))
              .borderRadius(10)
              .onClick(() => { this.keyTap(-2); })
            Text('0')
              .fontSize(18)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('app.color.pc_text'))
              .width(this.keyW())
              .height(this.isLandscape() ? 38 : 42)
              .textAlign(TextAlign.Center)
              .backgroundColor($r('app.color.pc_input_bg'))
              .borderRadius(10)
              .onClick(() => { this.keyTap(0); })
            Text(rs('lock_backspace', '退格'))
              .fontSize(13)
              .fontColor($r('app.color.pc_text_secondary'))
              .width(this.keyW())
              .height(this.isLandscape() ? 38 : 42)
              .textAlign(TextAlign.Center)
              .backgroundColor($r('app.color.pc_input_bg'))
              .borderRadius(10)
              .onClick(() => { this.keyTap(-1); })
          }
        }
        .margin({ top: this.isLandscape() ? 10 : 16 })

        Button(this.busy ? rs('lock_unlocking', '解锁中…') : rs('lock_unlock', '解锁'))
          .fontSize(14)
          .fontColor(Color.White)
          .backgroundColor($r('app.color.pc_accent'))
          .width(this.kbdW())
          .height(38)
          .margin({ top: this.isLandscape() ? 10 : 16 })
          .enabled(!this.busy)
          .onClick(() => { this.submitPin(); })

        // 生物识别入口 (阶段四H.2: 指纹/面容可用时显示; 41-P3-2: 且设置开关 useBioUnlock
        // 开启才显示 — 隐私敏感用户可在 PasscodePanel 关闭, 仅密码解锁)
        if (this.bioAvailable && AppConfig.getInstance().useBioUnlock) {
          // 图标: 🙂/👆 解锁提示 为图标+文案标签, 保留 (文案经 rs 取词)
          Text(this.bioType === userAuth.UserAuthType.FACE
            ? '🙂 ' + rs('lock_face_unlock', '点击面容解锁')
            : '👆 ' + rs('lock_finger_unlock', '点击指纹解锁'))
            .fontSize(13)
            .fontColor($r('app.color.pc_accent'))
            .margin({ top: this.isLandscape() ? 10 : 16 })
            .onClick(() => { this.startBioAuth(); })
        }

        // 退出登录 (键盘区下方页脚, 密码遗忘时兜底)
        Text(rs('logout', '退出登录'))
          .fontSize(12)
          .fontColor($r('app.color.pc_text_secondary'))
          .margin({ top: this.isLandscape() ? 12 : 24 })
          .onClick(() => {
            this.confirmLogout();
          })
      }
      .width('100%')
      .constraintSize({ minHeight: '100%' })
      .justifyContent(FlexAlign.Center)
      .alignItems(HorizontalAlign.Center)
      .backgroundColor($r('app.color.pc_bg'))
    }
    .width('100%')
    .height('100%')
    .scrollBar(BarState.Off)
  }
}

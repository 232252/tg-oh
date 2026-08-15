import { Session } from '@tgoh/core';
import { TDLibService } from '@tgoh/core';
import { TGUser } from '@tgoh/core';
import { NotificationCenter, TGEvent } from '@tgoh/core';
import { FaceDetectService, ImageUtil } from '@tgoh/core';
import { photoAccessHelper } from '@kit.MediaLibraryKit';
import { image } from '@kit.ImageKit';
import { toFileUri, copyPickerUriToCache } from '@tgoh/utils';
import { PCPageShell, SYM_CAMERA, SYM_CHEVRON_RIGHT, PCSwitchRow, PhotoEditor } from '@tgoh/uicomponents';
import { deviceInfo, pasteboard } from '@kit.BasicServicesKit';
// T1-5 我的二维码 (R55 fix-08 并行新建, 契约: export struct MyQrCodePanel {}; 编译期文件暂缺属预期,
// 导出链由 fix-08 在 @tgoh/uicomponents 补; 调用方零 props 与契约最小面一致)
import { MyQrCodePanel } from '@tgoh/uicomponents';

/** R32 收口: 人脸归一化框 (arkts-no-obj-literals-as-types) */
interface FaceRect {
  x: number;
  y: number;
  w: number;
  h: number;
}


 /**
 * 资料编辑面板 (1:1 参照 Android ChangeNameActivity / ChangeBioActivity / ChangeUsernameActivity)
 * 编辑: 姓 / 名 / 用户名 / 简介 / 头像
 * 全部走 TDLib 真实 API: account.updateProfile / account.updateUsername / setProfilePhoto
 * 骨架收敛: 手写顶栏+Scroll → PCPageShell (mode='close', 默认 scroll 容器)
 */

@ComponentV2
export struct EditProfilePanel {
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
  @Local me: TGUser | undefined = undefined;
  @Local firstName: string = '';
  @Local lastName: string = '';
  @Local username: string = '';
  @Local bio: string = '';
  @Local usernameAvailable: boolean = false;
  @Local usernameChecked: boolean = false;
  @Local busy: boolean = false;
  
  @Local avatarSrc: string = '';
  
  @Local changingPhoto: boolean = false;
  
  @Local showPhotoEditor: boolean = false;
  
  // T1-5 我的二维码面板显示开关 (覆盖层由根 Stack 内 if 渲染, 同 ProxySettingsPanel.qrOverlay 先例;
  // 关闭途径: 点遮罩 (MyQrCodePanel 契约零 props, 无内部回调, 见报告接口协调点))
  @Local showMyQr: boolean = false;
  
  @Local editAvatarPath: string = '';
  
  @Local faceCropRect: FaceRect | undefined = undefined;
  
  @Local phone: string = '';
  
  private originalBio: string = '';
  
  @Local hidePhone: boolean = false;
  
  @Local hidePhoneLoaded: boolean = false;
  
  private phoneRuleCache: Record<string, Object>[] = [];

  aboutToAppear(): void {
    Session.getInstance().loadMe().then((u: TGUser | undefined) => {
      this.me = u;
      if (u) {
        this.firstName = u.firstName;
        this.lastName = u.lastName;
        this.username = u.username;
        // bio 不在此赋值: 由 loadBio() 从 getUserFullInfo 单独获取, 此处赋空串会与 loadBio 异步结果竞态 (getMe 响应晚于 loadBio 时覆盖真实 bio)
        this.avatarSrc = u.photoUrl;  // 已有头像 (已下载本地路径) 则直接显示
        this.phone = u.phone;         // 手机号随 getMe 一起返回, 只读展示+复制
      }
      // 获取完整 bio — 复用本次 loadMe 结果 (loadBio 不再直连 getMe), 避免面板打开时并发两次 getMe
      this.loadBio(u);
    });
    // 手机号可见性规则独立加载 (与 loadMe 无依赖; 失败静默降级不显示开关行)
    this.loadPhonePrivacy();
  }

  private async loadBio(u: TGUser | undefined): Promise<void> {
    try {
      // user 对象无 bio 字段, 改从 getUserFullInfo 读取 (TDLib: getFullUser → userFullInfo.bio 顶层);
      // myId 复用 aboutToAppear 的 loadMe 结果, 不再直连 getMe 发第二次请求
      let myId: number = u ? u.id : 0;
      if (myId <= 0) {
        // loadMe 失败兜底: 单独 getMe 补拉 id (罕见路径, 不影响正常单请求)
        const me = await TDLibService.getInstance().getMe();
        myId = (me['id'] as number) ?? 0;
      }
      if (myId <= 0) return;
      const full = await TDLibService.getInstance().getFullUser(myId);
      // userFullInfo.bio 是 formattedText 对象 (td:2450), 必须取 .text — 原代码 (full['bio'] as string)
      // 得到 "[object Object]" 污染编辑框与 originalBio (30-profile.md 问题#1); 范式同 Dialogs.ets:1420-1422
      const bioObj = full['bio'] as Record<string, Object> | undefined;
      this.bio = bioObj ? (bioObj['text'] as string ?? '') : '';
      this.originalBio = this.bio;
    } catch (e) {
      // 获取失败: 不阻塞
    }
  }

  
   /**
   *  注意: 原代码误用 'checkChatUsernameAvailability' (TDLib 中不存在), 永远 FUNCTION_PARAM_INVALID。 */
  private async checkUsername(): Promise<void> {
    const u: string = this.username.trim().toLowerCase();
    if (u.length < 5) {
      this.usernameChecked = false;
      return;
    }
    // 请求令牌: 响应到达时输入已再次修改 → 旧结果作废 (迟到响应不得覆盖当前输入状态)
    const token: string = u;
    try {
      const r: string = await TDLibService.getInstance().checkUsername(u);
      if (this.username.trim().toLowerCase() !== token) return;
      // ok = 可用; taken/invalid/error = 不可用
      this.usernameAvailable = r === 'ok';
      this.usernameChecked = true;
    } catch (e) {
      if (this.username.trim().toLowerCase() !== token) return;
      this.usernameChecked = false;
    }
  }

  
  private async changePhoto(): Promise<void> {
    if (this.changingPhoto) return;
    // 置位提前到 picker 打开前: 快速连点再次进入会被互斥拦截, 防重复弹出系统相册选择器
    // (原置位在 picker 返回后, 异步期间连点可弹双选择器 — 38-entry-pc-settings.md:136)
    this.changingPhoto = true;
    try {
      // 鸿蒙 API: photoAccessHelper.PhotoViewPicker (@kit.MediaLibraryKit) — 系统相册选择器:
      // 免申请相册权限 (系统弹窗授权), PhotoSelectOptions.maxSelectNumber=1 单选 +
      // MIMEType 限图片; select 返回 PhotoSelectResult.photoUris (photoUri 数组, 空=用户取消)。
      // 注意 picker.PhotoViewPicker (API 12 前) 已废弃, 须用 photoAccessHelper 变体。
      const options: photoAccessHelper.PhotoSelectOptions = new photoAccessHelper.PhotoSelectOptions();
      options.maxSelectNumber = 1;
      options.MIMEType = photoAccessHelper.PhotoViewMIMETypes.IMAGE_TYPE;
      const photoPicker: photoAccessHelper.PhotoViewPicker = new photoAccessHelper.PhotoViewPicker();
      const result: photoAccessHelper.PhotoSelectResult = await photoPicker.select(options);
      const uris = result.photoUris;
      if (!uris || uris.length === 0) return;   // 用户取消: 静默返回
      // picker URI (file://media/...) TDLib inputFileLocal fopen 不识别 → 先拷入 cacheDir 得物理路径再上传
      const path: string = await copyPickerUriToCache(uris[0], 'avatar_');
      // R19 FACE-UI: 选头像后 → 人脸检测 (端侧 CoreVisionKit faceDetector) → 恰好 1 张人脸时
      // 打开 PhotoEditor 按人脸框建议 1:1 居中裁剪 (复用 PhotoEditor 裁剪, 用户确认后上传裁剪结果);
      // 检测失败/无人脸/多人脸/设备不支持 → 原流程直传 (静默降级, 不弹错、不阻塞头像更新)
      const rect = await this.detectFaceRect(path);
      if (rect !== null) {
        this.faceCropRect = rect;
        this.editAvatarPath = path;
        this.showPhotoEditor = true;
        return; // 上传延后到编辑器确认 (onAvatarCropped)
      }
      await this.uploadAvatar(path);
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: this.rs('avatar_update_failed', '头像更新失败') });
    } finally {
      this.changingPhoto = false;
    }
  }

  
   /**
   * R19 FACE-UI: 检测头像图中的人脸 (端侧 CoreVisionKit faceDetector)
   * 解码: 与 PhotoEditor 同款 EXIF Orientation 旋正 (PhotoEditor.ets:125-134 同逻辑 — 手机竖拍图
   *       元数据带旋转角, 不旋正则检测坐标与编辑器显示坐标系错位, 上传头像方向错误),
   *       长边 ≤1080 解码 (检测无需全分辨率, 缩略图加速端侧推理);
   *       返回归一化人脸框 (0..1, 相对旋正后图像) — 与 PhotoEditor 解码坐标系同系, suggestRect 直接可用
   * 返回: 恰好 1 张人脸 → 归一化框; 无人脸/多人脸/检测失败 → null (调用方走原流程直传)
   */
  private async detectFaceRect(path: string): Promise<FaceRect | null> {
    let src: image.ImageSource | undefined = undefined;
    let pm: image.PixelMap | undefined = undefined;
    try {
      // 经平台层 ImageUtil 创建 ImageSource (编辑场景: 旋转/裁剪需直接 ImageSource,
      // 文档 §15.1 允许编辑器持有 ImageSource); 失败返回 undefined → 走原流程直传 (返回 null)
      src = ImageUtil.get().createImageSourceForEdit(path);
      if (src === undefined) return null;
      const info = await src.getImageInfo();
      const ow: number = info.size.width;
      const oh: number = info.size.height;
      if (ow <= 0 || oh <= 0) return null;
      // EXIF Orientation 归一 (同 PhotoEditor.ets:125-134 / TDLibService preprocessPhoto :1257-1262;
      // getImageProperty 字符串重载已弃用 since 11, PropertyKey.ORIENTATION 命中 since 12 非弃用重载)
      let orientation: number = 0;
      try {
        orientation = Number(await src.getImageProperty(image.PropertyKey.ORIENTATION)) || 0;
      } catch (e) {
        orientation = 0;
      }
      if (orientation !== 90 && orientation !== 180 && orientation !== 270) {
        orientation = 0;
      }
      const scale: number = Math.min(1, 1080 / Math.max(ow, oh));
      const dw: number = Math.max(1, Math.round(ow * scale));
      const dh: number = Math.max(1, Math.round(oh * scale));
      const swap: boolean = orientation % 180 === 90;
      // 经平台层 ImageUtil.decodeFromEditSource 解码 (UI 层不直引 ImageSource 工厂方法);
      // 返回 undefined 表示解码失败 → 走原流程直传 (返回 null)
      pm = await ImageUtil.get().decodeFromEditSource(src, {
        desiredSize: { width: swap ? dh : dw, height: swap ? dw : dh },
        rotate: orientation,
      });
      if (pm === undefined) return null;
      const faces = await FaceDetectService.getInstance().detect(pm);
      if (faces.length !== 1) {
        return null; // 无人脸/多人脸: 不裁剪 (静默走原流程)
      }
      // FaceDetectService.detect 返回 FaceRect[] ({left, top, width, height}, 像素坐标,
      // 相对传入的 pm 原点 — 与 SDK FaceRectangle 同构, 见 core/system/FaceDetectService.ets)
      const r = faces[0];
      if (r.width <= 0 || r.height <= 0) {
        return null; // 无效人脸框兜底
      }
      const pmInfo = await pm.getImageInfo();
      const pw: number = pmInfo.size.width;
      const ph: number = pmInfo.size.height;
      if (pw <= 0 || ph <= 0) return null;
      // 归一化到 0..1 并防御性夹取 (检测框可能因舍入略越界; crop 越界抛错)
      const x = Math.max(0, Math.min(1, r.left / pw));
      const y = Math.max(0, Math.min(1, r.top / ph));
      const w = Math.max(0, Math.min(1 - x, r.width / pw));
      const h = Math.max(0, Math.min(1 - y, r.height / ph));
      if (w <= 0 || h <= 0) return null;
      return { x: x, y: y, w: w, h: h };
    } catch (e) {
      // 解码/检测任何失败: 静默降级走原流程 (FaceDetectService 内部已记日志, 此处不弹错)
      return null;
    } finally {
      // 检测用 PixelMap/ImageSource 用完即释放 (防大图内存驻留)
      if (pm !== undefined) {
        try {
          pm.release();
        } catch (e2) {
          // 忽略释放失败
        }
      }
      if (src !== undefined) {
        try {
          src.release();
        } catch (e2) {
          // 忽略释放失败
        }
      }
    }
  }

  
  private async uploadAvatar(path: string): Promise<void> {
    // setProfilePhoto 的 is_public 为必填参数 (td_api.tl:14602: setProfilePhoto photo is_public:Bool);
    // Y02a 收敛: 封装带 is_public 全参 (R49 F84 删封装时的直调补齐语义保留:
    // false = 个人头像不设公开语义, true 时头像可经 getPublicProfilePhoto 被他人获取)
    const inputFile: Record<string, Object> = { '@type': 'inputFileLocal', 'path': path };
    const photo: Record<string, Object> = { '@type': 'inputChatPhotoStatic', 'photo': inputFile };
    await TDLibService.getInstance().setProfilePhoto(photo, false);
    this.getUIContext().getPromptAction().showToast({ message: this.rs('chatedit_avatar_updated', '头像已更新') });
    // 头部即时显示新头像 (cacheDir 物理路径, Image 可渲染); 不改写 Session 缓存 me.photoUrl,
    // 缓存内真实地址由 resetMe 强制重拉
    this.avatarSrc = path;
    Session.getInstance().resetMe();
    Session.getInstance().loadMe();
    // 通知设置抽屉账号区头部行刷新 (AccountHeaderRow 订阅 ProfileUpdated)
    NotificationCenter.getInstance().post(TGEvent.ProfileUpdated);
  }

  
  private async onAvatarCropped(path: string): Promise<void> {
    // 确认裁剪: 先复位编辑器状态 (Sheet 关闭触发的 onDisappear 再复位无副作用), 再上传
    this.resetPhotoEditor();
    try {
      await this.uploadAvatar(path);
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: this.rs('avatar_update_failed', '头像更新失败') });
    }
  }

  
  @Builder
  photoEditorCover() {
    PhotoEditor({
      src: this.editAvatarPath,
      suggestRect: this.faceCropRect,
      onClose: () => {
        // 取消/✕ 关闭: 放弃裁剪, 不改变头像 (统一走 resetPhotoEditor)
        this.resetPhotoEditor();
      },
      onDone: (path: string) => { this.onAvatarCropped(path); }
    })
  }

  /** 关闭裁剪器统一复位 (PhotoEditor onClose/onDone/系统收起共用; 契约 §3 #10 关闭必复位) */
  private resetPhotoEditor(): void {
    this.showPhotoEditor = false;
    this.editAvatarPath = '';
    this.faceCropRect = undefined;
  }

  /** 形态判定 (契约 §2.1.A): 手机 → detents 底部弹; 平板/2in1 → SheetType.CENTER 居中固定宽
   *  (deviceInfo 读取防御回退手机形态, 惯例同 ProxySettingsPanel.isPhone:605-611) */
  private isPhone(): boolean {
    try {
      return deviceInfo.deviceType === 'phone';
    } catch (e) {
      // 读取失败 (异常环境): 回退手机形态 (detents 底部弹, 全形态可用)
      return true;
    }
  }

  /** 裁剪器 Sheet 形态 (契约 §2.1.A): 手机 LARGE 全高 (编辑需最大画布, 单档不提供半屏);
   *  平板/2in1 CENTER 居中固定宽 420 (契约 360-420vp 区间上限) + '85%' 高
   *  (同 ProxySettingsPanel.sheetOptions:630-640 惯例; PhotoEditor 全百分比布局自适应);
   *  showClose/dragBar true; 系统关闭 (遮罩/下滑/✕/返回键) → onDisappear 统一复位 */
  private photoEditorSheetOptions(): SheetOptions {
    if (this.isPhone()) {
      return {
        detents: [SheetSize.LARGE],
        showClose: true,
        dragBar: true,
        onDisappear: () => { this.resetPhotoEditor(); }
      };
    }
    return {
      preferType: SheetType.CENTER,
      width: 420,
      height: '85%',
      showClose: true,
      dragBar: true,
      onDisappear: () => { this.resetPhotoEditor(); }
    };
  }

  /**
   * T1-5 我的二维码覆盖层 (同 ProxySettingsPanel.qrOverlay 模式: 根 Stack 内 if 渲染,
   * 半透明遮罩盖住整个面板视口, 点遮罩关闭; 内容为 MyQrCodePanel (fix-08 契约, 零 props))
   */
  @Builder
  myQrOverlay() {
    Stack() {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor($r('app.color.pc_overlay'))
        .onClick(() => { this.showMyQr = false; })
      // MyQrCodePanel: fix-08 契约 (export struct MyQrCodePanel {}), 生成 tg://user?id= 二维码;
      // 零 props 调用保证编译安全; 若 fix-08 另声明可选 onClose, 主代理回归合并时补传
      MyQrCodePanel()
    }
  }

  
   /**
   *  换绑手机号需 TDLib setPhoneNumber+验证码流程 (未封装, 改动面大) → 保守仅展示+复制;
   *  隐藏手机号已封装 (setUserPrivacySettingRules, TDLibService.ets:3043), 由下方开关行实时生效。 */
  private async copyPhone(): Promise<void> {
    try {
      const data = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, '+' + this.phone);
      await pasteboard.getSystemPasteboard().setData(data);
      this.getUIContext().getPromptAction().showToast({ message: this.rs('mediacard_phone_copied', '手机号已复制') });
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: this.rs('copy_failed', '复制失败') });
    }
  }

  
   /**
   *  失败静默降级: hidePhoneLoaded 保持 false → 开关行不渲染, 避免用默认值误保存覆盖服务端规则。 */
  private async loadPhonePrivacy(): Promise<void> {
    try {
      const res = await TDLibService.getInstance().getUserPrivacySettingRules('userPrivacySettingShowPhoneNumber');
      const rules: Record<string, Object>[] = (res['rules'] as Record<string, Object>[] | undefined) ?? [];
      this.phoneRuleCache = rules;
      // 主规则识别 (同 PrivacyPanel.ruleIndex): 例外规则混排时不以 rules[0] 为准;
      // 仅主规则为 RestrictAll(无人) 视为隐藏, AllowContacts 仍视为不隐藏 (开关为两态简化, 需真机验证语义)
      this.hidePhone = false;
      for (const r of rules) {
        if ((r['@type'] as string) === 'userPrivacySettingRuleRestrictAll') {
          this.hidePhone = true;
        }
      }
      this.hidePhoneLoaded = true;
    } catch (e) {
      // 加载失败: 静默降级不显示开关行
    }
  }

  
   /**
   *  setUserPrivacySettingRules 走 rules 数组分支 (ruleType 传空串), 合并既有例外仅替换主规则,
   *  避免整体覆盖丢失 AllowUsers/RestrictUsers 等例外列表。 */
  private async setHidePhone(v: boolean): Promise<void> {
    const prev = this.hidePhone;
    this.hidePhone = v;
    try {
      const merged: Record<string, Object>[] = [
        { '@type': v ? 'userPrivacySettingRuleRestrictAll' : 'userPrivacySettingRuleAllowAll' }
      ];
      for (const r of this.phoneRuleCache) {
        const t = r['@type'] as string;
        if (t !== 'userPrivacySettingRuleAllowAll'
          && t !== 'userPrivacySettingRuleAllowContacts'
          && t !== 'userPrivacySettingRuleRestrictAll') {
          merged.push(r);
        }
      }
      await TDLibService.getInstance().setUserPrivacySettingRules('userPrivacySettingShowPhoneNumber', '', merged);
      this.phoneRuleCache = merged; // 成功后同步缓存 (失败保持旧规则可重试)
    } catch (e) {
      this.hidePhone = prev; // 保存失败恢复开关原状态
      this.getUIContext().getPromptAction().showToast({ message: this.rs('setting_failed', '设置失败') });
    }
  }

  
  private async save(): Promise<void> {
    this.busy = true;
    try {
      // 1. 更新姓名+简介 (updateProfile)
      await TDLibService.getInstance().setName(this.firstName.trim(), this.lastName.trim());
      // bio 通过 updateProfile 单独设置; 去掉非空守卫 — 清空简介 (''≠原值) 也必须提交
      if (this.bio.trim() !== this.originalBio) {
        await TDLibService.getInstance().setBio(this.bio.trim());
      }
      // 2. 更新用户名
      if (this.username.trim() !== (this.me?.username ?? '')) {
        await TDLibService.getInstance().setUsername(this.username.trim());
      }
      this.getUIContext().getPromptAction().showToast({ message: this.rs('profile_updated', '资料已更新') });
      // 刷新 Session 缓存 (resetMe 强制重拉; loadMe 在 meLoaded 时直接返回缓存, 单独调用不生效)
      Session.getInstance().resetMe();
      Session.getInstance().loadMe();
      // 通知设置抽屉账号区头部行刷新 (AccountHeaderRow 订阅 ProfileUpdated)
      NotificationCenter.getInstance().post(TGEvent.ProfileUpdated);
      this.onClose();
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: this.rs('profile_save_failed_prefix', '保存失败: ') + JSON.stringify(e) });
    } finally {
      this.busy = false;
    }
  }

  build() {
    // T1-5: 根包 Stack — 面板本体 + 我的二维码覆盖层 (同 ProxySettingsPanel.qrOverlay 先例:
    // 覆盖层须处于面板最外层才能盖住顶栏/内容; PhotoEditor 裁剪器经根 Stack bindSheet 承载 (见末尾))
    Stack() {
    // 骨架收敛: 手写顶栏+Scroll → PCPageShell (mode='close' 仅 ✕ 关闭, 默认 scroll 容器)
    Column() {
      PCPageShell({
        mode: 'close',
        title: this.rs('edit_profile', '编辑资料'),
        onClose: () => { this.onClose(); },
        contentTopPadding: 0,
        // 原根背景 pc_header (白) → contentBg 铺满内容视口 (scroll 容器内 content 高度不定)
        contentBg: $r('app.color.pc_header')
      }) {
        Column() {
        // 头像 (点击更换, 📷 角标同 ChatEditPanel)
        Stack() {
            if (this.avatarSrc.length > 0) {
              Image(toFileUri(this.avatarSrc))
                .width(72)
                .height(72)
                // sourceSize: 官方语义 — 解码分辨率上限, 内存按解码尺寸计; 头像按显示 2x 解码
                .sourceSize({ width: 144, height: 144 })
                .borderRadius(36)
                .objectFit(ImageFit.Cover)
            } else {
              Text(this.firstName.length > 0 ? this.firstName.charAt(0) : '?')
                .width(72)
                .height(72)
                .fontSize(32)
                .fontColor(Color.White)
                .fontWeight(FontWeight.Medium)
                .textAlign(TextAlign.Center)
                .backgroundColor($r('app.color.pc_accent'))
                .borderRadius(36)
            }
            Row() {
              SymbolGlyph(SYM_CAMERA)
                .fontSize(14)
                .fontColor([Color.White])
            }
            .width(28)
            .height(28)
            .justifyContent(FlexAlign.Center)
            .backgroundColor($r('app.color.pc_overlay'))
            .borderRadius(14)
            .position({ x: 50, y: 50 })
          }
          .width(72)
          .height(72)
          .margin({ top: 12, bottom: 20 })
          .onClick(() => { this.changePhoto(); })
          .accessibilityText(this.rs('profile_change_photo', '更换头像'))

          // T1-5 我的二维码入口 (对标 tdesktop 账号区 "My QR Code" 行; 点击打开覆盖层,
          // 二维码由 MyQrCodePanel 生成 tg://user?id=<userId>; 行样式同 AccountSwitchPanel 编辑资料行)
          Row() {
            Text(this.rs('my_qr_code', '我的二维码')).fontSize(14).fontColor($r('app.color.pc_text'))
            Blank()
            SymbolGlyph(SYM_CHEVRON_RIGHT)
              .fontSize(12)
              .fontColor([$r('app.color.pc_text_hint')])
          }
          .width('100%')
          .height(44)
          .padding({ left: 20, right: 20 })
          .margin({ top: 4, bottom: 8 })
          .onClick(() => { this.showMyQr = true; })
          .accessibilityText(this.rs('my_qr_code', '我的二维码'))

          // 名字
          Text(this.rs('contact_first_name', '名字')).fontSize(12).fontColor($r('app.color.pc_text_secondary')).width('100%').padding({ left: 20, right: 20, bottom: 4 })
          TextInput({ placeholder: this.rs('contact_first_name', '名字'), text: this.firstName })
            .height(44)
            .fontSize(15)
            .margin({ left: 20, right: 20, bottom: 4 })
            .onChange((v: string) => { this.firstName = v; })

          // 姓氏
          Text(this.rs('contact_last_name', '姓氏')).fontSize(12).fontColor($r('app.color.pc_text_secondary')).width('100%').padding({ left: 20, right: 20, bottom: 4 })
          TextInput({ placeholder: this.rs('contact_last_name', '姓氏'), text: this.lastName })
            .height(44)
            .fontSize(15)
            .margin({ left: 20, right: 20, bottom: 4 })
            .onChange((v: string) => { this.lastName = v; })

          // 用户名
          Text(this.rs('profile_username', '用户名')).fontSize(12).fontColor($r('app.color.pc_text_secondary')).width('100%').padding({ left: 20, right: 20, bottom: 4, top: 12 })
          Row() {
            Text('@').fontSize(15).fontColor($r('app.color.pc_text_secondary'))
            TextInput({ placeholder: this.rs('profile_username', '用户名'), text: this.username })
              .layoutWeight(1)
              .height(44)
              .fontSize(15)
              .margin({ left: 2 })
              .onChange((v: string) => {
                this.username = v;
                this.usernameChecked = false;
              })
            Button(this.rs('profile_check', '检查'))
              .height(36)
              .fontSize(13)
              .backgroundColor($r('app.color.pc_selected_bg'))
              .fontColor($r('app.color.pc_accent'))
              .enabled(this.username.trim().length >= 5)
              .onClick(() => { this.checkUsername(); })
          }
          .width('100%')
          .padding({ left: 20, right: 20 })
          if (this.usernameChecked) {
            Text(this.usernameAvailable ? this.rs('profile_username_ok', '✓ 用户名可用') : this.rs('profile_username_taken', '✗ 用户名已被占用'))
              .fontSize(12)
              .fontColor(this.usernameAvailable ? $r('app.color.pc_online') : $r('app.color.pc_red'))
              .width('100%')
              .padding({ left: 20, right: 20, top: 4 })
          } else {
            Text(this.rs('profile_username_hint', '5-32 个字符, 仅字母/数字/下划线'))
              .fontSize(11)
              .fontColor($r('app.color.pc_text_hint'))
              .width('100%')
              .padding({ left: 20, right: 20, top: 4 })
          }

          // 手机号 (只读展示+复制; 换绑需 setPhoneNumber+验证码流程, 未封装;
          // 隐藏手机号已封装 (TDLibService.ets:3043) → 下方开关行实时生效, 规则读取失败时静默降级不显示)
          Text(this.rs('contact_phone_hint', '手机号')).fontSize(12).fontColor($r('app.color.pc_text_secondary')).width('100%').padding({ left: 20, right: 20, bottom: 4, top: 12 })
          Row() {
            Text(this.phone.length > 0 ? '+' + this.phone : this.rs('profile_phone_unbound', '未绑定'))
              .fontSize(15)
              .fontColor($r('app.color.pc_text'))
              .layoutWeight(1)
            Button(this.rs('copy', '复制'))
              .height(36)
              .fontSize(13)
              .backgroundColor($r('app.color.pc_selected_bg'))
              .fontColor($r('app.color.pc_accent'))
              .enabled(this.phone.length > 0)
              .onClick(() => { this.copyPhone(); })
          }
          .width('100%')
          .padding({ left: 20, right: 20 })

          // 隐藏手机号开关 (隐私规则实时生效, 与 PrivacyPanel 手机号三态行同源;
          // 读取失败静默降级不渲染 → 防止用默认"不隐藏"误覆盖服务端)
          if (this.hidePhoneLoaded) {
            PCSwitchRow({
              label: this.rs('profile_hide_phone', '隐藏手机号'),
              desc: this.rs('profile_hide_phone_desc', '开启后，其他人将看不到你的手机号'),
              isOn: this.hidePhone,
              onChange: (v: boolean) => { this.setHidePhone(v); }
            })
          }

          // 简介
          Text(this.rs('privacy_bio', '简介')).fontSize(12).fontColor($r('app.color.pc_text_secondary')).width('100%').padding({ left: 20, right: 20, bottom: 4, top: 12 })
          TextArea({ placeholder: this.rs('profile_bio_hint', '介绍一下自己…'), text: this.bio })
            .height(80)
            .fontSize(15)
            .margin({ left: 20, right: 20 })
            .borderRadius(8)
            .backgroundColor($r('app.color.pc_input_bg'))
            .maxLength(70)
            .onChange((v: string) => { this.bio = v; })
          Text(`${this.bio.length}/70`)
            .fontSize(11)
            .fontColor(this.bio.length > 70 ? $r('app.color.pc_red') : $r('app.color.pc_text_hint'))
            .width('100%')
            .padding({ left: 20, right: 20, top: 4 })

          // 保存按钮 (PC_44: 名/姓至少一个非空即可保存 — 原仅判 firstName 禁掉
          // "名空姓非空"合法路径, 对齐 tdesktop 语义; 全空仍禁用防服务端拒绝)
          Button(this.rs('contact_save', '保存'))
            .width('calc(100% - 32vp)')
            .height(44)
            .fontSize(15)
            .backgroundColor($r('app.color.pc_accent'))
            .enabled(!this.busy && (this.firstName.trim().length > 0 || this.lastName.trim().length > 0))
            .margin({ top: 24, bottom: 24 })
            .onClick(() => { this.save(); })
        }
        .width('100%')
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
    // R19 FACE-UI: 裁剪器不再挂本面板体内层 — 原 bindContentCover 挂非窗口根, 全屏窗口下
    // 真机实证不显示 (同 R57 SendFilesBox 迁移动因; 契约 REFACTOR §3#3「或改为 bindSheet」),
    // 已迁根 Stack bindSheet (见末尾); 本组件宿主为 SettingsPanel 子页 Sheet,
    // MainWindow 窗口根不可达, 不越文件改宿主
    // T1-5 我的二维码覆盖层 (点遮罩关闭; 盖住面板顶栏与内容, 视觉等价新面板)
    if (this.showMyQr) {
      this.myQrOverlay()
    }
    }
    .width('100%')
    .height('100%')
    // R19 FACE-UI: PhotoEditor 裁剪器 Sheet (契约 REFACTOR §3#3: 原 bindContentCover
    // 挂非窗口根全屏窗口下不显示 → 迁 bindSheet; 手机 LARGE 全高 / 平板 2in1 CENTER 固定宽
    // (契约 §2.1.A), showClose/dragBar true, 系统关闭 (遮罩/下滑/✕/返回键) → onDisappear 复位
    // (契约 §3 #10); PhotoEditor onClose/onDone 内自行复位, 重复复位无副作用)
    .bindSheet($$this.showPhotoEditor, () => { this.photoEditorCover(); }, this.photoEditorSheetOptions())
  }
}
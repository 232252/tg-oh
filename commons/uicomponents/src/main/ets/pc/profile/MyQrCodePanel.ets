import { Session, TGUser, rs, FileSaver, AppContext, Logger, getUserDisplayName, ImageUtil, GallerySaveResult } from '@tgoh/core';
import { scanCore, generateBarcode } from '@kit.ScanKit';
import { image } from '@kit.ImageKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { PCAvatar } from '../common/PCAvatar';

const L: Logger = Logger.module('MyQrCodePanel');

/** 二维码像素尺寸 (512px: 显示按 vp 缩放不糊, 保存到相册清晰; generateBarcode 尺寸以像素为单位) */
const QR_PX: number = 512;
/** 二维码显示尺寸 (vp) */
const QR_VP: number = 200;

/**
 * 我的二维码面板 (R55 T1-5; tdesktop 设置→我的二维码 1:1, Telegram Android 我的二维码同款)
 * - 二维码内容: tg://user?id=<id>, 由 ScanKit generateBarcode 生成 (扫码/生成同 kit 族, 与
 *   ScanService 扫码同源 @kit.ScanKit; 工程已引入, 无需新增依赖)
 * - 展示: 头像 + 用户名 + 二维码 + 「保存到相册」按钮
 * - 数据自取: Session.getInstance().loadMe() (当前登录账号); @Param userId 缺省 0 = 当前账号,
 *   显式传入可复用为任意用户二维码 (后续扩展点, 当前无消费方)
 * - 保存链路: PixelMap packToFile → cacheDir 临时 PNG → FileSaver.saveToGallery
 *   (showAssetsCreationDialog 免相册权限, 系统弹窗确认) → 失败降级 saveToDownloads
 *   (结果 toast 由 FileSaver 自弹, 防双提示 — FileSaver 约定)
 * 契约 (fix-09 EditProfilePanel 入口 import): export struct MyQrCodePanel, 无参或仅 @Param userId。
 * 注: 包级导出 (uicomponents/src/main/ets/Index.ets 增加 export * from './pc/profile/MyQrCodePanel')
 * 由主代理合并轮统一接线, 本文件不跨文件修改。
 */
@ComponentV2
export struct MyQrCodePanel {
  /** i18n: 按资源名取文案 (entry 资源库 base 中文/en_US 英文; 缺失回退中文字面量,
   *  动态占位经 %1$d/%1$s 由资源系统替换, 与 InviteLinkQrOverlay.rs 同款) */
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

  /** 目标用户 id; 0 = 当前登录账号 (fix-09 入口可不传, 数据自取 Session)
   *  R55 编译修正: 本组件为 @ComponentV2, 入参用 @Param (@Prop 仅 V1 @Component 有效) */
  @Param userId: number = 0;
  /** 当前登录用户 (头像/名称数据源; @Local 副本 — loadMe 异步回填驱动重渲染) */
  @Local me: TGUser | undefined = undefined;
  /** 二维码 PixelMap (生成中/未生成 = undefined → 加载占位) */
  @Local qrPixelMap: image.PixelMap | undefined = undefined;
  /** 二维码生成失败 (失败态 + 重试) */
  @Local qrFailed: boolean = false;
  /** 保存中 (按钮禁用防连点重复弹窗/重复写入) */
  @Local saving: boolean = false;
  /** 二维码内容 (tg://user?id=...) */
  private qrValue: string = '';

  aboutToAppear(): void {
    this.loadAndGenerate();
  }

  /** 生效用户 id: @Param userId 优先, 缺省回退当前登录账号 */
  private effectiveUserId(): number {
    if (this.userId > 0) return this.userId;
    const me = this.me;
    return me !== undefined ? me.id : 0;
  }

  /** 显示名 (getUserDisplayName: 姓+名 → 名 → @用户名 → 手机号兜底) */
  private displayName(): string {
    const me = this.me;
    return me !== undefined ? getUserDisplayName(me) : '';
  }

  /** 副标题: @username 优先, 无用户名显示手机号 (tdesktop 我的二维码同款) */
  private subTitle(): string {
    const me = this.me;
    if (me === undefined) return '';
    if (me.username.length > 0) return '@' + me.username;
    return me.phone;
  }

  /** 数据自取 Session (当前登录账号) → 生成二维码; 任一失败进入失败态可重试 */
  private async loadAndGenerate(): Promise<void> {
    if (this.userId <= 0) {
      const u = await Session.getInstance().loadMe();
      this.me = u;
    }
    const id = this.effectiveUserId();
    if (id > 0) {
      await this.generateQr(id);
    } else {
      // loadMe 失败兜底: 无用户 id 无法生成, 展示失败态 (重试再走一次 loadMe)
      this.qrFailed = true;
    }
  }

  /** 生成 tg://user?id=<id> 二维码 (ScanKit generateBarcode, API 11+; 项目基线 API 12 满足) */
  private async generateQr(id: number): Promise<void> {
    this.qrValue = 'tg://user?id=' + id;
    this.qrPixelMap = undefined;
    this.qrFailed = false;
    try {
      // @kit.ScanKit generateBarcode.createBarcode (since 4.1.0(11); 扫码/生成同 kit, ScanService 同源):
      //   字符串内容重载 → Promise<image.PixelMap>; options 必填: scanType 须传枚举成员
      //   (scanCore.ScanType.QR_CODE), width/height 为像素尺寸, 颜色为 32 位 ARGB number。
      // 陷阱: 参数错误抛 BusinessError 401 (scanType 不支持/宽高 ≤0 等), 内部错误 1000500001;
      //   level (容错级别) 越高码越密, LEVEL_M (15%) 兼顾密度与破损容错; margin 为码四周留白。
      // 官方建议: 二维码尺寸不宜过小 (内容过密无法识别); 展示/保存复用同一 PixelMap, 免二次生成。
      const pm: image.PixelMap = await generateBarcode.createBarcode(this.qrValue, {
        scanType: scanCore.ScanType.QR_CODE,
        width: QR_PX,
        height: QR_PX,
        backgroundColor: 0xFFFFFFFF,
        pixelMapColor: 0xFF000000,
        margin: 4,
        level: generateBarcode.ErrorCorrectionLevel.LEVEL_M,
      });
      this.qrPixelMap = pm;
    } catch (e) {
      L.error('MyQrCodePanel 二维码生成失败 %{public}s: %{public}s', this.qrValue, JSON.stringify(e));
      this.qrFailed = true;
    }
  }

  /** 保存到相册: PixelMap 编码 PNG → cacheDir 临时文件 → FileSaver.saveToGallery
   *  (showAssetsCreationDialog 免相册权限, 系统弹窗确认) → 失败降级 saveToDownloads;
   *  结果 toast 由 FileSaver 自弹 (成功/用户拒绝/失败各自处理, 本处不再 toast, 防双提示) */
  private async saveQr(): Promise<void> {
    const pm = this.qrPixelMap;
    if (this.saving || pm === undefined) return;
    this.saving = true;
    let outFd: number = -1;
    let tmpPath: string = '';
    try {
      const id = this.effectiveUserId();
      // cacheDir: 应用沙箱可清理缓存目录 (官方语义; History/PCUri 同款), 保存完成即删
      tmpPath = AppContext.get().cacheDir + '/my_qrcode_' + id + '.png';
      outFd = fs.openSync(tmpPath, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE).fd;
      // 关闭 fd: ImageUtil.packToFile 按路径写入 (内部自管 fd), 不再需要外部 fd
      fs.closeSync(outFd);
      outFd = -1;
      const ok: boolean = await ImageUtil.get().packToFile(pm, tmpPath, 'image/png', 100);
      if (!ok) {
        throw new Error('packToFile failed');
      }
      // FileSaver.saveToGallery: 相册弹窗链路 (免相册权限/WRITE_DOCUMENT);
      // v5 三态: saved=已保存 / cancel=用户拒绝 (已 toast『已取消保存』, 不降级) /
      // fail=媒体库不支持 → 走下载目录保存链兜底
      const saved: GallerySaveResult = await FileSaver.saveToGallery(tmpPath);
      if (saved === 'fail') {
        await FileSaver.saveToDownloads(tmpPath, 'my_qrcode_' + id + '.png');
      }
    } catch (e) {
      L.error('MyQrCodePanel 保存失败 %{public}s', JSON.stringify(e));
    } finally {
      // fd 兜底防泄漏; 临时文件即用即删防 cacheDir 累积
      if (outFd >= 0) {
        try { fs.closeSync(outFd); } catch (e2) { /* 忽略关闭失败 */ }
      }
      if (tmpPath.length > 0) {
        try { fs.unlinkSync(tmpPath); } catch (e4) { /* 文件可能已被系统回收 */ }
      }
      this.saving = false;
    }
  }

  build() {
    Column() {
      // 个人信息区: 头像 + 名称 + @username (无用户名显示手机号)
      Row({ space: 10 }) {
        PCAvatar({
          dialogId: this.effectiveUserId(),
          title: this.displayName(),
          avatarSize: 56,
          photoUrl: this.me !== undefined ? this.me.photoUrl : ''
        })
        Column({ space: 2 }) {
          Text(this.displayName())
            .fontSize(16)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.pc_text'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          Text(this.subTitle())
            .fontSize(13)
            .fontColor($r('app.color.pc_text_hint'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)
      }
      .width('100%')

      // 二维码白卡 (白底保留扫码对比度, 深色模式下不刺眼 — InviteLinkQrOverlay 同款)
      Column() {
        if (this.qrPixelMap !== undefined) {
          // Image(PixelMap): 官方语义 — 支持 image.PixelMap 直接渲染 (PhotoEditor.ets:504 同款)
          Image(this.qrPixelMap)
            .width(QR_VP)
            .height(QR_VP)
            .objectFit(ImageFit.Contain)
        } else if (this.qrFailed) {
          Column({ space: 8 }) {
            Text(this.rs('my_qr_failed', '二维码生成失败'))
              .fontSize(13)
              .fontColor($r('app.color.pc_text_hint'))
            Text(this.rs('my_qr_retry', '重试'))
              .fontSize(13)
              .fontColor($r('app.color.pc_accent'))
              .padding({ left: 14, right: 14, top: 6, bottom: 6 })
              .borderRadius(8)
              .backgroundColor($r('app.color.pc_hover'))
              .onClick(() => { this.loadAndGenerate(); })
          }
        } else {
          // LoadingProgress: 官方语义 — 系统加载指示 (内置转圈动画自动循环; width/height 控尺寸, color 设色)
          LoadingProgress()
            .width(40)
            .height(40)
            .color($r('app.color.pc_accent'))
        }
      }
      .width(QR_VP + 24)
      .height(QR_VP + 24)
      .justifyContent(FlexAlign.Center)
      .backgroundColor(Color.White)
      .borderRadius(12)
      .border({ width: 1, color: $r('app.color.pc_divider') })
      .margin({ top: 14 })

      // 提示文案 + 保存按钮 (二维码未就绪/保存中禁用)
      Text(this.rs('my_qr_hint', '使用 Telegram 扫描此二维码, 即可添加我为联系人'))
        .fontSize(12)
        .fontColor($r('app.color.pc_text_hint'))
        .textAlign(TextAlign.Center)
        .maxLines(2)
        .margin({ top: 12 })
      Text(this.rs('my_qr_save', '保存到相册'))
        .fontSize(13)
        .fontColor(Color.White)
        .padding({ left: 18, right: 18, top: 8, bottom: 8 })
        .borderRadius(8)
        .backgroundColor($r('app.color.pc_accent'))
        .enabled(this.qrPixelMap !== undefined && !this.saving)
        .margin({ top: 12 })
        .onClick(() => { this.saveQr(); })
    }
    .width('100%')
    .padding(20)
    .borderRadius(12)
    .backgroundColor($r('app.color.pc_header'))
    .alignItems(HorizontalAlign.Center)
  }
}

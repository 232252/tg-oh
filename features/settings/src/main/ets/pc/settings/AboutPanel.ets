import { bundleManager } from '@kit.AbilityKit';
import { IntentRouter } from '@tgoh/core';
import { PCPageShell } from '@tgoh/uicomponents';
import { SYM_MESSAGE } from '@tgoh/uicomponents';


 /**
 * 关于页 (阶段五S.4, tdesktop about_box 语义)
 * - 版本信息 (从 bundle 读取, 不硬编码)
 * - 项目说明: 基于 TDLib 的鸿蒙原生客户端
 *
 * 骨架收敛: 手写「‹ 顶栏 + 内容区」样板 → PCPageShell (mode:'back', 默认 scroll 容器)
 */
@ComponentV2
export struct AboutPanel {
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
  @Local version: string = '';
  @Local tapCount: number = 0;

  aboutToAppear(): void {
    try {
      // 鸿蒙 API: bundleManager.getBundleInfoForSelfSync — 同步读本应用 bundle 信息
      // (@kit.AbilityKit; GET_BUNDLE_INFO_DEFAULT 基础字段, versionName 版本号;
      // 同步 API 失败抛异常 → catch 回退默认版本, 与 SettingsPanel 同款)
      const bundleInfo = bundleManager.getBundleInfoForSelfSync(
        bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT);
      this.version = bundleInfo.versionName;
    } catch (e) {
      this.version = '1.0.0';
    }
  }

  private onLogoTap(): void {
    this.tapCount += 1;
    if (this.tapCount === 5) {
      this.tapCount = 0;
      this.getUIContext().getPromptAction().showToast({ message: 'TGOH for HarmonyOS' });
    }
  }

  
  private async openUrl(url: string): Promise<void> {
    await IntentRouter.getInstance().route(url, { from: 'settings' });
  }

  build() {
    PCPageShell({
      mode: 'back',
      title: this.rs('settings_about', '关于'),
      onBack: () => { this.onClose(); },
      // 原根背景 pc_header (白) → contentBg 铺满内容视口 (scroll/plain 容器均支持)
      contentBg: $r('app.color.pc_header')
    }) {
      // Logo + 版本
      Column() {
        SymbolGlyph(SYM_MESSAGE)
          .fontSize(56)
          .margin({ top: 32, bottom: 12 })
          .onClick(() => { this.onLogoTap(); })
          .accessibilityText(this.rs('about_app_icon', '应用图标'))
        Text('TGOH')
          .fontSize(20)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.pc_text'))
        Text(this.rs('about_platform', 'HarmonyOS 版 ') + this.version)
          .fontSize(13)
          .fontColor($r('app.color.pc_accent'))
          .margin({ top: 4 })

        Column() {
          Text(this.rs('about_desc_tdlib', '基于 TDLib 构建的非官方客户端, 界面参照 Telegram Desktop。'))
            .fontSize(13)
            .fontColor($r('app.color.pc_text_secondary'))
            .textAlign(TextAlign.Center)
            .margin({ top: 24 })
          Text(this.rs('about_desc_secure', '消息与媒体通过 Telegram 官方服务器传输, 账号数据安全由 Telegram 保障。'))
            .fontSize(12)
            .fontColor($r('app.color.pc_text_hint'))
            .textAlign(TextAlign.Center)
            .margin({ top: 10 })
          Text(this.rs('about_desc_gpl', '本项目基于 GPLv3 开源, 衍生自 Telegram Desktop 与 Telegram for Android。'))
            .fontSize(12)
            .fontColor($r('app.color.pc_text_hint'))
            .textAlign(TextAlign.Center)
            .margin({ top: 10 })
          Text(this.rs('about_features', '特性: 多栏自适应布局 · 多账号 · 文件夹 · 相册分组 · 通知快捷回复 · 生物识别锁'))
            .fontSize(12)
            .fontColor($r('app.color.pc_text_hint'))
            .textAlign(TextAlign.Center)
            .margin({ top: 10 })
        }
        .padding({ left: 24, right: 24 })

        Blank()

        // 合规: 服务条款与隐私政策入口
        // 顶部 24 间距: scroll 容器内 Blank() 无剩余空间可占 (PCPageShell 内容高度不约束),
        // 链接会紧贴描述块, 以 margin 保证与描述块间距 (贴底锚定需容器支持, 登记跨文件)
        Text(this.rs('about_tos', '服务条款'))
          .fontSize(12)
          .fontColor($r('app.color.pc_accent'))
          .margin({ top: 24, bottom: 6 })
          .onClick(() => { this.openUrl('https://telegram.org/tos'); })
        Text(this.rs('about_privacy', '隐私政策'))
          .fontSize(12)
          .fontColor($r('app.color.pc_accent'))
          .margin({ bottom: 12 })
          .onClick(() => { this.openUrl('https://telegram.org/privacy'); })

        Text(this.rs('about_trademark', 'Telegram FZ-LLC 拥有 Telegram 品牌与相关权利'))
          .fontSize(11)
          .fontColor($r('app.color.pc_text_hint'))
          .margin({ bottom: 20 })
      }
      .width('100%')
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Center)
    }
  }
}
import { WallpaperItem, colorToHex, hasFillColor } from './WallpaperItem';
import { toFileUri } from '@tgoh/utils';


 /**
 * 壁纸大图预览浮层 (自 WallpaperPanel 拆出)。
 * 全屏深色遮罩 + 大图/渐变回退 + 名称 + 关闭/应用; 仅收 item 与回调, 动作上抛面板处理。
 * 预览与选中解耦: 应用走「应用壁纸」按钮 (onApply 由面板执行, 成功与否由面板决定是否关闭)。
 */
@ComponentV2
export struct WallpaperPreviewOverlay {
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
  
  @Param item: WallpaperItem = {
    id: '', name: '', type: '',
    primaryColor: 0, secondaryColor: 0, rotationAngle: 0,
    documentPath: '', rawType: {},
    isBlurred: false, isMoving: false,
  };
  
  @Param onClose: () => void = () => {};
  
  @Param onApply: () => void = () => {};

  build() {
    Stack() {
      // 大图预览: 已下载原图直接渲染; 纯色/渐变/未下载时回退渐变 (与网格回退渲染一致)
      if (this.item.documentPath.length > 0) {
        Image(toFileUri(this.item.documentPath))
          .width('100%')
          .height('100%')
          .objectFit(ImageFit.Contain)
          // 全屏大图限制解码尺寸 (与 MediaViewer 同参, 防超大图整张解码爆内存)
          .sourceSize({ width: 2560, height: 2560 })
      } else if (hasFillColor(this.item)) {
        // fill/pattern: 填充色恒有效 (TDLib 必填字段), 纯黑 0 合法 — 按类型判定而非颜色值 > 0,
        // 值比较会把 0x000000 吞掉回退占位灰 (R52 P2-9 同源, r53 audit 35 §6 纯黑边界 2 处)
        Column()
          .width('100%')
          .height('100%')
          .linearGradient(this.item.secondaryColor > 0 ? {
            direction: this.item.rotationAngle > 45 ? GradientDirection.Right : GradientDirection.Bottom,
            colors: [[colorToHex(this.item.primaryColor), 0.0], [colorToHex(this.item.secondaryColor), 1.0]],
          } : undefined)
          .backgroundColor(this.item.secondaryColor === 0 ? colorToHex(this.item.primaryColor) : $r('app.color.empty_list_placeholder'))
      } else {
        // wallpaper 图片类型且未下载: 占位灰 (无颜色语义, 不误用默认色)
        Column()
          .width('100%')
          .height('100%')
          .backgroundColor($r('app.color.empty_list_placeholder'))
      }

      // 透明点击层 (点壁纸区域关闭浮层; HitTestMode.Transparent 不拦截下层,
      // 按钮渲染在其上层, 默认 Block 截获事件不会误触关闭 — MediaViewer 同款)
      Column()
        .width('100%')
        .height('100%')
        .hitTestBehavior(HitTestMode.Transparent)
        .onClick(() => { this.onClose(); })

      // 壁纸名称 (左上; 单行省略防长名换行撑破 28 高胶囊 — 定高 + 多行会被纵向裁切,
      // 与 MediaViewer caption maxLines / WallpaperCloudGridItem 名称 maxLines(1) 同防护)
      Text(this.item.name)
        .fontSize(13)
        .fontColor(Color.White)
        .height(28)
        .padding({ left: 14, right: 14 })
        .textAlign(TextAlign.Center)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .backgroundColor($r('app.color.pc_overlay'))
        .borderRadius(14)
        .constraintSize({ maxWidth: '70%' })
        .position({ x: 16, y: 24 })

      // 关闭按钮 (右上)
      Text('✕')
        .fontSize(22)
        .fontColor(Color.White)
        .width(40)
        .height(40)
        .textAlign(TextAlign.Center)
        .backgroundColor($r('app.color.pc_overlay'))
        .borderRadius(20)
        .position({ x: '92%', y: 24 })
        .onClick(() => { this.onClose(); })
        .accessibilityText(this.rs('infoact_close', '关闭'))

      // 应用壁纸 (底部居中; 与选中区分: 预览不直接应用, 应用走此按钮)
      Button(this.rs('wallpaper_apply', '应用壁纸'))
        .fontSize(14)
        .height(38)
        .padding({ left: 36, right: 36 })
        .fontColor(Color.White)
        .backgroundColor($r('app.color.pc_accent'))
        .borderRadius(19)
        .position({ x: '50%', y: '90%' })
        .translate({ x: '-50%', y: '-50%' })
        .onClick(() => { this.onApply(); })
    }
    .width('100%')
    .height('100%')
    .backgroundColor('#E6000000')
  }
}

 /**
 * 贴纸管理设置页的贴纸集行 (从 StickerManagerPanel.ets 抽出, 拆分轮 C4)
 *
 * 职责: 贴纸集行渲染 (标题/数量/卸载或添加/展开箭头) + 展开区 (加载中 / 贴纸网格)。
 * 纯 props 收数据, 卸载/添加/展开动作经回调上抛。
 * C7: 补 @ReusableV2 (贴纸集列表可超 50, 契约 §2.1.D; 零 @Local, 无 aboutToReuse 重置需求)
 */
import { StickerGrid } from './StickerGrid';
import { StickerItem, StickerSetInfo } from './StickerTypes';


@ComponentV2
@ReusableV2
export struct StickerSetRow {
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
  
  @Param set: StickerSetInfo = { id: '', title: '', name: '', isInstalled: false, isOwned: false, stickerCount: 0 };
  
  @Param expanded: boolean = false;
  
  @Param stickersLoading: boolean = false;
  
  @Param stickers: StickerItem[] = [];
  
  @Param previewOf: (id: number) => string = (id: number): string => '';
  
  @Param onUninstall: (set: StickerSetInfo) => void = (set: StickerSetInfo): void => {};
  
  @Param onInstall: (set: StickerSetInfo) => void = (set: StickerSetInfo): void => {};
  
  @Param onOpen: (setId: string) => void = (setId: string): void => {};

  build() {
    Column() {
      // 贴纸集行
      Row() {
        Column() {
          Text(this.set.title)
            .fontSize(14)
            .fontColor($r('app.color.pc_text'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          Text(this.set.stickerCount + this.rs('stickerset_count_suffix', ' 个贴纸'))
            .fontSize(12)
            .fontColor($r('app.color.pc_text_hint'))
            .margin({ top: 2 })
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Start)

        if (this.set.isInstalled) {
          Text(this.rs('stickerset_uninstall', '卸载'))
            .fontSize(12)
            .fontColor($r('app.color.pc_red'))
            .padding({ left: 10, right: 10, top: 4, bottom: 4 })
            .borderRadius(10)
            .backgroundColor($r('app.color.pc_hover'))
            // TapGesture 消费点击不冒泡到父 Row onClick (点卸载不会误展开/收起贴纸集)
            .gesture(TapGesture().onAction(() => { this.onUninstall(this.set); }))
        } else {
          Text(this.rs('add', '添加'))
            .fontSize(12)
            .fontColor(Color.White)
            .padding({ left: 10, right: 10, top: 4, bottom: 4 })
            .borderRadius(10)
            .backgroundColor($r('app.color.pc_accent'))
            .gesture(TapGesture().onAction(() => { this.onInstall(this.set); }))
        }

        Text(this.expanded ? '▾' : '›')
          .fontSize(16)
          .fontColor($r('app.color.pc_text_hint'))
          .margin({ left: 8 })
          .width(20)
          .textAlign(TextAlign.Center)
      }
      .width('100%')
      .height(52)
      .padding({ left: 12, right: 12 })
      .onClick(() => { this.onOpen(this.set.id); })

      // 展开贴纸网格
      if (this.expanded) {
        if (this.stickersLoading) {
          Text(this.rs('loading', '加载中…'))
            .fontSize(12)
            .fontColor($r('app.color.pc_text_hint'))
            .padding(8)
        } else if (this.stickers.length > 0) {
          StickerGrid({
            stickers: this.stickers,
            previewOf: this.previewOf
          })
        }
      }
    }
  }
}
/**
 * 鸿蒙桌面服务卡片 — 未读消息数 + 最新会话预览
 *
 * FormKit ArkTS 动态卡片 (2*2 / 2*4)
 * 显示: TGOH 应用名 + 未读总数(大字) + 最新会话名 + 最新消息预览
 * 点击: postCardAction router → 拉起主 Ability (EntryAbility) 打开 App
 *
 * 数据来源: 主 App 通过 formProvider.updateForm 推送 (FormCardUpdater);
 *           LocalStorageProp 从卡片数据存储读取。
 */

let STORAGE_KEY_UNREAD = 'totalUnread';
let STORAGE_KEY_NAME = 'latestName';
let STORAGE_KEY_PREVIEW = 'latestPreview';
let STORAGE_KEY_LABEL = 'unreadLabel';

@Entry
@Component
struct UnreadCountCard {
  // @Watch: LocalStorage 中数据被 updateForm 更新时, @LocalStorageProp 变化并触发回调,
  // 同步到 @State 使 UI 刷新 (aboutToAppear 仅执行一次, 无法感知后续更新)
  @LocalStorageProp(STORAGE_KEY_UNREAD) @Watch('onStorChange') storUnread: number = 0;
  @LocalStorageProp(STORAGE_KEY_NAME) @Watch('onStorChange') storName: string = '';
  @LocalStorageProp(STORAGE_KEY_PREVIEW) @Watch('onStorChange') storPreview: string = '';
  @LocalStorageProp(STORAGE_KEY_LABEL) @Watch('onStorChange') storLabel: string = '';
  @State totalUnread: number = 0;
  @State latestName: string = '';
  @State latestPreview: string = '';
  // 本地化标签: 卡片 UI 不支持 $r/resourceManager (report-B4-9 已证),
  // 由宿主 UnreadFormAbility.onAddForm 经 formBindingData 推送 (entry 资源取词)
  @State unreadLabel: string = '';

  onStorChange(): void {
    this.totalUnread = this.storUnread;
    this.latestName = this.storName;
    this.latestPreview = this.storPreview;
    this.unreadLabel = this.storLabel;
  }

  aboutToAppear(): void {
    this.onStorChange();
  }

  build() {
    Column() {
      // 顶栏: 图标 + 应用名 + 未读徽标
      Row() {
        // '💬' emoji 硬编码图标: 卡片 UI 不支持 $r → 无法用 Image 媒体资源替代 (report-B4-9),
        // 评估后保持 emoji 文本渲染 (R53 登记)
        Text('💬')
          .fontSize(16)
          .width(24)
          .height(24)
          .textAlign(TextAlign.Center)
        Text('TGOH')
          .fontSize(13)
          .fontColor('#333333')
          .layoutWeight(1)
          .margin({ left: 6 })
        if (this.totalUnread > 0) {
          Text(this.totalUnread > 99 ? '99+' : String(this.totalUnread))
            .fontSize(11)
            .fontColor('#FFFFFF')
            .backgroundColor('#FF3B30')
            .borderRadius(9)
            .padding({ left: 6, right: 6, top: 2, bottom: 2 })
        }
      }
      .width('100%')
      .height(32)

      // 未读总数大字
      Column() {
        Text(this.totalUnread > 0 ? String(this.totalUnread) : '—')
          .fontSize(36)
          .fontColor('#1F1F1F')
          .fontWeight(FontWeight.Bold)
        // 本地化文案来自宿主 formBindingData 推送 (卡片不支持 $r/resourceManager);
        // 空串仅为极端异常兜底 (onAddForm 恒推送该字段), 留白不渲染中文
        Text(this.unreadLabel)
          .fontSize(11)
          .fontColor('#999999')
          .margin({ top: 2 })
      }
      .layoutWeight(1)
      .justifyContent(FlexAlign.Center)

      // 最新会话预览 (有未读时显示)
      if (this.latestName.length > 0 && this.totalUnread > 0) {
        Column() {
          Text(this.latestName)
            .fontSize(12)
            .fontColor('#333333')
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .width('100%')
          Text(this.latestPreview)
            .fontSize(10)
            .fontColor('#999999')
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .width('100%')
            .margin({ top: 2 })
        }
        .width('100%')
        .padding({ top: 6, bottom: 6 })
      }
    }
    .width('100%')
    .height('100%')
    .padding(12)
    // 硬编码浅色底/深色文字: 卡片 UI 不支持 $r/resourceManager 换肤 (report-B4-9 已证),
    // 与 unread_count_card.json colorMode:"light" 声明一致 — 深色系统下恒白底为既定行为,
    // 不随系统色变化 (json 声明已于 R53 第二轮收敛为 "light")
    .backgroundColor('#FFFFFF')
    .onClick(() => {
      // 点击卡片 → 拉起主 Ability 打开 App
      postCardAction(this, {
        'action': 'router',
        'abilityName': 'EntryAbility',
        'params': {}
      });
    })
  }
}

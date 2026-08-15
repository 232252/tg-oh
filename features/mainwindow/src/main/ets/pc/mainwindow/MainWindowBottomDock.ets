import { SYM_MESSAGE, SYM_PERSON, SYM_GEAR } from '@tgoh/uicomponents';

/** dock 单项 (与原 dockItem 参数一一对应; 图标均为 Resource, 原 string 分支为死代码不搬) */
class DockItem {
  key: string = '';
  icon: Resource = SYM_MESSAGE;
  label: Resource = $r('app.string.chats_title');
  active: boolean = false;
  onClick: () => void = () => {};
  badge: number = 0;
}

/**
 * 底部 dock (1栏手机模式) — 由文件级 @Builder 重建为 V2 @ComponentV2。
 * 根因修复: 文件级 @Builder 传 class 实例属按值传递, 状态变量改变不引起 @Builder 内
 * UI 刷新 (官方 arkts-builder.md:119/210); 组件化后 viewMode/totalUnread @Param 直传,
 * 每次重渲染 buildDockItems 重建纯展示数据, 行为与原实现完全一致:
 * active 时 label 用 pc_accent 色否则 pc_text_secondary; badge>0 才显示角标, 超 99 显示 '99+'。
 * 底部安全区 (P0): EntryAbility setWindowLayoutFullScreen(true) 沉浸式下 dock 贴屏幕底缘,
 * 系统导航条/手势条区域会遮住图标 label — build() 内 expandSafeArea(SYSTEM, BOTTOM) 让系统
 * 在底缘自动加避让 padding (内容上移 inset), 背景仍铺满覆盖导航条区域; 布局高度保持 52vp 不变,
 * 与 HistoryPanel.keyboardInset 的 "减 dock 52vp" 避让量对齐 (见 HistoryPanel.ets:1551-1561)。
 * 范式同 TGSidebarHeader/PCPageShell 顶部安全区 (固定高容器直接 expand 由系统加 padding,
 * 禁止自算 inset 魔数 — REFACTOR §2.2 安全区行)。
 */
@ComponentV2
export struct BottomDock {
  @Param viewMode: string = 'dialogs';
  @Param totalUnread: number = 0;
  // ===== 回调 (普通成员: 父组件重渲染时重新赋值, 不参与依赖追踪) =====
  @Param onDockChats: () => void = () => {};
  @Param onContacts: () => void = () => {};
  @Param onSettings: () => void = () => {};

  /** 构建 dock 三项 (每次 build 重建纯展示数据, 读最新状态) */
  private buildDockItems(): DockItem[] {
    return [
      { key: 'chats', icon: SYM_MESSAGE, label: $r('app.string.chats_title'), active: this.viewMode === 'dialogs', onClick: () => { this.onDockChats(); }, badge: this.totalUnread },
      { key: 'contacts', icon: SYM_PERSON, label: $r('app.string.contacts_title'), active: false, onClick: () => { this.onContacts(); }, badge: 0 },
      { key: 'settings', icon: SYM_GEAR, label: $r('app.string.settings_title'), active: false, onClick: () => { this.onSettings(); }, badge: 0 }
    ];
  }

  build() {
    Row() {
      ForEach(this.buildDockItems(), (item: DockItem) => {
        Stack({ alignContent: Alignment.TopEnd }) {
          Column() {
            SymbolGlyph(item.icon)
              .fontSize(18)
              .fontColor([$r('app.color.pc_text_secondary')])
            Text(item.label)
              .fontSize(10)
              .fontColor(item.active ? $r('app.color.pc_accent') : $r('app.color.pc_text_secondary'))
              .fontWeight(item.active ? FontWeight.Medium : FontWeight.Normal)
              .margin({ top: 2 })
          }
          .width('100%')
          .height('100%')
          .justifyContent(FlexAlign.Center)
          .onClick(() => {
            item.onClick();
          })
          // 会话未读总数角标 (Android dock 同款, 超 99 显示 99+)
          if (item.badge > 0) {
            Text(item.badge > 99 ? '99+' : String(item.badge))
              .fontSize(9)
              .fontColor(Color.White)
              .backgroundColor($r('app.color.pc_red'))
              .borderRadius(8)
              .padding({ left: 5, right: 5, top: 1, bottom: 1 })
              .margin({ right: 22, top: 5 })
          }
        }
        .layoutWeight(1)
        .height('100%')
      }, (item: DockItem) => item.key)
    }
    .width('100%')
    .height(52)
    // P0 底部安全区: 沉浸式全屏 (setWindowLayoutFullScreen) 下 dock 位于屏幕底缘,
    // 无本属性时图标 label 被系统导航条/手势条遮挡 — expandSafeArea(SYSTEM, BOTTOM)
    // 后系统在底缘加避让 padding (内容上移, 背景铺满覆盖导航条区域), 布局总高仍为 52vp,
    // 键盘避让扣减量不变 (HistoryPanel.keyboardInset 减 dock 52vp, REFERENCE §3.2)
    .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.BOTTOM])
    .backgroundColor($r('app.color.pc_header'))
    .border({ width: { top: 1 }, color: $r('app.color.pc_divider') })
  }
}

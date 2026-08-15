import { rs } from '@tgoh/core';
import { PCStatusBar } from './PCStatusBar';

/**
 * PC 面板页面外壳: 统一顶栏 + 滚动内容区
 *
 * 消除 pc/ 各面板逐份拷贝的"顶栏(‹/✕)+Scroll"样板 (约 17 行/文件 × 40 文件)。
 * 首批接入: AdvancedPanel (范式), 后续批量迁移 12+ 个 ‹ 头面板。
 *
 * 用法:
 *   PCPageShell({ mode: 'back', title: '高级设置', onBack: () => {...} }) {
 *     ... 内容 (Scroll 内)
 *   }
 *
 * - mode: 'back' 渲染 ‹ 返回键 / 'close' 渲染 ✕ 关闭键 / 'none' 不渲染
 * - contentTopPadding: 内容区顶部留白, 默认 4 (与既有面板一致)
 * - scrollBar: 滚动条显示策略, 默认 Auto (需要无滚动条的面板可传 Off)
 * - actionText/onAction: 顶栏右侧操作按钮 (如 DownloadsPanel '清空'), 空字符串则不渲染
 * - contentContainer: 内容容器 'scroll' (默认, Scroll 包裹) | 'plain' (平铺, 由调用方提供
 *   List/Grid 等滚动容器; 用于 List 结构面板——List 不能嵌 Scroll, 否则破坏懒加载)
 * - contentBg: 内容区背景色 (默认 '' → pc_bg)。原根背景为 pc_header 的白底面板传入
 *   $r('app.color.pc_header') 即可铺满内容视口 (scroll 容器内 content 高度不定,
 *   content 内补背景无法铺满 → 底部露 pc_bg 色条, 此属性为正确解法)。
 *
 * 注意: @BuilderParam 仅保留 content 一个, 以满足 trailing lambda 初始化约束。
 */
@ComponentV2
export struct PCPageShell {

  /** 顶栏左侧按钮形态 */
  @Param mode: 'back' | 'close' | 'none' = 'back';
  /** 面板标题 */
  @Param title: Resource | string = '';
  /** mode='back' 时的返回回调 */
  @Param onBack: () => void = () => {};
  /** mode='close' 时的关闭回调 */
  @Param onClose: () => void = () => {};
  /** 顶栏右侧操作文本 (如 '清空'), 空则不渲染 */
  @Param actionText: string = '';
  /** 右侧操作按钮点击回调 */
  @Param onAction: () => void = () => {};
  /** 内容区顶部留白 */
  @Param contentTopPadding: number = 4;
  /** Scroll 滚动条显示策略 */
  @Param scrollBar: BarState = BarState.Auto;
  /** 内容容器: 'scroll' (默认) | 'plain' (List/Grid 面板用, 不包 Scroll) */
  @Param contentContainer: 'scroll' | 'plain' = 'scroll';
  /** 内容区背景 (默认 '' → pc_bg; 白底面板传 pc_header 铺满视口) */
  @Param contentBg: Resource | string = '';
  /** 主内容 */
  @BuilderParam content: () => void = this.emptyBuilder;
  /** 状态栏高度 (vp): 沉浸式窗口下顶栏内容下移避让 (同 TGChatHeader/TGSidebarHeader) */
  @Local statusBarTop: number = 0;
  /** 状态栏重测回调固定引用 (每次 measure 复用同一闭包, 防堆积; aboutToDisappear 注销) */
  private statusBarCb: (top: number) => void = (top: number) => {
    this.statusBarTop = top;
  };

  aboutToAppear(): void {
    PCStatusBar.measure(this.getUIContext(), this.statusBarCb);
  }

  aboutToDisappear(): void {
    // F21: 注销重测回调, 防闭包持实例泄漏 (组件销毁后不再收到窗口重测通知)
    PCStatusBar.unregister(this.statusBarCb);
  }

  @Builder
  emptyBuilder() {
  }


  build() {
    Column() {
      // 顶栏: 外层容器高度=48+状态栏高, 毛玻璃背景 expandSafeArea 覆盖状态栏,
      // 内层 Row 贴底不被压缩 (此前固定 48 被状态栏遮挡, 返回键/操作按钮不可点)
      Column() {
        Row() {
          if (this.mode === 'back') {
            Text('‹')
              .fontSize(20)
              .fontColor($r('app.color.pc_accent'))
              .width(36)
              .accessibilityText(rs('back', '返回'))
              .onClick(() => { this.onBack(); })
          } else if (this.mode === 'close') {
            Text('✕')
              .fontSize(15)
              .fontColor($r('app.color.pc_text_hint'))
              .width(36)
              .accessibilityText(rs('close', '关闭'))
              .onClick(() => { this.onClose(); })
          }
          Text(this.title)
            .fontSize(15)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.pc_text'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          Blank()
          if (this.actionText !== '') {
            Text(this.actionText)
              .fontSize(13)
              .fontColor($r('app.color.pc_text_secondary'))
              .onClick(() => { this.onAction(); })
          }
        }
        .width('100%')
        .height(48)
        .padding({ left: 8, right: 12 })
        .alignItems(VerticalAlign.Center)
      }
      .width('100%')
      .height(48 + this.statusBarTop)
      .justifyContent(FlexAlign.End)
      // 毛玻璃顶栏: 半透明底 pc_header_glass + COMPONENT_THIN 模糊
      .backgroundColor($r('app.color.pc_header_glass'))
      .backgroundBlurStyle(BlurStyle.COMPONENT_THIN)
      // expandSafeArea(SYSTEM, TOP): API 10+, 沉浸式窗口 (setWindowLayoutFullScreen) 下背景
      // 扩展覆盖状态栏区域; 陷阱: 固定高度容器直接 expand 会把内容压缩进 "48-状态栏高" 残片
      // (真机实测 96px-88px 仅剩 8px, 返回键/操作按钮塌陷不可点) — 本组件外层高度=48+statusBarTop
      // 且内容贴底 (justifyContent End), 仅毛玻璃背景扩展覆盖 (同 PCStatusBar/TGSidebarHeader 方案)
      .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP])

      if (this.contentContainer === 'plain') {
        // List/Grid 结构面板: 不包 Scroll, 由调用方在 content 内提供滚动容器 (List 不可嵌 Scroll)
        Column() {
          this.content()
        }
        .width('100%')
        .layoutWeight(1)
        .backgroundColor(this.contentBg !== '' ? this.contentBg : $r('app.color.pc_bg'))
      } else {
        Scroll() {
          Column() {
            this.content()
          }
          .width('100%')
          .padding({ top: this.contentTopPadding })
        }
        .layoutWeight(1)
        .scrollBar(this.scrollBar)
        .backgroundColor(this.contentBg !== '' ? this.contentBg : $r('app.color.pc_bg'))
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor($r('app.color.pc_bg'))
  }
}

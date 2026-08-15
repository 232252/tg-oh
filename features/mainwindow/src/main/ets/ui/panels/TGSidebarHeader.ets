import { rs } from '@tgoh/core';
import { SearchOverlay } from '@tgoh/search';
import { PCIconButton } from '@tgoh/uicomponents';
import { SYM_GEAR, SYM_BOOKMARK, SYM_EDIT, SYM_PERSON, SYM_MOON } from '@tgoh/uicomponents';
import { applyAppTheme } from '@tgoh/uicomponents';
import { PCStatusBar } from '@tgoh/uicomponents';
import { AppConfig } from '@tgoh/core';
import { window } from '@kit.ArkUI';
import { common } from '@kit.AbilityKit';

/**
 * 会话列顶栏 (左栏头部: 汉堡菜单 + 全局搜索 + 保存消息/新建聊天/联系人快捷入口)。
 * 从 MainWindow leftColumn Builder 头部区块提炼。
 * 搜索聚焦 (Ctrl+K) 与预填词状态在 MainWindow, 经 props 传入。
 * props: focusTick (Ctrl+K 聚焦全局搜索, 值变化触发) / prefillQuery (全局搜索预填词) /
 *        showActions (2栏以上显示快捷按钮, 原 colState().showLeft)。
 * 回调: onSettings (齿轮矢量符号 → 设置抽屉) / onSaved (SYM_BOOKMARK 保存的消息) / onNewChat (SYM_EDIT) / onContacts (SYM_PERSON)。
 * 样式与 MainWindow 原实现逐像素一致 (搜索框 layoutWeight 容器防溢出)。
 * 沉浸式修复: expandSafeArea(TOP) 直接挂在固定高 Row 上会把内容压成
 *   "48vp-状态栏高" 残片 (真机 96-88=8px, 齿轮/搜索框全部不可点);
 *   改为外层 Column 高度=48+状态栏高, 内容贴底, 毛玻璃扩展覆盖状态栏。
 */
@ComponentV2
export struct TGSidebarHeader {
  @Param focusTick: number = 0;
  @Param prefillQuery: string = '';
  @Param showActions: boolean = false;
  @Param onSettings: () => void = () => {};
  @Param onSaved: () => void = () => {};
  @Param onNewChat: () => void = () => {};
  @Param onContacts: () => void = () => {};
  /** 状态栏高度 (vp): 沉浸式窗口下顶栏内容下移避让, 否则被状态栏压缩 */
  @Local statusBarTop: number = 0;
  /** 窗口尺寸监听句柄 (aboutToDisappear 解除, 防监听泄漏) */
  private windowRef: window.Window | undefined = undefined;
  /** 组件销毁标志 (getLastWindow 异步回调可能晚于 aboutToDisappear, 防销毁后注册监听) */
  private destroyed: boolean = false;
  /** 窗口尺寸监听回调引用 (off 需传同引用, 避免误移除同窗口的其他监听) */
  private sizeCb: () => void = () => {
    this.measureStatusBar();
  };
  /** 状态栏重测回调固定引用 (F21: 每次重测复用同一闭包, 同引用去重不重复注册; aboutToDisappear 注销防泄漏) */
  private statusBarCb: (top: number) => void = (top: number) => {
    this.statusBarTop = top;
  };

  aboutToAppear(): void {
    this.destroyed = false;
    this.measureStatusBar();
    // 窗口尺寸/安全区变化 → 重测状态栏高度 (原仅 aboutToAppear 测一次, 窗口移动/旋转后避让失效)
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      // window.getLastWindow(ctx): 异步取当前窗口实例 (入参为宿主 UIAbilityContext; API 12 起标记
      // deprecated, UIContext.getWindow 未全版本可用前沿用此路径, 见 docs/pitfalls/kit-arkui.md);
      // 取窗失败 Promise reject, 由下方 catch 保持初始测量值
      window.getLastWindow(ctx).then((win: window.Window) => {
        // 组件已销毁: 丢弃句柄, 不再注册监听 (销毁前已注册的由 aboutToDisappear 解除)
        if (this.destroyed) return;
        this.windowRef = win;
        // on('windowSizeChange'): 窗口尺寸变化事件 (窗口移动/缩放/旋转均触发); 回调须与 off 同引用,
        // 无参 off 会清空同窗全部同类型监听 (docs/pitfalls/kit-arkui.md 陷阱2)
        win.on('windowSizeChange', this.sizeCb);
      }).catch(() => {
        // getLastWindow 失败: 保持初始测量值
      });
    } catch (e) {
      // 测量失败: 保持初始值
    }
  }

  /** 测量状态栏高度 (vp, 异步回调; F21: 复用固定闭包, 同引用去重不重复注册) */
  private measureStatusBar(): void {
    PCStatusBar.measure(this.getUIContext(), this.statusBarCb);
  }

  /** 夜间模式快捷开关 (spec §17.3 主菜单开关, 快速切换; 与设置→外观三档循环互补):
   *  直接锁定深/浅两档 (auto 场景等效锁定当前生效档), 写 AppConfig 持久化后
   *  经 ThemeApplier.applyAppTheme 双轨即时生效 (V1 资源 + 系统栏 + V2 tokens,
   *  与 SettingsPanel 设置切换同实现, R52 X22) */
  private toggleNightMode(): void {
    const cfg = AppConfig.getInstance();
    const dark = !cfg.darkMode;
    cfg.themeMode = dark ? 'dark' : 'light';
    cfg.darkMode = dark;
    cfg.save().catch(() => {});
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    applyAppTheme(ctx, cfg.themeMode, dark);
  }

  aboutToDisappear(): void {
    this.destroyed = true;
    if (this.windowRef !== undefined) {
      try {
        // off('windowSizeChange', 同引用回调): 仅解绑本组件注册的监听, 不误伤同窗口其他监听 (同窗允许多监听共存)
        this.windowRef.off('windowSizeChange', this.sizeCb);
      } catch (e) {
        // 监听解除失败: 忽略
      }
      this.windowRef = undefined;
    }
    // F21: 注销状态栏重测回调 (防闭包持实例泄漏)
    PCStatusBar.unregister(this.statusBarCb);
  }

  build() {
    Column() {
      Row() {
        // 设置入口 (tdesktop 左上角; ☰ emoji → SYM_GEAR 矢量符号, 直接复用 PCIconButton 悬停/按压反馈)
        PCIconButton({
          icon: SYM_GEAR,
          tip: rs('settings_title', '设置'),
          color: $r('app.color.pc_text'),
          btnSize: 40,
          action: () => {
            this.onSettings();
          }
        })
        // 夜间模式快捷开关 (spec §17.3 主菜单开关; 快速切换深/浅, 详见 toggleNightMode)
        PCIconButton({
          icon: SYM_MOON,
          tip: rs('night_mode', '夜间模式'),
          color: $r('app.color.pc_text'),
          btnSize: 40,
          action: () => {
            this.toggleNightMode();
          }
        })
        // 搜索框必须包 layoutWeight 容器: SearchOverlay 内部 width('100%')
        // 直接放 Row 里会溢出, 把右侧按钮挤出屏幕 (设置/联系人不可见的根因)
        Column() {
          SearchOverlay({ focusTick: this.focusTick, prefillQuery: this.prefillQuery })
        }
        .layoutWeight(1)
        .height(48)
        .justifyContent(FlexAlign.Center)
        // 全局搜索承载取舍 (REFACTOR §6「搜索」行 / REFERENCE §3.5; 第 1 波遗留 #23,
        // docs/REFACTOR-TRACKING.md:198 已闭环):
        // 契约允许「bindSheet 或窗口级锚定 overlay」二选一, 本处保留锚定 overlay —
        // ① tdesktop 全局搜索是「顶栏输入框 + 即时下拉结果」复合控件语义, 非独立面板;
        //    bindSheet 的 detents/dragBar/showClose/遮罩形态与之冲突 (输入→下拉即时
        //    联动 + Ctrl+K 聚焦 + Esc 分层 + 透明点击层收起 + 键盘导航均绑定锚定形态,
        //    迁 Sheet 需重写且无功能增益);
        // ② 浮层已 position 脱离布局流 (SearchOverlay build), 宿主 48vp 固定高不参与
        //    浮层尺寸计算, 无 .clip 不裁切溢出; 显隐全 @Local — 契约 §3 十条合规;
        // ③ 下拉浮层溢出 48vp 头向下展开, 须盖住后声明的 DialogsScreen 列表: zIndex
        //    官方约束仅「同一容器内兄弟组件」生效 (ts-universal-attributes-z-order
        //    示例3: 跨容器无效), 挂在搜索框容器 (Row 子级) 只对 Row 内兄弟生效,
        //    抬升不了列表 — zIndex(10) 改挂本组件根 Column, 与 DialogsScreen 在
        //    LeftColumn 内同层, 整棵子树 (搜索浮层 + 透明点击层) 随之提升绘制/命中顺序。
        // 新建聊天/联系人: 2栏以上显示
        if (this.showActions) {
          // 保存的消息快捷入口 (已替换 SYM_BOOKMARK)
          PCIconButton({
            icon: SYM_BOOKMARK,
            tip: rs('saved_messages', '保存的消息'),
            action: () => {
              this.onSaved();
            }
          })
          // 新建聊天 (已替换 SYM_EDIT)
          PCIconButton({
            icon: SYM_EDIT,
            tip: rs('new_chat_menu', '新建聊天'),
            action: () => {
              this.onNewChat();
            }
          })
          // 联系人 (已替换 SYM_PERSON)
          PCIconButton({
            icon: SYM_PERSON,
            tip: rs('contacts_title', '联系人'),
            action: () => {
              this.onContacts();
            }
          })
        }
      }
      .width('100%')
      .height(48)
      .padding({ left: 6, right: 6 })
      .alignItems(VerticalAlign.Center)
    }
    .width('100%')
    .height(48 + this.statusBarTop)
    .justifyContent(FlexAlign.End)
    // 全局搜索浮层 zIndex 挂本组件根 (取舍注释③): 与 DialogsScreen 在 LeftColumn 内
    // 同层兄弟, 整棵子树 (含搜索下拉浮层/透明点击层) 提升绘制与命中顺序,
    // 浮层才能盖住后声明的会话列表 (zIndex 仅同一容器内兄弟组件生效)
    .zIndex(10)
    // 毛玻璃顶栏 (系统级质感, TG iOS 风; 半透明底 + COMPONENT_THIN 材质)
    .backgroundColor($r('app.color.pc_header_glass'))
    .backgroundBlurStyle(BlurStyle.COMPONENT_THIN)
    // 沉浸式: 外层容器扩展安全区, 毛玻璃覆盖状态栏; 内容 (内层 Row) 贴底不被压缩
    .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP])
    .border({ width: { bottom: 1 }, color: $r('app.color.pc_divider') })
  }
}

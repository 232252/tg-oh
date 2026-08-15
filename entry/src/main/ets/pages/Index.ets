import { TDLibService, TDAuthState } from '@tgoh/core';
import lazy { LoginScreen } from '@tgoh/mainwindow';
import lazy { MainWindow } from '@tgoh/mainwindow';
import { Session } from '@tgoh/core';
import { Dialogs } from '@tgoh/core';
import { History } from '@tgoh/core';
import { StoriesStore } from '@tgoh/core';
import { AccountManager } from '@tgoh/core';
import { NotificationCenter, TGEvent } from '@tgoh/core';
import { SYM_EXCLAMATION } from '@tgoh/uicomponents';
// v3 返回栈 (契约 §2.1): 系统返回唯一入口 = 本页 onBackPress 页面回调 → BackDispatcher.handle()。
// lazy import 仅支持组件; BackDispatcher 为纯逻辑类 → 静态导入 '@tgoh/core' (第 4 波 W10 收尾,
// 不再经 mainwindow 桶, 避免 60+ 文件模块图随 entry 启动求值)。
import { BackDispatcher } from '@tgoh/core';

/**
 * 根页面: 登录态分发 (多账号)
 * 未登录 → LoginScreen (V2 设计系统)
 * 已登录 → MainWindow (PC 风三栏); 密码锁遮挡层由 MainWindow 内部 lockNeeded 驱动 (主界面常驻不销毁)
 * native 加载失败 → 错误提示
 * 两个大组件 (LoginScreen/MainWindow, 均千行级) 改 lazy import ——
 *   compileSdkVersion=26 > 12, 可直接使用 lazy 语法 (此前因 compatibleSdkVersion=12 门控回退)。
 *   冷启动收益: 未登录用户不加载 MainWindow 及其 60+ 面板 import 链, 已登录用户不加载 LoginScreen。
 *   (v3 返回栈起: BackDispatcher 曾静态导入自 @tgoh/mainwindow barrel, 该模块图随 entry 启动求值 —
 *   收益仅剩组件 lazy 注册 + 首帧同步加载无闪烁。第 2 波 R1 已把 Dispatcher 下沉 @tgoh/core
 *   (commons/core/.../service/BackDispatcher.ets, 纯逻辑), mainwindow 桶经 MainWindowBackNav.ets
 *   re-export 兼容旧消费方。第 4 波 W10 收尾: 本文件与 EntryAbility 两处静态直引均已改 '@tgoh/core'
 *   (全仓静态引用 mainwindow 桶清零), 冷启动仅 lazy 组件图 (LoginScreen/MainWindow) 按需求值。)
 *   风险控制: 二者均仅本文件引用 (无 re-export), 且首帧分发即用 (登录态确定后同步加载, 无延迟闪烁)。
 */
@Entry
@ComponentV2
struct Index {
  @Local authState: TDAuthState = TDAuthState.None;
  @Local loadFailed: boolean = false;
  /** TDLib 恢复中启动屏 (loadContent 前置后, 恢复完成前不闪现登录页) */
  @Local restoring: boolean = true;
  private bootstrapped: boolean = false;
  private restoreDoneCb: (...args: Object[]) => void = () => {
    this.restoring = false;
  };
  /** 登录态回调提为实例字段: aboutToDisappear 可退订, 防 Ability 重建后回调累积重复注册 */
  private authCb: (state: TDAuthState) => void = (state: TDAuthState) => {
    this.authState = state;
    if (state === TDAuthState.Ready) {
      if (this.bootstrapped) {
        // 多账号 — 首次 bootstrap 已执行过 (账号0), 新账号登录完成:
        // switchTo 已 dispose+reset 数据层, 这里补订阅/重载 (start/load 均有内部守卫, 幂等)
        History.getInstance().start();
        // Stories 全局接线 (R34 FIX-S3/R33-L1): 订阅 TDLib 故事事件流 (start 幂等, 重复调用无副作用)
        StoriesStore.getInstance().start();
        Session.getInstance().loadMe();
        Dialogs.getInstance().load();
        // 新账号登录完成 → 登记到多账号注册表 (否则重启后 restoreAll 不恢复该账号, 需重新登录)
        AccountManager.getInstance().registerCurrent();
      } else {
        this.bootstrap();
      }
    }
  };

  aboutToAppear(): void {
    this.loadFailed = TDLibService.getInstance().isLoadFailed();
    this.authState = TDLibService.getInstance().getAuthState();
    TDLibService.getInstance().onAuthState(this.authCb);
    // 恢复完成收起启动屏 (EntryAbility 已改 postSticky 补投; 此处再加兜底:
    // 订阅时授权态已离开 None → 恢复已完成, 直接收起, 双保险防卡启动屏)
    NotificationCenter.getInstance().observe(TGEvent.RestoreDone, this.restoreDoneCb);
    if (this.authState !== TDAuthState.None) {
      this.restoring = false;
    }
  }

  aboutToDisappear(): void {
    NotificationCenter.getInstance().remove(TGEvent.RestoreDone, this.restoreDoneCb);
    TDLibService.getInstance().removeAuthStateListener(this.authCb);
  }

  /**
   * 页面级返回回调 (契约 §2.1, v3 返回栈唯一系统入口):
   * true=已消费 (应用不退), false=放行 (落 EntryAbility 双击退出/系统默认)。
   * 禁止在本文件再 post(BackRequested) — 返回真源只经 Dispatcher。
   * onBackPress 是 @Entry 页生命周期方法, 不是属性修饰器 (勿挂组件属性链)。
   */
  onBackPress(): boolean {
    return BackDispatcher.handle();
  }

  /** 登录就绪: 启动数据层 (全局事件订阅 + 会话列表 + 当前账号)。防重复执行。 */
  private bootstrap(): void {
    if (this.bootstrapped) return;
    this.bootstrapped = true;
    History.getInstance().start();
    // Stories 全局接线 (R34 FIX-S3/R33-L1): 订阅 TDLib 故事事件 (updateChatActiveStories/
    // updateStory/updateStoryPostSucceeded 等) — 圆环/查看器/发布回灌数据落地
    StoriesStore.getInstance().start();
    Session.getInstance().loadMe();
    Dialogs.getInstance().load();
    // 登录成功 → 登记到多账号注册表
    AccountManager.getInstance().registerCurrent();
  }

  build() {
    // v3 返回栈 (契约 §2.1): 本页为 @Entry 根页面, 单一根容器承载全部分发分支,
    // 根容器挂系统返回唯一入口; 每次系统返回同步经 BackDispatcher.handle() 分层消费 (一次只关最上层)。
    Stack() {
      if (this.loadFailed) {
        Column() {
          // SymbolGlyph 系统符号组件 (API 11+): 按符号资源直接渲染矢量符号, 无需图片资源;
          // 色值随 .fontColor([...]) 数组首个元素, 此处沿用加载失败文案同色 pc_text_secondary
          // (双主题自适应); 符号本体 SYM_EXCLAMATION = sys.symbol.exclamationmark_triangle (PCSymbols.ets:72)
          SymbolGlyph(SYM_EXCLAMATION)
            .fontSize(48)
            .fontColor([$r('app.color.pc_text_secondary')])
            .margin({ bottom: 16 })
          Text($r('app.string.tdlib_load_failed'))
            .fontSize(18)
            .fontWeight(FontWeight.Medium)
            .margin({ bottom: 8 })
          Text($r('app.string.tdlib_libs_hint'))
            .fontSize(13)
            .fontColor($r('app.color.pc_text_secondary'))
            .textAlign(TextAlign.Center)
            .margin({ left: 32, right: 32 })
        }
        .width('100%')
        .height('100%')
        .justifyContent(FlexAlign.Center)
        .backgroundColor($r('app.color.pc_bg'))
      } else if (this.restoring && this.authState !== TDAuthState.Ready) {
        // TDLib 恢复中启动屏 (UI 先行, 恢复完成后 RestoreDone 事件收起)
        Column() {
          LoadingProgress()
            .width(40)
            .height(40)
            .color($r('app.color.pc_accent'))
            .margin({ bottom: 12 })
          Text($r('app.string.app_starting'))
            .fontSize(13)
            .fontColor($r('app.color.pc_text_hint'))
        }
        .width('100%')
        .height('100%')
        .justifyContent(FlexAlign.Center)
        .backgroundColor($r('app.color.pc_bg'))
      } else if (this.authState === TDAuthState.Ready) {
        // 密码锁遮挡层已移入 MainWindow 根 Stack (lockNeeded 驱动, 主界面常驻不销毁)
        MainWindow()
      } else {
        // 新架构登录屏 (V2 状态 + 设计系统), 替代旧 LoginPanel
        LoginScreen()
      }
    }
    .width('100%')
    .height('100%')
  }
}

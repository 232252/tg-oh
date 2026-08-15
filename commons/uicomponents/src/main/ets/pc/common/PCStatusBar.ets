import { window } from '@kit.ArkUI';
import { common } from '@kit.AbilityKit';
import { Logger } from '@tgoh/core';

const L: Logger = Logger.module('PCStatusBar');

/**
 * 状态栏高度工具 (沉浸式窗口顶栏避让)
 * 窗口若设置 setWindowLayoutFullScreen(true) (EntryAbility 阶段1 沉浸式),
 * 内容从 y=0 布局, 组件不会自动避让状态栏;
 * 固定高度顶栏 (如 48vp) 直接 expandSafeArea(TOP) 会把内容压缩到
 * "48vp - 状态栏高" 的残片中 (真机实测: 96px-88px 仅剩 8px, 齿轮/搜索框全部塌陷不可点)。
 * 正确做法: 外层容器高度 = 内容高 + 状态栏高, 内容贴底 (justifyContent End),
 * 毛玻璃背景 expandSafeArea 扩展覆盖状态栏。
 * F35: 测量结果缓存 (4 处调用点不再各自重复 getLastWindow 查询) +
 * 窗口避让区监听 (旋转/分屏/折叠 → 重测并通知已注册调用方, 原仅 aboutToAppear 测一次;
 * 状态栏高度单独变化走 avoidAreaChange 事件, 见 docs/pitfalls/kit-arkui.md §1.1)。
 * 第3波 P0: 补底部安全区测量 — 回调签名 (top, bottom) => void, 第二参为底部安全区高度 (vp),
 * 供 dock / Composer / TGPlayerBar 垫底消费: TYPE_SYSTEM bottomRect (三键导航条) 与
 * TYPE_NAVIGATION_INDICATOR bottomRect (手势条, API 12+) 取大合并, 两分量分别落盘、
 * 事件按类型更新 (沉浸式全屏窗口系统不自动避让底栏, 见契约 §2.2 安全区行)。
 * 兼容性: 已有调用方回调仅声明 (top: number) 者无需改动 — 少参回调自动忽略第二参,
 * 注册/注销机制不变。
 */
export class PCStatusBar {
  /** 缓存测量结果 (vp; -1=未测量)。0 为合法结果 (非沉浸/获取失败) */
  private static cachedTop: number = -1;
  /** 底部安全区缓存 (vp; 与 cachedTop 同一次测量同生共死, 语义相同) */
  private static cachedBottom: number = -1;
  /** 底部安全区两分量 (px, 各自事件/查询落盘, 交付取大): TYPE_SYSTEM 三键导航条 + 手势条 */
  private static sysBottom: number = 0;
  private static indBottom: number = 0;
  /** 测量在途标志: 启动期 4 处调用点并发首测时只发一次 getLastWindow */
  private static measuring: boolean = false;
  /** 已注册回调 (旋转/分屏重测后通知; 同引用去重, 组件销毁经 unregister 移除;
   *  F18: 不再 16 上限 shift 淘汰——打开面板会挤掉常驻顶栏回调致旋转后避让塌陷, 仅超 32 打日志警告防异常堆积) */
  private static liveCbs: Array<(top: number, bottom: number) => void> = [];
  /** avoidAreaChange 监听回调引用 (static 保存: off 无参=清空同窗全部同类型监听,
   *  注销必须带同引用, kit-arkui.md §1.1; 当前进程级单例 + 主窗口生命周期≈进程无 off 时机,
   *  多窗口落地后按窗口句柄 off 重挂, 见 status-050) */
  private static onAvoidAreaChange: ((data: window.AvoidAreaOptions) => void) | null = null;

  /**
   * 异步测量窗口安全区 (vp), 回调第二参为底部安全区 (dock/Composer/TGPlayerBar 垫底用);
   * 值 0 表示非沉浸/获取失败 (按无避让渲染)。已有仅用顶部的调用方无需改动 —
   * 回调只声明 (top: number) 时第二参自动忽略, 注册/注销机制不变。
   */
  static measure(uiContext: UIContext, cb: (top: number, bottom: number) => void): void {
    // 缓存命中: 立即回调 (调用方旋转/分屏重测时不再重复查窗)
    if (PCStatusBar.cachedTop >= 0) {
      cb(PCStatusBar.cachedTop, PCStatusBar.cachedBottom);
    }
    // 注册重测通知回调 (同引用去重, 防 TGSidebarHeader 高频 measure 堆积)
    if (PCStatusBar.liveCbs.indexOf(cb) < 0) {
      // F18: 原 16 上限 shift 淘汰最旧会把常驻组件 (TGSidebarHeader/TGChatHeader) 槽位挤掉,
      // 旋转后避让塌陷; 调用方均在 aboutToDisappear 注销 (F21), 正常不堆积, 仅超 32 打日志警告
      if (PCStatusBar.liveCbs.length >= 32) {
        L.warn('PCStatusBar 回调堆积: %{public}d', PCStatusBar.liveCbs.length); // 日志串: 工具豁免, 不资源化 (R25 归类)
      }
      PCStatusBar.liveCbs.push(cb);
    }
    // 已测得或首测在途 → 窗口监听已就绪, 不必重复查询
    if (PCStatusBar.cachedTop >= 0 || PCStatusBar.measuring) return;
    PCStatusBar.measuring = true;
    PCStatusBar.measureOnce(uiContext);
  }

  /**
   * 注销重测通知回调 (组件 aboutToDisappear 调用)。
   * F21: 原回调永久存于 liveCbs, 组件销毁后闭包持实例泄漏, 注销后不再收到通知。
   * F18: 已移除 16 上限 shift 淘汰 (会挤掉常驻顶栏回调槽位), 堆积防护改为超 32 打日志警告,
   * 正常收敛依赖调用方注销兜底。
   */
  static unregister(cb: (top: number, bottom: number) => void): void {
    const i = PCStatusBar.liveCbs.indexOf(cb);
    if (i >= 0) {
      PCStatusBar.liveCbs.splice(i, 1);
    }
  }

  /** 首次测量 + 注册避让区变化监听 (旋转/分屏/折叠 → 重测并通知全部已注册回调) */
  private static measureOnce(uiContext: UIContext): void {
    try {
      const ctx = uiContext.getHostContext() as common.UIAbilityContext;
      // window.getLastWindow: 官方语义 — 获取应用最后创建的窗口 (Promise<Window>);
      // API 12 起标记 deprecated, 但 UIContext 尚无全版本可用的 getWindow() → 项目沿用
      // + 外层 catch 兜底 (取窗失败不悬挂, 按 0 通知), 见 docs/pitfalls/kit-arkui.md §1.4
      window.getLastWindow(ctx).then((win: window.Window) => {
        try {
          // win.on('avoidAreaChange'): 官方语义 — 窗口安全区变化监听 (状态栏/刘海/导航条
          // 变化触发), 回调携带最新 AvoidAreaOptions { type, area }; 官方建议: 避让变化
          // 必须走本事件取 data.area —— on('windowSizeChange') 回调内查 getWindowAvoidArea
          // 会拿到陈旧避让数据 (docs/pitfalls/kit-arkui.md §1.1 / ARKUI_API_USAGE.md §6);
          // 陷阱: off 无参=清空同窗全部同类型监听, 注销须带回调引用 → 引用存 static 字段
          PCStatusBar.onAvoidAreaChange = (data: window.AvoidAreaOptions) => {
            PCStatusBar.queryAvoidArea(data, win, uiContext);
          };
          win.on('avoidAreaChange', PCStatusBar.onAvoidAreaChange);
        } catch (e) {
          // 监听注册失败: 仅保留首次测量结果 (行为同原单次测量)
        }
        PCStatusBar.queryAvoidArea(null, win, uiContext);
      }).catch(() => {
        // 取窗失败: 不落缓存, 下次 measure 可重试 (回调仍按 0 通知)
        PCStatusBar.measuring = false;
        PCStatusBar.notify(0, 0);
      });
    } catch (e) {
      PCStatusBar.measuring = false;
      PCStatusBar.notify(0, 0);
    }
  }

  /**
   * 读安全区 → 落缓存并通知全部已注册回调。
   * event 非空: 用 avoidAreaChange 事件携带的最新安全区 (官方推荐, 避免回调内再查窗的陈旧值);
   * event 为空: 首次测量, 走 getWindowAvoidArea 主动查询。
   * 底部安全区取两来源取大: TYPE_SYSTEM.bottomRect (三键导航条) 与
   * TYPE_NAVIGATION_INDICATOR.bottomRect (手势条, API 12+); 两分量各自落盘, 事件按类型分别更新。
   */
  private static queryAvoidArea(event: window.AvoidAreaOptions | null, win: window.Window, uiContext: UIContext): void {
    if (event !== null && event.type === window.AvoidAreaType.TYPE_NAVIGATION_INDICATOR) {
      // 手势条单独变化 (沉浸/非沉浸切换、导航形态切换): 只更新底部分量, 顶栏保持已缓存值
      // (绝不能把 top 重置为 0 再 settle, 否则顶栏避让塌陷)
      PCStatusBar.indBottom = event.area.bottomRect.height;
      const bottom = Math.max(PCStatusBar.sysBottom, PCStatusBar.indBottom);
      PCStatusBar.settle(PCStatusBar.cachedTop >= 0 ? PCStatusBar.cachedTop : 0,
        bottom > 0 ? uiContext.px2vp(bottom) : 0);
      return;
    }
    let top = 0;
    if (event !== null && event.type === window.AvoidAreaType.TYPE_SYSTEM) {
      // AvoidAreaOptions.area: 事件携带的最新安全区 (px), topRect.height 即状态栏高度,
      // bottomRect.height 即三键导航条高度; 过滤 type: 事件可能由任意避让区 (刘海/键盘等) 变化触发
      top = event.area.topRect.height;
      PCStatusBar.sysBottom = event.area.bottomRect.height;
    } else {
      // 首次测量或无关类型事件: 主动查询两来源
      try {
        // getWindowAvoidArea(TYPE_SYSTEM): 官方语义 — 返回窗口安全区 (AvoidArea 矩形组),
        // topRect.height 即状态栏高度 (px); 陷阱: 2in1 自由窗口该类型恒空 → 0 兜底
        // (kit-arkui.md §1.3); 仅用于首次测量, 后续变化走 avoidAreaChange 事件
        const area = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_SYSTEM);
        top = area.topRect.height;
        PCStatusBar.sysBottom = area.bottomRect.height;
      } catch (e) {
        top = 0;
        PCStatusBar.sysBottom = 0;
      }
      try {
        const ind = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_NAVIGATION_INDICATOR);
        PCStatusBar.indBottom = ind.bottomRect.height;
      } catch (e) {
        // 手势条查询失败/不支持: 按 0 处理, 底部安全区退化为三键导航条分量
        PCStatusBar.indBottom = 0;
      }
    }
    // px2vp: UIContext 像素→vp 单位换算 (绑定本窗口密度, 与全局 px2vp 等价但上下文内更规范)
    const bottom = Math.max(PCStatusBar.sysBottom, PCStatusBar.indBottom);
    PCStatusBar.settle(top > 0 ? uiContext.px2vp(top) : 0, bottom > 0 ? uiContext.px2vp(bottom) : 0);
  }

  /** 落缓存 + 通知 (逐回调 try/catch: 调用方组件可能已销毁, 不影响其他回调) */
  private static settle(top: number, bottom: number): void {
    PCStatusBar.cachedTop = top;
    PCStatusBar.cachedBottom = bottom;
    PCStatusBar.measuring = false;
    PCStatusBar.notify(top, bottom);
  }

  private static notify(top: number, bottom: number): void {
    for (const cb of PCStatusBar.liveCbs) {
      try {
        cb(top, bottom);
      } catch (e) {
        // 回调对应组件已销毁: 忽略
      }
    }
  }
}

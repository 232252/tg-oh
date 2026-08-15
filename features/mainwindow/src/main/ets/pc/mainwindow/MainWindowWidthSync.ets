import { common } from '@kit.AbilityKit';
import { UIContext, display, window } from '@kit.ArkUI';
import { deviceInfo } from '@kit.BasicServicesKit';
import { LARGE_SCREEN_VP, ColumnWidthController } from './WindowLayout';

/** 左栏宽比例持久化限幅 (pc_left_ratio; 粗粒度存储守卫, 换算后仍按 LEFT_MIN/LEFT_MAX 像素钳制, 保证拖拽手感) */
export const LEFT_RATIO_MIN: number = 0.2;
export const LEFT_RATIO_MAX: number = 0.45;

/** 扩展列宽可拖拽 (pc_ext_ratio; 像素钳制 EXT_MIN/EXT_MAX, 换算后仍按像素钳制, 保证消息栏不被挤没) */
export const EXT_MIN: number = 280;
export const EXT_MAX: number = 480;
export const EXT_RATIO_MIN: number = 0.2;
export const EXT_RATIO_MAX: number = 0.5;

/** 详情列宽可拖拽 (pc_info_ratio; 像素钳制 INFO_MIN/INFO_MAX, 换算后仍按像素钳制, 保证消息栏不被挤没) */
export const INFO_MIN: number = 260;
export const INFO_MAX: number = 420;
export const INFO_RATIO_MIN: number = 0.2;
export const INFO_RATIO_MAX: number = 0.45;

/**
 * 窗口宽度真实初始化/换算 (从 MainWindow.initWindowWidth/readWindowWidth/applyWindowWidth 拆出)。
 * 三路兜底保证 colState 首帧即用真实宽度, 不再依赖"默认 1280 + onAreaChange 首帧"
 * (首帧 onAreaChange 可能不触发/触发晚, 卡 1280 会让手机/平板按 3 栏渲染,
 *  消息栏被挤没 → "点击会话没反应/边上不显示"):
 *  1. display 屏幕 vp 宽 (同步最可靠, 全屏启动时窗口宽=屏幕宽; 顺带判定大屏设备)
 *  2. window.getLastWindow 异步读取 (自由窗口/分屏场景窗口宽<屏幕宽, 失败延迟重试)
 *  3. onAreaChange 实时驱动 (窗口后续变化, 见 MainWindow.build 底部)
 */
/** 三列宽控制器集合 (ColumnWidthController 实例由 MainWindow.aboutToAppear 创建, 经闭包注入) */
export interface WidthSyncControllers {
  left: ColumnWidthController | null;
  ext: ColumnWidthController | null;
  info: ColumnWidthController | null;
}

export class WindowWidthSync {
  private getWidth: () => number;
  private setWidth: (w: number) => void;
  private controllers: () => WidthSyncControllers;
  /** 大屏/强制单栏标记写回 (isLargeScreen/forceSingleColumn 由 MainWindow 持有, 见 onFlags 回调) */
  private onFlags: (isLargeScreen: boolean, forceSingleColumn: boolean) => void;
  /** UI 上下文 (getHostContext/px2vp 需在 aboutToAppear 后调用; 经构造注入) */
  private getUIContext: () => UIContext;
  /** 已销毁标记 (dispose 后丢弃在途回调/不再重试, 防访问已释放的 UI 上下文) */
  private disposed: boolean = false;
  /** 重试定时器句柄 (dispose 时清理, 防组件销毁后定时器触发) */
  private retryTimer: number = 0;

  constructor(
    getWidth: () => number,
    setWidth: (w: number) => void,
    controllers: () => WidthSyncControllers,
    onFlags: (isLargeScreen: boolean, forceSingleColumn: boolean) => void,
    getUIContext: () => UIContext,
  ) {
    this.getWidth = getWidth;
    this.setWidth = setWidth;
    this.controllers = controllers;
    this.onFlags = onFlags;
    this.getUIContext = getUIContext;
  }

  /** 窗口宽度真实初始化 (aboutToAppear 调用) */
  init(): void {
    // 设备类型/屏幕尺寸形态判定 + 同步宽度兜底 (含折叠屏展开态兜底, 见 evaluateForm)
    this.evaluateForm();
    // L6: 形态切换事件订阅 (折叠屏展开/闭合等 deviceForm 变化 → 重评强制单栏/大屏标记,
    // 原 init 一次性判定无重评; display.on('foldStatusChange') 官方 @since 10 (SDK d.ts 核实,
    // 兼容基线 22 内可用, 非折叠屏注册后静默不触发))
    try {
      display.on('foldStatusChange', this.foldCb);
    } catch (e) {
      // 注册失败 (异常环境): 保持一次性判定, 由窗口读取/onAreaChange 兜底
    }
    // 2) 异步: 真实窗口宽 (自由窗口/分屏时窗口宽 < 屏幕宽), 失败延迟重试 2 次
    this.readWindowWidth(0);
  }

  /** 设备形态判定 + 屏幕宽度同步兜底 (init 首帧与 foldStatusChange 形态切换共用):
   *  手机 (含折叠屏展开态) 强制单栏, 平板/2in1 走响应式多栏;
   *  display 屏幕 vp 宽兜底 (全屏启动时窗口宽=屏幕宽) 顺带判定大屏设备。 */
  private evaluateForm(): void {
    // 0) 设备类型判定: 手机 (含折叠屏展开态) 强制单栏, 平板/2in1 走响应式多栏
    let forceSingleColumn: boolean = false;
    try {
      forceSingleColumn = deviceInfo.deviceType === 'phone';
    } catch (e) {
      forceSingleColumn = false;
    }
    this.onFlags(false, forceSingleColumn);
    // 1) 同步: display 屏幕尺寸兜底 + 大屏设备判定 (平板/2in1: 屏幕 vp 宽 >= 600)
    try {
      const d = display.getDefaultDisplaySync();
      const screenVp: number = d.width / d.densityPixels;
      if (screenVp > 0) {
        // 折叠屏展开态 deviceType 可能非 'phone' → 屏幕 vp < 大屏阈值时同样强制单栏 (兜底, 蜂群审计 P2)
        this.onFlags(screenVp >= LARGE_SCREEN_VP, forceSingleColumn || screenVp < LARGE_SCREEN_VP);
        // 全屏启动时窗口宽 = 屏幕宽; 分屏窗口后续由 getLastWindow/onAreaChange 修正
        this.apply(screenVp);
      }
    } catch (e) {
      // display 不可用 (异常环境): 保持默认, 由窗口读取兜底
    }
  }

  /** 形态切换回调 (L6: 折叠屏展开/闭合等 → 重评强制单栏/大屏标记, 原一次性判定无重评。
   *  回调值仅作触发信号, 判定以最新 display 快照为准; 与 init 首帧走同一 evaluateForm) */
  private foldCb: (status: display.FoldStatus) => void = (status: display.FoldStatus) => {
    if (this.disposed) return;
    this.evaluateForm();
  };

  /** 销毁清理 (MainWindow.aboutToDisappear 调用): 取消重试定时器/形态监听, 在途回调直接丢弃 */
  dispose(): void {
    this.disposed = true;
    if (this.retryTimer !== 0) {
      clearTimeout(this.retryTimer);
      this.retryTimer = 0;
    }
    try {
      display.off('foldStatusChange', this.foldCb);
    } catch (e) {
      // 监听解除失败: 忽略
    }
  }

  private readWindowWidth(attempt: number): void {
    if (this.disposed) return;
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      window.getLastWindow(ctx).then((win: window.Window) => {
        if (this.disposed) return;
        try {
          // getWindowProperties(): 同步窗口属性快照; windowRect 为窗口矩形 (px) —
          // 分屏/自由窗口场景即真实窗口宽, 与 display 屏幕宽兜底互补 (官方语义), 经 px2vp 转 vp 写回
          const rect = win.getWindowProperties().windowRect;
          const w: number = this.getUIContext().px2vp(rect.width);
          if (w > 0) {
            this.apply(w);
          }
        } catch (e) {
          // 单位换算异常: 保持现有值, onAreaChange 兜底
        }
      }).catch(() => {
        // getLastWindow 在 aboutToAppear 早期可能拿不到窗口: 延迟重试 (销毁后不再重试)
        if (!this.disposed && attempt < 2) {
          this.retryTimer = setTimeout(() => { this.readWindowWidth(attempt + 1); }, 200) as number;
        }
      });
    } catch (e) {
      // 忽略: onAreaChange 兜底
    }
  }

  /** 窗口宽度变化 → 换算左栏宽 (三路兜底 init/readWindowWidth/onAreaChange 共用) */
  apply(w: number): void {
    if (w <= 0 || Math.abs(w - this.getWidth()) <= 8) return;
    this.setWidth(w);
    const ratio = AppStorage.get<number>('pc_left_ratio');
    if (ratio !== undefined && ratio >= LEFT_RATIO_MIN && ratio <= LEFT_RATIO_MAX) {
      // R26-C6a: 非空断言清理 — 列宽控制器守卫 (MainWindow 注入, 兜底跳过)
      const left = this.controllers().left;
      if (left) { left.apply(ratio); }
    }
    // 扩展列按比例换算 (窗口缩放保持扩展列比例)
    const extRatio = AppStorage.get<number>('pc_ext_ratio');
    if (extRatio !== undefined && extRatio >= EXT_RATIO_MIN && extRatio <= EXT_RATIO_MAX) {
      const ext = this.controllers().ext;
      if (ext) { ext.apply(extRatio); }
    }
    // 详情列按比例换算 (窗口缩放保持详情列比例; 须在扩展列之后:
    //  扩展列按实际详情列宽钳制后, 详情列再按实际扩展列宽回让, 保证两列并存总宽不超窗宽-消息栏)
    const infoRatio = AppStorage.get<number>('pc_info_ratio');
    if (infoRatio !== undefined && infoRatio >= INFO_RATIO_MIN && infoRatio <= INFO_RATIO_MAX) {
      const info = this.controllers().info;
      if (info) { info.apply(infoRatio); }
    }
  }
}

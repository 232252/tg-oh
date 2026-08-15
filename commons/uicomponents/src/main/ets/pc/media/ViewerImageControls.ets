import { rs } from '@tgoh/core';
import { SYM_REFRESH, SYM_EDIT } from '../common/PCSymbols';

/**
 * PC 风媒体查看器 — 图片顶栏 (从 MediaViewer.ets 移出, 单一职责)
 * 计数 [N/M] + 缩放百分比 (随 zoomScale) + 复制/编辑/旋转/分享/保存/关闭 按钮行
 * - 纯回调驱动: 图片缩放/旋转状态由 MediaViewer 持有, 本组件只上抛交互
 * - v3 顶栏 (UI§4.1): [1/12] 计数 / 125% 缩放显示 (随 zoomScale, 非 100% 才显示) / 按钮行;
 *   计数与缩放绝对定位在行内 (左/中), 不参与流式布局, 不影响按钮行宽度
 * - v3 自动显隐 (UI§1.5): 3s 无操作淡出; 点击画面显隐由 MediaViewer 手势树 TapGesture 驱动
 *   (与手势树共存, 本组件不重复绑单击), 经 @Param controlsVisible 下行;
 *   3s 计时到期经 onAutoHide 通知父组件收回 (父为状态真源, 与 ViewerVideoControls B4 同款计时);
 *   缩放变化 (捏合/滚轮/双击) 同样重置计时 — 用户缩放中顶栏 (含缩放 %) 不淡出
 *   (触摸点在画面中部不经过顶条, 仅靠根 Row onTouch 收不到; 与 B4 全窗交互重置同意图)
 * - 命中测试 (UI§1.2): 根 Transparent — 按钮为子节点 (Default) 自身截获点击,
 *   空白区触摸穿透给下层图片手势树 (单击关/显隐), 不挡捏合/拖移;
 *   计数/缩放为纯展示 (HitTestMode.None 不拦触摸)
 * - 根 Row 宽 100%, 显式 position 顶定位 (y=24); MediaViewer 根 Stack 默认 alignContent=Center,
 *   缺失定位会把整行渲染到窗口垂直居中 (拆分回归, 已修复 — 见 build() 内注释)
 */
@ComponentV2
export struct ViewerImageControls {

  /** 复制图片 (读本地文件 → PixelMap → 系统剪贴板) */
  @Param onCopy: () => void = () => {};
  /** 编辑 (打开 PhotoEditor 裁剪/旋转; 缩略图由父组件置 editDisabled 禁用) */
  @Param onEdit: () => void = () => {};
  /** 编辑入口禁用 (当前显示为缩略图时: 编辑对象应是原图, 缩略图编辑会放大糊化) */
  @Param editDisabled: boolean = false;
  /** 旋转 (每次 90°, 父组件更新 rotation) */
  @Param onRotate: () => void = () => {};
  /** 分享 (拉起系统分享面板; 父组件已走 FileSaver.shareOut) */
  @Param onShare: () => void = () => {};
  /** 保存 (保存到相册/下载; 父组件已走 FileSaver.saveToGallery 系统创建对话框 → saveToDownloads 降级) */
  @Param onSave: () => void = () => {};
  /** 关闭查看器 */
  @Param onClose: () => void = () => {};

  // ===== v3 顶栏信息位 (计数/缩放; 父组件 @Local 下行, 默认值保证旧调用点兼容) =====
  /** 当前项序号 (0 基; 计数显示 [index+1/total], total>1 才显示) */
  @Param index: number = 0;
  /** 媒体总项数 (<=1 不显示计数) */
  @Param total: number = 0;
  /** 图片缩放 (随父 zoomScale; zoomScale!==1 时显示百分比, 与 MediaViewer 旧顶中指示同条件) */
  @Param zoomScale: number = 1;

  // ===== v3 自动显隐 (UI§1.5: 缩放>1 单击显隐顶栏; 3s 无操作淡出) =====
  /** 顶栏可见性 (父组件手势树 TapGesture 驱动显隐 — 单击关/显隐与手势树共存, 本组件不重复绑单击) */
  @Param controlsVisible: boolean = true;
  /** 3s 无操作自动隐藏后通知父组件同步收回 (父为状态真源, 置 controlsVisible=false) */
  @Param onAutoHide: () => void = () => {};
  /** 自动隐藏计时器句柄 (-1=无在途计时) */
  private hideTimer: number = -1;

  /** 顶栏出现 → 开始 3s 无操作计时 (初始可见) */
  aboutToAppear(): void {
    this.resetHideTimer();
  }

  /** 卸载 → 清理在途计时 (防幽灵回调) */
  aboutToDisappear(): void {
    if (this.hideTimer >= 0) {
      clearTimeout(this.hideTimer);
      this.hideTimer = -1;
    }
  }

  /** 父组件单击显隐切换 → 可见重新计时 3s, 隐藏取消计时 */
  @Monitor('controlsVisible')
  private onControlsVisibleChanged(): void {
    this.resetHideTimer();
  }

  /** 缩放变化 (捏合/滚轮/双击) → 重置 3s 无操作计时: 用户缩放中顶栏 (含缩放 %) 不淡出
   *  (触摸点在画面中部, 不经根 Row onTouch; 隐藏态不重启计时, 仍由单击显隐) */
  @Monitor('zoomScale')
  private onZoomScaleChanged(): void {
    this.resetHideTimer();
  }

  /** 3s 无操作自动隐藏: 计时到期上抛 onAutoHide 由父组件收回 (父置 controlsVisible=false) */
  private resetHideTimer(): void {
    if (this.hideTimer >= 0) {
      clearTimeout(this.hideTimer);
      this.hideTimer = -1;
    }
    if (this.controlsVisible) {
      this.hideTimer = setTimeout(() => {
        this.hideTimer = -1;
        this.onAutoHide();
      }, 3000);
    }
  }

  build() {
    // 顶部控制条 (弹性 Row 靠右: 窄屏 360vp 不重叠/不越界, 宽屏贴右上角;
    // 计数/缩放绝对定位在行内 (左/中), 不参与流式布局, 不影响按钮行宽度)
    Row({ space: 6 }) {
      // v3 计数 [N/M] (多张时显示; 左上, 避开右上角按钮行; 纯展示 None 不拦触摸)
      if (this.total > 1) {
        Text('[' + (this.index + 1) + '/' + this.total + ']')
          .fontSize(13)
          .fontColor(Color.White)
          .height(28)
          .padding({ left: 14, right: 14 })
          .textAlign(TextAlign.Center)
          .backgroundColor($r('app.color.pc_overlay'))
          .borderRadius(14)
          .position({ x: 12, y: 20 })
          .translate({ y: '-50%' })
          .hitTestBehavior(HitTestMode.None)
      }

      // v3 缩放百分比 (随 zoomScale; 非 100% 才显示; 顶中; 纯展示 None 不拦触摸)
      if (this.zoomScale !== 1) {
        Text(Math.round(this.zoomScale * 100) + '%')
          .fontSize(12)
          .fontColor(Color.White)
          .height(24)
          .padding({ left: 10, right: 10 })
          .textAlign(TextAlign.Center)
          .backgroundColor($r('app.color.pc_overlay'))
          .borderRadius(12)
          .position({ x: '50%', y: 20 })
          .translate({ x: '-50%', y: '-50%' })
          .hitTestBehavior(HitTestMode.None)
      }

      // 复制按钮 (图片 → 系统剪贴板 image 记录)
      Text(rs('copy', '复制'))
        .fontSize(13)
        .fontColor(Color.White)
        .height(40)
        .padding({ left: 14, right: 14 })
        .textAlign(TextAlign.Center)
        .backgroundColor($r('app.color.pc_overlay'))
        .borderRadius(20)
        .onClick(() => {
          this.onCopy();
        })
        .accessibilityText(rs('copy', '复制'))

      // 编辑按钮 (打开 PhotoEditor 裁剪/旋转; 缩略图显示时禁用: 编辑应基于原图)
      Row() {
        SymbolGlyph(SYM_EDIT)
          .fontSize(18)
          .fontColor([Color.White])
      }
      .width(40)
      .height(40)
      .justifyContent(FlexAlign.Center)
      .backgroundColor($r('app.color.pc_overlay'))
      .borderRadius(20)
      .enabled(!this.editDisabled)
      .opacity(this.editDisabled ? 0.4 : 1)
      .onClick(() => {
        this.onEdit();
      })
      .accessibilityText(rs('edit', '编辑'))

      // 旋转按钮 (图片, 每次 90°)
      Row() {
        SymbolGlyph(SYM_REFRESH)
          .fontSize(18)
          .fontColor([Color.White])
      }
      .width(40)
      .height(40)
      .justifyContent(FlexAlign.Center)
      .backgroundColor($r('app.color.pc_overlay'))
      .borderRadius(20)
      .onClick(() => {
        this.onRotate();
      })
      .accessibilityText(rs('rotate', '旋转'))

      // 分享按钮 (图片, 拉起系统分享面板)
      Text(rs('share', '分享'))
        .fontSize(13)
        .fontColor(Color.White)
        .height(40)
        .padding({ left: 14, right: 14 })
        .textAlign(TextAlign.Center)
        .backgroundColor($r('app.color.pc_overlay'))
        .borderRadius(20)
        .onClick(() => {
          this.onShare();
        })
        .accessibilityText(rs('share', '分享'))

      // 保存按钮 (右上角, 保存到公共 Download/TG)
      Text(rs('contact_save', '保存'))
        .fontSize(13)
        .fontColor(Color.White)
        .height(40)
        .padding({ left: 14, right: 14 })
        .textAlign(TextAlign.Center)
        .backgroundColor($r('app.color.pc_overlay'))
        .borderRadius(20)
        .onClick(() => {
          this.onSave();
        })
        .accessibilityText(rs('contact_save', '保存'))

      // 关闭按钮 (右上角)
      Text('✕')
        .fontSize(22)
        .fontColor(Color.White)
        .width(40)
        .height(40)
        .textAlign(TextAlign.Center)
        .backgroundColor($r('app.color.pc_overlay'))
        .borderRadius(20)
        .onClick(() => {
          this.onClose();
        })
        .accessibilityText(rs('close', '关闭'))
    }
    .width('100%')
    // 显式顶定位 (MediaViewer 根 Stack 默认 alignContent=Center, 无定位会渲染在窗口垂直居中):
    // y=24 与 V1 顶栏按钮 (position y:24) 及 MediaViewer 文档关闭按钮 (y:24) 对齐
    .position({ x: 0, y: 24 })
    .padding({ left: 12, right: 12 })
    .justifyContent(FlexAlign.End)
    // 舞台手势让位 (UI§1.2): Transparent — 按钮 (子节点 Default) 自身截获点击,
    // 空白区触摸穿透给下层图片手势树 (单击关/显隐), 不挡捏合/拖移 (ViewerVideoControls 同款)
    .hitTestBehavior(HitTestMode.Transparent)
    // v3 自动显隐: 隐藏时淡出并禁用交互 (enabled(false) 点击穿透不误触按钮)
    .opacity(this.controlsVisible ? 1 : 0)
    .enabled(this.controlsVisible)
    .animation({ duration: 200, curve: Curve.EaseOut })
    // 任意交互 (触摸/鼠标) → 重置 3s 无操作计时 (Move 覆盖按住拖动场景;
    // 触摸不消费, 不影响下层图片手势)
    .onTouch((event: TouchEvent) => {
      if (event.type === TouchType.Down || event.type === TouchType.Move) {
        this.resetHideTimer();
      }
    })
    .onMouse((event: MouseEvent) => {
      if (event.action === MouseAction.Move || event.action === MouseAction.Press) {
        this.resetHideTimer();
      }
    })
  }
}

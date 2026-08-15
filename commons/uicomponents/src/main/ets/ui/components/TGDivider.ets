import { ThemeManager } from '../theme/Theme';

/**
 * TGDivider: 可拖拽分隔条 (从 TGSplitView.renderHandle 提取)
 *
 * 用途: 两块内容之间的可拖拽分隔条 (左栏↔消息栏 / 消息列表↔输入框),
 *   支持拖拽调尺寸 + 双击复位 + 悬停/拖拽高亮。
 *
 * 契约:
 * - splitDirection: 'row' 水平排列 (竖向分隔条, 左右拖, offsetX 为 delta)
 *                   'column' 垂直排列 (横向分隔条, 上下拖, offsetY 为 delta)
 *   (命名避开 CustomComponent 基类内置 direction 属性, 否则 ArkTS 编译报属性冲突)
 * - onDrag(offset): 拖动回调; offset 为相对手势起点的累计偏移, 非逐次增量, 沿轴正方向为正
 *   (column 向下为正, row 向右为正 — 调用方用 起始值+offset 计算, 按需做反向缩放)
 * - onReset(): 双击分隔条回调 (调用方复位对应尺寸为默认值)
 *
 * 视觉: 外圈透明热区 handleHit=13vp (鼠标易抓), 内嵌视觉条 handleThickness=8vp 居中;
 *   悬停/拖拽时视觉条变 accent token 高亮。
 *
 * 说明: 本组件不使用 @BuilderParam (规避 API 23 运行时 @BuilderParam 的 this 漂移崩溃),
 *   纯展示+手势组件, 无子内容槽。
 */
@ComponentV2
export struct TGDivider {
  /** 分栏方向: 'row' 水平排列 (竖向条) | 'column' 垂直排列 (横向条) */
  @Param splitDirection: string = 'row';
  /** 拖动开始回调 (调用方在此记录起始尺寸, 如 dragStartWidth = currentWidth) */
  @Param onDragBegin: () => void = () => {};
  /** 拖动回调 (offset 为相对手势起点的累计偏移, 非逐次增量; 调用方用 起始值+offset 计算) */
  @Param onDrag: (offset: number) => void = () => {};
  /** 双击复位回调 */
  @Param onReset: () => void = () => {};

  /** 分隔条视觉厚度 (vp) */
  private readonly handleThickness: number = 8;
  /** 分隔条透明热区厚度 (vp): 外圈命中容器, 视觉条内嵌居中 (13→20: 命中面积过窄,
   *  平板/触摸拖动难触发, 用户反馈"分隔条拖了没反应") */
  private readonly handleHit: number = 20;
  /** 当前悬停/拖拽中 — 驱动高亮 */
  @Local active: boolean = false;
  /** 双击复位检测: 上次点击时间戳 (DOUBLE_CLICK_MS 内两次点击视为双击) */
  private lastClickTime: number = 0;
  /** 双击判定窗口 (ms): 350ms 内两次点击视为双击 */
  private static readonly DOUBLE_CLICK_MS: number = 350;

  /** 双击分隔条 → 复位 (DOUBLE_CLICK_MS 内两次点击) */
  private onHandleClick(): void {
    const now = Date.now();
    if (now - this.lastClickTime < TGDivider.DOUBLE_CLICK_MS) {
      this.lastClickTime = 0;
      this.onReset();
    } else {
      this.lastClickTime = now;
    }
  }

  build() {
    if (this.splitDirection === 'column') {
      // 外圈透明热区 (垂直分栏: 横向分隔条, 上下加宽命中面积)
      Column() {
        // 视觉条 (内嵌居中; 仅视觉, 事件全在外圈)
        Column()
          .width('100%')
          .height(this.handleThickness)
          .backgroundColor(this.active ? ThemeManager.instance.colors.accent : ThemeManager.instance.colors.divider)
      }
      .width('100%')
      .height(this.handleHit)
      .justifyContent(FlexAlign.Center)
      .hoverEffect(HoverEffect.None)
      .onHover((isHover: boolean) => {
        this.active = isHover;
      })
      .onTouch((e: TouchEvent) => {
        if (e.type === TouchType.Down) {
          this.active = true;
        } else if (e.type === TouchType.Up || e.type === TouchType.Cancel) {
          this.active = false;
        }
      })
      .gesture(
        PanGesture({ direction: PanDirection.Vertical })
          .onActionStart(() => {
            this.active = true;
            this.onDragBegin();
          })
          .onActionUpdate((event: GestureEvent) => {
            // offsetY 为相对手势起点的累计偏移 (向下为正)
            this.onDrag(event.offsetY);
          })
          .onActionEnd(() => {
            this.active = false;
          })
          .onActionCancel(() => {
            this.active = false;
          })
      )
      .onClick(() => {
        this.onHandleClick();
      })
    } else {
      // 外圈透明热区 (水平分栏: 竖向分隔条, 左右加宽命中面积)
      Row() {
        // 视觉条 (内嵌居中; 仅视觉, 事件全在外圈)
        Row()
          .width(this.handleThickness)
          .height('100%')
          .backgroundColor(this.active ? ThemeManager.instance.colors.accent : ThemeManager.instance.colors.divider)
      }
      .width(this.handleHit)
      .height('100%')
      .justifyContent(FlexAlign.Center)
      .hoverEffect(HoverEffect.None)
      .onHover((isHover: boolean) => {
        this.active = isHover;
      })
      .onTouch((e: TouchEvent) => {
        if (e.type === TouchType.Down) {
          this.active = true;
        } else if (e.type === TouchType.Up || e.type === TouchType.Cancel) {
          this.active = false;
        }
      })
      .gesture(
        PanGesture({ direction: PanDirection.Horizontal })
          .onActionStart(() => {
            this.active = true;
            this.onDragBegin();
          })
          .onActionUpdate((event: GestureEvent) => {
            // offsetX 为相对手势起点的累计偏移 (向右为正)
            this.onDrag(event.offsetX);
          })
          .onActionEnd(() => {
            this.active = false;
          })
          .onActionCancel(() => {
            this.active = false;
          })
      )
      .onClick(() => {
        this.onHandleClick();
      })
    }
  }
}

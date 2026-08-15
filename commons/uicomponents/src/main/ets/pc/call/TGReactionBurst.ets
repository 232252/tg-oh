/**
 * 通话反应浮层 (R54 F05) — 1:1 通话 (CallScreen) 与群组通话 (GroupCallPanel) 共用。
 *
 * 定位: 纯展示组件 (emoji 进, onDone 出) — 宿主在收到反应 (本端乐观发送 / 远端经
 * 信令通道回放) 时向渲染列表追加实例, 组件自播「弹入 → 上浮淡出」动画链后 onDone
 * 通知宿主移除。渲染为 Text emoji 文本 — 官方客户端通话反应同为 emoji 文本浮层
 * (自定义表情贴图渲染为后续增强, 见 GroupCallController.sendReaction 注释)。
 *
 * 动画链 (getUIContext().animateTo 隐式动画, StoryViewer.bounceReact:1597 同款范式):
 *   1) 挂载 BURST_START_DELAY_MS 后弹入: scale 0.4 → 1.15 (Curve.Friction 过冲回弹)
 *   2) 弹入完成后上浮淡出: scale → 1.3 / translateY → -56 / opacity → 0 (EaseOut)
 *   3) 总时长后 onDone — 宿主从列表移除本实例 (定时器与动画链解耦: 宿主移除即销毁,
 *      aboutToDisappear 清理全部定时器, 无泄漏; 宿主未移除时动画不重复, 组件自灭)
 */

/** 挂载到首帧渲染的延迟 (ms; 先渲染初始态, animateTo 过渡才可见) */
const BURST_START_DELAY_MS: number = 30;
/** 弹入动画时长 (ms) */
const BURST_POP_MS: number = 140;
/** 上浮淡出动画时长 (ms) */
const BURST_FLOAT_MS: number = 820;

@ComponentV2
export struct TGReactionBurst {
  /** 反应 emoji 文本 (❤️ 等; 空串渲染空文本, 由调用方过滤) */
  @Param emoji: string = '❤️';
  /** 动画完成回调 — 宿主从渲染列表移除本实例 (幂等; 组件销毁后不再触发) */
  @Param onDone: () => void = () => {};

  /** 弹入/上浮/淡出动画状态 (animateTo 驱动; 初始值 = 弹出前态)。
   *  命名避开基类内置属性 scale/opacity (CustomComponent 同名属性冲突, R54 编译实测) */
  @Local animScale: number = 0.4;
  @Local translateY: number = 0;
  @Local animOpacity: number = 1;
  private popTimer: number = -1;
  private floatTimer: number = -1;
  private doneTimer: number = -1;

  aboutToAppear(): void {
    // 延迟一帧启动动画链 (首帧渲染初始态)
    this.popTimer = setTimeout((): void => {
      this.popTimer = -1;
      this.getUIContext().animateTo({ duration: BURST_POP_MS, curve: Curve.Friction }, (): void => {
        this.animScale = 1.15;
      });
      // 弹入完成后衔接上浮淡出
      this.floatTimer = setTimeout((): void => {
        this.floatTimer = -1;
        this.getUIContext().animateTo({ duration: BURST_FLOAT_MS, curve: Curve.EaseOut }, (): void => {
          this.animScale = 1.3;
          this.translateY = -56;
          this.animOpacity = 0;
        });
      }, BURST_POP_MS) as number;
    }, BURST_START_DELAY_MS) as number;
    // 完成通知 (固定总长; 与动画链解耦, 宿主移除时组件销毁并清理定时器)
    this.doneTimer = setTimeout((): void => {
      this.doneTimer = -1;
      this.onDone();
    }, BURST_START_DELAY_MS + BURST_POP_MS + BURST_FLOAT_MS) as number;
  }

  aboutToDisappear(): void {
    if (this.popTimer >= 0) {
      clearTimeout(this.popTimer);
      this.popTimer = -1;
    }
    if (this.floatTimer >= 0) {
      clearTimeout(this.floatTimer);
      this.floatTimer = -1;
    }
    if (this.doneTimer >= 0) {
      clearTimeout(this.doneTimer);
      this.doneTimer = -1;
    }
  }

  build() {
    Text(this.emoji)
      .fontSize(52)
      .scale({ x: this.animScale, y: this.animScale })
      .translate({ y: this.translateY })
      .opacity(this.animOpacity)
  }
}

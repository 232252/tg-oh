// R64-2a: 自 ui/panels/BubbleSurfaceController.ets 迁入 (纯移动)
/**
 * XComponent surface 生命周期控制器。
 * ArkTS 禁止直接重赋值 XComponentController 方法 (arkts-no-method-reassignment),
 * 官方方式为继承覆盖 onSurfaceCreated — surface 就绪回调在此注入处理器。
 * (范式参照 system/PiPService.ets 的 PipSurfaceController; XComponent.onLoad 回调内
 *  getXComponentSurfaceId() 恒为空, surfaceId 必须经此回调获得)
 */
export class BubbleSurfaceController extends XComponentController {
  private onSurfaceCreatedHandler: ((surfaceId: string) => void) | undefined = undefined;
  setOnSurfaceCreatedHandler(cb: ((surfaceId: string) => void) | undefined): void {
    this.onSurfaceCreatedHandler = cb;
  }
  onSurfaceCreated(surfaceId: string): void {
    if (this.onSurfaceCreatedHandler) {
      this.onSurfaceCreatedHandler(surfaceId);
    }
  }
}

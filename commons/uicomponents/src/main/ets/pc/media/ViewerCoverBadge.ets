/**
 * PC 风媒体查看器 — 图片尺寸/大小信息行 (从 MediaViewer.ets imgInfoRow 移出, R64-1c)
 * 来源: MediaViewer.ets L2099-2115 — 单一职责
 * - 文本由父组件计算一次后经 @Param 下行 (ctl.imgInfoText: 从 TGMessage 媒体字段取,
 *   非原图标注缩略图; 尺寸缺失空串不渲染), 条件判断与渲染共用同值
 * - 属性链 (position/translate/背景) 逐字保留; 位置百分比相对本组件根 Stack 解析 —
 *   根 Stack 全窗尺寸 (与 MediaViewer 媒体 Stack 同几何), 底缘 y 按胶片条可见性
 *   (multi) 上移避让 (R52 P2)
 * - 命中测试: 根 Stack HitTestMode.Transparent (R63 控制层同款 — 空白区触摸穿透给下层
 *   媒体手势树, 不挡单击关/捏合); 信息行 Text 加 HitTestMode.Block — 源实现为媒体
 *   Stack 直接子节点 (Default 阻塞被其遮挡的兄弟节点=媒体), 移入 Transparent 根后以
 *   Block 复刻同语义 (自身命中 + 遮挡区拦截媒体), 信息行区域点击行为不变
 */
@ComponentV2
export struct ViewerCoverBadge {

  /** 信息行文本 (父组件 ctl.imgInfoText 产出; 空串不渲染) */
  @Param info: string = '';
  /** 多张媒体 (paths.length > 1): 胶片条可见 → 信息行上移至 90.5% (R52 P2 避让) */
  @Param multi: boolean = false;

  build() {
    Stack() {
      if (this.info.length > 0) {
        Text(this.info)
          .fontSize(12)
          .fontColor(Color.White)
          .height(24)
          .padding({ left: 10, right: 10 })
          .textAlign(TextAlign.Center)
          .backgroundColor($r('app.color.pc_overlay'))
          .borderRadius(12)
          .position({ x: '50%', y: this.multi ? '90.5%' : '96%' })
          .translate({ x: '-50%', y: '-50%' })
          // R64-1c: Block 复刻源实现"直接子节点 Default 阻塞媒体"的命中语义
          // (根 Stack Transparent 透传空区, 本行自身遮挡区仍拦截下层媒体手势)
          .hitTestBehavior(HitTestMode.Block)
      }
    }
    .width('100%')
    .height('100%')
    // R63 控制层同款: Transparent — 信息行遮挡区外触摸穿透给下层图片手势树
    .hitTestBehavior(HitTestMode.Transparent)
  }
}

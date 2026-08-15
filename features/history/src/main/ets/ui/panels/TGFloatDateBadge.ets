/**
 * 日期吸顶条 (F21: 历史消息列表日期分隔吸顶, 自绘方案; 从 HistoryPanel 抽出)
 *
 * 职责: 消息列表滚动时日期分隔条吸附于列表顶部 (tdesktop/Telegram 移动端 sticky date
 * 同款语义)。样式与流内日期分隔 TGDateDivider 逐项一致 (字号/背景/圆角/内边距) —
 * 视觉上等同于分隔条吸顶; 与真实分隔的换日让位由调用方控制 (HistoryPanel.updateFloatingDate:
 * 可视首项为 'date' 分隔时置空隐藏, 让位于流内分隔, 实现"下一日推出上一日")。
 * 纯展示组件: 仅接收日期文案, 位置由调用方在 Stack 中决定。
 *
 * props:
 * - text: 日期文案 (如 '今天' / '昨天' / '6月5日'; 空字符串则不渲染)
 *
 * 缩放行为: 胶囊由全宽容器在父级 Stack 内水平居中 (容器 hitTest 穿透,
 * 热区仍只胶囊本身) — 不拦截顶部横幅 (置顶/话题/定时) 与列表首条消息的点击;
 * 胶囊 Text 自身 HitTestMode.Block, 阻断点击穿透到下层列表。
 * 性能: 无列表/动画, 文案变化仅重绘文本。
 */
@ComponentV2
export struct TGFloatDateBadge {
  @Param text: string = '';
  /** 点击日期胶囊回调 (跳转到日期入口) */
  @Param onTap: () => void = () => {};

  build() {
    if (this.text.length > 0) {
      // 根容器占满父 Stack 宽 + 胶囊居中: 父级实例 .position({x:0,...}) 会覆盖内部
      // position('50%'), 原 translate(-50%) 残留导致胶囊贴左缘; 改全宽容器内居中,
      // Transparent 穿透 → 热区仍只胶囊本身, 不拦截顶部横幅与列表点击
      Column() {
        Text(this.text)
          // F21: 样式逐项对齐流内 TGDateDivider (字号/背景 pc_bg/圆角 8/内边距 10-3),
          // 视觉上与分隔条吸顶一致; 无阴影 — 分隔条流内本无阴影
          .fontSize(12)
          .fontColor($r('app.color.pc_text_hint'))
          .padding({ left: 10, right: 10, top: 3, bottom: 3 })
          .backgroundColor($r('app.color.pc_bg'))
          .borderRadius(8)
          // onClick 只挂在胶囊 Text 上 → 热区收窄到胶囊本身, 顶部其余区域点击穿透
          .onClick(() => { this.onTap(); })
          // Block: 胶囊区域拦截自身点击, 容器 Transparent 下子节点 Block 阻断穿透到下层列表
          .hitTestBehavior(HitTestMode.Block)
          .accessibilityText($r('app.string.jump_to_date'))
      }
      .width('100%')
      .alignItems(HorizontalAlign.Center)
      // 容器区域 (胶囊外) 不拦截触摸: 点击/滚动穿透到下方列表与横幅
      .hitTestBehavior(HitTestMode.Transparent)
    }
  }
}

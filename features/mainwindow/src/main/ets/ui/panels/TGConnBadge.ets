import { rs } from '@tgoh/core';
/**
 * 连接状态指示器 (断线可视化)。
 * 连接就绪(ready)时整体隐藏, 仅断线/连接中显示 (tdesktop 行为); 代理设置入口仍在设置面板。
 * 从 MainWindow 提炼 connColor/connLabel 文案与颜色映射 +
 * 左栏底部状态行 ('bar') 单形态渲染 (tdesktop 连接状态位置, 点击打开代理设置;
 * 原消息栏右下角 'dot' 圆钮形态无挂载点, 已随 MainWindow 移除而清理)。
 * 连接状态订阅与代理开关状态仍在 MainWindow。
 * props: connState (连接状态: empty/connecting/updating/ready/waiting, 与 MainWindow 同值域) /
 *        proxyActive (代理启用: ready 时绿变蓝) / variant (形态, 仅 'bar' 生效 — R52 P3-2 遗留死参,
 *        唯一调用方 MainWindowLeftColumn 恒传 'bar'; 删除需跨文件同步, 见 status-P3-04 跨文件项) /
 *        onTap (打开代理设置回调, 原 this.showProxy = true) /
 *        onRetry (waiting 态『重试』回调, MainWindow 探活重连; 可空, 缺省空操作)。
 */
@ComponentV2
export struct TGConnBadge {
  // @Prop: 父级 @State connState 变化时强制刷新 — 普通变量仅创建时初始化一次,
  // 实例复用后恒为初始 'ready' → 左栏连接状态行永不渲染 (G06 审计 P1)
  @Param connState: string = 'ready';
  @Param proxyActive: boolean = false;
  @Param variant: string = 'bar';
  @Param onTap: () => void = () => {};
  @Param onRetry: () => void = () => {};

  /** 连接状态颜色: ready=绿(直连)/蓝(代理), connecting=橙, waiting=红, empty=灰 */
  private connColor(): ResourceColor {
    if (this.connState === 'ready') {
      return this.proxyActive ? $r('app.color.pc_accent') : $r('app.color.pc_online');
    }
    if (this.connState === 'connecting' || this.connState === 'updating') {
      return $r('app.color.pc_warning');
    }
    if (this.connState === 'waiting') {
      return $r('app.color.pc_red');
    }
    return $r('app.color.pc_text_hint');
  }

  /** 连接状态文案 (左下角代理行) */
  private connLabel(): string {
    if (this.connState === 'connecting' || this.connState === 'updating') return rs('conn_connecting', '连接中…');
    if (this.connState === 'waiting') return rs('waiting_network', '等待网络…');
    if (this.connState === 'empty') return rs('proxy_disconnected', '未连接');
    return rs('proxy_connected', '已连接');
  }

  build() {
    // 连接就绪(ready)时不渲染指示 (tdesktop 仅断线/连接中显示); 代理入口等其余逻辑不受影响
    if (this.connState !== 'ready') {
      if (this.variant === 'bar') {
        Row() {
          Text('◉')
            .fontSize(14)
            .fontColor(this.connColor())
          Text(this.connLabel() + (this.proxyActive ? rs('proxy_suffix', ' · 代理') : ''))
            .fontSize(12)
            .fontColor($r('app.color.pc_text_secondary'))
            .margin({ left: 6 })
          Blank()
          // waiting 态重试按钮: 子组件 onClick 优先于整行 onTap, 不打开代理设置
          if (this.connState === 'waiting') {
            Text(rs('export_retry', '重试'))
              .fontSize(12)
              .fontColor($r('app.color.pc_accent'))
              .padding({ left: 10, right: 10, top: 3, bottom: 3 })
              .border({ width: 1, color: $r('app.color.pc_accent') })
              .borderRadius(10)
              // TapGesture 消费点击不冒泡到整行 onTap (原: 点重试同时弹出代理设置)
              .gesture(TapGesture().onAction(() => { this.onRetry(); }))
          }
        }
        .width('100%')
        .height(36)
        .padding({ left: 16, right: 16 })
        .backgroundColor($r('app.color.pc_header'))
        .border({ width: { top: 1 }, color: $r('app.color.pc_divider') })
        .onClick(() => {
          this.onTap();
        })
      }
    }
  }
}

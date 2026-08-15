import { SYM_HOURGLASS, SYM_INFO } from '@tgoh/uicomponents';
import { ChatFacade, rs } from '@tgoh/core';

/**
 * 连接状态条 (非 ready 时顶部横条, 全列宽可见: 📡/⏳ 图标 + 文案 + 状态色背景, 26 高)。
 * 从 HistoryPanel 抽出, 展示 (含状态→文案/颜色映射) + 点击手动重连 (PC_17)。
 * props: state (ChatFacade 连接状态: 'connecting' | 'updating' | 'waiting' | 'ready' | 'empty') /
 *   compact (单栏模式; ≥2 栏时连接状态入口在左栏底部 TGConnBadge, 本组件不渲染防重复提示)。
 * 订阅逻辑 (connState) 留在 HistoryPanel, 经 prop 驱动本组件; ready/empty 由父级控制显隐。
 * 布局: 由父级对实例设置 width('100%') + position({x:0,y:0}) (落到实例外不可见容器,
 * 脱离文档流并相对父 Column 顶部覆盖, 与原内联 Row 一致); 根节点用 height(26) 固定高。
 * 样式与 HistoryPanel 原实现逐像素一致。
 * 手动重连 (PC_17): 点击条 → 文案切"正在重连…"并调 setNetworkType 强制 TDLib 重开网络连接。
 *   TDLib 无公开 reconnect 方法; send('close') 后客户端进入 Closed 且全仓无重建逻辑 → 假死,
 *   故走 setNetworkType (td_api.tl:15601, 官方语义为强制所有网络连接重新打开, 即手动重连)。
 *   3s 后若连接未恢复则恢复原文案, 允许再次点击; 点击经 Transparent 命中 (不阻塞下层列表)。
 */
@ComponentV2
export struct TGChatConnBar {

  @Param state: string = 'ready';
  /** 单栏模式 (父级透传 HistoryPanel.compact; 缺省 true 保持 1 栏既有行为) */
  @Param compact: boolean = true;
  /** 手动重连提示中 (点击条触发; 优先于 state 文案, 3s 后恢复) */
  @Local reconnecting: boolean = false;
  /** 重连提示恢复定时器 (aboutToDisappear 清理, 防销毁后回调) */
  private reconnectTimer: number = -1;

  aboutToDisappear(): void {
    if (this.reconnectTimer >= 0) {
      clearTimeout(this.reconnectTimer);
      this.reconnectTimer = -1;
    }
  }

  /** 手动重连 (PC_17): 文案切"正在重连…" + 调 TDLib 强制重开网络连接。
   *  R53 Y02b: 收敛至 ChatFacade.setNetworkTypeOther (networkTypeOther 为桌面默认类型,
   *  不改变类型判断; 载荷构造收口 network 层)。
   *  不用 send('close'): close 后客户端进 Closed, 全仓无重建逻辑 → 假死;
   *  用 setNetworkType (td_api.tl:15601) — 官方语义即强制重开全部网络连接。 */
  private manualReconnect(): void {
    this.reconnecting = true;
    if (this.reconnectTimer >= 0) {
      clearTimeout(this.reconnectTimer);
    }
    // 3s 后恢复原文案 (TDLib 重连成功时父级 connState→ready 会隐藏本条; 未恢复则允许再点)
    this.reconnectTimer = setTimeout(() => { this.reconnecting = false; }, 3000) as number;
    ChatFacade.get().setNetworkTypeOther().catch(() => {
      // 请求失败 (引擎未加载/发送异常): 恢复原文案, 不阻塞 TDLib 自身自动重连
      this.reconnecting = false;
    });
  }

  /** 连接状态条颜色/文案 (非 ready 时显示; ready 不显示条故省略绿态) */
  private connColor(): ResourceColor {
    if (this.state === 'connecting' || this.state === 'updating') {
      return $r('app.color.pc_warning');
    }
    if (this.state === 'waiting') {
      return $r('app.color.pc_red');
    }
    return $r('app.color.pc_text_hint');
  }

  private connLabel(): string {
    // 手动重连提示优先 (点击后 3s 内显示, 见 manualReconnect)
    if (this.reconnecting) return rs('conn_reconnecting', '正在重连…');
    if (this.state === 'connecting' || this.state === 'updating') return rs('conn_connecting', '连接中…');
    if (this.state === 'waiting') return rs('waiting_network', '等待网络…');
    return '';
  }

  build() {
    // ≥2 栏不渲染: 连接状态入口在左栏底部 TGConnBadge (bar 形态), 防双提示
    if (this.compact) {
      Row() {
        // 已替换 SYM_INFO (连接状态; antenna 无等价物, info_circle 近似)
        if (this.state === 'waiting') {
          SymbolGlyph(SYM_INFO)
            .fontSize(12)
            .fontColor([$r('app.color.pc_text')])
            .margin({ right: 6 })
        } else {
          SymbolGlyph(SYM_HOURGLASS)
            .fontSize(12)
            .fontColor([$r('app.color.pc_text')])
            .margin({ right: 6 })
        }
        Text(this.connLabel())
          .fontSize(12)
      }
      .width('100%')
      .height(26)
      .justifyContent(FlexAlign.Center)
      .alignItems(VerticalAlign.Center)
      .backgroundColor(this.connColor())
      // 手动重连 (PC_17): Transparent 下自身仍响应触摸测试 (不阻塞下层),
      // onClick 可达且保持"不吞断线期间被覆盖的消息列表/置顶条点击与滚动"的原行为
      .onClick(() => { this.manualReconnect(); })
      // 事件穿透: 点击条触发重连, 滚动/下层点击仍正常穿透 (见 manualReconnect)
      .hitTestBehavior(HitTestMode.Transparent)
      .accessibilityText(this.connLabel())
    }
  }
}

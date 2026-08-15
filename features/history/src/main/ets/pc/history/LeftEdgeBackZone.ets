// R65-G4: 自 HistoryPanel.ets 拆出 (纯移动; 原注释随迁)
// 职责: 1 栏聊天态左缘返回热区 (24vp 透明 Column + Horizontal Pan, 位移 >48vp → BackDispatcher)。
// v3 返回栈 (契约 §2.1): 左缘热区与顶栏 ← 同一返回入口 BackDispatcher.handle() (MainWindowBackNav
// 任务提供, 升级后 @tgoh/core 中转导出; 若实现落 @tgoh/mainwindow, 由主控合并时补 re-export)
import { BackDispatcher } from '@tgoh/core';

/**
 * 左缘返回热区 (R65-G4: 自 HistoryPanel.build 拆出, 行为零变化)
 *
 * v3 手势路由 (契约 §2.5 / UI 手册 §2.1②): 1 栏聊天态 (viewMode=chat 且 showLeft=false,
 * 即 compact) 左缘 24vp 热区 — 透明 Column 宽 24vp + Horizontal Pan, 位移 >48vp 松手触发
 * 与顶栏 ← 同一返回动作 (BackDispatcher.handle('inapp') — inapp 跳过层 0 主动关层,
 * 顶栏 ←/Esc 同组; 系统返回才走 'system' 层 0)。禁止全屏 Pan;
 * HitTestMode.Transparent 让下方消息/输入区仍可点; 1 栏 dialogs 视图下列随父列
 * Visibility.Hidden 不可命中, 无副作用。查看器/Sheet/WebApp 打开时由 Dispatcher
 * 分层决策 (L3/L6/L5 优先消费), 本热区事件仍会进 Dispatcher 但不会跳过其分层。
 * 挂载条件 (compact && hasDialog) 由宿主守卫。
 */
@ComponentV2
export struct LeftEdgeBackZone {
  build() {
    Column()
      .width(24)
      .height('100%')
      .position({ x: 0, y: 0 })
      .hitTestBehavior(HitTestMode.Transparent)
      .gesture(
        PanGesture({ fingers: 1, direction: PanDirection.Horizontal, distance: 48 })
          .onActionEnd((event: GestureEvent) => {
            if (event.offsetX > 48) {
              BackDispatcher.handle('inapp');
            }
          })
      )
  }
}

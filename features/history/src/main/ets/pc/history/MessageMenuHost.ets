// R65-G4: 自 HistoryPanel.ets 拆出 (纯移动; 原注释随迁)
// 职责: 消息上下文菜单接线 (MessageMenu 挂载; 长按消息弹出, 宿主 showMenu 守卫按需实例化)。
import { TGMessage, createBlankMessage } from '@tgoh/core';
import { MessageMenu } from '../../message/row/MessageMenu';
import { MenuActionType } from '../../message/row/MessageMenuItems';

/**
 * 消息上下文菜单接线 (R65-G4: 自 HistoryPanel.renderOverlays 拆出, 行为零变化)
 *
 * 必须按需实例化: 本组件仅在宿主 showMenu=true 时挂载 — 菜单上下文 msg 为普通成员,
 * 父组件 @State 变化不会透传更新 (此前无条件实例化导致菜单永不渲染, 回复/转发/编辑/删除全不可达)。
 */
@ComponentV2
export struct MessageMenuHost {
  /** 菜单上下文消息 (宿主 menuMsg) */
  @Param msg: TGMessage = createBlankMessage();
  /** 宿主多选态 (多选变体切换批量件) */
  @Param selectMode: boolean = false;
  /** 菜单动作 (宿主 HistoryActions.handleMenuAction) */
  @Param onAction: (type: MenuActionType, emoji: string) => void = () => {};
  /** 关闭 (宿主 showMenu=false + syncFloaterFlag) */
  @Param onClose: () => void = () => {};

  build() {
    MessageMenu({
      msg: this.msg,
      show: true,
      selectMode: this.selectMode,
      onAction: (type: MenuActionType, emoji: string) => { this.onAction(type, emoji); },
      onClose: () => {
        this.onClose();
      }
    })
  }
}

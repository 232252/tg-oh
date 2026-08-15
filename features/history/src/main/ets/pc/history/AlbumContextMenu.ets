import { TGMessage } from '@tgoh/core';
import { MessageRowSelectMenu, rsText } from '../../message/row/MessageRowMenus';

/**
 * 相册行右键菜单 (R64-2c: 从 HistoryPanel.ets 保守抽取, 行为零变化)
 *
 * 来源: HistoryPanel.ets 原 albumContextMenu @Builder (行区间 3468-3487)
 *
 * 职责: 相册行右键菜单 — 仅多选态挂批量菜单 (MessageRowSelectMenu — 转发所选/
 * 复制所选/举报所选/删除所选/清除选择, 动作作用于整个选中集, menuMsg 归一为组内首条
 * 仅作菜单上下文); 常规态返回空 builder — 相册行右键历史无菜单入口, 45-2 仅补齐
 * 多选批量语义, 不引入常规态行为变化。
 *
 * props:
 * - albumMsgs: 相册组消息数组 (菜单上下文消息 = 组内首条)
 * - selectMode: 宿主多选态门控 (false → 整块不渲染, 保持常规态无菜单行为)
 * - onMenuAction: 菜单动作上抛 (动作 type + 组内首条消息; 宿主置 menuMsg 后走
 *   HistoryActions.handleMenuAction 现有链路, 与 MessageRow 长按同构)
 *
 * 语义零变: 原 builder 的条件门控 (selectMode && albumMsgs.length>0)、
 * MessageRowSelectMenu 传参 (canEditMedia/canBeEdited 未注入 → 菜单 onAppear
 * 预热查询) 与 rs 回调逐字迁入; 宿主回调内动作执行顺序 (先置 menuMsg 再
 * handleMenuAction) 与原实现一致。
 */
@ComponentV2
export struct AlbumContextMenu {
  /** 相册组消息 (菜单上下文消息 = 组内首条) */
  @Param albumMsgs: TGMessage[] = [];
  /** 宿主多选态门控 (false → 不渲染菜单, 保持历史常规态无菜单行为) */
  @Param selectMode: boolean = false;
  /** 菜单动作上抛 (动作 type + 组内首条消息; 宿主侧置 menuMsg 并执行 HistoryActions) */
  @Event onMenuAction: (type: string, msg: TGMessage) => void = () => {};

  build() {
    if (this.selectMode && this.albumMsgs.length > 0) {
      MessageRowSelectMenu({
        msg: this.albumMsgs[0],
        selectMode: true,
        canEditMedia: undefined,  // 未注入 → 菜单 onAppear 预热查询 (menuCanEditMedia)
        canBeEdited: undefined,   // 未注入 → 菜单 onAppear 预热查询 (menuCanBeEdited)
        rs: (key: string, fallback: string): string => rsText(this.getUIContext(), key, fallback),
        onMenuAction: (type: string): void => {
          this.onMenuAction(type, this.albumMsgs[0]);
        }
      })
    }
  }
}

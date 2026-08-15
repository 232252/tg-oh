// R65-G4: 自 HistoryPanel.ets 拆出 (纯移动; 原注释随迁)
// 职责: 多选模式底部操作条 (TGSelectBar 接线: 全选/转发/删除/更多操作/关闭)。
import { TGSelectBar } from '../../ui/panels/TGSelectBar';

/**
 * 多选模式底部操作条 (R65-G4: 自 HistoryPanel.renderInputArea 拆出, 行为零变化)
 *
 * props: count/allSelected 为宿主多选状态下行; 全部动作经回调上抛宿主
 * (toggleSelectAll/batchForward/batchDelete/openSelectMenu/exitSelectMode)。
 */
@ComponentV2
export struct SelectModeBar {
  /** 已选消息数 (宿主 selectedIds.size) */
  @Param count: number = 0;
  /** 是否已全选 (宿主 isAllSelected) */
  @Param allSelected: boolean = false;
  /** 全选/取消全选 (宿主 toggleSelectAll) */
  @Param onSelectAll: () => void = () => {};
  /** 批量转发 (宿主 batchForward → overlayPage='forward') */
  @Param onForward: () => void = () => {};
  /** 批量删除 (宿主 batchDelete 自带确认对话框: 取消/仅本端/撤回) */
  @Param onDelete: () => void = () => {};
  /** 更多操作入口 (宿主 openSelectMenu: 复制所选/清除选择等; 原批量菜单无入口不可达) */
  @Param onMenu: () => void = () => {};
  /** 关闭/退出多选 (宿主 exitSelectMode) */
  @Param onClose: () => void = () => {};

  build() {
    TGSelectBar({
      count: this.count,
      allSelected: this.allSelected,
      onSelectAll: () => { this.onSelectAll(); },
      onForward: () => { this.onForward(); },
      onDelete: () => { this.onDelete(); },
      // C-13/RB6: 多选态更多操作入口 (复制所选/清除选择等; 原批量菜单无入口不可达)
      onMenu: () => { this.onMenu(); },
      onClose: () => { this.onClose(); }
    })
  }
}

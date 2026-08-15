/**
 * 附件按钮 (从 Composer 抽出, R57 重构)
 *
 * 职责: 输入栏左侧 📎 附件按钮。菜单浮层 (TGAttachMenuLayer: 7 项 + 免权限粘贴 +
 * 位置输入区) 已拆出独立组件, 由父级 (TGComposePanel) 以 bindSheet 窗口级弹层承载
 * (TGComposePanel.attachSheetBuilder) — 原菜单渲染在本组件 40×44vp 根内被容器尺寸
 * 约束, 从未正常显示 (R57 修复)。
 *
 * props:
 * - menuOpen: 附件菜单是否展开 (状态保留, 供父级感知)
 * - onToggleMenu: 点击 📎 按钮回调 (父级切换菜单态)
 */
import { SYM_PAPERCLIP } from '@tgoh/uicomponents';
import { rs } from '@tgoh/core';

@ComponentV2
export struct TGAttachButton {

  /** 菜单展开状态 (R57: 菜单浮层已移入 TGAttachMenuLayer 由父级渲染, 本组件仅保留状态) */
  @Param menuOpen: boolean = false;
  /** 点击 📎 按钮回调 (父级切换菜单态) */
  @Param onToggleMenu: () => void = () => {};

  build() {
    Row() {
      SymbolGlyph(SYM_PAPERCLIP)
        .fontSize(18)
        .fontColor([$r('app.color.pc_text_secondary')])
    }
    .width(40)
    .height(44)
    .justifyContent(FlexAlign.Center)
    // 无障碍描述 (上架审核 + 屏幕阅读器)
    .accessibilityText(rs('attach_btn', '附件'))
    .onClick(() => {
      this.onToggleMenu();
    })
    // 提升整层绘制层级: 多行输入 (TextArea 撑高) 时按钮仍可点
    .zIndex(10)
  }
}

import { ThemeManager, ThemeMetrics } from '@tgoh/uicomponents';
import { SYM_FOLDER } from '@tgoh/uicomponents';
import { TGBadge } from '@tgoh/uicomponents';
import { rs } from '@tgoh/core';

/**
 * 归档折叠条 (从 DialogsScreen 拆出)
 * 平常不可见: 列表顶部下拉手势拉出, 上滑自动收起 (显隐/高度动画由父级 List 编排);
 * 归档区展开时固定显示作返回入口。纯展示 + 回调上抛。
 */
@ComponentV2
export struct TGArchiveBar {
  /** 归档视图是否展开 (展开时显示"已归档 N"计数与收起箭头) */
  @Param showArchived: boolean = false;
  @Param archivedCount: number = 0;
  /** 归档未读数 (父级统计传入; 0=无未读不显示徽章) */
  @Param archivedUnread: number = 0;
  /** 切换归档视图展开/收起 */
  @Event onToggle: () => void = () => {};
  /** "全部已读" (主列表/归档语义由父级区分) */
  @Event onReadAll: () => void = () => {};

  build() {
    Row() {
      // 📁 emoji → SYM_FOLDER 矢量符号
      // SymbolGlyph (API 11+, 官方语义): 系统矢量符号; fontColor 为多色通道数组 (非标量),
      // 未注册符号渲染空白 → 统一走 PCSymbols 注册的 SYM_* 常量
      SymbolGlyph(SYM_FOLDER)
        .fontSize(16)
        .fontColor([$r('app.color.pc_text_secondary')])
        .width(36)
        .accessibilityText(rs('archive', '归档'))
        .onClick(() => {
          this.onToggle();
        })
      Text(rs('archive_chats', '归档聊天'))
        .fontSize(ThemeMetrics.FONT_14)
        .fontColor(ThemeManager.instance.colors.textPrimary)
        .layoutWeight(1)
        .onClick(() => {
          this.onToggle();
        })
      Text(this.showArchived ? rs('archived', '已归档') + ' ' + this.archivedCount : '')
        .fontSize(ThemeMetrics.FONT_12)
        .fontColor(ThemeManager.instance.colors.textTertiary)
        .onClick(() => {
          this.onToggle();
        })
      // 归档未读徽章 (PC_34: '已归档 N' 仅为会话总数, 未读单独成徽章)
      if (this.archivedUnread > 0) {
        TGBadge({ count: this.archivedUnread, dot: false })
          .margin({ left: 6 })
      }
      Text(rs('read_all', '全部已读'))
        .fontSize(ThemeMetrics.FONT_12)
        .fontColor(ThemeManager.instance.colors.primary)
        .margin({ right: 10 })
        .padding({ left: 6, right: 6, top: 2, bottom: 2 })
        // 切换入口按子组件分别挂 onClick, 不在父 Row 挂: 本组件 onClick 冒泡到父级
        // 会同时触发 toggleArchive (标记已读+切换视图双动作); SDK 的 ClickEvent 无
        // stopPropagation, 结构上隔离为唯一无冒泡目标的路径
        .onClick(() => {
          this.onReadAll();
        })
      Text(this.showArchived ? '‹' : '›')
        .fontSize(16)
        .fontColor(ThemeManager.instance.colors.textSecondary)
        .width(28)
        .accessibilityText(rs(this.showArchived ? 'collapse_archived' : 'expand_archived', this.showArchived ? '收起已归档' : '展开已归档'))
        .onClick(() => {
          this.onToggle();
        })
    }
    .width('100%')
    .height(44)
    .padding({ left: 6, right: 10 })
    .backgroundColor(ThemeManager.instance.colors.surfaceHover)
  }
}

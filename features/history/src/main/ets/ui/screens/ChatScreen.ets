import { ThemeManager } from '@tgoh/uicomponents';
import { HistoryPanel } from '../../pc/history/HistoryPanel';

/**
 * ============================================================================
 * ChatScreen — 消息历史屏幕 (V2 外壳)
 * ----------------------------------------------------------------------------
 * 策略: "V2 主题外壳 + 业务逻辑内核复用"
 *
 * 本屏是 V2 @ComponentV2 容器, 内嵌 HistoryPanel 作为业务内核:
 *   - HistoryPanel (3840 行) 是数月 TDLib 集成成果: 签名差分懒加载、相册分组、
 *     多置顶横幅、论坛话题、定时消息、媒体查看器、转发、反应列表、举报、
 *     搜索跳转、上滑锚定、回底浮条、连接状态条、空状态… 全部成熟稳定。
 *   - 其内部已全量 $r('app.color.pc_*') 资源化 (140+ 处), 深/浅色双轨主题正确,
 *     与 ThemeManager 并行 (pc_* 资源随系统暗色模式自动切换)。
 *
 * 本屏职责 (避免与 HistoryPanel 内部功能重复):
 *   1. 作为 V2 屏幕单元 (ui/screens 分屏架构的 chat 位), 由 MainWindow 中栏调用
 *   2. compact 透传 (手机单栏模式, HistoryPanel 内部据此调整空状态文案)
 *   3. 预留: 后续 U6+ 可在此叠加主题化顶栏/底栏扩展 (不侵入 HistoryPanel)
 *
 * 注: HistoryPanel 自身已含连接状态条 (G7 v4.0) 与空状态, 本屏不重复渲染。
 * ============================================================================
 */
@ComponentV2
export struct ChatScreen {
  /** 手机 1 栏模式 (无左栏) — 透传给 HistoryPanel 调整空状态文案 */
  @Param compact: boolean = false;
  /** L5 重建: 选中会话 id (MainWindow 单一真源状态透传 → HistoryPanel @Prop @Watch) */
  @Param chatId: number = 0;

  build() {
    Column() {
      // 历史区: 完整复用 HistoryPanel (TDLib 业务逻辑内核)
      // compact 透传: 手机单栏模式 HistoryPanel 内部空状态/提示文案适配
      HistoryPanel({ compact: this.compact, chatId: this.chatId })
    }
    .width('100%')
    .height('100%')
    .backgroundColor(ThemeManager.instance.colors.surface)
  }
}

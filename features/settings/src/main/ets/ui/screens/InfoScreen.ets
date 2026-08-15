import { ThemeManager } from '@tgoh/uicomponents';
import { InfoPanel } from '../../pc/info/InfoPanel';

/**
 * ============================================================================
 * InfoScreen — 会话资料屏幕 (V2 外壳)
 * ----------------------------------------------------------------------------
 * 策略: "V2 主题外壳 + 业务逻辑内核复用"
 *
 * InfoPanel (1217行) 内含: 头像/标题/用户名/在线态、群成员列表(角色徽标+管理)、
 * 静音/置顶/清空/邀请链接/删除会话、共享媒体入口、会话内搜索入口、统计/管理/
 * 话题/事件日志 等全套资料功能。内部已全量 $r('app.color.pc_*') 资源化 (55处)。
 *
 * 本屏职责: V2 @ComponentV2 屏幕单元, 三个回调透传 (onClose/onOpenSharedMedia/
 * onOpenChatSearch), ThemeManager.surface 背景。
 * ============================================================================
 */
@ComponentV2
export struct InfoScreen {
  /** 关闭资料列 (3栏收起 / 返回) */
  @Event onClose: () => void = () => {};
  /** 打开 4 栏共享媒体面板 (tdesktop: 详情列"共享媒体"入口 → 右侧扩展列) */
  @Event onOpenSharedMedia: () => void = () => {};
  /** 打开会话内消息搜索浮层 */
  @Event onOpenChatSearch: () => void = () => {};

  build() {
    Column() {
      InfoPanel({
        onClose: (): void => { this.onClose(); },
        onOpenSharedMedia: (): void => { this.onOpenSharedMedia(); },
        onOpenChatSearch: (): void => { this.onOpenChatSearch(); }
      })
    }
    .width('100%')
    .height('100%')
    .backgroundColor(ThemeManager.instance.colors.surface)
  }
}

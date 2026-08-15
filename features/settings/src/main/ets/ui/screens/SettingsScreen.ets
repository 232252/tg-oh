import { ThemeManager } from '@tgoh/uicomponents';
import { SettingsPanel } from '../../pc/settings/SettingsPanel';

/**
 * ============================================================================
 * SettingsScreen — 设置屏幕 (V2 外壳)
 * ----------------------------------------------------------------------------
 * 策略: "V2 主题外壳 + 业务逻辑内核复用" (同 ChatScreen 模式)
 *
 * SettingsPanel (716行) 内含: 账号区/主题切换/通知/聊天/隐私/数据/设备/语言/
 * 关于 等全套设置入口 + 子面板路由 + 暗色模式应用 (setColorMode+系统栏色同步)。
 * 内部已全量 $r('app.color.pc_*') 资源化 (35处), 深/浅色双轨主题正确。
 *
 * 本屏职责: V2 @ComponentV2 屏幕单元, ThemeManager.surface 背景, onClose 透传。
 * 后续可在此叠加 V2 顶栏组件 (TGSectionHeader/TGListRow 渐进替换)。
 * ============================================================================
 */
@ComponentV2
export struct SettingsScreen {
  /** 关闭设置 (抽屉收起 / 返回) */
  @Event onClose: () => void = () => {};
  /** 直达子面板页名 (TGEvent.OpenSettings payload.page; SettingsPanel.aboutToAppear 一次性消费) */
  @Param initialPage: string = '';

  build() {
    Column() {
      SettingsPanel({
        initialPage: this.initialPage,
        onClose: (): void => { this.onClose(); }
      })
    }
    .width('100%')
    .height('100%')
    .backgroundColor(ThemeManager.instance.colors.surface)
  }
}

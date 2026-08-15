// R64-D1: 自 ui/screens/DialogsScreen.ets 拆出 — selectBar() @Builder (原 1209-1251 行区间)
// 纯移动+组件化, 行为零变化: 文案/样式/点击链路逐字保留; 计数经 @Param count,
// 六个动作 (退出/全部已读/归档|取消归档/静音/删除) 经 @Event 上抛页面执行。
import { rs } from '@tgoh/core';
import { rsPlural } from '@tgoh/utils';
import { ThemeManager, ThemeMetrics } from '@tgoh/uicomponents';

/** 多选模式顶栏 (批量操作栏) — R64-D1 自 DialogsScreen.selectBar() 拆出。
 *  @Param count=勾选会话数 / showArchived=归档视图 (决定「归档|取消归档」文案与动作方向);
 *  @Event onExit/onReadAll/onArchive/onMute/onDelete 六个动作回调 (页面执行批量操作+toast)。 */
@ComponentV2
export struct SelectModeBar {
  @Param count: number = 0;
  @Param showArchived: boolean = false;
  @Event onExit: () => void = () => {};
  @Event onReadAll: () => void = () => {};
  @Event onArchive: () => void = () => {};
  @Event onMute: () => void = () => {};
  @Event onDelete: () => void = () => {};

  /** i18n: 复数文案取词 (rsPlural 三级回退; host 空守卫防 getHostContext()! 非空断言, 与 rs 同款模式)。
   *  fallback 与 en_US 资源 _other 值一致的英文兜底, 避免代码残留中文字面量 (R52 P3-06)。
   *  R64-D1: 自 DialogsScreen 同款私有方法复制 (拆出后本组件自持) */
  private rsPluralText(key: string, n: number, fallback: string): string {
    const host = this.getUIContext().getHostContext();
    if (host) {
      return rsPlural(host.resourceManager, key, n, fallback);
    }
    return fallback;
  }

  build() {
    Row() {
      Text('‹')
        .fontSize(20)
        .fontColor(ThemeManager.instance.colors.primary)
        .width(36)
        .onClick(() => { this.onExit(); })
        .accessibilityText(rs('exit_select_mode', '退出多选'))
      Text(this.rsPluralText('selected_count', this.count, String(this.count) + ' selected'))
        .fontSize(ThemeMetrics.FONT_14)
        .fontWeight(FontWeight.Medium)
        .fontColor(ThemeManager.instance.colors.textPrimary)
        .layoutWeight(1)
      Text(rs('read_all', '全部已读'))
        .fontSize(ThemeMetrics.FONT_13)
        .fontColor(ThemeManager.instance.colors.primary)
        .margin({ right: 12 })
        .onClick(() => { this.onReadAll(); })
      // 归档视图批量按钮: 主列表显示"归档", 归档视图中点击实为取消归档 (batchArchive(!showArchived))
      Text(this.showArchived ? rs('unarchive', '取消归档') : rs('archive', '归档'))
        .fontSize(ThemeMetrics.FONT_13)
        .fontColor(ThemeManager.instance.colors.primary)
        .margin({ right: 12 })
        .onClick(() => { this.onArchive(); })
      // 批量静音 (48-8): 弹时长菜单 (1h/8h/2天/永久/取消静音), 与单会话静音菜单同源
      // (label 用 ring_off 与 TGDialogMenu 静音菜单项同 key, 模块自持)
      Text(rs('ring_off', '静音'))
        .fontSize(ThemeMetrics.FONT_13)
        .fontColor(ThemeManager.instance.colors.primary)
        .margin({ right: 12 })
        .onClick(() => { this.onMute(); })
      Text(rs('delete', '删除'))
        .fontSize(ThemeMetrics.FONT_13)
        .fontColor(ThemeManager.instance.colors.danger)
        .margin({ right: 12 })
        .onClick(() => { this.onDelete(); })
    }
    .width('100%')
    .height(48)
    .padding({ left: 8, right: 8 })
    .backgroundColor(ThemeManager.instance.colors.surfaceHover)
  }
}

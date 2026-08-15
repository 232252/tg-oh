// 从 MainWindowShortcuts.ets 拆出下沉 (三层架构 B3 收尾, 裁决 D15):
// 被 history 域 (TGEntityActions/TGCaptionText/HistoryPanel) 与 mainwindow 域共用,
// 下沉 commons/core 消除 history→mainwindow 跨 feature 依赖。

/** P1 外链确认 Ctrl 跳过: 静态修饰键标志, 由 ShortcutManager.handle 的按键跟踪同步维护
 *  (仅记录 Ctrl 按下/抬起; clearMods 失焦时一并复位)。
 *  段级 onClick 拿不到 ClickEvent (MessageBubble 未转发), 且 SDK 无 UIContext 级修饰键查询,
 *  TGEntityActions.confirmExternal 在点击瞬间读取本标志: Ctrl 按住点外部链接 → 跳过确认框直开
 *  (tdesktop Ctrl+Click 语义)。 */
export class ExternalLinkMods {
  static ctrlDown: boolean = false;
}

/** B11 选择模式静态标志: 由 HistoryPanel.syncFloaterFlag 维护 (enterSelect/toggleSelect/
 *  exitSelectMode/resetChatState 全部 selectMode 写路径必经该函数)。
 *  MainWindow 侧无 selectMode 状态 (仅知 chatFloaterOpen 聚合布尔), 静态标志免改父组件 —
 *  模式同 ExternalLinkMods; ShortcutManager 据此判定 Ctrl+C/Delete/Esc 走多选分支。 */
export class SelectModeState {
  static active: boolean = false;
}

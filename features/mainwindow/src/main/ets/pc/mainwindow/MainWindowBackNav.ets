/**
 * v3 返回栈 — BackDispatcher 已下沉 @tgoh/core (commons/core/src/main/ets/service/
 * BackDispatcher.ets, 纯逻辑无 UI; 契约 HARMONYOS-LINK-REFACTOR.md §2.1)。
 *
 * 本文件保留为 re-export 兼容层: features/mainwindow 桶 (Index.ets) 经本文件继续暴露
 * BackDispatcher 族。第 4 波 W10 起 entry (pages/Index.ets / EntryAbility.ets) 已改直引
 * '@tgoh/core', 全仓无经本 re-export 消费的站点 (各消费方均直引 '@tgoh/core');
 * 本文件须保留 — 桶 Index.ets `export * from './pc/mainwindow/MainWindowBackNav'`
 * 依赖本文件存在, 删除须同步改桶 (超本文件职责范围, 第 5 波 E''18 终查评估)。
 *
 * 第 2 波 R1 已删残留: BackNavDecider / setSettingsSubPanelOpen / settingsSubPanelOpen
 * (全仓零代码引用 — 旧 backCb/onEscape 决策器与粘滞布尔输入随 v3 弃用, 见
 * commons/core/.../service/BackDispatcher.ets 头部注释)。
 */
export { BackDispatcher, BackAction, BackEntry, BackStateSnapshot, BackDispatcherHooks } from '@tgoh/core';

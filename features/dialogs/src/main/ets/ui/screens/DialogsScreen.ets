// R64-D1: 页面化拆分薄壳 — 实现已迁 pages/DialogsPage.ets (组合根) + components/* (拆出组件)
// + data/DialogsDataSource.ets (差分数据源, 逐字移动)。本文件保留为 re-export 壳,
// 保证 @tgoh/dialogs 包对外接口不变 (MainWindowLeftColumn 的 DialogsScreen 与
// MainWindow 的 hasArchiveViewOpen/closeArchiveView 均经本壳与 Index.ets 桶导出消费)。
export { DialogsPage as DialogsScreen, hasArchiveViewOpen, closeArchiveView } from '../../pages/DialogsPage';

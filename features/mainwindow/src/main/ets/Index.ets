// @tgoh/mainwindow 统一导出（三层架构 B3 生成）
export * from './pc/intro/CountrySelect';
export * from './pc/info/SavedTopicsPanel';
export * from './pc/mainwindow/ChatActions';
// R54 F12: FileDropHelper 已移入 @tgoh/core (消息区+会话行拖放共用), 此处重导出保持
// 既有 @tgoh/mainwindow 消费方兼容 (entry 等经此间接引用者不受迁移影响)
export { FileDropHelper } from '@tgoh/core';
export * from './pc/mainwindow/LayoutController';
export * from './pc/mainwindow/MainWindow';
export * from './pc/mainwindow/MainWindowBackNav';
export * from './pc/mainwindow/MainWindowBottomDock';
export * from './pc/mainwindow/MainWindowChatColumn';
export * from './pc/mainwindow/MainWindowColumns';
export * from './pc/mainwindow/MainWindowHeaderCall';
export * from './pc/mainwindow/MainWindowInfoColumn';
export * from './pc/mainwindow/MainWindowLeftColumn';
export * from './pc/mainwindow/MainWindowOverlays';
export * from './pc/mainwindow/MainWindowRightColumn';
export * from './pc/mainwindow/MainWindowShortcuts';
export * from './pc/mainwindow/MainWindowWidthSync';
export * from './pc/mainwindow/WindowLayout';
export * from './ui/panels/TGChatHeader';
export * from './ui/panels/TGConnBadge';
export * from './ui/panels/TGSidebarHeader';
export * from './ui/screens/LoginCodeStep';
export * from './ui/screens/LoginPasswordStep';
export * from './ui/screens/LoginPhoneStep';
export * from './ui/screens/LoginQrStep';
export * from './ui/screens/LoginRegisterStep';
export * from './ui/screens/LoginScreen';
// R28 FIX-K2 (R27-L3): 保留的零消费导出 3 项 (定义文件内部在用, barrel 冗余):
// ColumnMode / ShortcutAction / WidthSyncControllers

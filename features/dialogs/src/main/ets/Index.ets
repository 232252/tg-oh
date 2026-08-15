// @tgoh/dialogs 统一导出（三层架构 B3 生成）
export * from './pc/dialogs/CallLogPanel';
export * from './pc/dialogs/ChannelCreatePanel';
export * from './pc/dialogs/ContactsPanel';
export * from './pc/dialogs/FolderExcludeRules';
export * from './pc/dialogs/FolderItemRow';
export * from './pc/dialogs/FolderManagerPanel';
export * from './pc/dialogs/FolderRuleEditor';
export * from './pc/dialogs/GroupCreatePanel';
export * from './pc/dialogs/GroupCallSchedulePanel';
export * from './pc/dialogs/GroupInfoPanel';
export * from './pc/dialogs/JoinLinkPanel';
export * from './pc/dialogs/NewChatPanel';
export * from './service/DialogActions';
// R64-D1: 页面化拆分新增导出 (页面组合根经 ui/screens/DialogsScreen 薄壳以 DialogsScreen
// 名义对外; 拆出组件/数据源直接桶导出, 与实际文件一致)
export * from './components/SectionHeader';
export * from './components/SelectModeBar';
export * from './components/StoriesBar';
export * from './components/StoryPostSheet';
export * from './data/DialogsDataSource';
export * from './ui/components/TGArchiveBar';
export * from './ui/components/TGDialogMediaIcon';
export * from './ui/components/TGDialogMenu';
export * from './ui/components/TGDialogRow';
export * from './ui/components/TGFolderChipsBar';
export * from './ui/components/TGSwipeActionIndicator';
export * from './ui/screens/DialogsScreen';

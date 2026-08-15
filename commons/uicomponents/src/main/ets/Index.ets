// @tgoh/uicomponents 统一导出（三层架构迁移 B2；由执行轮 B2 迁移的 38 个文件组成）
export * from './ui/components/TGAvatar';
export * from './ui/components/TGBadge';
export * from './ui/components/TGButton';
export * from './ui/components/TGDivider';
export * from './ui/components/TGEmptyState';
export * from './ui/components/TGInput';
export * from './ui/components/TGListRow';
export * from './ui/components/TGSectionHeader';
export * from './ui/components/TGVAvatar';
// 文档 UI-TDLIB-REBUILD §3.20/§9: 统一异步图片组件 (complete 路径 + ImageDecodeCache 解码)
export * from './ui/components/TgAsyncImage';
export * from './ui/theme/ThemeColors';
export * from './ui/theme/ThemeManager';
export * from './ui/theme/ThemeMetrics';
// B5 回归: 显式导出消歧 (权威源为定义文件); R16 (FIX-P4-4): 移除 Theme.ets 汇总 re-export 行, 对外 API 不变
export { ThemeColors, darkColors, lightColors } from './ui/theme/ThemeColors';
export { ThemeManager } from './ui/theme/ThemeManager';
export { ThemeMetrics } from './ui/theme/ThemeMetrics';
export { AVATAR_PALETTE, avatarColor, avatarColorByName } from './ui/theme/AvatarColors';
export * from './ui/theme/AvatarColors';
// R52 X22: 主题双轨应用工具 (SettingsPanel/TGSidebarHeader 共用, 见 ThemeApplier.ets;
// 不经 Theme.ets 汇总, 同 R16 FIX-P4-4 显式导出消歧约定)
export { applyAppTheme } from './ui/theme/ThemeApplier';
export * from './pc/common/PCAvatar';
export * from './pc/common/PCConfirmDialog';
export * from './pc/common/PremiumLimitDialog';
export * from './pc/common/PCDialogPickList';
export * from './pc/common/PCIcon';
export * from './pc/common/PCOverlay';
export * from './pc/common/PCPageShell';
export * from './pc/common/PCRow';
export * from './pc/common/PCSwitchRow';
export * from './pc/common/PCSymbols';
export * from './pc/common/PCStatusBar';
export * from './pc/common/StickerThumb';
export * from './pc/boxes/PCModal';
export * from './pc/ui/PCIconButton';
export * from './ui/panels/TGPanelHeader';
export * from './ui/panels/TGTabChips';
export * from './pc/dialogs/AddContactPanel';
export * from './pc/dialogs/ForwardPanel';export * from './pc/dialogs/ForwardScheduleOptions';
export * from './pc/dialogs/SavedTagsPicker';
export * from './pc/dialogs/SharePickPanel';
export * from './pc/media/MediaViewer';
export * from './pc/media/MediaViewerController';
export * from './pc/media/PhotoEditor';
export * from './pc/media/ViewerDocPreview';
export * from './pc/media/ViewerImageControls';
export * from './pc/media/ViewerVideoControls';
export * from './pc/stories/StoryViewer';
export * from './pc/stories/StoryPostPanel';
export * from './pc/call/CallScreen';
export * from './pc/call/GroupCallLiveView';
export * from './pc/call/TGReactionBurst';
export * from './pc/dialogs/UserProfilePanel';
export * from './pc/intro/LockScreen';
// R55 T1-5: 我的二维码面板 (MyQrCodePanel.ets, EditProfilePanel 入口消费)
export * from './pc/profile/MyQrCodePanel';
// R28 FIX-K2 (R27-L3): 保留的零消费导出 3 项 (定义文件内部在用): AVATAR_PALETTE / PanClampPos / StoryPostPrivacy

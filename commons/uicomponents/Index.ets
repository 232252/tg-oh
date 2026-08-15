// @tgoh/uicomponents 包入口 (R31 FIX-I6 构建·IDE 准备): oh-package.json5 "main": "Index.ets"
// 要求模块根级入口文件, 转出 src/main/ets/Index 全部导出 (三层架构迁移遗留修复;
// 同 @ohos/webrtc vendor 根 Index.ets 约定)
export * from './src/main/ets/Index';

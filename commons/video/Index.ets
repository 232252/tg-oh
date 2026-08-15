// @tgoh/video 包入口 (R64 重建; 同 @tgoh/core/@tgoh/utils 根 Index.ets 约定):
// oh-package.json5 "main": "Index.ets" 要求模块根级入口文件, 转出 src/main/ets/Index 全部导出
// (R31 FIX-I6 构建·IDE 准备同款; 骨架缺此文件导致 hvigor "Invalid main file" — R64 补建)。
export * from './src/main/ets/Index';

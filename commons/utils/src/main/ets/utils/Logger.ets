// 统一日志封装 —— @tgoh/utils 出口 (FIX-47a, R21)
// 架构说明: 实现位于 @tgoh/core/system/Logger.ets —— check_arch R4 禁止 core -> utils 引用,
// 而 utils 已依赖 core, 故按设计文档路径 (00-partial-33: commons/utils/Logger.ets) 在此再导出,
// 供 features/entry 以 '@tgoh/utils' 引入; core 内部直接以 '@tgoh/core' 引入同一实例。
export { Logger } from '@tgoh/core';

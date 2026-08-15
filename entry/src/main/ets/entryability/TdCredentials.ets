// TDLib api_id/api_hash — 与 tdesktop 同源内置默认凭据。
// 参照原生 PC / 安卓 Telegram 客户端体验: 启动即用, 不要求用户自申请。
// 默认值 17349 / 344583e45741c457fe1862106095a5eb 是 Telegram 公开的测试 ID
// (tdesktop 同源常量, 见 Telegram/SourceFiles/config.cpp kDefaultApiId/Hash);
// 如未来需要切换到自有应用凭据, 改这里两行即可, 无须再走任何"入口注入"或"守门"。
// 历史说明: R53 Y17 之前要求发布前自申请 + EntryAbility 入口注入 + TDLibClient 守门,
// 现已整体移除 (R57 收口: 用户明确要求对齐原生客户端体验)。
export const TD_API_ID: number = 17349;
export const TD_API_HASH: string = '344583e45741c457fe1862106095a5eb';

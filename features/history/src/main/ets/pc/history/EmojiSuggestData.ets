/**
 * emoji 短码联想表 (转发层, 数据本体已迁入 EmojiData.ets)。
 *
 * 本文件保留 export 转发, 使既有调用方 (ComposerSuggest 等) 的
 * import 路径零改动; 历史拆分产生的独立文件不复存在, 数据归并到 EmojiData.ets。
 *
 * 表语义 (随数据迁入 EmojiData.ets): emoji 短码联想 (' :短码 ' → emoji)。
 *  EmojiData 的搜索关键词表面向 EmojiPanel 关键词包含匹配, 本表面向 Composer ':' 短码前缀匹配,
 *  用途不同故各自独立维护。
 *  匹配规则: 键为 ':' 后的短码, 包含/前缀命中即联想 (前 8 个)。
 * 仅数据表, 无 UI 无逻辑; 联想检测/计算/替换逻辑仍由 Composer 持有 (computeEmojiSuggestions 等)。
 */
import { EMOJI_SUGGEST } from './EmojiData';

export { EMOJI_SUGGEST };

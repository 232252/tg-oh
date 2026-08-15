/**
 * Composer 联想域纯数据/纯逻辑 (S5a: 从 Composer.ets 抽出)
 *
 * 职责: 无 UI 依赖的联想/建议/Inline 数据状态 —— @提及成员全量缓存、emoji/hashtag/@ 查询词与
 * 光标位置、inline 分页游标 (inlineQueryId/nextOffset), 以及对应纯逻辑委托: 成员过滤、emoji
 * 短码匹配、hashtag 提取、inline 游标推进/重置、数据复位。
 *
 * 为什么放本类: 这些字段与逻辑和面板可见性 @State、防抖定时器、RPC 无耦合, 抽离后 Composer
 * 只保留 UI 编排; 面板可见性 @State/防抖定时器/@State 渲染数据仍留在 Composer.
 * 纯函数本体仍在 ComposerSuggest (emoji 表复用 EmojiData 关键词表), 本类仅组合状态与委托,
 * 行为与原 Composer 内联实现逐字节等价, 不重复实现任何过滤/匹配逻辑 (无双份定义)。
 */
import { TGUser, TGMessage } from '@tgoh/core';
import { filterMentionMembers, computeEmojiSuggest, scanHashtagSuggestions } from './ComposerSuggest';

/** Composer 联想域纯数据持有者 (主文件经 this.suggestData.xxx() 委托) */
export class ComposerSuggestData {
  /** @提及成员全量缓存 (仅群聊加载一次; 原 Composer.allMentionMembers) */
  allMentionMembers: TGUser[] = [];
  /** 文本中 @ 的位置 (原 Composer.mentionAt) */
  mentionAt: number = -1;
  /** @ 后的查询词 (原 Composer.mentionQuery) */
  mentionQuery: string = '';
  /** 文本中 ':' 的位置 (原 Composer.emojiColonAt) */
  emojiColonAt: number = -1;
  /** ':' 后的短码查询词 (原 Composer.emojiQuery) */
  emojiQuery: string = '';
  /** 文本中 '#' 的位置 (原 Composer.hashtagAt) */
  hashtagAt: number = -1;
  /** '#' 后的查询词 (原 Composer.hashtagQuery) */
  hashtagQuery: string = '';
  /** inline 分页游标: 查询 id (⚠️ int64 字符串原样回传, 绝不 Number(); 原 Composer.inlineQueryId) */
  inlineQueryId: string = '';
  /** inline 下一次翻页偏移 (空串 = 无更多; 原 Composer.inlineNextOffset) */
  inlineNextOffset: string = '';

  /** 清空成员全量缓存 (切会话时; 原 Composer 内联 this.allMentionMembers = []) */
  clearAllMentionMembers(): void {
    this.allMentionMembers = [];
  }

  /** @提及成员过滤 (大小写不敏感包含匹配 名+姓, 空查询全量返回;
   *  委托 ComposerSuggest.filterMentionMembers 原逻辑, 用本类缓存的查询词) */
  filterMembers(): TGUser[] {
    return filterMentionMembers(this.allMentionMembers, this.mentionQuery);
  }

  /** emoji 短码联想匹配 (query→匹配 emoji 列表, 前 8 个去重;
   *  复用 EmojiData 关键词表, 委托 ComposerSuggest.computeEmojiSuggest 原逻辑) */
  computeEmoji(): string[] {
    return computeEmojiSuggest(this.emojiQuery);
  }

  /** hashtag 提取 (从会话最近消息 text+mediaCaption, 最近优先去重取前 8;
   *  委托 ComposerSuggest.scanHashtagSuggestions 原逻辑, 用本类缓存的查询词) */
  scanHashtag(msgs: TGMessage[]): string[] {
    return scanHashtagSuggestions(msgs, this.hashtagQuery);
  }

  /** inline 分页游标推进 (新查询/翻页结果到达后更新; 原 loadInlineResults 内联赋值) */
  setInlineCursor(queryId: string, nextOffset: string): void {
    this.inlineQueryId = queryId;
    this.inlineNextOffset = nextOffset;
  }

  /** inline 分页游标重置 (关闭面板/失败清场; 原 closeInlinePanel 内联清空) */
  resetInlineCursor(): void {
    this.inlineQueryId = '';
    this.inlineNextOffset = '';
  }

  /** 纯数据复位 (查询词/光标位置; 面板可见性 @State/防抖定时器/@State 渲染数据仍由
   *  Composer.resetSuggestPanels 处理; 成员缓存与 inline 游标不在此复位, 走各自入口) */
  resetData(): void {
    this.mentionQuery = '';
    this.mentionAt = -1;
    this.emojiColonAt = -1;
    this.emojiQuery = '';
    this.hashtagAt = -1;
    this.hashtagQuery = '';
  }
}

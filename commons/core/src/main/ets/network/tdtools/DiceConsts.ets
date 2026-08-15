// 骰子/彩蛋 常量与纯载荷构造 — 自 R16 拆分 (源: network/TDLibService.ets 骰子域, 逻辑逐字迁移)
// 域: inputMessageDice tl:13692, messageDice tl:19002; 骰子白名单动态化 R15 10c
// (getApplicationConfig emojies_send_dice td_api.h:46985 + updateDiceEmojis td_api.h:38694)。
// R18B 38-5: stake dice — inputMessageStakeDice tl:13788, stakeDiceState tl:30718,
// getStakeDiceState tl:52512, updateStakeDiceState tl:38711, TON 金额 nanoTon/1e9 格式化。
// 本文件为纯函数/常量模块, 不持有状态; 白名单缓存/监听状态仍在 TDLibService。
import { TGStakeDiceState } from '../../model/Models';

/**
 * 骰子发送白名单 (R12 10-A 默认值; R15 10c 起为动态白名单的兜底默认)。
 * 对齐 Telegram appConfig `emojies_send_dice` 默认值: 🎲🎯🏀⚽🎰🎳 (tdesktop kDiceString 同源,
 * 见 survey/feature-10 §3.6)。R15 10c 已接入服务端动态化: getApplicationConfig 拉取
 * emojies_send_dice (td_api.h:46985) + updateDiceEmojis 事件订阅 (td_api.h:38694),
 * 见 TDLibService refreshDiceEmojis/getDiceEmojis/onDiceEmojisChange。
 */
export const DICE_EMOJI_DEFAULT: string[] = ['🎲', '🎯', '🏀', '⚽', '🎰', '🎳'];

/** 构造 inputMessageDice 载荷 (sendMessage + inputMessageDice, td_api.h:13692-13708)。
 *  - emoji: 骰子类型, 须在骰子白名单内 (超出时 TDLib 返回 400 错误)
 *  - clear_draft: 发送后是否清空草稿, 取 false 不清空 (消费方 TDLibService.sendDice 直传 sendMessage) */
export function buildDiceContent(emoji: string): Record<string, Object> {
  return {
    '@type': 'inputMessageDice',
    'emoji': emoji,
    'clear_draft': false,
  };
}

/** 构造 inputMessageStakeDice 载荷 (sendMessage + inputMessageStakeDice, td_api.h:13788-13805)。
 *  - state_hash: getStakeDiceState 返回的当前状态哈希 (stakeDiceState.state_hash, td_api.h:30718;
 *    过期后 TDLib 返回错误, 需重新 getStakeDiceState)
 *  - stake_gram_amount: 押注金额, 单位 nanoTON (1 TON = 1e9)
 *  - clear_draft: 同 buildDiceContent 取 false */
export function buildStakeDiceContent(stateHash: string, stakeGramAmount: number): Record<string, Object> {
  return {
    '@type': 'inputMessageStakeDice',
    'state_hash': stateHash,
    'stake_gram_amount': stakeGramAmount,
    'clear_draft': false,
  };
}

/** TON 金额格式化 (nanoTON → 可读 TON 字符串, 1 TON = 1e9; stakeDiceState/messageStakeDice 的
 *  *_gram_amount 字段单位, td_api.h:30718/19060)。对齐 tdesktop dice.cpp nanoTon 语义:
 *  整数位 + 最多 9 位小数尾部截零 (如 1230000000 → "1.23"); <=0 返回 "0"。 */
export function formatTon(nanoTon: number): string {
  if (!(nanoTon > 0)) return '0';
  const whole = Math.floor(nanoTon / 1e9);
  const frac = String(nanoTon % 1e9).padStart(9, '0').replace(/0+$/, '');
  return frac.length > 0 ? String(whole) + '.' + frac : String(whole);
}

/** 解析 getStakeDiceState 响应 / updateStakeDiceState 事件的 stakeDiceState (td_api.h:30718-30738;
 *  int53 字段 JSON 为数字, 直接 num 取; 形状异常按缺省安全降级)。 */
export function parseStakeDiceState(st: Record<string, Object> | undefined): TGStakeDiceState {
  if (st === undefined) {
    return { stateHash: '', stakeGramAmount: 0, suggestedStakeGramAmounts: [], currentStreak: 0,
      prizePerMille: [], streakPrizePerMille: 0 };
  }
  const hash = st['state_hash'];
  const suggRaw = st['suggested_stake_gram_amounts'];
  const ppmRaw = st['prize_per_mille'];
  const sugg: number[] = Array.isArray(suggRaw)
    ? (suggRaw as number[]).filter((n: number): boolean => typeof n === 'number' && n > 0) : [];
  const ppm: number[] = Array.isArray(ppmRaw)
    ? (ppmRaw as number[]).filter((n: number): boolean => typeof n === 'number') : [];
  return {
    stateHash: typeof hash === 'string' ? (hash as string) : '',
    stakeGramAmount: typeof st['stake_gram_amount'] === 'number' ? (st['stake_gram_amount'] as number) : 0,
    suggestedStakeGramAmounts: sugg,
    currentStreak: typeof st['current_streak'] === 'number' ? (st['current_streak'] as number) : 0,
    prizePerMille: ppm,
    streakPrizePerMille: typeof st['streak_prize_per_mille'] === 'number'
      ? (st['streak_prize_per_mille'] as number) : 0,
  };
}

/** 解析 getApplicationConfig 响应中的 emojies_send_dice (缺失/空/形状异常返回 null → 保持现状)。
 *  形态: config = jsonValueObject{ members: [ {key, value} ] }, 目标 value =
 *  jsonValueArray{ values: [jsonValueString{value}...] } (td_api_json_6.cpp:1939-1952) */
export function parseDiceEmojisFromConfig(config: Record<string, Object> | undefined): string[] | null {
  if (config === undefined) return null;
  const members = config['members'] as Record<string, Object>[] | undefined;
  if (!Array.isArray(members)) return null;
  for (const m of members) {
    if ((m['key'] as string) !== 'emojies_send_dice') continue;
    const value = m['value'] as Record<string, Object> | undefined;
    const values = value !== undefined ? (value['values'] as Record<string, Object>[] | undefined) : undefined;
    if (!Array.isArray(values)) return null;
    const out: string[] = [];
    for (const v of values) {
      const raw = v['value'];
      const s = typeof raw === 'string' ? (raw as string) : '';
      if (s.length > 0 && !out.includes(s)) out.push(s);
    }
    return out.length > 0 ? out : null;
  }
  return null;
}

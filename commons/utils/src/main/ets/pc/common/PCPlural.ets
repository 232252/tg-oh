/**
 * PC 风复数文案工具 (FIX-42b: 资源 plural 限定词 + Intl.PluralRules)
 *
 * 「N 条新消息」类文案的复数选择, 三级取词:
 *  ① 主路径 resourceManager.getPluralStringByNameSync: 消费 entry string.json 中
 *     plural 资源 (value 为 quantity 数组, 如 unread_jump/delete_messages_title),
 *     按 app preferred language 的 CLDR 复数规则自动选 one/other 并替换 %d 占位符;
 *  ② 回退路径 标准 ECMA-402 Intl.PluralRules (勿用 deprecated intl.*):
 *     按 AppConfig.language 手动选 quantity, 拼 <baseKey>_<quantity> 后缀 key
 *     (Telegram 语言包 _one/_other 命名风格, 如 CountOfResults_one) 走
 *     getStringByNameSync + 占位符替换; Intl 不可用 (旧运行时) 时退手工规则
 *     (zh 无形态区分恒 other, en 仅 1→one);
 *  ③ 再回退: 调用方 fallback 字面量 (与 MessageRowMenus.rsText 同款兜底语义)。
 */
import { resourceManager } from '@kit.LocalizationKit';
import { AppConfig } from '@tgoh/core';

/** 当前界面语言代码 (AppConfig.language: 'zh-hans'/'en'; 映射为标准 BCP47 locale) */
function uiLocale(): string {
  const lang: string = AppConfig.getInstance().language;
  return lang === 'en' ? 'en-US' : 'zh-CN';
}

/** 手工复数规则兜底 (Intl.PluralRules 不可用时的近似; zh 无数量形态恒 other) */
function manualQuantity(locale: string, n: number): string {
  if (locale.startsWith('en')) {
    return n === 1 ? 'one' : 'other';
  }
  return 'other';
}

/** 标准 ECMA-402 复数分类: zero/one/two/few/many/other (失败回退手工规则) */
export function pluralQuantity(n: number): string {
  try {
    const pr = new Intl.PluralRules(uiLocale());
    return pr.select(n);
  } catch (e) {
    return manualQuantity(uiLocale(), n);
  }
}

/** 占位符替换 (%1$d 与 %d 两种资源模板风格均兼容) */
function fillTemplate(tpl: string, n: number): string {
  return tpl.replace('%1$d', String(n)).replace('%d', String(n));
}

/** 复数文案取词: 资源 plural → _one/_other 后缀 key → fallback (三级) */
export function rsPlural(rm: resourceManager.ResourceManager, baseKey: string, n: number, fallback: string): string {
  try {
    // ① 资源 plural 限定词 (getIntPluralStringByNameSync, API 18+; getPluralStringByNameSync 已弃用);
    //    plural.json quantity 数组按 app preferred language 的 CLDR 规则自动选 one/other,
    //    并把 n 填入 %1$d 占位符; 非 plural 定义/旧版本会抛错走 ②
    return rm.getIntPluralStringByNameSync(baseKey, n, n);
  } catch (e) {
    // ② Intl.PluralRules 选 quantity + 后缀 key (Telegram 语言包风格)
  }
  try {
    const key: string = baseKey + '_' + pluralQuantity(n);
    return fillTemplate(rm.getStringByNameSync(key), n);
  } catch (e) {
    // ③ 调用方 fallback
  }
  return fallback;
}

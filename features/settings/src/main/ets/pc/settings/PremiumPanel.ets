import { TDLibService, IntentRouter } from '@tgoh/core';
import { AccountManager } from '@tgoh/core';
import { PCPageShell } from '@tgoh/uicomponents';
import { PCRow } from '@tgoh/uicomponents';
import { SYM_STAR } from '@tgoh/uicomponents';
import { promptAction } from '@kit.ArkUI';
import { common } from '@kit.AbilityKit';


 /**
 * Telegram Premium 订阅页 (33b, tdesktop settings_premium.cpp 简化版)
 *
 * 数据源 (33a 封装方法, 见 TDLibService 域33 段; 返回原始响应, 面板内解析):
 *  - getPremiumState   (td_api.h:51845): state 状态文案 + payment_options 订阅档位
 *  - getPremiumFeatures(td_api.h:51741): features 特性列表 (PremiumFeature 变体, 无文案字段
 *    → 客户端按 PC premium_promo_order 硬编码 FEATURE_DEFS, 同安卓 PREMIUM_FEATURE_* 语义)
 *
 * 支付 (33-1 支付红线):
 *  - 档位 payment_link (InternalLinkType) → t.me 站内链接:
 *      internalLinkTypeInvoice  → https://t.me/{invoice_name}
 *      internalLinkTypeBotStart → https://t.me/{bot_username}?start={start_parameter}
 *  - 经 UIAbilityContext.openLink 交系统浏览器/Telegram 官方应用完成发票支付;
 *  - 【严禁】在 getPaymentForm/sendPaymentForm 链路未实现前直发 sendPaymentForm
 *    (蜂群审计 P1: 会误用已保存凭证造成真实扣款, 见 MessageRowContent.ets:263 同款红线)。
 *
 * 状态刷新 (FIX-33g 多账号订阅刷新, survey 域33 §7.8):
 *  - 按账号刷新: load 发起时锚定 getActiveIndex, 异步回程校验, 期间切号即丢弃并重拉
 *    (设置抽屉内切号会整抽屉关闭重建面板, 锚定校验防御非抽屉路径切号/回程竞态, 串号数据不落 UI);
 *  - updateUser 联动: 本版 TDLib 无 updatePremiumState 推送, 订阅/续订变化只靠
 *    updateUser.is_premium 翻转 (core onPremiumUserUpdate 已按 my_id 锚定当前账号);
 *    core 的监听集合无退订口, 故模块级单例注册一次, 回调派发给当前存活面板 (见
 *    ensurePremiumUpdateListener), 避免面板每次打开堆积闭包;
 *  - 多账号续订简化提示: 页头展示数据所属账号 + 多账号下 per-account 订阅说明
 *    (PC AccountsLimitBox 场景的鸿蒙简化, 不做限额盒)。
 */


interface PaymentOptionModel {
  
  months: number;
  
  amount: number;
  
  currency: string;
  
  discount: number;
  
  link: string;
  
  isCurrent: boolean;
  
  isUpgrade: boolean;
}


interface FeatureRowModel {
  
  type: string;
  title: string;
  desc: string;
  icon: string;
}


 /**
 * 特性图标表 (R27 FIX-Q2: 原 title/desc 与资源 premfeat_* 双份维护 → 文案全部走资源,
 * 本表仅存 id(key)/图标(value)/排序(字面量顺序)): 覆盖 td_api.h 全部 29 个
 * PremiumFeature 变体 (25060-25456), 顺序对齐 PC premium_promo_order
 * (tdesktop settings_premium.cpp:237 FallbackOrder)。
 * PremiumFeature 变体本身无 title/description 字段; title/desc 一律取资源
 * premfeat_{type}_title/_desc (settings base/en_US 成对, 一致性校验见
 * report-R27-fix-q2.md), 本表不再存任何文案。
 */
const FEATURE_DEFS: Record<string, string> = {
  'premiumFeatureUpgradedStories': '📸',
  'premiumFeatureIncreasedUploadFileSize': '📁',
  'premiumFeatureIncreasedLimits': '📊',
  'premiumFeatureLastSeenTimes': '🕐',
  'premiumFeatureVoiceRecognition': '🎙️',
  'premiumFeatureImprovedDownloadSpeed': '🚀',
  'premiumFeatureRealTimeChatTranslation': '🌐',
  'premiumFeatureCustomEmoji': '😀',
  'premiumFeatureEmojiStatus': '✨',
  'premiumFeatureSavedMessagesTags': '🏷️',
  'premiumFeatureBackgroundForBoth': '🖼️',
  'premiumFeatureProfileBadge': '⭐',
  'premiumFeatureMessagePrivacy': '🚫',
  'premiumFeatureAdvancedChatManagement': '🛠️',
  'premiumFeatureDisabledAds': '🛡️',
  'premiumFeatureUniqueReactions': '👍',
  'premiumFeatureAnimatedProfilePhoto': '🎞️',
  'premiumFeatureUniqueStickers': '🎨',
  'premiumFeatureBusiness': '💼',
  'premiumFeatureMessageEffects': '🎆',
  'premiumFeatureTextComposition': '✍️',
  'premiumFeatureRichMessages': '📝',
  'premiumFeatureForumTopicIcon': '🗂️',
  'premiumFeatureAppIcons': '🖥️',
  'premiumFeatureChatBoost': '📈',
  'premiumFeatureAccentColor': '🖌️',
  'premiumFeatureChecklists': '✅',
  'premiumFeaturePaidMessages': '💰',
  'premiumFeatureProtectPrivateChatContent': '🔒',
};

// ==================== FIX-33g updateUser 联动 (模块级单例) ====================


 /**
 *  面板每次打开都注册会累积引用已销毁实例的闭包 → 全模块只注册一次)。 */
let premiumListenerInstalled = false;

 /**
 *  aboutToAppear 挂入 / aboutToDisappear 清空, 闭包随面板销毁释放)。 */
let premiumPanelNotifier: (() => void) | null = null;


 /**
 * 确保 updateUser.is_premium 翻转监听已注册 (33g 刷新时机核心)。
 * 回调只做派发, 具体重拉由面板 refreshFromUserUpdate 执行; 面板销毁后插槽为空, 事件自然忽略。
 */
function ensurePremiumUpdateListener(): void {
  if (premiumListenerInstalled) return;
  premiumListenerInstalled = true;
  // 33a 封装: onPremiumUserUpdate 内部过滤本人 updateUser (getOption my_id 锚定+60s 节流)
  TDLibService.getInstance().onPremiumUserUpdate(() => {
    const n = premiumPanelNotifier;
    if (n !== null) {
      try { n(); } catch (e) { /* 忽略单个监听者异常 */ } 
    }
  });
}

@ComponentV2
export struct PremiumPanel {
  /** i18n: 按资源名取文案 (entry 资源库 base 中文/en_US 英文; 缺失回退中文字面量,
   *  动态占位经 %1$d/%1$s 由资源系统替换, 与 SettingsPanel.rs 同款) */
  private rs(key: string, fallback: string, ...args: Array<string | number>): string {
    try {
      const host = this.getUIContext().getHostContext();
      if (host) {
        return host.resourceManager.getStringByNameSync(key, ...args);
      }
    } catch (e) {
      // 资源缺失回退中文字面量
    }
    return fallback;
  }
  @Param onClose: () => void = () => {};
  
  @Local loading: boolean = true;
  
  @Local loadError: string = '';
  
  @Local stateText: string = '';
  
  @Local options: PaymentOptionModel[] = [];
  
  @Local selectedIdx: number = 0;
  
  @Local features: FeatureRowModel[] = [];
  
  @Local subscribed: boolean = false;
  
  @Local accountName: string = '';
  
  @Local accountCount: number = 0;
  
  private dataAccountIdx: number = -1;
  
  private disposed: boolean = false;

  aboutToAppear(): void {
    this.disposed = false;
    // FIX-33g: 锚定当前账号 + 挂入 updateUser 联动插槽 (模块级单例, 见 ensurePremiumUpdateListener)
    this.anchorAccount();
    ensurePremiumUpdateListener();
    premiumPanelNotifier = () => {
      if (!this.disposed) this.refreshFromUserUpdate();
    };
    this.load();
  }

  aboutToDisappear(): void {
    this.disposed = true;
    // FIX-33g: 清空插槽 (闭包随面板销毁释放; 若已有新面板挂入则保留 — 互斥下不会发生)
    if (premiumPanelNotifier !== null) {
      premiumPanelNotifier = null;
    }
  }

  
  private anchorAccount(): void {
    const idx: number = TDLibService.getInstance().getActiveIndex();
    this.dataAccountIdx = idx;
    const acc = AccountManager.getInstance().getAccount(idx);
    this.accountName = acc !== undefined ? acc.name : '';
    this.accountCount = AccountManager.getInstance().getAccounts().length;
  }

  
  private accountLabel(): string {
    return this.accountName.length > 0 ? this.accountName : this.rs('premium_current_account', '当前账号');
  }

  
   /**
   * FIX-33g updateUser 联动: is_premium 翻转回调 (core 已按 my_id 锚定当前账号)。
   * 静默重拉全量档位 — 订阅成功/到期后 UI 随之翻转 (PC 订阅成功自动关盒语义的简化:
   * 面板保持打开, 数据即时刷新)。
   */
  private refreshFromUserUpdate(): void {
    this.load();
  }

  
  private async load(): Promise<void> {
    // FIX-33g: 发起时重锚定账号; 回程校验见 try 内 (切号后丢弃并重拉新账号)
    this.anchorAccount();
    this.loading = true;
    this.loadError = '';
    // 重拉前记录当前选中档位: updateUser 联动静默重拉时选择不被复位 (26-feature-settings.md:164);
    // 档位已消失 (服务端变更) 才回落 0
    const prevSel: PaymentOptionModel | undefined = this.options[this.selectedIdx];
    try {
      const results = await Promise.all([
        TDLibService.getInstance().getPremiumState(),
        TDLibService.getInstance().getPremiumFeatures(),
      ]);
      if (this.disposed) return;
      if (this.dataAccountIdx !== TDLibService.getInstance().getActiveIndex()) {
        // 回程期间已切号: 本次结果属于旧账号, 丢弃并重拉新账号档位
        this.load();
        return;
      }
      const stateRes = results[0];
      const featuresRes = results[1];
      // state 状态文案 (formattedText: {text}); 可能为空
      const stateObj = stateRes['state'] as Record<string, Object> | undefined;
      if (stateObj !== undefined) {
        const t = stateObj['text'];
        if (typeof t === 'string') this.stateText = t;
      }
      // 档位: premiumStatePaymentOption { payment_option, is_current, is_upgrade }
      const opts = (stateRes['payment_options'] as Record<string, Object>[]) ?? [];
      const parsed: PaymentOptionModel[] = [];
      for (const o of opts) {
        const po = o['payment_option'] as Record<string, Object> | undefined;
        if (po === undefined) continue;
        const link = this.parsePaymentLink(po['payment_link'] as Record<string, Object> | undefined);
        parsed.push({
          months: (po['month_count'] as number) ?? 0,
          amount: (po['amount'] as number) ?? 0,
          currency: String(po['currency'] ?? ''),
          discount: (po['discount_percentage'] as number) ?? 0,
          link: link,
          isCurrent: o['is_current'] === true,
          isUpgrade: o['is_upgrade'] === true,
        });
      }
      this.options = parsed;
      this.subscribed = parsed.some((p: PaymentOptionModel): boolean => p.isCurrent);
      if (prevSel !== undefined) {
        // 按 months+amount+currency 匹配恢复选中 (档位排序可能变化, 下标不可靠)
        const keep: number = parsed.findIndex((p: PaymentOptionModel): boolean =>
          p.months === prevSel.months && p.amount === prevSel.amount && p.currency === prevSel.currency);
        this.selectedIdx = keep >= 0 ? keep : 0;
      } else {
        this.selectedIdx = 0;
      }
      // 特性列表: 按服务端顺序渲染, 图标查 FEATURE_DEFS, 文案走 premfeat_*_title/_desc 资源, 未命中给兜底行
      const fts = (featuresRes['features'] as Record<string, Object>[]) ?? [];
      const rows: FeatureRowModel[] = [];
      for (const f of fts) {
        const type = String(f['@type'] ?? '');
        // 图标表未命中 → 未知变体兜底行 (title 走 premfeat_unknown_title 资源)
        const icon = FEATURE_DEFS[type];
        rows.push({
          type: type,
          title: icon !== undefined ? this.rs('premfeat_' + type + '_title', '高级功能') : this.rs('premfeat_unknown_title', '高级功能'),
          desc: icon !== undefined ? this.rs('premfeat_' + type + '_desc', '') : '',
          icon: icon !== undefined ? icon : '⭐',
        });
      }
      this.features = rows;
    } catch (e) {
      // FIX-33g: 回程已销毁则丢弃 (面板已不可见, 无状态可写);
      // 已切号则本次失败结果属于旧账号, 与 try 分支同语义丢弃并重拉新账号 —
      // 直接 return 会跳过下方 loading=false, 面板永久卡"加载中…"且无重拉触发
      if (this.disposed) {
        return;
      }
      if (this.dataAccountIdx !== TDLibService.getInstance().getActiveIndex()) {
        this.load();
        return;
      }
      this.loadError = this.rs('premium_load_failed', '加载失败，请检查网络后重试');
    }
    this.loading = false;
  }

  
   /**
   * 解析档位支付链接 (InternalLinkType → t.me 站内链接)。
   * 仅支持站内发票与机器人 start 两种形态 (td_api.h:15948/15671);
   * 其余/缺失 → '' (无支付链接, 按钮置灰)。
   */
  private parsePaymentLink(link: Record<string, Object> | undefined): string {
    if (link === undefined) return '';
    const type = String(link['@type'] ?? '');
    if (type === 'internalLinkTypeInvoice') {
      const name = String(link['invoice_name'] ?? '');
      return name.length > 0 ? `https://t.me/${name}` : '';
    }
    if (type === 'internalLinkTypeBotStart') {
      const bot = String(link['bot_username'] ?? '');
      const start = String(link['start_parameter'] ?? '');
      if (bot.length === 0) return '';
      return start.length > 0 ? `https://t.me/${bot}?start=${start}` : `https://t.me/${bot}`;
    }
    return '';
  }

  
  /** ISO 4217 零小数货币 (exponent=0, 金额即整数; 按 100 整除会误显为 1/100, 38-entry-pc-settings.md:131) */
  private static readonly ZERO_DECIMAL_CURRENCIES: string[] = ['JPY', 'KRW', 'VND', 'CLP', 'ISK', 'PYG', 'RWF', 'UGX', 'VUV', 'XAF', 'XOF', 'BIF', 'DJF', 'GNF', 'KMF'];

  
  private money(amount: number, currency: string): string {
    if (currency === 'XTR') return `${amount} XTR`;
    if (PremiumPanel.ZERO_DECIMAL_CURRENCIES.indexOf(currency) >= 0) return `${amount} ${currency}`;
    return `${(amount / 100).toFixed(2)} ${currency}`;
  }

  
  private selectedLabel(): string {
    const o = this.options[this.selectedIdx];
    if (o === undefined) return '';
    const base: string = this.money(o.amount, o.currency) + this.rs('premium_per_month_suffix', '/月');
    return o.discount > 0 ? base + this.rs('premium_discount_tpl', ' · 省 %1$s%', String(o.discount)) : base;
  }

  
  private paying: boolean = false;

  
   /**
   * 订阅/升级: 确认弹窗 → openLink 打开 t.me 站内发票 (bot invoice)。
   * 33-1 支付红线: 严禁直发 sendPaymentForm (未实现 getPaymentForm 链路前禁用)。
   */
  private startPayment(): void {
    if (this.paying) return; // 在途互斥: 确认弹窗展示期间忽略连点, 防重复弹窗 (38-entry-pc-settings.md:131)
    const o = this.options[this.selectedIdx];
    if (o === undefined || o.link.length === 0) {
      this.getUIContext().getPromptAction().showToast({ message: this.rs('premium_no_link', '当前档位暂无可用支付链接') });
      return;
    }
    this.paying = true;
    // 鸿蒙 API: getPromptAction().showDialog — 模态确认框 (buttons 数组决定按钮序, res.index 为下标,
    // 仅 index===1 确认; 点遮罩/系统返回走 reject, 必须 catch — 见下方 .catch 复位在途互斥)
    this.getUIContext().getPromptAction().showDialog({
      title: this.rs('premium_subscribe', '订阅 Telegram Premium'),
      message: this.rs('premium_confirm_tpl', '将跳转到 Telegram 官方页面完成订阅（%1$s/月）。是否继续？', this.money(o.amount, o.currency)),
      buttons: [
        { text: this.rs('infoact_dialog_cancel', '取消'), color: $r('app.color.pc_text_secondary') },
        { text: this.rs('download_continue', '继续'), color: $r('app.color.pc_accent') },
      ],
    }).then(async (res: promptAction.ShowDialogSuccessResponse) => {
      this.paying = false;
      if (res.index === 1) {
        try {
          const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
          // 经 IntentRouter 单入口路由 (t.me 站内链接应用内解析, http 链接送浏览器; 文档 §3.19)
          const result = await IntentRouter.getInstance().route(o.link, { context: ctx, from: 'settings' });
          if (!result.handled) {
            // 无匹配应用等失败: 静默 (支付可走系统浏览器重试)
          }
        } catch (e) {
          // 同步抛错 (能力异常): 静默
        }
      }
    }).catch(() => {
      this.paying = false; // 遮罩/系统返回关闭弹窗: 复位互斥
    });
  }

  @Builder
  SectionHeader(title: string) {
    Text(title)
      .fontSize(12)
      .fontColor($r('app.color.pc_accent'))
      .fontWeight(FontWeight.Medium)
      .width('100%')
      .padding({ left: 20, top: 16, bottom: 6 })
  }

  build() {
    Stack() {
      PCPageShell({
        mode: 'back',
        title: 'Telegram Premium',
        onBack: () => { this.onClose(); },
        contentContainer: 'plain',
      }) {
        Column() {
          Scroll() {
            Column() {
              if (this.loading) {
                // 加载中占位
                Column() {
                  Text(this.rs('loading', '加载中…'))
                    .fontSize(14)
                    .fontColor($r('app.color.pc_text_hint'))
                }
                .width('100%')
                .padding({ top: 96 })
              } else if (this.loadError.length > 0) {
                // 加载失败: 点击重试
                Column() {
                  Text(this.loadError)
                    .fontSize(14)
                    .fontColor($r('app.color.pc_text_hint'))
                  Text(this.rs('click_retry', '点击重试'))
                    .fontSize(13)
                    .fontColor($r('app.color.pc_accent'))
                    .margin({ top: 12 })
                    .onClick(() => { this.load(); })
                }
                .width('100%')
                .padding({ top: 96 })
              } else {
                // ===== 头部渐变卡片 (静态渐变占位, 3D 星/粒子动画后续轮) =====
                Column() {
                  // 鸿蒙 API: LinearGradient 线性渐变 (survey 5.1 Canvas 方案的静态占位)
                  Row() {
                    Text('⭐')
                      .fontSize(30)
                  }
                  .width('100%')
                  .justifyContent(FlexAlign.Center)
                  Text(this.subscribed ? 'Telegram Premium' : this.rs('premium_unlock', '解锁 Telegram Premium'))
                    .fontSize(18)
                    .fontWeight(FontWeight.Bold)
                    .fontColor(Color.White)
                    .margin({ top: 10 })
                  Text(this.stateText.length > 0 ? this.stateText : (this.subscribed ? this.rs('premium_unlock_desc2', '享受 Telegram 全部高级功能') : this.rs('premium_unlock_desc', '解锁 Telegram Premium 专属能力')))
                    .fontSize(12)
                    .fontColor('#E6FFFFFF')
                    .margin({ top: 6 })
                    .textAlign(TextAlign.Center)
                  if (this.subscribed) {
                    Row() {
                      Text(this.rs('subscribed', '已订阅'))
                        .fontSize(11)
                        .fontColor(Color.White)
                    }
                    .padding({ left: 12, right: 12, top: 4, bottom: 4 })
                    .borderRadius(10)
                    .backgroundColor('#33FFFFFF')
                    .margin({ top: 10 })
                  }
                  // FIX-33g: 数据所属账号标识 (多账号下明确本页档位属于哪个账号; PC 无此显式行,
                  // 鸿蒙多账号场景必示 — 防"看错账号的订阅状态"误判)
                  Text(this.rs('premium_current_account_tpl', '当前账号 · %1$s', this.accountLabel()))
                    .fontSize(11)
                    .fontColor('#D9FFFFFF')
                    .margin({ top: 8 })
                }
                .width('100%')
                .padding({ top: 28, bottom: 28, left: 20, right: 20 })
                // R61 (00-VERIFY P1): 页头渐变去品红末色 (#D24FD8 呈"红条残留"), 改纯净蓝紫
                .linearGradient({
                  angle: 135,
                  colors: [['#4E6CF7', 0], ['#7C5CFC', 1]],
                })

                // ===== 档位区 (已订阅隐藏, PC 语义) =====
                if (!this.subscribed && this.options.length > 0) {
                  this.SectionHeader(this.rs('premium_pick_duration', '选择订阅时长'))
                  ForEach(this.options, (o: PaymentOptionModel, idx: number) => {
                    Row() {
                      Column() {
                        Text(this.rs('premium_months', '%1$d 个月', o.months))
                          .fontSize(14)
                          .fontColor($r('app.color.pc_text'))
                        Text(this.money(o.amount, o.currency) + this.rs('premium_per_month_suffix', '/月'))
                          .fontSize(12)
                          .fontColor($r('app.color.pc_text_secondary'))
                          .margin({ top: 2 })
                      }
                      .alignItems(HorizontalAlign.Start)
                      .layoutWeight(1)
                      if (o.discount > 0) {
                        Text(this.rs('premium_save_tpl', '省 %1$s%', String(o.discount)))
                          .fontSize(11)
                          .fontColor(Color.White)
                          .padding({ left: 8, right: 8, top: 3, bottom: 3 })
                          .borderRadius(9)
                          .backgroundColor($r('app.color.pc_accent'))
                      }
                      if (o.isUpgrade) {
                        Text(this.rs('premium_upgrade', '升级'))
                          .fontSize(11)
                          .fontColor($r('app.color.pc_text_hint'))
                          .margin({ left: 8 })
                      }
                      // 选中态 (radiogroup 语义简化: 高亮行 + 描边)
                      Text(this.selectedIdx === idx ? '●' : '○')
                        .fontSize(16)
                        .fontColor(this.selectedIdx === idx ? $r('app.color.pc_accent') : $r('app.color.pc_text_hint'))
                        .margin({ left: 10 })
                    }
                    .width('100%')
                    .height(58)
                    .padding({ left: 20, right: 20 })
                    .backgroundColor(this.selectedIdx === idx ? '#1A2295E8' : Color.Transparent)
                    .onClick(() => { this.selectedIdx = idx; })
                  }, (o: PaymentOptionModel, idx: number) => `${o.months}_${idx}`)
                  Divider().color($r('app.color.pc_divider'))
                } else if (this.subscribed && this.options.length > 0) {
                  // 已订阅: 展示当前档位摘要 (is_current 行)
                  ForEach(this.options, (o: PaymentOptionModel) => {
                    if (o.isCurrent) {
                      PCRow({
                        icon: SYM_STAR,
                        label: this.rs('premium_months_sub', '%1$d 个月订阅', o.months),
                        desc: this.money(o.amount, o.currency) + this.rs('premium_active_suffix', '/月 · 当前生效'),
                        value: this.rs('subscribed', '已订阅'),
                        chevron: false,
                        clickable: false,
                      })
                    }
                  }, (o: PaymentOptionModel) => `cur_${o.months}`)
                }

                // ===== 特性列表 =====
                this.SectionHeader(this.rs('premium_features', 'Premium 特性'))
                if (this.features.length === 0) {
                  Text(this.rs('premium_no_features', '暂无特性数据'))
                    .fontSize(13)
                    .fontColor($r('app.color.pc_text_hint'))
                    .padding({ left: 20, top: 12 })
                } else {
                  ForEach(this.features, (f: FeatureRowModel, idx: number) => {
                    PCRow({
                      icon: f.icon,
                      label: f.title,
                      desc: f.desc,
                      chevron: false,
                      clickable: false,
                    })
                    if (idx < this.features.length - 1) {
                      Divider().color($r('app.color.pc_divider'))
                    }
                  }, (f: FeatureRowModel) => f.type)
                }

                // 支付红线说明 (33-1): 站内发票跳转, 非应用内直发支付
                // FIX-33g 多账号续订简化提示 (PC AccountsLimitBox 的鸿蒙简化: 只提示 per-account
                // 语义, 不做账号限额盒; 单账号时不显示 — 无多账号歧义)
                Column() {
                  Text(this.rs('premium_pay_note', '订阅通过 Telegram 官方发票页面完成，本应用不直接处理支付。'))
                    .fontSize(11)
                    .fontColor($r('app.color.pc_text_hint'))
                  if (this.accountCount > 1) {
                    Text(this.subscribed
                      ? this.rs('premium_per_account_renew', 'Premium 按账号生效：「%1$s」的订阅经 Telegram 官方页面续订，其他账号需单独订阅。', this.accountLabel())
                      : this.rs('premium_per_account_show', 'Premium 按账号生效：本页展示「%1$s」的订阅档位，切换账号后自动刷新。', this.accountLabel()))
                      .fontSize(11)
                      .fontColor($r('app.color.pc_text_hint'))
                      .margin({ top: 6 })
                  }
                }
                .width('100%')
                .alignItems(HorizontalAlign.Start)
                // R59 P1-2: 底部留白 = 固定订阅按钮高 (44) + margin (14) + 安全余量 (10),
                // 防特性列表末项 (Telegram Business 行) 被底部按钮遮挡 (视觉验证实测重叠)
                // R61 (00-VERIFY P1): 余量 68→96, 特性末项滚动到底仍不被固定按钮覆盖
                .padding({ left: 20, right: 20, top: 12, bottom: 96 })
              }
            }
            .width('100%')
          }
          .layoutWeight(1)
          .scrollBar(BarState.Auto)

          // ===== 底部订阅按钮 (未订阅且加载完成时固定展示) =====
          if (!this.loading && this.loadError.length === 0 && !this.subscribed && this.options.length > 0) {
            Row() {
              // R61 (00-VERIFY P1): 长档位文案 (如年付) 截断 — 字号 15→14 + 左右内边距,
              // 降低溢出概率; 仍超长时省略号兜底 (按钮高度 44 不变)
              Text(this.rs('premium_subscribe_tpl', '订阅 Telegram Premium · %1$s', this.selectedLabel()))
                .fontSize(14)
                .fontWeight(FontWeight.Medium)
                .fontColor(Color.White)
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .padding({ left: 16, right: 16 })
            }
            .width('90%')
            .height(44)
            .borderRadius(22)
            .justifyContent(FlexAlign.Center)
            // R61 (00-VERIFY P1): 按钮渐变与页头统一去品红末色
            .linearGradient({
              angle: 135,
              colors: [['#4E6CF7', 0], ['#7C5CFC', 1]],
            })
            .margin({ bottom: 14 })
            .opacity(this.options[this.selectedIdx] !== undefined && this.options[this.selectedIdx].link.length > 0 ? 1 : 0.5)
            .onClick(() => {
              // 无支付链接档位置灰不可点
              if (this.options[this.selectedIdx] !== undefined && this.options[this.selectedIdx].link.length > 0) {
                this.startPayment();
              } else {
                this.getUIContext().getPromptAction().showToast({ message: this.rs('premium_no_link', '当前档位暂无可用支付链接') });
              }
            })
          }
        }
        .width('100%')
        .height('100%')
      }
    }
    .width('100%')
    .height('100%')
  }
}
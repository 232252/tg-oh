import { TDLibService, UiStore } from '@tgoh/core';
import { PCPageShell } from '@tgoh/uicomponents';


 /**
 * Telegram Premium 礼物/抽奖面板 (33e, tdesktop boxes/gift_premium_box.cpp 简化版)
 *
 * 数据源 (R14-33e TDLibService 礼物区封装):
 *  - checkPremiumGiftCode (td_api.h:43215): 校验礼物码 → premiumGiftCodeInfo
 *  - applyPremiumGiftCode  (td_api.h:42360): 领取 → ok, updateUser.is_premium 翻转
 *  - getGiveawayInfo       (td_api.h:49853): 抽奖参与/中奖状态 → giveawayInfo*
 *  - launchPrepaidGiveaway (td_api.h:54284): 创建端预留 (本版未接支付链路, 不暴露按钮)
 *
 * 打开方式 (联动, 见 report-R14-fix-33e.md):
 *  - 礼物码: t.me/giftcode/<slug> 深链 (TGLinkRouter 未来接 internalLinkTypePremiumGiftCode)
 *    / messagePremiumGiftCode 服务消息点击 (code_ 字段预填 initCode);
 *  - 抽奖: messageGiveaway / messageGiveawayWinners 服务消息点击 (chatId+messageId 传入,
 *    面板内 getGiveawayInfo 展示参与状态 + UiStore.openChat 跳回群聊 (P0 打开链唯一入口, 契约 §4.2))。
 *  领取成功不重复提示订阅页: onPremiumUserUpdate 已由 33a 数据层接线。
 */


/** R32 收口: 礼物错误形态 (arkts-no-obj-literals-as-types) */
interface GiftErrShape {
  code?: number;
  message?: string;
}

interface GiftCodeInfoModel {
  
  creator: string;
  
  creationDate: number;
  
  isFromGiveaway: boolean;
  
  giveawayMessageId: number;
  
  monthCount: number;
  
  dayCount: number;
  
  userId: number;
  
  useDate: number;
}


interface GiveawayInfoModel {
  
  kind: string;
  
  creationDate: number;
  
  statusText: string;
  
  isEnded: boolean;
  
  wasRefunded: boolean;
  
  isWinner: boolean;
  
  winnerCount: number;
  
  activationCount: number;
  
  giftCode: string;
  
  wonStarCount: number;
}

@ComponentV2
export struct GiftPanel {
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
  
  @Param initCode: string = '';
  
  @Param giftText: string = '';
  
  @Param giftFrom: string = '';
  
  @Param giftMonths: number = 0;
  
  @Param giveawayChatId: number = 0;
  @Param giveawayMessageId: number = 0;

  // ---- 礼物码领取区 ----
  @Local code: string = '';
  @Local checking: boolean = false;
  @Local checkedInfo: GiftCodeInfoModel | null = null;
  @Local checkError: string = '';
  @Local applying: boolean = false;
  @Local applied: boolean = false;

  // ---- 抽奖状态区 ----
  @Local giveawayLoading: boolean = false;
  @Local giveawayInfo: GiveawayInfoModel | null = null;
  @Local giveawayError: string = '';

  /** 存活守卫: 面板销毁后丢弃在途 TDLib 回调 (G 系列审计 P2, 同 AccountSwitchPanel 先例) */
  private disposed: boolean = false;

  aboutToAppear(): void {
    this.disposed = false;
    this.code = this.initCode;
    if (this.giveawayChatId !== 0 && this.giveawayMessageId !== 0) {
      this.loadGiveaway();
    }
    if (this.code.length > 0) {
      this.checkCode();
    }
  }

  // 组件生命周期回调: 面板销毁时置位 disposed, checkCode/applyCode/loadGiveaway
  // 三个异步流程回调首部校验后丢弃, 避免销毁后写 @State / 弹 toast
  aboutToDisappear(): void {
    this.disposed = true;
  }

  
  private checkCode(): void {
    const c = this.code.trim();
    if (c.length === 0) {
      this.getUIContext().getPromptAction().showToast({ message: this.rs('gift_code_required', '请输入礼物码') });
      return;
    }
    if (this.checking) return;
    this.checking = true;
    this.checkError = '';
    this.checkedInfo = null;
    TDLibService.getInstance().checkPremiumGiftCode(c).then((res: Record<string, Object>) => {
      if (this.disposed) return;   // 面板已销毁: 丢弃在途回调
      const uid = (res['user_id'] as number) ?? 0;
      const useDate = (res['use_date'] as number) ?? 0;
      this.checkedInfo = {
        // creator_id 为 MessageSender 对象 (user/chat 变体), 反查显示名需额外 RPC,
        // 简化版不解析 (消息卡片摘要已展示赠送者, 见 giftFrom 入参)
        creator: '',
        creationDate: (res['creation_date'] as number) ?? 0,
        isFromGiveaway: res['is_from_giveaway'] === true,
        giveawayMessageId: (res['giveaway_message_id'] as number) ?? 0,
        monthCount: (res['month_count'] as number) ?? 0,
        dayCount: (res['day_count'] as number) ?? 0,
        userId: uid,
        useDate: useDate,
      };
      this.applied = useDate > 0;
    }).catch((e: Object) => {
      if (this.disposed) return;   // 面板已销毁: 丢弃在途回调
      this.checkError = this.giftErrText(e);
    }).finally(() => {
      if (!this.disposed) {
        this.checking = false;
      }
    });
  }

  
  private applyCode(): void {
    if (this.applying || this.applied) return;
    // checkedInfo 恒非 null: 领取按钮仅在校验结果卡片 (checkedInfo !== null 分支) 内渲染,
    // 原 null → checkCode() 回退分支为死代码, 已删除
    this.applying = true;
    TDLibService.getInstance().applyPremiumGiftCode(this.code.trim()).then(() => {
      if (this.disposed) return;   // 面板已销毁: 丢弃在途回调
      this.applied = true;
      // 领取成功: updateUser.is_premium 翻转由 33a onPremiumUserUpdate 广播,
      // 订阅页/入口徽标自动刷新; 此处仅提示
      this.getUIContext().getPromptAction().showToast({ message: this.rs('gift_claimed_prefix', '🎉 已领取 ') + this.durationText(this.checkedInfo) });
    }).catch((e: Object) => {
      if (this.disposed) return;   // 面板已销毁: 不再弹 toast
      this.getUIContext().getPromptAction().showToast({ message: this.giftErrText(e) });
    }).finally(() => {
      if (!this.disposed) {
        this.applying = false;
      }
    });
  }

  
  /** R32 收口: 抽奖状态两分支渲染 (原 build 内 const info 局部, ArkTS 禁) */
  @Builder
  giveawayStatusBlock(info: GiveawayInfoModel) {
    if (info.kind === 'ongoing') {
      Text(info.isEnded ? this.rs('gift_giveaway_ended', '抽奖已结束') : this.rs('gift_giveaway_running', '🎉 抽奖进行中'))
        .fontSize(14)
        .fontWeight(FontWeight.Medium)
        .fontColor($r('app.color.pc_text'))
        .width('100%')
      if (info.statusText.length > 0) {
        Text(info.statusText)
          .fontSize(12)
          .fontColor($r('app.color.pc_text_secondary'))
          .width('100%')
          .margin({ top: 6 })
      }
      Text(this.rs('gift_start_time_prefix', '开始时间：') + this.fmtDate(info.creationDate))
        .fontSize(12)
        .fontColor($r('app.color.pc_text_secondary'))
        .width('100%')
        .margin({ top: 4 })
    } else {
      Text(info.wasRefunded ? this.rs('gift_giveaway_refunded', '抽奖已退款') : (info.isWinner ? this.rs('gift_winner', '🏆 你中奖了！') : this.rs('gift_giveaway_ended', '抽奖已结束')))
        .fontSize(14)
        .fontWeight(FontWeight.Medium)
        .fontColor(info.isWinner ? '#FFC94D' : $r('app.color.pc_text'))
        .width('100%')
      Text(this.rs('gift_start_time_prefix', '开始时间：') + this.fmtDate(info.creationDate))
        .fontSize(12)
        .fontColor($r('app.color.pc_text_secondary'))
        .width('100%')
        .margin({ top: 6 })
    }
  }

  private giftErrText(e: Object): string {
    const err = e as GiftErrShape | null;
    const msg = err !== null && err !== undefined ? String(err.message ?? '') : '';
    if (msg.indexOf('CODE_ALREADY_USED') >= 0 || msg.indexOf('USED') >= 0) return this.rs('gift_code_used', '该礼物码已被使用');
    if (msg.indexOf('GIFT_CODE_NOT_FOUND') >= 0) return this.rs('gift_code_not_found', '礼物码不存在');
    if (msg.indexOf('GIFT_CODE_INVALID') >= 0 || msg.indexOf('CODE_INVALID') >= 0) return this.rs('gift_code_invalid', '礼物码无效');
    if (msg.indexOf('EXPIRED') >= 0) return this.rs('gift_code_expired', '礼物码已过期');
    return msg.length > 0 ? msg : this.rs('gift_op_failed', '操作失败，请稍后重试');
  }

  
  private durationText(info: GiftCodeInfoModel | null): string {
    if (info === null) return 'Telegram Premium';
    const months = info.monthCount;
    const days = info.dayCount;
    if (months > 0 && days > 0) return months + this.rs('gift_months_sep', ' 个月 ') + days + this.rs('gift_days_premium_suffix', ' 天 Premium');
    if (months > 0) return months + this.premiumSuffix(months);
    if (days > 0) return days + this.rs('gift_days_premium_suffix', ' 天 Premium');
    return 'Telegram Premium';
  }

  /** Premium 时长后缀（单复数分 key, 对齐 plural one/other 结构; 中文无复数形态, 两 key 同值） */
  private premiumSuffix(months: number): string {
    return months === 1 ? this.rs('gift_months_premium_suffix_one', ' 个月 Premium') : this.rs('gift_months_premium_suffix_other', ' 个月 Premium');
  }

  
  private loadGiveaway(): void {
    if (this.giveawayLoading) return;
    this.giveawayLoading = true;
    this.giveawayError = '';
    this.giveawayInfo = null;
    TDLibService.getInstance().getGiveawayInfo(this.giveawayChatId, this.giveawayMessageId).then((res: Record<string, Object>) => {
      if (this.disposed) return;   // 面板已销毁: 丢弃在途回调
      const type = String(res['@type'] ?? '');
      if (type === 'giveawayInfoOngoing') {
        this.giveawayInfo = {
          kind: 'ongoing',
          creationDate: (res['creation_date'] as number) ?? 0,
          statusText: this.statusText(res['status']),
          isEnded: res['is_ended'] === true,
          wasRefunded: false,
          isWinner: false,
          winnerCount: 0,
          activationCount: 0,
          giftCode: '',
          wonStarCount: 0,
        };
      } else if (type === 'giveawayInfoCompleted') {
        this.giveawayInfo = {
          kind: 'completed',
          creationDate: (res['creation_date'] as number) ?? 0,
          statusText: '',
          isEnded: true,
          wasRefunded: res['was_refunded'] === true,
          isWinner: res['is_winner'] === true,
          winnerCount: (res['winner_count'] as number) ?? 0,
          activationCount: (res['activation_count'] as number) ?? 0,
          giftCode: String(res['gift_code'] ?? ''),
          wonStarCount: (res['won_star_count'] as number) ?? 0,
        };
      } else {
        // 未知变体 (本版 TDLib 仅 above 两种): 降级为普通展示
        this.giveawayError = this.rs('gift_state_unknown', '抽奖状态未知');
      }
    }).catch(() => {
      if (this.disposed) return;   // 面板已销毁: 丢弃在途回调
      // 未参与/无权限等: 静默降级为消息卡片自身信息 (不打断聊天)
      this.giveawayError = '';
      this.giveawayInfo = null;
    }).finally(() => {
      if (!this.disposed) {
        this.giveawayLoading = false;
      }
    });
  }

  
  private statusText(status: Object | null | undefined): string {
    if (status === null || status === undefined) return '';
    const type = String((status as Record<string, Object>)['@type'] ?? '');
    switch (type) {
      case 'giveawayParticipantStatusEligible': return this.rs('gift_eligible', '符合参与条件');
      case 'giveawayParticipantStatusParticipating': return this.rs('gift_participating', '已参与抽奖');
      case 'giveawayParticipantStatusAlreadyWasMember': return this.rs('gift_already_member', '已是成员（不符合抽奖条件）');
      case 'giveawayParticipantStatusAdministrator': return this.rs('gift_administrator', '管理员（不参与抽奖）');
      case 'giveawayParticipantStatusDisallowedCountry': return this.rs('gift_country_blocked', '所在地区不可参与');
      default: return '';
    }
  }

  
  private fmtDate(ts: number): string {
    if (ts <= 0) return '';
    const d = new Date(ts * 1000);
    const p = (n: number): string => (n < 10 ? '0' + n : String(n));
    return d.getFullYear() + '-' + p(d.getMonth() + 1) + '-' + p(d.getDate());
  }

  
  /** 打开抽奖群聊。P0 打开链收敛 (契约 §4.2): 直调 UiStore.openChat 唯一入口,
   *  不再经 TGLinkRouter t.me/c 链接 → postSticky(OpenChat) 扇出 (chatId/messageId
   *  即面板入参真源, 免链接往返重解析; 附 messageId 供 HistoryPanel 首屏后跳消息)。
   *  打开条件与原实现严格一致 (仅超级群/频道, chat_id < -1e12): 基本群组为历史
   *  t.me/c 公开链接寻址限制保留的兜底提示 (抽奖目标群必为超级群/频道, 实际不触发)。 */
  private openGiveawayMessage(): void {
    const chatId = this.giveawayChatId;
    if (chatId < -1000000000000) {
      UiStore.getInstance().openChat(chatId, this.giveawayMessageId, 'GiftPanel.openGiveawayMessage');
      return;
    }
    this.getUIContext().getPromptAction().showToast({ message: this.rs('gift_no_public_link', '该群组无公开链接') });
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
        title: this.rs('gift_title', '礼物与抽奖'),
        onBack: () => { this.onClose(); },
        contentContainer: 'plain',
      }) {
        Column() {
          Scroll() {
            Column() {
              // ===== 礼物码领取区 =====
              this.SectionHeader(this.rs('gift_code_label', '礼物码'))
              Column() {
                Text(this.rs('gift_desc', '输入或点击聊天中的礼物消息，领取 Telegram Premium 礼物。'))
                  .fontSize(12)
                  .fontColor($r('app.color.pc_text_secondary'))
                  .width('100%')
                Row() {
                  TextInput({ placeholder: this.rs('gift_code_hint', '礼物码（如 t.me/giftcode/ 后的代码）'), text: this.code })
                    .layoutWeight(1)
                    .fontSize(13)
                    .height(38)
                    .onChange((v: string) => { this.code = v; })
                  Button(this.checking ? this.rs('gift_checking', '校验中…') : this.rs('gift_check', '校验'))
                    .height(38)
                    .fontSize(13)
                    .margin({ left: 8 })
                    .enabled(!this.checking && this.code.trim().length > 0)
                    .onClick(() => { this.checkCode(); })
                }
                .width('100%')
                .margin({ top: 12 })

                // 礼物卡片摘要 (来自消息点击预填, 展示用)
                if (this.giftText.length > 0 || this.giftFrom.length > 0) {
                  Row() {
                    Text('🎁')
                      .fontSize(26)
                    Column() {
                      if (this.giftFrom.length > 0) {
                        Text(this.giftFrom + this.rs('gift_from_suffix', ' 赠送的礼物'))
                          .fontSize(13)
                          .fontColor($r('app.color.pc_text'))
                      }
                      if (this.giftText.length > 0) {
                        Text(this.giftText)
                          .fontSize(12)
                          .fontColor($r('app.color.pc_text_secondary'))
                          .margin({ top: 2 })
                      }
                      if (this.giftMonths > 0) {
                        Text(this.giftMonths + this.premiumSuffix(this.giftMonths))
                          .fontSize(12)
                          .fontColor($r('app.color.pc_accent'))
                          .margin({ top: 2 })
                      }
                    }
                    .alignItems(HorizontalAlign.Start)
                    .layoutWeight(1)
                    .margin({ left: 12 })
                  }
                  .width('100%')
                  .padding(14)
                  .borderRadius(10)
                  .backgroundColor('#14FFFFFF')
                  .margin({ top: 12 })
                }

                // 校验结果卡片
                if (this.checkError.length > 0) {
                  Text(this.checkError)
                    .fontSize(12)
                    .fontColor('#E85C5C')
                    .width('100%')
                    .margin({ top: 12 })
                }
                if (this.checkedInfo !== null) {
                  Column() {
                    Row() {
                      Text('⭐')
                        .fontSize(18)
                      Text(this.durationText(this.checkedInfo))
                        .fontSize(14)
                        .fontWeight(FontWeight.Medium)
                        .fontColor($r('app.color.pc_text'))
                        .margin({ left: 8 })
                    }
                    .width('100%')
                    if (this.checkedInfo.isFromGiveaway) {
                      Text(this.rs('gift_from_giveaway', '来自抽奖活动') + (this.checkedInfo.giveawayMessageId > 0 ? this.rs('gift_msg_id_prefix', '（消息 #') + this.checkedInfo.giveawayMessageId + '）' : ''))
                        .fontSize(12)
                        .fontColor($r('app.color.pc_text_secondary'))
                        .width('100%')
                        .margin({ top: 6 })
                    }
                    Text(this.rs('gift_created_prefix', '创建时间：') + this.fmtDate(this.checkedInfo.creationDate))
                      .fontSize(12)
                      .fontColor($r('app.color.pc_text_secondary'))
                      .width('100%')
                      .margin({ top: 4 })
                    if (this.applied || this.checkedInfo.useDate > 0) {
                      Text(this.rs('gift_claimed', '已领取') + (this.checkedInfo.useDate > 0 ? '（' + this.fmtDate(this.checkedInfo.useDate) + '）' : ''))
                        .fontSize(12)
                        .fontColor('#6BC77B')
                        .width('100%')
                        .margin({ top: 4 })
                    } else {
                      Button(this.applying ? this.rs('gift_claiming', '领取中…') : this.rs('gift_claim_btn', '领取 Premium'))
                        .height(38)
                        .fontSize(14)
                        .fontWeight(FontWeight.Medium)
                        .width('100%')
                        .margin({ top: 12 })
                        .enabled(!this.applying)
                        .onClick(() => { this.applyCode(); })
                    }
                  }
                  .width('100%')
                  .padding(14)
                  .borderRadius(10)
                  .backgroundColor('#14FFFFFF')
                  .margin({ top: 12 })
                }
              }
              .width('100%')
              .padding({ left: 20, right: 20 })

              // ===== 抽奖状态区 (消息点击进入时显示) =====
              if (this.giveawayChatId !== 0) {
                this.SectionHeader(this.rs('gift_giveaway_label', '抽奖'))
                Column() {
                  if (this.giveawayLoading) {
                    Text(this.rs('loading', '加载中…'))
                      .fontSize(13)
                      .fontColor($r('app.color.pc_text_hint'))
                      .width('100%')
                      .padding({ top: 8, bottom: 8 })
                  } else if (this.giveawayInfo !== null) {
                      this.giveawayStatusBlock(this.giveawayInfo)
                    } else if (this.giveawayError.length > 0) {
                    Text(this.giveawayError)
                      .fontSize(13)
                      .fontColor($r('app.color.pc_text_hint'))
                      .width('100%')
                  } else {
                    Text(this.rs('gift_no_info', '暂未查询到抽奖信息（需为群成员）'))
                      .fontSize(13)
                      .fontColor($r('app.color.pc_text_hint'))
                      .width('100%')
                      .padding({ top: 8, bottom: 8 })
                  }
                  // 参与链接: 打开抽奖消息 (t.me/c/<peer>/<msgId>)
                  Button(this.rs('gift_open_group', '打开抽奖群聊'))
                    .height(36)
                    .fontSize(13)
                    .width('100%')
                    .margin({ top: 10 })
                    .onClick(() => { this.openGiveawayMessage(); })
                }
                .width('100%')
                .padding({ left: 20, right: 20, top: 4 })
              }
            }
            .width('100%')
            .padding({ top: 4, bottom: 24 })
          }
          .width('100%')
          .layoutWeight(1)
        }
        .width('100%')
        .height('100%')
      }
    }
    .width('100%')
    .height('100%')
  }
}
/**
 * Boost 确认弹窗 (pc-gap T2-1: 群组 Boost 操作入口 — 弹窗组件部分)
 * - 展示 Boost 说明 (rs 文案) + 数量选择 (1/2/5 快捷 chip / 自定义输入) + 确认/取消
 * - 纯 UI 组件: TDLib 调用 (boostChat) 由父级 (InfoPanel fix-12) 经 onConfirm(count) 执行
 * - V2 @ComponentV2 + @Param 回调契约: fix-12 InfoPanel (已 V2 @ComponentV2) import 本组件, V2 父 → V2 子
 *   函数 @Param 传参先例 LeftColumn → DialogsScreen (@Param onSelect); 与 V1 @Component 混用时
 *   编译报错 (docs/ARKUI_API_USAGE.md:72), 故统一 @ComponentV2
 * - 风格: 遮罩 + 居中卡片 (InviteLinkEditOverlay 同款); 数量 chip 选中态 pc_accent 填充
 *   (ProxyEditForm 类型 chips 同款)
 * - R55 fix-53: 打开时自取 getAvailableChatBoostSlots 动态裁剪可选数量 chip (超可用槽位不可选);
 *   标题按 isChannel 取词 (提升群组/提升频道); 空槽位 (非 Premium / 本月槽位已用完) 展示
 *   Premium 引导文案替代数量选择
 */
import { TDLibService } from '@tgoh/core';

@ComponentV2
export struct BoostConfirmDialog {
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
  /** 确认回调: 父级执行 boostChat(chatId, count) (fix-12 InfoPanel 契约, 参数即所选数量) */
  @Param onConfirm: (count: number) => void = (count: number) => {};
  /** 取消/关闭回调 (遮罩点击 / 取消按钮) */
  @Param onCancel: () => void = () => {};
  /** 会话是否为频道 (fix-53: 标题取词 提升群组/提升频道; 父级传 dialog.isChannel) */
  @Param isChannel: boolean = false;

  /** 快捷数量预设 (tdesktop Boost 弹窗同款: 1/2/5) */
  private static readonly PRESET_COUNTS: number[] = [1, 2, 5];
  /** "自定义" chip 的 index (选中后显示数量输入框) */
  private static readonly CUSTOM_INDEX: number = 3;

  /** 当前选中 chip index (0-2 对应 PRESET_COUNTS, 3=自定义) */
  @Local selectedIndex: number = 0;
  /** 自定义数量输入串 (仅选中"自定义"时展示/生效; 切换 chip 时清空) */
  @Local customCount: string = '';
  /** fix-53: 可用 (未占用且非冷却) Boost 槽位数; -1=加载中/加载失败 → 不裁剪 (提交时父级仍校验) */
  @Local freeSlots: number = -1;
  /** fix-53: 当前用户是否 Premium (仅空槽位时经 getMe 判定, 区分 引导升级/槽位耗尽 两类文案) */
  @Local isPremium: boolean = false;

  aboutToAppear(): void {
    this.loadSlots();
  }

  /** fix-53: 自取可用槽位裁剪可选数量 (tl:13718; 槽位 = Premium 每月可用 boost 次数,
   *  非 Premium 用户 slots 为空数组 tl:6857-6863; 可用 = 未占用 (currently_boosted_chat_id==0,
   *  tl:6859) 且非冷却 (cooldown_until_date==0, 冷却中槽位不可立即使用) — 过滤口径与父级
   *  submitBoost 一致, 保证弹窗可选项与提交实际执行数一致) */
  private async loadSlots(): Promise<void> {
    try {
      const res = await TDLibService.getInstance().getAvailableChatBoostSlots();
      const raw = res['slots'] as Record<string, Object>[] | undefined;
      let free: number = 0;
      for (const s of raw ?? []) {
        if (((s['currently_boosted_chat_id'] as number) ?? 0) === 0
          && ((s['cooldown_until_date'] as number) ?? 0) === 0) {
          free++;
        }
      }
      this.freeSlots = free;
      // 裁剪结果使当前选中预设不可选 (如加载完成前已点选 5, 实际仅 1 槽) → 回落首个预设
      if (this.selectedIndex !== BoostConfirmDialog.CUSTOM_INDEX
        && !this.isCountSelectable(BoostConfirmDialog.PRESET_COUNTS[this.selectedIndex])) {
        this.selectedIndex = 0;
      }
      if (free === 0) {
        this.checkPremium();
      }
    } catch (e) {
      // 加载失败保持 -1: 不裁剪保守放行 (父级提交时仍校验, 无静默降级)
    }
  }

  /** fix-53: Premium 判定 (getMe.is_premium; 仅空槽位时调用区分文案; 失败按非 Premium 处理) */
  private async checkPremium(): Promise<void> {
    try {
      const me = await TDLibService.getInstance().getMe();
      this.isPremium = (me['is_premium'] as boolean) === true;
    } catch (e) {
      this.isPremium = false;
    }
  }

  /** fix-53: chip 可选性 — 超可用槽位不可选 (freeSlots<0 加载中/失败时不裁剪) */
  private isCountSelectable(count: number): boolean {
    return this.freeSlots < 0 || count <= this.freeSlots;
  }

  private pickCount(index: number): void {
    this.selectedIndex = index;
    this.customCount = '';
  }

  private doConfirm(): void {
    let count: number = 0;
    if (this.selectedIndex === BoostConfirmDialog.CUSTOM_INDEX) {
      count = parseInt(this.customCount.trim(), 10);
      if (!Number.isInteger(count) || count <= 0) {
        // 鸿蒙 API: getUIContext().getPromptAction().showToast — 轻量气泡提示, 自动消隐不阻塞交互 (API 10+)
        this.getUIContext().getPromptAction().showToast({ message: this.rs('boost_custom_invalid', '请输入有效的 Boost 数量') });
        return;
      }
    } else {
      count = BoostConfirmDialog.PRESET_COUNTS[this.selectedIndex];
    }
    // fix-53: 槽位裁剪后的最终防线 (打开后槽位可能已被占用/进入冷却) — 超可用槽位直接提示短路
    if (this.freeSlots >= 0 && count > this.freeSlots) {
      this.getUIContext().getPromptAction().showToast({ message: this.rs('boost_slots_insufficient', '可用 Boost 槽位不足，最多可提升 %1$d 次', this.freeSlots) });
      return;
    }
    this.onConfirm(count);
  }

  /** 数量选择 chip (ProxyEditForm 类型 chips 同款: 选中 pc_accent 填充白字, 未选中 pc_input_bg 次级字;
   *  fix-53: enabled=false 超可用槽位不可选, 整体降透明并拦截点击) */
  @Builder
  countChip(label: string, index: number, enabled: boolean) {
    Text(label)
      .fontSize(13)
      .fontColor(this.selectedIndex === index ? Color.White : $r('app.color.pc_text_secondary'))
      .backgroundColor(this.selectedIndex === index ? $r('app.color.pc_accent') : $r('app.color.pc_input_bg'))
      .padding({ left: 16, right: 16, top: 7, bottom: 7 })
      .borderRadius(12)
      .margin({ right: 8 })
      .opacity(enabled ? 1 : 0.45)
      .onClick(() => { if (enabled) this.pickCount(index); })
  }

  build() {
    Stack() {
      // 遮罩 (点击关闭, 同 InviteLinkEditOverlay)
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor($r('app.color.pc_overlay'))
        .onClick(() => { this.onCancel(); })

      // 居中卡片
      Column() {
        // fix-53: 标题按会话类型取词 (提升群组/提升频道, 入口行同款语义)
        Text(this.isChannel ? this.rs('boost_dialog_title_channel', '提升频道') : this.rs('boost_dialog_title_group', '提升群组'))
          .fontSize(16)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.pc_text'))

        Text(this.rs('boost_dialog_desc', 'Premium 成员可以 Boost 本群组，帮助其成长并解锁新功能。Boost 提供者会在个人主页显示徽章，并在会话列表名字旁显示特殊图标。'))
          .fontSize(12)
          .fontColor($r('app.color.pc_text_hint'))
          .lineHeight(18)
          .margin({ top: 6 })

        // fix-53: 空槽位 (非 Premium / 本月槽位已用完) → Premium 引导文案替代数量选择
        if (this.freeSlots === 0) {
          Text(this.isPremium
            ? this.rs('boost_slots_exhausted', '本月 Boost 次数已用完，槽位将在下月恢复。')
            : this.rs('boost_premium_guide', 'Boost 是 Telegram Premium 专属功能，升级 Premium 后每月可获得 Boost 次数。'))
            .fontSize(12)
            .fontColor($r('app.color.pc_accent'))
            .lineHeight(18)
            .width('100%')
            .margin({ top: 10 })
        } else {
          Text(this.rs('boost_dialog_count_label', 'Boost 数量'))
            .fontSize(12)
            .fontColor($r('app.color.pc_text_hint'))
            .width('100%')
            .margin({ top: 14, bottom: 6 })

          Row() {
            // fix-53: 超可用槽位的预设 chip 不可选 (disabled 态), 自定义数上限经 doConfirm 校验
            this.countChip('1', 0, this.isCountSelectable(1))
            this.countChip('2', 1, this.isCountSelectable(2))
            this.countChip('5', 2, this.isCountSelectable(5))
            this.countChip(this.rs('boost_dialog_custom', '自定义'), BoostConfirmDialog.CUSTOM_INDEX, true)
          }
          .width('100%')

          // 自定义数量输入 (仅选中"自定义"时展示)
          if (this.selectedIndex === BoostConfirmDialog.CUSTOM_INDEX) {
            TextInput({ text: this.customCount, placeholder: this.rs('boost_custom_placeholder', '输入数量') })
              .width('100%')
              .height(36)
              .fontSize(13)
              .type(InputType.Number)
              .margin({ top: 10 })
              .onChange((v: string) => { this.customCount = v; })
          }
        }

        Row() {
          Button(this.rs('infoact_dialog_cancel', '取消'))
            .fontSize(13)
            .height(36)
            .layoutWeight(1)
            .backgroundColor($r('app.color.pc_divider'))
            .fontColor($r('app.color.pc_text'))
            .onClick(() => { this.onCancel(); })
          // fix-53: 空槽位 (引导模式) 时禁用确认 — 无可用槽位提交无意义, 由引导文案承接
          Button(this.rs('boost_dialog_confirm', '确认 Boost'))
            .fontSize(13)
            .height(36)
            .layoutWeight(1)
            .backgroundColor($r('app.color.pc_accent'))
            .fontColor(Color.White)
            .margin({ left: 8 })
            .enabled(this.freeSlots !== 0)
            .onClick(() => { this.doConfirm(); })
        }
        .width('100%')
        .margin({ top: 16 })
      }
      .width('92%')
      .constraintSize({ maxWidth: 340 })
      .padding(20)
      .borderRadius(12)
      .backgroundColor($r('app.color.pc_header'))
    }
    .width('100%')
    .height('100%')
    .alignContent(Alignment.Center)
  }
}

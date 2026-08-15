import { TDLibService } from '@tgoh/core';
import { promptAction } from '@kit.ArkUI';
import { SetPasswordPanel } from './SetPasswordPanel';
import { BlockedUsersPanel } from './BlockedUsersPanel';
import { DeleteAccountPanel } from './DeleteAccountPanel';
import { PrivacyExceptionsPanel } from './PrivacyExceptionsPanel';
import { PCPageShell, PCRow, PCOverlay, SYM_KEY, SYM_CLOCK, SYM_HOURGLASS, SYM_STOP, PCSwitchRow } from '@tgoh/uicomponents';


 /**
 * PC 风隐私设置页 (tdesktop settings_privacy_security 语义, 简化版)
 * - 在线状态/头像/转发链接/手机号/通话/点对点通话/邀请/简介 可见性
 * - 已读时间开关 (在线状态受限时显示二级行, get/setReadDatePrivacySettings)
 * - 每项三态: 所有人/联系人/无人
 * - F37: 每项二级「例外」行 (R48 A27 P2-2) → PrivacyExceptionsPanel 成员选择编辑
 *   用户例外列表, 保存 userPrivacySettingRuleAllowUsers/RestrictUsers (极性随主规则)
 * (规则通过 setUserPrivacySettingRules 实时生效)
 *
 * 骨架收敛: 头栏 → PCPageShell, 规则行 → PCRow (值+箭头+ActionMenu),
 * 子面板 → PCOverlay + 单 currentPage (修复原先内联渲染无遮罩的布局缺陷),
 * 两步验证/账号自动删除 → SymbolGlyph 矢量图标。
 */
@ComponentV2
export struct PrivacyPanel {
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
  // 删除账号成功后关闭整个设置抽屉 (由 SettingsPanel 注入, 参照 AccountSwitchPanel.onSwitched 语义)
  @Param onCloseSettings: () => void = () => {};
  // 0=所有人 1=联系人 2=无人
  @Local statusRule: number = 0;
  @Local photoRule: number = 0;
  // 扩展隐私项 (三态, 与 statusRule 同语义)
  @Local linkRule: number = 0;
  @Local phoneRule: number = 0;
  @Local callsRule: number = 0;
  @Local p2pRule: number = 0;
  @Local invitesRule: number = 0;
  @Local bioRule: number = 0;
  
  @Local showReadDate: boolean = true;
  
  @Local readDateLoaded: boolean = false;
  @Local loaded: boolean = false;
  
  @Local loadFailed: boolean = false;
  
  @Local currentPage: string = '';

  // F37: 例外编辑面板参数 (exceptionSetting 非空时 currentPage='exceptions')
  @Local exceptionSetting: string = '';

  @Local exceptionLabel: string = '';

  @Local accountTtlDays: number = 0;
  
  @Local autoDeleteSeconds: number = 0;
  
  @Local hasPassword: boolean = false;
  
  @Local pendingResetDate: number = 0;
  
  private ruleCache: Map<string, Record<string, Object>[]> = new Map();

  private static readonly RULE_TYPES: string[] = [
    // schema 对齐 (tl:8841/8844/8859): 单数 Rule; DisallowAll→RestrictAll
    'userPrivacySettingRuleAllowAll',
    'userPrivacySettingRuleAllowContacts',
    'userPrivacySettingRuleRestrictAll',
  ];

  aboutToAppear(): void {
    this.loadRules();
  }

  private async loadRules(): Promise<void> {
    try {
      const svc = TDLibService.getInstance();
      // 8 项规则互不依赖, Promise.all 并行拉取 (串行 await 徒增首屏等待; 任一失败由外层 catch 统一置 loadFailed)
      // ArkTS 不支持数组解构 (arkts-no-destruct-decls), 逐项按索引取值
      const results: Record<string, Object>[] = await Promise.all([
        svc.getUserPrivacySettingRules('userPrivacySettingShowStatus'),
        svc.getUserPrivacySettingRules('userPrivacySettingShowProfilePhoto'),
        // 扩展隐私项
        svc.getUserPrivacySettingRules('userPrivacySettingShowLinkInForwardedMessages'),
        svc.getUserPrivacySettingRules('userPrivacySettingShowPhoneNumber'),
        svc.getUserPrivacySettingRules('userPrivacySettingAllowCalls'),
        svc.getUserPrivacySettingRules('userPrivacySettingAllowPeerToPeerCalls'),
        svc.getUserPrivacySettingRules('userPrivacySettingAllowChatInvites'),
        svc.getUserPrivacySettingRules('userPrivacySettingShowBio'),
      ]);
      const status = results[0];
      const photo = results[1];
      const link = results[2];
      const phone = results[3];
      const calls = results[4];
      const p2p = results[5];
      const invites = results[6];
      const bio = results[7];
      this.statusRule = this.ruleIndex(status);
      this.photoRule = this.ruleIndex(photo);
      this.linkRule = this.ruleIndex(link);
      this.phoneRule = this.ruleIndex(phone);
      this.callsRule = this.ruleIndex(calls);
      this.p2pRule = this.ruleIndex(p2p);
      this.invitesRule = this.ruleIndex(invites);
      this.bioRule = this.ruleIndex(bio);
      // 缓存各设置规则列表 (保存时合并例外用)
      this.cacheRules('userPrivacySettingShowStatus', status);
      this.cacheRules('userPrivacySettingShowProfilePhoto', photo);
      this.cacheRules('userPrivacySettingShowLinkInForwardedMessages', link);
      this.cacheRules('userPrivacySettingShowPhoneNumber', phone);
      this.cacheRules('userPrivacySettingAllowCalls', calls);
      this.cacheRules('userPrivacySettingAllowPeerToPeerCalls', p2p);
      this.cacheRules('userPrivacySettingAllowChatInvites', invites);
      this.cacheRules('userPrivacySettingShowBio', bio);
    } catch (e) {
      // 任一规则加载失败: 标记失败态, UI 整组禁用并提示重试 (避免默认值误覆盖服务端)
      this.loadFailed = true;
    } finally {
      this.loaded = true;
    }
    // 账号 TTL / 自动删除 / 两步验证 / 已读时间: 各自独立加载 (RB7-P2, E-06),
    // 单项失败仅保持自身原状态 (未设置/关闭), 不阻断其余项, 不置 loadFailed
    const svc = TDLibService.getInstance();
    try {
      this.accountTtlDays = await svc.getAccountTtl();
    } catch (e) {
      // 加载失败保持默认原状态
    }
    try {
      this.autoDeleteSeconds = await svc.getDefaultAutoDeleteTime();
    } catch (e) {
      // 加载失败保持默认原状态
    }
    // 两步验证状态 (独立加载, refreshPasswordState 内部已有独立 try; 失败保持默认"未开启")
    await this.refreshPasswordState();
    try {
      // Y02a 收敛: getReadDatePrivacySettings 封装 (tl:15422, 已读时间隐私)
      const rd = await svc.getReadDatePrivacySettings();
      this.showReadDate = rd['show_read_date'] !== false;
      this.readDateLoaded = true;
    } catch (e) {
      // 加载失败保持默认原状态
    }
  }

  
  private retryLoad(): void {
    this.loadFailed = false;
    this.loadRules();
  }

  
   /**
   *  has_password 标记是否已开启, pending_reset_date>0 表示已申请重置、等待确认期结束;
   *  查询失败保持原值, 与 TTL/自动删除同模式) */
  private async refreshPasswordState(): Promise<void> {
    try {
      const st = await TDLibService.getInstance().getPasswordState();
      this.hasPassword = (st['has_password'] as boolean) ?? false;
      this.pendingResetDate = (st['pending_reset_date'] as number) ?? 0;
    } catch (e) {
      // 查询失败保持原值
    }
  }

  
  private passwordLabel(): string {
    if (this.pendingResetDate > 0) return this.rs('privacy_reset_pending', '重置待确认');
    return this.hasPassword ? this.rs('passcode_enabled', '已开启') : this.rs('privacy_off', '未开启');
  }

  
  private ttlLabel(): string {
    if (this.accountTtlDays <= 0) return this.rs('not_set', '未设置');
    if (this.accountTtlDays >= 365) return Math.round(this.accountTtlDays / 365) + this.rs('privacy_year_suffix', ' 年');
    if (this.accountTtlDays >= 30) return Math.round(this.accountTtlDays / 30) + this.rs('privacy_month_suffix', ' 个月');
    return this.accountTtlDays + this.rs('infoact_days_suffix', ' 天');
  }

  
  private async setTtl(days: number): Promise<void> {
    const prev = this.accountTtlDays;
    this.accountTtlDays = days;
    try {
      await TDLibService.getInstance().setAccountTtl(days);
    } catch (e) {
      this.accountTtlDays = prev; // 保存失败恢复开关原状态
      // 鸿蒙 API: getUIContext().getPromptAction().showToast — 组件内 UIContext 绑定上下文, 优于全局 promptAction
      // (docs/pitfalls/kit-arkui.md §4.3); 同款失败提示见 setAutoDelete
      this.getUIContext().getPromptAction().showToast({ message: this.rs('setting_failed', '设置失败') });
    }
  }

  
   /**
   *  0=永久/3 天/1 周/1 个月; 均 86400 整数倍, schema 校验合法) */
  private autoDeleteLabel(): string {
    if (this.autoDeleteSeconds <= 0) return this.rs('forever', '永久');
    const days = Math.round(this.autoDeleteSeconds / 86400);
    if (days === 3) return this.rs('duration_3d', '3 天');
    if (days === 7) return this.rs('infoact_autodel_1w', '1 周');
    if (days === 30) return this.rs('infoact_autodel_1m', '1 个月');
    return days + this.rs('infoact_days_suffix', ' 天');
  }

  
  private async setAutoDelete(seconds: number): Promise<void> {
    const prev = this.autoDeleteSeconds;
    this.autoDeleteSeconds = seconds;
    try {
      await TDLibService.getInstance().setDefaultAutoDeleteTime(seconds);
    } catch (e) {
      this.autoDeleteSeconds = prev; // 保存失败恢复开关原状态
      this.getUIContext().getPromptAction().showToast({ message: this.rs('setting_failed', '设置失败') });
    }
  }

  
   /**
   *  Y02a 收敛: setReadDatePrivacySettings 封装 (乐观更新, 保存失败恢复开关原状态,
   *  与规则行失败回滚同模式) */
  private async setShowReadDate(v: boolean): Promise<void> {
    const prev = this.showReadDate;
    this.showReadDate = v;
    try {
      await TDLibService.getInstance().setReadDatePrivacySettings(v);
    } catch (e) {
      this.showReadDate = prev; // 保存失败恢复开关原状态
      this.getUIContext().getPromptAction().showToast({ message: this.rs('setting_failed', '设置失败') });
    }
  }

  
  private cacheRules(setting: string, res: Record<string, Object>): void {
    this.ruleCache.set(setting, (res['rules'] as Record<string, Object>[] | undefined) ?? []);
  }

  /** F37: 例外面板保存成功后重拉该设置规则, 同步 ruleCache (例外计数/后续三态保存合并用) */
  private async refreshRuleCache(setting: string): Promise<void> {
    try {
      const res = await TDLibService.getInstance().getUserPrivacySettingRules(setting);
      this.cacheRules(setting, res);
    } catch (e) {
      // 刷新失败保持旧缓存
    }
  }

  private ruleIndex(res: Record<string, Object>): number {
    // getUserPrivacySettingRules 返回 userPrivacySettingRules{rules: [Rule...]} — rules 本身就是数组
    // (原实现多取一层 rules['rules'] 恒 undefined → 全部规则恒显示"所有人", 且保存会覆盖服务端)
    const arr = res['rules'] as Record<string, Object>[] | undefined;
    if (!arr || arr.length === 0) return 0;
    // 遍历识别主规则: 例外规则 (AllowUsers/RestrictUsers 等) 混排时不以 rules[0] 为准,
    // 否则设过例外的规则恒显示"无人"
    for (const r of arr) {
      const t = r['@type'] as string;
      // 返回规则同为单数 Rule (tl:8841-8859)
      if (t === 'userPrivacySettingRuleAllowAll') return 0;
      if (t === 'userPrivacySettingRuleAllowContacts') return 1;
      if (t === 'userPrivacySettingRuleRestrictAll') return 2;
    }
    return 2;
  }

  
   /**
   *  无 id 列表的类别例外如 AllowBots/RestrictContacts 计 1 条) */
  private exceptionCount(setting: string): number {
    const cached = this.ruleCache.get(setting);
    if (!cached || cached.length === 0) return 0;
    let n = 0;
    for (const r of cached) {
      const t = r['@type'] as string;
      if (t === 'userPrivacySettingRuleAllowAll'
        || t === 'userPrivacySettingRuleAllowContacts'
        || t === 'userPrivacySettingRuleRestrictAll') {
        continue;
      }
      const uids = r['user_ids'] as number[] | undefined;
      const cids = r['chat_ids'] as number[] | undefined;
      if (uids && uids.length > 0) {
        n += uids.length;
      }
      if (cids && cids.length > 0) {
        n += cids.length;
      }
      if ((!uids || uids.length === 0) && (!cids || cids.length === 0)) {
        n += 1;
      }
    }
    return n;
  }

  
  private exceptionDesc(setting: string): string {
    const n = this.exceptionCount(setting);
    return n > 0 ? n + this.rs('privacy_exceptions_suffix', ' 个例外') : '';
  }

  private async saveStatus(v: number): Promise<void> {
    const prev = this.statusRule;
    this.statusRule = v;
    if (!(await this.saveRule('userPrivacySettingShowStatus', v))) {
      this.statusRule = prev; // 保存失败回滚 UI, 避免显示与服务端不一致
    }
  }

  private async savePhoto(v: number): Promise<void> {
    const prev = this.photoRule;
    this.photoRule = v;
    if (!(await this.saveRule('userPrivacySettingShowProfilePhoto', v))) {
      this.photoRule = prev; // 保存失败回滚 UI, 避免显示与服务端不一致
    }
  }

  
  private async saveRule(setting: string, v: number): Promise<boolean> {
    try {
      // 合并既有例外 (AllowUsers/RestrictUsers 等) 而非整体覆盖: 仅替换主规则, 保留例外列表
      const cached = this.ruleCache.get(setting);
      let merged: Record<string, Object>[] | undefined;
      if (cached && cached.length > 0) {
        merged = [{ '@type': PrivacyPanel.RULE_TYPES[v] }];
        for (const r of cached) {
          const t = r['@type'] as string;
          if (t !== 'userPrivacySettingRuleAllowAll'
            && t !== 'userPrivacySettingRuleAllowContacts'
            && t !== 'userPrivacySettingRuleRestrictAll') {
            merged.push(r);
          }
        }
      }
      await TDLibService.getInstance().setUserPrivacySettingRules(setting, PrivacyPanel.RULE_TYPES[v], merged);
      if (merged) this.ruleCache.set(setting, merged); // 成功后同步缓存, 失败保持旧例外可重试
      this.getUIContext().getPromptAction().showToast({ message: this.rs('saved', '已保存') });
      return true;
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: this.rs('save_failed_short', '保存失败') });
      return false;
    }
  }

  private ruleLabel(v: number): string {
    if (v === 0) return this.rs('privacy_everyone', '所有人');
    if (v === 1) return this.rs('privacy_contacts', '我的联系人');
    return this.rs('privacy_nobody', '无人');
  }

  
  @Builder
  ruleRow(label: string, setting: string, value: number, onChange: (v: number) => void) {
    Column() {
      PCRow({
        label: label,
        value: this.ruleLabel(value),
        chevron: true,
        onRowClick: () => {
          // 鸿蒙 API: getUIContext().getPromptAction().showActionMenu — 外点/遮罩关闭时 Promise reject,
          // 必须 .catch 兜底, 否则 unhandled rejection (R52 P2, 组内通病)
          this.getUIContext().getPromptAction().showActionMenu({
            title: label,
            buttons: [
              { text: this.rs('privacy_everyone', '所有人'), color: $r('app.color.pc_text') },
              { text: this.rs('privacy_contacts', '我的联系人'), color: $r('app.color.pc_text') },
              { text: this.rs('privacy_nobody', '无人'), color: $r('app.color.pc_text') },
            ],
          }).then((res: promptAction.ActionMenuSuccessResponse) => {
            if (res.index >= 0 && res.index <= 2) {
              onChange(res.index);
            }
          }).catch(() => {});
        }
      })
      Divider().color($r('app.color.pc_divider'))
      // F37: 例外列表编辑入口 (R48 A27 P2-2) — tdesktop 例外行语义, 点击进入成员选择面板
      PCRow({
        label: this.rs('privacy_exceptions', '例外'),
        value: this.exceptionCount(setting) > 0 ? this.exceptionDesc(setting) : this.rs('privacy_no_exceptions', '无例外'),
        chevron: true,
        onRowClick: () => {
          this.exceptionSetting = setting;
          this.exceptionLabel = label;
          this.currentPage = 'exceptions';
        }
      })
    }
    .width('100%')
  }

  build() {
    Stack() {
      if (!this.loaded) {
        Column() {
          Text(this.rs('loading', '加载中…')).fontSize(13).fontColor($r('app.color.pc_text_hint'))
        }
        .width('100%')
        .height('100%')
        .justifyContent(FlexAlign.Center)
        .backgroundColor($r('app.color.pc_bg'))
      } else {
        PCPageShell({
          mode: 'back',
          title: $r('app.string.settings_privacy'),
          onBack: () => { this.onClose(); }
        }) {
          // 可见性规则卡片 (加载失败时整组禁用并显示重试, 防止误保存)
          if (this.loadFailed) {
            Column() {
              Text(this.rs('privacy_load_failed', '隐私规则加载失败'))
                .fontSize(14)
                .fontColor($r('app.color.pc_text'))
              Text(this.rs('privacy_load_failed_note', '请检查网络后重试，避免使用默认值覆盖服务器设置'))
                .fontSize(11)
                .fontColor($r('app.color.pc_text_hint'))
                .margin({ top: 4 })
              Button(this.rs('export_retry', '重试'))
                .fontSize(13)
                .height(32)
                .margin({ top: 12 })
                .onClick(() => { this.retryLoad(); })
            }
            .width('100%')
            .padding({ top: 28, bottom: 28 })
            .alignItems(HorizontalAlign.Center)
            .backgroundColor($r('app.color.pc_header'))
            .borderRadius(10)
            .margin({ left: 12, right: 12 })
          } else {
            Column() {
              this.ruleRow(this.rs('privacy_last_seen', '在线状态'), 'userPrivacySettingShowStatus', this.statusRule, (v: number) => { this.saveStatus(v); })
              // F13: 已读时间二级开关 (tdesktop 语义: 仅当在线状态非"所有人"时显示)
              if (this.statusRule !== 0 && this.readDateLoaded) {
                Divider().color($r('app.color.pc_divider'))
                PCSwitchRow({
                  label: this.rs('privacy_read_time', '显示已读时间'),
                  desc: this.rs('privacy_read_time_desc', '关闭后，其他人将看不到你已读消息的时间'),
                  isOn: this.showReadDate,
                  onChange: (v: boolean) => { this.setShowReadDate(v); }
                })
              }
              Divider().color($r('app.color.pc_divider'))
              this.ruleRow(this.rs('privacy_profile_photo', '头像'), 'userPrivacySettingShowProfilePhoto', this.photoRule, (v: number) => { this.savePhoto(v); })
              Divider().color($r('app.color.pc_divider'))
              this.ruleRow(this.rs('privacy_forwards', '转发链接'), 'userPrivacySettingShowLinkInForwardedMessages', this.linkRule, (v: number) => {
                const prev = this.linkRule;
                this.linkRule = v;
                this.saveRule('userPrivacySettingShowLinkInForwardedMessages', v).then((ok: boolean) => {
                  if (!ok) this.linkRule = prev; // 保存失败回滚 UI
                });
              })
              Divider().color($r('app.color.pc_divider'))
              this.ruleRow(this.rs('contact_phone_hint', '手机号'), 'userPrivacySettingShowPhoneNumber', this.phoneRule, (v: number) => {
                const prev = this.phoneRule;
                this.phoneRule = v;
                this.saveRule('userPrivacySettingShowPhoneNumber', v).then((ok: boolean) => {
                  if (!ok) this.phoneRule = prev; // 保存失败回滚 UI
                });
              })
              Divider().color($r('app.color.pc_divider'))
              this.ruleRow(this.rs('calls_title', '通话'), 'userPrivacySettingAllowCalls', this.callsRule, (v: number) => {
                const prev = this.callsRule;
                this.callsRule = v;
                this.saveRule('userPrivacySettingAllowCalls', v).then((ok: boolean) => {
                  if (!ok) this.callsRule = prev; // 保存失败回滚 UI
                });
              })
              Divider().color($r('app.color.pc_divider'))
              this.ruleRow(this.rs('privacy_p2p_calls', '点对点通话'), 'userPrivacySettingAllowPeerToPeerCalls', this.p2pRule, (v: number) => {
                const prev = this.p2pRule;
                this.p2pRule = v;
                this.saveRule('userPrivacySettingAllowPeerToPeerCalls', v).then((ok: boolean) => {
                  if (!ok) this.p2pRule = prev; // 保存失败回滚 UI
                });
              })
              Divider().color($r('app.color.pc_divider'))
              this.ruleRow(this.rs('invite', '邀请'), 'userPrivacySettingAllowChatInvites', this.invitesRule, (v: number) => {
                const prev = this.invitesRule;
                this.invitesRule = v;
                this.saveRule('userPrivacySettingAllowChatInvites', v).then((ok: boolean) => {
                  if (!ok) this.invitesRule = prev; // 保存失败回滚 UI
                });
              })
              Divider().color($r('app.color.pc_divider'))
              this.ruleRow(this.rs('privacy_bio', '简介'), 'userPrivacySettingShowBio', this.bioRule, (v: number) => {
                const prev = this.bioRule;
                this.bioRule = v;
                this.saveRule('userPrivacySettingShowBio', v).then((ok: boolean) => {
                  if (!ok) this.bioRule = prev; // 保存失败回滚 UI
                });
              })
            }
            .width('100%')
            .backgroundColor($r('app.color.pc_header'))
            .borderRadius(10)
            .margin({ left: 12, right: 12 })
          }

          // 两步验证入口 (SYM_KEY 矢量图标)
          Column() {
            PCRow({ icon: SYM_KEY, label: this.rs('login_password', '两步验证'), value: this.passwordLabel(), chevron: true, onRowClick: () => { this.currentPage = 'password'; } })
          }
          .width('100%')
          .backgroundColor($r('app.color.pc_header'))
          .borderRadius(10)
          .margin({ top: 8, left: 12, right: 12 })

          // 已屏蔽用户入口
          Column() {
            // 已替换 SYM_STOP (禁止; 屏蔽语义)
            PCRow({ icon: SYM_STOP, label: this.rs('blocked_title', '已屏蔽用户'), chevron: true, onRowClick: () => { this.currentPage = 'blocked'; } })
          }
          .width('100%')
          .backgroundColor($r('app.color.pc_header'))
          .borderRadius(10)
          .margin({ top: 8, left: 12, right: 12 })

          // 账号自动删除 (点击弹菜单, 替代原 bindMenu 右键菜单, 与规则行交互一致)
          Column() {
            PCRow({
              icon: SYM_CLOCK,
              label: this.rs('privacy_auto_delete', '账号自动删除'),
              value: this.ttlLabel(),
              chevron: true,
              onRowClick: () => {
                // 鸿蒙 API: showActionMenu 外点取消会 reject, .catch 兜底防 unhandled rejection (R52 P2)
                this.getUIContext().getPromptAction().showActionMenu({
                  title: this.rs('privacy_auto_delete', '账号自动删除'),
                  buttons: [
                    { text: this.rs('infoact_autodel_1m', '1 个月'), color: $r('app.color.pc_text') },
                    { text: this.rs('privacy_3m', '3 个月'), color: $r('app.color.pc_text') },
                    { text: this.rs('privacy_6m', '6 个月'), color: $r('app.color.pc_text') },
                    { text: this.rs('privacy_1y', '1 年'), color: $r('app.color.pc_text') },
                  ],
                }).then((res: promptAction.ActionMenuSuccessResponse) => {
                  const opts: number[] = [30, 90, 180, 365];
                  if (res.index >= 0 && res.index < opts.length) {
                    this.setTtl(opts[res.index]);
                  }
                }).catch(() => {});
              }
            })
          }
          .width('100%')
          .backgroundColor($r('app.color.pc_header'))
          .borderRadius(10)
          .margin({ top: 8, left: 12, right: 12 })

          // 默认自动删除消息 (点击弹菜单, 与账号自动删除行交互一致)
          // E-06: 档位与 DataStoragePanel 对齐 (3 天/1 周/1 个月/永久, 0=永久; 值均 86400 整数倍)
          Column() {
            PCRow({
              icon: SYM_HOURGLASS,
              label: this.rs('auto_delete_messages', '自动删除消息'),
              value: this.autoDeleteLabel(),
              chevron: true,
              onRowClick: () => {
                // 鸿蒙 API: showActionMenu 外点取消会 reject, .catch 兜底防 unhandled rejection (R52 P2)
                this.getUIContext().getPromptAction().showActionMenu({
                  title: this.rs('auto_delete_messages', '自动删除消息'),
                  buttons: [
                    { text: this.rs('duration_3d', '3 天'), color: $r('app.color.pc_text') },
                    { text: this.rs('infoact_autodel_1w', '1 周'), color: $r('app.color.pc_text') },
                    { text: this.rs('infoact_autodel_1m', '1 个月'), color: $r('app.color.pc_text') },
                    { text: this.rs('forever', '永久'), color: $r('app.color.pc_text') },
                  ],
                }).then((res: promptAction.ActionMenuSuccessResponse) => {
                  const opts: number[] = [259200, 604800, 2592000, 0];
                  if (res.index >= 0 && res.index < opts.length) {
                    this.setAutoDelete(opts[res.index]);
                  }
                }).catch(() => {});
              }
            })
          }
          .width('100%')
          .backgroundColor($r('app.color.pc_header'))
          .borderRadius(10)
          .margin({ top: 8, left: 12, right: 12 })

          // 删除账号入口 (tdesktop 隐私设置页底部 "Delete my account" 语义, R48 A26/26-01;
          // 红字行样式与 SettingsPanel 退出区一致, 点击进入强二次确认面板)
          Column() {
            Text(this.rs('delete_account', '删除账号'))
              .fontSize(14)
              .fontColor($r('app.color.pc_red'))
              .width('100%')
              .height(48)
              .padding({ left: 20 })
              .onClick(() => { this.currentPage = 'deleteAccount'; })
          }
          .width('100%')
          .backgroundColor($r('app.color.pc_header'))
          .borderRadius(10)
          .margin({ top: 8, left: 12, right: 12 })
        }
      }

      // 子面板覆盖层 (PCOverlay 统一遮罩, 修复原内联渲染无遮罩的布局缺陷)
      if (this.currentPage === 'password') {
        PCOverlay({
          onClose: () => { this.currentPage = ''; }
        }) {
          SetPasswordPanel({
            onClose: () => {
              this.currentPage = '';
              this.refreshPasswordState(); // 面板内可能改密/关密, 返回后同步入口状态标签
            }
          })
        }
      } else if (this.currentPage === 'blocked') {
        PCOverlay({
          onClose: () => { this.currentPage = ''; }
        }) {
          BlockedUsersPanel({
            onClose: () => { this.currentPage = ''; }
          })
        }
      } else if (this.currentPage === 'deleteAccount') {
        PCOverlay({
          onClose: () => { this.currentPage = ''; }
        }) {
          DeleteAccountPanel({
            onClose: () => { this.currentPage = ''; },
            // 删除成功收尾后: 先关本子面板, 再关整个设置抽屉 (参照 AccountSwitchPanel.onSwitched 语义,
            // 单账号场景 Index 依授权态广播回登录页, 多账号场景已 switchTo 剩余账号)
            onDeleted: () => {
              this.currentPage = '';
              this.onCloseSettings();
            }
          })
        }
      } else if (this.currentPage === 'exceptions') {
        PCOverlay({
          onClose: () => { this.currentPage = ''; }
        }) {
          PrivacyExceptionsPanel({
            setting: this.exceptionSetting,
            settingLabel: this.exceptionLabel,
            onClose: () => { this.currentPage = ''; },
            // 保存成功后重拉该设置规则缓存, 例外计数/后续三态保存合并用最新规则
            onSaved: () => { this.refreshRuleCache(this.exceptionSetting); }
          })
        }
      }
    }
    .width('100%')
    .height('100%')
  }
}
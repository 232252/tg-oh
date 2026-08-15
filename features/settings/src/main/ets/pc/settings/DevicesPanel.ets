import { TDLibService } from '@tgoh/core';
import { promptAction } from '@kit.ArkUI';
import { PCPageShell, PCRow } from '@tgoh/uicomponents';


interface DeviceSession {
  id: string;
  
  apiId: number;
  deviceModel: string;
  platform: string;
  systemVersion: string;
  appName: string;
  appVersion: string;
  isOfficial: boolean;
  isCurrent: boolean;
  
  isPasswordPending: boolean;
  logInDate: number;
  lastActive: number;
  ipAddress: string;
  location: string;
}


 /**
 * PC 风设备会话页 (getActiveSessions + terminateSession)
 * 显示当前账号登录的所有设备, 可终止其他设备
 */
@ComponentV2
export struct DevicesPanel {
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
  @Local sessions: DeviceSession[] = [];
  @Local loading: boolean = false;
  
  @Local loadFailed: boolean = false;
  
  @Local ttlDays: number = 0;
  @Local hoveredId: string = '';

  
   /**
   *  TTL 四档: 30/90/180/365 天——365 为契约 (1-366) 内云端可持久化的最长档 (R33-D1 决策 26-8-A);
   *  不提供「永不」: ≤0/>366 云端钳制回 180, round-trip 不成立 (R5-04), 故 UI 无"永不"按钮;
   *  与 build 内"会话过期" ActionMenu 按钮顺序一一对应) */
  private static readonly TTL_OPTIONS: number[] = [30, 90, 180, 365];

  
  private pollTimer: number = -1;
  
  private polling: boolean = false;
  
  private disappeared: boolean = false;

  aboutToAppear(): void {
    this.disappeared = false;
    this.loadSessions();
    // 短轮询: 60s 静默重拉 (对齐 tdesktop kShortPollTimeout), 静默模式不闪加载态
    this.pollTimer = setInterval(() => { this.refreshSilently(); }, 60000) as number;
  }

  aboutToDisappear(): void {
    this.disappeared = true;
    if (this.pollTimer >= 0) {
      clearInterval(this.pollTimer);
      this.pollTimer = -1;
    }
  }

  
  private refreshSilently(): void {
    if (this.polling) return; // 上一轮未结束, 跳过本轮
    this.polling = true;
    this.loadSessions(true).then(() => { this.polling = false; });
  }

  private async loadSessions(silent: boolean = false): Promise<void> {
    if (!silent) {
      if (this.disappeared) return; // 面板已销毁, 不再置位 loading / 写 @State
      this.loading = true;
      this.loadFailed = false;
    }
    try {
      const res = await TDLibService.getInstance().getActiveSessions();
      if (this.disappeared) return; // 面板已销毁, 不再写 @State
      const raw: Record<string, Object>[] = (res['sessions'] as Record<string, Object>[]) ?? [];
      // 会话 TTL: sessions 对象自带 inactive_session_ttl_days 字段 (td:9044-9045), tl 无独立 getInactiveSessionTtl
      this.ttlDays = (res['inactive_session_ttl_days'] as number) ?? 0;
      const list: DeviceSession[] = [];
      for (const s of raw) {
        list.push({
          id: String(s['id']),
          apiId: (s['api_id'] as number) ?? 0,
          deviceModel: String(s['device_model'] ?? this.rs('device_unknown', '未知设备')),
          platform: String(s['platform'] ?? ''),
          systemVersion: String(s['system_version'] ?? ''),
          appName: String(s['application_name'] ?? ''),
          appVersion: String(s['application_version'] ?? ''),
          isOfficial: (s['is_official_application'] as boolean) ?? false,
          isCurrent: (s['is_current'] as boolean) ?? false,
          isPasswordPending: (s['is_password_pending'] as boolean) ?? false,
          logInDate: (s['log_in_date'] as number) ?? 0,
          lastActive: (s['last_active_date'] as number) ?? 0,
          ipAddress: String(s['ip_address'] ?? ''),
          location: String(s['location'] ?? ''),
        });
      }
      this.sessions = list;
      this.loadFailed = false;
    } catch (e) {
      if (!silent && !this.disappeared) this.loadFailed = true;
    } finally {
      if (!silent && !this.disappeared) this.loading = false;
    }
  }

  
  private ttlLabel(): string {
    // ≤0 无云端语义 (契约 1-366), 响应侧一律钳制回 180 (R5-04): 按钳制值显示, 不显示"永不"
    if (this.ttlDays <= 0) return this.rs('device_180d', '180 天');
    if (this.ttlDays === 30) return this.rs('device_30d', '30 天');
    if (this.ttlDays === 90) return this.rs('device_90d', '90 天');
    if (this.ttlDays === 180) return this.rs('device_180d', '180 天');
    return this.ttlDays + this.rs('infoact_days_suffix', ' 天');
  }

  
   /**
   *  Y02a 收敛: setInactiveSessionTtl 封装; 乐观更新, 设置失败恢复原值) */
  private async setSessionTtl(idx: number): Promise<void> {
    const days = DevicesPanel.TTL_OPTIONS[idx];
    const prev = this.ttlDays;
    this.ttlDays = days;
    try {
      await TDLibService.getInstance().setInactiveSessionTtl(days);
    } catch (e) {
      this.ttlDays = prev;
      // 鸿蒙 API: getPromptAction().showToast — 轻提示 (无返回值, 失败静默; 用于保存失败反馈)
      this.getUIContext().getPromptAction().showToast({ message: this.rs('setting_failed', '设置失败') });
    }
  }

  
   /**
   *  "windows phone" 需先命中; 未知/空 platform 按官方 api_id 兜底: 4 Desktop/2834 macOS/
   *  2835 Ubuntu → 💻, 21724 Web → 🌐, 其余移动端官方 ID → 📱; 全部未命中默认 📱) */
  private platformIcon(s: DeviceSession): string {
    const p = s.platform.toLowerCase();
    if (p.length === 0) {
      if (s.apiId === 4 || s.apiId === 2834 || s.apiId === 2835) return '💻';
      if (s.apiId === 21724) return '🌐';
      return '📱';
    }
    // 移动端 (含穿戴/鸿蒙, "windows phone" 须先于桌面 windows 命中)
    if (p.indexOf('android') >= 0 || p.indexOf('ios') >= 0 || p.indexOf('iphone') >= 0
      || p.indexOf('ipad') >= 0 || p.indexOf('windows phone') >= 0 || p.indexOf('blackberry') >= 0
      || p.indexOf('symbian') >= 0 || p.indexOf('nokia') >= 0 || p.indexOf('harmony') >= 0
      || p.indexOf('tizen') >= 0 || p.indexOf('wear') >= 0 || p.indexOf('watch') >= 0) {
      return '📱';
    }
    // 桌面 OS
    if (p.indexOf('windows') >= 0 || p.indexOf('mac') >= 0 || p.indexOf('linux') >= 0
      || p.indexOf('ubuntu') >= 0 || p.indexOf('chrome os') >= 0 || p.indexOf('bsd') >= 0
      || p.indexOf('unix') >= 0) {
      return '💻';
    }
    // Web/浏览器
    if (p.indexOf('web') >= 0 || p.indexOf('chrome') >= 0 || p.indexOf('firefox') >= 0
      || p.indexOf('safari') >= 0 || p.indexOf('opera') >= 0 || p.indexOf('edge') >= 0) {
      return '🌐';
    }
    // 游戏机
    if (p.indexOf('xbox') >= 0 || p.indexOf('playstation') >= 0 || p.indexOf('steam') >= 0
      || p.indexOf('switch') >= 0) {
      return '🎮';
    }
    return '📱';
  }

  
  private deviceSubLine(s: DeviceSession): string {
    const parts: string[] = [];
    if (s.platform.length > 0) parts.push(s.platform);
    if (s.location.length > 0) parts.push(s.location);
    return parts.join(' · ');
  }

  private lastActiveText(sec: number): string {
    if (sec <= 0) return this.rs('device_never_active', '从未活动');
    const diff = Math.floor(Date.now() / 1000) - sec;
    if (diff < 60) return this.rs('device_active_just_now', '刚刚活跃');
    if (diff < 3600) return Math.floor(diff / 60) + this.rs('device_active_mins_suffix', ' 分钟前活跃');
    if (diff < 86400) return Math.floor(diff / 3600) + this.rs('device_active_hours_suffix', ' 小时前活跃');
    return Math.floor(diff / 86400) + this.rs('device_active_days_suffix', ' 天前活跃');
  }

  
  private dateTimeText(sec: number): string {
    if (sec <= 0) return this.rs('unknown', '未知');
    const d = new Date(sec * 1000);
    const p = (n: number): string => (n < 10 ? '0' + n : String(n));
    return d.getFullYear() + '/' + (d.getMonth() + 1) + '/' + d.getDate() + ' ' + p(d.getHours()) + ':' + p(d.getMinutes());
  }

  
  private showDetail(s: DeviceSession): void {
    const lines: string[] = [];
    const add = (label: string, val: string): void => {
      if (val.length > 0) lines.push(label + ': ' + val);
    };
    if (s.appName.length > 0) {
      add(this.rs('date_apply', '应用'), s.appName + (s.appVersion.length > 0 ? ' v' + s.appVersion : '') + (s.isOfficial ? this.rs('device_official_badge', '（官方）') : ''));
    }
    add(this.rs('device_platform', '平台'), s.platform);
    add(this.rs('device_system', '系统'), s.systemVersion);
    add(this.rs('device_ip', 'IP 地址'), s.ipAddress);
    add(this.rs('location', '位置'), s.location);
    lines.push(this.rs('device_login_time_prefix', '登录时间: ') + this.dateTimeText(s.logInDate));
    lines.push(this.rs('device_last_active_prefix', '最后活跃: ') + this.lastActiveText(s.lastActive));
    // 鸿蒙 API: UIContext.getPromptAction().showDialog — 系统确认对话框 (@kit.ArkUI promptAction
    // 实例方法 since 11, 非弃用; 返回 Promise<ShowDialogSuccessResponse>, res.index 为按钮下标,
    // 外点取消/遮罩关闭 → reject, 必须 catch — 本处仅展示信息, 无 then/catch 分支亦需吞异常)
    this.getUIContext().getPromptAction().showDialog({
      title: s.deviceModel + (s.isCurrent ? this.rs('device_current_badge', '（当前设备）') : ''),
      message: lines.join('\n'),
      buttons: [
        { text: this.rs('infoact_close', '关闭'), color: $r('app.color.pc_accent') },
      ],
    }).catch(() => { /* 忽略 */ }); 
  }

  private terminate(s: DeviceSession): void {
    if (s.isCurrent) return;
    this.getUIContext().getPromptAction().showDialog({
      title: this.rs('device_terminate', '终止会话'),
      message: this.rs('device_terminate_confirm', '确定退出「%1$s」？', s.deviceModel),
      buttons: [
        { text: this.rs('infoact_dialog_cancel', '取消'), color: $r('app.color.pc_text_secondary') },
        { text: this.rs('device_terminate_btn', '终止'), color: $r('app.color.pc_red') },
      ],
    }).then(async (res: promptAction.ShowDialogSuccessResponse) => {
      if (res.index === 1) {
        try {
          await TDLibService.getInstance().terminateSession(s.id);
          this.sessions = this.sessions.filter((x: DeviceSession) => x.id !== s.id);
          this.getUIContext().getPromptAction().showToast({ message: this.rs('device_terminated', '已终止') });
        } catch (e) {
          this.getUIContext().getPromptAction().showToast({ message: this.rs('infoact_op_failed', '操作失败') });
        }
      }
    }).catch(() => { /* 忽略 */ }); // 外点取消/遮罩关闭 → reject, 吞掉避免进 errorManager 崩溃记录
  }

  
  private terminateAllOthers(): void {
    this.getUIContext().getPromptAction().showDialog({
      title: this.rs('device_terminate_all', '终止所有其他会话'),
      message: this.rs('device_terminate_all_confirm', '将退出其他所有设备上的登录，当前设备不受影响。'),
      buttons: [
        { text: this.rs('infoact_dialog_cancel', '取消'), color: $r('app.color.pc_text_secondary') },
        { text: this.rs('device_terminate_all_btn', '全部终止'), color: $r('app.color.pc_red') },
      ],
    }).then(async (res: promptAction.ShowDialogSuccessResponse) => {
      if (res.index === 1) {
        try {
          await TDLibService.getInstance().terminateAllOtherSessions();
          this.getUIContext().getPromptAction().showToast({ message: this.rs('device_others_terminated', '已终止其他设备') });
          this.loadSessions();
        } catch (e) {
          this.getUIContext().getPromptAction().showToast({ message: this.rs('infoact_op_failed', '操作失败') });
        }
      }
    }).catch(() => { /* 忽略 */ }); // 外点取消/遮罩关闭 → reject, 吞掉避免进 errorManager 崩溃记录
  }

  build() {
    PCPageShell({
      mode: 'back',
      title: $r('app.string.settings_devices'),
      onBack: () => { this.onClose(); },
      contentContainer: 'plain'
    }) {
      if (this.loading) {
        Column() {
          Text(this.rs('loading', '加载中…')).fontSize(13).fontColor($r('app.color.pc_text_hint'))
        }
        .width('100%')
        .layoutWeight(1)
        .justifyContent(FlexAlign.Center)
      } else if (this.loadFailed) {
        Column() {
          Text(this.rs('load_fail', '加载失败')).fontSize(13).fontColor($r('app.color.pc_text_hint'))
          Text(this.rs('click_retry', '点击重试')).fontSize(12).fontColor($r('app.color.pc_accent')).margin({ top: 8 })
            .onClick(() => { this.loadSessions(); })
        }
        .width('100%')
        .layoutWeight(1)
        .justifyContent(FlexAlign.Center)
      } else if (this.sessions.length === 0) {
        Column() {
          Text(this.rs('device_none', '无设备会话')).fontSize(13).fontColor($r('app.color.pc_text_hint'))
        }
        .width('100%')
        .layoutWeight(1)
        .justifyContent(FlexAlign.Center)
      } else {
        List() {
          ForEach(this.sessions, (s: DeviceSession) => {
            ListItem() {
              Row() {
                Text(this.platformIcon(s))
                  .fontSize(22)
                  .margin({ right: 12 })
                Column() {
                  Row() {
                    Text(s.deviceModel)
                      .fontSize(14)
                      .fontColor($r('app.color.pc_text'))
                      .fontWeight(FontWeight.Medium)
                    if (s.isCurrent) {
                      Text(this.rs('device_current', '当前设备'))
                        .fontSize(10)
                        .fontColor(Color.White)
                        .backgroundColor($r('app.color.pc_accent'))
                        .borderRadius(8)
                        .padding({ left: 6, right: 6, top: 1, bottom: 1 })
                        .margin({ left: 6 })
                    }
                    if (s.isPasswordPending) {
                      Text(this.rs('device_unconfirmed', '未确认登录'))
                        .fontSize(10)
                        .fontColor(Color.White)
                        .backgroundColor($r('app.color.pc_red'))
                        .borderRadius(8)
                        .padding({ left: 6, right: 6, top: 1, bottom: 1 })
                        .margin({ left: 6 })
                    }
                  }
                  Text(this.deviceSubLine(s))
                    .fontSize(12)
                    .fontColor($r('app.color.pc_text_secondary'))
                    .margin({ top: 2 })
                  Text(this.lastActiveText(s.lastActive))
                    .fontSize(11)
                    .fontColor($r('app.color.pc_text_hint'))
                    .margin({ top: 2 })
                }
                .alignItems(HorizontalAlign.Start)
                .layoutWeight(1)

                if (!s.isCurrent) {
                  Text(this.rs('device_terminate_btn', '终止'))
                    .fontSize(12)
                    .fontColor($r('app.color.pc_red'))
                    .padding({ left: 12, right: 12, top: 6, bottom: 6 })
                    .borderRadius(12)
                    .backgroundColor($r('app.color.pc_hover'))
                    // TapGesture 消费点击不冒泡到行 onClick (原: 点终止同时触发行详情弹窗)
                    .gesture(TapGesture().onAction(() => { this.terminate(s); }))
                }
              }
              .width('100%')
              .padding({ left: 16, right: 16, top: 10, bottom: 10 })
              .backgroundColor(this.hoveredId === s.id ? $r('app.color.pc_hover') : $r('app.color.pc_header'))
              .onHover((h: boolean) => { this.hoveredId = h ? s.id : ''; })
              .onClick(() => { this.showDetail(s); })
              .animation({ duration: 120, curve: Curve.EaseOut })
            }
          }, (s: DeviceSession) => s.id)
        }
        .width('100%')
        .layoutWeight(1)
        .divider({ strokeWidth: 0.5, color: $r('app.color.pc_divider') })
      }

      // 会话过期 (自动终止不活跃会话: 30 天/90 天/180 天/365 天 → setInactiveSessionTtl 同步云端;
      // 云端无法持久化"永不"(≤0 钳制回 180, R33-D1 决策 26-8-A), 故不提供该档;
      // tdesktop 对齐: 列表非空时显示; 当前值取自 getActiveSessions 的 inactive_session_ttl_days)
      if (!this.loading && this.sessions.length > 0) {
        Column() {
          PCRow({
            label: this.rs('device_session_expiry', '会话过期'),
            desc: this.rs('device_inactive_expiry', '不活跃会话将在该时长后自动终止'),
            value: this.ttlLabel(),
            chevron: true,
            onRowClick: () => {
              // 鸿蒙 API: getPromptAction().showActionMenu — 操作菜单弹窗 (buttons 元组最多 6 项,
              // res.index 为选中下标, 外点取消 → reject 须 catch — R33 FIX-W5 核验实例方法 since 11 非弃用)
              this.getUIContext().getPromptAction().showActionMenu({
                title: this.rs('device_session_expiry', '会话过期'),
                buttons: [
                  { text: this.rs('device_30d', '30 天'), color: $r('app.color.pc_text') },
                  { text: this.rs('device_90d', '90 天'), color: $r('app.color.pc_text') },
                  { text: this.rs('device_180d', '180 天'), color: $r('app.color.pc_text') },
                  { text: this.rs('device_365d', '365 天'), color: $r('app.color.pc_text') },
                ],
              }).then((res: promptAction.ActionMenuSuccessResponse) => {
                if (res.index >= 0 && res.index <= 3) {
                  this.setSessionTtl(res.index);
                }
              }).catch(() => { /* 忽略 */ }); // 外点取消 → reject, 吞掉避免进 errorManager 崩溃记录
            }
          })
        }
        .width('100%')
        .backgroundColor($r('app.color.pc_header'))
        .borderRadius(10)
        .margin({ top: 12 })
      }

      // 终止所有其他会话 (tdesktop 设备页底部按钮)
      if (!this.loading && this.sessions.length > 1) {
        Button(this.rs('device_terminate_all', '终止所有其他会话'))
          .width('calc(100% - 32vp)')
          .height(40)
          .fontSize(14)
          .fontColor($r('app.color.pc_red'))
          .backgroundColor($r('app.color.pc_hover'))
          .margin({ top: 12, bottom: 16 })
          .onClick(() => { this.terminateAllOthers(); })
      }
    }
  }
}
import { TDLibService, TDProxyConfig, TDLibProxyItem } from '@tgoh/core';
import { AppConfig } from '@tgoh/core';
import { NotificationCenter, TGEvent } from '@tgoh/core';
import { SYM_LINK } from '@tgoh/uicomponents';
import { isMtprotoSecretValid } from './ProxyEditForm';


 /**
 * 代理快速编辑器: 内联代理开关 + 配置表单 + applyProxy (原 SettingsPanel 代理区整体迁入)。
 * 43-11: 类型不再硬编码 SOCKS5, 提供 SOCKS5/HTTP/MTProto 三档 (与 ProxyEditForm 同域一致),
 * 表单按类型显示 用户名/密码 (SOCKS5/HTTP) 或 Secret (MTProto)。
 * 状态自持 (proxyEnabled/proxyType/proxyHost/proxyPort/proxyBusy/showProxyDetail), 启动时从
 * AppConfig 回读; TDLib 实际代理由 setProxy 应用, 与 ProxySettingsPanel 状态收敛。
 */
@ComponentV2
export struct ProxyQuickEditor {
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
  @Local proxyEnabled: boolean = false;
  @Local proxyType: string = 'SOCKS5';
  @Local proxyHost: string = '';
  @Local proxyPort: string = '1080';
  @Local proxyUsername: string = '';
  @Local proxyPassword: string = '';
  @Local proxySecret: string = '';
  @Local proxyBusy: boolean = false;
  @Local showProxyDetail: boolean = false;
  
  @Local proxyAutoHint: boolean = false;
  
  private static readonly STORE_KEY: string = 'proxy_list_v2';

  aboutToAppear(): void {
    // 代理区初始化读取已有配置 (此前每次打开空白, 与 ProxySettingsPanel 状态不互通)
    const cfg = AppConfig.getInstance();
    this.proxyEnabled = cfg.proxyEnabled;
    this.proxyType = cfg.proxyType || 'SOCKS5';
    this.proxyHost = cfg.proxyHost;
    this.proxyPort = cfg.proxyPort > 0 ? String(cfg.proxyPort) : '1080';
    this.proxyUsername = cfg.proxyUsername;
    this.proxyPassword = cfg.proxyPassword;
    this.proxySecret = cfg.proxySecret;
    this.showProxyDetail = cfg.proxyEnabled;
    // auto 模式 (代理面板自动切换中): 开关呈现开启并提示, 实际代理由 ProxySettingsPanel 定时器轮换
    if (cfg.getPreference('proxy_mode', 'disabled') === 'auto') {
      this.proxyEnabled = true;
      this.proxyAutoHint = true;
    }
  }

  
   /**
   *  @param prevEnabled 操作前开关状态 (调用方快照: Toggle 关闭路径传 true, 保存按钮传当前值) */
  private async applyProxy(prevEnabled: boolean): Promise<void> {
    // 防重入: setProxy 进行中忽略再次触发 (Toggle/保存按钮连点)
    if (this.proxyBusy) return;
    if (this.proxyEnabled) {
      // 仅开启时校验 host/端口: 关闭路径必须放行, 否则无效配置将永远无法关闭
      const port = Number(this.proxyPort);
      if (this.proxyHost.trim().length === 0 || !Number.isInteger(port) || port < 1 || port > 65535) {
        this.getUIContext().getPromptAction().showToast({ message: this.rs('proxy_invalid_addr', '请输入有效的代理地址和端口') });
        return;
      }
      // MTProto 必需合法 secret (isMtprotoSecretValid 与 ProxyEditForm 共用, 43-9 校验语义)
      if (this.proxyType === 'MTProto' && !isMtprotoSecretValid(this.proxySecret)) {
        this.getUIContext().getPromptAction().showToast({ message: this.rs('proxy_invalid_secret', '请输入有效的 MTProto Secret') });
        return;
      }
    }
    // 操作前状态快照由调用方传入 (RB-4 回归修复: 原取反快照仅 Toggle 路径成立 —
    // 保存按钮路径未翻转 proxyEnabled, 失败回滚会把"开启"误回滚为"关闭")
    this.proxyBusy = true;
    // 操作前提示快照 (RB-4): Toggle 路径已在 onChange 清除提示, 快照为 false;
    // 保存按钮路径 (auto 模式) 提示可能为 true — 失败时恢复回操作前显示状态。
    // 声明在 try 外: catch 需访问 (ArkTS 块级作用域, try 内 const 不可见)
    const prevAutoHint: boolean = this.proxyAutoHint;
    try {
      // 两段式通知防在途 tick 竞态: 先停面板自动切换定时器再执行 setProxy, 否则
      // setProxy 进行期间 auto 定时器 tick 可能再次换代理覆盖本次手动结果 (0 相只停表)
      NotificationCenter.getInstance().post(TGEvent.ProxyModeChanged, 0);
      const cfg: TDProxyConfig = {
        proxyEnabled: this.proxyEnabled,
        proxyHost: this.proxyHost,
        proxyPort: Number(this.proxyPort) || 0,
        proxyType: this.proxyType,
        proxyUsername: this.proxyUsername,
        proxyPassword: this.proxyPassword,
        proxySecret: this.proxySecret,
      };
      await TDLibService.getInstance().setProxy(cfg);
      // 回写 AppConfig: proxy_list_v2 + 活动索引/模式 + 单代理字段 (与 ProxySettingsPanel
      // 加载格式一致, 对齐 EntryAbility 深链持久化; 原仅写单代理字段, 面板列表感知不到)
      const store = AppConfig.getInstance();
      const port = Number(this.proxyPort) || 0;
      if (this.proxyEnabled) {
        // 手动保存路径接管自动切换: auto 模式下开关呈开启、填表保存不经过 Toggle
        // onChange, 提示必须在此清除 (proxy_mode 已改写为 custom, 提示不再成立)
        this.proxyAutoHint = false;
        const raw = store.getPreference(ProxyQuickEditor.STORE_KEY, '[]') as string;
        let list: TDLibProxyItem[] = [];
        try {
          const arr = JSON.parse(raw) as TDLibProxyItem[];
          list = arr ? arr : [];
        } catch (e) {
          list = [];
        }
        // 同 host:port:type 视为重复 (与面板查重一致), 已存在则激活原项
        const item: TDLibProxyItem = {
          id: this.proxyHost + ':' + String(port) + ':' + this.proxyType,
          type: this.proxyType,
          host: this.proxyHost,
          port: port,
          username: this.proxyUsername,
          password: this.proxyPassword,
          secret: this.proxySecret,
        };
        let idx = list.findIndex((p: TDLibProxyItem): boolean => p.id === item.id);
        if (idx < 0) {
          list.push(item);
          idx = list.length - 1;
        }
        store.setPreference(ProxyQuickEditor.STORE_KEY, JSON.stringify(list));
        store.setPreference('proxy_active_index', String(idx));
        store.setPreference('proxy_mode', 'custom');
      } else {
        // 关闭: 复位活动索引/模式 (列表保留, 与面板"停用代理"行为一致)
        store.setPreference('proxy_active_index', '-1');
        store.setPreference('proxy_mode', 'disabled');
      }
      store.proxyEnabled = this.proxyEnabled;
      store.proxyHost = this.proxyHost;
      store.proxyPort = port;
      // 类型/认证字段同步 (对齐 DeepLinkService.persistDeepLinkProxy 单代理字段回写, 否则快捷编辑器
      // 下次打开回读旧类型/旧认证, 与 TDLib 实际应用状态分叉)
      store.proxyType = this.proxyType;
      store.proxyUsername = this.proxyUsername;
      store.proxyPassword = this.proxyPassword;
      store.proxySecret = this.proxySecret;
      await store.save();
      // 第二段通知: 面板重载 mode/activeIndex (0 相已停表, 重载幂等; 面板未存活时无订阅者, post 无副作用)
      NotificationCenter.getInstance().post(TGEvent.ProxyModeChanged, 1);
      this.getUIContext().getPromptAction().showToast({ message: this.proxyEnabled ? this.rs('proxy_enabled', '代理已启用') : this.rs('proxy_disabled', '代理已关闭') });
    } catch (e) {
      // 回滚到操作前状态 (AppConfig 未回写, 下次打开面板仍显示原配置);
      // 自动切换提示同步回滚: 操作前显示"自动切换中"则失败后保留提示, 反之不显示
      this.proxyEnabled = prevEnabled;
      this.showProxyDetail = prevEnabled;
      this.proxyAutoHint = prevAutoHint;
      // 失败路径补发 1 相 (与成功路径的差异): 0 相已停掉面板自动切换定时器, 若失败后不再
      // 通知, 存活面板 mode 仍为 'auto' 但定时器已停转, UI 与真实状态脱节。补发 1 相停表
      // (幂等) 并触发面板重载: setProxy 失败时 TDLib 代理未变、AppConfig 未回写, 重载读回
      // 的是原配置, 与真实状态一致 (成功路径是回写持久化后重载, 展示新配置; 失败路径是
      // 回滚后重载, 展示原配置)。面板未存活时无订阅者, post 无副作用, 与成功路径一致
      NotificationCenter.getInstance().post(TGEvent.ProxyModeChanged, 1);
      this.getUIContext().getPromptAction().showToast({ message: this.rs('proxy_set_failed', '代理设置失败') });
    } finally {
      this.proxyBusy = false;
    }
  }

  build() {
    Column() {
      // ===== 代理区 =====
      // 标题样式与 SettingsPanel.SectionHeader 一致 (分组小标题)
      Text(this.rs('proxy_label', '代理'))
        .fontSize(12)
        .fontColor($r('app.color.pc_accent'))
        .fontWeight(FontWeight.Medium)
        .width('100%')
        .padding({ left: 20, top: 16, bottom: 6 })

      Row() {
        // 已替换 SYM_LINK (代理; globe 无等价物, link 近似)
        SymbolGlyph(SYM_LINK)
          .fontSize(18)
          .width(28)
          .fontColor([$r('app.color.pc_text_secondary')])
        Text(this.proxyType + this.rs('proxy_label_2', ' 代理'))
          .fontSize(14)
          .fontColor($r('app.color.pc_text'))
          .layoutWeight(1)
        Toggle({ type: ToggleType.Switch, isOn: this.proxyEnabled })
          .enabled(!this.proxyBusy)
          .onChange((on: boolean) => {
            this.proxyEnabled = on;
            // 手动接管代理控制权: 清除自动切换提示 (本次操作会把 proxy_mode 改写为 custom/disabled)
            this.proxyAutoHint = false;
            if (on) {
              // 开启 → 展开表单等待填写保存
              this.showProxyDetail = true;
            } else {
              // 关闭 → 立即应用禁用 (保存按钮随详情区一起卸载,
              // 若等保存按钮则 TDLib 实际代理永远保持启用)
              this.showProxyDetail = false;
              this.applyProxy(true);   // 操作前为开启状态
            }
          })
      }
      .width('100%')
      .height(48)
      .padding({ left: 20, right: 20 })

      // auto 模式提示: 开关置开但实际由面板定时器轮换, 明示用户到「代理设置」面板管理
      if (this.proxyAutoHint) {
        Text(this.rs('proxy_auto_active', '自动切换中 · 请在「代理设置」面板调整'))
          .fontSize(11)
          .fontColor($r('app.color.pc_text_hint'))
          .width('100%')
          .padding({ left: 20, right: 20, bottom: 6 })
      }

      if (this.showProxyDetail) {
        Column() {
          // 类型 chips (样式同 ProxyEditForm; 切换时清空不适用字段, 防旧值随类型串带)
          Row() {
            Text('SOCKS5')
              .fontSize(13)
              .fontColor(this.proxyType === 'SOCKS5' ? Color.White : $r('app.color.pc_text_secondary'))
              .backgroundColor(this.proxyType === 'SOCKS5' ? $r('app.color.pc_accent') : $r('app.color.pc_input_bg'))
              .padding({ left: 16, right: 16, top: 7, bottom: 7 })
              .borderRadius(12)
              .onClick(() => {
                this.proxyType = 'SOCKS5';
                this.proxySecret = '';
              })
            Text('HTTP')
              .fontSize(13)
              .fontColor(this.proxyType === 'HTTP' ? Color.White : $r('app.color.pc_text_secondary'))
              .backgroundColor(this.proxyType === 'HTTP' ? $r('app.color.pc_accent') : $r('app.color.pc_input_bg'))
              .padding({ left: 16, right: 16, top: 7, bottom: 7 })
              .borderRadius(12)
              .margin({ left: 8 })
              .onClick(() => {
                this.proxyType = 'HTTP';
                this.proxySecret = '';
              })
            Text('MTProto')
              .fontSize(13)
              .fontColor(this.proxyType === 'MTProto' ? Color.White : $r('app.color.pc_text_secondary'))
              .backgroundColor(this.proxyType === 'MTProto' ? $r('app.color.pc_accent') : $r('app.color.pc_input_bg'))
              .padding({ left: 16, right: 16, top: 7, bottom: 7 })
              .borderRadius(12)
              .margin({ left: 8 })
              .onClick(() => {
                this.proxyType = 'MTProto';
                this.proxyUsername = '';
                this.proxyPassword = '';
              })
          }
          .width('100%')
          .margin({ bottom: 10 })

          TextInput({ placeholder: this.rs('proxy_server', '服务器地址'), text: this.proxyHost })
            .height(40)
            .fontSize(14)
            .margin({ bottom: 6 })
            .onChange((v: string) => { this.proxyHost = v; })
          TextInput({ placeholder: this.rs('proxy_port', '端口'), text: this.proxyPort })
            .height(40)
            .fontSize(14)
            .type(InputType.Number)
            // 43-11 在端口后追加用户名/密码行后, 端口残留"末行"间距 10 → 与表单内连续输入框间距 (6) 统一
            .margin({ bottom: 6 })
            .onChange((v: string) => { this.proxyPort = v; })
          // SOCKS5/HTTP 均支持用户名密码认证; MTProto 无 (secret 代替)
          if (this.proxyType === 'SOCKS5' || this.proxyType === 'HTTP') {
            TextInput({ placeholder: this.rs('proxy_username_opt', '用户名 (可选)'), text: this.proxyUsername })
              .height(40)
              .fontSize(14)
              .margin({ bottom: 6 })
              .onChange((v: string) => { this.proxyUsername = v; })
            TextInput({ placeholder: this.rs('proxy_password_opt', '密码 (可选)'), text: this.proxyPassword })
              .height(40)
              .fontSize(14)
              .type(InputType.Password)
              .margin({ bottom: 10 })
              .onChange((v: string) => { this.proxyPassword = v; })
          }
          if (this.proxyType === 'MTProto') {
            // 43-9: Base64Url 字符集过滤 (同 ProxyEditForm), 非法字符直接拒收
            TextInput({ placeholder: 'Secret (Base64Url)', text: this.proxySecret })
              .height(40)
              .fontSize(14)
              .margin({ bottom: 6 })
              .onChange((v: string) => {
                this.proxySecret = v.replace(/[^A-Za-z0-9_-]/g, '');
              })
            Text(this.rs('proxy_secret_hint', '16 字节, 或 dd/ee 开头 17 字节 (dd=TCP, ee=TCP+随机化)'))
              .fontSize(10)
              .fontColor($r('app.color.pc_text_hint'))
              .width('100%')
              .margin({ bottom: 10 })
          }
          Button(this.rs('contact_save', '保存'))
            .width('100%')
            .height(38)
            .fontSize(14)
            .backgroundColor($r('app.color.pc_accent'))
            .enabled(!this.proxyBusy)
            .onClick(() => { this.applyProxy(this.proxyEnabled); })
        }
        .width('100%')
        .padding({ left: 20, right: 20, bottom: 14 })
        .alignItems(HorizontalAlign.Start)
      }

      Divider().color($r('app.color.pc_divider')).margin({ top: 8 })
    }
    .width('100%')
  }
}
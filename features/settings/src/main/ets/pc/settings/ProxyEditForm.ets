import { connection } from '@kit.NetworkKit';


 /**
 * MTProto secret 校验 (43-9, 对照 tdesktop mtproto_proxy_data.cpp MtprotoPasswordStatus):
 * Base64Url 解码后须为 16 字节 (无前缀旧格式), 或 17 字节且首字节 0xdd (TCP) / 0xee (TCP+randomize)。
 * 面板 saveForm 保存前调用, 非法 secret 阻断保存 (错误 secret 只会在连接时失败, 且不可诊断)。
 */
export function isMtprotoSecretValid(secret: string): boolean {
  const s = secret.trim();
  if (s.length < 20 || s.length > 64) return false;  // 编码长度界 (PC 同)
  const bytes = base64UrlDecode(s);
  if (bytes === null) return false;
  if (bytes.length === 16) return true;
  return bytes.length === 17 && (bytes[0] === 0xdd || bytes[0] === 0xee);
}


function base64UrlDecode(s: string): number[] | null {
  const ALPHABET = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_';
  const bytes: number[] = [];
  let buffer = 0;
  let bits = 0;
  for (let i = 0; i < s.length; i++) {
    const idx = ALPHABET.indexOf(s.charAt(i));
    if (idx < 0) return null;
    buffer = (buffer << 6) | idx;
    bits += 6;
    if (bits >= 8) {
      bits -= 8;
      bytes.push((buffer >> bits) & 0xFF);
    }
  }
  return bytes;
}


 /**
 * 代理添加/编辑表单 (从 ProxySettingsPanel 拆出, REFACTOR_PLAN_V1 #21)
 * - 类型 chips (SOCKS5/HTTP/MTProto, 切换时清空不适用字段) + 服务器/端口/用户名/密码/Secret 输入
 * - 读取系统代理 (connection.getDefaultHttpProxy) 填充表单 → HTTP 类型 (R8-43-2)
 * - 添加/编辑双模式 (isEditing 预填字段, 保存按钮文案切换); 表单字段状态由面板 @State 持有 (@Prop 单向同步)
 * - 43-9: Secret 输入按 Base64Url 字符集过滤 ([A-Za-z0-9_-], 同 PC Base64UrlInput), 保存校验见面板 saveForm
 */
@ComponentV2
export struct ProxyEditForm {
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
  @Param type: string = 'SOCKS5';
  @Param host: string = '';
  @Param port: string = '1080';
  @Param username: string = '';
  @Param password: string = '';
  @Param secret: string = '';
  
  @Param isEditing: boolean = false;
  
  @Param onChangeType: (t: string) => void = (t: string) => {};
  @Param onChangeHost: (v: string) => void = (v: string) => {};
  @Param onChangePort: (v: string) => void = (v: string) => {};
  @Param onChangeUsername: (v: string) => void = (v: string) => {};
  @Param onChangePassword: (v: string) => void = (v: string) => {};
  @Param onChangeSecret: (v: string) => void = (v: string) => {};
  
  @Param onCancel: () => void = () => {};
  
  @Param onAdd: () => void = () => {};

  
   /**
   *  R8-43-2: 系统代理是 HTTP 代理 (getDefaultHttpProxy 语义), 原强填 'SOCKS5' 导致
   *  TDLib 按 SOCKS5 握手必失败; 现映射 'HTTP' → proxyTypeHttp (TDLibProxy.buildProxyObject) */
  private async useSystemProxy(): Promise<void> {
    try {
      // 鸿蒙 API: connection.getDefaultHttpProxy — 读取系统默认 HTTP 代理 (@kit.NetworkKit;
      // 返回 {host, port, exclusionList}, 未配置时 host 为空串; 系统代理恒为 HTTP 代理语义,
      // 故命中后类型固定映射 'HTTP' — 原强填 'SOCKS5' 导致 TDLib 握手必失败 (R8-43-2))
      const proxy = await connection.getDefaultHttpProxy();
      if (!proxy || proxy.host.length === 0) {
        this.getUIContext().getPromptAction().showToast({ message: this.rs('proxy_system_none', '系统未配置代理') });
        return;
      }
      this.onChangeType('HTTP');
      this.onChangeHost(proxy.host);
      this.onChangePort(String(proxy.port));
      this.getUIContext().getPromptAction().showToast({ message: this.rs('proxy_system_read_prefix', '已读取系统代理: ') + proxy.host + ':' + proxy.port });
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: this.rs('proxy_system_read_failed', '读取系统代理失败') });
    }
  }

  build() {
    Column() {
      Row() {
        Text('SOCKS5')
          .fontSize(13)
          .fontColor(this.type === 'SOCKS5' ? Color.White : $r('app.color.pc_text_secondary'))
          .backgroundColor(this.type === 'SOCKS5' ? $r('app.color.pc_accent') : $r('app.color.pc_input_bg'))
          .padding({ left: 16, right: 16, top: 7, bottom: 7 })
          .borderRadius(12)
          .onClick(() => {
            this.onChangeType('SOCKS5');
            this.onChangeSecret('');
          })
        Text('HTTP')
          .fontSize(13)
          .fontColor(this.type === 'HTTP' ? Color.White : $r('app.color.pc_text_secondary'))
          .backgroundColor(this.type === 'HTTP' ? $r('app.color.pc_accent') : $r('app.color.pc_input_bg'))
          .padding({ left: 16, right: 16, top: 7, bottom: 7 })
          .borderRadius(12)
          .margin({ left: 8 })
          .onClick(() => {
            this.onChangeType('HTTP');
            this.onChangeSecret('');
          })
        Text('MTProto')
          .fontSize(13)
          .fontColor(this.type === 'MTProto' ? Color.White : $r('app.color.pc_text_secondary'))
          .backgroundColor(this.type === 'MTProto' ? $r('app.color.pc_accent') : $r('app.color.pc_input_bg'))
          .padding({ left: 16, right: 16, top: 7, bottom: 7 })
          .borderRadius(12)
          .margin({ left: 8 })
          .onClick(() => {
            this.onChangeType('MTProto');
            this.onChangeUsername('');
            this.onChangePassword('');
          })
        Blank()
        Text(this.rs('proxy_system', '系统代理'))
          .fontSize(12)
          .fontColor($r('app.color.pc_accent'))
          .onClick(() => {
            this.useSystemProxy();
          })
      }
      .width('100%')
      .margin({ bottom: 10 })

      // 类型标题: 编辑态提示正在编辑的条目 (表单字段已由面板预填)
      Text(this.isEditing ? this.rs('proxy_edit', '编辑代理') : this.rs('proxy_add', '添加代理'))
        .fontSize(12)
        .fontColor($r('app.color.pc_text_hint'))
        .width('100%')
        .margin({ bottom: 8 })

      Row() {
        TextInput({ placeholder: this.rs('proxy_server', '服务器地址'), text: this.host })
          .layoutWeight(1)
          .height(40)
          .fontSize(14)
          .onChange((v: string) => { this.onChangeHost(v); })
        TextInput({ placeholder: this.rs('proxy_port', '端口'), text: this.port })
          .width(90)
          .height(40)
          .fontSize(14)
          .type(InputType.Number)
          .margin({ left: 8 })
          .onChange((v: string) => { this.onChangePort(v); })
      }
      .width('100%')
      .margin({ bottom: 8 })

      // SOCKS5/HTTP 均支持用户名密码认证; MTProto 无 (secret 代替)
      if (this.type === 'SOCKS5' || this.type === 'HTTP') {
        TextInput({ placeholder: this.rs('proxy_username_opt', '用户名 (可选)'), text: this.username })
          .width('100%')
          .height(40)
          .fontSize(14)
          .margin({ bottom: 8 })
          .onChange((v: string) => { this.onChangeUsername(v); })
        TextInput({ placeholder: this.rs('proxy_password_opt', '密码 (可选)'), text: this.password })
          .width('100%')
          .height(40)
          .fontSize(14)
          .type(InputType.Password)
          .margin({ bottom: 8 })
          .onChange((v: string) => { this.onChangePassword(v); })
      }
      if (this.type === 'MTProto') {
        // 43-9: 占位文案修正 (原"十六进制"误导 — MTProto secret 是 Base64Url 编码),
        // onChange 过滤非法字符 (同 PC Base64UrlInput 只允许 [a-zA-Z0-9_-])
        TextInput({ placeholder: 'Secret (Base64Url)', text: this.secret })
          .width('100%')
          .height(40)
          .fontSize(14)
          .margin({ bottom: 4 })
          .onChange((v: string) => {
            this.onChangeSecret(v.replace(/[^A-Za-z0-9_-]/g, ''));
          })
        Text(this.rs('proxy_secret_hint', '16 字节, 或 dd/ee 开头 17 字节 (dd=TCP, ee=TCP+随机化)'))
          .fontSize(10)
          .fontColor($r('app.color.pc_text_hint'))
          .width('100%')
          .margin({ bottom: 8 })
      }

      Row() {
        Button(this.rs('infoact_dialog_cancel', '取消'))
          .layoutWeight(1)
          .height(38)
          .fontSize(14)
          .backgroundColor($r('app.color.pc_bg'))
          .fontColor($r('app.color.pc_text_secondary'))
          .onClick(() => {
            this.onCancel();
          })
        Button(this.isEditing ? this.rs('contact_save', '保存') : this.rs('add', '添加'))
          .layoutWeight(1)
          .height(38)
          .fontSize(14)
          .backgroundColor($r('app.color.pc_accent'))
          .margin({ left: 10 })
          .onClick(() => {
            this.onAdd();
          })
      }
      .width('100%')
    }
    .width('100%')
    .padding({ left: 16, right: 16, top: 10, bottom: 14 })
    .backgroundColor($r('app.color.pc_header'))
  }
}
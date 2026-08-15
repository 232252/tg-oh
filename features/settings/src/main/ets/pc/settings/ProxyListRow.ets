import { TDLibProxyItem } from '@tgoh/core';
import { SYM_TRASH } from '@tgoh/uicomponents';


 /**
 * 代理列表行 (从 ProxySettingsPanel 拆出, REFACTOR_PLAN_V1 #21)
 * - 类型图标 (MTProto 🛡 / HTTP 🌐 / SOCKS5 ◉) + server:port + 类型/使用中标签
 * - 编辑/删除按钮 + 启用开关 (回调上抛, 列表/activeIndex 状态由面板持有)
 */
@ComponentV2
export struct ProxyListRow {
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
  
  @Param item: TDLibProxyItem = { id: '', type: 'SOCKS5', host: '', port: 0, username: '', password: '', secret: '' };
  
  @Param active: boolean = false;
  
  @Param onToggle: (on: boolean) => void = (on: boolean) => {};
  
  @Param onEdit: () => void = () => {};
  
  @Param onDelete: () => void = () => {};

  // 图标: 🛡 MTProto / 🌐 HTTP 无 sys.symbol 等价物 (shield/globe 无效), 保留 emoji; ◉ 为状态字符保留
  private typeIcon(): string {
    if (this.item.type === 'MTProto') return '🛡';
    if (this.item.type === 'HTTP') return '🌐';
    return '◉';
  }

  private serverText(): string {
    return this.item.host + ':' + String(this.item.port);
  }

  private typeLabel(): string {
    if (this.item.type === 'MTProto') return this.rs('proxy_type_mtproto', 'MTProto 代理');
    if (this.item.type === 'HTTP') return this.rs('proxy_type_http', 'HTTP 代理');
    return this.rs('proxy_type_socks5', 'SOCKS5 代理');
  }

  build() {
    Row() {
      Text(this.typeIcon())
        .fontSize(16)
        .fontColor(this.active ? $r('app.color.pc_accent') : $r('app.color.pc_text_hint'))
        .width(32)
        .textAlign(TextAlign.Center)
      Column() {
        Text(this.serverText())
          .fontSize(14)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.pc_text'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        Text(this.typeLabel() + (this.active ? this.rs('proxy_in_use', ' · 使用中') : ''))
          .fontSize(11)
          .fontColor(this.active ? $r('app.color.pc_accent') : $r('app.color.pc_text_secondary'))
          .margin({ top: 2 })
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)
      .margin({ left: 6 })

      Row() {
        // 编辑按钮 (R8-43-7): 预填表单进入编辑态, 原无编辑入口只能删除后重加
        Text('✎')
          .fontSize(14)
          .fontColor($r('app.color.pc_text_hint'))
          .width(30)
          .height(30)
          .textAlign(TextAlign.Center)
          .onClick(() => {
            this.onEdit();
          })
          .accessibilityText(this.rs('proxy_edit', '编辑代理'))
        Row() {
          SymbolGlyph(SYM_TRASH)
            .fontSize(14)
        }
        .width(30)
        .height(30)
        .justifyContent(FlexAlign.Center)
        .onClick(() => {
          this.onDelete();
        })
        .accessibilityText(this.rs('proxy_delete', '删除代理'))
      }
      Toggle({ type: ToggleType.Switch, isOn: this.active })
        .onChange((on: boolean) => {
          this.onToggle(on);
        })
    }
    .width('100%')
    .height(52)
    .padding({ left: 16, right: 16 })
  }
}
import { AppConfig } from '@tgoh/core';
import { NotificationCenter, TGEvent } from '@tgoh/core';
import { PCPageShell } from '@tgoh/uicomponents';
import { PCRow } from '@tgoh/uicomponents';
import { PCSwitchRow } from '@tgoh/uicomponents';

/** 聊天背景选项 (数组驱动渲染, 38-entry-pc-settings.md:142) */
interface BgOptionDef {
  idx: number;
  color: Resource;
  label: string;
}


 /**
 * PC 风聊天设置页 (tdesktop settings_chat 语义)
 * - Enter 发送开关 (关: Enter 换行, Shift+Enter 发送)
 * - 消息字号 Slider (阶段五S.2: 接入 MessageBubble 正文字号)
 * - 自动下载说明行 (开关收敛到"数据与存储"设置页, 此处仅指引, History.autoDownloadMedia 消费)
 * - 草稿说明 (TDLib 自动草稿, 无开关)
 *
 * 骨架收敛: 头栏 → PCPageShell, Enter 发送 → PCSwitchRow, 说明行 → PCRow
 */
@ComponentV2
export struct ChatSettingsPanel {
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
  @Local enterSend: boolean = true;
  @Local fontSize: number = 14;
  
  @Local bgIndex: number = 0;

  aboutToAppear(): void {
    const cfg = AppConfig.getInstance();
    this.enterSend = cfg.enterToSend;
    this.fontSize = cfg.fontSize >= 12 && cfg.fontSize <= 22 ? cfg.fontSize : 14;
    this.bgIndex = cfg.chatBgIndex;
  }

  
  private changeBg(idx: number): void {
    this.bgIndex = idx;
    AppConfig.getInstance().chatBgIndex = idx;
    AppConfig.getInstance().save();
    NotificationCenter.getInstance().post(TGEvent.ChatBgChanged, idx);
  }

  
  private bgOptions(): BgOptionDef[] {
    return [
      { idx: 0, color: $r('app.color.pc_chat_bg_start'), label: this.rs('forumtopic_default', '默认') },
      { idx: 1, color: $r('app.color.pc_chat_bg_green_start'), label: this.rs('chatsettings_teal', '青绿') },
      { idx: 2, color: $r('app.color.pc_chat_bg_purple_start'), label: this.rs('chatsettings_purple', '浅紫') },
    ];
  }

  private toggleEnterSend(v: boolean): void {
    this.enterSend = v;
    AppConfig.getInstance().enterToSend = v;
    AppConfig.getInstance().save();
  }

  
  private changeFontSize(v: number): void {
    this.fontSize = v;
  }

  
  private saveFontSize(v: number): void {
    AppConfig.getInstance().fontSize = v;
    AppConfig.getInstance().save();
  }

  build() {
    PCPageShell({
      mode: 'back',
      title: $r('app.string.settings_chat'),
      onBack: () => { this.onClose(); },
      contentTopPadding: 8,
      scrollBar: BarState.Off
    }) {
      Column() {
        // Enter 发送开关
        PCSwitchRow({
          label: this.rs('chatsettings_enter_send', 'Enter 发送'),
          desc: this.enterSend ? this.rs('chatsettings_enter_send_desc', 'Enter 发送消息，Shift+Enter 换行') : this.rs('chatsettings_enter_newline_desc', 'Enter 换行，Shift+Enter 发送'),
          isOn: this.enterSend,
          onChange: (v: boolean) => { this.toggleEnterSend(v); }
        })
        Divider().color($r('app.color.pc_divider'))

        // 消息字号 (阶段五S.2)
        Column() {
          Row() {
            Text(this.rs('chatsettings_font_size', '消息字号'))
              .fontSize(14)
              .fontColor($r('app.color.pc_text'))
              .layoutWeight(1)
            Text(String(this.fontSize))
              .fontSize(13)
              .fontColor($r('app.color.pc_accent'))
          }
          .width('100%')

          Slider({
            value: this.fontSize,
            min: 12,
            max: 22,
            step: 1,
            style: SliderStyle.InSet,
          })
            .blockColor(Color.White)
            .trackColor($r('app.color.pc_divider'))
            .selectedColor($r('app.color.pc_accent'))
            .margin({ top: 8 })
            .onChange((v: number, mode: SliderChangeMode) => {
              this.changeFontSize(Math.round(v));
              // 拖动(Moving)仅更新预览; 松手(End)/点击(Click)才持久化
              if (mode !== SliderChangeMode.Moving) {
                this.saveFontSize(Math.round(v));
              }
            })
        }
        .width('100%')
        .padding({ left: 20, right: 20, top: 10, bottom: 12 })

        Divider().color($r('app.color.pc_divider'))

        // 聊天背景风格选择 (3 种渐变; 数组驱动替代三份复制粘贴块, 38-entry-pc-settings.md:142)
        Text(this.rs('chatsettings_chat_bg', '聊天背景'))
          .fontSize(12)
          .fontColor($r('app.color.pc_text_secondary'))
          .width('100%')
          .padding({ left: 20, top: 8, bottom: 2 })
        Row({ space: 10 }) {
          // 0: 默认蓝灰 / 1: 深绿 / 2: 浅紫
          ForEach(this.bgOptions(), (opt: BgOptionDef) => {
            Column() {
              Column()
                .width(36)
                .height(36)
                .borderRadius(18)
                .backgroundColor(opt.color)
                .border({ width: this.bgIndex === opt.idx ? 3 : 1, color: this.bgIndex === opt.idx ? $r('app.color.pc_accent') : $r('app.color.pc_divider') })
              Text(opt.label).fontSize(10).fontColor($r('app.color.pc_text_hint')).margin({ top: 4 })
            }
            .onClick(() => { this.changeBg(opt.idx); })
          }, (opt: BgOptionDef) => String(opt.idx))
        }
        .width('100%')
        .padding({ left: 20, right: 20, top: 4, bottom: 10 })

        Divider().color($r('app.color.pc_divider'))

        // 自动下载 (开关收敛到"数据与存储"设置页, 此处仅指引)
        PCRow({
          label: this.rs('chatsettings_auto_download', '自动下载媒体'),
          desc: this.rs('chatsettings_auto_download_desc', '在「设置 → 数据与存储」中管理，支持按会话类型与媒体类型分别配置'),
          chevron: true,
          onRowClick: () => {
            // 鸿蒙 API: getPromptAction().showToast — 轻提示 (非模态, 无需 await; 同仓惯例标注)
            this.getUIContext().getPromptAction().showToast({ message: this.rs('chatsettings_auto_download_go', '请在「设置 → 数据与存储」中配置自动下载') });
          }
        })

        Divider().color($r('app.color.pc_divider'))

        // 草稿说明 (TDLib 自动草稿, 无开关)
        PCRow({
          label: this.rs('chatsettings_drafts', '草稿'),
          desc: this.rs('chatsettings_drafts_desc', '输入内容自动保存草稿，切换会话后恢复'),
          clickable: false
        })
      }
      .width('100%')
      .backgroundColor($r('app.color.pc_header'))
      .borderRadius(10)
      .margin({ left: 12, right: 12 })
    }
  }
}
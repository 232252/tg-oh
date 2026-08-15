import { CrashRecorder, LastCrashInfo } from '@tgoh/core';
import { PCPageShell } from '@tgoh/uicomponents';
import { pasteboard } from '@kit.BasicServicesKit';
import { promptAction } from '@kit.ArkUI';


 /**
 * 上次崩溃面板 (FIX-47b, PC LastCrashedWindow 简化版)
 * - tdesktop 崩溃后弹 LastCrashedWindow (Send/Skip/保存 report) → 鸿蒙简化为设置页入口:
 *   展示崩溃类型/时间/详情, 支持复制 (粘贴板) 与清除 (记录清零后设置行隐藏)
 * - 数据源: commons/core CrashRecorder (errorManager/hiAppEvent/appRecovery 采集链路)
 * - 骨架: PCPageShell (mode:'back'), 与 AboutPanel/AdvancedPanel 同范式
 */
const TYPE_LABEL: Record<string, string> = {
  'js_error': 'JS 异常',
  'app_crash': '应用崩溃',
  'app_freeze': '应用卡死',
  'app_hicoillie': '应用无响应',
  'app_killed': '被系统杀死',
  'unknown': '未知',
};

@ComponentV2
export struct LastCrashedPanel {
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
  
  @Local crashTs: number = 0;
  @Local crashType: string = '';
  @Local crashMessage: string = '';
  @Local crashDetail: string = '';

  aboutToAppear(): void {
    const info: LastCrashInfo | undefined = CrashRecorder.getInstance().getLastCrash();
    if (info !== undefined) {
      this.crashTs = info.ts;
      this.crashType = info.type;
      this.crashMessage = info.message;
      this.crashDetail = info.detail;
    }
  }

  
  private fmtTime(ts: number): string {
    const d = new Date(ts);
    const pad = (n: number): string => (n < 10 ? '0' + n : String(n));
    return d.getFullYear() + '-' + pad(d.getMonth() + 1) + '-' + pad(d.getDate())
      + ' ' + pad(d.getHours()) + ':' + pad(d.getMinutes());
  }

  private typeLabel(type: string): string {
    return this.rs('crash_type_' + type, TYPE_LABEL[type] ?? '未知');
  }

  
  private copyInfo(): void {
    if (this.crashTs === 0) return;
    const text = this.rs('crash_report_title', 'Telegram OH 崩溃报告\n')
      + this.rs('crash_time_prefix', '时间: ') + this.fmtTime(this.crashTs) + '\n'
      + this.rs('crash_type_prefix', '类型: ') + this.typeLabel(this.crashType) + '\n'
      + this.crashMessage + '\n'
      + this.crashDetail;
    try {
      // 鸿蒙 API: pasteboard.createData + getSystemPasteboard().setData — 写剪贴板无权限限制, 失败 catch 静默 (同 ChatInviteLinksPanel.copyLink)
      const data = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, text);
      pasteboard.getSystemPasteboard().setData(data).then(() => {
        this.getUIContext().getPromptAction().showToast({ message: this.rs('crash_copied', '已复制到剪贴板') });
      }).catch(() => {});
    } catch (e) {
      // 剪贴板不可用时静默
    }
  }

  
  private clearCrash(): void {
    this.getUIContext().getPromptAction().showDialog({
      title: this.rs('crash_clear', '清除崩溃记录'),
      message: this.rs('crash_clear_confirm', '清除后设置页将不再显示上次崩溃信息。确定清除？'),
      buttons: [
        { text: this.rs('infoact_dialog_cancel', '取消'), color: $r('app.color.pc_text_secondary') },
        { text: this.rs('clear_btn', '清除'), color: $r('app.color.pc_red') },
      ],
    }).then((res: promptAction.ShowDialogSuccessResponse) => {
      if (res.index === 1) {
        CrashRecorder.getInstance().clearLastCrash();
        this.onClose();
      }
    }).catch(() => {});
  }

  build() {
    PCPageShell({
      mode: 'back',
      title: this.rs('last_crash', '上次崩溃'),
      onBack: () => { this.onClose(); },
      // 原根背景 pc_header (白) → contentBg 铺满内容视口 (同 AboutPanel)
      contentBg: $r('app.color.pc_header')
    }) {
      Column() {
        if (this.crashTs === 0) {
          // 记录不存在 (理论上不进入: 设置行仅在存在记录时可见; 兜底空态)
          Text(this.rs('crash_none', '暂无崩溃记录'))
            .fontSize(13)
            .fontColor($r('app.color.pc_text_hint'))
            .margin({ top: 48 })
        } else {
          // 类型 + 时间
          Row() {
            Text(this.typeLabel(this.crashType))
              .fontSize(15)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('app.color.pc_text'))
            Blank()
            Text(this.fmtTime(this.crashTs))
              .fontSize(12)
              .fontColor($r('app.color.pc_text_secondary'))
          }
          .width('100%')
          .padding({ left: 20, right: 20, top: 20, bottom: 8 })

          // 消息摘要
          Text(this.crashMessage)
            .fontSize(13)
            .fontColor($r('app.color.pc_text'))
            .width('100%')
            .padding({ left: 20, right: 20, bottom: 8 })
            .textSelectable(TextSelectableMode.SELECTABLE_FOCUSABLE)

          // 详情 (堆栈, 可滚动; 长文本不撑爆面板)
          Scroll() {
            Text(this.crashDetail)
              .fontSize(11)
              .fontColor($r('app.color.pc_text_hint'))
              .width('100%')
              .textSelectable(TextSelectableMode.SELECTABLE_FOCUSABLE)
          }
          .width('100%')
          .height(160)
          .padding({ left: 12, right: 12, bottom: 8 })
          .scrollBar(BarState.Auto)
          .backgroundColor($r('app.color.pc_bg'))
          .borderRadius(8)
          .margin({ left: 20, right: 20 })

          // 操作区
          Row() {
            Text(this.rs('crash_copy', '复制信息'))
              .fontSize(13)
              .fontColor($r('app.color.pc_accent'))
              .padding({ left: 16, right: 16, top: 8, bottom: 8 })
              .backgroundColor($r('app.color.pc_hover'))
              .borderRadius(6)
              .onClick(() => { this.copyInfo(); })
            Blank()
            Text(this.rs('crash_clear_btn', '清除记录'))
              .fontSize(13)
              .fontColor($r('app.color.pc_red'))
              .padding({ left: 16, right: 16, top: 8, bottom: 8 })
              .backgroundColor($r('app.color.pc_hover'))
              .borderRadius(6)
              .onClick(() => { this.clearCrash(); })
          }
          .width('100%')
          .padding({ left: 20, right: 20, top: 12, bottom: 24 })

          // 说明 (上报通道现状: 复制后自行粘贴, 无内置 crash.php 通道)
          Text(this.rs('crash_note', 'Telegram Desktop 崩溃后可一键上报, 鸿蒙版暂无内置上报通道, 可复制信息后自行反馈。'))
            .fontSize(11)
            .fontColor($r('app.color.pc_text_hint'))
            .width('100%')
            .padding({ left: 20, right: 20 })
        }
      }
      .width('100%')
    }
  }
}
import { TDLibService, rs } from '@tgoh/core';
import { TGDialog } from '@tgoh/core';
import { Dialogs } from '@tgoh/core';
import { PCAvatar } from '../common/PCAvatar';
import { SYM_EDIT, SYM_PAPERCLIP } from '../common/PCSymbols';
import { PCDialogPickList } from '../common/PCDialogPickList';
import { copyAndSendFile } from '@tgoh/core';
import { common } from '@kit.AbilityKit';

/**
 * ============================================================================
 * SharePickPanel — 系统分享接收的目标会话选择器 (9F 鸿蒙差异化: 双向系统分享)
 * ----------------------------------------------------------------------------
 * 当外部应用 (浏览器/相册/备忘录等) 通过 ohos.want.action.sendData 分享内容到 TGOH,
 * EntryAbility 解析 Want 后广播 TGEvent.ShareReceived (text 或 file uri),
 * MainWindow 订阅后打开本面板让用户选择目标会话。
 *
 * 支持:
 * - 纯文本分享: 选中会话 → sendMessage(chatId, text)
 * - 文件分享 (image/video/file): 选中会话 → 复制沙箱 → sendDocument/sendPhoto
 *
 * 布局: 复用 ForwardPanel 的会话选择模式 (搜索 + LazyForEach + 头像列表),
 * 标题改为"分享到...", 底部提示分享内容预览。
 * ============================================================================
 */
@ComponentV2
export struct SharePickPanel {

  @Param onClose: () => void = () => {};
  /** 分享内容: 纯文本 或 file uri (由 EntryAbility 从 Want 解析) */
  @Param shareContent: string = '';
  /** true=文本分享; false=文件 uri 分享 */
  @Param isText: boolean = true;
  @Local dialogs: TGDialog[] = [];
  @Local sending: boolean = false;

  /** 会话列表变更回调 (订阅 Dialogs.onChanged, 列表加载完成/新会话到达时刷新;
   *  过滤由 PCDialogPickList 内部 @Monitor dialogs 保持) */
  private onChangeCb: (dialogs: TGDialog[]) => void = (dialogs: TGDialog[]) => {
    // 引用去重: Dialogs.sort 每次返回新 slice, 同引用跳过, 防列表每 250ms 全量重建滚动跳变
    if (dialogs === this.dialogs) return;
    this.dialogs = dialogs;
  };

  aboutToAppear(): void {
    this.loadDialogs();
    Dialogs.getInstance().onChanged(this.onChangeCb);
  }

  aboutToDisappear(): void {
    Dialogs.getInstance().removeListener(this.onChangeCb);
  }

  private async loadDialogs(): Promise<void> {
    const d = Dialogs.getInstance();
    // 会话列表未加载时先触发 load (getList 只是快照, 空快照下面板无兜底会一直空白)
    if (d.getList().length === 0) {
      try {
        await d.load();
      } catch (e) {
        // 加载失败保持现状, onChanged 到达后仍会刷新
      }
    }
    this.dialogs = d.getList();
  }

  /** 分享内容是否指向文件 (datashare:// 等系统分享 uri 不带 file:// 前缀, 不能仅靠 isText 标志判断) */
  private isFileUri(): boolean {
    return this.shareContent.startsWith('file://') || this.shareContent.startsWith('datashare://')
      || this.shareContent.startsWith('content://');
  }

  /** 实际是否按文本分享 (MainWindow 传的 isText 仅识别 file:// 前缀, 此处对 uri scheme 兜底) */
  private isTextContent(): boolean {
    return this.isText && !this.isFileUri();
  }

  /** 预览分享内容 (文本截断显示, 文件显示 uri 尾段) */
  private previewText(): string {


    if (this.isTextContent()) {
      return this.shareContent.length > 60 ? this.shareContent.substring(0, 60) + '…' : this.shareContent;
    }
    const segs = this.shareContent.split('/');
    return segs.length > 0 ? segs[segs.length - 1] : this.shareContent;
  }

  /** 选中会话 → 发送分享内容 */
  private async pickChat(chatId: number): Promise<void> {
    if (this.sending) return;
    this.sending = true;
    try {
      if (this.isTextContent()) {
        await TDLibService.getInstance().sendMessage(chatId, this.shareContent);
        this.getUIContext().getPromptAction().showToast({ message: rs('share_done', '已分享') });
      } else {
        // 文件分享: 复制沙箱 + sendMedia (service/ShareSender, 原面板内 copyAndSendFile 同链路)
        // UIAbilityContext: 官方语义 — 能力上下文 (copyAndSendFile 借其解析 datashare:// 等系统分享
        // uri 并复制到应用沙箱); 组件销毁后上下文失效, 勿跨生命周期持有
        // getHostContext(): 组件未挂载/已销毁时返回 undefined, 强转前必须判空, 与 rs() 同款兜底
        const host = this.getUIContext().getHostContext();
        if (!host) {
          // 上下文缺失 (面板未挂载/已销毁), 无法解析 uri, 提示失败并停留可重试
          this.getUIContext().getPromptAction().showToast({ message: rs('share_file_failed', '文件分享失败') });
          return;
        }
        const ctx = host as common.UIAbilityContext;
        const ok = await copyAndSendFile(chatId, this.shareContent, ctx);
        if (ok) {
          this.getUIContext().getPromptAction().showToast({ message: rs('share_file_done', '已分享文件') });
        } else {
          // 失败停留可重试 (与文本分享异常路径一致, 不关闭面板)
          this.getUIContext().getPromptAction().showToast({ message: rs('share_file_failed', '文件分享失败') });
          return;
        }
      }
      this.onClose();
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: rs('share_failed', '分享失败') });
    } finally {
      this.sending = false;
    }
  }

  /** 会话行内容 (PCDialogPickList 行槽) */
  @Builder
  ShareRow(d: TGDialog) {
    Row() {
      PCAvatar({ dialogId: d.id, title: d.title, avatarSize: 40 })
      Column() {
        Text(d.title)
          .fontSize(14)
          .fontColor($r('app.color.pc_text'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .layoutWeight(1)
      .margin({ left: 10 })
      .alignItems(HorizontalAlign.Start)
    }
    .width('100%')
    .height(56)
    .padding({ left: 16, right: 16 })
    .alignItems(VerticalAlign.Center)
  }

  build() {
    Stack() {
      // 遮罩 (发送中禁关闭, 避免发送转后台不可见)
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor($r('app.color.pc_overlay'))
        .onClick(() => { if (!this.sending) { this.onClose(); } })

      // 面板
      Column() {
        // 顶栏
        Row() {
          Text('✕')
            .fontSize(18)
            .fontColor($r('app.color.pc_text_secondary'))
            .width(36)
            .textAlign(TextAlign.Center)
            .onClick(() => { if (!this.sending) { this.onClose(); } })
            .accessibilityText(rs('close', '关闭'))
          Text(rs('share_to', '分享到...'))
            .fontSize(16)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.pc_text'))
            .layoutWeight(1)
            .textAlign(TextAlign.Center)
          Text(this.sending ? rs('sending', '发送中…') : '')
            .fontSize(12)
            .fontColor($r('app.color.pc_text_hint'))
            .width(36)
        }
        .width('100%')
        .height(48)
        .padding({ left: 8, right: 8 })
        .alignItems(VerticalAlign.Center)
        // 毛玻璃顶栏 (半透明底 + COMPONENT_THIN 材质)
        .backgroundColor($r('app.color.pc_header_glass'))
        .backgroundBlurStyle(BlurStyle.COMPONENT_THIN)
        .border({ width: { bottom: 1 }, color: $r('app.color.pc_divider') })

        // 分享内容预览条
        Row() {
          SymbolGlyph(this.isTextContent() ? SYM_EDIT : SYM_PAPERCLIP)
            .fontSize(14)
            .margin({ right: 8 })
          Text(this.previewText())
            .fontSize(12)
            .fontColor($r('app.color.pc_text_secondary'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .layoutWeight(1)
        }
        .width('100%')
        .padding({ left: 16, right: 16, top: 8, bottom: 8 })
        .backgroundColor($r('app.color.pc_hover'))

        // 会话列表 (PCDialogPickList: 搜索 + 过滤 + LazyForEach 懒加载; 行内容在 ShareRow)
        PCDialogPickList({
          dialogs: this.dialogs,
          onPick: (d: TGDialog) => { this.pickChat(d.id); },
          showDivider: true,
          scrollBarMode: BarState.Off,
          rowBuilder: (d: TGDialog) => { this.ShareRow(d); }
        })
      }
      .width('90%')
      .constraintSize({ maxWidth: 380 })
      .height('100%')
      .backgroundColor($r('app.color.pc_header'))
      .position({ x: '100%' })
      .translate({ x: '-100%' })
      .transition(TransitionEffect.translate({ x: 160 }).combine(TransitionEffect.OPACITY).animation({ duration: 220, curve: Curve.EaseOut }))
    }
    .width('100%')
    .height('100%')
    // transition: 陷阱 — 浮层转场时长父(180ms) < 子(220ms), 与 PCOverlay 同款既有遗留 (kit-arkui.md §5.5)
    .transition(TransitionEffect.OPACITY.animation({ duration: 180, curve: Curve.EaseOut }))
  }
}

import { deviceInfo } from '@kit.BasicServicesKit';
import { rs } from '@tgoh/core';
import { SchedulePicker } from './SchedulePicker';
/**
 * 发送按钮长按折叠菜单 (从 TGComposePanel.ets 抽出)
 *
 * 职责: 发送按钮长按弹出的发送菜单 — 定时发送/提醒我/无声发送/链接预览
 * (宽屏下开关内联, 长按仍弹本菜单; 与父级 TGSendButton onSend/onSchedule 关菜单时序一致)。
 * 纯 props 收状态, 点击先 onClose 再执行动作回调。
 *
 * 承载: bindSheet 窗口级弹层 (契约 REFACTOR §2.2「轻量菜单 bindMenu — 发送菜单优先」、
 * §3.11「定时发送/提醒我 → bindSheet」)。原「Stack 右下锚定 + 负偏移绝对定位」属
 * 「菜单画在 40×44 按钮容器内被裁切 / 0 高父容器」框不显示根因族 (REFACTOR §3 #2/#4), 已弃。
 * 宿主以 if(sendMenuOpen) 条件挂载本组件 → 挂载即弹 (aboutToAppear 置 sheetOpen=true);
 * 弹层经遮罩点击/下滑/关闭钮收起时 $$ 双向绑定自动复位, onDisappear 复位全部 @Local 并
 * 上抛 onClose 同步宿主 (宿主置 sendMenuOpen=false 卸载本组件, 与行点击「先关菜单再执行
 * 动作」时序一致; 二次打开无残留)。
 *
 * 定时发送/提醒我入口保留在菜单行内 (弹层内): 「提醒我」在弹层内切换内容为 SchedulePicker
 * (单一 bindSheet 内页切换, 禁止嵌套第二弹层; 弹层展开期间菜单保持挂载), 选中时间后经
 * onSend 第二参回传结构体。
 *
 * 05-1 联动契约 (附件确认框 ↔ 发送菜单): 本文件同时导出 SendMenuOptions
 * (附件发送选项集合) 与 defaultSendMenuOptions()。附件确认框 (SendFilesBox)
 * 确认发送时把选项经 onSend 第二参回传 Composer, Composer 与自身无声/链接预览
 * 开关合并后透传发送链路 (sendMediaPath/sendAlbumPath)。无声/链接预览两开关
 * 以发送菜单 (本组件) 为准, 确认框内不重复展示 — tdesktop 同款 (SendMenu 选项
 * 对确认框发送全局生效, 见 tdesktop boxes/send_files_box.cpp:2420 send(options))。
 *
 * R55 FIX-07 (T1-4 定时提醒 UI 链路): 「提醒我」行 (canSchedule 时显示, 位于定时发送行
 * 之下) 在弹层内打开 SchedulePicker, 选中时间后经 onSend 第二参回传结构体
 * (SendMenuOptions.remindAt = unix 秒) — 延续 SendFilesBox onSend(files, options)
 * 第二参回传模式; 宿主 TGComposePanel 的透传接线属禁改清单 (Composer 侧已按
 * (text, options) 前向兼容接收)。
 */

/** 附件确认框发送选项 (05-1 联动契约; 字段与 td_api.h 逐项对照):
 *   silent              → sendMessage/sendMessageAlbum 的 options.messageSendOptions.disable_notification
 *                         (td/td/generate/auto/td/telegram/td_api.h:21310)
 *   disableLinkPreview  → inputMessage* 的 link_preview_options.is_disabled (caption 内 URL 不生成预览)
 *   sendAsPhoto         → 照片压缩为照片发送 (inputMessagePhoto) vs 原图文档 (inputMessageDocument);
 *                         与 tdesktop SendFilesBox "发送为照片/文件" (_sendWay) 同语义
 *   compress            → 压缩 (History.preprocessPhoto 2560px/q85) vs 高清原图 (文档直传);
 *                         与 tdesktop item.sendLargePhotos (send_files_box.cpp:2449) 同语义
 *   spoiler             → inputMessagePhoto/Video 的 has_spoiler (td_api.h:13537/13576)
 *   caption             → formattedText (媒体 caption; 上限 getOption('message_caption_length_max') 默认 1024) */
export interface SendMenuOptions {
  /** 无声发送 (消息接收方不响铃) */
  silent: boolean;
  /** 禁用链接预览 (发送时携带 link_preview_options.is_disabled=true) */
  disableLinkPreview: boolean;
  /** 发送为照片 (true=照片走压缩照片管线; false=照片作为原图文件发送) */
  sendAsPhoto: boolean;
  /** 压缩 (true=压缩; false=高清原图, 当前发送链走文档管线) */
  compress: boolean;
  /** 隐藏敏感内容 (has_spoiler, 需数据层 sendMediaPath 透传后生效, 见 R9 联动待办) */
  spoiler: boolean;
  /** 附件 caption (仅确认框内输入, 发送菜单不展示) */
  caption: string;
  /** 定时提醒时间 (unix 秒; 0=即时发送。R55 FIX-07: 「提醒我」选中时刻, 随发送链路
   *  透传至 sendTextEx 第 5 参 → sendMessage 调度; 一次性语义, 发送后复位) */
  remindAt: number;
}

/** 默认发送选项 (确认框未回传选项/契约未落地时使用, 与旧发送链路行为一致) */
export function defaultSendMenuOptions(): SendMenuOptions {
  return {
    silent: false,
    disableLinkPreview: false,
    sendAsPhoto: true,
    compress: true,
    spoiler: false,
    caption: '',
    remindAt: 0,
  };
}

@ComponentV2
export struct TGSendMenu {

  /** 会话支持定时发送 (不支持的会话不渲染该行) */
  @Param canSchedule: boolean = false;
  /** 会话有"无声发送"开关 (频道等; 不渲染则无该行) */
  @Param showSilent: boolean = false;
  @Param silentOn: boolean = false;
  @Param linkOn: boolean = false;
  @Param onClose: () => void = () => {};
  @Param onSchedule: () => void = () => {};
  /** R55 FIX-07 (T1-4): 发送回调 — 第二参结构体模式 (对齐 SendFilesBox onSend(files, options)):
   *  「提醒我」选中时间经第二参 options.remindAt 回传 (unix 秒); 本组件不持有输入文本,
   *  未接线宿主时以空串调用, 消费者读取 options.remindAt 即可 (text 字段仅供宿主透传语义对齐) */
  @Param onSend: (text: string, options: SendMenuOptions) => void = () => {};
  @Param onToggleSilent: () => void = () => {};
  @Param onToggleLink: () => void = () => {};
  /** 发送菜单弹层显隐 (bindSheet $$ 双向绑定 — 遮罩点击/下滑/关闭钮收起自动复位;
   *  宿主以 if(sendMenuOpen) 控制挂载, aboutToAppear 置位 → 挂载即弹) */
  @Local sheetOpen: boolean = false;
  /** 弹层内容切换: false=菜单行 (定时发送/提醒我/无声发送/链接预览);
   *  true=提醒我时间选择 (SchedulePicker)。单一 bindSheet 内页切换 (弹层展开期间菜单
   *  保持挂载; 关闭/选中复位回菜单, 二次打开无残留) */
  @Local showRemind: boolean = false;

  aboutToAppear(): void {
    // 宿主仅在 sendMenuOpen=true 时挂载本组件 → 挂载即弹出发送菜单弹层
    this.sheetOpen = true;
  }

  /** 关弹层并通知宿主关闭菜单 (宿主置 sendMenuOpen=false 卸载本组件; 行点击先关菜单再执行动作,
   *  与父级 TGSendButton 关菜单时序一致) */
  private closeMenu(): void {
    this.sheetOpen = false;
    this.showRemind = false;
    this.onClose();
  }

  /** 提醒时间选中: 关弹层 → 关菜单 (与既有行 onClose 时序一致) → onSend 第二参回传
   *  结构体 (silent/链接预览取菜单当前开关态, remindAt = 选中时间) */
  private handleRemindPick(unixSeconds: number): void {
    this.closeMenu();
    const o: SendMenuOptions = defaultSendMenuOptions();
    o.silent = this.silentOn;
    o.disableLinkPreview = this.linkOn;
    o.remindAt = unixSeconds;
    this.onSend('', o);
  }

  @Builder
  sheetContentBuilder() {
    Column() {
      if (this.showRemind) {
        // 提醒我时间选择 (弹层内页切换; 选中/取消均复位回菜单行, 弹层保持挂载)
        SchedulePicker({
          onClose: () => { this.showRemind = false; },
          onPick: (unixSeconds: number) => { this.handleRemindPick(unixSeconds); }
        })
      } else {
        // 菜单行: 定时发送/提醒我 (canSchedule 时, 提醒我位于定时发送行之下) / 无声发送
        // (showSilent 时) / 链接预览 (恒显示)
        if (this.canSchedule) {
          Row() {
            Text(rs('schedule_send', '定时发送'))
              .fontSize(13)
              .fontColor($r('app.color.pc_text'))
          }
          .width('100%')
          .height(40)
          .justifyContent(FlexAlign.Center)
          .onClick(() => {
            this.closeMenu();
            this.onSchedule();
          })
          .accessibilityText(rs('schedule_send', '定时发送'))
          // R55 FIX-07 (T1-4): 提醒我行 — 不关菜单 (关菜单=卸载本组件=弹层连带收起),
          // 在弹层内切换内容为 SchedulePicker; 选中后经 handleRemindPick → onSend 第二参回传
          Row() {
            Text(rs('remind_me', '提醒我'))
              .fontSize(13)
              .fontColor($r('app.color.pc_text'))
          }
          .width('100%')
          .height(40)
          .justifyContent(FlexAlign.Center)
          .onClick(() => {
            this.showRemind = true;
          })
          .accessibilityText(rs('remind_me', '提醒我'))
        }
        if (this.showSilent) {
          Row() {
            Text(this.silentOn ? rs('sendbox_silent_on', '无声发送 ✓') : rs('send_silently', '无声发送'))
              .fontSize(13)
              .fontColor(this.silentOn ? $r('app.color.pc_accent') : $r('app.color.pc_text'))
          }
          .width('100%')
          .height(40)
          .justifyContent(FlexAlign.Center)
          .onClick(() => {
            this.closeMenu();
            this.onToggleSilent();
          })
          .accessibilityText(rs('send_silently', '无声发送'))
        }
        Row() {
          Text(this.linkOn ? rs('link_preview_checked', '链接预览 ✓') : rs('link_preview', '链接预览'))
            .fontSize(13)
            .fontColor(this.linkOn ? $r('app.color.pc_accent') : $r('app.color.pc_text'))
        }
        .width('100%')
        .height(40)
        .justifyContent(FlexAlign.Center)
        .onClick(() => {
          this.closeMenu();
          this.onToggleLink();
        })
        .accessibilityText(rs('link_preview', '链接预览'))
      }
    }
    .width('100%')
    .padding({ top: 4, bottom: 4 })
  }

  /** 发送菜单 Sheet 形态 (契约 §2.1.A / §3.11): 手机固定高 260 (内容自适应: 菜单行 ≤168 /
   *  SchedulePicker 226); 平板/2in1 → SheetType.CENTER 居中固定宽 380vp (契约 360-420vp 区间,
   *  同模块惯例 TGComposePanel.attachSheetOptions / TGSendAsButton.sheetOptions)。
   *  showClose/dragBar true; onDisappear 复位全部 @Local 并上抛 onClose 同步宿主
   *  (契约 §3 #10 Sheet 二次打开无残留) */
  private sheetOptions(): SheetOptions {
    const t: string = deviceInfo.deviceType;
    if (t === 'tablet' || t === '2in1') {
      return {
        preferType: SheetType.CENTER,
        width: 380,
        height: 260,
        showClose: true,
        dragBar: true,
        onDisappear: () => {
          this.sheetOpen = false;
          this.showRemind = false;
          this.onClose();
        }
      };
    }
    return {
      height: 260,
      showClose: true,
      dragBar: true,
      // 弹层收起 (遮罩/下滑/关闭钮/返回键): 复位全部 @Local 并上抛 onClose 同步宿主
      // (宿主置 sendMenuOpen=false → 卸载本组件; 契约 §3 #10 Sheet 二次打开无残留)
      onDisappear: () => {
        this.sheetOpen = false;
        this.showRemind = false;
        this.onClose();
      }
    };
  }

  build() {
    // 弹层锚点 (零尺寸占位, 位于宿主 Stack 右下 = 发送按钮处): 弹层为窗口级面板,
    // 不参与输入行布局 — 根治「菜单画在 40×44 按钮 Stack 内被父容器裁切 / 0 高父容器
    // 百分比高度解析为 0」类框不可见 (REFACTOR §3 #2/#4)
    Column()
      .width(0)
      .height(0)
      // R55 FIX-07: 发送菜单弹层承载 — bindSheet (API 10+): 窗口级面板, $$ 状态双向绑定显隐
      // (遮罩点击/下滑/右上关闭钮收起自动复位); 高度 260 兼容两种内容: 菜单行 ≤168
      // (4 行×40 + padding 8) / SchedulePicker 226 (标题 26 + 5 行×40, 原 remindSheet 同值);
      // 锚点组件尺寸不影响弹层 (窗口级, 与 DialogsScreen storyPost 同款用法)
      .bindSheet($$this.sheetOpen, this.sheetContentBuilder(), this.sheetOptions())
  }
}

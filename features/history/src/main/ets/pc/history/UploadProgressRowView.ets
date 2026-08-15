/**
 * 上传进度单行 (A08 P1 修复: 原 Composer 内 @Builder + interface 三层机制叠加 —
 * @Builder 按值传 + ForEach 同 key 不重建 + 对象数组项不可观察 → 上传进度条卡在首帧。
 * 修复: UploadItem 改 @ObservedV2 class + @Trace 字段 + 本组件 @Param 接收
 * (@ObservedV2/@Trace 深度观察使进度实时更新)。取消/重试用 TapGesture().onAction()
 * 消费点击 (项目惯例: ClickEvent 无 stopPropagation, 手势防冒泡)。
 * R59 V2 化: @Observed → @ObservedV2, @ObjectLink → @Param。
 */

import { rs } from '@tgoh/core';
/** 上传条目 (与 Composer.ets 同构; @ObservedV2 class + @Trace 字段才能被 @Param 深度观察) */
@ObservedV2
export class UploadItem {
  fileId: number = 0;
  chatId: number = 0;
  @Trace name: string = '';
  srcPath: string = '';
  size: number = 0;
  /** 进度实时刷新字段 (@Trace: 属性 set 即通知观察方重渲染) */
  @Trace uploaded: number = 0;
  @Trace status: string = 'uploading';
  @Trace speed: number = 0;
  lastTs: number = 0;
  lastUploaded: number = 0;
}

@ComponentV2
export struct UploadProgressRowView {
  /** 上传条目 (@Param + @ObservedV2/@Trace 深度观察: uploaded/speed/status 属性变化实时驱动本组件刷新) */
  @Param item: UploadItem = new UploadItem();
  /** 失败重试 (父级按源路径推断类型重发) */
  @Event onRetry: (fileId: number) => void = () => {};
  /** 取消上传 (父级 TDLib cancelUploadFile + 本地移除) */
  @Event onCancel: (fileId: number) => void = () => {};

  /** 字节数格式化 (B/KB/MB/GB) */
  private formatBytes(b: number): string {
    if (b >= 1024 * 1024 * 1024) return (b / (1024 * 1024 * 1024)).toFixed(1) + ' GB';
    if (b >= 1024 * 1024) return (b / (1024 * 1024)).toFixed(1) + ' MB';
    if (b >= 1024) return Math.round(b / 1024) + ' KB';
    return b + ' B';
  }

  /** 上传条目百分比 (0-100; size 未知时进行中为 0, 完成 100) */
  private uploadPercent(): number {
    if (this.item.status === 'completed') return 100;
    if (this.item.size <= 0) return 0;
    const p = Math.floor(this.item.uploaded * 100 / this.item.size);
    return p > 100 ? 100 : p;
  }

  /** 剩余时间 (由平滑速度外推; 无速度/大小未知返回空) */
  private etaLabel(): string {
    if (this.item.size <= 0 || this.item.speed <= 0) return '';
    const remain = this.item.size - this.item.uploaded;
    if (remain <= 0) return '';
    const sec = Math.round(remain / this.item.speed);
    if (sec < 60) return rs('remaining', '剩余') + ' ' + Math.max(1, sec) + ' ' + rs('unit_sec', '秒');
    if (sec < 3600) return rs('remaining', '剩余') + ' ' + Math.floor(sec / 60) + ' ' + rs('unit_min', '分钟');
    return rs('remaining', '剩余') + ' ' + Math.floor(sec / 3600) + ' ' + rs('unit_hour', '小时');
  }

  /** 状态行文案: 上传中 = 百分比+剩余时间; 完成 = 已发送; 失败 = 提示 */
  private uploadStatusLabel(): string {
    if (this.item.status === 'completed') return rs('upload_sent', '已发送');
    if (this.item.status === 'failed') return rs('upload_failed_retry', '上传失败,可重试');
    if (this.item.size > 0) {
      const eta = this.etaLabel();
      return this.uploadPercent() + '%' + (eta.length > 0 ? ' · ' + eta : '');
    }
    return rs('composer_uploading', '正在上传 ') + this.formatBytes(this.item.uploaded);
  }

  /** 速度标签 (≤0 不显示) */
  private uploadSpeedLabel(): string {
    return this.item.speed > 0 ? this.formatBytes(this.item.speed) + '/s' : '';
  }

  build() {
    Column() {
      Row() {
        Text(this.item.name)
          .fontSize(12)
          .fontColor($r('app.color.pc_text'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .layoutWeight(1)
        if (this.item.status === 'failed') {
          Text(rs('export_retry', '重试'))
            .fontSize(12)
            .fontColor($r('app.color.pc_accent'))
            .margin({ left: 8 })
            .gesture(TapGesture().onAction(() => { this.onRetry(this.item.fileId); }))
            .accessibilityText(rs('upload_retry', '重试上传'))
        }
        Text('✕')
          .fontSize(13)
          .fontColor($r('app.color.pc_text_hint'))
          .margin({ left: 8 })
          .gesture(TapGesture().onAction(() => { this.onCancel(this.item.fileId); }))
          .accessibilityText(rs('upload_cancel', '取消上传'))
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      Progress({ value: this.uploadPercent(), total: 100, type: ProgressType.Linear })
        .width('100%')
        .height(3)
        .color(this.item.status === 'failed' ? $r('app.color.pc_red') : $r('app.color.pc_accent'))
        .backgroundColor($r('app.color.pc_divider'))
        .margin({ top: 5 })

      Row() {
        Text(this.uploadStatusLabel())
          .fontSize(11)
          .fontColor(this.item.status === 'failed' ? $r('app.color.pc_red') : $r('app.color.pc_text_secondary'))
        Blank()
        Text(this.uploadSpeedLabel())
          .fontSize(11)
          .fontColor($r('app.color.pc_text_hint'))
      }
      .width('100%')
      .margin({ top: 3 })
    }
    .width('100%')
  }
}

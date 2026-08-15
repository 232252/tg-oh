/**
 * R65-G4: 自 Composer.ets 拆出 (纯移动; 原注释随迁)
 * 职责: 输入行上方的上传进度列表 (多文件并发列表展示, 每项 = UploadProgressRowView 行组件)。
 *
 * 来源: Composer.ets 原 build 内联块 (行区间 3471-3487)
 *
 * 说明: 显隐门控 (uploads 非空) 与条目数据真源、取消/重试动作由宿主 Composer 持有 —
 * 条目快照经 @Param 下行 (@ObservedV2 深度观察, 进度实时刷新), 动作经 @Event 上抛
 * (宿主 retryUpload: 按源路径扩展名推断类型重发 / cancelUpload: 预上传阶段中止 + 本地移除)。
 */

import { UploadItem, UploadProgressRowView } from '../UploadProgressRowView';

@ComponentV2
export struct ComposerUploadProgressList {
  /** 上传进度渲染快照 (宿主 @Local uploads; 条目为 @ObservedV2 深度观察对象) */
  @Param uploads: UploadItem[] = [];
  /** 失败重试 (宿主 retryUpload) */
  @Event onRetry: (fileId: number) => void = () => {};
  /** 取消上传 (宿主 cancelUpload) */
  @Event onCancel: (fileId: number) => void = () => {};

  build() {
    // 上传进度列表 (B7: 发送中文件的上传进度; 输入行上方, 多文件并发列表展示;
    // 每项: 文件名+取消/重试 / 进度条 / 百分比+剩余时间+速度)
    Column() {
      ForEach(this.uploads, (item: UploadItem) => {
        UploadProgressRowView({
          item: item,
          onRetry: (fileId: number): void => { this.onRetry(fileId); },
          onCancel: (fileId: number): void => { this.onCancel(fileId); }
        })
      }, (item: UploadItem) => String(item.fileId))
    }
    .width('100%')
    .padding({ left: 12, right: 12, top: 6, bottom: 6 })
    .backgroundColor($r('app.color.pc_input_bg'))
    .border({ width: { bottom: 1 }, color: $r('app.color.pc_divider') })
  }
}

/**
 * 输入框上方提示条组 (从 Composer.build 抽出)
 *
 * 职责: 输入栏 Column 内、输入行上方的四个提示条 —— 回复/编辑预览 (TGReplyPreviewBar)、
 * 写权限受限提示 (TGPermissionBanner)、富文本格式条 (TGFormatBar)、超长消息提示 (TGLongTextBanner)。
 * 纯展示 + 转发: 显隐与文案由 Composer 持有, 交互 (跳转/取消回复/插入格式标记/发送为文件)
 * 经 onXxx 回调上抛。均为流式布局, 与原 Composer 内联渲染逐像素一致。
 *
 * props:
 * - showReply / replyLabel / replySender / replyText + onJump / onCancelReply: 回复/编辑预览条
 * - showPermission / permissionText: 写权限受限提示条
 * - showFormat: 富文本格式条显隐 (默认收起, 由附件菜单"格式排版"展开; 用户要求格式工具收进扩展;
 *   编辑消息态自动展开显示, PC_25 对齐: 编辑时格式栏可见可操作)
 * - onInsertFormat(mark): 富文本格式条 (标记插入逻辑留在 Composer.insertFormatPair)
 * - showOverLength + onSendAsFile: 超长消息提示行 (发送为文件逻辑留在 Composer.sendAsFile)
 */
import { TGReplyPreviewBar } from './TGReplyPreviewBar';
import { TGPermissionBanner } from './TGPermissionBanner';
import { TGFormatBar } from './TGFormatBar';
import { TGLongTextBanner } from './TGLongTextBanner';
import { rs } from '@tgoh/core';

@ComponentV2
export struct TGComposeTopBars {
  @Param showReply: boolean = false;
  @Param replyLabel: string = '';
  @Param replySender: string = '';
  @Param replyText: string = '';
  @Param onJump: () => void = () => {};
  @Param onCancelReply: () => void = () => {};
  @Param showPermission: boolean = false;
  @Param permissionText: string = '';
  /** 富文本格式条显隐 (附件菜单"格式排版"展开; 编辑消息态自动展开) */
  @Param showFormat: boolean = false;
  @Param onInsertFormat: (mark: string) => void = () => {};
  @Param showOverLength: boolean = false;
  @Param onSendAsFile: () => void = () => {};

  /** 编辑消息态判定 (composeState.mode===2): 回复/编辑预览条 label 为 '编辑'
   *  (ComposerUtils.composeLabel 唯一来源), 与 showReply 组合区分回复/引用态;
   *  PC_25: 编辑态自动展开格式条 (附件菜单"格式排版"手动展开保持不变) */
  private isEditing(): boolean {
    return this.showReply && this.replyLabel === rs('edit', '编辑');
  }

  build() {
    Column() {
      // 回复/编辑预览条 (TGReplyPreviewBar; 发送者名 + 点击跳转原消息)
      if (this.showReply) {
        TGReplyPreviewBar({
          label: this.replyLabel,
          senderName: this.replySender,
          text: this.replyText,
          onJump: () => {
            this.onJump();
          },
          onCancel: () => { this.onCancelReply(); }
        })
      }

      // 写权限受限提示条 (TGPermissionBanner)
      if (this.showPermission) {
        TGPermissionBanner({
          text: this.permissionText
        })
      }

      // 富文本格式条 (标记在发送时解析为 entities; TGFormatBar; 附件菜单"格式排版"展开,
      // 编辑消息态自动展开 — PC_25: 编辑时格式栏可见可操作)
      if (this.showFormat || this.isEditing()) {
        TGFormatBar({
          onInsert: (mark: string): void => { this.onInsertFormat(mark); }
        })
      }

      // 超长消息提示行 (TGLongTextBanner)
      if (this.showOverLength) {
        TGLongTextBanner({
          show: true,
          onSendAsFile: () => { this.onSendAsFile(); }
        })
      }
    }
  }
}

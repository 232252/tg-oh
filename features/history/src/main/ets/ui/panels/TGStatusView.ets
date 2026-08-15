/**
 * 状态视图: 空聊天 / 空消息 / 加载失败 三种居中占位提示的公共骨架
 * (合并 TGEmptyChatState + TGEmptyMessages + TGLoadError, 原三文件删除)。
 * 职责: 纯展示 + 1 个重试回调; 由 kind 选择变体, 变体专属 props:
 *   compact (empty-chat: 手机 1 栏模式 → 去「← 从左侧」PC 语义) /
 *   error + onRetry (load-error: 错误详情文案内部截断 80 字, 点击「重试」重新加载)。
 * 业务逻辑 (History.open 重载) 留在 HistoryPanel 经 onRetry 回调驱动。
 * 布局: 由父级对实例设置 width('100%') + layoutWeight(1) (落到实例外不可见容器,
 * 与父 Column 直接参与 flex 分配, 与原内联 Column 一致); 根节点用 height('100%') 撑满。
 * 样式与 HistoryPanel 原实现逐像素一致; 全宽全高居中, 文案字号固定, 间距自适应;
 * 无列表/动画, 性能开销为零。
 * 兼容: 原 TGEmptyChatState / TGEmptyMessages / TGLoadError 导出名保留为薄包装,
 * 调用点 (HistoryPanel) 仅 import 路径变更, 使用处语义不变。
 */
import { SYM_ENVELOPE } from '@tgoh/uicomponents';

/** 状态变体: empty-chat 未选会话 / empty-messages 已选会话无消息 / load-error 加载失败 */
export type TGStatusKind = 'empty-chat' | 'empty-messages' | 'load-error';

@ComponentV2
export struct TGStatusView {
  /** 变体选择, 决定内容与容器样式 (背景 / 对齐) */
  @Param kind: TGStatusKind = 'empty-chat';
  /** empty-chat 变体: 手机 1 栏模式 (无左栏 → 去掉「← 从左侧」的 PC 语义) */
  @Param compact: boolean = false;
  /** load-error 变体: 错误详情文案, 内部截断到 80 字 */
  @Param error: string = '';
  /** load-error 变体: 点击「重试」重新加载 (业务逻辑由父级注入) */
  @Param onRetry: () => void = () => {};

  build() {
    Column() {
      if (this.kind === 'empty-messages') {
        // 消息列表空状态 (tdesktop 对照, 不再空白 List; 绝对定位覆盖层, 故背景透明)
        SymbolGlyph(SYM_ENVELOPE)
          .fontSize(40)
          .fontColor([$r('app.color.pc_text_secondary')])
          .margin({ bottom: 12 })
        Text($r('app.string.empty_messages'))
          .fontSize(14)
          .fontColor($r('app.color.pc_text_secondary'))
        Text($r('app.string.empty_messages_hint'))
          .fontSize(11)
          .fontColor($r('app.color.pc_text_hint'))
          .margin({ top: 4 })
      } else if (this.kind === 'load-error') {
        // 消息加载失败提示 (红字标题 + 截断的错误详情 + 重试按钮, 不再静默空白)
        Text($r('app.string.load_failed'))
          .fontSize(15)
          .fontColor($r('app.color.pc_red'))
          .margin({ bottom: 6 })
        Text(this.error.length > 80 ? this.error.substring(0, 80) + '…' : this.error)
          .fontSize(11)
          .fontColor($r('app.color.pc_text_hint'))
          .textAlign(TextAlign.Center)
          .margin({ left: 24, right: 24 })
        Button($r('app.string.retry'))
          .fontSize(13)
          .backgroundColor($r('app.color.pc_accent'))
          .margin({ top: 12 })
          .onClick(() => {
            this.onRetry();
          })
      } else {
        // 空状态提示 (未选会话时居中灰字: PC 带「← 从左侧」语义, 手机 compact 简化)
        Text(this.compact ? $r('app.string.select_chat') : $r('app.string.empty_chat_pc'))
          .fontSize(13)
          .fontColor($r('app.color.pc_text_hint'))
      }
    }
    .width('100%')
    .height('100%')
    .justifyContent(FlexAlign.Center)
    .alignItems(HorizontalAlign.Center)
    .backgroundColor(this.kind === 'empty-messages' ? Color.Transparent : $r('app.color.pc_header'))
  }
}

/** 空状态提示 (未选会话时居中灰字) — TGStatusView 薄包装, 保留旧导出名, 调用点零改动 */
@ComponentV2
export struct TGEmptyChatState {
  @Param compact: boolean = false;

  build() {
    TGStatusView({ kind: 'empty-chat', compact: this.compact })
  }
}

/** 消息列表空状态 (已选会话但无消息时居中提示) — TGStatusView 薄包装, 保留旧导出名 */
@ComponentV2
export struct TGEmptyMessages {
  build() {
    TGStatusView({ kind: 'empty-messages' })
  }
}

/** 消息加载失败提示 (红字标题 + 截断错误详情 + 重试按钮) — TGStatusView 薄包装, 保留旧导出名 */
@ComponentV2
export struct TGLoadError {
  @Param error: string = '';
  @Param onRetry: () => void = () => {};

  build() {
    TGStatusView({ kind: 'load-error', error: this.error, onRetry: this.onRetry })
  }
}

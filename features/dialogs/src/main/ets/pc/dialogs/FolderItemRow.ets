import { SYM_FOLDER, SYM_ARROW_UP, SYM_ARROW_DOWN } from '@tgoh/uicomponents';
import { rs } from '@tgoh/core';

/** 文件夹管理项 */
export interface FolderItem {
  id: number;
  title: string;
}

/**
 * 文件夹列表单行组件 (重命名行 + 标题行)
 * - 重命名中: 输入框 + ✓ 确认 / ✕ 取消
 * - 普通行: 图标 + 标题 + 重命名/规则 + 上移/下移 + 删除
 * 纯展示: 业务动作经回调上报父组件 (FolderManagerPanel)
 */
@ComponentV2
export struct FolderItemRow {
  @Param folder: FolderItem = { id: 0, title: '' };
  /** 在列表中的下标 (上移禁用态计算) */
  @Param index: number = 0;
  /** 列表总长度 (下移禁用态计算) */
  @Param total: number = 0;
  /** 当前是否处于重命名模式 */
  @Param renaming: boolean = false;
  @Param renameTitle: string = '';
  /** 进入重命名 (父组件回填 renameTitle) */
  @Param onStartRename: () => void = () => {};
  /** 重命名输入变更 */
  @Param onRenameText: (v: string) => void = () => {};
  /** 确认重命名 */
  @Param onConfirmRename: () => void = () => {};
  /** 取消重命名 */
  @Param onCancelRename: () => void = () => {};
  /** 打开规则编辑器 */
  @Param onOpenRules: () => void = () => {};
  /** 排序 (delta=-1 上移 / +1 下移 → reorderChatFolders) */
  @Param onMoveStep: (delta: number) => void = () => {};
  /** 删除文件夹 */
  @Param onDelete: () => void = () => {};

  build() {
    Column() {
      if (this.renaming) {
        Row() {
          TextInput({ text: this.renameTitle, placeholder: rs('rename_new_name', '新名称') })
            .layoutWeight(1)
            .height(32)
            .fontSize(13)
            .onChange((v: string) => { this.onRenameText(v); })
            .onSubmit(() => { this.onConfirmRename(); })
          Text('✓')
            .fontSize(16)
            .fontColor($r('app.color.pc_accent'))
            .margin({ left: 10 })
            .onClick(() => { this.onConfirmRename(); })
            .accessibilityText(rs('ok', '确定'))
          Text('✕')
            .fontSize(16)
            .fontColor($r('app.color.pc_text_secondary'))
            .margin({ left: 10 })
            .onClick(() => { this.onCancelRename(); })
            .accessibilityText(rs('close', '关闭'))
        }
        .width('100%')
        .height(46)
        .padding({ left: 16, right: 16 })
      } else {
        Row() {
          SymbolGlyph(SYM_FOLDER).fontSize(16)
          Text(this.folder.title)
            .fontSize(14)
            .fontColor($r('app.color.pc_text'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .layoutWeight(1)
            .margin({ left: 10 })
          Text(rs('rename', '重命名'))
            .fontSize(12)
            .fontColor($r('app.color.pc_accent'))
            .onClick(() => { this.onStartRename(); })
          Text(rs('rules', '规则'))
            .fontSize(12)
            .fontColor($r('app.color.pc_accent'))
            .margin({ left: 16 })
            .onClick(() => { this.onOpenRules(); })
          // 文件夹排序 (↑上移/↓下移 → reorderChatFolders; 边界行禁用时点击不触发)
          SymbolGlyph(SYM_ARROW_UP)
            .fontSize(14)
            .fontColor([this.index > 0 ? $r('app.color.pc_accent') : $r('app.color.pc_text_hint')])
            .margin({ left: 16 })
            .onClick(() => { if (this.index > 0) { this.onMoveStep(-1); } })
            .accessibilityText(rs('move_up', '上移'))
          SymbolGlyph(SYM_ARROW_DOWN)
            .fontSize(14)
            .fontColor([this.index < this.total - 1 ? $r('app.color.pc_accent') : $r('app.color.pc_text_hint')])
            .margin({ left: 12 })
            .onClick(() => { if (this.index < this.total - 1) { this.onMoveStep(1); } })
            .accessibilityText(rs('move_down', '下移'))
          Text(rs('delete', '删除'))
            .fontSize(12)
            .fontColor($r('app.color.pc_red'))
            .margin({ left: 16 })
            .onClick(() => { this.onDelete(); })
        }
        .width('100%')
        .height(46)
        .padding({ left: 16, right: 16 })
      }
      Divider().color($r('app.color.pc_divider')).margin({ left: 16, right: 16 })
    }
    .width('100%')
  }
}

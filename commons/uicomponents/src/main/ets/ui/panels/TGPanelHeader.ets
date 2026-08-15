import { PCIconButton } from '../../pc/ui/PCIconButton';
import { SYM_XMARK } from '../../pc/common/PCSymbols';
import { ThemeManager } from '../theme/Theme';
import { rs } from '@tgoh/core';

/**
 * 面板顶栏 (标题 + 收起按钮)。
 * 从 SharedMediaPanel 提炼, 供共享媒体/资料/设置等面板复用。
 * props: title / onClose。
 * 样式与 SharedMediaPanel 原实现一致 (48 高 + 底部细线)。
 */
@ComponentV2
export struct TGPanelHeader {

  @Param title: string = '';
  @Param onClose: () => void = () => {};


  build() {
    Row() {
      Text(this.title)
        .fontSize(15)
        .fontWeight(FontWeight.Medium)
        .fontColor(ThemeManager.instance.colors.textPrimary)
        .layoutWeight(1)
        // 长标题单行省略: maxLines(1)+Ellipsis 防换行撑高顶栏 (标题非正文, 不折行;
        // 完整文案由 hover tooltip/无障碍朗读承载)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
      // 关闭按钮: 复用 PCIconButton 悬停/按压反馈 (SYM_XMARK 系统矢量符号替代 emoji 字面量,
      // 矢量形态颜色可编程且符号名编译期校验, 见 PCSymbols.ets; tip 作无障碍描述)
      PCIconButton({
        icon: SYM_XMARK,
        tip: rs('close', '关闭'),
        btnSize: 32,
        action: () => {
          this.onClose();
        }
      })
    }
    .width('100%')
    .height(48)
    .padding({ left: 16, right: 8 })
    .alignItems(VerticalAlign.Center)
    .backgroundColor(ThemeManager.instance.colors.surface)
    .border({ width: { bottom: 1 }, color: ThemeManager.instance.colors.divider })
  }
}

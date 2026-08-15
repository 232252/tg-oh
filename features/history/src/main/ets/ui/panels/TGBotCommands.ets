import { rs } from '@tgoh/core';

/**
 * Bot 命令菜单 (从 Composer 抽出)
 *
 * 职责: 私聊 bot/群组时输入栏左侧的 '/' 按钮 + 命令列表浮层
 * (tdesktop bot command menu 语义)。纯展示组件 —— 列表数据与显隐
 * 由父级持有, 点击命令经回调上抛。
 *
 * props:
 * - visible: 命令列表浮层是否展开
 * - commands: 命令列表 (BotCommandItem[]: command + description)
 * - onToggle: 点击 '/' 按钮回调 (父级切换展开态)
 * - onPick: 点击命令回调
 *
 * 缩放行为: '/' 按钮 40×44vp 固定 (对齐输入栏行高); 浮层 260vp 宽、
 * 最大高 240vp 可滚动, 位于按钮上方 (BottomStart 对齐)。
 * 性能: 无列表动画, 命令展开仅渲染一次。
 */

/** Bot 命令项 (随组件移入, 供 Composer 引用) */
export interface BotCommandItem {
  command: string;
  description: string;
}

@ComponentV2
export struct TGBotCommands {

  @Param visible: boolean = false;
  @Param commands: BotCommandItem[] = [];
  @Param onToggle: () => void = () => {};
  @Param onPick: (cmd: BotCommandItem) => void = () => {};

  build() {
    Stack({ alignContent: Alignment.BottomStart }) {
      Text('/')
        .fontSize(16)
        .fontColor($r('app.color.pc_accent'))
        .width(40)
        .height(44)
        .textAlign(TextAlign.Center)
        .fontWeight(FontWeight.Bold)
        .onClick(() => { this.onToggle(); })
        .accessibilityText(rs('bot_commands_menu', '命令菜单'))

      if (this.visible && this.commands.length > 0) {
        // Scroll 包菜单: >7 条 (7×36=252 > 240) 时内容可滚动, 行不再溢出圆角背景绘制到按钮/输入行上
        Scroll() {
          Column() {
            ForEach(this.commands, (cmd: BotCommandItem) => {
              Row() {
                Text(cmd.command)
                  .fontSize(13)
                  .fontColor($r('app.color.pc_accent'))
                  .fontWeight(FontWeight.Medium)
                  .width(100)
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                Text(cmd.description)
                  .fontSize(12)
                  .fontColor($r('app.color.pc_text_secondary'))
                  .layoutWeight(1)
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
              }
              .width('100%')
              .height(36)
              .padding({ left: 12, right: 12 })
              .onClick(() => { this.onPick(cmd); })
            }, (cmd: BotCommandItem) => cmd.command)
          }
          .width('100%')
        }
        .width(260)
        .height(Math.min(240, this.commands.length * 36))
        .scrollBar(BarState.Off)
        .backgroundColor($r('app.color.pc_bg'))
        .borderRadius(8)
        .shadow({ radius: 8, color: $r('app.color.pc_shadow'), offsetX: 0, offsetY: 4 })
        // 绝对定位浮于 '/' 按钮上方 (修复: 原为 Stack 流式子节点, 菜单盖住按钮导致点不到)
        .position({ x: 0, y: -Math.min(240, this.commands.length * 36) - 6 })
      }
    }
  }
}

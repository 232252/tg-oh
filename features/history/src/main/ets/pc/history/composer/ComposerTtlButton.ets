/**
 * R65-G4: 自 Composer.ets 拆出 (纯移动; 原注释随迁)
 * 职责: 聊天级 TTL (自动删除) 按钮 + TTLBox 档位菜单 (浮层锚定输入行顶部右侧)。
 *
 * 来源: Composer.ets 原 build 内联块 (行区间 3906-3963)
 *
 * 说明: 显隐门控 ((ttlSeconds>0 || ttlMenuVisible) && !isSecretChat) 由宿主 Composer
 * 保留 (isSecretChat 为宿主私有判定); 选中/展开态经 @Param 下行, 展开切换/档位选择经
 * @Event 上抛 (宿主 options.pickTtl: 置位 + setChatMessageAutoDeleteTime 落盘 + 失败回滚)。
 * 档位勾选判定 (ttlSeconds === opt.seconds) 即 ComposerOptions.isTtlSelected 的内联等价
 * (其真源同为宿主 ttlSeconds), 不复制状态。
 */

import { rs } from '@tgoh/core';
import { ComposerOptions, TtlOption } from '../ComposerOptions';

@ComponentV2
export struct ComposerTtlButton {
  /** 当前会话聊天级 TTL 秒数 (0=关闭/未选; 高亮与勾选判定真源) */
  @Param ttlSeconds: number = 0;
  /** TTL 档位菜单展开态 (宿主 ttlMenuVisible) */
  @Param ttlMenuVisible: boolean = false;
  /** 输入区 Stack 实测宽 (vp; 按钮 x 锚定 = stackW - 120) */
  @Param stackW: number = 0;
  /** 输入区 Stack 实测高 (vp; 按钮 y 锚定 = stackH - inputRowHeight - 30) */
  @Param stackH: number = 0;
  /** 输入行实测高度 (vp; 按钮 y 锚定) */
  @Param inputRowHeight: number = 64;
  /** TTLBox 面板高度 (宿主 options.ttlBoxHeight: 行数*40 + 8; 菜单上弹偏移) */
  @Param ttlBoxHeight: number = 0;
  /** 按钮点击 → 展开/收起菜单 (宿主翻转 ttlMenuVisible) */
  @Event onToggleMenu: () => void = () => {};
  /** 档位选择 (宿主 options.pickTtl: 置位 + 服务端持久 + 失败回滚) */
  @Event onPickTtl: (seconds: number) => void = () => {};

  build() {
    // TTL 按钮 + TTLBox (聊天级自动删除, G06 D42/D44; 浮层锚定输入行顶部右侧 — 发送按钮左侧,
    // 因 SendAs 位于 TGComposePanel 组件内 (禁改), 以兼容位实现"发送身份旁"入口)
    // 仅 TTL 已开启或档位菜单展开时渲染: 原无条件常驻会以 zIndex(20) 常遮发送按钮右上区域
    // (y 被 Math.max(0,..) 钳位到 0 时整钮压住发送按钮右上 1/3), 改为条件渲染 + 左移避让
    // FIX-W5: 密聊隐藏聊天级 TTL 按钮 (天档自动删除语义不适用于密聊消息级自毁,
    // 详见宿主 isSecretChat 批注; 密聊自毁档位由密聊协议自身管理, 此处不提供 UI)
    Column() {
      // TTL 按钮 (时钟; 已开启/选择框展开时高亮)
      Text('🕐')
        .width(36)
        .height(36)
        .fontSize(16)
        .textAlign(TextAlign.Center)
        .fontColor(this.ttlSeconds > 0 ? $r('app.color.pc_accent') : $r('app.color.pc_text_hint'))
        .backgroundColor(this.ttlMenuVisible || this.ttlSeconds > 0 ? $r('app.color.pc_header') : Color.Transparent)
        .borderRadius(18)
        .border({ width: 1, color: this.ttlSeconds > 0 ? $r('app.color.pc_accent') : $r('app.color.pc_divider') })
        .onClick(() => {
          this.onToggleMenu();
        })
        .accessibilityText(rs('composer_auto_delete_timer', '自动删除计时'))
      // TTLBox 档位选择 (样式同 TGSendMenu; 面板底贴按钮顶上方 6vp)
      if (this.ttlMenuVisible) {
        Column() {
          ForEach(ComposerOptions.TTL_OPTIONS, (opt: TtlOption) => {
            Row() {
              Text(this.ttlSeconds === opt.seconds ? rs(opt.key, opt.label) + ' ✓' : rs(opt.key, opt.label))
                .fontSize(13)
                .fontColor(this.ttlSeconds === opt.seconds ? $r('app.color.pc_accent') : $r('app.color.pc_text'))
            }
            .width('100%')
            .height(40)
            .justifyContent(FlexAlign.Center)
            .onClick(() => {
              this.onPickTtl(opt.seconds);
            })
            .accessibilityText(rs(opt.key, opt.label))
          }, (opt: TtlOption) => String(opt.seconds))
        }
        .width(140)
        .padding({ top: 4, bottom: 4 })
        .backgroundColor($r('app.color.pc_header'))
        .borderRadius(8)
        .shadow({ radius: 12, color: $r('app.color.pc_shadow') })
        .offset({ y: -(this.ttlBoxHeight + 6) })
      }
    }
    // 固定列宽 36 (按钮宽): 菜单展开时 TTLBox (宽 140) 若不约束列宽会撑大整列 —
    // 按钮被居中推到 [stackW-68, stackW-32] (压住发送按钮) 且面板右缘溢出到 stackW+20 (错位)
    .width(36)
    // 左移避让发送按钮: 发送按钮占 x∈[stackW-84, stackW-12], 本钮右缘 = stackW-84 完全让开
    .position({
      x: Math.max(0, this.stackW - 120),
      y: Math.max(0, this.stackH - this.inputRowHeight - 30)
    })
    .zIndex(20)
  }
}

/**
 * R65-G4: 自 Composer.ets 拆出 (纯移动; 原注释随迁)
 * 职责: 录音消息 (语音/视频) 逐条 TTL 按钮 + 档位菜单 (浮层锚定输入行顶部右侧)。
 *
 * 来源: Composer.ets 原 build 内联块 (行区间 3965-4026)
 *
 * 说明: 显隐门控 ((recordingVoice || recordingVideo) && isRecordTtlChat) 由宿主
 * Composer 保留 (isRecordTtlChat 为宿主私有判定); 选中/展开态经 @Param 下行,
 * 展开切换/档位选择经 @Event 上抛 (宿主仅本地记录待发档位, 发送时随消息逐条注入 —
 * 无服务端调用, 故无失败回滚, 与聊天级 pickTtl 不同)。
 */

import { rs } from '@tgoh/core';
import { ComposerOptions, TtlOption } from '../ComposerOptions';

@ComponentV2
export struct ComposerRecordTtlButton {
  /** 本次录音待发送消息的自毁秒数 (0=关闭/默认; 高亮与勾选判定真源) */
  @Param recordTtlSeconds: number = 0;
  /** 逐条 TTL 档位菜单展开态 (宿主 recordTtlMenuVisible) */
  @Param recordTtlMenuVisible: boolean = false;
  /** 输入区 Stack 实测宽 (vp; 按钮 x 锚定 = stackW - 156) */
  @Param stackW: number = 0;
  /** 输入区 Stack 实测高 (vp; 按钮 y 锚定 = stackH - inputRowHeight - 30) */
  @Param stackH: number = 0;
  /** 输入行实测高度 (vp; 按钮 y 锚定) */
  @Param inputRowHeight: number = 64;
  /** 按钮点击 → 展开/收起菜单 (宿主翻转 recordTtlMenuVisible) */
  @Event onToggleMenu: () => void = () => {};
  /** 档位选择 (宿主本地记录 recordTtlSeconds + 收起菜单) */
  @Event onPickTtl: (seconds: number) => void = () => {};

  build() {
    // R29-FIX-A1: 录音逐条 TTL 按钮 + 档位菜单 (浮层锚定
    // 输入行顶部右侧 — 聊天级 TTL 按钮左侧, 右缘 = stackW-120 与聊天级按钮左缘相接)
    // 门控: 仅录音中 + 私聊渲染 — messageSelfDestructTypeTimer 仅私聊 (td_api.tl:5785/6040,
    // 数据层 History.sendVoicePath/sendVideoNotePath 注释同源, 内部另有私聊兜底判定);
    // 不叠加聊天级自动删除: 聊天级 (天档) 对本消息同样生效, 逐条 TTL (秒档) 仅本条 —
    // 两字段独立发往服务端各自计时, 无本地互斥; 以更短档期实际先删, 无需选短者/优先级
    // (聊天级 TTL 最短 1 天, 逐条 TTL 最长 1 分钟 — FIX-W5 档位 1s/5s/60s 封顶,
    // 逐条必更短 — 实际恒以逐条为准)
    Column() {
      // 逐条 TTL 按钮 (计时器; 已选档/菜单展开时高亮)
      Text('⏱')
        .width(36)
        .height(36)
        .fontSize(16)
        .textAlign(TextAlign.Center)
        .fontColor(this.recordTtlSeconds > 0 ? $r('app.color.pc_accent') : $r('app.color.pc_text_hint'))
        .backgroundColor(this.recordTtlMenuVisible || this.recordTtlSeconds > 0 ? $r('app.color.pc_header') : Color.Transparent)
        .borderRadius(18)
        .border({ width: 1, color: this.recordTtlSeconds > 0 ? $r('app.color.pc_accent') : $r('app.color.pc_divider') })
        .onClick(() => {
          this.onToggleMenu();
        })
        .accessibilityText(rs('record_ttl_timer', '消息计时器'))
      // 档位选择 (样式同聊天级 TTLBox; 面板底贴按钮顶上方 6vp; 0=关闭/默认不开启)
      if (this.recordTtlMenuVisible) {
        Column() {
          ForEach(ComposerOptions.RECORD_TTL_OPTIONS, (opt: TtlOption) => {
            Row() {
              Text(this.recordTtlSeconds === opt.seconds ? rs(opt.key, opt.label) + ' ✓' : rs(opt.key, opt.label))
                .fontSize(13)
                .fontColor(this.recordTtlSeconds === opt.seconds ? $r('app.color.pc_accent') : $r('app.color.pc_text'))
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
        .offset({ y: -(ComposerOptions.RECORD_TTL_OPTIONS.length * 40 + 8 + 6) })
      }
    }
    // 固定列宽 36 (按钮宽): 同聊天级 TTL — 菜单展开时面板 (宽 140) 会撑大整列,
    // 按钮右移 52vp 盖住聊天级 TTL 按钮且面板右缘右移 (错位)
    .width(36)
    .position({
      x: Math.max(0, this.stackW - 156),
      y: Math.max(0, this.stackH - this.inputRowHeight - 30)
    })
    .zIndex(20)
  }
}

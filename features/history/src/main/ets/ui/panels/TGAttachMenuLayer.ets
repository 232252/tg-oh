/**
 * 附件菜单内容体 (从 TGAttachButton 拆出, R57 修复; 终态: 纯内容组件 — 不自弹、
 * 不自绘浮层外观, 承载与显隐由宿主 TGComposePanel 按 attachMenuOpen 决定)
 *
 * 背景: 原菜单/遮罩渲染在 TGAttachButton 根 Stack (40×44vp) 内 — ArkUI 容器对子元素
 * 施加尺寸约束 (最大 = 容器尺寸), Scroll 被压缩到 40×44vp, 菜单从未正常显示
 * (真机"无效反应"根因之一)。R57 拆为独立组件后菜单可见; 契约 §2.1.A 明确
 * 「附件菜单 → bindSheet」— 承载须为窗口级弹层, 禁止画进按钮容器。
 *
 * 承载定案: 本组件为纯内容 — 菜单 7 项 + PasteButton 免权限粘贴 + 位置输入区;
 * 不自绑 bindSheet、无自弹逻辑 (自弹与宿主弹层并存会形成「宿主弹层内再弹一层」
 * 双重弹层: 内层被框架抑制时宿主弹层则为空壳, 且自弹固定高 360 不满足平板/2in1
 * 居中形态); 背景/圆角/阴影/遮罩/拖拽条等承载外观由宿主弹层提供, 本组件不绘制。
 * 显隐由宿主按 @Param attachMenuOpen 挂载/卸载; 收起经 onClose / onPick 上抛由
 * 宿主复位 — 程序化关闭 (onPick 置 false) 先于组件卸载, 用户经宿主弹层收起时
 * 宿主按 attachMenuOpen 现值同步, 二次打开无残留 (契约 §3 #10)。
 *
 * props: (与 TGComposePanel 接线保持兼容, 调用方无需改动)
 * - showLocation / locLat / locLng: 位置输入区 (受控, 同原 TGAttachButton)
 * - onPick(type): 菜单项选择 ('album'|'file'|'camera'|'poll'|'contact'|'location'|'format')
 * - onPaste / onPasteError: PasteButton 粘贴结果
 * - onLatChange / onLngChange / onSendLocation: 位置输入
 * - onClose: 保留兼容 (收起同步由宿主按 attachMenuOpen 现值判定处理, 本组件不再调用)
 *
 * 布局: 根为内容体 Scroll — 宽 100% 自适应, 高上限 320vp, 内容超出滚动可达
 * (7 项菜单 266vp + PasteButton 40vp ≈ 310vp; 位置输入区展开 +46 时滚动可达)。
 */
import { TGAttachMenu } from './TGAttachMenu';
import { rs } from '@tgoh/core';

@ComponentV2
export struct TGAttachMenuLayer {

  @Param showLocation: boolean = false;
  @Param locLat: string = '';
  @Param locLng: string = '';
  @Param onPick: (type: string) => void = () => {};
  @Param onPaste: () => void = () => {};
  @Param onPasteError: () => void = () => {};
  @Param onLatChange: (v: string) => void = () => {};
  @Param onLngChange: (v: string) => void = () => {};
  @Param onSendLocation: () => void = () => {};
  @Param onClose: () => void = () => {};

  build() {
    // 附件菜单内容体: 菜单 7 项 + PasteButton 免权限粘贴 + 位置输入区 (纯内容, 不自绘
    // 背景/遮罩 — 背景/圆角/阴影/拖拽条由宿主承载层 (Sheet/浮层容器) 提供; 高上限 320vp,
    // 超出 (位置输入区展开) 时滚动可达)
    Scroll() {
      Column() {
        // 附件菜单 7 项 → TGAttachMenu
        TGAttachMenu({
          onPick: (type: string): void => {
            this.onPick(type);
          }
        })

        // PasteButton 免权限粘贴 (系统组件点击即临时授权读剪贴板,
        // 规避 READ_PASTEBOARD 受限权限三方应用申请不到的问题)
        PasteButton({
          text: PasteDescription.PASTE,
          icon: PasteIconStyle.LINES,
          buttonType: ButtonType.Normal,
        })
          .width('100%')
          .height(40)
          .onClick((event: ClickEvent, result: PasteButtonOnClickResult) => {
            if (result === PasteButtonOnClickResult.SUCCESS) {
              this.onPaste();
            } else {
              this.onPasteError();
            }
          })

        // 位置输入区 (纬度/经度)
        if (this.showLocation) {
          Row() {
            TextInput({ placeholder: rs('location_lat', '纬度'), text: this.locLat })
              .layoutWeight(1)
              .height(30)
              .fontSize(12)
              .backgroundColor($r('app.color.pc_bg'))
              .borderRadius(6)
              .type(InputType.NUMBER_DECIMAL)
              .onChange((v: string) => { this.onLatChange(v); })
            TextInput({ placeholder: rs('location_lng', '经度'), text: this.locLng })
              .layoutWeight(1)
              .height(30)
              .fontSize(12)
              .backgroundColor($r('app.color.pc_bg'))
              .borderRadius(6)
              .type(InputType.NUMBER_DECIMAL)
              .margin({ left: 6 })
              .onChange((v: string) => { this.onLngChange(v); })
            Text(rs('send', '发送'))
              .fontSize(13)
              .fontColor($r('app.color.pc_selected_text'))
              .backgroundColor($r('app.color.pc_accent'))
              .borderRadius(6)
              .padding({ left: 10, right: 10, top: 6, bottom: 6 })
              .margin({ left: 6 })
              .onClick(() => { this.onSendLocation(); })
          }
          .width('100%')
          .height(46)
          .padding({ left: 8, right: 8 })
        }
      }
      .width('100%')
      .padding({ top: 4, bottom: 4 })
    }
    .width('100%')
    .constraintSize({ maxHeight: 320 })
    .scrollBar(BarState.Off)
  }
}

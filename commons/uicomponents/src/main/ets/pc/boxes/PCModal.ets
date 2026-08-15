import { rs } from '@tgoh/core';
import { PCIconButton } from '../ui/PCIconButton';

/**
 * PC 风通用模态框 (参照 tdesktop boxes/abstract_box)
 * 用法: PCModal({ title, onClose, content: this.xxxBuilder, dismissible: true })
 *
 * 设计决策 (spec 10.1/10.4): 自绘全屏 Stack 模态为既有稳定方案 — 支持多浮层叠加
 * (弹窗上再叠弹窗) 与统一遮罩/动画/键盘处理; spec 10.1 的 bindSheet(CENTER) 居中弹窗
 * 为移动端推荐路径, PC 端沿用自绘, 后续轮次勿按 bindSheet 误判改造。
 * 键盘: Esc 关闭由组件内 onKeyEvent 处理 (挂载即抢焦点, 见 requestRootFocus);
 * 系统返回键走页面 onBackPress, 组件层无法拦截, 父级页面需自行接入。
 *
 * dismissible (默认 true): false 时为强制决策框 (服务条款等, tdesktop forced box 语义) —
 *   遮罩点击不关、Esc 消费但不关、无 ✕ 按钮; 系统返回键 (手机/2in1 手势/物理返回) 属
 *   页面级 onBackPress, 组件层拦不住, 父级页面需自行消费 (见 LoginScreen.backCb)。
 */
@ComponentV2
export struct PCModal {

  @Param title: string = '';
  @Param modalWidth: number = 480;
  /** 是否允许非决策途径关闭 (遮罩点击 / Esc / ✕)。false = 强制框, 只能由内容区按钮决策关闭 */
  @Param dismissible: boolean = true;
  @Param onClose: () => void = () => {};
  @BuilderParam content: () => void = this.emptyBuilder;

  @Builder
  emptyBuilder() {
  }

  /** 挂载后请求键盘焦点 (接收 Esc; focusControl.requestFocus 已废弃, 改用 UIContext
   *  焦点控制器; 被弹窗抢占/失败时延迟重试兜底, 同 MediaViewer 做法) */
  private requestRootFocus() {
    try {
      this.getUIContext().getFocusController().requestFocus('pcModalRoot');
    } catch (e) {
      setTimeout(() => {
        try {
          this.getUIContext().getFocusController().requestFocus('pcModalRoot');
        } catch (e2) {
          // 仍失败则放弃 (Esc 仍可在用户点击模态后经 focusOnTouch 获焦生效)
        }
      }, 200);
    }
  }

  build() {
    Stack() {
      // 遮罩 (点击关闭; dismissible=false 强制框点击无效, 防误关服务条款等决策框)
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor($r('app.color.pc_overlay'))
        .onClick(() => {
          if (this.dismissible) {
            this.onClose();
          }
        })
        // 进出场动画: 遮罩 180ms 淡入 (spec 16.2.3); TransitionEffect 在父级 if
        // 挂载/卸载时自动播放入场/退场, 无需手动 animateTo;
        // 陷阱: 多层浮层嵌套时父层转场时长需≥子层 (kit-arkui.md §5.5)
        .transition(TransitionEffect.OPACITY.animation({ duration: 180, curve: Curve.EaseOut }))

      // 卡片 (宽度自适应: 平板 480 封顶, 手机窄屏收缩到 92% 屏幕宽; 高度 ≤90% 防矮窗口溢出)
      Column() {
        Row() {
          Text(this.title)
            .fontSize(16)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.pc_text'))
            // 长标题防溢出: 单行省略, 否则 Text 按完整宽度测量会把 Blank/关闭按钮挤出标题栏
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          Blank()
          // 关闭按钮: 复用 PCIconButton 统一 hover 圆底/按压反馈/无障碍标签 (替代手写 Text);
          // dismissible=false 强制框无 ✕ (tdesktop noCloseBtn 语义), 只能经内容区按钮决策
          if (this.dismissible) {
            PCIconButton({
              icon: '✕',
              tip: rs('close', '关闭'),
              btnSize: 32,
              action: () => {
                this.onClose();
              }
            })
          }
        }
        .width('100%')
        .height(52)
        .padding({ left: 20, right: 12 })

        Divider().color($r('app.color.pc_divider'))

        // 内容区: 卡片封顶 90% 高时内部滚动 (同 ChatEditPanel 模式)
        Scroll() {
          this.content()
        }
        .width('100%')
        .layoutWeight(1)
        .scrollBar(BarState.Off)
      }
      .width('92%')
      .constraintSize({ maxWidth: this.modalWidth, maxHeight: '90%' })
      // 拦截点击穿透: 标题栏/空白处点击不落到底层遮罩误关弹窗。
      // 用 BlockHierarchy (API 20+, 自身+子节点都响应, 仅阻止兄弟/父级) —
      // 不用 Block: Block 会阻塞子节点触摸测试 → 弹窗内按钮全不可点
      .hitTestBehavior(HitTestMode.BLOCK_HIERARCHY)
      .borderRadius(12)
      // 弹窗卡片毛玻璃: 半透明底 pc_header_glass + COMPONENT_REGULAR 模糊
      .backgroundColor($r('app.color.pc_header_glass'))
      // backgroundBlurStyle: 官方语义 — 背景模糊样式 (COMPONENT_REGULAR=组件级模糊);
      // 性能: 大面积模糊为 GPU 密集操作, 弹窗/覆盖层内避免多层叠加模糊 (kit-arkui.md §5)
      .backgroundBlurStyle(BlurStyle.COMPONENT_REGULAR)
      .shadow({ radius: 32, color: $r('app.color.pc_shadow'), offsetY: 8 })
      // 卡片进出场动画: 300ms 中心缩放 + 淡入 (spec 16.2.3), 与遮罩 180ms 组合出
      // "遮罩先淡入、卡片再缩放浮现"层次; 退场同步反向 (遮罩先隐 120ms 属可接受错位)
      .transition(TransitionEffect.scale({ x: 0.92, y: 0.92 }).combine(TransitionEffect.OPACITY).animation({ duration: 300, curve: Curve.EaseOut }))
    }
    .width('100%')
    .height('100%')
    .id('pcModalRoot')
    // 键盘关闭路径 (spec 19.2): 模态可获焦 + 点击任意区域即获焦 (focusOnTouch),
    // 防焦点未到手时 Esc 冒泡到 MainWindow 全局快捷键层误触发 (同 MediaViewer 做法);
    // 单实例假设: 全仓使用方均单模态挂载, 固定 id 无冲突
    .focusable(true)
    .focusOnTouch(true)
    .onKeyEvent((event: KeyEvent): boolean => {
      // Esc: 仅响应 Down 防长按重复触发; keyCode 2070=KEY_ESCAPE, 与
      // MainWindowShortcuts(KEY_ESC=2070)/MediaViewer 同写法, 免引入 @kit.InputKit。
      // dismissible=false 强制框: 消费 Esc 但不关闭 (防冒泡到 MainWindow 全局快捷键层),
      // 系统返回键属页面级 onBackPress, 由父级页面自行消费 (见文件头注释)
      if (event.type === KeyType.Down && event.keyCode === 2070) {
        if (this.dismissible) {
          this.onClose();
        }
        return true;
      }
      return false;
    })
    .onAppear(() => {
      this.requestRootFocus();
    })
    // 无障碍 (对话框语义): accessibilityGroup(true) 把整模态合并为单个可聚焦组,
    // 防读屏焦点落入背景内容; accessibilityRole(DIALOG) 让读屏播报"对话框";
    // 进入组后双击可逐项浏览组内子节点 (含关闭按钮)
    .accessibilityGroup(true)
    .accessibilityRole(AccessibilityRoleType.DIALOG)
  }
}

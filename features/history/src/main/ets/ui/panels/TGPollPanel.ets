import { rs } from '@tgoh/core';
/**
 * 投票创建面板 (从 Composer.pollPanel 抽出)
 *
 * 职责: 创建投票的模态浮层 (问题 + 选项列表 + 匿名/多选/测验开关 + 发送)。
 * 纯展示组件 —— 全部状态受控于父级 (TGPollComposer 持有 poll* 状态),
 * 变更经回调上抛, 与 sendPollNow / addPollOption / removePollOption 解耦。
 * 遮罩与弹层定位由 TGPollComposer 的 bindSheet (窗口级 Sheet) 承载, 本组件仅渲染卡片本体。
 *
 * props:
 * - question / options / anonymous / multiple / quiz / explanation / correctIdxs / sending: 受控状态
 * - onQuestionChange / onOptionChange(idx,v) / onAddOption / onRemoveOption(idx)
 * - onAnonymousChange / onMultipleChange / onQuizChange(on) / onExplanationChange
 * - onPickCorrectsChange(idxs) / onSubmit
 *
 * 缩放行为: 卡片宽 90% 上限 420vp; 高度上限 520vp (固定值 — 百分比 maxHeight 在
 * 内容自适应父容器中解析不定、0 高容器恒 0, 契约 §3 #4 / §6.1 #6; Sheet 内整体滚动
 * 由 TGPollComposer 外层 Scroll 兜底); 内容超限时内部 Scroll 滚动
 * (手机键盘弹起场景: 标题/问题框/发送按钮均可滚达, 不溢出屏幕顶)。
 */
@ComponentV2
export struct TGPollPanel {

  @Param question: string = '';
  @Param options: string[] = [];
  @Param anonymous: boolean = true;
  @Param multiple: boolean = false;
  @Param quiz: boolean = false;
  @Param explanation: string = '';
  @Param correctIdxs: number[] = [];
  /** 发送中 (父级异步发送未落定, 禁用发送按钮防连点) */
  @Param sending: boolean = false;
  /** 定时发送标记 (16-17: 已选定时时间时按钮加 ⏰ 前缀, 与 ForwardPanel 转发按钮同款) */
  @Param scheduled: boolean = false;
  @Param onQuestionChange: (v: string) => void = () => {};
  @Param onOptionChange: (idx: number, v: string) => void = () => {};
  @Param onAddOption: () => void = () => {};
  @Param onRemoveOption: (idx: number) => void = () => {};
  @Param onAnonymousChange: (v: boolean) => void = () => {};
  @Param onMultipleChange: (v: boolean) => void = () => {};
  @Param onQuizChange: (v: boolean) => void = () => {};
  @Param onExplanationChange: (v: string) => void = () => {};
  @Param onPickCorrectsChange: (idxs: number[]) => void = () => {};
  @Param onSubmit: () => void = () => {};

  /** 选项行稳定 key (ForEach keyGenerator 禁 index — 契约 §2.1.D / REFERENCE §6.1 #11):
   *  选项为可重复/可空的字符串, 无业务 id 可取, 故按槽位生成稳定 key —— 不随文本变化
   *  (否则每键入一个字符 key 即变、ForEach 重建行丢焦点), 增删/交换时随数据同步
   *  (焦点跟随被移动的选项行)。 */
  @Local optionKeys: string[] = [];
  /** 槽位 key 自增计数 (组件实例生命周期内唯一) */
  private nextOptionKeyId: number = 0;

  /** 选项数组外部变化 (父级增删/重置) → 对齐 optionKeys: 长度增追加新 key, 减则截断兜底;
   *  本组件内增删/交换已由 removeOptionAt / swapOptions 显式同步, 此处仅兜底外部变更 */
  @Monitor('options')
  private onOptionsChanged(): void {
    this.reconcileOptionKeys();
  }

  private reconcileOptionKeys(): void {
    while (this.optionKeys.length < this.options.length) {
      this.optionKeys.push('poll_opt_' + (this.nextOptionKeyId++));
    }
    if (this.optionKeys.length > this.options.length) {
      this.optionKeys.splice(this.options.length);
    }
  }

  aboutToAppear(): void {
    this.reconcileOptionKeys();
  }

  /** 删除选项: 先移除该槽位 key 再转发父级 (其余行 key 不变 → 组件实例与焦点不串位) */
  private removeOptionAt(idx: number): void {
    if (idx >= 0 && idx < this.optionKeys.length) {
      this.optionKeys.splice(idx, 1);
    }
    this.onRemoveOption(idx);
  }

  /** 选项上移: 与前一选项交换 (首行不可用) */
  private moveOptionUp(idx: number): void {
    if (idx <= 0) return;
    this.swapOptions(idx, idx - 1);
  }

  /** 选项下移: 与后一选项交换 (末行不可用) */
  private moveOptionDown(idx: number): void {
    if (idx >= this.options.length - 1) return;
    this.swapOptions(idx, idx + 1);
  }

  /**
   * 交换两个选项值: 父级仅暴露逐项写回调, 两次 onOptionChange 组合等价一次交换;
   * 测验模式下正确答案索引集合随选项移动同步修正 (16-16: 数组多选正确项, 经
   * onPickCorrectsChange 上抛新集合, 父级不感知重排; 交换后排序保持严格递增,
   * 对齐 TDLib check_quiz_correct_option_ids 要求)。
   */
  private swapOptions(a: number, b: number): void {
    const va = this.options[a];
    const vb = this.options[b];
    this.onOptionChange(a, vb);
    this.onOptionChange(b, va);
    // 槽位 key 随内容交换 (上移/下移后焦点跟随被移动的选项行; 对齐异常时先补齐)
    if (this.optionKeys.length !== this.options.length) {
      this.reconcileOptionKeys();
    }
    if (this.optionKeys.length === this.options.length) {
      const k = this.optionKeys[a];
      this.optionKeys[a] = this.optionKeys[b];
      this.optionKeys[b] = k;
    }
    const arr = this.correctIdxs.slice();
    const hasA = arr.indexOf(a) >= 0;
    const hasB = arr.indexOf(b) >= 0;
    if (hasA && !hasB) {
      arr[arr.indexOf(a)] = b;
      this.onPickCorrectsChange(arr.sort((x: number, y: number): number => x - y));
    } else if (hasB && !hasA) {
      arr[arr.indexOf(b)] = a;
      this.onPickCorrectsChange(arr.sort((x: number, y: number): number => x - y));
    }
    // 都含/都不含: 集合不变 (正确项内容互换, 索引集合无需修正)
  }

  build() {
    Column() {
      Scroll() {
        Column() {
          Text(rs('pollpanel_create', '创建投票'))
            .fontSize(16)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.pc_text'))
            .margin({ bottom: 14 })

          TextInput({ placeholder: rs('pollpanel_question', '投票问题'), text: this.question })
            .width('100%')
            .height(40)
            .fontSize(14)
            .maxLength(255)
            .backgroundColor($r('app.color.pc_input_bg'))
            .borderRadius(8)
            .onChange((v: string) => { this.onQuestionChange(v); })

          // 选项列表
          ForEach(this.options, (opt: string, idx: number) => {
            Row() {
              // 测验模式下每个选项前加正确项勾选标记 (☑/☐, 点击切换; 16-16: 支持多正确项,
              // 集合升序维护 — TDLib correct_option_ids 要求严格递增)
              if (this.quiz) {
                Text(this.correctIdxs.indexOf(idx) >= 0 ? '☑' : '☐')
                  .fontSize(14)
                  .width(32)
                  .textAlign(TextAlign.Center)
                  .fontColor(this.correctIdxs.indexOf(idx) >= 0 ? $r('app.color.pc_accent') : $r('app.color.pc_text_secondary'))
                  .onClick(() => {
                    const arr = this.correctIdxs.slice();
                    const pos = arr.indexOf(idx);
                    if (pos >= 0) {
                      arr.splice(pos, 1);
                    } else {
                      arr.push(idx);
                      arr.sort((x: number, y: number): number => x - y);
                    }
                    this.onPickCorrectsChange(arr);
                  })
                  .accessibilityText(rs('pollpanel_mark_correct', '标记正确答案'))
              }
              TextInput({ placeholder: rs('pollpanel_options', '选项 ') + (idx + 1), text: opt })
                .layoutWeight(1)
                .height(38)
                .fontSize(14)
                .maxLength(100)
                .backgroundColor($r('app.color.pc_input_bg'))
                .borderRadius(8)
                .onChange((v: string) => {
                  this.onOptionChange(idx, v);
                })
              // 上移/下移 (首行/末行置灰禁用)
              Text('▲')
                .fontSize(12)
                .fontColor($r('app.color.pc_text_secondary'))
                .width(28)
                .textAlign(TextAlign.Center)
                .enabled(idx > 0)
                .opacity(idx > 0 ? 1 : 0.3)
                .onClick(() => { this.moveOptionUp(idx); })
                .accessibilityText(rs('pollpanel_option_up', '选项上移'))
              Text('▼')
                .fontSize(12)
                .fontColor($r('app.color.pc_text_secondary'))
                .width(28)
                .textAlign(TextAlign.Center)
                .enabled(idx < this.options.length - 1)
                .opacity(idx < this.options.length - 1 ? 1 : 0.3)
                .onClick(() => { this.moveOptionDown(idx); })
                .accessibilityText(rs('pollpanel_option_down', '选项下移'))
              Text('✕')
                .fontSize(14)
                .fontColor($r('app.color.pc_text_secondary'))
                .width(32)
                .textAlign(TextAlign.Center)
                .onClick(() => { this.removeOptionAt(idx); })
                .accessibilityText(rs('pollpanel_option_delete', '删除选项'))
            }
            .width('100%')
            .margin({ top: 8 })
          }, (opt: string, idx: number) =>
            idx < this.optionKeys.length ? this.optionKeys[idx] : 'poll_opt_fb_' + idx)

          Text(rs('poll_add_option', '+ 添加选项'))
            .fontSize(13)
            .fontColor($r('app.color.pc_accent'))
            .margin({ top: 10 })
            .onClick(() => { this.onAddOption(); })

          // 匿名/多选
          Row() {
            Text(rs('pollpanel_anonymous', '匿名投票')).fontSize(14).fontColor($r('app.color.pc_text')).layoutWeight(1)
            Toggle({ type: ToggleType.Switch, isOn: this.anonymous })
              .onChange((on: boolean) => { this.onAnonymousChange(on); })
          }
          .width('100%')
          .margin({ top: 14 })

          Row() {
            Text(rs('pollpanel_multiple', '允许多选')).fontSize(14).fontColor($r('app.color.pc_text')).layoutWeight(1)
            Toggle({ type: ToggleType.Switch, isOn: this.multiple })
              .onChange((on: boolean) => { this.onMultipleChange(on); })
          }
          .width('100%')
          .margin({ top: 8 })

          // 测验模式开关 (开启后显示说明输入框 + 选项单选标记; 测验不支持多选)
          Row() {
            Text(rs('pollpanel_quiz', '测验模式')).fontSize(14).fontColor($r('app.color.pc_text')).layoutWeight(1)
            Toggle({ type: ToggleType.Switch, isOn: this.quiz })
              .onChange((on: boolean) => { this.onQuizChange(on); })
          }
          .width('100%')
          .margin({ top: 8 })

          if (this.quiz) {
            // 测验说明 (可选, 随 inputPollTypeQuiz.explanation 发送)
            TextInput({ placeholder: rs('pollpanel_description_opt', '说明（可选）'), text: this.explanation })
              .width('100%')
              .height(40)
              .fontSize(14)
              .maxLength(200)
              .backgroundColor($r('app.color.pc_input_bg'))
              .borderRadius(8)
              .margin({ top: 8 })
              .onChange((v: string) => { this.onExplanationChange(v); })
            Text(rs('pollpanel_mark_hint', '点击选项前的 ☑ 勾选正确答案（可多选）'))
              .fontSize(11)
              .fontColor($r('app.color.pc_text_hint'))
              .width('100%')
              .margin({ top: 6 })
          }

          Button((this.scheduled ? '⏰ ' : '') + (this.sending ? rs('sending', '发送中…') : rs('pollpanel_send', '发送投票')))
            .width('100%')
            .height(40)
            .margin({ top: 16 })
            .backgroundColor($r('app.color.pc_accent'))
            .fontSize(14)
            .enabled(!this.sending)
            .onClick(() => { this.onSubmit(); })
        }
        .width('100%')
      }
      .width('100%')
      .scrollBar(BarState.Off)
    }
    .width('90%')
    .constraintSize({ maxWidth: 420, maxHeight: 520 })
    .padding(20)
    .backgroundColor($r('app.color.pc_header'))
    .borderRadius(12)
  }
}

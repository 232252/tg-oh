import { TGKeyboardButton } from '@tgoh/core';

/**
 * 键盘按钮组 (bot 消息 reply_markup, 双模式共存):
 * - 内联键盘 (replyMarkupInlineKeyboard, td_api.h:28010): 按钮 kind 为
 *   callback/url/switch/webapp/buy/game 等, 点击由调用方路由 (handleKeyboardButton)。
 * - 回复键盘 (replyMarkupShowKeyboard, td_api.h:27988): 按钮为 keyboardButtonTypeText
 *   (td_api.h:16919), 数据层映射为 kind='text', 点击=发送按钮文本 (调用方处理)。
 * 从 MessageRow 抽出, 纯展示组件, 无业务逻辑。
 * props: rows (按钮行) / lockPrefix (本消息锁前缀, 23-2b) / onButtonClick (按钮点击回调, 由调用方按 kind 路由)。
 * 按钮样式按 kind 分流: text 走回复键盘样式 (浅色块+常规文字色+细边框, tdesktop BotKeyboardView
 * 白底黑字近似), 其余保持内联键盘样式 (accent 文字)。契约与拆分前一致, 零调用方改动。
 * 23-2b: callback 按钮 in-flight 期间 (getCallbackQueryAnswer 未回), 本组件经共享锁注册表
 * (下方 callbackLock*) 订阅驱动按钮 loading 视觉: 12vp 转圈 + 文字置灰, 点击忽略。
 */

// ==================== 23-2b: callback in-flight 锁注册表 (跨组件共享 store) ====================

/**
 * callback 按钮 in-flight 锁键集合 (key = dialogId:messageId:data, 同一按钮唯一)。
 * R11 §4.1 决策落地: 按钮级 loading 需把 busy 键集合提升到共享 store — 锁 Set 原在
 * MessageRowContent 模块级 (无状态 @Builder 无法感知异步完成以驱动 UI), 现迁至本组件文件:
 * - 锁语义 (has/add/delete) 由 MessageRowContent.handleKeyboardButton 调用 (防连点, 键契约不变);
 * - 视觉态由本组件 @State 订阅刷新 (消息行 @Reusable 复用会销毁重建非复用子组件,
 *   aboutToAppear/Disappear 成对订阅/退订, 无泄漏)。
 * 经 features/history Index.ets export * 透出模块公共面, callback 前缀命名不与既有符号冲突。
 */
const callbackLockKeys: Set<string> = new Set();
/** 锁变更订阅者 (各 TGInlineKeyboard 实例的 syncPending; 通知后各自按 lockPrefix 过滤) */
const callbackLockSubs: Set<() => void> = new Set();

/** 查询锁 (handleKeyboardButton 防连点: 锁存在期间同按钮重复点击直接忽略) */
export function callbackLockHas(key: string): boolean {
  return callbackLockKeys.has(key);
}

/** 加锁并通知 UI 刷新按钮 loading 视觉 (请求发出时调用) */
export function callbackLockAdd(key: string): void {
  callbackLockKeys.add(key);
  notifyCallbackLockChanged();
}

/** 解锁并通知 UI 解除按钮 loading 视觉 (请求完成/失败 finally 调用) */
export function callbackLockDelete(key: string): void {
  callbackLockKeys.delete(key);
  notifyCallbackLockChanged();
}

/** 订阅锁变更 (返回退订函数; 组件 aboutToDisappear 调用防泄漏) */
export function subscribeCallbackLock(sub: () => void): () => void {
  callbackLockSubs.add(sub);
  return (): void => { callbackLockSubs.delete(sub); };
}

/** 通知全部订阅者 (各订阅者自行按 lockPrefix 过滤) */
function notifyCallbackLockChanged(): void {
  for (const sub of callbackLockSubs) {
    sub();
  }
}

@ComponentV2
export struct TGInlineKeyboard {
  @Param rows: TGKeyboardButton[][] = [];
  /** 本键盘所在消息的锁前缀 (dialogId:messageId:), 与按钮 data 拼接成 in-flight 键 (23-2b) */
  @Param lockPrefix: string = '';
  @Param onButtonClick: (btn: TGKeyboardButton) => void = () => {};
  /** 23-2b: 本消息进行中的 callback 请求键 (订阅锁注册表刷新; 驱动按钮 loading 视觉) */
  @Local pendingKeys: Set<string> = new Set();
  /** 锁订阅退订函数 (aboutToDisappear 调用; undefined=未订阅) */
  private unsubscribeLock: (() => void) | undefined = undefined;

  aboutToAppear(): void {
    // 初始同步 (复用重建后可能已有 in-flight 请求) + 订阅后续变更
    this.syncPending();
    this.unsubscribeLock = subscribeCallbackLock(() => { this.syncPending(); });
  }

  aboutToDisappear(): void {
    if (this.unsubscribeLock !== undefined) {
      this.unsubscribeLock();
      this.unsubscribeLock = undefined;
    }
  }

  /** 按钮是否 in-flight loading (callback 请求进行中; build 内取用, 见 ForEach 渲染) */
  private isPending(btn: TGKeyboardButton): boolean {
    return btn.kind === 'callback' && this.pendingKeys.has(this.lockPrefix + btn.data);
  }

  /** 同步本键盘 pending 键 (仅保留本消息前缀; @State 赋值驱动 UI 刷新; 内容无变化不触发) */
  private syncPending(): void {
    const next: Set<string> = new Set();
    if (this.lockPrefix.length > 0) {
      for (const k of callbackLockKeys) {
        if (k.startsWith(this.lockPrefix)) {
          next.add(k);
        }
      }
    }
    if (this.pendingKeys.size === next.size) {
      let same: boolean = true;
      for (const k of next) {
        if (!this.pendingKeys.has(k)) {
          same = false;
          break;
        }
      }
      if (same) {
        return;
      }
    }
    this.pendingKeys = next;
  }

  build() {
    Column() {
      ForEach(this.rows, (row: TGKeyboardButton[], ri: number) => {
        Row() {
          ForEach(row, (btn: TGKeyboardButton, bi: number) => {
            // 23-2b: callback 按钮 in-flight → loading 视觉 (转圈 + 文字置灰; 点击忽略由锁兜底);
            // build 内禁局部变量 → 经方法取用 (Only UI component syntax)
            Row({ space: this.isPending(btn) ? 4 : 0 }) {
              if (this.isPending(btn)) {
                // 转圈指示 (12vp; 灰系与置灰文字同视觉层级)
                LoadingProgress()
                  .width(12)
                  .height(12)
                  .color($r('app.color.pc_text_hint'))
              }
              Text(btn.text)
                .fontSize(12)
                .fontColor(this.isPending(btn) ? $r('app.color.pc_text_hint') : (btn.kind === 'text' ? $r('app.color.pc_text') : $r('app.color.pc_accent')))
                .textAlign(TextAlign.Center)
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                // 限宽封顶保留省略号语义 (Row 内 Text 不受父级约束, 超长按钮文本不溢出)
                .constraintSize({ maxWidth: '100%' })
            }
            .layoutWeight(1)
            .justifyContent(FlexAlign.Center)
            .padding({ top: 6, bottom: 6, left: 4, right: 4 })
            // 触达区下限 (原仅约 30vp, 手指易点空)
            .constraintSize({ minHeight: 36 })
            .borderRadius(6)
            .backgroundColor($r('app.color.pc_hover'))
            // 回复键盘按钮补 1vp 细边框 (pc_divider) 区分于内联键盘按钮 (tdesktop 同款视觉)
            .border(btn.kind === 'text' ? { width: 1, color: $r('app.color.pc_divider') } : { width: 0 })
            .margin({ left: bi > 0 ? 3 : 0 })
            .onClick(() => {
              // 23-2b: pending 期间忽略点击 (正确性由调用方 in-flight 锁兜底, 此处防无效回调)
              if (this.isPending(btn)) return;
              this.onButtonClick(btn);
            })
          }, (btn: TGKeyboardButton, bi: number) => String(ri) + '_' + String(bi) + btn.text)
        }
        .width('100%')
        .margin({ top: ri > 0 ? 3 : 0 })
      }, (row: TGKeyboardButton[], ri: number) => 'r' + String(ri) + '_' + String(row.length))
    }
    .width('100%')
    .margin({ top: 4 })
  }
}

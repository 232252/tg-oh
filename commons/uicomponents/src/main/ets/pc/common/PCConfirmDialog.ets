/**
 * 通用二次确认对话框 (await 用户选择, resolve true=确认; 取消/点遮罩/返回键=false)。
 * 用 promptAction.showDialog (Promise 化): 点外取消/遮罩/back 关闭走 .catch → 按取消处理,
 * 不再悬挂 (UIContext.showAlertDialog 无 Promise 兜底, 点遮罩时按钮 action 不触发)。
 * 抽取自 WallpaperPanel/UserProfilePanel/TGFileBubble 的同款私有实现 (变体 A);
 * TransferOwnershipPanel/ReactionListPanel 的 showAlertDialog Callback 变体 (变体 B) 单独保留。
 */
import { promptAction, UIContext } from '@kit.ArkUI';

/** 缺省取消按钮文案: 资源 'cancel' 优先 (entry base/en_US 已入库), 缺失回退中文, 与组件 rs() 同款兜底 */
function cancelLabel(ui: UIContext): string {
  try {
    const host = ui.getHostContext();
    if (host) {
      // getStringByNameSync: 官方语义 — 资源管理器同步取串 (主线程可用), key 缺失抛异常 →
      // 下方 catch 回退中文字面量; 与 core ResText.rs 同款兜底 (kit-arkui.md §4.3)
      return host.resourceManager.getStringByNameSync('cancel');
    }
  } catch (e) {
    // 资源缺失回退中文字面量
  }
  return '取消';
}

/** 确认框选项 (cancelText 缺省『取消』; danger 控制确认按钮颜色, 缺省红字与既有调用一致) */
export interface ConfirmDialogOptions {
  /** 对话框标题 */
  title: string;
  /** 对话框正文 */
  message: string;
  /** 确认按钮文案 */
  confirmText: string;
  /** 取消按钮文案 (缺省『取消』) */
  cancelText?: string;
  /** 确认按钮是否红色 (破坏性操作; 缺省 true) */
  danger?: boolean;
}

/** 通用确认框: 确认 → true; 取消/点遮罩/返回键 → false */
export function showConfirmDialog(ui: UIContext, options: ConfirmDialogOptions): Promise<boolean> {
  return new Promise<boolean>((resolve: (v: boolean) => void) => {
    // getPromptAction(): 官方语义 — UIContext 上下文内弹窗入口 (组件绑定上下文, 优于模块级
    // promptAction 全局入口, kit-arkui.md §4.3); showDialog Promise 化: 点遮罩/返回键
    // 关闭不 resolve 而走 .catch → 按取消处理, 不会悬挂
    ui.getPromptAction().showDialog({
      title: options.title,
      message: options.message,
      buttons: [
        { text: options.cancelText ?? cancelLabel(ui), color: $r('app.color.pc_text_secondary') },
        { text: options.confirmText, color: (options.danger ?? true) ? $r('app.color.pc_red') : $r('app.color.pc_accent') },
      ],
    }).then((res: promptAction.ShowDialogSuccessResponse) => {
      // ShowDialogSuccessResponse.index: 官方语义 — 被点击按钮在 buttons 数组中的下标 (0 起);
      // 本组件约定 buttons=[取消, 确认] → index===1 即确认
      resolve(res.index === 1);
    }).catch(() => {
      // 点外取消/遮罩/返回键: 按取消处理
      resolve(false);
    });
  });
}

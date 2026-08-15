import { TDLibService } from '../../network/TDLibService';
import { rs } from '../../service/ResText';
import { Logger } from '../../system/Logger';
// @kit.ArkUI promptAction: 举报流程 UI 交互 (showToast/自定义弹窗/操作菜单);
// UIContext 由宿主面板传入 — 组件内取绑定上下文优于全局 promptAction (kit-arkui.md §4 陷阱3)
import { promptAction, UIContext } from '@kit.ArkUI';

const L: Logger = Logger.module('ReportFlow');

/**
 * 举报流程宿主钩子 (可选注入, 39-7 收敛: HistoryActions 等消息级流程以钩子接管
 * Text/Messages 分支交互, 向导默认行为见 handleReportResult 内分支)
 */
export interface ReportFlowHooks {
  /** TextRequired: 请求补充说明文本 (option_id 为 bytes base64 串; is_optional=true 时文本可空,
   *   td_api.h:28071-28072)。未注入: 走 core 内 openCustomDialog 弹窗 (向导默认) */
  onTextRequired?: (optionId: string, isOptional: boolean) => void;
  /** MessagesRequired: 请求选择多条消息 (宿主进入多选, 选中后以 message_ids 二次提交)。
   *  未注入: 仅 toast 提示 (向导默认, 无多选能力面板的降级) */
  onMessagesRequired?: (chatId: number) => void;
}

/** 当前举报补充说明弹窗 id (一次仅一个; openCustomDialog 异步返回后写入, 供 closeCustomDialog 关闭) */
let reportTextDialogId: number = 0;
/** 弹窗输入框内容 (TextArea onChange 实时写入; 开窗前复位, 关闭后清空) */
let reportTextInput: string = '';

/** 举报补充说明弹窗参数 (单对象收敛: @Builder 按引用传递要求恰好一个参数, 对齐 MessageRowContent Request* 弹窗模式) */
class ReportTextDialogParams {
  isOptional: boolean = false;  // 补充说明是否可选填 (reportChatResultTextRequired.is_optional, td_api.h:28072)
  onSubmit: (text: string) => void = () => {};
  onCancel: () => void = () => {};
}

/** 关闭举报补充说明弹窗 (openCustomDialog 异步返回前 id=0 静默跳过; 关闭后置 0 防重复关闭报错。
 *  点遮罩关闭 (autoCancel) 后弹窗已销毁但 id 残留 — 下次打开被新 id 覆盖, 无副作用) */
function closeReportTextDialog(ui: UIContext): void {
  if (reportTextDialogId > 0) {
    try {
      ui.getPromptAction().closeCustomDialog(reportTextDialogId); // 12+: 同步关闭自定义弹窗 (兼容基线 API 22)
    } catch (e) {
      // 弹窗已销毁/关闭: 静默
    }
    reportTextDialogId = 0;
  }
}

/**
 * 举报补充说明弹窗内容 (TextArea + 取消/提交; 对齐 HistoryPanel 侧 TGReportTextModal 布局)。
 * 颜色说明: 卡片/文字走 core pc_bg/pc_text (base+dark 双主题); 输入面与次级按钮 core 无
 * pc_input_bg 键 (该键在 uicomponents, core 不可反向依赖), 以 pc_bg + pc_text_hint 描边替代填充。
 */
@Builder
function reportTextDialogContent(p: ReportTextDialogParams) {
  Column() {
    Text(rs('report_text_title', '举报补充说明'))
      .fontSize(16)
      .fontWeight(FontWeight.Bold)
      .fontColor($r('app.color.pc_text'))
      .margin({ bottom: 12 })

    TextArea({ text: reportTextInput, placeholder: p.isOptional ? rs('report_text_hint_optional', '请描述举报原因（可不填）...') : rs('report_text_hint', '请描述举报原因...') })
      .fontSize(14)
      .width('100%')
      .height(120)
      .borderRadius(8)
      .fontColor($r('app.color.pc_text'))
      .placeholderColor($r('app.color.pc_text_hint'))
      .backgroundColor($r('app.color.pc_bg'))
      .border({ width: 1, color: $r('app.color.pc_text_hint') })
      .onChange((v: string) => { reportTextInput = v; })

    Row({ space: 12 }) {
      Button(rs('cancel', '取消'))
        .fontSize(14)
        .height(36)
        .layoutWeight(1)
        .backgroundColor($r('app.color.pc_bg'))
        .border({ width: 1, color: $r('app.color.pc_text_hint') })
        .fontColor($r('app.color.pc_text'))
        .onClick(() => { p.onCancel(); })
      Button(rs('report_text_submit', '提交'))
        .fontSize(14)
        .height(36)
        .layoutWeight(1)
        .backgroundColor($r('app.color.pc_accent'))
        .fontColor(Color.White)
        .onClick(() => { p.onSubmit(reportTextInput); })
    }
    .width('100%')
    .margin({ top: 12 })
  }
  .width(300)
  // 分屏/折叠外屏 (<320vp) 兜底不溢出
  .constraintSize({ maxWidth: '90%' })
  .padding(20)
  .borderRadius(12)
  .backgroundColor($r('app.color.pc_bg'))
  .shadow({ radius: 16, color: 0x40000000, offsetX: 0, offsetY: 4 })
}

/** 举报补充说明输入弹窗 (TextRequired 分支; 提交后带 option_id+文本二次提交, 结果递归走 handleReportResult) */
function openReportTextDialog(td: TDLibService, chatId: number, messageIds: number[], ui: UIContext,
  optionId: string, isOptional: boolean): void {
  reportTextInput = '';
  const p = new ReportTextDialogParams();
  p.isOptional = isOptional;
  p.onSubmit = (text: string): void => {
    const t = text.trim();
    if (t.length === 0 && !isOptional) {
      ui.getPromptAction().showToast({ message: rs('report_text_required', '请输入补充说明') });
      return;  // 必填时留驻弹窗等待输入
    }
    closeReportTextDialog(ui);
    submitReportText(td, chatId, messageIds, ui, optionId, t);
  };
  p.onCancel = (): void => { closeReportTextDialog(ui); };
  ui.getPromptAction().openCustomDialog({ // 12+: 自定义弹窗 (官方示例 builder 箭头内调全局 @Builder 模式)
    builder: (): void => { reportTextDialogContent(p) },
    autoCancel: true,
    width: 340,
    cornerRadius: 14,
  }).then((id: number) => {
    reportTextDialogId = id;
  }).catch(() => {
    // 打开失败 (极少): 静默
  });
}

/** 携带补充说明二次提交 (TextRequired → reportChat 带 option_id+text, tl:15489;
 *  messageIds 供消息级举报透传, 会话级为空数组) */
async function submitReportText(td: TDLibService, chatId: number, messageIds: number[], ui: UIContext,
  optionId: string, text: string): Promise<void> {
  try {
    const r = await td.reportChat(chatId, optionId, messageIds, text);
    await handleReportResult(td, chatId, messageIds, ui, r);
  } catch (e) {
    ui.getPromptAction().showToast({ message: rs('report_failed', '举报失败') });
  }
}

/**
 * 举报原因向导 (独立工具, 供 UserProfilePanel 等面板复用)
 * 首调 reportChat → 服务器下发原因列表 (reportChatResultOptionRequired)
 * → 弹原因列表 → 选中后带原因二次提交 (可递归多级原因), 结果以 toast 提示
 * 四态分派: Ok / OptionRequired / TextRequired / MessagesRequired (与 HistoryActions 举报流程同构收敛)
 */
export async function reportChatWizard(td: TDLibService, chatId: number, ui: UIContext): Promise<void> {
  try {
    const result = await td.reportChat(chatId, '', [], '');
    await handleReportResult(td, chatId, [], ui, result);
  } catch (e) {
    ui.getPromptAction().showToast({ message: rs('report_failed', '举报失败') });
  }
}

/** 处理举报结果四态分派 (Ok / OptionRequired → 原因分页选单 / TextRequired → 补充说明弹窗 /
 *  MessagesRequired → 多选或提示; 39-7 收敛唯一实现, HistoryActions 经 hooks 注入消息级交互) */
export async function handleReportResult(td: TDLibService, chatId: number, messageIds: number[], ui: UIContext,
  r: Record<string, Object>, hooks?: ReportFlowHooks): Promise<void> {
  const t = (r['@type'] as string) ?? '';
  if (t === 'reportChatResultOk') {
    ui.getPromptAction().showToast({ message: rs('reported', '已举报') });
  } else if (t === 'reportChatResultOptionRequired') {
    const options = (r['options'] as Object[]) ?? [];
    const labels: string[] = [];
    for (const o of options) {
      labels.push(String((o as Record<string, Object>)['text'] ?? ''));
    }
    if (labels.length === 0) {
      ui.getPromptAction().showToast({ message: rs('report_failed', '举报失败') });
      return;
    }
    // showActionMenu buttons 为 6 元组: 选项 >5 时每页 5 项 + '更多…' 翻页, 保证全部原因可选
    showReportOptionsMenu(td, chatId, messageIds, ui, options, labels, String(r['title'] ?? rs('report_reason_title', '选择举报原因')));
  } else if (t === 'reportChatResultTextRequired') {
    // 补充说明分支 (td_api.h:28065-28081): option_id 为 base64 串直传, is_optional 控制是否必填;
    // 宿主钩子 (HistoryActions) 注入时走宿主浮层, 否则 core 弹窗兜底 (39-1/39-3; R48-a39: 全局处理器已删)
    const optionId: string = String(r['option_id'] ?? '');
    const isOptional: boolean = (r['is_optional'] as boolean) ?? false;
    if (hooks !== undefined && hooks.onTextRequired !== undefined) {
      hooks.onTextRequired(optionId, isOptional);
    } else {
      openReportTextDialog(td, chatId, messageIds, ui, optionId, isOptional);
    }
  } else if (t === 'reportChatResultMessagesRequired') {
    // 多选分支: 宿主钩子 (HistoryActions) 注入时进入多选待选, 否则 toast 降级提示
    // (R48-a39: 全局处理器注册入口 R28 已删, 会话级无多选能力面板)
    if (hooks !== undefined && hooks.onMessagesRequired !== undefined) {
      hooks.onMessagesRequired(chatId);
    } else {
      ui.getPromptAction().showToast({ message: rs('report_need_multiple', '该会话需要选择多条消息一起举报') });
    }
  } else {
    // 四态之外: 未知 @type (协议演进/异常), 按失败提示 + 日志留痕, 避免误报「已举报」
    L.warn('handleReportResult unknown @type: %{public}s', t);
    ui.getPromptAction().showToast({ message: rs('report_failed', '举报失败') });
  }
}

/** 举报原因分页选单 (showActionMenu 按钮上限 6: 每页最多 5 项 + '更多…' 翻页; 选中后带原因二次提交;
 *  messageIds 透传消息级举报, 会话级为空数组) */
export function showReportOptionsMenu(td: TDLibService, chatId: number, messageIds: number[], ui: UIContext,
  options: Object[], labels: string[], title: string, pageStart: number = 0, hooks?: ReportFlowHooks): void {
  const maxPerPage: number = 5;
  const pageCount: number = Math.min(labels.length - pageStart, maxPerPage);
  const hasMore: boolean = labels.length - pageStart > maxPerPage;
  const reasonBtns: [promptAction.Button, promptAction.Button?, promptAction.Button?, promptAction.Button?, promptAction.Button?, promptAction.Button?] = [
    { text: labels[pageStart], color: $r('app.color.pc_text') },
    pageCount > 1 ? { text: labels[pageStart + 1], color: $r('app.color.pc_text') } : undefined,
    pageCount > 2 ? { text: labels[pageStart + 2], color: $r('app.color.pc_text') } : undefined,
    pageCount > 3 ? { text: labels[pageStart + 3], color: $r('app.color.pc_text') } : undefined,
    pageCount > 4 ? { text: labels[pageStart + 4], color: $r('app.color.pc_text') } : undefined,
    hasMore ? { text: rs('more_ellipsis', '更多…'), color: $r('app.color.pc_accent') } : undefined
  ];
  // 官方语义: showActionMenu 选中返回 index (0 起, 对应 buttons 下标); 点遮罩/返回键取消时
  // reject → 下方 catch 静默 (菜单已关闭无需处理, 与既有取消分支一致)
  ui.getPromptAction().showActionMenu({
    title: title,
    buttons: reasonBtns,
  }).then(async (sel: promptAction.ActionMenuSuccessResponse) => {
    if (sel.index >= 0 && sel.index < pageCount) {
      const opt = options[pageStart + sel.index] as Record<string, Object> | undefined;
      if (opt === undefined) return;
      try {
        const r2 = await td.reportChat(chatId, String(opt['id'] ?? ''), messageIds, '');
        await handleReportResult(td, chatId, messageIds, ui, r2, hooks);
      } catch (e) {
        ui.getPromptAction().showToast({ message: rs('report_failed', '举报失败') });
      }
    } else if (sel.index === 5 && hasMore) {
      // 翻到下一页 (末页无 '更多…' 项)
      showReportOptionsMenu(td, chatId, messageIds, ui, options, labels, title, pageStart + maxPerPage, hooks);
    }
  }).catch(() => {});
}

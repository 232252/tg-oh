import { AppConfig, ChatType, TGDialog, rs } from '@tgoh/core';
import { Dialogs, ChatFacade } from '@tgoh/core';
import { promptAction, UIContext } from '@kit.ArkUI';

/** i18n: 按资源名取文案 (统一走 core ResText.rs: AppContext 注入上下文, 资源缺失回退中文字面量;
 *  ui 可空场景 (TGMuteCustomParams.ui 声明为 UIContext | undefined) 由 core rs 的 catch 兜底同效) */

/** 会话右键/长按菜单参数 (单对象收敛: @Builder 按引用传递要求恰好一个参数;
 *  菜单内只读参数属性, 禁止修改 — API 23 起改属性报错误码 140109) */
export class TGDialogMenuParams {
  dialog: TGDialog = TGDialogMenuParams.blank();
  selectMode: boolean = false;
  inArchive: boolean = false;
  /** 弹出菜单的 UIContext (由 TGDialogRow 注入; X12 收敛后文案统一走 core ResText.rs, 本字段保留供调用方兼容) */
  ui: UIContext | undefined = undefined;
  /** 动作回调 (动作字符串, 会话 id); 添加联系人走 'addcontact' (副作用上抛, 不在菜单内改数据) */
  onAction: (action: string, chatId: number) => void = () => {};

  static blank(): TGDialog {
    const d = new TGDialog();
    d.lastMessageIsRead = false;
    return d;
  }
}

/** 菜单是否显示『添加到联系人』(仅普通私聊且持有用户 id; 密聊除外) */
function showAddContact(dialog: TGDialog): boolean {
  // 密聊 (chatTypeSecret): chat.id 为负 dialog-id ≠ user_id, 添加联系人必失败, 排除 (回归 R05)
  if (dialog.isGroup || dialog.isChannel || dialog.chatType === ChatType.Secret) return false;
  const u = dialog.__tdUser;
  return u !== undefined && u !== null && u.id > 0;
}

/** 该私聊用户是否已是联系人 (行内 isContact; 添加成功后回写刷新) */
function isContactUser(dialog: TGDialog): boolean {
  const u = dialog.__tdUser;
  return showAddContact(dialog) && u !== undefined && u !== null && u.isContact;
}

/** 主列表当前置顶数 (getList 仅主列表, 归档/文件夹会话不在列; 与 DialogActions.ets 同款计数) */
function pinnedMainCount(): number {
  const list = Dialogs.getInstance().getList();
  let n: number = 0;
  for (const d of list) {
    if (d.isPinned) n++;
  }
  return n;
}

/** 会话行置顶权限位 (F02 模型位 + 批次15 B01 refreshMyMemberStatus 精确化):
 *  can_pin_messages=false (严格群/频道普通成员) 时隐藏「置顶」入口; 已置顶会话保留「取消置顶」;
 *  会话数据缺失时保守显示 (与 MessageMenuItems.ets:83 同款约定, 防管理员菜单误消失);
 *  语义偏差: tdesktop 置顶入口不设权限位 (对所有会话显示), TGOH 以 can_pin_messages 门控
 *  为有意收敛设计 (更精确的权限呈现), 不改逻辑 */
function dialogCanPin(dialog: TGDialog): boolean {
  const chat = dialog.__tdChat;
  return chat === undefined || chat === null || chat.canPinMessages;
}

/** 清空聊天记录权限位 (tdesktop A12: 频道需 canDeleteMessages, 公开群需群可删):
 *  B01 收敛后无删消息权的群/频道普通成员为 false → 隐藏入口; 数据缺失时保守显示;
 *  语义偏差: tdesktop 的清空入口仅频道受 canDeleteMessages 门控, 群组不受权限位限制,
 *  TGOH 对所有会话统一按此位门控为有意收敛设计 (群组无删消息权也隐藏), 不改逻辑 */
function dialogCanClearHistory(dialog: TGDialog): boolean {
  const chat = dialog.__tdChat;
  return chat === undefined || chat === null || chat.canDeleteMessages;
}

/**
 * 会话右键/长按菜单 (文件级 @Builder, 从 TGDialogRow 拆出)
 * - 参数按引用传递 (单对象), 弹出时读到 dialog 最新状态
 * - addToContacts 副作用上抛 onAction('addcontact') (菜单内禁止改参数属性)
 */

/** 静音"永久"值 (秒; TDLib mute_for 上限语义, 与 NotificationsPanel.MUTE_FOREVER 同值) */
const MUTE_FOREVER: number = 2147483647;

/** 剩余时长 tiny 文案 (R23 FIX-30-3b; 对齐 PC FormatMuteForTiny: 分/小时/天; <=60s 按 1 分起算) */
function muteTinyText(sec: number): string {
  if (sec >= 86400) return rs('mute_tiny_days', '%1$d天', Math.floor(sec / 86400));
  if (sec >= 3600) return rs('mute_tiny_hours', '%1$d小时', Math.floor(sec / 3600));
  return rs('mute_tiny_min', '%1$d分', Math.max(Math.floor(sec / 60), 1));
}

/** 「取消静音」菜单文案 (R23 FIX-30-3b: 有限期静音 → 带剩余时长, 同 PC lng_context_unmute + FormatMuteForTiny;
 *  永久静音/未静音 → 纯「取消静音」) */
function unmuteMenuText(dialog: TGDialog): string {
  const mf: number = dialog.muteFor ?? 0; // 历史/占位对象缺字段兜底
  if (mf <= 0 || mf >= MUTE_FOREVER) return rs('unmute', '取消静音');
  return rs('unmute_remain', '取消静音 (%1$s 剩余)', muteTinyText(mf));
}

// ==================== R24 FIX-30-1b: 统一静音时长菜单 (会话级) ====================
// 会话右键「静音」未静音时弹出本菜单: 最近使用 (mutePeriods 共用记忆) + 四档预设 + 自定义,
// 与 NotificationsPanel.pickMuteAction 同构 (同 key/格式, 会话级与分域级共用同一份最近使用)。
// 文件所有权限制 (仅本文件): 记忆逻辑在 dialogs 模块自持副本, 读写契约与 settings 侧一致;
// 时长选择带参数无法经 TGDialogAction 动作通道上抛, 在菜单文件内直调 ChatFacade 自闭环
// (TGDialogRow 注入 ui 恒非空, 缺失时兜底走旧 'muteoptions' 动作, DialogActions 入口保留)。

/** 静音预设档 (秒; 与 NotificationsPanel.MUTE_1H/8H/2D 同值; 预设档常驻菜单, 不入最近使用记忆) */
const MUTE_1H: number = 3600;
const MUTE_8H: number = 28800;
const MUTE_2D: number = 172800;

/** 最近使用静音时长记忆 (共用契约: AppConfig KV key 'mutePeriods', 逗号分隔秒数,
 *  最近在前, 去重, 上限 4, 仅记自定义时长 — 预设档常驻菜单无需记忆, 避免菜单重复行) */
const KEY_MUTE_PERIODS: string = 'mutePeriods';
const MUTE_PERIODS_CAP: number = 4;

/** 静音时长菜单选项 (文案 + 时长秒; sec=-1 表示「自定义」入口, 由 pickCustomMuteHours 弹窗输入) */
interface MuteMenuOption {
  label: string;
  sec: number;
}

/** 读取最近使用静音时长 (秒数组, 最近在前; 过滤非法值/预设档/重复, 上限 MUTE_PERIODS_CAP;
 *  AppConfig KV 底层为 @kit.ArkData preferences: getSync 同步读内存 + put/flush 异步落盘,
 *  小值高频读写安全 (AppConfig.ets:508/516)) */
function getMutePeriods(): number[] {
  const raw: string = String(AppConfig.getInstance().getPreference(KEY_MUTE_PERIODS, ''));
  const out: number[] = [];
  if (raw.length === 0) return out;
  for (const s of raw.split(',')) {
    const v: number = Number(s);
    if (!Number.isFinite(v) || v <= 0 || v >= MUTE_FOREVER) continue;
    if (v === MUTE_1H || v === MUTE_8H || v === MUTE_2D) continue;
    if (out.indexOf(v) >= 0) continue;
    out.push(v);
    if (out.length >= MUTE_PERIODS_CAP) break;
  }
  return out;
}

/** 记录最近使用 (自定义时长; 置顶+去重, 上限 MUTE_PERIODS_CAP; 预设档直接忽略。
 *  NotificationsPanel 同 key 读写, 两份菜单共用一份记忆) */
function rememberMutePeriod(sec: number): void {
  if (!Number.isFinite(sec) || sec <= 0 || sec >= MUTE_FOREVER) return;
  if (sec === MUTE_1H || sec === MUTE_8H || sec === MUTE_2D) return;
  const next: number[] = [sec];
  for (const v of getMutePeriods()) {
    if (v === sec) continue;
    next.push(v);
    if (next.length >= MUTE_PERIODS_CAP) break;
  }
  AppConfig.getInstance().setPreference(KEY_MUTE_PERIODS, next.join(','));
}

/** 自定义时长输入弹窗 (openCustomDialog 承载; 范式同 ReportFlow 举报补充说明:
 *  模块级弹窗 id + 模块级输入变量 + 全局 @Builder, 不依赖面板宿主布局)。
 *  单实例隐式约定: 同一时刻至多一个自定义时长弹窗活跃 (仅右键菜单单点触发, 无并发调用面),
 *  多实例并发 (多菜单同时弹出) 会共享 id/输入状态 — 当前调用面不成立, 留意即可;
 *  状态不入 @Builder 参数对象: API 23+ 修改参数属性报错误码 140109 (ARKUI_API_USAGE.md:29),
 *  模块级变量是 API 合规承载 (openCustomDialog id 异步返回, 弹窗销毁需跨回调持有) */
let muteCustomDialogId: number = 0;
let muteCustomInput: string = '';

/** 关闭自定义时长弹窗 (openCustomDialog 异步返回前 id=0 静默跳过; 关闭后置 0 防重复关闭报错) */
function closeMuteCustomDialog(ui: UIContext): void {
  if (muteCustomDialogId > 0) {
    try {
      ui.getPromptAction().closeCustomDialog(muteCustomDialogId); // 12+: 同步关闭自定义弹窗 (兼容基线 API 22)
    } catch (e) {
      // 弹窗已销毁/关闭: 静默
    }
    muteCustomDialogId = 0;
  }
}

/** 自定义时长弹窗参数 (单对象收敛: @Builder 按引用传递要求恰好一个参数) */
class TGMuteCustomParams {
  /** 弹窗文案取资源的 UIContext (调用方注入) */
  ui: UIContext | undefined = undefined;
  /** 确定回调 (小时数; 调用方负责钳制与关闭) */
  onOk: (hours: number) => void = () => {};
  /** 取消回调 (关闭弹窗) */
  onCancel: () => void = () => {};
}

/** 自定义静音时长输入弹窗内容 (对齐 NotificationsPanel.customMuteCover 布局;
 *  dialogs 模块自持 pc_* 色, S3 可判) */
@Builder
function muteCustomDialogContent(p: TGMuteCustomParams) {
  Column() {
    Text(rs('custom_mute_title', '自定义静音时长'))
      .fontSize(16)
      .fontColor($r('app.color.pc_text'))
    Text(rs('custom_mute_hint', '输入小时数 (1-720)'))
      .fontSize(12)
      .fontColor($r('app.color.pc_text_hint'))
      .margin({ top: 4 })
    TextInput({ placeholder: rs('hours_ph', '小时数'), text: muteCustomInput })
      .fontSize(14)
      .height(40)
      .margin({ top: 12 })
      .type(InputType.Number)
      .onChange((v: string) => { muteCustomInput = v; })
      .onSubmit(() => { p.onOk(Number(muteCustomInput.trim())); })
    Row() {
      Text(rs('cancel', '取消'))
        .fontSize(14)
        .fontColor($r('app.color.pc_text_secondary'))
        .padding({ left: 20, right: 20, top: 10, bottom: 10 })
        .onClick(() => { p.onCancel(); })
      Text(rs('confirm_ok', '确定'))
        .fontSize(14)
        .fontColor($r('app.color.pc_accent'))
        .padding({ left: 20, right: 20, top: 10, bottom: 10 })
        .onClick(() => { p.onOk(Number(muteCustomInput.trim())); })
    }
    .margin({ top: 8 })
  }
  // 宽度取固定值 + '90%' 兜底 (同 ReportFlow/InfoPanel 自定义弹窗范式): 弹窗容器已固定 width:360,
  // 原 '80%'(=288) 恒小于 maxWidth 360 → maxWidth 死代码, 且卡内边距 36vp 大于全仓惯例 20vp
  .width(300)
  .constraintSize({ maxWidth: '90%' })
  .padding(16)
  .borderRadius(12)
  .backgroundColor($r('app.color.pc_bg'))
}

/** 自定义静音时长输入 (PC_47: 小时数 1-720 钳制; 非法输入 toast 后留驻弹窗等待合法输入,
 *  与 ReportFlow 必填留驻同范式; 取消/打开失败返回 undefined, 调用方不写服务端) */
function pickCustomMuteHours(ui: UIContext): Promise<number | undefined> {
  return new Promise<number | undefined>((resolve: (v: number | undefined) => void) => {
    closeMuteCustomDialog(ui); // 防残留 (上次 autoCancel 关闭后 id 残留; 已销毁时静默)
    muteCustomInput = '';
    const p = new TGMuteCustomParams();
    p.ui = ui;
    p.onOk = (hours: number): void => {
      if (!Number.isFinite(hours) || hours <= 0) {
        ui.getPromptAction().showToast({ message: rs('mute_hours_invalid', '请输入 1-720 内的小时数') });
        return; // 留驻弹窗
      }
      closeMuteCustomDialog(ui);
      resolve(Math.min(Math.max(Math.floor(hours), 1), 720) * 3600);
    };
    p.onCancel = (): void => {
      closeMuteCustomDialog(ui);
      resolve(undefined);
    };
    ui.getPromptAction().openCustomDialog({ // 12+: 自定义弹窗 (官方示例 builder 箭头内调全局 @Builder 模式)
      builder: (): void => { muteCustomDialogContent(p) },
      autoCancel: true,
      width: 360,
      cornerRadius: 12,
    }).then((id: number) => {
      // resolve 弹窗 id (官方语义: 自定义弹窗显示完成后异步返回, 供 closeCustomDialog 关闭)
      muteCustomDialogId = id;
    }).catch(() => {
      resolve(undefined); // 打开失败 (极少): 不悬挂调用方
    });
  });
}

/** 应用会话级静音 (setChatMuteFor + toast; 失败统一提示) */
async function applyDialogMute(ui: UIContext, chatId: number, sec: number, label: string): Promise<void> {
  try {
    await ChatFacade.get().setChatMuteFor(chatId, sec);
    ui.getPromptAction().showToast({ message: rs('muted_for', '已静音 ' + label, label) });
  } catch (e) {
    ui.getPromptAction().showToast({ message: rs('action_failed', '操作失败') });
  }
}

/** 会话级静音时长菜单 (R24 FIX-30-1b: 与 NotificationsPanel.pickMuteAction 统一 —
 *  最近使用 (mutePeriods 记忆, 非预设档) + 四档预设 + 自定义; 菜单按钮文案复用 dialogs 既有
 *  duration_1h 等预设键, 自定义经 pickCustomMuteHours 输入小时数。
 *  R26 C11: export 供 mainwindow TGChatHeader ⋯ 菜单复用 — 顶栏/右键/通知设置三处静音时长
 *  同一实现同一 mutePeriods 记忆, 免菜单逻辑分叉) */
export function showDialogMuteMenu(ui: UIContext, chatId: number): void {
  if (ui === undefined || ui === null) return; // 防御: 无 UIContext 不弹菜单
  const opts: MuteMenuOption[] = []; // sec: >0=时长秒, -1=自定义
  for (const r of getMutePeriods()) {
    opts.push({ label: muteTinyText(r), sec: r });
  }
  opts.push(
    { label: rs('duration_1h', '1 小时'), sec: MUTE_1H },
    { label: rs('duration_8h', '8 小时'), sec: MUTE_8H },
    { label: rs('duration_2d', '2 天'), sec: MUTE_2D },
    { label: rs('forever', '永久'), sec: MUTE_FOREVER },
    { label: rs('custom', '自定义'), sec: -1 },
  );
  const buttons: promptAction.Button[] = [];
  for (const o of opts) {
    buttons.push({ text: o.label, color: $r('app.color.pc_text') });
  }
  // showActionMenu buttons 为 6 元组 (上限 6 项): 逐槽位展开, 缺位 undefined — 同 DialogsScreen.batchMuteAction / DialogActions.showMuteOptions 范式
  const openBtns: [promptAction.Button, promptAction.Button?, promptAction.Button?, promptAction.Button?, promptAction.Button?, promptAction.Button?] = [
    buttons[0], buttons.length > 1 ? buttons[1] : undefined,
    buttons.length > 2 ? buttons[2] : undefined,
    buttons.length > 3 ? buttons[3] : undefined,
    buttons.length > 4 ? buttons[4] : undefined,
    buttons.length > 5 ? buttons[5] : undefined
  ];
  // R33 FIX-W5 核验: 实例方法 getUIContext().getPromptAction().showActionMenu (since 11) 非弃用 ——
  // R32 C9 已自模块级 promptAction.showActionMenu (deprecated since 18) 迁移, 弃用 WARN 消除
  ui.getPromptAction().showActionMenu({ title: rs('mute_duration_title', '静音时长'), buttons: openBtns }).then(async (sel: promptAction.ActionMenuSuccessResponse) => {
    if (sel.index < 0 || sel.index >= opts.length) return; // 外点取消
    const o = opts[sel.index];
    if (o.sec === -1) {
      // 自定义 → 小时数输入弹窗; 合法值入最近使用记忆 (共用契约, 见 rememberMutePeriod)
      const sec = await pickCustomMuteHours(ui);
      if (sec === undefined || sec <= 0) return;
      rememberMutePeriod(sec);
      applyDialogMute(ui, chatId, sec, muteTinyText(sec));
      return;
    }
    applyDialogMute(ui, chatId, o.sec, o.label);
  }).catch(() => {});
}

@Builder
export function TGDialogMenu(params: TGDialogMenuParams) {
  Menu() {
    // 进入多选模式 (批量管理入口)
    if (!params.selectMode) {
      MenuItem({ content: rs('select_multiple_chats', '☑ 选择多个会话') })
        .onClick(() => { params.onAction('selectmode', params.dialog.id); })
    }
    if (!params.inArchive) {
      // 置顶权限位 (F02/B01): 已置顶保留「取消置顶」; 未置顶且无置顶权限 (严格群/频道普通成员) 隐藏入口
      if (params.dialog.isPinned || dialogCanPin(params.dialog)) {
        MenuItem({
          content: params.dialog.isPinned ? rs('unpin', '取消置顶') : rs('pin', '置顶'),
        })
          // G07 A5: 已达置顶上限时禁用置顶 (取消置顶不受限; 滑动置顶等入口由 handleAction 兜底提示;
          // 上限取服务端 getOption("pinned_chat_count_max"), 与 DialogActions.ets 同源)
          .enabled(params.dialog.isPinned || pinnedMainCount() < Dialogs.getInstance().getPinnedChatCountMax())
          .onClick(() => { params.onAction(params.dialog.isPinned ? 'unpin' : 'pin', params.dialog.id); })
      }

      // 静音: 已静音 → 取消静音 (R23 30-3b 带剩余时长); 未静音 → 统一时长菜单
      // (R24 FIX-30-1b: 最近使用+四档预设+自定义, 见 showDialogMuteMenu; 菜单自闭环直调
      // ChatFacade, ui 缺失时兜底走旧 'muteoptions' 动作 — DialogActions 入口保留)
      MenuItem({ content: params.dialog.isMuted ? unmuteMenuText(params.dialog) : rs('ring_off', '静音') })
        .onClick(() => {
          if (params.dialog.isMuted) {
            params.onAction('unmute', params.dialog.id);
          } else {
            const ui = params.ui;
            if (ui !== undefined && ui !== null) {
              showDialogMuteMenu(ui, params.dialog.id);
            } else {
              params.onAction('muteoptions', params.dialog.id);
            }
          }
        })

      // 已读判定兼容 markAsUnread: 标记未读的会话 (unreadCount=0) 菜单也能改回已读
      MenuItem({ content: params.dialog.unreadCount > 0 || params.dialog.markAsUnread ? rs('mark_read_menu', '标记已读') : rs('mark_unread_menu', '标记未读') })
        .onClick(() => {
          params.onAction(params.dialog.unreadCount > 0 || params.dialog.markAsUnread ? 'read' : 'unread', params.dialog.id);
        })

      MenuItem({ content: rs('archive', '归档') })
        .onClick(() => { params.onAction('archive', params.dialog.id); })

      MenuItem({ content: rs('move_to_folder', '移动到文件夹') })
        .onClick(() => { params.onAction('folder', params.dialog.id); })

      // 复制标题 (tdesktop 菜单项)
      MenuItem({ content: rs('menu_copy_title', '复制标题') })
        .onClick(() => { params.onAction('copytitle', params.dialog.id); })

      // 添加到联系人 (仅私聊; 已是联系人时禁用)
      if (showAddContact(params.dialog)) {
        if (isContactUser(params.dialog)) {
          MenuItem({ content: rs('already_contact', '已是联系人') })
            .enabled(false)
        } else {
          MenuItem({ content: rs('add_to_contacts', '添加到联系人') })
            .onClick(() => { params.onAction('addcontact', params.dialog.id); })
        }
      }

      // 屏蔽用户 (G07 A11: 仅非联系人私聊; 密聊排除同 showAddContact; 解除屏蔽在用户资料页)
      if (showAddContact(params.dialog) && !isContactUser(params.dialog)) {
        MenuItem({ content: rs('block_user', '屏蔽用户') })
          .onClick(() => { params.onAction('block', params.dialog.id); })
      }
    } else {
      MenuItem({ content: rs('unarchive', '取消归档') })
        .onClick(() => { params.onAction('unarchive', params.dialog.id); })
    }

    // 清空聊天记录 (保留会话, tdesktop 菜单); 权限位 (F02/B01): 无删消息权的群/频道
    // 普通成员隐藏 (tdesktop A12 同语义), 数据缺失时保守显示
    if (dialogCanClearHistory(params.dialog)) {
      MenuItem({ content: rs('clear_chat_history', '清空聊天记录') })
        .onClick(() => { params.onAction('clearhistory', params.dialog.id); })
    }

    // 删除分流 (G07 A13/A14): 群组/频道 → 退出 (leaveChat 保留历史可重进, 确认框在 DialogActions);
    // 私聊/密聊 → 删除会话
    if (params.dialog.isGroup) {
      MenuItem({ content: rs('leave_group', '退出群组') })
        .onClick(() => { params.onAction('leave', params.dialog.id); })
    } else if (params.dialog.isChannel) {
      MenuItem({ content: rs('leave_channel', '退出频道') })
        .onClick(() => { params.onAction('leave', params.dialog.id); })
    } else {
      MenuItem({ content: rs('delete_chat_menu', '删除会话') })
        .onClick(() => { params.onAction('delete', params.dialog.id); })
    }
  }
}

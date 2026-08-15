import { TGDialogAction } from '../ui/components/TGDialogRow';
import { TDLibService } from '@tgoh/core';
import { Notifier } from '@tgoh/core';
import { Dialogs, showClearHistoryDialog, TGFolderTab } from '@tgoh/core';
import { ThemeManager } from '@tgoh/uicomponents';
import { tryShowPremiumLimitDialog } from '@tgoh/uicomponents';
// @kit.ArkUI 官方语义: UIContext 为组件挂载后的上下文入口 (本层为无 UI 静态工具类, 由调用方注入);
// promptAction 统一经 ui.getPromptAction() 取实例 (R34-⑤ 组件内范式, 优于 API 12+ 弃用的全局 promptAction, kit-arkui.md §4 陷阱3)
import { promptAction, UIContext } from '@kit.ArkUI';
import { pasteboard } from '@kit.BasicServicesKit';
import { rsPlural } from '@tgoh/utils';
import { rs } from '@tgoh/core';

/** i18n: 按资源名取文案 (统一走 core ResText.rs: AppContext 注入上下文, 资源缺失回退中文字面量) */

/**
 * 会话操作动作层 (从 DialogsScreen 拆出)
 * 纯 TDLib + 弹窗/toast, 不碰组件状态 (多选模式/勾选集合等页面状态不在此读写);
 * 弹窗/toast 均通过调用方传入的 UIContext 弹出。
 * 批量操作 (batch*) 只返回成功数, 确认弹窗/toast 由页面负责。
 */

/** 主列表当前置顶数 (getList 仅主列表, 归档/文件夹会话不在列);
 *  R52 P3-1 / R53 F025: TGDialogMenu.ets:50 存在同逻辑私有副本, 统一收敛为 import 本导出 (跨文件轮处理) */
export function pinnedMainCount(): number {
  const list = Dialogs.getInstance().getList();
  let n: number = 0;
  for (const d of list) {
    if (d.isPinned) n++;
  }
  return n;
}

/** 会话行操作分发 (selectmode 需改组件状态, 由页面在调用前拦截, 不在此处理) */
export async function handleAction(ui: UIContext, action: string, chatId: number): Promise<void> {
  const svc = TDLibService.getInstance();
  try {
    switch (action) {
      case 'pin': {
        // G07 A5: 置顶上限提示 (菜单项已禁用, 滑动置顶等入口在此兜底; 上限取服务端
        // getOption("pinned_chat_count_max"), 由 Dialogs.getPinnedChatCountMax 提供)
        const maxPinned: number = Dialogs.getInstance().getPinnedChatCountMax();
        if (pinnedMainCount() >= maxPinned) {
          // R49 F45 (33-1): 本地上限先行拦截, 再补 getPremiumLimit 数值对比弹窗
          // (已达上限 N 个 + 升级 Premium 引导; 失败降级普通提示, 见 tryShowPremiumLimitDialog)
          tryShowPremiumLimitDialog(ui, 'premiumLimitTypePinnedChatCount',
            rs('pin', '置顶'), pinnedMainCount(), rs('pin_limit_unpin_hint', '请先取消其他置顶'), true);
          break;
        }
        await svc.toggleChatPinned(chatId, true);
        ui.getPromptAction().showToast({ message: rs('pinned', '已置顶') });
        break;
      }
      case 'unpin':
        await svc.toggleChatPinned(chatId, false);
        ui.getPromptAction().showToast({ message: rs('unpinned', '已取消置顶') });
        break;
      case 'mute':
        await svc.setChatMuteFor(chatId, 2147483647);
        ui.getPromptAction().showToast({ message: rs('muted', '已静音') });
        break;
      case 'muteoptions':
        // 静音时长菜单 (tdesktop mute-for: 1h/8h/2天/永久)
        showMuteOptions(ui, chatId);
        break;
      case 'unmute':
        await svc.setChatMuteFor(chatId, 0);
        ui.getPromptAction().showToast({ message: rs('notifications_enabled', '已开启通知') });
        break;
      case 'read':
        await svc.markChatAsRead(chatId);
        Notifier.getInstance().cancelForChat(chatId);
        ui.getPromptAction().showToast({ message: rs('marked_read', '已读') });
        break;
      case 'unread':
        await svc.toggleChatUnread(chatId, true);
        ui.getPromptAction().showToast({ message: rs('marked_unread', '已标记未读') });
        break;
      case 'archive':
        await svc.toggleChatArchived(chatId, true);
        ui.getPromptAction().showToast({ message: rs('archived', '已归档') });
        break;
      case 'unarchive':
        await svc.toggleChatArchived(chatId, false);
        ui.getPromptAction().showToast({ message: rs('unarchived', '已取消归档') });
        break;
      case 'folder':
        moveToFolder(ui, chatId);
        break;
      // 复制会话标题
      case 'copytitle':
        copyTitle(ui, chatId);
        break;
      // 添加联系人 (菜单仅私聊显示; 私聊 chat.id == user_id, 全名拆分对齐 AddContactPanel)
      case 'addcontact': {
        const d = Dialogs.getInstance().getById(chatId);
        if (!d || d.title.length === 0) break;
        const parts: string[] = d.title.split(' ');
        const lastName: string = parts.slice(1).join(' ').trim();
        await svc.addContact(chatId, parts[0], lastName);
        ui.getPromptAction().showToast({ message: rs('contact_added', '已添加联系人') });
        break;
      }
      // 屏蔽用户 (G07 A11: 私聊 chatId 即 user_id, toggleChatIsBlocked 委托 setMessageSenderBlocked)
      case 'block': {
        const d = Dialogs.getInstance().getById(chatId);
        if (!d || d.title.length === 0) break;
        // promptAction.showDialog (官方语义): 系统确认弹窗, buttons 上限 3 (超出静默忽略); resolve {index} 自 0 起
        // (本处按钮序 [取消, 确认] → index===1 为确认); 点外取消 reject (取消码 13900010 族, 与 picker 同码须区分 — kit-arkui.md §4 陷阱1) → .catch 静默
        ui.getPromptAction().showDialog({
          title: rs('block_user', '屏蔽用户'),
          message: rs('block_confirm_msg', '确定屏蔽 ' + d.title + '？对方将无法给你发送消息。', d.title),
          buttons: [
            { text: rs('cancel', '取消'), color: ThemeManager.instance.colors.textSecondary },
            { text: rs('block', '屏蔽'), color: ThemeManager.instance.colors.danger },
          ],
        }).then(async (res: promptAction.ShowDialogSuccessResponse) => {
          if (res.index === 1) {
            try {
              await svc.toggleChatIsBlocked(chatId, true);
              ui.getPromptAction().showToast({ message: rs('blocked', '已屏蔽') });
            } catch (e) {
              ui.getPromptAction().showToast({ message: rs('action_failed', '操作失败') });
            }
          }
        }).catch(() => {});
        break;
      }
      // 退出群组/退订频道 (G07 A13/A14: leaveChat 保留历史可重新加入)
      case 'leave':
        confirmLeave(ui, chatId);
        break;
      // 清空聊天记录 (确认后保留会话; R49 F54 A40-P2-1: 共享弹窗带「同时为对方删除」勾选, revoke 透传)
      case 'clearhistory':
        showClearHistoryDialog(ui, chatId,
          rs('clear_chat_history', '清空聊天记录'),
          rs('clear_history_confirm', '确定清空此会话的聊天记录？会话本身将保留。'),
          async (revoke: boolean) => {
            try {
              await svc.clearChatHistory(chatId, revoke);
              ui.getPromptAction().showToast({ message: rs('history_cleared', '已清空聊天记录') });
            } catch (e) {
              ui.getPromptAction().showToast({ message: rs('action_failed', '操作失败') });
            }
          });
        break;
      case 'delete':
        ui.getPromptAction().showDialog({
          title: rs('delete_chat_menu', '删除会话'),
          message: rs('delete_chat_confirm', '确定删除此会话？聊天记录将被清除。'),
          buttons: [
            { text: rs('cancel', '取消'), color: ThemeManager.instance.colors.textSecondary },
            { text: rs('delete', '删除'), color: ThemeManager.instance.colors.danger },
          ],
        }).then(async (res: promptAction.ShowDialogSuccessResponse) => {
          if (res.index === 1) {
            // R53 F025 P2: 内层 try/catch 防删除失败静默 (对齐 'block' 分支范式; 外层 catch 仅处理点外取消 reject)
            try {
              await svc.deleteChat(chatId);
              ui.getPromptAction().showToast({ message: rs('deleted', '已删除') });
            } catch (e) {
              ui.getPromptAction().showToast({ message: rs('action_failed', '操作失败') });
            }
          }
        }).catch(() => {});
        break;
      default:
        break;
    }
  } catch (e) {
    ui.getPromptAction().showToast({ message: rs('action_failed', '操作失败') });
  }
}

/** 退出群组/退订频道确认框 (红字确认; 群主/频道所有者退出由 TDLib 报错, 统一提示操作失败) */
export function confirmLeave(ui: UIContext, chatId: number): void {
  const d = Dialogs.getInstance().getById(chatId);
  const isChannel: boolean = d !== undefined && d !== null && d.isChannel;
  const label: string = isChannel ? rs('leave_channel', '退出频道') : rs('leave_group', '退出群组');
  ui.getPromptAction().showDialog({
    title: label,
    message: isChannel ? rs('leave_channel_confirm', '确定退出此频道？')
      : rs('leave_group_confirm', '确定退出此群组？退出后仍可重新加入。'),
    buttons: [
      { text: rs('cancel', '取消'), color: ThemeManager.instance.colors.textSecondary },
      { text: label, color: ThemeManager.instance.colors.danger },
    ],
  }).then(async (res: promptAction.ShowDialogSuccessResponse) => {
    if (res.index === 1) {
      try {
        await TDLibService.getInstance().leaveChat(chatId);
        ui.getPromptAction().showToast({ message: isChannel ? rs('left_channel', '已退出频道') : rs('left_group', '已退出群组') });
      } catch (e) {
        ui.getPromptAction().showToast({ message: rs('action_failed', '操作失败') });
      }
    }
  }).catch(() => {});
}

/** 静音时长选择 (tdesktop mute-for 菜单: 1h/8h/2天/永久)。
 *  R24-fix-30-1b: TGDialogMenu 升级为统一菜单后, 本函数为 handleAction 'muteoptions' 兜底路径 (ui 缺失 fallback), 非死代码, 保留 */
export function showMuteOptions(ui: UIContext, chatId: number): void {
  const opts: [string, number][] = [
    [rs('duration_1h', '1 小时'), 3600],
    [rs('duration_8h', '8 小时'), 28800],
    [rs('duration_2d', '2 天'), 172800],
    [rs('forever', '永久'), 2147483647],
  ];
  const buttons: promptAction.Button[] = [];
  for (const o of opts) {
    buttons.push({ text: o[0], color: ThemeManager.instance.colors.textPrimary });
  }
  const openBtns: [promptAction.Button, promptAction.Button?, promptAction.Button?, promptAction.Button?, promptAction.Button?, promptAction.Button?] = [
    buttons[0], buttons.length > 1 ? buttons[1] : undefined,
    buttons.length > 2 ? buttons[2] : undefined,
    buttons.length > 3 ? buttons[3] : undefined,
    buttons.length > 4 ? buttons[4] : undefined,
    buttons.length > 5 ? buttons[5] : undefined
  ];
  // promptAction.showActionMenu (官方语义): 底部动作菜单, buttons 上限 6 (上方元组 6 位即锁位);
  // resolve {index} 为点中按钮下标; 点外取消 reject (13900010 族) → .catch 静默 (kit-arkui.md §4 陷阱1)
  ui.getPromptAction().showActionMenu({ title: rs('mute_duration_title', '静音时长'), buttons: openBtns }).then(async (sel: promptAction.ActionMenuSuccessResponse) => {
    if (sel.index >= 0 && sel.index < opts.length) {
      try {
        await TDLibService.getInstance().setChatMuteFor(chatId, opts[sel.index][1]);
        ui.getPromptAction().showToast({ message: rs('muted_for', '已静音 ' + opts[sel.index][0], opts[sel.index][0]) });
      } catch (e) {
        ui.getPromptAction().showToast({ message: rs('action_failed', '操作失败') });
      }
    }
  }).catch(() => {});
}

/** 复制会话标题 */
export async function copyTitle(ui: UIContext, chatId: number): Promise<void> {
  const d = Dialogs.getInstance().getById(chatId);
  if (!d || d.title.length === 0) return;
  try {
    // @kit.BasicServicesKit pasteboard: createData 构造剪贴板数据 (MIMETYPE_TEXT_PLAIN=纯文本);
    // getSystemPasteboard().setData 异步写入系统剪贴板 (普通文本无需授权, 失败走 catch toast)
    const data = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, d.title);
    await pasteboard.getSystemPasteboard().setData(data);
    ui.getPromptAction().showToast({ message: rs('title_copied', '标题已复制') });
  } catch (e) {
    ui.getPromptAction().showToast({ message: rs('copy_failed', '复制失败') });
  }
}

/** 移动会话到文件夹 (弹菜单选择; 文件夹名为 chatFolderInfo.name 结构: name.text.text) */
export function moveToFolder(ui: UIContext, chatId: number): void {
  Dialogs.getInstance().loadFolders().then((folders: TGFolderTab[]) => {
    if (folders.length === 0) {
      ui.getPromptAction().showToast({ message: rs('no_folders_hint', '暂无文件夹，可在文件夹管理中新建') });
      return;
    }
    // 类型化标签: mapper tdFoldersToTabs 已解析 name.text.text (恒非空), 不再手撕原始 JSON
    const names: string[] = [];
    for (const f of folders) {
      names.push(f.name);
    }
    const buttons: promptAction.Button[] = [];
    for (const n of names) {
      buttons.push({ text: n, color: ThemeManager.instance.colors.textPrimary });
    }
    const moveBtns: [promptAction.Button, promptAction.Button?, promptAction.Button?, promptAction.Button?, promptAction.Button?, promptAction.Button?] = [
      buttons[0],
      buttons.length > 1 ? buttons[1] : undefined,
      buttons.length > 2 ? buttons[2] : undefined,
      buttons.length > 3 ? buttons[3] : undefined,
      buttons.length > 4 ? buttons[4] : undefined,
      buttons.length > 5 ? buttons[5] : undefined
    ];
    ui.getPromptAction().showActionMenu({ title: rs('move_to_folder', '移动到文件夹'), buttons: moveBtns }).then(async (sel: promptAction.ActionMenuSuccessResponse) => {
      if (sel.index < 0 || sel.index >= folders.length) return;
      const folderId = folders[sel.index].id;
      if (folderId <= 0) return;
      try {
        await TDLibService.getInstance().addChatToList(chatId, folderId);
        ui.getPromptAction().showToast({ message: rs('added_to_folder', '已加入文件夹') });
      } catch (e) {
        ui.getPromptAction().showToast({ message: rs('action_failed', '操作失败') });
      }
    }).catch(() => {});
  });
}

/** R54 F12: 会话行拖入文件夹 chip → 移入文件夹 (folderId=0 = 「全部」chip = 移回主列表)。
 *  TDLib 调用与 toast 同 moveToFolder 语义 (addChatToList, TDLibService.ets:2740 /
 *  td_api.h:41427 — 会话仅可加入"未在"的列表, 已在目标列表由调用方前置判定);
 *  返回是否成功, 调用方 (DialogsScreen) 按需重载文件夹视图。
 *  toast key: 入文件夹 added_to_folder / 回主列表 moved_to_all_chats (i18n-keys.md F12 段) */
export async function moveToFolderById(ui: UIContext, chatId: number, folderId: number): Promise<boolean> {
  try {
    await TDLibService.getInstance().addChatToList(chatId, folderId);
    ui.getPromptAction().showToast({
      message: folderId > 0 ? rs('added_to_folder', '已加入文件夹') : rs('moved_to_all_chats', '已移至全部会话')
    });
    return true;
  } catch (e) {
    ui.getPromptAction().showToast({ message: rs('action_failed', '操作失败') });
    return false;
  }
}

/** 归档视图"全部已读": 委托 Dialogs 层分页已读 (F02b 契约: 覆盖主列表+全部归档, 返回成功数 N;
 *  未读清零/通知取消由 Dialogs.readAllArchived 内部处理, 此处只负责触发与 toast) */
export async function readAllArchived(ui: UIContext): Promise<void> {
  try {
    const ok: number = await Dialogs.getInstance().readAllArchived();
    // 本地列表刷新 (Dialogs 内部可能已触发, 幂等, 双保险)
    Dialogs.getInstance().requestNotify();
    const host = ui.getHostContext();
    ui.getPromptAction().showToast({
      // read_all_archived 为 plural 资源 (entry 库): 主路径 rsPlural 三级取词;
      // host 为空时 rs() 内部 if(host) 直接回退中文字面量, 不触发资源读 (与 rs() 封装同款防御)
      message: host ? rsPlural(host.resourceManager, 'read_all_archived', ok,
        '已读 ' + String(ok) + ' 个会话(含全部归档)') : rs('read_all_archived', '已读 ' + String(ok) + ' 个会话(含全部归档)', ok)
    });
  } catch (e) {
    ui.getPromptAction().showToast({ message: rs('action_failed', '操作失败') });
  }
}

/** 批量已读: 勾选的会话全部标记已读 (5 个一批并发, 对齐 Dialogs BATCH=5, 防 50+ 勾选串行卡顿)。
 *  只返回成功数, 确认弹窗/toast 由页面负责。 */
export async function batchRead(ids: number[]): Promise<number> {
  const svc = TDLibService.getInstance();
  let ok = 0;
  const BATCH = 5;
  for (let i = 0; i < ids.length; i += BATCH) {
    const batch = ids.slice(i, i + BATCH);
    const results = await Promise.all(batch.map((cid: number) =>
      svc.markChatAsRead(cid)
        .then(() => {
          Notifier.getInstance().cancelForChat(cid);
          return true;
        })
        .catch(() => false)));
    for (const r of results) {
      if (r) ok++;
    }
  }
  return ok;
}

/** 批量归档/取消归档 (5 个一批并发)。只返回成功数, toast 由页面负责。 */
export async function batchArchive(ids: number[], archive: boolean): Promise<number> {
  const svc = TDLibService.getInstance();
  let ok = 0;
  const BATCH = 5;
  for (let i = 0; i < ids.length; i += BATCH) {
    const batch = ids.slice(i, i + BATCH);
    const results = await Promise.all(batch.map((cid: number) =>
      svc.toggleChatArchived(cid, archive).then(() => true).catch(() => false)));
    for (const r of results) {
      if (r) ok++;
    }
  }
  return ok;
}

/** 批量静音/取消静音 (48-8: 对齐 batchArchive 5 个一批并发; 安卓多选批量静音同源)。
 *  seconds=0 取消静音, >0 静音秒数 (2147483647=永久)。只返回成功数, toast 由页面负责。 */
export async function batchMute(ids: number[], seconds: number): Promise<number> {
  const svc = TDLibService.getInstance();
  let ok = 0;
  const BATCH = 5;
  for (let i = 0; i < ids.length; i += BATCH) {
    const batch = ids.slice(i, i + BATCH);
    const results = await Promise.all(batch.map((cid: number) =>
      svc.setChatMuteFor(cid, seconds).then(() => true).catch(() => false)));
    for (const r of results) {
      if (r) ok++;
    }
  }
  return ok;
}

/** 批量删除 (逐个删, 5 个一批并发; 确认弹窗在页面层)。只返回成功数。 */
export async function batchDelete(ids: number[]): Promise<number> {
  const svc = TDLibService.getInstance();
  let ok = 0;
  const BATCH = 5;
  for (let i = 0; i < ids.length; i += BATCH) {
    const batch = ids.slice(i, i + BATCH);
    const results = await Promise.all(batch.map((cid: number) =>
      svc.deleteChat(cid).then(() => true).catch(() => false)));
    for (const r of results) {
      if (r) ok++;
    }
  }
  return ok;
}

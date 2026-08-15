/**
 * Composer 写权限/禁言检查纯逻辑 (从 Composer.ets 抽出)
 *
 * 来源行区间: Composer.ets:812-839 (checkWritePermission) / :841-864 (permUpdateCb); R64-2b
 *
 * 职责: 会话写权限检查 (被禁言/仅管理员可发言 → 提示条 + 发送拦截) 与
 * updateChatPermissions 服务端回流 (会话打开期间实时更新横幅, 不再等切会话)。
 * 无 UI 无状态, 供 Composer 调用。原实现逐字迁移 (仅把 this.* 状态读写改为回调注入,
 * Dialogs/TDLibService 单例直调), 行为零变化。权限守卫 (lastPermChatId/lastPermCanSend)
 * 与横幅 (@Local writeRestricted/writeRestrictText) 仍留在 Composer — 状态留 struct, 逻辑进文件。
 */
import { Dialogs, TDLibService } from '@tgoh/core';

/** Composer 侧回调集 (权限状态读写/i18n 经此注入, 防跨组件状态持有; ComposerAttachCb 同款惯例) */
export interface ComposerPermissionCb {
  /** 权限检查会话守卫读取 (防 dialogs 频繁变更时重复 RPC) */
  getLastPermChatId: () => number;
  /** 权限检查会话守卫写入 */
  setLastPermChatId: (chatId: number) => void;
  /** 最近一次评估的 can_send_basic_messages 结果读取 (回流共用基准) */
  getLastPermCanSend: () => boolean;
  /** 最近一次评估的 can_send_basic_messages 结果写入 */
  setLastPermCanSend: (canSend: boolean) => void;
  /** 写权限受限横幅写入 (禁言/仅管理员可发言提示条 + 发送拦截) */
  setWriteRestricted: (restricted: boolean) => void;
  /** 写权限受限提示文案写入 */
  setWriteRestrictText: (text: string) => void;
  /** i18n 取文案回调 (宿主 Composer.rs 注入; 资源缺失回退中文字面量) */
  rs: (key: string, fallback: string, ...args: Array<string | number>) => string;
}

/** 写权限检查实现 (无 UI 无状态; 回调由 Composer 注入) */
export class ComposerPermission {

  private cb: ComposerPermissionCb;

  constructor(cb: ComposerPermissionCb) {
    this.cb = cb;
  }

  /** 会话写权限检查 (被禁言/仅管理员可发言 → 提示条 + 发送拦截) */
  async checkWritePermission(): Promise<void> {
    const dlg = Dialogs.getInstance().getSelected();
    const id = dlg ? dlg.id : 0;
    if (id === 0 || id === this.cb.getLastPermChatId()) return;
    this.cb.setLastPermChatId(id);
    this.cb.setLastPermCanSend(true);
    this.cb.setWriteRestricted(false);
    this.cb.setWriteRestrictText('');
    if (!dlg) return;
    // 私聊不受限
    if (!dlg.isGroup && !dlg.isChannel) return;
    try {
      const perms = await TDLibService.getInstance().getChatPermissions(id);
      // 异步响应复核: await 期间会话可能已切换 → 丢弃过期结果
      // (防受限群 A 的响应后到污染会话 B: lastPermChatId 已被 B 推进 / 当前选中会话已变)
      if (this.cb.getLastPermChatId() !== id || Dialogs.getInstance().getSelectedId() !== id) return;
      // 记录本次评估结果 (与 permUpdateCb 回流共用 lastPermCanSend 基准; 权限已由 RPC
      // 认定为受限但 __tdChat.canSendMessages 尚未回流时, 后续回流事件仍可正确解除横幅)
      this.cb.setLastPermCanSend(perms['can_send_basic_messages'] !== false);
      if (!this.cb.getLastPermCanSend()) {
        this.cb.setWriteRestricted(true);
        this.cb.setWriteRestrictText(dlg.isChannel
          ? this.cb.rs('composer_admin_only', '仅管理员可发言')
          : this.cb.rs('composer_you_muted', '您已被禁言'));
      }
    } catch (e) {
      // 权限查询失败不限制
    }
  }

  /** 会话权限事件回流 (updateChatPermissions: 服务端推送 chat.permissions 变化 — 全员禁言/
   *  仅管理员可发言切换, td_api.tl:10395) — 会话打开期间实时更新 writeRestricted 横幅, 不再等
   *  切会话 (原 P1 缺口: 横幅仅 checkWritePermission RPC + lastPermChatId 守卫, 打开中回流不生效);
   *  载荷直接解析 (权威, 不依赖 Dialogs 路由缓存), 幂等早退 + 会话守卫。
   *  updateChatAvailableReactions 等其余 updateChat* 事件不携带发送权限 (td_api.tl:10427,
   *  仅反应可用性) → 订阅保留但不消费, 对写权限横幅无数据贡献。 */
  onPermissionsUpdate(update: Record<string, Object>): void {
    if (String(update['@type'] ?? '') !== 'updateChatPermissions') return;
    // 仅当前打开的会话: 非当前会话的权限变化由切会话时 checkWritePermission 重查
    if (Number(update['chat_id'] ?? 0) !== Dialogs.getInstance().getSelectedId()) return;
    const perms = update['permissions'] as Record<string, Object> | undefined;
    const dlg = Dialogs.getInstance().getSelected();
    if (!perms || !dlg || (!dlg.isGroup && !dlg.isChannel)) return;
    const canSend: boolean = perms['can_send_basic_messages'] !== false;
    // 幂等: 同一会话连续回流同值事件不重复刷新 (无副作用要求)
    if (canSend === this.cb.getLastPermCanSend() && this.cb.getLastPermChatId() === dlg.id) return;
    this.cb.setLastPermChatId(dlg.id);
    this.cb.setLastPermCanSend(canSend);
    this.cb.setWriteRestricted(!canSend);
    this.cb.setWriteRestrictText(!canSend
      ? (dlg.isChannel ? this.cb.rs('composer_admin_only', '仅管理员可发言') : this.cb.rs('composer_you_muted', '您已被禁言'))
      : '');
  }
}

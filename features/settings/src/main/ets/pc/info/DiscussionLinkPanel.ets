import { TDLibService } from '@tgoh/core';
import { Dialogs } from '@tgoh/core';
import { ChatType } from '@tgoh/core';
import { PCAvatar } from '@tgoh/uicomponents';
import { PCPageShell } from '@tgoh/uicomponents';


/** 讨论组候选群条目 (频道侧可关联的超级群) */
interface DiscussionCandidate {
  chatId: number;
  title: string;
  isPublic: boolean;
}


/**
 * 讨论组关联面板 (19-2 设置侧; tdesktop EditDiscussionLinkBox)
 * - 频道侧: 展示当前关联讨论组 + 候选群列表 → 确认后 setChatDiscussionGroup 关联
 * - 候选聚合: loadChats 分页补拉主列表+归档列表 (1.8.66 getChats 无 offset, 增量预载
 *   覆盖 >100 会话及归档/文件夹内超群, 结构镜像 readAllChats)
 *   → Dialogs 缓存过滤 (超级群/非话题/排除自身, 免逐群请求)
 *   → getSupergroup + getSupergroupFullInfo 过滤 (status 权限判据 / linked_chat_id=0;
 *     同候选内两请求并行发出, 批量 16 并发上限)
 *   → isPublic 决定确认弹窗文案分支 (私密群附成员可见性提示)
 *   R52: 首轮进入即渲染已加载候选 (长列表账号轮询期间即有反馈), 轮询增长时增量刷新;
 *   verifiedCache 面板级缓存免重复校验请求 (解除重载/增量刷新只查新出现的群)
 * - 解除: setChatDiscussionGroup 传 discussion_chat_id=0 (tl:13338)
 * 仅广播频道管理员可达 (InfoPanel isAdmin && isChannel 门控); 群侧解除见 ChatEditPanel 讨论区状态行
 */
@ComponentV2
export struct DiscussionLinkPanel {
  /** i18n: 按资源名取文案 (entry 资源库 base 中文/en_US 英文; 缺失回退中文字面量,
   *  动态占位经 %1$d/%1$s 由资源系统替换, 与 SettingsPanel.rs 同款) */
  private rs(key: string, fallback: string, ...args: Array<string | number>): string {
    try {
      const host = this.getUIContext().getHostContext();
      if (host) {
        return host.resourceManager.getStringByNameSync(key, ...args);
      }
    } catch (e) {
      // 资源缺失回退中文字面量
    }
    return fallback;
  }
  @Param chatId: number = 0;
  @Param onClose: () => void = () => {};
  @Param onChanged: () => void = () => {};   // 关联/解除成功回调 (预留; 讨论组状态仅本面板消费)
  @Local loading: boolean = true;     // 候选列表加载中
  @Local linkedId: number = 0;        // 当前关联的讨论组 chat id (0=未关联)
  @Local linkedTitle: string = '';
  @Local candidates: DiscussionCandidate[] = [];
  @Local linking: boolean = false;    // 关联/解除请求中 (防连点)
  /** F83 (R48 B19-03): 面板存活标志 — loadCandidates 分页轮询循环的销毁守卫
   *  (约 50 轮 × 1s ≈ 最长 ~50s 后台 loadChats 轮询 + 无效 @State 写);
   *  字段初始化 true 而非入口赋值: 防 unlink 解除成功后重入 loadCandidates 重新武装轮询 */
  private alive: boolean = true;
  /** R52 (P2): 候选校验结果缓存 (chatId → 候选); 面板级 — 增量刷新/解除后重载时
   *  已校验群免重复 getSupergroup 请求, 仅新出现的群走网络校验; 未通过校验的不缓存
   *  (权限变更后可重查)。实例随面板销毁, 无需显式清理 */
  private verifiedCache: Map<number, DiscussionCandidate> = new Map<number, DiscussionCandidate>();

  aboutToAppear(): void {
    this.loadLinked();
    this.loadCandidates();
  }

  /** F83 (R48 B19-03): 面板销毁 → 置 false, loadCandidates 各 await 后校验即中止 */
  aboutToDisappear(): void {
    this.alive = false;
  }

  private channelTitle(): string {
    const d = Dialogs.getInstance().getById(this.chatId);
    return d ? d.title : '';
  }

  private async loadLinked(): Promise<void> {
    try {
      const full = await TDLibService.getInstance().getSupergroupFullInfo(this.chatId);
      const linked: number = (full['linked_chat_id'] as number) ?? 0;
      this.linkedId = linked;
      if (linked !== 0) {
        try {
          const c = await TDLibService.getInstance().getChat(linked);
          this.linkedTitle = String(c['title'] ?? '');
        } catch (e) {
          this.linkedTitle = '';
        }
      }
    } catch (e) {
      // 读取失败保持未关联态 (候选列表仍可加载)
    }
  }

  private async loadCandidates(): Promise<void> {
    this.loading = true;
    try {
      const tdl = TDLibService.getInstance();
      const dialogs = Dialogs.getInstance();
      // 分页补拉主列表: 1.8.66 getChats 无 offset 只返回开头 N 个已载入 id (tl:11476),
      // 唯一翻页路径 = loadChats 增量预载 (TDLib 推送 updateNewChat 由 handleUpdate
      // upsert 入本地列表); 每轮无增长即到底, 结构镜像 readAllChats (≤50 轮防失控)。
      // 文件夹会话 ∈ 主列表 chat_lists (chatListFolder 不改变隶属), 主列表全量即覆盖文件夹
      for (let round = 0; round < 50; round++) {
        if (!this.alive) return;   // F83: 面板销毁 → 中止分页轮询
        // R52 P2: 首轮进入即渲染已加载候选 — 长列表账号无需等轮询全部结束才有反馈;
        // 轮询未完时空候选保持 loading (避免先闪空态), 有候选立即展示并后台续拉
        if (round === 0) {
          const first: DiscussionCandidate[] = await this.buildCandidates();
          if (!this.alive) return;
          if (first.length > 0) {
            this.candidates = first;
            this.loading = false;
          }
        }
        const before = dialogs.getList().length;
        try {
          await tdl.loadChats(100, false, 0);
        } catch (e) {
          break;   // 到底/瞬断: 已加载部分照常参与候选
        }
        if (!this.alive) return;   // F83: 销毁 → 不再发起下一轮
        for (let i = 0; i < 10; i++) {
          await new Promise<void>((resolve) => setTimeout(resolve, 100));
          if (!this.alive) return;   // F83: 销毁 → 中止等待
          if (dialogs.getList().length > before) break;
        }
        if (dialogs.getList().length <= before) break;   // 无增长即到底
        await this.refreshCandidates();   // R52 P2: 列表增长 → 增量刷新候选
        if (!this.alive) return;
      }
      // 分页补拉归档列表 (归档内超级群同样可作讨论组候选; 同主列表机制,
      // 不再重复首轮渲染 — buildCandidates 本就覆盖归档)
      for (let round = 0; round < 50; round++) {
        if (!this.alive) return;   // F83: 面板销毁 → 中止分页轮询
        const before = dialogs.getArchivedList().length;
        try {
          await tdl.loadChats(100, true, 0);
        } catch (e) {
          break;
        }
        if (!this.alive) return;   // F83: 销毁 → 不再发起下一轮
        for (let i = 0; i < 10; i++) {
          await new Promise<void>((resolve) => setTimeout(resolve, 100));
          if (!this.alive) return;   // F83: 销毁 → 中止等待
          if (dialogs.getArchivedList().length > before) break;
        }
        if (dialogs.getArchivedList().length <= before) break;
        await this.refreshCandidates();   // R52 P2: 归档增长 → 增量刷新候选
        if (!this.alive) return;
      }
    } catch (e) {
      // 列表加载失败: 保留已渲染候选 (空态文案已提示)
    }
    // F83: 面板已销毁 → 跳过 @State 写 (防止写已销毁组件)
    if (!this.alive) return;
    this.loading = false;
  }

  /** R52 P2: 汇总当前会话缓存生成候选并写 @State (轮询增长时的增量刷新入口;
   *  失败/销毁时保留已渲染列表) */
  private async refreshCandidates(): Promise<void> {
    const list: DiscussionCandidate[] = await this.buildCandidates();
    if (!this.alive) return;   // F83: 面板已销毁 → 跳过 @State 写
    this.candidates = list;
    this.loading = false;
  }

  /** R52 P2: 汇总本地会话缓存 + getChats 兜底, 校验生成候选列表 (首轮渲染与增量刷新复用;
   *  已校验群命中 verifiedCache 免重复网络请求, 仅新出现的群走 getSupergroup 校验) */
  private async buildCandidates(): Promise<DiscussionCandidate[]> {
    const tdl = TDLibService.getInstance();
    const dialogs = Dialogs.getInstance();
    // 候选 id 集合 = getChats 主/归档开头兜底 ∪ 本地主列表 ∪ 本地归档列表 (去重;
    // 兜底覆盖订阅未生效时的前 100, 与 readAllChats 同款结构)
    const ids: number[] = [];
    const seen: Set<number> = new Set<number>();
    const collect = (id: number): void => {
      if (id === 0 || seen.has(id)) return;
      seen.add(id);
      ids.push(id);
    };
    const mainHead: number[] = ((await tdl.getChats(100))['chat_ids'] as number[]) ?? [];
    if (!this.alive) return [];   // F83: 面板销毁 → 中止
    for (const id of mainHead) collect(id);
    const archHead: number[] = ((await tdl.getChats(100, true))['chat_ids'] as number[]) ?? [];
    if (!this.alive) return [];   // F83: 面板销毁 → 中止
    for (const id of archHead) collect(id);
    for (const d of dialogs.getList()) collect(d.id);
    for (const d of dialogs.getArchivedList()) collect(d.id);
    // 阶段1: 本地会话缓存过滤 (超级群/非话题/排除自身) — 免逐群 getChat
    const sgIds: number[] = [];
    for (const id of ids) {
      const d = dialogs.getById(id);
      if (d === undefined) continue;
      if (id === this.chatId) continue;
      if (d.chatType !== ChatType.Supergroup) continue;
      // 话题模式与讨论组互斥 (tdesktop getGroupsForDiscussion 排除 forum)
      if (d.isForum) continue;
      sgIds.push(id);
    }
    // 阶段2: 批量校验 (getSupergroup 取状态/公开态 + getSupergroupFullInfo 取 linked_chat_id;
    // 同候选内两请求并行发出, 批量 16 并发上限)
    const list: DiscussionCandidate[] = [];
    const BATCH = 16;
    for (let i = 0; i < sgIds.length; i += BATCH) {
      if (!this.alive) return list;   // F83: 面板销毁 → 中止批量校验
      const batch = sgIds.slice(i, i + BATCH);
      const results = await Promise.all(batch.map(async (id: number): Promise<DiscussionCandidate | undefined> => {
        const cached = this.verifiedCache.get(id);
        if (cached !== undefined) return cached;   // 已校验过: 增量刷新免重复请求
        try {
          const sgP = TDLibService.getInstance().getSupergroup(id);
          const fullP = TDLibService.getInstance().getSupergroupFullInfo(id);
          const sg = await sgP;
          const full = await fullP;
          const linked: number = (full['linked_chat_id'] as number) ?? 0;
          if (linked !== 0) return undefined;   // 已是其他频道的讨论组
          // 权限判据 (R28 修复): supergroupFullInfo 无 can_change_info 字段 (td_api.tl 核验,
          // 原判据恒 false → 候选恒空); 正确来源 = supergroup.status 当前用户状态:
          // 群主 (chatMemberStatusCreator, tl:2475) 或含 can_change_info 权利的管理员
          // (chatMemberStatusAdministrator.rights, tl:2482/1091)
          const status = sg['status'] as Record<string, Object> | undefined;
          let canChange: boolean = false;
          if (status !== undefined) {
            const st = status['@type'] as string;
            if (st === 'chatMemberStatusCreator') {
              canChange = true;
            } else if (st === 'chatMemberStatusAdministrator') {
              const rights = status['rights'] as Record<string, Object> | undefined;
              canChange = rights !== undefined && (rights['can_change_info'] as boolean) === true;
            }
          }
          if (!canChange) return undefined;   // 无编辑权限不可关联
          // 公开态: supergroup.usernames.active_usernames 非空=公开 (tl:53148)
          const unames = sg['usernames'] as Record<string, Object> | undefined;
          const active = unames ? (unames['active_usernames'] as string[] | undefined) : undefined;
          const isPublic: boolean = active !== undefined && active.length > 0;
          const d = Dialogs.getInstance().getById(id);
          const candidate: DiscussionCandidate = { chatId: id, title: d ? d.title : '', isPublic: isPublic };
          this.verifiedCache.set(id, candidate);
          return candidate;
        } catch (e) {
          return undefined;   // 单群查询失败跳过, 不影响整体
        }
      }));
      for (const r of results) {
        if (r !== undefined) list.push(r);
      }
      if (!this.alive) return list;   // F83: 面板销毁 → 中止后续批次/状态写
    }
    return list;
  }

  private confirmDialog(title: string, message: string, confirmText: string): Promise<boolean> {
    return new Promise<boolean>((resolve: (v: boolean) => void) => {
      this.getUIContext().showAlertDialog({
        title: title,
        message: message,
        autoCancel: true,
        primaryButton: {
          value: this.rs('infoact_dialog_cancel', '取消'),
          action: () => { resolve(false); }
        },
        secondaryButton: {
          value: confirmText,
          fontColor: $r('app.color.pc_red'),
          action: () => { resolve(true); }
        }
      });
    });
  }

  private async linkGroup(c: DiscussionCandidate): Promise<void> {
    if (this.linking) return;
    // 私密群附成员可见性提示 (tdesktop EditDiscussionLinkBox 同款分支)
    const myTitle: string = this.channelTitle();
    const msg: string = c.isPublic
      ? this.rs('discussion_link_confirm', '将 %1$s 设为 %2$s 的讨论区？', c.title, myTitle)
      : this.rs('discussion_link_confirm_private', '将 %1$s 设为 %2$s 的讨论区？群组成员将能查看频道中的消息。「新成员可见历史」将切换为可见。', c.title, myTitle);
    const ok: boolean = await this.confirmDialog(this.rs('discussion_title', '讨论组'), msg, this.rs('discussion_link_group', '关联讨论组'));
    if (!ok) return;
    this.linking = true;
    try {
      // Y02a 收敛: setChatDiscussionGroup 封装 — chat_id=频道, discussion_chat_id=候选群 (tl:13338);
      // 需频道编辑权限, 服务端校验
      await TDLibService.getInstance().setChatDiscussionGroup(this.chatId, c.chatId);
      this.getUIContext().getPromptAction().showToast({ message: this.rs('discussion_linked_done', '已关联讨论组') });
      this.linkedId = c.chatId;
      this.linkedTitle = c.title;
      // 已关联群从候选列表移除 (避免重复关联)
      const rest: DiscussionCandidate[] = [];
      for (const x of this.candidates) {
        if (x.chatId !== c.chatId) rest.push(x);
      }
      this.candidates = rest;
      this.onChanged();
    } catch (e) {
      const detail: string = String((e as Record<string, Object>)['message'] ?? '');
      this.getUIContext().getPromptAction().showToast({ message: detail.length > 0 ? this.rs('discussion_link_failed', '关联失败') + ': ' + detail : this.rs('discussion_link_failed', '关联失败') });
    } finally {
      this.linking = false;
    }
  }

  private async unlink(): Promise<void> {
    if (this.linking || this.linkedId === 0) return;
    const ok: boolean = await this.confirmDialog(
      this.rs('discussion_title', '讨论组'),
      this.rs('discussion_unlink_confirm', '确定解除 %1$s 与 %2$s 的关联？', this.linkedTitle, this.channelTitle()),
      this.rs('discussion_unlink', '解除关联'));
    if (!ok) return;
    this.linking = true;
    try {
      // 解除: discussion_chat_id=0 (tl:13338); Y02a 收敛走封装
      await TDLibService.getInstance().setChatDiscussionGroup(this.chatId, 0);
      this.getUIContext().getPromptAction().showToast({ message: this.rs('discussion_unlinked_done', '已解除关联') });
      this.linkedId = 0;
      this.linkedTitle = '';
      this.loadCandidates();   // 解除后该群重新可关联
      this.onChanged();
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: this.rs('infoact_op_failed_perm', '操作失败 (可能权限不足)') });
    } finally {
      this.linking = false;
    }
  }

  build() {
    PCPageShell({
      mode: 'back',
      title: this.rs('discussion_title', '讨论组'),
      onBack: () => { this.onClose(); },
      contentContainer: 'plain',
      contentBg: $r('app.color.pc_header')
    }) {
      Column() {
        Text(this.rs('discussion_current', '当前讨论组'))
          .fontSize(11)
          .fontColor($r('app.color.pc_text_hint'))
          .width('100%')
          .padding({ left: 16, right: 16, top: 10, bottom: 4 })

        if (this.linkedId !== 0) {
          Row() {
            PCAvatar({ dialogId: this.linkedId, title: this.linkedTitle, avatarSize: 34 })
            Text(this.linkedTitle.length > 0 ? this.linkedTitle : String(this.linkedId))
              .fontSize(14)
              .fontColor($r('app.color.pc_text'))
              .layoutWeight(1)
              .margin({ left: 10 })
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
            Button(this.rs('discussion_unlink', '解除关联'))
              .fontSize(12)
              .backgroundColor($r('app.color.pc_red'))
              .height(30)
              .enabled(!this.linking)
              .onClick(() => { this.unlink(); })
          }
          .width('100%')
          .padding({ left: 16, right: 16, top: 6, bottom: 6 })
        } else {
          Text(this.rs('discussion_none', '未关联'))
            .fontSize(13)
            .fontColor($r('app.color.pc_text_secondary'))
            .width('100%')
            .padding({ left: 16, right: 16, top: 6, bottom: 6 })
        }

        Text(this.rs('discussion_channel_hint', '频道新帖将自动转发到该群组'))
          .fontSize(11)
          .fontColor($r('app.color.pc_text_hint'))
          .width('100%')
          .padding({ left: 16, right: 16, top: 2, bottom: 8 })

        Divider().color($r('app.color.pc_divider'))

        Text(this.rs('discussion_link_group', '关联讨论组'))
          .fontSize(11)
          .fontColor($r('app.color.pc_text_hint'))
          .width('100%')
          .padding({ left: 16, right: 16, top: 10, bottom: 4 })

        if (this.loading) {
          Column() {
            Text(this.rs('loading', '加载中…')).fontSize(13).fontColor($r('app.color.pc_text_hint'))
          }
          .width('100%')
          .layoutWeight(1)
          .justifyContent(FlexAlign.Center)
        } else if (this.candidates.length === 0) {
          Column() {
            Text(this.rs('discussion_candidates_empty', '没有可关联的群组（需要你拥有可编辑资料的超级群）'))
              .fontSize(12)
              .fontColor($r('app.color.pc_text_hint'))
              .textAlign(TextAlign.Center)
              .padding({ left: 24, right: 24 })
          }
          .width('100%')
          .layoutWeight(1)
          .justifyContent(FlexAlign.Center)
        } else {
          List() {
            ForEach(this.candidates, (c: DiscussionCandidate) => {
              ListItem() {
                Row() {
                  PCAvatar({ dialogId: c.chatId, title: c.title, avatarSize: 34 })
                  Text(c.title)
                    .fontSize(14)
                    .fontColor($r('app.color.pc_text'))
                    .layoutWeight(1)
                    .margin({ left: 10 })
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                }
                .width('100%')
                .padding({ left: 16, right: 16, top: 8, bottom: 8 })
                .onClick(() => { this.linkGroup(c); })
              }
            }, (c: DiscussionCandidate) => String(c.chatId))
          }
          .layoutWeight(1)
          .divider({ strokeWidth: 0.5, color: $r('app.color.pc_divider') })
        }
      }
      .width('100%')
      .height('100%')
    }
  }
}

// R64-2a: 自 pc/history/MediaBubblePollSection.ets 迁入 (纯移动)
import { TGPoll, rs, AppConfig } from '@tgoh/core';
import { TGPollBubble } from '../../ui/panels/TGPollBubble';
import { TGPollController } from '../../pc/history/TGPollController';
import { PollVotersPanel } from '../../pc/history/PollVotersPanel';
import { deviceInfo } from '@kit.BasicServicesKit';

// ==================== FIX-16c2: 投票面板弹窗 (bindSheet 承载) ====================
// R14 建 PollVotersPanel (投票者列表/统计图双 tab) 0 消费 — 本段接线: 气泡「查看投票者」
// 与右键「查看统计」(MessageRowMenus 消费本文件导出) 共用 openPollVotersDialog 入口。
// 承载: bindSheet 窗口级 Sheet (契约 §2.1.A 弹层 → Sheet / REFERENCE §3.11「投票者 →
// bindSheet + LazyForEach」; LazyForEach 在 PollVotersPanel 内部投票者列表, 面板已达标)。
// 宿主 = 各消息行内的 MediaBubblePollSection 实例 (自持 Sheet, 范式同 StickerBubble 详情
// 浮层 / TGPollComposer 投票编辑); 右键菜单路径是纯函数 + UIContext (无组件树上下文),
// 经模块级宿主注册表 (键 = 账号|会话|消息, 组件生命周期内维护) 路由到目标消息气泡实例 —
// 行可见时必有实例注册; 未命中 = 行已回收/不可见 (理论不发生: 右键菜单只在可见行上触发)。

/** 投票面板 Sheet 宿主注册表 (键 = votersSheetKey; 维护见 MediaBubblePollSection
 *  aboutToAppear / aboutToReuse / aboutToRecycle / aboutToDisappear) */
const pollVotersSheetHosts: Map<string, MediaBubblePollSection> =
  new Map<string, MediaBubblePollSection>();

/** 宿主注册表键 (账号|会话|消息; 账号前缀防多账号同会话同消息号串注册 — StickerBubble.detailSetKey 同款) */
function votersSheetKey(accountId: number, chatId: number, messageId: number): string {
  return String(accountId) + '|' + String(chatId) + '|' + String(messageId);
}

/** 打开投票面板 (bindSheet 承载; FIX-16c2 接线: R14 PollVotersPanel 0 消费 →
 *  气泡「查看投票者」/右键「查看统计」共用此入口)。首参 uiContext 保留仅为
 *  MessageRowMenus.contextOpenPollStats 位置传参兼容 — Sheet 为窗口级系统弹层,
 *  经宿主注册表路由到目标消息气泡实例, 无需 UIContext 承载。initialTab='voters'
 *  列表 / 'stats' 统计图 */
export function openPollVotersDialog(_uiContext: UIContext, chatId: number, messageId: number,
  poll: TGPoll | undefined, initialOptionIdx: number, initialTab: string): void {
  const host: MediaBubblePollSection | undefined = pollVotersSheetHosts.get(
    votersSheetKey(AppConfig.getInstance().currentUserId, chatId, messageId));
  if (host === undefined) {
    // 行已回收/不可见: 无宿主可承载 (理论不发生, 右键菜单只在可见行触发); 静默
    return;
  }
  host.openVotersSheet(chatId, messageId, poll, initialOptionIdx, initialTab);
}

/**
 * 投票交互区 (自 MediaBubble 投票状态机拆出)。
 * 纯逻辑 (勾选切换/提交/结束/收回) 在 TGPollController; 查看投票者 (FIX-16c2) 改经
 * openPollVotersDialog 打开 PollVotersPanel (R14 建面板 0 消费, 本文件接线), 控制器
 * showVoters (toast 前 8 名) 保留为兜底 (所有权限定不改 TGPollController)。
 * 本组件持有 @Local pollChecked/pollSubmitting (控制器经注入回调同步) 并渲染 TGPollBubble。
 * - 生命周期对齐 MediaBubble @Reusable 子组件惯例 (同 TGPollBubble/TGMediaInfoCard):
 *   父行复用时 aboutToAppear 不再触发 → aboutToReuse 复位投票态, 防旧消息勾选串到新消息;
 *   aboutToRecycle 清 @Local (TGPollController 私有 submitting 镜像经 reset 同步清)
 * - toast 经 getUIContext().getPromptAction() 注入控制器
 * props: poll (投票数据) / isOutgoing (自己发起且未结束 → 显示"结束投票") /
 *        dialogId + messageId (投票交互目标消息) / selectMode (多选模式)。
 */
@ComponentV2
export struct MediaBubblePollSection {
  @Param poll: TGPoll | undefined = undefined;
  @Param isOutgoing: boolean = false;
  @Param dialogId: number = 0;
  @Param messageId: number = 0;
  /** 多选模式: 投票动作让位给切换选中 */
  @Param selectMode: boolean = false;

  /** 投票交互控制器 (勾选切换/提交/结束/收回纯逻辑; toast 经回调注入; 查看投票者已改走
   *  openPollVotersDialog 面板, 控制器 showVoters 保留兜底) */
  private pollCtl: TGPollController = new TGPollController();
  /** 投票多选模式: 当前勾选的选项序号 */
  @Local pollChecked: number[] = [];
  /** 投票提交中 (防连点) */
  @Local pollSubmitting: boolean = false;

  // ==================== 投票者面板 Sheet (bindSheet 承载, 契约 §2.1.A / REFERENCE §3.11) ====================
  /** 投票面板 Sheet 显隐 (bindSheet $$ 双向绑定 — 遮罩点击/下滑/✕/返回键收起自动复位;
   *  onDisappear 兜底复位内容参数, 契约 §3 #10 二次打开无残留) */
  @Local votersSheetOpen: boolean = false;
  /** Sheet 内容参数 (打开时写入; onDisappear 复位) */
  @Local sheetChatId: number = 0;
  @Local sheetMessageId: number = 0;
  @Local sheetPoll: TGPoll | undefined = undefined;
  @Local sheetOptionIdx: number = 0;
  @Local sheetTab: string = 'voters';
  /** 本实例在宿主注册表中的键 ('' = 未注册; 注册/注销见 register/unregisterVotersHost) */
  private votersHostKey: string = '';

  aboutToAppear(): void {
    this.registerVotersHost();
    this.bindPollController();
    this.refreshForMsg();
  }

  /** 复用钩子: 父行 @Reusable 复用时 aboutToAppear 不再触发, 在此复位投票状态并重注册宿主
   *  (@Param 已更新为新消息值; 旧注册由实例字段 votersHostKey 定位注销) */
  aboutToReuse(): void {
    this.unregisterVotersHost();
    this.registerVotersHost();
    this.refreshForMsg();
  }

  /** 入缓存池时复位投票状态并注销宿主 (提交中镜像经下次 refreshForMsg 的 pollCtl.reset 清理) */
  aboutToRecycle(): void {
    this.unregisterVotersHost();
    this.closeVotersSheet();
    this.pollChecked = [];
    this.pollSubmitting = false;
  }

  /** 销毁兜底: 注销宿主 + 收 Sheet (复用池化路径已走 aboutToRecycle, 双路径幂等) */
  aboutToDisappear(): void {
    this.unregisterVotersHost();
    this.closeVotersSheet();
  }

  /** 按当前 poll 复位投票交互态 (投票消息身份随复用变化; pollCtl 私有 submitting 镜像一并复位, 防复用后旧锁拦截新投票) */
  private refreshForMsg(): void {
    this.pollChecked = [];
    this.pollSubmitting = false;
    this.pollCtl.reset();
    this.closeVotersSheet();   // 复用/重载收残留 Sheet (同 StickerBubble.reload 关详情浮层)
  }

  // ==================== 投票交互状态机 ====================
  // 纯逻辑 (勾选切换/提交/结束/收回) 在 TGPollController; 查看投票者 (FIX-16c2) 改走
  // openPollVotersDialog 面板, 不再经控制器。本组件仅负责:
  // - 持有 @Local pollChecked/pollSubmitting (控制器经注入回调同步)
  // - selectMode 守卫 (多选模式: 投票动作让位给切换选中)
  // - toast 回调注入 (getUIContext().getPromptAction().showToast)

  /** 注入控制器回调 (aboutToAppear 一次; 复用/回收沿用同一实例) */
  private bindPollController(): void {
    this.pollCtl.bind(
      (msg: string): void => {
        this.getUIContext().getPromptAction().showToast({ message: msg });
      },
      (checked: number[]): void => {
        this.pollChecked = checked;
      },
      (submitting: boolean): void => {
        this.pollSubmitting = submitting;
      }
    );
  }

  /** 单选: 点击即投; 多选: 切换勾选 */
  private onOptionTap(idx: number): void {
    if (this.selectMode) return;   // 多选模式: 投票动作让位给切换选中
    this.pollCtl.onOptionTap(this.poll, this.pollChecked, idx, this.dialogId, this.messageId);
  }

  /** 多选确认提交 */
  private submitVote(): void {
    if (this.selectMode) return;   // 多选模式: 提交投票让位给切换选中
    this.pollCtl.submit(this.poll, this.pollChecked, this.dialogId, this.messageId);
  }

  /** 结束投票 (仅自己发起的未结束投票) */
  private stopPoll(): void {
    if (this.selectMode) return;   // 多选模式: 结束投票让位给切换选中
    this.pollCtl.stop(this.poll, this.dialogId, this.messageId);
  }

  /** 收回投票 (R6-04: retract 即 setPollAnswer 空数组; 与 submitVote 共用 submitting 防连点) */
  private retractVote(): void {
    // 回归 P1: 多选模式让位切换选中 (原漏守卫 → 多选态可真实收回投票改服务端状态)
    if (this.selectMode) return;
    this.pollCtl.retract(this.poll, this.dialogId, this.messageId);
  }

  /** 查看某选项投票者 (公开投票; 匿名投票入口已在 TGPollBubble 隐藏, 此处守卫为兜底):
   *  FIX-16c2 接线 — openPollVotersDialog 打开 PollVotersPanel (投票者列表 tab, 初始选项 =
   *  点击的选项, 全量分页列表 + 投票日期, R14 建面板 0 消费至此接线); 原
   *  TGPollController.showVoters (toast 前 8 名) 不再路由, 保留文件内作为兜底 */
  private showVoters(idx: number): void {
    if (this.selectMode) return;   // 多选模式: 查看投票者让位给切换选中
    const p = this.poll;
    if (p === undefined) return;
    if (!p.isPublic) {
      this.getUIContext().getPromptAction().showToast({ message: rs('poll_anon_hint', '匿名投票不显示投票者') });
      return;
    }
    if (idx < 0 || idx >= p.options.length) return;   // 边界保护 (异常传参不崩溃, 同 controller 守卫)
    this.openVotersSheet(this.dialogId, this.messageId, p, idx, 'voters');
  }

  // ==================== 投票者面板 Sheet (bindSheet 承载) ====================

  /** 打开投票者面板 Sheet (气泡「查看投票者」直接调用; 右键「查看统计」经导出函数
   *  openPollVotersDialog 路由到本方法 — 公开: 模块级注册表函数需访问) */
  openVotersSheet(chatId: number, messageId: number, poll: TGPoll | undefined,
    initialOptionIdx: number, initialTab: string): void {
    this.sheetChatId = chatId;
    this.sheetMessageId = messageId;
    this.sheetPoll = poll;
    this.sheetOptionIdx = initialOptionIdx;
    this.sheetTab = initialTab;
    this.votersSheetOpen = true;
  }

  /** 关闭投票者面板 Sheet 并复位内容参数 (遮罩/下滑/✕/返回键由 $$ 双向绑定自动收; 本方法
   *  供复用回收/销毁兜底, 幂等) */
  private closeVotersSheet(): void {
    this.votersSheetOpen = false;
    this.resetVotersSheetParams();
  }

  /** 复位 Sheet 内容参数 (契约 §3 #10: onDisappear 复位 @Local, 防二次打开残留旧消息) */
  private resetVotersSheetParams(): void {
    this.sheetChatId = 0;
    this.sheetMessageId = 0;
    this.sheetPoll = undefined;
    this.sheetOptionIdx = 0;
    this.sheetTab = 'voters';
  }

  /** 注册为投票面板 Sheet 宿主 (键 = 账号|会话|消息; aboutToAppear/aboutToReuse 维护) */
  private registerVotersHost(): void {
    this.votersHostKey = votersSheetKey(AppConfig.getInstance().currentUserId, this.dialogId, this.messageId);
    pollVotersSheetHosts.set(this.votersHostKey, this);
  }

  /** 注销宿主 (换消息/入池/销毁; 仅删自己的注册, 幂等) */
  private unregisterVotersHost(): void {
    if (this.votersHostKey.length > 0 && pollVotersSheetHosts.get(this.votersHostKey) === this) {
      pollVotersSheetHosts.delete(this.votersHostKey);
    }
    this.votersHostKey = '';
  }

  /** 投票者面板 Sheet 内容 (PollVotersPanel 本体; 面板 onClose → 收 Sheet) */
  @Builder
  votersSheetBuilder() {
    PollVotersPanel({
      chatId: this.sheetChatId,
      messageId: this.sheetMessageId,
      poll: this.sheetPoll,
      initialOptionIdx: this.sheetOptionIdx,
      initialTab: this.sheetTab,
      onClose: (): void => { this.votersSheetOpen = false; }
    })
  }

  /** 平板/2in1 判断 (deviceInfo 设备类型; 契约 §2.1.A 平板 CENTER — StickerBubble/TGPollComposer 同款惯例) */
  private isTabletOr2in1(): boolean {
    const t: string = deviceInfo.deviceType;
    return t === 'tablet' || t === '2in1';
  }

  /** 投票面板 Sheet 形态 (契约 §2.1.A / REFERENCE §3.11「投票者 → bindSheet」):
   *  手机 LARGE 全屏 (P2 评估: 面板本体定高 520, 超 MEDIUM (~50% 屏高) 裁底, 列表末端
   *  投票者不可达 → 改 LARGE 全量容纳); 平板/2in1 CENTER 固定宽 420 (面板 90%/max400, 420 内完整容纳) */
  private votersSheetOptions(): SheetOptions {
    if (this.isTabletOr2in1()) {
      return {
        preferType: SheetType.CENTER,
        width: 420,
        showClose: true,
        dragBar: true,
        onDisappear: (): void => { this.resetVotersSheetParams(); }
      };
    }
    return {
      detents: [SheetSize.LARGE],
      showClose: true,
      dragBar: true,
      onDisappear: (): void => { this.resetVotersSheetParams(); }
    };
  }

  build() {
    TGPollBubble({
      poll: this.poll,
      isOutgoing: this.isOutgoing,
      pollChecked: this.pollChecked,
      pollSubmitting: this.pollSubmitting,
      chatId: this.dialogId,
      messageId: this.messageId,
      onOptionTap: (idx: number): void => { this.onOptionTap(idx); },
      onSubmitVote: (): void => { this.submitVote(); },
      onStopPoll: (): void => { this.stopPoll(); },
      onShowVoters: (idx: number): void => { this.showVoters(idx); },
      // R6-04: 收回投票接线 (retract: setPollAnswer 空数组; 与 submitPollVote 共用 submitting 防连点)
      onRetractVote: (): void => { this.retractVote(); }
    })
    // 契约 §2.1.A / REFERENCE §3.11「投票者 → bindSheet + LazyForEach」: 投票面板由
    // openCustomDialog 迁 bindSheet 窗口级 Sheet (系统弹层渲染, 与挂载点无关; LazyForEach
    // 在 PollVotersPanel 内部投票者列表, 面板已达标) — 范式同 StickerBubble 详情浮层
    // (消息行子组件自持 Sheet, 锚点 = 气泡自身): 手机 LARGE 全屏, 平板/2in1 CENTER 420
    .bindSheet($$this.votersSheetOpen, () => { this.votersSheetBuilder() }, this.votersSheetOptions())
  }
}

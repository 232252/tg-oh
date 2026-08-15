import { TDLibService, TDError, rs, TGLinkRouter } from '@tgoh/core';
import { Dialogs } from '@tgoh/core';
import { TGDialog } from '@tgoh/core';
import { FOLDER_ICON_PRESETS, FolderIconPreset } from '@tgoh/uicomponents';
import { FolderItemRow, FolderItem } from './FolderItemRow';
import { FolderRuleEditor } from './FolderRuleEditor';
import { promptAction } from '@kit.ArkUI';
import { pasteboard } from '@kit.BasicServicesKit';

/** 文件夹邀请链接条目 (chatFolderInviteLink, tl:3461: invite_link/name/chat_ids; name 可空, 展示回退链接本体) */
interface FolderInviteLinkItem {
  link: string;
  name: string;
  chatIds: number[];
}

/**
 * 文件夹管理面板 (tdesktop 文件夹编辑对话框)
 * - 文件夹列表 (重命名/删除/规则)
 * - 新建文件夹 (输入标题)
 * - 变更后刷新 tab 与缓存
 * - 规则编辑器 (include/exclude 会话, 见 FolderRuleEditor)
 * - 排除规则 (exclude_muted/exclude_read/exclude_archived, 见 FolderRuleEditor)
 * - 图标自定义 (行首 emoji 点击 → 预置 emoji 网格弹层; editChatFolder icon:chatFolderIcon, tl:3446/3423)
 * - 邀请链接管理 (管理邀请链接浮层: 选文件夹 → 列表/复制/删除, getChatFolderInviteLinks/
 *   deleteChatFolderInviteLink tl:13193/13205, 见 doDeleteLink)
 * - 分享浮层已有链接 (fix-42: 打开时并行 getChatFolderInviteLinks, 有链接直接列已有点击复制,
 *   无则保留新建按钮, 避免重复新建撞 3 条上限报错「分享失败」; 见 openShare/loadShareLinks)
 * - 头部「⋯」菜单 (fix-20: 卡片 maxWidth 360 下「分享/管理邀请链接/＋新建」三按钮拥挤,
 *   折叠为系统 action 菜单, 见 openHeaderMenu)
 */
@ComponentV2
export struct FolderManagerPanel {
  @Param onClose: () => void = () => {};
  @Local folders: FolderItem[] = [];
  /** 加载失败标记 (失败态与真空态区分: 失败显示失败提示, 而非误导性的"暂无文件夹") */
  @Local loadFailed: boolean = false;
  @Local showCreate: boolean = false;
  /** 创建进行中 (防双击并发创建同名文件夹) */
  @Local creating: boolean = false;
  /** 分享浮层显隐: 头部「⋯」菜单「分享」打开 → 并行拉已有链接, 有链接直接列已有点击复制,
   *  无则保留新建按钮 (见 openShare/loadShareLinks/doShare) */
  @Local showShare: boolean = false;
  /** 分享进行中 (防双击并发生成邀请链接) */
  @Local sharing: boolean = false;
  @Local newTitle: string = '';
  @Local renameId: number = -1;
  @Local renameTitle: string = '';
  /** 规则编辑浮层: 目标文件夹 id (>=0 时显示) 与标题 */
  @Local ruleId: number = -1;
  @Local ruleTitle: string = '';
  /** 图标选择浮层: 目标文件夹 id (>=0 时显示) */
  @Local iconId: number = -1;
  /** 各文件夹当前图标名 (chatFolderInfo.icon.name, tl:3455; rebuildFromCache 时整体重建) */
  @Local folderIcons: Map<number, string> = new Map();
  /** Sheet 内容区实测高度 (vp, 根 Stack onAreaChange 上报; 0=未测量): 满列表 + 小屏 (<720vp,
   *  DialogsScreen:759 手机 detents MEDIUM/LARGE) 下卡片内列表视口按实测高度自适应, 内部滚动
   *  而非头尾被裁切 (视口上限见 mainListMaxH/overlayListMaxH/iconGridMaxH) */
  @Local sheetHeight: number = 0;

  /** 管理邀请链接浮层显隐 (头部「管理邀请链接」打开 → 选文件夹 → 该文件夹链接列表; 见 doDeleteLink) */
  @Local showManage: boolean = false;
  /** 管理浮层目标文件夹 id (>=0 显示链接列表, -1 显示文件夹选择) */
  @Local manageFolderId: number = -1;
  /** 链接列表加载中 (防重复加载) */
  @Local manageLoading: boolean = false;
  /** 链接列表加载失败 (失败态与真空态区分, 同 loadFailed) */
  @Local manageLoadFailed: boolean = false;
  /** 目标文件夹当前邀请链接列表 (chatFolderInviteLink: invite_link/name/chat_ids, tl:3461) */
  @Local manageLinks: FolderInviteLinkItem[] = [];
  /** 删除进行中的链接 (防并发删除同一链接) */
  @Local deletingLink: string = '';
  /** 链接加载序号: 每次加载递增, 过期响应丢弃 (同 ChatInviteLinksPanel.linksSeq 先例) */
  private manageSeq: number = 0;

  /** 分享浮层链接加载序号: 每次打开递增, 过期响应丢弃 (同 manageSeq 先例) */
  private shareSeq: number = 0;
  /** 分享浮层各文件夹已有邀请链接 (文件夹 id → 列表; openShare 并行拉取, 失败保留空 → 行级回退新建) */
  @Local shareLinks: Map<number, FolderInviteLinkItem[]> = new Map();
  /** 分享浮层链接加载中 (行级「加载中…」; 批次完成/失败统一置 false) */
  @Local shareLoading: boolean = false;

  /** 文件夹缓存变更回调 (updateChatFolders 推送/缓存失效时重建列表) */
  private onChangeCb: (dialogs: TGDialog[]) => void = () => {
    this.rebuildFromCache();
  };
  /** 兜底刷新定时器: 推送未到达时延时补 loadFolders (避开 10s 冷却) */
  private fallbackTimer: number = 0;
  /** 兜底重试计数 (循环上限见 maxFallbackTries) */
  private fallbackTries: number = 0;
  /** 兜底循环重试次数上限: 1s 首查 + 每 10s 一次, 共 4 次后停止 */
  private readonly maxFallbackTries: number = 4;

  /** 生命周期: 面板挂载 (aboutToAppear) 订阅缓存变更回调并启动兜底刷新; 卸载 (aboutToDisappear)
   *  反向退订并清定时器。弹窗面板为自定义组件, 无页面级 onPageShow/onPageHide, 订阅/清理必须
   *  成对落在组件生命周期钩子, 防面板销毁后回调泄漏 */
  aboutToAppear(): void {
    this.refresh();
    // 兜底: 缓存刚清空/推送未到时空列表也走循环重试 (见 scheduleFallbackRefresh)
    this.scheduleFallbackRefresh();
    Dialogs.getInstance().onChanged(this.onChangeCb);
  }

  aboutToDisappear(): void {
    Dialogs.getInstance().removeListener(this.onChangeCb);
    if (this.fallbackTimer > 0) {
      clearTimeout(this.fallbackTimer);
      this.fallbackTimer = 0;
    }
  }

  private async refresh(): Promise<void> {
    try {
      // 文件夹由 updateChatFolders 推送缓存 (tl:10498), getChatListFolders 已不存在
      await Dialogs.getInstance().loadFolders();
      this.rebuildFromCache();
    } catch (e) {
      // 加载失败与真空态区分: 置失败标记, 兜底重试循环继续直到恢复
      this.loadFailed = true;
      this.folders = [];
    }
  }

  /** 从缓存重建列表 (refresh 与 updateChatFolders 推送共用) */
  private rebuildFromCache(): void {
    this.loadFailed = false;
    // 类型化标签 (Dialogs.getFolders 经 mapper tdFoldersToTabs 解析 name/icon, 不再手撕原始 JSON)
    const tabs = Dialogs.getInstance().getFolders();
    const list: FolderItem[] = [];
    const icons = new Map<number, string>();
    for (const f of tabs) {
      list.push({ id: f.id, title: f.name });
      icons.set(f.id, f.icon);
    }
    this.folders = list;
    this.folderIcons = icons;
  }

  /** 兜底刷新: 清缓存后不立即 loadFolders (10s 冷却内必返回空),
   *  1s 后列表仍空则每 10s 循环重试 (上限 maxFallbackTries 次), 列表非空/推送到达即停 */
  private scheduleFallbackRefresh(): void {
    if (this.fallbackTimer > 0) {
      clearTimeout(this.fallbackTimer);
      this.fallbackTimer = 0;
    }
    this.fallbackTries = 0;
    this.fallbackTimer = setTimeout(() => {
      this.fallbackTimer = 0;
      this.fallbackRetry();
    }, 1000) as number;
  }

  /** 单次兜底重试: 空列表时补 loadFolders, 冷却期内返回空则 10s 后再试 */
  private fallbackRetry(): void {
    if (this.folders.length > 0) return;
    this.fallbackTries++;
    if (this.fallbackTries > this.maxFallbackTries) {
      // 兜底耗尽仍为空: loadFolders 冷却期返回空不抛错 (refresh 不置失败), 补置失败态而非误导性空态
      this.loadFailed = true;
      return;
    }
    this.refresh();
    // 面板打开 10s 内的操作会命中 loadFolders 冷却 → 冷却结束后再试
    this.fallbackTimer = setTimeout(() => {
      this.fallbackTimer = 0;
      this.fallbackRetry();
    }, 10000) as number;
  }

  private async doCreate(): Promise<void> {
    if (this.creating) return;
    const t: string = this.newTitle.trim();
    if (t.length === 0) {
      // showToast 经组件 UIContext 的 getPromptAction() 调用, 优于全局 promptAction (kit-arkui.md §4.3)
      this.getUIContext().getPromptAction().showToast({ message: rs('folder_name_required', '请输入文件夹名称') });
      return;
    }
    this.creating = true;
    try {
      await TDLibService.getInstance().createChatFolder(t);
      this.newTitle = '';
      this.showCreate = false;
      // 清缓存后等 updateChatFolders 推送刷新 (loadFolders 有 10s 冷却, 立即调用必空)
      Dialogs.getInstance().invalidateFolders();
      this.scheduleFallbackRefresh();
      this.getUIContext().getPromptAction().showToast({ message: rs('folder_created', '文件夹已创建') });
    } catch (e) {
      // FILTERS_TOO_MUCH: 超过 chat_folder_count_max (默认 10 个) 上限, 明确提示而非泛化"创建失败"
      const err = e as TDError;
      const msg: string = err !== undefined && err !== null ? (err.message ?? '') : '';
      this.getUIContext().getPromptAction().showToast({
        message: msg.indexOf('FILTERS_TOO_MUCH') >= 0 ? rs('folder_limit_reached', '文件夹数量已达上限') : rs('create_failed', '创建失败')
      });
    } finally {
      this.creating = false;
    }
  }

  private async doRename(f: FolderItem): Promise<void> {
    const t: string = this.renameTitle.trim();
    if (t.length === 0) {
      this.getUIContext().getPromptAction().showToast({ message: rs('folder_name_required', '请输入文件夹名称') });
      return;
    }
    try {
      await TDLibService.getInstance().editChatFolder(f.id, t);
      this.renameId = -1;
      // 清缓存后等 updateChatFolders 推送刷新 (loadFolders 有 10s 冷却, 立即调用必空)
      Dialogs.getInstance().invalidateFolders();
      this.scheduleFallbackRefresh();
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: rs('rename_failed', '重命名失败') });
    }
  }

  private doDelete(f: FolderItem): void {
    // promptAction.showDialog (@kit.ArkUI) 官方语义: 弹系统对话框, 返回
    // Promise<ShowDialogSuccessResponse>, index = 点击按钮在 buttons 数组中的索引 (0 起, 此处
    // buttons[1]=删除); 经 getUIContext().getPromptAction() 调用 — 全局 promptAction.showDialog
    // API 18 已废弃, UIContext 绑定上下文明确 (kit-arkui.md §4.3)
    this.getUIContext().getPromptAction().showDialog({
      title: rs('delete_folder', '删除文件夹'),
      message: rs('delete_folder_confirm', `确定删除「${f.title}」？会话不会被删除，仅移出该文件夹。`, f.title),
      buttons: [
        { text: rs('cancel', '取消'), color: $r('app.color.pc_text_secondary') },
        { text: rs('delete', '删除'), color: $r('app.color.pc_red') },
      ],
    }).then(async (res: promptAction.ShowDialogSuccessResponse) => {
      if (res.index === 1) {
        try {
          await TDLibService.getInstance().deleteChatFolder(f.id);
          // 清缓存后等 updateChatFolders 推送刷新 (loadFolders 有 10s 冷却, 立即调用必空)
          Dialogs.getInstance().invalidateFolders();
          this.scheduleFallbackRefresh();
          this.getUIContext().getPromptAction().showToast({ message: rs('deleted', '已删除') });
        } catch (e) {
          this.getUIContext().getPromptAction().showToast({ message: rs('delete_failed', '删除失败') });
        }
      }
    }).catch(() => {});
  }

  /** 文件夹排序 (↑上移/↓下移, delta=-1/+1 → reorderChatFolders 全量顺序) */
  private async moveFolder(f: FolderItem, delta: number): Promise<void> {
    const idx = this.folders.indexOf(f);
    const to = idx + delta;
    if (idx < 0 || to < 0 || to >= this.folders.length) return;
    const ids: number[] = this.folders.map((x: FolderItem): number => x.id);
    const tmp = ids[idx];
    ids[idx] = ids[to];
    ids[to] = tmp;
    try {
      await TDLibService.getInstance().reorderChatFolders(ids);
      // 清缓存后等 updateChatFolders 推送刷新 (loadFolders 有 10s 冷却, 立即调用必空)
      Dialogs.getInstance().invalidateFolders();
      this.scheduleFallbackRefresh();
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: rs('sort_failed', '排序失败') });
    }
  }

  /** 文件夹图标显示 emoji (无自定义图标名/未识别 → 📁 回退) */
  private iconEmoji(folderId: number): string {
    const name = this.folderIcons.get(folderId) ?? '';
    for (const p of FOLDER_ICON_PRESETS) {
      if (p.name === name) return p.emoji;
    }
    return '📁';
  }

  /** 图标浮层目标文件夹 (列表刷新后 id 失效时返回 undefined, 防越界操作) */
  private iconTarget(): FolderItem | undefined {
    for (const f of this.folders) {
      if (f.id === this.iconId) return f;
    }
    return undefined;
  }

  /** 设置文件夹图标 (editChatFolder options 覆盖 icon:chatFolderIcon; name 空串=恢复默认。
   *  tl 核实: icon.name 需为 30 个预设图标名之一 (tl:3421-3423/3446), 原始 emoji 会被 TDLib
   *  以 "Invalid icon name specified" 拒收 (DialogFilter::create_dialog_filter), 故传输预设名。
   *  标题竞态: 面板缓存标题可能过期 (多设备重命名), 先 getChatFolder 拉服务端最新值再 edit,
   *  失败回退缓存值 (同 FolderRuleEditor currentTitle 修复先例) */
  private async doSetIcon(iconName: string): Promise<void> {
    const f = this.iconTarget();
    if (f === undefined) return;
    // Y02a 收敛: getChatFolder 封装; 失败回退缓存标题继续设图标
    let title: string = f.title;
    try {
      const res = await TDLibService.getInstance().getChatFolder(f.id);
      const name = res['name'] as Record<string, Object> | undefined;
      const nameText = name ? name['text'] as Record<string, Object> | undefined : undefined;
      if (nameText) {
        const t: string = String(nameText['text'] ?? '');
        if (t.length > 0) title = t;
      }
    } catch (e) {
      // 拉取失败: 回退缓存标题
    }
    try {
      await TDLibService.getInstance().editChatFolder(f.id, title, [], [], {
        'icon': { '@type': 'chatFolderIcon', 'name': iconName } as Record<string, Object>
      });
      this.iconId = -1;
      // 清缓存后等 updateChatFolders 推送刷新 (loadFolders 有 10s 冷却, 立即调用必空)
      Dialogs.getInstance().invalidateFolders();
      this.scheduleFallbackRefresh();
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: rs('icon_set_failed', '图标设置失败') });
    }
  }

  /** 分享文件夹新建链接: 仅该文件夹无已有链接时调用 (fix-42: 有已有链接走行内复制, 见
   *  loadShareLinks)。链接生成收敛至 TGLinkRouter.createFolderInviteLink (R53-067 分享侧封装:
   *  getChatsForChatFolderInviteLink → createChatFolderInviteLink tl:13184/13190; 失败/无可分享
   *  会话返回空串, 提示文案由调用方决定) → 剪贴板复制 + toast (剪贴板复制与 UI 关注点分离, 留在面板) */
  private async doShare(f: FolderItem): Promise<void> {
    if (this.sharing) return;
    this.sharing = true;
    try {
      // 空串 = 无可分享会话或生成失败 (封装内已 L.error 落日志), 统一提示"分享失败"而非细分误导
      const link: string = await TGLinkRouter.createFolderInviteLink(f.id, f.title);
      if (link.length === 0) {
        this.getUIContext().getPromptAction().showToast({ message: rs('folder_share_failed', '分享失败') });
        return;
      }
      await this.copyText(link);
      this.showShare = false;
      this.getUIContext().getPromptAction().showToast({ message: rs('folder_link_copied', '邀请链接已复制') });
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: rs('folder_share_failed', '分享失败') });
    } finally {
      this.sharing = false;
    }
  }

  /** 打开分享浮层: 显隐 + 重置已有链接缓存 + 并行拉取各文件夹邀请链接 (fix-42: 每文件夹上限 3 条
   *  premiumLimitTypeChatFolderInviteLinkCount, 有链接直接列已有点击复制, 无则保留新建按钮,
   *  避免每点一次生成新链接超限报错「分享失败」) */
  private openShare(): void {
    this.showShare = true;
    this.shareLinks = new Map();
    this.loadShareLinks();
  }

  /** 并行加载分享浮层各文件夹邀请链接 (TDLibService.getChatFolderInviteLinks 契约见 fix-10:
   *  getChatFolderInviteLinks tl:13193 → chatFolderInviteLinks{invite_links} tl:3464;
   *  逐文件夹并行 (上限 10 文件夹 × 1 请求), 单文件夹失败不影响其他 (保留空 → 行级回退新建);
   *  shareSeq 防过期响应覆盖新列表, 同 manageSeq 先例) */
  private async loadShareLinks(): Promise<void> {
    this.shareSeq++;
    const seq = this.shareSeq;
    this.shareLoading = true;
    await Promise.all(this.folders.map(async (f: FolderItem): Promise<void> => {
      try {
        const res = await TDLibService.getInstance().getChatFolderInviteLinks(f.id);
        if (seq !== this.shareSeq) return;
        const raw = res['invite_links'] as Record<string, Object>[] | undefined;
        const list: FolderInviteLinkItem[] = [];
        if (raw !== undefined) {
          for (const r of raw) {
            list.push({
              link: String(r['invite_link'] ?? ''),
              name: String(r['name'] ?? ''),
              chatIds: (r['chat_ids'] as number[] | undefined) ?? [],
            });
          }
        }
        // @State Map 整体重建赋值触发 UI 刷新 (同 folderIcons 重建先例, 避免原位 set 不刷新)
        const next = new Map<number, FolderInviteLinkItem[]>();
        this.shareLinks.forEach((v: FolderInviteLinkItem[], k: number) => { next.set(k, v); });
        next.set(f.id, list);
        this.shareLinks = next;
      } catch (e) {
        // 单文件夹加载失败: 保留空 → 行级回退「复制链接」新建 (原行为)
      }
    }));
    if (seq === this.shareSeq) {
      this.shareLoading = false;
    }
  }

  /** 剪贴板写 (分享/管理链接列表共用; 失败向上抛由调用方决定提示):
   *  ---- @kit.BasicServicesKit pasteboard (createData/setData 均 API 9+) ----
   *  用法: createData(MIMETYPE_TEXT_PLAIN, link) 构造纯文本剪贴板数据,
   *    getSystemPasteboard().setData() 异步写入系统剪贴板 (普通文本无需授权, 失败 reject);
   *  官方建议: harmonyos-docs/zh-cn/application-dev/reference/apis-basic-services-kit/js-apis-pasteboard.md
   *    (createData<sup>9+</sup> / SystemPasteboard.setData<sup>9+</sup>; 仅读剪贴板需 PasteButton 授权) */
  private async copyText(link: string): Promise<void> {
    const data = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, link);
    await pasteboard.getSystemPasteboard().setData(data);
  }

  /** 管理浮层: 选文件夹 → 切到链接列表并全量加载 (每次打开均拉最新, 覆盖分享后新增链接) */
  private openManage(f: FolderItem): void {
    this.manageFolderId = f.id;
    this.loadManageLinks();
  }

  /** 加载目标文件夹邀请链接列表 (TDLibService.getChatFolderInviteLinks 契约见 fix-10:
   *  getChatFolderInviteLinks tl:13193 → chatFolderInviteLinks{invite_links} tl:3464;
   *  失败置失败态与空态区分, 空数组走空态; manageSeq 防过期响应覆盖新列表) */
  private async loadManageLinks(): Promise<void> {
    this.manageSeq++;
    const seq = this.manageSeq;
    this.manageLoading = true;
    this.manageLoadFailed = false;
    try {
      const res = await TDLibService.getInstance().getChatFolderInviteLinks(this.manageFolderId);
      if (seq !== this.manageSeq) return;
      const raw = res['invite_links'] as Record<string, Object>[] | undefined;
      const list: FolderInviteLinkItem[] = [];
      if (raw !== undefined) {
        for (const r of raw) {
          list.push({
            link: String(r['invite_link'] ?? ''),
            name: String(r['name'] ?? ''),
            chatIds: (r['chat_ids'] as number[] | undefined) ?? [],
          });
        }
      }
      this.manageLinks = list;
    } catch (e) {
      if (seq !== this.manageSeq) return;
      this.manageLoadFailed = true;
      this.manageLinks = [];
    } finally {
      if (seq === this.manageSeq) {
        this.manageLoading = false;
      }
    }
  }

  /** 管理列表复制链接 → 剪贴板 + toast (复制失败静默, 同 ChatInviteLinksPanel.copyLink 先例) */
  private async copyManageLink(link: string): Promise<void> {
    try {
      await this.copyText(link);
      this.getUIContext().getPromptAction().showToast({ message: rs('folder_link_copied', '邀请链接已复制') });
    } catch (e) {
      // 复制失败静默
    }
  }

  /** fix-42: 分享浮层行内首条已有邀请链接 (空串 = 无已有链接, 走新建; build UI 语法块内不可写 const) */
  private firstShareLink(folderId: number): string {
    const links = this.shareLinks.get(folderId) ?? [];
    return links.length > 0 ? links[0].link : '';
  }

  /** 删除邀请链接 (deleteChatFolderInviteLink tl:13205, 删除不可逆, 先确认;
   *  成功后本地移除条目防全量重载, 同 ChatInviteLinksPanel.deleteRevoked 先例) */
  private doDeleteLink(item: FolderInviteLinkItem): void {
    if (this.deletingLink.length > 0) return;
    // promptAction.showDialog (@kit.ArkUI): 经 getUIContext().getPromptAction() 调用 (全局
    // promptAction API 18 已废弃), index = 点击按钮在 buttons 数组中的索引 (0 起, buttons[1]=删除)
    this.getUIContext().getPromptAction().showDialog({
      title: rs('folder_link_delete', '删除链接'),
      message: rs('folder_link_delete_confirm',
        `确定删除「${item.name.length > 0 ? item.name : item.link}」？该链接将立即失效，不可恢复。`),
      buttons: [
        { text: rs('cancel', '取消'), color: $r('app.color.pc_text_secondary') },
        { text: rs('delete', '删除'), color: $r('app.color.pc_red') },
      ],
    }).then(async (res: promptAction.ShowDialogSuccessResponse) => {
      if (res.index !== 1) return;
      if (this.deletingLink.length > 0) return;
      this.deletingLink = item.link;
      try {
        await TDLibService.getInstance().deleteChatFolderInviteLink(this.manageFolderId, item.link);
        const idx = this.manageLinks.findIndex((l: FolderInviteLinkItem): boolean => l.link === item.link);
        if (idx >= 0) {
          this.manageLinks.splice(idx, 1); // 本地清理条目 (@State 数组 splice 触发 UI 刷新)
        }
        this.getUIContext().getPromptAction().showToast({ message: rs('deleted', '已删除') });
      } catch (e) {
        this.getUIContext().getPromptAction().showToast({ message: rs('delete_failed', '删除失败') });
      } finally {
        this.deletingLink = '';
      }
    }).catch(() => {});
  }

  /** 头部「⋯」更多菜单 (fix-20: 卡片 maxWidth 360 下「分享/管理邀请链接/＋新建」三按钮实测
   *  占 ~300px, 内容区仅 328px 拥挤, 折叠为系统菜单; 范式同 TGDialogMenu.showDialogMuteMenu /
   *  DialogsScreen.batchMuteAction, 三入口行为与改前文本按钮一致) */
  private openHeaderMenu(): void {
    const btnShare: promptAction.Button = { text: rs('folder_share', '分享'), color: $r('app.color.pc_text') };
    const btnManage: promptAction.Button = { text: rs('folder_manage_links', '管理邀请链接'), color: $r('app.color.pc_text') };
    const btnNew: promptAction.Button = { text: rs('folder_new', '＋ 新建'), color: $r('app.color.pc_text') };
    const buttons: [promptAction.Button, promptAction.Button?, promptAction.Button?, promptAction.Button?, promptAction.Button?, promptAction.Button?] = [
      btnShare, btnManage, btnNew, undefined, undefined, undefined
    ];
    // ---- @kit.ArkUI getUIContext().getPromptAction().showActionMenu (since 11) ----
    // 用法: 系统动作菜单, buttons 为 6 元组 (上限 6 项, 缺位 undefined), 返回 index = 按钮
    //   序号 (0 起, <0 外点取消); 官方建议: 模块级 promptAction.showActionMenu API 18 已废弃,
    //   经 UIContext 绑定上下文调用 (kit-arkui.md §4.3) — 同 TGDialogMenu 批注先例
    this.getUIContext().getPromptAction().showActionMenu({
      title: rs('settings_folders', '文件夹'),
      buttons: buttons
    }).then((res: promptAction.ActionMenuSuccessResponse) => {
      if (res.index < 0) return; // 外点取消
      // 分享/管理需有文件夹; 新建不受限 (空文件夹也能建)
      if (res.index !== 2 && this.folders.length === 0) {
        this.getUIContext().getPromptAction().showToast({ message: rs('folder_empty_menu_hint', '暂无文件夹，点击右上角「⋯」菜单新建') });
        return;
      }
      if (res.index === 0) {
        this.openShare();
      } else if (res.index === 1) {
        this.manageFolderId = -1;
        this.showManage = true;
      } else if (res.index === 2) {
        this.showCreate = !this.showCreate;
        this.newTitle = '';
      }
    }).catch(() => {});
  }

  /** 主卡片文件夹列表视口上限 (vp): sheetHeight - 固定 chrome (头部 44 + 卡片 padding 上下 24;
   *  新建输入行 42 计入)。列表满 (上限 10 文件夹 × 行高 46) 且 Sheet 矮 (小屏 <720vp 的 MEDIUM
   *  detent) 时视口收窄, 列表内部滚动而非头尾被裁切; 下限 100 防未测量/极矮 detent 为负 */
  private mainListMaxH(): number {
    return Math.max(this.sheetHeight - (this.showCreate ? 110 : 68), 100);
  }

  /** 分享/管理浮层卡片列表视口上限 (vp): sheetHeight - 固定 chrome (头部 34 + 下边距 10 +
   *  卡片 padding 32 = 76); 满列表 (10 文件夹 × 行高 40) 时内部滚动, 不裁切 (同 mainListMaxH) */
  private overlayListMaxH(): number {
    return Math.max(this.sheetHeight - 76, 100);
  }

  /** 图标选择浮层网格视口上限 (vp): sheetHeight - 固定 chrome (头部 34 + 下边距 10 + padding 32
   *  + 底部「恢复默认图标」行 ~28 = 104); 30 预设图标网格超限时内部滚动, 「恢复默认」恒可见 */
  private iconGridMaxH(): number {
    return Math.max(this.sheetHeight - 104, 100);
  }

  build() {
    Stack() {
      // 遮罩
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor($r('app.color.pc_overlay'))
        .onClick(() => { this.onClose(); })

      // 卡片
      Column() {
        Row() {
          Text(rs('settings_folders', '文件夹'))
            .fontSize(16)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.pc_text'))
            .layoutWeight(1)
          // fix-20: 「分享/管理邀请链接/＋新建」三按钮 360px 下拥挤, 折叠为「⋯」系统菜单 (见 openHeaderMenu)
          Text('⋯')
            .fontSize(18)
            .fontColor($r('app.color.pc_text_secondary'))
            .width(28)
            .textAlign(TextAlign.Center)
            .onClick(() => { this.openHeaderMenu(); })
            .accessibilityText(rs('folder_header_more', '更多操作'))
        }
        .width('100%')
        .height(44)
        .padding({ left: 16, right: 16 })

        // 新建输入行
        if (this.showCreate) {
          Row() {
            TextInput({ text: this.newTitle, placeholder: rs('folder_name', '文件夹名称') })
              .layoutWeight(1)
              .height(34)
              .fontSize(13)
              .onChange((v: string) => { this.newTitle = v; })
              .onSubmit(() => { this.doCreate(); })
            Button(this.creating ? rs('creating', '创建中…') : rs('create', '创建'))
              .fontSize(12)
              .height(34)
              .fontColor(Color.White)
              .backgroundColor($r('app.color.pc_accent'))
              .margin({ left: 8 })
              .onClick(() => { this.doCreate(); })
          }
          .width('100%')
          .padding({ left: 16, right: 16, bottom: 8 })
        }

        // 文件夹列表 (视口上限按 Sheet 实测高度自适应: 满列表 + 小屏 detents 时内部滚动, 不裁切, 见 mainListMaxH)
        Scroll() {
          Column() {
            if (this.loadFailed) {
              Text(rs('folders_load_failed', '文件夹加载失败，请稍后重试'))
                .fontSize(12)
                .fontColor($r('app.color.pc_text_hint'))
                .padding(20)
            } else if (this.folders.length === 0) {
              // fix-42: 新建入口已折叠进头部「⋯」菜单, 提示同步更新 (原 folders_empty_hint 文案过时)
              Text(rs('folder_empty_menu_hint', '暂无文件夹，点击右上角「⋯」菜单新建'))
                .fontSize(12)
                .fontColor($r('app.color.pc_text_hint'))
                .padding(20)
            } else {
              ForEach(this.folders, (f: FolderItem, index: number) => {
                Stack() {
                  FolderItemRow({
                    folder: f,
                    index: index,
                    total: this.folders.length,
                    renaming: this.renameId === f.id,
                    renameTitle: this.renameTitle,
                    onStartRename: () => {
                      this.renameId = f.id;
                      this.renameTitle = f.title;
                    },
                    onRenameText: (v: string) => { this.renameTitle = v; },
                    onConfirmRename: () => { this.doRename(f); },
                    onCancelRename: () => { this.renameId = -1; },
                    onOpenRules: () => {
                      this.ruleId = f.id;
                      this.ruleTitle = f.title;
                    },
                    onMoveStep: (delta: number) => { this.moveFolder(f, delta); },
                    onDelete: () => { this.doDelete(f); }
                  })
                  // 行首图标位叠层: 展示当前 emoji 图标 (无自定义时 📁), 点击打开图标选择弹层
                  // (FolderItemRow 行首为固定系统符号, 叠层覆盖实现可点击的 emoji 图标; 重命名行除外)
                  if (this.renameId !== f.id) {
                    Text(this.iconEmoji(f.id))
                      .fontSize(16)
                      .width(32)
                      .height(46)
                      .lineHeight(46)
                      .textAlign(TextAlign.Center)
                      .position({ x: 8, y: 0 })
                      .onClick(() => { this.iconId = f.id; })
                      .accessibilityText(rs('folder_icon', '文件夹图标'))
                  }
                }
                .width('100%')
              }, (f: FolderItem) => String(f.id))
            }
          }
          .width('100%')
        }
        .width('100%')
        .constraintSize({ maxHeight: this.mainListMaxH() })
        .scrollBar(BarState.Off)
      }
      .width('100%')
      .constraintSize({ maxWidth: 360 })
      .padding({ top: 14, bottom: 10 })
      .backgroundColor($r('app.color.pc_header'))
      .borderRadius(14)
      .shadow({ radius: 32, color: $r('app.color.pc_shadow') })
      .alignItems(HorizontalAlign.Start)

      // 规则编辑浮层: 编辑 include/exclude 会话规则, 保存后刷新列表与缓存
      // (FolderRuleEditor 独立组件文件, 含排除规则)
      if (this.ruleId >= 0) {
        FolderRuleEditor({
          folderId: this.ruleId,
          folderTitle: this.ruleTitle,
          onClose: () => { this.ruleId = -1; },
          onSaved: () => {
            this.ruleId = -1;
            // 清缓存后等 updateChatFolders 推送刷新 (loadFolders 有 10s 冷却, 立即调用必空)
            Dialogs.getInstance().invalidateFolders();
            this.scheduleFallbackRefresh();
          }
        })
      }

      // 图标选择浮层: 预置 emoji 网格 (PC_33 #28), 选中即 editChatFolder 写入 icon (见 doSetIcon)
      if (this.iconId >= 0) {
        Column()
          .width('100%')
          .height('100%')
          .backgroundColor($r('app.color.pc_overlay'))
          .onClick(() => { this.iconId = -1; })
        Column() {
          Row() {
            Text(rs('folder_icon', '文件夹图标'))
              .fontSize(16)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('app.color.pc_text'))
              .layoutWeight(1)
            Text('✕')
              .fontSize(18)
              .fontColor($r('app.color.pc_text_secondary'))
              .width(28)
              .textAlign(TextAlign.Center)
              .onClick(() => { this.iconId = -1; })
              .accessibilityText(rs('close', '关闭'))
          }
          .width('100%')
          .height(34)
          .margin({ bottom: 10 })
          // 30 预设图标网格 (内容宽 320 ÷ 46 = 每行 6 个 → 5 行 × 52 行距 ≈ 260): 小屏 Sheet
          // detents 下超限, 内部滚动不裁切, 底部「恢复默认图标」行恒可见 (视口上限见 iconGridMaxH)
          Scroll() {
            Flex({ wrap: FlexWrap.Wrap, justifyContent: FlexAlign.SpaceBetween }) {
              ForEach(FOLDER_ICON_PRESETS, (p: FolderIconPreset) => {
                Text(p.emoji)
                  .fontSize(20)
                  .width(46)
                  .height(44)
                  .lineHeight(44)
                  .textAlign(TextAlign.Center)
                  // 行间距: FlexOptions 无 rowGap (ArkTS 编译报错), 以子项 bottom margin 实现
                  .margin({ bottom: 8 })
                  .borderRadius(8)
                  .border({
                    width: this.folderIcons.get(this.iconId) === p.name ? 2 : 1,
                    color: this.folderIcons.get(this.iconId) === p.name
                      ? $r('app.color.pc_accent') : $r('app.color.pc_divider')
                  })
                  .onClick(() => { this.doSetIcon(p.name); })
              }, (p: FolderIconPreset) => p.name)
            }
            .width('100%')
          }
          .width('100%')
          .constraintSize({ maxHeight: this.iconGridMaxH() })
          .scrollBar(BarState.Off)
          Text(rs('folder_icon_reset', '恢复默认图标'))
            .fontSize(12)
            .fontColor($r('app.color.pc_accent'))
            .width('100%')
            .textAlign(TextAlign.Center)
            .padding({ top: 12 })
            .onClick(() => { this.doSetIcon(''); })
        }
        .width('100%')
        .constraintSize({ maxWidth: 352 })
        .padding(16)
        .backgroundColor($r('app.color.pc_header'))
        .borderRadius(14)
        .shadow({ radius: 32, color: $r('app.color.pc_shadow') })
      }

      // 分享浮层: 头部「⋯」菜单「分享」打开, 打开时并行拉取各文件夹已有邀请链接 —
      // 有链接直接列已有点击复制, 无则保留新建按钮 (见 openShare/loadShareLinks/doShare)
      if (this.showShare) {
        Column()
          .width('100%')
          .height('100%')
          .backgroundColor($r('app.color.pc_overlay'))
          .onClick(() => { this.showShare = false; })
        Column() {
          Row() {
            Text(rs('folder_share_title', '分享文件夹'))
              .fontSize(16)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('app.color.pc_text'))
              .layoutWeight(1)
            Text('✕')
              .fontSize(18)
              .fontColor($r('app.color.pc_text_secondary'))
              .width(28)
              .textAlign(TextAlign.Center)
              .onClick(() => { this.showShare = false; })
              .accessibilityText(rs('close', '关闭'))
          }
          .width('100%')
          .height(34)
          .margin({ bottom: 10 })
          // 文件夹选择列表: 满列表 (10 文件夹 × 行高 40) + 小屏 Sheet 时内部滚动, 不裁切 (视口上限见 overlayListMaxH)
          Scroll() {
            Column() {
              ForEach(this.folders, (f: FolderItem) => {
                Row() {
                  Text(this.iconEmoji(f.id))
                    .fontSize(16)
                    .width(28)
                  Text(f.title)
                    .fontSize(14)
                    .fontColor($r('app.color.pc_text'))
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .layoutWeight(1)
                    .margin({ left: 10 })
                  if (this.shareLoading) {
                    Text(rs('folder_links_loading', '加载中…'))
                      .fontSize(11)
                      .fontColor($r('app.color.pc_text_hint'))
                  } else {
                    // fix-42: 已有链接直接列已有点击复制 (避免重复新建撞 3 条上限报错「分享失败」);
                    // const 语句不允许在 build UI 语法块内, 经方法取值
                    if (this.firstShareLink(f.id).length > 0) {
                      Text(this.firstShareLink(f.id))
                        .fontSize(11)
                        .fontColor($r('app.color.pc_accent'))
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                        .constraintSize({ maxWidth: 150 })
                        .onClick(() => { this.copyManageLink(this.firstShareLink(f.id)); })
                        .accessibilityText(rs('folder_copy_link', '复制链接'))
                    } else {
                      Text(this.sharing ? rs('folder_share_creating', '生成中…') : rs('folder_copy_link', '复制链接'))
                        .fontSize(12)
                        .fontColor($r('app.color.pc_accent'))
                        .onClick(() => { this.doShare(f); })
                    }
                  }
                }
                .width('100%')
                .height(40)
              }, (f: FolderItem) => String(f.id))
            }
            .width('100%')
          }
          .width('100%')
          .constraintSize({ maxHeight: this.overlayListMaxH() })
          .scrollBar(BarState.Off)
        }
        .width('100%')
        .constraintSize({ maxWidth: 352 })
        .padding(16)
        .backgroundColor($r('app.color.pc_header'))
        .borderRadius(14)
        .shadow({ radius: 32, color: $r('app.color.pc_shadow') })
      }

      // 管理邀请链接浮层: 头部「管理邀请链接」打开, 先选文件夹 (同分享浮层行样式), 选中后
      // 切到该文件夹邀请链接列表 (加载/空态/失败态 + 复制/删除, 见 loadManageLinks/doDeleteLink)
      if (this.showManage) {
        Column()
          .width('100%')
          .height('100%')
          .backgroundColor($r('app.color.pc_overlay'))
          .onClick(() => { this.showManage = false; })
        Column() {
          Row() {
            // 列表视图返回文件夹选择 (层级内切换, 不关浮层)
            if (this.manageFolderId >= 0) {
              Text('‹')
                .fontSize(18)
                .fontColor($r('app.color.pc_text_secondary'))
                .width(28)
                .textAlign(TextAlign.Center)
                .onClick(() => { this.manageFolderId = -1; })
                .accessibilityText(rs('folder_links_back', '返回'))
            }
            Text(rs('folder_manage_links', '管理邀请链接'))
              .fontSize(16)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('app.color.pc_text'))
              .layoutWeight(1)
            Text('✕')
              .fontSize(18)
              .fontColor($r('app.color.pc_text_secondary'))
              .width(28)
              .textAlign(TextAlign.Center)
              .onClick(() => { this.showManage = false; })
              .accessibilityText(rs('close', '关闭'))
          }
          .width('100%')
          .height(34)
          .margin({ bottom: 10 })

          if (this.manageFolderId < 0) {
            // 文件夹选择: 点「管理」进入该文件夹链接列表 (每次进入全量加载);
            // 满列表 (10 文件夹 × 行高 40) + 小屏 Sheet 时内部滚动, 不裁切 (视口上限见 overlayListMaxH)
            Scroll() {
              Column() {
                ForEach(this.folders, (f: FolderItem) => {
                  Row() {
                    Text(this.iconEmoji(f.id))
                      .fontSize(16)
                      .width(28)
                    Text(f.title)
                      .fontSize(14)
                      .fontColor($r('app.color.pc_text'))
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                      .layoutWeight(1)
                      .margin({ left: 10 })
                    Text(rs('folder_link_manage', '管理'))
                      .fontSize(12)
                      .fontColor($r('app.color.pc_accent'))
                      .onClick(() => { this.openManage(f); })
                  }
                  .width('100%')
                  .height(40)
                }, (f: FolderItem) => String(f.id))
              }
              .width('100%')
            }
            .width('100%')
            .constraintSize({ maxHeight: this.overlayListMaxH() })
            .scrollBar(BarState.Off)
          } else if (this.manageLoading) {
            Text(rs('folder_links_loading', '加载中…'))
              .fontSize(12)
              .fontColor($r('app.color.pc_text_hint'))
              .padding(20)
          } else if (this.manageLoadFailed) {
            Column() {
              Text(rs('folder_links_load_failed', '邀请链接加载失败'))
                .fontSize(12)
                .fontColor($r('app.color.pc_text_hint'))
              Text(rs('folder_links_retry', '点击重试'))
                .fontSize(12)
                .fontColor($r('app.color.pc_accent'))
                .margin({ top: 6 })
                .onClick(() => { this.loadManageLinks(); })
            }
            .width('100%')
            .padding(20)
          } else if (this.manageLinks.length === 0) {
            Text(rs('folder_links_empty', '暂无邀请链接，可在「分享」中创建'))
              .fontSize(12)
              .fontColor($r('app.color.pc_text_hint'))
              .padding(20)
          } else {
            // 链接列表: 条目多 (每文件夹上限 3 条, 可多文件夹累积) + 小屏 Sheet 时内部滚动, 不裁切 (视口上限见 overlayListMaxH)
            Scroll() {
              Column() {
                ForEach(this.manageLinks, (item: FolderInviteLinkItem) => {
                  Row() {
                    Column() {
                      Text(item.name.length > 0 ? item.name : item.link)
                        .fontSize(13)
                        .fontColor($r('app.color.pc_text'))
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                      Text(item.link)
                        .fontSize(11)
                        .fontColor($r('app.color.pc_text_hint'))
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                        .margin({ top: 2 })
                      if (item.chatIds.length > 0) {
                        Text(String(item.chatIds.length) + rs('folder_link_chats_suffix', ' 个会话'))
                          .fontSize(10)
                          .fontColor($r('app.color.pc_text_hint'))
                          .margin({ top: 2 })
                      }
                    }
                    .layoutWeight(1)
                    .alignItems(HorizontalAlign.Start)
                    Row() {
                      Text(rs('folder_copy_link', '复制链接'))
                        .fontSize(11)
                        .fontColor($r('app.color.pc_accent'))
                        .onClick(() => { this.copyManageLink(item.link); })
                      Text(this.deletingLink === item.link ? rs('folder_links_deleting', '删除中…') : rs('delete', '删除'))
                        .fontSize(11)
                        .fontColor(this.deletingLink === item.link ? $r('app.color.pc_text_hint') : $r('app.color.pc_red'))
                        .margin({ left: 8 })
                        .onClick(() => { this.doDeleteLink(item); })
                    }
                    .margin({ left: 8 })
                  }
                  .width('100%')
                  .padding({ top: 6, bottom: 6 })
                }, (item: FolderInviteLinkItem) => item.link)
              }
              .width('100%')
            }
            .width('100%')
            .constraintSize({ maxHeight: this.overlayListMaxH() })
            .scrollBar(BarState.Off)
          }
        }
        .width('100%')
        .constraintSize({ maxWidth: 352 })
        .padding(16)
        .backgroundColor($r('app.color.pc_header'))
        .borderRadius(14)
        .shadow({ radius: 32, color: $r('app.color.pc_shadow') })
      }
    }
    .width('100%')
    .height('100%')
    // 实测 Sheet 内容区高度 (首次布局 + detent 拖动/窗口变化触发; 0/抖动跳过, 同 WallpaperCloudGrid 先例),
    // 驱动各列表视口自适应 (见 mainListMaxH/overlayListMaxH/iconGridMaxH)
    .onAreaChange((oldV: Area, newV: Area) => {
      const h = newV.height as number;
      if (h > 0 && Math.abs(h - this.sheetHeight) > 0.5) {
        this.sheetHeight = h;
      }
    })
  }
}


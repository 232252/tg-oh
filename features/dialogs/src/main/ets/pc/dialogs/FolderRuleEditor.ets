import { TDLibService, TDError, rs } from '@tgoh/core';
import { Dialogs } from '@tgoh/core';
import { TGDialog } from '@tgoh/core';
import { tdChatToTGDialog } from '@tgoh/core';
import { PCAvatar } from '@tgoh/uicomponents';
import { PCDialogDataSource } from '@tgoh/utils';
import { rsPlural } from '@tgoh/utils';
import { FolderExcludeRules } from './FolderExcludeRules';

/**
 * 文件夹规则编辑器 (独立组件)
 * include/exclude 会话规则编辑
 * - 包含/排除分区切换 (互斥: 加入当前分区时从另一分区移除)
 * - 搜索会话 + 按链接/用户名添加
 * - 排除规则开关: 排除静音/已读/归档会话, 保存时并入 options
 * - 保存前与原规则比对, 未修改直接关闭 (editChatFolder 空数组不覆盖规则)
 */
@ComponentV2
export struct FolderRuleEditor {
  @Param folderId: number = -1;
  @Param folderTitle: string = '';
  @Param onClose: () => void = () => {};
  @Param onSaved: () => void = () => {};
  @Local chats: TGDialog[] = [];
  /** LazyForEach 数据源 (候选列表懒加载, 千会话只渲染可视区) */
  private chatsDs: PCDialogDataSource<TGDialog> = new PCDialogDataSource<TGDialog>();
  /** 按链接添加但不在 Dialogs 缓存中的会话 (onChanged 全量替换候选时保留) */
  @Local extraChats: TGDialog[] = [];
  /** Dialogs 变更回调: 10s 冷却期 load 延迟完成/新会话推送时刷新候选 (原: 永久"暂无会话") */
  private onDialogsCb: (dialogs: TGDialog[]) => void = () => {
    this.refreshChats();
  };
  @Local includedIds: number[] = [];
  @Local excludedIds: number[] = [];
  @Local origIncluded: number[] = [];
  @Local origExcluded: number[] = [];
  /** 排除规则开关: 排除静音/已读/归档会话, 保存时并入 options */
  @Local excludeMuted: boolean = false;
  @Local excludeRead: boolean = false;
  @Local excludeArchived: boolean = false;
  @Local origExcludeMuted: boolean = false;
  @Local origExcludeRead: boolean = false;
  @Local origExcludeArchived: boolean = false;
  /** 保存时使用的标题 (getChatFolder 服务端最新值, 避免覆盖成面板旧名) */
  @Local currentTitle: string = '';
  /** 0=包含, 1=排除 */
  @Local tab: number = 0;
  @Local searchQuery: string = '';
  /** 按链接添加 (输入 @username / t.me/xxx → searchPublicChat → 加入当前分区) */
  @Local linkQuery: string = '';
  @Local linkBusy: boolean = false;
  @Local saving: boolean = false;
  @Local ready: boolean = false;
  @Local hoveredId: number = -1;

  /** i18n: 复数文案取词 (rsPlural 三级回退; host 空守卫防 getHostContext()! 非空断言, 与 rs 同款模式) */
  private rsPluralText(key: string, n: number, fallback: string): string {
    const host = this.getUIContext().getHostContext();
    if (host) {
      return rsPlural(host.resourceManager, key, n, fallback);
    }
    return fallback;
  }

  aboutToAppear(): void {
    this.currentTitle = this.folderTitle;
    // 先订阅再加载: 冷却期 load 延迟完成会走 onChanged 回调刷新, 不丢列表
    Dialogs.getInstance().onChanged(this.onDialogsCb);
    this.loadData();
  }

  aboutToDisappear(): void {
    Dialogs.getInstance().removeListener(this.onDialogsCb);
  }

  /** 候选列表 = Dialogs 缓存 + 按链接添加的额外会话 (onChanged/load 完成后统一刷新) */
  private refreshChats(): void {
    const base: TGDialog[] = Dialogs.getInstance().getList();
    const extras: TGDialog[] = [];
    for (const c of this.extraChats) {
      if (base.findIndex((b: TGDialog): boolean => b.id === c.id) < 0) {
        extras.push(c);
      }
    }
    this.chats = base.concat(extras);
    this.pushFiltered();
  }

  /** 搜索过滤结果写入 LazyForEach 数据源 (搜索变更/候选刷新共用) */
  private pushFiltered(): void {
    this.chatsDs.update(this.filtered);
  }

  private async loadData(): Promise<void> {
    try {
      // 会话候选: Dialogs 缓存列表, 未加载则先 load
      // (10s 冷却期内 load 安排延迟重试, 完成后经 onChanged 回调刷新, 不卡"暂无会话")
      if (Dialogs.getInstance().getList().length === 0) {
        await Dialogs.getInstance().load();
      }
      this.refreshChats();
    } catch (e) {
      this.chats = [];
    }
    // 现有规则预填 (只读 getChatFolder; 失败不阻塞编辑, 按空规则处理); Y02a 收敛走封装
    try {
      const res = await TDLibService.getInstance().getChatFolder(this.folderId);
      const inc: number[] = (res['included_chat_ids'] as number[]) ?? [];
      const exc: number[] = (res['excluded_chat_ids'] as number[]) ?? [];
      this.includedIds = inc;
      this.excludedIds = exc;
      this.origIncluded = inc.slice();
      this.origExcluded = exc.slice();
      // 排除规则回填: 读回服务端原值, 未改动时不覆盖
      this.excludeMuted = (res['exclude_muted'] as boolean) === true;
      this.excludeRead = (res['exclude_read'] as boolean) === true;
      this.excludeArchived = (res['exclude_archived'] as boolean) === true;
      this.origExcludeMuted = this.excludeMuted;
      this.origExcludeRead = this.excludeRead;
      this.origExcludeArchived = this.excludeArchived;
      const name = res['name'] as Record<string, Object> | undefined;
      const nameText = name ? name['text'] as Record<string, Object> | undefined : undefined;
      if (nameText) {
        const t: string = String(nameText['text'] ?? this.folderTitle);
        if (t.length > 0) this.currentTitle = t;
      }
    } catch (e) {
      // 预填失败: 保留空规则, 保存时按用户所选覆盖
    }
    this.ready = true;
  }

  /** 当前分区已选 id 列表 */
  private get activeIds(): number[] {
    return this.tab === 0 ? this.includedIds : this.excludedIds;
  }

  private get filtered(): TGDialog[] {
    const q: string = this.searchQuery.trim().toLowerCase();
    if (q.length === 0) return this.chats;
    const result: TGDialog[] = [];
    for (const d of this.chats) {
      if (d.title.toLowerCase().includes(q)) {
        result.push(d);
      }
    }
    return result;
  }

  /** 会话归属互斥: 加入当前分区时从另一分区移除 (included/excluded 不应同时存在) */
  private toggleChat(id: number): void {
    const inc: number[] = this.includedIds;
    const exc: number[] = this.excludedIds;
    if (this.tab === 0) {
      if (inc.indexOf(id) >= 0) {
        this.includedIds = inc.filter((v: number) => v !== id);
      } else {
        this.includedIds = inc.concat([id]);
        this.excludedIds = exc.filter((v: number) => v !== id);
      }
    } else {
      if (exc.indexOf(id) >= 0) {
        this.excludedIds = exc.filter((v: number) => v !== id);
      } else {
        this.excludedIds = exc.concat([id]);
        this.includedIds = inc.filter((v: number) => v !== id);
      }
    }
    // ---- IDataSource.onDataChange (LazyForEach 增量刷新) ----
    // 用法: 行键 String(d.id) 不变时 LazyForEach 不会重建行, 点选/取消后 ✓ 无视觉反馈,
    //   必须按 DS 当前内容查下标并 notifyChange 单行 (对齐 GroupCreatePanel.toggleSelect)。
    // 陷阱: 下标必须与数据源 items 一致 (pushFiltered 写入的是 this.filtered),
    //   故用同一来源 this.filtered 查下标; 按链接添加的会话若不在过滤结果中则跳过 (无需通知不可见行)。
    // 官方建议: onDataChange 增量刷新单行, 避免 onDataReloaded 全量重建 (200+ 会话)。
    const arr: TGDialog[] = this.filtered;
    const idx: number = arr.findIndex((c: TGDialog): boolean => c.id === id);
    if (idx >= 0) {
      this.chatsDs.notifyChange(idx);
    }
  }

  /** 按链接/用户名添加会话 (t.me/xxx 或 @xxx → searchPublicChat → toggleChat 加入当前分区) */
  private async addByLink(): Promise<void> {
    // 重入守卫: 快速双击/回车会并发两次 searchPublicChat → 会话被加又被撤;
    // 加载完成前也禁用 (loadData 完成后会覆盖回服务端原值, 静默丢失用户操作)
    if (this.linkBusy || !this.ready) return;
    const raw: string = this.linkQuery.trim();
    if (raw.length === 0) return;
    // 解析用户名: t.me/xxx | https://t.me/xxx | @xxx | xxx
    let username: string = raw;
    const tmeIdx = raw.indexOf('t.me/');
    if (tmeIdx >= 0) {
      username = raw.substring(tmeIdx + 5);
      const slash = username.indexOf('/');
      if (slash >= 0) username = username.substring(0, slash);
    } else if (username.startsWith('@')) {
      username = username.substring(1);
    }
    // 去除非法字符 (TDLib 用户名仅字母数字下划线)
    username = username.replace(/[^a-zA-Z0-9_]/g, '');
    if (username.length === 0) {
      this.getUIContext().getPromptAction().showToast({ message: rs('invalid_link_format', '链接格式无效') });
      return;
    }
    this.linkBusy = true;
    try {
      const res = await TDLibService.getInstance().searchPublicChat(username);
      // send 对 @type:error 响应直接 reject (TDLibClient), 此处 resolve 必为 chat 对象
      const dlg: TGDialog = tdChatToTGDialog(res);
      // 仅 id === 0 视为无效: 公开群/频道为负 id, <= 0 会把合法会话误判为"未找到"
      if (dlg.id === 0) {
        this.getUIContext().getPromptAction().showToast({ message: rs('chat_not_found', '未找到该会话') });
        return;
      }
      this.toggleChat(dlg.id);
      // 按链接搜到的会话可能不在候选 chats 里 (列表由 Dialogs 缓存填充),
      // 记入 extraChats 随 refreshChats 合并, 保证添加后列表可见; 搜索过滤下不匹配则不显示, 清空搜索即见
      if (Dialogs.getInstance().getList().findIndex((c: TGDialog): boolean => c.id === dlg.id) < 0
        && this.extraChats.findIndex((c: TGDialog): boolean => c.id === dlg.id) < 0) {
        this.extraChats = this.extraChats.concat([dlg]);
      }
      this.refreshChats();
      this.linkQuery = '';
      this.getUIContext().getPromptAction().showToast({ message: rs('added_chat', '已添加「' + dlg.title + '」', dlg.title) });
    } catch (e) {
      // 用户名不存在 → TDLib code 400 (friendlyError 已可读化 message, code 保留)
      const err = e as TDError;
      const code: number = err !== undefined && err !== null ? (err.code ?? 0) : 0;
      this.getUIContext().getPromptAction().showToast({ message: code === 400 ? rs('chat_not_found', '未找到该会话') : rs('add_failed', '添加失败') });
    } finally {
      this.linkBusy = false;
    }
  }

  private sameSet(a: number[], b: number[]): boolean {
    if (a.length !== b.length) return false;
    for (const v of a) {
      if (b.indexOf(v) < 0) return false;
    }
    return true;
  }

  private async save(): Promise<void> {
    if (this.saving || !this.ready) return;
    const inc: number[] = this.includedIds;
    const exc: number[] = this.excludedIds;
    const optChanged: boolean = this.excludeMuted !== this.origExcludeMuted
      || this.excludeRead !== this.origExcludeRead
      || this.excludeArchived !== this.origExcludeArchived;
    if (this.sameSet(inc, this.origIncluded) && this.sameSet(exc, this.origExcluded) && !optChanged) {
      this.getUIContext().getPromptAction().showToast({ message: rs('rules_unchanged', '规则未修改') });
      this.onClose();
      return;
    }
    if (inc.length === 0 && exc.length === 0) {
      // editChatFolder 空数组不覆盖规则, 清空全部暂不支持
      this.getUIContext().getPromptAction().showToast({ message: rs('rules_min_one', '至少保留一项规则') });
      return;
    }
    // editChatFolder 对空数组不覆盖: 清空某一侧规则会静默失败 (服务端保留旧值),
    // 保存前拦截并明确提示 (原规则非空才需拦截, 原本为空时该侧无覆盖需求)
    if (inc.length === 0 && this.origIncluded.length > 0) {
      this.getUIContext().getPromptAction().showToast({ message: rs('include_list_empty', '包含列表不能全空: 空数组无法清空原包含规则') });
      return;
    }
    if (exc.length === 0 && this.origExcluded.length > 0) {
      this.getUIContext().getPromptAction().showToast({ message: rs('exclude_list_empty', '排除列表不能全空: 空数组无法清空原排除规则') });
      return;
    }
    this.saving = true;
    try {
      // 排除规则并入 options: 仅放有改动的开关, 未改动不覆盖服务端原值
      const opts: Record<string, Object> = {};
      if (this.excludeMuted !== this.origExcludeMuted) opts['exclude_muted'] = this.excludeMuted;
      if (this.excludeRead !== this.origExcludeRead) opts['exclude_read'] = this.excludeRead;
      if (this.excludeArchived !== this.origExcludeArchived) opts['exclude_archived'] = this.excludeArchived;
      await TDLibService.getInstance().editChatFolder(this.folderId, this.currentTitle, inc, exc,
        Object.keys(opts).length > 0 ? opts : undefined);
      this.getUIContext().getPromptAction().showToast({ message: rs('rules_saved', '规则已保存') });
      this.onSaved();
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: rs('rules_save_failed', '规则保存失败') });
    } finally {
      this.saving = false;
    }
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
          Text(rs('rules_title', `「${this.currentTitle}」规则`, this.currentTitle))
            .fontSize(16)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.pc_text'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .layoutWeight(1)
          Text('✕')
            .fontSize(18)
            .fontColor($r('app.color.pc_text_secondary'))
            .width(28)
            .textAlign(TextAlign.Center)
            .onClick(() => { this.onClose(); })
            .accessibilityText(rs('close', '关闭'))
        }
        .width('100%')
        .height(44)
        .padding({ left: 16, right: 12 })

        // 分区切换
        Row() {
          Text(`${rs('rule_included_tab', '包含的会话')}${this.includedIds.length > 0 ? ` (${this.includedIds.length})` : ''}`)
            .fontSize(13)
            .fontColor(this.tab === 0 ? Color.White : $r('app.color.pc_text_secondary'))
            .backgroundColor(this.tab === 0 ? $r('app.color.pc_accent') : $r('app.color.pc_hover'))
            .padding({ left: 14, right: 14, top: 5, bottom: 5 })
            .borderRadius(12)
            .margin({ right: 8 })
            .onClick(() => { this.tab = 0; })
          Text(`${rs('rule_excluded_tab', '排除的会话')}${this.excludedIds.length > 0 ? ` (${this.excludedIds.length})` : ''}`)
            .fontSize(13)
            .fontColor(this.tab === 1 ? Color.White : $r('app.color.pc_text_secondary'))
            .backgroundColor(this.tab === 1 ? $r('app.color.pc_accent') : $r('app.color.pc_hover'))
            .padding({ left: 14, right: 14, top: 5, bottom: 5 })
            .borderRadius(12)
            .onClick(() => { this.tab = 1; })
        }
        .width('100%')
        .padding({ left: 16, right: 16, bottom: 8 })

        // 搜索
        TextInput({ placeholder: rs('search_chats', '搜索会话'), text: this.searchQuery })
          .fontSize(13)
          .height(32)
          .margin({ left: 16, right: 16, bottom: 8 })
          .backgroundColor($r('app.color.pc_input_bg'))
          .borderRadius(16)
          .onChange((v: string) => { this.searchQuery = v; this.pushFiltered(); })

        // 按链接/用户名添加 (t.me/xxx | @xxx → searchPublicChat → 加入当前分区)
        Row() {
          TextInput({ placeholder: rs('add_by_link_hint', '按链接添加 (t.me/xxx 或 @xxx)'), text: this.linkQuery })
            .fontSize(12)
            .layoutWeight(1)
            .height(30)
            .backgroundColor($r('app.color.pc_input_bg'))
            .borderRadius(15)
            .onChange((v: string) => { this.linkQuery = v; })
            .onSubmit(() => { this.addByLink(); })
          Text(this.linkBusy ? '…' : rs('add', '添加'))
            .fontSize(12)
            .fontColor($r('app.color.pc_accent'))
            .margin({ left: 10 })
            .onClick(() => { this.addByLink(); })
        }
        .width('100%')
        .padding({ left: 16, right: 16, bottom: 8 })

        // 会话列表
        if (!this.ready) {
          Text(rs('loading', '加载中…'))
            .fontSize(12)
            .fontColor($r('app.color.pc_text_hint'))
            .padding(20)
        } else if (this.chats.length === 0) {
          Text(rs('no_chats_hint2', '暂无会话，请先在会话列表加载聊天'))
            .fontSize(12)
            .fontColor($r('app.color.pc_text_hint'))
            .padding(20)
        } else {
          List() {
            LazyForEach(this.chatsDs, (d: TGDialog) => {
              ListItem() {
                Row() {
                  PCAvatar({ dialogId: d.id, title: d.title, avatarSize: 36 })
                  Text(d.title)
                    .fontSize(13)
                    .fontColor(this.saving ? $r('app.color.pc_text_hint') : $r('app.color.pc_text'))
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .layoutWeight(1)
                    .margin({ left: 10 })
                  Text(this.activeIds.indexOf(d.id) >= 0 ? '✓' : '')
                    .fontSize(16)
                    .fontColor($r('app.color.pc_accent'))
                }
                .width('100%')
                .height(48)
                .padding({ left: 16, right: 16 })
                .alignItems(VerticalAlign.Center)
                .backgroundColor(this.hoveredId === d.id ? $r('app.color.pc_hover') : Color.Transparent)
                .onHover((h: boolean) => { this.hoveredId = h ? d.id : -1; })
                .onClick(() => { if (!this.saving) { this.toggleChat(d.id); } })
              }
            }, (d: TGDialog) => String(d.id))
          }
          .width('100%')
          .layoutWeight(1)
          .constraintSize({ maxHeight: 300 })
          .scrollBar(BarState.Off)
          .divider({ strokeWidth: 0.5, color: $r('app.color.pc_divider'), startMargin: 62 })
        }

        // 排除规则: 排除静音/已读/归档会话 (行式开关见 FolderExcludeRules, 保存时并入 options)
        FolderExcludeRules({
          excludeMuted: this.excludeMuted,
          excludeRead: this.excludeRead,
          excludeArchived: this.excludeArchived,
          onToggle: (idx: number) => {
            if (!this.saving && this.ready) {
              if (idx === 0) { this.excludeMuted = !this.excludeMuted; }
              if (idx === 1) { this.excludeRead = !this.excludeRead; }
              if (idx === 2) { this.excludeArchived = !this.excludeArchived; }
            }
          }
        })

        // 底部操作
        Row() {
          Text(this.rsPluralText('selected_chats_count', this.includedIds.length + this.excludedIds.length,
            `已选 ${this.includedIds.length + this.excludedIds.length} 个会话`))
            .fontSize(12)
            .fontColor($r('app.color.pc_text_hint'))
            .layoutWeight(1)
          Text(rs('cancel', '取消'))
            .fontSize(13)
            .fontColor($r('app.color.pc_text_secondary'))
            .onClick(() => { if (!this.saving) { this.onClose(); } })
          Text(this.saving ? rs('contact_saving', '保存中…') : rs('contact_save', '保存'))
            .fontSize(13)
            .fontColor($r('app.color.pc_accent'))
            .margin({ left: 20 })
            .onClick(() => { this.save(); })
        }
        .width('100%')
        .height(44)
        .padding({ left: 16, right: 16 })
        .alignItems(VerticalAlign.Center)
      }
      .width('100%')
      .constraintSize({ maxWidth: 440, maxHeight: 480 })
      .padding({ top: 14, bottom: 10 })
      .backgroundColor($r('app.color.pc_header'))
      .borderRadius(14)
      .shadow({ radius: 32, color: $r('app.color.pc_shadow') })
      .alignItems(HorizontalAlign.Start)
    }
    .width('100%')
    .height('100%')
  }
}

import { TDLibService } from '@tgoh/core';
import { PCPageShell } from '@tgoh/uicomponents';


interface PermItem {
  key: string;
  label: string;
  value: boolean;
}


interface PanelRow {
  kind: string;          // 'header' | 'item'
  title: string;         // header 行: 分组标题; item 行: 空
  item: PermItem | null; // item 行: 权限项; header 行: null
}


interface PermGroup {
  titleKey: string;  // 分组标题资源 key (取词延迟到实例方法, 规避装饰类 static 初始化器 this)
  fallback: string;  // 分组标题中文回退
  fields: string[];
}


 /**
 * 群组权限面板 (setChatPermissions)
 * 管理员可设置: 成员能否发消息/媒体/投票/邀请/置顶等
 * 权限位按 TDLib chatPermissions 全部 16 字段分为 消息/成员管理 两组展示
 * 保存时提交全部 16 字段 (TDLib 对缺省字段按 false 整体覆盖, 少传会被静默重置为禁止)
 */
@ComponentV2
export struct ChatPermissionsPanel {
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
  @Local rows: PanelRow[] = [];
  @Local loading: boolean = true;
  @Local changed: boolean = false;
  
  @Local loadFailed: boolean = false;
  
  @Local notSupergroup: boolean = false;
  
  @Local restrictionReason: string = '';
  // R56 F-H5: 需要申请加入开关 (supergroup.join_by_request, tl:2715/2728; 切换走
  // toggleSupergroupJoinByRequest, 独立于权限字段 rows — 提交时单独调用)
  @Local joinByRequest: boolean = false;
  @Local joinByRequestLoaded: boolean = false;   // 已从 getSupergroup 预载 (读取失败隐藏开关)
  @Local joinByRequestOrig: boolean = false;     // 原始值 (保存时比对, 未变化不提交)

  
  /** 权限分组数据表 (titleKey 经 rs(group.titleKey, group.fallback) 变量取词, 本文件 :127 渲染)。
   *  chatperm_member_manage 等 titleKey — check_dead_keys 判存疑属预期 (变量取词不可静态枚举), 不得删除。 */
  private static readonly GROUPS: PermGroup[] = [
    { titleKey: 'message_hint', fallback: '消息', fields: [
      'can_send_basic_messages', 'can_send_photos', 'can_send_videos', 'can_send_video_notes',
      'can_send_audios', 'can_send_voice_notes', 'can_send_documents',
      'can_send_other_messages', 'can_send_polls', 'can_add_link_previews', 'can_create_topics',
      'can_react_to_messages', 'can_edit_tag',
    ] },
    { titleKey: 'chatperm_member_manage', fallback: '成员管理', fields: [
      'can_change_info', 'can_invite_users', 'can_pin_messages',
    ] },
  ];

  aboutToAppear(): void {
    this.load();
  }

  private async load(): Promise<void> {
    this.loading = true;
    this.loadFailed = false;
    this.notSupergroup = false;
    this.restrictionReason = '';
    try {
      const chat = await TDLibService.getInstance().getChat(this.chatId);
      const type = chat['type'] as Record<string, Object> | undefined;
      // 仅超级群 (非频道) 有可靠的整体权限语义; tdesktop 亦仅超级群提供该入口
      if (type === undefined || type['@type'] !== 'chatTypeSupergroup'
        || (type['is_channel'] as boolean) === true) {
        this.notSupergroup = true;
        this.rows = [];
        return;
      }
      const perms = chat['permissions'] as Record<string, Object> | undefined;
      this.buildRows(perms ?? {});
      // 禁用原因: supergroup.restriction_info.restriction_reason (chat 顶层无该字段, 死代码修复)
      this.restrictionReason = await this.fetchRestrictionReason(type);
      // R56 F-H5: 申请加入开关回显 (supergroup.join_by_request, tl:2728; 经 getSupergroup 读取,
      // 与 fetchRestrictionReason 同源; 读取失败隐藏开关不阻断权限面板)
      try {
        const sg = await TDLibService.getInstance().getSupergroup(this.chatId);
        this.joinByRequest = (sg['join_by_request'] as boolean) ?? false;
        this.joinByRequestOrig = this.joinByRequest;
        this.joinByRequestLoaded = true;
      } catch (e) {
        this.joinByRequestLoaded = false;
      }
    } catch (e) {
      // 读取失败: 不降级为默认值 (防保存误提交"全部允许"), 标记失败禁用保存
      this.loadFailed = true;
      this.rows = [];
    } finally {
      this.loading = false;
    }
  }

  
  private async fetchRestrictionReason(type: Record<string, Object>): Promise<string> {
    try {
      const sgId = (type['supergroup_id'] as number) ?? 0;
      if (sgId <= 0) return '';
      // 复用 TDLibService.getSupergroup 封装 (内部经 chat.type 取正 supergroup_id), 替代 send 直调
      const sg = await TDLibService.getInstance().getSupergroup(this.chatId);
      const info = sg['restriction_info'] as Record<string, Object> | undefined;
      return info ? String(info['restriction_reason'] ?? '') : '';
    } catch (e) {
      return '';
    }
  }

  
  private buildRows(perms: Record<string, Object>): void {
    const mk = (key: string): PermItem => ({
      key: key,
      label: this.labelOf(key),
      // 缺省按 false (TDLib 缺省即禁止; 原 ?? true 会造成未确认项"全开"假象)
      value: (perms[key] as boolean) ?? false,
    });
    const list: PanelRow[] = [];
    for (const group of ChatPermissionsPanel.GROUPS) {
      list.push({ kind: 'header', title: this.rs(group.titleKey, group.fallback), item: null });
      for (const key of group.fields) {
        list.push({ kind: 'item', title: '', item: mk(key) });
      }
    }
    this.rows = list;
  }

  private labelOf(key: string): string {
    if (key === 'can_send_basic_messages') return this.rs('chatperm_send_text', '发送文本消息');
    if (key === 'can_send_photos') return this.rs('chatperm_send_photo', '发送照片');
    if (key === 'can_send_videos') return this.rs('chatperm_send_video', '发送视频');
    if (key === 'can_send_video_notes') return this.rs('chatperm_send_video_note', '发送视频消息');
    if (key === 'can_send_audios') return this.rs('chatperm_send_audio', '发送音频');
    if (key === 'can_send_voice_notes') return this.rs('chatperm_send_voice_note', '发送语音消息');
    if (key === 'can_send_documents') return this.rs('sendbox_send_file', '发送文件');
    if (key === 'can_send_other_messages') return this.rs('chatperm_send_sticker', '发送贴纸/动画');
    if (key === 'can_send_polls') return this.rs('chatperm_send_poll', '发起投票');
    if (key === 'can_add_link_previews') return this.rs('chatperm_add_link_preview', '嵌入链接');
    if (key === 'can_create_topics') return this.rs('chatperm_create_topic', '添加话题');
    if (key === 'can_react_to_messages') return this.rs('chatperm_react', '回应消息');
    if (key === 'can_edit_tag') return this.rs('chatperm_edit_topic_label', '编辑话题标签');
    if (key === 'can_change_info') return this.rs('chatperm_change_info', '修改群资料');
    if (key === 'can_invite_users') return this.rs('chatperm_invite', '邀请新成员');
    if (key === 'can_pin_messages') return this.rs('pinned_message', '置顶消息');
    return key;
  }

  
  private async save(): Promise<void> {
    if (this.loading) {
      return; // 加载中忽略点击 (防 changed=false 时误关面板)
    }
    if (this.loadFailed) {
      this.getUIContext().getPromptAction().showToast({ message: this.rs('chatperm_load_failed', '权限加载失败，无法保存') });
      return;
    }
    if (this.notSupergroup) {
      this.getUIContext().getPromptAction().showToast({ message: this.rs('chatperm_supergroup_only', '仅超级群支持调整成员权限') });
      return;
    }
    if (!this.changed) {
      this.onClose();
      return;
    }
    const payload: Record<string, Object> = {};
    for (const row of this.rows) {
      if (row.kind === 'item' && row.item) {
        payload[row.item.key] = row.item.value;
      }
    }
    try {
      // R56 F-H5: 申请加入开关独立提交 (独立于 setChatPermissions 权限字段; 未变化不调用)
      if (this.joinByRequestLoaded && this.joinByRequest !== this.joinByRequestOrig) {
        await TDLibService.getInstance().toggleSupergroupJoinByRequest(this.chatId, this.joinByRequest);
      }
      await TDLibService.getInstance().setChatPermissions(this.chatId, payload);
      this.getUIContext().getPromptAction().showToast({ message: this.rs('rights_updated', '权限已更新') });
      this.onClose();
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: this.rs('save_failed_short', '保存失败') });
    }
  }

  build() {
    // 顶栏走 PCPageShell (状态栏避让; 旧自绘固定 48px 顶栏会被状态栏遮挡)
    PCPageShell({
      mode: 'back',
      title: this.rs('chatperm_title', '群组权限'),
      onBack: () => { this.onClose(); },
      actionText: this.rs('contact_save', '保存'),
      onAction: () => { this.save(); },
      contentContainer: 'plain',
    }) {
      Column() {
        Text(this.rs('chatperm_member_perm_hint', '成员权限 (管理员不受限制)'))
          .fontSize(11)
          .fontColor($r('app.color.pc_text_hint'))
          .width('100%')
          .padding({ left: 16, right: 16, top: 8, bottom: 4 })

        // 禁用原因 (supergroup restriction_info): 有则灰色提示行, 无则跳过
        if (this.restrictionReason.length > 0) {
          Text(this.restrictionReason)
            .fontSize(12)
            .fontColor($r('app.color.pc_text_hint'))
            .width('100%')
            .padding({ left: 16, right: 16, top: 2, bottom: 6 })
        }

        if (this.loading) {
          Column() {
            Text(this.rs('loading', '加载中…')).fontSize(13).fontColor($r('app.color.pc_text_hint'))
          }
          .width('100%')
          .layoutWeight(1)
          .justifyContent(FlexAlign.Center)
        } else if (this.notSupergroup) {
          Column() {
            Text(this.rs('chatperm_supergroup_only', '仅超级群支持调整成员权限')).fontSize(13).fontColor($r('app.color.pc_text_hint'))
            Text(this.rs('chatperm_basic_hint', '基础群请在成员列表中单独限制')).fontSize(12).fontColor($r('app.color.pc_text_hint')).margin({ top: 4 })
          }
          .width('100%')
          .layoutWeight(1)
          .justifyContent(FlexAlign.Center)
        } else if (this.loadFailed) {
          Column() {
            Text(this.rs('chatperm_load_failed', '权限加载失败，无法保存')).fontSize(13).fontColor($r('app.color.pc_red'))
            Text(this.rs('chatperm_close_panel', '请关闭面板后重试')).fontSize(12).fontColor($r('app.color.pc_text_hint')).margin({ top: 4 })
          }
          .width('100%')
          .layoutWeight(1)
          .justifyContent(FlexAlign.Center)
        } else {
          // R56 F-H5: 申请加入开关 (supergroup.join_by_request; 独立于成员权限字段, 保存时单独提交)
          if (this.joinByRequestLoaded) {
            Row() {
              Column() {
                Text(this.rs('chatperm_join_by_request', '需要申请加入'))
                  .fontSize(14)
                  .fontColor($r('app.color.pc_text'))
                  .width('100%')
                Text(this.joinByRequest ? this.rs('chatperm_join_by_request_on', '新成员需管理员审批后才能加入') : this.rs('chatperm_join_by_request_off', '任何人可直接加入'))
                  .fontSize(11)
                  .fontColor($r('app.color.pc_text_hint'))
                  .width('100%')
                  .margin({ top: 2 })
              }
              .layoutWeight(1)
              .alignItems(HorizontalAlign.Start)
              Toggle({ type: ToggleType.Switch, isOn: this.joinByRequest })
                .selectedColor($r('app.color.pc_accent'))
                .onChange((on: boolean) => {
                  this.joinByRequest = on;
                  this.changed = true;
                })
            }
            .width('100%')
            .height(52)
            .padding({ left: 16, right: 16 })
          }
          List() {
            ForEach(this.rows, (row: PanelRow) => {
              ListItem() {
                if (row.kind === 'header') {
                  // 分组标题 (样式参照 TGSectionHeader)
                  Text(row.title)
                    .fontSize(13)
                    .fontWeight(FontWeight.Medium)
                    .fontColor($r('app.color.pc_text_hint'))
                    .width('100%')
                    .padding({ left: 16, right: 16, top: 12, bottom: 4 })
                } else if (row.item) {
                  this.permRow(row.item)
                }
              }
            }, (row: PanelRow): string => {
              if (row.kind === 'header') return 'header:' + row.title;
              return row.item ? 'item:' + row.item.key : '';
            })
          }
          .layoutWeight(1)
          .divider({ strokeWidth: 0.5, color: $r('app.color.pc_divider'), startMargin: 16 })
          .scrollBar(BarState.Auto)
        }
      }
      .width('100%')
      .height('100%')
    }
  }

  
  @Builder
  permRow(item: PermItem) {
    Row() {
      Text(item.label)
        .fontSize(14)
        .fontColor($r('app.color.pc_text'))
        .layoutWeight(1)
      Toggle({ type: ToggleType.Switch, isOn: item.value })
        .selectedColor($r('app.color.pc_accent'))
        .onChange((on: boolean) => {
          item.value = on;
          this.changed = true;
        })
    }
    .width('100%')
    .height(44)
    .padding({ left: 16, right: 16 })
  }
}
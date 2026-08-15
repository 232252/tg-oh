import { TDLibService } from '@tgoh/core';
import { TGDialog } from '@tgoh/core';
import { Dialogs } from '@tgoh/core';
import { AvatarLoader } from '@tgoh/core';
import { AppConfig } from '@tgoh/core';
import { PCAvatar } from '@tgoh/uicomponents';
import { photoAccessHelper } from '@kit.MediaLibraryKit';
import { SYM_CAMERA } from '@tgoh/uicomponents';
import { copyPickerUriToCache } from '@tgoh/utils';
import { promptAction } from '@kit.ArkUI';


 /**
 * 群组/频道资料编辑面板 (tdesktop 群信息"编辑"对话框)
 * - 修改群名 / 群描述 / 群头像 (PhotoViewPicker → setChatPhoto)
 * 仅管理员可见入口 (InfoPanel isAdmin)
 */
@ComponentV2
export struct ChatEditPanel {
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
  @Param onSaved: () => void = () => {};
  @Local title: string = '';
  @Local description: string = '';
  @Local descriptionLoaded: boolean = false;  // 描述已从 fullInfo 预载 (未加载时保存仅非空才提交, 防空串清空已有描述)
  @Local saving: boolean = false;
  @Local changingPhoto: boolean = false;  // 换头像进行中标志: 防选图/上传期间连点 (同 EditProfilePanel.changingPhoto)
  // 历史可见性 (仅超群; supergroupFullInfo.is_all_history_available, tl:2774; toggleSupergroupIsAllHistoryAvailable 需 can_change_info, tl:14989)
  @Local allHistoryAvailable: boolean = true;
  @Local historyVisibilityLoaded: boolean = false;  // 已从 fullInfo 预载 (仅超群置位; 基础群无此概念, 行隐藏)
  @Local canChangeInfo: boolean = false;  // 超群可改资料权限 (supergroup.status, R35 修复; 见 loadDescription): 无权限时禁用历史可见性开关
  @Local togglingHistory: boolean = false;  // 历史可见性切换请求中标志: 防连点 (同 saving)
  // F29 频道「谁可发布」: 回显 supergroup.join_to_send_messages (td_api.h:33842);
  // 切换 toggleSupergroupJoinToSendMessages (td_api.h:63545, 需 can_change_info); 仅频道显示
  @Local joinToSendMessages: boolean = false;
  @Local joinToSendLoaded: boolean = false;  // 已从 getSupergroup 预载 (读取失败隐藏开关, 同 historyVisibilityLoaded)
  @Local togglingJoinToSend: boolean = false;  // 切换请求中标志: 防连点 (同 togglingHistory)

  // R56 F-H4: 禁止保存内容开关 (chat.has_protected_content, tl:3568/3596; toggleChatHasProtectedContent 需 can_change_info)
  @Local protectedContent: boolean = false;
  @Local protectedLoaded: boolean = false;   // 已从 getChat 预载 (读取失败隐藏开关)
  @Local togglingProtected: boolean = false; // 切换请求中标志: 防连点
  // R56 F-H8: 隐藏成员列表开关 (supergroupFullInfo.has_hidden_members, tl:2745/2774; toggleSupergroupHasHiddenMembers 需 can_hide_members)
  @Local hiddenMembers: boolean = false;
  @Local hiddenMembersLoaded: boolean = false;
  @Local togglingHiddenMembers: boolean = false;
  // R56 F-H9: 群主离群所有权转交人 (getChatOwnerAfterLeaving 返回 User; 退出前提示用, 展示在资料面板)
  @Local ownerAfterLeaving: string = '';     // 转交人显示名 (空=无转交人/未加载, 行隐藏)
  // R56 F-H7: 群贴纸包 (supergroupFullInfo.sticker_set_id, tl:2764; 权限位 can_set_sticker_set,
  // tl:2747 — 群主/有此权利的管理员才显示入口)
  @Local groupStickerSetId: number = 0;
  @Local groupStickerSetName: string = '';   // 当前群贴纸包名 (''=未设置)
  @Local groupStickerSetLoaded: boolean = false;
  @Local canSetStickerSet: boolean = false;
  @Local stickerPickerOpen: boolean = false;  // 贴纸包选择器浮层开关
  // R56 F-H10: 聊天气泡强调色 (chat.accent_color_id, tl:2365; setChatAccentColor 需 Premium,
  // tl:13240 — 非 Premium 设置被拒, catch 提示; 色板 0-6 内置色)
  @Local chatAccentColorId: number = 0;
  @Local accentColorLoaded: boolean = false;
  @Local accentPickerOpen: boolean = false;   // 色板选择器防连点
  // 讨论组关联 (19-2 群侧; supergroupFullInfo.linked_chat_id = 关联频道 chat id; 群管理员可解除, tdesktop 群设置"Linked Channel"行)
  @Local linkedChannelId: number = 0;
  @Local linkedChannelTitle: string = '';
  @Local unlinkingDiscussion: boolean = false;  // 解除讨论组请求中 (防连点)
  // 地点 (经纬度+地址), 仅非频道显示
  @Local latitude: string = '';
  @Local longitude: string = '';
  @Local address: string = '';
  @Local isChannel: boolean = false;
  // 消息签名 (R49-F30; 仅频道; supergroup.sign_messages/show_message_sender 回显, tl:2728;
  // toggleSupergroupSignMessages 双参一次提交, tl:14979; 保存链提交, 失败不阻断名称/描述)
  @Local signMessages: boolean = true;
  @Local showMessageSender: boolean = true;
  @Local signMessagesLoaded: boolean = false;  // 已从 supergroup 预载 (仅频道置位; 未加载时行隐藏, 保存不提交)
  private loadedSignMessages: boolean = true;  // 预载初值, 保存时比对决定是否提交 (同 username 比对模式)
  private loadedShowMessageSender: boolean = true;
  // 公开/私密 (18-1; 仅超群/频道; setSupergroupUsername + checkChatUsername 预检)
  @Local isSupergroup: boolean = false;      // chatTypeSupergroup (基础群无 username 概念, 行隐藏)
  @Local isPublic: boolean = false;          // 当前公开态 (username 非空=公开)
  @Local username: string = '';              // 当前已生效 username (本地记忆, 见下注)
  @Local usernameInput: string = '';         // 输入框草稿 (保存时与 username 比对决定是否提交)
  @Local usernameBusy: boolean = false;      // 预检请求中 (防连点; 接线后由输入 onChange 驱动)
  @Local usernameHint: string = '';          // 预检结果提示 (仅公开行显示; 保存时仍以服务端预检为准)
  @Local usernameHintOk: boolean = false;    // 预检结果是否"可用" (渲染配色 pc_online/pc_red, 同 EditProfilePanel)

  aboutToAppear(): void {
    const dlg = Dialogs.getInstance().getById(this.chatId);
    if (dlg) {
      this.title = dlg.title;
      const chat = dlg.__tdChat;
      if (chat) {
        if (chat.description.length > 0) {
          this.description = chat.description;
        }
        this.isChannel = chat.isChannel;
      }
    }
    this.loadDescription();
  }

  
   /**
   * username 本地记忆键 (仅当 getSupergroup 读取失败时降级回显用; 他端改名后
   * 本地记忆可能过期, 以服务端校验为准)
   */
  private static readonly USERNAME_KEY: string = 'chatUsername_v2';

  private rememberUsername(u: string): void {
    try {
      const cfg = AppConfig.getInstance();
      let map: Record<string, string> = {};
      const raw = cfg.getPreference(ChatEditPanel.USERNAME_KEY, '{}');
      if (typeof raw === 'string' && raw.length > 0) {
        map = JSON.parse(raw) as Record<string, string>;
      }
      if (u.length === 0) {
        // arkts-no-delete: 重建对象剔除键 (R32 主代理收口)
        const next: Record<string, string> = {};
        for (const k of Object.keys(map)) {
          if (k !== String(this.chatId)) next[k] = map[k];
        }
        map = next;
      } else {
        map[String(this.chatId)] = u;
      }
      cfg.setPreference(ChatEditPanel.USERNAME_KEY, JSON.stringify(map));
    } catch (e) {
      // 记忆失败不阻塞主流程 (下次进入仅不回显)
    }
  }

  private loadRememberedUsername(): void {
    try {
      const raw = AppConfig.getInstance().getPreference(ChatEditPanel.USERNAME_KEY, '{}');
      if (typeof raw === 'string' && raw.length > 0) {
        const map = JSON.parse(raw) as Record<string, string>;
        const u = map[String(this.chatId)];
        if (u !== undefined) {
          this.username = u;
          this.isPublic = u.length > 0;
          this.usernameInput = u;
        }
      }
    } catch (e) {
      // 解析失败忽略 (未设置过)
    }
  }

  
   /**
   * 读取当前公开链接 (getSupergroup.usernames.active_usernames 权威; editable_username 兜底;
   * chat/supergroupFullInfo 均不携带 username)。读取失败时降级本地记忆。
   * sg 可选: 传入同面板已获取的 getSupergroup 结果即复用 (R53-P3: loadDescription 已取过一次,
   * 免二次请求); 未传入时自行获取
   */
  private async loadCurrentUsername(sg?: Record<string, Object>): Promise<void> {
    try {
      const sgInfo: Record<string, Object> = sg !== undefined ? sg : await TDLibService.getInstance().getSupergroup(this.chatId);
      const unames = sgInfo['usernames'] as Record<string, Object> | undefined;
      const active = unames ? (unames['active_usernames'] as string[] | undefined) : undefined;
      const editable = unames ? String(unames['editable_username'] ?? '') : '';
      const u: string = (active && active.length > 0) ? String(active[0]) : editable;
      this.username = u;
      this.isPublic = u.length > 0;
      this.usernameInput = u;
      this.usernameHint = '';
      this.usernameHintOk = false;
    } catch (e) {
      this.loadRememberedUsername();   // 读取失败: 降级本地记忆回显 (可能过期)
    }
  }

  
   /**
   * 公开链接实时预检 (R53-N2 修复: 原定义后从未被调用 — 死代码; 现由 username 输入行 onChange 驱动,
   * 提示文本 usernameHint 渲染于输入行下方; usernameBusy 兼作公开开关防连点)
   * 请求令牌防迟到响应覆盖 (同 EditProfilePanel.checkUsername 先例); 提示仅作辅助, 保存时仍复检
   */
  private async onUsernameInputChanged(): Promise<void> {
    const u: string = this.usernameInput.trim().toLowerCase();
    if (u.length < 5) {
      this.usernameHint = '';
      this.usernameHintOk = false;
      return;
    }
    const token: string = u;
    this.usernameBusy = true;
    try {
      const r: string = await TDLibService.getInstance().checkUsername(u, this.chatId);
      if (this.usernameInput.trim().toLowerCase() !== token) return;
      this.usernameHintOk = r === 'ok';
      this.usernameHint = r === 'ok' ? this.rs('chatedit_link_ok', '链接可用')
        : (r === 'taken' ? this.rs('chatedit_link_taken', '该链接已被占用') : (r === 'invalid' ? this.rs('chatedit_link_invalid', '链接不合法') : this.rs('chatedit_link_check_failed', '链接检查失败')));
    } catch (e) {
      if (this.usernameInput.trim().toLowerCase() !== token) return;
      this.usernameHint = '';
      this.usernameHintOk = false;
    } finally {
      this.usernameBusy = false;
    }
  }

  private async loadDescription(): Promise<void> {
    let sgFull: Record<string, Object> | undefined = undefined;
    try {
      const chat = await TDLibService.getInstance().getChat(this.chatId);
      // chat 对象无 description (tl:3596) → 从 basicGroupFullInfo/supergroupFullInfo 读取 (tl:2696/2774)
      const type = chat['type'] as Record<string, Object> | undefined;
      const tType: string = type ? (type['@type'] as string) : '';
      // R56 F-H4: 禁止保存内容回显 (chat.has_protected_content, tl:3596; 群/频道通用,
      // 需 can_change_info 才显示开关 — 权限位在下方超群分支解析, 基础群按群主/管理员兜底)
      this.protectedContent = (chat['has_protected_content'] as boolean) ?? false;
      this.protectedLoaded = true;
      // R56 F-H10: 聊天气泡强调色回显 (chat.accent_color_id, tl:2365; 0=默认色)
      this.chatAccentColorId = (chat['accent_color_id'] as number) ?? 0;
      this.accentColorLoaded = true;
      if (tType === 'chatTypeSupergroup') {
        sgFull = await TDLibService.getInstance().getSupergroupFullInfo(this.chatId);
        this.description = String(sgFull['description'] ?? '');
        this.descriptionLoaded = true;
        // 历史可见性: supergroupFullInfo.is_all_history_available (tl:2774); 切换走 toggleSupergroupIsAllHistoryAvailable 需 can_change_info (tl:14989), 无权限时开关禁用
        this.allHistoryAvailable = (sgFull['is_all_history_available'] as boolean) ?? true;
        this.historyVisibilityLoaded = true;
        // R56 F-H8: 隐藏成员列表 (supergroupFullInfo.has_hidden_members, tl:2745; 权限位
        // can_hide_members, tl:2774 — 群主或有该权利的管理员才显示开关)
        this.hiddenMembers = (sgFull['has_hidden_members'] as boolean) ?? false;
        this.hiddenMembersLoaded = true;
        // R56 F-H7: 群贴纸包 (supergroupFullInfo.sticker_set_id, tl:2764; 权限位 can_set_sticker_set,
        // tl:2747) — 有权限才显示入口; 当前贴纸包名经 getStickerSet 反查 (失败保持未设置)
        this.groupStickerSetId = (sgFull['sticker_set_id'] as number) ?? 0;
        this.canSetStickerSet = (sgFull['can_set_sticker_set'] as boolean) ?? false;
        this.groupStickerSetLoaded = true;
        if (this.groupStickerSetId > 0) {
          // 反查群贴纸包名 (getStickerSet 返回 stickerSet.name; setId 为 int64 字符串化)
          TDLibService.getInstance().getStickerSet(String(this.groupStickerSetId)).then((set: Record<string, Object>) => {
            this.groupStickerSetName = String(set['name'] ?? '');
          }).catch(() => {});
        }
        // R56 F-H9: 群主离群所有权转交人 (getChatOwnerAfterLeaving → User; 群主资料页提示用,
        // 仅群主展示; 失败静默行隐藏)
        if (this.canChangeInfo) {
          TDLibService.getInstance().getChatOwnerAfterLeaving(this.chatId).then((owner: Record<string, Object>) => {
            this.ownerAfterLeaving = String(owner['first_name'] ?? '') + ' ' + String(owner['last_name'] ?? '');
          }).catch(() => {});
        }
        // 权限判据 (R35 修复): supergroupFullInfo 无 can_change_info 字段 (td_api.tl:2774 逐字段核验,
        // 原 `sgFull['can_change_info'] ?? false` 恒 false → 历史可见性开关恒禁用,
        // 与 DiscussionLinkPanel R28-N2 P1 同源缺陷); 正确来源 = supergroup.status:
        // 群主 (chatMemberStatusCreator, tl:2475) 或含 can_change_info 权利的管理员
        // (chatMemberStatusAdministrator.rights, tl:2482/1091)
        let sgInfo: Record<string, Object> | undefined = undefined;
        try {
          sgInfo = await TDLibService.getInstance().getSupergroup(this.chatId);
          const status = sgInfo['status'] as Record<string, Object> | undefined;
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
          this.canChangeInfo = canChange;
          // R49-F30 回显: 签名开关 (仅频道, supergroup.sign_messages/show_message_sender, tl:2728);
          // 与 canChangeInfo 同源 getSupergroup, 读取失败时 signMessagesLoaded 保持 false → 行隐藏
          // F29 回显同源: 频道「谁可发布」(supergroup.join_to_send_messages, td_api.h:33842),
          // 读取失败时 joinToSendLoaded 保持 false → 行隐藏 (同上语义)
          if (this.isChannel) {
            this.signMessages = (sgInfo['sign_messages'] as boolean) ?? true;
            this.showMessageSender = (sgInfo['show_message_sender'] as boolean) ?? true;
            this.loadedSignMessages = this.signMessages;
            this.loadedShowMessageSender = this.showMessageSender;
            this.signMessagesLoaded = true;
            this.joinToSendMessages = (sgInfo['join_to_send_messages'] as boolean) ?? false;
            this.joinToSendLoaded = true;
          }
        } catch (e) {
          this.canChangeInfo = false;   // getSupergroup 失败保持禁用 (保守)
          this.joinToSendLoaded = false; // 同源失败: 「谁可发布」开关隐藏 (同 signMessagesLoaded 语义)
        }
        // 19-2 群侧: 被关联为频道讨论区时展示状态行 (supergroupFullInfo.linked_chat_id = 频道 chat id, 负编码)
        this.linkedChannelId = (sgFull['linked_chat_id'] as number) ?? 0;
        if (this.linkedChannelId !== 0) {
          try {
            const lc = await TDLibService.getInstance().getChat(this.linkedChannelId);
            this.linkedChannelTitle = String(lc['title'] ?? '');
          } catch (e) {
            this.linkedChannelTitle = '';
          }
        }
        // 18-1: 公开/私密 (仅超群; 本 fork chat/supergroupFullInfo 无 username 字段,
        // 当前公开链接经 getSupergroup.usernames 权威读取, 失败降级本地记忆)
        this.isSupergroup = true;
        // R53-P3: 复用上方 getSupergroup 结果 (sgInfo), 免二次请求; 失败时 sgInfo 为 undefined → 自行重取
        await this.loadCurrentUsername(sgInfo);
      } else if (tType === 'chatTypeBasicGroup') {
        const bgId: number = type ? (type['basic_group_id'] as number) : 0;
        // Y02a 收敛: getBasicGroupFullInfo 封装
        const full = await TDLibService.getInstance().getBasicGroupFullInfo(bgId);
        this.description = String(full['description'] ?? '');
        this.descriptionLoaded = true;
      }
      // 回填地点 (supergroupFullInfo.location, tl:2774 chatLocation; 基础群无此字段, 保持为空不清空)
      const loc = sgFull ? (sgFull['location'] as Record<string, Object> | undefined) : undefined;
      if (loc) {
        const pos = loc['location'] as Record<string, Object> | undefined;
        if (pos) {
          this.latitude = String(pos['latitude'] ?? '');
          this.longitude = String(pos['longitude'] ?? '');
        }
        this.address = String(loc['address'] ?? '');
      }
    } catch (e) {
      // 描述加载失败不阻塞 (地点保持默认值)
    }
  }

  private async changePhoto(): Promise<void> {
    if (this.changingPhoto) return;   // 选图/上传期间防连点 (同 EditProfilePanel.changePhoto)
    try {
      // picker.PhotoViewPicker API12 废弃 → photoAccessHelper.PhotoViewPicker
      const options = new photoAccessHelper.PhotoSelectOptions();
      options.maxSelectNumber = 1;
      // 头像只收图片: 不设 IMAGE_TYPE 时可选视频, 而拷贝封装固定落 .jpg 后缀, 视频必拷失败
      options.MIMEType = photoAccessHelper.PhotoViewMIMETypes.IMAGE_TYPE;
      const photoPicker = new photoAccessHelper.PhotoViewPicker();
      // 鸿蒙 API: photoAccessHelper.PhotoViewPicker.select(options) — 系统媒体选择器, 免相册权限 (官方语义);
      // 返回 Promise, 结果 photoUris 为 media:// 沙箱外 URI (拷贝语义见下), 用户取消时为空数组不抛异常
      const result = await photoPicker.select(options);
      const uris = result.photoUris;
      if (uris.length > 0) {
        this.changingPhoto = true;
        // picker 返回 file://media/... 为沙箱外 URI, TDLib inputFileLocal fopen 只认物理路径 → 先拷入 cacheDir 得真实路径再传
        // copyPickerUriToCache(uri, 前缀): 非法/不可读 URI 或 IO 错误时返回空串, 由调用方降级提示 (同 GroupInfoPanel.ets:34 / EditProfilePanel.ets:118)
        const realPath: string = await copyPickerUriToCache(uris[0], 'group_avatar_');
        if (realPath.length === 0) {   // 拷贝失败: 放弃上传, 避免 setChatPhoto 收到空路径
          this.getUIContext().getPromptAction().showToast({ message: this.rs('avatar_update_failed', '头像更新失败') });
          return;
        }
        await TDLibService.getInstance().setChatPhoto(this.chatId, realPath);
        this.getUIContext().getPromptAction().showToast({ message: this.rs('chatedit_avatar_updated', '头像已更新') });
        AvatarLoader.getInstance().invalidate(this.chatId);   // 清头像缓存, 下次渲染重新拉新图
        this.onSaved();
      }
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: this.rs('avatar_update_failed', '头像更新失败') });
    } finally {
      this.changingPhoto = false;
    }
  }

  // 历史可见性切换: 即时生效 (同 tdesktop 群设置勾选即提交); 乐观更新, 失败回滚并提示
  private async toggleAllHistoryAvailable(v: boolean): Promise<void> {
    if (this.togglingHistory) return;   // 请求中防连点 (同 changePhoto.changingPhoto)
    const prev: boolean = this.allHistoryAvailable;
    this.allHistoryAvailable = v;       // 乐观更新, 失败回滚
    this.togglingHistory = true;
    try {
      await TDLibService.getInstance().toggleSupergroupIsAllHistoryAvailable(this.chatId, v);
      this.getUIContext().getPromptAction().showToast({ message: v ? this.rs('chatedit_history_visible_on', '已开启完整历史可见性') : this.rs('chatedit_history_visible_off', '已关闭完整历史可见性') });
    } catch (e) {
      this.allHistoryAvailable = prev;
      this.getUIContext().getPromptAction().showToast({ message: this.rs('setting_failed', '设置失败') });
    } finally {
      this.togglingHistory = false;
    }
  }

  // F29 频道「谁可发布」切换: 即时生效 (同 tdesktop 频道设置勾选即提交); 乐观更新, 失败回滚并提示
  private async toggleJoinToSend(v: boolean): Promise<void> {
    if (this.togglingJoinToSend) return;   // 请求中防连点 (同 togglingHistory)
    const prev: boolean = this.joinToSendMessages;
    this.joinToSendMessages = v;           // 乐观更新, 失败回滚
    this.togglingJoinToSend = true;
    try {
      await TDLibService.getInstance().toggleSupergroupJoinToSendMessages(this.chatId, v);
      this.getUIContext().getPromptAction().showToast({ message: v ? this.rs('chatedit_join_to_send_on', '已开启：订阅者可发消息') : this.rs('chatedit_join_to_send_off', '已关闭：仅管理员可发布') });
    } catch (e) {
      this.joinToSendMessages = prev;
      this.getUIContext().getPromptAction().showToast({ message: this.rs('setting_failed', '设置失败') });
    } finally {
      this.togglingJoinToSend = false;
    }
  }

  // R56 F-H4: 禁止保存内容切换: 即时生效 (同 tdesktop 群设置勾选即提交); 乐观更新, 失败回滚并提示
  private async toggleProtectedContent(v: boolean): Promise<void> {
    if (this.togglingProtected) return;   // 请求中防连点
    const prev: boolean = this.protectedContent;
    this.protectedContent = v;            // 乐观更新, 失败回滚
    this.togglingProtected = true;
    try {
      await TDLibService.getInstance().toggleChatHasProtectedContent(this.chatId, v);
      this.getUIContext().getPromptAction().showToast({ message: v ? this.rs('chatedit_protected_on', '已开启：内容禁止保存/转发') : this.rs('chatedit_protected_off', '已关闭：内容可保存/转发') });
    } catch (e) {
      this.protectedContent = prev;
      this.getUIContext().getPromptAction().showToast({ message: this.rs('setting_failed', '设置失败') });
    } finally {
      this.togglingProtected = false;
    }
  }

  // R56 F-H8: 隐藏成员列表切换: 即时生效; 乐观更新, 失败回滚并提示
  private async toggleHiddenMembers(v: boolean): Promise<void> {
    if (this.togglingHiddenMembers) return;   // 请求中防连点
    const prev: boolean = this.hiddenMembers;
    this.hiddenMembers = v;                   // 乐观更新, 失败回滚
    this.togglingHiddenMembers = true;
    try {
      await TDLibService.getInstance().toggleSupergroupHasHiddenMembers(this.chatId, v);
      this.getUIContext().getPromptAction().showToast({ message: v ? this.rs('chatedit_hidden_members_on', '已开启：成员列表对非管理员隐藏') : this.rs('chatedit_hidden_members_off', '已关闭：成员列表公开') });
    } catch (e) {
      this.hiddenMembers = prev;
      this.getUIContext().getPromptAction().showToast({ message: this.rs('setting_failed', '设置失败') });
    } finally {
      this.togglingHiddenMembers = false;
    }
  }

  // R56 F-H10: 聊天气泡强调色选择 — showDialog 列出 0-6 内置色 + 默认 (0),
  // 选中即 setChatAccentColor (需 Premium, 非 Premium 被 TDLib 拒 → catch 明确提示);
  // 颜色预览文案用色名占位 (accentColor 表未映射, 仅展示"颜色 N")
  private async pickAccentColor(): Promise<void> {
    if (this.accentPickerOpen) return;   // 请求中防连点
    this.accentPickerOpen = true;
    try {
      const labels: string[] = [
        this.rs('accent_default', '默认'),
        this.rs('accent_1', '颜色 1'),
        this.rs('accent_2', '颜色 2'),
        this.rs('accent_3', '颜色 3'),
        this.rs('accent_4', '颜色 4'),
        this.rs('accent_5', '颜色 5'),
        this.rs('accent_6', '颜色 6'),
      ];
      const buttons: promptAction.Button[] = labels.map((t: string, i: number): promptAction.Button => ({
        text: t,
        color: i === this.chatAccentColorId ? $r('app.color.pc_accent') : $r('app.color.pc_text'),
      }));
      let chosenIdx: number = -1;
      try {
        const chosen = await this.getUIContext().getPromptAction().showDialog({
          title: this.rs('accent_pick_title', '聊天气泡颜色'),
          message: this.rs('accent_premium_hint', '该功能需要 Telegram Premium'),
          buttons: buttons,
        });
        chosenIdx = chosen.index;
      } catch (e) {
        chosenIdx = -1;   // 点外/返回键关闭: 取消
      }
      if (chosenIdx < 0 || chosenIdx >= labels.length) return;   // 取消
      if (chosenIdx === this.chatAccentColorId) return;          // 未变化
      await TDLibService.getInstance().setChatAccentColor(this.chatId, chosenIdx);
      // 乐观更新本地展示 (服务端经 updateChat 回灌 accent_color_id)
      this.chatAccentColorId = chosenIdx;
      this.getUIContext().getPromptAction().showToast({ message: this.rs('accent_updated', '聊天气泡颜色已更新') });
    } catch (e) {
      // 非 Premium / 无权限: 明确提示 (设置被 TDLib 拒)
      this.getUIContext().getPromptAction().showToast({ message: this.rs('accent_requires_premium', '设置颜色需要 Telegram Premium') });
    } finally {
      this.accentPickerOpen = false;
    }
  }

  // R56 F-H7: 群贴纸包选择 — 加载已安装贴纸包 → showDialog 列出 (首项"清除群贴纸包",
  // 其后为已安装集, 选中即 setSupergroupStickerSet); 失败 toast 不阻断。
  // 用 showDialog (buttons 数组无上限) 而非 showActionMenu (元组 ≤6 项, 贴纸包可超限)
  private async pickGroupStickerSet(): Promise<void> {
    if (this.stickerPickerOpen) return;   // 请求中防连点
    this.stickerPickerOpen = true;
    try {
      const res = await TDLibService.getInstance().getInstalledStickerSets();
      const sets = (res['sets'] as Record<string, Object>[]) ?? [];
      const titles: string[] = [];
      const setIds: number[] = [];
      // 清除选项 (仅当前已设置时显示; tdesktop 群设置"Remove sticker set"同语义)
      if (this.groupStickerSetId > 0) {
        titles.push(this.rs('chatedit_sticker_clear', '清除群贴纸包'));
        setIds.push(0);
      }
      for (const s of sets) {
        const setId: number = Number(s['id'] ?? 0);
        if (setId <= 0 || setId === this.groupStickerSetId) continue;   // 跳过当前已设置集
        titles.push(String(s['name'] ?? ''));
        setIds.push(setId);
      }
      if (titles.length === 0) {
        this.getUIContext().getPromptAction().showToast({ message: this.rs('chatedit_sticker_none', '请先安装贴纸包') });
        return;
      }
      // 上限 6 项 (showDialog buttons 上限 6? 无硬限但 UI 空间有限, 截断并提示; 常见已安装集 ≤6)
      // 鸿蒙 API: showDialog buttons 数组类型为 Button[] (text/color), 返回 ShowDialogSuccessResponse.index
      // 点外部/返回键关闭 → reject (R53-N2 P2: 须 catch 归入取消分支, 防 await 永久挂起)
      const buttons: promptAction.Button[] = titles.slice(0, 6).map((t: string, i: number): promptAction.Button => ({
        text: t,
        color: setIds[i] === 0 ? $r('app.color.pc_red') : $r('app.color.pc_accent'),
      }));
      let chosenIdx: number = -1;
      try {
        const chosen = await this.getUIContext().getPromptAction().showDialog({
          title: this.rs('chatedit_sticker_pick', '选择群贴纸包'),
          buttons: buttons,
        });
        chosenIdx = chosen.index;
      } catch (e) {
        chosenIdx = -1;   // 点外/返回键关闭: 取消
      }
      if (chosenIdx < 0 || chosenIdx >= setIds.length) return;   // 取消
      const setId: number = setIds[chosenIdx];
      await TDLibService.getInstance().setSupergroupStickerSet(this.chatId, setId);
      // 乐观更新本地展示 (服务端经 updateSupergroupFullInfo 回灌)
      this.groupStickerSetId = setId;
      this.groupStickerSetName = setId === 0 ? '' : titles[chosenIdx];
      this.getUIContext().getPromptAction().showToast({ message: this.rs('chatedit_sticker_updated', '群贴纸包已更新') });
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: this.rs('setting_failed', '设置失败') });
    } finally {
      this.stickerPickerOpen = false;
    }
  }

  // 群侧解除讨论组关联: setChatDiscussionGroup(chat_id=关联频道, discussion_chat_id=0) (tl:13338);
  // 权限由服务端校验 (需频道编辑权限), 失败 toast 提示
  private async unlinkDiscussion(): Promise<void> {
    if (this.unlinkingDiscussion || this.linkedChannelId === 0) return;
    // 鸿蒙 API: promptAction.showDialog 返回 Promise — 点遮罩/返回键关闭走 reject (R53-N2 P2 修复:
    // 原 showAlertDialog autoCancel 点外关闭不触发任何按钮 action → 包 Promise 永不 resolve, await 永久挂起);
    // 须 catch 归入取消分支 (同本文件 togglePublic 先例)
    let ok: boolean = false;
    try {
      const res = await this.getUIContext().getPromptAction().showDialog({
        title: this.rs('discussion_title', '讨论组'),
        message: this.rs('discussion_unlink_confirm', '确定解除 %1$s 与 %2$s 的关联？', this.title, this.linkedChannelTitle),
        buttons: [
          { text: this.rs('infoact_dialog_cancel', '取消'), color: $r('app.color.pc_text_secondary') },
          { text: this.rs('discussion_unlink', '解除关联'), color: $r('app.color.pc_red') },
        ],
      });
      ok = res.index === 1;
    } catch (e) {
      ok = false;   // 点外/返回键关闭: 视为取消
    }
    if (!ok) return;
    this.unlinkingDiscussion = true;
    try {
      // Y02a 收敛: setChatDiscussionGroup 封装 (discussion_chat_id=0 解除, tl:13338)
      await TDLibService.getInstance().setChatDiscussionGroup(this.linkedChannelId, 0);
      this.getUIContext().getPromptAction().showToast({ message: this.rs('discussion_unlinked_done', '已解除关联') });
      this.linkedChannelId = 0;
      this.linkedChannelTitle = '';
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: this.rs('infoact_op_failed_perm', '操作失败 (可能权限不足)') });
    } finally {
      this.unlinkingDiscussion = false;
    }
  }

  // 公开/私密切换 (18-1): 打开=显示 username 输入行 (保存时预检+提交);
  // 关闭=确认后立即 setSupergroupUsername('') 转为私密 (与历史可见性即时生效语义一致)
  private async togglePublic(v: boolean): Promise<void> {
    if (v) {
      this.isPublic = true;
      return;
    }
    if (this.username.length === 0) {   // 本就私密: 无确认必要
      this.isPublic = false;
      this.usernameInput = '';
      return;
    }
    const prev = this.isPublic;
    // 鸿蒙 API: showDialog 二次确认 (移除公开链接不可逆) — res.index 为 buttons 下标 (取消=0/转私密=1),
    // 点外关闭走 reject 须 catch (下方取消分支回滚开关)
    this.getUIContext().getPromptAction().showDialog({
      title: this.rs('chatedit_to_private', '转为私密群组'),
      message: this.rs('chatedit_remove_link_confirm', '确定移除公开链接？其他用户将无法通过 t.me 链接搜索或加入该群组。'),
      buttons: [
        { text: this.rs('infoact_dialog_cancel', '取消'), color: $r('app.color.pc_text_secondary') },
        { text: this.rs('chatedit_to_private_btn', '转为私密'), color: $r('app.color.pc_red') },
      ],
    }).then(async (res: promptAction.ShowDialogSuccessResponse) => {
      if (res.index === 1) {
        try {
          await TDLibService.getInstance().setSupergroupUsername(this.chatId, '');
          this.username = '';
          this.usernameInput = '';
          this.isPublic = false;
          this.rememberUsername('');
          this.getUIContext().getPromptAction().showToast({ message: this.rs('chatedit_to_private_done', '已转为私密群组') });
        } catch (e) {
          this.isPublic = prev;   // 失败回滚开关
          this.getUIContext().getPromptAction().showToast({ message: this.rs('infoact_op_failed_perm', '操作失败 (可能权限不足)') });
        }
      } else {
        this.isPublic = prev;   // 取消: 回滚开关
      }
    }).catch(() => { this.isPublic = prev; });
  }

  private async doSave(): Promise<void> {
    const t: string = this.title.trim();
    if (t.length === 0) {
      this.getUIContext().getPromptAction().showToast({ message: this.rs('chatedit_name_required', '群名称不能为空') });
      return;
    }
    // 先校验地点 (经纬度), 通过后再提交, 避免校验失败时标题/描述已提交的部分保存 (PC_36-15)
    const latStr = this.latitude.trim();
    const lngStr = this.longitude.trim();
    let lat = 0;
    let lng = 0;
    if (latStr.length > 0 || lngStr.length > 0) {
      lat = Number(latStr);
      lng = Number(lngStr);
      if (isNaN(lat) || isNaN(lng) || lat < -90 || lat > 90 || lng < -180 || lng > 180) {
        this.getUIContext().getPromptAction().showToast({ message: this.rs('chatedit_coords_invalid', '经纬度格式不正确') });
        return;
      }
    }
    this.saving = true;
    try {
      // 18-1: 公开/私密 username 提交 (仅超群; 打开公开或修改链接时预检+提交, 关闭已在 togglePublic 即时执行)
      if (this.isSupergroup && this.isPublic) {
        const newU = this.usernameInput.trim();
        if (newU.length === 0) {
          this.getUIContext().getPromptAction().showToast({ message: this.rs('chatedit_public_link_required', '请填写公开链接 (username)') });
          return;
        }
        if (newU !== this.username) {
          const r = await TDLibService.getInstance().checkUsername(newU, this.chatId);
          if (r !== 'ok') {
            // checkChatUsername 预检失败不进入保存 (避免 setSupergroupUsername 报错后半段标题/描述丢失)
            const msg: string = r === 'taken' ? this.rs('chatedit_link_taken_2', '该链接已被占用') :
              (r === 'invalid' ? this.rs('chatedit_link_format', '链接格式无效 (仅字母/数字/下划线)') : this.rs('chatedit_link_unavailable', '当前无法使用该链接'));
            this.getUIContext().getPromptAction().showToast({ message: msg });
            return;
          }
          await TDLibService.getInstance().setSupergroupUsername(this.chatId, newU);
          this.username = newU;
          this.rememberUsername(newU);
        }
      }
      await TDLibService.getInstance().setChatTitle(this.chatId, t);
      // 描述仅在已预载 (允许清空) 或非空时提交, 避免预载失败时空串误清已有描述
      const desc: string = this.description.trim();
      if (this.descriptionLoaded || desc.length > 0) {
        await TDLibService.getInstance().setChatDescription(this.chatId, desc);
      }
      // 地点 (仅当填写了经纬度才提交; 频道行已隐藏, 保持为空)
      if (latStr.length > 0 || lngStr.length > 0) {
        await TDLibService.getInstance().setChatLocation(this.chatId, lat, lng, this.address.trim());
      }
      // R49-F30 消息签名 (仅频道; 双参一次提交; 与预载初值比对, 未变不发请求;
      // 预载失败时不提交, 避免误关已有签名)
      if (this.isChannel && this.signMessagesLoaded) {
        if (this.signMessages !== this.loadedSignMessages || this.showMessageSender !== this.loadedShowMessageSender) {
          await TDLibService.getInstance().toggleSupergroupSignMessages(this.chatId, this.signMessages, this.showMessageSender);
          this.loadedSignMessages = this.signMessages;
          this.loadedShowMessageSender = this.showMessageSender;
        }
      }
      this.getUIContext().getPromptAction().showToast({ message: this.rs('saved', '已保存') });
      this.onSaved();
      this.onClose();
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: this.rs('save_failed_short', '保存失败') });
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

      // 卡片 (内容超高时可滚动)
      Column() {
        Scroll() {
          Column() {
            Text(this.rs('chatedit_title', '编辑群资料'))
              .fontSize(16)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('app.color.pc_text'))

            // 头像 (点击更换)
            Stack() {
              PCAvatar({ dialogId: this.chatId, title: this.title, avatarSize: 72 })
              Row() {
                SymbolGlyph(SYM_CAMERA)
                  .fontSize(14)
                  .fontColor([Color.White])
              }
              .width(28)
              .height(28)
              .justifyContent(FlexAlign.Center)
              .backgroundColor($r('app.color.pc_overlay'))
              .borderRadius(14)
                .position({ x: 50, y: 50 })
            }
            .width(72)
            .height(72)
            .margin({ top: 14 })
            .onClick(() => { this.changePhoto(); })

            Text(this.rs('group_name_label', '群名称'))
              .fontSize(12)
              .fontColor($r('app.color.pc_text_hint'))
              .width('100%')
              .margin({ top: 14 })
            TextInput({ text: this.title, placeholder: this.rs('group_name_label', '群名称') })
              .width('100%')
              .height(38)
              .fontSize(14)
              .margin({ top: 4 })
              // setChatTitle 上限 128 字符 (td_api.tl:13229), 超长必保存失败 → 输入层直接截断
              .maxLength(128)
              .onChange((v: string) => { this.title = v; })

            Text(this.rs('chatedit_desc', '群描述'))
              .fontSize(12)
              .fontColor($r('app.color.pc_text_hint'))
              .width('100%')
              .margin({ top: 12 })
            TextArea({ text: this.description, placeholder: this.rs('chatedit_desc_optional', '群描述 (选填)') })
              .width('100%')
              .height(90)
              .fontSize(14)
              .margin({ top: 4 })
              // setChatDescription 上限 255 字符 (td_api.tl:13332), 超长必保存失败 → 输入层直接截断
              .maxLength(255)
              .onChange((v: string) => { this.description = v; })

            // 历史可见性 (仅超群; supergroupFullInfo.is_all_history_available, tl:2774; 切换 toggleSupergroupIsAllHistoryAvailable 即时生效, 需 can_change_info, tl:14989)
            if (!this.isChannel) {
              if (this.historyVisibilityLoaded) {
                Row() {
                  Column() {
                    Text(this.rs('chatedit_history_visibility', '历史可见性'))
                      .fontSize(12)
                      .fontColor($r('app.color.pc_text_hint'))
                      .width('100%')
                    Text(this.allHistoryAvailable ? this.rs('chatedit_history_all', '所有成员可查看完整历史消息') : this.rs('chatedit_history_new_only', '新成员无法查看加入前的历史消息'))
                      .fontSize(13)
                      .fontColor($r('app.color.pc_text_secondary'))
                      .width('100%')
                      .margin({ top: 2 })
                  }
                  .layoutWeight(1)
                  .alignItems(HorizontalAlign.Start)
                  Toggle({ type: ToggleType.Switch, isOn: this.allHistoryAvailable })
                    .enabled(!this.togglingHistory && this.canChangeInfo)
                    .onChange((v: boolean) => { this.toggleAllHistoryAvailable(v); })
                }
                .width('100%')
                .margin({ top: 12 })
              }

              // R56 F-H4: 禁止保存内容 (chat.has_protected_content, tl:3596; 群/频道通用,
              // toggleChatHasProtectedContent 需 can_change_info, tl:13260)
              if (this.protectedLoaded && this.canChangeInfo) {
                Row() {
                  Column() {
                    Text(this.rs('chatedit_protected', '禁止保存内容'))
                      .fontSize(12)
                      .fontColor($r('app.color.pc_text_hint'))
                      .width('100%')
                    Text(this.protectedContent ? this.rs('chatedit_protected_hint_on', '消息不可转发、截图或保存') : this.rs('chatedit_protected_hint_off', '成员可转发与保存消息'))
                      .fontSize(13)
                      .fontColor($r('app.color.pc_text_secondary'))
                      .width('100%')
                      .margin({ top: 2 })
                  }
                  .layoutWeight(1)
                  .alignItems(HorizontalAlign.Start)
                  Toggle({ type: ToggleType.Switch, isOn: this.protectedContent })
                    .enabled(!this.togglingProtected)
                    .onChange((v: boolean) => { this.toggleProtectedContent(v); })
                }
                .width('100%')
                .margin({ top: 12 })
              }

              // R56 F-H8: 隐藏成员列表 (supergroupFullInfo.has_hidden_members, tl:2745;
              // 权限位 can_hide_members, tl:2774 — 群主/有此权利的管理员才显示)
              if (!this.isChannel && this.hiddenMembersLoaded && this.canChangeInfo) {
                Row() {
                  Column() {
                    Text(this.rs('chatedit_hidden_members', '隐藏成员列表'))
                      .fontSize(12)
                      .fontColor($r('app.color.pc_text_hint'))
                      .width('100%')
                    Text(this.hiddenMembers ? this.rs('chatedit_hidden_members_on_hint', '成员列表与人数仅管理员可见') : this.rs('chatedit_hidden_members_off_hint', '所有成员可见成员列表'))
                      .fontSize(13)
                      .fontColor($r('app.color.pc_text_secondary'))
                      .width('100%')
                      .margin({ top: 2 })
                  }
                  .layoutWeight(1)
                  .alignItems(HorizontalAlign.Start)
                  Toggle({ type: ToggleType.Switch, isOn: this.hiddenMembers })
                    .enabled(!this.togglingHiddenMembers)
                    .onChange((v: boolean) => { this.toggleHiddenMembers(v); })
                }
                .width('100%')
                .margin({ top: 12 })
              }

              // R56 F-H9: 群主离群所有权转交提示 (getChatOwnerAfterLeaving → User; 仅群主展示,
              // 防止群主退出后群解散/无主)
              if (this.ownerAfterLeaving.trim().length > 0) {
                Row() {
                  Text(this.rs('chatedit_owner_after_leaving', '退出群组后，所有权将自动转交给 %1$s', this.ownerAfterLeaving.trim()))
                    .fontSize(12)
                    .fontColor($r('app.color.pc_text_secondary'))
                    .layoutWeight(1)
                }
                .width('100%')
                .margin({ top: 12 })
              }

              // R56 F-H7: 群贴纸包 (supergroupFullInfo.sticker_set_id, tl:2764; 权限位
              // can_set_sticker_set, tl:2747 — 群主/有此权利的管理员才显示; 点击弹选择器)
              if (!this.isChannel && this.groupStickerSetLoaded && this.canSetStickerSet) {
                Row() {
                  Column() {
                    Text(this.rs('chatedit_sticker', '群贴纸包'))
                      .fontSize(12)
                      .fontColor($r('app.color.pc_text_hint'))
                      .width('100%')
                    Text(this.groupStickerSetId > 0
                      ? this.rs('chatedit_sticker_current', '当前: %1$s', this.groupStickerSetName.length > 0 ? this.groupStickerSetName : String(this.groupStickerSetId))
                      : this.rs('chatedit_sticker_unset', '未设置 (成员消息将显示在群贴纸区)'))
                      .fontSize(13)
                      .fontColor($r('app.color.pc_text_secondary'))
                      .width('100%')
                      .margin({ top: 2 })
                  }
                  .layoutWeight(1)
                  .alignItems(HorizontalAlign.Start)
                  Text(this.rs('chatedit_sticker_change', '更改'))
                    .fontSize(12)
                    .fontColor($r('app.color.pc_accent'))
                    .padding({ left: 12, right: 12, top: 5, bottom: 5 })
                    .borderRadius(10)
                    .backgroundColor($r('app.color.pc_hover'))
                    .onClick(() => { this.pickGroupStickerSet(); })
                }
                .width('100%')
                .margin({ top: 12 })
              }

              // R56 F-H10: 聊天气泡强调色 (chat.accent_color_id, tl:2365; setChatAccentColor
              // 需 Premium, tl:13240 — 非 Premium 设置被拒时 catch 明确提示)
              if (this.accentColorLoaded) {
                Row() {
                  Column() {
                    Text(this.rs('accent_row', '聊天气泡颜色'))
                      .fontSize(12)
                      .fontColor($r('app.color.pc_text_hint'))
                      .width('100%')
                    Text(this.chatAccentColorId === 0
                      ? this.rs('accent_row_default', '默认颜色')
                      : this.rs('accent_row_custom', '自定义颜色 (Premium)'))
                      .fontSize(13)
                      .fontColor($r('app.color.pc_text_secondary'))
                      .width('100%')
                      .margin({ top: 2 })
                  }
                  .layoutWeight(1)
                  .alignItems(HorizontalAlign.Start)
                  Text(this.rs('chatedit_sticker_change', '更改'))
                    .fontSize(12)
                    .fontColor($r('app.color.pc_accent'))
                    .padding({ left: 12, right: 12, top: 5, bottom: 5 })
                    .borderRadius(10)
                    .backgroundColor($r('app.color.pc_hover'))
                    .onClick(() => { this.pickAccentColor(); })
                }
                .width('100%')
                .margin({ top: 12 })
              }

              // 19-2 群侧: 被关联为频道讨论区时显示状态行 (tdesktop 群设置"Linked Channel"), 群管理员可解除
              if (this.linkedChannelId !== 0) {
                Row() {
                  Column() {
                    Text(this.rs('discussion_group_linked_hint', '此群组是频道 %1$s 的讨论区', this.linkedChannelTitle))
                      .fontSize(12)
                      .fontColor($r('app.color.pc_text_hint'))
                      .width('100%')
                    Text(this.rs('discussion_channel_hint', '频道新帖将自动转发到该群组'))
                      .fontSize(13)
                      .fontColor($r('app.color.pc_text_secondary'))
                      .width('100%')
                      .margin({ top: 2 })
                  }
                  .layoutWeight(1)
                  .alignItems(HorizontalAlign.Start)
                  Button(this.rs('discussion_unlink', '解除关联'))
                    .fontSize(12)
                    .backgroundColor($r('app.color.pc_red'))
                    .height(30)
                    .enabled(!this.unlinkingDiscussion)
                    .onClick(() => { this.unlinkDiscussion(); })
                }
                .width('100%')
                .margin({ top: 12 })
              }

              // 地点 (经纬度 + 地址文本; setChatLocation)
              Text(this.rs('chatedit_location_optional', '地点 (群组位置, 选填)'))
                .fontSize(12)
                .fontColor($r('app.color.pc_text_hint'))
                .width('100%')
                .margin({ top: 12 })
              Row() {
                TextInput({ text: this.latitude, placeholder: this.rs('location_lat', '纬度') })
                  .layoutWeight(1)
                  .height(34)
                  .fontSize(13)
                  .onChange((v: string) => { this.latitude = v; })
                TextInput({ text: this.longitude, placeholder: this.rs('location_lng', '经度') })
                  .layoutWeight(1)
                  .height(34)
                  .fontSize(13)
                  .margin({ left: 8 })
                  .onChange((v: string) => { this.longitude = v; })
              }
              .width('100%')
              .margin({ top: 6 })
              TextInput({ text: this.address, placeholder: this.rs('chatedit_address_optional', '地址文本 (选填)') })
                .width('100%')
                .height(34)
                .fontSize(13)
                .margin({ top: 6 })
                .onChange((v: string) => { this.address = v; })
            }

            // R49-F30 消息签名 (仅频道; supergroup.sign_messages/show_message_sender 回显, tl:2728;
            // 双参保存链提交 doSave, 与公开链接同模式; 预载失败行隐藏)
            if (this.isChannel) {
              if (this.signMessagesLoaded) {
                Text(this.rs('chatedit_signature_title', '签名'))
                  .fontSize(12)
                  .fontColor($r('app.color.pc_text_hint'))
                  .width('100%')
                  .margin({ top: 12 })
                Row() {
                  Column() {
                    Text(this.rs('chatedit_sign_messages', '消息签名'))
                      .fontSize(12)
                      .fontColor($r('app.color.pc_text_hint'))
                      .width('100%')
                    Text(this.rs('chatedit_sign_messages_hint', '频道帖文中显示发布者名称'))
                      .fontSize(13)
                      .fontColor($r('app.color.pc_text_secondary'))
                      .width('100%')
                      .margin({ top: 2 })
                  }
                  .layoutWeight(1)
                  .alignItems(HorizontalAlign.Start)
                  Toggle({ type: ToggleType.Switch, isOn: this.signMessages })
                    .onChange((v: boolean) => { this.signMessages = v; })
                }
                .width('100%')
                .margin({ top: 12 })
                Row() {
                  Column() {
                    Text(this.rs('chatedit_show_message_sender', '显示发送者'))
                      .fontSize(12)
                      .fontColor($r('app.color.pc_text_hint'))
                      .width('100%')
                    Text(this.rs('chatedit_show_message_sender_hint', '在帖文中显示发送者信息'))
                      .fontSize(13)
                      .fontColor($r('app.color.pc_text_secondary'))
                      .width('100%')
                      .margin({ top: 2 })
                  }
                  .layoutWeight(1)
                  .alignItems(HorizontalAlign.Start)
                  Toggle({ type: ToggleType.Switch, isOn: this.showMessageSender })
                    .onChange((v: boolean) => { this.showMessageSender = v; })
                }
                .width('100%')
                .margin({ top: 12 })
              }
            }

            // 公开/私密 (18-1; 仅超群/频道; 本 fork 无 username 读取通道, 回显走本地记忆)
            if (this.isSupergroup) {
              Row() {
                Column() {
                  Text(this.rs('chatedit_public', '公开群组'))
                    .fontSize(12)
                    .fontColor($r('app.color.pc_text_hint'))
                    .width('100%')
                  Text(this.isPublic ? this.rs('chatedit_public_link_tpl2', '公开链接: t.me/%1$s', this.username) : this.rs('chatedit_private_desc', '私密群组: 仅受邀用户可加入'))
                    .fontSize(13)
                    .fontColor($r('app.color.pc_text_secondary'))
                    .width('100%')
                    .margin({ top: 2 })
                }
                .layoutWeight(1)
                .alignItems(HorizontalAlign.Start)
                Toggle({ type: ToggleType.Switch, isOn: this.isPublic })
                  .enabled(!this.usernameBusy)
                  .onChange((v: boolean) => { this.togglePublic(v); })
              }
              .width('100%')
              .margin({ top: 12 })
              if (this.isPublic) {
                Row() {
                  Text('t.me/')
                    .fontSize(13)
                    .fontColor($r('app.color.pc_text_hint'))
                  TextInput({ text: this.usernameInput, placeholder: 'username' })
                    .layoutWeight(1)
                    .height(34)
                    .fontSize(13)
                    // checkChatUsername 仅接受小写字母/数字/下划线 (td_api.tl:11438) → 输入即归一为小写
                    // R53-N2 接线: 先落草稿再触发实时预检 (async 不阻塞; 方法内请求令牌防迟到覆盖)
                    .onChange((v: string) => {
                      this.usernameInput = v.trim().toLowerCase();
                      this.onUsernameInputChanged();
                    })
                }
                .width('100%')
                .margin({ top: 6 })
                // R53-N2: 渲染实时预检结果 (ok 绿 / 失败红, 同 EditProfilePanel 配色); 空串不占位
                if (this.usernameHint.length > 0) {
                  Text(this.usernameHint)
                    .fontSize(11)
                    .fontColor(this.usernameHintOk ? $r('app.color.pc_online') : $r('app.color.pc_red'))
                    .width('100%')
                    .margin({ top: 4 })
                }
                Text(this.rs('chatedit_public_hint', '设置后其他用户可通过 t.me/username 搜索或加入该群组'))
                  .fontSize(11)
                  .fontColor($r('app.color.pc_text_secondary'))
                  .width('100%')
                  .margin({ top: 4 })
              }
            }

            // F29 频道「谁可发布」 (仅频道; 回显 supergroup.join_to_send_messages,
            // 切换 toggleSupergroupJoinToSendMessages 即时生效, 需 can_change_info)
            if (this.isChannel && this.joinToSendLoaded) {
              Row() {
                Column() {
                  Text(this.rs('chatedit_join_to_send', '订阅者可发消息'))
                    .fontSize(12)
                    .fontColor($r('app.color.pc_text_hint'))
                    .width('100%')
                  Text(this.joinToSendMessages ? this.rs('chatedit_join_to_send_hint_on', '所有订阅者均可发布消息') : this.rs('chatedit_join_to_send_hint_off', '仅管理员可发布消息'))
                    .fontSize(13)
                    .fontColor($r('app.color.pc_text_secondary'))
                    .width('100%')
                    .margin({ top: 2 })
                }
                .layoutWeight(1)
                .alignItems(HorizontalAlign.Start)
                Toggle({ type: ToggleType.Switch, isOn: this.joinToSendMessages })
                  .enabled(!this.togglingJoinToSend && this.canChangeInfo)
                  .onChange((v: boolean) => { this.toggleJoinToSend(v); })
              }
              .width('100%')
              .margin({ top: 12 })
            }

            Button(this.saving ? this.rs('contact_saving', '保存中…') : this.rs('contact_save', '保存'))
              .fontSize(14)
              .fontColor(Color.White)
              .backgroundColor($r('app.color.pc_accent'))
              .width('100%')
              .height(38)
              .margin({ top: 16 })
              .enabled(!this.saving)
              .onClick(() => { this.doSave(); })
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)
        }
        .layoutWeight(1)
        .scrollBar(BarState.Off)
      }
      .width(340)
      .constraintSize({ maxHeight: '92%' })
      .padding(20)
      .backgroundColor($r('app.color.pc_header'))
      .borderRadius(14)
      .shadow({ radius: 32, color: $r('app.color.pc_shadow') })
      .alignItems(HorizontalAlign.Start)
    }
    .width('100%')
    .height('100%')
  }
}
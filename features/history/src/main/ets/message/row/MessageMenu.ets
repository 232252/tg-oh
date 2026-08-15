// R64-2a: 自 pc/history/MessageMenu.ets 迁入 (纯移动)
import { TGMessage, MessageStatus, MessageType, createBlankMessage, rs } from '@tgoh/core';
import { History } from '@tgoh/core';
import { Dialogs } from '@tgoh/core';
import { TDLibService } from '@tgoh/core';
import { ReactionPickerPanel } from '../../pc/history/ReactionPickerPanel';
import { QUICK_REACTIONS } from '../../pc/history/ReactionData';
import { MENU_ACTION_CLEAR_SELECTION, MENU_ACTION_READ_TIME } from '../../pc/history/HistoryActions';
import { MenuActionType, MenuItemDef, buildMessageMenuItems, isReplaceableMedia } from './MessageMenuItems';
import { isPrivateChat } from './MessageRowResolver';
import { SYM_CLOCK, SYM_FORWARD, SYM_PLUS, SYM_TRASH, SYM_XMARK } from '@tgoh/uicomponents';
import { copyPickerUriToCache } from '@tgoh/utils';
import { photoAccessHelper } from '@kit.MediaLibraryKit';
import { picker } from '@kit.CoreFileKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { promptAction } from '@kit.ArkUI';

/**
 * 消息上下文菜单 (1:1 参照 Android ChatActivity 长按菜单)
 * 回复 / 引用 / 复制 / 翻译 / 转发 / 保存 / 编辑(仅自己: 文本/caption 消息,
 * 或 can_edit_media 授权的纯媒体消息, 14-1) /
 * 置顶 / 语音转文字 / 举报 / 删除 / 反应
 * 已读时间 (PC_42: 仅私聊双勾消息, 复用 getMessageReadDate 直取 toast)
 * 快速反应条 + ➕ 展开完整 ReactionPickerPanel
 * 多选态 (selectMode=true): 切换为批量操作 (转发所选/下载所选/复制所选/举报所选/删除所选/
 * 清除选择), 快速反应条隐藏
 */

@ComponentV2
export struct MessageMenu {
  @Param msg: TGMessage = createBlankMessage();
  @Param show: boolean = false;
  /** 多选模式激活: 菜单切换为批量操作 (转发所选/下载所选/复制所选/删除所选/清除选择;
   *  删除经 HistoryActions 路由到 batchDelete) */
  @Param selectMode: boolean = false;
  @Local showReactionPicker: boolean = false;
  /** 媒体替换编辑授权 (14-1): 菜单打开时异步 getMessageProperties (tl:11433) 取
   *  can_edit_media (td_api.h:20978) 注入 buildMessageMenuItems — 纯媒体消息 (无文本无
   *  caption) 的编辑项仅在该位为 true 时显示。undefined=未取到/未发起 (保守: 纯媒体不显示);
   *  false=服务端判定不可编辑 (编辑时限已过/非本人等)。文本/caption 消息不消费该位 */
  @Local canEditMedia: boolean | undefined = undefined;
  /** 消息可编辑预判 (R13 03-6): 菜单打开时异步 getMessageProperties 取 can_be_edited
   *  (td_api.h:20969) 注入 buildMessageMenuItems — 出站文本/caption 消息的编辑项门控:
   *  false=服务端判定不可编辑 (编辑时限已过等, 隐藏编辑项), undefined=未取到/未发起
   *  (保守放行显示, 防编辑项闪烁), true=可编辑。纯媒体消息不消费该位 (走 canEditMedia) */
  @Local canBeEdited: boolean | undefined = undefined;

  @Param onAction: (type: MenuActionType, emoji: string) => void = () => {};
  @Param onClose: () => void = () => {};

  /** 菜单打开时异步刷新媒体替换授权 (14-1)。仅纯媒体消息需要属性判定 (文本/caption
   *  消息沿用本地启发式); 多选态 (批量件菜单) 无编辑项, 跳过。
   *  R13 03-6: 出站文本/caption 消息同时取 can_be_edited 门控编辑项 (编辑时限已过隐藏)。
   *  竞态防护: 回包到达时按 msg.id 校验 — 菜单按需实例化 (HistoryPanel:2342 if(showMenu)),
   *  关闭重建后旧实例回包写入已被废弃, 此处仅丢弃不再触发重渲染 */
  aboutToAppear(): void {
    this.canEditMedia = undefined;
    this.canBeEdited = undefined;
    if (this.selectMode) return;
    const m = this.msg;
    // 纯媒体消息 → can_edit_media; 出站文本/caption 消息 → can_be_edited
    const needEditMedia: boolean = m.isMedia && m.text.length === 0 && m.mediaCaption.length === 0;
    const needBeEdited: boolean = m.isOutgoing && (m.text.length > 0 || m.mediaCaption.length > 0);
    if (!needEditMedia && !needBeEdited) return;
    const messageId = m.id;
    // getMessageProperties 本地计算 (无网络往返), 与 MessageRowMenus.showReadersGate 同款调用
    // (R53 Y02b 收敛至封装); 失败 (离线/未初始化) 保持 undefined → 保守: 纯媒体编辑项隐藏,
    // 文本编辑项放行
    TDLibService.getInstance().getMessageProperties(m.dialogId, messageId).then((props: Record<string, Object>) => {
      if (this.msg.id !== messageId) return;
      if (needEditMedia) {
        this.canEditMedia = props['can_edit_media'] === true;
      }
      if (needBeEdited) {
        this.canBeEdited = props['can_be_edited'] === true;
      }
    }).catch(() => {
      if (this.msg.id === messageId) {
        if (needEditMedia) {
          this.canEditMedia = false;
        }
        if (needBeEdited) {
          this.canBeEdited = undefined;
        }
      }
    });
  }

  /** 快速反应表情 (参照 Android reactions strip; 与 MessageRow hover 条共用 ReactionData 导出的公共常量) */

  /** 多选态「下载所选」门控 (F19): 受保护内容会话 (has_protected_content, F02a 映射)
   *  隐藏下载项 — 与 buildMessageMenuItems 复制/转发项的会话级判定同源 (chat 缺失时
   *  保守显示, 下载动作侧 MediaStore 亦会失败兜底) */
  private selectChatProtected(): boolean {
    const dlg = Dialogs.getInstance().getById(this.msg.dialogId);
    const chat = dlg !== undefined ? dlg.__tdChat : undefined;
    return chat !== undefined && chat.hasProtectedContent;
  }

  /** 菜单项构建 (委托导出的纯函数 buildMessageMenuItems; 显示条件与 MessageRow 右键菜单人工同步)。
   *  多选态切批量件: 转发 (HistoryPanel 按 selectedIds 传参) / 下载所选 (F19, 'export' 动作
   *  → HistoryActions 路由到 host.downloadSelected 批量下载媒体, 受保护会话隐藏) /
   *  复制所选 (复用 copy 动作, HistoryActions 按 inSelectMode 路由到 host.copySelectedText 收集文本) /
   *  举报所选 (39-2, 批量举报 reportChat message_ids) / 删除 (HistoryActions 多选态路由到 batchDelete) /
   *  清除选择 (退出多选, 动作类型经 MENU_ACTION_CLEAR_SELECTION 透传)
   *  私聊双勾消息 (出站+已读) 追加"已读时间"项 (PC_42): 动作经 MENU_ACTION_READ_TIME 透传,
   *  HistoryActions.showReadTime 复用 getMessageReadDate 直取时间 toast (面板已接线, 此处仅加入口) */
  private buildMenuItems(): MenuItemDef[] {
    if (this.selectMode) {
      const items: MenuItemDef[] = [];
      items.push({ type: 'forward', icon: SYM_FORWARD, label: rs('forward_selected', '转发所选'), danger: false });
      // 多选「下载所选」(F19, tdesktop AddDownloadFilesAction history_inner_widget.cpp:3407 /
      // 安卓 actionMode save_to): 批量下载所选媒体消息并保存到公共 Downloads, 进度经
      // MediaStore 下载任务列表反馈 (HistoryActions 'export' → host.downloadSelected);
      // 受保护内容会话 (has_protected_content) 隐藏 — 与复制/转发项同源判定
      if (!this.selectChatProtected()) {
        items.push({ type: 'export' as MenuActionType, icon: '⬇', label: rs('download_selected', '下载所选'), danger: false });
      }
      // 复制所选 (⧉ 与单条复制同图标; 多选态下 HistoryActions 不复制单条 menuMsg, 改走批量文本收集)
      items.push({ type: 'copy', icon: '⧉', label: rs('copy_selected', '复制所选'), danger: false });
      // 39-2: 多选消息举报 (reportChatResultMessagesRequired 场景: 服务器要求多选消息一起举报;
      // 动作复用单条 'report', HistoryActions 按 inSelectMode 路由到批量举报所选)
      items.push({ type: 'report', icon: '⚠', label: rs('report_selected', '举报所选'), danger: false });
      items.push({ type: 'delete', icon: SYM_TRASH, label: rs('delete_selected', '删除所选'), danger: true });
      // 清除选择 (✕ 退出多选; MenuActionType 未收录该语义, 经 string 断言透传)
      items.push({ type: MENU_ACTION_CLEAR_SELECTION as MenuActionType, icon: SYM_XMARK, label: rs('clear_selection', '清除选择'), danger: false });
      return items;
    }
    // PC_15-9 菜单权限位前置判定: 取当前会话 __tdChat 传参 (chat 级字段近似; 菜单仅在
    // 当前会话打开, dialogId 兜底防错配; 会话数据缺失时 chat=undefined → 函数内保守跳过判定)
    const dlg = Dialogs.getInstance().getSelected();
    const chat = (dlg !== undefined && dlg.id === this.msg.dialogId) ? dlg.__tdChat : undefined;
    // R13 03-6: canBeEdited 预判透传 (出站文本/caption 编辑项门控, false 隐藏)
    // R13 24-2: msgCanBeSaved 透传 (mapper message.can_be_saved → TGMessage.canBeSaved,
    // 受保护内容消息隐藏保存项; undefined=未知保守显示)
    const items = buildMessageMenuItems(this.msg, (key: string, fallback: string): string => rs(key, fallback),
      chat, this.canEditMedia, this.msg.canBeSaved, this.canBeEdited);
    // 已读时间 (PC_42): 仅私聊双勾消息 (出站 + 已读; 展示条件与 ✓✓ 状态行一致:
    // isRead || status===Read); getMessageReadDate (tl:11447) 复用, 面板已接线, 此处仅加菜单入口。
    // 动作类型 MenuActionType 未收录, 经 string 断言透传 (同 MENU_ACTION_CLEAR_SELECTION 模式)
    if (this.msg.isOutgoing && (this.msg.isRead || this.msg.status === MessageStatus.Read)
      && isPrivateChat(this.msg.dialogId)) {
      items.push({ type: MENU_ACTION_READ_TIME as MenuActionType, icon: SYM_CLOCK,
        label: rs('read_time', '已读时间'), danger: false });
    }
    return items;
  }

  /** 收藏 GIF (addSavedAnimation, tl:14568; 走 TDLibService 已封装公开方法 :1968,
   *  inputFileId 引用动画远端文件, 同 GifPanel 收藏手势; network/ 层禁改不新增封装)。
   *  菜单保持打开, 结果经 toast 反馈 (失败多为文件未就绪, 可重试) */
  private async saveGif(): Promise<void> {
    const ref = this.msg.mediaFileRef;
    if (!ref || ref.tdFileId <= 0) {
      this.getUIContext().getPromptAction().showToast({ message: rs('msgmenu_gif_unavailable', 'GIF 文件不可用') });
      return;
    }
    try {
      await TDLibService.getInstance().addSavedAnimation(ref.tdFileId);
      this.getUIContext().getPromptAction().showToast({ message: rs('msgmenu_gif_favorited', '已收藏 GIF') });
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: rs('msgmenu_gif_favorite_failed', '收藏 GIF 失败') });
    }
  }

  /** 05-7b: 纯媒体替换判定 (14-1 G1) — 无文本无 caption + isReplaceableMedia (出站
   *  Photo/Video/Document + tdFileId 引用) + can_edit_media 授权 (菜单打开时异步注入,
   *  未取到/未授权时编辑项本身已被 buildMessageMenuItems 隐藏, 此处双守卫防兜底路径)。
   *  仅此类消息的编辑项点击进入媒体替换流程; 文本/caption 消息保持原文本编辑链路 */
  private isPureMediaEditable(): boolean {
    const m = this.msg;
    return m.isMedia && m.text.length === 0 && m.mediaCaption.length === 0
      && isReplaceableMedia(m) && this.canEditMedia === true;
  }

  /** 05-7b: 纯媒体消息编辑项点击 — ActionMenu 二选:
   *  ① 更换媒体: 选择器 (按原消息类型) → History.replaceMedia 替换 →
   *    服务端 updateMessageContent 回灌刷新气泡 (History.onUpdate 媒体分支已全量回填);
   *  ② 编辑说明: 复用原 onAction('edit') 链路 (HistoryActions → startEdit 补 caption)。
   *  对齐 tdesktop 媒体编辑框 (更换按钮 + caption 字段双能力); 选单取消/关闭静默。
   *  菜单先关闭再开系统选择器 (防系统选择器返回后本浮层残留拦截点击) */
  private startMediaReplace(): void {
    const menuBtns: [promptAction.Button, promptAction.Button?, promptAction.Button?, promptAction.Button?, promptAction.Button?, promptAction.Button?] = [
      { text: rs('replace_media', '更换媒体'), color: $r('app.color.pc_accent') },
      { text: rs('edit_caption', '编辑说明'), color: $r('app.color.pc_text') },
      { text: rs('cancel', '取消'), color: $r('app.color.pc_text_secondary') },
    ];
    this.getUIContext().getPromptAction().showActionMenu({
      title: rs('edit_media_title', '编辑媒体'),
      buttons: menuBtns,
    }).then((r: promptAction.ShowDialogSuccessResponse) => {
      if (r.index === 0) {
        this.onClose();
        this.pickAndReplaceMedia();
      } else if (r.index === 1) {
        // 编辑说明: 走原编辑链路 (纯媒体 caption 预填空串, 输入后 editMessageMedia 原文件引用保存)
        this.onAction('edit', '');
      }
    }).catch(() => {
      // 选单异常/关闭: 静默 (不替换不编辑)
    });
  }

  /** 05-7b 更换媒体: 按原消息类型选新文件 → 拷沙箱物理路径 → History.replaceMedia。
   *  Photo/Video 消息 → 相册选择器 (photoAccessHelper.PhotoViewPicker 免权限, API 12 废弃
   *  picker.PhotoViewPicker, 同 ComposerAttach.pickPhoto; 两者可互换成照片/视频, tdesktop 同);
   *  Document 消息 → 文件选择器 (picker.DocumentViewPicker)。
   *  picker URI 为临时只读授权, TDLib inputFileLocal 需 realpath 物理路径校验
   *  (FileLoaderUtils.cpp:273) → copyPickerUriToCache 拷入 cacheDir (R2-C05 同先例)。
   *  kind 数值对齐 editMessageMediaReplace: 1=Photo 2=Video 3=Audio 其余=Document。 */
  private async pickAndReplaceMedia(): Promise<void> {
    const m = this.msg;
    let uris: string[] = [];
    let kind: string = 'file';   // copyPickerUriToCache kind (仅影响扩展名兜底)
    try {
      if (m.mediaType === MessageType.Document) {
        // picker.DocumentViewPicker (官方语义): 系统文件选择器 (免权限), select 返回
        // 所选文件 URI 数组; 用户取消返回空数组 (PhotoViewPicker 取消则抛 13900010)
        const options: picker.DocumentSelectOptions = new picker.DocumentSelectOptions();
        const docPicker: picker.DocumentViewPicker = new picker.DocumentViewPicker();
        uris = await docPicker.select(options);
      } else {
        // Photo/Video 消息: 照片与视频均可选 (替换类型可与原消息不同, TDLib 按载荷类型识别)
        // photoAccessHelper.PhotoViewPicker (官方语义): 相册选择器 (免权限, API 12 起替代
        // 已废弃 picker.PhotoViewPicker); photoUris 为 file://media 临时只读授权 URI,
        // 须拷入沙箱 (copyPickerUriToCache) 供 TDLib 读物理路径
        const options: photoAccessHelper.PhotoSelectOptions = new photoAccessHelper.PhotoSelectOptions();
        options.maxSelectNumber = 1;
        options.MIMEType = photoAccessHelper.PhotoViewMIMETypes.IMAGE_VIDEO_TYPE;
        const photoPicker: photoAccessHelper.PhotoViewPicker = new photoAccessHelper.PhotoViewPicker();
        const result: photoAccessHelper.PhotoSelectResult = await photoPicker.select(options);
        uris = result.photoUris;
        if (uris === undefined) uris = [];
        // URI 前缀 file://media/Video (大写 V) — indexOf 忽略大小写, 防 .mov/.mp4 视频被误判为照片
        const lower: string = uris.length > 0 ? uris[0].toLowerCase() : '';
        kind = (lower.indexOf('video') >= 0 || lower.endsWith('.mp4') || lower.endsWith('.mov')) ? 'video' : 'photo';
      }
    } catch (e) {
      // 区分用户取消 (picker 抛 code=13900010, 静默) 与真实异常 (提示, 防「更换无效」假象)
      const bizErr = e as BusinessError;
      if (bizErr === undefined || bizErr.code !== 13900010) {
        this.getUIContext().getPromptAction().showToast({ message: rs('attach_pick_failed', '选择文件失败') });
      }
      return;
    }
    if (uris.length === 0) return; // 取消选择
    const localPath: string = await copyPickerUriToCache(uris[0], 'editmedia_', kind);
    if (localPath.length === 0) {
      this.getUIContext().getPromptAction().showToast({ message: rs('edit_media_pick_failed', '媒体文件不可用') });
      return;
    }
    // kind 数值: photo→1 video→2 其余→4 (Document; 4 非 1/2/3 走 editMessageMediaReplace 兜底分支)
    const kindNum: number = kind === 'photo' ? 1 : (kind === 'video' ? 2 : 4);
    try {
      const ok = await History.getInstance().replaceMedia(m.id, kindNum, localPath);
      if (ok) {
        this.getUIContext().getPromptAction().showToast({ message: rs('edit_media_replaced', '媒体已替换') });
      }
    } catch (e2) {
      // replaceMedia 内部已 toast 失败原因; 此处兜底防异常上抛闪退
      this.getUIContext().getPromptAction().showToast({ message: rs('edit_media_replaced_failed', '媒体替换失败') });
    } finally {
      // 清理临时拷贝 (await 已完成 = TDLib 已读完本地文件, 与 sendAsFile 同款清理范式)
      // fs.unlinkSync (官方语义): 同步删除文件; 文件不存在/被系统清理抛异常 → catch 忽略
      try {
        fs.unlinkSync(localPath);
      } catch (e3) {
        // 文件可能已被系统清理
      }
    }
  }

  build() {
    if (this.show) {
      Stack() {
        // 半透明遮罩 (点击关闭)
        Column()
          .width('100%')
          .height('100%')
          .backgroundColor($r('app.color.pc_overlay'))
          .onClick(() => { this.onClose(); })

        // 菜单面板
        Column() {
          // 快速反应条 (末尾➕展开完整选择器); 多选态隐藏 (反应为单条消息语义, 菜单只留批量件)
          if (!this.selectMode) {
            Row() {
              ForEach(QUICK_REACTIONS, (emoji: string) => {
                Text(emoji)
                  .fontSize(24)
                  // 菜单面板固定 200vp 宽: 6 个 emoji + ➕ 固有宽度 ≈298vp, 固定左右 padding
                  // 会溢出面板并被 .clip(true) 裁掉尾部 (emoji/➕ 不可见不可点) — 改按
                  // layoutWeight 均分剩余宽度 (textAlign 居中), 任意 emoji 字形宽度下必不溢出
                  .textAlign(TextAlign.Center)
                  .layoutWeight(1)
                  .padding({ top: 6, bottom: 6 })
                  .onClick(() => {
                    this.onAction('react', emoji);
                  })
              }, (emoji: string, idx: number) => emoji + idx)
              // ➕ 展开完整反应选择面板
              SymbolGlyph(SYM_PLUS)
                .fontSize(18)
                .fontColor([$r('app.color.pc_text_secondary')])
                .padding({ left: 8, right: 8, top: 6, bottom: 6 })
                .onClick(() => {
                  this.showReactionPicker = true;
                })
                .accessibilityText(rs('a11y_more', '更多'))
            }
            .width('100%')
            .justifyContent(FlexAlign.SpaceEvenly)
            .padding({ top: 4, bottom: 4 })

            Divider().color($r('app.color.pc_divider')).margin({ left: 8, right: 8 })
          }

          // 菜单项列表 (项多时滚动, 防超出屏幕; 高度超限后 Scroll 内部滚动)
          Scroll() {
            Column() {
              ForEach(this.buildMenuItems(), (item: MenuItemDef) => {
                Row() {
                  if (typeof item.icon !== 'string') {
                    SymbolGlyph(item.icon)
                      .fontSize(16)
                      .width(24)
                      .fontColor([$r('app.color.pc_text_secondary')])
                  } else {
                    // 文本图标与 SymbolGlyph 同框居中: SymbolGlyph 默认居中, Text 默认左对齐
                    // (窄字形如 '⧉'/'☑' 在 24vp 槽内贴左) — 两者混排时行间图标横向错位 ~4vp
                    Text(item.icon as string).fontSize(16).width(24).textAlign(TextAlign.Center).fontColor($r('app.color.pc_text_secondary'))
                  }
                  Text(item.label)
                    .fontSize(14)
                    .fontColor(item.danger ? $r('app.color.pc_red') : $r('app.color.pc_text'))
                    .margin({ left: 12 })
                }
                .width('100%')
                .height(42)
                .padding({ left: 16, right: 16 })
                .onClick(() => {
                  // 保存 GIF 直调 TDLibService 封装 (addSavedAnimation tl:14568, :1968), 不经 HistoryActions 路由
                  if (item.type === 'savegif') {
                    this.saveGif();
                  } else if (item.type === 'edit' && this.isPureMediaEditable()) {
                    // 05-7b: 纯媒体消息编辑项 → 更换媒体/编辑说明二选 (替换走 History.replaceMedia,
                    // 编辑说明回退原 onAction 链路); 文本/caption 消息编辑不受影响
                    this.startMediaReplace();
                  } else {
                    this.onAction(item.type, '');
                  }
                })
              }, (item: MenuItemDef) => item.type)
            }
            .width('100%')
          }
          .scrollBar(BarState.Auto)
          .constraintSize({ maxHeight: 360 })
        }
        .width(200)
        .backgroundColor($r('app.color.pc_header'))
        .borderRadius(12)
        .shadow({ radius: 20, color: $r('app.color.pc_shadow') })
        .clip(true)

        // 完整反应选择面板 — 独立浮层 (原嵌在 200vp 宽 + .clip(true) 的菜单 Column 内:
        // 360 宽右侧 ~4 列 emoji 与分类 tab 被硬裁不可点, 菜单总高越出矮窗口。
        // 移至菜单全屏 Stack 层居中渲染, 不受菜单柱裁剪; 菜单内仅保留 ➕ 入口)
        if (this.showReactionPicker) {
          ReactionPickerPanel({
            chatId: this.msg.dialogId,
            messageId: this.msg.id,
            onPick: (emoji: string) => {
              this.onAction('react', emoji);
            },
            onClose: () => {
              this.showReactionPicker = false;
            }
          })
        }
      }
      .width('100%')
      .height('100%')
      .position({ x: 0, y: 0 })
    }
  }
}


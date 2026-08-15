/**
 * Composer 输入栏附件发送链路 (从 Composer.ets 抽出)
 *
 * 职责: 相册/文件/拍照/联系人/剪贴板粘贴/位置/发送为文件的发送链路 —— 各入口统一
 * slowModeBlocked/写权限受限拦截 + 附件菜单收起, 临时文件/发送收尾等状态读写与 UI 提示
 * 经 ComposerAttachCb 回调注入 (Composer 持有 @State 与 UIContext)。
 * 原实现逐字迁移 (仅把 this.* 接收者改为回调/参数), 行为零变化。
 * TDLibService/History 调用与临时文件清理仍在本类。
 */
import { History, rs, ImageUtil } from '@tgoh/core';
import { ChatFacade } from '@tgoh/core';
import { Dialogs } from '@tgoh/core';
import { TDLibService } from '@tgoh/core';
import { tdMessageToTGMessage } from '@tgoh/core';
import { copyPickerUriToCache } from '@tgoh/utils';
// @kit 模块总览 (本文件全部鸿蒙 API 来源): CoreFileKit(picker 文件选择/fileIo 临时文件) ·
// MediaLibraryKit(photoAccessHelper 相册) · CameraKit(cameraPicker 拍照录像) · AbilityKit(common.Context) ·
// ArkUI(promptAction 菜单/toast) · BasicServicesKit(pasteboard 剪贴板/BusinessError) · ImageKit(image 编码)
import { picker } from '@kit.CoreFileKit';
import { photoAccessHelper } from '@kit.MediaLibraryKit';
import { camera, cameraPicker } from '@kit.CameraKit';
import { common } from '@kit.AbilityKit';
import { promptAction } from '@kit.ArkUI';
import { fileIo as fs } from '@kit.CoreFileKit';
import { pasteboard } from '@kit.BasicServicesKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { image } from '@kit.ImageKit';
import { PendingSendFile, buildPendingFile } from './SendFilesBox';

/** Composer 侧回调集 (状态读写/UIContext 提示经此注入, 防跨组件状态持有) */
interface ComposerAttachCb {
  /** 慢速模式发送拦截 (倒计时中 → toast 提示并返回 true; 各发送路径统一检查) */
  slowModeBlocked: () => boolean;
  /** Toast 提示 (UIContext.getPromptAction 由 Composer 持有) */
  showToast: (message: string) => void;
  /** i18n 取文案回调 (宿主 Composer.rs 注入; 资源缺失回退中文字面量) */
  rs: (key: string, fallback: string, ...args: Array<string | number>) => string;
  /** 附件菜单收起 (各入口统一置 showAttachMenu=false) */
  closeAttachMenu: () => void;
  /** 附件已选择 → 待确认文件列表 (B6: 不再直接发送, 打开 SendFilesBox 确认; 确认后由 Composer 走现有发送链路) */
  onFilesPicked: (files: PendingSendFile[]) => void;
  /** 会话写权限受限 (被禁言/仅管理员可发言 → 拦截发送) */
  isWriteRestricted: () => boolean;
  /** 发送成功收尾: 清空输入/超长标记/草稿快照 (pendingDraft 作废防防抖回写) */
  onTextSent: (id: number) => void;
  /** 位置发送成功收尾: 收起输入区并清空经纬度 */
  onLocationSent: () => void;
  /** 剪贴板纯文本插入输入框光标处 (插入+草稿+typing, Composer 私有辅助) */
  insertClipboardText: (text: string) => void;
  /** 宿主 Context (cacheDir 临时文件 / CameraPicker) */
  getHostContext: () => common.Context;
  /** 联系人选择 ActionMenu (UIContext 绑定) */
  showActionMenu: (options: promptAction.ActionMenuOptions) => Promise<promptAction.ShowDialogSuccessResponse>;
}

/** 附件发送链路实现 (无 UI 无状态; 回调由 Composer 注入) */
export class ComposerAttach {
  private cb: ComposerAttachCb;

  constructor(cb: ComposerAttachCb) {
    this.cb = cb;
  }

  /** 超长消息『发送为文件』— 全文写入 cacheDir 临时 .txt, 以文档消息发送, 完成后清理。
   *  复用 pasteImageFromClipboard 的 fs 写入范式与 TDLibService.sendMedia 的 inputMessageDocument 封装。 */
  async sendAsFile(text: string): Promise<void> {
    const t = text.trim();
    if (t.length === 0) return;
    const dlg = Dialogs.getInstance().getSelected();
    if (!dlg) return;
    if (this.cb.slowModeBlocked()) return;
    // 写权限受限时拦截 (与 doSend 同文案, 防被禁言用户经"发送为文件"路径绕过)
    if (this.cb.isWriteRestricted()) {
      this.cb.showToast(rs('no_send_permission', '您暂无发送权限'));
      return;
    }
    // 写入临时 .txt (文件名含时间戳防并发冲突; 文档名取文件 basename)
    const ctx = this.cb.getHostContext();
    const tmpPath = ctx.cacheDir + '/long_message_' + Date.now() + '.txt';
    try {
      // 打开模式位或: READ_ONLY|WRITE_ONLY 恒等 READ_WRITE(3), 直接写 READ_WRITE 免误导 (官方 OpenMode 枚举)
      const fd = fs.openSync(tmpPath, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE);
      fs.writeSync(fd.fd, t);
      fs.closeSync(fd);
    } catch (e) {
      this.cb.showToast(rs('attach_temp_write_failed', '临时文件写入失败'));
      return;
    }
    try {
      // caption 取文本前 100 字符作预览 (完整内容在 .txt 中)
      const cap: string = t.length > 100 ? t.substring(0, 100) + '…' : t;
      // R11 (#56 回复态收口): sendAsFile 同样须携带回复引用 — 快照 composeState
      // (History 公开访问器 getComposeState, ComposerAttach 无状态不持镜像; 同 R42 A3
      // 多图粘贴范式), 仅回复态 (mode===1) 取 targetId 透传 reply_to, 编辑态 (mode===2)
      // 不得把被编辑消息 id 当 reply_to 误挂; 随即 cancelCompose 消费回复条 —
      // 防发送后回复条残留、下一条消息误挂旧 reply_to (与 #56 各发送路径同语义)。
      // TDLibService.sendMedia 第 7 参 replyToMessageId>0 时附 inputMessageReplyToMessage
      // (内部不消费 composeState, 须本处显式 cancel); quote 字段不随媒体透传 (同 R38 FIX-16)
      const cs = History.getInstance().getComposeState();
      const replyToMsgId: number = cs.mode === 1 ? cs.targetId : 0;
      if (replyToMsgId > 0) {
        History.getInstance().cancelCompose();
      }
      const sent = await TDLibService.getInstance().sendMedia(dlg.id, tmpPath, 'long_message.txt', 'text/plain', 'document', cap, replyToMsgId);
      // 竞态守卫: await 期间会话已切换 → 丢弃回执, 防消息错入新会话列表 (真实消息由 updateNewMessage 补入)
      if (Dialogs.getInstance().getSelectedId() !== dlg.id) return;
      History.getInstance().appendIncoming(tdMessageToTGMessage(sent, dlg.id));
      // 发送后清除会话草稿: pendingDraft 快照同步作废 + 落盘标记刷新 (O-04 统一走 Composer.clearCloudDraft)
      this.cb.onTextSent(dlg.id);
      this.cb.showToast(rs('attach_sent_as_file', '已发送为文件'));
    } catch (e) {
      this.cb.showToast(rs('send_failed', '发送失败'));
    } finally {
      // 发送完成/失败均清理临时文件 (防 cacheDir 累积)
      try {
        fs.unlinkSync(tmpPath);
      } catch (e2) {
        // 文件可能已不存在
      }
    }
  }

  /** 打开相册选择图片 (1:1 参照 Android PhotoPicker) */
  async pickPhoto(): Promise<void> {
    this.cb.closeAttachMenu();
    if (this.cb.slowModeBlocked()) return;
    // 写权限受限时拦截 (与 doSend 同文案, 防被禁言用户经相册路径绕过)
    if (this.cb.isWriteRestricted()) {
      this.cb.showToast(rs('no_send_permission', '您暂无发送权限'));
      return;
    }
    try {
      // picker.PhotoViewPicker API12 废弃 → photoAccessHelper.PhotoViewPicker (@kit.MediaLibraryKit)
      const options: photoAccessHelper.PhotoSelectOptions = new photoAccessHelper.PhotoSelectOptions();
      options.maxSelectNumber = 10;
      options.MIMEType = photoAccessHelper.PhotoViewMIMETypes.IMAGE_VIDEO_TYPE;
      const photoPicker: photoAccessHelper.PhotoViewPicker = new photoAccessHelper.PhotoViewPicker();
      const result: photoAccessHelper.PhotoSelectResult = await photoPicker.select(options);
      // 官方语义: photoUris 为 file://media 临时只读授权 URI (官方 photoviewpicker 推荐模式: 退出后台即失效) —
      // 本类不直接消费, 经 SendFilesBox 确认后由 Composer → PCUri.copyPickerUriToCache 落沙箱供 TDLib 读
      // 物理路径 (PCUri.ets:36-41 权威注释; 不落沙箱原样透传必 400 失败)
      if (result.photoUris && result.photoUris.length > 0) {
        // B6: 附件确认框 — 不再直接发送, 汇总待确认列表 (名称/大小/类型) 交给 SendFilesBox,
        // 确认后由 Composer.sendPendingFiles 走现有链路 (全部图片且 >1 张 → sendAlbumPath 合并;
        // 含视频或单张 → 逐张 sendMediaPath, 判定逻辑与本处 kind 一致)
        // 注: photoAccessHelper URI 为 file://media/Video/... (大写 V), indexOf 必须忽略大小写,
        // 否则 .mov/.mp4 等视频被误判为照片 (原 bug: 视频当照片发送失败/预览错误)
        // 注: 原『单视频 → VideoTrimmer 剪辑面板』入口已移除 — trimUnavailable 恒 true
        // (SDK 无时间范围裁剪 API), 面板无法产出裁剪结果, 该入口误导用户;
        // 单视频直接落入确认框, 确认后逐张 sendMediaPath (kind=video)
        const files: PendingSendFile[] = [];
        for (let i = 0; i < result.photoUris.length; i++) {
          const uri: string = result.photoUris[i];
          const lower: string = uri.toLowerCase();
          const kind: string = lower.indexOf('video') >= 0 || lower.endsWith('.mp4') ? 'video' : 'photo';
          files.push(buildPendingFile(uri, kind));
        }
        this.cb.onFilesPicked(files);
      }
    } catch (e) {
      // F18: 区分用户取消 (picker 抛 code=13900010, 静默) 与真实异常 (提示失败, 防"附件点击无效"假象)
      const bizErr = e as BusinessError;
      if (bizErr.code !== 13900010) {
        this.cb.showToast(rs('attach_pick_failed', '选择文件失败'));
      }
    }
  }

  /** 从剪贴板粘贴发送 (扩展支持文件URI; 补纯文本粘贴入输入框光标处)。
   *  检查剪贴板: 1) 图片 PixelMap → 预览确认后发送图片 (PC_24: 与位置确认 sendLocationInput 同风格的
   *  ActionMenu 确认 — 尺寸文本预览 + 发送/取消, 防误触直接发送)
   *  2) 文件 URI → 落沙箱后发送文件  3) 纯文本 → 插入输入框光标处  4) 空 → 提示「剪贴板没有可粘贴的内容」 */
  async pasteImageFromClipboard(): Promise<void> {
    this.cb.closeAttachMenu();
    if (this.cb.slowModeBlocked()) return;
    try {
      // 官方语义: 读剪贴板须应用在前台, 系统自动弹授权 (READ_PASTEBOARD 受限权限不可声明);
      // 授权具时效性 — 退后台/复制新内容后读取可能失败 (Composer.ets:2957 同款先例)
      const sysBoard = pasteboard.getSystemPasteboard();
      const data = await sysBoard.getData();
      // 优先检查文件 URI (从文件管理器复制的文件)
      for (let i = 0; i < data.getRecordCount(); i++) {
        const record = data.getRecord(i);
        const mt: string = record.mimeType;
        // 文件 URI 记录 (文件管理器复制, 如 application/*, video/*, audio/*)
        if (mt.indexOf('text/uri-list') >= 0 || mt === 'application/x-filesystem-uri') {
          // 读 record.uri (原读 plainText: 文件 URI 记录无纯文本字段 → 恒空, 粘贴文件失效)
          let uri: string = '';
          try {
            uri = record.uri;
          } catch (e) {
            // 异常记录无 URI: 跳过继续检查下一记录
          }
          if (uri && uri.length > 0) {
            // 写权限受限时拦截 (与 doSend 同文案; 纯文本粘贴不拦截, 仅输入框插入)
            if (this.cb.isWriteRestricted()) {
              this.cb.showToast(rs('no_send_permission', '您暂无发送权限'));
              return;
            }
            // R49 F12 (R48 A05 N4 / B01 B2 交叉确认): 文件管理器复制的剪贴板 URI 为
            // file://docs 临时授权形态 — TDLib inputFileLocal 必经 realpath 物理路径校验
            // (PCUri.ets:36-41), 原样直发必 400; 发送前先 copyPickerUriToCache 落沙箱
            // cacheDir (幂等: 已转物理路径直返; 失败返回空串), 与 picker 落沙箱同源
            // (Composer.preuploadThenSend:2552 兜底) + 拖放落盘范式 (FileDropHelper)
            const localPath: string = await copyPickerUriToCache(uri, 'attach_', 'file');
            if (localPath.length === 0) {
              this.cb.showToast(rs('attach_file_read_failed', '文件读取失败'));
              return;
            }
            // 发送结果分支提示 (原 fire-and-forget 恒报成功): 仅成功报『已粘贴文件并发送』;
            // 失败清理本次落盘副本 (仅当确实新建副本 — 幂等直返原路径时不删), 防 cacheDir
            // 累积; 成功保留供 TDLib 异步上传/离线回放读取 (History.ets:2406 同款语义,
            // cacheDir 系统可清理兜底, 参照 ShareSender 失败清理/成功保留范式)
            // R50 A6 (R49-L5 观察项 a): 剪贴板粘贴文件按扩展名判定 kind — 与 F50 pickFile 同款
            // (音频扩展名 → audio 音乐气泡, .gif → animation; 原恒 'document' → 粘贴 mp3/gif 必发
            // 文档); 判定基于 localPath — copyPickerUriToCache 落盘保留源扩展名 (PCUri.inferPickerExt ①)
            const lowerPath: string = localPath.toLowerCase();
            let pasteKind: string = 'document';
            if (lowerPath.endsWith('.gif')) {
              pasteKind = 'animation';
            } else if (lowerPath.endsWith('.mp3') || lowerPath.endsWith('.ogg') || lowerPath.endsWith('.opus')
              || lowerPath.endsWith('.m4a') || lowerPath.endsWith('.flac') || lowerPath.endsWith('.wav')
              || lowerPath.endsWith('.aac')) {
              pasteKind = 'audio';
            }
            const sent: boolean = await History.getInstance().sendMediaPath(localPath, pasteKind);
            if (sent) {
              this.cb.showToast(rs('paste_files_sent', '已粘贴文件并发送'));
            } else {
              this.cb.showToast(rs('send_failed', '发送失败'));
              if (localPath !== uri) {
                try {
                  fs.unlinkSync(localPath);
                } catch (e2) {
                  // 文件可能已不存在
                }
              }
            }
            return;
          }
        }
      }
      // 查找图片类型的 record (收集全部; 原实现 break 只取首张, 多图粘贴仅发送一张)
      let pixelMaps: image.PixelMap[] = [];
      for (let i = 0; i < data.getRecordCount(); i++) {
        const record = data.getRecord(i);
        const mt: string = record.mimeType;
        if (mt.indexOf('image') >= 0) {
          const pm = record.pixelMap as image.PixelMap;
          if (pm) {
            pixelMaps.push(pm);
          }
        }
      }
      if (pixelMaps.length === 0) {
        // 无图片/文件时读取纯文本 (text/plain), 插入输入框光标处 (PC 行为)
        const plain: string | undefined = data.getPrimaryText();
        if (plain && plain.length > 0) {
          this.cb.insertClipboardText(plain);
          return;
        }
        this.cb.showToast(rs('paste_clipboard_empty', '剪贴板没有可粘贴的内容'));
        return;
      }
      // 写权限受限时拦截 (与 doSend 同文案; 剪贴板图片粘贴先确认再发送)
      if (this.cb.isWriteRestricted()) {
        this.cb.showToast(rs('no_send_permission', '您暂无发送权限'));
        return;
      }
      // PC_24: 粘贴图片预览 — 发送前先弹『发送/取消』确认 (与位置确认 sendLocationInput 同风格:
      // ActionMenu 标题文本预览 + 发送/取消按钮, 防误触直接发送)。注: ActionMenu 标题仅支持文本,
      // 无法内嵌缩略图, 预览取第一张 PixelMap 尺寸作文本预览 (同位置确认的『纬度/经度』文本预览);
      // 仅点『发送』(index=0) 才落盘发送, 取消 (index=1) / 关闭 (index=-1) / 菜单异常均静默不发送
      let sizeText: string = '';
      try {
        const info = pixelMaps[0].getImageInfoSync();
        sizeText = String(info.size.width) + '×' + String(info.size.height);
      } catch (e) {
        // 尺寸读取失败: 标题仅显示类型
      }
      // 确认菜单 (复用 sendLocationInput 的 ActionMenu 选单模式, 按钮 6 元组)
      const menuBtns: [promptAction.Button, promptAction.Button?, promptAction.Button?, promptAction.Button?, promptAction.Button?, promptAction.Button?] = [
        { text: rs('send', '发送'), color: $r('app.color.pc_accent') },
        { text: rs('cancel', '取消'), color: $r('app.color.pc_text_secondary') },
      ];
      let confirmed: boolean = false;
      try {
        const r = await this.cb.showActionMenu({
          title: rs('paste_send_photo', '发送图片') + (sizeText.length > 0 ? ' (' + sizeText + ')' : ''),
          buttons: menuBtns,
        });
        confirmed = r.index === 0;
      } catch (e) {
        // 确认弹窗异常: 按取消处理, 静默 (不发送, 同 sendLocationInput)
        confirmed = false;
      }
      if (!confirmed) return;
      // 逐张 PixelMap → PNG 文件 (cacheDir, 文件名带序号防同毫秒并发冲突) 并发送;
      // await 确保 TDLib 已读完本地文件后才可安全删除。发送失败即中止: 保留已落盘临时文件供重试,
      // 仅全部成功才清理全部临时 PNG (防 cacheDir 累积, sendAsFile 同款清理)
      const ctx = this.cb.getHostContext();
      const tmpPaths: string[] = [];
      // R42 A3 (R41 A2 §3 观察项): 多图粘贴逐张循环同族 — 原链路首张 sendMediaPath 内部按
      // composeState mode===1 取 targetId 后 cancelCompose 消费, 后续条目回复态已清 →
      // 多图粘贴仅首张携带回复引用; 显式透传 (replyToMsgId>0) 时 sendMediaPath 不内部消费,
      // 循环结束统一取消一次 (对齐 R41 A2 Composer 修复范式)。快照经 History 公开访问器
      // getComposeState() 读取 (ComposerAttach 无状态, 不持有 composeState 镜像)。
      // quote 字段不随媒体透传: sendMediaPath 第 4 参仅 message_id (R38 FIX-16 同款)
      const cs = History.getInstance().getComposeState();
      const replyToMsgId: number = cs.mode === 1 ? cs.targetId : 0;
      for (let i = 0; i < pixelMaps.length; i++) {
        const tmpPath = ctx.cacheDir + '/paste_' + Date.now() + '_' + i + '.png';
        // PixelMap → PNG ArrayBuffer (经平台层 ImageUtil.packToBuffer, 免编码器实例手动 release)
        const buf: ArrayBuffer | undefined = await ImageUtil.get().packToBuffer(pixelMaps[i], 'image/png', 95);
        if (buf === undefined) {
          this.cb.showToast(rs('paste_failed_nth', '发送失败 (第 %1$d 张)', i + 1));
          if (replyToMsgId > 0) {
            History.getInstance().cancelCompose();
          }
          return;
        }
        // 打开模式位或: READ_ONLY|WRITE_ONLY 恒等 READ_WRITE(3), 直接写 READ_WRITE 免误导 (官方 OpenMode 枚举)
        const fd = fs.openSync(tmpPath, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE);
        fs.writeSync(fd.fd, buf);
        fs.closeSync(fd);
        tmpPaths.push(tmpPath);
        if (!(await History.getInstance().sendMediaPath(tmpPath, 'photo', '', replyToMsgId))) {
          this.cb.showToast(rs('paste_failed_nth', '发送失败 (第 %1$d 张)', i + 1));
          // 失败即中止路径同样消费回复态 (与原首条内部 cancelCompose 时机等价, 防回复条滞留)
          if (replyToMsgId > 0) {
            History.getInstance().cancelCompose();
          }
          return;
        }
      }
      // 发送即消费回复态 (与文本 sendTextEx 语义一致): 循环结束统一取消, 单张路径同参同行为
      if (replyToMsgId > 0) {
        History.getInstance().cancelCompose();
      }
      // 全部成功: 单张沿用原文案, 多张提示数量; 再统一清理临时 PNG
      if (pixelMaps.length === 1) {
        this.cb.showToast(rs('paste_photos_sent_one', '已粘贴图片并发送'));
      } else {
        this.cb.showToast(rs('paste_photos_sent_many', '已粘贴 %1$d 张图片', pixelMaps.length));
      }
      for (const p of tmpPaths) {
        try {
          fs.unlinkSync(p);
        } catch (e2) {
          // 文件可能已不存在
        }
      }
    } catch (e) {
      this.cb.showToast(rs('paste_failed', '粘贴失败'));
    }
  }

  /** 打开文件选择器 (1:1 参照 Android PhotoPicker 文件模式) */
  async pickFile(): Promise<void> {
    this.cb.closeAttachMenu();
    if (this.cb.slowModeBlocked()) return;
    // 写权限受限时拦截 (与 doSend 同文案, 防被禁言用户经文件选择路径绕过)
    if (this.cb.isWriteRestricted()) {
      this.cb.showToast(rs('no_send_permission', '您暂无发送权限'));
      return;
    }
    try {
      const options: picker.DocumentSelectOptions = new picker.DocumentSelectOptions();
      options.maxSelectNumber = 10;
      const docPicker: picker.DocumentViewPicker = new picker.DocumentViewPicker();
      const result: string[] = await docPicker.select(options);
      // 官方语义: 返回 file://docs/ 临时授权 URI 数组 (退出后台即失效), 须经 PCUri.copyPickerUriToCache
      // 落沙箱后 TDLib 才可读 (PCUri.ets:36-41); 取消/异常区分由下方 catch 的 13900010 判定覆盖 (F18)
      if (result && result.length > 0) {
        // B6: 附件确认框 — 不再直接发送, 汇总待确认列表交给 SendFilesBox (确认后由 Composer 发送)
        // R49 F50: 按扩展名判定 kind — 音频扩展名 → audio (确认后走 sendMediaPath audio 分支 =
        // inputMessageAudio 音乐气泡, R35 FIX-A4), 其余维持 file (inputMessageDocument);
        // 与 F18 (拖放 FileDropHelper/分享 ShareSender) 同型判定, 扩展名集对齐
        // SendFilesBox.iconFor 与 Composer.inferRetryKind (含 .aac); 原恒 'file' → 选 mp3 必发文档
        const files: PendingSendFile[] = [];
        for (let i = 0; i < result.length; i++) {
          const uri: string = result[i];
          const lower: string = uri.toLowerCase();
          const kind: string = lower.endsWith('.mp3') || lower.endsWith('.ogg') || lower.endsWith('.opus')
            || lower.endsWith('.m4a') || lower.endsWith('.flac') || lower.endsWith('.wav')
            || lower.endsWith('.aac') ? 'audio' : 'file';
          files.push(buildPendingFile(uri, kind));
        }
        this.cb.onFilesPicked(files);
      }
    } catch (e) {
      // F18: 区分用户取消 (picker 抛 code=13900010, 静默) 与真实异常 (提示失败, 防"附件点击无效"假象)
      const bizErr = e as BusinessError;
      if (bizErr.code !== 13900010) {
        this.cb.showToast(rs('attach_pick_failed', '选择文件失败'));
      }
    }
  }

  /** 拍照/录像发送 (CameraPicker → 拍摄 → 附件确认框确认后发送; 补录像) */
  async pickCamera(): Promise<void> {
    this.cb.closeAttachMenu();
    if (this.cb.slowModeBlocked()) return;
    // 写权限受限时拦截 (与 doSend 同文案, 防被禁言用户经拍照/录像路径绕过)
    if (this.cb.isWriteRestricted()) {
      this.cb.showToast(rs('no_send_permission', '您暂无发送权限'));
      return;
    }
    try {
      const profile: cameraPicker.PickerProfile = {
        cameraPosition: camera.CameraPosition.CAMERA_POSITION_BACK,
      };
      // 同时支持拍照与录像 (PHOTO + VIDEO), 按 uri 扩展名判断类型
      // 官方语义: cameraPicker.pick 免相机权限 (系统相机应用代拍), 结果经 PickerResult 返回 —
      // resultCode 成功=0/失败=-1 (js-apis-cameraPicker.md:110); 取消时 resultUri 为空串 (非抛异常,
      // 与 PhotoViewPicker 取消抛 13900010 不同) → 下方判空即静默; URI 同样须经 PCUri 落沙箱 (PCUri.ets:36-41)
      const result: cameraPicker.PickerResult = await cameraPicker.pick(
        this.cb.getHostContext(), [cameraPicker.PickerMediaType.PHOTO, cameraPicker.PickerMediaType.VIDEO], profile);
      if (result && result.resultUri && result.resultUri.length > 0) {
        const uri: string = result.resultUri;
        const lower = uri.toLowerCase();
        const isVideo = lower.includes('video') || lower.endsWith('.mp4') || lower.endsWith('.mov');
        // B6: 附件确认框 — 拍摄/录像不再直接发送, 进确认框 (确认后由 Composer 发送)
        this.cb.onFilesPicked([buildPendingFile(uri, isVideo ? 'video' : 'photo')]);
      }
    } catch (e) {
      this.cb.showToast(rs('attach_capture_failed', '拍摄失败或已取消'));
    }
  }

  /** 分享联系人 (从已存联系人选 → sendContact) */
  async pickContact(): Promise<void> {
    this.cb.closeAttachMenu();
    if (this.cb.slowModeBlocked()) return;
    // 写权限受限时拦截 (与 doSend 同文案, 防被禁言用户经联系人分享路径绕过)
    if (this.cb.isWriteRestricted()) {
      this.cb.showToast(rs('no_send_permission', '您暂无发送权限'));
      return;
    }
    try {
      const res = await TDLibService.getInstance().getContacts();
      const userIds = res['user_ids'] as number[] | undefined;
      if (!userIds || userIds.length === 0) {
        this.cb.showToast(rs('attach_contacts_empty', '通讯录为空'));
        return;
      }
      const names: string[] = [];
      const phones: string[] = [];
      // 原 200 次串行 getUser → 并发 5 批量 (对齐 InfoPanel fetchMembersPage BATCH 模式)
      const BATCH = 5;
      for (let i = 0; i < userIds.length; i += BATCH) {
        const batch = userIds.slice(i, i + BATCH);
        const results = await Promise.all(batch.map(async (uid: number): Promise<[string, string] | undefined> => {
          try {
            const u = await ChatFacade.get().getUser(uid);
            return [String((u['first_name'] ?? '') + ' ' + (u['last_name'] ?? '')).trim(),
              String(u['phone_number'] ?? '')];
          } catch (e) {
            return undefined;
          }
        }));
        for (const r of results) {
          if (r) {
            names.push(r[0]);
            phones.push(r[1]);
          }
        }
      }
      if (names.length === 0) {
        this.cb.showToast(rs('attach_contacts_empty', '通讯录为空'));
        return;
      }
      // 构造选单 (showActionMenu buttons 为 6 元组, 最多 5 个联系人 + 取消)
      const buttons: promptAction.Button[] = [];
      const shown: number[] = [];
      for (let i = 0; i < names.length && shown.length < 5; i++) {
        const n = names[i];
        if (n.length === 0) continue;
        shown.push(i);
        buttons.push({ text: n, color: $r('app.color.pc_accent') });
      }
      buttons.push({ text: rs('cancel', '取消'), color: $r('app.color.pc_text_secondary') });
      // 动态数组 → 固定 6 元组 (Button[] 不兼容元组参数)
      const menuBtns: [promptAction.Button, promptAction.Button?, promptAction.Button?, promptAction.Button?, promptAction.Button?, promptAction.Button?] = [
        buttons[0],
        buttons.length > 1 ? buttons[1] : undefined,
        buttons.length > 2 ? buttons[2] : undefined,
        buttons.length > 3 ? buttons[3] : undefined,
        buttons.length > 4 ? buttons[4] : undefined,
        buttons.length > 5 ? buttons[5] : undefined
      ];
      this.cb.showActionMenu({
        title: rs('attach_pick_contact', '选择要分享的联系人'),
        buttons: menuBtns,
      }).then(async (r: promptAction.ShowDialogSuccessResponse) => {
        if (r.index >= 0 && r.index < shown.length) {
          const dlg = Dialogs.getInstance().getSelected();
          if (!dlg) return;
          const idx = shown[r.index];
          const parts = names[idx].split(' ');
          const first = parts[0];
          const last = parts.length > 1 ? parts.slice(1).join(' ') : '';
          try {
            // W3 (B10 观察收口): pickContact 回复态透传 — 快照 composeState (History 公开访问器
            // getComposeState, ComposerAttach 无状态不持镜像; 同 R11 sendAsFile 范式), 仅回复态
            // (mode===1) 取 targetId 透传 reply_to, 编辑态 (mode===2) 不得把被编辑消息 id 当 reply_to
            // 误挂; 随即 cancelCompose 消费回复条 — 防发送后回复条残留、下一条消息误挂旧 reply_to
            // (与 #56 各发送路径同语义)。TDLibService.sendContact 第 5 参 replyToMessageId>0 时附
            // inputMessageReplyToMessage (内部不消费 composeState, 须本处显式 cancel)
            const cs = History.getInstance().getComposeState();
            const replyToMsgId: number = cs.mode === 1 ? cs.targetId : 0;
            if (replyToMsgId > 0) {
              History.getInstance().cancelCompose();
            }
            await TDLibService.getInstance().sendContact(dlg.id, phones[idx], first, last, replyToMsgId);
            this.cb.showToast(rs('attach_contact_sent', '已发送联系人'));
          } catch (e) {
            // 发送失败提示 (补 catch 防静默失败)
            this.cb.showToast(rs('attach_contact_send_failed', '发送联系人失败'));
          }
        }
      }).catch(() => {
        // 选单异常/取消: 静默 (发送失败已在 then 内提示)
      });
    } catch (e) {
      this.cb.showToast(rs('attach_contacts_load_failed', '联系人加载失败'));
    }
  }

  /** 从输入的经纬度发送位置 (PC_24: 发送前先弹坐标确认 — 纬度/经度预览 + 发送/取消, 防误触直接发送) */
  async sendLocationInput(lat: string, lng: string): Promise<void> {
    const latNum = parseFloat(lat);
    const lngNum = parseFloat(lng);
    if (isNaN(latNum) || isNaN(lngNum) || latNum < -90 || latNum > 90 || lngNum < -180 || lngNum > 180) {
      this.cb.showToast(rs('location_invalid_coords', '请输入有效的经纬度 (纬度 -90~90, 经度 -180~180)'));
      return;
    }
    if (this.cb.slowModeBlocked()) return;
    // 写权限受限时拦截 (与 doSend 同文案, 防被禁言用户经位置发送路径绕过)
    if (this.cb.isWriteRestricted()) {
      this.cb.showToast(rs('no_send_permission', '您暂无发送权限'));
      return;
    }
    // PC_24: 坐标确认 — 纬度/经度预览 + 发送/取消 (复用 pickContact 的 ActionMenu 选单模式, 按钮 6 元组;
    // 确认弹窗内点『取消』/关闭均不发送)
    const menuBtns: [promptAction.Button, promptAction.Button?, promptAction.Button?, promptAction.Button?, promptAction.Button?, promptAction.Button?] = [
      { text: rs('send', '发送'), color: $r('app.color.pc_accent') },
      { text: rs('cancel', '取消'), color: $r('app.color.pc_text_secondary') },
    ];
    this.cb.showActionMenu({
      title: rs('location_send_lat_prefix', '发送位置: 纬度') + ' ' + String(latNum) + ', ' + rs('location_lng_suffix', '经度') + ' ' + String(lngNum),
      buttons: menuBtns,
    }).then(async (r: promptAction.ShowDialogSuccessResponse) => {
      // 仅『发送』按钮 (index=0) 才真正发送; 取消按钮 index=1 / 关闭弹窗 index=-1 均静默返回
      if (r.index !== 0) return;
      const dlg = Dialogs.getInstance().getSelected();
      if (!dlg) return;
      try {
        // W3 (B10 观察收口): sendLocationInput 回复态透传 — 同 R11 sendAsFile 范式 (快照 composeState,
        // mode===1 取 targetId, mode===2 编辑态不携带; 随即 cancelCompose 消费回复条防残留)。
        // TDLibService.sendLocation 第 5 参 replyToMessageId>0 时附 inputMessageReplyToMessage;
        // 第 4 参 horizontalAccuracy=0 (手输坐标保持 0, 与旧链路载荷一致; FIX-35a 仅 GPS 定位如实上报)
        const cs = History.getInstance().getComposeState();
        const replyToMsgId: number = cs.mode === 1 ? cs.targetId : 0;
        if (replyToMsgId > 0) {
          History.getInstance().cancelCompose();
        }
        await TDLibService.getInstance().sendLocation(dlg.id, latNum, lngNum, 0, replyToMsgId);
        this.cb.onLocationSent();
        this.cb.showToast(rs('location_sent', '已发送位置'));
      } catch (e) {
        this.cb.showToast(rs('send_failed', '发送失败'));
      }
    }).catch(() => {
      // 确认弹窗异常/关闭: 静默 (不发送)
    });
  }
}

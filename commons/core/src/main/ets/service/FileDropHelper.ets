import { UIContext } from '@kit.ArkUI';
import { common } from '@kit.AbilityKit';
import { unifiedDataChannel } from '@kit.ArkData';
import { Logger } from '../system/Logger';
import { TDLibService } from '../network/TDLibService';
import { rs } from './ResText';
import { copyToSandbox, kindFromFileName } from '../util/FileShareUtil';
import { History } from '../data/History';
import { Dialogs } from '../data/Dialogs';
// R54 F11: 消息拖拽载荷解析 (消息区拖放 → 转发当前会话; 会话行拖放由 TGDialogRow 分诊)
import { MessageDragData, MessageDragPayload } from '../pc/common/MessageDragData';

const L: Logger = Logger.module('FileDropHelper');

/**
 * 文件拖放发送助手 (R54 F12: 由 features/mainwindow 移入 core, 消息区/会话行两类拖放
 * 目标共用 — mainwindow 原副本已删, 导出经 core Index.ets, mainwindow 侧改引 @tgoh/core)。
 * onDrop 通过 UDMF UnifiedData.getRecords() 提取记录: FileRecord.uri 复制到应用沙箱后
 * sendMedia 发送到目标会话 (与系统分享接收 SharePickPanel.copyAndSendFile 同链路;
 * R53 Y09: 沙箱复制 + 扩展名 kind 判定收敛至 @tgoh/core util/FileShareUtil 单点共用);
 * 纯文本/链接记录 (PlainText/Hyperlink) 直接以文本消息发送 (R53 P3 类型白名单补全)。
 * R54 F12 扩展 (拖拽 B):
 * - onDropFile(event, targetChatId?): targetChatId 缺省 0 = 当前打开会话 (MainWindow
 *   消息区拖放原语义); 传参 = 会话行拖放 — 文件落到会话行直接发到该会话, 无需先打开;
 * - 会话行→文件夹拖拽的内部载荷 (CHAT_DRAG_TAG + chatId, PlainText 记录) 在文本白名单
 *   中过滤 — 行拖放/消息区拖放不得把内部标记当文本消息误发 (会话行拖拽语义见 TGDialogRow)。
 * 拖放无需选中会话 (消息区仅当前打开会话可接收; 会话行目标由调用方显式传入);
 * toast 经构造注入的 UIContext 弹出。
 */
export class FileDropHelper {
  /** 会话行拖拽载荷前缀 (TGDialogRow.onDragStart 发布, 文件夹 chips onDrop 消费; R54 F12)。
   *  载荷 = 该前缀 + chat_id 字符串, 存于 UDMF PlainText 记录 — 同窗拖拽 getData 同步可读,
   *  不落系统剪贴板 (仅拖拽会话期存在), 无跨应用泄露面。 */
  static readonly CHAT_DRAG_TAG: string = 'tgoh:chat:';

  private ui: UIContext;

  constructor(ui: UIContext) {
    this.ui = ui;
  }

  /** 从拖拽事件解析内部会话行载荷 (R54 F12): 命中 CHAT_DRAG_TAG 前缀的 PlainText 记录 →
   *  返回 chat_id; 非会话拖拽 (文件/外部文本/无数据) → 0。
   *  陷阱: getData 在跨应用拖拽/延迟数据场景可能抛 190001/190002 (Data not found / Data error,
   *  ts-universal-events-drag-drop.md getData 错误码表) → try/catch 防御返回 0;
   *  同窗内部会话拖拽 (本方法的主要场景) 数据同步可读, 判定可靠。 */
  static chatIdFromDrag(event: DragEvent): number {
    try {
      const data: unifiedDataChannel.UnifiedData = event.getData();
      if (data === null || data === undefined) return 0;
      const records: unifiedDataChannel.UnifiedRecord[] = data.getRecords();
      for (const rec of records) {
        if (rec.getType() === 'general.plain-text') {
          const text: string = (rec as unifiedDataChannel.PlainText).textContent;
          if (text.startsWith(FileDropHelper.CHAT_DRAG_TAG)) {
            const id: number = Number(text.substring(FileDropHelper.CHAT_DRAG_TAG.length));
            return Number.isFinite(id) ? id : 0;
          }
        }
      }
    } catch (e) {
      L.warn('chatIdFromDrag 解析失败: %{public}s', JSON.stringify(e));
    }
    return 0;
  }

  /** 拖放事件解析入口。targetChatId=0 时发往当前打开会话 (消息区拖放原语义);
   *  >0 时发往该会话 (会话行拖放, R54 F12 — 无需先打开/选中);
   *  内部会话行拖拽载荷 (CHAT_DRAG_TAG) 静默跳过, 不 toast (拖放高亮熄灭由调用方负责) */
  onDropFile(event: DragEvent, targetChatId: number = 0): void {
    let cid: number = targetChatId;
    if (cid === 0) {
      const d = Dialogs.getInstance().getSelected();
      cid = d ? d.id : 0;
    }
    // R-5 回归修复: 判空用 === 0 (chat_id 可为负 — 群组/频道, 原 <= 0 把群聊拖放全部短路误报)
    if (cid === 0) {
      this.ui.getPromptAction().showToast({ message: rs('drop_open_chat_first', '请先打开一个会话') });
      return;
    }
    try {
      const data: unifiedDataChannel.UnifiedData = event.getData() as unifiedDataChannel.UnifiedData;
      if (!data) return;
      // R54 F11: 消息拖拽载荷优先 (ApplicationDefinedRecord) → 转发到当前打开会话
      // (ui-design-spec 19.1「拖拽(消息)→转发到其他会话」消息区目标; 会话行目标由
      // TGDialogRow.onDrop 分诊上抛, 本方法只管消息区)。失败 toast 由 forwardDroppedMessage。
      const msgPayload: MessageDragPayload | null = MessageDragData.parse(data);
      if (msgPayload !== null) {
        this.forwardDroppedMessage(cid, msgPayload);
        return;
      }
      const records: unifiedDataChannel.UnifiedRecord[] = data.getRecords();
      let sentAny: boolean = false;
      for (const rec of records) {
        const type = rec.getType();
        if (type === 'general.plain-text') {
          // R53 P3 (41-harmony-capability): 类型白名单补全 — 纯文本拖放发为文本消息。
          // UDMF 官方语义: 文本记录为 PlainText (getType()='general.plain-text'), 内容在
          // 子类 textContent 字段 (API10+, 已核对 SDK 26 d.ts); 与媒体记录同理须转子类读
          const text: string = (rec as unifiedDataChannel.PlainText).textContent;
          // R54 F12: 会话行拖拽内部载荷 (CHAT_DRAG_TAG) 过滤 — 不得当文本消息误发
          if (text.startsWith(FileDropHelper.CHAT_DRAG_TAG)) continue;
          if (text.trim().length > 0) {
            this.sendDroppedText(cid, text);
            sentAny = true;
          }
        } else if (type === 'general.hyperlink') {
          // R53 P3: 链接拖放发为文本 (URL 由 TDLib 服务端自动生成链接预览 — sendMessage
          // 不传 link_preview_options 时默认按文本首链提取); Hyperlink.url (API10+)
          const url: string = (rec as unifiedDataChannel.Hyperlink).url;
          if (url.trim().length > 0) {
            this.sendDroppedText(cid, url);
            sentAny = true;
          }
        } else if (type === 'general.file-uri' || type === 'general.image' || type === 'general.video') {
          // R-5 回归修复: UDMF 的 Image/Video 记录数据在 imageUri/videoUri 子类字段,
          // 基类 File.uri 不携带 (官方文档明确需转子类读子类字段) — 按类型分支读取,
          // 原统一 cast 成 File 读 .uri 对 image/video 记录恒空 → 误报「暂不支持拖放该类型」
          let uri: string = '';
          if (type === 'general.image') {
            uri = (rec as unifiedDataChannel.Image).imageUri;
          } else if (type === 'general.video') {
            uri = (rec as unifiedDataChannel.Video).videoUri;
          } else {
            uri = (rec as unifiedDataChannel.File).uri;
          }
          if (uri.length > 0) {
            // 异步发送 (不阻塞拖拽事件返回); type 传入供视频/图片 kind 判定 (F09)。
            // 多文件一次拖入逐条发送 (原提前 return 只发第一个文件, 其余静默丢弃)
            // R52 P3: 顺带传入 UnifiedData — content URI 无扩展名时按 UDMF 类型集兜底判定 kind
            this.sendDroppedFile(cid, uri, type, data);
            sentAny = true;
          }
        }
      }
      if (!sentAny) {
        this.ui.getPromptAction().showToast({ message: rs('drop_type_unsupported', '暂不支持拖放该类型') });
      }
    } catch (e) {
      L.warn('onDropFile 解析失败: %{public}s', JSON.stringify(e));
      this.ui.getPromptAction().showToast({ message: rs('drop_failed', '拖放失败') });
    }
  }

  /** 拖入文件复制到沙箱并发送 (跨应用文件需复制后才能访问); type=UDMF 记录类型, 视频/图片 kind 判定用;
   *  data=拖放整体 UnifiedData — 扩展名缺失 (content URI) 时按 UDMF 类型集兜底判定 kind (R52 P3);
   *  R53 Y09: 沙箱复制 + 扩展名 kind 判定收敛至 FileShareUtil (与 ShareSender 共用单点) */
  private async sendDroppedFile(chatId: number, uri: string, type: string,
    data: unifiedDataChannel.UnifiedData): Promise<void> {
    try {
      const ctx = this.ui.getHostContext() as common.UIAbilityContext;
      const copied = await copyToSandbox(uri, ctx);
      if (copied === null) {
        this.ui.getPromptAction().showToast({ message: rs('drop_send_failed', '文件发送失败') });
        return;
      }
      const lower = copied.fileName.toLowerCase();
      // F09: kind 判定 — UDMF 记录类型优先 (general.video→video, general.image→photo),
      // 无类型/文件记录按扩展名兜底 (原实现仅图片→photo, 视频拖放被一律误判为 document;
      // sendMedia 已有 video 分支 (TDLibService.ets:1369), 只是拖放链路从未传过 'video')
      // R49 F18: .gif → animation (photo 白名单剔除, 原 inputMessagePhoto 发静态图动画丢失),
      // 音频扩展名 → audio (顺带覆盖 F50 音乐入口的一半); network sendMedia 无此两分支且
      // 音频/动图语义须走 History.sendMediaPath 载荷链 (inputMessageAudio/Animation,
      // R35 FIX-A4 / R49 F18) → 下方分支复用; R54 F12: sendMediaPath 新增 chatId 尾参,
      // 会话行拖放 (targetChatId!==0, 群/频道恒负) 不再误发当前选中会话;
      // 扩展名链本体已收敛至 FileShareUtil.kindFromFileName 单点 (R53 Y09)
      let kind: string;
      if (type === 'general.video') {
        kind = 'video';
      } else if (type === 'general.image') {
        // R52 P3: imageUri 为 content URI 时尾段无扩展名 → 按 UDMF 类型集补判 GIF (保动画语义)
        kind = (lower.endsWith('.gif') || this.kindFromUdmfTypes(data) === 'animation') ? 'animation' : 'photo';
      } else {
        kind = kindFromFileName(copied.fileName).kind;
        if (kind === 'document') {
          // R52 P3: 兜底 — content URI (如 content://media/...) 尾段无扩展名时扩展名链必落
          // document (原实现把照片/视频误发为无名文档); 按 UDMF 类型集兜底判定 kind
          kind = this.kindFromUdmfTypes(data);
        }
      }
      if (kind === 'animation' || kind === 'audio') {
        // R49 F18: 复用 History.sendMediaPath 既有链 (audio 分支 R35 FIX-A4, animation 分支
        // R49 F18 新增; 选中会话语义由 R54 F12 尾参 chatId 覆盖 — 会话行拖放目标);
        // 失败静默返回 false (不抛异常) → 显式提示并停止 (成功 toast 由下方统一出口)
        const ok = await History.getInstance().sendMediaPath(copied.path, kind, '', 0, {}, false, chatId);
        if (!ok) {
          this.ui.getPromptAction().showToast({ message: rs('drop_send_failed', '文件发送失败') });
          return;
        }
      } else {
        await TDLibService.getInstance().sendMedia(chatId, copied.path, copied.fileName, '', kind, '');
      }
      this.ui.getPromptAction().showToast({ message: rs('drop_sent', '已发送 ' + copied.fileName, copied.fileName) });
    } catch (e) {
      L.warn('sendDroppedFile 失败: %{public}s', JSON.stringify(e));
      this.ui.getPromptAction().showToast({ message: rs('drop_send_failed', '文件发送失败') });
    }
  }

  /** R54 F11: 消息拖拽 → 转发到目标会话 (消息区拖放目标 = 当前打开会话)。
   *  History.forwardMessages 同链路 (ForwardPanel 同款); 成功 toast 用 forward_done
   *  (与转发面板文案一致), 失败 forward_failed; 异步不阻塞拖放事件返回 */
  private async forwardDroppedMessage(toChatId: number, payload: MessageDragPayload): Promise<void> {
    try {
      const ok = await History.getInstance().forwardMessages(payload.chatId, [payload.messageId], toChatId, false, false);
      if (ok) {
        this.ui.getPromptAction().showToast({ message: rs('forward_done', '已转发到 1 个会话', 1) });
      } else {
        this.ui.getPromptAction().showToast({ message: rs('forward_failed', '转发失败') });
      }
    } catch (e) {
      L.warn('forwardDroppedMessage 失败: %{public}s', JSON.stringify(e));
      this.ui.getPromptAction().showToast({ message: rs('forward_failed', '转发失败') });
    }
  }

  /** R53 P3 (41-harmony-capability): 拖入纯文本/链接 → 文本消息发送 (类型白名单补全)。
   *  走 TDLibService.sendMessage 直发 (与 media 路径同链路, 消息经 updateNewMessage 回显;
   *  不经 History.sendTextEx — 后者读 composeState, 拖放场景会误入编辑/回复态);
   *  与 sendDroppedFile 同为异步不阻塞拖拽事件返回; 失败提示用通用 drop_failed
   *  (drop_send_failed 为文件专用措辞, 对文本不适用) */
  private async sendDroppedText(chatId: number, text: string): Promise<void> {
    try {
      await TDLibService.getInstance().sendMessage(chatId, text);
      const snippet: string = text.length > 20 ? text.slice(0, 20) + '…' : text;
      this.ui.getPromptAction().showToast({ message: rs('drop_sent', '已发送 ' + snippet, snippet) });
    } catch (e) {
      L.warn('sendDroppedText 失败: %{public}s', JSON.stringify(e));
      this.ui.getPromptAction().showToast({ message: rs('drop_failed', '拖放失败') });
    }
  }

  /** R52 P3: 扩展名缺失时按 UDMF 类型集兜底判定 kind — 官方语义: hasType 支持 UTD 类型层级
   *  (数据含 general.jpeg 时 hasType('general.image') 亦为 true), 故 GIF 判定必须优先于 image;
   *  已核对 SDK 20/23/26 d.ts: File 记录无 mimeType 字段, UDMF 类型信息仅在 UnifiedData 层;
   *  陷阱: hasType 为数据级 (非单记录级), 多文件混合类型拖放且均无扩展名时可能统一按首个命中类型发送 */
  private kindFromUdmfTypes(data: unifiedDataChannel.UnifiedData): string {
    try {
      if (data.hasType('general.gif')) {
        return 'animation';
      }
      if (data.hasType('general.image')) {
        return 'photo';
      }
      if (data.hasType('general.video')) {
        return 'video';
      }
      if (data.hasType('general.audio')) {
        return 'audio';
      }
    } catch (e) {
      L.warn('kindFromUdmfTypes 查询失败: %{public}s', JSON.stringify(e));
    }
    return 'document';
  }
}

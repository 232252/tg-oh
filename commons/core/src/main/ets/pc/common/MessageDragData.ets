import { unifiedDataChannel } from '@kit.ArkData';
import { util } from '@kit.ArkTS';

/**
 * F11 (R54): 消息拖拽转发载荷 (ui-design-spec 19.1/19.3「消息 → 会话行」转发)。
 *
 * 数据通道: UDMF ApplicationDefinedRecord — 官方语义 (@ohos.data.unifiedDataChannel):
 * 应用自定义记录类型须以 'ApplicationDefined.' 前缀命名, 载荷存 rawData (Uint8Array)。
 * 本类为 onDragStart (MessageRow) / onDrop (DialogsScreen 会话行) 两侧的单一契约点:
 * 载荷 = JSON { chatId, messageId } (UTF-8 字节), 消息 id 语义为 TDLib int53
 * (Number 精确表示, JSON 序列化无精度损失)。
 *
 * 陷阱: ① DragEvent.setData/getData 仅接受 UnifiedData (SDK 26 common.d.ts 核实,
 * 无 Record<string,string> 重载 — 早期文档示例的 setData({plainText}) 已不可用);
 * ② getData 无数据时抛 BusinessError 190001, 调用侧须 try/catch;
 * ③ ApplicationDefinedRecord 类型经 getType() 读取, 与文件/文本/会话行拖拽
 * (tgoh:chat: 前缀 PlainText, F12) 三类载荷互不误判 — 接收侧分诊顺序:
 * MessageDragData.parse (消息) → chatIdFromDrag (会话行拖拽) → 系统文件/文本白名单。
 * 接收点: 会话行 (TGDialogRow.onDrop 上抛 onMessageDrop) + 消息区
 * (FileDropHelper.onDropFile 转发当前会话); 其余无 onDrop 区域静默不响应。
 */
export const TG_MESSAGE_DRAG_TYPE: string = 'ApplicationDefined.TGMessage';

/** 消息拖拽载荷 (源会话 id + 消息 id; 转发目标由接收侧会话行决定) */
export interface MessageDragPayload {
  chatId: number;
  messageId: number;
}

export class MessageDragData {
  /** 构造拖拽数据 (MessageRow.onDragStart 侧; 类型/载荷均须在 setData 前就绪) */
  static build(chatId: number, messageId: number): unifiedDataChannel.UnifiedData {
    // util.TextEncoder.encodeInto (官方语义): 字符串 → UTF-8 字节 (项目既有范式, AppConfig:401 同款)
    const rec = new unifiedDataChannel.ApplicationDefinedRecord();
    rec.applicationDefinedType = TG_MESSAGE_DRAG_TYPE;
    rec.rawData = new util.TextEncoder().encodeInto(
      JSON.stringify({ 'chatId': chatId, 'messageId': messageId }));
    return new unifiedDataChannel.UnifiedData(rec);
  }

  /** 解析拖拽数据 (DialogsScreen 会话行 onDrop 侧; 非消息拖拽/载荷非法 → null, 调用方静默忽略)。
   *  入参由调用方 getData 提取 (getData 无数据抛 190001, 调用侧已 try/catch 兜底)。 */
  static parse(data: unifiedDataChannel.UnifiedData | undefined | null): MessageDragPayload | null {
    if (data === undefined || data === null) return null;
    try {
      const records: unifiedDataChannel.UnifiedRecord[] = data.getRecords();
      for (const rec of records) {
        // ApplicationDefinedRecord.getType() 返回 applicationDefinedType (与 setData 时一致)
        if (rec.getType() !== TG_MESSAGE_DRAG_TYPE) continue;
        const adr = rec as unifiedDataChannel.ApplicationDefinedRecord;
        const json: string = new util.TextDecoder().decodeToString(adr.rawData);
        const obj = JSON.parse(json) as Record<string, Object>;
        const chatId: number = Number(obj['chatId'] ?? 0);
        const messageId: number = Number(obj['messageId'] ?? 0);
        if (chatId !== 0 && messageId !== 0) {
          return { chatId: chatId, messageId: messageId };
        }
        return null;
      }
    } catch (e) {
      // 记录类型不符/解码失败: 非消息拖拽, 忽略
      return null;
    }
    return null;
  }
}

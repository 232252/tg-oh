// TDLib 消息内容映射: Document 域 (自 R16 拆分 P4-2: 原 Media.ets fillContent messageDocument 分支整体下沉)
// 共享 TDLib JSON 访问器/文件工具自 content/TdAccess.ets 引入 (行为与原文件逐字节一致);
// tdEntitiesToTGEntities 自 mapper/RichText.ets 引入。
import { TGMessage, MessageType } from '../../../model/Models';
import { str, num, bool, obj, arr, fileToLocalPath } from './TdAccess';
import { tdEntitiesToTGEntities } from '../RichText';

/** messageDocument → TGMessage 媒体字段填充 (自 R16 拆分: 原 Media.ets fillContent messageDocument 分支, 逐字迁移) */
export function fillDocument(msg: TGMessage, content: Record<string, Object>): void {
  msg.mediaType = MessageType.Document;
  msg.isMedia = true;
  const doc = obj(content['document']);
  const caption = obj(content['caption']);
  msg.mediaCaption = caption ? str(caption['text']) : '';
  // caption.entities 富文本实体 (tl:117 formattedText) → 媒体消息独立实体数组
  const capEnts = caption ? arr(caption['entities']) : [];
  if (capEnts.length > 0) {
    msg.mediaEntities = tdEntitiesToTGEntities(capEnts);
  }
  if (doc) {
    msg.mediaFileName = str(doc['file_name']);
    msg.mediaMimeType = str(doc['mime_type']);
    const df = obj(doc['document']);
    if (df) {
      msg.mediaUrl = fileToLocalPath(df);
      msg.mediaSize = num(df['expected_size']);
      const dfid = num(df['id']);
      if (dfid > 0) {
        msg.mediaFileRef = {
          photoId: 0n, documentId: 0n, accessHash: 0n, fileReference: new Uint8Array(0),
          dcId: 0, size: msg.mediaSize, mimeType: str(doc['mime_type']),
          thumbSize: '', fileName: str(doc['file_name']),
          width: 0, height: 0, tdFileId: dfid,
        };
      }
    }
    const thumb = obj(doc['thumbnail']);
    if (thumb) {
      msg.mediaWidth = num(thumb['width']);
      msg.mediaHeight = num(thumb['height']);
    }
  }
}

// TDLib 消息内容映射: Photo 域 (自 R16 拆分 P4-2: 原 Media.ets fillContent messagePhoto 分支整体下沉)
// 共享 TDLib JSON 访问器/文件工具自 content/TdAccess.ets 引入 (避免各 content 文件自包含副本与
// 回引 Media.ets 成环, 行为与原文件逐字节一致); tdEntitiesToTGEntities 自 mapper/RichText.ets 引入。
import { TGMessage, MessageType } from '../../../model/Models';
import { str, num, bool, obj, arr, fileToLocalPath, sizeFromSizes, thumbSizeFromSizes } from './TdAccess';
import { tdEntitiesToTGEntities } from '../RichText';

/** messagePhoto → TGMessage 媒体字段填充 (自 R16 拆分: 原 Media.ets fillContent messagePhoto 分支, 逐字迁移) */
export function fillPhoto(msg: TGMessage, content: Record<string, Object>): void {
  msg.mediaType = MessageType.Photo;
  msg.isMedia = true;
  // 敏感媒体遮罩标记 (tl:5152 messagePhoto.has_spoiler) (M7)
  msg.mediaSpoiler = bool(content['has_spoiler']);
  const photo = obj(content['photo']);
  const caption = obj(content['caption']);
  msg.mediaCaption = caption ? str(caption['text']) : '';
  // caption.entities 富文本实体 (tl:117 formattedText) → 媒体消息独立实体数组
  const capEnts = caption ? arr(caption['entities']) : [];
  if (capEnts.length > 0) {
    msg.mediaEntities = tdEntitiesToTGEntities(capEnts);
  }
  if (photo) {
    const sizes = sizeFromSizes(arr(photo['sizes']));
    msg.mediaWidth = sizes.width;
    msg.mediaHeight = sizes.height;
    msg.mediaSize = sizes.size;
    // F08-a: 列表 mediaUrl 固定为缩略图路径 (小图省流量), 查看器打开时才换原图
    // (查看器经 mediaFileRef.tdFileId → MediaStore.getLocalPath 自动升级, 或下载后换图)
    const thumb = thumbSizeFromSizes(arr(photo['sizes']));
    msg.mediaUrl = thumb.path;
    msg.thumbFileId = thumb.fileId;
    // minithumbnail 即时占位 (base64 内嵌, 缩略图下载完成前不白块, tl:343)
    const mini = obj(photo['minithumbnail']);
    if (mini && str(mini['data']).length > 0) {
      msg.miniThumbUri = 'data:image/jpeg;base64,' + str(mini['data']);
    }
    if (sizes.fileId > 0) {
      msg.mediaFileRef = {
        photoId: 0n, documentId: 0n, accessHash: 0n, fileReference: new Uint8Array(0),
        dcId: 0, size: sizes.size, mimeType: 'image/jpeg', thumbSize: '', fileName: '',
        width: sizes.width, height: sizes.height, tdFileId: sizes.fileId,
      };
    }
  }
}

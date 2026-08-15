// TDLib 消息内容映射: Video 域 (自 R16 拆分 P4-2: 原 Media.ets fillContent messageVideo/messageVideoNote/
// messageAnimation 分支整体下沉; messageAnimatedEmoji 分支并入 content/Other.ets fillOtherContent)
// 共享 TDLib JSON 访问器/文件工具自 content/TdAccess.ets 引入 (行为与原文件逐字节一致);
// tdEntitiesToTGEntities 自 mapper/RichText.ets 引入。
import { TGMessage, MessageType } from '../../../model/Models';
import { str, num, bool, obj, arr, fileToLocalPath, fileIdOf, speechResultOf } from './TdAccess';
import { tdEntitiesToTGEntities } from '../RichText';

/** messageVideo → TGMessage 媒体字段填充 (自 R16 拆分: 原 Media.ets fillContent messageVideo 分支, 逐字迁移) */
export function fillVideo(msg: TGMessage, content: Record<string, Object>): void {
  msg.mediaType = MessageType.Video;
  msg.isMedia = true;
  // 敏感媒体遮罩标记 (tl:5167 messageVideo.has_spoiler) (M7)
  msg.mediaSpoiler = bool(content['has_spoiler']);
  const video = obj(content['video']);
  const caption = obj(content['caption']);
  msg.mediaCaption = caption ? str(caption['text']) : '';
  // caption.entities 富文本实体 (tl:117 formattedText) → 媒体消息独立实体数组
  const capEnts = caption ? arr(caption['entities']) : [];
  if (capEnts.length > 0) {
    msg.mediaEntities = tdEntitiesToTGEntities(capEnts);
  }
  if (video) {
    msg.mediaWidth = num(video['width']);
    msg.mediaHeight = num(video['height']);
    msg.mediaDuration = num(video['duration']);
    msg.mediaFileName = str(video['file_name']);
    msg.mediaMimeType = str(video['mime_type']);
    // 视频缩略图 (thumbnail 的 file id, 列表封面用小图; F08-a: mediaUrl 同取缩略图路径,
    // 原视频由查看器/播放链路按 mediaFileRef.tdFileId 下载)
    const vthumb = obj(video['thumbnail']);
    if (vthumb) {
      const vthumbFile = obj(vthumb['file']);
      msg.thumbFileId = fileIdOf(vthumbFile);
      msg.mediaUrl = vthumbFile ? fileToLocalPath(vthumbFile) : '';
    }
    // minithumbnail 即时占位 (tl:343)
    const vmini = obj(video['minithumbnail']);
    if (vmini && str(vmini['data']).length > 0) {
      msg.miniThumbUri = 'data:image/jpeg;base64,' + str(vmini['data']);
    }
    const vf = obj(video['video']);
    const vfid = vf ? num(vf['id']) : 0;
    if (vfid > 0 && vf !== undefined) {
      msg.mediaFileRef = {
        photoId: 0n, documentId: 0n, accessHash: 0n, fileReference: new Uint8Array(0),
        dcId: 0, size: num(vf['expected_size']), mimeType: str(video['mime_type']),
        thumbSize: '', fileName: str(video['file_name']),
        width: num(video['width']), height: num(video['height']), tdFileId: vfid,
      };
    }
  }
}

/** messageVideoNote → TGMessage 媒体字段填充 (自 R16 拆分: 原 Media.ets fillContent messageVideoNote 分支, 逐字迁移) */
export function fillVideoNote(msg: TGMessage, content: Record<string, Object>): void {
  // 圆形视频消息: 走视频播放链路, stickerFormat='videonote' 供 UI 渲染圆形蒙版
  msg.mediaType = MessageType.Video;
  msg.stickerFormat = 'videonote';
  msg.isMedia = true;
  // 09-4: 已看标记 (tl:5117 messageVideoNote.is_viewed "至少一名接收者已查看"; 密聊中
  // 查看即触发自毁倒计时, 供密聊域联动; 非密聊恒 false)
  msg.videoNoteViewed = bool(content['is_viewed']);
  // 09-4: 保密标记 (tl:5117 messageVideoNote.is_secret "缩略图必须模糊且仅按住查看";
  // 密聊阅后即焚视频消息, UI 消费见 TGVideoBubble isSecret 按住查看)
  msg.videoNoteSecret = bool(content['is_secret']);
  const vn = obj(content['video_note']);
  if (vn) {
    msg.mediaDuration = num(vn['duration']);
    msg.mediaMimeType = 'video/mp4';
    const vthumb = obj(vn['thumbnail']);
    if (vthumb) {
      const vthumbFile = obj(vthumb['file']);
      msg.thumbFileId = fileIdOf(vthumbFile);
      // F08-a: 列表 mediaUrl 用圆形缩略图, 原视频由播放链路按 mediaFileRef.tdFileId 下载
      msg.mediaUrl = vthumbFile ? fileToLocalPath(vthumbFile) : '';
      // videoNote 无 width/height 字段 (tl:616), 圆形尺寸在 thumbnail 上 (tl:375)
      msg.mediaWidth = num(vthumb['width']);
      msg.mediaHeight = num(vthumb['height']);
    }
    const vf = obj(vn['video']);
    const vfid = vf ? num(vf['id']) : 0;
    if (vfid > 0 && vf !== undefined) {
      msg.mediaFileRef = {
        photoId: 0n, documentId: 0n, accessHash: 0n, fileReference: new Uint8Array(0),
        dcId: 0, size: num(vf['expected_size']), mimeType: 'video/mp4',
        thumbSize: '', fileName: '',
        width: msg.mediaWidth, height: msg.mediaHeight, tdFileId: vfid,
      };
    }
    // 09-3: 视频消息转录结果 (tl:616 videoNote.speech_recognition_result "may be null";
    // recognizeSpeech 触发后经 updateMessageContent 回填, 与语音共用 speechResultOf,
    // TDLib can_recognize_message_speech 对 VideoNote/VoiceNote 通用, 见 MessagesManager.cpp)
    const sr = obj(vn['speech_recognition_result']);
    if (sr) {
      const r = speechResultOf(sr);
      msg.speechState = r.state;
      msg.speechText = r.text;
    }
  }
}

/** messageAnimation → TGMessage 媒体字段填充 (自 R16 拆分: 原 Media.ets fillContent messageAnimation 分支, 逐字迁移) */
export function fillAnimation(msg: TGMessage, content: Record<string, Object>): void {
  // GIF 动画消息: 映射为视频走 MediaBubble 播放链路。
  // 之前映射 AnimatedSticker 被交给 rlottie (只能解 TGS) → 白屏。
  msg.mediaType = MessageType.Video;
  msg.stickerFormat = 'gif';
  msg.isMedia = true;
  // 敏感媒体遮罩标记 (tl:5160 messageAnimation.has_spoiler) (M7)
  msg.mediaSpoiler = bool(content['has_spoiler']);
  const anim = obj(content['animation']);
  const caption = obj(content['caption']);
  msg.mediaCaption = caption ? str(caption['text']) : '';
  // caption.entities 富文本实体 (tl:117 formattedText) → 媒体消息独立实体数组
  const capEnts = caption ? arr(caption['entities']) : [];
  if (capEnts.length > 0) {
    msg.mediaEntities = tdEntitiesToTGEntities(capEnts);
  }
  if (anim) {
    msg.mediaWidth = num(anim['width']);
    msg.mediaHeight = num(anim['height']);
    msg.mediaDuration = num(anim['duration']);
    msg.mediaFileName = str(anim['file_name']);
    msg.mediaMimeType = str(anim['mime_type']);
    const af = obj(anim['animation']);
    msg.mediaUrl = af ? fileToLocalPath(af) : '';
    const afid = af ? num(af['id']) : 0;
    if (afid > 0) {
      msg.mediaFileRef = {
        photoId: 0n, documentId: 0n, accessHash: 0n, fileReference: new Uint8Array(0),
        dcId: 0, size: af ? num(af['expected_size']) : 0, mimeType: str(anim['mime_type']),
        thumbSize: '', fileName: str(anim['file_name']),
        width: num(anim['width']), height: num(anim['height']), tdFileId: afid,
      };
    }
    // 缩略图 (封面/列表用)
    const athumb = obj(anim['thumbnail']);
    if (athumb) {
      msg.thumbFileId = fileIdOf(obj(athumb['file']));
    }
    // minithumbnail 即时占位 (tl:343)
    const amini = obj(anim['minithumbnail']);
    if (amini && str(amini['data']).length > 0) {
      msg.miniThumbUri = 'data:image/jpeg;base64,' + str(amini['data']);
    }
  }
}

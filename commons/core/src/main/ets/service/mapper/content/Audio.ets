// TDLib 消息内容映射: Audio 域 (自 R16 拆分 P4-2: 原 Media.ets fillContent messageAudio/messageVoiceNote
// 分支整体下沉)
// 共享 TDLib JSON 访问器/文件工具自 content/TdAccess.ets 引入 (行为与原文件逐字节一致);
// tdEntitiesToTGEntities 自 mapper/RichText.ets 引入。
import { TGMessage, MessageType } from '../../../model/Models';
import { util } from '@kit.ArkTS'; // Base64Helper: 波形字段 base64 → 字节 (TDLib JSON 模式 bytes 编码)
import { str, num, bool, obj, arr, fileToLocalPath, speechResultOf } from './TdAccess';
import { tdEntitiesToTGEntities } from '../RichText';

/** messageAudio → TGMessage 媒体字段填充 (自 R16 拆分: 原 Media.ets fillContent messageAudio 分支, 逐字迁移) */
export function fillAudio(msg: TGMessage, content: Record<string, Object>): void {
  msg.mediaType = MessageType.Audio;
  msg.isMedia = true;
  const audio = obj(content['audio']);
  const caption = obj(content['caption']);
  msg.mediaCaption = caption ? str(caption['text']) : '';
  // caption.entities 富文本实体 (tl:117 formattedText) → 媒体消息独立实体数组
  const capEnts = caption ? arr(caption['entities']) : [];
  if (capEnts.length > 0) {
    msg.mediaEntities = tdEntitiesToTGEntities(capEnts);
  }
  if (audio) {
    msg.mediaDuration = num(audio['duration']);
    msg.mediaFileName = str(audio['file_name']);
    msg.mediaMimeType = str(audio['mime_type']);
    // 音乐元数据 (tl:564 audio{title, performer, album_cover_thumbnail}); 无则空串 (M12)
    msg.mediaTitle = str(audio['title']);
    msg.mediaArtist = str(audio['performer']);
    // 封面缩略图: album_cover_thumbnail 为 thumbnail 对象 (tl:375, 单 file 无 sizes), 取 file.local.path (无=空串)
    const cover = obj(audio['album_cover_thumbnail']);
    if (cover) {
      const coverFile = obj(cover['file']);
      msg.mediaThumbPath = coverFile ? fileToLocalPath(coverFile) : '';
    }
    const af = obj(audio['audio']);
    msg.mediaUrl = af ? fileToLocalPath(af) : '';
    const afid = af ? num(af['id']) : 0;
    if (afid > 0) {
      msg.mediaFileRef = {
        photoId: 0n, documentId: 0n, accessHash: 0n, fileReference: new Uint8Array(0),
        dcId: 0, size: af ? num(af['expected_size']) : 0, mimeType: str(audio['mime_type']),
        thumbSize: '', fileName: str(audio['file_name']),
        width: 0, height: 0, tdFileId: afid,
      };
    }
  }
}

/** messageVoiceNote → TGMessage 媒体字段填充 (自 R16 拆分: 原 Media.ets fillContent messageVoiceNote 分支, 逐字迁移) */
export function fillVoiceNote(msg: TGMessage, content: Record<string, Object>): void {
  msg.mediaType = MessageType.Voice;
  msg.isMedia = true;
  // 服务端已听标记 (messageVoiceNote.is_listened tl:5120, 内容级字段与 voice_note 同级):
  // 他端已播放过 → 蓝点直接亮; 本地播放历史 (tdFileId 级 Set) 仅作本端补充
  msg.voiceListened = bool(content['is_listened']);
  const vn = obj(content['voice_note']);
  const caption = obj(content['caption']);
  msg.mediaCaption = caption ? str(caption['text']) : '';
  // caption.entities 富文本实体 (tl:117 formattedText) → 媒体消息独立实体数组
  const capEnts = caption ? arr(caption['entities']) : [];
  if (capEnts.length > 0) {
    msg.mediaEntities = tdEntitiesToTGEntities(capEnts);
  }
  if (vn) {
    msg.mediaDuration = num(vn['duration']);
    msg.mediaMimeType = str(vn['mime_type']);
    // 波形: TDLib bytes 字段为 5-bit 打包样本的 base64 (tl:624, 与 tdesktop documentWaveformDecode 同格式)。
    // 流程: base64 解码 → 字节流 → 每 5 bit 解包一个 0-31 样本 (UI 绘制前再归一化)。
    const wfRaw = str(vn['waveform']);
    if (wfRaw.length > 0) {
      // 官方语义: Base64Helper.decodeSync 同步解码 base64 → Uint8Array (非法输入抛错, 由调用方 try 兜底)。
      // 调用链 (fillVoiceNote → tdMessageToTGMessage) 均无 try 包裹: History.ets:384 翻页整批
      // list.push / :3225 实时路径 (异常被广播 catch 吞掉 → 整条消息静默丢失), 搜索路径同理;
      // TDLib 升级后 bytes 编码变化或异常更新流会产生非法 base64, 故此处局部兜底仅丢波形。
      let bytes: Uint8Array = new Uint8Array(0);
      try {
        bytes = new util.Base64Helper().decodeSync(wfRaw);
      } catch (e) {
        // 解码失败仅丢弃波形数据, 消息其余字段 (时长/语音文件/转写结果) 不受影响
        bytes = new Uint8Array(0);
      }
      if (bytes.length > 0) {
        const sampleCount = Math.floor(bytes.length * 8 / 5);
        const samples: number[] = [];
        for (let i = 0; i < sampleCount; i++) {
          const byteIndex = Math.floor(i * 5 / 8);
          const bitShift = (i * 5) % 8;
          // 模拟小端 uint16 读取 (最后样本可能越界, 只取首字节)
          let value = bytes[byteIndex];
          if (byteIndex + 1 < bytes.length) {
            value |= bytes[byteIndex + 1] << 8;
          }
          samples.push((value >> bitShift) & 0x1F);
        }
        msg.voiceWaveform = samples;
      }
    }
    const vf = obj(vn['voice']);
    msg.mediaUrl = vf ? fileToLocalPath(vf) : '';
    const vfid = vf ? num(vf['id']) : 0;
    if (vfid > 0) {
      msg.mediaFileRef = {
        photoId: 0n, documentId: 0n, accessHash: 0n, fileReference: new Uint8Array(0),
        dcId: 0, size: vf ? num(vf['expected_size']) : 0, mimeType: str(vn['mime_type']),
        thumbSize: '', fileName: '',
        width: 0, height: 0, tdFileId: vfid,
      };
    }
    // 语音识别结果 (tl:7291-7297 speechRecognitionResult*; recognizeSpeech 触发后经 updateMessageContent 回填;
    // 解析逻辑与视频消息共用 TdAccess.speechResultOf, 见 Video.ets fillVideoNote)
    const sr = obj(vn['speech_recognition_result']);
    if (sr) {
      const r = speechResultOf(sr);
      msg.speechState = r.state;
      msg.speechText = r.text;
    }
  }
}

import { TDLibService } from '../network/TDLibService';
import { common } from '@kit.AbilityKit'; // UIAbilityContext: 经 filesDir 定位沙箱目标路径 (跨应用文件须先复制入沙箱)
import { fileIo } from '@kit.CoreFileKit'; // 发送失败清理沙箱残留文件: unlinkSync
import { copyToSandbox, kindFromFileName } from '../util/FileShareUtil';

/**
 * 分享文件发送服务 (从 SharePickPanel 拆出; MainWindow 拖放发送同链路)。
 * 复制分享文件 uri 到应用沙箱 + sendMedia 发送
 * (跨应用文件需复制后才能访问; TDLib 按路径自行打开, 上传异步进行故成功后不删文件)。
 * R53 Y09: 沙箱复制 + 扩展名→kind/mime 判定已收敛至 util/FileShareUtil 单点
 * (原与 FileDropHelper.sendDroppedFile 约 60 行同构副本已删, 扩展名集不再双份维护)。
 * 返回 true=已投递 sendMedia; false=失败 (调用方提示并停留面板可重试)。
 */
export async function copyAndSendFile(chatId: number, uri: string, ctx: common.UIAbilityContext): Promise<boolean> {
  // 沙箱复制 (文件名清洗/超长截断/序号互斥/fd 兜底/失败清理均在 util 内)
  const copied = await copyToSandbox(uri, ctx);
  if (copied === null) return false;
  const guess = kindFromFileName(copied.fileName);
  try {
    if (guess.kind === 'animation' || guess.kind === 'audio') {
      // SharePickPanel 可选任意会话 → 不能走 History.sendMediaPath 的「当前选中会话」语义;
      // 载荷与 sendMediaPath 同构 (inputFileLocal + inputMessageAnimation/inputMessageAudio);
      // 时长/尺寸缺省 0 — TDLib 对 inputFileLocal 本地文件自行探测 (sendGif 填值因
      // inputFileId 远端引用无法探测; 0 为合法输入, 探测失败降级同值)
      const inputFile: Record<string, Object> = { '@type': 'inputFileLocal', 'path': copied.path };
      let content: Record<string, Object>;
      if (guess.kind === 'animation') {
        const inputAnimation: Record<string, Object> = {
          '@type': 'inputAnimation', 'animation': inputFile, 'duration': 0, 'width': 0, 'height': 0,
        };
        content = { '@type': 'inputMessageAnimation', 'animation': inputAnimation };
      } else {
        const inputAudio: Record<string, Object> = {
          '@type': 'inputAudio', 'audio': inputFile, 'duration': 0,
        };
        content = { '@type': 'inputMessageAudio', 'audio': inputAudio };
      }
      const params: Record<string, Object> = { 'chat_id': chatId, 'input_message_content': content };
      await TDLibService.getInstance().send('sendMessage', params);
    } else {
      await TDLibService.getInstance().sendMedia(chatId, copied.path, copied.fileName, guess.mimeGuess, guess.kind, '');
    }
    return true;
  } catch (e) {
    // 失败清理沙箱残留文件 (避免 filesDir 累积垃圾)
    try {
      fileIo.unlinkSync(copied.path);
    } catch (e2) {
      // 文件可能不存在, 忽略
    }
    return false;
  }
}

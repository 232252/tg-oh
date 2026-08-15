/**
 * 文件分享/拖放公共工具 (R53 Y09: 收敛 FileDropHelper 与 ShareSender.copyAndSendFile 的
 * 重复实现, R52 P2-2 跨文件遗留)。沙箱复制 (跨应用文件须先复制入应用沙箱才能被 TDLib
 * 按路径打开) + 扩展名→kind/mime 判定, 扩展名集单点维护 — 原两处约 60 行同构已多次
 * 漂移 (.bmp→photo、.aac→audio 等逐轮对齐); 发送分派差异 (kind 优先来源、目标会话语义、
 * 失败清理) 由调用方各自持有, 不在此耦合。
 */
import { common } from '@kit.AbilityKit'; // UIAbilityContext: 经 filesDir 定位沙箱目标路径 (跨应用文件须先复制入沙箱)
import { fileIo } from '@kit.CoreFileKit'; // 沙箱文件 IO: open/copyFile/closeSync/unlinkSync

/** 沙箱复制结果: 复制后路径 + 文件名 (kind 判定与 UI 提示用) */
export interface SandboxCopy {
  path: string;
  fileName: string;
}

/** 扩展名判定结果: kind 供发送分派 (animation/audio/photo/video/document),
 *  mimeGuess 供 sendMedia 载荷 (image/* / video/* / application/*) */
export interface FileKindGuess {
  kind: string;
  mimeGuess: string;
}

/** 发送序号 (沙箱文件名后缀: 快速连发同名文件时 Date.now() 可能相同, 后发会覆盖先发) */
let seq: number = 0;

/** 文件名清洗: uri 尾段可能含控制字符 (NUL 等非法文件名字符)/超长/编码斜杠, 未清洗时
 *  destPath 创建失败或超路径长度限制; 控制符与反斜杠 → '_' (Linux 文件系统仅 '/' 与 NUL
 *  非法, '/' 已由 split 排除), 超长截断保留扩展名 (供下方类型判定)。空名兜底 */
function sanitizeFileName(raw: string): string {
  let fileName = (raw.split('/').pop() ?? 'shared_file').replace(/[\x00-\x1f\\]/g, '_');
  if (fileName.length === 0) {
    fileName = 'shared_file';
  }
  const MAX_NAME_BASE: number = 60;
  if (fileName.length > MAX_NAME_BASE) {
    const dot: number = fileName.lastIndexOf('.');
    if (dot > 0) {
      fileName = fileName.slice(0, dot).slice(0, MAX_NAME_BASE) + fileName.slice(dot);
    } else {
      fileName = fileName.slice(0, MAX_NAME_BASE);
    }
  }
  return fileName;
}

/** 复制 uri 指向的跨应用文件到应用沙箱。
 *  官方语义: fileIo.open(uri) 支持沙箱文件路径与文件级 uri; OpenMode.CREATE|WRITE_ONLY
 *  不存在则创建且只写; copyFile(srcFd, destFd) 全量复制 fd 对应文件内容 (fd 由 open 取得,
 *  完成后双方仍需各自 close); closeSync 同步关闭 File (未关闭会泄漏句柄)。
 *  返回 null=失败 (已清理残留文件, 调用方提示即可)。 */
export async function copyToSandbox(uri: string, ctx: common.UIAbilityContext): Promise<SandboxCopy | null> {
  const fileName = sanitizeFileName(uri);
  seq++;
  const destPath = ctx.filesDir + '/' + fileName + '_' + Date.now() + '_' + seq; // filesDir = 应用沙箱数据目录 (官方语义: 应用私有, 卸载即清除)
  let srcFile: fileIo.File | undefined = undefined;
  let destFile: fileIo.File | undefined = undefined;
  try {
    srcFile = await fileIo.open(uri, fileIo.OpenMode.READ_ONLY);
    destFile = await fileIo.open(destPath, fileIo.OpenMode.CREATE | fileIo.OpenMode.WRITE_ONLY);
    await fileIo.copyFile(srcFile.fd, destFile.fd);
    // 复制完成后立即关闭 fd (发送方按路径自行打开, 上传异步进行故成功后不删文件)
    fileIo.closeSync(srcFile);
    fileIo.closeSync(destFile);
    srcFile = undefined;
    destFile = undefined;
    return { path: destPath, fileName };
  } catch (e) {
    // 失败清理沙箱残留文件 (避免 filesDir 累积垃圾)
    try {
      fileIo.unlinkSync(destPath);
    } catch (e2) {
      // 文件可能不存在, 忽略
    }
    return null;
  } finally {
    // 错误路径兜底关闭已打开的 fd (防泄漏)
    if (srcFile !== undefined) {
      try { fileIo.closeSync(srcFile); } catch (e3) { /* 已关闭/异常: 忽略 */ }
    }
    if (destFile !== undefined) {
      try { fileIo.closeSync(destFile); } catch (e4) { /* 已关闭/异常: 忽略 */ }
    }
  }
}

/** 扩展名→kind/mime 判定 (单点维护: 原 ShareSender/FileDropHelper 双份副本已删除)。
 *  .gif → animation (photo 白名单剔除, 原 inputMessagePhoto 发静态图动画丢失);
 *  音频扩展名 → audio (inputMessageAudio 音乐气泡); 图片 → photo (image/*),
 *  视频 → video (video/*); 其余 document。
 *  network sendMedia 无 animation/audio 分支且 network/ 禁改 → 两分支由调用方各自发送
 *  (ShareSender 内联载荷 / FileDropHelper 走 History.sendMediaPath 既有链)。 */
export function kindFromFileName(fileName: string): FileKindGuess {
  const lower = fileName.toLowerCase();
  if (lower.endsWith('.gif')) {
    return { kind: 'animation', mimeGuess: 'application/*' };
  }
  if (lower.endsWith('.mp3') || lower.endsWith('.ogg') || lower.endsWith('.opus')
    || lower.endsWith('.m4a') || lower.endsWith('.flac') || lower.endsWith('.wav')
    || lower.endsWith('.aac')) {   // R50 A6: 补 .aac — 对齐 F50 pickFile 音频扩展名集
    return { kind: 'audio', mimeGuess: 'application/*' };
  }
  if (lower.endsWith('.png') || lower.endsWith('.jpg') || lower.endsWith('.jpeg')
    || lower.endsWith('.webp') || lower.endsWith('.bmp')) {
    return { kind: 'photo', mimeGuess: 'image/*' };
  }
  if (lower.endsWith('.mp4') || lower.endsWith('.mov') || lower.endsWith('.mkv')
    || lower.endsWith('.avi') || lower.endsWith('.webm')) {
    return { kind: 'video', mimeGuess: 'video/*' };
  }
  return { kind: 'document', mimeGuess: 'application/*' };
}

/**
 * MediaContainer — 容器头探测 (R64 自 core/data/MediaContainer.ets 重建)
 *
 * 迁移来源: commons/core/src/main/ets/data/MediaContainer.ets (全文件逐字迁移, 无 import 变化)。
 * v5 契约 4.3: 容器/编码预检 — 只读文件头 32 字节探测容器类型。
 * 目的: 把明显不能播的东西 (WebM/AVI) 在丢进 AVPlayer 之前拦下, 给明确失败卡,
 * 避免 10-30s 看门狗后黑屏 (坑 #68)。
 * 设计约束 (v5 契约 4.3):
 * - 不做完整 demuxer; 只读头 32 字节, 误判风险可接受 (unknown 不拦截, 交给 AVPlayer)。
 * - WebM (EBML+DocType webm): API 11 起官方不再支持 → 明确失败卡「当前系统不支持 WebM」。
 * - AVI: 不在官方容器表 → 明确「不支持的视频格式」。
 * - MP4/MKV/MPEG-TS: 官方支持 → 放行进 AVPlayer。
 * - 与 StickerWebmPlayer 的 EBML 校验同源但独立 (贴纸另一套, P2 再去重)。
 */
import { fileIo as fs } from '@kit.CoreFileKit';

export type ContainerKind = 'mp4' | 'mkv' | 'webm' | 'mpegts' | 'avi' | 'unknown';

export class MediaContainer {
  static probe(path: string): ContainerKind {
    if (path.length === 0) return 'unknown';
    let fd: number = -1;
    try {
      fd = fs.openSync(path, fs.OpenMode.READ_ONLY).fd;
      const buf: ArrayBuffer = new ArrayBuffer(32);
      const n: number = fs.readSync(fd, buf);
      if (n < 4) return 'unknown';
      const u: Uint8Array = new Uint8Array(buf);
      // EBML: MKV 与 WebM 同头, 再扫 DocType
      if (u[0] === 0x1A && u[1] === 0x45 && u[2] === 0xDF && u[3] === 0xA3) {
        const ascii: string = MediaContainer.ascii(u, n);
        if (ascii.indexOf('webm') >= 0) return 'webm';
        if (ascii.indexOf('matroska') >= 0) return 'mkv';
        return 'mkv'; // 保守: 当 mkv 先试播
      }
      // ftyp box → mp4/mov/m4v
      if (n >= 8 && u[4] === 0x66 && u[5] === 0x74 && u[6] === 0x79 && u[7] === 0x70) {
        return 'mp4';
      }
      // RIFF....AVI
      if (n >= 12 && u[0] === 0x52 && u[1] === 0x49 && u[2] === 0x46 && u[3] === 0x46 &&
        u[8] === 0x41 && u[9] === 0x56 && u[10] === 0x49) {
        return 'avi';
      }
      // MPEG-TS 同步字节 0x47
      if (u[0] === 0x47) return 'mpegts';
      return 'unknown';
    } catch (e) {
      return 'unknown';
    } finally {
      if (fd >= 0) {
        try {
          fs.closeSync(fd);
        } catch (e2) {
          // ignore
        }
      }
    }
  }

  /** 官方 (OpenHarmony 6 / HarmonyOS NEXT Media Kit) AVPlayer 可播容器 */
  static canUseAvPlayer(kind: ContainerKind): boolean {
    return kind === 'mp4' || kind === 'mkv' || kind === 'mpegts';
  }

  private static ascii(u: Uint8Array, n: number): string {
    let s: string = '';
    const lim: number = n < 32 ? n : 32;
    for (let i = 0; i < lim; i++) {
      const c: number = u[i];
      if (c >= 32 && c < 127) s += String.fromCharCode(c);
    }
    return s;
  }
}

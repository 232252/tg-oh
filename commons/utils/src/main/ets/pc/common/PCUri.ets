import { fileIo as fs } from '@kit.CoreFileKit';
import { AppContext } from '@tgoh/core';

/**
 * 本地文件路径 → Image 组件可用的 URI
 * TDLib local.path 返回物理路径 (如 /data/storage/el2/base/haps/entry/files/...),
 * ArkUI Image 组件直接用它会被当作资源名 (GetAsset failed), 必须加 file:// 前缀。
 * 遗留: 手工拼 file:// 前缀非官方文档化写法, 官方规范 API 为 fileUri.getUriFromPath
 * (见 docs/pitfalls/kit-arkui.md §3.2 遗留记录) — 现有调用方 (PCAvatar/StickerThumb 等)
 * 均经此路径, 统一替换留待后续轮次。
 */
export function toFileUri(path: string): string {
  if (path.length === 0) return path;
  if (path.startsWith('file://')) return path;
  if (path.startsWith('http://') || path.startsWith('https://')) return path;
  if (path.startsWith('data:')) return path;
  return 'file://' + path;
}

/** picker URI (file://media|docs/...) → 沙箱 cacheDir 真实路径 (TDLib inputFileLocal fopen 只认物理路径)。
 *  抽取自 WallpaperPanel/EditProfilePanel 的同款私有实现; filePrefix 为文件名前缀 (wallpaper_/avatar_/attach_)。
 *  R2-C05 泛化: 输出扩展名不再固定 .jpg, 按 ①URI 末段 displayName 扩展名 ②URI 前缀
 *  (file://media/Photo|Video|Audio) ③kind 兜底 依次推断 — 照片/视频/音频/文档发送链路统一复用;
 *  头像/壁纸等旧调用点 (不传 kind) 行为兼容。kind 取值与 History.sendMediaPath 对齐
 *  (photo/video/audio/file, 仅影响扩展名兜底, 不影响 TDLib 侧内容识别)。
 *  幂等守卫: 非 picker URI (沙箱物理路径/http/data: 等) 原样直返, 不拷贝 — 发送链路下游
 *  兜底调用零开销 (R2-C05『避免二次转换』落点)。
 *  拷贝失败 (非法/不可读 URI 或 IO 错误) 返回空串, 由调用方降级处理。 */
export async function copyPickerUriToCache(uri: string, filePrefix: string, kind: string = ''): Promise<string> {
  // 幂等守卫: 仅处理 picker URI (file://media/ 媒体库 PhotoViewPicker/CameraPicker /
  // file://docs/ 文件选择器 DocumentViewPicker); 其余 (已转换的沙箱物理路径等) 原样直返
  if (!uri.startsWith('file://media/') && !uri.startsWith('file://docs/')) return uri;
  // F25: 非法 picker URI 在 openSync 处抛异常 → 函数内捕获并返回空串,
  // 防止异常上抛到调用方 (WallpaperPanel/EditProfilePanel/Composer 发送链) 直接闪退
  try {
    // R33 FIX-W1: getContext() → AppContext (EntryAbility 注入; 未注入抛错, 由 catch 返回空串降级)
    const ctx = AppContext.get();
    const outPath = ctx.cacheDir + '/' + filePrefix + Date.now() + inferPickerExt(uri, kind);
    // Picker 返回的 URI 为临时只读授权 (官方 select-user-file.md:81: 退出应用后台即失效), 且项目未声明
    // READ_IMAGEVIDEO 持久权限 → 唯一可靠消费方式即此刻 fs.openSync 读 fd + 异步 fs.copyFile 拷贝进
    // 应用沙箱 (cacheDir 为系统可清理缓存目录; 官方推荐模式 photoviewpicker.md), 此后授权失效不影响
    // 已落盘物理路径。TDLib inputFileLocal 注册必经 check_full_local_location realpath 校验
    // (FileLoaderUtils.cpp:273), 媒体 URI 不是文件系统路径, 原样透传必 400 失败 — 本函数即该环节
    // 的必经转换点 (沙箱路径对同进程 native fopen/realpath 可达, tdlib_napi 进程内运行)
    const srcFd = fs.openSync(uri, fs.OpenMode.READ_ONLY).fd;
    try {
      const destFd = fs.openSync(outPath, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE).fd;
      try {
        // R53 FIX (26-utils.md P2): 原 copyFileSync 大文件 (视频/文档) 拷贝同步占用调用线程 —
        // 发送链在 UI 线程 await 本函数时整帧卡死; 改异步 copyFile (官方: 大文件复制用异步接口,
        // IO 在系统线程池执行), fd 打开/关闭仍用同步零成本 API (同 FileSaver 双 fd 模式)
        await fs.copyFile(srcFd, destFd);
      } finally {
        try { fs.closeSync(destFd); } catch (e2) { /* 忽略关闭失败 */ }
      }
    } finally {
      try { fs.closeSync(srcFd); } catch (e3) { /* 忽略关闭失败 */ }
    }
    return outPath;
  } catch (e) {
    return '';
  }
}

/** 按 picker URI 推断落盘扩展名 (含点): ①URI 末段 displayName 扩展名 (媒体/文档 URI 末段恒为
 *  displayName, 如 IMG_xxx.jpg / 报告.pdf — user-file-uri-intro.md:60-73) ②URI 前缀
 *  (file://media/Video → .mp4, file://media/Audio → .m4a, file://media/Photo → .jpg)
 *  ③kind 兜底 (photo/video/audio → 对应媒体扩展, 其余 .bin)。
 *  保证落盘扩展名与源内容一致: TDLib 按扩展名辅助识别类型, image.createImageSource 解码
 *  依赖真实格式后缀 (HEIC 拷成 .jpg 后缀会解码失败)。 */
function inferPickerExt(uri: string, kind: string): string {
  const lastSeg: string = uri.substring(uri.lastIndexOf('/') + 1);
  const dot: number = lastSeg.lastIndexOf('.');
  if (dot > 0 && dot < lastSeg.length - 1) {
    const ext: string = lastSeg.substring(dot + 1).toLowerCase();
    // 扩展名白名单 (1-8 位字母数字): 防 displayName 中带点文件名截错 (如 v1.0 方案.docx → docx)
    if (/^[a-z0-9]{1,8}$/.test(ext)) return '.' + ext;
  }
  const lower: string = uri.toLowerCase();
  if (lower.indexOf('/video/') >= 0) return '.mp4';
  if (lower.indexOf('/audio/') >= 0) return '.m4a';
  if (lower.indexOf('/photo/') >= 0) return '.jpg';
  if (kind === 'photo') return '.jpg';
  if (kind === 'video') return '.mp4';
  if (kind === 'audio') return '.m4a';
  return '.bin';
}

import { picker, fileUri } from '@kit.CoreFileKit';
import { fileIo as fs } from '@kit.CoreFileKit';
// R34 FIX-O6: 非 UI 静态类 toast 经窗口 UIContext (PermissionManager.showToast 先例:
// window.getLastWindow(AppContext.get()) → getUIContext().getPromptAction().showToast);
// 弃用模块级 promptAction.showToast (API 12+ 弃用, 见 FileSaver.showToast)
import { window } from '@kit.ArkUI';
// R41 A13: 保存到系统相册 (媒体库) — photoAccessHelper.getPhotoAccessHelper + showAssetsCreationDialog
// (API12+, 免相册权限; 系统弹窗确认后返回已授权 URI 列表, 应用写入内容), 见 saveToGallery
import { photoAccessHelper } from '@kit.MediaLibraryKit';
// ---- @kit.ShareKit systemShare 系统分享面板 ----
// 用法: SharedData(SharedRecord{utd, uri, title}) → new ShareController(data) → show(UIAbilityContext, options),
//   面板由系统呈现目标应用列表, 用户选择后分享 (无需任何权限)。
// 陷阱: show() 的 Promise 在面板关闭时 resolve (含用户取消), 仅「拉起失败」才 reject → 仅在 reject 时降级
//   startAbility, 避免面板已展示却再次拉起; 记录 uri 须为 file://<bundleName>/ 授权 URI (fileUri.getUriFromPath
//   生成), 手拼 file:// 收件方无法读取; 批量/多选模式仅支持 UDMF.File 记录 (错误码 1003702001), 单文件用 SINGLE。
// 官方建议: API 参考 @hms.collaboration.systemShare (since 4.1.0(11), 闭源 kit, harmonyos-docs 未收录;
//   官方在线: zh-cn/application-dev/reference/apis-share-kit/), 见 shareOut
import { systemShare } from '@kit.ShareKit';
import { Logger } from './Logger';
import { rs } from '../service/ResText';
import { AppContext } from '../service/AppContext';
import { WantHost } from '../platform/WantHost';

const L: Logger = Logger.module('FileSaver');

/** v5 契约 4.4: 相册保存三态结果 — saved=成功 (已 toast 相册); cancel=用户拒绝弹窗
 *  (已 toast『已取消保存』, 调用方不得降级落盘 — 尊重用户); fail=系统/格式失败
 *  (仅记 Logger 不 toast, 调用方降级 saveToDownloads, 由其自弹结果防双 toast) */
export type GallerySaveResult = 'saved' | 'cancel' | 'fail';

/**
 * 文件保存/系统打开服务 (system/ 适配层, 异步复制 + 同名冲突处理 + fd 防泄漏;
 * 系统打开 = ohos.want.action.viewData intent 分流, 见 openWithSystem)
 * 保存链路 (R41 A13 起三方案, 用户决策, 兼顾"相册可达性/自动分目录/安装稳定性"):
 * 0. 图片/视频「保存」入口优先存系统相册 (saveToGallery): 媒体库 showAssetsCreationDialog
 *    (API12+, 免相册权限 — 系统弹窗确认后返回已授权 URI 列表, 应用写入内容; 沙箱路径
 *    file:// URI 可正常保存但弹窗无预览)。v5 三态: 用户拒绝弹窗 = 'cancel' 明确 toast
 *    『已取消保存』且不降级 (显式决策); 系统失败/媒体库不支持格式 (mkv/avi 等) = 'fail'
 *    → 调用方自动降级下方保存链。
 * 1. 优先尝试写入公共 Download/TG/<分类> 子目录 (Images/Videos/Music/Documents)。
 *    该路径需要 WRITE_DOCUMENT (受限权限)。为避免受限权限导致 hdc 安装失败,
 *    module.json5 不声明该权限; 运行时探测可写性: 可写 → 自动分目录;
 *    无权限 (抛错) → 自动回退 Picker 零权限方案。
 * 2. 回退方案 (零权限): DocumentViewPicker.save() + DocumentPickerMode.DOWNLOAD
 *    (API12+) 直达 Download/<bundleName>/ 目录 — 免界面、URI 自带持久化授权,
 *    用户文件管理器可见; 图片/视频同样保存为文件 (原 PhotoViewPicker.save()
 *    已废弃且本就保存到文件管理器而非图库)。v5: toast 必须带真实子目录
 *    (userVisibleDir, 坑 #80)。
 * 3. 「另存为」= saveAsWithPicker (默认 DocumentViewPicker.save() 弹系统框, 用户自选位置;
 *    与 DOWNLOAD 静默模式区分, 坑 #83)。
 * 将来若拿到 WRITE_DOCUMENT 的 ACL 授权, 把权限加回 module.json5 即自动启用分目录,
 * 无需改动本文件。
 */
export class FileSaver {
  /** 按扩展名分类 (先取 basename 再判扩展名: 无扩展名路径若取整串, lastIndexOf('.')=-1 会把全路径当扩展名 — 行为正确但脆弱) */
  static categoryOf(path: string): string {
    const name = path.substring(path.lastIndexOf('/') + 1);
    const dot = name.lastIndexOf('.');
    const ext = dot > 0 ? name.substring(dot + 1).toLowerCase() : '';
    if (ext === 'jpg' || ext === 'jpeg' || ext === 'png' || ext === 'webp' || ext === 'gif' || ext === 'bmp') {
      return 'Images';
    }
    if (ext === 'mp4' || ext === 'mkv' || ext === 'mov' || ext === 'avi' || ext === 'webm' || ext === 'm4v') {
      return 'Videos';
    }
    if (ext === 'mp3' || ext === 'ogg' || ext === 'opus' || ext === 'm4a' || ext === 'wav' || ext === 'flac') {
      return 'Music';
    }
    return 'Documents';
  }

  /** 公共 Download 根目录 (HarmonyOS 文件管理器可见; 写入需要 WRITE_DOCUMENT) */
  private static readonly DOWNLOAD_ROOT: string = '/storage/Users/currentUser/Download';
  // 异步创建完成前，避免并发保存选中同一路径
  private static readonly pendingCreates: Set<string> = new Set<string>();

  /** 系统分享发出: 优先拉起官方系统分享面板 (ShareKit systemShare, API 12+, minSdk 22 兼容)
   *  让用户选择目标应用; 面板拉起失败 (设备不支持/参数异常) → 降级 startAbility
   *  (ohos.want.action.sendData 隐式拉起首个匹配应用, 可能直接发送 — 与面板语义不等价, 仅作降级) */
  static shareOut(path: string, mime: string): void {
    try {
      if (!FileSaver.isLocalFilePath(path)) {
        FileSaver.showToast(rs('file_need_download_share', '文件未就绪, 请先下载后再分享'));
        return;
      }
      // R33 FIX-W1: getContext() → AppContext (EntryAbility 注入; 异常由外层 catch 降级 toast)
      const ctx = AppContext.get();
      const uri: string = fileUri.getUriFromPath(path);
      // 分享面板构建 (API 见 @hms.collaboration.systemShare):
      // SharedData 构造抛 401 (参数错误) → 外层 catch; utd 用通用 'general.file' (本 SDK 无 UTD 映射 API,
      // 具体类型如 general.image 仅影响面板对目标应用的过滤, 通用类型可被全部应用接收)
      const sharedData = new systemShare.SharedData({
        utd: 'general.file',
        uri: uri,
        title: path.substring(path.lastIndexOf('/') + 1),
      });
      const controller = new systemShare.ShareController(sharedData);
      // show() 的 Promise 语义 (官方): 面板关闭 (含用户取消/分享完成) → resolve; 仅拉起失败 → reject,
      // 错误码 1003702001 (记录类型不支持)/1003702002 (IPC 数据过大)/401 (参数错误) → 降级 startAbility
      controller.show(ctx, {
        selectionMode: systemShare.SelectionMode.SINGLE,
        previewMode: systemShare.SharePreviewMode.DEFAULT,
      }).then(() => {
        // 面板正常关闭 (用户分享或取消) — 无需额外提示
      }).catch(() => {
        FileSaver.startAbilityShare(uri, mime);
      });
    } catch (e) {
      L.error('FileSaver 分享失败 %{public}s: %{public}s', path, JSON.stringify(e));
      FileSaver.showToast(rs('share_failed', '分享失败'));
    }
  }

  /** 降级分享: 经 WantHost.shareFile 单入口 (ohos.want.action.sendData 隐式拉起首个匹配应用,
   *  无目标选择面板, 行为不等价于系统分享面板; ShareKit 面板拉起失败时兜底。
   *  文档 §3.19/§阶段G: startAbility 经 WantHost 单入口, 不在 FileSaver 直调) */
  private static startAbilityShare(uri: string, mime: string): void {
    WantHost.getInstance().shareFile(uri, mime).then((ok: boolean) => {
      if (!ok) {
        FileSaver.showToast(rs('share_failed', '分享失败'));
      }
    }).catch(() => {
      FileSaver.showToast(rs('share_failed', '分享失败'));
    });
  }

  /** 系统应用打开 (文件消息『打开』分流: 优先系统应用, 失败由调用方回退内置查看器)。
   *  文档 §3.19/§阶段G: startAbility 经 WantHost.openFile 单入口 (fileUri 授权 + queryAbilityInfo 预检);
   *  无应用可处理该 MIME/启动失败 → 返回 false (不抛错, 调用方自行降级)。
   *  mime 缺省按 application/octet-stream 广播。 */
  static async openWithSystem(path: string, mime: string = ''): Promise<boolean> {
    if (!FileSaver.isLocalFilePath(path)) return false;
    // 经 WantHost.openFile 单入口 (fileUri.getUriFromPath 授权 + queryAbilityInfo 预检 + startAbility)
    const ok: boolean = await WantHost.getInstance().openFile(path, mime);
    if (!ok) {
      L.warn('FileSaver 系统打开无目标应用: %{public}s', path);
    }
    return ok;
  }

  /** 是否为可保存/分享的本地文件路径 (拒绝空串与 data: 等非文件输入) */
  private static isLocalFilePath(path: string): boolean {
    return path.length > 0 && !path.startsWith('data:');
  }

  /** 清洗文件名: Windows 非法字符 (\/:*?"<>|, 含路径分隔符) 与控制字符 (\x00-\x1f) 替换为 '_', 防保存失败 */
  private static sanitizeName(name: string): string {
    return name.replace(/[/\\:*?"<>|\x00-\x1f]/g, '_');
  }

  /** 目录内文件名是否已存在 */
  private static existsPath(p: string): boolean {
    if (FileSaver.pendingCreates.has(p)) return true;
    try {
      // 官方语义 (@kit.CoreFileKit fileIo): statSync 目标不存在时抛错 (fileIo 无 existsSync), catch 即视为不存在
      const st = fs.statSync(p);
      return st.isFile();
    } catch (e) {
      return false;
    }
  }

  /** 同名冲突处理: 已存在则追加序号 (name (1).ext) */
  private static uniqueName(dir: string, name: string): string {
    const safeName = FileSaver.sanitizeName(name);
    if (!FileSaver.existsPath(dir + '/' + safeName)) return safeName;
    const dot = safeName.lastIndexOf('.');
    const base = dot > 0 ? safeName.substring(0, dot) : safeName;
    const ext = dot > 0 ? safeName.substring(dot) : '';
    let i = 1;
    let candidate = base + ' (' + i + ')' + ext;
    while (FileSaver.existsPath(dir + '/' + candidate)) {
      i++;
      candidate = base + ' (' + i + ')' + ext;
    }
    return candidate;
  }

  /** 确保目录存在 (不存在则创建); 已存在或创建成功返回 true */
  private static ensureDir(p: string): boolean {
    try {
      fs.mkdirSync(p);
      return true;
    } catch (e) {
      // 创建失败可能是目录已存在 (EEXIST), 再查一次
      try {
        return fs.statSync(p).isDirectory();
      } catch (e2) {
        return false;
      }
    }
  }

  /**
   * 尝试写入公共 Download/TG/<分类> 子目录 (异步复制, 不卡 UI)。
   * 目录逐级创建 (Download 为系统固定目录, TG/<分类> 需自建);
   * 无权限/失败记 Logger 并返回空串 (调用方回退 Picker)。
   */
  private static async trySaveToTgDir(srcPath: string, displayName: string): Promise<string> {
    const category = FileSaver.categoryOf(srcPath);
    const dir = FileSaver.DOWNLOAD_ROOT + '/TG/' + category;
    if (!FileSaver.ensureDir(FileSaver.DOWNLOAD_ROOT + '/TG') || !FileSaver.ensureDir(dir)) {
      L.error('FileSaver 目录创建失败(需 WRITE_DOCUMENT): %{public}s', dir);
      return '';
    }
    try {
      const fallbackName = srcPath.substring(srcPath.lastIndexOf('/') + 1);
      const name = FileSaver.uniqueName(dir, displayName.length > 0 ? displayName : fallbackName);
      const destPath = dir + '/' + name;
      // 路径级异步复制 (大文件不阻塞 UI 线程)
      await fs.copyFile(srcPath, destPath);
      return destPath;
    } catch (e) {
      L.error('FileSaver 自动分目录保存失败 %{public}s: %{public}s', srcPath, JSON.stringify(e));
      return '';
    }
  }

  /** 保存到公共 Download/TG 分目录 (自动); 无写权限时回退系统 Picker 保存。
   *  displayName: 用户可读文件名 (消息中的 mediaFileName, 缺省用路径末段)。 */
  static async saveToDownloads(srcPath: string, displayName: string = ''): Promise<string> {
    // 入口防御: 图片未下载完成时 mediaPath 可能是 data: 缩略图 URI, 不可作为文件路径
    if (!FileSaver.isLocalFilePath(srcPath)) {
      FileSaver.showToast(rs('file_need_download_save', '文件未就绪, 请先下载后再保存'));
      return '';
    }
    // 1. 自动分目录 (WRITE_DOCUMENT 可用时)
    const tgPath = await FileSaver.trySaveToTgDir(srcPath, displayName);
    if (tgPath.length > 0) {
      // v5 契约 4.4: toast 带真实子目录 (userVisibleDir 裁 /storage/Users/currentUser/ 前缀);
      // 不再写死 Download/TG/ (无 ACL 时几乎永不成功, 承诺即骗用户, 坑 #81)
      FileSaver.showToast(rs('saved_to_path', '已保存到 ') + FileSaver.userVisibleDir(tgPath));
      return tgPath;
    }
    // 2. 回退: DocumentViewPicker DOWNLOAD 模式 (零权限, 免界面, 自动创建 Download/<bundleName>/)
    let destFd: number = -1;
    let srcFd: number = -1;
    try {
      const fallbackName = srcPath.substring(srcPath.lastIndexOf('/') + 1);
      const name = FileSaver.sanitizeName(displayName.length > 0 ? displayName : fallbackName);
      // 无参构造概率性拉起失败 (js-apis-file-picker 明确不推荐), 改用 constructor(context)
      // R33 FIX-W1: getContext() → AppContext (EntryAbility 注入; 异常由外层 catch 降级 toast)
      const context = AppContext.get();
      const opt = new picker.DocumentSaveOptions();
      // DOWNLOAD 模式下 newFileNames/defaultFilePathUri/fileSuffixChoices 均不生效 (js-apis-file-picker)
      opt.pickerMode = picker.DocumentPickerMode.DOWNLOAD;
      const uris = await new picker.DocumentViewPicker(context).save(opt);
      if (uris.length === 0) return '';
      // DOWNLOAD 模式返回 Download/<bundleName>/ 目录 URI (自带持久化授权);
      // FileUri.path 转物理路径后在目录内按需创建文件 (同名冲突走 uniqueName)
      const dirPath = new fileUri.FileUri(uris[0]).path.replace(/\/+$/, '');
      const destPath = dirPath + '/' + FileSaver.uniqueName(dirPath, name);
      FileSaver.pendingCreates.add(destPath);
      try {
        destFd = (await fs.open(destPath, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE)).fd;
      } finally {
        FileSaver.pendingCreates.delete(destPath);
      }
      srcFd = (await fs.open(srcPath, fs.OpenMode.READ_ONLY)).fd;
      // 异步复制 (大文件不阻塞 UI 线程)
      await fs.copyFile(srcFd, destFd);
      // v5 契约 4.4 (坑 #80): toast 必须带真实子目录 (Download/org.tgoh.app/...),
      // 禁止只写「已保存到 Download」— 用户去 Download 根目录找不到
      FileSaver.showToast(rs('saved_to_path', '已保存到 ') + FileSaver.userVisibleDir(destPath));
      return destPath;
    } catch (e) {
      L.error('FileSaver Picker 保存失败 %{public}s: %{public}s', srcPath, JSON.stringify(e));
      FileSaver.showToast(rs('save_failed_short', '保存失败'));
      return '';
    } finally {
      if (srcFd >= 0) {
        try { await fs.close(srcFd); } catch (e) { /* ignore */ }
      }
      if (destFd >= 0) {
        try { await fs.close(destFd); } catch (e) { /* ignore */ }
      }
    }
  }

  /** v5 契约 4.4: toast 文案用真实子目录 — 只展示从 Download 起的尾巴,
   *  避免把 /storage/Users/currentUser 整串甩给用户 */
  private static userVisibleDir(absPath: string): string {
    const marker: string = '/Download/';
    const i: number = absPath.indexOf(marker);
    if (i >= 0) {
      return absPath.substring(i + 1);   // Download/org.tgoh.app/foo.mp4
    }
    return absPath;
  }

  /** v5 契约 4.4: 另存为 — 走带界面的系统保存框 (非 DOWNLOAD 模式, newFileNames 生效),
   *  用户自选位置。返回保存 URI (空串=用户取消/失败)。
   *  坑 (社区 13900012): 系统保存框返回的是文件 URI (不是目录 URI), 直接
   *  fs.openSync(uri) 拿 fd 写, 不要把 URI 当普通 path 写文本; DOWNLOAD 模式才是目录 URI,
   *  两种模式不要混 (坑 #83/#84)。 */
  static async saveAsWithPicker(srcPath: string, displayName: string): Promise<string> {
    if (!FileSaver.isLocalFilePath(srcPath)) {
      FileSaver.showToast(rs('file_need_download_save', '文件未就绪, 请先下载后再保存'));
      return '';
    }
    let destFd: number = -1;
    let srcFd: number = -1;
    try {
      const context = AppContext.get();
      const opt = new picker.DocumentSaveOptions();
      const fallbackName = srcPath.substring(srcPath.lastIndexOf('/') + 1);
      opt.newFileNames = [FileSaver.sanitizeName(displayName.length > 0 ? displayName : fallbackName)];
      // 不要设 pickerMode.DOWNLOAD —— 必须出系统保存框 (用户自选位置)
      const uris = await new picker.DocumentViewPicker(context).save(opt);
      if (uris.length === 0) return '';   // 用户取消/关闭保存框: 不 toast 不降级
      const destUri: string = uris[0];
      destFd = fs.openSync(destUri, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE).fd;
      srcFd = fs.openSync(srcPath, fs.OpenMode.READ_ONLY).fd;
      await fs.copyFile(srcFd, destFd);
      // toast 带系统返回的可读路径 (能取到 basename 就行; FileUri.path 物理路径)
      FileSaver.showToast(rs('saved_to_path', '已保存到 ') + FileSaver.userVisibleDir(
        new fileUri.FileUri(destUri).path));
      return destUri;
    } catch (e) {
      L.error('FileSaver 另存为失败 %{public}s: %{public}s', srcPath, JSON.stringify(e));
      FileSaver.showToast(rs('save_failed_short', '保存失败'));
      return '';
    } finally {
      if (srcFd >= 0) {
        try { fs.closeSync(srcFd); } catch (e) { /* ignore */ }
      }
      if (destFd >= 0) {
        try { fs.closeSync(destFd); } catch (e) { /* ignore */ }
      }
    }
  }

  /** 保存到系统相册 (媒体库): photoAccessHelper.showAssetsCreationDialog (API12+, 免相册权限 —
   *  系统弹窗确认后返回已授权 URI 列表, 应用写入内容; 基线 compatibleSdk 22 可用)。
   *  v5 契约 4.4 (坑 #86): 三态 — 'saved'=已保存 (已弹『已保存到系统相册』);
   *  'cancel'=用户拒绝弹窗 (已弹『已取消保存』, 显式决策, 调用方不得降级落盘, 尊重用户);
   *  'fail'=不可用/系统/格式失败 (仅记 Logger, 不弹 toast — 调用方降级 saveToDownloads,
   *  由其自弹结果, 防双 toast)。
   *  限制: 仅图片/视频 (按扩展名分类, 文档/音频直接 'fail' 走降级链); 沙箱路径 file:// URI
   *  可正常保存但弹窗无预览 (官方说明); 媒体库不支持的容器/格式 (mkv/avi 等) 由系统返回
   *  批量错误码 (负整数字符串) → 'fail' 自动降级。 */
  static async saveToGallery(srcPath: string): Promise<GallerySaveResult> {
    if (!FileSaver.isLocalFilePath(srcPath)) return 'fail';
    const category = FileSaver.categoryOf(srcPath);
    if (category !== 'Images' && category !== 'Videos') return 'fail';
    let destFd: number = -1;
    let srcFd: number = -1;
    try {
      const helper = photoAccessHelper.getPhotoAccessHelper(AppContext.get());
      const name = srcPath.substring(srcPath.lastIndexOf('/') + 1);
      const dot = name.lastIndexOf('.');
      // title 规格 (官方): 不含扩展名; 非法字符 . \ / : * ? " ' ` < > | { } [ ] 不可出现 → 替换 '_'
      const stem = (dot > 0 ? name.substring(0, dot) : name).replace(/[\\/:*?"'`<>|{}\[\]\.]/g, '_');
      const ext = (dot > 0 ? name.substring(dot + 1) : (category === 'Images' ? 'jpg' : 'mp4')).toLowerCase();
      const configs: Array<photoAccessHelper.PhotoCreationConfig> = [{
        title: stem.length > 0 ? stem : (category === 'Images' ? 'photo' : 'video'),
        fileNameExtension: ext,
        photoType: category === 'Images' ? photoAccessHelper.PhotoType.IMAGE : photoAccessHelper.PhotoType.VIDEO,
      }];
      const destUris: Array<string> = await helper.showAssetsCreationDialog([fileUri.getUriFromPath(srcPath)], configs);
      if (destUris.length === 0) {
        // v5 契约 4.4 (坑 #86): 用户拒绝 ≠ 成功 — 明确 toast『已取消保存』,
        // 不降级不静默 (MediaViewer/QR 旧行为把取消当成功)
        FileSaver.showToast(rs('save_cancelled', '已取消保存'));
        return 'cancel';
      }
      const destUri: string = destUris[0];
      // 批量创建错误码以负整数字符串返回 (官方: -3006 非法字符 / -2004 类型与后缀不符 / -203 文件操作异常)
      if (destUri.length === 0 || destUri.startsWith('-')) {
        L.error('FileSaver 相册资源创建失败(批量错误码): %{public}s', destUri);
        return 'fail';
      }
      // 弹窗仅创建空资源并授权, 内容需应用写入: URI 打开 → fd 级复制 (同 saveToDownloads 双 fd 防泄漏)
      destFd = fs.openSync(destUri, fs.OpenMode.READ_WRITE).fd;
      srcFd = fs.openSync(srcPath, fs.OpenMode.READ_ONLY).fd;
      await fs.copyFile(srcFd, destFd);
      FileSaver.showToast(rs('saved_to_gallery', '已保存到系统相册'));
      return 'saved';
    } catch (e) {
      L.error('FileSaver 相册保存失败 %{public}s: %{public}s', srcPath, JSON.stringify(e));
      return 'fail';
    } finally {
      if (srcFd >= 0) {
        try { fs.closeSync(srcFd); } catch (e) { /* ignore */ }
      }
      if (destFd >= 0) {
        try { fs.closeSync(destFd); } catch (e) { /* ignore */ }
      }
    }
  }

  /** 经窗口 UIContext 弹 toast (静态工具类无组件上下文; PermissionManager.showToast 先例,
   *  窗口不可用静默 — toast 为辅助提示, 不阻断保存) */
  private static showToast(message: string): void {
    try {
      const ctx = AppContext.get();
      window.getLastWindow(ctx).then((win: window.Window) => {
        win.getUIContext().getPromptAction().showToast({ message: message });
      }).catch(() => {});
    } catch (e) {
      L.warn('FileSaver toast 展示失败 %{public}s', JSON.stringify(e));
    }
  }
}

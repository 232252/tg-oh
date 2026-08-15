// R53 Y03: 媒体预处理 taskpool 下放 (REMAINING_GAPS #11) — 发图 EXIF 归一/大图压缩
// (preprocessPhoto) 与视频/音频元数据探测 (probeVideoMeta, AVPlayer prepare) 原在 UI 线程
// 同步执行, 20MP 大图解码压缩 / AVPlayer prepare 可阻塞 UI 数百 ms。本模块将二者移入
// taskpool worker (@kit.ArkTS), TDLibService/History 发送链路经此处派发; 任务派发失败自动
// 降级主线程内联执行 (行为与迁移前一致, 发送链路永不因预处理中断)。
// @Concurrent 约束 (harmonyos-docs arkts-utils/taskpool-introduction.md): 模块级 async 函数
// (禁闭包/类方法), 参数须可序列化 (字符串/数值), 函数体不可访问 UI 上下文 (worker 内无
// AppContext) — cacheDir 由调用方从 AppContext 取后传入。
// AVPlayer 实例非线程安全 (docs/pitfalls/kit-mediakit.md §3): 实例仅在本 worker 内创建与
// 使用, 不跨线程传递; worker 内创建 AVPlayer 的兼容性需真机 probe 验证 (status-Y03.md 遗留)。
import { fileIo as fs } from '@kit.CoreFileKit';
import { image } from '@kit.ImageKit';
import { media } from '@kit.MediaKit';
import { taskpool } from '@kit.ArkTS';
import { createRawPlayer } from '../platform/RawPlayerFactory'; // R64-V3: AVPlayer 创建唯一出口留守 core (通知音/故事/预处理等非播放器用户)

/** 发图预处理 (taskpool worker 内执行): EXIF Orientation 90/180/270 旋转归一 (手机竖拍图方向
 *  错位) + 长边 >2560px 压缩到 1920px / JPEG q85 (20MP 原图 80MB RGBA → ~1-2MB, 节省流量与
 *  对端加载)。无需处理返回原路径; 任何失败降级原路径 (发送链路永不因预处理中断)。
 *  产物 send_<ts>.jpg (cacheDir) 由调用方发送成功后清理 (TDLibService/History R40 FIX-11-1 范式)。
 *  R53 Y03: 原 TDLibService/History 各一份复制体 (release 语义有差异, R37-fix-21 G2) 迁入本
 *  文件统一实现 (release 统一 await + ImagePacker 显式 release, 取 History 侧更完整语义)。
 *  @kit.ImageKit: createImageSource 按路径创建解码源 (用毕须 release); PropertyKey.ORIENTATION
 *  为 since 12 非弃用重载; createImagePacker → packToFile 编码 JPEG 直写 fd (fd 由调用方关闭,
 *  packer 用后应 release)。 */
@Concurrent
async function preprocessPhotoTask(filePath: string, cacheDir: string): Promise<string> {
  let src: image.ImageSource | undefined = undefined;
  let imgSrc: image.ImageSource | undefined = undefined;
  let pm: image.PixelMap | undefined = undefined;
  let packer: image.ImagePacker | undefined = undefined;
  let outFd: number = -1;
  try {
    src = image.createImageSource(filePath);
    const info = await src.getImageInfo();
    const w = info.size.width;
    const h = info.size.height;
    if (w <= 0 || h <= 0) return filePath;
    let orientation = 0;
    try {
      // getImageProperty('Orientation') 字符串重载已弃用 (since 11); PropertyKey.ORIENTATION 命中 since 12 非弃用重载
      orientation = Number(await src.getImageProperty(image.PropertyKey.ORIENTATION)) || 0;
    } catch (e) {
      orientation = 0;
    }
    const needRotate = orientation === 90 || orientation === 180 || orientation === 270;
    const maxSide = Math.max(w, h);
    const needCompress = maxSide > 2560;
    await src.release();
    src = undefined;
    if (!needRotate && !needCompress) {
      return filePath;
    }
    const scale = maxSide > 2560 ? 1920 / maxSide : 1;
    const swap = orientation === 90 || orientation === 270;
    const newW = Math.max(1, Math.round((swap ? h : w) * scale));
    const newH = Math.max(1, Math.round((swap ? w : h) * scale));
    imgSrc = image.createImageSource(filePath);
    pm = await imgSrc.createPixelMap({
      desiredSize: { width: newW, height: newH },
      rotate: orientation,
    });
    await imgSrc.release();
    imgSrc = undefined;
    // cacheDir 由调用方 (UI 线程) 从 AppContext 取后传入 — worker 内无 UI 上下文
    const outPath = cacheDir + '/send_' + Date.now() + '.jpg';
    outFd = fs.openSync(outPath, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE).fd;
    packer = image.createImagePacker();
    // createPixelMap 成功即非空; 守卫兜底与 catch 同返回 filePath (finally 关 fd)
    if (pm === undefined) return filePath;
    await packer.packToFile(pm, outFd, { format: 'image/jpeg', quality: 85 });
    // packer 用后显式 release (R38 FIX-11 同源), 成功路径与 finally 兜底双保险
    await packer.release();
    packer = undefined;
    fs.closeSync(outFd);
    outFd = -1;
    await pm.release();
    pm = undefined;
    return outPath;
  } catch (e) {
    return filePath;
  } finally {
    // 失败路径兜底清理: 任一步抛异常都不泄漏 fd/PixelMap/ImageSource/Packer
    if (outFd >= 0) {
      try { fs.closeSync(outFd); } catch (e2) { /* 忽略关闭失败 */ }
    }
    if (pm !== undefined) {
      try { await pm.release(); } catch (e3) { /* 忽略释放失败 */ }
    }
    if (packer !== undefined) {
      try { await packer.release(); } catch (e5) { /* 忽略释放失败 */ }
    }
    if (imgSrc !== undefined) {
      try { await imgSrc.release(); } catch (e4) { /* 忽略释放失败 */ }
    }
    if (src !== undefined) {
      try { await src.release(); } catch (e2) { /* 忽略释放失败 */ }
    }
  }
}

/** 视频/音频元数据探测 (taskpool worker 内执行): AVPlayer prepared 态读 width/height/duration,
 *  失败返回 [0,0,0] (inputVideo/inputAudio 必填字段降级)。width/height 单位 px (仅 prepared
 *  后可读), duration 单位 ms。@kit.MediaKit 陷阱: AVPlayer.url 仅支持 'fd://'+fd 格式
 *  (docs/pitfalls/kit-mediakit.md §2); fd 生命周期本函数自持 (finally 统一 closeSync);
 *  实例本 worker 内创建/使用, 不跨线程传递 (kit-mediakit.md §3 非线程安全约束)。 */
@Concurrent
async function probeVideoMetaTask(filePath: string): Promise<number[]> {
  let fd: number = -1;
  let player: media.AVPlayer | undefined = undefined;
  try {
    fd = fs.openSync(filePath, fs.OpenMode.READ_ONLY).fd;
    player = await createRawPlayer();
    player.url = 'fd://' + fd;
    await player.prepare();
    const w: number = player.width;
    const h: number = player.height;
    const durMs: number = player.duration;
    return [w, h, durMs];
  } catch (e) {
    return [0, 0, 0];
  } finally {
    if (player !== undefined) {
      try { await player.release(); } catch (e2) { /* 忽略释放失败 */ }
    }
    if (fd >= 0) {
      try { fs.closeSync(fd); } catch (e3) { /* 忽略关闭失败 */ }
    }
  }
}

/** 发图预处理入口 (TDLibService/History 私有方法委托): taskpool worker 执行 (不阻塞 UI),
 *  任务派发失败 (worker 创建失败等) 降级主线程内联执行 — 行为与迁移前一致。
 *  cacheDir: 预处理产物输出目录 (调用方 AppContext.get().cacheDir)。 */
export async function preprocessPhoto(filePath: string, cacheDir: string): Promise<string> {
  const task = new taskpool.Task(preprocessPhotoTask, filePath, cacheDir);
  try {
    return await taskpool.execute(task) as string;
  } catch (e) {
    // taskpool 不可用 → 主线程内联执行 (函数自带全路径失败降级, 永不 reject)
    return await preprocessPhotoTask(filePath, cacheDir);
  }
}

/** 视频/音频元数据探测入口 (TDLibService/History 私有方法委托): taskpool worker 执行 (不阻塞
 *  UI), 任务派发失败降级主线程内联执行。 */
export async function probeVideoMeta(filePath: string): Promise<number[]> {
  const task = new taskpool.Task(probeVideoMetaTask, filePath);
  try {
    return await taskpool.execute(task) as number[];
  } catch (e) {
    return await probeVideoMetaTask(filePath);
  }
}

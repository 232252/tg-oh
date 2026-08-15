// R64-2a: 自 ui/panels/TGPhotoBubble.ets 迁入 (纯移动)
/**
 * PC 风图片消息气泡 (只含媒体主体, 不含 caption/反应/状态行 — 由父级 MediaBubble 渲染)。
 * 从 MediaBubble 图片分支抽出。
 * - 图片三级管线 (REFERENCE §4.3 / 设计 §10.1): miniThumb 占位 → 缩略图自动下载 →
 *   原图按自动下载设置门控 (canAutoDownloadFull, 对齐 History.autoDownloadMedia);
 *   点击打开查看器 (长按由父级 MessageRow 统一消息菜单接管; 原图未下时查看器内中央下载钮手动下载)
 * 遵循"先下载到本地再显示"。
 * v3 契约 §2.2: 单击照片 → MediaViewerSession.open (唯一入口; 收集当前窗口同类照片
 * 含未下载项 path='' fileId>0; 长按由父级 MessageRow 统一消息菜单接管)
 * props: msg (消息) / selectMode (多选模式: 打开查看器让位给行 onClick 切换选中) /
 *         onEditHistory (已编辑标记 → 编辑历史面板; 父级未接线时默认空函数)
 */
import { TGMessage, MessageType, createDefaultMessage, rs } from '@tgoh/core';
import { MediaStore, ImageDecodeCache, AppConfig, NetMonitor, Dialogs } from '@tgoh/core';
import { History } from '@tgoh/core';
import { MediaViewerSession, ViewerItem } from '@tgoh/video'; // R64-V3: 查看器会话迁 @tgoh/video
import { toFileUri } from '@tgoh/utils';
import { SYM_LOCK, SYM_XMARK } from '@tgoh/uicomponents';
import { fileIo as fs } from '@kit.CoreFileKit';
import { image } from '@kit.ImageKit'; // 解码级图片缓存 (F18): cachedPm 承载 fileId→PixelMap LRU 命中的解码结果

@ReusableV2
@ComponentV2
export struct TGPhotoBubble {

  @Param msg: TGMessage = createDefaultMessage(0, '', false);
  /** 多选模式: 内容点击让位给行 onClick 切换选中 */
  @Param selectMode: boolean = false;
  /** R55 fix-50: 「已编辑」标记点击 → 编辑历史面板 (chatId, messageId; 对齐
   *  MessageBubble.onEditHistory 链路 — HistoryPanel 打开 EditHistoryPanel;
   *  父级未接线时默认空函数, 标记保持纯展示) */
  @Param onEditHistory: (chatId: number, messageId: number) => void = () => {};

  /** 图片本地路径 (下载完成前为 miniThumb 占位/直链) */
  @Local mediaPath: string = '';
  /** 原图下载中 */
  @Local loading: boolean = false;
  /** 图片下载进度百分比 (0-100; -1=未知大小仅显示动画) */
  @Local downloadPct: number = -1;
  /** 下载进度监听退订函数 (aboutToRecycle 必须调用, 防复用池泄漏) */
  private unsubProgress: (() => void) | undefined = undefined;
  /** 复用过期守卫, 防止旧下载回调覆写新消息状态 */
  private loadSeq: number = 0;
  /** 原图下载失败标记 (失败后点击图片/占位重试, 见 tryLoadPhoto/build) */
  @Local originalFailed: boolean = false;
  /** 02-3: 图片解码失败标记 (Image onError: 文件损坏/格式不支持/直链加载失败;
   *  与 originalFailed(下载失败) 区分: 失败后摘除图源防复用旧图残留, 回退占位可重试) */
  @Local decodeFailed: boolean = false;
  /** W12 (E9 O1): 最近解码失败图源 fileId (onImageDecodeError 记录; decodeFailed 点击重试时
   *  据此判定需强制重下的损坏文件 — 原图/缩略图分别删缓存重下; 0=非本地图源 (data:/http 直链)
   *  不可删缓存。仅失败时写入, 不参与渲染, 故普通字段即可) */
  private failedLocalFid: number = 0;
  /** M7: 媒体 spoiler 揭示态 (false=未揭示: 模糊+锁+『点击揭示』, 点击揭示后正常显示) */
  @Local spoilerRevealed: boolean = false;
  /** spoiler 揭示状态消息级缓存 (消息身份 key → 揭示态; 滚动复用换消息后按消息恢复,
   *  不清空仅上限淘汰最旧: 同实例二次滚回原消息仍恢复, 防池化实例长期持有旧消息缓存) */
  private spoilerCache: Map<string, boolean> = new Map<string, boolean>();
  /** F18 16.4 图片解码 LRU: 当前显示图源命中 ImageDecodeCache (fileId→PixelMap, LRU 64) 的
   *  解码结果 — 命中直接渲染 PixelMap, 免每次进入视口 sourceSize 重新解码磁盘文件
   *  (千条媒体群滚动的卡顿/GC 压力源); undefined=未命中/不可缓存, 维持路径渲染 */
  @Local cachedPm: image.PixelMap | undefined = undefined;
  /** 解码回填守卫序号: mediaPath 切换/组件复用时递增, 在途 decode 完成回调按序作废,
   *  防缩略图→原图切换瞬间旧解码结果回填串图 (与 loadSeq 复用守卫同模式) */
  private decodeSeq: number = 0;
  /** R55 fix-50: 「已编辑」标记悬停高亮 (有编辑历史入口时 hover 变 accent, 提示可点击;
   *  对齐 TGBubbleStatusRow.hoverEdited 语义, 复用即复位) */
  @Local editedHover: boolean = false;
  /** 原图下载已开始标记 (进度监听收到字节即置位; 视口退出守卫: 已开始下载保留缓存预热,
   *  未开始 (排队中) 由 aboutToRecycle 取消 — REFERENCE §4.3 "离开视口取消未开始下载") */
  private fullStarted: boolean = false;

  aboutToAppear(): void {
    this.refreshForMsg();
  }

  /** 复用钩子: 父行 MessageRow @ReusableV2 复用时 aboutToAppear 不再触发,
   *  必须在此重置全部 @Local 并按新 msg 重新加载, 否则图片状态串数据 */
  aboutToReuse(): void {
    this.refreshForMsg();
  }

  /** 入缓存池: 取消未开始下载 + 作废在途下载链 + 退订进度监听 (REFERENCE §4.3③ 离开视口取消
   *  未开始下载; 已开始/已完成保留 — 缓存预热; 在途链被 loadSeq 作废后不会在离屏后继续发起
   *  原图下载, 防快速滚动时原图排队堆积) */
  aboutToRecycle(): void {
    this.cancelPendingOnExit();
    this.unsubscribeProgress();
  }

  /** 组件销毁: 同回收语义 (页面级销毁不经过回收池, 防 MediaStore 监听器泄漏 + 离屏下载残留) */
  aboutToDisappear(): void {
    this.cancelPendingOnExit();
    this.unsubscribeProgress();
  }

  /** 按当前 msg 重置全部交互态并触发加载 (aboutToAppear/aboutToReuse 共用) */
  private refreshForMsg(): void {
    this.loadSeq++;
    this.decodeSeq++;   // F18: 换消息/复用 → 在途解码回填作废 (防旧消息 PixelMap 串图)
    this.cachedPm = undefined;
    this.editedHover = false;   // R55 fix-50: 复用复位「已编辑」标记悬停态 (防旧消息悬停残留)
    // spoiler 揭示状态按消息恢复 (缓存未命中=未揭示; 会话内滚动往返不重置揭示)
    this.spoilerRevealed = this.spoilerCache.get(this.spoilerKey()) ?? false;
    // 缓存不清空: 同实例后续再次滚回旧消息仍按缓存恢复 (复用即清只保第一次往返,
    // 第二次滚动回原消息时揭示态丢失被重新遮盖); 仅超上限淘汰最旧防池化实例长期累积
    if (this.spoilerCache.size > 64) {
      const firstKey = this.spoilerCache.keys().next();
      if (!firstKey.done) this.spoilerCache.delete(firstKey.value);
    }
    this.mediaPath = '';
    this.loading = false;
    this.fullStarted = false;   // 视口退出守卫复位 (tryLoadPhoto 内亦有重置, 双保险)
    this.unsubscribeProgress();   // 复用重置时清进度订阅+百分比
    // minithumbnail 即时占位 (缩略图下载完成前不白块)
    if (this.msg.miniThumbUri.length > 0) {
      this.mediaPath = this.msg.miniThumbUri;
    }
    this.tryLoadPhoto();
    // F18: 占位图 (data: 直链) 无法解码会跳过, 缩略图/原图路径就绪后由 tryLoadPhoto 再次触发
    this.ensureCachedImage();
  }

  /** 退订下载进度监听 (幂等, 复用池生命周期守卫) */
  private unsubscribeProgress(): void {
    if (this.unsubProgress !== undefined) {
      this.unsubProgress();
      this.unsubProgress = undefined;
    }
    this.downloadPct = -1;
  }

  /** 离开视口 (回收/销毁): 取消本气泡尚未开始的原图下载 (排队中任务; 未开始 = 无本地路径且
   *  进度监听未收到字节), 并作废在途 tryLoadPhoto 链 — 缩略图完成后不得再离屏发起原图下载。
   *  已开始 (有字节) / 已完成的保留: 缓存预热, 滚动回来即清晰 (REFERENCE §4.3③ 语义);
   *  缩略图不取消: 小文件秒完且是滚动回程首帧显示, 留着即缓存。MediaStore 无单文件
   *  "未开始取消" API, 以进度字节 = 0 判定排队中 — 此时 cancel() 仅出队, 无部分字节可删。 */
  private cancelPendingOnExit(): void {
    const ref = this.msg.mediaFileRef;
    const fullFid = ref !== undefined && ref !== null ? ref.tdFileId : 0;
    this.loadSeq++;   // 作废在途链 (复用守卫): 后续 checkpoint 直接放弃
    if (fullFid > 0 && !this.fullStarted && MediaStore.getInstance().getLocalPath(fullFid).length === 0) {
      MediaStore.getInstance().cancel(fullFid).catch(() => {
        // 取消失败忽略 (TDLib 会自然结束)
      });
    }
  }

  /** 原图自动下载门控 (REFERENCE §4.3 流量门控 / 设计 §10.7; 对齐 History.autoDownloadMedia
   *  的数据与存储设置): 缩略图始终自动; 原图受 仅WiFi (蜂窝不自动) / 会话类型开关 /
   *  照片开关 / 大小阈值 约束 — 门控跳过时停留缩略图级, 查看器内中央下载钮可手动下载
   *  (手动路径不受本门控限制, 与 History 侧"仅拦截自动下载路径"语义一致)。 */
  private canAutoDownloadFull(size: number): boolean {
    const cfg = AppConfig.getInstance();
    if (cfg.autoDownloadWifiOnly) {
      if (NetMonitor.getInstance().getType() === 'cellular') return false;
    }
    const dlg = Dialogs.getInstance().getById(this.msg.dialogId);
    if (dlg !== undefined) {
      const wantScope: boolean = dlg.isChannel ? cfg.autoDownloadChannel
        : (dlg.isGroup ? cfg.autoDownloadGroup : cfg.autoDownloadPrivate);
      if (!wantScope) return false;
    }
    if (!cfg.autoDownloadPhoto) return false;
    if (cfg.autoDownloadPhotoMaxMB > 0 && size > cfg.autoDownloadPhotoMaxMB * 1024 * 1024) return false;
    return true;
  }

  /** W12: forceRedownload=true = decodeFailed 点击重试 (损坏文件强制重下, 跳过本地缓存早退;
   *  仅点击重试传入, 刷新/复用路径恒 false, 防滚动复用误删好文件) */
  private async tryLoadPhoto(forceFull: boolean = false, forceRedownload: boolean = false): Promise<void> {
    const ref = this.msg.mediaFileRef;
    this.originalFailed = false;   // 重试/复用: 复位失败标记 (置于最前, 无 ref 早退分支也复位)
    this.decodeFailed = false;   // 02-3: 同 originalFailed — 重试/复用复位解码失败标记
    if (!ref || ref.tdFileId <= 0) {
      if (this.msg.mediaUrl.length > 0) this.mediaPath = this.msg.mediaUrl;
      return;
    }
    const seq = this.loadSeq;   // 复用过期守卫
    const fullFid = ref.tdFileId;
    const store = MediaStore.getInstance();
    this.fullStarted = false;   // 视口退出守卫重置 (重试时重新跟踪)
    // 原图已本地缓存: 直接显示 (门控只管"是否发起下载", 已缓存的不受限; 免缩略图/进度订阅)
    const fullLocalPath = store.getLocalPath(fullFid);
    if (fullLocalPath.length > 0) {
      if (forceRedownload && this.failedLocalFid === fullFid) {
        // W12 (E9 O1): decodeFailed 重试且失败图源=原图 = 本地原图文件损坏 — 不能复用损坏路径。
        // MediaStore.download 幂等缓存命中: fs.accessSync 只验存在不验内容, 损坏文件直返同路径
        // → 缩略图+失败态死循环, 永远进不了查看器。最小方案: 调用前删缓存记录再走统一下载链 —
        // removeFile 同步清 paths 记录 + TDLib deleteFile 清本地缓存 + ImageDecodeCache.invalidate
        // (损坏 PixelMap 一并失效), 删除后落回下方分级下载链 (缩略图 → 原图) 强制重新下载
        this.loading = true;   // 删除期间占位图仍在, 先给进度反馈 (防"点了没反应")
        await store.removeFile(fullFid).catch(() => {
          // removeFile 内部 paths 记录已同步删除 (仅 TDLib deleteFile 可能失败), download 仍走新任务
        });
        if (seq !== this.loadSeq) return;   // 复用守卫: 删除期间被回收/换消息 → 放弃重下
      } else {
        this.mediaPath = fullLocalPath;
        this.loading = false;
        this.ensureCachedImage();   // F18: 原图路径就绪 → 解码缓存查询/回填
        return;
      }
    }
    // 原图自动下载门控 (对齐 History.autoDownloadMedia): 设置关闭/仅WiFi(蜂窝)/会话类型开关/
    // 大小阈值 → 停留缩略图级 (缩略图始终自动); forceFull (点击重试/路径失效 = 用户显式意图)
    // 绕过门控 — 手动路径不受自动下载设置限制
    const fullAllowed: boolean = forceFull || this.canAutoDownloadFull(ref.size);
    this.loading = true;
    // 订阅原图下载进度 (缩略图阶段不显示百分比, 原图开始后显示; 门控跳过时无需订阅)
    if (fullAllowed) {
      const sub = store.onDownloadProgress(fullFid, (d: number, s: number) => {
        if (seq !== this.loadSeq) return;
        if (d > 0) this.fullStarted = true;   // 有字节 = 已开始 (视口退出保留在途下载)
        this.downloadPct = s > 0 ? Math.min(100, Math.round((d / s) * 100)) : -1;
      });
      this.unsubProgress = sub;
    }
    // 分级下载: 先缩略图 (小图秒开), 再原图 (priority 16 = 显式打开原图档, 查看器/放大即清晰)
    // 优先级对齐 REFERENCE §4.3 / 设计 §7.1: 可见区缩略图 8, 显式原图 16
    try {
      if (this.msg.thumbFileId > 0 && this.msg.thumbFileId !== fullFid) {
        try {
          // W12: 缩略图损坏 (decodeFailed 时失败图源=缩略图) → 删缓存强制重下 (同原图语义,
          // 防缩略图反复命中损坏缓存 → miniThumb 占位振荡, E9 O3 评估项一并闭环)
          if (forceRedownload && this.failedLocalFid === this.msg.thumbFileId) {
            await store.removeFile(this.msg.thumbFileId).catch(() => {});
            if (seq !== this.loadSeq) return;
          }
          const t = await store.download(this.msg.thumbFileId, 8);
          if (seq !== this.loadSeq) return;
          if (t.length > 0) {
            this.mediaPath = t;
            this.ensureCachedImage();   // F18: 缩略图路径就绪 → 解码缓存查询/回填
          }
        } catch (e) {
          // 缩略图失败不阻断原图下载 (分级下载断链: 否则图片永久停留在模糊占位)
        }
      }
      if (!fullAllowed) {
        // 门控跳过原图: 停留缩略图级 (不置失败标记 — 非下载失败; 查看器内中央下载钮手动下载)
        if (seq === this.loadSeq) {
          this.loading = false;
          this.unsubscribeProgress();
        }
        return;
      }
      const p = await store.download(fullFid, 16);
      if (seq === this.loadSeq && p.length > 0) {
        this.mediaPath = p;
        this.ensureCachedImage();   // F18: 原图路径就绪 → 解码缓存查询/回填 (替换缩略图缓存键)
      }
      // 空路径视为失败 (与 catch 同款标记): 点击图片可重试
      if (seq === this.loadSeq && p.length === 0) this.originalFailed = true;
      // 完成即退订 (seq 守卫: 复用后旧下载完成不得退掉新消息的进度订阅)
      if (seq === this.loadSeq) this.unsubscribeProgress();
      // loading 复位移到原图下载完成之后 (失败走 catch 同款守卫): 遮罩/转圈需覆盖原图下载主耗时阶段,
      // 提前复位会导致主耗时阶段无进度反馈
      if (seq === this.loadSeq) this.loading = false;
    } catch (e) {
      // seq 守卫: 复用后旧下载失败不得退掉新消息的进度订阅
      if (seq === this.loadSeq) {
        this.loading = false;
        this.unsubscribeProgress();
        this.originalFailed = true;   // 原图下载失败: 点击图片重试
      }
    }
  }

  /** 02-3: Image 解码失败兜底 (文件损坏/格式不支持/直链加载失败):
   *  标记失败 + 摘除失败图源 (防复用池中旧图残留, 本行 Image 即被移除),
   *  回退最稳占位: 已下载缩略图(≠失败图源, 防同文件循环重渲) → miniThumb → 空(文字占位+重试按钮) */
  private onImageDecodeError(): void {
    this.decodeFailed = true;
    const cur = this.mediaPath;
    // W12: 按显示图源与本地路径逐项精确匹配失败 fileId (损坏文件强制重下判定用;
    // data:/http 直链非本地文件, 不可删缓存 → 0; 用路径相等而非 currentFid(),
    // 防 paths 记录恰被外部清理时误判失败图源为缩略图)
    let failedFid: number = 0;
    if (!cur.startsWith('data:') && !cur.startsWith('http://') && !cur.startsWith('https://')) {
      const ref = this.msg.mediaFileRef;
      const full = ref !== undefined && ref !== null ? ref.tdFileId : 0;
      const store = MediaStore.getInstance();
      if (full > 0 && store.getLocalPath(full) === cur) failedFid = full;
      else if (this.msg.thumbFileId > 0 && store.getLocalPath(this.msg.thumbFileId) === cur) failedFid = this.msg.thumbFileId;
    }
    this.failedLocalFid = failedFid;
    let fallback = '';
    if (this.msg.thumbFileId > 0) {
      const tp = MediaStore.getInstance().getLocalPath(this.msg.thumbFileId);
      if (tp.length > 0 && tp !== cur) fallback = tp;
    }
    if (fallback.length === 0 && this.msg.miniThumbUri.length > 0 && this.msg.miniThumbUri !== cur) {
      fallback = this.msg.miniThumbUri;
    }
    this.mediaPath = fallback;
    // F18: 图源摘除后缓存图一并摘除 (防旧缓存图与回退缩略图双图源残留), 回退路径可缓存则重新起链
    this.cachedPm = undefined;
    this.ensureCachedImage();
  }

  /**
   * F18 16.4 图片解码 LRU 接线: 当前显示图源查 ImageDecodeCache (fileId→PixelMap LRU 64)
   * — 命中直接回填 PixelMap 渲染 (免每次进视口 sourceSize 解码磁盘); 未命中异步 decode
   * (解码尺寸 = 显示预算 2x, 与旧 sourceSize 840 一致) 后回填, 失败不缓存维持路径渲染。
   * 守卫: decodeSeq 在 mediaPath 切换/复用/解码失败时递增, 在途解码完成按序作废,
   * 防缩略图→原图切换瞬间旧结果回填串图。data:/http(s) 直链 (miniThumb 占位) 不可本地解码, 跳过。
   */
  private async ensureCachedImage(): Promise<void> {
    const seq = ++this.decodeSeq;
    const fid = this.currentFid();
    if (fid <= 0) {
      this.cachedPm = undefined;
      return;
    }
    const cache = ImageDecodeCache.getInstance();
    const hit = cache.get(fid);
    if (hit !== undefined) {
      this.cachedPm = hit;
      return;
    }
    const path = this.mediaPath;
    if (path.length === 0 || path.startsWith('data:') || path.startsWith('http://') || path.startsWith('https://')) {
      this.cachedPm = undefined;
      return;
    }
    const pm = await cache.decode(path, fid, 420);   // 解码预算 840×840 (2x 显示上限, 对齐旧 sourceSize)
    if (seq !== this.decodeSeq) return;   // 期间已切换图源/复用: 丢弃旧解码结果
    this.cachedPm = pm;
  }

  /** 当前 mediaPath 对应的 TDLib fileId (解码缓存键, 内容寻址: 同 fileId 恒同内容):
   *  显示的是原图路径 → 原图 tdFileId; 否则缩略图路径/未知 → thumbFileId; 0=无缓存键 */
  private currentFid(): number {
    const ref = this.msg.mediaFileRef;
    const full = ref !== undefined && ref !== null ? ref.tdFileId : 0;
    if (full > 0) {
      const fullPath = MediaStore.getInstance().getLocalPath(full);
      if (fullPath.length > 0 && fullPath === this.mediaPath) return full;
    }
    return this.msg.thumbFileId > 0 ? this.msg.thumbFileId : 0;
  }

  /** 渲染图源: 缓存命中 → PixelMap (免解码); 未命中 → 本地路径 (toFileUri 规范 URI, 同旧行为) */
  private imageSrc(): image.PixelMap | string {
    return this.cachedPm !== undefined ? this.cachedPm : toFileUri(this.mediaPath);
  }

  /** M8: 取消原图下载 (MediaStore.cancel: 队列移除 + TDLib 停止; 在途承诺落定 ERR_CANCELLED
   *  后 tryLoadPhoto catch 静默回占位/重试态 — 点击图片可重新下载) */
  private cancelDownload(): void {
    const ref = this.msg.mediaFileRef;
    if (!ref || ref.tdFileId <= 0) return;
    MediaStore.getInstance().cancel(ref.tdFileId).catch(() => {
      // 取消失败忽略 (TDLib 会自然结束)
    });
  }

  /** 查看器打开前预下载相邻照片 (当前项前后各 1 项): priority 4 预取档入队 MediaStore
   *  (设计 §7.1: 4=预取可见区 ±N 条; 低于气泡 8/16, 队列自调度), 幂等去重
   *  (已完成/在途自动合并), 预热失败静默 — 不影响查看器打开 */
  private preloadNeighbors(): void {
    const msgs = History.getInstance().getMessages();
    let idx = -1;
    for (let i = 0; i < msgs.length; i++) {
      if (msgs[i].id === this.msg.id) {
        idx = i;
        break;
      }
    }
    if (idx < 0) return;
    const curFid = this.msg.mediaFileRef ? this.msg.mediaFileRef.tdFileId : 0;
    // 前向扫描最近照片 (与查看器导航集合同类型; 跳过无文件/当前文件 — 当前图必已本地)
    for (let i = idx - 1; i >= 0; i--) {
      const m = msgs[i];
      if (m.mediaType !== MessageType.Photo) continue;
      const fid = m.mediaFileRef ? m.mediaFileRef.tdFileId : 0;
      if (fid <= 0 || fid === curFid) continue;
      MediaStore.getInstance().download(fid, 4).catch(() => {
        // 预热失败静默 (气泡自身已有独立下载链路)
      });
      break;
    }
    // 后向扫描最近照片: 同前向
    for (let i = idx + 1; i < msgs.length; i++) {
      const m = msgs[i];
      if (m.mediaType !== MessageType.Photo) continue;
      const fid = m.mediaFileRef ? m.mediaFileRef.tdFileId : 0;
      if (fid <= 0 || fid === curFid) continue;
      MediaStore.getInstance().download(fid, 4).catch(() => {
        // 预热失败静默 (气泡自身已有独立下载链路)
      });
      break;
    }
  }

  /** v3 契约 §2.2 / UI §4.4: 单击照片 → MediaViewerSession.open (唯一入口)。
   *  收集当前窗口 (History 已加载消息) 同类媒体 (photo), 含未下载项 (path='' + fileId>0,
   *  契约 §2.2: 未下载媒体必须进导航列表, 查看器内中央下载钮手动下载; 旧 openViewerAt
   *  只收 getLocalPath 非空, 未下载左右翻会丢 — 本处补齐);
   *  index=点击项。直链兜底: 无文件引用 (fileId=0) 但 mediaUrl 非空 → path=URL 打开;
   *  path==='' && fileId===0 的项不入集合 (Session.open 校验任一非法项即整体拒开,
   *  不能放单条脏数据进去)。chatId 群/频道为负, 只拒 0 (v2 红线, 不写 <=0/>0 比较)。 */
  private openViewer(): void {
    const store = MediaStore.getInstance();
    const msgs = History.getInstance().getMessages();
    const items: ViewerItem[] = [];
    let myIndex: number = -1;
    for (const m of msgs) {
      if (m.mediaType !== MessageType.Photo) continue;
      const ref = m.mediaFileRef;
      const fid: number = ref !== undefined && ref !== null ? ref.tdFileId : 0;
      let p: string = fid > 0 ? store.getLocalPath(fid) : '';
      if (p.length === 0 && m.mediaUrl.length > 0) p = m.mediaUrl;   // 直链兜底 (无文件引用)
      if (p.length === 0 && fid === 0) continue;   // 无本地文件且无远端引用: 不入集合
      items.push({
        kind: 'photo',
        path: p,
        fileId: fid,
        messageId: m.id,
        chatId: m.dialogId,
        width: m.mediaWidth,
        height: m.mediaHeight,
        caption: m.mediaCaption,
        mime: m.mediaMimeType,
        size: m.mediaSize,
        spoiler: m.mediaSpoiler ?? false,
        stickerFormat: ''
      });
      if (m.id === this.msg.id) myIndex = items.length - 1;
    }
    if (myIndex < 0) {
      // 点击项不在集合 (防御分支; 本气泡渲染即有图源, 正常不可达): 置首补入, index=0
      const ref = this.msg.mediaFileRef;
      const fid: number = ref !== undefined && ref !== null ? ref.tdFileId : 0;
      items.unshift({
        kind: 'photo',
        path: this.mediaPath,
        fileId: fid,
        messageId: this.msg.id,
        chatId: this.msg.dialogId,
        width: this.msg.mediaWidth,
        height: this.msg.mediaHeight,
        caption: this.msg.mediaCaption,
        mime: this.msg.mediaMimeType,
        size: this.msg.mediaSize,
        spoiler: this.msg.mediaSpoiler ?? false,
        stickerFormat: ''
      });
      myIndex = 0;
    }
    MediaViewerSession.getInstance().open({
      items: items,
      index: myIndex,
      chatId: this.msg.dialogId,
      messageId: this.msg.id,
      source: 'history'
    });
  }

  /** 媒体宽高比 (无尺寸信息时按 16:9 兜底, 同 MediaBubble.videoAspect) */
  private mediaAspect(): number {
    const w = this.msg.mediaWidth;
    const h = this.msg.mediaHeight;
    if (w > 0 && h > 0) return w / h;
    return 16 / 9;
  }

  /** 本地缓存路径存在性校验: 沙箱清理/应用升级后已下载文件可能被移除,
   *   Image 静默加载失败仅回退占位 — 打开查看器前必须确认文件仍在,
   *   失效则重新下载。data:/http(s) 直链非本地文件, 跳过校验 (内嵌占位/远程直链可正常打开)。 */
  private isLocalPathValid(): boolean {
    const p = this.mediaPath;
    if (p.startsWith('data:') || p.startsWith('http://') || p.startsWith('https://')) {
      return true;
    }
    try {
      // 官方语义: fs.accessSync(path) 同步校验沙箱路径存在/可访问 (不存在或无权限返回
      // false, 非法参数等场景抛错) — 与 MediaStore 同款语义, 故布尔直返 + try/catch
      // (本处已包) 双保险; 轻量判定优于 statSync 取元数据
      return fs.accessSync(p);
    } catch (e) {
      return false;   // 路径非法/不可读 → 视为失效
    }
  }

  /** spoiler 缓存键 (消息身份; 同消息复用直接命中, 换消息自然失效) */
  private spoilerKey(): string {
    return this.msg.dialogId + '|' + this.msg.id;
  }

  /** M7: 媒体 spoiler 遮盖中 (消息带 spoiler 标志且本实例未揭示; ?? false 兼容解析未落地) */
  private isSpoilerCovered(): boolean {
    return (this.msg.mediaSpoiler ?? false) && !this.spoilerRevealed;
  }

  /** R55 fix-50: 消息是否编辑过 — 服务端 edit_date 派生 (isEdited 兜底 editDate;
   *  "有编辑时间/快照"语义由消息级编辑字段覆盖: 本进程观察到编辑经
   *  updateMessageEdited 已回写消息, EditHistoryStore 快照仅面板展示用, 不作显示条件) */
  private showEditedMark(): boolean {
    return this.msg.isEdited || this.msg.editDate > 0;
  }

  /** M7: 点击揭示 spoiler (只揭示不遮盖回退, tdesktop 语义; 消息级缓存保持滚动往返) */
  private revealSpoiler(): void {
    if (this.selectMode) return;   // 多选模式: 揭示让位给行 onClick 切换选中
    this.spoilerRevealed = true;
    this.spoilerCache.set(this.spoilerKey(), true);
  }

  build() {
    if (this.mediaPath.length > 0) {
      // 缩略图/已就绪图优先渲染: miniThumb 即时占位不被转圈覆盖 (消除转圈盖住占位 → 看似加载不出),
      // 原图下载中时在图上叠加半透明进度层 (仅当无任何占位图时才单独显示转圈, 见下方分支)
      Stack({ alignContent: Alignment.Center }) {
        // F18: 图源优先缓存 PixelMap (imageSrc: 命中 cachedPm 免 sourceSize 重复解码;
        // sourceSize 仅对路径/资源源生效, PixelMap 已解码不受影响, 保留无副作用)
        Image(this.imageSrc())
          .width('100%')
          .constraintSize({ maxWidth: 430, maxHeight: '60%' })
          .aspectRatio(this.mediaAspect())
          .objectFit(ImageFit.Contain)
          .borderRadius(6)
          // 按显示尺寸降采样解码 (媒体上限 430vp 对齐 tdesktop maxMediaSize, 2x DPI → 840px 预算),
          // 避免原图整张进内存; maxHeight '60%' 防超长媒体撑满整屏
          .sourceSize({ width: 840, height: 840 })
          // M7: spoiler 未揭示时高斯模糊遮盖 (blur(0)=不模糊, 揭示后正常显示)
          .blur(this.isSpoilerCovered() ? 24 : 0)
          // 02-3: 图片解码失败 (文件损坏/格式不支持/直链加载失败) → 摘除失败图源防复用旧图残留,
          // 回退缩略图/miniThumb 占位 (同 GifGrid.ets:416 markThumbFailed 兜底范式)
          .onError(() => {
            this.onImageDecodeError();
          })
        if (this.loading) {
          // 原图下载中: 半透明遮罩 + 进度 + 取消按钮 (缩略图内容仍可见)
          Row({ space: 8 }) {
            LoadingProgress().width(20).height(20).color($r('app.color.pc_accent'))
            Text(this.downloadPct >= 0 ? rs('downloading', '下载中 ') + this.downloadPct + '%' : rs('downloading_dots', '下载中…'))
              .fontSize(12)
              .fontColor($r('app.color.pc_text_secondary'))
            // M8: 取消下载圆形按钮 (点击调 MediaStore.cancel, 在途承诺落定后静默回占位/重试态;
            // 多选模式不渲染 — TapGesture 不冒泡, 保留按钮会吞掉行 onClick 切换选中, 渲染层隔离)
            if (!this.selectMode) {
              Row() {
                SymbolGlyph(SYM_XMARK).fontSize(12).fontColor([$r('app.color.pc_text_secondary')])
              }
              .width(24)
              .height(24)
              .justifyContent(FlexAlign.Center)
              .borderRadius(12)
              .backgroundColor($r('app.color.pc_hover'))
              .gesture(TapGesture().onAction(() => {
                // 手势消费点击 (不冒泡到外层 Stack onClick 打开查看器/重试)
                this.cancelDownload();
              }))
              .accessibilityText(rs('cancel_download', '取消下载'))
            }
          }
          .padding(12)
          .backgroundColor('#40000000')
          .borderRadius(6)
        }
        // M7: 媒体 spoiler 遮罩 (锁 + 『点击揭示』; 点击由外层 Stack onClick 揭示, 不打开查看器;
        // 加载中不渲染提示 — 进度/取消按钮需保持可达, 此时图片模糊遮盖已生效;
        // 多选模式不渲染 (同视频/相册范式): TapGesture 不冒泡, 提示层会盖住内容且吞掉行 onClick)
        if (this.isSpoilerCovered() && !this.loading && !this.selectMode) {
          Column({ space: 8 }) {
            SymbolGlyph(SYM_LOCK)
              .fontSize(24)
              .fontColor([Color.White])
            Text(rs('click_to_reveal', '点击揭示'))
              .fontSize(13)
              .fontColor(Color.White)
          }
          .padding({ left: 24, right: 24, top: 14, bottom: 14 })
          .backgroundColor($r('app.color.pc_overlay'))
          .borderRadius(16)
          .accessibilityText(rs('click_to_reveal', '点击揭示'))
        }
        // R55 fix-50: 「已编辑」标记 = 编辑历史入口 (消息编辑过时显示; 点击打开
        // EditHistoryPanel, 对齐 MessageBubble onEditHistoryClick 链路 → onEditHistory
        // (dialogId, id) → HistoryPanel 路由; TapGesture 消费点击 (不冒泡到外层 Stack
        // onClick 打开查看器 — 同取消下载按钮模式); 多选模式不渲染, 让位行 onClick 切换选中)
        if (this.showEditedMark() && !this.selectMode) {
          Text(rs('scheduled_edited', '已编辑 '))
            .fontSize(11)
            .fontColor(this.editedHover ? $r('app.color.pc_accent') : Color.White)
            .padding({ left: 8, right: 8, top: 3, bottom: 3 })
            .borderRadius(8)
            .backgroundColor($r('app.color.pc_overlay'))
            .position({ x: 0, y: '100%' })   // R6-5: align(BottomStart) 不生效, markAnchor 左下锚定
            .markAnchor({ x: 0, y: '100%' })
            .offset({ x: 8, y: -8 })
            .onHover((h: boolean): void => { this.editedHover = h; })
            .gesture(TapGesture().onAction(() => {
              this.onEditHistory(this.msg.dialogId, this.msg.id);
            }))
            .accessibilityText(rs('scheduled_edited', '已编辑 '))
        }
      }
      .borderRadius(6)
      .onClick(() => {
        if (this.selectMode) return;   // 多选模式: 打开查看器让位给切换选中
        if (this.isSpoilerCovered()) {
          this.revealSpoiler();   // M7: spoiler 未揭示: 点击揭示 (不打开查看器/不重试下载)
          return;
        }
        if (this.originalFailed || this.decodeFailed) {
          // W12: 解码失败重试 → forceRedownload (损坏原图删缓存强制重下, 见 tryLoadPhoto)
          this.tryLoadPhoto(true, this.decodeFailed);   // forceFull 绕过门控 = 用户显式意图
          return;
        }
        if (!this.isLocalPathValid()) {
          // 本地缓存路径失效 (沙箱清理/应用升级后文件被移除): 重新下载, 成功后再打开
          this.tryLoadPhoto(true);
          return;
        }
        this.preloadNeighbors();   // 查看器打开前预热相邻照片 (±1, 低优先级后台, 队列自调度)
        // v3 契约 §2.2: 直连 MediaViewerSession.open (收集当前窗口同类照片含未下载项,
        // index=点击项; 不再经 onOpenViewer 回调 → HistoryPanel viewerPath 旧链, 由 W5 清理)
        this.openViewer();
      })
      // 长按由父级 MessageRow 行级手势接管 → 统一消息菜单 (回复/转发/删除/复制/分享等)
    } else if (this.loading) {
      // 无任何占位 (无 miniThumb/缩略图) 且下载中: 转圈 + 取消兜底
      Row({ space: 8 }) {
        LoadingProgress().width(20).height(20).color($r('app.color.pc_accent'))
        Text(this.downloadPct >= 0 ? rs('downloading', '下载中 ') + this.downloadPct + '%' : rs('downloading_dots', '下载中…'))
          .fontSize(12)
          .fontColor($r('app.color.pc_text_secondary'))
        // M8: 取消下载圆形按钮 (同有占位分支; 多选模式不渲染, 理由同上)
        if (!this.selectMode) {
          Row() {
            SymbolGlyph(SYM_XMARK).fontSize(12).fontColor([$r('app.color.pc_text_secondary')])
          }
          .width(24)
          .height(24)
          .justifyContent(FlexAlign.Center)
          .borderRadius(12)
          .backgroundColor($r('app.color.pc_hover'))
          .gesture(TapGesture().onAction(() => {
            // 手势消费点击 (不冒泡到外层 Stack onClick 打开查看器/重试)
            this.cancelDownload();
          }))
          .accessibilityText(rs('cancel_download', '取消下载'))
        }
      }
      .padding(12)
    } else {
      // 无任何可用图源 (无 miniThumb/缩略图/直链 或全部图源解码失败): 文字占位;
      // 下载失败/解码失败均显示重试提示 (02-3), 点击重试走 tryLoadPhoto
      Column({ space: 6 }) {
        Text(rs('photo_placeholder', '[图片]')).fontSize(12).fontColor($r('app.color.pc_text_secondary'))
        if (this.originalFailed || this.decodeFailed) {
          Text(rs('photo_load_failed_retry', '加载失败，点击重试'))
            .fontSize(11)
            .fontColor($r('app.color.pc_text_hint'))
        }
      }
      .padding(20)
      .onClick(() => {
        if (this.selectMode) return;   // 多选模式: 重试让位给切换选中
        if (this.originalFailed || this.decodeFailed) {
          // W12: 解码失败重试 → forceRedownload (同有图分支, 损坏文件强制重下)
          this.tryLoadPhoto(true, this.decodeFailed);   // forceFull 绕过门控
        }
      })
    }
  }
}

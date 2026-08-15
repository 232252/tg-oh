import { TGMessage, formatFileSize, rs } from '@tgoh/core';
import { History } from '@tgoh/core';
import { MediaStore } from '@tgoh/core';

/**
 * MediaViewer 纯逻辑控制器 (S2 第三批拆分: MediaViewer.ets 仅保留 UI/@State 相关逻辑)。
 *
 * 设计 (实例 + 构造注入):
 * - 构造时注入调用方一次性传入、查看器生命周期内不变的固定上下文 (path/isVideo/paths/
 *   stickerFormats); 这些是普通 struct 字段, 调用方在 aboutToAppear 前赋值完成, 故宿主
 *   必须在 aboutToAppear 内重建本控制器 (字段初始化时机拿不到调用方传入值, 见 MediaViewer.aboutToAppear)
 * - 可变的 @State 值 (curIndex/zoomScale/rotation/speedIdx/docName...) 一律经方法参数传入,
 *   本类不持有任何 UI 状态、不触发 UI 更新, 无组件/弹窗依赖
 * - 全部方法为纯计算 (数据查表也算纯逻辑, 不含 toast/播放器/surface 副作用),
 *   迁移仅搬移代码, 逻辑与 MediaViewer 原实现逐字节等价
 */
/** B3: 平移夹取结果 (显式类型, 防 ArkTS 对象字面量隐式类型) */
export interface PanClampPos {
  x: number;
  y: number;
}

export class MediaViewerController {
  private readonly path: string;
  private readonly isVideo: boolean;
  /** 媒体导航列表 (当前会话媒体路径, 左右切换; 未下载项 path='' 亦在列 — 契约 §2.2 未下载项进列表; 导航期只读, 变更走宿主) */
  private readonly paths: string[];
  /** 媒体导航列表每项对应的贴纸格式 (与 paths 平行; 'gif'|'webm'|'tgs'|'webp'|'';
   *  缺省 [] = 仅按扩展名判定, 与旧调用方行为一致) */
  private readonly stickerFormats: string[];
  /** 视频倍速循环列表 (0.5x~3x 七档, API 26 全量支持; 自 MediaViewer 迁入, 避免双份定义) */
  private static readonly SPEEDS: number[] = [1, 1.25, 1.75, 2, 3, 0.5, 0.75];
  /** R52-P2: curMediaMsg 按 curIndex 记忆化 (反查结果会话内恒定: paths 为固定快照、History 只增且
   *  首匹配不变; 控制器在 aboutToAppear 重建, 缓存随查看器会话自然失效; 与 MediaViewer
   *  spoilerCacheIdx/imgAspectCacheIdx 同范式, 防 imgInfoText/curShowingThumb 60Hz build 每帧全表扫描) */
  private imgMsgCacheIdx: number = -1;
  private imgMsgCacheVal: TGMessage | undefined = undefined;
  /** R52-P2: curIsThumb 按 curIndex 记忆化 (同上范式; 缩略图判定依赖同一份恒定数据) */
  private imgThumbCacheIdx: number = -1;
  private imgThumbCacheVal: boolean = false;

  constructor(path: string, isVideo: boolean, paths: string[], stickerFormats: string[]) {
    this.path = path;
    this.isVideo = isVideo;
    this.paths = paths;
    this.stickerFormats = stickerFormats;
  }

  /** 当前显示路径 (路径列表优先, 单图回退 path) */
  curPath(curIndex: number): string {
    if (this.paths.length > 0 && curIndex >= 0 && curIndex < this.paths.length) {
      return this.paths[curIndex];
    }
    return this.path;
  }

  /** 当前媒体是否 GIF (循环播放判定): 扩展名 .gif 或调用方传入的 stickerFormats 含 'gif'。
   *  远端 GIFv (messageAnimation 以 .mp4 存储) 无路径级扩展名信号 → stickerFormat 经 v3 链
   *  透传: 调用方填 ViewerItem.stickerFormat → MediaViewerSession.items → MainWindow 映射 →
   *  MediaViewer @Param stickerFormats → 本构造参数 (契约 §2.2 ViewerItem 合同 / §2.3 GIF 判定);
   *  缺省 [] 时回退纯扩展名判定 (旧行为)。 */
  isGifMedia(curIndex: number): boolean {
    const p = this.curPath(curIndex);
    if (p.toLowerCase().endsWith('.gif')) return true;
    if (curIndex >= 0 && curIndex < this.stickerFormats.length) {
      return this.stickerFormats[curIndex] === 'gif';
    }
    return false;
  }

  /** N-12 PC_03: 当前图片消息 (按显示路径在会话消息中反查 — 先原图路径后缩略图路径;
   *  路径匹配不依赖 msgIds: 缩略图路径首项 (调用方未收集消息上下文, msgIds=0) 也能命中;
   *  无匹配返回 undefined (非会话媒体/旧调用方不显示图片信息)。
   *  R52-P2: 结果按 curIndex 记忆化 (见 imgMsgCacheIdx), 命中 O(1) 不再全表扫描 History */
  curMediaMsg(curIndex: number): TGMessage | undefined {
    if (this.imgMsgCacheIdx === curIndex) return this.imgMsgCacheVal;
    const p = this.curPath(curIndex);
    let found: TGMessage | undefined = undefined;
    for (const m of History.getInstance().getMessages()) {
      if (m.mediaFileRef && m.mediaFileRef.tdFileId > 0 &&
        MediaStore.getInstance().getLocalPath(m.mediaFileRef.tdFileId) === p) {
        found = m;
        break;
      }
    }
    if (found === undefined) {
      for (const m of History.getInstance().getMessages()) {
        if (m.thumbFileId > 0 && MediaStore.getInstance().getLocalPath(m.thumbFileId) === p) {
          found = m;
          break;
        }
      }
    }
    this.imgMsgCacheIdx = curIndex;
    this.imgMsgCacheVal = found;
    return found;
  }

  /** N-12 PC_03: 当前显示路径是否为缩略图 (命中缩略图路径 = 非原图; 命中原图路径即非缩略图)。
   *  R52-P2: 结果按 curIndex 记忆化 (见 imgThumbCacheIdx), 命中 O(1) 不再全表扫描 History */
  curIsThumb(curIndex: number): boolean {
    if (this.imgThumbCacheIdx === curIndex) return this.imgThumbCacheVal;
    const p = this.curPath(curIndex);
    let isThumb: boolean = false;
    for (const m of History.getInstance().getMessages()) {
      if (m.thumbFileId > 0 && MediaStore.getInstance().getLocalPath(m.thumbFileId) === p) {
        isThumb = true;
        break;
      }
      if (m.mediaFileRef && m.mediaFileRef.tdFileId > 0 &&
        MediaStore.getInstance().getLocalPath(m.mediaFileRef.tdFileId) === p) {
        break;
      }
    }
    this.imgThumbCacheIdx = curIndex;
    this.imgThumbCacheVal = isThumb;
    return isThumb;
  }

  /** N-12 PC_03: 图片信息文案 "宽 × 高 · 大小", 非原图追加 "· 缩略图"; 尺寸缺失返回空串不显示。
   *  B3: displayIsThumb 可选覆盖 — 查看器中央下载完成后显示已升级为原图, 由调用方传
   *  curShowingThumb() 判定 (默认 undefined 仍走路径反查, 旧调用方行为不变) */
  imgInfoText(curIndex: number, displayIsThumb?: boolean): string {
    const m = this.curMediaMsg(curIndex);
    if (m === undefined || m.mediaWidth <= 0 || m.mediaHeight <= 0) {
      return '';
    }
    let text = m.mediaWidth + ' × ' + m.mediaHeight;
    if (m.mediaSize > 0) {
      text += ' · ' + formatFileSize(m.mediaSize);
    }
    const isThumb: boolean = displayIsThumb !== undefined ? displayIsThumb : this.curIsThumb(curIndex);
    if (isThumb) {
      text += ' · ' + rs('viewer_thumb_suffix', '缩略图');
    }
    return text;
  }

  /** 倍速标签: 1x 显示 "倍速", 其它显示具体倍率 */
  speedLabel(speedIdx: number): string {
    const sp: number = MediaViewerController.SPEEDS[speedIdx];
    return sp === 1 ? rs('voice_speed', '倍速') : (sp + 'x');
  }

  /** 倍速循环下一档索引 (build 内 onSpeedClick 用; 与 SPEEDS 七档循环同序) */
  nextSpeedIdx(speedIdx: number): number {
    return (speedIdx + 1) % MediaViewerController.SPEEDS.length;
  }

  /** 倍速档位取值 (build 内 setSpeed 用; SPEEDS 已下沉, 宿主不再持有该表) */
  speedAt(speedIdx: number): number {
    return MediaViewerController.SPEEDS[speedIdx];
  }

  /** 由路径扩展名推断 MIME (系统分享面板用) */
  mimeOf(p: string): string {
    const ext = p.substring(p.lastIndexOf('.') + 1).toLowerCase();
    if (ext === 'png') return 'image/png';
    if (ext === 'gif') return 'image/gif';
    if (ext === 'webp') return 'image/webp';
    if (ext === 'bmp') return 'image/bmp';
    if (this.isVideo) return 'video/mp4';
    return 'image/jpeg';
  }

  /** 文档显示名 (优先调用方 mediaFileName, 缺省用本地路径末段; Ctrl+S 保存用) */
  displayDocName(docName: string, curIndex: number): string {
    if (docName.length > 0) return docName;
    const p = this.curPath(curIndex);
    const slash = p.lastIndexOf('/');
    return slash >= 0 ? p.substring(slash + 1) : p;
  }

  /** 保存目标文件名 (保存当前媒体的纯计算部分: 文档带原始文件名, 图片/视频用路径末段 →
   *  空串 = FileSaver 用路径默认名; 与 saveCurrentMedia 原三元判定等价) */
  saveTargetName(isDocument: boolean, docName: string, curIndex: number): string {
    if (!isDocument) return '';
    return this.displayDocName(docName, curIndex);
  }

  /** 当前缩放百分比文案 (如 '125%') */
  zoomLabel(zoomScale: number): string {
    return Math.round(zoomScale * 100) + '%';
  }

  /** 缩放范围夹取 (0.2x-4x; 捏合手势换算, 与 zoomByWheel 同界同约束) */
  clampZoom(s: number): number {
    return s > 4 ? 4 : (s < 0.2 ? 0.2 : s);
  }

  /** 轮滚缩放换算 (0.2x-4x 同界; step>0 放大 1.1x, 否则 0.9x) */
  zoomByWheel(cur: number, step: number): number {
    return Math.max(0.2, Math.min(4, cur * (step > 0 ? 1.1 : 0.9)));
  }

  /** B3: 放大后平移夹取 — 平移不超出图片边界 (视口始终落在图内)。
   *  按 objectFit=Contain 计算缩放后图片显示尺寸: aspect 为图片宽高比
   *  (调用方已计入旋转: 90/270 交换宽高); 未放大/视口尺寸未知 → 返回 (0,0)。 */
  clampPan(panX: number, panY: number, zoomScale: number, viewW: number, viewH: number, aspect: number): PanClampPos {
    const a: number = aspect > 0 ? aspect : 1;
    let fitW = viewW;
    let fitH = viewH;
    if (viewW > 0 && viewH > 0) {
      const viewA: number = viewW / viewH;
      if (a >= viewA) {
        fitW = viewW;
        fitH = viewW / a;
      } else {
        fitH = viewH;
        fitW = viewH * a;
      }
    }
    const sW: number = fitW * zoomScale;
    const sH: number = fitH * zoomScale;
    // 缩放后图片小于视口的方向不允许平移 (mx/my=0), 图片保持居中
    const mx: number = sW > viewW ? (sW - viewW) / 2 : 0;
    const my: number = sH > viewH ? (sH - viewH) / 2 : 0;
    const x: number = panX > mx ? mx : (panX < -mx ? -mx : panX);
    const y: number = panY > my ? my : (panY < -my ? -my : panY);
    const r: PanClampPos = { x: x, y: y };
    return r;
  }

  /** 旋转归一: 每次 +90°, 0/90/180/270 四档循环 (tdesktop 旋转按钮) */
  nextRotation(r: number): number {
    return (r + 90) % 360;
  }

  /** 导航目标索引 (首/末张边界停止, PC 不环绕; 返回 -1 = 不导航。
   *  与 nav 原守卫等价: total<=1 及 idx 越界均返回 -1, 宿主见 -1 直接 return) */
  navTargetIndex(curIndex: number, delta: number, total: number): number {
    if (total <= 1) return -1;
    const idx = curIndex + delta;
    if (idx < 0 || idx >= total) return -1;
    return idx;
  }

  /** 上一张可用判定 (非首张; 导航箭头禁用样式 + 键盘边界共用) */
  canGoPrev(curIndex: number): boolean {
    return curIndex > 0;
  }

  /** 下一张可用判定 (非末张; 导航箭头禁用样式 + 键盘边界共用) */
  canGoNext(curIndex: number, total: number): boolean {
    return curIndex < total - 1;
  }
}

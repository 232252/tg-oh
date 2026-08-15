import { rs, ImageUtil } from '@tgoh/core';
import { common } from '@kit.AbilityKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { image } from '@kit.ImageKit';
import { promptAction } from '@kit.ArkUI';
import { SYM_REFRESH } from '../common/PCSymbols';

/** R32 收口: 建议裁剪框 (arkts-no-obj-literals-as-types) */
interface SuggestRect {
  x: number;
  y: number;
  w: number;
  h: number;
}

/**
 * PC 风图片编辑器 (媒体查看器 F12 入口, 全屏覆盖层)
 * - 解码: 长边 ≤2560 限制 (仿 MediaViewer 图片分支 :794 sourceSize 策略, 超尺寸原图整张解码
 *   20MP≈80MB RGBA, 编辑器只需全屏显示+裁剪, 无需原尺寸)
 * - 矩形选区: 四角拖拽调整 + 1:1/3:2/16:9/自由 比例档 (切换比例以选区中心为锚收放, 不越内容区)
 * - 90° 旋转: decode-time createPixelMap({ desiredSize, rotate }) 重解码 (仿 TDLibService
 *   preprocessPhoto :1246-1309 — desiredSize 为旋转后目标尺寸, 90/270 时宽高互换)
 * - 确认: PixelMap.crop (原位裁剪) → ImagePacker.packToFile JPEG q90 → cacheDir/edit_<ts>.jpg → onDone(path)
 * - API 基线说明: PixelMap.crop/rotate @since 9 可用; applyCrop/applyRotate @since 26 未启用
 *   (项目 API 22 基线 — 根 build-profile compatibleSdkVersion=6.0.2(22), compileSdk 26;
 *   @since 26 接口在 API 22~25 设备上无此接口, 裁剪走 crop 原位修改, 旋转走解码期 rotate)
 * - 选区坐标换算: 显示 vp ↔ 解码像素 (按 解码尺寸/内容尺寸 比例, 含解码缩放态 — 基准是解码尺寸
 *   而非原文件尺寸; 编辑器内无缩放手势, 换算只涉及解码缩放)
 */
@ComponentV2
export struct PhotoEditor {

  /** 待编辑图片本地路径 (MediaViewer.curPath 传入) */
  @Param src: string = '';
  /** 取消/关闭 (不保存) */
  @Param onClose: () => void = () => {};
  /** 编辑完成回调 (导出文件路径) */
  @Param onDone: (path: string) => void = () => {};
  /**
   * 建议选区 (归一化 0..1, 相对 EXIF 旋正后的图像; 头像人脸检测建议居中裁剪入口用 —
   * 由 EditProfilePanel.detectFaceRect 传入 faceDetector 单人脸框, 坐标与解码尺寸无关;
   * 本组件首次布局就绪后按人脸框外扩取 1:1 方形 (头像惯例) 并联动比例档,
   * 用户仍可手动调整/旋转覆盖; undefined = 全图选区 (原行为))
   * R59 V2 化: 父传可选参数 → @Param + 默认 undefined (V2 无 @Require 场景保留默认值) */
  @Param suggestRect?: SuggestRect = undefined;

  /** 比例档文案 (与 RATIOS 平行; '自由' 为 fallback 字面量, 渲染经 rs('photo_ratio_free') 资源化) */
  private static readonly RATIO_LABELS: string[] = ['自由', '1:1', '3:2', '16:9'];


  /** 比例档值 (宽/高; 0=自由不限) */
  private static readonly RATIOS: number[] = [0, 1, 3 / 2, 16 / 9];
  /** 选区最小边 (vp, 防拖拽到负尺寸/误触确认) */
  private static readonly MIN_SEL: number = 24;

  /** 当前展示的 PixelMap (旋转在解码期应用, 展示/裁剪都以它为基准; Image(this.pm) 直接渲染) */
  @Local pm: image.PixelMap | undefined = undefined;
  /** 当前 pm 像素宽高 (旋转后, 裁剪换算基准) */
  @Local pmW: number = 0;
  @Local pmH: number = 0;
  /** 当前旋转角度 (0/90/180/270) */
  @Local rotation: number = 0;
  /** 编辑区容器尺寸 (vp, onAreaChange 实测) */
  @Local containerW: number = 0;
  @Local containerH: number = 0;
  /** 选区 (vp, 相对图片内容区左上角; 内容区 = 图片 Contain 显示区域) */
  @Local selX: number = 0;
  @Local selY: number = 0;
  @Local selW: number = 0;
  @Local selH: number = 0;
  /** 当前比例档 (RATIOS 下标) */
  @Local ratioIdx: number = 0;
  /** 解码/导出进行中 (防旋转/确认重入) */
  @Local busy: boolean = false;

  /** 原始文件 ImageSource (旋转重解码复用同一 source; aboutToDisappear 统一释放) */
  private imgSrc: image.ImageSource | undefined = undefined;
  /** 解码基准尺寸 (未旋转, 长边 ≤2560 缩放后) */
  private decodeW: number = 0;
  private decodeH: number = 0;
  /** 组件已销毁标志 (aboutToDisappear 置位; 异步解码/查询完成时检查, 防销毁后回调继续赋值持锁) */
  private destroyed: boolean = false;
  /** 角拖拽起点选区快照 (更新时以快照+累计偏移重算, 防逐帧漂移) */
  private dragSX: number = 0;
  private dragSY: number = 0;
  private dragSW: number = 0;
  private dragSH: number = 0;
  /**
   * 建议选区待应用标志 (初始加载时 onAreaChange 与解码完成的先后不定:
   * 解码先完成而容器未就绪时 contentW=0 无法换算 → 保持 true 留待首次 onContainerChanged;
   * 应用成功/用户旋转后置 false)
   */
  private pendingSuggest: boolean = false;

  aboutToAppear(): void {
    // 建议选区仅在初始布局应用一次 (人脸检测建议; 无效框视为未提供)
    this.pendingSuggest = this.suggestRect !== undefined
      && this.suggestRect.w > 0 && this.suggestRect.h > 0;
    this.loadImage();
  }

  aboutToDisappear(): void {
    // 置销毁标志 (decodeRotated 异步解码完成时检查: 销毁后不再赋 this.pm, 直接释放防泄漏)
    this.destroyed = true;
    // 统一释放解码资源 (旋转重解码替换 pm 时旧 pm 已当场释放, 此处兜底)
    if (this.pm !== undefined) {
      try {
        this.pm.release();
      } catch (e) {
        // 忽略释放失败
      }
      this.pm = undefined;
    }
    if (this.imgSrc !== undefined) {
      try {
        this.imgSrc.release();
      } catch (e) {
        // 忽略释放失败
      }
      this.imgSrc = undefined;
    }
  }

  /** 解码图片: 长边 ≤2560 解码限制 (仿 MediaViewer :794 sourceSize; 超限整张解码内存爆炸,
   *  编辑器输出受裁剪选区限制, 解码分辨率 2560 内足够清晰) */
  private async loadImage(): Promise<void> {
    try {
      // §15.1/§16: 经平台层 ImageUtil 创建 ImageSource (UI 层不直引 ImageKit 工厂方法);
      // 返回 undefined 表示路径无效/打开失败 → 抛错走 catch 弹 toast 并关闭
      const src: image.ImageSource | undefined = ImageUtil.get().createImageSourceForEdit(this.src);
      if (src === undefined) {
        throw new Error('createImageSource failed');
      }
      this.imgSrc = src;
      const info = await this.imgSrc.getImageInfo();
      const ow: number = info.size.width;
      const oh: number = info.size.height;
      if (ow <= 0 || oh <= 0) {
        throw new Error('bad image size');
      }
      // EXIF Orientation 归一 (仿 TDLibService preprocessPhoto :1257-1262): 手机竖拍图元数据带旋转角,
      // 解码期一并旋正 — 初始角度并入 rotation, 后续 90° 旋转在其上叠加 (不重复旋转, 仅 90/180/270 生效)
      let orientation: number = 0;
      try {
        // getImageProperty('Orientation') 字符串重载已弃用 (since 11); PropertyKey.ORIENTATION 命中 since 12 非弃用重载
        orientation = Number(await this.imgSrc.getImageProperty(image.PropertyKey.ORIENTATION)) || 0;
      } catch (e) {
        orientation = 0;
      }
      if (orientation !== 90 && orientation !== 180 && orientation !== 270) {
        orientation = 0;
      }
      // 解码缩放: 长边按 2560 等比收缩 (小图不放大)
      const scale: number = Math.min(1, 2560 / Math.max(ow, oh));
      this.decodeW = Math.max(1, Math.round(ow * scale));
      this.decodeH = Math.max(1, Math.round(oh * scale));
      await this.decodeRotated(orientation);
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: rs('photo_decode_failed', '图片解码失败') });
      this.onClose();
    }
  }

  /** 按指定角度重解码 (仿 TDLibService preprocessPhoto :1246-1309: decode-time
   *  createPixelMap({ desiredSize, rotate }) — desiredSize 描述旋转后尺寸, 90/270 宽高互换;
   *  不启用 PixelMap.applyRotate @since 26, 保持 API 9 基线) */
  private async decodeRotated(angle: number): Promise<void> {
    if (this.imgSrc === undefined) {
      return;
    }
    const swap: boolean = angle % 180 === 90;
    let pm2: image.PixelMap | undefined = undefined;
    try {
      pm2 = await ImageUtil.get().decodeFromEditSource(this.imgSrc, {
        desiredSize: {
          width: swap ? this.decodeH : this.decodeW,
          height: swap ? this.decodeW : this.decodeH
        },
        rotate: angle,
      });
      if (pm2 === undefined) {
        throw new Error('decodeFromEditSource failed');
      }
      // 解码完成前组件可能已销毁 (aboutToDisappear 已置 destroyed 并释放旧资源): 直接释放 pm2 防泄漏,
      // 不再赋 this.pm — 否则销毁后 this.pm 无人释放 (旧 pm 已由 aboutToDisappear 释放, 不可重复释放)
      if (this.destroyed) {
        try {
          pm2.release();
        } catch (e) {
          // 忽略释放失败
        }
        return;
      }
      const info = await pm2.getImageInfo();
      // RB-2 回归修复: 第二个 await (getImageInfo) 后复查 destroyed — 关闭与解码完成同刻
      // 交错时 pm2 若赋给已销毁组件则无人释放 (首个 await 后的检查不覆盖此窗口)
      if (this.destroyed) {
        try {
          pm2.release();
        } catch (e) {
          // 忽略释放失败
        }
        return;
      }
      // 替换旧 pm (当场释放旧对象, 防 PixelMap 泄漏)
      const old: image.PixelMap | undefined = this.pm;
      this.pm = pm2;
      pm2 = undefined; // 已移交 state 持有, 本方法不再释放
      this.pmW = info.size.width;
      this.pmH = info.size.height;
      this.rotation = angle;
      if (old !== undefined) {
        try {
          old.release();
        } catch (e) {
          // 忽略释放失败
        }
      }
      if (this.pendingSuggest) {
        // 初始加载 (EXIF 旋正解码): 容器就绪则当场应用建议选区 (内部置 pendingSuggest=false);
        // 未就绪 (contentW=0) 保持 pending, 由首次 onContainerChanged 补应用
        this.applySuggestRect();
      }
      if (this.pendingSuggest) {
        // 无建议或建议尚未应用 (容器未就绪) → 全图复位; 建议已应用则不再覆盖。
        // 90/270 旋转宽高互换, 旧选区在新坐标系下无意义 (用户主动旋转时 rotate90
        // 已先清 pendingSuggest → 此处必然走全图复位)
        this.resetSelection();
      }
    } catch (e) {
      // 解码失败: 释放半成品 pm2 防泄漏, 旧 pm 保持不动
      if (pm2 !== undefined) {
        try {
          pm2.release();
        } catch (e2) {
          // 忽略释放失败
        }
      }
      throw new Error(String(e));
    }
  }

  /** 内容区尺寸 (vp): 图片 Contain 显示区域 (容器内按宽高比等比缩放的矩形) */
  private contentW(): number {
    return this.pmW * this.contentScale();
  }

  private contentH(): number {
    return this.pmH * this.contentScale();
  }

  private contentScale(): number {
    if (this.pmW <= 0 || this.pmH <= 0 || this.containerW <= 0 || this.containerH <= 0) {
      return 0;
    }
    return Math.min(this.containerW / this.pmW, this.containerH / this.pmH);
  }

  /** 内容区左上角 x (vp, 相对容器; 容器居中显示图片) */
  private contentOX(): number {
    return (this.containerW - this.contentW()) / 2;
  }

  private contentOY(): number {
    return (this.containerH - this.contentH()) / 2;
  }

  /** 选区复位为全图 */
  private resetSelection(): void {
    this.selX = 0;
    this.selY = 0;
    this.selW = this.contentW();
    this.selH = this.contentH();
  }

  /**
   * 应用建议选区 (R19 FACE-UI 人脸检测建议): 人脸框中心外扩 1:1 方形 (头像惯例头+肩留白),
   * 受内容区边界约束; 容器未就绪 (contentW=0) 时保持 pendingSuggest=true 由首次
   * onContainerChanged 补应用。同时联动 1:1 比例档, 后续拖拽保持方形。
   */
  private applySuggestRect(): void {
    const cw = this.contentW();
    const ch = this.contentH();
    const sr = this.suggestRect;
    if (cw <= 0 || ch <= 0 || sr === undefined || sr.w <= 0 || sr.h <= 0) {
      return;
    }
    const fx = sr.x * cw;
    const fy = sr.y * ch;
    const fw = sr.w * cw;
    const fh = sr.h * ch;
    // 方边长 = 人脸长边 ×1.8 (头+肩), 不超内容区短边; 中心对齐人脸中心后边界夹取
    const side = Math.max(PhotoEditor.MIN_SEL, Math.min(Math.max(fw, fh) * 1.8, cw, ch));
    const cx = fx + fw / 2;
    const cy = fy + fh / 2;
    this.selW = side;
    this.selH = side;
    this.selX = Math.max(0, Math.min(cx - side / 2, cw - side));
    this.selY = Math.max(0, Math.min(cy - side / 2, ch - side));
    this.ratioIdx = 1; // 建议裁剪即头像 1:1, 比例档联动高亮 (RATIOS[1]=1)
    this.pendingSuggest = false;
  }

  /** 容器尺寸变化: 首次确定尺寸时初始化选区 (loadImage 可能早于 onAreaChange, 彼时 selW=0);
   *  带人脸建议选区时首次布局应用建议, 否则全图; 后续窗口变化按新内容区夹取选区 */
  private onContainerChanged(): void {
    if (this.selW <= 0 || this.selH <= 0) {
      if (this.pendingSuggest) {
        // 人脸建议优先: 容器就绪即刻应用 (applySuggestRect 内部置 false);
        // 容器未就绪时保持 pending, 下次尺寸变化再试
        this.applySuggestRect();
      }
      if (this.selW <= 0 || this.selH <= 0) {
        this.resetSelection();
      }
      return;
    }
    const cw = this.contentW();
    const ch = this.contentH();
    if (cw <= 0 || ch <= 0) {
      return;
    }
    this.selW = Math.min(this.selW, cw);
    this.selH = Math.min(this.selH, ch);
    this.selX = Math.max(0, Math.min(this.selX, cw - this.selW));
    this.selY = Math.max(0, Math.min(this.selY, ch - this.selH));
  }

  /** 角拖拽开始: 快照当前选区 (更新时以快照+手势累计偏移重算) */
  private dragStartSnapshot(): void {
    this.dragSX = this.selX;
    this.dragSY = this.selY;
    this.dragSW = this.selW;
    this.dragSH = this.selH;
  }

  /** 角拖拽统一计算: anchor 为对角锚点 (选区角坐标), extendLeft/extendUp 表示选区从锚点向左/上伸展,
   *  dw/dh 为拖拽导致的宽高增量 (符号随角而定); 比例档下主轴 (|delta| 大者) 夹取后反推另一轴,
   *  保证 w/h = RATIOS[ratioIdx] 且不越内容区 */
  private applyCornerDrag(anchorX: number, anchorY: number, extendLeft: boolean, extendUp: boolean,
    dw: number, dh: number): void {
    const cw = this.contentW();
    const ch = this.contentH();
    if (cw <= 0 || ch <= 0) {
      return;
    }
    const min = PhotoEditor.MIN_SEL;
    const r = PhotoEditor.RATIOS[this.ratioIdx];
    // 各轴可伸展范围 (伸展方向不同, 边界为锚点侧或内容区对侧)
    const maxW = extendLeft ? anchorX : cw - anchorX;
    const maxH = extendUp ? anchorY : ch - anchorY;
    if (maxW < min || maxH < min) {
      return;
    }
    // 自由档: 两轴独立夹取
    let w = Math.max(min, Math.min(this.dragSW + dw, maxW));
    let h = Math.max(min, Math.min(this.dragSH + dh, maxH));
    if (r > 0) {
      // 比例档: 主轴取拖拽主导方向, 另一轴按 w/h = r 反推; 副轴受对侧边界约束时主轴同步收小
      if (Math.abs(dh) > Math.abs(dw)) {
        h = Math.min(h, maxH, maxW / r);
        w = h * r;
      } else {
        w = Math.min(w, maxW, maxH * r);
        h = w / r;
      }
      // 比例反推后的极小选区兜底 (MIN 以下直接取最小合法矩形, 防无限趋零)
      w = Math.max(min, Math.min(w, maxW));
      h = Math.max(min, Math.min(h, maxH));
    }
    this.selW = w;
    this.selH = h;
    this.selX = extendLeft ? anchorX - w : anchorX;
    this.selY = extendUp ? anchorY - h : anchorY;
  }

  /** 比例档切换: 以当前选区中心为锚收放至满足比例 (不放大, 不越内容区; 自由档保持原选区) */
  private selectRatio(idx: number): void {
    this.ratioIdx = idx;
    const r = PhotoEditor.RATIOS[idx];
    if (r <= 0) {
      return;
    }
    const cw = this.contentW();
    const ch = this.contentH();
    if (cw <= 0 || ch <= 0) {
      return;
    }
    const cx = this.selX + this.selW / 2;
    const cy = this.selY + this.selH / 2;
    // 以当前选区为基础收缩至比例 (取较宽轴为基准, 不改中心)
    let w = this.selW;
    let h = this.selH;
    if (w / h > r) {
      w = h * r;
    } else {
      h = w / r;
    }
    // 内容区边界夹取 (w 受 cw 与 ch*r 双约束, 收敛后 h = w/r 自动 ≤ ch)
    w = Math.max(PhotoEditor.MIN_SEL, Math.min(w, cw, ch * r));
    h = w / r;
    this.selW = w;
    this.selH = h;
    this.selX = Math.max(0, Math.min(cx - w / 2, cw - w));
    this.selY = Math.max(0, Math.min(cy - h / 2, ch - h));
  }

  /** 90° 旋转: 解码期重解码 (createPixelMap({ rotate }) 一次到位; 新 pm 替换旧 pm 并复位选区) */
  private async rotate90(): Promise<void> {
    if (this.busy || this.pm === undefined) {
      return;
    }
    // 用户主动旋转: 放弃人脸建议选区 (旋转后坐标系变化, 建议不再有意义), 回全图
    this.pendingSuggest = false;
    this.busy = true;
    try {
      await this.decodeRotated((this.rotation + 90) % 360);
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: rs('photo_rotate_failed', '旋转失败') });
    } finally {
      this.busy = false;
    }
  }

  /** 确认裁剪: 选区 vp → 解码像素 (按 内容 vp ↔ 解码 px 比例, 含解码缩放态 — 像素基准是解码尺寸
   *  而非原文件尺寸); PixelMap.crop 原位裁剪 (crop @since 9 可用, applyCrop @since 26 禁用) →
   *  ImagePacker.packToFile JPEG q90 → onDone(path) */
  private async confirm(): Promise<void> {
    if (this.busy || this.pm === undefined) {
      return;
    }
    if (this.selW < PhotoEditor.MIN_SEL || this.selH < PhotoEditor.MIN_SEL) {
      this.getUIContext().getPromptAction().showToast({ message: rs('photo_selection_small', '选区过小') });
      return;
    }
    const cw = this.contentW();
    const ch = this.contentH();
    if (cw <= 0 || ch <= 0) {
      return;
    }
    let outFd: number = -1;
    this.busy = true;
    try {
      let x = Math.round(this.selX / cw * this.pmW);
      let y = Math.round(this.selY / ch * this.pmH);
      let w = Math.round(this.selW / cw * this.pmW);
      let h = Math.round(this.selH / ch * this.pmH);
      // 边界夹取 (浮点舍入可能越界 1px, crop 越界抛错)
      x = Math.max(0, Math.min(x, this.pmW - 1));
      y = Math.max(0, Math.min(y, this.pmH - 1));
      w = Math.max(1, Math.min(w, this.pmW - x));
      h = Math.max(1, Math.min(h, this.pmH - y));
      await this.pm.crop({ x: x, y: y, size: { width: w, height: h } });
      // RT-4 回归修复: 确认后立即关闭 (✕/Esc) 时组件已销毁 (aboutToDisappear 已 release pm
      // 并置 undefined) — 后续 await 继续操作已释放对象会落入 catch 对已销毁组件写 @State;
      // 各 await 后复查 destroyed, 命中则跳过导出直接 return
      if (this.destroyed) return;
      // crop 原位裁剪已改变 pm 像素尺寸: 成功路径同样重读实际尺寸 (与失败路径 catch 中重读逻辑一致),
      // 防导出 await 及编辑器关闭前的渲染窗口内 pmW/pmH 仍是裁剪前值, 内容区/暗化层换算错位
      if (this.pm !== undefined) {
        try {
          const info = await this.pm.getImageInfo();
          if (this.destroyed) return;
          this.pmW = info.size.width;
          this.pmH = info.size.height;
        } catch (e2) {
          // 尺寸重读失败 (极端/已释放): 保持现状, 不阻塞导出
        }
      }
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const outPath: string = ctx.cacheDir + '/edit_' + Date.now() + '.jpg';
      outFd = fs.openSync(outPath, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE).fd;
      // 关闭 fd: ImageUtil.packToFile 按路径写入 (内部自管 fd), 不再需要外部 fd
      fs.closeSync(outFd);
      outFd = -1;
      const ok: boolean = await ImageUtil.get().packToFile(this.pm, outPath, 'image/jpeg', 90);
      if (!ok) {
        throw new Error('packToFile failed');
      }
      if (this.destroyed) return; // RT-4: 导出完成但组件已销毁 → 不上抛 (调用方 MediaViewer 可能已卸载)
      this.onDone(outPath);
    } catch (e) {
      // packToFile 失败时 pm 可能已被 crop 原位裁剪 (像素尺寸已变): 重读实际尺寸并复位选区,
      // 防 pmW/pmH 仍是裁剪前值导致选区↔像素换算错位; 编辑器保持打开, 用户可重试确认或取消
      // (稳妥方案: 保留裁剪结果与显示一致, 重试时在已裁剪图上再裁, 输出与预期一致)
      if (this.pm !== undefined) {
        try {
          const info = await this.pm.getImageInfo();
          this.pmW = info.size.width;
          this.pmH = info.size.height;
        } catch (e2) {
          // 尺寸重读失败 (极端/已释放): 保持现状, 不阻塞错误提示
        }
      }
      this.resetSelection();
      this.getUIContext().getPromptAction().showToast({ message: rs('photo_edit_failed', '编辑失败') });
    } finally {
      // 失败路径兜底: packToFile 抛错时 fd 已打开, 此处统一关闭防泄漏
      if (outFd >= 0) {
        try {
          fs.closeSync(outFd);
        } catch (e2) {
          // 忽略关闭失败
        }
      }
      this.busy = false;
    }
  }

  build() {
    Stack() {
      // 图片显示区 (容器尺寸实测 → 内容区/选区换算)
      Stack() {
        if (this.pm !== undefined) {
          Image(this.pm)
            .width('100%')
            .height('100%')
            .objectFit(ImageFit.Contain)
        }

        // 选区外暗化: 上下左右四条半透明遮罩拼出选区"窗口" (比整层遮罩打洞简单可靠)
        Column()
          .width(this.contentW())
          .height(Math.max(0, this.selY))
          .position({ x: this.contentOX(), y: this.contentOY() })
          .backgroundColor('#66000000')
        Column()
          .width(this.contentW())
          .height(Math.max(0, this.contentH() - this.selY - this.selH))
          .position({ x: this.contentOX(), y: this.contentOY() + this.selY + this.selH })
          .backgroundColor('#66000000')
        Column()
          .width(Math.max(0, this.selX))
          .height(this.selH)
          .position({ x: this.contentOX(), y: this.contentOY() + this.selY })
          .backgroundColor('#66000000')
        Column()
          .width(Math.max(0, this.contentW() - this.selX - this.selW))
          .height(this.selH)
          .position({ x: this.contentOX() + this.selX + this.selW, y: this.contentOY() + this.selY })
          .backgroundColor('#66000000')

        // 选区边框 (白框 2vp; 渲染于暗化层之上, 角柄再置顶)
        Stack()
          .width(this.selW)
          .height(this.selH)
          .position({ x: this.contentOX() + this.selX, y: this.contentOY() + this.selY })
          .border({ width: 2, color: Color.White })

        // 四角拖拽柄 (24×24 热区 + 视觉圆 20; PanGesture 累计偏移 + 起点快照重算选区,
        // 与捏合手势同款写法; 鼠标拖拽需真机验证)
        Column() {
          Column()
            .width(20)
            .height(20)
            .borderRadius(10)
            .border({ width: 2, color: Color.White })
            .backgroundColor('#33FFFFFF')
        }
        .width(24)
        .height(24)
        .justifyContent(FlexAlign.Center)
        .position({ x: this.contentOX() + this.selX - 12, y: this.contentOY() + this.selY - 12 })
        .gesture(
          PanGesture()
            .onActionStart(() => {
              this.dragStartSnapshot();
            })
            .onActionUpdate((event: GestureEvent) => {
              // 左上角: 右下角锚定, 拖拽方向与宽高增量相反
              this.applyCornerDrag(this.dragSX + this.dragSW, this.dragSY + this.dragSH,
                true, true, -event.offsetX, -event.offsetY);
            })
        )
        Column() {
          Column()
            .width(20)
            .height(20)
            .borderRadius(10)
            .border({ width: 2, color: Color.White })
            .backgroundColor('#33FFFFFF')
        }
        .width(24)
        .height(24)
        .justifyContent(FlexAlign.Center)
        .position({ x: this.contentOX() + this.selX + this.selW - 12, y: this.contentOY() + this.selY - 12 })
        .gesture(
          PanGesture()
            .onActionStart(() => {
              this.dragStartSnapshot();
            })
            .onActionUpdate((event: GestureEvent) => {
              // 右上角: 左下角锚定
              this.applyCornerDrag(this.dragSX, this.dragSY + this.dragSH,
                false, true, event.offsetX, -event.offsetY);
            })
        )
        Column() {
          Column()
            .width(20)
            .height(20)
            .borderRadius(10)
            .border({ width: 2, color: Color.White })
            .backgroundColor('#33FFFFFF')
        }
        .width(24)
        .height(24)
        .justifyContent(FlexAlign.Center)
        .position({ x: this.contentOX() + this.selX - 12, y: this.contentOY() + this.selY + this.selH - 12 })
        .gesture(
          PanGesture()
            .onActionStart(() => {
              this.dragStartSnapshot();
            })
            .onActionUpdate((event: GestureEvent) => {
              // 左下角: 右上角锚定
              this.applyCornerDrag(this.dragSX + this.dragSW, this.dragSY,
                true, false, -event.offsetX, event.offsetY);
            })
        )
        Column() {
          Column()
            .width(20)
            .height(20)
            .borderRadius(10)
            .border({ width: 2, color: Color.White })
            .backgroundColor('#33FFFFFF')
        }
        .width(24)
        .height(24)
        .justifyContent(FlexAlign.Center)
        .position({ x: this.contentOX() + this.selX + this.selW - 12, y: this.contentOY() + this.selY + this.selH - 12 })
        .gesture(
          PanGesture()
            .onActionStart(() => {
              this.dragStartSnapshot();
            })
            .onActionUpdate((event: GestureEvent) => {
              // 右下角: 左上角锚定
              this.applyCornerDrag(this.dragSX, this.dragSY,
                false, false, event.offsetX, event.offsetY);
            })
        )
      }
      .width('100%')
      .height('100%')
      .onAreaChange((oldValue: Area, newValue: Area) => {
        // Area.width/height 类型为 Length (number|string|Resource), 非 number 时忽略
        const w = newValue.width as number;
        const h = newValue.height as number;
        if (typeof w === 'number' && typeof h === 'number' && w > 0 && h > 0 &&
          (w !== this.containerW || h !== this.containerH)) {
          this.containerW = w;
          this.containerH = h;
          this.onContainerChanged();
        }
      })

      // 顶栏: 标题 + 关闭 (样式同查看器右上角关闭按钮)
      Row() {
        Text(rs('photo_edit_title', '编辑图片'))
          .fontSize(14)
          .fontColor(Color.White)
        Blank()
        Text('✕')
          .fontSize(22)
          .fontColor(Color.White)
          .width(40)
          .height(40)
          .textAlign(TextAlign.Center)
          .backgroundColor($r('app.color.pc_overlay'))
          .borderRadius(20)
          .onClick(() => {
            this.onClose();
          })
          .accessibilityText(rs('photo_close_editor', '关闭编辑器'))
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)
      .padding({ left: 16, right: 16, top: 16 })
      .position({ x: 0, y: 0 })

      // 底栏: 取消 / 比例档 / 旋转 / 确认
      Row({ space: 8 }) {
        Text(rs('cancel', '取消'))
          .fontSize(13)
          .fontColor(Color.White)
          .height(40)
          // padding 14 与同行比例档/旋转胶囊及全仓胶囊按钮惯例 (Viewer*Controls 均为 14) 统一
          .padding({ left: 14, right: 14 })
          .textAlign(TextAlign.Center)
          .backgroundColor($r('app.color.pc_overlay'))
          .borderRadius(20)
          .onClick(() => {
            this.onClose();
          })

        // 比例档 (选中高亮 pc_accent; 自由 = 不限比例)
        ForEach(PhotoEditor.RATIO_LABELS, (label: string, idx: number) => {
          Text(idx === 0 ? rs('photo_ratio_free', label) : label)
            .fontSize(13)
            .fontColor(this.ratioIdx === idx ? Color.White : $r('app.color.pc_text_hint'))
            .height(40)
            .padding({ left: 14, right: 14 })
            .textAlign(TextAlign.Center)
            .backgroundColor(this.ratioIdx === idx ? $r('app.color.pc_accent') : $r('app.color.pc_overlay'))
            .borderRadius(20)
            .onClick(() => {
              this.selectRatio(idx);
            })
        }, (label: string) => label)

        // 旋转 (每次 90°, 解码期重解码)
        Row({ space: 6 }) {
          SymbolGlyph(SYM_REFRESH)
            .fontSize(16)
            .fontColor([Color.White])
          Text(rs('rotate', '旋转'))
            .fontSize(13)
            .fontColor(Color.White)
        }
        .height(40)
        .padding({ left: 14, right: 14 })
        .justifyContent(FlexAlign.Center)
        .backgroundColor($r('app.color.pc_overlay'))
        .borderRadius(20)
        .enabled(!this.busy)
        .opacity(this.busy ? 0.4 : 1)
        .onClick(() => {
          this.rotate90();
        })
        .accessibilityText(rs('photo_rotate_90', '旋转90度'))

        Text(rs('confirm', '确认'))
          .fontSize(13)
          .fontColor(Color.White)
          .height(40)
          .padding({ left: 14, right: 14 })
          .textAlign(TextAlign.Center)
          .backgroundColor($r('app.color.pc_accent'))
          .borderRadius(20)
          .enabled(!this.busy)
          .opacity(this.busy ? 0.4 : 1)
          .onClick(() => {
            this.confirm();
          })
      }
      .width('100%')
      .padding({ left: 16, right: 16 })
      .justifyContent(FlexAlign.Center)
      .position({ x: 0, y: '92%' })
    }
    .width('100%')
    .height('100%')
    .backgroundColor('#E6000000')
  }
}

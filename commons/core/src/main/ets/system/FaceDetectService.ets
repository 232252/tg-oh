import { faceDetector } from '@kit.CoreVisionKit';
import { image } from '@kit.ImageKit';
import { Logger } from './Logger';

const L: Logger = Logger.module('FaceDetectService');

/**
 * 人脸检测服务 (system/ 适配层, CoreVisionKit faceDetector)
 * 链路: 选头像 → detect(pixelMap) → 单人脸 → 建议 1:1 居中裁剪 (PhotoEditor suggestRect)
 * 用途: EditProfilePanel 头像选择后按人脸框建议居中裁剪; 检测失败/多人脸由 UI 走原流程直传
 *
 * 鸿蒙 API: @kit.CoreVisionKit faceDetector (syscap SystemCapability.AI.Face.Detector,
 *   @since 5.0.0(12)); 官方示例 core-vision-kit-sample-code-ark-ts-face-detect-demo/
 *   entry/src/main/ets/pages/Index.ets (init/detect/release 全链路)
 * API 形态 (以 SDK d.ts @hms.ai.face.faceDetector.d.ts 为准, 与示例演示代码有差异):
 *   - init(): Promise<boolean>   (示例同步调用不 await, d.ts 为 Promise — 本服务 await)
 *   - detect(visionInfo): Promise<Array<Face>>   (Face.rect: FaceRectangle {left,top,width,height})
 *   - release(): Promise<void>   (示例 fire-and-forget, 本服务 await 后释放)
 *   - 输入 = 图片 PixelMap (纯图像计算, 无权限需求; 示例 module.json5 无 requestPermissions)
 *
 * 降级策略 (R19 硬性要求):
 *   - canIUse 能力守卫 (syscap 不支持的设备/模拟器 → false)
 *   - 全程 try/catch: init/detect/release 任一步失败 → 返回空数组, 由 UI 层走原流程
 *     (不弹错, 不阻塞头像更换)
 *
 * AGC 前置: 无 (人脸检测为系统端侧能力, 无需 AGC 控制台开通项)。
 */
/** 人脸框 (像素坐标, 相对检测输入 PixelMap; 与 faceDetector.FaceRectangle 字段同构) */
export interface FaceRect {
  left: number;
  top: number;
  width: number;
  height: number;
}

export class FaceDetectService {
  private static instance: FaceDetectService;
  /** 防重入标志: detect 执行中为 true, 并发调用直接忽略 (防御性守卫 —
   *  并发 init/detect/release 交错会互相打断, 如 A 的 release 打断 B 的 detect;
   *  UI 层低频单发, 见 docs/pitfalls/kit-vision.md §3) */
  private busy: boolean = false;

  static getInstance(): FaceDetectService {
    if (!FaceDetectService.instance) {
      FaceDetectService.instance = new FaceDetectService();
    }
    return FaceDetectService.instance;
  }

  /** 能力静态守卫: canIUse 查 syscap (低版本/无此能力设备返回 false, 未知 syscap 恒 false 不抛错) */
  static isSupported(): boolean {
    try {
      return canIUse('SystemCapability.AI.Face.Detector');
    } catch (e) {
      L.warn('Face: 能力探测失败 %{public}s', JSON.stringify(e));
      return false;
    }
  }

  /**
   * 对 PixelMap 执行人脸检测 (核心 API 镜像)。
   * @param pm 调用方持有的 PixelMap (本服务不释放 — 所有权在调用方, 如 EditProfilePanel 解码的资源)
   * @returns 人脸框数组 (空数组 = 无人脸/检测失败/能力不可用)
   */
  async detect(pm: image.PixelMap | undefined): Promise<FaceRect[]> {
    if (pm === undefined || !FaceDetectService.isSupported()) {
      return [];
    }
    // 防重入: 检测进行中重复调用直接忽略 (UI 层低频单发, 防御性守卫;
    // 否则并发 init/detect/release 交错 — 先到者的 release 可能打断后到者的 detect)
    if (this.busy) {
      L.warn('Face: 检测进行中, 忽略重入调用');
      return [];
    }
    this.busy = true;
    try {
      // 官方建议: 检测前 init() (d.ts 返回 Promise<boolean>, 示例 Index.ets:85 未 await 是演示简化 —
      // 严谨路径须 await 成功后再 detect)
      const inited: boolean = await faceDetector.init();
      if (!inited) {
        L.warn('Face: init 返回 false, 按不支持降级');
        return [];
      }
      try {
        // 示例出处: Index.ets:86-90 — VisionInfo { pixelMap } → detect 返回 Promise<Face[]>
        const visionInfo: faceDetector.VisionInfo = { pixelMap: pm };
        const faces: faceDetector.Face[] = await faceDetector.detect(visionInfo);
        const rects: FaceRect[] = [];
        for (const f of faces) {
          const r = f.rect;
          // FaceRectangle 坐标 (像素, 相对输入 PixelMap 尺寸; 字段 {left,top,width,height},
          // 以 SDK d.ts @hms.ai.face.faceDetector.d.ts 为准); 非法框防御性丢弃
          if (r !== undefined && r !== null && Number.isFinite(r.left) && Number.isFinite(r.top)
            && Number.isFinite(r.width) && Number.isFinite(r.height)
            && r.width > 0 && r.height > 0) {
            rects.push({ left: r.left, top: r.top, width: r.width, height: r.height });
          }
        }
        return rects;
      } finally {
        // 官方建议: 检测完成后必须 release 释放端侧模型资源 (示例 Index.ets:105 在 detect 后立即
        // 调用; d.ts 为 Promise — await 兜底, 失败忽略)
        try {
          await faceDetector.release();
        } catch (e) {
          L.warn('Face: release 失败 %{public}s', JSON.stringify(e));
        }
      }
    } catch (e) {
      // 陷阱: 错误码 200=超时 / 401=参数校验失败 / 1008800001=运行失败 / 1008800002=服务异常
      // (d.ts throws 声明); 端侧模型加载/运行失败 → 静默降级, UI 走原流程
      L.warn('Face: 检测失败 %{public}s', JSON.stringify(e));
      return [];
    } finally {
      this.busy = false;
    }
  }
}

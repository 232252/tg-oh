/**
 * 视频效果服务 (R54 F06: 通话背景虚化评估 + 可行子集)。
 *
 * 任务来源: R53 遗留清单 14-call.md「通话背景虚化 未实现」+ 41-harmony-capability.md
 * §3.2「需 video frame 后处理 (CPU/GPU 成本高), 不建议短期」。本文件交付 F06 的三件事:
 *
 * ① 能力评估 (结论摘要, 详表见 docs/audit/r53/fix/status-F06.md):
 *   - 系统侧: @kit.CoreVisionKit subjectSegmentation (主体分割, syscap
 *     SystemCapability.AI.Vision.SubjectSegmentation, @since 5.0.0(12)) 可用,
 *     输出前景图 (含 alpha) + mattingList 掩码; @kit.ArkGraphics2D effectKit
 *     可对 PixelMap 做高斯模糊; @kit.ArkGraphics2D drawing.Canvas 可把 PixelMap
 *     绘制到另一 PixelMap 上完成合成 — 三者组合可实现「静态图背景虚化」全管线。
 *   - 通话流侧: 1:1 通话媒体管线 (@ohos/webrtc) 无视频帧级处理钩子 —
 *     webrtc.d.ts VideoSource 仅 oncapturerstarted/oncapturerstopped 两个事件
 *     (d.ts:785-788), 无 onFrameAvailable/pushFrame; getUserMedia 相机采集在
 *     native 库内部完成, 无自定义帧源注入 API (createVideoSource 仅屏幕采集用,
 *     d.ts:1018-1019) → 逐帧「抠人+虚化背景」对发送流不可达。
 *   - 结论: 通话视频流背景虚化 = 能力不可达 (需替换媒体引擎/改 native 采集链路,
 *     属 tgcalls/自研传输落地时的媒体层工作, 见 WebRTCMediaSession 类头替换点);
 *     「静态图背景虚化」= 可行子集, 本文件实现完整管线供后续帧处理器/编辑器接线。
 *
 * ② 可行子集实现 (blurBackground): 分割 → 整图高斯模糊 → 前景合成, 三步均为
 *    HarmonyOS 公开 API 的 ArkTS 直连, 输入输出均为 image.PixelMap。
 *
 * ③ 降级方案 (文档化): 通话流侧能力门控 isCallStreamBlurSupported() 恒 false
 *    (唯一翻转点 = 媒体层出现帧处理器时), CallScreen 虚化按钮随门控隐藏;
 *    媒体层 setBackgroundBlur 仅存状态不生效 (诚实空操作, 不伪装已实现)。
 */
import { effectKit, common2D, drawing } from '@kit.ArkGraphics2D';
import { image } from '@kit.ImageKit';
import { subjectSegmentation } from '@kit.CoreVisionKit';
import { Logger } from './Logger';

const L: Logger = Logger.module('VideoEffects');

/**
 * 通话视频流背景虚化不可达的原因 (供日志/UI 提示复用; 与 status-F06.md 评估表一致)。
 * 分层写明, 防止后续维护者误以为「换个系统 API 就能接上」。
 */
export const CALL_STREAM_BLUR_UNSUPPORTED_REASON: string =
  '@ohos/webrtc 无视频帧级处理钩子 (VideoSource 仅采集启停事件, 无帧回调/帧注入) ' +
  '且 getUserMedia 相机采集在 native 内部完成 — 逐帧抠人+背景虚化需媒体引擎级改造 ' +
  '(tgcalls/自研传输替换点), 当前不可达';

/** 前景合成缺省模糊半径 (像素; effectKit 语义, 数值越大越糊; 与 tdesktop 默认观感对齐) */
const DEFAULT_BLUR_RADIUS: number = 16;

export class VideoEffects {
  private static instance: VideoEffects;
  /** 防重入标志: doSegmentation 执行中为 true, 并发调用直接忽略 (防御性守卫 —
   *  subjectSegmentation 为系统级单模型服务, 并发 init/detect/release 交错会互相
   *  打断, 同 FaceDetectService:36-41 先例; 调用方为低频单发场景) */
  private busy: boolean = false;

  static getInstance(): VideoEffects {
    if (!VideoEffects.instance) {
      VideoEffects.instance = new VideoEffects();
    }
    return VideoEffects.instance;
  }

  /**
   * 主体分割能力静态守卫: canIUse 查 syscap (低版本/无此能力设备返回 false,
   * 未知 syscap 恒 false 不抛错) — 同 FaceDetectService.isSupported:51-58 范式。
   * 【注意】subjectSegmentation 为 HMS 端侧 AI 能力 (@hms.ai.vision.subjectSegmentation),
   * 仅 HarmonyOS NEXT 真机具备; 模拟器/低端设备恒 false, 调用方须走降级。
   */
  static isSubjectSegmentationSupported(): boolean {
    try {
      return canIUse('SystemCapability.AI.Vision.SubjectSegmentation');
    } catch (e) {
      L.warn('VideoEffects: 能力探测失败 %{public}s', JSON.stringify(e));
      return false;
    }
  }

  /**
   * 通话视频流背景虚化能力门控 (CallScreen 虚化按钮显隐依据)。
   * 当前恒 false: 通话媒体管线无帧级处理钩子 (详见类头①/CALL_STREAM_BLUR_UNSUPPORTED_REASON)。
   * 翻转条件 = 媒体层出现帧处理器 (WebRTCMediaSession.setBackgroundBlur 消费点接线),
   * 届时仅需改本方法为
   *   `isSubjectSegmentationSupported() && mediaHasFrameProcessor()` 并同步销项 status-F06.md。
   */
  static isCallStreamBlurSupported(): boolean {
    return false;
  }

  /**
   * 静态图背景虚化全管线 (F06 可行子集, 评估交付物; 供未来帧处理器/图片编辑器接线):
   *   ① subjectSegmentation.doSegmentation 抠出前景 (人物, 含 alpha)
   *   ② effectKit 对原图整体高斯模糊 → 模糊背景
   *   ③ drawing.Canvas 把前景绘制到模糊背景上 (SRC_OVER 正常混合) → 合成结果
   * 输入输出均为 PixelMap; 返回的 PixelMap 由调用方持有并负责 release()
   * (effectKit getPixelMap 产出新图, 语义同 image 解码产物)。
   *
   * @param pm     输入图 (调用方持有; 本服务不释放)
   * @param radius 背景模糊强度 (像素, 建议 8-32; 越界值钳制)
   * @returns 合成结果 PixelMap; undefined = 能力不可用/无主体/任一步失败 (调用方走原流程降级)
   */
  async blurBackground(pm: image.PixelMap | undefined, radius: number): Promise<image.PixelMap | undefined> {
    if (pm === undefined || !VideoEffects.isSubjectSegmentationSupported()) {
      return undefined;
    }
    if (this.busy) {
      L.warn('VideoEffects: 分割进行中, 忽略重入调用');
      return undefined;
    }
    this.busy = true;
    // 分割结果 (前景 + 掩码); 声明在 try 外供 finally 使用
    let fg: image.PixelMap | undefined = undefined;
    try {
      // 官方建议: 分割前 init() (d.ts 返回 Promise<boolean>, 同 faceDetector 范式 —
      // FaceDetectService:79-83 严谨路径 await 成功后再 doSegmentation)
      const inited: boolean = await subjectSegmentation.init();
      if (!inited) {
        L.warn('VideoEffects: 分割 init 返回 false, 按不支持降级');
        return undefined;
      }
      try {
        // SegmentationConfig: maxCount=1 (通话背景虚化场景单人主体, 默认 6 冗余增耗时),
        // enableSubjectDetails=false (只需 fullSubject), enableSubjectForegroundImage=true
        // (显式要求前景图 — 该字段为「是否需要」开关, 不传时前景图返回行为依赖 SDK 默认值,
        // 显式置 true 避免空返回)
        const config: subjectSegmentation.SegmentationConfig = {
          maxCount: 1,
          enableSubjectDetails: false,
          enableSubjectForegroundImage: true,
        };
        const visionInfo: subjectSegmentation.VisionInfo = { pixelMap: pm };
        const result: subjectSegmentation.SegmentationResult = await subjectSegmentation.doSegmentation(visionInfo, config);
        // subjectCount=0 (无主体/非人像场景) → 无虚化意义, 返回 undefined 由调用方降级
        if (result.subjectCount < 1) {
          L.info('VideoEffects: 未检出主体 (subjectCount=0), 跳过虚化');
          return undefined;
        }
        fg = result.fullSubject.foregroundImage;
        if (fg === undefined) {
          L.warn('VideoEffects: 前景图为空 (enableSubjectForegroundImage 未生效), 跳过虚化');
          return undefined;
        }
        // ② 整图高斯模糊 → 模糊背景 (createEffect→blur→getPixelMap 三步链式,
        // 官方示例语义; blur 半径为像素值, 越大越糊; 返回值即新 PixelMap)
        const filter: effectKit.Filter = effectKit.createEffect(pm);
        const blurred: image.PixelMap = filter.blur(this.clampRadius(radius)).getPixelMap();
        try {
          // ③ 前景合成: 以模糊图为画布目标, 把含 alpha 的前景绘制到画布 (默认画刷
          // SRC_OVER 混合, drawing.d.ts Canvas 构造语义; dstRect 铺满整幅 —
          // 前景与输入同分辨率时逐像素对齐, 尺寸不一致时由绘制缩放兜底)
          const canvas: drawing.Canvas = new drawing.Canvas(blurred);
          const info: image.ImageInfo = blurred.getImageInfoSync();
          const dstRect: common2D.Rect = {
            left: 0,
            top: 0,
            right: info.size.width,
            bottom: info.size.height,
          };
          canvas.drawImageRect(fg, dstRect);
          return blurred;
        } catch (e) {
          // 合成失败: 释放已产出的模糊图再降级 (防泄漏; 成功路径的返回图由调用方释放)
          try {
            blurred.release();
          } catch (e2) {
            L.warn('VideoEffects: 模糊图释放失败 %{public}s', JSON.stringify(e2));
          }
          L.warn('VideoEffects: 前景合成失败 %{public}s', JSON.stringify(e));
          return undefined;
        }
      } finally {
        // 官方建议: 分割完成后必须 release 释放端侧模型资源 (d.ts 语义同 faceDetector,
        // 失败忽略)
        try {
          await subjectSegmentation.release();
        } catch (e) {
          L.warn('VideoEffects: 分割 release 失败 %{public}s', JSON.stringify(e));
        }
      }
    } catch (e) {
      // 陷阱: 错误码 200=运行超时 (d.ts throws 声明, 语义同 faceDetector:110-111 注释);
      // 端侧模型加载/运行失败 → 静默降级, 由调用方走原流程
      L.warn('VideoEffects: 分割/虚化失败 %{public}s', JSON.stringify(e));
      return undefined;
    } finally {
      this.busy = false;
    }
  }

  /** 模糊半径钳制 (effectKit blur 半径语义为像素; 越界值防异常输入, 不抛错) */
  private clampRadius(radius: number): number {
    if (!Number.isFinite(radius)) {
      return DEFAULT_BLUR_RADIUS;
    }
    const r: number = Math.max(1, Math.min(64, Math.floor(radius)));
    return r;
  }
}

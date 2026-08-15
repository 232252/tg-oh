import { Logger } from './Logger';
import { deviceInfo } from '@kit.BasicServicesKit';

const L: Logger = Logger.module('ScreenShareService');

/**
 * 屏幕共享服务 (system/ 适配层) — R54 F04 调研落地 + 降级门控。
 *
 * ============================ 调研结论 (R54 F04, 全部经 harmonyos-docs 核验) ============================
 * 1. 模块名更正: 任务书中的 @kit.ScreenCaptureKit 不存在 — 屏幕采集属 Media Kit:
 *    - ArkTS: media.AVScreenCaptureRecorder (API 12+, createAVScreenCaptureRecorder,
 *      SystemCapability.Multimedia.Media.AVScreenCapture) — 仅「文件(fd)输出」, 无码流/surface
 *      输出接口 (using-avscreencapture-ArkTs.md: 配置 fd + startRecording 落 MP4 文件)。
 *    - C API: OH_AVScreenCapture (API 17+, native_avscreen_capture.so) — 支持原始码流输出
 *      (OH_ORIGINAL_STREAM + AcquireVideoBuffer → OH_NativeBuffer), 可用作帧源, 但需 NAPI C++ 桥。
 * 2. 系统通话策略冲突 (两层, 均实测文档):
 *    - 通话中启动录屏 → AV_SCREEN_CAPTURE_ERR_OPERATE_NOT_PERMIT (avscreencapture-faqs.md:24);
 *    - 录制中进入通话/来电 → 自动停止 + 上报 SCREENCAPTURE_STATE_STOPPED_BY_CALL
 *      (using-avscreencapture-ArkTs.md:17);
 *    - API 20+ 的 OH_AVScreenCapture_StrategyForKeepCaptureDuringCall 仅 C API 且只针对
 *      「蜂窝通话」(avscreencapture-c-custom-scenarios.md:18-22) — 本应用 VoIP 通话不覆盖。
 * 3. 帧注入缺口 (决定性): @ohos/webrtc (libohos_webrtc.so, webrtc.d.ts) 提供
 *    PeerConnectionFactory.createVideoSource(constraints, isScreencast) (:1018) 与
 *    createVideoTrack(id, source) (:1019) — screencast 标志位存在 (libwebrtc 屏幕共享轨语义),
 *    但 VideoSource 接口 (:785-787) 仅 oncapturerstarted/oncapturerstopped 事件, 无任何
 *    PushFrame/AddSink 类公开 API → C API 取到的 OH_NativeBuffer 帧无法注入 libwebrtc 视频源。
 *    补齐需 NAPI C++ 桥直调 libwebrtc 内部 VideoSource (tgcall 同量级 native 工程)。
 * 4. TDLib 信令: 1:1 通话 (CallController 路径) 无屏幕共享 API — td_api.h 仅有群呼 4 方法
 *    (startGroupCallScreenSharing :62170 / toggleGroupCallScreenSharingIsPaused :63235 /
 *    endGroupCallScreenSharing :46759 / groupCallDataChannelScreenSharing :11446), 不适用于
 *    1:1 通话 (屏幕共享属 tgcalls 媒体层能力, 本应用媒体层为 @ohos/webrtc, 同前端互操作注)。
 *
 * ============================ 降级方案 (能力不足, 实现可行子集) ============================
 * 现状: 通话中屏幕共享无法完整实现 (三层阻断: 系统通话中断录屏 / ArkTS 无码流输出 /
 *       webrtc 无外部帧注入)。本服务交付:
 *   a. 能力探测双闸门 (isScreenCaptureApiAvailable / isInCallSharingSupported);
 *   b. 通话中共享的调用契约 (startInCallScreenShare/stopInCallScreenShare) — 当前恒返回
 *      false 并登记原因, CallController.setScreenSharingEnabled 以此为准降级提示;
 *   c. 解锁路径 (文档化): 落地 NAPI C++ 桥 (native_avscreen_capture 码流 → libwebrtc
 *      VideoSource 帧注入 + addTrack(isScreencast 源)) 后, 本服务内部实现替换即可,
 *      上层 CallController/CallScreen 门控随 isInCallSharingSupported() 自动点亮, 无需改 UI。
 * 不破坏既有功能: 门控返回 false 时上层按钮不渲染 (CallScreen), 无任何行为回归。
 */

export class ScreenShareService {
  private static instance: ScreenShareService;
  /** 系统能力串: 官方参考文档权威值 (arkts-apis-media-AVScreenCaptureRecorder.md init:
   *  「系统能力: SystemCapability.Multimedia.Media.AVScreenCapture」, canIUse 用) */
  private static readonly CAPABILITY: string = 'SystemCapability.Multimedia.Media.AVScreenCapture';
  /** AVScreenCaptureRecorder 首批接口 API 12 起 (arkts-apis-media-AVScreenCaptureRecorder.md
   *  Interface 说明); 项目 compatibleSdk 6.0.2(22), 正常设备均满足, 守卫仅防异常探测 */
  private static readonly MIN_API: number = 12;

  static getInstance(): ScreenShareService {
    if (!ScreenShareService.instance) {
      ScreenShareService.instance = new ScreenShareService();
    }
    return ScreenShareService.instance;
  }

  /** 闸门一: 录屏系统能力是否可用 (AVScreenCaptureRecorder, API 12+ 设备为 true)。
   *  仅表示「系统有录屏能力」, 不代表「通话中可共享」 — 后者见 isInCallSharingSupported */
  isScreenCaptureApiAvailable(): boolean {
    try {
      // canIUse 为全局能力查询 API (LiveViewService.isSupported 同款范式); 能力串取
      // 官方参考文档 @syscap 权威值, 猜测值会导致 canIUse 恒 false; 叠加 API 版本下限
      // (AVScreenCaptureRecorder 首批接口 API 12 起) 双保险, 防个别设备 canIUse 误报
      return canIUse(ScreenShareService.CAPABILITY) &&
        deviceInfo.sdkApiVersion >= ScreenShareService.MIN_API;
    } catch (e) {
      L.warn('ScreenShare: 能力探测异常, 按不支持处理: %{public}s', JSON.stringify(e));
      return false;
    }
  }

  /** 闸门二: 通话中屏幕共享整体能力 — R54 F04 起恒返回 false (诚实门控, 见类头调研结论):
   *  1. 系统通话策略: 通话中录屏被停/禁止 (SCREENCAPTURE_STATE_STOPPED_BY_CALL,
   *     AV_SCREEN_CAPTURE_ERR_OPERATE_NOT_PERMIT); 豁免策略 (StrategyForKeepCaptureDuringCall)
   *     仅 C API 且针对蜂窝通话;
   *  2. ArkTS 录屏 API 仅文件输出, 无码流取帧通道;
   *  3. @ohos/webrtc VideoSource 无外部帧注入公开 API, C API 帧无法进 libwebrtc 轨。
   *  解锁路径 (文档化降级): NAPI C++ 桥落地后改为「闸门一 && native 桥可用」,
   *  CallController/CallScreen 无需改动即随本闸门点亮。 */
  isInCallSharingSupported(): boolean {
    return false;
  }

  /** 通话中开始屏幕共享 — 当前能力不足恒返回 false (调用方按不支持提示, 不破坏通话);
   *  未来 NAPI 桥落地: 此处接入 C API 码流采集 → libwebrtc VideoSource 帧注入 →
   *  createVideoTrack(isScreencast) → pc.addTrack, 返回 true */
  async startInCallScreenShare(): Promise<boolean> {
    if (!this.isInCallSharingSupported()) {
      L.warn('ScreenShare: 通话中屏幕共享不可用 (系统通话中断策略/无码流输出/webrtc 无帧注入 API), 见类头调研');
      return false;
    }
    // 解锁点占位: NAPI 桥就绪后在此实现 (见类头降级方案 c)
    L.warn('ScreenShare: 未实现 (NAPI 桥未落地)');
    return false;
  }

  /** 停止通话中屏幕共享 (能力不足时无操作, 幂等) */
  async stopInCallScreenShare(): Promise<void> {
    if (!this.isInCallSharingSupported()) {
      return;
    }
    // 解锁点占位: 停码流采集 + 释放帧源 (同 startInCallScreenShare)
  }
}

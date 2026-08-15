/**
 * PiPService — 画中画服务 (R64 自 core/system/PiPService.ets 重建)
 *
 * 迁移来源: commons/core/src/main/ets/system/PiPService.ets (全文件逐字迁移)。
 * import 变化: MediaPlayer/PlayerState/PlayerStateListener 改自本模块
 * (core/MediaPlayer.ets + core/PlayerEvents.ets); CallController/rs 改自 '@tgoh/core'。
 * 旧文件对 MediaPlayer 的调用点 (getInstance/updateSurface/isPlayingPath/resume/pause/
 * seekRelative/onStateChange/removeStateListener) 语义逐条保留。
 */
import { PiPWindow, window } from '@kit.ArkUI';
import { typeNode, UIContext } from '@kit.ArkUI';
import { common } from '@kit.AbilityKit';
import { CallController, CallInfo, CallListener, CallPhase } from '@tgoh/core';
import { rs } from '@tgoh/core';
import { MediaPlayer } from '../core/MediaPlayer';
import { PlayerState, PlayerStateListener } from '../core/PlayerEvents';

/**
 * XComponent surface 生命周期控制器。
 * ArkTS 禁止直接重赋值 XComponentController 方法 (arkts-no-method-reassignment),
 * 官方方式为继承覆盖 onSurfaceCreated — surface 就绪回调在此注入处理器。
 */
class PipSurfaceController extends XComponentController {
  private onSurfaceCreatedHandler: ((surfaceId: string) => void) | undefined = undefined;
  setOnSurfaceCreatedHandler(cb: ((surfaceId: string) => void) | undefined): void {
    this.onSurfaceCreatedHandler = cb;
  }
  onSurfaceCreated(surfaceId: string): void {
    if (this.onSurfaceCreatedHandler) {
      this.onSurfaceCreatedHandler(surfaceId);
    }
  }
}

/**
 * 画中画 (PiP) 服务 — 视频媒体查看器退后台/小窗播放 + 通话画中画
 *
 * 鸿蒙 API: @kit.ArkUI PiPWindow + typeNode.XComponent (API 12)
 * 模板:
 *   - PiPTemplateType.VIDEO_PLAY: 视频播放 (PLAY_PAUSE + FAST_FORWARD_BACKWARD)
 *   - PiPTemplateType.VIDEO_CALL: 通话 (MICROPHONE_SWITCH + HANG_UP_BUTTON)
 *     (无 VOICE_CHAT 专用模板, VIDEO_CALL 模板含静音/挂断控件, 完美适配语音通话)
 *
 * 工作流 (视频):
 *  1. MediaViewer 全屏播放视频时, 用户点"画中画"按钮 → start()
 *  2. 本服务用 typeNode.createNode 创建一个 XComponent 节点作为 PiP 窗口内容
 *  3. PiPWindow.create(config, contentNode) 建立小窗 → startPiP() 显示
 *  4. MediaPlayer.updateSurface(pipSurfaceId) 把视频渲染切到 PiP 窗口的 surface
 *  5. 小窗控件 (播放/暂停/快进/快退) → controlEvent 回调 → 操作 MediaPlayer
 *  6. 用户关闭 PiP (点×/拖入垃圾桶/stopPiP) → stateChange(STOPPED) → onClose (调用方停播收尾)
 *  7. 用户点小窗/还原按钮 → stateChange(ABOUT_TO_RESTORE) → onRestore (还原全屏续播,
 *     由调用方重建 surface 并 updateSurface; 未注册时回退 onClose 停播, 防隐形播放)
 *
 * 工作流 (通话):
 *  1. 通话中 (Talking) 用户退后台 → startCallPiP()
 *  2. 用 VIDEO_CALL 模板创建 PiP 窗口 (含静音/挂断控件)
 *  3. 控件事件 → controlEvent 回调 → 静音切换/挂断
 *  4. 通话结束 → stopCallPiP()
 *
 * 降级策略: PiP 创建/启动失败 → 静默失败, 不影响现有全屏播放/通话。
 */
export class PiPService {
  private static instance: PiPService;
  // 宽松类型: 跨 API 版本兼容 (PiPController 方法签名稳定, 枚举名有差异)
  private pipController: PiPWindow.PiPController | undefined;
  private contentNode: typeNode.XComponent | undefined;
  private xcController: PipSurfaceController = new PipSurfaceController();
  private currentVideoPath: string = '';
  /** PiP 关闭回调 (点×/拖入垃圾桶/系统关闭 → 通知调用方停播收尾) */
  onClose: (() => void) | undefined;
  /** PiP 还原回调 (用户点小窗/还原按钮 → 通知调用方重建全屏 surface 并续播;
   *  未注册时还原路径回退 onClose 停播折中, 防隐形播放; 注册方: MediaViewer 第二轮接入) */
  onRestore: (() => void) | undefined;
  private inPiP: boolean = false;
  /** 通话 PiP 控制器 (与视频 PiP 分离, 互斥) */
  private callPipController: PiPWindow.PiPController | undefined;
  private inCallPiP: boolean = false;
  private callPipMuted: boolean = false;
  /** 通话状态订阅 (P2-06: App 内改静音 → 联动 PiP 小窗控件图标; startCallPiP 注册, handleCallPiPEnd 退订) */
  private callStateListener: CallListener = {
    onStateChange: (info: CallInfo): void => {
      // R64-V3 去直连: 通话结束 (phase=Ended) → 停止通话 PiP (原 core CallController
      // hangUp/远端结束两路径直调本服务 stopCallPiP, 直连已删; 两路径 emit() 前均置
      // phase=Ended, 本监听在通话 PiP 激活期间必已注册 → 感知终态自行收尾。
      // stopCallPiP 幂等: 未进 PiP / 已停时 no-op, 内部 handleCallPiPEnd 退订本监听)
      if (info.phase === CallPhase.Ended) {
        this.stopCallPiP().catch(() => {});
        return;
      }
      if (!this.inCallPiP || !this.callPipController) {
        return;
      }
      // 静音一致则跳过 — 防 PiP 控件自身触发 setMuted 的 emit 造成回环
      if (info.muted === this.callPipMuted) {
        return;
      }
      this.callPipMuted = info.muted;
      try {
        // 官方语义: updatePiPControlStatus(controlType, status) 回写控件状态
        // (MICROPHONE_SWITCH: PLAY=麦克风打开, PAUSE=静音, 与 startCallPiP 初值同步一致)
        this.callPipController.updatePiPControlStatus(
          PiPWindow.PiPControlType.MICROPHONE_SWITCH,
          info.muted ? PiPWindow.PiPControlStatus.PAUSE : PiPWindow.PiPControlStatus.PLAY);
      } catch (e) {
        // 控件状态同步失败忽略
      }
    }
  };
  /** 视频 PiP 播放态 → 小窗播放/暂停按钮图标回写 (P1-01 反向同步; cleanup 时退订) */
  private videoPiPStateCb: PlayerStateListener = (s: PlayerState): void => {
    if (!this.inPiP) {
      return;
    }
    try {
      this.pipController?.updatePiPControlStatus(
        PiPWindow.PiPControlType.VIDEO_PLAY_PAUSE,
        s === PlayerState.Playing ? PiPWindow.PiPControlStatus.PLAY : PiPWindow.PiPControlStatus.PAUSE);
    } catch (e) {
      // 回写失败忽略
    }
  };

  static getInstance(): PiPService {
    if (!PiPService.instance) {
      PiPService.instance = new PiPService();
    }
    return PiPService.instance;
  }

  /** 当前是否处于 PiP 小窗状态 */
  isInPiP(): boolean {
    return this.inPiP;
  }

  /** 当前 PiP 承载的视频路径 (还原全屏时复用) */
  getCurrentVideoPath(): string {
    return this.currentVideoPath;
  }

  /** 当前 XComponent controller (供调用方读取 PiP surfaceId) */
  getXComponentController(): XComponentController {
    return this.xcController;
  }

  /**
   * 启动 PiP 画中画小窗。
   * @param context UIAbilityContext (来自 EntryAbility / 页面 getContext)
   * @param videoPath 当前全屏播放的视频本地路径
   * @param onClose PiP 关闭时回调 (点×/拖入垃圾桶/系统关闭 → 调用方停播收尾;
   *                还原续播请另行注册 onRestore)
   * @returns true=成功进入 PiP; false=创建失败 (调用方应保持现状)
   */
  async start(context: common.UIAbilityContext, videoPath: string, onClose: () => void): Promise<boolean> {
    if (this.inPiP) {
      // 已在 PiP, 仅更新回调与路径
      this.currentVideoPath = videoPath;
      this.onClose = onClose;
      return true;
    }
    // 防御性校验 (P3-09): 仅当 MediaPlayer 正在播放该路径时才进 PiP —
    // 路径不匹配/播放器已释放时 surface 无内容 (黑窗), 直接拒绝由调用方保持全屏
    if (!MediaPlayer.getInstance().isPlayingPath(videoPath)) {
      return false;
    }
    this.currentVideoPath = videoPath;
    this.onClose = onClose;
    try {
      // 1. 创建 XComponent 节点 (PiP 窗口的渲染内容) — 必须带 options 绑定 controller,
      //    否则 xcController.getXComponentSurfaceId() 恒为空, 视频无法切到 PiP surface
      //    非组件场景无 this.getUIContext(), 从当前窗口取 UIContext (API 12+)
      const lastWindow: window.Window = await window.getLastWindow(context);
      const uiContext: UIContext = lastWindow.getUIContext();
      const xcOptions: XComponentOptions = {
        type: XComponentType.SURFACE,
        controller: this.xcController,
      };
      this.contentNode = typeNode.createNode(uiContext, 'XComponent', xcOptions) as typeNode.XComponent;
      if (!this.contentNode) {
        return false;
      }
      // surface 创建完成回调 — 在 PiP surface 就绪后再把视频渲染切过去
      // (回调自带 surfaceId, 无需再查 getXComponentSurfaceId; 经子类覆盖注入)
      this.xcController.setOnSurfaceCreatedHandler((surfaceId: string): void => {
        if (surfaceId.length > 0) {
          MediaPlayer.getInstance().updateSurface(surfaceId);
        }
      });
      // 2. 构建 PiP 配置 (VIDEO_PLAY 模板 + 播放/快进退控件组)
      const config: PiPWindow.PiPConfiguration = {
        context: context,
        componentController: this.xcController,
        templateType: PiPWindow.PiPTemplateType.VIDEO_PLAY,
        controlGroups: [
          // VIDEO_PLAY 模板自带播放/暂停按钮, 附加快进退控件组
          PiPWindow.VideoPlayControlGroup.FAST_FORWARD_BACKWARD
        ]
      };
      // 3. 创建 PiP 控制器 (传入 XComponent 节点作为内容)
      this.pipController = await PiPWindow.create(config, this.contentNode);
      if (!this.pipController) {
        return false;
      }
      // 4. 监听 PiP 生命周期: stateChange(STOPPED) = PiP 真正关闭 (点×/拖入垃圾桶/stopPiP)
      //    (activeStatusChange 的 false 仅表示收入侧边栏, 视频仍在小窗播放, 不触发结束)
      try {
        this.pipController.on('stateChange', (state: PiPWindow.PiPState, reason: string) => {
          if (state === PiPWindow.PiPState.STOPPED) {
            this.handlePiPEnd();
          } else if (state === PiPWindow.PiPState.ABOUT_TO_RESTORE) {
            // P2-02 还原: 用户点击 PiP 窗口/还原按钮 (无还原按钮时可点击窗口触发,
            // d.ts PiPState.ABOUT_TO_RESTORE=5) → 停止小窗, 走还原路径。
            // 调用方注册 onRestore (可重建 surface 续播) → 不触发 onClose 停播;
            // 未注册 → 回退旧折中 onClose 停播 (进 PiP 时 MediaViewer 已自毁,
            // surface 不可复用, 防视频在无 surface 下"隐形播放")。
            // 幂等: 还原后系统收窗还会触发 STOPPED, handlePiPEnd 的 wasInPiP 守卫防重复回调。
            this.handlePiPRestore();
          }
        });
      } catch (e) {
        // on 注册失败不影响 startPiP
      }
      // 5. 监听控件事件 (播放/暂停/快进/快退 — 官方语义 (js-apis-pipWindow.md
      //    on('controlEvent') 示例): VIDEO_PLAY 模板按钮点击经 controlEvent 交
      //    应用自行控制 AVPlayer, 不注册则小窗控件全部无响应)
      try {
        this.pipController.on('controlEvent', (param: PiPWindow.ControlEventParam) => {
          this.handleVideoPiPControl(param);
        });
      } catch (e) {
        // controlEvent 注册失败不影响 startPiP
      }
      // 反向同步: 播放态变化 → 回写小窗播放/暂停图标 (播完/暂停/错误时按钮态与实际一致)
      try {
        MediaPlayer.getInstance().onStateChange(this.videoPiPStateCb);
      } catch (e) {
        // 状态订阅失败忽略
      }
      // 6. 启动 PiP 小窗
      await this.pipController.startPiP();
      // 7. XComponent surface 就绪 → 切 MediaPlayer 渲染到 PiP surface
      const pipSurfaceId: string = this.xcController.getXComponentSurfaceId();
      if (pipSurfaceId.length > 0) {
        MediaPlayer.getInstance().updateSurface(pipSurfaceId);
      }
      // 8. 允许退后台自动保持 PiP
      try {
        this.pipController.setAutoStartEnabled(true);
      } catch (e) {
        // setAutoStartEnabled 跨版本可选, 失败忽略
      }
      this.inPiP = true;
      return true;
    } catch (e) {
      // 创建/启动失败 → 清理, 不影响现有播放
      this.cleanup();
      return false;
    }
  }

  /** 主动停止 PiP (用户从全屏关闭或切换视频时) */
  async stop(): Promise<void> {
    if (!this.inPiP || !this.pipController) {
      return;
    }
    try {
      await this.pipController.stopPiP();
    } catch (e) {
      // ignore
    }
    this.handlePiPEnd();
  }

  /** 处理视频 PiP 控件事件 (播放/暂停/快进/快退, P1-01) */
  private handleVideoPiPControl(param: PiPWindow.ControlEventParam): void {
    if (!this.inPiP) {
      return;
    }
    // status 为可选字段 (d.ts: status?: PiPControlStatus), 先取再比较防 undefined
    const status = param.status;
    if (param.controlType === PiPWindow.PiPControlType.VIDEO_PLAY_PAUSE) {
      // 官方语义 (js-apis-pipWindow.md on('controlEvent') 示例): 暂停/播放控件被
      // 点击时应用须自行开始/停止视频 (模板只发事件不操作播放器);
      // MediaPlayer.pause/resume 内置状态守卫 (非 Playing/Paused 态自动 no-op)
      if (status === PiPWindow.PiPControlStatus.PLAY) {
        MediaPlayer.getInstance().resume();
      } else if (status === PiPWindow.PiPControlStatus.PAUSE) {
        MediaPlayer.getInstance().pause();
      }
    } else if (param.controlType === PiPWindow.PiPControlType.FAST_FORWARD
      || param.controlType === PiPWindow.PiPControlType.FAST_BACKWARD) {
      // FAST_FORWARD_BACKWARD 控件组 (VideoPlayControlGroup=102) 的点击回调为
      // 独立类型 FAST_FORWARD(3)/FAST_BACKWARD(4) (d.ts PiPControlType);
      // 快进退幅度对齐媒体中心默认 15s, seekRelative 内部按当前播放位置
      // 偏移并 clamp 到 [0, 总时长]
      const delta: number = param.controlType === PiPWindow.PiPControlType.FAST_FORWARD ? 15000 : -15000;
      MediaPlayer.getInstance().seekRelative(delta);
    }
  }

  /**
   * PiP 还原处理 (ABOUT_TO_RESTORE): 停止小窗。
   * - 调用方注册了 onRestore → 不触发 onClose (停播), 交 onRestore 重建全屏 surface
   *   并 updateSurface 续播 (还原全屏并续播, 跨文件: MediaViewer 第二轮接入);
   * - 未注册 → 回退旧折中 (onClose 停播收尾), 防视频在无 surface 下隐形播放。
   * 同步执行, 不 await stopPiP: 还原路径下系统即将关闭 PiP 窗口, stopPiP 可能已不可用,
   * 失败交由系统收尾 (与旧 stop() 行为一致, 失败忽略)。
   */
  private handlePiPRestore(): void {
    if (this.inPiP && this.pipController) {
      try {
        this.pipController.stopPiP().catch(() => {});
      } catch (e) {
        // 还原路径 stopPiP 可能已不可用, 忽略
      }
    }
    if (this.onRestore) {
      const cb = this.onRestore;
      this.onRestore = undefined;
      this.onClose = undefined;
      // fireClose=false: 不清算播放器, 交 onRestore 续播
      this.handlePiPEnd(false);
      try {
        cb();
      } catch (e) {
        // ignore
      }
    } else {
      this.handlePiPEnd();
    }
  }

  /** PiP 结束的统一清理 (主动 stop / 系统关闭 / 还原都走这里);
   *  fireClose=false (还原续播路径): 不触发 onClose, 播放器交由调用方续播 */
  private handlePiPEnd(fireClose: boolean = true): void {
    const wasInPiP = this.inPiP;
    this.inPiP = false;
    this.cleanup();
    // 通知调用方收尾 (仅在实际处于 PiP 时回调, 避免重复)
    if (wasInPiP && fireClose && this.onClose) {
      const cb = this.onClose;
      this.onClose = undefined;
      try {
        cb();
      } catch (e) {
        // ignore
      }
    }
  }

  /** 清理 PiP 资源 (controller/contentNode) */
  private cleanup(): void {
    if (this.pipController) {
      try {
        this.pipController.off('stateChange');
        this.pipController.off('controlEvent');
      } catch (e) {
        // ignore
      }
    }
    // 退订播放态监听 (防旧闭包悬挂/迟到的状态回调误写已销毁的控件)
    MediaPlayer.getInstance().removeStateListener(this.videoPiPStateCb);
    this.pipController = undefined;
    // 清空 surface 回调 (dispose 后不再触发, 防旧闭包悬挂)
    this.xcController.setOnSurfaceCreatedHandler(undefined);
    if (this.contentNode) {
      try {
        this.contentNode.dispose();
      } catch (e) {
        // ignore
      }
      this.contentNode = undefined;
    }
  }

  // ==================== 通话画中画 ====================

  /** 当前是否处于通话 PiP 状态 */
  isCallPiP(): boolean {
    return this.inCallPiP;
  }

  /**
   * 启动通话画中画 (语音/视频通话退后台小窗)
   * 使用 VIDEO_CALL 模板 (含静音/挂断控件), 无需 XComponent (纯语音无视频渲染)
   * @param context UIAbilityContext
   * @returns true=成功; false=创建失败
   */
  async startCallPiP(context: common.UIAbilityContext): Promise<boolean> {
    if (this.inCallPiP) return true;
    if (this.inPiP) {
      // 视频 PiP 占用中, 先关闭
      await this.stop();
    }
    try {
      const config: PiPWindow.PiPConfiguration = {
        context: context,
        componentController: new XComponentController(),
        templateType: PiPWindow.PiPTemplateType.VIDEO_CALL,
        controlGroups: [
          PiPWindow.VideoCallControlGroup.MICROPHONE_SWITCH,
          PiPWindow.VideoCallControlGroup.HANG_UP_BUTTON,
        ]
      };
      // 单参重载 (contentNode 参数不能为空, 传 undefined 会 401 参数错误 → 恒失败)
      this.callPipController = await PiPWindow.create(config);
      if (!this.callPipController) {
        return false;
      }
      // 监听 PiP 生命周期: stateChange(STOPPED) = PiP 关闭 (activeStatusChange 的
      // false 仅表示收入侧边栏, 通话仍在进行, 不触发结束)
      try {
        this.callPipController.on('stateChange', (state: PiPWindow.PiPState, reason: string) => {
          if (state === PiPWindow.PiPState.STOPPED) {
            this.handleCallPiPEnd();
          } else if (state === PiPWindow.PiPState.ABOUT_TO_RESTORE) {
            // P2-03 通话还原: 关闭小窗, 通话继续 (通话页面由前台 UI 层恢复展示)
            this.stopCallPiP().catch(() => {});
          }
        });
      } catch (e) {
        // on 注册失败不影响 startPiP
      }
      // 监听控件事件 (静音切换/挂断)
      try {
        this.callPipController.on('controlEvent', (param: PiPWindow.ControlEventParam) => {
          this.handleCallPiPControl(param);
        });
      } catch (e) {
        // controlEvent 注册失败忽略
      }
      await this.callPipController.startPiP();
      // 同步当前静音状态到小窗控件 (PLAY=麦克风打开, PAUSE=静音)
      try {
        this.callPipController.updatePiPControlStatus(
          PiPWindow.PiPControlType.MICROPHONE_SWITCH,
          CallController.getInstance().isMuted()
            ? PiPWindow.PiPControlStatus.PAUSE
            : PiPWindow.PiPControlStatus.PLAY);
      } catch (e) {
        // 控件状态同步失败忽略
      }
      try {
        this.callPipController.setAutoStartEnabled(true);
      } catch (e) {
        // setAutoStartEnabled 跨版本可选
      }
      // 注册通话状态订阅 (P2-06): App 内改静音 → 联动小窗控件图标 (FIX-B4 反向)。
      // setListener 注册即同步 emit 一次 (与上方初值同步一致, 值相同则静默);
      // handleCallPiPEnd 以同实例再次 setListener 退订 (toggle 语义)
      CallController.getInstance().setListener(this.callStateListener);
      this.inCallPiP = true;
      return true;
    } catch (e) {
      this.cleanupCallPiP();
      return false;
    }
  }

  /** 处理通话 PiP 控件事件 (静音/挂断) */
  private handleCallPiPControl(param: PiPWindow.ControlEventParam): void {
    const ctrlType = param.controlType;
    const status = param.status;
    if (ctrlType === PiPWindow.PiPControlType.MICROPHONE_SWITCH) {
      // 文档语义: status=PLAY(1)=麦克风打开, PAUSE(0)=关闭(静音)
      this.callPipMuted = status === PiPWindow.PiPControlStatus.PAUSE;
      CallController.getInstance().setMuted(this.callPipMuted);
    } else if (ctrlType === PiPWindow.PiPControlType.HANG_UP_BUTTON) {
      // 挂断
      CallController.getInstance().hangUp(rs('call_pip_hangup', '用户从 PiP 挂断'));
      this.handleCallPiPEnd();
    }
  }

  /** 主动停止通话 PiP (通话结束时由 CallController 调用) */
  async stopCallPiP(): Promise<void> {
    if (!this.inCallPiP || !this.callPipController) return;
    try {
      await this.callPipController.stopPiP();
    } catch (e) {
      // ignore
    }
    this.handleCallPiPEnd();
  }

  /** 通话 PiP 结束清理 (幂等: 主动结束 + 系统 STOPPED 双路径可能重复调用, 守卫防重复退订 —
   *  setListener 为 toggle 语义, 重复调用会把监听重新加回) */
  private handleCallPiPEnd(): void {
    if (!this.inCallPiP) {
      return;
    }
    this.inCallPiP = false;
    this.callPipMuted = false;
    // 退订通话状态订阅 (setListener toggle 语义: 同实例再传即删除)
    CallController.getInstance().setListener(this.callStateListener);
    this.cleanupCallPiP();
  }

  /** 清理通话 PiP 资源 */
  private cleanupCallPiP(): void {
    if (this.callPipController) {
      try {
        this.callPipController.off('controlEvent');
      } catch (e) { /* ignore */ }
      try {
        this.callPipController.off('stateChange');
      } catch (e) { /* ignore */ }
    }
    this.callPipController = undefined;
  }
}

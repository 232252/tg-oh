// R64-2a: 自 ui/panels/TGVideoBubble.ets 迁入 (纯移动)
/**
 * PC 风视频/GIF/videonote 消息气泡 (只含媒体主体, 不含 caption/反应/状态行 — 由父级 MediaBubble 渲染)。
 * 从 MediaBubble 视频分支抽出。
 * v3 契约 §2.2/§2.3 + UI §4.3/§4.4: 单击封面主路径 = 打开查看器 MediaViewerSession.open
 * (唯一入口; 不再以气泡内 startVideo 播放当主路径 — 已舍; 未下载 path='' fileId>0 同样可打开);
 * 查看器打开期间本气泡让权 (isOpen=true → showVideo=false 不 play, GIF 静音小窗同样停)。
 * - 封面态 TGVideoCoverView (▶ + 时长保留) / 播放态 TGVideoPlayerSurface
 * - GIF 动画消息 (stickerFormat='gif') 已下载到本地时, 进入视野自动播放 (onVisibleAreaChange, 默认静音, PC_05)
 * - 09-2: videonote 环形进度弧可拖动 seek (PC SeekDot 交互: 拖动中暂停, 松手 seek 并续播)
 * props: msg (消息) / selectMode (多选模式: 播放/全屏/点画面让位给行 onClick 切换选中) /
 *         onOpenViewer (保留兼容父级调用点; v3 起本组件不再调用 — 封面/全屏/重试/密聊快击均直连 Session)
 * 渲染编排: 封面态 TGVideoCoverView / 播放态 TGVideoPlayerSurface, 本组件持有播放器订阅与自动播编排。
 */
import { TGMessage, MessageType, createDefaultMessage, rs } from '@tgoh/core';
import { MediaStore } from '@tgoh/core';
import { MediaPlayer, PlayerState, PlayerProgressListener, PlayerStateListener } from '@tgoh/video'; // R64-V3: 播放器迁 @tgoh/video
import { MediaContainer } from '@tgoh/video'; // v5 契约 4.3: 容器头探测 (WebM/AVI 小框起播前拦截); R64-V3 迁 @tgoh/video
import { AppConfig } from '@tgoh/core';
import { FileSaver } from '@tgoh/core'; // R6: 显式下载完成自动转存公共 Download (Download/org.tgoh.app/, 零权限 DOWNLOAD 模式)
import { AppContext, ImageUtil } from '@tgoh/core';
import { CoverExtractor } from '@tgoh/video'; // R64-V3: 封面抽帧迁 @tgoh/video
import { History } from '@tgoh/core';
import { MediaViewerSession, ViewerItem } from '@tgoh/video'; // R64-V3: 查看器会话迁 @tgoh/video
import { image } from '@kit.ImageKit'; // R54 D3: PixelMap → JPEG 落盘 (封面 path 语义; 抽帧经 CoverExtractor)
import { fileIo as fs } from '@kit.CoreFileKit'; // R54 D3: 封面落盘
import { SYM_LOCK, SYM_REFRESH } from '@tgoh/uicomponents';
import { BubbleSurfaceController } from './BubbleSurfaceController';
import { TGVideoCoverView } from './TGVideoCoverView';
import { TGVideoPlayerSurface } from './TGVideoPlayerSurface';

@ReusableV2
@ComponentV2
export struct TGVideoBubble {

  @Param msg: TGMessage = createDefaultMessage(0, '', false);
  /** 多选模式: 内容点击让位给行 onClick 切换选中 */
  @Param selectMode: boolean = false;
  /** v3 契约 §2.2: 单击封面已直连 MediaViewerSession.open (见 openViewer), 本回调保留
   *  仅为兼容父级调用点 (MediaBubbleContent/MessageRow 仍传参; 相册/文档等其余入口仍走
   *  HistoryPanel.openViewerAt → Session, 本回调对视频路径已不再被调用, 父链可择期清理) */
  @Param onOpenViewer: (path: string, isVideo: boolean, fileId: number) => void = () => {};
  /** 09-3: 转录按钮动作上抛 (F10 同 TGVoiceBubble 模式: 'speech' → 行级 HistoryActions 分类:
   *  403/PREMIUM 弹 Premium 限制弹窗; 默认空函数 — 父级未接线时动作静默) */
  @Param onMenuAction: (action: string) => void = () => {};
  /** R55 fix-50: 「已编辑」标记点击 → 编辑历史面板 (chatId, messageId; 对齐
   *  MessageBubble.onEditHistory 链路 — HistoryPanel 打开 EditHistoryPanel;
   *  父级未接线时默认空函数, 标记保持纯展示) */
  @Param onEditHistory: (chatId: number, messageId: number) => void = () => {};

  /** v3 契约 §2.2/§4: 查看器唯一真源 — isOpen 驱动气泡让权 (UI §4.3: 查看器打开期间
   *  本气泡 showVideo=false 不 play); @Local 持有供 build 渲染依赖 + @Monitor 回流
   *  (同 MainWindow @Local uiStore + @Monitor('uiStore.generation') 范式) */
  @Local viewerSession: MediaViewerSession = MediaViewerSession.getInstance();

  /** 视频本地路径 (下载完成前为空, 封面态用 videoThumb) */
  @Local mediaPath: string = '';
  /** 视频缩略图本地路径 (未播放时显示封面, 替代黑底) */
  @Local videoThumb: string = '';
  /** 播放中 (挂载 XComponent surface) */
  @Local showVideo: boolean = false;
  /** XComponent surfaceId (经 BubbleSurfaceController.onSurfaceCreated 注入) */
  @Local surfaceId: string = '';
  /** 视频缓冲中 (播放器 Loading 事件 → 缓冲指示; Playing/Ended/Error → 清除) */
  @Local videoBuffering: boolean = false;
  /** R6-7: 播放器真实宽高修正的 aspect 覆盖 (0=未修正; 元数据异常 → 气泡塌成一条线的修复) */
  @Local aspectOverride: number = 0;
  /** 播放失败标记 (PC_04: surface 创建/播放失败 → "播放失败+重试"覆盖层, 替代仅 toast) */
  @Local videoError: boolean = false;
  /** M7: 媒体 spoiler 揭示态 (false=未揭示: 模糊封面+锁+『点击揭示』, 未揭示不触发播放) */
  @Local spoilerRevealed: boolean = false;
  /** 09-4: 密聊保密视频消息按住查看态 (messageVideoNote.is_secret tl:5117 "缩略图模糊+仅按住
   *  查看"; 按住显示松手恢复 — 与 spoiler 点击揭示持久语义不同; 复用重置) */
  @Local secretHeld: boolean = false;
  /** 09-4: 按住查看触摸会话进行中 (Down→Up/Cancel 区间; 多点触控只认首指会话,
   *  二次按下不重置判定基准) */
  private secretDownActive: boolean = false;
  /** 09-4: 会话起点时间戳 (松开时快速点击=播放判定) */
  private secretDownTime: number = 0;
  /** 09-4: 会话起点触点窗口坐标 (位移容差判定: 超出视为滚动/滑出遮罩意图) */
  private secretDownX: number = 0;
  private secretDownY: number = 0;
  /** 09-4: 按住安全看门狗定时器 id (-1=未启用; 触控中断无 Up/Cancel 时强制恢复模糊) */
  private secretWatchdog: number = -1;
  /** 09-4: 触点位移容差 (vp; 超出立即释放恢复模糊 — 边缘手势中断恢复, 防滚动中内容泄露) */
  private static readonly SECRET_MOVE_SLOP: number = 10;
  /** 09-4: 快速点击判定阈值 (ms; 按住时长 < 阈值 = 点击 → 播放; 对齐 GroupCallPanel PTT_HOLD_MS) */
  private static readonly SECRET_TAP_MS: number = 250;
  /** 09-4: 按住安全看门狗时长 (ms; 按住仅静态帧预览, 15s 远超实际使用, 纯触控丢失兜底) */
  private static readonly SECRET_HOLD_MAX_MS: number = 15000;
  /** spoiler 揭示状态消息级缓存 (消息身份 key → 揭示态; 滚动复用换消息后按消息恢复,
   *  不清空仅上限淘汰最旧: 同实例二次滚回原消息仍恢复, 防池化实例长期持有旧消息缓存) */
  private spoilerCache: Map<string, boolean> = new Map<string, boolean>();
  /** 播放容器旋转角度 (PC_04: 竖屏视频旋转按钮 90° 步进, 应用 XComponent 容器 rotate; 跨失败覆盖层保留) */
  @Local videoRotation: number = 0;
  /** 播放位置 (ms, 与语音气泡共用进度订阅, 仅保持订阅一致) */
  @Local audioPos: number = 0;
  /** 播放时长 (ms, 与语音气泡共用进度订阅, 仅保持订阅一致) */
  @Local audioDur: number = 0;
  /** R55 fix-50: 「已编辑」标记悬停高亮 (有编辑历史入口时 hover 变 accent, 提示可点击;
   *  对齐 TGBubbleStatusRow.hoverEdited 语义, 复用即复位) */
  @Local editedHover: boolean = false;
  /** B4: videonote 环形进度弧 Canvas 上下文 (播放中叠加于圆形视频边缘; RenderingContextSettings(true)=抗锯齿) */
  private vnCanvasCtx: CanvasRenderingContext2D = new CanvasRenderingContext2D(new RenderingContextSettings(true));
  /** B4: vnCanvasCtx 对应 Canvas 组件是否 ready (onReady 后才可绘制; 回收/换消息时复位) */
  private vnCanvasReady: boolean = false;
  /** 09-2: 环形进度拖动 seek 状态 (videonote 播放中环形弧可拖, PC SeekDot 交互; -1=未拖动,
   *  [0,1]=拖动中当前进度比例 — 拖动中暂停播放, 松手 MediaPlayer.seek 到目标) */
  @Local vnSeekRatio: number = -1;
  /** 09-2: 拖动会话起点比例 (环向角增量 → 进度换算基准, 见 vnRingAngle/vnAngleDelta) */
  private vnSeekStartRatio: number = 0;
  /** 09-2: 拖动起点环向角 (rad, [0, 2π)) */
  private vnSeekStartAngle: number = 0;
  /** 09-2: 拖动起点本地坐标 (环向角换算基准, 兼 fingerList 缺失兜底) */
  private vnSeekStartX: number = 0;
  private vnSeekStartY: number = 0;
  /** 09-2: 拖动前是否播放中 (松手 seek 后恢复播放, PC 拖完续播语义) */
  private vnSeekWasPlaying: boolean = false;
  /** 09-2: 环形 Canvas 尺寸 (onReady 捕获; 触点环带判定与角度换算用) */
  private vnCanvasW: number = 0;
  private vnCanvasH: number = 0;
  /** onLoad 兜底轮询次数 (surfaceId 未就绪时 200ms 重试 ≤25 次=5 秒窗口, 见 retrySurfaceStart;
   *  窗口耗尽仍未就绪 → 回封面并提示) */
  private surfaceRetries: number = 0;
  /** F83 (R48 B19-01): surface 兜底轮询定时器句柄 (-1=未启用; aboutToDisappear 清理,
   *  防组件销毁后重试链继续触碰已销毁 XComponent 控制器 getXComponentSurfaceId) */
  private surfaceRetryTimer: number = -1;
  /** V4 契约 2.4.3 规则 5 / 2.5: 气泡下载进度% (未下载视频右上角环; -1=未知/无任务) */
  @Local dlPct: number = -1;
  /** V4: 气泡下载进行中 (显示进度环; 完成后/无任务隐藏) */
  @Local dlActive: boolean = false;
  /** V4: 气泡下载进度订阅退订函数 (换消息/回收/销毁调用, 防监听器泄漏) */
  private dlUnsub: () => void = () => {};
  /** V4: 气泡手动下载在途防重入 (点下载钮瞬间置位, settle 复位) */
  private dlStarted: boolean = false;
  /** v5 契约 4.1: 气泡内播 → 全屏交接的续播位置 (ms; 点 ⛶/画面时从 audioPos 记录,
   *  随 openViewer({ seekMs }) 传给查看器起播后 seek, 消费即清) */
  private pendingViewerSeekMs: number = 0;
  /** 自动播放静音标记 (PC_05: GIF 进入视野自动播放时仅本次播放实例静音; 用户手动播放走默认音量) */
  private autoPlayMuted: boolean = false;
  /** M9: 自动播放已播完标记 (普通视频自动播放到结尾后不再因回视口重播, 停在封面等用户手动播放;
   *  复用新消息/回收时重置) */
  private autoPlayEnded: boolean = false;
  private xcController: BubbleSurfaceController = new BubbleSurfaceController();
  /** 复用过期守卫, 防止旧下载回调覆写新消息状态 */
  private loadSeq: number = 0;
  private progCb: PlayerProgressListener = (pos: number, dur: number) => {
    // 仅当本气泡是播放目标时更新 (修多气泡同屏进度互串);
    // R49 F13: 流式播放中 currentPath 为部分下载路径 (本气泡未知), 按消息上下文联动
    const mp = MediaPlayer.getInstance();
    if (!this.isPlayTarget(mp)) return;
    this.audioPos = pos;
    this.audioDur = dur;
    this.drawVideoNoteArc();
  };
  private stateCb: PlayerStateListener = (state: PlayerState) => {
    // 多气泡同步: 只有"正在播放的路径 == 本消息路径"时才显示播放态;
    // R49 F13: 流式播放 (currentPath=部分下载路径, 本气泡未知) 以消息上下文判定 (isPlayTarget)
    const mp = MediaPlayer.getInstance();
    const isMine: boolean = this.isPlayTarget(mp);
    if (state === PlayerState.Idle) {
      // 播放器被外部 stop (锁屏停止/查看器关闭/他处 stop) → 清本气泡播放态
      // (修: 视频全屏关闭后气泡黑屏残留)
      if (this.showVideo) {
        this.videoBuffering = false;
        this.showVideo = false;
        this.surfaceId = '';
      }
      // 失败覆盖层同样让位: 外部 stop 视为放弃本次失败重试 (PC_04)
      if (this.videoError) {
        this.videoError = false;
      }
      return;
    }
    if (state === PlayerState.Playing) {
      // 播放中清缓冲指示 (仅本气泡在播的视频)
      if (isMine) {
        this.videoBuffering = false;
        // R6-7: 播放器 prepared 读到的真实宽高修正 aspect (元数据异常 → 气泡"一条线"塌陷)
        const sz: number[] = mp.getVideoSize();
        if (sz[0] > 0 && sz[1] > 0) {
          const real: number = sz[0] / sz[1];
          if (Math.abs(real - this.videoAspect()) > 0.15) {
            this.aspectOverride = real;
          }
        }
      }
    } else if (state === PlayerState.Loading) {
      // 视频: Loading → 缓冲指示 (仅本气泡在播的视频)
      if (isMine) {
        this.videoBuffering = true;
      }
    } else if (state === PlayerState.Ended || state === PlayerState.Error) {
      // 仅清本气泡播放态 (其他气泡的 Ended/Error 不干扰本气泡显示)
      if (this.showVideo) {
        // 视频播放结束/出错 → 回封面 (surface 随组件销毁, 播放器继续渲染无效 surface)
        // 不依赖 isMine: MediaPlayer 失败路径先 emit Error 再清 currentPath, 保证本分支可达
        this.videoBuffering = false;
        this.showVideo = false;
        this.surfaceId = '';
        if (state === PlayerState.Ended) {
          // M9: 视频播完 → 标记"已播完", 回视口后不再自动重播 (停在封面等用户手动播放)
          this.autoPlayEnded = true;
        }
        if (state === PlayerState.Error && isMine) {
          // PC_04: 播放失败 → "播放失败+重试"覆盖层 (替代仅 toast)
          this.videoError = true;
        }
      }
    }
    // 播放权切走: 视频气泡正在播放/缓冲时被其他路径接管 (播其他视频/查看器切换文件) → 回封面;
    // 本气泡失败覆盖层同样让位 (他处接管播放后重试入口失效)
    if (!isMine && (state === PlayerState.Loading || state === PlayerState.Playing)) {
      if (this.videoError) {
        this.videoError = false;
      }
      if (this.showVideo) {
        this.videoBuffering = false;
        this.showVideo = false;
        this.surfaceId = '';
      }
    }
  };

  /** UI §4.3 气泡让权: 查看器打开 (isOpen=true) → 本气泡停播不 play (含 GIF 静音小窗);
   *  关闭查看器不自动续播 (契约 §7 该舍) — 本回调只在打开瞬间停, 关闭时不动作 */
  @Monitor('viewerSession.isOpen')
  private onViewerOpenChanged(): void {
    if (this.viewerSession.isOpen) {
      this.yieldToViewer();
    }
  }

  aboutToAppear(): void {
    this.refreshForMsg();
  }

  /** 复用钩子: 父行 MessageRow @ReusableV2 复用时 aboutToAppear 不再触发,
   *  必须在此重置全部 @Local 并按新 msg 重新加载, 否则播放器/下载状态串数据 */
  aboutToReuse(): void {
    this.refreshForMsg();
  }

  /** 入缓存池时退订播放器 (池化实例不再收进度/状态回调) 并复位视频态 */
  aboutToRecycle(): void {
    this.unsubscribePlayer();
    this.editedHover = false;   // R55 fix-50: 回收复位「已编辑」标记悬停态 (防池化实例残留)
    this.showVideo = false;
    this.surfaceId = '';
    this.videoBuffering = false;
    this.aspectOverride = 0;   // R6-7: 回收复位 aspect 覆盖 (防池化实例残留到其他消息)
    this.surfaceRetries = 0;
    // L7 (R12 模式): 回收显式清在途 surfaceRetryTimer — 入池时句柄恒 -1, 防池化实例
    // 残留的旧轮询回调在新会话起播后把 surfaceRetryTimer 置 -1 抹掉新句柄 (双定时器
    // clobber, 同 refreshForMsg/revertWaitingSurface/aboutToDisappear 三处清理语义)
    if (this.surfaceRetryTimer >= 0) {
      clearTimeout(this.surfaceRetryTimer);
      this.surfaceRetryTimer = -1;
    }
    this.autoPlayMuted = false;
    this.autoPlayEnded = false;
    this.videoRotation = 0;   // PC_04: 回收复位旋转角度 (池化实例不残留旋转态)
    this.vnCanvasReady = false;   // B4: 环形弧 Canvas 随组件销毁, 复位 ready 防跨复用绘制
    this.vnCanvasW = 0;   // 09-2: 环形 Canvas 尺寸随组件销毁复位
    this.vnCanvasH = 0;
    this.vnSeekRatio = -1;   // 09-2: 回收复位环形拖动态 (防池化实例残留拖动比例)
    this.releaseSecret();   // 09-4: 回收复位保密按住态 (防池化实例残留揭示; 含看门狗停用)
    // 视频回收时停止播放器 (surface 随回收销毁, 播放器继续渲染无效 surface 且声音外放);
    // v3: 查看器打开期间单例所有权=查看器 (契约 §2.3) — 本气泡消息被查看器播放中时
    // 回收不得 stop 查看器 (isPlayTarget 按消息上下文会误判, 故加 isOpen 守卫)
    if (!this.viewerSession.isOpen && this.isPlayTarget(MediaPlayer.getInstance())) {
      MediaPlayer.getInstance().stop().catch(() => {});
    }
    // v5 契约 4.5 (坑 #75 配套): 回收时若本气泡仍持有 PlaySlot 焦点 → 让出
    // (查看器打开时焦点属查看器, 不清; 新气泡起播会自行 setPlayFocus 覆盖)
    if (!this.viewerSession.isOpen) {
      const fid: number = this.bubbleDlFid();
      if (fid > 0 && MediaStore.getInstance().getPlayFocus() === fid) {
        MediaStore.getInstance().setPlayFocus(-1);
      }
    }
    // V4: 回收退订下载进度订阅 (防池化实例残留回调)
    this.dlUnsub();
    this.dlUnsub = () => {};
    this.dlActive = false;
  }

  aboutToDisappear(): void {
    this.unsubscribePlayer();
    // F83 (R48 B19-01): 复位视频态 + 停 surface 兜底轮询链 — 销毁后 showVideo 恒 false,
    // 在途 setTimeout 回调首部守卫 (if (!this.showVideo) return) 即作废, 不再触碰已销毁
    // XComponent 控制器 getXComponentSurfaceId (无 try/catch, 异常/崩溃风险)
    this.showVideo = false;
    this.surfaceId = '';
    this.videoBuffering = false;
    this.aspectOverride = 0;   // R6-7: 销毁复位 aspect 覆盖
    if (this.surfaceRetryTimer >= 0) {
      clearTimeout(this.surfaceRetryTimer);
      this.surfaceRetryTimer = -1;
    }
    // 09-4: 销毁时复位保密按住态并停看门狗 (同 aboutToRecycle: 触控中断兜底定时器不随
    // 组件销毁残留, 防 15s 后回调触碰已销毁实例字段)
    this.releaseSecret();
    // 组件销毁时停止本气泡在播的视频 (与 aboutToRecycle 同逻辑: surface 随销毁,
    // 播放器继续渲染无效 surface 且声音外放; 查看器打开期间跳过 — 同 aboutToRecycle 守卫)
    if (!this.viewerSession.isOpen && this.isPlayTarget(MediaPlayer.getInstance())) {
      MediaPlayer.getInstance().stop().catch(() => {});
    }
  }

  /** 按当前 msg 重置全部交互态并触发加载 (aboutToAppear/aboutToReuse 共用) */
  private refreshForMsg(): void {
    this.loadSeq++;
    this.editedHover = false;   // R55 fix-50: 换消息/复用复位「已编辑」标记悬停态
    // spoiler 揭示状态按消息恢复 (缓存未命中=未揭示; 会话内滚动往返不重置揭示)
    this.spoilerRevealed = this.spoilerCache.get(this.spoilerKey()) ?? false;
    // 缓存不清空: 同实例后续再次滚回旧消息仍按缓存恢复 (复用即清只保第一次往返,
    // 第二次滚动回原消息时揭示态丢失被重新遮盖); 仅超上限淘汰最旧防池化实例长期累积
    if (this.spoilerCache.size > 64) {
      const firstKey = this.spoilerCache.keys().next();
      if (!firstKey.done) this.spoilerCache.delete(firstKey.value);
    }
    this.mediaPath = '';
    this.showVideo = false;
    this.surfaceId = '';
    this.videoBuffering = false;
    this.videoError = false;   // PC_04: 复用重置清失败覆盖层
    this.videoRotation = 0;   // PC_04: 复用重置清旋转角度 (新消息从 0° 起播)
    this.aspectOverride = 0;   // R63-B2: 换消息复位 aspect 覆盖 (原仅回收/销毁时复位 —
                               // prepared 快照 (getVideoSize) 生效后旧值残留到下一消息, 宽高被错锁)
    this.vnCanvasReady = false;   // B4: 换消息复位环形弧 Canvas ready
    this.vnSeekRatio = -1;   // 09-2: 换消息复位环形拖动态 (防旧消息拖动比例残留)
    this.releaseSecret();   // 09-4: 换消息复位保密按住态 (新消息从模糊态开始; 含看门狗停用)
    this.surfaceRetries = 0;
    // R12 (#25): 换消息/复用先清在途 surfaceRetryTimer — 旧消息播放会话的兜底轮询
    // 定时器若残留, 会在新消息起播后与新轮询句柄互相 clobber (旧回调把 surfaceRetryTimer
    // 置 -1 抹掉新句柄, 双定时器竞速 → 25 次窗口提前耗尽, 慢机误报"播放失败");
    // 清理后新会话 retrySurfaceStart 从干净句柄重新武装 (同 aboutToDisappear 清理语义)
    if (this.surfaceRetryTimer >= 0) {
      clearTimeout(this.surfaceRetryTimer);
      this.surfaceRetryTimer = -1;
    }
    this.autoPlayMuted = false;
    this.autoPlayEnded = false;
    this.videoThumb = '';
    this.audioPos = 0;   // 复用重置播放位置 (对齐 HEAD 基线; 防剩余时间角标/环形弧闪旧消息进度)
    this.audioDur = 0;
    // XComponent surface 就绪回调注入 (同 PiPService 范式; 复用/重建后旧闭包作废)
    this.xcController.setOnSurfaceCreatedHandler((surfaceId: string): void => {
      this.handleSurfaceCreated(surfaceId);
    });
    // 视频/GIF 封面先用 minithumbnail 占位
    if (this.msg.miniThumbUri.length > 0) {
      this.videoThumb = this.msg.miniThumbUri;
    }
    this.tryLoadVideoThumb();
    // 视频消息订阅播放器 (Loading 缓冲指示 / Ended、Error 回封面)
    // 先退订再订阅, 防重复
    this.unsubscribePlayer();
    MediaPlayer.getInstance().onProgress(this.progCb);
    MediaPlayer.getInstance().onStateChange(this.stateCb);
    // V4 契约 2.5 规则 3: 订阅下载进度 (未下载视频 → 环进度; onDownloadProgress 5Hz)
    this.subscribeBubbleDl();
  }

  private unsubscribePlayer(): void {
    MediaPlayer.getInstance().removeProgressListener(this.progCb);
    MediaPlayer.getInstance().removeStateListener(this.stateCb);
  }

  /** V4: 当前消息 TDLib 文件 id (气泡下载进度/按钮判定; 0=无媒体引用) */
  private bubbleDlFid(): number {
    const ref = this.msg.mediaFileRef;
    return ref !== undefined && ref !== null ? ref.tdFileId : 0;
  }

  /** V4 契约 2.5 规则 3: 订阅气泡下载进度 (未下载视频 → 右上角环进度; onDownloadProgress
   *  5Hz 事件驱动, 不轮询 getFile)。已完成/无 fileId → 退订清零 (显示下载按钮或隐藏) */
  private subscribeBubbleDl(): void {
    this.dlUnsub();
    this.dlUnsub = () => {};
    this.dlPct = -1;
    this.dlActive = false;
    const ref = this.msg.mediaFileRef;
    const fid: number = ref !== undefined && ref !== null ? ref.tdFileId : 0;
    if (fid <= 0) return;
    const tasks = MediaStore.getInstance().getTasks();
    let done: boolean = false;
    let started: boolean = false;
    for (const t of tasks) {
      if (t.fileId === fid) {
        started = true;
        done = t.status === 1;
        break;
      }
    }
    if (done) return;   // 已下载完成 → 无下载态
    this.dlActive = started;   // 有在途/排队任务 → 显示进度; 无任务 → 显示下载按钮
    this.dlUnsub = MediaStore.getInstance().onDownloadProgress(fid, (downloaded: number, size: number) => {
      this.dlPct = size > 0 ? Math.min(100, Math.floor(100 * downloaded / size)) : -1;
      if (size > 0 && downloaded >= size) {
        this.dlActive = false;   // 完成 → 隐藏进度 (mediaPath 由后续 notify 刷新)
      }
    });
  }

  /** V4 契约 2.4.3 规则 5: 气泡下载按钮 = MediaStore.download(id, 16) (显式等待档) +
   *  recordTask (下载面板/进度可见); 失败展示 DownloadError 可重试 (按钮态复位) */
  private startBubbleDownload(): void {
    if (this.dlStarted || this.selectMode) return;
    const ref = this.msg.mediaFileRef;
    if (ref === undefined || ref === null || ref.tdFileId <= 0) return;
    this.dlStarted = true;
    this.dlActive = true;
    this.dlPct = 0;
    const store = MediaStore.getInstance();
    store.recordTask(ref.tdFileId, this.msg.mediaFileName, this.msg.mediaSize);
    store.download(ref.tdFileId, 16).then((p: string) => {
      this.dlStarted = false;
      if (p.length > 0) {
        this.dlActive = false;
        this.dlPct = 100;
        this.mediaPath = p;   // 本地完整 → 封面可播放 (打开查看器走 fdSrc 秒开)
        // R6: 显式下载同时转存公共 Download — 沙箱路径用户不可见 ("下载了但看不到文件"
        // 的根因); FileSaver 零权限 DOWNLOAD 模式自动落 Download/org.tgoh.app/,
        // toast 带真实路径。fire-and-forget: 失败不回滚沙箱下载 (播放不受影响)
        FileSaver.saveToDownloads(p, this.msg.mediaFileName).catch(() => {});
      }
    }).catch(() => {
      this.dlStarted = false;
      this.dlActive = false;
      this.dlPct = -1;
      this.getUIContext().getPromptAction().showToast({ message: rs('download_failed', '下载失败') });
    });
  }

  /** 视频封面: 下载 TDLib 缩略图 (替代黑色占位; GIF 动画消息同样受益)。
   *  R54 D3: 无缩略图 (thumbFileId<=0) 或缩略图下载失败且视频已全量在本地 →
   *  AVImageGenerator 抽帧兜底 (500ms 处 320px, MediaViewer 同款封装; 失败静默保留占位) */
  private async tryLoadVideoThumb(): Promise<void> {
    const seq = this.loadSeq;   // 复用过期守卫
    if (this.msg.thumbFileId > 0 && this.msg.thumbFileId !== this.msg.mediaFileRef?.tdFileId) {
      try {
        const t = await MediaStore.getInstance().download(this.msg.thumbFileId, 2);
        if (seq === this.loadSeq && t.length > 0) this.videoThumb = t;
      } catch (e) {
        // 缩略图下载失败: 落入下方抽帧兜底
        await this.tryExtractFrameFallback(seq);
      }
      return;
    }
    // 无缩略图: 视频已全量在本地时直接抽帧
    await this.tryExtractFrameFallback(seq);
  }

  /** R54 D3: 本地视频抽帧兜底 (无缩略图消息封面黑底问题; 仅视频已全量下载时生效 —
   *  下载中封面由覆盖层进度替代, 无需抽帧)。封面抽帧经平台层 CoverExtractor (AVImageGenerator
   *  独立 fd, 文档 §7.8); 帧经 ImagePacker 落盘 cacheDir (video_thumb_<msgId>.jpg,
   *  复用封面 path 语义), 失败静默。 */
  private async tryExtractFrameFallback(seq: number): Promise<void> {
    if (this.msg.mediaFileRef === undefined) return;
    const ref = this.msg.mediaFileRef;
    if (ref.tdFileId <= 0) return;
    const cached = MediaStore.getInstance().getLocalPath(ref.tdFileId);
    if (cached.length === 0) return;
    let pm: image.PixelMap | undefined = undefined;
    try {
      pm = await CoverExtractor.get().extractCover(cached, 500);
      if (pm === undefined) return;
      // PixelMap → JPEG 落盘 (封面组件按路径渲染, 与缩略图 path 语义一致)
      const outPath = AppContext.get().cacheDir + '/video_thumb_' + String(this.msg.id) + '.jpg';
      const data: ArrayBuffer | undefined = await ImageUtil.get().packToBuffer(pm, 'image/jpeg', 80);
      if (data === undefined) return;
      const outFd = fs.openSync(outPath, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC).fd;
      fs.writeSync(outFd, data);
      fs.closeSync(outFd);
      if (seq === this.loadSeq) {
        this.videoThumb = outPath;
      }
    } catch (e) {
      // 抽帧失败静默 (保留占位; 不阻塞封面/播放)
    } finally {
      // 封面 PixelMap 由 CoverExtractor 交出 (不缓存), 用完即 release
      if (pm !== undefined) {
        try {
          pm.release().catch((): void => {
            // release 失败忽略
          });
        } catch (e2) {
          // ignore
        }
      }
    }
  }

  /** v3 契约 §2.2 / UI §4.4: 单击封面主路径 = 打开查看器 MediaViewerSession.open (唯一入口)。
   *  v5 契约 4.1: 封面单击已改回气泡内播 (startInlinePlay), 本方法只服务播放态
   *  ⛶ / 点画面 (openViewerFromInline 带 seekMs) 与密聊快击等既有入口。
   *  收集当前窗口同类媒体 (mediaType===Video, 含 GIF/videonote — 与 openViewerAt 同款
   *  "GIF 映射为 Video 随视频"过滤), 含未下载项 (契约 §2.2: 未下载媒体必须进导航列表;
   *  Session.open 校验任一 path='' && fileId===0 项即整体拒开, 故此类脏项不入集合)。
   *  chatId 群/频道为负, 只拒 0 (v2 红线, 不写 <=0/>0 比较)。 */
  private openViewer(seekMs: number = 0): void {
    if (this.selectMode) return;   // 多选模式: 打开查看器让位给行 onClick 切换选中
    if (this.isSpoilerCovered()) return;   // M7: spoiler 未揭示不打开 (覆盖层拦截点击, 此处兜底)
    this.yieldToViewer();   // 让权: 停本气泡在播 (GIF 静音小窗/自动播), 交还单例
    const store = MediaStore.getInstance();
    const msgs = History.getInstance().getMessages();
    const items: ViewerItem[] = [];
    let myIndex: number = -1;
    for (const m of msgs) {
      if (m.mediaType !== MessageType.Video) continue;   // GIF/videonote mapper 同为 Video 类型
      const ref = m.mediaFileRef;
      const fid: number = ref !== undefined && ref !== null ? ref.tdFileId : 0;
      const p: string = fid > 0 ? store.getLocalPath(fid) : '';
      if (p.length === 0 && fid === 0) continue;   // 无本地文件且无远端引用: 不入集合
      items.push({
        kind: m.stickerFormat === 'gif' ? 'gif' : 'video',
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
        stickerFormat: m.stickerFormat
      });
      if (m.id === this.msg.id) myIndex = items.length - 1;
    }
    if (myIndex < 0) {
      // 点击项不在集合 (防御分支; 本气泡渲染即有媒体引用, 正常不可达): 置首补入, index=0
      const ref = this.msg.mediaFileRef;
      const fid: number = ref !== undefined && ref !== null ? ref.tdFileId : 0;
      items.unshift({
        kind: this.isGif() ? 'gif' : 'video',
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
        stickerFormat: this.msg.stickerFormat
      });
      myIndex = 0;
    }
    MediaViewerSession.getInstance().open({
      items: items,
      index: myIndex,
      chatId: this.msg.dialogId,
      messageId: this.msg.id,
      source: 'history',
      // v5 契约 4.1: 气泡内播交接续播位置 (查看器 Gate 成功后 seek; 0=从头)
      seekMs: seekMs
    });
  }

  /** v5 契约 4.1 (坑 #88/#93): 播放态点 ⛶ / 点画面 → 全屏交接:
   *  记下当前进度 (audioPos, progCb 已在写) → openViewer({ seekMs }) —
   *  查看器起播后 seek 续位置; 全屏返回不自动续气泡 (v3 §7 保留, 单例+列表滚动) */
  private openViewerFromInline(): void {
    this.pendingViewerSeekMs = this.audioPos > 0 ? this.audioPos : 0;
    this.openViewer(this.pendingViewerSeekMs);
  }

  /** v5 契约 4.1 (坑 #75/#88/#90): 封面单击主路径 = 气泡内播 (先小框, 扩大才全屏)。
   *  有完整本地 → showVideo → surface → playVideo; 未完整 → showVideo →
   *  playVideoStreaming (边下边播, 内部已 p32) → 失败 waitThenPlayLocal p16 全量;
   *  密聊/spoiler/多选/查看器打开不播。GIF 走同入口 (用户点的, 必须有声)。 */
  private startInlinePlay(): void {
    if (this.selectMode) return;
    if (this.isSpoilerCovered()) return;
    if (this.viewerSession.isOpen) return;
    const ref = this.msg.mediaFileRef;
    const fid: number = ref !== undefined && ref !== null ? ref.tdFileId : 0;
    if (fid <= 0 && this.mediaPath.length === 0) {
      this.videoError = true;
      return;
    }
    const store = MediaStore.getInstance();
    if (fid > 0) {
      // v5 坑 #75: 气泡内播必须 setPlayFocus (大文件抢占大槽/豁免, 不被自动下载饿死)
      store.setPlayFocus(fid);
      const local: string = store.getLocalPath(fid);
      if (local.length > 0) {
        this.mediaPath = local;
      }
      store.recordTask(fid, this.msg.mediaFileName, this.msg.mediaSize);
    }
    this.videoError = false;
    this.autoPlayMuted = false;   // 用户点的, 必须有声
    this.showVideo = true;
    // 复用已有 surface (暂停后再点): surface 还在就直接起播, 不等重建
    if (this.surfaceId.length > 0) {
      this.onSurfaceReady();
    }
  }

  /** v5 契约 4.1: GIF 播放中 (进视野自动静音) 点画面 = 取消静音继续小框, 不跳全屏
   *  (UI 手册 §1.1: GIF 点 ⛶ 才全屏) */
  private unmuteGifInline(): void {
    this.autoPlayMuted = false;
    MediaPlayer.getInstance().unmuteCurrent();   // 仅本实例取消静音, 不动记忆音量
  }

  /** UI 手册 §4.3 气泡让权: 查看器打开 → 本气泡立即停播/停等待, 交还 MediaPlayer 单例;
   *  查看器关闭后气泡不自动续播 (契约 §7 该舍)。打开查看器入口与 @Monitor(isOpen) 共用。
   *  仅在本气泡持有播放权时 stop (播放器已在播他人内容时不打扰)。 */
  private yieldToViewer(): void {
    const mp = MediaPlayer.getInstance();
    const owned: boolean = this.showVideo || this.isPlayTarget(mp);
    this.revertWaitingSurface();   // showVideo=false + surfaceId='' + buffering=false + 轮询复位
    this.videoError = false;   // 失败覆盖层让位 (查看器接管后重试入口失效)
    if (owned) {
      mp.stop().catch(() => {});
    }
  }

  /** 播放态收尾回封面: 复位挂载态与 surface 兜底轮询计数 (让权/失败/取消共用)。
   *  R12 (#25): 同时清理在途 surfaceRetryTimer — 回调首部守卫 (showVideo/isOpen) 已防越权,
   *  但句柄残留会在复用/新会话起播后与新一轮轮询句柄互相 clobber (旧回调把
   *  surfaceRetryTimer 置 -1 抹掉新句柄, 见 refreshForMsg 清理注释), 此处显式
   *  clearTimeout + 置空, 与 aboutToDisappear 清理语义一致 */
  private revertWaitingSurface(): void {
    this.showVideo = false;
    this.surfaceId = '';
    this.videoBuffering = false;
    this.surfaceRetries = 0;
    if (this.surfaceRetryTimer >= 0) {
      clearTimeout(this.surfaceRetryTimer);
      this.surfaceRetryTimer = -1;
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

  /** 09-4: 密聊保密视频消息判定 (messageVideoNote.is_secret tl:5117; 缩略图模糊+仅按住查看,
   *  与 M7 spoiler 点击揭示持久语义不同 — 按住显示松手恢复; 非密聊恒 false) */
  private isSecret(): boolean {
    return this.msg.videoNoteSecret ?? false;
  }

  /** 09-4: 按住查看会话起点 (onTouch Down): 按住显示 (封面模糊即刻解除) + 启动安全看门狗;
   *  多点触控二次按下忽略 (判定基准不被重置, 防误判快速点击) */
  private secretTouchDown(e: TouchEvent): void {
    if (this.secretDownActive) return;
    this.secretDownActive = true;
    this.secretDownTime = Date.now();
    if (e.touches.length > 0) {
      // TouchObject.windowX/windowY: 触点相对窗口坐标 (API 8+, 非弃用字段; 起终点同坐标系)
      this.secretDownX = e.touches[0].windowX;
      this.secretDownY = e.touches[0].windowY;
    } else {
      this.secretDownX = 0;
      this.secretDownY = 0;
    }
    this.secretHeld = true;
    this.armSecretWatchdog();
  }

  /** 09-4: 触点移动 (onTouch Move): 位移超出容差 (手指滑出遮罩边缘/启动 List 滚动) →
   *  立即释放恢复模糊, 不等 Up/Cancel — 边缘手势中断恢复: 滚动竞争时 Cancel 可能延迟/丢失,
   *  且滚动过程中内容泄露不可接受 */
  private secretTouchMove(e: TouchEvent): void {
    if (!this.secretDownActive || !this.secretHeld) return;
    if (e.touches.length === 0) return;
    const dx = e.touches[0].windowX - this.secretDownX;
    const dy = e.touches[0].windowY - this.secretDownY;
    const slop = TGVideoBubble.SECRET_MOVE_SLOP;
    if (dx * dx + dy * dy > slop * slop) {
      this.releaseSecret();
    }
  }

  /** 09-4: 松开 (onTouch Up): 按住时长 < 点击阈值 → 气泡内播 (v5: 与封面单击同语义,
   *  先小框不跳全屏; 密聊播放即查看的旧行为作废); 长按松手仅恢复模糊不触发 —
   *  点击与按住共存, 无手势识别竞争 */
  private secretTouchUp(): void {
    const quick: boolean = Date.now() - this.secretDownTime <= TGVideoBubble.SECRET_TAP_MS;
    this.releaseSecret();
    if (quick) {
      this.startInlinePlay();
    }
  }

  /** 09-4: 按住查看会话终结 (Up/Cancel/位移越界/看门狗共用): 恢复模糊 + 停看门狗 */
  private releaseSecret(): void {
    this.secretDownActive = false;
    this.secretHeld = false;
    this.disarmSecretWatchdog();
  }

  /** 09-4: 安全看门狗 — 触控中断兜底: 按住超上限仍未收到 Up/Cancel (系统丢事件) →
   *  强制恢复模糊, 防密聊内容长期驻留泄露 */
  private armSecretWatchdog(): void {
    this.disarmSecretWatchdog();
    this.secretWatchdog = setTimeout(() => {
      this.secretWatchdog = -1;
      this.releaseSecret();
    }, TGVideoBubble.SECRET_HOLD_MAX_MS) as number;
  }

  private disarmSecretWatchdog(): void {
    if (this.secretWatchdog >= 0) {
      clearTimeout(this.secretWatchdog);
      this.secretWatchdog = -1;
    }
  }

  /** 09-3: 转录按钮标签三态 (与语音气泡/行级菜单 speech 项文案一致: MessageMenuItems.ets) */
  private transcribeLabel(): string {
    if (this.msg.speechState === 'text') return rs('speech_re_recognize', '重新识别');
    if (this.msg.speechState === 'error') return rs('speech_retry', '转文字(重试)');
    return rs('speech_transcribe', '转文字');
  }

  /** M7: 点击揭示 spoiler (只揭示不遮盖回退, tdesktop 语义; 消息级缓存保持滚动往返) */
  private revealSpoiler(): void {
    if (this.selectMode) return;   // 多选模式: 揭示让位给行 onClick 切换选中
    this.spoilerRevealed = true;
    this.spoilerCache.set(this.spoilerKey(), true);
  }

  /**
   * 视口自动播放 (PC_05 + M9): 进入视野自动播放, 出视口暂停 (onVisibleAreaChange 双向处理)。
   * - GIF (stickerFormat='gif'): 始终自动播放 (PC_05 原有行为, 不受设置开关影响)
   * - 普通视频 (M9): AppConfig.autoPlayVideo 开启时自动播放; videonote 不自动播放
   *   R12 (#25) 决策 — 维持不收紧, 理由: autoPlayVideo 是 v2 既有用户可见设置项
   *   (设置→存储→自动播放视频, DataStoragePanel 'autoplay' 键持久化, 默认开, AppConfig
   *   注释明示 M9 语义), 收紧到 GIF/videonote 会破坏设置开关语义 (该舍就舍权衡:
   *   既有用户可见设置功能优先于契约字面); 与契约 §2.2「气泡内自动播仅限
   *   GIF/videonote 小窗预览」的字面差异即此 — 行为以设置为准, 契约字面为基线下限。
   * 保守策略: 仅当媒体已下载到本地 (MediaStore 缓存路径, 不触发下载/不走流量) 且非多选模式;
   * 默认静音 (仅本次播放实例静音, 用户手动播放恢复默认音量)。showVideo 已置位时不再重触发。
   */
  private tryAutoPlay(): void {
    // PC_04: 失败覆盖层显示中不自动重播 (等待用户手动重试);
    // v3 UI §4.3: 查看器打开期间气泡让权, 不自动播 (开查看器瞬间在播的由 @Monitor 停)
    if (this.selectMode || this.showVideo || this.videoError || this.viewerSession.isOpen) return;
    // M7: spoiler 未揭示不自动播放 (防内容泄露; 揭示后需手动点击播放)
    if (this.isSpoilerCovered()) return;
    if (!this.isGif()) {
      // 普通视频分支 (GIF 不受开关影响): videonote 不自动播放; 设置关闭不自动播放; 已播完不重播
      if (this.isVideoNote()) return;
      if (!AppConfig.getInstance().autoPlayVideo) return;
      if (this.autoPlayEnded) return;
    }
    const ref = this.msg.mediaFileRef;
    if (!ref) return;
    if (this.mediaPath.length === 0) {
      // 已下载判定: MediaStore 缓存路径 (空=未下载, 保守不自动触发下载)
      const p = MediaStore.getInstance().getLocalPath(ref.tdFileId);
      if (p.length === 0) return;
      this.mediaPath = p;
    }
    this.autoPlayMuted = true;
    this.showVideo = true;
  }

  /** XComponent surface 就绪 (经 BubbleSurfaceController.onSurfaceCreated 注入;
   *  不可在 onLoad 内取 getXComponentSurfaceId: 该时刻 surface 尚未创建, 恒为空)。
   *  v3 契约 §2.3 / 闭环 A50: 在途回调守卫 — 查看器已打开 (isOpen) 或本气泡已让权
   *  (yieldToViewer 已清 showVideo) → 丢弃 surfaceId 不注入不 play; 该 surface 属
   *  XComponent 生命周期 (销毁随组件回收), 忽略即可, 无需显式释放 */
  private handleSurfaceCreated(surfaceId: string): void {
    if (this.viewerSession.isOpen || !this.showVideo) return;   // 查看器接管/已让权: 丢弃在途 surface
    if (surfaceId.length === 0) return;
    // R12 (#25): 同 surfaceId 重复回调直接忽略 (幂等) — XComponent 对同一 surface
    // 偶发重复回调 onSurfaceCreated 时, 若照常注入会重复 playVideo 同一 surface
    // (onSurfaceReady 无去重), 存在双起播风险; 已接受过的 id 不再重复注入,
    // 不同 id (surface 重建) 仍正常放行重新绑定
    if (this.surfaceId === surfaceId) return;
    this.surfaceId = surfaceId;
    // surfaceId 已就绪: 在途兜底轮询回调均以 surfaceId 非空守卫作废, 无需再重试
    this.onSurfaceReady();
  }

  /** 兜底: surfaceId 未就绪时 200ms 轮询 ≤25 次 (5 秒窗口, R61 放宽自 2s —
   *  覆盖个别机型 onSurfaceCreated 晚于 onLoad 的异常路径; 窗口耗尽仍未就绪 → 回封面态
   *  并 toast, 避免停留无 surface 的播放黑屏) */
  private retrySurfaceStart(): void {
    if (this.surfaceId.length > 0) return;   // surface 已就绪
    if (this.surfaceRetries >= 25) {
      // 5 秒兜底窗口耗尽 surface 仍未就绪: 回封面态 + "播放失败+重试"覆盖层
      // (PC_04, 对齐 PlayerState.Error 回封面逻辑; v3 起气泡内播放仅剩自动播 (GIF 小窗),
      // 起播前必已确认本地路径, 下方 mediaPath 为空分支为防御性保留)
      if (this.showVideo && this.mediaPath.length === 0) {
        this.surfaceRetries = 0;
        return;
      }
      if (this.showVideo) {
        this.videoBuffering = false;
        this.showVideo = false;
        this.surfaceId = '';
        this.videoError = true;
      }
      // 复位兜底计数: 否则下次点击播放立即再次判超时回封面, 视频永久无法播放 (回归复核 P2)
      this.surfaceRetries = 0;
      return;
    }
    this.surfaceRetries++;
    this.surfaceRetryTimer = setTimeout(() => {
      this.surfaceRetryTimer = -1;
      // v3 契约 §2.3 / 闭环 A50: 查看器打开 (isOpen) 或已回封面/让权/回收/销毁
      // (showVideo 清) → 作废在途重试, 不再触碰 getXComponentSurfaceId (与
      // handleSurfaceCreated 同守卫; isOpen 时本气泡 showVideo 即将被 @Monitor 清位,
      // 轮询链在此终结, 不空转)
      if (!this.showVideo || this.viewerSession.isOpen) return;
      if (this.surfaceId.length === 0) {
        const sid: string = this.xcController.getXComponentSurfaceId();
        if (sid.length > 0) {
          this.handleSurfaceCreated(sid);
        } else {
          this.retrySurfaceStart();
        }
      }
    }, 200) as number;
  }

  private async onSurfaceReady(): Promise<void> {
    // v3 契约 §2.3 / 闭环 A50: 查看器打开期间气泡禁止 playVideo (单例所有权=查看器);
    // showVideo 已清 = 已让权/回收/失败 — 兜住 handleSurfaceCreated 与兜底轮询两入口
    // 之后、await playVideo 之前的交错窗口 (回调到达后状态已变更)
    if (this.viewerSession.isOpen || !this.showVideo) return;
    if (this.surfaceId.length === 0) return;
    const ref = this.msg.mediaFileRef;
    const fid: number = ref !== undefined && ref !== null ? ref.tdFileId : 0;
    const mp = MediaPlayer.getInstance();
    if (this.mediaPath.length > 0 && (fid <= 0 || MediaStore.getInstance().isComplete(fid))) {
      // v5 契约 4.3 (坑 #68): WebM/AVI 起播前拦截 — 明确失败卡, 不丢进 AVPlayer
      // 等 10-30s 看门狗 (unknown 不拦截, 交给 AVPlayer, 失败再失败卡)
      const kind: string = MediaContainer.probe(this.mediaPath);
      if (kind === 'webm' || kind === 'avi') {
        this.videoError = true;
        this.showVideo = false;
        this.surfaceId = '';
        return;
      }
      // 本地完整 → fdSrc (GIF 循环; 自动播放静音 PC_05/M9; B4: 携带消息上下文续播记忆)
      const ok: boolean = await mp.playVideo(this.mediaPath, this.surfaceId, this.isGif(),
        this.autoPlayMuted, this.msg.id, this.msg.dialogId);
      this.autoPlayMuted = false;
      // v5 契约 4.2 (坑 #61): playVideo resolve(false) 不 reject — 必须看 boolean;
      // 失败 → 小框失败卡 (封面+重试, startInlinePlay 重试), 不跳全屏掩盖
      if (!ok && !this.viewerSession.isOpen) {
        this.videoError = true;
        this.showVideo = false;
      }
      return;
    }
    if (fid > 0) {
      // v5 契约 4.1: 未完整 → 流式 (边下边播, 内部 awaitStreamPrefix p32);
      // 失败 → 气泡内 p16 全量, 下完再 playVideo (不要立刻跳全屏, 坑 #90)
      const ok: boolean = await mp.playVideoStreaming(fid, this.surfaceId, 0, this.isGif(),
        this.autoPlayMuted, this.msg.id, this.msg.dialogId);
      this.autoPlayMuted = false;
      if (!ok && !this.viewerSession.isOpen) {
        this.waitThenPlayLocal(fid);
      }
    }
  }

  /** v5 契约 4.1: 流式起不来的气泡内兜底 — p16 全量下载 (显式等待档), 完成自动
   *  起播 (onSurfaceReady 重入); 下载失败/被让权/回收 → 失败卡或静默作废 */
  private waitThenPlayLocal(fid: number): void {
    this.dlActive = true;
    MediaStore.getInstance().download(fid, 16).then((p: string) => {
      if (this.viewerSession.isOpen || !this.showVideo) return;
      this.mediaPath = p;
      this.dlActive = false;
      this.onSurfaceReady();
    }).catch(() => {
      this.dlActive = false;
      this.videoError = true;
      this.showVideo = false;
    });
  }

  /** R49 F13: 播放目标判定 — 路径匹配 (全量下载后 currentPath=本消息文件) 或消息上下文匹配
   *  (流式播放中 currentPath=部分下载路径/本气泡未知, 以播放器当前上下文 msgId/dialogId
   *  联动播放态/进度/回收停止; 对齐 TGVoiceBubble.isPlayTarget 模式) */
  private isPlayTarget(mp: MediaPlayer): boolean {
    if (this.mediaPath.length > 0 && mp.getCurrentPath() === this.mediaPath) return true;
    return this.msg.id > 0 && this.msg.dialogId !== 0   // 群/频道 dialogId 为负, 仅 0 视为未打开会话
      && mp.getCurrentMsgId() === this.msg.id && mp.getCurrentDialogId() === this.msg.dialogId;
  }

  /** 圆形视频 (videonote) 判定 */
  private isVideoNote(): boolean {
    return this.msg.stickerFormat === 'videonote';
  }

  /** GIF 动画消息判定 (messageAnimation 映射 → stickerFormat='gif', 见 TDLibMappers);
   *  播放时循环, 普通视频默认不循环 */
  private isGif(): boolean {
    return this.msg.stickerFormat === 'gif';
  }

  private videoAspect(): number {
    // R6-7: 播放器 prepared 读到的真实宽高优先 (元数据缺失/异常时唯一可靠来源);
    // 钳制 [0.35, 3.0] — 极端 aspect 会让 aspectRatio 容器塌成一条线 (真机实锤)
    if (this.aspectOverride > 0) {
      return Math.min(3, Math.max(0.35, this.aspectOverride));
    }
    const w = this.msg.mediaWidth;
    const h = this.msg.mediaHeight;
    if (w > 0 && h > 0) {
      return Math.min(3, Math.max(0.35, w / h));
    }
    return 16 / 9;
  }

  /** 毫秒 → mm:ss / hh:mm:ss (剩余时间角标文案, 与 ViewerVideoControls.fmtMs 同式) */
  private fmtMs(ms: number): string {
    const s: number = Math.floor(ms / 1000);
    const hh: number = Math.floor(s / 3600);
    const mm: number = Math.floor((s % 3600) / 60);
    const ss: number = s % 60;
    const mmS: string = mm < 10 ? '0' + mm : String(mm);
    const ssS: string = ss < 10 ? '0' + ss : String(ss);
    if (hh > 0) {
      return hh + ':' + mmS + ':' + ssS;
    }
    return mmS + ':' + ssS;
  }

  /** B4: videonote 环形进度弧重绘 (背景环 + 白色进度弧, 顶部起顺时针; Canvas 尺寸与气泡一致,
   *  半径留 5vp 边距; progCb/onReady/09-2 拖动驱动, vnCanvasReady 守卫跨复用误绘;
   *  09-2: 拖动中按 vnSeekRatio 绘弧并追加 PC SeekDot 白色圆点位置标记) */
  private drawVideoNoteArc(): void {
    if (!this.vnCanvasReady) return;
    const ctx = this.vnCanvasCtx;
    const w = ctx.width;
    const h = ctx.height;
    if (w <= 0 || h <= 0) return;
    ctx.clearRect(0, 0, w, h);
    const cx = w / 2;
    const cy = h / 2;
    const r = Math.min(w, h) / 2 - 5;
    // 09-2: 拖动中显示拖动比例 (跟手), 否则按播放器实时进度
    const ratio = this.vnSeekRatio >= 0 ? this.vnSeekRatio
      : (this.audioDur > 0 ? Math.min(1, Math.max(0, this.audioPos / this.audioDur)) : 0);
    ctx.lineWidth = 3;
    ctx.lineCap = 'round';
    // 背景环 (半透明白, 常显: 未播 0% 时也有圆环轮廓)
    ctx.strokeStyle = 'rgba(255,255,255,0.25)';
    ctx.beginPath();
    ctx.arc(cx, cy, r, 0, 2 * Math.PI);
    ctx.stroke();
    // 进度弧 (顶部起顺时针, 播放位置比例)
    if (ratio > 0) {
      ctx.strokeStyle = '#FFFFFF';
      ctx.beginPath();
      ctx.arc(cx, cy, r, -Math.PI / 2, -Math.PI / 2 + 2 * Math.PI * ratio);
      ctx.stroke();
    }
    // 09-2: PC SeekDot 位置标记 (白色圆点, 进度弧末端; 拖动中跟手, 提示可拖区域)
    if (ratio > 0) {
      const a = -Math.PI / 2 + 2 * Math.PI * ratio;
      ctx.fillStyle = '#FFFFFF';
      ctx.beginPath();
      ctx.arc(cx + r * Math.cos(a), cy + r * Math.sin(a), 4, 0, 2 * Math.PI);
      ctx.fill();
    }
  }

  /** 09-2: 环形拖动 seek PanGesture 判定 (onGestureJudgeBegin): 仅裁决本 Canvas 的 PAN 手势 —
   *  多选/媒体未就绪(时长未知)/播放器未持本播放项/触点不在环带 (半径 ±36vp) → REJECT,
   *  让位 List 滚动与行级手势 (防环带外拖动误触发 seek 劫持滚动) */
  private vnSeekJudge(gestureInfo: GestureInfo, event: BaseGestureEvent): GestureJudgeResult {
    if (gestureInfo.type !== GestureControl.GestureType.PAN_GESTURE) {
      return GestureJudgeResult.CONTINUE;
    }
    const mp = MediaPlayer.getInstance();
    if (this.selectMode || this.audioDur <= 0
      || !this.isPlayTarget(mp)) {
      return GestureJudgeResult.REJECT;
    }
    if (event.fingerList.length === 0 || this.vnCanvasW <= 0 || this.vnCanvasH <= 0) {
      return GestureJudgeResult.REJECT;   // 触点信息/Canvas 尺寸未知: 不劫持滚动
    }
    const f = event.fingerList[0];
    const dx = f.localX - this.vnCanvasW / 2;
    const dy = f.localY - this.vnCanvasH / 2;
    const dist = Math.sqrt(dx * dx + dy * dy);
    const r = Math.min(this.vnCanvasW, this.vnCanvasH) / 2 - 5;
    if (Math.abs(dist - r) > 36) {
      return GestureJudgeResult.REJECT;
    }
    return GestureJudgeResult.CONTINUE;
  }

  /** 09-2: 拖动开始 — 记录会话起点 (比例/环向角/坐标) 并暂停播放
   *  (拖动中暂停: 进度不再推进, 环形弧实时跟手重绘) */
  private vnSeekDragStart(event: GestureEvent): void {
    if (this.audioDur <= 0) return;   // 判定已挡, 此处兜底
    this.vnSeekStartRatio = Math.min(1, Math.max(0, this.audioPos / this.audioDur));
    this.vnSeekStartX = event.fingerList.length > 0 ? event.fingerList[0].localX : 0;
    this.vnSeekStartY = event.fingerList.length > 0 ? event.fingerList[0].localY : 0;
    this.vnSeekStartAngle = this.vnRingAngle(this.vnSeekStartX, this.vnSeekStartY);
    this.vnSeekRatio = this.vnSeekStartRatio;
    this.vnSeekWasPlaying = MediaPlayer.getInstance().getState() === PlayerState.Playing;
    MediaPlayer.getInstance().pause();
    this.drawVideoNoteArc();
  }

  /** 09-2: 拖动更新 — 触点环向角增量 (跨 0/2π 边界走最短路径) → 进度比例 clamp [0,1] */
  private vnSeekDragUpdate(event: GestureEvent): void {
    if (this.vnSeekRatio < 0) return;
    let cx = this.vnSeekStartX;
    let cy = this.vnSeekStartY;
    if (event.fingerList.length > 0) {
      cx = event.fingerList[0].localX;
      cy = event.fingerList[0].localY;
    } else {
      cx += event.offsetX;   // fingerList 缺失兜底: 起点 + 累计位移
      cy += event.offsetY;
    }
    const delta = this.vnAngleDelta(this.vnRingAngle(cx, cy), this.vnSeekStartAngle);
    this.vnSeekRatio = Math.min(1, Math.max(0, this.vnSeekStartRatio + delta / (2 * Math.PI)));
    this.drawVideoNoteArc();
  }

  /** 09-2: 拖动结束 — 松手 seek 到目标位置 (复用 MediaPlayer.seek, 越界内部捕获),
   *  拖动前在播则恢复播放 (PC 拖完续播语义) */
  private vnSeekDragEnd(): void {
    if (this.vnSeekRatio < 0) return;
    // v3 闭环 #8 观察项 (R4 补): 查看器打开期间单例已被接管 — 丢弃在途拖动, 不 seek/resume
    // (否则可能 resume 到查看器视频链, 双播放器闪断)
    if (this.viewerSession.isOpen) {
      this.vnSeekRatio = -1;
      this.drawVideoNoteArc();
      return;
    }
    const target = this.vnSeekRatio * this.audioDur;
    this.vnSeekRatio = -1;   // 先复位再 seek: seek 后 timeUpdate 走正常进度订阅重绘
    const mp = MediaPlayer.getInstance();
    mp.seek(target);
    // 拖动前在播 → 恢复播放 (PC 拖完续播语义); 缓冲中拖动 (Loading, 拖动期 pause 置了
    // pendingPause) → resume 仅清 pendingPause, 缓冲完成后正常起播不被拖动期暂停标记打断
    if (this.vnSeekWasPlaying || mp.getState() === PlayerState.Loading) {
      mp.resume();
    }
    this.drawVideoNoteArc();
  }

  /** 09-2: 拖动取消 (手势被系统打断) — 不 seek, 恢复拖动前播放态 */
  private vnSeekDragCancel(): void {
    if (this.vnSeekRatio < 0) return;
    // v3 闭环 #8 观察项 (R4 补): 查看器打开期间同 vnSeekDragEnd — 丢弃在途拖动
    if (this.viewerSession.isOpen) {
      this.vnSeekRatio = -1;
      this.drawVideoNoteArc();
      return;
    }
    this.vnSeekRatio = -1;
    const mp = MediaPlayer.getInstance();
    // 同 vnSeekDragEnd: 在播恢复; 缓冲中 (Loading) 清拖动期置的 pendingPause
    if (this.vnSeekWasPlaying || mp.getState() === PlayerState.Loading) {
      mp.resume();
    }
    this.drawVideoNoteArc();
  }

  /** 09-2: 触点 → 环向角 (顶部 0 起顺时针 [0, 2π), 与环形进度弧起点 -π/2 对齐; Canvas 本地坐标) */
  private vnRingAngle(x: number, y: number): number {
    let a = Math.atan2(y - this.vnCanvasH / 2, x - this.vnCanvasW / 2) + Math.PI / 2;
    if (a < 0) a += 2 * Math.PI;
    return a;
  }

  /** 09-2: 环向角增量 (最短路径: 跨 0/2π 边界不回跳一整圈) */
  private vnAngleDelta(cur: number, start: number): number {
    let d = cur - start;
    while (d > Math.PI) d -= 2 * Math.PI;
    while (d < -Math.PI) d += 2 * Math.PI;
    return d;
  }

  build() {
    // 外层 Column: 媒体 Stack + 09-3 转录按钮/文本区 (仅 videonote, 与 TGVoiceBubble 转录区同式)
    Column() {
      // 外层 Stack: 承载 onVisibleAreaChange 视野检测 (尺寸由子组件决定, 布局不变)
      Stack() {
        if (this.showVideo && !this.viewerSession.isOpen) {
          // v3 UI §4.3: 查看器打开期间 (isOpen) 不渲染播放态 — 让权给查看器
          // (正常路径已由 @Monitor 置 showVideo=false, 此处为渲染层兜底)
          TGVideoPlayerSurface({
            controller: this.xcController,
            xcId: 'video_' + String(this.msg.id),
            surfaceId: this.surfaceId,
            buffering: this.videoBuffering,
            // v5 契约 4.1 (坑 #89): 流式等待期下载进度下传 — 父组件此前不传,
            // 小框即使挂了 surface 也没有 % (用户以为没播)
            downloading: this.dlActive && this.mediaPath.length === 0,
            downloadPct: this.dlPct,
            // R6-9: 迷你进度条数据 (progCb 实时) + seek 上抛 (流式水位/缓冲期补发由 MediaPlayer 承担)
            posMs: this.audioPos,
            durMs: this.audioDur,
            onSeek: (ms: number): void => {
              MediaPlayer.getInstance().seek(ms);
            },
            aspect: this.videoAspect(),
            isVideoNote: this.isVideoNote(),
            selectMode: this.selectMode,
            onFullscreen: (): void => {
              // v5 契约 4.1: ⛶ 按钮 = 全屏交接 (记进度 → openViewer({ seekMs }));
              // 不再与封面单击同入口 (封面单击已改 startInlinePlay)
              this.openViewerFromInline();
            },
            onSurfaceTap: (): void => {
              // v5 契约 4.1: 点正在播的画面 — GIF = 取消静音继续小框 (不跳全屏);
              // videonote/普通视频 = 全屏交接 (与 ⛶ 同)
              if (this.isGif()) {
                this.unmuteGifInline();
              } else {
                this.openViewerFromInline();
              }
            },
            onLoad: (): void => {
              this.retrySurfaceStart();
            }
          })
          // PC_04: 竖屏视频旋转 (90° 步进应用到 XComponent 容器 rotate; 仅播放态容器旋转,
          // 封面/失败覆盖层不跟随; rotate 为渲染变换不参与布局, 容器尺寸维持原宽高比)
          .rotate({ angle: this.videoRotation })
        } else {
          TGVideoCoverView({
            thumb: this.videoThumb,
            duration: this.msg.mediaDuration,
            isVideoNote: this.isVideoNote(),
            aspect: this.videoAspect(),
            selectMode: this.selectMode,
            onPlay: (): void => {
              // v5 契约 4.1 (坑 #88): 封面单击主路径 = 气泡内播 (先小框, 扩大才全屏);
              // 不再 openViewer (一点就扩大是用户第一不满)
              this.startInlinePlay();
            }
          })
          // M7: spoiler 未揭示时封面高斯模糊 (blur(0)=不模糊, 揭示后正常显示);
          // 09-4: 密聊保密视频 (is_secret) 未按住时同样模糊 (按住显示松手恢复, 见 secretHeld)
          .blur(this.isSpoilerCovered() || (this.isSecret() && !this.secretHeld) ? 24 : 0)
        }
        // B4: videonote 环形进度弧 (播放中叠加于圆形视频边缘; 09-2 起为 seek 拖动热区:
        // 进度经 progCb → drawVideoNoteArc 实时重绘, onReady 时按当前进度补绘;
        // 触摸透传 (Transparent) — 点画面全屏/多选行级 onClick 不被拦截)
        if (this.showVideo && this.isVideoNote()) {
          Canvas(this.vnCanvasCtx)
            .width('100%')
            .height('100%')
            .hitTestBehavior(HitTestMode.Transparent)
            .onReady(() => {
              this.vnCanvasReady = true;
              this.vnCanvasW = this.vnCanvasCtx.width;   // 09-2: 捕获尺寸 (环带判定/角度换算)
              this.vnCanvasH = this.vnCanvasCtx.height;
              this.drawVideoNoteArc();
            })
            // 09-2: 环形拖动 seek (PC SeekDot 交互): 拖动中暂停、松手 MediaPlayer.seek 续播;
            // 环带外起点经 onGestureJudgeBegin REJECT, 让位 List 滚动
            .gesture(PanGesture({ fingers: 1, direction: PanDirection.All, distance: 5 })
              .onActionStart((event: GestureEvent): void => { this.vnSeekDragStart(event); })
              .onActionUpdate((event: GestureEvent): void => { this.vnSeekDragUpdate(event); })
              .onActionEnd((): void => { this.vnSeekDragEnd(); })
              .onActionCancel((): void => { this.vnSeekDragCancel(); })
            )
            .onGestureJudgeBegin((gestureInfo: GestureInfo, event: BaseGestureEvent): GestureJudgeResult => {
              return this.vnSeekJudge(gestureInfo, event);
            })
        }
        // B4: 播放中剩余时间角标 (-MM:SS, 右上角; videonote 用环形弧表达进度不重复显示, GIF 循环无剩余)
        if (this.showVideo && !this.isVideoNote() && !this.isGif() && this.audioDur > 0) {
          Row() {
            Text('-' + this.fmtMs(Math.max(0, this.audioDur - this.audioPos)))
              .fontSize(12)
              .fontColor(Color.White)
              .padding({ left: 8, right: 8, top: 3, bottom: 3 })
              .borderRadius(8)
              .backgroundColor($r('app.color.pc_overlay'))
              .hitTestBehavior(HitTestMode.None)
          }
          .width('100%')
          .justifyContent(FlexAlign.End)
          .padding({ right: 10, top: 6 })
          .position({ x: 0, y: 0 })   // R6-5: .align(Alignment.Top) 不生效, 显式定位顶部
          .hitTestBehavior(HitTestMode.None)   // 角标层纯显示: 穿透到下层画面, 不拦截点画面全屏
        }
        // V4 契约 2.4.3 规则 5 / 2.5 目标①: 未下载视频气泡 → 右上角进度环 (下载中) 或
        // 下载按钮 (未开始; MediaStore.download p16)。点封面仍打开查看器 (边下边播);
        // 环纯显示穿透, 按钮自身可点 (多选模式让位)
        if (!this.showVideo && !this.isVideoNote() && !this.isGif() && !this.videoError &&
          this.bubbleDlFid() > 0 && this.mediaPath.length === 0) {
          if (this.dlActive) {
              Stack({ alignContent: Alignment.Center }) {
                Progress({ value: this.dlPct >= 0 ? this.dlPct : 0, total: 100, type: ProgressType.Ring })
                  .width(36)
                  .height(36)
                  .color(Color.White)
                  .backgroundColor($r('app.color.pc_overlay'))
                  .style({ strokeWidth: 4 })
                Text(this.dlPct >= 0 ? String(Math.min(99, this.dlPct)) + '%' : '…')
                  .fontSize(10)
                  .fontColor(Color.White)
              }
              .width(40)
              .height(40)
              .borderRadius(20)
              .backgroundColor($r('app.color.pc_overlay'))
              .position({ x: '100%', y: 0 })   // R6-5: align(TopEnd) 不生效, markAnchor 右上锚定
              .markAnchor({ x: '100%', y: 0 })
              .offset({ x: -8, y: 6 })
              .hitTestBehavior(HitTestMode.None)   // 穿透: 点封面打开查看器 (边下边播)
            } else {
              Text('⬇')
                .fontSize(16)
                .fontColor(Color.White)
                .width(36)
                .height(36)
                .textAlign(TextAlign.Center)
                .borderRadius(18)
                .backgroundColor($r('app.color.pc_overlay'))
                .position({ x: '100%', y: 0 })   // R6-5: align(TopEnd) 不生效, markAnchor 右上锚定
                .markAnchor({ x: '100%', y: 0 })
                .offset({ x: -8, y: 6 })
                .onClick(() => {
                  if (this.selectMode) return;
                  this.startBubbleDownload();
                })
                .accessibilityText(rs('download_video', '下载视频'))
            }
        }
        // 播放失败覆盖层 (PC_04): surface 创建/播放失败 → "播放失败+重试"
        // (替代仅 toast/自动重试; 失败时 showVideo 已回封面, 覆盖层盖在封面上)
        if (this.videoError) {
          Column({ space: 8 }) {
            Text(rs('play_failed', '播放失败'))
              .fontSize(13)
              .fontColor(Color.White)
            Text(rs('export_retry', '重试'))
              .fontSize(12)
              .fontColor($r('app.color.pc_red'))
              .padding({ left: 8, right: 8, top: 4, bottom: 4 })
              .borderRadius(8)
              .onClick(() => {
                if (this.selectMode) return;   // 多选模式: 重试让位给切换选中
                this.videoError = false;
                // v5 契约 4.1 (坑 #90): 失败重试 = 再 startInlinePlay (小框重试),
                // 全屏是 ⛶ 的事 — 不再丢进查看器掩盖
                this.startInlinePlay();
              })
          }
          .width('100%')
          .constraintSize({ maxWidth: 430, maxHeight: '60%' })
          .aspectRatio(this.videoAspect())
          .justifyContent(FlexAlign.Center)
          .borderRadius(6)
          .backgroundColor($r('app.color.pc_overlay'))
          .accessibilityText(rs('video_play_failed_retry', '播放失败, 点击重试'))
        }
        // M7: 媒体 spoiler 遮罩 (深色半透明层 + 锁 + 『点击揭示』; 未揭示时拦截封面 onPlay,
        // 点击揭示后正常播放; 位于失败覆盖层之上)
        // 多选模式不渲染: 让位给行 onClick 切换选中 (手势不冒泡, 渲染层隔离)
        if (this.isSpoilerCovered() && !this.selectMode) {
          Column({ space: 8 }) {
            SymbolGlyph(SYM_LOCK)
              .fontSize(24)
              .fontColor([Color.White])
            Text(rs('click_to_reveal', '点击揭示'))
              .fontSize(13)
              .fontColor(Color.White)
          }
          .width('100%')
          .constraintSize({ maxWidth: 430, maxHeight: '60%' })
          .aspectRatio(this.videoAspect())
          .justifyContent(FlexAlign.Center)
          .backgroundColor('#66000000')
          .borderRadius(6)
          .gesture(TapGesture().onAction(() => {
            // 手势消费点击 (不冒泡到行级动作, 防揭示后同帧触发行级动作)
            this.revealSpoiler();
          }))
          .accessibilityText(rs('click_to_reveal', '点击揭示'))
        }
        // 09-4: 密聊保密视频消息遮罩 (messageVideoNote.is_secret tl:5117 "缩略图模糊+仅按住查看"):
        // onTouch 统一会话 (同 GroupCallPanel PTT 范式, 无手势识别竞争): Down 按住显示 /
        // Move 位移越界立即释放 (边缘手势中断恢复) / Up 时长<阈值=点击播放 (点击与按住共存) /
        // Cancel 释放; 遮罩本体在按住期间保持挂载 (仅内容/底色按 secretHeld 切换),
        // 防手势随组件销毁中断 (松手/点击释放必须等组件存活到手势完结);
        // 播放中 (showVideo) 不渲染; 多选模式不渲染 (让位给行 onClick 切换选中)
        if (this.isSecret() && !this.showVideo && !this.selectMode) {
          Column({ space: 8 }) {
            if (!this.secretHeld) {
              SymbolGlyph(SYM_LOCK)
                .fontSize(24)
                .fontColor([Color.White])
              Text(rs('video_secret_hold', '按住查看'))
                .fontSize(13)
                .fontColor(Color.White)
            }
          }
          .width('100%')
          .constraintSize({ maxWidth: 430, maxHeight: '60%' })
          .aspectRatio(this.videoAspect())
          .justifyContent(FlexAlign.Center)
          .backgroundColor(this.secretHeld ? '#00000000' : '#66000000')
          .borderRadius(6)
          .onTouch((e: TouchEvent) => {
            if (e.type === TouchType.Down) {
              this.secretTouchDown(e);
            } else if (e.type === TouchType.Move) {
              this.secretTouchMove(e);
            } else if (e.type === TouchType.Up) {
              this.secretTouchUp();
            } else if (e.type === TouchType.Cancel) {
              this.releaseSecret();
            }
          })
          // TapGesture 仅消费点击 (阻止冒泡到行级动作, 防揭示后同帧触发行级动作);
          // 播放判定在 onTouch Up 统一处理, 避免手势与触控双重触发
          .gesture(TapGesture().onAction(() => {}))
          .accessibilityText(rs('video_secret_hold', '按住查看'))
        }
        // 竖屏视频旋转按钮 (PC_04): 播放态 + 竖屏 (宽<高) 时显示, 点击 90° 步进旋转播放容器;
        // 与失败覆盖层共存: 失败时 showVideo 已回封面 → 按钮随播放态隐藏不叠加, 旋转角度跨失败保留 (重试沿用)
        if (this.showVideo && this.videoAspect() < 1) {
          Row() {
            SymbolGlyph(SYM_REFRESH)
              .fontSize(14)
              .fontColor([Color.White])
          }
          .width(32)
          .height(32)
          .justifyContent(FlexAlign.Center)
          .backgroundColor($r('app.color.pc_overlay'))
          .borderRadius(16)
          .position({ x: '70%', y: '78%' })
          .onClick(() => {
            if (this.selectMode) return;   // 多选模式: 旋转让位给切换选中
            this.videoRotation = (this.videoRotation + 90) % 360;
          })
          .accessibilityText(rs('rotate', '旋转'))
        }
        // R55 fix-50: 「已编辑」标记 = 编辑历史入口 (消息编辑过时显示; 点击打开
        // EditHistoryPanel, 对齐 MessageBubble onEditHistoryClick 链路 → onEditHistory
        // (dialogId, id) → HistoryPanel 路由; TapGesture 消费点击防冒泡 (封面 onPlay/
        // 行级动作不受干扰); 播放中/密聊保密视频不显示 (播放态状态行
        // 仍有 edited 标记; 密聊遮罩语义优先); 多选模式不渲染, 让位行 onClick 切换选中)
        if (this.showEditedMark() && !this.selectMode && !this.showVideo && !this.isSecret()) {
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
        // 视口自动播放 (PC_05 + M9): 进视口触发自动播放/恢复暂停, 出视口暂停;
      // 滚出视野后若被 List 回收, 由 aboutToRecycle 兜底停止
      .onVisibleAreaChange([0.0], (isVisible: boolean, currentRatio: number) => {
        if (isVisible) {
          // 出视口暂停后回视口 → 恢复播放 (保留进度与静音态, 不重头播); 未在播 → 自动播放判定;
          // 播放权判定按消息上下文 (isPlayTarget); 查看器打开期间 showVideo 已被让权清位
          if (this.showVideo && this.isPlayTarget(MediaPlayer.getInstance())) {
            MediaPlayer.getInstance().resume();
          } else {
            this.tryAutoPlay();
          }
        } else {
          // M9: 出视口暂停本气泡在播的视频 (停止外放声音/进度推进, 回视口时恢复);
          // v3: 查看器打开期间跳过 — 单例所有权=查看器, 本气泡出视口不得暂停查看器播放
          // (查看器播放本消息时 isPlayTarget 按消息上下文会误判)
          const mp = MediaPlayer.getInstance();
          if (!this.viewerSession.isOpen && this.isPlayTarget(mp) && mp.getState() === PlayerState.Playing) {
            mp.pause();
          }
        }
      })
      // 09-3: 视频消息转录按钮 (PC TranscribeButton roundview 语义, 仅 videonote;
      // 点击上抛行级 'speech' 动作 → HistoryActions.transcribeVoice 分类: 403/PREMIUM 弹
      // Premium 限制弹窗 (视频文案), 识别中 (pending) 隐藏防重复触发;
      // 试用额度提示不在此展示 (语音气泡已承载, 服务端试用为账号级)
      if (this.isVideoNote() && this.msg.speechState !== 'pending') {
        Row() {
          Text(this.transcribeLabel())
            .fontSize(11)
            .fontColor($r('app.color.pc_accent'))
        }
        .height(24)
        .padding({ left: 10, right: 10 })
        .borderRadius(12)
        .backgroundColor($r('app.color.pc_hover'))
        .margin({ left: 14, bottom: 8 })
        .onClick(() => {
          if (this.selectMode) return;   // 多选模式: 转写让位给切换选中
          this.onMenuAction('speech');
        })
        .accessibilityText(rs('video_speech_transcribe_name', '视频消息转文字'))
      }
      // 09-3: 视频消息转录文本 (recognizeSpeech 触发, updateMessageContent 回填
      // speechState/speechText; pending 灰字, text 常显 — 与 TGVoiceBubble 语音转录区同式)
      if (this.isVideoNote() && (this.msg.speechState === 'text' || this.msg.speechState === 'pending')) {
        Text(this.msg.speechText)
          .fontSize(12)
          .fontColor(this.msg.speechState === 'pending' ? $r('app.color.pc_text_hint') : $r('app.color.pc_text_secondary'))
          .width('100%')
          .padding({ left: 14, right: 14, bottom: 8 })
      }
      // 09-4: 密聊保密视频已读回执 (messageVideoNote.is_viewed tl:5117 "至少一名接收者已查看";
      // 服务端驱动双向显示, 收/发侧均展示 — tdesktop HistoryVideoNote 视频圆下方 "Viewed"
      // 小字同式; 与出站 ✓✓ 状态行 (MediaBubble) 互补, 密聊阅后即焚倒计时另属密聊域专项)
      if (this.isVideoNote() && this.isSecret() && (this.msg.videoNoteViewed ?? false)) {
        Text(rs('video_secret_viewed', '已读'))
          .fontSize(12)
          .fontColor($r('app.color.pc_text_secondary'))
          .width('100%')
          .padding({ left: 14, right: 14, bottom: 8 })
      }
    }
    .alignItems(HorizontalAlign.Start)
  }
}

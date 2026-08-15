/**
 * MediaViewerSession —— 媒体查看器唯一真源 (R64 自 core/state/MediaViewerSession.ets 重建)
 * 契约 docs/HARMONYOS-LINK-REFACTOR.md §2.2 / §4。
 *
 * 迁移来源: commons/core/src/main/ets/state/MediaViewerSession.ets (全文件逐字迁移)。
 * import 变化: rs/AppContext/Logger/MediaStore 改自 '@tgoh/core' (旧相对路径
 * ../service/ResText 等)。
 *
 * 任何入口 (气泡单击 / 相册格 / 共享媒体 / 资料头像) 打开全屏查看器必须走 open():
 *   - isOpen:      Cover 挂载开关 (MainWindow 根 bindContentCover 的 $$ 绑定;
 *                 禁止再用 viewerPath.length > 0 当挂载条件, 契约 §2.2);
 *   - generation:  每次 open 递增, 供 XComponent id ('viewer-video-'+generation)
 *                  与图片解码序列防串图 (二次打开 surface 不回调, 坑 #9);
 *   - items/index: 查看器条目与当前下标 (close 时保留供关闭动画, 不清理);
 *   - chatId/messageId/source: 打开上下文 (openMessageContent 上报 / 续播 key / 入口标签)。
 *
 * 关闭: close() 只翻 isOpen, Cover onWillDismiss 必须先 action.dismiss() 再 close (契约 §2.2)。
 * 切号: UiStore.reset + MediaViewerSession.close + MediaPlayer.stop (契约 §4 切号清单)。
 */
import { window } from '@kit.ArkUI'; // 窗口/UIContext: 非 UI 状态类经 getLastWindow 取 UIContext 弹 toast (History/FileSaver 同款先例)
import { rs } from '@tgoh/core';
import { AppContext } from '@tgoh/core';
import { Logger } from '@tgoh/core';
import { MediaStore } from '@tgoh/core'; // V4 PlaySlot: 打开/关闭时设置播放焦点 (暂停低优大下载, pump 大槽豁免)
import { NotificationCenter, TGEvent, StoriesStore } from '@tgoh/core'; // R64-V3: 查看器打开 → 通知 core StoriesStore 停故事 (去直连); 切号/登出事件 → 自关查看器

const L: Logger = Logger.module('MediaViewerSession');

/** 查看器条目 (契约 §2.2 原文: path 可空; fileId 可 0, path 空时必须 >0) */
export interface ViewerItem {
  kind: 'photo' | 'video' | 'document' | 'gif';
  path: string;       // 本地完整路径, 可空
  fileId: number;     // TDLib file.id, 可 0; path 空时必须 >0
  messageId: number;
  chatId: number;     // 群/频道为负, 只拒 0
  width: number;
  height: number;
  caption: string;
  mime: string;
  size: number;
  spoiler: boolean;
  stickerFormat: string;
  /** 原始文件名 (文档/媒体原名, 可空 ''; #14: MainWindow docNames 恒映射 '' 致查看器内
   *  文档名/PDF 打开按钮丢原始名)。可选字段 (ArkTS interface 先例: StoryViewItem / Models.ets
   *  多 ?: 字段; 内联字面量可不构造, 读侧必须 it.fileName ?? '' 兜底 — Models.ets:553 同款范式)。
   *  调用方 (HistoryPanel openViewerAt 等) 从 document.file_name 等来源填充; 旧调用方零改动。 */
  fileName?: string;
  /** 头像照片举报目标 file.id (可选; W16/E11 O1 接回)。调用方填充 — InfoPanel 群/频道
   *  头像查看器、UserProfilePanel 私聊头像查看器携带头像全图 (chatPhoto.sizes 最大尺寸)
   *  file.id; 普通消息媒体不填。0/缺省 = 查看器不启用「举报照片」菜单 (reportChatPhoto
   *  语义: 仅全图可报, file_id 须为被报照片本身; 所属会话取 open() 的 chatId)。
   *  与 fileName 同款可选域先例 (R6): 内联字面量可不构造, 读侧必须 it.reportFileId ?? 0
   *  兜底 — 旧调用方零改动。 */
  reportFileId?: number;
}

/** 打开来源标签 (入口审计/查看器行为区分) */
export type ViewerOpenSource = 'history' | 'shared' | 'profile' | 'info';

/** open() 入参 (契约 §2.2 目标链调用形参) */
export interface ViewerOpenParams {
  items: ViewerItem[];
  index: number;
  chatId: number;
  messageId: number;
  source: ViewerOpenSource;
  /** v5 契约 4.1: 气泡内播 → 全屏交接的续播位置 (ms; 缺省 0=从头)。
   *  查看器起播成功 (Gate 后) 经 consumeSeekMs 消费并 seek。 */
  seekMs?: number;
}

@ObservedV2
export class MediaViewerSession {
  private static instance: MediaViewerSession;

  /** 查看器是否打开 (窗口根 Cover 的挂载开关) */
  @Trace isOpen: boolean = false;
  /** 打开代次: 每次 open 递增; XComponent id 与解码序列携带, 防二次打开 surface 不回调 / 切图串图 */
  @Trace generation: number = 0;
  /** 查看器条目 (close 保留供关闭动画) */
  @Trace items: ViewerItem[] = [];
  /** 当前条目下标 (nav 越界不环绕) */
  @Trace index: number = 0;
  /** 打开上下文: 当前会话 chatId (群/频道为负, 仅 0 表示无会话上下文) */
  @Trace chatId: number = 0;
  /** 打开上下文: 当前消息 id (0 = 无) */
  @Trace messageId: number = 0;
  /** 打开来源 (入口标签) */
  @Trace source: ViewerOpenSource = 'history';
  /** v5 契约 4.1: 气泡内播交接的续播位置 (ms; 0=从头)。open() 存下, 查看器
   *  Gate 起播成功后 consumeSeekMs() 取走并 seek; 消费即清 (单次交接语义)。 */
  private pendingSeekMs: number = 0;
  /** 账号变更事件已订阅标记 (getInstance 时订阅, 单例生命周期内不退订) */
  private subscribedAccountEvents: boolean = false;

  static getInstance(): MediaViewerSession {
    if (!MediaViewerSession.instance) {
      MediaViewerSession.instance = new MediaViewerSession();
      MediaViewerSession.instance.subscribeAccountEvents();
    }
    return MediaViewerSession.instance;
  }

  /**
   * R64-V3 切号/登出事件订阅 (getInstance 时注册, 单例生命周期内不退订):
   *  - TGEvent.SwitchAccount: switchTo 末段广播覆盖;
   *  - TGEvent.PlaybackStopRequested: addAccount/logout 等非切换路径 (发布方 core)。
   * 任一触发即 close() — 原 core AccountManager/Session 直连本单例 close() 的去直连
   * (与 @tgoh/video MediaPlayer 停播同源成对, 契约 §4 切号清单: 旧账号查看器 Cover
   * 不得跨号残留); close 幂等 (未开时 no-op)。
   */
  private subscribeAccountEvents(): void {
    if (this.subscribedAccountEvents) {
      return;
    }
    this.subscribedAccountEvents = true;
    NotificationCenter.getInstance().observe(TGEvent.SwitchAccount, (): void => {
      this.close();
    });
    NotificationCenter.getInstance().observe(TGEvent.PlaybackStopRequested, (): void => {
      this.close();
    });
  }

  /** 打开查看器唯一入口。
   *  校验 (契约 §2.2): 任一条目 path==='' 且 fileId===0 (无本地文件且无远端引用) → 拒绝打开,
   *  状态不动并 toast「文件不可用」; path==='' && fileId>0 是合法的未下载项, 必须放行。
   *  打开成功时 generation++ 且 isOpen=true (两者同一帧生效, Cover 与 surface 一起刷新)。 */
  open(params: ViewerOpenParams): void {
    const items: ViewerItem[] = params.items;
    if (items.length === 0) {
      this.showFileUnavailable();
      return;
    }
    for (let i = 0; i < items.length; i++) {
      if (items[i].path === '' && items[i].fileId === 0) {
        this.showFileUnavailable();
        return;
      }
    }
    this.items = items;
    const idx: number = params.index;
    // index 越界夹取到最近有效边界 (负 → 0; 超长 → 末项; 不环绕) — 契约 §2.2 校验
    const max: number = items.length - 1;
    this.index = idx < 0 ? 0 : (idx > max ? max : idx);
    this.chatId = params.chatId;
    this.messageId = params.messageId;
    this.source = params.source;
    // v5 契约 4.1: 交接续播位置 (气泡 startInlinePlay → ⛶ → open({ seekMs }))
    this.pendingSeekMs = params.seekMs !== undefined ? params.seekMs : 0;
    this.generation++;
    const wasOpen: boolean = this.isOpen;
    this.isOpen = true;
    // R64-V3 去直连: 查看器打开 (isOpen 上升沿) → 通知 core StoriesStore 停故事 — 原
    // StoriesStore 轮询 MediaViewerSession.isOpen 上升沿扇出停播回调, 轮询已删 (core 不再
    // 直连查看器); 打开事件即上升沿, 语义等价 (关闭不自动续播, 契约 §2.3 边界不变)
    if (!wasOpen) {
      StoriesStore.getInstance().notifyViewerOpened();
    }
    // V4 契约 2.4.3 PlaySlot: 查看器打开 → 播放焦点 = 当前条目 fileId (0=图片无下载;
    // MediaStore 暂停所有 p<16 在途大文件把带宽让给当前视频 + pump 大槽豁免)
    MediaStore.getInstance().setPlayFocus(this.items[this.index].fileId);
    console.info(`MediaViewerSession.open: items=${items.length} index=${this.index} gen=${this.generation} source=${this.source}`);
  }

  /** 关闭查看器: 只翻 isOpen; items/index 保留供 Cover 关闭动画 (契约 §2.2) */
  close(): void {
    if (!this.isOpen) {
      return;
    }
    this.isOpen = false;
    // V4 PlaySlot: 查看器关闭 → 清除播放焦点 (恢复普通大槽调度, 被暂停的自动下载由
    // 用户/autoDownload 重试路径 resume; 幂等 no-op)
    MediaStore.getInstance().setPlayFocus(-1);
  }

  /** v5 契约 4.1: 取走并清除交接续播位置 (查看器 Gate 起播成功后调用; 0=无交接) */
  consumeSeekMs(): number {
    const v: number = this.pendingSeekMs;
    this.pendingSeekMs = 0;
    return v;
  }

  /** 左右翻页: index 越界不环绕 (契约 §2.2 / UI 手册 §4.2) */
  nav(dir: 1 | -1): void {
    if (!this.isOpen || this.items.length === 0) {
      return;
    }
    const next: number = this.index + dir;
    if (next < 0 || next >= this.items.length) {
      return;
    }
    this.index = next;
    // v5 契约 4.5 (坑 #76): 左右滑也要换 PlaySlot — 播放焦点跟随当前条目
    // (applyNav 直写 index 的另一路在 MediaViewer.applyNav 补, 两处都写以免漏)
    MediaStore.getInstance().setPlayFocus(this.items[this.index].fileId);
  }

  /** 经窗口 UIContext 弹 toast (非 UI 状态类无组件上下文; PermissionManager.showToast 先例,
   *  窗口不可用静默 — toast 为辅助提示, 不阻断业务) */
  private showFileUnavailable(): void {
    try {
      const ctx = AppContext.get();
      window.getLastWindow(ctx).then((win: window.Window) => {
        win.getUIContext().getPromptAction().showToast({ message: rs('media_viewer_file_unavailable', '文件不可用') });
      }).catch(() => {});
    } catch (e) {
      L.warn('MediaViewerSession toast 展示失败 %{public}s', JSON.stringify(e));
    }
  }
}

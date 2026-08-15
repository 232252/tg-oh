import { TGMessage, MessageStatus, createBlankMessage, rs } from '@tgoh/core';
import { MediaStore } from '@tgoh/core';
import { History } from '@tgoh/core';
import { Dialogs } from '@tgoh/core';
import { AppConfig } from '@tgoh/core';
import { TDLibService } from '@tgoh/core';
import { toFileUri } from '@tgoh/utils';
import { deviceInfo } from '@kit.BasicServicesKit';
import { StickerAnimView, computeStickerSize } from './StickerAnimView';
import { TGStickerSetDetail } from '../../ui/panels/TGStickerSetDetail';
import { SetStickerItem } from '../../ui/panels/StickerSetData';
import { TGBubbleStatusRow, computeMessageStatusText } from '../../message/meta/TGBubbleStatusRow';
import { TGReactionsRow } from '../../message/meta/TGReactionsRow';
import { isPrivateChat } from '../../message/row/MessageRowResolver';

/** 大 emoji 显示上限 (vp; M2: isBigEmoji 消息不再固定 140vp, 上限 192vp 且按消息可用宽度自适应) */
const BIG_EMOJI_SIZE: number = 192;

/** 账号+会话+消息 id ('账号id|dialogId|msg.id') → 所属贴纸集 id 缓存 (openDetail 重复点击跳过 getMessage; '' = 已确认无集不可打开; 集 id 不可变; TDLib message id 仅会话内唯一, 跨会话撞号会开错贴纸集, 故键带会话维度; 键前缀账号 user id — 多账号切换后同会话同消息号语义随账号变化, 防跨账号开错集, 键源同 MessageRowResolver.accountKey) */
const detailSetIdCache: Map<string, string> = new Map<string, string>();

/** 账号维度缓存键: 前缀当前账号 user id (对照 MessageRowResolver.ets:23 accountKey 同款账号键来源) */
function detailSetKey(dialogId: number, msgId: number): string {
  return String(AppConfig.getInstance().currentUserId) + '|' + String(dialogId) + '|' + String(msgId);
}

/**
 * PC 风贴纸气泡 (格式路由 + webm 动态播放)
 * - webp 贴纸: 下载后 Image 显示
 * - tgs 动画贴纸: StickerAnimView (rlottie 逐帧渲染循环播放)
 * - webm 动画贴纸: Video 组件循环播放 (VP8/VP9), 本体下载失败降级静态缩略图
 */
@ReusableV2
@ComponentV2
export struct StickerBubble {
  @Param msg: TGMessage = createBlankMessage();
  /** 多选模式 (点击让位给切换选中, 不打开贴纸集详情) */
  @Param selectMode: boolean = false;
  /** 点击 reaction → 打开反应者列表 (messageId, emoji, customEmojiId) */
  @Param onReactionClick: (messageId: number, emoji: string, customEmojiId: string) => void = () => {};
  /** 失败消息点击重发 (tdesktop 点击红圈行为) */
  @Param onResend: (msgId: number) => void = () => {};
  /** 点击✓✓已读标记 → 查看已读者列表 (chatId, messageId) */
  @Param onShowReaders: (chatId: number, messageId: number) => void = () => {};
  /** F07: 点击「已编辑」标记 → 打开编辑历史面板 (chatId, messageId; TDLib 无
   *  getMessageEditHistory, 面板展示 EditHistoryStore 本地快照时间线) */
  onEditHistory: (chatId: number, messageId: number) => void = () => {};

  @Local path: string = '';
  @Local thumbPath: string = '';
  /** 消息可用宽度 (vp; 父行 onAreaChange 实测传入, 0=未知回退默认上限。
   *  必须由父级提供: 本组件宽度随贴纸尺寸变化, 自测 (onAreaChange) 会形成"尺寸→容器宽→再收缩"反馈环,
   *  竖贴纸/大 emoji 逐次收缩到保底 48vp) */
  @Param maxWidth: number = 0;
  /** webm Video 控制器 (滚出视野暂停/恢复) */
  private webmCtrl: VideoController = new VideoController();
  /** 复用过期守卫 */
  private loadSeq: number = 0;
  /** 贴纸集详情浮层 (bindSheet 窗口级 Sheet 承载, 契约 §3#3: 原 bindContentCover 挂
   *  消息行内非窗口根有全屏不显示风险, 面板语义改 Sheet — 见 detailSheetOptions) */
  @Local showDetail: boolean = false;
  /** 详情集 id (点击时经 getMessage 从原始消息解析 content.sticker.set_id) */
  @Local detailSetId: string = '';
  /** 打开详情防重复 (getMessage 异步期间) */
  private openingDetail: boolean = false;
  /** 详情请求过期守卫 (reload 递增, 防旧 getMessage 响应写新消息状态) */
  private detailSeq: number = 0;

  aboutToAppear(): void {
    this.reload();
  }

  /** 复用钩子: 父行复用时 aboutToAppear 不再触发, 重置并按新 msg 重载 */
  aboutToReuse(): void {
    this.reload();
  }

  aboutToRecycle(): void {
    this.loadSeq++;   // 使池化期间的旧下载回调失效
    this.detailSeq++;   // 使池化期间在途的 getMessage 详情响应失效 (与 reload 同步过期)
  }

  private reload(): void {
    this.loadSeq++;
    this.detailSeq++;   // 使在途详情请求过期
    this.openingDetail = false;   // 解锁 (防旧详情请求悬挂导致新消息点不开)
    this.path = '';
    this.thumbPath = '';
    // 复用/重载时关闭详情浮层 (防止旧浮层残留到新消息)
    this.showDetail = false;
    this.tryLoad();
  }

  private async tryLoad(): Promise<void> {
    const ref = this.msg.mediaFileRef;
    if (!ref || ref.tdFileId <= 0) return;
    const seq = this.loadSeq;   // 复用过期守卫
    try {
      if (this.msg.stickerFormat === 'webm') {
        // webm 动画贴纸 → 下载本体用 Video 组件循环播放; 缩略图作降级兜底
        try {
          const p = await MediaStore.getInstance().download(ref.tdFileId, 2);
          if (seq === this.loadSeq && p.length > 0) {
            this.path = p;
            return;
          }
          // 下载返回空串 (极小概率) 与失败同路径: 继续降级静态缩略图
        } catch (e) {
          // 本体下载失败: 降级静态缩略图
        }
        if (seq !== this.loadSeq) return;   // 复用/重载: 不再发起降级下载
        if (this.msg.thumbFileId > 0) {
          const t = await MediaStore.getInstance().download(this.msg.thumbFileId, 2);
          if (seq === this.loadSeq && t.length > 0) this.thumbPath = t;
        }
        return;
      }
      const p = await MediaStore.getInstance().download(ref.tdFileId, 2);
      if (seq === this.loadSeq && p.length > 0) this.path = p;
    } catch (e) {
      // 下载失败: 保留 emoji 占位
    }
  }

  private aspect(): number {
    const w = this.msg.mediaWidth;
    const h = this.msg.mediaHeight;
    if (w > 0 && h > 0) return w / h;
    return 1;
  }

  /**
   * 贴纸显示尺寸 (vp):
   * - 大 emoji (isBigEmoji): 上限 BIG_EMOJI_SIZE, 并按消息可用宽度自适应 min(BIG_EMOJI_SIZE, 容器宽×0.5) (去掉 140vp 硬编码)
   * - 普通贴纸: computeStickerSize 按宽高比自适应 (最长边 ≤140vp, 不超容器宽, 不拉伸变形)
   */
  private stickerDisplaySize(): number {
    if (this.msg.isBigEmoji === true) {
      if (this.maxWidth > 0) {
        return Math.max(48, Math.min(BIG_EMOJI_SIZE, this.maxWidth * 0.5));
      }
      return BIG_EMOJI_SIZE;
    }
    return computeStickerSize(this.msg.mediaWidth, this.msg.mediaHeight, this.maxWidth);
  }

  /** 无贴纸图片时的占位字形: 优先贴纸 emoji, 其次消息文本 (大 emoji 消息仅文本), 兜底 🔄 */
  private fallbackEmojiText(): string {
    if (this.msg.stickerEmoji.length > 0) return this.msg.stickerEmoji;
    if (this.msg.text.length > 0) return this.msg.text;
    return '🔄';
  }

  /** 占位字形字号: 大 emoji 按显示尺寸等比 (字形≈0.8×显示宽), 普通贴纸固定 40vp */
  private fallbackEmojiFont(): number {
    return this.msg.isBigEmoji === true ? Math.round(this.stickerDisplaySize() * 0.8) : 40;
  }

  /**
   * 点击贴纸气泡 → 打开贴纸集详情。
   * TGMessage 映射不保留 set_id, 这里经 getMessage 取原始消息解析 content.sticker.set_id (int64 字符串透传)。
   * 解析结果按会话+消息 id 模块级缓存, 同消息重复点击不再重复 getMessage。
   */
  private async openDetail(): Promise<void> {
    // 多选模式: 点击让位给切换选中 (行 onClick 负责 toggle), 防止打开详情浮层+选中叠加触发
    if (this.selectMode) return;
    // 大 emoji 消息 (messageBigEmoji) 无贴纸集 (仅 emoji 文本), 点击不打开详情
    if (this.msg.isBigEmoji === true) return;
    if (this.msg.id <= 0) return;
    // 缓存命中: 直接开详情/提示, 不再发 getMessage (集 id 不可变, 缓存安全)
    const cachedId = detailSetIdCache.get(this.detailCacheKey());
    if (cachedId !== undefined) {
      if (cachedId.length === 0) {
        this.getUIContext().getPromptAction().showToast({ message: rs('sticker_set_open_failed', '无法打开贴纸集') });
      } else {
        this.detailSetId = cachedId;
        this.showDetail = true;
      }
      return;
    }
    if (this.openingDetail) return;
    this.openingDetail = true;
    const seq = this.detailSeq;   // 复用过期守卫
    try {
      const raw = await TDLibService.getInstance().getMessage(this.msg.dialogId, this.msg.id);
      if (seq !== this.detailSeq) return;   // 复用/重载: 旧响应不写新消息状态
      const content = raw['content'] as Record<string, Object> | undefined;
      const st = content ? (content['sticker'] as Record<string, Object> | undefined) : undefined;
      const setId = st ? String(st['set_id'] ?? '') : '';
      if (setId.length === 0 || setId === '0') {
        this.cacheDetailSetId(this.msg.dialogId, this.msg.id, '');
        this.getUIContext().getPromptAction().showToast({ message: rs('sticker_set_open_failed', '无法打开贴纸集') });
        return;
      }
      this.cacheDetailSetId(this.msg.dialogId, this.msg.id, setId);
      this.detailSetId = setId;
      this.showDetail = true;
    } catch (e) {
      // 消息已删除/无权限等 → 兜底提示 (网络失败不缓存, 允许下次重试)
      this.getUIContext().getPromptAction().showToast({ message: rs('sticker_set_open_failed', '无法打开贴纸集') });
    } finally {
      if (seq === this.detailSeq) this.openingDetail = false;
    }
  }

  /** 缓存键: TDLib message id 仅会话内唯一, 跨会话撞号会开错贴纸集, 故键带会话维度; 再加账号前缀防跨账号撞键 (详见模块头) */
  private detailCacheKey(): string {
    return detailSetKey(this.msg.dialogId, this.msg.id);
  }

  /** 写集 id 缓存 (键含账号+会话维度; 上限 500, 超限淘汰最早; 与预览路径缓存同款) */
  private cacheDetailSetId(dialogId: number, msgId: number, setId: string): void {
    if (detailSetIdCache.size >= 500) {
      const firstKey = detailSetIdCache.keys().next();
      if (!firstKey.done) detailSetIdCache.delete(firstKey.value);
    }
    detailSetIdCache.set(detailSetKey(dialogId, msgId), setId);
  }

  /** webm 视野变化: 滚出视野暂停, 回到视野恢复 (与 StickerGrid webm 同款暂停逻辑) */
  private onWebmVisChanged(isVisible: boolean): void {
    try {
      if (isVisible) {
        this.webmCtrl.start();
      } else {
        this.webmCtrl.pause();
      }
    } catch (e) {
      // 播放器未就绪/已销毁时忽略
    }
  }

  /**
   * webm 播放失败 (Video onError): 清路径 → 落静态缩略图分支, 杜绝黑屏。
   * 语义对齐 StickerGrid markPlayFailed 降级 (气泡无共享 StickerWebmPlayer, 本地降级;
   * 缩略图平时仅本体下载失败时才取, 播放失败场景未取过则补拉)。
   */
  private onWebmPlayFailed(): void {
    if (this.path.length === 0) return;
    const seq = this.loadSeq;
    this.path = '';
    if (this.thumbPath.length === 0 && this.msg.thumbFileId > 0) {
      MediaStore.getInstance().download(this.msg.thumbFileId, 2).then((t: string) => {
        if (seq === this.loadSeq && t.length > 0) this.thumbPath = t;
      }).catch(() => {
        // 缩略图也失败: 保持 emoji 占位兜底
      });
    }
  }

  /** 详情内点击贴纸即发 (复用 Composer 同款 History.sendSticker 链路, 按远端 fileId 发送)。
   *  回复态透传 (R10, 同 Composer.pickStickerSuggest #56 范式): 快照经 History 公开访问器
   *  getComposeState() 读取 (本组件无 composeState 镜像, 同 ComposerAttach:297 范式) — 仅回复态
   *  (mode===1) 显式透传 sendSticker 第 5 参 replyToMessageId 并 cancelCompose 消费回复条
   *  (防回复条残留、下一条文本消息误挂旧 reply_to); 编辑态 (mode===2) 不得把被编辑消息 id
   *  当 reply_to 误挂 (全仓一致, History.sendSticker 已支持 replyToMessageId>0 附
   *  inputMessageReplyToMessage)。
   *  B9 W6 发送拦截 (对齐 Composer 发送入口语义; 拦截时 toast + 不关面板可重发):
   *  ① no_send_permission — 判据与 Composer.checkWritePermission 同源 (can_send_basic_messages
   *  → Dialogs.ets:2221 映射 __tdChat.canSendMessages; 同 HistoryPanel.locationWriteRestricted
   *  L3922-3925 范式) — 禁言/只读会话经贴纸集详情面板绕过发送的缺口在此封死;
   *  ② 慢速模式 — Composer.slowModeBlocked 依赖其私有倒计时 (发送后 beginSlowModeCountdown),
   *  本组件不可得 (同 HistoryPanel L4246-4247 已登记缺口) → 由服务端 400 兜底: sendSticker
   *  返回 false → 下方 Y14 失败路径 toast + 面板保留 (等价"拦截不关面板"语义)。
   *  Y14 发送成败可感知 (W6): 失败 toast + 面板保留 (可重发); 成功才关面板 (对齐
   *  Composer.onSendSticker:3883-3901 / onSendGif:3907-3926 范式, A1/A2 已 Promise<boolean>) */
  private sendFromSet(item: SetStickerItem): void {
    const dlg = Dialogs.getInstance().getSelected();
    if (dlg !== undefined && dlg.__tdChat !== undefined && dlg.__tdChat.canSendMessages === false) {
      this.getUIContext().getPromptAction().showToast({ message: rs('no_send_permission', '您暂无发送权限') });
      return;
    }
    const cs = History.getInstance().getComposeState();
    const replyToMsgId: number = cs.mode === 1 ? cs.targetId : 0;
    if (replyToMsgId > 0) {
      History.getInstance().cancelCompose();
    }
    History.getInstance().sendSticker(item.fileId, item.emoji, item.width, item.height, replyToMsgId).then((ok: boolean) => {
      if (!ok) {
        this.getUIContext().getPromptAction().showToast({ message: rs('send_failed', '发送失败') });
        return;
      }
      this.showDetail = false;
    });
  }

  /** 贴纸集详情浮层 builder (bindSheet 窗口级 Sheet 承载) */
  @Builder
  stickerSetCover() {
    TGStickerSetDetail({
      setId: this.detailSetId,
      onClose: () => { this.showDetail = false; },
      onSend: (item: SetStickerItem): void => { this.sendFromSet(item); }
    })
  }

  /** 平板/2in1 判断 (deviceInfo 设备类型; 契约 §2.1.A 平板 CENTER — TGMediaPanels 同款惯例) */
  private isTabletOr2in1(): boolean {
    const t: string = deviceInfo.deviceType;
    return t === 'tablet' || t === '2in1';
  }

  /** 详情 Sheet 形态 (契约 §2.1.A / §3#3): 手机 LARGE 全屏 (P2 评估: TGStickerSetDetail
   *  卡片定高 420, 超 MEDIUM (~50% 屏高) 裁底 → 改 LARGE 全量容纳, 底栏 分享/复制链接 恒可达);
   *  平板/2in1 CENTER 固定宽 420 (详情面板 92%/max480, 420 内完整容纳) */
  private detailSheetOptions(): SheetOptions {
    if (this.isTabletOr2in1()) {
      return {
        preferType: SheetType.CENTER,
        width: 420,
        showClose: true,
        dragBar: true,
        // 契约 §3 #10: Sheet 关闭 (遮罩/下滑/✕/返回键) 必复位 — $$ 双向绑定已同步, onDisappear 兜底
        onDisappear: () => { this.showDetail = false; }
      };
    }
    return {
      detents: [SheetSize.LARGE],
      showClose: true,
      dragBar: true,
      onDisappear: () => { this.showDetail = false; }
    };
  }

  build() {
    Column() {
      Stack() {
        if (this.msg.stickerFormat === 'tgs' && this.msg.mediaFileRef) {
          // tgs 动画贴纸 (rlottie 通用动画组件; 大 emoji/窄容器按可用宽度自适应, 不拉伸)
          StickerAnimView({
            fileId: this.msg.mediaFileRef.tdFileId,
            mediaWidth: this.msg.mediaWidth,
            mediaHeight: this.msg.mediaHeight,
            displaySize: this.stickerDisplaySize(),
          })
        } else if (this.msg.stickerFormat === 'webm' && this.path.length > 0) {
          // webm 动画贴纸 → Video 组件循环播放 (VP8/VP9, 隐藏控制条; 滚出视野暂停, 回视野恢复)。
          // 平台说明 (文档 UI-TDLIB-REBUILD §7.7/§13.6): 鸿蒙无独立 webm 贴纸解码器,
          // Video 组件是唯一官方播放途径; path 来自 MediaStore.download (complete 后返回),
          // 等价 fdSrc 完整文件播放 — 不参与 dataSrc 边下边看, 不喂空洞 temp 路径 (禁令 3)。
          Video({ src: toFileUri(this.path), controller: this.webmCtrl })
            .width(this.stickerDisplaySize())
            .aspectRatio(this.aspect())
            .controls(false)
            .autoPlay(true)
            .loop(true)
            .muted(true)
            .objectFit(ImageFit.Contain)
            .onVisibleAreaChange([0.0], (isVisible: boolean, currentRatio: number) => {
              this.onWebmVisChanged(isVisible);
            })
            // 播放失败 → 降级静态缩略图 (无黑屏; 与 StickerGrid markPlayFailed 同款语义, 见 onWebmPlayFailed)
            .onError(() => {
              this.onWebmPlayFailed();
            })
        } else if (this.msg.stickerFormat === 'webm' && this.thumbPath.length > 0) {
          // webm 本体下载失败: 降级静态缩略图
          Image(toFileUri(this.thumbPath))
            .width(this.stickerDisplaySize())
            .aspectRatio(this.aspect())
            .objectFit(ImageFit.Contain)
            // 贴纸静态缩略图降采样 (140vp → 280px @2x)
            .sourceSize({ width: 280, height: 280 })
        } else if (this.path.length > 0) {
          // webp 静态贴纸
          Image(toFileUri(this.path))
            .width(this.stickerDisplaySize())
            .aspectRatio(this.aspect())
            .objectFit(ImageFit.Contain)
            // 同上
            .sourceSize({ width: 280, height: 280 })
        } else {
          Text(this.fallbackEmojiText())
            .fontSize(this.fallbackEmojiFont())
            // 占位盒与贴纸实图同几何 (宽 displaySize, 高按宽高比), 防加载完成时气泡高度跳变
            .width(this.stickerDisplaySize())
            .height(this.stickerDisplaySize() / this.aspect())
            .textAlign(TextAlign.Center)
        }
      }
      // 点击贴纸气泡 → 打开贴纸集详情
      .onClick(() => { this.openDetail(); })
      // 契约 §3#3 / §2.1.A: 详情浮层面板语义 (半透明遮罩+居中卡片, 非全屏沉浸) 由
      // bindContentCover 迁 bindSheet — 原挂载点 = @ReusableV2 消息行内 Stack (非窗口根),
      // 全屏 Cover 挂非窗口根存在不显示/随行复用销毁风险; Sheet 由系统弹层渲染与锚点无关
      .bindSheet($$this.showDetail, () => { this.stickerSetCover(); }, this.detailSheetOptions())

      // Reactions 行 (消息底部反应胶囊 + 计数; 点击打开反应者列表, 由父级路由)
      if (this.msg.reactions.length > 0) {
        TGReactionsRow({
          messageId: this.msg.id,
          reactions: this.msg.reactions,
          // R35 FIX-A1: 多选模式让位切换选中 (反应点击/长按均不响应)
          selectMode: this.selectMode,
          onReactionClick: (messageId: number, emoji: string, customEmojiId: string): void => {
            this.onReactionClick(messageId, emoji, customEmojiId);
          }
        })
      }
      // 时间/状态行 (已编辑/浏览量/转发数/回复数/TTL/发送状态/时间; 失败重发/✓✓看读者由父级路由)
      TGBubbleStatusRow({
        edited: this.msg.isEdited,
        views: this.msg.views,
        forwards: this.msg.forwards,
        replies: this.msg.replies,
        ttl: this.msg.ttl,
        statusText: computeMessageStatusText(this.msg, false, isPrivateChat(this.msg.dialogId)),
        isOutgoing: this.msg.isOutgoing,
        isRead: this.msg.isOutgoing && (this.msg.isRead || this.msg.status === MessageStatus.Read),
        isFailed: this.msg.status === MessageStatus.Failed,
        onStatusClick: (): void => {
          if (this.msg.status === MessageStatus.Failed) {
            this.onResend(this.msg.id);
          } else if (this.msg.isOutgoing && (this.msg.isRead || this.msg.status === MessageStatus.Read)) {
            // ✓✓ 已读 → 查看已读者列表
            this.onShowReaders(this.msg.dialogId, this.msg.id);
          }
        },
        // F07: 已编辑标记 → 编辑历史面板 (HistoryPanel 路由; 仅已编辑消息挂可点击, 同 MessageMetaBuilder 范式)
        onEditHistoryClick: this.msg.isEdited ? ((): void => {
          if (this.selectMode) return;
          this.onEditHistory(this.msg.dialogId, this.msg.id);
        }) : undefined
      })
    }
    .alignItems(HorizontalAlign.Start)
  }
}

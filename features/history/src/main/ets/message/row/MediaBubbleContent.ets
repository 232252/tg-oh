// R64-2a: 自 pc/history/MediaBubbleContent.ets 迁入 (纯移动)
import { TGMessage, MessageType, createBlankMessage, resolveServiceText, rs } from '@tgoh/core';
import { TGPhotoBubble } from '../bubbles/TGPhotoBubble';
import { TGVideoBubble } from '../bubbles/TGVideoBubble';
import { TGLocationCard, TGContactCard } from '../bubbles/TGMediaInfoCard';
import { TGCallBubble } from '../bubbles/TGCallBubble';
import { TGVoiceBubble } from '../bubbles/TGVoiceBubble';
import { TGMusicBubble } from '../bubbles/TGMusicBubble';
import { TGFileBubble } from '../bubbles/TGFileBubble';
import { MediaBubblePollSection } from './MediaBubblePollSection';

/**
 * PC 风媒体消息主体分派 (自 MediaBubble build 分派链拆出)。
 * 按 msg.mediaType 分发到各媒体主体构件 (ui/panels/): 图片/视频/GIF/videonote/
 * 投票/位置/联系人/语音/音频/通话/文件。纯展示壳: 无 @State 无生命周期,
 * selectMode 守卫与回调动作经 props 注入 (守卫统一在父组件 wrapper 层)。
 * 投票分支渲染 MediaBubblePollSection (自持勾选/提交状态并委托 TGPollController)。
 */
@ComponentV2
export struct MediaBubbleContent {
  @Param msg: TGMessage = createBlankMessage();
  /** 多选模式: 内容动作让位给切换选中 (父组件 wrapper 已守卫, 本组件透传) */
  @Param selectMode: boolean = false;
  /** 文件消息『打开』→ 查看器文档预览 (父级负责找本地路径并传 docName/docSize) */
  @Param onOpenDocument: () => void = () => {};
  /** 媒体气泡专属菜单动作 (F10): 语音 转发/保存/删除、音乐 删除/转发/另存为 中与行级菜单
   *  重合的动作 ('forward'/'save'/'delete') 经此上抛直连行级菜单动作 */
  @Param onMenuAction: (type: string) => void = () => {};
  /** 通话记录气泡点击 → 回拨 (父级路由同 MessageBubble.onCallClick) */
  @Param onCallClick: (msg: TGMessage) => void = () => {};
  /** 通话气泡右键菜单「视频通话」→ 视频回拨 (R28 FIX-J3: 透传 TGCallBubble onCallVideo → 父级路由) */
  @Param onCallVideoClick: (msg: TGMessage) => void = () => {};
  /** 音乐『另存为』(保存到文件) 行级菜单无对应动作, 由父组件内部走下载保存链路 (saveMusicAs) */
  @Param onSaveAs: () => void = () => {};

  /**
   * 未接来电判定: 直接消费 mapper 已映射的 MessageType.MissedCall, 不再用时长猜测。
   * mapper 侧 (TDLibMappers.ets:711-731) 已按 messageCall.discard_reason (td_api.tl:5203,
   * Missed/Declined/HungUp) 细分映射 (Missed→未接/Declined→拒接/HungUp→正常), 本处仅消费结果。
   */
  private isMissedCallMsg(): boolean {
    return this.msg.mediaType === MessageType.MissedCall;
  }

  private isVideoCallMsg(): boolean {
    return this.msg.mediaType === MessageType.VideoCall;
  }

  /** 直播位置剩余可更新秒数 (live_period + date - now; live_period=0x7FFFFFFF 永久 → 返回 -1)。
   *  渲染时快照, 卡片内 1s 递减; 已过期返回 0 (卡片立即降级静态) */
  private liveRemainingSec(): number {
    const p: number = this.msg.mediaLivePeriod ?? 0;
    if (p >= 0x7FFFFFFF) return -1;
    return Math.max(0, p + this.msg.date - Math.floor(Date.now() / 1000));
  }

  build() {
    if (this.msg.mediaType === MessageType.Photo) {
      // ===== 图片 → TGPhotoBubble (分级下载/进度/查看器) =====
      TGPhotoBubble({
        msg: this.msg,
        selectMode: this.selectMode
      })
    } else if (this.msg.mediaType === MessageType.Video) {
      // ===== 视频/GIF/videonote → TGVideoBubble (XComponent+AVPlayer) =====
      TGVideoBubble({
        msg: this.msg,
        selectMode: this.selectMode,
        // 09-3 接线: 视频消息转录按钮 (仅 videonote) 动作语义与行级 MenuActionType 'speech'
        // 一致, 经父组件 onMenuAction 直连行级动作 → HistoryActions 分类 (Premium 弹窗等)
        onMenuAction: (action: string): void => {
          this.onMenuAction(action);
        }
      })
    } else if (this.msg.poll !== undefined) {
      // ===== 投票 (交互逻辑在 MediaBubblePollSection, 自持勾选/提交状态并委托 TGPollController) =====
      MediaBubblePollSection({
        poll: this.msg.poll,
        isOutgoing: this.msg.isOutgoing,
        dialogId: this.msg.dialogId,
        messageId: this.msg.id,
        selectMode: this.selectMode
      })
    } else if (this.msg.mediaType === MessageType.Location) {
      // ===== 位置卡片 (结构化坐标/地点供卡片渲染; text 保留兜底)
      // selectMode: 多选模式下卡片点击让位给切换选中 (对齐其他分支子组件传 selectMode 惯例) =====
      TGLocationCard({
        text: this.msg.text,
        lat: this.msg.mediaLatitude,
        lng: this.msg.mediaLongitude,
        // R-9 回归修复: title/address 需 ?? '' 兜底 — messageLocation 只映射坐标不映射 venue
        // 字段, 显式传 undefined 会覆盖组件默认值 → displayText 对 undefined 调 .length 崩溃
        title: this.msg.mediaVenueTitle ?? '',
        address: this.msg.mediaVenueAddress ?? '',
        // B10 直播位置: 结构化 live 字段 (messageLiveLocation); 过期降级在卡片内自管理
        live: this.msg.isLiveLocation === true,
        liveRemaining: this.liveRemainingSec(),
        liveHeading: this.msg.mediaLiveHeading ?? 0,
        // R21-35b: 本人直播位置 → 卡片『停止共享』入口接线 (mine/chatId/messageId 缺省 0 隐藏)
        mine: this.msg.isOutgoing === true && this.msg.isLiveLocation === true,
        chatId: this.msg.dialogId,
        messageId: this.msg.id,
        selectMode: this.selectMode
      })
    } else if (this.msg.mediaType === MessageType.Contact) {
      // ===== 联系人卡片 (结构化 user_id/手机号/vCard 供卡片渲染; text 保留兜底; selectMode 守卫同位置卡片) =====
      TGContactCard({
        text: this.msg.text,
        userId: this.msg.mediaContactUserId ?? 0,
        phone: this.msg.mediaContactPhone ?? '',
        vcard: this.msg.mediaContactVcard ?? '',
        selectMode: this.selectMode
      })
    } else if (this.msg.mediaType === MessageType.Voice) {
      // ===== 语音 → TGVoiceBubble (波形/倍速/seek) =====
      TGVoiceBubble({
        msg: this.msg,
        selectMode: this.selectMode,
        // F10 接线: 语音专属菜单 (转发/保存/删除, PC_07) 动作语义与行级 MenuActionType 一致,
        // 经父组件 onMenuAction 直连行级菜单动作 (转发面板/收藏/删除对话框)
        onMenuAction: (action: string): void => {
          this.onMenuAction(action);
        }
      })
    } else if (this.msg.mediaType === MessageType.Audio) {
      // ===== 音频 → TGMusicBubble (简易进度条/文件名) =====
      TGMusicBubble({
        msg: this.msg,
        selectMode: this.selectMode,
        // F10 接线: 音乐右键菜单 (删除/转发/另存为, PC_08) — 删除/转发语义与行级 MenuActionType
        // 一致直连行级动作; 另存为 (保存到文件) 行级菜单无对应动作, 走父组件下载保存链路
        onForward: (): void => {
          this.onMenuAction('forward');
        },
        onDelete: (): void => {
          this.onMenuAction('delete');
        },
        onSaveAs: (): void => {
          this.onSaveAs();
        }
      })
    } else if (this.msg.mediaType === MessageType.Call
      || this.msg.mediaType === MessageType.VideoCall
      || this.msg.mediaType === MessageType.MissedCall
      || this.msg.mediaType === MessageType.DeclinedCall) {
      // ===== 通话记录 =====
      TGCallBubble({
        isMissed: this.isMissedCallMsg(),
        isDeclined: this.msg.mediaType === MessageType.DeclinedCall,
        isVideo: this.isVideoCallMsg(),
        duration: this.msg.mediaDuration,
        // M22: mapper 已按出站+discard_reason 派生 callStatusText (出站取消='已取消'), 优先展示;
        // R49 F90: 有模板时渲染时按当前语言重取词 (语言切换后通话状态不滞留旧语言, R48 B20-1)
        statusText: (this.msg.callStatusKey ?? '').length > 0
          ? resolveServiceText([{ key: this.msg.callStatusKey, literal: this.msg.callStatusText ?? '', args: this.msg.callStatusArgs ?? [] }], rs)
          : this.msg.callStatusText ?? '',
        // 点击气泡 → 回拨 (多选模式让位给切换选中, 与其余内容动作一致)
        onCallClick: (): void => {
          this.onCallClick(this.msg);
        },
        // 右键菜单「视频通话」→ 视频回拨 (R28 FIX-J3; 多选模式让位同 onCallClick)
        onCallVideo: (): void => {
          this.onCallVideoClick(this.msg);
        }
      })
    } else {
      // ===== 文件 → TGFileBubble (打开/保存) =====
      TGFileBubble({
        msg: this.msg,
        selectMode: this.selectMode,
        onOpenDocument: (): void => {
          this.onOpenDocument();
        }
      })
    }
  }
}

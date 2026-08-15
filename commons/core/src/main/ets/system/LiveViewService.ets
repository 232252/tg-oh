import { WantAgent, wantAgent } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { Logger } from './Logger';
import { liveViewManager } from '@kit.LiveViewKit';
import { rs } from '../service/ResText';
import { AppContext } from '../service/AppContext';

const L: Logger = Logger.module('LiveViewService');

/**
 * 实况窗服务 (system/ 适配层, Live View Kit liveViewManager)
 * 链路: 通话/语音聊天进行中 → publish(标题+时长+静音+clickAction) → 周期 update(时长递增) → 结束 close
 * 用途: R19 LIVE-1:1 通话 (CallController) 与 LIVE-群通话 (GroupCallController) 接入点;
 *       单实例单槽位 — 1:1 通话与群语音聊天互斥 (Telegram 业务层保证), 后发布者覆盖前者。
 *       R41 A11: publish 附带 clickAction (点击实况窗 → 拉起 MainWindow 通话覆盖层/群通话面板),
 *       构建失败省略该字段 (降级为无跳转, 不影响发布) — 见 buildCallClickAction/
 *       buildGroupCallClickAction; 载荷含通话类型 (callOpen/openGroupCall) 与 chatId/peerId。
 *
 * 示例出处: live-view-kit_-sample-code_-clientdemo_-arkts
 *   - TimerUtil.ets (正计时场景, 与本项目通话时长最贴近): startLiveView/updateLiveView/
 *     stopLiveView 三 API + isLiveViewEnabled 前置检查 + sequence 递增规范;
 *   - 适配差异: 示例每场景一个静态 controller; 本服务收敛为单例参数化发布/更新/关闭;
 *     文本直接传参 (示例用 $r 资源, core 模块不持资源, 文案由 UI 层注入)。
 *
 * AGC 前置 (真机生效, 未配置时静默降级):
 *   1. AppGallery Connect 开通「实况窗服务 (Live View Kit)」并配置签名应用;
 *   2. 系统「设置-通知和状态栏-实况窗」开关;
 *   未开通/不支持设备: isLiveViewEnabled() 返回 false 或抛错 → 本服务静默返回 false,
 *   不弹错、不阻塞通话主功能。
 *
 * 权限: 无需新增 requestPermissions — 官方示例 module.json5 仅声明 INTERNET。
 *
 * 降级路径: 能力/开关不可用 → publish/update/close 返回 false (调用方静默);
 *           进程被杀后旧实况窗存留 (keepTime 内) → publish 前 getAllLiveView 兜底复用。
 *
 * 陷阱 (详见 docs/pitfalls/kit-liveview.md):
 *   - 更新必须 sequence+1, 否则更新不生效 (示例 pause/continue 均先递增);
 *   - 结束前也应 sequence+1 (示例 stopLiveView 先递增再调用);
 *   - 点击跳转 clickAction 官方示例恒传 (WantAgent); R41 A11 已接 —
 *     1:1 → callOpen 分发链 (复用 Notifier 来电通知载荷), 群聊 → openGroupCall 新分支;
 *   - event 需符合官方场景模板 (设计公式), 通话正计时最贴近官方 TIMER 场景。
 */

/** 实况窗发布/更新参数 (调用方文案, 服务不持资源) */
export interface LiveViewParams {
  /** 主标题 (固定区, 如 "通话中" / "语音聊天") */
  title: string;
  /** 内容行 (固定区文本, 每行一条, 如 ["00:05", "麦克风已静音"]) */
  content: string[];
  /** 计时器毫秒值 (胶囊正计时; 调用方按秒递增传入 elapsedMs) */
  durationMs: number;
  /** 实况窗提醒静音 (LiveView.isMute — 语义为"提醒/响铃静音", 非麦克风;
   *  麦克风静音状态建议同时放入 content 文案, 由调用方自行映射) */
  isMute?: boolean;
  /** 卡片保留时长(秒), 到期自动消失; 默认 15 (官方示例 keepTime 值) */
  keepTime?: number;
  /** 点击跳转 WantAgent (可选; 官方示例恒传; R41 A11 起由服务内部按场景构建 —
   *  1:1 通话 buildCallClickAction / 群语音 buildGroupCallClickAction, 调用方无需传) */
  clickAction?: WantAgent;
}

export class LiveViewService {
  private static instance: LiveViewService;
  /** 实况窗 ID (开发者自定义, 与 event 共同标识本应用实况窗, 全应用唯一) */
  private static readonly LIVE_VIEW_ID: number = 10086;
  /**
   * 场景标识: 官方场景模板含 TIMER 正计时 (示例 TimerUtil isCountdown=false),
   * 通话时长展示最贴近; 无官方 CALL 模板, 故复用 TIMER。
   */
  private static readonly LIVE_VIEW_EVENT: string = 'TIMER';
  /** API 版本守卫: canIUse 系统能力 (Live View Kit 全部接口 @syscap, 本机 SDK
   *  @hms.core.liveview.liveViewManager.d.ts:14 权威值 — 原值
   *  'SystemCapability.LiveViewKit.LiveViewManager' 系推测, 会导致 canIUse 恒 false,
   *  实况窗整体静默失效; @since 4.1.0(11), 项目 compatibleSdk 6.0.2(22) 需此守卫) */
  private static readonly CAPABILITY: string = 'SystemCapability.LiveView.LiveViewService';

  /** 当前活跃实况窗 (undefined = 未发布) */
  private activeView: liveViewManager.LiveView | undefined;
  /** 序列号: 每次更新/结束必须先递增 (官方规范), 发布从 1 开始 */
  private sequence: number = 1;
  /** 发布代际: publish 入口快照, close 递增使在途 publish 作废 —
   *  (publish 的 isEnabled/findExisting/startLiveView await 链期间通话快速挂断时,
   *  发布完成后自撤销, 防实况窗悬挂到 keepTime 才消失) */
  private pubSeq: number = 0;

  static getInstance(): LiveViewService {
    if (!LiveViewService.instance) {
      LiveViewService.instance = new LiveViewService();
    }
    return LiveViewService.instance;
  }

  /** 当前是否持有活跃实况窗 (供调用方判断是否需要 close) */
  isActive(): boolean {
    return this.activeView !== undefined;
  }

  /**
   * API 版本/系统能力守卫: canIUse('SystemCapability.LiveView.LiveViewService')
   * (本机 SDK d.ts @syscap 权威值; API < 11 或不支持 Live View Kit 的设备返回 false)
   * → 调用方静默跳过实况窗。
   */
  isSupported(): boolean {
    try {
      // canIUse 为全局能力查询 API; 能力串对应官方文档 liveViewManager 的系统能力
      return canIUse(LiveViewService.CAPABILITY);
    } catch (e) {
      L.warn('LiveView: canIUse 异常, 按不支持处理: %{public}s', JSON.stringify(e));
      return false;
    }
  }

  /**
   * 实况窗开关检查 (系统设置开关 + AGC 是否开通, 官方示例发布前置检查):
   * 未开通/不支持设备返回 false 或抛错 → 本服务 catch 静默降级
   */
  async isEnabled(): Promise<boolean> {
    try {
      // 官方用法: liveViewManager.isLiveViewEnabled() — 示例 TimerUtil.isLiveViewEnabled
      return await liveViewManager.isLiveViewEnabled();
    } catch (e) {
      L.warn('LiveView: isLiveViewEnabled 异常, 按未开通降级: %{public}s', JSON.stringify(e));
      return false;
    }
  }

  /**
   * 发布实况窗 (幂等: 已发布则转 update 覆盖内容)。
   * @returns true=已发布/更新; false=能力/开关不可用或系统调用失败 (调用方静默)
   */
  async publish(params: LiveViewParams): Promise<boolean> {
    const seq: number = ++this.pubSeq;   // 入口快照: 此后任何 close 都会使本发布作废
    if (!this.isSupported()) {
      L.warn('LiveView: 设备不支持 (canIUse=false), 跳过实况窗');
      return false;
    }
    if (!await this.isEnabled()) {
      L.warn('LiveView: 未开通/开关关闭, 跳过实况窗');
      return false;
    }
    if (this.activeView) {
      // 幂等: 已发布 (1:1 通话 → 群聊等切换) → 更新而非重复创建
      return this.update(params);
    }
    // 进程重启兜底: 上次会话实况窗可能仍在保留期内 (keepTime 未到期, 系统自动展示),
    // 先查存活实例 → 存在则复用更新, 避免同 id 重复创建被系统拒绝
    const existing: liveViewManager.LiveView | undefined = await this.findExisting();
    if (existing) {
      this.activeView = existing;
      this.sequence = (existing.sequence ?? 1) + 1;
      return this.update(params);
    }
    this.sequence = 1;
    const view: liveViewManager.LiveView = this.buildView(params, this.sequence);
    try {
      // 创建实况窗 (官方示例: liveViewManager.startLiveView(view));
      // 陷阱: 参数错误 401 / 能力不支持 801 / 系统错误 13000001 等 → catch 静默
      await liveViewManager.startLiveView(view);
      // 发布时序守卫: await 期间 close 被调用 (通话快速挂断, 1:1→群聊互斥切换) →
      // 代际不匹配 = 本发布已被作废, 立即撤销防实况窗悬挂 (keepTime 到期前残留)
      if (seq !== this.pubSeq) {
        liveViewManager.stopLiveView(view).catch(() => {});
        L.info('LiveView: 发布期间已关闭, 撤销本次发布');
        return false;
      }
      this.activeView = view;
      L.info('LiveView: 发布成功 event=%{public}s seq=%{public}d',
        view.event, view.sequence === undefined ? 0 : view.sequence);
      return true;
    } catch (e) {
      const err: BusinessError = e as BusinessError;
      L.warn('LiveView: startLiveView 失败 code=%{public}d msg=%{public}s',
        err?.code, err?.message);
      return false;
    }
  }

  /**
   * 更新实况窗内容 (标题/时长/静音); 必须 sequence+1 (官方规范, 否则更新不生效)。
   * @returns true=更新成功; false=未发布或更新失败 (keepTime 到期消失 → 清空状态)
   */
  async update(params: LiveViewParams): Promise<boolean> {
    if (!this.isSupported()) return false;
    if (!this.activeView) return false;
    try {
      this.sequence += 1;
      this.applyParams(this.activeView, params, this.sequence);
      // 更新实况窗 (官方示例: liveViewManager.updateLiveView(defaultView))
      await liveViewManager.updateLiveView(this.activeView);
      return true;
    } catch (e) {
      const err: BusinessError = e as BusinessError;
      L.warn('LiveView: updateLiveView 失败 code=%{public}d msg=%{public}s',
        err?.code, err?.message);
      // 1003500011 = sequence 序号错误 (docs/pitfalls/kit-liveview.md §2): 系统侧重置/
      // 采纳的 sequence 已失效 → 每次更新恒失败且 findExisting 仍命中, 实况窗卡死在
      // 旧时长直至 keepTime 到期; 直接释放 activeView 走重发布 (下次 publish 重新 start)
      // (P3 18-perception.md:98)
      if (err?.code === 1003500011) {
        const stale: liveViewManager.LiveView | undefined = this.activeView;
        this.activeView = undefined;
        if (stale !== undefined) {
          liveViewManager.stopLiveView(stale).catch(() => {});
        }
        return false;
      }
      // 保底: 实况窗可能已到期自动消失 (keepTime 到) — 探测后清空状态, 防状态悬挂
      const alive: liveViewManager.LiveView | undefined = await this.findExisting();
      if (!alive) {
        this.activeView = undefined;
      }
      return false;
    }
  }

  /**
   * 关闭实况窗 (通话/语音聊天结束)。
   * 失败仅留痕 (P3 18-perception.md:96): stopLiveView 抛错仅记日志, 不保留 activeView
   * 供重试 — 实况窗会保留至 keepTime 到期自动消失, 调用方 (通话结束路径) 亦无重试语义。
   * @returns 恒 true (本无活跃窗或已尝试关闭)
   */
  async close(): Promise<boolean> {
    if (!this.isSupported()) return false;
    // 作废所有在途 publish (其 await 链恢复后凭序号快照自撤销, 见 publish)
    this.pubSeq++;
    let view: liveViewManager.LiveView | undefined = this.activeView;
    if (!view) {
      // 状态丢失兜底 (进程重启): 从系统查询并结束本应用实况窗
      view = await this.findExisting();
      if (!view) {
        return true; // 本来就不存在, 视为已关闭
      }
    }
    try {
      this.sequence += 1;
      // 结束前 sequence+1 (官方示例 stopLiveView 前递增); 结束后系统按保留时长淡出
      view.sequence = this.sequence;
      await liveViewManager.stopLiveView(view);
      L.info('LiveView: 已关闭');
    } catch (e) {
      const err: BusinessError = e as BusinessError;
      L.warn('LiveView: stopLiveView 失败 code=%{public}d msg=%{public}s',
        err?.code, err?.message);
    }
    this.activeView = undefined;
    return this.activeView === undefined;
  }

  /** 从系统查询本应用存活的实况窗 (进程重启/到期清理兜底) */
  private async findExisting(): Promise<liveViewManager.LiveView | undefined> {
    try {
      // 官方 API: liveViewManager.getActiveLiveView(id) 按 id 查存活实况窗 (d.ts 无 getAllLiveView)
      // 运行时语义: 参数 id = 实况窗 ID (LIVE_VIEW_ID, publish 时注册); 返回 Promise<LiveView>
      // (字段 id/event/sequence?/isMute?/timer?); 实况窗不存在抛 1003500009 → catch 降级 undefined,
      // 调用方复用失败后重新 publish (进程被杀/到期清理兜底)
      const v: liveViewManager.LiveView = await liveViewManager.getActiveLiveView(LiveViewService.LIVE_VIEW_ID);
      if (v.id === LiveViewService.LIVE_VIEW_ID && v.event === LiveViewService.LIVE_VIEW_EVENT) {
        return v;
      }
    } catch (e) {
      L.warn('LiveView: getActiveLiveView 异常: %{public}s', JSON.stringify(e));
    }
    return undefined;
  }

  // ==================== 1:1 通话场景 (CallController 接入) ====================

  /** 通话接通 (Talking) → 发布实况窗: 标题「通话中」, 胶囊 TIMER 正计时, 00:00 起步。
   *  调用点: CallController.ets:952 (callStateReady); 降级: 未开通/不支持 → false 静默
   *  R41 A11: 附带 clickAction — 点击实况窗 → WantDispatcher callOpen 分支 → MainWindow
   *  通话覆盖层 (复用来电通知跳转链, Notifier.ets:818-826 同载荷; peerId/isVideo 由调用方
   *  注入, 服务不依赖控制器 — 保持 system/ 无循环引用)
   *  @param peerId 通话对象 user id (跳转载荷 peerId; <=0 时省略 clickAction)
   *  @param isVideo 视频通话标记 (跳转载荷 isVideo) */
  async startCallLiveView(peerName: string, peerId: number, isVideo: boolean): Promise<boolean> {
    return this.publish({
      title: rs('lv_call_active', '通话中'),
      content: [peerName.length > 0 ? peerName : rs('voice_call', '语音通话'), LiveViewService.fmtDuration(0)],
      durationMs: 0,
      isMute: false,
      clickAction: await this.buildCallClickAction(peerId, peerName, isVideo),
    });
  }

  /** 通话进行中 → 更新实况窗 (时长计时 + 静音状态)。
   *  调用点: CallController.ets:709 (setMuted) / :988 (计时器每秒 tick);
   *  每秒一次低于官方限流 (1003500008 更新过于频繁), 静音经 isMute + 文案双表达 */
  async updateCallLiveView(durationSec: number, muted: boolean): Promise<boolean> {
    if (!this.isActive()) return false;
    return this.update({
      title: rs('lv_call_active', '通话中'),
      content: LiveViewService.callContent(durationSec, muted),
      durationMs: durationSec * 1000,
      // isMute 语义为「提醒/响铃静音」非麦克风 (d.ts @stagemodelonly 字段), 恒 false —
      // 麦克风静音仅经 content 文案「麦克风已静音」表达 (P3 18-perception.md:97)
      isMute: false,
    });
  }

  /** 通话结束 → 关闭实况窗 (幂等)。
   *  调用点: CallController.ets:683 (hangUp) / :963 (被远端结束 callStateDiscarded/Error) */
  async stopCallLiveView(): Promise<boolean> {
    return this.close();
  }

  // ==================== 群组通话场景 (GroupCallController 接入) ====================

  /** 加入群语音聊天确认 (Joined) → 发布实况窗: 标题「语音聊天」+ 会话名 + 成员数。
   *  调用点: GroupCallController.handleUpdateGroupCall (is_joined=true); 降级静默同上
   *  R41 A11: 附带 clickAction — 点击实况窗 → WantDispatcher openGroupCall 分支 →
   *  TGEvent.OpenGroupCall {chatId, start:false} → HistoryPanel 挂载群通话面板;
   *  chatId 由调用方注入 (服务不依赖控制器, 保持 system/ 无循环引用; ===0 时省略 clickAction)
   *  @param chatId 语音聊天所在会话 id (跳转载荷 chatId) */
  async startGroupCallLiveView(chatName: string, chatId: number): Promise<boolean> {
    return this.publish({
      title: rs('voice_chat', '语音聊天'),
      content: [chatName.length > 0 ? chatName : rs('voice_chat', '语音聊天'), rs('lv_member_one', '成员 1')],
      durationMs: 0,
      isMute: false,
      clickAction: await this.buildGroupCallClickAction(chatId),
    });
  }

  /** 群语音聊天进行中 → 更新实况窗 (成员数 + 时长 + 我的静音)。
   *  调用点: GroupCallController 计时器 tick / toggleMyMuted / 参与者变化 */
  async updateGroupCallLiveView(chatName: string, memberCount: number,
    durationSec: number, muted: boolean): Promise<boolean> {
    if (!this.isActive()) return false;
    const lines: string[] = [chatName.length > 0 ? chatName : rs('voice_chat', '语音聊天')];
    lines.push(rs('lv_member_count', '成员 %1$d', Math.max(1, memberCount)));
    if (muted) {
      lines.push(rs('lv_mic_muted', '麦克风已静音'));
    }
    return this.update({
      title: rs('voice_chat', '语音聊天'),
      content: lines,
      durationMs: durationSec * 1000,
      // 同上: isMute 非麦克风语义 (提醒/响铃静音), 恒 false, 静音经 content 文案表达
      isMute: false,
    });
  }

  /** 离开/结束群语音聊天 → 关闭实况窗 (幂等)。调用点: GroupCallController.finish() */
  async stopGroupCallLiveView(): Promise<boolean> {
    return this.close();
  }

  /** 时长格式化 mm:ss (实况窗内容行; 0 → '00:00') */
  private static fmtDuration(sec: number): string {
    const total: number = Math.max(0, Math.floor(sec));
    const m: number = Math.floor(total / 60);
    const s: number = total % 60;
    return (m < 10 ? '0' + m : '' + m) + ':' + (s < 10 ? '0' + s : '' + s);
  }

  /** 通话内容行: 时长 + (静音时) 静音提示 */
  private static callContent(durationSec: number, muted: boolean): string[] {
    const lines: string[] = [LiveViewService.fmtDuration(durationSec)];
    if (muted) {
      lines.push(rs('lv_mic_muted', '麦克风已静音'));
    }
    return lines;
  }

  // ==================== 实况窗点击跳转 clickAction (R41 A11) ====================

  /**
   * 1:1 通话: 构建点击跳转 agent — want 参数 {callOpen:true, peerId, peerName, isVideo},
   *  WantDispatcher.processWant 现有 callOpen 分支 → postSticky(CallOpen) → MainWindow
   *  callOpenCb → openCallOverlay 弹通话覆盖层 (与来电通知 wantAgent 同载荷/同链路,
   *  Notifier.ets:818-826 范式; requestCode 73000 段独立于通知 70000/71000/72000 段)。
   *  失败 → undefined (省略 clickAction, 发布不受影响 — 无 AGC 权益时系统本无实况窗,
   *  能力退化等价于历史行为: 点击无跳转)
   */
  private async buildCallClickAction(peerId: number, peerName: string, isVideo: boolean): Promise<WantAgent | undefined> {
    if (peerId <= 0) return undefined;
    try {
      const ctx = AppContext.get();
      return await wantAgent.getWantAgent({
        wants: [{
          bundleName: ctx.applicationInfo.name,
          abilityName: 'EntryAbility',
          parameters: { 'callOpen': true, 'peerId': peerId, 'peerName': peerName, 'isVideo': isVideo },
        }],
        actionType: wantAgent.OperationType.START_ABILITY,
        requestCode: 73000 + (peerId % 1000),
      });
    } catch (e) {
      // AppContext 未注入/系统 wantAgent 异常 → 省略点击跳转 (静默降级, 不阻塞发布)
      L.warn('LiveView: 通话 clickAction 构建失败, 省略点击跳转: %{public}s', JSON.stringify(e));
      return undefined;
    }
  }

  /**
   * 群语音聊天: 构建点击跳转 agent — want 参数 {openGroupCall:true, chatId},
   *  WantDispatcher openGroupCall 分支 → postSticky(TGEvent.OpenGroupCall, {chatId,
   *  start:false}) → HistoryPanel.groupCallOpenCb 挂载 GroupCallPanel (与 MainWindow.
   *  openHeaderVoiceChat 同载荷; 实况窗发布时必已 Joined → start=false 加入进行中通话)。
   *  requestCode 74000 段; 失败 → undefined (省略 clickAction, 发布不受影响)
   */
  private async buildGroupCallClickAction(chatId: number): Promise<WantAgent | undefined> {
    // Telegram 群/频道 chatId 恒为负, 仅 ===0 视为非法 (chatId<=0 会把全部群语音误判为无跳转)
    if (chatId === 0) return undefined;
    try {
      const ctx = AppContext.get();
      return await wantAgent.getWantAgent({
        wants: [{
          bundleName: ctx.applicationInfo.name,
          abilityName: 'EntryAbility',
          parameters: { 'openGroupCall': true, 'chatId': chatId },
        }],
        actionType: wantAgent.OperationType.START_ABILITY,
        requestCode: 74000 + Math.abs(chatId % 10000),
      });
    } catch (e) {
      L.warn('LiveView: 群通话 clickAction 构建失败, 省略点击跳转: %{public}s', JSON.stringify(e));
      return undefined;
    }
  }

  /** 构建 LiveView 对象 (示例 TimerUtil.buildDefaultView 的收敛版, 文本参数化) */
  private buildView(params: LiveViewParams, sequence: number): liveViewManager.LiveView {
    // 胶囊: TIMER 正计时 (示例 TimerUtil capsule: CAPSULE_TYPE_TIMER, isCountdown:false);
    // ArkTS: capsule 字段为 Text/Timer/Progress 三选一联合类型, 字面量须以具体接口类型先行构造
    const timerCapsule: liveViewManager.TimerCapsule = {
      type: liveViewManager.CapsuleType.CAPSULE_TYPE_TIMER,
      status: 1,
      time: params.durationMs,
      isCountdown: false,
      isPaused: false,
    };
    const view: liveViewManager.LiveView = {
      id: LiveViewService.LIVE_VIEW_ID,
      event: LiveViewService.LIVE_VIEW_EVENT,
      sequence: sequence,
      isMute: params.isMute ?? false,
      liveViewData: {
        primary: {
          title: params.title,
          // 固定区文本: 官方结构 content: [RichText] (示例 TimerUtil; RichText.text 为纯文本)
          content: params.content.map((text: string): liveViewManager.RichText => ({ text: text })),
          keepTime: params.keepTime ?? 15,
        },
        capsule: timerCapsule,
      },
    };
    // 点击跳转可选 (官方 d.ts clickAction 可选; 示例恒传 — R41 A11 起由服务内部
    // 按场景构建传入, 见 buildCallClickAction/buildGroupCallClickAction)
    if (params.clickAction) {
      view.liveViewData.primary.clickAction = params.clickAction;
    }
    return view;
  }

  /** 更新已有 LiveView 对象的展示字段 (update 路径) */
  private applyParams(view: liveViewManager.LiveView, params: LiveViewParams, sequence: number): void {
    view.sequence = sequence;
    view.isMute = params.isMute ?? false;
    view.liveViewData.primary.title = params.title;
    view.liveViewData.primary.content =
      params.content.map((text: string): liveViewManager.RichText => ({ text: text }));
    view.liveViewData.primary.keepTime = params.keepTime ?? 15;
    if (params.clickAction) {
      view.liveViewData.primary.clickAction = params.clickAction;
    }
    // 同上: capsule 联合类型, 以具体接口类型构造
    const timerCapsule: liveViewManager.TimerCapsule = {
      type: liveViewManager.CapsuleType.CAPSULE_TYPE_TIMER,
      status: 1,
      time: params.durationMs,
      isCountdown: false,
      isPaused: false,
    };
    view.liveViewData.capsule = timerCapsule;
  }
}

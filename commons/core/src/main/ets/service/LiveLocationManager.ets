import { LocationService, TGLocFix } from '../system/LocationService';
import { TDLibService } from '../network/TDLibService';
import { Logger } from '../system/Logger';

const L: Logger = Logger.module('LiveLocationManager');

/** 直播位置会话状态 (35b, 从 TDLibService 迁移 V168; 每 chatId 一席)。
 *  对照 td_api.tl:654 liveLocation{location,live_period,heading,proximity_alert_radius}:
 *  live_period∈[60,86400] (0x7FFFFFFF=永久), heading 1-360 (0=未知),
 *  proximity_alert_radius 0-100000 (0=关闭, 仅发送者可设, 私聊/频道/Saved Messages 不可用)。 */
export interface TDLiveLocationSession {
  /** 归属账号序号 (账号切换后该会话挂起, 不向新账号客户端上报) */
  accountIndex: number;
  /** 直播位置消息 id (startLiveLocation 成功回填; 停止/更新定位用) */
  messageId: number;
  /** 发起时 live_period (更新时原值回传: tl:12171 要求新 live_period 不得超原值+1 天) */
  livePeriod: number;
  /** 邻近提醒半径 (米, 0=关闭; 更新时原值回传) */
  proximityAlertRadius: number;
  /** 最近一次成功上报的坐标/方向 (lastSent; 失败重试基准) */
  lat: number;
  lng: number;
  heading: number;
  /** GPS 高频回调写入的待上报坐标/方向 (2s 节流: 仅脏会话在 tick 时 flush) */
  pendingLat: number;
  pendingLng: number;
  pendingHeading: number;
  /** 有待上报位置 (tick 时消费) */
  dirty: boolean;
  /** 有 editMessageLiveLocation 在途 (防并发乱序: 在途期间跳过 flush) */
  inFlight: boolean;
  /** 上次成功上报时刻 (ms; 节流诊断用) */
  lastFlushAt: number;
}

/**
 * 直播位置共享 GPS 喂给调度 (FIX-35b)
 *
 * 职责: 直播共享期间周期获取 GPS 单次定位 → TDLibService.updateLiveLocationPosition
 * (后者按 2s 节流 flush editMessageLiveLocation, 本层不重复节流)。
 * 生命周期与直播会话解耦: 面板关闭后共享继续 (本层持有定时器, 直到 stopFeed 或会话消失)。
 *
 * 设计取舍 (对齐调研 35-6 功耗项):
 * - 前台: 4s 单次定位轮询 (getCurrentLocation 单发, 功耗可控), 连续订阅留作后台模式
 * - 后台 (F23 销项, 原 R52 P2-1): 退后台由 EntryAbility.onBackground 接线 — 先 onAppBackground()
 *   切换 on('locationChange') 连续订阅喂给, 再由 bgModes() 把 'location' 并入长时任务
 *   (官方现行指南 location-permission-guidelines.md 步骤 3: 后台定位 = 前台定位权限 +
 *   LOCATION 类型长时任务, 无需 LOCATION_IN_BACKGROUND 受限权限/AGC 审核, 见
 *   LocationService 头注释); 回前台 onAppForeground() 退订连续订阅, 恢复 4s 轮询
 *   (setInterval 随回前台解冻, 无缝续更)
 * - 后台降级链: 连续订阅启动失败 (权限异常等) / 长时任务被系统取消或用户删除通知 →
 *   直播位置停更静止, 回前台自动恢复续更, 共享会话不受影响 (定位停止 ≠ 共享停止);
 *   熄屏后 GNSS 受系统调度可能暂停, 亮屏恢复
 * - 位移过滤: 距上次上报点 <1m 跳过 (安卓 FusedLocation 同款位移过滤, 减少无效上报与功耗)
 * - 定位失败/超时: 保留上次坐标静默跳过, 直播位置自动降级为静止, 不打断共享
 * - 账号切换/会话停止: updateLiveLocationPosition 返回 false → 自动停表
 *
 * 接线点 (均为 commons/core 内部, 鸿蒙 API 仅经 system/LocationService):
 *   SendLocationPanel 开始直播 → ensureFeeding(chatId)
 *   SendLocationPanel 停止共享  → stopFeeding() (TDLibService.stopLiveLocation 由面板调用)
 *   EntryAbility.onBackground   → onAppBackground() (须先于 applyBgModes: 长时任务一致性
 *     校验采样进行中的定位请求, 先订阅后申请任务, 见 onAppBackground 注释)
 *   EntryAbility.onForeground   → onAppForeground()
 *   EntryAbility.bgModes()      → isFeeding() 并入 'location' 长时任务模式
 *   EntryAbility.onDestroy      → stopFeeding() (防 Ability 同进程重建后连续订阅残留)
 *
 * V168 下沉 (TDLib 分层: 网络门面不应承担实时位置共享业务状态):
 *   原 TDLibService.liveSessions/liveFlushTimer 及 startLiveLocation/updateLiveLocationPosition/
 *   stopLiveLocation/hasLiveLocation/ensureLiveFlushTimer/maybeStopLiveFlushTimer/flushLiveLocations/
 *   normalizeLivePeriod 迁入本类; TDLibService 保留同名薄转发维持外部调用方 API 兼容。
 *   底层 TDLib 请求 (sendMessage/editMessageLiveLocation) 经 TDLibService.getInstance().send
 *   发出 (与 LiveLocationManager 既有的 TDLibService 依赖一致, 非新增循环)。
 */
export class LiveLocationManager {
  private static instance: LiveLocationManager;
  /** GPS 采样周期 (ms; 4s 采样 + TDLib 2s 节流, 见头部注释) */
  private readonly intervalMs: number = 4000;
  /** 定时器句柄 (-1=未启动) */
  private timer: number = -1;
  /** 当前喂给的会话 id (0=无) */
  private chatId: number = 0;
  /** 上次成功上报坐标 (位移过滤基准, 地球半径近似距离) */
  private lastLat: number = 0;
  private lastLng: number = 0;
  /** 后台连续订阅是否激活 (onAppBackground 置位; 激活期间跳过 4s 轮询, 防双路上报) */
  private continuous: boolean = false;
  /** 连续订阅回调 (字段持有, 转发 onFix; on/off 须同引用, 生命周期内唯一实例) */
  private locCb: (fix: TGLocFix | null) => void = (fix: TGLocFix | null): void => {
    if (fix !== null) this.onFix(fix);
  };

  /** 35b 迁移: 直播位置会话表 (key=chatId; 多会话共享, 2s 节流 flush) */
  private liveSessions: Map<number, TDLiveLocationSession> = new Map<number, TDLiveLocationSession>();
  /** 35b 迁移: 直播位置共享 flush 定时器 (全部会话共用一个 2s tick; -1=未启动) */
  private liveFlushTimer: number = -1;

  static getInstance(): LiveLocationManager {
    if (!LiveLocationManager.instance) {
      LiveLocationManager.instance = new LiveLocationManager();
    }
    return LiveLocationManager.instance;
  }

  /** 启动/续接 GPS 喂给 (幂等: 同一会话已喂给则不动)。
   *  调用前须已 startLiveLocation 成功登记会话 (hasLiveLocation), 否则忽略。 */
  ensureFeeding(chatId: number): void {
    if (chatId === 0) return;
    if (this.chatId === chatId && this.timer >= 0) return;
    this.stopFeeding();
    if (!this.hasLiveLocation(chatId)) {
      L.warn('LiveLocationManager: 会话 %{public}d 无直播会话登记, 不喂给', chatId);
      return;
    }
    this.chatId = chatId;
    // 立即补一帧 (发起坐标已由 startLiveLocation 写入, 首帧仅校正方向)
    this.tick();
    // 退后台时 setInterval 会被系统节流冻结 → EntryAbility.onBackground 已切换连续订阅
    // (onAppBackground), 轮询仅服务前台 (见头部「后台」条目); 回前台定时器自动解冻
    this.timer = setInterval((): void => { this.tick(); }, this.intervalMs) as number;
    L.info('LiveLocationManager: 开始喂给 chat=%{public}d', chatId);
  }

  /** 停止喂给 (停止共享/面板销毁时调用; 幂等) */
  stopFeeding(): void {
    if (this.timer >= 0) {
      clearInterval(this.timer);
      this.timer = -1;
    }
    // 后台连续订阅一并退订 (会话在后台失效/进程销毁场景, 防订阅残留双路上报)
    if (this.continuous) {
      this.continuous = false;
      LocationService.getInstance().stopContinuousFix();
    }
    this.chatId = 0;
    // 复位位移过滤基准 (0,0 令 distanceMeters 返回 Infinity=无基准): 防止换会话重新喂给时
    // 首帧以旧会话末点为基准、用户未移动则被 <1m 过滤跳过 (R52 复核 18-perception P3-7)
    this.lastLat = 0;
    this.lastLng = 0;
  }

  /** 是否正在喂给 */
  isFeeding(): boolean {
    return this.timer >= 0 && this.chatId !== 0;
  }

  /** 应用退后台 (EntryAbility.onBackground 调用, 必须先于长时任务申请 — 系统对长时任务
   *  做一致性校验, 先订阅保证有进行中的定位请求可采样, location 模式申请才稳定):
   *  直播共享中 → 切换 on('locationChange') 连续订阅喂给 (退后台后 setInterval 被冻结 +
   *  单次定位被禁, 见头部「后台」条目); 订阅失败 (权限异常等) → 复位 continuous,
   *  回退头部「后台降级链」: 停更静止, 回前台由 tick 自然恢复 */
  onAppBackground(): void {
    if (this.chatId === 0 || this.continuous) return;
    this.continuous = true;   // 先置位防重入; 启动失败在回调里复位
    LocationService.getInstance().startContinuousFix(this.intervalMs / 1000, this.locCb)
      .then((ok: boolean): void => {
        if (!ok && this.continuous) {
          this.continuous = false;
          L.warn('LiveLocationManager: 后台连续订阅启动失败, 直播位置退后台停更 (回前台自动恢复)');
        }
      })
      .catch((): void => {
        if (this.continuous) {
          this.continuous = false;
          L.warn('LiveLocationManager: 后台连续订阅异常, 直播位置退后台停更 (回前台自动恢复)');
        }
      });
  }

  /** 应用回前台 (EntryAbility.onForeground 调用): 退订连续订阅, 恢复 4s 单次轮询
   *  (setInterval 随回前台解冻; 长时任务由 EntryAbility.onForeground 停止, 本层只管订阅) */
  onAppForeground(): void {
    if (!this.continuous) return;
    this.continuous = false;
    LocationService.getInstance().stopContinuousFix();
  }

  /** 单帧: 单次定位 → 位移过滤 → 写入 pending (2s 节流由 flush 消费) */
  private async tick(): Promise<void> {
    if (this.chatId === 0 || this.continuous) return;   // 连续订阅激活期间跳过轮询 (防双路上报)
    const fix: TGLocFix | null = await LocationService.getInstance().getCurrentLocation(8000);
    if (!fix) return;   // 定位失败: 静默保留上次坐标, 下轮重试
    this.onFix(fix);
  }

  /** 单帧喂给 (tick 单次定位与后台连续订阅回调共用): 位移过滤 → pending */
  private onFix(fix: TGLocFix): void {
    if (this.chatId === 0) return;
    if (this.distanceMeters(this.lastLat, this.lastLng, fix.latitude, fix.longitude) < 1) {
      return;           // <1m 位移过滤 (35-6): 静止时不上报, 省电省流量
    }
    this.lastLat = fix.latitude;
    this.lastLng = fix.longitude;
    const ok: boolean = this.updateLiveLocationPosition(this.chatId, fix.latitude, fix.longitude, fix.direction);
    if (!ok) {
      // 会话已停止/账号切换 → 停表 (会话注销后不再有可上报目标)
      L.info('LiveLocationManager: 会话 %{public}d 失效, 停止喂给', this.chatId);
      this.stopFeeding();
    }
  }

  /** 球面近似距离 (米; Haversine, 位移过滤阈值判断用, 精度足够) */
  private distanceMeters(lat1: number, lng1: number, lat2: number, lng2: number): number {
    if (lat1 === 0 && lng1 === 0) return Infinity;   // 首帧无基准
    const R: number = 6371000;
    const toRad = (d: number): number => d * Math.PI / 180;
    const dLat: number = toRad(lat2 - lat1);
    const dLng: number = toRad(lng2 - lng1);
    const a: number = Math.sin(dLat / 2) * Math.sin(dLat / 2) +
      Math.cos(toRad(lat1)) * Math.cos(toRad(lat2)) * Math.sin(dLng / 2) * Math.sin(dLng / 2);
    return 2 * R * Math.asin(Math.sqrt(a));
  }

  // ==================== 直播位置会话管理 (35b; V168 从 TDLibService 迁移) ====================

  /** 发起直播位置共享 (inputMessageLiveLocation, td_api.tl:6049; liveLocation tl:654)。
   *  live_period 收口 [60,86400] (0x7FFFFFFF=永久, normalizeLivePeriod), 默认 1 小时。
   *  成功后登记会话 (messageId 回填) 并启动共享 flush 定时器 (2s 节流)。
   *  返回 sendMessage 原始结果 (调用方取 message id 供 UI 定位/停止)。 */
  async startLiveLocation(chatId: number, latitude: number, longitude: number,
    livePeriod: number = 3600, heading: number = 0, proximityAlertRadius: number = 0,
    replyToMessageId: number = 0): Promise<Record<string, Object>> {
    const period: number = this.normalizeLivePeriod(livePeriod);
    const lloc: Record<string, Object> = {
      '@type': 'liveLocation',
      'location': this.buildLocationPayload(latitude, longitude),
      'live_period': period,
      'heading': heading,
      'proximity_alert_radius': proximityAlertRadius,
    };
    const content: Record<string, Object> = { '@type': 'inputMessageLiveLocation', 'location': lloc };
    const params: Record<string, Object> = { 'chat_id': chatId, 'input_message_content': content };
    if (replyToMessageId > 0) {
      const reply: Record<string, Object> = { '@type': 'inputMessageReplyToMessage', 'message_id': replyToMessageId };
      params['reply_to'] = reply;
    }
    const res: Record<string, Object> = await TDLibService.getInstance().send('sendMessage', params);
    const msgId: number = res['id'] as number;
    if (typeof msgId === 'number' && msgId > 0) {
      this.liveSessions.set(chatId, {
        accountIndex: TDLibService.getInstance().getActiveIndex(),
        messageId: msgId,
        livePeriod: period,
        proximityAlertRadius: proximityAlertRadius,
        lat: latitude,
        lng: longitude,
        heading: heading,
        pendingLat: latitude,
        pendingLng: longitude,
        pendingHeading: heading,
        dirty: false,
        inFlight: false,
        lastFlushAt: Date.now(),
      });
      this.ensureLiveFlushTimer();
      L.info('直播位置已发起 chat=%{public}d msg=%{public}d period=%{public}d', chatId, msgId, period);
    }
    return res;
  }

  /** GPS 高频回调入口 (LocationKit 单次/连续定位都走此): 仅写 pending 并置脏,
   *  实际上报由共享 flush 定时器每 2s 批量执行 (节流, 对齐调查 35 业务状态机)。
   *  会话不存在 / 归属账号非活跃 → 忽略 (返回 false, 调用方据此停表)。 */
  updateLiveLocationPosition(chatId: number, latitude: number, longitude: number, heading: number = 0): boolean {
    const s = this.liveSessions.get(chatId);
    if (!s || s.accountIndex !== TDLibService.getInstance().getActiveIndex()) return false;
    s.pendingLat = latitude;
    s.pendingLng = longitude;
    s.pendingHeading = heading;
    s.dirty = true;
    return true;
  }

  /** 停止直播位置共享 (td_api.tl:12171-12173: "pass null to stop sharing the live location";
   *  本 fork 无 stopMessageLiveLocation 函数, 停止=editMessageLiveLocation 传空 location)。
   *  未发起过共享也可直停 (对历史本人直播消息, messageId 由调用方传入)。
   *  会话存在但归属账号已切换: 仅本地注销 (原账号客户端继续共享至自然过期, 不回发错误请求)。 */
  async stopLiveLocation(chatId: number, messageId: number = 0): Promise<Record<string, Object> | null> {
    const s = this.liveSessions.get(chatId);
    let mid: number = messageId;
    if (s) {
      if (s.accountIndex !== TDLibService.getInstance().getActiveIndex()) {
        this.liveSessions.delete(chatId);
        this.maybeStopLiveFlushTimer();
        return null;
      }
      mid = s.messageId;
    }
    this.liveSessions.delete(chatId);
    this.maybeStopLiveFlushTimer();
    if (mid <= 0) return null;
    L.info('停止直播位置 chat=%{public}d msg=%{public}d', chatId, mid);
    return await TDLibService.getInstance().send('editMessageLiveLocation', { 'chat_id': chatId, 'message_id': mid, 'location': null });
  }

  /** 是否有进行中的直播共享会话 (归属当前账号; UI 展示"停止共享"入口用) */
  hasLiveLocation(chatId: number): boolean {
    const s = this.liveSessions.get(chatId);
    return s !== undefined && s.accountIndex === TDLibService.getInstance().getActiveIndex();
  }

  /** 账号移除时清理该账号的直播会话 (从 TDLibService.removeAccount 迁移)。
   *  flushLiveLocations 对非活跃账号的会话本就跳过 (accountIndex 校验), 服务端共享随
   *  客户端 close 自然过期 (stopLiveLocation 同语义), 删除防会话表残留引用已删账号。 */
  removeAccountSessions(accountIndex: number): void {
    const deadChats: number[] = [];
    this.liveSessions.forEach((s: TDLiveLocationSession, chatId: number) => {
      if (s.accountIndex === accountIndex) deadChats.push(chatId);
    });
    for (const cid of deadChats) {
      this.liveSessions.delete(cid);
    }
    this.maybeStopLiveFlushTimer();
  }

  /** location 载荷构造 (startLiveLocation/flush 共用; horizontal_accuracy 0=未知)。
   *  注: TDLibService 保留同名私有方法供 sendVenue/setBusinessLocation 复用 (本类独立副本)。 */
  private buildLocationPayload(latitude: number, longitude: number): Record<string, Object> {
    return {
      '@type': 'location',
      'latitude': latitude,
      'longitude': longitude,
      'horizontal_accuracy': 0,
    };
  }

  /** live_period 收口: 0x7FFFFFFF 永久原样透传; 其余 clamp 到 [60,86400] (tl:6049 约束) */
  private normalizeLivePeriod(livePeriod: number): number {
    if (livePeriod === 0x7FFFFFFF) return livePeriod;
    if (livePeriod < 60) return 60;
    if (livePeriod > 86400) return 86400;
    return livePeriod;
  }

  /** 启动共享 flush 定时器 (首个会话登记时; 幂等) */
  private ensureLiveFlushTimer(): void {
    if (this.liveFlushTimer >= 0) return;
    this.liveFlushTimer = setInterval((): void => { this.flushLiveLocations(); }, 2000) as number;
  }

  /** 停止共享 flush 定时器 (最后会话注销时) */
  private maybeStopLiveFlushTimer(): void {
    if (this.liveSessions.size > 0) return;
    if (this.liveFlushTimer >= 0) {
      clearInterval(this.liveFlushTimer);
      this.liveFlushTimer = -1;
    }
  }

  /** 2s tick: 遍历脏会话 flush editMessageLiveLocation。
   *  节流=固定 2s tick + 在途互斥 (inFlight 期间跳过, 防乱序覆盖);
   *  失败置回 dirty, 下个 tick 自动重试。 */
  private flushLiveLocations(): void {
    const activeIndex: number = TDLibService.getInstance().getActiveIndex();
    this.liveSessions.forEach((s: TDLiveLocationSession, chatId: number) => {
      if (!s.dirty || s.inFlight) return;
      if (s.accountIndex !== activeIndex) return;
      const sentLat: number = s.pendingLat;
      const sentLng: number = s.pendingLng;
      const sentHeading: number = s.pendingHeading;
      s.inFlight = true;
      const lloc: Record<string, Object> = {
        '@type': 'liveLocation',
        'location': this.buildLocationPayload(sentLat, sentLng),
        'live_period': s.livePeriod,
        'heading': sentHeading,
        'proximity_alert_radius': s.proximityAlertRadius,
      };
      TDLibService.getInstance().send('editMessageLiveLocation', { 'chat_id': chatId, 'message_id': s.messageId, 'location': lloc }, 10000)
        .then(() => {
          const s2 = this.liveSessions.get(chatId);
          if (!s2) return;
          s2.lat = sentLat;
          s2.lng = sentLng;
          s2.heading = sentHeading;
          s2.lastFlushAt = Date.now();
          s2.inFlight = false;
          // 在途期间 GPS 又写新 pending → 保持 dirty, 下个 tick 继续上报
          if (s2.pendingLat === sentLat && s2.pendingLng === sentLng && s2.pendingHeading === sentHeading) {
            s2.dirty = false;
          }
        })
        .catch(() => {
          const s2 = this.liveSessions.get(chatId);
          if (!s2) return;
          s2.inFlight = false;
          s2.dirty = true;   // 失败: 下个 tick 重试
          L.warn('直播位置更新失败 chat=%{public}d (下个周期重试)', chatId);
        });
    });
  }
}

/**
 * 位置发送面板 (FIX-35a/35b)
 *
 * 三种模式 (tdesktop 发送位置对话框对齐):
 * - 位置: 静态位置 — GPS 定位 (LocationKit 单次定位) 或手输坐标 → sendLocation
 * - 场所: venue 发送 — 名称/地址手输 (场所搜索二期) → sendVenue (展示侧 messageVenue 气泡已有)
 * - 直播位置: inputMessageLiveLocation 发起 → 共享中视图 (停止=editMessageLiveLocation 空 location)
 *
 * 地图选点简化实现 (35-4/35-2): MapKit 不做 (AGC 商业服务成本), 选点=坐标输入 +
 * getMapThumbnailFile 服务端出图预览 (ChatFacade.getMapThumbnailFile → downloadFile → 本地渲染),
 * 点击「打开地图」走系统 geo: 意图 + 浏览器 Google Maps 降级 (复用 TGMediaInfoCard.openMap 链路)。
 *
 * 直播共享生命周期: 发起后本面板可关闭, 共享在后台继续 (LiveLocationManager 周期 GPS 喂给 +
 * ChatFacade 2s 节流 flush editMessageLiveLocation); 重新打开面板 (同会话) 显示共享中视图,
 * 可停止共享。多会话同时共享仅最近一次被 GPS 喂给 (LiveLocationManager 单槽, 见其头部注释)。
 *
 * 承载: bindSheet 窗口级 Sheet (契约 §2.1.A 弹层 → Sheet; 全库已验证惯例 —
 * TGPollComposer:952-966 / TGSendMenu:201-224 同款, 全屏窗口实测可用)。系统 Sheet 自带
 * 遮罩/关闭钮/拖拽条, 点遮罩/下滑/关闭钮/返回键均可关 (onDisappear → onClose 兜底卸载),
 * 交互关闭统一走 closePanel → onClose (父级置 showLocationPanel = false)。
 * 形态 (P2): 手机 detents 半屏/全屏; 平板/2in1 preferType CENTER 固定宽 400vp (契约
 * 360-420vp) + 定高 560 (内容 Scroll 内部滚动) — 同 TGComposePanel/TGMediaPanels 惯例。
 */
import { Dialogs, History, rs } from '@tgoh/core';
import { ChatFacade } from '@tgoh/core';
import { LocationService } from '@tgoh/core';
import { PermissionManager } from '@tgoh/core';
import { LiveLocationManager } from '@tgoh/core';
import { MediaStore, IntentRouter, RouteResult } from '@tgoh/core';
import { toFileUri } from '@tgoh/utils';
import { common } from '@kit.AbilityKit';
// P2: 平板/2in1 判定 (Sheet CENTER 形态, 同 TGComposePanel:46 / TGMediaPanels 惯例)
import { deviceInfo } from '@kit.BasicServicesKit';

@ComponentV2
export struct SendLocationPanel {

  @Param onClose: () => void = () => {};
  /** 慢速模式拦截 (父级注入; 返回 true 时内部已 toast 剩余等待时长, 面板直接返回) */
  @Param slowModeBlocked: () => boolean = () => false;
  /** 写权限受限拦截 (父级注入; 与旧手输链 ComposerAttach.sendLocationInput 同守卫, 防被禁言用户绕过) */
  @Param writeRestricted: boolean = false;

  /** Sheet 显隐 (挂载即弹出; $$ 双向绑定 — 遮罩/下滑/关闭钮系统关闭自动复位 false;
   *  关闭后经 onDisappear → onClose 通知父级卸载, @Local 随组件销毁, 二次打开全新状态) */
  @Local coverVisible: boolean = false;
  /** 发送模式: 'location' 静态位置 | 'venue' 场所 | 'live' 直播位置 */
  @Local mode: string = 'location';
  /** 纬度/经度输入 (受控; GPS 定位成功回填) */
  @Local lat: string = '';
  @Local lng: string = '';
  /** 最近一次 GPS 定位的水平精度 (米; 0=未知, 随坐标如实上报 — 35-7) */
  @Local gpsAccuracy: number = 0;
  /** GPS 定位请求在途 (按钮置"定位中…"防连点) */
  @Local locating: boolean = false;
  /** 场所模式: 名称/地址 (address 可空) */
  @Local venueTitle: string = '';
  @Local venueAddr: string = '';
  /** 直播时长 (秒; tdesktop 同款三档 15分钟/1小时/8小时, live_period∈[60,86400] 由 TDLib 层收口) */
  @Local livePeriod: number = 3600;
  /** 发送在途 (防连点) */
  @Local sending: boolean = false;
  /** 地图缩略图本地路径 (''=无; getMapThumbnailFile → downloadFile 服务端出图) */
  @Local thumbPath: string = '';
  /** 缩略图请求序号 (防乱序: 旧请求晚到不覆盖新坐标的图) */
  @Local thumbSeq: number = 0;
  /** 当前会话是否有进行中的直播共享 (共享中视图开关) */
  @Local liveActive: boolean = false;
  /** 缩略图刷新防抖定时器 (500ms) */
  private thumbTimer: number = -1;
  /** 面板所属会话 id (挂载时取) */
  private chatId: number = 0;

  aboutToAppear(): void {
    this.coverVisible = true;
    const dlg = Dialogs.getInstance().getSelected();
    this.chatId = dlg ? dlg.id : 0;
    // 本会话已有直播共享 → 直接进共享中视图, 并确保 GPS 喂给在跑 (面板关闭期间由单例续跑)
    this.liveActive = this.chatId !== 0 && ChatFacade.get().hasLiveLocation(this.chatId);
    if (this.liveActive) {
      LiveLocationManager.getInstance().ensureFeeding(this.chatId);
    }
  }

  aboutToDisappear(): void {
    if (this.thumbTimer >= 0) {
      clearTimeout(this.thumbTimer);
      this.thumbTimer = -1;
    }
    // 非直播状态离开 → 停 GPS 喂给 (直播状态离开由单例后台续跑, 关闭面板不中断共享)
    if (!this.liveActive) {
      LiveLocationManager.getInstance().stopFeeding();
    }
  }

  /** 交互关闭 (点遮罩/返回键/Esc/下滑/✕): 统一入口; 直播共享中关闭不停止共享 (后台续跑) */
  private closePanel(): void {
    if (!this.liveActive) {
      LiveLocationManager.getInstance().stopFeeding();
    }
    this.coverVisible = false;
    this.onClose();
  }

  /** 解析坐标输入, 非法返回 null (范围: 纬度 -90~90, 经度 -180~180) */
  private parseCoords(): number[] | null {
    const latNum = parseFloat(this.lat);
    const lngNum = parseFloat(this.lng);
    if (isNaN(latNum) || isNaN(lngNum) || latNum < -90 || latNum > 90 || lngNum < -180 || lngNum > 180) {
      return null;
    }
    return [latNum, lngNum];
  }

  /** GPS 定位 (LocationKit 单次定位, WGS-84): 成功回填坐标 + 精度, 并刷新地图预览 */
  private async onGpsLocate(): Promise<void> {
    if (this.locating) return;
    this.locating = true;
    try {
      const fix = await LocationService.getInstance().getCurrentLocation();
      if (!fix) {
        // R33 FIX-R6: 被拒引导 — 永久拒绝弹「去设置开启」确认框, 普通拒绝保持 toast
        PermissionManager.getInstance().showDeniedGuide('ohos.permission.LOCATION',
          rs('location_geo_failed', '定位失败, 请检查定位权限后重试'));
        return;
      }
      this.lat = fix.latitude.toFixed(6);
      this.lng = fix.longitude.toFixed(6);
      this.gpsAccuracy = fix.accuracy;
      this.scheduleThumbnail();
    } finally {
      this.locating = false;
    }
  }

  /** 坐标变化 → 500ms 防抖刷新缩略图 (连续输入不逐键发请求) */
  private onCoordChanged(): void {
    if (this.thumbTimer >= 0) clearTimeout(this.thumbTimer);
    this.thumbTimer = setTimeout(() => { this.refreshThumbnail(); }, 500) as number;
  }

  /** 地图缩略图: getMapThumbnailFile 服务端出图 → downloadFile 取本地路径 (失败静默, 预览非必需) */
  private async refreshThumbnail(): Promise<void> {
    const c = this.parseCoords();
    if (!c) {
      this.thumbPath = '';
      return;
    }
    const seq = ++this.thumbSeq;
    try {
      const svc = ChatFacade.get();
      const file = await svc.getMapThumbnailFile(c[0], c[1], 16, 320, 180, 2, this.chatId);
      const fileId: number = file['id'] as number;
      if (typeof fileId !== 'number' || fileId <= 0) return;
      // 文档 §4.1/§阶段G: UI 层经 MediaStore L2 抽象获取文件, 不直引 FileRegistry/localPath
      const path: string = await MediaStore.getInstance().download(fileId, 16);
      if (seq === this.thumbSeq && typeof path === 'string' && path.length > 0) {
        this.thumbPath = path;
      }
    } catch (e) {
      // 缩略图失败: 静默 (预览非必需, 不阻塞发送)
      if (seq === this.thumbSeq) this.thumbPath = '';
    }
  }

  /** 发送 (按当前模式分派; 成功收起面板; 失败 toast 保留草稿可重试) */
  private sendNow(): void {
    if (this.sending) return;
    const c = this.parseCoords();
    if (!c) {
      this.getUIContext().getPromptAction().showToast({ message: rs('location_invalid_coords', '请输入有效的经纬度 (纬度 -90~90, 经度 -180~180)') });
      return;
    }
    if (this.chatId === 0) {
      this.getUIContext().getPromptAction().showToast({ message: rs('location_pick_chat_first', '请先选择会话') });
      return;
    }
    // 发送守卫 (与旧手输链 ComposerAttach.sendLocationInput 同款, 防慢速模式/被禁言用户绕过)
    if (this.slowModeBlocked()) return;   // 慢速模式: 内部已 toast 剩余等待时长
    if (this.writeRestricted) {
      this.getUIContext().getPromptAction().showToast({ message: rs('no_send_permission', '您暂无发送权限') });
      return;
    }
    if (this.mode === 'venue' && this.venueTitle.trim().length === 0) {
      this.getUIContext().getPromptAction().showToast({ message: rs('location_venue_name_req', '请输入场所名称') });
      return;
    }
    this.sending = true;
    const svc = ChatFacade.get();
    if (this.mode === 'venue') {
      // 场所: 名称/地址手输 (场所搜索二期; venue.provider 缺省 'telegram')
      // B10 (W5): 回复态透传 — 快照 composeState (History 公开访问器, 本组件无镜像;
      // 同 W3/R11 ComposerAttach:99 范式), 仅回复态 (mode===1) 取 targetId 透传
      // sendVenue 第 9 参 replyToMessageId 并 cancelCompose 消费回复条 (防发送后回复条
      // 残留、下一条消息误挂旧 reply_to); 编辑态 (mode===2) 不得把被编辑消息 id 当 reply_to 误挂。
      const cs = History.getInstance().getComposeState();
      const replyToMsgId: number = cs.mode === 1 ? cs.targetId : 0;
      if (replyToMsgId > 0) {
        History.getInstance().cancelCompose();
      }
      svc.sendVenue(this.chatId, c[0], c[1], this.venueTitle.trim(), this.venueAddr.trim(),
        'telegram', '', '', replyToMsgId)
        .then(() => {
          this.getUIContext().getPromptAction().showToast({ message: rs('location_venue_sent', '已发送场所') });
          this.sending = false;
          this.closePanel();
        })
        .catch(() => {
          this.sending = false;
          this.getUIContext().getPromptAction().showToast({ message: rs('send_failed_retry', '发送失败, 请重试') });
        });
    } else if (this.mode === 'live') {
      // 直播位置: inputMessageLiveLocation 发起, 成功进共享中视图并启动 GPS 喂给
      // B10 (E''11 终查): 回复态透传 — 同 venue/location 分支范式 (W3/R11), startLiveLocation
      // 第 7 参 replyToMessageId (LiveLocationManager 已支持 reply_to 附载); 仅回复态
      // (mode===1) 取 targetId, 随即 cancelCompose 消费回复条 (防发送后回复条残留、下一条
      // 消息误挂旧 reply_to — 直播共享关闭面板后仍在后台续跑, 残留回复条会污染关面板后的
      // 下一条消息); 编辑态 (mode===2) 不得把被编辑消息 id 当 reply_to 误挂。heading/
      // proximityAlertRadius 保持 0 (面板无方向/接近半径输入, 同 ChatFacade 缺省值)。
      const cs = History.getInstance().getComposeState();
      const replyToMsgId: number = cs.mode === 1 ? cs.targetId : 0;
      if (replyToMsgId > 0) {
        History.getInstance().cancelCompose();
      }
      svc.startLiveLocation(this.chatId, c[0], c[1], this.livePeriod, 0, 0, replyToMsgId)
        .then(() => {
          this.sending = false;
          this.liveActive = true;
          LiveLocationManager.getInstance().ensureFeeding(this.chatId);
          this.getUIContext().getPromptAction().showToast({ message: rs('location_live_started', '已开始直播位置共享') });
        })
        .catch(() => {
          this.sending = false;
          this.getUIContext().getPromptAction().showToast({ message: rs('send_failed_retry', '发送失败, 请重试') });
        });
    } else {
      // 静态位置: GPS 精度如实上报 (35-7; 手输坐标 accuracy=0=未知)
      // B10 (W5): 回复态透传 — 同 venue 分支范式 (W3/R11), sendLocation 第 5 参
      // replyToMessageId; 仅回复态取 targetId, 发送后 cancelCompose 消费回复条
      const cs = History.getInstance().getComposeState();
      const replyToMsgId: number = cs.mode === 1 ? cs.targetId : 0;
      if (replyToMsgId > 0) {
        History.getInstance().cancelCompose();
      }
      svc.sendLocation(this.chatId, c[0], c[1], this.gpsAccuracy, replyToMsgId)
        .then(() => {
          this.getUIContext().getPromptAction().showToast({ message: rs('location_sent', '已发送位置') });
          this.sending = false;
          this.closePanel();
        })
        .catch(() => {
          this.sending = false;
          this.getUIContext().getPromptAction().showToast({ message: rs('send_failed_retry', '发送失败, 请重试') });
        });
    }
  }

  /** 停止直播位置共享 (editMessageLiveLocation 传空 location; 本 fork 无 stopMessageLiveLocation) */
  private stopLive(): void {
    if (this.chatId === 0) return;
    ChatFacade.get().stopLiveLocation(this.chatId)
      .then(() => {
        LiveLocationManager.getInstance().stopFeeding();
        this.liveActive = false;
        this.getUIContext().getPromptAction().showToast({ message: rs('location_stopped', '已停止共享') });
      })
      .catch(() => {
        this.getUIContext().getPromptAction().showToast({ message: rs('location_stop_failed', '停止失败, 请重试') });
      });
  }

  /** 打开地图: 系统 geo: 意图优先, 失败降级浏览器 Google Maps (同 TGMediaInfoCard.openMap 链路) */
  private openMapLink(): void {
    const c = this.parseCoords();
    if (!c) return;
    const latS: string = String(c[0]);
    const lngS: string = String(c[1]);
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const geoUrl: string = 'geo:' + latS + ',' + lngS;
      IntentRouter.getInstance().route(geoUrl, { context: ctx, from: 'bubble' })
        .then((r: RouteResult) => { if (!r.handled) this.openBrowserMap(latS, lngS); })
        .catch(() => { this.openBrowserMap(latS, lngS); });
    } catch (e) {
      this.openBrowserMap(latS, lngS);
    }
  }

  /** 浏览器打开 Google Maps (openLink 失败回退 startAbility, 同 TGMediaInfoCard.openBrowserMap 写法) */
  private openBrowserMap(latS: string, lngS: string): void {
    const url: string = 'https://maps.google.com/maps?q=' + latS + ',' + lngS + '&z=16';
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      IntentRouter.getInstance().route(url, { context: ctx, from: 'bubble' }).catch(() => {});
    } catch (e) {
      // 无浏览器: 静默
    }
  }

  /** 模式标签与时长标签 */
  private modeLabel(m: string): string {
    if (m === 'venue') return rs('location_venue', '场所');
    if (m === 'live') return rs('location_live', '直播位置');
    return rs('location', '位置');
  }

  /** 模式切换: 切换后刷新缩略图 (场所/直播共用坐标区) */
  private switchMode(m: string): void {
    if (this.mode === m) return;
    this.mode = m;
    this.scheduleThumbnail();
  }

  private scheduleThumbnail(): void {
    if (this.thumbTimer >= 0) clearTimeout(this.thumbTimer);
    this.thumbTimer = setTimeout(() => { this.refreshThumbnail(); }, 200) as number;
  }

  /** P2: 平板/2in1 判定 (Sheet 形态切换, 同 TGComposePanel:172 / TGMediaPanels:131 惯例) */
  private isTabletOr2in1(): boolean {
    const t: string = deviceInfo.deviceType;
    return t === 'tablet' || t === '2in1';
  }

  /** Sheet 形态 (契约 §2.1.A / P2): 手机 detents 半屏/全屏; 平板/2in1 preferType CENTER
   *  固定宽 400vp (契约 360-420vp) + 定高 560 (内容 Scroll 内部滚动, 定高同
   *  TGComposePanel/TGMediaPanels CENTER 思路) */
  private sheetOptions(): SheetOptions {
    if (this.isTabletOr2in1()) {
      return {
        preferType: SheetType.CENTER,
        width: 400,
        height: 560,
        showClose: true,
        dragBar: true,
        // 契约 §3 #10: Sheet 关闭必复位 — 系统收起 (遮罩/下滑/✕/返回键) 后 onDisappear
        // 通知父级卸载本组件, @Local 全部随组件销毁, 二次打开全新状态无残留
        onDisappear: () => { this.onClose(); }
      };
    }
    return {
      detents: [SheetSize.MEDIUM, SheetSize.LARGE],
      showClose: true,
      dragBar: true,
      onDisappear: () => { this.onClose(); }
    };
  }

  build() {
    // P1 遗留 #15 (契约 §2.1.A / §3 #3#4#6): 原 R57 组件内自绘 100%×100% 遮罩+卡片直接渲染
    // 在输入区流内 — 挂载于内容自适应容器, 百分比高度失效/塌陷 → 遮罩卡片不可见 (R57 同款
    // 风险) → 改 bindSheet 窗口级 Sheet (同 TGPollComposer:952-966 已验证惯例, 全屏窗口实测
    // 可用)。挂载点 = 0 高透明锚: Sheet 内容由系统弹层渲染, 与锚点尺寸/位置无关, 不再把
    // 100% 高 Stack 压进父容器布局 (0 高容器仅作锚, 不承载可见框)。
    // 关闭: 点遮罩/下滑/关闭钮 → 系统收 Sheet ($$ 复位 coverVisible) → onDisappear →
    // onClose 卸载; Esc 由父级 (Composer 按键链) 复位 showLocationPanel → 卸载连带收 Sheet。
    Stack()
      .width('100%')
      .height(0)
      .hitTestBehavior(HitTestMode.Transparent)
      .bindSheet($$this.coverVisible, this.locationSheet, this.sheetOptions())
  }

  /** Sheet 内容: 表单卡片 (宽 90% 上限 420vp, 内部滚动防小屏溢出)。
   *  同 TGPollComposer.pollSheet 约定 — 卡片样式保留, 遮罩/关闭钮/拖拽条由系统 Sheet 提供,
   *  原自绘全屏遮罩与卡片外点击关闭弃用 (Sheet 点遮罩/下滑即关, 表单内不再误触关闭)。 */
  @Builder
  private locationSheet() {
    Scroll() {
      Column() {
        Column() {
          // ============ 头部: 标题 + 关闭 ============
          Row() {
            Text(rs('msground_send_location', '发送位置'))
              .fontSize(16)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('app.color.pc_text'))
              .layoutWeight(1)
            Text('✕')
              .fontSize(16)
              .fontColor($r('app.color.pc_text_secondary'))
              .width(32)
              .textAlign(TextAlign.Center)
              .onClick(() => { this.closePanel(); })
              .accessibilityText(rs('close', '关闭'))
          }
          .width('100%')
          .margin({ bottom: 14 })

          if (this.liveActive) {
            // ============ 共享中视图 ============
            Column() {
              Text(rs('location_live_badge', '📍 直播位置共享中'))
                .fontSize(15)
                .fontColor($r('app.color.pc_text'))
                .margin({ top: 24, bottom: 8 })
              Text(rs('location_live_note', '关闭面板后将继续共享, 可随时回来停止'))
                .fontSize(12)
                .fontColor($r('app.color.pc_text_secondary'))
                .margin({ bottom: 20 })
              Text(rs('location_stop_share', '停止共享'))
                .fontSize(14)
                .fontColor($r('app.color.pc_selected_text'))
                .backgroundColor($r('app.color.pc_red'))
                .borderRadius(8)
                .padding({ left: 24, right: 24, top: 8, bottom: 8 })
                .onClick(() => { this.stopLive(); })
            }
            .width('100%')
            .padding({ top: 8, bottom: 24 })
          } else {
            // ============ 模式切换 ============
            Row() {
              ForEach(['location', 'venue', 'live'], (m: string) => {
                Text(this.modeLabel(m))
                  .fontSize(13)
                  .fontColor(this.mode === m ? $r('app.color.pc_selected_text') : $r('app.color.pc_text_secondary'))
                  .backgroundColor(this.mode === m ? $r('app.color.pc_accent') : $r('app.color.pc_input_bg'))
                  .borderRadius(6)
                  .padding({ left: 14, right: 14, top: 6, bottom: 6 })
                  .margin({ right: 8 })
                  .onClick(() => { this.switchMode(m); })
              }, (m: string) => m)
            }
            .width('100%')
            .margin({ bottom: 12 })

            // ============ 坐标输入 + GPS ============
            Row() {
              TextInput({ placeholder: rs('location_lat', '纬度'), text: this.lat })
                .layoutWeight(1)
                .height(38)
                .fontSize(14)
                .type(InputType.NUMBER_DECIMAL)
                .backgroundColor($r('app.color.pc_input_bg'))
                .borderRadius(8)
                .onChange(() => { this.onCoordChanged(); })
              TextInput({ placeholder: rs('location_lng', '经度'), text: this.lng })
                .layoutWeight(1)
                .height(38)
                .fontSize(14)
                .type(InputType.NUMBER_DECIMAL)
                .backgroundColor($r('app.color.pc_input_bg'))
                .borderRadius(8)
                .margin({ left: 8 })
                .onChange(() => { this.onCoordChanged(); })
              Text(this.locating ? rs('location_locating', '定位中…') : rs('location_locate_btn', '📡 定位'))
                .fontSize(13)
                .fontColor($r('app.color.pc_selected_text'))
                .backgroundColor($r('app.color.pc_accent'))
                .borderRadius(8)
                .height(38)
                .padding({ left: 12, right: 12 })
                .margin({ left: 8 })
                .onClick(() => { this.onGpsLocate(); })
            }
            .width('100%')
            .margin({ bottom: 12 })

            // ============ 地图预览 (服务端缩略图) ============
            if (this.thumbPath.length > 0) {
              Column() {
                Image(toFileUri(this.thumbPath))
                  .width('100%')
                  .height(180)
                  .objectFit(ImageFit.Cover)
                  .borderRadius(8)
                Text(rs('location_open_map', '打开地图'))
                  .fontSize(12)
                  .fontColor($r('app.color.pc_accent'))
                  .margin({ top: 6 })
                  .onClick(() => { this.openMapLink(); })
                  .accessibilityText(rs('location_open_map', '打开地图'))
              }
              .width('100%')
              .margin({ bottom: 12 })
            } else {
              Column() {
                Text(rs('location_map_hint', '输入坐标或点击定位后显示地图预览'))
                  .fontSize(12)
                  .fontColor($r('app.color.pc_text_secondary'))
                  .width('100%')
                  .height(100)
                  .textAlign(TextAlign.Center)
                  .backgroundColor($r('app.color.pc_input_bg'))
                  .borderRadius(8)
              }
              .width('100%')
              .margin({ bottom: 12 })
            }

            // ============ 场所模式: 名称/地址 ============
            if (this.mode === 'venue') {
              TextInput({ placeholder: rs('location_venue_name', '场所名称'), text: this.venueTitle })
                .width('100%')
                .height(38)
                .fontSize(14)
                .maxLength(100)
                .backgroundColor($r('app.color.pc_input_bg'))
                .borderRadius(8)
                .onChange((v: string) => { this.venueTitle = v; })
              TextInput({ placeholder: rs('location_address_opt', '地址 (可空)'), text: this.venueAddr })
                .width('100%')
                .height(38)
                .fontSize(14)
                .maxLength(200)
                .backgroundColor($r('app.color.pc_input_bg'))
                .borderRadius(8)
                .margin({ top: 8 })
                .onChange((v: string) => { this.venueAddr = v; })
            }

            // ============ 直播模式: 时长选择 ============
            if (this.mode === 'live') {
              Row() {
                ForEach([900, 3600, 28800], (sec: number) => {
                  Text(this.periodLabel(sec))
                    .fontSize(13)
                    .fontColor(this.livePeriod === sec ? $r('app.color.pc_selected_text') : $r('app.color.pc_text_secondary'))
                    .backgroundColor(this.livePeriod === sec ? $r('app.color.pc_accent') : $r('app.color.pc_input_bg'))
                    .borderRadius(6)
                    .padding({ left: 12, right: 12, top: 6, bottom: 6 })
                    .margin({ right: 8 })
                    .onClick(() => { this.livePeriod = sec; })
                }, (sec: number) => String(sec))
              }
              .width('100%')
              .margin({ top: 10 })
            }

            // ============ 发送按钮 ============
            Text(this.mode === 'venue' ? rs('location_send_venue', '发送场所') : (this.mode === 'live' ? rs('location_start_live', '开始直播位置') : rs('msground_send_location', '发送位置')))
              .fontSize(14)
              .fontColor($r('app.color.pc_selected_text'))
              .backgroundColor($r('app.color.pc_accent'))
              .borderRadius(8)
              .width('100%')
              .height(40)
              .textAlign(TextAlign.Center)
              .margin({ top: 16 })
              .opacity(this.sending ? 0.6 : 1)
              .onClick(() => { this.sendNow(); })
          }
        }
        .width('90%')
        .constraintSize({ maxWidth: 420 })
        .backgroundColor($r('app.color.pc_header'))
        .borderRadius(12)
        .padding(16)
        .shadow({ radius: 16, color: $r('app.color.pc_shadow') })
        .margin({ top: 16 })
      }
      .width('100%')
      .alignItems(HorizontalAlign.Center)
      .padding({ top: 24, bottom: 24 })
    }
    .width('100%')
    .constraintSize({ maxHeight: '95%' })
    .scrollBar(BarState.Off)
  }

  /** 直播时长档位文案 (900=15分钟 / 3600=1小时 / 28800=8小时; 缺失档位兜底 1 小时) */
  private periodLabel(sec: number): string {
    if (sec === 900) return rs('location_live_15m', '15 分钟');
    if (sec === 28800) return rs('location_live_8h', '8 小时');
    return rs('duration_1h', '1 小时');
  }
}

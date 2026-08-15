import { TDLibService } from '@tgoh/core';
import { PCPageShell } from '@tgoh/uicomponents';
import { formatSize } from '../../util/FormatUtil';


 /**
 * PC 风网络使用统计页 (FIX-46-8, tdesktop settings 网络使用 DataUsage 语义简化版)
 * 数据源: TDLib getNetworkStatistics(only_current=false) → networkStatistics { since_date, entries }
 *  (td_api.tl:15609 / td_api.h:51285; 请求经 TDLibService.getNetworkStatistics 封装
 *  (Y02a 收敛, 原直发 send 收口本层), 面板私有 loadNetworkStatistics 消费)
 * 载荷核对 (td_api.h): networkStatisticsEntryFile{file_type, network_type, sent_bytes, received_bytes}
 *  (21816) / networkStatisticsEntryCall{network_type, sent_bytes, received_bytes, duration} (21836);
 *  file_type.@type=fileTypeUnknown 为消息/非文件流量, 其余为媒体文件 (tdesktop DataUsage 三段映射);
 *  network_type 有 networkTypeNone/Mobile/MobileRoaming/WiFi/Other 五变体, 简化视图跨网络类型聚合
 *  (tdesktop 的 All/Mobile/Wi-Fi/Roaming 分页 Tab 不在本轮范围)。
 * 简化表格: 三分类卡 (消息和其他数据/文件/通话) + 总计卡, 每卡 发送/接收 字节两行,
 *  通话卡追加 连接时长 (entries.duration 秒和, tdesktop CallsTotalTime 语义)。
 * 渲染骨架: 头栏 → PCPageShell, 卡片 → pc_header 圆角块 (与 DataStoragePanel 同款)。
 * i18n: 本模块自持 rs() 文案 (datausage_* 键已落库 settings 模块 base/en_US (R25 资源落库轮),
 *  缺失时回退中文字面量 — 与 DataStoragePanel.rs 同契约)。
 */


@ComponentV2
export struct DataUsagePanel {
  /** i18n: 按资源名取文案 (entry 资源库 base 中文/en_US 英文; 缺失回退中文字面量,
   *  动态占位经 %1$d/%1$s 由资源系统替换, 与 SettingsPanel.rs 同款) */
  private rs(key: string, fallback: string, ...args: Array<string | number>): string {
    try {
      const host = this.getUIContext().getHostContext();
      if (host) {
        return host.resourceManager.getStringByNameSync(key, ...args);
      }
    } catch (e) {
      // 资源缺失回退中文字面量
    }
    return fallback;
  }
  @Param onClose: () => void = () => {};

  @Local loading: boolean = true;
  @Local loaded: boolean = false;

  /** 统计起始日 (networkStatistics.since_date, unix 秒; 0 视为未知) */
  @Local sinceDate: string = '';

  @Local messagesSent: number = 0;
  @Local messagesReceived: number = 0;
  @Local filesSent: number = 0;
  @Local filesReceived: number = 0;
  @Local callsSent: number = 0;
  @Local callsReceived: number = 0;
  /** 通话连接时长秒和 (networkStatisticsEntryCall.duration) */
  @Local callsDuration: number = 0;
  @Local totalSent: number = 0;
  @Local totalReceived: number = 0;

  aboutToAppear(): void {
    this.loadNetworkStatistics();
  }

  /**
   * getNetworkStatistics 封装: only_current=false 取全量累计 (自 since_date 起), 与
   * tdesktop Data Usage 全量视图一致; 未登录/TDLib 未就绪时 send 抛错 → unavailable 态。
   * 聚合规则 (tdesktop DataUsage.cpp 同构): entries 按 @type 分流 —
   *  networkStatisticsEntryFile: file_type.@type === 'fileTypeUnknown' → 消息和其他数据,
   *   其余文件类型 → 文件; networkStatisticsEntryCall: 通话 (字节 + duration 秒和)。
   */
  private async loadNetworkStatistics(): Promise<void> {
    this.loading = true;
    this.loaded = false;
    try {
      // Y02a 收敛: getNetworkStatistics 封装 (only_current=false 取全量累计)
      const res = await TDLibService.getInstance().getNetworkStatistics(false);
      const since = Number(res['since_date'] ?? 0);
      this.sinceDate = since > 0 ? this.formatDate(since) : '';
      const entries = (res['entries'] ?? []) as Record<string, Object>[];
      let mSent = 0;
      let mRecv = 0;
      let fSent = 0;
      let fRecv = 0;
      let cSent = 0;
      let cRecv = 0;
      let cDur = 0;
      for (const e of entries) {
        const t = String(e['@type'] ?? '');
        const sent = Number(e['sent_bytes'] ?? 0);
        const recv = Number(e['received_bytes'] ?? 0);
        if (t === 'networkStatisticsEntryFile') {
          const ft = e['file_type'] as Record<string, Object>;
          const ftType = String(ft?.['@type'] ?? 'fileTypeUnknown');
          if (ftType === 'fileTypeUnknown') {
            mSent += sent;
            mRecv += recv;
          } else {
            fSent += sent;
            fRecv += recv;
          }
        } else if (t === 'networkStatisticsEntryCall') {
          cSent += sent;
          cRecv += recv;
          cDur += Number(e['duration'] ?? 0);
        }
      }
      this.messagesSent = mSent;
      this.messagesReceived = mRecv;
      this.filesSent = fSent;
      this.filesReceived = fRecv;
      this.callsSent = cSent;
      this.callsReceived = cRecv;
      this.callsDuration = cDur;
      this.totalSent = mSent + fSent + cSent;
      this.totalReceived = mRecv + fRecv + cRecv;
      this.loaded = true;
    } catch (e) {
      // 未登录/会话未就绪 → 保持 unavailable 态 (发送/接收置空)
      this.loaded = false;
    } finally {
      this.loading = false;
    }
  }

  /**
   * 连接时长格式化 (duration 秒和): <1h → m:ss, ≥1h → h:mm:ss (tdesktop 分秒制同构)。 */
  private formatDuration(sec: number): string {
    const s = Math.floor(sec);
    const h = Math.floor(s / 3600);
    const m = Math.floor((s % 3600) / 60);
    const r = s % 60;
    const mm = m < 10 ? '0' + m : '' + m;
    const ss = r < 10 ? '0' + r : '' + r;
    if (h > 0) {
      const hh = h < 10 ? '0' + h : '' + h;
      return hh + ':' + mm + ':' + ss;
    }
    return mm + ':' + ss;
  }

  /**
   * since_date (unix 秒) → YYYY-MM-DD 本地日期 (统计起始日展示)。 */
  private formatDate(ts: number): string {
    const d = new Date(ts * 1000);
    const mm = d.getMonth() + 1 < 10 ? '0' + (d.getMonth() + 1) : '' + (d.getMonth() + 1);
    const dd = d.getDate() < 10 ? '0' + d.getDate() : '' + d.getDate();
    return d.getFullYear() + '-' + mm + '-' + dd;
  }

  /**
   * 分类卡: 标题 + 发送/接收两行, durationText 非空时追加连接时长行
   * (通话卡专用; 简化表格共四卡复用)。 */
  @Builder
  UsageCard(title: string, sent: number, received: number, durationText: string) {
    Column() {
      Row() {
        Text(title)
          .fontSize(14)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.pc_text'))
        if (durationText.length > 0) {
          Text(durationText)
            .fontSize(12)
            .fontColor($r('app.color.pc_text_hint'))
            .margin({ left: 8 })
        }
      }
      .width('100%')
      .padding({ left: 20, right: 20, top: 12, bottom: 12 })

      Divider().color($r('app.color.pc_divider'))

      Row() {
        Text(this.rs('datausage_sent', '发送'))
          .fontSize(13)
          .fontColor($r('app.color.pc_text_secondary'))
          .layoutWeight(1)
        Text(formatSize(sent))
          .fontSize(13)
          .fontColor($r('app.color.pc_text'))
      }
      .width('100%')
      .padding({ left: 20, right: 20, top: 12, bottom: 4 })

      Row() {
        Text(this.rs('datausage_received', '接收'))
          .fontSize(13)
          .fontColor($r('app.color.pc_text_secondary'))
          .layoutWeight(1)
        Text(formatSize(received))
          .fontSize(13)
          .fontColor($r('app.color.pc_text'))
      }
      .width('100%')
      .padding({ left: 20, right: 20, top: 4, bottom: 12 })
    }
    .width('100%')
    .backgroundColor($r('app.color.pc_header'))
    .borderRadius(10)
    .margin({ top: 8 })
  }

  build() {
    PCPageShell({
      mode: 'back',
      title: this.rs('datausage_title', '网络使用'),
      onBack: () => { this.onClose(); },
      contentTopPadding: 8
    }) {
      if (this.loading) {
        // 加载态 (getNetworkStatistics 往返中)
        Row() {
          Text(this.rs('datausage_loading', '统计加载中…'))
            .fontSize(13)
            .fontColor($r('app.color.pc_text_hint'))
            .padding({ left: 20, right: 20, top: 16, bottom: 16 })
        }
        .width('100%')
      } else if (!this.loaded) {
        // 不可用态 (未登录/会话未就绪, send 抛错 → 不展示空表)
        Column() {
          Text(this.rs('datausage_unavailable', '网络统计不可用'))
            .fontSize(14)
            .fontColor($r('app.color.pc_text'))
          Text(this.rs('datausage_unavailable_desc', '未登录或会话未就绪时无法获取网络统计，登录后重试。'))
            .fontSize(12)
            .fontColor($r('app.color.pc_text_hint'))
            .margin({ top: 4 })
        }
        .width('100%')
        .padding({ left: 20, right: 20, top: 16, bottom: 16 })
        .backgroundColor($r('app.color.pc_header'))
        .borderRadius(10)
        .alignItems(HorizontalAlign.Start)
      } else {
        // 起始日说明 (since_date; 简化表格替代 tdesktop 分页 Tab 的上下文锚点)
        Text(this.sinceDate.length > 0 ? this.rs('datausage_since_fmt', '网络使用自 ' + this.sinceDate + ' 起累计', this.sinceDate) : '')
          .fontSize(12)
          .fontColor($r('app.color.pc_text_secondary'))
          .width('100%')
          .padding({ left: 20, bottom: 4 })

        // 消息和其他数据 (fileTypeUnknown 流量; tdesktop Messages and other data 语义)
        this.UsageCard(this.rs('datausage_messages', '消息和其他数据'), this.messagesSent, this.messagesReceived, '')
        // 文件 (媒体文件类型流量汇总)
        this.UsageCard(this.rs('datausage_files', '文件'), this.filesSent, this.filesReceived, '')
        // 通话 (networkStatisticsEntryCall; 连接时长 = duration 秒和)
        this.UsageCard(this.rs('datausage_calls', '通话'), this.callsSent, this.callsReceived,
          this.rs('datausage_duration_fmt', '连接时长 ' + this.formatDuration(this.callsDuration), this.formatDuration(this.callsDuration)))
        // 总计 (三分类合计)
        this.UsageCard(this.rs('datausage_total', '总计'), this.totalSent, this.totalReceived, '')

        // 简化视图说明: 跨网络类型 (移动/漫游/Wi-Fi/其他) 聚合, tdesktop 分页 Tab 不在本轮范围
        Text(this.rs('datausage_note', '发送/接收按全部网络类型（移动、漫游、Wi-Fi、其他）合计。'))
          .fontSize(11)
          .fontColor($r('app.color.pc_text_hint'))
          .width('100%')
          .padding({ left: 20, right: 20, top: 8, bottom: 8 })
      }
    }
  }
}

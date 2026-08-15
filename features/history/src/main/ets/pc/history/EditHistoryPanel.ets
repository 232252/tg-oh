/**
 * 编辑历史面板 (R54 F07)
 *
 * TDLib 引擎不存在 getMessageEditHistory (td_api.h/td_api.tl 全仓 0 命中, 服务端编辑历史
 * API 已废弃; tdesktop/安卓官方客户端均无"编辑历史查看", 仅"已编辑"标记) — 引擎级降级:
 * 本面板展示 EditHistoryStore 的"本进程观察到的编辑时间线" (updateMessageEdited 驱动,
 * 旧文本 → 新文本 事件对), 无事件时显示空态说明 (无法补全打开会话前的历史版本)。
 *
 * 入口: 消息气泡「已编辑」标记点击 (TGBubbleStatusRow onEditHistoryClick → MessageBubble
 * → MessageRow → HistoryPanel → bindSheet 窗口级 Sheet 承载本面板 (panelSheetBuilder,
 * 与 ReactionListPanel 同模式; 原 PCOverlay 承载已随契约 §3 #7 面板 Sheet 化废弃))。
 * 样式对齐 ReactionListPanel: 52vp 顶栏 (标题 + ✕) + Divider + 内容区, 90% 宽 / 480 高。
 *
 * 媒体展示 (R55 fix-22): fix-21 已扩展快照结构 (EditHistoryEvent.media?: EditHistoryMedia —
 * mediaType/mediaUrl 远程引用/mediaLocalPath 本地路径), 本面板时间线行在快照含媒体时
 * 展示媒体缩略 (照片 → 缩略图: 本地路径优先, 远程直链兜底; 其余类型/路径不可用 → [类型]
 * 标签降级); 空态/占位文案延续既有 rs 模式。媒体字段编译期已落地, 直接类型化访问。
 *
 * 首开竞态 (R55 fix-54): EditHistoryStore 惰性启动加载 (preferences 异步读, 毫秒级) 完成前
 * get() 同步读可能返回空 — app 刚启动极短窗口内打开面板会读到空态; aboutToAppear 后延迟
 * 300ms 二次读取自愈 (命中即刷新), get() 接口不变。
 */
import { rs, History, TGMessage, EditHistoryStore, EditHistoryEvent } from '@tgoh/core';
import { MessageType, mediaTypeLabel } from '@tgoh/core';
import { formatClock, formatHistoryDate, toFileUri } from '@tgoh/utils';
// fileIo (accessSync 路径可用性预检, 缩略图渲染前一次; 见 mediaPathUsable 批注)
import { fileIo as fs } from '@kit.CoreFileKit';

/** 时间线行 (事件逆序 + latest 标记, 供 ForEach 渲染; ArkTS 不支持匿名对象数组) */
interface TimelineRow {
  /** 编辑时间 (unix 秒) */
  date: number;
  oldText: string;
  newText: string;
  /** 是否第 1 条 (最新编辑) — 高亮强调 */
  latest: boolean;
  /** 快照媒体类型 (Text=0 无媒体) — fix-21 EditHistoryMedia.mediaType */
  mediaType: MessageType;
  /** 快照媒体本地路径 (MediaStore 已下载缓存/封面; 空=本地未缓存) — fix-21 mediaLocalPath */
  mediaLocalPath: string;
  /** 快照媒体引用 (远程直链或本地路径; 本地路径缺失时缩略兜底) — fix-21 mediaUrl */
  mediaUrl: string;
}

@ComponentV2
export struct EditHistoryPanel {
  @Param chatId: number = 0;
  @Param messageId: number = 0;
  @Param onClose: () => void = () => {};

  /** 本地快照条目 (aboutToAppear 读取; 无条目 = 本进程未观察到编辑) */
  @Local entryEvents: EditHistoryEvent[] = [];
  /** 观察到的编辑次数 (快照计数; 顶栏「已编辑 N 次」展示) */
  @Local editCount: number = 0;
  /** 当前消息文本 (History 数据源查找; 面板打开时的最新内容) */
  @Local curText: string = '';
  /** 媒体图源可用性预检缓存 (面板打开阶段计算: aboutToAppear 首次 + fix-54 延迟二次重算,
   *  幂等覆盖同值; 键=本地路径/引用; 避免 build 期同步 IO)。
   *  @Local: 该字段在 build 期被读取 (thumbSrc/rowThumbUsable → MediaSnapshotView), 属契约
   *  §3#1/§6.1#5 渲染字段必须可追踪; 写路径全部在 aboutToAppear/延迟刷新阶段与 entryEvents
   *  同批完成 (幂等覆盖同值), 不引入额外刷新 */
  @Local usableMediaUrls: Map<string, boolean> = new Map<string, boolean>();
  /** fix-54: 延迟二次读取定时器句柄 (-1=无待执行; aboutToDisappear 统一清理, 同 SearchOverlay 模式) */
  private refreshTimer: number = -1;

  aboutToAppear(): void {
    // 首次读取: get() 同步读内存快照 (持久化侧惰性异步加载, 竞态窗口见 fix-54 注释)
    this.loadEntrySnapshot();
    // 当前内容: 本地消息列表查找 (编辑补拉已由 History 完成, 面板打开即最新; 内存同步,
    // 无竞态 — 延迟二次读取无需覆盖此路径)
    const msgs: TGMessage[] = History.getInstance().getMessages();
    for (const m of msgs) {
      if (m.id === this.messageId && m.dialogId === this.chatId) {
        this.curText = m.text;
        break;
      }
    }
    // fix-54: 首开竞态自愈 — EditHistoryStore 惰性启动加载 (preferences 异步读) 完成前
    // get() 可能返回空, app 刚启动极短窗口内打开面板会读到空态; 延迟 300ms 二次读取覆盖
    this.scheduleLazyRefresh();
  }

  /** fix-54 延迟二次读取 (300ms): 仅当首次读取未命中快照时重读并刷新 — 已命中则跳过
   *  (快照已完整展示时避免无谓的整表重渲染)。覆盖场景: app 启动后极短窗口内打开面板,
   *  getInstance() 惰性启动的持久化加载 (毫秒级) 尚未完成, 首次 get() 返回 undefined;
   *  300ms 后加载已结束, 二次读取命中, 面板从空态自动切到完整时间线。关闭重开同款自愈。 */
  private scheduleLazyRefresh(): void {
    this.refreshTimer = setTimeout(() => {
      this.refreshTimer = -1;
      if (this.editCount <= 0) {
        this.loadEntrySnapshot();
      }
    }, 300) as number;
  }

  aboutToDisappear(): void {
    // fix-54: 面板销毁时清理延迟读取定时器, 防回调写已卸载组件 @State (句柄化, 同 SearchOverlay 模式)
    if (this.refreshTimer >= 0) {
      clearTimeout(this.refreshTimer);
      this.refreshTimer = -1;
    }
  }

  /** 读取本地快照 (aboutToAppear 首次 + fix-54 延迟二次复用): EditHistoryStore.get() 同步读
   *  内存快照 (持久化已在 store 侧异步完成), 命中 → 计数/事件 (逆序);
   *  并重算媒体图源可用性预检 (幂等, 防延迟补充的快照缩略图无图源) */
  private loadEntrySnapshot(): void {
    const entry = EditHistoryStore.getInstance().get(this.chatId, this.messageId);
    if (entry !== undefined) {
      this.editCount = entry.editCount;
      // 逆序 (最新在前), 与 tdesktop 时间线习惯一致
      this.entryEvents = entry.events.slice().reverse();
    }
    // fix-22: 媒体图源可用性预检 (照片缩略图渲染前; 本地路径 accessSync 校验,
    // http/data 直链直放行 — Image 自载, 同 TGPhotoBubble mediaUrl 直链范式)
    const candidates: string[] = [];
    for (const ev of this.entryEvents) {
      if (ev.media === undefined) continue;
      const lp = ev.media.mediaLocalPath ?? '';
      if (lp.length > 0 && candidates.indexOf(lp) < 0) {
        candidates.push(lp);
      }
      const ru = ev.media.mediaUrl ?? '';
      if (ru.length > 0 && candidates.indexOf(ru) < 0) {
        candidates.push(ru);
      }
    }
    for (const c of candidates) {
      this.usableMediaUrls.set(c, this.mediaPathUsable(c));
    }
  }

  /** 时间线行 (entryEvents 逆序 + latest 标记; ForEach 键 = 时间 + 两侧内容 + 媒体字段,
   *  见 build() 内 keyGenerator 注释) */
  private timelineRows(): TimelineRow[] {
    const rows: TimelineRow[] = [];
    for (let i = 0; i < this.entryEvents.length; i++) {
      const ev = this.entryEvents[i];
      const media = ev.media;
      // 快照媒体字段直接类型化访问 (fix-21 契约已落地: mediaType/mediaUrl/mediaLocalPath)
      const mt: MessageType = media !== undefined ? (media.mediaType ?? MessageType.Text) : MessageType.Text;
      const lp: string = media !== undefined ? (media.mediaLocalPath ?? '') : '';
      const ru: string = media !== undefined ? (media.mediaUrl ?? '') : '';
      rows.push({
        date: ev.date, oldText: ev.oldText, newText: ev.newText, latest: i === 0,
        mediaType: mt, mediaLocalPath: lp, mediaUrl: ru
      });
    }
    return rows;
  }

  /** 媒体路径可用性预检 (面板打开阶段: aboutToAppear 首次 + fix-54 延迟二次, 幂等; http/data
   *  直链直放行, 本地路径 accessSync 校验 — 沙箱清理/应用升级后已下载文件可能被移除, 失效则降级 [类型] 标签) */
  private mediaPathUsable(p: string): boolean {
    if (p.length === 0) return false;
    if (p.startsWith('http://') || p.startsWith('https://') || p.startsWith('data:')) return true;
    try {
      // fileIo.accessSync 官方语义: 仅校验路径可访问性 (存在且可读), 无返回值 —
      // 不可访问时抛 BusinessError 而非返回 false, 故必须 try/catch
      // (同 TGPhotoBubble.ets:292 isLocalPathValid 范式, 轻量判定优于 statSync 取元数据)
      return fs.accessSync(p);
    } catch (e) {
      return false;
    }
  }

  /** 行是否含媒体快照 (类型/本地路径/引用任一可得) */
  private rowHasMedia(row: TimelineRow): boolean {
    return row.mediaType !== MessageType.Text
      || row.mediaLocalPath.length > 0
      || row.mediaUrl.length > 0;
  }

  /** 缩略图源选择: 本地路径 (预检可用) 优先, 引用兜底 (http/data 直链或本地路径均经预检) */
  private thumbSrc(row: TimelineRow): string {
    if (this.usableMediaUrls.get(row.mediaLocalPath) === true) {
      return row.mediaLocalPath;
    }
    if (this.usableMediaUrls.get(row.mediaUrl) === true) {
      return row.mediaUrl;
    }
    return '';
  }

  /** 照片缩略可渲染: 类型=Photo 且有可用图源 (视频/文档等本地路径为媒体文件本体, Image 无法
   *  解码, 降级 [类型] 标签 — 能力受限登记见 status-fix-22 报告 §降级说明) */
  private rowThumbUsable(row: TimelineRow): boolean {
    return row.mediaType === MessageType.Photo && this.thumbSrc(row).length > 0;
  }

  /** 媒体降级标签: [类型] 占位 (mediaTypeLabel 与消息流 [xx] 占位同款文案; fix-21 快照
   *  未携带文件名, 文件名展示列为下一轮扩展点, 见 status-fix-22 报告 §扩展点) */
  private rowMediaLabel(row: TimelineRow): string {
    return '[' + mediaTypeLabel(row.mediaType) + ']';
  }

  /** 快照媒体展示块: 照片缩略图 (72vp, 2x 解码预算) 或 [类型] 降级标签 */
  @Builder
  MediaSnapshotView(row: TimelineRow) {
    if (this.rowThumbUsable(row)) {
      Image(toFileUri(this.thumbSrc(row)))
        .width(72)
        .height(72)
        .objectFit(ImageFit.Cover)
        // 按显示尺寸降采样解码 (72vp × 2x DPI → 144px 预算), 避免整张原图进内存
        .sourceSize({ width: 144, height: 144 })
        .borderRadius(6)
        .margin({ top: 4 })
        .accessibilityText(rs('edit_history_media_thumb', '媒体缩略图'))
    } else {
      Text(this.rowMediaLabel(row))
        .fontSize(12)
        .fontColor($r('app.color.pc_text_secondary'))
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .margin({ top: 4 })
    }
  }

  /** 单条时间线行 (时间 + 编辑前/后内容) */
  @Builder
  TimelineRowView(row: TimelineRow) {
    Column() {
      Row() {
        Text(row.latest ? rs('edit_history_last_edit', '最近编辑') : rs('edit_history_edit_time', '编辑时间'))
          .fontSize(12)
          .fontWeight(FontWeight.Medium)
          .fontColor(row.latest ? $r('app.color.pc_accent') : $r('app.color.pc_text_secondary'))
        Text(formatHistoryDate(row.date) + ' ' + formatClock(row.date))
          .fontSize(12)
          .fontColor($r('app.color.pc_text_hint'))
          .margin({ left: 8 })
      }
      .width('100%')
      // 媒体快照 (fix-22): 照片 → 缩略图; 其余类型/路径不可用 → [类型] 标签降级
      if (this.rowHasMedia(row)) {
        this.MediaSnapshotView(row)
      }
      // 内容快照对: 两侧均有文本时显示变化 (旧 → 新), 缺侧时仅显示可得侧;
      // 媒体已展示时不再重复"未观察到内容变化"提示 (内容变化=媒体或文本任一侧)
      if (row.oldText.length > 0 && row.newText.length > 0) {
        Column() {
          Text(rs('edit_history_from', '编辑前') + ' ' + row.oldText)
            .fontSize(13)
            .fontColor($r('app.color.pc_text_secondary'))
            .width('100%')
            .maxLines(3)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          Text('↓')
            .fontSize(11)
            .fontColor($r('app.color.pc_text_hint'))
            .margin({ top: 2, bottom: 2 })
          Text(rs('edit_history_to', '编辑后') + ' ' + row.newText)
            .fontSize(13)
            .fontColor($r('app.color.pc_text'))
            .width('100%')
            .maxLines(3)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        .width('100%')
        .alignItems(HorizontalAlign.Start)
        .margin({ top: 4 })
      } else if (!this.rowHasMedia(row)) {
        Text(rs('edit_history_no_snapshot', '本设备未观察到内容变化 (消息编辑发生在其他设备)'))
          .fontSize(12)
          .fontColor($r('app.color.pc_text_hint'))
          .width('100%')
          .margin({ top: 4 })
      }
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
    .padding({ top: 10, bottom: 10, left: 16, right: 16 })
    .borderRadius(8)
    .backgroundColor($r('app.color.pc_bubble_in'))
    .margin({ bottom: 8 })
  }

  build() {
    Column() {
      // 顶栏 (对齐 ReactionListPanel: 52vp, 标题 + 右侧计数 + ✕)
      Row() {
        Text(rs('edit_history_title', '编辑历史'))
          .fontSize(16)
          .fontWeight(FontWeight.Medium)
          .layoutWeight(1)
        if (this.editCount > 0) {
          Text(rs('edit_history_times', '已编辑') + ' ' + this.editCount + rs('edit_history_times_suffix', ' 次'))
            .fontSize(13)
            .fontColor($r('app.color.pc_text_secondary'))
            .margin({ right: 8 })
        }
        Text('✕')
          .fontSize(18)
          .fontColor($r('app.color.pc_text_secondary'))
          .onClick(() => { this.onClose(); })
          .accessibilityText(rs('close', '关闭'))
      }
      .width('100%')
      .height(52)
      .padding({ left: 16, right: 16 })

      Divider().color($r('app.color.pc_divider'))

      Scroll() {
        Column() {
          // 当前内容卡片
          Column() {
            Text(rs('edit_history_current', '当前内容'))
              .fontSize(12)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('app.color.pc_text_secondary'))
            Text(this.curText.length > 0 ? this.curText : rs('edit_history_no_text', '[无文本内容]'))
              .fontSize(14)
              .fontColor($r('app.color.pc_text'))
              .width('100%')
              .maxLines(5)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .margin({ top: 4 })
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)
          .padding(12)
          .borderRadius(8)
          .backgroundColor($r('app.color.pc_bubble_in'))
          .margin({ bottom: 12 })

          // 时间线 / 空态
          if (this.entryEvents.length > 0) {
            ForEach(this.timelineRows(), (row: TimelineRow) => {
              this.TimelineRowView(row)
            }, (row: TimelineRow) => {
              // 键 = 时间 + 各字段长度前缀 + 内容 + latest + mediaType: 长度前缀编码保证拼接唯一 —
              // 文本可含分隔符, 裸拼接会在字段边界撞键 (如 old='a_b'/new='c' 与 old='a'/new='b_c'
              // 生成同一串); latest (i===0 高亮) 必须入键, 否则同秒两条同内容编辑会撞键; mediaType
              // (数值枚举) 必须入键 — rowHasMedia/rowThumbUsable/rowMediaLabel 均读它, 两条仅
              // mediaType 不同的事件 (如 Photo 缩略图 vs Video [类型] 标签) 会撞键 → ForEach 更新
              // 错位。数据源单消息硬上限 20 条 (EditHistoryStore.MAX_EVENTS_PER_MSG),
              // 属契约 §2.1.D 允许的固定短列表, 用 ForEach
              return String(row.date) + '|' + String(row.oldText.length) + '|' + row.oldText
                + '|' + String(row.newText.length) + '|' + row.newText
                + '|' + String(row.mediaUrl.length) + '|' + row.mediaUrl
                + '|' + String(row.mediaLocalPath.length) + '|' + row.mediaLocalPath
                + '|' + (row.latest ? 1 : 0)
                + '|' + String(row.mediaType);
            })
          } else {
            Column() {
              Text(rs('edit_history_empty', '暂无编辑历史记录'))
                .fontSize(14)
                .fontColor($r('app.color.pc_text_secondary'))
              // 引擎不可达说明 (文档化降级): 服务端编辑历史 API 已废弃, 官方客户端同样仅有"已编辑"标记
              Text(rs('edit_history_note', '服务端编辑历史 API 已废弃，仅能记录本设备观察到编辑后的内容变化'))
                .fontSize(12)
                .fontColor($r('app.color.pc_text_hint'))
                .textAlign(TextAlign.Center)
                .margin({ top: 6 })
            }
            .width('100%')
            .alignItems(HorizontalAlign.Center)
            .padding({ top: 32, bottom: 32 })
          }
        }
        .width('100%')
        .alignItems(HorizontalAlign.Start)
        .padding(16)
      }
      .width('100%')
      .layoutWeight(1)
      .scrollBar(BarState.Auto)
    }
    .width('90%')
    // 宽屏防撑: 同 ReactionListPanel/ReactionPickerPanel 先例 (90% 宽 + 360vp 上限, 居中弹层不随窗口拉伸)
    .constraintSize({ maxWidth: 360 })
    .height(480)
    .backgroundColor($r('app.color.pc_bg'))
    .borderRadius(12)
  }
}

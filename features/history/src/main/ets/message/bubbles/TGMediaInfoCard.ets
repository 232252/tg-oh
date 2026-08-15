// R64-2a: 自 ui/panels/TGMediaInfoCard.ets 迁入 (纯移动)
/**
 * 媒体信息卡片 (联系人/位置 同族卡片合并, 去重骨架)。
 *
 * - TGContactCard: 联系人消息卡片 (👤 姓名 + 联系方式文本)
 * - TGLocationCard: 位置消息卡片 (📍 坐标文本)
 * 两卡共用 TGMediaInfoCardBody 骨架, 仅 kind 区分图标/图标色/标题/前缀剥离;
 * 均从 MediaBubble 位置/联系人分支抽出。
 *
 * F14a 交互增强 (结构化 props 由 F02a mapper 填充, F14b 调用点传入):
 * - TGLocationCard 增 lat/lng/title/address: 点击主体 → 系统地图 geo: 打开,
 *   失败降级浏览器 Google Maps; 『复制坐标』(pasteboard);
 * - TGContactCard 增 userId/phone/vcard: vCard 3.0 行解析, 拨号 (tel:)/复制手机号/
 *   『打开会话』(createPrivateChat 直调)/『添加联系人』(复用 AddContactPanel);
 * - 新 props 全空时回退纯文本展示 — 旧调用 TGLocationCard({text})/TGContactCard({text}) 不崩。
 * - 35b: TGLocationCard 增 mine/chatId/messageId — 本人直播位置消息 (isOutgoing && isLiveLocation)
 *   显示『停止共享』(ChatFacade.stopLiveLocation; 停止=editMessageLiveLocation 空 location,
 *   td_api.tl:12171); 接线点=MediaBubbleContent TGLocationCard 调用处透传 msg.isOutgoing/chatId/messageId。
 * - F49: TGLocationCard 自加载地图缩略图 (getMapThumbnailFile → downloadFile, 复用 SendLocationPanel
 *   预览范式) — 气泡侧补上发送预览已具备的服务端出图, 失败静默回退文本卡片; 加载放在卡片内
 *   (MediaBubbleContent 保持纯展示壳约定), 无新 props, 调用点零改动。
 */
import { common } from '@kit.AbilityKit';
import { pasteboard } from '@kit.BasicServicesKit';
import { ChatFacade, rs } from '@tgoh/core';
import { MediaStore, IntentRouter, RouteResult, UiStore } from '@tgoh/core';
import { AddContactPanel } from '@tgoh/uicomponents';
import { SYM_PERSON, SYM_PIN } from '@tgoh/uicomponents';
import { AvatarLoader } from '@tgoh/core';
import { avatarColor, avatarColorByName } from '@tgoh/uicomponents';
import { toFileUri } from '@tgoh/utils';

/** vCard 3.0 联系人字段 (messageContact.vcard; 展示/拨号只用到 name/phone, 其余解析留作扩展) */
interface VCardInfo {
  name: string;     // FN 优先, 回退 N 的 Given+Family
  phone: string;    // 首个 TEL 值 (去 TYPE= 参数与 tel: 前缀)
  email: string;
  address: string;
  url: string;
  note: string;
  birthday: string;
  org: string;
}

/**
 * vCard 3.0 行解析器 (纯函数, 模块级, 无组件状态依赖)。
 * 覆盖 BEGIN/VERSION/N/FN/TEL/EMAIL/ADR/URL/NOTE/BDAY/ORG;
 * 空格/制表符开头的物理行是上一逻辑行的折行续行, 拼接时去前导空白;
 * 缺 BEGIN:VCARD (格式非法) 返回 undefined, 调用方回退纯文本展示。
 */
function parseVCard(vcard: string): VCardInfo | undefined {
  if (vcard.length === 0) return undefined;
  const rawLines: string[] = vcard.split(/\r?\n/);
  const lines: string[] = [];
  for (const raw of rawLines) {
    if (raw.length > 0 && (raw.charAt(0) === ' ' || raw.charAt(0) === '\t')) {
      if (lines.length > 0) lines[lines.length - 1] += raw.substring(1);
    } else {
      lines.push(raw);
    }
  }
  let info: VCardInfo = { name: '', phone: '', email: '', address: '', url: '', note: '', birthday: '', org: '' };
  let started: boolean = false;
  for (const line of lines) {
    const colonIdx: number = line.indexOf(':');
    if (colonIdx <= 0) continue;
    const keyRaw: string = line.substring(0, colonIdx);
    // 去参数段 (TEL;TYPE=CELL → TEL); 属性名大小写不敏感
    const semIdx: number = keyRaw.indexOf(';');
    const key: string = (semIdx >= 0 ? keyRaw.substring(0, semIdx) : keyRaw).toUpperCase();
    const value: string = line.substring(colonIdx + 1);
    if (key === 'BEGIN') {
      started = value.toUpperCase() === 'VCARD';
      if (started) {
        info = { name: '', phone: '', email: '', address: '', url: '', note: '', birthday: '', org: '' };
      }
      continue;
    }
    if (key === 'END') break; // END:VCARD 到达即完成, 后续行忽略
    if (!started) continue;
    if (key === 'FN' && info.name.length === 0) {
      info.name = value;
    } else if (key === 'N' && info.name.length === 0) {
      // N:Last;First;Middle;Prefix;Suffix → "First Last" (FN 缺失时的回退组合)
      const parts: string[] = value.split(';');
      const first: string = parts.length > 1 ? parts[1] : '';
      const last: string = parts.length > 0 ? parts[0] : '';
      info.name = (first + ' ' + last).trim();
    } else if (key === 'TEL' && info.phone.length === 0) {
      info.phone = value.replace(/^tel:/i, '');
    } else if (key === 'EMAIL' && info.email.length === 0) {
      info.email = value;
    } else if (key === 'ADR' && info.address.length === 0) {
      info.address = value;
    } else if (key === 'URL' && info.url.length === 0) {
      info.url = value;
    } else if (key === 'NOTE' && info.note.length === 0) {
      info.note = value;
    } else if (key === 'BDAY' && info.birthday.length === 0) {
      info.birthday = value;
    } else if (key === 'ORG' && info.org.length === 0) {
      info.org = value;
    }
  }
  if (!started) return undefined; // 无 BEGIN:VCARD → 非 vCard, 判为解析失败
  return info;
}

@ComponentV2
struct TGMediaInfoCardBody {

  @Param kind: string = 'contact';
  @Param text: string = '';

  /** 联系人头像本地路径 (TGAvatar 加载; 空=首字母色块兜底; 仅 kind=contact 且 avatarName 非空时渲染) */
  @Param avatarUri: string = '';
  /** 联系人头像底色种子 (userId; 0=按 name 哈希, TGAvatar 内建确定性色块) */
  @Param avatarSeed: number = 0;
  /** 联系人头像首字母来源 (姓名; 空=不显示头像, 走 SymbolGlyph 兜底 — 位置卡不传) */
  @Param avatarName: string = '';

  /** 前缀剥离 (防御性): 旧版 mapper (TDLibMappers) 曾把 '👤 '/'📍 ' 拼进 text, 新版 Media.ets 已去掉
   *  (emoji 由本组件 SymbolGlyph 承担), 此处兼容历史路径/旧缓存文本, 避免双图标 */
  private prefix(): string {
    return this.kind === 'contact' ? '👤 ' : '📍 ';
  }

  private title(): string {
    return this.kind === 'contact' ? rs('contacts_title', '联系人') : rs('location', '位置');
  }

  private displayText(): string {
    const prefix = this.prefix();
    return this.text.startsWith(prefix) ? this.text.substring(prefix.length) : this.text;
  }

  /** 头像首字母 (codePointAt 防 emoji 名截半, 与 PCAvatar 同款写法) */
  private contactFirstChar(): string {
    const t = this.avatarName.trim();
    if (t.length === 0) return '?';
    return String.fromCodePoint(t.codePointAt(0) ?? 0x3F);
  }

  build() {
    Row() {
      if (this.kind === 'contact' && this.avatarName.length > 0) {
        // 联系人头像: 有图加载, 无图首字母+确定性柔和底色 (不嵌 @ReusableV2 TGAvatar,
        // 内联实现替代; 空 uri 由首字母色块兜底)
        Stack() {
          if (this.avatarUri.length > 0) {
            Image(toFileUri(this.avatarUri))
              .width(36)
              .height(36)
              // sourceSize: 官方语义 — 解码分辨率上限, 内存按解码尺寸计; 联系人头像按显示 2x 解码
              .sourceSize({ width: 72, height: 72 })
              .borderRadius(18)
              .objectFit(ImageFit.Cover)
          } else {
            Text(this.contactFirstChar())
              .width(36)
              .height(36)
              .fontSize(16)
              .fontColor(Color.White)
              .fontWeight(FontWeight.Medium)
              .textAlign(TextAlign.Center)
              .backgroundColor(this.avatarSeed !== 0 ? avatarColor(this.avatarSeed) : avatarColorByName(this.avatarName))
              .borderRadius(18)
          }
        }
      } else if (this.kind === 'contact') {
        SymbolGlyph(SYM_PERSON)
          .fontSize(20)
          .fontColor([$r('app.color.pc_accent')])
      } else {
        // 已替换 SYM_PIN (位置; location 无等价物, pin 近似)
        SymbolGlyph(SYM_PIN)
          .fontSize(20)
          .fontColor([$r('app.color.pc_text_secondary')])
      }
      Column() {
        Text(this.title())
          .fontSize(12)
          .fontColor($r('app.color.pc_text_hint'))
        Text(this.displayText())
          .fontSize(13)
          .fontColor($r('app.color.pc_text'))
          .maxLines(3)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .margin({ top: 2 })
      }
      .layoutWeight(1)
      .margin({ left: 10 })
      .alignItems(HorizontalAlign.Start)
    }
    .width('100%')
    .padding({ top: 8, bottom: 8 })
  }
}

/**
 * 联系人消息卡片 (👤 姓名 + 联系方式文本)。
 * props: text (旧调用, mapper 拼好的姓名/手机号文本) +
 * F14a: userId/phone/vcard (F02a 结构化字段, 可空; 全空回退 text 纯展示)。
 * 操作: 拨号 (tel:)/复制手机号/『打开会话』(userId>0)/『添加联系人』(复用 AddContactPanel)。
 */
@ReusableV2
@ComponentV2
export struct TGContactCard {
  @Param text: string = '';
  /** F02a: mediaContactUserId (>0 才显示『打开会话』; 0 = 未知/未映射) */
  @Param userId: number = 0;
  /** F02a: mediaContactPhone (E.164 文本, 拨号/复制优先使用) */
  @Param phone: string = '';
  /** F02a: mediaContactVcard (vCard 3.0 原文, 空 = 未提供) */
  @Param vcard: string = '';
  /** 多选模式: 操作行隐藏, 卡片点击让位给行级切换选中 (对齐 MediaBubble 其他分支惯例) */
  @Param selectMode: boolean = false;
  /** 『添加联系人』面板开关 (AddContactPanel 自带全屏遮罩, 内嵌条件渲染) */
  @Local showAddContact: boolean = false;
  /** 联系人头像本地路径 (AvatarLoader 异步回填; 空=首字母+柔和底色占位) */
  @Local avatarUri: string = '';

  aboutToAppear(): void {
    this.loadAvatar();
  }

  /** 复用钩子 (MediaBubble @Reusable 子组件惯例, 见 TGPhotoBubble/TGFileBubble): 复位头像并重新加载;
   *  showAddContact 同步复位 (§6.1#10 aboutToReuse 全量重置), 防复用后残留全屏添加联系人面板 */
  aboutToReuse(): void {
    this.avatarUri = '';
    this.showAddContact = false;
    this.loadAvatar();
  }

  /** 联系人姓名 (头像首字母/加载占位; 取展示文本首行, 与卡片主体同名同源) */
  private contactName(): string {
    const t = this.displayText();
    const nl = t.indexOf('\n');
    return nl >= 0 ? t.substring(0, nl) : t;
  }

  /** 头像加载: userId>0 走 AvatarLoader 用户头像链 (缓存命中即回填, 未就绪主动下载);
   *  无 userId 不触发下载, 由 TGAvatar 首字母色块兜底 (任务: 无则首字母+柔和底色) */
  private loadAvatar(): void {
    if (this.userId <= 0) return;
    const loader = AvatarLoader.getInstance();
    const cached = loader.getUserAvatarPath(this.userId, this.contactName());
    if (cached.length > 0) {
      this.avatarUri = cached;
      return;
    }
    const uid: number = this.userId;   // 发起时快照: 复用换联系人后旧在途 Promise 不得回写新卡片
    loader.ensureUserAvatar(uid, this.contactName()).then((path: string): void => {
      // 异步回填守卫: 复用后 userId 已变 (换联系人) 时旧头像不回写新卡片
      // (仅 >0 不够: 新联系人 userId 同样 >0, 必须比对发起时快照)
      if (path.length > 0 && uid === this.userId) this.avatarUri = path;
    }).catch((): void => {
      // 下载失败: 保持首字母占位, 下次复用/滚动重试 (AvatarLoader 内部有退避)
    });
  }

  /** 有效手机号: props.phone 优先, 回退 vCard TEL (拨号/复制/展示共用, 防双源不一致) */
  private effectivePhone(): string {
    if (this.phone.length > 0) return this.phone;
    if (this.vcard.length > 0) {
      const vi = parseVCard(this.vcard);
      if (vi !== undefined && vi.phone.length > 0) return vi.phone;
    }
    return '';
  }

  /** 展示文本: vCard 有 FN 则结构化 name+phone 两行; 否则回退纯文本 (vCard 原文/mapper text) */
  private displayText(): string {
    if (this.vcard.length > 0) {
      const vi = parseVCard(this.vcard);
      if (vi !== undefined && vi.name.length > 0) {
        const p: string = this.effectivePhone();
        return p.length > 0 ? vi.name + '\n' + p : vi.name;
      }
      return this.vcard; // 解析失败/无名: 回退纯文本展示原文, 信息不丢
    }
    return this.text;
  }

  /** 是否有可操作联系人数据 (决定操作行显隐; 旧调用全空 → 纯展示) */
  private hasActions(): boolean {
    return this.userId > 0 || this.effectivePhone().length > 0 || this.vcard.length > 0;
  }

  /** 拨号: tel: 拉起系统拨号应用, 失败 toast 降级 (需真机验证) */
  private dial(): void {
    const p: string = this.effectivePhone();
    if (p.length === 0) return;
    // tel URI 规范: 去空格/括号/连字符, 保留 + 与数字 (vCard TEL 值可能含格式字符)
    const tel: string = p.replace(/[\s\-()]/g, '');
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      IntentRouter.getInstance().route('tel:' + tel, { context: ctx, from: 'bubble' })
        .then((r: RouteResult) => {
          if (!r.handled) {
            this.getUIContext().getPromptAction().showToast({ message: rs('mediacard_dial_failed', '无法拨号') });
          }
        })
        .catch(() => {
          this.getUIContext().getPromptAction().showToast({ message: rs('mediacard_dial_failed', '无法拨号') });
        });
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: rs('mediacard_dial_failed', '无法拨号') });
    }
  }

  /** 复制手机号到剪贴板 (pasteboard 写法同 TGChatHeader.copyText:162-167) */
  private async copyPhone(): Promise<void> {
    const p: string = this.effectivePhone();
    if (p.length === 0) return;
    try {
      // 官方语义: 写入系统剪贴板免权限 (读取才需受限权限 READ_PASTEBOARD 或系统 PasteButton,
      // 见 TGAttachButton); createData 组装指定 MIME 的数据, setData 为异步 Promise, 失败需捕获 (本处已做)
      const data = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, p);
      await pasteboard.getSystemPasteboard().setData(data);
      this.getUIContext().getPromptAction().showToast({ message: rs('mediacard_phone_copied', '手机号已复制') });
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: rs('copy_failed', '复制失败') });
    }
  }

  /** 『打开会话』: R53 Y02b 收敛至 ChatFacade.createPrivateChat (timeoutMs=5000 保持原直发
   *  调用点语义); 成功取 chat.id → UiStore.openChat (契约 §4.2 打开链唯一入口:
   *  generation 自增, 重复打开同会话也生效; 不再 post(OpenChat) 扇出) */
  private openChat(): void {
    if (this.userId <= 0) return;
    this.getUIContext().getPromptAction().showToast({ message: rs('opening_chat', '正在打开会话…') });
    ChatFacade.get().createPrivateChat(this.userId, 5000)
      .then((res: Record<string, Object>) => {
        const chatId: number = (res['id'] as number) ?? 0;
        if (chatId === 0) return; // 异常响应 (chatId 不可能为 0): 静默
        // 打开链唯一入口 (契约 §4.2): UiStore 收口, 禁止以 post(OpenChat) 为主路径
        UiStore.getInstance().openChat(chatId, 0, 'contact-card');
      })
      .catch(() => {
        this.getUIContext().getPromptAction().showToast({ message: rs('open_chat_failed', '无法打开会话') });
      });
  }

  build() {
    Column() {
      TGMediaInfoCardBody({
        kind: 'contact',
        text: this.displayText(),
        avatarUri: this.avatarUri,
        avatarSeed: this.userId,
        avatarName: this.contactName()
      })
      if (this.hasActions() && !this.selectMode) {
        // 操作行: 点击全部挂在叶子 Text 上 — ClickEvent 无 stopPropagation
        // (TGScheduledBanner/TGArchiveBar 惯例), 父容器挂 onClick 会双触发,
        // 结构上隔离为唯一无冒泡目标的路径
        Row({ space: 4 }) {
          if (this.effectivePhone().length > 0) {
            Text(rs('mediacard_dial', '拨号'))
              .fontSize(12)
              .fontColor($r('app.color.pc_accent'))
              .padding({ left: 10, right: 10, top: 4, bottom: 4 })
              .borderRadius(10)
              .backgroundColor($r('app.color.pc_hover'))
              .onClick(() => { this.dial(); })
            Text(rs('mediacard_copy_phone', '复制手机号'))
              .fontSize(12)
              .fontColor($r('app.color.pc_accent'))
              .padding({ left: 10, right: 10, top: 4, bottom: 4 })
              .borderRadius(10)
              .backgroundColor($r('app.color.pc_hover'))
              .onClick(() => { this.copyPhone(); })
          }
          if (this.userId > 0) {
            Text(rs('mediacard_open_chat', '打开会话'))
              .fontSize(12)
              .fontColor($r('app.color.pc_accent'))
              .padding({ left: 10, right: 10, top: 4, bottom: 4 })
              .borderRadius(10)
              .backgroundColor($r('app.color.pc_hover'))
              .onClick(() => { this.openChat(); })
          }
          Text(rs('add_contact', '添加联系人'))
            .fontSize(12)
            .fontColor($r('app.color.pc_accent'))
            .padding({ left: 10, right: 10, top: 4, bottom: 4 })
            .borderRadius(10)
            .backgroundColor($r('app.color.pc_hover'))
            .onClick(() => { this.showAddContact = true; })
        }
        .width('100%')
        .justifyContent(FlexAlign.Start)
        .padding({ top: 6 })
      }
      if (this.showAddContact) {
        // 复用添加联系人面板 (用户名/手机号双模式); AddContactPanel 无数据预填参数, 由用户手动输入
        AddContactPanel({
          onClose: () => { this.showAddContact = false; },
          onAdded: () => { this.showAddContact = false; },
        })
      }
    }
    .width('100%')
  }
}

/**
 * 位置消息卡片 (📍 坐标文本 + 地图缩略图)。
 * props: text (旧调用, mapper 拼好的坐标/地址文本) +
 * F14a: lat/lng/title/address (F02a 结构化字段, 可空; 全空回退 text 纯展示)。
 * 点击主体 → 系统地图 geo: 打开, 失败降级浏览器 Google Maps; 操作行: 『复制坐标』。
 * B10 直播位置: live/liveRemaining/liveHeading (messageLiveLocation 结构化字段) —
 *   直播中显示实时圆环 + 剩余时间 (1s 递减) + 移动方向箭头; 到期自动降级静态坐标卡。
 * F49 地图缩略图: 有坐标时卡片自加载 getMapThumbnailFile 服务端出图 (复用 SendLocationPanel
 *   refreshThumbnail 范式: downloadFile 取 local.path + seq 防乱序), 条件渲染于卡片顶部,
 *   加载失败/无坐标静默回退现行文本卡片; 按 lat,lng 缓存键, 同坐标复用不重复请求。
 */
@ReusableV2
@ComponentV2
export struct TGLocationCard {
  @Param text: string = '';
  /** F02a: mediaLatitude (undefined = 未映射, 回退 text) */
  @Param lat: number | undefined = undefined;
  /** F02a: mediaLongitude */
  @Param lng: number | undefined = undefined;
  /** F02a: mediaVenueTitle (venue 标题, 空 = 无 venue) */
  @Param title: string = '';
  /** F02a: mediaVenueAddress */
  @Param address: string = '';
  /** 多选模式: 点击/操作行让位给行级切换选中 (对齐 MediaBubble 其他分支惯例) */
  @Param selectMode: boolean = false;
  /** 实时位置共享标志 (messageLiveLocation; 缺省 false=静态位置) */
  @Param live: boolean = false;
  /** 直播位置剩余可更新秒数 (父级按 date + live_period - now 计算; -1=永久可更新) */
  @Param liveRemaining: number = 0;
  /** 直播位置移动方向 (liveLocation.heading, 1-360; 0=未知, 不显示方向箭头) */
  @Param liveHeading: number = 0;
  /** 35b: 是否本人发起的直播位置 (isOutgoing && isLiveLocation; 显示『停止共享』入口;
   *  调用点接线点=MediaBubbleContent TGLocationCard 调用处, 需透传 msg.isOutgoing/chatId/messageId) */
  @Param mine: boolean = false;
  /** 35b: 所属会话 id (本人直播位置停止用; 0=未接线, 隐藏停止入口) */
  @Param chatId: number = 0;
  /** 35b: 直播位置消息 id (本人直播位置停止用; 0=未接线, 隐藏停止入口) */
  @Param messageId: number = 0;

  /** F49: 地图缩略图本地路径 (''=无图/加载中/失败; getMapThumbnailFile → downloadFile 服务端出图) */
  @Local thumbPath: string = '';
  /** F49: 缩略图请求序号 (防乱序: 旧请求晚到不覆盖新坐标的图, 同 SendLocationPanel.thumbSeq) */
  @Local thumbSeq: number = 0;
  /** F49: 最近一次缩略图请求的坐标 (按 lat,lng 缓存键: 同坐标复用/直播原地更新不发重复请求) */
  private lastLat: number = -999;
  private lastLng: number = -999;

  /** 直播位置已过期 (本地倒计时走完/父级下发即 0; 过期降级静态坐标卡) */
  @Local liveExpired: boolean = false;
  /** 35b: 本人已手动停止共享 (停止成功后降级静态坐标卡, 与过期同语义不同来源) */
  @Local liveStopped: boolean = false;
  /** 直播位置本地倒计时 (每秒递减; -1=永久) */
  @Local liveLeft: number = 0;
  /** 倒计时定时器句柄 (aboutToDisappear/aboutToRecycle 清理, 防复用池泄漏 — TGPollBubble 同款) */
  private liveTimer: number = -1;

  aboutToAppear(): void {
    this.initLiveState();
    this.refreshThumbnail();
  }

  /** 复用钩子 (MediaBubble @Reusable 子组件惯例): 复位直播态并重算剩余 (消息身份随复用变化);
   *  F49: 同步刷新缩略图 — 直播坐标更新走 @Reusable 路径, 新坐标重取图 (seq 防乱序) */
  aboutToReuse(): void {
    this.initLiveState();
    this.refreshThumbnail();
  }

  aboutToDisappear(): void {
    this.stopLiveTimer();
  }

  aboutToRecycle(): void {
    this.stopLiveTimer();
  }

  private stopLiveTimer(): void {
    if (this.liveTimer >= 0) {
      clearInterval(this.liveTimer);
      this.liveTimer = -1;
    }
  }

  /** 直播态初始化 (aboutToAppear/aboutToReuse 共用):
   *  永久 (-1) 只显圆环无倒计时; 剩余 0 立即降级静态; 否则挂 1s 递减定时器, 归零触发过期降级 */
  private initLiveState(): void {
    this.stopLiveTimer();
    this.liveLeft = this.liveRemaining;
    this.liveExpired = false;
    this.liveStopped = false;
    if (!this.live || this.liveRemaining < 0) return;
    if (this.liveRemaining <= 0) {
      this.liveExpired = true;
      return;
    }
    this.liveTimer = setInterval((): void => {
      this.liveLeft--;
      if (this.liveLeft <= 0) {
        this.stopLiveTimer();
        this.liveExpired = true;
      }
    }, 1000) as number;
  }

  /** F49: 地图缩略图加载 — getMapThumbnailFile 服务端出图 → downloadFile 取本地路径
   *  (调用范式与参数完全复用 SendLocationPanel.refreshThumbnail: zoom 16 / 320×180@2x / 会话 id)。
   *  按 lat,lng 缓存键: 同坐标且已有图直接保留 (复用/直播原地更新不重复请求);
   *  无坐标/请求失败/文件未落地 → thumbPath 置空, 静默回退现行文本卡片 (展示非必需, 同面板语义) */
  private async refreshThumbnail(): Promise<void> {
    if (!this.hasCoords()) {
      this.thumbPath = '';
      return;
    }
    const lat: number = this.lat as number;
    const lng: number = this.lng as number;
    if (lat === this.lastLat && lng === this.lastLng && this.thumbPath.length > 0) return;
    this.lastLat = lat;
    this.lastLng = lng;
    this.thumbPath = '';   // 新坐标: 先清旧图防串卡, 加载成功后替换
    const seq = ++this.thumbSeq;
    try {
      const svc = ChatFacade.get();
      const file = await svc.getMapThumbnailFile(lat, lng, 16, 320, 180, 2, this.chatId);
      const fileId: number = file['id'] as number;
      if (typeof fileId !== 'number' || fileId <= 0) return;
      // 文档 §4.1/§阶段G: UI 层经 MediaStore L2 抽象获取文件, 不直引 FileRegistry/localPath
      const path: string = await MediaStore.getInstance().download(fileId, 16);
      if (seq === this.thumbSeq && typeof path === 'string' && path.length > 0) {
        this.thumbPath = path;
      }
    } catch (e) {
      // 缩略图失败: 静默回退文本卡片 (同面板预览失败语义, 不阻塞消息展示)
      if (seq === this.thumbSeq) this.thumbPath = '';
    }
  }

  /** 直播中判定 (直播标志 且 未过期 且 未手动停止; 停止后整体按静态位置卡渲染) */
  private liveActive(): boolean {
    return this.live && !this.liveExpired && !this.liveStopped;
  }

  /** 35b: 本人直播位置『停止共享』→ ChatFacade.stopLiveLocation (停止=editMessageLiveLocation 空 location,
   *  td_api.tl:12171 "pass null to stop sharing"; 无 stopMessageLiveLocation 函数)。
   *  未登记会话也可直停 (历史消息路径: chatId+messageId 显式传入)。 */
  private stopSharing(): void {
    if (this.chatId === 0 || this.messageId <= 0) return;
    ChatFacade.get().stopLiveLocation(this.chatId, this.messageId).then(() => {
      this.stopLiveTimer();
      this.liveStopped = true;
      this.getUIContext().getPromptAction().showToast({ message: rs('mediacard_live_stopped', '已停止共享位置') });
    }).catch(() => {
      this.getUIContext().getPromptAction().showToast({ message: rs('mediacard_stop_failed', '停止失败') });
    });
  }

  /** 剩余时间 mm:ss 文案 (永久/已过期由调用方守卫, 不走到负值) */
  private liveRemainingText(): string {
    const m: number = Math.floor(this.liveLeft / 60);
    const s: number = this.liveLeft % 60;
    return (m < 10 ? '0' + String(m) : String(m)) + ':' + (s < 10 ? '0' + String(s) : String(s));
  }

  private hasCoords(): boolean {
    return this.lat !== undefined && this.lng !== undefined;
  }

  /** 坐标 6 位小数格式化 (显示/链接/复制共用, 保证三者一致) */
  private fmtCoord(v: number): string {
    return v.toFixed(6);
  }

  /** 坐标行 (显示/链接/复制共用) */
  private coordLine(): string {
    return this.fmtCoord(this.lat as number) + ', ' + this.fmtCoord(this.lng as number);
  }

  /** 展示文本: 直播中 → mapper 文案 ('实时位置共享中') + 坐标;
   *  过期后降级静态: venue 有标题 → title+address 两行坐标附后; 否则单行坐标; 均无 → 回退 mapper 文本 */
  private displayText(): string {
    if (this.liveActive()) {
      const lines: string[] = [];
      if (this.text.length > 0) lines.push(this.text);
      if (this.hasCoords()) lines.push(this.coordLine());
      return lines.join('\n');
    }
    if (!this.hasCoords()) return this.text;
    if (this.title.length === 0) return this.coordLine();
    const lines: string[] = [this.title];
    if (this.address.length > 0) lines.push(this.address);
    lines.push(this.coordLine());
    return lines.join('\n');
  }

  /** 打开地图: 系统 geo: 意图优先, 失败降级浏览器 Google Maps (需真机验证 geo: 拉起效果) */
  private openMap(): void {
    if (!this.hasCoords()) return;
    const latS: string = this.fmtCoord(this.lat as number);
    const lngS: string = this.fmtCoord(this.lng as number);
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

  /** 浏览器打开 Google Maps (openLink 失败回退 startAbility, 同 TGCaptionText.openUrl 写法; 全失败静默) */
  private openBrowserMap(latS: string, lngS: string): void {
    const url: string = 'https://maps.google.com/maps?q=' + latS + ',' + lngS + '&z=16';
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      IntentRouter.getInstance().route(url, { context: ctx, from: 'bubble' }).catch(() => {});
    } catch (e) {
      // 无浏览器: 静默 (同 AboutPanel.openExternalUrl)
    }
  }

  /** 复制坐标 (6 位小数, pasteboard 写法同 TGChatHeader.copyText:162-167) */
  private async copyCoords(): Promise<void> {
    if (!this.hasCoords()) return;
    const latS: string = this.fmtCoord(this.lat as number);
    const lngS: string = this.fmtCoord(this.lng as number);
    try {
      const data = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, latS + ', ' + lngS);
      await pasteboard.getSystemPasteboard().setData(data);
      this.getUIContext().getPromptAction().showToast({ message: rs('mediacard_coords_copied', '坐标已复制') });
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: rs('copy_failed', '复制失败') });
    }
  }

  build() {
    Column() {
      // F49: 地图缩略图 (条件渲染: 有图才占位, 加载中/失败即现行文本卡, 无布局跳动;
      // 160×100 横向比例对齐 tdesktop 位置气泡观感, 与请求 320×180@2x 近似 16:9)
      if (this.thumbPath.length > 0) {
        Image(toFileUri(this.thumbPath))
          .width(160)
          .height(100)
          .objectFit(ImageFit.Cover)
          .borderRadius(8)
          .margin({ bottom: 8 })
          // 点击缩略图同 body 语义开地图 (多选模式让位行级切换选中)
          .onClick(() => { if (!this.selectMode) this.openMap(); })
      }
      // 点击开地图挂在主体 (body) 而非父 Column: ClickEvent 无 stopPropagation
      // (TGScheduledBanner/TGArchiveBar 惯例), 父容器挂 onClick 会让『复制坐标』点击双触发开地图
      TGMediaInfoCardBody({ kind: 'location', text: this.displayText() })
        .onClick(() => { if (!this.selectMode) this.openMap(); })
      if (this.liveActive()) {
        // 实时位置指示行: 圆环 (外环+实心点) + 剩余时间 + 移动方向箭头 (heading 顺时针, 0=未知不显示)
        Row() {
          Stack({ alignContent: Alignment.Center }) {
            // R33-W3: Circle().fill 标注 @since 26 (compatible 22 真机不渲染) → 等轴 Ellipse 兼容 (fill/stroke since 7, 渲染等价)
            Ellipse()
              .width(12)
              .height(12)
              .fill(Color.Transparent)
              .stroke($r('app.color.pc_red'))
              .strokeWidth(2)
            // R33-W3: Circle().fill 标注 @since 26 (compatible 22 真机不渲染) → 等轴 Ellipse 兼容 (fill/stroke since 7, 渲染等价)
            Ellipse()
              .width(5)
              .height(5)
              .fill($r('app.color.pc_red'))
          }
          .width(14)
          .height(14)
          .margin({ right: 6 })
          if (this.liveRemaining >= 0) {
            Text(rs('remaining', '剩余 ') + this.liveRemainingText())
              .fontSize(11)
              .fontColor($r('app.color.pc_text_hint'))
          }
          if (this.liveHeading > 0) {
            Text('▲')
              .fontSize(10)
              .fontColor($r('app.color.pc_red'))
              .rotate({ angle: this.liveHeading })
              .margin({ left: 6 })
          }
          if (this.mine && this.chatId !== 0 && this.messageId > 0) {
            // 35b: 本人直播位置 → 『停止共享』(靠右; 语义=editMessageLiveLocation 空 location)
            Blank()
            Text(rs('location_stop_share', '停止共享'))
              .fontSize(12)
              .fontColor($r('app.color.pc_red'))
              .padding({ left: 10, right: 10, top: 4, bottom: 4 })
              .borderRadius(10)
              .backgroundColor($r('app.color.pc_hover'))
              .onClick(() => { this.stopSharing(); })
          }
        }
        .width('100%')
        .justifyContent(FlexAlign.Start)
        .padding({ top: 6 })
      }
      if (this.hasCoords() && !this.selectMode) {
        // 操作行: 『复制坐标』(点击挂在叶子 Text, 与 body 互为兄弟节点不冒泡)
        Row() {
          Text(rs('mediacard_copy_coords', '复制坐标'))
            .fontSize(12)
            .fontColor($r('app.color.pc_accent'))
            .padding({ left: 10, right: 10, top: 4, bottom: 4 })
            .borderRadius(10)
            .backgroundColor($r('app.color.pc_hover'))
            .onClick(() => { this.copyCoords(); })
        }
        .width('100%')
        // 与 TGContactCard 操作行对齐 (家族内统一 Start; 原 End 与联系卡 4 个左排 chip 不一致)
        .justifyContent(FlexAlign.Start)
        .padding({ top: 6 })
      }
    }
    .width('100%')
  }
}

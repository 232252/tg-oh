// R64-2a: 自 pc/history/TGWebPagePreview.ets 迁入 (纯移动)
import { TGWebPage, rs } from '@tgoh/core';
import { toFileUri } from '@tgoh/utils';
import { TGLinkRouter, IntentRouter } from '@tgoh/core';
import { SYM_PLAY } from '@tgoh/uicomponents';
import { NotificationCenter, TGEvent } from '@tgoh/core';
import { common } from '@kit.AbilityKit';

/**
 * 链接预览卡片 (从 MessageBubble.ets 移出, 单一职责)
 * message.web_page 网页预览, tdesktop webPagePreview 同款
 * - 左侧缩略图 (本地路径优先, 未就绪时 minithumbnail data URI 占位) + 站点名/标题/描述
 * - 站点名缺失时回退 URL 主机名显示 (PC_10); 站点名/标题/描述全空时用链接兜底作标题 (tdesktop TitleAndDescriptionFromWebPage, 避免空心卡片)
 * - 点击卡片 → t.me/tg:// 站内链接应用内跳转, 其余用 openLink 系统默认应用打开 (不弹选择器)
 * - BotApp 预览 (url 含 appname=) → 构造 t.me 地址走 WebAppPanel 打开链路 (TGEvent.WebAppOpen)
 * - PC_10 卡片分级简化: 视频预览缩略图叠播放徽章 (linkPreview type 未映射, 先按 URL 启发式);
 *   底部 Open 按钮 + 隐藏 URL 确认 (外部链接首次点击展开完整 URL, 再点「打开」确认跳转,
 *   对齐 tdesktop HiddenUrlClickHandler 的简化形态); has_large_media 大图分级: 缩略图满宽 220 高置顶
 *   (L-17: Mapper 已映射, 此处消费; 文本行下移, 对齐 tdesktop 大图布局);
 *   R34-K2 (N4 决策执行): instantViewVersion>0 时未确认态按钮行并列「即时查看」按钮
 *   (IV 降级路径 — 复用 openExternalUrl 打开原链接, 不进入 URL 确认态; 完整 PageBlock 渲染未立项)
 * - @Reusable + aboutToReuse: 复用即复位 URL 确认展开态 (父气泡复用后防旧展开态串到新消息)
 * - selectMode: 底部 Open 按钮不响应 (同卡片点击让位给切换选中)
 * - removable (R9-17-1 编辑框实时预览模式): 顶部链接行 + ✕ 移除预览 (tdesktop WebPageDraft.removed
 *   语义), 隐藏底部 Open/URL 确认区, 卡片点击不跳转 (移除按钮负责关闭; 复用本组件避免双份卡片布局)
 * - loading (R9-17-1 getLinkPreview 在途): 显示链接 + "正在加载" (tdesktop lng_preview_loading 同款)
 * - 无 WebView 实例 (R36 FIX-16 披露): 本组件为纯 ArkUI 卡片, 网页预览不承载 webview; 真正的
 *   WebView 组件与其复用 (webview.WebviewController, @kit.ArkWeb) 在 WebAppPanel
 *   (pc/media/WebAppPanel.ets) — 任务书「TGWebPagePreview webview 复用」关注点落于彼处, 本文件无对应 API
 */
@ReusableV2
@ComponentV2
export struct TGWebPagePreview {
  @Param webPage: TGWebPage = this.makeDefault();
  /** 缩略图本地路径 (空=回退 minithumb 占位, 两者皆空才不渲染) */
  @Param thumbPath: string = '';
  /** 多选模式: 卡片点击让位给切换选中 (不打开链接) */
  @Param selectMode: boolean = false;
  /** 编辑框实时预览模式 (R9-17-1): 预览卡不带打开行为, ✕ 移除 (由父 Composer 持状态) */
  @Param removable: boolean = false;
  /** 移除预览回调 (removable 模式 ✕ 触发; 组件内不持有移除状态) */
  @Param onRemove: () => void = () => {};
  /** 加载态 (R9-17-1: getLinkPreview 在途, tdesktop lng_preview_loading 同款: 链接 + "正在加载") */
  @Param loading: boolean = false;
  /** R29-17-5 多链接切换: 文本含多条候选链接时链接行可点击循环切换已选预览 (tdesktop
   *  showLinkSelector 的轻量等价 — 无弹层, 直接在预览卡上切); 链接行显示 "序号/总数" 前缀 */
  @Param switchable: boolean = false;
  /** 当前预览链接在候选集中的序号 (0 起) */
  @Param switchIndex: number = 0;
  /** 候选链接总数 */
  @Param switchCount: number = 0;
  /** 切换预览链接回调 (switchable 时链接行点击触发; 组件内不持有候选集) */
  @Param onSwitchUrl: () => void = () => {};
  /** R30-17-5 二期: 序号前缀 badge 点击 → 打开候选弹层 (父 Composer 渲染; 与链接行循环切换
   *  并存 — 双入口同走父级 loadLinkPreview, 切换状态同步; 组件内不持有弹层显隐) */
  @Param onOpenPicker: () => void = () => {};
  /** 隐藏 URL 确认展开态 (PC_10: 外部链接首次点击展开完整 URL, 再点「打开」确认跳转) */
  @Local confirmOpen: boolean = false;
  /** R8-10: 内部「打开」按钮点击抑制卡片根 onClick 冒泡翻转 (子先置位, 根消费) */
  private suppressCardTap: boolean = false;

  /** 复用钩子: 父气泡 MessageBubble @Reusable 复用时 aboutToAppear 不再触发,
   *  在此复位 URL 确认展开态 (K-01: 防旧消息展开态串到新消息; 对齐 MediaBubble/AlbumBubble 模式);
   *  suppressCardTap 同留 (普通字段, 冒泡消费标志): 不清会让旧消息最后一次按钮点击的消费
   *  标志吞掉新消息第一次卡片点击 — 防御性清零 */
  aboutToReuse(): void {
    this.confirmOpen = false;
    this.suppressCardTap = false;
  }

  private makeDefault(): TGWebPage {
    return {
      url: '', displayUrl: '', siteName: '', title: '', description: '',
      thumbFileId: 0, thumbPath: '',
    };
  }

  /** 视频预览判定 (PC_10): R29-17-3 linkPreview type 已入模型 (tl:4318-4479) — 优先类型判定;
   *  类型为空 (旧版 webPage 对象/手动构造) 时回退 URL 主机+路径启发式 (原 PC_10 简化方案)。
   *  域名锚定: 主机名以目标域结尾 (含子域), 前缀锚定 (^|[/.]) 会误命路径/query 中伪域名
   *  (https://x/?to=youtube.com/watch 等); 路径段边界: watch/shorts/video 后须段尾或 /,
   *  无边界会误命 watching/vedio 等路径段前缀 */
  private isVideoPreview(): boolean {
    const t: string = this.webPage.type ?? '';
    if (t.length > 0) {
      // linkPreviewType 视频系 (tl:4338 video/4434 externalVideo/4378 embeddedVideoPlayer/
      // 4471 videoNote/4464 videoChat): 内嵌播放器/外链视频/视频消息/视频聊天均叠播放徽章;
      // 动画 (linkPreviewTypeAnimation, GIF) 缩略图本身动态, 不加播放徽章
      return t === 'linkPreviewTypeVideo' || t === 'linkPreviewTypeExternalVideo'
        || t === 'linkPreviewTypeEmbeddedVideoPlayer' || t === 'linkPreviewTypeVideoNote'
        || t === 'linkPreviewTypeVideoChat';
    }
    const u = this.webPage.url.toLowerCase();
    // 去 scheme (含协议相对 //) 后: 首个 / 之前为主机段, 之后为路径段 (切掉 query/fragment)
    const rest = u.replace(/^[a-z][a-z0-9+.-]*:\/\//i, '').replace(/^\/\//, '');
    const slash = rest.indexOf('/');
    const host = slash >= 0 ? rest.substring(0, slash) : rest;
    const path = slash >= 0 ? rest.substring(slash).split(/[?#]/)[0] : '';
    const isHost = (d: string): boolean => host === d || host.endsWith('.' + d);
    return (isHost('youtube.com') && /^\/(watch(\/|$)|shorts(\/|$)|embed\/|live\/)/.test(path))
      || (isHost('youtu.be') && /^\/[^/?#]+/.test(path))
      || (isHost('vimeo.com') && /^\/\d/.test(path))
      || (isHost('streamable.com') && /^\/[^/?#]+/.test(path))
      || (isHost('dailymotion.com') && /^\/video\//.test(path))
      || (isHost('twitch.tv') && /^\/[^/]+\/(videos?|clips?)(\/|$)/.test(path))
      || (isHost('bilibili.com') && /^\/video\//.test(path))
      || (isHost('douyin.com') && /^\/video\//.test(path))
      || (isHost('kuaishou.com') && /^\/short-video\//.test(path))
      || (isHost('tiktok.com') && /^\/[^/]+\/video\//.test(path))
      || (isHost('facebook.com') && /^\/watch(\/|$)/.test(path))
      || (isHost('fb.watch') && /^\/[^/?#]+/.test(path))
      || (isHost('instagram.com') && /^\/reel\//.test(path))
      || (isHost('vk.com') && /^\/video($|[^s])/.test(path));
  }

  /** 外部链接 (非 t.me/tg:// 站内、非 BotApp): 需隐藏 URL 确认; 空=无需确认 */
  private externalUrl(): string {
    const u = this.webPage.url.trim();
    if (u.length === 0 || TGLinkRouter.isTelegramLink(u)) return '';
    return u;
  }

  /** 站内链接 (t.me/tg://) 应用内跳转 (原卡片点击逻辑): 解析失败 toast 提示, 路由异常回退浏览器 */
  private openInternalLink(): void {
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      TGLinkRouter.open(this.webPage.url, ctx).then((handled: boolean) => {
        if (!handled) {
          // 站内链接 (t.me/tg://) 解析失败: toast 提示而非静默跳浏览器
          this.getUIContext().getPromptAction().showToast({ message: rs('open_chat_internal_failed', '无法在应用内打开该会话') });
        }
      }).catch(() => {
        this.openExternalUrl();
      });
    } catch (e) {
      // 打开失败静默
    }
  }

  /** 外部链接确认后跳转: IntentRouter 单入口 → WantHost.openLink 系统默认应用打开 (不弹选择器)
   *  (原卡片点击 openBrowser 逻辑, 确认按钮与展开态复用) */
  private openExternalUrl(): void {
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      // IntentRouter 单入口: http(s) → WantHost.openLink (系统默认应用打开, 失败静默)
      IntentRouter.getInstance().route(this.webPage.url, { context: ctx, from: 'bubble' }).catch(() => {});
    } catch (e) {
      // 打开失败静默
    }
  }

  /** 缩略图源: 本地大图优先; 空则回退 minithumbnail data URI 占位 (PCUri 对 data: 原样透传) */
  private thumbSrc(): string {
    if (this.thumbPath.length > 0) {
      return toFileUri(this.thumbPath);
    }
    const mini = this.webPage.minithumb ?? '';
    if (mini.length > 0) {
      // minithumb 为 TDLib minithumbnail.data 裸 base64, 需拼 data URI; 若已带 data: 前缀则原样使用
      return mini.startsWith('data:') ? mini : 'data:image/jpeg;base64,' + mini;
    }
    return '';
  }

  /** 大图分级判定: link_preview.has_large_media (tl:4496, Mapper 已映射; 缺省 false) */
  private largeMedia(): boolean {
    return this.webPage.hasLargeMedia === true;
  }

  /** 缩略图块 (大图分级 L-17): 大图时满宽 220 高置顶, 常规 72 方图左置; 视频预览叠居中播放徽章 */
  @Builder
  private thumbBlock(large: boolean) {
    if (this.thumbSrc().length > 0) {
      Stack() {
        // Image 组件 (官方语义): 组件内部异步解码 (不阻塞主线程), 源支持本地路径/file:// URI/
        // data URI; 解码完成前显示占位背景, 缩略图异步回填不卡列表
        Image(this.thumbSrc())
          .width('100%')
          .height('100%')
          // 16:9 大图用 Contain 完整显示, 留白处用底色调和 (Cover 会裁掉主体)
          .objectFit(ImageFit.Contain)
          .backgroundColor($r('app.color.pc_hover'))
          .borderRadius(6)
          // 大图按 640 解码避免放大发糊, 72 方图 144 足够
          // sourceSize (官方语义): 解码尺寸上限 (px), 解码后缩至该尺寸再渲染 —
          // 解码内存 ≈ 宽×高×4B, 小尺寸解码显著降内存 (长列表缩略图必须限)
          .sourceSize(large ? { width: 640, height: 640 } : { width: 144, height: 144 })
        // 视频预览播放徽章 (▶ 居中覆盖; 不拦截点击, 点击统一走卡片 onClick)
        if (this.isVideoPreview()) {
          Stack() {
            SymbolGlyph(SYM_PLAY)
              .fontSize(15)
              .fontColor([$r('app.color.pc_selected_text')])
          }
          .width(30)
          .height(30)
          .borderRadius(15)
          .backgroundColor('#66000000')
          .hitTestBehavior(HitTestMode.None)
        }
      }
      .width(large ? '100%' : 72)
      .height(large ? 220 : 72)
      .margin(large ? { bottom: 8 } : { right: 8 })
    }
  }

  /** 标题行文本: 常规取 title; 站点名/标题/描述全空时兜底用链接作标题 (tdesktop TitleAndDescriptionFromWebPage 行为) */
  private titleText(): string {
    if (this.webPage.title.length > 0) {
      return this.webPage.title;
    }
    if (this.webPage.siteName.length > 0 || this.webPage.description.length > 0) {
      return '';
    }
    return this.webPage.displayUrl.length > 0 ? this.webPage.displayUrl : this.webPage.url;
  }

  /** 站点名行文本: 优先 siteName; 缺失时回退 URL 主机名 (PC_10; URL 空时留空不渲染);
   *  非 http(s) 链接 (tg:// 等) 不显示站点名回退: 剥 scheme 后首段 (resolve) 非主机名无意义;
   *  协议相对 URL (//host/) 剥 scheme 产生前导空段 → 跳过空段取下一段 (主机) */
  private siteNameText(): string {
    if (this.webPage.siteName.length > 0) {
      return this.webPage.siteName;
    }
    const u = this.webPage.url.trim();
    if (u.length === 0) return '';
    // 仅 http(s) 链接回退主机名: 其余 scheme (tg:// 等) 直接留空
    const scheme = u.match(/^[a-z][a-z0-9+.-]*:/i);
    if (scheme !== null && !/^https?:$/i.test(scheme[0])) return '';
    // 去 scheme (https:// 等), 主机段取首个非空段 (首个 / ? # 之前; //host/ 前导空段跳过)
    return u.replace(/^[a-z][a-z0-9+.-]*:\/\//i, '').split(/[/?#]/).find((s: string): boolean => s.length > 0) ?? '';
  }

  /** BotApp 预览链接解析: tg://resolve?domain=X&appname=Y / t.me/<X>?appname=Y[&startapp=Z]
   *  → https://t.me/X/Y[?startapp=Z] (WebAppPanel 可加载地址); 非 BotApp 链接返回空串 */
  private botAppUrl(): string {
    const u = this.webPage.url.trim();
    if (u.length === 0 || !TGLinkRouter.isTelegramLink(u)) return '';
    const qIdx = u.indexOf('?');
    if (qIdx < 0) return '';
    const params: Map<string, string> = new Map<string, string>();
    for (const kv of u.substring(qIdx + 1).split('&')) {
      const eq = kv.indexOf('=');
      if (eq <= 0) continue;
      const k = kv.substring(0, eq);
      let v = kv.substring(eq + 1);
      try {
        v = decodeURIComponent(v.replace(/\+/g, ' '));
      } catch (e) {
        v = '';
      }
      if (k.length > 0) params.set(k, v);
    }
    const appName = params.get('appname') ?? '';
    if (appName.length === 0) return '';
    // tg://resolve 形态: domain 在 query; t.me/<bot>?appname= 形态: bot 取路径首段
    let domain = params.get('domain') ?? '';
    if (domain.length === 0) {
      const path = u.substring(0, qIdx).replace(/^[a-z][a-z0-9+.-]*:\/\//i, '').replace(/^(t\.me|telegram\.me)\/?/i, '');
      const seg = path.split('/').filter((s: string): boolean => s.length > 0);
      if (seg.length > 0) domain = seg[0];
    }
    if (domain.length === 0) return '';
    const startApp = params.get('startapp') ?? '';
    return 'https://t.me/' + domain + '/' + appName + (startApp.length > 0 ? '?startapp=' + startApp : '');
  }

  build() {
    Column() {
      // 编辑框实时预览模式 (removable): 顶部链接行 + ✕ 移除预览
      // (tdesktop 编辑框预览条同款; 链接显示 displayUrl, 缺失回退 url)
      if (this.removable) {
        Row() {
          // R29-17-5: 多链接时显示 "序号/总数" 前缀 (当前预览链接在候选集中的位置);
          // R30-17-5 二期: 序号前缀兼作弹层入口 (badge 点击打开候选弹层列表; 链接行文本点击
          // 仍循环切换 — 两入口并存, 切换均走父级 loadLinkPreview, 状态同步)
          if (this.switchable && this.switchCount > 1) {
            Text((this.switchIndex + 1) + '/' + this.switchCount + ' ▾')
              .fontSize(11)
              .fontColor($r('app.color.pc_accent'))
              .margin({ right: 4 })
              .onClick(() => { this.onOpenPicker(); })
              .accessibilityText(rs('webpreview_picker', '打开链接选择器'))
          }
          Text(this.webPage.displayUrl.length > 0 ? this.webPage.displayUrl : this.webPage.url)
            .fontSize(11)
            .fontColor($r('app.color.pc_text_hint'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .layoutWeight(1)
            // R29-17-5 多链接选择器 (简化版): 链接行点击循环切换下一条候选预览
            // (tdesktop showLinkSelector 轻量等价; ✕ 仍负责移除, 两者互不干扰)
            .onClick(() => {
              if (this.switchable) this.onSwitchUrl();
            })
            .accessibilityText(this.switchable ? rs('webpreview_switch', '切换预览链接') : this.webPage.url)
          Text('✕')
            .fontSize(12)
            .fontColor($r('app.color.pc_text_hint'))
            .width(20)
            .height(20)
            .textAlign(TextAlign.Center)
            .margin({ left: 8 })
            .onClick(() => { this.onRemove(); })
            .accessibilityText(rs('webpreview_remove', '移除预览'))
        }
        .width('100%')
        .margin({ bottom: 4 })
      }
      if (this.loading) {
        // 加载态 (getLinkPreview 在途): 仅链接 + "正在加载" (tdesktop lng_preview_loading,
        // 卡片内无正文/无图; removable 行已显示链接, 此处只给加载文案)
        Row() {
          Text(rs('loading_dots', '正在加载…'))
            .fontSize(12)
            .fontColor($r('app.color.pc_text_hint'))
        }
        .width('100%')
      } else {
        // 大图分级 (has_large_media): 缩略图满宽 220 高置顶, 文本行下移 (tdesktop 大图同款);
        // 编辑框预览模式 (removable) 强制紧凑布局 (72 方图左置), 防大图把输入行推高
        if (this.largeMedia() && !this.removable) {
          this.thumbBlock(true)
        }
        Row() {
          // 常规布局: 72 方图左置 (tdesktop 预览卡片左侧图, 懒下载; 本地路径未就绪时 minithumbnail 占位);
          // 大图时缩略图已置顶, 行内不再重复渲染
          if (!this.largeMedia() || this.removable) {
            this.thumbBlock(false)
          }
          Column() {
            if (this.siteNameText().length > 0) {
              Text(this.siteNameText())
                .fontSize(11)
                .fontColor($r('app.color.pc_accent'))
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .margin({ bottom: 2 })
            }
            if (this.titleText().length > 0) {
              Text(this.titleText())
                .fontSize(13)
                .fontColor($r('app.color.pc_text'))
                .fontWeight(FontWeight.Medium)
                .maxLines(2)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .margin({ bottom: 2 })
            }
            if (this.webPage.description.length > 0) {
              Text(this.webPage.description)
                .fontSize(12)
                .fontColor($r('app.color.pc_text_secondary'))
                .maxLines(3)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
            }
          }
          .layoutWeight(1)
          .alignItems(HorizontalAlign.Start)
        }
        .width('100%')

        // 底部 Open 按钮 (PC_10 简化, 仅外部链接): 未确认时点击展开完整 URL,
        // 确认态再点「打开」跳转; t.me/tg:// 站内链接与 BotApp 应用内直达, 不走确认;
        // 编辑框预览模式 (removable) 隐藏: 移除按钮负责关闭, 不提供打开/确认 (同 tdesktop 预览条)
        if (!this.removable && this.externalUrl().length > 0) {
        Divider()
          .color($r('app.color.pc_divider'))
          .margin({ top: 8, bottom: 2 })
        if (this.confirmOpen) {
          // 展开确认行: 完整 URL + 「打开」确认按钮 (URL 可选中复制)
          Row() {
            Text(this.webPage.url)
              .fontSize(11)
              .fontColor($r('app.color.pc_text_secondary'))
              .textSelectable(TextSelectableMode.SELECTABLE_FOCUSABLE)
              // R8-10: 抑制卡片根 onClick 冒泡收起 (URL 行点击仅选中复制, 不翻回收起卡片)
              .onClick(() => {
                if (this.selectMode) return;
                this.suppressCardTap = true;
              })
              .layoutWeight(1)
            Text(rs('open_btn', '打开'))
              .fontSize(12)
              .fontColor($r('app.color.pc_accent'))
              .fontWeight(FontWeight.Medium)
              .padding({ left: 10 })
              .onClick(() => {
                // 多选模式: 底部 Open 按钮不响应 (同卡片点击让位给切换选中)
                if (this.selectMode) return;
                // R8-10: 抑制卡片根 onClick 冒泡翻转 (子先于父执行, 置位后根消费)
                this.suppressCardTap = true;
                this.confirmOpen = false;
                this.openExternalUrl();
              })
          }
          .width('100%')
          .margin({ top: 4 })
          .alignItems(VerticalAlign.Top)
        } else {
          // R34-K2 (N4 决策执行): 未确认态按钮行 — 常规「打开」+ Instant View 降级按钮
          // (instantViewVersion>0 表示服务端支持 IV, 完整 PageBlock 渲染为 C 档未立项,
          //  按钮复用 openExternalUrl 打开原链接; tdesktop/Android OpenInstantView 同款入口)
          Row() {
            Text(rs('open_btn', '打开'))
              .fontSize(12)
              .fontColor($r('app.color.pc_accent'))
              .fontWeight(FontWeight.Medium)
              .layoutWeight(1)
              .textAlign(TextAlign.Center)
              .padding({ top: 2, bottom: 2 })
              .onClick(() => {
                // 多选模式: 底部 Open 按钮不响应 (同卡片点击让位给切换选中)
                if (this.selectMode) return;
                // R8-10: 抑制卡片根 onClick 冒泡翻转 (收起态点击仅展开, 不被根翻回)
                this.suppressCardTap = true;
                this.confirmOpen = true;
              })
            if ((this.webPage.instantViewVersion ?? 0) > 0) {
              // Instant View 按钮: 点击直接打开原链接 (不进入 URL 确认展开态),
              // 复用 openExternalUrl 外部链接跳转链路; 冒泡抑制同 Open 按钮
              Text(rs('webpreview_instant_view', '即时查看'))
                .fontSize(12)
                .fontColor($r('app.color.pc_accent'))
                .fontWeight(FontWeight.Medium)
                .layoutWeight(1)
                .textAlign(TextAlign.Center)
                .padding({ top: 2, bottom: 2 })
                .onClick(() => {
                  // 多选模式: IV 按钮不响应 (同 Open 按钮让位给切换选中)
                  if (this.selectMode) return;
                  this.suppressCardTap = true;
                  this.openExternalUrl();
                })
            }
          }
          .width('100%')
        }
        }
      }
    }
    .width('100%')
    .padding(8)
    .margin({ top: 6 })
    .borderRadius(8)
    .backgroundColor($r('app.color.pc_bubble_in'))
    .border({ width: 1, color: $r('app.color.pc_divider') })
    .onClick(() => {
      // 编辑框实时预览模式 (removable): 卡片点击不跳转 (✕ 负责移除; 防预览卡误开链接)
      if (this.removable) return;
      // 多选模式: 预览卡片点击让位给切换选中
      if (this.selectMode) return;
      // R8-10: 内部「打开」按钮已处理本次点击 (子先于父执行置位) → 消费标志不再翻转
      if (this.suppressCardTap) {
        this.suppressCardTap = false;
        return;
      }
      // BotApp 预览 (tg://resolve?...appname= / t.me/<bot>?appname=): 不走普通会话路由,
      // 构造 t.me 地址走 WebAppPanel 打开链路 (TGEvent.WebAppOpen, 同 inline 键盘 webapp 按钮)
      const appUrl = this.botAppUrl();
      if (appUrl.length > 0) {
        NotificationCenter.getInstance().post(TGEvent.WebAppOpen, appUrl);
        return;
      }
      if (this.webPage.url.length === 0) return;
      // t.me/tg:// 站内链接: 应用内直接跳转 (无 URL 确认)
      if (TGLinkRouter.isTelegramLink(this.webPage.url)) {
        this.openInternalLink();
        return;
      }
      // 外部链接: 隐藏 URL 确认 — 首次点击展开完整 URL, 再点底部「打开」确认跳转
      this.confirmOpen = !this.confirmOpen;
    })
  }
}

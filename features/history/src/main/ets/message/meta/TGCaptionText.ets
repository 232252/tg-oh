// R64-2a: 自 ui/panels/TGCaptionText.ets 迁入 (纯移动)
/**
 * 媒体 caption 富文本 (实体分段渲染 + 链接自包含跳转)。
 * 从 MediaBubble caption 逻辑抽出, 链接点击自包含: 单链直开 / 多链菜单 /
 * t.me、tg:// 站内路由 (TGLinkRouter) / 其余交系统浏览器兜底;
 * O-16 PC_02: 非白名单外部链接首次点击弹确认框 (白名单+确认框同 TGEntityActions 逻辑)。
 * R63 N-2: 实体支持扩至 11 类 — 增 spoiler (灰盖遮罩, 点击整体揭示)/mention (链接色无
 * 下划线, 同正文 PC_01 口径)/custom_emoji (webp 本体/webm 缩略图 ImageSpan 静态渲染,
 * tgs 动画/未落盘回退 emoji 原文)。spoiler 揭示为 caption 级整体 (Span 无独立点击,
 * 首次点击只揭示, 二次点击恢复链接行为)。
 * props: text (caption 纯文本), entities (媒体实体列表, 空数组默认, 父级漏传不报错),
 * selectMode (多选模式)。
 * 非 @Reusable: 无外部状态与播放器/进度监听, 无需生命周期钩子; caption 分段计算与
 * 缓存下沉 utils/CaptionSegments (buildCaptionSegments 模块级缓存, 文本/实体变化即失效)。
 */
import { TGMessageEntity, rs, TGEmojiLoader, EmojiCellState } from '@tgoh/core';
import { promptAction } from '@kit.ArkUI';
import { common } from '@kit.AbilityKit';
import { TGLinkRouter } from '@tgoh/core';
import { IntentRouter } from '@tgoh/core';
import { buildCaptionSegments, CaptionSegment } from '@tgoh/utils';
import { ExternalLinkMods } from '@tgoh/core';
import { toFileUri } from '@tgoh/utils';
import { hostOf } from '../../util/UrlUtil';

@ComponentV2
export struct TGCaptionText {

  @Param text: string = '';
  @Param entities: TGMessageEntity[] = [];
  /** 多选模式: 链接点击让位给行 onClick 切换选中 */
  @Param selectMode: boolean = false;
  /** R63 N-2: spoiler 揭示态 (caption 级整体) */
  @Local spoilerRevealed: boolean = false;
  /** R63 N-2: 自定义 emoji 已下载路径 (customEmojiId → path; 整体赋值触发刷新) */
  @Local emojiPaths: Map<string, string> = new Map<string, string>();
  /** R63 N-2: caption 自定义 emoji 加载器 (元数据批量拉取 + 下载缓存; 同 MessageBubble 模式) */
  private emojiLoader: TGEmojiLoader = new TGEmojiLoader((paths: Map<string, string>): void => {
    this.emojiPaths = paths;
  }, (): Map<string, string> => this.emojiPaths);

  aboutToAppear(): void {
    this.loadCaptionEmojis();
  }

  /** R63 N-2: 换 caption (编辑消息/父组件换消息) → 重置揭示态并按新实体集拉取自定义 emoji */
  @Monitor('text', 'entities')
  onCaptionChanged(): void {
    this.spoilerRevealed = false;
    this.loadCaptionEmojis();
  }

  /** 收集当前 caption 的自定义 emoji id 并批量拉取 (元数据+下载; 同 id 幂等) */
  private loadCaptionEmojis(): void {
    const ids: string[] = [];
    const seen: Set<string> = new Set<string>();
    for (const seg of buildCaptionSegments(this.text, this.entities)) {
      if (seg.customEmojiId.length > 0 && !seen.has(seg.customEmojiId)) {
        seen.add(seg.customEmojiId);
        ids.push(seg.customEmojiId);
      }
    }
    this.emojiLoader.loadCustomEmojiIds(ids);
  }

  /** R63 N-2: caption 是否含遮盖中的 spoiler 段 (onCaptionClick 揭示优先判定) */
  private hasCoveredSpoiler(): boolean {
    if (this.spoilerRevealed) return false;
    for (const seg of buildCaptionSegments(this.text, this.entities)) {
      if (seg.spoiler) return true;
    }
    return false;
  }

  /** R63 N-2: 该段是否处于遮盖中 (段级 spoiler 标记 + caption 级揭示态) */
  private spoilerCovered(seg: CaptionSegment): boolean {
    return seg.spoiler && !this.spoilerRevealed;
  }

  /** R63 N-2: 自定义 emoji 段行内渲染状态 (仅 emoji 段调用) */
  private captionEmojiState(seg: CaptionSegment): EmojiCellState {
    return this.emojiLoader.cellStateById(seg.customEmojiId, this.emojiPaths);
  }

  build() {
    if (this.text.length > 0) {
      // caption 富文本: 有实体 → 按实体分段渲染 (粗/斜/下划线/删除线/代码/链接/剧透/提及/
      // 自定义 emoji); 无实体 → 纯文本
      if (this.entities.length > 0) {
        Text() {
          ForEach(buildCaptionSegments(this.text, this.entities), (seg: CaptionSegment, idx: number) => {
            // R63 N-2: 自定义 emoji 段 — webp 本体/webm 缩略图已落盘且非 tgs → ImageSpan
            // 静态图; tgs 动画/未落盘 → 回退 emoji 原文 Span (行内基线一致)
            if (seg.customEmojiId.length > 0 && this.emojiPaths.get(seg.customEmojiId) !== undefined
              && this.captionEmojiState(seg).format !== 'tgs') {
              ImageSpan(toFileUri(this.emojiPaths.get(seg.customEmojiId) as string))
                .width(16)
                .height(16)
                .verticalAlign(ImageSpanAlignment.CENTER)
                .margin({ left: 1, right: 1 })
            } else {
              Span(seg.text)
                // F11 (R48 A04 N1): 渲染链逐属性叠加; 字体色裁决 (互斥): 遮盖中 spoiler 灰盖
                // > mention 链接色 > code 次级色 > 链接色 > 正文色; 装饰线 (单类型):
                // strike > underline > 链接下划线 (排除 code/mention 段)
                .fontColor(this.spoilerCovered(seg) ? $r('app.color.pc_text_hint')
                  : (seg.mention ? $r('app.color.pc_accent')
                    : (seg.code ? $r('app.color.pc_text_secondary')
                      : (seg.link.length > 0 ? $r('app.color.pc_accent') : $r('app.color.pc_text')))))
                .fontWeight(seg.bold ? FontWeight.Bold : FontWeight.Normal)
                .fontStyle(seg.italic ? FontStyle.Italic : FontStyle.Normal)
                .fontFamily(seg.code ? 'HarmonyOS Sans Mono' : 'HarmonyOS Sans')
                .decoration(seg.strike ? { type: TextDecorationType.LineThrough }
                  : (seg.underline ? { type: TextDecorationType.Underline }
                    : (seg.link.length > 0 && !seg.code && !seg.mention ? { type: TextDecorationType.Underline } : { type: TextDecorationType.None })))
            }
          }, (seg: CaptionSegment, idx: number) => String(idx) + (seg.customEmojiId.length > 0 ? 'e' : 't'))
        }
        .fontSize(14)
        .lineHeight(20)
        .margin({ top: 4 })
        // 链接点击: 单个直接打开, 多个弹选择菜单 (ArkUI Span 不支持独立点击);
        // R63 N-2: 遮盖中 spoiler 优先整体揭示 (首次点击不开链接)
        .onClick(() => {
          this.onCaptionClick();
        })
      } else {
        Text(this.text)
          .fontSize(14)
          .fontColor($r('app.color.pc_text'))
          .margin({ top: 4 })
      }
    }
  }

  /** 收集 caption 内全部链接 (去重) */
  private captionLinks(): string[] {
    const links: string[] = [];
    const seen: Set<string> = new Set<string>();
    for (const s of buildCaptionSegments(this.text, this.entities)) {
      if (s.link.length > 0 && !seen.has(s.link)) {
        seen.add(s.link);
        links.push(s.link);
      }
    }
    return links;
  }

  /** caption 点击: 遮盖中 spoiler 优先整体揭示; 单个链接直接打开; 多个弹选择菜单 (ArkUI Span 不支持独立点击) */
  private onCaptionClick(): void {
    if (this.selectMode) return;   // 多选模式: 链接点击让位给切换选中
    // R63 N-2: 遮盖中的剧透 — 首次点击只揭示 (tdesktop 同款"点击显示"), 不开链接
    if (this.hasCoveredSpoiler()) {
      this.spoilerRevealed = true;
      return;
    }
    const links = this.captionLinks();
    if (links.length === 0) return;
    if (links.length === 1) {
      this.openUrl(links[0]);
      return;
    }
    // 多链接: 弹选择菜单分页 (showActionMenu buttons 为 6 元组上限, 第 7 个及以后链接
    // 经「更多」翻页可达, 不静默截断; 递归翻页同 TGEntityActions.showEntityMenu 模式)
    this.showLinksMenu(links, 0);
  }

  /** 链接菜单按钮 (超长截断) */
  private captionLinkBtn(u: string): promptAction.Button {
    return { text: u.length > 30 ? u.substring(0, 30) + '…' : u, color: $r('app.color.pc_text') };
  }

  /** 链接选择菜单分页 (showActionMenu buttons 为 6 元组上限: 每页 5 个链接 + 「更多」递归翻页,
   *  恒不超限; 点「更多」翻到下一页继续列链接, 同 TGEntityActions.showEntityMenu 模式,
   *  第 7 个及以后链接不再静默不可达) */
  private showLinksMenu(links: string[], start: number): void {
    const total = links.length;
    const pageEnd = Math.min(start + 5, total);
    const page = links.slice(start, pageEnd);
    // 末页仅 1 项: 直接打开, 不弹单行菜单
    if (page.length === 1 && pageEnd === total) {
      this.openUrl(page[0]);
      return;
    }
    const buttons: promptAction.Button[] = [];
    for (const u of page) {
      buttons.push(this.captionLinkBtn(u));
    }
    const hasMore = pageEnd < total;
    if (hasMore) {
      buttons.push({ text: rs('caption_more', '更多 (' + (total - pageEnd) + ')', total - pageEnd), color: $r('app.color.pc_text') });
    }
    // showActionMenu buttons 为 6 元组 (5 项 + 更多, 恒不超限)
    const openBtns: [promptAction.Button, promptAction.Button?, promptAction.Button?, promptAction.Button?, promptAction.Button?, promptAction.Button?] = [
      buttons[0],
      buttons.length > 1 ? buttons[1] : undefined,
      buttons.length > 2 ? buttons[2] : undefined,
      buttons.length > 3 ? buttons[3] : undefined,
      buttons.length > 4 ? buttons[4] : undefined,
      buttons.length > 5 ? buttons[5] : undefined
    ];
    this.getUIContext().getPromptAction().showActionMenu({ title: rs('caption_pick_link', '选择要打开的链接'), buttons: openBtns })
      .then((sel: promptAction.ActionMenuSuccessResponse) => {
        if (sel.index < 0 || sel.index >= buttons.length) return;
        if (hasMore && sel.index === page.length) {
          this.showLinksMenu(links, pageEnd);   // 点「更多」: 递归翻到下一页
          return;
        }
        const u = page[sel.index];
        if (u !== undefined) {
          this.openUrl(u);   // 确认流程与单链一致: hostOf/isWhitelistedHost + showDialog 确认 + openBrowser
        }
      }).catch(() => {});
  }

  /** 打开链接。t.me/tg:// 站内链接应用内路由跳转; 其余交系统浏览器 (同 MessageBubble.openUrl)。
   *  O-16 PC_02: 非白名单外部链接首次点击弹确认框 (白名单+确认框复用共享 UrlUtil.hostOf/isWhitelistedHost 同款), 确认后浏览器打开 */
  private openUrl(url: string): void {
    if (url.length === 0) return;
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      let uri = url;
      // 裸域名补 https (TDLib url 实体可能不带协议); mailto:/tel: 等带协议前缀直通
      if (uri.indexOf('://') < 0 && !uri.startsWith('mailto:') && !uri.startsWith('tel:')) {
        uri = 'https://' + uri;
      }
      // 普通 http(s) 用 openLink (系统默认应用打开, 不弹选择器); mailto:/tel: 保持 startAbility
      const openBrowser = (): void => {
        IntentRouter.getInstance().route(uri, { context: ctx, from: 'bubble' }).catch(() => {});
      };
      // O-16 PC_02: 白名单域名 (t.me/telegram.me/telegram.org/telegra.ph/graph.org/fragment.com
      // 含子域) 直开不弹框; 其余 http(s) 弹确认框 (确认后仅浏览器直开 —— 站内链接均白名单,
      // 不经过此分支; mailto:/tel:/tg:// 无 http 主机名, 天然跳过)
      const host: string = hostOf(uri);
      if (host.length > 0 && !TGCaptionText.isWhitelistedHost(host)) {
        this.confirmExternal(uri, openBrowser);
        return;
      }
      TGLinkRouter.open(uri, ctx).then((handled: boolean) => {
        if (!handled) {
          // 站内链接 (t.me/tg://) 解析失败: toast 提示而非静默跳浏览器; 普通链接照常浏览器
          if (TGLinkRouter.isTelegramLink(uri)) {
            this.getUIContext().getPromptAction().showToast({ message: rs('open_chat_internal_failed', '无法在应用内打开该会话') });
          } else {
            openBrowser();
          }
        }
      }).catch(() => {
        openBrowser();
      });
    } catch (e) {
      // 无浏览器时静默
    }
  }

  /** 非白名单外部链接确认框 (确认后浏览器打开)。O-16 PC_02: 同 TGEntityActions.confirmExternal 同款。
   *  Ctrl 跳过: 点击瞬间读 ExternalLinkMods.ctrlDown (ShortcutManager 按键跟踪维护, 失焦复位),
   *  Ctrl+点击直开不弹框 (tdesktop Ctrl+Click 语义, P1-100) */
  private confirmExternal(uri: string, openBrowser: () => void): void {
    if (ExternalLinkMods.ctrlDown) {
      openBrowser();
      return;
    }
    this.getUIContext().getPromptAction().showDialog({
      title: rs('entity_open_ext_link', '打开外部链接?'),
      message: uri,
      buttons: [
        { text: rs('cancel', '取消'), color: $r('app.color.pc_text') },
        { text: rs('open_btn', '打开'), color: $r('app.color.pc_accent') }
      ]
    }).then((r: promptAction.ShowDialogSuccessResponse) => {
      if (r.index === 1) {
        openBrowser();
      }
    }).catch(() => {});
  }

  /** 外部链接白名单 (同 TGEntityActions.isWhitelistedHost: telegram.org / t.me / telegram.me /
   *  telegra.ph / graph.org / fragment.com, 含子域; P1-100 补全 3 个官方域名) */
  private static isWhitelistedHost(host: string): boolean {
    const h = host.toLowerCase();
    return h === 't.me' || h.endsWith('.t.me') ||
      h === 'telegram.me' || h.endsWith('.telegram.me') ||
      h === 'telegram.org' || h.endsWith('.telegram.org') ||
      h === 'telegra.ph' || h.endsWith('.telegra.ph') ||
      h === 'graph.org' || h.endsWith('.graph.org') ||
      h === 'fragment.com' || h.endsWith('.fragment.com');
  }
}

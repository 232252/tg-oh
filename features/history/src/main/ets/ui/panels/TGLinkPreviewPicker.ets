/**
 * 链接预览候选弹层 (R30-17-5 二期: tdesktop showLinkSelector 完整形态 — 弹层列表选择)
 *
 * 候选 URL 列表 + 缩略图 + 当前项高亮 + 点击切换。
 * - 渲染位置: Composer 输入区预览卡上方 (流式面板, 与上传进度列表同族; 展开时把输入行推下)
 * - 数据源: urls = 候选 URL 集 (extractPreviewUrls 去重去尾标点); previews = 已加载预览缓存
 *   (URL → webPage)。getLinkPreview 频率受限 (tl:14588 "Do not call this function too often"),
 *   弹层不预取全量候选 — 每次切换加载一条积累一条, 已见过的链接带缩略图/标题, 未加载的纯 URL 行
 * - 当前项高亮 (pc_hover 背景 + ✓); 点击非当前项 → onPick(url) (父级 loadLinkPreview 切换,
 *   与预览卡链接行行内循环切换同链路 — 双入口状态同步); 点击当前项/✕ → 仅关闭
 * - R34-17-5 三期: 失败候选 (failed 集; getLinkPreview 404/网络失败) 行次文本显示"无预览"提示,
 *   点击该行 → onPick 重试 (父级解除失败标记再加载); 失败标记随候选集裁剪/全清生命周期
 * - i18n: 文案走资源 (rs fallback 中文), 与 TGWebPagePreview 同款
 */
import { TGWebPage, rs } from '@tgoh/core';
import { toFileUri } from '@tgoh/utils';

@ComponentV2
export struct TGLinkPreviewPicker {
  /** 候选 URL 列表 (extractPreviewUrls 结果, 去重去尾标点) */
  @Param urls: string[] = [];
  /** 当前已选预览 URL (高亮行; 与预览卡 webPage.url 同源, 父级 @State 驱动) */
  @Param currentUrl: string = '';
  /** 已加载预览缓存 (URL → webPage; 空 = 该候选尚未加载过, 行内仅 URL 无图) */
  @Param previews: Map<string, TGWebPage> = new Map();
  /** R34-17-5 三期: 加载失败候选集 (getLinkPreview 404/网络失败; 行次文本"无预览"提示,
   *  点击行 → onPick 重试; 与 previews 互斥 — 失败候选无缓存条目) */
  @Param failed: Set<string> = new Set();
  /** 选中候选回调 (父级: 关闭弹层 + loadLinkPreview 切换) */
  @Param onPick: (url: string) => void = () => {};
  /** 关闭回调 (✕ / 点当前项) */
  @Param onClose: () => void = () => {};

  /** 是否当前高亮项 (build 内禁局部变量 → 方法取用) */
  private isCurrent(url: string): boolean {
    return url === this.currentUrl;
  }

  /** 候选预览缓存查询 (同上; 空 = 未加载过) */
  private previewOf(url: string): TGWebPage | undefined {
    return this.previews.get(url);
  }

  /** 候选是否加载失败 (失败集查询; build 内禁局部变量 → 方法取用) */
  private isFailed(url: string): boolean {
    return this.failed.has(url);
  }

  /** 行缩略图源: 缓存预览本地大图优先, 空回退 minithumb data URI (同 TGWebPagePreview.thumbSrc);
   *  无缓存/无图返回空串 (行内渲染空占位块) */
  private rowThumb(preview: TGWebPage | undefined): string {
    if (preview === undefined) return '';
    if (preview.thumbPath.length > 0) {
      return toFileUri(preview.thumbPath);
    }
    const mini: string = preview.minithumb ?? '';
    if (mini.length > 0) {
      // minithumb 为 TDLib minithumbnail.data 裸 base64, 需拼 data URI; 已带 data: 前缀则原样使用
      return mini.startsWith('data:') ? mini : 'data:image/jpeg;base64,' + mini;
    }
    return '';
  }

  /** 行主文本: 缓存预览标题优先, 否则 URL (tdesktop 选择器行 标题+链接 同款) */
  private rowTitle(preview: TGWebPage | undefined, url: string): string {
    if (preview !== undefined && preview.title.length > 0) return preview.title;
    return url;
  }

  /** 行次文本: 失败候选 → "无预览"提示 (R34-17-5 三期); 否则仅当主文本为标题时展示 URL
   *  (主文本即 URL 时不重复渲染) */
  private rowSubtitle(preview: TGWebPage | undefined, url: string): string {
    if (this.isFailed(url)) return rs('webpreview_picker_failed', '无预览');
    if (preview !== undefined && preview.title.length > 0) return url;
    return '';
  }

  build() {
    Column() {
      // 头部: 标题 + ✕ (选中切换/关闭后由父级整体卸载)
      Row() {
        Text(rs('webpreview_picker_title', '选择预览链接'))
          .fontSize(12)
          .fontColor($r('app.color.pc_text'))
          .fontWeight(FontWeight.Medium)
          .layoutWeight(1)
        Text('✕')
          .fontSize(12)
          .fontColor($r('app.color.pc_text_hint'))
          .width(22)
          .height(22)
          .textAlign(TextAlign.Center)
          .onClick(() => { this.onClose(); })
          .accessibilityText(rs('webpreview_picker_close', '关闭链接选择器'))
      }
      .width('100%')
      .margin({ bottom: 4 })

      // 候选列表 (行: 缩略图/占位块 + 标题/URL + 当前项 ✓; 上限高度内滚动, 防长文本把输入区推出可视区)
      Scroll() {
        Column() {
          ForEach(this.urls, (url: string) => {
            Row() {
              // 缩略图 (未加载过该候选 → 空占位块, 同预览卡无图即纯文本行语义)
              if (this.rowThumb(this.previewOf(url)).length > 0) {
                Image(this.rowThumb(this.previewOf(url)))
                  .objectFit(ImageFit.Cover)
                  .borderRadius(4)
                  .width(30)
                  .height(30)
                  // sourceSize: 官方语义 — 解码分辨率上限, 内存按解码尺寸计; 链接预览缩略图按显示 2x 解码
                  .sourceSize({ width: 60, height: 60 })
              } else {
                Row()
                  .width(30)
                  .height(30)
                  .borderRadius(4)
                  .backgroundColor($r('app.color.pc_hover'))
              }
              Column() {
                Text(this.rowTitle(this.previewOf(url), url))
                  .fontSize(12)
                  .fontColor(this.isCurrent(url) ? $r('app.color.pc_accent') : $r('app.color.pc_text'))
                  .fontWeight(this.isCurrent(url) ? FontWeight.Medium : FontWeight.Regular)
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                if (this.rowSubtitle(this.previewOf(url), url).length > 0) {
                  Text(this.rowSubtitle(this.previewOf(url), url))
                    .fontSize(11)
                    .fontColor($r('app.color.pc_text_hint'))
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                }
              }
              .layoutWeight(1)
              .alignItems(HorizontalAlign.Start)
              .margin({ left: 8 })
              if (this.isCurrent(url)) {
                Text('✓')
                  .fontSize(13)
                  .fontColor($r('app.color.pc_accent'))
                  .margin({ left: 6 })
              }
            }
            .width('100%')
            .padding({ left: 6, right: 6, top: 5, bottom: 5 })
            .borderRadius(6)
            .backgroundColor(this.isCurrent(url) ? $r('app.color.pc_hover') : Color.Transparent)
            .onClick(() => {
              // 非当前项 → 切换预览; 当前项 → 仅关闭 (tdesktop 选择器同款: 点已选项收起)
              if (this.isCurrent(url)) {
                this.onClose();
              } else {
                this.onPick(url);
              }
            })
            .accessibilityText(url
              + (this.isCurrent(url) ? ' ' + rs('webpreview_picker_current', '当前预览') : '')
              + (this.isFailed(url) ? ' ' + rs('webpreview_picker_failed', '无预览') : ''))
          }, (url: string) => url)
        }
        .width('100%')
      }
      .width('100%')
      .constraintSize({ maxHeight: 168 })
      .scrollBar(BarState.Off)
    }
    .width('100%')
    .padding(8)
    .borderRadius(8)
    .backgroundColor($r('app.color.pc_input_bg'))
    .border({ width: 1, color: $r('app.color.pc_divider') })
    .margin({ bottom: 6 })
  }
}

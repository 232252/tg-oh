import { ReactionTab } from './ReactionDataSource';
import { TGEmojiLoader, EmojiCellState, rs } from '@tgoh/core';
import { TextSegment } from '@tgoh/core';
import { StickerAnimView } from './StickerAnimView';
import { toFileUri } from '@tgoh/utils';

/**
 * 反应者列表多反应 tab 栏 (消息聚合 reactions 分组; 仅 1 个反应时隐藏, 保持原单反应形态)
 * 纯 props + 回调: tabItems/activeTabKey/onSelect (切换保留分页状态由父面板负责);
 * 自定义表情 tab (customEmojiId 非空, emoji 恒空串) 以 customEmojiId 为选中/点击键,
 * 贴纸经父面板共享 TGEmojiLoader 渲染 (仿 MessageBubble EmojiCell: tgs 动画 / webp/webm 缩略图)
 */
@ComponentV2
export struct ReactionTabs {
  @Param tabItems: ReactionTab[] = [];
  /** 当前选中 tab 键 (emoji tab → emoji 字符; custom tab → customEmojiId) */
  @Param activeTabKey: string = '';
  @Param onSelect: (key: string) => void = () => {};
  /** 自定义表情贴纸已下载路径 (customEmojiId → path); 父面板整体赋值触发刷新 */
  @Param emojiPaths: Map<string, string> = new Map<string, string>();
  /** 自定义表情加载器 (父面板共享实例: 元数据拉取/下载缓存, 避免双实例重复请求) */
  @Param emojiLoader: TGEmojiLoader = new TGEmojiLoader((): void => {}, (): Map<string, string> => new Map<string, string>());

  /** tab 唯一键 (custom tab 的 emoji 恒空串不可作键, 以 customEmojiId 为身份) */
  private tabKey(t: ReactionTab): string {
    return t.customEmojiId.length > 0 ? t.customEmojiId : t.emoji;
  }

  /** 渲染状态解析用段 (cellState 仅取 customEmojiId, 复用加载器缓存) */
  private emojiSegOf(cid: string): TextSegment {
    return {
      text: '', bold: false, italic: false, code: false, strikethrough: false,
      underline: false, spoiler: false, isLink: false, url: '', isBlockquote: false,
      isCustomEmoji: true, customEmojiId: cid, kind: '', value: ''
    };
  }

  /** tab 自定义表情 (tgs → StickerAnimView 动画, webp 本体/webm 缩略图 → Image;
   *  拉取中/失败 👍 兜底; 仿 MessageBubble EmojiCell 渲染分支) */
  @Builder
  TabEmojiCell(es: EmojiCellState) {
    if (es.format === 'tgs' && es.fileId > 0) {
      StickerAnimView({
        fileId: es.fileId,
        mediaWidth: es.width,
        mediaHeight: es.height,
        displaySize: 18
      })
      .width(18)
      .height(18)
    } else if (es.path.length > 0) {
      Image(toFileUri(es.path))
        .width(18)
        .height(18)
        .objectFit(ImageFit.Contain)
        .sourceSize({ width: 36, height: 36 })
    } else {
      Text('👍')
        .fontSize(16)
    }
  }

  build() {
    // 多反应 tab 栏 (仅 1 个反应时隐藏, 保持原单反应形态)
    if (this.tabItems.length > 1) {
      Scroll() {
        Row({ space: 6 }) {
          ForEach(this.tabItems, (t: ReactionTab) => {
            Row() {
              if (t.customEmojiId.length > 0) {
                // 自定义表情 tab: 贴纸渲染 (cellState 渲染时按缓存解析, 下载完成整体赋值触发刷新)
                this.TabEmojiCell(this.emojiLoader.cellState(this.emojiSegOf(t.customEmojiId), this.emojiPaths))
              } else {
                Text(t.emoji)
                  .fontSize(16)
              }
              if (t.count > 0) {
                Text(String(t.count))
                  .fontSize(12)
                  .fontColor(this.tabKey(t) === this.activeTabKey ? Color.White : $r('app.color.pc_text_secondary'))
                  .margin({ left: 3 })
              }
            }
            .height(28)
            .padding({ left: 10, right: 10 })
            .borderRadius(14)
            .backgroundColor(this.tabKey(t) === this.activeTabKey ? $r('app.color.pc_accent') : $r('app.color.pc_hover'))
            .onClick(() => { this.onSelect(this.tabKey(t)); })
            .accessibilityText((t.customEmojiId.length > 0 ? rs('custom_emoji', '自定义表情') : t.emoji) + ' ' + rs('reaction', '反应'))
          }, (t: ReactionTab) => (t.customEmojiId.length > 0 ? 'c:' + t.customEmojiId : t.emoji))
        }
        .padding({ left: 16, right: 16, top: 8, bottom: 8 })
      }
      .scrollable(ScrollDirection.Horizontal)
      .scrollBar(BarState.Off)
      .width('100%')
    }
  }
}

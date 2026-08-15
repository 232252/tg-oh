import { TGDialog, TGMessage, rs } from '@tgoh/core';
import { PCAvatar } from '@tgoh/uicomponents';
import { formatClock } from '@tgoh/utils';
import { History } from '@tgoh/core';

/** 全局消息搜索结果 (含所属会话标题) */
export interface MsgHit {
  msg: TGMessage;
  chatTitle: string;
}

/** 命中词高亮分段 (query 命中段, ChatSearchResults.highlightParts 同款) */
interface HighlightPart {
  text: string;
  hit: boolean;
}

/** LazyForEach 数据源 (会话/消息两区共用; IDataSource/DataChangeListener 为 ArkUI 全局类型):
 *  update 内部做尾部追加检测 — loadMore 续页 (旧列表键序列是新列表前缀) → 逐条 onDataAdd
 *  增量追加, 免整表 onDataReloaded 丢滚动位置 (对齐 SearchOverlay FIX-05 / HistoryDataSource 约定);
 *  其余 (切词/清空/重排/同长度重载) → onDataReloaded 兜底 */
class OverlayListDS<T> implements IDataSource {
  private items: T[] = [];
  private listeners: DataChangeListener[] = [];
  /** 行键函数 (稳定 id; 追加前缀校验与 key 语义一致) */
  private keyFn: (item: T) => string;

  constructor(keyFn: (item: T) => string) {
    this.keyFn = keyFn;
  }

  totalCount(): number {
    return this.items.length;
  }

  getData(index: number): T {
    return this.items[index];
  }

  registerDataChangeListener(listener: DataChangeListener): void {
    // 重复注册去重 (if/else 重建窗口期 LazyForEach 可能对同一实例重复注册, 对齐 HistoryDataSource)
    if (this.listeners.indexOf(listener) >= 0) {
      return;
    }
    this.listeners.push(listener);
  }

  unregisterDataChangeListener(listener: DataChangeListener): void {
    const idx = this.listeners.indexOf(listener);
    if (idx >= 0) {
      this.listeners.splice(idx, 1);
    }
  }

  update(items: T[]): void {
    const old = this.items;
    // loadMore 续页: 旧列表键序列是新列表前缀 → 逐条 onDataAdd (免整表 reload 丢滚动位置)
    if (items.length > old.length && old.length > 0) {
      let prefixOk = true;
      for (let i = 0; i < old.length; i++) {
        if (this.keyFn(old[i]) !== this.keyFn(items[i])) {
          prefixOk = false;
          break;
        }
      }
      if (prefixOk) {
        this.items = items;
        for (const l of this.listeners) {
          for (let i = old.length; i < items.length; i++) {
            l.onDataAdd(i);
          }
        }
        return;
      }
    }
    this.items = items;
    for (const l of this.listeners) {
      l.onDataReloaded();
    }
  }
}

/**
 * 搜索结果浮层 (会话结果 + 消息结果分组, tdesktop 顶栏搜索下拉语义)
 * 三态: 搜索中 / 无结果 / 结果列表; 会话行经 onSelect 上抛由 SearchOverlay 跳转,
 * 消息行先上抛 onSelectMsg 收尾并跳转 (等其 promise 完成后), 再自持验证: 目标消息
 * 不在加载窗口时 toast「未找到该消息」(G04 遗留: 跳转失败原静默, open/jumpToMessage 全 catch 不 reject)
 * R38 FIX-06: Scroll>Column>ForEach 改 List(ListItemGroup)>LazyForEach 双区 — 长列表虚拟化只渲染
 * 可视区 (R37 FIX-20 P0 #2); 行键内嵌渲染字段 → 内容/词变化 → 键变 → 行重建
 */
@ComponentV2
export struct SearchResultOverlay {
  /** R38 FIX-06: 数据成员由普通成员改 @Param @Monitor — 父组件重渲染传新值时同步数据源
   *  (LazyForEach 键不变的行不随父组件刷新, R36 纪律: 动态行需显式 update 通知 + 键含渲染字段) */
  @Param results: TGDialog[] = [];
  @Param msgHits: MsgHit[] = [];
  @Param query: string = '';
  /** R52 X23: 键盘导航选中行索引 (父级 navIndex 镜像, 联合索引同父级: 前 results 段=会话,
   *  后 msgHits 段=消息; -1=未激活; 行键含选中态 → 游标移动 → 选中行重建高亮 (R36 纪律,
   *  同父级帖子模式 navIndex===index 范式); 变化时滚动跟随见 onSelectedIndexChanged) */
  @Param selectedIndex: number = -1;
  /** 列表滚动控制器 (选中行滚动跟随: ListScroller.scrollToItemInGroup, DialogsScreen F11 同款) */
  private listScroller: ListScroller = new ListScroller();
  @Param searching: boolean = false;
  /** 窗口可用高度 (vp), 限制浮层高度防止矮窗口/分屏下底部出屏 */
  @Param winHeight: number = 720;
  @Param onSelect: (dlg: TGDialog) => void = () => {};
  @Param onSelectMsg: (hit: MsgHit) => Promise<void> = () => Promise.resolve();   // F09: async 化, 父级跳转完成后才验证
  /** 浮层销毁守卫: 销毁后在途跳转链回调不得再取 UIContext/弹 toast (点击结果后浮层即销毁, verifyJump 仍异步触发) */
  private disposed: boolean = false;

  /** LazyForEach 数据源 (会话/消息两区各一; 行键由键生成器内嵌渲染字段, 见 build) */
  private chatDs: OverlayListDS<TGDialog> = new OverlayListDS<TGDialog>((item: TGDialog) => String(item.id));
  private msgDs: OverlayListDS<MsgHit> = new OverlayListDS<MsgHit>((hit: MsgHit) =>
    String(hit.msg.dialogId) + '_' + String(hit.msg.id));

  aboutToAppear(): void {
    // R38 FIX-06: 数据源初始同步 (@Monitor 不触发于初始化, 对齐 PCDialogPickList; 后续变化由各 watcher 兜底)
    this.chatDs.update(this.results);
    this.msgDs.update(this.msgHits);
  }

  /** R38 FIX-06: 数据源同步 — update 通知 LazyForEach 重算键, 键含渲染字段 → 变化行重建 */
  @Monitor('results')
  private onResultsChanged(): void {
    this.chatDs.update(this.results);
  }

  @Monitor('msgHits')
  private onMsgHitsChanged(): void {
    this.msgDs.update(this.msgHits);
  }

  @Monitor('query')
  private onQueryChanged(): void {
    // query 影响消息行命中词高亮分段 → 键变 → 行重建 (会话行不含 query 渲染, 仅刷消息区)
    this.msgDs.update(this.msgHits);
  }

  /** R52 X23: 选中行滚动跟随 (键盘导航把目标行滚入视野, 跨区/超可视区时)。
   *  List 平铺索引按「ListItemGroup 整体占 1 槽」计 (官方 ts-container-list.md:58,
   *  组内项不参与 List 索引), 组内行必须用 ListScroller.scrollToItemInGroup
   *  (API 11+, 官方 List 文档; DialogsScreen F11 scrollToSelected 同款); 组内下标
   *  = 1 + 行序 (0 为组内分区头 ListItem 占位, 与 DialogsScreen pin+1 同约定,
   *  ±1 需真机验证)。
   *  延迟 50ms: @Monitor 触发于父组件重渲染期, List 布局/行重建尚未完成, 立即滚动
   *  目标组/行可能未挂载 (DialogsScreen 同款 setTimeout, G04 存活守卫) */
  @Monitor('selectedIndex')
  private onSelectedIndexChanged(): void {
    const idx = this.selectedIndex;
    const total = this.results.length + this.msgHits.length;
    if (idx < 0 || total === 0 || idx >= total) return;
    setTimeout(() => {
      if (this.disposed) return;   // 浮层已销毁: 不再滚动已卸载 List
      try {
        if (idx < this.results.length) {
          // 会话组为组 0 (results 非空时必有会话组)
          this.listScroller.scrollToItemInGroup(0, 1 + idx, true);
        } else {
          // 消息组: 会话组存在时在其后 (组 1), 否则组 0
          const g: number = this.results.length > 0 ? 1 : 0;
          this.listScroller.scrollToItemInGroup(g, 1 + (idx - this.results.length), true);
        }
      } catch (e) {
        // 滚动失败 (组未挂载/索引越界): 静默, 高亮不受影响
      }
    }, 50) as number;
  }

  aboutToDisappear(): void {
    this.disposed = true;
  }

  /** 消息预览文本: 长文本命中词超出前窗口时围绕命中位置截取 (R42 A4 — 原硬截前 40 字符,
   *  中后段命中 → 预览不含命中词 → 首命中高亮不可见; 现保证预览必含命中词, 对齐
   *  ChatSearchResults R41 D5 语义「结果显示关键词命中上下文/高亮」) */
  private msgPreview(m: TGMessage): string {
    if (m.text.length > 0) return this.snippetAroundHit(m.text, 40);
    if (m.mediaCaption.length > 0) return rs('placeholder_image', '[图]') + ' ' + m.mediaCaption;
    if (m.mediaFileName.length > 0) return rs('placeholder_file', '[文件]') + ' ' + m.mediaFileName;
    return rs('placeholder_media', '[媒体]');
  }

  /** 命中上下文截取 (ChatSearchResults.snippetAroundHit 同款复制, R42 A4): 无命中/命中在
   *  前窗口内 → 保持原截前逻辑 (零行为变化); 命中超窗 → 窗口左移至命中位置 (命中前保留约
   *  半窗上下文, 前文优先), 命中词必完整含于窗口 (超长关键词右扩窗口兜底) */
  private snippetAroundHit(text: string, maxLen: number): string {
    const q: string = this.query.trim();
    if (q.length === 0) {
      return text.length > maxLen ? text.substring(0, maxLen) + '…' : text;
    }
    if (text.length <= maxLen) {
      return text;
    }
    const idx: number = text.toLowerCase().indexOf(q.toLowerCase());
    if (idx < 0 || idx + q.length <= maxLen) {
      return text.substring(0, maxLen) + '…';
    }
    let start: number = idx - Math.floor(maxLen / 2);
    if (start < 0) start = 0;
    let end: number = start + maxLen;
    if (end < idx + q.length) end = idx + q.length;
    if (end > text.length) {
      end = text.length;
      start = end - maxLen;
      if (start < 0) start = 0;
    }
    return (start > 0 ? '…' : '') + text.substring(start, end) + (end < text.length ? '…' : '');
  }

  /** 命中词高亮分段 (大小写不敏感, 首个命中; PC_35 D29 全局消息行命中词高亮)。
   *  R42 A4: msgPreview 已保证命中词必在预览内 → 此处 indexOf 必然命中 → 高亮必然可见 */
  private previewParts(hit: MsgHit): HighlightPart[] {
    const preview = this.msgPreview(hit.msg);
    const q = this.query.trim();
    if (q.length === 0) {
      return [{ text: preview, hit: false }];
    }
    const idx = preview.toLowerCase().indexOf(q.toLowerCase());
    if (idx < 0) {
      return [{ text: preview, hit: false }];
    }
    const parts: HighlightPart[] = [];
    if (idx > 0) parts.push({ text: preview.substring(0, idx), hit: false });
    parts.push({ text: preview.substring(idx, idx + q.length), hit: true });
    if (idx + q.length < preview.length) {
      parts.push({ text: preview.substring(idx + q.length), hit: false });
    }
    return parts;
  }

  /** 结果浮层高度 (会话+消息): 按实际行高计数 (会话 44 / 消息 48 + 分组标题 ~28/组), 防估算偏大留白。
   *  分组标题仅在有对应结果时渲染 → 按实际分组数计 (单区结果时 +28 而非恒 +56, R53 P3) */
  private overlayHeight(): number {
    const chats = this.results.length > 3 ? 3 : this.results.length;
    const msgs = this.msgHits.length > 3 ? 3 : this.msgHits.length;
    const groups: number = (this.results.length > 0 ? 1 : 0) + (this.msgHits.length > 0 ? 1 : 0);
    return chats * 44 + msgs * 48 + groups * 28 + 8;
  }

  /** 消息结果点击: 先上抛父级收尾并跳转 (历史/收起/打开会话), 等跳转 promise 完成后自持验证失败反馈。
   *  F09: 原双跳转 (父级 void 回调跳一次 + verifyJump 再跳一次, 靠 open 在途去重兜底) 改串行 —
   *  父级 selectMsg 改 async 返回跳转 promise, 验证只查不跳, 消除重复 open/jumpToMessage。 */
  private onMsgClick(hit: MsgHit): void {
    this.onSelectMsg(hit).then(() => {
      if (this.disposed) return;   // 浮层已销毁: 放弃验证
      this.verifyJump(hit);
    });
  }

  /** 跳转结果验证: 目标消息不在加载窗口 (已删除/会话不可达/网络失败) → toast (G04 PC_18/19/20 遗留)。
   *  F09: 跳转已由父级 selectMsg 完成 (onMsgClick 串行等待), 此处只验证不再重复跳转。 */
  private async verifyJump(hit: MsgHit): Promise<void> {
    if (this.disposed) return;   // 浮层已销毁: 不再取 UIContext/弹 toast
    const dlgId = History.getInstance().getDialogId();
    if (dlgId === 0) return;   // 无会话上下文, 放弃验证
    // 竞态守卫: 验证期间用户已切会话/点了其他结果 → 放弃, 防误 toast
    if (History.getInstance().getDialogId() !== hit.msg.dialogId) return;
    const found: boolean = History.getInstance().getMessages().some((m: TGMessage): boolean => m.id === hit.msg.id);
    if (!found) {
      // 鸿蒙 API: getPromptAction().showToast — 跳转失败轻提示 (目标消息不在加载窗口:
      // 已删除/会话不可达/网络失败; 无返回值, 官方语义)
      this.getUIContext().getPromptAction().showToast({ message: rs('message_not_found', '未找到该消息') });
    }
  }

  build() {
    Column() {
      if (this.searching) {
        Text(rs('searching', '搜索中…'))
          .fontSize(13)
          .fontColor($r('app.color.pc_text_hint'))
          .padding(16)
      } else if (this.results.length === 0 && this.msgHits.length === 0) {
        Text(rs('no_results', '无结果'))
          .fontSize(13)
          .fontColor($r('app.color.pc_text_hint'))
          .padding(16)
      } else {
        // R38 FIX-06: Scroll>Column>ForEach 改 List — 官方懒加载容器 (Scroll 不虚拟化);
        // 分区用 ListItemGroup (官方多 LazyForEach 推荐形态, 对齐 DialogsScreen 会话列表),
        // 分组标题为组内 ListItem, 行高/样式零变化
        // R52 X23: scroller 绑定 ListScroller — 键盘导航滚动跟随 (scrollToItemInGroup 见
        // onSelectedIndexChanged; 官方 List 构造参数 scroller, DialogsScreen 同款)
        List({ scroller: this.listScroller }) {
          // 会话结果
          if (this.results.length > 0) {
            ListItemGroup() {
              ListItem() {
                Text(rs('unit_chat', '会话'))
                  .fontSize(11)
                  .fontColor($r('app.color.pc_text_hint'))
                  .width('100%')
                  .padding({ left: 14, top: 8, bottom: 4 })
              }
              LazyForEach(this.chatDs, (item: TGDialog, index: number) => {
                ListItem() {
                  Row() {
                    PCAvatar({ dialogId: item.id, title: item.title, avatarSize: 36 })
                    Text(item.title)
                      .fontSize(14)
                      .fontColor($r('app.color.pc_text'))
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                      .layoutWeight(1)
                      .margin({ left: 8 })
                  }
                  .width('100%')
                  .height(44)
                  .padding({ left: 12, right: 12 })
                  // R52 X23: 键盘导航选中高亮 (selectedIndex 含于行键 → 游标移动时选中行重建, 帖子模式同款)
                  .backgroundColor(this.selectedIndex === index ? $r('app.color.pc_hover') : Color.Transparent)
                  .onClick(() => {
                    this.onSelect(item);
                  })
                  // R39 FIX-09: 可点行无障碍文案 (复用 unit_chat key, 对齐 SearchOverlay 6 处风格)
                  .accessibilityText(rs('unit_chat', '会话') + ' ' + item.title)
                }
              }, (item: TGDialog, index: number) => {
                // R38 FIX-06: 行键 = 会话 id + 标题 — 标题变化 → 键变 → 行重建; 同 id 行复用防错位
                // R52 X23: 键含选中态 → 游标移动时选中行重建 (R36 纪律, 帖子模式同款)
                return String(item.id) + '_' + item.title + '_' + String(this.selectedIndex === index);
              })
            }
          }
          // 消息结果 (tdesktop: 消息高亮片段)
          if (this.msgHits.length > 0) {
            ListItemGroup() {
              ListItem() {
                Text(rs('message_hint', '消息'))
                  .fontSize(11)
                  .fontColor($r('app.color.pc_text_hint'))
                  .width('100%')
                  .padding({ left: 14, top: 8, bottom: 4 })
              }
              LazyForEach(this.msgDs, (hit: MsgHit, index: number) => {
                ListItem() {
                  Row() {
                    Column() {
                      Row() {
                        Text(hit.chatTitle.length > 0 ? hit.chatTitle : rs('unit_chat', '会话'))
                          .fontSize(11)
                          .fontColor($r('app.color.pc_accent'))
                          .maxLines(1)
                          .textOverflow({ overflow: TextOverflow.Ellipsis })
                        Blank()
                        Text(formatClock(hit.msg.date))
                          .fontSize(10)
                          .fontColor($r('app.color.pc_text_hint'))
                      }
                      .width('100%')
                      Text() {
                        ForEach(this.previewParts(hit), (p: HighlightPart) => {
                          Span(p.text)
                            .fontColor(p.hit ? $r('app.color.pc_accent') : $r('app.color.pc_text'))
                            .fontWeight(p.hit ? FontWeight.Medium : FontWeight.Normal)
                        }, (p: HighlightPart) => p.text + String(p.hit))
                      }
                      .fontSize(13)
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                      .width('100%')
                      .margin({ top: 2 })
                    }
                    .layoutWeight(1)
                    .alignItems(HorizontalAlign.Start)
                  }
                  .width('100%')
                  .height(48)
                  .padding({ left: 14, right: 12 })
                  // R52 X23: 键盘导航选中高亮 (联合索引: 消息段起始 = results.length; 键含选中态 → 行重建)
                  .backgroundColor(this.selectedIndex === this.results.length + index
                    ? $r('app.color.pc_hover') : Color.Transparent)
                  .onClick(() => {
                    this.onMsgClick(hit);
                  })
                  // R39 FIX-09: 可点行无障碍文案 (复用 message_hint/unit_chat key, 与可见行内容一致)
                  .accessibilityText(rs('message_hint', '消息') + ' ' + (hit.chatTitle.length > 0
                    ? hit.chatTitle : rs('unit_chat', '会话')) + ' ' + formatClock(hit.msg.date)
                    + ' ' + this.msgPreview(hit.msg))
                }
              }, (hit: MsgHit, index: number) => {
                // R38 FIX-06: 行键 = dialogId_msgId (跨会话 msg id 会重复, 前缀防错位) + 渲染字段
                // (会话标题 + 日期 + 预览三段 + 高亮词) — 内容/词变化 → 键变 → 行重建
                // R52 X23: 键含选中态 → 游标移动时选中行重建 (R36 纪律, 帖子模式同款)
                return String(hit.msg.dialogId) + '_' + String(hit.msg.id) + '_' + hit.chatTitle
                  + '_' + String(hit.msg.date) + '_' + hit.msg.text + '_' + hit.msg.mediaCaption
                  + '_' + hit.msg.mediaFileName + '_' + this.query
                  + '_' + String(this.selectedIndex === this.results.length + index);
              })
            }
          }
        }
        .width('100%')
        .height(Math.min(this.overlayHeight(), this.winHeight - 70))
        .scrollBar(BarState.Off)
        .cachedCount(8)   // R38 FIX-06: 可视区前后缓冲 (官方长列表最佳实践, 对齐 SearchOverlay FIX-05)
      }
    }
    .width('100%')
  }
}

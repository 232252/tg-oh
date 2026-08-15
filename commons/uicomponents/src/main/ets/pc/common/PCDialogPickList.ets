import { TGDialog, rs } from '@tgoh/core';
import { PCAvatar } from './PCAvatar';
import { PCDialogDataSource } from '@tgoh/utils';

/**
 * 会话选择列表骨架 (ForwardPanel/SharePickPanel 共用)
 * 搜索框(150ms 防抖) + 过滤 + LazyForEach 会话列表 (千会话只渲染可视区);
 * 搜索无结果时显示空态提示 (tdesktop 行为);
 * 内部持有搜索态/悬停态与过滤数据源, 行内容由父组件 rowBuilder 提供
 * (箭头函数包装父组件 @Builder, 可访问父状态: 勾选标记/定时标记),
 * 点击行回调 onPick; 父组件随 Dialogs 变化更新 dialogs prop。
 */
@ComponentV2
export struct PCDialogPickList {

  /** 全量会话列表 (父组件持有并订阅 Dialogs 刷新) */
  @Param dialogs: TGDialog[] = [];
  /** 行点击回调 (父组件决定勾选/直接发送) */
  @Param onPick: (d: TGDialog) => void = (d: TGDialog) => {};
  /** 会话行分隔线 (SharePickPanel 原有行间线, ForwardPanel 无) */
  @Param showDivider: boolean = false;
  /** 滚动条显隐策略 (SharePickPanel 原 Off, ForwardPanel 原 Auto) */
  @Param scrollBarMode: BarState = BarState.Auto;
  /** 行内容 (父组件 @Builder 包装的箭头函数; 默认头像+标题行) */
  @BuilderParam rowBuilder: (d: TGDialog) => void = this.defaultRow;
  /** 过滤结果走数据源 (原 ForEach 全量渲染, 千会话面板卡顿) */
  private filteredDs: PCDialogDataSource<TGDialog> = new PCDialogDataSource<TGDialog>();
  /** 搜索防抖定时器 id (-1=无挂起; 合并连续输入, 避免每键全量重过滤) */
  private debounceTimer: number = -1;
  /** 搜索无结果空态 (doFilter 维护; @State 驱动空态提示渲染) */
  @Local filterEmpty: boolean = false;
  @Local searchQuery: string = '';
  /** 悬停行 id (-1=无; 组件级单例布尔会导致悬停一行全部高亮) */
  @Local hoveredId: number = -1;

  aboutToAppear(): void {
    // 初始值同步 (@Monitor 不触发于初始化; 列表晚到由 onDialogsChange 兜底)
    this.doFilter();
  }

  aboutToDisappear(): void {
    // 组件销毁前清理挂起防抖定时器: 回调在不可见组件上执行过滤/改 @State 属无效渲染
    if (this.debounceTimer !== -1) {
      clearTimeout(this.debounceTimer);
      this.debounceTimer = -1;
    }
  }

  /** dialogs 变化时保持过滤条件重过滤 (列表不瞬闪回全量; V2 @Monitor 驱动 —
   *  原 V1 @Watch 迁移残留为无装饰器普通方法, 异步回填后列表恒空, 已补) */
  @Monitor('dialogs')
  onDialogsChange(): void {
    // 挂起的搜索防抖作废: searchQuery 已同步最新输入, 直接用新 dialogs 过滤
    if (this.debounceTimer !== -1) {
      clearTimeout(this.debounceTimer);
      this.debounceTimer = -1;
    }
    this.doFilter();
  }

  private doFilter(): void {
    const q: string = this.searchQuery.trim().toLowerCase();
    if (q.length === 0) {
      // 查询为空: 直接透传原数组引用, 不过滤
      this.filteredDs.update(this.dialogs);
      this.filterEmpty = false;
      return;
    }
    const result: TGDialog[] = [];
    for (const d of this.dialogs) {
      if (d.title.toLowerCase().indexOf(q) >= 0) {
        result.push(d);
      }
    }
    this.filterEmpty = result.length === 0;
    this.filteredDs.update(result);
  }

  build() {
    Column() {
      // 搜索框
      TextInput({ placeholder: rs('search_chat_hint', '搜索会话'), text: this.searchQuery })
        .height(40)
        .fontSize(14)
        .borderRadius(8)
        .backgroundColor($r('app.color.pc_bg'))
        .margin({ left: 16, right: 16, top: 8, bottom: 8 })
        .onChange((v: string) => {
          // 搜索防抖 150ms: 连续输入时每键全量重过滤会反复重建千级列表
          // (40-entry-pc-ui-boxes.md); 先同步 @State 保证输入框回显, 过滤延后到
          // 定时器回调; setTimeout/clearTimeout 为全局定时器, 重复 set 前必须 clear
          this.searchQuery = v;
          if (this.debounceTimer !== -1) {
            clearTimeout(this.debounceTimer);
          }
          this.debounceTimer = setTimeout(() => {
            this.debounceTimer = -1;
            this.doFilter();
          }, 150);
        })

      // 会话列表 (LazyForEach 懒加载, 千会话面板不卡)
      if (this.filterEmpty) {
        // 搜索无结果空态 (tdesktop 有提示; 无提示时空白列表易误判为未加载)
        Column() {
          // Text/Column 基础容器; 文案走 rs 兜底, 资源条目后续统一补充
          Text(rs('search_no_results', '没有找到相关会话'))
            .fontSize(14)
            .fontColor($r('app.color.pc_text_hint'))
        }
        .width('100%')
        .layoutWeight(1)
        .justifyContent(FlexAlign.Center)
      } else {
        List() {
          LazyForEach(this.filteredDs, (d: TGDialog) => {
            ListItem() {
              // 悬停高亮包在行槽外 (行内容由父组件渲染, 悬停态骨架统一持有)
              Column() {
                this.rowBuilder(d)
              }
              .width('100%')
              .backgroundColor(this.hoveredId === d.id ? $r('app.color.pc_hover') : Color.Transparent)
              .onHover((h: boolean) => { this.hoveredId = h ? d.id : -1; })
              .animation({ duration: 120, curve: Curve.EaseOut })
            }
            .onClick(() => { this.onPick(d); })
          }, (d: TGDialog) => String(d.id))
        }
        .width('100%')
        .layoutWeight(1)
        .scrollBar(this.scrollBarMode)
        // 行分隔线 startMargin 66 = 行 padding 16 + 头像 40 + 文本 margin 10 (与 SharePickPanel 行/默认行文本起点对齐)
        .divider(this.showDivider ? { strokeWidth: 0.5, color: $r('app.color.pc_divider'), startMargin: 66 } : null)
      }
    }
    .width('100%')
  }

  /** 默认行 (头像 + 标题; 父组件不传 rowBuilder 时兜底; 头像 40 使标题起点 66 与分隔线 startMargin 对齐) */
  @Builder
  defaultRow(d: TGDialog) {
    Row() {
      PCAvatar({ dialogId: d.id, title: d.title, avatarSize: 40 })
      Column() {
        Text(d.title)
          .fontSize(14)
          .fontColor($r('app.color.pc_text'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .layoutWeight(1)
      .margin({ left: 10 })
      .alignItems(HorizontalAlign.Start)
    }
    .width('100%')
    .height(52)
    .padding({ left: 16, right: 16 })
  }
}

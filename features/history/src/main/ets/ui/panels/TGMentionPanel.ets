import { TGUser } from '@tgoh/core';
import { avatarColor } from '@tgoh/uicomponents';

/** 提及成员列表数据源 (R38 FIX-10: LazyForEach 只渲染可视区, 大群成员列表可能数百上千条;
 *  数据由父组件经 @Prop 透传, @Watch 回调同步整表 (onDataReloaded)) */
class MentionDataSource implements IDataSource {
  private items: TGUser[] = [];
  private listeners: DataChangeListener[] = [];

  totalCount(): number {
    return this.items.length;
  }

  getData(index: number): TGUser {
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

  /** 整表同步 (父组件更新 members 时由 @Watch 调用; onDataReloaded 仅重建可视区行) */
  update(items: TGUser[]): void {
    this.items = items;
    for (const l of this.listeners) {
      l.onDataReloaded();
    }
  }
}

/**
 * @提及成员浮层 (从 Composer 抽出)
 * 输入 @ 弹成员列表, 点击替换; 纯展示, 过滤逻辑与插入由 Composer 持有。
 *
 * - members: 过滤后的成员列表 (@Prop 单向同步: 父组件更新时触发 @Watch 同步 LazyForEach 数据源,
 *   替代原 ForEach 依赖全量重渲染 — 刷新时机与原先一致, 数据渲染改惰性)
 * - onPick: 点击成员回调 (Composer 负责替换文本)
 */
@ComponentV2
export struct TGMentionPanel {
  @Param members: TGUser[] = [];
  @Param onPick: (u: TGUser) => void = () => {};

  /** 成员 LazyForEach 数据源 */
  private ds: MentionDataSource = new MentionDataSource();

  aboutToAppear(): void {
    // 首次挂载不触发 @Watch, 手动同步初值
    this.ds.update(this.members);
  }

  /** @Watch: 父组件更新 members 时同步数据源 (LazyForEach 行渲染由数据源通知驱动) */
  @Monitor('members')
  private syncMembers(): void {
    this.ds.update(this.members);
  }

  /** 名字首字母 (群成员无名字时回退 '?', 参照 avatarColor 兜底思路) */
  private nameLetter(u: TGUser): string {
    const nm = (u.firstName + ' ' + u.lastName).trim();
    // codePointAt 取完整码点, 防 emoji 等代理对名字 charAt(0) 截半 (参照 TGMediaInfoCard.contactFirstChar)
    return nm.length > 0 ? String.fromCodePoint(nm.codePointAt(0) ?? 0x3F) : '?';
  }

  build() {
    Column() {
      List() {
        LazyForEach(this.ds, (u: TGUser) => {
          ListItem() {
            Row() {
              Text(this.nameLetter(u))
                .width(28)
                .height(28)
                .fontSize(12)
                .fontColor(Color.White)
                .textAlign(TextAlign.Center)
                .backgroundColor(avatarColor(u.id))
                .borderRadius(14)
              Text((u.firstName + ' ' + u.lastName).trim())
                .fontSize(13)
                .fontColor($r('app.color.pc_text'))
                .layoutWeight(1)
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .margin({ left: 8 })
              // '@username' 列已移除: Composer.loadMentionMembers 只回填 firstName
              // (getUserName 缓存), username 恒为 '' → 原列为死 UI (上游回填后可恢复)
            }
            .width('100%')
            .height(40)
            .padding({ left: 10, right: 10 })
            .onClick(() => { this.onPick(u); })
          }
        }, (u: TGUser) => String(u.id))
      }
      .width('100%')
      .height(Math.min(220, this.members.length * 40))
      .scrollBar(BarState.Off)
    }
    // 固定宽度 (同族浮层惯例: TGSuggestPanelBody 180/200, TGInlineBotPanel 320):
    // 缺省宽度时 List width('100%') 会解析为父 Stack 全屏宽 → 面板拉伸到整屏宽,
    // position x:12 会把右边框/阴影挤出屏幕右缘 (裁切/圆角不对称)
    .width(280)
    .backgroundColor($r('app.color.pc_header'))
    .borderRadius(10)
    .shadow({ radius: 16, color: $r('app.color.pc_shadow'), offsetY: 4 })
    .border({ width: 1, color: $r('app.color.pc_divider') })
    .position({ x: 12, y: -Math.min(220, this.members.length * 40) - 6 })
  }
}

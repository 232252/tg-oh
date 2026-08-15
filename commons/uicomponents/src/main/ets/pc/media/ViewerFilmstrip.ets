import { toFileUri } from '@tgoh/utils';
import { image } from '@kit.ImageKit';

/** 胶片条 LazyForEach 数据源 (R44 A2: R29 FIX-A4 原计划「胶片条 LazyForEach」落地 —
 *  相册媒体列表虚拟化, 只渲染可视区+缓存窗, 长会话数百条不再整表构建 ListItem;
 *  移自 MediaViewer.ets L48-84, R64-1c) */
class FilmstripDataSource implements IDataSource {
  private items: string[] = [];
  private listeners: DataChangeListener[] = [];

  totalCount(): number {
    return this.items.length;
  }

  getData(index: number): string {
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

  /** 整表替换 (aboutToAppear 随 paths 快照; 查看器会话内 paths 恒定, 无增量更新) */
  update(items: string[]): void {
    this.items = items;
    for (const l of this.listeners) {
      l.onDataReloaded();
    }
  }
}

/**
 * PC 风媒体查看器 — 底部胶片导航条 (从 MediaViewer.ets 移出, R64-1c)
 * 来源: MediaViewer.ets L2142-2179 (filmstripThumb) + L2670-2704 (容器/List) + L1438-1445 (滚入视野)
 * - 06-4 GroupThumbs 语义: 逐项缩略图横条, 点击跳转, 当前项白框高亮 (2vp 边框)
 * - 缩略图数据仍在父组件解析 (ensureFilmThumbs: 照片=导航路径本身, 视频=消息缩略图
 *   thumbFileId 或 AVImageGenerator 抽帧兜底; 缓存 filmThumbPaths/filmThumbPms), 本组件
 *   经 thumbPath/thumbPm 函数 @Param 按索引取用 — 父组件 filmTick++ 触发重建 → 新闭包
 *   → 本组件重渲 (胶片缓存版本号同范式), 新缩略图就位即显示
 * - 容器 HitTestMode.Transparent (逐字保留): 空白区点击穿透, 单项 click 正常消费
 * - 导航后当前项滚入视野: @Monitor('curIndex') 触发 (原父组件 applyNav 内同步调用,
 *   @Param 下行后等价 — curIndex 每次 applyNav 必变, 触发时机一致)
 */
@ComponentV2
export struct ViewerFilmstrip {

  /** 媒体导航列表 (与父组件 paths 同引用; aboutToAppear 快照入数据源) */
  @Param paths: string[] = [];
  /** 媒体导航列表每项对应的消息 id (LazyForEach 稳定 key: 优先消息 id, 契约 §2.1.D 禁 index) */
  @Param msgIds: number[] = [];
  /** 当前项索引 (白框高亮 + 点击跳转判定; 变更触发滚入视野) */
  @Param curIndex: number = 0;
  /** 胶片缓存版本号 (父组件 filmTick: 缩略图落缓存后自增 → 闭包重传 → 本组件重渲) */
  @Param filmTick: number = 0;
  /** 缩略图路径取用 (父组件 filmThumbPath 闭包, 无则空串 → 深色占位) */
  @Param thumbPath: (idx: number) => string = (idx: number): string => '';
  /** 缩略图 PixelMap 取用 (父组件 filmThumbPm 闭包, 无则 undefined → 路径/占位) */
  @Param thumbPm: (idx: number) => image.PixelMap | undefined = (idx: number): image.PixelMap | undefined => undefined;
  /** 点击跳转 (父组件 jumpTo: 与 ←/→ 导航同一 applyNav 链路, 目标即当前项/越界跳过) */
  @Param onJump: (idx: number) => void = (idx: number): void => {};

  /** 胶片条横向滚动控制器 (List.scrollToIndex 导航后当前项滚入视野) */
  private filmScroller: Scroller = new Scroller();
  /** 胶片条 LazyForEach 数据源 (R44 A2: paths 快照镜像, 虚拟化只渲染可视区) */
  private filmDs: FilmstripDataSource = new FilmstripDataSource();

  /** 挂载即随 paths 快照数据源 (查看器会话内 paths 恒定, 仅整表替换) */
  aboutToAppear(): void {
    this.filmDs.update(this.paths);
  }

  /** 06-4 胶片条: 导航后当前项滚入视野 (List.scrollToIndex 平滑滚动; 未就绪忽略)。
   *  原父组件 applyNav 内同步调用 (L1438-1445), 拆分后 curIndex 经 @Param 下行,
   *  @Monitor 触发时机一致 */
  @Monitor('curIndex')
  private onCurIndexChanged(): void {
    try {
      this.filmScroller.scrollToIndex(this.curIndex, true);
    } catch (e) {
      // List 未挂载/滚动中异常忽略 (下一帧导航或滚动再校准)
    }
  }

  /** 06-4 胶片条单项 (缩略图 64×40 + 当前项白框高亮; 点击跳转)。
   *  图片来源: 照片=本地路径, 视频=消息缩略图路径或抽帧 PixelMap; 未就绪深色占位。
   *  build 内禁局部变量, 路径/PixelMap 经函数 @Param 取用 (与 imgInfoRow 入参同款纪律) */
  @Builder
  filmstripThumb(idx: number) {
    Stack() {
      if (this.thumbPm(idx) !== undefined) {
        Image(this.thumbPm(idx) as image.PixelMap)
          .width(64)
          .height(40)
          .borderRadius(4)
          .objectFit(ImageFit.Cover)
      } else if (this.thumbPath(idx).length > 0) {
        Image(toFileUri(this.thumbPath(idx)))
          .width(64)
          .height(40)
          .borderRadius(4)
          .objectFit(ImageFit.Cover)
          // sourceSize: 官方语义 — 解码分辨率上限 (胶片缩略图显示 64×40, 320 上限防整图解码内存浪费; 同 PCAvatar 口径)
          .sourceSize({ width: 320, height: 320 })
      } else {
        Column()
          .width(64)
          .height(40)
          .borderRadius(4)
          .backgroundColor('#33000000')
      }
    }
    .width(68)
    .height(46)
    // Stack 无 justifyContent 属性 (居中语义= alignContent), 缩略图默认居中
    .alignContent(Alignment.Center)
    .border({ width: this.curIndex === idx ? 2 : 0, color: Color.White })
    .borderRadius(6)
    .onClick(() => {
      this.onJump(idx);
    })
  }

  build() {
    // 06-4: 底部胶片导航条 (GroupThumbs 语义: 逐项缩略图横条, 点击跳转, 当前项白框高亮;
    // 多张且非文档模式显示 (父组件调用点 if 守卫); 与左右箭头/N of M 计数并存 — tdesktop 同款交互。
    // 容器 HitTestMode.Transparent: 空白区点击穿透, 单项 click 正常消费;
    // 位置贴底边, 短窗口下与视频进度条底缘可能轻微交叠 (真机评审项);
    // R52 P2: 图片信息行 (imgInfoRow) 与 caption 在胶片条可见时已上移避让 (90.5%/84%), 不再交叠
    Column() {
      // listDirection 是 List 属性非构造参数 (ListOptions 无此字段), 走 1842 链式
      List({ space: 6, scroller: this.filmScroller }) {
        LazyForEach(this.filmDs, (p: string, idx: number) => {
          ListItem() {
            this.filmstripThumb(idx)
          }
        }, (p: string, idx: number): string =>
          // 稳定 key: 优先消息 id (REFERENCE §3.6 胶片条 key=messageId); 无消息上下文
          // 回落本地路径 (TDLib 内容寻址路径唯一)。原 p+'_'+idx 含 index, 违反契约
          // §2.1.D「禁止 index」(msgIds 与 paths 平行, 查看器会话内恒定)
          (idx >= 0 && idx < this.msgIds.length && this.msgIds[idx] > 0)
            ? 'msg_' + this.msgIds[idx] : p)
      }
      .width('100%')
      .height(46)
      .listDirection(Axis.Horizontal)
      .scrollBar(BarState.Off)
    }
    .width('80%')
    .height(56)
    .justifyContent(FlexAlign.Center)
    .padding({ top: 3, bottom: 3 })
    .backgroundColor($r('app.color.pc_overlay'))
    .borderRadius(28)
    .position({ x: '50%', y: '96.5%' })
    .translate({ x: '-50%', y: '-50%' })
    .hitTestBehavior(HitTestMode.Transparent)
  }
}

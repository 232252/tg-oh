import { ThemeManager, ThemeMetrics, avatarColor, avatarColorByName } from '../theme/Theme';
import { toFileUri } from '@tgoh/utils';
import { AvatarLoader } from '@tgoh/core';
import { image } from '@kit.ImageKit';   // 静态头像解码缓存 PixelMap 渲染 (AvatarLoader pmCache 小图档)

/**
 * 视频头像组件
 * profile_photo.has_animation 为真时播放 MPEG4 静音循环动画, 静态图/首字母兜底。
 * 滚出视口自动暂停/回视口恢复 (onVisibleAreaChange), 销毁另由 aboutToDisappear 兜底暂停。
 * 普通 @ComponentV2 (非 @ReusableV2) — 不进任何复用池, aboutToReuse 族回调不触发;
 *   换资源/父树复用场景全部走销毁重建 (LazyForEach 键变; V2 会话行由 TGDialogRow 换 key 强制重建),
 *   重建后 aboutToAppear 重跑, 闩锁同步与播放复位天然生效 (见 TGDialogRow)。
 *
 * - name: 显示名 (首字母兜底)
 * - uri: 静态头像路径 (动画未就绪时兜底)
 * - videoUri: 本地 MPEG4 路径 (空=纯静态)
 * - seed: 确定性底色种子 (id 哈希; 0=按 name 哈希)
 * - avatarSize: 直径 (vp)
 * - showOnline: 在线绿点
 * - onTap: 点击回调
 */
@ComponentV2
export struct TGVAvatar {
  @Param name: string = '';
  @Param uri: string = '';
  @Param videoUri: string = '';
  @Param seed: number = 0;
  @Param avatarSize: number = ThemeMetrics.AVATAR_M;
  @Param showOnline: boolean = false;
  @Param onTap: () => void = () => {};

  private videoCtrl: VideoController = new VideoController();
  /** 静态图加载失败 → 首字母兜底 (V2 @Local 才触发重渲染) */
  @Local fallback: boolean = false;
  /** 视频文件缺失/损坏 → 回落静态图/首字母 */
  @Local videoFailed: boolean = false;
  /** 上次渲染的 uri (普通字段, 无需响应式; uri 变化时清 fallback 闩锁, 防复用/回填后仍卡首字母) */
  private lastUri: string = '';
  /** 上次渲染的 videoUri (videoUri 变化时清 videoFailed 闩锁, 复用后新视频可重新尝试播放) */
  private lastVideoUri: string = '';
  /** 静态头像解码缓存命中的 PixelMap (AvatarLoader.pmCache 小图档, seed 键 = 会话/用户 id):
   *  命中直接渲染免磁盘解码 — 原 Image(sourceSize) 每帧按路径重解码是列表滚动卡顿来源 (遗留 25);
   *  undefined = 未命中/未启用 (seed<=0 或 uri 未就绪), 走路径解码/首字母 */
  @Local cachedPm: image.PixelMap | undefined = undefined;
  /** 解码回填守卫 (uri 变化/新查询发起后, 旧解码结果丢弃, 防旧照片迟到覆盖新头像) */
  private cacheSeq: number = 0;

  /** uri 变化 (换头像 / photoUrl 回填) → 摘除旧解码结果并重新查/回填缓存:
   *  换头像时 AvatarLoader.invalidate(chatId) 已清共享解码缓存, 本地 @Local cachedPm 若不清
   *  会继续渲染旧照片 (photo 版本变必失效); fallback 闩锁同步复位 (对齐 aboutToAppear 挂载期闩锁) */
  @Monitor('uri')
  onUriChange(): void {
    this.fallback = false;
    this.cachedPm = undefined;
    this.queryCache();
  }

  aboutToAppear(): void {
    // uri/videoUri 挂载期同步闩锁 (V1 build 顶层不允许普通语句; 组件存活期间 V1 普通属性
    // 不随父组件重渲染更新; 本组件不进复用池, 换资源场景由销毁重建覆盖 — 重建后此处重跑清闩锁,
    // 即 R52-F076 闩锁同步的唯一生效路径 (原 aboutToReuse 版本为死代码, R53 已删))
    if (this.uri !== this.lastUri) {
      this.lastUri = this.uri;
      this.fallback = false;
    }
    if (this.videoUri !== this.lastVideoUri) {
      this.lastVideoUri = this.videoUri;
      this.videoFailed = false;
    }
    this.queryCache();
  }

  /** 静态头像解码缓存查询+回填 (AvatarLoader pmCache; seed<=0 无 id 语义, 跳过保持路径解码):
   *  命中直接渲染 (getPm, 同步); 未命中且 uri 就绪 → ensurePm 后台解码入缓存 (解码尺寸 = 显示 2x,
   *  同 PCAvatar R61), 完成后按 cacheSeq 校验回填 (uri 已变则丢弃, 防旧照片迟到覆盖) */
  private queryCache(): void {
    if (this.seed <= 0) return;
    const pm = AvatarLoader.getInstance().getPm(this.seed);
    if (pm !== undefined) {
      this.cachedPm = pm;
      return;
    }
    if (this.uri.length === 0) return;
    const seq = ++this.cacheSeq;
    // vp2px: 解码尺寸单位为 px (显示 vp 转 px 后 ×2, @3x 密度下避免发虚, 同 PCAvatar decodeLimitPx)
    const sizePx: number = this.getUIContext().vp2px(this.avatarSize) * 2;
    AvatarLoader.getInstance().ensurePm(this.seed, this.uri, sizePx).then((pm2: image.PixelMap | undefined) => {
      if (seq !== this.cacheSeq) return;   // uri 已变/新查询已发起: 丢弃旧解码结果
      if (pm2 !== undefined) {
        this.cachedPm = pm2;
      }
    });
  }

  aboutToDisappear(): void {
    try {
      this.videoCtrl.pause();
    } catch (e) {
      // 静默
    }
  }

  /** 视野切换 (R52-F076 P2): 滚出视口暂停解码 — LazyForEach 滑出视口仅进 cachedCount 缓存,
   *  组件不销毁 (aboutToDisappear 不触发), autoPlay+loop 会持续解码; 回视口恢复播放。
   *  已知取舍 (R53): Video 无播放位置记忆, 回视口 start() 从头重播, 滑出/滑回时头像动画
   *  短暂重启 — 循环视频时长极短, 影响轻微, 登记接受现状 */
  private onVisChanged(isVisible: boolean): void {
    try {
      if (isVisible) {
        this.videoCtrl.start();
      } else {
        this.videoCtrl.pause();
      }
    } catch (e) {
      // 播放器未就绪/已销毁时忽略 (未准备完成调用 start/pause 抛错)
    }
  }

  /** 首字母 (代理对安全: emoji 开头的名字不截断半个字符) */
  private initial(): string {
    if (this.name.length <= 0) return '?';
    const cp = this.name.codePointAt(0);
    if (cp === undefined) return '?';
    return String.fromCodePoint(cp).toUpperCase();
  }

  private hasVideo(): boolean {
    // videoFailed 置位后回落静态图/首字母 (TDLib 文件过期/下载中断常见)
    return this.videoUri.length > 0 && !this.videoFailed;
  }

  build() {
    Stack({ alignContent: Alignment.BottomEnd }) {
      if (this.hasVideo()) {
        // 视频头像: MPEG4 静音循环, 圆形裁剪 (照 StickerBubble 播放写法)。
        // 文档 UI-TDLIB-REBUILD §7.7: 小文件 complete 后 fdSrc 播放 — videoUri 来自
        // AvatarLoader 下载完成 (DialogsScreen 仅 complete 后下发), 等价 fdSrc, 不喂空洞路径。
        Video({ src: toFileUri(this.videoUri), controller: this.videoCtrl })
          .width(this.avatarSize)
          .height(this.avatarSize)
          .borderRadius(this.avatarSize / 2)
          .objectFit(ImageFit.Cover)
          // Transparent: 自身响应但不拦截兄弟节点, 防原生 Video 层吞掉会话行点击 (controls(false) 无交互需求)
          .hitTestBehavior(HitTestMode.Transparent)
          .controls(false)
          .autoPlay(true)
          .loop(true)
          .muted(true)
          // R52-F076 P2 + X31 核实: 视野检测 — cachedCount 缓存行不销毁, 靠 onVisibleAreaChange 停播防离屏持续解码;
          // 来源: harmonyos-docs zh-cn/application-dev/reference/apis-arkui/arkui-ts/ts-universal-component-visible-area-change-event.md
          //       + ui/arkts-manage-components-visibility.md (资源按需加载与释放章节)
          // 参数语义: 首个参数官方为 isExpanding (可见比例与上次回调比变大=true/变小=false, 非绝对可见性);
          //   单阈值 [0.0] 下跨越 0.0 的瞬间方向即可见性切换 (0.9997→0 为 false, 0→0.0001 为 true),
          //   与"是否可见"等价, 命名沿用仓内 GifGrid 同款 isVisible; 官方示例同款用法: !isExpanding 视为即将不可见
          // 行为要点: 挂载后首帧按初始可见比例与阈值比较即回调一次 (接近阈值即触发) — 预渲染不可见项收到 false
          //   → pause, autoPlay 兜底覆盖个别版本不回调初始态的兼容不确定性 (首帧可见即播, 无漏播回归);
          // 仅算自身节点相对祖先裁剪面积 (到 window 边界), 不算兄弟遮挡/Stack Z序/旋转/窗口遮挡 (官方注意项);
          // 边界 0/1 按 0.001 舍入; 每帧检测可见比例, 官方指南提示应少注册 — 仅视频头像分支注册
          // (静态头像走 Image/Text 分支不注册); 回调内仅做轻量暂停/恢复 (官方最佳实践: 避免耗时操作)
          .onVisibleAreaChange([0.0], (isVisible: boolean, currentRatio: number) => {
            this.onVisChanged(isVisible);
          })
          .onError(() => {
            // 本地文件缺失/损坏 → 回落静态图/首字母
            this.videoFailed = true;
          })
      } else if (this.uri.length > 0 && (!this.fallback || this.cachedPm !== undefined)) {
        // 静态头像: 解码缓存命中 (cachedPm) → 直接渲染 PixelMap, 零磁盘 IO (滚动不重解码);
        // 未命中 → 路径解码 (sourceSize 2x), ensurePm 后台补位后回填;
        // fallback 闩锁只挡「路径解码失败」: 已命中的缓存 PixelMap 必须仍渲染 —
        // 否则 Image(path) 瞬态失败 (下载中/截断) 后解码晚到, 首字母会永久顶替新头像 (同 TGAvatar F18)
        Image(this.cachedPm !== undefined ? this.cachedPm : toFileUri(this.uri))
          // 按显示尺寸 2x 解码 (高 DPI 清晰且避免头像原图整张进内存, 与 TGAvatar/PCAvatar 同款)
          // sourceSize: 官方语义 — 解码分辨率上限, 内存按解码尺寸计, 官方建议按显示尺寸 2x;
          // 仅对路径/资源源生效, 已解码 PixelMap 不受影响 (同 TGAvatar F18)
          .sourceSize({ width: this.avatarSize * 2, height: this.avatarSize * 2 })
          .width(this.avatarSize)
          .height(this.avatarSize)
          .borderRadius(this.avatarSize / 2)
          .objectFit(ImageFit.Cover)
          .onError(() => {
            this.fallback = true;
          })
      } else {
        Text(this.initial())
          .fontSize(this.avatarSize * 0.42)
          .fontWeight(FontWeight.Medium)
          .fontColor(ThemeManager.instance.colors.textOnColor)
          .textAlign(TextAlign.Center)
          .width(this.avatarSize)
          .height(this.avatarSize)
          .borderRadius(this.avatarSize / 2)
          .backgroundColor(this.seed !== 0 ? avatarColor(this.seed) : avatarColorByName(this.name))
      }
      if (this.showOnline) {
        // R33-W3: Circle().fill 标注 @since 26 (compatible 22 真机不渲染) → 等轴 Ellipse 兼容 (fill/stroke since 7, 渲染等价)
        Ellipse()
          .width(this.avatarSize * 0.24)
          .height(this.avatarSize * 0.24)
          .fill(ThemeManager.instance.colors.online)
          .stroke(ThemeManager.instance.colors.background)
          .strokeWidth(2)
          .margin({ right: this.avatarSize * 0.02, bottom: this.avatarSize * 0.02 })
      }
    }
    .width(this.avatarSize)
    .height(this.avatarSize)
    .clip(true)
    .onClick(() => this.onTap())
  }
}

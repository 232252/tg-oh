import { ThemeManager, ThemeMetrics, avatarColor, avatarColorByName } from '../theme/Theme';
import { toFileUri } from '@tgoh/utils';
import { ImageDecodeCache } from '@tgoh/core';
import { image } from '@kit.ImageKit'; // F18 16.4 图片解码 LRU: cachedPm 承载 fileId→PixelMap 命中的解码结果

/**
 * 头像组件 (@ReusableV2, 会话/用户通用)
 * - 有图: Image 加载 (失败回退首字母)
 * - 无图: 首字母 + 确定性色块 (Telegram 8 色 id 哈希, 同 id 恒同色)
 * - 可选在线绿点 (私聊)
 * - F18 16.4: 可选 fileId (TDLib 内容寻址缓存键) 接入 ImageDecodeCache — 命中直接渲染
 *   PixelMap, 免会话列表滚动时每次 sourceSize 解码磁盘头像; fileId<=0 保持原路径解码
 *   行为不变 (调用方未持有 fileId 的场景零影响)
 * 修复: uri 为 TDLib local.path 绝对路径, Image 直接加载会 GetAsset failed 回退首字母
 *   (会话列表头像全灰的根因; 与 PCAvatar 一致用 toFileUri 转换)。
 */
@ComponentV2
@ReusableV2
export struct TGAvatar {
  /** 显示名 (首字母/占位) */
  @Param @Require name: string = '';
  /** 头像资源 (http/资源路径; 空则首字母) */
  @Param uri: string = '';
  /** TDLib 文件 id (F18 解码缓存键; 0=不启用缓存, 保持路径解码) */
  @Param fileId: number = 0;
  /** 确定性底色种子 (id 哈希; 0=按 name 哈希) */
  @Param seed: number = 0;
  /** 直径 (vp) */
  @Param avatarSize: number = ThemeMetrics.AVATAR_M;
  /** 是否显示在线绿点 */
  @Param showOnline: boolean = false;
  /** 点击回调 */
  @Event onTap: () => void = () => {};

  /** 图片加载失败 → 首字母兜底 (V2 下必须 @Local 才触发重渲染; 复用期自动重置) */
  @Local fallback: boolean = false;
  /** 头像按压反馈 (PCIconButton 同款 pressed+onTouch+scale, 全树无 ripple 先例) */
  @Local pressed: boolean = false;
  /** F18: 解码缓存命中 PixelMap (undefined=未命中/未启用, 走路径渲染) */
  @Local cachedPm: image.PixelMap | undefined = undefined;
  /** 解码回填守卫 (换 uri/复用后旧 decode 结果丢弃) */
  private cacheSeq: number = 0;

  /** uri 变化 → 清图片失败闩锁 (复用/photoUrl 异步回填后仍显示首字母的根因: fallback 未随新 uri 复位);
   *  F18: 同步摘除旧缓存图并按新 uri 重新查询/回填解码缓存 */
  @Monitor('uri')
  onUriChange(): void {
    this.fallback = false;
    this.cachedPm = undefined;
    this.cacheSeq++;
    this.tryCache();
  }

  aboutToAppear(): void {
    // F18: 首次挂载 @Monitor 不触发, 需主动查一次缓存 (fileId<=0 内部直接跳过)
    this.tryCache();
  }

  aboutToReuse(): void {
    // 契约 §2.1.D: @ReusableV2 行组件 aboutToReuse 全量重置全部 @Local —
    // fallback (上行失败闩锁) 与 pressed (按压残留) 不复位会随复用串到新行:
    // 同 uri 复用不触发 @Monitor('uri'), 旧失败闩锁会永久顶替新头像首字母;
    // F18: 同时重查解码缓存, 避免滚动复用同头像会话时退回每次 sourceSize 解码
    this.fallback = false;
    this.pressed = false;
    this.cachedPm = undefined;
    this.tryCache();
  }

  /** F18: 解码缓存查询+回填 (fileId>0 且 uri 就绪时启用): 命中直接渲染, 未命中异步
   *  decode (解码尺寸 = 显示 2x, 与旧 sourceSize 预算一致) 后回填; 失败不缓存维持路径 */
  private async tryCache(): Promise<void> {
    const fid = this.fileId;
    if (fid <= 0 || this.uri.length === 0) return;
    const seq = ++this.cacheSeq;
    const cache = ImageDecodeCache.getInstance();
    const hit = cache.get(fid);
    if (hit !== undefined) {
      this.cachedPm = hit;
      return;
    }
    const pm = await cache.decode(this.uri, fid, this.avatarSize);
    if (seq !== this.cacheSeq) return;   // 已换 uri/复用: 丢弃旧解码结果
    this.cachedPm = pm;
  }

  /** 渲染图源: 缓存命中 → PixelMap (免解码); 未命中 → 本地路径 (toFileUri 规范 URI) */
  private imageSrc(): image.PixelMap | string {
    return this.cachedPm !== undefined ? this.cachedPm : toFileUri(this.uri);
  }

  /** 首字母 (代理对安全: emoji 开头的名字不截断半个字符) */
  private initial(): string {
    if (this.name.length <= 0) return '?';
    const cp = this.name.codePointAt(0);
    if (cp === undefined) return '?';
    return String.fromCodePoint(cp).toUpperCase();
  }

  build() {
    Stack({ alignContent: Alignment.BottomEnd }) {
      if (this.uri.length > 0 && (!this.fallback || this.cachedPm !== undefined)) {
        // Image: 官方语义 — src 需规范 URI (本地 path 经 toFileUri 转换, kit-arkui.md §3.2);
        // onError: 加载失败回调 — 陷阱: 无 onError 时失败 Image 尺寸归 0 塌缩 (kit-arkui.md §3.2)
        // F18: 图源优先缓存 PixelMap (imageSrc; sourceSize 仅对路径/资源源生效, PixelMap 已解码不受影响)
        // fallback 闩锁只应挡「路径解码失败」: 已命中的缓存 PixelMap 必须仍渲染 —
        // 否则 Image(path) 瞬态失败 (下载中/截断) 后缓存解码晚到, 首字母会永久顶替新头像
        Image(this.imageSrc())
          // 按显示尺寸 2x 解码 (高 DPI 清晰且避免头像原图整张进内存, 与 PCAvatar 同款)
          // sourceSize: 官方语义 — 解码分辨率上限, 内存按解码尺寸计, 官方建议按显示尺寸 2x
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
    // 头像按压反馈 (scale 仅视觉, 不占布局/不拦截手势)
    .onTouch((e: TouchEvent) => {
      this.pressed = e.type === TouchType.Down;
    })
    .scale(this.pressed ? { x: 0.92, y: 0.92 } : { x: 1, y: 1 })
    .animation({ duration: 120, curve: Curve.EaseOut })
    .onClick(() => this.onTap())
  }
}

import { AvatarLoader, rs } from '@tgoh/core';
import { Dialogs } from '@tgoh/core';
import { toFileUri } from '@tgoh/utils';
import { avatarColor, avatarColorByName } from '../../ui/theme/Theme';
import { image } from '@kit.ImageKit';   // R61: 解码缓存 PixelMap 渲染

/**
 * PC 风圆形头像
 * - 本地路径就绪 → Image 显示
 * - 未就绪 → 首字母色块 (tdesktop 风格, 8 色 id 哈希), 后台 ensureLoaded 完成后自动切换
 */
@ReusableV2
@ComponentV2
export struct PCAvatar {


  @Param dialogId: number = 0;
  @Param title: string = '';
  @Param avatarSize: number = 40;
  /** 头像源路径 (data 原生颜色, 非强制黑白; 由父组件传入 dialog.photoUrl — 换头像 (updateChatPhoto)
   *  原地改字段后 @Monitor('photoUrl') 触发重新解析, 否则 @ReusableV2 实例 src 只在 aboutToAppear/aboutToReuse
   *  重读 → 第三栏/详情头像永不刷新, R16) */
  @Param photoUrl: string = '';
  @Local src: string = '';
  /** R61 (设计文档 §10.5): 解码缓存命中的 PixelMap (AvatarLoader.pmCache 小图档;
   *  命中直接渲染不碰磁盘 — 原每帧按路径重解码是会话列表滚动"慢"的最大来源) */
  @Local avatarPm: image.PixelMap | undefined = undefined;
  /** F35 复用竞态守卫: aboutToAppear/aboutToReuse 时自增, tryLoad await 返回后比对代际, 防旧 dialogId 结果覆盖新行头像 */
  private loadGen: number = 0;
  /** onError 重试守卫: 记录已触发过 tryLoad 的失败路径, 防损坏文件 (fs.access 通过但解码失败)
   *  反复 onError → tryLoad → 同一路径回填 → 再 onError 死循环; resolveAvatar 每周期重置 */
  private lastFailPath: string = '';

  /** photoUrl 变化 (换头像) → 重解析本地路径 (缓存命中即显示, 未命中后台下载) */
  @Monitor('photoUrl')
  private onPhotoUrlChange(): void {
    this.resolveAvatar();
  }

  aboutToAppear(): void {
    this.resolveAvatar();
  }

  /** 单入口解析 (photoUrl@Monitor / aboutToAppear / aboutToReuse 三路统一, 防逻辑多份漂移):
   *  loadGen 代际守卫自增 + src 清空, 缓存命中即显示, 未命中后台下载 */
  private resolveAvatar(): void {
    this.loadGen++;
    this.src = '';
    this.lastFailPath = '';
    // R61: 解码缓存命中 → 直接渲染 PixelMap (免磁盘解码)
    const pm = AvatarLoader.getInstance().getPm(this.dialogId);
    if (pm !== undefined) {
      this.avatarPm = pm;
      return;
    }
    this.avatarPm = undefined;
    const cached = AvatarLoader.getInstance().getLocalPath(this.dialogId);
    if (cached.length > 0) {
      // 路径已缓存 → 先画路径 (首帧不等解码), 同时走 tryLoad 后台校验 + 解码入缓存
      this.src = cached;
    }
    // R61 补位: 解码缓存未命中 (冷启动 / LRU 淘汰) 时一律后台补位 — 有路径则
    // fs.access 校验 + 解码入缓存 (tryLoad 对"路径未变"直接返回不通知, 无 fanout),
    // 无路径则走下载链; 补位后滚动回显直接 getPm 命中 PixelMap, 不按路径重解码
    this.tryLoad();
  }

  private async tryLoad(): Promise<void> {
    // 记录调用前已有本地路径 (AvatarLoader 缓存; 未命中时 dialog.photoUrl 亦为既有本地路径):
    // 仅当本次解析出的路径与已有路径不同 (确认新下载完成) 才触发左栏差分刷新;
    // 缓存命中 (无新下载) 直接返回不通知, 防滚动时高频全量 fanout (回归复核 P2 性能)
    const gen = this.loadGen;
    const cached = AvatarLoader.getInstance().getLocalPath(this.dialogId);
    const dlg = Dialogs.getInstance().getById(this.dialogId);
    const existed: string = cached.length > 0 ? cached
      : (dlg !== undefined && dlg.photoUrl.length > 0 ? dlg.photoUrl : '');
    const p = await AvatarLoader.getInstance().ensureLoaded(this.dialogId);
    // F35: 等待期间行被复用 (aboutToReuse 已自增代际) → 丢弃旧 dialogId 结果, 不覆盖新行 src
    if (gen !== this.loadGen) return;
    if (p.length > 0) {
      this.src = p;
      // R61: 路径就绪后异步解码入缓存 (小图档; 命中即换 PixelMap 渲染, 失败保持路径解码)
      const sizePx: number = this.getUIContext().vp2px(this.avatarSize) * 2;
      AvatarLoader.getInstance().ensurePm(this.dialogId, p, sizePx).then((pm: image.PixelMap | undefined) => {
        if (gen !== this.loadGen) return;   // 解码期间行被复用 → 丢弃
        if (pm !== undefined) {
          this.avatarPm = pm;
        }
      });
      if (p !== existed) {
        // 头像下载成功 → 触发左栏差分刷新: 同一 AvatarLoader 已回填 dialog.photoUrl, 左栏行头像从首字母切换为图片
        Dialogs.getInstance().requestNotify();
      }
    }
  }

  private firstChar(): string {
    const t = this.title.trim();
    if (t.length === 0) return '?';
    // 代理对安全: charAt 会截半 emoji 名 (与 TGAvatar 同款 codePointAt 写法)
    return String.fromCodePoint(t.codePointAt(0) ?? 0x3F);
  }

  /** sourceSize 解码上限 (px): 官方语义 — 解码分辨率上限, 超出按比例降采样, 内存按解码尺寸计。
   *  陷阱: sourceSize 单位为 px 而 avatarSize 为 vp; 直接 avatarSize*2 在 @3x 密度
   *  (40vp=120px) 仅给 80px 解码上限 → 高 DPI 降采样发虚 (R52) → vp2px 后 ×2 保持"显示尺寸 2x"语义 */
  private decodeLimitPx(): number {
    // vp2px: UIContext 单位换算 — 绑定本窗口密度, 上下文内调用较全局函数更规范 (PCStatusBar:121 px2vp 同款);
    // getUIContext: 组件实例方法 (API 10+), 渲染期调用开销可忽略
    return this.getUIContext().vp2px(this.avatarSize) * 2;
  }

  build() {
    Stack() {
      if (this.avatarPm !== undefined) {
        // R61: 解码缓存命中 → 直接渲染 PixelMap (零磁盘 IO, 滚动不重解码)
        Image(this.avatarPm)
          .width(this.avatarSize)
          .height(this.avatarSize)
          .borderRadius(this.avatarSize / 2)
          .objectFit(ImageFit.Cover)
      } else if (this.src.length > 0) {
        // Image: 官方语义 — 图片组件, src 需规范 URI (本地路径经 toFileUri 转 file:// 形态,
        // 手工拼 file:// 非文档化, kit-arkui.md §3.2); onError 失败回退占位
        Image(toFileUri(this.src))
          .width(this.avatarSize)
          .height(this.avatarSize)
          .borderRadius(this.avatarSize / 2)
          .objectFit(ImageFit.Cover)
          // 本地文件失效 (删除/迁移) 时回退首字母占位, 防瞬时空白;
          // 并触发 tryLoad 重新校验/下载 — AvatarLoader.ensureLoaded 缓存命中会先 fs.access 校验
          // (失效即删缓存重下); resolveAvatar 的 R61 补位 tryLoad 已在后台做同样校验,
          // 此处兜底"首绘即失败"的瞬时情形 (文件在首帧渲染前被删);
          // lastFailPath 守卫: 同路径只重试一次, 防损坏文件 (存在但解码失败) 反复重填死循环
          .onError(() => {
            const failed = this.src;
            this.src = '';
            this.avatarPm = undefined;
            if (failed !== this.lastFailPath) {
              this.lastFailPath = failed;
              this.tryLoad();
            }
          })
          // 阶段二P.5: 按显示尺寸 2x 解码 (高 DPI 清晰且避免原图整张进内存)
          // sourceSize: 官方语义 — 解码分辨率上限, 超出按比例降采样, 内存按解码尺寸计;
          // 陷阱: 单位为 px 须经 vp2px 换算 (见 decodeLimitPx, @3x 直接乘 vp 会发虚)
          .sourceSize({ width: this.decodeLimitPx(), height: this.decodeLimitPx() })
      } else {
        Text(this.firstChar())
          .width(this.avatarSize)
          .height(this.avatarSize)
          .fontSize(this.avatarSize * 0.45)
          .fontColor(Color.White)
          .fontWeight(FontWeight.Medium)
          .textAlign(TextAlign.Center)
          .backgroundColor(this.dialogId !== 0 ? avatarColor(this.dialogId) : avatarColorByName(this.title))
          .borderRadius(this.avatarSize / 2)
      }
    }
    .width(this.avatarSize)
    .height(this.avatarSize)
    // 头像无障碍标签 (屏幕阅读器读出名称而非"图片")
    .accessibilityText(this.title.length > 0 ? this.title : rs('avatar', '头像'))
  }

  /** 阶段二P.3: 父行复用回用时按新 dialogId 重新解析头像 (aboutToAppear 不再触发)。
   *  @ReusableV2 语义: 框架先同步 @Param 新值再回调本方法 → 直接读新 dialogId/photoUrl;
   *  photoUrl 实际变化时其 @Monitor 与本路径可能双触发 (换头像/复用换行), 代际守卫
   *  保证只落最新结果 — 统一走 resolveAvatar 单入口 */
  aboutToReuse(): void {
    this.resolveAvatar();
  }
}

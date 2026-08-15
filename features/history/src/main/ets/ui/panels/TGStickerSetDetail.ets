import { ChatFacade, rs } from '@tgoh/core';
import { SetStickerDataSource, SetStickerItem, parseStickers } from './StickerSetData';
import { TGStickerSetGrid } from './TGStickerSetGrid';
import { promptAction } from '@kit.ArkUI';
import { pasteboard } from '@kit.BasicServicesKit';

/**
 * 贴纸集详情面板 (点击收到的贴纸消息 → 查看集名 + 全部贴纸 + 安装/发送)
 * - 半透明遮罩 + 居中面板 (由 StickerBubble / StickerSearchSection 经 bindSheet 窗口级 Sheet 承载)
 * - getStickerSet 加载集名/贴纸列表; 网格渲染/预览下载/空集占位在 TGStickerSetGrid
 * - 点击贴纸即发 (onSend); 加载失败 (集不可用/付费) → toast
 * - R14 10b: 分享/复制链接出口 — t.me/addstickers/{name} (custom emoji 集 → t.me/addemoji/{name},
 *   短名/类型解析自 getStickerSet 响应的 name/sticker_type, td_api.tl:6357)
 */
@ComponentV2
export struct TGStickerSetDetail {

  /** 贴纸集 id (int64, 字符串透传, 由消息 content.sticker.set_id 解析而来) */
  @Param setId: string = '';
  @Param onClose: () => void = () => {};
  @Param onSend: (item: SetStickerItem) => void = () => {};
  /** 分享回调 (R14 10b): 上层可接"转发给好友"等聊天分享链路; 默认实现 = 复制链接 + 提示 */
  @Param onShare: (link: string) => void = () => {};

  @Local title: string = '';
  @Local isInstalled: boolean = false;
  @Local loading: boolean = false;
  @Local stickers: SetStickerItem[] = [];
  /** 集短名 (t.me/addstickers/{name} 链接用; stickerSet.name, 空=不可链接) */
  @Local setName: string = '';
  /** 是否 custom emoji 集 (stickerSet.sticker_type 判定 → addemoji 链接; 本 fork tl 字段名 sticker_type 非 type) */
  @Local isEmojiSet: boolean = false;
  /** 懒加载数据源 (grid) */
  private ds: SetStickerDataSource = new SetStickerDataSource();
  /** 安装切换防重复 */
  private installing: boolean = false;
  /** 网格列数 (面板宽自适应, onAreaChange 驱动: 手机窄屏 4 列, 宽屏 5 列) */
  @Local gridCols: number = 5;
  /** 组件已销毁 (面板收起后防在途 getStickerSet 回调写 @State; TGStickerSetGrid 同款) */
  private disposed: boolean = false;

  aboutToAppear(): void {
    this.disposed = false;
    this.load();
  }

  aboutToDisappear(): void {
    this.disposed = true;
  }

  /** 列数随面板实际宽度自适应 (item 72vp + 4vp gap, 按 80vp/列估算, 3-5 列限幅) */
  private onPanelAreaChange(_old: Area, newValue: Area): void {
    // 面板宽为 '92%' 时 Area.width 可能拿到字符串, 数字/字符串兼容解析 (parseFloat('92%')=92)
    const raw = newValue.width;
    const w = typeof raw === 'number' ? raw : Number.parseFloat(String(raw));
    if (Number.isFinite(w) && w > 0) {
      const cols = Math.max(3, Math.min(5, Math.floor((w + 4) / 80)));
      if (cols !== this.gridCols) this.gridCols = cols;
    }
  }

  /** 网格列模板 ('1fr ' × 列数) */
  private gridTemplate(): string {
    return '1fr '.repeat(this.gridCols).trim();
  }

  private async load(): Promise<void> {
    this.loading = true;
    this.title = '';
    this.stickers = [];
    this.ds.update([]);
    try {
      const res = await ChatFacade.get().getStickerSet(this.setId);
      if (this.disposed) return;   // 面板已关闭: 丢弃在途回调, 不再写 @State
      this.title = String(res['title'] ?? rs('stickerset_title', '贴纸集'));
      this.isInstalled = (res['is_installed'] as boolean) === true;
      // R14 10b: 短名 + 类型 (custom emoji 集 → addemoji 链接)
      this.setName = String(res['name'] ?? '');
      const stType = res['sticker_type'] as Record<string, Object> | undefined;
      this.isEmojiSet = stType !== undefined && (stType['@type'] as string) === 'stickerTypeCustomEmoji';   // tl:421
      const raw: Record<string, Object>[] = (res['stickers'] as Record<string, Object>[]) ?? [];
      const list = parseStickers(raw);
      this.stickers = list;
      this.ds.update(list);
    } catch (e) {
      if (this.disposed) return;   // 面板已关闭: 不再弹 toast
      // 集不可用/付费/网络失败 → 兜底提示 (TDLib error 以 reject 返回)
      this.getUIContext().getPromptAction().showToast({ message: rs('stickerset_load_failed', '无法加载贴纸集') });
    } finally {
      if (!this.disposed) {
        this.loading = false;
      }
    }
  }

  /** 安装/移除贴纸集 (changeStickerSet; 移除前确认红字; 安装前查服务端已装态防重复安装) */
  private async toggleInstall(): Promise<void> {
    if (this.installing) return;
    this.installing = true;
    try {
      // 移除已装集 → 先弹确认框 (红字移除按钮, 未确认不执行; 点遮罩/返回键关闭按取消处理, 同 TGFileBubble 确认模式)
      if (this.isInstalled) {
        const confirmed: boolean = await new Promise<boolean>((resolve: (v: boolean) => void) => {
          this.getUIContext().getPromptAction().showDialog({
            title: rs('stickerset_remove', '移除贴纸集'),
            message: rs('sticker_remove_confirm_tpl', '确定移除「') + (this.title.length > 0 ? this.title : rs('stickerset_this', '该贴纸集')) + '」？',
            buttons: [
              { text: rs('cancel', '取消'), color: $r('app.color.pc_text_secondary') },
              { text: rs('remove', '移除'), color: $r('app.color.pc_red') },
            ],
          }).then((res: promptAction.ShowDialogSuccessResponse) => {
            resolve(res.index === 1);
          }).catch(() => {
            resolve(false);
          });
        });
        if (!confirmed) return;   // 取消/关闭 → 不执行移除
      } else {
        // 安装前查服务端最新已装态 (本地状态可能陈旧: 其他面板/设备已装该集; changeStickerSet 幂等无报错, 需前置校验)
        try {
          const cur = await ChatFacade.get().getStickerSet(this.setId);
          if ((cur['is_installed'] as boolean) === true) {
            this.isInstalled = true;
            this.getUIContext().getPromptAction().showToast({ message: rs('stickerset_installed', '该贴纸集已安装') });
            return;   // 已装 → 提示且不重复安装
          }
        } catch (e) {
          // 状态校验失败不阻塞安装, 继续 changeStickerSet
        }
      }
      await ChatFacade.get().changeStickerSet(this.setId, !this.isInstalled);
      this.isInstalled = !this.isInstalled;
      this.getUIContext().getPromptAction().showToast({ message: this.isInstalled ? rs('added', '已添加') : rs('removed', '已移除') });
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: rs('action_failed', '操作失败') });
    } finally {
      this.installing = false;
    }
  }

  /** 贴纸集分享链接 (tdesktop 同款: 贴纸集 t.me/addstickers/{name}, custom emoji 集 t.me/addemoji/{name};
   *  短名非法 (空格等) 时上层 link 解析兜底失败, 这里不额外校验, 由服务端 name 保证) */
  private packLink(): string {
    return 'https://t.me/' + (this.isEmojiSet ? 'addemoji/' : 'addstickers/') + this.setName;
  }

  /** 复制链接到剪贴板 (pasteboard 系统剪贴板, API12+ 推荐 getSystemPasteboard 单例;
   *  setData 为异步 promise, 失败不弹错仅静默 — 剪贴板占用属低概率系统态) */
  private async copyLink(): Promise<void> {
    const link = this.packLink();
    try {
      const data = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, link);
      await pasteboard.getSystemPasteboard().setData(data);
      this.getUIContext().getPromptAction().showToast({ message: rs('link_copied', '链接已复制') });
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: rs('copy_failed', '复制失败') });
    }
  }

  /** 分享贴纸包: 默认出口 = 复制链接 + 提示 (无系统分享依赖, 全端可用);
   *  上层接入 onShare 后 (如转发给好友的会话选择器) 由回调接管 */
  private async sharePack(): Promise<void> {
    const link = this.packLink();
    try {
      const data = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, link);
      await pasteboard.getSystemPasteboard().setData(data);
      this.getUIContext().getPromptAction().showToast({ message: rs('stickerset_link_copied_hint', '链接已复制，可粘贴分享给好友') });
    } catch (e) {
      // 剪贴板写入失败: 仍上抛链接供上层分享 (不阻断分享意图)
    }
    this.onShare(link);
  }

  build() {
    Stack() {
      // 半透明遮罩 (点击关闭)
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor($r('app.color.pc_overlay'))
        .onClick(() => { this.onClose(); })

      // 居中面板 (相对宽 + 上限: 手机窄屏 92% 自适应不溢出, 宽屏封顶 480vp)
      Column() {
        // 顶栏: 集名 + 安装/已添加 + 关闭
        Row() {
          Text(this.title.length > 0 ? this.title : rs('stickerset_title', '贴纸集'))
            .fontSize(16)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.pc_text'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .layoutWeight(1)
          Text(this.isInstalled ? rs('stickerset_added_checked', '✓ 已添加') : rs('stickerset_add', '＋ 添加'))
            .fontSize(13)
            .fontColor(this.isInstalled ? $r('app.color.pc_text_secondary') : $r('app.color.pc_accent'))
            .padding({ left: 10, right: 10, top: 10, bottom: 10 })
            .borderRadius(10)
            .backgroundColor(this.isInstalled ? Color.Transparent : $r('app.color.pc_hover'))
            .margin({ right: 8 })
            .onClick(() => { this.toggleInstall(); })
          Text('✕')
            .fontSize(18)
            .fontColor($r('app.color.pc_text_secondary'))
            .padding(10)
            .onClick(() => { this.onClose(); })
            .accessibilityText(rs('close', '关闭'))
        }
        .width('100%')
        .height(52)
        .padding({ left: 16, right: 16 })

        Divider().color($r('app.color.pc_divider'))

        // 贴纸网格 (LazyForEach 懒加载, 预览下载/空集占位/单格点击在 TGStickerSetGrid)
        if (this.loading) {
          Column() {
            Text(rs('loading', '加载中…'))
              .fontSize(14)
              .fontColor($r('app.color.pc_text_hint'))
          }
          .width('100%')
          .height(300)
          .justifyContent(FlexAlign.Center)
        } else {
          TGStickerSetGrid({
            ds: this.ds,
            items: this.stickers,
            columnsTemplate: this.gridTemplate(),
            onSend: (item: SetStickerItem): void => { this.onSend(item); }
          })
        }

        // 底部栏: 提示 + 分享/复制链接 (R14 10b; 短名缺失时隐藏链接操作)
        Row() {
          Text(this.isEmojiSet ? rs('stickerset_tap_emoji', '点击表情即可发送') : rs('stickerset_tap_sticker', '点击贴纸即可发送'))
            .fontSize(11)
            .fontColor($r('app.color.pc_text_hint'))
            .layoutWeight(1)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          if (this.setName.length > 0) {
            Text(rs('copy_link', '复制链接'))
              .fontSize(12)
              .fontColor($r('app.color.pc_accent'))
              .padding({ left: 10, right: 4, top: 8, bottom: 8 })
              .onClick(() => { this.copyLink(); })
              .accessibilityText(rs('stickerset_copy_link', '复制贴纸集链接'))
            Text(rs('share', '分享'))
              .fontSize(12)
              .fontColor($r('app.color.pc_accent'))
              .padding({ left: 10, right: 12, top: 8, bottom: 8 })
              .onClick(() => { this.sharePack(); })
              .accessibilityText(rs('stickerset_share', '分享贴纸集'))
          }
        }
        .width('100%')
        .height(34)
        .padding({ left: 16, right: 4 })
        .alignItems(VerticalAlign.Center)
      }
      .width('92%')
      .constraintSize({ maxWidth: 480 })
      .height(420)
      .backgroundColor($r('app.color.pc_header'))
      .borderRadius(12)
      .shadow({ radius: 32, color: $r('app.color.pc_shadow') })
      // 面板内点击消费掉, 不冒泡到父级 (父级 StickerBubble Stack 有 onClick)
      .onClick(() => {})
      // 面板实际宽度 → 网格列数自适应
      .onAreaChange((_old: Area, newValue: Area) => {
        this.onPanelAreaChange(_old, newValue);
      })
      .transition(TransitionEffect.translate({ y: 16 }).combine(TransitionEffect.OPACITY).animation({ duration: 220, curve: Curve.EaseOut }))
    }
    .width('100%')
    .height('100%')
    // 阻止点击穿透到下层, 但保留子节点触摸 (Block 会阻塞子节点 → 遮罩关闭/✕/添加/贴纸全不可点; PCModal 同款)
    .hitTestBehavior(HitTestMode.BLOCK_HIERARCHY)
  }
}

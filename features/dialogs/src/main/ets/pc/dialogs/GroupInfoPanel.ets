import { TDLibService, rs, UiStore } from '@tgoh/core';
import { toFileUri, copyPickerUriToCache } from '@tgoh/utils';
import { photoAccessHelper } from '@kit.MediaLibraryKit';
import { SYM_CAMERA, SYM_GROUP } from '@tgoh/uicomponents';

/**
 * 完善群信息面板 (建群成功拿到 chatId 后设置头像/简介; 完成 → 进入会话)
 * createdChatId 由父级传入 (GroupCreatePanel 创建成功后上抛, NewChatPanel 转交)
 * 自带遮罩卡片壳
 */
@ComponentV2
export struct GroupInfoPanel {
  @Param createdChatId: number = 0;
  @Param onClose: () => void = () => {};
  @Local groupAvatarUri: string = '';
  @Local groupDescription: string = '';
  @Local busy: boolean = false;

  /** 选择群头像 (PhotoViewPicker → setChatPhoto, 群创建后已有 chatId 再设置) */
  private async pickGroupPhoto(): Promise<void> {
    try {
      // photoAccessHelper.PhotoViewPicker (@kit.MediaLibraryKit) 官方语义: 系统相册选择器,
      // 免申请相册权限 (系统弹窗授权); maxSelectNumber 官方默认 50/上限 500, 此处置 1 单选,
      // MIMEType 限图片 (默认图片+视频); select 返回 PhotoSelectResult.photoUris (只读授权 URI
      // 数组, 用户取消为空数组不抛错)。picker.PhotoViewPicker API12 废弃 → 此新变体
      // (同 EditProfilePanel.changePhoto / kit-camerakit.md §3)
      const options = new photoAccessHelper.PhotoSelectOptions();
      options.maxSelectNumber = 1;
      options.MIMEType = photoAccessHelper.PhotoViewMIMETypes.IMAGE_TYPE;
      const photoPicker = new photoAccessHelper.PhotoViewPicker();
      const result = await photoPicker.select(options);
      const uris = result.photoUris;
      if (uris.length > 0) {
        const path = uris[0];
        // picker URI (file://media/...) TDLib inputFileLocal fopen 不识别 → 先拷入 cacheDir
        // 得物理路径再上传 (同 EditProfilePanel.changePhoto / WallpaperPanel.applyCustomWallpaper)
        const realPath: string = await copyPickerUriToCache(path, 'group_avatar_');
        if (realPath.length === 0) {   // 拷贝失败 (非法 URI / IO 错误): 放弃上传, 提示失败
          // getUIContext() 取组件绑定 UIContext (API 12+), getPromptAction().showToast 优于全局
          // promptAction — 上下文明确, 避免跨 UIAbility 错弹 (kit-arkui.md §4.3)
          this.getUIContext().getPromptAction().showToast({ message: rs('avatar_set_failed', '头像设置失败') });
          return;
        }
        await TDLibService.getInstance().setChatPhoto(this.createdChatId, realPath);
        this.groupAvatarUri = realPath;   // cacheDir 物理路径, 预览经 toFileUri 渲染
        this.getUIContext().getPromptAction().showToast({ message: rs('group_avatar_set', '群头像已设置') });
      }
    } catch (e) {
      // 取消/失败兜底: 用户取消时 select 正常返回空 photoUris 不抛错, 此处仅收真实异常;
      // picker 类取消码 13900010 若出现也归入失败提示 (kit-arkui.md §4.1 ComposerAttach 先例)
      this.getUIContext().getPromptAction().showToast({ message: rs('avatar_set_failed', '头像设置失败') });
    }
  }

  /** 完成群组创建 (提交简介 → 进入会话)。头像已即时提交, 无需在此重复设置。 */
  private async finishCreateGroup(): Promise<void> {
    this.busy = true;
    try {
      const desc = this.groupDescription.trim();
      if (desc.length > 0) {
        await TDLibService.getInstance().setChatDescription(this.createdChatId, desc);
      }
      // 打开链唯一入口 (契约 REFACTOR §4.2): 完成建群 → 进入会话, 直调 UiStore.openChat,
      // 不再经 Dialogs.select 直改选中 (与 DeepLinkService/WantDispatcher 同款收敛)
      UiStore.getInstance().openChat(this.createdChatId, undefined, 'group-create-finish');
      this.getUIContext().getPromptAction().showToast({ message: rs('group_created', '群组已创建') });
      this.onClose();
    } catch (e) {
      // 群已创建成功, 简介保存失败不滞留: 仍进入会话, 可在群设置里补简介
      UiStore.getInstance().openChat(this.createdChatId, undefined, 'group-create-finish-desc-failed');
      this.getUIContext().getPromptAction().showToast({ message: rs('group_created_desc_failed', '群组已创建，简介保存失败') });
      this.onClose();
    } finally {
      this.busy = false;
    }
  }

  build() {
    Stack() {
      // 遮罩
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor($r('app.color.pc_overlay'))
        .onClick(() => { this.onClose(); })

      // 卡片
      Column() {
        Row() {
          Text(rs('group_info', '群组信息'))
            .fontSize(16)
            .fontWeight(FontWeight.Medium)
            .layoutWeight(1)
          Text('✕')
            .fontSize(18)
            .fontColor($r('app.color.pc_text_secondary'))
            .onClick(() => { this.onClose(); })
            .accessibilityText(rs('close', '关闭'))
        }
        .width('100%')
        .height(52)
        .padding({ left: 16, right: 16 })

        Scroll() {
          Column() {
            // 群头像 (点击选图; 未设置时显示占位, 选中后预览)
            Stack() {
              if (this.groupAvatarUri.length > 0) {
                Image(toFileUri(this.groupAvatarUri))
                  .width(72)
                  .height(72)
                  // sourceSize: 官方语义 — 解码分辨率上限, 内存按解码尺寸计; 群头像按显示 2x 解码
                  .sourceSize({ width: 144, height: 144 })
                  .borderRadius(36)
                  .objectFit(ImageFit.Cover)
                  .onError(() => { this.groupAvatarUri = ''; })
              } else {
                Row() {
                  SymbolGlyph(SYM_GROUP)
                    .fontSize(32)
                    .fontColor([$r('app.color.pc_text_secondary')])
                }
                .width(72)
                .height(72)
                .justifyContent(FlexAlign.Center)
                .backgroundColor($r('app.color.pc_selected_bg'))
                .borderRadius(36)
              }
              Row() {
                SymbolGlyph(SYM_CAMERA)
                  .fontSize(14)
                  .fontColor([Color.White])
              }
              .width(28)
              .height(28)
              .justifyContent(FlexAlign.Center)
              .backgroundColor($r('app.color.pc_overlay'))
              .borderRadius(14)
              .position({ x: 50, y: 50 })
            }
            .width(72)
            .height(72)
            .margin({ top: 20, bottom: 8 })
            .onClick(() => { this.pickGroupPhoto(); })

            Text(rs('group_avatar_hint', '点击设置群头像 (选填)'))
              .fontSize(11)
              .fontColor($r('app.color.pc_text_hint'))

            Text(rs('group_about_label', '群简介')).fontSize(12).fontColor($r('app.color.pc_text_secondary')).margin({ top: 16, bottom: 4 })
            TextArea({ placeholder: rs('group_about_hint', '输入群简介 (选填)'), text: this.groupDescription })
              .width('80%')
              .height(90)
              .fontSize(14)
              .onChange((v: string) => { this.groupDescription = v; })

            Text(rs('group_created_skip_hint', '群组已创建，可跳过资料完善直接进入聊天'))
              .fontSize(12)
              .fontColor($r('app.color.pc_text_hint'))
              .margin({ top: 12 })

            Button(rs('done', '完成'))
              .width('80%')
              .height(44)
              .backgroundColor($r('app.color.pc_accent'))
              .fontSize(15)
              .enabled(!this.busy)
              .margin({ top: 24 })
              .onClick(() => { this.finishCreateGroup(); })
          }
          .width('100%')
          .alignItems(HorizontalAlign.Center)
        }
        .width('100%')
        .layoutWeight(1)
        .scrollBar(BarState.Off)
      }
      .width('92%')
      .constraintSize({ maxWidth: 380 })
      .height('85%')
      .constraintSize({ maxHeight: 560 })
      .backgroundColor($r('app.color.pc_header'))
      .borderRadius(12)
      .shadow({ radius: 32, color: $r('app.color.pc_shadow') })
      .clip(true)
    }
    .width('100%')
    .height('100%')
  }
}

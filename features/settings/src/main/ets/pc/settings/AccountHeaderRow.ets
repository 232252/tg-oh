import { Session } from '@tgoh/core';
import { AvatarLoader } from '@tgoh/core';
import { TGUser } from '@tgoh/core';
import { NotificationCenter, TGEvent } from '@tgoh/core';
import { toFileUri } from '@tgoh/utils';
import { SYM_PERSON } from '@tgoh/uicomponents';


 /**
 * 账号区头部行: 头像 (本地照片/首字母色块/人形占位) + 姓名/用户名/手机号 (原
 * SettingsPanel 账号区整体迁入)。状态自持 (me/avatarSrc), 头像经
 * AvatarLoader.ensureUserAvatar 下载后回填; 点击整行由 onHeaderClick 上抛 (父级打开账号切换)。
 */
@ComponentV2
export struct AccountHeaderRow {
  /** i18n: 按资源名取文案 (entry 资源库 base 中文/en_US 英文; 缺失回退中文字面量,
   *  动态占位经 %1$d/%1$s 由资源系统替换, 与 SettingsPanel.rs 同款) */
  private rs(key: string, fallback: string, ...args: Array<string | number>): string {
    try {
      const host = this.getUIContext().getHostContext();
      if (host) {
        return host.resourceManager.getStringByNameSync(key, ...args);
      }
    } catch (e) {
      // 资源缺失回退中文字面量
    }
    return fallback;
  }
  @Param onHeaderClick: () => void = () => {};
  @Local me: TGUser | undefined = undefined;
  
  @Local avatarSrc: string = '';

  /** 面板销毁守卫: 异步回写 (loadMe/ensureUserAvatar 回程) 前检查, 防写已销毁实例的 @State
   *  (组内 WallpaperPanel 同款规范, 38-entry-pc-settings.md:138) */
  private disposed: boolean = false;

  aboutToAppear(): void {
    this.disposed = false;
    this.reloadMe();
    // 资料/头像保存后刷新头部行 (EditProfilePanel 保存后发布 ProfileUpdated)
    NotificationCenter.getInstance().observe(TGEvent.ProfileUpdated, this.profileUpdatedCb);
  }

  aboutToDisappear(): void {
    this.disposed = true;
    // 退订资料保存事件 (防泄漏)
    NotificationCenter.getInstance().remove(TGEvent.ProfileUpdated, this.profileUpdatedCb);
  }

  
  private reloadMe(): void {
    Session.getInstance().loadMe().then((u: TGUser | undefined) => {
      if (this.disposed) return; // 回程时面板已销毁: 丢弃
      this.me = u;
      // 账号区头像 — me.photoUrl 已有本地路径直接显示, 否则触发下载
      this.avatarSrc = u ? u.photoUrl : '';
      this.loadAvatar();
    });
  }

  
  private profileUpdatedCb: () => void = () => {
    this.reloadMe();
  };

  private meName(): string {
    if (!this.me) return this.rs('loading', '加载中…');
    const n: string = (this.me.firstName + ' ' + this.me.lastName).trim();
    return n.length > 0 ? n : this.rs('user_tgoh', 'TGOH 用户');
  }

  
  private async loadAvatar(): Promise<void> {
    if (!this.me || this.avatarSrc.length > 0) return;
    const p = await AvatarLoader.getInstance().ensureUserAvatar(this.me.id, this.meName());
    if (this.disposed) return; // 回程时面板已销毁: 丢弃下载结果
    if (p.length > 0) {
      this.avatarSrc = p;
    }
  }

  
  private meFirstChar(): string {
    if (!this.me) return '';
    const n: string = (this.me.firstName + this.me.lastName).trim();
    return n.length > 0 ? n.charAt(0).toUpperCase() : '';
  }

  private mePhone(): string {
    if (!this.me || this.me.phone.length === 0) return '';
    return '+' + this.me.phone;
  }

  private meUsername(): string {
    if (!this.me || this.me.username.length === 0) return '';
    return '@' + this.me.username;
  }

  build() {
    Row() {
      // 账号区真实头像 — 有本地路径显示照片, 无则首字母色块, 尺寸 48px 对齐原布局
      if (this.avatarSrc.length > 0) {
        Image(toFileUri(this.avatarSrc))
          .width(48)
          .height(48)
          // sourceSize: 官方语义 — 解码分辨率上限, 内存按解码尺寸计; 账号头像按显示 2x 解码
          .sourceSize({ width: 96, height: 96 })
          .borderRadius(24)
          .objectFit(ImageFit.Cover)
      } else if (this.meFirstChar().length > 0) {
        Text(this.meFirstChar())
          .width(48)
          .height(48)
          .fontSize(22)
          .fontColor(Color.White)
          .fontWeight(FontWeight.Medium)
          .textAlign(TextAlign.Center)
          .backgroundColor($r('app.color.pc_accent'))
          .borderRadius(24)
      } else {
        // 无头像且无姓名: 人形占位符号 (已替换 👤)
        SymbolGlyph(SYM_PERSON)
          .fontSize(24)
          .fontColor([Color.White])
          .width(48)
          .height(48)
          .backgroundColor($r('app.color.pc_accent'))
          .borderRadius(24)
      }
      Column() {
        Text(this.meName())
          .fontSize(16)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.pc_text'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        if (this.meUsername().length > 0) {
          Text(this.meUsername())
            .fontSize(13)
            .fontColor($r('app.color.pc_accent'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .margin({ top: 2 })
        }
        if (this.mePhone().length > 0) {
          Text(this.mePhone())
            .fontSize(12)
            .fontColor($r('app.color.pc_text_secondary'))
            .margin({ top: 2 })
        }
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)
      .margin({ left: 8 })
      Text('›').fontSize(20).fontColor($r('app.color.pc_text_hint'))
    }
    .width('100%')
    .padding({ left: 20, right: 20, top: 12, bottom: 12 })
    .onClick(() => { this.onHeaderClick(); })
  }
}
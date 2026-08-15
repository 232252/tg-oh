import { AccountManager, AccountInfo, MAX_ACCOUNTS } from '@tgoh/core';
import { Dialogs, DialogsListener } from '@tgoh/core';
import { TDLibService } from '@tgoh/core';
import { avatarColorByName } from '@tgoh/uicomponents';
import { promptAction } from '@kit.ArkUI';
import { SYM_EDIT } from '@tgoh/uicomponents';

// R54 F29: 多账号上限常量已单源化至 core AccountManager.MAX_ACCOUNTS (清单承诺「多账号
// 最多 3 个」; tdesktop 同语义 — 达上限后添加入口禁用并提示), 面板 import 防口径漂移

 /**
 * 账号切换面板 (tdesktop accounts 弹窗)
 * - 已登录账号列表 (当前账号打勾, 点击切换)
 * - 添加账号 (新建客户端 → 登录流程)
 * - 退出登录 (移除当前账号)
 *
 * FIX-33g 多账号订阅刷新: 当前账号行展示 ⭐ Premium 徽标 (isPremiumUser 缓存,
 * updateUser 驱动; 随 3s 快照轮询同步)。非活跃账号的 premium 状态无 per-account
 * 快照可读, 不显示 — 联动待办: core TDAccountSnapshot 扩展 premium 字段。
 */
@ComponentV2
export struct AccountSwitchPanel {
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
  @Param onClose: () => void = () => {};
  
  @Param onSwitched: () => void = () => {};
  
  @Param onEditProfile: () => void = () => {};
  @Local accounts: AccountInfo[] = [];
  @Local hoveredIdx: number = -1;
  
  @Local adding: boolean = false;
  
   /**
   *  活跃账号用本实时值; 非活跃账号无 UI 事件分发 (routeEvent 只分发给活跃账号),
   *  未读数由 FIX-26-1 消费 46-5 快照 (getAccountSnapshot.unreadCount) 渲染, 见 inactiveUnread。 */
  @Local activeUnread: number = 0;
  
   /**
   *  非活跃账号业务事件由 46-5 快照机制静默更新 (routeEvent 不向 UI 分发), 无订阅接口
   *  (network/ 禁改), 故面板打开期用定时器轮询同步。值为 -1 表示该账号未收到
   *  updateUnreadMessageCount, 不显示徽标。 */
  @Local inactiveUnread: number[] = [];
  
  @Local activePremium: boolean = false;
  
  private snapshotTimer: number = -1;
  
  private dialogsCb: DialogsListener = () => {
    const v: number = Dialogs.getInstance().getTotalUnread();
    if (v !== this.activeUnread) {
      this.activeUnread = v;
    }
  };

  
   /**
   *  整体赋值触发 @State 刷新 (数组索引赋值不触发 UI 更新)。
   *  FIX-33g: 顺带同步当前账号 Premium 徽标 (isPremiumUser 为缓存值, 面板存活期
   *  每 3s 与 updateUser 驱动的最新值对齐)。 */
  private refreshSnapshots(): void {
    const arr: number[] = [];
    AccountManager.getInstance().getAccounts().forEach((a: AccountInfo) => {
      arr[a.index] = TDLibService.getInstance().getAccountSnapshot(a.index).unreadCount;
    });
    this.inactiveUnread = arr;
    this.activePremium = TDLibService.getInstance().isPremiumUser();
  }

  aboutToAppear(): void {
    this.disposed = false;
    this.accounts = AccountManager.getInstance().getAccounts();
    // 初始未读 + 订阅 Dialogs 实时刷新 (dispose/切号会清空监听器, 面板关闭由 aboutToDisappear 退订)
    this.dialogsCb(Dialogs.getInstance().getList());
    Dialogs.getInstance().onChanged(this.dialogsCb);
    // FIX-26-1: 打开即读一次快照 + 3s 轮询同步非活跃账号未读 (仅面板存活期, 关闭即清理)
    this.refreshSnapshots();
    this.snapshotTimer = setInterval(() => {
      if (!this.disposed) this.refreshSnapshots();
    }, 3000);
  }

  aboutToDisappear(): void {
    this.disposed = true;
    Dialogs.getInstance().removeListener(this.dialogsCb);
    // FIX-26-1: 清理快照轮询定时器
    if (this.snapshotTimer >= 0) {
      clearInterval(this.snapshotTimer);
      this.snapshotTimer = -1;
    }
  }

  
  private disposed: boolean = false;

  private refresh(): void {
    this.accounts = AccountManager.getInstance().getAccounts();
  }

  /** R32 收口: 未读徽标 (-1/0 不显示, 99+ 截断; ArkTS build 内禁 const 局部) */
  @Builder
  unreadBadge(u: number) {
    if (u > 0) {
      Text(u > 99 ? '99+' : String(u))
        .fontSize(11)
        .fontColor(Color.White)
        .backgroundColor($r('app.color.pc_red'))
        .borderRadius(9)
        .padding({ left: 6, right: 6, top: 2, bottom: 2 })
    }
  }

  private switchTo(index: number): void {
    if (index === TDLibService.getInstance().getActiveIndex()) {
      // 点当前账号行: 仅收起切换面板, 不关整个设置抽屉
      this.onClose();
      return;
    }
    AccountManager.getInstance().switchTo(index);
    this.onClose();
    this.onSwitched();
  }

  private addAccount(): void {
    if (this.accounts.length >= MAX_ACCOUNTS) {
      // 清单承诺「多账号最多 3 个」: 达上限拦截并提示 (tdesktop 同语义; 入口行已同步置灰)
      // 鸿蒙 API: getUIContext().getPromptAction().showToast — 轻量气泡提示, 自动消隐不阻塞交互
      // (API 10+); 高频点击场景文案走 rs() 资源化 (key 缺失回退中文), 与 removeAccount 提示同款
      this.getUIContext().getPromptAction().showToast({ message: this.rs('account_add_max', '最多可添加 3 个账号') });
      return;
    }
    if (this.adding) return;  // 防连点: 请求在途时忽略重复点击
    this.adding = true;
    AccountManager.getInstance().addAccount().then(() => {
      this.onClose();
      this.onSwitched();
    }).catch((e: Error) => {
      // 数据层上限兜底 (account_max_reached): 正常路径 UI 已预检, 仅防注册表竞态/绕过 UI 调用方
      if (e && e.message === 'account_max_reached') {
        this.getUIContext().getPromptAction().showToast({ message: this.rs('account_add_max', '最多可添加 3 个账号') });
        return;
      }
      // AccountManager.addAccount 已保证 reject 可捕获 (setup 失败/70s 兜底超时均重抛)
      this.getUIContext().getPromptAction().showToast({ message: this.rs('account_add_failed', '添加账号失败') });
    }).finally(() => {
      // 存活守卫: 成功路径已 onClose 销毁本组件, 不再写已销毁实例 (G 系列审计 P2)
      if (!this.disposed) {
        this.adding = false;
      }
    });
  }

  
  private removeAccount(a: AccountInfo): void {
    if (a.index === TDLibService.getInstance().getActiveIndex()) {
      this.getUIContext().getPromptAction().showToast({ message: this.rs('account_use_logout', '当前账号请使用"退出登录"') });
      return;
    }
    // 鸿蒙 API: showDialog 二次确认 (移除账号清本地数据, 不可逆) — res.index 为 buttons 下标 (取消=0/移除=1), 仅 index===1 走 unregister
    this.getUIContext().getPromptAction().showDialog({
      title: this.rs('account_remove', '移除账号'),
      message: this.rs('account_remove_confirm', '移除「%1$s」？该账号的本地会话数据将被清除。',
        a.name.length > 0 ? a.name : this.rs('account_default_name', '账号')),
      buttons: [
        { text: this.rs('infoact_dialog_cancel', '取消'), color: $r('app.color.pc_text_secondary') },
        { text: this.rs('remove', '移除'), color: $r('app.color.pc_red') },
      ],
    }).then((res: promptAction.ShowDialogSuccessResponse) => {
      if (res.index === 1) {
        // 移除账号只走 AccountManager.unregister 一条路径 (内部已含 client.close + 清盘);
        // 原 c.close() + clearAccountData 双重关闭会重建僵尸客户端 (仍留在 accounts map 空转),
        // 且 clearAccountData 未 await, 其删目录与 purgeAccountDir 并发删同一目录
        AccountManager.getInstance().unregister(a.index);
        this.refresh();
      }
    }).catch(() => {
      // R53: showDialog 拒绝路径兜底 (异常/弹窗被取消等场景), 不置灰不阻塞; 与 addAccount 失败提示同款
      // 鸿蒙 API: getUIContext().getPromptAction().showToast — 轻量气泡提示, 自动消隐不阻塞交互 (API 10+)
      this.getUIContext().getPromptAction().showToast({ message: this.rs('account_remove_failed', '移除账号失败') });
    });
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
        Text(this.rs('account', '账号'))
          .fontSize(16)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.pc_text'))
          // 卡片无水平 padding, 标题需与行内图标列 (left 14) 对齐, 否则贴卡片左缘
          .margin({ left: 14 })

        // 账号列表
        Scroll() {
          Column() {
            ForEach(this.accounts, (a: AccountInfo) => {
              Row() {
                Text((a.name.length > 0 ? a.name : this.rs('account', '账号')).charAt(0))
                  .width(36)
                  .height(36)
                  .fontSize(14)
                  .fontColor(Color.White)
                  .textAlign(TextAlign.Center)
                  .backgroundColor(avatarColorByName(a.name))
                  .borderRadius(18)
                Column() {
                  Text(a.name.length > 0 ? a.name : this.rs('account_tgoh_name', 'TGOH 账号'))
                    .fontSize(14)
                    .fontColor($r('app.color.pc_text'))
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                  Text(a.username.length > 0 ? '@' + a.username : (a.phone.length > 0 ? a.phone : this.rs('account', '账号 ') + a.index))
                    .fontSize(11)
                    .fontColor($r('app.color.pc_text_hint'))
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                }
                .layoutWeight(1)
                .margin({ left: 10 })
                .alignItems(HorizontalAlign.Start)

                if (a.index === TDLibService.getInstance().getActiveIndex()) {
                  Row({ space: 8 }) {
                    // FIX-33g: 当前账号 Premium 徽标 (isPremiumUser: updateUser 驱动缓存;
                    // 非活跃账号无 per-account premium 快照不显示 — 联动待办见文件头注释)
                    if (this.activePremium) {
                      Text('⭐')
                        .fontSize(13)
                    }
                    if (this.activeUnread > 0) {
                      // 当前账号未读总数徽标 (99+ 截断; 数据源 Dialogs.totalUnreadCount, 随 updateUnreadMessageCount 实时刷新)
                      Text(this.activeUnread > 99 ? '99+' : String(this.activeUnread))
                        .fontSize(11)
                        .fontColor(Color.White)
                        .backgroundColor($r('app.color.pc_red'))
                        .borderRadius(9)
                        .padding({ left: 6, right: 6, top: 2, bottom: 2 })
                    }
                    Text('✓')
                      .fontSize(16)
                      .fontColor($r('app.color.pc_accent'))
                  }
                } else {
                  Row({ space: 8 }) {
                    // FIX-26-1: 非活跃账号未读徽标 (R32 收口: 提取 @Builder, ArkTS build 内禁 const)
                    this.unreadBadge(this.inactiveUnread[a.index] ?? 0)
                    Text(this.rs('remove', '移除'))
                      .fontSize(12)
                      .fontColor($r('app.color.pc_red'))
                      .padding({ left: 10, right: 10, top: 5, bottom: 5 })
                      // TapGesture 消费点击不冒泡到行 onClick (原: 点移除同时触发 switchTo 切到该账号)
                      .gesture(TapGesture().onAction(() => { this.removeAccount(a); }))
                  }
                }
              }
              .width('100%')
              .height(56)
              .padding({ left: 14, right: 14 })
              .backgroundColor(this.hoveredIdx === a.index ? $r('app.color.pc_hover') : Color.Transparent)
              .onHover((h: boolean) => { this.hoveredIdx = h ? a.index : -1; })
              .animation({ duration: 120, curve: Curve.EaseOut })
              .onClick(() => { this.switchTo(a.index); })
            }, (a: AccountInfo) => String(a.index))
          }
          .width('100%')
        }
        .width('100%')
        .constraintSize({ maxHeight: 260 })
        .margin({ top: 10 })
        .scrollBar(BarState.Off)

        // 添加账号 (达 MAX_ACCOUNTS 上限置灰; 点击仍可达 addAccount 守卫提示;
        // R54 F29: 上限时行尾追加静态提示, 禁用原因无需点击即自解释 — 与点击 toast 双保险)
        Row() {
          Text('＋').fontSize(18).width(36).textAlign(TextAlign.Center)
          Text(this.rs('account_add', '添加账号')).fontSize(14).fontColor($r('app.color.pc_text')).margin({ left: 10 })
          Blank()
          if (this.accounts.length >= MAX_ACCOUNTS) {
            Text(this.rs('account_add_max', '最多可添加 3 个账号'))
              .fontSize(11)
              .fontColor($r('app.color.pc_text_hint'))
              .maxLines(1)
          }
        }
        .width('100%')
        .height(48)
        .padding({ left: 14, right: 14 })
        .opacity(this.accounts.length >= MAX_ACCOUNTS ? 0.4 : 1)
        .onClick(() => { this.addAccount(); })

        Divider().color($r('app.color.pc_divider'))

        // 编辑资料
        Row() {
          Row() {
            SymbolGlyph(SYM_EDIT)
              .fontSize(16)
          }
          .width(36)
          .height(36)
          .justifyContent(FlexAlign.Center)
          Text(this.rs('edit_profile', '编辑资料')).fontSize(14).fontColor($r('app.color.pc_text')).margin({ left: 10 })
          Blank()
        }
        .width('100%')
        .height(48)
        .padding({ left: 14, right: 14 })
        .onClick(() => {
          // 仅打开编辑资料 (onClose 现在只收起切换面板, 不再误关整个设置抽屉)
          this.onEditProfile();
        })

        // 返回设置页 (退出登录在设置抽屉内, 原"退出登录"文案会误以为本行即登出)
        Row() {
          Text(this.rs('account_back_settings', '返回设置页')).fontSize(14).fontColor($r('app.color.pc_text'))
          Blank()
        }
        .width('100%')
        .height(48)
        // 左缩进 60 = 行内边距 14 + 36 图标列 + 10 间距, 文字与上方各行文字竖线对齐; 行内边距随兄弟行 14
        .padding({ left: 60, right: 14 })
        .onClick(() => { this.onClose(); })
      }
      .width('92%')
      .constraintSize({ maxWidth: 340 })
      .padding({ top: 18, bottom: 8 })
      .backgroundColor($r('app.color.pc_header'))
      .borderRadius(14)
      .shadow({ radius: 32, color: $r('app.color.pc_shadow') })
      .alignItems(HorizontalAlign.Start)
    }
    .width('100%')
    .height('100%')
  }
}
import { InfoScreen } from '@tgoh/settings';
import { SettingsScreen } from '@tgoh/settings';
import { GiftPanel } from '@tgoh/settings';
import { ProxySettingsPanel } from '@tgoh/settings';
import { ContactsPanel } from '@tgoh/dialogs';
import { CallLogPanel } from '@tgoh/dialogs';
import { NewChatPanel } from '@tgoh/dialogs';
import { SharePickPanel } from '@tgoh/uicomponents';
import { ChatSearchPanel } from '@tgoh/search';
import { CallScreen } from '@tgoh/uicomponents';
import { SharedMediaPanel } from '@tgoh/history';
import { PCOverlay } from '@tgoh/uicomponents';
import { SavedTopicsPanel } from '../info/SavedTopicsPanel';
import { LayoutController } from './LayoutController';
import { rs } from '@tgoh/core';

/**
 * 主窗口覆盖层集合 (从 MainWindow build 覆盖层段拆出):
 * 设置 (宽屏左抽屉 / 手机 Sheet) / 主菜单 / 礼物 / 联系人 / 通话记录 / 新建聊天 /
 * 手机会话详情覆盖层 / 共享媒体 / 已保存子区 / 会话内搜索 / 代理设置 / 系统分享 / 通话。
 * 浮层状态 (modalPage/showInfoOverlay/showCall 等) 由 MainWindow 持有, 经 props 下发,
 * 关闭等动作经回调上抛; 本组件只做"状态 → 覆盖层渲染"映射, 不读写页面状态。
 */
@ComponentV2
export struct MainWindowOverlays {
  /** 窗口实际宽度 (设置抽屉/搜索面板宽度上限换算) */
  @Param windowWidth: number = 1280;
  /** 布局单一真源 (契约 §2.1.B: 窗口级弹层形态只读 LayoutController): MainWindow 下发同源引用,
   *  本组件直读 layoutCtrl.forceSingle 判定设置面板承载 — true → bindSheet LARGE, false → 左抽屉;
   *  移除 phoneForm boolean 代理 (与 MainWindowColumns @Param layoutCtrl 同范式,
   *  @ObservedV2 @Trace 属性变更自动触发本组件 @Monitor/渲染) */
  @Param @Require layoutCtrl: LayoutController;
  /** 模态浮层路由收敛 — 互斥布尔 → 单一 modalPage (''|mainMenu|settings|gift|contacts|callLog|newChat|sharedMedia|savedTopics|chatSearch|proxy|sharePick)。
   *  结构上保证互斥 (单一取值), 消除"多浮层叠加"缺陷; showCall/showInfoOverlay 语义特殊保留独立布尔。 */
  @Param modalPage: string = '';
  @Param shareContent: string = '';
  @Param shareIsText: boolean = true;
  /** 设置抽屉直达子面板页名 (TGEvent.OpenSettings payload.page; 仅本次打开生效, 抽屉关闭后 MainWindow 复位) */
  @Param settingsInitialPage: string = '';
  /** R24 33e-b: 礼物领取面板参数 (modalPage='gift' 分支渲染) */
  @Param giftCode: string = '';
  @Param giftChatId: number = 0;
  @Param giftMessageId: number = 0;
  @Param giftText: string = '';
  @Param giftFrom: string = '';
  @Param giftMonths: number = 0;
  /** 手机 1 栏模式 — 点击聊天标题打开会话详情覆盖层 (Android 同款, PC 有右栏无需) */
  @Param showInfoOverlay: boolean = false;
  /** 通话覆盖层 (来电/接听/发起 → CallScreen) */
  @Param showCall: boolean = false;
  @Param callPeerId: number = 0;
  @Param callPeerName: string = '';
  @Param callIsVideo: boolean = false;
  /** 当前会话 id (会话内搜索面板 chatId; MainWindow.currentChatId 下发) */
  @Param chatSearchChatId: number = 0;
  /** X16: 新建聊天面板直达子模式 (0=菜单 1=建群 3=建频道; Ctrl+Shift+N/C 快捷键; 面板每次
   *  打开重建, NewChatPanel.aboutToAppear 一次性消费) */
  @Param newChatMode: number = 0;
  /** X16: 会话内搜索日期入口标志 (Ctrl+D; ChatSearchPanel 挂载时消费 → 展开高级筛选日期区) */
  @Param chatSearchFocusDate: boolean = false;
  /** 关闭全部模态浮层 (modalPage='') */
  @Param onCloseModal: () => void = () => {};
  /** R61: 主菜单项点击回调 (index: 0设置 1新建聊天 2联系人 3通话记录 4归档; MainWindow 置 modalPage) */
  @Param onMainMenuPick: (index: number) => void = () => {};
  /** 关闭系统分享面板 (modalPage='' 并清空待分享内容) */
  @Param onCloseSharePick: () => void = () => {};
  /** 关闭手机会话详情覆盖层 (showInfoOverlay=false) */
  @Param onCloseInfoOverlay: () => void = () => {};
  /** 关闭通话覆盖层 (CallScreen onEnd → showCall=false) */
  @Param onCloseCall: () => void = () => {};
  /** 手机详情覆盖层 → 共享媒体入口 (关闭覆盖层 + 提示宽屏使用) */
  @Param onInfoOverlayOpenSharedMedia: () => void = () => {};
  /** 手机详情覆盖层 → 会话内搜索入口 (关闭覆盖层并打开搜索浮层) */
  @Param onInfoOverlayOpenChatSearch: () => void = () => {};

  /** 设置面板手机 Sheet 开关 (手机/折叠展开形态 bindSheet LARGE 承载; 平板/2in1 宽屏走左抽屉
   *  PCOverlay 分支)。@Local 驱动 Sheet 显隐 (坑 #5: 显隐必须是可追踪字段), 与 modalPage 同源同步,
   *  关闭经 onWillDismiss 复位 (坑 #12: Sheet 关闭必复位 @Local)。 */
  @Local settingsSheetOpen: boolean = false;

  /** v3 契约 §2.1: modalPage 离开 settings → 复位手机 Sheet 开关 (SettingsScreen 内 onClose →
   *  onCloseModal 路径依赖此复位收起 Sheet)。设置抽屉子面板开合已由 SettingsPanel 自管
   *  (hasSettingsSubPanel/closeSettingsSubPanel 查询, BackDispatcher 第 6 层分层), 本组件
   *  不再 setSettingsSubPanelOpen 写入粘滞布尔 (旧 F2-17 上抛链已删除) */
  @Monitor('modalPage')
  private onModalPageChanged(): void {
    if (this.modalPage !== 'settings') {
      // 离开设置: 复位手机 Sheet 开关 (SettingsScreen 内 onClose → onCloseModal 路径依赖此复位收起 Sheet)
      this.settingsSheetOpen = false;
    } else if (this.layoutCtrl.forceSingle) {
      // 手机/折叠展开形态: 设置面板改 bindSheet LARGE (契约 §2.1.A / REFERENCE §3.9); 宽屏保留左抽屉
      this.settingsSheetOpen = true;
    }
  }

  /** 形态切换 (手机 ↔ 平板/2in1) 时同步设置面板承载: Sheet ↔ 左抽屉互切,
   *  防止「Sheet 还开着 + PCOverlay 抽屉同显」/「抽屉消失后 Sheet 未接替」两种残留
   *  (真源 layoutCtrl.forceSingle @Trace 属性变更自动触发本监听, 折叠屏展开/闭合实时联动) */
  @Monitor('layoutCtrl.forceSingle')
  private onForceSingleChanged(): void {
    if (this.modalPage === 'settings') {
      this.settingsSheetOpen = this.layoutCtrl.forceSingle;
    }
  }

  /** 设置面板 Sheet 内容 (与宽屏左抽屉同一套 SettingsScreen 行组件 — 契约 §6「同一套行组件」,
   *  不为手机形态另写一份设置行)。子面板开合由 SettingsPanel 自管查询 (v3 契约 §2.1,
   *  BackDispatcher 第 6 层经 hasSettingsSubPanel()/closeSettingsSubPanel() 分层), 不再上抛 */
  @Builder
  private settingsSheetBuilder() {
    SettingsScreen({
      initialPage: this.settingsInitialPage,
      onClose: () => {
        this.onCloseModal();
      }
    })
  }

  /** R61: 主菜单项 (图标 + 文案, 40vp 项高; 点击上抛 index; 项间无分割线, 仅标题下一条 Divider) */
  @Builder
  private menuItem(icon: string, label: string, index: number) {
    Row() {
      Text(icon).fontSize(16).width(28).textAlign(TextAlign.Center)
      Text(label).fontSize(14).fontColor($r('app.color.pc_text'))
    }
    .width('100%')
    .height(40)
    .padding({ left: 14, right: 14 })
    .onClick(() => {
      this.onMainMenuPick(index);
    })
  }

  build() {
    // ===== 覆盖层统一骨架 (PCOverlay: 遮罩+进出场动画; 面板自身过渡在内容内声明) =====
    // 注: 本层无背景无手势, 全空时不参与触摸测试, 不拦截下层分栏点击 (官方: 透明组件不触发收集)
    Stack() {
      // 设置 (契约 §6 / REFERENCE §3.9): 手机/折叠展开形态 → bindSheet LARGE (settingsSheetBuilder 分支);
      // 平板/2in1 宽屏保留左侧抽屉, 与手机 Sheet 共用同一套 SettingsScreen 行组件, 不复制两份。
      if (this.modalPage === 'settings' && !this.layoutCtrl.forceSingle) {
        PCOverlay({
          onClose: () => { this.onCloseModal(); }
        }) {
          Column() {
            SettingsScreen({
              initialPage: this.settingsInitialPage,
              onClose: () => {
                this.onCloseModal();
              }
            })
          }
          .width(Math.min(380, this.windowWidth * 0.9))
          .height('100%')
          .backgroundColor($r('app.color.pc_header'))
          // 沉浸式: 毛玻璃抽屉顶栏透出状态栏 (对齐 TGChatHeader/TGSidebarHeader)
          .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP])
          .border({ width: { right: 1 }, color: $r('app.color.pc_divider') })
          .position({ x: 0, y: 0 })
          .transition(TransitionEffect.translate({ x: -160 }).combine(TransitionEffect.OPACITY).animation({ duration: 220, curve: Curve.EaseOut }))
        }
      }

      // R61 (00-VERIFY P2): 主菜单自绘浮层 — 替换系统 showActionMenu (仅文本、无图标、
      // 项距稀疏); 左上角锚定卡片, 图标 + 紧凑项距 + 分割线
      // 契约 §3.11「主菜单 → bindMenu 或 ActionSheet」评估 (第 5 波: 保留;
      // 第 6 波 Menu.show 迁移评估 — 结论: 保留 + 迁移条件, 见下):
      // · bindMenu 是绑定组件的手势菜单, 弹出锚点 = 绑定组件 boundRect; 主菜单唯一触发
      //   入口是左栏顶栏齿轮 (TGSidebarHeader.ets:115 → MainWindow.ets:1349 onSettings 上抛),
      //   按钮在依赖文件, 本覆盖层组件无法挂载; 挂全屏根 Stack 则锚点错位 (弹在组件下方=屏底),
      //   且覆盖层骨架 hitTestBehavior(None) 无手势语义;
      // · Menu.show 编程式菜单: 本机 SDK (HarmonyOS 26.0.0 Beta1, API 26) 声明中不存在 —
      //   MenuInterface 仅构造方法, 全 SDK 声明 grep "Menu\.show" 零命中 (SDK 文件
      //   component/menu.d.ts 实证), 迁移前提不成立, 不引入伪 API 依赖;
      // · 唯一编程式替代 promptAction.showActionMenu (API 9+): buttons 仅 {text,color}
      //   无图标 (1–6 项), 即 R61 弃用系统菜单的同因 — 丢 PC 图标功能全集, 舍;
      // · 保留现状: 卡片框可见已达标 (P0 验收), 点外遮罩关闭/图标/紧凑项距/分割线交互闭环,
      //   该舍就舍, 不推倒成熟无问题的现状。
      // 迁移条件 (有真机条件再评估, 四条全满足才迁, 否则维持自绘):
      //   ① 未来 SDK 提供编译期可用的官方编程式菜单 API; ② 真机验证全屏窗口下锚点坐标
      //   (左上角 16,64 等效)、点外关闭、层级不被分栏覆盖、与骨架 HitTestMode.None 共存;
      //   ③ 显隐 @Local 驱动 + onDisappear 复位 (坑 #12) 或官方 onClose 回调闭环;
      //   ④ 图标与项距不低于现状 (PC 功能全集保留, 契约「功能一个不删」)。
      if (this.modalPage === 'mainMenu') {
        PCOverlay({
          onClose: () => { this.onCloseModal(); }
        }) {
          Column() {
            Text(rs('main_menu', '主菜单'))
              .fontSize(15)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('app.color.pc_text'))
              .padding({ top: 16, bottom: 12 })
            Divider().color($r('app.color.pc_divider'))
            this.menuItem('⚙️', rs('settings_title', '设置'), 0)
            this.menuItem('✏️', rs('new_chat_menu', '新建聊天'), 1)
            this.menuItem('👤', rs('contacts_title', '联系人'), 2)
            this.menuItem('📞', rs('call_log_title', '通话记录'), 3)
            this.menuItem('🗂', rs('archive', '归档'), 4)
          }
          .width(240)
          .borderRadius(14)
          .backgroundColor($r('app.color.pc_header'))
          .shadow({ radius: 24, color: $r('app.color.pc_shadow'), offsetY: 8 })
          .clip(true)
          .position({ x: 16, y: 64 })
          .transition(TransitionEffect.translate({ y: -8 }).combine(TransitionEffect.OPACITY).animation({ duration: 160, curve: Curve.EaseOut }))
        }
      }

      if (this.modalPage === 'gift') {
        // R24 33e-b: 礼物领取面板 (GiftPanel 自带 PCPageShell, 侧栏样式同 settings)
        PCOverlay({
          onClose: () => { this.onCloseModal(); }
        }) {
          Column() {
            GiftPanel({
              initCode: this.giftCode,
              giftText: this.giftText,
              giftFrom: this.giftFrom,
              giftMonths: this.giftMonths,
              giveawayChatId: this.giftChatId,
              giveawayMessageId: this.giftMessageId,
              onClose: () => { this.onCloseModal(); },
            })
          }
          .width(Math.min(380, this.windowWidth * 0.9))
          .height('100%')
          .backgroundColor($r('app.color.pc_header'))
          .border({ width: { right: 1 }, color: $r('app.color.pc_divider') })
          .position({ x: 0, y: 0 })
          .transition(TransitionEffect.translate({ x: -160 }).combine(TransitionEffect.OPACITY).animation({ duration: 220, curve: Curve.EaseOut }))
        }
      }

      // 联系人模态
      if (this.modalPage === 'contacts') {
        PCOverlay({
          onClose: () => { this.onCloseModal(); }
        }) {
          ContactsPanel({
            onClose: () => { this.onCloseModal(); }
          })
        }
      }

      // 通话记录模态 (31-5 R29 FIX-A6: 主菜单"通话记录"入口 → CallLogPanel, tdesktop CallsBox 1:1)
      if (this.modalPage === 'callLog') {
        PCOverlay({
          onClose: () => { this.onCloseModal(); }
        }) {
          CallLogPanel({
            onClose: () => { this.onCloseModal(); }
          })
        }
      }

      // 新建聊天模态
      if (this.modalPage === 'newChat') {
        PCOverlay({
          onClose: () => { this.onCloseModal(); }
        }) {
          NewChatPanel({
            initialMode: this.newChatMode,
            onClose: () => { this.onCloseModal(); }
          })
        }
      }

      // 手机会话详情覆盖层 (点击聊天标题打开, 从右侧滑入)
      if (this.showInfoOverlay) {
        PCOverlay({
          onClose: () => { this.onCloseInfoOverlay(); }
        }) {
          Column() {
            InfoScreen({
              onClose: () => {
                this.onCloseInfoOverlay();
              },
              onOpenSharedMedia: () => {
                this.onInfoOverlayOpenSharedMedia();
              },
              onOpenChatSearch: () => {
                this.onInfoOverlayOpenChatSearch();
              }
            })
          }
          .width('100%')
          .height('100%')
          .backgroundColor($r('app.color.pc_bg'))
          // 沉浸式: 手机详情覆盖层顶栏透出状态栏
          .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP])
          .transition(TransitionEffect.translate({ x: '100%' }).combine(TransitionEffect.OPACITY).animation({ duration: 220, curve: Curve.EaseOut }))
        }
      }

      // 手机会话详情 → 共享媒体覆盖层 (手机无 4 栏扩展列, 全屏承载; 骨架仿 showInfoOverlay 分支)
      if (this.modalPage === 'sharedMedia') {
        PCOverlay({
          onClose: () => { this.onCloseModal(); }
        }) {
          Column() {
            SharedMediaPanel({
              onClose: () => { this.onCloseModal(); }
            })
          }
          .width('100%')
          .height('100%')
          .backgroundColor($r('app.color.pc_bg'))
          // 沉浸式: 共享媒体全屏覆盖层顶栏透出状态栏
          .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP])
          .transition(TransitionEffect.translate({ x: '100%' }).combine(TransitionEffect.OPACITY).animation({ duration: 220, curve: Curve.EaseOut }))
        }
      }

      // 已保存消息子区列表 (FIX-24b; 收藏夹顶栏书签按钮 → modalPage='savedTopics';
      // 骨架仿 chatSearch 分支: 左对齐侧栏, 手机全宽, 宽屏封顶 460)
      if (this.modalPage === 'savedTopics') {
        PCOverlay({
          onClose: () => { this.onCloseModal(); }
        }) {
          Column() {
            SavedTopicsPanel({
              onClose: () => { this.onCloseModal(); }
            })
          }
          .width(Math.min(460, this.windowWidth))
          .height('100%')
          .backgroundColor($r('app.color.pc_header'))
          // 沉浸式: 面板顶栏透出状态栏
          .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP])
          .border({ width: { right: 1 }, color: $r('app.color.pc_divider') })
          // 左锚定: PCOverlay 根 Stack 默认居中, 缺位会让侧栏在宽屏居中悬浮 (同 settings/gift 分支)
          .position({ x: 0, y: 0 })
        }
      }

      // 会话内搜索浮层
      if (this.modalPage === 'chatSearch') {
        PCOverlay({
          onClose: () => { this.onCloseModal(); }
        }) {
          Column() {
            ChatSearchPanel({
              chatId: this.chatSearchChatId,
              focusDate: this.chatSearchFocusDate,
              onClose: () => { this.onCloseModal(); }
            })
          }
          // 会话内搜索面板宽度 — 手机全宽, 宽屏封顶 480 (原固定 60% 在手机上过窄)
          .width(Math.min(480, this.windowWidth))
          .height('100%')
          .backgroundColor($r('app.color.pc_header'))
          // 沉浸式: 搜索面板顶栏透出状态栏
          .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP])
          .border({ width: { right: 1 }, color: $r('app.color.pc_divider') })
          // 左锚定: PCOverlay 根 Stack 默认居中, 缺位会让侧栏在宽屏居中悬浮 (同 settings/gift 分支)
          .position({ x: 0, y: 0 })
        }
      }

      // 代理设置模态
      if (this.modalPage === 'proxy') {
        PCOverlay({
          onClose: () => { this.onCloseModal(); }
        }) {
          ProxySettingsPanel({
            onClose: () => { this.onCloseModal(); }
          })
        }
      }

      // 9F: 系统分享接收面板 (浏览器/相册/备忘录等分享到 TGOH → 选目标会话发送)
      if (this.modalPage === 'sharePick') {
        SharePickPanel({
          shareContent: this.shareContent,
          isText: this.shareIsText,
          onClose: () => {
            this.onCloseSharePick();
          }
        })
      }

      // 通话覆盖层 (来电/接听/呼出 → CallScreen 全屏)
      if (this.showCall) {
        CallScreen({
          peerId: this.callPeerId,
          peerName: this.callPeerName,
          isVideo: this.callIsVideo,
          onEnd: () => {
            this.onCloseCall();
          }
        })
      }
    }
    .width('100%')
    .height('100%')
    // 关键: 覆盖层常驻骨架必须显式声明不拦截触摸 — 全屏透明层会吞掉下层
    // 分栏的全部点击 (hilog 命中测试停在 page 根, 会话行收不到事件)。
    // HitTestMode.None: 自身不参与命中测试, 子节点 (PCOverlay 遮罩等) 正常响应。
    .hitTestBehavior(HitTestMode.None)
    // 设置面板手机形态 (契约 §2.1.A / REFERENCE §3.9): bindSheet LARGE 全屏承载,
    // 与 SettingsPanel 子页 Sheet (SettingsPanel.ets:710 同款 detents/showClose/dragBar) 同范式;
    // onWillDismiss 复位 @Local + 复位 modalPage (保证下次打开 @Monitor 可重弹, 坑 #12), onDisappear 双保险。
    // 形态真源 = layoutCtrl.forceSingle (契约 §2.1.B: 弹层形态只读 LayoutController, 直读不再经 boolean 代理)
    .bindSheet($$this.settingsSheetOpen, this.settingsSheetBuilder(), {
      detents: [SheetSize.LARGE],
      showClose: true,
      dragBar: true,
      onWillDismiss: (action: DismissSheetAction) => {
        action.dismiss();
        this.settingsSheetOpen = false;
        this.onCloseModal();
      },
      onDisappear: () => { this.settingsSheetOpen = false; }
    })
  }
}

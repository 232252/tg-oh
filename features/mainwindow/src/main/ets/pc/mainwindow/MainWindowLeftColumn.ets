import { DialogsScreen } from '@tgoh/dialogs';
import { TGSidebarHeader } from '../../ui/panels/TGSidebarHeader';
import { TGConnBadge } from '../../ui/panels/TGConnBadge';
import { LEFT_DEFAULT } from './WindowLayout';

/**
 * 左栏: 汉堡菜单 + 搜索 + 会话列表 (+ 宽屏代理状态栏)。
 * 由文件级 @Builder 重建为 @ComponentV2 (根因修复: 文件级 @Builder 传 class 实例
 * 属按值传递, 状态变量改变不引起 @Builder 内 UI 刷新 — 官方 arkts-builder.md:119/210;
 * 组件化后值字段 @Param 简单类型直传, 回调 @Param 函数类型随父重渲染重新赋值)。
 */
@ComponentV2
export struct LeftColumn {
  @Param focusTick: number = 0;
  @Param prefillQuery: string = '';
  @Param showActions: boolean = false;
  @Param connState: string = 'ready';
  @Param proxyActive: boolean = false;
  @Param showLeft: boolean = false;
  @Param leftWidth: number = LEFT_DEFAULT;
  /** R55 T2-4 联动: xl 文件夹侧边栏显隐 (契约 §2.1.B 唯一宽源) — MainWindowColumns 透传
   *  layoutCtrl.showFolderBar (recompute 原子算出), 转给 DialogsScreen 判定文件夹横条显隐,
   *  与侧边栏恒同源 (原 DialogsScreen 本地 1200vp 窗口宽镜像已收敛, 见 DialogsScreen @Param) */
  @Param showFolderBar: boolean = false;
  // ===== 回调 (@Param 函数类型: 父组件重渲染时重新赋值, 不参与依赖追踪) =====
  @Param onSelect: (id: number) => void = () => {};
  @Param onSettings: () => void = () => {};
  @Param onSaved: () => void = () => {};
  @Param onNewChat: () => void = () => {};
  @Param onContacts: () => void = () => {};
  @Param onOpenProxy: () => void = () => {};
  @Param onRetryConnection: () => void = () => {};

  build() {
    Column() {
      // 左栏顶栏 (汉堡菜单 + 全局搜索 + 保存消息/新建/联系人快捷入口, 组件化 → TGSidebarHeader)
      TGSidebarHeader({
        focusTick: this.focusTick,
        prefillQuery: this.prefillQuery,
        showActions: this.showActions,
        onSettings: () => {
          this.onSettings();
        },
        onSaved: () => {
          this.onSaved();
        },
        onNewChat: () => {
          this.onNewChat();
        },
        onContacts: () => {
          this.onContacts();
        }
      })

      // 新架构会话列表 (V2 状态 + 设计系统 + @ReusableV2 行)
      // layoutWeight(1): 占满顶栏与底部状态栏之间的剩余空间, 否则 Column 内 List 无确定高度无法滑动
      // R54 F20: compact=!showLeft 派生 (与 MainWindowColumns 中 ChatColumn compact 同源:
      // 手机 1 栏 showLeft=false 全屏 / PC 分栏 showLeft=true 窄栏), 驱动会话列表动态 cachedCount
      DialogsScreen({
        onSelect: (id: number) => { this.onSelect(id); },
        compact: !this.showLeft,
        showFolderBar: this.showFolderBar
      })
        .layoutWeight(1)

      // 宽屏左下角连接+代理状态 (2栏以上; 1栏时入口在设置抽屉, 组件化 → TGConnBadge)
      if (this.showLeft) {
        TGConnBadge({
          connState: this.connState,
          proxyActive: this.proxyActive,
          variant: 'bar',
          onTap: () => {
            this.onOpenProxy();
          },
          onRetry: () => {
            this.onRetryConnection();
          }
        })
      }
    }
    .width(this.showLeft ? this.leftWidth : '100%')
    .height('100%')
  }
}

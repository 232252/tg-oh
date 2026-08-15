import { TGChatHeader } from '../../ui/panels/TGChatHeader';
import { ChatScreen } from '@tgoh/history';
import { SYM_DOWNLOAD } from '@tgoh/uicomponents';
import { rs, UiStore } from '@tgoh/core';

/**
 * 中栏: 标题 + 消息区 (+ ≥3栏时右下角代理圆钮)。
 * 由文件级 @Builder 重建为 @ComponentV2 (根因修复: 文件级 @Builder 传 class 实例
 * 属按值传递, 状态变量改变不引起 @Builder 内 UI 刷新 — 官方 arkts-builder.md:119/210;
 * 组件化后值字段 @Param 简单类型直传 (数据源=父组件状态变量, 天然合法),
 * 回调 @Param 函数随父重渲染重新赋值。@Builder 按引用需"单参数+直接对象字面量"。
 */
@ComponentV2
export struct ChatColumn {
  /** P0 打开链 (契约 §4.2): 中栏渲染真源 — 直读 UiStore.selectedChatId/generation,
   *  不再依赖父组件 @Param 链透传; 同会话重复点由 UiStore.generation 驱动下游重开 (REFERENCE §3.4)。 */
  @Local uiStore: UiStore = UiStore.getInstance();
  @Param title: string = '';
  @Param subtitle: string = '';
  @Param isTyping: boolean = false;
  @Param backVisible: boolean = false;
  @Param titleClickable: boolean = false;
  /** 顶栏头像按钮显隐 (L2: 2/3/4栏显示, 点击开详情列; 1栏返回键替代) */
  @Param avatarVisible: boolean = false;
  @Param showMore: boolean = false;
  @Param showCall: boolean = false;
  /** 顶栏语音聊天按钮显隐 (R15-37g: 群/频道且 通话进行中 或 我可管理视频通话) */
  @Param showVoiceChat: boolean = false;
  /** 收藏夹会话顶栏「子区」按钮显隐 (FIX-24b) */
  @Param showSavedTopics: boolean = false;
  @Param infoVisible: boolean = true;
  @Param rightVisible: boolean = true;
  @Param infoCollapseVisible: boolean = false;
  @Param extCollapseVisible: boolean = false;
  @Param dragOver: boolean = false;
  @Param compact: boolean = false;
  // ===== 回调 (普通成员: 父组件重渲染时重新赋值, 不参与依赖追踪) =====
  @Param onTitleClick: () => void = () => {};
  @Param onSearch: () => void = () => {};
  @Param onCall: () => void = () => {};
  /** 视频通话 (R27 L11d: 顶栏通话按钮右键菜单「视频通话」→ MainWindow startCall(isVideo:true)) */
  @Param onCallVideo: () => void = () => {};
  /** 顶栏语音聊天按钮 → 打开群通话面板 (R15-37g; MainWindow 经 TGEvent.OpenGroupCall 分发) */
  @Param onOpenVoiceChat: () => void = () => {};
  /** 收藏夹顶栏子区按钮 → 打开子区列表面板 (FIX-24b) */
  @Param onOpenSavedTopics: () => void = () => {};
  @Param onMenuSearch: () => void = () => {};
  @Param onMenuMute: (seconds: number) => void = () => {};
  /** 标为已读/标为未读 (顶栏 ⋯ 菜单 → ChatActions.toggleMarkUnread) */
  @Param onMenuUnread: () => void = () => {};
  @Param onMenuPin: () => void = () => {};
  @Param onMenuClear: () => void = () => {};
  @Param onMenuDelete: () => void = () => {};
  @Param onInfoCollapse: () => void = () => {};
  @Param onExtCollapse: () => void = () => {};
  /** 文件拖放 (解析+发送; MainWindow → FileDropHelper) */
  @Param onDropFile: (event: DragEvent) => void = () => {};
  /** 拖拽进入/离开消息区 (拖放高亮开关) */
  @Param onDragOver: (over: boolean) => void = () => {};

  build() {
    Column() {
      // 聊天顶栏 (返回/标题/副标题/搜索/⋯菜单/详情列与扩展列收起, 组件化 → TGChatHeader)
      TGChatHeader({
        title: this.title,
        subtitle: this.subtitle,
        isTyping: this.isTyping,
        backVisible: this.backVisible,
        titleClickable: this.titleClickable,
        avatarVisible: this.avatarVisible,
        showMore: this.showMore,
        showCall: this.showCall,
        showVoiceChat: this.showVoiceChat,
        showSavedTopics: this.showSavedTopics,
        infoVisible: this.infoVisible,
        rightVisible: this.rightVisible,
        infoCollapseVisible: this.infoCollapseVisible,
        extCollapseVisible: this.extCollapseVisible,
        onTitleClick: () => {
          this.onTitleClick();
        },
        onSearch: () => {
          this.onSearch();
        },
        onCall: () => {
          this.onCall();
        },
        onCallVideo: () => {
          this.onCallVideo();
        },
        onOpenVoiceChat: () => {
          this.onOpenVoiceChat();
        },
        onOpenSavedTopics: () => {
          this.onOpenSavedTopics();
        },
        onMenuSearch: () => {
          this.onMenuSearch();
        },
        onMenuMute: (seconds: number) => {
          this.onMenuMute(seconds);
        },
        onMenuUnread: () => {
          this.onMenuUnread();
        },
        onMenuPin: () => {
          this.onMenuPin();
        },
        onMenuClear: () => {
          this.onMenuClear();
        },
        onMenuDelete: () => {
          this.onMenuDelete();
        },
        onInfoCollapse: () => {
          this.onInfoCollapse();
        },
        onExtCollapse: () => {
          this.onExtCollapse();
        }
      })

      Stack() {
        // ChatScreen (V2 外壳) 包装 HistoryPanel; compact 透传 (手机单栏模式)
        // P0 打开链 (契约 §4.2): chatId 渲染真源 = UiStore.selectedChatId
        // (群/频道恒负, 仅 0 视为未选中 — 第 5 波 chatId 守卫契约);
        // 选中会话 → HistoryPanel @Monitor 重开; 同会话重复点由 generation 驱动下游重开
        ChatScreen({ compact: this.compact, chatId: this.uiStore.selectedChatId })
        // 拖放高亮覆盖层 (文件拖入消息区时半透明提示)
        if (this.dragOver) {
          Column() {
            Row() {
              SymbolGlyph(SYM_DOWNLOAD)
                .fontSize(16)
                .fontColor([Color.White])
                .margin({ right: 6 })
              Text(rs('drop_release_to_send', '松开以发送文件'))
                .fontSize(16)
                .fontColor(Color.White)
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
            }
            .padding({ left: 24, right: 24, top: 10, bottom: 10 })
            .backgroundColor($r('app.color.pc_accent'))
            .borderRadius(20)
          }
          .width('100%')
          .height('100%')
          .justifyContent(FlexAlign.Center)
          .backgroundColor($r('app.color.pc_overlay'))
          .hitTestBehavior(HitTestMode.None)
        }
        // 注: 连接状态入口在左栏底部 TGConnBadge (bar 形态, ≥2栏) 与
        //     HistoryPanel 顶部 TGChatConnBar (1栏); 原消息栏右下角 dot 已移除
        //     (position 90%/86% 正好压住 Composer 发送按钮, 用户无法点发送)。
      }
      .width('100%')
      .layoutWeight(1)
      // 文件拖放目标 (PC 端拖拽发送; onDrop 经 UDMF 取 FileRecord.uri)
      .onDragEnter((event: DragEvent) => {
        this.onDragOver(true);
      })
      .onDragLeave(() => {
        this.onDragOver(false);
      })
      .onDrop((event: DragEvent) => {
        this.onDropFile(event);
      })
    }
    .width('100%')
    .height('100%')
  }
}

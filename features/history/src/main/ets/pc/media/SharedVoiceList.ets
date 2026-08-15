import { TGMessage, rs } from '@tgoh/core';
import { SYM_FORWARD, SYM_MIC, SYM_MUSIC_NOTE, SYM_PAUSE, SYM_PLAY, SYM_TRASH } from '@tgoh/uicomponents';
import { SharedMediaDataSource } from '@tgoh/core';

/**
 * 共享媒体 - 语音/音乐列表 (从 SharedMediaPanel.ets 拆出, 单一职责)
 * - LazyForEach 虚拟化单列列表: 行内 ⏸/▶ 播放指示 + 实时进度 + 当前播放行背景高亮 (父组件播放态经回调/单向同步注入)
 * - 语音与音乐共用行样式 (isMusic 切换图标/缺省名; 音乐 tab 走 audio filter, 修复 P0-3 音频不可见)
 * - 整行点击播放/暂停; 右键弹语音专属菜单 (播放/暂停 + 转发 + 删除, 修复 P1-11 误绑文件菜单)
 */
@ComponentV2
export struct SharedVoiceList {

  @Param ds: SharedMediaDataSource = new SharedMediaDataSource();
  /** 音乐模式 (true=音符图标/「音频」缺省名; false=麦克风图标/「语音消息」) */
  @Param isMusic: boolean = false;
  /** 面板级播放中状态 (父组件 voicePlaying 单向同步; 行尾 ⏸/▶ 指示) */
  @Param playing: boolean = false;
  /** 整行点击播放/暂停 (父组件: toggleVoice 流式优先/降级下载后播, MediaBubble 同款) */
  @Param onToggle: (m: TGMessage) => void = () => {};
  /** 该行是否为本面板当前播放目标 (路径比对, 父组件持有 MediaPlayer 路径状态) */
  @Param isCurrent: (m: TGMessage) => boolean = () => false;
  /** 行元信息文本 (父组件: 播放目标行实时进度 pos/dur, 其余时长+大小) */
  @Param metaText: (m: TGMessage) => string = () => '';
  /** 转发 (父组件: 拉起 ForwardPanel 浮层) */
  @Param onForward: (m: TGMessage) => void = () => {};
  /** 删除 (父组件: 撤回/仅本端确认对话框 + 重载列表) */
  @Param onDelete: (m: TGMessage) => void = () => {};
  /** 滚动到底加载下一页 */
  @Param onLoadMore: () => void = () => {};

  /** 语音行右键菜单: 播放/暂停 + 转发 + 删除 (语音专属, 不再误绑文件菜单) */
  @Builder
  voiceMenu(m: TGMessage) {
    Menu() {
      MenuItem({
        content: this.isCurrent(m) ? (this.playing ? rs('pause', '暂停') : rs('shared_voice_resume', '继续播放')) : rs('play', '播放'),
        startIcon: this.isCurrent(m) && this.playing ? SYM_PAUSE : SYM_PLAY
      })
        .onClick(() => { this.onToggle(m); })
      MenuItem({ content: rs('forward', '转发'), startIcon: SYM_FORWARD })
        .onClick(() => { this.onForward(m); })
      MenuItem({ content: rs('delete', '删除'), startIcon: SYM_TRASH })
        .onClick(() => { this.onDelete(m); })
    }
  }

  build() {
    // 语音/音乐列表 (LazyForEach 虚拟化)
    List() {
      LazyForEach(this.ds, (m: TGMessage) => {
        ListItem() {
          Row() {
            SymbolGlyph(this.isMusic ? SYM_MUSIC_NOTE : SYM_MIC)
              .fontSize(16)
              .width(32)
              .fontColor([$r('app.color.pc_text_secondary')])
            Column() {
              Text(m.mediaFileName.length > 0 ? m.mediaFileName :
                (this.isMusic ? rs('audio', '音频') : rs('voice_message', '语音消息')))
                .fontSize(13)
                .fontColor($r('app.color.pc_text'))
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
              // 播放目标行显示实时进度, 其余显示时长+大小
              Text(this.metaText(m))
                .fontSize(11)
                .fontColor($r('app.color.pc_text_hint'))
                .margin({ top: 2 })
            }
            .layoutWeight(1)
            .alignItems(HorizontalAlign.Start)
            .margin({ left: 6 })
            // 行尾播放指示 (当前行: ⏸播放/▶暂停, 其余: ▶待播; 下载移入右键菜单)
            Row() {
              SymbolGlyph(this.isCurrent(m) ? (this.playing ? SYM_PAUSE : SYM_PLAY) : SYM_PLAY)
                .fontSize(14)
                .fontColor([this.isCurrent(m) ? $r('app.color.pc_accent') : $r('app.color.pc_text_hint')])
            }
            .width(32)
            .height(32)
            .justifyContent(FlexAlign.Center)
          }
          .width('100%')
          .height(52)
          .padding({ left: 12, right: 12 })
          // 当前播放行背景高亮 (G02 播放态同步; 暂停时保持高亮, ⏸/▶ 图标区分播放/暂停)
          .backgroundColor(this.isCurrent(m) ? $r('app.color.pc_hover') : Color.Transparent)
          // 整行点击播放/暂停 (流式优先, 降级下载后播, MediaBubble toggleAudio 同款)
          .onClick(() => {
            this.onToggle(m);
          })
          // R6-09: ResponseType 非位标志, RightClick|LongPress 位或恒等 LongPress 不可用 —
          // 链式两次单值绑定 (先例 SharedMediaGrid:146-149), 触屏长按/桌面右键均出菜单
          .bindContextMenu(this.voiceMenu(m), ResponseType.RightClick)
          .bindContextMenu(this.voiceMenu(m), ResponseType.LongPress)
        }
      }, (m: TGMessage) => String(m.id))
    }
    .layoutWeight(1)
    .scrollBar(BarState.Off)
    .cachedCount(8)
    .onReachEnd(() => { this.onLoadMore(); })
  }
}

import { TDLibService, TDAuthState } from '../network/TDLibService';
import { tdUserToTGUser } from '../service/mapper/Chat';
import { TGUser } from '../model/Models';
import { AppConfig } from '../service/AppConfig';
import { SessionStore } from '../state/SessionStore';
import { UiStore } from '../state/UiStore';
import { AvatarLoader } from './AvatarLoader';
import { Dialogs } from './Dialogs';
import { History } from './History';
import { MediaStore } from './MediaStore';
import { FileRegistry } from './FileRegistry';
import { StoriesStore } from './StoriesStore';
import { NotificationCenter, TGEvent } from '../service/NotificationCenter';
import { Notifier } from '../system/Notifier';

/**
 * 会话级状态 (参照 tdesktop core/session 语义)
 * - 登录态由 TDLibService.onAuthState 分发 (Index 订阅切换 UI)
 * - loadMe(): getMe 缓存当前账号
 * - logout(): 清空数据层, 回到登录态
 */
export class Session {
  private static instance: Session;
  private me: TGUser | undefined;
  private meLoaded: boolean = false;

  static getInstance(): Session {
    if (!Session.instance) {
      Session.instance = new Session();
    }
    return Session.instance;
  }

  isReady(): boolean {
    return TDLibService.getInstance().getAuthState() === TDAuthState.Ready;
  }

  getMe(): TGUser | undefined {
    return this.me;
  }

  async loadMe(): Promise<TGUser | undefined> {
    if (this.meLoaded) return this.me;
    try {
      const u = await TDLibService.getInstance().getMe();
      this.me = tdUserToTGUser(u);
      this.meLoaded = true;
      // R49 F71 (R48 B05-01): 登录成功/账号就绪链写入当前账号 id — 多账号草稿本地兜底
      // key (draft_<uid>_<chatId>)/展示缓存 key/收藏夹标题本地化按账号隔离 (此前恒 0 串号)。
      // 覆盖: 启动恢复 (bootstrap)、首次登录、新账号登录 (Index.authCb 就绪分支)、
      // 切号刷新 (AccountManager.switchTo 显式调 loadMe, 见 Session.resetMe 清零注释)
      AppConfig.getInstance().setCurrentUserId(this.me.id);
    } catch (e) {
      this.me = undefined;
      // loadMe 失败兜底: 显式清当前账号 id (与下方 setCurrentUserId(0) 同模式),
      // 防"同客户端重登且 loadMe 失败"极端路径残留旧账号 id (常规路径 resetMe 已清 0)
      AppConfig.getInstance().setCurrentUserId(0);
    }
    return this.me;
  }

  async logout(): Promise<void> {
    try {
      await TDLibService.getInstance().logout();
    } catch (e) {
      // 登出失败也继续清理本地状态
    }
    this.resetMe();
    // 授权/连接状态真源同步清零 (契约 HARMONYOS-UI-REFERENCE.md §1.2, 遗留 #24 收尾):
    // 登出/清库后登录页步骤卡与连接条立即回到初始态, 不依赖 TDLib logOut 响应回调
    // (登出失败等极端路径下旧授权阶段残留会误导登录页); reset 只清字段不重订阅,
    // 重登后 updateAuthorizationState 事件经 AuthFacade 持久订阅自然回流
    SessionStore.getInstance().reset();
    // P2 遗留收尾 (契约 §4.2): 登出清打开链真源 — 防 selectedChatId/generation/jumpMessageId
    // 残留旧账号 (此前仅接 SessionStore.reset, 登出重登前登录页/列表仍挂旧会话; 与
    // AccountManager 切号 reset 同款对称; reset 只清字段不重订阅, 重登后打开链自然重建)
    UiStore.getInstance().reset();
    // 登出清查看器真源 + 停播 (契约 §4 切号清单, R7 闭环 #13): 与 AccountManager.switchTo
    // 对称 — 登出即关查看器 Cover (isOpen 翻 false), 语音/视频不得跨账号残留续播。
    // R64-V3 去直连: 经 TGEvent.PlaybackStopRequested 事件 — 消费方 @tgoh/video
    // MediaPlayer 自行 stop、MediaViewerSession 自行 close (core 不再直连播放器/查看器)
    NotificationCenter.getInstance().post(TGEvent.PlaybackStopRequested);
    // 头像缓存按账号隔离 (与 AccountManager.switchTo/restoreAll 对称): 登出后重登
    // 另一账号, 防旧账号头像路径跨账号残留 (reset 代际+1, 作废在途旧下载迟到回写)
    AvatarLoader.getInstance().reset();
    // R61 订阅改持久 (与 AccountManager.switchTo 同款语义): Dialogs/History 的
    // dispose() 只清内容与在途状态, 不退订 TDLib 监听器 — TDLibService 只分发活跃
    // 账号事件 (routeEvent 活跃判断), 数据层单例订阅跨账号恒有效, 重登后 update 事件
    // 经同订阅自然回流, 不存在旧回调叠加泄漏; 仅 StoriesStore.dispose 真正退订,
    // 重登由 Index 登录 Ready 链的 StoriesStore.start (subscribed 守卫) 恢复。
    // dispose 均保留: 清列表/在途/游标, 防旧账号数据跨账号残留
    Dialogs.getInstance().dispose();
    History.getInstance().dispose();
    // 媒体缓存按账号隔离: 登出后重登同号 fileId 已属新账号, 不 dispose 会串号媒体
    // (原: 仅 AccountManager.switchTo 走 dispose, logout 直登路径遗漏)
    MediaStore.getInstance().dispose();
    // R7 接线 (与 AccountManager.switchTo/addAccount 同款对称, 主控同步): FileRegistry
    // 底层条目按账号隔离 — 下载进度注册表/已确认区间表同清 (TDLib fileId 为 per-client
    // 命名空间, 旧账号残留区间可能给重登同名 fileId 过早"已确认可读"判定, 偶发多余降级);
    // clear() 幂等, 内部已含 ByteRangeMapRegistry.clear (R7 #24), 切号三路径
    // (switchTo/addAccount/logout) 账号隔离对称
    FileRegistry.get().clear();
    // 通知节流表按账号隔离 (与 AccountManager.switchTo 同款, R53 Y07): 登出后
    // lastNotifyByChat 残留旧账号 (chatId, 活跃 index) 条目, 同 index 重登另一账号时
    // 同 chatId 通知会被旧节流键误抑制; 顺带按当前账号重拉分域设置 (未登录时失败静默)
    Notifier.getInstance().resetForAccountSwitch();
    // R34 FIX-S1 (R33-L1 闭环): 故事数据同款账号隔离 — 登出退订 TDLib 故事事件 +
    // 清空缓存 (防重登后旧账号故事污染新账号横条); 与 Dialogs/History 不同, StoriesStore
    // 的 dispose 真正退订, 重登后由 Index 登录 Ready 链 (authCb/bootstrap) 的
    // StoriesStore.start 因 subscribed=false 恢复订阅 (EntryAbility 冷启动同款)
    StoriesStore.getInstance().dispose();
  }

  /**
   * 清除本地数据并登出 (设置页「清除本地数据」统一入口, 收敛自 SettingsPanel.doClearData 与
   * DataStoragePanel.clearLocalDatabase 两处重复链, R52 X22 / F048 P2):
   * 串行 await 两条异步链, 避免并发操作同一 TDLib 客户端:
   * logout 内部先 logOut 撤销服务端授权, 再删库重建 + 重置数据层 (Dialogs/History/MediaStore 等);
   * 其后 clearLocalData 再 close+删目录+重建 (授权密钥存于数据库目录, 清库后须重新登录)。
   * 若并发执行, logOut 响应可能被 close 竞争吞掉, 数据层 reset 永不执行 → 残留旧缓存。
   */
  async clearLocalDataAndLogout(): Promise<void> {
    await this.logout();
    await TDLibService.getInstance().clearLocalData();
  }

  /** 清除当前账号缓存 (多账号切换/登出时调用, 下一账号重新 getMe) */
  resetMe(): void {
    this.me = undefined;
    this.meLoaded = false;
    // R49 F71 (R48 B05-01): 切号/登出过渡期清当前账号 id — 防消费方 (草稿 key/缓存 key/
    // 收藏夹标题) 读到旧账号 id 串号; 切号后新账号 id 由 AccountManager.switchTo 显式
    // loadMe 写回 (ready→ready 直切不触发 getMe 的缓存已由本方法清空), 登出后保持 0
    AppConfig.getInstance().setCurrentUserId(0);
  }
}

// 多账号管理器 (tdesktop accounts 语义)
// - 账号注册表持久化: ${filesDir}/accounts.json (账号序号/名称/@username/手机号)
// - restoreAll(): 启动时为注册表中每个账号创建 TDLibClient + setup (数据库自动恢复会话)
// - addAccount(): 新建账号客户端 (独立目录 acct_<n>) 并切换 → 走登录流程
// - switchTo(i): 切换活跃账号 + 数据层重置
// - registerCurrent(): 登录成功后登记 (getMe 信息写入注册表)
// - unregister(i): 登出/移除账号后删除注册表项 + 清其待发送队列 (PendingOutbox)
import { common } from '@kit.AbilityKit'; // UIAbilityContext: 应用/UIAbility 上下文, 提供 filesDir/资源访问等进程内能力
// 官方参考: harmonyos-docs/zh-cn/application-dev/reference/apis-ability-kit/js-apis-inner-application-uiAbilityContext.md
import { fileIo as fs } from '@kit.CoreFileKit'; // 沙箱文件 IO (仅应用自身沙箱路径可访问, 无需权限)
// 官方参考: harmonyos-docs/zh-cn/application-dev/reference/apis-core-file-kit/js-apis-file-fs.md
import { Logger } from '../system/Logger';
import { util } from '@kit.ArkTS'; // TextDecoder 等编解码工具
// 官方参考: harmonyos-docs/zh-cn/application-dev/reference/apis-arkts/js-apis-util.md
import { removeDirRecursive } from '../util/FileUtil';
import { TDLibService, TDAuthState } from '../network/TDLibService';
import { Notifier } from '../system/Notifier';
import { Dialogs } from './Dialogs';
import { History } from './History';
import { Session } from './Session';
import { AvatarLoader } from './AvatarLoader';
import { MediaStore } from './MediaStore';
import { FileRegistry } from './FileRegistry';
import { StoriesStore } from './StoriesStore';
import { NotificationCenter, TGEvent } from '../service/NotificationCenter';
import { PendingOutbox } from '../service/PendingOutbox';
import { UiStore } from '../state/UiStore';

/** 注册表账号项 */
const L: Logger = Logger.module('AccountManager');

/** 多账号上限 (清单承诺「多账号最多 3 个」, tdesktop 同语义)。
 *  R54 F29 单源常量: AccountSwitchPanel 置灰/行内提示与 addAccount 数据层守卫共用,
 *  面板经 '@tgoh/core' import 本常量 (原面板本地 MAX_ACCOUNTS 已删除, 防口径漂移)。 */
export const MAX_ACCOUNTS: number = 3;

export interface AccountInfo {
  index: number;
  name: string;
  username: string;
  phone: string;
}

export class AccountManager {
  private static instance: AccountManager;
  private ctx: common.UIAbilityContext | undefined;
  private regPath: string = '';
  private accounts: AccountInfo[] = [];
  /** 正在异步清盘的账号序号 (防止同账号重复/并发 purgeAccountDir) */
  private static purgeInFlight: Set<number> = new Set<number>();

  static getInstance(): AccountManager {
    if (!AccountManager.instance) {
      AccountManager.instance = new AccountManager();
    }
    return AccountManager.instance;
  }

  /** 初始化 (EntryAbility onWindowStageCreate): 加载注册表 */
  init(ctx: common.UIAbilityContext): void {
    this.ctx = ctx;
    // ctx.filesDir = 应用沙箱数据目录 (官方语义: 应用私有目录, 卸载即清除); 注册表持久化于此
    this.regPath = ctx.filesDir + '/accounts.json';
    this.loadRegistry();
  }

  getAccounts(): AccountInfo[] {
    return this.accounts;
  }

  getAccount(index: number): AccountInfo | undefined {
    return this.accounts.find((a: AccountInfo): boolean => a.index === index);
  }

  private loadRegistry(): void {
    try {
      if (this.regPath.length === 0) return;
      const st = fs.statSync(this.regPath);   // 同步取文件状态 (statSync 对不存在路径抛异常, 外层 try 兜底)
      if (!st.isFile()) return;
      const file = fs.openSync(this.regPath, fs.OpenMode.READ_ONLY);
      const buf = new ArrayBuffer(st.size);   // 官方语义: readSync 结果写入 ArrayBuffer, 按 st.size 预分配
      fs.readSync(file.fd, buf);
      fs.closeSync(file);
      // util.TextDecoder: UTF-8 字节流 → 字符串 (官方语义: decodeToString 接受 Uint8Array/ArrayBuffer)
      const text = util.TextDecoder.create('utf-8').decodeToString(new Uint8Array(buf));
      const raw = JSON.parse(text) as Record<string, Object>[];
      const list: AccountInfo[] = [];
      for (const r of raw) {
        list.push({
          index: r['index'] as number,
          name: String(r['name'] ?? ''),
          username: String(r['username'] ?? ''),
          phone: String(r['phone'] ?? ''),
        });
      }
      this.accounts = list;
    } catch (e) {
      this.accounts = [];
    }
  }

  private saveRegistry(): void {
    try {
      if (this.regPath.length === 0) return;
      // 原子写 (临时文件 + rename), 防崩溃损坏注册表
      const tmpPath = this.regPath + '.tmp';
      // OpenMode: READ_WRITE|CREATE|TRUNC = 不存在则建 + 覆盖写; 官方无原子写原语, 临时文件+renameSync 同目录替换为通用做法
      const file = fs.openSync(tmpPath, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
      const text = JSON.stringify(this.accounts);
      fs.writeSync(file.fd, text);
      fs.closeSync(file.fd);
      fs.renameSync(tmpPath, this.regPath);
    } catch (e) {
      L.warn('账号注册表保存失败: %{public}s', JSON.stringify(e));
    }
  }

  /** 登录成功后登记当前账号 (getMe 信息) */
  async registerCurrent(): Promise<void> {
    const svc = TDLibService.getInstance();
    const idx = svc.getActiveIndex();
    if (this.getAccount(idx)) return;
    let name = '';
    let username = '';
    let phone = '';
    try {
      const me = await svc.getMe();
      const firstName = me['first_name'] as string;
      const lastName = me['last_name'] as string;
      name = ((firstName ?? '') + ' ' + (lastName ?? '')).trim();
      // user.username 不存在 (tl:2385), 取 usernames.active_usernames 首个
      const unames = me['usernames'] as Record<string, Object> | undefined;
      const activeUn = unames ? unames['active_usernames'] as string[] | undefined : undefined;
      username = activeUn !== undefined && activeUn.length > 0 ? activeUn[0] : '';
      phone = me['phone_number'] as string ?? '';
    } catch (e) {
      // 拿不到信息也登记 (只有序号)
    }
    this.accounts.push({ index: idx, name: name, username: username, phone: phone });
    this.saveRegistry();
  }

  /** 移除账号注册表项 (登出/删除后)。移除 TDLibService 客户端条目释放 native 资源
   *  (R53 Y11: removeAccount 内部 close + 清理 accounts 等条目, 原实现仅 close 残留幽灵条目)。
   *  同时异步删除 acct_<index> 数据库目录 (此前仅 close 不清盘, 数据残留)。
   *  活跃账号 (退出登录路径, SettingsPanel.doLogout) 跳过 close/purge:
   *  Session.logout → TDLibService.logout → clearAccountData 已完成 close + 删库 +
   *  重建登录客户端 (异步 setParams 进行中), 此处再 close/purge 会与其竞态 —
   *  关掉刚重建的登录客户端 / 删掉正在写入的库目录 → 退出登录后无法直接再登录。 */
  unregister(index: number): void {
    this.accounts = this.accounts.filter((a: AccountInfo): boolean => a.index !== index);
    this.saveRegistry();
    // R28-FIX-J5 (R27-L6): 移除账号即放弃该账号 → 清其待发送队列 (对齐 TDLibService.
    // clearAccountData 已接线语义 R27-REG-L6)。TDLib 库已删, 残留 payload 会在下次
    // 登录同序号账号时被 replayPendingOutbox 误重放; 活跃账号 (登出路径) 已由
    // logout → clearAccountData 清过, 此处幂等兜底 (clear 按账号过滤, 不影响他号)。
    PendingOutbox.getInstance().clear(index);
    const svc = TDLibService.getInstance();
    if (index === svc.getActiveIndex()) {
      return;
    }
    // R53 Y11 (R52 P3-3): 改用 TDLibService.removeAccount — 原实现仅 client.close(),
    // 已关闭客户端残留 TDLibService.accounts map (幽灵条目: addAccount 空闲序号不复用
    // + native clientId 累积); removeAccount 内部 close + 移除条目 (clientByCid/
    // accountSnapshots/liveSessions 同步清)
    svc.removeAccount(index);
    // 异步删除数据库目录 (不阻塞调用方; close 是 fire-and-forget, 函数内短延迟规避与最后落盘竞态)
    this.purgeAccountDir(index);
  }

  /** 删除账号数据库目录 ${filesDir}/tdlib/acct_<index> (递归, TDLib 库含 sqlite/文件,
   *  fileIo.rmdir 仅支持空目录)。调用前须已 client.close() (见 unregister);
   *  close 为异步 fire-and-forget (TDLibClient.close 仅 tdlib.send('close') 排队, 最后
   *  落盘在 TDLib 内部线程), 故先短延迟 (300ms) 收窄与最后 flush 的竞态窗口 (R52-F017);
   *  目录不存在 (含被 clearAccountData 并发删除) 时静默通过, 并发竞态由外层 try 兜底。 */
  private async purgeAccountDir(index: number): Promise<void> {
    if (!this.ctx) return;
    if (AccountManager.purgeInFlight.has(index)) return;
    AccountManager.purgeInFlight.add(index);
    const dir = this.ctx.filesDir + '/tdlib/acct_' + index;
    try {
      // R52-F017: 等 300ms 让 close 后 TDLib 内部线程完成最后落盘 (异步无法等待), 防删目录与 flush 竞态;
      // 竞态窗口仅为收窄, 删除失败仍由下方 catch 兜底 (残留目录在下次登录时重建, 不致命)
      await new Promise<void>((resolve: () => void): void => {
        setTimeout((): void => { resolve(); }, 300);
      });
      await removeDirRecursive(dir);
      L.info('unregister: 已删除账号 %{public}d 数据目录', index);
    } catch (e) {
      L.warn('unregister: 删除数据目录失败: %{public}s', JSON.stringify(e));
    } finally {
      AccountManager.purgeInFlight.delete(index);
    }
  }

  /** 新建账号客户端并切换 (添加账号): 独立目录 acct_<next> → 登录流程。
   *  弱网兜底: setup (setTdlibParameters) 内部 send 超时已放大到 60s
   *  (TDLibClient H8: 大库重放可能超过默认 15s), 此处再 race 一层 70s 兜底超时
   *  双保险 (60s+10s 缓冲, 让内部更精准的错误先抛); try/catch 记录日志并重抛, 保证 UI
   *  (AccountSwitchPanel.addAccount 的 catch) 能捕获提示, 不吞异常。
   *  B2-08 (G09 遗留): 失败/超时在 catch 内回滚 — close 刚创建未 setup 的客户端,
   *  恢复原活跃账号并异步删除其数据库目录, 防幽灵账号残留 (native 泄漏/UI 滞留登录页)。 */
  async addAccount(): Promise<void> {
    const svc = TDLibService.getInstance();
    // R54 F29: 数据层上限守卫 (面板 UI 已预检置灰+提示; 此处兜底防绕过 UI 的其他调用方,
    // 计数口径与面板一致 = 注册表账号数 (同一 accounts 引用), 抛错由调用方 catch 按
    // message='account_max_reached' 区分提示, 不复用通用失败文案)
    if (this.accounts.length >= MAX_ACCOUNTS) {
      throw new Error('account_max_reached');
    }
    // 索引分配: 首个空闲序号 (复用注册表/客户端空洞)。
    // 不能用 getAccountCount() (map 大小): 注册表有空洞 (如 [0,2]) 时 next 会撞上
    // 既有账号, 而 createAccount 是"存在即返回" → "添加账号"静默变成切换, 登录流程不启动。
    let next: number = 0;
    while (this.getAccount(next) !== undefined || svc.getAccount(next) !== undefined) {
      next++;
    }
    const prevActive: number = svc.getActiveIndex();  // 失败回滚用 (原活跃账号)
    svc.createAccount(next);
    svc.switchAccount(next);
    // P2 遗留补漏 (与 switchTo 第 294 行同款): 切到新账号即清打开链真源 — 新账号尚未
    // 认证走登录流程, 旧账号 selectedChatId/generation/jumpMessageId 不得残留 UI,
    // 否则登录页/新账号列表仍挂着旧账号会话 (右栏/标题串号)。回滚路径 (catch 恢复
    // prevActive) 复用本 reset: 失败后原账号会话关闭回列表态, 不残留幽灵会话。
    UiStore.getInstance().reset();
    // A3 (R9 观察闭环, 与 switchTo L340 同款 resetMe): 切到未认证新账号即清旧账号 me 缓存 —
    // 旧 me/meLoaded/currentUserId 不得残留新账号登录流程: 登录完成 Index.authCb Ready 分支
    // 调 Session.loadMe 时 meLoaded 若仍为 true 会命中缓存直接返回旧 me (Session.ets L44),
    // Session.me/currentUserId 残留旧账号 (草稿 key/展示缓存 key 串号, R49 F71 同域)。
    // 新账号未认证 (authState != Ready): switchAccount 广播不触发 authCb 的 loadMe (仅 Ready
    // 分支调用), 故无需像 switchTo 补显式 loadMe — 登录完成由 Ready 分支真正重拉; 失败回滚
    // (catch 内 switchAccount(prevActive) 广播 Ready) 亦由该分支 loadMe 重拉自愈 (meLoaded 已 false)
    Session.getInstance().resetMe();
    // R52-F017 (G 系列审计 P1): 切到新账号须清头像缓存 — 不同账号会话 id 相同但头像不同,
    // 不清则新账号登录页/会话列表会串出上一账号头像 (与 switchTo/restoreAll 同款, 此处补漏)
    AvatarLoader.getInstance().reset();
    // R7 闭环 #13 (契约 §4 切号清单): 与 switchTo 同款补全 — 旧账号数据层/查看器/播放器
    // 不得残留新账号登录流程 (登录页/列表串旧会话, 媒体跨账号续播)。Dialogs/History
    // dispose 清列表与在途状态 (R61 订阅持久不退订, 登录就绪后由 Index.authCb 重新 load);
    // History.start 幂等重订阅 (subscribed 守卫, 与 switchTo 同款对称); 新账号未认证,
    // 不调 switchTo 末段的 Dialogs.load() (未认证 getChats 必败且触发失败冷却, 徒耗请求)
    Dialogs.getInstance().dispose();
    History.getInstance().dispose();
    History.getInstance().start();
    // R9 (#48 闭环): 故事跨账号隔离 (与 switchTo dispose+start 成对同款) — dispose 退订
    // TDLib 故事事件 + 清缓存 (代际+1 作废旧账号在途响应, 防新账号登录页/列表串旧故事),
    // start 幂等重订阅 (subscribed 守卫; 未认证新账号无故事事件, 登录后 Index Ready 链的
    // start 因已订阅为 no-op, 与 History.start 同款对称)
    StoriesStore.getInstance().dispose();
    StoriesStore.getInstance().start();
    // 查看器/播放器跨账号隔离: 切到新账号即关查看器 Cover + 停语音/视频 (与 switchTo 同款)。
    // R64-V3 去直连: 停播/关查看器经 TGEvent.PlaybackStopRequested 事件 — 消费方
    // @tgoh/video MediaPlayer 自行 stop、MediaViewerSession 自行 close (core 不再直连播放器)
    NotificationCenter.getInstance().post(TGEvent.PlaybackStopRequested);
    // R9 (#48 闭环): 媒体缓存/通知节流表按账号隔离 (与 switchTo 同款) — 旧账号 fileId 空间
    // 与 chatId 节流键不得残留新账号登录流程: MediaStore.dispose 清下载状态 + 解码缓存,
    // Notifier.resetForAccountSwitch 清 lastNotifyByChat 节流表 (未登录时重拉分域设置
    // 失败静默, 与 Session.logout 链同款)。与 Session.logout (#48 已补同款) 不重复:
    // addAccount(新增未认证账号) 与 logout(登出重登) 为互斥入口, 各调用幂等, 互不干扰
    MediaStore.getInstance().dispose();
    // R7 接线 (主控同步): FileRegistry 底层条目按账号隔离 (与 switchTo 同款) — 下载
    // 进度注册表/已确认区间表不得残留新账号登录流程 (TDLib fileId 为 per-client 命名
    // 空间, 旧账号残留区间可能给新账号同名 fileId 过早"已确认可读"判定); clear() 幂等,
    // 内部已含 ByteRangeMapRegistry.clear
    FileRegistry.get().clear();
    Notifier.getInstance().resetForAccountSwitch();
    if (this.ctx) {
      try {
        await Promise.race([
          svc.setup(this.ctx.filesDir + '/tdlib/acct_' + next),
          addAccountTimeout(),
        ]);
      } catch (e) {
        // B2-08: 回滚幽灵账号 — removeAccount 关闭刚创建未 setup 的客户端并移除
        // accounts 条目 (R53 Y11 补齐插件式接口; 原注释"无公开移除接口"已过时),
        // 恢复原活跃账号 (防 UI 滞留幽灵账号登录页), 异步删除其数据库目录。
        // 条目移除后 addAccount 空闲序号分配 (svc.getAccount 反查) 可复用该 index,
        // 不再残留 native clientId/内存条目。
        svc.removeAccount(next);
        if (prevActive !== next) {
          svc.switchAccount(prevActive);
        }
        this.purgeAccountDir(next);
        L.warn('addAccount 失败(账号 %{public}d): %{public}s', next, JSON.stringify(e));
        throw new Error('addAccount 失败: ' + JSON.stringify(e));
      }
    }
  }

  /** 启动恢复: 为注册表中每个账号创建客户端 + setup (数据库自动恢复会话)。
   *  注册表为空时退化为账号 0 (首次启动/旧数据迁移)。 */
  async restoreAll(): Promise<void> {
    const svc = TDLibService.getInstance();
    if (!this.ctx || svc.isLoadFailed()) return;
    const list: AccountInfo[] = this.accounts.length > 0
      ? this.accounts
      : [{ index: 0, name: '', username: '', phone: '' }];
    // 1. 创建所有客户端 (账号 0 已由 init 创建)
    for (const a of list) {
      svc.createAccount(a.index);
    }
    // 2. 依次 setup (串行, 每个账号等待 setTdlibParameters 响应)
    for (const a of list) {
      const c = svc.getAccount(a.index);
      if (!c || c.setuped) continue;
      svc.switchAccount(a.index);
      try {
        await svc.setup(this.ctx.filesDir + '/tdlib/acct_' + a.index);
      } catch (e) {
        L.warn('账号 %{public}d 恢复失败: %{public}s', a.index, JSON.stringify(e));
      }
    }
    // 3. 优先切到第一个 Ready 账号, 否则切到第一个账号 (登录页)
    for (const a of list) {
      const c = svc.getAccount(a.index);
      if (c && c.authState === TDAuthState.Ready) {
        svc.switchAccount(a.index);
        // 启动恢复直切账号不经 switchTo → 手动清头像缓存, 防多账号启动残留上一账号头像 (蜂群审计 P2)
        AvatarLoader.getInstance().reset();
        return;
      }
    }
    if (list.length > 0) {
      svc.switchAccount(list[0].index);
      AvatarLoader.getInstance().reset();
    }
  }

  /** 切换账号 (UI 调用): 数据层退订 + 重置 + 重载 + 通知 UI。
   *  必须调 dispose() 而非仅 reset(): dispose 会退订 TDLib update 监听器,
   *  防止账号切换后旧监听器残留累积 (监听器泄漏修复)。
   *  UiStore.reset 在切换后最先执行: 清掉旧账号 selectedChatId/generation/
   *  jumpMessageId, 防切号后 UI 残留旧账号会话 (右栏/标题仍是上一账号内容)。 */
  switchTo(index: number): void {
    const svc = TDLibService.getInstance();
    svc.switchAccount(index);
    UiStore.getInstance().reset();
    Dialogs.getInstance().dispose();
    History.getInstance().dispose();
    // History.dispose() 清状态不退订 (R61 持久订阅, subscribed 守卫防重复); start 幂等 —
    // 切号后新账号事件经同订阅自动到达 (TDLibService routeEvent 活跃账号分发),
    // 冷启动/首次仍需 start 建立订阅 (E''23 终查: 旧"退订必须重订阅"注释过时已更正)
    History.getInstance().start();
    // Stories 同款 (R34 FIX-S3/R33-L1): dispose 退订故事事件 + 清缓存 (代际+1 作废旧账号在途响应),
    // start 重订阅 — 否则切号后圆环/查看器/发布回灌收不到 updateChatActiveStories/updateStoryPost*
    StoriesStore.getInstance().dispose();
    StoriesStore.getInstance().start();
    Session.getInstance().resetMe();
    // R49 F71 (R48 B05-01): resetMe 已清 currentUserId, 这里显式 loadMe 拉取新账号 id 写回 —
    // ready→ready 直切时 Index.authCb 分支的 loadMe 命中旧缓存 (resetMe 前调用), 不依赖它;
    // 未就绪账号 (登录页) getMe 失败 → 保持 0, 登录完成由 Index 就绪分支 loadMe 写回
    Session.getInstance().loadMe();
    AvatarLoader.getInstance().reset();
    // 切号停播 + 关查看器 (契约 §4 切号清单, R7 闭环 #13): 旧账号语音/视频不得跨号续播、
    // 查看器 Cover 不得跨号残留。R64-V3 去直连: 停播/关查看器经 TGEvent.PlaybackStopRequested
    // (消费方 @tgoh/video MediaPlayer 自行 stop + MediaViewerSession 自行 close); 末段另有
    // SwitchAccount 广播 (新播放器/查看器亦订阅停播, 双事件 stop/close 幂等无副作用)
    NotificationCenter.getInstance().post(TGEvent.PlaybackStopRequested);
    // 媒体缓存按账号隔离 (不同账号 fileId 空间独立)
    MediaStore.getInstance().dispose();
    // FileRegistry 底层条目按账号隔离 (R7 接线): 下载进度注册表/已确认区间表同清 —
    // TDLib fileId 为 per-client 命名空间, 防旧账号残留区间给新账号同名 fileId 过早判定
    FileRegistry.get().clear();
    // 通知节流表按账号隔离 (不同账号 chatId 空间独立, 防误节流)
    Notifier.getInstance().resetForAccountSwitch();
    Dialogs.getInstance().load().catch(() => {});
    NotificationCenter.getInstance().post(TGEvent.SwitchAccount, index);
  }
}

/** addAccount 兜底超时 (70s = setup 内部 setTdlibParameters 60s 超时 + 10s 缓冲):
 *  R52-F017 对齐 — 内部超时已因大库重放放大到 60s (TDLibClient.ets:178), 外层若仍 15s
 *  会先于内部触发, 弱网大库场景误报失败并回滚; 10s 缓冲让内部更精准的错误 (如 DB 解锁
 *  失败) 先抛, 外层仅防真挂起。Promise.race 先到者 reject, setup 正常完成时定时器空转
 *  (对已 settle 的 Promise reject 为 no-op), 防弱网挂起。 */
function addAccountTimeout(): Promise<void> {
  return new Promise<void>((_resolve, reject) => {
    setTimeout((): void => {
      reject(new Error('addAccount 超时 (70s)'));
    }, 70000);
  });
}

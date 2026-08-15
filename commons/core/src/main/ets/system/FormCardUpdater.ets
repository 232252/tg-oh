import { formProvider, formBindingData } from '@kit.FormKit';
import { common } from '@kit.AbilityKit';
import { TGDialog } from '../model/Models';
import { FormRegistry } from './FormRegistry';
import { TDLibService } from '../network/TDLibService';
import { Dialogs } from '../data/Dialogs';
import { NotificationCenter, TGEvent } from '../service/NotificationCenter';
import { rs } from '../service/ResText';
import { Logger } from './Logger';

/** 模块日志 (tag=TGOH/FormCardUpdater, 失败只打日志不打 toast) */
const L: Logger = Logger.module('FormCardUpdater');

/**
 * 服务卡片数据推送服务 — 主 App → 桌面卡片
 *
 * 工作流:
 *  1. 主 App 未读数变化时 (Dialogs.notify 250ms 节流 → fanout, 与 Notifier.setBadge
 *     同源同点; Dialogs.ets:1420-1432), 经 hasForms 短路门调用 update()
 *  2. 本服务从 FormRegistry (跨进程文件注册表) 读取已添加的 TGOH 卡片 formId
 *  3. 聚合未读总数 + 最新会话名/预览, formProvider.updateForm 推送
 *
 * 数据流: Dialogs(主App单例) → 本服务聚合 → formProvider.updateForm → 卡片 LocalStorage
 *
 * 注意: 卡片运行在独立进程, 无法直接读 Dialogs; 必须由主 App 主动推送。
 *       本服务在 EntryAbility onWindowStageCreate 时 init(context) 注册。
 */
export class FormCardUpdater {
  private static instance: FormCardUpdater;
  private context: common.UIAbilityContext | undefined;
  /** 去重键 (账号维度 + 未读总数): 切号后账号维度变化 → 未读总数不变也强制重推 */
  private lastKey: string = '';
  /** 账号切换回调 (AccountManager.switchTo 广播 SwitchAccount → 重置去重缓存) */
  private switchCb: () => void = (): void => {
    this.reset();
  };
  /** 新卡片检测 (自 R16 拆分: 原 EntryAbility 的 FormWatcher 轮询并入本服务)。
   *  已登记 formId 快照 (轮询比对发现新卡片 → 强制推送一次, 防新卡恒显 0) */
  private knownFormIds: string[] = [];
  /** 新卡片检测轮询句柄 (每 10s 比对 FormRegistry) */
  private formWatchTimer: number = -1;
  /** formId 内存缓存 (热路径 hasForms 免同步读注册表文件 — FormRegistry.list 底层
   *  readTextSync; 失效点: init/stopWatch, 刷新点: startWatch/checkNewForms (10s 轮询),
   *  新加卡片最迟 10s 内可见并触发强推, 与轮询语义一致) */
  private cachedFormIds: string[] | undefined;

  static getInstance(): FormCardUpdater {
    if (!FormCardUpdater.instance) {
      FormCardUpdater.instance = new FormCardUpdater();
    }
    return FormCardUpdater.instance;
  }

  /** 初始化 (EntryAbility 启动时调用, 提供上下文) */
  init(context: common.UIAbilityContext): void {
    this.context = context;
    // Ability 重建/复用后缓存失效 (dispose 已清, 防御性再清一次, 防陈旧 formId 短路 hasForms)
    this.cachedFormIds = undefined;
    // 切号 → 重置去重缓存 (旧账号未读数不适用于新账号, 且切号后未读总数可能不变)
    NotificationCenter.getInstance().observe(TGEvent.SwitchAccount, this.switchCb);
  }

  /** 启动新卡片检测轮询 (自 R16 拆分: 原 EntryAbility.startFormWatch; 每 10s 比对
   *  FormRegistry, 发现新 formId 强制推送一次当前未读)。幂等, onDestroy 时 stopWatch 注销 */
  startWatch(): void {
    if (this.formWatchTimer >= 0) return;
    // init 未注入上下文时不启动 (原 EntryAbility 时序 init 先于 startWatch, 防御性守卫)
    if (!this.context) return;
    this.knownFormIds = FormRegistry.list(this.context);
    this.cachedFormIds = this.knownFormIds;
    this.formWatchTimer = setInterval(() => {
      this.checkNewForms();
    }, 10000) as number;
  }

  /** 停止新卡片检测轮询 (EntryAbility.onDestroy 调用, 防同进程重建后重复注册) */
  stopWatch(): void {
    if (this.formWatchTimer >= 0) {
      clearInterval(this.formWatchTimer);
      this.formWatchTimer = -1;
    }
    // 轮询停止后缓存一并失效 (重启轮询时 startWatch 重新读取)
    this.cachedFormIds = undefined;
  }

  /** 整体析构 (EntryAbility.onDestroy 调用 — 配对 init 的 observe: NotificationCenter
   *  remove 为 Set 语义须传同引用 switchCb; 不退订则 Ability 重建后旧实例回调残留,
   *  切号时重复触发 reset。同时停轮询/清缓存) */
  dispose(): void {
    NotificationCenter.getInstance().remove(TGEvent.SwitchAccount, this.switchCb);
    this.stopWatch();
    this.cachedFormIds = undefined;
  }

  /** 比对注册表, 发现新 formId → 重置去重缓存并强制推送一次 (新卡即时拿到未读数)。
   *  前台瞬间立即执行 (轮询可能被后台节流) — 原 EntryAbility.onForeground 调用点。
   *  FIX (E'16 O1): 未加载守卫 — Dialogs 未加载 (未登录/TDLib 未就绪) 时跳过推送,
   *  防空列表聚合的 0 值覆盖卡片快照 (与 UnreadFormAbility.onUpdateForm L56-58 同款) */
  checkNewForms(): void {
    try {
      // init 未注入上下文时不比对 (原时序 init 先于首轮调用, 防御性守卫)
      if (!this.context) return;
      const cur = FormRegistry.list(this.context);
      this.cachedFormIds = cur; // 轮询读取顺带刷新热路径缓存
      const hasNew = cur.some((fid: string): boolean => this.knownFormIds.indexOf(fid) < 0);
      this.knownFormIds = cur;
      if (!hasNew) return;
      // 去重键为 totalUnread: 重置缓存后 update 即绕过去重强制推送
      this.reset();
      // Dialogs 未加载 (主 App 未运行 / 未登录 / TDLib 未就绪) → 跳过推送, 保持上次
      // 快照 — formBindingData 逐 key 合并, 空列表聚合会清零 totalUnread, 不能拿空
      // 数据覆盖卡片 (与 UnreadFormAbility.onUpdateForm 同款守卫; 登录后由 Dialogs
      // fanout → hasForms 路径补推, 新卡不会因本轮跳过而恒显 0)
      if (!Dialogs.getInstance().isLoaded()) return;
      this.update(Dialogs.getInstance().getList()).catch(() => {});
    } catch (e) {
      // 注册表读取/推送异常只打日志 (下轮重试, 不打扰用户)
      L.warn('checkNewForms 注册表读取/推送异常: %{public}s',
        e instanceof Error ? (e.stack ?? e.message) : String(e));
    }
  }

  /** 是否有已注册卡片 — Dialogs.fanout 短路门 (X20): 无卡片时直接跳过 update,
   *  免掉 update 内 O(会话数) 聚合 + 字符串拼接 (未读热路径 fanout 每 250ms 触发一次,
   *  绝大多数用户桌面无 TGOH 卡片)。未 init (context 未注入, EntryAbility 启动时序) 时
   *  视为无卡片 — 与 update 内部 !this.context 早退语义一致 */
  hasForms(): boolean {
    if (!this.context) return false;
    try {
      // 缓存命中直接返回, 免每次 fanout (250ms) 同步读注册表文件 (FormRegistry.list 底层
      // readTextSync); 仅未缓存/已失效时读一次。失效点: init/stopWatch; 刷新点:
      // startWatch/checkNewForms (10s 轮询) — 新加卡片最迟 10s 内进入缓存并触发强推
      let list = this.cachedFormIds;
      if (list === undefined) {
        list = FormRegistry.list(this.context);
        this.cachedFormIds = list;
      }
      return list.length > 0;
    } catch (e) {
      // 注册表读取失败视为无卡片 (短路 update), 只打日志
      L.warn('hasForms 注册表读取失败: %{public}s',
        e instanceof Error ? (e.stack ?? e.message) : String(e));
      return false;
    }
  }

  /**
   * 推送未读数据到所有桌面卡片。
   * @param dialogs 当前会话列表 (主 App Dialogs.getList() 结果)
   */
  async update(dialogs: TGDialog[]): Promise<void> {
    if (!this.context) return;
    try {
      // 1. 聚合未读总数
      let totalUnread = 0;
      let latestName = '';
      let latestPreview = '';
      let latestTime = 0;
      for (const d of dialogs) {
        totalUnread += d.unreadCount;
        // 最新有未读的会话作为预览
        if (d.unreadCount > 0 && d.lastMessageDate > latestTime) {
          latestTime = d.lastMessageDate;
          // FIX-N4: 会话名同预览截断 30 字符 (formBindingData 数据量边界, 超长频道名会撑爆卡片数据)
          latestName = d.title.length > 30
            ? d.title.substring(0, 30) + '…'
            : (d.title.length > 0 ? d.title : rs('unknown_chat', '未知会话'));
          latestPreview = d.lastMessage.length > 0
            ? (d.lastMessage.length > 30 ? d.lastMessage.substring(0, 30) + '…' : d.lastMessage)
            : rs('placeholder_media', '[媒体]');
        }
      }
      // FIX-N4: 本地化标签随每轮推送 (卡片进程不支持资源取词, report-B4-9; onAddForm 仅首加时
      // 推送一次, 应用内语言切换 (AppConfig.language, 重启生效) 后已存在卡片靠本字段覆盖 —
      // updateForm 逐 key 合并语义, 不携带即保持旧语言固化)
      const unreadLabel: string = rs('unread_messages', '未读消息');
      // 去重: 账号维度 + 未读数 + 最新未读会话时间 + 预览内容 + 语言标签均未变 → 跳过推送。
      // FIX-N4: 键含预览内容 — 同一账号未读数不变但最新会话/预览变化 (读完旧会话未读又收新
      // 会话消息, 总数仍相同) 时强制重推, 卡片预览不固化; 键含最新会话时间 (R53 13-push.md:100)
      // — 同会话新消息到达 (预览同为媒体占位等相同文本, 未读总数不变) 时日期变化也重推;
      // 键含语言标签 — 语言切换后标签字符串变化 → 绕过去重重推 (防 label 固化旧语言)。
      // 切号后账号维度变化, 未读总数不变也重推
      const key = String(TDLibService.getInstance().getActiveIndex()) + ':' + String(totalUnread)
        + ':' + String(latestTime) + ':' + latestName + ':' + latestPreview + ':' + unreadLabel;
      if (key === this.lastKey) {
        return;
      }
      this.lastKey = key;

      // 2. 读取已注册的卡片 formId (跨进程文件注册表, 由 UnreadFormAbility 维护)
      const formIds: string[] = FormRegistry.list(this.context);
      if (formIds.length === 0) {
        // 无卡片添加到桌面 → 无需推送
        return;
      }

      // 3. 构建卡片数据 (FIX-N4: 补推 unreadLabel — 当前语言标签, 覆盖 onAddForm 旧值)
      const data = formBindingData.createFormBindingData({
        'totalUnread': totalUnread,
        'latestName': latestName,
        'latestPreview': latestPreview,
        'unreadLabel': unreadLabel
      });

      // 4. 推送到每个卡片
      for (const fid of formIds) {
        try {
          await formProvider.updateForm(fid, data);
        } catch (e) {
          // 单个卡片推送失败不影响其它卡片 (只打日志, 不打扰用户)
          L.warn('updateForm 失败 fid=%{public}s: %{public}s', fid,
            e instanceof Error ? (e.stack ?? e.message) : String(e));
        }
      }
    } catch (e) {
      // 聚合/注册表/推送失败 (权限/进程) → 只打日志, 不打扰用户
      L.error('update 未读推送失败: %{public}s',
        e instanceof Error ? (e.stack ?? e.message) : String(e));
    }
  }

  /** R28-FIX-J5 (R27-L7): 语言切换后重推本地化标签 — 卡片不支持 $r/resourceManager
   *  (report-B4-9 已证), unreadLabel 为 UnreadFormAbility.onAddForm 时按当时语言取词的
   *  单次快照; 宿主 EntryAbility.onConfigurationUpdate 检测到应用语言变化后调用本方法,
   *  updateForm 仅推 label key (逐 key 合并, 不清除 totalUnread/latestName/latestPreview
   *  快照)。取词与 onAddForm 同源 (entry string.unread_messages, base/en_US 成对)。 */
  pushUnreadLabel(): void {
    if (!this.context) return;
    try {
      const data = formBindingData.createFormBindingData({
        'unreadLabel': rs('unread_messages', '未读消息')
      });
      const formIds: string[] = FormRegistry.list(this.context);
      for (const fid of formIds) {
        try {
          formProvider.updateForm(fid, data).catch((e: Object) => {
            // 单个卡片推送失败不影响其它卡片 (只打日志)
            L.warn('pushUnreadLabel updateForm 失败 fid=%{public}s: %{public}s', fid, String(e));
          });
        } catch (e) {
          // 单个卡片推送失败不影响其它卡片 (只打日志, 不打扰用户)
          L.warn('pushUnreadLabel 单卡推送异常 fid=%{public}s: %{public}s', fid,
            e instanceof Error ? (e.stack ?? e.message) : String(e));
        }
      }
    } catch (e) {
      // 资源读取/注册表异常只打日志 (下轮配置变化重试)
      L.warn('pushUnreadLabel 异常: %{public}s',
        e instanceof Error ? (e.stack ?? e.message) : String(e));
    }
  }

  /** 重置去重缓存 (账号切换/登出后调用) */
  reset(): void {
    this.lastKey = '';
  }
}

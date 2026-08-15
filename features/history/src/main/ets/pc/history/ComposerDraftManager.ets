/**
 * Composer 输入栏草稿三态机 (第三批从 Composer.ets 抽出)
 *
 * 职责: 草稿防抖快照 → 落盘 → 回执标记三态机 (pendingDraft* → draftFlushed*),
 * 会话切换/回执到达时草稿标记的清除与恢复比对 (draftWatchCb 相关逻辑)。
 * 输入框 @State (text/overLength) 与编辑态判定经 ComposerDraftManagerCb 回调注入
 * (Composer 持有 @State), Dialogs/TDLibService 调用仍在本类 (ComposerAttach 同款
 * 回调注入模式, Composer.ets:192)。原实现逐字迁移 (仅把 this.* 接收者改为回调/字段),
 * 行为零变化 — R11-02/O-04 修复语义不回退。
 * FIX-03-2/49-2 (R8): 增加本地草稿持久化兜底 (preferences, key draft_<uid>_<chatId>) —
 * 快照时刻落盘, loadDraft 服务端无草稿时恢复, 发送/清空/回执确认时删除; 断网/重启不丢草稿。
 * FIX-49-1 (R18): 草稿元数据 — 本地快照升级为 {text, reply, cursor} JSON (reply=回复引用
 * targetId/targetText/targetName/quoteMode, cursor=光标位置, -1=未知);
 * saveDraftDebounced 快照时刻经 getReply/getCursor 采集, loadDraft 恢复文本后经
 * setReply/setCursor 还原。服务端 setChatDraft 仍纯文本 (reply_to/effect_id 通道见
 * report-R18-fix49-1 联动待办), 元数据本地独占: 本地快照文本与服务端一致时恢复,
 * 不一致 (他端改过) 丢弃过期元数据。
 * FIX-49-1b (R20): reply_to 服务端通道打通 — flushDraft 采集回复引用 targetId 经
 * setChatDraft(chatId, text, replyToMessageId) 上传 draftMessage.reply_to
 * (inputMessageReplyToMessage, tl:13883); Dialogs 解析侧落 draftReplyToId 留存。
 * 本地快照仍是全量元数据真源 (targetText/name/quoteMode/cursor 服务端不存),
 * 恢复侧维持本地优先 (R18 语义), 服务端 reply_to 供他端/重登取回。effect_id 通道
 * 仍未排期 (P3 长尾)。
 */
import { TGDialog } from '@tgoh/core';
import { Dialogs } from '@tgoh/core';
import { TDLibService } from '@tgoh/core';
import { AppConfig } from '@tgoh/core';
import { AppContext } from '@tgoh/core';
import { ChatType } from '@tgoh/core';
// @kit.ArkData preferences — 本地草稿持久化唯一系统 API (getPreferencesSync 打开 / putSync+flush 落盘 /
// getSync 读 / deleteSync 删); 语义与陷阱见 getLocalStore/persistLocal/removeLocal/restoreLocal
import { preferences } from '@kit.ArkData';

/** 草稿回复引用元数据 (FIX-49-1: 回复 targetId/预览文本/发送者名/引用模式随草稿保存恢复;
 *  结构 = ComposeState 回复语义 (mode=1) 的可持久化子集, 不含 targetEntities — 引用块
 *  原文在 targetText 内, 恢复经 History.startReply(targetId, targetText, targetName, quote)) */
export interface DraftReplyRef {
  targetId: number;
  targetText: string;
  targetName: string;
  quoteMode: boolean;
}

/** 本地草稿快照元数据 (text + 回复引用 + 光标位置; 服务端草稿本轮仅文本, 元数据本地独占) */
interface LocalDraftMeta {
  text: string;
  reply: DraftReplyRef | null;
  cursor: number;   // -1 = 未知 (恢复时落到文本末尾, tdesktop 恢复草稿光标在末尾语义)
}

/** Composer 侧回调集 (输入框 @State 读写与编辑态判定经此注入, 防跨组件状态持有) */
export interface ComposerDraftManagerCb {
  /** 当前输入框文本 (saveDraftDebounced 快照源) */
  getText: () => string;
  /** 输入框文本写入 (loadDraft 恢复草稿) */
  setText: (text: string) => void;
  /** 超长标记写入 (loadDraft 恢复草稿) */
  setOverLength: (over: boolean) => void;
  /** 编辑态判定 (编辑模式不落草稿: 编辑文本不是会话草稿, tdesktop 编辑态与草稿分离) */
  isEditing: () => boolean;
  /** 回复引用读取 (saveDraftDebounced 快照源; 非回复态 mode≠1 返回 null) */
  getReply: () => DraftReplyRef | null;
  /** 回复引用恢复 (loadDraft 恢复草稿; 编辑态由 Composer 侧守卫拦截, null=取消当前回复) */
  setReply: (ref: DraftReplyRef | null) => void;
  /** 光标位置读取 (TextAreaController.getCaretOffset().index, 组件未挂载/异常 → -1=未知) */
  getCursor: () => number;
  /** 光标位置恢复 (pos<0 或越界 → 文本末尾; TextArea 未挂载时内部静默兜底) */
  setCursor: (pos: number) => void;
}

/** 草稿三态机实现 (无 UI 无状态; 回调由 Composer 注入) */
export class ComposerDraftManager {
  private cb: ComposerDraftManagerCb;
  /** 当前草稿所属会话 id (防抖保存快照用; draftWatchCb 会话切换比对/推进经本字段) */
  lastDraftChatId: number = 0;
  /** 未落盘草稿快照 (saveDraftDebounced 置, flushDraft 消费清零; 直清路径经 invalidatePending 作废) */
  private pendingDraftChatId: number = 0;
  private pendingDraftText: string = '';
  /** 最近已提交草稿落盘标记 (flushDraft/直清路径后保留至回执到达, O-04 草稿回执恢复竞态):
   *  setChatDraft 回执 updateChatDraftMessage 到达前记录 chatId+文本,
   *  draftWatchCb 恢复时与最近已提交文本比对, 防旧草稿回执迟到覆盖在途输入 */
  private draftFlushedChatId: number = 0;
  private draftFlushedText: string = '';
  /** 落盘标记超时兜底定时器 (REMAINING_GAPS P2): setChatDraft 为 no-op 无回执或调用失败被 .catch
   *  吞掉时标记会永久残留 → 该会话后续他端非空草稿被恢复守卫误拦截; 置标记同时启动 5s 兜底定时,
   *  超时仍无回执即自清标记 (回执正常到达则 draftWatchCb 先清, 回调因 chatId 不匹配而空转) */
  private draftFlushTimer: number = -1;
  /** 草稿防抖定时器 (saveDraftDebounced 置, 到期 flushDraft) */
  private draftTimer: number = -1;
  /** 本地草稿 store 实例 (懒加载缓存; preferences 全量加载进内存, 打开后读写为内存操作, 勿重复打开文件) */
  private localStore: preferences.Preferences | null = null;

  constructor(cb: ComposerDraftManagerCb) {
    this.cb = cb;
  }

  // ==================== 本地草稿持久化 (FIX-03-2/49-2: 断网/重启丢草稿兜底) ====================
  /** 本地草稿键: 账号+会话双命名空间 (多账号 chatId 空间独立, 防切号串草稿 — 调研 feature-49 §5.2
   *  "多账号需按 account 分命名空间", 对齐安卓 SharedPreferences "drafts"+account 语义)。
   *  chat_id 可为负 (群组/频道), 固定分隔符拼接无歧义。 */
  private localDraftKey(chatId: number): string {
    return 'draft_' + AppConfig.getInstance().currentUserId + '_' + chatId;
  }

  /** 密聊判定 (chatType === ChatType.Secret, mapper Chat.ets:83-92 密聊分支写入;
   *  R49 F74 安全修复: 密聊草稿仅内存态 — 应用层 telegram_drafts 明文副本跳过读写,
   *  持久化由 TDLib 加密库承担 (fork MessagesManager.cpp:16033 实证密聊草稿不上传,
   *  经 updateChatDraftMessage 本地留存, dlg.draft 即加密库真源), tdesktop 同语义) */
  private isSecretChat(chatId: number): boolean {
    return Dialogs.getInstance().getById(chatId)?.chatType === ChatType.Secret;
  }

  /** 懒加载本地草稿 store: getPreferencesSync 同步打开 (API 10+, js-apis-data-preferences.md:347 —
   *  同步版 getPreferences, 保证 loadDraft 同步签名下可读; Options 必须传 {name} 对象, md:349/394)。
   *  失败静默降级: AppContext 未注入时抛错 → 草稿持久化退化为不落盘,
   *  主链路不受影响 (R33 FIX-W1: getContext() → AppContext, 用法同 core 层 TDLibService)。 */
  private getLocalStore(): preferences.Preferences | null {
    if (this.localStore) return this.localStore;
    try {
      this.localStore = preferences.getPreferencesSync(AppContext.get(),
        { name: 'telegram_drafts' });
    } catch (e) {
      this.localStore = null;
    }
    return this.localStore;
  }

  /** 本地草稿落盘 (saveDraftDebounced 快照时刻调用, fire-and-forget):
   *  putSync 写内存 (md:1590) + flush() 异步持久化 (md:1932 — 只 put 不 flush 则进程被杀时丢失);
   *  FIX-49-1: 快照值升级为 JSON 元数据 {text, reply, cursor} — 回复引用与光标随草稿同生同灭,
   *  服务端本轮无元数据通道, 本地副本是唯一留存;
   *  空文本=草稿已清, 删键而非存空串 (防重启后残留空/旧快照判定歧义)。
   *  失败静默: 本地持久化是兜底增强, 不阻塞主链路。 */
  private persistLocal(chatId: number, meta: LocalDraftMeta): void {
    if (chatId === 0) return;
    if (meta.text.length === 0) {
      this.removeLocal(chatId);
      return;
    }
    // R49 F74: 密聊不落盘 — 密聊草稿仅内存态, 明文副本绕过加密库 (R48 B10 P2-1);
    // 密聊草稿持久化由 TDLib 加密库承担 (dlg.draft), 应用层跳过写入
    if (this.isSecretChat(chatId)) return;
    const store = this.getLocalStore();
    if (!store) return;
    try {
      store.putSync(this.localDraftKey(chatId), JSON.stringify(meta));
      store.flush().catch(() => {});
    } catch (e) {
      // putSync 异常 (存储故障) → 静默降级, 不抛给调用方
    }
  }

  /** 删除本地草稿快照 (发送/清空/回执确认后调用; deleteSync md:1852, 键不存在为 no-op)。
   *  R49 F74: 密聊不做跳过 — 修复前可能已遗留明文残留 (R48 B10 P2-1), 删除即清理;
   *  键不存在时 deleteSync 为 no-op, 无副作用 */
  private removeLocal(chatId: number): void {
    if (chatId === 0) return;
    const store = this.getLocalStore();
    if (!store) return;
    try {
      store.deleteSync(this.localDraftKey(chatId));
      store.flush().catch(() => {});
    } catch (e) {
      // deleteSync 异常 → 静默降级
    }
  }

  /** 读取本地草稿快照 (getSync 同步读 md:1317; 无键返回空 meta)。
   *  FIX-49-1: 快照为 JSON 元数据 {text, reply, cursor}; 兼容 R18 前纯文本格式
   *  (JSON.parse 失败或解析出非对象 → 整体按旧文本迁移, 元数据缺省) */
  private restoreLocal(chatId: number): LocalDraftMeta {
    if (chatId === 0) return { text: '', reply: null, cursor: -1 };
    // R49 F74: 密聊不读本地快照 — 密聊草稿仅内存态, 持久化真源是 TDLib 加密库
    // (dlg.draft 经 updateChatDraftMessage 恢复); 应用层 telegram_drafts 明文副本
    // 跳过读取 (R48 B10 P2-1), 修复前遗留残留也不回填输入框 (明文不复活)
    if (this.isSecretChat(chatId)) return { text: '', reply: null, cursor: -1 };
    const store = this.getLocalStore();
    if (!store) return { text: '', reply: null, cursor: -1 };
    try {
      const raw = store.getSync(this.localDraftKey(chatId), '') as string;
      if (raw.length === 0) return { text: '', reply: null, cursor: -1 };
      let parsed: Record<string, Object> | null = null;
      try {
        parsed = JSON.parse(raw) as Record<string, Object>;
      } catch (e) {
        // R18 前旧格式: 快照为裸文本直接落盘 (非 JSON) — JSON.parse 对裸文本抛
        // SyntaxError (原实现误以为返回字符串, 实际裸文本解析即抛) — 须 catch 后整体
        // 按旧文本迁移, 元数据缺省, 防升级后重启丢旧草稿
        return { text: raw, reply: null, cursor: -1 };
      }
      if (parsed === null || typeof parsed !== 'object' || typeof parsed['text'] !== 'string') {
        // 旧格式快照恰好构成合法 JSON 值 (数字/布尔/带引号字符串草稿) 或结构不符:
        // 一律按旧文本原样保留 (raw 逐字, 防解析改写用户输入), 元数据缺省
        return { text: raw, reply: null, cursor: -1 };
      }
      // 字段校验逐个恢复 (Record 索引访问为 ArkTS 惯用, 对齐 TDLibService 载荷解析风格)
      const r = parsed['reply'] as Record<string, Object> | null;
      const replyOk = r !== null && typeof r === 'object' && typeof r['targetId'] === 'number';
      return {
        text: parsed['text'] as string,
        reply: replyOk ? {
          targetId: r['targetId'] as number,
          targetText: (r['targetText'] as string) ?? '',
          targetName: (r['targetName'] as string) ?? '',
          quoteMode: r['quoteMode'] === true,
        } : null,
        cursor: typeof parsed['cursor'] === 'number' ? (parsed['cursor'] as number) : -1,
      };
    } catch (e) {
      // 存储异常 (getSync 读取失败) → 按无草稿处理 (防垃圾文本回填输入框)
      return { text: '', reply: null, cursor: -1 };
    }
  }

  /** 加载当前选中会话的草稿 (服务端草稿文本优先; 服务端为空时回退本地持久化快照 —
   *  断网/未同步/重启场景兜底, 防"离线输入 → 杀进程/重启"丢草稿, tdesktop lskDraft 同语义)。
   *  FIX-49-1: 元数据 (回复引用/光标) 本地独占 — 服务端 setChatDraft 本轮仅文本,
   *  本地快照文本与服务端一致 (同源) 时随文本一并恢复; 不一致 (他端改过) 丢弃过期元数据;
   *  本地兜底路径直接整体恢复。恢复后不生成 pending 快照 (不主动重发云端, 待下次输入/
   *  切会话 flush 自然同步; 云端草稿到达后由 draftWatchCb O-04 守卫接管) */
  loadDraft(): void {
    const dlg = Dialogs.getInstance().getSelected();
    const chatId = dlg ? dlg.id : 0;
    const local = this.restoreLocal(chatId);
    if (dlg && dlg.draft.length > 0) {
      this.cb.setText(dlg.draft);
      this.cb.setOverLength(dlg.draft.length > 4096);
      if (local.text.length > 0 && local.text === dlg.draft) {
        this.cb.setReply(local.reply);
        this.cb.setCursor(local.cursor);
      } else {
        // 本地快照缺失或文本已被他端改动: 回复引用/光标属过期元数据, 不恢复
        this.cb.setReply(null);
        this.cb.setCursor(-1);
      }
    } else if (local.text.length > 0) {
      this.cb.setText(local.text);
      this.cb.setOverLength(local.text.length > 4096);
      this.cb.setReply(local.reply);
      this.cb.setCursor(local.cursor);
    } else {
      this.cb.setText('');
      this.cb.setOverLength(false);
      this.cb.setReply(null);
      this.cb.setCursor(-1);
    }
  }

  /** 延迟保存草稿 (防抖: 每次输入后 1 秒保存)。快照 chatId+text, 防切会话后写入错误目标 */
  saveDraftDebounced(): void {
    // 编辑模式不落草稿: 编辑文本不是会话草稿 (tdesktop 编辑态与草稿分离),
    // 防编辑内容经 1s 防抖或切会话 flushDraft 覆盖该会话原草稿
    if (this.cb.isEditing()) return;
    const dlg = Dialogs.getInstance().getSelected();
    if (!dlg) return;
    this.pendingDraftChatId = dlg.id;
    this.pendingDraftText = this.cb.getText();
    // FIX-49-1: 快照时刻同步采集回复引用 (getReply) 与光标位置 (getCursor → getCaretOffset
    // 实时读, 失败 -1=未知) 并落本地 — 本地副本是元数据唯一留存 (服务端通道见联动待办)
    this.persistLocal(this.pendingDraftChatId, {
      text: this.pendingDraftText,
      reply: this.cb.getReply(),
      cursor: this.cb.getCursor(),
    });
    if (this.draftTimer >= 0) {
      clearTimeout(this.draftTimer);
    }
    this.draftTimer = setTimeout(() => {
      this.flushDraft();
    }, 1000) as number;
  }

  /** 立即保存待发草稿并清定时器 (切会话/组件销毁时调用)。
   *  落盘标记 (draftFlushed*) 保留至回执到达: 回执 updateChatDraftMessage 经 draftWatchCb
   *  恢复时与最近已提交文本比对, 防旧草稿回执迟到覆盖在途输入 (O-04)
   *  FIX-49-1b (R20): 上传时刻实时采集回复引用 targetId 随草稿上行 (getReply 读取当前
   *  composeState 真源 — 快照后取消/更换回复经实时读自然反映, 与文本快照时刻解耦;
   *  引用缺失/非回复态 → 0=不携带 reply_to) */
  flushDraft(): void {
    if (this.draftTimer >= 0) {
      clearTimeout(this.draftTimer);
      this.draftTimer = -1;
    }
    // RS-5 修复: 判空用 !== 0 — chat_id 可为负 (群组/频道), 原 > 0 使群聊草稿永不落盘
    // (pending 永不消费 → hasPendingFor 恒 true → 恢复守卫对群聊永久拦截, 历史问题一并修)
    if (this.pendingDraftChatId !== 0) {
      const replyRef = this.cb.getReply();
      TDLibService.getInstance().setChatDraft(this.pendingDraftChatId, this.pendingDraftText,
        replyRef ? replyRef.targetId : 0).catch(() => {});
      this.draftFlushedChatId = this.pendingDraftChatId;
      this.draftFlushedText = this.pendingDraftText;
      this.armDraftFlushTimer(this.pendingDraftChatId);
      this.pendingDraftChatId = 0;
      this.pendingDraftText = '';
    }
  }

  /** 立即清空云端草稿并刷新落盘标记 (O-04 直清路径统一入口: 发送/清空/选择贴纸与内联结果后
   *  直接 setChatDraft(id,'') 而不走 flushDraft → 不刷新标记则旧文本回执把已发送内容闪回输入框,
   *  重试窗口内还可能重复发送)。与 flushDraft 同语义: 标记记录 text='' 保留至 '' 回执到达,
   *  draftWatchCb 恢复比对时旧文本回执 (dlg.draft≠'') 被拦截, '' 回执与标记匹配正常放行。 */
  clearCloudDraft(id: number): void {
    this.draftFlushedChatId = id;
    this.draftFlushedText = '';
    this.armDraftFlushTimer(id);
    // FIX-03-2/49-2: 发送/清空路径同步删本地快照, 防已发送/已清空内容重启后回填输入框
    this.removeLocal(id);
    TDLibService.getInstance().setChatDraft(id, '').catch(() => {});
  }

  /** 启动落盘标记 5s 超时兜底 (先清旧定时器防双开): setChatDraft 为 no-op 无回执或调用失败时
   *  标记若不清除会永久残留 → 该会话后续他端非空草稿被恢复守卫误拦截; 超时回调仅当标记仍指向
   *  本次置位的 chatId 才清空, 防超时后旧回执迟到又触发恢复比对误放行 (draftWatchCb 已确认回执
   *  时标记先被清, 此处因 chatId 不匹配空转) */
  private armDraftFlushTimer(chatId: number): void {
    if (this.draftFlushTimer >= 0) {
      clearTimeout(this.draftFlushTimer);
    }
    this.draftFlushTimer = setTimeout(() => {
      this.draftFlushTimer = -1;
      if (this.draftFlushedChatId === chatId) {
        this.draftFlushedChatId = 0;
        this.draftFlushedText = '';
      }
    }, 5000) as number;
  }

  /** 作废未落盘草稿快照 (发送/清空/贴纸/内联等直清路径; 防 1s 防抖定时器把已发送内容写回草稿)。
   *  FIX-03-2/49-2: 同步删除本地快照 — 快照已作废则其本地副本必须一并丢弃,
   *  防重启后已发送/已清空内容回填输入框 (定时发送路径只调本方法不调 clearCloudDraft, 此处必收口) */
  invalidatePending(): void {
    if (this.pendingDraftChatId !== 0) {
      this.removeLocal(this.pendingDraftChatId);
    }
    this.pendingDraftChatId = 0;
    this.pendingDraftText = '';
  }

  /** 账号切换复位 (switchAccountCb 调用; R49 F60 / R48 A49-02): 作废未落盘快照 +
   *  清落盘标记 + 停定时器 + 会话守卫复位。
   *  切号**不 flush** 旧账号在途草稿 — flushDraft 经 TDLibService 单例发送, 切号后
   *  已指向新账号连接, 新旧账号存在相同 chatId (同一私聊) 时串号写入; 直接丢弃内存
   *  快照 (旧账号已落盘部分由云端留存, 本地持久化副本不删 — 与 invalidatePending 的
   *  removeLocal 区分: 切号时刻本机命名空间未切换, 删键存在误删同 chatId 新号草稿面)。
   *  与 dispose 差异: dispose 仅停定时器 (组件销毁语义), resetAccount 同时作废
   *  pending/flushed 内存标记 — 旧标记残留会让新账号同 chatId 会话的草稿恢复被误拦截。 */
  resetAccount(): void {
    // 会话守卫复位: 新账号首个 Dialogs notify 强制走"会话切换"分支 (防新旧账号选中会话
    // id 相同时守卫误判未切换 → 草稿不重载; 原 switchAccountCb 直接赋值, 归入本方法统一收口)
    this.lastDraftChatId = -1;
    if (this.draftTimer >= 0) {
      clearTimeout(this.draftTimer);
      this.draftTimer = -1;
    }
    if (this.draftFlushTimer >= 0) {
      clearTimeout(this.draftFlushTimer);
      this.draftFlushTimer = -1;
    }
    this.pendingDraftChatId = 0;
    this.pendingDraftText = '';
    this.draftFlushedChatId = 0;
    this.draftFlushedText = '';
  }

  /** 回执确认已提交 → 清除落盘标记 (draftWatchCb 调用; chatId 匹配且文本一致才清, 与是否执行
   *  恢复/输入框是否一致无关 — O-04 标记清除与恢复解耦; per-chat FIFO 保证无更旧回执) */
  ackDraftFlushed(id: number, dlg: TGDialog | undefined): void {
    if (this.draftFlushedChatId === id && dlg && dlg.draft === this.draftFlushedText) {
      this.draftFlushedChatId = 0;
      this.draftFlushedText = '';
      // FIX-03-2/49-2: 回执确认云端已持有该草稿 → 本地快照副本已冗余, 同步删除
      // (与标记清除同点; 回执未达/flush 失败时本地副本保留作离线兜底)
      this.removeLocal(id);
      // 回执已确认: 同步取消超时兜底定时器 (防残留定时器稍后空转, 与标记清除保持一致)
      if (this.draftFlushTimer >= 0) {
        clearTimeout(this.draftFlushTimer);
        this.draftFlushTimer = -1;
      }
    }
  }

  /** 本会话是否有未落盘草稿快照 (恢复守卫: 有在途输入则跳过恢复, 防服务端回执覆盖在途输入) */
  hasPendingFor(chatId: number): boolean {
    return this.pendingDraftChatId === chatId;
  }

  /** 落盘标记比对 (恢复守卫: 本会话无在途提交或回执文本与最近已提交一致 → 放行;
   *  有在途提交且文本不一致 → 旧草稿回执迟到, 跳过恢复, 防覆盖在途输入 O-04) */
  isFlushedMatch(chatId: number, draftText: string): boolean {
    return this.draftFlushedChatId !== chatId || draftText === this.draftFlushedText;
  }

  /** 组件销毁清理定时器 (aboutToDisappear: 先 flushDraft 再调本方法, 防定时器泄漏) */
  dispose(): void {
    if (this.draftTimer >= 0) {
      clearTimeout(this.draftTimer);
      this.draftTimer = -1;
    }
    if (this.draftFlushTimer >= 0) {
      clearTimeout(this.draftFlushTimer);
      this.draftFlushTimer = -1;
    }
  }
}

// TDLib 单账号客户端 (多账号支持的基础单元)
// 每个已登录/登录中的账号一个 TDLibClient:
//   - 独立 clientId (native createClientId) 与独立数据库目录 (acct_<n>)
//   - 独立请求队列 (per-client @extra 序列号, 避免跨账号冲突)
//   - 独立授权状态机 (authState / 二维码 link / 连接状态)
// native 事件循环为全局单队列 (td_receive 收集所有 client 事件, 事件带 @client_id),
// 由 TDLibService.poll() 按 @client_id 路由到对应 TDLibClient.handleEvent()。
import tdlib from 'libtdlib.so';
import { deviceInfo } from '@kit.BasicServicesKit';
import { AppConfig } from '../service/AppConfig';
import { rs } from '../service/ResText';
import { Logger } from '../system/Logger';
import { fileIo as fs } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';
// R53: getBundleInfoForSelfSync 取应用版本号 (application_version 与工程版本脱钩, 见 appVersion())
import { bundleManager } from '@kit.AbilityKit';

const L: Logger = Logger.module('TDLibClient');
export enum TDAuthState {
  None = 0,
  WaitTdlibParameters = 1,
  WaitEncryptionKey = 2,
  WaitPhoneNumber = 3,
  WaitCode = 4,
  WaitPassword = 5,
  WaitOtherDeviceConfirmation = 6,   // 二维码登录: 等待另一台设备扫描确认
  Ready = 7,
  Closed = 8,
  WaitRegistration = 9,              // 新手机号: 需要填写名字完成注册
}

export interface TDError {
  code: number;
  message: string;
}

/** 46-1 (R10): 离线挂起错误码 — send() 超时且连接未就绪时以此码 reject。
 *  发送链 (History.ets sendWithOutbox) 据此把载荷入 PendingOutbox 持久化兜底
 *  (占位不标 Failed、不弹错); 非发送类调用方不识别此码, 按普通失败处理 (行为不变)。 */
export const TD_PENDING_CODE: number = -2;

/** FIX-42a-6c: 请求超时错误码 (连接已就绪仍超时 = 真异常, 区别于 TD_PENDING_CODE)。
 *  判定一律按错误码而非消息文案: 错误消息已资源化 (rs 解析), 文本随语言变化, 不可作判定依据。 */
export const TD_TIMEOUT_CODE: number = -3;

/** R61 (设计文档 §5.7): 客户端已关闭错误码 — close() 之后的新 send 立即以此码 reject
 *  (不等 15s 超时); 调用方不识别此码时按普通失败处理 (行为与旧 code:-1 一致, 消息可读) */
export const TD_CLOSED_CODE: number = -4;

/** R61 (设计文档 §5.1): pending 登记项 — 除 resolver 外记录请求类型与发起时间,
 *  供超时/晚到响应的诊断日志 (seq → 请求类型/迟到时长) */
interface PendingEntry {
  resolver: (result: Record<string, Object>) => void;
  method: string;
  startedAt: number;
}

/** R61: 最近请求登记项 (晚到响应诊断) — 与 PendingEntry 分离: 正常完成即撤销,
 *  超时/晚到场景保留供 lateRequestInfo 查询 (内存有界, 上限 256) */
interface RecentEntry {
  method: string;
  startedAt: number;
}

/** R61: lateRequestInfo 返回项 (晚到响应诊断: 请求类型 + 迟到时长) */
interface LateRequestInfo {
  method: string;
  elapsedMs: number;
}

/** R53 (P2-4): setTdlibParameters 首次等待窗口 — TdDb::open 在数据库调度线程异步执行,
 *  大库 binlog 重放可能超过默认 15s; 超时后走 getAuthorizationState 探针二次确认 (不直接判失败) */
const SET_PARAMS_TIMEOUT_MS: number = 60000;
/** R53 (P2-4): 超时后状态探针的等待窗口 — 探针请求排在 TDLib pending 队列队尾
 *  (Td.cpp:299 run_request), DB 打开完成 (无论成败) 后才返回, 等效把总等待窗口放大到 ~120s */
const SET_PARAMS_PROBE_TIMEOUT_MS: number = 60000;

/** 46-1: 判定是否为离线挂起结果 (send 超时且连接非 ready) */
export function isTdPendingError(e: Object): boolean {
  const raw: TDError | null = e as TDError | null;
  return raw !== null && raw !== undefined && raw.code === TD_PENDING_CODE;
}

/**
 * 单账号 TDLib 客户端封装。
 * 事件解析/授权状态机/请求超时逻辑从原 TDLibService 提取, 语义不变。
 */
export class TDLibClient {
  /** 账号序号 (数据库目录 acct_<index> 与 UI 切换标识) */
  readonly index: number;
  /** TDLib api_id/api_hash — 与 tdesktop 同源内置默认凭据。
   *  17349 / 344583e45741c457fe1862106095a5eb 是 Telegram 公开的测试 ID
   *  (tdesktop 同源常量), 对齐原生 PC/安卓 Telegram 客户端体验: 启动即用, 不要求用户自申请。
   *  历史说明: R53 Y17 曾要求发布前自申请 + 入口注入 + 守门; R57 收口整体移除 (用户明确
   *  要求对齐原生客户端), AppConfig 通道也同步废弃。如未来需切自有凭据, 直接改这两行即可。 */
  static apiId: number = 17349;
  static apiHash: string = '344583e45741c457fe1862106095a5eb';

  /** R53 (P3): 应用版本号 (setTdlibParameters application_version, 设备注册/会话列表展示)。
   *  官方语义 (@kit.AbilityKit bundleManager): getBundleInfoForSelfSync 同步取本应用 bundle
   *  信息, GET_BUNDLE_INFO_DEFAULT 基础字段含 versionName (随 module.json5 构建产物);
   *  与 SettingsPanel/AboutPanel 同惯例; 失败回退 '1.0.0' 不阻断数据库打开 */
  static appVersion(): string {
    try {
      const info = bundleManager.getBundleInfoForSelfSync(bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT);
      if (info.versionName && info.versionName.length > 0) {
        return info.versionName;
      }
    } catch (e) { /* 读失败回退默认 */ }
    return '1.0.0';
  }
  /** R49 F57: UI 语言码 → TDLib system_language_code ('zh-hans'→'zh' / 'en'→'en';
   *  setTdlibParameters 头部语义, 服务端按此下发系统消息语言; 未知回退 'zh' 与旧硬编码一致) */
  static tdSystemLangCode(): string {
    return AppConfig.getInstance().language === 'en' ? 'en' : 'zh';
  }
  /** R49 F57: UI 语言码 → TDLib 语言包 ID (tdesktop 目标语言包: 'en'/'zh-hans'; 未知回退 'zh-hans') */
  static tdLanguagePackId(): string {
    return AppConfig.getInstance().language === 'en' ? 'en' : 'zh-hans';
  }
  /** native 客户端 id (createClientId) */
  clientId: number = 0;
  /** 数据库目录 (setTdlibParameters) */
  dbDir: string = '';
  authState: TDAuthState = TDAuthState.None;
  connectionState: string = 'empty';
  setuped: boolean = false;
  loadFailed: boolean = false;
  /** H8: 数据库加密密钥 (base64; 空=不加密) */
  private dbEncKey: string = '';
  /** H8: 数据库解锁失败的可读错误 (非空 = 候选密钥均失败/超时, UI 应展示并引导重试或清除本地数据) */
  encKeyError: string = '';
  /** H8: 候选密钥游标 (0=dbEncKey, 1=空密钥; 401 密钥错误时按序推进) */
  private encKeyTryIdx: number = 0;
  /** H8: 候选密钥列表 (dbEncKey 非空时 [dbEncKey, ''], 否则 ['']; 空密钥兼容旧版未加密库) */
  private encKeyCandidates: string[] = [];
  /** H8: 本次会话是否已对旧库执行过加密迁移 (setDatabaseEncryptionKey) */
  private encMigrated: boolean = false;
  /** R53 (P2-4): setTdlibParameters 超时后是否已发过 getAuthorizationState 探针 (每轮 setParams 一次) */
  private paramsProbed: boolean = false;
  /** R53 (P2): dumpTdLogTail 节流时间戳 (ms; 0=未执行过; 两次诊断输出间隔 ≥60s,
   *  防批量请求连续超时 (如断网) 时每次超时都全量读文件刷屏 hilog) */
  private lastLogTailTs: number = 0;
  /** 最近一次授权状态附带数据 (WaitCode 的 code_info (验证码类型) / WaitOtherDeviceConfirmation 的 link 等) */
  lastAuthData: Record<string, Object> | undefined = undefined;
  /** 上次授权附带数据的序列化串 (数据变化也触发监听者 —— 二维码 token 刷新推送同状态新 link 依赖此检测) */
  lastAuthDataJson: string = '';
  /** F64 (B02-1): 待同意服务条款载荷 (updateTermsOfService 事件原文; undefined=无待同意条款)。
   *  载荷含 terms_of_service_id:string + terms_of_service:termsOfService{text:formattedText,
   *  min_user_age:int32, show_popup:Bool} (td_api.tl:10863/180)。 */
  lastTermsData: Record<string, Object> | undefined = undefined;
  /** F64: 上次待同意条款载荷的序列化串 (载荷变化也触发监听者) */
  lastTermsDataJson: string = '';

  private seq: number = 1;
  private pending: Map<number, PendingEntry> = new Map();
  /** R61: 最近请求登记 (extra → 请求类型/发起时间), 供"晚到响应"诊断日志;
   *  上限 256 条, 消费/超限即删, 内存有界 (设计文档 §5.1) */
  private recent: Map<number, RecentEntry> = new Map();
  private recentOrder: number[] = [];

  constructor(index: number) {
    this.index = index;
  }

  /** 创建 native 客户端 (createClientId)。失败置 loadFailed。 */
  create(): void {
    try {
      // R53 P2-1 (Y20): 重建客户端 (clearAccountData 登出回退/清除本地数据路径) 时复位
      // 授权状态机 — 不清则重建后到 TDLib 推新 updateAuthorizationState 前广播残留旧
      // Ready (clearAccountData 在 setParams 后立即广播 authState), UI 短暂停留在已清空
      // 账号的"主窗口" (数百 ms~数秒); setuped 残留 true 会让 retrySetup 提前返回
      this.authState = TDAuthState.None;
      this.lastAuthData = undefined;
      this.lastAuthDataJson = '';
      this.setuped = false;
      this.encKeyError = '';
      this.encKeyTryIdx = 0;
      // F64: 重建客户端 (clearAccountData 登出/清除本地数据路径) 时清掉旧会话的待同意条款,
      // 避免残留 ToS 弹窗跟随新登录流程
      this.lastTermsData = undefined;
      this.lastTermsDataJson = '';
      this.clientId = tdlib.createClientId() as number;
      if (!this.clientId || this.clientId <= 0) {
        throw new Error('createClientId 返回非正数: ' + this.clientId);
      }
      // R61: 重建成功复位 loadFailed (防残留 true 导致 send 全拒) 并清空在途登记
      // (残留定时器回调检查 pending.has 为 false 空转, 无害)
      this.loadFailed = false;
      this.pending.clear();
      this.recent.clear();
      this.recentOrder = [];
    } catch (e) {
      this.loadFailed = true;
      L.error('TDLib createClientId 失败 (账号 %{public}d): %{public}s', this.index, JSON.stringify(e));
    }
  }

  /**
   * 设置 TDLib 参数 + 独立数据库目录 (登录前必须)。
   *  每个账号独立目录, 多账号互不干扰。
   *  H8: database_encryption_key 加密本地数据库 (tl:11181; 密钥由 AppConfig 首次启动生成)。
   *  密钥解锁语义 (本版 TDLib 1.8.66 无 authorizationStateWaitEncryptionKey 状态):
   *  数据库打开失败 (密钥不匹配) 时 setTdlibParameters 直接返回
   *  401 "Wrong database encryption key" (TdDb.cpp:184), 客户端回到 WaitTdlibParameters 可重试。
   *  因此"解锁" = 依次用候选密钥 (dbEncKey → 空密钥) 重发 setTdlibParameters;
   *  不能改用 setDatabaseEncryptionKey (tl:11298) —— 它是 binlog change_key 语义,
   *  仅 DB 打开后可用, WaitParameters 状态下调用会被 400 拒绝。
   */
  async setParams(dbDir: string, dbEncKey: string = ''): Promise<void> {
    this.dbDir = dbDir;
    this.dbEncKey = dbEncKey;
    this.encKeyError = '';
    this.encKeyTryIdx = 0;
    // 候选密钥: [dbEncKey, 空密钥]。空密钥用于打开旧版未加密库
    // (打开成功后由 handleEvent 在连接 ready 时 setDatabaseEncryptionKey 补加密)
    this.encKeyCandidates = dbEncKey.length > 0 ? [dbEncKey, ''] : [''];
    this.setupLogFile(dbDir);
    await this.openDatabaseWithCandidate();
  }

  /** 用当前候选密钥打开数据库; 401 密钥错误时自动换下一个候选密钥重试。 */
  private async openDatabaseWithCandidate(): Promise<void> {
    const key: string = this.encKeyCandidates[this.encKeyTryIdx];
    const params: Record<string, Object> = {
      'use_test_dc': false,
      'database_directory': this.dbDir,
      'files_directory': this.dbDir + '/files',
      'use_message_database': true,
      'use_secret_chats': true,
      'api_id': TDLibClient.apiId,
      'api_hash': TDLibClient.apiHash,
      // R49 F57: system_language_code 随 UI 语言 (AppConfig.language → 'zh'/'en'),
      // 不再硬编码 'zh' (R48 A28-1/A42 P2: TDLib 侧语言不随 UI 切换)
      'system_language_code': TDLibClient.tdSystemLangCode(),
      // 官方语义 (@kit.BasicServicesKit deviceInfo): marketName 为厂商市场名称, 部分设备为空,
      // 官方建议空时回退 productModel (产品型号); displayVersion 为系统显示版本号 (如 5.0.0)
      'device_model': deviceInfo.marketName.length > 0 ? deviceInfo.marketName : deviceInfo.productModel,
      'system_version': deviceInfo.displayVersion,
      // R54 C1: 应用版本接线 — 原硬编码 '1.0.0' (appVersion() 零调用方);
      // 设备注册/会话列表展示用真实构建版本 (getBundleInfoForSelfSync, 失败回退 '1.0.0')
      'application_version': TDLibClient.appVersion(),
      // R33: 本版 schema 无 enable_storage_optimizer 字段 (td_api.tl:11181 setTdlibParameters),
      // TDLib JSON 接口忽略未知字段, 原字段不生效; 如需调整存储优化走 setOption('use_storage_optimizer')
      'use_file_database': true,
      'use_chat_info_database': true,
    };
    if (key.length > 0) {
      params['database_encryption_key'] = key;   // bytes = base64 字符串
    }
    try {
      // 超时放大到 60s: DB 打开/密钥校验在 TDLib 数据库线程异步执行, 大库重放可能超过默认 15s
      await this.send('setTdlibParameters', params, 60000);
      this.setuped = true;
      L.info('数据库已打开(账号 %{public}d, 加密=%{public}s)',
        this.index, key.length > 0 ? '是' : '否(旧库, ready 后迁移)');
    } catch (e) {
      const raw: TDError | null = e as TDError | null;
      const errCode: number = raw && typeof raw.code === 'number' ? raw.code : -1;
      const errMsg: string = raw && raw.message ? raw.message : String(e);
      // 401 = 密钥不匹配 (TdDb.cpp:184); 换下一个候选密钥 (dbEncKey → 空密钥)
      const wrongKey: boolean = errCode === 401 || errMsg.includes('Wrong database encryption key');
      if (wrongKey && this.encKeyTryIdx + 1 < this.encKeyCandidates.length) {
        this.encKeyTryIdx++;
        L.warn('数据库密钥不匹配(账号 %{public}d), 改用候选密钥 %{public}d/%{public}d 重试: %{public}s',
          this.index, this.encKeyTryIdx + 1, this.encKeyCandidates.length, errMsg);
        await this.openDatabaseWithCandidate();
        return;
      }
      // 候选密钥耗尽 / 非密钥类错误 (库损坏、超时等)
      const msg: string = wrongKey
        ? rs('db_unlock_failed', '数据库解锁失败: 本地保存的密钥与空密钥均无法打开数据库, 请重试; 仍失败需清除本地数据重新登录')
        : rs('db_open_failed_prefix', '数据库打开失败: ') + errMsg;
      this.encKeyError = msg;
      // 复用既有枚举值上报 UI: 本版 TDLib 不会下发 WaitEncryptionKey,
      // 由本类在解锁失败时置位, lastAuthData.error 携带可读信息
      // (UI 经 TDLibService.onAuthState 注册即回调, 见 TDLibService.ets:209-214)
      this.authState = TDAuthState.WaitEncryptionKey;
      // ArkTS: 对象字面量需显式类型 (Record<string, Object> 逐值可解析; 键引号化满足字典字面量判定)
      const authErr: Record<string, Object> = { 'error': msg };
      this.lastAuthData = authErr;
      this.lastAuthDataJson = JSON.stringify(this.lastAuthData);
      L.error('数据库打开失败(账号 %{public}d, 密钥候选已耗尽): %{public}s', this.index, msg);
      throw new Error(msg);
    }
  }

  /** R54 C1: 原 retrySetup 零调用方 (TDLibService.getEncKeyError/retrySetup 同删) —
   *  DB 解锁重试已由 openDatabaseWithCandidate 内部候选密钥自动遍历承担
   *  (encKeyTryIdx 推进), UI 无需手动重试入口; 需恢复时经
   *  setTdlibParameters 重新走 setup 链。 */

  /**
   * R49 F57: 语言包接线 —— TDLib 侧服务消息/系统文案跟随 UI 语言 (A42 P2 方案②)。
   *  tl 语义 (td/td/telegram/LanguagePackManager.cpp / OptionManager.cpp):
   *  - localization_target: 语言包目标, 默认空 = 语言包同步完全关闭, 必须显式设置
   *    (LanguagePackManager 构造 CHECK 空值合法, start_up 直接 return);
   *  - language_pack_id: 切换时 TDLib 自动重新下载语言包并推送 updateLanguagePackStrings
   *    (OptionManager 'l' 分支 → on_language_code_changed → inc_generation; 同值幂等);
   *  - language_pack_database_path: 本地缓存库目录 (LanguagePackManager 自带 SQLite 缓存)。
   *    本 fork 该 option 仅客户端创建时读取一次 (LanguagePackManager 构造, Td.cpp:1341),
   *    运行时设置不生效; 无缓存不影响联网翻译 (仅离线回退受限), 仍设置以对齐官方接线。
   *  失败不抛出: 语言切换主链路不被 TDLib 侧失败阻塞 (仅记日志)。
   */
  async applyLanguagePack(): Promise<void> {
    if (this.loadFailed || !this.clientId || this.dbDir.length === 0) return;
    const packId: string = TDLibClient.tdLanguagePackId();
    const target: Record<string, Object> = { '@type': 'optionValueString', 'value': 'tdesktop' };
    const dbPath: Record<string, Object> = { '@type': 'optionValueString', 'value': this.dbDir + '/language-pack' };
    const pack: Record<string, Object> = { '@type': 'optionValueString', 'value': packId };
    try {
      await this.send('setOption', { 'name': 'localization_target', 'value': target });
      await this.send('setOption', { 'name': 'language_pack_database_path', 'value': dbPath });
      await this.send('setOption', { 'name': 'language_pack_id', 'value': pack });
      L.info('TDLib 语言包已应用(账号 %{public}d): %{public}s', this.index, packId);
    } catch (e) {
      L.warn('TDLib 语言包应用失败(账号 %{public}d): %{public}s', this.index, JSON.stringify(e));
    }
  }

  /** 把 TDLib 内部日志写入文件 (落盘才能诊断网络/代理问题) */
  private setupLogFile(databaseDirectory: string): void {
    try {
      const path = databaseDirectory + '/tdlib.log';
      const req = '{"@type":"setLogStream","log_stream":{"@type":"logStreamFile","path":"'
        + path + '","max_file_size":10485760}}';
      tdlib.execute(req) as string | null;
      L.info('TDLib 日志落盘: %{public}s', path);
    } catch (e) {
      L.warn('setLogStream 失败: %{public}s', JSON.stringify(e));
    }
  }

  /**
   * 发送请求并等待响应 (@extra 关联)。默认 15 秒无响应视为超时;
   * timeoutMs 可放大 —— 部分请求 (如 requestQrCodeAuthentication) 的响应要等
   * TDLib 内部网络请求完成才返回, 内部重试退避可达 60s, 固定 15s 会误报超时。
   */
  send(method: string, params: Record<string, Object | null>, timeoutMs: number = 15000): Promise<Record<string, Object>> {
    return new Promise<Record<string, Object>>((resolve, reject) => {
      // R61 (P2-5): close() 之后 clientId 已置 0 — 立即以 TD_CLOSED_CODE reject, 不等超时
      if (this.loadFailed) {
        reject({ code: -1, message: rs('td_not_loaded', 'TDLib 未加载') } as TDError);
        return;
      }
      if (!this.clientId) {
        reject({ code: TD_CLOSED_CODE, message: rs('td_client_closed', 'TDLib 已关闭') } as TDError);
        return;
      }
      const extra = this.seq++;
      const startedAt: number = Date.now();
      const timerId: number = setTimeout(() => {
        if (this.pending.has(extra)) {
          this.pending.delete(extra);
          // 46-1 (R10): 超时语义修正 — 连接未就绪 (empty/waiting/connecting/updating) 时,
          // 请求仍留在 TDLib 内部网络队列 (NetQueryDispatcher 挂起, 内部重试退避约 60s,
          // 连接恢复后 TDLib 自会重发, 响应晚到由 consume 按残留丢弃) → 返回 pending 标记
          // 而非 error: 发送链据此入 PendingOutbox 持久化兜底, 占位不标 Failed、不弹错;
          // 连接已就绪仍超时 = 真异常, 维持原 error 语义 (调用方按失败处理)
          if (this.connectionState !== 'ready') {
            L.warn('TDLib 请求挂起(连接未就绪, 账号 %{public}d): %{public}s, connState=%{public}s',
              this.index, method, this.connectionState);
            // FIX-42a-6c: 消息资源化 (该 TDError 可经 lastError/登录页 fmtErr 直显); 判定走 TD_PENDING_CODE 不走文案
            reject({ code: TD_PENDING_CODE, message: rs('td_request_pending_prefix', 'TDLib 请求挂起(离线): ') + method } as TDError);
            return;
          }
          L.error('TDLib 请求超时(账号 %{public}d): %{public}s, connState=%{public}s, pending=%{public}d',
            this.index, method, this.connectionState, this.pending.size);
          void this.dumpTdLogTail();
          // FIX-42a-6c: 超时改专用错误码 TD_TIMEOUT_CODE + 资源化消息 —
          // 原 code -1 + 消息含"超时"双条件判定: 消息资源化后 en_US 无"超时"字样, 判定按码走
          reject({ code: TD_TIMEOUT_CODE, message: rs('td_request_timeout_prefix', 'TDLib 请求超时: ') + method } as TDError);
        }
      }, timeoutMs) as number;
      // R61: pending 登记携带请求类型/发起时间 (晚到响应诊断用)
      this.pending.set(extra, { resolver: (result: Record<string, Object>) => {
        clearTimeout(timerId);
        this.recent.delete(extra);   // 正常完成, 撤销诊断登记
        const rType = result['@type'] as string;
        if (rType === 'error') {
          const rawErr: TDError = {
            code: result['code'] as number,
            message: result['message'] as string,
          };
          reject(this.friendlyError(rawErr, method));
        } else {
          resolve(result);
        }
      }, method: method, startedAt: startedAt } as PendingEntry);
      // R61: 诊断登记 (有界 256; 超时/晚到场景保留供 lateRequestInfo 查询)
      this.recent.set(extra, { method: method, startedAt: startedAt } as RecentEntry);
      this.recentOrder.push(extra);
      if (this.recentOrder.length > 256) {
        const oldest: number | undefined = this.recentOrder.shift();
        if (oldest !== undefined) {
          this.recent.delete(oldest);
        }
      }
      const req: Record<string, Object | null> = { '@type': method, '@extra': extra };
      Object.keys(params).forEach((k: string) => {
        req[k] = params[k];
      });
      try {
        tdlib.send(this.clientId, JSON.stringify(req));
      } catch (e) {
        // FIX-034: tdlib.send 同步抛异常 (JSON.stringify/NAPI 调用失败) 时立即 reject —
        // 原实现异常漏出 Promise executor 使 Promise 不 settle, 只能等 15s 超时兜底;
        // 本地发送故障非离线挂起 (TD_PENDING_CODE/连接未就绪) 语义, 按普通失败处理
        this.pending.delete(extra);
        this.recent.delete(extra);
        clearTimeout(timerId);
        reject({ code: -1, message: rs('td_send_failed', 'TDLib 请求发送失败: ') + method } as TDError);
        return;
      }
    });
  }

  /** 消费请求响应 (@extra)。
   *  返回 true: 命中 pending, 已 resolve Promise (调用方 return, 不走业务事件链, 避免重复处理)。
   *  返回 false: 未命中 (请求已超时被清除, 此为晚到的带 @extra 残留事件)。
   *  R61: 未命中时调用方应经 lateRequestInfo(extra) 取请求类型/迟到时长记日志 (设计文档 §5.1) */
  consume(extra: number, event: Record<string, Object>): boolean {
    const entry = this.pending.get(extra);
    if (entry) {
      this.pending.delete(extra);
      entry.resolver(event);
      return true;
    }
    return false;
  }

  /** R61 (设计文档 §5.1): 晚到响应诊断 — 未命中 pending 的带 @extra 事件,
   *  查最近请求登记返回 { method, elapsedMs }, 供路由层记录"迟到时长"日志;
   *  无登记 (正常完成已撤销 / 未知 extra) 返回 undefined。 */
  lateRequestInfo(extra: number): LateRequestInfo | undefined {
    const info = this.recent.get(extra);
    if (info === undefined) {
      return undefined;
    }
    this.recent.delete(extra);   // 已消费, 撤销登记 (内存有界)
    return { method: info.method, elapsedMs: Date.now() - info.startedAt } as LateRequestInfo;
  }

  /** 处理事件: 更新本账号授权/连接状态 (update 业务事件由 TDLibService 分发给 UI) */
  handleEvent(event: Record<string, Object>): void {
    const type = event['@type'] as string;
    if (type === 'updateAuthorizationState') {
      const state = event['authorization_state'] as Record<string, Object>;
      this.handleAuthState(state);
    } else if (type === 'updateConnectionState') {
      const st = event['state'] as Record<string, Object> | undefined;
      const stType = st ? (st['@type'] as string) : 'connectionStateEmpty';
      let mapped = 'empty';
      if (stType === 'connectionStateConnecting') mapped = 'connecting';
      // R8 补修 (43-3): 代理连接中状态缺失映射 → 归入 connecting (UI 显示"连接中"而非"未连接")
      else if (stType === 'connectionStateConnectingToProxy') mapped = 'connecting';
      else if (stType === 'connectionStateReady') mapped = 'ready';
      else if (stType === 'connectionStateUpdating') mapped = 'updating';
      else if (stType === 'connectionStateWaitingForNetwork') mapped = 'waiting';
      this.connectionState = mapped;
      // H8: 旧版未加密库迁移 —— 首次 ready 后设置加密密钥 (幂等单次;
      // 新库参数已带密钥, 此处重复设置同密钥无副作用)
      if (mapped === 'ready' && !this.encMigrated && this.dbEncKey.length > 0) {
        this.encMigrated = true;
        // tl:11298 setDatabaseEncryptionKey new_encryption_key:bytes —— binlog change_key 语义,
        // 仅 DB 已打开后可用 (与解锁无关; 解锁走 setParams 候选密钥重试)。
        // 失败不能静默吞掉: 否则库保持未加密且无任何观测手段, 详见 reports/50-db-storage.md §7
        this.send('setDatabaseEncryptionKey', { 'new_encryption_key': this.dbEncKey }).catch((e: Object) => {
          L.error('setDatabaseEncryptionKey 迁移加密失败(账号 %{public}d): %{public}s',
            this.index, JSON.stringify(e));
        });
      }
      // R49 F57: 连接就绪后同步 TDLib 语言包 (option 幂等, 重复应用无副作用;
      // 与加密迁移独立 —— 未加密账号同样需要语言包)
      if (mapped === 'ready') {
        this.applyLanguagePack();
      }
    } else if (type === 'updateTermsOfService') {
      // F64 (B02-1): 待同意服务条款 (td_api.tl:10863 updateTermsOfService
      // terms_of_service_id:string terms_of_service:termsOfService = Update)。
      // 语义: 服务端有新的服务条款待用户回应, 客户端须展示 terms_of_service.text.text
      // 并调用 acceptTermsOfService (同意) 或 deleteAccount(reason="Decline ToS update")
      // (拒绝, 官方文档 td_api.tl:10863; 拒绝路径 AuthManager.cpp:963-981)。
      // 本 fork 该事件由 TermsOfServiceManager 在授权完成后推送 (TermsOfServiceManager.cpp:109
      // init 前置 is_authorized, AuthManager.cpp:1551 登录成功时 init; 重复推送经
      // lastTermsDataJson 去重) — 登录中的 ToS 走 authorizationStateWaitRegistration.
      // terms_of_service (tl:230, 由 handleAuthState 存入 lastAuthData)。
      this.lastTermsData = event;
      this.lastTermsDataJson = JSON.stringify(event);
    }
  }

  /** 授权状态机 (td_api.tl authorizationState*) */
  private handleAuthState(state: Record<string, Object>): void {
    const sType = state['@type'] as string;
    let mapped = TDAuthState.None;
    let data: Record<string, Object> | undefined;
    if (sType === 'authorizationStateWaitTdlibParameters') {
      mapped = TDAuthState.WaitTdlibParameters;
    } else if (sType === 'authorizationStateWaitEncryptionKey') {
      // 本版 TDLib (1.8.66) schema 无此授权状态 (td_api.tl 无 authorizationStateWaitEncryptionKey),
      // 此分支永不命中。旧实现在此调用不存在的 checkDatabaseEncryptionKey (必失败) 已删除;
      // 数据库密钥解锁统一走 setParams → openDatabaseWithCandidate
      // (setTdlibParameters 返回 401 密钥错误时按候选密钥重试)。
      // 该枚举值仅保留给本类解锁失败时置位上报 UI (见 openDatabaseWithCandidate)
      mapped = TDAuthState.WaitEncryptionKey;
    } else if (sType === 'authorizationStateWaitPhoneNumber') {
      mapped = TDAuthState.WaitPhoneNumber;
    } else if (sType === 'authorizationStateWaitCode') {
      mapped = TDAuthState.WaitCode;
      data = state;   // 含 code_info (短信/电话/Telegram 消息), 供 UI 显示验证码类型 (H1b schema)
    } else if (sType === 'authorizationStateWaitPassword') {
      mapped = TDAuthState.WaitPassword;
    } else if (sType === 'authorizationStateWaitRegistration') {
      mapped = TDAuthState.WaitRegistration;
      data = state;
    } else if (sType === 'authorizationStateWaitOtherDeviceConfirmation') {
      mapped = TDAuthState.WaitOtherDeviceConfirmation;
      data = state;
    } else if (sType === 'authorizationStateReady') {
      mapped = TDAuthState.Ready;
    } else if (sType === 'authorizationStateClosed') {
      mapped = TDAuthState.Closed;
    }
    this.authState = mapped;
    this.lastAuthData = data;
    this.lastAuthDataJson = data !== undefined ? JSON.stringify(data) : '';
  }

  /** 错误可读化: FLOOD_WAIT/401/403/404 转中文提示 (UI 直接展示 err.message) */
  private friendlyError(err: TDError, method: string): TDError {
    const msg: string = err.message;
    const flood = /FLOOD_WAIT_(\d+)/.exec(msg);
    if (flood) {
      const secs = parseInt(flood[1]);
      if (isNaN(secs)) {
        err.message = rs('flood_wait_generic', '操作过于频繁, 请稍后再试');
        return err;
      }
      if (secs >= 60) {
        err.message = rs('flood_wait_min', '操作过于频繁, 请 %1$d 分钟后再试', Math.ceil(secs / 60));
      } else {
        err.message = rs('flood_wait_sec', '操作过于频繁, 请 %1$d 秒后再试', secs);
      }
      return err;
    }
    if (msg.includes('PHONE_NUMBER_INVALID')) {
      err.message = rs('auth_phone_invalid', '手机号格式不正确');
    } else if (msg.includes('PHONE_CODE_INVALID')) {
      err.message = rs('auth_code_invalid', '验证码错误');
    } else if (msg.includes('PHONE_CODE_EXPIRED')) {
      err.message = rs('auth_code_expired', '验证码已过期, 请重新获取');
    } else if (msg.includes('PASSWORD_HASH_INVALID')) {
      err.message = rs('auth_password_wrong', '两步验证密码错误');
    } else if (msg.includes('AUTH_KEY_UNREGISTERED') || msg.includes('USER_DEACTIVATED')) {
      err.message = rs('auth_session_expired', '账号已失效, 请重新登录');
    } else if (msg.includes('USERNAME_NOT_OCCUPIED')) {
      err.message = rs('auth_username_not_found', '用户名不存在');
    } else if (msg.includes('USERNAME_INVALID')) {
      err.message = rs('auth_username_invalid', '用户名不合法');
    } else if (msg.includes('USERNAME_OCCUPIED')) {
      err.message = rs('auth_username_taken', '用户名已被占用');
    } else if (msg.includes('CHAT_NOT_FOUND')) {
      err.message = rs('auth_chat_gone', '会话不存在');
    } else if (msg.includes('MESSAGE_NOT_FOUND')) {
      err.message = rs('history_msg_gone', '消息不存在或已删除');
    }
    L.error('TDLib 错误 [%{public}s]: %{public}s', method, msg);
    return err;
  }

  /** 超时诊断: 落盘日志尾部打到 hilog (hdc 可抓取)。
   *  R61 (P3-3): 全部改用异步 fs API (open/stat/read/close), 同步 IO 移出主线程 */
  private async dumpTdLogTail(): Promise<void> {
    try {
      if (this.dbDir.length === 0) return;
      const logPath = this.dbDir + '/tdlib.log';
      const file = await fs.open(logPath, fs.OpenMode.READ_ONLY);
      try {
        const stat = await fs.stat(logPath);
        const size = stat.size;
        const readLen = Math.min(size, 16384);
        const buf = new ArrayBuffer(readLen);
        await fs.read(file.fd, buf, { offset: size - readLen });
        const text = util.TextDecoder.create('utf-8').decodeToString(new Uint8Array(buf));
        const lines = text.split('\n');
        const start = Math.max(0, lines.length - 40);
        for (let i = start; i < lines.length; i++) {
          const line = lines[i];
          if (line !== undefined && line.length > 0) {
            L.info('tdlog|acct%{public}d|%{public}s', this.index, line);
          }
        }
      } finally {
        await fs.close(file.fd);
      }
    } catch (e) {
      // 日志不存在则忽略
    }
  }

  /** 关闭客户端 (TDLib 无 destroy_client_id, close 即释放) */
  close(): void {
    // 立即拒绝所有 pending 请求: 避免残留请求拖满 15s 超时并误触发 dumpTdLogTail。
    // resolver 收到 error 型结果会 reject, 并 clearTimeout 各自的超时定时器
    this.pending.forEach((entry: PendingEntry) => {
      try {
        // FIX-42a-6c: 消息资源化 (close 时在途请求的 reject 消息可经调用方 UI 直显)
        entry.resolver({ '@type': 'error', 'code': -1, 'message': rs('td_client_closed', 'TDLib 已关闭') } as Record<string, Object>);
      } catch (e) {
        // 单个 resolver 异常不影响其余清理
      }
    });
    this.pending.clear();
    this.recent.clear();
    this.recentOrder = [];
    if (this.clientId > 0) {
      try {
        tdlib.send(this.clientId, '{"@type":"close"}');
      } catch (e) {
        // ignore
      }
      // R61 (P2-5): 关闭后置 0 — 死客户端不再可 send, close 后新请求立即 reject (TD_CLOSED_CODE,
      // 不等 15s 超时); create() 重建时重新 createClientId 自愈
      this.clientId = 0;
    }
    this.connectionState = 'empty';
  }
}

// R29 47-7 (R28-L3 A 档): 调试码体系 (tdesktop settings_codes.cpp 等价)
// 入口: 全局搜索框输入调试码回车 (SearchOverlay.onSubmitQuery 消费), 命中即执行:
//   - debugmode   切换 TDLib 日志级别 4 (网络细节) ↔ 1 (仅错误), 会话级 (settings_codes.cpp:79-84
//                 Logs::DebugEnabled() 同为会话级开关; 本端对应 td_api.tl setLogVerbosityLevel)
//   - crashplease 故意触发未捕获异常 → CrashRecorder (errorManager) 记录现场 +
//                 appRecovery (module.json5 recoverable:true) 崩溃重启, 回归崩溃恢复链路
//                 (settings_codes.cpp:98-99; 本端无法复刻原生空指针, 用 JS 异常同链路)
//   - unpacklog   把 TDLib 日志 (tdlib.log, TDLibClient.setupLogFile 落盘) 复制到缓存目录,
//                 供 hdc 拉取/用户查看 (settings_codes.cpp:214-257 解包 base64+gzip Log 段;
//                 本端 TDLib 日志为明文文本, 复制即等价"取出日志")
// R30 FIX-W6 门控: 三调试码仅 AppConfig.debugEnabled=true (调试版) 可执行;
// 发布版 (debugEnabled=false) 一律拦截返回 dbg_disabled, 不回落到搜索。
// 未命中 → handled=false, 调用方按正常搜索继续 (tdesktop 对未知码静默, 本端同语义)。
// 结果文案经 messageKey/fallback 返回, 由调用方 rs() 取词 (entry base/en_US), 本模块不触 UI。
import { fileIo as fs } from '@kit.CoreFileKit';
import { Logger } from './Logger';
import { AppConfig } from '../service/AppConfig';
import { AppContext } from '../service/AppContext';
import { TDLibService } from '../network/TDLibService';

const L: Logger = Logger.module('DebugCodes');

/** 调试码执行结果 (调用方渲染 toast; arg 为可选占位参数, 如 unpacklog 输出路径) */
export interface DebugCodeResult {
  /** true=命中调试码已执行 (调用方清空搜索词不再搜索) */
  handled: boolean;
  /** 结果文案资源 key (entry base/en_US) */
  messageKey: string;
  /** 中文兜底文案 (资源缺失/取词失败时) */
  fallback: string;
  /** 可选占位参数 (rs 的 %1$s/%1$d; 未定义=无参) */
  arg?: string | number;
}

/**
 * 调试码执行器 (单例; 无状态 UI 依赖, core 层可直接调用)。
 * 所有实现走 TDLibService.execute (同步) / fs (文件复制), 失败静默降级为对应 fail 文案。
 */
export class DebugCodes {
  private static instance: DebugCodes | null = null;

  static getInstance(): DebugCodes {
    if (!DebugCodes.instance) {
      DebugCodes.instance = new DebugCodes();
    }
    return DebugCodes.instance;
  }

  /** 当前调试模式 (TDLib 日志级别 4=开 / 1=关; 会话级不持久化, tdesktop DebugEnabled 同语义)。
   *  初始值与引擎初始级别对齐 (AppConfig.debugEnabled: 调试版引擎默认 4 → 本标记 true) */
  private debugOn: boolean = AppConfig.getInstance().debugEnabled;

  /** R30 FIX-W6 门控: 已知调试码在发布版 (debugEnabled=false) 一律拒绝执行。
   *  返回 handled=true + dbg_disabled 提示 (不回落到正常搜索, 行为可审计可测试)。 */
  private gateDisabled(code: string): boolean {
    if (AppConfig.getInstance().debugEnabled) {
      return false;
    }
    return code === 'debugmode' || code === 'crashplease' || code === 'unpacklog';
  }

  /** 执行调试码; 未命中返回 handled=false (调用方继续正常搜索)。
   *  发布版 (AppConfig.debugEnabled=false) 已知调试码被 gateDisabled 拦截, 其余语义不变。 */
  handle(code: string): Promise<DebugCodeResult> {
    const c = code.trim();
    if (this.gateDisabled(c)) {
      const r: DebugCodeResult = { handled: true, messageKey: 'dbg_disabled', fallback: '调试功能已禁用' };
      return Promise.resolve(r);
    }
    if (c === 'debugmode') {
      return Promise.resolve(this.toggleDebugMode());
    }
    if (c === 'crashplease') {
      return Promise.resolve(this.crashPlease());
    }
    if (c === 'unpacklog') {
      return this.unpackLog();
    }
    const notFound: DebugCodeResult = { handled: false, messageKey: '', fallback: '' };
    return Promise.resolve(notFound);
  }

  /** debugmode: 切换 TDLib 日志级别 4 ↔ 1 (引擎未启动时 execute 抛异常, 静默) */
  private toggleDebugMode(): DebugCodeResult {
    this.debugOn = !this.debugOn;
    const level: number = this.debugOn ? 4 : 1;
    try {
      // td_api.tl setLogVerbosityLevel: new_verbosity_level 1=仅错误 / 4=网络细节
      TDLibService.getInstance().execute('{"@type":"setLogVerbosityLevel","new_verbosity_level":' + level + '}');
    } catch (e) {
      // 引擎未启动: 忽略 (init 时按门控级别落盘: 调试版 4 / 发布版 1, 下次调试码切换生效)
      L.warn('debugmode 切换日志级别失败: %{public}s', JSON.stringify(e));
    }
    return {
      handled: true,
      messageKey: this.debugOn ? 'dbg_debugmode_on' : 'dbg_debugmode_off',
      fallback: this.debugOn ? '调试模式已开启' : '调试模式已关闭',
    };
  }

  /** crashplease: 故意触发未捕获异常 (50ms 后抛出, 让 toast 先送达)。
   *  链路: errorManager.on('error') (CrashRecorder.enable 已注册) 记录 js_error 现场 →
   *  进程按异常终止 → appRecovery (ALWAYS_RESTART + recoverable:true) 重启 →
   *  设置页 LastCrashedPanel 可查本次崩溃记录。 */
  private crashPlease(): DebugCodeResult {
    setTimeout(() => {
      throw new Error('crashplease: forced crash (R29 47-7 debug code)');
    }, 50);
    return { handled: true, messageKey: 'dbg_crashplease_done', fallback: '已触发崩溃（测试崩溃恢复，应用将重启）' };
  }

  /** unpacklog: 复制活跃账号 tdlib.log → cacheDir/tgoh_debuglog_<ts>.log, 返回路径。
   *  日志目录约定: ${filesDir}/tdlib/acct_<index>/tdlib.log (TDLibClient.setParams)。 */
  private async unpackLog(): Promise<DebugCodeResult> {
    try {
      // R33 FIX-W1: getContext() → AppContext (EntryAbility 注入; 异常由 catch 降级导出失败提示)
      const ctx = AppContext.get();
      const src = ctx.filesDir + '/tdlib/acct_' + TDLibService.getInstance().getActiveIndex() + '/tdlib.log';
      const dst = ctx.cacheDir + '/tgoh_debuglog_' + Date.now() + '.log';
      // fileIo.copyFileSync (API 9+): 文件复制后缓存目录, 进程退出清理不丢失 (cacheDir 仅存储优先级低)
      fs.copyFileSync(src, dst);
      L.info('unpacklog 已导出: %{public}s', dst);
      return { handled: true, messageKey: 'dbg_unpacklog_done', fallback: '调试日志已保存：%1$s', arg: dst };
    } catch (e) {
      // 日志文件不存在/引擎未初始化 → 提示导出失败 (不向上抛, 调用方已按 handled 清空搜索词)
      L.warn('unpacklog 导出失败: %{public}s', JSON.stringify(e));
      return { handled: true, messageKey: 'dbg_unpacklog_fail', fallback: '调试日志导出失败' };
    }
  }
}

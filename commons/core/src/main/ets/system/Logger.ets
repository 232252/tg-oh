// 统一日志封装 (FIX-47a, R21 P2 批量轮)
// - hilog 封装: domain/tag/级别/模块名 集中管理, 替代全仓散落的 hilog(0x0000,'TGOH',...) 直调
// - 落盘 MVP (47-2): filesDir/logs/app.log 追加写, 512KB 超限轮转 app.1.log/app.2.log (旧档删除),
//   写失败静默 + 60s 冷却退避, 不影响业务与 hilog 输出
// - 发布门控 (R52 F087): 落盘默认关 (fail-closed) — 未接线时 release 不写明文 app.log;
//   宿主须在 EntryAbility.onCreate 按 AppConfig.debugEnabled 显式调 setMinLevel/setFileEnabled 开启
//   (R53 F054: 仍待接线, 完整方案含时序注意见 docs/audit/r53/fix/status-054.md, 跨文件轮落地)
// - 架构落点: 实现放 @tgoh/core/system 而非 utils —— check_arch R4 禁止 core -> utils 引用;
//   @tgoh/utils 下 utils/Logger.ets 按设计文档路径再导出 (utils -> core 合法), 供 features/entry 引入
// - hilog 约束 (docs/pitfalls/README, @ohos.hilog.d.ts): domain 合法范围 0x0~0xFFFF,
//   tag <= 31B (本封装 tag = 'TGOH/<模块名>', 最长约 21B), format 4096B 截断由 hilog 处理;
//   隐私: %{private}s 脱敏由 hilog 自身保证, 文件行原样写入 (全仓 0 处 %{private} 用法)
import { hilog } from '@kit.PerformanceAnalysisKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { AppContext } from '../service/AppContext';

const LOG_DOMAIN: number = 0x0000;     // hilog 服务域 (合法 0x0~0xFFFF, 沿用既有 0x0000)
const LOG_TAG: string = 'TGOH';        // tag 前缀, 实际 tag = 'TGOH/<模块名>'; 日志标签模板非 UI 文案, 不资源化 (工具豁免)
const FILE_CAP: number = 512 * 1024;   // app.log 单文件上限 (字节), 超出触发轮转
const FILE_BACKUPS: number = 2;        // 保留 app.1.log / app.2.log, 最旧档删除
const FILE_MAX_LINE: number = 2048;    // 文件单行截断, 防异常消息撑爆文件
const RETRY_MS: number = 60 * 1000;    // 落盘失败后的重试冷却

/** 应用级日志级别门控 (release 构建另受 hilog 全局级别管控, 两者叠加) */
export enum LogLevel {
  DEBUG = 0,
  INFO = 1,
  WARN = 2,
  ERROR = 3,
  FATAL = 4,
}

const LEVEL_CHAR: string[] = ['D', 'I', 'W', 'E', 'F'];

let minLevel: LogLevel = LogLevel.DEBUG;
let fileEnabled: boolean = false;      // 落盘开关 (R52 F087: 默认关 fail-closed, 未接线时不写明文; 宿主按 debugEnabled 显式开启)
let fileReady: boolean = false;        // logs 目录首次初始化成功后置 true
let fileRetryAt: number = 0;           // 落盘异常后的冷却截止时间戳
let logDir: string = '';

/**
 * 统一日志封装 (hilog 直调替代)。
 * 用法: 文件顶部 `const L = Logger.module('<模块名>');` 后 `L.info('fmt %{public}d', x)`。
 */
export class Logger {
  private readonly moduleName: string;

  private constructor(name: string) {
    this.moduleName = name;
  }

  /** 创建模块级 Logger, 模块名进入 tag 与落盘行, 便于按模块过滤 */
  static module(name: string): Logger {
    return new Logger(name);
  }

  /** 设置应用级最低级别 (低于该级别的调用直接丢弃, 不触达 hilog/文件) */
  static setMinLevel(level: LogLevel): void {
    minLevel = level;
  }

  /** 开关文件落盘 (R52 F087: 默认关 — 未显式开启则任何构建不写 app.log;
   *  宿主在 EntryAbility.onCreate 按 AppConfig.debugEnabled 开启 — 接线方案见 status-054, 跨文件轮) */
  static setFileEnabled(on: boolean): void {
    fileEnabled = on;
  }

  debug(format: string, ...args: Object[]): void {
    this.log(LogLevel.DEBUG, format, args);
  }

  info(format: string, ...args: Object[]): void {
    this.log(LogLevel.INFO, format, args);
  }

  warn(format: string, ...args: Object[]): void {
    this.log(LogLevel.WARN, format, args);
  }

  error(format: string, ...args: Object[]): void {
    this.log(LogLevel.ERROR, format, args);
  }

  fatal(format: string, ...args: Object[]): void {
    this.log(LogLevel.FATAL, format, args);
  }

  private log(level: LogLevel, format: string, args: Object[]): void {
    if (level < minLevel) {
      return;
    }
    const tag: string = LOG_TAG + '/' + this.moduleName;
    try {
      // hilog 同步写; %{public}s/%{private}s 等占位符原样透传
      switch (level) {
        case LogLevel.DEBUG:
          hilog.debug(LOG_DOMAIN, tag, format, ...args);
          break;
        case LogLevel.INFO:
          hilog.info(LOG_DOMAIN, tag, format, ...args);
          break;
        case LogLevel.WARN:
          hilog.warn(LOG_DOMAIN, tag, format, ...args);
          break;
        case LogLevel.ERROR:
          hilog.error(LOG_DOMAIN, tag, format, ...args);
          break;
        case LogLevel.FATAL:
          hilog.fatal(LOG_DOMAIN, tag, format, ...args);
          break;
      }
    } catch (e) {
      // hilog 自身异常不传染业务调用方
    }
    appendToFile(level, tag, format, args);
  }
}

/** 落盘: 追加写 filesDir/logs/app.log, 失败静默 + 冷却退避 */
function appendToFile(level: LogLevel, tag: string, format: string, args: Object[]): void {
  if (!fileEnabled) {
    return;
  }
  const now: number = Date.now();
  if (!fileReady && now < fileRetryAt) {
    return;
  }
  try {
    if (!fileReady) {
      // R33 FIX-W1: AppContext (EntryAbility 注入, FileSaver 同款); 未注入抛错, 失败走 catch 冷却重试
      const ctx = AppContext.get();
      logDir = ctx.filesDir + '/logs';
      fs.mkdirSync(logDir, true);
      fileReady = true;
    }
    const line: string = formatFileLine(now, level, tag, format, args);
    const path: string = logDir + '/app.log';
    let size: number = 0;
    try {
      size = fs.statSync(path).size;
    } catch (e) {
      size = 0;    // 首次尚无文件
    }
    if (size + line.length > FILE_CAP) {
      rotateLogs();
    }
    const fd: number = fs.openSync(path, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.APPEND).fd;
    try {
      fs.writeSync(fd, line);
    } finally {
      fs.closeSync(fd);
    }
  } catch (e) {
    fileReady = false;
    fileRetryAt = now + RETRY_MS;
  }
}

/** 轮转: 删 app.N.log, 依次后移 app.(N-1).log -> app.N.log ... app.log -> app.1.log */
function rotateLogs(): void {
  try {
    fs.unlinkSync(logDir + '/app.' + String(FILE_BACKUPS) + '.log');
  } catch (e) {
    // 最旧档不存在则忽略
  }
  for (let i = FILE_BACKUPS - 1; i >= 1; i--) {
    try {
      fs.renameSync(logDir + '/app.' + String(i) + '.log', logDir + '/app.' + String(i + 1) + '.log');
    } catch (e) {
      // 源档不存在则忽略
    }
  }
  try {
    fs.renameSync(logDir + '/app.log', logDir + '/app.1.log');
  } catch (e) {
    // 当前档不存在则忽略 (极端竞态, 下次 append 自然重建)
  }
}

/** 文件行: 本地时间戳 + 级别 + tag + 消息与参数 (参数拼接于 | 之后) */
function formatFileLine(now: number, level: LogLevel, tag: string, format: string, args: Object[]): string {
  const d = new Date(now);
  const ts: string = String(d.getFullYear()) + '-' + pad2(d.getMonth() + 1) + '-' + pad2(d.getDate())
    + ' ' + pad2(d.getHours()) + ':' + pad2(d.getMinutes()) + ':' + pad2(d.getSeconds())
    + '.' + pad3(d.getMilliseconds());
  let msg: string = format;
  if (args.length > 0) {
    const parts: string[] = [];
    for (const a of args) {
      parts.push(formatArg(a));
    }
    msg = msg + ' | ' + parts.join(' | ');
  }
  if (msg.length > FILE_MAX_LINE) {
    msg = msg.substring(0, FILE_MAX_LINE);
  }
  return ts + ' [' + LEVEL_CHAR[level] + '][' + tag + '] ' + msg + '\n';
}

function pad2(v: number): string {
  return v < 10 ? '0' + String(v) : String(v);
}

function pad3(v: number): string {
  if (v < 10) {
    return '00' + String(v);
  }
  if (v < 100) {
    return '0' + String(v);
  }
  return String(v);
}

function formatArg(a: Object): string {
  if (typeof a === 'string' || typeof a === 'number' || typeof a === 'boolean') {
    return String(a);
  }
  try {
    return JSON.stringify(a);
  } catch (e) {
    return String(a);
  }
}

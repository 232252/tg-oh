import { TDLibService, TDError, AppContext, MediaStore } from '@tgoh/core';
import { fileIo as fs } from '@kit.CoreFileKit';
// R52 P2-6: 导出分片写入 offload — @kit.ArkTS taskpool (API 12+, 兼容基线 22 覆盖;
// 同 DataStoragePanel 目录统计先例)
import { taskpool } from '@kit.ArkTS';
// R49 F55: 导出产物打包 — @kit.BasicServicesKit zlib.compressFiles (API 12+, 兼容基线 22 覆盖;
// 多文件/文件夹一次打包, 支持沙箱内文件夹路径, 见 report-R49-f55.md §4 API 实证)
import { zlib } from '@kit.BasicServicesKit';
import { Logger } from '@tgoh/utils';

const L: Logger = Logger.module('ExportService');


 /**
 * 数据导出服务 (FIX-40 MVP: JSON 导出)。
 * 语义对齐 tdesktop Settings > Advanced > "导出 Telegram 数据" (export_controller 状态机),
 * 但按 TDLib 能力裁剪: TDLib 公开 API 无 takeout 会话 (调研 §4), 故不依赖豁免,
 * 自行限速 (flood 退避) + 锚点游标防漂移。
 *
 * 流程 (PC 步骤状态机简化版): 收集会话列表 → 逐会话 getChatHistory 分页 (每页 100) →
 * JSON 分片写沙箱文件 (不整库驻内存) → 汇总完成。
 * 单会话模式 (R49 F56 / R48 A40-P2-3): start 传 chatId≠0 时跳过会话收集, 直接导出目标会话,
 * (群/频道 chat_id 为负, 判别不能按 >0; 契约 §4 执行规则 3)
 * 对齐 PC 会话菜单「导出聊天记录」; 空会话同样写盘 (message_count=0), 与全量模式跳过空会话不同。
 *
 * MVP 边界 (与本轮验收一致):
 * - 输出格式 JSON (schema: telegram-export-json-v1) + HTML (R55 FIX-17 T3-3: 自包含单文件,
 *   聊天列表+消息时间线, 无外部依赖, 浏览器直接打开); 媒体文件本体可选包含 (R35 FIX-A10:
 *   start(exportMedia=true) 时逐媒体消息下载并复制到导出目录 media/<chatId>/, JSON 消息增
 *   exported_media 相对路径字段 / HTML 渲染为相对链接 (zip 解压后引用有效);
 *   失败跳过计数, 不中断导出)。
 * - 范围 = 主聊天列表全部会话 (archive 列表不含); 过滤 (R55 FIX-17): 日期范围
 *   (fromDate/toDate, unix 秒) 与仅我的消息 (myMessagesOnly) 经 ExportOptions 传参,
 *   服务层全量支持; 面板 UI 本轮接线「格式 + 仅我的消息」, 日期范围 UI 登记待下一轮。
 * - 后台续跑 (R55 FIX-17 评估): 本服务不自行申请长时任务 — 搭车应用级 dataTransfer
 *   长时任务 (EntryAbility.onBackground → applyBgModes), 详见 start() 批注。
 * - 输出目录 = 应用沙箱 ${filesDir}/exports (鸿蒙无任意路径写权限, 调研 §7 决策项;
 *   完成态经 FileSaver.shareOut 分享到系统)。
 * - 取消: 取消后保留已导出部分文件 (文件结构闭合 + truncated 标记), 避免丢失进度。
 *
 * 失败语义: flood 错误解析等待秒数 (TDLibClient.friendlyError 已把 FLOOD_WAIT_N
 * 改写为中文提示, 此处双格式解析), 单次等待 >120s 或累计 >900s 中止;
 * 非 flood 瞬时错误重试 3 次; 持久错误中止并保留部分文件。
 *
 * 导出安全提示 (R27-FIX-L11a, 矩阵 40-12): 本服务只管导出状态机, 安全提示落在 UI 层
 * (AdvancedPanel) — ①导出前确认对话框 (范围: 会话数动态拼入 + 媒体边界 + 目录可见性),
 * ②完成 toast (成功/取消/失败分类), ③目录可见性说明 (沙箱内, 经 FileSaver.shareOut 分享)。
 */
export interface ExportProgress {
  
  phase: string;
  
  chatIndex: number;
  
  chatTotal: number;
  
  chatTitle: string;
  
  chatMessages: number;
  
  totalMessages: number;
  
  mediaDone: number;
  
  mediaTotal: number;
}

export interface ExportResult {
  
  status: string;
  
  path: string;
  
  chatCount: number;
  
  messageCount: number;
  
  durationMs: number;
  
  error: string;
  
  mediaCount: number;
  
  mediaSkipped: number;
  
  /** R49 F55: 打包产物 zip 路径 (媒体导出完成时打包 JSON + media/, 空串 = 未打包, 分享回退单 JSON) */
  zipPath: string;
}

/**
 * 导出参数 (R55 FIX-17 T3-3 扩展, start 第 4 参; 缺省 = DEFAULT_OPTIONS, 既有调用方零改动)。
 * - format: 'json' | 'html' — 输出格式 (HTML 为自包含单文件);
 * - fromDate/toDate: 日期范围, unix 秒 (与 TDLib message.date 同单位), 0 = 不限;
 *   闭区间语义 fromDate <= date <= toDate。TDLib getChatHistory 无日期过滤参数
 *   (searchChatMessages 亦无 from_date/to_date, 仅按内容类型过滤), 服务端无法裁剪,
 *   故仍翻完整历史后本地过滤 — 扫描成本与既有导出一致, 仅写盘/计数/媒体下载跳过不命中消息;
 * - myMessagesOnly: 仅导出 is_outgoing=true 的消息 (频道广播帖子 TDLib 语义恒 false, 不计入)。
 * 过滤不命中: 消息不入盘不计数; 全会话无命中 → 该会话按「空会话」语义跳过 (与既有行为一致)。
 */
export interface ExportOptions {
  format: string;
  fromDate: number;
  toDate: number;
  myMessagesOnly: boolean;
}


interface ChatOutcome {
  
  status: string;
  count: number;
  error: string;
  mediaCount: number;
  mediaSkipped: number;
}

/** R35 FIX-A10 (40-5/40-6 决策项评估落地「媒体本体下载」): 单条消息媒体导出结果 */
interface MediaExportOutcome {
  /** 是否媒体消息 (非媒体/无文件 → false, 调用方不计入跳过) */
  isMedia: boolean;
  /** 导出相对路径 (media/<chatId>/<msgId><ext>), 失败为空串 */
  rel: string;
}

/**
 * 导出分片写入 (taskpool worker 执行, R52 P2-6 修复)。
 * 纯数据参数 (fd 号 + 文本串) 可序列化; fd 为进程级文件描述符, 同进程 worker 线程可直接写;
 * 写序由调用方逐次 await 保证 (单飞串行, 无并发写同一 fd)。失败 (磁盘满等) 抛异常 →
 * taskpool 任务 reject → 调用方 catch 收尾 (部分文件保留语义不变)。
 */
@Concurrent
function writeChunkConcurrent(fd: number, text: string): void {
  // 鸿蒙 API: fileIo.writeSync(fd, text) — 同步写文件 (按 UTF-8 编码写入; 同步 IO 阻塞调用
  // 线程, 故置于 taskpool worker 执行, UI 线程不被阻塞; 失败抛异常由任务 reject 上抛)
  fs.writeSync(fd, text);
}

export class ExportService {
  /** i18n: 按资源名取文案 (AppContext 注入上下文; 缺失/未注入回退中文字面量) */
  private rs(key: string, fallback: string, ...args: Array<string | number>): string {
    try {
      // R33 FIX-W1: getContext() → AppContext (EntryAbility 注入; 异常由 catch 回退字面量)
      return AppContext.get().resourceManager.getStringByNameSync(key, ...args);
    } catch (e) {
      // 资源缺失回退中文字面量
    }
    return fallback;
  }

  private static instance: ExportService | null = null;

  static getInstance(): ExportService {
    if (ExportService.instance === null) {
      ExportService.instance = new ExportService();
    }
    return ExportService.instance;
  }

  
  private static readonly PAGE_SIZE: number = 100;
  
  private static readonly MAX_LOAD_ROUNDS: number = 50;
  
  private static readonly MAX_FLOOD_WAIT_ONE: number = 120;
  
  private static readonly MAX_FLOOD_WAIT_TOTAL: number = 900;
  
  private static readonly RETRY_TIMES: number = 3;

  // R35 FIX-A10: 媒体导出下载优先级 — MediaStore 语义为「数字大=高优先」(pump 取最大,
  // 对齐 TDLib priority 1-32; 设计 §7.1: 32 流式追片 > 16 显式下载/打开原图 > 8 可见区
  // 缩略图 > 4 预取 > 2 后台/头像)。导出档取 3: 低于 UI 显式下载 (p8/p16) 与流式 (p32),
  // 与预取 p4 同级略低, 高于头像 p2, 批量导出不抢占后台档; 且 <16 → 切会话
  // cancelPending 清除 p<16 未开始任务时被清 → 该媒体计跳过, 导出随切会话放弃,
  // 符合「不中断导航」意图 (不中断导出由单飞状态机保证, 与优先级号段无关)
  private static readonly MEDIA_PRIORITY: number = 3;

  // R55 FIX-17: 默认导出参数 (json + 全量不过滤) — 既有调用方 (InfoPanel 等) 不传 options
  // 即走该默认, 语义零漂移
  private static readonly DEFAULT_OPTIONS: ExportOptions = { format: 'json', fromDate: 0, toDate: 0, myMessagesOnly: false };

  private running: boolean = false;
  private cancelled: boolean = false;
  
  private truncated: boolean = false;
  
  private exportDir: string = '';

  private constructor() {
  }

  isRunning(): boolean {
    return this.running;
  }

  
  cancel(): void {
    this.cancelled = true;
  }

  
  /**
   * 后台续跑调研 (R55 FIX-17 T3-3, 官方规范 continuous-task.md + 工程真机观测核验):
   * 结论 — 不自行申请长时任务, 搭车应用级 dataTransfer 长时任务即可, 零新增 API 调用:
   * - 已就位: module.json5 声明 KEEP_BACKGROUND_RUNNING + backgroundModes["dataTransfer"];
   *   EntryAbility.onBackground → applyBgModes → startBackgroundRunning(ctx, ['dataTransfer',...],
   *   wantAgent), 5min 心跳 updateBackgroundRunning 防「首次进度更新超 10 分钟被系统取消」
   *   (continuous-task.md:44); 导出期间退后台 → 进程不挂起, 导出续跑;
   * - 陷阱①: 同一 UIAbility 同一时刻仅支持一个长时任务 (API≤20, continuous-task.md:87) —
   *   本服务再申请会与现有 dataTransfer 任务互斥失败, 正确姿势是搭车而非新申请;
   * - 陷阱②: 系统做业务真实性一致性校验 — 导出的 getChatHistory 网络拉取本身即真实
   *   dataTransfer 业务 (非「申请了任务却不干活」), 不触发管控;
   * - 风险: dataTransfer 时长额度/节流因机型版本而异 + 低电量模式可能提前终止 (R48-B07
   *   真机观测); 进程被挂起时导出静默暂停, 回前台自动续跑 (部分文件 + truncated 语义不变);
   * - 备选扩展: API 22+ MODE_SPECIAL_SCENARIO_PROCESSING (配置项 specialScenarioProcessing,
   *   官方场景举例即「在后台进行导出媒体文件」, 仅 Phone/Tablet/PC/2in1) — 若真机观测
   *   dataTransfer 额度不足, 可评估按 API 版本运行时切换, 登记见 docs/audit/r55/fix/status-fix-17.md。
   */
  /**
   * 启动导出 (单飞: running 期间再次调用返回 busy)。
   * onProgress 每页/每会话回调一次 (ArkUI 侧直接赋 @State 刷新)。
   * exportMedia=true 时逐媒体消息下载文件本体到导出目录 media/<chatId>/ (R35 FIX-A10)。
   * chatId≠0 (R49 F56 / R48 A40-P2-3): 单会话导出模式 — 跳过 collectChats 会话收集,
   * getChat 取目标会话后直接导出其全部消息; 空会话同样写盘 (chatCount=1, message_count=0)。
   * options (R55 FIX-17): 输出格式/日期范围/仅我的消息过滤, 缺省 json + 不过滤 (既有语义)。
   * 调用方约定 (R27-FIX-L11a): AdvancedPanel/InfoPanel 在调用前已弹导出确认框, 本方法不再重复确认。
   */
  async start(onProgress: (p: ExportProgress) => void, exportMedia: boolean = false, chatId: number = 0,
    options: ExportOptions = ExportService.DEFAULT_OPTIONS): Promise<ExportResult> {
    if (this.running) {
      return { status: 'busy', path: '', chatCount: 0, messageCount: 0, durationMs: 0, error: '', mediaCount: 0, mediaSkipped: 0, zipPath: '' };
    }
    const opts: ExportOptions = options;
    this.running = true;
    this.cancelled = false;
    this.truncated = false;
    const t0: number = Date.now();
    // 代际守卫: 导出期间切号 (AccountManager 切换活跃账号) 立即中止, 防混入他账号会话
    const gen: number = TDLibService.getInstance().getActiveIndex();
    let outPath: string = '';
    let zipPath: string = '';
    let fd: number = -1;
    let chatCount: number = 0;
    let messageCount: number = 0;
    let mediaCount: number = 0;
    let mediaSkipped: number = 0;
    let status: string = 'done';
    let errMsg: string = '';
    let headerWritten: boolean = false;
    let closed: boolean = false;
    try {
      // 输出路径生成移入 try: 若 AppContext/路径异常, 仍走 catch + finally 复位 running,
      // 防 running 永久卡死 (P3 大导出边界; 此前路径生成在 try 外, 抛错即不可恢复)
      outPath = ExportService.makeOutputPath(opts.format);
      // R33 FIX-W1: getContext() → AppContext (EntryAbility 注入; 异常由 catch 收尾)
      const ctx = AppContext.get();
      const dir = ctx.filesDir + '/exports';
      this.exportDir = dir;
      try {
        // 鸿蒙 API: fileIo.mkdirSync — 同步创建目录 (@kit.CoreFileKit; 已存在抛 EEXIST 忽略;
        // 输出目录仅限应用沙箱 filesDir, 鸿蒙无任意路径写权限)
        fs.mkdirSync(dir);
      } catch (e) {
        // 目录已存在 (EEXIST) 忽略; 其他失败由 openSync 抛出
      }
      // 鸿蒙 API: fileIo.openSync(path, OpenMode) — 同步打开文件返回 File 对象 (fd 供后续
      // writeSync/closeSync 使用; CREATE|READ_WRITE 组合=不存在则创建 + 读写, 官方语义)
      fd = fs.openSync(outPath, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE).fd;
      if (opts.format === 'html') {
        // R55 FIX-17: HTML 文档头 (自包含单文件, 内嵌样式, 无外部依赖)
        await this.writeChunk(fd, this.htmlDocHeader());
      } else {
        let header: string = '{\n  "exported_at": "' + new Date().toISOString() + '",\n' +
          '  "source": "TGOH",\n  "schema": "telegram-export-json-v1"';
        // R55 FIX-17: 过滤参数非默认时写入根级 filter 元数据 (向后兼容: 无过滤导出
        // 与旧 schema 逐字节一致, 消费方无需感知新字段)
        if (opts.fromDate > 0 || opts.toDate > 0 || opts.myMessagesOnly) {
          header += ',\n  "filter": { "from_date": ' + opts.fromDate.toString() +
            ', "to_date": ' + opts.toDate.toString() +
            ', "my_messages_only": ' + (opts.myMessagesOnly ? 'true' : 'false') + ' }';
        }
        header += ',\n  "chats": [';
        await this.writeChunk(fd, header);
      }
      headerWritten = true;
      // 1. 会话集合: 全量模式 = 收集主聊天列表全部会话 (loadChats 增量预载 + updateNewChat 订阅);
      //    单会话模式 (R49 F56) = 跳过 collectChats, getChat 直取目标会话
      onProgress({ phase: 'collecting', chatIndex: 0, chatTotal: 0, chatTitle: '', chatMessages: 0, totalMessages: 0, mediaDone: 0, mediaTotal: 0 });
      const chats: Record<string, Object>[] = chatId !== 0
        ? [await this.fetchChatForExport(chatId, gen)]
        : await this.collectChats(gen);
      const total: number = chats.length;
      // 取消竞态 (收集阶段取消且零会话): total=0 循环不执行, 直接返回会误报 'done';
      // 此处补 cancelled + truncated, 与文件头「取消保留部分文件 + truncated 标记」契约对齐 (终查 E''15)
      if (this.cancelled) {
        status = 'cancelled';
        this.truncated = true;
      }
      // 2. 逐会话分页导出
      let first: boolean = true;
      for (let ci = 0; ci < total; ci++) {
        if (this.cancelled) {
          status = 'cancelled';
          this.truncated = true;   // 取消即不完整: 未开始会话直接丢弃, 文件须带 truncated 标记 (终查 E''15)
          break;
        }
        if (TDLibService.getInstance().getActiveIndex() !== gen) {
          status = 'error';
          errMsg = this.rs('export_aborted_switch', '导出期间账号已切换, 已中止');
          this.truncated = true;
          break;
        }
        const chat: Record<string, Object> = chats[ci];
        const outcome: ChatOutcome = await this.exportChat(fd, chat, first, ci, total, onProgress, messageCount, exportMedia, mediaCount, mediaSkipped, opts, chatId !== 0);
        // R21 REG-40 P2 修复: 仅实际写盘后消费逗号前缀 — 空会话(skipped)不写盘时保持 first=true,
        // 否则首个有效会话前会出现 ",[" 非法 JSON
        if (outcome.status === 'ok') {
          first = false;
          chatCount++;
          messageCount += outcome.count;
          mediaCount += outcome.mediaCount;
          mediaSkipped += outcome.mediaSkipped;
        } else if (outcome.status === 'skipped') {
          // 空会话: 不写盘
        } else if (outcome.status === 'cancelled') {
          status = 'cancelled';
          this.truncated = true;   // 会话内取消: exportChat 仅在 wroteHeader 时置 truncated, 此处兜底根级标记 (终查 E''15)
          break;
        } else {
          status = 'error';
          errMsg = outcome.error;
          break;
        }
        if (this.cancelled) {
          status = 'cancelled';
          this.truncated = true;   // 会话间取消: 已完成会话保留, 文件仍须带 truncated 标记 (终查 E''15)
          break;
        }
      }
      // 3. 收尾: 闭合 chats 数组 + 根对象 / </div> + </body> (取消/出错时带 truncated 标记, 部分文件仍可读)
      if (opts.format === 'html') {
        await this.writeChunk(fd, '\n  </div>');
        if (this.truncated) {
          await this.writeChunk(fd, '\n  <p class="truncated">' + this.htmlTruncatedMark() + '</p>');
        }
        await this.writeChunk(fd, '\n</body>\n</html>\n');
      } else {
        await this.writeChunk(fd, '\n  ]');
        if (this.truncated) {
          await this.writeChunk(fd, ',\n  "truncated": true');
        }
        await this.writeChunk(fd, '\n}\n');
      }
      closed = true;
      // 4. 完成态打包 (R49 F55): 媒体导出成功 → 打包 JSON + media/ 为 zip;
      //    解压后 JSON 与 media/ 平级, exported_media 相对路径引用全部有效,
      //    经分享/保存到 Download 供用户取回 (R48 A40-P2-2 方案①落地)
      if (status === 'done' && exportMedia && mediaCount > 0) {
        onProgress({ phase: 'packing', chatIndex: chatCount, chatTotal: total, chatTitle: '',
          chatMessages: 0, totalMessages: messageCount, mediaDone: mediaCount, mediaTotal: mediaCount });
        zipPath = await this.packExportZip(outPath, this.exportDir + '/media');
      }
    } catch (e) {
      status = 'error';
      const ee = e as Error;
      errMsg = ee !== null && ee !== undefined && ee.message !== undefined && ee.message !== null
        ? ee.message : this.rs('export_failed', '导出失败');
      this.truncated = true;
      // 异常路径同样闭合输出, 保证部分文件是合法 JSON/可打开的 HTML (未写过 header 或已闭合则跳过)
      if (headerWritten && fd >= 0 && !closed) {
        if (opts.format === 'html') {
          await this.writeChunk(fd, '\n  </div>');
          await this.writeChunk(fd, '\n  <p class="truncated">' + this.htmlTruncatedMark() + '</p>');
          await this.writeChunk(fd, '\n</body>\n</html>\n');
        } else {
          await this.writeChunk(fd, '\n  ]');
          await this.writeChunk(fd, ',\n  "truncated": true');
          await this.writeChunk(fd, '\n}\n');
        }
      }
      L.error('ExportService 导出失败 %{public}s', errMsg);
    } finally {
      if (fd >= 0) {
        // 鸿蒙 API: fileIo.closeSync — 同步关闭文件 (@kit.CoreFileKit; 重复关闭/异常抛异常,
        // 收尾路径忽略; 此处所有 writeChunk 均已 await 完成, 无在途写入)
        try { fs.closeSync(fd); } catch (e) { /* 忽略 */ } 
      }
      this.running = false;
    }
    const durationMs: number = Date.now() - t0;
    L.info('ExportService %{public}s: %{public}d 会话 %{public}d 消息 %{public}d 媒体(跳过 %{public}d), %{public}dms, %{public}s zip=%{public}s',
      status, chatCount, messageCount, mediaCount, mediaSkipped, durationMs, outPath, zipPath);
    return { status: status, path: outPath, chatCount: chatCount, messageCount: messageCount,
      durationMs: durationMs, error: errMsg, mediaCount: mediaCount, mediaSkipped: mediaSkipped, zipPath: zipPath };
  }

  
  private static makeOutputPath(format: string): string {
    // R33 FIX-W1: getContext() → AppContext (EntryAbility 注入; 未注入抛错由调用方 catch 收尾)
    const ctx = AppContext.get();
    const d = new Date();
    const pad = (n: number): string => (n < 10 ? '0' : '') + n.toString();
    const pad3 = (n: number): string => (n < 100 ? (n < 10 ? '00' : '0') : '') + n.toString();
    // 毫秒后缀: 防同秒内两次导出 (取消后立即重导) 文件名碰撞覆盖前次部分文件
    const stamp: string = d.getFullYear().toString() + pad(d.getMonth() + 1) + pad(d.getDate()) +
      '_' + pad(d.getHours()) + pad(d.getMinutes()) + pad(d.getSeconds()) + '_' + pad3(d.getMilliseconds());
    // R55 FIX-17: 扩展名随格式 (html/json 同为 5 字符, packExportZip 的 .zip 派生逻辑两者通用)
    return ctx.filesDir + '/exports/TG_Export_' + stamp + (format === 'html' ? '.html' : '.json');
  }

  
   /**
   * 收集主聊天列表全部会话 (id → chat 对象)。
   * 范式对齐 Dialogs.readAllChats: loadChats 增量预载 → updateNewChat 订阅收集
   * (TDLib 1.8.66 的 getChats 只返回已载入列表开头, 无 offset 参数);
   * 最后 getChats 开头兜底 + getChat 补齐标题 (订阅未生效时至少覆盖前 100)。
   */
  private async collectChats(gen: number): Promise<Record<string, Object>[]> {
    const tdl = TDLibService.getInstance();
    const seen: Map<number, Record<string, Object>> = new Map();
    const cb = (update: Record<string, Object>): void => {
      if (update['@type'] === 'updateNewChat') {
        const chat = update['chat'] as Record<string, Object> | null;
        if (chat !== null && chat !== undefined) {
          const id = chat['id'];
          if (typeof id === 'number' && !seen.has(id)) {
            seen.set(id, chat);
          }
        }
      }
    };
    tdl.onUpdate(cb);
    try {
      for (let round = 0; round < ExportService.MAX_LOAD_ROUNDS; round++) {
        if (this.cancelled) break;
        if (tdl.getActiveIndex() !== gen) {
          throw new Error(this.rs('export_aborted_switch', '导出期间账号已切换, 已中止'));
        }
        const before: number = seen.size;
        try {
          await tdl.loadChats(100, false, 0);
        } catch (e) {
          break;   // 到底/瞬断: 已收集部分照常导出
        }
        if (this.cancelled) break;
        // updateNewChat 异步到达: 轮询等待落库 (最多 ~1s), 无增长结束预载
        for (let i = 0; i < 10; i++) {
          await this.wait(100);
          if (this.cancelled) break;
          if (seen.size > before) break;
        }
        if (seen.size <= before) break;
      }
      if (this.cancelled) return this.sortedChats(seen);
      // 兜底: getChats 开头 (订阅未生效时保证至少覆盖前 100)
      const res = await tdl.getChats(100);
      const head: number[] = (res['chat_ids'] as number[]) ?? [];
      const missing: number[] = [];
      for (const id of head) {
        if (!seen.has(id)) missing.push(id);
      }
      const BATCH = 5;
      for (let i = 0; i < missing.length; i += BATCH) {
        if (this.cancelled) break;
        if (tdl.getActiveIndex() !== gen) {
          throw new Error(this.rs('export_aborted_switch', '导出期间账号已切换, 已中止'));
        }
        const batch: number[] = missing.slice(i, i + BATCH);
        await Promise.all(batch.map((id: number): Promise<void> =>
          tdl.getChat(id, 15000).then((c: Record<string, Object>) => {
            seen.set(id, c);
          }).catch(() => { })));
      }
    } finally {
      tdl.removeUpdateListener(cb);
    }
    return this.sortedChats(seen);
  }

  private sortedChats(seen: Map<number, Record<string, Object>>): Record<string, Object>[] {
    const chats: Record<string, Object>[] = [];
    seen.forEach((chat: Record<string, Object>) => {
      chats.push(chat);
    });
    // 按 id 升序保证输出确定性
    chats.sort((a: Record<string, Object>, b: Record<string, Object>): number =>
      (a['id'] as number) - (b['id'] as number));
    return chats;
  }

  /**
   * 单会话导出模式 (R49 F56 / R48 A40-P2-3): getChat 取目标会话对象 (title/type 由 exportChat 消费)。
   * 代际守卫同 collectChats (导出期间切账号立即中止); 会话缺失/拉取失败抛 Error,
   * 由 start 的 catch 收尾 (部分文件保留语义同全量模式)。
   */
  private async fetchChatForExport(chatId: number, gen: number): Promise<Record<string, Object>> {
    const tdl = TDLibService.getInstance();
    if (tdl.getActiveIndex() !== gen) {
      throw new Error(this.rs('export_aborted_switch', '导出期间账号已切换, 已中止'));
    }
    const chat: Record<string, Object> = await tdl.getChat(chatId, 15000);
    if (tdl.getActiveIndex() !== gen) {
      throw new Error(this.rs('export_aborted_switch', '导出期间账号已切换, 已中止'));
    }
    if (chat === undefined || chat === null || chat['id'] !== chatId) {
      throw new Error(this.rs('export_chat_not_found', '未找到该会话, 无法导出'));
    }
    return chat;
  }

  /**
   * 导出单个会话: 写 `{id,title,type,messages:[...页],message_count:N}` (JSON) 或
   * `<section class="chat">` 消息时间线块 (HTML, R55 FIX-17) 到文件。
   * 分页游标 = 本页最旧消息 id (offset=0 窗口含锚消息本身, 按 id 去重, 对齐 History.loadOlder);
   * 新消息到达不影响游标 (只向更旧方向翻页) — 锚点快照语义 (调研 §7 无 takeout 的对策)。
   * opts (R55 FIX-17): 日期范围/仅我的消息过滤 — 过滤不命中消息不入盘不计数, 游标照常推进;
   * 全会话无命中 → 按「空会话」语义跳过 (与既有行为一致)。
   * allowEmpty (R49 F56 单会话模式): 空会话也写盘 (导出目标本身即该会话, message_count=0 语义完整);
   * 全量模式保持跳过空会话 (不写盘, 防 JSON 出现无意义空块)。
   */
  private async exportChat(fd: number, chat: Record<string, Object>, first: boolean,
    ci: number, total: number, onProgress: (p: ExportProgress) => void,
    accMessages: number, exportMedia: boolean, accMedia: number, accMediaSkipped: number,
    opts: ExportOptions, allowEmpty: boolean = false): Promise<ChatOutcome> {
    const chatId: number = chat['id'] as number;
    const title: string = (chat['title'] as string) ?? '';
    const typeObj = chat['type'] as Record<string, Object> | null;
    const typeName: string = typeObj !== null && typeObj !== undefined
      ? ((typeObj['@type'] as string) ?? '') : '';
    const isChannel: boolean = typeObj !== null && typeObj !== undefined && typeObj['@type'] === 'chatTypeSupergroup'
      && typeObj['is_channel'] === true;
    const seen: Set<number> = new Set();
    let fromId: number = 0;
    let count: number = 0;
    let mediaCount: number = 0;
    let mediaSkipped: number = 0;
    let wroteHeader: boolean = false;
    const isHtml: boolean = opts.format === 'html';
    // R55 FIX-17: 会话块头按格式分支 — JSON 会话对象 / HTML <section> 块 (标题转义防注入;
    // HTML 块自闭合无逗号分隔, JSON 才需要 first 逗号前缀)
    const prefix: string = isHtml
      ? '\n    <section class="chat">\n      <h2>' + ExportService.htmlEscape(title.length > 0 ? title : chatId.toString()) +
        '</h2>\n      <div class="messages">'
      : (first ? '' : ',') + '\n    { "id": ' + chatId.toString() + ',\n' +
        '      "title": ' + JSON.stringify(title) + ',\n' +
        '      "type": ' + JSON.stringify(typeName) + ',\n' +
        '      "is_channel": ' + (isChannel ? 'true' : 'false') + ',\n      "messages": [';
    const closeChat = async (truncated: boolean): Promise<void> => {
      if (isHtml) {
        await this.writeChunk(fd, '\n      </div>' +
          (truncated ? '\n      <p class="chat-truncated">' + this.htmlChatTruncatedMark() + '</p>' : '') +
          '\n    </section>');
      } else {
        await this.writeChunk(fd, '\n      ],\n      "message_count": ' + count.toString() +
          (truncated ? ',\n      "truncated": true' : '') + ' }');
      }
    };
    for (;;) {
      if (this.cancelled) {
        if (wroteHeader) {
          await closeChat(true);
          this.truncated = true;
        }
        return { status: 'cancelled', count: count, error: '', mediaCount: mediaCount, mediaSkipped: mediaSkipped };
      }
      let page: Record<string, Object>;
      try {
        page = await this.fetchHistoryPage(chatId, fromId);
      } catch (e) {
        const ee = e as Error;
        const errMsg: string = ee !== null && ee !== undefined && ee.message !== undefined && ee.message !== null
          ? ee.message : this.rs('export_chats_fetch_failed', '会话拉取失败');
        if (this.cancelled) {
          // 取消优先于错误: flood 等待/重试间隙被取消 → 按取消收尾 (状态 cancelled, 不误报拉取失败)
          if (wroteHeader) {
            await closeChat(true);
            this.truncated = true;
          }
          return { status: 'cancelled', count: count, error: '', mediaCount: mediaCount, mediaSkipped: mediaSkipped };
        }
        if (wroteHeader) {
          await closeChat(true);
          this.truncated = true;
        }
        return { status: 'error', count: count, error: this.rs('export_chat_failed_tpl', '会话 "') + title + this.rs('export_chat_failed_suffix', '" 拉取失败: ') + errMsg, mediaCount: mediaCount, mediaSkipped: mediaSkipped };
      }
      if (this.cancelled) {
        if (wroteHeader) {
          await closeChat(true);
          this.truncated = true;
        }
        return { status: 'cancelled', count: count, error: '', mediaCount: mediaCount, mediaSkipped: mediaSkipped };
      }
      const raw: Record<string, Object>[] = (page['messages'] as Record<string, Object>[]) ?? [];
      if (raw.length === 0) {
        break;   // 到底
      }
      // 窗口含锚消息本身 (offset=0): 按 id 去重, 防游标重复页死循环
      const fresh: Record<string, Object>[] = [];
      for (const m of raw) {
        const mid = m['id'];
        if (typeof mid === 'number' && !seen.has(mid)) {
          seen.add(mid);
          fresh.push(m);
        }
      }
      if (fresh.length === 0) {
        break;   // 全为锚消息重复 → 无更旧消息
      }
      // R55 FIX-17: 日期范围/仅我的消息过滤 — getChatHistory 无服务端日期过滤参数
      // (searchChatMessages 亦无 from_date/to_date), 只能本地裁剪; 游标仍按 fresh 推进,
      // 过滤不命中页不写盘但继续向更旧翻页 (全量扫描成本与既有导出一致)
      const included: Record<string, Object>[] = [];
      for (const m of fresh) {
        if (ExportService.matchesFilter(m, opts)) included.push(m);
      }
      if (included.length === 0) {
        fromId = fresh[fresh.length - 1]['id'] as number;
        if (raw.length < ExportService.PAGE_SIZE) {
          break;   // 末页
        }
        continue;
      }
      if (!wroteHeader) {
        await this.writeChunk(fd, prefix);
        wroteHeader = true;
      } else if (!isHtml) {
        await this.writeChunk(fd, ',');
      }
      // 整页序列化写入 (单页内存驻留, 不整会话缓冲); exportMedia 时逐条下载媒体本体 (R35 FIX-A10;
      // R55 FIX-17: 媒体下载仅对过滤后命中的消息执行 — 范围外消息不占下载/磁盘配额)
      const arr: Record<string, Object>[] = [];
      const htmlRows: string[] = [];
      for (const m of included) {
        const nm: Record<string, Object> = ExportService.normalizeMessage(m);
        let rel: string = '';
        if (exportMedia) {
          const mo: MediaExportOutcome = await this.exportMessageMedia(chatId, m);
          if (mo.isMedia) {
            if (mo.rel.length > 0) {
              nm['exported_media'] = mo.rel;
              mediaCount++;
            } else {
              mediaSkipped++;
            }
            rel = mo.rel;
          }
        }
        arr.push(nm);
        if (isHtml) htmlRows.push(this.htmlMessageRow(nm, rel));
      }
      if (isHtml) {
        await this.writeChunk(fd, '\n        ' + htmlRows.join('\n        '));
      } else {
        await this.writeChunk(fd, '\n        ' + JSON.stringify(arr).slice(1, -1));
      }
      count += included.length;
      fromId = fresh[fresh.length - 1]['id'] as number;
      onProgress({
        phase: 'chat',
        chatIndex: ci + 1,
        chatTotal: total,
        chatTitle: title,
        chatMessages: count,
        totalMessages: accMessages + count,
        mediaDone: accMedia + mediaCount,
        mediaTotal: accMediaSkipped + mediaSkipped + accMedia + mediaCount,
      });
      if (raw.length < ExportService.PAGE_SIZE) {
        break;   // 末页
      }
    }
    if (count === 0) {
      if (allowEmpty) {
        // R49 F56 单会话模式: 空会话也写盘 (导出目标本身即该会话, 与全量模式跳过空会话语义不同)
        await this.writeChunk(fd, prefix);
        await closeChat(false);
        return { status: 'ok', count: 0, error: '', mediaCount: 0, mediaSkipped: 0 };
      }
      // 空会话: 未写盘, 跳过
      return { status: 'skipped', count: 0, error: '', mediaCount: 0, mediaSkipped: 0 };
    }
    await closeChat(false);
    return { status: 'ok', count: count, error: '', mediaCount: mediaCount, mediaSkipped: mediaSkipped };
  }

  /**
   * 导出单条消息的媒体文件本体 (R35 FIX-A10, 40 域长尾「媒体本体下载」落地):
   * - 主文件提取按 td_api.tl 实证: messagePhoto.photo.sizes[last].photo (photoSize.photo tl:340) /
   *   messageVideo.video.video (tl:5114, video.video:file tl:606) /
   *   messageDocument.document.document (tl:5083/:575) / messageAudio.audio.audio (tl:5080/:564) /
   *   messageVoiceNote.voice_note.voice (tl:5120/:624) / messageVideoNote.video_note.video (tl:5117/:616) /
   *   messageAnimation.animation.animation (tl:5077/:552) / messageSticker.sticker.sticker (tl:5102/:593);
   * - 下载走 MediaStore 全局队列 (priority=3 导出后台档: 低于 UI 显式下载 p8/p16 与流式
   *   p32, 高于头像 p2, 数字大=高优先; 已缓存文件直出本地路径, 失败 reject);
   * - 复制到导出目录 media/<chatId>/<msgId><ext> (ext 取源路径后缀), 返回相对路径供 JSON
   *   exported_media 字段引用 (schema telegram-export-json-v1 增字段, 向后兼容);
   * - 失败/取消返回空串 (调用方计 skipped, 不中断整场导出; 取消后已复制文件保留, 同 JSON 部分文件语义)。
   */
  private async exportMessageMedia(chatId: number, m: Record<string, Object>): Promise<MediaExportOutcome> {
    const content = m['content'] as Record<string, Object> | null;
    if (content === null || content === undefined) return { isMedia: false, rel: '' };
    const ctype = content['@type'] as string;
    let file: Record<string, Object> | undefined = undefined;
    if (ctype === 'messagePhoto') {
      const photo = content['photo'] as Record<string, Object> | undefined;
      const sizes = photo !== undefined ? (photo['sizes'] as Record<string, Object>[] | undefined) : undefined;
      if (sizes !== undefined && sizes.length > 0) {
        file = sizes[sizes.length - 1]['photo'] as Record<string, Object> | undefined;
      }
    } else if (ctype === 'messageVideo') {
      const v = content['video'] as Record<string, Object> | undefined;
      file = v !== undefined ? (v['video'] as Record<string, Object>) : undefined;
    } else if (ctype === 'messageDocument') {
      const d = content['document'] as Record<string, Object> | undefined;
      file = d !== undefined ? (d['document'] as Record<string, Object>) : undefined;
    } else if (ctype === 'messageAudio') {
      const a = content['audio'] as Record<string, Object> | undefined;
      file = a !== undefined ? (a['audio'] as Record<string, Object>) : undefined;
    } else if (ctype === 'messageVoiceNote') {
      const vn = content['voice_note'] as Record<string, Object> | undefined;
      file = vn !== undefined ? (vn['voice'] as Record<string, Object>) : undefined;
    } else if (ctype === 'messageVideoNote') {
      const vn2 = content['video_note'] as Record<string, Object> | undefined;
      file = vn2 !== undefined ? (vn2['video'] as Record<string, Object>) : undefined;
    } else if (ctype === 'messageAnimation') {
      const an = content['animation'] as Record<string, Object> | undefined;
      file = an !== undefined ? (an['animation'] as Record<string, Object>) : undefined;
    } else if (ctype === 'messageSticker') {
      const st = content['sticker'] as Record<string, Object> | undefined;
      file = st !== undefined ? (st['sticker'] as Record<string, Object>) : undefined;
    } else {
      return { isMedia: false, rel: '' };
    }
    if (file === undefined || file === null) return { isMedia: true, rel: '' };
    const fid = file['id'];
    if (typeof fid !== 'number' || fid <= 0) return { isMedia: true, rel: '' };
    const mid = m['id'];
    if (typeof mid !== 'number') return { isMedia: true, rel: '' };
    try {
      const src: string = await MediaStore.getInstance().download(fid, ExportService.MEDIA_PRIORITY);
      if (this.cancelled || src.length === 0) return { isMedia: true, rel: '' };
      // 目标文件名: <messageId><ext> (ext 取自源本地路径, 保留类型可识别性)
      const dot = src.lastIndexOf('.');
      const ext: string = dot > 0 ? src.substring(dot) : '';
      const relDir: string = 'media/' + chatId.toString();
      const dir: string = this.exportDir + '/' + relDir;
      try {
        fs.mkdirSync(dir);
      } catch (e) {
        // 目录已存在 (EEXIST) 忽略; 其他失败由 copyFile 抛出
      }
      const dest: string = dir + '/' + mid.toString() + ext;
      // 鸿蒙 API: fileIo.copyFile(src, dest) — 异步复制文件 (源/目标均须为沙箱内路径; 目标已存在
      // 报错, 由 catch 计 skipped 不中断导出; 官方语义)
      await fs.copyFile(src, dest);
      return { isMedia: true, rel: relDir + '/' + mid.toString() + ext };
    } catch (e) {
      L.warn('ExportService 媒体导出跳过 (chat=%{public}d msg=%{public}d)', chatId, mid);
      return { isMedia: true, rel: '' };
    }
  }

  /**
   * 完成态打包 (R49 F55, R48 A40-P2-2 方案①): 导出主文件 + media/ 目录打成一个 zip。
   * 主文件 JSON 或 HTML (R55 FIX-17) 均可 — 扩展名同为 5 字符, .zip 派生逻辑两者通用;
   * 打包失败回退分享单文件 (既有行为)。
   * - API 实证 (@kit.BasicServicesKit zlib, SDK API 26 / 兼容基线 22 均覆盖):
   *   zlib.compressFiles(inFiles, outFile, options) @since 12 — 多文件/文件夹一次打包;
   *   inFile 支持沙箱内文件夹路径 (中文文档: 文件夹或文件路径), 文件夹以文件夹名为 zip 内根条目,
   *   即 media/<chatId>/... 前缀保留 → 解压后与 JSON 平级, exported_media 相对路径引用全部有效。
   * - zip 与 JSON 同目录 (exports/), 文件名同名 .zip; compressFiles 仅打包传入的 [JSON, media/],
   *   不会把 zip 自身或历史导出 JSON 卷入。
   * - 失败/目录缺失: 记 Logger 并清理残留 zip, 返回空串 — 调用方降级分享单 JSON (既有行为)。
   */
  private async packExportZip(jsonPath: string, mediaDir: string): Promise<string> {
    try {
      // media 目录缺失/为空: 跳过打包 (空目录压缩产物解压会报错, 且 JSON 无引用可失效)
      let hasMedia: boolean = false;
      try {
        // 鸿蒙 API: fileIo.statSync — 同步取文件状态 (@kit.CoreFileKit; Stat.isDirectory() 判目录,
        // 路径不存在/无权限抛异常须 catch — 此处目录缺失即「无媒体产物」; 单次调用, 开销可忽略)
        hasMedia = fs.statSync(mediaDir).isDirectory();
      } catch (e) {
        // 目录不存在: 无媒体产物
      }
      if (!hasMedia) return '';
      // 鸿蒙 API: fileIo.listFileSync — 同步列目录 (返回目录内文件/子目录名数组; 失败抛异常须 catch;
      // 此处仅判空, 不遍历内容)
      const top = fs.listFileSync(mediaDir);
      if (top === null || top === undefined || top.length === 0) return '';
      const zipPath: string = jsonPath.substring(0, jsonPath.length - 5) + '.zip';
      await zlib.compressFiles([jsonPath, mediaDir], zipPath, {
        level: zlib.CompressLevel.COMPRESS_LEVEL_DEFAULT_COMPRESSION,
      });
      L.info('ExportService 导出产物已打包 zip=%{public}s', zipPath);
      return zipPath;
    } catch (e) {
      L.error('ExportService 导出产物打包失败 %{public}s: %{public}s', jsonPath, JSON.stringify(e));
      // 失败残留清理 (仅清理本次 zip 产物, 不影响 JSON/媒体)
      try {
        // 鸿蒙 API: fileIo.unlinkSync — 同步删除文件 (路径不存在/删除失败抛异常, 收尾路径忽略;
        // 仅清理打包失败残留 zip, 不触碰 JSON/媒体产物)
        const zipPath: string = jsonPath.substring(0, jsonPath.length - 5) + '.zip';
        fs.unlinkSync(zipPath);
      } catch (e2) {
        // 无残留或删除失败: 忽略
      }
      return '';
    }
  }

  
   /**
   * 拉取一页历史, 内置容错:
   * - flood (FLOOD_WAIT_N / 中文改写 / retry after): 等待后重试, 超预算中止;
   * - 非 flood 瞬时错误: 重试 RETRY_TIMES 次 (间隔 2s);
   * - 超时 (TDError code=-1): 归入瞬时错误重试 (弱网导出常见, 30s 超时放大)。
   *
   * 与契约 §4 的关系 (L3 评估: 维持直发): 本方法为导出链 (settings → 数据导出) 的
   * 原始全量分页遍历 — 逐会话拉至历史尽头、保留 TDLib 原始消息对象 (content 保真,
   * 供 JSON/HTML 序列化与 exportMessageMedia 媒体提取), 且自带 flood 退避/瞬时重试/
   * 取消状态机。契约 §4 「History 为历史真源, UI 禁直发 getChatHistory」针对的是
   * 历史窗口 UI 读取方 (HistoryPanel); 本服务非历史窗口读取方, History 域方法
   * (loadOlder / loadAroundByDate) 面向 UI 窗口: 绑定当前已开会话 + 话题态 + 代数,
   * 映射 TGMessage, 触发 markRead / notify / autoDownloadMedia 副作用, 窗口上限
   * 3000/2000, 错误吞掉返 false — 语义与导出「无界原始遍历 + 错误上抛」不匹配。
   * 改调需 History 新增导出专用域方法 (原始遍历 + flood 状态机), 成本高且无语义
   * 增益 — 按契约 §7 该舍就舍: 导出链为既有独立功能, 非 v3 回归, 维持直发
   * (D4' 判定同, 契约 §4 不适用于本调用点)。
   */
  private async fetchHistoryPage(chatId: number, fromMessageId: number): Promise<Record<string, Object>> {
    const tdl = TDLibService.getInstance();
    let transient = 0;
    let floodTotal = 0;
    for (;;) {
      try {
        // L3: 契约 §4 维持直发 (评估见本方法文档注释) — 导出链原始全量遍历, 非历史窗口
        // UI 读取方; from_message_id 游标 + offset=0 窗口含锚消息本身 (调用方按 id 去重)
        return await tdl.getChatHistory(chatId, ExportService.PAGE_SIZE, fromMessageId, 0, 30000);
      } catch (e) {
        const err = e as TDError;
        const wait: number = ExportService.floodWaitOf(err);
        if (wait > 0) {
          floodTotal += wait;
          if (wait > ExportService.MAX_FLOOD_WAIT_ONE || floodTotal > ExportService.MAX_FLOOD_WAIT_TOTAL) {
            throw new Error(this.rs('export_flood_tpl', '导出触发限流 (需等待 ') + wait.toString() + this.rs('export_flood_suffix', ' 秒), 已中止'));
          }
          L.warn('ExportService flood 退避 %{public}d 秒 (chat=%{public}d)', wait, chatId);
          await this.wait(wait * 1000);
          if (this.cancelled) {
            throw new Error(this.rs('export_cancelled', '已取消'));
          }
          continue;
        }
        transient++;
        if (transient >= ExportService.RETRY_TIMES) {
          // 重试耗尽: 转 Error 上抛 (ArkTS 规范: throw 仅限 Error; 保留原始 message 供 UI 展示)
          const msg: string = err !== null && err !== undefined && err.message !== undefined && err.message !== null
            ? err.message : this.rs('export_unknown_error', '未知错误');
          throw new Error(msg);
        }
        L.warn('ExportService 瞬时错误重试 %{public}d/%{public}d (chat=%{public}d): %{public}s',
          transient, ExportService.RETRY_TIMES, chatId, err !== null && err !== undefined ? err.message : '');
        await this.wait(2000);
        if (this.cancelled) {
          throw new Error(this.rs('export_cancelled', '已取消'));
        }
      }
    }
  }

  
   /**
   * 从 TDError 解析 flood 等待秒数 (0 = 非 flood)。
   * TDLibClient.friendlyError 已把原始 "FLOOD_WAIT_N" 改写为中文, 故双格式解析;
   * "请 X 分钟后再试" 与 "请 X 秒后再试" 为改写产物, "retry after" 兜底原始英文格式。
   */
  private static floodWaitOf(err: TDError): number {
    const msg: string = err !== null && err !== undefined && err.message !== undefined && err.message !== null
      ? err.message : '';
    const m1 = /FLOOD_WAIT_(\d+)/.exec(msg);
    if (m1 !== null) return parseInt(m1[1]);
    const m2 = /请\s*(\d+)\s*分钟后再试/.exec(msg);
    if (m2 !== null) return parseInt(m2[1]) * 60;
    const m3 = /请\s*(\d+)\s*秒后再试/.exec(msg);
    if (m3 !== null) return parseInt(m3[1]);
    const m4 = /retry after\s+(\d+)/i.exec(msg);
    if (m4 !== null) return parseInt(m4[1]);
    if (err !== null && err !== undefined && err.code === 429) return 30;   // 未知格式 429 兜底
    return 0;
  }

  
   /**
   * R55 FIX-17: 消息过滤 (日期范围 + 仅我的消息)。
   * 命中条件: myMessagesOnly 时 is_outgoing===true; fromDate>0 时 date>=fromDate;
   * toDate>0 时 date<=toDate (unix 秒闭区间, 0 = 不限)。date 缺失按 0 处理。
   */
  private static matchesFilter(m: Record<string, Object>, opts: ExportOptions): boolean {
    if (opts.myMessagesOnly && m['is_outgoing'] !== true) return false;
    if (opts.fromDate > 0 || opts.toDate > 0) {
      const date = m['date'];
      const d: number = typeof date === 'number' ? date : 0;
      if (opts.fromDate > 0 && d < opts.fromDate) return false;
      if (opts.toDate > 0 && d > opts.toDate) return false;
    }
    return true;
  }

  /**
   * R55 FIX-17: HTML 特殊字符转义 (split/join 链式替换, 与工程其余文案处理同款, 不引正则)。
   * 标题/正文来自用户消息, 必须转义 — 防 HTML 注入与结构破坏。
   */
  private static htmlEscape(s: string): string {
    let r: string = s;
    r = r.split('&').join('&amp;');
    r = r.split('<').join('&lt;');
    r = r.split('>').join('&gt;');
    r = r.split('"').join('&quot;');
    r = r.split("'").join('&#39;');
    return r;
  }

  /**
   * R55 FIX-17: HTML 文档头 (自包含单文件, 内嵌 <style>; 无外部 CSS/JS/字体依赖 —
   * 离线可读, 不加载任何外部资源, 无隐私外泄面)。
   */
  private htmlDocHeader(): string {
    const title: string = this.rs('export_html_title', 'Telegram 数据导出');
    const meta: string = this.rs('export_html_meta', '导出时间: ');
    return '<!DOCTYPE html>\n<html lang="zh-CN">\n<head>\n<meta charset="utf-8">\n' +
      '<title>' + ExportService.htmlEscape(title) + '</title>\n' +
      '<style>\n' +
      'body{font-family:-apple-system,BlinkMacSystemFont,"Segoe UI",Roboto,"Microsoft YaHei",sans-serif;max-width:960px;margin:0 auto;padding:24px;color:#1f2328;background:#fff}\n' +
      'h1{font-size:22px;margin:0 0 6px}\n' +
      '.meta{font-size:12px;color:#656d76;margin-bottom:18px}\n' +
      '.chat{border:1px solid #d0d7de;border-radius:8px;margin-bottom:18px;padding:12px 16px}\n' +
      '.chat h2{font-size:16px;margin:0 0 8px}\n' +
      '.msg{padding:6px 0;border-bottom:1px dashed #eaeef2;font-size:13px;line-height:1.5}\n' +
      '.msg:last-child{border-bottom:none}\n' +
      '.msg.out{background:#f2f8ff}\n' +
      '.msg time{color:#656d76;font-size:11px;margin-right:8px}\n' +
      '.msg .sender{color:#0969da;font-size:12px;margin-right:8px}\n' +
      '.msg .body{color:#1f2328;margin-top:2px}\n' +
      '.msg a{color:#0969da}\n' +
      '.truncated{color:#cf222e;font-size:12px}\n' +
      '.chat-truncated{color:#cf222e;font-size:12px;margin:4px 0 0}\n' +
      '</style>\n</head>\n<body>\n' +
      '<h1>' + ExportService.htmlEscape(title) + '</h1>\n' +
      '<p class="meta">' + ExportService.htmlEscape(meta) + ExportService.htmlEscape(new Date().toISOString()) + '</p>\n' +
      '<div class="chats">\n';
  }

  /**
   * R55 FIX-17: HTML 消息行 (时间 + 发送者 + 正文 + 媒体链接)。
   * 正文: messageText 顶层 text (换行转 <br>); 其他类型用 TDLib 判别名去 message 前缀
   * (messagePhoto → Photo) — 数据产物标签与 JSON type 字段同源, 不资源化;
   * 发送者: out=true 显示「我」(资源化 key export_html_me), 否则 user#<id>/chat#<id>;
   * mediaRel: exported_media 相对路径渲染为 <a> (zip 解压后与 media/ 平级, 相对引用有效)。
   */
  private htmlMessageRow(nm: Record<string, Object>, mediaRel: string): string {
    const out: boolean = nm['out'] === true;
    const dateIso: string = (nm['date_iso'] as string) ?? '';
    const timeTxt: string = dateIso.length > 0 ? dateIso.replace('T', ' ').replace('Z', '') : '';
    const type: string = (nm['type'] as string) ?? '';
    let body: string = '';
    const text = nm['text'];
    if (typeof text === 'string' && text.length > 0) {
      body = ExportService.htmlEscape(text).split('\n').join('<br>');
    } else if (type.length > 0) {
      body = ExportService.htmlEscape(type.startsWith('message') ? type.substring(7) : type);
    }
    let sender: string = out ? this.rs('export_html_me', '我') : '';
    if (!out) {
      const s = nm['sender'];
      if (typeof s !== 'string' && s !== null && s !== undefined) {
        const so = s as Record<string, Object>;
        const uid = so['user_id'];
        if (typeof uid === 'number') {
          sender = 'user#' + uid.toString();
        } else {
          const cid = so['chat_id'];
          if (typeof cid === 'number') sender = 'chat#' + cid.toString();
        }
      }
    }
    let mediaHtml: string = '';
    if (mediaRel.length > 0) {
      mediaHtml = ' <a href="' + ExportService.htmlEscape(mediaRel) + '">' + ExportService.htmlEscape(mediaRel) + '</a>';
    }
    return '<div class="' + (out ? 'msg out' : 'msg') + '">' +
      '<time>' + ExportService.htmlEscape(timeTxt) + '</time>' +
      (sender.length > 0 ? ' <span class="sender">' + ExportService.htmlEscape(sender) + '</span>' : '') +
      '<div class="body">' + body + '</div>' + mediaHtml + '</div>';
  }

  /** R55 FIX-17: HTML 根级截断标记 (取消/出错时注入, 与 JSON truncated 字段语义对齐) */
  private htmlTruncatedMark(): string {
    return this.rs('export_html_truncated', '导出不完整（已取消或出错），仅包含部分数据。');
  }

  /** R55 FIX-17: HTML 会话级截断标记 */
  private htmlChatTruncatedMark(): string {
    return this.rs('export_html_chat_truncated', '本会话导出不完整');
  }

  /**
   * 消息归一化: 输出可机读的扁平结构 (id/date/out/sender/type/text + content 原始保真)。
   * content 保留 TDLib 原始对象 (含 @type 判别字段与全部媒体元数据),
   * messageText 额外提供顶层 text 便于检索。bytes 字段在 JSON API 中为 base64 串, 可安全序列化。
   */
  private static normalizeMessage(m: Record<string, Object>): Record<string, Object> {
    const out: Record<string, Object> = {};
    const mid = m['id'];
    out['id'] = typeof mid === 'number' ? mid : 0;
    const date = m['date'];
    const d: number = typeof date === 'number' ? date : 0;
    out['date'] = d;
    out['date_iso'] = new Date(d * 1000).toISOString();
    const editDate = m['edit_date'];
    out['edit_date'] = typeof editDate === 'number' ? editDate : 0;
    out['out'] = m['is_outgoing'] === true;
    out['pinned'] = m['is_pinned'] === true;
    out['channel_post'] = m['is_channel_post'] === true;
    // 发送者扁平化: messageSenderUser{user_id} / messageSenderChat{chat_id}
    const sender = m['sender_id'] as Record<string, Object> | null;
    if (sender !== null && sender !== undefined) {
      const s: Record<string, Object> = {};
      s['type'] = sender['@type'];
      const uid = sender['user_id'];
      if (typeof uid === 'number') s['user_id'] = uid;
      const cid = sender['chat_id'];
      if (typeof cid === 'number') s['chat_id'] = cid;
      out['sender'] = s;
    } else {
      out['sender'] = '';  // ArkTS: Object 不接受 null, 空串哨兵 (R32 收口)
    }
    // 回复目标 (reply_to.message_id)
    const replyTo = m['reply_to'] as Record<string, Object> | null;
    if (replyTo !== null && replyTo !== undefined) {
      const rid = replyTo['message_id'];
      if (typeof rid === 'number' && rid !== 0) out['reply_to_message_id'] = rid;
    }
    // 转发来源 (原始 messageForwardInfo 保真)
    const fwd = m['forward_info'];
    if (fwd !== null && fwd !== undefined) out['forward'] = fwd;
    // 相册组
    const album = m['media_album_id'];
    if (typeof album === 'number' && album !== 0) out['media_album_id'] = album;
    // 内容: type = content 判别名; messageText 补顶层 text
    const content = m['content'] as Record<string, Object> | null;
    if (content !== null && content !== undefined) {
      const ctype = content['@type'] as string;
      out['type'] = ctype;
      if (ctype === 'messageText') {
        const txt = content['text'] as Record<string, Object> | null;
        if (txt !== null && txt !== undefined && txt['text'] !== undefined && txt['text'] !== null) {
          out['text'] = txt['text'];
        }
      }
      out['content'] = content;
    } else {
      out['type'] = '';
      out['content'] = '';  // ArkTS: Object 不接受 null (R32 收口)
    }
    return out;
  }

  /**
   * 导出分片写入 (R52 P2-6 修复): 同步写经 taskpool offload, 不再阻塞 UI 线程。
   * start() 由 AdvancedPanel/InfoPanel 按钮事件发起, 原实现 writeSync 直接跑在调用线程 (UI),
   * 大会话导出 (整页 JSON + 磁盘写) 有卡顿/ANR 风险; 现每次写入异步派发到 taskpool worker。
   */
  private async writeChunk(fd: number, text: string): Promise<void> {
    // 鸿蒙 API: taskpool (@kit.ArkTS) — Task 包装 @Concurrent 函数 + execute 异步执行:
    // 参数须可序列化 (此处 fd 号 + 文本串); execute 返回 Promise, 失败 reject;
    // 逐次 await 保证写序 (单飞串行, 无并发写同一 fd); 同步 IO 移出 UI 线程
    // (DataStoragePanel 目录统计同款 offload 先例; API 12+, 兼容基线 22 覆盖)
    const task = new taskpool.Task(writeChunkConcurrent, fd, text);
    await taskpool.execute(task);
  }

  private wait(ms: number): Promise<void> {
    return new Promise<void>((resolve) => {
      setTimeout(() => { resolve(); }, ms);
    });
  }
}
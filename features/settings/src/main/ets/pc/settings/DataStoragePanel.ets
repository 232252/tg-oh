import { AppConfig } from '@tgoh/core';
import { Session, TDLibService, Dialogs } from '@tgoh/core';
import { promptAction } from '@kit.ArkUI';
import { taskpool } from '@kit.ArkTS';
import { fileIo as fs } from '@kit.CoreFileKit';
import { common } from '@kit.AbilityKit';
import { formatSize } from '../../util/FormatUtil';
import { PCPageShell } from '@tgoh/uicomponents';
import { PCSwitchRow } from '@tgoh/uicomponents';
import { PCRow } from '@tgoh/uicomponents';


 /**
 * PC 风数据和存储设置页 (tdesktop settings_local_storage 语义)
 * 自动下载策略: 按会话类型(私聊/群/频道) + 媒体类型(照片/视频/文件) + 仅 WiFi
 * 自动下载大小上限 (R50 A3): 照片/视频/文件三行档位 (不限/1MB/5MB/10MB/50MB) →
 * AppConfig.autoDownload*MaxMB (History.autoDownloadMedia 大小闸门 + 云端同步阈值字段消费)
 * 自动删除: 3 天/1 周/1 个月/永久 (TDLib getDefaultAutoDeleteTime/setDefaultAutoDeleteTime, 秒↔天)
 * 存储管理 (R18 44-1/2/3): 缓存分类勾选清理 (optimizeStorage file_types) + 保持媒体时长
 * (keepMediaDays 消费为 ttl) + 释放量反馈 (return_deleted_file_statistics=true → 已删除统计 size)
 * 按会话清理 (R41 A8): by_chat 明细勾选 ≤10 会话 → optimizeStorage chat_ids 定向清理
 * (chat_ids 透传 R40 FIX-16 落地; 默认空数组保持全局语义)
 * 存储明细 (R21 44b 44-4): statisticsFast 三行展示 — 缓存 files_size / 数据库 database_size / 日志 log_size
 * 清除本地数据库 (R21 44b 44-8): 删库重开语义入口 (close → 删库 → 重建登录客户端, 需重新登录)
 * 档位收敛 (R21 44b 44-9): 自动删除档位收敛为模块级共享常量 AUTO_DELETE_DAYS/LABELS/SECONDS
 *
 * 骨架收敛: 头栏 → PCPageShell, 开关行 → PCSwitchRow, 保持媒体时长 → PCRow (值+箭头+ActionMenu)
 */


 /**
 *  档位单位天 (0=永久), 与菜单文本一一对应 (AUTO_DELETE_LABELS[i] ↔ AUTO_DELETE_DAYS[i]);
 *  keepMediaDays 与自动删除共用档位 (tdesktop settings_local_storage 保持媒体档位同构)。
 *  收敛范围: DataStoragePanel 内部 (自动删除/保持媒体两行菜单与标签) +
 *  PrivacyPanel 自动删除行 (E-06 对齐; 采用点见 report-R21-fix44b §44-9 附注, 本轮文件所有权仅本文件)。 */
export const AUTO_DELETE_DAYS: number[] = [3, 7, 30, 0];
export const AUTO_DELETE_LABELS: string[] = ['3 天', '1 周', '1 个月', '永久'];
/** 档位对应资源 key (与 AUTO_DELETE_LABELS 一一对应, 菜单/标签渲染经 rs 包接)。
 *  storage_autodel_* 经 rsFn(AUTO_DELETE_KEYS[i]) 变量取词 (本文件 :487/:512
 *  autoDeleteMenuButtons 调用) — check_dead_keys 判存疑属预期 (变量取词不可静态枚举), 不得删除。 */
export const AUTO_DELETE_KEYS: string[] = ['storage_autodel_3d', 'storage_autodel_1w', 'storage_autodel_1m', 'storage_autodel_never'];

/** 自动下载大小上限档位 (MB; 0=不限制; R50 A3 补 UI, R48 A44 N1 建议处置:
 *  不限/1MB/5MB/10MB/50MB)。消费方 = History.autoDownloadMedia 大小闸门 +
 *  TDLibService.syncAutoDownloadSettingsToCloud 阈值字段 (photo/video/file 三媒体类型共用同一档位表)。
 *  档位对应资源 key (与 MAX_MB_LABELS 一一对应, 菜单/标签经 rsFn(MAX_MB_KEYS[i]) 变量取词 —
 *  check_dead_keys 判存疑属预期 (变量取词不可静态枚举), 与 AUTO_DELETE_KEYS 同款, 不得删除。 */
export const MAX_MB_OPTIONS: number[] = [0, 1, 5, 10, 50];
export const MAX_MB_LABELS: string[] = ['不限制', '1MB', '5MB', '10MB', '50MB'];
export const MAX_MB_KEYS: string[] = ['storage_maxmb_unlimited', 'storage_maxmb_1', 'storage_maxmb_5', 'storage_maxmb_10', 'storage_maxmb_50'];

/** 按会话清理 (R41 A8): 单次勾选会话数上限 (任务书约定 ≤10) */
const CHAT_PICK_MAX: number = 10;
/** 会话级缓存明细展示上限 (by_chat 全量截断, 内联列表防过长) */
const CHAT_STATS_MAX: number = 20;

/** 分类统计短 TTL 缓存 (R52 38-entry-pc-settings:114): getStorageStatisticsDetail 为
 *  chat_limit=100 全量统计请求, 每次进页都跑较重 → 成功加载后 TTL 内复用聚合结果。
 *  模块级变量 (非组件实例字段): 页面重建 (再次进页) 后缓存仍生效; 仅缓存聚合数据,
 *  勾选状态不入缓存 (每次加载重建 checked=true, 与全量加载行为一致)。 */
const CATEGORY_DETAIL_TTL_MS: number = 30_000;
let detailLoadedAtMs: number = 0;
let detailSums: Map<string, number> = new Map();
let detailChatStats: ChatStat[] = [];


 /** 档位 ActionMenu 按钮 (六元组定式, 与 promptAction.ActionMenuOptions.buttons 结构对齐,
 *  同 DialogActions.ets:194 定式; 自动删除/保持媒体两处菜单共用, 免双处维护文本) */
export function autoDeleteMenuButtons(rsFn: (key: string, fallback: string) => string = (k: string, f: string): string => f): [promptAction.Button, promptAction.Button?, promptAction.Button?, promptAction.Button?, promptAction.Button?, promptAction.Button?] {
  return [
    { text: rsFn(AUTO_DELETE_KEYS[0], AUTO_DELETE_LABELS[0]), color: $r('app.color.pc_text') },
    { text: rsFn(AUTO_DELETE_KEYS[1], AUTO_DELETE_LABELS[1]), color: $r('app.color.pc_text') },
    { text: rsFn(AUTO_DELETE_KEYS[2], AUTO_DELETE_LABELS[2]), color: $r('app.color.pc_text') },
    { text: rsFn(AUTO_DELETE_KEYS[3], AUTO_DELETE_LABELS[3]), color: $r('app.color.pc_text') },
  ];
}

/** 自动下载大小上限档位 ActionMenu 按钮 (R50 A3; 与 autoDeleteMenuButtons 同款六元组定式,
 *  照片/视频/文件三行共用, 免三处维护文本) */
export function maxMbMenuButtons(rsFn: (key: string, fallback: string) => string = (k: string, f: string): string => f): [promptAction.Button, promptAction.Button?, promptAction.Button?, promptAction.Button?, promptAction.Button?, promptAction.Button?] {
  return [
    { text: rsFn(MAX_MB_KEYS[0], MAX_MB_LABELS[0]), color: $r('app.color.pc_text') },
    { text: rsFn(MAX_MB_KEYS[1], MAX_MB_LABELS[1]), color: $r('app.color.pc_text') },
    { text: rsFn(MAX_MB_KEYS[2], MAX_MB_LABELS[2]), color: $r('app.color.pc_text') },
    { text: rsFn(MAX_MB_KEYS[3], MAX_MB_LABELS[3]), color: $r('app.color.pc_text') },
    { text: rsFn(MAX_MB_KEYS[4], MAX_MB_LABELS[4]), color: $r('app.color.pc_text') },
  ];
}


 /** 计算目录总大小 (字节), 在 taskpool worker 执行。
 *  纯数据参数 (根路径字符串) 可序列化; 迭代遍历避免深目录递归爆栈;
 *  单文件/目录失败跳过 (与 TDLib 后台删除竞态安全)。 */
@Concurrent
function calcDirSizeConcurrent(root: string): number {
  let total = 0;
  const stack: string[] = [root];
  while (stack.length > 0) {
    const dir = stack.pop();
    if (dir === undefined) break;
    let names: string[] = [];
    try {
      // 鸿蒙 API: fileIo.listFileSync — 同步列目录 (@kit.CoreFileKit, 返回文件/子目录名数组;
      // 失败抛异常须 catch)。同步 IO 会阻塞调用线程, 故整体置于 taskpool worker 执行。
      names = fs.listFileSync(dir);
    } catch (e) {
      continue; // 目录不存在/读取失败 → 跳过
    }
    for (const n of names) {
      const p = dir + '/' + n;
      try {
        // 鸿蒙 API: fileIo.statSync — 同步取文件状态 (Stat.isDirectory()/size 字段, 官方语义)
        const st = fs.statSync(p);
        if (st.isDirectory()) {
          stack.push(p);
        } else {
          total += st.size;
        }
      } catch (e) {
        // 单文件失败 (并发删除) 跳过
      }
    }
  }
  return total;
}


/** 递归删除目录内全部内容 (保留目录本身; R40 FIX-11-3: 导出产物 filesDir/exports 清理,
 *  R39 FIX-31 G3)。taskpool worker 执行 (同步 IO 不阻塞 UI); 先删文件/子目录内容,
 *  再自底向上 rmdirSync 空目录; 单文件/目录失败跳过 (与 calcDirSizeConcurrent 同款竞态容忍)。
 *  目录不存在时静默通过 (未导出过/已清理)。 */
@Concurrent
function clearDirConcurrent(root: string): void {
  const dirs: string[] = [];
  const stack: string[] = [root];
  while (stack.length > 0) {
    const dir = stack.pop();
    if (dir === undefined) break;
    let names: string[] = [];
    try {
      names = fs.listFileSync(dir);
    } catch (e) {
      continue; // 目录不存在/读取失败 → 跳过
    }
    dirs.push(dir); // 先序遍历登记 (父先于子), 末尾反向删除保证子目录先删
    for (const n of names) {
      const p = dir + '/' + n;
      try {
        const st = fs.statSync(p);
        if (st.isDirectory()) {
          stack.push(p);
        } else {
          // 鸿蒙 API: fileIo.unlinkSync — 同步删除文件 (官方语义)
          fs.unlinkSync(p);
        }
      } catch (e) {
        // 单文件失败 (并发删除/已不存在) 跳过
      }
    }
  }
  // 子目录内容已清空, 自底向上 rmdirSync (仅空目录可删, 官方语义)
  for (let i = dirs.length - 1; i >= 0; i--) {
    try {
      fs.rmdirSync(dirs[i]);
    } catch (e) {
      // 非空 (并发写入) 跳过, 残留空目录无害 (下次清理再删)
    }
  }
}


interface CacheCategory {
  label: string;
  types: string[];
  size: number;
  checked: boolean;
}

/** 静态勾选模板 (label 经 rs 取词, size/checked 由 loadCategories 填充) */
interface CacheCategorySpec {
  label: string;
  types: string[];
}

/** 会话级缓存明细 (R41 A8「按会话清理」: 由 getStorageStatistics by_chat 派生,
 *  chat_id=0 为 chat_limit 之外聚合分组, 不可定向清理 → 过滤) */
interface ChatStat {
  chatId: number;
  size: number;
}

@ComponentV2
export struct DataStoragePanel {
  /** i18n: 按资源名取文案 (entry 资源库 base 中文/en_US 英文; 缺失回退中文字面量,
   *  动态占位经 %1$d/%1$s 由资源系统替换, 与 SettingsPanel.rs 同款) */
  private rs(key: string, fallback: string, ...args: Array<string | number>): string {
    try {
      const host = this.getUIContext().getHostContext();
      if (host) {
        return host.resourceManager.getStringByNameSync(key, ...args);
      }
    } catch (e) {
      // 资源缺失回退中文字面量
    }
    return fallback;
  }
  @Param onClose: () => void = () => {};
  @Local autoPhoto: boolean = true;
  @Local autoVideo: boolean = true;
  @Local autoFile: boolean = false;
  @Local wifiOnly: boolean = false;
  /** 自动下载大小上限 (MB; 0=不限制; R50 A3 补 UI, aboutToAppear 取 AppConfig 现值) */
  @Local photoMaxMb: number = 0;
  @Local videoMaxMb: number = 10;
  @Local fileMaxMb: number = 1;
  
  @Local autoPlayVideo: boolean = true;
  
  @Local dlPrivate: boolean = true;
  @Local dlGroup: boolean = true;
  @Local dlChannel: boolean = true;
  
  @Local autoDeleteDays: number = 0;
  
  @Local keepMediaDays: number = 0;
  
  @Local categories: CacheCategory[] = [];
  // 占位文案直写字面量 (R52 38-entry-pc-settings:140): @State 初始化期不再做资源同步查询
  // (原 5 次 getStringByNameSync 构建期冗余), aboutToAppear 异步加载后即覆盖为真实值
  @Local cacheSizeText: string = '计算中…';
  
  @Local localSizeText: string = '计算中…';
  
  @Local exportsSizeText: string = '计算中…';
  
  @Local dbSizeText: string = '计算中…';
  
  @Local logSizeText: string = '计算中…';
  @Local clearing: boolean = false;
  @Local exportsClearing: boolean = false;

  /** 会话级缓存明细 (R41 A8, loadCategories 顺带保留 by_chat, 按 size 降序) */
  @Local chatStats: ChatStat[] = [];
  /** 「按会话清理」展开态 (内联列表, PCPageShell 外层 Scroll 承载滚动) */
  @Local showChatCleaner: boolean = false;
  /** 勾选待清理的会话 id (≤ CHAT_PICK_MAX) */
  @Local chatPicked: number[] = [];
  @Local chatClearing: boolean = false;

  
   /**
   *  勾选集合展平后作为 optimizeStorage file_types 下发。
   *  ArkTS 装饰类静态字段初始化器禁止 this 引用 (Cannot use 'this' in a static property
   *  initializer of a decorated class) → 实例 getter 内取词, 语义不变 (rs 无副作用)。 */
  private get categoriesSpec(): CacheCategorySpec[] {
    return [
      { label: this.rs('photo', '照片'), types: ['fileTypePhoto'] },
      { label: this.rs('filter_video', '视频'), types: ['fileTypeVideo'] },
      { label: this.rs('filter_file', '文件'), types: ['fileTypeDocument'] },
      { label: this.rs('voice_message', '语音消息'), types: ['fileTypeVoiceNote'] },
      { label: this.rs('filter_audio', '音频'), types: ['fileTypeAudio'] },
      { label: this.rs('storage_animation', '动画'), types: ['fileTypeAnimation'] },
      { label: this.rs('stickers', '贴纸'), types: ['fileTypeSticker'] },
      { label: this.rs('stats_other', '其他'), types: ['fileTypeProfilePhoto', 'fileTypeThumbnail', 'fileTypeVideoNote', 'fileTypeSecret', 'fileTypeUnknown'] },
    ];
  }

  aboutToAppear(): void {
    const cfg = AppConfig.getInstance();
    this.autoPhoto = cfg.autoDownloadPhoto;
    this.autoVideo = cfg.autoDownloadVideo;
    this.autoFile = cfg.autoDownloadFile;
    this.wifiOnly = cfg.autoDownloadWifiOnly;
    this.photoMaxMb = cfg.autoDownloadPhotoMaxMB;
    this.videoMaxMb = cfg.autoDownloadVideoMaxMB;
    this.fileMaxMb = cfg.autoDownloadFileMaxMB;
    this.dlPrivate = cfg.autoDownloadPrivate;
    this.dlGroup = cfg.autoDownloadGroup;
    this.dlChannel = cfg.autoDownloadChannel;
    this.autoPlayVideo = cfg.autoPlayVideo;
    this.keepMediaDays = cfg.keepMediaDays;
    this.loadStorageStats();
    this.loadCategories();
    this.loadLocalSize();
    this.loadExportsSize();
    this.loadAutoDeleteDays();
  }

  
   /**
   *  td_api.h:32384; 字段 files_size/database_size/log_size 与 JSON 键同名)。
   *  一次请求取全, 缓存/数据库/日志三行同源刷新。 */
  private async loadStorageStats(): Promise<void> {
    try {
      const res = await TDLibService.getInstance().getStorageStatistics();
      this.cacheSizeText = formatSize(Number(res['files_size'] ?? 0));
      this.dbSizeText = formatSize(Number(res['database_size'] ?? 0));
      this.logSizeText = formatSize(Number(res['log_size'] ?? 0));
    } catch (e) {
      this.cacheSizeText = this.rs('unknown', '未知');
      this.dbSizeText = this.rs('unknown', '未知');
      this.logSizeText = this.rs('unknown', '未知');
    }
  }

  
   /**
   *  getStorageStatisticsDetail (chat_limit=100 全量) 分类聚合; chat_limit 之外会话归入
   *  chat_id=0 聚合分组, by_file_type 明细完整, 分类合计不失真。
   *  R52 TTL: 成功加载后 CATEGORY_DETAIL_TTL_MS 内复用模块级缓存 (进页免重跑全量请求);
   *  清理路径 (clearCache/clearChats) 传 force=true 绕过缓存强制刷新。 */
  private async loadCategories(force: boolean = false): Promise<void> {
    // 短 TTL 缓存: 距上次成功加载 < CATEGORY_DETAIL_TTL_MS 直接复用聚合结果
    // (30s 窗口内数据漂移可忽略; 清理后走 force 刷新, 不依赖窗口过期)
    const now = Date.now();
    if (!force && detailLoadedAtMs > 0 && now - detailLoadedAtMs < CATEGORY_DETAIL_TTL_MS) {
      this.chatStats = detailChatStats;
      this.categories = this.categoriesSpec.map((c: CacheCategorySpec): CacheCategory => {
        let size = 0;
        for (const t of c.types) size += detailSums.get(t) ?? 0;
        return { label: c.label, types: c.types, size, checked: true };
      });
      return;
    }
    try {
      const res = await TDLibService.getInstance().getStorageStatisticsDetail();
      const sums: Map<string, number> = new Map();
      const byChat = (res['by_chat'] ?? []) as Record<string, Object>[];
      // R41 A8: 顺带保留 by_chat 会话级明细 (按 size 降序截断 CHAT_STATS_MAX;
      // chat_id=0 为 chat_limit 之外聚合分组, 不可定向清理 → 过滤)
      const chats: ChatStat[] = [];
      for (const chat of byChat) {
        const chatId = Number(chat['chat_id'] ?? 0);
        const chatSize = Number(chat['size'] ?? 0);
        if (chatId !== 0 && chatSize > 0) chats.push({ chatId, size: chatSize });
        const byType = (chat['by_file_type'] ?? []) as Record<string, Object>[];
        for (const ft of byType) {
          const ftType = ft['file_type'] as Record<string, Object>;
          const key = String(ftType?.['@type'] ?? 'fileTypeUnknown');
          const size = Number(ft['size'] ?? 0);
          sums.set(key, (sums.get(key) ?? 0) + size);
        }
      }
      chats.sort((a: ChatStat, b: ChatStat): number => b.size - a.size);
      this.chatStats = chats.slice(0, CHAT_STATS_MAX);
      this.categories = this.categoriesSpec.map((c: CacheCategorySpec): CacheCategory => {
        let size = 0;
        for (const t of c.types) size += sums.get(t) ?? 0;
        return { label: c.label, types: c.types, size, checked: true };
      });
      // 仅缓存聚合数据 (勾选态不入缓存, 每次重建 checked=true 与全量加载行为一致)
      detailSums = sums;
      detailChatStats = this.chatStats;
      detailLoadedAtMs = Date.now();
    } catch (e) {
      // 统计失败 (未登录/会话未就绪) → 保持空分类, 清除按钮按全量兜底
      this.categories = [];
    }
  }

  
  private get freedBytes(): number {
    let s = 0;
    for (const c of this.categories) {
      if (c.checked) s += c.size;
    }
    return s;
  }

  
   /**
   *  扫描 ${filesDir}/tdlib (TDLib 数据库 + 媒体缓存), 文件可达数千,
   *  listFileSync/statSync 为同步 IO, 全部在 taskpool worker 执行。 */
  private async loadLocalSize(): Promise<void> {
    try {
      // 鸿蒙 API: common.UIAbilityContext.filesDir — 应用沙箱 files 目录 (应用私有, 无需权限;
      // 鸿蒙无任意路径写权限, 缓存/导出均只能落在沙箱内, 对外分享经 FileSaver.shareOut)
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      // 鸿蒙 API: taskpool (@kit.ArkTS) — Task 包装 @Concurrent 函数 + execute 异步执行:
      // 参数须可序列化 (此处仅传根路径字符串), worker 内不能访问 UI 线程对象;
      // execute 返回 Promise<T> (T=函数返回值), 失败 reject。
      const task = new taskpool.Task(calcDirSizeConcurrent, ctx.filesDir + '/tdlib');
      const size = await taskpool.execute(task) as number;
      this.localSizeText = formatSize(size);
    } catch (e) {
      this.localSizeText = this.rs('unknown', '未知');
    }
  }

  /** 导出产物目录 (ExportService 输出: filesDir/exports, R39 FIX-31 G3) */
  private exportsDir(): string {
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    return ctx.filesDir + '/exports';
  }

  /** 导出产物占用统计 (与 loadLocalSize 同款 taskpool offload; 目录不存在 → 0 字节) */
  private async loadExportsSize(): Promise<void> {
    try {
      const task = new taskpool.Task(calcDirSizeConcurrent, this.exportsDir());
      const size = await taskpool.execute(task) as number;
      this.exportsSizeText = formatSize(size);
    } catch (e) {
      this.exportsSizeText = this.rs('unknown', '未知');
    }
  }

   /**
   *  return_deleted_file_statistics=true → 以返回 size 展示释放量反馈, 44-3) */
  private async clearCache(): Promise<void> {
    if (this.clearing) return;
    this.clearing = true;
    try {
      const types: string[] = [];
      if (this.categories.length === 0) {
        // 分类统计失败/未就绪 → 全量类型兜底 (与 loadCategories 注释语义一致;
        // TDLibService 空列表同样兜底 ALL_CACHE_TYPES)
        for (const c of this.categoriesSpec) types.push(...c.types);
      } else {
        for (const c of this.categories) {
          if (c.checked) types.push(...c.types);
        }
        if (types.length === 0) {
          // 空 file_types 会触发 TDLib 默认排除规则 (缩略图/头像/贴纸/壁纸不删),
          // 与"清除全部"勾选预期不符 → 拦截
          this.getUIContext().getPromptAction().showToast({ message: this.rs('storage_pick_category', '请至少选择一个分类') });
          return;
        }
      }
      const res = await TDLibService.getInstance().clearStorageCache(types, this.keepMediaDays * 86400);
      const freed = Number(res['size'] ?? 0);
      await this.loadStorageStats();
      await this.loadCategories(true); // 清理后强制刷新, 绕过分类明细 TTL 缓存 (R52)
      await this.loadLocalSize(); // 清除后本地磁盘占用同步刷新 (loadLocalSize 内部自吞异常 → 显示 this.rs('unknown', '未知'), 不抛至下方 catch)
      if (freed > 0) {
        this.getUIContext().getPromptAction().showToast({ message: this.rs('storage_freed_prefix', '已释放 ') + formatSize(freed) });
      } else {
        this.getUIContext().getPromptAction().showToast({ message: this.rs('storage_cache_cleared', '缓存已清除') });
      }
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: this.rs('setpwd_email_clear_failed', '清除失败') });
    } finally {
      this.clearing = false;
    }
  }

  /** 清除导出文件 (R40 FIX-11-3, R39 FIX-31 G3): filesDir/exports 内 JSON 导出与媒体副本
   *  递归删除 (保留目录本身, ExportService 启动 mkdirSync 已容忍 EEXIST)。
   *  删除前确认 (导出产物可能尚未分享, 误删不可恢复); 完成后刷新占用统计 + toast 反馈。 */
  private clearExports(): void {
    if (this.exportsClearing) return;
    this.getUIContext().getPromptAction().showDialog({
      title: this.rs('storage_clear_exports', '清除导出文件'),
      message: this.rs('storage_exports_confirm', '将删除应用沙箱内的全部导出文件（JSON 与媒体副本），删除后不可恢复。确定继续？'),
      buttons: [
        { text: this.rs('infoact_dialog_cancel', '取消'), color: $r('app.color.pc_text_secondary') },
        { text: this.rs('clear_btn', '清除'), color: $r('app.color.pc_red') },
      ],
    }).then(async (res: promptAction.ShowDialogSuccessResponse) => {
      if (res.index !== 1) return;
      this.exportsClearing = true;
      try {
        const task = new taskpool.Task(clearDirConcurrent, this.exportsDir());
        await taskpool.execute(task);
        await this.loadExportsSize();
        this.getUIContext().getPromptAction().showToast({ message: this.rs('storage_exports_cleared', '导出文件已清除') });
      } catch (e) {
        this.getUIContext().getPromptAction().showToast({ message: this.rs('setpwd_email_clear_failed', '清除失败') });
      } finally {
        this.exportsClearing = false;
      }
    }).catch(() => {});
  }

  
   /** R41 A8「按会话清理」: 会话标题取 Dialogs 缓存 (主列表∪归档∪文件夹,
   *  getById 同步内存查找, 零网络请求); 未加载/归档外会话回退「会话 #id」 */
  private chatTitle(chatId: number): string {
    const d = Dialogs.getInstance().getById(chatId);
    return d !== undefined ? d.title : this.rs('storage_chat_unknown_prefix', '会话 #') + chatId;
  }

  /** 勾选/取消会话 (≤ CHAT_PICK_MAX; ArkTS 禁用对象展开 → 显式构造新数组) */
  private toggleChatPick(chatId: number): void {
    const idx = this.chatPicked.indexOf(chatId);
    if (idx >= 0) {
      const next: number[] = [];
      for (const id of this.chatPicked) {
        if (id !== chatId) next.push(id);
      }
      this.chatPicked = next;
      return;
    }
    if (this.chatPicked.length >= CHAT_PICK_MAX) {
      this.getUIContext().getPromptAction().showToast({ message: this.rs('storage_chat_pick_limit', '最多选择 10 个会话') });
      return;
    }
    this.chatPicked = this.chatPicked.concat([chatId]);
  }

  /** 按会话清理 (R41 A8): 确认 → clearStorageCache(chatIds) 定向清理。
   *  chatIds 非空 → optimizeStorage chat_ids 定向 (R40 FIX-16 透传已就绪);
   *  fileTypes 空列表 → TDLibService 补全 ALL_CACHE_TYPES (该会话全部缓存类型);
   *  ttl 消费全局 keepMediaDays 保留窗口 (与全局清理同策略)。 */
  private clearChats(): void {
    if (this.chatClearing) return;
    if (this.chatPicked.length === 0) {
      this.getUIContext().getPromptAction().showToast({ message: this.rs('storage_chat_empty_pick', '请先选择会话') });
      return;
    }
    const count = this.chatPicked.length;
    this.getUIContext().getPromptAction().showDialog({
      title: this.rs('storage_clean_by_chat', '按会话清理'),
      message: this.rs('storage_chat_clear_confirm', '将清除所选 %1$d 个会话的缓存媒体（保留期内媒体除外），删除后不可恢复。确定继续？', count),
      buttons: [
        { text: this.rs('infoact_dialog_cancel', '取消'), color: $r('app.color.pc_text_secondary') },
        { text: this.rs('clear_btn', '清除'), color: $r('app.color.pc_red') },
      ],
    }).then(async (res: promptAction.ShowDialogSuccessResponse) => {
      if (res.index !== 1) return;
      this.chatClearing = true;
      try {
        // slice 复制传参: 清理成功后清空 this.chatPicked 不影响已下发载荷
        const ids: number[] = this.chatPicked.slice();
        const result = await TDLibService.getInstance().clearStorageCache([], this.keepMediaDays * 86400, ids);
        const freed = Number(result['size'] ?? 0);
        await this.loadStorageStats();
        await this.loadCategories(true); // chatStats 同步刷新 (占用归零会话从列表消失); force 绕过 TTL 缓存 (R52)
        await this.loadLocalSize();
        this.chatPicked = [];
        this.showChatCleaner = false;
        if (freed > 0) {
          this.getUIContext().getPromptAction().showToast({ message: this.rs('storage_freed_prefix', '已释放 ') + formatSize(freed) });
        } else {
          this.getUIContext().getPromptAction().showToast({ message: this.rs('storage_cache_cleared', '缓存已清除') });
        }
      } catch (e) {
        this.getUIContext().getPromptAction().showToast({ message: this.rs('setpwd_email_clear_failed', '清除失败') });
      } finally {
        this.chatClearing = false;
      }
    }).catch(() => {});
  }

  /**
   *  数据目录 → 重建登录客户端, 回到全新登录页。与 SettingsPanel.doClearData 同链路,
   *  R52 X22 (F048 P2): 已收敛至 Session.clearLocalDataAndLogout 单一入口
   *  (串行 await 防并发语义原样保留): logout 先撤销服务端授权并重置数据层,
   *  其后 clearLocalData 再 close+删库+重建; 授权态广播 → Index 切登录页。
   *  说明: TDLib 授权密钥存于数据库目录, 清库后必须重新登录 (聊天记录在服务器端不受影响)。 */
  private clearLocalDatabase(): void {
    this.getUIContext().getPromptAction().showDialog({
      title: this.rs('storage_clear_db', '清除本地数据库'),
      message: this.rs('storage_clear_db_confirm', '将删除本设备上的数据库和登录状态（账号与聊天记录在服务器端不受影响），清除后需重新登录。确定继续？'),
      buttons: [
        { text: this.rs('infoact_dialog_cancel', '取消'), color: $r('app.color.pc_text_secondary') },
        { text: this.rs('clear_btn', '清除'), color: $r('app.color.pc_red') },
      ],
    }).then(async (res: promptAction.ShowDialogSuccessResponse) => {
      if (res.index === 1) {
        // R52 X22: 收敛至 Session.clearLocalDataAndLogout (串行 await 防并发语义见该方法注释)
        await Session.getInstance().clearLocalDataAndLogout();
        this.onClose();
      }
    }).catch(() => {});
  }

  
  private toggleCategory(idx: number): void {
    this.categories = this.categories.map((c: CacheCategory, i: number): CacheCategory => {
      if (i !== idx) return c;
      // ArkTS 禁用对象展开, 显式构造拷贝项
      return { label: c.label, types: c.types, size: c.size, checked: !c.checked };
    });
  }

  
   /**
   *  未匹配档位 (自定义天数) 按天数显示; 44-9 收敛: 自动删除/保持媒体共用) */
  private tierLabel(days: number): string {
    const idx = AUTO_DELETE_DAYS.indexOf(days);
    if (idx >= 0) return this.rs(AUTO_DELETE_KEYS[idx], AUTO_DELETE_LABELS[idx]);
    return days + this.rs('infoact_days_suffix', ' 天');
  }

  
  private keepMediaLabel(): string {
    return this.tierLabel(this.keepMediaDays);
  }

  
  private setKeepMediaDays(idx: number): void {
    const days = AUTO_DELETE_DAYS[idx];
    const prev = this.keepMediaDays;
    this.keepMediaDays = days;
    const cfg = AppConfig.getInstance();
    cfg.keepMediaDays = days;
    cfg.save(); // 本地偏好持久化 (R18 44-2: 清理消费方 optimizeStorage ttl)
    if (prev !== days) {
      this.getUIContext().getPromptAction().showToast({ message: this.rs('saved', '已保存') });
    }
  }

  private saveSetting(key: string, value: boolean): void {
    const cfg = AppConfig.getInstance();
    if (key === 'photo') cfg.autoDownloadPhoto = value;
    else if (key === 'video') cfg.autoDownloadVideo = value;
    else if (key === 'file') cfg.autoDownloadFile = value;
    else if (key === 'wifi') cfg.autoDownloadWifiOnly = value;
    else if (key === 'private') cfg.autoDownloadPrivate = value;
    else if (key === 'group') cfg.autoDownloadGroup = value;
    else if (key === 'channel') cfg.autoDownloadChannel = value;
    else if (key === 'autoplay') cfg.autoPlayVideo = value;
    cfg.save();
    // R18 46-6 联动: 云端映射键 (photo/video/file/wifi) 变更后 fire-and-forget 推送
    // setAutoDownloadSettings (TDLibService.syncAutoDownloadSettingsToCloud);
    // 会话类型/自动播放键无云端字段, 不触发; 失败静默, 下次变更重试
    if (key === 'photo' || key === 'video' || key === 'file' || key === 'wifi') {
      TDLibService.getInstance().syncAutoDownloadSettingsToCloud().catch(() => {});
    }
  }

  /** 自动下载大小上限标签 (R50 A3): 0→'不限制'; 档位内按资源取词;
   *  档位外 (历史/外部写入的自定义值, 如 2MB) 显示 'NMB' (与 tierLabel 同款兜底) */
  private maxMbLabel(mb: number): string {
    const idx = MAX_MB_OPTIONS.indexOf(mb);
    if (idx >= 0) return this.rs(MAX_MB_KEYS[idx], MAX_MB_LABELS[idx]);
    return mb + 'MB';
  }

  /** 照片/视频/文件大小上限行点击 → 档位 ActionMenu (R50 A3) */
  private openMaxMbMenu(kind: string): void {
    const title = kind === 'photo' ? this.rs('storage_max_photo_size', '照片大小上限')
      : (kind === 'video' ? this.rs('storage_max_video_size', '视频大小上限') : this.rs('storage_max_file_size', '文件大小上限'));
    // 鸿蒙 API: getUIContext().getPromptAction().showActionMenu — 外点/遮罩关闭时 Promise reject,
    // 必须 .catch 兜底, 否则 unhandled rejection (R52 P2, 组内通病)
    this.getUIContext().getPromptAction().showActionMenu({
      title,
      buttons: maxMbMenuButtons((k: string, f: string) => this.rs(k, f)),
    }).then((res: promptAction.ActionMenuSuccessResponse) => {
      if (res.index >= 0 && res.index < MAX_MB_OPTIONS.length) {
        this.setMaxMb(kind, res.index);
      }
    }).catch(() => {});
  }

  /** 自动下载大小上限 (R50 A3, R48 A44 N1 销项): 档位写 AppConfig.autoDownload*MaxMB + 持久化;
   *  云端同步沿用 saveSetting 链路 (syncAutoDownloadSettingsToCloud 消费阈值字段,
   *  与 photo/video/file 开关变更同范式 fire-and-forget, 失败静默下次变更重试) */
  private setMaxMb(kind: string, idx: number): void {
    const mb = MAX_MB_OPTIONS[idx];
    const cfg = AppConfig.getInstance();
    let prev = 0;
    if (kind === 'photo') {
      prev = cfg.autoDownloadPhotoMaxMB;
      cfg.autoDownloadPhotoMaxMB = mb;
      this.photoMaxMb = mb;
    } else if (kind === 'video') {
      prev = cfg.autoDownloadVideoMaxMB;
      cfg.autoDownloadVideoMaxMB = mb;
      this.videoMaxMb = mb;
    } else {
      prev = cfg.autoDownloadFileMaxMB;
      cfg.autoDownloadFileMaxMB = mb;
      this.fileMaxMb = mb;
    }
    cfg.save(); // 本地偏好持久化 (History.autoDownloadMedia 大小闸门消费)
    TDLibService.getInstance().syncAutoDownloadSettingsToCloud().catch(() => {});
    if (prev !== mb) {
      this.getUIContext().getPromptAction().showToast({ message: this.rs('saved', '已保存') });
    }
  }

  
  private autoDeleteLabel(): string {
    return this.tierLabel(this.autoDeleteDays);
  }

  
  private async loadAutoDeleteDays(): Promise<void> {
    try {
      const seconds = await TDLibService.getInstance().getDefaultAutoDeleteTime();
      this.autoDeleteDays = Math.round(seconds / 86400);
    } catch (e) {
      // 查询失败 (未登录等) → 保持默认 0
    }
  }

  
  private async setAutoDeleteDays(idx: number): Promise<void> {
    const days = AUTO_DELETE_DAYS[idx];
    const prev = this.autoDeleteDays;
    this.autoDeleteDays = days;
    try {
      await TDLibService.getInstance().setDefaultAutoDeleteTime(days * 86400);
    } catch (e) {
      this.autoDeleteDays = prev; // 保存失败恢复开关原状态
      this.getUIContext().getPromptAction().showToast({ message: this.rs('setting_failed', '设置失败') });
    }
  }

  build() {
    PCPageShell({
      mode: 'back',
      title: $r('app.string.settings_data'),
      onBack: () => { this.onClose(); },
      contentTopPadding: 8
    }) {
      // ===== 自动下载 (按会话类型细分; 与媒体类型开关共同生效) =====
      Text(this.rs('storage_auto_download', '自动下载'))
        .fontSize(12)
        .fontColor($r('app.color.pc_text_secondary'))
        .width('100%')
        .padding({ left: 20, bottom: 4 })

      PCSwitchRow({ label: this.rs('infoact_private', '私聊'), desc: this.rs('storage_autodl_private', '自动下载私聊会话中的媒体'), isOn: this.dlPrivate, onChange: (v: boolean) => {
        this.dlPrivate = v;
        this.saveSetting('private', v);
      } })
      Divider().color($r('app.color.pc_divider'))
      PCSwitchRow({ label: this.rs('infoact_group', '群组'), desc: this.rs('storage_autodl_group', '自动下载群组会话中的媒体'), isOn: this.dlGroup, onChange: (v: boolean) => {
        this.dlGroup = v;
        this.saveSetting('group', v);
      } })
      Divider().color($r('app.color.pc_divider'))
      PCSwitchRow({ label: this.rs('infoact_channel', '频道'), desc: this.rs('storage_autodl_channel', '自动下载频道中的媒体'), isOn: this.dlChannel, onChange: (v: boolean) => {
        this.dlChannel = v;
        this.saveSetting('channel', v);
      } })
      Divider().color($r('app.color.pc_divider'))
      PCSwitchRow({ label: this.rs('photo', '照片'), desc: this.rs('storage_autodl_photo', '自动下载收到的照片'), isOn: this.autoPhoto, onChange: (v: boolean) => {
        this.autoPhoto = v;
        this.saveSetting('photo', v);
      } })
      Divider().color($r('app.color.pc_divider'))
      PCSwitchRow({ label: this.rs('filter_video', '视频'), desc: this.rs('storage_autodl_video', '自动下载收到的视频'), isOn: this.autoVideo, onChange: (v: boolean) => {
        this.autoVideo = v;
        this.saveSetting('video', v);
      } })
      Divider().color($r('app.color.pc_divider'))
      PCSwitchRow({ label: this.rs('filter_file', '文件'), desc: this.rs('storage_autodl_file', '自动下载收到的文件'), isOn: this.autoFile, onChange: (v: boolean) => {
        this.autoFile = v;
        this.saveSetting('file', v);
      } })
      Divider().color($r('app.color.pc_divider'))
      PCSwitchRow({ label: this.rs('storage_wifi_only', '仅 WiFi'), desc: this.rs('storage_wifi_only_desc', '仅在 WiFi 下自动下载（移动网络下不自动下载媒体）'), isOn: this.wifiOnly, onChange: (v: boolean) => {
        this.wifiOnly = v;
        this.saveSetting('wifi', v);
      } })
      // ===== 自动下载大小上限 (R50 A3, R48 A44 N1 销项: AppConfig.autoDownload*MaxMB UI 载体;
      // 消费: History.autoDownloadMedia 大小闸门 (FIX-07-4); 云端: syncAutoDownloadSettingsToCloud
      // 阈值字段 (max_photo/video/other_file_size); 0=不限制 与开关语义独立 —— 开关关时云端 1 字节禁绝) =====
      Divider().color($r('app.color.pc_divider'))
      PCRow({
        label: this.rs('storage_max_photo_size', '照片大小上限'),
        desc: this.rs('storage_max_photo_size_desc', '超过该大小的照片不自动下载'),
        value: this.maxMbLabel(this.photoMaxMb),
        chevron: true,
        onRowClick: () => { this.openMaxMbMenu('photo'); }
      })
      Divider().color($r('app.color.pc_divider'))
      PCRow({
        label: this.rs('storage_max_video_size', '视频大小上限'),
        desc: this.rs('storage_max_video_size_desc', '超过该大小的视频不自动下载'),
        value: this.maxMbLabel(this.videoMaxMb),
        chevron: true,
        onRowClick: () => { this.openMaxMbMenu('video'); }
      })
      Divider().color($r('app.color.pc_divider'))
      PCRow({
        label: this.rs('storage_max_file_size', '文件大小上限'),
        desc: this.rs('storage_max_file_size_desc', '超过该大小的文件不自动下载'),
        value: this.maxMbLabel(this.fileMaxMb),
        chevron: true,
        onRowClick: () => { this.openMaxMbMenu('file'); }
      })
      // 语义映射说明 (会话类型总开关存 AppConfig autoDownloadPrivate/Group/Channel;
      // History.autoDownloadMedia 按 会话类型 + 媒体类型 + 仅 WiFi 三组开关共同生效 (F04):
      // 仅 WiFi 移动网络拦截 → 会话类型放行 → 媒体类型放行, 与设置页语义对齐)
      Text(this.rs('storage_autodl_logic', '会话类型与媒体类型开关同时开启时，对应媒体才会自动下载（"仅 WiFi"开启时，移动网络下不自动下载）。'))
        .fontSize(11)
        .fontColor($r('app.color.pc_text_hint'))
        .width('100%')
        .padding({ left: 20, right: 20, top: 6, bottom: 8 })

      // v5 契约 4.4 (UI 手册 §3.3): 文件在哪 — 只读说明, 不做成表单/路径编辑
      // (鸿蒙无任意公共目录写权限; 用户明确问过权限和路径)
      Text(this.rs('storage_file_where_title', '文件在哪？'))
        .fontSize(12)
        .fontColor($r('app.color.pc_text_secondary'))
        .width('100%')
        .padding({ left: 20, top: 16, bottom: 4 })
      Text(this.rs('storage_file_where_note',
        '• 播放缓存：应用私有目录（卸装即删），文件管理器不可见。\n' +
        '• 保存图片/视频：优先系统相册（系统弹窗，无需相册权限）。\n' +
        '• 保存文档/另存失败的视频：Download/org.tgoh.app/\n' +
        '• 另存为：弹出系统文件框，由你选位置。\n' +
        '本应用不申请「写入手机存储」受限权限，所以不能自动写到 Download/TG。'))
        .fontSize(11)
        .fontColor($r('app.color.pc_text_hint'))
        .width('100%')
        .padding({ left: 20, right: 20, top: 6, bottom: 8 })

      // ===== 自动播放 (M9: 普通视频进入视野时静音自动播放; GIF 始终自动播放, 不受此开关影响) =====
      Text(this.rs('storage_auto_play', '自动播放'))
        .fontSize(12)
        .fontColor($r('app.color.pc_text_secondary'))
        .width('100%')
        .padding({ left: 20, top: 20, bottom: 4 })

      PCSwitchRow({ label: this.rs('storage_autoplay_video', '自动播放视频'), desc: this.rs('storage_autoplay_video_desc', '视频进入视野时静音自动播放'), isOn: this.autoPlayVideo, onChange: (v: boolean) => {
        this.autoPlayVideo = v;
        this.saveSetting('autoplay', v);
      } })

      // ===== 存储管理 (R18 44-1/2/3: 分类勾选清理 file_types + 保持媒体 keepMediaDays→ttl +
      // 释放量反馈; 本地磁盘占用 taskpool offload; 自动删除默认时长选择行) =====
      Text(this.rs('storage_title', '存储'))
        .fontSize(12)
        .fontColor($r('app.color.pc_text_secondary'))
        .width('100%')
        .padding({ left: 20, top: 20, bottom: 4 })

      // 自动删除 (新聊天默认, 3 天/1 周/1 个月/永久 → setDefaultAutoDeleteTime 同步云端)
      Column() {
        PCRow({
          label: this.rs('auto_delete_messages', '自动删除消息'),
          desc: this.rs('storage_autodelete_desc', '新聊天中的消息将在该时长后自动删除'),
          value: this.autoDeleteLabel(),
          chevron: true,
          onRowClick: () => {
            // 鸿蒙 API: showActionMenu 外点取消会 reject, .catch 兜底防 unhandled rejection (R52 P2)
            this.getUIContext().getPromptAction().showActionMenu({
              title: this.rs('auto_delete_messages', '自动删除消息'),
              buttons: autoDeleteMenuButtons((k: string, f: string) => this.rs(k, f)),
            }).then((res: promptAction.ActionMenuSuccessResponse) => {
              if (res.index >= 0 && res.index <= 3) {
                this.setAutoDeleteDays(res.index);
              }
            }).catch(() => {});
          }
        })
      }
      .width('100%')
      .backgroundColor($r('app.color.pc_header'))
      .borderRadius(10)
      .margin({ top: 8 })

      // 保持媒体时长 (R18 44-2: 本地偏好 AppConfig.keepMediaDays, 清理缓存时消费为
      // optimizeStorage ttl → 保留该时长内下载的媒体; tdesktop settings_local_storage "Keep media" 语义)
      Column() {
        PCRow({
          label: this.rs('storage_keep_media', '保持媒体'),
          desc: this.rs('storage_keep_media_desc', '清除缓存时保留该时长内下载的媒体'),
          value: this.keepMediaLabel(),
          chevron: true,
          onRowClick: () => {
            // 鸿蒙 API: showActionMenu 外点取消会 reject, .catch 兜底防 unhandled rejection (R52 P2)
            this.getUIContext().getPromptAction().showActionMenu({
              title: this.rs('storage_keep_media', '保持媒体'),
              buttons: autoDeleteMenuButtons((k: string, f: string) => this.rs(k, f)),
            }).then((res: promptAction.ActionMenuSuccessResponse) => {
              if (res.index >= 0 && res.index <= 3) {
                this.setKeepMediaDays(res.index);
              }
            }).catch(() => {});
          }
        })
      }
      .width('100%')
      .backgroundColor($r('app.color.pc_header'))
      .borderRadius(10)
      .margin({ top: 8 })

      // 按会话清理 (R41 A8: by_chat 会话级缓存明细勾选 ≤10 → clearStorageCache(chatIds)
      // 定向清理; 内联展开列表, PCPageShell 外层 Scroll 承载滚动; 标题取 Dialogs 缓存)
      Column() {
        PCRow({
          label: this.rs('storage_clean_by_chat', '按会话清理'),
          desc: this.rs('storage_clean_by_chat_desc', '仅清除指定会话的缓存媒体'),
          value: this.showChatCleaner ? '▾' : '▸',
          chevron: true,
          onRowClick: () => { this.showChatCleaner = !this.showChatCleaner; }
        })
        if (this.showChatCleaner) {
          Divider().color($r('app.color.pc_divider'))
          if (this.chatStats.length > 0) {
            ForEach(this.chatStats, (chat: ChatStat) => {
              Row() {
                Text(this.chatPicked.indexOf(chat.chatId) >= 0 ? '✓' : '○')
                  .fontSize(14)
                  .fontColor(this.chatPicked.indexOf(chat.chatId) >= 0 ? $r('app.color.pc_accent') : $r('app.color.pc_text_hint'))
                  .width(22)
                Text(this.chatTitle(chat.chatId))
                  .fontSize(14)
                  .fontColor($r('app.color.pc_text'))
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                  .layoutWeight(1)
                Text(formatSize(chat.size))
                  .fontSize(12)
                  .fontColor($r('app.color.pc_text_secondary'))
              }
              .width('100%')
              .height(44)
              .padding({ left: 20, right: 20 })
              .onClick(() => { this.toggleChatPick(chat.chatId); })
            }, (chat: ChatStat) => chat.chatId.toString())
            Divider().color($r('app.color.pc_divider'))
            Row() {
              Text(this.rs('storage_chat_picked', '已选择 %1$d 个会话', this.chatPicked.length))
                .fontSize(12)
                .fontColor($r('app.color.pc_text_hint'))
                .layoutWeight(1)
              Text(this.chatClearing ? this.rs('storage_clearing', '清除中…') : this.rs('storage_chat_clear', '清理所选'))
                .fontSize(13)
                .fontColor(this.chatClearing ? $r('app.color.pc_text_hint') : $r('app.color.pc_red'))
                .padding({ left: 16, right: 16, top: 8, bottom: 8 })
                .backgroundColor($r('app.color.pc_bg'))
                .borderRadius(8)
                .onClick(() => { this.clearChats(); })
            }
            .width('100%')
            .padding({ left: 20, right: 20, top: 10, bottom: 10 })
          } else {
            Row() {
              Text(this.rs('storage_chat_none', '暂无可清理的会话'))
                .fontSize(13)
                .fontColor($r('app.color.pc_text_hint'))
                .padding({ left: 20, right: 20, top: 12, bottom: 12 })
            }
            .width('100%')
          }
        }
      }
      .width('100%')
      .backgroundColor($r('app.color.pc_header'))
      .borderRadius(10)
      .margin({ top: 8 })

      // 缓存分类清理 (R18 44-1: 勾选分类 → optimizeStorage file_types; 勾选合计为预计释放量预览)
      Column() {
        if (this.categories.length > 0) {
          ForEach(this.categories, (cat: CacheCategory, idx: number) => {
            Row() {
              Text(cat.checked ? '✓' : '○')
                .fontSize(14)
                .fontColor(cat.checked ? $r('app.color.pc_accent') : $r('app.color.pc_text_hint'))
                .width(22)
              Text(cat.label)
                .fontSize(14)
                .fontColor($r('app.color.pc_text'))
                .layoutWeight(1)
              Text(formatSize(cat.size))
                .fontSize(12)
                .fontColor($r('app.color.pc_text_secondary'))
            }
            .width('100%')
            .height(44)
            .padding({ left: 20, right: 20 })
            .onClick(() => { this.toggleCategory(idx); })
            if (idx < this.categories.length - 1) {
              Divider().color($r('app.color.pc_divider'))
            }
          }, (cat: CacheCategory, idx: number) => idx.toString())
        } else {
          Row() {
            Text(this.rs('storage_stats_loading', '分类统计加载中…'))
              .fontSize(13)
              .fontColor($r('app.color.pc_text_hint'))
              .padding({ left: 20, right: 20, top: 12, bottom: 12 })
          }
          .width('100%')
        }
      }
      .width('100%')
      .backgroundColor($r('app.color.pc_header'))
      .borderRadius(10)
      .margin({ top: 8 })

      // 缓存大小 (带清除按钮; 勾选分类合计为预计释放量预览)
      Row() {
        Column() {
          Text(this.rs('storage_cache_size', '缓存大小'))
            .fontSize(14)
            .fontColor($r('app.color.pc_text'))
          Text(this.cacheSizeText)
            .fontSize(13)
            .fontColor($r('app.color.pc_text_secondary'))
            .margin({ top: 2 })
          if (this.freedBytes > 0) {
            Text(this.rs('storage_will_free_prefix', '预计释放 ') + formatSize(this.freedBytes))
              .fontSize(11)
              .fontColor($r('app.color.pc_text_hint'))
              .margin({ top: 2 })
          }
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)

        Text(this.clearing ? this.rs('storage_clearing', '清除中…') : this.rs('storage_clear_cache', '清除缓存'))
          .fontSize(13)
          .fontColor(this.clearing ? $r('app.color.pc_text_hint') : $r('app.color.pc_red'))
          .padding({ left: 16, right: 16, top: 8, bottom: 8 })
          .backgroundColor($r('app.color.pc_bg'))
          .borderRadius(8)
          .onClick(() => { this.clearCache(); })
      }
      .width('100%')
      .padding({ left: 20, right: 20, top: 14, bottom: 14 })
      .backgroundColor($r('app.color.pc_header'))

      // 本地磁盘占用 (taskpool 统计)
      Row() {
        Column() {
          Text(this.rs('storage_disk_usage', '本地磁盘占用'))
            .fontSize(14)
            .fontColor($r('app.color.pc_text'))
          Text(this.localSizeText)
            .fontSize(13)
            .fontColor($r('app.color.pc_text_secondary'))
            .margin({ top: 2 })
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)
      }
      .width('100%')
      .padding({ left: 20, right: 20, top: 14, bottom: 14 })
      .backgroundColor($r('app.color.pc_header'))

      // 导出文件 (R40 FIX-11-3, R39 FIX-31 G3: filesDir/exports 清理入口 —
      // ExportService JSON/媒体产物只增不删, 本行统计占用 + 确认后清除)
      Row() {
        Column() {
          Text(this.rs('storage_exports_size', '导出文件'))
            .fontSize(14)
            .fontColor($r('app.color.pc_text'))
          Text(this.exportsSizeText)
            .fontSize(13)
            .fontColor($r('app.color.pc_text_secondary'))
            .margin({ top: 2 })
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)

        Text(this.exportsClearing ? this.rs('storage_exports_clearing', '清除中…') : this.rs('storage_clear_exports', '清除导出文件'))
          .fontSize(13)
          .fontColor(this.exportsClearing ? $r('app.color.pc_text_hint') : $r('app.color.pc_red'))
          .padding({ left: 16, right: 16, top: 8, bottom: 8 })
          .backgroundColor($r('app.color.pc_bg'))
          .borderRadius(8)
          .onClick(() => { this.clearExports(); })
      }
      .width('100%')
      .padding({ left: 20, right: 20, top: 14, bottom: 14 })
      .backgroundColor($r('app.color.pc_header'))

      // 数据库与日志大小 (R21 44b 44-4: statisticsFast.database_size/log_size 独立展示行,
      // td_api.h:32384; 与缓存 files_size 同一次 getStorageStatisticsFast 返回, 同源刷新)
      Column() {
        Row() {
          Column() {
            Text(this.rs('storage_db_size', '数据库大小'))
              .fontSize(14)
              .fontColor($r('app.color.pc_text'))
            Text(this.dbSizeText)
              .fontSize(13)
              .fontColor($r('app.color.pc_text_secondary'))
              .margin({ top: 2 })
          }
          .alignItems(HorizontalAlign.Start)
          .layoutWeight(1)
        }
        .width('100%')
        .padding({ left: 20, right: 20, top: 14, bottom: 14 })

        Divider().color($r('app.color.pc_divider'))

        Row() {
          Column() {
            Text(this.rs('storage_log_size', '日志大小'))
              .fontSize(14)
              .fontColor($r('app.color.pc_text'))
            Text(this.logSizeText)
              .fontSize(13)
              .fontColor($r('app.color.pc_text_secondary'))
              .margin({ top: 2 })
          }
          .alignItems(HorizontalAlign.Start)
          .layoutWeight(1)
        }
        .width('100%')
        .padding({ left: 20, right: 20, top: 14, bottom: 14 })
      }
      .width('100%')
      .backgroundColor($r('app.color.pc_header'))
      .borderRadius(10)
      .margin({ top: 8 })

      Column() {
        Text(this.rs('storage_cache_note', '媒体文件保存在应用沙箱目录，由 TDLib 自动管理缓存。清除缓存不会删除聊天记录。'))
          .fontSize(12)
          .fontColor($r('app.color.pc_text_hint'))
          .width('100%')
        Text(this.rs('storage_clear_db_note', '清除本地数据库会删除本机数据库与登录状态（聊天记录在服务器端不受影响），清除后需重新登录。'))
          .fontSize(12)
          .fontColor($r('app.color.pc_text_hint'))
          .width('100%')
          .margin({ top: 4 })
      }
      .width('100%')
      .padding({ left: 20, right: 20, top: 8, bottom: 8 })
      .alignItems(HorizontalAlign.Start)

      // 清除本地数据库 (R21 44b 44-8: 删库重开入口, 与 SettingsPanel.doClearData 同链路;
      // 行样式对齐设置页"清除本地数据" (pc_warning 警示色, 高度 48))
      Row() {
        Text(this.rs('storage_clear_db', '清除本地数据库'))
          .fontSize(14)
          .fontColor($r('app.color.pc_warning'))
      }
      .width('100%')
      .height(48)
      .padding({ left: 20 })
      .backgroundColor($r('app.color.pc_header'))
      .borderRadius(10)
      .margin({ top: 8 })
      .onClick(() => { this.clearLocalDatabase(); })
    }
  }
}
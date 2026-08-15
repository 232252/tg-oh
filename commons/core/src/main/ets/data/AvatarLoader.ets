import { TDLibService } from '../network/TDLibService';
import { Dialogs } from './Dialogs';
import { MediaStore } from './MediaStore';
import { tdChatPhotosToFirstAnimation, tdUserToTGUser } from '../service/mapper/Chat';
import { getUserDisplayName } from '../model/Models';   // 显示名回退链 (名+姓>名>姓>@username>电话/未知), batchEnsureUsers 批量解析用
import { Logger } from '../system/Logger';
import { fileIo as fs } from '@kit.CoreFileKit'; // 沙箱文件 IO; 此处仅用 fs.access 校验本地文件真实存在
import { image } from '@kit.ImageKit';   // R61: 头像 PixelMap 解码缓存 (设计文档 §10.5)

const L: Logger = Logger.module('AvatarLoader');

/**
 * 头像加载器 — 修复报告 16 遗留: 旧实现只取已下载的 local.path,
 * 从不主动调 getChatPhoto → downloadFile, 导致头像永远空白。
 *
 * 现在: 内存缓存 + 主动下载 (__tdPhotoFileId 或 getChat 拉取 small file.id);
 * 下载失败/网络失败自动指数退避重试 (2s/4s/8s/16s/30s 各一次, 全局去重), 成功或确认无照片停止;
 * chat/user/video 三条头像链均具备上述退避重试 (各链独立去重命名空间, 防 userId 与 dialogId 数值碰撞);
 * 未就绪返回空串, UI 显示首字母占位。
 */

/** resolvePhotoFileId 的结果: 一次 getChat 同时给出 fileId 与"确认无照片"结论
 *  (复用响应避免无照片时二次 getChat RPC) */
class AvatarPhotoResolveResult {
  fileId: number = 0;
  /** true = getChat 成功且确认无照片; false = getChat 网络失败, 不可下结论 */
  confirmedNoPhoto: boolean = false;
}

/** ensurePm 在途解码条目: promise + 发起时代际 (doDecodePm 回写前校验,
 *  换头像 (invalidate) / 切号 (reset) 后在途旧解码结果丢弃不写缓存) */
class PmInFlight {
  gen: number;
  promise: Promise<image.PixelMap | undefined>;
  constructor(gen: number, promise: Promise<image.PixelMap | undefined>) {
    this.gen = gen;
    this.promise = promise;
  }
}

/** R61 头像解码缓存命名空间 (chat/user 各一份, 见 pmSpace/userPmSpace): 键空间独立 + 各自
 *  LRU 上限/字节配额, 防 user.id 与会话 id 数值碰撞 (私聊 chat.id == user.id; 群成员 id
 *  亦可能等于某会话 id), 且换头像失效 / 切号清空只作用于本空间, 互不串清 */
class PmSpace {
  /** 头像解码缓存 (key → PixelMap; 近 LRU: 命中重插尾部) */
  cache: Map<string, image.PixelMap> = new Map();
  /** key → 解码字节 (w*h*4), 淘汰/失效时同步记账 */
  sizes: Map<string, number> = new Map();
  /** 在途解码去重 (key → 在途条目; 同 key 并发只解码一次; 条目带发起时代际,
   *  换头像后旧条目被跳过, 其结果由 doDecodePm 代际守卫丢弃) */
  inFlight: Map<string, PmInFlight> = new Map();
  /** 本空间累计解码字节 (配额记账) */
  bytes: number = 0;
}

export class AvatarLoader {
  private static instance: AvatarLoader;
  private cache: Map<string, string> = new Map();   // dialogId → 本地路径
  private loading: Set<string> = new Set();
  /** 负缓存 (确认无头像的会话, 防重复 getChat RPC) */
  private negative: Set<string> = new Set();
  /** 缓存代际 (dialogId → 代数): invalidate() 递增; 在途 ensureLoaded 回写前校验,
   *  防换头像瞬间旧下载迟到完成覆盖新路径 */
  private cacheGen: Map<string, number> = new Map();
  /** 缓存代际基线 (全局单调递增, 仅 reset 时 +1): 未登记 key 的代际以基线兜底,
   *  保证 reset 后新链代际严格大于任何在途旧链代际 (清空 cacheGen 会致 0==0 代际碰撞) */
  private cacheEpoch: number = 0;
  /** 退避重试去重 (key → 定时器句柄; 有值即"重试已排队", 同 key 只挂一个) */
  private retryTimers: Map<string, number> = new Map();
  /** 退避重试已触发次数 (key → 已重试次数; 2s/4s/8s/16s/30s 各一次, 成功/确认无照片/用尽后清除) */
  private retryCount: Map<string, number> = new Map();
  /** 退避重试延迟序列 (ms): 2s/4s/8s/16s/30s */
  private static readonly RETRY_DELAYS_MS: number[] = [2000, 4000, 8000, 16000, 30000];
  /** 批量 getUser 并发数 (batchEnsureUsers; 对齐 ContactsLoader 16 并发分批 idiom, 防 RPC 风暴) */
  private static readonly USER_BATCH_CONCURRENCY: number = 16;
  /** 用户头像缓存 (群聊发送者按 user id 键控, 与 chat 缓存独立, 独立 LRU 上限) */
  private userCache: Map<string, string> = new Map();
  /** 用户显示名缓存 (userId → 显示名; batchEnsureUsers 的 getUser 结果顺带写入,
   *  供 UI 免二次 getUser 取名字; 与头像缓存同账号维度, reset 一并清空防串号;
   *  invalidateUser 换头像/改名时失效 (删条目 + userGen 代际), 防旧名永久残留) */
  private userNameCache: Map<string, string> = new Map();
  /** 用户头像下载去重 (同一 uid 并发只发一次 RPC) */
  private userLoading: Set<string> = new Set();
  /** 确认无头像的用户 (负缓存, 防重复 getUser RPC) */
  private userNegative: Set<string> = new Set();
  /** 用户头像缓存代际 (userId → 代数): invalidateUser/reset 递增; 在途 ensureUserAvatar 回写前校验,
   *  防切号后旧账号头像迟到回写串号 (与 chat 链 cacheGen 同模式) */
  private userGen: Map<string, number> = new Map();
  /** 用户头像退避重试去重 (userId → 定时器句柄; 与 chat 链 retryTimers 独立命名空间, 防 userId/dialogId 串台) */
  private userRetryTimers: Map<string, number> = new Map();
  /** 用户头像退避重试已触发次数 (userId → 次数; 2s/4s/8s/16s/30s 各一次, 成功/确认无头像/用尽后清除) */
  private userRetryCount: Map<string, number> = new Map();
  /** 视频头像缓存代际 (userId → 代数): invalidateUserVideo/reset 递增 */
  private videoGen: Map<string, number> = new Map();
  /** 视频头像退避重试去重 (userId → 定时器句柄; 独立命名空间) */
  private videoRetryTimers: Map<string, number> = new Map();
  /** 视频头像退避重试已触发次数 (userId → 次数) */
  private videoRetryCount: Map<string, number> = new Map();
  /** 缓存上限 (LRU 近似: Map 插入序淘汰) */
  private static readonly MAX_CACHE: number = 300;
  /** 代际 Map 容量上限 (R53 Y16: cacheGen/userGen/videoGen 原无界 — 条目 = 历史失效过的 key 数,
   *  长会话累积; 与路径缓存上限同量级) */
  private static readonly MAX_GEN_CACHE: number = 300;

  // ==================== R61 头像 PixelMap 解码缓存 (设计文档 §10.5) ====================
  // 背景: PCAvatar 每帧按路径 Image(sourceSize) 重新解码磁盘 — 会话列表滚动持续解码,
  // "慢"的最大来源。本缓存 id → PixelMap (小图档), 命中直接渲染不碰磁盘;
  // chat/user 双命名空间 (pmSpace/userPmSpace, 见 PmSpace): 防 user.id 与会话 id 数值碰撞
  // (私聊 chat.id == user.id; 群成员 id 亦可能等于某会话 id)。读取按 isUserKey 路由,
  // 失效 (invalidate/invalidateUser) 各自双命名空间同清: 私聊 id 的双归属与路由翻转
  // (登记前走 pmSpace / 登记后走 userPmSpace) 下均不残留旧像素, 且群 id 恒负必 miss 零开销。
  /** 头像解码缓存 (chat 链命名空间: dialogId → PixelMap; 近 LRU: 命中重插尾部) */
  private pmSpace: PmSpace = new PmSpace();
  /** 用户头像解码缓存 (user 链命名空间: userId → PixelMap; 与 chat 链独立 LRU/配额,
   *  防 user.id 与会话 id 数值碰撞; invalidateUser 换头像时同步失效 —
   *  群聊发送者头像必须精确作废; chat 链 invalidate 亦同清本空间 (私聊 chat.id == user.id
   *  双归属, 见 invalidate 注释), 两失效入口各自闭环) */
  private userPmSpace: PmSpace = new PmSpace();
  /** 上限: 300 项 / 20MB 字节预算 (64~128px 小图, 会话列表全量可覆盖;
   *  预算须容下 300 张 128px 档 (300×128×128×4≈19.2MB), 否则字节配额先淘汰 →
   *  实际远不足 300 项, 滚动回卷即重解码 — 契约「约 300 张 64–128px」) */
  private static readonly PM_MAX_ENTRIES: number = 300;
  private static readonly PM_MAX_BYTES: number = 20 * 1024 * 1024;

  static getInstance(): AvatarLoader {
    if (!AvatarLoader.instance) {
      AvatarLoader.instance = new AvatarLoader();
    }
    return AvatarLoader.instance;
  }

  /** 头像 PixelMap 查询 (命中重插尾部, 近 LRU; 未缓存返回 undefined)。
   *  键空间按「用户链是否登记过该 id」路由 (与 ensurePm 同判定): 用户 id → userPmSpace
   *  独立命名空间 (防与 chat id 数值碰撞, 且 invalidateUser 换头像能精确失效); 其余 → pmSpace (chat 链) */
  getPm(id: number): image.PixelMap | undefined {
    const key = String(id);
    const space = this.isUserKey(key) ? this.userPmSpace : this.pmSpace;
    const pm = space.cache.get(key);
    if (pm !== undefined) {
      space.cache.delete(key);
      space.cache.set(key, pm);
    }
    return pm;
  }

  /** 头像解码缓存入口 (未命中异步解码, 在途共享; 失败不缓存, 调用方降级路径占位) */
  async ensurePm(id: number, path: string, sizePx: number): Promise<image.PixelMap | undefined> {
    const cached = this.getPm(id);
    if (cached !== undefined) return cached;
    const key = String(id);
    // 路由 (与 getPm 同判定): 用户链登记过的 id → userPmSpace (代际守卫 userGen);
    // 其余 → pmSpace (chat 链, 代际守卫 cacheGen) — 防 user.id 与 chat id 数值碰撞
    const user = this.isUserKey(key);
    const space = user ? this.userPmSpace : this.pmSpace;
    const genMap = user ? this.userGen : this.cacheGen;
    const gen = genMap.get(key) ?? this.cacheEpoch;   // 代际快照 (对齐路径链): 换头像/reset 后在途旧解码作废
    const inflight = space.inFlight.get(key);
    // 在途解码仅当同代际才共享: 换头像后旧解码仍在途, 新 ensurePm 必须发起新解码
    // (旧解码结果由 doDecodePm 代际守卫丢弃, 不回写缓存)
    if (inflight !== undefined && inflight.gen === gen) return inflight.promise;
    const promise = this.doDecodePm(space, genMap, key, path, sizePx, gen);
    space.inFlight.set(key, new PmInFlight(gen, promise));
    promise.finally(() => {
      const cur = space.inFlight.get(key);
      if (cur !== undefined && cur.promise === promise) {
        space.inFlight.delete(key);
      }
    });
    return promise;
  }

  /** 实际解码: desiredSize = 2x 显示尺寸 (小图档, 清晰且省内存); 在途由 ensurePm 去重。
   *  space/genMap 由调用方按链注入 (chat: pmSpace/cacheGen; user: userPmSpace/userGen) */
  private async doDecodePm(space: PmSpace, genMap: Map<string, number>, key: string,
      path: string, sizePx: number, gen: number): Promise<image.PixelMap | undefined> {
    let src: image.ImageSource | undefined = undefined;
    try {
      // 官方语义: createImageSource 按路径创建解码源 (用后必须 release)
      src = image.createImageSource(path);
      const pm = await src.createPixelMap({
        desiredSize: { width: sizePx, height: sizePx },
      });
      if (pm === undefined) return undefined;
      // 代际守卫 (对齐路径链 cacheGen/userGen 模式): 解码期间换头像 (invalidate/invalidateUser) / 切号 (reset) →
      // 旧头像解码结果不得入缓存, 否则失效后旧像素迟到回写, 新头像渲染被旧图覆盖 (photo 版本变必失效);
      // release 归还内存, 返回 undefined 由调用方走占位/下次重解码
      if ((genMap.get(key) ?? this.cacheEpoch) !== gen) {
        pm.release().catch(() => {});
        return undefined;
      }
      this.putPm(space, key, pm);
      return pm;
    } catch (e) {
      return undefined;   // 解码失败不缓存 (文件失效/格式不支持 → 首字母占位兜底)
    } finally {
      if (src !== undefined) {
        try { await src.release(); } catch (e2) { /* 忽略释放失败 */ }
      }
    }
  }

  /** 写入缓存并按上限/配额淘汰最旧 (淘汰项 release 归还内存; 记账同步; 各命名空间独立) */
  private putPm(space: PmSpace, key: string, pm: image.PixelMap): void {
    let bytes: number = 0;
    try {
      const info = pm.getImageInfoSync();
      bytes = (info.size.width * info.size.height) * 4;
    } catch (e) {
      bytes = 0;
    }
    if (space.cache.has(key)) {
      // 覆盖: 先移除旧项并撤销记账
      const old = space.cache.get(key);
      space.cache.delete(key);
      const oldBytes = space.sizes.get(key) ?? 0;
      space.sizes.delete(key);
      space.bytes -= oldBytes;
      if (old !== undefined) { old.release().catch(() => {}); }
    }
    while (space.cache.size >= AvatarLoader.PM_MAX_ENTRIES || space.bytes + bytes > AvatarLoader.PM_MAX_BYTES) {
      const firstKey = space.cache.keys().next();
      if (firstKey.done) break;
      const old = space.cache.get(firstKey.value);
      space.cache.delete(firstKey.value);
      const oldBytes = space.sizes.get(firstKey.value) ?? 0;
      space.sizes.delete(firstKey.value);
      space.bytes -= oldBytes;
      if (old !== undefined) { old.release().catch(() => {}); }
    }
    if (space.bytes < 0) space.bytes = 0;
    space.cache.set(key, pm);
    space.sizes.set(key, bytes);
    space.bytes += bytes;
  }

  /** 清空命名空间内单个 key 的 PixelMap (换头像失效用; release 归还内存, 记账同步) */
  private clearPmKey(space: PmSpace, key: string): void {
    const pm = space.cache.get(key);
    if (pm !== undefined) {
      space.cache.delete(key);
      const oldBytes = space.sizes.get(key) ?? 0;
      space.sizes.delete(key);
      space.bytes -= oldBytes;
      if (space.bytes < 0) space.bytes = 0;
      pm.release().catch(() => {});
    }
  }

  /** 清空整个命名空间 (切号 reset 用; 批量 release 归还解码内存; 在途解码由代际守卫丢弃) */
  private clearPmSpace(space: PmSpace): void {
    space.cache.forEach((pm: image.PixelMap) => {
      pm.release().catch(() => {});
    });
    space.cache.clear();
    space.sizes.clear();
    space.inFlight.clear();
    space.bytes = 0;
  }

  /** 键归属判定: 用户链 (ensureUserAvatar / batchEnsureUsers / 视频头像链) 任一登记处命中
   *  即视为用户 id, PixelMap 解码缓存走 userPmSpace — 私聊 chat.id == user.id (两链同图,
   *  归属一致无害); 跨链不同图的 id 数值重合属理论碰撞, 以用户链登记为准,
   *  用户链从未登记的 id 恒走 chat 命名空间 (与改前行为一致, 无回归) */
  private isUserKey(key: string): boolean {
    return this.userCache.has(key) || this.userLoading.has(key) || this.userNegative.has(key)
      || this.userGen.has(key) || this.userRetryTimers.has(key) || this.userRetryCount.has(key)
      || this.userNameCache.has(key)
      || this.videoCache.has(key) || this.videoLoading.has(key) || this.videoNegative.has(key)
      || this.videoGen.has(key) || this.videoRetryTimers.has(key) || this.videoRetryCount.has(key);
  }

  /** user 链登记判定 (invalidate 交叉失效用): isUserKey 基础上补 userPmSpace 解码空间 —
   *  userGen 条目可能被 LRU 淘汰而解码条目仍在, 路由翻转前失效须覆盖;
   *  群 id 恒负不可能登记用户链, 判定零开销 */
  private isUserChainKey(key: string): boolean {
    return this.isUserKey(key) || this.userPmSpace.cache.has(key) || this.userPmSpace.inFlight.has(key);
  }

  /** chat 链登记判定 (invalidateUser 交叉失效用): chat 链路径/负缓存/去重/代际/解码空间任一登记即 true;
   *  userId 与 dialogId 数值碰撞仅私聊 (chat.id == user.id, 即该用户自己的会话),
   *  群/频道 id 恒负必不命中, 零误伤 */
  private isChatKey(key: string): boolean {
    return this.cache.has(key) || this.loading.has(key) || this.negative.has(key)
      || this.cacheGen.has(key) || this.retryTimers.has(key) || this.retryCount.has(key)
      || this.pmSpace.cache.has(key) || this.pmSpace.inFlight.has(key);
  }

  /** 同步查询 (UI 绑定), 未就绪返回空串 */
  getLocalPath(dialogId: number): string {
    return this.cache.get(String(dialogId)) ?? '';
  }

  /** 缓存命中 (路径已校验有效); 供调用方判断"已回填且可用"跳过重复触发 */
  hasLocal(dialogId: number): boolean {
    return this.cache.has(String(dialogId));
  }

  /** 失效缓存 (updateChatPhoto 时调用);
   *  若该 key 已有排队的退避重试则保持 (不取消): 重试会重新 getChat 解析新头像并下载,
   *  取消反而可能漏掉一次恢复机会 → retryTimers/retryCount 保持原样 */
  invalidate(dialogId: number): void {
    this.cache.delete(String(dialogId));
    this.negative.delete(String(dialogId));   // 换头像后负缓存失效
    // R61: 换头像同步失效解码缓存 — 主清 chat 链命名空间, 并同清用户命名空间:
    // 私聊 chat.id == user.id, 该 id 一旦登记用户链 (isUserKey), getPm/ensurePm 实际
    // 从 userPmSpace 命中, 只清 pmSpace 会残留旧头像 PixelMap 继续渲染 (换自定义头像/
    // 删头像的 updateChatPhoto 不伴随 updateUser, 无 invalidateUser 兜底);
    // 群 id 恒负不可能登记用户链, userPmSpace 必 miss, 双清零开销;
    // invalidateUser 另有同款双清, 两失效入口各自闭环
    this.clearPmKey(this.pmSpace, String(dialogId));
    this.clearPmKey(this.userPmSpace, String(dialogId));
    // 换头像瞬间在途的旧下载完成后会 putCache 回写旧路径 → 同时移除 loading,
    // 让新头像的 ensureLoaded 立即重新发起 (新下载完成后覆盖旧路径)
    this.loading.delete(String(dialogId));
    // 代际递增: 作废在途旧链, 其迟到完成的下载不得回写缓存/photoUrl (防旧路径覆盖新路径)
    this.putGen(this.cacheGen, this.loading, String(dialogId),
      (this.cacheGen.get(String(dialogId)) ?? this.cacheEpoch) + 1);
    // R66: user 链交叉失效 (私聊 chat.id == user.id 双归属, 见 isUserChainKey) —
    // 此前仅清两命名空间 PixelMap 条目, user 链路径缓存/负缓存/代际未动: 已登记用户链的
    // id (群聊发送者/故事查看者头像) 在 updateChatPhoto 单独到来时, userPmSpace 在途解码
    // 同代际被 ensurePm 共享/doDecodePm 守卫放行回写旧像素, userCache 旧路径与 userNegative
    // 负缓存仍被读取 → 换头像旧像素残留; 未登记的 id 判定为 false, 交叉失效零开销
    if (this.isUserChainKey(String(dialogId))) {
      this.userCache.delete(String(dialogId));
      this.userNegative.delete(String(dialogId));
      this.userLoading.delete(String(dialogId));
      this.putGen(this.userGen, this.userLoading, String(dialogId),
        (this.userGen.get(String(dialogId)) ?? this.cacheEpoch) + 1);
    }
  }

  /** 清空全部缓存 (多账号切换时调用: 不同账号的会话 id 相同但头像不同) */
  reset(): void {
    this.cache.clear();
    this.loading.clear();
    this.negative.clear();
    // 代际保持递增单调而非清零: 清零后未登记 key 的新旧链代际同取 0 (0==0 碰撞),
    // 在途旧链 finally 会误删新链 loading、各回写点误判"仍当前" → 旧账号数据串写新账号;
    // 逐 key +1 并推进基线, 保证 reset 后任何新链代际 > 任何在途旧链代际
    this.cacheGen.forEach((v: number, k: string) => this.cacheGen.set(k, v + 1));
    this.cacheEpoch++;
    // 退避重试同属账号维度: 取消在途定时器并清空计数, 防跨账号串台误触发
    this.retryTimers.forEach((timer: number) => clearTimeout(timer));
    this.retryTimers.clear();
    this.retryCount.clear();
    // 用户/视频头像退避重试同属账号维度: 取消在途定时器, 防旧账号重试在新账号下误触发
    this.userRetryTimers.forEach((timer: number) => clearTimeout(timer));
    this.userRetryTimers.clear();
    this.userRetryCount.clear();
    this.videoRetryTimers.forEach((timer: number) => clearTimeout(timer));
    this.videoRetryTimers.clear();
    this.videoRetryCount.clear();
    // 用户头像/显示名缓存同属账号维度, 一并清空 (代际保持递增单调, 防旧链迟到回写串号)
    this.userCache.clear();
    this.userLoading.clear();
    this.userNegative.clear();
    this.userNameCache.clear();   // 显示名与头像同账号维度: 漏清会串号 (新账号同 userId 命中旧账号名字)
    this.userGen.forEach((v: number, k: string) => this.userGen.set(k, v + 1));
    // 视频头像缓存同属账号维度: 漏清会串号 (新账号同 userId 命中旧账号视频头像路径/负缓存)
    this.videoCache.clear();
    this.videoLoading.clear();
    this.videoNegative.clear();
    this.videoGen.forEach((v: number, k: string) => this.videoGen.set(k, v + 1));
    // R61: PixelMap 解码缓存同属账号维度 (dialogId/userId 跨账号同号, 漏清会串显旧账号头像);
    // chat/user 两命名空间各自批量 release 归还解码内存 (在途解码由代际守卫丢弃)
    this.clearPmSpace(this.pmSpace);
    this.clearPmSpace(this.userPmSpace);
  }

  /** 写入缓存并按各链 LRU 上限淘汰最早项 (chat 300 / user 300 / video 100, 每链独立淘汰) */
  private putCache(map: Map<string, string>, key: string, path: string,
    limit: number = AvatarLoader.MAX_CACHE): void {
    if (map.size >= limit && !map.has(key)) {
      const firstKey = map.keys().next();
      if (!firstKey.done) {
        map.delete(firstKey.value);
      }
    }
    map.set(key, path);
  }

  /** 代际 Map 有界写入 (R53 Y16, LRU 近似: Map 插入序淘汰): 超上限时淘汰不在途的最旧 key。
   *  仅可淘汰 loading 集合外的 key — 在途链持有代际快照, 淘汰会改变其有效代际判定
   *  (旧链可能误判当前回写旧路径 / 当前链误判过期丢弃新结果); 全部在途时跳过淘汰
   *  (软上限: 在途链数远小于上限, 不构成持续越界) */
  private putGen(map: Map<string, number>, loading: Set<string>, key: string, value: number): void {
    if (map.size >= AvatarLoader.MAX_GEN_CACHE && !map.has(key)) {
      const it = map.keys();
      let r = it.next();
      while (!r.done && loading.has(r.value)) {
        r = it.next();
      }
      if (!r.done) {
        map.delete(r.value);
      }
    }
    map.set(key, value);
  }

  /** 确保头像已下载, 返回本地路径 (尽力而为, 失败返回空串) */
  async ensureLoaded(dialogId: number): Promise<string> {
    const key = String(dialogId);
    const gen = this.cacheGen.get(key) ?? this.cacheEpoch;   // 代际快照: invalidate 后本链过期, 各回写点前校验
    const cached = this.cache.get(key);
    if (cached !== undefined) {
      // 缓存命中校验: 沙箱清理/应用升级后 TDLib 旧路径失效 (Image 失败回退首字母 → 头像永不恢复);
      // 校验失败删缓存, 走下方重新下载
      try {
        await fs.access(cached);   // fs.access: 校验路径存在且可访问 (官方语义: 存在 resolve, 不存在/无权限 reject)
        if ((this.cacheGen.get(key) ?? this.cacheEpoch) !== gen) return '';   // 已失效: 旧缓存不回传
        this.retryCount.delete(key);   // 命中即成功: 终止该 key 的重试链
        return cached;
      } catch (e) {
        if ((this.cacheGen.get(key) ?? this.cacheEpoch) !== gen) return '';   // 过期链不得动新缓存
        L.warn('Avatar.cache-stale id=%{public}d path=%{public}s', dialogId, cached);
        this.cache.delete(key);
      }
    }
    if (this.negative.has(key)) return '';   // 已知无头像, 不再发 RPC
    if (this.loading.has(key)) return '';
    this.loading.add(key);
    try {
      const dlg = Dialogs.getInstance().getById(dialogId);
      if (dlg === undefined) return '';
      // 已有本地路径: 校验文件真实存在 (应用升级/沙箱清理后 TDLib 数据库里的旧路径
      // 会失效, Image 加载失败回退首字母 → 头像永不恢复; 校验失败清空并重新下载)
      if (dlg.photoUrl.length > 0) {
        try {
          await fs.access(dlg.photoUrl);   // 同 ensureLoaded 缓存校验: TDLib 旧路径失效判定 (官方语义见上)
          if ((this.cacheGen.get(key) ?? this.cacheEpoch) !== gen) return '';   // 已失效: 不回填新缓存
          this.putCache(this.cache, key, dlg.photoUrl);
          this.retryCount.delete(key);
          return dlg.photoUrl;
        } catch (e) {
          if ((this.cacheGen.get(key) ?? this.cacheEpoch) !== gen) return '';   // 过期链不得清空新头像路径
          L.warn('Avatar.stale id=%{public}d path=%{public}s', dialogId, dlg.photoUrl);
          dlg.photoUrl = '';
          this.negative.delete(key);
        }
      }
      // 主动下载: 优先用映射时带出的 file.id, 否则 getChat 拉取;
      // 一次 getChat 同时判定"确认无照片", 复用响应避免二次 RPC
      const res = await this.resolvePhotoFileId(dialogId, dlg.__tdPhotoFileId ?? 0);
      L.info('Avatar.resolve id=%{public}d fileId=%{public}d', dialogId, res.fileId);
      if (res.fileId > 0) {
        let path = '';
        try {
          path = await MediaStore.getInstance().download(res.fileId, 2);
        } catch (e) {
          // 有照片但下载失败/超时 (弱网): 不写负缓存, 指数退避自动重试 (2s/4s/8s/16s/30s 各一次)
          L.warn('Avatar.dl-fail id=%{public}d fileId=%{public}d err=%{public}s',
            dialogId, res.fileId, JSON.stringify(e));
          this.scheduleRetry(dialogId);
          return '';
        }
        L.info('Avatar.done id=%{public}d fileId=%{public}d len=%{public}d',
          dialogId, res.fileId, path.length);
        if (path.length > 0) {
          // 代际守卫: invalidate 后本链已过期, 迟到完成的旧头像不得覆盖新路径 (核心修复点)
          if ((this.cacheGen.get(key) ?? this.cacheEpoch) !== gen) return '';
          dlg.photoUrl = path;
          this.putCache(this.cache, key, path);
          this.retryCount.delete(key);   // 下载成功: 终止该 key 的重试链
          return path;
        }
        // 下载返回空路径 (异常): 同样按失败退避重试
        this.scheduleRetry(dialogId);
        return '';
      }
      // 仅当确认会话确实无照片 (getChat 成功且 photo 字段缺失) 才负缓存;
      // getChat 网络失败 (confirmedNoPhoto=false) → 不写负缓存, 指数退避重试,
      // 防弱网下头像永久停在首字母
      if (res.confirmedNoPhoto) {
        if ((this.cacheGen.get(key) ?? this.cacheEpoch) !== gen) return '';   // 过期链不得写负缓存
        this.negative.add(key);
        this.retryCount.delete(key);   // 确认无照片: 终止该 key 的重试链
      } else {
        this.scheduleRetry(dialogId);
      }
      return '';
    } catch (e) {
      L.warn('Avatar.fail id=%{public}d err=%{public}s', dialogId, JSON.stringify(e));
      return '';
    } finally {
      // 代际守卫: 仅当前代清理 loading, 防过期链误删新链的下载去重 (并发重复下载)
      if ((this.cacheGen.get(key) ?? this.cacheEpoch) === gen) {
        this.loading.delete(key);
      }
    }
  }

  /** 失败自动重试调度: 指数退避 (2s/4s/8s/16s/30s 各一次), 成功或确认无照片由 ensureLoaded 终止。
   *  全局去重 (retryTimers 有值即已排队): 滚动/多组件高频触发不产生重试风暴。 */
  private scheduleRetry(dialogId: number): void {
    const key = String(dialogId);
    if (this.retryTimers.has(key)) return;   // 已排队, 不重复挂
    const attempt = (this.retryCount.get(key) ?? 0) + 1;
    if (attempt > AvatarLoader.RETRY_DELAYS_MS.length) {
      this.retryCount.delete(key);   // 五档退避用尽: 停止本链, 下次滚动/失效触发可重新起链
      return;
    }
    this.retryCount.set(key, attempt);
    const delay = AvatarLoader.RETRY_DELAYS_MS[attempt - 1];
    L.info('Avatar.retry id=%{public}d attempt=%{public}d delay=%{public}d',
      dialogId, attempt, delay);
    const timer = setTimeout(() => {
      this.retryTimers.delete(key);
      // 重试走完整链路 (失败会经 scheduleRetry 续链, 成功/确认无照片在 ensureLoaded 内终止)
      this.ensureLoaded(dialogId).catch((e: Object) => {
        L.warn('Avatar.retry-err id=%{public}d err=%{public}s', dialogId, JSON.stringify(e));
      });
    }, delay) as number;
    this.retryTimers.set(key, timer);
  }

  /** 失败自动重试调度 (用户/视频头像链): 指数退避 (2s/4s/8s/16s/30s 各一次), 成功或确认无头像由链路终止。
   *  全局去重 (timerMap 有值即已排队): 滚动/多组件高频触发不产生重试风暴。
   *  各链独立 timerMap/countMap 命名空间, 防 userId 与 chat 链 dialogId 数值碰撞串台。 */
  private scheduleChainRetry(timerMap: Map<string, number>, countMap: Map<string, number>,
      id: number, tag: string, retry: () => void): void {
    const key = String(id);
    if (timerMap.has(key)) return;   // 已排队, 不重复挂
    const attempt = (countMap.get(key) ?? 0) + 1;
    if (attempt > AvatarLoader.RETRY_DELAYS_MS.length) {
      countMap.delete(key);   // 五档退避用尽: 停止本链, 下次滚动/失效触发可重新起链
      return;
    }
    countMap.set(key, attempt);
    const delay = AvatarLoader.RETRY_DELAYS_MS[attempt - 1];
    L.info('Avatar.%{public}s-retry id=%{public}d attempt=%{public}d delay=%{public}d',
      tag, id, attempt, delay);
    const timer = setTimeout(() => {
      timerMap.delete(key);
      // 重试走完整链路 (失败会经 scheduleUserRetry/scheduleVideoRetry 续链, 成功/确认无头像在链路内终止)
      retry();
    }, delay) as number;
    timerMap.set(key, timer);
  }

  /** 用户头像链退避重试: 复用 scheduleChainRetry (userRetryTimers/userRetryCount 命名空间) */
  private scheduleUserRetry(userId: number): void {
    this.scheduleChainRetry(this.userRetryTimers, this.userRetryCount, userId, 'user', () => {
      this.ensureUserAvatar(userId, '').catch((e: Object) => {
        L.warn('Avatar.user-retry-err id=%{public}d err=%{public}s', userId, JSON.stringify(e));
      });
    });
  }

  /** 视频头像链退避重试: 复用 scheduleChainRetry (videoRetryTimers/videoRetryCount 命名空间) */
  private scheduleVideoRetry(userId: number): void {
    this.scheduleChainRetry(this.videoRetryTimers, this.videoRetryCount, userId, 'video', () => {
      this.ensureUserVideoAvatar(userId).catch((e: Object) => {
        L.warn('Avatar.video-retry-err id=%{public}d err=%{public}s', userId, JSON.stringify(e));
      });
    });
  }

  /** 解析会话头像 fileId: 一次 getChat 同时给出 fileId 与"确认无照片"结论,
   *  供 ensureLoaded 复用 (替代原 hasNoPhoto 的第二次 getChat RPC) */
  private async resolvePhotoFileId(dialogId: number, knownId: number): Promise<AvatarPhotoResolveResult> {
    const result = new AvatarPhotoResolveResult();
    if (knownId > 0) {
      result.fileId = knownId;
      return result;
    }
    try {
      const chat = await TDLibService.getInstance().getChat(dialogId);
      const photo = chat['photo'] as Record<string, Object> | undefined;
      const small = photo ? (photo['small'] as Record<string, Object> | undefined) : undefined;
      const id = small ? (small['id'] as number) : 0;
      // 解析成功后回写 fileId (下载失败时下次跳过 getChat 直接重试下载)
      if (id > 0) {
        const dlg = Dialogs.getInstance().getById(dialogId);
        if (dlg) dlg.__tdPhotoFileId = id;
      } else {
        result.confirmedNoPhoto = true;   // getChat 成功但 photo/small 缺失 → 确认无照片
      }
      result.fileId = id > 0 ? id : 0;
    } catch (e) {
      // getChat 网络失败: 保持 confirmedNoPhoto=false (不可下结论), 由调用方退避重试
    }
    return result;
  }

  // ==================== 用户头像 (群聊发送者, 按 user id 键控) ====================
  // 复用 chat 头像的下载/缓存模式 (getUser → photo.small → download), 缓存独立 Map。
  // name 为调用方传入的显示名, 供 UI 未就绪时的首字母占位使用 (本层仅管理路径)。

  /** 同步查询用户头像 (群聊发送者), 未就绪返回空串 → UI 显示首字母占位 */
  getUserAvatarPath(userId: number, name: string): string {
    return this.userCache.get(String(userId)) ?? '';
  }

  /** 失效用户头像缓存 (updateUser 换头像时调用: 清路径/负缓存/下载去重 + 解码 PixelMap
   *  + 显示名缓存; 在途旧下载完成后会 putCache 回写旧路径 → 同时移除 loading,
   *  让新头像立即重新发起) */
  invalidateUser(userId: number): void {
    const key = String(userId);
    this.userCache.delete(key);
    this.userNegative.delete(key);
    this.userLoading.delete(key);
    // 显示名缓存同属用户链失效域: 换头像/改名伴随 updateUser → invalidateUser, 只清头像
    // 不清名字则 batchEnsureUsers 命中旧 userNameCache 永久显示旧名; 删条目后下次批量
    // 解析自然 miss 走 getUser 重解析拿新名 (与 reset 清空同账号维度对齐)
    this.userNameCache.delete(key);
    // R61: 换头像同步失效用户解码缓存 — 主清 userPmSpace, 并同清 chat 链命名空间:
    // 私聊 chat.id == user.id, 该 id 未登记用户链时 (isUserKey false) getPm/ensurePm
    // 走 pmSpace, 只清 userPmSpace 会残留旧头像 PixelMap (群成员头像仅用户链登记,
    // 此场景 pmSpace 必无该 key, 双清无副作用); invalidate 另有同款双清,
    // 两失效入口各自闭环
    this.clearPmKey(this.userPmSpace, key);
    this.clearPmKey(this.pmSpace, key);
    // 代际递增: 作废在途旧链 (迟到完成不得回写缓存/误删新链 loading)
    this.putGen(this.userGen, this.userLoading, key, (this.userGen.get(key) ?? this.cacheEpoch) + 1);
    // R66: chat 链交叉失效 (私聊 chat.id == user.id) — updateUser 先到/单独到来时,
    // 会话列表私聊行 cache 旧路径与 negative 负缓存仍被读取, pmSpace 在途解码不受
    // userGen 递增保护 → 换头像旧像素残留; chat 链登记过才动 (userId 与 dialogId 数值
    // 碰撞仅私聊本人会话, 群/频道 id 恒负必不命中, 零误伤)
    if (this.isChatKey(key)) {
      this.cache.delete(key);
      this.negative.delete(key);
      this.loading.delete(key);
      this.putGen(this.cacheGen, this.loading, key,
        (this.cacheGen.get(key) ?? this.cacheEpoch) + 1);
    }
  }

  /** 确保用户头像已下载, 返回本地路径 (尽力而为, 失败返回空串; 已下载路径/负缓存/去重均复用 chat 模式;
   *  失败自动指数退避重试 2s/4s/8s/16s/30s, 对齐 chat 链) */
  async ensureUserAvatar(userId: number, name: string): Promise<string> {
    const key = String(userId);
    const gen = this.userGen.get(key) ?? this.cacheEpoch;   // 代际快照: invalidateUser/reset 后本链过期
    const cached = this.userCache.get(key);
    if (cached !== undefined) {
      // 缓存命中校验 (对齐 chat 链): 沙箱清理/应用升级后 TDLib 旧路径失效,
      // Image 失败回退首字母 → 头像永不恢复; 校验失败删缓存, 走下方重新下载
      try {
        await fs.access(cached);   // fs.access: 校验路径存在且可访问 (官方语义: 存在 resolve, 不存在/无权限 reject)
        if ((this.userGen.get(key) ?? this.cacheEpoch) !== gen) return '';   // 已失效: 旧缓存不回传
        this.userRetryCount.delete(key);   // 命中即成功: 终止该 key 的重试链
        return cached;
      } catch (e) {
        if ((this.userGen.get(key) ?? this.cacheEpoch) !== gen) return '';   // 过期链不得动新缓存
        L.warn('Avatar.user-cache-stale id=%{public}d path=%{public}s', userId, cached);
        this.userCache.delete(key);
      }
    }
    if (this.userNegative.has(key)) return '';   // 已知无头像, 不再发 RPC
    if (this.userLoading.has(key)) return '';
    this.userLoading.add(key);
    try {
      const u = await TDLibService.getInstance().getUser(userId);
      if ((this.userGen.get(key) ?? this.cacheEpoch) !== gen) return '';   // 已失效: 不回写
      const photo = u['photo'] as Record<string, Object> | undefined;
      if (!photo) {
        if ((this.userGen.get(key) ?? this.cacheEpoch) !== gen) return '';
        this.userNegative.add(key);
        this.userRetryCount.delete(key);   // 确认无头像: 终止该 key 的重试链
        return '';
      }
      const small = photo['small'] as Record<string, Object> | undefined;
      if (!small) {
        if ((this.userGen.get(key) ?? this.cacheEpoch) !== gen) return '';
        this.userNegative.add(key);
        this.userRetryCount.delete(key);   // 确认无头像: 终止该 key 的重试链
        return '';
      }
      // 已有本地路径 (此前下载过, getUser 回带 file.local.path)
      const local = small['local'] as Record<string, Object> | undefined;
      const localPath = local ? (local['path'] as string) ?? '' : '';
      if (localPath.length > 0) {
        if ((this.userGen.get(key) ?? this.cacheEpoch) !== gen) return '';
        this.putCache(this.userCache, key, localPath);
        this.userRetryCount.delete(key);   // 成功: 终止该 key 的重试链
        return localPath;
      }
      // 主动下载: 头像小图, 与 chat 头像同优先级
      const fileId = small['id'] as number;
      if (fileId > 0) {
        let path = '';
        try {
          path = await MediaStore.getInstance().download(fileId, 2);
        } catch (e) {
          // 有照片但下载失败/超时 (弱网): 不写负缓存, 指数退避自动重试 (对齐 chat 链)
          if ((this.userGen.get(key) ?? this.cacheEpoch) !== gen) return '';   // 过期链不续重试
          L.warn('Avatar.user-dl-fail id=%{public}d fileId=%{public}d err=%{public}s',
            userId, fileId, JSON.stringify(e));
          this.scheduleUserRetry(userId);
          return '';
        }
        if ((this.userGen.get(key) ?? this.cacheEpoch) !== gen) return '';   // 下载期间失效: 不回写
        if (path.length > 0) {
          this.putCache(this.userCache, key, path);
          this.userRetryCount.delete(key);   // 下载成功: 终止该 key 的重试链
          return path;
        }
        // 下载返回空路径 (异常): 同样按失败退避重试
        this.scheduleUserRetry(userId);
        return '';
      }
      // 有 photo 但拿不到文件 id (异常数据): 不写负缓存也不重试 (数据异常非瞬时故障, 下次滚动自然重试)
      return '';
    } catch (e) {
      // getUser 网络失败: 不写负缓存, 指数退避自动重试 (防弱网下头像永久停在首字母)
      if ((this.userGen.get(key) ?? this.cacheEpoch) !== gen) return '';   // 过期链不续重试
      L.warn('Avatar.user-fail id=%{public}d err=%{public}s', userId, JSON.stringify(e));
      this.scheduleUserRetry(userId);
      return '';
    } finally {
      // 仅当仍是最新代际才清 loading (旧链不得误删新链的去重标记 → 防重复 RPC)
      if ((this.userGen.get(key) ?? this.cacheEpoch) === gen) {
        this.userLoading.delete(key);
      }
    }
  }

  // ==================== 用户头像批量解析 (fix-04 扩展点: 列表场景一次 getUser 合并名字+头像) ====================
  // 背景: StoryViewersPanel 每行原为 getUser(名字) + ensureUserAvatar(内部缓存 miss 再 getUser) 最多
  // 双 RPC; 批量方法并发 getUser 一次 (16/批, 对齐 ContactsLoader idiom), 结果同时回填显示名与头像,
  // 单用户至多 getUser 一次 + download 一次。ensureUserAvatar/getUserAvatarPath 等既有方法不变。

  /** 用户头像链批量共用: getUser 成功后的照片解析 + 下载回填
   *  (photo.small → local.path / MediaStore.download), 与 ensureUserAvatar 的
   *  getUser 之后逻辑逐项一致 (负缓存/代际守卫/指数退避/异常数据兜底);
   *  u 为已取回的用户对象, gen 为调用方代际快照 (须在 getUser 前取) */
  private async applyUserAvatar(userId: number, u: Record<string, Object>, gen: number): Promise<string> {
    const key = String(userId);
    const photo = u['photo'] as Record<string, Object> | undefined;
    if (!photo) {
      if ((this.userGen.get(key) ?? this.cacheEpoch) !== gen) return '';
      this.userNegative.add(key);
      this.userRetryCount.delete(key);   // 确认无头像: 终止该 key 的重试链
      return '';
    }
    const small = photo['small'] as Record<string, Object> | undefined;
    if (!small) {
      if ((this.userGen.get(key) ?? this.cacheEpoch) !== gen) return '';
      this.userNegative.add(key);
      this.userRetryCount.delete(key);   // 确认无头像: 终止该 key 的重试链
      return '';
    }
    // 已有本地路径 (此前下载过, getUser 回带 file.local.path)
    const local = small['local'] as Record<string, Object> | undefined;
    const localPath = local ? (local['path'] as string) ?? '' : '';
    if (localPath.length > 0) {
      if ((this.userGen.get(key) ?? this.cacheEpoch) !== gen) return '';
      this.putCache(this.userCache, key, localPath);
      this.userRetryCount.delete(key);   // 成功: 终止该 key 的重试链
      return localPath;
    }
    // 主动下载: 头像小图, 与 chat 头像同优先级
    const fileId = small['id'] as number;
    if (fileId > 0) {
      let path = '';
      try {
        path = await MediaStore.getInstance().download(fileId, 2);
      } catch (e) {
        // 有照片但下载失败/超时 (弱网): 不写负缓存, 指数退避自动重试 (对齐 chat 链)
        if ((this.userGen.get(key) ?? this.cacheEpoch) !== gen) return '';   // 过期链不续重试
        L.warn('Avatar.user-dl-fail id=%{public}d fileId=%{public}d err=%{public}s',
          userId, fileId, JSON.stringify(e));
        this.scheduleUserRetry(userId);
        return '';
      }
      if ((this.userGen.get(key) ?? this.cacheEpoch) !== gen) return '';   // 下载期间失效: 不回写
      if (path.length > 0) {
        this.putCache(this.userCache, key, path);
        this.userRetryCount.delete(key);   // 下载成功: 终止该 key 的重试链
        return path;
      }
      // 下载返回空路径 (异常): 同样按失败退避重试
      this.scheduleUserRetry(userId);
      return '';
    }
    // 有 photo 但拿不到文件 id (异常数据): 不写负缓存也不重试 (数据异常非瞬时故障, 下次滚动自然重试)
    return '';
  }

  /** 批量确保用户头像 + 回填显示名 (fix-04 扩展点): 并发 getUser 一次同时产出
   *  名字与头像, 消除「getUser + ensureUserAvatar 内部再 getUser」双 RPC:
   *  - 并发 getUser (USER_BATCH_CONCURRENCY=16/批), 单用户失败仅该用户名字缺失并走头像退避;
   *  - getUser 结果同时用于 ① 显示名解析 (getUserDisplayName 回退链) 写入 userNameCache,
   *    ② 头像下载回填 userCache (applyUserAvatar, 语义与 ensureUserAvatar 逐项一致);
   *  - 返回全部传入 userIds 的显示名 Map (缓存命中/在途用户不发 RPC, 名字取既有缓存;
   *    未解析出名字的用户缺失 → UI 首字母占位);
   *  - 头像路径经 getUserAvatarPath(userId, name) 同步读取 (本方法仅触发 + 回填)。 */
  async batchEnsureUsers(userIds: number[]): Promise<Map<number, string>> {
    const names: Map<number, string> = new Map();
    const pending: number[] = [];
    const seen: Set<number> = new Set();   // 入参去重 (同页重复查看者防并发重复 getUser)
    for (const id of userIds) {
      if (seen.has(id)) continue;
      seen.add(id);
      const key = String(id);
      // 代际校验 (对齐 ensureUserAvatar 缓存命中模式): userNameCache 的有效性由失效入口
      // (invalidateUser 删条目 + userGen 递增) 保证 — 命中且代际未变才直接采用;
      // 改名/换头像后旧条目已被删除, 此处 miss 自然走 getUser 重解析, 旧显示名不残留;
      // 在途解析期间代际变化 (并发 invalidateUser) 不读旧名不重发, 落入下方 loading 去重
      const gen = this.userGen.get(key) ?? this.cacheEpoch;
      const cachedName = this.userNameCache.get(key);
      if (cachedName !== undefined && (this.userGen.get(key) ?? this.cacheEpoch) === gen) {
        names.set(id, cachedName);
        continue;
      }
      if (this.userLoading.has(key)) continue;   // 在途 (批量/单行并发): 不重复发 RPC
      pending.push(id);
    }
    for (let i = 0; i < pending.length; i += AvatarLoader.USER_BATCH_CONCURRENCY) {
      const slice: number[] = pending.slice(i, i + AvatarLoader.USER_BATCH_CONCURRENCY);
      await Promise.all(slice.map((id: number): Promise<void> => this.resolveBatchUser(id, names)));
    }
    return names;
  }

  /** 批量链单用户解析: 并发 getUser → 名字回填 (userNameCache + 返回值) → 头像回填
   *  (applyUserAvatar); loading/代际/退避管理对齐 ensureUserAvatar */
  private async resolveBatchUser(id: number, names: Map<number, string>): Promise<void> {
    const key = String(id);
    const gen = this.userGen.get(key) ?? this.cacheEpoch;   // 代际快照: getUser 前取 (对齐 ensureUserAvatar)
    this.userLoading.add(key);   // 在途去重: 防批量与单行并发重复 getUser
    try {
      const u = await TDLibService.getInstance().getUser(id);
      if ((this.userGen.get(key) ?? this.cacheEpoch) !== gen) return;   // 已失效: 不回写
      // 名字: core 统一回退链 (名+姓>名>姓>@username>电话/未知, Dialogs typing 同款)
      const name = getUserDisplayName(tdUserToTGUser(u));
      if (name.length > 0) {
        this.putCache(this.userNameCache, key, name);
        names.set(id, name);
      }
      await this.applyUserAvatar(id, u, gen);
    } catch (e) {
      // getUser 网络失败: 不写负缓存, 头像链指数退避自动重试 (对齐 ensureUserAvatar);
      // 名字本轮缺失 (UI 首字母占位, 与单行解析失败同 behavior)
      if ((this.userGen.get(key) ?? this.cacheEpoch) !== gen) return;   // 过期链不续重试
      L.warn('Avatar.user-batch-fail id=%{public}d err=%{public}s', id, JSON.stringify(e));
      this.scheduleUserRetry(id);
    } finally {
      // 仅当仍是最新代际才清 loading (旧链不得误删新链的去重标记 → 防重复 RPC)
      if ((this.userGen.get(key) ?? this.cacheEpoch) === gen) {
        this.userLoading.delete(key);
      }
    }
  }

  // ==================== 视频头像 (动画头像; getUserProfilePhotos → small_animation) ====================
  /** 视频头像本地路径缓存 (独立 Map, 不污染照片缓存; LRU 100) */
  private videoCache: Map<string, string> = new Map();
  /** 视频头像下载去重 */
  private videoLoading: Set<string> = new Set();
  /** 无动画头像负缓存 (has_animation=false 或 small_animation 缺失, 防重复 RPC) */
  private videoNegative: Set<string> = new Set();
  private static readonly MAX_VIDEO_CACHE: number = 100;

  /** 同步查询视频头像路径 (未就绪/无动画返回空串 → UI 静态兜底) */
  getUserVideoAvatarPath(userId: number): string {
    return this.videoCache.get(String(userId)) ?? '';
  }

  /** 失效视频头像缓存 (updateUser profile_photo.id 变化时调用: 清路径/负缓存/下载去重,
   *  让新头像的 ensureUserVideoAvatar 立即重新发起) */
  invalidateUserVideo(userId: number): void {
    const key = String(userId);
    this.videoCache.delete(key);
    this.videoNegative.delete(key);
    this.videoLoading.delete(key);
    // 代际递增: 作废在途旧链 (迟到完成不得回写缓存/误删新链 loading)
    this.putGen(this.videoGen, this.videoLoading, key, (this.videoGen.get(key) ?? this.cacheEpoch) + 1);
  }

  /** 确保视频头像已下载 (getUserProfilePhotos(0,1) → small_animation.file.id → MediaStore.download);
   *  失败自动指数退避重试 2s/4s/8s/16s/30s, 对齐 chat 链 */
  async ensureUserVideoAvatar(userId: number): Promise<string> {
    const key = String(userId);
    const gen = this.videoGen.get(key) ?? this.cacheEpoch;   // 代际快照: invalidateUserVideo/reset 后本链过期
    const cached = this.videoCache.get(key);
    if (cached !== undefined) {
      // 缓存命中校验 (对齐 chat/user 链): 沙箱清理/应用升级后旧路径失效 → 删缓存重新下载
      try {
        await fs.access(cached);   // fs.access: 校验路径存在且可访问 (官方语义: 存在 resolve, 不存在/无权限 reject)
        if ((this.videoGen.get(key) ?? this.cacheEpoch) !== gen) return '';   // 已失效: 旧缓存不回传
        this.videoRetryCount.delete(key);   // 命中即成功: 终止该 key 的重试链
        return cached;
      } catch (e) {
        if ((this.videoGen.get(key) ?? this.cacheEpoch) !== gen) return '';   // 过期链不得动新缓存
        L.warn('Avatar.video-cache-stale id=%{public}d path=%{public}s', userId, cached);
        this.videoCache.delete(key);
      }
    }
    if (this.videoNegative.has(key)) return '';
    if (this.videoLoading.has(key)) return '';
    this.videoLoading.add(key);
    try {
      const res = await TDLibService.getInstance().getUserProfilePhotos(userId, 0, 1);
      if ((this.videoGen.get(key) ?? this.cacheEpoch) !== gen) return '';   // 已失效: 不回写
      const anim = tdChatPhotosToFirstAnimation(res);
      if (!anim) {
        if ((this.videoGen.get(key) ?? this.cacheEpoch) !== gen) return '';
        this.videoNegative.add(key);
        this.videoRetryCount.delete(key);   // 确认无动画头像: 终止该 key 的重试链
        return '';
      }
      let path = '';
      try {
        path = await MediaStore.getInstance().download(anim.fileId, 2);
      } catch (e) {
        // 有动画但下载失败/超时 (弱网): 不写负缓存, 指数退避自动重试 (对齐 chat 链)
        if ((this.videoGen.get(key) ?? this.cacheEpoch) !== gen) return '';   // 过期链不续重试
        L.warn('Avatar.video-dl-fail id=%{public}d fileId=%{public}d err=%{public}s',
          userId, anim.fileId, JSON.stringify(e));
        this.scheduleVideoRetry(userId);
        return '';
      }
      if ((this.videoGen.get(key) ?? this.cacheEpoch) !== gen) return '';   // 下载期间失效: 不回写
      if (path.length > 0) {
        this.putCache(this.videoCache, key, path, AvatarLoader.MAX_VIDEO_CACHE);
        this.videoRetryCount.delete(key);   // 下载成功: 终止该 key 的重试链
        return path;
      }
      // 下载返回空路径 (异常): 同样按失败退避重试
      this.scheduleVideoRetry(userId);
      return '';
    } catch (e) {
      // getUserProfilePhotos 网络失败: 不写负缓存, 指数退避自动重试 (防弱网下视频头像永久停在静态图)
      if ((this.videoGen.get(key) ?? this.cacheEpoch) !== gen) return '';   // 过期链不续重试
      L.warn('Avatar.video-fail id=%{public}d err=%{public}s', userId, JSON.stringify(e));
      this.scheduleVideoRetry(userId);
      return '';
    } finally {
      // 仅当仍是最新代际才清 loading (旧链不得误删新链的去重标记)
      if ((this.videoGen.get(key) ?? this.cacheEpoch) === gen) {
        this.videoLoading.delete(key);
      }
    }
  }
}

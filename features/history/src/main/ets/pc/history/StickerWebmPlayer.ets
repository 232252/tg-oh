/**
 * StickerPanel webm 贴纸播放控制 (从 StickerPanel.ets 抽出)
 *
 * 职责: webm 本体惰性下载 (失败静默/降级缩略图)、Video 控制器按 id 复用、
 * 视野外暂停/恢复、全停。面板级单例持有, 下载完成经 onPathsChange 回写面板
 * @State webmPaths 驱动网格重渲染。原实现逐字迁移 (仅把 this.* 接收者改为类成员),
 * 行为零变化。
 * R15 10c 降级加固 (issue 10-8: AVPlayer API 11+ webm 支持存疑, 无 onError 会黑屏):
 *  ① 下载后校验 webm 容器魔数 (EBML 1A45DFA3) — 损坏产物 (代理 HTML 错误页等) 不入可播索引,
 *     网格保持静态缩略图, 杜绝"文件在但播不了"的黑屏;
 *  ② markPlayFailed 播放失败降级 API — Video onError 上报后剔除路径并 emitPaths 驱动
 *     网格重渲染回退静态缩略图 (接线点在 StickerGrid.ets:111 Video.onError, R15 10c 联动已落地)。
 */
import { fileIo as fs } from '@kit.CoreFileKit';
import { MediaStore } from '@tgoh/core';
import { PreviewPath, StickerItem } from '@tgoh/core';

/** webm 贴纸面板播放控制 (惰性下载 + VideoController 复用 + 视野暂停/全停) */
export class StickerWebmPlayer {
  /** 下载路径数组变更回调 (面板回写 @State webmPaths 驱动网格重渲染) */
  onPathsChange: (paths: PreviewPath[]) => void = () => {};
  /** 已下载路径数组 (id→path, 与索引同步镜像后回写回调) */
  private paths: PreviewPath[] = [];
  /** webm id→path 索引 */
  private map: Map<string, string> = new Map<string, string>();
  /** webm 已发起下载的 id (防重复/失败静默) */
  private requested: Set<string> = new Set<string>();
  /** 播放失败 id (Video onError 上报, markPlayFailed 落记; 命中时网格降级静态缩略图, 会话内不再重试) */
  private playFailed: Set<string> = new Set<string>();
  /** webm Video 控制器 (按贴纸 id 复用, GridItem 重建不丢状态) */
  private ctrls: Map<string, VideoController> = new Map<string, VideoController>();
  /** 面板销毁标记 (防在途下载回调写已销毁组件状态) */
  private disposed: boolean = false;

  private emitPaths(): void {
    this.onPathsChange(this.paths);
  }

  /** 校验 webm 容器魔数 (EBML: 0x1A 0x45 0xDF 0xA3)。下载产物损坏 (代理 HTML 错误页/截断)
   *  时拒绝暴露给 Video — 否则 AVPlayer 解码失败显示黑屏 (issue 10-8 无 onError 降级风险的确定性收敛) */
  private isValidWebm(path: string): boolean {
    try {
      // fileIo.openSync 按本地路径只读打开 (与 AccountManager.ets:65 同款用法); readSync 读前 4 字节
      // 官方语义: openSync 返回 File 句柄 (fd 为 int), readSync 按 fd+ArrayBuffer 读;
      // fd 为有限系统资源, 读毕必须 closeSync 释放 (泄漏累积会耗尽 fd 表)
      const f = fs.openSync(path, fs.OpenMode.READ_ONLY);
      const buf = new ArrayBuffer(4);
      fs.readSync(f.fd, buf);
      fs.closeSync(f);
      const v = new Uint8Array(buf);
      return v[0] === 0x1A && v[1] === 0x45 && v[2] === 0xDF && v[3] === 0xA3;
    } catch (e) {
      // 打开/读取失败 (文件被清/权限异常): 视为不可播, 降级缩略图
      return false;
    }
  }

  /** webm 贴纸惰性下载本体 (网格渲染时触发; 失败静默, 保留缩略图静态兜底) */
  ensureBody(item: StickerItem): void {
    if (item.format !== 'webm' || item.fileId <= 0) return;
    // 播放已失败 (Video onError 上报过): 同文件重下无意义, 会话内保持缩略图降级
    if (this.playFailed.has(item.id)) return;
    if (this.map.has(item.id) || this.requested.has(item.id)) return;
    this.requested.add(item.id);
    MediaStore.getInstance().download(item.fileId, 2).then((p: string) => {
      if (this.disposed) return;   // 面板已销毁: 不再写状态
      if (p.length > 0 && this.isValidWebm(p)) {
        // 同款上限淘汰 (webm 本体较大, 收紧到 100; 数组/请求标记/控制器同步剔除)
        if (this.map.size >= 100) {
          const firstKey = this.map.keys().next();
          if (!firstKey.done) {
            this.map.delete(firstKey.value);
            this.ctrls.delete(firstKey.value);
            this.requested.delete(firstKey.value);
            this.paths = this.paths.filter((pp: PreviewPath) => pp.id !== firstKey.value);
          }
        }
        const next: PreviewPath[] = this.paths.filter((pp: PreviewPath) => pp.id !== item.id);
        next.push({ id: item.id, path: p });
        this.paths = next;
        this.map.set(item.id, p);
        this.emitPaths();
      } else {
        // 下载返回空串/容器魔数校验失败 (损坏产物): 视为失败 → 移除请求标记, 允许后续重试
        this.requested.delete(item.id);
      }
    }).catch(() => {
      if (this.disposed) return;
      // 下载失败 → 移除请求标记 (防"失败/被淘汰后永不重试")
      this.requested.delete(item.id);
    });
  }

  /** 已下载本体路径 (未就绪返回空串 → 网格降级缩略图) */
  of(id: string): string {
    const p = this.map.get(id);
    return p !== undefined ? p : '';
  }

  /** 播放失败上报 (Video onError 接线点 → 本方法): 从可播索引/控制器/路径表剔除 → emitPaths
   *  驱动面板 @State webmPaths 重渲染 → 网格回退静态缩略图 (无黑屏)。
   *  会话内记录失败 (playFailed), ensureBody 不再重下同文件。
   *  注: StickerGrid.ets:111 Video 的 onError 已接线 (R15 10c 联动落地, 见 report-R15-10c-webm-dice.md) */
  markPlayFailed(id: string): void {
    if (id.length === 0 || this.playFailed.has(id)) return;
    this.playFailed.add(id);
    this.map.delete(id);
    this.ctrls.delete(id);
    this.requested.delete(id);
    this.paths = this.paths.filter((pp: PreviewPath) => pp.id !== id);
    this.emitPaths();
  }

  /** 是否已播放失败 (显式查询; of() 已因剔除返回空串, 本方法供调用方判定降级态) */
  isPlayFailed(id: string): boolean {
    return this.playFailed.has(id);
  }

  /** 按贴纸 id 复用 Video 控制器 (GridItem 重建不丢状态) */
  ctrl(id: string): VideoController {
    let c = this.ctrls.get(id);
    if (c === undefined) {
      c = new VideoController();
      this.ctrls.set(id, c);
    }
    return c;
  }

  /** 视野变化: 滚出暂停, 回到视野恢复 (与 StickerAnimView 同款暂停逻辑) */
  onVisChanged(id: string, isVisible: boolean): void {
    const c = this.ctrls.get(id);
    if (c === undefined) return;
    try {
      if (isVisible) {
        c.start();
      } else {
        c.pause();
      }
    } catch (e) {
      // 播放器未就绪/已销毁时忽略
    }
  }

  /** 全部 webm 暂停 (切集/搜索/面板销毁时停掉旧网格播放) */
  pauseAll(): void {
    this.ctrls.forEach((c: VideoController) => {
      try {
        c.pause();
      } catch (e) {
        // 忽略
      }
    });
  }

  /** 面板销毁标记 (使在途下载回调不再回写面板状态) */
  dispose(): void {
    this.disposed = true;
  }
}

/** 连续缩放布局常量 (窗口宽度 → 列布局; tdesktop 缩放行为阈值) */
export const LEFT_MIN: number = 240;      // 左栏最小宽
export const LEFT_MAX: number = 400;      // 左栏最大宽 (420→400 收紧; 真机 724-932px 占屏 28-36% 过宽)
export const LEFT_DEFAULT: number = 280;  // 左栏默认宽 (320→280; 真机占屏 ~22%, 消息栏更充裕)
export const INFO_W: number = 320;      // 详情列固定宽
export const EXT_W: number = 320;       // 扩展列固定宽
export const MIN_MSG: number = 380;     // 消息栏最小宽 (压到它后开始收列)
/** 大屏设备 (平板/2in1) 消息栏最小宽: 平板竖屏/窄窗 (如 2560px@2x=640vp) 也保持 2 栏,
 *  侧边栏优先显示, 消息栏可压缩到 260 (手机仍用 MIN_MSG=380 防聊天被挤没) */
export const MIN_MSG_LARGE: number = 260;
/** 大屏判定: 屏幕 vp 宽 >= 600 (HarmonyOS 手机/平板断点), 只看屏幕不看窗口 */
export const LARGE_SCREEN_VP: number = 600;
/** 文件夹侧边栏 (FolderSideBar) xl 断点阈值 (vp) — 窗口宽 ≥1200vp 时预留竖栏
 *  (对齐 tdesktop Adaptive::WindowLayout xl 档; 断点判定已收敛进 LayoutController.recompute,
 *  页面不再直读窗口宽, 见 showFolderBar) */
export const FOLDER_BAR_XL_VP: number = 1200;
/** 文件夹侧边栏实际渲染宽 (vp; spec §3.3 56/72/88 三档, 本轮固定 72 不可拖拽) —
 *  recompute 宽度守卫的占用预留计算用 */
export const FOLDER_BAR_W: number = 72;

/** 连续缩放布局状态 (LayoutController.recompute 计算结果, MainWindow.colState 由单一真源读取) */
export interface ColumnLayoutState {
  showLeft: boolean;
  showInfo: boolean;
  showExt: boolean;
  widthOkInfo: boolean;
  widthOkExt: boolean;
  colCount: number;
}

/** 单列列宽控制器 — 左/扩展/详情三列同构的 比例持久化+像素钳制+拖拽 逻辑去重。
 *  比例存储钳制 [ratioMin, ratioMax] (粗粒度存储守卫), 换算后仍按像素 [minPx, maxPx]
 *  及 窗宽-已占用宽-消息栏 钳制 (保证消息栏不被挤没; -4 为分隔条容差)。
 *  兼容旧像素数据: legacyKey 非空时, 无比例数据首次启动换算为比例再存。 */
export class ColumnWidthController {
  private ratioKey: string;      // 比例存储 key (如 pc_left_ratio)
  private legacyKey: string;     // 旧像素存储 key (如 pc_left_width; '' 表示无旧数据兼容)
  private minPx: number;         // 列宽像素下限
  private maxPx: number;         // 列宽像素上限
  private defaultPx: number;     // reset 复位目标宽
  private ratioMin: number;      // 比例存储下限
  private ratioMax: number;      // 比例存储上限
  private windowWidth: () => number;      // 当前窗口宽 (MainWindow.windowWidth)
  private minMsg: () => number;           // 消息栏最小宽 (大屏/手机不同)
  private occupiedWidth: () => number;    // 本列以外已占用宽 (拖宽本列不挤没消息栏)
  private setWidth: (w: number) => void;  // 写回对应 @State
  /** 拖拽起始宽度 (onDragBegin 记录, onDrag 用 起始值+累计偏移 计算, 避免逐次累加爆炸) */
  private dragBase: number = 0;

  constructor(ratioKey: string, legacyKey: string, minPx: number, maxPx: number, defaultPx: number, ratioMin: number, ratioMax: number,
    windowWidth: () => number, minMsg: () => number, occupiedWidth: () => number, setWidth: (w: number) => void) {
    this.ratioKey = ratioKey;
    this.legacyKey = legacyKey;
    this.minPx = minPx;
    this.maxPx = maxPx;
    this.defaultPx = defaultPx;
    this.ratioMin = ratioMin;
    this.ratioMax = ratioMax;
    this.windowWidth = windowWidth;
    this.minMsg = minMsg;
    this.occupiedWidth = occupiedWidth;
    this.setWidth = setWidth;
  }

  /** 比例限幅 [ratioMin, ratioMax] (粗粒度存储守卫, 实际像素仍由 apply 钳制) */
  clampRatio(r: number): number {
    return Math.max(this.ratioMin, Math.min(this.ratioMax, r));
  }

  /** 列宽按比例恢复 (存储守卫后 apply; 兼容旧像素数据: 无比例数据时换算为比例再存) */
  load(): void {
    let ratio = AppStorage.get<number>(this.ratioKey);
    if (ratio === undefined || ratio < this.ratioMin || ratio > this.ratioMax) {
      if (this.legacyKey.length === 0) {
        return;   // 无历史数据: 保持默认
      }
      // 无比例数据 → 兼容旧数据: 绝对像素换算为比例再存; 旧值先钳制到 [minPx, maxPx]
      const saved = AppStorage.get<number>(this.legacyKey);
      if (saved === undefined || typeof saved !== 'number') {
        return;   // 无历史数据: 保持默认
      }
      const px = Math.max(this.minPx, Math.min(saved, this.maxPx));
      ratio = this.clampRatio(px / this.windowWidth());
      AppStorage.set<number>(this.ratioKey, ratio);
    }
    this.apply(ratio);
  }

  /** 比例 → 列宽 (按当前窗宽换算, 保持比例而非固定像素; 换算后钳制 minPx-maxPx 及 窗宽-已占用-消息栏) */
  apply(ratio: number): void {
    if (ratio <= 0) return;
    const max: number = Math.min(this.maxPx, this.windowWidth() - this.occupiedWidth() - this.minMsg() - 4);
    this.setWidth(Math.max(this.minPx, Math.min(Math.round(ratio * this.windowWidth()), max)));
  }

  /** 拖拽起点记录 (TGDivider.onDragBegin: 起始宽 = 当前列宽) */
  beginDrag(baseWidth: number): void {
    this.dragBase = baseWidth;
  }

  /** 拖拽 (右移变宽/左移变窄; offset 为相对手势起点的累计偏移, 用 起始宽度+offset 计算;
   *  上限收窄到 窗宽-已占用-最小消息栏, 拖宽本列不会挤没消息栏;
   *  拖拽后按比例持久化, 窗口缩放时保持比例; 兼容旧像素 key 同步回写) */
  drag(offset: number): void {
    const max: number = Math.min(this.maxPx, this.windowWidth() - this.occupiedWidth() - this.minMsg() - 4);
    const next = this.dragBase + offset;
    if (next >= this.minPx && next <= max) {
      this.setWidth(next);
      AppStorage.set<number>(this.ratioKey, this.clampRatio(next / this.windowWidth()));
      if (this.legacyKey.length > 0) {
        AppStorage.set<number>(this.legacyKey, next);
      }
    }
  }

  /** 双击分隔条 → 列宽复位默认 defaultPx (钳制上限同 drag; 比例持久化, 兼容旧像素键) */
  reset(): void {
    const max: number = Math.min(this.maxPx, this.windowWidth() - this.occupiedWidth() - this.minMsg() - 4);
    const w: number = Math.max(this.minPx, Math.min(this.defaultPx, max));
    this.setWidth(w);
    AppStorage.set<number>(this.ratioKey, this.clampRatio(w / this.windowWidth()));
    if (this.legacyKey.length > 0) {
      AppStorage.set<number>(this.legacyKey, w);
    }
  }
}

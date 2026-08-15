import { MIN_MSG, MIN_MSG_LARGE, FOLDER_BAR_XL_VP, FOLDER_BAR_W } from './WindowLayout';

/**
 * 列模式 (对齐 tdesktop Adaptive::WindowLayout; 值 = 当前显示列数, 可直接作 colCount 用)。
 * ONE=1栏(手机: 会话列表↔消息全屏+dock) / TWO=2栏(侧边栏+消息) /
 * THREE=3栏(+详情列) / FOUR=4栏(+扩展列)。
 */
export enum ColumnMode {
  ONE = 1,
  TWO = 2,
  THREE = 3,
  FOUR = 4,
}

/**
 * 列布局单一真源 (L1: 消除父/子双真源竞态 — MainWindow 与 MainWindowColumns 不再各自
 * 调用 computeColumnLayout, 一律读本控制器; recompute 只在 MainWindow 布局输入变更处同步调用)。
 * @ObservedV2 + @Trace: MainWindow @Local 持有实例, MainWindowColumns 经 @Param 按引用读同源 —
 * build 内访问 @Trace 字段即建立渲染依赖, 属性变更自动刷新本组件 (V2 状态管理语义, 对应 V1
 * @ObjectLink "依赖数据源组件刷新", 见契约 §7 装饰器矩阵), 跨帧不再不一致。
 * 约束: 实例自创建后不整体替换, 父组件仅 recompute 原子改属性 — 现状已满足。
 */
@ObservedV2
export class LayoutController {
  /** 列模式 (单一真源; 由 recompute 原子赋值) */
  @Trace mode: ColumnMode = ColumnMode.ONE;
  /** 侧边栏显示 (2栏以上) */
  @Trace showLeft: boolean = false;
  /** 详情列实际显示 (3/4栏: 宽度足够且 infoVisible; TWO 态恒 false, 见 recompute 模式推导) */
  @Trace showInfo: boolean = false;
  /** 扩展列显示 (4栏) */
  @Trace showExt: boolean = false;
  /** 扩展列上次显示状态 (F7 约束: 详情列收起后扩展列不得自动弹出顶替; 只有详情列可见、原本已显示
   *  或用户显式打开 (rightVisible 上升沿, 见 lastRightVisible) 时才允许扩展列存在) */
  @Trace lastShowExt: boolean = false;
  /** 上次 rightVisible 输入记忆 (显式打开判定: rightVisible false→true 上升沿 = 用户显式打开扩展列
   *  [chevron ▸▸ / 详情列共享媒体入口], 不受 lastShowExt 记忆约束 — 修复"详情列收起后扩展列曾显示
   *  →被收起→chevron 重开无反应"死端; 初始 true 保证启动恢复的 rightVisible=true 不误判为上升沿) */
  @Trace lastRightVisible: boolean = true;
  /** 窗口宽度足够容纳详情列 (与用户手动收起 infoVisible 无关) */
  @Trace widthOkInfo: boolean = false;
  /** 窗口宽度足够容纳扩展列 (按实际显示列累加, 修复 L3 ext 死区: 详情列未显示时不占扩展列额度) */
  @Trace widthOkExt: boolean = false;
  /** 详情承载目标 (recompute 计算): 'none' 仅初始值 (recompute 后不再产生) | 'overlay' 覆盖层承载 (1栏, 或 2栏宽度不足) | 'column' 详情列承载 (2栏宽足/3/4栏) */
  @Trace detailTarget: string = 'none';
  /** 手机设备强制单栏 (由 MainWindow widthSync 形态判定写回; true 时 recompute 恒出 ONE) */
  @Trace forceSingle: boolean = false;
  /** 文件夹侧边栏 (T2-4): 窗口宽 ≥FOLDER_BAR_XL_VP 且 2 栏以上时渲染 FolderSideBar 竖栏。
   *  断点判定收敛进本控制器 (recompute 原子算出) — 页面不再直读窗口宽/魔数断点,
   *  MainWindowColumns 只读本字段 (契约 REFACTOR §2.1.B: 窗口级布局只读单一真源) */
  @Trace showFolderBar: boolean = false;

  /**
   * 连续缩放核心 (tdesktop 行为, 纯函数计算 → 原子赋值):
   * 窗口缩小时先压缩中间消息栏 (侧边栏/详情列固定宽), 消息栏压到最小宽度后,
   * 依次收起最右扩展列 → 详情列 → 侧边栏; 拉宽则反向恢复。
   * - widthOk* 用当前列宽而非固定默认宽: 列宽被拖宽/拖窄后 "能否展开" 判断不失真;
   * - widthOkExt 按实际显示列累加 (修复 L3 ext 死区): 详情列未显示 (手动收起/宽度不足)
   *   时不占扩展列额度, 否则扩展列按钮在"详情列收起后明明有空间"时仍显示不可用;
   * - 调用点必须同步 (布局输入变更处, 见 MainWindow.syncLayout): 保证 onChangeCb/
   *   子组件读取前 layout 已最新 (PC_18 滚动恢复回归点)。
   */
  recompute(width: number, leftW: number, infoW: number, extW: number, infoVisible: boolean, rightVisible: boolean, isLargeScreen: boolean): void {
    // 手机设备强制单栏: 恒 1 栏 (会话列表 ↔ 消息全屏切换)。折叠屏展开/横屏也按手机处理
    // (用户明确期望手机形态单栏; 多栏留给平板/2in1)。
    // 有意分歧点: ui-design-spec §2.1/§3.1 写「手机横屏/折叠屏展开 = 2 栏」, 与此实现矛盾,
    // 属产品取舍而非缺陷 — 以本实现为真源, 规范需同步更新; 按规范做回归比对前先核对规范版本。
    if (this.forceSingle) {
      this.mode = ColumnMode.ONE;
      this.showLeft = false;
      this.showInfo = false;
      this.showExt = false;
      this.lastShowExt = false;
      this.widthOkInfo = false;
      this.widthOkExt = false;
      this.detailTarget = 'overlay';
      this.showFolderBar = false;
      return;
    }
    const minMsg: number = isLargeScreen ? MIN_MSG_LARGE : MIN_MSG;
    const widthOkInfo: boolean = width >= leftW + infoW + minMsg;
    // 详情列实际显示 (宽度足够且未手动收起) — widthOkExt 按它累加 (L3 死区修复)
    const infoShown: boolean = widthOkInfo && infoVisible;
    const widthOkExt: boolean = width >= leftW + (infoShown ? infoW : 0) + extW + minMsg;
    // 扩展列实际显示: 宽度足够 + 右侧可见 + (详情列可见或原本已显示或显式打开) —
    // F7 约束: 关闭详情列后扩展列不得自动弹出顶替 (用上次状态记忆, 拉宽窗口仍可正常恢复扩展列)。
    // 显式打开 = rightVisible 上升沿 (false→true): chevron ▸▸ / 共享媒体入口属用户显式意图, 不受
    // F7 记忆约束 — 修复"详情列收起 + 扩展列曾显示后被收起 → chevron 重开无反应"死端。
    // 注意: 不得改用 widthOkExt 上升沿当显式打开 — 详情列收起腾出宽度同样会令其翻转, 会重放 F7 自动顶替缺陷。
    const extExplicitOpen: boolean = rightVisible && !this.lastRightVisible;
    const showExt: boolean = widthOkExt && rightVisible && (this.lastShowExt || infoShown || extExplicitOpen);
    const showInfo: boolean = infoShown;
    const showLeft: boolean = width >= leftW + minMsg;
    // 文件夹侧边栏 (T2-4): xl 断点 (≥FOLDER_BAR_XL_VP) 且 2 栏以上时渲染 FolderSideBar 竖栏。
    // 宽度守卫: 预留 FOLDER_BAR_W 占用后消息栏仍须保持最小宽 — ≥1200vp 窗口必为大屏设备
    // (vp 宽 ≥ LARGE_SCREEN_VP=600), 与上方 isLargeScreen 分支一致取 MIN_MSG_LARGE,
    // 防 4 栏+文件夹栏挤压消息栏 (原 MainWindowColumns.isFolderBarXl 同公式迁入)
    const showFolderBar: boolean = width >= FOLDER_BAR_XL_VP && showLeft &&
      (width - leftW - FOLDER_BAR_W - (infoShown ? infoW : 0) - (showExt ? extW : 0) >= MIN_MSG_LARGE);
    const mode: ColumnMode = showExt ? ColumnMode.FOUR : (showInfo ? ColumnMode.THREE : (showLeft ? ColumnMode.TWO : ColumnMode.ONE));
    this.mode = mode;
    this.showLeft = showLeft;
    this.showInfo = showInfo;
    this.showExt = showExt;
    this.lastShowExt = showExt;
    this.lastRightVisible = rightVisible;
    this.showFolderBar = showFolderBar;
    this.widthOkInfo = widthOkInfo;
    this.widthOkExt = widthOkExt;
    // 详情承载目标 (viewMode 语义扩展到全列数): 1栏→overlay (同 Android);
    // 2栏→宽度足够展开详情列, 否则 overlay; 3/4栏→详情列 (收起态点标题=重新展开)
    this.detailTarget = mode === ColumnMode.ONE ? 'overlay'
      : (mode === ColumnMode.TWO ? (widthOkInfo ? 'column' : 'overlay') : 'column');
  }
}

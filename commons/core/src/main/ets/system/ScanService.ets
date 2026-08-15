import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { Logger } from './Logger';
import { scanBarcode, scanCore } from '@kit.ScanKit';

const L: Logger = Logger.module('ScanService');

/**
 * 华为 Scan Kit 统一扫码服务 (扫一扫入口, R19 SCAN 域)
 *
 * 能力选择: 复用"默认界面扫码" (startScanForResult) — 官方示例默认方式
 * (scankit-samplecode-clientdemo-arkts DefaultScan.ets):
 *   - 系统级体验一致的扫码界面 (相机预览 + 相册扫码入口 + 暗光闪光灯提示);
 *   - 具备相机预授权 → 无需申请 CAMERA 权限 (自定义界面扫码才需, 项目 entry/module.json5
 *     已声明 CAMERA, PermissionManager 统一申请, 见 report-R19-scan.md);
 *   - 集成成本: 单 API 拉起系统页, 返回 ScanResult 文本。
 * 不采用 customScan (XComponent 自定义预览): 需自建相机预览 + 权限自管, 与
 * "扫码与相机权限复用、不阻塞主功能" 目标相悖, 待 UI 定制需求出现再引入。
 *
 * 前置条件 (无 AGC 开通项, 示例 readme「相关权限/依赖」):
 *   - 设备需支持相机 (无相机设备 startScanForResult 抛错 → catch 静默降级);
 *   - 统一扫码服务 API 12+ (项目 compatibleSdkVersion 22 / compileSdk 26, 满足);
 *   - 默认界面扫码无需 requestPermissions 新增项 (VERIFY 报告 §5: CAMERA 已声明可复用)。
 *
 * 降级路径: 取消扫码 → resolve '' (调用方静默); 服务异常/无相机 → reject
 * (调用方 toast 一次, 不弹系统错误); 同步异常 try/catch 兜底。
 */
export class ScanService {
  private static instance: ScanService;

  static getInstance(): ScanService {
    if (!ScanService.instance) {
      ScanService.instance = new ScanService();
    }
    return ScanService.instance;
  }

  /**
   * 拉起系统默认扫码界面, 返回扫码结果文本 (originalValue)。
   * @param context UIAbility/UIContext 上下文 (DialogsScreen 经 getUIContext().getHostContext() 传入)
   * @param options 扫码选项; 缺省 = 全码型 + 相册入口 + 多码模式 (示例 DefaultScan 推荐参数)
   * @returns resolve 结果文本; 用户取消 resolve ''; 服务不可用 reject (调用方静默/toast 一次)
   */
  async startScan(context: common.Context | undefined,
    options?: scanBarcode.ScanOptions): Promise<string> {
    if (context === undefined) {
      L.warn('ScanService: context 缺失, 无法拉起扫码');
      return '';
    }
    const opts: scanBarcode.ScanOptions = options ?? ScanService.defaultOptions();
    try {
      // Scan Kit「默认界面扫码」: 拉起系统扫码页 (含相机预授权, 无需 CAMERA 申请)。
      // 示例出处: scankit-samplecode-clientdemo-arkts DefaultScan.ets:24-27 —
      //   scanBarcode.startScanForResult(ctx, {scanTypes:[scanCore.ScanType.ALL],
      //   enableMultiMode:true, enableAlbum:true}).then(...)
      // 陷阱: 必须 try/catch 同步异常 + .catch 异步错误; 用户取消以错误码
      //   SCAN_SERVICE_CANCELED 返回 (非异常场景), 与"识别失败"区分处理。
      const result: scanBarcode.ScanResult = await scanBarcode.startScanForResult(context, opts);
      return result.originalValue ?? '';
    } catch (e) {
      // 统一扫码服务错误码 (scanCore.ScanErrorCode): 用户取消 → 正常路径, 静默返回空串;
      // 其余 (服务不可用/无相机设备等) → 留痕后上抛, 由 UI 层 toast 一次, 不弹系统错误
      const err: BusinessError = e as BusinessError;
      if (err?.code === scanCore.ScanErrorCode.SCAN_SERVICE_CANCELED) {
        L.info('ScanService: 用户取消扫码');
        return '';
      }
      L.warn('ScanService: startScanForResult 失败 code=%{public}d msg=%{public}s',
        err?.code, err?.message);
      throw e as Error; // ArkTS 仅允许抛 Error; 原对象原样上抛 (调用方按 BusinessError 判 code)
    }
  }

  /** 默认扫码选项 (示例 DefaultScan 推荐参数): 全码型 + 相册入口 + 多码模式 */
  private static defaultOptions(): scanBarcode.ScanOptions {
    return {
      scanTypes: [scanCore.ScanType.ALL],
      enableMultiMode: true,
      enableAlbum: true
    };
  }
}

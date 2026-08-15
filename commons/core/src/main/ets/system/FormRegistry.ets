import { fileIo as fs } from '@kit.CoreFileKit';
import { common } from '@kit.AbilityKit';

/**
 * 卡片 formId 注册表 — 主 App 与卡片 ExtensionAbility 跨进程共享
 *
 * 背景: 服务卡片运行在独立进程, 主 App (FormCardUpdater) 无法通过
 * getFormsInfo 拿到 formId (FormInfo 无 formId 字段, 仅元信息)。
 * 方案: 卡片 onAddForm/onRemoveForm 时把 formId 写入应用沙箱文件
 * (同 bundle 的 UIAbility 与 ExtensionAbility 共享 filesDir), 主 App
 * 推送前读取该文件即可获得全部已添加卡片。
 */
export class FormRegistry {
  private static readonly REG_FILE: string = 'form_registry.json';

  private static regFile(ctx: common.Context): string {
    return ctx.filesDir + '/' + FormRegistry.REG_FILE;
  }

  /** 注册 formId (卡片 onAddForm 调用) */
  static add(ctx: common.Context, formId: string): void {
    const list = FormRegistry.load(ctx);
    if (list.indexOf(formId) < 0) {
      list.push(formId);
      FormRegistry.save(ctx, list);
    }
  }

  /** 注销 formId (卡片 onRemoveForm 调用) */
  static remove(ctx: common.Context, formId: string): void {
    const list = FormRegistry.load(ctx).filter((id: string): boolean => id !== formId);
    FormRegistry.save(ctx, list);
  }

  /** 读取全部已添加卡片的 formId (主 App 推送前调用) */
  static list(ctx: common.Context): string[] {
    return FormRegistry.load(ctx);
  }

  private static load(ctx: common.Context): string[] {
    try {
      // R56: 先 accessSync 校验文件存在再 readTextSync — 无卡片用户 (绝大多数) 注册表
      // 文件不存在, readTextSync 抛异常虽被 catch (返回空表) 但引擎每次记 D 级
      // "No such file or directory" 日志, FormCardUpdater 每 10s 轮询 → 持续日志噪音
      // (易误导排障误判为真实错误)
      if (!fs.accessSync(FormRegistry.regFile(ctx))) {
        return [];
      }
      const text = fs.readTextSync(FormRegistry.regFile(ctx));
      const arr = JSON.parse(text) as string[];
      if (Array.isArray(arr)) return arr;
    } catch (e) {
      // 文件不存在/损坏 → 空表
    }
    return [];
  }

  private static save(ctx: common.Context, list: string[]): void {
    // 原子写 (P3 15-push.md): 临时文件 + renameSync 同目录替换 — 官方无原子写原语,
    // TRUNC 直写时主 App 轮询可能读到半写 JSON (解析失败返回空表); 同目录 rename
    // 为原子操作, 读方只会见到旧或新的完整文件 (同 AccountManager.saveRegistry 先例)
    const tmpPath = FormRegistry.regFile(ctx) + '.tmp';
    try {
      const file = fs.openSync(tmpPath,
        fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
      fs.writeSync(file.fd, JSON.stringify(list));
      fs.closeSync(file);
      fs.renameSync(tmpPath, FormRegistry.regFile(ctx));
    } catch (e) {
      // 写入失败忽略 (下次重试; rename 失败时 .tmp 残留由下次 save 覆盖)
    }
  }
}

import { FormExtensionAbility, formBindingData } from '@kit.FormKit';
import { Want } from '@kit.AbilityKit';
import { FormRegistry, FormCardUpdater, Dialogs } from '@tgoh/core';

/**
 * 服务卡片 FormExtensionAbility — 卡片生命周期 + 数据提供方
 *
 * 卡片添加到桌面时, 系统调用 onAddForm; 主 App 通过 formProvider.updateForm
 * 推送最新未读数据 (FormCardUpdater)。本 Ability 负责初始化数据 + 事件路由。
 *
 * formId 共享: onAddForm 通过 want.parameters[IDENTITY_KEY] 拿到 formId,
 * 写入 FormRegistry 文件注册表 (跨进程), 供主 App 推送时读取。
 *
 * 注册: module.json5 extensionAbilities (type=form, metadata 指向 unread_count_card.json)
 */
export default class UnreadFormAbility extends FormExtensionAbility {
  /** 卡片首次添加到桌面: 提供初始数据 + 注册 formId */
  onAddForm(want: Want): formBindingData.FormBindingData {
    // 注册 formId (主 App FormCardUpdater 经文件注册表推送数据)
    // 注: 本 SDK formInfo 无 IDENTITY_KEY 常量, 直接使用官方 key 字符串
    const formId: string = String((want.parameters as Record<string, Object> | undefined)?.['ohos.extra.param.key.form_identity'] ?? '');
    if (formId.length > 0) {
      FormRegistry.add(this.context, formId);
    }
    // 初始数据 (未登录/无未读时显示占位)
    // 卡片 UI 不支持 $r/resourceManager (report-B4-9 已证), 本地化文案须由宿主侧经
    // formBindingData 推送; 此处用 entry 资源取词 (base/en_US 成对, rskeys 校验)。
    // 注: FormExtensionAbility 运行在应用进程, context.resourceManager 可用;
    //     限制仅在卡片渲染侧。后续 FormCardUpdater 的 updateForm 逐 key 合并,
    //     不清除本字段 (官方文档: 仅更新入参携带的数据, 其他信息保持不变)。
    //     R28-FIX-J5 (R27-L7): 语言切换后本字段为旧语言快照, 由宿主 EntryAbility.
    //     onConfigurationUpdate → FormCardUpdater.pushUnreadLabel 仅推 label key 重推
    //     (与上方取词同源, updateForm 逐 key 合并不清其余快照)。
    return formBindingData.createFormBindingData({
      'totalUnread': 0,
      'latestName': '',
      'latestPreview': '',
      'unreadLabel': this.context.resourceManager.getStringSync($r('app.string.unread_messages').id)
    });
  }

  /** 卡片定时/定点刷新触发 (updateDuration=1 约每 30 分钟)
   *  与 FormCardUpdater 接线 (UI§5.1): 本扩展与主 UIAbility 同进程 (module.json5
   *  extensionAbilities 未声明独立 process), FormCardUpdater 已由 EntryAbility
   *  onWindowStageCreate init(context), 此处复用其聚合/推送/去重逻辑把当前未读
   *  数据推到本卡片。
   *  静默守卫:
   *  - Dialogs 未加载 (主 App 未运行 / 未登录 / TDLib 未就绪) → 直接跳过, 保持
   *    上次推送快照 — formBindingData 逐 key 合并, 空列表聚合会清零 totalUnread,
   *    不能拿空数据覆盖卡片;
   *  - 无卡片 / 推送失败 → FormCardUpdater.update 内部静默 (注册表空直接 return,
   *    异常全捕获), 与 Dialogs.fanout 的 hasForms 短路门同语义, 本回调只补
   *    系统定时刷新的缺口。 */
  onUpdateForm(formId: string): void {
    const dialogs = Dialogs.getInstance();
    if (!dialogs.isLoaded()) {
      return;
    }
    FormCardUpdater.getInstance().update(dialogs.getList()).catch(() => {});
  }

  /** 卡片被删除: 注销 formId */
  onRemoveForm(formId: string): void {
    FormRegistry.remove(this.context, formId);
  }

  /** 卡片可见性变化 (可见时可主动刷新, 省电) */
  onFormEvent(formId: string, message: string): void {
    // 卡片事件 (如 postCardAction message), 此处可触发数据刷新
  }
}

/**
 * 被杀进程推送通道 (R18-PushKit, 对齐官方示例 push-kit-sample-code-clientdemo-arkts):
 *  - module.json5 注册: extensionAbilities type: "remoteNotification" + skills action.hms.push.extension.remotenotification
 *  - 语义: 进程不存在时, 系统调用本扩展定制通知内容与点击路由 (通知消息类推送);
 *    透传消息 + 本扩展可定制展示。点击 wantAgent → EntryAbility 冷启动, TDLib 恢复后
 *    更新流补发消息通知 — 与推送"仅唤醒"架构一致 (见 docs/pitfalls/kit-pushkit.md)。
 *  - R50 A4 (R48 B06-03 销项): 解析 Telegram 推送载荷 (chatId/messageId) → 构造
 *    wantAgent.parameters {chatId, messageId} → EntryAbility 冷启动 pendingWant →
 *    WantDispatcher.processWant 消费 chatId/messageId → 打开链唯一入口
 *    UiStore.openChat(chatId, messageId) (契约 docs/HARMONYOS-UI-REFACTOR.md §4.2:
 *    通知点击不得以 post(OpenChat) 为主路径)。扩展与主进程不同进程、无 UiStore 实例,
 *    wantAgent 参数交接是唯一可行通道 — 消费端 WantDispatcher.processWant 已直调
 *    UiStore.openChat (commons/core/system/WantDispatcher.ets:112), 全链无 post(OpenChat)。
 *  - R52 X24 (47-e2e-flow P1-2): peer id 映射按消息类型互斥 (channel/chat/from),
 *    群消息载荷同时携带 from_id+chat_id 时 chat_id 优先, 修正误开发送者私聊。
 *  - 陷阱: 扩展独立于主进程运行, 不依赖 TDLib/单例 (此时未启动);
 *    华为侧实际透传字段名以 AGC 真机为准 — 载荷字段名双候选降级 (snake_case/camelCase),
 *    解析失败 → wantAgent 参数为空 → 冷启动主界面兜底 (与旧行为一致)。
 */
import { pushCommon, RemoteNotificationExtensionAbility } from '@kit.PushKit';
import { common } from '@kit.AbilityKit';
import { Logger } from '@tgoh/utils';

const L: Logger = Logger.module('RemoteNotificationExtAbility');

/** 载荷数字字段提取 (R50 A4): 兼容 number/数字字符串 (JSON 透传数值形态不固定);
 *  缺失/非法回落 0 — 调用方按 0 判定不携带, 不阻断通知展示 */
function numOf(v: Object | undefined): number {
  if (v === undefined || v === null) return 0;
  const n = Number(v);
  return isNaN(n) ? 0 : n;
}

export default class RemoteNotificationExtAbility extends RemoteNotificationExtensionAbility {
  async onReceiveMessage(
    remoteNotificationInfo: pushCommon.RemoteNotificationInfo
  ): Promise<pushCommon.RemoteNotificationContent> {
    // 兜底文案 (华为侧已解析字段; Telegram 载荷格式待真机确认, 见 docs/pitfalls/kit-pushkit.md §3.2)
    // 'Telegram' 品牌名保持字面量; '新消息' 资源化取词 — 扩展独立进程运行, 经 extension
    // context 的 resourceManager 同步取 entry 资源 (getStringByNameSync 裸资源名, 官方
    // js-apis-resource-manager.md getStringByNameSync 示例同款, API 9+), 随应用语言切换;
    // 资源缺失/解析异常抛错 → 回退中文字面量, 不阻塞通知展示
    let title: string = 'Telegram';
    let text: string = '新消息';
    try {
      // 扩展 context (hms d.ts 链) 未声明 resourceManager — 经 stage 基类 Context 上转取用 (运行时同一资源表)
      const rm: common.Context = this.context as common.Context;
      text = rm.resourceManager.getStringByNameSync('new_message');
    } catch (e) {
      // 资源取词失败 → 保持中文字面量兜底
    }
    // R50 A4 (R48 B06-03): 点击直达会话参数 — 0 = 载荷未解析出会话 → 冷启动主界面兜底
    let chatId: number = 0;
    let messageId: number = 0;
    try {
      // RemoteNotificationInfo.data 为类型化字段 (PushPayload.data: string), 直接访问替代索引
      const raw: string = remoteNotificationInfo.data;
      if (raw && raw.length > 0) {
        const parsed: Record<string, Object> = JSON.parse(raw) as Record<string, Object>;
        // 官方示例载荷形态: JSON.parse(data)?.notification (title/body) — 对齐样例解析
        const notif: Record<string, Object> | undefined = parsed['notification'] as Record<string, Object> | undefined;
        if (notif) {
          if (typeof notif['title'] === 'string' && (notif['title'] as string).length > 0) {
            title = notif['title'] as string;
          }
          const body: string = (notif['body'] ?? notif['text'] ?? '') as string;
          if (body.length > 0) {
            text = body;
          }
        }
        // Telegram 服务端推送载荷结构 (安卓 PushListenerController.java:164-445 实证):
        // 顶层 loc_key + custom 子对象 {chat_id(基本群)/channel_id(频道/超级群)/from_id(私聊)/msg_id};
        // 候选源顺序: custom → 顶层 → notification (华为侧实际透传形态以 AGC 真机为准);
        // 字段名候选: snake_case 优先, camelCase 兼容 (同 PushKitService.isDedupHit 双候选范式)
        const customRaw: Object | undefined = parsed['custom'];
        const custom: Record<string, Object> | undefined =
          (typeof customRaw === 'object' && customRaw !== null && !(customRaw instanceof Array))
            ? customRaw as Record<string, Object>
            : undefined;
        const sources: (Record<string, Object> | undefined)[] = [custom, parsed, notif];
        let channelId: number = 0;
        let fromId: number = 0;
        let chatIdRaw: number = 0;
        for (const s of sources) {
          if (!s) continue;
          if (channelId === 0) channelId = numOf(s['channel_id'] ?? s['channelId']);
          if (fromId === 0) fromId = numOf(s['from_id'] ?? s['fromId']);
          if (chatIdRaw === 0) chatIdRaw = numOf(s['chat_id'] ?? s['chatId']);
          if (messageId === 0) messageId = numOf(s['msg_id'] ?? s['message_id'] ?? s['messageId']);
        }
        // legacy peer id → TDLib td_api chat_id (本地 Dialogs/History 缓存键, 与通知链 chatId
        // 同语义; TDLib 内部 DialogId 编码: 用户=user_id / 基本群=-chat_id / 频道·超级群=
        // -(1000000000000+channel_id), 见 td/td/telegram/DialogId.h:82-88; 应用侧负 chat_id
        // 实证见 mapper/Media.ets:450):
        // 按消息类型互斥判定 (R52 X24, 修正 47-e2e-flow P1-2): 频道/超级群=channel_id;
        // 基本群=chat_id; 私聊=from_id。基本群消息载荷同时携带发送者 from_id 与群 chat_id,
        // 原 from_id 优先会误开发送者私聊 — chat_id 存在即群类型标识, 必须先于 from_id
        // 判定 (对齐安卓 PushListenerController 按消息类型分支语义; 字段形态仍以 AGC 真机为准)
        if (channelId > 0) {
          chatId = -(1000000000000 + channelId);
        } else if (chatIdRaw > 0) {
          chatId = -chatIdRaw;
        } else if (fromId > 0) {
          chatId = fromId;
        }
      }
    } catch (e) {
      // 非 JSON / 结构不符 — 用兜底文案, 不影响通知展示
    }
    L.info('PushKitExt: onReceiveMessage title=%{public}s textLen=%{public}d chatId=%{public}d msgId=%{public}d',
      title, text.length, chatId, messageId);
    // 载荷含 chatId → 点击直达会话: wantAgent 参数 → EntryAbility 冷启动 pendingWant →
    // onWindowStageCreate 恢复后 WantDispatcher.processWant 默认分支消费 {chatId,messageId}
    // → 打开链唯一入口 UiStore.openChat 跳转 + 定位消息 (契约 §4.2; 消费端
    // commons/core/system/WantDispatcher.ets:124 已直调 UiStore.openChat, 无 post(OpenChat));
    // 无 chatId → 参数为空, 冷启动主界面 (TDLib 恢复后补流, 与旧行为一致)
    const parameters: Record<string, Object> = {};
    if (chatId !== 0) {
      parameters['chatId'] = chatId;
      parameters['messageId'] = messageId;
    }
    return {
      title: title,
      text: text,
      badgeNumber: 0,
      setBadgeNumber: 0,
      wantAgent: {
        abilityName: 'EntryAbility',
        parameters: parameters
      }
    };
  }
}

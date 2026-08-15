/**
 * 键盘按钮动作处理 (拆分自 pc/history/MessageRowContent.ets, R37 FIX-18)。
 * 职责: 内联/回复键盘按钮点击路由 (handleKeyboardButton: text/url/login/webapp/callback/
 * switch/callback_pwd/buy/game/request_phone/request_location/request_poll/request_users/
 * request_chat 12 类 kind 分支) + bot 链接打开链 (openBotUrl/openExternalUrl/loginUrlOf/
 * hostOfUrl) + 23-3 Request* 按钮弹窗选择器 (RequestLocation/Users/Chat Body 组件,
 * openCustomDialog 自定义弹窗承载)。
 * 与 MessageRowContent.ets 的关系: 原文件 re-export handleKeyboardButton 保持外部
 * import 路径不变; openBotUrl 由原文件 SponsorCard (赞助消息行动按钮) 继续消费。
 * 全部渲染状态/回调经参数传递, 不读写组件状态。
 */
import { TGMessage, TGKeyboardButton, TDLibService, NotificationCenter, TGEvent, TGLinkRouter, Dialogs, IntentRouter, RouteResult, History } from '@tgoh/core';
import { ChatFacade } from '@tgoh/core';
import { callbackLockHas, callbackLockAdd, callbackLockDelete } from '../../ui/panels/TGInlineKeyboard';
import { rsText } from '../../message/row/MessageRowMenus';
import { showConfirmDialog, TGVAvatar } from '@tgoh/uicomponents';
import { common } from '@kit.AbilityKit';
import { UIContext } from '@kit.ArkUI';

/**
 * 打开 bot 按钮提供的链接 (url kind 按钮与 callback 回包 url 分支共用):
 * 站内 t.me/tg:// 链接经 TGLinkRouter 应用内跳转 (解析失败 toast 提示), 其余经 IntentRouter
 * 单入口交系统默认浏览器打开 (forceExternal=false, 失败 toast 提示)。
 */
export function openBotUrl(uiContext: UIContext, url: string): void {
  try {
    // getHostContext (官方语义): UIContext 取宿主 UIAbilityContext — 系统能力均由 Ability 上下文发起;
    // 组件销毁后可能不可用, 外层 try/catch 兜底
    const ctx = uiContext.getHostContext() as common.UIAbilityContext;
    // 普通 http(s) 经 IntentRouter 单入口 → 系统默认应用打开 (不弹选择器)
    const openBrowser = (): void => {
      IntentRouter.getInstance().route(url, { context: ctx, from: 'bubble' }).catch(() => {});
    };
    TGLinkRouter.open(url, ctx).then((handled: boolean) => {
      if (!handled) {
        // 站内链接 (t.me/tg://) 解析失败: toast 提示而非静默跳浏览器; 普通链接照常浏览器
        if (TGLinkRouter.isTelegramLink(url)) {
          // getPromptAction().showToast (官方语义): 应用内轻提示; getPromptAction 为 UIContext
        // 获取 PromptAction 的官方入口 (组件内经 getUIContext(), 绑定窗口生命周期)
        uiContext.getPromptAction().showToast({ message: rsText(uiContext, 'open_chat_internal_failed', '无法在应用内打开该会话') });
        } else {
          openBrowser();
        }
      }
    }).catch(() => {
      openBrowser();
    });
  } catch (e) {
    // 无浏览器时静默
  }
}

/**
 * 23-4: LoginUrl 授权链接浏览器直开 (IntentRouter forceExternal 单入口)。
 * 与 openBotUrl 的差异: 不经过 TGLinkRouter 站内解析 — 登录授权 url
 * (https://t.me/... 带授权参数) 必须由系统浏览器承载, 站内跳转会破坏授权流程。
 * 失败降级: 路由失败 (无浏览器/无匹配应用) → toast 提示 (复用 shared_open_link_failed)。
 */
function openExternalUrl(uiContext: UIContext, url: string): void {
  // IntentRouter forceExternal=true 跳过内部链接解析, 直走系统浏览器 (保登录授权语义)
  try {
    const ctx = uiContext.getHostContext() as common.UIAbilityContext;
    IntentRouter.getInstance().route(url, { context: ctx, from: 'bubble', forceExternal: true }).then((r: RouteResult) => {
      if (!r.handled) {
        uiContext.getPromptAction().showToast({ message: rsText(uiContext, 'shared_open_link_failed', '无法打开链接') });
      }
    }).catch(() => {
      uiContext.getPromptAction().showToast({ message: rsText(uiContext, 'shared_open_link_failed', '无法打开链接') });
    });
  } catch (e) {
    uiContext.getPromptAction().showToast({ message: rsText(uiContext, 'shared_open_link_failed', '无法打开链接') });
  }
}

/** 23-4: getLoginUrlInfo 返回 url 优先; info['url'] 可能为空串 (?? 兜底不到空串), 空则回退按钮原始 data */
function loginUrlOf(info: Record<string, Object>, fallbackUrl: string): string {
  const u: string = String(info['url'] ?? '');
  return u.length > 0 ? u : fallbackUrl;
}

/** 23-4: 从 url 提取 host 段 (域名展示兜底): 去 scheme 后截到首个 / ? # 之前; 解析失败返回原串 */
function hostOfUrl(url: string): string {
  const noScheme: string = url.replace(/^[a-zA-Z][a-zA-Z0-9+.-]*:\/\//, '');
  const cut: number = noScheme.search(/[/?#]/);
  if (cut >= 0) {
    return noScheme.substring(0, cut);
  }
  return noScheme;
}

/** 键盘按钮点击 (内联回调路由 + 回复键盘 text 按钮发送) */
export async function handleKeyboardButton(uiContext: UIContext, msg: TGMessage, btn: TGKeyboardButton): Promise<void> {
  if (btn.kind === 'text') {
    // 回复键盘 text 按钮 (replyMarkupShowKeyboard + keyboardButtonTypeText, td_api.h:27988/16919):
    // 点击 = 发送按钮文本消息 (tdesktop BotKeyboardView 语义)。
    // 键盘清除按 oneTime 旗标分支 (R52 X17, P3-2 方案落地):
    //  - oneTime=true: 键盘使用一次后须清除 — 随消息附 replyMarkupRemoveKeyboard
    //    (td_api.h:27953), Bot API 语义: 点击回复键盘按钮后键盘收起;
    //  - is_persistent=true 或普通键盘: 不附清除载荷, 键盘保持 (常驻键盘由 bot 下一条
    //    replyMarkupShowKeyboard 重新带出 / updateChatReplyMarkup 驱动移除, tdesktop 同款)。
    // 载荷经 sendMessage.reply_markup (td_api.h:58501) 透传, TDLibService.sendMessage 末参
    // R10 23-1 已扩展支持; 模型旗标由 mapper 承载 (Models.ets TGReplyMarkup.oneTime)。
    if (btn.text.length === 0) {
      return;
    }
    try {
      // replyMarkupRemoveKeyboard {is_personal}: false=按 bot 键盘整体移除 (常规语义, 多端一致)
      // 仅 one_time 键盘附清除; 消息无 replyMarkup/旗标未知时不附 (避免误清常驻键盘)
      let removeMarkup: Record<string, Object> | null = null;
      if (msg.replyMarkup !== undefined && msg.replyMarkup.oneTime === true) {
        removeMarkup = { '@type': 'replyMarkupRemoveKeyboard', 'is_personal': false };
      }
      // W4 (B10 跨文件同类, R11/StickerBubble:257 范式): 发送即消费回复态 — 快照 composeState
      // 经 History 公开访问器 getComposeState() 读取 (本文件无 composeState 镜像), 仅回复态
      // (mode===1) 取 targetId 透传 sendMessage 第 3 参 replyToMessageId (TDLibService.sendMessage
      // 已支持 replyToMessageId>0 附 inputMessageReplyToMessage), 随即 cancelCompose — 防回复条
      // 残留、下一条消息误挂旧 reply_to; 编辑态 (mode===2) 不得把被编辑消息 id 当 reply_to 误挂
      const cs = History.getInstance().getComposeState();
      const replyToMsgId: number = cs.mode === 1 ? cs.targetId : 0;
      if (replyToMsgId > 0) {
        History.getInstance().cancelCompose();
      }
      await TDLibService.getInstance().sendMessage(msg.dialogId, btn.text, replyToMsgId, 0, false, [], false, '', -1, null, removeMarkup);
    } catch (e) {
      uiContext.getPromptAction().showToast({ message: rsText(uiContext, 'send_failed', '发送失败') });
    }
    return;
  }
  if (btn.kind === 'url' && btn.data.length > 0) {
    // t.me/tg:// 站内链接应用内跳转, 其余交给系统浏览器
    // (23-2: 逻辑抽取至 openBotUrl, 与 callback 回包 url 分支共用同一条打开链)
    openBotUrl(uiContext, btn.data);
    return;
  }
  if (btn.kind === 'login' && btn.data.length > 0) {
    // 23-4: LoginUrl 按钮 — 先 getLoginUrlInfo 判定是否需要用户确认授权 (tl:12790-12794)。
    // 按钮 id 缺失 (老数据/映射缺口): 按普通 URL 按钮降级处理。
    const loginButtonId: number = btn.id ?? 0;
    if (loginButtonId <= 0) {
      openBotUrl(uiContext, btn.data);
      return;
    }
    try {
      const info = await TDLibService.getInstance().getLoginUrlInfo(msg.dialogId, msg.id, loginButtonId);
      const infoType = String(info['@type'] ?? '');
      if (infoType === 'loginUrlInfoOpen') {
        // loginUrlInfoOpen (tl:3819): 无需用户确认 (skip_confirmation 语义: TDLib 已判定
        // 可信链接) — 浏览器直开带授权参数的 url (不经 TGLinkRouter)
        openExternalUrl(uiContext, loginUrlOf(info, btn.data));
      } else if (infoType === 'loginUrlInfoRequestConfirmation') {
        // loginUrlInfoRequestConfirmation (tl:3826): 需用户确认 — 域名醒目置顶作为标题
        // (tdesktop LoginUrlBox 同款: 用户先看清授权对象), 正文为登录请求句 + bot 写权限声明。
        const domain: string = String(info['domain'] ?? '');
        const targetUrl: string = loginUrlOf(info, btn.data);
        // 域名缺失 (老数据/异常响应): 回退 url host 提取, 再空则回退通用标题文案
        let title: string = domain.length > 0 ? domain : hostOfUrl(targetUrl);
        if (title.length === 0) {
          title = rsText(uiContext, 'login_url_confirm_title', '通过此链接登录');
        }
        let message: string = rsText(uiContext, 'login_url_confirm_text', '站点请求通过你的 Telegram 账号登录');
        if (info['request_write_access'] === true) {
          // request_write_access (tl:3826): bot 将获得向用户发送消息的权限, 安全敏感必须明示
          message += '\n' + rsText(uiContext, 'login_url_confirm_write', '该服务还请求发送消息的权限');
        }
        const ok: boolean = await showConfirmDialog(uiContext, {
          title: title,
          message: message,
          confirmText: rsText(uiContext, 'open_btn', '打开'),
          danger: false
        });
        if (ok) {
          openExternalUrl(uiContext, targetUrl);
        }
        // 取消行为: 取消/点遮罩/返回键 → showConfirmDialog resolve false → 不打开、不跳转、无残留提示
      } else {
        // 未知信息类型: 按普通 URL 处理
        openBotUrl(uiContext, btn.data);
      }
    } catch (e) {
      // getLoginUrlInfo 报错 → 按普通 URL 按钮处理 (tl:12797)
      openBotUrl(uiContext, btn.data);
    }
    return;
  }
  if (btn.kind === 'webapp' && btn.data.length > 0) {
    // 先调 getWebAppUrl 拿带 launch 参数的 URL (bot 识别登录态),
    // 失败降级直开原始 url
    // bot id: 优先 viaBotId (inline 模式消息); bot 直发消息时 via_bot_user_id=0, mapper 回填的 fromId 才是 bot
    const botId = msg.viaBotId > 0 ? msg.viaBotId : (msg.fromId > 0 ? msg.fromId : 0);
    TDLibService.getInstance().getWebAppUrl(botId, btn.data).then((finalUrl: string) => {
      NotificationCenter.getInstance().post(TGEvent.WebAppOpen, finalUrl);
    }).catch(() => {
      NotificationCenter.getInstance().post(TGEvent.WebAppOpen, btn.data);
    });
    return;
  }
  if (btn.kind === 'callback' && btn.data.length > 0) {
    // 23-2b: in-flight 锁防连点 (共享注册表 callbackLock*, 同 R11 键契约) —
    // 同一按钮请求进行中重复点击直接忽略; 按钮 loading 视觉 (转圈+置灰) 由
    // TGInlineKeyboard 订阅注册表自动呈现, R11 临时「处理中…」toast 已被视觉态替代
    const lockKey = String(msg.dialogId) + ':' + String(msg.id) + ':' + btn.data;
    if (callbackLockHas(lockKey)) {
      return;
    }
    callbackLockAdd(lockKey);
    try {
      const res = await TDLibService.getInstance()
        .getCallbackQueryAnswer(msg.dialogId, msg.id, btn.data);
      // callbackQueryAnswer (td_api.h:3536): text / show_alert / url 三分支,
      // 按 tdesktop 语义: url 非空 → 确认后打开; 否则 show_alert → 弹窗; 否则 toast
      const t = res['text'] as string | undefined;
      const showAlert = res['show_alert'] === true;
      const url = res['url'] as string | undefined;
      if (url !== undefined && url.length > 0) {
        // url 分支: 确认后打开 (复用 B8 确认链 — showConfirmDialog 与 WebAppPanel
        // 打开前安全确认同款; bot 提供的链接一律先经用户确认再出应用)
        const ok: boolean = await showConfirmDialog(uiContext, {
          title: rsText(uiContext, 'msground_open_link_q', '打开链接?'),
          message: '「' + btn.text + rsText(uiContext, 'msground_ext_link_suffix', '」请求打开外部链接:\n') + url,
          confirmText: rsText(uiContext, 'open_btn', '打开'),
          danger: false
        });
        if (ok) {
          openBotUrl(uiContext, url);
        }
      } else if (showAlert) {
        // show_alert 分支: promptAction.showDialog 弹窗展示 (单按钮确定;
        // 点外/返回键关闭走 catch, 按取消处理不悬挂)
        // showDialog (官方语义): 返回 Promise<ShowDialogSuccessResponse>, 点击按钮经
        // res.index 取下标 (0 起); 点遮罩/返回键关闭走 reject → 必须挂 catch
        await uiContext.getPromptAction().showDialog({
          title: rsText(uiContext, 'msground_notice', '提示'),
          message: (t !== undefined && t.length > 0) ? t : btn.text,
          buttons: [{ text: rsText(uiContext, 'ok', '确定'), color: $r('app.color.pc_accent') }],
        }).catch(() => {});
      } else {
        uiContext.getPromptAction().showToast({ message: (t !== undefined && t.length > 0) ? t : '✓' });
      }
    } catch (e) {
      uiContext.getPromptAction().showToast({ message: rsText(uiContext, 'msground_request_failed', '请求失败') });
    } finally {
      // 完成/失败均释放锁 (通知 UI 解除按钮 loading 视觉), 允许再次点击
      callbackLockDelete(lockKey);
    }
    return;
  }
  if (btn.kind === 'switch' && btn.data.length > 0) {
    // switchInline 按钮 → 预填输入框 (@bot 内联查询), 与 bot_command 同链路 (TGEvent 305)。
    // 载荷带尾随空格: 预填后用户继续输入查询词 (R26-F4-2 语义归位 — 空格由投递方携带,
    // Composer.prefillCb 已改为原样消费; 深链 text 预填不带空格)
    NotificationCenter.getInstance().post(TGEvent.ComposerPrefill, btn.data + ' ');
    return;
  }
  if (btn.kind === 'callback_pwd') {
    uiContext.getPromptAction().showToast({ message: rsText(uiContext, 'msground_btn_pwd_confirm', '该按钮需在 Telegram 客户端中完成密码确认') });
    return;
  }
  if (btn.kind === 'buy') {
    // 支付按钮 (messageInvoice): 未接真实支付表单/凭证链路; 直调 send 发 sendPaymentForm 会
    // 误用已保存凭证造成真实扣款 (蜂群审计 P1) → 保持安全提示, 待 getPaymentForm 全链路
    // 验证通过后再放开
    uiContext.getPromptAction().showToast({ message: rsText(uiContext, 'msground_pay_unsupported', 'TGOH 暂不支持应用内支付，请在其他客户端完成') });
    return;
  }
  if (btn.kind === 'game') {
    // 游戏 WebView — 复用 WebAppPanel 挂载链路。
    // 链接格式 https://t.me/<botUsername>?game=<short_name> (tdesktop share_box 同款);
    // bot id: 优先 viaBotId (inline 模式消息); bot 直发消息时 via_bot_user_id=0, mapper 回填的 fromId 才是 bot (与 webapp 分支同款兜底)
    const botId = msg.viaBotId > 0 ? msg.viaBotId : (msg.fromId > 0 ? msg.fromId : 0);
    const shortName = msg.gameShortName ?? '';
    if (shortName.length > 0 && botId > 0) {
      // 38-7: 开始游戏前上报「正在玩游戏」动作 (chatActionStartPlayingGame, td_api.h:4144
      // 无字段; 对方标题/列表状态显示「正在玩游戏」, 服务端 5s 自动过期 — 一次上报即可,
      // 与 tdesktop 同款; GameBubble 整卡入口同款接线, R20 闭环)
      TDLibService.getInstance().reportPlayingGame(msg.dialogId).catch(() => {});
      ChatFacade.get().getUser(botId).then((u: Record<string, Object>): void => {
        const un = (u['username'] as string) ?? '';
        if (un.length > 0) {
          NotificationCenter.getInstance().post(TGEvent.WebAppOpen, 'https://t.me/' + un + '?game=' + shortName);
        } else {
          uiContext.getPromptAction().showToast({ message: rsText(uiContext, 'game_unsupported', 'TGOH 暂不支持游戏，请在其他客户端打开') });
        }
      }).catch(() => {
        uiContext.getPromptAction().showToast({ message: rsText(uiContext, 'game_unsupported', 'TGOH 暂不支持游戏，请在其他客户端打开') });
      });
    } else {
      uiContext.getPromptAction().showToast({ message: rsText(uiContext, 'game_unsupported', 'TGOH 暂不支持游戏，请在其他客户端打开') });
    }
    return;
  }
  if (btn.kind === 'request_phone') {
    // 23-3 RequestPhone: 确认弹窗 → 发送自己的号码 (tdesktop 语义: 发送一条联系人消息,
    // inputMessageContact, td_api.h:5825)。TDLib 无 request 按钮专用函数 — sharePhoneNumber
    // (td_api.tl:14381) 仅限互相关注的联系人 (chatActionBarSharePhoneNumber 场景), 不适用 bot。
    const okPhone: boolean = await showConfirmDialog(uiContext, {
      title: rsText(uiContext, 'msground_share_phone', '分享手机号'),
      message: '「' + btn.text + rsText(uiContext, 'msground_phone_req_suffix', '」请求获取你的手机号，确认后将发送给对方'),
      confirmText: rsText(uiContext, 'share', '分享'),
      danger: false
    });
    if (!okPhone) {
      return;
    }
    try {
      const me = await TDLibService.getInstance().getMe();
      const phone = (me['phone_number'] as string) ?? '';
      if (phone.length === 0) {
        uiContext.getPromptAction().showToast({ message: rsText(uiContext, 'msground_phone_not_bound', '当前账号未绑定手机号，无法分享') });
        return;
      }
      const firstName = (me['first_name'] as string) ?? '';
      const lastName = (me['last_name'] as string) ?? '';
      // W4 (B10 跨文件同类, R11/StickerBubble:257 范式): 发送即消费回复态 — 快照 composeState
      // 经 History 公开访问器 getComposeState() 读取 (本文件无 composeState 镜像), 仅回复态
      // (mode===1) 取 targetId 透传 sendContact 第 5 参 replyToMessageId (TDLibService.sendContact
      // 已支持 replyToMessageId>0 附 inputMessageReplyToMessage), 随即 cancelCompose — 防回复条
      // 残留、下一条文本消息误挂旧 reply_to; 编辑态 (mode===2) 不得把被编辑消息 id 当 reply_to 误挂
      const cs = History.getInstance().getComposeState();
      const replyToMsgId: number = cs.mode === 1 ? cs.targetId : 0;
      if (replyToMsgId > 0) {
        History.getInstance().cancelCompose();
      }
      await TDLibService.getInstance().sendContact(msg.dialogId, phone, firstName, lastName, replyToMsgId);
      uiContext.getPromptAction().showToast({ message: rsText(uiContext, 'msground_phone_sent', '已发送手机号') });
    } catch (e) {
      uiContext.getPromptAction().showToast({ message: rsText(uiContext, 'send_failed', '发送失败') });
    }
    return;
  }
  if (btn.kind === 'request_location') {
    // 23-3 RequestLocation: 简化位置对话框 (经纬度输入 → TDLibService.sendLocation,
    // 与输入区位置发送链 ComposerAttach.sendLocationInput 同链路, inputMessageLocation
    // td_api.h:5866), 复用位置发送链而非另建链路。
    openRequestLocationPicker(uiContext, msg.dialogId);
    return;
  }
  if (btn.kind === 'request_poll') {
    // 23-3 RequestPoll: 打开投票创建面板 (TGPollComposer)。挂载点在 Composer (showPollPanel),
    // 本文件无权限直挂 → 经事件总线联动 (TGEvent.PollCreateRequest=319 + Composer 订阅,
    // 见 report-R13-request 联动待办)。预填载荷预留: {forceQuiz:boolean}, mapper 现未承载
    // keyboardButtonTypeRequestPoll 的 force_regular/force_quiz 旗标 (P3)。
    // R32 FIX-C5: 载荷字面量显式类型 (arkts-no-untyped-obj-literals; 消费方 Composer.pollCreateCb
    // 按 (payload as Record<string, Object>)['forceQuiz'] 读取, 显式 Record 注解后契约不变)
    const pollPayload: Record<string, Object> = { 'forceQuiz': false };
    NotificationCenter.getInstance().post(TGEvent.PollCreateRequest, pollPayload);
    return;
  }
  if (btn.kind === 'request_users' || btn.kind === 'request_chat') {
    // 23-3 RequestUsers/RequestChat: 简化选择器 (联系人列表/会话列表) → shareUsersWithBot /
    // shareChatWithBot (td_api.h:62100/62053)。source = 按钮所在消息 keyboardButtonSourceMessage
    // (td_api.h:16877, chat_id/message_id); button_id = 按钮 id (mapper 已写入 data);
    // only_check=false 直接分享, 不符合 bot 要求的目标由服务端拒绝 → toast 提示。
    const buttonId = Number(btn.data);
    if (!Number.isFinite(buttonId) || buttonId <= 0) {
      uiContext.getPromptAction().showToast({ message: rsText(uiContext, 'msground_btn_invalid', '按钮数据无效') });
      return;
    }
    if (btn.kind === 'request_users') {
      openRequestUsersPicker(uiContext, msg.dialogId, msg.id, buttonId);
    } else {
      openRequestChatPicker(uiContext, msg.dialogId, msg.id, buttonId);
    }
    return;
  }
  uiContext.getPromptAction().showToast({ message: rsText(uiContext, 'msground_btn_unsupported', '暂不支持该按钮类型') });
}

// ==================== 23-3 Request* 按钮 (弹窗选择器) ====================

/** 当前 Request* 选择器弹窗 id (一次仅一个; openCustomDialog 异步返回后写入, 供 closeCustomDialog 关闭) */
let requestPickerDialogId: number = 0;

/**
 * 关闭当前 Request* 选择器弹窗 (openCustomDialog 异步返回前 id=0 静默跳过; 关闭后置 0 防重复关闭报错)。
 * 点遮罩关闭 (autoCancel) 后弹窗已销毁但 id 残留 — 下次打开被新 id 覆盖, 无副作用。
 */
function closeRequestPickerDialog(uiContext: UIContext): void {
  if (requestPickerDialogId > 0) {
    try {
      uiContext.getPromptAction().closeCustomDialog(requestPickerDialogId); // 12+: 同步关闭自定义弹窗 (兼容基线 API 22)
    } catch (e) {
      // 弹窗已销毁/关闭: 静默
    }
    requestPickerDialogId = 0;
  }
}

/** 23-3 Request* 弹窗内容参数 (单对象收敛: @Builder 按引用传递要求恰好一个参数) */
class RequestPickerContentParams {
  mode: string = '';   // 'location' | 'users' | 'chat'
  chatId: number = 0;
  messageId: number = 0;
  buttonId: number = 0;
  onDone: () => void = () => {};
}

/** 23-3 Request* 弹窗内容分发 (按 mode 实例化对应 Body 组件) */
@Builder
function requestPickerDialogContent(p: RequestPickerContentParams) {
  if (p.mode === 'location') {
    RequestLocationBody({ chatId: p.chatId, onDone: p.onDone })
  } else if (p.mode === 'users') {
    RequestUsersBody({ chatId: p.chatId, messageId: p.messageId, buttonId: p.buttonId, onDone: p.onDone })
  } else {
    RequestChatBody({ chatId: p.chatId, messageId: p.messageId, buttonId: p.buttonId, onDone: p.onDone })
  }
}

/** 23-3 RequestLocation 入口: 简化经纬度输入对话框 (复用位置发送链 sendLocation) */
function openRequestLocationPicker(uiContext: UIContext, chatId: number): void {
  const p = new RequestPickerContentParams();
  p.mode = 'location';
  p.chatId = chatId;
  p.onDone = (): void => { closeRequestPickerDialog(uiContext); };
  uiContext.getPromptAction().openCustomDialog({ // 12+: 自定义弹窗 (官方示例 builder 箭头内调全局 @Builder 模式)
    // 官方语义: 返回 Promise<number> (dialogId), 关闭须经同 UIContext 的
    // closeCustomDialog(dialogId); autoCancel=true 点遮罩自动关闭
    builder: (): void => { requestPickerDialogContent(p) },
    autoCancel: true,
    width: 340,
    height: 300,
    cornerRadius: 14,
  }).then((id: number) => {
    requestPickerDialogId = id;
  }).catch(() => {
    // 打开失败 (极少): 静默
  });
}

/** 23-3 RequestUsers 入口: 联系人选择器 → shareUsersWithBot */
function openRequestUsersPicker(uiContext: UIContext, chatId: number, messageId: number, buttonId: number): void {
  const p = new RequestPickerContentParams();
  p.mode = 'users';
  p.chatId = chatId;
  p.messageId = messageId;
  p.buttonId = buttonId;
  p.onDone = (): void => { closeRequestPickerDialog(uiContext); };
  uiContext.getPromptAction().openCustomDialog({
    builder: (): void => { requestPickerDialogContent(p) },
    autoCancel: true,
    width: 380,
    height: 480,
    cornerRadius: 14,
  }).then((id: number) => {
    requestPickerDialogId = id;
  }).catch(() => {
    // 打开失败 (极少): 静默
  });
}

/** 23-3 RequestChat 入口: 会话选择器 → shareChatWithBot */
function openRequestChatPicker(uiContext: UIContext, chatId: number, messageId: number, buttonId: number): void {
  const p = new RequestPickerContentParams();
  p.mode = 'chat';
  p.chatId = chatId;
  p.messageId = messageId;
  p.buttonId = buttonId;
  p.onDone = (): void => { closeRequestPickerDialog(uiContext); };
  uiContext.getPromptAction().openCustomDialog({
    builder: (): void => { requestPickerDialogContent(p) },
    autoCancel: true,
    width: 380,
    height: 480,
    cornerRadius: 14,
  }).then((id: number) => {
    requestPickerDialogId = id;
  }).catch(() => {
    // 打开失败 (极少): 静默
  });
}

/** 23-3 Request* 选择器数据行 (联系人/会话共用) */
interface RequestPickerRow {
  id: number;
  title: string;
  subtitle: string;
  uri: string;
}

/** 23-3 RequestLocation 对话框内容: 经纬度输入 → sendLocation (与输入区位置发送链同链路) */
@ComponentV2
struct RequestLocationBody {
  @Param chatId: number = 0;
  @Param onDone: () => void = () => {};
  @Local lat: string = '';
  @Local lng: string = '';
  /** 发送中 (防连点; 失败解锁, 成功随弹窗关闭) */
  @Local sending: boolean = false;

  private sendLocationNow(): void {
    if (this.sending) return;
    const latTxt = this.lat.trim();
    const lngTxt = this.lng.trim();
    const latNum = Number(latTxt);
    const lngNum = Number(lngTxt);
    if (latTxt.length === 0 || lngTxt.length === 0 || !Number.isFinite(latNum) || !Number.isFinite(lngNum)
      || latNum < -90 || latNum > 90 || lngNum < -180 || lngNum > 180) {
      this.getUIContext().getPromptAction().showToast({ message: rsText(this.getUIContext(), 'msground_invalid_coords', '请输入有效的经纬度') });
      return;
    }
    this.sending = true;
    // 复用位置发送链: TDLibService.sendLocation → inputMessageLocation (td_api.h:5866),
    // 与 ComposerAttach.sendLocationInput 同款载荷 (horizontal_accuracy=0)
    // W4 (B10 跨文件同类, R11/StickerBubble:257 范式): 发送即消费回复态 — 快照 composeState
    // 经 History 公开访问器 getComposeState() 读取 (本组件无 composeState 镜像), 仅回复态
    // (mode===1) 取 targetId 透传 sendLocation 第 5 参 replyToMessageId (第 4 参
    // horizontalAccuracy 保持 0; TDLibService.sendLocation 已支持 replyToMessageId>0 附
    // inputMessageReplyToMessage), 随即 cancelCompose — 防回复条残留、下一条消息误挂旧
    // reply_to; 编辑态 (mode===2) 不得把被编辑消息 id 当 reply_to 误挂
    const cs = History.getInstance().getComposeState();
    const replyToMsgId: number = cs.mode === 1 ? cs.targetId : 0;
    if (replyToMsgId > 0) {
      History.getInstance().cancelCompose();
    }
    TDLibService.getInstance().sendLocation(this.chatId, latNum, lngNum, 0, replyToMsgId).then(() => {
      this.getUIContext().getPromptAction().showToast({ message: rsText(this.getUIContext(), 'msground_sent_location', '已发送位置') });
      this.onDone();
    }).catch(() => {
      this.sending = false;
      this.getUIContext().getPromptAction().showToast({ message: rsText(this.getUIContext(), 'send_failed', '发送失败') });
    });
  }

  build() {
    Column({ space: 12 }) {
      Text(rsText(this.getUIContext(), 'msground_send_location', '发送位置'))
        .fontSize(15)
        .fontWeight(FontWeight.Medium)
        .fontColor($r('app.color.pc_text'))
      TextInput({ text: this.lat, placeholder: rsText(this.getUIContext(), 'msground_lat_hint', '纬度 (latitude, -90 ~ 90)') })
        .fontSize(14)
        .height(40)
        .onChange((v: string) => { this.lat = v; })
      TextInput({ text: this.lng, placeholder: rsText(this.getUIContext(), 'msground_lng_hint', '经度 (longitude, -180 ~ 180)') })
        .fontSize(14)
        .height(40)
        .onChange((v: string) => { this.lng = v; })
      Row({ space: 12 }) {
        Blank()
        Button(rsText(this.getUIContext(), 'cancel', '取消'))
          .fontSize(14)
          .backgroundColor($r('app.color.pc_hover'))
          .fontColor($r('app.color.pc_text'))
          .onClick(() => { this.onDone(); })
        Button(this.sending ? rsText(this.getUIContext(), 'sending', '发送中…') : rsText(this.getUIContext(), 'send', '发送'))
          .fontSize(14)
          .backgroundColor($r('app.color.pc_accent'))
          .fontColor(Color.White)
          .onClick(() => { this.sendLocationNow(); })
      }
      .width('100%')
    }
    .padding(16)
    .width('100%')
    .alignItems(HorizontalAlign.Start)
    .backgroundColor($r('app.color.pc_bg'))
  }
}

/** 23-3 RequestUsers 对话框内容: 联系人列表 (getContacts → getUser) → shareUsersWithBot */
@ComponentV2
struct RequestUsersBody {
  @Param chatId: number = 0;
  @Param messageId: number = 0;
  @Param buttonId: number = 0;
  @Param onDone: () => void = () => {};
  @Local rows: RequestPickerRow[] = [];
  @Local loading: boolean = true;
  @Local failed: boolean = false;
  /** 分享中目标 id (防连点; 失败解锁, 成功随弹窗关闭) */
  @Local sharingId: number = 0;

  aboutToAppear(): void {
    this.loadContacts();
  }

  private loadContacts(): void {
    this.loading = true;
    this.failed = false;
    // getContacts 返回 contacts{user_ids[]} (int53); 逐 id getUser 取姓名/号码 (user 字段 td_api.h:39925)
    TDLibService.getInstance().getContacts().then((res: Record<string, Object>) => {
      const ids = (res['user_ids'] ?? []) as number[];
      const list: number[] = [];
      for (const v of ids) {
        const n = Number(v);
        if (Number.isFinite(n) && n > 0 && list.length < 30) {
          list.push(n);
        }
      }
      const tasks: Promise<Record<string, Object>>[] = [];
      for (const uid of list) {
        tasks.push(ChatFacade.get().getUser(uid));
      }
      return Promise.all(tasks);
    }).then((users: Record<string, Object>[]) => {
      const items: RequestPickerRow[] = [];
      for (const u of users) {
        const first = (u['first_name'] as string) ?? '';
        const last = (u['last_name'] as string) ?? '';
        const name = (first + ' ' + last).trim();
        const phone = (u['phone_number'] as string) ?? '';
        items.push({
          id: Number(u['id']),
          title: name.length > 0 ? name : rsText(this.getUIContext(), 'contacts_title', '联系人'),
          subtitle: phone.length > 0 ? phone : '',
          uri: ''
        });
      }
      this.rows = items;
      this.loading = false;
    }).catch(() => {
      this.loading = false;
      this.failed = true;
    });
  }

  private shareUser(row: RequestPickerRow): void {
    if (this.sharingId > 0) return;
    this.sharingId = row.id;
    // shareUsersWithBot (td_api.h:62100): source=按钮所在消息 keyboardButtonSourceMessage
    // (td_api.h:16877), button_id=按钮 id, only_check=false 直接分享;
    // 不符合 bot 限制 (user_is_bot/premium 等) 的目标由服务端拒绝 → toast
    // R53 Y02b: source/only_check 载荷构造已收口 TDLibService.shareUsersWithBot
    TDLibService.getInstance().shareUsersWithBot(this.chatId, this.messageId, this.buttonId, [row.id])
      .then(() => {
        this.getUIContext().getPromptAction().showToast({ message: rsText(this.getUIContext(), 'msground_contact_shared', '已分享联系人') });
        this.onDone();
      }).catch(() => {
        this.sharingId = 0;
        this.getUIContext().getPromptAction().showToast({ message: rsText(this.getUIContext(), 'msground_contact_share_failed', '分享失败，该联系人可能不符合要求') });
      });
  }

  build() {
    Column({ space: 8 }) {
      Text(rsText(this.getUIContext(), 'msground_pick_contact', '选择联系人'))
        .fontSize(15)
        .fontWeight(FontWeight.Medium)
        .fontColor($r('app.color.pc_text'))
      if (this.loading) {
        Text(rsText(this.getUIContext(), 'loading', '加载中…'))
          .fontSize(13)
          .fontColor($r('app.color.pc_text_hint'))
      } else if (this.failed) {
        Row({ space: 10 }) {
          Text(rsText(this.getUIContext(), 'load_fail', '加载失败'))
            .fontSize(13)
            .fontColor($r('app.color.pc_text_hint'))
          Button(rsText(this.getUIContext(), 'export_retry', '重试'))
            .fontSize(12)
            .backgroundColor($r('app.color.pc_hover'))
            .fontColor($r('app.color.pc_text'))
            .onClick(() => { this.loadContacts(); })
        }
      } else if (this.rows.length === 0) {
        Text(rsText(this.getUIContext(), 'no_contacts', '暂无联系人'))
          .fontSize(13)
          .fontColor($r('app.color.pc_text_hint'))
      } else {
        List({ space: 2 }) {
          ForEach(this.rows, (row: RequestPickerRow) => {
            // R32 FIX-C5: List 直子必须为 ListItem (ForEach 直接子节点被 arkts 拒绝,
            // 与 MessageReadersPanel 同范式; ListItem 透明容器, 布局逐像素不变)
            ListItem() {
              Row({ space: 10 }) {
                // R32 FIX-C5: 头像换 TGVAvatar (@ComponentV2 非 @ReusableV2 变体; 静态渲染逐像素等价:
                // uri→Image/空→首字母色块, name/uri/seed/avatarSize 参数契约同款)
                TGVAvatar({ name: row.title, uri: row.uri, seed: row.id, avatarSize: 34 })
                Column({ space: 2 }) {
                  Text(row.title)
                    .fontSize(14)
                    .fontColor($r('app.color.pc_text'))
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                  if (row.subtitle.length > 0) {
                    Text(row.subtitle)
                      .fontSize(11)
                      .fontColor($r('app.color.pc_text_hint'))
                  }
                }
                .alignItems(HorizontalAlign.Start)
                .layoutWeight(1)
                if (this.sharingId === row.id) {
                  Text(rsText(this.getUIContext(), 'msground_sharing', '分享中…'))
                    .fontSize(12)
                    .fontColor($r('app.color.pc_accent'))
                }
              }
              .width('100%')
              .padding({ left: 10, right: 10, top: 7, bottom: 7 })
              .borderRadius(8)
              .onClick(() => { this.shareUser(row); })
            }
          }, (row: RequestPickerRow) => String(row.id))
        }
        .width('100%')
        .layoutWeight(1)
      }
    }
    .padding(16)
    .width('100%')
    .height('100%')
    .alignItems(HorizontalAlign.Start)
    .backgroundColor($r('app.color.pc_bg'))
  }
}

/** 23-3 RequestChat 对话框内容: 会话列表 (Dialogs 本地缓存) → shareChatWithBot */
@ComponentV2
struct RequestChatBody {
  @Param chatId: number = 0;
  @Param messageId: number = 0;
  @Param buttonId: number = 0;
  @Param onDone: () => void = () => {};
  @Local rows: RequestPickerRow[] = [];
  /** 分享中目标 id (防连点; 失败解锁, 成功随弹窗关闭) */
  @Local sharingId: number = 0;

  aboutToAppear(): void {
    // 复用本地会话缓存 (Dialogs.getList), 免网络 N+1; 简化版不做 bot 权限预过滤,
    // 不符合条件的会话 (bot 须为管理员等) 由服务端拒绝 → toast 提示
    const items: RequestPickerRow[] = [];
    for (const d of Dialogs.getInstance().getList()) {
      const sub = d.isChannel ? rsText(this.getUIContext(), 'scope_channel', '频道') : (d.isGroup ? rsText(this.getUIContext(), 'scope_group', '群组') : rsText(this.getUIContext(), 'scope_private', '私聊'));
      items.push({ id: d.id, title: d.title, subtitle: sub, uri: d.photoUrl });
    }
    this.rows = items;
  }

  private shareChat(row: RequestPickerRow): void {
    if (this.sharingId > 0) return;
    this.sharingId = row.id;
    // shareChatWithBot (td_api.h:62053): source=按钮所在消息 keyboardButtonSourceMessage
    // (td_api.h:16877), button_id=按钮 id, only_check=false 直接分享;
    // 不满足 chat_is_channel/forum/username 等限制的会话由服务端拒绝 → toast
    // R53 Y02b: source/only_check 载荷构造已收口 TDLibService.shareChatWithBot
    TDLibService.getInstance().shareChatWithBot(this.chatId, this.messageId, this.buttonId, row.id)
      .then(() => {
        this.getUIContext().getPromptAction().showToast({ message: rsText(this.getUIContext(), 'msground_chat_shared', '已分享会话') });
        this.onDone();
      }).catch(() => {
        this.sharingId = 0;
        this.getUIContext().getPromptAction().showToast({ message: rsText(this.getUIContext(), 'msground_chat_share_failed', '分享失败，该会话可能不符合要求') });
      });
  }

  build() {
    Column({ space: 8 }) {
      Text(rsText(this.getUIContext(), 'msground_pick_chat', '选择会话'))
        .fontSize(15)
        .fontWeight(FontWeight.Medium)
        .fontColor($r('app.color.pc_text'))
      if (this.rows.length === 0) {
        Text(rsText(this.getUIContext(), 'msground_no_share_chat', '暂无可分享的会话'))
          .fontSize(13)
          .fontColor($r('app.color.pc_text_hint'))
      } else {
        List({ space: 2 }) {
          ForEach(this.rows, (row: RequestPickerRow) => {
            // R32 FIX-C5: List 直子必须为 ListItem (ForEach 直接子节点被 arkts 拒绝,
            // 与 MessageReadersPanel 同范式; ListItem 透明容器, 布局逐像素不变)
            ListItem() {
              Row({ space: 10 }) {
                // R32 FIX-C5: 头像换 TGVAvatar (@ComponentV2 非 @ReusableV2 变体; 静态渲染逐像素等价:
                // uri→Image/空→首字母色块, name/uri/seed/avatarSize 参数契约同款)
                TGVAvatar({ name: row.title, uri: row.uri, seed: row.id, avatarSize: 34 })
                Column({ space: 2 }) {
                  Text(row.title)
                    .fontSize(14)
                    .fontColor($r('app.color.pc_text'))
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                  Text(row.subtitle)
                    .fontSize(11)
                    .fontColor($r('app.color.pc_text_hint'))
                }
                .alignItems(HorizontalAlign.Start)
                .layoutWeight(1)
                if (this.sharingId === row.id) {
                  Text(rsText(this.getUIContext(), 'msground_sharing', '分享中…'))
                    .fontSize(12)
                    .fontColor($r('app.color.pc_accent'))
                }
              }
              .width('100%')
              .padding({ left: 10, right: 10, top: 7, bottom: 7 })
              .borderRadius(8)
              .onClick(() => { this.shareChat(row); })
            }
          }, (row: RequestPickerRow) => String(row.id))
        }
        .width('100%')
        .layoutWeight(1)
      }
    }
    .padding(16)
    .width('100%')
    .height('100%')
    .alignItems(HorizontalAlign.Start)
    .backgroundColor($r('app.color.pc_bg'))
  }
}

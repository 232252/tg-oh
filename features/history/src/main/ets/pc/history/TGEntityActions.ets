import { common } from '@kit.AbilityKit';
import { promptAction, UIContext } from '@kit.ArkUI';
import { pasteboard } from '@kit.BasicServicesKit';
import { TGMessage } from '@tgoh/core';
import { TGLinkRouter, IntentRouter } from '@tgoh/core';
import { TDLibService } from '@tgoh/core';
import { TextSegment, parseMediaTimestampSeconds } from '@tgoh/core';
import { UiStore } from '@tgoh/core';
import { ExternalLinkMods } from '@tgoh/core';
import { rsText } from '../../message/row/MessageRowMenus';
import { hostOf } from '../../util/UrlUtil';

/** 可点击实体动作 (url/mention/hashtag/bot_command/email/phone/bank_card/code/media_timestamp) */
export interface EntityAction {
  kind: string;
  label: string;
  value: string;
}

/** 实体动作路由: 段级点击 + 正文兜底 + 打开链接 (纯逻辑不持 UI,
 *  组件依赖经构造回调注入: ui/多选态/消息/片段缓存/外层实体路由) */
export class TGEntityActions {
  /** 链接段点击与 Text onClick 同帧互斥标记 (点击链接时抑制实体动作兜底, 防二次打开) */
  linkSpanPending: boolean = false;
  /** Span 点击与 Text onClick 同帧互斥标记 (点击 spoiler 时不触发实体动作菜单) */
  spoilerTogglePending: boolean = false;
  /** 菜单打开期间复用守卫序号 (reset 自增: 进行中的 showActionMenu 回调作废, 防误操作复用后消息) */
  private menuSeq: number = 0;
  private ui: () => UIContext;
  private isSelectMode: () => boolean;
  private getMsg: () => TGMessage;
  private getSegs: () => TextSegment[];
  private emitEntityAction: (kind: string, value: string) => void;

  constructor(
    ui: () => UIContext,
    isSelectMode: () => boolean,
    getMsg: () => TGMessage,
    getSegs: () => TextSegment[],
    emitEntityAction: (kind: string, value: string) => void
  ) {
    this.ui = ui;
    this.isSelectMode = isSelectMode;
    this.getMsg = getMsg;
    this.getSegs = getSegs;
    this.emitEntityAction = emitEntityAction;
  }

  /** 复用即清: 同帧互斥标记复位 (旧消息点击残留不得吞新消息点击);
   *  自增 menuSeq 作废菜单弹起期间的进行中回调 (组件复用后不操作新消息) */
  reset(): void {
    this.linkSpanPending = false;
    this.spoilerTogglePending = false;
    this.menuSeq++;
  }

  /** 段级点击路由: url 直开 / phone 菜单 / bank_card 菜单 / code 复制 /
   *  email 菜单 (复制/打开) / mention/hashtag/bot_command/media_timestamp 交外层路由
   *  (Span/子 Text onClick 与父级 Text/Row onClick 同帧互斥: linkSpanPending 抑制兜底, 下个事件循环复位) */
  handleSegmentClick(seg: TextSegment): void {
    // 多选模式: 段点击让位给切换选中 (不打开)
    if (this.isSelectMode()) return;
    this.linkSpanPending = true;
    setTimeout(() => { this.linkSpanPending = false; }, 0);
    const k = seg.kind;
    if (k === 'url' && seg.url.length > 0) {
      this.openUrl(seg.url);
      return;
    }
    if (k === 'email') {
      // P1: email 段菜单 (复制 / 打开邮件), 不再直开 mailto:
      this.showEmailMenu(seg.value);
      return;
    }
    if (k === 'phone') {
      // J-07: phone 段菜单 (复制 / tel: 直拨 / 反查用户)
      this.showPhoneMenu(seg.value);
      return;
    }
    if (k === 'bank_card') {
      // J-07: bank_card 段菜单 (复制 / 查询卡信息)
      this.showBankCardMenu(seg.value);
      return;
    }
    if (k === 'code') {
      // J-07: code/pre 段点击复制 (isLink 绑定见 computeSegments)
      this.copyText(seg.text, rsText(this.ui(), 'entity_code', '代码'));
      return;
    }
    if (k.length > 0) {
      // mention/hashtag/bot_command/media_timestamp: 交外层路由 (mention 带 userId 或 @文本,
      // 语义与 collectActions 一致)
      this.emitEntityAction(k, seg.value);
    }
  }

  /** 收集消息内全部可点击实体 (链接段 + mention/hashtag/bot_command/email/phone/bank_card/media_timestamp 实体;
   *  code 段不在此收集 —— 复制走段级点击直路, 防正文空白点击误触发复制) */
  private collectActions(): EntityAction[] {
    const acts: EntityAction[] = [];
    const seen: Set<string> = new Set<string>();
    const segs = this.getSegs();
    for (const s of segs) {
      if (s.isLink && s.url.length > 0) {
        const key = 'url|' + s.url;
        if (!seen.has(key)) {
          seen.add(key);
          acts.push({ kind: 'url', label: s.url, value: s.url });
        }
      }
    }
    const msg = this.getMsg();
    for (const ent of msg.entities) {
      const endIdx = Math.min(msg.text.length, ent.offset + ent.length);
      const piece = msg.text.substring(ent.offset, endIdx);
      if (piece.length === 0) continue;
      if (ent.type === 'mention' || ent.type === 'text_mention') {
        const key = 'mention|' + piece;
        if (!seen.has(key)) {
          seen.add(key);
          // text_mention 带 userId 优先; 普通 @username 走搜索
          acts.push({ kind: 'mention', label: piece, value: ent.userId > 0 ? String(ent.userId) : piece });
        }
      } else if (ent.type === 'hashtag' || ent.type === 'cashtag') {
        const key = 'hashtag|' + piece;
        if (!seen.has(key)) {
          seen.add(key);
          acts.push({ kind: 'hashtag', label: piece, value: piece });
        }
      } else if (ent.type === 'bot_command') {
        const key = 'bot_command|' + piece;
        if (!seen.has(key)) {
          seen.add(key);
          acts.push({ kind: 'bot_command', label: piece, value: piece });
        }
      } else if (ent.type === 'email') {
        const key = 'email|' + piece;
        if (!seen.has(key)) {
          seen.add(key);
          acts.push({ kind: 'email', label: piece, value: piece });
        }
      } else if (ent.type === 'phone_number') {
        const key = 'phone|' + piece;
        if (!seen.has(key)) {
          seen.add(key);
          acts.push({ kind: 'phone', label: piece, value: piece });
        }
      } else if (ent.type === 'bank_card') {
        const key = 'bank_card|' + piece;
        if (!seen.has(key)) {
          seen.add(key);
          acts.push({ kind: 'bank_card', label: piece, value: piece });
        }
      } else if (ent.type === 'media_timestamp') {
        // M15: 值=解析秒数 (段级点击与 collectActions 语义一致, 秒数由时间戳文本解析)
        const key = 'media_timestamp|' + piece;
        if (!seen.has(key)) {
          seen.add(key);
          acts.push({ kind: 'media_timestamp', label: piece, value: parseMediaTimestampSeconds(piece) });
        }
      }
    }
    return acts;
  }

  /** 正文点击兜底入口 (spoiler/链接段点击已由段级 onClick 处理, 同帧互斥标记复位后不重复执行) */
  handleEntityClick(): void {
    // 多选模式: 文本链接/实体点击让位给切换选中 (行 onClick 负责 toggle)
    if (this.isSelectMode()) return;
    if (this.spoilerTogglePending) {
      this.spoilerTogglePending = false;
      return;
    }
    if (this.linkSpanPending) {
      this.linkSpanPending = false;
      return;
    }
    const acts = this.collectActions();
    // P1-18: 正文空白点击不再兜底打开链接 (链接只能由链接段自身点击触发, 与 tdesktop 一致:
    // 正文空白无副作用); 仅非 url 实体参与兜底分发
    const nonUrl: EntityAction[] = [];
    for (const a of acts) {
      if (a.kind !== 'url') nonUrl.push(a);
    }
    if (nonUrl.length === 0) return;
    // 仅剩单个非 url 实体 (mention/hashtag/bot_command/email/phone): 直接执行
    if (nonUrl.length === 1) {
      this.dispatchEntityAction(nonUrl[0]);
      return;
    }
    // 多个非 url 实体: 弹选择菜单 (url 不进入菜单 —— 链接段自身可直开)
    this.showEntityMenu(nonUrl, 0);
  }

  /** 弹实体选择菜单 (showActionMenu 按钮最多 6 个: 超出按 5 个/页分页, "更多" 递归翻页, 不静默截断;
   *  菜单弹起期间组件复用 (reset) 后丢弃结果, 防对复用后消息误操作) */
  private showEntityMenu(items: EntityAction[], start: number): void {
    const seq = this.menuSeq;
    const total = items.length;
    const pageEnd = Math.min(start + 5, total);
    const page = items.slice(start, pageEnd);
    // 末页仅 1 项: 直接执行, 不弹单行菜单
    if (page.length === 1 && pageEnd === total) {
      this.dispatchEntityAction(page[0]);
      return;
    }
    const buttons: promptAction.Button[] = [];
    for (const a of page) {
      buttons.push({ text: a.label.length > 30 ? a.label.substring(0, 30) + '…' : a.label, color: $r('app.color.pc_text') });
    }
    const hasMore = pageEnd < total;
    if (hasMore) {
      buttons.push({ text: rsText(this.ui(), 'a11y_more', '更多') + ' (' + (total - pageEnd) + ')', color: $r('app.color.pc_text') });
    }
    // showActionMenu buttons 为 6 元组 (5 项 + 更多, 恒不超限)
    const openBtns: [promptAction.Button, promptAction.Button?, promptAction.Button?, promptAction.Button?, promptAction.Button?, promptAction.Button?] = [
      buttons[0],
      buttons.length > 1 ? buttons[1] : undefined,
      buttons.length > 2 ? buttons[2] : undefined,
      buttons.length > 3 ? buttons[3] : undefined,
      buttons.length > 4 ? buttons[4] : undefined,
      buttons.length > 5 ? buttons[5] : undefined
    ];
    this.ui().getPromptAction().showActionMenu({ title: rsText(this.ui(), 'entity_pick_open', '选择要打开的内容'), buttons: openBtns }).then((sel: promptAction.ActionMenuSuccessResponse) => {
      if (seq !== this.menuSeq) return;   // 菜单期间组件复用: 丢弃结果
      if (sel.index < 0 || sel.index >= buttons.length) return;
      if (hasMore && sel.index === page.length) {
        this.showEntityMenu(items, pageEnd);   // 点 "更多": 下一页
        return;
      }
      const a = page[sel.index];
      if (a !== undefined) {
        this.dispatchEntityAction(a);
      }
    }).catch(() => {});
  }

  /** 执行实体动作 (url 直接开; email/phone/bank_card 弹菜单; code 复制; 其余交外层路由) */
  private dispatchEntityAction(a: EntityAction): void {
    if (a.kind === 'url') {
      this.openUrl(a.value);
      return;
    }
    if (a.kind === 'email') {
      this.showEmailMenu(a.value);
      return;
    }
    if (a.kind === 'phone') {
      this.showPhoneMenu(a.value);
      return;
    }
    if (a.kind === 'bank_card') {
      this.showBankCardMenu(a.value);
      return;
    }
    if (a.kind === 'code') {
      this.copyText(a.value, rsText(this.ui(), 'entity_code', '代码'));
      return;
    }
    this.emitEntityAction(a.kind, a.value);
  }

  /** 打开链接。t.me/tg:// 站内链接应用内路由跳转; 其余交系统浏览器/邮件客户端。
   *  J-07: 非白名单域名 (telegram.org/t.me/telegram.me 含子域除外) 浏览器打开前弹确认框 */
  private openUrl(url: string): void {
    if (url.length === 0) return;
    try {
      // UIContext.getHostContext 返回宿主 UIAbilityContext — openLink/startAbility 等系统能力均由
      // Ability 上下文发起; 组件销毁后可能不可用, 外层 try/catch 兜底 (FIX-15 MessageRowContent 同款)
      const ctx = this.ui().getHostContext() as common.UIAbilityContext;
      let uri = url;
      // 裸域名补 https (TDLib url 实体可能不带协议); mailto:/tel: 等带协议前缀直通
      if (uri.indexOf('://') < 0 && !uri.startsWith('mailto:') && !uri.startsWith('tel:')) {
        uri = 'https://' + uri;
      }
      // IntentRouter 单入口: http(s) → WantHost.openLink (系统默认应用, 不弹选择器);
      // mailto:/tel: → WantHost.openViewData
      const openBrowser = (): void => {
        IntentRouter.getInstance().route(uri, { context: ctx, from: 'bubble' }).catch(() => {});
      };
      // J-07 外部链接确认: 白名单域名 (t.me/telegram.me/telegram.org/telegra.ph/graph.org/fragment.com 含子域) 直开不弹框;
      // 其余 http(s) 弹确认框 (确认后仅浏览器直开 —— 站内链接均白名单, 不经过此分支;
      // mailto:/tel:/tg:// 无 http 主机名, 天然跳过)
      const host: string = hostOf(uri);
      if (host.length > 0 && !TGEntityActions.isWhitelistedHost(host)) {
        this.confirmExternal(uri, openBrowser);
        return;
      }
      TGLinkRouter.open(uri, ctx).then((handled: boolean) => {
        if (!handled) {
          // 站内链接 (t.me/tg://) 解析失败: toast 提示而非静默跳浏览器; 普通链接照常浏览器
          if (TGLinkRouter.isTelegramLink(uri)) {
            this.ui().getPromptAction().showToast({ message: rsText(this.ui(), 'open_chat_internal_failed', '无法在应用内打开该会话') });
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

  /** 非白名单外部链接确认框 (确认后浏览器打开)。
   *  Ctrl 跳过: 段 onClick 未转发 ClickEvent, SDK 亦无 UIContext 级修饰键查询; 由
   *  ShortcutManager 按键跟踪维护的 ExternalLinkMods.ctrlDown (MainWindowShortcuts) 在
   *  点击瞬间读取 —— Ctrl 按住点击即跳过确认直开 (tdesktop Ctrl+Click 语义) */
  private confirmExternal(uri: string, openBrowser: () => void): void {
    if (ExternalLinkMods.ctrlDown) {
      openBrowser();
      return;
    }
    this.ui().getPromptAction().showDialog({
      title: rsText(this.ui(), 'entity_open_ext_link', '打开外部链接?'),
      message: uri,
      buttons: [
        { text: rsText(this.ui(), 'cancel', '取消'), color: $r('app.color.pc_text') },
        { text: rsText(this.ui(), 'open_btn', '打开'), color: $r('app.color.pc_accent') }
      ]
    }).then((r: promptAction.ShowDialogSuccessResponse) => {
      if (r.index === 1) {
        openBrowser();
      }
    }).catch(() => {});
  }

  /** 外部链接白名单 (J-07: telegram.org / t.me / telegram.me / telegra.ph / graph.org / fragment.com, 含子域)。
   *  P1: 补全 Telegram 官方域名 telegra.ph (Telegraph)、graph.org (Telegram 图床)、fragment.com (官方 Username 拍卖) */
  private static isWhitelistedHost(host: string): boolean {
    const h = host.toLowerCase();
    return h === 't.me' || h.endsWith('.t.me') ||
      h === 'telegram.me' || h.endsWith('.telegram.me') ||
      h === 'telegram.org' || h.endsWith('.telegram.org') ||
      h === 'telegra.ph' || h.endsWith('.telegra.ph') ||
      h === 'graph.org' || h.endsWith('.graph.org') ||
      h === 'fragment.com' || h.endsWith('.fragment.com');
  }

  /** 复制文本到系统剪贴板 + toast (label: '代码'/'手机号'/'卡号' 等) */
  private async copyText(text: string, label: string): Promise<void> {
    if (text.length === 0) return;
    try {
      // 官方语义: createData 建纯文本记录 + setData 异步写系统剪贴板 (写免权限, 失败 reject → catch 提示;
      // 与 HistoryActions/MessageBubble 复制链路同款范式)
      const data = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, text);
      await pasteboard.getSystemPasteboard().setData(data);
      this.ui().getPromptAction().showToast({ message: label + rsText(this.ui(), 'chatheader_copied', '已复制') });
    } catch (e) {
      this.ui().getPromptAction().showToast({ message: rsText(this.ui(), 'copy_failed', '复制失败') });
    }
  }

  /** phone 段菜单: 复制 / tel: 直拨 / 反查用户 (J-07 PC_02 + P1 searchUserByPhoneNumber) */
  private showPhoneMenu(phone: string): void {
    const seq = this.menuSeq;
    // 实体文本可含空格/括号/连字符 (如 "+1 (415) 555-2671"): 拨号/反查前归一化为数字串
    // (tel: URI 含空格非法, startAbility 会失败; searchUserByPhoneNumber 传数字串亦最稳; 复制保留原文)
    const dial = phone.replace(/[^\d+]/g, '');
    // buttons 文案经 rsText 资源化; 对象字面量由 showActionMenu 的 6 元组参数上下文定型 (与 DialogActions.showDialog 同款)
    this.ui().getPromptAction().showActionMenu({
      title: phone,
      buttons: [
        { text: rsText(this.ui(), 'copy', '复制'), color: $r('app.color.pc_text') },
        { text: rsText(this.ui(), 'mediacard_dial', '拨号'), color: $r('app.color.pc_text') },
        { text: rsText(this.ui(), 'entity_find_user', '查找用户'), color: $r('app.color.pc_text') }
      ]
    }).then((sel: promptAction.ActionMenuSuccessResponse) => {
      if (seq !== this.menuSeq) return;   // 菜单期间组件复用: 丢弃结果
      if (sel.index === 0) {
        this.copyText(phone, rsText(this.ui(), 'contact_phone_hint', '手机号'));
      } else if (sel.index === 1) {
        this.openUrl('tel:' + dial);
      } else if (sel.index === 2) {
        this.lookupPhoneUser(dial);
      }
    }).catch(() => {});
  }

  /** P1: phone 实体反查用户 (searchUserByPhoneNumber) → createPrivateChat → 打开会话
   *  (打开链唯一入口 UiStore.openChat, 契约 §4.2; 未注册手机号 toast 提示) */
  private async lookupPhoneUser(phone: string): Promise<void> {
    const pa = this.ui().getPromptAction();
    try {
      // searchUserByPhoneNumber (td_api.tl:14379): phone_number 数字串, only_local=false 允许走网络反查;
      // TDLib JSON 缺省 Bool 解析为 false (from_json Null→OK), 封装内显式传值防行为漂移;
      // 查无此人返回 404 error → Promise reject → 进 catch toast
      // R53 Y02b: 收敛至 TDLibService.searchUserByPhoneNumber (超时 5s 保持原直发语义)
      const res = await TDLibService.getInstance().searchUserByPhoneNumber(phone, false, 5000);
      const userId: number = (res['id'] as number) ?? 0;
      if (userId === 0) {
        pa.showToast({ message: rsText(this.ui(), 'user_not_found', '未找到该用户') });
        return;
      }
      const chat = await TDLibService.getInstance().createPrivateChat(userId);
      const chatId: number = (chat['id'] as number) ?? 0;
      if (chatId === 0) {
        pa.showToast({ message: rsText(this.ui(), 'user_not_found', '未找到该用户') });
        return;
      }
      // 打开链唯一入口 (契约 §4.2): 反查命中后开会话, 不跳消息 (0 = 无跳转)
      UiStore.getInstance().openChat(chatId, 0, 'entity_phone_lookup');
    } catch (e) {
      pa.showToast({ message: rsText(this.ui(), 'user_not_found', '未找到该用户') });
    }
  }

  /** P1: email 段菜单 (复制 / 打开邮件), 原直开 mailto: 改菜单入口 (复制入口独立可及) */
  private showEmailMenu(email: string): void {
    const seq = this.menuSeq;
    this.ui().getPromptAction().showActionMenu({
      title: email,
      buttons: [
        { text: rsText(this.ui(), 'copy', '复制'), color: $r('app.color.pc_text') },
        { text: rsText(this.ui(), 'entity_open_email', '打开邮件'), color: $r('app.color.pc_text') }
      ]
    }).then((sel: promptAction.ActionMenuSuccessResponse) => {
      if (seq !== this.menuSeq) return;   // 菜单期间组件复用: 丢弃结果
      if (sel.index === 0) {
        this.copyText(email, rsText(this.ui(), 'entity_email', '邮箱'));
      } else if (sel.index === 1) {
        this.openUrl('mailto:' + email);
      }
    }).catch(() => {});
  }

  /** bank_card 段菜单: 复制 / 查询卡信息 (J-07 PC_01) */
  private showBankCardMenu(card: string): void {
    const seq = this.menuSeq;
    this.ui().getPromptAction().showActionMenu({
      title: card,
      buttons: [
        { text: rsText(this.ui(), 'copy', '复制'), color: $r('app.color.pc_text') },
        { text: rsText(this.ui(), 'entity_query_card_info', '查询卡信息'), color: $r('app.color.pc_text') }
      ]
    }).then((sel: promptAction.ActionMenuSuccessResponse) => {
      if (seq !== this.menuSeq) return;   // 菜单期间组件复用: 丢弃结果
      if (sel.index === 0) {
        this.copyText(card, rsText(this.ui(), 'entity_card_number', '卡号'));
      } else if (sel.index === 1) {
        this.queryBankCard(card);
      }
    }).catch(() => {});
  }

  /** getBankCardInfo 查询银行卡信息并弹框展示 (R53 Y02b: 收敛至 TDLibService.getBankCardInfo;
   *  bankCardInfo: {title, actions:[{text,url}]} 见 td_api.tl:4542/15646) */
  private async queryBankCard(card: string): Promise<void> {
    const pa = this.ui().getPromptAction();
    try {
      const res = await TDLibService.getInstance().getBankCardInfo(card);
      const title: string = (res['title'] as string) ?? '';
      const actions: Record<string, Object>[] = (res['actions'] as Record<string, Object>[]) ?? [];
      if (title.length === 0 && actions.length === 0) {
        pa.showToast({ message: rsText(this.ui(), 'entity_card_not_found', '未找到该卡信息') });
        return;
      }
      // 前 2 个动作 → 对话框按钮 (showDialog 最多 3 钮, 留 1 个关闭)
      const maxActs = Math.min(actions.length, 2);
      const btns: promptAction.Button[] = [];
      for (let i = 0; i < maxActs; i++) {
        const text: string = (actions[i]['text'] as string) ?? '';
        if (text.length > 0) {
          btns.push({ text: text.length > 8 ? text.substring(0, 8) + '…' : text, color: $r('app.color.pc_text') });
        }
      }
      btns.push({ text: rsText(this.ui(), 'close', '关闭'), color: $r('app.color.pc_text') });
      // showDialog buttons 为 6 元组 (与 showEntityMenu 同款显式补齐; 首位也可能空 → 全可选)
      const dialogBtns: [promptAction.Button?, promptAction.Button?, promptAction.Button?, promptAction.Button?, promptAction.Button?, promptAction.Button?] = [
        btns.length > 0 ? btns[0] : undefined,
        btns.length > 1 ? btns[1] : undefined,
        btns.length > 2 ? btns[2] : undefined,
        undefined,
        undefined,
        undefined
      ];
      pa.showDialog({ title: title.length > 0 ? title : rsText(this.ui(), 'entity_card_info', '银行卡信息'), message: card, buttons: dialogBtns })
        .then((r: promptAction.ShowDialogSuccessResponse) => {
          // 点动作按钮 → 打开对应 URL; 点关闭 (index=maxActs) 或取消不做
          if (r.index >= 0 && r.index < maxActs) {
            const url: string = (actions[r.index]['url'] as string) ?? '';
            if (url.length > 0) {
              this.openUrl(url);
            }
          }
        }).catch(() => {});
    } catch (e) {
      pa.showToast({ message: rsText(this.ui(), 'entity_query_failed', '查询失败') });
    }
  }
}

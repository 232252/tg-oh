import { TDLibService } from '@tgoh/core';
import { PCPageShell, PCRow } from '@tgoh/uicomponents';

/**
 * 快捷回复管理面板 (R55 fix-18: R54 遗留 — Business 快捷回复管理 UI)
 *
 * 语义: Telegram 快捷回复 (Quick Replies, tdesktop Settings > Quick Replies)。
 * BusinessPanel 的问候语/自动回复以固定名称 ("Greeting message"/"Away message")
 * 复用本列表中的快捷回复; 本面板提供独立的完整管理 UI (列表/新建/编辑/删除)。
 *
 * TDLib 链路 (L3 直连, 无引擎改动):
 * - 读: loadQuickReplyShortcuts (tl:12408, 返回 Ok) 触发推送
 *   updateQuickReplyShortcuts (tl:10531, shortcut_ids 权威顺序) +
 *   updateQuickReplyShortcut (tl:10525, 单条载荷: id/name/first_message/message_count);
 *   首条消息文本经 first_message 直读 (quickReplyTextOf), 缺失时
 *   getQuickReplyShortcutMessages (tl:12421, 已有封装) 补拉
 * - 写: addQuickReplyShortcutMessage (tl:12433, 已有封装, 同名即追加消息 —
 *   本面板保存前客户端重名校验拦截, 防静默追加到既有快捷回复) /
 *   setQuickReplyShortcutName (tl:12411, 改名) / editQuickReplyMessage
 *   (tl:12463, 已有封装, 编辑首条消息文本) /
 *   deleteQuickReplyShortcut (tl:12414, 删除, 确认弹窗后执行)
 * - 名称合法性: checkQuickReplyShortcutName (tl:12405, 官方标注可同步调用)
 *
 * 契约调整说明 (任务原定 TDLibService.getBusinessQuickReplyShortcuts /
 * deleteBusinessQuickReplyShortcut): 本 td 版本 (td/td/generate/scheme/td_api.tl)
 * 无这两个方法 (仅有 loadQuickReplyShortcuts + deleteQuickReplyShortcut,
 * 见 :12408/:12414), 直发 getBusinessQuickReplyShortcuts 会命中 method not found,
 * 故按实际 API 采用"load + 事件聚合"与 deleteQuickReplyShortcut, 详见报告。
 *
 * 降级说明 (v1):
 * - 仅支持纯文本消息 (inputMessageText); 既有非文本消息 (媒体/清单) 读回为空串,
 *   编辑时以新文本覆盖 (与 BusinessPanel 降级一致)
 * - 空快捷回复 (无任何消息) 无可编辑文本: 编辑表单仅名称生效, 文本变更被跳过并提示
 * - 删除正被问候语/自动回复引用的快捷回复会使相关功能失效 (TDLib 不校验引用) —
 *   删除确认弹窗已提示, 本面板不做引用联动 (BusinessPanel 重新加载后读到空文本)
 * - 排序 (reorderQuickReplyShortcuts tl:12417) 未实现, 列表按服务端顺序展示
 * - 面板存活期间不持续订阅事件: 删除/新增后本地即时更新, 重开面板重新拉取
 */

/** 快捷回复列表项 (ArkTS 对象字面量类型约束: 独立 interface) */
interface QrItem {
  id: number;
  name: string;
  /** 首条消息纯文本 (空串 = 无文本消息/非文本消息) */
  text: string;
  /** 首条消息 id (0 = 未知/无消息, 编辑文本需 >0) */
  msgId: number;
}

@ComponentV2
export struct BusinessQuickRepliesPanel {
  /** i18n: 按资源名取文案 (entry 资源库 base 中文/en_US 英文; 缺失回退中文字面量,
   *  动态占位经 %1$d/%1$s 由资源系统替换, 与 SettingsPanel.rs 同款) */
  private rs(key: string, fallback: string, ...args: Array<string | number>): string {
    try {
      const host = this.getUIContext().getHostContext();
      if (host) {
        return host.resourceManager.getStringByNameSync(key, ...args);
      }
    } catch (e) {
      // 资源缺失回退中文字面量
    }
    return fallback;
  }

  @Param onClose: () => void = () => {};

  /** 面板存活守卫 (R53 34-feature-settings-2 ⑤ 统一守卫范式; 异步回写前复查) */
  private disposed: boolean = false;

  @Local loaded: boolean = false;
  @Local loading: boolean = false;
  /** 保存/删除请求进行中 (防连点) */
  @Local busy: boolean = false;
  /** 快捷回复列表 (服务端顺序; 整体替换触发刷新) */
  @Local items: QrItem[] = [];
  /** true = 新建/编辑表单视图; false = 列表视图 */
  @Local editing: boolean = false;
  /** 编辑目标 shortcut id (0 = 新建) */
  @Local editId: number = 0;
  @Local editName: string = '';
  @Local editText: string = '';

  aboutToAppear(): void {
    this.disposed = false;
    this.load();
  }

  aboutToDisappear(): void {
    this.disposed = true;
  }

  /** 拉取全部快捷回复并回填首条消息文本 */
  private async load(): Promise<void> {
    if (this.loading) return;
    this.loading = true;
    try {
      const svc = TDLibService.getInstance();
      const list = await this.fetchShortcuts(svc);
      if (list === null) {
        throw new Error('quick reply shortcuts load failed');
      }
      if (this.disposed) return;
      this.items = list;
      this.loaded = true;
      // 载荷缺 first_message 的项补拉首条文本 (异步, 失败静默保持空串)
      this.backfillTexts(svc, list);
    } catch (e) {
      if (!this.disposed) {
        // 鸿蒙 API: getUIContext().getPromptAction().showToast — 轻量气泡提示,
        // 自动消隐不阻塞交互 (API 10+); 加载失败保持 loaded=false 禁操作防误写
        this.getUIContext().getPromptAction().showToast(
          { message: this.rs('business_qr_load_failed', '快捷回复加载失败，请重试') });
      }
    } finally {
      this.loading = false;
    }
  }

  /**
   * 拉取全部快捷回复 (loadQuickReplyShortcuts tl:12408 返回 Ok, 数据经
   * updateQuickReplyShortcuts tl:10531 (shortcut_ids 权威顺序) +
   * updateQuickReplyShortcut tl:10525 (单条载荷) 事件推送; 先订阅后发送防漏收,
   * 5s 超时兜底)。返回 null 表示完全未收到数据 (加载失败)。
   * 注意: 事件回调经 TDLibService.poll 定时器在 UI 线程执行 (setInterval 50ms,
   * 与 Notifier 等 onUpdate 消费者同线程语义), 聚合容器为闭包内局部变量。
   */
  private fetchShortcuts(svc: TDLibService): Promise<QrItem[] | null> {
    return new Promise<QrItem[] | null>((resolve) => {
      const acc: QrItem[] = [];
      let idsOrder: number[] = [];
      let gotIds: boolean = false;
      let done: boolean = false;
      let timer: number = -1;

      /** 单条快捷回复载荷 → 聚合 (按 id upsert, 以后到者为准) */
      const onShortcut: (u: Record<string, Object>) => void = (u: Record<string, Object>) => {
        if ((u['@type'] as string) !== 'updateQuickReplyShortcut') return;
        const sc = u['shortcut'] as Record<string, Object> | undefined;
        if (sc === undefined || sc === null) return;
        const id: number = (sc['id'] as number) ?? 0;
        if (id <= 0) return;
        const fm = sc['first_message'] as Record<string, Object> | undefined;
        const item: QrItem = {
          id: id,
          name: String(sc['name'] ?? ''),
          text: fm !== undefined && fm !== null ? svc.quickReplyTextOf(fm) : '',
          msgId: fm !== undefined && fm !== null ? ((fm['id'] as number) ?? 0) : 0,
        };
        const idx = acc.findIndex((x: QrItem) => x.id === id);
        if (idx >= 0) {
          acc[idx] = item;
        } else {
          acc.push(item);
        }
        tryFinish();
      };

      /** 权威 id 列表 (load 后必推; 顺序即官方展示顺序) */
      const onIds: (u: Record<string, Object>) => void = (u: Record<string, Object>) => {
        if ((u['@type'] as string) !== 'updateQuickReplyShortcuts') return;
        idsOrder = (u['shortcut_ids'] as number[]) ?? [];
        gotIds = true;
        tryFinish();
      };

      /** 组装结果: ids 顺序为主, 未收录 id 的已收载荷追加尾部 */
      const finishList = (): QrItem[] => {
        const out: QrItem[] = [];
        for (const id of idsOrder) {
          const idx = acc.findIndex((x: QrItem) => x.id === id);
          if (idx >= 0) out.push(acc[idx]);
        }
        for (const it of acc) {
          if (out.findIndex((x: QrItem) => x.id === it.id) < 0) out.push(it);
        }
        return out;
      };

      const finish = (): void => {
        if (done) return;
        done = true;
        clearTimeout(timer);
        svc.removeUpdateListener(onShortcut);
        svc.removeUpdateListener(onIds);
        resolve(finishList());
      };

      const tryFinish = (): void => {
        if (!gotIds || done) return;
        // id 列表已到且全部载荷齐 → 立即完成 (载荷推送与 id 列表无严格先后, 通常紧跟)
        let all: boolean = true;
        for (const id of idsOrder) {
          if (acc.findIndex((x: QrItem) => x.id === id) < 0) {
            all = false;
            break;
          }
        }
        if (all) finish();
      };

      svc.onUpdate(onShortcut);
      svc.onUpdate(onIds);
      // 5s 兜底: 完全无事件 → 加载失败; 有部分数据 → 按已收载荷返回
      timer = setTimeout(() => {
        if (!gotIds && acc.length === 0) {
          if (!done) {
            done = true;
            svc.removeUpdateListener(onShortcut);
            svc.removeUpdateListener(onIds);
            resolve(null);
          }
          return;
        }
        finish();
      }, 5000);
      // 先订阅后发送 (防事件先于订阅到达漏收; 失败静默, 等超时兜底); R56 C16 收敛至封装
      svc.getQuickReplyShortcuts().catch(() => {});
    });
  }

  /** 首条消息文本补拉 (载荷 first_message 缺失时; 逐项并行, 完成后再整体刷新) */
  private backfillTexts(svc: TDLibService, list: QrItem[]): void {
    const need: QrItem[] = list.filter((it: QrItem) => it.id > 0 && it.text.length === 0 && it.msgId <= 0);
    if (need.length === 0) return;
    let remaining: number = need.length;
    const tick: () => void = () => {
      remaining--;
      if (remaining === 0 && !this.disposed) {
        // 整体替换 @State 数组触发列表刷新 (补拉结果已写入 list 元素)
        this.items = list.map((x: QrItem) => x);
      }
    };
    for (const it of need) {
      svc.getQuickReplyShortcutMessages(it.id).then((msgs: Record<string, Object>[]) => {
        if (msgs.length > 0) {
          it.text = svc.quickReplyTextOf(msgs[0]);
          it.msgId = (msgs[0]['id'] as number) ?? 0;
        }
        tick();
      }).catch(() => { tick(); });
    }
  }

  // ==================== 新建/编辑 ====================

  private startNew(): void {
    this.editId = 0;
    this.editName = '';
    this.editText = '';
    this.editing = true;
  }

  private startEdit(it: QrItem): void {
    this.editId = it.id;
    this.editName = it.name;
    this.editText = it.text;
    this.editing = true;
  }

  private cancelEdit(): void {
    this.editing = false;
    this.editId = 0;
    this.editName = '';
    this.editText = '';
  }

  /** 保存新建/编辑: 校验 → checkQuickReplyShortcutName → 写服务端 → 重拉列表 */
  private async save(): Promise<void> {
    if (!this.loaded || this.busy) return;
    const name: string = this.editName.trim();
    const text: string = this.editText.trim();
    if (name.length === 0 || name.length > 32) {
      this.getUIContext().getPromptAction().showToast(
        { message: this.rs('business_qr_name_invalid', '名称须为 1-32 个字符') });
      return;
    }
    // 重名校验 (TDLib 同名会静默追加消息到既有快捷回复, 管理面板语义下拦截防误追加)
    const dup = this.items.find((x: QrItem) => x.id !== this.editId && x.name === name);
    if (dup !== undefined) {
      this.getUIContext().getPromptAction().showToast(
        { message: this.rs('business_qr_name_exists', '该名称已存在，请更换名称') });
      return;
    }
    // 新建须有文本; 编辑态文本可空 (空/非文本快捷回复仅改名称, 文本编辑被跳过)
    if (text.length === 0 && this.editId <= 0) {
      this.getUIContext().getPromptAction().showToast(
        { message: this.rs('business_msg_required', '请输入消息内容') });
      return;
    }
    this.busy = true;
    const svc = TDLibService.getInstance();
    try {
      // 名称合法性先校验 (checkQuickReplyShortcutName tl:12405, 官方标注可同步调用;
      // 非法名称 TDLib 直接 reject, 在保存动作前暴露); R56 C16 收敛至封装
      await svc.checkQuickReplyShortcutName(name);
      if (this.editId > 0) {
        const cur = this.items.find((x: QrItem) => x.id === this.editId);
        if (cur !== undefined && cur.name !== name) {
          await svc.setQuickReplyShortcutName(this.editId, name);
        }
        if (cur !== undefined && cur.msgId > 0 && cur.text !== text) {
          await svc.editQuickReplyMessage(this.editId, cur.msgId, text);
        }
        // 空/非文本快捷回复无可编辑首条消息 → 仅名称生效并提示 (文档化降级)
        if (cur !== undefined && cur.msgId <= 0 && cur.text !== text && !this.disposed) {
          this.getUIContext().getPromptAction().showToast(
            { message: this.rs('business_qr_no_text_edit', '该快捷回复无可编辑文本，仅名称已保存') });
        }
      } else {
        // 新建: 重名已拦截, addQuickReplyShortcutMessage (tl:12433, 已有封装)
        // 即新建快捷回复 (返回载荷含 shortcut id, 内部已解析)
        await svc.addQuickReplyShortcutMessage(name, text);
      }
      if (!this.disposed) {
        this.getUIContext().getPromptAction().showToast(
          { message: this.rs('business_qr_saved', '快捷回复已保存') });
        this.cancelEdit();
        await this.load(); // 重拉权威列表 (新 id/新名称/服务端顺序)
      }
    } catch (e) {
      // 名称非法 / 非订阅 403 / 网络失败等: 展示 TDLib 原始错误便于诊断
      if (!this.disposed) {
        this.getUIContext().getPromptAction().showToast(
          { message: this.rs('business_save_failed', '保存失败: ') + JSON.stringify(e) });
      }
    } finally {
      this.busy = false;
    }
  }

  /** 删除快捷回复 (确认弹窗后 deleteQuickReplyShortcut, tl:12414)
   *  鸿蒙 API: getPromptAction().showDialog — 系统确认弹窗 (官方语义; 异步 Promise
   *  reject = 用户取消, 静默; res.index 为 buttons 下标, 取消=0/删除=1) */
  private async removeItem(it: QrItem): Promise<void> {
    if (this.busy) return;
    try {
      const res = await this.getUIContext().getPromptAction().showDialog({
        title: this.rs('business_qr_delete', '删除快捷回复'),
        message: this.rs('business_qr_delete_confirm', '删除「' + it.name + '」？若该快捷回复正被问候语或自动回复引用，相关功能将同时失效。', it.name),
        buttons: [
          { text: this.rs('common_cancel', '取消'), color: $r('app.color.pc_text_secondary') },
          { text: this.rs('remove', '删除'), color: $r('app.color.pc_red') },
        ],
      });
      if (res.index !== 1) return;
    } catch (e) {
      return; // 用户取消
    }
    this.busy = true;
    try {
      await TDLibService.getInstance().deleteQuickReplyShortcut(it.id); // R56 C16 收敛至封装
      if (!this.disposed) {
        // 本地即时移除 (updateQuickReplyShortcutDeleted 事件不依赖, 重开面板再拉取)
        this.items = this.items.filter((x: QrItem) => x.id !== it.id);
        this.getUIContext().getPromptAction().showToast(
          { message: this.rs('business_qr_deleted', '已删除快捷回复') });
      }
    } catch (e) {
      if (!this.disposed) {
        this.getUIContext().getPromptAction().showToast(
          { message: this.rs('business_qr_delete_failed', '删除失败: ') + JSON.stringify(e) });
      }
    } finally {
      this.busy = false;
    }
  }

  // ==================== Builder ====================

  @Builder
  SectionTitle(title: string) {
    Text(title)
      .fontSize(12)
      .fontColor($r('app.color.pc_text_secondary'))
      .width('100%')
      .padding({ left: 20, top: 14, bottom: 4 })
  }

  build() {
    Column() {
      PCPageShell({
        mode: 'back',
        title: this.rs('business_qr_title', '快捷回复'),
        onBack: () => { this.onClose(); },
        contentBg: $r('app.color.pc_bg')
      }) {
        Column() {
          // 订阅提示 (非订阅用户删除/新建被 TDLib 403, 前置提示降低困惑)
          Text(this.rs('business_premium_hint', '商业账户功能需要 Telegram Business 订阅。'))
            .fontSize(11)
            .fontColor($r('app.color.pc_text_hint'))
            .width('100%')
            .padding({ left: 20, right: 20, top: 8 })
          Text(this.rs('business_qr_hint', '管理问候语与自动回复共用的快捷回复'))
            .fontSize(11)
            .fontColor($r('app.color.pc_text_hint'))
            .width('100%')
            .padding({ left: 20, right: 20, top: 2 })

          if (this.editing) {
            // ===== 新建/编辑表单卡 =====
            Column() {
              this.SectionTitle(this.editId > 0
                ? this.rs('business_qr_edit_title', '编辑快捷回复')
                : this.rs('business_qr_new', '新建快捷回复'))
              TextInput({ placeholder: this.rs('business_qr_name_ph', '输入名称（1-32 字符）'), text: this.editName })
                .height(40)
                .fontSize(14)
                .margin({ left: 16, right: 16 })
                .borderRadius(8)
                .backgroundColor($r('app.color.pc_input_bg'))
                .maxLength(32)
                .onChange((v: string) => { this.editName = v; })
              this.SectionTitle(this.rs('business_qr_text', '消息内容'))
              TextArea({ placeholder: this.rs('business_message_ph', '输入消息内容…'), text: this.editText })
                .height(88)
                .fontSize(14)
                .margin({ left: 16, right: 16 })
                .borderRadius(8)
                .backgroundColor($r('app.color.pc_input_bg'))
                .maxLength(4096)
                .onChange((v: string) => { this.editText = v; })
              Text(`${this.editText.length}/4096`)
                .fontSize(11)
                .fontColor(this.editText.length >= 4096 ? $r('app.color.pc_red') : $r('app.color.pc_text_hint'))
                .margin({ left: 20, top: 4 })
              // 保存/取消并排 (保存 disabled: 加载失败防误写 / busy 防连点)
              Row() {
                Button(this.rs('contact_save', '保存'))
                  .layoutWeight(1)
                  .height(40)
                  .fontSize(14)
                  .backgroundColor($r('app.color.pc_accent'))
                  .enabled(this.loaded && !this.busy)
                  .onClick(() => { this.save(); })
                Button(this.rs('common_cancel', '取消'))
                  .layoutWeight(1)
                  .height(40)
                  .fontSize(14)
                  .fontColor($r('app.color.pc_text'))
                  .backgroundColor($r('app.color.pc_input_bg'))
                  .margin({ left: 12 })
                  .enabled(!this.busy)
                  .onClick(() => { this.cancelEdit(); })
              }
              .width('100%')
              .padding({ left: 16, right: 16, top: 16, bottom: 16 })
            }
            .width('100%')
            .backgroundColor($r('app.color.pc_header'))
            .borderRadius(10)
            .margin({ left: 12, right: 12, top: 10 })
          } else {
            // ===== 列表卡 =====
            Column() {
              PCRow({
                icon: '➕',
                label: this.rs('business_qr_new', '新建快捷回复'),
                desc: this.rs('business_qr_new_desc', '添加一条问候语或自动回复可复用的快捷回复'),
                chevron: true,
                onRowClick: () => { this.startNew(); }
              })
              Divider().color($r('app.color.pc_divider'))
              if (this.loaded && this.items.length === 0) {
                // 仅加载完成后显示空态 (加载中/加载失败保持留白, 防误导)
                Text(this.rs('business_qr_empty', '暂无快捷回复'))
                  .fontSize(13)
                  .fontColor($r('app.color.pc_text_hint'))
                  .width('100%')
                  .padding({ top: 28, bottom: 28 })
                  .textAlign(TextAlign.Center)
              } else {
                ForEach(this.items, (it: QrItem, idx: number) => {
                  // 列表行: 名称 + 首条消息预览 + 编辑/删除按钮 (内联, 与 BusinessHoursPanel 同款)
                  Row() {
                    Column() {
                      Text(it.name.length > 0 ? it.name : this.rs('business_qr_unnamed', '未命名'))
                        .fontSize(14)
                        .fontColor($r('app.color.pc_text'))
                        .width('100%')
                      Text(it.text.length > 0 ? it.text : this.rs('business_qr_no_text', '（无文本消息）'))
                        .fontSize(11)
                        .fontColor($r('app.color.pc_text_hint'))
                        .margin({ top: 2 })
                        .width('100%')
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                    }
                    .layoutWeight(1)
                    .alignItems(HorizontalAlign.Start)
                    Text('✎')
                      .fontSize(14)
                      .fontColor($r('app.color.pc_text_hint'))
                      .padding({ left: 10, right: 10 })
                      .accessibilityText(this.rs('business_qr_edit', '编辑'))
                      .onClick(() => { this.startEdit(it); })
                    Text('🗑')
                      .fontSize(13)
                      .padding({ left: 6 })
                      .accessibilityText(this.rs('business_qr_delete', '删除快捷回复'))
                      .onClick(() => { this.removeItem(it); })
                  }
                  .width('100%')
                  .height(58)
                  .padding({ left: 20, right: 20 })
                  // 分隔线仅行间渲染 (尾行不画: 卡底圆角处全宽线会溢出圆角外)
                  if (idx < this.items.length - 1) {
                    Divider().color($r('app.color.pc_divider'))
                  }
                }, (it: QrItem) => String(it.id))
              }
            }
            .width('100%')
            .backgroundColor($r('app.color.pc_header'))
            .borderRadius(10)
            .margin({ left: 12, right: 12, top: 10 })
          }
          Column().height(16)
        }
        .width('100%')
        .padding({ top: 4, bottom: 8 })
      }
    }
    .width('92%')
    .constraintSize({ maxWidth: 440 })
    .height('85%')
    .constraintSize({ maxHeight: 640 })
    .backgroundColor($r('app.color.pc_header'))
    .borderRadius(12)
    .shadow({ radius: 32, color: $r('app.color.pc_shadow') })
    .clip(true)
  }
}

import { TDLibService, AvatarLoader, rs } from '@tgoh/core';
import { ChatFacade } from '@tgoh/core';
import { PCPageShell, TGVAvatar } from '@tgoh/uicomponents';
import { formatDialogTime } from '@tgoh/utils';

/** 已读者项 */
interface ReaderItem {
  userId: number;
  name: string;
  readDate: number;
  /** 头像本地路径 (空=未就绪/无头像, TGAvatar 回退首字母色块) */
  avatarUri: string;
}

/**
 * 已读者列表 LazyForEach 数据源 (List 懒加载: 只渲染可视区 + 缓存区, 已读者量大时避免一次性创建全部 ListItem;
 * IDataSource/DataChangeListener 为 ArkUI 数据源接口 — 数据源本身非响应式, 数组替换后必须显式回调监听器
 * onDataReloaded/onDataChange 才触发 UI 刷新; 模式对齐 PollVotersPanel/HistoryDataSource)
 */
class ReadersDataSource implements IDataSource {
  private items: ReaderItem[] = [];
  private listeners: DataChangeListener[] = [];

  totalCount(): number {
    return this.items.length;
  }

  getData(index: number): ReaderItem {
    return this.items[index];
  }

  registerDataChangeListener(listener: DataChangeListener): void {
    // 重复注册去重 (if/else 重建窗口期 LazyForEach 可能对同一实例重复注册, 对齐 HistoryDataSource)
    if (this.listeners.indexOf(listener) >= 0) {
      return;
    }
    this.listeners.push(listener);
  }

  unregisterDataChangeListener(listener: DataChangeListener): void {
    const idx = this.listeners.indexOf(listener);
    if (idx >= 0) {
      this.listeners.splice(idx, 1);
    }
  }

  /** 整体替换 (加载完成/名字定稿): onDataReloaded 全量重载 */
  update(items: ReaderItem[]): void {
    this.items = items;
    for (const l of this.listeners) {
      l.onDataReloaded();
    }
  }

  /** 单项更新 (头像回填): 按索引 onDataChange 局部刷新, 避免整表 onDataReloaded 重建可见项/丢滚动位置 */
  updateItem(index: number, item: ReaderItem): void {
    this.items[index] = item;
    for (const l of this.listeners) {
      l.onDataChange(index);
    }
  }
}

/**
 * 消息已读者列表面板
 * 点击出站消息的已读勾标记 → 弹出此面板显示谁已读了消息
 * TDLib: getMessageProperties 门控 → 群组/频道 getMessageViewers (getMessageReaders 封装);
 *        私聊 getMessageReadDate (MessageReadDate 多态)
 * 骨架收敛: 顶栏 → PCPageShell (plain 容器, List 直接放入保持懒加载)
 */
@ComponentV2
export struct MessageReadersPanel {

  @Param chatId: number = 0;
  @Param messageId: number = 0;
  @Param onClose: () => void = () => {};
  @Local readers: ReaderItem[] = [];
  /** LazyForEach 数据源 (List 虚拟化; 与 @State readers 镜像同步: 整体替换走 setReaders, 单项回填走 backfillAvatar) */
  private ds: ReadersDataSource = new ReadersDataSource();
  @Local loading: boolean = true;
  /** 加载失败态 (与空列表区分: 失败显示错误文案而非"暂无已读记录") */
  @Local failed: boolean = false;
  /** 失败原因文案 (不支持/过久/隐私限制/网络失败) */
  @Local errorText: string = '';
  /** MyHidden 场景提示行 (仅展示层: 提示可去隐私设置开启显示, 不做实际开关) */
  @Local hintText: string = '';
  /** 异步取名代际序号 (面板销毁后递增, 在途响应不符即丢弃, 对齐 EventLogPanel reloadSeq 模式) */
  private resolveSeq: number = 0;

  aboutToAppear(): void {
    this.load();
  }

  aboutToDisappear(): void {
    // 面板销毁 → 递增代际序号, 在途 resolveNames 响应经快照校验后丢弃, 不写 @State
    this.resolveSeq++;
  }

  /** 整体替换已读者数组: @State 赋值驱动 build (loading/空态/列表分支), 数据源同步镜像
   *  (LazyForEach 数据源非响应式, 必须显式 onDataReloaded 才刷新 UI) */
  private setReaders(items: ReaderItem[]): void {
    this.readers = items;
    this.ds.update(items);
  }

  private async load(): Promise<void> {
    const seq = this.resolveSeq; // 代际快照: 期间面板销毁 → 序号递增, 在途响应不符即丢弃 (同 resolveNames)
    this.loading = true;
    this.failed = false;
    this.hintText = '';
    try {
      // WhoReadExists 门控 (getMessageProperties, tl:11433 离线方法):
      // can_get_viewers → 群组/频道 getMessageViewers; can_get_read_date → 私聊 getMessageReadDate;
      // 均不可用 → 失败态 (原无条件 getMessageViewers, 私聊/频道恒报错)
      const props = await TDLibService.getInstance().getMessageProperties(this.chatId, this.messageId);
      if (seq !== this.resolveSeq) return; // 面板已销毁, 丢弃 getMessageProperties 在途响应
      if (props['can_get_viewers'] === true) {
        const res = await TDLibService.getInstance().getMessageReaders(this.chatId, this.messageId);
        if (seq !== this.resolveSeq) return; // 面板已销毁, 不写 @State
        // R54 C2 透传: 服务端不再 reshape, 直接消费原始 viewers 形状
        // (messageViewer{user_id, view_date}, tl:2858; getMessageViewers 仅按用户计数,
        // 无会话型 viewer, 原 messageSenderChat 分支为死代码已删)
        const list = res['viewers'] as Record<string, Object>[] | undefined;
        const items: ReaderItem[] = [];
        if (list) {
          for (const r of list) {
            const uid = Number(r['user_id'] ?? 0);
            const readDate = Number(r['view_date'] ?? 0);
            // 名字先以 ID 占位, 下方 resolveNames 异步按需取名; 头像路径下方 resolveReaderAvatars 异步回填
            items.push({ userId: uid, name: rs('user', '用户 ') + String(uid), readDate: readDate, avatarUri: '' });
          }
        }
        this.setReaders(items);
        // 异步加载用户名
        this.resolveNames();
      } else if (props['can_get_read_date'] === true) {
        // 私聊已读: getMessageReadDate (tl:11447) → MessageReadDate 多态 (tl:2842-2854)
        const res = await TDLibService.getInstance().getMessageReadDate(this.chatId, this.messageId);
        if (seq !== this.resolveSeq) return; // 面板已销毁, 不写 @State
        const st = String(res['@type'] ?? '');
        if (st === 'messageReadDateRead') {
          // 私聊仅对方一人可读, 接口不含 userId; name 固定文案, 无真实头像 (首字母占位)
          this.setReaders([{ userId: 0, name: rs('readers_other', '对方'), readDate: Number(res['read_date'] ?? 0), avatarUri: '' }]);
        } else if (st === 'messageReadDateUnread') {
          this.setReaders([]); // 对方尚未阅读 → 空态
        } else if (st === 'messageReadDateTooOld') {
          this.failed = true;
          this.errorText = rs('read_time_too_old', '该消息过久，无法获取已读时间');
        } else if (st === 'messageReadDateUserPrivacyRestricted') {
          // 对方隐私设置不允许查看已读时间
          this.failed = true;
          this.errorText = rs('read_time_privacy', '对方隐私设置不允许查看已读时间');
        } else {
          // messageReadDateMyPrivacyRestricted (tl:2854): 我方隐私设置隐藏已读时间
          // (show_read_date=false 且非 Premium 时服务端不下发对方已读时间);
          // 保守: 仅提示展示层, 不在此处直接改隐私设置
          this.failed = true;
          this.errorText = rs('readers_my_privacy', '你的隐私设置隐藏了已读时间');
          this.hintText = rs('readers_privacy_hint', '[Show] 前往「设置 → 隐私」开启显示已读时间');
        }
      } else {
        this.failed = true;
        this.errorText = rs('readers_unsupported', '该消息不支持查看已读详情');
      }
    } catch (e) {
      if (seq !== this.resolveSeq) return; // 面板已销毁, 不写失败态
      this.failed = true;
      this.errorText = rs('load_fail', '加载失败');
    } finally {
      if (seq === this.resolveSeq) {
        this.loading = false;
      }
    }
  }

  /** 异步解析用户名 (BATCH=5 并发取名, 对齐 EventLogPanel 模式; 面板销毁后在途结果经 resolveSeq 快照丢弃) */
  private async resolveNames(): Promise<void> {
    const svc = TDLibService.getInstance();
    const seq = this.resolveSeq; // 代际快照: 期间面板销毁 → 序号递增, 响应不符即丢弃
    const updated: ReaderItem[] = [];
    const BATCH = 5;
    for (let i = 0; i < this.readers.length; i += BATCH) {
      if (seq !== this.resolveSeq) return; // 面板已销毁, 丢弃后续批次
      const batch = this.readers.slice(i, i + BATCH);
      const results = await Promise.all(batch.map(async (item: ReaderItem): Promise<ReaderItem> => {
        if (item.userId > 0) {
          try {
            const user = await ChatFacade.get().getUser(item.userId);
            const first = String(user['first_name'] ?? '');
            const last = String(user['last_name'] ?? '');
            const name = (first + ' ' + last).trim();
            return { userId: item.userId, name: name.length > 0 ? name : item.name, readDate: item.readDate, avatarUri: item.avatarUri };
          } catch (e) {
            return item;
          }
        } else if (item.userId < 0) {
          // chat sender → 获取 chat title
          try {
            const chat = await svc.getChat(-item.userId);
            const title = String(chat['title'] ?? '');
            return { userId: item.userId, name: title.length > 0 ? title : item.name, readDate: item.readDate, avatarUri: item.avatarUri };
          } catch (e) {
            return item;
          }
        }
        // 私聊对方 (getMessageReadDate 无 userId), 保持固定文案
        return item;
      }));
      for (const r of results) {
        updated.push(r);
      }
    }
    if (seq !== this.resolveSeq) return; // 面板已销毁, 在途响应不写 @State
    this.setReaders(updated);
    // 名字定稿后异步解析头像 (缓存命中立即回填, 未命中后台下载, 失败保持首字母占位)
    this.resolveReaderAvatars();
  }

  /** 已读者头像解析: 逐项 fire-and-forget (用户走 AvatarLoader 用户缓存链, chat sender 走会话缓存链;
   *  失败/无头像返回空串 → TGAvatar 首字母兜底; seq 快照防面板销毁后写 @State, 对齐 resolveNames 模式) */
  private resolveReaderAvatars(): void {
    const seq = this.resolveSeq; // 代际快照: 期间面板销毁 → 序号递增, 在途响应经 backfillAvatar 校验后丢弃
    for (const item of this.readers) {
      if (item.userId > 0) {
        // 用户头像 (群聊已读者): 缓存命中立即回填, 否则后台加载
        const cached = AvatarLoader.getInstance().getUserAvatarPath(item.userId, item.name);
        if (cached.length > 0) {
          this.backfillAvatar(seq, item.userId, cached);
          continue;
        }
        AvatarLoader.getInstance().ensureUserAvatar(item.userId, item.name)
          .then((p: string): void => {
            if (seq !== this.resolveSeq) return; // 面板已销毁, 不写 @State
            if (p.length > 0) this.backfillAvatar(seq, item.userId, p);
          })
          .catch(() => {});
      } else if (item.userId < 0) {
        // chat sender (messageSenderChat): 按会话 id 取头像
        const chatId = -item.userId;
        const cached = AvatarLoader.getInstance().getLocalPath(chatId);
        if (cached.length > 0) {
          this.backfillAvatar(seq, item.userId, cached);
          continue;
        }
        AvatarLoader.getInstance().ensureLoaded(chatId)
          .then((p: string): void => {
            if (seq !== this.resolveSeq) return; // 面板已销毁, 不写 @State
            if (p.length > 0) this.backfillAvatar(seq, item.userId, p);
          })
          .catch(() => {});
      }
      // userId === 0 (私聊对方, getMessageReadDate 不含 id): 无真实头像, 保持首字母占位
    }
  }

  /** 头像路径回填: 按 userId 定位后整体替换数组 (ArkUI @State 数组需整体赋值才触发重渲染);
   *  已有路径不重复回填 (幂等, 缓存命中与异步完成并存时只写一次) */
  private backfillAvatar(seq: number, userId: number, path: string): void {
    if (seq !== this.resolveSeq) return; // 面板已销毁, 不写 @State
    const arr = this.readers.slice();
    const idx = arr.findIndex((r: ReaderItem): boolean => r.userId === userId);
    if (idx >= 0 && arr[idx].avatarUri.length === 0) {
      // ArkTS 禁对象展开: 逐字段重建 (ReaderItem 全字段)
      const item: ReaderItem = arr[idx];
      const merged: ReaderItem = {
        userId: item.userId,
        name: item.name,
        readDate: item.readDate,
        avatarUri: path,
      };
      arr[idx] = merged;
      this.readers = arr; // @State 镜像: 整体替换驱动 build
      // 数据源同步: onDataChange 单项局部刷新, 避免整表 onDataReloaded 重建可见项/丢滚动位置
      this.ds.updateItem(idx, merged);
    }
  }

  build() {
    // 骨架收敛: ‹+✕ 双关闭 → mode 'back' (onBack 调 onClose); List 面板 → plain 容器 (不包 Scroll)
    PCPageShell({
      mode: 'back',
      title: rs('readers_detail_title', '已读详情'),
      onBack: () => { this.onClose(); },
      contentContainer: 'plain'
    }) {
      if (this.loading) {
        Column() {
          Text(rs('loading', '加载中…'))
            .fontSize(13)
            .fontColor($r('app.color.pc_text_hint'))
        }
        .width('100%')
        .layoutWeight(1)
        .justifyContent(FlexAlign.Center)
      } else if (this.failed) {
        Column() {
          Text(this.errorText)
            .fontSize(13)
            .fontColor($r('app.color.pc_text_hint'))
            .textAlign(TextAlign.Center)
            .padding({ left: 16, right: 16 })
          // MyHidden 隐私提示 (仅展示层, 不做实际设置切换)
          if (this.hintText.length > 0) {
            Text(this.hintText)
              .fontSize(12)
              .fontColor($r('app.color.pc_accent'))
              .textAlign(TextAlign.Center)
              .margin({ top: 8 })
              .padding({ left: 16, right: 16 })
          }
        }
        .width('100%')
        .layoutWeight(1)
        .justifyContent(FlexAlign.Center)
      } else if (this.readers.length === 0) {
        Column() {
          Text(rs('readers_none', '暂无已读记录'))
            .fontSize(13)
            .fontColor($r('app.color.pc_text_hint'))
        }
        .width('100%')
        .layoutWeight(1)
        .justifyContent(FlexAlign.Center)
      } else {
        // List 虚拟化: LazyForEach 按可视区+缓存区懒加载 ListItem (ForEach 会一次性全量创建,
        // 已读者量大时首帧卡顿); key = userId_idx 保证唯一稳定, 数组整体替换时复用未变项
        List() {
          LazyForEach(this.ds, (item: ReaderItem, idx: number) => {
            ListItem() {
              Row() {
                // 头像: TGVAvatar 真实头像 (AvatarLoader 用户/会话缓存, 未就绪/失败回退首字母色块;
                // 非 @ReusableV2 变体 — 面板内不嵌 @ReusableV2 子组件)
                TGVAvatar({ name: item.name, uri: item.avatarUri, seed: item.userId, avatarSize: 36 })
                Column() {
                  Text(item.name)
                    .fontSize(14)
                    .fontColor($r('app.color.pc_text'))
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                  if (item.readDate > 0) {
                    Text(rs('history_read_at', '已读于 ') + formatDialogTime(item.readDate))
                      .fontSize(11)
                      .fontColor($r('app.color.pc_text_hint'))
                      .margin({ top: 2 })
                  }
                }
                .layoutWeight(1)
                .margin({ left: 10 })
                .alignItems(HorizontalAlign.Start)
              }
              .width('100%')
              .padding({ left: 16, right: 16, top: 10, bottom: 10 })
            }
          }, (item: ReaderItem, idx: number) => String(item.userId) + '_' + String(idx))
        }
        .layoutWeight(1)
        .divider({ strokeWidth: 0.5, color: $r('app.color.pc_divider'), startMargin: 62 })
      }
    }
  }
}

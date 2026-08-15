/**
 * 故事查看者明细面板 (R55 T1-3, 域 34 Stories; 对标 PC tdesktop media/stories
 * viewers 弹层 — 本人故事「谁查看了」列表)
 *
 * 数据链路: StoriesStore.fetchStoryViewers (commons/core, R54 F08 已封装) →
 * TDLibService.getStoryViewers (getStoryInteractions, td_api.h:33179 →
 * storyInteractions)。tl:13620 约束: "can be called only for stories posted on
 * behalf of the current user" — 仅能查当前账号自己发布的故事, 他人故事 TDLib 400,
 * 服务层吞错返回 undefined → 本面板错误态 + toast 兜底 (入口由宿主 fix-05 按
 * canGetInteractions 预判, 面板自身不重复预判)。
 *
 * 列表语义 (对标 PC viewers 弹层):
 *  - 行 = 头像 (TGAvatar) + 名字 + 相对时间; 行尾标注: Forward/Repost kind
 *    徽标 (storyInteractionTypeForward tl:33143 / Repost tl:33160) 或反应 emoji
 *    (View 变体 chosen_reaction_type, 自定义反应无 emoji 文本不展示);
 *  - 分页: 首页 offset='', 下一页传返回 nextOffset (不透明游标, ''=末页);
 *    列表触底 (onReachEnd) 自动翻页, 尾行加载指示;
 *  - 名字/头像惰性解析: user 行批量 (AvatarLoader.batchEnsureUsers 一次 getUser
 *    同时回填显示名+头像, 消除 fix-04 双 RPC); chat 行 (messageSenderChat 频/群
 *    转发来源) getChat + 会话头像链, 小并发队列 (RESOLVE_CONCURRENCY=4) 兜底;
 *    解析失败保持首字母占位不阻塞列表。
 *
 * 使用方式 (宿主契约, fix-05 StoryViewer 入口): 宿主覆盖层内直接构造本组件,
 * 传入 storyId/chatId, 显隐由宿主 @State 控制, 头部 ✕ 经 onClose 回调通知宿主收起。
 * 面板自取数据 (StoriesStore 单例), 无外部数据依赖。
 *
 * 已知限制 (首版): 无 View/Forward 页签分流 (getStoryInteractions 仅排序偏好,
 * 非类型切换, 见 StoriesStore.fetchStoryViewers 注释; PC 弹层页签后置);
 * 直播/未知来源不做特殊行样式。
 */
import { AvatarLoader, StoriesStore, rs, TDLibService, TGStoryInteractionKind, TGStoryViewer } from '@tgoh/core';
import { TGAvatar } from '../../ui/components/TGAvatar';

/** 每页查看者条数 (getStoryInteractions limit, tl:13623 "The maximum number of story
 *  interactions to return"; 与服务层 fetchStoryViewers 默认 50 对齐) */
const VIEWERS_PAGE_SIZE: number = 50;
/** chat 行 (转发来源) 异步解析并发数 (防 RPC 风暴; user 行已由批量解析覆盖,
 *  chat 行量少, 小并发队列兜底即可) */
const RESOLVE_CONCURRENCY: number = 4;

/** 列表行 (查看者 + 惰性解析的显示名/头像路径; 解析前首字母占位。
 *  uid = 数据源追加时分配的自增唯一键 (LazyForEach 稳定 key 用; 列表仅追加不删改,
 *  uid 生命周期内恒定, 与 reactionBursts/reactionSeq 同范式) */
interface ViewerRow {
  viewer: TGStoryViewer;
  name: string;
  avatarPath: string;
  uid: number;
}

/** 查看者列表 LazyForEach 数据源 (契约 §2.1.D: 热门故事查看者可达数千,
 *  长列表强制 LazyForEach; 分页 append 增量 onDataAdd, 行回填 onDataChange 只刷单行) */
class StoryViewersDataSource implements IDataSource {
  private rows: ViewerRow[] = [];
  private listeners: DataChangeListener[] = [];
  /** 行唯一键自增序号 (append 时分配; 仅追加不删改, 键恒定不漂移) */
  private seq: number = 0;

  totalCount(): number {
    return this.rows.length;
  }

  getData(index: number): ViewerRow {
    return this.rows[index];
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

  /** 分页追加 (每页就绪逐条 onDataAdd, 仅刷新新增区段; uid 在此分配) */
  append(more: ViewerRow[]): void {
    if (more.length === 0) return;
    const start: number = this.rows.length;
    for (const r of more) {
      this.rows.push({ viewer: r.viewer, name: r.name, avatarPath: r.avatarPath, uid: ++this.seq });
    }
    for (const l of this.listeners) {
      for (let i = start; i < this.rows.length; i++) {
        l.onDataAdd(i);
      }
    }
  }

  /** 单行回填 (名字/头像异步解析完成; onDataChange 只刷新该行, 不整表重建) */
  updateRow(idx: number, row: ViewerRow): void {
    if (idx < 0 || idx >= this.rows.length) return;
    this.rows[idx] = row;
    for (const l of this.listeners) {
      l.onDataChange(idx);
    }
  }

  /** 整表清空 (失败态重试前复位; onDataReloaded 通知全量重建) */
  reset(): void {
    this.rows = [];
    for (const l of this.listeners) {
      l.onDataReloaded();
    }
  }

  /** 按下标取行 (解析队列/回填按追加期恒定下标定位) */
  rowAt(idx: number): ViewerRow {
    return this.rows[idx];
  }
}

/** 查看者相对时间 (对齐查看器头部 storyRelativeTime 语义与文案键; 24h 故事期内的
 *  粗略相对时间, PC viewers 弹层同款) */
function viewerRelativeTime(ts: number): string {
  if (ts <= 0) return '';
  const diff = Math.floor(Date.now() / 1000) - ts;
  if (diff < 60) return rs('time_just_now', '刚刚');
  if (diff < 3600) return rs('time_min_ago', '%1$d 分钟前', Math.floor(diff / 60));
  if (diff < 86400) return rs('time_hour_ago', '%1$d 小时前', Math.floor(diff / 3600));
  return rs('time_day_ago', '%1$d 天前', Math.floor(diff / 86400));
}

@ComponentV2
export struct StoryViewersPanel {

  /** 故事 id (getStoryInteractions 载荷; story_id int32 全局唯一, 无需 poster chat id) */
  @Param @Require storyId: number = 0;
  /** 故事发布者会话 id (契约入参; 本面板数据层不需要, 为宿主上下文预留) */
  @Param @Require chatId: number = 0;
  /** 关闭回调 (宿主覆盖层置显隐 false 收起) */
  @Event onClose: () => void = () => {};

  /** 行列表数据源 (LazyForEach 唯一事实源; 分页 append 增量, 回填 updateRow 只刷单行) */
  private ds: StoryViewersDataSource = new StoryViewersDataSource();
  /** 首页加载中 (列表为空时展示居中加载态) */
  @Local loading: boolean = false;
  /** 首页拉取失败 (他人故事/网络异常; 错误文案 + 重试按钮) */
  @Local failed: boolean = false;
  /** 查看者总数 (storyInteractions.total_count; 头部计数展示, 0 不显示) */
  @Local totalCount: number = 0;
  /** 是否已到末页 (nextOffset='' 即末页, 停发 onReachEnd 翻页) */
  @Local endReached: boolean = false;
  /** 加载令牌 (防异步竞态: 销毁/重载后过期完成不落地, 与 StoryViewer mediaTokens 同范式) */
  private loadToken: number = 0;
  private destroyed: boolean = false;
  /** 翻页进行中 (防 onReachEnd 并发触发) */
  private pageLoading: boolean = false;
  /** 下一页不透明游标 (''=首页/末页; loadPage 成功回写) */
  private nextOffset: string = '';
  /** 待解析 chat 行的下标队列 (小并发消费, 见 pumpResolve; user 行不走本队列) */
  private resolveQueue: number[] = [];
  private resolveBusy: number = 0;

  aboutToAppear(): void {
    this.loadPage('');
  }

  aboutToDisappear(): void {
    this.destroyed = true;
    this.loadToken++;
  }

  // ==================== 数据加载 (StoriesStore.fetchStoryViewers) ====================

  /** 首页/翻页拉取 (offset='' 首页)。失败分路: 首页 → 错误态 + toast; 翻页 →
   *  toast 保留已加载行 (列表不瞬闪回退) */
  private async loadPage(offset: string): Promise<void> {
    if (this.pageLoading || this.destroyed) return;
    this.pageLoading = true;
    const token = this.loadToken;
    if (offset.length === 0) {
      this.loading = true;
      this.failed = false;
    }
    try {
      const page = await StoriesStore.getInstance().fetchStoryViewers(
        this.storyId, false, offset, VIEWERS_PAGE_SIZE);
      if (token !== this.loadToken || this.destroyed) return;
      this.loading = false;
      if (page === undefined) {
        if (offset.length === 0) {
          this.failed = true;
          this.toast(rs('story_viewers_load_failed', '获取查看者失败'));
        } else {
          this.toast(rs('story_viewers_load_more_failed', '加载更多查看者失败'));
        }
        return;
      }
      this.totalCount = page.totalCount;
      this.nextOffset = page.nextOffset;
      this.endReached = page.nextOffset.length === 0;
      // 新行追加进数据源 (append 分配 uid + 逐条 onDataAdd; 下标恒定, 供解析队列定位)
      const start: number = this.ds.totalCount();
      const fresh: ViewerRow[] = [];
      for (const v of page.viewers) {
        fresh.push({ viewer: v, name: '', avatarPath: '', uid: 0 });
      }
      this.ds.append(fresh);
      // 新行惰性解析: user 行批量 (batchEnsureUsers 一次 getUser 同时回填名字+头像,
      // fix-04 双 RPC 消除); chat 行 (转发来源, 量少) 入小并发队列逐行解析兜底
      const idxByUser: Map<number, number> = new Map();
      for (let i = start; i < this.ds.totalCount(); i++) {
        const row = this.ds.rowAt(i);
        if (row === undefined) continue;
        if (row.viewer.senderIsChat) {
          this.resolveQueue.push(i);
        } else {
          idxByUser.set(row.viewer.senderUserId, i);
        }
      }
      this.pumpResolve();
      if (idxByUser.size > 0) {
        this.batchResolveUserRows(idxByUser);
      }
    } catch (e) {
      if (token !== this.loadToken || this.destroyed) return;
      this.loading = false;
      if (offset.length === 0) {
        this.failed = true;
        this.toast(rs('story_viewers_load_failed', '获取查看者失败'));
      } else {
        this.toast(rs('story_viewers_load_more_failed', '加载更多查看者失败'));
      }
    } finally {
      this.pageLoading = false;
    }
  }

  /** 列表触底翻页 (末页/加载中短路) */
  private loadMore(): void {
    if (this.endReached || this.pageLoading || this.loading || this.destroyed) return;
    this.loadPage(this.nextOffset);
  }

  // ==================== 名字/头像惰性解析 (小并发队列) ====================

  /** 队列消费 (chat 行): 保持最多 RESOLVE_CONCURRENCY 条在途; 单条完成递归补位 */
  private pumpResolve(): void {
    while (this.resolveBusy < RESOLVE_CONCURRENCY && this.resolveQueue.length > 0) {
      const idx = this.resolveQueue.shift();
      if (idx === undefined) break;
      this.resolveBusy++;
      this.resolveRow(idx).then((): void => {
        this.resolveBusy--;
        this.pumpResolve();
      }).catch((): void => {
        // resolveRow 内部已吞错, 此处兜底防 Promise 链路中断
        this.resolveBusy--;
        this.pumpResolve();
      });
    }
  }

  /** 用户行批量解析 (fix-04 双 RPC 消除): batchEnsureUsers 并发 getUser 一次,
   *  同时回填显示名 (返回 Map) 与头像路径 (userCache); 行下标恒定 (数据源仅追加),
   *  按 idxByUser 反查回填; 名字未解析出的用户保持占位 (头像链退避自动续链回填) */
  private batchResolveUserRows(idxByUser: Map<number, number>): void {
    const loader = AvatarLoader.getInstance();
    const userIds: number[] = [];
    idxByUser.forEach((idx: number, userId: number): void => {
      userIds.push(userId);
    });
    loader.batchEnsureUsers(userIds).then((names: Map<number, string>): void => {
      if (this.destroyed) return;
      idxByUser.forEach((idx: number, userId: number): void => {
        const name = names.get(userId);
        if (name === undefined || name.length === 0) return;   // 本轮未解析出 (弱网): 保持占位
        const row = this.ds.rowAt(idx);
        if (row === undefined || row.name.length > 0) return;   // 行已不存在/已回填 (页间重复用户)
        this.ds.updateRow(idx, { viewer: row.viewer, name: name, avatarPath: loader.getUserAvatarPath(userId, name), uid: row.uid });
      });
    }).catch((): void => {
      // batchEnsureUsers 内部吞错, 此处兜底防 Promise 链路中断
    });
  }

  /** 单行解析 (chat 行): messageSenderChat → getChat(title+会话头像)。user 行已由
   *  loadPage 后的批量解析 (batchEnsureUsers) 覆盖, 不再走本队列。失败保持首字母占位 */
  private async resolveRow(idx: number): Promise<void> {
    const row = this.ds.rowAt(idx);
    if (row === undefined) return;
    const v = row.viewer;
    if (!v.senderIsChat) return;   // 防御: user 行不应入队 (批量链已覆盖)
    try {
      const chat = await TDLibService.getInstance().getChat(v.senderUserId);
      let name: string = String(chat['title'] ?? '');
      if (name.length === 0) name = rs('story_viewers_unknown_name', '未知用户');
      const avatar = await AvatarLoader.getInstance().ensureLoaded(v.senderUserId);
      this.updateRow(idx, name, avatar);
    } catch (e) {
      // 单行解析失败 (断网等): 保持首字母占位, 不阻塞其余行与列表滚动
    }
  }

  /** 行回填 (数据源 updateRow → onDataChange 只刷单行; 解析期间行下标恒定, 无并发写冲突) */
  private updateRow(idx: number, name: string, avatarPath: string): void {
    if (this.destroyed) return;
    const row = this.ds.rowAt(idx);
    if (row === undefined) return;
    this.ds.updateRow(idx, { viewer: row.viewer, name: name, avatarPath: avatarPath, uid: row.uid });
  }

  /** 行尾标注: Forward/Repost kind 徽标 (PC 弹层同类分流提示; 自定义反应无 emoji
   *  文本不展示); View 且有反应 → 反应 emoji */
  private kindSuffix(v: TGStoryViewer): string {
    if (v.kind === TGStoryInteractionKind.Forward) return rs('story_viewers_kind_forward', '转发');
    if (v.kind === TGStoryInteractionKind.Repost) return rs('story_viewers_kind_repost', '转载');
    return v.reactionEmoji;
  }

  /** 错误提示 (V2 组件经 getUIContext 取 PromptAction; showToast 官方语义: 全局短
   *  提示, 连续调用自动排队; 陷阱: 组件销毁后调用无宿主上下文报错 → destroyed 前置
   *  守卫 + try/catch 兜底) */
  private toast(msg: string): void {
    if (this.destroyed) return;
    try {
      // 鸿蒙 UI 能力: promptAction.showToast 全局轻提示, 文案短/连续调用自动排队; 组件销毁后调用会报错 → destroyed 守卫 + catch 兜底
      this.getUIContext().getPromptAction().showToast({ message: msg });
    } catch (e) {
      // 宿主已销毁: 静默
    }
  }

  build() {
    Column() {
      // 头部: 标题 + 计数 + 关闭 ✕ (对齐查看器覆盖层头部样式, 面板全屏盖于故事上)
      Row() {
        Text(rs('story_viewers_title', '查看者'))
          .fontSize(17)
          .fontColor('#FFFFFFFF')
          .fontWeight(FontWeight.Medium)
        if (this.totalCount > 0) {
          Text(String(this.totalCount))
            .fontSize(14)
            .fontColor('#B3FFFFFF')
            .margin({ left: 8 })
        }
        Blank()
        Text('✕')
          .fontSize(20)
          .fontColor('#FFFFFFFF')
          .padding(8)
          .accessibilityText(rs('close', '关闭'))
          .onClick(() => {
            this.onClose();
          })
      }
      .width('100%')
      .padding({ left: 20, right: 20, top: 12, bottom: 12 })

      if (this.loading && this.ds.totalCount() === 0) {
        // 加载态 (首页): 居中 LoadingProgress + 文案
        Column() {
          LoadingProgress()
            .width(36)
            .height(36)
            .color('#FFFFFFFF')
          Text(rs('story_viewers_loading', '加载中…'))
            .fontSize(14)
            .fontColor('#B3FFFFFF')
            .margin({ top: 12 })
        }
        .width('100%')
        .layoutWeight(1)
        .justifyContent(FlexAlign.Center)
      } else if (this.failed && this.ds.totalCount() === 0) {
        // 错误态 (首页失败): 文案 + 重试 (他人故事 TDLib 400 / 断网等)
        Column() {
          Text(rs('story_viewers_load_failed', '获取查看者失败'))
            .fontSize(14)
            .fontColor('#B3FFFFFF')
          Button(rs('story_viewers_retry', '重试'))
            .fontSize(14)
            .height(36)
            .margin({ top: 16 })
            .backgroundColor($r('app.color.pc_accent'))
            .fontColor(Color.White)
            .onClick(() => {
              this.ds.reset();
              this.nextOffset = '';
              this.endReached = false;
              this.loadPage('');
            })
        }
        .width('100%')
        .layoutWeight(1)
        .justifyContent(FlexAlign.Center)
      } else if (this.ds.totalCount() === 0) {
        // 空态: 无人观看 (total_count=0 / 无互动条目)
        Column() {
          Text(rs('story_viewers_empty', '暂无查看者'))
            .fontSize(14)
            .fontColor('#B3FFFFFF')
        }
        .width('100%')
        .layoutWeight(1)
        .justifyContent(FlexAlign.Center)
      } else {
        List() {
          // LazyForEach 虚拟化 (契约 §2.1.D: 查看者可达数千, 长列表强制; 稳定 key = 数据源
          // 追加期分配的自增 uid, 禁止 index — 行回填 (名字/头像) 经 onDataChange 只刷单行)
          LazyForEach(this.ds, (row: ViewerRow) => {
            ListItem() {
              Row() {
                TGAvatar({
                  name: row.name,
                  uri: row.avatarPath,
                  seed: row.viewer.senderUserId,
                  avatarSize: 40,
                })
                Column() {
                  Text(row.name)
                    .fontSize(15)
                    .fontColor('#FFFFFFFF')
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                  Text(viewerRelativeTime(row.viewer.date))
                    .fontSize(12)
                    .fontColor('#B3FFFFFF')
                    .margin({ top: 2 })
                }
                .alignItems(HorizontalAlign.Start)
                .layoutWeight(1)
                .margin({ left: 12 })
                Text(this.kindSuffix(row.viewer))
                  .fontSize(14)
                  .fontColor('#B3FFFFFF')
              }
              .width('100%')
              .padding({ left: 20, right: 20, top: 10, bottom: 10 })
            }
          }, (row: ViewerRow): string => 'v_' + row.uid)
          // 尾行加载指示 (未到末页时驻留, 触底自动翻页)
          if (!this.endReached) {
            ListItem() {
              Row() {
                LoadingProgress()
                  .width(22)
                  .height(22)
                  .color('#99FFFFFF')
                Text(rs('story_viewers_loading', '加载中…'))
                  .fontSize(13)
                  .fontColor('#99FFFFFF')
                  .margin({ left: 8 })
              }
              .width('100%')
              .justifyContent(FlexAlign.Center)
              .padding({ top: 12, bottom: 12 })
            }
          }
        }
        .width('100%')
        .layoutWeight(1)
        .scrollBar(BarState.Off)
        .onReachEnd(() => {
          this.loadMore();
        })
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor('#0D0D0D')
  }
}

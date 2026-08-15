/**
 * 故事创作面板 (R13 FIX-34b, 域 34 Stories 创作端首版 MVP)
 *
 * 对标: 安卓 StoryRecorder 降级链 (survey feature-34 §2 迁移评估 3 / §6 阶段 B —
 * 首版 Picker + caption + postStory, 完整录制器/涂鸦/拼贴/主题/专辑后置);
 * PC tdesktop 不支持创建故事 (纯查看, survey §1), 创作语义以安卓为蓝本。
 *
 * 流程: PhotoViewPicker 选媒体 (照片/视频) → copyPickerUriToCache 落盘
 * (picker URI 为临时只读授权且非文件系统路径, TDLib inputFileLocal 必经
 * check_full_local_location realpath 校验 — 同 Composer/GroupInfoPanel 转换链) →
 * 预览 → caption 输入 → 可见性 (所有人/仅密友/自定义名单三档, R31 34-11:
 * 自定义名单 = storyPrivacySettingsSelectedUsers, 联系人列表多选, 同
 * AddMemberPanel.loadContacts 链路; R34 FIX-K6 完善: 选择器搜索过滤 +
 * 已选 chips 移除 + 空名单拦截 + LazyForEach 大名单虚拟化) →
 * 过期档位 (6h/12h/24h/48h, R54 F09: postStory active_period 白名单
 * STORY_ACTIVE_PERIODS, 默认 24h; 48h 仅 Premium 按钮置灰提示) →
 * StoriesStore.postStory
 * (preliminaryUploadFile + postStory, 载荷核对见该处) → 发布中 →
 * 成功 toast + 关闭 + refreshSources 刷新横条 (R34 FIX-S3)。
 * R49 F46 (R48 A34 F1 修复): 发布失败不再静默 — 失败时保留输入内容 + 失败态
 * (toast + 重试按钮, 重试复用本发布链)。失败分三路:
 *  - 立即失败 (postStory 返回 undefined, 预上传/请求异常): 面板内失败态 + 通用文案;
 *  - 后台上传终态失败 (updateStoryPostFailed, 错误信息经 StoriesStore 保留条目
 *    TGStory.postError/postErrorType 回传): 订阅终态事件 → 失败态 + 错误类型映射文案;
 *  - 终态超时兜底 (待终态 5min 未达, 弱网悬挂): 转失败态防面板卡死"发布中…"。
 *
 * 数据契约: 宿主 (当前为 DialogsScreen 左栏, features/dialogs, R14 收口) 以
 * bindSheet {height:420, showClose, dragBar} 半屏承载; 目标态二选一 —
 * 全屏 bindContentCover 挂窗口根 (契约 §3#3, 挂非窗口根全屏窗口下不显示) 或 Sheet 420;
 * 面板本体按全屏黑底设计, 420 半屏下媒体预览区自动压缩。发布目标恒为自身
 * (Saved Messages chat = 自身 user id, StoriesStore.postStory 内部经 getMyChatId
 * 取, 无需外部传 chatId)。
 *
 * 已知限制 (首版): 视频不探时长 (duration=0 由 TDLib 探测; >60s 短视频限制
 * inputStoryContentVideo.duration:0-60 由服务端拒绝); 单条媒体, 专辑/多选后置;
 * 发布中进度条占位 (上传进度事件接入后置)。
 */
import { photoAccessHelper } from '@kit.MediaLibraryKit';
import { display } from '@kit.ArkUI';
import { copyPickerUriToCache, toFileUri, PCDialogDataSource } from '@tgoh/utils';
import { StoriesStore, StoriesListener, TDLibService, TGStory, rs, STORY_ACTIVE_PERIODS } from '@tgoh/core';
import { ChatFacade } from '@tgoh/core';

/** R49 F46 (R48 A34 F1): 待终态超时兜底 (ms) — postStory 受理后 5min 未收终态事件
 *  (弱网上传悬挂) 转失败态, 防面板长期卡死"发布中…" (终态通常数秒内到达) */
const STORY_POST_PENDING_TIMEOUT_MS: number = 5 * 60 * 1000;

/** 面板档位: 可见性 (StoryPrivacySettings 三档, tl:8824-8835) */
export enum StoryPostPrivacy {
  Everyone = 0,   // storyPrivacySettingsEveryone (tl:8826)
  CloseFriends = 1, // storyPrivacySettingsCloseFriends (tl:8832)
  SelectedUsers = 2, // storyPrivacySettingsSelectedUsers (tl:8835, R31 34-11 自定义名单)
}

/** 名单选择候选 (联系人; getContacts + getUser 16 并发拉详情, 同 AddMemberPanel.loadContacts) */
interface PickerUser {
  userId: number;
  title: string;
}

@ComponentV2
export struct StoryPostPanel {

  /** 关闭回调 (宿主置 false 收起挂载层 — bindSheet showStoryPost / Cover 通用) */
  @Param onClose: () => void = () => {};

  /** 已选媒体本地路径 (picker URI 落盘后的物理路径; ''=未选) */
  @Local previewPath: string = '';
  /** 是否视频故事 (选媒体时按类型设置, 决定预览组件与 postStory content 载荷) */
  @Local isVideo: boolean = false;
  /** 故事文案 (caption) */
  @Local caption: string = '';
  /** 可见性档位 (默认所有人) */
  @Local privacy: StoryPostPrivacy = StoryPostPrivacy.Everyone;
  /** R54 F09: 过期档位 (秒; postStory active_period, STORY_ACTIVE_PERIODS 白名单
   *  6h/12h/24h/48h, 默认 24h; 48h 仅 Premium — isPremiumUser 门控按钮) */
  @Local activePeriod: number = 24 * 3600;
  // ===== R31 34-11: 自定义名单 (storyPrivacySettingsSelectedUsers) =====
  /** 已选名单 user_id 列表 (发布载荷; 空=未选择) */
  @Local selectedUserIds: number[] = [];
  /** 已选名单展示项 (userId+名字, 名单区 chip 渲染, 可逐个移除) */
  @Local pickedUsers: PickerUser[] = [];
  /** 名单选择器展开 (覆盖层) */
  @Local showPicker: boolean = false;
  /** 选择器联系人候选 (全量, 展示走 pickerDs 过滤视图) */
  @Local pickerList: PickerUser[] = [];
  /** 选择器暂存选中 (确定时合并回 pickedUsers/selectedUserIds; Set 查询 O(1), 同 ForwardPanel.selectedIds) */
  @Local pickerSelected: Set<number> = new Set<number>();
  /** 选择器搜索词 (R34 FIX-K6: 按名字过滤, 空词回全量) */
  @Local pickerQuery: string = '';
  /** 过滤结果数据源 (LazyForEach 虚拟化, 千联系人只渲染可视区; 同 ContactsPanel.filteredDs) */
  private pickerDs: PCDialogDataSource<PickerUser> = new PCDialogDataSource<PickerUser>();
  @Local pickerLoading: boolean = false;
  @Local pickerFailed: boolean = false;
  private pickerLoaded: boolean = false;
  /** 发布中 (禁重复提交 + 展示进度占位) */
  @Local busy: boolean = false;
  // ===== R49 F46 (R48 A34 F1 修复): 发布失败态 (保留输入 + toast + 重试) =====
  /** 发布失败态 (立即失败 postStory=undefined / 后台上传终态失败 / 待终态超时) */
  @Local postFailed: boolean = false;
  /** 失败提示文案 (错误类型映射 > TDLib error.message > 通用; 失败横幅展示) */
  @Local postErrorText: string = '';
  /** 待终态临时故事 id (postStory 受理后置; updateStoryPostSucceeded/Failed 收口) */
  private pendingStoryId: number = -1;
  /** 待终态临时故事 posterChatId (getStory 定位) */
  private pendingChatId: number = -1;
  /** 待终态超时定时器 (终态长期未达转失败态; -1=未启用) */
  private pendingTimer: number = -1;
  /** 面板已销毁 (宿主收起 bindSheet 触发 aboutToDisappear): 异步续体/订阅回调不得再触碰
   *  UI 或注册新订阅 (发布本身由 TDLib/StoriesStore 后台维护, 终态经 updateStory* 事件
   *  落地, 面板不残留订阅/定时器 — 对齐 StoriesStore「组件 aboutToDisappear 自行退订」约定) */
  private disappeared: boolean = false;
  /** 视频预览控制器 (成员持有, 防 @Builder 每次重建 new 导致播放器重启) */
  private videoController: VideoController = new VideoController();

  /** 故事发布预览图解码上限宽 (vp): 显示尺寸 2x — display 屏幕 vp 尺寸 ×2 (sourceSize 官方语义:
   *  解码分辨率上限, 超限等比缩放; 发布面板预览按全屏显示预算 2x, 2x 覆盖高密度屏), 异常兜底 2048
   *  (R48 B09-02: 相册原图 12MP 全解码 ≈ 48MB 位图峰值, 按显示 2x 解码缩放) */
  private storyCapW(): number {
    try {
      const d = display.getDefaultDisplaySync();
      return Math.round((d.width / Math.max(d.densityPixels, 1)) * 2);
    } catch (e) {
      return 2048;
    }
  }

  /** 故事发布预览图解码上限高 (vp), 同 storyCapW 语义 */
  private storyCapH(): number {
    try {
      const d = display.getDefaultDisplaySync();
      return Math.round((d.height / Math.max(d.densityPixels, 1)) * 2);
    } catch (e) {
      return 2048;
    }
  }

  /** 选媒体 (照片) — PhotoViewPicker (photoAccessHelper, 免权限, 同 GroupInfoPanel.pickGroupPhoto) */
  private async pickPhoto(): Promise<void> {
    if (this.busy) return;
    try {
      const options = new photoAccessHelper.PhotoSelectOptions();
      options.maxSelectNumber = 1;
      options.MIMEType = photoAccessHelper.PhotoViewMIMETypes.IMAGE_TYPE;
      const photoPicker = new photoAccessHelper.PhotoViewPicker();
      // select(): 官方语义 — 返回 PhotoSelectResult.photoUris (选中项 uri 列表, 顺序=点选顺序;
      // 用户取消 → 空数组, 直接 return 不发起后续流程; pickVideo 同款不再重复批注)
      const result = await photoPicker.select(options);
      // E''29 终查: await 期间面板被收起 (dragBar/遮罩/系统返回) → 续体不再触碰已销毁实例
      if (this.disappeared) return;
      const uris = result.photoUris;
      if (uris.length === 0) return;
      // picker URI 只读授权 → 拷入 cacheDir 得物理路径 (TDLib inputFileLocal fopen 只认物理路径)
      const realPath: string = await copyPickerUriToCache(uris[0], 'story_', 'photo');
      if (this.disappeared) return; // 拷贝 (视频耗时) 期间面板收起: 不写预览态/不弹 toast
      if (realPath.length === 0) {
        this.getUIContext().getPromptAction().showToast({ message: rs('story_read_photo_failed', '无法读取所选照片') });
        return;
      }
      this.previewPath = realPath;
      this.isVideo = false;
    } catch (e) {
      if (this.disappeared) return; // 销毁后异常: 不再弹 toast
      this.getUIContext().getPromptAction().showToast({ message: rs('story_pick_photo_failed', '选择照片失败') });
    }
  }

  /** 选媒体 (视频) — 同 pickPhoto, MIMEType 切 VIDEO_TYPE */
  private async pickVideo(): Promise<void> {
    if (this.busy) return;
    try {
      const options = new photoAccessHelper.PhotoSelectOptions();
      options.maxSelectNumber = 1;
      options.MIMEType = photoAccessHelper.PhotoViewMIMETypes.VIDEO_TYPE;
      const photoPicker = new photoAccessHelper.PhotoViewPicker();
      const result = await photoPicker.select(options);
      // E''29 终查: await 期间面板被收起 → 续体不再触碰已销毁实例 (同 pickPhoto)
      if (this.disappeared) return;
      const uris = result.photoUris;
      if (uris.length === 0) return;
      const realPath: string = await copyPickerUriToCache(uris[0], 'story_', 'video');
      if (this.disappeared) return; // 拷贝 (视频耗时) 期间面板收起: 不写预览态/不弹 toast
      if (realPath.length === 0) {
        this.getUIContext().getPromptAction().showToast({ message: rs('story_read_video_failed', '无法读取所选视频') });
        return;
      }
      this.previewPath = realPath;
      this.isVideo = true;
    } catch (e) {
      if (this.disappeared) return; // 销毁后异常: 不再弹 toast
      this.getUIContext().getPromptAction().showToast({ message: rs('story_pick_video_failed', '选择视频失败') });
    }
  }

  /**
   * 发布 → StoriesStore.postStory (预上传 + postStory 载荷见该处注释)。
   * R49 F46 (R48 A34 F1 修复): 失败不再静默 — 保留输入内容 + 失败态 (toast + 重试按钮,
   * 重试复用本发布链):
   *  - 立即失败 (postStory 返回 undefined, 预上传/请求异常): 失败态 + 通用文案;
   *  - 已受理 (返回 is_being_posted 临时故事): 面板停留"发布中…", 订阅终态事件
   *    (updateStoryPostSucceeded → 成功收口; updateStoryPostFailed → 失败态 + 错误文案);
   *  - 待终态超时兜底 (STORY_POST_PENDING_TIMEOUT_MS): 转失败态防卡死。
   */
  private async publish(): Promise<void> {
    if (this.busy) return;
    if (this.previewPath.length === 0) {
      this.getUIContext().getPromptAction().showToast({ message: rs('story_need_media', '请先选择照片或视频') });
      return;
    }
    if (this.privacy === StoryPostPrivacy.SelectedUsers && this.selectedUserIds.length === 0) {
      // 自定义名单档位未选人: TDLib 拒绝空名单 (storyPrivacySettingsSelectedUsers.user_ids 需非空)
      this.getUIContext().getPromptAction().showToast({ message: rs('story_need_users', '请选择至少一位联系人') });
      return;
    }
    // 重试: 清上次失败态 (媒体/caption/名单输入内容原样保留)
    this.postFailed = false;
    this.postErrorText = '';
    this.busy = true;
    const st = await StoriesStore.getInstance().postStory(
      this.previewPath, this.isVideo, this.caption, this.privacyName(), this.selectedUserIds,
      this.activePeriod);
    // 面板在 await 期间被宿主收起 (dragBar 下滑/遮罩点击/系统返回): 实例已销毁,
    // 后续分支 (busy 复位/失败态/待终态订阅) 一律跳过, 不触碰已销毁实例
    if (this.disappeared) return;
    if (st === undefined) {
      // 立即失败 (预上传/请求异常, postStory 已 L.warn 留痕): 失败态 + toast, 输入保留
      this.busy = false;
      this.enterFailed(rs('story_post_failed', '发布失败，请重试'));
      return;
    }
    if (st.isBeingPosted) {
      // TDLib 已受理 (后台上传/发布中): 面板停留"发布中…", 订阅终态事件收口
      this.pendingStoryId = st.id;
      this.pendingChatId = st.posterChatId;
      this.startPendingWatch();
      return;
    }
    // 直接终态 (预上传已完成, TDLib 直接返回正式故事)
    this.finishSuccess();
  }

  /** 发布成功收口: 成功 toast + 横条刷新 + 关闭面板 (发布中待终态成功路径同款) */
  private finishSuccess(): void {
    this.busy = false;
    this.stopPendingWatch();
    this.getUIContext().getPromptAction().showToast({ message: rs('story_posted', '故事已发布') });
    // R34 FIX-S3: 发布成功刷新 — loadActiveStories → updateChatActiveStories 回推落地 →
    // 横条即时含「我的故事」新环 (postStory 已本地 upsert 临时故事 + notify, 此处补全量源刷新)
    StoriesStore.getInstance().refreshSources();
    this.onClose();
  }

  /** 进入发布失败态: 保留输入内容, 显示失败横幅 + toast (重试按钮在横幅内) */
  private enterFailed(message: string): void {
    this.busy = false;
    this.stopPendingWatch();
    this.postFailed = true;
    this.postErrorText = message;
    this.getUIContext().getPromptAction().showToast({ message: message });
  }

  /** 失败文案: 错误类型映射 (CanPostStoryResult 变体 tl:8433-8451) > TDLib error.message > 通用 */
  private failureText(st: TGStory): string {
    const t = st.postErrorType ?? '';
    if (t === 'canPostStoryResultPremiumNeeded') {
      return rs('story_post_failed_premium', '发布失败：需要 Telegram Premium');
    }
    if (t === 'canPostStoryResultBoostNeeded') {
      return rs('story_post_failed_boost', '发布失败：该会话需要更多 Boost');
    }
    if (t === 'canPostStoryResultActiveStoryLimitExceeded') {
      return rs('story_post_failed_active_limit', '发布失败：活动故事已达上限');
    }
    if (t === 'canPostStoryResultWeeklyLimitExceeded') {
      return rs('story_post_failed_weekly', '发布失败：本周故事发布已达上限');
    }
    if (t === 'canPostStoryResultMonthlyLimitExceeded') {
      return rs('story_post_failed_monthly', '发布失败：本月故事发布已达上限');
    }
    if (t === 'canPostStoryResultLiveStoryIsActive') {
      return rs('story_post_failed_live', '发布失败：直播故事进行中');
    }
    if (st.postError !== undefined && st.postError.length > 0) {
      return st.postError;
    }
    return rs('story_post_failed', '发布失败，请重试');
  }

  // ===== R49 F46 (R48 A34 F1 修复): 待终态订阅 (postStory 受理 → 终态事件收口) =====

  /** 订阅 StoriesStore.onChanged (终态事件同步回调) + 启动超时兜底 */
  private startPendingWatch(): void {
    if (this.disappeared) return; // 面板已销毁: 不再注册订阅/定时器 (发布结果由后台事件维护)
    this.stopPendingWatch();
    StoriesStore.getInstance().onChanged(this.onStoreChanged);
    this.pendingTimer = setTimeout((): void => {
      this.pendingTimer = -1;
      if (this.disappeared) return; // 销毁竞态兜底 (stopPendingWatch 已清定时器, 此处防排队回调)
      if (this.pendingStoryId > 0 && !this.postFailed) {
        // 终态长期未达 (弱网上传悬挂): 转失败态, 输入保留可重试
        this.enterFailed(rs('story_post_timeout', '发布超时，请重试'));
      }
    }, STORY_POST_PENDING_TIMEOUT_MS);
  }

  /** 终态回调: 失败 (postError 落地) → 失败态 + 错误文案; 临时故事消失
   *  (updateStoryPostSucceeded 替换/移除) → 成功收口; 仍在且无错误 (上传中) → 继续等待 */
  private onStoreChanged = (): void => {
    if (this.disappeared) return; // 面板已销毁 (await 期间收起): 忽略终态事件, 不触碰已销毁实例
    if (this.pendingStoryId <= 0) return;
    const st = StoriesStore.getInstance().getStory(this.pendingChatId, this.pendingStoryId);
    if (st !== undefined && st.postError !== undefined) {
      this.enterFailed(this.failureText(st));
      return;
    }
    if (st === undefined) {
      this.finishSuccess();
    }
  };

  /** 释放待终态订阅/定时器 (成功收口/失败态/面板销毁时调用; 幂等) */
  private stopPendingWatch(): void {
    if (this.pendingTimer >= 0) {
      clearTimeout(this.pendingTimer);
      this.pendingTimer = -1;
    }
    if (this.pendingStoryId > 0) {
      StoriesStore.getInstance().removeListener(this.onStoreChanged);
      this.pendingStoryId = -1;
      this.pendingChatId = -1;
    }
  }

  /** R49 F46: 面板销毁释放待终态订阅/定时器 (bindSheet 收起即销毁);
   *  置 disappeared 守卫 — await 期间的异步续体/订阅回调不再触碰已销毁实例 */
  aboutToDisappear(): void {
    this.disappeared = true;
    this.stopPendingWatch();
  }

  /** 可见性档位 → postStory privacy 参数 ('everyone'|'closeFriends'|'selectedUsers', 见 StoriesStore.postStory) */
  private privacyName(): string {
    if (this.privacy === StoryPostPrivacy.CloseFriends) return 'closeFriends';
    if (this.privacy === StoryPostPrivacy.SelectedUsers) return 'selectedUsers';
    return 'everyone';
  }

  // ===== R31 34-11: 自定义名单选择器 (联系人列表多选, 同 AddMemberPanel.loadContacts) =====

  /** 打开选择器: 初始化暂存选中 = 当前名单, 重置搜索, 联系人列表懒加载 */
  private openPicker(): void {
    const s: Set<number> = new Set<number>();
    for (const id of this.selectedUserIds) s.add(id);
    this.pickerSelected = s;
    this.pickerQuery = '';
    this.pickerDs.update(this.pickerList);
    this.showPicker = true;
    this.loadPickerContacts();
  }

  private async loadPickerContacts(): Promise<void> {
    if (this.pickerLoaded) return;
    this.pickerLoading = true;
    this.pickerFailed = false;
    try {
      const res = await TDLibService.getInstance().getContacts();
      // E''29 终查: getContacts await 期间面板被收起 → 续体不再触碰已销毁实例
      if (this.disappeared) return;
      const userIds = res['user_ids'] as number[];
      const list: PickerUser[] = [];
      if (userIds && userIds.length > 0) {
        for (let i = 0; i < userIds.length; i += 16) {
          const batch: number[] = userIds.slice(i, i + 16);
          const promises: Promise<PickerUser | undefined>[] = batch.map(async (id: number): Promise<PickerUser | undefined> => {
            try {
              const u = await ChatFacade.get().getUser(id);
              const firstName = String(u['first_name'] ?? '');
              const lastName = String(u['last_name'] ?? '');
              const title = (firstName + ' ' + lastName).trim();
              return {
                userId: id,
                title: title.length > 0 ? title : rs('unknown_user', '未知用户'),
              };
            } catch (e2) {
              return undefined;
            }
          });
          const batchResult: (PickerUser | undefined)[] = await Promise.all(promises);
          if (this.disappeared) return; // 批量详情 await 期间面板收起: 中止构建, 防整表联系人空转
          for (const item of batchResult) {
            if (item !== undefined) list.push(item);
          }
        }
        list.sort((a: PickerUser, b: PickerUser): number => {
          return a.title.localeCompare(b.title);
        });
      }
      this.pickerList = list;
      this.pickerLoaded = true;
      // 加载完成后按当前搜索词出过滤视图 (openPicker 已重置 query, 通常为全量)
      this.doPickerFilter();
    } catch (e) {
      if (this.disappeared) return; // 销毁后异常: 不再写失败态
      this.pickerFailed = true;
    } finally {
      if (this.disappeared) return; // 销毁后不再写 loading 态
      this.pickerLoading = false;
    }
  }

  /** 搜索过滤 (title 大小写不敏感; 空词回全量, 结果走 LazyForEach 数据源) */
  private doPickerFilter(): void {
    const q: string = this.pickerQuery.trim().toLowerCase();
    if (q.length === 0) {
      this.pickerDs.update(this.pickerList);
      return;
    }
    const result: PickerUser[] = [];
    for (let i = 0; i < this.pickerList.length; i++) {
      if (this.pickerList[i].title.toLowerCase().indexOf(q) >= 0) {
        result.push(this.pickerList[i]);
      }
    }
    this.pickerDs.update(result);
  }

  private pickerIsSel(userId: number): boolean {
    return this.pickerSelected.has(userId);
  }

  private togglePicker(userId: number): void {
    const next: Set<number> = new Set<number>(this.pickerSelected);
    if (next.has(userId)) {
      next.delete(userId);
    } else {
      next.add(userId);
    }
    this.pickerSelected = next;
  }

  /** 确定: 暂存选中合并回名单 (覆盖原名单), 收起到主面板名单区 */
  private confirmPicker(): void {
    // 空名单拦截: 全部取消后点确定 → 提示并停留在选择器 (发布端 publish 同样拦截)
    if (this.pickerSelected.size === 0) {
      this.getUIContext().getPromptAction().showToast({ message: rs('story_need_users', '请选择至少一位联系人') });
      return;
    }
    const picked: PickerUser[] = [];
    const ids: number[] = [];
    for (const p of this.pickerList) {
      if (this.pickerSelected.has(p.userId)) {
        picked.push(p);
        ids.push(p.userId);
      }
    }
    this.pickedUsers = picked;
    this.selectedUserIds = ids;
    this.showPicker = false;
    this.privacy = StoryPostPrivacy.SelectedUsers;
  }

  /** 选择器已选 chips 移除 (点 ✕ 即取消选中, 列表行勾选态随之同步) */
  private removePickerSel(userId: number): void {
    const next: Set<number> = new Set<number>(this.pickerSelected);
    next.delete(userId);
    this.pickerSelected = next;
  }

  /** 名单区移除单个用户 (chip ×) */
  private removePicked(userId: number): void {
    const next: PickerUser[] = [];
    const nextIds: number[] = [];
    for (let i = 0; i < this.pickedUsers.length; i++) {
      if (this.pickedUsers[i].userId !== userId) {
        next.push(this.pickedUsers[i]);
        nextIds.push(this.pickedUsers[i].userId);
      }
    }
    this.pickedUsers = next;
    this.selectedUserIds = nextIds;
  }

  @Builder
  mediaPreview() {
    Stack({ alignContent: Alignment.Center }) {
      if (this.previewPath.length > 0) {
        if (this.isVideo) {
          // 视频预览 (本地物理路径; 正式发布后查看器经 StoriesStore 详情链路播放)
          Video({ src: toFileUri(this.previewPath), controller: this.videoController })
            .width('100%')
            .height('100%')
            .objectFit(ImageFit.Contain)
        } else {
          Image(toFileUri(this.previewPath))
            .width('100%')
            .height('100%')
            // sourceSize: 官方语义 — 解码分辨率上限, 内存按解码尺寸计; 发布预览按显示 2x 解码 (display 动态取值, 异常兜底 2048; R48 B09-02: 相册原图 12MP 全解码 ≈ 48MB 位图峰值)
            .sourceSize({ width: this.storyCapW(), height: this.storyCapH() })
            .objectFit(ImageFit.Contain)
        }
      } else {
        // 未选媒体: 占位 (选照片/选视频按钮在下方操作区)
        Column({ space: 8 }) {
          Text('📱').fontSize(48)
          Text(rs('story_pick_hint', '选择照片或视频，发布为故事')).fontSize(14).fontColor('#B3FFFFFF')
        }
      }
    }
    .width('100%')
    .layoutWeight(1)
    .backgroundColor('#000000')
  }

  build() {
    Stack() {
      // 全屏黑色底 (与 StoryViewer 同款沉浸式)
      Column() {
        // 顶栏: 标题 + 关闭
        Row() {
          Text(rs('story_post_desc', '发布故事')).fontSize(17).fontColor('#FFFFFFFF').fontWeight(FontWeight.Medium)
          Blank()
          Text('✕').fontSize(20).fontColor('#FFFFFFFF')
            .padding(8)
            .onClick(() => {
              if (!this.busy) this.onClose();
            })
        }
        .width('100%')
        .padding({ left: 20, right: 20, top: 12, bottom: 12 })

        // 媒体预览区 (撑满剩余高度)
        this.mediaPreview()

        // 操作区
        Column({ space: 10 }) {
          // 选媒体行: 未选时展示; 选中后该行不渲染。原 visibility(Hidden) 仍占位挤压操作区
          // (契约 §3#9/§2.2: if/else 优于 Hidden; 420 半屏 Sheet 下省出 ~36vp 防发布钮被裁)
          // 重选语义: 关闭面板重新打开 (首版无预览区点击重选)
          if (this.previewPath.length === 0) {
            Row({ space: 12 }) {
              Button(rs('story_pick_photo', '选照片'))
                .fontSize(14)
                .fontColor('#FFFFFF')
                .backgroundColor('#33FFFFFF')
                .onClick(() => {
                  this.pickPhoto();
                })
              Button(rs('story_pick_video', '选视频'))
                .fontSize(14)
                .fontColor('#FFFFFF')
                .backgroundColor('#33FFFFFF')
                .onClick(() => {
                  this.pickVideo();
                })
            }
            .width('100%')
            .justifyContent(FlexAlign.Center)
          }

          // 文案输入 (caption)
          TextArea({ placeholder: rs('story_caption_hint', '写点什么…'), text: this.caption })
            .placeholderColor('#66FFFFFF')
            .placeholderFont({ size: 14 })
            .fontSize(14)
            .fontColor('#FFFFFFFF')
            .backgroundColor('#33FFFFFF')
            .borderRadius(12)
            .height(72)
            .onChange((v: string): void => {
              this.caption = v;
            })

          // 可见性档位 (所有人 / 仅密友 / 自定义名单; R31 34-11 自定义名单=联系人多选)
          Row({ space: 10 }) {
            Text(rs('story_visibility', '可见性:')).fontSize(14).fontColor('#B3FFFFFF')
            this.privacyButton(StoryPostPrivacy.Everyone, rs('story_everyone', '所有人'))
            this.privacyButton(StoryPostPrivacy.CloseFriends, rs('story_close_friends', '仅密友'))
            this.privacyButton(StoryPostPrivacy.SelectedUsers, rs('story_selected_users', '自定义名单'))
          }
          .width('100%')

          // R54 F09: 过期档位 (6h/12h/24h/48h; postStory active_period 白名单
          // STORY_ACTIVE_PERIODS, td_api.tl:13515 — 48h 仅 Telegram Premium, 非
          // Premium 按钮置灰 + 点击提示; 24h 为默认档)
          Row({ space: 10 }) {
            Text(rs('story_expire', '过期时间:')).fontSize(14).fontColor('#B3FFFFFF')
            this.expiryButton(6 * 3600, rs('story_expire_6h', '6 小时'))
            this.expiryButton(12 * 3600, rs('story_expire_12h', '12 小时'))
            this.expiryButton(24 * 3600, rs('story_expire_24h', '24 小时'))
            this.expiryButton(48 * 3600, rs('story_expire_48h', '48 小时'))
          }
          .width('100%')

          // 自定义名单档: 已选用户 chips + 选择入口
          if (this.privacy === StoryPostPrivacy.SelectedUsers) {
            Row({ space: 10 }) {
              Text(rs('story_users_selected', '已选 %1$d 人', this.selectedUserIds.length))
                .fontSize(13)
                .fontColor('#B3FFFFFF')
              Blank()
              Button(rs('story_choose_users', '选择联系人'))
                .fontSize(13)
                .fontColor('#FFFFFF')
                .backgroundColor('#33FFFFFF')
                .borderRadius(14)
                .height(28)
                .padding({ left: 12, right: 12 })
                .onClick(() => {
                  this.openPicker();
                })
            }
            .width('100%')
            if (this.pickedUsers.length > 0) {
              Flex({ wrap: FlexWrap.Wrap, justifyContent: FlexAlign.Start }) {
                ForEach(this.pickedUsers, (u: PickerUser) => {
                  Row({ space: 4 }) {
                    Text(u.title).fontSize(12).fontColor('#FFFFFF').maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
                    Text('✕')
                      .fontSize(12)
                      .fontColor('#B3FFFFFF')
                      .onClick(() => {
                        this.removePicked(u.userId);
                      })
                  }
                  .padding({ left: 10, right: 8, top: 4, bottom: 4 })
                  .backgroundColor('#33FFFFFF')
                  .borderRadius(14)
                  .margin({ right: 6, top: 6 })
                  .constraintSize({ maxWidth: '60%' })
                }, (u: PickerUser): string => String(u.userId))
              }
              .width('100%')
            }
          }

          // R49 F46 (R48 A34 F1 修复): 发布失败态横幅 (输入内容保留; toast 已提示,
          // 横幅常驻 + 重试按钮复用发布链; 关闭横幅 = 关闭面板放弃本次发布)
          if (this.postFailed) {
            Row({ space: 8 }) {
              Text('⚠')
                .fontSize(14)
                .fontColor('#FFD0B0')
              Text(this.postErrorText)
                .fontSize(13)
                .fontColor('#FFD0B0')
                .layoutWeight(1)
                .maxLines(2)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
              Button(rs('story_retry', '重试'))
                .fontSize(13)
                .fontColor('#000000')
                .backgroundColor('#FFFFFF')
                .borderRadius(14)
                .height(28)
                .padding({ left: 12, right: 12 })
                .onClick(() => {
                  this.publish();
                })
            }
            .width('100%')
            .padding({ left: 10, right: 10, top: 8, bottom: 8 })
            .backgroundColor('#33E53935')
            .borderRadius(10)
          }

          // 发布按钮
          Button(this.busy ? rs('story_posting', '发布中…') : rs('story_post', '发布'))
            .width('100%')
            .height(44)
            .fontSize(16)
            .fontColor('#FFFFFF')
            .backgroundColor(this.busy ? '#6646A8E8' : '#46A8E8')
            .borderRadius(22)
            .enabled(!this.busy && this.previewPath.length > 0)
            .onClick(() => {
              this.publish();
            })
        }
        .width('100%')
        .padding({ left: 20, right: 20, top: 12, bottom: 24 })
        .backgroundColor('#1A1A1A')
      }
      .width('100%')
      .height('100%')

      // R31 34-11: 自定义名单选择器覆盖层 (Stack 顶层, 全屏; 联系人多选; R34 FIX-K6 完善)
      if (this.showPicker) {
        Column() {
          // 顶栏: 标题 + 关闭
          Row() {
            Text(rs('story_selected_users', '自定义名单')).fontSize(17).fontColor('#FFFFFFFF').fontWeight(FontWeight.Medium)
            Blank()
            Text('✕').fontSize(20).fontColor('#FFFFFFFF')
              .padding(8)
              .onClick(() => {
                this.showPicker = false;
              })
          }
          .width('100%')
          .padding({ left: 20, right: 20, top: 12, bottom: 12 })

          // R34 FIX-K6: 搜索框 (按名字过滤, placeholder 复用 search_hint)
          TextInput({ placeholder: rs('search_hint', '搜索'), text: this.pickerQuery })
            .height(36)
            .fontSize(13)
            .borderRadius(8)
            .backgroundColor('#26FFFFFF')
            .margin({ left: 16, right: 16, bottom: 6 })
            .onChange((v: string) => {
              this.pickerQuery = v;
              this.doPickerFilter();
            })

          // R34 FIX-K6: 已选 chips 行 (点 ✕ 快速移除; 横向滚动, 顺序 = 联系人列表顺序)
          if (this.pickerSelected.size > 0) {
            this.pickerSelectedChips()
          }

          if (this.pickerLoading) {
            Text(rs('loading', '加载中…'))
              .fontSize(13)
              .fontColor('#B3FFFFFF')
              .layoutWeight(1)
              .textAlign(TextAlign.Center)
          } else if (this.pickerFailed) {
            Column({ space: 8 }) {
              Text(rs('story_contacts_failed', '联系人加载失败')).fontSize(13).fontColor('#B3FFFFFF')
              Button(rs('story_choose_retry', '重试'))
                .fontSize(13)
                .fontColor('#FFFFFF')
                .backgroundColor('#33FFFFFF')
                .onClick(() => {
                  this.pickerLoaded = false;
                  this.loadPickerContacts();
                })
            }
            .width('100%')
            .layoutWeight(1)
            .justifyContent(FlexAlign.Center)
          } else if (this.pickerList.length === 0) {
            // R34 FIX-K6: 无联系人空态 (区别于搜索无匹配)
            Text(rs('story_contacts_empty', '暂无联系人'))
              .fontSize(13)
              .fontColor('#B3FFFFFF')
              .layoutWeight(1)
              .textAlign(TextAlign.Center)
          } else if (this.pickerDs.getCount() === 0) {
            // R34 FIX-K6: 搜索无匹配空态
            Text(rs('story_contacts_no_match', '无匹配联系人'))
              .fontSize(13)
              .fontColor('#B3FFFFFF')
              .layoutWeight(1)
              .textAlign(TextAlign.Center)
          } else {
            // 联系人列表 (LazyForEach 虚拟化, 千联系人只渲染可视区; 选中行读 @Local Set 同步勾选)
            List({ space: 2 }) {
              LazyForEach(this.pickerDs, (u: PickerUser) => {
                ListItem() {
                  Row() {
                    Text(this.pickerIsSel(u.userId) ? '☑' : '☐').fontSize(16).fontColor('#FFFFFF').width(28)
                    Text(u.title)
                      .fontSize(14)
                      .fontColor('#FFFFFF')
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                    Blank()
                  }
                  .width('100%')
                  .height(40)
                  .padding({ left: 16, right: 16 })
                  .borderRadius(8)
                  .backgroundColor(this.pickerIsSel(u.userId) ? '#3346A8E8' : '#00FFFFFF')
                  .onClick(() => {
                    this.togglePicker(u.userId);
                  })
                }
              }, (u: PickerUser): string => String(u.userId))
            }
            .layoutWeight(1)
            .scrollBar(BarState.Auto)
          }

          // 底部操作: 已选计数 + 取消/确定
          Row({ space: 10 }) {
            Text(rs('story_users_selected', '已选 %1$d 人', this.pickerSelected.size))
              .fontSize(13)
              .fontColor('#B3FFFFFF')
              .layoutWeight(1)
            Button(rs('cancel', '取消'))
              .fontSize(14)
              .fontColor('#FFFFFF')
              .backgroundColor('#33FFFFFF')
              .borderRadius(16)
              .height(32)
              .onClick(() => {
                this.showPicker = false;
              })
            Button(rs('confirm', '确定'))
              .fontSize(14)
              .fontColor('#000000')
              .backgroundColor('#FFFFFF')
              .borderRadius(16)
              .height(32)
              .onClick(() => {
                this.confirmPicker();
              })
          }
          .width('100%')
          .padding({ left: 20, right: 20, top: 10, bottom: 16 })
        }
        .width('100%')
        .height('100%')
        .backgroundColor('#0D0D0D')
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor('#000000')
  }

  /** 可见性档位按钮 (选中白底黑字, 未选中半透明) */
  @Builder
  privacyButton(privacy: StoryPostPrivacy, label: string) {
    Button(label)
      .fontSize(13)
      .fontColor(this.privacy === privacy ? '#000000' : '#FFFFFF')
      .backgroundColor(this.privacy === privacy ? '#FFFFFF' : '#33FFFFFF')
      .onClick(() => {
        this.privacy = privacy;
      })
  }

  /** R54 F09: 过期档位按钮 (选中白底黑字, 未选中半透明; 与 privacyButton 同款样式)。
   *  48h 档 (activePeriod=172800) 仅 Telegram Premium — isPremiumUser() 缓存判定
   *  (未收到 updateUser 前恒 false, 与 33b/33c 同约定), 非 Premium 置灰 (opacity 0.4)
   *  但仍可点 — onClick 先拦截 toast 提示 (置灰 + 禁用会吞点击, 提示不可达) */
  @Builder
  expiryButton(seconds: number, label: string) {
    Button(label)
      .fontSize(13)
      .fontColor(this.activePeriod === seconds ? '#000000' : '#FFFFFF')
      .backgroundColor(this.activePeriod === seconds ? '#FFFFFF' : '#33FFFFFF')
      .opacity(seconds === 48 * 3600 && !TDLibService.getInstance().isPremiumUser() ? 0.4 : 1)
      .onClick(() => {
        if (seconds === 48 * 3600 && !TDLibService.getInstance().isPremiumUser()) {
          // 48h 为 Premium 专属档位 (tl:13515 "2 * 86400 for Telegram Premium users")
          this.getUIContext().getPromptAction().showToast({ message: rs('story_expire_48h_premium', '48 小时仅 Telegram Premium 可用') });
          return;
        }
        this.activePeriod = seconds;
      })
  }

  /** R34 FIX-K6: 选择器已选 chips (横向滚动; 顺序 = 联系人列表顺序, 点 ✕ 移除并同步列表勾选态) */
  @Builder
  pickerSelectedChips() {
    Scroll() {
      Row({ space: 6 }) {
        ForEach(this.pickerList.filter((p: PickerUser): boolean => this.pickerSelected.has(p.userId)),
          (p: PickerUser) => {
            Row({ space: 4 }) {
              Text(p.title)
                .fontSize(12)
                .fontColor('#FFFFFF')
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
              Text('✕')
                .fontSize(12)
                .fontColor('#B3FFFFFF')
                .onClick(() => {
                  this.removePickerSel(p.userId);
                })
            }
            .padding({ left: 10, right: 8, top: 4, bottom: 4 })
            .backgroundColor('#3346A8E8')
            .borderRadius(14)
          }, (p: PickerUser): string => String(p.userId))
      }
    }
    .scrollable(ScrollDirection.Horizontal)
    .scrollBar(BarState.Off)
    .width('100%')
    .margin({ left: 16, right: 16, bottom: 6 })
  }
}

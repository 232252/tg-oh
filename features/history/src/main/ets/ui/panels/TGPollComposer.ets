/**
 * 投票创建面板 + 全流程逻辑 (从 Composer 抽出)
 *
 * 职责: 承载投票创建的全部状态 (问题/选项/匿名/多选/测验/解释/正确答案) 与提交逻辑
 * (sendPollNow: 普通投票与测验模式均直发 ChatFacade, 成功才收起面板并重置状态,
 * 失败统一 toast 且保留草稿可重试), 渲染委托 TGPollPanel (纯展示)。
 * 承载: bindSheet 窗口级 Sheet (契约 §2.1.A: 编辑面板 → bindSheet; 全库已验证惯例 —
 * TGSendMenu:185-192 / DialogsScreen:1488-1490 同款, 全屏窗口实测可用)。系统 Sheet 自带
 * 遮罩/关闭钮/拖拽条, 点遮罩/下滑/关闭钮/返回键均可关 (onDisappear → onClose 兜底),
 * 本组件仅作 0 高挂载锚; 程序化关闭统一走 closePanel → onClose (父级置 showPollPanel = false)。
 *
 * props:
 * - onClose: 关闭面板 (Composer 置 showPollPanel = false)
 *
 * 16c (16-2 决策落地): 投票选项增删已确认 TDLib 直连 API 齐备 —
 *   - addPollOption (td_api.h:41792-41810: chat_id/message_id/option:inputPollOption → ok;
 *     服务端开放入口即创建侧 allow_adding_options 本文件 buildPollContent 注入的
 *     inputPollTypeRegular.allow_adding_options; 16b 已在 PollVotersPanel 落地"+ 添加选项")
 *   - deletePollOption (td_api.h:45273-45289: option_id 为 pollOption.id 字符串, td_api.h:24826)
 *   - editMessageMedia 全量重发路径源码级不可达 (MessagesManager.cpp:23607-23614 白名单拒绝
 *     inputMessagePoll → 400 "Unsupported input message content type", 详见 History.editMessage
 *     16c 注释) → 原 16-2 风险 (重发重置票数需实测) 由 R13 发现 + 本次源码核对降级为闭环。
 */
import { TGPollPanel } from './TGPollPanel';
import { AppConfig, Dialogs, rs, ImageUtil } from '@tgoh/core';
import { ChatFacade } from '@tgoh/core';
import { History } from '@tgoh/core';
import { tdMessageToTGMessage } from '@tgoh/core';
import { photoAccessHelper } from '@kit.MediaLibraryKit';
import { deviceInfo } from '@kit.BasicServicesKit'; // 平板/2in1 判定 (Sheet 形态, 同 TGComposePanel/TGMediaPanels)
import { copyPickerUriToCache, toFileUri } from '@tgoh/utils';
import { ForwardScheduleOptions } from '@tgoh/uicomponents';

@ComponentV2
export struct TGPollComposer {

  @Param onClose: () => void = () => {};

  // 投票创建面板状态 (原 Composer.poll* 字段)
  @Local pollQuestion: string = '';
  @Local pollOptions: string[] = ['', ''];
  @Local pollAnonymous: boolean = true;
  @Local pollMultiple: boolean = false;
  // 测验模式 (quiz) 状态
  @Local pollQuiz: boolean = false;
  @Local pollExplanation: string = '';
  /** 正确选项索引集合 (16-16: 支持多正确项; 升序维护 — TDLib correct_option_ids 要求严格递增;
   *  空数组 = 未选; quiz 投票者仍单选, 仅正确项可多选, 与 PC 语义一致) */
  @Local pollCorrectIdxs: number[] = [];
  /** 发送中 (异步落定前防连点; 失败解锁, 成功随面板销毁) */
  @Local pollSending: boolean = false;
  /** Sheet 显隐 (挂载即弹出; $$ 双向绑定 — 遮罩/下滑/关闭钮系统关闭自动复位 false;
   *  关闭后经 onDisappear → onClose 通知父级卸载, @Local 随组件销毁, 二次打开全新状态) */
  @Local coverVisible: boolean = false;

  // ============ FIX-16 (16-1/16-5/16-11 部分 + 16b/16-2 创建侧): 投票 v2 高级设置 ============
  // 字段名与载荷核对: td/td/generate/auto/td/telegram/td_api.h:13757-13777 (inputMessagePoll)
  /** 投票描述 (inputMessagePoll.description, td_api.h:13765, formattedText; 可空) */
  @Local pollDescription: string = '';
  /** 限时开关 (true → open_period 或 close_date 生效, 二者互斥) */
  @Local pollTimed: boolean = false;
  /** 限时方式: 'period' 预设时长 / 'date' 自定义截止时间 */
  @Local pollTimedMode: string = 'period';
  /** 预设时长 (秒): 1h/3h/8h/24h/72h (PC create_poll_box 同款预设) */
  @Local pollPeriodSec: number = 24 * 3600;
  /** 自定义截止时间 (Unix 秒; pollTimedMode='date' 时生效, 须 ≥ now+60s) */
  @Local pollCloseDate: number = 0;
  /** 关闭前隐藏结果 (td_api.h:13773 hide_results_until_closes; 仅限时开启时可用) */
  @Local pollHideResults: boolean = false;
  /** 仅订阅者可投票 (td_api.h:13770 members_only; 仅频道语义) */
  @Local pollMembersOnly: boolean = false;
  /** 允许改票 (td_api.h:13769 allows_revoting; quiz 强制关闭) */
  @Local pollRevoting: boolean = false;
  /** 选项随机排序 (td_api.h:13772 shuffle_options) */
  @Local pollShuffle: boolean = false;
  /** 附媒体本地路径 (''=未附; inputMessagePoll.media = inputPollMediaPhoto, td_api.h:13766/15008) */
  @Local pollMediaPath: string = '';
  /** 附媒体图片宽高 (inputPhoto.width/height 必填, td_api.h:15014) */
  @Local pollMediaSize: number[] = [0, 0];
  /** 允许添加选项 (16b/16-2 创建侧: inputPollTypeRegular.allow_adding_options, td_api.h:15106-15116;
   *  开放后服务端经 messagePoll.can_add_option (td_api.h:19049) 回灌, 气泡"+ 添加选项"入口显隐;
   *  quiz 类型无此字段 → 强制关闭) */
  @Local pollAllowAddOption: boolean = false;

  // ============ R49 F20 (16-1 国家限制创建侧): 按国家限制 ============
  /** 按国家限制开关 (inputMessagePoll.country_codes, td_api.tl:6092; 仅频道会话生效;
   *  空数组=所有人可投票; quiz 模式强制关闭 — PC 语义 quiz 无国家限制选项) */
  @Local pollLimitByCountry: boolean = false;
  /** 已选国家 ISO 码 (ISO 3166-1 alpha-2 大写; 上限 10 = PC/安卓惯例 poll_country_count_max,
   *  td_api.tl:6093) */
  @Local pollCountryCodes: string[] = [];
  /** 自定义 ISO 码输入框 (预置列表外的国家) */
  @Local pollCountryInput: string = '';

  // ============ FIX-23 (16-17): 投票定时发送 (复用 ForwardPanel 定时范式) ============
  /** 定时发送时间 (unix 秒, 0=即时发送; 载荷 messageSendOptions.scheduling_state) */
  @Local pollScheduledAt: number = 0;
  /** 定时时间展示标签 (今天 14:00 等) */
  @Local pollScheduleLabel: string = '';
  /** 定时快捷选项展开 */
  @Local pollScheduleExpanded: boolean = false;

  aboutToAppear(): void {
    this.coverVisible = true;
  }

  /** 收起面板 (发送成功等程序化关闭统一入口; 置 false 收起 Sheet;
   *  用户系统关闭路径 — 点遮罩/下滑/关闭钮 — 由 Sheet onDisappear → onClose 兜底) */
  private closePanel(): void {
    this.coverVisible = false;
    this.onClose();
  }

  /** 投票面板: 添加选项 (最多 10 个) */
  private addPollOption(): void {
    if (this.pollOptions.length >= 10) return;
    const arr: string[] = this.pollOptions.slice();
    arr.push('');
    this.pollOptions = arr;
  }

  /** 投票面板: 删除选项 (最少 2 个) */
  private removePollOption(idx: number): void {
    if (this.pollOptions.length <= 2) return;
    const arr: string[] = this.pollOptions.slice();
    arr.splice(idx, 1);
    this.pollOptions = arr;
    // 删除选项后修正正确答案索引集合 (16-16: 删除选中项 → 移除; 删除前项 → 前移; 保持升序)
    const ca: number[] = [];
    for (const ci of this.pollCorrectIdxs) {
      if (ci !== idx) {
        ca.push(ci > idx ? ci - 1 : ci);
      }
    }
    this.pollCorrectIdxs = ca;
  }

  /** 发送成功收尾: 重置全部输入后收起面板 (失败不重置, 草稿保留可重试) */
  private onSendSuccess(): void {
    this.pollSending = false;
    this.pollQuestion = '';
    this.pollOptions = ['', ''];
    this.pollAnonymous = true;
    this.pollMultiple = false;
    this.pollQuiz = false;
    this.pollExplanation = '';
    this.pollCorrectIdxs = [];
    // FIX-16: v2 设置随发送成功一并复位
    this.pollDescription = '';
    this.pollTimed = false;
    this.pollTimedMode = 'period';
    this.pollPeriodSec = 24 * 3600;
    this.pollCloseDate = 0;
    this.pollHideResults = false;
    this.pollMembersOnly = false;
    this.pollRevoting = false;
    this.pollShuffle = false;
    this.pollMediaPath = '';
    this.pollMediaSize = [0, 0];
    // 16b (16-2 创建侧): 开放添加选项开关随发送成功一并复位
    this.pollAllowAddOption = false;
    // FIX-23 (16-17): 定时发送状态随发送成功一并复位
    this.pollScheduledAt = 0;
    this.pollScheduleLabel = '';
    this.pollScheduleExpanded = false;
    // R49 F20 (16-1 国家限制创建侧): 按国家限制开关/已选国家/自定义输入随发送成功一并复位
    this.pollLimitByCountry = false;
    this.pollCountryCodes = [];
    this.pollCountryInput = '';
    this.closePanel();
  }

  // ============ FIX-16: v2 设置交互 ============

  /** 限时预设时长 (秒) 与文案: 1h/3h/8h/24h/72h (PC create_poll_box 2771-3043 同款预设) */
  private pollPeriodPresets(): number[] {
    return [3600, 3 * 3600, 8 * 3600, 24 * 3600, 72 * 3600];
  }

  private pollPeriodLabel(sec: number): string {
    return sec % 3600 === 0 ? (sec / 3600) + rs('unit_hour', '小时') : sec + rs('unit_sec', '秒');
  }

  /** 限时开关切换: 关闭时联动复位"隐藏结果" (该选项仅限时开启时可用) */
  private setPollTimed(on: boolean): void {
    this.pollTimed = on;
    if (!on) {
      this.pollHideResults = false;
    }
  }

  /** 自定义截止时间: 日期选择 → 时间选择 → Unix 秒 (SchedulePanel.showCustomPicker 同款链路,
   *  survey §5.1: 须经 UIContext 实例方法, 本组件在 UI 上下文内可直接调用) */
  private pickPollCloseDate(): void {
    const now = new Date();
    const start = new Date(Date.now() - 86400 * 1000);
    const end = new Date(Date.now() + 365 * 86400 * 1000);
    this.getUIContext().showDatePickerDialog({
      start: start,
      end: end,
      selected: now,
      onDateAccept: (date: Date) => {
        this.getUIContext().showTimePickerDialog({
          selected: date,
          useMilitaryTime: true,
          onAccept: (t: TimePickerResult) => {
            const target = new Date(date);
            target.setHours(t.hour, t.minute, 0, 0);
            const ts = Math.floor(target.getTime() / 1000);
            // TDLib 约束: close_date 须至少晚于当前 60 秒 (与 open_period 同下限)
            if (ts <= Math.floor(Date.now() / 1000) + 60) {
              this.getUIContext().getPromptAction().showToast({ message: rs('pollcomp_time_min_1m', '请选择至少 1 分钟后的时间') });
              return;
            }
            this.pollCloseDate = ts;
            this.pollTimedMode = 'date';
            this.pollTimed = true;
          }
        });
      }
    });
  }

  /** 附媒体: PhotoViewPicker 选图 → 拷入 cacheDir 得物理路径 (picker URI fopen 不识别) →
   *  探测宽高组装 inputPhoto。载荷: inputMessagePoll.media = inputPollMediaPhoto{photo} (td_api.h:15008-15014)
   *  PhotoViewPicker 为系统选择器免媒体库权限; 返回 photoUris 为临时授权 URI
   *  (官方 select-user-file.md: 退后台即失效) → 必须立即 copyPickerUriToCache 落沙箱, 详注
   *  PCUri.ets:36-41; picker.PhotoViewPicker API12 废弃 → photoAccessHelper 版
   *  (docs/pitfalls/kit-camerakit.md 陷阱: 旧版会把视频误判为照片) */
  private async attachPollMedia(): Promise<void> {
    try {
      // 与 ComposerAttach 同款调用 (PhotoSelectOptions 类实例, 不能用对象字面量)
      const options: photoAccessHelper.PhotoSelectOptions = new photoAccessHelper.PhotoSelectOptions();
      options.maxSelectNumber = 1;
      options.MIMEType = photoAccessHelper.PhotoViewMIMETypes.IMAGE_TYPE;
      const picker: photoAccessHelper.PhotoViewPicker = new photoAccessHelper.PhotoViewPicker();
      const res: photoAccessHelper.PhotoSelectResult = await picker.select(options);
      if (res.photoUris.length === 0) return;
      // picker URI (file://media/...) TDLib inputFileLocal fopen 只认物理路径 → 先拷入 cacheDir
      const path = await copyPickerUriToCache(res.photoUris[0], 'poll_media_', 'photo');
      if (path.length === 0) {
        this.getUIContext().getPromptAction().showToast({ message: rs('pollcomp_image_read_failed', '图片读取失败') });
        return;
      }
      const dims = await this.probePollImageSize(path);
      this.pollMediaPath = path;
      this.pollMediaSize = dims;
    } catch (e) {
      // 用户取消 (code=13900010) 静默, 与 ComposerAttach 行为一致
      const bizErr = e as BusinessError;
      if (bizErr.code !== 13900010) {
        this.getUIContext().getPromptAction().showToast({ message: rs('pollcomp_image_pick_failed', '选择图片失败') });
      }
    }
  }

  /** 探测本地图片宽高 (inputPhoto.width/height 必填; 失败返回 [0,0] — 与 History.probeImageSize 同实现,
   *  该方法为 History 私有, 组件内无法复用故本地复刻) */
  private async probePollImageSize(filePath: string): Promise<number[]> {
    // 经平台层 ImageUtil 轻量取尺寸 (不上 PixelMap; ImageSource 由 ImageUtil 内部 release)
    const size = await ImageUtil.get().getImageSize(filePath);
    if (size === undefined) {
      return [0, 0];
    }
    return [size.width, size.height];
  }

  /** 组装 inputMessagePoll 公共载荷 (普通/测验两分支共用; FIX-16 v2 字段全量核对 td_api.h:13757-13777):
   *  - description (13765) / media (13766, inputPollMediaPhoto) / allows_revoting (13769)
   *  - members_only (13770) / country_codes (13771, 空数组=不按国家限制) / shuffle_options (13772)
   *  - hide_results_until_closes (13773, 仅限时) / open_period (13775) / close_date (13776, 二者互斥)
   *  R49 F20 (16-1): country_codes 由开关+已选集映射 (仅频道会话, quiz 已强制关闭) */
  private buildPollContent(questionFt: Record<string, Object>,
    optObjs: Record<string, Object>[],
    type: Record<string, Object> | undefined,
    multiple: boolean): Record<string, Object> {
    const content: Record<string, Object> = {
      '@type': 'inputMessagePoll',
      'question': questionFt,
      'options': optObjs,
      'is_anonymous': this.pollAnonymous,
      'allows_multiple_answers': multiple,
      'allows_revoting': this.pollRevoting,
      'members_only': this.pollMembersOnly,
      'country_codes': this.pollLimitByCountry ? this.pollCountryCodes : [] as string[],
      'shuffle_options': this.pollShuffle,
      'hide_results_until_closes': this.pollHideResults,
      'open_period': 0,
      'close_date': 0,
      'is_closed': false,
    };
    if (type !== undefined) {
      content['type'] = type;
    } else if (this.pollAllowAddOption) {
      // 16b (16-2 创建侧): 开放添加选项 — 显式构造 inputPollTypeRegular.allow_adding_options
      // (td_api.h:15106-15116; 仅普通投票; quiz 类型无此字段, 开关已强制关闭 → 不注入);
      // 关闭时缺省 type → TDLib 默认 regular + allow_adding_options=false, 与现行为一致
      content['type'] = { '@type': 'inputPollTypeRegular', 'allow_adding_options': true } as Record<string, Object>;
    }
    const desc = this.pollDescription.trim();
    if (desc.length > 0) {
      content['description'] = { '@type': 'formattedText', 'text': desc, 'entities': [] } as Record<string, Object>;
    }
    if (this.pollMediaPath.length > 0) {
      const inputPhoto: Record<string, Object> = {
        '@type': 'inputPhoto',
        'photo': { '@type': 'inputFileLocal', 'path': this.pollMediaPath } as Record<string, Object>,
        'width': this.pollMediaSize[0],
        'height': this.pollMediaSize[1],
      };
      content['media'] = { '@type': 'inputPollMediaPhoto', 'photo': inputPhoto } as Record<string, Object>;
    }
    if (this.pollTimed) {
      if (this.pollTimedMode === 'date') {
        content['close_date'] = this.pollCloseDate;
      } else {
        content['open_period'] = this.pollPeriodSec;
      }
    }
    return content;
  }

  /** 附媒体缩略图预览可见 (已选图且有可渲染路径) */
  private pollMediaPreview(): string {
    return this.pollMediaPath.length > 0 ? toFileUri(this.pollMediaPath) : '';
  }

  /** 发送失败: 提示并保持面板与草稿 (仅解锁发送按钮) */
  private onSendFail(): void {
    this.pollSending = false;
    this.getUIContext().getPromptAction().showToast({ message: rs('send_failed', '发送失败') });
  }

  /** 发送投票 (两条路径均经 ChatFacade.sendMessageContent — R53 Y02b 收敛:
   *  sendMessage 骨架 options/topic_id 收口 network 层, content (inputMessagePoll) 本面板构造;
   *  原直发 ChatFacade.send('sendMessage') 自拼 params 已移除) */
  private sendPollNow(): void {
    if (this.pollSending) return;
    const q = this.pollQuestion.trim();
    const opts = this.pollOptions.map((o: string) => o.trim()).filter((o: string) => o.length > 0);
    if (q.length === 0) {
      this.getUIContext().getPromptAction().showToast({ message: rs('pollcomp_question_required', '请输入投票问题') });
      return;
    }
    if (opts.length < 2) {
      this.getUIContext().getPromptAction().showToast({ message: rs('pollcomp_min_options', '至少需要 2 个选项') });
      return;
    }
    // FIX-16 v2 校验: 限时 (open_period/close_date 下限 60s, td_api.h:13775-13776);
    // 隐藏结果仅限时开启时可用 (TDLib 对无 close_date 的隐藏结果直接 400)
    if (this.pollTimed) {
      if (this.pollTimedMode === 'date') {
        if (this.pollCloseDate <= Math.floor(Date.now() / 1000) + 60) {
          this.getUIContext().getPromptAction().showToast({ message: rs('pollcomp_deadline_min', '请选择至少 1 分钟后的截止时间') });
          return;
        }
      } else if (this.pollPeriodSec < 60) {
        this.getUIContext().getPromptAction().showToast({ message: rs('pollcomp_limit_min_1m', '限时至少 1 分钟') });
        return;
      }
    } else if (this.pollHideResults) {
      // UI 已置灰该开关, 此处为发送兜底
      this.getUIContext().getPromptAction().showToast({ message: rs('pollcomp_hide_quiz_only', '隐藏结果仅限定时投票') });
      return;
    }
    const dlg = Dialogs.getInstance().getSelected();
    if (!dlg) {
      this.getUIContext().getPromptAction().showToast({ message: rs('location_pick_chat_first', '请先选择会话') });
      return;
    }
    // R49 F20 (16-1) 发送兜底: 国家限制仅频道会话生效 (td_api.tl:6092) — UI 已按会话类型隐藏开关,
    // 此处防面板打开期间会话切换的竞态 (与隐藏结果/限时同款兜底模式); quiz 分支已由 onQuizChange 强制复位
    if (this.pollLimitByCountry && this.pollCountryCodes.length > 0 && !dlg.isChannel) {
      // 复用 pollcomp_members_channel_only (与仅订阅者同款"仅频道会话生效"文案)
      this.getUIContext().getPromptAction().showToast({ message: rs('pollcomp_members_channel_only', '仅频道会话生效') });
      return;
    }
    // 正确答案索引重映射: pollCorrectIdxs 是原始选项数组索引, opts 为 trim+过滤后的数组,
    // 发送前按最终索引逐项重算 (删除/留空选项会使索引偏移; 被过滤的正确答案项丢弃;
    // 原数组升序 → 映射保持相对顺序仍升序, 对齐 TDLib 严格递增校验)
    const correctIdxs: number[] = [];
    if (this.pollQuiz) {
      for (const ci of this.pollCorrectIdxs) {
        if (ci >= 0 && ci < this.pollOptions.length && this.pollOptions[ci].trim().length > 0) {
          let mapped = 0;
          for (let i = 0; i < ci; i++) {
            if (this.pollOptions[i].trim().length > 0) mapped++;
          }
          correctIdxs.push(mapped);
        }
      }
    }
    if (this.pollQuiz && correctIdxs.length === 0) {
      this.getUIContext().getPromptAction().showToast({ message: rs('pollcomp_pick_correct', '请选择正确答案') });
      return;
    }
    this.pollSending = true;
    if (this.pollQuiz) {
      // 测验模式 → 直接构造 inputMessagePoll (原 ChatFacade.sendPoll 封装已删, 且仅支持普通投票,
      // 故经 ChatFacade.send 内联构造 inputPollTypeQuiz)。
      // 字段名核对 (td/td/generate/scheme/td_api.tl:488): inputPollTypeQuiz 为
      // correct_option_ids:vector<int32> (复数数组), 非 correct_option_id 单值 —
      // 此前字段名写错, TDLib JSON 解析忽略未知字段 → 测验创建成功但无正确答案 (正确率判定失效)。
      // 16-16: 数组可含多项 (PC 支持多正确项), TDLib 校验须非空且严格递增 (PollManager.cpp:400-416);
      // 本文件重映射保持升序, 多选正确项与投票者单选 (allows_multiple_answers=false) 互不冲突。
      const optObjs: Record<string, Object>[] = [];
      for (const o of opts) {
        const fo: Record<string, Object> = { '@type': 'formattedText', 'text': o, 'entities': [] };
        optObjs.push({ '@type': 'inputPollOption', 'text': fo } as Record<string, Object>);
      }
      const questionFt: Record<string, Object> = { '@type': 'formattedText', 'text': q, 'entities': [] };
      const quizType: Record<string, Object> = {
        '@type': 'inputPollTypeQuiz',
        'correct_option_ids': correctIdxs,
      };
      const exp: string = this.pollExplanation.trim();
      if (exp.length > 0) {
        quizType['explanation'] = { '@type': 'formattedText', 'text': exp, 'entities': [] } as Record<string, Object>;
      }
      // FIX-16: v2 公共字段 (描述/附媒体/改票/订阅者/乱序/隐藏结果/限时) 走 buildPollContent 统一组装
      const content: Record<string, Object> = this.buildPollContent(questionFt, optObjs, quizType, false);
      // R53 Y02b: sendMessage 骨架 (options/topic_id 组装) 已收口 ChatFacade.sendMessageContent —
      // 原直发 send('sendMessage') 自拼 params 收敛; 定时传 pollScheduledAt (内部构造
      // messageSendOptions.scheduling_state), 话题透传 getCurrentTopicId (与 sendTdMessage 同款)
      const quizTopicId = History.getInstance().getCurrentTopicId();
      ChatFacade.get().sendMessageContent(dlg.id, content, this.pollScheduledAt, false, quizTopicId)
        .then((sent: Record<string, Object>) => {
          // FIX-23 (16-17): 定时投票不入普通历史 — updateNewMessage 已按 scheduling_state 过滤
          // (History.ets:3027-3035), 此处同步跳过 appendIncoming 防"定时消息泄漏" (定时段 id 2^62+
          // 会被二分插入主聊天底部); 定时列表由 ScheduledMessagesPanel 经 getChatScheduledMessages 按需拉取
          if (this.pollScheduledAt <= 0 && History.getInstance().getDialogId() === dlg.id) {
            // 竞态保护: await 期间切了会话则不回填 (updateNewMessage 会补入正确会话), 仍按成功收尾
            // 回填会话消息列表 (appendIncoming 直回填)
            History.getInstance().appendIncoming(tdMessageToTGMessage(sent, dlg.id));
          }
          // FIX-23 (16-17): 定时成功提示 (与 Composer 定时文本同款文案 composer_scheduled/send)
          if (this.pollScheduledAt > 0) {
            this.getUIContext().getPromptAction().showToast({ message: rs('composer_scheduled', '已定时') + ' ' + this.pollScheduleLabel + ' ' + rs('send', '发送') });
          }
          this.onSendSuccess();
        }).catch(() => {
          this.onSendFail();
        });
    } else {
      // 普通投票: R53 Y02b 收敛至 ChatFacade.sendMessageContent (原直发 send('sendMessage')
      // 自拼 params; 原 ChatFacade.sendPoll 封装已删; content 为 inputMessagePoll)
      const optObjs: Record<string, Object>[] = [];
      for (const o of opts) {
        const fo: Record<string, Object> = { '@type': 'formattedText', 'text': o, 'entities': [] };
        optObjs.push({ '@type': 'inputPollOption', 'text': fo } as Record<string, Object>);
      }
      const questionFt: Record<string, Object> = { '@type': 'formattedText', 'text': q, 'entities': [] };
      // FIX-16: v2 公共字段统一组装 (普通投票 type 缺省 → TDLib 默认 inputPollTypeRegular)
      const content: Record<string, Object> = this.buildPollContent(questionFt, optObjs, undefined, this.pollMultiple);
      const topicId = History.getInstance().getCurrentTopicId();
      ChatFacade.get().sendMessageContent(dlg.id, content, this.pollScheduledAt, false, topicId)
        .then((sent: Record<string, Object>) => {
          // FIX-23 (16-17): 定时投票不入普通历史 (同 quiz 分支, 见上注释)
          if (this.pollScheduledAt <= 0 && History.getInstance().getDialogId() === dlg.id) {
            // 竞态保护: await 期间切了会话则不回填 (updateNewMessage 会补入正确会话), 仍按成功收尾
            History.getInstance().appendIncoming(tdMessageToTGMessage(sent, dlg.id));
          }
          // FIX-23 (16-17): 定时成功提示 (与 Composer 定时文本同款文案 composer_scheduled/send)
          if (this.pollScheduledAt > 0) {
            this.getUIContext().getPromptAction().showToast({ message: rs('composer_scheduled', '已定时') + ' ' + this.pollScheduleLabel + ' ' + rs('send', '发送') });
          }
          this.onSendSuccess();
        }).catch(() => {
          this.onSendFail();
        });
    }
  }

  /** 投票面板 Sheet 内容: 两卡片纵向堆叠 (投票编辑 + v2 设置), 整体滚动防小屏溢出;
   *  遮罩/关闭钮/拖拽条由 bindSheet 系统承载 (点遮罩/下滑/关闭钮均触发 onDisappear → onClose) */
  @Builder
  pollSheet() {
    Scroll() {
      Column() {
        // 投票卡片: 居中, 宽 90% 上限 420vp (卡片内部自带滚动, 见 TGPollPanel)
        TGPollPanel({
          question: this.pollQuestion,
          options: this.pollOptions,
          anonymous: this.pollAnonymous,
          multiple: this.pollMultiple,
          quiz: this.pollQuiz,
          explanation: this.pollExplanation,
          correctIdxs: this.pollCorrectIdxs,
          sending: this.pollSending,
          scheduled: this.pollScheduledAt > 0,
          onQuestionChange: (v: string) => { this.pollQuestion = v; },
          onOptionChange: (idx: number, v: string) => {
            const arr: string[] = this.pollOptions.slice();
            arr[idx] = v;
            this.pollOptions = arr;
          },
          onAddOption: () => { this.addPollOption(); },
          onRemoveOption: (idx: number) => { this.removePollOption(idx); },
          onAnonymousChange: (v: boolean) => { this.pollAnonymous = v; },
          onMultipleChange: (v: boolean) => { this.pollMultiple = v; },
          onQuizChange: (on: boolean) => {
            this.pollQuiz = on;
            if (on) {
              // quiz 强制关闭多选与改票 (PC 语义: quiz 自动强制关闭"添加选项"与"改票");
              // 16b: 开放添加选项仅普通投票有字段 (inputPollTypeQuiz 无 allow_adding_options), 一并强制关闭
              // R49 F20 (16-1): 国家限制同属普通投票专属 (PC 语义 quiz 无国家限制选项), 一并强制关闭
              this.pollMultiple = false;
              this.pollRevoting = false;
              this.pollAllowAddOption = false;
              this.pollLimitByCountry = false;
              this.pollCountryCodes = [];
            } else {
              this.pollCorrectIdxs = [];
            }
          },
          onExplanationChange: (v: string) => { this.pollExplanation = v; },
          onPickCorrectsChange: (idxs: number[]) => { this.pollCorrectIdxs = idxs; },
          onSubmit: () => { this.sendPollNow(); }
        })
        // FIX-16: v2 高级设置卡片 (限时/描述/附媒体/仅订阅者/隐藏结果/改票/乱序)
        this.pollV2Card()
      }
      .width('100%')
      .alignItems(HorizontalAlign.Center)
      .padding({ top: 8, bottom: 24 })
    }
    .width('100%')
    .height('100%')
    .scrollBar(BarState.Off)
  }

  /** v2 高级设置卡片 (FIX-16; 与 TGPollPanel 同款卡片视觉, 独立卡片堆叠其下) */
  @Builder
  pollV2Card() {
    Column() {
      Text(rs('advanced_settings', '高级设置'))
        .fontSize(14)
        .fontWeight(FontWeight.Medium)
        .fontColor($r('app.color.pc_text'))
        .alignSelf(ItemAlign.Start)
        .margin({ bottom: 10 })

      // 描述 (inputMessagePoll.description, 可空; 输入上限对齐 PC/安卓 255 字惯例)
      TextInput({ placeholder: rs('pollcomp_description_opt', '描述（可选）'), text: this.pollDescription })
        .width('100%')
        .height(36)
        .fontSize(13)
        .maxLength(255)
        .backgroundColor($r('app.color.pc_input_bg'))
        .borderRadius(8)
        .onChange((v: string) => { this.pollDescription = v; })

      // 附媒体 (inputPollMediaPhoto; PhotoViewPicker 单图)
      Row() {
        if (this.pollMediaPreview().length > 0) {
          Image(this.pollMediaPreview())
            .width(36)
            .height(36)
            // sourceSize: 官方语义 — 解码分辨率上限, 内存按解码尺寸计; 问卷媒体预览按显示 2x 解码
            .sourceSize({ width: 72, height: 72 })
            .borderRadius(6)
            .objectFit(ImageFit.Cover)
          Text(rs('pollcomp_change_image', '更换图片'))
            .fontSize(13)
            .fontColor($r('app.color.pc_accent'))
            .margin({ left: 10 })
            .onClick(() => { this.attachPollMedia(); })
          Text(rs('remove', '移除'))
            .fontSize(13)
            .fontColor($r('app.color.pc_red'))
            .margin({ left: 12 })
            .onClick(() => {
              this.pollMediaPath = '';
              this.pollMediaSize = [0, 0];
            })
        } else {
          Text(rs('pollcomp_attach_media', '+ 附媒体'))
            .fontSize(13)
            .fontColor($r('app.color.pc_accent'))
            .onClick(() => { this.attachPollMedia(); })
        }
        Text(rs('pollcomp_image_opt', '投票图片（可选）'))
          .fontSize(11)
          .fontColor($r('app.color.pc_text_hint'))
          .margin({ left: 10 })
      }
      .width('100%')
      .margin({ top: 8 })

      // 限时 (open_period 预设 / close_date 自定义, td_api.h:13775-13776)
      Row() {
        Text(rs('pollcomp_timed', '限时')).fontSize(13).fontColor($r('app.color.pc_text')).layoutWeight(1)
        Toggle({ type: ToggleType.Switch, isOn: this.pollTimed })
          .onChange((on: boolean) => { this.setPollTimed(on); })
      }
      .width('100%')
      .margin({ top: 10 })

      if (this.pollTimed) {
        // Flex 换行: 5 预设 + 自定义 chips 总宽 (date 模式约 410vp+) 超卡片内宽时自动
        // 折行, 防 chips 溢出卡片右缘 (原 Row 单行不换行, 窄窗下右侧被裁/溢出)
        Flex({ wrap: FlexWrap.Wrap }) {
          ForEach(this.pollPeriodPresets(), (sec: number) => {
            Text(this.pollPeriodLabel(sec))
              .fontSize(12)
              .padding({ left: 10, right: 10, top: 4, bottom: 4 })
              .fontColor(this.pollTimedMode === 'period' && this.pollPeriodSec === sec
                ? $r('app.color.pc_selected_text') : $r('app.color.pc_text_secondary'))
              .backgroundColor(this.pollTimedMode === 'period' && this.pollPeriodSec === sec
                ? $r('app.color.pc_accent') : $r('app.color.pc_input_bg'))
              .borderRadius(6)
              .margin({ right: 6, top: 6 })
              .onClick(() => {
                this.pollTimedMode = 'period';
                this.pollPeriodSec = sec;
                this.pollTimed = true;
              })
          }, (sec: number) => String(sec))
          Text(this.pollTimedMode === 'date' ? rs('pollcomp_custom_prefix', '自定义: ') + this.fmtPollCloseDate() : rs('ring_custom', '自定义'))
            .fontSize(12)
            .padding({ left: 10, right: 10, top: 4, bottom: 4 })
            .fontColor(this.pollTimedMode === 'date' ? $r('app.color.pc_selected_text') : $r('app.color.pc_text_secondary'))
            .backgroundColor(this.pollTimedMode === 'date' ? $r('app.color.pc_accent') : $r('app.color.pc_input_bg'))
            .borderRadius(6)
            .margin({ top: 6 })
            .onClick(() => { this.pickPollCloseDate(); })
        }
        .width('100%')
        // chips 自带 top 6 (换行行距), 此处 2 补足 → 单行时首行距上一控件仍为 8
        .margin({ top: 2 })
      }

      // 关闭前隐藏结果 (仅限时开启时可用 → 置灰)
      Row() {
        Column() {
          Text(rs('pollcomp_hide_results', '关闭前隐藏结果')).fontSize(13).fontColor($r('app.color.pc_text'))
          if (!this.pollTimed) {
            Text(rs('pollcomp_hide_timed_only', '仅定时投票可用')).fontSize(10).fontColor($r('app.color.pc_text_hint'))
          }
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)
        Toggle({ type: ToggleType.Switch, isOn: this.pollHideResults })
          .enabled(this.pollTimed)
          .opacity(this.pollTimed ? 1 : 0.4)
          .onChange((on: boolean) => { this.pollHideResults = on; })
      }
      .width('100%')
      .margin({ top: 8 })

      // 仅订阅者可投票 (members_only, 仅频道语义)
      Row() {
        Column() {
          Text(rs('pollcomp_members_only', '仅订阅者可投票')).fontSize(13).fontColor($r('app.color.pc_text'))
          Text(rs('pollcomp_members_channel_only', '仅频道会话生效')).fontSize(10).fontColor($r('app.color.pc_text_hint'))
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)
        Toggle({ type: ToggleType.Switch, isOn: this.pollMembersOnly })
          .onChange((on: boolean) => { this.pollMembersOnly = on; })
      }
      .width('100%')
      .margin({ top: 8 })

      // R49 F20 (16-1): 按国家限制 (inputMessagePoll.country_codes, td_api.tl:6092; 仅频道会话显示;
      // quiz 由 onQuizChange 强制复位 → 开启 quiz 后本行随复位隐藏)
      if (this.pollCountryEnabled() && !this.pollQuiz) {
        Row() {
          Column() {
            Text(rs('pollcomp_limit_country', '按国家限制')).fontSize(13).fontColor($r('app.color.pc_text'))
            Text(rs('pollcomp_limit_country_info', '仅指定国家可投票')).fontSize(10).fontColor($r('app.color.pc_text_hint'))
          }
          .alignItems(HorizontalAlign.Start)
          .layoutWeight(1)
          Toggle({ type: ToggleType.Switch, isOn: this.pollLimitByCountry })
            .onChange((on: boolean) => { this.pollLimitByCountry = on; })
        }
        .width('100%')
        .margin({ top: 8 })

        if (this.pollLimitByCountry) {
          // 已选国家 chips (点击移除; 含自定义输入的国家, 上限 10)
          if (this.pollCountryCodes.length > 0) {
            Text(rs('pollcomp_country_selected', '已选 %1$d 个国家', this.pollCountryCodes.length))
              .fontSize(11)
              .fontColor($r('app.color.pc_text_hint'))
              .alignSelf(ItemAlign.Start)
              .margin({ top: 8 })
            Flex({ wrap: FlexWrap.Wrap }) {
              ForEach(this.pollCountryCodes, (iso: string) => {
                Text(this.pollCountryLabel(iso) + ' ✕')
                  .fontSize(12)
                  .padding({ left: 10, right: 10, top: 4, bottom: 4 })
                  .fontColor($r('app.color.pc_selected_text'))
                  .backgroundColor($r('app.color.pc_accent'))
                  .borderRadius(6)
                  .margin({ right: 6, top: 6 })
                  .onClick(() => { this.togglePollCountry(iso); })
              }, (iso: string) => iso)
            }
            .width('100%')
          } else {
            Text(rs('pollcomp_limit_country_hint', '不选择则所有人可投票'))
              .fontSize(11)
              .fontColor($r('app.color.pc_text_hint'))
              .alignSelf(ItemAlign.Start)
              .margin({ top: 8 })
          }

          // 常用国家快捷 chips (点击切换选中)
          Text(rs('pollcomp_country_popular', '常用国家'))
            .fontSize(11)
            .fontColor($r('app.color.pc_text_hint'))
            .alignSelf(ItemAlign.Start)
            .margin({ top: 8 })
          Flex({ wrap: FlexWrap.Wrap }) {
            ForEach(this.pollCountryPresets(), (p: string[]) => {
              Text(this.pollCountryLabel(p[0]))
                .fontSize(12)
                .padding({ left: 10, right: 10, top: 4, bottom: 4 })
                .fontColor(this.pollCountryCodes.indexOf(p[0]) >= 0
                  ? $r('app.color.pc_selected_text') : $r('app.color.pc_text_secondary'))
                .backgroundColor(this.pollCountryCodes.indexOf(p[0]) >= 0
                  ? $r('app.color.pc_accent') : $r('app.color.pc_input_bg'))
                .borderRadius(6)
                .margin({ right: 6, top: 6 })
                .onClick(() => { this.togglePollCountry(p[0]); })
            }, (p: string[]) => p[0])
          }
          .width('100%')

          // 自定义 ISO 码输入 (预置外的国家)
          Row() {
            TextInput({
              placeholder: rs('pollcomp_country_input_placeholder', '输入 ISO 国家码（如 US）'),
              text: this.pollCountryInput
            })
              .layoutWeight(1)
              .height(32)
              .fontSize(12)
              .maxLength(2)
              .backgroundColor($r('app.color.pc_input_bg'))
              .borderRadius(8)
              .onChange((v: string) => { this.pollCountryInput = v; })
              .onSubmit(() => { this.addPollCountryInput(); })
            Text(rs('pollcomp_country_add', '添加'))
              .fontSize(13)
              .fontColor($r('app.color.pc_accent'))
              .margin({ left: 10 })
              .onClick(() => { this.addPollCountryInput(); })
          }
          .width('100%')
          .margin({ top: 8 })
        }
      }

      // 允许改票 (allows_revoting; quiz 模式下强制关闭)
      Row() {
        Column() {
          Text(rs('pollcomp_revoting', '允许改票')).fontSize(13).fontColor($r('app.color.pc_text'))
          if (this.pollQuiz) {
            Text(rs('pollcomp_quiz_no_revoting', '测验不可改票')).fontSize(10).fontColor($r('app.color.pc_text_hint'))
          }
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)
        Toggle({ type: ToggleType.Switch, isOn: this.pollRevoting })
          .enabled(!this.pollQuiz)
          .opacity(this.pollQuiz ? 0.4 : 1)
          .onChange((on: boolean) => { this.pollRevoting = on; })
      }
      .width('100%')
      .margin({ top: 8 })

      // 允许添加选项 (16b/16-2 创建侧: inputPollTypeRegular.allow_adding_options, td_api.h:15112;
      // quiz 类型无此字段强制关闭; 开放后气泡结果视图出现"+ 添加选项"入口 [can_add_option 回灌])
      Row() {
        Column() {
          Text(rs('pollcomp_allow_add_option', '允许添加选项')).fontSize(13).fontColor($r('app.color.pc_text'))
          if (this.pollQuiz) {
            Text(rs('pollcomp_quiz_no_add_option', '测验不可添加选项')).fontSize(10).fontColor($r('app.color.pc_text_hint'))
          }
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)
        Toggle({ type: ToggleType.Switch, isOn: this.pollAllowAddOption })
          .enabled(!this.pollQuiz)
          .opacity(this.pollQuiz ? 0.4 : 1)
          .onChange((on: boolean) => { this.pollAllowAddOption = on; })
      }
      .width('100%')
      .margin({ top: 8 })

      // 选项随机排序 (shuffle_options: 每人看到不同选项顺序)
      Row() {
        Text(rs('pollcomp_shuffle', '选项随机排序')).fontSize(13).fontColor($r('app.color.pc_text')).layoutWeight(1)
        Toggle({ type: ToggleType.Switch, isOn: this.pollShuffle })
          .onChange((on: boolean) => { this.pollShuffle = on; })
      }
      .width('100%')
      .margin({ top: 8 })

      // FIX-23 (16-17): 定时发送 (复用 ForwardPanel 定时范式 — ForwardScheduleOptions 入口/
      // 快捷 2x2/自定义/取消, 状态上抛回调落回; 载荷 messageSendOptions.scheduling_state;
      // 负 margin 抵消卡片 padding, 组件内行缩进与卡片其余行对齐)
      Column() {
        ForwardScheduleOptions({
          scheduledAt: this.pollScheduledAt,
          label: this.pollScheduleLabel,
          expanded: this.pollScheduleExpanded,
          onPick: (ts: number, label: string) => {
            this.pollScheduledAt = ts;
            this.pollScheduleLabel = label;
            this.pollScheduleExpanded = false;
          },
          onCancel: () => {
            this.pollScheduledAt = 0;
            this.pollScheduleLabel = '';
            this.pollScheduleExpanded = false;
          },
          onToggleExpanded: () => {
            this.pollScheduleExpanded = !this.pollScheduleExpanded;
          }
        })
      }
      .width('100%')
      .margin({ left: -16, right: -16, top: 8 })
    }
    .width('90%')
    .constraintSize({ maxWidth: 420 })
    .padding(16)
    .backgroundColor($r('app.color.pc_header'))
    .borderRadius(12)
    .margin({ top: 10 })
  }

  // ============ R49 F20 (16-1 国家限制创建侧): 交互 ============

  /** 常用国家预置 (ISO 3166-1 alpha-2 大写 + 中英双语名; 供国家限制 chips 快捷选择,
   *  预置外的国家可经自定义输入补全 — 跨 feature 复用 mainwindow CountrySelectPanel 为环依赖,
   *  故按报告方案备选"国家码 chips 输入"落地) */
  private pollCountryPresets(): string[][] {
    return [
      ['CN', '中国', 'China'],
      ['US', '美国', 'United States'],
      ['RU', '俄罗斯', 'Russia'],
      ['GB', '英国', 'United Kingdom'],
      ['DE', '德国', 'Germany'],
      ['FR', '法国', 'France'],
      ['JP', '日本', 'Japan'],
      ['KR', '韩国', 'South Korea'],
      ['IN', '印度', 'India'],
      ['BR', '巴西', 'Brazil'],
      ['IT', '意大利', 'Italy'],
      ['ES', '西班牙', 'Spain'],
      ['UA', '乌克兰', 'Ukraine'],
      ['TR', '土耳其', 'Türkiye'],
      ['ID', '印度尼西亚', 'Indonesia'],
      ['VN', '越南', 'Vietnam'],
      ['TH', '泰国', 'Thailand'],
      ['MY', '马来西亚', 'Malaysia'],
      ['SG', '新加坡', 'Singapore'],
      ['AU', '澳大利亚', 'Australia'],
      ['CA', '加拿大', 'Canada'],
      ['MX', '墨西哥', 'Mexico'],
      ['AR', '阿根廷', 'Argentina'],
      ['PL', '波兰', 'Poland'],
      ['NL', '荷兰', 'Netherlands'],
      ['SE', '瑞典', 'Sweden'],
      ['CH', '瑞士', 'Switzerland'],
      ['SA', '沙特阿拉伯', 'Saudi Arabia'],
      ['AE', '阿联酋', 'United Arab Emirates'],
      ['IL', '以色列', 'Israel'],
      ['EG', '埃及', 'Egypt'],
      ['ZA', '南非', 'South Africa'],
      ['HK', '中国香港', 'Hong Kong'],
      ['TW', '中国台湾', 'Taiwan'],
      ['NZ', '新西兰', 'New Zealand']
    ];
  }

  /** 国家限制是否可用: 当前会话为频道 (country_codes 仅频道会话生效, td_api.tl:6092);
   *  quiz 由 onQuizChange 强制复位 → 此处仅判会话类型 */
  private pollCountryEnabled(): boolean {
    return Dialogs.getInstance().getSelected()?.isChannel === true;
  }

  /** 国家显示名 (预置命中取双语名, 按 AppConfig.language 选; 自定义码回退 ISO 本身) */
  private pollCountryLabel(iso: string): string {
    const en: boolean = AppConfig.getInstance().language === 'en';
    for (const p of this.pollCountryPresets()) {
      if (p[0] === iso) {
        return p[0] + ' ' + (en ? p[2] : p[1]);
      }
    }
    return iso;
  }

  /** 预置 chips 点击: 切换选中态 (上限 10 = PC/安卓惯例 poll_country_count_max, td_api.tl:6093) */
  private togglePollCountry(iso: string): void {
    const codes: string[] = this.pollCountryCodes.slice();
    const idx = codes.indexOf(iso);
    if (idx >= 0) {
      codes.splice(idx, 1);
    } else {
      if (codes.length >= 10) {
        this.getUIContext().getPromptAction().showToast({ message: rs('pollcomp_country_max', '最多选择 %1$d 个国家', 10) });
        return;
      }
      codes.push(iso);
    }
    this.pollCountryCodes = codes;
  }

  /** 自定义 ISO 码追加 (校验: 2 位英文字母; 去重; 上限 10; 输入后清空) */
  private addPollCountryInput(): void {
    const raw: string = this.pollCountryInput.trim().toUpperCase();
    if (raw.length === 0) return;
    if (!/^[A-Z]{2}$/.test(raw)) {
      this.getUIContext().getPromptAction().showToast({ message: rs('pollcomp_country_invalid', '无效国家码，请输入 2 位字母（如 US）') });
      return;
    }
    if (this.pollCountryCodes.indexOf(raw) >= 0) {
      this.pollCountryInput = '';
      return;
    }
    if (this.pollCountryCodes.length >= 10) {
      this.getUIContext().getPromptAction().showToast({ message: rs('pollcomp_country_max', '最多选择 %1$d 个国家', 10) });
      return;
    }
    const codes: string[] = this.pollCountryCodes.slice();
    codes.push(raw);
    this.pollCountryCodes = codes;
    this.pollCountryInput = '';
  }

  /** 自定义截止时间文案 (MM-DD HH:mm, 无则'未设置') */
  private fmtPollCloseDate(): string {
    if (this.pollCloseDate <= 0) return rs('not_set', '未设置');
    const d = new Date(this.pollCloseDate * 1000);
    const pad = (n: number): string => (n < 10 ? '0' + n : String(n));
    return pad(d.getMonth() + 1) + '-' + pad(d.getDate()) + ' ' + pad(d.getHours()) + ':' + pad(d.getMinutes());
  }

  /** 平板/2in1 判断 (deviceInfo 设备类型; 手机恒 detents 形态 — 契约 §2.1.A;
   *  同模块惯例 TGComposePanel.ets:172-175 / TGMediaPanels.ets:131-134) */
  private isTabletOr2in1(): boolean {
    const t: string = deviceInfo.deviceType;
    return t === 'tablet' || t === '2in1';
  }

  /** Sheet 形态 (契约 §2.1.A): 手机 detents 半屏/全屏; 平板/2in1 CENTER 固定宽 420vp (契约
   *  360-420vp 区间上限, 同模块 TGComposePanel 附件菜单同款) + 定高 520vp — 内容整体滚动
   *  (TGPollPanel 卡片自身 maxHeight 520vp 与 Sheet 定高等高, 两张卡片纵向堆叠, 超限滚动) */
  private sheetOptions(): SheetOptions {
    if (this.isTabletOr2in1()) {
      return {
        preferType: SheetType.CENTER,
        width: 420,
        height: 520,
        showClose: true,
        dragBar: true,
        onDisappear: () => { this.onClose(); }
      };
    }
    return {
      detents: [SheetSize.MEDIUM, SheetSize.LARGE],
      showClose: true,
      dragBar: true,
      onDisappear: () => { this.onClose(); }
    };
  }

  build() {
    // P0 框可见 (契约 §2.1.A / §3 #3#4): bindSheet 窗口级 Sheet 承载投票面板 —
    // 项目内已验证惯例 (TGSendMenu / DialogsScreen storyPost 同款用法, 全屏窗口实测可用)。
    // 挂载点 = 0 高透明锚 (同 MediaViewer R52 模式): Sheet 内容由系统弹层渲染, 与挂载点
    // 尺寸/位置无关; 原 R57 自绘 Stack+遮罩 (100%×100%) 在输入区内容自适应容器内百分比
    // 高度失效 → 遮罩/卡片塌陷不可见, 且 100% 高挂载会把父容器布局压塌, 一并弃用。
    // P2 自适应: 形态判定 deviceInfo 设备类型 (同模块惯例, 非窗口宽度魔数) — 手机 detents
    // 半屏/全屏; 平板/2in1 CENTER 固定宽 420vp (契约 §2.1.A 360-420vp)。
    // 关闭: 点遮罩/下滑/关闭钮 → 系统收 Sheet ($$ 复位 coverVisible) → onDisappear →
    // onClose 卸载; Esc 由父级 (Composer 按键链) 复位 showPollPanel → 卸载连带收 Sheet。
    Stack()
      .width('100%')
      .height(0)
      .hitTestBehavior(HitTestMode.Transparent)
      .bindSheet($$this.coverVisible, this.pollSheet, this.sheetOptions())
  }
}

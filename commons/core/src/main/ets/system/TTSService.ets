import { textToSpeech } from '@kit.CoreSpeechKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { Logger } from './Logger';

const L: Logger = Logger.module('TTSService');

/**
 * 语音朗读服务 (system/ 适配层, CoreSpeechKit TextToSpeech 在线合成)
 * R19 FIX-TTS 适配, 示例出处: kit-samples/core-speech-kit-sample-code-ark-ts-kit-ttsdemo/
 *   entry/src/main/ets/pages/Index.ets (createEngine/speak/setListener/stop/shutdown 全链路)
 *
 * 用途: 语音消息「朗读转写文本」 (TGVoiceBubble 语音菜单入口, 互斥由 UI 层处理)
 * - 单例 + 引擎懒创建: 首次 speak 时 createEngine (回调模式包 Promise),
 *   语言 zh-CN / person 0 / online 1 (在线引擎)
 * - 播报方式: SpeakParams.extraParams.playType = 1 → 引擎直接出声 (系统播报),
 *   无需消费 onData PCM 自建播放器 (示例另含 speakOnData+PcmPlayer 路径, 朗读场景不需要)
 * - 引擎释放: 每次朗读自然结束 (onComplete) / 主动停止 (onStop) / 出错 (onError)
 *   后调用 shutdown 释放, 下次 speak 懒重建 (官方建议: 不用即释放, 避免引擎常驻;
 *   决策 R52 P3-04: 维持每次释放 — 朗读为低频手动操作, 在线引擎常驻资源成本高于
 *   每次重建的数百 ms 延迟, 弱网重试成本由 UI 轻提示兜底; 若未来朗读高频化再评估
 *   30s 空闲缓存)
 * - 静默降级: 引擎创建失败/设备不支持 (err 1002300005) / 无引擎 speak (1002300007)
 *   / 服务忙 (1002300006) 均不抛错 — speak() 返回 false 由 UI 轻提示, 不阻塞消息浏览
 * - 状态订阅: onStateChange 立即回推当前态 + 变更推送 (多气泡实例各自订阅, 返回注销函数)
 * - AGC 前置: 无 (语音合成不要求 AGC 工程声明/权限, 示例 module.json5 亦无 requestPermissions;
 *   在线引擎依赖 HMS Core 与网络, 失败即走上述错误码降级路径)
 */
export class TTSService {
  private static instance: TTSService | null = null;
  /** API 版本守卫: canIUse 系统能力 (CoreSpeechKit textToSpeech 全部接口 @syscap, 本机 SDK
   *  @hms.ai.textToSpeech.d.ts:13 权威值 'SystemCapability.AI.TextToSpeech'; @since 4.1.0(11),
   *  项目 compatibleSdk 6.0.2(22) 需此守卫 — 同 FaceService/LiveViewService 先例, P3 18-perception.md:100) */
  private static readonly CAPABILITY: string = 'SystemCapability.AI.TextToSpeech';
  /** 引擎实例 (null = 未创建/已释放; 懒创建) */
  private engine: textToSpeech.TextToSpeechEngine | null = null;
  /** 朗读中 (乐观置位: 引擎创建期间也算朗读中, 防 toggle 重入) */
  private speaking: boolean = false;
  /** 当前朗读请求 id (回调按 requestId 过滤, 丢弃过期 utterance 事件) */
  private currentReqId: string = '';
  /** 朗读序列号 (requestId 唯一性) */
  private seq: number = 0;
  /** 引擎创建期间收到 stop() → 置位, 引擎就绪后不播直接释放 */
  private pendingStop: boolean = false;
  /** 朗读状态订阅者 (变更推送 + 订阅时立即回推一次) */
  private listeners: Set<(speaking: boolean) => void> = new Set();

  static getInstance(): TTSService {
    if (!TTSService.instance) {
      TTSService.instance = new TTSService();
    }
    return TTSService.instance;
  }

  /** 设备/系统能力守卫: canIUse('SystemCapability.AI.TextToSpeech') (d.ts @syscap 权威值;
   *  能力不支持设备 → speak 直接降级, 不依赖引擎创建错误码 1002300005) */
  isSupported(): boolean {
    try {
      // canIUse 为全局能力查询 API; 能力串 = textToSpeech 的 @syscap 标注值
      return canIUse(TTSService.CAPABILITY);
    } catch (e) {
      L.warn('TTS: canIUse 异常, 按不支持处理: %{public}s', JSON.stringify(e));
      return false;
    }
  }

  isSpeaking(): boolean {
    return this.speaking;
  }

  /** 订阅朗读状态变化 (speaking: boolean); 订阅即回推当前态。
   *  返回注销函数 (幂等; 组件复用/销毁时必须注销, 防实例泄漏) */
  onStateChange(cb: (speaking: boolean) => void): () => void {
    this.listeners.add(cb);
    cb(this.speaking);   // 立即回推一次: 复用实例订阅即同步当前朗读态 (防菜单标签滞后)
    return () => {
      this.listeners.delete(cb);
    };
  }

  private notify(): void {
    for (const cb of this.listeners) {
      try {
        cb(this.speaking);
      } catch (e) {
        // 订阅方异常不影响其他订阅者
      }
    }
  }

  /** 朗读文本 (语音气泡转写文本入口; 再点停止由 UI 用 isSpeaking/stop 处理)。
   *  引擎懒创建; 任何失败静默降级返回 false (UI 层轻提示, 不弹错) */
  async speak(text: string): Promise<boolean> {
    if (!this.isSupported()) return false;   // 能力守卫: 不支持设备直接降级 (P3 18-perception.md:100)
    if (this.speaking) return false;   // 朗读中: 拒绝重入 (互斥由 UI 兜底, 服务层防御)
    const t = (text ?? '').trim();
    if (t.length === 0) return false;
    this.speaking = true;
    this.pendingStop = false;
    this.notify();
    const reqId = 'tts_' + Date.now() + '_' + (++this.seq);
    this.currentReqId = reqId;
    try {
      const engine = await this.createEngineLazy();
      if (engine === null) {
        // 引擎创建失败 (未开通/设备不支持/超时, err 1002300005): 静默降级, 不阻塞主功能
        this.finishSpeaking();
        return false;
      }
      if (this.pendingStop) {
        // 创建期间被 stop(): 不播, 直接释放 (onStop 不会到来, 需在此收尾)
        this.pendingStop = false;
        this.release(engine);
        this.finishSpeaking();
        return false;
      }
      this.engine = engine;
      // 陷阱: setListener 全量替换 — 每次 speak 前必须重建 listener (含 requestId 过滤),
      // 否则旧 utterance 的迟到回调会误触发本次收尾/释放
      engine.setListener(this.buildListener(reqId));
      // 示例出处: Index.ets speak() — extraParams 原文: queueMode 0 / speed 1 / volume 2 /
      // pitch 1 / languageContext 'zh-CN' / audioType 'pcm' / soundChannel 3 / playType 1
      // playType=1: 引擎内部直接播报 (无需 PcmPlayer); playType=0 才走 onData 返回 PCM
      const extraParams: Record<string, Object> = {
        'queueMode': 0,
        'speed': 1,
        'volume': 2,
        'pitch': 1,
        'languageContext': 'zh-CN',
        'audioType': 'pcm',
        'soundChannel': 3,
        'playType': 1
      };
      const speakParams: textToSpeech.SpeakParams = {
        requestId: reqId,
        extraParams: extraParams
      };
      // 陷阱: speak 连续两次 → 1002300006 (服务忙); 本服务 speaking 守卫 + UI toggle 保证互斥
      engine.speak(t, speakParams);
      return true;
    } catch (e) {
      // 同步异常 (参数非法等): 归一为降级返回
      const err = e as BusinessError;
      L.error('TTSService speak failed, code: %{public}d, msg: %{public}s',
        err?.code ?? -1, err?.message ?? '');
      this.finishSpeaking();
      return false;
    }
  }

  /** 停止朗读 (再点停止; UI 互斥: 语音播放前亦调用)。onStop 回调到达后自动释放引擎 */
  stop(): void {
    if (this.engine !== null && this.speaking) {
      try {
        this.engine.stop();
      } catch (e) {
        // stop 异常: 直接收尾释放 (onStop 不会到来)
        this.finishSpeaking();
      }
    } else if (this.engine === null && this.speaking) {
      // 引擎创建中: 置 pendingStop, speak() 续接处不播直接释放
      this.pendingStop = true;
    }
  }

  /** 释放引擎 (幂等; 应用退出/确定不再朗读时调用。常规路径每次朗读结束已自动释放) */
  shutdown(): void {
    this.release(this.engine);
    this.engine = null;
    this.finishSpeaking();
  }

  /** 懒创建引擎 (回调模式包 Promise; 失败返回 null) */
  private createEngineLazy(): Promise<textToSpeech.TextToSpeechEngine | null> {
    if (this.engine !== null) {
      return Promise.resolve(this.engine);
    }
    return new Promise<textToSpeech.TextToSpeechEngine | null>((resolve) => {
      // 示例出处: Index.ets createByCallback() — 语言 zh-CN / person 0 / online 1 (在线引擎) /
      // extraParams { style: 'interaction-broadcast', locate: 'CN', name: 'EngineName' }
      const initParams: textToSpeech.CreateEngineParams = {
        language: 'zh-CN',
        person: 0,
        online: 1,
        extraParams: {
          'style': 'interaction-broadcast',
          'locate': 'CN',
          'name': 'TGOH_TTS'
        }
      };
      try {
        textToSpeech.createEngine(initParams, (err: BusinessError, engine: textToSpeech.TextToSpeechEngine) => {
          if (!err) {
            resolve(engine);
          } else {
            // 陷阱: 创建失败返回 1002300005 (引擎不存在/资源缺失/初始化超时) —
            // 未开通/不支持设备即在此降级, 不弹错不阻塞 (官方建议: 检查网络与 HMS Core)
            L.error('TTSService createEngine failed, code: %{public}d, msg: %{public}s',
              err.code, err.message);
            resolve(null);
          }
        });
      } catch (e) {
        const err = e as BusinessError;
        L.error('TTSService createEngine throw, code: %{public}d, msg: %{public}s',
          err?.code ?? -1, err?.message ?? '');
        resolve(null);
      }
    });
  }

  /** 构建本次朗读的 listener (陷阱: setListener 全量替换, 必须带 requestId 过滤;
   *  回调必须用箭头函数 — 对象字面量方法里的 this 指向 listener 本身, 拿不到服务实例) */
  private buildListener(reqId: string): textToSpeech.SpeakListener {
    return {
      onStart: (requestId: string): void => {
        if (requestId !== reqId) return;   // 丢弃过期 utterance 事件
      },
      onComplete: (requestId: string): void => {
        if (requestId !== reqId) return;
        this.finishSpeaking();
      },
      onStop: (requestId: string): void => {
        if (requestId !== reqId) return;
        this.finishSpeaking();
      },
      onData: (requestId: string, _audio: ArrayBuffer, _response: textToSpeech.SynthesisResponse): void => {
        if (requestId !== reqId) return;
        // playType=1 引擎自播: PCM 无消费方, 仅日志 (speakOnData 路径才需拼接 PcmPlayer)
      },
      onError: (requestId: string, errorCode: number, errorMessage: string): void => {
        if (requestId !== reqId) return;
        // 陷阱: 1002300007 = 引擎未创建时 speak (示例据此置 engineCreated=false);
        // 1002300006 = 连续 speak 服务忙 — 二者均收尾释放, 下次 speak 懒重建
        L.error('TTSService onError code: %{public}d, msg: %{public}s',
          errorCode, errorMessage);
        if (errorCode === 1002300007 && this.engine !== null) {
          this.release(this.engine);
          this.engine = null;
        }
        this.finishSpeaking();
      }
    };
  }

  /** 朗读结束收尾 (置位 + 通知 + 释放引擎) */
  private finishSpeaking(): void {
    this.speaking = false;
    this.notify();
    this.release(this.engine);
    this.engine = null;
  }

  /** 释放引擎资源 (官方建议: 不用即 shutdown; 幂等) */
  private release(engine: textToSpeech.TextToSpeechEngine | null): void {
    if (engine === null) return;
    try {
      engine.shutdown();
    } catch (e) {
      // 释放失败忽略 (进程级资源由系统回收)
    }
  }
}

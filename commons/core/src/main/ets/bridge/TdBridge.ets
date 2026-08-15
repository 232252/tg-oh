/**
 * TdBridge — ArkTS 唯一 native 入口 (文档 §3.10)
 *
 * 职责: 把领域命令转 NAPI, 把 native 事件转 typed event。
 * 禁止把 raw TdLib JSON 泄漏给 ui/; ui/ 只能通过 Facade (ChatFacade/AuthFacade) 间接使用。
 *
 * 当前实现: 封装 TDLibService 的 send + onUpdate + onAuthState + onConnectionState,
 * 作为统一 ArkTS 入口。后续 native/td/TdClient (C++ NAPI) 可替换底层实现而不影响 Facade。
 *
 * 验收 (文档 §3.10):
 * - ui/ 目录 grep 不到 TdBridge (只允许 service/ 和 vm/ 间接用)
 * - 不暴露 raw TdLib JSON 给 ui/
 * - 跨线程事件切回主线程再进 Facade (TDLibService.poll 已在主线程 setInterval)
 */
import { TDLibService, TDUpdateCallback, TDAuthStateCallback } from '../network/TDLibService';
import { TDAuthState } from '../network/TDLibClient';
import { Logger } from '../system/Logger';

const L: Logger = Logger.module('TdBridge');

/** TdLib 原始事件 (Record 形式, 仅 L2 Facade 可见, 禁止泄给 ui/) */
export type TdRawEvent = Record<string, Object>;

/** update 事件监听器 (消费 raw update, 类型化分发由 UpdateHub 在此之上构建) */
export type TdUpdateListener = (event: TdRawEvent) => void;

/** 授权状态监听器 */
export type TdAuthStateListener = (state: TDAuthState, data?: TdRawEvent) => void;

/** 连接状态监听器 */
export type TdConnectionStateListener = (state: string) => void;

/**
 * ArkTS 唯一 native 入口。单例。
 * ui/ 禁止直接引用本类; 仅 service/ (Facade) 和 data/ (Store) 可用。
 */
export class TdBridge {
  private static inst: TdBridge | null = null;
  private svc: TDLibService;

  private constructor() {
    this.svc = TDLibService.getInstance();
  }

  /** 单例入口 */
  static get(): TdBridge {
    if (TdBridge.inst === null) {
      TdBridge.inst = new TdBridge();
    }
    return TdBridge.inst;
  }

  /**
   * 发送 TdLib 命令并等待响应 (@extra 匹配)。
   * 永不阻塞调用方超过把 JSON 入队的时间; 响应经 TDLibService.poll 在主线程交付。
   *
   * @param method  TdLib 方法名 (如 'getChat', 'sendMessage')
   * @param params  方法参数 (不含 @type/@extra, 由底层补)
   * @param timeoutMs 超时 (默认 15s)
   * @returns TdLib 响应 (成功) 或 reject TDError (失败)
   */
  sendCommand(method: string, params: Record<string, Object | null>,
    timeoutMs: number = 15000): Promise<TdRawEvent> {
    return this.svc.send(method, params, timeoutMs);
  }

  /**
   * 订阅 update 事件流 (全量 raw update)。
   * 类型化分发由 UpdateHub 在此之上构建 (按 @type 路由到 EntityStore/FileRegistry/AuthFacade)。
   *
   * @returns 取消函数
   */
  subscribe(listener: TdUpdateListener): () => void {
    const cb: TDUpdateCallback = (event: TdRawEvent): void => {
      listener(event);
    };
    this.svc.onUpdate(cb);
    return (): void => {
      this.svc.removeUpdateListener(cb);
    };
  }

  /**
   * 订阅授权状态变化。注册时立即回调当前状态。
   * @returns 取消函数
   */
  onAuthState(listener: TdAuthStateListener): () => void {
    const cb: TDAuthStateCallback = (state: TDAuthState, data?: TdRawEvent): void => {
      listener(state, data);
    };
    this.svc.onAuthState(cb);
    return (): void => {
      this.svc.removeAuthStateListener(cb);
    };
  }

  /**
   * 订阅连接状态变化。注册时立即回调当前状态。
   * @returns 取消函数
   */
  onConnectionState(listener: TdConnectionStateListener): () => void {
    this.svc.onConnectionState(listener);
    return (): void => {
      this.svc.removeConnectionListener(listener);
    };
  }

  /** 当前授权状态 (TDAuthState 枚举) */
  getAuthState(): TDAuthState {
    return this.svc.getAuthState();
  }

  /** 当前连接状态 ('empty'|'waiting'|'connecting'|'updating'|'ready') */
  getConnectionState(): string {
    return this.svc.getConnectionState();
  }

  /** 当前是否已登录就绪 (authState === Ready) */
  isAuthorized(): boolean {
    return this.svc.getAuthState() === TDAuthState.Ready;
  }
}

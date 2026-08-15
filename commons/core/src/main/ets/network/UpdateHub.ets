/**
 * UpdateHub — TdLib update 类型化分发 (文档 §3.2)
 *
 * 职责: 把 TdLib update 按收到顺序拆到 Store / FileRegistry / Auth。
 * 不做业务合并, 不做 UI 友好化。
 *
 * 合同 (文档 §3.2):
 * - updateUser / updateNewChat / updateBasicGroup / updateSupergroup / updateSecretChat
 *   在任何 id 被业务看见之前已经进 Store (EntityStore 注册处理器)
 * - updateFile 只交给 FileRegistry, 不允许页面监听 (阶段B FileRegistry 注册)
 * - updateAuthorizationState 只交给 AuthFacade 的 native 侧入口
 * - 未知 update 记日志后丢弃, 禁止 throw
 *
 * 设计: 单例, start() 时订阅 TdBridge.subscribe 全量 update 流,
 * 按 @type 路由到注册的 handler。handler 按注册顺序同步调用 (保证 Store 先于 UI 消费)。
 *
 * 与现有 TDLibService.onUpdate 的关系:
 * 阶段A: UpdateHub 与现有 onUpdate 并存 (双重消费), 不破坏现有功能。
 * 阶段G: 各 Store 迁移到 UpdateHub.register 后, 移除旧的 onUpdate 直订。
 */
import { TdBridge, TdRawEvent } from '../bridge/TdBridge';
import { Logger } from '../system/Logger';

const L: Logger = Logger.module('UpdateHub');

/** update 事件处理器 */
export type UpdateHandler = (event: TdRawEvent) => void;

/**
 * update 类型化分发包。单例。
 * data/ (EntityStore) 和 service/ (Facade) 通过 register 注册处理器。
 */
export class UpdateHub {
  private static inst: UpdateHub | null = null;
  private handlers: Map<string, Set<UpdateHandler>> = new Map();
  private unsub: (() => void) | null = null;
  private started: boolean = false;
  /** 已见过的未知 update type (去重日志, 防刷屏) */
  private seenUnknown: Set<string> = new Set();

  private constructor() {}

  static get(): UpdateHub {
    if (UpdateHub.inst === null) {
      UpdateHub.inst = new UpdateHub();
    }
    return UpdateHub.inst;
  }

  /**
   * 启动: 订阅 TdBridge update 流。
   * 应在 TdBridge 就绪后 (TdLib init 完成) 调用一次。
   * 幂等: 重复调用 no-op。
   */
  start(): void {
    if (this.started) {
      return;
    }
    this.started = true;
    this.unsub = TdBridge.get().subscribe((event: TdRawEvent): void => {
      this.dispatch(event);
    });
    L.info('UpdateHub started');
  }

  /** 停止: 取消订阅 (销毁/测试用) */
  stop(): void {
    if (this.unsub !== null) {
      this.unsub();
      this.unsub = null;
    }
    this.started = false;
    L.info('UpdateHub stopped');
  }

  /** 是否已启动 */
  isStarted(): boolean {
    return this.started;
  }

  /**
   * 注册类型化 update 处理器。
   * @param type  update 类型 (如 'updateUser', 'updateFile')
   * @param handler  处理函数 (异常吞掉记日志, 不影响其他 handler)
   * @returns 取消函数
   */
  register(type: string, handler: UpdateHandler): () => void {
    let set: Set<UpdateHandler> | undefined = this.handlers.get(type);
    if (set === undefined) {
      set = new Set<UpdateHandler>();
      this.handlers.set(type, set);
    }
    set.add(handler);
    return (): void => {
      const s: Set<UpdateHandler> | undefined = this.handlers.get(type);
      if (s !== undefined) {
        s.delete(handler);
        if (s.size === 0) {
          this.handlers.delete(type);
        }
      }
    };
  }

  /**
   * 分发 update 事件。
   * 按 @type 路由到注册的 handler; 未知 type 记日志后丢弃 (禁止 throw)。
   * handler 异常吞掉记日志, 不影响其他 handler (文档 §3.2 验收: 人为延迟 UI 线程, update 仍按序进 Store, 不丢)。
   */
  private dispatch(event: TdRawEvent): void {
    const typeObj: Object | undefined = event['@type'];
    if (typeObj === undefined) {
      return;
    }
    const type: string = typeObj as string;
    const set: Set<UpdateHandler> | undefined = this.handlers.get(type);
    if (set === undefined || set.size === 0) {
      // 未知 update 记日志后丢弃 (文档: 禁止 throw); 去重防刷屏
      if (!this.seenUnknown.has(type)) {
        this.seenUnknown.add(type);
        L.info('upd unknown type=%{public}s (dropped)', type);
      }
      return;
    }
    set.forEach((h: UpdateHandler): void => {
      try {
        h(event);
      } catch (e) {
        L.warn('upd handler 异常 type=%{public}s: %{public}s', type, String(e));
      }
    });
  }
}

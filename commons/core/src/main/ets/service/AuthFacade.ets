/**
 * AuthFacade — 认证门面 (文档 §3.11)
 *
 * 职责: 应用服务门面。UI 要认证数据、发登录请求, 只找 Facade。
 * 返回 DTO, 不暴露 raw TdLib JSON。
 *
 * 文档 §3.2: updateAuthorizationState 只交给 AuthFacade 的 native 侧入口。
 * 本 Facade 订阅 TdBridge.onAuthState (已由 TDLibClient.handleEvent 处理 updateAuthorizationState),
 * 维护认证状态 DTO, 对 UI 暴露 observeAuthState。
 *
 * 与现有 TDLibService 认证方法的关系:
 * 阶段A: AuthFacade 封装 TDLibService 认证方法, 与现有 LoginScreen 直调并存。
 * 阶段G: LoginScreen 迁移到 AuthFacade 后, 移除直调 TDLibService。
 */
import { TdBridge, TdAuthStateListener, TdRawEvent } from '../bridge/TdBridge';
import { TDLibService } from '../network/TDLibService';
import { TDAuthState } from '../network/TDLibClient';
import { Logger } from '../system/Logger';

const L: Logger = Logger.module('AuthFacade');

/** 认证状态 DTO (UI 可用, 不含 raw TdLib JSON) */
export interface AuthStateDto {
  /** 认证状态 (TDAuthState 枚举) */
  state: TDAuthState;
  /** 附带数据 (WaitCode 的 code_info / WaitOtherDeviceConfirmation 的 link 等); UI 按状态解读 */
  data?: TdRawEvent;
  /** 待同意服务条款载荷 (undefined=无) */
  termsOfService?: TdRawEvent;
}

/** 认证状态监听器 */
export type AuthStateObserver = (dto: AuthStateDto) => void;
/** 服务条款监听器 */
export type TermsObserver = (terms: Record<string, Object> | undefined) => void;
/** 连接状态监听器 */
export type ConnectionStateObserver = (state: string) => void;

/**
 * 认证门面。单例。
 * UI 只通过本 Facade 进行认证操作和监听认证状态。
 */
export class AuthFacade {
  private static inst: AuthFacade | null = null;
  private svc: TDLibService;
  private observers: Set<AuthStateObserver> = new Set();
  private unsubAuth: (() => void) | null = null;
  private currentDto: AuthStateDto;
  // 服务条款监听
  private termsObservers: Set<TermsObserver> = new Set();
  private termsCb: TermsObserver | null = null;
  // 连接状态监听
  private connObservers: Set<ConnectionStateObserver> = new Set();
  private connCb: ConnectionStateObserver | null = null;

  private constructor() {
    this.svc = TDLibService.getInstance();
    this.currentDto = {
      state: this.svc.getAuthState(),
    };
  }

  static get(): AuthFacade {
    if (AuthFacade.inst === null) {
      AuthFacade.inst = new AuthFacade();
    }
    return AuthFacade.inst;
  }

  /**
   * 启动: 订阅 TdBridge 认证状态流。
   * 应在 TdBridge 就绪后调用。幂等。
   */
  start(): void {
    if (this.unsubAuth !== null) {
      return;
    }
    this.unsubAuth = TdBridge.get().onAuthState((state: TDAuthState, data?: TdRawEvent): void => {
      this.onAuthStateChanged(state, data);
    });
    L.info('AuthFacade started');
  }

  /** 停止 (销毁/测试用) */
  stop(): void {
    if (this.unsubAuth !== null) {
      this.unsubAuth();
      this.unsubAuth = null;
    }
    if (this.termsCb !== null) {
      this.svc.removeTermsOfServiceListener(this.termsCb);
      this.termsCb = null;
    }
    this.termsObservers.clear();
    if (this.connCb !== null) {
      this.svc.removeConnectionListener(this.connCb);
      this.connCb = null;
    }
    this.connObservers.clear();
    L.info('AuthFacade stopped');
  }

  // ── 认证操作 (委托 TDLibService, UI 只调这里) ──

  /** 发送手机号 (setAuthenticationPhoneNumber) */
  async sendPhoneNumber(phone: string): Promise<void> {
    await this.svc.sendPhoneNumber(phone);
  }

  /** 发送验证码 (checkAuthenticationCode) */
  async sendCode(code: string): Promise<void> {
    await this.svc.sendCode(code);
  }

  /** 重发验证码 (resendAuthenticationCode) */
  async resendCode(): Promise<void> {
    await this.svc.resendAuthenticationCode();
  }

  /** 发送两步验证密码 (checkAuthenticationPassword) */
  async sendPassword(password: string): Promise<void> {
    await this.svc.sendPassword(password);
  }

  /** 请求二维码登录 (requestQrCodeAuthentication, 90s 超时) */
  async requestQrCode(): Promise<void> {
    await this.svc.requestQrCode();
  }

  /** 确认其他设备扫码登录 (confirmQrCodeAuthentication) */
  async confirmQrCode(link: string): Promise<void> {
    await this.svc.confirmQrCodeAuthentication(link);
  }

  /** 新号注册 (registerUser) */
  async signUp(firstName: string, lastName: string): Promise<void> {
    await this.svc.signUp(firstName, lastName);
  }

  /** 同意服务条款 (acceptTermsOfService) */
  async acceptTermsOfService(termsOfServiceId: string): Promise<void> {
    await this.svc.acceptTermsOfService(termsOfServiceId);
  }

  /** 登出 (logOut + 清理) */
  async logout(): Promise<void> {
    await this.svc.logout();
  }

  /** 注销账号 (deleteAccount) */
  async deleteAccount(reason: string, password: string): Promise<void> {
    await this.svc.deleteAccount(reason, password);
  }

  /** 清除本地数据 (登录重置/调试用) */
  async clearLocalData(): Promise<void> {
    await this.svc.clearLocalData();
  }

  // ── 状态读取 (DTO) ──

  /** 当前认证状态 DTO */
  getAuthState(): AuthStateDto {
    return this.currentDto;
  }

  /** 当前是否已登录就绪 */
  isAuthorized(): boolean {
    return this.currentDto.state === TDAuthState.Ready;
  }

  /** 当前认证附带数据 (WaitCode 的 code_info / WaitOtherDeviceConfirmation 的 link 等) */
  getAuthData(): Record<string, Object> | undefined {
    return this.svc.getAuthData();
  }

  /**
   * 订阅认证状态变化。注册时立即回调当前状态。
   * @returns 取消函数
   */
  observeAuthState(observer: AuthStateObserver): () => void {
    this.observers.add(observer);
    // 立即回调当前状态
    try {
      observer(this.currentDto);
    } catch (e) {
      L.warn('auth observer 初始回调异常: %{public}s', String(e));
    }
    return (): void => {
      this.observers.delete(observer);
    };
  }

  /**
   * 订阅服务条款变化。
   * @returns 取消函数
   */
  observeTermsOfService(observer: TermsObserver): () => void {
    this.termsObservers.add(observer);
    if (this.termsCb === null) {
      this.termsCb = (terms: Record<string, Object> | undefined): void => {
        this.termsObservers.forEach((cb: TermsObserver): void => {
          try {
            cb(terms);
          } catch (e) {
            L.warn('terms observer 回调异常: %{public}s', String(e));
          }
        });
      };
      this.svc.onTermsOfService(this.termsCb);
    }
    return (): void => {
      this.termsObservers.delete(observer);
      if (this.termsObservers.size === 0 && this.termsCb !== null) {
        this.svc.removeTermsOfServiceListener(this.termsCb);
        this.termsCb = null;
      }
    };
  }

  /**
   * 订阅连接状态变化。
   * @returns 取消函数
   */
  observeConnectionState(observer: ConnectionStateObserver): () => void {
    this.connObservers.add(observer);
    if (this.connCb === null) {
      this.connCb = (state: string): void => {
        this.connObservers.forEach((cb: ConnectionStateObserver): void => {
          try {
            cb(state);
          } catch (e) {
            L.warn('connection observer 回调异常: %{public}s', String(e));
          }
        });
      };
      this.svc.onConnectionState(this.connCb);
    }
    return (): void => {
      this.connObservers.delete(observer);
      if (this.connObservers.size === 0 && this.connCb !== null) {
        this.svc.removeConnectionListener(this.connCb);
        this.connCb = null;
      }
    };
  }

  // ── 内部 ──

  private onAuthStateChanged(state: TDAuthState, data?: TdRawEvent): void {
    this.currentDto = {
      state: state,
      data: data,
    };
    this.observers.forEach((cb: AuthStateObserver): void => {
      try {
        cb(this.currentDto);
      } catch (e) {
        L.warn('auth observer 回调异常: %{public}s', String(e));
      }
    });
  }
}

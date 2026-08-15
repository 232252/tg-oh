/**
 * SessionStore —— 授权/连接状态真源 (契约 docs/HARMONYOS-UI-REFERENCE.md §1.2)。
 *
 * 登录页与连接条只读本 store 的授权阶段与连接状态, 不再各自订阅服务层回调写 @Local 镜像:
 *   - authState:        TDLib 授权阶段 (WaitPhoneNumber / WaitCode / WaitPassword /
 *                       WaitOtherDeviceConfirmation / WaitRegistration, 见 TDAuthState);
 *   - connectionState:  TDLib 连接状态 ('empty'|'waiting'|'connecting'|'updating'|'ready');
 *   - authCodeType:     WaitCode 附带 code_info.type 的 '@type' ('authenticationCodeTypeSms' 等),
 *                       UI 据此本地化验证码类型提示;
 *   - qrLink:           WaitOtherDeviceConfirmation 附带 link (二维码字符串)。
 *
 * 写侧: 本 store 构造时向 AuthFacade 订阅一次 (服务层持久订阅, 契约 §6.1 #14),
 * 只把 AuthStateDto 消化成 UI 可渲染的标量 (@Trace), 不透传 TdRawEvent
 * (契约 §7: 嵌套 TDLib 原始对象不准直接进 store)。
 * 切号 / 登出: reset() 清字段、不重订阅 (契约 §1.2 的 reset 语义); 后续 update 事件经订阅自然回流。
 * 取舍: §1.2 目标态对登出写的是 dispose(), 本 store 为进程级单例、订阅一次贯穿生命周期,
 * 登出不退订 —— 退订后重登的 updateAuthorizationState 事件无法自然回流 (Session.logout
 * reset 调用处同款注释); dispose() 目标态未采纳, 消费方仅调 reset()。
 */
import { AuthFacade, AuthStateDto } from '../service/AuthFacade';
import { TDAuthState } from '../network/TDLibClient';

@ObservedV2
export class SessionStore {
  private static instance: SessionStore;

  /** 授权阶段 (TDAuthState 枚举, 登录页步骤卡的驱动源) */
  @Trace authState: TDAuthState = TDAuthState.None;
  /** 连接状态 ('empty'|'waiting'|'connecting'|'updating'|'ready', 连接条文案驱动) */
  @Trace connectionState: string = 'empty';
  /** WaitCode 附带验证码类型 '@type' (非 WaitCode 态为 '') */
  @Trace authCodeType: string = '';
  /** WaitOtherDeviceConfirmation 附带二维码 link (非该态为 '') */
  @Trace qrLink: string = '';

  private constructor() {
    const facade: AuthFacade = AuthFacade.get();
    // 订阅一次, 进程生命周期内保持 (observeAuthState 注册即回调当前值, 初始同步无需另取;
    // observeConnectionState 经 svc.onConnectionState 注册即回调链同样立即回调当前连接态 —
    // 本 store 为唯一 AuthFacade 订阅方, 构造时即完成初始同步; 'empty' 仅为同步前兜底默认)
    facade.observeAuthState((dto: AuthStateDto): void => {
      this.onAuthDto(dto);
    });
    facade.observeConnectionState((s: string): void => {
      this.connectionState = s;
    });
  }

  static getInstance(): SessionStore {
    if (!SessionStore.instance) {
      SessionStore.instance = new SessionStore();
    }
    return SessionStore.instance;
  }

  /** 切号 / 登出: 清内容, 不重订阅 (契约 §1.2); 订阅在构造时建立, 持续到进程结束 */
  reset(): void {
    this.authState = TDAuthState.None;
    this.connectionState = 'empty';
    this.authCodeType = '';
    this.qrLink = '';
  }

  /** 授权状态 DTO → 标量 (消化 raw 附带数据, 不把 TdRawEvent 存进 store, 契约 §7) */
  private onAuthDto(dto: AuthStateDto): void {
    this.authState = dto.state;
    const data: Record<string, Object> | undefined = dto.data;
    if (dto.state === TDAuthState.WaitCode) {
      const codeInfo = data ? (data['code_info'] as Record<string, Object> | undefined) : undefined;
      const codeType = codeInfo ? (codeInfo['type'] as Record<string, Object> | undefined) : undefined;
      const t = codeType ? (codeType['@type'] as string) : '';
      this.authCodeType = t !== undefined ? t : '';
    } else {
      this.authCodeType = '';
    }
    if (dto.state === TDAuthState.WaitOtherDeviceConfirmation) {
      const link = data ? (data['link'] as string) : '';
      this.qrLink = link !== undefined ? link : '';
    } else {
      this.qrLink = '';
    }
  }
}

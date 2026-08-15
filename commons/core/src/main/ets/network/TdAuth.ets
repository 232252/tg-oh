/**
 * TdAuth — 授权/账号安全域操作 (R61 §4.3 从 TDLibService 拆出)
 * 纯 send 包装 (无跨域依赖); TDLibService 组合委托, 方法签名不变, 调用点零改动。
 */

/** TDLib 请求发送函数 (与 TDLibService.send 同签名) */
export type TdAuthSendFn = (method: string, params: Record<string, Object | null>, timeoutMs?: number) => Promise<Record<string, Object>>;

export class TdAuth {
  private sendFn: TdAuthSendFn;

  constructor(sendFn: TdAuthSendFn) {
    this.sendFn = sendFn;
  }

  /** F64 (B02-1): 同意服务条款 (acceptTermsOfService, td_api.tl:15944)。 (R61 域拆分迁入) */
  async acceptTermsOfService(termsOfServiceId: string): Promise<void> {
    await this.sendFn('acceptTermsOfService', { 'terms_of_service_id': termsOfServiceId });
  }
  
  /** 登出: 通知服务器撤销授权 (logOut 会清空本地数据库授权)。
   *  只作用于当前活跃账号; 登出成功后该客户端进入 Closed, 账号可移除。
   *  离线时 logOut 可能失败, 回退 close + 删库 (见 clearAccountData)。 */

  /** 取消恢复邮箱验证码确认 (cancelRecoveryEmailAddressVerification, tl:11343; (R61 域拆分迁入) */
  async cancelRecoveryEmailAddressVerification(): Promise<void> {
    await this.sendFn('cancelRecoveryEmailAddressVerification', {});
  }
  
  /** 获取自定义 emoji 贴纸 (getCustomEmojiStickers, td_api.h:49075, 字段 custom_emoji_ids int64 数组;
   *  域2c #15)。V166: 委托 TDLibSticker 域类 */

  /** 确认恢复邮箱验证码 (checkRecoveryEmailAddressCode, tl:checkRecoveryEmailAddressCode; 域4 #22 多步流程) (R61 域拆分迁入) */
  async checkRecoveryEmailAddressCode(code: string): Promise<void> {
    await this.sendFn('checkRecoveryEmailAddressCode', { 'code': code });
  }
  
  /** 取消恢复邮箱验证码确认 (cancelRecoveryEmailAddressVerification, tl:11343;
   *  清服务端未确认邮箱, 对齐 MTProto account.cancelPasswordEmail; 面板"取消确认"流程用) */

  /** 获取活跃会话列表 (getActiveSessions)。 (R61 域拆分迁入) */
  async getActiveSessions(): Promise<Record<string, Object>> {
    return await this.sendFn('getActiveSessions', {});
  }
  
  /** 终止指定会话 (terminateSession)。session_id 为 int64, TDLib JSON 可能以字符串下发, 故原样回传。 */

  /** R53 Y02b: 银行卡信息查询 (getBankCardInfo → bankCardInfo{title, actions:[{text,url}]}, (R61 域拆分迁入) */
  async getBankCardInfo(cardNumber: string): Promise<Record<string, Object>> {
    return await this.sendFn('getBankCardInfo', { 'bank_card_number': cardNumber });
  }
  
  /** 添加/编辑联系人 (addContact, td_api.tl:14309-14312)。
   *  载荷核对 td_api.h:41476: addContact(user_id, contact:importedContact, share_phone_number)。
   *  TDLib 无独立 editContact 方法 — 编辑（改名/改手机号/分享手机号）=
   *  对同一 user_id 重调 addContact，contact 载荷整体替换（官方注释 "The contact to add or edit"）。
   *  contact 为 importedContact (td_api.h:11828: phone_number/first_name/last_name/note)，
   *  非 contact 类型 — 旧 `'@type':'contact'` + 缺失顶层 user_id 的载荷修正；
   *  phone_number 可空（未知时省略）；share_phone_number=true 向对方共享本人手机号
   *  （PC「对方可见我的手机号」选项；判断依据 userFullInfo.need_phone_number_privacy_exception）。 */

  /** R31 23-4: 获取 LoginUrl 按钮信息 (getLoginUrlInfo, tl:12790-12794)。 (R61 域拆分迁入) */
  async getLoginUrlInfo(chatId: number, messageId: number, buttonId: number): Promise<Record<string, Object>> {
    return await this.sendFn('getLoginUrlInfo', {
      'chat_id': chatId,
      'message_id': messageId,
      'button_id': buttonId,
    });
  }
  /** V167: 委托 TDLibChatOps 域类 (network/TDLibChatOps.ets) — 设置会话草稿 (setChatDraftMessage, 空文本=清除草稿) */

  /** 两步验证状态 (getPasswordState, tl:11302; has_password 标记是否已开启) (R61 域拆分迁入) */
  async getPasswordState(): Promise<Record<string, Object>> {
    return await this.sendFn('getPasswordState', {});
  }
  /** V167: 委托 TDLibChatOps 域类 (network/TDLibChatOps.ets) — 转让群/频道所有权 (transferChatOwnership, tl:13413; 仅群主, 不可转给 bot/已删除用户)。 */

  /** R53 Y02b: 手机号反查用户 (searchUserByPhoneNumber, td_api.tl:14379; phone_number 数字串, (R61 域拆分迁入) */
  async searchUserByPhoneNumber(phoneNumber: string, onlyLocal: boolean = false,
    timeoutMs: number = 5000): Promise<Record<string, Object>> {
    // TDLib JSON 缺省 Bool 解析为 false (from_json Null→OK), 显式传值防行为漂移
    return await this.sendFn('searchUserByPhoneNumber', { 'phone_number': phoneNumber, 'only_local': onlyLocal }, timeoutMs);
  }
  
  /** R53 Y02b: 银行卡信息查询 (getBankCardInfo → bankCardInfo{title, actions:[{text,url}]},
   *  td_api.tl:4542/15646)。TGEntityActions.queryBankCard 消费, 原直发 send 收敛。 */

  /** 会话有效期 (setInactiveSessionTtl, td_api.tl:14924 / td_api.h:60633; 单位天)。 (R61 域拆分迁入) */
  async setInactiveSessionTtl(days: number): Promise<void> {
    await this.sendFn('setInactiveSessionTtl', { 'inactive_session_ttl_days': days });
  }
  
  /** 设置个人头像 (setProfilePhoto, td_api.tl:14607 / td_api.h:61334; is_public 必填,
   *  false=头像不设公开语义)。
   *  EditProfilePanel.uploadAvatar 收敛点 (Y02a; R49 F84 删除的旧封装带 is_public 补回)。 */

  /** 设置/修改两步验证密码 (setPassword)。oldPwd 首次设置时传空串; newPwd 空串=关闭。 (R61 域拆分迁入) */
  async setPassword(oldPwd: string, newPwd: string, hint: string): Promise<void> {
    await this.sendFn('setPassword', {
      'old_password': oldPwd,
      'new_password': newPwd,
      'new_hint': hint,
      'set_recovery_email_address': false,
    });
  }
  
  // ==================== 阶段 F3: 转让所有权 (tl:13413/11302) ====================
  
  /** 两步验证状态 (getPasswordState, tl:11302; has_password 标记是否已开启) */

  /** setRecoveryEmailAddress (R61 域拆分迁入) */
  async setRecoveryEmailAddress(password: string, email: string): Promise<void> {
    await this.sendFn('setRecoveryEmailAddress', {
      'password': password,
      'new_recovery_email_address': email
    });
  }
  
  /** 确认恢复邮箱验证码 (checkRecoveryEmailAddressCode, tl:checkRecoveryEmailAddressCode; 域4 #22 多步流程) */

  /** R31-21-5: 向互相关注联系人共享本人手机号 (sharePhoneNumber, td_api.tl:14381-14383)。 (R61 域拆分迁入) */
  async sharePhoneNumber(userId: number): Promise<Record<string, Object>> {
    return await this.sendFn('sharePhoneNumber', { 'user_id': userId });
  }
  
  /** 读取用户备注 (getUserFullInfo → userFullInfo.note.formattedText, td_api.h:40013; 无备注 → '')。
   *  userFullInfo.note 映射与 bio 同型 (formattedText), 取 .text — 消费方 UserProfilePanel.loadProfileNote */

  /** 终止其他所有会话 (terminateAllOtherSessions), 保留当前设备。 (R61 域拆分迁入) */
  async terminateAllOtherSessions(): Promise<void> {
    await this.sendFn('terminateAllOtherSessions', {});
  }
  
  // ==================== 壁纸 (V126, tdesktop 壁纸库/设置) ====================
  
  /** 获取已安装壁纸列表 (getInstalledBackgrounds, tl:15352) */

  /** 终止指定会话 (terminateSession)。session_id 为 int64, TDLib JSON 可能以字符串下发, 故原样回传。 (R61 域拆分迁入) */
  async terminateSession(sessionId: string): Promise<void> {
    await this.sendFn('terminateSession', { 'session_id': sessionId });
  }
  
  /** L2: 设置账号自动删除时长 (setAccountTtl)。
   *  days: 账号不活跃多少天后自动删除 (Telegram 服务器端策略)。常用: 30/90/180/365。 */

}
/**
 * TdFile — 文件域操作 (R61 §4.3 从 TDLibService 拆出)
 * 纯 send 包装 (无跨域依赖); TDLibService 组合委托, 方法签名不变, 调用点零改动。
 */

/** TDLib 请求发送函数 (与 TDLibService.send 同签名) */
export type TdFileSendFn = (method: string, params: Record<string, Object | null>, timeoutMs?: number) => Promise<Record<string, Object>>;

export class TdFile {
  private sendFn: TdFileSendFn;

  constructor(sendFn: TdFileSendFn) {
    this.sendFn = sendFn;
  }

  /** 取消文件下载 (MediaStore.cancel/pause 用) (R61 域拆分迁入) */
  async cancelDownloadFile(fileId: number, onlyIfPending: boolean = false): Promise<void> {
    await this.sendFn('cancelDownloadFile', {
      'file_id': fileId,
      'only_if_pending': onlyIfPending,
    });
  }
  
  /** R49 F14: 删除文件本地缓存 (取消下载真终止, 清除部分数据) */

  /** R53 Y02b: 取消预上传 (cancelPreliminaryUploadFile, td_api.tl:13804, 仅对 preliminaryUploadFile (R61 域拆分迁入) */
  async cancelPreliminaryUploadFile(fileId: number): Promise<void> {
    await this.sendFn('cancelPreliminaryUploadFile', { 'file_id': fileId });
  }
  
  /** kind → TDLib FileType 枚举 (@type 值见 td_api.tl:9599-9672; fileTypeVoiceNote 等)。
   *  R61: 公开 — TDLibService.preliminaryUploadFile (非纯 send, 留门面层) 复用本映射 */
  prelimFileType(kind: string): Record<string, Object> {
    if (kind === 'photo') return { '@type': 'fileTypePhoto' };
    if (kind === 'video') return { '@type': 'fileTypeVideo' };
    if (kind === 'audio') return { '@type': 'fileTypeAudio' };
    if (kind === 'voice') return { '@type': 'fileTypeVoiceNote' };
    return { '@type': 'fileTypeDocument' };
  }
  
  /** 投票 (阶段B.7: setPollAnswer, optionIds 为选项索引数组, 空数组=取消投票) */

  /** R49 F14: 删除文件本地缓存 (取消下载真终止, 清除部分数据) (R61 域拆分迁入) */
  async deleteFile(fileId: number): Promise<void> {
    await this.sendFn('deleteFile', { 'file_id': fileId });
  }
  
  /** 获取文件当前状态 (含 local.path / is_downloading_completed) */

  /** R54 D1: offset/limit 透传 (流式窗口分段拉取; 默认 0/0 = 全量下载, 行为不变) (R61 域拆分迁入) */
  async downloadFile(fileId: number, priority: number = 1, offset: number = 0, limit: number = 0): Promise<Record<string, Object>> {
    return await this.sendFn('downloadFile', {
      'file_id': fileId,
      'priority': priority,
      'offset': offset,
      'limit': limit,
      'synchronous': false,
    });
  }
  
  /** 取消文件下载 (MediaStore.cancel/pause 用) */

  /** 获取文件当前状态 (含 local.path / is_downloading_completed) (R61 域拆分迁入) */
  async getFile(fileId: number): Promise<Record<string, Object>> {
    return await this.sendFn('getFile', { 'file_id': fileId });
  }
  
  /** R21-35a: 地图缩略图 (getMapThumbnailFile 服务端出图, 返回 file 对象,
   *  再 downloadFile(file.id) 取 local.path; zoom 0-20, scale 1-3, chat_id 0=未知) */

  /** R21-35a: 地图缩略图 (getMapThumbnailFile 服务端出图, 返回 file 对象, (R61 域拆分迁入) */
  async getMapThumbnailFile(latitude: number, longitude: number, zoom: number = 16,
    width: number = 320, height: number = 180, scale: number = 2,
    chatId: number = 0): Promise<Record<string, Object>> {
    const location: Record<string, Object> = {
      '@type': 'location',
      'latitude': latitude,
      'longitude': longitude,
      'horizontal_accuracy': 0,
    };
    return await this.sendFn('getMapThumbnailFile', {
      'location': location,
      'zoom': zoom,
      'width': width,
      'height': height,
      'scale': scale,
      'chat_id': chatId,
    });
  }
  
  // ==================== 存储优化 (对应 tdesktop settings_local_storage clearCache) ====================
  
  /** 查询缓存总大小 (getStorageStatisticsFast, 轻量; 返回 storageStatisticsFast:
   *  files_size/file_count/database_size/language_pack_database_size/log_size) */

  /** V191: 用户头像照片列表 (getUserProfilePhotos, tl:14390; 视频头像取 small_animation) (R61 域拆分迁入) */
  async getUserProfilePhotos(userId: number, offset: number = 0, limit: number = 1): Promise<Record<string, Object>> {
    return await this.sendFn('getUserProfilePhotos', { 'user_id': userId, 'offset': offset, 'limit': limit });
  }
  
  /** V116: 获取用户完整信息 (含 bio/group_in_common_count, 供 InfoPanel 展示) */

}
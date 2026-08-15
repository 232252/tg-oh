/**
 * RawPlayerFactory — AVPlayer 创建唯一出口 (R64-V3)
 *
 * R64-V3: AVPlayer 创建出口留 core (通知音/故事/预处理等非播放器用户); 播放引擎侧经 @tgoh/core 复用。
 * 迁移来源: commons/video/src/main/ets/sink/RawPlayer.ets (createRawPlayer 实现逐字迁回)。
 * 背景: @tgoh/video 依赖 @tgoh/core (合法方向); 反之 core 禁止 import @tgoh/video —
 * 播放引擎的 AVPlayer 创建出口由此留守 core (sink/RawPlayer.ets 的 AvPlayerSink.createRawPlayer
 * 委托本工厂, 调用方无感); core 内非播放器用户 (MediaPreprocess/StoryPlayerSink/AudioSession/
 * Notifier) 直引本工厂, 不再经 AvPlayerSink。
 * REFERENCE §4.2 ④ 单例: AVPlayer 创建唯一出口 — UI 层禁止直接 media.createAVPlayer()。
 */
import { media } from '@kit.MediaKit';

/**
 * 创建裸 AVPlayer 实例 (供需要 fdSrc / 实例池预加载等自定义状态机的高级场景, 如故事轮播)。
 * 返回的实例由调用方自行管理事件 / prepare / release; AvPlayerSink 不接管其生命周期。
 * REFERENCE §4.2 ④ 单例: AVPlayer 创建唯一出口 — UI 层禁止直接 media.createAVPlayer()。
 */
export async function createRawPlayer(): Promise<media.AVPlayer> {
  return await media.createAVPlayer();
}

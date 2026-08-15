// =============================================================================
// rlottie NAPI 桥 (librlottie.so) — TGS 动画贴纸渲染引擎
//   ArkTS: import lottie from 'librlottie.so'
//   loadFromPath(path) -> handle (TGS 文件 → gzip 解压 → rlottie loadFromData)
//   getInfo(handle)    -> { frameCount, frameRate, width, height }
//   renderFrame(handle, frameNo, outW, outH, outBuffer?) -> ArrayBuffer (RGBA8888)
//     第 5 参 outBuffer 可选 (向后兼容): 传入可复用 ArrayBuffer 时直接在其上渲染并返回原引用,
//     免去每帧分配 + memcpy (R53 P2, 见 RenderFrame); 未传/容量不足回落原分配路径
//   release(handle)
// 对齐 Android: Java 侧解 gzip 后 loadFromData (rlottie 本身不收 gzip)
// 输出格式: rlottie 渲染为 ARGB32 premultiplied, 此处转 straight-alpha RGBA8888,
//           避免 PixelMap 半透明边缘偏色。
// =============================================================================
#include <napi/native_api.h>
#include <cstdint>
#include <cstring>
#include <map>
#include <memory>
#include <mutex>
#include <string>
#include <zlib.h>
#include "rlottie.h"

namespace {

// 句柄表: handle → Animation 实例 (防泄漏; 表持引用 + 调用方经 shared_ptr 借引用,
// 见 findAnimation 注释)
// 批次F: map 访问加锁 (NAPI 回调可能跨线程/多上下文并发), 防数据竞争
std::mutex g_anim_mutex;
std::map<int32_t, std::shared_ptr<rlottie::Animation>> g_animations;
int32_t g_next_handle = 1;

// 渲染尺寸上限 (批次F): 防恶意超大 outW/outH 撑爆内存 (贴纸渲染 ArkTS 侧已限 256, 这里兜底)
constexpr int32_t kMaxRenderDim = 2048;
// 解压后 JSON 大小上限 (TGS 正常 < 1MB, 恶意文件保护)
constexpr size_t kMaxTgsJsonBytes = 64 * 1024 * 1024;
// 句柄总数上限 (R53 P3-3/42-tdlib-upgrade.md:115): 防句柄表无界增长 — 正常路径 ArkTS
// release 已回收, 此为防御性兜底 (同 kMaxRenderDim/kMaxTgsJsonBytes 同级); 超限时
// 淘汰最旧句柄 (map 键自增, begin() 即最旧), 被淘汰句柄后续 renderFrame/getInfo 返回
// null, 消费方按失败帧跳过 (StickerAnimView.ets 判空), 不崩溃
constexpr size_t kMaxAnimations = 64;

// P2-2 (04-napi-cpp.md:74): 返回 shared_ptr 而非裸指针 — 调用方持引用期间 (GetInfo/
// RenderFrame 锁外渲染) 即使另一线程 Release 同一 handle (erase → 引用计数减一), 动画
// 对象仍存活至渲染完成, 消除 use-after-free。map 访问仍持锁, 指针生命周期移交 shared_ptr
// 管理 (表持一份引用, 在途调用方各持一份)。当前 ArkTS 消费端单线程串行调用无实际竞态,
// 此为 taskpool/Worker 化渲染 (REMAINING_GAPS 项 11 方向) 的前置加固。
std::shared_ptr<rlottie::Animation> findAnimation(int32_t handle) {
  std::lock_guard<std::mutex> lock(g_anim_mutex);
  auto it = g_animations.find(handle);
  if (it == g_animations.end()) {
    return nullptr;
  }
  return it->second;
}

// .tgs = gzip 压缩的 Lottie JSON, 用 zlib gzread 解压 (带上限保护)
std::string gunzipFile(const std::string &path) {
  gzFile f = gzopen(path.c_str(), "rb");
  if (f == nullptr) {
    return "";
  }
  std::string out;
  char buf[65536];
  int n = 0;
  while ((n = gzread(f, buf, sizeof(buf))) > 0) {
    if (out.size() + static_cast<size_t>(n) > kMaxTgsJsonBytes) {
      gzclose(f);
      return "";
    }
    out.append(buf, static_cast<size_t>(n));
  }
  gzclose(f);
  return out;
}

// ARGB32 premultiplied → straight-alpha RGBA8888 (原位转换)
// rlottie 输出 uint32 = 0xAARRGGBB (小端内存序: B,G,R,A); 逐像素先读整字再写回
// 同位置 4 字节 (读在写前完成, dst 前进不越出本像素, 无重叠), 可安全原地转换
void argbToRgbaInPlace(uint8_t *data, size_t pixelCount) {
  const uint32_t *src = reinterpret_cast<const uint32_t *>(data);
  uint8_t *dst = data;
  for (size_t i = 0; i < pixelCount; i++) {
    uint32_t px = src[i];
    uint8_t a = static_cast<uint8_t>((px >> 24) & 0xFF);
    uint8_t r = static_cast<uint8_t>((px >> 16) & 0xFF);
    uint8_t g = static_cast<uint8_t>((px >> 8) & 0xFF);
    uint8_t b = static_cast<uint8_t>(px & 0xFF);
    if (a != 0 && a != 255) {
      // un-premultiply
      r = static_cast<uint8_t>((r * 255) / a);
      g = static_cast<uint8_t>((g * 255) / a);
      b = static_cast<uint8_t>((b * 255) / a);
    }
    dst[0] = r;
    dst[1] = g;
    dst[2] = b;
    dst[3] = a;
    dst += 4;
  }
}

// ==================== NAPI 函数 ====================

napi_value LoadFromPath(napi_env env, napi_callback_info info) {
  napi_value ret = nullptr;
  napi_get_null(env, &ret);
  size_t argc = 1;
  napi_value args[1] = {nullptr};
  napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
  if (argc < 1) {
    return ret;
  }
  char path[4096] = {0};
  size_t pathLen = 0;
  if (napi_get_value_string_utf8(env, args[0], path, sizeof(path), &pathLen) != napi_ok) {
    return ret;
  }
  std::string json = gunzipFile(std::string(path));
  if (json.empty()) {
    return ret;
  }
  std::string key = std::string(path);  // 缓存键 = 文件路径
  auto anim = rlottie::Animation::loadFromData(std::move(json), key, nullptr);
  if (anim == nullptr) {
    return ret;
  }
  std::lock_guard<std::mutex> lock(g_anim_mutex);
  // 句柄表上限 (R53 P3-3): 超限淘汰最旧句柄, 见 kMaxAnimations 注释
  if (g_animations.size() >= kMaxAnimations) {
    g_animations.erase(g_animations.begin());
  }
  int32_t handle = g_next_handle++;
  g_animations.emplace(handle, std::shared_ptr<rlottie::Animation>(std::move(anim)));
  napi_create_int32(env, handle, &ret);
  return ret;
}

napi_value GetInfo(napi_env env, napi_callback_info info) {
  napi_value ret = nullptr;
  napi_get_null(env, &ret);
  size_t argc = 1;
  napi_value args[1] = {nullptr};
  napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
  if (argc < 1) {
    return ret;
  }
  int32_t handle = 0;
  napi_get_value_int32(env, args[0], &handle);
  auto anim = findAnimation(handle);
  if (anim == nullptr) {
    return ret;
  }
  napi_create_object(env, &ret);
  napi_value v = nullptr;
  napi_create_int32(env, static_cast<int32_t>(anim->totalFrame()), &v);
  napi_set_named_property(env, ret, "frameCount", v);
  napi_create_double(env, anim->frameRate(), &v);
  napi_set_named_property(env, ret, "frameRate", v);
  // P3-1 (04-napi-cpp.md:92): 契约补全 — 头注释声明 {frameCount, frameRate, width, height},
  // 原实现缺 width/height; rlottie Animation 无 width()/height() (那是 Surface 的),
  // 正确 API 为 size(width,height) (rlottie.h:295-300, 默认视口尺寸, 与渲染时传入的
  // outW/outH 无关); 消费方 StickerAnimView 仅用前两者, 补充后契约一致。
  size_t w = 0;
  size_t h = 0;
  anim->size(w, h);
  napi_create_int32(env, static_cast<int32_t>(w), &v);
  napi_set_named_property(env, ret, "width", v);
  napi_create_int32(env, static_cast<int32_t>(h), &v);
  napi_set_named_property(env, ret, "height", v);
  return ret;
}

napi_value RenderFrame(napi_env env, napi_callback_info info) {
  napi_value ret = nullptr;
  napi_get_null(env, &ret);
  size_t argc = 5;
  napi_value args[5] = {nullptr, nullptr, nullptr, nullptr, nullptr};
  napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
  if (argc < 4) {
    return ret;
  }
  int32_t handle = 0;
  int32_t frameNo = 0;
  int32_t outW = 0;
  int32_t outH = 0;
  // P2-1 (04-napi-cpp.md:71): 检查 napi_get_value_int32 返回值 — 参数非数字时调用失败
  // 且不写值 (handle/outW/outH 保持 0), 旧实现靠后续 handle=0 → findAnimation nullptr
  // 与 outW/outH <= 0 检查兜底 (行为安全但语义含糊); 显式检查失败即返回 null。
  if (napi_get_value_int32(env, args[0], &handle) != napi_ok ||
      napi_get_value_int32(env, args[1], &frameNo) != napi_ok ||
      napi_get_value_int32(env, args[2], &outW) != napi_ok ||
      napi_get_value_int32(env, args[3], &outH) != napi_ok) {
    return ret;
  }
  auto anim = findAnimation(handle);
  // 批次F: 尺寸上限 + 无效参数保护 (防撑爆内存)
  if (anim == nullptr || outW <= 0 || outH <= 0 || outW > kMaxRenderDim || outH > kMaxRenderDim) {
    return ret;
  }
  size_t frameCount = anim->totalFrame();
  if (frameCount <= 0) {
    return ret;
  }
  // 帧号越界回绕 (TGS 播放是循环的)
  int32_t f = frameNo % static_cast<int32_t>(frameCount);
  if (f < 0) {
    f += static_cast<int32_t>(frameCount);
  }
  size_t w = static_cast<size_t>(outW);
  size_t h = static_cast<size_t>(outH);
  // 乘法溢出保护 (w/h 已限 ≤ 2048, 2048*2048*4 = 16MB, 安全)
  size_t pixelCount = w * h;
  size_t byteCount = pixelCount * 4;

  // R53 P2 (47-perf-memory.md:92): 帧级分配优化 — 可选第 5 参 outBuffer (向后兼容):
  // 调用方传入可复用 ArrayBuffer 时, 直接在其上渲染 (rlottie 写 ARGB32 premultiplied,
  // 原位转 straight-alpha RGBA8888), 免去每帧 new uint8_t[] + napi_create_arraybuffer
  // + memcpy; 未传/非 ArrayBuffer/容量不足时回落原分配路径。消费方
  // (StickerAnimView.ets:200-214 帧循环) 后续跨文件轮接入复用 buffer。
  // napi_get_arraybuffer_info: 参数非 ArrayBuffer 时返回 napi_invalid_arg, 视作未传 outBuffer
  void *outData = nullptr;
  bool useOutBuffer = false;
  if (argc >= 5) {
    size_t outLen = 0;
    if (napi_get_arraybuffer_info(env, args[4], &outData, &outLen) == napi_ok &&
        outData != nullptr && outLen >= byteCount) {
      useOutBuffer = true;
    }
  }

  if (useOutBuffer) {
    memset(outData, 0, byteCount);
    // Surface 直接视 outBuffer 为 uint32_t 数组 (rlottie.h:135)
    rlottie::Surface surface(static_cast<uint32_t *>(outData), w, h, w * 4);
    bool result = false;
    anim->renderSync(static_cast<size_t>(f), surface, true, &result);
    if (!result) {
      return ret;
    }
    argbToRgbaInPlace(static_cast<uint8_t *>(outData), pixelCount);
    return args[4];
  }

  std::unique_ptr<uint32_t[]> buffer(new uint32_t[pixelCount]);
  memset(buffer.get(), 0, pixelCount * 4);
  rlottie::Surface surface(buffer.get(), w, h, w * 4);
  bool result = false;
  anim->renderSync(static_cast<size_t>(f), surface, true, &result);
  if (!result) {
    return ret;
  }
  // ARGB32 premultiplied → straight-alpha RGBA8888 (原位转换, 省去 rgba 中间数组)
  argbToRgbaInPlace(reinterpret_cast<uint8_t *>(buffer.get()), pixelCount);
  void *data = nullptr;
  napi_create_arraybuffer(env, byteCount, &data, &ret);
  if (data != nullptr) {
    memcpy(data, buffer.get(), byteCount);
  }
  return ret;
}

napi_value Release(napi_env env, napi_callback_info info) {
  size_t argc = 1;
  napi_value args[1] = {nullptr};
  napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
  int32_t handle = 0;
  if (argc >= 1) {
    napi_get_value_int32(env, args[0], &handle);
  }
  std::lock_guard<std::mutex> lock(g_anim_mutex);
  g_animations.erase(handle);
  napi_value ret = nullptr;
  napi_get_null(env, &ret);
  return ret;
}

napi_value Init(napi_env env, napi_value exports) {
  napi_property_descriptor desc[] = {
      {"loadFromPath", nullptr, LoadFromPath, nullptr, nullptr, nullptr, napi_default, nullptr},
      {"getInfo", nullptr, GetInfo, nullptr, nullptr, nullptr, napi_default, nullptr},
      {"renderFrame", nullptr, RenderFrame, nullptr, nullptr, nullptr, napi_default, nullptr},
      {"release", nullptr, Release, nullptr, nullptr, nullptr, napi_default, nullptr},
  };
  napi_define_properties(env, exports, sizeof(desc) / sizeof(desc[0]), desc);
  return exports;
}

napi_module lottieModule = {
    .nm_version = 1,
    .nm_flags = 0,
    .nm_filename = nullptr,
    .nm_register_func = Init,
    .nm_modname = "lottie",
    .nm_priv = nullptr,
    .reserved = {0},
};

}  // namespace

extern "C" __attribute__((constructor)) void RegisterLottieModule(void) {
  napi_module_register(&lottieModule);
}

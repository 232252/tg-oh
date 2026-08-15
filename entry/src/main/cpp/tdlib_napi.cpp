// TDLib NAPI 桥接层
// 将 TDLib (libtdjson) 的 C API 暴露给 ArkTS:
//   createClientId() -> number       创建客户端
//   send(clientId, json) -> void     发送请求 (JSON 字符串)
//   receive() -> string | null       取事件 (从 C++ 队列, 非阻塞)
//   execute(json) -> string          同步执行 (setLogVerbosityLevel 等)
//   stop() -> void                   停止事件收集线程 (join, Ability destroy 调用)
//   getDropCount() -> number         累计丢弃事件数 (队列溢出观测, P3-4)
//
// 线程模型: C++ 侧专用线程以 0.5s 超时调用 td_receive 收集事件到队列,
//           ArkTS 侧 setInterval 轮询 receive() 取事件, 避免阻塞 UI 线程。
// 注意: td_json_client.h 无 td_destroy_client_id, 关闭客户端通过
//       send(clientId, {"@type":"close"}) 完成。
// 批次F: 事件队列条数+字节双上限 (超限优先丢最旧 update 保 @extra 响应+告警);
//        线程创建加锁; stop() 置位+join (P2-1, 防两线程并发 td_receive)。
#include <napi/native_api.h>
#include <td/telegram/td_json_client.h>

#include <atomic>
#include <cstdio>
#include <deque>
#include <mutex>
#include <string>
#include <thread>

static std::mutex g_events_mutex;
static std::deque<std::string> g_events;
static std::atomic<bool> g_running{false};
static std::atomic<size_t> g_bytes{0};
static std::thread g_receive_thread;

// 事件队列上限 (批次F): 条数与总字节双上限, 防消息风暴撑爆内存
// 条数上限避免小事件堆积, 字节上限避免大事件 (照片/视频 updateFile) 堆积
static const size_t kMaxEvents = 20000;
static const size_t kMaxBytes = 64 * 1024 * 1024;  // 64MB
// 丢弃告警节流: 每 5000 条丢一次日志, 避免告警风暴
static std::atomic<uint32_t> g_drop_count{0};

// P3-1 (04-napi-cpp.md:80): "@extra" 响应判断收紧 — 仅当出现字段形态 "@extra":<数字>
// 才视为请求响应 (TDLibClient.ets:382 发送 "@extra":seq 数值, TDLib 原样回显)。
// JSON 字符串值内的引号必被转义 (文本内容显示为 \"@extra\" 而非 "@extra"),
// 裸 "@extra" 只可能出现在字段名位置 — 原裸 "\"@extra\"" 包含检查因此基本安全, 但
// 消息文本/文档内容出现未转义引号的畸形输入仍可能误判; 冒号+数字校验彻底排除该路径,
// 误判后果是丢弃策略改丢其他 update (原应丢的事件被保活)。
static bool isResponseEvent(const std::string &event) {
  size_t pos = event.find("\"@extra\":");
  if (pos == std::string::npos) {
    return false;
  }
  pos += 9;  // "\"@extra\":" 长度
  // 兼容冒号后空白 (非本客户端产出, 防御性; 正常为 "@extra":123 紧凑形态)
  while (pos < event.size() && (event[pos] == ' ' || event[pos] == '\t')) {
    pos++;
  }
  return pos < event.size() && event[pos] >= '0' && event[pos] <= '9';
}

// TDLib 事件收集线程
static void receive_loop() {
  while (g_running.load()) {
    const char *result = td_receive(0.5);
    if (result != nullptr) {
      std::lock_guard<std::mutex> lock(g_events_mutex);
      std::string event(result);
      // 双上限: 超限丢事件并告警 (事件被丢弃 = 更新丢失, 数据层靠重连/重拉兜底)
      // P2 修复 (蜂群 J50 H8): 优先丢弃不带 @extra 的 update 事件, 保带 @extra 的
      // 请求响应 (getChatHistory/getChat 等) 不丢 — 丢响应 = 请求 15s/30s 超时 =
      // 会话加载失败; 丢 update 只影响实时增量 (可重拉兜底)。响应判断见 isResponseEvent
      // (P3-1: 按 "@extra":<数字> 字段形态匹配, 防正文含 "@extra" 字样的 update 误判保活)。
      while ((g_events.size() >= kMaxEvents || g_bytes.load() + event.size() > kMaxBytes) &&
             !g_events.empty()) {
        // P2-5 (04-napi-cpp.md:86): 从队头(最旧)向后找第一个不带 @extra 的 update 丢弃 —
        // 旧状态多已被后续增量覆盖, 保最新事件窗口; 原实现从队尾找 = 丢最新 update,
        // 与"丢旧的更安全"注释矛盾, 且风暴期队列滞留过期事件、UI 持续消费落后。
        // 队头丢弃后新事件入队, 队列始终持有最近事件 (丢旧 update 更合理)。
        size_t dropIdx = 0;  // 兜底: 全为 @extra 响应时丢最老 (总比撑爆内存好)
        for (size_t i = 0; i < g_events.size(); i++) {
          if (!isResponseEvent(g_events[i])) {
            dropIdx = i;
            break;
          }
        }
        g_bytes.fetch_sub(g_events[dropIdx].size());
        g_events.erase(g_events.begin() + static_cast<std::ptrdiff_t>(dropIdx));
        uint32_t drops = g_drop_count.fetch_add(1) + 1;
        if (drops % 5000 == 1) {
          fprintf(stderr, "[tdlib_napi] event queue overflow, dropped=%u queue=%zu bytes=%zu\n",
                  drops, g_events.size(), g_bytes.load());
        }
      }
      g_bytes.fetch_add(event.size());
      g_events.push_back(std::move(event));
    }
  }
}

static std::mutex g_thread_mutex;

// P2-1 (04-napi-cpp.md:70): 线程句柄不再 detach, stop() 可 join;
// 进程异常退出 (未走 destroy) 时静态析构兜底 detach, 防 joinable 线程对象
// 析构触发 std::terminate (正常路径 stop() 已 join; 兜底仅防御性, 行为同旧 detach)
static struct ReceiveThreadGuard {
  ~ReceiveThreadGuard() {
    if (g_receive_thread.joinable()) {
      g_receive_thread.detach();
    }
  }
} g_receive_thread_guard;

static void ensure_thread() {
  // 批次F: 加锁防并发创建重复线程 (check-then-act 竞态);
  // 与 stop() 共用同一把锁 — 保证"旧线程已 join 退出"后才可能创建新线程
  std::lock_guard<std::mutex> lock(g_thread_mutex);
  if (!g_running.load()) {
    g_running.store(true);
    g_receive_thread = std::thread(receive_loop);
  }
}

// td_create_client_id
static napi_value CreateClientId(napi_env env, napi_callback_info info) {
  ensure_thread();
  int id = td_create_client_id();
  napi_value result;
  napi_create_int32(env, id, &result);
  return result;
}

// td_send(client_id, json)
// R61 (设计文档 §4.1): 参数错误必须抛 JS 异常 — 旧实现静默 return nullptr 导致请求
// 未发出而调用方只能等 15s 超时兜底 (错误被掩盖); argc<2 时还会把空 JSON 发给 td_send。
static napi_value Send(napi_env env, napi_callback_info info) {
  size_t argc = 2;
  napi_value args[2];
  napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);

  if (argc < 2) {
    napi_throw_type_error(env, nullptr, "tdlib.send: expected (clientId: number, json: string)");
    return nullptr;
  }

  int32_t client_id = 0;
  if (napi_get_value_int32(env, args[0], &client_id) != napi_ok) {
    napi_throw_type_error(env, nullptr, "tdlib.send: clientId must be a number");
    return nullptr;
  }

  size_t len = 0;
  if (napi_get_value_string_utf8(env, args[1], nullptr, 0, &len) != napi_ok) {
    napi_throw_type_error(env, nullptr, "tdlib.send: json must be a string");
    return nullptr;
  }
  if (len == 0) {
    napi_throw_type_error(env, nullptr, "tdlib.send: json must not be empty");
    return nullptr;
  }

  std::string json;
  // P2-2 (04-napi-cpp.md:74): 双调用模式必须先 resize(len+1) 再以 bufsize=len+1 写入 —
  // 原 resize(len) 后容量仅保证 ≥len, 写 len+1 字节 (含 NUL) 越界 1 字节 (UB);
  // 第二次调用写入 NUL 后 resize(len) 收紧, c_str() 仍以 NUL 结尾 (全链路必经路径)。
  json.resize(len + 1);
  napi_get_value_string_utf8(env, args[1], &json[0], len + 1, &len);
  json.resize(len);

  td_send(static_cast<int>(client_id), json.c_str());
  return nullptr;
}

// td_receive 非阻塞取事件 (从 C++ 队列)
static napi_value Receive(napi_env env, napi_callback_info info) {
  std::string event;
  {
    std::lock_guard<std::mutex> lock(g_events_mutex);
    if (!g_events.empty()) {
      event = std::move(g_events.front());
      g_events.pop_front();
      // P1-1 (04-napi-cpp.md:64): 弹出时同步减记账 — 旧实现 g_bytes 只增不减
      // (入队加/丢弃减/弹出不减), 记账值恒等于累计入队字节, 累计超 64MB (平均
      // 2KB/条 ≈ 3.3 万条, 消息密集数小时即达) 后 g_bytes + event.size() > kMaxBytes
      // 恒真 → 每条新事件入队即触发丢弃循环: update 全丢 (UI 增量不刷新) + 响应误丢
      // (15s/30s 超时 → 会话加载失败)。与 stop() 的 g_bytes.store(0) 语义一致:
      // 记账值 = 队列实际字节数。锁内执行与入队/丢弃路径串行, 无原子性窗口。
      g_bytes.fetch_sub(event.size());
    }
  }

  napi_value result;
  if (!event.empty()) {
    napi_create_string_utf8(env, event.c_str(), event.size(), &result);
  } else {
    napi_get_null(env, &result);
  }
  return result;
}

// td_execute(json) 同步执行
static napi_value Execute(const char *(*func)(const char *), napi_env env, napi_callback_info info) {
  size_t argc = 1;
  napi_value args[1];
  napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);

  std::string json;
  if (argc >= 1) {
    size_t len = 0;
    napi_get_value_string_utf8(env, args[0], nullptr, 0, &len);
    // P2-2 (04-napi-cpp.md:74): 同 Send — resize(len+1) 供 NUL 终止符, 修 1 字节越界写
    json.resize(len + 1);
    napi_get_value_string_utf8(env, args[0], &json[0], len + 1, &len);
    json.resize(len);
  }

  const char *result = func(json.c_str());
  napi_value ret;
  if (result != nullptr) {
    napi_create_string_utf8(env, result, NAPI_AUTO_LENGTH, &ret);
  } else {
    napi_get_null(env, &ret);
  }
  return ret;
}

static napi_value Execute(napi_env env, napi_callback_info info) {
  return Execute(td_execute, env, info);
}

// stop(): 停止事件收集线程 (批次F, Ability destroy 时调用, 防 detached 线程泄漏)
// P2-1: join 化 — 置 g_running=false 后旧线程在最多 0.5s (td_receive 超时) 内退出,
// join 等待其真正退出, 消除 quick destroy→init 循环下"两线程并发调 td_receive"窗口
// (td_json_client.h:30/72 单线程契约); 全程持 g_thread_mutex 与 ensure_thread 串行。
static napi_value Stop(napi_env env, napi_callback_info info) {
  {
    std::lock_guard<std::mutex> lock(g_thread_mutex);
    g_running.store(false);
    if (g_receive_thread.joinable()) {
      g_receive_thread.join();
    }
  }
  // 清空残留事件
  std::lock_guard<std::mutex> lock(g_events_mutex);
  g_events.clear();
  g_bytes.store(0);
  napi_value ret = nullptr;
  napi_get_null(env, &ret);
  return ret;
}

// getDropCount(): 累计丢弃事件数 (队列溢出观测, P3-4 — 04-napi-cpp.md:95)。
// 计数只增不重置 (stop 不归零, 便于 ArkTS 侧按变化量记日志)。
static napi_value GetDropCount(napi_env env, napi_callback_info info) {
  napi_value result;
  napi_create_uint32(env, g_drop_count.load(), &result);
  return result;
}

static napi_value Init(napi_env env, napi_value exports) {
  napi_property_descriptor desc[] = {
      {"createClientId", nullptr, CreateClientId, nullptr, nullptr, nullptr, napi_default, nullptr},
      {"send", nullptr, Send, nullptr, nullptr, nullptr, napi_default, nullptr},
      {"receive", nullptr, Receive, nullptr, nullptr, nullptr, napi_default, nullptr},
      {"execute", nullptr, Execute, nullptr, nullptr, nullptr, napi_default, nullptr},
      {"stop", nullptr, Stop, nullptr, nullptr, nullptr, napi_default, nullptr},
      {"getDropCount", nullptr, GetDropCount, nullptr, nullptr, nullptr, napi_default, nullptr},
  };
  napi_define_properties(env, exports, sizeof(desc) / sizeof(desc[0]), desc);
  return exports;
}

static napi_module tdlibModule = {
    .nm_version = 1,
    .nm_flags = 0,
    .nm_filename = nullptr,
    .nm_register_func = Init,
    .nm_modname = "tdlib",
    .nm_priv = nullptr,
    .reserved = {0},
};

extern "C" __attribute__((constructor)) void RegisterTdlibModule(void) {
  napi_module_register(&tdlibModule);
}

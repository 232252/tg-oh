cmake_minimum_required(VERSION 3.16)
project(tg_native)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_C_STANDARD 11)

# ==============================================================================
# 精简 native 清单 (2026-08-03 清理):
#   tgcrypto/tgvoip/tgmedia 已删除 (D4/D5/D7 决策: TDLib 内置加密, VoIP 换 tgcalls,
#   媒体解码走 ArkTS AVCodec Kit)。本文件只保留生产链路:
#   tdlib  - TDLib NAPI 桥 (唯一数据引擎, ArkTS import 'libtdlib.so')
#   lottie - rlottie 贴纸引擎桥 (TGS 动画, ArkTS import 'liblottie.so')
# 预编译依赖 (libtdjson.so/librlottie.so) 位于 entry/libs/<abi>/,
# 由 tools_migrate/tdlib-build/*.sh 手工脚本产出 (arm64 真机 + x86_64 模拟器)。
# ==============================================================================

# 按构建目录选择 ABI (CMAKE_BINARY_DIR 由 hvigor 定为 .cxx/.../<abi>, 最可靠;
# hvigor 传给 x86_64 构建的 OHOS_ARCH 变量有 bug 恒为 arm64-v8a, 不可信)
if(CMAKE_BINARY_DIR MATCHES "x86_64")
  set(TG_ABI_DIR "x86_64")
else()
  set(TG_ABI_DIR "arm64-v8a")
endif()

# TDLib NAPI 模块 (libtdlib.so)
add_library(tdlib SHARED tdlib_napi.cpp)
target_link_libraries(tdlib
    ${CMAKE_CURRENT_SOURCE_DIR}/../../../libs/${TG_ABI_DIR}/libtdjson.so
    libace_napi.z.so
)
target_include_directories(tdlib PRIVATE
    ${CMAKE_CURRENT_SOURCE_DIR}/../../../../../    # 仓库根
    ${CMAKE_CURRENT_SOURCE_DIR}/../../../../../td  # td 子模块根 (td/telegram/td_json_client.h)
    ${CMAKE_CURRENT_SOURCE_DIR}/generated          # 生成头文件 (tdjson_export.h, 内容固定随仓库)
)

# rlottie 贴纸引擎 NAPI 模块 (liblottie.so)
# 头文件来自 Telegram Android 仓库 (Telegram/TMessagesProj/jni/rlottie/inc)
# P3-2 (04-napi-cpp.md:93): 与 tdlib 同款 ${TG_ABI_DIR}, 修 x86_64 手动 CMake 构建链接错架构
add_library(lottie SHARED lottie_napi.cpp)
target_link_libraries(lottie
    ${CMAKE_CURRENT_SOURCE_DIR}/../../../libs/${TG_ABI_DIR}/librlottie.so
    z
    libace_napi.z.so
)
target_include_directories(lottie PRIVATE
    ${CMAKE_CURRENT_SOURCE_DIR}/../../../../../Telegram/TMessagesProj/jni/rlottie/inc
)

# HarmonyOS NDK CMake 工具链文件
set(CMAKE_SYSTEM_NAME OHOS)
set(CMAKE_SYSTEM_PROCESSOR aarch64)

# HarmonyOS NDK 路径解析 (可移植, 不硬编码本地路径)
# 优先级: -DOHOS_NDK=<path> > 环境变量 OHOS_NDK_HOME > 环境变量 DEVECO_SDK_HOME/<ver>/native
if(NOT DEFINED OHOS_NDK)
  if(DEFINED ENV{OHOS_NDK_HOME})
    set(OHOS_NDK "$ENV{OHOS_NDK_HOME}")
  elseif(DEFINED ENV{DEVECO_SDK_HOME})
    file(GLOB _ohos_native_dirs "$ENV{DEVECO_SDK_HOME}/*/native")
    if(_ohos_native_dirs)
      list(GET _ohos_native_dirs 0 OHOS_NDK)
    endif()
  endif()
endif()
if(NOT DEFINED OHOS_NDK OR NOT EXISTS "${OHOS_NDK}/llvm")
  message(FATAL_ERROR
    "OHOS NDK not found. Configure it via -DOHOS_NDK=<path-to-sdk>/<ver>/native "
    "or set the OHOS_NDK_HOME environment variable.")
endif()
set(OHOS_LLVM "${OHOS_NDK}/llvm")
set(OHOS_SYSROOT "${OHOS_NDK}/sysroot")

set(CMAKE_C_COMPILER "${OHOS_LLVM}/bin/aarch64-unknown-linux-ohos-clang")
set(CMAKE_CXX_COMPILER "${OHOS_LLVM}/bin/aarch64-unknown-linux-ohos-clang++")
set(CMAKE_AR "${OHOS_LLVM}/bin/llvm-ar")
set(CMAKE_RANLIB "${OHOS_LLVM}/bin/llvm-ranlib")
set(CMAKE_STRIP "${OHOS_LLVM}/bin/llvm-strip")

set(CMAKE_SYSROOT "${OHOS_SYSROOT}")
set(CMAKE_FIND_ROOT_PATH "${OHOS_SYSROOT}")

set(CMAKE_C_FLAGS "--target=aarch64-unknown-linux-ohos -fPIC -O2")
set(CMAKE_CXX_FLAGS "--target=aarch64-unknown-linux-ohos -fPIC -O2 -std=c++17")
set(CMAKE_EXE_LINKER_FLAGS "--target=aarch64-unknown-linux-ohos")
set(CMAKE_SHARED_LINKER_FLAGS "--target=aarch64-unknown-linux-ohos")

set(CMAKE_FIND_ROOT_PATH_MODE_PROGRAM NEVER)
set(CMAKE_FIND_ROOT_PATH_MODE_LIBRARY ONLY)
set(CMAKE_FIND_ROOT_PATH_MODE_INCLUDE ONLY)

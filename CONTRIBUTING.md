# 贡献指南 — TGOH

感谢你愿意为 TGOH (鸿蒙原生 Telegram 客户端) 贡献力量! 无论是修一个错别字、一个 bug, 还是重写一个模块, 都欢迎。请花两分钟读完本指南再动手。

## 开发环境

- DevEco Studio (HarmonyOS NEXT) + HarmonyOS SDK (compileSdk 26 / compatibleSdk 6.0.2, API 22+)
- 用 DevEco Studio 打开 `harmonyos-telegram/` 根目录, 配置自动签名 (File > Project Structure > Signing Configs)
- 命令行构建: `hvigorw --mode project -p product=default -p buildMode=debug assembleApp`

## 找活儿

- [Issues](./issues) 里带 `bug` / `good first issue` 标签的是最佳切入点
- 想做新功能先开 Issue 讨论, 避免和别人撞车或方向跑偏

## 代码规范

- **语言**: ArkTS 严格模式 — 禁 `any`、禁无类型对象字面量; 注释用中文 (与现有代码一致)
- **状态管理**: 统一 ArkUI V2 装饰器 (@ObservedV2/@Trace/@ComponentV2/@Param/@Local/@Monitor); @Param 必须带默认值; build() 内禁止局部语句 (要计算就用 private 方法)
- **架构**: 依赖严格单向 `entry → features → commons`, commons 内 core 不依赖兄弟模块; 播放相关能力放 `commons/video` (@tgoh/video)
- **模块即文件即职责**: 一种消息类型一个文件 (`features/history/.../message/`), 一个功能一个组件; 拆分时纯移动不改行为
- **网络层**: TDLib 调用只经 `commons/core/.../network/` 封装 (TDLibService 及域文件), 不要在 UI 直发 TDLib 请求
- **UI 文案**: 走资源系统 (`$r` + `rs()`), base/zh 与 en_US 成对新增, 禁止硬编码中文
- **颜色**: 走主题令牌 (`ThemeManager.instance.colors.*`) 或 `$r('app.color.pc_*')`, 禁止硬编码浅色 (深色模式会翻车)
- **提交前自检**:
  - 完整编译通过 (BUILD SUCCESSFUL, 0 ERROR)
  - 真机/模拟器跑一遍你改动的路径

## 提交流程

1. Fork → 建分支 (`fix/xxx` 或 `feat/xxx`)
2. 提交, 信息格式: `模块: 一句话做了什么` (例: `video: 流式起播阈值降为 12%`)
3. PR 到 main, 描述清楚改了什么、为什么、怎么验证的
4. 维护者会在真机上回归后合并

## 行为准则

- 对人友善, 对代码严格
- 涉及他人隐私的日志/截图请打码后再贴
- 本项目仅供技术探讨与合法用途, 不接受任何违法违规相关的设计或代码

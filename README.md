# TGOH — 鸿蒙原生 Telegram 客户端

[![License: GPL v3](https://img.shields.io/badge/License-GPLv3-blue.svg)](LICENSE)
[![Platform: HarmonyOS](https://img.shields.io/badge/平台-HarmonyOS%20%2F%20OpenHarmony-1F6FEB.svg)](#-下载与安装)
[![ABI: arm64 + x86_64](https://img.shields.io/badge/ABI-arm64--v8a%20%2B%20x86__64-green.svg)](#-下载与安装)
[![PRs Welcome](https://img.shields.io/badge/PRs-welcome-ff69b4.svg)](CONTRIBUTING.md)

> 一个用 **ArkTS / ArkUI** 从零打造的开源 Telegram 客户端, 界面对标 **Telegram Desktop**, 交互对标 **Telegram for Android**。
> 协议层基于官方 [TDLib](https://core.telegram.org/tdlib), 鸿蒙生态内少有的完整第三方全功能客户端。

---

## ⚠️ 重要声明

- **TGOH 是非官方第三方项目**, 与 Telegram FZ-LLC / Telegram Messenger LLP **无任何关联**。
- "Telegram" 是 Telegram FZ-LLC 的注册商标, 本项目仅作为 Telegram 协议的第三方客户端实现, 不使用 Telegram 官方品牌资产。
- 本项目**仅供技术探讨与学习交流**, 不涉及任何违法违规用途; 使用本项目产生的一切后果由使用者自行承担, 详见下方[免责声明](#-免责声明)。
- 账号与消息经由 Telegram 官方服务器传输, 数据安全由 Telegram 侧保障; 如有产品问题请联系本项目维护者, **不要联系 Telegram 官方支持**。

## ✨ 功能特性

- **消息**: 文本/富文本/图片/视频/语音/视频笔记/相册/GIF/贴纸(含动画贴纸)/音乐/文件/投票/位置/联系人/深链卡片 全类型收发与渲染; 回复/引用/转发/编辑/删除/置顶/多选批量/失败恢复
- **会话**: 会话列表/文件夹/置顶/免打扰/草稿/定时消息/话题论坛/未读管理/滑操作
- **媒体**: 全屏查看器(视频/相册/文档)、流式边下边播、画中画、视频横屏自适应、音乐播放器、语音波形
- **Stories**: 发布/查看器/圆环/回复/反应/24h 过期
- **群管理**: 成员/管理员/邀请链接/入群审批/事件日志/权限矩阵
- **密聊**: 端到端加密会话(创建/密钥指纹/TTL 自毁/通知脱敏)
- **通话**: 1:1 音视频通话(WebRTC)、群语音(arm64 设备)
- **系统**: 多账号/代理(MTProto/SOCKS5/HTTP)/本地密码+生物识别/深链路由(t.me、tg://)/通知通道/锁屏播控/数据导出
- **主题**: 浅色/深色/跟随系统, PC 三栏与单栏自适应

## 🧪 当前状态与已知问题

> **说在前面**: 项目仍在快速迭代中, **还存在不少细小的瑕疵**; 但绝大多数已知问题已经解决。
> 维护者已在真机日常使用, **视频播放、消息收发等基础功能已基本实现并可用**。
> 遇到细小问题欢迎在 [Issues 留言区](../../issues) 反馈, 描述机型+复现步骤即可, 我们会持续修复。

- 真机验证重点: 登录/会话/消息收发/视频与语音播放/相册/深色模式
- 已知限制: 通话功能依赖 WebRTC, 仅 arm64 设备可用(x86_64 缺 native 库); 推送(AGC PushKit)需自行开通后填入 client_id
- 工程侧: 三层架构迁移完成, 257+ 组件全部 @ComponentV2(V2 状态管理), 模块化重构落地(视频引擎/消息/会话列表/查看器独立成模块)

## 📦 下载与安装

安装包在 [Releases](../../releases) 页: `TGOH-*-unsigned.hap` (**未签名**, 双 ABI `arm64-v8a` + `x86_64` 一个包通吃)。

| 设备类型 | 安装方式 |
|---|---|
| **HarmonyOS NEXT 手机/平板 (arm64)** | HarmonyOS 校验签名, 需自行重签: 下载后在 DevEco Studio 中自动签名再安装 (见下方 3 步) |
| **OpenHarmony / 开鸿系设备 (含 x86_64)** | 默认不强制签名, 直接安装: `hdc install -r TGOH-xxx-unsigned.hap` |

**HarmonyOS 设备自签安装 (3 步)**:
1. 用 DevEco Studio 打开本项目 (或任意空工程), `File > Project Structure > Signing Configs` 勾选 *Automatically generate signature* 登录华为账号;
2. 将下载的 `.hap` 放入工程, 用 `hdc install -r <hap路径>` 安装; 或直接从源码构建安装 (推荐, 见下节)。
3. 首次启动需用 Telegram 账号手机号+验证码登录。

## 🏗️ 从源码构建

**环境**: DevEco Studio 5.0+ / HarmonyOS SDK (compatibleSdk 6.0.2, API 22+; compileSdk 26) / Node.js 18+

```bash
git clone <本仓库>
cd harmonyos-telegram
# DevEco Studio 打开根目录后配置自动签名, 然后命令行:
hvigorw --mode project -p product=default -p buildMode=debug assembleApp
# 产物: entry/build/default/outputs/default/entry-default-signed.hap
hdc install -r entry/build/default/outputs/default/entry-default-signed.hap
```

**native 库** (已预编译并入库, 位于 `entry/libs/`):

| 库 | 说明 | 许可 |
|---|---|---|
| `libtdjson.so` | TDLib 1.8.66 官方协议库 | Boost Software License 1.0 |
| `libtdlib.so` | TDLib NAPI 通信桥 (自研) | 本项目 GPLv3 |
| `librlottie.so` / `liblottie.so` | TGS/JSON 动画贴纸渲染 | LGPL-2.1 |
| `libohos_webrtc.so` | WebRTC 通话 (仅 arm64) | 见 THIRD_PARTY_NOTICES |

## 🧱 架构

华为三层架构, 依赖严格单向 `entry → features → commons`:

```
harmonyos-telegram/
├── commons/                # 公共能力层 (HAR)
│   ├── core/               #   数据/网络/服务 (TDLibService 封装, Dialogs/History/MediaStore...)
│   ├── video/              #   媒体播放引擎 (AVPlayer 状态机/流式 dataSrc/画中画/封面抽帧)
│   ├── utils/              #   工具库
│   └── uicomponents/       #   公共 UI (媒体查看器/故事/通话/主题令牌)
├── features/               # 基础特性层 (HAR)
│   ├── dialogs/            #   会话列表 (pages/ + components/ + data/)
│   ├── history/            #   聊天窗 (message/ 40+ 消息类型组件, composer/, pc/history/)
│   ├── mainwindow/         #   三栏主窗口编排
│   ├── search/ settings/   #   搜索 / 设置
└── entry/                  # 产品入口 (HAP)
```

- **状态管理**: 全量 ArkUI V2 (@ObservedV2/@Trace/@ComponentV2/@Param/@Local), LazyForEach 差分数据源
- **模块即边界**: 视频播放引擎独立成 `@tgoh/video` 模块 — "只要这个模块没问题, 播放就没问题"
- **消息即组件**: `features/history/.../message/` 每种消息类型一个文件, 哪里有问题直接看对应的文件

## 🤝 参与共建

**欢迎每一位开发者一同完善 — 修 bug、补功能、做新端, 甚至推倒重写某个模块都可以**, 我们相信开源社区的力量:

- 🐛 发现问题 → [Issues 留言反馈](../../issues) (机型 + 复现步骤 + 截图更佳)
- 🔧 提交代码 → Fork + PR, 规范见 [CONTRIBUTING.md](CONTRIBUTING.md)
- 💡 想法讨论 → 欢迎开 Discussion / Issue 唠
- ⭐ 觉得有用 → 点个 Star 让更多鸿蒙开发者看到

## 👥 贡献者

- **维护者**: [@232252](https://github.com/232252)
- **开发模式**: 本项目由维护者主导设计/验收, 与 AI 编程代理协作完成 95% 以上的代码编写 — AI 时代开源协作的一次完整实践, 欢迎围观这种工作方式
- 贡献列表 (期待你的出现):
  [![Contributors](https://contrib.rocks/image?repo=232252/tg-oh&max=52)](https://github.com/232252/tg-oh/graphs/contributors)

## 📄 许可证

本项目基于 [GPLv3](LICENSE) (含 OpenSSL linking 例外) 开源, 是以下上游项目的衍生作品:

- [Telegram Desktop (tdesktop)](https://github.com/telegramdesktop/tdesktop) — GPLv3
- [Telegram for Android](https://github.com/DrKLO/Telegram) — GPL-2.0
- [TDLib](https://github.com/tdlib/td) — Boost Software License 1.0

第三方声明详见 [NOTICE](NOTICE) 与 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)。

## 🛡️ 免责声明

1. 本项目**仅供技术探讨、学习交流与个人正常通讯使用**, 不提供、不鼓励、不纵容任何违法违规用途 (包括但不限于诈骗、色情、暴恐、侵权、垃圾信息传播等)。
2. 本项目与 Telegram FZ-LLC 及华为终端有限公司均无关联、未获其授权或背书; "Telegram" 与 "HarmonyOS" 归各自权利人所有。
3. 本项目按 "现状" 提供, 不作任何明示或默示的担保; 使用者需自行承担账号安全、数据风险与合规责任, 因使用或滥用本项目产生的一切后果与本项目维护者和贡献者无关。
4. 严禁在未获授权的情况下对他人通讯进行监控、拦截或破解; 密聊等端到端加密能力仅用于保护使用者自身的通讯隐私。
5. 若你是权利人且认为本项目侵犯了你的权益, 请通过 Issue 或维护者主页联系方式沟通, 我们将在核实后第一时间处理。

## 🔒 安全

如发现安全漏洞, 请勿公开提 Issue, 见 [SECURITY.md](SECURITY.md) 私密报告。

---

## English

TGOH is an open-source, unofficial Telegram client built from scratch for HarmonyOS/OpenHarmony with ArkTS/ArkUI, powered by TDLib. UI follows Telegram Desktop; interactions follow Telegram for Android. Status: core IM (login/chats/messages/media playback incl. streaming video) works on real devices; still rough edges — issues welcome. Calls (WebRTC) are arm64-only; x86_64 OpenHarmony devices supported for the rest. GPLv3 (with OpenSSL exception) — see LICENSE / THIRD_PARTY_NOTICES.md. Unofficial, not affiliated with Telegram; for technical study & lawful personal use only.

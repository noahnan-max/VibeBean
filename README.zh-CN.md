<p align="center">
  <img src="docs/assets/vibebean-icon.png" width="128" height="128" alt="VibeBean 应用图标" />
</p>

<h1 align="center">VibeBean</h1>

<p align="center">
  <strong>面向 soundcore Work (D3200) 录音豆的本地优先 iOS 伴侣与私人 AI 助理桥接系统。</strong><br/>
  按一下录音豆，即可完成离线语音转写、安全查询与任务跟进、飞书确认卡下发，以及手机端一键办结与 5 秒撤销。
</p>

<p align="center">
  <a href="README.md">English</a> ·
  <a href="ARCHITECTURE.md">架构说明</a> ·
  <a href="docs/v2-plan/MOBILE_API_V2.md">API v2 协议</a> ·
  <a href="SECURITY.md">安全模型</a> ·
  <a href="LICENSE">MIT 协议</a>
</p>

---

## 项目简介

随身硬件录音豆非常适合“零摩擦捕捉想法与工作指令”，但原厂 App 往往把录音锁在封闭云端，无法直接接入你自己的 AI 助理与任务闭环。**VibeBean** 由极简克制的原生 iOS 客户端与本机旁挂桥接服务组成，让录音豆、手机、Mac 本机离线语音识别和你的 AI 助理工作台无缝打通——**录音不出私域、高危操作强制拦截、界面零工程术语**。

```mermaid
flowchart LR
    B["硬件录音豆<br/>soundcore Work D3200"] -- "BLE 蓝牙（OpenBeanKit）" --> APP["VibeBean iOS 客户端<br/>此刻 · 任务 · 录音"]
    APP -- "HMAC-SHA256 签名 V1/V2 通道" --> BR["本机桥接服务 (:3196)<br/>离线 Whisper 转写 · 风险闸门 · 只读投影"]
    BR -- "只读 SQLite WAL 快照" --> AG["本地 AI 助理状态库<br/>待办 · 跟进 · 请示"]
    BR -- "受控工作台 / 语音通道" --> WF["权威任务操作<br/>与飞书交互确认卡"]
    BR -- "本机回环令牌" --> DSK["桌面工作台<br/>一次性扫码配对与动态回显"]
```

---

## 核心能力

| 模块 | 使用体验与工程特性 |
|---|---|
| **首页一键双模切换** | 首页顶部一键在 **⚡ 控 AI**（离线 Whisper 秒回交互卡片）与 **🎙️ 飞书妙记**（不限时长全天候录音）之间切换；开录瞬间锁定目的地与用途，录中切换绝不串流。 |
| **全天候不限时飞书妙记** | 支持蓝牙 `FrameSpool` 断点续传、磁盘流式 Ogg Opus 校验与流式 SHA-256（整文件不进内存）、后台 `2 MiB` 分块续传、RFC 7845 无损均分（单段 ≤ 5.5 小时、零采样丢失）、飞书云盘/妙记幂等上传与重点标记保留。 |
| **设备面板蓝牙让权** | 支持一键临时释放蓝牙给官方 App（用于固件升级或实时字幕），持久化压制后台自动回连，让权前提示设备离线录音数，录音中自动拦截防丢录。 |
| **无感硬件采集** | 基于 `OpenBeanKit` 实现后台蓝牙重连、加密录音自动拉取、SHA-256 完整性校验、断网两阶段可靠上传，支持「交给助理 / 仅存记录」双模式。 |
| **三标签极简工作台** | **此刻**（顶部录音豆状态 + 待拍板一键办结/暂缓 + 底部文字/听写随时交办）、**任务**（四维阶段透明呈现、推进时间线与权威操作面板）、**录音**（全文检索 + 纯记录一键转交助理）。 |
| **手机端权威操作闭环** | 完整支持 10 项带版本锁的权威操作（办结、忽略、恢复、暂缓、处理请示、取消请示、补充说明、停止执行、重新尝试），内置 **5 秒撤销条**、完整录音全文一键引用补充、网络抖动先核对原结果防重复发卡。 |
| **完全离线语音转写** | 桥接端调用本地 `faster-whisper` 隔离进程（强制离线模式），内置静音过滤与中文热词纠偏，音频与转写严格做哈希绑定，不依赖任何第三方云端 ASR。 |
| **高危安全护栏** | 内置风险闸门，凡涉及正式审批、打款/付尾款、对外联系/回电话、共享文件、改权限/开账号或删除操作，无论语音、打字还是录音转交一律拦截为「需在飞书核对确认」。 |
| **一次性二维码配对** | 桌面端生成 5 分钟单次有效配对票据，支持分权限授权（只读 / 语音交办 / 任务操作）、请求途中即时吊销阻断，以及切换网关时的本地缓存隔离。 |

---

## 目录结构

```text
VibeBean/
├── ARCHITECTURE.md               # 系统架构与安全边界说明
├── bridge-server/                # Node.js 24 + SQLite WAL + Python 离线转写与只读投影
│   ├── src/                      # 服务路由、V1/V2 签名鉴权、风险护栏、权威操作、飞书卡片
│   ├── python/                   # 离线 faster-whisper 转写器与 SQLite 只读投影器
│   └── test/                     # 197 项 Node 测试 + 25 项 Python 测试
├── ios-app/                      # 原生 SwiftUI iOS 应用与 SwiftPM 核心库
│   ├── Sources/FrankBeanCore/    # 签名器、V2 与妙记客户端、离线缓存、状态机与白话文案映射
│   ├── Sources/App/              # VibeBean 视觉系统、三标签主界面、BLE 调度、分块上传与应用图标
│   ├── Tests/FrankBeanCoreTests/ # 123 项 Swift 单元测试
│   ├── project.yml               # XcodeGen 工程描述文件
│   └── scripts/                  # 无签名编译与真机安装脚本
└── docs/v2-plan/                 # 交互设计蓝图、数据治理文档、API v2 冻结协议与交互原型
```

---

## 快速开始

### 1. 运行桥接端检查与测试

环境要求：**Node.js 22/24+**（内置 `node:sqlite`）、**Python 3.9+**、**FFmpeg / ffprobe**。

```bash
cd bridge-server
node --run check
node --run test
python3 -m unittest discover -s test -p "test_*.py" -v
```

完整运行配置（`bridge.json`）、本地 `faster-whisper` 模型配置和本地演练模式请见 [bridge-server/README.md](bridge-server/README.md)。

### 2. 编译与测试 iOS 客户端

iOS 目标依赖同级目录的 [`OpenBeanKit`](https://github.com/imraywang/openbean)（Apache-2.0，不随本仓库打包）：

```bash
# 在仓库根目录拉取 OpenBean 硬件驱动层
git clone https://github.com/imraywang/openbean.git openbean

# 运行 Swift 核心层测试（123 项）
cd ios-app
swift test

# 如需按 project.yml 重新生成 Xcode 工程（可选，需安装 xcodegen）
xcodegen generate

# 无签名验证完整 iOS 编译
xcodebuild -project FrankBean.xcodeproj -scheme FrankBean \
  -configuration Debug -destination 'generic/platform=iOS' \
  CODE_SIGNING_ALLOWED=NO build
```

如需签名安装到自己的 iPhone（需传入你自己的 Apple Developer Team ID）：

```bash
DEVICE_ID=<你的iPhone-UDID> DEVELOPMENT_TEAM=<你的Apple团队ID> \
  ios-app/scripts/install-ios.sh --launch
```

---

## 自动化验证记录

本次开源发布快照全栈验证结果：

- **桥接服务端（Node.js）**：`197 / 197` 全部通过
- **离线转写与只读投影（Python）**：`25 / 25` 全部通过
- **iOS 核心库（SwiftPM）**：`123 / 123` 全部通过
- **iOS 应用编译（`xcodebuild -configuration Release generic/platform=iOS`）**：`** BUILD SUCCEEDED **`

---

## 开源协议与致谢

本项目基于 [MIT License](LICENSE) 开源。第三方依赖（`OpenBean` Apache-2.0、`faster-whisper`）及硬件商标非关联声明详见 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)。

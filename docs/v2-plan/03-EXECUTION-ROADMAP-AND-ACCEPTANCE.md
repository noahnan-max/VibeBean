# VibeBean 2.0 · 分阶段执行规划、测试矩阵与准备度门禁

> 文档编号：`V2-DOC-03`｜状态：待 Noah 拍板启动｜协作模式：Antigravity 总控与视觉/UI/联调 × Codex（`gpt-6.3-astra` `max`）成块后端/状态层实现与两轮只读审查

---

## 1. 四阶段演进路线图（每阶段可独立验收与安全回退）

```mermaid
flowchart LR
    P0["P0 契约与视觉定稿<br/>零风险·不改现网"] --> P1["P1 双端只读打通<br/>手机新界面＋桌面看录音豆"]
    P1 --> P2["P2 安全操作与候选交办<br/>一键办结/暂缓/补充/快派"]
    P2 --> P3["P3 原生语音交办闭环<br/>受控升级 Frank＋灵动岛"]
```

- **核心节奏原则**：**P0–P2 全程零修改线上 `frank-dsh`（保持 `releaseIntegrity: verified`）**，即可让 Noah 用上全新的高颜值 App、看清 Frank 全量任务与进度、一键办结/暂缓/补充并完成桌面端双向展示；**P3 仅在 Noah 单独确认后**，通过标准候选版本流程受控扩展 `frank-dsh`，打通“按豆说一句 → 自动建单并持续催办同事 → 全员到齐汇报验收”的终极闭环。

---

## 2. 依赖排序任务分解表

### 阶段 P0：契约冻结、视觉资产与合成沙盒（前置准备）
**目标**：对齐所有术语、数据契约与图标视觉，产出一份逼真合成数据，让 iOS 界面和后端并行开工。

| 任务编号 | 负责方 | 涉及文件/目录 | 实施内容 | 验收标准 / 命令 | 数据治理影响 |
|---|---|---|---|---|---|
| `P0-01` | Antigravity | `docs/v2-plan/*` | 锁定 **VibeBean** 品牌与交互细节定稿，按 Noah 拍板冻结剩余决策项与 V2 API/JSON Schema 样例（Swift + Node 共用 Golden Fixtures） | 契约样例在 Swift 与 Node 均可解析通过 | 锁定字段白名单与四态定义 |
| `P0-02` | Antigravity | `ios-app/Sources/App/Assets.xcassets/` | 基于 Noah 选中的 VibeBean LOGO 方案制作 1024px 精修矢量母版（Default/Dark/Tinted 三态）＋ 6 态矢量豆形符号 | 16/20/24/32/60pt 浅深色识别度检查通过 | 无 |
| `P0-03` | Antigravity | `ios-app/Sources/App/DesignSystem/` | 落地 Scheme B 色彩/字体/间距/触觉基础组件＋合成数据集预览（不碰真实隐私数据） | Xcode Preview 与模拟器浅/深色/大字号无截断 | 零真实业务数据泄露 |

---

### 阶段 P1：全新移动工作台 ＋ 手机/桌面双向只读打通（零改 `frank-dsh`）
**目标**：Noah 装上全新高颜值 App，3 秒看清“刚说的话 / 等你拍板 / Frank 正在处理 / 历史录音”；桌面后台同步能看到录音豆来源与配对码。**本阶段完成即可投入日常高频使用。**

| 任务编号 | 负责方 | 涉及文件/目录 | 实施内容 | 验收标准 / 命令 | 数据治理影响 |
|---|---|---|---|---|---|
| `P1-01` | Codex | `bridge-server/python/frank_projector.py`（复用 `task_hub.py` 只读快照逻辑） | 抽取无头独立只读投影器（不依赖 3096 进程），读取 `work.sqlite` ＋ `continuity/state.sqlite` ＋ 授权审批最小摘要，补齐 `owner_escalations.contentVersion`，输出脱敏统一视图与 `sourceStatus` | 单元测试验证 `mode=ro`、跨范围拒绝、缺源返回 `unavailable` 而非 `0`、0 敏感串泄露 | 严格作用域绑定与白名单脱敏 |
| `P1-02` | Codex | `bridge-server/src/{store.mjs,auth.mjs,server.mjs,v2-routes.mjs}` | 迁移新增 `device_grants` / `pairing_tickets` / `command_links` / `change_events`；实现 V2 7 行签名校验、一次性扫码换证 `/v2/pairing/exchange`、`/v2/capabilities`、`/v2/home`、`/v2/sync`、`/v2/items/*`、`/v2/commands/*` 及 `/local/desktop/bean-feed` | `cd bridge-server && node --run check && node --run test` 全绿；V1 旧用例 100% 回归通过 | V1 零破坏兼容；单调游标防漏更 |
| `P1-03` | Codex | `ios-app/Sources/FrankBeanCore/{MobileAPIV2.swift,UnifiedModels.swift,DisplayMapper.swift,LocalCacheStore.swift,SyncCoordinator.swift}` | 实现 V2 签名客户端、四态文案映射、30 天离线摘要缓存（与本地上传队列物理隔离）、分级增量同步器 | `cd ios-app && swift test` 全绿；含签名向量与四态映射全覆测 | 缓存严格隔离；解绑自动清空 |
| `P1-04` | Antigravity | `ios-app/Sources/App/**` + `project.yml` | 全面重构 VibeBean UI：新 AppIcon/LaunchScreen、3 步极简引导（扫码＋关飞书蓝牙提示）、顶栏硬件胶囊（诚实呼吸录音态）、`此刻` / `任务` / `录音` 三主屏、统一详情页与连接诊断页 | 真机/模拟器全屏构建通过；全屏无工程黑话；浅深色与大字号验收通过 | 隐藏敏感内部 ID 与路径 |
| `P1-05` | Antigravity + Codex | `frank-operations/{server.py,task_hub.py,dsh/index.js,dsh/client.js,dsh/style.css}` | 桌面后台只读接入 `/local/desktop/bean-feed`：顶栏加「录音豆通道」状态与一次性配对二维码弹窗；任务台支持「🎙 录音豆」筛选与时间线前置语音节点 | `python3 -B -m unittest discover` ＋ `node --check dsh/index.js dsh/client.js`；关闭 3196 时桌面零报错降级 | 本机回环独立令牌；缺源降级 |
| `P1-06` | Codex（审查）+ Antigravity | 全仓 diff | 过 Codex 审查关（`gpt-6.3-astra`, `read-only`，最多两轮）；核对三端（手机/桌面/飞书）同一时点任务计数一致 | 无阻塞项；iPhone 15 实机联调通过（含关闭 3096 后手机仍正常读数） | 完成 P1 门禁 |

---

### 阶段 P2：双向安全操作 ＋ 文字快派 ＋ 候选任务确认（仍零改 `frank-dsh`）
**目标**：看到事就能在手机上安全处理（办结/暂缓/恢复/忽略/处理请示/补充一句），并支持无豆文字快派与语音候选确认卡落地。

| 任务编号 | 负责方 | 涉及文件/目录 | 实施内容 | 验收标准 / 命令 | 数据治理影响 |
|---|---|---|---|---|---|
| `P2-01` | Codex | `bridge-server/src/{workbench-client.mjs,action-service.mjs,v2-routes.mjs}` | 封装经受控本机工作台代理调用 3094 `/workbench/api/closure/commands` 与 `/workbench/api/works/:id/*`；严格分列 `expectedVersion` / `expectedTrackingVersion` / `contentVersion`；落盘 `action_receipts` 幂等表与 `/v2/receipts/:key` 回查 | 100 次并发同键压测仅生效 1 次；旧版本号返回 409 并带最新快照；`DELIVERY_UNKNOWN` 禁止盲重试 | 权威回执落账，绝不伪造终态 |
| `P2-02` | Codex | `bridge-server/src/{intent-parser.mjs,risk-guard.mjs,frank-adapter.mjs}` | 升级三层风控（否定词/金额/人名/模糊指代测试集）；实现 `/v2/commands`（文字交办）、`/v2/commands/:id/promote`（普通录音转交办）；用**独立一次性语音会话**验证并接入 `/api/voice/meetings/finalize` 生成候选确认卡 | 风险测试集 100% 命中（裸审批/打款/否定词零放行）；候选卡不中断普通查询会话 | 严格区分草稿、跟进与审批红线 |
| `P2-03` | Antigravity | `ios-app/Sources/App/Features/{Today,Work,Recordings}/` | 上线一键「办结 / 暂缓 / 恢复 / 忽略 / 请示已处理 / 补充一句」交互、5 秒撤销提示条、版本冲突自动刷新提示、高危联动说明、首页底部「交代一件事给 Frank…」输入条（支持 iOS 键盘听写） | 真机操作后桌面与飞书状态完全同步；断网时禁改权威状态并清晰提示 | 离线仅允许保存草稿，写入强制在线核验 |
| `P2-04` | Codex（审查）+ Antigravity | 全仓 diff | 并发幂等、跨端冲突、断网回查与红线渗透测试；过 Codex 审查关 | 零阻塞项；实机端到端在授权测试范围内验收通过 | 完成 P2 门禁 |

---

### 阶段 P3：原生语音任务指派闭环 ＋ Live Activity 灵动岛（需 Noah 批准 `frank-dsh` 受控小版本）
**前置条件**：P1/P2 稳定运行，且 Noah 正式批准通过标准候选发布流程升级 `frank-dsh`。

| 任务编号 | 负责方 | 涉及文件/目录 | 实施内容 | 验收标准 / 命令 | 数据治理影响 |
|---|---|---|---|---|---|
| `P3-01` | Codex | `frank-dsh` 维护源码仓库（严禁热改 `current`） | 新增受控移动交办接口 `/api/owner-intents/{prepare,commit,status,cancel}`：验设备与本人范围、保存 `bean` 语音来源证据、兼容 `work_commitments.sourceKind` 约束、生成正式 `work` / `work_commitments` 并联动既有外发与 `campaigns` 收集闭环 | `frank-dsh` 完整回归测试＋`releaseIntegrity: verified` 候选构建验证 | 完整审计链路与来源证据；原飞书与审批边界零削弱 |
| `P3-02` | Codex + Antigravity | `bridge-server/` ＋ `ios-app/` ＋ `frank-operations/` | 桥接对接 `/api/owner-intents/*`，四方关联打通（录音↔工作↔确认卡↔交付回执）；手机实现结构化确认卡（清晰列出收件人、发送文案、期限） | 终极场景验收通过：「周五前收齐各组新品计划并汇总」全链路闭环 | 符合 `frank-track-outbound` 与 `register-campaign` 规范 |
| `P3-03` | Antigravity | `ios-app/WidgetExtension/` + `project.yml` | 新增 iOS 18 ActivityKit 灵动岛与锁屏实况窗（录音计时 → 正在保存 → 已收到/有结果）；锁屏默认严密隐私遮罩（隐藏转写、标题、人名与金额） | 真机锁屏态验收通过；隐私遮罩开关实测有效 | 锁屏零敏感正文暴露 |

---

## 3. 全量验收测试矩阵（12 组必过）

| 测试维度 | 核心验收标准 |
|---|---|
| 1. 蓝牙硬件 | D3200 按键开始、暂停（`02` 不误触拉取）、停止（`00` 触发拉取）、断连自动重连、连续录音 |
| 2. 音频完整性 | 缺帧、`fileId` 不符、缺 `1A/0A` 结束包、>10MB、>3 分钟自动转普通录音、<1.5 秒静默忽略 |
| 3. 弱网与电梯 | 断网录音本地持久化、后台 `URLSession` 续传、切网后签名重算、2 小时超时标过期不误执行 |
| 4. 生命周期 | 锁屏、冷启动、重启手机首次解锁、切换 Tab 不中断下载与上传 |
| 5. 三端一致性 | 手机、桌面工作台、飞书私聊操作同一任务后，状态、计数与版本号三方完全对齐 |
| 6. 并发与幂等 | 同一业务动作并发提交 100 次仅产生 1 次效果；同键异参返回 `409`；旧版本号返回 `409` |
| 7. 设备权限隔离 | 未授权设备、已撤销设备、仅 `read_work` 尝试写入均被服务端明确拒绝 `403` |
| 8. 风险与审批红线 | 否定词（“先别发/不要通知”）、裸审批（“同意/批了”）、模糊指代、错金额/同名均准确拦截；审批仅跳转原系统 |
| 9. 投递不确定恢复 | `DELIVERY_UNKNOWN` 状态下重启或重传绝不重复发送飞书消息 |
| 10. 隐私与脱敏 | 日志、通知、锁屏、灵动岛、诊断页与 V2 响应中 0 敏感字段（`ou_`/`oc_`/`om_`/密钥/路径/内部角色名） |
| 11. 视觉与无障碍 | iPhone 小屏/大屏、浅色/深色模式、大号动态字体、VoiceOver 朗读与 44pt 热区全部达标 |
| 12. 降级与回退 | 关闭 V2 开关后 V1 原有录音通道 100% 可用；关闭桌面 `3096` 手机不受影响；关闭 `3196` 桌面不受影响 |

> **测试红线**：所有实机消息外发测试严格限制在 Noah 与 Frank 私聊及单人测试群「测试-Frank发言-可删」；同事催办与多方收集使用测试替身验证，严禁打扰真实业务同事。

---

## 4. 准备度门禁评估（Readiness Gate）

| 检查项 | 状态 | 说明 |
|---|---|---|
| 数据源与权威归属盘点 | **PASS** | 已实机核实 `work.sqlite`、`continuity/state.sqlite`、`queue.sqlite`、`3094`/`3096`/`3196` 边界 |
| 新接口与数据契约 | **PASS** | V2 端点、7 行签名、四态模型、两份核心 YAML 契约已定义 |
| 质量、时效与缺源诚实检查 | **PASS** | `sourceStatus` 显式缺口、12 组测试矩阵、脱敏白名单均已纳入 |
| 权限、隐私与审批红线 | **PASS** | 单次扫码换证、`DeviceGrant` 三层权限隔离、R4 审批物理隔离 |
| 历史兼容与回退方案 | **PASS** | V1 路由与旧表全保留，历史未关联录音明确标「未关联工作」不强行猜测 |
| 待决业务与体验选择 | **PASS（全部定稿）** | 品牌名 `VibeBean`、LOGO 方案 1（黑曜石磨砂钛金属 × 蓝宝石声学透镜）及全部默认工程配置已获 Noah 确认 |

**综合门禁判定：`PASS`（已正式启动 P1 双路并行开发与 SwiftUI 全新界面构建）。**

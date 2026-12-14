# VibeBean 2.0 · 系统集成架构、数据治理与 V2 接口契约

> 文档编号：`V2-DOC-02`｜状态：待 Noah 拍板冻结｜工程分级：**Brownfield 重大系统与数据集成项目（已执行完整数据治理规划）**  
> 合并来源：Antigravity 主控规划 × Codex（`gpt-6.3-astra`, `max`, `read-only`）独立第二意见（所有源码边界均已二次实机核实）

---

## 1. 问题定义表（Engineering Governance Phase 1）

| 维度 | 内容 |
|---|---|
| **决策人** | Noah |
| **核心问题** | 如何在不破坏 Frank 正式运行时安全边界与完整性的前提下，把 **VibeBean** iOS App 打造为极简直觉的个人语音随身控制台，并与 Frank 后台实现「任务呈现、状态操作、语音指派与完成回溯」的双向打通？ |
| **纳入范围** | ① iOS App 全面重设计与 LOGO/视觉系统；② `bridge-server`（3196）升级为移动端 BFF（V2 读/写/同步/关联契约）；③ 抽取独立的只读任务投影组件；④ `frank-operations`（3096/3097）双向展示录音豆来源与配对码；⑤ P3 经确认后给 `frank-dsh`（3094）受控增加原生移动交办入口。 |
| **明确排除** | ① 语音直接批准/拒绝财务审批、打款或修改审批策略；② 开放任意代理或通用命令行给手机端；③ 直接热修改 `~/.local/share/frank-dsh/current` 发行目录；④ 用 3096 桌面按需进程充当手机 24×7 后端；⑤ 向业务同事群发测试消息。 |
| **可观测成功标准** | 手机离线/后台均可靠收豆；桌面后台关闭时手机仍 24×7 查看与处置授权任务；手机/桌面/飞书三端对同一任务的计数、进度与办结态完全一致；语音交办经过明确分级与授权后落成真实可追踪任务并闭环回报。 |
| **核心约束** | 遵守现有隐私与脱敏红线（不泄露 `ou_`/`oc_`/`om_`、凭据、本机路径）；严格幂等与乐观锁；保留 V1 路由 100% 向下兼容；遵循业务数据单一权威来源规则。 |

---

## 2. 现状源码核实与双视角合并记录（Antigravity × Codex）

### 2.1 关键源码实机核查事实（非推测）
1. **常驻拓扑差异**：`frank-dsh`（3094，`com.vibebean.frank-dsh`）、`frank-bean-bridge`（3196，`com.vibebean.bridge`）、公网 HTTPS 反向隧道为 24×7 常驻；`frank-operations`（3096/3097）**无 LaunchAgent，仅按需启动**。
2. **语音查询通道硬只读**：`frank-dsh/current/src/voice-bridge/readonly-runner.mjs` 定义 `VOICE_FORBIDDEN_WRITE_TOOLS`，硬禁用全部写工具（`work_commitments`、`follow-through`、`schedules`、`lark-action`、`agent-bridge`、`review-request`），且 `fast-brain-context.mjs` 最多截取 8 条任务摘要，**不可替代完整任务台**。
3. **原生飞书输入门禁**：`work-continuity.mjs:153`、`follow-through.mjs:14`、`work-commitments.mjs:1470`、`promise-sweep.mjs:316`、`work-scheduler.mjs:284`、`service.mjs:2534` 均强制要求 `isNativeFeishuInput` / `isNativeFeishuPrivateInput`（依赖入站审计证据）；纯调 `POST /api/requests` 无法获得完整跟进权限，且 `workbench.mjs` 的 `visibleFamily()` 仅展示特定类型工作。
4. **现成闭环写入与语音候选能力**：
   - `frank-dsh`（3094）的 `/workbench/api/closure/commands` 已原生支持 `settle_commitment`（`complete`/`ignore`/`reopen`，校验 `expectedVersion`）、`park`/`resume`/`set_priority`（校验 `expectedTrackingVersion`）、`resolve_escalation`（校验 `contentVersion`）；`/workbench/api/works/:id/{cancel,supplement,resume}` 已原生支持工作控制。
   - **已核实隐患 1**：`frank-operations/task_hub.py:754` 查询 `owner_escalations` 时**漏取了 `contentVersion`**，移动端接入请示处理前必须补齐该字段读取，否则无法通过乐观锁校验。
   - **已核实隐患 2**：`frank-dsh/current/src/promise-sweep.mjs:636` 的 `closure/overview` 会调用 `syncExistingGroupCommitmentBindings`（有写入副作用）且仅返回未结事项，**不适合作为手机端历史全量读取接口**。
   - **已核实隐患 3**：`work-commitments.mjs:101` 的 SQLite 约束为 `CHECK(sourceKind IN ('owner_input','verified_reply'))`，未来扩展录音豆来源必须兼容约束或正规迁移，不可直接硬塞新枚举值。
   - **已核实机会**：`POST /api/voice/meetings/finalize` 已内置支持通过飞书确认卡创建 `owner_todo` / `colleague_followup` / `feishu_task`（注意调用会结束对应语音会话，必须使用独立一次性会话，避免打断共享查询会话）。

### 2.2 双视角合并结论（Antigravity × Codex `gpt-6.3-astra` `max`）
- **双方完全一致**：升级定位为「VibeBean 随身语音控制台 × Frank 后台协同引擎」；继承桌面 Scheme B（墨黑+单一钴蓝）+ 新建高辨识度 VibeBean 专属 LOGO（保留 Frank 人物头像作参谋人格）；`3196` 桥接做唯一移动端 BFF、绝不依赖按需的 `3096`；桌面后台反向只读展示 VibeBean 录音豆来源；先零改 `frank-dsh` 交付 P1/P2，再在 P3 经正式版本受控扩展原生语音交办；严守 R4/审批红线。
- **采纳 Codex 的 8 项高价值工程修正**：
  1. **四态拆解**（录音态 / 工作执行态 / 投递态 / 业务办结态），根治「录音处理完＝工作已办结」误导；
  2. **诚实硬件录音动画**：D3200 停录拉取期间绝不画假麦克风波形；
  3. **短时一次性扫码配对 ＋ 可撤销 `DeviceGrant`**：杜绝长期 `deviceSecret` 进二维码或剪贴板；
  4. **抽取复用既有 Python TaskHub 只读投影逻辑**（无头独立运行），避免在 Node 里重写 1,700 行导致双端口径漂移；
  5. **拆出 `parked`（已暂缓）与 `settled`（已办结）**，同时提前规避 `owner_escalations.contentVersion` 漏读、`closure/overview` 副作用与 `sourceKind` 约束；
  6. **采用多对多 `CommandLink` ＋ `Intent` ＋ `ActionReceipt` ＋ `ChangeEvent` 关系模型**（取代在 `commands` 上单加 `workId`）；
  7. **放弃以 `feishu_user_dm`（`lark-cli --as user`）作为主派单底座**（用户态 OAuth 易过期且线程易串），P2 优先评估验证现有 `/api/voice/meetings/finalize` 候选卡过渡，P3 建设正式受控入口；
  8. **移动端快派首版用「文字＋iOS 键盘原生听写」**，降低麦克风权限与双音源校验复杂度。
- **融合精炼项**：
  - 任务点击反馈融合「即时触觉加载 ＋ 权威回执落地后切终态 ＋ 5 秒一键撤销恢复条」，兼顾顺滑手感与绝不伪造终态；
  - 首页底部采用明文胶囊输入条「交代一件事给 Frank…」，比抽象 `+` 悬浮按钮更傻瓜直觉。

---

## 3. 双向打通总体架构

```mermaid
flowchart TB
    Bean["安克录音豆 D3200<br/>物理按键停录整段拉取"] -->|BLE 加密传输| iOS["VibeBean iOS App<br/>此刻 · 任务 · 录音 ＋ 离线队列"]
    iOS -->|HTTPS ＋ 双向 HMAC-SHA256 签名| Bridge["Mac mini 桥接中枢 3196<br/>frank-bean-bridge 常驻"]

    subgraph LocalHost["Mac mini 本机受控环回域 127.0.0.1"]
        Bridge --> ASR["本地离线 Whisper 转写<br/>音频不出私域"]
        Bridge --> Proj["无头只读任务投影器<br/>复用 TaskHub 脱敏与快照逻辑"]
        Bridge --> WB["受控工作台代理调用<br/>/workbench/api/* 闭环写入"]
        Bridge --> VB["Voice Bridge 通道<br/>R0-R2 查询与 P2 候选卡"]
        Bridge -.->|P3 受控升级后| Intake["Frank 正式移动交办入口<br/>/api/owner-intents/*"]

        Proj -->|只读快照 mode=ro| DBs["Frank 权威账本<br/>work.sqlite ＋ continuity/state.sqlite"]
        WB --> Frank["Frank 正式运行时 3094<br/>frank-dsh 常驻"]
        VB --> Frank
        Intake -.-> Frank
        Frank --> DBs

        Desktop["Frank 桌面工作台 3096/3097<br/>frank-operations 按需启动"] -->|只读拉取录音豆摘要与配对码| Bridge
        Desktop --> Frank
        Desktop --> DBs
    end

    Frank <--> Feishu["飞书私聊 / 同事跟进 / 正式审批"]
```

### 四条架构铁律
1. **单一入口与权限隔离**：iPhone 只连 `3196`（经腾讯云 HTTPS 隧道）；手机永远不持有 `frank-dsh` 的 `transportSecret`、`voiceBridgeSecret` 或 `workbench-proxy` 凭据。
2. **单一事实源（SSOT）**：Frank（`3094` 及其账本）永远拥有正式工作、跟进事项、请示和审批的权威状态；`3196` 只拥有自己的录音队列、关联表（`command_links`）、意图草稿、操作回执和增量变化序号，绝不写入 Frank SQLite。
3. **24×7 独立可用**：桌面后台（`3096/3097`）关闭时，手机照常 100% 读写；桥接（`3196`）关闭时，桌面后台和飞书 Frank 照常 100% 运行。
4. **诚实覆盖率**：任一上游数据源读取失败或未授权时，接口在 `sourceStatus` 中显式返回 `unavailable` / `partial`，前端显示「部分数据暂不可用」，**严禁将缺失数据渲染为 `0`**。

---

## 4. 语音指派任务的分阶段打通策略与 R3/R4 安全红线

### 4.1 三档意图路由与安全守门（升级 `risk-guard.mjs`）
由原来的“纯正则单层拦截”升级为 **三层守门**：① 关键词快速筛查 → ② 结构化意图/对象/否定词解析 → ③ 动作白名单与权威执行端二次校验。

| 意图档位 | 典型语音/文字示例 | P1/P2 处理（零改 Frank） | P3 处理（受控扩展 Frank） | 安全红线 |
|---|---|---|---|---|
| **T0/T1 查证与起草（R0–R2）** | “今天有哪些待办”“上周北美销量”“起草一段催进度文案，先别发” | 走现有 `voice_bridge` 只读通道，结果同步呈现在 App ＋ 飞书私聊 | 同左，并建立 `CommandLink` 归档与追问上下文 | 仅读取授权范围，涉私密结果严格遵循 `allowedChannels` |
| **T2 内部交办与跟进登记** | “明天提醒我核对合同”“帮我记个任务周五前跟进林晨的 Roadmap” | 通过独立会话调 `/api/voice/meetings/finalize` 生成飞书确认卡落地为 `owner_todo` / `colleague_followup` / `feishu_task`（或文字补充已有工作 `works/:id/supplement`） | 经 `/api/owner-intents/prepare → commit` 生成结构化交办：内部待办可轻确认/直接落单，带完整来源证据 | 绝不把不明确指代（“把刚才那个取消掉”）或含否定词语句盲目自动执行 |
| **T3 对外发送与同事催办** | “帮我联系三位负责人周五前交新品计划并汇总” | 拦截为结构化待确认候选，不静默外发 | 明确展示「收件人＋发送文案＋截止日」，经 Noah 显式确认后由 Frank 执行外发、走 `frank-track-outbound` 登记并挂接 `campaigns` 持续跟进 | **禁止未经确认向同事/群发送任何消息** |
| **T4 财务审批与高危红线（R4）** | “同意这笔报销”“打款”“删数据”“生产发布”“改权限” | **永久硬拦截为 `needs_confirmation`**，仅在 App 展示风险说明与原审批跳转入口 | **永久保持不变**，财务审批永远走原独立审批控制器与签核链路 | **严禁语音或通用 App 按钮代替正式审批签核** |

### 4.2 移动端闭环操作映射（零改 `frank-dsh`，P2 即可全量打通）
| 手机端业务动作 | `bridge-server` 转发目标（`3094`） | 必填乐观锁版本 | 特别风控与联动提示 |
|---|---|---|---|
| 标记办结 | `POST /workbench/api/closure/commands` (`settle_commitment/complete`) | `expectedVersion` | 提示可能联动关闭关联跟进/请示 |
| 忽略事项 | `POST /workbench/api/closure/commands` (`settle_commitment/ignore`) | `expectedVersion` | 支持 5 秒内撤销（`reopen`） |
| 恢复跟进（终态） | `POST /workbench/api/closure/commands` (`settle_commitment/reopen`) | `expectedVersion` | 仅恢复仍有效且未过期绑定 |
| 暂缓跟进 | `POST /workbench/api/closure/commands` (`park`) | `expectedTrackingVersion` | **严禁混用 `version` 与 `trackingVersion`** |
| 解除暂缓 | `POST /workbench/api/closure/commands` (`resume`) | `expectedTrackingVersion` | 对方有回复/点卡/群命中亦自动唤醒 |
| 请示已处理/忽略 | `POST /workbench/api/closure/commands` (`resolve_escalation`) | `expectedVersion`（=`contentVersion`） | 须先在只读投影层补齐 `contentVersion` 读取；界面严禁宣称“已回复同事” |
| 补充已有工作 | `POST /workbench/api/works/:id/supplement` | `expectedVersion` + `idempotencyKey` | 明确提示会取消尚未执行的已准备动作 |
| 停止/重试工作 | `POST /workbench/api/works/:id/{cancel,resume}` | `expectedVersion` (+ `idempotencyKey`) | `deliveryState=unknown` 时禁止盲目重试 |

---

## 5. 数据治理总览与核心数据契约（YAML）

### 5.1 数据资产盘点与分级治理
| 数据资产 | 权威持有者 | 密级 | 接入方式 | 留存与清理 | 脱敏规则（传给手机前强制执行） |
|---|---|---|---|---|---|
| 录音队列与转写 `queue.sqlite` | `bridge-server` | 机密（个人业务） | 本机读写（WAL + `0600`） | 音频：正常 24h / 异常 7d；转写摘要与关联长期保留（提供手动删除能力） | 剥离凭据/token/路径/内部角色名 |
| Frank 工作账本 `work.sqlite` | `frank-dsh` | 机密 | 3094 `/workbench/api/*` + `mode=ro` 隔离快照 | 沿用 Frank 现行策略 | 字段白名单，严禁传原始私聊正文/审批表单/内部执行日志/`ou_`/`oc_`/`om_` |
| 持续跟进账本 `continuity/*/state.sqlite` | `frank-dsh` | 机密 | 无头只读投影器（校验 `ownerScope`） | 沿用 Frank 现行策略 | 复用 `task_hub.py` 脱敏管线＋补充 `contentVersion` |
| 正式审批摘要 `approval_tasks` | `frank-dsh` | 高度机密 | 最小字段只读汇总（数量＋标题摘要＋飞书跳转态） | 沿用审批控制器 | **绝不向手机下发审批表单明细、金额签核令牌或回调接口** |
| 手机本地缓存 `LocalCacheStore` | iOS App | 机密 | 应用沙箱保护文件（设备锁加密） | 保留近 30 天摘要；解绑或用户范围变更即刻清空 | 锁屏与灵动岛默认隐藏标题、人名与金额 |

### 5.2 Bridge 新增数据库表（兼容迁移，保留 V1 `commands` 与 `deliveries`）
- `device_grants(deviceId, keyHash, scopesJson, status, issuedAt, revokedAt, lastSeenAt)`：单设备可撤销授权与权限分离（`read_work` / `operate_tasks` / `dispatch_voice`）。
- `pairing_tickets(ticketHash, expiresAt, consumedAt, issuedBy)`：5 分钟一次性扫码换证票据。
- `intents(intentId, deviceId, commandId, kind, riskLevel, targetRef, payloadJson, status, expiresAt, createdAt, updatedAt)`：结构化意图候选与确认态。
- `command_links(linkId, deviceId, commandId, intentId, targetKind, targetRef, relation, verified, createdAt)`：支持 1 条语音→多任务、多条语音→补充同一任务。
- `action_receipts(ownerScope, idempotencyKey, requestHash, targetKind, targetRef, action, state, resultJson, createdAt, updatedAt)`：权威操作幂等账本。
- `change_events(seq INTEGER PRIMARY KEY AUTOINCREMENT, ownerScope, collection, ref, eventType, payloadJson, createdAt)`：单一单调递增游标，支撑可靠增量同步（避免跨库 `updatedAt` 乱序与同毫秒漏更）。

### 5.3 核心数据契约（ODCS 风格）

#### 契约 1：统一移动事项视图（`unified-mobile-item.v2`）
```yaml
id: "frank.bean.unified-mobile-item.v2"
name: "Unified Mobile Work & Commitment Item"
status: "draft"
owner: "Noah / Frank Bean Platform"
purpose: "为 iOS 移动端提供跨 Work、Commitment、Escalation、Review 与 Approval 摘要的统一脱敏视图"
source:
  type: "other"
  location: "macmini://127.0.0.1:3196/v2/home & /v2/sync (projected from frank-dsh 3094 + ro sqlite snapshots)"
  refresh: "streaming"
schema:
  - name: "itemRef"
    type: "string"
    required: true
    unique: true
    primary_key: true
    description: "稳定业务主键，带类型前缀如 cm:<commitmentRef> / wk:<workId> / esc:<code> / ap:<summaryId>"
    classification: "internal"
  - name: "kind"
    type: "enum(commitment|work|escalation|voice_intent|approval_summary)"
    required: true
    description: "底层权威对象类型"
    classification: "internal"
  - name: "bucket"
    type: "enum(decision|active|waiting|parked|completed|ignored)"
    required: true
    description: "移动端互斥分桶（已把 parked 从 completed 独立拆出）"
    classification: "internal"
  - name: "title"
    type: "string"
    required: true
    description: "经短标题提炼与脱敏的大白话业务标题（<= 64 字符）"
    classification: "confidential"
  - name: "origin"
    type: "enum(bean|app_text|feishu|agent|schedule|other)"
    required: true
    description: "已核实的任务来源；历史无确凿关联时为 other，不猜测"
    classification: "internal"
  - name: "statusStages"
    type: "object{audioState,workState,deliveryState,closureState}"
    required: true
    description: "四态分离对象，杜绝把录音处理完毕误当任务已办结"
    classification: "internal"
  - name: "nextActor"
    type: "enum(owner|frank|colleague|none)"
    required: true
    description: "下一步责任方"
    classification: "internal"
  - name: "counterparty"
    type: "string|null"
    required: false
    description: "涉及同事或对象展示名（脱敏后）"
    classification: "confidential"
  - name: "progressSummary"
    type: "string"
    required: true
    description: "一句话人话进展说明（<= 120 字符）"
    classification: "confidential"
  - name: "versions"
    type: "object{businessVersion,trackingVersion,contentVersion,viewRevision}"
    required: true
    description: "各类乐观锁版本号，按动作类型严格分别提交"
    classification: "internal"
  - name: "allowedActions"
    type: "array<enum(complete|ignore|reopen|park|resume|resolve|cancel_escalation|supplement|cancel_work|retry_work|open_feishu)>"
    required: true
    description: "由服务端实时计算的当前设备可执行动作白名单"
    classification: "internal"
  - name: "linkedCommandIds"
    type: "array<string>"
    required: true
    description: "经 command_links 核实绑定的录音豆指令 ID 列表"
    classification: "internal"
  - name: "authority"
    type: "enum(frank|bridge|approval_readonly)"
    required: true
    description: "权威状态归属系统"
    classification: "internal"
  - name: "updatedAt"
    type: "iso8601_utc"
    required: true
    description: "最近业务更新时间"
    classification: "internal"
quality:
  - name: "no_private_id_leak"
    type: "custom_sql"
    threshold: "0 matches for ou_/oc_/om_/cli_/sk-/Bearer/file://"
    severity: "error"
  - name: "mutually_exclusive_buckets"
    type: "accepted_values"
    threshold: "100% items in single valid bucket"
    severity: "error"
  - name: "no_fake_zero_on_outage"
    type: "freshness"
    threshold: "sourceStatus must flag unavailable/partial whenever any snapshot fails"
    severity: "error"
sla:
  freshness: "<= 3s (active voice), <= 10s (running work), <= 60s (idle foreground)"
  retention: "30 days mobile cache; authoritative history retained by frank-dsh"
  recovery: "游标失效时返回 cursorResetRequired=true 触发全量重拉，不丢不重"
lineage:
  upstream: ["frank-dsh/state/work.sqlite", "frank-dsh/state/continuity/*/state.sqlite", "frank-dsh/3094/workbench/api/*", "frank-bean-bridge/queue.sqlite"]
  downstream: ["FrankBean iOS App (Today/Work/Recordings)", "frank-operations Desktop TaskWorkbench (bean origin)"]
security:
  allowed_readers: ["owner_registered_ios_device (scope: read_work)", "local_frank_operations (loopback only)"]
  allowed_writers: ["none (projection is read-only; mutations go through action contract)"]
  masking: ["strip ou_/oc_/om_/cli_ IDs", "strip secrets/tokens/paths", "strip internal persona names", "lockscreen hides title & counterparty"]
verification:
  tests: ["cd bridge-server && node --run test", "cd ios-app && swift test"]
```

#### 契约 2：移动端受控业务动作（`mobile-item-action.v2`）
```yaml
id: "frank.bean.mobile-item-action.v2"
name: "Mobile Authorized Item Action Request & Receipt"
status: "draft"
owner: "Noah / Frank Bean Platform"
purpose: "手机端对既有 Frank 事项提交幂等、带乐观锁校验的受控状态变更"
source:
  type: "api"
  location: "POST /v2/items/:itemRef/actions & POST /v2/items/:itemRef/supplements"
  refresh: "manual"
schema:
  - name: "action"
    type: "enum(complete|ignore|reopen|park|resume|resolve|cancel_escalation|cancel_work|retry_work)"
    required: true
    description: "业务动作名（手机绝不直传 Frank 内部命令名）"
    classification: "internal"
  - name: "idempotencyKey"
    type: "string"
    required: true
    unique: true
    description: "客户端生成 UUID/动作键，服务端持久化 30 天，100 次并发重试仅生效 1 次"
    classification: "internal"
  - name: "expectedVersion"
    type: "integer|null"
    required: false
    description: "办结/忽略/重开/请示/工作控制的业务版本号"
    classification: "internal"
  - name: "expectedTrackingVersion"
    type: "integer|null"
    required: false
    description: "暂缓/恢复专用的跟进策略版本号（与 expectedVersion 严格分列）"
    classification: "internal"
  - name: "note"
    type: "string|null"
    required: false
    description: "可选补充说明（<= 400 字，经脱敏过滤）"
    classification: "confidential"
quality:
  - name: "idempotent_execution"
    type: "unique"
    threshold: "same key + same payload returns cached receipt; same key + different payload returns 409"
    severity: "error"
  - name: "optimistic_lock_guard"
    type: "custom_sql"
    threshold: "stale version returns 409 ITEM_VERSION_CONFLICT with latest item snapshot"
    severity: "error"
sla:
  freshness: "synchronous authoritative receipt <= 5s; unknown outcome pauses retry until verified"
  retention: "30 days receipt retention in bridge action_receipts"
  recovery: "GET /v2/receipts/:idempotencyKey allows safe readback on network drop"
lineage:
  upstream: ["FrankBean iOS App"]
  downstream: ["frank-dsh 3094 /workbench/api/closure/commands & /workbench/api/works/:id/*"]
security:
  allowed_readers: ["owner_registered_ios_device"]
  allowed_writers: ["owner_registered_ios_device (scope: operate_tasks)"]
  masking: ["never log raw note text or secrets; never expose approval signing tokens"]
verification:
  tests: ["100x concurrent idempotency test", "stale version 409 conflict test", "unauthorized scope 403 test"]
```

---

## 6. Bridge Server V2 HTTP 接口与安全签名升级

### 6.1 V1 兼容与 V2 端点全景
保留现有 `/health` 与 `/v1/commands/:id/{audio,cancel}` 不变；新增 V2 端点全部拒绝含 `Origin` 头的浏览器请求：

| 方法 | 路径 | 所需设备 Scope | 用途说明 |
|---|---|---|---|
| `POST` | `/v2/pairing/exchange` | 一次性票据 | 扫码后用 5 分钟单次票据换取本设备独立密钥与 `DeviceGrant` |
| `GET` | `/v2/capabilities` | `read_work` | 返回服务端开关、本设备授权 Scope 与降级提示 |
| `GET` | `/v2/home` | `read_work` | 首页「今天」一次聚合（活跃录音、待拍板、进行中 Top 5、各源 `sourceStatus`、同步游标） |
| `POST` | `/v2/sync` | `read_work` | 增量同步（传 `{ cursor, limit, collections }`，返 `{ nextCursor, hasMore, changes, removedRefs, sourceStatus }`） |
| `POST` | `/v2/items/search` | `read_work` | 「工作」页多维筛选/搜索/分页（全部用 POST Body，杜绝 QueryString 未签名风险） |
| `GET` | `/v2/items/:ref` | `read_work` | 统一工作/任务详情（含四节点进度、时间线、关联录音、同事回复、`allowedActions`） |
| `POST` | `/v2/items/:ref/actions` | `operate_tasks` | 执行办结/忽略/恢复/暂缓/请示处理/停止或重试工作（带幂等键＋乐观锁） |
| `POST` | `/v2/items/:ref/supplements` | `operate_tasks` | 对明确绑定的已有工作追加文字补充说明 |
| `GET` | `/v2/receipts/:key` | `operate_tasks` | 弱网断连后安全回查操作权威回执 |
| `POST` | `/v2/commands` | `dispatch_voice` | 手机文字/键盘听写快捷交办（与录音豆走同一意图识别与风控管线） |
| `POST` | `/v2/commands/search` | `read_work` | 「录音」页筛选/全文检索/分页（区分原音频是否仍在保留期） |
| `GET` | `/v2/commands/:id` | `read_work` | 单条录音详情、完整转写、处理状态与关联 `CommandLink` 列表 |
| `POST` | `/v2/commands/:id/promote` | `dispatch_voice` | 将一条普通归档录音转为新交办指令（保留原归档、重新过风控） |
| `POST` | `/v2/intents/:id/{confirm,discard}` | `dispatch_voice` | 确认/放弃符合授权边界的结构化待确认意图（R4 财务审批永远不可走此接口） |
| `GET` | `/local/desktop/bean-feed` | 仅本机回环 + 独立本地令牌 | 专供 `frank-operations` 桌面后台读取录音豆通道状态、来源关联与签发一次性配对二维码 |

### 6.2 V2 签名契约升级（解决 V1 元数据未入签缺口）
- 所有 `/v2/*` 必须带 `X-Bean-Sig-Version: v2`，规范串升级为 **7 行 `\n` 拼接**，将查询参数与业务关键头摘要一并绑定：
  ```text
  v2
  <METHOD_UPPER>
  <PATH_WITH_SORTED_QUERY>
  <X-Bean-Timestamp>
  <X-Bean-Nonce>
  <X-Bean-Device-Id>
  <X-Bean-Body-And-Meta-Sha256>
  ```
- 其中音频上传接口 `PUT /v2/commands/:id/audio` 将 `recordingId`、`recordedAt`、`durationMs`、`mode` 规范化后与音频字节哈希合并参与签名，彻底堵住中间链路篡改录音模式（如把 `note` 改为 `command`）的风险。
- **三层权限分离**：设备已配对 ≠ 拥有全部写权限；每次操作均由服务端独立校验「服务端功能开关 × 设备 Scope × 事项当前允许动作」。

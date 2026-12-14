# VibeBean 2.0 · P1 冻结开发契约（Node `bridge-server` × Swift `FrankBeanCore` 唯一事实源）

> 本文件在 P1 并行开发启动前冻结，作为 `bridge-server`（Node.js 24 + Python 投影器）与 `ios-app/Sources/FrankBeanCore`（Swift 5 / iOS 18）严格对齐的接口、签名、字段、错误码与回归测试向量契约。任何实现不得偏离以下约定；若发现与现有代码矛盾，必须先停下报告。

---

## 1. 版本兼容与公共安全约束
1. **100% 保留 V1 端点**：`GET /health`、`PUT /v1/commands/:commandId/audio`、`GET /v1/commands/:commandId`、`POST /v1/commands/:commandId/cancel` 行为、字段与测试保持零破坏。
2. **全部 V2 端点（`/v2/*`）公共规则**：
   - 仅监听 `127.0.0.1:3196`（公网经独立加密隧道暴露）。
   - 拒绝任何含 `Origin` 请求头或 trailer 的请求（返回 `403 { "error": "BROWSER_ORIGIN_NOT_ALLOWED" }`）。
   - 拒绝重复的 `x-bean-*` 或 `content-type` 请求头（返回 `400 { "error": "DUPLICATE_HEADER" }`）。
   - JSON 请求体上限：`256 * 1024` 字节（256 KiB）；音频上传沿用 `10 * 1024 * 1024` 字节（10 MiB）。
   - 响应头统一含 `content-type: application/json; charset=utf-8` 与 `cache-control: no-store`。

---

## 2. V2 签名算法契约（7 行规范串，Node 与 Swift 逐字节一致）

所有需要鉴权的 `/v2/*` 接口（除 `POST /v2/pairing/exchange` 使用一次性票据外）必须携带：
- `X-Bean-Sig-Version`: 固定 `"v2"`
- `X-Bean-Device-Id`: `^[a-zA-Z0-9._-]{3,64}$`
- `X-Bean-Timestamp`: 13 位 Unix 毫秒时间戳 `^\d{13}$`（允许 `±300_000` ms）
- `X-Bean-Nonce`: `^[a-zA-Z0-9-]{16,64}$`（服务端 `nonces` 表去重 10 分钟）
- `X-Bean-Body-Sha256`: 64 位小写十六进制，为请求体原始字节的 SHA-256（空体为 `e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855`）
- `X-Bean-Signature`: 64 位小写十六进制 `HMAC-SHA256(UTF8(deviceSecret), canonicalString)`

**`canonicalString` 固定为 7 行 `\n` 拼接**（末尾无多余换行）：
```text
v2
<METHOD_UPPER>
<PATH_WITH_SORTED_QUERY>
<X-Bean-Timestamp>
<X-Bean-Nonce>
<X-Bean-Device-Id>
<X-Bean-Body-Sha256>
```
- `<PATH_WITH_SORTED_QUERY>`：
  - 若无查询参数，就是纯路径（例如 `/v2/home`，**不含部署前缀**，如经反向代理 `/bean/v2/home` 转发到本机 `/v2/home`，签名永远基于桥接本机路由 `/v2/...`，与 V1 保持完全一致）。
  - 若有查询参数，按 key 字典序、再按 value 字典序升序排列并用 `RFC3986` 百分号编码拼接 `?k1=v1&k2=v2`。
  - **实践约定**：所有筛选/搜索/同步接口优先使用 `POST` + JSON Body，避免查询串编码歧义。

### 跨语言测试向量（Golden Vector，Node 与 Swift 必须共同通过单测）
- `deviceSecret`: `"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"`
- `method`: `"GET"`
- `pathWithSortedQuery`: `"/v2/home"`
- `timestamp`: `"1797220000000"`
- `nonce`: `"nonce-v2-golden-0001"`
- `deviceId`: `"iphone-noah-15"`
- `bodySha256`: `"e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"`
- `canonicalString`:
  `"v2\nGET\n/v2/home\n1797220000000\nnonce-v2-golden-0001\niphone-noah-15\ne3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"`
- 预期 `X-Bean-Signature`（已实算验证）：
  `"3f4903619c7c837c46f764cfe4dc6318e6b351744c74bca94964865b4117b57a"`

---

## 3. 授权 Scope 与一次性扫码换证

### 3.1 设备 Scope 枚举
- `read_work`：读取首页聚合、工作列表/详情、录音历史、增量同步
- `operate_tasks`：P2 启用，执行受控办结/暂缓/恢复/忽略/请示处理/补充
- `dispatch_voice`：发送录音豆音频、文字快派与普通录音转交办

向后兼容：`bridge.json` 中已登记的既有 `devices` 在迁移启动时默认授予 `["read_work", "dispatch_voice"]`（P1 阶段默认不含 `operate_tasks`，可由配置显式开启）。

### 3.2 `POST /v2/pairing/exchange`（免设备签名，使用一次性 5 分钟票据）
- 请求体：`{ "ticket": "<64-hex-or-base64url>", "deviceName": "Noah iPhone 15" }`
- 校验：校验 `sha256(ticket)` 存在于 `pairing_tickets`、未过期且 `consumedAt IS NULL`；事务内原子消费并签发全新随机 `deviceId` + 64 位小写 hex `deviceSecret`，写入 `device_grants`。
- 成功响应 `200`：
  ```json
  {
    "ok": true,
    "deviceId": "ios-a1b2c3d4e5f6",
    "deviceSecret": "<64-lowercase-hex>",
    "scopes": ["read_work", "dispatch_voice"],
    "issuedAt": "2026-12-14T00:00:00.000Z"
  }
  ```
- 失败码：`401 PAIRING_TICKET_INVALID` / `410 PAIRING_TICKET_EXPIRED` / `409 PAIRING_TICKET_USED`。

---

## 4. P1 全部 V2 端点与 JSON Schema

### 4.1 `GET /v2/capabilities`（需 `read_work`）
```json
{
  "ok": true,
  "service": "frank-bean-bridge",
  "apiVersion": "v2",
  "adapter": "voice_bridge",
  "deviceId": "iphone-noah-15",
  "scopes": ["read_work", "dispatch_voice"],
  "features": {
    "unifiedRead": true,
    "taskActions": false,
    "quickDispatch": false,
    "desktopFeed": true
  },
  "serverTime": "2026-12-14T00:00:00.000Z"
}
```

### 4.2 `SourceStatus` 公共结构（严禁缺源造假 0）
```json
{
  "commitments": "fresh",
  "works": "fresh",
  "escalations": "fresh",
  "approvals": "fresh",
  "commands": "fresh"
}
```
合法枚举：`"fresh" | "stale" | "unavailable" | "unauthorized"`。

### 4.3 `UnifiedItem` 公共结构（四态分离 + 多版本号分列）
```json
{
  "itemRef": "cm:commitment_0123456789abcdef0123456789abcdef",
  "kind": "commitment",
  "bucket": "decision",
  "title": "新品方案需要确认最终交付日期",
  "summary": "林晨已回复两个备选日期，等待你拍板",
  "origin": "bean",
  "nextActor": "owner",
  "counterparty": "林晨",
  "dueText": "今天到期",
  "overdue": false,
  "needsAttention": true,
  "statusStages": {
    "audioState": "received",
    "workState": "ready",
    "deliveryState": "succeeded",
    "closureState": "needs_decision"
  },
  "progressStage": 3,
  "progressLabel": "等你拍板",
  "versions": {
    "businessVersion": 12,
    "trackingVersion": 4,
    "contentVersion": null,
    "viewRevision": "sha256-short-rev"
  },
  "allowedActions": ["open_feishu"],
  "linkedCommandIds": ["550e8400-e29b-41d4-a716-446655440000"],
  "authority": "frank",
  "syncState": "synced",
  "updatedAt": "2026-12-14T00:00:00.000Z"
}
```
严格枚举约束：
- `kind`: `"commitment" | "work" | "escalation" | "voice_intent" | "approval_summary"`
- `bucket`: `"decision" | "active" | "waiting" | "parked" | "completed" | "ignored"`
- `origin`: `"bean" | "app_text" | "feishu" | "agent" | "schedule" | "other"`
- `nextActor`: `"owner" | "frank" | "colleague" | "none"`
- `statusStages.audioState`: `"none" | "recording" | "uploading" | "received" | "failed" | "expired"`
- `statusStages.workState`: `"none" | "queued" | "running" | "ready" | "waiting_input" | "failed" | "cancelled"`
- `statusStages.deliveryState`: `"none" | "sending" | "succeeded" | "unknown" | "failed" | "quiet"`
- `statusStages.closureState`: `"none" | "tracking" | "waiting_peer" | "needs_decision" | "parked" | "verified_complete" | "owner_closed" | "cancelled" | "ignored"`
- `authority`: `"frank" | "bridge" | "approval_readonly"`
- `syncState`: `"synced" | "pending_sync" | "unknown"`

### 4.4 `VoiceCommandSummary` 公共结构
```json
{
  "commandId": "550e8400-e29b-41d4-a716-446655440000",
  "mode": "command",
  "status": "completed",
  "riskLevel": "R1",
  "durationMs": 8420,
  "recordedAt": "2026-12-14T00:00:00.000Z",
  "createdAt": "2026-12-14T00:00:10.000Z",
  "updatedAt": "2026-12-14T00:00:16.000Z",
  "transcriptPreview": "帮我查一下上周北美渠道毛利",
  "transcriptFull": null,
  "replyPreview": "上周北美毛利...",
  "errorCode": null,
  "audioAvailable": true,
  "linkedItemRefs": ["cm:commitment_..."]
}
```
注：列表接口 `transcriptFull` 为 `null`（省带宽），详情接口 `GET /v2/commands/:id` 返回完整脱敏转写正文（`note` 模式返回完整归档文本）。

### 4.5 `GET /v2/home`（需 `read_work`）
```json
{
  "ok": true,
  "checkedAt": "2026-12-14T00:00:00.000Z",
  "cursor": "1042",
  "counts": {
    "decision": 2,
    "active": 3,
    "waiting": 4,
    "parked": 1,
    "completed": 18,
    "needsCheckCommands": 1
  },
  "recentCommands": [],
  "decisionItems": [],
  "activeItems": [],
  "approvalSummary": {
    "available": true,
    "pendingCount": 1,
    "todayAutoCount": 2,
    "items": []
  },
  "sourceStatus": {
    "commitments": "fresh",
    "works": "fresh",
    "escalations": "fresh",
    "approvals": "fresh",
    "commands": "fresh"
  },
  "warnings": []
}
```
重要约束：若 `commitments` 或 `works` 为 `unavailable`，对应计数必须返回 `null`，绝不填 `0`！

### 4.6 `POST /v2/sync`（需 `read_work`）
- 请求体：`{ "cursor": "1042", "limit": 100, "collections": ["items", "commands"] }`（`cursor` 可为空或 `"0"` 表示首次全量）
- 响应体：
  ```json
  {
    "ok": true,
    "nextCursor": "1045",
    "cursorResetRequired": false,
    "hasMore": false,
    "changes": [
      { "seq": 1043, "collection": "items", "ref": "cm:...", "eventType": "upsert", "item": {} }
    ],
    "removedRefs": [],
    "sourceStatus": { "commitments": "fresh", "works": "fresh", "escalations": "fresh", "approvals": "fresh", "commands": "fresh" },
    "checkedAt": "2026-12-14T00:00:00.000Z"
  }
  ```

### 4.7 `POST /v2/items/search`（需 `read_work`）
- 请求体：`{ "bucket": "all|decision|active|waiting|parked|completed|ignored", "origin": "all|bean|feishu|agent|other", "query": "", "limit": 50, "offset": 0 }`
- 响应体：`{ "ok": true, "items": [], "total": 27, "hasMore": false, "sourceStatus": {}, "checkedAt": "..." }`

### 4.8 `GET /v2/items/:itemRef`（需 `read_work`）
- 响应体：
  ```json
  {
    "ok": true,
    "item": { ...UnifiedItem },
    "goal": "完整脱敏工作目标",
    "latestReply": "最新脱敏回复或同事进展",
    "milestones": [
      { "id": "m1", "at": "2026-12-13T10:00:00.000Z", "actor": "Frank", "badge": "进展更新", "title": "已联系负责人", "detail": "...", "state": "done" }
    ],
    "linkedCommands": [],
    "linkedEscalation": null,
    "peerFollowup": null,
    "warnings": []
  }
  ```

### 4.9 `POST /v2/commands/search` & `GET /v2/commands/:commandId`（需 `read_work`）
- `POST /v2/commands/search` 请求体：`{ "mode": "all|command|note", "filter": "all|needs_check|active|completed", "query": "", "limit": 50, "offset": 0 }`
- 返回 `{ "ok": true, "commands": [...VoiceCommandSummary], "total": 12, "hasMore": false }`
- `GET /v2/commands/:commandId` 返回 `{ "ok": true, "command": { ...VoiceCommandSummary, "transcriptFull": "..." }, "linkedItems": [...UnifiedItem] }`

### 4.10 本机桌面只读接口（仅 `127.0.0.1` + 独立本地头 `X-Bean-Local-Token`）
- `GET /local/desktop/bean-feed`：返回 `{ "ok": true, "service": "frank-bean-bridge", "adapter": "...", "todayCount": 3, "needsCheckCount": 1, "recentCommands": [...], "commandLinks": [...] }`（脱敏摘要，不含音频字节与密钥）。
- `POST /local/desktop/pairing-ticket`：生成 5 分钟一次性 `ticket` 与过期时间，供桌面工作台渲染配对二维码。

### 4.11 P2 权威任务动作 `POST /v2/items/:itemRef/actions`（需 `operate_tasks`）
- 请求体：
  ```json
  {
    "action": "complete|ignore|reopen|park|resume|resolve|cancel_escalation|supplement|cancel_work|retry_work",
    "idempotencyKey": "act_550e8400e29b41d4a716446655440000",
    "expectedVersion": 12,
    "expectedTrackingVersion": 4,
    "expectedContentVersion": 73,
    "note": "可选说明（<= 400 字符）",
    "text": "supplement 动作必填正文（1..2000 字符）",
    "reason": "park 动作可选原因（<= 200 字符）",
    "sourceCommandId": "可选关联录音 UUID（仅 supplement 写入已验证 command_links）"
  }
  ```
- 严格版本锁映射（由服务端二次校验，绝不混用）：
  - `complete` / `ignore` / `reopen`（`cm:*`）→ 校验 `expectedVersion`（=`businessVersion`），转发 `3094 POST /workbench/api/closure/commands` (`operation: "settle_commitment"`, `commitmentRef`, `action`, `expectedVersion`, `note`, `idempotencyKey`)；
  - `park` / `resume`（`cm:*`）→ 校验 `expectedTrackingVersion`（=`trackingVersion`），转发 `3094 POST /workbench/api/closure/commands` (`operation: "park"|"resume"`, `commitmentRef`, `expectedTrackingVersion`, `reason?`, `idempotencyKey`)；
  - `resolve` / `cancel_escalation`（`esc:*`）→ 校验 `expectedContentVersion`（=`contentVersion`），转发 `3094 POST /workbench/api/closure/commands` (`operation: "resolve_escalation"`, `code`, `action: "resolve"|"cancel"`, `expectedVersion: expectedContentVersion`, `note`, `idempotencyKey`)；
  - `supplement`（`wk:*` 或具备已关联 `linkedWorkId` 的 `cm:*`，且工作处于 3094 `isWorkSupplementable` 状态 `ready|failed|blocked|waiting_input|cancelled`）→ 校验 `expectedVersion`（对 `wk:*` 为 `item.versions.businessVersion`，对 `cm:*` 为详情返回的 `linkedWorkVersion`，绝不混用跟进自身的 `businessVersion`），转发 `3094 POST /workbench/api/works/:workId/supplement` (`{ expectedVersion, text, idempotencyKey }`)；`GET /v2/items/:itemRef` 详情对象新增可选字段 `"linkedWorkId": "work_..." | null` 与 `"linkedWorkVersion": 32 | null`；
  - `cancel_work`（`wk:*` 且状态为 `queued|running`）→ 校验 `expectedVersion`，转发 `3094 POST /workbench/api/works/:workId/cancel` (`{ expectedVersion }`)；
  - `retry_work`（`wk:*` 且处于 3094 `isWorkResumable` 状态 `failed|blocked`，且 `deliveryState !== "unknown"`）→ 校验 `expectedVersion`，转发 `3094 POST /workbench/api/works/:workId/resume` (`{ expectedVersion, idempotencyKey }`)；当 `deliveryState === "unknown"` 时拒绝 `retry_work`（`409 DELIVERY_UNKNOWN_RETRY_BLOCKED`）；
  - `ap:*`（正式审批）永久返回 `403 APPROVAL_ACTION_FORBIDDEN`。
- 成功响应（200）：
  ```json
  {
    "ok": true,
    "duplicate": false,
    "action": "complete",
    "itemRef": "cm:commitment_...",
    "item": { ...UnifiedItem },
    "undoAction": "reopen",
    "message": "已标记为办结"
  }
  ```
- 冲突与错误：
  - `409 VERSION_CONFLICT`（`{ "ok": false, "error": "VERSION_CONFLICT", "item": ...最新投影或null }`）
  - `409 IDEMPOTENCY_CONFLICT`（同一 `idempotencyKey` 但请求内容不同）
  - `503 WORKBENCH_UNCONFIGURED` / `503 WORKBENCH_UNREACHABLE`（未配置或 3094 不可达）

### 4.12 P2 快捷文字交办 `POST /v2/dispatch`（需 `dispatch_voice`）
- 请求体：
  ```json
  {
    "text": "帮我记一下，周五前核对新品样品寄出进度",
    "mode": "auto|query|todo",
    "dueDate": "2026-12-18",
    "idempotencyKey": "dsp_550e8400e29b41d4a716446655440000"
  }
  ```
- 路由规则（零改 `frank-dsh` 3094，严格保持 V1 `risk-guard.mjs` 行为不变）：
  1. **R4（审批/资金/破坏性）及一切对外联系/外发/非本人写操作**：永久不自动执行，返回 `outcome: "needs_confirmation"`；
  2. **仅限本人的待办候选卡**（`mode === "todo"` 或 `mode === "auto"` 识别为本人待办/提醒/记任务，且不含任何 R4 或对外联系/外发词；长度严格校验 `2..500` 字符，超长返回 `400 TEXT_TOO_LONG_FOR_TODO` 不静默截断）：开启独立一次性 Voice Bridge 会话调用 `POST /api/voice/meetings/finalize` 生成 `owner_todo` 确认卡发至飞书私聊（不直接执行副作用），返回 `outcome: "candidate_card_sent"`（`dry_run` 返回 `"dry_run"`）；
  3. 其余 R0–R2 查证与起草（长度 `2..2000` 字符）走只读 Voice Bridge 查询，返回 `outcome: "answered"` 与脱敏 `reply`。
- 成功响应（200）：
  ```json
  {
    "ok": true,
    "duplicate": false,
    "outcome": "answered|candidate_card_sent|needs_confirmation|dry_run",
    "riskLevel": "R1",
    "reply": "脱敏回复或说明（可为 null）",
    "finalizationId": null,
    "reviewPackageId": null,
    "publishStatus": null,
    "message": "面向用户的一句话大白话回执"
  }
  ```

### 4.13 P2 笔记录音转交 `POST /v2/commands/:commandId/promote`（需 `dispatch_voice`）
- 请求体：`{ "mode": "auto|query|todo", "dueDate": null, "idempotencyKey": "..." }`
- 校验 `commandId` 归属当前 `deviceId` 且有非空转写正文，沿用 `4.12` 的风控、幂等与分流管线执行，返回同结构 `QuickDispatchResponse`（并附 `sourceCommandId`）。

---

## 5. 脱敏与隐私红线（单测强制验证）
所有 `/v2/*` 与 `/local/desktop/*` 响应在序列化前必须通过严格清洗，单测必须验证以下内容 **0 出现**：
- 飞书内部 ID：`ou_[A-Za-z0-9_-]+`、`oc_[A-Za-z0-9_-]+`、`om_[A-Za-z0-9_-]+`、`cli_[A-Za-z0-9_-]+`
- 凭据与密钥：`Bearer ...`、`sk-...`、`ghp_...`、设备密钥、`transportSecret`、`voiceBridgeSecret`
- 本机绝对路径：`/Users/...`、`/private/...`、`file://...`
- 内部角色代号：`Drucker` / `Buffett` / `Linus` / `Clara` / `Orson` / `负责搭档`
- 审批表单原文与签核令牌（`approval_tokens` / 表单明细绝不读取、绝不下发）。

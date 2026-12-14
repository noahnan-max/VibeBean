# Frank × 安克录音豆（D3200）零触屏语音通道 · 合并架构与接口契约

> 本文件为 Antigravity 架构方案与 Codex (`gpt-6.3-astra`, `max`, `read-only`) 独立第二意见合并定案，作为后端 `bridge-server/` 与移动端 `ios-app/` 的统一实现契约。

## 1. 双视角合并记录（Antigravity × Codex）

### 双方完全一致
1. **零修改线上 `frank-dsh`**：保持 `~/.local/share/frank-dsh/current` 与 `releaseIntegrity: verified` 完好，不改 Frank SQLite、不启第二个飞书消费者。
2. **双组件独立架构**：轻量原生 iOS App（`FrankBean`，SwiftUI + `OpenBeanKit` Apache-2.0）+ Mac mini 独立旁挂服务（`frank-bean-bridge`，Node.js 24，仅监听 `127.0.0.1:3196`）。
3. **停录整段 BLE 拉取（首版不走实时流）**：彻底避免实时流丢掉开头 0.7–3 秒关键否定词（“不要 / 取消 / 先别”）。
4. **Mac mini 本地离线 Whisper 转写**：复用 `~/.local/share/frank-dsh/asr-venv/bin/python` 与本地 `faster-whisper-base` 模型，加中文业务热词提示与静音过滤，音频不出私域。
5. **安全、幂等与豆内保护**：豆内默认**不自动删除**；单指令唯一 `commandId` + `audioSha256` + HMAC 签名 + 5 分钟防重放；语音**绝不自动执行 R3/R4 高风险写操作或财务审批**。

### 采纳 Codex 的关键工程修正
1. **修复 `18/82` 暂停与停录混为一谈**：`OpenBeanKit/Session.swift` 当前将 `00`（停止）与 `02`（暂停）均归为 `.recordingStopped`。`FrankBeanCore` 必须检查原始帧载荷，仅 `18/82 00` 触发停录拉取；并尽早注册 BLE 原始事件监听，避免后台恢复窗口漏收 `1A/06`。
2. **两阶段网络上传**：停录下载完成后，先在当前 BLE 后台窗口用常规 `URLSession` 即时上传（低延迟）；失败/超时再降级到持久化的 `URLSessionConfiguration.background` 文件上传任务（弱网/电梯离线补偿）。
3. **严格音频完整性门槛**：不同于休闲会议笔记允许补静音，语音指令拉取若发现缺帧、文件头 `fileId` 不匹配或缺少 `1A/0A` 结束包，必须重试或转入待核对，严禁把残缺音频送给 Frank。
4. **传输签名时效与业务时效分离**：每次重试上传时用当前时间重新计算 HMAC 签名，而 `X-Bean-Recorded-At` 保留原始录音时间；服务端对超过业务有效期（默认 2 小时）的延迟录音标为 `expired_manual_review`，避免隔夜旧语音突然自动执行。
5. **官方飞书录音豆共存策略**：暂不解绑官方飞书（以免作废赠送的 6 个月飞书 AI 权益），仅在 iPhone 系统设置里暂停飞书的蓝牙权限以避免单连接抢占。
6. **复用已启用的 `frank-dsh` Voice Bridge**：本机实测 `http://127.0.0.1:3094/health` 已确认 `voiceBridge.enabled === true`，MVP 默认接入其安全的个人只读通道（`/api/voice/owner-grant` + `/api/voice/sessions` + `/api/voice/research` + `/api/voice/research/status`），并将结果回传至 Noah 与 Frank 的飞书私聊。

### 务实取舍（不采纳项与保留项）
- **5G 远程通道保持传输无关（不锁死 Tailscale）**：Codex 倾向首选 Tailscale，但考虑到国内 iPhone 用户常驻代理 VPN（Shadowrocket/Surge/Stash）时与 Tailscale 存在 iOS 单 VPN 互斥冲突，本工程在应用层做好强 HMAC 鉴权与防重放，对远程通道保持标准 HTTPS URL 可配置。本地联调先走局域网；正式 5G 外网方案（Cloudflare Tunnel `bean.noahnan.cloud` vs Tailscale Serve）留待本地联调验收后由 Noah 拍板启用。
- **支持可插拔 Frank 适配层**：默认 `voice_bridge`（零风险安全只读 + 飞书私聊回传）；同时代码预留显式开关的 `feishu_user_dm` 适配器骨架（默认关闭，待后续实机单聊验证与安全护栏确认后再开启）。

---

## 2. 统一 HTTP 与签名契约（iOS ↔ Mac mini `127.0.0.1:3196`）

### 公共安全要求
- 仅监听 `127.0.0.1:3196`（远程暴露必须经独立加密隧道）。
- 拒绝任何含 `Origin` 请求头的浏览器请求（返回 `403 BROWSER_ORIGIN_NOT_ALLOWED`）。
- 请求体上限：`10 * 1024 * 1024` 字节（10 MB）。
- 仅接受 `OggS` 文件头合法音频。

### 签名算法（所有 `/v1/*` 接口必须携带）
必需请求头：
- `X-Bean-Device-Id`: 已登记设备 ID（如 `iphone-noah-15`，`^[a-zA-Z0-9._-]{3,64}$`）
- `X-Bean-Timestamp`: 当前发送时的 Unix 毫秒时间戳（`^\d{13}$`，服务端允许 `±300_000` ms 窗口）
- `X-Bean-Nonce`: 唯一随机字符串（`^[a-zA-Z0-9-]{16,64}$`，服务端防重放缓存 10 分钟）
- `X-Bean-Body-Sha256`: 请求体原始字节的 SHA-256 小写十六进制（空请求体为 `e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855`）
- `X-Bean-Signature`: 64 位小写十六进制 `HMAC-SHA256(deviceSecretHexBytesOrUtf8, canonicalString)`
  - 为确保 Node.js 与 Swift 完全一致，约定：`deviceSecret` 为 64 位小写十六进制字符串，HMAC 密钥直接取 `UTF-8` 字节编码。
  - `canonicalString` 固定为 6 行 `\n` 拼接：
    ```text
    <METHOD_UPPER>
    <PATH_ONLY_NO_QUERY>
    <X-Bean-Timestamp>
    <X-Bean-Nonce>
    <X-Bean-Device-Id>
    <X-Bean-Body-Sha256>
    ```

### 端点列表

1. **`GET /health`**（免鉴权，仅进程存活状态，不含任何密钥或私人信息）
   - `200`: `{ "status": "running", "service": "frank-bean-bridge", "adapter": "voice_bridge|dry_run|feishu_user_dm", "queue": { "queued": 0, "processing": 0, "completed": 0, "failed": 0 } }`

2. **`PUT /v1/commands/:commandId/audio`**
   - `:commandId`: UUID 格式（`^[0-9a-fA-F-]{16,64}$`）
   - `Content-Type`: `audio/ogg`
   - 附加元数据头：
     - `X-Bean-Recording-Id`: 录音豆 `fileId`（正整数字符串）
     - `X-Bean-Serial-Hash`: 录音豆序列号 SHA-256 前 16 位小写 hex（可选）
     - `X-Bean-Recorded-At`: ISO-8601 UTC 时间字符串（用于业务过时判断，默认 > 7200 秒标为 `expired_manual_review`）
     - `X-Bean-Duration-Ms`: 整数毫秒（服务端同时以 `ffprobe` 为准校验）
     - `X-Bean-Mode`: `command`（默认）或 `note`（仅归档不发 Frank）
   - 响应：
     - 首次接收并落盘校验通过：`202` `{ "ok": true, "commandId": "...", "duplicate": false, "status": "queued", "audioSha256": "..." }`
     - 相同 `deviceId + commandId` 且 `audioSha256` 一致：`200` `{ "ok": true, "commandId": "...", "duplicate": true, "status": "<current_status>", "audioSha256": "..." }`
     - 相同 `deviceId + commandId` 但 `audioSha256` 不同：`409` `{ "error": "COMMAND_AUDIO_CONFLICT" }`

3. **`GET /v1/commands/:commandId`**
   - 响应：`200` `{ "ok": true, "commandId": "...", "status": "queued|transcribing|dispatching|completed|ignored_silence|expired_manual_review|needs_confirmation|failed|cancelled", "mode": "command|note", "durationMs": 10000, "transcriptPreview": "...", "replyPreview": "...", "riskLevel": "R0|R1|R2|R3|R4|null", "errorCode": null, "createdAt": "...", "updatedAt": "..." }`

4. **`POST /v1/commands/:commandId/cancel`**
   - 响应：`200` `{ "ok": true, "commandId": "...", "status": "cancelled|completed", "cancelled": true }`

## 3. 安全与风险分级规则（`risk-guard.mjs`）
- **R0 / R1 / R2**：公开查询、个人日程/任务/经营数据只读查询、起草草稿 → 走 `voice_bridge` 个人只读通道自动回复并推入 Noah 私聊。
- **R3 / R4（高风险/审批拦截图层）**：命中裸审批口令（“同意 / 批准 / 通过 / 拒绝 / 驳回”）或涉及付款、转账、删数据、发外部消息、生产发布、改权限 → 绝不自动执行写操作，标为 `needs_confirmation`，在飞书私聊明确展示转写原文与风险提示，要求 Noah 在飞书内人工确认。

## 4. 不可逆/部署项（开发完本地验收后再请 Noah 确认）
1. 正式 5G 远程通道选择（Cloudflare Tunnel `bean.noahnan.cloud` vs Tailscale Serve）。
2. 是否将 `frank-bean-bridge` 安装为 Mac mini 常驻 `LaunchAgent` 并指向真实 `frank-dsh` + 飞书私聊。
3. 将编译签名的 `FrankBean.app` 安装到 Noah 的 `iPhone 15`（需手机在附近解锁信任一次）。

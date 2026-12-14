# Frank Bean Bridge

这是 Mac mini 的独立本机服务。移动端接口、设备签名和风险分级沿用 [架构契约第 2、3 节](../ARCHITECTURE.md)。进程只监听 `127.0.0.1:3196`，只使用自己的 SQLite 数据库，不消费飞书消息。没有安装、开机启动或远程暴露步骤。

## 运行条件

- Node.js 24，使用内置 `node:sqlite`。无需安装 npm 包。
- 使用 `/opt/homebrew/bin` 下的 ffprobe 和 FFmpeg。离线转写默认使用 `~/.local/share/frank-dsh/asr-venv/bin/python`。模型目录默认候选为 `~/.local/share/frank-dsh/models/faster-whisper-base`，初始化时可用 `--model-path` 指定实际位置。模型须在本机，禁用联网下载。
- 运行数据使用独立的属主私有目录，禁止将配置、配对文件、数据库和录音提交到仓库。

## 本地试运行

以下命令在 `bridge-server/` 下运行。先由运行者设置 `BEAN_DIR` 和 `BEAN_MODEL`，分别指向私有运行目录和离线模型目录。示例显式选用 `dry_run`，只做本地转写和风险判断。

```sh
node src/cli.mjs init-config --dir "${BEAN_DIR:?}" --device-id iphone-test --adapter dry_run --model-path "${BEAN_MODEL:?}"
node src/cli.mjs serve --dir "${BEAN_DIR:?}"
node src/cli.mjs health
```

初始化独占创建 `bridge.json` 与 `pairing.json`，两者均含设备密钥，权限为 `0600`，目录为 `0700`。命令行不会打印密钥。配对字段为 `baseUrl`、`deviceId`、`deviceSecret`。默认回环地址仅供本机使用，手机需要单独批准的可达地址。重试相同录音时沿用设备 ID、指令 ID、原始文件与录音时间，重新生成传输时间戳、随机数和签名。录音时间和模式等元数据不在六行签名中，跨机传输须使用受保护的链路。

## 对接边界

| 适配器 | 行为 |
| --- | --- |
| `voice_bridge`（默认） | 在本机 3094 申请授权及会话。查询只接受个人受众、版本一致且允许 `owner_dm` 的结果。V2 本人待办另开一次性会话生成确认卡。 |
| `dry_run` | 语音与快派只在本地演练。工作台写入有独立开关，纯本地演练时请留空 `workbenchProxyPath` 及其环境变量。 |
| `feishu_user_dm` | 默认禁止。显式设置 `feishuUserDmEnabled` 为 true 后仍为骨架，普通请求返回未实现，高风险请求只生成确认提示。 |

真实对接需另行授权。运行时由宿主注入 `FRANK_BEAN_TRANSPORT_SECRET`，若使用独立语音密钥则同时注入 `FRANK_BEAN_VOICE_SECRET`，否则按契约派生。语音适配器不读取 Frank 的配置或密钥文件。专用设备完成签名校验后按单人使用申请私密会话，不提供声纹识别。查询会话失效、找不到或过期时只重新申请一次。HTTP 429 或调研繁忙时返回 `VOICE_RESEARCH_BUSY`，不续期重试。

除 `dry_run` 外，初始化和启动均要求以下四项。已有配置需补齐后才能启动。

| 初始化参数 | 配置字段 | 用途 |
| --- | --- | --- |
| `--profile` | `profile` | 固定飞书机器人配置 |
| `--owner-audience-id` | `ownerAudienceId` | 本人私聊的 `oc_` 会话 ID，唯一发送目标 |
| `--owner-actor-id` | `ownerActorId` | 本人在该应用下的 `ou_` Open ID，仅用于核验 |
| `--expected-tenant-key` | `expectedTenantKey` | 预期租户标识 |

每次发送前以机器人身份[查询会话信息](https://open.feishu.cn/document/uAjLw4CM/ukTMukTMukTM/reference/im-v1/chat/get.md)，只接受内部单聊、本人 ID 和租户均匹配的结果。若返回了会话 ID、用户 ID 类型或会话状态，也必须匹配。公开文档注明单聊可能缺少 `owner_id`，此时按 `OWNER_DM_UNVERIFIED` 拒发，不降级为按用户 ID 直发。

V1 的 R3/R4 只向本人提示原文、风险和手动确认要求，绝不提交调研或写操作。服务没有批准、执行或确认回调。私聊用纯文本，隐藏敏感字符串和本地路径。用户原话保留人名，助手回复隐藏内部角色。长文本最多展示 4000 字符，确认要求置于开头。核验通过后才持久化发送幂等键，发送后核对机器人回执。核验或投递失败记为 `failed`，回执不明时错误码为 `DELIVERY_UNKNOWN`，需人工核对，重启或重传均不会补发。

## V2 工作台与配对

V1 继续使用原六行签名。V2 的签名首行为 `v2`，请求路径包含按键和值排序、按 RFC 3986 编码的查询串。请求体按原始字节计算 SHA-256。移动端读取要求 `read_work`。任务操作和快派分别检查 `operate_tasks` 和 `dispatch_voice`，正式审批始终只读。

| 私有配置 | 可选的服务环境变量 | 未配置时的行为 |
| --- | --- | --- |
| `frankStateDir` | `FRANK_BEAN_STATE_DIR` | Frank 数据源标为不可用，录音历史仍可用 |
| `workbenchProxyPath` | `FRANK_BEAN_WORKBENCH_PROXY_PATH` | 隐藏工作台写动作，操作返回 `503 WORKBENCH_UNCONFIGURED` |
| `localDesktopToken` | `FRANK_BEAN_LOCAL_DESKTOP_TOKEN` | 两个桌面接口均拒绝访问 |

- `bridge.json` 的显式配置优先。初始化可用 `--frank-state-dir` 指向包含 `work.sqlite` 和 `continuity/` 的目录。投影器使用系统 `python3` 和标准库，检查本人及会话绑定，仅读取包含 WAL 的临时副本。无法验证绑定或读取必要字段时，对应计数为 `null`。审批只展示待处理数量、今日自动处理数量和待处理标题。今日按北京时间计算。
- 桌面端从 IPv4 回环携带独立的 `X-Bean-Local-Token`，读取 `GET /local/desktop/bean-feed` 或调用 `POST /local/desktop/pairing-ticket`。请使用独立随机值并将整个 `/local/` 排除在隧道和反向代理之外。只将 5 分钟一次性票据交给扫码端，手机通过 `POST /v2/pairing/exchange` 换取本机密钥。
- 新登记设备和新扫码设备默认获得 `read_work`、`dispatch_voice` 和 `operate_tasks`。配置中显式指定的 `devices[].scopes` 可缩小范围。重启保留撤销记录，未指定权限时保留已有授权。首次兑换在私有目录创建 `pairing.key`，权限为 `0600`。该文件与数据库中的随机种子共同用于验签，应分开保护。丢失此文件将导致已扫码设备无法验签。
- 录音历史按当前投递绑定及设备隔离，桌面汇总涵盖当前绑定下的设备。只展示已核验的关联。首次同步传空游标或 `"0"`，后续使用同一组集合对应的 `nextCursor`。收到 `cursorResetRequired` 后重新全量读取。变更表只保存引用与修订摘要。缺源时不推断删除，恢复后重新下发。

## P2 操作与快派

- `POST /v2/items/:itemRef/actions` 按[接口契约第 4.11 节](../docs/v2-plan/MOBILE_API_V2.md)校验动作和对应版本。关联工作补充使用详情中的 `linkedWorkVersion`。服务器重新读取本人投影并核验动作，冲突返回最新脱敏事项或 `null`。工作台代理配置为绝对路径，文件须归当前用户所有、权限为 `0600`，包含 `key`、`subjectHash` 和 `origin`。仅向本机 3094 的指定接口发送签名请求。
- `POST /v2/dispatch` 和 `POST /v2/commands/:commandId/promote` 共用风险判断。转交只读本设备和当前绑定的完整正文，不使用预览。高风险、联系他人或其他写入请求直接返回待确认。本人待办只生成一张 `owner_todo` 确认卡，正文须至少两个字符，按 3094 的限制最多 500 个 UTF-16 代码单元。仅标题限制到 64，正文不会截断。只读查询或起草允许 2 到 2000 个字符。
- 所有写请求使用 8 到 100 位字母、数字、下划线或连字符组成的 `idempotencyKey`。本地回执按当前绑定和键去重，记录设备、目标、请求摘要和脱敏结果，保留 30 天。同设备同请求重放返回 `duplicate: true`。可用 `GET /v2/receipts/:idempotencyKey` 回查，需要读取权限及原操作权限。处理中、同键不同请求、结果不明分别返回 409 和对应错误码。结果不明时先核对工作台或飞书，不自动补发。

## 数据与恢复

- 每个 `deviceId + commandId` 对应一条记录。相同哈希复用记录，不同哈希返回冲突。上传和 GET 查询均返回 `audioSha256` 供设备对账。每台设备独立保存已用随机数 10 分钟。临时落盘先登记，核对哈希与 ffprobe 时长后才入队。采用实测时长，偏差超过 1 秒与申报时长 5% 两者中的较大值时拒收。
- `maxCommandAgeSeconds` 默认 7200，接收、出队、转写完成和投递前检查。过期进入人工复核。有效语音少于 300 毫秒或无有效文字则忽略。`initialPrompt` 可设业务热词。转写脚本返回原始音频与纠错后文本的 SHA-256，Node 复核两者。
- 只有一个队列消费者。入库时保存适配器和上述四项配置按表格顺序组成的 JSON 数组的 SHA-256。重启恢复和派发前都会核对。配置变动或旧库缺少绑定时，未完成的队列任务进入 `expired_manual_review`，错误码为 `DELIVERY_BINDING_CHANGED`。升级保留原有终态和幂等记录。重启清理未入库的暂存音频，只恢复绑定一致且未尝试投递的中断任务。
- 取消按设备和指令 ID 登记，保留 30 天。取消先于入库时，收到有效音频后保留取消状态和哈希，立即清理暂存音频。已入库的取消状态仍随指令记录保留。派发中已尝试投递且回执未明时，取消返回 409。已送达的消息保留原状态，含 `needs_confirmation`。
- 每小时检查受管音频。完成、静音、已取消保留 24 小时，失败、过期、待确认保留 7 天。只删除已登记、归属当前用户的普通文件。SQLite 保留幂等记录、状态、错误码、最多 200 字符的摘要和投递状态。V2 新增普通指令的脱敏全文，`note` 仍在本机归档原文。列表的 `transcriptFull` 为 `null`，详情返回脱敏全文。升级前只有预览的普通指令保留预览，全文为 `null`。上述录音数据库记录没有自动过期策略。

## 验证

```sh
node --run check
node --run test
```

测试在本目录下创建和清理临时数据。HTTP 测试用内存双工流连接 Node 客户端与服务端，实际解析请求和响应。外部调研及飞书命令均由测试替身处理。音频测试使用合成 Ogg、真实 FFmpeg、ffprobe 与隔离 Python 进程，语音模型推理使用替身。

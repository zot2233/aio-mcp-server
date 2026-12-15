# AIOMCP 代码总 SPEC v1

- 版本：v1 / 2026-12-14
- 适用仓库：`aio-mcp-server`（AIOMCP），当前工作区（`server.py` 5595 行、`http_transport.py` 923 行、`auth.py` 595 行、`shim.py` 295 行；工作区会被同步工具整体提交，故不锁定 commit，代码基线以文件内容为准）
- 输入依据：`AIOMCP_后端复核.md`、`AIOMCP_N1-N12_修复spec.md`（同目录）；上一轮总裁决 `review/20261213_aiomcp_code_review/`
- 本文性质：**架构与契约总 spec，只描述现状、目标契约与修复路线，不含代码改动**
- 状态口径：PASS / FAIL / UNVERIFIED；无法在 Linux 沙箱证实的 macOS 专有行为一律标 UNVERIFIED
- 约束：不改 `gui/` 现有动画；管理端只在 macOS + Xcode 验证；工具数量口径以运行时 `tools/list` 为准，不以文档数字为准

## 1. 系统定位与设计不变量

AIOMCP 是 macOS 本机上的 MCP 网关：对外暴露单一 Unix socket（可选 HTTP），对内管理 7 个上游 MCP 服务与 1 个进程工具池，统一完成协议转换、排队/并发/互斥调度、凭据托管、工具清单聚合、审计日志与任务票据。

不变量（改动不得破坏）：

| 编号 | 不变量 | 现状 |
|---|---|---|
| INV-1 | 单一入口：下游只认 `~/.config/aisandbox/aio-mcp/server.sock`（可用 `AIO_MCP_SOCK` 覆盖） | PASS |
| INV-2 | 调度线程不做阻塞 I/O（socket/磁盘） | socket 侧 PASS（H1 已修）；磁盘日志仍有同步写 → N8 |
| INV-3 | 工具级/上游级并发上限与互斥组必须由中枢统一裁决，上游自身不假设并发 | PASS |
| INV-4 | 任何任务都可通过 ticket 审计：受理、排队、执行、取消/超时、迟到结果均有终态 | PASS；取消原因码有缺口 → N3 |
| INV-5 | 停用必须可收敛：上游/工具/kill switch 停用后，不再产生新的在途副作用 | 上游 PASS（H3）；工具级缺失 → N1 |
| INV-6 | 凭据只在钥匙串与 `token_env` 注入路径存在，不写入日志、不继承给第三方子进程 | 进程工具 PASS；stdio 上游未隔离 → N4 |
| INV-7 | 管理面与业务面共用同一 socket 与同一鉴权边界（同 UID；HTTP 走 Bearer） | PASS |
| INV-8 | 失败必须可诊断：错误信封带 code/retryable/cause/日志引用；不允许静默丢弃 | 基本 PASS；终答丢帧静默 → N7 |
| INV-9 | GUI 只通过管理接口读写，不直接操作调度器内部结构 | PASS（边界约束） |
| INV-10 | 现有动画与视觉行为冻结，后端改动不得要求 GUI 改动画 | PASS（本 spec 不含 GUI 改动） |

## 2. 架构分层

```
L0 入口层
  ├─ shim.py            下游 stdio MCP ⇄ Unix socket 桥（IDE 侧）
  ├─ HTTP (可选)        http_transport.py：streamable HTTP + SSE，Bearer
  └─ aio_tools.py / GUI / accept.py / deploy_support.py  管理面客户端

L1 协议入口层（server.py）
  handle() → process_message() → dispatch_sync()
  ├─ 下游 JSON-RPC：initialize / tools/* / resources/* / ping / notifications
  ├─ 管理 JSON-RPC：admin/*
  └─ 内建工具：aio_task_status / aio_task_result / aio_cancel / aio_calls / aio_stats …

L2 管理面
  AioServer._admin()：状态、开关、限额、kill switch、OAuth、日志、配置落盘

L3 调度层
  Scheduler(715) + Job(467) + Limits(580) + Mutex 组裁决 + 任务表 TASKS

L4 执行层
  ├─ Upstream(1169)：stdio MCP 子进程（7 个）
  ├─ ProcessPool(669)：本机进程工具池（process_tools.json）
  └─ HttpUpstreamRpc(598，http_transport.py)：HTTP 上游客户端（当前 live 未启用）

L5 凭据层
  auth.py：CredentialStore（钥匙串）/ OAuthRecordStore / OAuthManager(PKCE)

L6 传输设施
  http_transport.py：Outbox（有界异步写）、SSE 会话表、Bearer 校验、超时

L7 观测层
  Logger（JSONL 审计）、TASKS（ticket 表）、active_clients（下游身份）、错误信封
```

依赖方向：L1→L2→L3→L4；L4 只在启动时读 L5；L1/L6 单向依赖 L6 的 `Outbox`/超时工具；L4 不反向依赖 L1。禁止出现 L4→L2 的调用（当前 `Upstream` 仅持有 `scheduler` 引用，符合）。

## 3. 模块边界与职责

| 模块 | 职责 | 对外契约 | 禁止越界 |
|---|---|---|---|
| `server.py` | 协议入口、调度、上游生命周期、管理面、任务表、日志 | Unix NDJSON JSON-RPC；`admin/*`；B 类内建工具 | 不实现 HTTP 细节（交 `http_transport.py`）；不直接操作钥匙串（交 `auth.py`）；不碰 `gui/` |
| `http_transport.py` | HTTP/SSE 传输、Bearer 校验、会话与队列、`Outbox` | `HttpTransport.serve_forever()`、`Outbox`、`write_with_timeout`、`set_*_timeout` | 不做工具路由与调度判决（转调 `hub.dispatch_sync`） |
| `auth.py` | 钥匙串读写、OAuth 记录、PKCE、token 刷新 | `CredentialStore`/`OAuthRecordStore`/`OAuthManager`/`CredentialError` | 不感知调度与工具；不改配置业务字段 |
| `shim.py` | stdio ⇄ Unix 桥；断线重连与 kickstart | `AIO_MCP_SOCK`、launchd label `com.aisandbox.aio-mcp` | 不做排队/重试业务；不改请求体 |
| `aio_tools.py` | 管理 CLI（启停、限额、状态、统计） | 通过 Unix socket 调 `admin/*` | 不直接读写运行时进程内状态 |
| `deploy_support.py` | 配置合并 `merge-config`、就绪 `health-check` | 以“真连接 + initialize 往返”为就绪判据 | 不改运行时独有字段口径 |
| `accept.py` | 端到端验收：双客户端 FIFO、progress、跨上游并行、故障隔离、工具集对齐 | CLI 退出码 | 不作为单元测试替代 |
| `probe.py`/`extract_process_tools.py` | 探针与 `process_tools.json` 生成 | 开发工具 | 不进入运行时热路径 |
| `gui/`（SwiftUI） | 状态展示、开关、日志、OAuth 引导 | 只消费 `admin/*` 结果结构 | 不改后端；不改现有动画 |
| `tests/` | 单测 + Swift 契约测试 + e2e 审计 | unittest / swift | 不依赖外网 |

配置文件：`upstreams.json`（结构基线 + 在役运行时可写）、`process_tools.json`、`clients.json`。状态目录：`~/.config/aisandbox/aio-mcp/`（socket、`oauth_records.json`、JSONL 日志）。

## 4. 接口契约

### 4.1 下游 ⇄ 中枢（Unix NDJSON）

- 传输：`AF_UNIX SOCK_STREAM`，一请求一行 JSON，单行上限 16M 字符（HTTP 侧为 16MB 字节）；超限回 `-32600` 后断开。
- 请求方法：
  - `initialize`（`clientInfo.name/version`、`protocolVersion`）→ 能力与版本；未知版本按支持集合取最大（具体集合见常量，UNVERIFIED 细化）
  - `notifications/initialized`、`notifications/cancelled`（按 request id 反查并取消）
  - `ping`、`tools/list`、`tools/call`、`resources/list`、`resources/read`
- 响应契约：
  - 成功：`{"jsonrpc":"2.0","id":…,"result":{content:[…]}}`
  - 业务失败：**仍是 result**，但 `isError:true`，且 `structuredContent={"ok":false,"error":{code,severity,rule,message,tool,upstream,client_name,client_version,cause,raw,ts,trace_id,log{path,line,ref},retryable,suggestion}}`（`server.py:2744-2791`）
  - 参数/协议失败：JSON-RPC `error` 对象，使用 `-32700/-32602/-32603` 等（`2793-2806`）
- 进度：带 `progressToken` 时发 `notifications/progress`，字段 `ticket/tool/kind/position/eta_sec/eta_p95_sec/estimated/mode/cancellable/started`（`2710-2742`）。
- 内建任务工具（B 类）：`aio_task_status`、`aio_task_result`、`aio_cancel`、`aio_calls`、`aio_stats` 等；**缺失 ticket 必须 `isError:true` 且 `structuredContent.state="missing"`**（N5 补齐中）。
- 管理方法：`admin/status`、`admin/tools`、`admin/set_queue`、`admin/set_display_name`、`admin/set_enabled`、`admin/tool_switches`、`admin/set_tool_enabled(s)`、`admin/set_upstream_tools_enabled`、`admin/schema_stats`、`admin/upstream_status`、`admin/auth_status`、`admin/tool_limit`、`admin/set_tool_limit`、`admin/client_stats`、`admin/error_policy`、`admin/set_error_policy`、`admin/kill_switch`、`admin/aliases`、`admin/logs`、`admin/info`、`admin/http_token_copy`、`admin/oauth_status`、`admin/oauth_begin`、`admin/oauth_revoke`、`admin/oauth_cancel`。
- 身份：Unix 同 UID；`peer_pid` 由 `LOCAL_PEERPID` 获取（macOS 专有，Linux 恒 `None`）；`clientInfo.name` 仅在 Unix 可信连接标记 `client_verified=True`，HTTP 恒 False。

### 4.2 中枢 ⇄ 上游（stdio MCP）

- 每上游一个子进程 + 一条 stdin/stdout 管道；NDJSON；`initialize` 握手超时 30s；调用硬超时按 `upstream.queue.timeout_sec`（live 多为 180s）。
- 请求 id 由中枢生成（`rid`），读线程按 rid 投递；硬超时后任务转 `timeout_pending` 并暂存迟到结果（`LATE_TTL=540`）。
- 上游崩溃：读线程置 `ready=False`，`restart_async/retry_async` 带代号（`lifecycle_gen`）防重入；watchdog 5s 轮询补充拉起。
- 工具清单：`tools/list` 聚合 + `tool_switches` 过滤 + 别名解析；禁用上游不出现其工具。
- 进程池：`process_tools.json` 声明的本机命令，受 `limits.tools.<tool>` 与全局并发约束；stdout 留存 = `outputByteLimit`（默认 2MB）+256KB，stderr 1MB，超出部分读掉不驻留（详见 §6）。

### 4.3 HTTP 传输（可选）

- 入口 `HttpTransport.serve_forever()`；Bearer token 校验（`_check_bearer`），401 带 challenge。
- 限制：body 16MB、SSE 会话 64、SSE 队列 256、SSE TTL 3600s、空闲 600s、读 120s、写 10s。
- 读写经 `Outbox` 异步化，终答阻塞入队有上限。
- 当前在役配置 HTTP 关闭；HTTP 面完整行为 **UNVERIFIED**（需 macOS 真机 + 内网客户端联调）。

### 4.4 凭据（auth.py）

- `CredentialStore`：macOS 钥匙串，service `aio-mcp`，经 ctypes 调 Security.framework（`_keychain_set_native`）。
- `OAuthRecordStore`：`~/.config/aisandbox/aio-mcp/oauth_records.json`，原子写。
- `OAuthManager`：PKCE、授权码、token 刷新与撤销；失败向上游状态机回报，由 `admin/oauth_*` 呈现。
- 契约：凭据值不得进入日志/错误信封；上游只通过 `token_env` 注入所需凭据；其余子进程必须剥离中枢密钥（N4）。
- Linux 沙箱无 Security.framework：凭据相关只能做接口桩与错误路径测试，**全部真机项标 UNVERIFIED**。

### 4.5 shim 与管理工具

- `shim.py`：把 stdio 帧原样转 Unix；校验下游 id（非法/缺失 id 的请求不转发或本地拒）；socket 断线重连并 `launchctl kickstart -k com.aisandbox.aio-mcp`。
- `aio_tools.py`：只经 socket 调管理方法；`status/tools/enable/disable/upstream-on/off/limit-*/stats`。
- `deploy_support.py`：`merge-config` 以 `server.py` 的写盘路径为运行时可写清单（`admin/set_queue`、`set_enabled`、`set_display_name`、`set_error_policy`、`set_tool_limit`、工具开关、kill switch），其余以仓库基线为准；`health-check` 必须真连接 + `initialize`。

### 4.6 GUI（SwiftUI）

- 模块：`AIOMCPManagerApp`（入口）、`AIOMCPManager`（状态模型/轮询）、`ClientCatalog`、`IDEIconStyle`、`L10n`、`WindowLayout`。
- 契约：只消费 `admin/*` 返回结构（`HubStatus/UpstreamInfo/ToolItem/ActiveClientInfo/LogEvent` 等），未知字段必须容忍；错误要显示 `message + retryable + log.ref`。
- 冻结项：现有动画、布局常量、图标资源不改；后端新增字段只能向后兼容（如 N1 的 `cancelled`、N10 的 `identity_source="pending"`）。

## 5. 调度契约

### 5.1 Job 状态机

```
accepted → queued → running → finished
                 ↘ cancelled / error / timeout_pending → error / success(迟到回填)
```

- 状态取值：`queued/running/cancelled/error/timeout_pending` + 取消原因码 `UPSTREAM_DOWN/UPSTREAM_DISABLED/KILL_SWITCH/OAUTH_REVOKED/AUTH_REQUIRED/TOOL_DISABLED/QUEUE_EXPIRED/SHUTDOWN`（N1/N2/N3 目标口径）。
- 终态必须写 `finished_at`，供 `_prune_loop` 回收；`TASKS` 仅内存，重启不恢复（可接受，需文档声明）。

### 5.2 并发与互斥

- 全局 `max_concurrency=8`；上游默认 fifo/1；`everything-search` limit/4；进程池 4；工具级上限来自 `limits.tools`。
- 互斥组：`desktop-ui`、`github-account`；冲突直接回 `MUTEX_BUSY` 并带占用方 ticket，不排队。
- 额度变更 `admin/set_queue` → `scheduler.refresh()` 只影响等待中任务，运行中不抢占。

### 5.3 取消与回收

- 取消入口：用户 `aio_cancel`、`notifications/cancelled`、连接断开（`cancel_connection`）、上游停用（`cancel_pool`）、过期兜底（N2）。
- 取消必须：置终态、`event.set()`、释放 `group_owner`、锁外发进度、写日志。
- 任务回收：TTL 600s；`timeout_pending` 保留窗口与 `LATE_TTL=540` 必须一致（N12）。

### 5.4 进度与票据

- 只对带 `progressToken` 的调用发进度；`ticket` 由中枢递增分配，`aio_*` 工具可反查。
- 超时且无进度时，`_pending_ticket_for` 仅在候选唯一时给 ticket，避免错配。

## 6. 运行时约束

| 约束 | 取值/规则 | 证据 |
|---|---|---|
| 单实例 | `server.sock` + 实例锁；重复启动失败并记日志 | `main` 实例锁 |
| 线程模型 | 每连接 1 读线程；每 `tools/call` 1 线程（N9 拟设上限）；调度器 1 线程；每 job 1 执行线程（≤ 全局上限）；每上游 1 读线程 + 1 watchdog；每连接 1 写线程（Outbox） | `handle/_loop/Upstream.watchdog_loop` |
| 阻塞 I/O 禁入调度线程 | socket 写已 Outbox 化；日志仍同步（N8） | H1 / N8 |
| 内存上限 | 请求行 16M 字符；HTTP body 16MB；SSE/Outbox 队列 256；进程 stdout 留存 = `outputByteLimit`（默认 2MB）+256KB，stderr 1MB，超出部分读掉不驻留 | `server.py:49`、`2281-2347`、`http_transport.py:28-36` |
| 配置锁序 | `config_lock → scheduler.cv`；禁止反向；`_loop` 不取 config_lock | `_admin/refresh` |
| 日志 | JSONL，字段稳定，错误信封引用 `log.ref`；跨零点 prune | `Logger` |
| 环境隔离 | 子进程只拿白名单 env；中枢密钥前缀 `AIO_MCP_` 不得下发（N4） | `_env_for_process`/N4 |
| 磁盘 | 状态目录需可写；配置保存失败必须上报 `persisted/persist_error` | M12 |
| 平台 | macOS 为唯一在役平台；Linux 仅用于逻辑与单测 | 本 spec |

## 7. 测试与验收

### 7.1 分层测试矩阵

| 层 | 用例 | 平台 | 现状 |
|---|---|---|---|
| 协议/调度/上游（Python unittest） | `test_mcp_wire`、`test_review_fixes`、`test_hardening`、`test_defect_regressions_20261207`、`test_rework_regressions_20261213`、`test_call_log_merge`、`test_calls_list_contract`、`test_tool_manifest`、`test_auth_status_truth`、`test_secret_redaction`、`test_static_token`、`test_lifecycle_identity` | Linux + macOS | 160 tests；Linux 3 条环境失败（macOS 专有），其余 PASS |
| GUI 契约（Swift 文本断言） | `test_swift_suite`、`test_client_catalog.swift`、`test_icon_assets.swift`、`test_ide_icon_style.swift`、`test_l10n.swift`、`test_window_layout.swift`、`test_sidebar_animation_contract.py`、`test_detail_header_contract.py` | macOS/文本 | 未在本轮执行 → UNVERIFIED |
| 端到端 | `accept.py`（双客户端 FIFO、progress、跨上游并行、故障隔离、工具集对齐）、`tests/e2e_lifecycle_audit.py` | macOS 真机 | 未执行 → UNVERIFIED |
| 部署 | `deploy_support.py health-check` + `merge-config` 差异账目 | macOS | 未执行 → UNVERIFIED |

### 7.2 验收命令与基线

```bash
python3 -m unittest discover -s tests -p 'test_*.py'
# 基线：Ran 160 tests, FAILED (failures=3, skipped=2)
# 3 条失败均为环境依赖：LOCAL_PEERPID ×2、github-mcp-server 二进制 ×1
```

### 7.3 总验收口径（DoD）

1. 新增/修改条目必须有“修复前失败、修复后通过”的回归测试，禁止只改实现不补测试。
2. Linux 上除已记录的 macOS 环境依赖用例（需平台跳过）外全绿；跳过必须写明原因。
3. macOS 真机项按 §9 清单逐项签字，未签字即 UNVERIFIED，不得写 PASS。
4. 不引入 `http_transport.py`/`auth.py`/`gui/` 的非协作改动；不新增/修改动画。
5. 错误语义统一：`isError+structuredContent`（业务失败）与 JSON-RPC error（协议失败）不得混用。
6. 配置向后兼容：新增键缺省可启动，旧 code 忽略新键仍可运行。
7. 工具数量与名称以运行时 `tools/list` 为准；文档不写死数量。

## 8. 已知风险与修复路线（含 N1–N12）

### 8.1 上一轮 3 个 P1 的现状

| P1 | 现状 | 残余 |
|---|---|---|
| H1 调度线程同步写 socket | PASS（Outbox + 写线程，Unix/SSE 双路） | 终答丢弃静默（N7）；日志仍同步写盘（N8）；同一 `makefile("rw")` 读写并发（N11，UNVERIFIED） |
| H2 kill switch 非幂等 | PASS（早退 + 快照只采一次 + 落盘） | **无回归测试** |
| H3 停用后排队任务/互斥组不释放 | PASS（`cancel_pool/cancel_connection/stop` 接线 + 1800s 兜底） | 崩溃未停用路径只靠年龄兜底（N2 关联）；原因码被抢占（N3）；工具级不取消（N1） |

### 8.2 N1–N12 归并（风险登记册）

| ID | 优先级 | 归属层 | 风险 | 修复批次 |
|---|---|---|---|---|
| N1 工具停用不取消排队 + 执行前不复查 | P2 | L3 调度 / L2 管理 | 停用后仍产生进程副作用 | A |
| N2 过期兜底误杀健康长队列 | P2 | L3 调度 | 高峰期误判 `queue timeout` | A |
| N3 取消原因码被 `stop()` 抢占 | P3 | L4 上游 / L3 调度 | 排障只见 `UPSTREAM_DOWN` | A |
| N5 缺失 ticket 语义只修一半 | P3 | L1 协议 | Agent 把“不存在”当成功 | B |
| N7 终答入队失败静默丢弃 | P3 | L6 传输 | 客户端空等到自身超时 | B |
| N12 迟到结果 540/900s 窗口矛盾 | P3 | L7 观测 | 540–900s 回“尚未到达”但结果已清 | B |
| N4 stdio 上游继承中枢密钥 | P3 | L4 上游 / L5 凭据 | 第三方上游可读 bearer | C |
| N8 调度线程同步写 JSONL | P3 | L7 观测 | 磁盘慢时调度停顿 | C |
| N6 `_take_next` 记账异常漏回滚槽位 | P3（UNVERIFIED） | L3 调度 | 幽灵占用，累计后停摆 | D |
| N9 `tools/call` 线程/在途无上限 | P3 | L1 协议 | 线程/内存耗尽，触发 M2 | D |
| N10 读循环同步跑 `/bin/ps` | P3 | L1 协议 / L7 | 首包延迟、管理面变慢 | D |
| N11 同一 `makefile("rw")` 并发读写 | P3（UNVERIFIED） | L1 协议 / L6 | 文本层状态异常（未复现） | D |

细则见 `AIOMCP_N1-N12_修复spec.md`（每条含根因、改法、接口、回滚、测试、责任）。

### 8.3 路线（无时间承诺）

- **v1.0 语义收敛**：批次 A（N3→N1→N2），目标“停用即收敛 + 不误杀健康队列”。
- **v1.1 可诊断性**：批次 B（N5/N7/N12），统一错误与 TTL 语义。
- **v1.2 隔离与性能**：批次 C（N4/N8），子进程 env 白名单、日志异步化。
- **v1.3 稳健性**：批次 D（N6/N9/N10/N11），并发上限、身份探测异步、读写分离。
- **持续项**：H2 补回归测试；`http_transport.py` 的 SSE/HTTP 分支由 HTTP 席验收；GUI 契约与动画冻结由 GUI 席守门。

### 8.4 跨域责任

| 事项 | 本席（后端） | 协作角色 |
|---|---|---|
| N7 HTTP 分支（`dispatch_sync` 断连回调） | 提供 Unix 修复与可选参数 | HTTP 传输席 |
| N9 `-32000 busy` 语义与重试 | 实现额度与错误体 | 协议/客户端席（shim）、GUI 前端席（文案） |
| N4 上游凭据注入路径 | env 剥离与 `token_env` | 凭据席；macOS 真机（发布/测试席） |
| N10 `identity_source="pending"` | 缓存与异步探测 | GUI 前端席（展示）、macOS 真机 |
| GUI 契约/动画 | 不涉及 | GUI 前端席（冻结） |

## 9. macOS 真机验证项

| 编号 | 验证项 | 判据 |
|---|---|---|
| MAC-1 | 钥匙串凭据读写与 OAuth 刷新 | 上游 `github` 等可用；`oauth_records.json` 状态与 `admin/oauth_status` 一致 |
| MAC-2 | `LOCAL_PEERPID` 身份透传 | `admin/status` 的 `peer_pid/app_name` 正确，`identity_source` 合法 |
| MAC-3 | launchd 守护与 shim kickstart | 杀进程后 shim 自动重连；`launchctl` 状态正确 |
| MAC-4 | AF_UNIX 慢客户端反压 | 写超时生效、无挂死、连接可回收（H1/N7/N11） |
| MAC-5 | `/bin/ps` 客户端识别率与延迟 | 冷缓存 `admin/status` < 100ms；识别结果正确（N10） |
| MAC-6 | `accept.py` 全量 e2e | 双客户端 FIFO、progress、跨上游并行、故障隔离、工具集对齐全通过 |
| MAC-7 | 工具停用/上游停用/ kill switch 真机联动 | 队列取消、互斥组释放、GUI 状态一致（H3/N1/N3） |
| MAC-8 | GUI 契约与动画冻结 | `test_swift_suite` 全绿；动画行为无变化 |

## 10. UNVERIFIED 汇总

1. HTTP 传输面（当前 `enabled=false`）：SSE 会话、Bearer、超时与断连语义未联调。
2. 所有钥匙串 / OAuth 真机路径（MAC-1）。
3. `LOCAL_PEERPID` 与 `ps` 识别（MAC-2/MAC-5）；Linux 下只能验证 `None` 分支。
4. N11：AF_UNIX 上 `TextIOWrapper` 读写线程并发与 `SO_SNDTIMEO` 行为（未压测）。
5. N6：`pool is None` 记账异常的生产等价触发（仅能注入复现）。
6. N7 HTTP 分支（`dispatch_sync` 断连回调）未实现。
7. N9 与客户端联调：BUSY 错误码、重试策略、GUI 提示文案。
8. GUI Swift 契约测试、e2e、`deploy_support` 健康检查本轮均未执行。
9. `HttpUpstreamRpc`（HTTP 上游客户端）能力与在役可用性未核。

## 11. 变更控制

- 每个条目独立提交，提交信息带条目号（`fix(scheduler): N1 ...`）；批次 A→D 顺序合入。
- 回滚：`git revert` 单条；运行期降级：`settings.log_async=false`（N8）、`max_inflight_*=0`（N9）、`max_queue_age_sec` 调大（N2）。
- 不新增数据库/持久队列；持久副作用仅配置键与 `tool_switches`。
- 任何涉及 `http_transport.py`/`auth.py`/`gui/` 的改动必须先由对应角色出 spec 并复核，本 spec 不授权。
- 文档口径：工具数量、上游数量、并发上限以运行态与 `upstreams.json` 为准，发现偏差先改文档不改行为。

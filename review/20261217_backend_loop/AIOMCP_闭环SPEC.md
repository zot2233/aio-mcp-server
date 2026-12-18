# AIOMCP 后端闭环 SPEC（2026-12-17）

> 范围：`server.py`、`http_transport.py`、`shim.py`、Scheduler 与凭据缓存路径。
> 硬边界：未触碰 `gui/`、`build_gui.sh`、任何动画代码；未改 `auth.py`；未 push、未改 `main`、未 force、未改历史、未删原件。
> 基线：`main` = `0653c3d`；本轮起点 `cc112be`（代码等价 `151841b`）。

## 1. 本轮目标与判定口径

1. 把此前仍为 UNVERIFIED 的 F5 端到端（慢调用 → 停用上游 → 读终答）做成 socket 级注入验证。
2. 扫 `server.py`、`http_transport.py`、`shim.py` 与调度/凭据缓存路径，找可复现、非 GUI 的缺陷并逐条修。
3. 每条缺陷必须有：现象、复现命令、根因、修法（文件:行号）、修复前后对照、验收读数与三态判定。
4. `PASS` 仅用于本沙箱可复跑且已通过；macOS 专属项一律 `UNVERIFIED` 并写物理原因。

## 2. 缺陷条目

### D1｜F5-E2E：停用上游 / kill switch / OAuth revoke 的排队终答丢失具体原因

- **现象**：慢调用占住上游、第二条调用排队后，停用上游；排队任务收到 `UPSTREAM_DOWN`，而不是 `UPSTREAM_DISABLED`。kill switch 与 OAuth revoke 同样被降级为 `UPSTREAM_DOWN`。
- **复现命令**：
  ```bash
  cd /workspace/aio-mcp-server-f1ptz1ps
  HOME=/tmp/aiomcp_home PYTHONDONTWRITEBYTECODE=1 \
    python3 -m unittest tests.test_backend_fixes_20261216.F5SocketEndToEndTest -v
  ```
- **根因**：`Upstream.stop()` 内部固定 `cancel_pool(self.name, "UPSTREAM_DOWN")`；三个调用点都是「先 `stop()`，再 `cancel_pool(具体原因)`」。排队任务在 `stop()` 内已被结清，后续具体原因无处可落。
- **修法**：
  - `server.py:1969`：`Upstream.stop(reason="UPSTREAM_DOWN")`，把 `reason` 传给 `cancel_pool`；
  - `server.py:4934`：`admin/set_enabled` 停用传 `UPSTREAM_DISABLED`；
  - `server.py:5030`：`admin/kill_switch` 传 `KILL_SWITCH`；
  - `server.py:5104`：`oauth_revoke` 传 `OAUTH_REVOKED`；
  - `server.py:4384`：kill switch 阻断授权重载时也传 `KILL_SWITCH`；
  - 删除各调用点 stop 之后重复的 `cancel_pool`。
- **修复前对照**：
  - 读数：`AssertionError: 'UPSTREAM_DOWN' != 'UPSTREAM_DISABLED'`。
- **修复后对照**：
  - 停用上游：排队终答 `structuredContent.error.code == "UPSTREAM_DISABLED"`；
  - kill switch：排队终答 `structuredContent.error.code == "KILL_SWITCH"`；
  - 运行中的慢调用仍收到终答，停用后 `ping` 仍有响应。
- **验收读数**：`F5SocketEndToEndTest` = 2/2 OK，1.169s；连跑 3 次全绿。
- **判定**：**PASS**（F5 端到端由 UNVERIFIED 转 PASS）。

### D2｜F5-RACE：`Scheduler.submit` 覆盖已写入的具体取消原因

- **现象**：job 在 `reserve` 之后、入队之前被 `cancel_pool` 取消；`submit` 仍把 `job.state` 改成通用 `"cancelled"`，`_cancel_outcome` 退回通用文案，具体原因丢失。
- **复现命令**：
  ```bash
  cd /workspace/aio-mcp-server-f1ptz1ps
  HOME=/tmp/aiomcp_home PYTHONDONTWRITEBYTECODE=1 \
    python3 -m unittest tests.test_backend_loop_20261217.SubmitPreservesCancelReasonTest -v
  ```
- **根因**：`Scheduler.submit` 的取消分支无条件执行 `job.state = "cancelled"`，没有区分取消方已经写入的具体原因（`UPSTREAM_DISABLED` / `KILL_SWITCH` / `OAUTH_REVOKED` / `QUEUE_TIMEOUT`）。
- **修法**：`server.py:781-785`：仅当 `job.state` 为 `""`、`"reserved"`、`"queued"`、`"cancelled"` 时才归一为 `"cancelled"`；具体原因保持原值。
- **修复前对照**：按旧代码，`cancel_pool` 写入 `UPSTREAM_DISABLED` 后，`submit` 会改成 `cancelled`，终答变通用 CANCELLED。
- **修复后对照**：真实 `cancel_pool("mock","UPSTREAM_DISABLED") → submit` 路径下，`job.state` 保持 `UPSTREAM_DISABLED`，`job.result.isError == true`。
- **验收读数**：`SubmitPreservesCancelReasonTest` PASS；`tests/test_backend_loop_20261217.py` 5/5 OK，0.303s，连跑 3 次全绿。
- **判定**：**PASS**。

### D3｜SHIM-1：hub 完全不可达时，带 id 请求没有终帧

- **现象**：`shim` 启动时 hub socket 不存在/拒绝连接，`connect()` 连续失败；IDE 发出的带 id 请求只得到 `send_line()` 返回 False，stdout 没有任何 `result` / `error`，调用方永久等待。
- **复现命令**：
  ```bash
  cd /workspace/aio-mcp-server-f1ptz1ps
  HOME=/tmp/aiomcp_home PYTHONDONTWRITEBYTECODE=1 \
    python3 -m unittest tests.test_backend_loop_20261217.ShimTerminalFrameTest.test_hub_unavailable_request_gets_error_frame -v
  ```
- **根因**：`send_line()` 所有重试失败后，只有 `s is not None` 才走 `fail_pending()`；`connect()` 失败时 `s is None`，带 id 请求被直接丢弃，没有补 `-32000` 终帧。
- **修法**：`shim.py:104-126` 新增 `fail_id(rid, reason)`：无 socket 可挂时直接写 `{"id":rid,"error":{"code":-32000,...}}`，并把 id 记入 `failed` 以丢弃迟到终答；`shim.py:197-201` 在 `s is None and track` 时调用。
- **修复前对照**：探针读数 `rc=False frames=[]`。
- **修复后对照**：探针读数 `{"id":7,"error":{"code":-32000,"message":"connection lost: hub unavailable"}}`。
- **验收读数**：`ShimTerminalFrameTest` 3/3 OK；通知类请求仍不产生多余帧。
- **判定**：**PASS**。

### D4｜SHIM-2：同 id 重试时，`failed` 表吞掉真实终答

- **现象**：某 id 收到 `connection lost` 错误后，客户端用同一 id 重试；`failed` 标记仍在，`read_loop` 把重试的真实终答当成迟到帧丢弃，随后补发一条错误的 `connection lost: server connection closed`。
- **复现命令**：
  ```bash
  cd /workspace/aio-mcp-server-f1ptz1ps
  HOME=/tmp/aiomcp_home PYTHONDONTWRITEBYTECODE=1 \
    python3 -m unittest tests.test_backend_loop_20261217.ShimTerminalFrameTest.test_retry_with_same_id_delivers_terminal -v
  ```
- **根因**：`send_line()` 发新请求时没有清除该 id 的旧 `failed` 标记；`read_loop` 先判 `failed`，命中即丢弃终答。
- **修法**：`shim.py:179-201`：在 `self.lock` 内、登记 `pending[rid] = s` 的同一临界区清除 `failed.pop(rid, None)`。先清后登记会让旧连接迟到帧被误转发；同一临界区消除该窗口，旧 socket 的迟到帧仍被 pending 的 socket 代次判定丢弃。
- **修复前对照**：真实 result 被丢弃，stdout 只剩 `{"id":1,"error":{"code":-32000,"message":"connection lost: server connection closed"}}`。
- **修复后对照**：重试收到真实 `{"id":1,"result":{"ok":true}}`。
- **验收读数**：`ShimTerminalFrameTest.test_retry_with_same_id_delivers_terminal` PASS。
- **判定**：**PASS**。

## 3. 审计后接受的风险（非 UNVERIFIED）

| 项 | 说明 | 影响面 |
|---|---|---|
| HTTP 会话槽位 LRU 淘汰 | `HttpTransport.get_call_slots` 在 512 个 session 后淘汰最旧项；被淘汰的活跃会话若重建，会得到一份满额新槽位，单会话在途限额可能短时失效。 | 全局 `max_http_concurrency` 仍兜底；HTTP 默认关闭且 Bearer 门禁；需要先造 512 个会话。 |
| HTTP 连接槽位获取时机 | `setup()` 内取槽，但 `ThreadingHTTPServer` 已先创建线程；突发连接会有瞬时线程增长，活跃处理仍受槽位限制。 | 仅启用 HTTP 时；默认关闭。 |
| HTTP Bearer token 缓存 | F7 缓存默认 60s；token 轮换最多延迟一个 TTL 生效。 | 仅启用 HTTP 且使用 Bearer 的部署；已在 README 记录。 |
| 测试辅助 `_read_ids` 超时 | 使用缓冲 `readline` + socket 超时；超时后缓冲流不可恢复。 | 仅测试辅助；本轮 3 次连跑稳定，不影响产品代码。 |

## 4. UNVERIFIED 清单（含物理原因）

| 项 | 状态 | 物理原因 |
|---|---|---|
| macOS `LOCAL_PEERPID` 真实 peer pid | UNVERIFIED | Linux 内核不提供 `LOCAL_PEERPID`/`SO_PEERPID`；`peer_pid` 取不到，相关 2 条红项为环境项，必须 macOS 真机复核。 |
| 钥匙串凭据真实解析 | UNVERIFIED | `Security.framework` 与 `security` CLI 仅 macOS 存在；Linux 无法验证 `keychain://` 的真实读取/权限/锁定语义。 |
| launchd 守护/KeepAlive | UNVERIFIED | launchd 是 macOS 专有服务管理器；Linux 无对应机制，plist 加载与重启语义不可验。 |
| SwiftUI/Xcode 构建与运行 | UNVERIFIED | 当前 Linux 沙箱无 `swiftc`/Xcode 工具链；GUI 不属本轮范围，无法编译/运行。 |
| 真实 IDE 收到 `list_changed` 后刷新工具表 | UNVERIFIED | 原始 socket 只能证明帧已送达；真实客户端是否刷新取决于具体 IDE 实现，需在 macOS 上用真实 IDE 观察。 |
| HTTP/SSE 真实 streamable 客户端 | UNVERIFIED | 本轮用 Python 原始 socket 验证 SSE 推送；只 POST、从不打开 GET 流的 streamable 客户端按协议形态收不到服务端主动通知，需真实客户端确认。 |
| F7 token 轮换即时生效 | UNVERIFIED/接受风险 | 缓存 TTL 内旧 token 仍可用；需真实钥匙串轮换场景验证延迟，当前按 60s 接受。 |

## 5. 回归与总读数

| 命令 | 读数 |
|---|---|
| `python3 -m unittest discover -s tests -p "test_*.py"`（2 次） | **193 tests / 3 failures / 2 skipped**，30.709s / 30.627s；3 红与基线完全一致（Linux 环境项），2 skip 为无 `swiftc` |
| `python3 -m unittest tests.test_backend_fixes_20261216.F5SocketEndToEndTest`（3 次） | **2/2 OK**，1.169s / 1.2s / 1.2s |
| `python3 -m unittest tests.test_backend_loop_20261217`（3 次） | **5/5 OK**，0.303s / 0.3s / 0.3s |
| `python3 tests/e2e_lifecycle_audit.py` | `PASS: uid audit, stop/start, tool call after resume` |
| `git diff --check cc112be` | 通过 |
| `gui/`、`build_gui.sh` diff | 0 |
| 密钥模式扫描（改动文件） | `ghp_`/`github_pat_`/`sk-`/`AKIA` 命中均为 0 |

基线为 186/3F/2S；新增 7 条测试，红项集合未增加。

## 6. 定稿标识

- 分支：`trae/agent-ba17578-be-loop-20261217`
- 修复提交：`4136cc81` / tree `af3f3b25`
- 快照：`8a2ca72`
- main：`0653c3d`
- 本轮 patch：`review/20261217_backend_loop/AIOMCP_backend_loop_20261217.patch`
- 原始 spec：`.trae/specs/aiomcp-backend-loop-20261217/spec.md`

定稿结论：本轮 4 条可复现后端缺陷全部修复并 PASS；F5 端到端闭环；剩余仅上表 UNVERIFIED 与接受风险项。

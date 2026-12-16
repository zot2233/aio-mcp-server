# AIOMCP 后端修复 spec（2026-12-16）

## 0. 锚点与现状

- 基线：`main` = `0653c3d`（本沙箱 depth=1 克隆，`origin/main` 0/0）。
- 已有只读审查：`review/20261213_*`（2026-12-13 轮）、共享盘 R1/R2/R3 复核报告。
  派单所述 `review/20261216_readonly_audit` 分支与 `9499167` 未进入本沙箱；
  本轮 F1/F3 按共享盘 R1 后端 findings 的编号与事实落项（F1 无准入限流、F3 对外名重分配无 list_changed）。
- 基线已含 2026-12-13 三项 P1 的修复代码，本轮只做复核取证，不重复实现：
  H1（Outbox 异步写）、H2（kill switch 幂等）、H3（cancel_pool 清队列/互斥组）。

## 1. 做什么（范围）

| 项 | 内容 | 落点 |
|---|---|---|
| F1 | 下游准入限流：连接总数上限 + 单连接在途 tools/call 上限，超限即刻拒绝，不排队 | `server.py` `serve_forever` / `handle` / `process_message` |
| F3 | 工具清单变更通知：initialize 声明 `tools.listChanged=true`，清单实际变化时向 Unix 连接广播 `notifications/tools/list_changed`；无变化不广播 | `server.py` |
| F4 | 工具开关关闭时取消该工具仍在 waiting/reserved 的任务（先结清再落盘） | `server.py` `_set_tools_enabled` + `Scheduler.cancel_tools` |
| F5 | 排队任务被停用/超龄/工具关闭等原因取消时，终答保留真实原因与错误码，不再一律回「已取消/CANCELLED」 | `server.py` `_upstream_call` / `_process_call` |
| F6 | 工具清单快照不再沿用陈旧项：就绪上游的空清单覆盖旧快照，落盘过滤 `disabled_tools` | `server.py` `_save_tool_manifest` |
| F8 | `_kill_proc` 串行化，避免 stop/restart/watchdog 并发双杀 | `server.py` `Upstream` |
| F9 | shim 不再因一次连接/发送失败 `sys.exit(1)`，保持常驻等重连；失败请求仍回 `-32000` 错误帧 | `shim.py` `main` |
| L4 | `aio_task_status` 缺失 ticket 与 `aio_task_result` 对齐：`isError=true` + `structuredContent.state=missing` | `server.py` `_task_status` |

### 明确不做（Non-Goals）

- 不改 `http_transport.py`、`auth.py`、`gui/` 的任何文件；HTTP/SSE 侧的 list_changed 推送、OAuth 与 GUI 项交对应席位。
- 不动任何动画相关代码、时长、曲线、过渡。
- 不删除任何原件；不改 `main`；不 force；不推送任何现有分支。
- 不在 Linux 上冒充 macOS 语义（`LOCAL_PEERPID`、钥匙串、launchd、Swift/Xcode）。

## 2. 边界与默认值

- 新增设置项（均可选，缺省值保证与旧配置兼容）：
  - `settings.max_connections`：默认 128，下限 1。
  - `settings.max_inflight_calls`：默认 32（单条下游连接），下限 1。
- 超连接上限：accept 后立即关闭，不写协议错误（连接尚未建立协议会话），并记一行日志。
- 超单连接在途调用上限：回 JSON-RPC `-32000`，message 明确 `too many concurrent calls`，不创建 job。
- list_changed 只对 Unix 连接（含 shim）广播；HTTP/SSE 无持久推送通道且不在本轮边界内，保持 UNVERIFIED。

## 3. 验收口径（三态）

- **PASS**：本沙箱可复跑命令 + 读数，重复执行一致；新增回归测试全绿。
- **FAIL**：改动后行为与本节口径冲突，或既有测试回归。
- **UNVERIFIED**：仅 macOS 真机/工具链可证（launchd、Swift、AX、真实 IDE 行为、钥匙串）。
- 每条结论必须附：命令、读数、证据文件路径。

### 复跑命令

```bash
cd /workspace/aio-mcp-server-qpgurpkh
mkdir -p /tmp/aiomcp_home
HOME=/tmp/aiomcp_home PYTHONDONTWRITEBYTECODE=1 \
  python3 -m unittest discover -s tests -p "test_*.py"
HOME=/tmp/aiomcp_home PYTHONDONTWRITEBYTECODE=1 \
  python3 tests/e2e_lifecycle_audit.py
```

基线读数（改动前）：160 tests / failures=3 / skipped=2 / 26.4s；
3 条红项均为 Linux 环境相关（2 条 `LOCAL_PEERPID`、1 条缺 `github-mcp-server` 二进制），2 条 skip 为无 swiftc。

### 逐项验收

1. F1：新测试连开 `max_connections+1` 条连接，多出的被立即关闭；单连接并发超过 `max_inflight_calls` 时收到 `-32000`，服务器仍可服务后续请求。
2. F3：initialize 返回 `capabilities.tools.listChanged=true`；改变工具开关后已连接客户端收到 `notifications/tools/list_changed`；重复一次相同操作（清单无变化）不重复广播。
3. F4：工具禁用后，该工具在 waiting 的 job 立即 `event.set()`、state=`TOOL_DISABLED`、互斥组释放。
4. F5：被 `cancel_pool` / `_expire_stale_locked` 取消的 job，终答 code 为真实原因（`UPSTREAM_DISABLED`/`KILL_SWITCH`/`TOOL_DISABLED`/`QUEUE_TIMEOUT`），不是 `CANCELLED`。
5. F6：就绪上游 `exposed_tools=[]` 时落盘不再写旧快照；`disabled_tools` 中的工具不落盘。
6. F8：`_kill_proc` 有独立锁，并发调用不会互相清空 `proc/proc_pgid` 后双杀。
7. F9：`Bridge.send_line` 失败时 `main` 不退出（静态断言 + Bridge 级用例）。
8. L4：`aio_task_status` 缺 ticket 返回 `isError=true`、`state=missing`。

### 只读复核项（不新写代码，仅取证）

- H1：Outbox 存在且 Unix `send` 只入队；调度线程无直接 `f.write`。
- H2：`admin/kill_switch` 重复开启走 `target == old` 短路；新增幂等回归用例。
- H3：`cancel_pool` 清 waiting/reserved、释放 `group_owner`、`event.set()`。

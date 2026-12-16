# AIOMCP 后端修复报告（2026-12-16）

- 分支：`trae/agent-ba17578-be-fixes-20261216`（基于 `main`=`0653c3d`，不推、不 force、不动 main）
- 范围：后端 `server.py` / `shim.py` + 新增回归测试；未触碰 `http_transport.py`、`auth.py`、`gui/`
- spec：[.trae/specs/aiomcp-backend-fix-20261216/spec.md](../../.trae/specs/aiomcp-backend-fix-20261216/spec.md)
- 完整代码 diff：[E6-code.diff](E6-code.diff)

## 0. 结论先行

| 项 | 结论 | 证据 |
|---|---|---|
| F1 下游无准入限流 | **PASS（Unix 面）**；HTTP 面 UNVERIFIED（边界外） | [E8](evidence/E8-new-tests.log) `test_connection_limit_rejects_extra`、`test_inflight_call_limit_rejects_second` |
| F3 对外名重分配无 list_changed | **PASS（Unix 面）**；HTTP/SSE 推送 UNVERIFIED（边界外） | [E8](evidence/E8-new-tests.log) `test_tools_list_changed_broadcast_on_switch`、`test_broadcast_once_per_change`；[E5](evidence/E5-static-evidence.log) `listChanged: True` |
| F4 工具开关不结清排队 | **PASS** | [E8](evidence/E8-new-tests.log) `CancelToolsTest`、`SetToolsEnabledWiringTest` |
| F5 取消原因被抹成「已取消」 | **PASS（单元）**；端到端 socket 注入 **UNVERIFIED** | [E8](evidence/E8-new-tests.log) `CancelOutcomeTest` 4 例 |
| F6 manifest 残留 | **PASS** | [E8](evidence/E8-new-tests.log) `ManifestResidualTest` 3 例 |
| F8 `_kill_proc` 无互斥 | **PASS** | [E8](evidence/E8-new-tests.log) `KillProcLockTest` |
| F9 shim 失败即退出 | **PASS** | [E8](evidence/E8-new-tests.log) `ShimKeepAliveTest` |
| L4 `aio_task_status` 缺 ticket 非错误 | **PASS** | [E8](evidence/E8-new-tests.log) `TaskStatusMissingTicketTest` |
| H1 调度线程同步写 socket | **PASS（机制级）**；慢客户端全链路 UNVERIFIED | [E5](evidence/E5-static-evidence.log) Outbox/`send`；既有 `OutboxInFlightTest` 全绿 |
| H2 kill switch 非幂等 | **PASS** | [E8](evidence/E8-new-tests.log) `test_repeat_on_does_not_overwrite_snapshot` |
| H3 停用后队列/互斥组不释放 | **PASS** | 既有 `test_cancel_pool_clears_waiting_and_group` / `_covers_reserved` 全绿（[E1–E3](evidence/E1-unittest-run1.log)） |

全量读数（连跑 3 遍）：**179 tests / failures=3 / skipped=2**，28.164s / 28.010s / 28.714s；
3 条红项三遍完全一致且均为 Linux 环境项（2 条 macOS `LOCAL_PEERPID`、1 条缺 `github-mcp-server` 二进制），2 条 skip 为无 `swiftc`。基线同口径为 160 tests / 3F / 2S / 26.4s，红项集合不变。
e2e：`PASS: uid audit, stop/start, tool call after resume`（[E4](evidence/E4-e2e-lifecycle.log)）。
新增测试单跑：**19 tests / OK / 2.039s**（[E8](evidence/E8-new-tests.log)）。

## 1. 与派单描述的基线差异（先声明）

本沙箱**没有** `review/20261216_readonly_audit` 目录、`trae/agent-83bc95e8fd926389` 分支与 `9499167` 对象（shallow depth=1，仅 `main`=`0653c3d`）。可读的最近审查是共享盘 R1/R2/R3 复核报告；其**后端 findings 的 F1/F3** 正是「下游无准入限流」「对外名运行期可重分配且无 list_changed」两项 Medium FAIL，本轮按该编号与事实落项。若上级环境的 F1/F3 另有所指，请以本报告的「项→文件/行为」对照重新映射。

同时确认：2026-12-13 三项 P1（H1/H2/H3）的实现**已存在于基线 `0653c3d`**，本轮不重复改，只补 H2 的幂等回归并复核取证。

## 2. 逐项修复（diff / 命令 / 读数）

### F1 下游准入限流

改动（[E6-code.diff](E6-code.diff) hunk `@@ -1962` / `@@ -3885` / `@@ -5149`）：

```python
self.max_connections = max(1, int(settings.get("max_connections", 128)))
self.max_inflight_calls = max(1, int(settings.get("max_inflight_calls", 32)))
self._conn_slots = threading.BoundedSemaphore(self.max_connections)
...
if not self._conn_slots.acquire(blocking=False):
    self.logger.log(f"reject connection: limit {self.max_connections} reached")
    conn.close(); continue
...
slots = (conn_ctx or {}).get("call_slots")
if slots is not None and not slots.acquire(blocking=False):
    emit({"jsonrpc": "2.0", "id": mid, "error": {"code": -32000,
          "message": "too many concurrent calls on this connection (...)",
          "data": {"retryable": True}}})
```

- 连接槽由 `_handle_conn` 的 `finally` 归还；超限连接立即关闭（尚未建立协议会话，不写错误帧）。
- 单连接 tools/call 线程用 `BoundedSemaphore` 准入，超限回 `-32000` 且**不创建 job**。
- 命令：`python3 -m unittest tests.test_backend_fixes_20261216.AdmissionAndBroadcastTest -v`
- 读数：连接上限用例 PASS（第 2 条连接 `recv` 立即 EOF；释放后新连接 ping 成功）；在途上限用例 PASS（第 2 条调用收到 `-32000 / too many concurrent calls`，见 [E8](evidence/E8-new-tests.log)）。

### F3 工具清单变更通知

改动（hunk `@@ -40` / `-3764` / `-3885` / `-4399` / `-5052` / `-5102` / `-2505` / `-2666` / `-4674` / `-4786`）：

```python
"tools": {"listChanged": True},          # initialize + aio://schema 两处一致
self.client_senders = {}                 # Unix 连接 send 登记表
def notify_tools_changed(self, reason=""):
    fp = tuple(sorted(t.get("name", "") for t in self.tools_list()))
    ...                                   # 指纹不变直接返回 False
    send({"jsonrpc": "2.0", "method": "notifications/tools/list_changed"})
```

触发点：`_rebuild_exposed_tools`（上游就绪/重命名）、`_set_tools_enabled`、`admin/set_enabled`、`admin/kill_switch`。
- 命令：`python3 -m unittest tests.test_backend_fixes_20261216.AdmissionAndBroadcastTest.test_tools_list_changed_broadcast_on_switch tests.test_backend_fixes_20261216.ToolsChangedBroadcastTest -v`
- 读数：initialize 返回 `listChanged=true`；开关变化后客户端收到 1 帧 `notifications/tools/list_changed`；重复同一开关操作 0.8s 内**无**第二帧（指纹未变），PASS。

### F4 关闭工具即结清排队

```python
def cancel_tools(self, names, reason="TOOL_DISABLED"):
    ... hit, waiters = self._cancel_jobs_locked(lambda j: j.tool in wanted, ...)
...
else:
    self.disabled_tools.update(resolved)
    self.scheduler.cancel_tools(resolved, "TOOL_DISABLED")
```

- 命令：`python3 -m unittest tests.test_backend_fixes_20261216.CancelToolsTest tests.test_backend_fixes_20261216.SetToolsEnabledWiringTest -v`
- 读数：3 条 waiting 中命中同名 2 条（`state=TOOL_DISABLED`、`event.set()`、互斥组释放），异名 1 条不受影响；关闭路径确实调用 `cancel_tools(["t1"], "TOOL_DISABLED")`，启用路径不调用。

### F5 取消终答保留真实原因

```python
def _cancel_outcome(self, job):
    state = str(getattr(job, "state", "") or "")
    if state in ("", "cancelled", "queued", "running"):
        return None                    # 显式 aio_cancel 仍回通用「已取消」
    code = "QUEUE_TIMEOUT" if state == "error" else state
    return {"text": _result_text(job.result) or job.error, "code": code, ...}
```

上游池与 process 池两处 `if job.cancelled:` 分支改为优先回 `job.result` 的真实原因。
- 命令：`python3 -m unittest tests.test_backend_fixes_20261216.CancelOutcomeTest -v`
- 读数：`UPSTREAM_DISABLED` / `KILL_SWITCH` / `TOOL_DISABLED` 原样保留；超龄 `state=error` 映射 `QUEUE_TIMEOUT`；显式取消仍为 `CANCELLED`。
- **限制**：未做「socket 级发起慢调用→停用上游→读终答」的注入复现，端到端链标 **UNVERIFIED**。

### F6 工具清单快照不残留

```python
if u.ever_ready:
    tools = [... for exposed, t in u.exposed_tools if exposed not in self.disabled_tools]
    if not tools:
        u.manifest_tools = []
else:
    tools = [t for t in u.manifest_tools if t.get("name") not in self.disabled_tools]
```

- 命令：`python3 -m unittest tests.test_backend_fixes_20261216.ManifestResidualTest -v`
- 读数：就绪上游空清单 → 落盘 `upstreams={}` 且内存快照清空；`off_tool` 被过滤只剩 `keep_tool`；未就绪上游保留快照但过滤已关闭项。

### F8 `_kill_proc` 串行化

```python
self.kill_lock = threading.Lock()
def _kill_proc(self):
    with lock:
        self._kill_proc_locked()
```

- 命令：`python3 -m unittest tests.test_backend_fixes_20261216.KillProcLockTest tests.test_review_fixes.ProcessGroupKillTest -v`
- 读数：两次 `_kill_proc()` 都被串行执行；既有「孙进程整组回收」用例仍 PASS（套件 [E1–E3](evidence/E1-unittest-run1.log)）。

### F9 shim 投递失败不再退出

```python
if b.sock is None:
    sys.stderr.write(f"aio-mcp 连接失败：{SOCK}（保持常驻等待重连）\n")
...
if not b.send_line(line):
    sys.stderr.write("aio-mcp shim: delivery failed, keep running\n")
```

- 命令：`python3 -m unittest tests.test_backend_fixes_20261216.ShimKeepAliveTest -v`
- 读数：假 Bridge 投递失败时 `main()` 正常返回（未抛 `SystemExit`），且该行仍被交给 `send_line` 走 `-32000` 回错。

### L4 `aio_task_status` 缺 ticket 结构化错误

```python
"isError": True,
"structuredContent": {"ok": False, "state": "missing", "ticket": tk}
```

- 命令：`python3 -m unittest tests.test_backend_fixes_20261216.TaskStatusMissingTicketTest -v`
- 读数：缺失 ticket 返回 `isError=true` 且 `state=missing`，与 `aio_task_result` 一致。

## 3. 三项 P1 只读复核（未改实现）

| 项 | 取证 | 结论 |
|---|---|---|
| H1 | Unix `send` 只做 `Outbox.put`（[server.py:5243](file:///workspace/aio-mcp-server-qpgurpkh/server.py#L5243)）；调度线程只调 `notify_*`（[server.py:866](file:///workspace/aio-mcp-server-qpgurpkh/server.py#L866)）；`OutboxInFlightTest` 全绿 | PASS（机制级）；慢客户端注入 UNVERIFIED |
| H2 | `target == old` 短路（[server.py:4943](file:///workspace/aio-mcp-server-qpgurpkh/server.py#L4943)）；新增两开一关回归，快照保持 `{u1:True,u2:True}`，关闭后 `enabled=[True,True]`、cfg `snapshot` 清空 | PASS |
| H3 | `cancel_pool`（[server.py:927](file:///workspace/aio-mcp-server-qpgurpkh/server.py#L927)）挂 stop/停用/kill switch/revoke 四处；既有两用例全绿 | PASS |

## 4. UNVERIFIED（不得写成通过）

1. macOS 真机语义：`LOCAL_PEERPID` 的 `peer_pid` 真值、钥匙串、launchd、Swift/Xcode；本轮 3 条红项即 Linux 环境差异。
2. HTTP/SSE 的 `notifications/tools/list_changed` 推送：无服务端主动通道，本轮按边界未改 `http_transport.py`。
3. HTTP 面连接/调用准入：沿用既有 `MAX_SSE_SESSIONS`，本轮未改。
4. F5 端到端：单元级已证，socket 级慢调用+停用注入未复现。
5. 真实 IDE（KimiCU/Trae 等）收到 `list_changed` 后是否刷新工具表：需真机观察。

## 5. 卫生

- PII/密钥 8 类模式扫描本报告、spec、测试与 evidence：**命中 0**（[E7](evidence/E7-hygiene.log)）。
- `gui/`、`build_gui.sh`、动画相关改动：**0**。
- 未改 `main`、未 push、未 force、未删原件；工作树仅本报告所述文件。

## 6. 复跑命令

```bash
cd /workspace/aio-mcp-server-qpgurpkh
HOME=/tmp/aiomcp_home PYTHONDONTWRITEBYTECODE=1 \
  python3 -m unittest discover -s tests -p "test_*.py"
HOME=/tmp/aiomcp_home PYTHONDONTWRITEBYTECODE=1 \
  python3 -m unittest tests.test_backend_fixes_20261216 -v
HOME=/tmp/aiomcp_home PYTHONDONTWRITEBYTECODE=1 \
  python3 tests/e2e_lifecycle_audit.py
```

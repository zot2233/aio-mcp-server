# AIOMCP 后端复核报告（2026-12-14）

- 复核人：MCP 后端席
- 仓库当前 HEAD：`0653c3d`（浅克隆，仅此一提交；分支 `trae/agent-f1d984883d7f3cb8`）
- 上一轮裁决锚点：`94fd13d`（`review/20261213_aiomcp_code_review/AIOMCP_总裁决.md`）
- 本轮范围：`server.py` 协议入口、`Scheduler/Job/Limits/ProcessPool` 调度层、`Upstream` 上游管理；只读，不改代码
- 方法：源码逐行核对 + 进程内桩探针（H1/H2/H3） + `python3 -m unittest discover -s tests`
- 环境边界：Linux 沙箱可验 Python 逻辑；钥匙串、`LOCAL_PEERPID`、launchd、Swift/Xcode **必须回 macOS 真机复核**

## 0. 结论先行

| 上一轮 P1 | 当前状态 | 一句话 |
|---|---|---|
| B-H1 调度线程同步写 socket | **PASS（已修）** | 每个 Unix 连接/SSE 会话改成有界 `Outbox` + 独立写线程，进度帧 `put` 不阻塞；桩测 2001 帧耗时 3.3ms、丢 1993 帧仍不阻塞 |
| B-H2 kill switch 非幂等 | **PASS（已修）** | `target == old` 早退；快照只在 `False→True` 采集并落盘；桩测连续两次开启后关闭，`enabled/spec` 全部恢复 `[True, True]` |
| B-H3 停用后排队任务/互斥组不释放 | **PASS（已修，3 个触发口全覆盖）** | 新增 `cancel_pool/_cancel_jobs_locked/cancel_connection` + 1800s 兜底；`Upstream.stop`、`admin/set_enabled` 停用、kill switch、oauth revoke 均接线；有 4 条单测 |

- 新增/残留问题 12 条：**P2×2、P3×10**（其中 1 条 UNVERIFIED）。无 P0、无新增 P1。
- 本轮全量 Python 单测：`Ran 160 tests, FAILED (failures=3, skipped=2)`；3 条失败**全部是 macOS 环境依赖**，非本轮代码缺陷（见 §5.2）：`peer_pid` 依赖 `LOCAL_PEERPID`（2 条）、`github-mcp-server` 二进制不在沙箱 PATH（1 条）。
- 未跑/未验：慢客户端端到端反压注入、macOS 钥匙串、launchd、GUI；HTTP 面仍 `enabled=false`。

## 1. 三个 P1 的复核明细

### B-H1 调度线程同步写 socket —— PASS（已修）

现状证据（当前 HEAD）：

- 调度线程回调仍存在：`server.py:855-874` 的 `_loop` 调 `job.notify_started()` 与所有 `w.notify_update()`。
- 但写路径已改为“只入队”：`server.py:5014-5043` 为每条 Unix 连接建 `http_transport.Outbox(_write_line, maxsize=256, on_close=_abort_conn)`；`send()` 对 `Outbox.is_progress(obj)` 强制 `block=False`；`http_transport.py:74-201` 的 `Outbox` 是 deque + 条件变量 + 独立写线程，满则丢弃进度并计数（`put` 112-131），终答帧才 `block=True` 且有 5s 上限。
- SSE 两路同样改造：POST+SSE `http_transport.py:409-437`（`events = Outbox(...)`，`on_notification=events.put`）；GET-SSE `http_transport.py:506-519`（`sse_box`，终答 `block=is_terminal`）。
- 写超时：Unix `set_send_timeout(conn, 10)`（`server.py:5019`），SSE 用 `write_with_timeout`（`http_transport.py:212-235`）。

桩探针（`/tmp/aio_probe_h1.py`，不进仓库）：写线程永久阻塞时，`make_notify` 连续 2001 次进度回调耗时 **3.3ms**，`dropped=1993`，调度侧不阻塞 —— H1 的“调度线程被慢客户端卡死”机制已消除。

残余（不是 H1 原缺陷，单列见 N7/N8）：
- 终答入队失败时 `handle()` 的 `send` 返回值被忽略，连接不会主动断开。
- 调度线程仍同步写 JSONL 日志（`Logger.emit`），属磁盘 I/O，不在本轮 H1 的 socket 语义内。
- `handle()` 用同一个 `makefile("rw")` 的 TextIOWrapper 做“读线程 `readline` + 写线程 `write/flush`”，并发安全**UNVERIFIED**。

### B-H2 kill switch 非幂等 —— PASS（已修）

现状证据：`server.py:4731-4792`

- 幂等短路：`4736-4746`，`target == old` 直接返回现状并带 `changed: False`，不做 stop/start，不重采快照。
- 快照只在开启分支采集：`4750-4762`，`self.kill_switch_snapshot = {x.name: x.enabled}`，并写 `ks_cfg["snapshot"]` 落盘；停用循环在快照之后。
- 关闭恢复：`4768-4784`，按快照恢复 `enabled` 与 `spec["enabled"]`，再 `resume()+start_once()`，成功后清空快照并回 `snapshot_restored`。
- 重启接管：`1981-1986` 优先用落盘快照补齐。

桩探针（`/tmp/aio_probe_h2.py`）：两个上游均 `enabled=True`；开启两次 + 关闭一次，结果：
`enable#1 snapshot={'github': True, 'motrix': True}`；`enable#2 changed=False snapshot` 不变、`stops` 不增加；`disable` 后 `enabled=[True, True]`、`spec_enabled=[True, True]`、`snapshot={}`。

残余：**没有回归测试**（全仓 `tests/` 无 `admin/kill_switch` 幂等用例，仅 `test_defect_regressions_20261207.py:442` 覆盖“kill switch 开启时回调不得启用上游”）。建议按总表 §3 B-H2 补一条“连续两次开启再关闭，断言 enabled/spec/snapshot 三者一致”的用例。

### B-H3 停用上游后排队任务/互斥组不释放 —— PASS（已修，带 2 条残余）

现状证据：

| 触发口 | 位置 | 行为 |
|---|---|---|
| 通用内核 | `server.py:896-924` `_cancel_jobs_locked` | 同时扫 `waiting`/`reserved`，置 `state=reason`、`finished_at`、释放 `group_owner`、`event.set()`，锁外通知排队者 |
| 池级取消 | `server.py:926-949` `cancel_pool` | 按 `job.pool.name` 取消并回 `isError` 信封 |
| 连接断连 | `server.py:951-966` + `5100-5109` | 连接 finally 调 `cancel_connection(conn_id)` |
| 上游停机 | `server.py:1899-1917` | `Upstream.stop()` 内部调 `cancel_pool(self.name, "UPSTREAM_DOWN")` |
| 管理停用 | `server.py:4668-4676` | `up.stop()` 后显式 `cancel_pool("UPSTREAM_DISABLED")` |
| kill switch | `server.py:4763-4767` | 每个上游 `stop()` 后显式 `cancel_pool("KILL_SWITCH")` |
| oauth revoke | `server.py:4836-4841` | `stop()` 后 `cancel_pool("OAUTH_REVOKED")` |
| 年龄兜底 | `server.py:738-741`、`968-994` | `max_queue_age_sec=1800`，超龄判 error 并结清 |

测试证据：`tests/test_rework_regressions_20261213.py:168-236` 覆盖 `cancel_pool`（含 `reserved`）、`cancel_connection` 作用域、`_expire_stale_locked`；本地实跑全部通过。

残余（新发现，详见 N2/N3）：
1. 只有 `stop()` 路径会取消；**崩溃但未停用**（watchdog 置 `ready=False` 后重启循环持续失败）没有取消入口，排队任务要等到 1800s 兜底，互斥组在此期间一直占用。
2. 取消原因码被 `stop()` 抢先写成 `UPSTREAM_DOWN`，`KILL_SWITCH`/`UPSTREAM_DISABLED`/`OAUTH_REVOKED` 实际落不到 job 上。

## 2. 新发现问题清单

| ID | 位置 | 事实 | 影响 | 优先级 | 修复建议 |
|---|---|---|---|---|---|
| N1 | `server.py:2648-2673`（`_set_tools_enabled`）、`4688-4698`（三个 admin 入口）；`1011-1027`、`2281-2289`、`1822-1840`（执行侧无复查） | 关闭**单个工具**只改 `disabled_tools` 并落盘，不取消该工具已排队/预约中的 job；`_execute`/`_upstream_call`/`_run_process` 在真正执行前也不复查工具开关 | 用户停用工具后，此前已受理的排队调用仍会执行（进程工具可能是点击/写文件类副作用），与“停用即生效”的直觉冲突 | P2 | 复用 `_cancel_jobs_locked` 增加按工具名取消（`match=lambda j: j.tool in resolved`），在 `_set_tools_enabled(False)` 落盘前调用；执行前再查一次 `disabled_tools` 作为二道闸 |
| N2 | `server.py:738-741`、`968-994`、`996-1009` | 兜底只看绝对排队年龄（1800s），不看池健康度；健康但排队长的任务同样被 `queue timeout` 判死。live 配置多为 fifo/1 并发、单次硬超时 180s，10 个排队任务即约 30 分钟 | 高峰期“本会成功”的调用被误判失败（错误文案还是“执行失败：queue timeout after 1800s”） | P2 | 只在 `job.upstream is not None and job.upstream.ever_ready and not job.upstream.ready`（或池被停用）时才按年龄取消；纯繁忙池不取消，或把阈值改为可配置并显著调大 |
| N3 | `server.py:1899-1917`（stop 内 `UPSTREAM_DOWN`）vs `4668-4673`（`UPSTREAM_DISABLED`）、`4763-4767`（`KILL_SWITCH`）、`4836-4841`（`OAUTH_REVOKED`） | `u.stop()` 先执行并已把该池 waiting 全部取消为 `UPSTREAM_DOWN`，紧随其后的显式 `cancel_pool(<具体原因>)` 命中 0 条 | `aio_task_status/aio_task_result` 永远看不到 `KILL_SWITCH`/`UPSTREAM_DISABLED`/`OAUTH_REVOKED`，排障只能看到笼统的 `UPSTREAM_DOWN`；同步等待方也只会收到 `CANCELLED`（`3151-3163`） | P3 | 给 `stop(reason="UPSTREAM_DOWN")` 增参并由调用方传入具体原因；或先 `cancel_pool(具体原因)` 再 `stop()`；同步路径把 `job.result` 的原因文本透出到错误 `message` |
| N4 | `server.py:1268-1285`（`Upstream._env`）vs `2410-2425`（`_env_for_process`） | L7 只修了进程工具：`_env_for_process` 会剔除 `AIO_MCP_TOKEN`/`AIO_MCP_HTTP_TOKEN_REF`/`*_SECRET*`，但 **stdio 上游子进程**仍 `os.environ.copy()` 全量继承 | 11 个第三方 MCP 上游可读到中枢 HTTP bearer；当前 HTTP 关闭，属潜伏 | P3 | 抽公共 `_child_env()` 给两条路径共用；上游仅按 `spec["env"]` 白名单注入 |
| N5 | `server.py:3401-3426`（`_task_status`）、`3519-3539`（`aio_cancel`）vs `3448-3457`（`_task_result`） | L4 只修了 `aio_task_result`：`_task_status` 与 `aio_cancel` 对不存在 ticket 仍回普通文本，无 `isError/structuredContent.state` | Agent/测试的 `ok()` 判据会把“ticket 不存在”当成功 | P3 | 两处对齐 `_task_result`：`isError: true` + `structuredContent.state="missing"` |
| N6 | `server.py:809-853`（`_take_next` 的 `except`） | 记账异常分支只清 `waiting`、置 error、`event.set()`；若异常发生在 `self.running[job.ticket] = job` 之后（如 `pool` 为 None 时 `self.up_running[pool.name]`），**不会** `running.pop`、不回滚 `up_running/tool_running` | 幽灵占用全局并发槽；累计 `global_max` 次后调度永久停摆（正是 M2 想防的静默停摆）。当前生产路径 `job.pool` 恒非空，触发条件未证 → 防御缺口 | P3（UNVERIFIED 触发） | `except` 内补 `self.running.pop(job.ticket, None)` 与计数器按实际自增回滚，或在 try 前先完成 `pool` 取值 |
| N7 | `server.py:5040-5043`（`send`）、`5058-5093`（读循环）；`http_transport.py:81-83,112-131` | `Outbox` 文档要求“终答也满则返回 False，调用方据此关连接”，但 Unix `send()` 直接 `return outbox.put(...)`，读循环/`handle_call` 全都不看返回值 | 对端不读且 5s 内腾不出队列时终答被静默丢弃，连接照旧存活，客户端只能等到自身超时 | P3 | `send()` 在 `block=True` 且 `put` 返回 False 时调 `_abort_conn()` 并记一次 drop；或让 `process_message` 检查 `send` 返回值后断连 |
| N8 | `server.py:855-874`（`_loop` 内 `logger.emit("queue_start")`）、`355-385`（`Logger.emit`） | 调度线程每启动一个 job 都同步 `os.open/write/close` 写 JSONL，且全局 `Logger.lock` 与所有调用线程、跨零点 `prune()` 共用 | 日志盘慢/锁竞争（大响应写日志、午夜 prune 扫描）时调度线程仍会停顿；与 H1“调度线程不做阻塞 I/O”的原则不一致 | P3 | 队列/启动类事件改异步日志队列（或批量缓冲），`prune` 移出锁外 |
| N9 | `server.py:3925-3933` + `2838-2867`；`5137-5151` | 每个 `tools/call` 独立起线程且无上限；连接线程也是每连接一条；请求行上限 16MB | 同 uid 客户端（异常 IDE/脚本）可制造大量“受理后等 60s”的线程与 16MB 级请求，线程/内存压力最终会让调度线程的 `Thread.start()` 失败（M2 场景） | P3 | 全局/每连接在途调用 semaphore（如 64/16），超限直接回 `-32000 busy` 并断连；与 `MAX_REQUEST_LINE_CHARS` 同批复核 |
| N10 | `server.py:3857-3867`、`4414-4448`、`4450-4470` | 连接首个真实请求且 `client_name=unknown` 时，在**读循环线程**里同步跑 `/bin/ps`（最多 5 次、每次 1s 超时）；`admin/status` 还会对每个 active client 逐个补 `ps` | 首包延迟可达数秒；GUI 轮询 `admin/status` 时线程被拖慢；`_client_app_cache` 无淘汰 | P3 | 身份探测移到后台线程（先返回 `unknown`，随后补写），缓存加 LRU/上限 |
| N11 | `server.py:5014-5023` | 同一个 `conn.makefile("rw", buffering=1, encoding="utf-8")` 返回的 TextIOWrapper，由读循环线程 `readline` + Outbox 写线程 `write/flush` 并发使用 | CPython 文本层并发读写的线程安全性没有契约保证；极端交错下可能出现状态异常（未复现） | P3（UNVERIFIED） | 读写各用独立 file 对象（`makefile("r")`/`makefile("w")`）或写侧改为 `conn.sendall` + 锁；macOS 真机压测复核 |
| N12 | `server.py:1509-1511`（`LATE_TTL=540`）、`3575-3588`（`_prune_loop` 对 `timeout_pending` 保留到 900s）、`3486-3494` | 迟到结果 540s 就被 TTL 清掉，但 job 仍以 `timeout_pending` 保留到 900s | 540–900s 窗口内 `aio_task_result` 回“迟到结果尚未到达，可稍后再取”，实际结果已被清，误导调用方 | P3 | `_prune_loop` 的 `timeout_pending` 保留窗口改为 `LATE_TTL`（或更短），过期后 `state="error"` + `result` 明确“结果已过期” |

## 3. 本轮顺带复核（同属后端范围、上一轮已列条目）

| 项 | 位置 | 状态 | 说明 |
|---|---|---|---|
| M2 调度线程异常存活 | `855-894`、`5193-5206` | PASS | `_loop` 每轮 try/except 结清 job；健康循环 30s 探活并重建调度线程；残余见 N6 |
| M10 断连回收排队任务 | `951-966`、`5100-5109`、`2571-2586` | PASS | Unix/带会话 HTTP 用同一 `connection_id` 口径，断连即取消；有单测 |
| M12 配置落盘失败不可见 | `2140-2157`、`5527-5542` | PASS | `save_config` 返回 `(ok,error)`，`_persist_result` 回 `persisted/persist_error` |
| M14 坏配置启动无日志 | `5557-5578` | PASS | 构造包 try/except，写 `startup_fatal` + stderr，退出码 1 |
| L3 TTL 口径冲突 | `1509-1511`、`3575-3588` | 部分 | `LATE_TTL` 已降到 540 < 600，但产生新的 540–900s 误导窗口（N12） |
| L4 缺失 ticket 语义 | `3401-3426`、`3448-3457`、`3519-3539` | 部分 | 只修了 `aio_task_result`；`_task_status`/`aio_cancel` 未修（N5） |
| L5 前缀反查参与准入 | `2588-2607`、`2991` | PASS | `handle_call` 改用 `_owner_upstream`（严格路由/清单归属），前缀只留提示 |
| L6 错误信封未脱敏 | `2774-2779` | PASS | `cause` 走 `_redact_value`，`raw` 走 `_redact_text` |
| L7 子进程环境泄漏 | `2410-2425` vs `1268-1285` | 部分 | 进程工具已修，stdio 上游未修（N4） |
| L8 停机串行收尾 | `1628-1679`、`5370-5386` | 部分 | 单上游宽限降到 0.3s；仍是“逐个 stop”，最坏约 11×(0.3+0.5) 秒；无统一 deadline |
| L14 单行无上限 | `49`、`5059-5070` | PASS | `readline(16MB)` + 超限回 `-32600` 并断开；口径为“字符数”而 HTTP 为字节数，64MB 级 UTF-8 行仍可达，建议按字节计数 |

## 4. 验证方法与证据

1. 源码核对：`server.py` 上述区间逐行阅读；`http_transport.py:74-235、409-437、489-519` 只读核对（跨域文件不改）。
2. 进程内桩探针（临时文件在 `/tmp`，未写入仓库）：
   - `/tmp/aio_probe_h1.py`：`Outbox` + `make_notify`，写线程永久阻塞，2001 帧 3.3ms、`dropped=1993`。
   - `/tmp/aio_probe_h2.py`：kill switch 连续两次开启再关闭；`Upstream.stop()` 调用 `cancel_pool("UPSTREAM_DOWN")`。
3. 全量单测：`python3 -m unittest discover -s tests -p 'test_*.py'` → `Ran 160 tests, FAILED (failures=3, skipped=2)`。
4. 定向回归：`tests.test_rework_regressions_20261213` + `tests.test_defect_regressions_20261207` 共 46 条全绿，含 H3 的 4 条取消/过期用例。

### 4.1 3 条测试失败的环境归因（非代码缺陷）

| 测试 | 断言 | 归因 |
|---|---|---|
| `test_lifecycle_identity.CommandPathResolutionTest.test_local_bin_is_added_and_bare_command_resolved` | `shutil.which("github-mcp-server")` 为 None | 沙箱未安装该二进制；macOS 在役机才有 |
| `test_mcp_wire.WireTest.test_active_client_status_tracks_initialize_and_disconnect` | `peer_pid` 不是 int | `LOCAL_PEERPID(0x002)` 是 macOS 专有，Linux `getsockopt` 失败 → `None`（`server.py:5045-5050`） |
| `test_mcp_wire.WireTest.test_idle_connection_registers_active_client` | 找不到 `peer_pid == os.getpid()` 的行 | 同上，行里 `peer_pid=None` |

> 后两条**必须在 macOS 真机复跑**；Linux 结论只能是“环境不满足，未能判 FAIL”。

## 5. 未验清单（没跑就是没跑）

1. 未做真实慢客户端/SSE 反压注入：H1 只到“回调不阻塞”的桩级证据；端到端连接行为 UNVERIFIED。
2. 未在 macOS 真机验证 `LOCAL_PEERPID` 路径、钥匙串 OAuth、launchd KeepAlive、GUI 联动。
3. 未启用 HTTP 面（`enabled=false`），Bearertoken/SSE/streamable-http 边界未实测。
4. N6 的 `pool is None` 记账异常、N11 的 TextIOWrapper 并发读写、N3 的原因码顺序均未构造竞态复现，按源码事实/防御缺口定性。
5. 未做压力实验（N2 的 30 分钟排队、N9 的线程上限）。

## 6. 建议的修复顺序（仅建议，本轮未改）

1. **N1（P2）**：工具级停用与 H3 共用取消内核 —— 同一处代码可同时收口“停用即生效”。
2. **N2（P2）**：兜底取消加“仅 not-ready/停用池”条件，避免误杀健康长队列；顺手把 `max_queue_age_sec` 提为可配置。
3. **N3 + N5 + N7（P3，一次提交）**：取消原因码透传、缺失 ticket 结构化、终答入队失败断连——都是“错误语义可诊断性”的同一批。
4. **N4 + N8 + N9 + N10 + N11 + N12（P3，按需）**：环境隔离、日志异步化、在途调用上限、身份探测移出读循环、读写 file 分离、TTL 口径统一。
5. 补回归测试：H2 幂等、N1 工具停用取消、N2 健康池不误杀。全部 Python 用例应在 macOS 与 Linux 都能跑；涉及 `peer_pid` 的用例加平台跳过。

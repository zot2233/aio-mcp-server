# AIOMCP N1–N12 修复 SPEC

- 版本：2026-12-14 / v1（只出 spec，未改代码）
- 依据：[AIOMCP_后端复核.md](./AIOMCP_后端复核.md)（同目录），复核基线 `0653c3d`
- 范围：`server.py` 协议入口、调度层、上游管理；`tests/`
- 边界：**不改** `http_transport.py`、`auth.py`、`gui/`、动画与任何 UI 资源；跨域需求在条目内标注责任角色
- 三态口径：PASS / FAIL / UNVERIFIED；本轮所有验收在 Linux 沙箱先跑，macOS 专有行为回真机复核
- 通用前置：每条独立提交、独立测试；改前先跑基线
  ```bash
  python3 -m unittest discover -s tests -p 'test_*.py'
  # 基线：Ran 160 tests, FAILED (failures=3, skipped=2)
  # 3 条失败为 macOS 环境依赖（LOCAL_PEERPID ×2、github-mcp-server 二进制 ×1）
  ```

## 0. 批次与实施顺序

| 批次 | 条目 | 优先级 | 说明 |
|---|---|---|---|
| A | N3 → N1 → N2 | P3 → P2 → P2 | N3 先把取消原因码打通，N1 复用同一取消内核；N2 改过期判定与配置 |
| B | N5、N7、N12 | P3 | 错误语义一致性：缺失 ticket、终答丢弃、TTL 窗口 |
| C | N4、N8 | P3 | 子进程环境隔离、日志异步化（各带运行期开关） |
| D | N6、N9、N10、N11 | P3 | 防御性记账、在途调用上限、身份探测移出读循环、读写 file 分离；N11 最后做并保持 UNVERIFIED |

依赖：N1 依赖 N3 的 `stop(reason=...)`；N9 需先与协议/客户端席对齐 `-32000 busy` 语义；N7 的 HTTP 分支需 HTTP 传输席配合。

## 1. N3 取消原因码被 `stop()` 抢占（P3）

### 问题与根因
`Upstream.stop()` 内部固定 `cancel_pool(name, "UPSTREAM_DOWN")`（`server.py:1899-1917`）；调用方随后再 `cancel_pool(<具体原因>)`（管理停用 `4668-4676`、kill switch `4763-4767`、oauth revoke `4836-4841`）时队列已空，命中 0 条。结果 `job.state` 永远是 `UPSTREAM_DOWN`，`KILL_SWITCH`/`UPSTREAM_DISABLED`/`OAUTH_REVOKED` 是死代码；同步等待方只拿到笼统 `CANCELLED`（`3151-3163`）。

### 具体改法
1. `Upstream.stop(self, reason="UPSTREAM_DOWN")`，内部改调 `self.scheduler.cancel_pool(self.name, reason)`。
2. 调用方传具体原因并删除紧随其后的重复 `cancel_pool`：
   - `AioServer.stop` 遍历上游 → `"SHUTDOWN"`
   - `admin/set_enabled` 停用 → `"UPSTREAM_DISABLED"`
   - `admin/kill_switch` 开启 → `"KILL_SWITCH"`
   - `admin/oauth_revoke` → `"OAUTH_REVOKED"`
   - `_enable_after_auth` 失败分支 → `"AUTH_REQUIRED"`
3. `_upstream_call` 的 `job.cancelled` 分支：`code` 保持 `CANCELLED`（避免客户端枚举变化），`data.reason = job.state`，`message` 拼接 `job.result` 中的中文原因文本（若有）。
4. 修正 `_expire_stale_locked` 的 reason 常量命名（见 N2），与上述原因码区分。

### 涉及文件与接口
- `server.py`：`Upstream.stop` 签名（内部接口，仅 `server.py` 调用）、`Scheduler.cancel_pool`（不变）、`AioServer.stop/_admin/_enable_after_auth/_upstream_call`。
- 不涉及 config 结构变化。

### 风险与回滚
- 风险：`stop()` 的新参默认值必须保持 `UPSTREAM_DOWN`，否则 `server.py` 内部遗漏调用点会改变既有日志口径；`stop` 调用点需全量 grep（`stop(` 共 5 处）。
- 回滚：`git revert` 单条提交即可；无持久化副作用。

### 测试与验收口径
- 新增 `tests/test_rework_regressions_20261214.py::CancelReasonTest`：
  - `stop(reason="KILL_SWITCH")` 后，该池 waiting job `state=="KILL_SWITCH"`、`finished_at` 非空、`group_owner` 释放、`event.is_set()`；
  - 四个原因码各一条参数化断言；
  - 同步等待路径：`_upstream_call` 返回体内出现原因文本，`data.reason` 等于 `job.state`。
- 验收：FAIL→PASS；`tests/test_rework_regressions_20261213.py` 现有 4 条取消用例不回归。

### 责任
MCP 后端席（本席）。不涉及跨协议/凭据/macOS。

## 2. N1 工具级停用不取消排队任务（P2）

### 问题与根因
`_set_tools_enabled`（`server.py:2648-2673`）只改 `disabled_tools` 并落盘，不触碰调度队列；而 `_execute`（`1011-1026`）在真正执行前不复查开关，`_upstream_call/_process_call` 的开关检查只在受理时（`2995-3008`）。已受理的排队任务在停用后仍会执行，进程工具可能产生点击/写文件等副作用。

### 具体改法
1. 调度层新增按谓词取消的公共入口（复用 N3 的内核）：
   ```python
   # Scheduler
   def cancel_jobs(self, predicate, state="cancelled", result=None) -> int:
       with self.cv:
           return self._cancel_jobs_locked(predicate, state=state, result=result)
   def cancel_tools(self, tools: set[str], reason="TOOL_DISABLED") -> int:
       return self.cancel_jobs(lambda j: j.tool in tools, state=reason,
                               result=_cancelled_envelope(reason))
   ```
   `_cancel_jobs_locked` 已具备 waiting/reserved 双扫、`group_owner` 释放、锁外通知（`896-949`），不改语义。
2. `_set_tools_enabled(names, enabled=False)`：在 `disabled_tools.update(resolved)` **之前**求差集 `newly = [n for n in resolved if n not in self.disabled_tools]`；落盘后调用 `self.scheduler.cancel_tools(set(newly), "TOOL_DISABLED")`；返回体增加 `cancelled: <int>`（可选，向后兼容）。
3. 执行前二次闸（防御竞态：`_take_next` 已取走但尚未执行）：`Scheduler._execute` 首行调用新增 `self.server.execution_block_reason(job)`：
   ```python
   # AioServer
   def execution_block_reason(self, job):
       if self.disabled_reason(job.tool):   # 保持返回文本口径
           return "TOOL_DISABLED"
       if job.upstream is not None:
           if not job.upstream.enabled: return "UPSTREAM_DISABLED"
           if self.kill_switch:         return "KILL_SWITCH"
       return None
   ```
   命中时置 `state=reason`、`result=isError 信封`、`error=中文原因`，跳过 `_run_process`/`upstream.execute`，交由既有 `finally: self.finish(job)` 收尾。
4. `Scheduler` 已持有 `self.server`（`_execute` 现用 `self.server._run_process`），无需新增构造参数。

### 涉及文件与接口
- `server.py`：`Scheduler.cancel_jobs/cancel_tools`、`AioServer._set_tools_enabled/execution_block_reason`、`Scheduler._execute`。
- `_set_tools_enabled` 返回体新增字段属向后兼容扩展；`admin/set_tool_enabled`、`admin/set_upstream_tools_enabled`、`admin/tool_switches` 三个入口自动生效，无需改协议。

### 风险与回滚
- 风险 1：把“停用工具”从“不影响在途”改为“取消排队”，行为变化需在变更说明中标注；执行中（running）任务不取消（与 H3 口径一致）。
- 风险 2：`_set_tools_enabled` 在配置锁内调用 `cancel_tools`（调度 cv），需确认锁序：config_lock → scheduler.cv 与现有 `_admin` → `refresh()` 一致，无反向路径（已核对 `_loop` 不取 config_lock）。
- 回滚：单独提交；若只想回退取消行为，可仅移除 `cancel_tools` 调用，`execution_block_reason` 保留无副作用。

### 测试与验收口径
- `ToolDisableCancelTest`：
  1. 构造 `Scheduler`（沿用 `test_rework_regressions_20261213.py` 的桩）提交 3 个 `tool=x` 的 waiting job，调 `cancel_tools({"x"})` → 3 条 `state=="TOOL_DISABLED"`、队列空、组释放；
  2. `_set_tools_enabled(["x"], False)` 端到端 → 返回 `cancelled>=1`，`disabled_reason("x")` 非空；
  3. `_execute` 前闸：running 前把工具置灰，断言 `execute` 未被调用（mock）、`result.isError` 为真、`finish` 正常回收槽位。
- 验收：FAIL→PASS；停用后新调用仍被受理期拒绝（`2995-3008`）不变。

### 责任
MCP 后端席。GUI 前端席仅需知悉返回体新增 `cancelled` 字段（可选展示，不新增动画）。

## 3. N2 过期兜底误杀健康长队列（P2）

### 问题与根因
`_expire_stale_locked`（`server.py:968-994`）只看绝对排队年龄（`max_queue_age_sec=1800`，`738-741`），不看池是否可用；健康但繁忙的 fifo/1 并发上游（live 配置单次硬超时 180s）在约 11 个排队任务后即触发误杀，错误文案还是“执行失败：queue timeout after 1800s”。该兜底是为 H3 的“上游永不就绪”场景加的，实现范围大于设计意图。

### 具体改法
1. 过期条件收紧为“池不可用”：
   ```python
   for job in list(self.waiting):
       up = job.upstream
       if up is None:            # 进程池：不按年龄杀
           continue
       if up.ready:              # 健康池：绝不按年龄杀
           continue
       if now - job.enqueued <= age:
           continue
       self._cancel_job_locked(job, state="QUEUE_EXPIRED", ...)
   ```
2. 阈值可配置：`settings.max_queue_age_sec`（默认 1800，范围 60–86400），`AioServer.__init__` 读取后赋给 `scheduler.max_queue_age_sec`；`admin/set_queue` 增加可选 `max_queue_age_sec`，校验后立即生效并落盘。
3. 文案与状态：`state="QUEUE_EXPIRED"`、`error="排队超时：上游 <name> 在 <N>s 内未恢复可用（任务未执行）"`；`_upstream_call` 对 `QUEUE_EXPIRED` 走专门分支，不再套用“执行失败”。
4. 与 H3 的关系不变：`stop()` 路径仍走 `cancel_pool`，年龄兜底只覆盖“崩溃未停用”的残余场景。

### 涉及文件与接口
- `server.py`：`Scheduler._expire_stale_locked`、`AioServer.__init__`、`_admin("admin/set_queue")`、`_upstream_call`。
- 配置：`upstreams.json` 的 `settings.max_queue_age_sec`（新增，缺省即默认值，旧配置无需迁移）。

### 风险与回滚
- 风险：健康池不再自动过期，若上游“ready=True 但实际卡死”会一直排队（现有 60s 受理等待会先超时返回 pending，任务仍留在队里直到执行或断连取消）；需保留“断连取消”与人工 `aio_cancel` 作为出口。
- 风险：把阈值写进 `settings` 后，若 GUI 允许编辑需做范围校验（GUI 侧可选，非本期验收项）。
- 回滚：恢复无条件年龄判定只需还原该函数 10 行；配置项可保留不读。

### 测试与验收口径
- `QueueExpiryTest`（monkeypatch `time.time`）：
  1. 健康池 job 年龄 2000s → 不被过期，仍 `waiting`；
  2. `up.ready=False` 的 job 年龄 1801s → `QUEUE_EXPIRED`、`event` 置位、组释放；
  3. 进程池 job 年龄 4000s → 不过期；
  4. `settings.max_queue_age_sec=600` → 601s 即过期。
- 验收：FAIL→PASS；`test_rework_regressions_20261213.py` 现有 `_expire_stale_locked` 用例按新条件更新并通过。

### 责任
MCP 后端席。若把阈值暴露到 GUI 设置页，交 GUI 前端席（本期不要求）。

## 4. N5 缺失 ticket 的返回语义只修了一半（P3）

### 问题与根因
L4 只修了 `aio_task_result`（`server.py:3448-3457`）；`_task_status`（`3401-3426`）与 `aio_cancel`（`3519-3539`）对不存在 ticket 仍返回普通文本，没有 `isError`/`structuredContent`，Agent 侧 `ok()` 判据会把“ticket 不存在”当成功。

### 具体改法
两处缺失分支统一为：
```python
return {"content": [{"type": "text", "text": f"没有 ticket={ticket} 的任务（可能已过 TTL）"}],
        "isError": True,
        "structuredContent": {"ticket": ticket, "state": "missing"}}
```
文案与 `_task_result` 保持一致；`aio_cancel` 对“已结束/不可取消”维持现有非错误语义（那是正常业务分支，不动）。

### 涉及文件与接口
- `server.py`：`_task_status`、`_cancel`。
- 下游影响：客户端若按文本判成功需同步调整（协议/客户端席知悉即可，返回结构只增不减）。

### 风险与回滚
- 风险：个别脚本以 `not isError` 判“ticket 存在”，会由假成功变为显式错误——这是修复目标。
- 回滚：单条提交 revert。

### 测试与验收口径
- `tests/test_mcp_wire.py` 增加两条：`aio_task_status`/`aio_cancel` 传不存在的 ticket → `isError is True`、`structuredContent.state == "missing"`；`aio_task_result` 既有用例不回归。
- 验收：FAIL→PASS。

### 责任
MCP 后端席；协议/客户端席确认错误口径。

## 5. N7 终答入队失败被静默丢弃（P3）

### 问题与根因
`Outbox` 契约要求“终答也满则返回 False，调用方据此关连接”（`http_transport.py:81-83`、`112-131`），但 Unix `handle()` 的 `send()` 直接返回 `outbox.put(...)`（`server.py:5040-5043`），读循环与 `handle_call` 都不看返回值。对端不读且 5s 内腾不出队列时，响应被丢，连接照旧存活，客户端只能等自身超时。

### 具体改法
1. Unix 侧：
   ```python
   def send(obj, block=True):
       if http_transport.Outbox.is_progress(obj):
           block = False
       ok = outbox.put(obj, block=block, timeout=5.0)
       if not ok and block:
           logger.emit("client_send_dropped", connection_id=..., event="terminal")
           _abort_conn()
       return ok
   ```
   `_abort_conn` 已存在且幂等（`5100-5109` 附近的闭包），复用，不新增连接管理逻辑。
2. HTTP 侧（可选、跨域）：`dispatch_sync`（`server.py:3970`）在 `events.put(resp, block=True, timeout=5.0)` 返回 False 时调用 `on_close`/标记会话失效；`http_transport.py` 由 HTTP 传输席决定是否传入该回调。HTTP 面当前 `enabled=false`，本期只做 Unix，HTTP 分支标 UNVERIFIED 并挂账。

### 涉及文件与接口
- `server.py`：`handle()` 的 `send` 闭包；`dispatch_sync` 若做 HTTP 分支需增可选 `on_close` 参数（默认 None，向后兼容）。
- `http_transport.py`：**本席不改**；若需要，交 HTTP 传输席。

### 风险与回滚
- 风险：误判“队列满”导致健康连接被断；`put` 只在 `block=True` 且 5s 超时后返回 False，正常客户端不会触发。
- 回滚：移除 `if not ok and block` 分支即可恢复旧行为。

### 测试与验收口径
- `SendDropTest`：假 `Outbox`（写线程永久阻塞、maxsize=1），填满后调用终答 `send` → 断言 `put` 返回 False 后 `_abort_conn` 被调用（mock 计数 1）、`logger` 有 `client_send_dropped`、返回值 False；
- 进度帧同场景 → 不 abort、仅计数 drop；
- 验收：FAIL→PASS；正常连接回归用例（`test_mcp_wire`）全绿。

### 责任
MCP 后端席（Unix）；HTTP 分支交 HTTP 传输席，协议/客户端席确认“断连即可重试”的行为可接受。

## 6. N12 迟到结果 TTL 与任务保留窗口矛盾（P3）

### 问题与根因
`LATE_TTL=540`（`server.py:1509-1511`），迟到结果 540s 被清；但 `_prune_loop`（`3575-3588`）把 `timeout_pending` 任务保留到 900s，`_task_result` 在结果已清后仍提示“迟到结果尚未到达，可稍后再取”（`3486-3494`），540–900s 窗口误导调用方。

### 具体改法
1. `_prune_loop` 统一用 TTL 常量：`timeout_pending` 的保留上限改为 `LATE_TTL + 60`（60s 为写回/取件缓冲），不再用 900。
2. 超过 `LATE_TTL` 的“挂起待取”任务在下一次 prune 时改写终态：
   ```python
   job.state = "error"
   job.result = {"content": [{"type": "text",
       "text": f"ticket={tk} 的迟到结果已过期（超过 {LATE_TTL}s），请重试"}],
       "isError": True}
   job.finished_at = now
   ```
   即“已过期”与“尚未到达”两个语义分离，不再同时存在。
3. `_task_result` 的 `timeout_pending` 分支保留原逻辑；新增 `state=="error"` 且带“已过期”结果时直接返回该结果。

### 涉及文件与接口
- `server.py`：`_prune_loop`、`_task_result`（仅分支接线）、常量注释。
- 无配置/协议结构变化。

### 风险与回滚
- 风险：现有测试若断言 900s 需同步修改（`tests/test_rework_regressions_20261213.py` 中 TTL 用例）；极端慢上游在 600s 内补取结果将失败，需在文案中明确“请重试”。
- 回滚：单条提交 revert。

### 测试与验收口径
- `LateResultTtlTest`（monkeypatch 时间）：
  1. 541s：迟到结果已清、任务仍 `timeout_pending` → `_task_result` 返回“已过期”（非“尚未到达”）；
  2. 601s：任务被 prune 移除 → `_task_result` 返回 `state="missing"`；
  3. 539s 内补取成功 → 原成功路径不回归。
- 验收：FAIL→PASS；原 TTL 用例按新口径更新。

### 责任
MCP 后端席。

## 7. N4 stdio 上游子进程仍继承中枢密钥（P3）

### 问题与根因
L7 只修了进程工具（`_env_for_process`，`server.py:2410-2425` 会剔除 `AIO_MCP_TOKEN`/`AIO_MCP_HTTP_TOKEN_REF`/`*_SECRET*`）；`Upstream._env`（`1268-1285`）仍 `os.environ.copy()` 全量继承，11 个第三方 MCP 上游可读到中枢 HTTP bearer（当前 HTTP 关闭，属潜伏）。

### 具体改法
1. 模块级抽出公共过滤：
   ```python
   HUB_SECRET_KEYS = ("AIO_MCP_TOKEN", "AIO_MCP_HTTP_TOKEN_REF")
   HUB_SECRET_PREFIXES = ("AIO_MCP_",)
   def strip_hub_secrets(env): ...
   ```
2. `Upstream._env`：`env = strip_hub_secrets(os.environ.copy())` → 叠加 `env_spec`（`${VAR}` 展开仍从原始 `os.environ` 取值）→ 最后注入该上游 `token_env`。
3. `_env_for_process` 改为复用 `strip_hub_secrets`，保留其额外规则（如 `*_SECRET*`）。
4. 核查 `upstreams.json` 是否有上游显式依赖 `AIO_MCP_*`：当前 `env` 段只出现 `GITHUB_*`/`MOTRIX_*` 等，无一命中前缀。

### 涉及文件与接口
- `server.py`：新增模块级常量/函数、`Upstream._env`、`_env_for_process`。
- 无配置结构变化；`token_env` 注入路径不变。

### 风险与回滚
- 风险：某上游未来若需要 `AIO_MCP_*` 变量会被剥离；需在 `spec` 层允许显式白名单（`env_spec` 中显式写值即可，不走继承）。
- 回滚：还原 `_env` 一行即可；无持久化影响。

### 测试与验收口径
- `ChildEnvIsolationTest`：
  1. `os.environ["AIO_MCP_TOKEN"]="x"` 后，`Upstream._env()` 结果无该键、`PATH` 保留、`env_spec` 值存在；
  2. `_env_for_process` 同样无该键且保留原有 `*_SECRET*` 剔除；
  3. 上游 `token_env` 注入仍存在。
- 验收：PASS 需单测通过；macOS 真机需复核“钥匙串取 token → 注入 upstream env → 上游可用”链路（**必须真机**）。

### 责任
MCP 后端席；凭据席确认上游凭据仅经 `token_env`/钥匙串注入、无 env 继承依赖；macOS 真机验证交发布/测试席。

## 8. N8 调度线程仍同步写 JSONL 日志（P3）

### 问题与根因
`_loop` 每启动一个 job 调 `logger.emit("queue_start", ...)`（`server.py:855-874`），`Logger.emit`（`355-385`）同步 `open/write/close` 且与所有调用线程、跨零点 `prune()` 共用同一把锁；磁盘慢或锁竞争时调度线程停顿，与 H1“调度线程不做阻塞 I/O”的原则不一致。

### 具体改法
1. `Logger` 增加可选的异步写模式（默认开启，保留同步实现作回滚）：
   - `queue.Queue(maxsize=4096)` + 单写线程（daemon）；`emit()` 只 `put_nowait`，满则 `dropped_logs += 1` 并限频告警；
   - 写线程内完成原 `open/write/close`、跨零点 `prune`；
   - 新增 `flush(timeout=2.0)`；`close()` 在 `AioServer.stop`/`main` finally 调用。
2. `admin/logs` 读取前先 `logger.flush()`（保证“刚发生的事件可见”）；测试读取日志文件前同样 flush。
3. 回滚开关：`settings.log_async=false` → 构造时走旧同步实现（保留原函数体，重命名 `_emit_sync`）。

### 涉及文件与接口
- `server.py`：`Logger` 类、`admin/logs` 分支、`AioServer.stop`/`main` 收尾。
- 配置：`settings.log_async`（默认 true；缺省即 true，旧配置兼容）。

### 风险与回滚
- 风险 1：日志时序/丢失，排障依赖日志的场景需靠 `flush()` 与 `dropped_logs` 指标兜底；
- 风险 2：进程异常退出时队列内日志丢失（最多 2s）；`signal` 收尾路径必须 `flush()`（已有 `on_signal` → `server.stop()` 可挂 flush）。
- 回滚：配置置 false 立即恢复同步；代码级 revert 单条提交。

### 测试与验收口径
- `LogAsyncTest`：
  1. monkeypatch `Logger._write_line` 为 sleep 0.2，提交 20 条 → `emit` 总耗时 < 50ms；`flush()` 后文件行数 == 20；
  2. 队列打满（maxsize 设 2）→ 有 `dropped_logs` 计数、不抛异常、不阻塞；
  3. `settings.log_async=false` → 行为与基线一致（逐条落盘）。
- 验收：FAIL→PASS；现有日志断言用例在 flush 后通过。

### 责任
MCP 后端席。日志文件格式/字段不变，GUI 日志页无需改动（GUI 前端席知悉）。

## 9. N6 `_take_next` 记账异常可能漏回滚槽位（P3，UNVERIFIED 触发）

### 问题与根因
`_take_next` 的 `except`（`server.py:836-852`）只清 `waiting`、置 error、`event.set()`；若异常发生在 `self.running[job.ticket] = job` 之后（例如 `pool` 为 None 时 `self.up_running[pool.name]` 抛 `AttributeError`），`running` 与 `up_running/tool_running` 都不回滚，幽灵占用全局并发槽，累计 `global_max` 次后调度停摆（M2 想防的静默停摆）。当前生产路径 `job.pool` 恒非空，触发条件未证 = **UNVERIFIED**。

### 具体改法
1. 抽出唯一释放函数，供 `finish()` 与异常回滚共用：
   ```python
   def _release_slot_locked(self, job):
       self.running.pop(job.ticket, None)
       pool = job.pool
       if pool is not None:
           self.up_running[pool.name] = max(0, self.up_running[pool.name] - 1)
           key = (pool.name, job.tool)
           self.tool_running[key] = max(0, self.tool_running[key] - 1)
   ```
2. `finish()` 改调该函数；`_take_next` 的 `except` 中也调用它（幂等），再置 error/`event.set()`。
3. 计数器自增前先取 `pool = job.pool`；`pool is None` 时直接走 error 分支，不注册 `running`。

### 涉及文件与接口
- `server.py`：`Scheduler.finish`、`_take_next`、新增私有方法。

### 风险与回滚
- 风险：`finish` 语义变化可能影响现有计数断言；`_release_slot_locked` 用 `max(0, ...)` 与现状一致。
- 回滚：单条提交 revert。

### 测试与验收口径
- `SlotRollbackTest`：
  1. 构造 `job.pool=None` 提交 → 不进 `running`、无计数负数、后续 job 仍可启动；
  2. monkeypatch `_recompute_locked` 在注册后抛异常 → `running` 为空、`up_running/tool_running` 归零、`event.is_set()`、下一个 job 正常启动；
  3. `finish` 正常路径计数与基线一致。
- 验收：注入用例 PASS；真实触发路径保持 UNVERIFIED，需在 spec 中注明“未构造生产等价复现”。

### 责任
MCP 后端席。

## 10. N9 `tools/call` 线程与在途调用无上限（P3）

### 问题与根因
`process_message` 对每个 `tools/call` 起独立线程（`server.py:3925-3933`），无全局/连接级上限；连接线程每连接一条；请求行上限 16MB（`49`、`5059-5070`）。异常客户端可制造大量“受理后等 60s”的线程与内存压力，最终让调度线程 `Thread.start()` 失败（M2 场景）。

### 具体改法
1. 新增设置：`settings.max_inflight_calls=64`、`max_inflight_per_connection=16`。
2. `AioServer` 持有 `self._inflight = threading.BoundedSemaphore(max_inflight_calls)`；`conn_ctx["inflight"]` 用 `threading.Lock` 计数。
3. `process_message` 的 `tools/call` 分支：先非阻塞获取两级额度，任一失败 → 回 `-32000`：
   ```json
   {"code": -32000, "message": "中枢繁忙：在途调用已达上限（全局 64 / 本连接 16）",
    "data": {"retryable": true, "scope": "global|connection", "retry_after_sec": 1}}
   ```
   不启动线程；成功启动后在 `run_call` 的 `finally` 释放两级额度。
4. 计数只在 `tools/call` 生效；`admin/*`、`tools/list` 不受限，避免管理面被业务流量饿死。

### 涉及文件与接口
- `server.py`：`AioServer.__init__`、`process_message` 的 `tools/call` 分支、`run_call` finally。
- 配置：两个新 `settings` 键。
- 协议接口：新增 `-32000 busy` 语义（仅过载时出现）。

### 风险与回滚
- 风险 1：正常高频客户端（如 IDE 批量调用）可能首次遇到 BUSY，需与协议/客户端席确认错误码与重试策略；
- 风险 2：额度泄漏（finally 未覆盖的异常路径）会永久减容——用 `BoundedSemaphore` + 单一释放点规避，并加断言测试。
- 回滚：配置调大或置 0 表示不限（读取时 `<=0` 跳过），可运行期降级；代码 revert 单条提交。

### 测试与验收口径
- `InflightCapTest`：
  1. 用阻塞桩占住上游，单连接并发 17 次 → 恰有 1 次 `-32000` 且 `scope=="connection"`；
  2. 多连接共 65 次 → 第 65 次 `scope=="global"`；
  3. 全部释放后新调用成功，semaphore `_value` 回到上限（无泄漏）；
  4. `max_inflight_calls=0` → 不限，行为与基线一致。
- 验收：FAIL→PASS。跨协议部分：客户端/CLI 是否重试由协议/客户端席确认，标 UNVERIFIED 直到联调。

### 责任
MCP 后端席（实现）；协议/客户端席（错误码与重试语义）；GUI 前端席若展示“繁忙”提示则知悉文案（不新增动画）。

## 11. N10 读循环内同步跑 `/bin/ps`（P3）

### 问题与根因
连接首个真实请求且 `client_name=unknown` 时，在读循环线程同步调用 `_client_app_name`（`server.py:3857-3867` → `4414-4448`），最多 5 次、每次 1s 超时；`admin/status` 的 `_active_client_rows`（`4450-4470`）对每个 active client 同样同步补 `ps`，且 `_client_app_cache` 无淘汰。

### 具体改法
1. 拆两个入口：
   - `_client_app_name_cached(pid)`：只读缓存，命中返回，未命中返回 `None`；
   - `_client_app_name_probe_async(pid)`：未命中且不在 `_client_app_pending` 时起 daemon 线程探测，结果写回缓存并从 pending 移除。
2. 读循环/`process_message` 只用 cached；`_active_client_rows` 只用 cached，未命中时 `app_name=None`、`identity_source="pending"`（不伪造）。
3. 缓存改 LRU 上限 256（`OrderedDict` + 写回时 `move_to_end/popitem`），TTL 保留现有 120s。
4. 保留同步 `_client_app_name` 供测试与 CLI 使用，行为不变。

### 涉及文件与接口
- `server.py`：`_client_app_name` 拆分、`_register_active_client`、`_active_client_rows`、`process_message` 调用点、新增 `_client_app_pending` 集合与锁。
- `admin/status` 返回结构新增 `identity_source="pending"` 取值（枚举扩展，向后兼容）。

### 风险与回滚
- 风险：GUI 首次看到 `app_name=None` 需能显示“识别中”（GUI 前端席确认展示，不新增动画）；`ps` 探测依赖 macOS，Linux 沙箱只验 `None` 路径。
- 回滚：删除 async 分支、恢复同步调用即可；缓存 LRU 可独立保留。

### 测试与验收口径
- `ClientProbeAsyncTest`：
  1. 冷缓存调用 `process_message`（mock `_client_app_name` 为 sleep 1）→ 返回耗时 < 100ms，未阻塞；
  2. 探测线程完成后（wait）缓存命中，`admin/status` 行 `app_name` 有值；
  3. 缓存 300 个 pid → 长度 ≤ 256；
  4. 未命中行 `identity_source=="pending"` 且 `app_name is None`（不伪造）。
- 验收：Linux PASS（逻辑）；macOS 真机复核 `ps` 实际识别率与延迟（**必须真机**）。

### 责任
MCP 后端席；macOS 真机验证交发布/测试席；GUI 前端席确认 pending 展示。

## 12. N11 同一 `makefile("rw")` 读写线程并发（P3，UNVERIFIED）

### 问题与根因
`handle()` 用 `conn.makefile("rw", buffering=1, encoding="utf-8")`（`server.py:5014-5023`），读循环线程 `readline` 与 Outbox 写线程 `write/flush` 并发使用同一个 `TextIOWrapper`；CPython 文本层并发读写无契约保证，极端交错下可能出现状态异常（未复现）。

### 具体改法
1. 读写分离：
   ```python
   reader = conn.makefile("r", encoding="utf-8", newline="\n")
   writer = conn.makefile("w", buffering=1, encoding="utf-8")
   ```
   `Outbox(_write_line)` 的 `_write_line` 改用 `writer`；读循环用 `reader`。
2. `finally` 中先 `writer.flush()`（有超时保护）、再 `writer.close()`、`reader.close()`、`conn.shutdown/close`；顺序避免在写线程仍活跃时关闭。
3. 保持 `set_send_timeout(conn, 10)` 不变。

### 涉及文件与接口
- `server.py`：`handle()` 创建与关闭 file 对象、`_write_line` 闭包。
- 不改 `http_transport.py`。

### 风险与回滚
- 风险 1：两个 file 对象的关闭顺序若与写线程竞争，可能出现 `ValueError: I/O operation on closed file`——用 Outbox 先 `close()/join` 再关 file 的顺序规避；
- 风险 2：`SO_SNDTIMEO` 对 `TextIOWrapper` 写路径的行为在 macOS AF_UNIX 上需真机确认（**UNVERIFIED**）。
- 回滚：还原单个 `makefile("rw")` 一行 + `_write_line` 目标对象。

### 测试与验收口径
- `SocketFileSplitTest`：
  1. `socket.socketpair()` 上并发：线程 A 用 `reader.readline` 读 10k 行、线程 B 用 Outbox 写 10k 帧 → 行数/内容逐行比对无错乱、无异常；
  2. 关连接时写线程能退出、无 "closed file" 异常；
  3. 慢读端（不读 5s）→ 写线程按 10s SO_SNDTIMEO 超时并 abort，不挂死。
- 验收：Linux 单测 PASS；**macOS 真机 30 分钟双向压测 + 慢客户端注入 = UNVERIFIED，必须真机复核后才能关闭该项**。

### 责任
MCP 后端席；macOS 真机压测交发布/测试席。

## 13. 新增/变更配置项汇总

| 键 | 默认 | 读取点 | 生效方式 | 兼容性 |
|---|---|---|---|---|
| `settings.max_queue_age_sec` | 1800（60–86400） | `AioServer.__init__` | 赋 `scheduler.max_queue_age_sec`；`admin/set_queue` 可改 | 缺省取默认；旧配置无需迁移 |
| `settings.max_inflight_calls` | 64（0=不限） | `AioServer.__init__` | 构造 semaphore | 缺省取默认 |
| `settings.max_inflight_per_connection` | 16（0=不限） | 同上 | conn 级计数 | 缺省取默认 |
| `settings.log_async` | true | `Logger.__init__` | 异步/同步实现切换 | false 立即回旧行为 |

所有读取均 `cfg.get("settings", {}).get(key, default)`；旧版本读到新键会忽略，新版本缺键取默认 —— 双向兼容。

## 14. 测试计划与验收总口径

### 14.1 新增/修改测试文件
- 新增 `tests/test_rework_regressions_20261214.py`，按条目分组：
  `CancelReasonTest`(N3)、`ToolDisableCancelTest`(N1)、`QueueExpiryTest`(N2)、`SendDropTest`(N7)、`LateResultTtlTest`(N12)、`ChildEnvIsolationTest`(N4)、`LogAsyncTest`(N8)、`SlotRollbackTest`(N6)、`InflightCapTest`(N9)、`ClientProbeAsyncTest`(N10)、`SocketFileSplitTest`(N11)。
- 修改 `tests/test_mcp_wire.py`：N5 两条。
- 修改 `tests/test_rework_regressions_20261213.py`：N2/N12 口径更新（若原用例断言 900s/无条件过期）。
- 平台跳过：所有依赖 `LOCAL_PEERPID`、`/bin/ps` 实际输出、`github-mcp-server` 二进制的用例加 `@unittest.skipUnless(sys.platform=="darwin", ...)`，Linux 只跑逻辑桩。

### 14.2 Linux 验收（每批提交前）
```bash
python3 -m unittest discover -s tests -p 'test_*.py'
```
- 目标：除已知 3 条 macOS 环境依赖失败外全绿；新增用例全绿；
- 另跑定向：`python3 -m unittest tests.test_rework_regressions_20261214 -v`；
- `git diff --stat` 必须只含 `server.py` 与 `tests/`（N7 HTTP 分支若未做，`http_transport.py` 零改动）。

### 14.3 macOS 真机清单（必须真机，Linux 结论不作为 PASS 依据）
1. N4：钥匙串取 token → 注入 `token_env` → 上游启动可用；`AIO_MCP_*` 不出现在上游 env。
2. N10：`LOCAL_PEERPID` + `ps` 识别 Trae CN 等客户端；`admin/status` 冷缓存 < 100ms。
3. N11：AF_UNIX 双向 30 分钟压测 + 慢读客户端注入，无错行/挂死。
4. N2/N1：真实上游（github fifo、kimi-cu 串行）下停用工具/上游，验证排队取消与互斥组释放。
5. N9：GUI 批量调用下 BUSY 行为与客户端重试表现。

### 14.4 Definition of Done（逐条）
- 每条 N 至少 1 条回归测试，且能证明“修复前失败、修复后通过”（先写测试再改）；
- UNVERIFIED 项（N6 生产等价触发、N11 macOS 行为、N7 HTTP 分支、N9 联调重试）在报告与提交说明中保留标注，不得写成 PASS；
- 不改 `http_transport.py`/`auth.py`/`gui/`；不新增动画；
- 配置兼容：删除新增键仍可启动；旧配置文件无需迁移；
- 每批独立提交，提交信息含条目号（如 `fix(scheduler): N1 cancel queued jobs on tool disable`）。

## 15. 总回滚策略

- 每个条目一个提交，批次内按 A→D 顺序；回滚一律 `git revert <sha>`，不跨条目录。
- 运行期降级：N8 用 `settings.log_async=false`；N9 用 `max_inflight_*=0`；N2 调大阈值。
- 无数据库/无持久队列；唯一持久副作用是 `settings` 新键与 `tool_switches`，删键即恢复。
- N3 改的是内部签名（`Upstream.stop`），回滚时需同时回滚 N1 对 `cancel_tools` 的调用，故二者同批提交、反向按序 revert。

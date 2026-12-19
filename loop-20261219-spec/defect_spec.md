# 非 GUI 缺陷规格（2026-12-19 Loop）

审查主体：代码评审工程师（只读评审席）
产物性质：**缺陷 spec only**。未改任何代码、未提交、未 push、未改归档。
三态口径：PASS / FAIL / UNVERIFIED。本文件不使用「基本通过」「应该没问题」等中间态。

---

## 0. 基线与取件校验

| 项 | 值 | 校验 |
|---|---|---|
| AIOMCP bundle | `.../consolidate-20261217/aiomcp-backend/aio-mcp-server-closure-cc112be-with-151841b.bundle` | `sha256sum -c SHA256SUMS` → OK（f5c98310…c5529a2） |
| AIOMCP 分支/tip | `trae/agent-ba17578-be-closure-20261217` / `cc112befae2fc5a52c5c056c3bb06c5c47213e94` | 已核 |
| AIOMCP 代码等价性 | `git diff --stat 151841b cc112be` → 仅 2 个 `.patch` 文档新增（3239 行），代码零差异 | 已核 |
| secretcli bundle | `.../consolidate-20261217/secretcli/round2-d7fbf9c/secretcli-d7fbf9c.bundle` | `sha256sum -c` → OK（aa946972…c53c） |
| secretcli 分支/tip | `trae/agent-1e1b803160daab33` / `d7fbf9c89d514a5624a6b0e26e8fa0c1d3eb8f06`（父 `a05300f`，基线 `75167a7`） | 已核 |
| 审查面 | `server.py` 5879 行、`shim.py` 305 行、`http_transport.py` 1020 行 + tests；secretcli 5 个 shell/Python 文件 | 见 `file_inventory.txt` |

复现环境：Linux 沙箱，Python 3.13.5。AIOMCP 全部条目均在**模块级真实对象**上复现（真 `Scheduler` / `Job` / `Upstream` / `Outbox` / `_Handler`），未起真实上游进程、未写盘。secretcli 条目用「假 secretctl + 假 launchctl + 临时 HOME」，不接触真实钥匙串与 launchd。

证据目录：`repro/`（脚本 + 原始输出）。下文的「复现命令」即该目录内的脚本，可直接执行。

---

## 1. 结论速览

| ID | 缺陷 | 位置 | 级别 | 状态 |
|---|---|---|---|---|
| A-1 | `Upstream.stop()` 固定以 `UPSTREAM_DOWN` 结清排队任务，停用/急停/吊销的具体原因永远到不了调用方 | server.py:1981 | P1 | FAIL |
| A-2 | 取消落在 reserve→submit 窗口时，`Scheduler.submit` 把原因抹成 `cancelled`，终答退化为通用 CANCELLED | server.py:780-785 | P2 | FAIL |
| A-3 | hub 不可达时，带 id 的请求既无终答也无错误帧（静默丢失，客户端只能等超时） | shim.py:161-199 | P1 | FAIL |
| A-4 | 同 id 重试的合法终答被 `failed` 表丢弃，且客户端收到两条同 id 的 `-32000` | shim.py:68,91,250-252 | P2 | FAIL |
| A-5 | `ticket` 全局单调可枚举、无连接归属校验：任一客户端可读其他客户端的完整工具结果 | server.py:3579/3614/3705 | P2（隐私） | FAIL |
| A-6 | HTTP `POST`+`progressToken` 的 SSE 分支每请求泄漏 1 个 Outbox 写线程，`transport.stop()` 也不回收 | http_transport.py:472-480 | P3 | FAIL |
| S-1 | D-1 复核：memory 镜像经 wrapper 写入已不污染 launchd env / `.injected_keys` | secret_store.sh:106-150 | — | PASS |
| S-2 | D-2 复核：`delete` rc=0 分支已改为「仅清本工具登记过的名字」 | secret_store.sh:208-219 | — | PASS |
| S-3 | 注入登记表未按 `--service`/`--keychain` 分区：删别的服务的同名键会清掉本服务的环境变量 | secret_store.sh:42,211 | P2 | FAIL |
| S-4 | D-2 门禁 + 注入器整表重写 ⇒ 登记丢失后「库里已删、环境仍在」且永不自愈 | secret_store.sh:211 / inject_env.sh:121 | P2 | FAIL |
| S-6 | ERRTAG id 归一化碰撞（`A.B` 与 `A-B` → `A_B`）静默丢条，`TOTAL` 少算 | memory_inject.py:25-31,63-66 | P3 | FAIL |
| S-7 | `purge` 删除范围＝该服务**全部**键（含人工手写的非托管条目），且带 `--no-backup` 不可恢复 | memory_inject.py:158-165 | P2 | FAIL |

**本轮是否已有足够 spec 进入实施：是**（10 条 FAIL 均有可直接执行的复现命令与修前/修后验收读数；P1 两条建议先实施）。唯一保留项是 A-5 的修复口径需要产品侧拍板（见 2.5「风险与边界」），其余可直接派工。

---

## 2. 逐条缺陷规格

### A-1（P1，FAIL）具体停机原因被固定文案覆盖

**现象**：上游被手工停用（`UPSTREAM_DISABLED`）、kill switch（`KILL_SWITCH`）、OAuth 吊销（`OAUTH_REVOKED`）时，该上游**排队中**的调用一律收到 `上游 X 不可用（UPSTREAM_DOWN）`，`code=UPSTREAM_DOWN`。调用方无法区分「我该重开上游 / 重开开关 / 重新授权 / 稍等重试」，只能盲试。

**复现命令**

```bash
cd <证据目录>/repro && python3 a1_f5_e2e.py <aio-mcp-server 工作副本>
```

脚本用真 `Scheduler`+真 `Job`+真 `Upstream`（`_kill_proc` 打桩），严格按三处生产调用点（server.py:4924-4926 / 5019-5022 / 5096-5097）的顺序执行：`up.stop()` → `sched.cancel_pool(up.name, <具体原因>)`。

**实测读数（修前，`repro/a1_f5_e2e.out`）**

```
caller_reason=UPSTREAM_DISABLED
  job.state='UPSTREAM_DOWN'  cancel_pool(specific)_hits=0
  -> code='UPSTREAM_DOWN'
  caller_sees_text='gh_pr 未执行：上游 gh 不可用（UPSTREAM_DOWN）'
（KILL_SWITCH / OAUTH_REVOKED 三项读数完全相同）
SUMMARY states=['UPSTREAM_DOWN'] codes=['UPSTREAM_DOWN']
```

**根因**：`server.py:1981` —— `Upstream.stop()` 内部无条件 `sched.cancel_pool(self.name, "UPSTREAM_DOWN")`。它先于调用方执行，而 `Scheduler._cancel_jobs_locked` 在 `server.py:910` 对 `j.cancelled` 直接 `continue`，因此调用点在 4926/5022/5097 传入的具体 `reason` 恒为 0 命中（读数 `cancel_pool(specific)_hits=0`）。`_cancel_outcome`（server.py:2927）只能读到 `state=UPSTREAM_DOWN`。

**修法**
1. `Upstream.stop(self, reason="UPSTREAM_DOWN")`（server.py:1965 签名）把 `reason` 透传给 `sched.cancel_pool(self.name, reason)`（1981），默认值保持现状，向后兼容。
2. 三个调用点改为先传原因：`up.stop("UPSTREAM_DISABLED")`（4924）、`u.stop("KILL_SWITCH")`（5019/5020 循环内）、`up.stop("OAUTH_REVOKED")`（5096），并删除其后重复的 `cancel_pool` 调用（4926/5022/5097）。
3. `AioServer.stop()`（5665）保持 `u.stop()` 默认 → 退出语义仍为 `UPSTREAM_DOWN`，可显式传 `"HUB_SHUTDOWN"`。

**验收读数（修后）**：`a1_f5_e2e.py` 三行 `job.state` 分别等于 `UPSTREAM_DISABLED` / `KILL_SWITCH` / `OAUTH_REVOKED`，`code` 同值，`SUMMARY states` 为三个不同值；`cancel_pool(specific)_hits` 断言不再需要（原因由 stop 直传）。同时 `aio_cli`/GUI 侧 `_upstream_status` 无回归。

**风险与边界**：`Upstream.stop` 另有 7 处调用（`grep -n "up.stop()\|u.stop()" server.py` → 4351、4376、4907、4924、5020、5096、5666），签名改默认值即可零改动；不要给 `_cancel_jobs_locked` 加「覆盖已取消 job 的 state」逻辑——那会让先到的原因被后到的覆盖，制造新的不确定顺序。

---

### A-2（P2，FAIL）取消窗口内原因被抹成 `cancelled`

**现象**：`reserve()` 之后、`submit()` 之前到达的取消（上游停用/工具关闭/急停/排队超龄），job 已带具体 `state+result`，但 `submit` 把它改写为 `"cancelled"`；`_cancel_outcome` 对 `"cancelled"` 返回 `None`，调用方回落到通用 `已取消（ticket=…）`、`code=CANCELLED`。用户看到「已取消」，而真实原因是「工具被关掉了」。

**复现命令**

```bash
cd <证据目录>/repro && python3 a2_f5_race.py <aio-mcp-server 工作副本>
```

**实测读数（修前，`repro/a2_f5_race.out`）**

```
reason=UPSTREAM_DISABLED
  state_after_cancel='UPSTREAM_DISABLED' result_kept=True
  submit_enqueued=False state_after_submit='cancelled'
  _cancel_outcome=None (None ⇒ 调用方回落通用「已取消」)
（TOOL_DISABLED / KILL_SWITCH 相同）
```

**根因**：`server.py:780-785`（`Scheduler.submit`）——`if job.cancelled:` 分支无条件 `job.state = "cancelled"`，覆盖 `_cancel_jobs_locked`（913）或 `_expire_stale_locked`（1005）已写入的 state；`server.py:2936`（`_cancel_outcome`）把 `"cancelled"` 当「无具体原因」。

**修法**：`Scheduler.submit`（772-808）删掉 `job.state = "cancelled"` 赋值，改为「只在 state 仍为 `queued` 时才写成 `cancelled`」：

```python
if job.cancelled:
    if job.state == "queued":
        job.state = "cancelled"
    job.finished_at = job.finished_at or time.time()
    ...
    return False
```

**验收读数（修后）**：`a2_f5_race.py` 三行 `state_after_submit` 仍为 `UPSTREAM_DISABLED`/`TOOL_DISABLED`/`KILL_SWITCH`，`_cancel_outcome` 返回对应 `code`；`_upstream_call`（3303-3328）走 `outcome is not None` 分支。

**风险与边界**：`aio_cancel` 显式撤单仍写 `"cancelled"`（`Scheduler.cancel` 1105、`cancel_by_request_id` 1147），语义不变；`_task_result`（3662）的 `j.state == "cancelled"` 判据仍覆盖显式撤单。

---

### A-3（P1，FAIL）hub 不可达时带 id 请求无终帧

**现象**：中枢未启动/正在重启时把请求交给 shim，shim 保持常驻（F9 的预期行为），但**该请求既没有结果也没有错误帧**，stdout 一个字节都不出。客户端只能等到自己的 idle timeout。协议面上这是「请求消失」。

**复现命令**

```bash
cd <证据目录>/repro && timeout 150 python3 a3_shim1.py <aio-mcp-server 工作副本>
```

**实测读数（修前，`repro/a3_shim1.out`）**

```
stdout_frames=0 (期望 1 条 id=7 的 -32000 错误帧)
stderr: aio-mcp 连接失败：/tmp/aio-spec-a3-nonexistent.sock（保持常驻等待重连） | aio-mcp shim: delivery failed, keep running
terminal_frame_for_id7=False
```

**根因**：`shim.py:161-199`（`Bridge.send_line`）——`if not self.connect(10): break`（163-164）跳出重试循环时 `s` 仍是 `None`；随后 `if track and s is not None:`（194）与 `if s is not None: self.fail_pending(...)`（197-198）双双不成立，`fail_pending` 从未被调用，也没有任何 `-32000` 帧写出。`pending` 里因此也没有该 id（`main()` 291-298 只写 stderr 后继续）。

**修法**：`Bridge.send_line` 的 `break` 路径补一次「无连接终答」。在 194 行之前加：

```python
if track and s is None:
    # 连不上任何连接：请求根本没投递，必须给该 id 一个终态，
    # 否则客户端只能等自己的 idle timeout（与 F9「常驻」配套）。
    self.write_stdout((json.dumps({"jsonrpc": "2.0", "id": rid,
                                   "error": {"code": -32000,
                                             "message": "hub unreachable: connection not established"}},
                                  ensure_ascii=False) + "\n").encode("utf-8"))
    return False
```

（`write_stdout` 自带 `stdout_lock`，与 read_loop 并发安全。）

**验收读数（修后）**：`a3_shim1.py` 输出 `stdout_frames=1`、`terminal_frame_for_id7=True`，帧内容 `code=-32000`、message 含 `hub unreachable`；`AIO_MCP_SOCK` 指向健康 hub 时该分支不触发（0 回归）。

**风险与边界**：无 id 的通知不应产生任何帧（`track` 已排除）；不要把该帧登记进 `failed`——同一 id 的后续重试必须能拿到真实终答（否则与 A-4 叠加成永久吞帧）。

---

### A-4（P2，FAIL）同 id 重试被 `failed` 表吞掉

**现象**：连接断流后 shim 已替 id=1 回过 `-32000 connection lost`；客户端按常见策略用**同一个 id** 重发，这次 hub 正常返回，但 shim 判定「该 id 已回过错误帧」→ 丢弃真实终答（stderr 留 `dropped stale terminal frame`），随后连接关闭又补发**第二条** `-32000`。客户端拿到两条同 id 错误、永远拿不到结果。

**复现命令**

```bash
cd <证据目录>/repro && timeout 120 python3 a4_shim2.py /tmp/aio-a4.sock <aio-mcp-server 工作副本>
```

（脚本内含假 hub：第 1 条连接读到请求即断开；第 2 条连接正常回 `RETRY_OK`。）

**实测读数（修前，`repro/a4_shim2.out`）**

```
stdout_frames=2
  frame: {"jsonrpc": "2.0", "id": 1, "error": {"code": -32000, "message": "connection lost: server connection closed"}}
  frame: {"jsonrpc": "2.0", "id": 1, "error": {"code": -32000, "message": "connection lost: server connection closed"}}
stderr_tail: ['aio-mcp shim: dropped stale terminal frame for already-failed id']
retry_result_delivered=False
```

**根因**：`shim.py:68` 建立 `failed`（id→时间），`fail_pending` 在 91 行写入；`send_line` 重新登记 `self.pending[rid] = s`（169）时**没有**清 `failed[rid]`；`read_loop` 在 250-252 只要 `rid in failed` 就丢帧并 `pop`。

**修法**
1. `Bridge.send_line`：在 `self.pending[rid] = s`（169）处同步 `self.failed.pop(rid, None)`——同一 id 的新一次投递视为新请求。
2. `read_loop`（245-258）把「herd」判据从「id 是否出现过错误帧」改为「该 id 是否仍挂在这条连接上」：仅当 `self.pending.get(rid) is not s` 且 `rid not in failed` 时才 drop（防止旧连接的迟到帧串到新连接）；`failed` 只用于「同一连接上、同一 id 的迟到双终态」。

**验收读数（修后）**：`a4_shim2.py` 输出 `stdout_frames=2`，其中**第 2 条**帧为 `{"id":1,"result":{...,"text":"RETRY_OK"}}`，`retry_result_delivered=True`；`stderr` 不再出现 `dropped stale terminal frame`。回归：只发一次、hub 正常时仍恰好 1 帧。

**风险与边界**：`failed` 仍是必要的（M1 要防「错误帧 + 迟到真终答」双终态）；关键是它只能约束**同一连接**。不要简单删掉 `failed`，否则 M1 回归。

---

### A-5（P2，隐私，FAIL）ticket 无归属校验、可枚举

**现象**：`TASKS` 是模块级全局表（server.py:60），`ticket` 由 `new_ticket()` 自增（548-553），可预测（1,2,3…）。`_task_status` / `_task_result` / `_cancel` 的签名只有 `(self, send, mid, args)`，**没有 conn_ctx**，任何客户端都能凭任意 ticket 读到别人的完整工具结果（`aio_task_result` 不截断）。在多 Agent 共用一个中枢的部署里，这是一条横向读取通道；结果里可能含文件内容与密钥类字符串（本条只按长度比对，不打印内容）。

**复现命令**

```bash
cd <证据目录>/repro && python3 a5_ticket_scope.py <aio-mcp-server 工作副本>
```

**实测读数（修前，`repro/a5_ticket_scope.out`）**

```
client_A_state=ok len=83
client_B_state=ok len=83
B_got_same_bytes_as_A=True (content masked, len only)
task_status_signature="('self', 'send', 'mid')"
task_result_signature="('self', 'send', 'mid')"
```

**根因**：`server.py:3579`（`_task_status`）、`3614`（`_task_result`）、`3705`（`_cancel`）只做 `TASKS.get(tk)`；`process_message`（4114 起）分派 `aio_*` 原生工具时也不传 `conn_ctx`。`Job` 上其实已有 `connection_id`（`_upstream_call` 3301 之后写入、`Job.__init__` 471），但从未参与鉴权。

**修法**
1. 三个原生工具签名加 `conn_ctx=None`；`process_message` 分派处（`handle_call` 2972 接收 `conn_ctx` 后转交 `_task_status/_task_result/_cancel`）传入。
2. 取值前校验归属：`if job.connection_id and job.connection_id != (conn_ctx or {}).get("connection_id"): 回 isError/structuredContent.state="forbidden"`，且**不回**任何结果片段与 `state` 细节（避免成为探测信道）；HTTP 裸 POST（`connection_id` 每请求唯一）按 `session_id` 比对，二者都无则拒绝。
3. 审计行（`logger.emit("tool_call", …)`）补 `ticket_owner_mismatch` 计数，便于事后发现枚举扫描。

**验收读数（修后）**：`a5_ticket_scope.py` 输出 `client_B_state=forbidden`、`B_got_same_bytes_as_A=False`；同连接内 `aio_task_result` 仍 `ok`（`len=83` 不变）；跨连接 20 连号扫描在日志中产出 20 条 mismatch。

**风险与边界**：**需要一个产品口径决定**——「单用户本机、所有 MCP 客户端同 UID」是否算可信边界。若产品决定保留「任意本地客户端可互读」（例如 GUI 需要跨连接查票），则本条降级为「已知设计」，但必须在 `usage_instructions()` 与 `aio://schema` 写明，并保留 mismatch 审计。**未定口径前不得判 PASS。**

---

### A-6（P3，FAIL）HTTP POST-SSE 每请求泄漏 Outbox 写线程

**现象**：每个带 `progressToken` 且 `Accept: text/event-stream` 的 POST 请求都会新建一个 `Outbox`；该分支只 `wait_empty()`，从不 `close()`，`Outbox._run` 永久阻塞在 `Condition.wait()`。线程名 `outbox-post-sse` 可计数：20 个请求 → 20 个常驻线程；`transport.stop()` 也不回收。长跑中枢会持续涨线程，并让每个已结束的 handler 对象（含 socket 引用）无法回收。

**复现命令**

```bash
cd <证据目录>/repro && timeout 90 python3 a6_http_outbox_leak.py <aio-mcp-server 工作副本>
```

（脚本用真 `http_transport.HttpTransport` + 真 `_Handler`，桩 hub 的 `dispatch_sync` 回一条进度通知和一个终答。）

**实测读数（修前，`repro/a6_http_outbox_leak.out`）**

```
outbox_threads_before=0
requests=20 outbox_threads_after=20 leaked=20
outbox_threads_after_transport_stop=20
```

**根因**：`http_transport.py:472-480`（`_Handler.do_POST` 的 `use_sse` 分支）——`events = Outbox(...)`（472）→ `events.put(resp,…)`（477）→ `events.wait_empty(timeout=5.0)`（478）→ `self.close_connection = True; return`（479-480），**缺 `events.close()`**。对照 `do_GET`（596-598）的 `finally: sse_box.wait_empty(); sse_box.close()`，两处不对称。

**修法**：`do_POST` 的 `use_sse` 分支把收尾放进 `try/finally`（与 `do_GET` 一致）：

```python
events = Outbox(...)
try:
    resp = self.hub.dispatch_sync(req, on_notification=events.put, conn_ctx=conn_ctx)
    if resp is not None:
        events.put(resp, block=True, timeout=5.0)
    events.wait_empty(timeout=5.0)
finally:
    events.close()
```

**验收读数（修后）**：`a6_http_outbox_leak.py` 输出 `leaked=0`（允许 ≤2 的抖动上限，来自仍在收尾的最后一请求）；`transport.stop()` 后仍为 0；SSE 客户端收到的帧数不变（进度 + 终答各 1）。

**风险与边界**：`close()` 不清 `on_close`（见 `Outbox.close` 179-184 的注释），因此不会误断连接；`maxsize` 与丢帧策略不动。

---

### S-1（PASS）D-1 复核：memory 镜像写入不再污染环境/清单

**复现命令**

```bash
cd <证据目录>/repro && sh s_store.sh <secretcli 工作副本>
```

**实测读数（`repro/s_store.out` 第 1 段）**

```
rc_set_no_inject=0
launchctl_calls=0          ← 未调 launchctl setenv
registry_lines=0           ← 未写 .injected_keys
rc_set_plain=0
launchctl_calls_after_plain=1   ← 普通 set 仍注入（对照）
registry_has_PUB_KEY=yes
```

**结论**：闭合。`secret_store.sh:109-128` 先扫 `--no-inject` 再 `exit 0`，注入与 `reg_add` 均不可达；`memory_inject.py:133` 的 `set` 带 `--no-inject`。裸后端路径（不经 wrapper）也不会出问题：`secretctl.swift:406-432` 的 `set` 只取 `rest.first` 与 `--stdin-file`，多余参数忽略；`--no-backup/--no-inject` 在 `delete`（558-560）同样只取 `rest.first`。**无残留**。

---

### S-2（PASS）D-2 复核：`delete` rc=0 分支不再无条件 unsetenv

**实测读数（`repro/s_store.out` 第 2 段）**

```
rc_delete_unregistered=7      ← 未登记的键走「本就不存在」，未触碰环境
unsetenv_calls_unregistered=0
rc_delete_registered=0
unsetenv_calls_registered=1   ← 本工具登记过的键才清
```

**结论**：闭合。`secret_store.sh:211` 的 `if reg_has "$KEY"; then` 覆盖了 rc=0 与 rc=7 两条路径，删除了「别家/别服务同名公共变量」的误清风险。但该门禁的**副作用**构成 S-4（登记一旦丢失就永不清除）。

---

### S-3（P2，FAIL）注入登记表未按 service/keychain 分区

**现象**：`secretcli --service aisandbox-memory delete XSVC_KEY`（另一服务的同名键）会 `unsetenv XSVC_KEY` 并删掉登记行，而**默认库里的同名键仍在**、仍在被下游使用 → 运行期环境变量凭空消失，直到下次登录注入才恢复；反向操作（先删默认库同名键）同样会误清另一服务的变量。

**复现命令**

```bash
cd <证据目录>/repro && sh s_store.sh <secretcli 工作副本>
```

**实测读数（`repro/s_store.out` 第 3 段）**

```
registry_has_XSVC_KEY=yes
rc_delete_other_service=0
unsetenv_calls_cross_service=1        ← 跨服务误清
registry_has_XSVC_KEY_after=no
default_service_entry_still_present_rc=0   ← 默认库条目仍在
```

**根因**：`secret_store.sh:42` —— `REG="$HOME/.config/aisandbox/.injected_keys"` 只有一个全局文件，键名即唯一键；`SVC`/`KC` 在 38-39 解析后从未参与登记文件名。`inject_env.sh:16` 的 `STATE` 指向同一个文件，因此两个写者共享同一命名空间。

**修法**
1. `REG` 改为按服务+钥匙串分区：`REG="$HOME/.config/aisandbox/.injected_keys.$(printf '%s' "$SVC:$KC" | /usr/bin/shasum -a 256 | /usr/bin/awk '{print substr($1,1,12)}')"`，并保留 `service` 明文行以便排障（可写成 `SVC  KEY` 两列）。
2. 兼容旧格式：`reg_has/reg_add/reg_del`（44-54）在读取时同时接受「单列旧文件」（仅默认服务），迁移由 `inject_env.sh` 落盘时一次性重写。
3. `inject_env.sh` 的 `STATE` 同步改为同一命名规则（16、105-121），否则两个写者仍会互相覆盖。

**验收读数（修后）**：`s_store.sh` 第 3 段 `unsetenv_calls_cross_service=0`、`registry_has_XSVC_KEY_after=yes`（默认服务的登记不被别的服务删掉）；默认服务自身 `delete` 仍为 `unsetenv=1`。

**风险与边界**：分区键必须**稳定**（`SVC` 默认值受 `AISANDBOX_KCH_SERVICE` 影响，38 行）——同一次登录内 `SVC` 不变才能命中旧登记；迁移期宁可「多留一条旧登记」也不要丢键（丢键即 S-4）。

---

### S-4（P2，FAIL）D-2 门禁 + 注入器整表重写：登记丢失后环境永不清除

**现象**：`inject_env.sh` 用 `mv -f "$TMP" "$STATE"`（121）整表重写登记文件；wrapper 的 `reg_add`（45-49）是追加写，无锁、无合并。若登录注入与 `secretcli set` 并发，或 `pairs` 读到的是旧快照，登记行会被整表覆盖而丢失。此后 `secretcli delete K` 仍然 `rc=0`（库里已删），但 D-2 的门禁使 `unsetenv` 不再执行 → 明文密钥残留在 launchd 环境里直到下次登录，且**每次 delete 都不会自愈**。

**复现命令**

```bash
cd <证据目录>/repro && sh s_store.sh <secretcli 工作副本>
```

**实测读数（`repro/s_store.out` 第 4 段）**

```
registry_has_GHOST_before=yes
registry_has_GHOST_after=no            ← 模拟 inject_env.sh 的 mv 整表重写
rc_delete_ghost=0                      ← 库里已删成功
unsetenv_calls_for_ghost=0             ← 环境变量未被清（漏清）
store_entry_remaining_rc=1             ← 条目确实已不在库里
```

**根因**：`secret_store.sh:211` 的 `reg_has` 门禁把「清理环境」完全绑定在登记表上，而登记表由两个无同步机制的写者共同维护（`secret_store.sh:44-54` 追加 / `inject_env.sh:121` 整表替换）。

**修法**
1. `secret_store.sh` 的 `reg_add/reg_del`（45-54）与 `inject_env.sh` 的落盘（104-122）共用一把 `flock`：`/bin/sh -c 'exec 9>"$HOME/.config/aisandbox/.injected_keys.lock"; flock -x 9; …'`（或统一到 `secretctl` 已有的 `.secretctl.lock` 语义）。
2. `inject_env.sh` 落盘改为「读-合并-写」：保留只在 `'$STATE'` 里、且本轮 `pairs` 读失败（SKIPREAD）的键（现已在 109-112 处理），并对**本轮库里不存在的键**执行 `unsetenv` 后再移出清单——即让注入器承担一次兜底清理，而不是只依赖 wrapper。
3. 兜底：`delete` 在 `rc=0` 且 `reg_has` 为假时，若该键在**当前** vault 名册中已不存在，仍尝试 `unsetenv`（幂等，失败只告警 rc 不影响删除结论）。

**验收读数（修后）**：`s_store.sh` 第 4 段 `unsetenv_calls_for_ghost=1`；并发场景（两个进程各 set 一个键 + 一次注入）后 `registry_lines=2`，无丢行。

**风险与边界**：第 3 条兜底会重新引入「误清别家变量」的一半风险——必须限定「该键曾被本工具写过（库里存在于本服务历史）或调用方显式给出」；S-3 分区完成后该限定天然成立，因此 **S-3 与 S-4 建议同批实施**。

---

### S-6（P3，FAIL）ERRTAG id 归一化碰撞静默丢条

**现象**：`A.B` 与 `A-B` 都归一成 `A_B`，`entries()` 用 dict 去重（63-66）静默保留最后一条：记忆总册里有 3 条，`status` 报 `TOTAL=2`，其中一条**永远不会被注入**，也没有任何告警（唯一输出是 56 行的归一行，且被 stderr 吞掉）。

**复现命令**

```bash
cd <证据目录>/repro && sh s_memory.sh <secretcli 工作副本>
```

**实测读数（`repro/s_memory.out` 第 1 段）**

```
TOTAL=2 INJECTED=0
归一化条目 ID：A.B → A_B
归一化条目 ID：A-B → A_B
TOTAL=2 INJECTED=2 ADDED=2 UPDATED=0 SKIPPED=0 FAILED=0
已注入键：A_B,C_3,
```

**根因**：`memory_inject.py:25-31`（`norm_key` 把 `.`/`-` 都映射为 `_`）+ `63-66`（`d[k] = v` 后者覆盖前者，无碰撞检测）。

**修法**：`entries()`（61-66）在写入 dict 前判重：若 `k` 已存在且 `raw` 不同，则按「前缀 + `_` + sha256(raw)[:8]」重新分配键（复用 28-30 的超长逻辑），并 `print` 一行 `id 碰撞：A.B 与 A-B → 已分离为 A_B / A_B_<hash8>`；`status` 的 `TOTAL` 用分配后的键数（天然唯一）。

**验收读数（修后）**：`s_memory.sh` 第 1 段 `TOTAL=3`、`ADDED=3`，注入键为 `A_B,A_B_<hash8>,C_3`；不碰撞的用例读数不变。

**风险与边界**：键名变化会让**已注入的旧条目**变成孤儿（旧 `A_B` 里存的是最后一条正文）。修法需同时输出 `可清理：A_B`（或让 `purge` 的「非托管键」告警，见 S-7）——但不要自动删。

---

### S-7（P2，FAIL）`purge` 删除范围越界（整服务全量）

**现象**：`purge` 遍历 `list` 结果**全部键**并逐条 `delete`（158-165），不限于记忆总册派生出的键集合。人工在 `aisandbox-memory` 里手写的条目、其他工具写入的条目都会被删；且 `delete_key`（113）带 `--no-backup`，删除不可恢复。

**复现命令**

```bash
cd <证据目录>/repro && sh s_memory.sh <secretcli 工作副本>
```

**实测读数（`repro/s_memory.out` 第 2 段）**

```
before_purge=A_B,C_3,MANUAL_NOTE,
PURGED=3 INJECTED=0
after_purge=                 ← 手工条目 MANUAL_NOTE 一并被删
```

**根因**：`memory_inject.py:158` —— `for k in sorted(have):` 的 `have` 来自 `existing()`（78-83）即整服务键集；`entries()` 的键集只在 `apply` 里用（184）。`delete_key` 的 `--no-backup`（113）与 `a05300f` 的取舍一致（避免逐条全库 age 备份），因此越界删除没有回退路径。

**修法**：`purge`（151-175）改为「只删本轮能派生的键」：`targets = sorted(set(have) & set(e))`；`have - set(e)` 只打印一行 `非托管键 n 个，未处理：<键名列表>`（键名不含值）到 stderr，`PURGED` 只统计命中数。若确实要清空整个服务，走显式 `--all` 开关（默认关闭）并在输出里写明 `--no-backup`。

**验收读数（修后）**：`s_memory.sh` 第 2 段 `PURGED=2`、`after_purge=MANUAL_NOTE,`，stderr 出现「非托管键 1 个，未处理：MANUAL_NOTE」；`purge --all` 时 `PURGED=3` 且输出显式声明不可恢复。

**风险与边界**：`purge` 的既有调用方（README 的清理流程）若依赖「清空服务」语义，需要同步文档；不加 `--all` 时行为向「安全侧」收紧，属于语义变更，应在 `README.md` 与 `memory_inject.py` 头注释同时更新。

---

## 3. 已排除项（本轮查过、**不作为缺陷**，避免下一轮重复）

| 项 | 检查方式 | 结论 |
|---|---|---|
| `sync_vault.sh` 镜像被删后不恢复（我最初的假设） | `repro/s_vault.sh`（仅替换 macOS 绝对路径，diff 逐行可见）：第 3 轮删掉 `vault.kdbx` 后重跑 | **不成立**：`sync_vault.sh:73` 的早退条件含 `[ -f "$DST" ]`，镜像缺失即走复制分支，第 3 轮 `dst_exists_after=yes`。**无缺陷**。 |
| HTTP/SSE 面 F1/F3 准入与 list_changed | 读 `http_transport.py:373-620`、`server.py:4117-4126` | 连接级槽位 + 会话级 `call_slots` 齐备；`register_client_sender` 在 endpoint 帧之后登记。**PASS** |
| Bearer 令牌比较 | `http_transport.py:249-259` | `hmac.compare_digest`，非 `==`。**PASS** |
| `ping` 不支持的上游被反复重启 | `server.py:5569-5584` | 已按 `-32601` 永久停探。**PASS** |
| 上游超时被误判为进程死亡而重启 | `server.py:1911-1962` | 硬超时保留进程 + `timeout_pending` + 迟到补取。**PASS** |
| `project` 工具子进程 env 泄漏中枢 token | `server.py:2534-2549` | 剔除 `AIO_MCP_TOKEN`/`AIO_MCP_HTTP_TOKEN_REF`/`*_SECRET`。**PASS**（但见边界表：launchd 注入的 `*_API_KEY` 会随 env 传给子进程，属既有设计，未判缺陷） |
| HTTP 面可调 `admin/kill_switch` 等写方法 | `server.py:4153-4172`、`4727` | 仅 Bearer 持有者可写，审计记为 `bearer-token`；默认 bind `127.0.0.1`（5633）。**已知设计**，不改判 |

---

## 4. spec 边界表（本轮改动面之外）

| 项 | 处理 |
|---|---|
| `gui/`、`build_gui.sh`、任何 SwiftUI/动画代码、`SecretManager.swift` | 不在审查面。未读、未判、未改。 |
| secretcli 相对 main 的历史 Swift 差异（`fd2b32c`，`v3fix` 服务口径） | **遗留项，不在本轮改动面**。不列为本轮缺陷、不要求回滚。 |
| `auth.py`、`accept.py`、`deploy_support.py`、`process_tools.json` | 不在本轮声明的审查面（未纳入 spec）。如需覆盖，请单开一条。 |
| `bash` here-doc 在 macOS `sh`（bash 3.2）下的临时件形态（`inject_env.sh:87-89` 把 `pairs` 全量明文放进 here-doc） | **UNVERIFIED**：Linux 沙箱是 dash（pipe），无法观测 macOS 的 temp-file 实现；不得在本轮判 PASS 或 FAIL。建议后续在真机用 `dtruss`/`fs_usage` 观测 `/tmp/sh-thd.*` 的创建与删除时机。 |
| 凭据/隐私 | 全篇只报键名、长度、退出码与计数，未打印任何真实密钥值；复现脚本用 `TOKEN-…` / `v1` 等假值。 |

---

## 5. 三态汇总与实施建议

- **FAIL**：A-1、A-2、A-3、A-4、A-5、A-6、S-3、S-4、S-6、S-7（10 条）
- **PASS**：S-1、S-2（D-1/D-2 复核**确认闭环**，与上一轮声称一致）
- **UNVERIFIED**：仅 1 项（macOS here-doc 临时件形态），已在 §4 标注观测方法

实施顺序建议：**A-1 + A-3（P1，用户可感知的错因/丢帧）→ A-2 + A-4（协议一致性）→ S-3 + S-4（同批，互相依赖）→ A-5（需产品口径）→ S-7 + S-6 → A-6**。
每条修完后的验证入口即本文件给出的 `repro/*.py|*.sh`：断言从 `VERDICT: BUG PRESENT` 翻为 `VERDICT: fixed`，并把读数贴回实施回执。

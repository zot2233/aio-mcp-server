# AIOMCP + secretcli 闭环总 SPEC（2026-12-17）

> 合成说明：本文件由两份原文合成，缺陷事实、复现命令、根因、文件:行号、修复前后读数与判定均按原文保留；两仓口径不一致处原样并列并注明，不自行统一。
>
> 来源与校验：
> - AIOMCP：`/workspace/close-loop-spec-20261217/AIOMCP_闭环SPEC.md`，10,388 B，SHA256 `e7ea5a161acf955e74ecc8078d14cb17f7c3737707134435f6ee4a6105f08ab2`
> - secretcli：`/trae/shared/agv2_1e1b803160daab335d3ebf8627616c2b2daff05a/close-loop-spec-20261217/secretcli_闭环SPEC.md`，7,038 B，SHA256 `3f0441dd1bc84edbd4ee354bb730cb359ebbe2d65954c338b071f47fd67e4c67`

## 1. 共用口径

### 1.1 三态定义（按原文并列）

- **PASS**：AIOMCP 原文口径为「仅用于本沙箱可复跑且已通过」；secretcli 原文写作「PASS（Linux 可验面）」。
- **FAIL**：两份原文均未单列 FAIL 定义；本轮两仓最终条目均无 FAIL。
- **UNVERIFIED**：AIOMCP 原文为「macOS 专属项一律 UNVERIFIED 并写物理原因」；secretcli 原文为「仅 macOS 真机可验，附物理原因」。

> 口径差异：AIOMCP 另有一项写作「UNVERIFIED/接受风险」（F7 token 轮换即时生效）；secretcli 无此混合态。原样保留，未统一。

### 1.2 边界

**AIOMCP 原文边界**

- 范围：`server.py`、`http_transport.py`、`shim.py`、Scheduler 与凭据缓存路径。
- 硬边界：未触碰 `gui/`、`build_gui.sh`、任何动画代码；未改 `auth.py`；未 push、未改 `main`、未 force、未改历史、未删原件。
- 基线：`main` = `0653c3d`；本轮起点 `cc112be`（代码等价 `151841b`）。

**secretcli 原文边界**

- 范围：secretcli 非 GUI 面（shell 入口 / `tools/secrets-editor/memory_inject.py` / `tools/env-inject/` / `tools/vault-sync/`）。GUI 与 SwiftUI／`SecretManager`／`secretctl.swift` 一行未碰。
- 基线：`trae/agent-1e1b803160daab33` @ `a05300f`（父 `5801ecf`）。
- 卫生：未 push、未改 main、未 force、未改历史、未删原件；PII／密钥暴露计数＝0。

### 1.3 UNVERIFIED 定义

两仓共同点：只有 macOS 真机或真实客户端才能验证的项目才标 UNVERIFIED，并写物理原因；Linux 沙箱内可复跑的项不得标 UNVERIFIED。

差异：AIOMCP 的 UNVERIFIED 清单含「真实 IDE / HTTP streamable 客户端」等客户端行为项；secretcli 的 UNVERIFIED 清单集中在 launchctl、钥匙串 ACL、age、BSD 工具语义。两份清单按原文并列于第 5 节，不合并去重。

## 2. AIOMCP 四条缺陷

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

### 2.1 AIOMCP 审计后接受的风险（原文）

| 项 | 说明 | 影响面 |
|---|---|---|
| HTTP 会话槽位 LRU 淘汰 | `HttpTransport.get_call_slots` 在 512 个 session 后淘汰最旧项；被淘汰的活跃会话若重建，会得到一份满额新槽位，单会话在途限额可能短时失效。 | 全局 `max_http_concurrency` 仍兜底；HTTP 默认关闭且 Bearer 门禁；需要先造 512 个会话。 |
| HTTP 连接槽位获取时机 | `setup()` 内取槽，但 `ThreadingHTTPServer` 已先创建线程；突发连接会有瞬时线程增长，活跃处理仍受槽位限制。 | 仅启用 HTTP 时；默认关闭。 |
| HTTP Bearer token 缓存 | F7 缓存默认 60s；token 轮换最多延迟一个 TTL 生效。 | 仅启用 HTTP 且使用 Bearer 的部署；已在 README 记录。 |
| 测试辅助 `_read_ids` 超时 | 使用缓冲 `readline` + socket 超时；超时后缓冲流不可恢复。 | 仅测试辅助；本轮 3 次连跑稳定，不影响产品代码。 |

### 2.2 AIOMCP 回归与总读数（原文）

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

## 3. secretcli 两条缺陷

### D-1｜memory 镜像经 wrapper 写入污染 launchd 环境与 `.injected_keys`

#### 现象

`secretcli`（wrapper）布局下执行 `memory_inject.py apply`，会把记忆镜像条目的值以 `launchctl setenv` 注入当前用户登录环境，并把键名写进登录注入清单 `~/.config/aisandbox/.injected_keys`。这与 `memory_inject.py` 头注释「不写环境变量」直接冲突；memory 是记忆总册的派生态（base64 值），不应进入同用户可读的 launchd 环境，也不应被登录注入器当作待注入变量。

#### 复现命令

```
# 布局：HOME 下 .local/bin/{secretctl(假),secretcli(=secret_store.sh),export_secrets.sh}；
#       memory_inject.py 同目录无 secretctl ⇒ BIN 回落到 ~/.local/bin/secretcli(wrapper)；
#       假 launchctl 把 setenv/unsetenv 记入 $LC_LOG。
HOME=$H AISANDBOX_LAUNCHCTL=$H/launchctl LC_LOG=$H/lc.log \
  python3 $H/memory_inject.py apply
# 断言：grep '^setenv W_1' $H/lc.log         # 期望无输出，实际命中 ⇒ BUG
#       grep -qx 'W_1' $H/.config/aisandbox/.injected_keys
```

在 `a05300f` 上实测命中（`evidence/repro_before_a05300f.log`）：`D-1a RESULT=BUG`、`D-1b RESULT=BUG`。

#### 根因

`memory_inject.set_value/delete_key` 的 `_run(["set"/"delete", ...])` 落到 wrapper `secret_store.sh`；wrapper 的 `set` 在回读校验后**无条件** `launchctl setenv` + `reg_add`（原 `secret_store.sh:144-145`）。裸 `secretctl` 布局不会注 env，只有回落到 wrapper 时才发生——与 D-6 备份问题同源：wrapper 的「shell 便利行为」泄漏进 memory 派生面。

#### 修法（文件:行号，均为 `d7fbf9c`）

- `tools/secrets-editor/secret_store.sh`
  - `:109-110` `set` 解析 `--no-inject`（`NOINJ=0; for _a in "$@"; do if [ "$_a" = "--no-inject" ]; then NOINJ=1; fi; done`）。
  - `:127-128` `set` 在「写入+回读校验」后：`if [ "$NOINJ" -eq 1 ]; then exit 0; fi`，跳过 `exists` 与 `setenv`/`reg_add`。
  - `:162` `delete` 增加 `--no-inject) NOINJ=1; shift` 解析；`:210` delete 在删库后 `if [ "$NOINJ" -eq 1 ]; then exit 0; fi`，不触环境。
- `tools/secrets-editor/memory_inject.py`
  - `:113` `delete_key` → `_run(["delete", k, "--no-backup", "--no-inject"], timeout=60)`。
  - `:133` `set_value` → `_run(["set", k, "--stdin-file", p, "--no-inject"])`。
- 兼容性：`--no-inject` 仅 wrapper 层生效；透传给裸 `secretctl` 时被忽略（`secretctl.swift` 的 `set` 只取 `rest.first` 与 `--stdin-file`、`delete` 只取 `rest.first`）。两种布局均安全。

#### 验收读数与判定

- 复现 after（`d7fbf9c`，`evidence/repro_after_d7fbf9c.log`）：`D-1a RESULT=OK`、`D-1b RESULT=OK`。
- 回归（`evidence/regression.log`）：`R4 apply 未写环境`、`R4 apply 未污染清单` 均 PASS；`REGRESSION ok=10 bad=0`。
- **判定：PASS（Linux 可验面）。** 真实 launchd 行为记 UNVERIFIED。

### D-2｜`delete` 成功分支无条件清环境，误清公共变量

#### 现象

删除一个「库里有、但注入清单（REG）里没有」的键时，wrapper 仍对同名环境变量执行 `launchctl unsetenv`。若该 env 是系统／别家应用／别的 `--service` 设置的公共变量，会被本工具误清。与头注释 P2-3「删除时只清清单内的名字，绝不碰公共变量」相矛盾。

#### 复现命令

```
# 布局同上；REG 置空（模拟「非本工具注入」），库里放 K1：
HOME=$H AISANDBOX_LAUNCHCTL=$H/launchctl LC_LOG=$H/lc.log \
  sh $H/.local/bin/secretcli delete K1 --no-backup
# 断言：grep '^unsetenv K1$' $H/lc.log   # 期望无输出，实际命中 ⇒ BUG
```

在 `a05300f` 上实测命中（`evidence/repro_before_a05300f.log`）：`D-2 RESULT=BUG（无条件 unsetenv 了 K1，REG 并不含 K1）`。

#### 根因

`secret_store.sh` 的 `delete` rc=0 分支（原 `:200`）**无条件** `unsetenv "$KEY"`；而 rc=7 分支（原 `:187`）与头注释 P2-3 都声明「只清清单内名字」。两分支不对称 ⇒ `--service OTHER delete K1` 或同名公共变量被误清。

#### 修法（文件:行号，均为 `d7fbf9c`）

- `tools/secrets-editor/secret_store.sh`
  - `:196` rc=7 分支：`if [ "$NOINJ" -eq 0 ] && reg_has "$KEY"; then ...`（加 `--no-inject` 短路）。
  - `:208-219` rc=0 分支：改为 `reg_has` 守护 + `--no-inject` 早退——
    - `:210` `if [ "$NOINJ" -eq 1 ]; then exit 0; fi`
    - `:211` `if reg_has "$KEY"; then ... unsetenv + reg_del ... fi`
    - 仅当本工具确实注入过（在 REG）才 `unsetenv`；否则绝不触碰环境。

#### 验收读数与判定

- 复现 after（`evidence/repro_after_d7fbf9c.log`）：`D-2 RESULT=OK`。
- 回归（`evidence/regression.log`）：`R2 delete 清环境 K1` PASS（在清单仍清）、`R3 不碰公共 env K2` PASS（不在清单不清）；`ok=10 bad=0`。
- **判定：PASS（Linux 可验面）。** 真实 launchctl 返回码记 UNVERIFIED。

### 3.1 secretcli 汇总读数（原文）

| 项 | 命令 | 读数 |
|---|---|---|
| 静态语法 | `for f in $(git ls-files '*.sh'); do sh -n "$f"; done` | 全部 OK |
| Python | `python3 -m py_compile tools/secrets-editor/memory_inject.py` | OK |
| 注入器自测 | `sh tools/env-inject/selftest.sh` | PASS=47 FAIL=0 |
| 缺陷复现 before(`a05300f`) | `repro.sh` | D-1a/D-1b/D-2 全 BUG |
| 缺陷复现 after(`d7fbf9c`) | `repro.sh` | D-1a/D-1b/D-2 全 OK |
| 回归 | `regression.sh` | REGRESSION ok=10 bad=0 |

## 4. 两仓定稿标识表

| 仓库 | 项 | 值（按原文） |
|---|---|---|
| AIOMCP | 分支 | `trae/agent-ba17578-be-loop-20261217` |
| AIOMCP | 修复提交 | `4136cc81` / tree `af3f3b25` |
| AIOMCP | 快照 | `8a2ca72` |
| AIOMCP | main | `0653c3d` |
| AIOMCP | 本轮 patch | `review/20261217_backend_loop/AIOMCP_backend_loop_20261217.patch` |
| AIOMCP | 原始 spec | `.trae/specs/aiomcp-backend-loop-20261217/spec.md` |
| AIOMCP | 起点 | `cc112be`（代码等价 `151841b`） |
| secretcli | 分支 | `trae/agent-1e1b803160daab33` |
| secretcli | 定稿 SHA | `d7fbf9c89d514a5624a6b0e26e8fa0c1d3eb8f06` |
| secretcli | tree | `fbae6cd3783e33c4882c8f39e3efbbd40b66e49d` |
| secretcli | 父提交 | `a05300f834d1a17dd49daa05ad8a28048755f1ec`（**追加**，非 amend/非取代） |
| secretcli | 基线 | `75167a7008e53971dbd97660eb4b69889fbc2e52` |
| secretcli | main | **未动**（`origin/main` 仍 `75167a7`） |
| secretcli | 分支起点 | `trae/agent-1e1b803160daab33` @ `a05300f`（父 `5801ecf`） |

> 格式差异（原样并列，不统一）：AIOMCP 使用短 SHA（`4136cc81`、`af3f3b25`、`8a2ca72`、`0653c3d`）；secretcli 使用完整 SHA（`d7fbf9c...`、`fbae6cd...`、`a05300f...`、`75167a7...`）。
>
> 「基线」标签语义差异：AIOMCP 的「基线」指 main 与轮次起点；secretcli 同时列「分支 @ a05300f（父 5801ecf）」「定稿 d7fbf9c」「基线 75167a7」「main 未动 75167a7」。两者不在同一仓，未强行统一。

## 5. 跨仓未决项

### 5.1 口径冲突 / 不一致并列

1. **缺陷编号格式**：AIOMCP 为 `D1`–`D4`；secretcli 为 `D-1`、`D-2`。原样保留。
2. **SHA 长度**：AIOMCP 短 SHA；secretcli 完整 SHA。原样保留。
3. **「基线」语义**：AIOMCP 指 `main=0653c3d`、起点 `cc112be`；secretcli 指 `分支 @ a05300f（父 5801ecf）`、`基线 75167a7`、`main 75167a7`。标签同名但含义不同，未统一。
4. **PASS 表述**：AIOMCP 写 **PASS**；secretcli 写 **PASS（Linux 可验面）**。未统一。
5. **UNVERIFIED 混合态**：AIOMCP 有 `UNVERIFIED/接受风险`（F7 token 轮换）；secretcli 无混合态。原样保留。
6. **边界范围**：AIOMCP 排除 `gui/`、`build_gui.sh`、动画、`auth.py`；secretcli 排除 GUI、SwiftUI、`SecretManager`、`secretctl.swift`。GUI 排除有重叠，但清单不同，未合并。
7. **接受风险章节**：AIOMCP 有 4 条接受风险；secretcli 原文无接受风险章节。未补写、未统一。
8. **测试套件不可比**：AIOMCP 为 Python unittest（193/3F/2S 等）；secretcli 为 shell 复现/回归与 `selftest.sh`（`ok=10 bad=0`、`PASS=47 FAIL=0`）。数字口径不同，未合并统计。
9. **日期**：两份原文均标 2026-12-17；无冲突。
10. **main 值**：AIOMCP `0653c3d`；secretcli `75167a7`。不同仓，不可直接比较。
11. **secretcli 内部交叉引用**：D-1 根因写「与 D-6 备份问题同源」，但 secretcli 原文只列 D-1、D-2 两条缺陷，未给出 D-6 条目。按原文保留该引用，不补写、不推断。

### 5.2 UNVERIFIED 清单（两仓逐条原样并列）

**AIOMCP（原文 7 项）**

| 项 | 状态 | 物理原因 |
|---|---|---|
| macOS `LOCAL_PEERPID` 真实 peer pid | UNVERIFIED | Linux 内核不提供 `LOCAL_PEERPID`/`SO_PEERPID`；`peer_pid` 取不到，相关 2 条红项为环境项，必须 macOS 真机复核。 |
| 钥匙串凭据真实解析 | UNVERIFIED | `Security.framework` 与 `security` CLI 仅 macOS 存在；Linux 无法验证 `keychain://` 的真实读取/权限/锁定语义。 |
| launchd 守护/KeepAlive | UNVERIFIED | launchd 是 macOS 专有服务管理器；Linux 无对应机制，plist 加载与重启语义不可验。 |
| SwiftUI/Xcode 构建与运行 | UNVERIFIED | 当前 Linux 沙箱无 `swiftc`/Xcode 工具链；GUI 不属本轮范围，无法编译/运行。 |
| 真实 IDE 收到 `list_changed` 后刷新工具表 | UNVERIFIED | 原始 socket 只能证明帧已送达；真实客户端是否刷新取决于具体 IDE 实现，需在 macOS 上用真实 IDE 观察。 |
| HTTP/SSE 真实 streamable 客户端 | UNVERIFIED | 本轮用 Python 原始 socket 验证 SSE 推送；只 POST、从不打开 GET 流的 streamable 客户端按协议形态收不到服务端主动通知，需真实客户端确认。 |
| F7 token 轮换即时生效 | UNVERIFIED/接受风险 | 缓存 TTL 内旧 token 仍可用；需真实钥匙串轮换场景验证延迟，当前按 60s 接受。 |

**secretcli（原文 4 项）**

1. 真实 `/bin/launchctl setenv/unsetenv` 行为与返回码——本沙箱无 launchd（用假 launchctl 仅记录调用）。
2. 钥匙串 ACL／Security.framework 授权弹窗（如 `-128`）——需真实 keychain，Linux 无 Security.framework。
3. 真实 `age` 加解密与收件人指纹轮换——沙箱未装 age（复现用伪后端）。
4. `/bin/sh` 与 BSD `stat -f%z`／`shasum` 平台语义——沙箱为 bash + GNU coreutils，仅按 POSIX 语法静态核对，未经真机。

> 重叠但不合并：launchd 项在两仓分别写作「launchd 守护/KeepAlive」与「真实 `/bin/launchctl setenv/unsetenv` 行为与返回码」；钥匙串项分别写作「钥匙串凭据真实解析」与「钥匙串 ACL／Security.framework 授权弹窗（如 `-128`）」。范围不同，按原文并列。

### 5.3 跨仓共同未决

- 两仓都需要 macOS 真机复核 launchd / launchctl 行为；secretcli 还需真实钥匙串 ACL 与 age。
- AIOMCP 还需真实 IDE、真实 HTTP streamable 客户端与 macOS `LOCAL_PEERPID`；secretcli 无这些项。
- 两仓 PASS/UNVERIFIED 的文字口径尚未统一；本总 SPEC 按要求只并列、不裁决。
- 两仓为独立仓库，无跨仓代码依赖；本文件不涉及代码合并或提交。

## 6. 合成卫生

- 本文件只整理文档：未改代码、未提交、未 push、未建 tag、未改 main。
- 两份来源文件的字节数与 SHA256 已在上方「来源与校验」列明。
- PII／密钥：两份原文均只报计数（AIOMCP 密钥模式命中 0；secretcli 暴露计数 0）；本文件未新增任何真实密钥或 PII。

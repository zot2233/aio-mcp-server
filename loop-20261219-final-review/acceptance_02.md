# 验收记录 02（2026-12-20 Loop · 30 分钟固定节拍）

- 验收席：质量门禁工程师（独立 / 只读）
- 节拍窗口：**2026-12-20 11:43:00 ～ 11:56:00 CST**（窗口内两个实测时点：`11:46:28 CST` 与 `11:54:58 CST`；期间完成两 bundle 克隆、两仓全量回归、9 条缺陷独立复跑、两席证伪回执）
- 验收对象：AIOMCP 集成束（`08f2855`，基线 `cc112be`）、secretcli 修复束（`41e8783`，基线 `d7fbf9c`）
- 三态口径：PASS / FAIL / UNVERIFIED；**UNVERIFIED 不折算为通过**
- 操作边界：未改业务代码、未提交、未 push、未改 main/历史、未动 `gui/` 与 Swift/动画、未写归档；「修后」验证只打在 `.tmp_review/` 下的 bundle 克隆副本与 `/tmp` 独立副本

---

## 0. 四项总览

| # | 验收项 | 三态 | 一句话依据 |
|---|---|---|---|
| 1 | AIOMCP 修复束（A-1～A-6） | **PASS** | 6/6 行为面翻转；209 用例仅 3 条既有 macOS 语义红，与基线同集；新增 23 用例两跑全绿 |
| 2 | secretcli 修复束（S-3/S-4/S-6/S-7，含 S-1/S-2 不回归） | **PASS**（行为面）／**FAIL(minor)** 1 项 | 6/6 读数翻转；`selftest.sh` 第 11 条断言空转（详见终审 §3.2） |
| 3 | 边界（GUI/Swift/改动面/历史） | **PASS** | 两仓 GUI/Swift 改动 0；改动面与约定一致；无 push/amend/main 变更证据 |
| 4 | 测试（可复跑读数与失败分类） | **PASS** | 基线↔集成失败集 `NO_DIFF`；secretcli 三套件 47/33/8 全绿 |
| — | 跨平台未覆盖项 | **UNVERIFIED ×4** | macOS here-doc／钥匙串／launchd／`mkdir` 锁（**不是通过**） |

---

## 1. AIOMCP 修复束

**三态：PASS**

| 证据项 | 实测读数 | 判定 |
|---|---|---|
| bundle / HEAD / tree | verify=可以；`08f2855194b2a2a6cf5b8f153a2bb7a01e52739c`；tree `aa9eb5e196b9065c9424c8f168e4eb2d08a1c6e7` | PASS |
| sha256 | `c729a5d9314738749f95fb9ffeb74ff15a6eceb66eee1b1a59d14378f2c14dad`（一致） | PASS |
| 工作树 / 历史 | `status` 0 行；分支 `review`（非 detached）；`cc112be...HEAD` = `0 5`；无 merge；`fsck` rc=0 | PASS |
| 改动面 | 3 个 py + 4 个新增测试；`gui/`、`build_gui.sh`、`*.swift` 命中 0 | PASS |
| A-1 | 三原因直传到 `job.state`/`_cancel_outcome`；无参仍 `UPSTREAM_DOWN`；三入口二次 `cancel_pool` 已删 | PASS |
| A-2 | reserve→submit 窗口保留三原因；显式撤单仍 `cancelled` | PASS |
| A-3 | hub 不可达：带 id 恰 1 帧 `-32000`；无 id/非法 id 0 帧；未登记 `failed` | PASS |
| A-4 | 重试 1 错误 + 1 结果；M1 同连接迟到帧仍丢弃（单终态） | PASS |
| A-5 | 随机 53 位 int；枚举 200 命中 0；`ticket_miss` 20→20；裸 POST/SSE 均 ok；GUI 签名 0 改动；`import secrets` 存在 | PASS |
| A-6 | 20 请求泄漏 0；`transport.stop()` 后 0；SSE 帧数不变 | PASS |
| 全量回归 | 基线 186/3 红 → 集成 209/**同 3 红**/2 skip；新增 23 用例 2 次均 OK | PASS |
| e2e | `e2e_lifecycle_audit.py`：修前修后均 `PASS: uid audit, stop/start, tool call after resume` | PASS |

**3 条红的分类**：`peer_pid` 走 macOS `getsockopt(0,0x002)`（`server.py:5327-5333`），Linux 恒 `None` → 2 条 wire 用例；`shutil.which("github-mcp-server")` 依赖真机已装的本地 bin → 1 条路径用例。**属 macOS/环境语义，不判代码缺陷，也不因「Linux 有红」否定本轮。**

---

## 2. secretcli 修复束

**三态：行为面 PASS；合规面 1 项 FAIL(minor)**

| 证据项 | 实测读数 | 判定 |
|---|---|---|
| bundle / HEAD / tree | verify=可以；`41e8783d458bf00a6bd58af5168b0c75d1a00fbd`；tree `272cebb72055ea80043bcefeb5814a328768492d` | PASS |
| sha256 | `b8314c2ac183c73a7cf5d828f03546c49244f790af2aab0b919bd7b7d4000fed`（一致） | PASS |
| 工作树 / 历史 | `status` 0 行；分支 `review`；`d7fbf9c...HEAD` = `0 1`；无 merge | PASS |
| 改动面 | 3 个产品脚本 + 2 个新增测试 + **`selftest.sh`（既有测试）** | PASS（附 §4 偏差） |
| S-1 不回归 | `--no-inject`：`setenv=0`、`registry_lines=0`；plain set 后 `setenv=1` 且登记 | PASS |
| S-2 不回归 | 未登记 delete rc=7 / `unsetenv=0`；已登记 rc=0 / `unsetenv=1` | PASS |
| S-3 | `unsetenv_calls_cross_service=0`（修前 1）；`XSVC_KEY_after=yes`（修前 no）；`registry_files_after_two_sets=1`；旧单文件只读兼容成立 | PASS（功能） |
| S-4 | 锁层 `writer_finished_while_injector_paused=no`；合并层 `lost_update=no`/`lines=2`/`dup=1`/`unsetenv_CONC=0`；兜底 `ghost=1`／未登记 `unsetenv=0` | PASS |
| S-6 | `TOTAL=3 ADDED=3`，键 `A_B, A_B_77101aaa, C_3`；碰撞+可清理提示到 stderr、不自动删 | PASS |
| S-7 | 默认 `PURGED=3`、`after_purge=MANUAL_NOTE`；`--all` 清空并声明不可恢复；未知参数 rc=2 | PASS |
| 锁形态 | `mkdir` 自旋 450×0.1s=45s；`flock` 实际调用 0；锁目录 `.injected_keys.lock.d`（未复用 `.secretctl.lock`） | PASS |
| 既有测试改动 | 旧 `selftest.sh` 配新注入器 = **PASS=42 FAIL=5**（必要）；新脚本 47/47；第 11 条断言空转（我独立复现：旧清单跑完仍 `K4,K6`） | **FAIL(minor)** |
| 三套件 | `selftest.sh` 47/47、`test_registry_partition.sh` 33/33、`test_memory_inject.py` 8/8 | PASS |

细节与最小修法见 `final_review.md` §3.1（S-3 两列偏离）与 §3.2（`selftest.sh` 弱化）。

---

## 3. 边界

**三态：PASS**

| 证据项 | 实测读数 | 判定 |
|---|---|---|
| `gui/`、`build_gui.sh`、`*.swift` | AIOMCP diff 命中 0；secretcli diff 命中 0 | PASS |
| AIOMCP 改动面 | 仅 `server.py`/`shim.py`/`http_transport.py` + `tests/` 4 新增 | PASS |
| secretcli 改动面 | 仅 `secret_store.sh`/`inject_env.sh`/`memory_inject.py` + `tests/` 2 新增 + `selftest.sh` | PASS（`selftest.sh` 已单独判定） |
| push / main / 历史 | bundle 不含 main 引用；本地 main 仍 `7241f34`；5 个修复提交均不在 main；无 merge、无重写证据 | PASS（无网络，远端 refs 未读） |
| 归档 / 「 2」副本 | 未写、未动 | PASS |
| 密钥 / PII | 真实凭据 0；结果只报 `chars=83` 与命中数；键名均为测试构造名；未发现 PII | PASS |

---

## 4. 测试读数与失败分类

**三态：PASS**

| 读数 | 基线 | 集成 | 判定 |
|---|---|---|---|
| AIOMCP 用例数 | 186 | 209（+23） | PASS |
| AIOMCP 失败集 | 3 条 | 同 3 条 | PASS（`NO_DIFF`） |
| 失败性质 | macOS `peer_pid` ×2 + 本地 bin 路径 ×1 | 同 | 非代码缺陷 |
| 重复稳定性 | — | 新增 23 用例两次复跑均 OK（13.09s / 13.09s） | PASS |
| secretcli | — | 47 + 33 + 8 全绿 | PASS |

---

## 5. UNVERIFIED（×4，不折算为通过）

| 项 | 需要的验证方式 | 三态 |
|---|---|---|
| macOS here-doc 临时件形态 | 真机 `dtruss`/`fs_usage` 观察 `/tmp/sh-thd.*` | **UNVERIFIED** |
| macOS 钥匙串（Security.framework）真实读写 | 真机 `secretctl set/get/delete/exists` | **UNVERIFIED** |
| macOS launchd 注入（`setenv/unsetenv`） | 真机 `launchctl getenv` + 登录注入 | **UNVERIFIED** |
| `mkdir` 锁在 macOS 真机可用性 | 真机复跑 `s_store.sh` 第 5 段、`test_registry_partition.sh` 第 3 段 | **UNVERIFIED** |

---

## 6. 本记录结论

- 四项验收：AIOMCP **PASS**、secretcli **PASS（行为面）+ 1 项 FAIL(minor)**、边界 **PASS**、测试 **PASS**。
- **是否可称「全 PASS」：否。** 依据：① 2 项 minor FAIL 未闭环；② 4 项 macOS 面 UNVERIFIED（UNVERIFIED 不折算通过）。
- 返工条目：R1（S-3 §3.6 两列偏离，最小修法=改规格文字）、R2（`selftest.sh` 第 11 条断言空转）。均为 minor，无 major。
- 本记录为节拍快照：若两束有新提交或基线切换，本记录即失效，须按同四项重出。

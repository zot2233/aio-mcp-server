# 逐缺陷判定台账（2026-12-20 Loop 定稿）

- 定稿标识：`AIOMCP-20261220-08f2855` ／ `secretcli-20261220-fe57433`
- 三态口径：PASS / FAIL / UNVERIFIED，**UNVERIFIED 不折算为通过**
- 「读数来源」列区分三类：**复核席**（`final_review.md`、`acceptance_02.md` 等独立复核）、**实施席**（bundle 内 `test.log`，自述）、**本席复跑**（交接席在定稿 HEAD 上的独立复算，仅限可离线执行项）
- 交付线：AIOMCP 集成 `08f2855`（基线 `cc112be`）；secretcli `fe57433`（基线 `d7fbf9c`，主修复 `41e8783`）

---

## 0. 总表

| # | ID | 仓库 | 级别 | 三态 | 证据锚点 |
|---|---|---|---|---|---|
| 1 | A-1 | AIOMCP | P1 | **PASS** | `server.py:1980` `stop(reason=…)`；`final_review.md` §2.1 |
| 2 | A-2 | AIOMCP | P1 | **PASS** | 取消窗口原因保留；同上 §2.1 |
| 3 | A-3 | AIOMCP | P1 | **PASS** | `shim.py:99/206/210` `-32000`；同上 §2.1 |
| 4 | A-4 | AIOMCP | P1 | **PASS** | `shim.py:320` 单终态守卫；同上 §2.1 |
| 5 | A-5 | AIOMCP | P2 | **PASS** | `server.py:22`、`:561`、`:3660`；本席复跑 grep |
| 6 | A-6 | AIOMCP | P1 | **PASS** | `http_transport.py:186/474/493/504`；本席复跑 grep |
| 7 | S-1 | secretcli | 不回归 | **PASS** | `final_review.md` §2.2；`acceptance_02.md` §2 |
| 8 | S-2 | secretcli | 不回归 | **PASS** | 同上 |
| 9 | S-3 | secretcli | P2 | **PASS** | `secret_store.sh:42-72/185-186`、`inject_env.sh:19-35`；`defect_spec_v2_r1.md` §3.6 |
| 10 | S-4 | secretcli | P1 | **PASS** | `secret_store.sh` 锁层；`test_registry_partition.sh` 33/33 |
| 11 | S-6 | secretcli | P2 | **PASS** | `memory_inject.py`；`test_memory_inject.py` 8/8 |
| 12 | S-7 | secretcli | P2 | **PASS** | `memory_inject.py` purge；同上 |
| 13 | R1 | 规格 | minor | **PASS** | `defect_spec_v2_r1.md`、`spec_v2_r1_addendum.md` §6 |
| 14 | R2 | secretcli | minor | **PASS** | `fe57433`；`selftest.sh` 54/54（**本席复跑**） |
| 15 | F-1（已关） | secretcli | minor | **FAIL → 关闭** | `final_review.md` §3.1，由 R1 关闭 |
| 16 | F-2（已关） | secretcli | minor | **FAIL → 关闭** | `final_review.md` §3.2，由 R2 关闭 |
| — | macOS ×4 | 两仓 | — | **UNVERIFIED** | `final_review.md` §5；`unresolved.md` U-1～U-4 |

统计：**PASS 14**（含 R1/R2）、**FAIL 0**（2 项已由返工关闭）、**UNVERIFIED 4**。

---

## 1. AIOMCP A-1～A-6

### A-1 停机原因被固定文案覆盖 —— PASS

| 项 | 内容 |
|---|---|
| 缺陷 | `Upstream.stop()` 无原因参数，三个管理入口（停机、取消、重启）统一写死 `UPSTREAM_DOWN`，真实原因（`CANCEL_TIMEOUT` 等）被覆盖 |
| 修法落点 | `server.py:1980` `def stop(self, reason="UPSTREAM_DOWN")`；`job.state` / `_cancel_outcome` 同值透传；三入口删除重复 `cancel_pool(` |
| 定稿读数 | 三原因逐一透传后 `job.state` 与 `_cancel_outcome` 同值；**无参调用仍回落 `UPSTREAM_DOWN`**；无参调用点 4 处（4375/4400/4931/5690），带原因 3 处（4950/5046/5121）；`cancel_pool(` 仅定义 942 与 stop 内 2001 |
| 基线对照 | 复核席：基线 `stop(reason)` 直接 `TypeError`，三入口各 2 次 `cancel_pool` 且 state 恒 `UPSTREAM_DOWN` |
| 读数来源 | 复核席（`final_review.md` §2.1 + `final_review_evidence.log`） |
| 证据 | `/trae/shared/agv2_a040becc38a96342396ab1edd9d114a1adfbd6a3/loop-20261219-final-review/final_review.md` §2.1；`.../acceptance_02.md` §1 |
| 三态 | **PASS** |

### A-2 取消窗口内原因被抹成 `cancelled` —— PASS

| 项 | 内容 |
|---|---|
| 缺陷 | `reserve`→`submit` 之间被取消时，无论真实原因如何都写 `cancelled` |
| 定稿读数 | 三种原因 `state_after_submit` 与 `_cancel_outcome` 均保留原值；**显式撤单仍为 `cancelled`/`None`**（不误改语义） |
| 基线对照 | 复核席：基线三者全被抹成 `cancelled` |
| 读数来源 | 复核席（含第二席自写探针，基线红 / HEAD 绿） |
| 证据 | 同 A-1 的 `final_review.md` §2.1 |
| 三态 | **PASS** |

### A-3 hub 不可达无终帧 —— PASS

| 项 | 内容 |
|---|---|
| 缺陷 | hub 不可达时带 id 的请求既无结果帧也无错误帧，客户端只能等超时 |
| 修法落点 | `shim.py:99`、`:206-210` 回 `-32000 "connection lost: hub unavailable"` 终帧，且不登记 `failed`；`shim.py:320` 注释确认同 id 后续请求仍可继续 |
| 定稿读数 | 带 id **恰 1 帧**；无 id 0 帧；非法 id 0 帧；未登记 `failed` |
| 基线对照 | 基线带 id 帧数 **0** |
| 读数来源 | 复核席 + 本席复跑 grep（`-32000` 命中） |
| 证据 | `final_review.md` §2.1；`loop-20261219-integration-aiomcp/patches/0003-fix-shim-A-3-hub-id-32000.patch` |
| 三态 | **PASS** |

### A-4 同 id 重试被 `failed` 吞 —— PASS

| 项 | 内容 |
|---|---|
| 缺陷 | 首次失败后 `failed` 集合按 id 屏蔽，同 id 重试的正确答案被丢弃 |
| 修法落点 | `shim.py` 改为「连接 + id」键控；迟到帧仍丢弃 |
| 定稿读数 | 重试：错误帧 1 + 结果帧 1；M1 反向用例：仅 1 帧且 stderr 有 `dropped`（回归守卫成立） |
| 基线对照 | 基线重试只有错误帧 |
| 读数来源 | 复核席（两席一致） |
| 证据 | `final_review.md` §2.1；`patches/0004-fix-shim-A-4-failed-id-id.patch` |
| 三态 | **PASS** |

### A-5 ticket 可枚举 —— PASS

| 项 | 内容 |
|---|---|
| 缺陷 | ticket 自增，可枚举猜中他任务结果 |
| 修法落点 | `server.py:22` `import secrets`；`server.py:561` `TICKET = secrets.randbelow((1 << 53) - 1) + 1`；`server.py:3660` `logger.emit("ticket_miss", ticket=tk)` |
| 定稿读数 | 1000 次全为 int/53 位内/无重复/相邻差 1 对数 0/跨度 8.99e15；连号扫 200 命中 0；`ticket_miss` 缺失探测 20→20 条，`_task_status` 0 条；`gui/AIOMCPManager.swift` diff **0 行**，`let ticket: Int?`(199)、`fetchTaskResult(_ ticket: Int)`(4176) 仍在 |
| 基线对照 | 基线 ticket=1..1000、连号对数 999、扫 200 命中 200、`ticket_miss` 0 条 |
| 读数来源 | 复核席 + 本席复跑 grep（三处落点均命中） |
| 证据 | `final_review.md` §2.1；`patches/0001`+`0002`（后端修复与 16 条用例） |
| 三态 | **PASS** |
| 遗留 | `ticket_miss` 对未携带 ticket 的调用（`tk=0`）也会记一条噪声（`server.py:3660`）；`TASKS[tk]` 无碰撞检查（53 位概率 ~5.5e-11）。不计红，见 `unresolved.md` 备注 |

### A-6 POST-SSE 每请求泄漏 1 个写线程 —— PASS

| 项 | 内容 |
|---|---|
| 缺陷 | POST→SSE 分支未关闭 Outbox，每请求泄漏 1 个写线程 |
| 修法落点 | `http_transport.py:186` `wait_empty()` 返 bool；`:474` 注释、`:493/:504` `finally` 与 `do_GET` 对称 `events.close()` |
| 定稿读数 | 20 请求后残留写线程 **0**；`transport.stop()` 后 **0**；SSE 帧数不变 |
| 基线对照 | 基线 20 / 20，stop 后仍 20 |
| 读数来源 | 复核席 + 本席复跑 grep |
| 证据 | `final_review.md` §2.1；`patches/0005-fix-http-transport-A-6-POST-SSE-Outbox.patch` |
| 三态 | **PASS** |

---

## 2. secretcli S-1 / S-2（不回归）与 S-3 / S-4 / S-6 / S-7（修复）

### S-1 `--no-inject` 不回归 —— PASS

| 项 | 内容 |
|---|---|
| 定稿读数 | `rc_set_no_inject=0`、`launchctl_calls=0`、`registry_lines=0`；plain `set` 后 `setenv=1`、`registry_has_PUB_KEY=yes` |
| 读数来源 | 复核席（两席一致：`--no-inject` 仍入库、不注入、不登记） |
| 证据 | `final_review.md` §2.2；`acceptance_02.md` §2 |
| 三态 | **PASS** |

### S-2 delete 只清本工具登记 —— PASS

| 项 | 内容 |
|---|---|
| 定稿读数 | 未登记 delete `rc=7`/`unsetenv=0`；已登记 `rc=0`/`unsetenv=1` |
| 读数来源 | 复核席（两席一致） |
| 证据 | 同 S-1 |
| 三态 | **PASS** |

### S-3 登记表按 service/keychain 分区 —— PASS

| 项 | 内容 |
|---|---|
| 缺陷 | 单一 `.injected_keys` 不分区，跨服务 delete 会误清别家环境变量 |
| 修法落点 | 分区文件 `.injected_keys.p.<sha256("SVC\tKC")[:12]>`（默认库 `d4c084084eff`）；反查命令＝把 `SVC` 与 `KC` 以 TAB 拼接后取 sha256 前 12 位（`shasum`/`sha256sum`/`openssl` 三路回退，`secret_store.sh:61-72`、`inject_env.sh:19-35`）；旧单列文件**只读兼容** |
| 定稿读数 | `unsetenv_calls_cross_service=0`（修前 1）；`registry_has_XSVC_KEY_after=yes`（修前 no）；`registry_files_after_two_sets=1`；`registry_key_count_after_cross_delete=1`；`default_service_entry_still_present_rc=0` |
| 规格对齐 | `defect_spec_v2_r1.md` §3.6 已改为「单列 + 反查」，并写明「等价实现，不要求改实现」；行为断言一条未减 |
| 读数来源 | 复核席 + R1 轮独立复跑（`spec_v2_r1_addendum.md` E5） |
| 证据 | `final_review.md` §2.2；`spec_v2_r1_addendum.md` §4 E1–E5 |
| 三态 | **PASS**（原 `FAIL(minor)`「两列未照做」已由 R1 关闭，见 §4 F-1） |
| 遗留 | `reg_other_owner` 只扫 `.injected_keys.p.*`，**不含旧清单** → 升级遗留登记的跨服务保护不生效；旧清单失效键永驻（每轮登录重复 `unsetenv`）；注入器无 keychain 维度（既有行为） |

### S-4 注入与写登记并发 —— PASS

| 项 | 内容 |
|---|---|
| 缺陷 | 注入器与 `set` 并发时丢更新 / 互相覆盖；锁不原子 |
| 定稿读数 | 锁层 `writer_finished_while_injector_paused=no`（修前 yes）；合并层 `lost_update=no`、`registry_lines=2`（修前 1）、`dup=1`、`unsetenv_CONC=0`（修前 1）；兜底 `unsetenv_calls_for_ghost=1`（修前 0）；未登记 `unsetenv_calls_unregistered=0` |
| 锁形态 | 锁目录 `.injected_keys.lock.d`（未复用 `.secretctl.lock`）；`mkdir` 自旋 450×0.1s=45s；`flock` 调用 **0**；外部持锁时注入器 `rc=12`、wrapper `set` rc=0 但**不登记且告警** |
| 读数来源 | 复核席（三层分开独立复现）+ 复核席复跑 `test_registry_partition.sh` 33/33；**本席未复跑该套件**（仅复跑 `selftest.sh`） |
| 证据 | `final_review.md` §2.2；`fix-secretcli-r2/test.log` |
| 三态 | **PASS**（macOS 真机可用性另计，见 U-4） |

### S-6 记忆键碰撞静默丢条 —— PASS

| 项 | 内容 |
|---|---|
| 定稿读数 | `TOTAL=3 ADDED=3`，键 `A_B` / `A_B_77101aaa` / `C_3`；碰撞与「可清理」提示到 **stderr**，**不自动删除**；不碰撞用例行为不变 |
| 读数来源 | 复核席（第二席确认两键各存各自正文，无静默丢条）+ 复核席复跑 `test_memory_inject.py` 8/8；本席未复跑该套件 |
| 证据 | `final_review.md` §2.2；`fix-secretcli-r2/test.log` §3/3 |
| 三态 | **PASS** |

### S-7 purge 范围不可控 —— PASS

| 项 | 内容 |
|---|---|
| 定稿读数 | 默认 `PURGED=3`、`after_purge=MANUAL_NOTE`、stderr「非托管键 1 个」；`--all` → `PURGED=4`、清空且**声明不可恢复**；未知参数 `rc=2`（含 `--all extra` 拒绝） |
| 耦合说明 | 默认 `PURGED=3` 与 S-6 耦合（S-6 修好后受管键为 3 条），spec §3.8 已登记，读数自洽 |
| 读数来源 | 复核席（两席一致）+ 复核席复跑 `test_memory_inject.py` 8/8；本席未复跑该套件 |
| 证据 | `final_review.md` §2.2 |
| 三态 | **PASS** |

---

## 3. R1 / R2

### R1：S-3 规格「两列」改为「单列 + 反查」 —— PASS

| 项 | 内容 |
|---|---|
| 触发 | `final_review.md` §3.1：规格 §3.6 要求「保留 SVC KEY 两列」，实现为单列 → 判 `FAIL(minor)`，最小修法=**改规格文字** |
| 依据（为何不能两列） | E1 `repro_v2/s_store.sh:73-78` 的 `reghas` 为 `grep -qxF` 整行匹配，两列下 `registry_has_XSVC_KEY_after=yes` **物理不可达**；E2 注入器把第二列当变量名 → 对垃圾名 `unsetenv` 且丢弃登记、`rc=0` 静默；E3 `reg_has`/`reg_del` 同样按整行 |
| 改动 | 只改 `defect_spec_v2_r1.md`：§3.6（修法/两列不可行/验收补 `registry_key_count_after_cross_delete=1`/反查/等价性/R1→R2 衔接）+ §0.4 第 5 条 + §1 速览 S-3 行；`diff` 5 hunk、+81/−6 |
| 留痕 | v2 原文未改（42,165 B，`3e641d6101e0953afe1cacedffbd7889021b363c4490b28ace119462e74e9d6b`），变更逐段说明见 addendum |
| 闭环判定 | **PASS**（`spec_v2_r1_addendum.md` §6 自证；本席核对：R1 文件确有「单列 + 反查」口径与等价性声明，`grep` 命中 L14/L56/L72/L431/L450/L473） |
| 读数来源 | 实施席自证 + **本席文本核对** |
| 证据 | `/trae/shared/agv2_58d7f4c13c35f42dd3be477648d260c449d3ab2c/loop-20261219-spec-v2-r1/defect_spec_v2_r1.md`、`spec_v2_r1_addendum.md` |

### R2：`selftest.sh` 第 11 条断言空转 —— PASS

| 项 | 内容 |
|---|---|
| 触发 | `final_review.md` §3.2：第 11 条 `hasnt K6 "$(sfile)"` 只查分区文件，而 K6 被预置进**旧清单**、注入器不回写旧清单 → 断言**恒真**；且旧清单失效键永驻 |
| 必需性 | 旧 `selftest.sh` 配新注入器实测 `PASS=42 FAIL=5`（清单=3/2/1、保留 K10、移出清单全红）→ 改测试属必然适配，不是「改测试凑绿」 |
| 修法落点 | 第 11 条改为「**旧清单 ∪ 分区**」求并断言 + 新增第 11「前置：旧清单确有 K6（防断言空转）」+ 新增第 12「迁移/清理」（有效行迁入分区、旧清单清空、失效键 K6/K7 不在并集、均已清环境）；产品侧 `inject_env.sh` 做一次性迁移/清理 |
| 定稿读数 | 断言数 **47 → 54**；**本席在 `fe57433` 独立复跑 `tools/env-inject/selftest.sh` = `PASS=54 FAIL=0`**；第 12 条四项迁移/清理解析正确 |
| 增量 diff | `41e8783..fe57433` = 2 文件 +59/−5：`inject_env.sh` 21/4、`selftest.sh` 38/1 |
| 读数来源 | **本席复跑**（`fe57433` 干净工作树）+ 实施席 `test.log`（同读数） |
| 证据 | `/trae/shared/agv2_1e1b803160daab335d3ebf8627616c2b2daff05a/loop-20261219-fix-secretcli-r2/secretcli-fix-r2.bundle`（179,565 B，`83e9e827…b612`）；同目录 `test.log`（3,879 B）、`diffstat.txt`（261 B）、`patches/0001-fix-secretcli-selftest-11-R2.patch`（7,810 B） |
| 三态 | **PASS**（依据＝实现 + 复跑；独立复核报告未落盘，见 `unresolved.md` E-1） |

---

## 4. 已关闭的两项 FAIL（保留历史，勿再计红）

| ID | 原判定 | 位置 | 关闭依据 |
|---|---|---|---|
| F-1 | `FAIL(minor)`：S-3 的 §3.6「两列」未照做 | `final_review.md` §3.1 / §7 R1 | 由 **R1** 关闭：规格文字改为「单列 + 反查」，与实现一致并留痕；行为断言未减 |
| F-2 | `FAIL(minor)`：`selftest.sh` 第 11 条断言空转 | `final_review.md` §3.2 / §7 R2 | 由 **R2** 关闭：断言改「旧清单 ∪ 分区」求并 + 旧清单迁移/清理 + 前置防空转用例；54/54 |

> 说明：这两项在 `final_review.md`（11:56 成文）与 `acceptance_02.md` 中为当时状态的 **现状读数**，不得删改；本台账只是记录其**后续关闭**。定稿时点 **FAIL = 0**。

---

## 5. UNVERIFIED（4 项，不折算为通过）

| 项 | 为何 Linux 不能判定 | 真机验证方式 | 三态 |
|---|---|---|---|
| macOS `sh`(bash 3.2) here-doc 临时件形态 | Linux `/bin/sh`=dash 走 pipe 实现，观测不到 macOS temp-file 语义 | 真机 `dtruss`/`fs_usage` 看 `/tmp/sh-thd.*` 创建与删除时机 | **UNVERIFIED** |
| 钥匙串 / Security.framework 真实读写 | Linux 无 Security.framework，全程假后端 | 真机 `secretctl set/get/delete/exists` 与 `--keychain` 分区 | **UNVERIFIED** |
| launchd 注入 `launchctl setenv/unsetenv` | 本环境用假 launchctl 记账 | 真机登录注入后 `launchctl getenv` 与清理 | **UNVERIFIED** |
| `mkdir` 锁 macOS 真机可用性 | 逻辑在 Linux 闭合（POSIX `mkdir` 原子性、450×0.1s=45s），macOS 未跑 | 真机复跑 `s_store.sh` 第 5 段、`test_registry_partition.sh` 第 3 段 | **UNVERIFIED** |

第二席补充的同类未验项（同列 UNVERIFIED，不另计数）：`launchctl kickstart` 重连路径、`SO_SNDTIMEO` 写超时真机表现、Swift 侧 `NSNumber` 对 53 位 ticket 的运行时解析（本轮对 GUI 只证「diff 0 行」，未证运行语义）。

---

## 6. 台账自校验

| 项 | 值 |
|---|---|
| 条目数 | 16（A×6、S×6、R×2、F×2） |
| 三态合计 | PASS **14**（A6+S6+R2）、FAIL **0**、UNVERIFIED **4** |
| 交叉核对 | 与 `final_review.md` §2 逐条读数一致；与 `acceptance_02.md` §1–§2 一致；R2 读数经本席在 `fe57433` 独立复跑 |
| 差异说明 | 唯一差异：`final_review.md` 成文时 F-1/F-2 为 FAIL（2 项 minor），本台账记录其**随后**由 R1/R2 关闭；`final_review.md` 原文未改 |

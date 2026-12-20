# 最终独立复核报告（2026-12-20 Loop）

- 复核席：质量门禁工程师（只读）+ 两个独立只读证伪席（各自自写探针，未复用实现方测试作为唯一证据）
- 复核对象：AIOMCP 集成 bundle（HEAD `08f2855`，基线 `cc112be`）＋ secretcli 修复 bundle（HEAD `41e8783`，基线 `d7fbf9c`）
- 时点：2026-12-20 11:43 – 11:55 CST（详见 `acceptance_02.md`）
- 三态口径：PASS / FAIL / UNVERIFIED。**UNVERIFIED 不折算为通过**，也不用于抵扣 FAIL。
- 操作边界：未改任何业务代码、未提交、未 push、未改 main/历史、未动 `gui/` 与 Swift/动画、未写归档。

---

## 0. 结论先行

| 问题 | 回答 |
|---|---|
| 9 条缺陷（A-1～A-6、S-3/S-4/S-6/S-7）是否都修好 | **是，行为面 9/9 PASS**（两席独立探针均在基线跑出红、在 HEAD 跑出绿） |
| S-1/S-2 是否回归 | **否，PASS** |
| Linux 面是否**全** PASS | **否**。功能面全绿，但合规面有 **2 项 minor FAIL**：S-3 的 §3.6「两列」未照做、`selftest.sh` 改动造成 1 条断言空转 |
| 是否存在 FAIL | **是，2 项 minor**（无 major） |
| macOS UNVERIFIED 是否使本轮不能称全 PASS | **是**。4 项 macOS 真机面仍 UNVERIFIED，本轮**不能称全 PASS** |

**总判定：非全 PASS。** Linux 行为面可放行，合规面需 2 项小错返工，macOS 面需真机复核。

---

## 1. 输入与基线核验 —— PASS

| 核验项 | 实测读数 | 判定 |
|---|---|---|
| AIOMCP bundle 完整性 | `git bundle verify` = 可以；含完整历史；仅 1 个引用 `08f2855 refs/heads/trae/agent-ba17578-be-closure-20261217` | PASS |
| AIOMCP sha256 | `c729a5d9314738749f95fb9ffeb74ff15a6eceb66eee1b1a59d14378f2c14dad`（`c729a5d9…4dad`，与任务一致） | PASS |
| AIOMCP HEAD / tree | `08f2855194b2a2a6cf5b8f153a2bb7a01e52739c` / tree `aa9eb5e196b9065c9424c8f168e4eb2d08a1c6e7` | PASS |
| AIOMCP 空仓 clone | 检出到本地分支 `review`（**非 detached HEAD**），`status --porcelain` = 0 行 | PASS |
| AIOMCP 基座 | `cc112be` 是 HEAD 祖先；`rev-list --left-right --count cc112be...HEAD` = `0 5`；5 个提交线性、`--merges` = 0 | PASS |
| secretcli bundle 完整性 | `git bundle verify` = 可以；2 个引用（HEAD 与分支，同一提交） | PASS |
| secretcli sha256 | `b8314c2ac183c73a7cf5d828f03546c49244f790af2aab0b919bd7b7d4000fed`（`b8314c2a…0fed`，一致） | PASS |
| secretcli HEAD / tree | `41e8783d458bf00a6bd58af5168b0c75d1a00fbd` / tree `272cebb72055ea80043bcefeb5814a328768492d` | PASS |
| secretcli 空仓 clone | 分支 `review`；`status` = 0 行；`d7fbf9c` 是父提交；`0 1`；无 merge | PASS |
| 无 amend/force/历史重写 | 两仓均线性、无 merge、基座仍在父链末端；AIOMCP 后 3 个提交 committer 时间同为 `11:38:51`，与 handoff 的 cherry-pick 顺序自洽（属重新落地，不是改写已发布历史） | PASS |
| 无 push / main 未动 | bundle 不含 `main` 引用；本地 main 仍为 spec §0.3 B2 记录的 `7241f34`；5 个修复提交均不在 main 上 | PASS（注：无网络，无法读远端 refs） |

---

## 2. 逐缺陷三态

### 2.1 AIOMCP A-1～A-6 —— 6/6 PASS

| ID | 缺陷 | 本席读数 | 第二席（自写探针，基线↔HEAD） | 判定 |
|---|---|---|---|---|
| A-1 | 停机原因被固定文案覆盖 | `stop(reason)` 三原因 → `job.state`/`_cancel_outcome` 同值；无参仍 `UPSTREAM_DOWN`；无参调用恰 4 处（4375/4400/4931/5690），带原因 3 处（4950/5046/5121）；`cancel_pool(` 仅定义 942 与 stop 内 2001 | 基线 `stop(reason)` 直接 TypeError、三入口各 2 次 cancel_pool 且 state 恒 `UPSTREAM_DOWN`；HEAD 各 1 次、原因直传 | **PASS** |
| A-2 | 取消窗口内原因被抹成 `cancelled` | 三种原因 `state_after_submit` 与 `_cancel_outcome` 均保留；显式撤单仍 `cancelled`/None | 基线三者全被抹成 `cancelled` | **PASS** |
| A-3 | hub 不可达无终帧 | 带 id 恰 1 帧 `id=7 -32000 "connection lost: hub unavailable"`；无 id 0 帧；非法 id 0 帧；`failed` 不登记 | 基线带 id 帧数 = 0 | **PASS** |
| A-4 | 同 id 重试被 `failed` 吞 | 重试：错误帧 1 + 结果帧 1；M1 反向：仅 1 帧且 stderr 有 dropped | 基线重试只有错误帧；M1 两版都 1 帧（回归守卫成立） | **PASS** |
| A-5 | ticket 可枚举 | 1000 次全 int/53 位内/无重复/相邻差 1 对数 0/跨度 8.99e15；连号扫 200 命中 0；`ticket_miss` 缺失探测 20→20 条，`_task_status` 0 条；`gui/AIOMCPManager.swift` diff 0 行，`let ticket: Int?`(199)、`fetchTaskResult(_ ticket: Int)`(4176) 仍在；`import secrets` 存在 | 基线 ticket=1..1000、连号对数 999、扫 200 命中 200、`ticket_miss` 0 条 | **PASS** |
| A-6 | POST-SSE 每请求泄漏 1 个写线程 | 20 请求后残留写线程 0，`transport.stop()` 后 0；`wait_empty()` 返 bool、`finally: events.close()` 与 do_GET 对称 | 基线 20 / 20，stop 后仍 20 | **PASS** |

### 2.2 secretcli S-1/S-2 不回归 + S-3/S-4/S-6/S-7 修复 —— 6/6 PASS

| ID | 读数（本席） | 第二席（自建 harness） | 判定 |
|---|---|---|---|
| S-1 | `rc_set_no_inject=0`、`launchctl_calls=0`、`registry_lines=0`；plain set 后 `setenv=1`、`registry_has_PUB_KEY=yes` | 一致（`--no-inject` 仍入库、不注入不登记） | **PASS** |
| S-2 | `rc_delete_unregistered=7`/`unsetenv=0`；`rc_delete_registered=0`/`unsetenv=1` | 一致 | **PASS** |
| S-3 | `unsetenv_calls_cross_service=0`（修前 1）、`registry_has_XSVC_KEY_after=yes`（修前 no）、`default_service_entry_still_present_rc=0`、`registry_files_after_two_sets=1` | 分区名 `.injected_keys.p.d4c084084eff` = `sha256("SVC\tKC")[:12]`；`--keychain` 变体另开分区；旧单文件只读兼容成立 | **PASS**（功能面）／见 §3.1 的格式 FAIL |
| S-4 | 锁层 `writer_finished_while_injector_paused=no`（修前 yes）；合并层 `lost_update=no`/`registry_lines=2`（修前 1）/`dup=1`/`unsetenv_CONC=0`（修前 1）；兜底 `unsetenv_calls_for_ghost=1`（修前 0）；`unsetenv_calls_unregistered=0` | 三层分开独立复现；外部持锁时注入器 `rc=12`、wrapper `set` rc=0 且未登记并告警；`.secretctl.lock` 不存在、`flock` 命中 0、450×0.1s | **PASS** |
| S-6 | `TOTAL=3 ADDED=3`，键 `A_B, A_B_77101aaa, C_3`；碰撞与「可清理」提示到 stderr，不自动删；不碰撞用例不变 | 正文归属正确（两键各存各自正文，无静默丢条） | **PASS** |
| S-7 | 默认 `PURGED=3`、`after_purge=MANUAL_NOTE`、stderr「非托管键 1 个」；`--all` → `PURGED=4`、清空且声明不可恢复；未知参数 rc=2 | 一致（含 `--all extra` 拒绝） | **PASS** |

> S-7 的 `PURGED` 口径与 S-6 耦合：S-6 修好后受管键为 3 条，故默认路径 `PURGED=3`（spec §3.8 已登记该耦合），读数自洽。

---

## 3. 两项偏差判定（本轮重点）

### 3.1 S-3 的 spec §3.6「保留 SVC KEY 两列」未照做 —— 判 **偏离规格** → FAIL（minor）

**事实**
- 实现：清单文件名为 `.injected_keys.p.<sha256("SVC\tKC")[:12]>`，**行格式仍是单列键名**；排障路径改为文档化反查
  `printf '%s\t%s' <SVC> <KC> | shasum -a 256 | cut -c1-12`（`secret_store.sh:42-58`）。
- 规格 §3.6 原文要求：「REG 按 SVC:KC 哈希分区（12 位十六进制），**保留 SVC KEY 两列便于排障**」。

**实测：规格自身矛盾，且两列会引入新缺陷**
1. spec 自带 harness `repro_v2/s_store.sh` 的 `reghas` 是 `grep -qxF KEY file`（**整行**匹配）。我实测：两列行 `svc\tKEY` 下 `rc=1`，单列 `rc=0`。即「两列」会让 §3.6 自己点名的验收项 `registry_has_XSVC_KEY_after=yes` 物理上不可能成立。
2. 第二席实测下游也不支持两列：把两列行塞进清单，注入器 `exists "svc\tKEY"` 返 rc=1，进而对垃圾变量名 `unsetenv "aisandbox-secrets.v2\tKEEPKEY"` 并丢弃该登记——即使库里确有该键。

**判定**：字面要求未执行 ⇒ **偏离规格，FAIL（minor）**。但责任在 spec：该条款与其验收 harness、与注入器合并层互斥，属**规格缺陷导致的偏离**，不是实现质量事故。功能面（跨服务隔离、单分区、旧格式兼容）全部达标。

**最小修法（说清改哪里）**
- **推荐：改规格文字**，不改实现、不改 harness。把 §3.6 的「保留 SVC KEY 两列」改为「单列键名 + `.injected_keys.p.<12hex>` + 反查命令」，并注明 `reghas` 口径为整行键名。理由：两列信息与文件名**完全冗余**，且实测会同时打红 harness 并写入垃圾变量名。
- 若坚持两列（不推荐）：**只改 harness 不够**，必须三处联动——① 改 harness（`reghas`/`regcount` 取末列）；② 改实现（`reg_add` 写两列、`reg_has`/`reg_del` 按末列比对、`inject_env.sh` 合并层与失效清理按列切分，并兼容旧单列文件）；③ 同步改 `selftest.sh`。仅改实现不改 harness → S-3 验收直接判红；仅改 harness 不改实现 → 仍不满足两列。
- 返工验收：若走「改规格」，需在 spec 上留痕并在下一轮复核中核对文字与实现一致；若走「两列」，须复跑本报告 §2.2 全部 S-3 读数 + `s_store.sh` + `selftest.sh`。

### 3.2 secretcli 改了既有 `selftest.sh` —— 必要性成立，但**局部弱化** → FAIL（minor）

**必要性（成立）**：把 `d7fbf9c` 的旧 `selftest.sh` 直接配 HEAD 注入器跑，实测 **PASS=42 FAIL=5**（清单=3、清单=2、清单=1、保留 K10、移出清单全红）。S-3 改清单路径后不改必红，属必然适配，不是「改测试凑绿」。

**未整体弱化**：断言条数 47 → 47，未删用例；分区名长度改错（16 位）仍会打红 5 条，说明通配没掩盖分区名错误。

**局部弱化（成立，我独立复现）**：第 11 条「移出清单」改为 `hasnt K6 "$(sfile)"`，而 K6 被预置进**旧清单** `.injected_keys`、注入器从不回写旧文件 ——
```
HOME 里预置 .injected_keys = K4,K6；pairs 只给 K4 + SKIPNL K6
运行后：rc=11、unsetenv K6 ✓
分区文件 = [K4]（永不含 K6）→ 断言恒真
旧清单     = [K4,K6]（K6 仍在）→ 该断言不再覆盖「移出清单」
```
即该断言**空转**；同时留下产品遗留项：旧清单里的失效键永驻，每轮登录都会再 `unsetenv` 一次。

**最小修法**
1. 测试侧：第 11 条改为对「旧清单 ∪ 分区文件」求并断言 `K6` 不在其中；
2. 产品侧（二选一，否则上条无法成立）：注入器失效清理时同步删除旧清单里的失效行（一次性迁移），或明确把「旧清单只读、永不清理」写进 S-3 遗留项并在测试里删掉该断言。
3. 返工验收：`selftest.sh` 全绿 **且** 新断言在「K6 仍留在旧清单」时能打红。

**附带发现（不计红，登记为风险）**
- `reg_other_owner` 只扫 `.injected_keys.p.*`，**不含旧清单**。第二席实测：仅旧清单登记的键被别家服务 `delete` → 走兜底 `unsetenv=1`，S-3 的跨服务保护对升级遗留登记不生效。
- 锁超时（45s）时 wrapper `set` 仍回 rc=0，仅 stderr 告警、登记未更新；依赖后续 delete 兜底自愈（设计选择，非缺陷）。
- 注入器只认默认 service/keychain（无 keychain 维度），`--keychain` 分区登记的键不会被登录注入清理（既有行为，S-3 未改变）。

---

## 4. 边界核验 —— PASS

| 边界 | 实测 | 判定 |
|---|---|---|
| `gui/`、`build_gui.sh`、`*.swift` | 两仓 diff 命中数均为 **0** | PASS |
| AIOMCP 改动面 | 仅 `server.py`、`shim.py`、`http_transport.py` + `tests/` 4 个**新增**文件；越界文件 0 | PASS |
| secretcli 改动面 | `secret_store.sh`、`inject_env.sh`、`memory_inject.py` + `tests/` 2 个新增 + **`selftest.sh`（既有测试，已单独判定，见 §3.2）** | PASS（附 §3.2 FAIL） |
| 未 push / 未改 main / 未改历史 / 未写归档 | 见 §1 | PASS |
| 密钥/PII | 真实凭据 0；结果只报 `chars=83` 与命中数；键名均为测试构造名；未发现 PII | PASS |

---

## 5. UNVERIFIED（4 项，不得写成 PASS）

| 项 | 不能在本环境判定的原因 | 真机验证方式 | 三态 |
|---|---|---|---|
| macOS `sh`（bash 3.2）here-doc 临时件形态（`inject_env.sh` here-doc） | Linux `/bin/sh`=dash 走 pipe 实现，观测不到 macOS temp-file 语义 | macOS 真机 `dtruss`/`fs_usage` 看 `/tmp/sh-thd.*` 创建与删除时机 | **UNVERIFIED** |
| macOS 钥匙串（Security.framework）与 `secretctl` 真实读写 | Linux 无 Security.framework，全程用假后端 | macOS 真机跑 `set/get/delete/exists` 与 `--keychain` 分区 | **UNVERIFIED** |
| macOS launchd 注入（`launchctl setenv/unsetenv`） | 本环境用假 launchctl 记账 | macOS 真机验证登录注入后 `launchctl getenv` 与清理 | **UNVERIFIED** |
| S-4 `mkdir` 锁在 macOS 真机可用性 | 逻辑在 Linux 实测闭合（POSIX `mkdir` 原子性、450×0.1s=45s），macOS 未跑 | 真机复跑 `s_store.sh` 第 5 段与 `test_registry_partition.sh` 第 3 段 | **UNVERIFIED** |

> 第二席补充的 macOS 未验项同列于此：`launchctl kickstart` 重连路径、`SO_SNDTIMEO` 写超时真机表现、Swift 侧 `NSNumber` 对 53 位 ticket 的运行时解析（本轮对 GUI 只证「diff 0 行」，未证运行语义）。

---

## 6. 测试与回归读数（本人复跑，非引用 handoff 日志）

| 读数 | 基线 | 集成 HEAD | 判定 |
|---|---|---|---|
| AIOMCP 全量 | 186 用例 / 3 红 / 2 skip | 209 用例 / **同 3 红** / 2 skip | PASS（无新增红） |
| 3 条红的性质 | `peer_pid` 用 macOS `getsockopt(0,0x002)`（server.py:5327-5333）→ Linux 恒 None（2 条）；`shutil.which("github-mcp-server")` 依赖真机已装的本地 bin（1 条） | 同 | **非代码缺陷**，属 macOS/环境语义 |
| AIOMCP 新增用例 | — | `test_fix_*.py` 23 条 OK，两次复跑一致（13.1s） | PASS |
| `e2e_lifecycle_audit.py` | `PASS: uid audit, stop/start, tool call after resume` | 同 | PASS |
| secretcli 三套件 | — | `selftest.sh` 47/47、`test_registry_partition.sh` 33/33、`test_memory_inject.py` 8/8 | PASS（第 11 条覆盖问题见 §3.2） |

---

## 7. 返工清单（2 项，均 minor，无 major）

| # | 条目 | 级别 | 最小修法 | 复验口径 |
|---|---|---|---|---|
| R1 | S-3 未按 §3.6 保留「SVC KEY 两列」 | minor | **改规格文字**（推荐，见 §3.1）；若坚持两列则 harness+实现+selftest 三处联动 | spec 条款与实现一致并留痕；或两列落地后 §2.2 全部 S-3 读数 + `s_store.sh` + `selftest.sh` 复绿 |
| R2 | `selftest.sh` 第 11 条断言空转（旧清单失效键不被清理） | minor | 断言改为「旧清单 ∪ 分区」求并；产品侧补旧清单失效行迁移/清理，或显式登记为遗留项并删断言 | `selftest.sh` 全绿且该断言在「K6 仍在旧清单」时能打红 |

**不需要返工但必须带走的遗留项**：旧清单（`.injected_keys`）永不清理 → 失效键每轮登录重复 `unsetenv`；`reg_other_owner` 不覆盖旧清单 → 跨服务保护对遗留登记不生效；`ticket_miss` 对未携带 ticket 的调用（`tk=0`）也会记一条噪声（server.py:3660）；`TASKS[tk]` 无碰撞检查（53 位随机下概率 ~5.5e-11）。

---

## 8. 最终判定

1. **逐条三态**：A-1～A-6 **PASS ×6**；S-1/S-2 **PASS ×2**（不回归）；S-3/S-4/S-6/S-7 **PASS ×4**（行为面）；另有 **FAIL(minor) ×2**（§3.1 格式偏离、§3.2 测试空转）；**UNVERIFIED ×4**（macOS）。
2. **Linux 面是否全 PASS**：**否**。9 条缺陷行为面与 2 条不回归项全绿，但合规面 2 项 minor FAIL 未闭环。
3. **是否存在 FAIL**：**是**，2 项，均为 minor，无 major，均不影响已修复的缺陷行为。
4. **macOS UNVERIFIED 是否使本轮不能称全 PASS**：**是**。here-doc 形态、钥匙串、launchd、`mkdir` 锁真机可用性四项仍未验，**本轮不能称全 PASS**，UNVERIFIED 不折算通过。

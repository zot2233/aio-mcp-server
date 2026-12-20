# 非 GUI 缺陷修复 · 定稿交接（2026-12-20 Loop）

| 项 | 值 |
|---|---|
| 文档性质 | **定稿交接文档**（只写文档；未改代码、未提交、未 push、未删任何远端分支） |
| 定稿标识 | **`AIOMCP-20261220-08f2855`** ／ **`secretcli-20261220-fe57433`** |
| 生成时间 | 2026-12-20（Asia/Shanghai） |
| 交接席 | 文档交接工程师（只读汇总；仅对可离线执行项做必要复算，不评价实现质量） |
| 三态口径 | 仅 PASS / FAIL / UNVERIFIED；**UNVERIFIED 不折算为通过**，也不用于抵扣 FAIL |
| 依据 | 决策、锁定、spec v1/v2/R1、spec 终审 v1/v2、四份修复 bundle、最终复核、验收 01/02、巡检 01/02（逐件 sha256 见 `artifact_index.md`） |
| 伴生文档 | `verdict_ledger.md`（逐条台账）、`unresolved.md`（未决项）、`artifact_index.md`（产物索引）、`SHA256SUMS`（本目录自校验） |

---

## 0. 结论先行

| 问题 | 回答 |
|---|---|
| 本轮修的是什么 | 非 GUI 面 9 条缺陷：AIOMCP `A-1～A-6`、secretcli `S-3/S-4/S-6/S-7`；另含 secretcli `S-1/S-2` 不回归 |
| 逐条是否修好 | **12/12 PASS**（A-1～A-6 ×6；S-1/S-2 不回归 ×2；S-3/S-4/S-6/S-7 ×4） |
| 返工项是否闭环 | **R1 PASS、R2 PASS**（R1＝S-3 规格改「单列 + 反查」；R2＝`selftest.sh` 第 11 条改「旧清单 ∪ 分区」求并 + 旧清单迁移/清理） |
| 是否还有 FAIL | **FAIL = 0**。最终复核阶段的 2 项 `FAIL(minor)`（S-3 两列格式偏离、selftest 第 11 条空转）已分别由 R1、R2 关闭 |
| 是否可称「全 PASS」 | **否**。**Linux 面全 PASS；整体不能称全 PASS**，唯一卡点是 4 项 macOS 真机面 **UNVERIFIED** |
| UNVERIFIED 数量 | **4**（macOS here-doc 临时件、钥匙串/Security.framework、launchd 注入、`mkdir` 锁真机可用性） |
| 返工轮次 | **主修复 1 轮 + R1/R2 轻量返修 1 轮 = 2 轮**，未超 3 轮上限 |
| 是否越界 | 本地：未 push 源码、未改 main/历史、GUI/Swift/动画 **0 改动**、未删远端分支。**1 项边界偏差**：远端新增分支 `trae/agent-5c5cd6c12cac454c` @ `0278cac`（仅 `integration-out/` 产物），按 **D-4** 保留、只记录不删 |

---

## 1. 定稿标识与锁定对象

| 仓库 | 基线 | 交付线 HEAD | 定稿标识 | 关键读数 |
|---|---|---|---|---|
| aio-mcp-server | `cc112be`（tree `31c45e1d…`） | **`08f2855`**（tree `aa9eb5e1…`） | `AIOMCP-20261220-08f2855` | `cc112be..08f2855` = 5 提交、0 merge；7 文件 +729/−17；`gui/`、`build_gui.sh`、`*.swift` 命中 **0** |
| secretcli | `d7fbf9c` | 主修复 `41e8783` → R2 后 **`fe57433`** | `secretcli-20261220-fe57433` | `d7fbf9c..fe57433` = 2 提交、0 merge；R2 增量 `41e8783..fe57433` = 2 文件 +59/−5（`inject_env.sh` 21/4、`selftest.sh` 38/1） |

交付线口径（**D-3**）：AIOMCP 唯一交付线为集成 `08f2855`；传输线 `9bc8219` 仅作过程证据，**不作为交付物**（两套提交对象不同，patch 同名不同哈希）。

复核环境：Linux 沙箱（`/bin/sh`=dash、`shasum`/`sha256sum` 可用）；macOS 面本轮无真机，见 §5。

---

## 2. 范围

**在范围内**（全部完成）

1. AIOMCP 后端与传输：`server.py`、`shim.py`、`http_transport.py` + `tests/` 4 个新增测试文件。
2. secretcli 凭据链路：`secret_store.sh`、`inject_env.sh`、`memory_inject.py` + `tests/` 2 个新增 + `selftest.sh`（既有测试，R2 后重写第 11 条）。
3. 规格侧：`defect_spec_v2.md` → `defect_spec_v2_r1.md`（仅 §3.6 与两处一行同步）。

**不在范围内**（本轮明确未做）

- `gui/`、`build_gui.sh`、任何 `*.swift` 与动画：**0 改动**（两仓 diff 命中均为 0）。
- `main` 分支与历史：未改；未 amend / 未 force / 未 rebase 已发布历史。
- 远端分支：未删除任何一个；**D-4 的分支按用户决定保留**。
- 归档库、归档台账、`archive_patrol_approved.txt`、归档/巡检脚本：未写、未改。
- 「 2」副本：未动。

---

## 3. 逐条结果（摘要）

完整证据路径与读数见 `verdict_ledger.md`；此处只给三态与一句话依据。

| ID | 缺陷（一句） | 三态 | 依据（摘要） |
|---|---|---|---|
| A-1 | 停机原因被固定文案覆盖 | **PASS** | 三原因直传 `job.state`/`_cancel_outcome`；无参仍 `UPSTREAM_DOWN`；三入口重复 `cancel_pool` 已删 |
| A-2 | 取消窗口内原因被抹成 `cancelled` | **PASS** | 三原因在 reserve→submit 窗口保留；显式撤单仍 `cancelled` |
| A-3 | hub 不可达无终帧 | **PASS** | 带 id 恰 1 帧 `-32000 "connection lost: hub unavailable"`；无 id/非法 id 0 帧；不登记 `failed` |
| A-4 | 同 id 重试被 `failed` 吞 | **PASS** | 重试得 1 错误帧 + 1 结果帧；同连接迟到帧仍丢弃（单终态守卫不回归） |
| A-5 | ticket 可枚举 | **PASS** | `secrets.randbelow(2^53-1)+1`；1000 次无重复、连号扫 200 命中 0；`ticket_miss` 审计 20→20；GUI 签名 diff 0 |
| A-6 | POST-SSE 每请求泄漏 1 个写线程 | **PASS** | 20 请求残留写线程 0；`transport.stop()` 后 0；`finally: events.close()` 与 `do_GET` 对称 |
| S-1 | `--no-inject` 不回归 | **PASS** | `setenv=0`、`launchctl_calls=0`、`registry_lines=0`；plain set 后 `setenv=1` 且登记 |
| S-2 | delete 只清本工具登记 | **PASS** | 未登记 rc=7/`unsetenv=0`；已登记 rc=0/`unsetenv=1` |
| S-3 | 登记表未按 service/keychain 分区 | **PASS** | 分区名 `.injected_keys.p.d4c084084eff`；跨服务 `unsetenv=0`；`registry_files_after_two_sets=1`；旧单列只读兼容 |
| S-4 | 注入与写登记并发丢更新/死锁 | **PASS** | 持锁期 writer 未完成；`lost_update=no`、`registry_lines=2`、`dup=1`；兜底 `unsetenv=1`；`flock` 调用 0（用 `mkdir` 锁） |
| S-6 | 记忆键碰撞静默丢条 | **PASS** | `TOTAL=3 ADDED=3`；碰撞改名并可清理提示到 stderr、**不自动删** |
| S-7 | purge 范围不可控 | **PASS** | 默认 `PURGED=3` 且保留 `MANUAL_NOTE`；`--all` → `PURGED=4` 并声明不可恢复；未知参数 rc=2 |
| R1 | S-3 规格「两列」未照做 | **PASS** | 规格 §3.6 改为「单列键名 + `.injected_keys.p.<12hex>` + 反查命令」，与 `41e8783` 实现一致；v2 原文留痕（`3e641d61…9d6b` 未变） |
| R2 | `selftest.sh` 第 11 条断言空转 | **PASS** | 第 11 条改为「旧清单 ∪ 分区」求并 + 新增第 12 条迁移/清理；`selftest.sh` 断言 47 → **54**，本席在 `fe57433` 复跑 **54/54 PASS** |

测试读数（逐行标注来源；「本席复跑」＝交接席在定稿 HEAD 上独立执行）

| 套件 | 基线 | 定稿 HEAD | 来源 | 判定 |
|---|---|---|---|---|
| AIOMCP 全量 | 186 用例 / 3 红 / 2 skip | 209 用例 / **同 3 红** / 2 skip | 复核席复跑 | PASS（失败集 `NO_DIFF`） |
| AIOMCP 新增用例 | — | 23 条，两跑一致 | 复核席复跑 | PASS |
| secretcli `selftest.sh` | 旧脚本 47 条（配新注入器 42/5 红） | **54/54** | **本席复跑**（`fe57433`） | PASS |
| `test_registry_partition.sh` | — | 33/33 | 复核席复跑 + 实施席 `test.log` | PASS |
| `test_memory_inject.py` | — | 8/8 | 复核席复跑 + 实施席 `test.log` | PASS |

> 3 条红的性质：`peer_pid` 依赖 macOS `getsockopt(0,0x002)`（Linux 恒 `None`）×2；`shutil.which("github-mcp-server")` 依赖真机已装 bin ×1。属 macOS/环境语义，**不判代码缺陷**，但也不因此把 macOS 面写成 PASS。

---

## 4. 边界与决策（必须随文档带走）

| ID | 事项 | 处置 |
|---|---|---|
| **D-4** | 远端分支 `trae/agent-5c5cd6c12cac454c` @ `0278cac`（2026-12-20 11:41:17 CST，作者 `traeagent`）**确实被推送**；内容仅 `integration-out/`（集成 bundle + 5 份 patch + 清单），与共享盘集成产物逐字节相同；未改源码/`main`/GUI | **保留、只记录不删**（用户决定）。记为本轮「不 push」口径的**边界偏差**，不作为违规追责项 |
| **D-1** | AIOMCP `main` 已由 `0653c3d` 前进到 `7241f34`（28 提交，fast-forward，作者 `zot`，GUI 液态玻璃单文件） | **暂按用户本人推送记录**；本轮基线仍为 `cc112be`，判定不受影响；`7241f34` 已含 `cc112be`，5 个修复提交均不在 `main` |
| **D-2** | MCP 后端 bundle 与集成 bundle **未包含 `HEAD` 引用**：空仓 `git clone` 后无 HEAD、工作区为空，须显式 `git checkout <branch>` 才得到交付 tip | **不影响结论**（内容完整、`git bundle verify` 通过）；交接时须注明该 checkout 步骤 |
| **D-3** | 同一 A-3/A-4/A-6 存在两条提交线：传输 `e578a40/25c6cec/9bc8219`、集成 `d7fc7ce/a10056d/08f2855`，同名 patch 哈希不同 | 以**集成 `08f2855` 为唯一交付线**；传输线 `9bc8219` 标注 **superseded（过程证据）** |

本轮**未执行**的动作（边界声明）

- 未 push 任何源码；未删除、未移动任何远端分支；未改 `main`；未改任何历史（无 amend/force/rebase）。
- 未改 `gui/`、`build_gui.sh`、`*.swift`、动画代码（0 改动）。
- 未写归档库/台账/`archive_patrol_approved.txt`；未动「 2」副本。
- 本交接文档自身：只新增本目录 5 个文件，未覆盖任何他席产物。

---

## 5. 未决项

**未决项共 11 项**（U-1～U-11），**证据缺口 2 项**（E-1/E-2）。明细见 `unresolved.md`，此处只列标题：

| 类 | 编号 | 标题 | 阻塞性 |
|---|---|---|---|
| macOS 真机（4） | U-1 | macOS `sh`(bash 3.2) here-doc 临时件形态 | 阻塞「全 PASS」 |
| | U-2 | 钥匙串 / Security.framework 真实读写 | 阻塞「全 PASS」 |
| | U-3 | launchd 注入（`launchctl setenv/unsetenv`） | 阻塞「全 PASS」 |
| | U-4 | `mkdir` 锁 macOS 真机可用性 | 阻塞「全 PASS」 |
| 基线/远端（2） | U-5 | secretcli 远端 `03b7c42` 的 3 提交待核（`0d29b8e`/`fbaee45`/`03b7c42`；未触碰审查面三文件） | 不阻塞 |
| | U-6 | AIOMCP `main 7241f34` 领先 `cc112be` 24 提交，待确认归属（同 D-1） | 不阻塞 |
| 观察项（1） | U-7 | O-1/O-2（父任务口径；共享盘无同名条目，候选映射见 `unresolved.md`） | 不阻塞 |
| 决策项（4） | U-8 | D-4 远端分支保留与后续移除计划 | 不阻塞 |
| | U-9 | D-1 `main` 漂移与比对基线切换（`0653c3d`→`7241f34`） | 不阻塞 |
| | U-10 | D-2 bundle 补 `HEAD` 后重打 | 不阻塞 |
| | U-11 | D-3 传输线标注 superseded 的落库形式 | 不阻塞 |
| 证据缺口（2） | E-1 | `loop-20261219-final-review-r2/final_review_r2.md` 在共享盘**未找到** | 影响 R1/R2 签认的可追溯性 |
| | E-2 | `acceptance_03.md` 在共享盘**未找到** | 同上 |

> 对 E-1/E-2 的处理：R1 的闭环依据已由 `spec_v2_r1_addendum.md` §6 自证 + `defect_spec_v2_r1.md` 文本独立核对；R2 已由本席在 `fe57433` 上独立复跑 `selftest.sh`（54/54）+ `diffstat` 复核。**R2 的独立复核报告缺失不影响行为面读数，但「谁签认」这一点不可由本席代签**，故列为证据缺口而非 PASS。

---

## 6. 产物索引

34 件输入证据的绝对路径、字节、sha256、所属阶段见 `artifact_index.md`（另有 2 件缺失，已在该文件 §8 与本文 §5 登记）；本目录 5 个文件的哈希见 `SHA256SUMS`。校验方法：

```bash
cd /trae/shared/agv2_206064b9b47be927586641e6665fbaf1b19cb004/loop-20261219-handoff
sha256sum -c SHA256SUMS        # 期望 4/4 OK
```

（`SHA256SUMS` 覆盖 4 份文档；它自身不含自身哈希，属常规做法。）

---

## 7. 下一步

**P0 · 解锁「全 PASS」的唯一路径（macOS 真机，一次跑完 4 项）**

1. `dtruss`/`fs_usage` 观察 `inject_env.sh` here-doc 的 `/tmp/sh-thd.*` 创建与删除时机（U-1）。
2. `secretctl set/get/delete/exists` 与 `--keychain` 分区真实读写（U-2）。
3. 登录注入后 `launchctl getenv` 与清理（U-3）。
4. 复跑 `s_store.sh` 第 5 段与 `test_registry_partition.sh` 第 3 段，确认 `mkdir` 锁（U-4）。

四项全绿后，可把定稿标识升级为「全 PASS」；任一项红，按新缺陷另开一轮。

**P1 · 基线/远端核对（不阻塞交付）**

5. 用只读 `ls-remote` + `compare` 核对 secretcli `03b7c42` 三提交与本 spec 审查面文件无交集（U-5）。
6. 确认 `main 7241f34` 归属；确认后将巡检/比对基线切到 `7241f34`（U-6/U-9）。
7. 若需空仓一键检出，重打两份 bundle 时补 `HEAD`（U-10）。

**P2 · 口径收尾**

8. 传输线 `9bc8219` 在文档层标注 superseded（U-11）。
9. O-1/O-2 编号与内容由父任务确认（U-7）。
10. `integration-out/` 远端副本的保留/移除计划（U-8）；按职责**本席不执行任何远端删除**。
11. 补齐 R2 复核报告与 `acceptance_03.md` 落盘（E-1/E-2），或在台账中显式声明「不补、以本定稿为准」。

---

## 8. 交接回执

| 项 | 值 |
|---|---|
| 定稿标识 | `AIOMCP-20261220-08f2855` ／ `secretcli-20261220-fe57433` |
| 最终三态 | 逐条 **PASS 12 + R1/R2 PASS 2**；**FAIL 0**；**UNVERIFIED 4**（macOS） |
| 整体判定 | **Linux 面全 PASS；整体不能称全 PASS**（卡点＝4 项 macOS UNVERIFIED） |
| 未决项 | **11 项**（U-1～U-11）+ **证据缺口 2 项**（E-1/E-2） |
| 本席未做 | 未改代码、未提交、未 push、未删远端分支、未改 main/历史、未动 GUI、未写归档 |
| 失败/异常 | 无。仅两处输入路径缺失（E-1/E-2），已在文档内显式登记，未以「通过」掩盖 |
| PII/密钥 | 仅报计数与掩码（真实凭据 0；测试值只报 `chars=83`、命中数；键名均为测试构造名）。未读取、未打印任何密钥正文 |

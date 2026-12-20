# 未决项清单（2026-12-20 Loop 定稿）

- 定稿标识：`AIOMCP-20261220-08f2855` ／ `secretcli-20261220-fe57433`
- 计数：**未决项 11 项（U-1～U-11）** + **证据缺口 2 项（E-1/E-2）**
- 阻塞性定义：**阻塞「全 PASS」**＝在解决前整体不得称全 PASS；**不阻塞**＝不影响本轮缺陷判定与交付线可用性
- 三态：UNVERIFIED 项一律保持 UNVERIFIED，**不得改写为 PASS**

---

## 1. macOS 真机 UNVERIFIED（4 项，阻塞「全 PASS」）

四项同源：本轮全部验证在 Linux 沙箱完成（`/bin/sh`=dash、假钥匙串、假 `launchctl`），macOS 语义未被覆盖。**这是本轮唯一卡点**。

### U-1 macOS `sh`(bash 3.2) here-doc 临时件形态

| 项 | 内容 |
|---|---|
| 对象 | `tools/env-inject/inject_env.sh` 的 here-doc 用法（读清单） |
| 为何不能判 | Linux `/bin/sh`=dash 走 pipe 实现，观测不到 macOS `sh` 落 `/tmp/sh-thd.*` 临时文件的语义（创建时机、权限、退出即删） |
| 潜在风险 | 若 macOS 把 here-doc 落盘且清理时机不同，注入器在「清单不可读/被替换」路径上的行为可能与 Linux 不一致 |
| 真机验证 | `sudo dtruss -f -e trace=open,unlink sh tools/env-inject/inject_env.sh …` 或 `fs_usage -w -f filesys` 观察 `/tmp/sh-thd.*` |
| 通过判据 | 临时件按预期创建并在退出后删除；注入器 rc 与清单读数与 Linux 一致 |
| 阻塞性 | **阻塞「全 PASS」** |
| 证据 | `final_review.md` §5；`acceptance_02.md` §5 |

### U-2 钥匙串 / Security.framework 真实读写

| 项 | 内容 |
|---|---|
| 对象 | `secretctl`（`tools/secrets-editor/secretctl.swift`）与 `secret_store.sh` 的钥匙串后端 |
| 为何不能判 | Linux 无 Security.framework，全程使用 `fake_secretctl.py` 假后端；真实 `security` 语义（访问控制、`--keychain` 分区、OSStatus 码）未验 |
| 潜在风险 | 真实 OSStatus 码与假后端映射不同，可能触发未覆盖的 `rc=6` 路径 |
| 真机验证 | 真机跑 `set/get/delete/exists` 四命令 × 默认库与 `--keychain` 分区；核对 rc 与 OSStatus 透出 |
| 通过判据 | 四命令 rc 与 Linux 假后端一致；`--keychain` 分区登记独立；无明文落盘 |
| 阻塞性 | **阻塞「全 PASS」** |
| 证据 | 同上 |

### U-3 launchd 注入（`launchctl setenv/unsetenv`）

| 项 | 内容 |
|---|---|
| 对象 | `inject_env.sh` 的登录注入与失效清理 |
| 为何不能判 | 本环境用假 `launchctl` 记账（`launchctl_calls=0` 一类读数均来自假后端） |
| 潜在风险 | 真机 `launchctl setenv` 对 GUI 会话可见性、`kickstart` 重连路径未验 |
| 真机验证 | 真机登录后 `launchctl getenv <KEY>`；`delete` 后再 `getenv` 应为空；`launchctl kickstart` 重连路径 |
| 通过判据 | 注入后 `getenv` 有值、清理后为空；`kickstart` 后环境仍一致 |
| 阻塞性 | **阻塞「全 PASS」** |
| 证据 | 同上；第二席补充项「`launchctl kickstart` 重连路径」同列此项 |

### U-4 `mkdir` 锁 macOS 真机可用性

| 项 | 内容 |
|---|---|
| 对象 | S-4 的 `.injected_keys.lock.d` 锁（`mkdir` 自旋 450×0.1s=45s，`flock` 调用 0） |
| 为何不能判 | 逻辑在 Linux 闭合（POSIX `mkdir` 原子性成立、超时 45s 实测），但 macOS 上 `mkdir` 原子性/网络卷/NFS 场景未跑 |
| 潜在风险 | 若 macOS 上 45s 自旋期间 `set` 仍回 rc=0 且仅告警（设计选择），高并发下可能出现「未登记但用户以为成功」 |
| 真机验证 | 真机复跑 `s_store.sh` 第 5 段、`tests/test_registry_partition.sh` 第 3 段；并发压测观察锁残留 |
| 通过判据 | 无锁残留、无丢更新、`rc=12` 语义与 Linux 一致 |
| 阻塞性 | **阻塞「全 PASS」** |
| 证据 | 同上 |

> 结论口径：**这 4 项不解决，本轮整体只能表述为「Linux 面全 PASS」，不得表述为「全 PASS」**。

---

## 2. 基线 / 远端待核（2 项，不阻塞）

### U-5 secretcli 远端 `03b7c42` 的 3 个提交待核

| 项 | 内容 |
|---|---|
| 事实 | 远端分支 `trae/agent-1e1b803160daab33` tip 已到 `03b7c42828f4c57a7643a3c71145e2e1ed136bd6`，`d7fbf9c..03b7c42` = **3**（`behind` 0）。三提交：`0d29b8e` v2.75.0、`fbaee45` v2.75.1（开屏/锁定页）、`03b7c42` merge(dockless-lsuielement)（12-18 三仓全分支合并） |
| 影响面 | `git diff --stat d7fbf9c 03b7c42` **仅 3 个文件**：`README.md`、`tools/secrets-editor/SecretManager.swift`、`tools/secrets-editor/build_secretmgr.sh`；**未触碰** `secret_store.sh` / `inject_env.sh` / `memory_inject.py` |
| 本轮处置 | 用户已定「B：本轮不切换基线」，故未纳入；不影响 S-1/S-2/S-3/S-4/S-6/S-7 判定 |
| 待核 | 下轮若把基线切到 `03b7c42`：① 按双端点方法重跑行号与 `status`；② 先确认「零 GUI/Swift 改动」口径是否被这 3 提交打破（含 `SecretManager.swift`） |
| 阻塞性 | 不阻塞 |
| 证据 | `defect_spec_v2_r1.md` §0.3 B1；`spec_review_v2.md`（实测 `rev-list --count`=3）；`patrol_01.md` §P-3；`acceptance_01.md` |

### U-6 AIOMCP `main 7241f34` 领先待核

| 项 | 内容 |
|---|---|
| 事实 | `main` 由 `0653c3d` → `7241f34`（28 提交，fast-forward，作者/提交者 `zot`，提交信息「fix(gui): 用单块液态玻璃滑块消除侧栏 MCP 选中切换卡顿」，1 文件）。`compare cc112be...7241f34` = ahead 24 / behind 0 |
| 本轮处置 | 暂按用户本人推送记录（D-1）；基线仍 `cc112be`，判定不受影响；5 个修复提交均不在 `main` |
| 待核 | ① 归属确认（GitHub Activity/Audit 或用户确认）；② 确认后把巡检/比对基线切到 `7241f34` |
| 阻塞性 | 不阻塞 |
| 证据 | `decisions.md` D-1；`patrol_02.md` §3.1；`acceptance_02.md` §3（本地 main 仍 `7241f34`） |

---

## 3. 观察项（1 项，不阻塞）

### U-7 O-1 / O-2

| 项 | 内容 |
|---|---|
| 事实 | 父任务把「O-1/O-2」列入未决项，但**本轮共享盘全部产物中没有以 `O-1`/`O-2` 编号的条目**（对 `loop-20261219-*` 各目录执行 `grep -rn "O-"`，0 命中） |
| 候选映射（需父任务确认） | 最接近的是 `final_review.md` §7「不需要返工但必须带走的遗留项」中的前两条：<br>· **候选 O-1**：旧清单 `.injected_keys` 永不清理 → 失效键每轮登录重复 `unsetenv`；<br>· **候选 O-2**：`reg_other_owner` 只扫 `.injected_keys.p.*`、不覆盖旧清单 → S-3 的跨服务保护对升级遗留登记不生效 |
| 另两条同源遗留（未编号，一并带走） | · `ticket_miss` 对未携带 ticket 的调用（`tk=0`）记一条噪声（`server.py:3660`）；<br>· `TASKS[tk]` 无碰撞检查（53 位随机，概率 ~5.5e-11） |
| 本轮处置 | **不擅自给编号下结论**：按候选映射登记，等父任务确认编号对应关系后再并入下轮派工 |
| 阻塞性 | 不阻塞 |
| 证据 | `final_review.md` §7；本席全盘 grep（0 命中已记入本文件） |

---

## 4. 决策项（4 项，不阻塞）

### U-8 D-4：远端分支 `trae/agent-5c5cd6c12cac454c` @ `0278cac`

| 项 | 内容 |
|---|---|
| 事实 | 2026-12-20 11:41:17 CST，账号 `traeagent` 新建该分支；内容仅 `integration-out/`（集成 bundle + 5 份 patch + `commit_list.txt`/`diffstat.txt`/`test.log`/`SHA256SUMS`），与共享盘集成产物**逐字节相同**；`compare 7241f34...0278cac` = ahead 1 / behind 0；**未改 `main`、未改源码、未改 GUI** |
| 用户决定 | **保留、不删除，只记录**；记为本轮「不 push」口径的**边界偏差** |
| 遗留待定 | `integration-out/` 远端副本的保留期/移除计划；推送主体归属（账号 `traeagent`，非 `zot`） |
| 本席动作 | **不执行任何远端删除**；仅在文档记录 |
| 阻塞性 | 不阻塞 |
| 证据 | `decisions.md` D-4；`patrol_02.md` §3.3、§6 D-4 |

### U-9 D-1：`main` 漂移与比对基线切换

见 U-6。决策待办：是否把后续巡检/交付比对的 `main` 基线由 `0653c3d` 改为 `7241f34` 并写入 loop 记录。

### U-10 D-2：MCP 后端 bundle 与集成 bundle 缺 `HEAD`

| 项 | 内容 |
|---|---|
| 事实 | 两份 bundle 只带分支引用，`git clone` 后无 HEAD、工作区为空（实测：`refs/remotes/origin/trae/agent-ba17578-be-closure-20261217 08f2855`，`git log` 报「当前分支 master 尚无提交」）；须显式 `git checkout <branch>` |
| 影响 | **不影响结论**（`git bundle verify` 通过、内容完整、diff 与测试均可复现）；只影响「空仓一键检出」的交接体验 |
| 建议 | 重打时用 `git bundle create x.bundle HEAD trae/agent-ba17578-be-closure-20261217`（补 HEAD，内容不变）。传输线 bundle 已含 HEAD，可作参照 |
| 交接注意 | 任何接手方必须先 `git checkout` 再判 HEAD，否则会误报「空仓」 |
| 证据 | `patrol_02.md` §1.3、§6 D-2；`acceptance_02.md` §3；本席复现（`/tmp/hv/ai1`） |

### U-11 D-3：传输线 `9bc8219` 的 superseded 落库形式

| 项 | 内容 |
|---|---|
| 事实 | A-3/A-4/A-6 存在两条提交线：传输 `e578a40`/`25c6cec`/`9bc8219` ∩ 集成 `d7fc7ce`/`a10056d`/`08f2855`；同名 patch 哈希不同（如 `0001`：`b7318743…` vs `157ae408…`） |
| 已定 | AIOMCP 唯一交付线＝集成 `08f2855`；传输线仅作过程证据 |
| 待定 | superseded 的落库形式：在文档标注？在 bundle 目录放 `SUPERSEDED` 标记？是否重打一份只留集成线？ |
| 阻塞性 | 不阻塞 |
| 证据 | `decisions.md` D-3；`patrol_02.md` §4.1、§4.3、§6 D-3 |

---

## 5. 证据缺口（2 项）

> 这两项不是「缺陷未决」，而是**交接链上的文件缺失**。列在此处是为了让接手方能判断「哪些结论是自证、哪些还缺一手签认」。

### E-1 `loop-20261219-final-review-r2/final_review_r2.md` 未找到

| 项 | 内容 |
|---|---|
| 现象 | 父任务给的路径 `/trae/shared/agv2_a040becc38a96342396ab1edd9d114a1adfbd6a3/loop-20261219-final-review-r2/final_review_r2.md` **不存在**；对该 Agent 目录执行 `ls`，只有 `loop-20261219-final-review`、`loop-20261219-spec-review`、`loop-20261219-spec-review-v2` 三个 loop 子目录；全盘 `find /trae/shared -name final_review_r2.md` = 0 命中 |
| 影响 | R1/R2 的**独立签认**缺失。R1 仍可由 `spec_v2_r1_addendum.md` §6 自证 + 本席文本核对；R2 由本席在 `fe57433` 独立复跑（54/54）支撑。因此**行为面读数不受影响，但「谁签认 R2」不可由本席代签** |
| 处置建议 | ① 复核席补落盘；或 ② 在台账显式声明「R2 以本定稿的复跑读数为准、不再另出复核报告」 |
| 阻塞性 | 不阻塞交付线，影响可追溯性 |

### E-2 `acceptance_03.md` 未找到

| 项 | 内容 |
|---|---|
| 现象 | 现有仅 `loop-20261219-spec-review-v2/acceptance_01.md`（8,827 B）与 `loop-20261219-final-review/acceptance_02.md`（7,817 B）；全盘 `find /trae/shared -name acceptance_03.md` = 0 命中 |
| 影响 | 第三段节拍验收缺少记录；`acceptance_02.md` 自身声明「若两束有新提交或基线切换，本记录即失效」——R2 的 `fe57433` 正属「新提交」，**故 02 对 R2 后的状态已过期**，需要 03 补齐或声明以本定稿为准 |
| 处置建议 | 补出 `acceptance_03.md`（覆盖 `fe57433`），或在 `final_handoff.md` 中确认「以定稿复跑读数替代」 |
| 阻塞性 | 不阻塞，但直接影响「验收链完整性」的表述 |

---

## 6. 汇总

| 类 | 编号 | 计数 | 是否阻塞「全 PASS」 |
|---|---|---|---|
| macOS 真机 UNVERIFIED | U-1, U-2, U-3, U-4 | 4 | **是（唯一卡点）** |
| 基线 / 远端待核 | U-5, U-6 | 2 | 否 |
| 观察项 | U-7（O-1/O-2，候选映射待确认） | 1 | 否 |
| 决策项 | U-8(D-4), U-9(D-1), U-10(D-2), U-11(D-3) | 4 | 否 |
| **未决项小计** | U-1～U-11 | **11** | — |
| 证据缺口 | E-1, E-2 | 2 | 否（影响可追溯性） |

未决项之外仍需带走、但不计入本表的**产品遗留风险**（来自 `final_review.md` §7，不判红）：旧清单永不清理；`reg_other_owner` 不覆盖旧清单；`ticket_miss` 对 `tk=0` 记噪声；`TASKS[tk]` 无碰撞检查。

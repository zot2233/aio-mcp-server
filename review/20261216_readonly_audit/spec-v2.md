# AIOMCP 后端只读审查 · 正式 spec（v2）

> 交付物编号：AIOMCP-BE-SPEC-v2 ｜ 归属：后端席 ｜ 轮次：第 2 轮（R1 复核返工）
> 本文件为 R5「补交独立 spec」的落地件；上一轮派单摘要只有 findings 清单，没有 Non-Goals / 验收命令 / 证据路径。

## 1. 基线

| 项 | 值 | 命令 |
|---|---|---|
| 分支 | `trae/agent-83bc95e8fd926389` | `git rev-parse --abbrev-ref HEAD` |
| HEAD | `506321450ff07b105393d15adeb4b64d15e11989`（2026-12-16 11:39:31 +0800，`feat: update workspace`） | `git rev-parse HEAD` |
| 默认分支 | `origin/main` = `0653c3d12e…`（HEAD 领先 1 个提交） | `git rev-list --left-right --count origin/main...HEAD` → `0 1` |
| 产品代码 vs 0653c3d | **零差异** | `git diff --stat 0653c3d..HEAD -- server.py http_transport.py shim.py auth.py tests/ gui/` → 空 |
| HEAD 增量内容 | 仅 `review/20261216_readonly_audit/` 四个交付物文件（环境快照机制提交，author=`traeagent`） | `git show --stat HEAD` |
| 克隆深度 | `.git/shallow` 存在，depth=1（深于 `0653c3d` 的历史不可用） | `cat .git/shallow` |
| 运行时 | Linux / Python 3.13.5（`pyproject.toml` 要求 ≥3.11） | `python3 -V` |

> 说明：本轮审查的产品代码基线等价于 `0653c3d`；`5063214` 只含上轮交付物，未触碰任何产品源码。因此 findings 的 `文件:行号` 在 `0653c3d` 与 `5063214` 上完全一致。

## 2. 范围（In Scope）

1. `server.py`
   - 协议分发：`process_message`(3829)、`dispatch_sync`(3970)、`handle_call`(2821)、`_error`/`_reject_params`。
   - 调度层：`Job`(467)、`Limits`(580)、`ProcessPool`(669)、`Scheduler`(715) 全部方法。
   - 上游生命周期：`Upstream.start_once/_start_proc/_rpc/_write/_kill_proc/restart_async/watchdog_loop/stop/resume`(1287-1932)、`AioServer._health_loop`(5193)、`_health_check_upstream`(5272)、`_maybe_reload_oauth_upstream`(5211)。
   - 凭据托管入口：`_auth_snapshot`(4066)、`_enable_after_auth`(4127)、`_finish_oauth_reload`(4150)、`_ensure_oauth_callback`(4877)、`_make_http_token_provider`(2123)。
   - 工具清单聚合：`_load_tool_manifest`(2029)、`_save_tool_manifest`(2078)、`_rebuild_exposed_tools`(2456)、`tools_list`(2509)、`allocate_name`(74)、`tool_owner`(2553)、`all_tool_names`(2631)。
   - 管理面写操作：`_admin`(4473) 全部分支、`_set_tools_enabled`(2648)、`_set_tool_limit`(4355)。
2. `http_transport.py`：`Outbox`(74)、下游 POST/SSE 通知路径(380-550)、`_check_bearer`(249)、上游 `HttpUpstreamRpc`(599-)。
3. `shim.py`：`Bridge`(56) 连接/在途表/重连/退出语义。
4. `auth.py`：`CredentialStore`(102)、`OAuthRecordStore`(158)、`OAuthManager`(242) 的存取与刷新。
5. `tests/`：可运行性、覆盖缺口、flaky 与可移植性。

## 3. 边界与 Non-Goals（Out of Scope）

1. **不改任何代码/测试/配置**，不提 PR，不 push，不改远端，不改写历史，不删除原件；只产出审查交付物。
2. **动画零触碰**：`gui/` 内与动画相关的时长、曲线、过渡、快照换装（`animateFrame` 等）一律不评价、不修改、不建议改动。
3. **不越界改跨域文件**：`http_transport.py` / `auth.py` / `gui/` 只给建议与行号，改造由对应角色落地。
4. **不为通过而放宽口径**：静态证据不得升 PASS；单次动态观测不得外推为结构性结论。
5. **不承诺 macOS 专有能力结论**：钥匙串（`security`/Security.framework）、`launchd`、`LOCAL_PEERPID`、`getpeereid`、GUI 联动、真实 OAuth 令牌端点，在 Linux 沙箱一律 UNVERIFIED。
6. **不做性能基线承诺**：本轮只做「是否阻塞/是否泄漏/是否一致」的存在性判定，不出吞吐/SLA 结论。
7. 不评估产品功能需求是否合理（只评实现与声明是否一致）。

## 4. 三态验收口径

| 状态 | 判定条件 | 反例（不得判 PASS） |
|---|---|---|
| **PASS** | 本轮有可复跑的命令读数直接支撑，且读数落在声明的限定范围内 | 仅读代码推理；读数与结论范围不匹配（如用小负载证明结构性不阻塞） |
| **FAIL** | 本轮有动态读数证明行为与声明/契约冲突，且已落到 `文件:行号` | 仅凭猜测或第三方转述 |
| **UNVERIFIED** | 只有静态证据；或依赖 macOS/真实凭据/外部网络；或触发路径未证 | 把「代码里看起来加了防御」当成 PASS |

补充规则（本轮新增）：
- **限定口径**：动态读数的结论必须写成「在 X 条件下观测到 Y」，不得写成无条件结论。
- **触发路径**：判 FAIL 的缺陷必须给出可达路径；不可达者降级为防御性建议（Low/UNVERIFIED）。
- **读数三件套**：每条动态读数须带 `命令` + `证据文件` + `日志路径`（日志不可跨沙箱时须附摘录）。

## 5. 验收命令（可复跑）

```bash
# 锚点
git rev-parse --abbrev-ref HEAD; git rev-parse HEAD
git rev-list --left-right --count origin/main...HEAD
git diff --stat 0653c3d..HEAD -- server.py http_transport.py shim.py auth.py tests/ gui/

# 现有测试（三遍比对，判断 flaky）
PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover -s tests -p "test_*.py" -v

# 探针（只读，脚本随交付物提供；不修改仓库、不写仓库内临时文件）
python3 review/20261216_readonly_audit/p1_probe.py            # P1-B/P1-C/F2/聚合命名
python3 review/20261216_readonly_audit/p2_probe.py            # 慢客户端 + 线程增长
python3 review/20261216_readonly_audit/p3_probe.py /tmp/r3    # 上游崩溃恢复（固定日志目录）
python3 review/20261216_readonly_audit/p4b_control.py control # 加压对照组（A 持续读）
python3 review/20261216_readonly_audit/p4b_control.py saturate# 加压实验组（A 不读，缓冲填满）
python3 review/20261216_readonly_audit/p4_pressure.py         # 首次加压（含 600+ 丢帧读数）

# 平台能力（解释 macOS 限定项）
python3 -c "import socket;a,b=socket.socketpair();print(a.getsockopt(0,0x002,4))"  # Linux: OSError 95

# PII 自检（只报计数）
grep -rEo 'ghp_[A-Za-z0-9]{10,}|sk-[A-Za-z0-9_-]{10,}|AKIA[0-9A-Z]{12,}' review/20261216_readonly_audit | wc -l
```

## 6. 证据路径

| 类别 | 路径 |
|---|---|
| 本 spec | `review/20261216_readonly_audit/spec-v2.md` |
| findings v2 | `review/20261216_readonly_audit/后端只读审查报告-v2.md` |
| 上轮报告（历史，不沿用结论） | `review/20261216_readonly_audit/后端只读审查报告.md` |
| 探针源码 | `review/20261216_readonly_audit/{p1_probe,p2_probe,p3_probe,p4_pressure,p4b_control}.py` |
| 运行读数（stdout 原样） | `review/20261216_readonly_audit/evidence/readout-{p1,p3,p4b}.txt` |
| 服务端日志摘录 | `review/20261216_readonly_audit/evidence/log-excerpt-{saturate,crash}.txt` |
| 日志原始路径（沙箱内，跨沙箱不可见） | `/tmp/aiomcp_probe/r2b-{control,saturate}/logs/aio-mcp-20261216.log`、`/tmp/aiomcp_probe/r3c/logs/aio-mcp-20261216.log` |

## 7. 交付判定

第 2 轮交付满足以下全部条件才算完成：
1. R1/R2/R3/R7/R9 逐条在 findings v2 中可见处置（含改正后的级别与措辞）；
2. 每条动态读数带命令与日志路径/摘录；
3. 报告与 spec 的 PII 自检计数为 0（只报计数与掩码）；
4. 仓库产品代码零改动（`git diff 0653c3d..HEAD -- <产品文件>` 为空）。

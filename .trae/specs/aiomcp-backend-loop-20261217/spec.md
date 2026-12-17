# AIOMCP 后端闭环 spec（2026-12-17 第二轮）

## 0. 锚点

- 工作分支：`trae/agent-ba17578-be-loop-20261217`，从 `cc112be` 起（`cc112be` = `151841b` + 两份 patch 产物，代码 diff 为空）。
- `main` = `0653c3d`，不动；不 push、不 force、不改历史、不删原件。
- 基线读数：全量 `186 tests / failures=3 / skipped=2`，3 红均为 Linux 环境项。

## 1. 做什么

| 项 | 内容 | 落点 |
|---|---|---|
| F5-E2E | 真正做 socket 级注入：慢调用占住上游 → 第二条排队 → 停用上游 → 读排队任务的终答，必须是 `UPSTREAM_DISABLED`，不是通用 `CANCELLED` | `tests/test_backend_fixes_20261216.py` 新增 socket 用例 |
| AUDIT | 扫 `server.py`、`http_transport.py`、`shim.py`，以及 Scheduler / 凭据缓存路径；每个可疑点先写可执行复现，再决定修/接受风险 | 同左 + 新回归测试 |
| FIX | 只修「可复现、非 GUI」缺陷；每条给修复前后对照 | 后端/传输面 |

### 明确不做

- 不碰 `gui/`、`build_gui.sh`、任何动画代码、时长、曲线、过渡。
- 不改 `auth.py`；OAuth/钥匙串语义不在本轮。
- 不重做 HTTP 协议；不引入新依赖。
- 不把 macOS 专属语义（`LOCAL_PEERPID`、钥匙串、launchd、Swift/Xcode）在 Linux 上写成 PASS。

## 2. F5-E2E 验收口径

场景：

1. 真实 `server.py` 子进程 + mock stdio 上游（`slow` 固定睡眠 3s，上游 `max_concurrency=1`）。
2. 下游 Unix socket 完成 `initialize`，等 `tools/list` 出现 `mock_slow`。
3. 同连接发两条 `mock_slow`（id 40/41）；轮询 `aio_queue_stats`，直到 `mock: ... active=1 ... qlen>=1`，证明第一条在跑、第二条在排队。
4. 发 `admin/set_enabled {"upstream":"mock","enabled":false}`（id 50）。
5. 读终答：
   - id 41（排队任务）：`result.structuredContent.error.code == "UPSTREAM_DISABLED"`，`isError=true`；不得是 `CANCELLED`/「已取消」。
   - id 40（运行中任务）：必须收到终答（错误或结果均可），不能悬挂。
   - id 50：`enabled=false`。
6. 再发 `ping`，必须收到响应，证明停用后服务仍可用。

读数口径：用例重复 3 次全绿；全量套件红项集合不增加。

## 3. AUDIT 方法与三态

- 对每个可疑点先写最小复现（单元或 socket），记录修复前读数；能稳定复现才修。
- 修复后同一条复现转绿，并保留为回归。
- **PASS**：本沙箱可复跑命令 + 读数。
- **FAIL**：改动与本 spec 冲突或引入回归，返工。
- **UNVERIFIED**：仅 macOS 真机/真实 IDE/钥匙串可证；必须写物理原因。

## 4. 已知可疑点（待复现，不预设结论）

1. `shim.Bridge.send_line`：hub 完全不可达、`connect()` 连续失败时，带 id 的请求只返回 False，未写 `-32000` 终帧；调用方可能永久等待。
2. HTTP 会话级在途槽位：512 个 session 后 LRU 淘汰可能重置在途限额；影响面是否可接受。
3. `Scheduler.finish` 异常路径：已保证 `event.set()`，但若 `_recompute_locked` 抛错，排队位置是否残留。
4. HTTP `notify_tools_changed` 发送端计数：Outbox 丢弃时仍计 `sent`，只影响日志，是否修由复现决定。

## 5. 复跑命令

```bash
cd /workspace/aio-mcp-server-f1ptz1ps
HOME=/tmp/aiomcp_home PYTHONDONTWRITEBYTECODE=1 \
  python3 -m unittest discover -s tests -p "test_*.py"
HOME=/tmp/aiomcp_home PYTHONDONTWRITEBYTECODE=1 \
  python3 -m unittest tests.test_backend_fixes_20261216.F5SocketEndToEndTest -v
HOME=/tmp/aiomcp_home PYTHONDONTWRITEBYTECODE=1 \
  python3 tests/e2e_lifecycle_audit.py
```

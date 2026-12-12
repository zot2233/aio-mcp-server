# aio-mcp 接入教程（Claude / WorkBuddy）

把本机 aio-mcp 中枢接入 IDE/agent，一次配置即可调用全部 127 个工具（桌面管家 / GitHub / Kimi 浏览器 / 全盘搜索等）。

## 一、Claude Code 添加方式

在项目根目录（或 `~/.claude.json`）建 `.mcp.json`：

```json
{
  "mcpServers": {
    "aio-mcp": {
      "command": "python3",
      "args": [
        "~/.config/aisandbox/aio-mcp/shim.py"
      ]
    }
  }
}
```

验证：重启 Claude Code，运行 `/mcp` 应看到 `aio-mcp` 已连接、工具数约 127。

## 二、WorkBuddy 添加方式

`~/.workbuddy/mcp.json` 同样写入上面 `mcpServers.aio-mcp` 一段（若文件已存在，合并进 `mcpServers`，不要覆盖其它条目）。

## 三、Skill 示例（让 agent 自动用 aio 工具）

把下面这段存为 `~/.claude/skills/aio-mcp-router/SKILL.md`（WorkBuddy 放 `~/.workbuddy/skills/`）：

```markdown
---
name: aio-mcp-router
description: 通过 aio-mcp 中枢调用本机上游工具、查日志与排队状态。当用户要求操作桌面、GitHub、浏览器、全盘搜索或查 MCP 运行状态时使用。
---

# AIO MCP 路由 skill

## 能力
- 工具目录：`aio_tools`（127 个，含 desktop_commander_* / github_* / kimi_cu_js / everything_search_*）
- 运行状态：`admin/status`（pid / 上游 ready / 工具数）
- 日志排查：`admin/logs`；排队：`aio_queue_stats` / `aio_task_status`

## 使用约定
1. 先 `admin/status` 确认目标上游 `ready=true`。
2. 调用工具时带 `origin=llm`（如 `desktop_commander_get_config`）。
3. 长耗时工具会返回 `ticket`，用 `aio_task_status(ticket)` 取结果。
4. 失败先看返回的 `_meta.aio`（含 status / error_code / ref），再按 ref 查日志。
5. 全盘搜索中文 query 需传 `mac_params: {"interpret_query": true}`，否则可能空结果。

## 禁忌
- 不打印 token / 密钥明文。
- 不覆盖 `~/.config/aisandbox/aio-mcp/upstreams.json`，改配置走 admin 接口。
```

## 四、常用工具速查

| 目的 | 工具 |
|---|---|
| 查运行状态 | `admin/status` |
| 调用桌面管家 | `desktop_commander_*` |
| GitHub | `github_*` |
| 浏览器自动化 | `kimi_cu_js` |
| 全盘搜索 | `everything_search_search`（中文加 `mac_params.interpret_query=true`） |
| 排队状态 | `aio_queue_stats` |
| 取异步结果 | `aio_task_status(ticket=...)` |

---
生成：aio-mcp 管理端「添加 MCP」弹窗内置教程，可直接复制全文。

## 排队模式由 agent 决定（2026-12-12 用户令）

上游的**排队模式**（直通 / 串行 / 限流）不再在面板上给用户改，标题行只保留三个可编辑数值：**并发 → 超时 → 优先级**（顺序固定）。

- 用户改的是「这一路能同时跑几个、多久算超时、谁先跑」；
- 模式本身属于调度策略，由 agent 通过 `admin/set_queue` 设置（`mode` 取 `off` / `fifo` / `limit`），面板只读展示当前模式（侧栏行的 `off`/`fifo`/`limit` 标签就是它）；
- 这样做的原因：模式与并发上限是强耦合的一对（切 `off` 会把 `max_concurrency` 写成 0，切 `fifo` 写成 1），让用户在界面上来回切容易把已设定的上限冲掉；交给 agent 统一在一次调用里写全，避免这种丢值。

改并发/超时/优先级仍即时写回（`admin/set_queue`），刷新后由 `admin/status` 回填。


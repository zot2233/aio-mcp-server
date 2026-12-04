# AIOMCP 管理器 · AX（辅助功能）支持清单与实测记录

- 分支：`feat/gui-ax-support`
- 独立 worktree：`/Users/pcrzot/Projects/aio-mcp-server-ax`（与图标/客户端过滤会话的 `fix/review-20261204` 工作树隔离）
- 改动文件：`gui/AIOMCPManager.swift`、`gui/AIOMCPManagerApp.swift`、`gui/L10n.swift`
- 构建：`./build_gui.sh`（macOS 27 SDK，arm64）

## 一、改动要点

1. 所有可交互控件加稳定 `accessibilityIdentifier`（统一 `aio.` 前缀，点号分层）。
2. 补齐 `accessibilityLabel` / `accessibilityValue` / `accessibilityHint`，图标按钮不再只读出 SF Symbol 名（如 `chevron.up`、`plus`）。
3. tap 手势控件（异常摘要卡、调用行、工具行）补按钮角色与默认动作，AX 可直接触发。
4. 原生控件保留正确角色：开关 = `AXCheckBox/AXToggle`、菜单 = `AXMenuButton`、分段 = `AXButton` + 选中态。
5. 自绘元素（圆点、胶囊标签、玻璃统计卡）：装饰形状不再制造空节点，状态语义并入父元素 label/value；统计卡合并为单个可读元素。
6. 窗口标题兜底非空（`configureWindow`），保证 AX 能按标题定位窗口。
7. 工具行容器由 `LazyVStack` 改 `VStack`：屏外行也进 AX 树，实现“每一行工具都能定位”。

## 二、AX 元素清单

> 说明：带 `<name>` / `<tool>` / `<key>` 的为动态段，取上游内部名、工具名、下游客户端 key；均为稳定路由键。

### 窗口与工具栏
| Identifier | 角色 | 可读信息 |
|---|---|---|
| （窗口）| `AXWindow/AXStandardWindow` | title = `AIO MCP` |
| `aio.window.root` | `AXGroup` | 根容器 label = `AIO MCP` |
| `aio.toolbar.back` | `AXButton` | `返回/Back` |
| `aio.toolbar.home` | `AXButton` | `首页/Home` |

### 侧栏
| Identifier | 角色 | 可读信息 |
|---|---|---|
| `aio.sidebar.home` | `AXButton` | 名称 + 健康状态 value/hint |
| `aio.sidebar.add` | `AXButton` | `添加 MCP` |
| `aio.sidebar.upstream.<name>` | `AXButton` | 名称 + `工具数 · 模式 · 就绪/停用 · 排队/执行` |
| `aio.sidebar.device` | `AXImage` | `本机：<机型>` |
| `aio.sidebar.downstream.<key>` | `AXButton` | 名称 + `Connected/Disconnected` + 选中态 |
| `aio.sidebar.downstream.<key>.upstream.<up>` | `AXButton` | 上游显示名 |
| `aio.lang.zh` / `aio.lang.en` | `AXButton` | 语言名 + `Current` 选中态 |

### 首页
| Identifier | 角色 | 可读信息 |
|---|---|---|
| `aio.home.title` | `AXHeading` | `AIO MCP` |
| `aio.home.refresh` | `AXButton` | `刷新/Refresh` |
| `aio.home.metric.queued` / `.running` | `AXStaticText` | 标签 + 数值 |
| `aio.home.metric.issues` | `AXButton` | `异常/Issues` + 数值，hint = 复制全部异常，AX 一次激活即复制 |
| `aio.home.filter.time` / `.result` / `.upstream` / `.client` | `AXMenuButton` | 当前筛选值 |
| `aio.home.call.<id>` | `AXButton` | 工具 · 下游 · 时间 · 上游 · 耗时 |
| `aio.home.call.fetch.<ticket>` | `AXButton` | `取回/Fetch` + 提示 |

### 上游详情
| Identifier | 角色 | 可读信息 |
|---|---|---|
| `aio.detail.<name>.rename` | `AXButton` | 显示名 + 改名提示 |
| `aio.detail.<name>.rename.save` / `.cancel` | `AXButton` | 保存 / 取消 |
| `aio.detail.<name>.state` | `AXStaticText` | 空闲/占用/失败/停用 |
| `aio.detail.<name>.oauth` | `AXButton` | 授权状态 / 授权按钮 |
| `aio.detail.<name>.enable` | `AXCheckBox/AXToggle` | `启用 <名称>` |
| `aio.detail.<name>.stat.queue` / `.running` / `.issues` | `AXStaticText` | 标签 + 数值 |
| `aio.detail.<name>.mode` | `AXGroup` | 排队模式 |
| `aio.detail.<name>.mode.<off/fifo/limit>` | `AXButton` | 模式名 + 选中态 |
| `aio.detail.<name>.concurrency` / `.timeout` / `.priority` | `AXGroup` | 字段组 |
| `aio.detail.<name>.<field>.value` / `.input` | `AXButton` / `AXTextField` | 字段值，激活进入编辑 |
| `aio.detail.<name>.<field>.inc` / `.dec` / `.save` | `AXButton` | 增加 / 减少 / 保存 |
| `aio.detail.<name>.copy_http` / `.copy_token` | `AXButton` | 复制 HTTP 地址 / 令牌 |
| `aio.detail.<name>.tool.<tool>` | `AXButton` | 工具名 + `上限 · 开/关 · 上游未就绪` |
| `aio.detail.<name>.tool.<tool>.name` | `AXStaticText` | 工具原始名 |
| `aio.detail.<name>.tool.<tool>.limit` | `AXButton` | `并发 <值>` |
| `aio.detail.<name>.tool.<tool>.limit.option.<n>` | `AXButton` | 继承/并发值 + 选中态 |
| `aio.detail.<name>.tool.<tool>.description` | `AXButton` | 完整描述；value = 已展开/已收起 |
| `aio.detail.<name>.tool.<tool>.toggle` | `AXCheckBox/AXToggle` | `启用 <工具名>` |
| `aio.detail.<name>.tool.<tool>.upstream_off` | `AXStaticText` | `上游未就绪`（仅掉线时出现） |

### 添加 MCP 弹窗
| Identifier | 角色 | 可读信息 |
|---|---|---|
| `aio.addsheet.title` | `AXStaticText` | 标题 |
| `aio.addsheet.copy` | `AXButton` | `复制全文` |
| `aio.addsheet.close` | `AXButton` | `关闭` |

## 三、实测记录

环境：macOS 27 SDK 构建；`AXIsProcessTrusted = true`；AX 探针用 `AXUIElementCreateApplication` 遍历，动作经 `AXUIElementPerformAction`。

| # | 控件 | 实测动作 | 结果 |
|---|---|---|---|
| 1 | 窗口 | 取 `AXWindows` | PASS：`WINDOWS=1`，title=`AIO MCP` |
| 2 | 侧栏首页 | `AXPress` | PASS：`press_result=0` |
| 3 | 侧栏上游 GitHub | `AXPress` | PASS：进入详情，46 个工具行全部出现 |
| 4 | 语言切换 | 按 `aio.lang.zh` | PASS：中文 `selected=1`，English 未选中；切回 en 后 English `selected=1` |
| 5 | 时间筛选菜单 | 打开 + 点 `Last 5 min` | PASS：菜单项 `AXMenuItem` 可 `AXPress`，标签变 `Time Last 5 min`（`selected=1`），再复原 `Last 60 min` |
| 6 | 刷新 | `AXPress` | PASS：`press_result=0`，无报错 |
| 7 | 调用行 | `AXPress` | PASS：选中，`press_result=0` |
| 8 | 异常摘要复制 | 合成分失败日志（issues=1）后 `AXPress` | PASS：剪贴板得到 `[22:56:29] native __ax_synthetic_tool TOOL_ERROR · synthetic AX copy test`（74 字符） |
| 9 | 工具行 | `AXPress` | PASS：`press_result=0`，行可选中 |
| 10 | 工具开关往返 | 关→开 | PASS：行 value `Limit 1 · On → Off → On`，状态已复原 |
| 11 | 工具并发下拉 | 打开 + 选当前项关闭 | PASS：`AXPopover` 内 `Inherit`（selected=1）/`1` 均 `AXPress`；关闭后仍 `Limit Auto 1`，无变更 |
| 12 | 数字步进 | 角色/动作核验 | PASS：value 按钮 + `Increase/Decrease` 均 `AXPress`（未按，避免改后端配置） |
| 13 | 排队模式 | 角色/选中态核验 | PASS：`off/fifo/limit` 均 `AXButton`，当前 `fifo selected=1`（未按，避免改后端配置） |
| 14 | 添加 MCP 弹窗 | 复制 + 关闭 | PASS：复制写入剪贴板 3775 字符；关闭后弹窗元素消失 |
| 15 | OAuth / 启用总开关 | 角色核验 | PASS：`AXButton` / `AXCheckBox`，具 `AXPress`（未按，属破坏性/配置写操作） |

## 四、说明与回归注意

- **筛选菜单重复节点**：每个 `Menu` 在 AX 树里出现两个同 id 的 `AXMenuButton`（SwiftUI 系统行为），二者是同一控件，自动化取第一个即可，不影响触发。
- **工具行改为全量渲染**：`toolsCard` 的 `LazyVStack` → `VStack`，确保屏外工具也在 AX 树中。行内已是轻量填充、无玻璃模糊，工具数按上游有界（≤127），渲染成本可接受。
- **调用列表仍为 `LazyVStack`**：日志可能有数万行，保留懒加载；只有已渲染行进 AX 树，行选择/复制不依赖全量。
- **标识符含动态段**：`<name>`/`<tool>` 用内部路由名，`aio.home.call.<id>` 用日志 `ref`（或 `call:ticket:epoch`），同一事件稳定唯一。
- **未做实按的控件**：OAuth（撤销）、上游/工具开关（真实配置写）、排队模式（后端策略写）——已核验角色与动作存在，为避免改动线上配置未触发；工具开关已做“关→开”往返并复原，证明可触发。
- **中英切换**：所有新增 label/value 均走 `L10n`，切换语言后 AX 文本同步变化（第 4 项实测）。

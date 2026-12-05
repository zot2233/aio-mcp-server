# AIO MCP 全工作树合并与最终交付 - 实施计划

## Task 1: 建立合并基线并汇总四个工作树
- **Status**: `completed`
- **Completion Evidence**:
  - 2026-12-05 00:55 前导出 `/tmp/aio-final-merge/{fix-staged,ax,scroll,main-wip}.patch`；主分支 `6b7ab0d`、fix 22 个暂存文件、ax 3 个 Swift+1 文档、scroll 1 个 Swift 均在来源表登记。
  - fix→ax→scroll 以 `HEAD` 版为 base 做 `git merge-file`，三次均无冲突；合并后 `accessibilityIdentifier` 44 处，`followNewest/frozenCalls/filterSignature` 均在，侧栏宽度为 240/264/360。
  - 已复制 fix 全部图标资源、菜单栏 AppDelegate、双语文案、`uv.lock` 和 AX 文档；主树 `server.py` 的并行修改未由本任务覆盖，原服务端哈希在合并前核对一致，后续并行变更单独记录。
  - 未执行 `checkout`、`reset --hard`，未删除其他工作树。

- **Priority**: high
- **Depends On**: None
- **Description**:
  - 记录主分支 `6b7ab0d`、fix 暂存的 22 个文件、ax 未提交差异和 scroll 未提交差异。
  - 在主工作树合并 GUI 有效改动；保留 fix 的 240–360 侧栏宽度、W-504 底部展开修复、图标和菜单栏改动。
  - 排除 `.qbot-export` 大文件、临时产物和无关空文件的新增变更；不覆盖服务端文件。
  - 形成文件级来源表，最终将本轮相关改动重新 `git add`，不 commit。
- **Acceptance Criteria Addressed**: AC-1, AC-2
- **Test Requirements**:
  - `rule` TR-1.1: 来源表覆盖 fix/ax/scroll 的每个修改文件；`git diff --name-only` 与来源表可逐项对账。
  - `rule` TR-1.2: 合并后 `server.py`、`http_transport.py`、`shim.py`、`auth.py` 与主分支 `2f9d506` 之后的已提交版本无意外差异。
  - `rule` TR-1.3: 不发生 `checkout`、`reset --hard` 或删除其他工作树；各工作树原改动在合并验证前仍可读取。

## Task 2: 服务端回归与部署保护验证
- **Status**: `completed`
- **Completion Evidence**:
  - 2026-12-05 约 01:00 在主工作树运行 `python3 -m unittest discover -s tests -v`，退出码 0，Ran 22 tests，OK（8.710s）。
  - 覆盖生命周期代次、HTTP 身份边界、迟到错误/取消、标准 JSON-RPC 信封、队列快照、shim 重连和新增鉴权真值回归。
  - `server.py` 的 21+/3- 为并行会话 2026-12-05 鉴权修复，已由其测试覆盖；本任务未覆盖或回退。未运行 `deploy.sh`，未重启生产中枢。

- **Priority**: high
- **Depends On**: Task 1
- **Description**:
  - 运行现有协议、生命周期和并发测试。
  - 核对部署脚本的配置合并、备份和健康检查保护未被 GUI 合并影响。
- **Acceptance Criteria Addressed**: AC-2
- **Test Requirements**:
  - `rule` TR-2.1: `python3 -m unittest discover -s tests -v` 退出码为 0，输出 Ran N 且 OK；N 以当轮实测为准。
  - `rule` TR-2.2: `deploy_support.py` 的配置合并与健康检查相关既有测试通过；没有把生产 `upstreams.json` 覆盖进仓库或反向覆盖生产。
  - `rule` TR-2.3: 生产中枢 PID、socket 与配置哈希在非授权重启前后分别记录；本轮不主动重启。

## Task 3: 完成侧栏收放修复与视觉验证
- **Status**: `in_progress`
- **Blocked By**: 用户仍反馈动画奇怪；多轮 SwiftUI 曲线、`prominentDetail`、禁用事务和浮层试验均未取得稳定目视验收。并行会话也在修改同一文件，不能继续盲目覆盖。
- **Unblock Condition**: 由用户确认一种可接受的交互方向（保留系统分栏动画 / 瞬时收放 / 浮层不压缩详情），或由并行会话给出已验证实现；随后单写者完成最终构建和连续帧验收。

- **Priority**: high
- **Depends On**: Task 1
- **Description**:
  - 撤销互相竞争的动画尝试，确定唯一、可解释的侧栏可见性更新路径。
  - 保持唯一系统侧栏按钮和可拖拽宽度，处理详情页在收放时的重排/空白/闪动。
  - 用最终构建执行开、关、快速连点、首页与长详情页测试。
- **Acceptance Criteria Addressed**: AC-3, AC-4
- **Test Requirements**:
  - `rule` TR-3.1: 源码中只有一套可见性更新机制；不存在重复自定义侧栏按钮或两套动画曲线叠加。
  - `rule` TR-3.2: AX 中始终至多一个系统侧栏按钮；连续 3 次开/关后最终状态与按钮标签一致，侧栏行可见性和窗口尺寸符合预期。
  - `rule` TR-3.3: 侧栏最小 240、默认 264、最大 360 的宽度约束保留；拖拽后无回弹锁死。
  - `rubric` TR-3.4: 视觉稳定性；scale 1-5；1 = 明显抽动/空白/大幅跳动，3 = 可用但有可察觉重排，5 = 干脆稳定；阈值 >= 4；证据为连续帧/录像和用户目视确认。若无法可靠采集，状态保持 `blocked`，不得用 AX 通过替代。

## Task 4: 合并日志滚动跟随修复
- **Status**: `in_progress`
- **Remaining Evidence**: 代码已进入 `37259d5`，25 项测试通过；持续新增日志下的“离开顶部冻结/回顶部恢复/筛选重置”动态验收尚未完成，TR-4.2、TR-4.3 未通过前不得标 completed。

- **Priority**: high
- **Depends On**: Task 1
- **Description**:
  - 合并 scroll 工作树的 `followNewest`、`frozenCalls`、`filterSignature` 和首行 id 监听。
  - 核对 macOS 27 的滚动几何 API 行为，避免顶部判定在动画/筛选时误触发。
  - 覆盖顶部跟随、离开顶部冻结、回顶部恢复和筛选重置。
- **Acceptance Criteria Addressed**: AC-5
- **Test Requirements**:
  - `rule` TR-4.1: 源码包含四个目标机制，且仍按 `calls.first?.id` 而不是仅按 count 响应首行变化。
  - `rule` TR-4.2: 用可复跑测试或隔离日志场景证明：离开顶部后新增记录不改变用户正在查看的首行；回顶部后恢复实时跟随；筛选变化清空冻结并回最新端。
  - `rule` TR-4.3: 筛选为空、首行 id 为 nil 和连续快速滚动时不崩溃、不产生非法滚动目标。

## Task 5: 合并 AX 无障碍支持
- **Status**: `in_progress`
- **Remaining Evidence**: AX 代码与文档已进入 `37259d5`，首页曾实测 81 个 identifier；但最终重启后 KimiCU 返回 `ax_window_missing_remote_rendered`，直接 AX 探针崩溃，TR-5.2–5.4 尚不能判通过。

- **Priority**: medium
- **Depends On**: Task 1
- **Description**:
  - 合并 ax 工作树的稳定标识、语义标签/值、手势按钮化、窗口标题兜底和工具行全量 AX 化。
  - 与最终侧栏、滚动和详情代码逐处解决冲突，避免覆盖新逻辑。
  - 更新 `docs/AX-Accessibility.md` 中与实际实现不一致的标识。
- **Acceptance Criteria Addressed**: AC-6
- **Test Requirements**:
  - `rule` TR-5.1: 首页、侧栏、添加弹窗、详情头部、队列控件、工具行和筛选器均有约定的 `aio.` 标识或动态标识。
  - `rule` TR-5.2: 最终构建 AX 扫描能定位首页刷新、返回、首页、语言、上游行、总开关和工具开关；点击后状态有回读。
  - `rule` TR-5.3: 异常卡和日志行的 tap 手势具备可执行的 AX 动作；装饰节点不产生空标签噪声。
  - `rule` TR-5.4: 工具行使用全量容器后，长列表滚动与性能没有可观察的明显退化；记录抽查结果。

## Task 6: 核对 fix 的 GUI 资源与既有功能
- **Status**: `pending`
- **Priority**: medium
- **Depends On**: Task 1
- **Description**:
  - 保留 fix 的图标/Assets、菜单栏状态项、中英文案、下游客户端命名和 W-504 底部展开修复。
  - 抽查改名、数字输入、队列三模式、工具开关/并发、HTTP/令牌复制、添加教程。
- **Acceptance Criteria Addressed**: AC-7
- **Test Requirements**:
  - `rule` TR-6.1: 最终 App 包内图标和 PNG 资源存在，菜单栏图标可打开主窗口并退出；中英文切换完整。
  - `rule` TR-6.2: 在隔离配置中完成队列模式、步进/越界钳制、工具开关与继承/单独限制并复原；生产配置哈希不因测试变化。
  - `rule` TR-6.3: 空白改名不保存，合法改名可恢复；复制 HTTP 有反馈；令牌复制不输出令牌内容。
  - `rule` TR-6.4: 8 个真实上游详情页均可打开，无缺失页或工具目录读取失败。

## Task 7: 构建、加载正式 App 并核对运行身份
- **Status**: `in_progress`
- **Remaining Evidence**: 已完成一次构建与正式加载（二进制 SHA-256 `84a803…11c3`、GUI 97735、中枢 47632/8 上游/132 工具）；侧栏与最终源码若继续变化，必须重新构建并复核哈希后才能 completed。

- **Priority**: high
- **Depends On**: Task 2, Task 3, Task 4, Task 5, Task 6
- **Description**:
  - 从主工作树执行 `./build_gui.sh`，部署到用户实际打开的 `build/AIOMCPManager.app` 并重启 GUI。
  - 记录最终二进制 SHA-256、GUI PID、可执行路径和中枢 PID。
  - 清理本轮隔离测试窗口，不重启生产中枢。
- **Acceptance Criteria Addressed**: AC-8
- **Test Requirements**:
  - `rule` TR-7.1: 构建退出码为 0；正式 GUI 进程路径等于主工作树构建路径，进程启动时间晚于最终构建。
  - `rule` TR-7.2: 运行中二进制与构建产物 SHA-256 一致；AX 显示已连接中枢。
  - `rule` TR-7.3: 中枢 PID 与 socket 健康状态单独记录；不把 38253 当成 GUI PID。

## Task 8: 汇总证据并准备独立复核
- **Status**: `pending`
- **Priority**: high
- **Depends On**: Task 7
- **Description**:
  - 将测试命令、构建哈希、AX/截图证据、未验证项和用户目视确认状态汇总到本文件。
  - 检查全部 AC 均有实现任务和证据来源；清理临时测试脚本的入库风险。
  - 队列清空后进入 Review，由全新只读复核席独立检查。
- **Acceptance Criteria Addressed**: AC-1, AC-9
- **Test Requirements**:
  - `rule` TR-8.1: 每个已完成任务都有 Completion Evidence；每条 rule AC 有实测结果，每条 rubric AC 有分数、理由和证据。
  - `rule` TR-8.2: `git diff --check` 通过，最终暂存区只含预期源码、测试、文档和资源；没有凭据、截图、临时 QA 配置或大缓存。
  - `rule` TR-8.3: 独立复核所需的 spec、tasks、运行说明和证据路径齐全；Review 发现的问题全部转成 pending issue 后才实施。

# AIO MCP GUI 审查整改 - 实施计划

## Task 1: 冻结当前现场并复验工具行 P0
- **Status**: `in_progress`
- **Priority**: high
- **Depends On**: None
- **Description**:
  - 重新记录 HEAD、status、相关文件 SHA/mtime、GUI 与两个 hub 的 PID/启动时间；将待改文件备份到 `~/.Trash/<时间戳>_aio_review_fix/`。
  - 编译并只重启 GUI，在完整 App 的 GitHub 工具页复验开关、limit 胶囊和描述按钮。
  - 若动作未进入，在最小范围加一次性诊断并在定位后移除；对照侧栏可点按钮，不先做无关重写。
  - 记录审查快照后的并行写入；若受验文件已变化，先重读 diff 并更新受影响结论。
- **Acceptance Criteria Addressed**: AC-1, AC-9
- **Test Requirements**:
  - `rule` TR-1.1: 三类控件各有操作前后 AX/截图或 hub 回读；失败时明确停在未进入、请求失败或回滚阶段。
  - `rule` TR-1.2: 记录两个 hub 的 PID/启动时间，整个任务中不重启；GUI 重启时间晚于构建。
- **Notes**: 审查期间已固定 review-18dfcc23；进入修复后工作树会漂移，发布报告不再重新提交，最终验收使用新证据。

## Task 2: 修复帧动画内容恢复与详情页重置
- **Status**: `pending`
- **Priority**: high
- **Depends On**: Task 1
- **Description**:
  - 为每代窗口动画建立独立的真实内容引用、完成令牌和幂等恢复；重入不得把快照保存为 realContent。
  - 在取消、live resize 开始、完成和窗口关闭路径恢复真实内容。
  - 区分 ContentView 首次启动与 contentView 重挂后的 onAppear，不得在再次出现时无条件 selected=首页、重复 startTimers。
  - 优先保留原 NSHostingView，只在独立快照层执行动画；不改变既有动画时长和曲线。
- **Acceptance Criteria Addressed**: AC-2
- **Test Requirements**:
  - `rule` TR-2.1: 连续重入、取消/live resize、正常完成三条路径后，window.contentView 都是原始真实宿主或明确重建的等价单一宿主，不存在残留快照覆盖。
  - `rule` TR-2.2: 详情页经历帧动画后 selected 与导航历史保持原值；onAppear 不重复启动定时器。
  - `rule` TR-2.3: `tests/test_window_layout.swift`、`test_sidebar_animation_contract.py` 中动画时长、代次、侧栏锁宽和最小尺寸契约按新实现更新并通过；不得把旧缺陷写成新期望。

## Task 3: 统一主窗口复用，避免关闭重开累积实例
- **Status**: `pending`
- **Priority**: high
- **Depends On**: Task 1
- **Description**:
  - 用明确的主窗口引用、窗口标识符或等价状态判断窗口是否存在；不要只用 canBecomeMain。
  - 统一 SwiftUI WindowGroup 与 fallback 的创建/复用/关闭路径，确保隐藏窗口可重新前置。
  - 核对 applicationShouldHandleReopen、⌘W、红点、菜单栏左键和退出行为，不改变 accessory 常驻定位。
- **Acceptance Criteria Addressed**: AC-3
- **Test Requirements**:
  - `rule` TR-3.1: 正常窗口和 fallback 各完成“关闭→菜单栏打开”两轮；每轮连续打开 3 次后，可交互主窗口计数为 1。
  - `rule` TR-3.2: 只有一套 ContentView 刷新任务；可用实例计数、请求序列或等效调试证据证明。

## Task 4: 增加窗口可见区域钳制
- **Status**: `pending`
- **Priority**: medium
- **Depends On**: Task 3
- **Description**:
  - 在共同窗口定位入口增加纯函数式可见区域修正，覆盖负 origin 和右/下越界。
  - 只移动到可见区域，不改变尺寸；屏幕内 frame 原样保留。
  - 不使用延迟整窗 setFrame 持续覆盖用户移动或缩放。
- **Acceptance Criteria Addressed**: AC-4
- **Test Requirements**:
  - `rule` TR-4.1: `(-410,31)`、右侧外、下侧外三组输入均得到与目标屏幕 visibleFrame 相交且标题栏可拖动的 frame；屏幕内输入不变。
  - `rule` TR-4.2: 真实屏幕验证一次；用户随后移动窗口，等待超过旧延迟窗口后位置不被抢回。

## Task 5: 修正详情列宽度来源
- **Status**: `pending`
- **Priority**: medium
- **Depends On**: Task 2
- **Description**:
  - 让 resize 期间冻结首页的尺寸来自详情 GeometryReader，而非根 ContentView；或改为不参与 ZStack 布局的快照/隐藏方式。
  - 保持首页常驻、状态保留和 resize 期间减少重排的目的。
- **Acceptance Criteria Addressed**: AC-5
- **Test Requirements**:
  - `rule` TR-5.1: 根宽与详情宽不同的几何探针中，冻结首页和可见详情宽度不超过详情读取器加 0.5pt。
  - `rule` TR-5.2: 真实拖动缩放时无持续右侧裁切，停止 0.15 秒后布局恢复；不引入尺寸反馈环。

## Task 6: 修复工具分批任务取消与上游代次
- **Status**: `pending`
- **Priority**: high
- **Depends On**: Task 1
- **Description**:
  - 在每批睡眠后检查 Task.isCancelled；必要时用 pageIdentity.generation 双重校验。
  - 只允许当前上游、当前 tools.count 代次修改 toolVisibleCount；切换时保持首屏 5 行和后续 4 行节奏。
- **Acceptance Criteria Addressed**: AC-6
- **Test Requirements**:
  - `rule` TR-6.1: 取消探针或确定性测试证明旧任务退出且不再写计数；新上游的可见行数只由当前任务推进。
  - `rule` TR-6.2: 真实 App 在加载中切换上游，不出现一次性全量行或越界；工具名称与上游一致。

## Task 7: 隔离帮助缓存并恢复开关说明
- **Status**: `pending`
- **Priority**: medium
- **Depends On**: Task 6
- **Description**:
  - helpFrames 的键或存储加入上游身份；切换上游时清理旧 frames/texts。
  - 文案随 configuredLimit、limit、cap 和语言状态更新，不再只依赖 onGeometryChange。
  - 恢复 `tools.switch_help`，除非用户明确选择删除；保留 accessibilityLabel。
- **Acceptance Criteria Addressed**: AC-6
- **Test Requirements**:
  - `rule` TR-7.1: 同名工具跨上游切换后不显示旧文案；limit 从 8 改 9 且 frame 不变时，帮助文本同步为 9。
  - `rule` TR-7.2: 开关 help 与 accessibilityLabel 均存在，或记录用户批准删除并同步清理语言包。

## Task 8: 隔离高频悬停状态与工具行内容
- **Status**: `pending`
- **Priority**: low
- **Depends On**: Task 7
- **Description**:
  - 将 hoverPoint/hoverHelp 的显示状态与工具列表行 body 分离，优先让气泡覆盖层独立订阅位置。
  - 保留唯一列表级跟踪、命中矩形和气泡功能，不恢复逐行跟踪区。
  - 若采样显示其它真实热点，再按证据做最小第二轮优化，不做未证实的大重写。
- **Acceptance Criteria Addressed**: AC-7
- **Test Requirements**:
  - `rule` TR-8.1: 气泡可见并连续移动时，工具行不因仅位置变化而全部重新构造；用 SwiftUI 失效探针或等效证据验证。
  - `rubric` TR-8.2: 高频状态隔离与同路径采样；scale 1-5；1=整卡随 hoverPoint 重建且无采样，3=主要高频状态隔离且有失效证据但缺完整 App 前后采样，5=隔离完成并有同机同数据前后采样；threshold >= 3；证据为探针、sample/Instruments 与操作记录。

## Task 9: 修复图标契约与描述表的一致性
- **Status**: `pending`
- **Priority**: medium
- **Depends On**: None
- **Description**:
  - 将 `test_sidebar_animation_contract.py` 中对 `AIOMCPManager.swift` 内联映射的旧断言迁移为对 `IDEIconStyle.swift` descriptor 的断言。
  - 保留素材存在、深浅成对、qoder 专用裁边图、qodercn 独立、intl 不混绑和未知兜底的规格；必要时补充 ClientCatalog 全量 key 覆盖。
  - 不改品牌像素，不删除 intl 资源。
- **Acceptance Criteria Addressed**: AC-8
- **Test Requirements**:
  - `rule` TR-9.1: 原失败的 `test_ide_icon_keys_are_registered_and_bundled` 与 `test_unidentified_clients_use_app_intent_icon` 通过。
  - `rule` TR-9.2: `tests/test_ide_icon_style.swift`、`test_icon_assets.swift`、`test_client_catalog.swift` 全绿；构建后的 `.app/Contents/Resources` 包含 descriptor 引用的全部 PNG。

## Task 10: 全量回归、真实 App 验收与证据收口
- **Status**: `pending`
- **Priority**: high
- **Depends On**: Task 2, Task 3, Task 4, Task 5, Task 6, Task 7, Task 8, Task 9
- **Description**:
  - 最终构建并只重启 GUI；按 AC-1 至 AC-9 完成真实 App 操作、截图和必要的性能采样。
  - 重跑 Python 全量、Swift 全量、`git diff --check`，核对 hub 未重启和工作树只含本任务相关修改。
  - 汇总未验时序、剩余性能热点和并行写入；交给独立只读 Review 席复核。
- **Acceptance Criteria Addressed**: AC-1, AC-2, AC-3, AC-4, AC-5, AC-6, AC-7, AC-8, AC-9
- **Test Requirements**:
  - `rule` TR-10.1: 最终代码上的 Python/Swift/构建结果有实际总数和输出；所有失败均有归属，不得把未跑写成通过。
  - `rule` TR-10.2: 证据时间晚于最后一次业务改动；hub PID/启动时间不变，未 commit/push，未改 server.py/upstreams.json。
  - `rubric` TR-10.3: 交付可信度；scale 1-5；1=只报代码阅读结论，3=主要功能有真实操作和测试证据、未验项明确，5=全部 AC 有独立证据且性能边界表述准确；threshold >= 4。

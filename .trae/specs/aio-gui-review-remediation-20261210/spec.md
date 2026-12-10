# AIO MCP GUI 审查整改 - 需求规格

## Overview
- **Summary**: 修复本轮工作树审查确认的窗口生命周期、详情布局、工具列表状态与性能问题，并闭环交接中尚未验证的行内点击 P0 和两条图标契约失败。
- **Purpose**: 让窗口动画、关闭重开、缩放和上游切换不再破坏当前页面或产生重复窗口；让工具行控件真实可点、提示可信、分批加载可控；让测试重新表达现行图标规格。
- **Target Users**: 使用 AIO MCP macOS GUI 管理上游工具的本机用户，以及后续维护该 GUI 的 Agent。

## Goals
- 窗口快照动画的重入、取消和正常完成都不能丢失真实内容，也不能把用户从详情页重置回首页。
- 主窗口关闭后可复用；多次从菜单栏打开只保留一套主窗口和刷新任务。
- 缩放期间详情内容不被根窗口宽度撑宽；窗口位置保持在可见屏幕内。
- 工具行开关、并发胶囊、描述展开在完整 App 中可操作并能回读业务结果。
- 上游切换、分批加载、限流变化和悬停气泡不串状态、不显示旧文案。
- 两条图标契约测试按真实规格修复并通过，qoder/qodercn/intl 不混绑。
- 全部 Python、Swift、构建和相关真实 App 验收通过。

## Non-Goals
- 不重绘品牌图标、不新增官方图标素材、不改图标颜色或材质。
- 不重写为 AppKit 表格，不删除工具说明、辅助功能或 popover。
- 不改动画时长、曲线、转场和帧率策略；不改侧栏 264pt 锁定与窗口最小 1100×820。
- 不重启生产 hub、QA hub，不部署 `server.py`，不改上游配置。
- 不处理 README 的 title-refresh 残留、无关后端审查或发布提交。
- 不在没有新增实测证据时重做首页/详情页视觉小板，也不宣称滚动帧率已经达标。

## Background & Context
- 审查基线：HEAD `fcc74237d5f3fc4d4145ffc8294e6bdd49d9d936`；范围为 2026-12-10 01:38 固定的未提交工作树。
- 原生审查：`review-18dfcc23-69d3-4b9a-9886-499733c043b0`，发布 6 个文件、9 项发现；两席独立验证。
- 主要审查证据：`gui/AIOMCPManager.swift` 的 `animateFrame`、`ContentView.onAppear`、首页固定 frame、`ToolsCard.task`、`helpFrames`；`gui/AIOMCPManagerApp.swift` 的 `openMainWindow`/`createFallbackWindow`。
- 2026-12-10 实测 `tests.test_sidebar_animation_contract`：16 项中 14 通过、2 失败。失败断言仍要求 `AIOMCPManager.swift` 内联旧 PNG 映射；现行映射已在 `gui/IDEIconStyle.swift`，且 `ClientCatalog` 全量 key 描述表已建立。
- 交接中的“工具行控件点不动”尚未在当前工作树复验。当前代码已移除行级手势并关闭装饰描边命中，但代码存在不等于 P0 已消失。
- 窗口曾出现 origin `(-410,31)`。该越界在基线中已有类似逻辑，不属于本轮 diff 新引入；经用户交接明确列为待修遗留，因此纳入本规格的独立扩展项。
- 工作树可能存在其他会话写入。每次编辑前必须重读目标段落和 SHA/mtime，只做符号级最小编辑；禁止 commit、push、reset、checkout、clean、stash 和整文件覆盖。

## Functional Requirements
- **FR-1**: 帧动画必须保存并恢复唯一的真实内容视图；重入、取消、live resize、窗口关闭路径均不得把快照 image view 当作真实内容长期保留。
- **FR-2**: 普通初始化与 SwiftUI 再次出现必须区分；从详情页进入帧动画后，当前选中上游、导航历史和滚动上下文不得因内容重挂而重置。
- **FR-3**: 菜单栏打开主窗口必须复用同一个窗口；窗口是否存在不能仅由 `canBecomeMain` 决定。SwiftUI WindowGroup 与手工 fallback 两条路径都要覆盖。
- **FR-4**: 窗口位置恢复或居中后，标题栏与至少足够拖动的窗口区域必须位于某个屏幕的可见区域；不得用延迟整窗 setFrame 覆盖用户紧接着的移动或缩放。
- **FR-5**: resize 期间用于冻结首页的尺寸必须来自详情列，或者采用不参与 ZStack 布局的冻结方式；可见详情不得被根窗口宽度撑宽。
- **FR-6**: 工具行启用开关必须调用 `admin/set_tool_enabled`，并发胶囊必须打开选择器并调用 `admin/set_tool_limit`，描述按钮必须展开/收起；动作后要回读 UI 或 hub 状态。
- **FR-7**: 工具分批任务必须响应取消并绑定当前上游代次；切换上游后旧任务不得继续推进新页面的可见行数。
- **FR-8**: 帮助缓存必须按上游隔离，并随限流配置/实际上限变化更新；切换上游不得显示旧工具说明。
- **FR-9**: 开关保留或明确移除 `tools.switch_help` 的产品决定必须一致；默认恢复原有悬停说明，不移除 accessibilityLabel。
- **FR-10**: 气泡位置更新不得无谓使全部工具行 body 失效；至少将高频位置状态与行内容隔离。
- **FR-11**: 图标契约必须验证 `ClientCatalog` 全量 key 与 `IDEIconStyle` 描述表，qoder 使用 qoder 专用裁边图、qodercn 独立、intl 不被误绑；未知 `x-*` 与 unknown 使用统一兜底。
- **FR-12**: 验证只能重启 GUI，不得重启两个 hub；不得改变工具开关、limit、冻结列表、日志筛选和在线状态的业务口径。

## Non-Functional Requirements
- **NFR-1**: 每项修复可独立回退，优先最小改动；不引入第三方依赖，不新增文档（本 Spec 工件除外）。
- **NFR-2**: 所有结论附命令、测试名、截图、AX 回读或源码行号；空 AX/空采样记为 `UNVERIFIED`，不得写成控件不存在或性能已达标。
- **NFR-3**: 性能前后对比必须使用同一 GitHub 工具集、同一窗口尺寸、外观和操作路径；没有采样时只报告代码机制，不报告 fps 或“丝滑”。
- **NFR-4**: 修改后重新构建并核对 `.app` 内实际资源；所有验证证据必须晚于最后一次业务代码改动。

## Constraints
- **Technical**: macOS SwiftUI/AppKit；仓库 `/Users/pcrzot/Projects/aio-mcp-server`；Python unittest 与 `scripts/run_swift_tests.sh`；构建 `./build_gui.sh`。
- **Business**: 保留现有未提交改动和并行会话工作；只处理本规格相关符号；不提交、不推送。
- **Dependencies**: 真实 App 验收依赖 KimiCU 定向 AX/截图；不可用时降级并明确记录。hub 日志与管理方法只用于只读核对，不重启服务。

## Assumptions
- 当前 `fcc7423` 之上的 GUI 改动是本轮修复基础；若审查快照后文件发生变化，先重新评估差异，不盲目覆盖。
- `tools.switch_help` 仍是有效产品文案；若用户明确要求删除，可改为清理文案而不恢复提示。
- 窗口可见区域钳制只处理离屏/负 origin，不改变窗口尺寸、平铺逻辑和动画时长。

## Acceptance Criteria

### AC-1: 工具行控件在完整 App 中真实生效
- **Type**: `rule`
- **Given**: 已构建并只重启 GUI，进入含多个工具的 GitHub 上游详情页。
- **When**: 分别点击一个工具的启用开关、并发胶囊并选择一个上限、描述展开按钮。
- **Then**: 开关状态与回读一致且出现对应 `admin/set_tool_enabled` 调用或服务端状态变化；limit 选择器打开、选择后行内值与 hub 真值一致；描述展开/收起。
- **Pass Condition**: 三类控件各至少一次完整成功证据；若失败，必须定位到动作未进入、请求失败或回滚中的具体阶段并修复后重验，不能用代码阅读替代。
- **Evidence**: 时间戳、工具名、操作前后 AX/截图、hub 只读日志或管理接口回读。

### AC-2: 帧动画不丢失真实内容、不重置详情页
- **Type**: `rule`
- **Given**: 停留在非首页上游详情，记录 selected、滚动位置和定时器/刷新状态。
- **When**: 正常完成一次帧动画，并连续触发重入及在动画中开始 live resize。
- **Then**: 动画结束后可点击的 SwiftUI 内容存在；仍停留在原上游，未无条件回首页；没有多套刷新定时器；重复操作不出现静态快照永久覆盖。
- **Pass Condition**: 正常、重入、取消/live resize 三条路径均有自动化回归或真实 App 操作证据；无法构造的时序标 `UNVERIFIED`，不得视为通过。
- **Evidence**: 窗口内容视图/代次测试、操作前后页面标识与 AX 树、截图。

### AC-3: 关闭后重开只保留一个主窗口
- **Type**: `rule`
- **Given**: 分别覆盖正常窗口与 fallback 窗口路径。
- **When**: 关闭/隐藏主窗口，再从菜单栏连续打开 3 次；重复两轮。
- **Then**: 可交互主窗口只有一个，窗口内只有一套 ContentView 刷新任务，旧窗口被复用或明确销毁。
- **Pass Condition**: 每轮记录 NSApp.windows 中主窗口标识/数量与 ContentView 实例或等效证据；数量始终为 1。
- **Evidence**: 窗口调试计数、AX 窗口列表、进程请求计数或临时测试输出。

### AC-4: 主窗口不会恢复到不可见区域
- **Type**: `rule`
- **Given**: 模拟或构造 `(-410,31)`、屏幕右侧外和屏幕下方外的窗口 frame。
- **When**: 执行打开/窗口定位逻辑。
- **Then**: 窗口标题栏和可拖动区域进入至少一个屏幕的 visibleFrame，尺寸不被改变；随后用户主动移动窗口时不被延迟任务抢回。
- **Pass Condition**: 三组异常坐标的几何测试通过，正常屏幕内坐标保持不变。
- **Evidence**: `tests/test_window_layout.swift` 或等效纯函数测试及一次真实屏幕截图。

### AC-5: resize 不把详情页撑宽
- **Type**: `rule`
- **Given**: 非首页详情页，根宽与详情列宽相差侧栏宽度。
- **When**: 连续改变窗口宽度并读取首页、ZStack、ScrollView/工具卡宽度。
- **Then**: 冻结首页与可见详情的布局宽度不超过详情 GeometryReader 宽度加 0.5pt；停止 resize 后无持续错位。
- **Pass Condition**: 新增/更新的几何断言通过；真实拖动时无右侧裁切证据或裁切在允许误差内。
- **Evidence**: 几何探针/测试、操作前后 AX frame 或截图。

### AC-6: 工具加载与帮助状态不串上游、不显示旧值
- **Type**: `rule`
- **Given**: 工具数大于首屏且存在同名工具的两个上游。
- **When**: 加载中切换上游；改变 limit 但保持胶囊宽度不变；再切回原上游并悬停同名工具。
- **Then**: 旧任务不再增加新上游可见行数；帮助缓存不跨上游复用；limit 变化后提示文本同步；开关原说明恢复或按明确产品决定清理。
- **Pass Condition**: 取消/代次、缓存隔离、文本刷新均有确定性测试；真实 App 至少验证一次切换和一次 limit 变化后的悬停。
- **Evidence**: Swift 测试、临时状态探针或 AX/截图回读。

### AC-7: 悬停更新与滚动性能达到可验证的改进要求
- **Type**: `rubric`
- **Dimension**: 高频状态隔离与同路径采样
- **Scale**: 1-5
- **Anchors**: 1 = 仍把 hoverPoint 写入整卡并导致全部行重建，且无采样；3 = 已隔离主要高频状态，代码探针证明行失效减少，但缺少完整 App 前后采样；5 = 气泡位置与行内容完全隔离，并有同机同数据同路径前后采样证明主要热点下降，功能无回归。
- **Pass Threshold**: >= 3；若要宣称“性能已解决”必须达到 5，否则只能报告局部改进和剩余未验项。
- **Evidence**: SwiftUI 失效探针、Instruments/sample（可得时）、相同 46 工具页面的操作记录与 CPU/采样文件。

### AC-8: 图标契约表达正确规格并全绿
- **Type**: `rule`
- **Given**: 当前 `ClientCatalog`、`IDEIconStyle`、图标资源和构建脚本。
- **When**: 运行图标资源、IDE icon style 与侧栏契约测试。
- **Then**: 每个目录 key 都有描述；深浅资源成对存在且可解码；qoder/qodercn/intl 断言符合 descriptor；未知与 `x-*` 兜底一致；不再要求已迁移到 `IDEIconStyle` 的内联旧映射。
- **Pass Condition**: 原两条失败测试及全部图标相关测试通过；不得仅删除断言或把错误现状写成规格。
- **Evidence**: 实际测试名、通过数、资源包清单和 qoder/qodercn 映射行号。

### AC-9: 全量回归与交付边界成立
- **Type**: `rule`
- **Given**: 所有修复完成后的最终工作树。
- **When**: 运行 Python 全量 unittest、`scripts/run_swift_tests.sh`、`./build_gui.sh` 和 `git diff --check`。
- **Then**: 全部通过或仅有与本改动无关且已逐项列明的既有失败；构建后的 `.app` 可启动，相关资源存在；最小窗口、侧栏锁宽和动画契约不回归。
- **Pass Condition**: 记录实际测试总数与输出；若存在失败，必须区分本轮回归与既有失败，不能宣称全绿。只重启 GUI，hub PID/启动时间保持不变。
- **Evidence**: 最终命令输出、hub 前后 PID/启动时间、GUI 构建时间、最终 `git status` 与相关 diff。

## Open Questions
- [ ] 首页/详情页“小板对齐”和完整品牌图标重绘是否仍需另开一轮？本规格默认不扩大到这两项；当前只处理已确认的契约与窗口/工具列表问题。

# AIOMCP 代码审查·总裁决

- 主审席：code-review-lead（只读抽查，不实施、不构建、不重启、不碰密钥）
- 日期：2026-12-13
- 仓库：`/Users/pcrzot/Projects/aio-mcp-server`
- 锚点：HEAD=`94fd13d`（`.git/refs/heads/main` 与 `.git/logs/HEAD` 末行一致；审查期间未再前进）。后端席锚 `e41d1bd` 的 Python 行号经抽查在当前 HEAD 逐行对得上（`94fd13d` 未动 Python）；前端席锚 `94fd13d`，行号逐条对得上。
- 输入：后端席报告（32 条：0 阻断／3 高／15 中／14 低）；前端席报告（18 条可证实：中 6／低 12；另 7 条存疑）。子项 B（secretcli）按派单不在本轮范围。

## 结论先行

1. **锚点与读数**：HEAD=`94fd13d`；后端 32 条（0/3/15/14）、前端 18 条（6/12）＋7 存疑，两份报告的行号本席抽查全部对得上；后端报告写「进程内桩实测」的 H2/H3/M9 在源码机制上成立（桩值本席未复跑）。
2. **裁决**：57 条缺陷条目 → 采纳 49、降级 1、驳回 0、存疑待验 7；另复核 5 项「已闭合」结论全部成立。
3. **优先级分布**：P0 0 条；P1 3 条（后端 H1 调度线程同步写 socket、H2 kill switch 非幂等、H3 滞留任务/互斥组不放）；P2 21 条；P3 26 条。
4. **两席没有互相冲突的结论**；重叠项（H3/M10、M3/L14、M4/M5/L11/L12、C2/C8、S6/S7 与 W-509）按源码合并成同一实施批次，见 §3 合并注。
5. **关键待验**：S1、S2、S6 判定为「部分成立」——代码状态机/机制成立，触发与真机表现未验；按条件列为 P1，验证方法见 §4，实证后按 P0/P1 处理。
6. **本轮只读**：未跑测试、未构建、未重启、未碰钥匙串；未执行 `git status`（本席无 shell 工具），HEAD 以 `.git` 引用与 reflog 为准。

## 1. 裁决表

裁决口径：**采纳**＝事实经源码抽查成立，按报告级别与优先级实施；**降级**＝事实成立但严重度/优先级下调；**驳回**＝事实不成立；**存疑待验**＝源码只能证实机制、不能证实触发或用户可见结果。

### 1.1 后端席（32 条）

| ID | 来源席／原文位置 | 裁决 | 理由（本席抽查证据） | 实施优先级 |
|---|---|---|---|---|
| B-H1 | 后端 H1；`server.py:745,768-770,824-826,4507-4514`；`http_transport.py:131-135,181-188` | 采纳 | 抽查确认：`Scheduler._loop` 在调度线程调 `notify_started/notify_update`（768-770、824-826），`Job.notify_*`（460-487）走到 `on_notification`→Unix `send` 的 `f.write+flush`（4507-4514，无超时）或 SSE `write_event/write_raw` 的 `wfile.write+flush`（131-135、181-188，无超时）。反压可把调度线程卡在写调用，机制成立；报告自述未做慢客户端注入。 | P1 |
| B-H2 | 后端 H2；`server.py:4290-4337`（关键 4310-4312） | 采纳 | 抽查 4295-4315：`target=True` 时无条件用当前 `u.enabled` 覆盖 `kill_switch_snapshot`；第一次开启已把全部 `enabled=False`（4313-4315），第二次开启快照即全 False，关闭后全部保持停用。与报告桩测结论一致；桩未复跑。 | P1 |
| B-H3 | 后端 H3；`server.py:779-792,1666-1676,4228-4233,4313-4315,3203-3210` | 采纳 | 抽查确认：`_pick_locked` 对 `ever_ready and not ready` 永久 `continue`（785-786）；`Upstream.stop` 只停进程不清队列（1666-1676）；admin 停用（4228-4231）与 kill switch（4313-4315）均不取消 waiting；`_prune_loop` 只清 `finished_at and >600`（3208-3210），排队 job 永无 `finished_at`。互斥组只在 finish/cancel 释放（818-819）。机制成立。 | P1 |
| B-M1 | 后端 M1；`shim.py:70-85,148-160,199-215` | 采纳 | 抽查确认：`fail_pending` 先 pop 再写错误信封（72-85）；`read_loop` 对终答帧只做「pending 归属」判断后 pop（199-209），但写 stdout 无条件（212-215）。同一 id「connection lost 错误帧＋真实终答」双终态窗口成立。 | P2 |
| B-M2 | 后端 M2；`server.py:748-777` | 采纳 | 抽查确认循环体无 try/except；777 `threading.Thread(...).start()` 若抛异常，job 已从 waiting 移除、未 finish，调度线程退出且无存活监控。 | P2 |
| B-M3 | 后端 M3；`http_transport.py:59-72,96-107,164-169,181-198` | 采纳 | 抽查确认 `_read_json` 以 `int(Content-Length)` 后 `rfile.read(n)`，无上限无超时（63-70）；SSE 会话 `queue.Queue()` 无界（165）、`sse_sessions` 无上限（168）；写流无 socket 超时（181-184）。 | P2 |
| B-M4 | 后端 M4；`http_transport.py:280,320-329,341-343,491-503` | 采纳 | 抽查确认 `session_id` 仅在响应有头时更新（363）；`start()`（320-329）与 `stop()`（491-503）都不清零；`_post` 对所有请求带旧头（341-342）。 | P2 |
| B-M5 | 后端 M5；`http_transport.py:394,408-446`；`server.py:1515-1519` | 采纳 | 抽查确认 SSE GET `urlopen(timeout=30)`（394），`for raw in resp`（412）每次读受同一 socket 超时；异常置 `ready=False`（445-452）；watchdog 用 `remote_rpc.is_alive()` 复核（1516-1519）。空闲健康流会被反复判死。 | P2 |
| B-M6 | 后端 M6；`auth.py:270-273,289-304`；`server.py:4403-4476` | 采纳 | 抽查确认 `pending[state]` 只存 verifier/cfg（273）；`finish(provider,…)` 用 `entry["cfg"]` 换 token 并写到入参 provider（289-304）；回调闭包固定注册时的 `provider/path`（4426-4428），`_oauth_srvs` 仅按 `(host,port)` 去重（4475）。 | P2 |
| B-M7 | 后端 M7；`auth.py:289-304,447-479` | 采纳 | 抽查确认 `finish` 不持 `_refresh_lock`（289-304 无锁）；`_save_tokens` 先写两个 keychain（459-465）再 upsert（469-479），无原子性/回滚。 | P2 |
| B-M8 | 后端 M8；`auth.py:184-201,289-304,447-479` | 采纳 | 抽查确认 `_read(for_write=True)` 抛异常（192-193），`all()` 吞成 `{}`（190-194）；`_save_tokens` 先写钥匙串后写记录，损坏时 token 已落库。 | P2 |
| B-M9 | 后端 M9；`server.py:2035,2049,2062` | 采纳 | 抽查确认 `limit` 先读（2035），`cp.communicate()` 全量回收（2049），事后 `_truncate`（2062）；读取阶段无上限。 | P2 |
| B-M10 | 后端 M10；`server.py:436,828-904,4543-4550` | 采纳 | 抽查确认 Job 有 `connection_id`（436）；连接 finally 只注销 `active_clients`（4543-4546）；排队 job 只能显式 cancel（828-904）。报告引「451-454」为 Job 字段，实际在 436，属引用 3-4 行偏差，事实不变。 | P2 |
| B-M11 | 后端 M11；`server.py:1051-1068,4188-4214` | 采纳 | 抽查确认 stdio token 只在进程启动时经 `_env()` 注入（1051-1068）；`set_enabled` 仅对 `not up.enabled` 走 auth/启动（4188），已启用直接 `save_config`（4234）。 | P2 |
| B-M12 | 后端 M12；`server.py:1899-1908` | 采纳 | 抽查确认 `save_config` 捕获一切异常只写一行日志，无返回/抛出；所有 admin 写操作仍回成功。 | P2 |
| B-M13 | 后端 M13；`server.py:4481-4484` | 采纳 | 抽查确认 `getpeereid` 异常时 `peer_uid = os.getuid()` 并继续放行（4481-4485）。fail-open 成立；socket 600 权限仍挡其他 uid，属安全纵深缺口。 | P2 |
| B-M14 | 后端 M14；`server.py:1696-1699,4904,4912-4917` | 采纳 | 抽查确认 `AioServer.__init__` 内 `open+json.load` 无保护（1696-1698）；`main()` 构造在 try 外（4904），只有 `server.start()` 被包（4912-4917）。 | P2 |
| B-M15 | 后端 M15；`shim.py:126-161`；`server.py:3541-3549,4517` | 采纳 | 抽查确认发送失败后重建连接并重发整行（137-147）；hub 对 `tools/call` 每请求起新线程（3541-3549），无 id 去重；Unix 读用 `for line in f`（4517），EOF 残行会被执行。窄窗口重复副作用机制成立。 | P2 |
| B-L1 | 后端 L1；`server.py:4375-4377` | 采纳 | 抽查确认 `admin/oauth_revoke` 只调 `oauth.revoke`，不 stop/重载上游。 | P3 |
| B-L2 | 后端 L2；`server.py:220-231` | 采纳 | 抽查确认 `os.makedirs` 后无 chmod；报告给出的 755/644 实机读数本席未复测（机制确认，权限实测未验）。 | P2 |
| B-L3 | 后端 L3；`server.py:1282,3203-3210` | 采纳 | 抽查确认 `LATE_TTL=900` 与 `_prune_loop` 600 秒清 TASKS 的口径冲突。 | P3 |
| B-L4 | 后端 L4；`server.py:3040-3058` | 采纳 | 抽查确认缺 ticket 只回普通文本 `result`，无 `isError`/`structuredContent.state`。 | P3 |
| B-L5 | 后端 L5；`server.py:2244-2255,2621-2680` | 采纳 | 抽查确认 `_upstream_for_tool` 有前缀反查（2251-2254）；`handle_call` 在路由前用它执行 auth/enabled/ready 检查（2621-2680）。 | P3 |
| B-L6 | 后端 L6；`server.py:2379-2423` | 采纳 | 抽查确认回给客户端的 `raw`（2410）与 `cause`（2409）原文未脱敏，脱敏只在 logger.emit 路径（2392-2398）。 | P3 |
| B-L7 | 后端 L7；`server.py:1051-1052,1885-1887,2089-2098` | 采纳 | 抽查确认子进程 env 用 `os.environ.copy()`（1052、2090）；HTTP token 可从 env（`AIO_MCP_TOKEN`/`AIO_MCP_HTTP_TOKEN_REF`，1885-1887）解析，随 env 传给子进程。 | P3 |
| B-L8 | 后端 L8；`server.py:1399-1448,4735-4751` | 采纳 | 抽查确认单上游 SIGTERM 1.0s＋SIGKILL 0.5s＋`wait(2)`（1420-1448）；停机顺序 `for u in upstreams: u.stop()`（4746-4747）。 | P3 |
| B-L9 | 后端 L9；`server.py:4403-4415,4474-4476` | 采纳 | 抽查确认 `(host,port)` 判重（4413）与 bind（4474）之间无锁；bind 失败异常未回滚 `auth_intent`/pending。 | P3 |
| B-L10 | 后端 L10；`server.py:3523-3530` | 采纳 | 抽查确认只有 `transport=="unix"` 才传 connection_id（3528-3529），HTTP 为 None 时 `cancel_by_request_id` 全局匹配。 | P3 |
| B-L11 | 后端 L11；`http_transport.py:362-368` | 采纳 | 抽查确认非 SSE 响应直接 `json.loads(resp.read())`（362-368），不判状态码/Content-Type；202/204/HTML 会抛 `JSONDecodeError`。 | P3 |
| B-L12 | 后端 L12；`http_transport.py:394-460` | 采纳 | 抽查确认 endpoint 30s 未到即 `raise`（456-460），此时 `stream_resp` 已置（399）、读线程已启动（454-455），该路径未关闭。 | P3 |
| B-L13 | 后端 L13；`shim.py:126-134,224-230` | 采纳 | 抽查确认 id 解析后不校验类型（129-134），直接作 `pending` 键（145）；`send_line` 只捕 OSError，TypeError 会冲穿主循环（224-230）。 | P3 |
| B-L14 | 后端 L14；`server.py:4517` | 采纳 | 抽查确认 Unix 读用 `for line in f`，无单行上限；与 M3 同属请求体无上限。 | P3 |

后端合计：采纳 32（P1×3、P2×16、P3×13）。

### 1.2 前端席（18 条）

| ID | 来源席／原文位置 | 裁决 | 理由（本席抽查证据） | 实施优先级 |
|---|---|---|---|---|
| F-C1 | 前端 C1；`gui/AIOMCPManager.swift:2172-2180` | 采纳 | 抽查 2178-2180：`nextFlip == nil` 时仍写 `ideNow = Date()`；与 2169-2171 注释「只在跨窗那一秒推进」相反，无下游时每秒整树重算。 | P2 |
| F-C2 | 前端 C2；`AIOMCPManager.swift:4561,4565-4581,5541-5558,5607`；`tests/test_detail_header_contract.py:57` | 采纳 | 抽查确认外框 `policyFieldWidth=116`（4561）、HStack 间距 4（5514）、左右内距 8（5604）、值组 `fixedSize`（5558）、箭头槽 16（5587/5594）。EN 标签「Timeout:」51.2＋值 36.1＋单位 6.5＋箭头 16＋5×4 间距＋16 内距＝133.8＞116；缩 0.7 仍 118.5。算术成立，像素表现未目视。测试 57 行钉死 116，会挡修复。 | P2 |
| F-C3 | 前端 C3；`AIOMCPManager.swift:43-52,5893,5943,5973` | **降级** | 事实成立：`ClickProbe` 定义 43-52，三处调用 5893/5943/5973 写 `/tmp/aio_click_probe.log`。但对用户可见功能无影响，主要是调试残留、每次点击磁盘 I/O 与内部工具名落 world-readable 临时文件；按派单口径（P3＝清理与体验优化）从报告中 P1 下调为 P3。 | P3 |
| F-C4 | 前端 C4；`AIOMCPManager.swift:5791-5810,6111` | 采纳 | 抽查确认 `.active` 只写 `hoverPoint`（5794-5795），只有 default 清 `hoverHelp`（5796-5797）；全文件无 `hoverHelp = 文案` 赋值，5813 `if let` 永不成立；`TEMP-HOVER-DISABLE` 注释在位。 | P2 |
| F-C5 | 前端 C5；`AIOMCPManager.swift:1784-1791,2488-2520,2540,2659,5215-5301`；`AIOMCPManagerApp.swift:315` | 采纳 | 抽查确认删除弹窗标题/按钮/正文中文写死（1784-1791）；右键菜单「退出 AIO MCP」写死（App 315）；侧栏 `sideTag(up.mode)` 与详情 `parts` 直接显示后端 token（2540、2659），而 L10n 已有 `policy.off/fifo/limit` 译文（L10n 91/223）。其余列出的教程/提示文案方向一致，未逐条复核。 | P2 |
| F-C6 | 前端 C6；`AIOMCPManager.swift:582,2004-2011,3872-3878,4649,5320-5322,5911-5921,6176-6180` | 采纳 | 抽查确认 `Brand.blue = (0.353,0.784,0.980)`＝#5AC8FA（582）；白图标压蓝玻璃（2004+2009）、生效筛选胶囊白字压蓝（3872+3878）、改名保存态白图标压蓝（4649+4654）。按 WCAG 计算白/蓝 1.9:1、白/#0B5FB0 6.4:1、黑/蓝 11.07:1，算术成立；真实玻璃像素未复核。 | P2 |
| F-C7 | 前端 C7；`AIOMCPManager.swift:4555,4744-4749,5607` | 采纳 | 抽查确认标题卡上下 padding 10×2（4744-4745），数字胶囊高 46（5607），而 header `minHeight/maxHeight=64`（4749）→ 内容 66，垂直溢出约 1pt/侧；4555 注释「28pt 高」已过期。 | P3 |
| F-C8 | 前端 C8；`AIOMCPManager.swift:5541-5558`（注释 5555） | 采纳 | 抽查确认值组 `.fixedSize(horizontal: true)`（5558），1→3600 宽度随内容变化，单位与箭头随动；5555 注释承诺「固定数字槽 40×20」，实现不符。 | P3 |
| F-C9 | 前端 C9；`AIOMCPManager.swift:5541,5550,5607-5610,5621,5642-5647` | 采纳 | 抽查确认显示 `Text(enabled ? text : "1")`（5541）但 AX 值用 `text`（5550）；`allowsHitTesting(enabled)`（5621）只挡鼠标；`step()`（5642-5647）无 `guard enabled`，AXPress 可写 `text` 并 `onCommit`。 | P3 |
| F-C10 | 前端 C10；`AIOMCPManager.swift:3612-3618,3905` | 采纳 | 抽查确认统计卡/`issues` 用实时 `calls`（3618、3613），`callsCard` 用 `frozenCalls ?? allRows`（3905）；冻结期间列表与统计/复制口径不一致。 | P3 |
| F-C11 | 前端 C11；`AIOMCPManager.swift:4024-4030,4172-4245` | 采纳 | 抽查确认 AX 翻页用 `/26` 近似（4026-4027），行高未钉 26（callRow 4172-4245 只有 padding 5）。 | P3 |
| F-C12 | 前端 C12；`AIOMCPManager.swift:289-302` | 采纳 | 抽查确认 `readClientCalls` 只用 `latestPath`（290），路径变化即清空 32MB 缓存重建（296-302）；跨零点调用历史短缺失。 | P3 |
| F-C13 | 前端 C13；`AIOMCPManagerApp.swift:168-174,361-368`；`gui/WindowLayout.swift:84-88` | 采纳 | 抽查确认 `configureWindow` 仅在 >1000 高或 >1600 宽时缩到 1100×820（171-174）；fallback 固定 1100×820（365-368）；`WindowLayout.contentSize` 已实现但开窗路径未用。小屏底部出屏机制成立，未真机复现。 | P3 |
| F-C14 | 前端 C14；多处（见右） | 采纳 | 抽查确认 `GlassSegmented` 无调用点（仅 5352 定义）、`HoverBubble` 无引用（6111）、`EmptyView()`（4667）、`readCachePrevPath` 只写不读（453/516/529）、`softTile/SoftTileModifier` 仅定义（716/809）；`minimumDetailTopInset` 无引用但实际值 -18（报告写 16，属笔误）。L10n「79 个死键」计数未复核。 | P3 |
| F-C15 | 前端 C15；`tests/test_detail_header_contract.py:57`；`test_sidebar_animation_contract.py:152-171`；`test_calls_list_contract.py:19-54` | 采纳 | 抽查确认测试钉死「policyFieldWidth: CGFloat = 116」（57 行）；仍断言已无调用者的 `GlassSegmented`／`matchedGeometryEffect`（152-171）；calls_list 测试只做正则片段（19-54），不校验 780 算术。 | P3 |
| F-C16 | 前端 C16；`AIOMCPManager.swift:5586,5593,5891,5869,5891`（示例） | 采纳 | 抽查确认 9pt 步进箭头（5586/5593）、10pt 工具标签（5891），全文件硬编码 `.system(size:)`；系统大字号无法带动。 | P3 |
| F-C17 | 前端 C17；`AIOMCPManager.swift:3911,4145-4168` | 采纳 | 抽查确认 `taskNotice` 只有 4145/4151/4156/4164/4168 写入，无清除路径；标题行提示会一直挂着。 | P3 |
| F-C18 | 前端 C18；`AIOMCPManager.swift:2086,2105-2125` | 采纳 | 抽查确认 `dimmed` 只改箭头 `Image` 的 `.opacity`（2110-2114）；`glassEffect` 在 opacity 之后叠加（2122），盘面不随之变淡。 | P3 |

前端合计：采纳 17（P2×5、P3×12）＋降级 1（C3，P1→P3）。

### 1.3 前端席存疑（7 条，单列不计入上表）

| ID | 来源席／原文位置 | 成立度 | 裁决 | 源码判断 | 条件优先级 |
|---|---|---|---|---|---|
| F-S1 | 前端 S1；`AIOMCPManager.swift:1736,1751-1765` | **部分成立** | 存疑待验 | `.id(i18n.lang)`（1736）会重建子树；`onAppear` 首行 `guard !didBootstrap`（1754），`didBootstrap` 首次后永不复位；`onDisappear` 停 3 个定时器并移除滑动监听（1762-1765）。若 onDisappear→onAppear 任一真实路径发生，定时器永久停：状态机缺重启分支是确定的，触发未实测。 | P1（若成立） |
| F-S2 | 前端 S2；`AIOMCPManager.swift:696-713,4410,4652,4756-4766` | **部分成立** | 存疑待验 | `WindowFrameReporter` 在 make/update 都 async `report`（701/706），回调写 `@State toggleFrameInWindow`（4410、4652）；`@State` 赋值不按等值短路，理论上每 runloop「更新→异步写 state→重算→updateNSView」回环。即使不回环，滚动后报告矩形过期是确定的：监听用旧矩形判「点别处」（4761），点对勾会被先取消再被按钮动作拉回编辑态。CPU/点击表现未实测。 | P1（若成立） |
| F-S3 | 前端 S3；`AIOMCPManager.swift:677-692,2307` | 部分成立（结构） | 存疑待验 | 侧栏是动态 `NSVisualEffectView .sidebar + behindWindow`（677-692），内容页是固定 `Brand.cardFill`（2307）；换壁纸/Reduce Transparency 时左右分家属结构冲突，视觉差异未截图。 | P2（若成立） |
| F-S4 | 前端 S4；`AIOMCPManager.swift:3861-3875,3919-3967` | 机制成立 | 存疑待验 | 胶囊 `frame(width:150)` 后再 `padding(.horizontal,11)`（3870/3874），4 枚＝688pt，加标签 62.65、尾距 4、4 道 6pt 间距＝778.65pt；卡片内宽约 779-780，余量 0.35–1.35pt。隐式 content margin 是否真裁未目视。 | P2（若成立） |
| F-S5 | 前端 S5；`AIOMCPManager.swift:734-773` 等 | 未证 | 存疑待验 | 玻璃层数与面积可从源码数出（首页多卡＋详情多胶囊），滚动帧率/能耗未测；471940b 只做视觉核对。 | P2（若成立） |
| F-S6 | 前端 S6；`AIOMCPManager.swift:1770-1774,2252-2256,2296,4304-4306` | **部分成立** | 存疑待验 | 主路径已切断：size 通知只认主窗口 identifier（1770-1774）。残余 (a) `ContentSizeBox` 初值 1100×820（4304-4306），首帧几何回调前 resize 会按 1100 宽钉一帧；(b) 钉高度用 `detailSizeBox.height`（2253），随后又加 top/bottom insets（2255-2256），动画期可向下溢出约 58pt。物理点击层仍未验收（交接件 §0.4）。 | P1（若成立） |
| F-S7 | 前端 S7；`AIOMCPManager.swift:4591-4752,4561,3645-3750`；`AIOMCPManagerApp.swift:193` | 未证 | 存疑待验 | App 在 193 行移除 `.resizable`，但 `WindowLayout.isTiled`/`WindowSizeNormalizer` 仍保留平铺处理；非 resizable 窗口被系统平铺后 header 最小约 604pt vs 内容宽 403pt 的溢出未实测。 | P3（若成立） |

## 2. 两席交叉／重复项合并与冲突裁定

| 合并组 | 涉及条目 | 处理 |
|---|---|---|
| 调度与队列回收 | B-H3、B-M10 | 同一套取消机制：先实现 `Scheduler.cancel_pool`，再扩展 `cancel_connection`；H3 的停用/上游停止/kill switch 触发与 M10 的连接断开触发共用 `_cancel_jobs_locked` 内核，按 H3 的 P1 先做，M10 同批补 P2。 |
| 请求体上限 | B-M3、B-L14 | 同一上限常量/两处入口（HTTP body 与 Unix 单行），一起改，避免只堵一头。 |
| 远端 HTTP 上游 | B-M4、B-M5、B-L11、B-L12 | 同一 `HttpUpstreamRpc` 生命周期批次；当前 HTTP `enabled=false`，全部潜伏，随启用远端一起修。 |
| OAuth 回调 | B-M6、B-M7、B-M8、B-L9 | 同一回调/存储链路；当前 live 仅 1 个 OAuth provider 且 github 为 static PAT，按「切回 OAuth 前必修」排 P2 后段。 |
| 数字控件宽度/抖动 | F-C2、F-C8 | 同一 `GlassNumberField` 批：先按语言放宽外框（C2），再给值+单位固定槽（C8）；测试同步改。 |
| 标题卡高度 | F-C7、F-C2 | 同一 header 布局批；改 padding/高度时一并验证 116→140/124 的整行最小宽。 |
| 窗口拉伸/尺寸 | F-S6、F-S7、前端 §3 第 5 条（W-509） | W-509 已确认未回潮；S6 残余与 S7 属同一窗口几何批：先补 `detailSizeBox` 初值/钉高扣 insets，再决定是否彻底去掉平铺分支。 |
| 定时器与 CPU | F-C1、F-S1 | S1 修好后 C1 仍会在无客户端时每秒整树重算；两处一起改，并在 `refreshClientCalls` 真变化时补一次 `ideNow`。 |

冲突意见：**0 条**。两席未对同一事实给出相反结论。仅发现两处报告笔误，均不影响条目成立：后端 M10 引用「server.py:451-454」实为 436 行附近的 Job 字段；前端 C14 称 `WindowLayout.minimumDetailTopInset` 为 16，实际值 -18。

## 3. 实施清单（按优先级，到文件:行号）

### P0（0 条）

本批没有「已实锤的数据错误/服务卡死/安全风险」到 P0 门；H1 若真机注入反压实锤调度停摆，应立即升 P0。

### P1（3 条代码 + 3 条条件验证）

| 编号 | 文件:行号 | 改法（一句话） |
|---|---|---|
| B-H1 | `server.py:745,768-770,824-826`；`http_transport.py:131-135,181-188`；`server.py:4507-4514` | 每连接（Unix/SSE）建容量有界发送队列＋独立写线程，`notify_*` 只 `put_nowait`（满则丢进度并计数），写线程失败/超时关连接；Unix `send` 设写超时并处理 `BlockingIOError`；禁止调度线程直接写 socket。 |
| B-H2 | `server.py:4295-4312` | `target == self.kill_switch` 直接返回现状；只在 `old is False and target is True` 采集快照；`kill_switch_snapshot` 非空不得被覆盖；关闭恢复成功后 `pop` 快照并在响应回 `snapshot_restored`。 |
| B-H3 | `server.py:779-792,1666-1676,4228-4233,4313-4315,3203-3210` | 新增 `Scheduler.cancel_pool(pool_name, reason)`：取消该池 waiting/reserved、置 `UPSTREAM_DOWN/UPSTREAM_DISABLED`、写 `finished_at`、释放 `group_owner`、`event.set()`、cv 外通知；在 `Upstream.stop`、admin 停用、kill switch 循环调用；补 `max_queue_age_sec`（默认 30 分钟）兜底。 |
| V-S1 | `AIOMCPManager.swift:1751-1765` | 实机验证：开窗→切 English→切回中文→停留 15s 看首页时间/PID 是否更新；关窗（红点）从菜单栏重开再观察；`sample <pid>` 看 Timer 回调。成立则把 `onAppear` 改为「首次 bootstrap 后无条件 `startTimers()` + `installScrollMonitor()`」（两者幂等）。 |
| V-S2 | `AIOMCPManager.swift:696-713,4652,4756-4766` | 实机验证：打开 GitHub 详情页 `sample <pid> 10` 看 CPU/`WindowFrameReporter.report` 栈；滚动详情页后点对勾，AX 读标题/按钮名是否在「保存名称/修改名称」间循环。成立则改用引用盒（写 rect 不触发视图更新）或 `.onGeometryChange`，并改用内容容器背景点击取消。 |
| V-S6 | `AIOMCPManager.swift:1770-1774,2252-2256,2296,4304-4306` | 实机验证：真实鼠标逐个点四个筛选胶囊＋选菜单项，5ms 采样主窗口/调用卡 frame；冷启动到首次详情页再采一遍。复现则 (a) `detailSizeBox` 初值改 `.zero` 且 `width>0` 才钉；(b) 钉高改为 `detailSizeBox.height - detailTopInset - detailBottomInset`（或动画期 padding 置 0）。 |

### P2（21 条）

| 编号 | 文件:行号 | 改法（一句话） |
|---|---|---|
| B-M1 | `shim.py:70-85,148-160,199-215` | 终态投递收口为单一状态机：`read_loop` 锁内 `pending.pop(id)` 成功才写 stdout；`fail_pending` 把 id 移入 `failed` 集合；旧连接迟到帧只记日志/丢弃。 |
| B-M2 | `server.py:748-777` | `_loop` 每轮 `try/except Exception` 包住：异常时把当前 job 置 error 并 `finish(job)`，写日志；`_health_loop` 检查 `scheduler.thread.is_alive()`，死了重建并记事件。 |
| B-M3 | `http_transport.py:59-72,96-107,164-169,181-198` | 加 `MAX_BODY_BYTES`（8–32MB）与非法 Content-Length 413；`self.connection.settimeout(...)`；SSE 会话数上限＋`created` 超时清理；会话队列 `maxsize`（如 256），满则关会话。 |
| B-M4 | `http_transport.py:280,320-329,341-343,491-503` | `stop()/start()` 开头清 `session_id` 与 `endpoint`；initialize 强制不带 session 头；`_rpc` 捕获 404/409 unknown session，清 id 后重放一次 initialize。 |
| B-M5 | `http_transport.py:394,408-446`；`server.py:1515-1519` | 建连超时 30s、读空闲阈值 5–10 分钟分开；`socket.timeout` 记一次后继续读，连续 N 次/超总时限才置 not ready；`is_alive` 用线程存活＋心跳时间戳。 |
| B-M6 | `auth.py:270-273,289-304`；`server.py:4403-4476` | `pending[state]` 增加 `provider` 字段；`finish` 校验并按 entry 的 provider 保存；回调注册 key 改为 `(host,port,path,provider)` 或单 handler 按 path 查 provider 表。 |
| B-M7 | `auth.py:289-304,447-479` | `finish` 与 `_save_tokens` 在 `with self._refresh_lock(provider)` 内执行；钥匙串两项写完再写记录，第二次失败回滚/保留旧记录并标记。 |
| B-M8 | `auth.py:184-201,289-304,447-479` | 解码失败把损坏文件备份 `oauth_records.json.corrupt-<ts>`，写 `auth_record_corrupt` 日志，向 GUI 回 `AUTH_STORE_CORRUPT`＋路径＋「重建空库」；记录写成功前不改钥匙串。 |
| B-M9 | `server.py:2035,2049,2062` | 改流式读取：两线程/`select` 边读边计数，任一管道超 limit 即停读并 `_reap_process_group`；或重定向临时文件只读前 limit 字节。 |
| B-M10 | `server.py:436,828-904,4543-4546` | 连接 finally 调 `scheduler.cancel_connection(connection_id,"client disconnected")`；HTTP 每个 MCP 会话分配 connection_id 并传给 job。 |
| B-M11 | `server.py:1051-1068,4188-4234` | OAuth 维护线程发现 `expiring` 时后台 refresh，成功后 `up.resume()+start_once()` 重建 env；`set_enabled` 对已启用且 expiring 的上游执行同一重载并在响应回 `reloaded`。 |
| B-M12 | `server.py:1899-1908` | `save_config` 返回 `(ok,error)` 或抛出；各 admin 分支响应加 `persisted:false`＋`persist_error`，GUI 显示未持久化。 |
| B-M13 | `server.py:4481-4484` | `getpeereid` 异常时记日志并 `conn.close(); return`（fail-closed）；仅平台不支持且 socket 600 时显式降级并写警告。 |
| B-M14 | `server.py:1696-1699,4904,4912-4917` | `main()` 先 try/except 包住 `AioServer(...)` 构造；失败用 `FALLBACK_LOG_DIR` 写 `startup_fatal`（异常类型＋配置路径）并打印 stderr。 |
| B-M15 | `shim.py:126-161`；`server.py:3541-3549` | 带 id 的请求禁止自动重发：首次 `sendall` 失败即回 `-32000 "delivery uncertain"`；通知（无 id）可重发；若要自动重试需 hub 端幂等键去重。 |
| B-L2 | `server.py:220-231,311-336` | 配置 `log_dir` 显式 `chmod 700`；日志文件用 `os.open(...,0o600)` 创建，启动时对当天已有文件 `chmod 600`。 |
| F-C1 | `AIOMCPManager.swift:2178-2180` | 改为仅在存在未来翻面点且 `now >= nextFlip-1` 时推进 `ideNow`；`refreshClientCalls` 检测到 `clientCalls` 真变化时补一次 `ideNow = Date()`。 |
| F-C2 | `AIOMCPManager.swift:4561,4584,5607`；`tests/test_detail_header_contract.py:57` | `policyFieldWidth` 按语言取值（EN 140／中文 124），保留 `fixedSize`；测试从「等于 116」改为「≥116 且等于当前常量/计算值」。 |
| F-C4 | `AIOMCPManager.swift:5791-5810,6111` | `.active` 分支改为 `hoverHelp = helpFrames.text(at: location)`（无命中置 nil），删除 `TEMP-HOVER-DISABLE`；若不要气泡则整段 hover/HelpBubble/HoverBubble 一并删除。 |
| F-C5 | `AIOMCPManager.swift:1784-1791,2488-2520,2540,2659,5215-5301`；`AIOMCPManagerApp.swift:315` | 新增并接入 `menu.quit`、`alert.delete.*`、`a11y.pin/unpin/delete`、`error.config_*`、`help.online/offline`、`addsheet.guide` 等键；`sideTag/parts` 用 `policy.off/fifo/limit` 映射 `up.mode`。 |
| F-C6 | `AIOMCPManager.swift:582,2004-2011,3872-3878,4649,5320-5322` | 新增 `Brand.actionBlue`（#0B5FB0）只用于白字/白图标的 tinted glass、生效筛选、保存态；或保留蓝底但白字改 `Color.black.opacity(0.85)`；失焦灰态改用深灰 tint。 |

### P3（26 条）

| 编号 | 文件:行号 | 改法（一句话） |
|---|---|---|
| B-L1 | `server.py:4375-4377` | revoke 后对该上游 `up.stop()` 并置 `enabled=False`，写审计日志；GUI 状态随之变停用。 |
| B-L3 | `server.py:1282,3203-3210` | prune 跳过 `timed_out_upstream is not None` 的 job（等迟到结果取走或 TTL 到期），或把 `LATE_TTL` 调到 ≤600。 |
| B-L4 | `server.py:3040-3058` | 缺失 ticket 置 `isError:true`、`structuredContent.state="missing"`；`aio_cancel` 对不存在 ticket 同处理。 |
| B-L5 | `server.py:2244-2255,2621-2680` | auth/ready 检查只在 `tool_owner(name)/find_route` 命中真实归属时执行；前缀只用于未知工具提示，不参与准入。 |
| B-L6 | `server.py:2379-2423` | 对 `raw` 与 `cause.detail` 应用 `_redact_text`，或构造错误信封时统一清洗。 |
| B-L7 | `server.py:1051-1052,2089-2098` | 子进程 env 剔除 `AIO_MCP_TOKEN`、`AIO_MCP_HTTP_TOKEN_REF` 及 `*_SECRET*`；注入变量只由 upstream `env` 白名单给出。 |
| B-L8 | `server.py:1399-1448,4735-4751` | 停机改为「先全部 SIGTERM → 统一短 deadline → 统一 SIGKILL」，或把单上游宽限降到 0.2–0.3 秒。 |
| B-L9 | `server.py:4409-4415,4474-4476` | 用锁保护 `_oauth_srvs` 的检查/创建；bind 失败回滚 `auth_intent`、删除 pending state，并回明确错误（含端口）。 |
| B-L10 | `server.py:3523-3530` | HTTP 为每个 MCP 会话分配 connection_id 并传入 job，取消按该 id 限定；裸 POST 保持显式全局语义。 |
| B-L11 | `http_transport.py:362-368` | 检查状态码与 Content-Type：空体/202 按通知语义返回；非 JSON 转 `HttpUpstreamError("bad response status=... content-type=...")`。 |
| B-L12 | `http_transport.py:394-460` | 抛错前关闭 `resp`、作废 `stream_gen`、`stream_resp=None`；`Upstream.start_once` 异常分支对 `remote_rpc` 也调用 `stop()`。 |
| B-L13 | `shim.py:126-145` | 登记 pending 前校验 `isinstance(rid,(str,int)) and not isinstance(rid,bool)`；非法 id 不登记、照常转发，由 hub 回 -32600。 |
| B-L14 | `server.py:4517` | 用 `readline(limit)` 或带计数读取；超限回 -32600 并断开；与 M3 的 body 上限对齐。 |
| F-C3 | `AIOMCPManager.swift:43-52,5893,5943,5973` | 删除 `ClickProbe` 枚举与三处 `ClickProbe.log(...)` 调用；如需诊断改 `#if DEBUG`＋显式环境变量开关，不写固定 `/tmp`。 |
| F-C7 | `AIOMCPManager.swift:4744-4749,4555` | 把 header `.padding(.vertical,10)` 改 9（46+18=64），或上限改 66/68 并同步首页 header；更新 4555 过期注释。 |
| F-C8 | `AIOMCPManager.swift:5555-5558` | 给值+单位组固定槽（如 `.frame(width:48,alignment:.trailing)`），`.fixedSize` 只留单位/箭头。 |
| F-C9 | `AIOMCPManager.swift:5541-5550,5621,5642` | 显示值与 AX 值用同一个 `shown = enabled ? text : "1"`；`.allowsHitTesting` 改 `.disabled(!enabled)` 或 `step/commit` 首行加 `guard enabled`。 |
| F-C10 | `AIOMCPManager.swift:3612-3618,3905` | body 里一次算 `displayRows = frozenCalls ?? calls`，`metrics/displayRows`、`issues`、复制全部统一用显示行；或把 caption 改成「实时统计（不受冻结影响）」。 |
| F-C11 | `AIOMCPManager.swift:4024-4030,4172-4245` | `callRow` 加 `.frame(height:26)` 把假设变事实；用 ScrollView 自身 geometry 取视口，或按首行 id `scrollTo`；`top` 用行 index。 |
| F-C12 | `AIOMCPManager.swift:289-302` | `readClientCalls` 复用 `recentLogPaths(limit:2)`，维护两个 path→offset 缓存；跨天把昨日尾部预载、不整段重置。 |
| F-C13 | `AIOMCPManagerApp.swift:168-174,361-368` | 用 `availableContentSize` 算 `WindowLayout.contentSize(preferred:1100×820, maximum:…)` 并 `setContentSize`；窗口最小尺寸约束用同一结果。 |
| F-C14 | `AIOMCPManager.swift:453,716,809,972,4667,5352,6111,649-653,733-790` | 删除死符号/死键（或把 `GlassSegmented` 恢复使用）；更新过期注释；`EmptyView()` 删除；`readCachePrevPath` 要么用于「已并入上一天」判据要么删除。 |
| F-C15 | `tests/test_detail_header_contract.py:57`；`test_sidebar_animation_contract.py:152-171`；`test_calls_list_contract.py:19-54` | 116 断言改为按语言计算/≥最小值；新增纯几何测试（track 求和、header 最小宽、筛选条最小内容宽）；删死代码断言。 |
| F-C16 | `AIOMCPManager.swift:5586,5593,5891` 等 | 元数据字号至少 11pt（`caption/.callout` 语义字号）；需要密度的用 `@ScaledMetric`。 |
| F-C17 | `AIOMCPManager.swift:3911,4145-4168` | 仿 `deleteNotice`：写入后 `.task(id: taskNotice)` 4 秒清空，或 `filterSignature` 变化/切页时清空。 |
| F-C18 | `AIOMCPManager.swift:2086,2110-2122` | 对 `Button` 整个 label（含玻璃盘面）加 `.opacity(dimmed ? 0.45 : 1)` 或按 `dimmed` 改 tint 为灰；保留 `.disabled` 的 AX 语义。 |

## 4. 存疑与未验单列（含验证方法）

### 4.1 存疑条目（与 §1.3 呼应）

1. **S1 定时器不重启（部分成立，条件 P1）**：状态机缺失已由源码确定（1736/1754/1762-1765）；触发路径（切语言 `.id` 重建、关窗重开、快照重挂）未实测。验证：开窗→切 English→切回→停留 15s 观察首页「最后活动/PID/时间」；关窗从菜单栏重开重复；`sample <pid>` 看 Timer 回调是否消失。成立后按 P1 修：`onAppear` 无条件 `startTimers()+installScrollMonitor()`（两者幂等）。
2. **S2 WindowFrameReporter 回环/帧过期（部分成立，条件 P1）**：每 runloop 回环是理论推导（`@State` 写不按等值短路）；滚动后帧过期是确定的代码事实（4761 用旧矩形）。验证：详情页 `sample <pid> 10` 看 CPU 与 report/updateNSView 栈；滚动后 AX 点对勾读标题/按钮名是否循环。成立后按 P1 改引用盒或 `.onGeometryChange`，并改用内容容器背景点击取消。
3. **S3 页底色 vs 侧栏材质（部分成立，条件 P2）**：结构冲突已核（677-692 动态材质 vs 2307 固定色）；浅色+深色壁纸/Reduce Transparency 未截图。验证：两侧同 y 像素对比、浅深色各一遍。
4. **S4 筛选条第 4 枚裁边（机制成立，条件 P2）**：源码算术 778.65pt vs 卡片内宽约 779-780，余量 0.35–1.35pt；隐式 content margin 未验。验证：浅/深色截图量第 4 枚右缘到卡片内缘像素；AX 读 contentSize/可见宽；真实鼠标横滚。
5. **S5 玻璃层性能（未证，条件 P2）**：层数/面积可从源码确认，帧率/能耗未测。验证：60+ 调用记录＋46 工具行，`sample`/`powermetrics`/KimiCU 录屏测滚动期掉帧，与 471940b 前构建对比。
6. **S6 点筛选胶囊拉伸残余（部分成立，条件 P1）**：主路径已切断（1770-1774）；残余 (a)(b) 已由 4304-4306/2253-2256 确认；WindowServer 物理点击层未覆盖。验证：真实鼠标点四个胶囊＋菜单项，5ms 采样主窗口/调用卡 frame；冷启动到详情页再采。复现则按 §3 V-S6 改。
7. **S7 平铺/窄宽溢出（未证，条件 P3）**：App 移除 `.resizable`（193），但平铺分支仍在；非 resizable 窗口能否被系统平铺未实测。验证：macOS「窗口→左半屏/铺满」尝试对 App 操作，AX 读 header/开关 frame；或测试里把 hosting view 强制 720×820 截图。

### 4.2 本轮未验（不是结论，逐项写明）

- **未跑任何测试**：后端 `python3 -m unittest discover -s tests`、前端 `run_swift_tests.sh` 均未执行（只读纪律＋会起临时 hub/构建）；测试是否全绿未知。
- **未构建、未重启应用、未操作 GUI**：KimiCU/截图/AX 均未做；交接件 §0.4 的「拉伸未复现」「浅色外观未验」「玻璃性能未验」继续挂着。
- **后端 live 安装副本哈希**：报告称 `~/.config/aisandbox/aio-mcp/` 与仓库 `server.py/shim.py/auth.py/http_transport.py` SHA-256 一致；本席无 shell 工具，未复跑哈希。
- **慢客户端反压（H1）**：报告自述未注入；本席只核到源码机制，未在真实 IDE/SSE 上制造反压。
- **shim 重复投递（M15/M1）**：未在真实 hub 制造「sendall 失败但请求已处理」；结论来自代码路径。
- **钥匙串 ACL**：未读写钥匙串，Security.framework 写/`security` CLI 读是否互通未验。
- **HTTP 面**：`enabled=false`，Bearer/SSE/streamable-http 边界全部未实测（M3/M4/M5/L11/L12 属潜伏）。
- **OAuth 多 provider/损坏库**：live 只有 github 且 static PAT，M6/M7/M8/M11 未在现网复现。
- **`git status`**：本席无 shell 工具，未执行；HEAD 由 `.git/refs/heads/main`＋reflog 确认，工作树内容与两报告引用行逐段一致。

## 5. 复核记录（本席实际读过什么、抽查多少、结果）

### 5.1 锚点

- `.git/HEAD` → `refs/heads/main`；`.git/refs/heads/main` = `94fd13d7f2d7535154553243e2429dd3aa3eb3ed`；`.git/logs/HEAD` 末行 = `94fd13d`（`fix(gui): 首页返回键空状态置灰禁用；中文表补 10 个键；默认语言跟随系统`）。
- 后端席锚 `e41d1bd`；其对 Python 的行号引用在当前 HEAD 全部对得上（抽查 32/32 条均命中同一逻辑行），可判定 `94fd13d` 未改动 Python，两席行号无需换算。

### 5.2 抽查条数与结果

| 范围 | 抽查数 | 结果 |
|---|---|---|
| 后端缺陷 | 32/32 条（每条至少核对一处核心源码行） | 全部成立；0 条与源码不符 |
| 后端「进程内桩」声明（H2/H3/M9） | 3/3 条机制核对 | 机制与报告一致；桩值本席未复跑 |
| 后端「57abc4f/f4282a6 已闭合」 | 2/2 提交 + 2 个测试用例 | `server.py:1352-1360` 双检、`shim.py:70-85/126-161/198-209` 归属判断与测试 `test_mcp_wire.py:712-761` 均在位；「已闭合」成立，重连投递语义遗留 M15/M1 另行采纳 |
| 前端可证实缺陷 | 18/18 条（C14 部分：死符号核 5 项，L10n 79 键计数未复） | 17 条完全成立；C14 成立但报告对 `minimumDetailTopInset` 数值有笔误（-18 写成 16） |
| 前端存疑 | 7/7 条 | S1/S2/S6 判定「部分成立」（机制确定、触发未验）；S3/S4 结构/算术成立但视觉未验；S5/S7 未证 |
| 「已闭合」复核 | 5/5 项 | 六列 780、启动冻结/2h 档、W-509 三处、两竞态提交、玻璃换方案非回潮全部复核一致 |

### 5.3 实际读取的源码区间（只读）

- 后端：`server.py` 410-495、700-910、1045-1075、1278-1288、1320-1395、1392-1448、1508-1526、1650-1710、1892-1917、2030-2075、2082-2107、2238-2260、2370-2430、2618-2688、3038-3066、3185-3225、3518-3560、4180-4245、4280-4345、4368-4380、4400-4480、4495-4560、4728-4758、4898-4928；`auth.py` 160-215、255-320、440-482；`http_transport.py` 50-220、255-355、350-505；`shim.py` 1-237。
- 前端：`gui/AIOMCPManager.swift` 35-60、280-345、670-720、1725-1805、1990-2020、2076-2130、2140-2210、2240-2310、3018-3050、3348-3380、3600-3640、3855-3895、3900-3970、3965-4010、4030-4075、4170-4255、4300-4312、4535-4620、4635-4675、4735-4775、5470-5530、5520-5630、5638-5665、5765-5820、5878-5992、6085-6115；`gui/AIOMCPManagerApp.swift` 160-180、300-375；`gui/WindowLayout.swift` 全文。
- 测试：`tests/test_detail_header_contract.py:45-64`；`tests/test_sidebar_animation_contract.py:145-179`；`tests/test_calls_list_contract.py` 全文；`tests/test_mcp_wire.py:700-765`。
- 只读验证：用 Grep 核对 `Brand.blue`/`hoverHelp`/`toggleFrameInWindow`/`GlassSegmented`/`taskNotice`/`AIO_MCP_TOKEN`/`policy.*`/`readCachePrevPath` 等符号及行号；未改任何源码、未执行 git 写操作、未起服务、未碰凭据。

### 5.4 裁决汇总

| 项目 | 数量 |
|---|---|
| 缺陷条目总数 | 57（后端 32＋前端 25，含 7 存疑） |
| 采纳 | 49（后端 32＋前端 17） |
| 降级 | 1（C3：P1→P3，调试残留） |
| 驳回 | 0 |
| 存疑待验 | 7（S1-S7；其中 S1/S2/S6 条件 P1） |
| 已闭合复核 | 5 项，全部采纳 |
| 优先级（缺陷条目） | P0=0；P1=3；P2=21；P3=26；另有 S1/S2/S6 条件 P1、S3/S4/S5 条件 P2、S7 条件 P3 |

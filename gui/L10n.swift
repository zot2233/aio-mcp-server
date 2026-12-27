import SwiftUI
import Foundation

enum AppLang: String, CaseIterable, Identifiable {
    case zh, en
    var id: String { rawValue }
}

/// 所有界面文案的唯一资源；键缺失时回显键名，不在代码里留中文兜底。
enum L10n {
    static var current: AppLang = .zh

    static func get(_ key: String, _ lang: AppLang) -> String {
        table[lang]?[key] ?? key
    }

    static let table: [AppLang: [String: String]] = [
        .zh: [
            "lang.zh": "中文", "lang.en": "English", "language": "语言",
            "home": "首页", "upstreams": "上游", "refresh": "刷新",
            "sidebar.toggle": "侧栏",
            "current": "当前",
            "close": "关闭", "cancel": "取消", "connected": "已连接", "disconnected": "未连接",
            "tools_mode": "%d 工具 · %@", "copy": "复制", "copy_all": "复制全部",
            "copied": "已复制", "back_home": "返回首页", "back": "返回", "enable": "启用",
            "list.sep": "、", "no_data": "—",

            "health.ok": "运行正常", "health.warn": "需要留意", "health.error": "存在异常",
            "health.help.ok": "全部上游 ready，队列为 0，近 30 分钟无 warn / error",
            "health.reason.errors": "近 30 分钟 %d 条 error / 拒绝调用",
            "health.reason.tool_warn": "工具失败警告 %d 次",
            "health.reason.consecutive": "连续失败 %d 次",
            "health.reason.auth": "上游鉴权失效",
            "health.reason.down": "上游掉线记录 %d 条",
            "health.reason.not_ready": "%d 个上游未 ready（%@）",
            "health.reason.queued": "队列等待 %d",
            "health.reason.running": "执行中 %d",
            "health.reason.warn": "近 30 分钟 %d 条 warn",
            "health.no_status": "中枢状态不可用",

            "metric.queued": "排队中", "metric.waiting": "等待调度",
            "metric.running": "执行中", "metric.global_limit": "全局并发上限 %@",
            "metric.recent_calls": "近 %d 次调用",
            "metric.issues": "异常", "metric.issues_caption": "与列表同窗的失败调用",
            "header.pid": "PID %d", "header.upstreams_tools": "%d 上游 · %d 工具",
            "header.last_activity": "最后活动 %@", "header.live": "· 实时 2s",

            "upstream.status": "上游状态", "upstream.ready_ratio": "就绪 %d / %d",
            "upstream.queue": "排队 %d", "upstream.active": "执行 %d",
            "upstream.tools": "%d 工具", "upstream.help": "查看 %@ 详情",
            "state.idle": "空闲", "state.busy": "占用", "state.failed": "失败", "state.off": "停用",
            "state.ready": "就绪", "state.not_ready": "未就绪",
            "a11y.select": "选择", "a11y.edit": "编辑",
            "a11y.increase": "增加", "a11y.decrease": "减少",
            "a11y.on": "开", "a11y.off": "关",

            "calls.title": "最近工具调用",
            "col.time": "时间", "col.tool": "工具", "col.upstream": "上游", "col.client": "下游",
            "col.duration": "耗时", "col.result": "结果",
            "client.unknown": "未知客户端",
            "downstream.title": "下游客户端", "downstream.sidebar": "下游客户端", "downstream.empty": "暂无调用记录",
            "downstream.calls": "%d 次调用", "downstream.process": "内置进程工具",
            "filter.conditions": "过滤条件", "filter.time": "时间", "filter.result": "结果",
            "filter.upstream": "上游", "filter.client": "下游", "filter.tool": "工具", "filter.duration": "耗时",
            "filter.all": "全部", "filter.minutes": "近 %d 分钟", "filter.hours": "近 %d 小时", "filter.native": "内部 native",
            "filter.slow": ">100ms", "filter.fast": "≤100ms", "filter.clear": "清空全部筛选条件",
            "result.ok": "成功", "result.fail": "失败",
            "call.queued_n": "排队 %d", "call.queued": "排队",
            "call.running": "执行", "call.failed": "异常", "call.info": "信息",
            "call.timeout_pending": "待取", "call.fetch_result": "取回",
            "call.fetch_result_help": "取回任务 #%d 的完整结果并复制",
            "call.result_copied": "任务 #%d 的完整结果已复制",
            "call.result_not_ready": "任务 #%d 的结果尚未到达",
            "calls.copy_help": "复制这条调用", "calls.empty": "暂无调用记录",

            "issues.title": "异常摘要", "issues.empty": "近 %d 条日志内无 warn / error",
            "issues.copy_help": "复制这条异常", "issues.copy_all_help": "复制全部异常摘要",
            "log.rejected": "调用被拒绝：%@", "log.queue_error": "排队执行失败",

            "detail.transport": "通道 %@ · 队列 %@", "detail.up_limit": "上游并发上限 %d",
            "detail.rename_help": "点击名称可修改显示名", "detail.rename_save": "保存名称",
            "detail.rename_edit": "修改名称",
            "detail.number_save": "保存",
            "detail.rename_empty": "名称不能为空，已恢复原名",
            "detail.rename_failed": "修改失败，已恢复原名",
            "stat.queue": "排队", "stat.running": "执行中",
            "stat.issues": "异常", "stat.waiting": "等待调度",
            "stat.limit": "并发上限 %d", "stat.window": "今天",
            "stat.issues_caption": "warn / error / 拒绝",
            "policy.title": "排队策略", "policy.mode": "模式",
            "policy.off": "直通", "policy.fifo": "串行", "policy.limit": "限流",
            "policy.concurrency_label": "最大并发", "policy.max_concurrency": "最大并发 %d", "policy.timeout": "超时",
            "policy.priority": "优先级", "policy.apply": "应用",
            // 2026-12-12 用户令：标题行三控件要更窄，标签用短名（顺序不变：并发→超时→优先）。
            "policy.conc_short": "并发", "policy.timeout_short": "超时", "policy.prio_short": "优先",
            "policy.current": "当前：%@，并发上限 %d，排队 %d，执行中 %d",
            "copy.socket": "复制 socket", "copy.http": "复制 HTTP 地址",
            "copy.token": "复制令牌", "copy.tag": "已复制 %@", "copy.token_done": "令牌已复制，30 秒后自动清空",
            "copy.failed": "复制失败，请检查中枢连接与授权配置",
            "tools.title": "工具与并发上限", "tools.hint": "上限取自最近排队事件",
            "tools.show_all": "展开全部 %d 个工具", "tools.show_less": "只显示前 5 个工具",
            "tools.limit": "并发 %d", "tools.limit_label": "并发",
            "tools.inherit": "自动", "tools.inherit_short": "自动",
            "tools.inherit_value": "自动 %d", "tools.inherit_help": "自动：未单独设置，当前实际上限 %d",
            "tools.clamped_help": "配置 %d，已被上游上限钳为 %d",
            "tools.switch_help": "关闭后不暴露给 IDE",
            "tools.description_expanded": "已展开", "tools.description_collapsed": "已收起",
            "tools.description_expand_help": "展开完整描述", "tools.description_collapse_help": "收起描述",
            "tools.upstream_off": "上游未就绪", "tools.upstream_off_help": "所属上游当前未就绪，调用会直接返回 UPSTREAM_NOT_READY；先在侧栏把上游重新拉起。",
            "tools.clamped": "已被限制为 %d（上限 %d）",
            "tools.saved_preview": "已写回后端",
            "tools.switch_failed": "写回失败，工具开关未生效",
            "tools.limit_failed": "写回失败，并发上限未生效",
            "duration.title": "最近调用耗时分布", "duration.count": "%d 次",
            "duration.avg": "平均", "duration.p95": "P95", "duration.max": "最长",
            "duration.empty": "本日志窗口内暂无该上游的调用记录",
            "detail.issues_title": "最近 warn / error", "detail.issues_count": "%d 条",
            "detail.issues_empty": "近 30 分钟无该上游的 warn / error",

            "oauth.title": "授权", "oauth.authorized": "已授权", "oauth.expiring": "将过期",
            "oauth.needs_reauth": "需重授权", "oauth.none": "未授权",
            "oauth.valid": "令牌有效期：%d 小时 %d 分",
            "oauth.begin": "授权 / 重新授权", "oauth.revoke": "撤销",
            "oauth.waiting": "等待授权完成…", "oauth.begin_failed": "无法打开授权页",

            "auth.pending_n": "待授权 %d", "auth.card_a11y": "%d/%d 就绪 · 待授权 %d",
            "auth.add": "添加授权", "auth.add_help": "填写上游凭据并保存到钥匙串",
            "auth.add_title": "添加授权", "auth.upstream_label": "上游",
            "auth.custom_option": "自定义名称…", "auth.custom_placeholder": "自定义名称（如 tencent-docs）",
            "auth.token_label": "凭据", "auth.token_placeholder": "粘贴令牌 / 凭据",
            "auth.token_hint": "保存到钥匙串 aio-mcp/%@-access（与现有授权同一套存储），保存后立即重查该上游状态。",
            "auth.save": "保存", "auth.saving": "正在保存并重查…",
            "auth.saved_ready": "已保存到钥匙串并重查：%@ 已就绪",
            "auth.saved_not_ready": "已保存到钥匙串并重查：%@ 仍未就绪",
            "auth.saved_custom": "已保存到钥匙串：%@",
            "auth.empty_token": "请填写凭据", "auth.invalid_target": "请选择上游或填写自定义名称",
            "auth.invalid_name": "自定义名称只能包含字母、数字、点、下划线和连字符（1–64 位）",

            "downstream.red_dot_help": "红点：近 5 分钟内有下游 IDE 活跃", "downstream.device": "本机：%@",
            "hub.socket_failed": "socket 连接失败",
            "hub.status_failed": "读取中枢状态失败，界面可能显示旧数据",
            "hub.tools_failed": "读取工具目录失败，界面可能显示旧数据",
            "hub.not_running": "中枢未运行或 socket 不可达",
            "hub.not_connected": "未连接中枢", "hub.timeout": "请求超时",
            "hub.encode_failed": "请求编码失败",
            "add.help": "添加 MCP", "addsheet.title": "添加 MCP · 接入教程",
            "copy.fulltext": "复制全文", "label_colon": "：",
            // 2026-12-13 审查补口：这 10 个键此前只有英文表，中文界面按 L10n.get 的
            // 「键缺失回显键名」口径会把 detail.summary.status 这类原文直接画到界面上。
            "detail.summary.upstream": "上游：%@",
            "detail.summary.status": "状态：%@ · 启用=%@ · 就绪=%@",
            "detail.summary.transport": "通道：%@ · 队列 %@ · 上限 %d · 超时 %ds · 优先级 %d",
            "detail.summary.realtime": "实时：排队 %d · 执行 %d · 工具 %d",
            "detail.summary.duration": "耗时：%d 次 · 平均 %@ · P95 %@ · 最长 %@",
            "detail.summary.tools": "工具：",
            "detail.summary.tool": "  - %@（上限 %d）",
            "detail.summary.issues": "最近 warn / error：",
            "copy.summary": "复制摘要", "copy.summary_help": "复制上游摘要",
            "detail.missing": "无法打开上游：%@",
            "detail.missing_hint": "该上游不在当前状态列表里，请刷新后重试。",
            "menu.quit": "退出 AIO MCP",
            "delete.title": "删除 MCP 条目？", "delete.confirm": "删除",
            "delete.body": "将立即停用并从在役 upstreams.json 移除「%@」，同时通知下游刷新工具表。原文件会先备份到配置同目录。",
            "delete.failed_title": "删除 MCP 失败",
            "delete.done": "已删除 %@；备份：%@", "delete.failed": "删除失败：%@",
            "error.config_invalid": "配置结构不符合预期", "error.config_missing": "未找到条目 %@",
            "auth.store_corrupt": "授权记录库损坏，已隔离备份：%@。请重新授权以重建记录。",
            "auth.save_failed": "令牌保存失败：%@",
            "a11y.pin": "置顶", "a11y.unpin": "取消置顶", "a11y.delete": "删除 MCP 条目",
        ],
        .en: [
            "lang.zh": "中文", "lang.en": "English", "language": "Language",
            "home": "Home", "upstreams": "Upstreams", "refresh": "Refresh",
            "sidebar.toggle": "Sidebar",
            "current": "Current",
            "close": "Close", "cancel": "Cancel", "connected": "Connected", "disconnected": "Disconnected",
            "tools_mode": "%d tools · %@", "copy": "Copy", "copy_all": "Copy all",
            "copied": "Copied", "back_home": "Back to Home", "back": "Back", "enable": "Enabled",
            "list.sep": ", ", "no_data": "—",

            "health.ok": "All systems normal", "health.warn": "Needs attention",
            "health.error": "Errors detected",
            "health.help.ok": "All upstreams ready, queue empty, no warn / error in 30 min",
            "health.reason.errors": "%d errors / rejected calls in last 30 min",
            "health.reason.tool_warn": "%d tool failure warning(s)",
            "health.reason.consecutive": "%d consecutive failures",
            "health.reason.auth": "Upstream auth expired",
            "health.reason.down": "%d upstream disconnect records",
            "health.reason.not_ready": "%d upstreams not ready (%@)",
            "health.reason.queued": "%d queued",
            "health.reason.running": "%d running",
            "health.reason.warn": "%d warnings in last 30 min",
            "health.no_status": "Hub status unavailable",

            "metric.queued": "Queued", "metric.waiting": "Waiting for dispatch",
            "metric.running": "Running", "metric.global_limit": "Global limit %@",
            "metric.recent_calls": "Last %d calls",
            "metric.issues": "Issues", "metric.issues_caption": "Failed calls · same window as list",
            "header.pid": "PID %d", "header.upstreams_tools": "%d upstreams · %d tools",
            "header.last_activity": "Last activity %@", "header.live": "· live 2s",

            "upstream.status": "Upstream status", "upstream.ready_ratio": "Ready %d / %d",
            "upstream.queue": "%d queued", "upstream.active": "%d running",
            "upstream.tools": "%d tools", "upstream.help": "Open %@ details",
            "state.idle": "Idle", "state.busy": "Busy", "state.failed": "Failed", "state.off": "Off",
            "state.ready": "Ready", "state.not_ready": "Not ready",
            "a11y.select": "Select", "a11y.edit": "Edit",
            "a11y.increase": "Increase", "a11y.decrease": "Decrease",
            "a11y.on": "On", "a11y.off": "Off",

            "calls.title": "Recent tool calls",
            "col.time": "Time", "col.tool": "Tool", "col.upstream": "Upstream", "col.client": "Client",
            "col.duration": "Duration", "col.result": "Result",
            "client.unknown": "Unknown client",
            "downstream.title": "Downstream clients", "downstream.sidebar": "Downstream clients", "downstream.empty": "No calls yet",
            "downstream.calls": "%d calls", "downstream.process": "Built-in process tools",
            "filter.conditions": "Filters", "filter.time": "Time", "filter.result": "Result",
            "filter.upstream": "Upstream", "filter.client": "Client", "filter.tool": "Tool", "filter.duration": "Duration",
            "filter.all": "All", "filter.minutes": "Last %d min", "filter.hours": "Last %d h", "filter.native": "Native",
            "filter.slow": ">100ms", "filter.fast": "≤100ms", "filter.clear": "Clear all filters",
            "result.ok": "OK", "result.fail": "Failed",
            "call.queued_n": "Queued %d", "call.queued": "Queued",
            "call.running": "Running", "call.failed": "Error", "call.info": "Info",
            "call.timeout_pending": "Pending", "call.fetch_result": "Fetch",
            "call.fetch_result_help": "Fetch and copy the full result of task #%d",
            "call.result_copied": "Full result of task #%d copied",
            "call.result_not_ready": "Result for task #%d is not ready",
            "calls.copy_help": "Copy this call", "calls.empty": "No calls yet",

            "issues.title": "Recent issues", "issues.empty": "No warn / error in last %d log lines",
            "issues.copy_help": "Copy this issue", "issues.copy_all_help": "Copy all issues",
            "log.rejected": "Call rejected: %@", "log.queue_error": "Queued execution failed",

            "detail.transport": "Transport %@ · Queue %@", "detail.up_limit": "Upstream limit %d",
            "detail.rename_help": "Click the name to rename", "detail.rename_save": "Save name",
            "detail.rename_edit": "Rename",
            "detail.number_save": "Save",
            "detail.rename_empty": "Name cannot be empty, reverted",
            "detail.rename_failed": "Rename failed, reverted",
            "stat.queue": "Queued", "stat.running": "Running",
            "stat.issues": "Issues", "stat.waiting": "Waiting for dispatch",
            "stat.limit": "Limit %d", "stat.window": "Today",
            "stat.issues_caption": "warn / error / rejected",
            "policy.title": "Queue policy", "policy.mode": "Mode",
            "policy.off": "off", "policy.fifo": "fifo", "policy.limit": "limit",
            "policy.concurrency_label": "Concurrent", "policy.max_concurrency": "Concurrent %d", "policy.timeout": "Timeout",
            "policy.priority": "Priority", "policy.apply": "Apply",
            "policy.conc_short": "Conc", "policy.timeout_short": "Timeout", "policy.prio_short": "Prio",
            "policy.current": "Current: %@, limit %d, queued %d, running %d",
            "copy.socket": "Copy socket", "copy.http": "Copy HTTP address",
            "copy.token": "Copy token", "copy.tag": "Copied %@", "copy.token_done": "Token copied, auto-clears in 30s",
            "copy.failed": "Copy failed; check the hub connection and authorization settings",
            "tools.title": "Tools & concurrency", "tools.hint": "Limits from latest queue events",
            "tools.show_all": "Show all %d tools", "tools.show_less": "Show first 5 only",
            "tools.limit": "Limit %d", "tools.limit_label": "Limit",
            "tools.inherit": "auto", "tools.inherit_short": "auto",
            "tools.inherit_value": "auto %d", "tools.inherit_help": "auto; effective limit %d",
            "tools.clamped_help": "Configured %d, clamped to upstream limit %d",
            "tools.switch_help": "Turn off to hide from the IDE",
            "tools.description_expanded": "Expanded", "tools.description_collapsed": "Collapsed",
            "tools.description_expand_help": "Show full description", "tools.description_collapse_help": "Collapse description",
            "tools.upstream_off": "Upstream offline", "tools.upstream_off_help": "Its upstream is not ready; calls return UPSTREAM_NOT_READY. Restart the upstream first.",
            "tools.clamped": "Clamped to %d (limit %d)",
            "tools.saved_preview": "Saved to backend",
            "tools.switch_failed": "Write-back failed; tool switch not applied",
            "tools.limit_failed": "Write-back failed; concurrency limit not applied",
            "duration.title": "Recent duration distribution", "duration.count": "%d calls",
            "duration.avg": "Avg", "duration.p95": "P95", "duration.max": "Max",
            "duration.empty": "No calls for this upstream in this log window",
            "detail.issues_title": "Recent warn / error", "detail.issues_count": "%d",
            "detail.issues_empty": "No warn / error for this upstream in 30 min",
            "detail.summary.upstream": "Upstream: %@",
            "detail.summary.status": "Status: %@ · enabled=%@ · ready=%@",
            "detail.summary.transport": "Transport: %@ · queue %@ · limit %d · timeout %ds · priority %d",
            "detail.summary.realtime": "Live: queued %d · running %d · tools %d",
            "detail.summary.duration": "Duration: %d calls · avg %@ · P95 %@ · max %@",
            "detail.summary.tools": "Tools:", "detail.summary.tool": "  - %@ (limit %d)",
            "detail.summary.issues": "Recent warn / error:",
            "copy.summary": "Copy summary", "copy.summary_help": "Copy upstream summary",

            "oauth.title": "Authorization", "oauth.authorized": "Authorized",
            "oauth.expiring": "Expiring", "oauth.needs_reauth": "Needs re-auth",
            "oauth.none": "Not authorized",
            "oauth.valid": "Token valid: %d h %d min",
            "oauth.begin": "Authorize", "oauth.revoke": "Revoke",
            "oauth.waiting": "Waiting for authorization…", "oauth.begin_failed": "Could not open authorization page",

            "auth.pending_n": "Pending %d", "auth.card_a11y": "%d/%d ready · %d pending",
            "auth.add": "Add auth", "auth.add_help": "Enter an upstream credential and save it to Keychain",
            "auth.add_title": "Add Authorization", "auth.upstream_label": "Upstream",
            "auth.custom_option": "Custom name…", "auth.custom_placeholder": "Custom name (e.g. tencent-docs)",
            "auth.token_label": "Credential", "auth.token_placeholder": "Paste token / credential",
            "auth.token_hint": "Saved to Keychain aio-mcp/%@-access (same store as existing authorizations); the upstream status is rechecked right after saving.",
            "auth.save": "Save", "auth.saving": "Saving and rechecking…",
            "auth.saved_ready": "Saved to Keychain and rechecked: %@ is ready",
            "auth.saved_not_ready": "Saved to Keychain and rechecked: %@ is still not ready",
            "auth.saved_custom": "Saved to Keychain: %@",
            "auth.empty_token": "Enter a credential", "auth.invalid_target": "Select an upstream or enter a custom name",
            "auth.invalid_name": "Custom name must be 1–64 letters, digits, dot, underscore or hyphen",

            "downstream.red_dot_help": "Red dot: a downstream IDE was active within the last 5 min",
            "downstream.device": "This Mac: %@",
            "hub.socket_failed": "socket connection failed",
            "hub.status_failed": "Failed to read hub status; the UI may show stale data",
            "hub.tools_failed": "Failed to read the tool catalog; the UI may show stale data",
            "hub.not_running": "Hub is not running or socket is unreachable",
            "hub.not_connected": "Not connected to hub", "hub.timeout": "Request timed out",
            "hub.encode_failed": "Failed to encode request",
            "add.help": "Add MCP", "addsheet.title": "Add MCP · Setup Guide",
            "copy.fulltext": "Copy full text", "label_colon": ": ",
            "detail.missing": "Cannot open upstream: %@",
            "detail.missing_hint": "This upstream is not in the current status list. Refresh and try again.",
            "menu.quit": "Quit AIO MCP",
            "delete.title": "Delete MCP entry?", "delete.confirm": "Delete",
            "delete.body": "This immediately disables \"%@\", removes it from the active upstreams.json, and notifies downstream clients to refresh their tool list. The file is backed up in the config directory first.",
            "delete.failed_title": "Delete MCP failed",
            "delete.done": "Deleted %@; backup: %@", "delete.failed": "Delete failed: %@",
            "error.config_invalid": "Unexpected config structure", "error.config_missing": "Entry %@ not found",
            "auth.store_corrupt": "Auth record store was corrupt; quarantined backup: %@. Re-authorize to rebuild it.",
            "auth.save_failed": "Token save failed: %@",
            "a11y.pin": "Pin", "a11y.unpin": "Unpin", "a11y.delete": "Delete MCP entry",
        ],
    ]
}

extension L10n {
    /// 首次启动的界面语言：跟随系统首选语言列表。
    /// 与密钥管家（secretcli）2026-12-13 的口径一致——首选列表里只要有中文就用中文
    /// （本机首选 en-US、次选 zh-Hans-US，用户口径视为中文系统）；列表里没有中文时用英文。
    /// 纯函数，Locale 由调用方传入，便于 tests/test_l10n.swift 直接断言。
    static func defaultLang(preferredLanguages: [String] = Locale.preferredLanguages) -> AppLang {
        let prefs = preferredLanguages.map { $0.lowercased() }
        if prefs.contains(where: { $0.hasPrefix("zh") }) { return .zh }
        return .en
    }
}

func T(_ key: String, _ args: CVarArg...) -> String {
    let format = L10n.get(key, L10n.current)
    return args.isEmpty ? format : String(format: format, arguments: args)
}

final class LangState: ObservableObject {
    static let storageKey = "aio.gui.lang"

    @Published var lang: AppLang {
        didSet {
            L10n.current = lang
            UserDefaults.standard.set(lang.rawValue, forKey: Self.storageKey)
            UserDefaults.standard.synchronize()   // 立即落盘，重建 app 后语言不回退
        }
    }

    init() {
        // 用户显式选过就用用户的；没有记录才跟随系统语言（不再无条件钉中文）。
        if let saved = UserDefaults.standard.string(forKey: Self.storageKey),
           let value = AppLang(rawValue: saved) {
            lang = value
            L10n.current = value
            return
        }
        let value = L10n.defaultLang()
        lang = value
        L10n.current = value
    }
}

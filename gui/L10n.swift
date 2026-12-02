import SwiftUI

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
            "home": "首页", "upstreams": "上游", "logs": "日志", "refresh": "刷新",
            "current": "当前",
            "close": "关闭", "connected": "已连接", "disconnected": "未连接",
            "tools_mode": "%d 工具 · %@", "copy": "复制", "copy_all": "复制全部",
            "copied": "已复制", "back_home": "返回首页", "enable": "启用",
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
            "metric.success": "成功率", "metric.recent_calls": "近 %d 次调用",
            "metric.issues": "异常", "metric.issues_caption": "近 30 分钟 warn / error / 拒绝",
            "header.pid": "PID %d", "header.upstreams_tools": "%d 上游 · %d 工具",
            "header.last_activity": "最后活动 %@", "header.live": "· 实时 2s",

            "upstream.status": "上游状态", "upstream.ready_ratio": "就绪 %d / %d",
            "upstream.queue": "排队 %d", "upstream.active": "执行 %d",
            "upstream.tools": "%d 工具", "upstream.help": "查看 %@ 详情",
            "state.idle": "空闲", "state.busy": "占用", "state.failed": "失败", "state.off": "停用",

            "calls.title": "最近工具调用", "calls.autofollow": "%d 条",
            "col.time": "时间", "col.tool": "工具", "col.upstream": "上游",
            "col.duration": "耗时", "col.result": "结果",
            "downstream.title": "下游客户端", "downstream.sidebar": "下游 IDE", "downstream.empty": "暂无调用记录",
            "downstream.calls": "%d 次调用",
            "filter.conditions": "过滤条件", "filter.time": "时间", "filter.result": "结果",
            "filter.upstream": "上游", "filter.tool": "工具", "filter.duration": "耗时",
            "filter.all": "全部", "filter.minutes": "近 %d 分钟", "filter.native": "内部 native",
            "filter.slow": ">100ms", "filter.fast": "≤100ms", "filter.clear": "清空全部筛选条件",
            "filter.focus_help": "聚焦筛选（⌘F）",
            "calls.select_help": "↑/↓ 选中 · Enter 打开该上游 · ⌘C 复制选中条",
            "result.ok": "成功", "result.fail": "失败",
            "call.queued_n": "排队 %d", "call.queued": "排队",
            "call.running": "执行", "call.failed": "异常", "call.info": "信息",
            "calls.copy_help": "复制这条调用", "calls.empty": "暂无调用记录",

            "issues.title": "异常摘要", "issues.empty": "近 %d 条日志内无 warn / error",
            "issues.copy_help": "复制这条异常", "issues.copy_all_help": "复制全部异常摘要",
            "log.rejected": "调用被拒绝：%@", "log.queue_error": "排队执行失败",

            "detail.transport": "通道 %@ · 队列 %@", "detail.up_limit": "上游并发上限 %d",
            "detail.rename_help": "点击名称可修改显示名",
            "detail.rename_empty": "名称不能为空，已恢复原名",
            "detail.rename_failed": "修改失败，已恢复原名",
            "stat.queue": "排队", "stat.running": "执行中", "stat.recent": "调用",
            "stat.issues": "异常", "stat.waiting": "等待调度",
            "stat.limit": "并发上限 %d", "stat.window": "今天",
            "stat.issues_caption": "warn / error / 拒绝",
            "policy.title": "排队策略", "policy.mode": "模式",
            "policy.off": "直通", "policy.fifo": "串行", "policy.limit": "限流",
            "policy.concurrency_label": "最大并发", "policy.max_concurrency": "最大并发 %d", "policy.timeout": "超时",
            "policy.priority_help": "队列优先级 1~7：数字越小越先执行（1 最高、7 最低），相同按入队顺序。",
            "policy.priority": "优先级", "policy.apply": "应用",
            "policy.current": "当前：%@，并发上限 %d，排队 %d，执行中 %d",
            "copy.socket": "复制 socket", "copy.http": "复制 HTTP 地址",
            "copy.token": "复制令牌", "copy.tag": "已复制 %@", "copy.token_done": "令牌已复制",
            "tools.title": "工具与并发上限", "tools.hint": "上限取自最近排队事件",
            "tools.limit": "并发 %d", "tools.limit_label": "并发",
            "tools.switch_help": "关闭后不暴露给 IDE",
            "tools.row_help": "点击查看完整工具说明（Enter）",
            "tools.sheet.upstream": "上游", "tools.sheet.limit": "当前并发",
            "tools.select_help": "↑/↓ 选中工具 · Enter 查看说明 · ⌘C 复制选中工具",
            "tools.clamped": "已被限制为 %d（上限 %d）",
            "tools.saved_preview": "已更新（预览，未写后端）",
            "duration.title": "最近调用耗时分布", "duration.count": "%d 次",
            "duration.avg": "平均", "duration.p95": "P95", "duration.max": "最长",
            "duration.empty": "本日志窗口内暂无该上游的调用记录",
            "detail.issues_title": "最近 warn / error", "detail.issues_count": "%d 条",
            "detail.issues_empty": "近 30 分钟无该上游的 warn / error",

            "oauth.title": "授权", "oauth.authorized": "已授权", "oauth.expiring": "将过期",
            "oauth.needs_reauth": "需重授权", "oauth.none": "未授权",
            "oauth.valid": "令牌有效期：%d 小时 %d 分",
            "oauth.begin": "授权 / 重新授权", "oauth.revoke": "撤销",

            "logs.title": "运行日志", "logs.count": "%d 行", "logs.search_placeholder": "搜索日志…",
            "logs.select_help": "↑/↓ 选中 · Enter 或 ⌘C 复制选中行 · ⌘F 搜索",
            "downstream.red_dot_help": "红点：近 5 分钟内有下游 IDE 活跃", "downstream.device": "本机：%@",
            "hub.socket_failed": "socket 连接失败",
            "hub.not_running": "中枢未运行或 socket 不可达",
            "hub.not_connected": "未连接中枢", "hub.timeout": "请求超时",
            "hub.encode_failed": "请求编码失败",
        ],
        .en: [
            "lang.zh": "中文", "lang.en": "English", "language": "Language",
            "home": "Home", "upstreams": "Upstreams", "logs": "Log", "refresh": "Refresh",
            "current": "Current",
            "close": "Close", "connected": "Connected", "disconnected": "Disconnected",
            "tools_mode": "%d tools · %@", "copy": "Copy", "copy_all": "Copy all",
            "copied": "Copied", "back_home": "Back to Home", "enable": "Enabled",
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
            "metric.success": "OK", "metric.recent_calls": "Last %d calls",
            "metric.issues": "Issues", "metric.issues_caption": "warn / error · 30 min",
            "header.pid": "PID %d", "header.upstreams_tools": "%d upstreams · %d tools",
            "header.last_activity": "Last activity %@", "header.live": "· live 2s",

            "upstream.status": "Upstream status", "upstream.ready_ratio": "Ready %d / %d",
            "upstream.queue": "%d queued", "upstream.active": "%d running",
            "upstream.tools": "%d tools", "upstream.help": "Open %@ details",
            "state.idle": "Idle", "state.busy": "Busy", "state.failed": "Failed", "state.off": "Off",

            "calls.title": "Recent tool calls", "calls.autofollow": "%d",
            "col.time": "Time", "col.tool": "Tool", "col.upstream": "Upstream",
            "col.duration": "Duration", "col.result": "Result",
            "downstream.title": "Downstream clients", "downstream.sidebar": "Downstream IDEs", "downstream.empty": "No calls yet",
            "downstream.calls": "%d calls",
            "filter.conditions": "Filters", "filter.time": "Time", "filter.result": "Result",
            "filter.upstream": "Upstream", "filter.tool": "Tool", "filter.duration": "Duration",
            "filter.all": "All", "filter.minutes": "Last %d min", "filter.native": "Native",
            "filter.slow": ">100ms", "filter.fast": "≤100ms", "filter.clear": "Clear all filters",
            "filter.focus_help": "Focus filters (⌘F)",
            "calls.select_help": "↑/↓ select · Enter open upstream · ⌘C copy selected",
            "result.ok": "OK", "result.fail": "Failed",
            "call.queued_n": "Queued %d", "call.queued": "Queued",
            "call.running": "Running", "call.failed": "Error", "call.info": "Info",
            "calls.copy_help": "Copy this call", "calls.empty": "No calls yet",

            "issues.title": "Recent issues", "issues.empty": "No warn / error in last %d log lines",
            "issues.copy_help": "Copy this issue", "issues.copy_all_help": "Copy all issues",
            "log.rejected": "Call rejected: %@", "log.queue_error": "Queued execution failed",

            "detail.transport": "Transport %@ · Queue %@", "detail.up_limit": "Upstream limit %d",
            "detail.rename_help": "Click the name to rename",
            "detail.rename_empty": "Name cannot be empty, reverted",
            "detail.rename_failed": "Rename failed, reverted",
            "stat.queue": "Queued", "stat.running": "Running", "stat.recent": "Calls",
            "stat.issues": "Issues", "stat.waiting": "Waiting for dispatch",
            "stat.limit": "Limit %d", "stat.window": "Today",
            "stat.issues_caption": "warn / error / rejected",
            "policy.title": "Queue policy", "policy.mode": "Mode",
            "policy.off": "off", "policy.fifo": "fifo", "policy.limit": "limit",
            "policy.concurrency_label": "Concurrent", "policy.max_concurrency": "Concurrent %d", "policy.timeout": "Timeout",
            "policy.priority_help": "Queue priority 1-7: lower runs first (1 highest, 7 lowest); ties run in FIFO order.",
            "policy.priority": "Priority", "policy.apply": "Apply",
            "policy.current": "Current: %@, limit %d, queued %d, running %d",
            "copy.socket": "Copy socket", "copy.http": "Copy HTTP address",
            "copy.token": "Copy token", "copy.tag": "Copied %@", "copy.token_done": "Token copied",
            "tools.title": "Tools & concurrency", "tools.hint": "Limits from latest queue events",
            "tools.limit": "Limit %d", "tools.limit_label": "Limit",
            "tools.switch_help": "Turn off to hide from the IDE",
            "tools.row_help": "Click for full description (Enter)",
            "tools.sheet.upstream": "Upstream", "tools.sheet.limit": "Current limit",
            "tools.select_help": "↑/↓ select tool · Enter open description · ⌘C copy selected tool",
            "tools.clamped": "Clamped to %d (limit %d)",
            "tools.saved_preview": "Updated (preview only)",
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

            "logs.title": "Runtime log", "logs.count": "%d lines", "logs.search_placeholder": "Search logs…",
            "logs.select_help": "↑/↓ select · Enter or ⌘C copy selected line · ⌘F search",
            "downstream.red_dot_help": "Red dot: a downstream IDE was active within the last 5 min",
            "downstream.device": "This Mac: %@",
            "hub.socket_failed": "socket connection failed",
            "hub.not_running": "Hub is not running or socket is unreachable",
            "hub.not_connected": "Not connected to hub", "hub.timeout": "Request timed out",
            "hub.encode_failed": "Failed to encode request",
        ],
    ]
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
        let saved = UserDefaults.standard.string(forKey: Self.storageKey) ?? AppLang.zh.rawValue
        let value = AppLang(rawValue: saved) ?? .zh
        lang = value
        L10n.current = value
    }
}

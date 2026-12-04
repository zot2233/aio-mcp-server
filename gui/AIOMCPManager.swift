import SwiftUI
import AppKit
import Darwin

// MARK: - Model

struct UpstreamInfo: Identifiable, Decodable {
    let name: String
    /// 服务端可选展示名；旧 JSON 缺省时由 Swift 解码为 nil。
    let display_name: String?
    let raw_name: String?
    let enabled: Bool
    let ready: Bool
    let tools: Int
    let mode: String
    let max_concurrency: Int
    let timeout_sec: Double
    let priority: Int
    let qlen: Int
    let active: Int
    var id: String { name }
    /// 仅用于界面展示；路由、选中、日志匹配、admin 调用一律使用 name。
    var displayLabel: String { display_name ?? name }
}

struct OAuthState: Decodable {
    let provider: String
    let state: String
    let expires_at: Double?
    let seconds_left: Int?
    let has_refresh_token: Bool
}

struct ServerHealthReason: Decodable {
    let code: String?
    let count: Int?
}

struct ServerHealthSnapshot: Decodable {
    let status: String?
    let reasons: [ServerHealthReason]?
}

struct HubStatus: Decodable {
    let pid: Int
    let http: String?
    let upstreams: [UpstreamInfo]
    let oauth: [String: OAuthState]
    let tools_total: Int
    let server_version: String?
    let global_max_concurrency: Int?
    let process_qlen: Int?
    let process_active: Int?
    let health: ServerHealthSnapshot?
}

struct ToolItem: Decodable, Identifiable {
    let name: String
    let description: String
    let enabled: Bool?
    let effectiveLimit: Int?
    let configuredLimit: Int?
    var id: String { name }
    var isEnabled: Bool { enabled ?? true }
    /// 描述平铺：把 markdown 换行/列表符压成单行文字，不用多行排版。
    var flatDescription: String {
        let lines = description.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .map { $0.hasPrefix("- ") ? String($0.dropFirst(2)) : String($0) }
        return lines.joined(separator: " ")
    }
    /// 显示名：剥掉尾部 (数字) 序号（来自上游暴露的重名后缀），实际路由仍用 name。
    var displayName: String {
        var s = name
        while let open = s.lastIndex(of: "("), let close = s.lastIndex(of: ")"),
              open < close, s[close...].count == 1,
              s[s.index(after: open)..<close].allSatisfy(\.isNumber) {
            s = String(s[..<open]).trimmingCharacters(in: .whitespaces)
        }
        return s
    }
}

// MARK: - JSONL 事件

struct LogEvent: Identifiable {
    let id: String
    let ts: String
    let epoch: Double
    let level: String
    let event: String
    let upstream: String?
    let tool: String?
    let status: String?
    let state: String?
    let finished: Bool?
    let resultIsError: Bool?
    let ok: Bool?
    let durationMs: Double?
    let errorCode: String?
    let error: String?
    let msg: String?
    let reason: String?
    let ticket: Int?
    let queueLen: Int?
    let toolLimit: Int?
    let clientName: String?
    let clientVersion: String?

    init?(_ o: [String: Any]) {
        guard let event = o["event"] as? String else { return nil }
        self.event = event
        self.ts = o["ts"] as? String ?? ""
        self.epoch = (o["epoch"] as? NSNumber)?.doubleValue ?? 0
        self.level = o["level"] as? String ?? "info"
        self.upstream = o["upstream"] as? String
        self.tool = o["tool"] as? String
        self.clientName = o["client_name"] as? String
        self.clientVersion = o["client_version"] as? String
        self.status = o["status"] as? String
        self.state = o["state"] as? String
        self.finished = (o["finished"] as? NSNumber)?.boolValue
        self.resultIsError = (o["isError"] as? NSNumber)?.boolValue
        self.durationMs = (o["duration_ms"] as? NSNumber)?.doubleValue
        self.errorCode = o["error_code"] as? String ?? o["code"] as? String
        self.error = o["error"] as? String ?? o["raw"] as? String
        self.msg = o["msg"] as? String
        self.reason = o["reason"] as? String
        self.ticket = (o["ticket"] as? NSNumber)?.intValue
        self.queueLen = (o["queue_len"] as? NSNumber)?.intValue
        self.toolLimit = ((o["limits"] as? [String: Any])?["tool"] as? NSNumber)?.intValue
        self.ok = (o["ok"] as? NSNumber)?.boolValue
        if let ref = o["ref"] as? String {
            self.id = ref
        } else {
            self.id = "\(ts)-\(event)-\((o["seq"] as? NSNumber)?.intValue ?? 0)"
        }
    }

    var isIssue: Bool {
        // 压测/探针产生的假异常不进异常摘要：
        // - __qa_* 是 QA 合成探测，非业务故障；
        // - MUTEX_BUSY / mutex_busy 是互斥调度的预期保护（拒后重试即可），不是缺陷。
        // admin/* 不再整体豁免：管理面调用真实失败（如 TOOL_ERROR）与业务失败同口径计入，
        // 保证「失败」筛选、异常计数、健康度三处与行状态文案一致。
        if let t = tool, t.hasPrefix("__qa_") { return false }
        if errorCode == "MUTEX_BUSY" || reason == "mutex_busy" { return false }
        if level == "warn" || level == "error" { return true }
        if event == "call_reject" || event == "queue_error" { return true }
        if event == "tool_call" {
            if status == "queued" || state == "pending" { return false }
            return ok == false || status == "error"
        }
        if event == "process_wait" {
            return state == "error" || state == "cancelled" || resultIsError == true
        }
        return false
    }

    var issueText: String {
        if let e = error, !e.isEmpty { return e }
        if let m = msg, !m.isEmpty { return m }
        if event == "call_reject" { return T("log.rejected", reason ?? "busy") }
        if event == "queue_error" { return T("log.queue_error") }
        return event
    }
}

/// 只读现有 JSONL 日志，不生成第二份数据源。
enum LogTail {
    /// 下游 IDE 调用索引：只保留 tool_call 的客户端/上游，不受日志尾部窗口大小影响。
    struct ClientCall {
        let client: String
        let version: String
        let upstream: String
        let epoch: Double
    }

    // 增量缓存：下游 IDE 面板每秒刷新，只为新增日志做解析，不再整份重扫（大日志下仍轻量）。
    private static let callLock = NSLock()
    private static var callCachePath = ""
    private static var callCacheOffset: UInt64 = 0
    private static var callCacheRemainder = ""
    private static var callCacheCalls: [ClientCall] = []
    private static var callCacheSkipLine = false

    static func readClientCalls(maxBytes: Int = 32 * 1024 * 1024) -> [ClientCall] {
        guard let path = latestPath(in: directory()) else { return [] }
        callLock.lock()
        defer { callLock.unlock() }
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let sizeNum = attrs[.size] as? NSNumber else { return callCacheCalls }
        let size = sizeNum.uint64Value
        if path != callCachePath || size < callCacheOffset {
            // 首次或日志轮转：从尾部窗口重建缓存。
            callCachePath = path
            callCacheCalls = []
            callCacheRemainder = ""
            callCacheSkipLine = size > UInt64(maxBytes)
            callCacheOffset = max(0, size > UInt64(maxBytes) ? size - UInt64(maxBytes) : 0)
        }
        guard size > callCacheOffset, let fh = FileHandle(forReadingAtPath: path) else {
            return callCacheCalls
        }
        defer { try? fh.close() }
        try? fh.seek(toOffset: callCacheOffset)
        guard let data = try? fh.readToEnd() else { return callCacheCalls }
        callCacheOffset = size
        var text = callCacheRemainder + String(decoding: data, as: UTF8.self)
        callCacheRemainder = ""
        if let nl = text.lastIndex(of: "\n") {
            callCacheRemainder = String(text[text.index(after: nl)...])
            text = String(text[..<nl])
        } else {
            callCacheRemainder = text
            return callCacheCalls
        }
        var lines = text.split(separator: "\n")
        if callCacheSkipLine, !lines.isEmpty {
            // 从文件中部起读时，第一行可能截半。
            lines.removeFirst()
            callCacheSkipLine = false
        }
        for line in lines {
            guard line.contains("\"tool_call\""), line.contains("\"client_name\"") else { continue }
            guard let d = line.data(using: .utf8),
                  let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                  (o["event"] as? String) == "tool_call",
                  let client = o["client_name"] as? String, !client.isEmpty
            else { continue }
            callCacheCalls.append(ClientCall(client: client,
                                             version: o["client_version"] as? String ?? "",
                                             upstream: o["upstream"] as? String ?? "",
                                             epoch: (o["epoch"] as? NSNumber)?.doubleValue ?? 0))
        }
        if callCacheCalls.count > 8000 {
            callCacheCalls.removeFirst(callCacheCalls.count - 8000)
        }
        return callCacheCalls
    }

    private static let fallbackDir = ("~/.config/aisandbox/aio-mcp/logs" as NSString).expandingTildeInPath

    static func directory() -> String {
        if let env = ProcessInfo.processInfo.environment["AIO_MCP_LOG_DIR"], !env.isEmpty {
            return (env as NSString).expandingTildeInPath
        }
        let cfg = ("~/.config/aisandbox/aio-mcp/upstreams.json" as NSString).expandingTildeInPath
        if let data = FileManager.default.contents(atPath: cfg),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let settings = obj["settings"] as? [String: Any],
           let dir = settings["log_dir"] as? String, !dir.isEmpty {
            return (dir as NSString).expandingTildeInPath
        }
        return fallbackDir
    }

    private static func dayStamp() -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd"
        return f.string(from: Date())
    }

    static func latestPath(in dir: String) -> String? {
        guard let items = try? FileManager.default.contentsOfDirectory(atPath: dir) else { return nil }
        let logs = items.filter {
            $0.hasPrefix("aio-mcp-") && $0.hasSuffix(".log") && !$0.contains("legacy")
        }
        guard !logs.isEmpty else { return nil }
        let today = "aio-mcp-\(dayStamp()).log"
        let name = logs.contains(today) ? today : (logs.sorted().last ?? today)
        return (dir as NSString).appendingPathComponent(name)
    }

    static func read(maxBytes: Int = 512 * 1024) -> [LogEvent] {
        guard let path = latestPath(in: directory()),
              let fh = FileHandle(forReadingAtPath: path) else { return [] }
        defer { try? fh.close() }
        let size = fh.seekToEndOfFile()
        let start = size > UInt64(maxBytes) ? size - UInt64(maxBytes) : 0
        try? fh.seek(toOffset: start)
        guard let data = try? fh.readToEnd() else { return [] }
        var text = String(decoding: data, as: UTF8.self)
        if start > 0, let nl = text.firstIndex(of: "\n") {
            text = String(text[text.index(after: nl)...])
        }
        var out: [LogEvent] = []
        for line in text.split(separator: "\n") {
            guard let d = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                  let ev = LogEvent(obj) else { continue }
            out.append(ev)
        }
        return out
    }

    /// 从一行 JSONL 里取 seq（日志写入时的全局递增序号，即该行的真实序号）。
    /// 取不到返回 nil，由调用方退回窗口内序号。
    static func seqOf(_ line: String) -> Int? {
        guard let r = line.range(of: "\"seq\":"),
              let d = line.index(r.lowerBound, offsetBy: 7, limitedBy: line.endIndex),
              d < line.endIndex else { return nil }
        var num = 0
        var any = false
        var i = d
        while i < line.endIndex, let c = line[i].wholeNumberValue {
            num = num * 10 + c
            any = true
            i = line.index(after: i)
        }
        return any ? num : nil
    }

    /// 原始 JSONL 行（LogSheet 用）。与 read() 同一磁盘来源，避免第二份日志读取路径。
    static func readRawLines(maxLines: Int = 300, maxBytes: Int = 512 * 1024) -> [String] {
        guard let path = latestPath(in: directory()),
              let fh = FileHandle(forReadingAtPath: path) else { return [] }
        defer { try? fh.close() }
        let size = fh.seekToEndOfFile()
        let start = size > UInt64(maxBytes) ? size - UInt64(maxBytes) : 0
        try? fh.seek(toOffset: start)
        guard let data = try? fh.readToEnd() else { return [] }
        var text = String(decoding: data, as: UTF8.self)
        if start > 0, let nl = text.firstIndex(of: "\n") {
            text = String(text[text.index(after: nl)...])
        }
        return Array(text.split(separator: "\n").map(String.init).suffix(maxLines))
    }
}

private let clockFormatter: DateFormatter = {
    let f = DateFormatter()
    f.dateFormat = "HH:mm:ss"
    return f
}()

// MARK: - 时间与耗时格式化

func clockText(_ epoch: Double) -> String {
    guard epoch > 0 else { return "--:--:--" }
    return clockFormatter.string(from: Date(timeIntervalSince1970: epoch))
}

func durationText(_ ms: Double?) -> String {
    guard let ms else { return "—" }
    if ms < 1000 { return "\(Int(ms.rounded())) ms" }
    return String(format: "%.2f s", ms / 1000)
}

// MARK: - 统一卡片层级

/// 品牌蓝：取样自生效 app icon 包 AIOMCP.icon/Assets/bar.svg 的 stroke #5AC8FA
/// （与矢量标 AIOMMark.barColor 同源）。仅用于可交互控件；展示性蓝与功能绿/黄/红不动。
enum Brand {
    static let blue = Color(red: 0.353, green: 0.784, blue: 0.980)
}

/// 同心圆角：以窗口半径为基准，逐层减去内边距；过小则退成直角。
enum Radii {
    static let window: CGFloat = 26
    static let gutter: CGFloat = 8
    static let card: CGFloat = window - gutter          // 18
}

/// 侧栏横向网格（x 相对侧栏列左边缘，单位 pt）。
/// 标题行与上游行共用同一文字左边缘；图标中心落在「侧栏左边缘 → 文字左边缘」的中点。
private enum SidebarGrid {
    static let rowInset: CGFloat = 8                    // 行内容相对内容区左边缘
    static let dotSlot: CGFloat = 16                    // 绿点槽（居中放 8pt 点）
    static let iconSlot: CGFloat = 40                   // 图标槽（放大一倍：32pt 图标）
    static let textGap: CGFloat = 8                     // 图标槽→文字固定间距
}

/// 内层元素：不再叠 glass/material，改用主题感知的浅填充 + 细描边，避免阴影层层叠加。
private struct SoftTileModifier: ViewModifier {
    var radius: CGFloat
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        content
            .background(shape.fill(Color.primary.opacity(0.045)))
            .overlay(shape.strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.5))
    }
}

/// 外层卡片：只有一个 glassEffect，裁到圆角内，再统一加一档阴影。
private struct GlassCardModifier: ViewModifier {
    var radius: CGFloat
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        // 卡片一律用轻量填充：整窗大面积 backdrop blur 在分屏和大窗口下会持续掉帧。
        content
            .background(shape.fill(Color.primary.opacity(0.055)))
            .overlay(shape.strokeBorder(Color.primary.opacity(0.075), lineWidth: 0.5))
            .clipShape(shape)
    }
}

private extension View {
    func softTile(_ radius: CGFloat) -> some View {
        modifier(SoftTileModifier(radius: radius))
    }
    func glassCard(_ radius: CGFloat) -> some View {
        modifier(GlassCardModifier(radius: radius))
    }
}

/// 统计数值卡内容（首页四卡与上游详情四卡共用）：数值居中左半、图标+标签居中右半。
/// 背景由调用方提供：首页叠 glassCard、详情保留轻填充，两处维持原视觉。
private struct StatTileContent: View {
    let value: String
    let label: String
    let icon: String
    let tint: Color

    var body: some View {
        HStack(spacing: 0) {
            Text(value)
                .font(.system(size: 28, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(tint)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .frame(maxWidth: .infinity, alignment: .center)
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(tint)
                Text(label)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
            }
            .frame(maxWidth: .infinity, alignment: .center)
        }
        .frame(maxWidth: .infinity, minHeight: 74)
        .padding(.horizontal, 8)
    }
}

// MARK: - 聚合健康状态

struct HubHealth {
    enum Level {
        case ok, warn, error
    }
    let level: Level
    let reasons: [String]

    var color: Color {
        switch level {
        case .ok: return .green
        case .warn: return .yellow
        case .error: return .red
        }
    }

    var title: String {
        switch level {
        case .ok: return T("health.ok")
        case .warn: return T("health.warn")
        case .error: return T("health.error")
        }
    }

    var helpText: String {
        reasons.isEmpty ? T("health.help.ok") : reasons.joined(separator: " · ")
    }
}

enum Health {
    static let recentWindow: TimeInterval = 30 * 60
    static func isError(_ e: LogEvent) -> Bool {
        if e.level == "error" { return true }
        if e.event == "call_reject" || e.event == "queue_error" { return true }
        if e.event == "tool_call" {
            if e.status == "queued" || e.state == "pending" { return false }
            return e.ok == false || e.status == "error"
        }
        if e.event == "process_wait" {
            return e.state == "error" || e.state == "cancelled" || e.resultIsError == true
        }
        if e.event == "process_done" { return e.ok == false }
        return false
    }

    static func isDown(_ e: LogEvent) -> Bool {
        guard e.event == "log", let msg = e.msg else { return false }
        return msg.contains("start fail") || msg.contains("reader exit")
            || msg.contains("restart scheduled") || msg.contains("unreachable")
    }

    static func isWarn(_ e: LogEvent) -> Bool {
        e.level == "warn"
    }

    static func evaluate(status: HubStatus?, logs: [LogEvent]) -> HubHealth {
        guard let status else {
            return HubHealth(level: .error, reasons: [T("health.no_status")])
        }
        let now = Date().timeIntervalSince1970
        let recent = logs.filter { $0.epoch > 0 && now - $0.epoch <= recentWindow }

        let errorLogs = recent.filter(isError)
        let downLogs = recent.filter(isDown)
        let warnLogs = recent.filter(isWarn)
        let notReady = status.upstreams.filter { $0.enabled && !$0.ready }
        let queued = status.upstreams.reduce(0) { $0 + $1.qlen } + (status.process_qlen ?? 0)
        let running = status.upstreams.reduce(0) { $0 + $1.active } + (status.process_active ?? 0)
        // 连续失败以服务端 tool_health 为权威：按工具分别计数、成功清零、
        // 排除 MUTEX_BUSY，且一次调用的 tool_error + tool_call 不会重复计数。
        let serverConsecutive = status.health?.reasons?
            .filter { $0.code == "CONSECUTIVE_FAILURES" }
            .map { $0.count ?? 0 }.max() ?? 0
        var consecutiveFailures = serverConsecutive
        if status.health == nil {
            // 旧服务端兼容：只统计 tool_call，避免同一调用的两条日志重复计数。
            var perTool: [String: Int] = [:]
            for event in recent.sorted(by: { $0.epoch < $1.epoch }) where event.event == "tool_call" {
                if event.status == "queued" || event.state == "pending" { continue }
                let code = event.errorCode ?? ""
                if ["MUTEX_BUSY", "TOOL_DISABLED", "UPSTREAM_DISABLED", "UNKNOWN_TOOL"]
                    .contains(code) || event.reason == "mutex_busy" { continue }
                let tool = event.tool ?? "unknown"
                if event.ok == true && event.status != "error" {
                    perTool[tool] = 0
                } else if event.ok == false || event.status == "error" {
                    perTool[tool, default: 0] += 1
                }
            }
            consecutiveFailures = perTool.values.max() ?? 0
        }

        var red: [String] = []
        if !downLogs.isEmpty {
            red.append(T("health.reason.down", downLogs.count))
        }
        if !notReady.isEmpty {
            let names = notReady.map(\.displayLabel).joined(separator: T("list.sep"))
            red.append(T("health.reason.not_ready", notReady.count, names))
        }
        if status.oauth.values.contains(where: { $0.state == "needs_reauth" }) {
            red.append(T("health.reason.auth"))
        }
        let consecutive = consecutiveFailures >= 3
        if consecutive {
            red.append(T("health.reason.consecutive", consecutiveFailures))
        }

        var yellow: [String] = []
        if !errorLogs.isEmpty && !consecutive {
            yellow.append(T("health.reason.tool_warn", errorLogs.count))
        }
        if queued > 0 { yellow.append(T("health.reason.queued", queued)) }
        if running > 0 { yellow.append(T("health.reason.running", running)) }
        if !warnLogs.isEmpty { yellow.append(T("health.reason.warn", warnLogs.count)) }

        if !red.isEmpty {
            return HubHealth(level: .error, reasons: red + yellow)
        }
        if !yellow.isEmpty {
            return HubHealth(level: .warn, reasons: yellow)
        }
        return HubHealth(level: .ok, reasons: [])
    }
}

enum UpstreamState {
    case idle, busy, failed, off

    var label: String {
        switch self {
        case .idle: return T("state.idle")
        case .busy: return T("state.busy")
        case .failed: return T("state.failed")
        case .off: return T("state.off")
        }
    }

    var color: Color {
        switch self {
        case .idle: return .green
        case .busy: return .yellow
        case .failed: return .red
        case .off: return .secondary
        }
    }
}

// MARK: - IDE 与上游图标、名称工具（自报身份 → 图标/颜色/显示名）

/// 下游 IDE 的 SF Symbol 图标：按自报身份映射，未知 IDE 用通用电脑图标。
func ideSymbol(_ name: String) -> String {
    let n = name.lowercased()
    if n.contains("trae") { return "chevron.left.forwardslash.chevron.right" }
    if n.contains("workbuddy") || n.contains("codebuddy") { return "sparkles" }
    if n.contains("claude") { return "brain" }
    if n.contains("cursor") { return "cursorarrow" }
    if n.contains("vs code") || n.contains("vscode") { return "chevron.left.forwardslash.chevron.right" }
    if n.contains("windsurf") { return "wind" }
    if n.contains("qoder") { return "q" }
    if n.contains("kimi") { return "message.circle" }
    return "desktopcomputer"
}

/// 已知 IDE 清单（灵动岛图标墙 + 下游列表）：显示名 + 用于 ideKey 匹配的关键字。
/// qodercn 必须排在 qoder 前语义匹配（ideKey 内特判），国际版与 CN 用各自真实 App 图标。
/// KimiCU 是自动化工具而非 IDE，明确排除，不收进下游 IDE 列表/灵动岛。
let knownIDEs: [(label: String, key: String)] = [
    ("Qoder CN", "qodercn"), ("Qoder", "qoder"), ("Trae", "trae"),
    ("WorkBuddy", "workbuddy"),
]

/// IDE 图标库：有本机真实 logo PNG 用 PNG；其余用官方 SF Symbol 语义图标。
func ideIconSymbol(_ key: String) -> String {
    switch key {
    case "trae", "traecn": return "chevron.left.forwardslash.chevron.right"
    case "unknown": return "questionmark.app.dashed"
    case "workbuddy", "codebuddy": return "sparkles"
    case "qoder": return "q"
    case "kimi": return "message.circle"
    case "claude": return "brain"
    case "cursor": return "cursorarrow"
    case "vscode": return "chevron.left.forwardslash.chevron.right"
    case "windsurf": return "wind"
    case "jetbrains": return "hammer"
    case "sublime": return "text.cursor"
    case "neovim": return "terminal"
    case "zed": return "bolt"
    case "gemini": return "sparkles.rectangle.stack"
    case "copilot": return "robot"
    case "doubao": return "bubble.left.and.bubble.right"
    case "lingma": return "wand.and.stars"
    case "codex": return "chevron.left.forwardslash.chevron.right"
    default: return "desktopcomputer"
    }
}

/// IDE 在线时的品牌色（SF Symbol 填充色）；离线统一 .secondary 灰。
func ideTint(_ key: String) -> Color {
    switch key {
    case "trae": return .blue
    case "workbuddy": return .purple
    case "claude": return .orange
    case "cursor": return .teal
    case "vscode": return .blue
    case "windsurf": return .green
    case "qoder", "qodercn": return .indigo
    case "kimi": return .pink
    case "jetbrains": return .purple
    case "sublime": return .orange
    case "neovim": return .green
    case "zed": return .gray
    case "gemini": return .blue
    case "copilot": return .teal
    case "doubao": return .blue
    case "lingma": return .cyan
    case "codex": return .green
    case "traecn": return .blue
    default: return .accentColor
    }
}

/// 显示名统一去掉「Manager」后缀，保证侧栏/标题足够短（AIO MCP Manager → AIO MCP）。
func shortAppName(_ s: String) -> String {
    let trimmed = s.trimmingCharacters(in: .whitespaces)
    let suffix = " manager"
    guard trimmed.lowercased().hasSuffix(suffix) else { return trimmed }
    let short = String(trimmed.dropLast(suffix.count)).trimmingCharacters(in: .whitespaces)
    return short.isEmpty ? trimmed : short
}

/// 应用自身显示名（侧栏标题 / 窗口标题同源）。
let appDisplayName = shortAppName("AIO MCP Manager")

/// 按客户端自报名匹配已知 IDE key。
/// Qoder 系特判：名字含 cn（qoderclicn / qoder-cn 等）归 CN，其余归国际版。
/// Trae 与 Trae CN 是同一 IDE，统一归 trae；WorkBuddy 覆盖 codebuddy 别名。
/// 未收录的真实客户端返回稳定 key（x- 前缀），保证任何在用 IDE 都能显示名称与图标。
func ideKey(_ clientName: String) -> String? {
    let n = clientName.lowercased()
    if n.contains("kimi") { return "kimi" }
    if n.contains("qoder") { return n.contains("cn") ? "qodercn" : "qoder" }
    if n.contains("trae") { return "trae" }
    if n == "unknown" { return "unknown" }
    if n.contains("workbuddy") || n.contains("work buddy") || n.contains("work-buddy")
        || n.contains("codebuddy") || n.contains("code buddy") { return "workbuddy" }
    if let hit = knownIDEs.first(where: { n.contains($0.key) }) { return hit.key }
    let trimmed = clientName.trimmingCharacters(in: .whitespaces)
    guard trimmed.count >= 2 else { return nil }
    return "x-" + n.replacingOccurrences(of: " ", with: "-")
}

/// 是否算真实下游客户端：排除未声明身份、自动化工具、本应用自身与测试脚本。
func isDownstreamClient(_ client: String) -> Bool {
    let c = client.trimmingCharacters(in: .whitespaces)
    guard !c.isEmpty, c != "?" else { return false }
    let low = c.lowercased()
    if low == "unknown" { return true }
    if low.contains("kimi") { return false }
    if isOwnClientName(c) { return false }
    if low.contains("mavis") || low.contains("local-runtime") { return false }
    if low.contains("test") || low.contains("probe")
        || low.contains("script") || low.contains("smoke")
        || low.contains("verify") || low.contains("recheck")
        || low.hasPrefix("qa") || low.contains("qa-")
        || low.contains("snap") || low.contains("shot")
        || low.hasPrefix("b2-") || low.contains("benchmark")
        || low.contains("stress") || low == "cap" || low == "raise" { return false }
    return true
}

/// 下游显示名统一用 App 名，不用内部自报标识（qoderclicn → Qoder CN 等）。
func ideDisplayName(_ client: String) -> String {
    let n = client.lowercased()
    if n.contains("qoder") { return n.contains("cn") ? "Qoder CN" : "Qoder" }
    if n.contains("trae") { return "Trae" }
    if n == "unknown" { return T("client.unknown") }
    if n.contains("workbuddy") || n.contains("work buddy") || n.contains("work-buddy")
        || n.contains("codebuddy") || n.contains("code buddy") { return "WorkBuddy" }
    if n.contains("kimi") { return "KimiCU" }
    if n.contains("claude") { return "Claude Code" }
    if n.contains("cursor") { return "Cursor" }
    if n.contains("windsurf") { return "Windsurf" }
    if n.contains("vscode") || n.contains("vs code") { return "VS Code" }
    return shortAppName(client)
}

func normUpstream(_ s: String) -> String {
    s.replacingOccurrences(of: "-", with: "_").lowercased()
}

/// 日志事件是否属于今天（本地日历日，按 ISO ts 前 10 位比较）。
private func isToday(_ e: LogEvent) -> Bool {
    let fmt = DateFormatter()
    fmt.dateFormat = "yyyy-MM-dd"
    return e.ts.hasPrefix(fmt.string(from: Date()))
}

/// 读取 bundle / 开发目录中的 PNG 资源；IDE 与上游两处图标库共用。
/// 顺序：bundle 根目录 → 旧 subdirectory 写法 → 开发绝对路径；解码失败返回 nil 由调用方回退。
private func loadBundledPNG(_ resource: String) -> NSImage? {
    let candidates = [
        Bundle.main.url(forResource: resource, withExtension: "png"),
        Bundle.main.url(forResource: resource, withExtension: "png", subdirectory: "Resources"),
        URL(fileURLWithPath: "/Users/pcrzot/Projects/aio-mcp-server/gui/Resources/\(resource).png"),
    ]
    for url in candidates.compactMap({ $0 }) {
        if let image = NSImage(contentsOf: url) { return image }
    }
    return nil
}

/// 下游 IDE 图标：本机真实 logo PNG（在线原色 / 离线灰度），无 PNG 的 IDE 回退 SF Symbol。
/// 悬停显示「名称 · online/offline」。size 可变：灵动岛首枚放大、列表行缩小。
private struct IDEIcon: View {
    let key: String
    let label: String
    let online: Bool
    var size: CGFloat = 22

    private static let imgs: [String: NSImage?] = [
        "trae": loadBundledPNG("ide-trae"), "workbuddy": loadBundledPNG("ide-workbuddy"),
        "kimi": loadBundledPNG("ide-kimi"), "qodercn": loadBundledPNG("ide-qoder"),
        "qoder": loadBundledPNG("ide-qoder-intl"),
    ]

    var body: some View {
        Group {
            if let image = Self.imgs[key] ?? nil {
                Image(nsImage: image)
                    .resizable().aspectRatio(contentMode: .fit)
                    .frame(width: size, height: size)
                    .grayscale(online ? 0 : 1)
                    .opacity(online ? 1 : 0.45)
            } else {
                Image(systemName: ideIconSymbol(key))
                    .font(.system(size: size * 0.68, weight: .medium))
                    .foregroundStyle(online ? ideTint(key) : Color.secondary.opacity(0.45))
                    .frame(width: size, height: size)
            }
        }
        .help("\(label) · \(online ? "online" : "offline")")
    }
}

/// 已知上游的 SF Symbol；返回 nil 表示没有专用图标，由调用方回退到 AIOMMark。
private func upstreamSymbol(_ name: String) -> String? {
    switch normUpstream(name) {
    case "desktop_commander": return "folder"
    case "motrix": return "arrow.down.to.line"
    case "sop_minimal_fix": return "hammer"
    case "github": return "chevron.left.forwardslash.chevron.right"
    case "everything_search": return "magnifyingglass"
    case "title_refresh", "appintent", "app_intent": return "sparkles.square.filled.on.square"
    case "kimi_cu_browser": return "globe"
    default: return nil
    }
}

/// 无官方 PNG 的上游用彩色 SF Symbol（语义色），保证侧栏上游全部彩色。
private func upstreamSymbolTint(_ name: String) -> Color {
    switch normUpstream(name) {
    case "sop_minimal_fix": return .orange
    case "everything_search": return .blue
    case "title_refresh", "appintent", "app_intent": return .blue
    default: return .secondary
    }
}

/// 侧栏上游图标：全部彩色——有官方彩色 PNG 用原色 PNG
/// （KimiCU 蓝显示器 / GitHub 紫底白猫 / Motrix 紫渐变 / 桌面管家青底芯片），
/// 其余上游走彩色 SF Symbol；无匹配回退 AIOMMark。
private struct UpstreamIcon: View {
    let name: String

    /// PNG 只加载一次，避免列表刷新时反复读盘；解码失败返回 nil 由调用方回退。
    private static let kimiIcon: NSImage? = loadBundledPNG("ide-kimi")
    private static let githubIcon: NSImage? = loadBundledPNG("github-color")
    private static let motrixIcon: NSImage? = loadBundledPNG("motrix-icon")
    private static let desktopCommanderIcon: NSImage? = loadBundledPNG("desktop-commander-color")
    private static let appIntentIcon: NSImage? = loadBundledPNG("appintent")

    /// 官方彩色 PNG 资源；缺失则回退彩色 SF Symbol。
    private static func officialImage(for name: String) -> NSImage? {
        switch normUpstream(name) {
        case "kimi_cu_browser": return kimiIcon
        case "github": return githubIcon
        case "motrix": return motrixIcon
        case "desktop_commander": return desktopCommanderIcon
        case "title_refresh", "appintent", "app_intent": return appIntentIcon
        default: return nil
        }
    }

    var body: some View {
        Group {
            if let image = Self.officialImage(for: name) {
                // 彩色官方标一律保留原色，不再 template 抹灰。
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
            } else if let symbol = upstreamSymbol(name) {
                Image(systemName: symbol)
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(upstreamSymbolTint(name))
            } else {
                AIOMMark(size: 16)
            }
        }
        // 与应用标统一 28pt 图形、40pt 槽位；PNG 自身留白由同一画布吸收。
        .frame(width: 28, height: 28)
    }
}

/// 全文件唯一的剪贴板写入口，避免重复的 clearContents / setString 样板。
private func copyText(_ text: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
}

// MARK: - Hub client (Unix domain socket, same user, no token)

final class HubClient: ObservableObject {
    @Published var connected = false
    @Published var lastError: String?

    private let sockPath: String
    private let queue = DispatchQueue(label: "aio.mcp.gui.client")
    private let lock = NSLock()
    private var fd: Int32 = -1
    private var connectionGeneration = 0
    private var reconnectScheduled = false
    private var buffer = Data()
    private var pending: [Int: ([String: Any]) -> Void] = [:]
    private var nextId = 1

    init(sockPath: String = ProcessInfo.processInfo.environment["AIO_MCP_SOCK"]
         ?? (("~/.config/aisandbox/aio-mcp/server.sock") as NSString).expandingTildeInPath) {
        self.sockPath = sockPath
        connect()
    }

    func connect() {
        queue.async { [weak self] in
            guard let self else { return }
            // fd/generation/buffer 由同一把锁保护；connect 队列与 detached 接收线程都会访问。
            self.lock.lock()
            self.reconnectScheduled = false
            self.connectionGeneration += 1
            let generation = self.connectionGeneration
            let oldFD = self.fd
            self.fd = -1
            self.buffer.removeAll()
            let oldPending = self.pending
            self.pending.removeAll()
            self.lock.unlock()
            if oldFD >= 0 { shutdown(oldFD, SHUT_RDWR); close(oldFD) }
            for (_, cb) in oldPending {
                DispatchQueue.main.async { cb(["error": ["message": T("hub.not_connected")]]) }
            }
            let s = socket(AF_UNIX, SOCK_STREAM, 0)
            if s < 0 {
                self.scheduleReconnect(generation: generation, message: T("hub.socket_failed"))
                return
            }
            // 对端关闭后继续 write 会触发 SIGPIPE，直接杀死 GUI 进程。
            var noSigPipe: Int32 = 1
            setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe,
                       socklen_t(MemoryLayout<Int32>.size))
            var addr = sockaddr_un()
            addr.sun_family = sa_family_t(AF_UNIX)
            let pathBytes = Array(self.sockPath.utf8)
            withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: 104) { dst in
                    for i in 0..<min(pathBytes.count, 103) { dst[i] = CChar(bitPattern: pathBytes[i]) }
                    dst[min(pathBytes.count, 103)] = 0
                }
            }
            let len = socklen_t(MemoryLayout<sockaddr_un>.size)
            let rc = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(s, $0, len)
                }
            }
            if rc != 0 {
                close(s)
                self.scheduleReconnect(generation: generation, message: T("hub.not_running"))
                return
            }
            self.lock.lock()
            guard generation == self.connectionGeneration else {
                self.lock.unlock()
                close(s)
                return
            }
            self.fd = s
            self.lock.unlock()
            DispatchQueue.main.async {
                self.connected = true
                self.lastError = nil
            }
            Thread.detachNewThread { [weak self] in self?.readLoop(generation: generation, fd: s) }
        }
    }

    private func scheduleReconnect(generation: Int, message: String? = nil) {
        lock.lock()
        guard generation == connectionGeneration, !reconnectScheduled else {
            lock.unlock(); return
        }
        reconnectScheduled = true
        lock.unlock()
        DispatchQueue.main.async {
            // 意外断线也要立即反映到界面；message 为空时使用同一“不可达”文案，
            // 不能让 connected 停留在 true、继续展示旧 PID 而无任何连接提示。
            self.connected = false
            self.lastError = message ?? T("hub.not_running")
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self, generation == self.connectionGeneration else { return }
            self.connect()
        }
    }

    private func readLoop(generation: Int, fd: Int32) {
        var buf = [UInt8](repeating: 0, count: 65536)
        while true {
            lock.lock()
            let current = generation == connectionGeneration && self.fd == fd
            lock.unlock()
            if !current { break }
            let n = read(fd, &buf, buf.count)
            if n <= 0 { break }
            lock.lock()
            guard generation == connectionGeneration, self.fd == fd else {
                lock.unlock(); break
            }
            buffer.append(contentsOf: buf[0..<n])
            let responses = drainLocked()
            lock.unlock()
            for (obj, cb) in responses {
                DispatchQueue.main.async { cb(obj) }
            }
        }
        var shouldReconnect = false
        lock.lock()
        if generation == connectionGeneration && self.fd == fd {
            self.fd = -1
            // 在锁内关闭：connect 看到 fd=-1 后可能立刻创建新 socket；
            // 若先解锁再 close，文件号可能已被新连接复用而误关新 fd。
            close(fd)
            shouldReconnect = true
        }
        lock.unlock()
        if shouldReconnect { scheduleReconnect(generation: generation) }
    }

    /// 调用方必须持有 lock。解析与 pending 取出在同一临界区，避免跨连接串响应。
    private func drainLocked() -> [([String: Any], ([String: Any]) -> Void)] {
        var responses: [([String: Any], ([String: Any]) -> Void)] = []
        while let idx = buffer.firstIndex(of: 0x0A) {
            let line = buffer.subdata(in: buffer.startIndex..<idx)
            buffer.removeSubrange(buffer.startIndex...idx)
            guard !line.isEmpty,
                  let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let id = obj["id"] as? Int,
                  let cb = pending.removeValue(forKey: id)
            else { continue }
            responses.append((obj, cb))
        }
        return responses
    }

    func call(_ method: String, _ params: [String: Any] = [:],
              completion: @escaping ([String: Any]) -> Void) {
        queue.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let currentFD = self.fd
            let generation = self.connectionGeneration
            self.lock.unlock()
            if currentFD < 0 {
                DispatchQueue.main.async { completion(["error": ["message": T("hub.not_connected")]]) }
                return
            }
            self.lock.lock()
            let id = self.nextId
            self.nextId += 1
            self.lock.unlock()
            let req: [String: Any] = ["jsonrpc": "2.0", "id": id,
                                      "method": method, "params": params]
            guard let data = try? JSONSerialization.data(withJSONObject: req) else {
                DispatchQueue.main.async {
                    completion(["error": ["message": T("hub.encode_failed")]])
                }
                return
            }
            self.lock.lock()
            self.pending[id] = completion
            self.lock.unlock()
            var payload = data
            payload.append(0x0A)
            var failedCallback: (([String: Any]) -> Void)?
            var shouldReconnect = false
            payload.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                // 持锁完成整个写循环：防止解锁后断线关闭 fd、新连接复用同一文件号。
                self.lock.lock()
                if generation == self.connectionGeneration && self.fd == currentFD {
                    var sent = 0
                    while sent < raw.count {
                        let n = Darwin.write(currentFD, base.advanced(by: sent), raw.count - sent)
                        if n > 0 {
                            sent += n
                            continue
                        }
                        if n < 0 && errno == EINTR { continue }
                        // n == 0 或其他错误：短写失败，不能把请求当成已发出。
                        self.fd = -1
                        close(currentFD)
                        shouldReconnect = generation == self.connectionGeneration
                        failedCallback = self.pending.removeValue(forKey: id)
                        break
                    }
                } else {
                    failedCallback = self.pending.removeValue(forKey: id)
                }
                self.lock.unlock()
            }
            if let failedCallback {
                DispatchQueue.main.async {
                    failedCallback(["error": ["message": T("hub.not_connected")]])
                }
            }
            if shouldReconnect { scheduleReconnect(generation: generation) }
            DispatchQueue.global().asyncAfter(deadline: .now() + 15) { [weak self] in
                guard let self else { return }
                self.lock.lock()
                let cb = self.pending.removeValue(forKey: id)
                self.lock.unlock()
                if let cb { DispatchQueue.main.async { cb(["error": ["message": T("hub.timeout")]]) } }
            }
        }
    }
}

// MARK: - Root view

struct ContentView: View {
    // 窗口失焦时，所有可点蓝色控件统一切灰。
    @Environment(\.controlActiveState) private var controlActiveState
    @StateObject private var client = HubClient()
    @StateObject private var i18n = LangState()
    @State private var status: HubStatus?
    @State private var groups: [String: [ToolItem]] = [:]
    // 各上游在 limit 模式下的并发上限保留位（D16）。
    // 放在 ContentView 而不是详情页 @State：详情页离开即销毁，
    // 保留位随之丢失，而服务端在 fifo/off 下已把 max_concurrency 强制为 1/0，
    // 用户设定的 limit 上限会永久丢失。
    @State private var limitConcurrencyByUpstream: [String: Int] = [:]
    // 轮询去重：内容没变就不写 @State，避免每秒整页重算（滑动卡顿的主因）。
    @State private var lastStatusKey = ""
    @State private var lastToolsKey = ""
    // admin/status 或 admin/tools 取数失败的提示（不再静默吞掉，界面显示旧值时用户能分辨）。
    @State private var refreshError: String?
    @State private var selected: String? = HomeKey.id
    // 导航历史：返回键按用户实际访问来源回退（首页/上游详情/日志页），不做固定跳转。
    @State private var navHistory: [String] = []
    @State private var logs: [LogEvent] = []
    @State private var clientCalls: [LogTail.ClientCall] = []
    @State private var showAddMCP = false
    // Downstream 在线判定统一口径：最近一次 tool_call 日志时间戳 + 固定 5 分钟窗口。
    // 整组状态每 1 秒重算一次（活跃排序/亮暗随时更新）；窗口重新激活时立即重算。
    @State private var ideNow = Date()
    // 下游 IDE 胶囊 n 选 1：nil=默认跟随「正在亮的第一个」；用户点选后按所选显示；
    // 再点当前显示项则整组收起（ideInfoCollapsed），点其它项重新选定。
    @State private var expandedIDE: String?
    @State private var ideInfoCollapsed = false
    @State private var deviceModel = ""
    @State private var statusTimer: Timer?
    @State private var logTimer: Timer?
    @State private var ideTimer: Timer?

    /// 本机设备图标：优先 system_profiler 的 machine_name（新 Mac 标识符不含 MacBook 字样，
    /// hw.model 不可靠）；未加载完时回退 hw.model 启发式。按机型显示对应 SF Symbol。
    private var deviceSymbol: String {
        let name = deviceModel.isEmpty ? hwModelRaw : deviceModel
        if name.contains("MacBook Pro") || name.contains("MacBookPro") { return "macbook.gen2" }
        if name.contains("MacBook Air") || name.contains("MacBookAir") { return "macbook.gen1" }
        if name.contains("MacBook") { return "macbook" }
        if name.contains("Mac mini") || name.contains("Macmini") { return "macmini" }
        if name.contains("Mac Studio") { return "macstudio" }
        if name.contains("Mac Pro") { return "desktopcomputer" }
        if name.contains("iMac") { return "desktopcomputer" }
        return name.contains("Mac") ? "desktopcomputer" : "laptopcomputer"
    }
    private var hwModelRaw: String {
        var size = 0
        sysctlbyname("hw.model", nil, &size, nil, 0)
        var buf = [CChar](repeating: 0, count: max(1, size))
        sysctlbyname("hw.model", &buf, &size, nil, 0)
        return String(cString: buf)
    }
    /// 异步读一次 system_profiler -json（键名稳定英文，不受系统语言影响），缓存到 deviceModel。
    private func loadDeviceModel() {
        guard deviceModel.isEmpty else { return }
        DispatchQueue.global(qos: .utility).async {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/sbin/system_profiler")
            p.arguments = ["SPHardwareDataType", "-json"]
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = Pipe()
            var name = ""
            do {
                try p.run()
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let arr = obj["SPHardwareDataType"] as? [[String: Any]],
                   let m = arr.first?["machine_name"] as? String { name = m }
            } catch {}
            DispatchQueue.main.async { if !name.isEmpty { deviceModel = name } }
        }
    }

/// Downstream 亮暗分级统一口径（与灵动岛一致）：5 分钟内=在线亮色，
/// 5–30 分钟=暗淡并后退，超过 30 分钟=从列表消失。
let ideOnlineWindow: Double = 300
let ideHideWindow: Double = 1800

private struct DownstreamIDE: Identifiable {
    let key: String
    let name: String
    let upstreams: [String]
    let lastCall: Double
    var id: String { key }
}

/// 按下游 IDE 聚合其调用过的上游。IDE 身份来自 MCP initialize 自报的 clientInfo.name
/// （hub 已记为 client_name）；Trae 与 Trae CN 归一为同一 key 合并，未知客户端回退通用 key。
private var downstreamIDEs: [DownstreamIDE] {
    var ups: [String: Set<String>] = [:]
    var names: [String: String] = [:]
    var last: [String: Double] = [:]
    for e in clientCalls {
        guard isDownstreamClient(e.client), let key = ideKey(e.client) else { continue }
        let up = normUpstream(e.upstream)
        if !up.isEmpty, up != "native", up != "unknown" {
            ups[key, default: []].insert(up)
        }
        if names[key] == nil {
            names[key] = knownIDEs.first { $0.key == key }?.label ?? ideDisplayName(e.client)
        }
        last[key] = max(last[key] ?? 0, e.epoch)
    }
    let now = ideNow.timeIntervalSince1970
    return Set(ups.keys).union(last.keys).map { key in
        DownstreamIDE(key: key, name: names[key] ?? key,
                      upstreams: ups[key].map { Array($0).sorted() } ?? [],
                      lastCall: last[key] ?? 0)
    }
    .filter { d in d.lastCall <= 0 || now - d.lastCall <= ideHideWindow }
    .sorted { a, b in
        let aOn = a.lastCall > 0 && now - a.lastCall <= ideOnlineWindow
        let bOn = b.lastCall > 0 && now - b.lastCall <= ideOnlineWindow
        if aOn != bOn { return aOn }
        if a.lastCall != b.lastCall { return a.lastCall > b.lastCall }
        return a.name.localizedStandardCompare(b.name) == .orderedAscending
    }
}


    var body: some View {
        ZStack {
            NavigationSplitView {
                sidebar
            } detail: {
                detail
            }
            // Apple Notes 同款：系统原生 balanced 样式收放（去掉自定义动画，避免窗口缩放残影）。
            .navigationSplitViewStyle(.balanced)
            .background(Color.clear)
        }
        .id(i18n.lang)
        .containerBackground(Color(nsColor: .windowBackgroundColor), for: .window)
        .background(Color(nsColor: .windowBackgroundColor))
        .frame(minWidth: 1100, idealWidth: 1100, maxWidth: .infinity,
               minHeight: 760, idealHeight: 760, maxHeight: .infinity)
        // 分屏/全屏拉出后回落到最小尺寸，避免留着一个超大空窗。
        .background(WindowSizeNormalizer())
        .onAppear {
            selected = HomeKey.id
            refresh()
            refreshLogs()
            startTimers()
        }
        .onDisappear { stopTimers() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            ideNow = Date()
            refreshClientCalls()
            refreshLogs()
            refresh()
        }
        // 三颗独立原生圆钮：返回 / 首页 / 日志，不使用系统分组胶囊。
        .toolbar {
            ToolbarItem(placement: .navigation) {
                toolbarCircleButton(symbol: "chevron.left", help: T("back")) { goBack() }
            }
            .sharedBackgroundVisibility(.hidden)
            ToolbarItem(placement: .automatic) {
                toolbarCircleButton(symbol: "house", help: T("home"),
                                     dimmed: selected == HomeKey.id) {
                    navHistory.removeAll()
                    navigate(to: HomeKey.id)
                }
                .disabled(selected == HomeKey.id)
                .accessibilityIdentifier("home-button")
            }
            .sharedBackgroundVisibility(.hidden)
            ToolbarItem(placement: .automatic) {
                toolbarCircleButton(symbol: "doc.text.magnifyingglass",
                                    help: T("logs")) { navigate(to: LogsKey.id) }
            }
            .sharedBackgroundVisibility(.hidden)
        }
        .sheet(isPresented: $showAddMCP) { AddMCPSheet() }
    }

    /// 侧栏底部「下游 IDE」：只保留一条图标胶囊；名称/子项等全部收进胶囊里，
    /// 点某个 IDE 图标才在胶囊内展开名称与子项、再点收起，默认不显示。
    /// 亮暗分级沿用灵动岛口径：5 分钟内在线亮色置前、5–30 分钟暗淡后退、超过 30 分钟消失。
    private var sidebarDownstreamDock: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 0) {
                Color.clear.frame(width: SidebarGrid.dotSlot, height: 1)
                Image(systemName: deviceSymbol)
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(Color.green)
                    .help(T("downstream.device", deviceModel.isEmpty ? "Mac" : deviceModel))
                    .frame(width: SidebarGrid.iconSlot, alignment: .center)
                Color.clear.frame(width: SidebarGrid.textGap, height: 1)
                Text(T("downstream.sidebar"))
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
            .padding(.leading, 8).padding(.trailing, 8)

            if downstreamIDEs.isEmpty {
                Text(T("downstream.empty"))
                    .font(.caption2).foregroundStyle(.secondary)
                    .padding(.leading, SidebarGrid.rowInset + SidebarGrid.dotSlot
                             + SidebarGrid.iconSlot + SidebarGrid.textGap)
            } else {
                // 胶囊容器：一排图标 n 选 1；默认展示「正在亮的第一个」的名称与子项，
                // 用户点选其它图标即切换（前一个自动收起），再点当前显示项整组收起。
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        ForEach(downstreamIDEs) { d in
                            let online = ideIsOnline(d)
                            let showing = displayedIDE?.key == d.key
                            Button {
                                withAnimation(.easeInOut(duration: 0.12)) {
                                    if showing {
                                        expandedIDE = nil
                                        ideInfoCollapsed = true
                                    } else {
                                        expandedIDE = d.key
                                        ideInfoCollapsed = false
                                    }
                                }
                            } label: {
                                IDEIcon(key: d.key, label: d.name, online: online, size: 28)
                            }
                            .buttonStyle(.plain)
                            .help("\(d.name) · \(online ? "online" : "offline")")
                            .accessibilityLabel(Text(d.name))
                        }
                    }
                    if let d = displayedIDE {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(d.name)
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(ideIsOnline(d) ? Color.primary : Color.secondary.opacity(0.55))
                                .opacity(ideIsOnline(d) ? 1 : 0.7)
                            ForEach(d.upstreams, id: \.self) { upName in
                                // process 是共享进程池，不是可打开的普通上游；
                                // 没有独立详情页前只展示来源，不制造死链接。
                                if upName == "process" {
                                    HStack(spacing: 6) {
                                        Image(systemName: "arrow.turn.down.right")
                                            .font(.system(size: 10)).foregroundStyle(.tertiary)
                                        Text(T("downstream.process"))
                                            .font(.system(size: 11))
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                        Spacer(minLength: 0)
                                    }
                                    .opacity(ideIsOnline(d) ? 1 : 0.55)
                                } else {
                                    Button {
                                        navigate(to: upName)
                                    } label: {
                                        HStack(spacing: 6) {
                                            Image(systemName: "arrow.turn.down.right")
                                                .font(.system(size: 10)).foregroundStyle(.tertiary)
                                            Text(status?.upstreams.first {
                                                normUpstream($0.name) == upName
                                            }?.displayLabel ?? upName)
                                                .font(.system(size: 11))
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                            Spacer(minLength: 0)
                                        }
                                        .opacity(ideIsOnline(d) ? 1 : 0.55)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                        .padding(.leading, SidebarGrid.rowInset + SidebarGrid.dotSlot)
                        .padding(.top, 4)
                        .transition(.opacity.combined(with: .move(edge: .top)))
                    }
                }
                // 左内距 20 = 上游行内距 8 + 点槽 16 + 32 图标居中偏移 4，
                // 保证胶囊首图标左缘与上方列表每行首图标列严格对齐。
                .padding(.leading, 20).padding(.trailing, 10).padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.primary.opacity(0.07),
                            in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .padding(.leading, 8)
                .padding(.trailing, 8)
            }
        }
        .padding(.vertical, 2)
        .onAppear(perform: loadDeviceModel)
    }

    /// 单个下游 IDE 是否处于 5 分钟在线窗。
    private func ideIsOnline(_ d: DownstreamIDE) -> Bool {
        d.lastCall > 0 && ideNow.timeIntervalSince1970 - d.lastCall <= ideOnlineWindow
    }

    /// 当前应展示信息的下游 IDE：手动选中优先；默认跟随正在亮的第一个（无在线则取最靠前）。
    private var displayedIDE: DownstreamIDE? {
        if ideInfoCollapsed { return nil }
        if let key = expandedIDE { return downstreamIDEs.first { $0.key == key } }
        return downstreamIDEs.first(where: { ideIsOnline($0) }) ?? downstreamIDEs.first
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                navigate(to: HomeKey.id)
            } label: {
                // 与上游行同一三槽网格：点槽 16 → 图标槽 40 → 间距 8 → 文字左缘 72；
                // 应用标与各行上游图标同列中心、同 24pt 画布、垂直居中。
                HStack(alignment: .center, spacing: 0) {
                    Circle()
                        .fill(health.color)
                        .frame(width: 8, height: 8)
                        .frame(width: SidebarGrid.dotSlot, alignment: .center)
                    AIOMMark(size: 28)
                        .frame(width: SidebarGrid.iconSlot, alignment: .center)
                    Color.clear.frame(width: SidebarGrid.textGap, height: 1)
                    Text(appDisplayName)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(selected == HomeKey.id ? Color.primary : Color.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(health.helpText)
            .padding(.top, 8)
            .padding(.leading, 8)

            Rectangle()
                .fill(Color(nsColor: .separatorColor))
                .frame(height: 1)
                .padding(.horizontal, 8)

            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .center, spacing: 6) {
                        Text(T("upstreams"))
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .lineLimit(1).minimumScaleFactor(0.7)
                        Spacer(minLength: 2)
                        Button { showAddMCP = true } label: {
                            Image(systemName: "plus")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(Color.white)
                                .frame(width: 28, height: 28)
                                .background(controlActiveState == .key ? Brand.blue : Color.gray.opacity(0.55), in: .circle)
                                .overlay(Circle().strokeBorder(Color.white.opacity(0.22), lineWidth: 0.5))
                        }
                        .buttonStyle(.plain)
                        .help(T("add.help"))
                    }
                    // 三区块标题同网格：文字左缘 = 点槽 16 + 图标槽 40 + 间距 8（相对内容区）。
                    .padding(.leading, SidebarGrid.rowInset + SidebarGrid.dotSlot
                             + SidebarGrid.iconSlot + SidebarGrid.textGap)
                    .padding(.trailing, 8)
                    .padding(.top, 6)
                    ForEach(status?.upstreams ?? []) { up in
                        sidebarUpstreamRow(up)
                    }
                }
            }
            // 上游列表必须保留最小高度：下游 IDE 面板是同一 VStack 里固定在底部的兄弟节点，
            // 展开时它的增量高度会直接从 ScrollView 的份额里扣掉，尾部行（如第 8 项
            // 「会话中枢」）就被裁掉半行；scrollIndicators(.hidden) 又去掉了唯一的溢出提示。
            // 给一个最小高度后，空间不够时由 ScrollView 自身滚动承接，而不是把行裁掉。
            .frame(minHeight: 120)
            .scrollIndicators(.visible)

            // 底部固定：下游 IDE 查看 tab（只显示连接成功/有调用的下游）+ 语言切换。
            Divider().opacity(0.2)
            sidebarDownstreamDock
            Divider().opacity(0.2)

            HStack(spacing: 6) {
                langButton(.zh)
                langButton(.en)
            }
        }
        .padding(12)
        // 侧栏改成不透明底色：避免系统 vibrancy 在分屏下持续重算模糊。
        .background(Color(nsColor: .windowBackgroundColor))
        .navigationSplitViewColumnWidth(min: 264, ideal: 264, max: 264)
    }

    /// 工具栏圆钮：返回/首页/日志三颗同尺寸、同圆度、同材质，等距排列。
    private func toolbarCircleButton(symbol: String, help: String,
                                     dimmed: Bool = false,
                                     action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.primary)
                .frame(width: 28, height: 28)
                .background(Color.primary.opacity(0.08), in: .circle)
                .opacity(dimmed ? 0.35 : 1)
        }
        .buttonStyle(.plain)
        .help(help)
        // 三颗钮的 SF Symbol 默认辅助名都叫 Back，逐一改成语义名（返回/首页/日志）。
        .accessibilityLabel(Text(help))
    }

    /// 统一导航入口：记录来源页，保证返回键按真实访问历史回退。
    private func startTimers() {
        stopTimers()
        statusTimer = Timer(timeInterval: 2, repeats: true) { _ in refresh() }
        logTimer = Timer(timeInterval: 3, repeats: true) { _ in refreshLogs() }
        ideTimer = Timer(timeInterval: 1, repeats: true) { _ in
            ideNow = Date()
            refreshClientCalls()
        }
        // Timer(timeInterval:) 尚未加入 RunLoop；只注册一次 common，避免 scheduledTimer 后重复 add。
        for timer in [statusTimer, logTimer, ideTimer].compactMap({ $0 }) {
            RunLoop.main.add(timer, forMode: .common)
        }
    }

    private func stopTimers() {
        statusTimer?.invalidate(); statusTimer = nil
        logTimer?.invalidate(); logTimer = nil
        ideTimer?.invalidate(); ideTimer = nil
    }

    private func navigate(to target: String?) {
        guard let target, target != selected else { return }
        if let cur = selected { navHistory.append(cur) }
        if navHistory.count > 50 { navHistory.removeFirst(navHistory.count - 50) }
        selected = target
    }

    /// 返回上一来源页；无历史时回首页（启动直开详情等兜底）。
    private func goBack() {
        while let last = navHistory.popLast() {
            if last != selected { selected = last; return }
        }
        if selected != HomeKey.id { selected = HomeKey.id }
    }

    private var health: HubHealth {
        Health.evaluate(status: status, logs: logs)
    }

    @ViewBuilder
    private var detail: some View {
        // 用官方 NavigationStack + navigationDestination push 详情页，让系统生成原生返回键。
        // 日志页与上游详情页同级 push：宽度继承主窗口安全区，不再是窄条 sheet。
        NavigationStack {
            HomeDashboard(client: client, status: status, logs: logs, clientCalls: clientCalls,
                          connected: client.connected, lastError: client.lastError,
                          refreshError: refreshError,
                          onRefresh: { done in refresh(completion: done) },
                          onRefreshLogs: { refreshLogs() },
                          onSelectUpstream: { navigate(to: $0) })
                .padding(.horizontal, 12).padding(.bottom, 12)
                .navigationDestination(isPresented: Binding(
                    get: { selected != HomeKey.id && selected != nil },
                    set: { if !$0 { selected = HomeKey.id } }
                )) {
                    if selected == LogsKey.id {
                        LogPage()
                            .padding(.horizontal, 12).padding(.bottom, 12)
                            .navigationBarBackButtonHidden(true)
                    } else if let name = selected,
                              let up = status?.upstreams.first(where: { $0.name == name }) {
                        UpstreamDetail(client: client, up: up, oauth: status?.oauth[name],
                                       tools: groups[name] ?? [],
                                       http: status?.http, logs: logs,
                                       globalMax: status?.global_max_concurrency,
                                       limitConcurrency: Binding(
                                        get: { self.limitConcurrencyByUpstream[up.name] },
                                        set: { self.limitConcurrencyByUpstream[up.name] = $0 }),
                                       onChanged: { refresh() })
                            .padding(.horizontal, 12).padding(.bottom, 12)
                            .navigationBarBackButtonHidden(true)
                    } else if let name = selected {
                        // 选中项不在当前 status 列表里时不再静默空白：明确报错并可刷新。
                        VStack(spacing: 10) {
                            Image(systemName: "exclamationmark.triangle")
                                .font(.system(size: 26))
                                .foregroundStyle(.orange)
                            Text(T("detail.missing", name))
                                .font(.system(size: 13, weight: .semibold))
                            Text(T("detail.missing_hint"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Button(T("refresh")) { refresh() }
                                .buttonStyle(.glassProminent)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
        }
        // 系统 NavigationStack 会再塞一个返回键；全局返回键已固定提供，这里统一隐藏系统键。
        .navigationBarBackButtonHidden(true)
    }

    private func sidebarUpstreamRow(_ up: UpstreamInfo) -> some View {
        let isSelected = selected == up.name
        let shape = RoundedRectangle(cornerRadius: Radii.window - 8, style: .continuous)
        return Button {
            navigate(to: up.name)
        } label: {
            HStack(alignment: .center, spacing: 0) {
                // 严格三槽对齐：绿点槽 16 → 图标槽 40 → 间距 8 → 文字；全部同一中心线。
                Circle()
                    .fill(up.enabled ? (up.ready ? Color.green : Color.orange) : Color.gray)
                    .frame(width: 8, height: 8)
                    .frame(width: SidebarGrid.dotSlot, alignment: .center)
                UpstreamIcon(name: up.name)
                    .frame(width: SidebarGrid.iconSlot, alignment: .center)
                Color.clear.frame(width: SidebarGrid.textGap, height: 1)
                VStack(alignment: .leading, spacing: 4) {
                    Text(up.displayLabel).font(.system(size: 13, weight: .medium))
                    HStack(spacing: 4) {
                        sideTag(T("upstream.tools", up.tools), width: 54)
                        sideTag(up.mode, width: 54)
                    }
                }
                Spacer(minLength: 0)
                if up.qlen + up.active > 0 {
                    Text("\(up.qlen + up.active)")
                        .font(.caption2)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Color.primary.opacity(0.06), in: Capsule())
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background {
                if isSelected {
                    // 选中行用纯色高亮，不再叠玻璃模糊：侧栏每秒随状态重算，模糊太贵。
                    shape.fill(Color.primary.opacity(0.09))
                }
            }
            .overlay {
                if isSelected {
                    shape.strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5)
                }
            }
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .help(T("upstream.help", up.displayLabel))
    }

    private func sideTag(_ s: String, width: CGFloat) -> some View {
        Text(s)
            .font(.system(size: 9))
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .frame(width: width, height: 16)
            .background(Color.primary.opacity(0.07), in: Capsule())
    }

    private func langButton(_ l: AppLang) -> some View {
        Button {
            i18n.lang = l
        } label: {
            // 勾选图标用 overlay 画在文字左侧的固定槽位，不参与 HStack 排版：
            // 否则当前语言的按钮会多出一个 12pt 图标把文字整体右移约 17pt，
            // 两个按钮虽然等宽但文字不在同一位置，切换语言时文字还会左右跳动。
            Text(l == .zh ? T("lang.zh") : T("lang.en"))
                .font(.system(size: 14, weight: .medium))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
                .background(Color.primary.opacity(0.06),
                            in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(alignment: .leading) {
                    if i18n.lang == l {
                        Image(systemName: "checkmark")
                            .font(.system(size: 12, weight: .bold))
                            .padding(.leading, 8)
                    }
                }
        }
        .buttonStyle(.plain)
        .help(T("language"))
    }

    /// 把服务端返回的 error 字段整理成可展示的一行文本。
    private func errorText(_ resp: [String: Any], fallback: String) -> String {
        if let err = resp["error"] as? [String: Any] {
            if let msg = err["message"] as? String, !msg.isEmpty { return msg }
            if let code = err["code"] as? Int { return "\(fallback)（code \(code)）" }
        }
        if let msg = resp["error"] as? String, !msg.isEmpty { return msg }
        return fallback
    }

    private func refresh(completion: (() -> Void)? = nil) {
        let group = DispatchGroup()
        group.enter()
        client.call("admin/status") { resp in
            defer { group.leave() }
            guard let result = resp["result"] as? [String: Any],
                  let data = try? JSONSerialization.data(withJSONObject: result,
                                                         options: [.sortedKeys]),
                  let decoded = try? JSONDecoder().decode(HubStatus.self, from: data)
            else {
                // 取数失败不能静默：否则界面继续显示上一次的 PID / 工具数，
                // 用户无法分辨「数据是旧的」还是「刚拉到的」。
                self.refreshError = self.errorText(resp, fallback: T("hub.status_failed"))
                return
            }
            self.refreshError = nil
            // sortedKeys 保证同内容同字节；内容不变就不触发视图重算。
            let key = data.base64EncodedString()
            guard key != lastStatusKey else { return }
            lastStatusKey = key
            status = decoded
        }
        group.enter()
        client.call("admin/tools") { resp in
            defer { group.leave() }
            guard let result = resp["result"] as? [String: Any],
                  let raw = result["groups"] as? [String: [[String: Any]]],
                  let data = try? JSONSerialization.data(withJSONObject: result,
                                                         options: [.sortedKeys])
            else {
                self.refreshError = self.errorText(resp, fallback: T("hub.tools_failed"))
                return
            }
            let key = data.base64EncodedString()
            guard key != lastToolsKey else { return }
            lastToolsKey = key
            var out: [String: [ToolItem]] = [:]
            for (k, arr) in raw {
                out[k] = arr.compactMap { d in
                    guard let n = d["name"] as? String else { return nil }
                    return ToolItem(name: n, description: d["description"] as? String ?? "",
                                    enabled: d["enabled"] as? Bool,
                                    effectiveLimit: (d["effective_limit"] as? NSNumber)?.intValue,
                                    configuredLimit: (d["configured_limit"] as? NSNumber)?.intValue)
                }
            }
            groups = out
        }
        group.notify(queue: .main) { completion?() }
    }

    /// 低频轻量刷新：只读下游调用索引（增量），供 IDE 面板 1 秒级排序使用。
    private func refreshClientCalls() {
        DispatchQueue.global(qos: .utility).async {
            let calls = LogTail.readClientCalls()
            DispatchQueue.main.async {
                if calls.count != clientCalls.count || calls.last?.epoch != clientCalls.last?.epoch {
                    clientCalls = calls
                }
            }
        }
    }

    private func refreshLogs() {
        DispatchQueue.global(qos: .utility).async {
            let parsed = LogTail.read()
            let calls = LogTail.readClientCalls()
            DispatchQueue.main.async {
                if parsed.count != logs.count || parsed.last?.id != logs.last?.id {
                    logs = parsed
                }
                if calls.count != clientCalls.count || calls.last?.epoch != clientCalls.last?.epoch {
                    clientCalls = calls
                }
            }
        }
    }
}

/// 依附在视图里的窗口绑定探针：视图挂进窗口时立刻回调，
/// 保证 WindowSizeNormalizer 不再错过绑定时机。
private final class WindowBindingProxy: NSView {
    var onWindowChange: ((NSWindow) -> Void)?
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let window { onWindowChange?(window) }
    }
}

/// 退出全屏/分屏后把窗口回落到最小尺寸；启动时不强制改用户已保存的尺寸。
private struct WindowSizeNormalizer: NSViewRepresentable {
    final class Coordinator: NSObject {
        weak var window: NSWindow?
        weak var proxy: WindowBindingProxy?
        private var observing: NSWindow?

        /// 绑定到具体窗口（幂等）：注册退出全屏观察者，并在贴满屏幕时回落。
        func bind(_ window: NSWindow) {
            guard observing !== window else { return }
            if let observing {
                NotificationCenter.default.removeObserver(
                    self, name: NSWindow.didExitFullScreenNotification, object: observing)
            }
            self.window = window
            observing = window
            // 不在启动时按“高度接近屏幕”重置窗口。大屏上用户手动拉高的普通窗口
            // 也会满足这个条件；只有真正收到 didExitFullScreen 才回落到最小尺寸。
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(Coordinator.exitFullScreen(_:)),
                name: NSWindow.didExitFullScreenNotification,
                object: window)
        }

        @objc func exitFullScreen(_ note: Notification) {
            window?.setContentSize(NSSize(width: 1100, height: 760))
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        // 视图挂进窗口的时刻不确定：用 viewDidMoveToWindow 触发一次。
        // 原实现在 DispatchQueue.main.async 里取 view.window，取不到就直接 return，
        // 之后再也不会注册 didExitFullScreen 观察者 → 退出全屏/分屏后不回落。
        let proxy = WindowBindingProxy()
        proxy.onWindowChange = { window in
            context.coordinator.bind(window)
        }
        view.addSubview(proxy)
        context.coordinator.proxy = proxy
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}

// MARK: - 全局路由键与输入框判定

enum HomeKey {
    static let id = "__home__"
}

enum LogsKey {
    static let id = "__logs__"
}

/// 本应用自身的 MCP 客户端标识：不写进下游 IDE 列表，也不参与下游统计。
func isOwnClientName(_ name: String) -> Bool {
    let n = name.lowercased()
    return n.contains("aio-mcp") || n.contains("aiomcp") || n.contains("aio mcp")
}

// MARK: - Home dashboard

struct HomeDashboard: View {
    @Environment(\.controlActiveState) private var controlActiveState
    let client: HubClient
    let status: HubStatus?
    let logs: [LogEvent]
    let clientCalls: [LogTail.ClientCall]
    let connected: Bool
    let lastError: String?
    // 管理面取数失败的提示（ContentView 的 admin/status / admin/tools 失败时非空）。
    let refreshError: String?
    let onRefresh: (@escaping () -> Void) -> Void
    // 点刷新时同步刷新日志表（否则要等 3 秒定时器）。
    let onRefreshLogs: () -> Void
    let onSelectUpstream: (String) -> Void

    @State private var issueLabelIsCopy = false   // 点异常卡：「异常」动画变「复制」
    // 日志浏览器筛选：结果 all/ok/failed（与行状态 callState 同值域）、上游 all/内部名/native、
    // 窗口秒数（0=全部，默认全部，不再默认时间窗）。
    @State private var resultFilter = "all"
    @State private var upstreamFilter = "all"
    @State private var clientFilter = "all"
    @State private var logWindow: Int = 0
    // 鼠标点选行只保留选中底色。
    @State private var selectedCallId: String?
    @State private var taskNotice = ""
    // 刷新按钮：环状对称旋转，最多 0.9 秒即停，不等慢请求。
    @State private var refreshing = false
    // 旋转起始时刻：TimelineView 按 (now - spinStart) 算角度，匀速无循环接缝。
    @State private var spinStart = Date()
    // 刷新代次：旧一轮的兜底计时不会停掉新一轮动画。
    @State private var refreshGeneration = 0
    // 六列共用同一把尺子：窗口变宽变窄都按 32/19/9/10/18/12 分配，
    // 表头与数据行使用完全相同的宽度、间距和水平内距，避免上下错位。
    private struct CallColumns {
        let tool: CGFloat
        let client: CGFloat
        let result: CGFloat
        let time: CGFloat
        let upstream: CGFloat
        let duration: CGFloat
        let spacing: CGFloat = 8
        let horizontalPadding: CGFloat = 4
    }

    private func callColumns(_ width: CGFloat) -> CallColumns {
        let ratios: [CGFloat] = [0.32, 0.19, 0.09, 0.10, 0.18, 0.12]
        let available = max(0, width - 5 * 8 - 2 * 4)
        let widths = ratios.map { floor(available * $0) }
        return CallColumns(tool: widths[0], client: widths[1], result: widths[2],
                           time: widths[3], upstream: widths[4], duration: widths[5])
    }

    private func clientLabel(_ raw: String?) -> String {
        guard let raw, !raw.isEmpty, raw != "unknown" else { return T("client.unknown") }
        return ideDisplayName(raw)
    }

    private var selectedClientLabel: String {
        if clientFilter == "__unknown__" { return T("client.unknown") }
        if let hit = knownClients.first(where: { $0.key == clientFilter }) { return hit.label }
        return clientLabel(clientFilter)
    }

    private var knownClients: [(key: String, label: String)] {
        // 与侧栏共用 32MB 调用索引，避免旧客户端离开首页日志尾部后从筛选菜单消失。
        var byKey: [String: String] = [:]
        for call in clientCalls {
            guard isDownstreamClient(call.client) else { continue }
            let key = ideKey(call.client) ?? call.client
            guard key != "unknown" else { continue }
            byKey[key] = clientLabel(call.client)
        }
        return byKey.map { ($0.key, $0.value) }
            .sorted { $0.label < $1.label }
    }


    private var currentNames: Set<String> {
        Set((status?.upstreams ?? []).map { normUpstream($0.name) })
    }

    private func belongsHere(_ e: LogEvent) -> Bool {
        guard let upstream = e.upstream else { return true }
        if upstream == "native" || upstream == "process" { return true }
        return currentNames.contains(normUpstream(upstream))
    }

    private var recentCutoff: Double {
        Date().timeIntervalSince1970 - Health.recentWindow
    }

    /// 调用表面显示全部日志（不只 tool_call），可按失败/上游/时间窗筛选。
    /// 结果筛选与行状态文案同源（callState）：failed=异常行（含 admin 真实 Error），ok=成功行；
    /// 排队/执行为进行中状态，只出现在「全部」。
    private var calls: [LogEvent] {
        let cutoff = logWindow > 0 ? Date().timeIntervalSince1970 - Double(logWindow) : 0
        return Array(logs.filter { e in
            guard e.epoch >= cutoff, belongsHere(e) else { return false }
            if upstreamFilter != "all" {
                if upstreamFilter == "__native__" {
                    guard e.upstream == nil || e.upstream == "native" || e.upstream == "process"
                    else { return false }
                } else if normUpstream(e.upstream ?? "") != normUpstream(upstreamFilter) {
                    return false
                }
            }
            if clientFilter != "all" {
                let raw = e.clientName?.isEmpty == false ? e.clientName! : "unknown"
                if clientFilter == "__unknown__" {
                    guard raw.lowercased() == "unknown" || ideKey(raw) == "unknown" else { return false }
                } else {
                    guard ideKey(raw) == clientFilter || raw == clientFilter else { return false }
                }
            }
            switch resultFilter {
            case "failed": return callState(e) == .failed
            case "ok": return callState(e) == .ok
            default: return true
            }
        }.suffix(200).reversed())
    }


    private var issues: [LogEvent] {
        // 完整窗口结果用于计数与复制；展示层不截断，避免数字停在 50。
        Array(logs.filter {
            $0.isIssue && $0.epoch > recentCutoff && belongsHere($0)
        }.reversed())
    }
    // 排队/执行数取服务端实时 qlen/active，并包含 process 伪上游。
    private var queued: Int {
        (status?.upstreams.reduce(0) { $0 + $1.qlen } ?? 0) + (status?.process_qlen ?? 0)
    }
    private var running: Int {
        (status?.upstreams.reduce(0) { $0 + $1.active } ?? 0) + (status?.process_active ?? 0)
    }
    private var rate: String {
        // 成功率与「最近工具调用」列表同口径：列表内全部 tool_call（含 admin/__qa），
        // 有记录即按 成功数/总数 显示；仅列表内确无任何调用时才显示占位符。
        let measured = calls.filter {
            $0.event == "tool_call" && $0.status != "queued" && $0.state != "pending"
        }
        guard !measured.isEmpty else { return "—" }
        let ok = measured.filter { $0.ok == true }.count
        return "\(Int((Double(ok) / Double(measured.count) * 100).rounded()))%"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            metrics
            // 上游列表只在左侧栏展示；中心「上游状态」卡片已删（重复且状态口径易不一致）。
            // 异常只在统计卡显示条数；明细统一在「最近工具调用」里筛选查看，不再单独占一块。
            callsCard
                .frame(maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 16) {
            // 左侧：AIO 标 + 标题（绿点已去掉，健康色由侧栏标题承载）。
            HStack(spacing: 10) {
                AIOMMark(size: 30)
                Text(appDisplayName)
                    .font(.system(size: 26, weight: .semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            Spacer(minLength: 8)
            // 右侧状态：12pt + fixedSize 保证一行不换行；靠左让出刷新按钮空间。
            VStack(alignment: .trailing, spacing: 3) {
                HStack(spacing: 5) {
                    if let s = status {
                        Text(T("header.pid", s.pid))
                        Text("·").foregroundStyle(Color.secondary.opacity(0.6))
                        if let v = s.server_version, !v.isEmpty {
                            Text("v\(v)")
                            Text("·").foregroundStyle(Color.secondary.opacity(0.6))
                        }
                        Text(T("header.upstreams_tools", s.upstreams.count, s.tools_total))
                    }
                }
                .fixedSize(horizontal: true, vertical: false)
                if !connected, let lastError {
                    Text(lastError).font(.caption2).foregroundStyle(.red)
                }
                if let refreshError {
                    Text(refreshError).font(.caption2).foregroundStyle(.orange)
                }
            }
            .font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
            // 刷新按钮：白色圆环匀速旋转（中心对称），0.9 秒封顶，慢请求也不长转。
            Button {
                guard !refreshing else { return }
                refreshGeneration += 1
                let gen = refreshGeneration
                spinStart = Date()
                refreshing = true
                // 点「刷新」必须同时刷新调用表：原实现只走 refresh()，
                // 「最近工具调用」要等 3 秒定时器才更新，用户点完看不到表格变化，
                // 容易误判刷新无效。
                onRefreshLogs()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) {
                    finishRefresh(gen: gen)
                }
                onRefresh {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                        finishRefresh(gen: gen)
                    }
                }
            } label: {
                ZStack {
                    // 圆环只在刷新期间存在于视图树；移除即停转，不会隐藏后继续重绘。
                    if refreshing {
                        // 旋转由 TimelineView 按时间戳直接算角度：匀速、无循环接缝。
                        // 旧实现用 withAnimation(.linear.repeatForever) 把 spinAngle 0→360，
                        // 但 0° 与 360° 视觉等价，repeatForever 在循环边界走最短路径（0 位移），
                        // 每圈到顶部就顿一下；外层 .animation(value:refreshing) 的隐式事务
                        // 还会在起止时干扰旋转——这就是「刷新动画不连续」的根因。
                        // 现按经过时间 mod 周期取角，逐帧连续，不再依赖 repeatForever。
                        TimelineView(.animation) { context in
                            let elapsed = context.date.timeIntervalSince(spinStart)
                            let angle = (elapsed / 0.7).truncatingRemainder(dividingBy: 1) * 360
                            Circle()
                                .trim(from: 0, to: 0.25)
                                .stroke(Color.white,
                                        style: StrokeStyle(lineWidth: 2, lineCap: .round))
                                .frame(width: 14, height: 14)
                                .rotationEffect(.degrees(angle))
                        }
                        .transition(.opacity)
                    } else {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(Color.white)
                            .transition(.opacity)
                    }
                }
                .animation(.easeInOut(duration: 0.16), value: refreshing)
                .frame(width: 16, height: 16)
                .frame(width: 28, height: 28)
                .background(controlActiveState == .key ? Brand.blue : Color.gray.opacity(0.55), in: .circle)
            }
            .buttonStyle(.plain)
            .help(T("refresh"))
        }
        .padding(14)
        .frame(maxWidth: .infinity, minHeight: 60, alignment: .leading)
        .glassCard(Radii.card)
    }

    /// 结束本轮刷新：移除圆环即停转（TimelineView 随视图移除而停，无残留重绘）。
    /// 角度由时间戳驱动，不再需要无动画事务归零。
    private func finishRefresh(gen: Int) {
        guard gen == refreshGeneration else { return }
        refreshing = false
    }

    private var metrics: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: 4),
                  spacing: 10) {
            metric(T("metric.queued"), "\(queued)", "hourglass", .orange)
            metric(T("metric.running"), "\(running)", "bolt.fill", .green)
            metric(T("metric.success"), rate, "checkmark.seal.fill", .blue)
            // 异常条数：数值左、图标+标签右，与其它三卡同一网格；复制按钮固定 14pt 占位避免挤压标签。
            HStack(spacing: 0) {
                Text("\(issues.count)")
                    .font(.system(size: 28, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(Color.red)
                    .lineLimit(1).minimumScaleFactor(0.75)
                    .frame(maxWidth: .infinity, alignment: .center)
                HStack(spacing: 5) {
                    Image(systemName: issueLabelIsCopy ? "doc.on.doc" : "exclamationmark.triangle.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(issueLabelIsCopy ? Color.secondary : Color.red)
                    Text(issueLabelIsCopy ? T("copy") : T("metric.issues"))
                        .font(.system(size: 15, weight: .semibold))
                        .lineLimit(1).minimumScaleFactor(0.6)
                        .animation(.easeInOut(duration: 0.18), value: issueLabelIsCopy)
                        .contentTransition(.opacity)
                }
                .frame(maxWidth: .infinity, alignment: .center)
            }
            .padding(12)
            .frame(maxWidth: .infinity, minHeight: 74)
            .glassCard(18)
            .contentShape(Rectangle())
            .onTapGesture {
                guard !issues.isEmpty else { return }
                withAnimation(.easeInOut(duration: 0.18)) {
                    if issueLabelIsCopy {
                        copyAllIssues()
                        issueLabelIsCopy = false
                    } else {
                        issueLabelIsCopy = true
                    }
                }
            }
        }
    }

    private func metric(_ title: String, _ value: String,
                        _ icon: String, _ tint: Color) -> some View {
        // 数值居中于左半、图标+标签居中于右半（内容与详情页统计卡共用）。
        StatTileContent(value: value, label: title, icon: icon, tint: tint)
            .glassCard(18)
    }






    /// 原生菜单项：系统 Button（hover 由系统高亮），选中项带官方勾标记，文字左对齐。
    private func menuItem(_ title: String, selected: Bool,
                          action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if selected {
                    Image(systemName: "checkmark")
                }
                Text(title)
                Spacer(minLength: 8)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// 筛选胶囊：未生效（All）时是中性玻璃，不常驻蓝底；
    /// 只有选中了具体筛选值（active）才用蓝底白字提示「该筛选正在生效」。
    @ViewBuilder
    private func filterMenu<Content: View>(_ label: String, value: String,
                                          active: Bool,
                                          @ViewBuilder menu: () -> Content) -> some View {
        Menu {
            menu()
        } label: {
            HStack(spacing: 4) {
                Text(label)
                Text(value).lineLimit(1).truncationMode(.middle)
            }
            .font(.system(size: 12, weight: active ? .semibold : .medium))
            .foregroundStyle(active ? Color.white : Color.primary)
            .lineLimit(1)
            .padding(.horizontal, 11)
            .frame(height: 28)
            .background(active ? (controlActiveState == .key ? Brand.blue : Color.gray.opacity(0.55))
                        : Color.primary.opacity(0.07), in: .capsule)
            .overlay(Capsule().strokeBorder(active ? Color.white.opacity(0.22)
                                                   : Color.primary.opacity(0.10),
                                            lineWidth: 0.5))
        }
        .buttonStyle(.plain)
        // 不用 .borderlessButton：该样式把 label 渲染成无边框accent色文字并吞掉玻璃胶囊背景
        // （实测截图为蓝色文字列头式）。默认 menuStyle 才原样渲染 label 的 glassEffect 胶囊。
        .menuIndicator(.hidden)
        .fixedSize(horizontal: true, vertical: false)
    }

    private var callsCard: some View {
        // 收紧标题→表头、表头→首行的空隙；字体与滚动逻辑保持不变。
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(T("calls.title"))
                    .font(.system(size: 15, weight: .semibold))
                if !taskNotice.isEmpty {
                    Text(taskNotice)
                        .font(.caption2).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.tail)
                }
                Spacer()
            }
            // 横向筛选条：Time / Result / Upstream / Downstream。
            ScrollView(.horizontal) {
                HStack(spacing: 6) {
                Text(T("filter.conditions") + T("label_colon"))
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .padding(.trailing, 4)
                filterMenu(T("filter.time"), value: logWindow == 0 ? T("filter.all") : T("filter.minutes", logWindow / 60),
                           active: logWindow != 0) {
                    ForEach([0, 300, 1800, 3600], id: \.self) { sec in
                        menuItem(sec == 0 ? T("filter.all") : T("filter.minutes", sec / 60),
                                 selected: logWindow == sec) { logWindow = sec }
                    }
                }
                filterMenu(T("filter.result"), value: resultFilter == "all" ? T("filter.all")
                                    : (resultFilter == "ok" ? T("result.ok") : T("result.fail")),
                           active: resultFilter != "all") {
                    menuItem(T("filter.all"), selected: resultFilter == "all") { resultFilter = "all" }
                    menuItem(T("result.ok"), selected: resultFilter == "ok") { resultFilter = "ok" }
                    menuItem(T("result.fail"), selected: resultFilter == "failed") { resultFilter = "failed" }
                }
                filterMenu(T("filter.upstream"), value: upstreamFilter == "all" ? T("filter.all")
                                    : (upstreamFilter == "__native__" ? T("filter.native")
                                       : (status?.upstreams.first { $0.name == upstreamFilter }?.displayLabel ?? upstreamFilter)),
                           active: upstreamFilter != "all") {
                    menuItem(T("filter.all"), selected: upstreamFilter == "all") { upstreamFilter = "all" }
                    menuItem(T("filter.native"), selected: upstreamFilter == "__native__") { upstreamFilter = "__native__" }
                    ForEach(status?.upstreams ?? []) { up in
                        menuItem(up.displayLabel, selected: upstreamFilter == up.name) { upstreamFilter = up.name }
                    }
                }
                filterMenu(T("filter.client"), value: clientFilter == "all" ? T("filter.all")
                                    : selectedClientLabel,
                           active: clientFilter != "all") {
                    menuItem(T("filter.all"), selected: clientFilter == "all") { clientFilter = "all" }
                    menuItem(T("client.unknown"), selected: clientFilter == "__unknown__") { clientFilter = "__unknown__" }
                    ForEach(knownClients.filter { $0.key != "unknown" }, id: \.key) { item in
                        menuItem(item.label, selected: clientFilter == item.key) {
                            clientFilter = item.key
                        }
                    }
                }
                }
            }
            .scrollIndicators(.hidden)

            GeometryReader { geo in
                let cols = callColumns(geo.size.width)
                VStack(spacing: 6) {
                    // 表头与数据行共用同一组比例列。
                    HStack(spacing: cols.spacing) {
                        Text(T("col.tool")).frame(width: cols.tool, alignment: .leading)
                        Text(T("col.client")).frame(width: cols.client, alignment: .leading)
                        Text(T("col.result")).frame(width: cols.result, alignment: .center)
                        Text(T("col.time")).frame(width: cols.time, alignment: .center)
                        Text(T("col.upstream")).frame(width: cols.upstream, alignment: .leading)
                        Text(T("col.duration")).frame(width: cols.duration, alignment: .trailing)
                    }
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.tertiary)
                    .padding(.horizontal, cols.horizontalPadding)

                    Divider().opacity(0.25)

                    if calls.isEmpty {
                        emptyState(T("calls.empty"))
                    } else {
                        ScrollViewReader { proxy in
                            ScrollView {
                                LazyVStack(alignment: .leading, spacing: 0) {
                                    ForEach(calls) { c in
                                        callRow(c, columns: cols).id(c.id)
                                    }
                                    Color.clear.frame(height: 1).id("calls-bottom")
                                }
                                .padding(.bottom, 8)
                            }
                            .scrollIndicators(.hidden)
                            .onChange(of: calls.count) { _, _ in
                                // calls 是「新→旧」倒序（见 calls 计算处的 .reversed()），
                                // 最新一条在列表顶部。原先滚到 "calls-bottom"（ForEach 之后、
                                // 即最旧一端），每来一条新调用就把用户甩到最旧记录。
                                // 正确做法：滚到顶部（最新一条）。
                                withAnimation(.easeOut(duration: 0.18)) {
                                    if let top = calls.first {
                                        proxy.scrollTo(top.id, anchor: .top)
                                    }
                                }
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity,
               alignment: .topLeading)
        .glassCard(Radii.card)
    }

    private enum CallState {
        case ok, queued, running, timeout, failed, info
    }

    // 行状态按事件类型映射（JSONL 实测：queue_enqueue/queue_start/process_wait/log/tool_error
    // 均无 status/ok 字段），与「结果」筛选共用同一值域。
    private func callState(_ c: LogEvent) -> CallState {
        switch c.event {
        case "queue_enqueue": return .queued
        case "queue_start": return .running
        case "process_wait":
            if c.state == "error" || c.state == "cancelled" || c.resultIsError == true {
                return .failed
            }
            if c.state == "queued" { return .queued }
            if c.state == "running" || c.finished != true { return .running }
            return .ok
        case "log": return .info
        case "tool_error", "call_reject", "queue_error": return .failed
        default: break
        }
        if c.status == "timeout_pending" || c.state == "timeout_pending" { return .timeout }
        if c.status == "queued" || c.state == "pending" { return .queued }
        if c.status == "running" { return .running }
        if c.ok == false || c.status == "error" { return .failed }
        return .ok
    }

    private func callStateText(_ c: LogEvent) -> String {
        switch callState(c) {
        case .ok: return T("result.ok")
        case .queued:
            if let n = c.queueLen { return T("call.queued_n", n) }
            return T("call.queued")
        case .running: return T("call.running")
        case .timeout: return T("call.timeout_pending")
        case .failed: return T("call.failed")
        case .info: return T("call.info")
        }
    }

    private func callStateColor(_ c: LogEvent) -> Color {
        switch callState(c) {
        case .ok: return .green
        case .queued, .running: return .yellow
        case .timeout: return .orange
        case .failed: return .red
        case .info: return .secondary
        }
    }

    private func fetchTaskResult(_ ticket: Int) {
        taskNotice = T("call.fetch_result")
        // 原生工具走 MCP 协议；直接调用方法名会被 JSON-RPC 层判为 unsupported。
        let args: [String: Any] = ["ticket": ticket, "offset": 0]
        client.call("tools/call", ["name": "aio_task_result", "arguments": args]) { resp in
            if let err = resp["error"] as? [String: Any],
               let message = err["message"] as? String {
                taskNotice = message
                return
            }
            guard let result = resp["result"] as? [String: Any],
                  let content = result["content"] as? [[String: Any]] else {
                taskNotice = T("call.result_not_ready", ticket)
                return
            }
            let text = content.compactMap { $0["text"] as? String }.joined(separator: "\n")
            let structured = result["structuredContent"] as? [String: Any]
            let isError = (result["isError"] as? Bool)
                ?? (structured?["ok"] as? Bool == false)
            if isError == true || text.isEmpty {
                taskNotice = text.isEmpty ? T("call.result_not_ready", ticket) : text
                return
            }
            copyText(text)
            taskNotice = T("call.result_copied", ticket)
        }
    }

    private func callRow(_ c: LogEvent, columns: CallColumns) -> some View {
        // 六列：工具 / 下游 / 结果 / 时间 / 上游 / 耗时。
        let isSelected = selectedCallId == c.id
        return HStack(spacing: columns.spacing) {
            Text(c.tool ?? c.event)
                .font(.system(size: 11, weight: .bold, design: .monospaced))
                .lineLimit(1).truncationMode(.middle)
                .frame(width: columns.tool, alignment: .leading)
            Text(clientLabel(c.clientName))
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .lineLimit(1).truncationMode(.middle)
                .frame(width: columns.client, alignment: .leading)
            if callState(c) == .timeout, let ticket = c.ticket {
                Button { fetchTaskResult(ticket) } label: {
                    Text(T("call.fetch_result"))
                        .font(.system(size: 10, weight: .semibold))
                        .lineLimit(1).minimumScaleFactor(0.7)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.orange)
                .frame(width: columns.result, alignment: .center)
                .help(T("call.fetch_result_help", ticket))
            } else {
                Text(callStateText(c))
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(callStateColor(c))
                    .lineLimit(1).minimumScaleFactor(0.8)
                    .frame(width: columns.result, alignment: .center)
            }
            Text(clockText(c.epoch))
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .frame(width: columns.time, alignment: .center)
            Text(c.upstream ?? "native")
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .lineLimit(1).truncationMode(.middle)
                .frame(width: columns.upstream, alignment: .leading)
            Text(durationText(c.durationMs))
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .frame(width: columns.duration, alignment: .trailing)
        }
        .padding(.vertical, 3)
        .padding(.horizontal, columns.horizontalPadding)
        .background(isSelected ? Color.accentColor.opacity(0.16) : Color.clear,
                    in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        .contentShape(Rectangle())
        .onTapGesture { selectedCallId = c.id }
    }



    private func formattedIssue(_ e: LogEvent) -> String {
        var head = "[\(clockText(e.epoch))]"
        if let up = e.upstream { head += " \(up)" }
        if let tool = e.tool { head += " \(tool)" }
        head += " \(e.errorCode ?? e.event)"
        let body = e.issueText
        return body.isEmpty ? head : "\(head) · \(body)"
    }


    private func copyAllIssues() {
        let text = issues.map(formattedIssue).joined(separator: "\n")
        copyText(text)
    }

    private func emptyState(_ text: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "clock.arrow.circlepath").foregroundStyle(.tertiary)
            Text(text).font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .center)
        .padding(.vertical, 24)
    }
}

// MARK: - Detail

private final class PageIdentity {
    var upstreamName = ""
    var generation = UUID()
    func begin(_ name: String) {
        upstreamName = name
        generation = UUID()
    }
}

struct UpstreamDetail: View {
    @Environment(\.controlActiveState) private var controlActiveState
    let client: HubClient
    let up: UpstreamInfo
    let oauth: OAuthState?
    let tools: [ToolItem]
    let http: String?
    let logs: [LogEvent]
    let globalMax: Int?
    /// limit 模式下的并发上限保留位（D16）：由 ContentView 持有，跨详情页存活。
    @Binding var limitConcurrency: Int?
    let onChanged: () -> Void

    @State private var mode: String = "fifo"
    @State private var concurrency: String = "1"
    @State private var timeout: String = "60"
    @State private var priority: String = "100"
    // 上一次已知的服务端真值（用于判断本地输入框有没有被用户手动改过）。
    // 服务端值变化时，只有「本地值仍等于上一次服务端真值」的字段才跟随刷新，
    // 用户正在编辑的字段不会被服务端推送冲掉。
    @State private var lastServerQueue: ServerQueue = ServerQueue.unknown
    @State private var copied = ""
    @State private var hoveredTool: String?
    @State private var hoveredOAuth = false
    @State private var enabledOverrides: [String: Bool] = [:]
    @State private var limitOverrides: [String: Int] = [:]
    // 引用盒保存当前上游名。Swift 闭包捕获的是旧 struct 值，不能用 self.up.name 防串页。
    @State private var pageIdentity = PageIdentity()
    @State private var limitNote: [String: String] = [:]
    @State private var toolNote: [String: String] = [:]
    // 工具行点击只选中；描述固定显示原文前两行。
    @State private var pickerTool: String?
    @State private var selectedToolName: String?
    // 窗口是否在前台：失焦时选中行不留蓝底。
    @State private var windowActive = NSApplication.shared.isActive
    // 标题改名：draftName 为编辑缓冲，显示统一走 displayName；up.name 始终只用于路由。
    @State private var editingName = false
    @State private var draftName = ""
    @State private var displayNameOverride: String?
    @State private var nameMessage = ""
    @FocusState private var nameFocused: Bool
    // 开关乐观更新：点击先改本地显示，不等 2 秒刷新；失败回滚。
    @State private var enabledOverride: Bool?
    // 服务端拒绝启用时的说明（kill switch / 需要 OAuth）。
    @State private var enabledMessage: String = ""

    /// 服务端队列真值快照。
    /// 放在 struct 里而不是散落的 @State：onChange 需要一个 Equatable 的单一比较对象，
    /// 且必须用 onChange 传入的 new 值驱动刷新（不依赖闭包里读到的 up），
    /// 这样无论 SwiftUI 如何重算视图，刷新用的都是本次变化后的服务端真值。
    ///
    /// 2026-12-04 D17（独立复核订正）：此前本处注释写「onChange 闭包捕获上一轮 self、
    /// 闭包里读到的 up 是旧值」。独立复核用无窗口 SwiftUI 探针实测认为该前提在本机不成立
    /// （探针读到的闭包内值为新值）。实现仍按 new 值驱动（结果正确且不依赖该前提），
    /// 但注释不再断言未经证实的 SwiftUI 行为，避免后续按错误前提改动已正确的代码。
    private struct ServerQueue: Equatable {
        var name: String
        var mode: String
        var maxConcurrency: Int
        var timeout: Double
        var priority: Int

        static let unknown = ServerQueue(name: "", mode: "", maxConcurrency: 0,
                                        timeout: 0, priority: 0)

        /// 与本地输入框一致的显示形态（off 模式下并发显示破折号）。
        var displayConcurrency: String { mode == "off" ? "—" : String(maxConcurrency) }
        var displayTimeout: String { String(Int(timeout)) }
        var displayPriority: String { String(max(1, min(1000, priority))) }
    }

    /// 可写回的队列字段集合：用于「只提交用户本次真正改过的字段」（D14）。
    private enum QueueField: Hashable {
        case concurrency, timeout, priority
    }

    private var displayName: String { displayNameOverride ?? up.displayLabel }
    private var enabledNow: Bool { enabledOverride ?? up.enabled }

    /// 当前从服务端读到的队列真值。
    private var serverQueue: ServerQueue {
        ServerQueue(name: up.name, mode: up.mode, maxConcurrency: up.max_concurrency,
                    timeout: up.timeout_sec, priority: up.priority)
    }


    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // 返回键/Home 键由 ContentView 全局工具栏提供（固定位置），此处不再自定义。
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        Color.clear.frame(height: 1).id("detail-top")
                        header
                        liveStats
                        controls
                        toolsCard
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.bottom, 24)
                }
                .scrollIndicators(.hidden)
                .onChange(of: up.name) { _, _ in
                    proxy.scrollTo("detail-top", anchor: .top)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            windowActive = true
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in
            windowActive = false
        }
        .onAppear {
            pageIdentity.begin(up.name)
            sync(serverQueue)
        }
        .onChange(of: up.name) { _, newName in
            pageIdentity.begin(newName)
            sync(serverQueue)
            editingName = false
            nameFocused = false
            displayNameOverride = nil
            nameMessage = ""
            enabledOverride = nil
            enabledOverrides.removeAll()
            limitOverrides.removeAll()
            limitNote.removeAll()
            toolNote.removeAll()
            pickerTool = nil
            selectedToolName = nil
        }
        .onChange(of: up.displayLabel) { _, new in
            if new == displayNameOverride { displayNameOverride = nil }
        }
        .onChange(of: up.enabled) { _, new in
            if new == enabledOverride { enabledOverride = nil }
        }
        // 服务端队列真值变化（任意一项）时跟随刷新本地输入框。
        // 用 onChange 传入的 new 快照驱动，不依赖闭包里读到的 up。
        .onChange(of: serverQueue) { _, newQueue in
            // 上游模式/并发上限改变后，旧的工具 effective 数字可能已失效；以服务端最新目录为准。
            if newQueue.mode != lastServerQueue.mode
               || newQueue.maxConcurrency != lastServerQueue.maxConcurrency {
                limitOverrides.removeAll()
            }
            syncQueueFieldsFromServer(newQueue)
        }
        .onChange(of: globalMax) { _, _ in
            limitOverrides.removeAll()
        }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 16) {
            // 与主界面 header 标题左缘对齐：主界面 logo 区实际视觉宽约 22pt（非 42）。
            Color.clear.frame(width: 22)
            // 标题 + 状态胶囊 + 授权状态同一左组；状态文字真正居中、字号放大。
            HStack(spacing: 10) {
                if editingName {
                    TextField("", text: $draftName)
                        .font(.system(size: 26, weight: .semibold))
                        .textFieldStyle(.plain)
                        .frame(minWidth: 80, maxWidth: 260)
                        .focused($nameFocused)
                    Button { commitName() } label: {
                        Image(systemName: "checkmark")
                            .font(.system(size: 12, weight: .bold))
                            .frame(width: 26, height: 26)
                    }
                    .buttonStyle(.glassProminent)
                    .accessibilityLabel(Text(T("detail.rename_save")))
                    Button { cancelNameEdit() } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 11, weight: .semibold))
                            .frame(width: 26, height: 26)
                    }
                    .buttonStyle(.glass)
                    .accessibilityLabel(Text(T("cancel")))
                } else {
                    Button {
                        beginNameEdit()
                    } label: {
                        Text(displayName)
                            .font(.system(size: 26, weight: .semibold))
                            .foregroundStyle(.primary)
                    }
                    .buttonStyle(.plain)
                    .help(T("detail.rename_help"))
                }
                Text(state.label)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(state.color)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 10).padding(.vertical, 4)
                    .frame(minHeight: 24, alignment: .center)
                    .background(Color.primary.opacity(0.07), in: .capsule)
                // 授权状态挪到状态胶囊右边同组；与状态徽章同字体/字号/字重/内距/高度。
                if let oauth {
                    if oauth.state == "authorized" {
                        // 已授权：默认绿色状态；hover 时变红显示 Revoke，点击即撤销。
                        Button {
                            client.call("admin/oauth_revoke", ["provider": oauth.provider]) { _ in onChanged() }
                        } label: {
                            Text(hoveredOAuth ? T("oauth.revoke") : label(oauth.state))
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(hoveredOAuth ? Color.red : Color.green)
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 10).padding(.vertical, 4)
                                .frame(minHeight: 24, alignment: .center)
                                .background(Color.primary.opacity(0.07), in: .capsule)
                                .animation(.easeInOut(duration: 0.15), value: hoveredOAuth)
                        }
                        .buttonStyle(.plain)
                        .onHover { hoveredOAuth = $0 }
                    } else {
                        // 未授权/将过期/需重授权：只显示授权按钮，点了才授权。
                        Button(T("oauth.begin")) {
                            client.call("admin/oauth_begin", ["provider": oauth.provider]) { resp in
                                if let r = resp["result"] as? [String: Any],
                                   let u = r["authorize_url"] as? String,
                                   let url = URL(string: u) {
                                    NSWorkspace.shared.open(url)
                                }
                            }
                        }
                        .buttonStyle(.glassProminent)
                    }
                }
                if !nameMessage.isEmpty {
                    Text(nameMessage)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.orange)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 10).padding(.vertical, 4)
                        .frame(minHeight: 24, alignment: .center)
                        .background(Color.primary.opacity(0.07), in: .capsule)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            // 服务端拒绝启用的原因（kill switch / 需要 OAuth）就地显示，
            // 避免开关显示「开」而服务端实际「关」且用户看不到原因。
            if !enabledMessage.isEmpty {
                Text(enabledMessage)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.orange)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 4)
            }
            // 右侧：仅启用总开关（Copy summary 按钮已移除），严格贴右、右边距 14pt 不变。
            Toggle(T("enable"), isOn: Binding(
                get: { enabledNow },
                set: { v in
                    enabledOverride = v
                    let targetUpstream = up.name
                    let identity = pageIdentity
                    let requestGeneration = identity.generation
                    client.call("admin/set_enabled", ["upstream": targetUpstream, "enabled": v]) { resp in
                        guard identity.generation == requestGeneration else { return }
                        if resp["error"] != nil {
                            self.enabledOverride = !v
                            return
                        }
                        // 服务端的「拒绝启用」走 result 而非 JSON-RPC error：
                        // kill switch 开启返回 {enabled:false, kill_switch:true, message:…}，
                        // 需要 OAuth 返回 {enabled:false, auth_required:true, authorize_url:…, message:…}。
                        // 这两条路径若按「成功」处理，enabledOverride 会永远留在 true，
                        // 开关长期显示「开」而服务端实际「关」。故按服务端真值回滚并展示 message。
                        if let result = resp["result"] as? [String: Any] {
                            let serverEnabled = result["enabled"] as? Bool
                            let refused = (result["kill_switch"] as? Bool == true)
                                || (result["auth_required"] as? Bool == true)
                                || (serverEnabled == false && v)
                            if refused {
                                self.enabledOverride = serverEnabled ?? !v
                                if let msg = result["message"] as? String, !msg.isEmpty {
                                    self.enabledMessage = msg
                                }
                                return
                            }
                        }
                        self.onChanged()
                    }
                }))
            .toggleStyle(.switch)
            .labelsHidden()
            .tint(Brand.blue)
            // 与工具行开关同一内缩量：两者都往卡片内侧收 8pt，而不是贴边。
            .padding(.trailing, 8)
        }
        .padding(14)
        .frame(maxWidth: .infinity, minHeight: 60, alignment: .leading)
        .glassCard(Radii.card)
    }

    private func cancelNameEdit() {
        draftName = displayName
        editingName = false
        nameFocused = false
        nameMessage = ""
    }

    // MARK: 标题改名

    private func beginNameEdit() {
        draftName = displayName
        nameMessage = ""
        editingName = true
        DispatchQueue.main.async { nameFocused = true }
    }

    private func commitName() {
        guard editingName else { return }
        editingName = false
        nameFocused = false
        let value = draftName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else {
            draftName = displayName
            nameMessage = T("detail.rename_empty")
            return
        }
        guard value != displayName else { return }
        let targetUpstream = up.name
        let identity = pageIdentity
        let requestGeneration = identity.generation
        client.call("admin/set_display_name",
                    ["upstream": targetUpstream, "display_name": value]) { resp in
            guard identity.generation == requestGeneration else { return }
            if resp["error"] != nil {
                self.renameFailed()
                return
            }
            guard let r = resp["result"] as? [String: Any],
                  let saved = r["display_name"] as? String, !saved.isEmpty else {
                self.renameFailed()
                return
            }
            self.displayNameOverride = saved
            self.nameMessage = ""
            self.onChanged()
        }
    }

    private func renameFailed() {
        draftName = displayName
        nameMessage = T("detail.rename_failed")
    }

    private var liveStats: some View {
        HStack(spacing: 12) {
            statTile("\(up.qlen)", T("stat.queue"), "hourglass", .orange)
            statTile("\(up.active)", T("stat.running"), "bolt.fill", .green)
            statTile("\(upIssues.count)", T("stat.issues"), "exclamationmark.triangle.fill", .red)
        }
        .frame(maxWidth: .infinity)
    }

    /// 与首页统计卡同一版式（共用 StatTileContent）：数值居中左半、图标+标签居中右半，无描述行。
    private func statTile(_ value: String, _ label: String,
                          _ icon: String, _ tint: Color) -> some View {
        StatTileContent(value: value, label: label, icon: icon, tint: tint)
            .background(Color.primary.opacity(0.06),
                        in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }


    private var controls: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(T("policy.title")).font(.system(size: 15, weight: .semibold))

            // 一行四控件：四个控件本身保持固有宽度，窗口变宽时增加的是控件之间的间距，
            // 不再把剩余宽度灌进 off/fifo/limit 分段（避免三段被拉长、文字松散）。
            // 最小窗口 1100 下：3×158 + 分段 226 + 3×12 最小间距 = 736，不换行不裁切。
            HStack(spacing: 0) {
                GlassNumberField(label: T("policy.concurrency_label"), text: $concurrency,
                                 minValue: 1, maxValue: max(1, globalMax ?? 8),
                                 enabled: mode == "limit",
                                 onCommit: { self.commitConcurrency() })
                    .frame(width: 158, height: 46)
                Spacer(minLength: 12)
                GlassNumberField(label: T("policy.timeout"), text: $timeout,
                                 minValue: 1, maxValue: 3600, unit: "s",
                                 onCommit: { self.applyQueue(changed: [.timeout]) })
                    .frame(width: 158, height: 46)
                Spacer(minLength: 12)
                GlassNumberField(label: T("policy.priority"), text: $priority,
                                 minValue: 1, maxValue: 1000,
                                 onCommit: { self.applyQueue(changed: [.priority]) })
                    .frame(width: 158, height: 46)
                Spacer(minLength: 12)
                GlassSegmented(labels: [T("policy.off"), T("policy.fifo"), T("policy.limit")],
                               tags: ["off", "fifo", "limit"], selection: $mode,
                               onCommit: { applyQueue(mode: $0) })
                    .frame(width: 226, height: 46)
            }
            .font(.callout)
            .frame(maxWidth: .infinity, alignment: .leading)

            // HTTP 关闭时不再保留 Divider + 空 HStack（原造成卡片底部大块留白）。
            if let http {
                Divider().opacity(0.3)
                HStack(spacing: 10) {
                    Button {
                        copy(http, tag: "http")
                    } label: {
                        Label(T("copy.http"), systemImage: "link")
                    }
                    .buttonStyle(.glass)
                    Button {
                        client.call("admin/http_token_copy") { resp in
                            if let r = resp["result"] as? [String: Any],
                               let t = r["token"] as? String {
                                copy(t, tag: "token", silent: true)
                            }
                        }
                    } label: {
                        Label(T("copy.token"), systemImage: "key")
                    }
                    .buttonStyle(.glass)
                    Spacer()
                    Text(copied).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassCard(Radii.card)
    }

    /// 队列设置即时生效：模式切换 / 数字完成按钮 / 上下箭头后自动写回，无需 Apply 按钮。
    ///
    /// 并发上限的「用户设定值」与「服务端当前值」必须分开保存：
    /// 服务端只有一个存放位 up.max_concurrency，admin/set_queue 在 mode≠limit 时
    /// 会把它强制写成 1/0 并落盘。若这里直接把本地文本框（已被 sync() 刷成服务端当前值）
    /// 发回，limit→fifo→limit 往返一次就会把用户设定的上限永久改写成 1。
    /// 因此 limit 模式下单独记住 limitConcurrency，切回 limit 时发送该保留值。
    ///
    /// 注意：保留位只能在「用户真的在并发输入框里改了值」时更新（见 commitConcurrency），
    /// 不能在 applyQueue 里用文本框值推断 —— sync() 也会把服务端当前值写进同一个文本框，
    /// 两者无法区分，那样切回 limit 时保留位会被文本框里的 1 覆盖，修复等于无效。
    /// - Parameters:
    ///   - overrideMode: 分段控件切换时传入的新模式；数字控件提交时传 nil（用当前 mode）。
    ///   - changed: 本次提交实际改动的字段集合。
    ///     只提交用户真正改过的字段 —— 服务端 set_queue 对未出现的键保持原值，
    ///     这样别的字段即使在本轮轮询（2s）之后被外部改动，也不会被旧值覆盖回去
    ///     （D14：原先一律发全量四字段，存在把服务端外部改动覆盖掉的窗口）。
    private func applyQueue(mode overrideMode: String? = nil,
                             changed: Set<QueueField> = []) {
        let identity = pageIdentity
        let requestGeneration = identity.generation
        let nextMode = overrideMode ?? mode
        let requestedConcurrency = nextMode == "off" ? 0
            : nextMode == "fifo" ? 1
            : (limitConcurrency ?? Int(concurrency) ?? max(1, up.max_concurrency))
        // 只带用户本次真正改过的字段；mode 与 max_concurrency 始终带。
        //
        // max_concurrency 必须始终带：服务端 admin/set_queue 在 limit 模式下
        // 对缺席的 max_concurrency 会直接写成默认值 2（server.py:2731-2733），
        // 只在用户改并发时才带的话，改 timeout 会把用户设定的 limit 上限冲成 2。
        // 这里带的是保留位 limitConcurrency（用户设定的值），与 D2 语义一致。
        //
        // timeout_sec / priority 才按「用户本次真正改过」条件发送：
        // 服务端对缺席的键保持原值，这样未被改动的字段即使在本轮轮询（2s）之后
        // 被外部改动，也不会被 GUI 的旧值覆盖回去（D14）。
        var q: [String: Any] = ["mode": nextMode, "max_concurrency": requestedConcurrency]
        if changed.contains(.timeout) {
            q["timeout_sec"] = Double(timeout) ?? 60
        }
        if changed.contains(.priority) {
            q["priority"] = Int(priority) ?? up.priority
        }
        client.call("admin/set_queue", ["upstream": up.name, "queue": q]) { response in
            if identity.generation == requestGeneration,
               let result = response["result"] as? [String: Any],
               let queue = result["queue"] as? [String: Any] {
                self.mode = queue["mode"] as? String ?? nextMode
                // 只刷新本次真正提交的字段：ack 里带的是服务端全量真值，
                // 若无条件覆盖并发输入框，用户未提交的其它字段编辑会被静默丢弃（D15）。
                if let conc = queue["max_concurrency"] as? Int {
                    self.concurrency = self.mode == "off" ? "—" : String(conc)
                    // 服务端确认的 limit 值存回保留位（切回 limit 时按它发回）。
                    if self.mode == "limit" { self.limitConcurrency = conc }
                }
                if changed.contains(.timeout), let timeout = queue["timeout_sec"] as? Double {
                    self.timeout = String(Int(timeout))
                }
                if changed.contains(.priority), let priority = queue["priority"] as? Int {
                    self.priority = String(priority)
                }
                // 写回后的服务端真值即基线：本地值与它一致，
                // 后续服务端再变化时才会被判定为「用户没改过」并跟随刷新。
                // 用服务端确认值而非 up（此刻 up 的轮询快照可能仍是旧值）。
                self.lastServerQueue = ServerQueue(
                    name: self.up.name, mode: self.mode,
                    maxConcurrency: (queue["max_concurrency"] as? Int) ?? self.up.max_concurrency,
                    timeout: (queue["timeout_sec"] as? Double) ?? self.up.timeout_sec,
                    priority: (queue["priority"] as? Int) ?? self.up.priority)
            } else if identity.generation == requestGeneration {
                // 写回失败（Hub 重启 / 上游改名 / 方法改名）：分段控件已先本地改值，
                // 必须回滚到服务端真值，否则与顶部状态徽标长期矛盾。
                //
                // 2026-12-04 D13：四项必须全部回滚，并同步基线。
                // 原实现只回滚 mode/concurrency，却把基线的 timeout/priority 写成服务端值，
                // 而本地这两项仍是用户未提交值 → 两者不再相等，
                // 该字段被永久钉住、不再跟随服务端变化；
                // 且下一次写回会把本地旧值发回服务端，覆盖服务端真实改动
                // （这正是 D12 要消灭的症状在失败路径上的残留）。
                //
                // 2026-12-04 D20：回滚基准改用 lastServerQueue，不再用 self.up。
                // self.up 是请求发出那一刻捕获的旧快照，而 HubClient 响应超时 15s、
                // 上游轮询 2s —— 请求与失败回调之间必有更新的轮询落地。
                // 用旧快照回滚会把界面钉在过期值上，且此后没有新的 onChange 触发自愈。
                // lastServerQueue 恒为最近一次观测到的服务端真值，是正确的回滚基准。
                let serverTruth = ServerQueue(
                    name: self.up.name, mode: self.lastServerQueue.mode,
                    maxConcurrency: self.lastServerQueue.maxConcurrency,
                    timeout: self.lastServerQueue.timeout,
                    priority: self.lastServerQueue.priority)
                self.mode = serverTruth.mode
                self.concurrency = serverTruth.displayConcurrency
                self.timeout = serverTruth.displayTimeout
                self.priority = serverTruth.displayPriority
                //
                // 2026-12-04 D19：保留位必须一并回滚。
                // commitConcurrency() 在提交前已把用户输入写进 limitConcurrency；
                // 若失败时不回滚，被服务端拒绝的值会留在保留位里，
                // 而后续任意一次写回都恒带 max_concurrency=保留位（D14 起该字段恒发），
                // 于是「被拒绝的值」被静默推给服务端。
                if serverTruth.mode == "limit" {
                    self.limitConcurrency = serverTruth.maxConcurrency
                }
                // 基线与回滚后的本地值保持一致：本地值 == 基线，
                // 后续服务端再变化时才会被判定为「用户没改过」并跟随刷新。
                self.lastServerQueue = serverTruth
            }
            onChanged()
        }
    }


    private var toolsCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(T("tools.title")).font(.system(size: 15, weight: .semibold))
                Spacer()
            }
            LazyVStack(spacing: 10) {
                ForEach(tools) { t in
                    toolRow(t)
                }
            }
        }
        // 水平内距 14 与头部卡一致：行右末开关与总开关同一 x（右缘 14pt）。
        .padding(.vertical, 20)
        .padding(.horizontal, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        // 超长列表卡不用背景模糊：几千点高的 glass 会让滚动每帧重算，改轻量填充。
        .softTile(Radii.card)
    }

    private func toolRow(_ t: ToolItem) -> some View {
        let enabled = enabledOverrides[t.name] ?? t.isEnabled
        let cap = max(1, min(up.mode == "off" ? (globalMax ?? 8) : up.max_concurrency,
                             globalMax ?? 8))
        let configuredLimit = limitOverrides[t.name] ?? t.configuredLimit
        // 按钮显示“实际生效值”，不是用户写入的配置值。配置为 0 时继承上游；
        // 配置为正数但高于 cap 时，服务端同样会钳到 cap。
        let limit: Int
        if let configuredLimit, configuredLimit > 0 {
            limit = min(configuredLimit, cap)
        } else {
            limit = t.effectiveLimit ?? toolLimit(t.name)
        }
        let hovered = hoveredTool == t.name
        let isSelected = selectedToolName == t.name
        // 窗口或列表不在焦点时，选中行退回中性灰，不留常驻蓝底。
        let selectedActive = isSelected && windowActive
        return VStack(alignment: .leading, spacing: 8) {
            // 第一行：工具名 + Limit + 开关。工具名通常很短，右侧留白正好放控件；
            // 描述移到第二行并占满整行宽度，不再被控件挤到截断。
            HStack(alignment: .center, spacing: 12) {
                Text(t.displayName).font(.system(size: 13, weight: .bold, design: .monospaced))
                    .lineLimit(1).truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.leading, 12)
                    .contentShape(Rectangle())
                // 并发控件：标签在外、数字胶囊为下拉锚点；与开关拉开 16pt。
                HStack(spacing: 8) {
                    Text(T("tools.limit_label"))
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary)
                    Button { pickerTool = t.name } label: {
                        HStack(spacing: 3) {
                            Text(configuredLimit == 0
                                 ? T("tools.inherit_value", limit) : "\(limit)")
                                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                .monospacedDigit()
                            Image(systemName: "chevron.down")
                                .font(.system(size: 7, weight: .bold))
                        }
                        // 非常驻蓝底：只有选择器弹出（正在交互）时才用蓝底白字。
                        .foregroundStyle(pickerTool == t.name ? Color.white : Color.primary)
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(pickerTool == t.name
                                    ? (controlActiveState == .key ? Brand.blue : Color.gray.opacity(0.55))
                                    : Color.primary.opacity(0.08), in: Capsule())
                        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.08),
                                                        lineWidth: 0.5))
                    }
                    .buttonStyle(.plain)
                    .help(configuredLimit == 0
                          ? T("tools.inherit_help", limit)
                          : (configuredLimit ?? limit) > limit
                            ? T("tools.clamped_help", configuredLimit ?? limit, limit) : "")
                    .popover(isPresented: Binding(
                        get: { pickerTool == t.name },
                        set: { if !$0 { pickerTool = nil } }), arrowEdge: .bottom) {
                        ToolLimitPicker(cap: cap,
                                        current: min(max(0, configuredLimit ?? 0), cap),
                                        effective: limit) { n in
                            setToolLimit(t.name, n)
                            pickerTool = nil
                        }
                    }
                }
                .fixedSize(horizontal: true, vertical: false)

                // 启用开关统一行右末列：与头部总开关同列；与 Limit 拉开间距。
                // 2026-12-04：开关必须写回后端（admin/set_tool_enabled），
                // 否则只在本地集合里改，服务端 tool_switches.disabled 恒为空，
                // IDE 侧工具实际从未被关闭。
                Toggle("", isOn: Binding(
                    get: { enabled },
                    set: { v in
                        enabledOverrides[t.name] = v
                        let identity = pageIdentity
                        let requestGeneration = identity.generation
                        client.call("admin/set_tool_enabled",
                                    ["tool": t.name, "enabled": v]) { resp in
                            guard identity.generation == requestGeneration else { return }
                            if let err = resp["error"] as? [String: Any] {
                                enabledOverrides[t.name] = !v
                                toolNote[t.name] = (err["message"] as? String)
                                    ?? T("tools.switch_failed")
                            } else {
                                enabledOverrides[t.name] = nil
                                toolNote[t.name] = nil
                                onChanged()
                            }
                        }
                    }))
                .toggleStyle(.switch)
                .labelsHidden()
                .tint(Brand.blue)
                .padding(.trailing, 8)
                .help(T("tools.switch_help"))
            }
            // 第二行只显示工具原始描述，不提供重复展开页。
            HStack(alignment: .top, spacing: 8) {
                if !t.flatDescription.isEmpty {
                    Text(t.flatDescription)
                        .font(.caption).foregroundStyle(.secondary)
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                } else {
                    Spacer(minLength: 0)
                }
            }
            .padding(.leading, 12)
            if let note = limitNote[t.name] {
                Text(note)
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .padding(.leading, 12)
            }
            if let note = toolNote[t.name] {
                Text(note)
                    .font(.caption2)
                    .foregroundStyle(.red)
                    .padding(.leading, 12)
            }
        }
        .padding(.vertical, 12)
        // 左右内距由 toolsCard 统一提供（14），行内不再叠加，保证开关与头部卡右缘同列。
        // 蓝底只在窗口聚焦且该行被鼠标选中时出现；失焦或仅悬停时是中性灰。
        .background(selectedActive ? Color.accentColor.opacity(0.05)
                    : Color.primary.opacity(hovered ? 0.075 : 0.04),
                    in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(selectedActive ? Color.accentColor.opacity(0.18)
                              : Color.primary.opacity(0.07), lineWidth: 0.5)
        )
        .contentShape(Rectangle())
        .onTapGesture {
            selectedToolName = selectedToolName == t.name ? nil : t.name
        }
        .onHover { hoveredTool = $0 ? t.name : nil }
        .id(t.name)
    }

    private func setToolLimit(_ tool: String, _ wanted: Int) {
        let cap = max(1, min(up.mode == "off" ? (globalMax ?? 8) : up.max_concurrency,
                             globalMax ?? 8))
        // 0 是服务端的合法配置值：继承上游。只有正数才需要夹到 [1, cap]。
        let value = wanted == 0 ? 0 : min(max(1, wanted), cap)
        limitOverrides[tool] = value
        limitNote[tool] = wanted > cap
            ? T("tools.clamped", max(1, value), cap)
            : T("tools.saved_preview")
        let identity = pageIdentity
        let requestGeneration = identity.generation
        client.call("admin/set_tool_limit",
                    ["tool": tool, "max_concurrency": value]) { resp in
                        guard identity.generation == requestGeneration else { return }
                        if let err = resp["error"] as? [String: Any] {
                            limitOverrides[tool] = nil
                            toolNote[tool] = (err["message"] as? String)
                                ?? T("tools.limit_failed")
                        } else if let info = resp["result"] as? [String: Any] {
                            // 请求成功即结束乐观显示；后续以 admin/tools 快照为唯一真值。
                            // 不在这里保留 configured/effective，否则外部后续变更会被旧值挡住。
                            limitOverrides[tool] = nil
                            limitNote[tool] = (info["message"] as? String)
                                ?? T("tools.saved_preview")
                            toolNote[tool] = nil
                            onChanged()
                        }
                    }
    }




    private var normName: String { normUpstream(up.name) }

    /// 今日异常（本地日历日），用于异常卡。
    private var upIssues: [LogEvent] {
        return Array(logs.filter {
            guard $0.isIssue, isToday($0) else { return false }
            if normUpstream($0.upstream ?? "") == normName { return true }
            if let msg = $0.msg {
                return msg.contains(up.name) || (up.raw_name.map { msg.contains($0) } ?? false)
            }
            return false
        }.reversed())
    }

    private var state: UpstreamState {
        if !up.enabled { return .off }
        // 失败判定用与侧栏健康点一致的「近 30 分钟」窗口（Health.recentWindow）；
        // 原实现用「今天」口径的 upIssues，只要今天出现过一次错误就整日常亮红字，
        // 与同一时刻侧栏显示的绿色健康点矛盾，用户无法判断此刻是否真的故障。
        if !up.ready { return .failed }
        if recentUpIssues.contains(where: Health.isError) { return .failed }
        if up.qlen > 0 || up.active > 0 { return .busy }
        return .idle
    }

    /// 近 30 分钟内该上游的异常（与 Health.recentWindow 同口径）。
    private var recentUpIssues: [LogEvent] {
        let cutoff = Date().timeIntervalSince1970 - Health.recentWindow
        return logs.filter { e in
            guard e.isIssue, e.epoch > cutoff else { return false }
            if normUpstream(e.upstream ?? "") == normName { return true }
            if let msg = e.msg {
                return msg.contains(up.name) || (up.raw_name.map { msg.contains($0) } ?? false)
            }
            return false
        }
    }

    private func toolLimit(_ tool: String) -> Int {
        logs.last(where: { $0.tool == tool && $0.toolLimit != nil })?.toolLimit
            ?? up.max_concurrency
    }




    private func label(_ s: String) -> String {
        switch s {
        case "authorized": return T("oauth.authorized")
        case "expiring": return T("oauth.expiring")
        case "needs_reauth": return T("oauth.needs_reauth")
        default: return T("oauth.none")
        }
    }


    /// 进入/切换上游：强制用服务端真值刷新全部队列字段。
    private func sync(_ q: ServerQueue) {
        mode = q.mode
        // off=不限上游并发，fifo=1，limit=用户设定；只有 off 显示破折号。
        concurrency = q.displayConcurrency
        // limit 模式下的并发上限是「用户设定值」：服务端只在 limit 模式下才保留它，
        // 切到 fifo/off 后会被强制写成 1/0，所以保留位只在服务端仍处于 limit 时才刷新。
        // 若在 fifo/off 状态下也刷新，切到 fifo 后服务端把值写成 1，保留位就会退化成 1，
        // 切回 limit 时又会把用户设定的上限改掉。
        if q.mode == "limit" { limitConcurrency = q.maxConcurrency }
        timeout = q.displayTimeout
        // 2026-12-04：priority 量纲与服务端一致（越小越先执行）。
        // 原实现把服务端 10~100 夹到 1~7 再回写，覆写了服务端真实优先级
        // （现网 60→7 / 70→5 / 40→7 / 10→7 即由此产生，调度顺序与配置意图相反）。
        // 允许 1~1000 覆盖既有 10~100，同时兼容历史的 1~7 取值。
        priority = q.displayPriority
        // 记下本次服务端真值，供后续「服务端变化时是否跟随刷新」做比对。
        lastServerQueue = q
    }

    /// 服务端队列值变化后，把本地输入框跟随刷新。
    /// 只有「本地值仍等于上一次已知的服务端真值」（= 用户没手动改过）的字段才跟随，
    /// 用户正在编辑的字段原样保留，避免把输入内容冲掉。
    /// limitConcurrency 保留位只在服务端仍处于 limit 模式时刷新（不破坏 D2 修复）。
    /// 必须传入 onChange 给出的 new 快照，不依赖闭包里读到的 up。
    private func syncQueueFieldsFromServer(_ q: ServerQueue) {
        if mode == lastServerQueue.mode { mode = q.mode }
        if concurrency == lastServerQueue.displayConcurrency { concurrency = q.displayConcurrency }
        if timeout == lastServerQueue.displayTimeout { timeout = q.displayTimeout }
        if priority == lastServerQueue.displayPriority { priority = q.displayPriority }
        // 保留位只在服务端仍处于 limit 时刷新；fifo/off 下服务端把 max 强制写成 1/0，
        // 此时刷新保留位会把用户设定的上限退化成 1（D2 修复的禁区）。
        if q.mode == "limit" { limitConcurrency = q.maxConcurrency }
        lastServerQueue = q
    }

    /// 并发输入框提交：这是「用户真的改了上限」的唯一点，
    /// 在这里更新保留位 limitConcurrency，然后再写回服务端。
    private func commitConcurrency() {
        if let typed = Int(concurrency), typed >= 1 { limitConcurrency = typed }
        applyQueue(changed: [.concurrency])
    }

    private func copy(_ value: String, tag: String, silent: Bool = false) {
        copyText(value)
        copied = silent ? T("copy.token_done") : T("copy.tag", tag)
    }
}

// MARK: - Logs（全宽页面，与主窗口同安全区；搜索/行号/跟随/单条复制）

struct LogPage: View {
    @Environment(\.controlActiveState) private var controlActiveState
    @State private var lines: [String] = []
    @State private var query = ""
    @State private var selIndex: Int? = nil
    // 每行对应的日志真实序号（取自日志自带的 seq 字段），与 lines 一一对应。
    @State private var lineNumbers: [Int] = []
    @State private var loadGeneration = 0
    @State private var logTimer: Timer?
    @State private var atLogBottom = true
    @FocusState private var searchFocus: Bool

    /// 过滤后保留真实行号（取自日志 seq 字段），行号列显示该序号。
    private var filtered: [(idx: Int, no: Int, line: String)] {
        lines.enumerated()
            .filter { query.isEmpty || $0.element.localizedCaseInsensitiveContains(query) }
            .map { pair in
                let idx = pair.offset
                return (idx: idx,
                        no: idx < lineNumbers.count ? lineNumbers[idx] : (idx + 1),
                        line: pair.element)
            }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text(T("logs.title")).font(.system(size: 15, weight: .semibold))
                Spacer()
                Text(T("logs.count", filtered.count))
                    .font(.caption2).foregroundStyle(.secondary)
                Button { load() } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Color.white)
                        .frame(width: 16, height: 16)
                        .frame(width: 28, height: 28)
                        .background(controlActiveState == .key ? Brand.blue : Color.gray.opacity(0.55), in: .circle)
                }
                .buttonStyle(.plain)
                .help(T("refresh"))
            }
            // 点击整个搜索胶囊都聚焦输入框。
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12)).foregroundStyle(.secondary)
                TextField(T("logs.search_placeholder"), text: $query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                    .focused($searchFocus)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .onTapGesture { searchFocus = true }
                if !query.isEmpty {
                    Button { query = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 12)).foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 30)
            .frame(maxWidth: 420, alignment: .leading)
            .background(Color.primary.opacity(0.07), in: .capsule)
            .contentShape(Capsule())
            .onTapGesture { searchFocus = true }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        // 选中态按日志真实序号（seq）标识，而不是窗口内下标：
                        // 下标在 2 秒刷新后会随窗口滑动而指向另一条内容，高亮会漂移。
                        ForEach(filtered, id: \.no) { item in
                            HStack(spacing: 8) {
                                Text("\(item.no)")
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(.tertiary)
                                    .frame(width: 40, alignment: .trailing)
                                Text(item.line)
                                    .font(.system(size: 11, design: .monospaced))
                                    .lineLimit(1).truncationMode(.tail)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .contentShape(Rectangle())
                            }
                            .padding(.vertical, 2).padding(.horizontal, 6)
                            .background(selIndex == item.no ? Color.accentColor.opacity(0.16) : Color.clear,
                                        in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                            .contentShape(Rectangle())
                            .onTapGesture(count: 2) { copyText(item.line) }
                            .onTapGesture { selIndex = item.no }
                            .id(item.no)
                        }
                        Color.clear.frame(height: 1).id("log-bottom")
                    }
                    .padding(.bottom, 8)
                }
                .scrollIndicators(.hidden)
                .softTile(14)
                .onAppear { proxy.scrollTo("log-bottom", anchor: .bottom) }
                .onScrollGeometryChange(for: Bool.self) { geometry in
                    let visibleBottom = geometry.contentOffset.y + geometry.containerSize.height
                    return visibleBottom >= geometry.contentSize.height - 32
                } action: { _, atBottom in
                    atLogBottom = atBottom
                }
                .onChange(of: lineNumbers.last) { _, _ in
                    // 尾部窗口固定 300 行，达到上限后 count 不再变化；必须看最新 seq。
                    // 用户上滚查看旧日志时暂停强制跟随，回到底部后恢复。
                    if atLogBottom { proxy.scrollTo("log-bottom", anchor: .bottom) }
                }
                .onChange(of: query) { _, _ in
                    atLogBottom = true
                    proxy.scrollTo("log-bottom", anchor: .bottom)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear {
            load()
            logTimer?.invalidate()
            logTimer = Timer(timeInterval: 2, repeats: true) { _ in load() }
            if let logTimer { RunLoop.main.add(logTimer, forMode: .common) }
        }
        .onDisappear {
            logTimer?.invalidate()
            logTimer = nil
        }
    }

    private func load() {
        loadGeneration += 1
        let requestGeneration = loadGeneration
        DispatchQueue.global(qos: .utility).async {
            let raw = LogTail.readRawLines(maxLines: 300)
            // 行号列显示日志文件的真实行号，而不是「尾部 300 行窗口内」的序号：
            // 原实现恒显示 1...300，日志增长后同一行号指向不同内容，
            // 且 selIndex 用窗口内下标作标识，2 秒刷新后高亮会跳到另一条上。
            // 真实行号直接取日志自带的 seq 字段（每行都有，ref 同源），
            // 不扫描整份文件数行数 —— 日志可达数十 MB，全量扫描是性能回归。
            let numbered = raw.enumerated().map { off, line in
                (no: LogTail.seqOf(line) ?? (off + 1), line: line)
            }
            DispatchQueue.main.async {
                guard requestGeneration == loadGeneration else { return }
                lines = numbered.map { $0.line }
                lineNumbers = numbered.map { $0.no }
            }
        }
    }
}

// MARK: - AIO MCP mark

/// Vector twin of artwork/app-icon/AIOMCP-AIO.icon:
/// 实心 A（三角孔与横杠）+ 右侧斜 I + 蓝色正圆 O。几何坐标与 SVG 同源。
struct AIOMMark: View {
    var size: CGFloat = 24

    var body: some View {
        ZStack {
            Circle()
                .stroke(Brand.blue, lineWidth: size * 56 / 1024)
                .frame(width: size * 810 / 1024, height: size * 810 / 1024)
            AIOMarkI().fill(Brand.blue)
            AIOMarkA().fill(Color.primary, style: FillStyle(eoFill: true))
        }
        .frame(width: size, height: size)
        .accessibilityLabel("AIO MCP")
    }
}

private struct AIOMarkA: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        p.move(to: markPoint(258, 75, in: rect))
        p.addLine(to: markPoint(360, 75, in: rect))
        p.addLine(to: markPoint(544, 538, in: rect))
        p.addLine(to: markPoint(443, 538, in: rect))
        p.addLine(to: markPoint(410, 432, in: rect))
        p.addLine(to: markPoint(209, 432, in: rect))
        p.addLine(to: markPoint(174, 538, in: rect))
        p.addLine(to: markPoint(73, 538, in: rect))
        p.closeSubpath()
        p.move(to: markPoint(309, 190, in: rect))
        p.addLine(to: markPoint(246, 357, in: rect))
        p.addLine(to: markPoint(372, 357, in: rect))
        p.closeSubpath()
        return p.applying(CGAffineTransform(scaleX: 0.9483, y: 0.9483))
            .applying(CGAffineTransform(translationX: 130.77, y: 200.88))
            .applying(CGAffineTransform(scaleX: rect.width / 1024,
                                        y: rect.height / 1024))
            .applying(CGAffineTransform(translationX: rect.minX, y: rect.minY))
    }
}

private struct AIOMarkI: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        p.move(to: markPoint(456, 75, in: rect))
        p.addLine(to: markPoint(547, 75, in: rect))
        p.addLine(to: markPoint(732, 538, in: rect))
        p.addLine(to: markPoint(633, 538, in: rect))
        p.closeSubpath()
        return p.applying(CGAffineTransform(scaleX: 0.9483, y: 0.9483))
            .applying(CGAffineTransform(translationX: 130.77, y: 200.88))
            .applying(CGAffineTransform(scaleX: rect.width / 1024,
                                        y: rect.height / 1024))
            .applying(CGAffineTransform(translationX: rect.minX, y: rect.minY))
    }
}

private func markPoint(_ x: CGFloat, _ y: CGFloat, in rect: CGRect) -> CGPoint {
    CGPoint(x: x, y: y)
}

// MARK: - Add MCP (copyable setup guide)

private enum SetupGuide {
    static let markdown = #"""
# aio-mcp 接入教程（Claude / WorkBuddy）

把本机 aio-mcp 中枢接入 IDE/agent，一次配置即可调用全部 127 个工具。

## 给 agent 的添加指令（首次使用时照此执行）

当用户说「添加 aio-mcp」时，你（agent）按以下步骤操作，不要问用户要参数：
1. 确认本机中枢已启动：`ls ~/.config/aisandbox/aio-mcp/server.sock` 存在即已启动；不存在则 `launchctl kickstart -k gui/$(id -u)/com.aisandbox.aio-mcp`。
2. 识别当前 IDE：读你所在客户端的配置文件路径（见下方白名单对应项）。
3. 合并写入配置：读取该配置 JSON，在 `mcpServers` 下新增 `aio-mcp` 条目（`command` 用 python3、`args` 用 shim.py 绝对路径），**保留原有其它 mcpServers 条目**，写回。
4. 提示用户重启 IDE 或重新加载 MCP；重启后用 `tools/list` 验证工具数约 127。
5. 不要打印 token / 密钥明文；不要直接改 upstreams.json。

## 〇、IDE 白名单（已验证可接入）
- WorkBuddy / CodeBuddy（腾讯）— `~/.workbuddy/mcp.json`
- Trae CN / Trae（字节）— 项目 `.mcp.json` 或全局配置
- Claude Code — 项目 `.mcp.json` / `~/.claude.json`
- Cursor / VS Code / Windsurf — 各自 mcp.json
- Qoder / Qoder CN（阿里）— 各自 mcp.json
- KimiCU / Kimi — 各自 mcp.json

白名单 IDE 在「下游 IDE」栏显示真实 logo：在线彩色、离线灰。其它兼容 MCP stdio 的客户端也可接入，只是图标用通用符号。

## 一、Claude Code 添加方式

在项目根目录建 `.mcp.json`（或写入 `~/.claude.json`）：

{
  "mcpServers": {
    "aio-mcp": {
      "command": "python3",
      "args": ["~/.config/aisandbox/aio-mcp/shim.py"]
    }
  }
}

验证：重启 Claude Code，运行 /mcp 应看到 aio-mcp 已连接、工具约 127 个。

## 二、WorkBuddy 添加方式

`~/.workbuddy/mcp.json` 合并进 mcpServers.aio-mcp 同一段（不要覆盖其它条目）。

## 三、Skill 示例（存为 ~/.claude/skills/aio-mcp-router/SKILL.md）

---
name: aio-mcp-router
description: 通过 aio-mcp 调用本机上游工具、查日志与排队。当用户要操作桌面/GitHub/浏览器/全盘搜索或查 MCP 状态时使用。
---

# AIO MCP 路由 skill

## 能力
- 工具目录：aio_tools（127 个）
- 状态：admin/status（pid / 上游 ready / 工具数）
- 日志：admin/logs；排队：aio_queue_stats / aio_task_status

## 使用约定
1. 先 admin/status 确认目标上游 ready=true。
2. 调用工具带 origin=llm。
3. 长耗时工具返回 ticket，用 aio_task_status(ticket) 取结果。
4. 失败看返回的 _meta.aio（status/error_code/ref），按 ref 查日志。
5. 全盘搜索中文 query 传 mac_params: {"interpret_query": true}。

## 禁忌
- 不打印 token / 密钥明文。
- 不直接改 upstreams.json，配置走 admin 接口。

## 四、导入后验证清单（agent 照此执行）
1. tools/list → 确认工具总数约 127，缺项说明 shim 路径错或 hub 未启动。
2. admin/status → 确认 connected=true、ready 的上游数 ≥ 5；若为 0 检查 hub 进程。
3. 冒烟调用：utilities_current_date({}) → 返回当前日期即链路通；若 isError=true 看 _meta.aio.error_code。
4. 上游联通：github_list_repos / desktop_commander_get_config(origin=llm) 各调一次，确认非鉴权错误。
5.  checks 全绿后把上面 skill 存到 skills 目录，下次会话自动生效。

## 五、常用工具速查
- 运行状态：admin/status
- 桌面管家：desktop_commander_*
- GitHub：github_*
- 浏览器：kimi_cu_js
- 全盘搜索：everything_search_search
- 排队：aio_queue_stats / aio_task_status(ticket=...)

---
生成：aio-mcp 管理端「添加 MCP」内置教程，可直接复制全文。
"""#
}

private struct AddMCPSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(T("addsheet.title")).font(.title3.weight(.semibold))
                Spacer()
                Button { copyText(SetupGuide.markdown); copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { copied = false }
                } label: {
                    Label(copied ? T("copied") : T("copy.fulltext"),
                          systemImage: copied ? "checkmark" : "doc.on.doc")
                }
                .buttonStyle(.glassProminent)
                Button { dismiss() } label: {
                    Image(systemName: "xmark").font(.system(size: 12, weight: .semibold))
                }
                .buttonStyle(.glass)
            }
            ScrollView {
                Text(SetupGuide.markdown)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(.primary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
            .background(Color.primary.opacity(0.06),
                        in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .padding(20)
        .frame(width: 720, height: 560)
    }
}

// MARK: - Liquid glass segmented slider（模式选择）

private struct GlassSegmented: View {
    let labels: [String]
    let tags: [String]
    @Binding var selection: String
    var onCommit: ((String) -> Void)? = nil
    // 窗口失焦时选中块跟随系统变灰，不再保持品牌蓝。
    @Environment(\.controlActiveState) private var activeState

    var body: some View {
        GeometryReader { geo in
            let n = max(1, labels.count)
            let segW = geo.size.width / CGFloat(n)
            let idx = max(0, tags.firstIndex(of: selection) ?? 0)
            let inset: CGFloat = 4   // 滑块四周等距内缩（上下左右同值）
            ZStack(alignment: .leading) {
                // 轨道：与同排数字框同一套 liquid glass——胶囊造型、同高 46、系统玻璃描边/高光；
                // 不再叠自加灰填充与 0.5 描边（那正是与数字框不一致、显灰的根源）。
                Capsule(style: .continuous)
                    .fill(Color.primary.opacity(0.07))
                // 滑块：实心品牌蓝胶囊 + 深字高对比；偏移 = 段宽×序号 + 内缩，
                // 三段等宽，左右上下内距恒等、圆角随轨道，切换精确对齐无贴边。
                Capsule(style: .continuous)
                    .fill(activeState == .key ? Brand.blue : Color.gray.opacity(0.55))
                    .overlay(
                        Capsule(style: .continuous)
                            .strokeBorder(Color.white.opacity(0.25), lineWidth: 0.5)
                    )
                    .frame(width: segW - inset * 2, height: geo.size.height - inset * 2)
                    .offset(x: CGFloat(idx) * segW + inset)
                    .animation(.spring(response: 0.3, dampingFraction: 0.82), value: selection)
                HStack(spacing: 0) {
                    ForEach(Array(zip(tags, labels)), id: \.0) { tag, label in
                        Button {
                            selection = tag
                            onCommit?(tag)
                        } label: {
                            Text(label)
                                // 三段同字重：选中只换颜色，不换字重，切换不抖。
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(selection == tag ? Color.white : Color.primary.opacity(0.9))
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                // 与轨道同高、垂直居中；胶囊与轨道同心，文字水平/垂直中心一致。
                .frame(height: geo.size.height)
            }
        }
        .frame(height: 46)
    }
}

// MARK: - Glass number field（标签：数值 + 上下箭头 + 点击数字输入）

/// 数字玻璃控件：点完成按钮或失焦保存；数字槽固定宽（等宽数字右对齐），
/// 编辑态与非编辑态同槽同宽，输入 1/2/3 位数布局不抖动；单位（如 s）在槽外固定宽不影响对齐。
private struct GlassNumberField: View {
    let label: String
    @Binding var text: String
    let minValue: Int
    let maxValue: Int
    var helpText: String? = nil
    var unit: String? = nil
    var enabled: Bool = true
    var onCommit: (() -> Void)? = nil
    @State private var editing = false
    @State private var draft = ""
    @State private var selection: TextSelection? = nil
    @FocusState private var focused: Bool

    private var intValue: Int { Int(text) ?? minValue }

    var body: some View {
        HStack(spacing: 6) {
            Text(label + T("label_colon"))
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)
                .lineLimit(1).minimumScaleFactor(0.7)
            Group {
                if editing {
                    TextField("", text: $text, selection: $selection)
                        .textFieldStyle(.plain)
                        .font(.system(size: 13, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .multilineTextAlignment(.trailing)
                        .foregroundStyle(Color.primary)
                        .focused($focused)
                } else {
                    Text(text)
                        .font(.system(size: 13, weight: .semibold, design: .rounded))
                        .foregroundStyle(Color.primary)
                        .monospacedDigit()
                }
            }
            // 固定数字槽：三位数（含 3600 四位）+ 光标不挤不裁；两态同宽同位置。
            // 点击热区覆盖整个 40×20 槽，而不是只包住数字字形。
            .frame(width: 40, height: 20, alignment: .trailing)
            .contentShape(Rectangle())
            .onTapGesture { if enabled && !editing { beginEdit() } }
            if let unit {
                Text(unit)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 8, alignment: .leading)
            }
            if enabled {
                if editing {
                    Button { commit() } label: {
                        Image(systemName: "checkmark").font(.system(size: 11, weight: .bold))
                            .frame(width: 20, height: 30)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Brand.blue)
                    .accessibilityLabel(Text(T("detail.number_save")))
                } else {
                    VStack(spacing: 2) {
                        Button { step(1) } label: {
                            Image(systemName: "chevron.up").font(.system(size: 11, weight: .bold))
                                .frame(width: 20, height: 14)
                                .contentShape(Rectangle())
                        }
                        Button { step(-1) } label: {
                            Image(systemName: "chevron.down").font(.system(size: 11, weight: .bold))
                                .frame(width: 20, height: 14)
                                .contentShape(Rectangle())
                        }
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                }
            } else {
                // 保留数字槽右侧宽度，避免模式切换时后续控件左右跳动。
                Color.clear.frame(width: 20, height: 30)
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 46)
        // 未编辑时是中性玻璃，不常驻蓝底；只有进入数字编辑才泛蓝提示焦点。
        .background(editing ? Brand.blue.opacity(0.16) : Color.primary.opacity(0.07),
                    in: .capsule)
        .overlay(Capsule().strokeBorder(editing ? Brand.blue.opacity(0.55)
                                                : Color.primary.opacity(0.10),
                                        lineWidth: 0.5))
        .help(helpText ?? "")
        .opacity(enabled ? 1 : 0.45)
        .allowsHitTesting(enabled)
        // 点击其他区域导致输入框失焦时提交保存。
        .onChange(of: focused) { _, f in
            if !f && editing { commit() }
        }
    }

    private func beginEdit() {
        draft = text
        editing = true
        let full = text
        // 等 TextField 进入层级后再夺焦并全选：编辑态高亮选中、输入即替换。
        DispatchQueue.main.async {
            focused = true
            selection = TextSelection(range: full.startIndex..<full.endIndex)
        }
    }

    private func step(_ delta: Int) {
        let v = max(minValue, min(maxValue, intValue + delta))
        guard v != intValue else { return }
        text = String(v)
        onCommit?()
    }

    private func commit() {
        guard editing else { return }
        let oldText = draft
        guard let parsed = Int(text.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            text = oldText
            editing = false
            selection = nil
            return
        }
        let v = max(minValue, min(maxValue, parsed))
        text = String(v)
        editing = false
        selection = nil
        let oldValue = Int(oldText.trimmingCharacters(in: .whitespacesAndNewlines))
        if oldValue != v { onCommit?() }
    }
}


// MARK: - 工具并发下拉（锚点=数字；选中项蓝底白字）

private struct ToolLimitPicker: View {
    @Environment(\.controlActiveState) private var controlActiveState
    let cap: Int
    /// 服务端配置值：0＝继承上游；1...cap＝单独限制。
    let current: Int
    /// 实际上限，用于在“继承”项右侧显示当前生效数字。
    let effective: Int
    let pick: (Int) -> Void

    private var values: [Int] { [0] + Array(1...max(1, cap)) }

    var body: some View {
        ScrollView {
            VStack(spacing: 2) {
                ForEach(values, id: \.self) { n in
                    Button { pick(n) } label: {
                        HStack(spacing: 4) {
                            Text(n == 0 ? T("tools.inherit") : "\(n)")
                                .font(.system(size: 12, weight: .medium, design: n == 0 ? .default : .monospaced))
                            if n == 0 {
                                Spacer(minLength: 2)
                                Text("\(effective)")
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(current == 0 ? Color.white.opacity(0.8) : Color.secondary)
                            }
                        }
                        .monospacedDigit()
                        .foregroundStyle(n == current ? Color.white : Color.primary)
                        .frame(maxWidth: .infinity, minHeight: 24)
                        .padding(.horizontal, 6)
                        .background(n == current
                                    ? (controlActiveState == .key ? Brand.blue : Color.gray.opacity(0.55))
                                    : Color.clear,
                                    in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("limit-\(n)")
                }
            }
            .padding(6)
        }
        .frame(width: 112)
        .frame(maxHeight: 260)
    }
}

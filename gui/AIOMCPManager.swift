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
    let transport: String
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

struct HubStatus: Decodable {
    let pid: Int
    let socket: String
    let http: String?
    let upstreams: [UpstreamInfo]
    let oauth: [String: OAuthState]
    let tools_total: Int
    let server_version: String?
    let global_max_concurrency: Int?
    let macos: String?
}

struct ToolItem: Decodable, Identifiable {
    let name: String
    let description: String
    var id: String { name }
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
        self.durationMs = (o["duration_ms"] as? NSNumber)?.doubleValue
        self.errorCode = o["error_code"] as? String
        self.error = o["error"] as? String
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
        // - __qa_* 工具名与 admin/* 被误当 tools/call 调用，属测试探针，非业务故障；
        // - MUTEX_BUSY / mutex_busy 是互斥调度的预期保护（拒后重试即可），不是缺陷。
        if let t = tool, t.hasPrefix("__qa_") || t.hasPrefix("admin/") { return false }
        if errorCode == "MUTEX_BUSY" || reason == "mutex_busy" { return false }
        if level == "warn" || level == "error" { return true }
        if event == "call_reject" || event == "queue_error" { return true }
        if event == "tool_call" { return ok == false || status == "error" }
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

/// 同心圆角：以窗口半径为基准，逐层减去内边距；过小则退成直角。
enum Radii {
    static let window: CGFloat = 26
    static let gutter: CGFloat = 8
    static let card: CGFloat = window - gutter          // 18
    static let cardInset: CGFloat = 12
    static let tile: CGFloat = max(6, card - cardInset) // 6
    static let row: CGFloat = 6
}

/// 侧栏横向网格（x 相对侧栏列左边缘，单位 pt）。
/// 标题行与上游行共用同一文字左边缘；图标中心落在「侧栏左边缘 → 文字左边缘」的中点。
private enum SidebarGrid {
    static let outerInset: CGFloat = 12                 // sidebar VStack .padding(12)
    static let rowInset: CGFloat = 8                    // 行内容相对内容区左边缘
    static let dotSlot: CGFloat = 16                    // 绿点槽（居中放 8pt 点）
    static let iconSlot: CGFloat = 40                   // 图标槽（放大一倍：32pt 图标）
    static let textGap: CGFloat = 8                     // 图标槽→文字固定间距
    /// 标题文字左边缘 = rowInset + dotSlot + iconSlot + textGap（与上游行严格一致）。
    static let textLeft: CGFloat = rowInset + dotSlot + iconSlot + textGap
    static let capsuleLeft: CGFloat = outerInset + rowInset
    /// 兼容旧引用。
    static let iconSlotInset: CGFloat = rowInset
    static let iconSlotLeft: CGFloat = rowInset + dotSlot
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
    var raised: Bool
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        // 纯 liquid glass：不用蓝色 tint（只用蓝色字体），不叠加自定义 shadow。
        content
            .glassEffect(.regular, in: shape)
            .clipShape(shape)
    }
}

private extension View {
    func softTile(_ radius: CGFloat) -> some View {
        modifier(SoftTileModifier(radius: radius))
    }
    func glassCard(_ radius: CGFloat, raised: Bool = false) -> some View {
        modifier(GlassCardModifier(radius: radius, raised: raised))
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
        if e.event == "tool_call" { return e.ok == false || e.status == "error" }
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
        let queued = status.upstreams.reduce(0) { $0 + $1.qlen }
        let running = status.upstreams.reduce(0) { $0 + $1.active }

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
        let consecutive = errorLogs.count >= 3
        if consecutive {
            red.append(T("health.reason.consecutive", errorLogs.count))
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

/// 已知 IDE 清单（Windows 任务栏风格图标墙）：显示名 + 用于 ideSymbol 匹配的关键字。
/// 图标墙只显示本机真实安装的 IDE（有真实 logo PNG）；未装的不显示占位图标。
let knownIDEs: [(label: String, key: String)] = [
    ("Trae", "trae"), ("WorkBuddy", "workbuddy"), ("Qoder", "qoder"), ("KimiCU", "kimi"),
]

/// IDE 图标库：有本机真实 logo PNG 用 PNG；其余用官方 SF Symbol 语义图标。
func ideIconSymbol(_ key: String) -> String {
    switch key {
    case "trae", "traecn": return "chevron.left.forwardslash.chevron.right"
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
    case "qoder": return .indigo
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

/// 按客户端自报名匹配已知 IDE key；未知返回 nil。
func ideKey(_ clientName: String) -> String? {
    let n = clientName.lowercased()
    return knownIDEs.first { n.contains($0.key) }?.key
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

/// 下游 IDE 图标：本机真实 logo PNG（在线原色 / 离线灰度），无 PNG 的 IDE 回退 SF Symbol。
/// 悬停显示「名称 · online/offline」。
private struct IDEIcon: View {
    let key: String
    let label: String
    let online: Bool

    private static let imgs: [String: NSImage?] = [
        "trae": loadPNG("ide-trae"), "workbuddy": loadPNG("ide-workbuddy"),
        "kimi": loadPNG("ide-kimi"), "qoder": loadPNG("ide-qoder"),
    ]
    private static func loadPNG(_ resource: String) -> NSImage? {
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

    var body: some View {
        Group {
            if let image = Self.imgs[key] ?? nil {
                Image(nsImage: image)
                    .resizable().aspectRatio(contentMode: .fit)
                    .frame(width: 22, height: 22)
                    .grayscale(online ? 0 : 1)
                    .opacity(online ? 1 : 0.45)
            } else {
                Image(systemName: ideIconSymbol(key))
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(online ? ideTint(key) : Color.secondary.opacity(0.45))
                    .frame(width: 22, height: 22)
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
    case "title_refresh": return "checklist"
    case "kimi_cu_browser": return "globe"
    default: return nil
    }
}

/// 侧栏上游图标：KimiCU / GitHub 用 PNG（bundle Resources → 开发期绝对路径 → SF Symbol）；
/// 其余上游走既有 SF Symbol 映射，无匹配回退 AIOMMark。
/// 本机 bundle 里的 kimicu-logo.png 是蓝色显示器图标，与白色三角 logo 不符，不再使用。
private struct UpstreamIcon: View {
    let name: String

    /// PNG 只加载一次，避免列表刷新时反复读盘；解码失败返回 nil 由调用方回退。
    /// 顺序：bundle（Contents/Resources 根目录，兼容旧 subdirectory 写法）→ 开发绝对路径。
    private static func loadPNG(_ resource: String) -> NSImage? {
        let candidates = [
            Bundle.main.url(forResource: resource, withExtension: "png"),
            Bundle.main.url(forResource: resource, withExtension: "png",
                            subdirectory: "Resources"),
            URL(fileURLWithPath: "/Users/pcrzot/Projects/aio-mcp-server/gui/Resources/\(resource).png"),
        ]
        for url in candidates.compactMap({ $0 }) {
            if let image = NSImage(contentsOf: url) { return image }
        }
        return nil
    }

    private static let kimiTriangle: NSImage? = loadPNG("kimicu-triangle")
    private static let githubMark: NSImage? = loadPNG("github-mark")
    private static let motrixIcon: NSImage? = loadPNG("motrix-icon")
    private static let desktopCommanderIcon: NSImage? = loadPNG("desktop-commander-icon")

    /// 官方 PNG 资源 → template 模式跟随主体色；缺失则回退 SF Symbol。
    private static func officialImage(for name: String) -> NSImage? {
        switch normUpstream(name) {
        case "kimi_cu_browser": return kimiTriangle
        case "github": return githubMark
        case "motrix": return motrixIcon
        case "desktop_commander": return desktopCommanderIcon
        default: return nil
        }
    }

    var body: some View {
        Group {
            if let image = Self.officialImage(for: name) {
                // 黑白剪影（GitHub / Kimi 白三角 / desktop-commander）走 template 跟随主体色；
                // 彩色官方标（Motrix 紫色）保留原色，避免被 template 抹成色块。
                if ["github", "kimi_cu_browser", "desktop_commander"].contains(normUpstream(name)) {
                    Image(nsImage: image)
                        .renderingMode(.template)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .foregroundStyle(Color.primary.opacity(0.8))
                } else {
                    Image(nsImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                }
            } else if let symbol = upstreamSymbol(name) {
                // 其余上游用 Apple SF Symbols（语义最接近的官方图标）。
                Image(systemName: symbol)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(Color.primary.opacity(0.8))
            } else {
                AIOMMark(size: 16)
            }
        }
        .frame(width: 16, height: 16)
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
            if self.fd >= 0 { close(self.fd) }
            let s = socket(AF_UNIX, SOCK_STREAM, 0)
            if s < 0 {
                DispatchQueue.main.async { self.lastError = T("hub.socket_failed") }
                return
            }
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
                DispatchQueue.main.async {
                    self.connected = false
                    self.lastError = T("hub.not_running")
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self.connect() }
                }
                return
            }
            self.fd = s
            DispatchQueue.main.async {
                self.connected = true
                self.lastError = nil
            }
            Thread.detachNewThread { [weak self] in self?.readLoop() }
        }
    }

    private func readLoop() {
        var buf = [UInt8](repeating: 0, count: 65536)
        while fd >= 0 {
            let n = read(fd, &buf, buf.count)
            if n <= 0 { break }
            buffer.append(contentsOf: buf[0..<n])
            drain()
        }
        let old = fd
        fd = -1
        if old >= 0 { close(old) }
        DispatchQueue.main.async {
            self.connected = false
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self.connect() }
        }
    }

    private func drain() {
        while let idx = buffer.firstIndex(of: 0x0A) {
            let line = buffer.subdata(in: buffer.startIndex..<idx)
            buffer.removeSubrange(buffer.startIndex...idx)
            guard !line.isEmpty,
                  let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any]
            else { continue }
            if let id = obj["id"] as? Int {
                lock.lock()
                let cb = pending.removeValue(forKey: id)
                lock.unlock()
                if let cb { DispatchQueue.main.async { cb(obj) } }
            }
        }
    }

    func call(_ method: String, _ params: [String: Any] = [:],
              completion: @escaping ([String: Any]) -> Void) {
        queue.async { [weak self] in
            guard let self else { return }
            if self.fd < 0 {
                DispatchQueue.main.async { completion(["error": ["message": T("hub.not_connected")]]) }
                return
            }
            let id = self.nextId
            self.nextId += 1
            let req: [String: Any] = ["jsonrpc": "2.0", "id": id,
                                      "method": method, "params": params]
            guard let data = try? JSONSerialization.data(withJSONObject: req) else {
                DispatchQueue.main.async {
                    completion(["error": ["message": T("hub.encode_failed")]])
                }
                return
            }
            var payload = data
            payload.append(0x0A)
            self.lock.lock()
            self.pending[id] = completion
            self.lock.unlock()
            payload.withUnsafeBytes { raw in
                _ = write(self.fd, raw.baseAddress, raw.count)
            }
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
    @StateObject private var client = HubClient()
    @StateObject private var i18n = LangState()
    @State private var status: HubStatus?
    @State private var groups: [String: [ToolItem]] = [:]
    @State private var selected: String? = HomeKey.id
    @State private var logs: [LogEvent] = []
    @State private var showLogs = false
    @State private var showAddMCP = false
    @State private var showDownstreamDock = false

    /// 按下游 IDE 聚合其调用过的上游。IDE 身份来自 MCP initialize 自报的 clientInfo.name
    /// （hub 已记为 client_name），声明式信任，只排除未声明身份的 unknown/空。
    private var downstreamByClient: [(client: String, upstreams: [String])] {
        var map: [String: Set<String>] = [:]
        for e in logs where e.event == "tool_call" {
            let client = e.clientName ?? ""
            guard !client.isEmpty, client != "unknown", client != "?" else { continue }
            // 真 IDE 自报带语义版本（如 Trae CN v3.2.1）；测试脚本都是 v=1/空，不算下游 IDE。
            let ver = e.clientVersion ?? ""
            guard ver.contains(".") else { continue }
            let up = normUpstream(e.upstream ?? "")
            if !up.isEmpty { map[client, default: []].insert(up) }
        }
        return map.map { (client: $0.key, upstreams: $0.value.sorted()) }
            .sorted { $0.client < $1.client }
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
        .containerBackground(.clear, for: .window)
        .background(.ultraThinMaterial)
        .frame(minWidth: 900, idealWidth: 1000, maxWidth: .infinity,
               minHeight: 720, idealHeight: 760, maxHeight: .infinity)
        .onAppear {
            selected = HomeKey.id
            refresh()
            refreshLogs()
        }
        // 苹果官方 Combine 定时刷新：Timer.publish + onReceive，随视图生命周期自动连接/断开。
        // 统计卡每秒刷新；日志体量大保持 2 秒，避免每秒拉 300 行。
        .onReceive(Timer.publish(every: 1, on: .main, in: .common).autoconnect()) { _ in
            refresh()
        }
        .onReceive(Timer.publish(every: 2, on: .main, in: .common).autoconnect()) { _ in
            refreshLogs()
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { showLogs = true } label: {
                    Image(systemName: "doc.text.magnifyingglass")
                }
                .help(T("logs"))
            }
        }
        .sheet(isPresented: $showLogs) { LogSheet(client: client) }
        .sheet(isPresented: $showAddMCP) { AddMCPSheet() }
    }

    /// 侧栏底部固定「下游 IDE」查看 tab：只显示自报身份且连接成功的下游，可展开查看其调用的上游。
    private var sidebarDownstreamDock: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button {
                withAnimation(.easeInOut(duration: 0.2)) { showDownstreamDock.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .rotationEffect(.degrees(showDownstreamDock ? 90 : 0))
                    Image(systemName: "desktopcomputer")
                        .font(.system(size: 12, weight: .medium))
                    Text(T("downstream.sidebar"))
                        .font(.system(size: 12, weight: .semibold))
                    Spacer(minLength: 0)
                    Text("\(downstreamByClient.count)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                .foregroundStyle(.primary)
                .padding(.horizontal, 10).padding(.vertical, 6)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if showDownstreamDock {
                // 所有已知 IDE 图标墙（Windows 任务栏风格）：在线彩色、离线灰。
                LazyVGrid(columns: Array(repeating: GridItem(.fixed(28), spacing: 6), count: 4),
                          spacing: 6) {
                    ForEach(knownIDEs, id: \.key) { ide in
                        let online = downstreamByClient.contains { ideKey($0.client) == ide.key }
                        IDEIcon(key: ide.key, label: ide.label, online: online)
                            .frame(width: 28, height: 28)
                    }
                }
                .padding(.leading, 20)
                if downstreamByClient.isEmpty {
                    Text(T("downstream.empty"))
                        .font(.caption2).foregroundStyle(.secondary)
                        .padding(.leading, 32)
                } else {
                    ForEach(downstreamByClient, id: \.client) { d in
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 5) {
                                Image(systemName: ideSymbol(d.client))
                                    .font(.system(size: 12))
                                    .foregroundStyle(ideKey(d.client).map { ideTint($0) } ?? Color.secondary)
                                Text(d.client)
                                    .font(.system(size: 11, weight: .semibold))
                                Spacer(minLength: 0)
                            }
                            .padding(.leading, 28)
                            ForEach(d.upstreams, id: \.self) { upName in
                                Button {
                                    selected = upName
                                } label: {
                                    HStack(spacing: 4) {
                                        Image(systemName: "arrow.turn.down.right")
                                            .font(.system(size: 9)).foregroundStyle(.secondary)
                                        Text(status?.upstreams.first {
                                            normUpstream($0.name) == upName
                                        }?.displayLabel ?? upName)
                                            .font(.system(size: 10))
                                            .foregroundStyle(.secondary).lineLimit(1)
                                        Spacer(minLength: 0)
                                    }
                                    .padding(.leading, 44)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
            }
        }
        .padding(.vertical, 2)
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                selected = HomeKey.id
            } label: {
                HStack(alignment: .center, spacing: 8) {
                    Circle()
                        .fill(health.color)
                        .frame(width: 8, height: 8)
                        .frame(width: 12, height: 12)
                    AIOMMark(size: 24)
                        .frame(width: 24)
                    Text("AIO MCP Manager")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(selected == HomeKey.id ? Color.primary : Color.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        // 内容左缘 20 + 圆点 12 + 间距 8 + AIO 标 24 + 间距 8 + 本内距 8 = 80。
                        .padding(.leading, 8)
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
                            HStack(spacing: 4) {
                                Image(systemName: "plus.circle.fill")
                                    .font(.system(size: 12, weight: .bold))
                                Text("添加")
                                    .font(.system(size: 12, weight: .semibold))
                            }
                            .foregroundStyle(Color.white)
                            .padding(.horizontal, 10).padding(.vertical, 5)
                            .glassEffect(.regular.tint(Color.accentColor), in: .capsule)
                        }
                        .buttonStyle(.plain)
                        .help("添加 MCP")
                    }
                    .padding(.leading, 8).padding(.trailing, 8)
                    .padding(.top, 6)
                    ForEach(status?.upstreams ?? []) { up in
                        sidebarUpstreamRow(up)
                    }
                }
            }
            .scrollIndicators(.hidden)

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
        .background(Color.clear)
        .navigationSplitViewColumnWidth(min: 240, ideal: 240, max: 240)
    }

    private var health: HubHealth {
        Health.evaluate(status: status, logs: logs)
    }

    @ViewBuilder
    private var detail: some View {
        // 用官方 NavigationStack + navigationDestination push 详情页，让系统生成原生返回键。
        NavigationStack {
            HomeDashboard(status: status, health: health, logs: logs,
                          connected: client.connected, lastError: client.lastError,
                          onRefresh: refresh,
                          onSelectUpstream: { selected = $0 })
                .padding(12)
                .navigationDestination(isPresented: Binding(
                    get: { selected != HomeKey.id && selected != nil },
                    set: { if !$0 { selected = HomeKey.id } }
                )) {
                    if let name = selected,
                       let up = status?.upstreams.first(where: { $0.name == name }) {
                        UpstreamDetail(client: client, up: up, oauth: status?.oauth[name],
                                       tools: groups[name] ?? [], socket: status?.socket ?? "",
                                       http: status?.http, logs: logs,
                                       globalMax: status?.global_max_concurrency,
                                       onBack: { selected = HomeKey.id }, onChanged: refresh)
                            .padding(12)
                            .navigationBarBackButtonHidden(true)
                    }
                }
        }
    }

    private func sidebarUpstreamRow(_ up: UpstreamInfo) -> some View {
        let isSelected = selected == up.name
        let shape = RoundedRectangle(cornerRadius: Radii.window - 8, style: .continuous)
        return Button {
            selected = up.name
        } label: {
            HStack(alignment: .center, spacing: 0) {
                // 严格三槽对齐：绿点槽 16 → 图标槽 40 → 间距 8 → 文字；全部同一中心线。
                Circle()
                    .fill(up.enabled ? (up.ready ? Color.green : Color.orange) : Color.gray)
                    .frame(width: 8, height: 8)
                    .frame(width: SidebarGrid.dotSlot, alignment: .center)
                UpstreamIcon(name: up.name)
                    .frame(width: 32, height: 32)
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
                    shape.glassEffect(.regular, in: shape)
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
    }

    private func sideTag(_ s: String, width: CGFloat) -> some View {
        Text(s)
            .font(.system(size: 9))
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .frame(width: width, height: 16)
            .glassEffect(.regular, in: Capsule())
    }

    private func langButton(_ l: AppLang) -> some View {
        Button {
            i18n.lang = l
        } label: {
            HStack(spacing: 5) {
                if i18n.lang == l {
                    Image(systemName: "checkmark")
                        .font(.system(size: 12, weight: .bold))
                }
                Text(l == .zh ? T("lang.zh") : T("lang.en"))
                    .font(.system(size: 14, weight: .medium))
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            .glassEffect(.regular, in: .rect(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        .help(T("language"))
    }

    private func refresh() {
        client.call("admin/status") { resp in
            guard let result = resp["result"] as? [String: Any],
                  let data = try? JSONSerialization.data(withJSONObject: result),
                  let decoded = try? JSONDecoder().decode(HubStatus.self, from: data)
            else { return }
            status = decoded
        }
        client.call("admin/tools") { resp in
            guard let result = resp["result"] as? [String: Any],
                  let raw = result["groups"] as? [String: [[String: Any]]]
            else { return }
            var out: [String: [ToolItem]] = [:]
            for (k, arr) in raw {
                out[k] = arr.compactMap { d in
                    guard let n = d["name"] as? String else { return nil }
                    return ToolItem(name: n, description: d["description"] as? String ?? "")
                }
            }
            groups = out
        }
    }

    private func refreshLogs() {
        DispatchQueue.global(qos: .utility).async {
            let parsed = LogTail.read()
            DispatchQueue.main.async {
                if parsed.count != logs.count || parsed.last?.id != logs.last?.id {
                    logs = parsed
                }
            }
        }
    }
}

enum HomeKey {
    static let id = "__home__"
}

// MARK: - Home dashboard

struct HomeDashboard: View {
    let status: HubStatus?
    let health: HubHealth
    let logs: [LogEvent]
    let connected: Bool
    let lastError: String?
    let onRefresh: () -> Void
    let onSelectUpstream: (String) -> Void

    @State private var copiedId: String?
    @State private var copiedAll = false
    @State private var issueLabelIsCopy = false   // 点异常卡：「异常」动画变「复制」
    // 日志浏览器筛选：结果 all/ok/failed、上游 all/内部名；窗口秒数（0=本次会话全部）。
    @State private var resultFilter = "all"
    @State private var upstreamFilter = "all"
    @State private var toolFilter = "all"       // 工具名筛选：all / 具体工具名
    @State private var slowFilter = "all"       // 耗时筛选：all / slow(>100ms) / fast(<=100ms)
    @State private var logWindow: Int = 1800
    // 调用表列宽（Finder 风格可拖拽）：结果 / 时间 / 上游 / 耗时 / 复制。
    @State private var colWidths: [CGFloat] = [44, 56, 140, 44, 14]
    @State private var colDragIndex: Int = -1
    @State private var colDragBase: CGFloat = 0

    private var filterActive: Bool {
        resultFilter != "all" || upstreamFilter != "all" || toolFilter != "all"
            || slowFilter != "all" || logWindow != 1800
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
    private var calls: [LogEvent] {
        let cutoff = logWindow > 0 ? Date().timeIntervalSince1970 - Double(logWindow) : 0
        return Array(logs.filter { e in
            guard e.epoch >= cutoff, belongsHere(e) else { return false }
            if upstreamFilter != "all"
                && normUpstream(e.upstream ?? "") != normUpstream(upstreamFilter) { return false }
            if toolFilter != "all" && (e.tool ?? e.event) != toolFilter { return false }
            if slowFilter == "slow" && (e.durationMs ?? 0) <= 100 { return false }
            if slowFilter == "fast" && (e.durationMs ?? 0) > 100 { return false }
            switch resultFilter {
            case "failed": return e.isIssue
            case "ok": return !e.isIssue
            default: return true
            }
        }.suffix(200).reversed())
    }
    private var issues: [LogEvent] {
        Array(logs.filter {
            $0.isIssue && $0.epoch > recentCutoff && belongsHere($0)
        }.suffix(50).reversed())
    }
    /// 近 30min 累计（不受筛选条影响）：排队入队次数 / 开始执行次数 / 成功率 / 异常数。
    private var windowLogs: [LogEvent] {
        logs.filter { $0.epoch > 0 && $0.epoch > recentCutoff && belongsHere($0) }
    }
    // 排队/执行数取服务端实时 qlen/active（不是日志累计入队次数，后者会显示已消化的历史排队）。
    private var queued: Int { status?.upstreams.reduce(0) { $0 + $1.qlen } ?? 0 }
    private var running: Int { status?.upstreams.reduce(0) { $0 + $1.active } ?? 0 }
    private var readyCount: Int {
        status?.upstreams.filter { $0.enabled && $0.ready }.count ?? 0
    }
    private var rate: String {
        // 成功率只统计真实业务工具调用：排除管理面 admin/* 与 QA 合成探测 __qa_*。
        // 这两类不是用户工具调用的成败，留在「最近调用」列表里但计入分母会误报 0%。
        let measured = windowLogs.filter { c in
            guard c.event == "tool_call", let tool = c.tool else { return false }
            if tool.hasPrefix("admin/") || tool.hasPrefix("__qa_") { return false }
            return true
        }
        guard !measured.isEmpty else { return "—" }
        let ok = measured.filter { $0.ok == true }.count
        return "\(Int((Double(ok) / Double(measured.count) * 100).rounded()))%"
    }
    private var lastEpoch: Double { logs.last?.epoch ?? 0 }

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
                AIOMMark(size: 32)
                Text("AIO MCP Manager")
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
            }
            .font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
            // 刷新按钮置于 header 最右侧。
            Button {
                onRefresh()
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 13, weight: .medium))
                    .frame(width: 28, height: 28)
                    .glassEffect(.regular, in: .capsule)
            }
            .buttonStyle(.plain)
            .help(T("refresh"))
        }
        .padding(14)
        .frame(maxWidth: .infinity, minHeight: 60, alignment: .leading)
        .glassCard(Radii.card, raised: true)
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
                    Text(issueLabelIsCopy ? "复制" : T("metric.issues"))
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
        // 数值居中于左半、图标+标签居中于右半。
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
                Text(title)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
            }
            .frame(maxWidth: .infinity, alignment: .center)
        }
        .frame(maxWidth: .infinity, minHeight: 74)
        .padding(.horizontal, 8)
        .glassCard(18)
    }

    private func upstreamCard(cols: Int) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(T("upstream.status")).font(.system(size: 15, weight: .semibold))
                Spacer()
                Text(T("upstream.ready_ratio", readyCount, status?.upstreams.count ?? 0))
                    .font(.caption).foregroundStyle(.secondary)
            }
            ScrollView {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12),
                                         count: cols),
                          spacing: 10) {
                    ForEach(status?.upstreams ?? []) { up in
                        upstreamTile(up)
                    }
                }
                .padding(.bottom, 4)
            }
            .frame(height: upstreamGridHeight(cols: cols))
            .scrollIndicators(.hidden)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassCard(Radii.card)
    }

    private func upstreamGridHeight(cols: Int) -> CGFloat {
        let count = status?.upstreams.count ?? 0
        let rows = max(1, Int(ceil(Double(count) / Double(max(1, cols)))))
        let cap: CGFloat = cols >= 4 ? 200 : (cols == 3 ? 240 : 140)
        return min(cap, CGFloat(rows) * 78)
    }

    private func upstreamTile(_ up: UpstreamInfo) -> some View {
        let state = upstreamState(up)
        return Button {
            onSelectUpstream(up.name)
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 7) {
                    Circle()
                        .fill(state.color)
                        .frame(width: 8, height: 8)
                    Text(up.displayLabel)
                        .font(.system(size: 12, weight: .medium))
                        .lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Text(state.label)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(state.color)
                }
                HStack(spacing: 8) {
                    countPill(T("upstream.queue", up.qlen),
                              tint: up.qlen > 0 ? .orange : .secondary)
                    countPill(T("upstream.active", up.active),
                              tint: up.active > 0 ? .green : .secondary)
                    Spacer()
                    Text(T("upstream.tools", up.tools))
                        .font(.caption2).foregroundStyle(.tertiary)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(T("upstream.help", up.displayLabel))
        .softTile(Radii.tile)
    }

    private func upstreamState(_ up: UpstreamInfo) -> UpstreamState {
        if !up.enabled { return .off }
        let now = Date().timeIntervalSince1970
        let mine = logs.filter {
            normUpstream($0.upstream ?? "") == normUpstream(up.name)
                && $0.epoch > 0 && now - $0.epoch <= Health.recentWindow
        }
        if !up.ready || mine.contains(where: Health.isError)
            || mine.contains(where: Health.isDown) {
            return .failed
        }
        if up.qlen > 0 || up.active > 0 { return .busy }
        return .idle
    }

    private func countPill(_ text: String, tint: Color) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .medium, design: .rounded))
            .foregroundStyle(tint)
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(Color.primary.opacity(0.05), in: Capsule())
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

    @ViewBuilder
    private func filterMenu<Content: View>(_ label: String, value: String,
                                          active: Bool,
                                          @ViewBuilder menu: () -> Content) -> some View {
        Menu {
            menu()
        } label: {
            HStack(spacing: 4) {
                Text(label)
                Text(value)
            }
            .font(.system(size: 12, weight: active ? .semibold : .medium))
            .foregroundStyle(Color.white)
            .padding(.horizontal, 11).padding(.vertical, 6)
            // 所有可点控件统一蓝玻璃 + 白字。
            .glassEffect(.regular.tint(Color.accentColor), in: .capsule)
        }
        .buttonStyle(.plain)
    }

    /// Finder 风格列宽拖拽手柄：竖线 + 左右拖拽改列宽。
    private func colHandle(_ index: Int) -> some View {
        Rectangle()
            .fill(Color.secondary.opacity(0.25))
            .frame(width: 1, height: 14)
            .padding(.horizontal, 2)
            .contentShape(Rectangle().inset(by: -3))
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { value in
                    if colDragIndex != index {
                        colDragIndex = index
                        colDragBase = colWidths[index]
                    }
                    colWidths[index] = min(max(28, colDragBase + value.translation.width), 300)
                }
                .onEnded { _ in colDragIndex = -1 })
            .help("拖拽调整列宽")
    }

    private var callsCard: some View {
        // 收紧标题→表头、表头→首行的空隙；字体与滚动逻辑保持不变。
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(T("calls.title"))
                    .font(.system(size: 15, weight: .semibold))
                Spacer()
                Text(T("calls.autofollow", calls.count))
                    .font(.caption2).foregroundStyle(.secondary)
                Button {
                    copyText(calls.map { formattedCall($0) }.joined(separator: "\n"))
                } label: {
                    Image(systemName: "doc.on.doc")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help(T("calls.copy_help"))
            }
            // 横向筛选条：最左「过滤条件」总入口（一键清空）+ 5 个维度，全部 liquid glass。
            HStack(spacing: 6) {
                // 纯标签（非按钮、非 glass），避免用户误以为可点；加冒号作分组提示。
                HStack(spacing: 4) {
                    Text(T("filter.conditions") + "：")
                }
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.secondary)
                .padding(.trailing, 4)
                filterMenu(T("filter.time"), value: logWindow == 0 ? T("filter.all") : T("filter.minutes", logWindow / 60),
                           active: logWindow != 1800) {
                    ForEach([300, 1800, 3600, 0], id: \.self) { sec in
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
                                    : (status?.upstreams.first { $0.name == upstreamFilter }?.displayLabel ?? upstreamFilter),
                           active: upstreamFilter != "all") {
                    menuItem(T("filter.all"), selected: upstreamFilter == "all") { upstreamFilter = "all" }
                    ForEach(status?.upstreams ?? []) { up in
                        menuItem(up.displayLabel, selected: upstreamFilter == up.name) { upstreamFilter = up.name }
                    }
                }
                filterMenu(T("filter.tool"), value: toolFilter == "all" ? T("filter.all") : toolFilter,
                           active: toolFilter != "all") {
                    menuItem(T("filter.all"), selected: toolFilter == "all") { toolFilter = "all" }
                    ForEach(Array(Set(calls.map { $0.tool ?? $0.event })).sorted(), id: \.self) { t in
                        menuItem(t, selected: toolFilter == t) { toolFilter = t }
                    }
                }
                filterMenu(T("filter.duration"), value: slowFilter == "all" ? T("filter.all")
                                    : (slowFilter == "slow" ? T("filter.slow") : T("filter.fast")),
                           active: slowFilter != "all") {
                    menuItem(T("filter.all"), selected: slowFilter == "all") { slowFilter = "all" }
                    menuItem(T("filter.slow"), selected: slowFilter == "slow") { slowFilter = "slow" }
                    menuItem(T("filter.fast"), selected: slowFilter == "fast") { slowFilter = "fast" }
                }
                Spacer(minLength: 0)
            }
            // 表头：所有列 center 对齐，与数据行严格一致；列宽可拖拽（Finder 风格）。
            HStack(spacing: 6) {
                Text(T("col.tool")).frame(maxWidth: .infinity, alignment: .center)
                Text(T("col.result")).frame(width: colWidths[0], alignment: .center)
                colHandle(0)
                Text(T("col.time")).frame(width: colWidths[1], alignment: .center)
                colHandle(1)
                Text(T("col.upstream")).frame(width: colWidths[2], alignment: .center)
                colHandle(2)
                Text(T("col.duration")).frame(width: colWidths[3], alignment: .center)
                colHandle(3)
                Text("").frame(width: colWidths[4])
            }
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(.tertiary)

            Divider().opacity(0.25)

            if calls.isEmpty {
                emptyState(T("calls.empty"))
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(calls) { c in
                                callRow(c).id(c.id)
                            }
                            Color.clear.frame(height: 1).id("calls-bottom")
                        }
                        .padding(.bottom, 8)
                    }
                    .frame(maxHeight: .infinity)
                    .scrollIndicators(.hidden)
                    .onChange(of: calls.count) { _, _ in
                        withAnimation(.easeOut(duration: 0.18)) {
                            proxy.scrollTo("calls-bottom", anchor: .bottom)
                        }
                    }
                }
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity,
               alignment: .topLeading)
        .glassCard(Radii.card)
    }

    private enum CallState {
        case ok, queued, running, failed
    }

    private func callState(_ c: LogEvent) -> CallState {
        if c.ok == false || c.status == "error" { return .failed }
        if c.status == "queued" { return .queued }
        if c.status == "running" { return .running }
        return .ok
    }

    private func callStateText(_ c: LogEvent) -> String {
        switch callState(c) {
        case .ok: return T("result.ok")
        case .queued:
            if let n = c.queueLen { return T("call.queued_n", n) }
            return T("call.queued")
        case .running: return T("call.running")
        case .failed: return T("call.failed")
        }
    }

    private func callStateColor(_ c: LogEvent) -> Color {
        switch callState(c) {
        case .ok: return .green
        case .queued, .running: return .yellow
        case .failed: return .red
        }
    }

    private func callRow(_ c: LogEvent) -> some View {
        // 单行六列：工具 / 结果 / 时间 / 上游 / 耗时 / 复制，与表头同一顺序。
        HStack(spacing: 6) {
            Text(c.tool ?? c.event)
                .font(.system(size: 11, weight: .bold, design: .monospaced))
                .lineLimit(1).truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .center)
            Text(callStateText(c))
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(callStateColor(c))
                .lineLimit(1).minimumScaleFactor(0.8)
                .frame(width: colWidths[0], alignment: .center)
            Text(clockText(c.epoch))
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .frame(width: colWidths[1], alignment: .center)
            Text(c.upstream ?? "native")
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .lineLimit(1).truncationMode(.middle)
                .frame(width: colWidths[2], alignment: .center)
            Text(durationText(c.durationMs))
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.secondary)
                .frame(width: colWidths[3], alignment: .center)
            Button {
                copy(formattedCall(c), id: c.id)
            } label: {
                Image(systemName: copiedId == c.id ? "checkmark" : "doc.on.doc")
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(copiedId == c.id ? Color.green : Color.secondary)
                    .frame(width: 14, height: 14)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(T("calls.copy_help"))
        }
        .padding(.vertical, 3)
        .contentShape(Rectangle())
    }

    private var issuesCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text(T("issues.title")).font(.system(size: 15, weight: .semibold))
                Text("\(issues.count)")
                    .font(.caption)
                    .foregroundStyle(issues.isEmpty ? Color.secondary : Color.red)
                Spacer()
                Button {
                    copyAllIssues()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: copiedAll ? "checkmark" : "doc.on.doc")
                        Text(copiedAll ? T("copied") : T("copy_all"))
                    }
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(copiedAll ? Color.green : Color.secondary)
                    .frame(width: 76, alignment: .trailing)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(T("issues.copy_all_help"))
            }
            if issues.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.circle").foregroundStyle(.green)
                    Text(T("issues.empty", logs.count))
                        .font(.caption).foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 8)
                Spacer(minLength: 0)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(issues) { e in
                            issueRow(e)
                        }
                    }
                    .padding(.bottom, 8)
                }
                .frame(maxHeight: .infinity)
                // 与「最近工具调用」一致：保留滚动能力，只隐藏可见滚动条。
                .scrollIndicators(.hidden)
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity,
               alignment: .topLeading)
        .glassCard(Radii.card)
    }

    private func issueRow(_ e: LogEvent) -> some View {
        let severe = e.level == "error" || e.ok == false || e.event == "queue_error"
        let tint: Color = severe ? .red : .orange
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Circle().fill(tint).frame(width: 6, height: 6)
                Text(clockText(e.epoch))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
                Text(e.tool ?? e.upstream ?? e.event)
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .lineLimit(1).truncationMode(.middle)
                Spacer()
                Text(e.errorCode ?? e.event)
                    .font(.system(size: 9, weight: .semibold, design: .monospaced))
                    .foregroundStyle(tint)
                    .lineLimit(1)
                Button {
                    copy(formattedIssue(e), id: e.id)
                } label: {
                    Image(systemName: copiedId == e.id ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 9, weight: .medium))
                        .foregroundStyle(copiedId == e.id ? Color.green : Color.secondary)
                        .frame(width: 16, height: 16)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(T("issues.copy_help"))
            }
            Text(e.issueText)
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .softTile(Radii.row)
    }

    private func formattedCall(_ c: LogEvent) -> String {
        var parts = [clockText(c.epoch), c.tool ?? "—", c.upstream ?? "native",
                     durationText(c.durationMs), callStateText(c)]
        if let code = c.errorCode { parts.append(code) }
        if let err = c.error { parts.append(err) }
        if let ticket = c.ticket { parts.append("ticket \(ticket)") }
        return parts.joined(separator: " · ")
    }

    private func formattedIssue(_ e: LogEvent) -> String {
        var head = "[\(clockText(e.epoch))]"
        if let up = e.upstream { head += " \(up)" }
        if let tool = e.tool { head += " \(tool)" }
        head += " \(e.errorCode ?? e.event)"
        let body = e.issueText
        return body.isEmpty ? head : "\(head) · \(body)"
    }

    private func copy(_ text: String, id: String) {
        copyText(text)
        copiedId = id
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
            if copiedId == id { copiedId = nil }
        }
    }

    private func copyAllIssues() {
        let text = issues.map(formattedIssue).joined(separator: "\n")
        copyText(text)
        copiedAll = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
            copiedAll = false
        }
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

struct UpstreamDetail: View {
    let client: HubClient
    let up: UpstreamInfo
    let oauth: OAuthState?
    let tools: [ToolItem]
    let socket: String
    let http: String?
    let logs: [LogEvent]
    let globalMax: Int?
    let onBack: () -> Void
    let onChanged: () -> Void

    @State private var mode: String = "fifo"
    @State private var concurrency: String = "1"
    @State private var timeout: String = "60"
    @State private var priority: String = "100"
    @State private var copied = ""
    @State private var copiedKey: String?
    @State private var expandedTool: String?
    @State private var hoveredTool: String?
    @State private var hoveredOAuth = false
    @State private var disabledTools: Set<String> = []
    @State private var toolLimits: [String: Int] = [:]
    @State private var limitNote: [String: String] = [:]
    // 标题改名：draftName 为编辑缓冲，显示统一走 displayName；up.name 始终只用于路由。
    @State private var editingName = false
    @State private var draftName = ""
    @State private var displayNameOverride: String?
    @State private var nameMessage = ""
    @FocusState private var nameFocused: Bool
    // 开关乐观更新：点击先改本地显示，不等 2 秒刷新；失败回滚。
    @State private var enabledOverride: Bool?

    private var displayName: String { displayNameOverride ?? up.displayLabel }
    private var enabledNow: Bool { enabledOverride ?? up.enabled }

    /// 该上游对应的下游客户端（从日志 tool_call 的 client_name 统计，按调用数降序）。
    private var downstreamClients: [(name: String, calls: Int)] {
        var counts: [String: Int] = [:]
        for e in logs where e.event == "tool_call"
            && normUpstream(e.upstream ?? "") == normUpstream(up.name) {
            let name = e.clientName ?? "unknown"
            // 只认带语义版本的 IDE 自报身份；测试脚本 v=1/空 不算下游。
            guard !(e.clientVersion ?? "").isEmpty, (e.clientVersion ?? "").contains(".") else { continue }
            counts[name, default: 0] += 1
        }
        return counts.map { (name: $0.key, calls: $0.value) }
            .sorted { $0.calls > $1.calls }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // 返回键由外层 NavigationStack 的官方返回按钮提供，不再自定义胶囊 Button。
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    header
                    liveStats
                    controls
                    toolsCard
                }
                .padding(.bottom, 24)
            }
            .scrollIndicators(.hidden)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        // 返回键入工具栏行：与侧栏折叠键同行对齐；主页不再放 house 键。
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Button { onBack() } label: {
                    Image(systemName: "house.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.primary)
                        .frame(width: 30, height: 30)
                        .background(Color.primary.opacity(0.08), in: Circle())
                }
                .buttonStyle(.plain)
                .help(T("back_home"))
            }
        }
        .onAppear(perform: sync)
        .onChange(of: up.name) { _, _ in
            sync()
            editingName = false
            nameFocused = false
            displayNameOverride = nil
            nameMessage = ""
        }
        .onChange(of: up.displayLabel) { _, new in
            if new == displayNameOverride { displayNameOverride = nil }
        }
        .onChange(of: up.enabled) { _, new in
            if new == enabledOverride { enabledOverride = nil }
        }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 16) {
            // 与主界面 header 标题左缘对齐：主界面 logo 区实际视觉宽约 22pt（非 42）。
            Color.clear.frame(width: 22)
            // 标题与 idle 状态同一中心线，与右侧按钮严格对齐；改名错误提示叠在下方不影响主行。
            HStack(spacing: 10) {
                if editingName {
                    TextField("", text: $draftName)
                        .font(.system(size: 26, weight: .semibold))
                        .textFieldStyle(.plain)
                        .frame(minWidth: 80)
                        .focused($nameFocused)
                        .onSubmit(commitName)
                        .onChange(of: nameFocused) { _, focused in
                            if !focused { commitName() }
                        }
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
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(state.color)
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .glassEffect(.regular, in: .capsule)
                if !nameMessage.isEmpty {
                    Text(nameMessage)
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .glassEffect(.regular, in: .capsule)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            // 右侧：OAuth 状态+授权按钮（如有）与启用开关同一行，严格贴右。
            HStack(spacing: 8) {
                if let oauth {
                    if oauth.state == "authorized" {
                        // 已授权：默认绿色状态；hover 时变红显示 Revoke，点击即撤销。
                        Button {
                            client.call("admin/oauth_revoke", ["provider": oauth.provider]) { _ in onChanged() }
                        } label: {
                            Text(hoveredOAuth ? T("oauth.revoke") : label(oauth.state))
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(hoveredOAuth ? Color.red : Color.green)
                                .padding(.horizontal, 10).padding(.vertical, 5)
                                .frame(minHeight: 24, alignment: .center)
                                .glassEffect(.regular, in: .capsule)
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
                Toggle(T("enable"), isOn: Binding(
                    get: { enabledNow },
                    set: { v in
                        enabledOverride = v
                        client.call("admin/set_enabled", ["upstream": up.name, "enabled": v]) { resp in
                            if resp["error"] != nil {
                                self.enabledOverride = !v
                                return
                            }
                            self.onChanged()
                        }
                    }))
                .toggleStyle(.switch)
                .labelsHidden()
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, minHeight: 60, alignment: .leading)
        .glassCard(Radii.card, raised: true)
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
        // 路由名用 up.name（内部标识），只有显示名被替换。
        client.call("admin/set_display_name",
                    ["upstream": up.name, "display_name": value]) { resp in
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
            statTile("\(upCalls.count)", T("stat.recent"), "clock", .blue)
            statTile("\(upIssues.count)", T("stat.issues"), "exclamationmark.triangle.fill", .red)
        }
    }

    /// 与首页统计卡同一版式：数值居中左半、图标+标签居中右半，无描述行。
    private func statTile(_ value: String, _ label: String,
                          _ icon: String, _ tint: Color) -> some View {
        HStack(spacing: 0) {
            Text(value)
                .font(.system(size: 28, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(tint)
                .lineLimit(1).minimumScaleFactor(0.75)
                .frame(maxWidth: .infinity, alignment: .center)
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(tint)
                Text(label)
                    .font(.system(size: 15, weight: .semibold))
                    .lineLimit(1).minimumScaleFactor(0.6)
            }
            .frame(maxWidth: .infinity, alignment: .center)
        }
        .frame(maxWidth: .infinity, minHeight: 74)
        .padding(.horizontal, 8)
        .glassEffect(.regular, in: .rect(cornerRadius: 16))
    }

    private var downstreamCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(T("downstream.title")).font(.system(size: 15, weight: .semibold))
                Spacer()
                Text("\(downstreamClients.count)")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if downstreamClients.isEmpty {
                Text(T("downstream.empty"))
                    .font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 2),
                          spacing: 8) {
                    ForEach(downstreamClients, id: \.name) { d in
                        HStack(spacing: 6) {
                            Image(systemName: ideSymbol(d.name))
                                .font(.system(size: 11)).foregroundStyle(.secondary)
                            Text(d.name)
                                .font(.system(size: 11, weight: .medium))
                                .lineLimit(1).truncationMode(.middle)
                            Spacer(minLength: 2)
                            Text("\(d.calls)")
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 10).padding(.vertical, 7)
                        .glassEffect(.regular, in: .rect(cornerRadius: 10))
                    }
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassCard(Radii.card)
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(T("policy.title")).font(.system(size: 15, weight: .semibold))

            // 六个功能控件（3 数字 + 3 模式）等间距平铺：Spacer(minLength:8) 在父宽内等分，
            // 窗口变宽间距随之拉大；窗口变窄压到最小 8pt 时控件保 minWidth 不再缩。
              HStack(spacing: 0) {
                GlassNumberField(label: T("policy.concurrency_label"), text: $concurrency,
                                 minValue: 1, maxValue: max(1, globalMax ?? 8),
                                 onCommit: { self.applyQueue() })
                    .frame(width: 146, height: 46)
                Spacer(minLength: 8)
                GlassNumberField(label: T("policy.timeout"), text: $timeout,
                                 minValue: 1, maxValue: 3600, onCommit: { self.applyQueue() })
                    .frame(width: 146, height: 46)
                Spacer(minLength: 8)
                GlassNumberField(label: T("policy.priority"), text: $priority,
                                 minValue: 1, maxValue: 7, helpText: T("policy.priority_help"),
                                 onCommit: { self.applyQueue() })
                    .frame(width: 146, height: 46)
                Spacer(minLength: 8)
                ForEach([(tag: "off", label: T("policy.off")),
                         (tag: "fifo", label: T("policy.fifo")),
                         (tag: "limit", label: T("policy.limit"))], id: \.tag) { item in
                    Button {
                        mode = item.tag
                        applyQueue(mode: item.tag)
                    } label: {
                        Text(item.label)
                            .font(.system(size: 13, weight: mode == item.tag ? .semibold : .medium))
                            .foregroundStyle(mode == item.tag ? Color.white : Color.primary)
                            .lineLimit(1)
                            .frame(width: 80, height: 46)
                            .glassEffect(mode == item.tag
                                         ? .regular.tint(Color.accentColor) : .regular,
                                         in: .capsule)
                    }
                    .buttonStyle(.plain)
                    if item.tag != "limit" { Spacer(minLength: 8) }
                }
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

    /// 队列设置即时生效：模式切换 / 数字回车 / 上下箭头后自动写回，无需 Apply 按钮。
    private func applyQueue(mode overrideMode: String? = nil) {
        let q: [String: Any] = [
            "mode": overrideMode ?? mode,
            "max_concurrency": Int(concurrency) ?? 1,
            "timeout_sec": Double(timeout) ?? 60,
            "priority": Int(priority) ?? 7,
        ]
        client.call("admin/set_queue", ["upstream": up.name, "queue": q]) { _ in
            onChanged()
        }
    }

    private func oauthCard(_ o: OAuthState) -> some View {
        // 标题在左、状态标签+操作按钮在右，全部同一行（参考上游标题卡布局）。
        HStack(spacing: 10) {
            Text(T("oauth.title")).font(.system(size: 15, weight: .semibold))
            Spacer(minLength: 8)
            Text(label(o.state))
                .font(.caption)
                .padding(.horizontal, 10).padding(.vertical, 5)
                .frame(minHeight: 24, alignment: .center)
                .glassEffect(.regular.tint(tint(o.state)), in: .capsule)
            Button(T("oauth.begin")) {
                client.call("admin/oauth_begin", ["provider": o.provider]) { resp in
                    if let r = resp["result"] as? [String: Any],
                       let u = r["authorize_url"] as? String,
                       let url = URL(string: u) {
                        NSWorkspace.shared.open(url)
                    }
                }
            }
            .buttonStyle(.glassProminent)
            Button(T("oauth.revoke")) {
                client.call("admin/oauth_revoke", ["provider": o.provider]) { _ in onChanged() }
            }
            .buttonStyle(.glass)
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassCard(Radii.card)
    }

    private var toolsCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(T("tools.title")).font(.system(size: 15, weight: .semibold))
                Spacer()
            }
            ForEach(tools) { t in
                toolRow(t)
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassCard(Radii.card)
    }

    private func toolRow(_ t: ToolItem) -> some View {
        let enabled = !disabledTools.contains(t.name)
        let limit = toolLimits[t.name] ?? toolLimit(t.name)
        let expanded = expandedTool == t.name
        let hovered = hoveredTool == t.name
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Toggle("", isOn: Binding(
                    get: { enabled },
                    set: { v in
                        if v { disabledTools.remove(t.name) }
                        else { disabledTools.insert(t.name) }
                    }))
                .toggleStyle(.switch)
                .controlSize(.small)
                .labelsHidden()
                .help(T("tools.switch_help"))

                VStack(alignment: .leading, spacing: 3) {
                    Text(t.displayName).font(.system(size: 13, weight: .bold, design: .monospaced))
                    if !t.flatDescription.isEmpty {
                        Text(t.flatDescription)
                            .font(.caption).foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                }
                Spacer()
                Menu {
                    ForEach(1...max(1, globalMax ?? 8), id: \.self) { n in
                        Button {
                            setToolLimit(t.name, n)
                        } label: {
                            Text("\(n)")
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(T("tools.limit", limit))
                    }
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(Color.primary.opacity(0.06), in: Capsule())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()

                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .rotationEffect(.degrees(expanded ? 90 : 0))
            }
            if let note = limitNote[t.name] {
                Text(note)
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .padding(.leading, 46)
            }
        }
        .padding(10)
        .background(Color.primary.opacity(hovered ? 0.075 : 0.04),
                    in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.5)
        )
        .contentShape(Rectangle())
        .onTapGesture {
            expandedTool = expanded ? nil : t.name
        }
        .onHover { hoveredTool = $0 ? t.name : nil }
        .help(T("tools.row_help"))
    }

    private func setToolLimit(_ tool: String, _ wanted: Int) {
        let cap = max(1, min(up.max_concurrency, globalMax ?? up.max_concurrency))
        let value = min(max(1, wanted), cap)
        toolLimits[tool] = value
        limitNote[tool] = value < wanted
            ? T("tools.clamped", value, cap)
            : T("tools.saved_preview")
    }

    private func toolHistory(_ t: ToolItem) -> some View {
        let recent = Array(logs.filter {
            $0.event == "tool_call" && $0.tool == t.name
        }.suffix(5).reversed())
        return VStack(alignment: .leading, spacing: 5) {
            if recent.isEmpty {
                Text(T("calls.empty")).font(.caption2).foregroundStyle(.secondary)
            } else {
                ForEach(recent) { c in
                    let failed = c.ok == false || c.status == "error"
                    HStack(spacing: 8) {
                        Text(clockText(c.epoch))
                            .foregroundStyle(.secondary)
                        Text(durationText(c.durationMs))
                            .foregroundStyle(.secondary)
                        Text(failed ? T("result.fail") : T("result.ok"))
                            .foregroundStyle(failed ? Color.red : Color.green)
                        if let err = c.error {
                            Text(err).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                    .font(.system(size: 10, design: .monospaced))
                }
            }
        }
    }

    private var durationCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(T("duration.title")).font(.system(size: 15, weight: .semibold))
                Spacer()
                Text(T("duration.count", durations.count))
                    .font(.caption2).foregroundStyle(.secondary)
            }
            if durations.isEmpty {
                Text(T("duration.empty"))
                    .font(.caption).foregroundStyle(.secondary)
                    .padding(.vertical, 8)
            } else {
                HStack(spacing: 20) {
                    durationStat(T("duration.avg"), durationText(durationStats.avg))
                    durationStat(T("duration.p95"), durationText(durationStats.p95))
                    durationStat(T("duration.max"), durationText(durationStats.max))
                }
                ForEach(Array(durationBuckets.enumerated()), id: \.offset) { _, bucket in
                    HStack(spacing: 8) {
                        Text(bucket.0)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .frame(width: 76, alignment: .leading)
                        GeometryReader { geo in
                            let width = geo.size.width
                                * CGFloat(bucket.1) / CGFloat(max(1, durationMaxBucket))
                            ZStack(alignment: .leading) {
                                Capsule().fill(Color.secondary.opacity(0.12))
                                Capsule()
                                    .fill(Color.accentColor.opacity(0.75))
                                    .frame(width: max(bucket.1 == 0 ? 0 : 3, width))
                            }
                        }
                        .frame(height: 6)
                        Text("\(bucket.1)")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .frame(width: 24, alignment: .trailing)
                    }
                }
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassCard(Radii.card)
    }

    private func durationStat(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption2).foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 15, weight: .semibold, design: .monospaced))
                .monospacedDigit()
        }
    }

    private var issuesCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(T("detail.issues_title")).font(.system(size: 15, weight: .semibold))
                Spacer()
                Text(T("detail.issues_count", upIssues.count))
                    .font(.caption2)
                    .foregroundStyle(upIssues.isEmpty ? Color.secondary : Color.red)
            }
            if upIssues.isEmpty {
                Text(T("detail.issues_empty"))
                    .font(.caption).foregroundStyle(.secondary)
                    .padding(.vertical, 8)
            } else {
                ForEach(upIssues) { e in
                    HStack(alignment: .top, spacing: 8) {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(clockText(e.epoch))
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                Text(e.tool ?? e.event)
                                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                                Spacer()
                                Text(e.errorCode ?? e.event)
                                    .font(.system(size: 9, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(Color.red)
                            }
                            Text(e.issueText)
                                .font(.system(size: 10.5))
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        Button {
                            copy(formattedIssue(e), key: e.id)
                        } label: {
                            Image(systemName: copiedKey == e.id ? "checkmark" : "doc.on.doc")
                                .font(.system(size: 9, weight: .medium))
                                .foregroundStyle(copiedKey == e.id ? Color.green : Color.secondary)
                                .frame(width: 16, height: 16)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(T("issues.copy_help"))
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .glassEffect(.regular, in: .rect(cornerRadius: 12))
                }
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassCard(Radii.card)
    }

    private var normName: String { normUpstream(up.name) }

    /// 今日调用（本地日历日），用于统计卡的「今天」口径。
    private var upCalls: [LogEvent] {
        logs.filter {
            $0.event == "tool_call" && isToday($0)
                && normUpstream($0.upstream ?? "") == normName
        }
    }

    private var durations: [Double] {
        upCalls.compactMap(\.durationMs)
    }

    private var durationStats: (avg: Double, p95: Double, max: Double) {
        let sorted = durations.sorted()
        guard !sorted.isEmpty else { return (0, 0, 0) }
        let avg = sorted.reduce(0, +) / Double(sorted.count)
        let idx = min(sorted.count - 1, Int(Double(sorted.count) * 0.95))
        return (avg, sorted[idx], sorted[sorted.count - 1])
    }

    private var durationBuckets: [(String, Int)] {
        var buckets: [(String, Int)] = [
            ("<100 ms", 0), ("100–500 ms", 0), ("0.5–1 s", 0), ("1–5 s", 0), ("≥5 s", 0),
        ]
        for d in durations {
            if d < 100 { buckets[0].1 += 1 }
            else if d < 500 { buckets[1].1 += 1 }
            else if d < 1000 { buckets[2].1 += 1 }
            else if d < 5000 { buckets[3].1 += 1 }
            else { buckets[4].1 += 1 }
        }
        return buckets
    }

    private var durationMaxBucket: Int {
        max(1, durationBuckets.map { $0.1 }.max() ?? 1)
    }

    private var upIssues: [LogEvent] {
        return Array(logs.filter {
            guard $0.isIssue, isToday($0) else { return false }
            if normUpstream($0.upstream ?? "") == normName { return true }
            if let msg = $0.msg {
                return msg.contains(up.name) || (up.raw_name.map { msg.contains($0) } ?? false)
            }
            return false
        }.suffix(30).reversed())
    }

    private var state: UpstreamState {
        if !up.enabled { return .off }
        if !up.ready || upIssues.contains(where: Health.isError) { return .failed }
        if up.qlen > 0 || up.active > 0 { return .busy }
        return .idle
    }

    private func toolLimit(_ tool: String) -> Int {
        logs.last(where: { $0.tool == tool && $0.toolLimit != nil })?.toolLimit
            ?? up.max_concurrency
    }

    private func formattedIssue(_ e: LogEvent) -> String {
        var head = "[\(clockText(e.epoch))] \(up.name)"
        if let tool = e.tool { head += " \(tool)" }
        head += " \(e.errorCode ?? e.event)"
        let body = e.issueText
        return body.isEmpty ? head : "\(head) · \(body)"
    }

    private func copy(_ text: String, key: String) {
        copyText(text)
        markCopied(key)
    }

    private func markCopied(_ key: String) {
        copiedKey = key
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
            if copiedKey == key { copiedKey = nil }
        }
    }

    private func label(_ s: String) -> String {
        switch s {
        case "authorized": return T("oauth.authorized")
        case "expiring": return T("oauth.expiring")
        case "needs_reauth": return T("oauth.needs_reauth")
        default: return T("oauth.none")
        }
    }

    private func tint(_ s: String) -> Color {
        switch s {
        case "authorized": return .green
        case "expiring": return .orange
        case "needs_reauth": return .red
        default: return .gray
        }
    }

    private func sync() {
        mode = up.mode
        concurrency = String(max(1, up.max_concurrency))
        timeout = String(Int(up.timeout_sec))
        priority = String(max(1, min(7, up.priority)))
    }

    private func copy(_ value: String, tag: String, silent: Bool = false) {
        copyText(value)
        copied = silent ? T("copy.token_done") : T("copy.tag", tag)
    }
}

// MARK: - Logs

struct LogSheet: View {
    let client: HubClient
    @Environment(\.dismiss) private var dismiss
    @State private var lines: [String] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(T("logs.title")).font(.system(size: 15, weight: .semibold))
                Spacer()
                Button {
                    copyText(lines.joined(separator: "\n"))
                } label: {
                    Label(T("copy"), systemImage: "doc.on.doc")
                }
                .buttonStyle(.glass)
                Button(T("refresh")) { load() }.buttonStyle(.glass)
                Button(T("close")) { dismiss() }.buttonStyle(.glass)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                        Text(line)
                            .font(.system(size: 11, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(10)
            }
            .scrollIndicators(.hidden)
            .glassEffect(.regular, in: .rect(cornerRadius: 14))
        }
        .padding(18)
        .frame(width: 760, height: 520)
        .background(.ultraThinMaterial)
        .onAppear(perform: load)
    }

    private func load() {
        DispatchQueue.global(qos: .utility).async {
            let raw = LogTail.readRawLines(maxLines: 300)
            DispatchQueue.main.async { lines = raw }
        }
    }
}

// MARK: - AIO MCP mark

/// Vector twin of artwork/app-icon/AIOMCP.icon: A-shaped strands + glass hub.
struct AIOMMark: View {
    var size: CGFloat = 24

    private let barColor = Color(red: 0.353, green: 0.784, blue: 0.980)

    var body: some View {
        ZStack {
            AIOMarkLegs()
                .stroke(Color.primary, style: StrokeStyle(lineWidth: size * 96 / 1024,
                                                           lineCap: .round, lineJoin: .round))
            AIOMarkBar()
                .stroke(barColor, style: StrokeStyle(lineWidth: size * 92 / 1024,
                                                     lineCap: .round))
            Circle()
                .fill(Color.primary)
                .frame(width: size * 172 / 1024, height: size * 172 / 1024)
                .offset(y: size * 148 / 1024)
            Circle()
                .fill(barColor)
                .frame(width: size * 56 / 1024, height: size * 56 / 1024)
                .offset(y: size * 148 / 1024)
        }
        .frame(width: size, height: size)
        .accessibilityLabel("AIO MCP")
    }
}

private struct AIOMarkLegs: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        p.move(to: markPoint(286, 790, in: rect))
        p.addCurve(to: markPoint(512, 300, in: rect),
                   control1: markPoint(360, 560, in: rect),
                   control2: markPoint(460, 340, in: rect))
        p.addCurve(to: markPoint(738, 790, in: rect),
                   control1: markPoint(564, 340, in: rect),
                   control2: markPoint(664, 560, in: rect))
        return p
    }
}

private struct AIOMarkBar: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        p.move(to: markPoint(250, 660, in: rect))
        p.addLine(to: markPoint(774, 660, in: rect))
        return p
    }
}

private func markPoint(_ x: CGFloat, _ y: CGFloat, in rect: CGRect) -> CGPoint {
    CGPoint(x: rect.minX + x / 1024 * rect.width,
            y: rect.minY + y / 1024 * rect.height)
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
                Text("添加 MCP · 接入教程").font(.title3.weight(.semibold))
                Spacer()
                Button { copyText(SetupGuide.markdown); copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { copied = false }
                } label: {
                    Label(copied ? "已复制" : "复制全文",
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
            .glassEffect(.regular, in: .rect(cornerRadius: 12))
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

    var body: some View {
        GeometryReader { geo in
            let n = max(1, labels.count)
            let segW = geo.size.width / CGFloat(n)
            let idx = max(0, tags.firstIndex(of: selection) ?? 0)
            ZStack(alignment: .center) {
                // 轨道：灰色玻璃（iPad 分段控件底槽）。
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .glassEffect(.regular, in: .rect(cornerRadius: 12))
                // 滑块：蓝色圆角矩形 thumb，与轨道等高，spring 滑动。
                HStack(spacing: 0) {
                    Spacer(minLength: 0)
                        .frame(width: CGFloat(idx) * segW)
                    // 官方 liquid glass API：tint 蓝色 + 圆角 shape，非 .fill 纯色。
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .glassEffect(.regular.tint(Color.blue), in: .rect(cornerRadius: 14))
                        .frame(width: segW - 4, height: geo.size.height - 4)
                    Spacer(minLength: 0)
                }
                .animation(.spring(response: 0.3, dampingFraction: 0.82), value: selection)
                HStack(spacing: 0) {
                    ForEach(Array(zip(tags, labels)), id: \.0) { tag, label in
                        Button {
                            selection = tag
                            onCommit?(tag)
                        } label: {
                            Text(label)
                                .font(.system(size: 13, weight: selection == tag ? .bold : .medium))
                                .foregroundStyle(selection == tag ? Color.white : Color.primary)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .frame(height: 46)
    }
}

// MARK: - Glass number field（标签：数值 + 上下箭头 + 点击数字输入）

private struct GlassNumberField: View {
    let label: String
    @Binding var text: String
    let minValue: Int
    let maxValue: Int
    var helpText: String? = nil
    var onCommit: (() -> Void)? = nil
    @State private var editing = false
    @FocusState private var focused: Bool

    private var intValue: Int { Int(text) ?? minValue }

    var body: some View {
        HStack(spacing: 6) {
            Text(label + "：")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Color.white.opacity(0.9))
                .lineLimit(1).minimumScaleFactor(0.7)
            Group {
                if editing {
                    TextField("", text: $text)
                        .textFieldStyle(.plain)
                        .font(.system(size: 13, weight: .semibold, design: .rounded))
                        .frame(width: 34)
                        .multilineTextAlignment(.trailing)
                        .monospacedDigit()
                        .focused($focused)
                        .onSubmit { commit() }
                } else {
                    Text(text)
                        .font(.system(size: 13, weight: .semibold, design: .rounded))
                        .foregroundStyle(Color.white)
                        .monospacedDigit()
                        .contentShape(Rectangle())
                        .onTapGesture {
                            editing = true
                            focused = true
                        }
                }
            }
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
            .foregroundStyle(Color.white)
        }
        .padding(.horizontal, 10)
        .frame(height: 46)
        .glassEffect(.regular.tint(Color.accentColor), in: .capsule)
        .help(helpText ?? "")
        .onChange(of: focused) { _, f in
            if !f { commit() }
        }
    }

    private func step(_ delta: Int) {
        let v = max(minValue, min(maxValue, intValue + delta))
        guard v != intValue else { return }
        text = String(v)
        onCommit?()
    }

    private func commit() {
        let v = max(minValue, min(maxValue, intValue))
        let changed = text != String(v)
        text = String(v)
        editing = false
        if changed { onCommit?() }
    }
}

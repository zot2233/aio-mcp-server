import SwiftUI
import AppKit
import QuartzCore
import Darwin

enum RefreshGate {
    private static var pausedUntil = Date.distantPast
    private static var scrolling = false

    static func pause(_ seconds: TimeInterval = 0.5) {
        pausedUntil = max(pausedUntil, Date().addingTimeInterval(seconds))
    }

    static func setScrolling(_ value: Bool) {
        if value { noteScrollActivity() } else { scheduleScrollReset() }
    }

    private static var scrollResetWork: DispatchWorkItem?
    static func noteScrollActivity() {
        scrolling = true
        scheduleScrollReset()
    }
    private static func scheduleScrollReset() {
        scrollResetWork?.cancel()
        let work = DispatchWorkItem { scrolling = false }
        scrollResetWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
    }

    static var isPaused: Bool { Date() < pausedUntil || scrolling }
}

struct UpstreamInfo: Identifiable, Decodable {
    let name: String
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
    var displayLabel: String { display_name ?? name }
}

struct StoreCorruptInfo: Decodable {
    let code: String?
    let path: String?
    let backup: String?
    let error: String?
}

struct OAuthState: Decodable {
    let provider: String
    let state: String
    let expires_at: Double?
    let seconds_left: Int?
    let has_refresh_token: Bool
    /// 2026-12-13 复审 R2：授权记录库损坏时的隔离信息（含备份路径）。
    let store_corrupt: StoreCorruptInfo?
    /// 2026-12-13 复审 R5：令牌保存失败标记。
    let last_save_error: String?
}

struct ServerHealthReason: Decodable {
    let code: String?
    let count: Int?
}

struct ServerHealthSnapshot: Decodable {
    let status: String?
    let reasons: [ServerHealthReason]?
}

struct ActiveClientInfo: Decodable {
    let client_name: String
    let client_version: String?
    let app_name: String?
    let identity_source: String?
    let initialized_at: Double?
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
    let active_clients: [ActiveClientInfo]?
    let health: ServerHealthSnapshot?
}

struct ToolItem: Decodable, Identifiable, Equatable {
    let name: String
    let description: String
    let enabled: Bool?
    let effectiveLimit: Int?
    let configuredLimit: Int?
    // 2026-12-04 审查 P3-2：所属上游是否 ready。此前 admin/tools 不带该字段，
    let upstreamReady: Bool?
    let flatDescription: String
    var id: String { name }
    var isEnabled: Bool { enabled ?? true }
    var isUpstreamReady: Bool { upstreamReady ?? true }

    private enum CodingKeys: String, CodingKey {
        case name, description, enabled, effectiveLimit, configuredLimit, upstreamReady
    }

    init(name: String, description: String, enabled: Bool?, effectiveLimit: Int?,
         configuredLimit: Int?, upstreamReady: Bool?) {
        self.name = name
        self.description = description
        self.enabled = enabled
        self.effectiveLimit = effectiveLimit
        self.configuredLimit = configuredLimit
        self.upstreamReady = upstreamReady
        flatDescription = Self.flatten(description)
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            name: c.decode(String.self, forKey: .name),
            description: c.decodeIfPresent(String.self, forKey: .description) ?? "",
            enabled: c.decodeIfPresent(Bool.self, forKey: .enabled),
            effectiveLimit: c.decodeIfPresent(Int.self, forKey: .effectiveLimit),
            configuredLimit: c.decodeIfPresent(Int.self, forKey: .configuredLimit),
            upstreamReady: c.decodeIfPresent(Bool.self, forKey: .upstreamReady))
    }

    private static func flatten(_ description: String) -> String {
        let lines = description.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .map { $0.hasPrefix("- ") ? String($0.dropFirst(2)) : String($0) }
        return lines.joined(separator: " ")
    }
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

struct LogEvent: Identifiable {
    // 2026-12-04 审查 Q2：id / epoch / durationMs 改为 var。按 ticket 合并同一次调用的
    var id: String
    let ts: String
    var epoch: Double
    let level: String
    let event: String
    let upstream: String?
    let tool: String?
    let status: String?
    let state: String?
    let finished: Bool?
    let resultIsError: Bool?
    let ok: Bool?
    var durationMs: Double?
    let errorCode: String?
    let error: String?
    let msg: String?
    let reason: String?
    let ticket: Int?
    let queueLen: Int?
    let toolLimit: Int?
    var clientName: String?
    var clientVersion: String?
    var bootID: String?

    /// 2026-12-04 审查 P3-7：旧回退键「ts-event-seq」在 seq 字段缺失时对所有同类行都返回 0，
    init?(_ o: [String: Any], ordinal: Int = 0) {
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
        if let ref = o["ref"] as? String, !ref.isEmpty {
            self.id = ref
        } else {
            self.id = "seq:\((o["seq"] as? NSNumber)?.intValue ?? -1):ord:\(ordinal):\(event)"
        }
    }

    var isIssue: Bool {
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

enum LogTail {
    struct ClientCall {
        let client: String
        let version: String
        let upstream: String
        let tool: String
        let epoch: Double
    }

    private static let callLock = NSLock()
    private static var callCachePath = ""
    private static var callCacheOffset: UInt64 = 0
    private static var callCacheCalls: [ClientCall] = []
    private static var callCacheSkipLine = false
    private static var callCachePrevPath = ""

    private static func parseClientCalls(_ data: Data, skipFirstLine: Bool) -> [ClientCall] {
        var out: [ClientCall] = []
        var lines = String(decoding: data, as: UTF8.self).split(separator: "\n")
        if skipFirstLine, !lines.isEmpty {
            lines.removeFirst()
        }
        for line in lines {
            guard line.contains("\"tool_call\""), line.contains("\"client_name\"") else { continue }
            guard let d = line.data(using: .utf8),
                  let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                  (o["event"] as? String) == "tool_call",
                  let client = o["client_name"] as? String, !client.isEmpty
            else { continue }
            out.append(ClientCall(client: client,
                                  version: o["client_version"] as? String ?? "",
                                  upstream: o["upstream"] as? String ?? "",
                                  tool: o["tool"] as? String ?? "",
                                  epoch: (o["epoch"] as? NSNumber)?.doubleValue ?? 0))
        }
        return out
    }

    static func readClientCalls(maxBytes: Int = 32 * 1024 * 1024) -> [ClientCall] {
        // 2026-12-13 审查 C12：改用最近两个日志文件。原实现只看最新一个，
        let paths = recentLogPaths(in: directory(), limit: 2)
        guard let path = paths.first else { return [] }
        callLock.lock()
        defer { callLock.unlock() }
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let sizeNum = attrs[.size] as? NSNumber else { return callCacheCalls }
        let size = sizeNum.uint64Value
        if path != callCachePath || size < callCacheOffset {
            // 2026-12-13 审查 C12：跨零点先把上一天文件尾部并入缓存（只并一次）。
            let prev = paths.dropFirst().first
            var mergedPrev = false
            if let prev, prev != path, prev != callCachePrevPath,
               let prevAttrs = try? FileManager.default.attributesOfItem(atPath: prev),
               let prevSizeNum = prevAttrs[.size] as? NSNumber {
                let prevSize = prevSizeNum.uint64Value
                let tail = min(prevSize, UInt64(maxBytes / 2))
                if tail > 0, let fh = FileHandle(forReadingAtPath: prev) {
                    defer { try? fh.close() }
                    try? fh.seek(toOffset: prevSize - tail)
                    if let data = try? fh.readToEnd(), !data.isEmpty {
                        callCacheCalls.append(contentsOf:
                            parseClientCalls(data, skipFirstLine: prevSize > tail))
                        callCachePrevPath = prev
                        mergedPrev = true
                    }
                }
            }
            if !mergedPrev {
                callCacheCalls = []
            }
            callCachePath = path
            callCacheSkipLine = size > UInt64(maxBytes)
            callCacheOffset = max(0, size > UInt64(maxBytes) ? size - UInt64(maxBytes) : 0)
        }
        guard size > callCacheOffset, let fh = FileHandle(forReadingAtPath: path) else {
            return callCacheCalls
        }
        defer { try? fh.close() }
        let baseOffset = callCacheOffset
        try? fh.seek(toOffset: baseOffset)
        guard let data = try? fh.readToEnd(), !data.isEmpty else { return callCacheCalls }
        // 2026-12-04 审查 P3-5：偏移必须按「实际消费的字节」推进。旧实现先 stat 拿 size、
        guard let nl = data.lastIndex(of: 0x0A) else { return callCacheCalls }
        let consumed = data.subdata(in: data.startIndex..<(nl + 1))
        callCacheOffset = baseOffset + UInt64(consumed.count)
        callCacheCalls.append(contentsOf:
            parseClientCalls(consumed, skipFirstLine: callCacheSkipLine))
        callCacheSkipLine = false
        if callCacheCalls.count > 8000 {
            callCacheCalls.removeFirst(callCacheCalls.count - 8000)
        }
        return callCacheCalls
    }

    static func readHistoricalTools(for keys: Set<String>, maxFiles: Int = 7) -> [String: String] {
        guard !keys.isEmpty else { return [:] }
        let dir = directory()
        guard let items = try? FileManager.default.contentsOfDirectory(atPath: dir) else { return [:] }
        let names = items.filter { $0.hasPrefix("aio-mcp-") && $0.hasSuffix(".log") && !$0.contains("legacy") }
            .sorted(by: >)
            .prefix(maxFiles)
        var found: [String: String] = [:]
        for name in names {
            let path = (dir as NSString).appendingPathComponent(name)
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe) else { continue }
            let newline = UInt8(ascii: "\n")
            var end = data.count
            var scanned = 0
            while end > 0 && scanned < 32 * 1024 * 1024 {
                var start = end - 1
                while start > 0 && data[start] != newline { start -= 1 }
                let lower = start == 0 ? 0 : start + 1
                let upper = end
                if lower < upper,
                   let line = String(data: data.subdata(in: lower..<upper), encoding: .utf8),
                   line.contains("\"tool_call\""), line.contains("\"tool\""),
                   let jsonData = line.data(using: .utf8),
                   let object = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
                   object["event"] as? String == "tool_call",
                   let client = object["client_name"] as? String,
                   isDownstreamClient(client), let key = ideKey(client), keys.contains(key),
                   found[key] == nil,
                   let tool = object["tool"] as? String, !tool.isEmpty {
                    found[key] = tool
                }
                scanned += upper - lower
                end = start
                if Set(found.keys) == keys { return found }
            }
        }
        return found
    }

    private static let fallbackDir = ("~/.config/aisandbox/aio-mcp/logs" as NSString).expandingTildeInPath
    private static let localWorkspaceDir = "/Applications/aisandboxlocal/logs/aio-mcp"

    static func directory() -> String {
        if let env = ProcessInfo.processInfo.environment["AIO_MCP_LOG_DIR"], !env.isEmpty {
            return (env as NSString).expandingTildeInPath
        }
        let candidates = [configuredLogDir(), localWorkspaceDir, fallbackDir]
            .compactMap { $0 }
            .filter { FileManager.default.fileExists(atPath: $0) }
        if let freshest = candidates.max(by: { newestLogDate($0) < newestLogDate($1) }) {
            return freshest
        }
        return configuredLogDir() ?? fallbackDir
    }

    private static func configuredLogDir() -> String? {
        let cfg = ("~/.config/aisandbox/aio-mcp/upstreams.json" as NSString).expandingTildeInPath
        guard let data = FileManager.default.contents(atPath: cfg),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let settings = obj["settings"] as? [String: Any],
              let dir = settings["log_dir"] as? String, !dir.isEmpty else { return nil }
        return (dir as NSString).expandingTildeInPath
    }

    private static func newestLogDate(_ dir: String) -> Date {
        guard let items = try? FileManager.default.contentsOfDirectory(atPath: dir) else { return .distantPast }
        var newest = Date.distantPast
        for name in items where name.hasPrefix("aio-mcp-") && name.hasSuffix(".log") {
            let path = (dir as NSString).appendingPathComponent(name)
            if let attrs = try? FileManager.default.attributesOfItem(atPath: path),
               let date = attrs[.modificationDate] as? Date, date > newest {
                newest = date
            }
        }
        return newest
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

    private static let readLock = NSLock()
    private static var readCachePath = ""
    private static var readCacheOffset: UInt64 = 0
    private static var readCacheEvents: [LogEvent] = []
    private static var readCacheSkipLine = false
    private static var readCachePrevPath = ""
    private static var readCacheOrdinal = 0
    private static var readCacheBootID: String?

    private static func recentLogPaths(in dir: String, limit: Int) -> [String] {
        guard let items = try? FileManager.default.contentsOfDirectory(atPath: dir) else { return [] }
        let logs = items.filter {
            $0.hasPrefix("aio-mcp-") && $0.hasSuffix(".log") && !$0.contains("legacy")
        }.sorted(by: >)
        return logs.prefix(limit).map { (dir as NSString).appendingPathComponent($0) }
    }

    private static func parseEvents(_ data: Data, skipFirstLine: Bool) -> Int? {
        guard let nl = data.lastIndex(of: 0x0A) else { return nil }
        let consumed = data.subdata(in: data.startIndex..<(nl + 1))
        var lines = String(decoding: consumed, as: UTF8.self).split(separator: "\n")
        if skipFirstLine, !lines.isEmpty { lines.removeFirst() }
        for line in lines {
            guard let d = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { continue }
            readCacheOrdinal += 1
            guard var ev = LogEvent(obj, ordinal: readCacheOrdinal) else { continue }
            if ev.event == "log", ev.msg?.hasPrefix("server start pid=") == true {
                readCacheBootID = ev.id
            }
            ev.bootID = readCacheBootID ?? "boot-unknown"
            readCacheEvents.append(ev)
        }
        return consumed.count
    }

    private static func trimReadCache() {
        let keepAfter = Date().timeIntervalSince1970 - 7200
        if let firstKeep = readCacheEvents.firstIndex(where: { $0.epoch >= keepAfter }),
           firstKeep > 0 {
            readCacheEvents.removeFirst(firstKeep)
        }
        if readCacheEvents.count > 60000 {
            readCacheEvents.removeFirst(readCacheEvents.count - 60000)
        }
    }

    static func read(maxBytes: Int = 16 * 1024 * 1024) -> [LogEvent] {
        let dir = directory()
        let paths = recentLogPaths(in: dir, limit: 2)
        guard let path = paths.first ?? latestPath(in: dir) else { return [] }
        readLock.lock()
        defer { readLock.unlock() }
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let sizeNum = attrs[.size] as? NSNumber else { return readCacheEvents }
        let size = sizeNum.uint64Value
        if path != readCachePath || size < readCacheOffset {
            readCachePath = path
            readCacheEvents = []
            readCacheBootID = nil
            readCachePrevPath = ""
            if let prev = paths.dropFirst().first, prev != path,
               let prevAttrs = try? FileManager.default.attributesOfItem(atPath: prev),
               let prevSizeNum = prevAttrs[.size] as? NSNumber {
                let prevSize = prevSizeNum.uint64Value
                let tailBytes = min(prevSize, UInt64(maxBytes))
                if tailBytes > 0, let fh = FileHandle(forReadingAtPath: prev) {
                    defer { try? fh.close() }
                    try? fh.seek(toOffset: prevSize - tailBytes)
                    if let data = try? fh.readToEnd(), !data.isEmpty {
                        _ = parseEvents(data, skipFirstLine: prevSize > tailBytes)
                        readCachePrevPath = prev
                    }
                }
            }
            readCacheSkipLine = size > UInt64(maxBytes)
            readCacheOffset = size > UInt64(maxBytes) ? size - UInt64(maxBytes) : 0
        }
        guard size > readCacheOffset, let fh = FileHandle(forReadingAtPath: path) else {
            trimReadCache()
            return readCacheEvents
        }
        defer { try? fh.close() }
        let baseOffset = readCacheOffset
        try? fh.seek(toOffset: baseOffset)
        guard let data = try? fh.readToEnd(), !data.isEmpty else {
            trimReadCache()
            return readCacheEvents
        }
        guard let consumedBytes = parseEvents(data, skipFirstLine: readCacheSkipLine) else {
            return readCacheEvents
        }
        readCacheSkipLine = false
        readCacheOffset = baseOffset + UInt64(consumedBytes)
        trimReadCache()
        return readCacheEvents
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
    return "\(Int(ms.rounded())) ms"
}

enum Brand {
    static let blue = Color(red: 0.353, green: 0.784, blue: 0.980)

    static let cardFill: Color = {
        let light = NSColor(srgbRed: 0xE4 / 255.0, green: 0xE3 / 255.0, blue: 0xE2 / 255.0, alpha: 1)
        let dark = NSColor(srgbRed: 0.235, green: 0.235, blue: 0.243, alpha: 1)
        let dynamic = NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
        }
        return Color(nsColor: dynamic)
    }()
}

enum UpstreamConfigStore {
    static var configURL: URL {
        URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent(".config/aisandbox/aio-mcp/upstreams.json")
    }

    static func deleteEntry(name: String) throws -> String {
        let url = configURL
        let data = try Data(contentsOf: url)
        guard var root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = root["upstreams"] as? [[String: Any]] else {
            throw NSError(domain: "aio.config", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: T("error.config_invalid")])
        }
        let kept = list.filter { ($0["name"] as? String) != name }
        guard kept.count < list.count else {
            throw NSError(domain: "aio.config", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: T("error.config_missing", name)])
        }
        let stamp = Int(Date().timeIntervalSince1970)
        let trash = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".Trash")
        try? FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
        let backup = trash.appendingPathComponent("upstreams.json.\(stamp).bak")
        try data.write(to: backup)
        root["upstreams"] = kept
        let out = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys])
        try out.write(to: url, options: .atomic)
        return backup.path
    }
}

enum Motion {
    static let speed: Double = 0.9

    static func scaled(_ base: Double) -> Double { base / speed }

    static func easeOut(_ base: Double) -> Animation { .easeOut(duration: scaled(base)) }
    static func easeInOut(_ base: Double) -> Animation { .easeInOut(duration: scaled(base)) }
    static func smooth(_ base: Double) -> Animation { .smooth(duration: scaled(base)) }

    static func spring(duration base: Double, bounce: Double) -> Animation {
        .spring(duration: scaled(base), bounce: bounce)
    }
}

enum Radii {
    static let window: CGFloat = 26
    static let gutter: CGFloat = 8
    static let card: CGFloat = 8
    static let statTile: CGFloat = 8
}

private enum SidebarGrid {
    static let rowInset: CGFloat = 8                    // 行内容相对内容区左边缘
    static let dotSlot: CGFloat = 16                    // 绿点槽（居中放 8pt 点）
    static let iconSlot: CGFloat = 40                   // 图标槽（放大一倍：32pt 图标）
    static let textGap: CGFloat = 8                     // 图标槽→文字固定间距

    static let dockColumnCenter: CGFloat = rowInset + dotSlot + iconSlot / 2
    static let dockTextInset: CGFloat = dockColumnCenter - IDEIconStyle.squareDisplaySize / 2
}

private struct SidebarGlassBackground: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .sidebar
        view.blendingMode = .behindWindow
        view.state = .followsWindowActiveState
        view.isEmphasized = false
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {
        view.material = .sidebar
        view.blendingMode = .behindWindow
    }
}

private struct WindowFrameReporter: NSViewRepresentable {
    var onChange: (CGRect) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async { report(view) }
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        DispatchQueue.main.async { report(view) }
    }

    private func report(_ view: NSView) {
        guard view.window != nil else { return }
        onChange(view.convert(view.bounds, to: nil))
    }
}

private struct LiquidGlassSurface: ViewModifier {
    var shape: AnyShape
    var tint: Color?
    var veil: Color?
    var level: Int
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        let dark = scheme == .dark
        let floating = level >= 2
        let rim = LinearGradient(
            colors: dark
                ? [Color.white.opacity(floating ? 0.42 : 0.24), Color.white.opacity(0.04)]
                : [Color.white.opacity(floating ? 0.95 : 0.78), Color.black.opacity(0.05)],
            startPoint: .top, endPoint: .bottom)
        let border = floating
            ? AnyShapeStyle(Color.primary.opacity(dark ? 0.20 : 0.12))
            : AnyShapeStyle(rim)
        return content
            .clipShape(shape)
            .background {
                ZStack {
                    Color.clear.glassEffect(glassStyle, in: shape)
                    if let veil { shape.fill(veil) }
                }
            }
            .overlay(shape.stroke(border, lineWidth: floating ? 0.6 : 0.8))
    }

    private var glassStyle: Glass {
        if let tint { return .regular.tint(tint) }
        return .regular
    }
}

private extension View {
    func liquidGlassCard(_ radius: CGFloat, tint: Color? = nil) -> some View {
        modifier(LiquidGlassSurface(
            shape: AnyShape(RoundedRectangle(cornerRadius: radius, style: .continuous)),
            tint: tint, level: 1))
    }

    func liquidGlassCapsule(tint: Color? = nil, veil: Color? = nil) -> some View {
        modifier(LiquidGlassSurface(shape: AnyShape(Capsule(style: .continuous)),
                                    tint: tint, veil: veil, level: 2))
    }
}

private struct GlassCardModifier: ViewModifier {
    var radius: CGFloat
    func body(content: Content) -> some View {
        content.liquidGlassCard(radius)
    }
}

private struct ConcentricCardModifier: ViewModifier {
    func body(content: Content) -> some View {
        content.liquidGlassCard(8)
    }
}

private extension View {
    func concentricCard() -> some View {
        modifier(ConcentricCardModifier())
    }
    func glassCard(_ radius: CGFloat) -> some View {
        modifier(GlassCardModifier(radius: radius))
    }
}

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
                .contentTransition(.numericText())
                .animation(Motion.smooth(0.22), value: value)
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
        let warnLogs = recent.filter(isWarn)
        let notReady = status.upstreams.filter { $0.enabled && !$0.ready }
        let queued = status.upstreams.reduce(0) { $0 + $1.qlen } + (status.process_qlen ?? 0)
        let running = status.upstreams.reduce(0) { $0 + $1.active } + (status.process_active ?? 0)
        let serverConsecutive = status.health?.reasons?
            .filter { $0.code == "CONSECUTIVE_FAILURES" }
            .map { $0.count ?? 0 }.max() ?? 0
        var consecutiveFailures = serverConsecutive
        if status.health == nil {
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
        return HubHealth(level: .ok, reasons: yellow)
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

func shortAppName(_ s: String) -> String {
    ClientCatalog.shortAppName(s)
}

let appDisplayName = shortAppName("AIO MCP Manager")

func ideKey(_ clientName: String) -> String? {
    ClientCatalog.key(for: clientName)
}

func isDownstreamClient(_ client: String) -> Bool {
    ClientCatalog.isVisibleDownstream(client)
}

func ideDisplayName(_ client: String) -> String {
    ClientCatalog.displayName(for: client, unknownLabel: T("client.unknown"))
}

func normUpstream(_ s: String) -> String {
    s.replacingOccurrences(of: "-", with: "_").lowercased()
}

/// 2026-12-04 审查 P2-5：旧实现每判一条就新建一个 DateFormatter——上游详情页每次渲染都要对
private enum TodayStamp {
    private static let fmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()
    private static var cached = ""
    private static var cachedAt = 0.0

    static func prefix() -> String {
        let now = Date()
        let t = now.timeIntervalSince1970
        if cached.isEmpty || t - cachedAt > 30 {
            cached = fmt.string(from: now)
            cachedAt = t
        }
        return cached
    }
}

private func isToday(_ e: LogEvent) -> Bool {
    e.ts.hasPrefix(TodayStamp.prefix())
}

/// 2026-12-04 审查 P3-1：旧第三项写死 `/Users/pcrzot/...` 开发者绝对路径——分发的 .app
private func loadBundledPNG(_ resource: String) -> NSImage? {
    let devURL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .appendingPathComponent("Resources/\(resource).png")
    let candidates = [
        Bundle.main.url(forResource: resource, withExtension: "png"),
        Bundle.main.url(forResource: resource, withExtension: "png", subdirectory: "Resources"),
        devURL,
    ]
    for url in candidates.compactMap({ $0 }) {
        if let image = NSImage(contentsOf: url) { return image }
    }
    return nil
}

private struct IDEIcon: View {
    @Environment(\.colorScheme) private var scheme

    let key: String
    let label: String
    let online: Bool
    var size: CGFloat = 22
    var showsHelp: Bool = true
    var fitSlot: Bool = false

    private static let pngs: [String: NSImage?] = Dictionary(
        uniqueKeysWithValues: IDEIconStyle.allResourceNames.map { ($0, loadBundledPNG($0)) })

    var body: some View {
        let descriptor = IDEIconStyle.descriptor(for: key)
        let resource = scheme == .dark ? (descriptor.dark ?? descriptor.light) : descriptor.light
        let icon = Group {
            if let name = resource, let image = Self.pngs[name] ?? nil {
                Image(nsImage: image)
                    .resizable().aspectRatio(contentMode: .fit)
                    .frame(width: fitSlot ? size : IDEIconStyle.visualSize(key: key, slot: size),
                           height: fitSlot ? size : IDEIconStyle.visualSize(key: key, slot: size))
                    .frame(width: size, height: size)
                    .grayscale(online ? 0 : 1)
                    .opacity(online ? 1 : 0.45)
            } else {
                Image(systemName: descriptor.symbol)
                    .font(.system(size: size * 0.68, weight: .medium))
                    .foregroundStyle(online ? ideTint(key) : Color.secondary.opacity(0.45))
                    .frame(width: size, height: size)
            }
        }
        if showsHelp {
            icon.help("\(label) · \(online ? "online" : "offline")")
        } else {
            icon
        }
    }
}

private func upstreamSymbol(_ name: String) -> String? {
    switch normUpstream(name) {
    case "desktop_commander": return "folder"
    case "motrix": return "arrow.down.to.line"
    case "sop_minimal_fix": return "hammer"
    case "github": return "chevron.left.forwardslash.chevron.right"
    case "everything_search": return "magnifyingglass"
    case "appintent", "app_intent": return "sparkles.square.filled.on.square"
    case "secretcli": return "key.fill"
    case "title-refresh", "title_refresh": return "character.cursor.ibeam"
    case "kimi_cu_browser": return "globe"
    case "pandoc": return "doc.on.doc.fill"
    case "apple_shortcuts", "apple-shortcuts": return "sparkles"
    default: return nil
    }
}

private func upstreamSymbolTint(_ name: String) -> Color {
    switch normUpstream(name) {
    case "sop_minimal_fix": return .orange
    case "everything_search": return .blue
    case "appintent", "app_intent": return .blue
    case "title-refresh", "title_refresh": return .purple
    case "secretcli": return .yellow
    case "pandoc": return .teal
    case "apple_shortcuts", "apple-shortcuts": return .pink
    default: return .secondary
    }
}

private struct UpstreamIcon: View {
    @Environment(\.colorScheme) private var scheme

    let name: String
    var size: CGFloat = 28

    private static let kimiIcon: NSImage? = loadBundledPNG("ide-kimi")
    private static let githubMark: NSImage? = loadBundledPNG("github-mark")
    private static let motrixIcon: NSImage? = loadBundledPNG("motrix-icon")
    private static let desktopCommanderIcon: NSImage? = loadBundledPNG("desktop-commander-color")
    private static let appIntentIcon: NSImage? = loadBundledPNG("appintent")
    private static let kimiIconDark: NSImage? = loadBundledPNG("ide-kimi-dark")
    private static let motrixIconDark: NSImage? = loadBundledPNG("motrix-icon-dark")
    private static let desktopCommanderIconDark: NSImage? = loadBundledPNG("desktop-commander-color-dark")
    private static let appIntentIconDark: NSImage? = loadBundledPNG("appintent-dark")

    private static func officialImage(for name: String, dark: Bool) -> NSImage? {
        switch normUpstream(name) {
        case "kimi_cu_browser": return dark ? kimiIconDark : kimiIcon
        case "motrix": return dark ? motrixIconDark : motrixIcon
        case "desktop_commander": return dark ? desktopCommanderIconDark : desktopCommanderIcon
        case "appintent", "app_intent": return dark ? appIntentIconDark : appIntentIcon
        default: return nil
        }
    }

    var body: some View {
        Group {
            if normUpstream(name) == "session_hub" {
                AIOMMark(size: size)
            } else if normUpstream(name) == "github", let mark = Self.githubMark {
                Image(nsImage: mark)
                    .resizable()
                    .renderingMode(.template)
                    .foregroundStyle(.primary)
                    .aspectRatio(contentMode: .fit)
            } else if let image = Self.officialImage(for: name, dark: scheme == .dark) {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
            } else if let symbol = upstreamSymbol(name) {
                Image(systemName: symbol)
                    .font(.system(size: size * 0.61, weight: .medium))
                    .foregroundStyle(upstreamSymbolTint(name))
            } else {
                AIOMMark(size: size)
            }
        }
        .frame(width: size, height: size)
    }
}

private func copyText(_ text: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
}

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
            close(fd)
            shouldReconnect = true
        }
        lock.unlock()
        if shouldReconnect { scheduleReconnect(generation: generation) }
    }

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

    /// 单次请求的等待预算。2026-12-04 审查 P3-6：原先所有调用共用 15 秒，
    static func timeout(for method: String) -> TimeInterval {
        switch method {
        case "admin/set_enabled", "admin/kill_switch", "admin/set_upstream_tools_enabled",
             "admin/set_tools_enabled":
            return 45
        case "tools/call":
            return 75
        default:
            return 15
        }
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
            DispatchQueue.global().asyncAfter(deadline: .now() + Self.timeout(for: method)) { [weak self] in
                guard let self else { return }
                self.lock.lock()
                let cb = self.pending.removeValue(forKey: id)
                self.lock.unlock()
                if let cb { DispatchQueue.main.async { cb(["error": ["message": T("hub.timeout")]]) } }
            }
        }
    }
}

struct ContentView: View {
    @Environment(\.controlActiveState) private var controlActiveState
    @StateObject private var client = HubClient()
    @StateObject private var i18n = LangState()
    @State private var status: HubStatus?
    @State private var groups: [String: [ToolItem]] = [:]
    @State private var limitConcurrencyByUpstream: [String: Int] = [:]
    @State private var lastStatusData = Data()
    @State private var lastToolsData = Data()
    @State private var refreshError: String?
    @State private var refreshSeq = 0
    @State private var frameAnimating = false
    @State private var didBootstrap = false
    @State private var detailSizeBox = ContentSizeBox()
    @State private var resizeResetBox = ResizeResetBox()
    @State private var clientCallsScanSeq = 0
    @State private var clientCallsTick = 0
    @State private var logsScanSeq = 0
    @State private var selected: String? = HomeKey.id
    @AppStorage("aio.pinnedUpstreams") private var pinnedRaw: String = ""
    @State private var swipedRow: String?
    @State private var pendingDelete: UpstreamInfo?
    @State private var deleteNotice: String = ""
    @State private var rowOffsets: [String: CGFloat] = [:]
    @State private var removedNames: Set<String> = []
    @State private var scrollMonitor: Any?
    @State private var rowFrames: [String: CGRect] = [:]
    @State private var rightAccum: [String: CGFloat] = [:]
    @State private var finalizeWork: [String: DispatchWorkItem] = [:]
    @State private var swipeRow: String?
    @State private var swipeCooldownUntil: Date = .distantPast
    @State private var lastScrollAt: Date = .distantPast
    @State private var swipeSpent = false
    @Namespace private var sidebarSelection
    @State private var navHistory: [String] = []
    @State private var logs: [LogEvent] = []
    @State private var clientCalls: [LogTail.ClientCall] = []
    @State private var showAddMCP = false
    @State private var ideNow = Date()
    @State private var expandedIDE: String?
    @State private var deviceModel = ""
    @State private var statusTimer: Timer?
    @State private var logTimer: Timer?
    @State private var ideTimer: Timer?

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

let ideOnlineWindow: Double = 300
let ideHideWindow: Double = 1800

/// 2026-12-04 审查 P2-6：同一份聚合在一次渲染里被引用 5 处（空态判断、ForEach、每枚图标的
private static var downstreamCache: (key: String, value: [DownstreamIDE])?
private static var historicalTools: [String: String] = [:]
private static var historicalToolStamp = ""

private var downstreamIDEs: [DownstreamIDE] {
    let stamp = Int(ideNow.timeIntervalSince1970)
    let key = "\(stamp)|\(clientCalls.count)|\(clientCalls.first?.epoch ?? 0)"
        + "|\(clientCalls.last?.epoch ?? 0)"
    if let cached = Self.downstreamCache, cached.key == key { return cached.value }
    let value = Self.aggregateDownstreamIDEs(clientCalls: clientCalls, now: Double(stamp),
                                             onlineWindow: ideOnlineWindow,
                                             hideWindow: ideHideWindow)
    Self.downstreamCache = (key, value)
    return value
}

private var activeDownstreamPresence: [DownstreamPresence] {
    (status?.active_clients ?? []).compactMap { item in
        guard let raw = ClientCatalog.preferredRawName(clientName: item.client_name,
                                                       appName: item.app_name),
              isDownstreamClient(raw), let key = ideKey(raw) else { return nil }
        return DownstreamPresence(key: key, name: ideDisplayName(raw),
                                  initializedAt: item.initialized_at
                                    ?? Date().timeIntervalSince1970)
    }
}

private var visibleDownstreamIDEs: [DownstreamIDE] {
    DownstreamVisibility.topVisible(history: downstreamIDEs,
                                  presence: activeDownstreamPresence,
                                  now: ideNow.timeIntervalSince1970,
                                  onlineWindow: ideOnlineWindow,
                                  hideWindow: ideHideWindow)
}

private static func aggregateDownstreamIDEs(clientCalls: [LogTail.ClientCall],
                                           now: Double,
                                           onlineWindow: Double,
                                           hideWindow: Double) -> [DownstreamIDE] {
    var ups: [String: Set<String>] = [:]
    var names: [String: String] = [:]
    var last: [String: Double] = [:]
    var latestTools: [String: String] = [:]
    var toolLastSeen: [String: [String: Double]] = [:]
    for e in clientCalls {
        guard isDownstreamClient(e.client), let key = ideKey(e.client) else { continue }
        let up = normUpstream(e.upstream)
        if !up.isEmpty, up != "native", up != "unknown" {
            ups[key, default: []].insert(up)
        }
        if names[key] == nil {
            names[key] = ideDisplayName(e.client)
        }
        if !e.tool.isEmpty {
            latestTools[key] = e.epoch >= (last[key] ?? -1) ? e.tool : latestTools[key]
            toolLastSeen[key, default: [:]][e.tool] = max(e.epoch, toolLastSeen[key]?[e.tool] ?? 0)
        }
        last[key] = max(last[key] ?? 0, e.epoch)
    }
    for (key, tool) in historicalTools where latestTools[key] == nil {
        latestTools[key] = tool
    }
    return Set(ups.keys).union(last.keys).map { key in
        DownstreamIDE(key: key, name: names[key] ?? key,
                      upstreams: ups[key].map { Array($0).sorted() } ?? [],
                      lastCall: last[key] ?? 0,
                      latestTool: latestTools[key],
                      recentTools: DownstreamToolHistory.recentTools(toolLastSeen[key] ?? [:]))
    }
    .sorted { a, b in
        let aOn = a.lastCall > 0 && now - a.lastCall <= onlineWindow
        let bOn = b.lastCall > 0 && now - b.lastCall <= onlineWindow
        if aOn != bOn { return aOn }
        if a.lastCall != b.lastCall { return a.lastCall > b.lastCall }
        return a.name.localizedStandardCompare(b.name) == .orderedAscending
    }
}

    var body: some View {
        ZStack {
            NavigationSplitView(columnVisibility: .constant(.all)) {
                sidebar
            } detail: {
                detail
            }
            .navigationSplitViewStyle(.balanced)
        }
        .id(i18n.lang)
        .containerBackground(.clear, for: .window)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("aio.window.root")
        .accessibilityLabel(Text(appDisplayName))
        .frame(idealWidth: 1100, maxWidth: .infinity,
               idealHeight: 820, maxHeight: .infinity)
        .background(WindowSizeNormalizer())
        .toolbar(removing: .sidebarToggle)
        .onAppear {
            guard !didBootstrap else { return }
            didBootstrap = true
            selected = HomeKey.id
            refresh()
            refreshLogs()
            startTimers()
            installScrollMonitor()
        }
        .onDisappear {
            stopTimers()
            if let m = scrollMonitor { NSEvent.removeMonitor(m); scrollMonitor = nil }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResizeNotification)
            .compactMap { $0.object as? NSWindow }
            .filter { $0.identifier?.rawValue == AppDelegate.mainWindowIdentifier }) { _ in
            frameAnimating = true
            resizeResetBox.schedule { frameAnimating = false }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            ideNow = Date()
            refreshClientCalls()
            refreshLogs()
            refresh()
        }
        .sheet(isPresented: $showAddMCP) { AddMCPSheet() }
        .alert(T("delete.title"), isPresented: Binding(
            get: { pendingDelete != nil },
            set: { if !$0 { pendingDelete = nil } }
        )) {
            Button(T("delete.confirm"), role: .destructive) { performDelete() }
            Button(T("cancel"), role: .cancel) { pendingDelete = nil }
        } message: {
            Text(T("delete.body", pendingDelete?.displayLabel ?? ""))
        }
    }

    private var sidebarDownstreamDock: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 0) {
                Color.clear.frame(width: SidebarGrid.dotSlot, height: 1)
                Image(systemName: deviceSymbol)
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(Color.green)
                    .help(T("downstream.device", deviceModel.isEmpty ? "Mac" : deviceModel))
                    .frame(width: SidebarGrid.iconSlot, alignment: .center)
                    .accessibilityIdentifier("aio.sidebar.device")
                    .accessibilityLabel(Text(T("downstream.device", deviceModel.isEmpty ? "Mac" : deviceModel)))
                Color.clear.frame(width: SidebarGrid.textGap, height: 1)
                Text(T("downstream.sidebar"))
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
            .padding(.leading, 8).padding(.trailing, 8)

            if visibleDownstreamIDEs.isEmpty {
                Text(T("downstream.empty"))
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                    .padding(.leading, SidebarGrid.rowInset + SidebarGrid.dotSlot
                             + SidebarGrid.iconSlot + SidebarGrid.textGap)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 0) {
                        ForEach(0..<DownstreamDockLayout.slotCount, id: \.self) { slot in
                            Group {
                                if slot < visibleDownstreamIDEs.count {
                                    downstreamDockButton(visibleDownstreamIDEs[slot])
                                } else {
                                    Color.clear
                                }
                            }
                            .frame(width: IDEIconStyle.squareDisplaySize,
                                   height: IDEIconStyle.squareDisplaySize)
                            if slot < DownstreamDockLayout.slotCount - 1 {
                                Spacer(minLength: 0)
                            }
                        }
                    }
                    .padding(.horizontal, SidebarGrid.dockTextInset)
                    .frame(height: 32)
                    if let d = displayedIDE {
                        VStack(alignment: .leading, spacing: 7) {
                            Text(d.name)
                                .font(.system(size: 12, weight: .semibold))
                                .lineLimit(1)
                                .minimumScaleFactor(0.7)
                                .fixedSize()
                                .foregroundStyle(ideIsOnline(d) ? Color.primary : Color.secondary.opacity(0.55))
                                .frame(height: 18)
                                .opacity(ideIsOnline(d) ? 1 : 0.65)
                            HStack(spacing: 8) {
                                let tools = Array((d.recentTools.isEmpty ? [d.latestTool].compactMap { $0 } : d.recentTools).prefix(2))
                                ForEach(0..<2, id: \.self) { index in
                                    HStack(spacing: 2) {
                                        if index < tools.count {
                                            Image(systemName: "arrow.turn.down.right")
                                                .font(.system(size: 9, weight: .semibold))
                                                .foregroundStyle(.secondary)
                                        }
                                        Text(index < tools.count ? tools[index] : "—")
                                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                                            .foregroundStyle(index < tools.count
                                                             ? HierarchicalShapeStyle.secondary
                                                             : HierarchicalShapeStyle.tertiary)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                            .help(index < tools.count ? tools[index] : "")
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                }
                            }
                        }
                        .padding(.top, 2)
                        .padding(.leading, SidebarGrid.dockTextInset)
                        .padding(.trailing, 20)
                        .transition(.opacity)
                    }
                }
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .liquidGlassCard(8)
            }
        }
        .padding(.vertical, 2)
        .onAppear(perform: loadDeviceModel)
    }

    private func downstreamDockButton(_ d: DownstreamIDE) -> some View {
        let online = ideIsOnline(d)
        let showing = displayedIDE?.key == d.key
        return Button {
            expandedIDE = d.key
        } label: {
            IDEIcon(key: d.key, label: d.name, online: online, size: 28)
                .frame(width: IDEIconStyle.squareDisplaySize,
                       height: IDEIconStyle.squareDisplaySize)
        }
        .buttonStyle(.plain)
        .help("\(d.name) · \(online ? "online" : "offline")")
        .accessibilityLabel(Text(d.name))
        .accessibilityIdentifier("aio.sidebar.downstream.\(d.key)")
        .accessibilityValue(Text(online ? T("connected") : T("disconnected")))
        .accessibilityAddTraits(showing ? AccessibilityTraits.isSelected : AccessibilityTraits())
    }

    private func ideIsOnline(_ d: DownstreamIDE) -> Bool {
        d.present || (d.lastCall > 0 && ideNow.timeIntervalSince1970 - d.lastCall <= ideOnlineWindow)
    }

    /// 2026-12-04 审查 P3-8：过去手选项一旦掉出 30 分钟隐藏窗就直接返回 nil——胶囊整块信息
    private var displayedIDE: DownstreamIDE? {
        if let key = expandedIDE, let picked = visibleDownstreamIDEs.first(where: { $0.key == key }) {
            return picked
        }
        return visibleDownstreamIDEs.first(where: { ideIsOnline($0) && Self.hasDisplayData($0) })
            ?? visibleDownstreamIDEs.first(where: { ideIsOnline($0) })
            ?? visibleDownstreamIDEs.first
    }

    private static func hasDisplayData(_ d: DownstreamIDE) -> Bool {
        !d.recentTools.isEmpty || d.latestTool != nil || !d.upstreams.isEmpty
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 8) {
                Button {
                    navigate(to: HomeKey.id)
                } label: {
                    HStack(alignment: .center, spacing: 0) {
                        Circle()
                            .fill(health.color)
                            .frame(width: 8, height: 8)
                            .frame(width: SidebarGrid.dotSlot, alignment: .center)
                        AIOMMark(size: 28)
                            .frame(width: 28, height: 28)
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
                .accessibilityIdentifier("aio.sidebar.home")
                .accessibilityLabel(Text(appDisplayName))
                .accessibilityValue(Text(health.title))
                .accessibilityHint(Text(health.helpText))
            }
            .padding(.top, 9.5)
            .padding(.leading, 8)

            HStack(alignment: .center, spacing: 6) {
                Text(T("upstreams"))
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1).minimumScaleFactor(0.7)
                Spacer(minLength: 2)
                Button { showAddMCP = true } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Color.white)
                        .frame(width: 36, height: 36)
                        .contentShape(Circle())
                        .glassEffect(.regular.tint(controlActiveState == .key ? Brand.blue : Color.gray)
                                        .interactive(), in: .circle)
                }
                .buttonStyle(.plain)
                .help(T("add.help"))
                .accessibilityIdentifier("aio.sidebar.add")
                .accessibilityLabel(Text(T("add.help")))
            }
            .padding(.leading, SidebarGrid.rowInset + SidebarGrid.dotSlot
                     + SidebarGrid.iconSlot + SidebarGrid.textGap)
            .padding(.trailing, 0)
            .padding(.top, 7.5)

            if !deleteNotice.isEmpty {
                Text(deleteNotice)
                    // 2026-12-13 复审 R4：元数据文字下限 11pt。
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .padding(.horizontal, 8)
                    .task(id: deleteNotice) {
                        try? await Task.sleep(nanoseconds: 4_000_000_000)
                        if !Task.isCancelled { deleteNotice = "" }
                    }
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(sortedUpstreams(status?.upstreams ?? [])) { up in
                        sidebarUpstreamRow(up)
                    }
                }
                .animation(Motion.spring(duration: 0.34, bounce: 0.16), value: pinnedRaw)
            }
            .frame(minHeight: 120)
            .scrollIndicators(.hidden)
            .onScrollPhaseChange { _, phase in
                RefreshGate.setScrolling(phase != .idle)
            }
            .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.y } action: { _, _ in
                RefreshGate.noteScrollActivity()
            }

            sidebarDownstreamDock

            HStack(spacing: 6) {
                langButton(.zh)
                langButton(.en)
            }
        }
        .padding(12)
        .background {
            SidebarGlassBackground().ignoresSafeArea(edges: .top)
        }
        .overlay(alignment: .topTrailing) {
            // 2026-12-13 审查：首页且无历史时这颗钮原来照常亮着、点下去什么也不发生
            toolbarCircleButton(symbol: "chevron.left", help: T("back"),
                                identifier: "aio.toolbar.back",
                                dimmed: !canGoBack) { goBack() }
                .disabled(!canGoBack)
                .padding(.trailing, 12)
                .padding(.top, 10.75)
                .ignoresSafeArea(edges: .top)
        }
        .navigationSplitViewColumnWidth(min: 264, ideal: 264, max: 264)
    }

    private func toolbarCircleButton(symbol: String, help: String,
                                     identifier: String,
                                     dimmed: Bool = false,
                                     action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 17, weight: .semibold))
                .offset(x: 1)
                .frame(width: 36, height: 36)
                .clipShape(Circle())
                .contentShape(Circle())
                .glassEffect(.regular.interactive(), in: .circle)
        }
        .buttonStyle(.plain)
        // 2026-12-13 审查 C18：原实现只给箭头图标加 opacity，玻璃盘面在 opacity
        .opacity(dimmed ? 0.45 : 1)
        .help(help)
        .accessibilityLabel(Text(help))
        .accessibilityIdentifier(identifier)
    }

    /// 2026-12-04 审查 P2-7：三个定时器过去无条件跑——2 秒拉 status/tools、3 秒读整窗日志、
    private func startTimers() {
        stopTimers()
        statusTimer = Timer(timeInterval: 2, repeats: true) { _ in
            guard NSApp.isActive, !Self.windowIsResizing, !RefreshGate.isPaused else { return }
            self.refresh()
        }
        logTimer = Timer(timeInterval: 3, repeats: true) { _ in
            guard NSApp.isActive, !Self.windowIsResizing, !RefreshGate.isPaused else { return }
            self.refreshLogs()
        }
        ideTimer = Timer(timeInterval: 1, repeats: true) { _ in
            guard NSApp.isActive, !Self.windowIsResizing, !RefreshGate.isPaused else { return }
            self.tickIDE()
        }
        for timer in [statusTimer, logTimer, ideTimer].compactMap({ $0 }) {
            RunLoop.main.add(timer, forMode: .common)
        }
    }

    private static var windowIsResizing: Bool {
        NSApp.windows.contains { $0.inLiveResize }
    }

    private func stopTimers() {
        statusTimer?.invalidate(); statusTimer = nil
        logTimer?.invalidate(); logTimer = nil
        ideTimer?.invalidate(); ideTimer = nil
    }

    private func tickIDE() {
        let now = Date().timeIntervalSince1970
        let nextFlip = downstreamIDEs
            .flatMap { [$0.lastCall + ideOnlineWindow, $0.lastCall + ideHideWindow] }
            .filter { $0 > now }
            .min()
        // 2026-12-13 审查 C1：原条件 `nextFlip == nil` 在无下游时每 tick 都推进
        if let flip = nextFlip, now >= flip - 1 {
            ideNow = Date()
        }
        clientCallsTick &+= 1
        if clientCallsTick % 3 == 0 {
            refreshClientCalls()
        }
    }

    private func navigate(to target: String?) {
        guard let target, target != selected else { return }
        RefreshGate.pause(0.6)
        if let cur = selected { navHistory.append(cur) }
        if navHistory.count > 50 { navHistory.removeFirst(navHistory.count - 50) }
        withAnimation(Motion.spring(duration: 0.34, bounce: 0.24)) {
            selected = target
        }
    }

    private var canGoBack: Bool {
        if !navHistory.isEmpty { return true }
        return (selected ?? HomeKey.id) != HomeKey.id
    }

    private func goBack() {
        while let last = navHistory.popLast() {
            if last != selected {
                withAnimation(Motion.spring(duration: 0.34, bounce: 0.24)) {
                    selected = last
                }
                return
            }
        }
        if selected != HomeKey.id {
            withAnimation(Motion.spring(duration: 0.34, bounce: 0.24)) {
                selected = HomeKey.id
            }
        }
    }

    private var health: HubHealth {
        Health.evaluate(status: status, logs: logs)
    }

    @ViewBuilder
    private var detail: some View {
        GeometryReader { geo in
            let safeTop = geo.safeAreaInsets.top
            let safeBottom = geo.safeAreaInsets.bottom
            let isHome = (selected ?? HomeKey.id) == HomeKey.id
            ZStack(alignment: .topLeading) {
                HomeDashboard(client: client, status: status, logs: logs, clientCalls: clientCalls,
                              connected: client.connected, lastError: client.lastError,
                              refreshError: refreshError,
                              onRefresh: { done in refresh(completion: done) },
                              onRefreshLogs: { refreshLogs() },
                              onSelectUpstream: { navigate(to: $0) })
                    .frame(width: frameAnimating ? max(0, detailSizeBox.size.width - 24) : nil,
                           height: frameAnimating ? detailSizeBox.size.height : nil)
                    .padding(.horizontal, 12)
                    .padding(.top, WindowLayout.detailTopInset(safeAreaTop: safeTop))
                    .padding(.bottom, WindowLayout.detailBottomInset(safeAreaBottom: safeBottom))
                    .opacity(isHome ? 1 : 0)
                    .allowsHitTesting(isHome)
                    .accessibilityHidden(!isHome)
                if !isHome, let name = selected {
                    if let up = status?.upstreams.first(where: { $0.name == name }) {
                        UpstreamDetail(client: client, up: up, oauth: status?.oauth[name],
                                       tools: groups[name] ?? [],
                                       http: status?.http, logs: logs,
                                       globalMax: status?.global_max_concurrency,
                                       limitConcurrency: Binding(
                                        get: { self.limitConcurrencyByUpstream[up.name] },
                                        set: { self.limitConcurrencyByUpstream[up.name] = $0 }),
                                       onChanged: { refresh() })
                            .frame(width: max(0, geo.size.width - 24), alignment: .leading)
                            .padding(.horizontal, 12)
                            .padding(.top, WindowLayout.detailTopInset(safeAreaTop: safeTop))
                            .padding(.bottom, WindowLayout.detailBottomInset(safeAreaBottom: safeBottom))
                    } else {
                        VStack(spacing: 10) {
                            Image(systemName: "exclamationmark.triangle")
                                .font(.system(size: 26))
                                .foregroundStyle(.orange)
                            Text(T("detail.missing", name))
                                .font(.system(size: 13, weight: .semibold))
                            Text(T("detail.missing_hint"))
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                            Button(T("refresh")) { refresh() }
                                .buttonStyle(.glassProminent)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            }
            .onGeometryChange(for: CGSize.self) { $0.size } action: { detailSizeBox.size = $0 }
        }
        .frame(minWidth: 800, maxWidth: .infinity)
        .background(Brand.cardFill.ignoresSafeArea(edges: .top))
        .containerShape(RoundedRectangle(cornerRadius: 17, style: .continuous))
    }

    private func finalizeRow(_ name: String, base: CGFloat) {
        let rightAmount = rightAccum[name] ?? 0
        rightAccum[name] = 0
        let current = rowOffsets[name] ?? 0
        swipeSpent = true
        swipeCooldownUntil = Date().addingTimeInterval(0.35)
        if base >= -1, rightAmount > 8 {
            withAnimation(Motion.spring(duration: 0.34, bounce: 0.16)) {
                rowOffsets[name] = 0
            }
            togglePin(name)
            return
        }
        let open = current < -46
        withAnimation(Motion.spring(duration: 0.28, bounce: 0.12)) {
            for key in rowOffsets.keys where key != name { rowOffsets[key] = 0 }
            rowOffsets[name] = open ? -92 : 0
        }
        swipedRow = open ? name : nil
    }

    private func installScrollMonitor() {
        guard scrollMonitor == nil else { return }
        scrollMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { event in
            let fingerDx = event.scrollingDeltaX
            let now = Date()
            let sinceLast = now.timeIntervalSince(lastScrollAt)
            lastScrollAt = now
            let noPhase = event.phase == []
            if event.phase == .began || (noPhase && sinceLast > 0.5) {
                swipeRow = nil
                swipeSpent = false
                rightAccum.removeAll()
            }
            if swipeSpent { return event }
            guard now > swipeCooldownUntil,
                  abs(fingerDx) > 1.0,
                  abs(fingerDx) > abs(event.scrollingDeltaY) * 1.2 else { return event }
            guard let win = NSApp.keyWindow else { return event }
            let p = win.convertPoint(fromScreen: NSEvent.mouseLocation)
            let pt = CGPoint(x: p.x, y: win.frame.height - p.y)
            let name: String
            if let locked = swipeRow {
                name = locked
            } else if let hit = rowFrames.first(where: { $0.value.contains(pt) })?.key {
                name = hit
                swipeRow = hit
            } else {
                return event
            }
            if swipedRow == name, fingerDx > 1 {
                withAnimation(Motion.spring(duration: 0.28, bounce: 0.12)) {
                    rowOffsets[name] = 0
                }
                swipedRow = nil
                swipeSpent = true
                swipeCooldownUntil = now.addingTimeInterval(0.35)
                return nil
            }
            let base = rowOffsets[name] ?? 0
            let next = min(28, max(-96, base + fingerDx))
            rowOffsets[name] = next
            if next >= -1, fingerDx > 0 {
                let acc = (rightAccum[name] ?? 0) + fingerDx
                rightAccum[name] = acc
                if acc >= 30 {
                    rightAccum[name] = 0
                    finalizeWork[name]?.cancel()
                    finalizeWork[name] = nil
                    swipeSpent = true
                    swipeCooldownUntil = now.addingTimeInterval(0.35)
                    withAnimation(Motion.spring(duration: 0.34, bounce: 0.16)) {
                        rowOffsets[name] = 0
                    }
                    togglePin(name)
                    return nil
                }
            }
            let ending = event.phase == .ended || event.phase == .cancelled
                || !event.momentumPhase.isEmpty
            if ending {
                finalizeWork[name]?.cancel()
                finalizeWork[name] = nil
                finalizeRow(name, base: base)
            } else {
                finalizeWork[name]?.cancel()
                let work = DispatchWorkItem { finalizeRow(name, base: base) }
                finalizeWork[name] = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.06, execute: work)
            }
            return nil
        }
    }

    private var pinnedNames: [String] {
        pinnedRaw.split(separator: ",").map(String.init).filter { !$0.isEmpty }
    }

    private func togglePin(_ name: String) {
        var list = pinnedNames
        if let i = list.firstIndex(of: name) { list.remove(at: i) } else { list.append(name) }
        withAnimation(Motion.spring(duration: 0.34, bounce: 0.16)) {
            rowOffsets[name] = 0
            swipedRow = nil
            pinnedRaw = list.joined(separator: ",")
        }
    }

    private func sortedUpstreams(_ all: [UpstreamInfo]) -> [UpstreamInfo] {
        let all = all.filter { !removedNames.contains($0.name) }
        let pins = pinnedNames
        let head = pins.compactMap { n in all.first { $0.name == n } }
        let rest = all.filter { !pins.contains($0.name) }
            .sorted { $0.displayLabel.localizedStandardCompare($1.displayLabel) == .orderedAscending }
        return head + rest
    }

    private func swipeCircle(symbol: String, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(Color.white)
                .frame(width: 34, height: 34)
                .background(Circle().fill(tint))
        }
        .buttonStyle(.plain)
    }

    private func performDelete() {
        guard let up = pendingDelete else { return }
        pendingDelete = nil
        do {
            let backup = try UpstreamConfigStore.deleteEntry(name: up.name)
            deleteNotice = T("delete.done", up.displayLabel, backup)
            removedNames.insert(up.name)
            rowOffsets[up.name] = 0
            swipedRow = nil
            refresh()
        } catch {
            deleteNotice = T("delete.failed", error.localizedDescription)
        }
    }

    private func sidebarUpstreamRow(_ up: UpstreamInfo) -> some View {
        let isSelected = selected == up.name
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        let offset = rowOffsets[up.name] ?? (swipedRow == up.name ? -92 : 0)
        let revealed = offset < -8
        let pinned = pinnedNames.contains(up.name)
        return ZStack(alignment: .trailing) {
            HStack(spacing: 10) {
                swipeCircle(symbol: pinned ? "pin.slash.fill" : "pin.fill", tint: .blue) {
                    togglePin(up.name)
                    swipedRow = nil
                }
                .accessibilityLabel(Text(pinned ? T("a11y.unpin") : T("a11y.pin")))
                swipeCircle(symbol: "trash.fill", tint: .red) {
                    pendingDelete = up
                    swipedRow = nil
                }
                .accessibilityLabel(Text(T("a11y.delete")))
            }
            .padding(.trailing, 10)
            .frame(width: max(0, -offset), alignment: .trailing)
            .clipped()
            .allowsHitTesting(revealed)

            HStack(alignment: .center, spacing: 0) {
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
                        sideTag(T("policy." + up.mode), width: 54)
                    }
                }
                Spacer(minLength: 0)
                if pinned {
                    Image(systemName: "pin.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .padding(.trailing, 4)
                }
                if up.qlen + up.active > 0 {
                    Text("\(up.qlen + up.active)")
                        .font(.system(size: 11))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background {
                if isSelected {
                    shape.fill(Color(nsColor: .unemphasizedSelectedContentBackgroundColor))
                        .matchedGeometryEffect(id: "sidebar-selection", in: sidebarSelection)
                }
            }
            .contentShape(shape)
            .onTapGesture { navigate(to: up.name) }
        .accessibilityElement(children: .combine)
        .accessibilityRespondsToUserInteraction(true)
        .accessibilityIdentifier("aio.sidebar.upstream.\(up.name)")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { navigate(to: up.name) }
        .accessibilityLabel(Text(up.displayLabel))
        .accessibilityValue(Text(sidebarStatus(up)))
        .accessibilityHint(Text(T("upstream.help", up.displayLabel)))
        .background(GeometryReader { p in
            Color.clear
                .onAppear { rowFrames[up.name] = p.frame(in: .global) }
                .onChange(of: p.frame(in: .global)) { _, new in
                    if swipeRow == nil || swipeSpent { rowFrames[up.name] = new }
                }
        })
        .offset(x: offset)
        .highPriorityGesture(
            DragGesture(minimumDistance: 16)
                .onChanged { value in
                    let base: CGFloat = (swipedRow == up.name) ? -92 : 0
                    let next = min(0, max(-96, base + value.translation.width))
                    rowOffsets[up.name] = next
                }
                .onEnded { value in
                    let predicted = value.predictedEndTranslation.width
                    let wasOpen = (swipedRow == up.name)
                    if wasOpen {
                        withAnimation(Motion.spring(duration: 0.28, bounce: 0.12)) {
                            rowOffsets[up.name] = 0
                        }
                        swipedRow = nil
                        return
                    }
                    let base: CGFloat = 0
                    let end = base + value.translation.width
                    if end > 24 || predicted > 60 {
                        withAnimation(Motion.spring(duration: 0.34, bounce: 0.16)) {
                            rowOffsets[up.name] = 0
                        }
                        togglePin(up.name)
                        return
                    }
                    let willOpen = predicted < -60 || end < -46
                    if willOpen {
                        withAnimation(Motion.spring(duration: 0.28, bounce: 0.12)) {
                            for key in rowOffsets.keys where key != up.name {
                                rowOffsets[key] = 0
                            }
                            rowOffsets[up.name] = -92
                        }
                        swipedRow = up.name
                    } else {
                        withAnimation(Motion.spring(duration: 0.28, bounce: 0.12)) {
                            rowOffsets[up.name] = 0
                        }
                        swipedRow = nil
                    }
                }
        )
        }
    }

    private func sidebarStatus(_ up: UpstreamInfo) -> String {
        var parts = [T("upstream.tools", up.tools), T("policy." + up.mode)]
        if !up.enabled { parts.append(T("state.off")) }
        else { parts.append(up.ready ? T("state.ready") : T("state.not_ready")) }
        if up.qlen + up.active > 0 {
            parts.append("\(T("upstream.queue", up.qlen)) · \(T("upstream.active", up.active))")
        }
        return parts.joined(separator: " · ")
    }

    private func sideTag(_ s: String, width: CGFloat) -> some View {
        Text(s)
            // 2026-12-13 复审 R4：侧栏模式/工具数标签从 9pt 提到 11pt。
            .font(.system(size: 11))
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
            Text(l == .zh ? T("lang.zh") : T("lang.en"))
                .font(.system(size: 14, weight: .medium))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
                .liquidGlassCard(8)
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
        .accessibilityIdentifier(l == .zh ? "aio.lang.zh" : "aio.lang.en")
        .accessibilityLabel(Text(l == .zh ? T("lang.zh") : T("lang.en")))
        .accessibilityValue(Text(i18n.lang == l ? T("current") : ""))
        .accessibilityAddTraits(i18n.lang == l ? AccessibilityTraits.isSelected : AccessibilityTraits())
        .accessibilityHint(Text(T("language")))
    }

    private func errorText(_ resp: [String: Any], fallback: String) -> String {
        if let err = resp["error"] as? [String: Any] {
            if let msg = err["message"] as? String, !msg.isEmpty { return msg }
            if let code = err["code"] as? Int { return "\(fallback)（code \(code)）" }
        }
        if let msg = resp["error"] as? String, !msg.isEmpty { return msg }
        return fallback
    }

    private func refresh(completion: (() -> Void)? = nil) {
        refreshSeq += 1
        let seq = refreshSeq
        let group = DispatchGroup()
        var statusError: String?
        var toolsError: String?
        group.enter()
        client.call("admin/status") { resp in
            guard let result = resp["result"] as? [String: Any] else {
                statusError = self.errorText(resp, fallback: T("hub.status_failed"))
                if seq == self.refreshSeq { self.refreshError = statusError ?? toolsError }
                group.leave()
                return
            }
            DispatchQueue.global(qos: .utility).async {
                defer { group.leave() }
                guard let data = try? JSONSerialization.data(withJSONObject: result,
                                                             options: [.sortedKeys]),
                      let decoded = try? JSONDecoder().decode(HubStatus.self, from: data)
                else {
                    DispatchQueue.main.async {
                        if seq == self.refreshSeq {
                            self.refreshError = self.errorText(resp, fallback: T("hub.status_failed"))
                        }
                    }
                    return
                }
                DispatchQueue.main.async {
                    guard seq == self.refreshSeq else { return }
                    self.refreshError = toolsError
                    guard data != self.lastStatusData else { return }
                    self.lastStatusData = data
                    self.status = decoded
                }
            }
        }
        group.enter()
        client.call("admin/tools") { resp in
            guard let result = resp["result"] as? [String: Any],
                  let raw = result["groups"] as? [String: [[String: Any]]] else {
                toolsError = self.errorText(resp, fallback: T("hub.tools_failed"))
                if seq == self.refreshSeq { self.refreshError = statusError ?? toolsError }
                group.leave()
                return
            }
            DispatchQueue.global(qos: .utility).async {
                defer { group.leave() }
                guard let data = try? JSONSerialization.data(withJSONObject: result,
                                                             options: [.sortedKeys]) else {
                    DispatchQueue.main.async {
                        if seq == self.refreshSeq {
                            self.refreshError = self.errorText(resp, fallback: T("hub.tools_failed"))
                        }
                    }
                    return
                }
                var out: [String: [ToolItem]] = [:]
                for (k, arr) in raw {
                    out[k] = arr.compactMap { d in
                        guard let n = d["name"] as? String else { return nil }
                        return ToolItem(name: n, description: d["description"] as? String ?? "",
                                        enabled: d["enabled"] as? Bool,
                                        effectiveLimit: (d["effective_limit"] as? NSNumber)?.intValue,
                                        configuredLimit: (d["configured_limit"] as? NSNumber)?.intValue,
                                        upstreamReady: (d["upstream_ready"] as? NSNumber)?.boolValue)
                    }
                }
                DispatchQueue.main.async {
                    guard seq == self.refreshSeq else { return }
                    self.refreshError = statusError
                    guard data != self.lastToolsData else { return }
                    self.lastToolsData = data
                    self.groups = out
                }
            }
        }
        group.notify(queue: .main) { completion?() }
    }

    /// 2026-12-04 审查 P2-8：更新判据过去是「条数不同 或 末条 epoch 不同」。两个漏点：
    private func refreshClientCalls() {
        clientCallsScanSeq += 1
        let seq = clientCallsScanSeq
        let activeKeys = Set(activeDownstreamPresence.map(\.key))
        let previousHistoryStamp = Self.historicalToolStamp
        DispatchQueue.global(qos: .utility).async {
            let calls = LogTail.readClientCalls()
            var callKeys = Set<String>()
            var currentToolKeys = Set<String>()
            for call in calls {
                guard isDownstreamClient(call.client), let key = ideKey(call.client) else { continue }
                callKeys.insert(key)
                if !call.tool.isEmpty { currentToolKeys.insert(key) }
            }
            let needed = activeKeys.union(callKeys).subtracting(currentToolKeys)
            let historyStamp = needed.sorted().joined(separator: ",")
            let tools: [String: String]? = historyStamp == previousHistoryStamp
                ? nil : LogTail.readHistoricalTools(for: needed)
            DispatchQueue.main.async {
                guard seq == self.clientCallsScanSeq else { return }
                if let tools {
                    Self.historicalTools = DownstreamToolHistory.mergeLatestTools(
                        tools, older: Self.historicalTools)
                    Self.historicalToolStamp = historyStamp
                    Self.downstreamCache = nil
                }
                if !Self.sameClientCalls(calls, self.clientCalls) { self.clientCalls = calls }
            }
        }
    }

    private static func sameClientCalls(_ a: [LogTail.ClientCall],
                                        _ b: [LogTail.ClientCall]) -> Bool {
        guard a.count == b.count else { return false }
        for i in 0..<a.count {
            let x = a[i], y = b[i]
            if x.epoch != y.epoch || x.client != y.client
                || x.upstream != y.upstream || x.tool != y.tool {
                return false
            }
        }
        return true
    }

    private func refreshLogs() {
        logsScanSeq += 1
        let seq = logsScanSeq
        clientCallsScanSeq += 1
        let callsSeq = clientCallsScanSeq
        DispatchQueue.global(qos: .utility).async {
            let parsed = LogTail.read()
            let calls = LogTail.readClientCalls()
            DispatchQueue.main.async {
                if seq == self.logsScanSeq,
                   (parsed.count != logs.count
                    || parsed.first?.id != logs.first?.id
                    || parsed.last?.id != logs.last?.id) {
                    logs = parsed
                }
                if callsSeq == self.clientCallsScanSeq,
                   !Self.sameClientCalls(calls, clientCalls) {
                    clientCalls = calls
                }
            }
        }
    }
}

private final class WindowBindingProxy: NSView {
    var onWindowChange: ((NSWindow) -> Void)?
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let window { onWindowChange?(window) }
    }
}

private struct WindowSizeNormalizer: NSViewRepresentable {
    final class Coordinator: NSObject {
        weak var window: NSWindow?
        weak var proxy: WindowBindingProxy?
        private var observing: NSWindow?
        private var wasTiled = false
        private var pendingReset = false
        private var resetRequiresUntiled = true
        private var fallbackScheduled = false
        private var isAnimatingFrame = false
        private var frameAnimationTarget: CGRect?
        private var frameAnimationGeneration = 0
        private var minimumConstraints: [NSLayoutConstraint] = []
        private var minimumWidthConstraint: NSLayoutConstraint?
        private var minimumHeightConstraint: NSLayoutConstraint?
        private var doubleClickMonitor: Any?
        private var detachedContent: NSView?

        deinit {
            if let doubleClickMonitor { NSEvent.removeMonitor(doubleClickMonitor) }
        }

        func bind(_ window: NSWindow) {
            guard observing !== window else { return }
            let center = NotificationCenter.default
            if let old = observing {
                for name in [NSWindow.didResizeNotification,
                             NSWindow.didMoveNotification,
                             NSWindow.willStartLiveResizeNotification,
                             NSWindow.didEndLiveResizeNotification,
                             NSWindow.willEnterFullScreenNotification,
                             NSWindow.willCloseNotification,
                             NSWindow.didExitFullScreenNotification] {
                    center.removeObserver(self, name: name, object: old)
                }
                NSLayoutConstraint.deactivate(minimumConstraints)
                minimumConstraints = []
                minimumWidthConstraint = nil
                minimumHeightConstraint = nil
            }
            self.window = window
            observing = window
            wasTiled = isTiled(window)
            setMinimumConstraintsActive(!wasTiled, window: window)
            center.addObserver(self, selector: #selector(windowDidMove(_:)),
                               name: NSWindow.didMoveNotification, object: window)
            center.addObserver(self, selector: #selector(windowDidResize(_:)),
                               name: NSWindow.didResizeNotification, object: window)
            center.addObserver(self, selector: #selector(windowWillStartLiveResize(_:)),
                               name: NSWindow.willStartLiveResizeNotification, object: window)
            center.addObserver(self, selector: #selector(windowDidEndLiveResize(_:)),
                               name: NSWindow.didEndLiveResizeNotification, object: window)
            center.addObserver(self, selector: #selector(windowWillEnterFullScreen(_:)),
                               name: NSWindow.willEnterFullScreenNotification, object: window)
            center.addObserver(self, selector: #selector(windowDidExitFullScreen(_:)),
                               name: NSWindow.didExitFullScreenNotification, object: window)
            center.addObserver(self, selector: #selector(windowWillClose(_:)),
                               name: NSWindow.willCloseNotification, object: window)
        }

        @objc private func windowWillClose(_ note: Notification) {
            invalidateFrameAnimation()
        }

        private func installDoubleClickMonitor() {
            guard doubleClickMonitor == nil else { return }
            doubleClickMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
                guard let self, let window = self.window else { return event }
                guard event.window === window,
                      event.clickCount >= 2,
                      event.clickCount % 2 == 0 else { return event }
                let top = window.contentView?.bounds.height ?? 0
                guard event.locationInWindow.y >= top - 32 else { return event }
                let backButton = CGRect(x: 264 - 8 - 36, y: top - 7.75 - 36,
                                        width: 36, height: 36).insetBy(dx: -4, dy: -4)
                if backButton.contains(event.locationInWindow) { return event }
                if let contentView = window.contentView,
                   let hit = contentView.hitTest(event.locationInWindow),
                   hit is NSControl || hit.enclosingScrollView != nil {
                    return event
                }
                self.toggleMaximized(window)
                return nil
            }
        }

        private func toggleMaximized(_ window: NSWindow) {
            guard let screen = window.screen ?? NSScreen.main else { return }
            pendingReset = false
            fallbackScheduled = false
            setMinimumConstraintsActive(false, window: window)
            let target = WindowLayout.toggleTarget(
                current: frameAnimationTarget ?? window.frame,
                minimumFrame: Self.minimumFrame(for: window),
                visibleFrame: screen.visibleFrame)
            animateFrame(window, to: target)
        }

        private static func minimumContentSize(for window: NSWindow) -> CGSize {
            // 2026-12-13 复审 R7：与两处开窗共用 WindowLayout.windowSizing，
            let visible = (window.screen ?? NSScreen.main)?.visibleFrame ?? .zero
            let content = window.contentRect(forFrameRect: window.frame).size
            let chrome = CGSize(width: max(0, window.frame.width - content.width),
                                height: max(0, window.frame.height - content.height))
            return WindowLayout.windowSizing(visibleFrame: visible,
                                             chrome: chrome).minimum
        }

        private func installMinimumContentConstraints(_ window: NSWindow) {
            guard let content = window.contentView else { return }
            let minimum = Self.minimumContentSize(for: window)
            if let width = minimumWidthConstraint, let height = minimumHeightConstraint {
                width.constant = minimum.width
                height.constant = minimum.height
                return
            }
            let width = content.widthAnchor.constraint(greaterThanOrEqualToConstant: minimum.width)
            let height = content.heightAnchor.constraint(greaterThanOrEqualToConstant: minimum.height)
            width.identifier = "aio.window.minWidth"
            height.identifier = "aio.window.minHeight"
            minimumWidthConstraint = width
            minimumHeightConstraint = height
            minimumConstraints = [width, height]
            NSLayoutConstraint.activate(minimumConstraints)
        }

        private func setMinimumConstraintsActive(_ active: Bool, window: NSWindow) {
            if active {
                installMinimumContentConstraints(window)
            } else if !minimumConstraints.isEmpty {
                NSLayoutConstraint.deactivate(minimumConstraints)
                minimumConstraints = []
                minimumWidthConstraint = nil
                minimumHeightConstraint = nil
            }
        }

        @objc private func windowWillEnterFullScreen(_ note: Notification) {
            guard let window else { return }
            pendingReset = false
            RefreshGate.pause(1.5)
            setMinimumConstraintsActive(false, window: window)
        }

        private func isTiled(_ window: NSWindow) -> Bool {
            guard let screen = window.screen ?? NSScreen.main else { return false }
            return WindowLayout.isTiled(frame: window.frame, visibleFrame: screen.visibleFrame)
        }

        @objc private func windowDidExitFullScreen(_ note: Notification) {
            RefreshGate.pause(0.6)
            guard let window, !window.styleMask.contains(.fullScreen) else { return }
            wasTiled = isTiled(window)
            restoreMinimumConstraintsIfNeeded(window)
        }

        @objc private func windowDidMove(_ note: Notification) {
            guard let window else { return }
            if window.styleMask.contains(.fullScreen) || isAnimatingFrame { return }
            RefreshGate.pause(0.25)
            let tiledNow = isTiled(window)
            if WindowLayout.shouldScheduleFallback(
                wasTiled: wasTiled, isTiled: tiledNow,
                isFullScreen: false, isAnimating: false) {
                pendingReset = true
                resetRequiresUntiled = true
                scheduleFallback()
            }
            wasTiled = tiledNow
            if !tiledNow { setMinimumConstraintsActive(true, window: window) }
        }

        @objc private func windowWillStartLiveResize(_ note: Notification) {
            invalidateFrameAnimation()
            pendingReset = false
        }

        @objc private func windowDidResize(_ note: Notification) {
            guard !isAnimatingFrame else { return }
            RefreshGate.pause(0.25)
        }

        @objc private func windowDidEndLiveResize(_ note: Notification) {
            guard let window, !window.styleMask.contains(.fullScreen) else { return }
            invalidateFrameAnimation()
            RefreshGate.pause(WindowLayout.frameAnimationMaxDuration + 0.15)
            let tiledNow = isTiled(window)
            wasTiled = tiledNow
            setMinimumConstraintsActive(!tiledNow, window: window)
            if !tiledNow {
                pendingReset = true
                resetRequiresUntiled = true
                scheduleFallback()
            }
        }

        private func scheduleFallback() {
            guard !fallbackScheduled else { return }
            fallbackScheduled = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) { [weak self] in
                guard let self else { return }
                self.fallbackScheduled = false
                self.runPendingReset()
            }
        }

        private func runPendingReset() {
            guard let window, pendingReset else { return }
            if NSEvent.pressedMouseButtons & 1 != 0 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                    self?.runPendingReset()
                }
                return
            }
            guard !window.styleMask.contains(.fullScreen) else {
                pendingReset = false
                return
            }
            if resetRequiresUntiled && isTiled(window) {
                pendingReset = false
                return
            }
            pendingReset = false
            animateToMinimumSize(window)
        }

        private func animateToMinimumSize(_ window: NSWindow) {
            animateFrame(window, to: Self.minimumFrame(for: window))
        }

        private func invalidateFrameAnimation() {
            frameAnimationGeneration += 1
            isAnimatingFrame = false
            frameAnimationTarget = nil
            if let window { restoreDetachedContent(in: window) }
        }

        private func restoreDetachedContent(in window: NSWindow) {
            guard let pending = detachedContent else { return }
            window.contentView = pending
            detachedContent = nil
        }

        private func animateFrame(_ window: NSWindow, to target: CGRect) {
            let visible = (window.screen ?? NSScreen.main)?.visibleFrame ?? window.frame
            let start = window.frame
            guard target != start else {
                frameAnimationTarget = nil
                restoreMinimumConstraintsIfNeeded(window)
                return
            }
            setMinimumConstraintsActive(false, window: window)
            frameAnimationGeneration += 1
            let generation = frameAnimationGeneration
            frameAnimationTarget = target
            isAnimatingFrame = true
            let duration = WindowLayout.frameAnimationDuration(
                from: start, to: target, visibleFrame: visible)
            RefreshGate.pause(duration + 0.15)
            restoreDetachedContent(in: window)
            let realContent = window.contentView
            let snapshot = realContent.flatMap { Self.snapshot(of: $0) }
            if let realContent, let snapshot {
                let container = NSView(frame: realContent.frame)
                let imageView = NSImageView(image: snapshot)
                imageView.imageScaling = .scaleAxesIndependently
                imageView.frame = container.bounds
                imageView.autoresizingMask = [.width, .height]
                container.addSubview(imageView)
                window.contentView = container
                detachedContent = realContent
            }
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = duration
                ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                window.animator().setFrame(target, display: true)
            } completionHandler: { [weak self] in
                guard let self else { return }
                self.restoreDetachedContent(in: window)
                guard self.frameAnimationGeneration == generation else { return }
                self.isAnimatingFrame = false
                self.frameAnimationTarget = nil
                self.restoreMinimumConstraintsIfNeeded(window)
            }
        }

        private static func snapshot(of view: NSView) -> NSImage? {
            let bounds = view.bounds
            guard bounds.width > 1, bounds.height > 1,
                  let rep = view.bitmapImageRepForCachingDisplay(in: bounds) else { return nil }
            view.cacheDisplay(in: bounds, to: rep)
            rep.size = bounds.size
            let image = NSImage(size: bounds.size)
            image.addRepresentation(rep)
            return image
        }

        private func restoreMinimumConstraintsIfNeeded(_ window: NSWindow) {
            guard !window.styleMask.contains(.fullScreen), !isTiled(window) else { return }
            setMinimumConstraintsActive(true, window: window)
        }

        static func minimumFrame(for window: NSWindow) -> CGRect {
            let contentSize = Self.minimumContentSize(for: window)
            let frame = window.frame
            let contentRect = window.contentRect(forFrameRect: frame)
            let newWidth = contentSize.width + frame.width - contentRect.width
            let newHeight = contentSize.height + frame.height - contentRect.height
            let targetSize = CGSize(width: newWidth, height: newHeight)
            return WindowLayout.centeredFrame(in: frame, targetSize: targetSize)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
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

enum HomeKey {
    static let id = "__home__"
}

func isOwnClientName(_ name: String) -> Bool {
    ClientCatalog.isOwnClient(name)
}

struct HomeDashboard: View {
    @Environment(\.controlActiveState) private var controlActiveState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let client: HubClient
    let status: HubStatus?
    let logs: [LogEvent]
    let clientCalls: [LogTail.ClientCall]
    let connected: Bool
    let lastError: String?
    let refreshError: String?
    let onRefresh: (@escaping () -> Void) -> Void
    let onRefreshLogs: () -> Void
    let onSelectUpstream: (String) -> Void

    @State private var issueLabelIsCopy = false   // 点异常卡：「异常」动画变「复制」
    @State private var entered = false
    @State private var resultFilter = "all"
    @State private var upstreamFilter = "all"
    @State private var clientFilter = "all"
    @State private var logWindow: Int = 3600
    @State private var selectedCallId: String?
    @State private var followNewest = true
    @State private var frozenCalls: [LogEvent]?
    @State private var callsOffset: CGFloat = 0
    @State private var taskNotice = ""
    @State private var refreshing = false
    @State private var refreshGeneration = 0
    private struct CallColumns {
        let tool: CGFloat
        let client: CGFloat
        let result: CGFloat
        let time: CGFloat
        let upstream: CGFloat
        let duration: CGFloat
        let spacing: CGFloat = 8
        let horizontalPadding: CGFloat = 4

        var track: CGFloat {
            tool + client + result + time + upstream + duration + spacing * 5
        }
    }

    private func callColumns(_ width: CGFloat) -> CallColumns {
        let ratios: [CGFloat] = [0.29, 0.22, 0.09, 0.10, 0.18, 0.12]
        let available = max(0, width - 5 * 8 - 2 * 4)
        var widths = ratios.dropLast().map { floor(available * $0) }
        widths.append(max(0, available - widths.reduce(0, +)))
        return CallColumns(tool: widths[0], client: widths[1], result: widths[2],
                           time: widths[3], upstream: widths[4], duration: widths[5])
    }

    private func clientLabel(_ raw: String?) -> String {
        guard let raw, !raw.isEmpty, raw != "unknown" else { return T("client.unknown") }
        return ideDisplayName(raw)
    }

    private func clientLabel(_ call: LogEvent) -> String {
        clientLabel(call.clientName)
    }

    private func matchesClientFilter(_ e: LogEvent, clientFilter: String) -> Bool {
        let raw = e.clientName?.isEmpty == false ? e.clientName! : "unknown"
        if clientFilter == "__unknown__" {
            return raw.lowercased() == "unknown" || ideKey(raw) == "unknown"
        }
        return ideKey(raw) == clientFilter || raw == clientFilter
    }

    private static var onlineKeyCache: (key: String, value: Set<String>)?

    private var onlineClientKeys: Set<String> {
        let stamp = Int(Date().timeIntervalSince1970 / 5)
        let activeCount = status?.active_clients?.count ?? 0
        let key = "\(stamp)|\(activeCount)|\(clientCalls.count)|\(clientCalls.last?.epoch ?? 0)"
        if let cached = Self.onlineKeyCache, cached.key == key { return cached.value }
        var keys: Set<String> = []
        for item in status?.active_clients ?? [] {
            guard let raw = ClientCatalog.preferredRawName(
                clientName: item.client_name, appName: item.app_name),
                isDownstreamClient(raw), let k = ideKey(raw) else { continue }
            keys.insert(k)
        }
        let now = Date().timeIntervalSince1970
        for item in clientCalls where now - item.epoch <= 300 {
            if let k = ideKey(item.client) { keys.insert(k) }
        }
        Self.onlineKeyCache = (key, keys)
        return keys
    }

    private func clientOnline(_ call: LogEvent) -> Bool {
        guard let raw = call.clientName, let key = ideKey(raw) else { return false }
        return onlineClientKeys.contains(key)
    }

    private var selectedClientLabel: String {
        if clientFilter == "__unknown__" { return T("client.unknown") }
        if let hit = knownClients.first(where: { $0.key == clientFilter }) { return hit.label }
        return clientLabel(clientFilter)
    }

    private var knownClients: [(key: String, label: String)] {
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

    /// 2026-12-04 审查 Q2：同一次调用（同 ticket）此前被拆成 queue_enqueue / queue_start /
    private static var callsCache: (key: String, value: [LogEvent])?

    private var calls: [LogEvent] {
        let key = "\(Int(Date().timeIntervalSince1970 / 5))"
            + "|\(logs.count)|\(logs.first?.id ?? "")|\(logs.last?.id ?? "")"
            + "|\(logWindow)|\(upstreamFilter)|\(clientFilter)|\(resultFilter)"
        if let cached = Self.callsCache, cached.key == key { return cached.value }
        let value = buildCalls()
        Self.callsCache = (key, value)
        return value
    }

    private func buildCalls() -> [LogEvent] {
        let cutoff = callCutoff
        let scopeFiltered = logs.filter { e in
            guard belongsHere(e) else { return false }
            guard e.event != "log" else { return false }
            guard e.event != "tool_error" else { return false }
            if upstreamFilter != "all" {
                if upstreamFilter == "__native__" {
                    guard e.upstream == nil || e.upstream == "native" || e.upstream == "process"
                    else { return false }
                } else if normUpstream(e.upstream ?? "") != normUpstream(upstreamFilter) {
                    return false
                }
            }
            return true
        }
        let groupKey = { (e: LogEvent) -> String? in
            guard let ticket = e.ticket else { return nil }
            return "\(e.bootID ?? "boot-unknown")#\(ticket)"
        }
        let groupsInWindow = Set(scopeFiltered.compactMap { e -> String? in
            guard e.epoch >= cutoff else { return nil }
            return groupKey(e)
        })
        let filtered = scopeFiltered.filter { e in
            if e.epoch >= cutoff { return true }
            if let key = groupKey(e) { return groupsInWindow.contains(key) }
            return false
        }
        let merged = mergeByTicket(filtered)
        let clientMerged = clientFilter == "all"
            ? merged
            : merged.filter { matchesClientFilter($0, clientFilter: clientFilter) }
        let shown: [LogEvent]
        switch resultFilter {
        case "failed": shown = clientMerged.filter { callState($0) == .failed }
        case "ok": shown = clientMerged.filter { callState($0) == .ok }
        default: shown = clientMerged
        }
        return shown.sorted { a, b in
            a.epoch != b.epoch ? a.epoch > b.epoch : a.id < b.id
        }
    }

    private var callCutoff: Double {
        Date().timeIntervalSince1970 - Double(logWindow)
    }

    private func phaseRank(_ s: CallState) -> Int {
        switch s {
        case .info: return 0
        case .queued: return 1
        case .running: return 2
        case .ok: return 3
        case .timeout: return 4
        case .failed: return 5
        }
    }

    private func isTerminalPhase(_ s: CallState) -> Bool {
        s == .ok || s == .failed || s == .timeout
    }

    private func mergeByTicket(_ base: [LogEvent]) -> [LogEvent] {
        var slotOfGroup: [String: Int] = [:]      // 启动世代#ticket -> out 下标（该组仍开放）
        var out: [LogEvent] = []
        for e in base {
            guard let tk = e.ticket else { out.append(e); continue }
            let group = "\(e.bootID ?? "boot-unknown")#\(tk)"
            if e.event == "queue_enqueue", slotOfGroup[group] != nil {
                slotOfGroup.removeValue(forKey: group)
            }
            guard let i = slotOfGroup[group] else {
                var started = e
                started.id = "call:\(group):\(e.epoch)"
                started.durationMs = isTerminalPhase(callState(e)) ? e.durationMs : nil
                out.append(started)
                slotOfGroup[group] = out.count - 1
                continue
            }
            let old = out[i]
            let oldRank = phaseRank(callState(old))
            let newRank = phaseRank(callState(e))
            var merged = newRank >= oldRank ? e : old
            if e.event == "late_result" && e.status == "ok"
                && callState(old) == .timeout && callState(e) == .ok {
                merged = e
            }
            merged.id = old.id
            merged.epoch = min(old.epoch, e.epoch)
            if merged.clientName == nil { merged.clientName = old.clientName }
            if merged.clientVersion == nil { merged.clientVersion = old.clientVersion }
            if !isTerminalPhase(callState(merged)) { merged.durationMs = nil }
            out[i] = merged
        }
        return out
    }

    private var issues: [LogEvent] {
        calls.filter { callState($0) == .failed }
    }

    var body: some View {
        // 2026-12-13 审查 C10：统计卡与调用表必须同一口径。列表在冻结期
        let rows = frozenCalls ?? calls
        return VStack(alignment: .leading, spacing: WindowLayout.sectionSpacing) {
            header
                .opacity(entered ? 1 : 0)
                .offset(y: entered ? 0 : 6)
                .animation(reduceMotion ? nil : Motion.easeOut(0.26), value: entered)
            metrics(rows)
                .opacity(entered ? 1 : 0)
                .offset(y: entered ? 0 : 10)
                .animation(reduceMotion ? nil : Motion.easeOut(0.26).delay(Motion.scaled(0.05)), value: entered)
            callsCard(rows)
                .frame(maxHeight: .infinity, alignment: .top)
                .opacity(entered ? 1 : 0)
                .offset(y: entered ? 0 : 12)
                .animation(reduceMotion ? nil : Motion.easeOut(0.28).delay(Motion.scaled(0.10)), value: entered)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear {
            entered = false
            DispatchQueue.main.async { entered = true }
        }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 16) {
            HStack(spacing: 10) {
                AIOMMark(size: 30)
                    .accessibilityHidden(true)
                Text(appDisplayName)
                    .font(.system(size: 26, weight: .semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityIdentifier("aio.home.title")
            .accessibilityLabel(Text(appDisplayName))
            .accessibilityAddTraits([.isStaticText, .isHeader])
            Spacer(minLength: 8)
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
                    Text(lastError).font(.system(size: 11)).foregroundStyle(.red)
                }
                if let refreshError {
                    Text(refreshError).font(.system(size: 11)).foregroundStyle(.orange)
                }
            }
            .font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
            Button {
                guard !refreshing else { return }
                refreshGeneration += 1
                let gen = refreshGeneration
                refreshing = true
                let started = Date()
                onRefreshLogs()
                DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) {
                    finishRefresh(gen: gen)
                }
                onRefresh {
                    let elapsed = Date().timeIntervalSince(started)
                    let remain = max(0, 0.35 - elapsed)
                    DispatchQueue.main.asyncAfter(deadline: .now() + remain) {
                        finishRefresh(gen: gen)
                    }
                }
            } label: {
                ZStack {
                    if refreshing {
                        ProgressView()
                            .progressViewStyle(.circular)
                            .controlSize(.small)
                            .tint(Color.white.opacity(0.62))
                    } else {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(Color.white)
                    }
                }
                .frame(width: 36, height: 36)
                .contentShape(Circle())
                .glassEffect(.regular.tint(controlActiveState == .key ? Brand.blue : Color.gray)
                                .interactive(), in: .circle)
            }
            .buttonStyle(.plain)
            .help(T("refresh"))
            .accessibilityIdentifier("aio.home.refresh")
            .accessibilityLabel(Text(T("refresh")))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, minHeight: 64, maxHeight: 64, alignment: .center)
        .concentricCard()
    }

    private func finishRefresh(gen: Int) {
        guard gen == refreshGeneration else { return }
        refreshing = false
    }

    private func metrics(_ rows: [LogEvent]) -> some View {
        let queuedCount = rows.filter { callState($0) == .queued }.count
        let runningCount = rows.filter { callState($0) == .running }.count
        let failedCount = rows.filter { callState($0) == .failed }.count
        return LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: 3),
                         spacing: 12) {
            metric(T("metric.queued"), "\(queuedCount)", "hourglass", .orange,
                   id: "aio.home.metric.queued")
            metric(T("metric.running"), "\(runningCount)", "bolt.fill", .green,
                   id: "aio.home.metric.running")
            HStack(spacing: 0) {
                Text("\(failedCount)")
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
                        .animation(Motion.easeInOut(0.18), value: issueLabelIsCopy)
                        .contentTransition(.opacity)
                }
                .frame(maxWidth: .infinity, alignment: .center)
            }
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, minHeight: 74)
            .glassCard(Radii.statTile)
            .contentShape(Rectangle())
            .onTapGesture {
                guard !issues.isEmpty else { return }
                withAnimation(Motion.easeInOut(0.18)) {
                    if issueLabelIsCopy {
                        copyAllIssues()
                        issueLabelIsCopy = false
                    } else {
                        issueLabelIsCopy = true
                    }
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityIdentifier("aio.home.metric.issues")
            .accessibilityLabel(Text(T("metric.issues")))
            .accessibilityValue(Text("\(failedCount)"))
            .accessibilityHint(Text(T("issues.copy_all_help")))
            .accessibilityAddTraits(.isButton)
            .accessibilityAction {
                guard !issues.isEmpty else { return }
                copyAllIssues()
                issueLabelIsCopy = false
            }
        }
    }

    private func metric(_ title: String, _ value: String,
                        _ icon: String, _ tint: Color, id: String) -> some View {
        StatTileContent(value: value, label: title, icon: icon, tint: tint)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(title))
            .accessibilityValue(Text(value))
            .accessibilityAddTraits(.isStaticText)
            .accessibilityIdentifier(id)
            .glassCard(Radii.statTile)
    }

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
                                          active: Bool, id: String,
                                          @ViewBuilder menu: () -> Content) -> some View {
        Menu {
            menu()
        } label: {
            HStack(spacing: 4) {
                Text(label + T("label_colon"))
                Text(value).lineLimit(1).truncationMode(.middle)
            }
            .accessibilityElement(children: .combine)
            .frame(width: 150, alignment: .leading)
            .font(.system(size: 12, weight: active ? .semibold : .medium))
            .foregroundStyle(active ? Color.white : Color.primary)
            .lineLimit(1)
            .padding(.horizontal, 11)
            .frame(height: 28)
            .liquidGlassCapsule(
                tint: active ? (controlActiveState == .key ? Brand.blue : Color.gray) : nil,
                veil: active ? nil : Color.primary.opacity(0.045))
        }
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityIdentifier(id)
        .accessibilityLabel(Text(label + " " + value))
        .accessibilityAddTraits(active ? AccessibilityTraits.isSelected : AccessibilityTraits())
    }

    private var logWindowLabel: String {
        logWindow > 3600 ? T("filter.hours", logWindow / 3600)
                         : T("filter.minutes", logWindow / 60)
    }

    private var filterSignature: String {
        "\(resultFilter)|\(upstreamFilter)|\(clientFilter)|\(logWindow)"
    }

    private func callsCard(_ allRows: [LogEvent]) -> some View {
        let rows = frozenCalls ?? allRows
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(T("calls.title"))
                    .font(.system(size: 15, weight: .semibold))
                if !taskNotice.isEmpty {
                    Text(taskNotice)
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.tail)
                        // 2026-12-13 审查 C17：提示原先只写不清，会一直挂在标题行。
                        .task(id: taskNotice) {
                            try? await Task.sleep(nanoseconds: 4_000_000_000)
                            if !Task.isCancelled { taskNotice = "" }
                        }
                }
                Spacer()
            }
            ScrollView(.horizontal) {
                HStack(spacing: 6) {
                Text(T("filter.conditions") + T("label_colon"))
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .padding(.trailing, 4)
                filterMenu(T("filter.time"), value: logWindowLabel,
                           active: logWindow != 3600, id: "aio.home.filter.time") {
                    ForEach([300, 1800, 3600, 7200], id: \.self) { sec in
                        menuItem(sec > 3600 ? T("filter.hours", sec / 3600)
                                            : T("filter.minutes", sec / 60),
                                 selected: logWindow == sec) { logWindow = sec }
                    }
                }
                filterMenu(T("filter.result"), value: resultFilter == "all" ? T("filter.all")
                                    : (resultFilter == "ok" ? T("result.ok") : T("result.fail")),
                           active: resultFilter != "all", id: "aio.home.filter.result") {
                    menuItem(T("filter.all"), selected: resultFilter == "all") { resultFilter = "all" }
                    menuItem(T("result.ok"), selected: resultFilter == "ok") { resultFilter = "ok" }
                    menuItem(T("result.fail"), selected: resultFilter == "failed") { resultFilter = "failed" }
                }
                filterMenu(T("filter.upstream"), value: upstreamFilter == "all" ? T("filter.all")
                                    : (upstreamFilter == "__native__" ? T("filter.native")
                                       : (status?.upstreams.first { $0.name == upstreamFilter }?.displayLabel ?? upstreamFilter)),
                           active: upstreamFilter != "all", id: "aio.home.filter.upstream") {
                    menuItem(T("filter.all"), selected: upstreamFilter == "all") { upstreamFilter = "all" }
                    menuItem(T("filter.native"), selected: upstreamFilter == "__native__") { upstreamFilter = "__native__" }
                    ForEach(status?.upstreams ?? []) { up in
                        menuItem(up.displayLabel, selected: upstreamFilter == up.name) { upstreamFilter = up.name }
                    }
                }
                filterMenu(T("filter.client"), value: clientFilter == "all" ? T("filter.all")
                                    : selectedClientLabel,
                           active: clientFilter != "all", id: "aio.home.filter.client") {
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
                    HStack(spacing: cols.spacing) {
                        Text(T("col.tool"))
                            .frame(width: cols.tool, alignment: .leading)
                        Text(T("col.client"))
                            .padding(.leading, 22)
                            .frame(width: cols.client, alignment: .leading)
                        Text(T("col.result"))
                            .frame(width: cols.result, alignment: .trailing)
                        Text(T("col.time"))
                            .frame(width: cols.time, alignment: .trailing)
                        Text(T("col.upstream"))
                            .padding(.leading, 18)
                            .frame(width: cols.upstream, alignment: .leading)
                        Text(T("col.duration"))
                            .frame(width: cols.duration, alignment: .trailing)
                    }
                    .frame(width: cols.track, alignment: .leading)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, cols.horizontalPadding)

                    Divider().opacity(0.25)

                    if rows.isEmpty {
                        emptyState(T("calls.empty"))
                    } else {
                        ScrollViewReader { proxy in
                            ScrollView {
                                LazyVStack(alignment: .leading, spacing: 0) {
                                    ForEach(rows) { c in
                                        callRow(c, columns: cols).id(c.id)
                                    }
                                    Color.clear.frame(height: 1).id("calls-bottom")
                                }
                                .padding(.bottom, 8)
                            }
                            .frame(maxHeight: .infinity)
                            .scrollIndicators(.hidden)
                            .accessibilityScrollAction { edge in
                                guard !rows.isEmpty else { return }
                                let pageRows = max(1, Int(geo.size.height / 26) - 1)
                                let top = max(0, Int((callsOffset / 26).rounded()))
                                let target = edge == .bottom
                                    ? min(rows.count - 1, top + pageRows)
                                    : max(0, top - pageRows)
                                proxy.scrollTo(rows[target].id, anchor: .top)
                            }
                            .onScrollPhaseChange { _, phase in
                                RefreshGate.setScrolling(phase != .idle)
                            }
                            .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.y } action: { _, y in
                                callsOffset = y
                                RefreshGate.noteScrollActivity()
                            }
                            .onScrollGeometryChange(for: Int.self) { geo in
                                geo.visibleRect.minY <= 8 ? 0
                                    : (geo.visibleRect.minY < 24 ? 1 : 2)
                            } action: { oldZone, zone in
                                followNewest = (zone == 0)
                                if zone == 2, oldZone != 2, !calls.isEmpty {
                                    frozenCalls = calls
                                } else if zone == 0 {
                                    frozenCalls = nil
                                }
                            }
                            .onChange(of: filterSignature) { _, _ in
                                frozenCalls = nil
                                followNewest = true
                                if let top = calls.first {
                                    proxy.scrollTo(top.id, anchor: .top)
                                }
                            }
                            .onChange(of: calls.first?.id) { _, _ in
                                guard followNewest, let top = calls.first else { return }
                                proxy.scrollTo(top.id, anchor: .top)
                            }
                        }
                    }
                }
                .frame(width: geo.size.width, alignment: .topLeading)
                .frame(maxHeight: .infinity, alignment: .topLeading)
                .clipped()
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity,
               alignment: .topLeading)
        .glassCard(Radii.card)
    }

    private enum CallState {
        case ok, queued, running, timeout, failed, info
    }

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
        let isSelected = selectedCallId == c.id
        return HStack(spacing: columns.spacing) {
            Text(c.tool ?? c.event)
                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                .lineLimit(1).truncationMode(.middle)
                .frame(width: columns.tool, alignment: .leading)
            HStack(alignment: .center, spacing: 6) {
                let iconKey = c.clientName.flatMap { ideKey($0) } ?? "unknown"
                IDEIcon(key: iconKey, label: clientLabel(c),
                        online: c.clientName != nil && clientOnline(c), size: 16,
                        showsHelp: false, fitSlot: true)
                    .frame(width: 16, height: 16)
                Text(clientLabel(c))
                    .font(.system(size: 11))
                    .foregroundStyle(Color.primary.opacity(0.72))
                    .lineLimit(1).truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(width: columns.client, alignment: .leading)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(clientLabel(c)))
            if callState(c) == .timeout, let ticket = c.ticket {
                Button { fetchTaskResult(ticket) } label: {
                    Text(T("call.fetch_result"))
                        .font(.system(size: 11, weight: .semibold))
                        .lineLimit(1).truncationMode(.tail)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.orange)
                .frame(width: columns.result, alignment: .trailing)
                .help(T("call.fetch_result_help", ticket))
                .accessibilityIdentifier("aio.home.call.fetch.\(ticket)")
                .accessibilityLabel(Text(T("call.fetch_result")))
                .accessibilityHint(Text(T("call.fetch_result_help", ticket)))
            } else {
                Text(callStateText(c))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(callStateColor(c))
                    .lineLimit(1).truncationMode(.tail)
                    .frame(width: columns.result, alignment: .trailing)
            }
            Text(clockText(c.epoch))
                .font(.system(size: 11, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(Color.primary.opacity(0.72))
                .lineLimit(1)
                .frame(width: columns.time, alignment: .trailing)
            HStack(spacing: 4) {
                UpstreamIcon(name: c.upstream ?? "native", size: 14)
                Text(c.upstream ?? "native")
                    .font(.system(size: 11))
                    .foregroundStyle(Color.primary.opacity(0.72))
                    .lineLimit(1).truncationMode(.middle)
            }
            .frame(width: columns.upstream, alignment: .leading)
            Text(durationText(c.durationMs))
                .font(.system(size: 11, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(Color.primary.opacity(0.72))
                .lineLimit(1)
                .frame(width: columns.duration, alignment: .trailing)
        }
        .frame(width: columns.track, alignment: .leading)
        // 2026-12-13 审查 C11：行高钉死 26pt。AX 三指翻页按 /26 估算页行数，
        .frame(height: 26)
        .padding(.horizontal, columns.horizontalPadding)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Color.primary.opacity(0.07))
                .frame(height: 0.5)
                .padding(.horizontal, 2)
                .allowsHitTesting(false)
        }
        .background(isSelected ? Color.accentColor.opacity(0.16) : Color.clear,
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .contentShape(Rectangle())
        .onTapGesture { selectedCallId = c.id }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("aio.home.call.\(c.id)")
        .accessibilityLabel(Text(callRowLabel(c)))
        .accessibilityValue(Text(callStateText(c)))
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { selectedCallId = c.id }
    }

    private func callRowLabel(_ c: LogEvent) -> String {
        let tool = c.tool ?? c.event
        return [tool, clientLabel(c), clockText(c.epoch),
                c.upstream ?? "native", durationText(c.durationMs)]
            .joined(separator: " · ")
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
            Text(text).font(.system(size: 11)).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .center)
        .padding(.vertical, 24)
    }
}

private final class ContentSizeBox {
    var size: CGSize = CGSize(width: 1100, height: 820)
}

private final class ResizeResetBox {
    private var work: DispatchWorkItem?
    func schedule(_ reset: @escaping () -> Void) {
        work?.cancel()
        let item = DispatchWorkItem(block: reset)
        work = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: item)
    }
}

private final class PageIdentity {
    var upstreamName = ""
    var generation = UUID()
    func begin(_ name: String) {
        upstreamName = name
        generation = UUID()
    }
}

private enum UpstreamLogScan {
    struct Result {
        var issues: [LogEvent] = []
        var recentIssues: [LogEvent] = []
        var toolLimits: [String: Int] = [:]
    }

    private static var cache: (key: String, value: Result)?

    static func value(name: String, rawName: String?, logs: [LogEvent], norm: String) -> Result {
        let now = Date()
        let key = "\(name)|\(Int(now.timeIntervalSince1970))|\(logs.count)"
            + "|\(logs.first?.id ?? "")|\(logs.last?.id ?? "")"
        if let hit = cache, hit.key == key { return hit.value }

        let cutoff = now.timeIntervalSince1970 - Health.recentWindow
        var issues: [LogEvent] = []
        var recent: [LogEvent] = []
        var limits: [String: Int] = [:]

        for e in logs {
            if let t = e.tool, let l = e.toolLimit { limits[t] = l }
            guard e.isIssue else { continue }
            let matched: Bool
            if normUpstream(e.upstream ?? "") == norm {
                matched = true
            } else if let msg = e.msg {
                matched = msg.contains(name) || (rawName.map { msg.contains($0) } ?? false)
            } else {
                matched = false
            }
            guard matched else { continue }
            if e.epoch > cutoff { recent.append(e) }
            if isToday(e) { issues.append(e) }
        }

        let result = Result(issues: Array(issues.reversed()),
                            recentIssues: recent,
                            toolLimits: limits)
        cache = (key, result)
        return result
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
    @Binding var limitConcurrency: Int?
    let onChanged: () -> Void

    @State private var mode: String = "fifo"
    @State private var concurrency: String = "1"
    @State private var timeout: String = "60"
    @State private var priority: String = "5"
    @State private var lastServerQueue: ServerQueue = ServerQueue.unknown
    @State private var copied = ""
    @State private var hoveredTool: String?
    @State private var hoveredOAuth = false
    @State private var pageIdentity = PageIdentity()
    @State private var windowActive = NSApplication.shared.isActive
    @State private var editingName = false
    @State private var outsideClickMonitor: Any?
    @State private var toggleFrameInWindow: CGRect = .zero
    @State private var draftName = ""
    @State private var displayNameOverride: String?
    @State private var nameMessage = ""
    @FocusState private var nameFocused: Bool
    @State private var enabledOverride: Bool?
    @State private var enabledMessage: String = ""
    @State private var awaitingOAuth = false

    private struct ServerQueue: Equatable {
        var name: String
        var mode: String
        var maxConcurrency: Int
        var timeout: Double
        var priority: Int

        static let unknown = ServerQueue(name: "", mode: "", maxConcurrency: 0,
                                        timeout: 0, priority: 0)

        var displayConcurrency: String { mode == "off" ? "—" : String(maxConcurrency) }
        var displayTimeout: String { String(Int(timeout)) }
        var displayPriority: String { String(PriorityScale.normalized(priority)) }
    }

    private enum QueueField: Hashable {
        case concurrency, timeout, priority
    }

    private var displayName: String { displayNameOverride ?? up.displayLabel }
    private var enabledNow: Bool { enabledOverride ?? up.enabled }

    private var serverQueue: ServerQueue {
        ServerQueue(name: up.name, mode: up.mode, maxConcurrency: up.max_concurrency,
                    timeout: up.timeout_sec, priority: up.priority)
    }

    var body: some View {
        GeometryReader { geo in
            VStack(alignment: .leading, spacing: 10) {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: WindowLayout.sectionSpacing) {
                            header
                                .id("detail-top")
                            liveStats
                            controls
                            ToolsCard(client: client, upstreamName: up.name, upstreamMode: up.mode,
                                      upstreamMaxConcurrency: up.max_concurrency, tools: tools,
                                      globalMax: globalMax, toolLimits: logScan.toolLimits,
                                      windowActive: windowActive, onChanged: onChanged)
                                .equatable()

                        }
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                    }
                    .scrollIndicators(.hidden)
                    .onScrollPhaseChange { _, phase in
                        RefreshGate.setScrolling(phase != .idle)
                    }
                    .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.y } action: { _, _ in
                        RefreshGate.noteScrollActivity()
                    }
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
            .onChange(of: editingName) { _, editing in
                if editing { installOutsideClickMonitor() } else { removeOutsideClickMonitor() }
            }
            .onDisappear { removeOutsideClickMonitor() }
            .onChange(of: up.name) { _, newName in
                pageIdentity.begin(newName)
                sync(serverQueue)
                editingName = false
                nameFocused = false
                displayNameOverride = nil
                nameMessage = ""
                enabledOverride = nil
                enabledMessage = ""
                awaitingOAuth = false
            }
            .onChange(of: up.displayLabel) { _, new in
                if new == displayNameOverride { displayNameOverride = nil }
            }
            .onChange(of: up.enabled) { _, new in
                if new == enabledOverride { enabledOverride = nil }
            }
            .onChange(of: oauth?.state) { _, newState in
                if newState == "authorized" || newState == "expiring" {
                    if awaitingOAuth { enabledMessage = "" }
                    awaitingOAuth = false
                    onChanged()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { onChanged() }
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                if awaitingOAuth {
                    awaitingOAuth = false
                    onChanged()
                }
            }
            .onChange(of: serverQueue) { _, newQueue in
                syncQueueFieldsFromServer(newQueue)
            }
        }
    }

    /// 2026-12-13 审查 C2 + 复审 R6：标签会缩字，按实测自然宽重新定宽。
    /// 复审实测（12pt medium）：中文「并发：「29.9pt；英文「Timeout: 」54.5pt。
    private var policyFieldWidth: CGFloat {
        L10n.current == .en ? 146 : 126
    }

    private var policyInline: some View {
        HStack(spacing: 6) {
            GlassNumberField(label: T("policy.conc_short"), text: $concurrency,
                             minValue: 1, maxValue: max(1, globalMax ?? 8),
                             enabled: mode == "limit",
                             onCommit: { self.commitConcurrency() },
                             accessibilityID: "aio.detail.\(up.name).concurrency",
                             fixedWidth: policyFieldWidth)
            GlassNumberField(label: T("policy.timeout_short"), text: $timeout,
                             minValue: 1, maxValue: 3600, unit: "s",
                             onCommit: { self.applyQueue(changed: [.timeout]) },
                             accessibilityID: "aio.detail.\(up.name).timeout",
                             fixedWidth: policyFieldWidth)
            GlassNumberField(label: T("policy.prio_short"), text: $priority,
                             minValue: PriorityScale.minValue, maxValue: PriorityScale.maxValue,
                             onCommit: { self.applyQueue(changed: [.priority]) },
                             accessibilityID: "aio.detail.\(up.name).priority",
                             fixedWidth: policyFieldWidth)
        }
        .fixedSize()
    }

    private let detailTitleMaxWidth: CGFloat = 320

    private var header: some View {
        HStack(alignment: .center, spacing: 10) {
            HStack(spacing: 10) {
                if editingName {
                    TextField("", text: $draftName)
                        .font(.system(size: 26, weight: .semibold))
                        .textFieldStyle(.plain)
                        .fixedSize(horizontal: true, vertical: false)
                        .frame(minWidth: 80, maxWidth: detailTitleMaxWidth, alignment: .leading)
                        .clipped()
                        .focused($nameFocused)
                        .onSubmit { commitName() }
                        .onChange(of: draftName) { _, new in
                            displayNameOverride = new.isEmpty ? nil : new
                        }
                        .onChange(of: nameFocused) { _, focused in
                            if !focused, editingName { cancelNameEdit() }
                        }
                        .accessibilityIdentifier("aio.detail.\(up.name).rename.input")
                } else {
                    Button {
                        beginNameEdit()
                    } label: {
                        Text(displayName)
                            .font(.system(size: 26, weight: .semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .frame(minWidth: 80, maxWidth: detailTitleMaxWidth, alignment: .leading)
                    }
                    .buttonStyle(.plain)
                    .help(T("detail.rename_help"))
                    .accessibilityIdentifier("aio.detail.\(up.name).rename")
                    .accessibilityLabel(Text(displayName))
                    .accessibilityHint(Text(T("detail.rename_help")))
                }
                Button {
                    withAnimation(Motion.easeOut(0.18)) {
                        if editingName { commitName() } else { beginNameEdit() }
                    }
                } label: {
                    Image(systemName: editingName ? "checkmark" : "pencil")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(editingName ? Color.white : Color.primary)
                        .contentTransition(.symbolEffect(.replace))
                        .frame(width: 36, height: 36)
                        .background(WindowFrameReporter { toggleFrameInWindow = $0 })
                        .liquidGlassCapsule(
                            tint: editingName ? (controlActiveState == .key ? Brand.blue : Color.gray)
                                              : nil,
                            veil: editingName ? nil : Color.primary.opacity(0.045))
                        .animation(Motion.easeOut(0.18), value: editingName)
                }
                .buttonStyle(.plain)
                .help(T(editingName ? "detail.rename_save" : "detail.rename_edit"))
                .accessibilityIdentifier("aio.detail.\(up.name).rename.toggle")
                .accessibilityLabel(Text(T(editingName ? "detail.rename_save" : "detail.rename_edit")))
                Spacer(minLength: 10)
                policyInline
                Spacer(minLength: 10)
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
            if !enabledMessage.isEmpty {
                Text(enabledMessage)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.orange)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 4)
            }
            // 2026-12-13 复审 R2：授权记录库损坏时把隔离与备份路径显示给用户。
            if let corrupt = oauth?.store_corrupt {
                Text(T("auth.store_corrupt", corrupt.backup ?? corrupt.path ?? "—"))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.orange)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 4)
            }
            // 2026-12-13 复审 R5：令牌保存失败的标记也要可见。
            if let saveErr = oauth?.last_save_error, !saveErr.isEmpty {
                Text(T("auth.save_failed", saveErr))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.orange)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 4)
            }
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
                                if result["auth_required"] as? Bool == true,
                                   let rawURL = result["authorize_url"] as? String,
                                   let url = URL(string: rawURL) {
                                    if NSWorkspace.shared.open(url) {
                                        self.awaitingOAuth = true
                                    } else {
                                        self.awaitingOAuth = false
                                        self.enabledMessage = T("oauth.begin_failed")
                                    }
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
            .accessibilityIdentifier("aio.detail.\(up.name).enable")
            .accessibilityLabel(Text(T("enable") + " " + displayName))
            .padding(.trailing, 8)
        }
        .padding(.horizontal, 14)
        // 2026-12-13 审查 C7：数字胶囊高 46，上下各 9 = 64，与 minHeight/maxHeight
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, minHeight: 64, maxHeight: 64, alignment: .center)
        .concentricCard()
    }

    private func installOutsideClickMonitor() {
        guard outsideClickMonitor == nil else { return }
        outsideClickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown]) { event in
            if toggleFrameInWindow.contains(event.locationInWindow) { return event }
            guard let window = event.window,
                  let hit = window.contentView?.hitTest(event.locationInWindow),
                  !Self.isTextControl(hit) else { return event }
            cancelNameEdit()
            return event
        }
    }

    private func removeOutsideClickMonitor() {
        if let monitor = outsideClickMonitor {
            NSEvent.removeMonitor(monitor)
            outsideClickMonitor = nil
        }
    }

    private static func isTextControl(_ view: NSView) -> Bool {
        var current: NSView? = view
        while let v = current {
            if v is NSTextField || v is NSTextView { return true }
            let name = String(describing: type(of: v))
            if name.contains("TextField") || name.contains("TextView")
                || name.contains("TextEditor") { return true }
            current = v.superview
        }
        return false
    }

    private func cancelNameEdit() {
        displayNameOverride = nil
        draftName = up.displayLabel
        editingName = false
        nameFocused = false
        nameMessage = ""
    }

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
            draftName = up.displayLabel
            displayNameOverride = nil
            nameMessage = T("detail.rename_empty")
            return
        }
        guard value != up.displayLabel else {
            displayNameOverride = nil
            return
        }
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
        displayNameOverride = nil
        draftName = up.displayLabel
        nameMessage = T("detail.rename_failed")
    }

    private var liveStats: some View {
        HStack(spacing: 12) {
            statTile("\(up.qlen)", T("stat.queue"), "hourglass", .orange,
                     id: "aio.detail.\(up.name).stat.queue")
            statTile("\(up.active)", T("stat.running"), "bolt.fill", .green,
                     id: "aio.detail.\(up.name).stat.running")
            statTile("\(upIssues.count)", T("stat.issues"), "exclamationmark.triangle.fill", .red,
                     id: "aio.detail.\(up.name).stat.issues")
        }
        .frame(maxWidth: .infinity)
    }

    private func statTile(_ value: String, _ label: String,
                          _ icon: String, _ tint: Color, id: String) -> some View {
        StatTileContent(value: value, label: label, icon: icon, tint: tint)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(label))
            .accessibilityValue(Text(value))
            .accessibilityAddTraits(.isStaticText)
            .accessibilityIdentifier(id)
            .glassCard(Radii.statTile)
    }

    @ViewBuilder private var controls: some View {
        if http != nil {
        VStack(alignment: .leading, spacing: 8) {

            if let http {
                Divider().opacity(0.3)
                HStack(spacing: 10) {
                    Button {
                        copy(http, tag: "http")
                    } label: {
                        Label(T("copy.http"), systemImage: "link")
                    }
                    .buttonStyle(.glass)
                    .accessibilityIdentifier("aio.detail.\(up.name).copy_http")
                    .accessibilityLabel(Text(T("copy.http")))
                    Button {
                        let identity = pageIdentity
                        let requestGeneration = identity.generation
                        client.call("admin/http_token_copy") { resp in
                            guard identity.generation == requestGeneration else { return }
                            if let r = resp["result"] as? [String: Any],
                               let t = r["token"] as? String, !t.isEmpty {
                                copy(t, tag: "token", silent: true)
                            } else if let err = resp["error"] as? [String: Any],
                                      let message = err["message"] as? String {
                                enabledMessage = message
                            } else if let message = resp["error"] as? String {
                                enabledMessage = message
                            } else {
                                enabledMessage = T("copy.failed")
                            }
                        }
                    } label: {
                        Label(T("copy.token"), systemImage: "key")
                    }
                    .buttonStyle(.glass)
                    .accessibilityIdentifier("aio.detail.\(up.name).copy_token")
                    .accessibilityLabel(Text(T("copy.token")))
                    Spacer()
                    Text(copied).font(.system(size: 11)).foregroundStyle(.secondary)
                }
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassCard(Radii.card)
        }
    }

    private func applyQueue(mode overrideMode: String? = nil,
                             changed: Set<QueueField> = []) {
        let identity = pageIdentity
        let requestGeneration = identity.generation
        let nextMode = overrideMode ?? mode
        let requestedConcurrency = nextMode == "off" ? 0
            : nextMode == "fifo" ? 1
            : (limitConcurrency ?? Int(concurrency) ?? max(1, up.max_concurrency))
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
                if let conc = queue["max_concurrency"] as? Int {
                    self.concurrency = self.mode == "off" ? "—" : String(conc)
                    if self.mode == "limit" { self.limitConcurrency = conc }
                }
                if changed.contains(.timeout), let timeout = queue["timeout_sec"] as? Double {
                    self.timeout = String(Int(timeout))
                }
                if changed.contains(.priority), let priority = queue["priority"] as? Int {
                    self.priority = String(priority)
                }
                self.lastServerQueue = ServerQueue(
                    name: self.up.name, mode: self.mode,
                    maxConcurrency: (queue["max_concurrency"] as? Int) ?? self.up.max_concurrency,
                    timeout: (queue["timeout_sec"] as? Double) ?? self.up.timeout_sec,
                    priority: (queue["priority"] as? Int) ?? self.up.priority)
            } else if identity.generation == requestGeneration {
                let serverTruth = ServerQueue(
                    name: self.up.name, mode: self.lastServerQueue.mode,
                    maxConcurrency: self.lastServerQueue.maxConcurrency,
                    timeout: self.lastServerQueue.timeout,
                    priority: self.lastServerQueue.priority)
                self.mode = serverTruth.mode
                self.concurrency = serverTruth.displayConcurrency
                self.timeout = serverTruth.displayTimeout
                self.priority = serverTruth.displayPriority
                if serverTruth.mode == "limit" {
                    self.limitConcurrency = serverTruth.maxConcurrency
                }
                self.lastServerQueue = serverTruth
            }
            onChanged()
        }
    }

    private var normName: String { normUpstream(up.name) }

    private var logScan: UpstreamLogScan.Result {
        UpstreamLogScan.value(name: up.name, rawName: up.raw_name,
                              logs: logs, norm: normName)
    }

    private var upIssues: [LogEvent] { logScan.issues }

    private var state: UpstreamState {
        if !up.enabled { return .off }
        if !up.ready { return .failed }
        if recentUpIssues.contains(where: Health.isError) { return .failed }
        if up.qlen > 0 || up.active > 0 { return .busy }
        return .idle
    }

    private var recentUpIssues: [LogEvent] { logScan.recentIssues }

    private func toolLimit(_ tool: String) -> Int {
        logScan.toolLimits[tool] ?? up.max_concurrency
    }

    private func label(_ s: String) -> String {
        switch s {
        case "authorized": return T("oauth.authorized")
        case "expiring": return T("oauth.expiring")
        case "needs_reauth": return T("oauth.needs_reauth")
        default: return T("oauth.none")
        }
    }

    private func sync(_ q: ServerQueue) {
        mode = q.mode
        concurrency = q.displayConcurrency
        if q.mode == "limit" { limitConcurrency = q.maxConcurrency }
        timeout = q.displayTimeout
        priority = q.displayPriority
        lastServerQueue = q
    }

    private func syncQueueFieldsFromServer(_ q: ServerQueue) {
        if mode == lastServerQueue.mode { mode = q.mode }
        if concurrency == lastServerQueue.displayConcurrency { concurrency = q.displayConcurrency }
        if timeout == lastServerQueue.displayTimeout { timeout = q.displayTimeout }
        if priority == lastServerQueue.displayPriority { priority = q.displayPriority }
        if q.mode == "limit" { limitConcurrency = q.maxConcurrency }
        lastServerQueue = q
    }

    private func commitConcurrency() {
        if let typed = Int(concurrency), typed >= 1 { limitConcurrency = typed }
        applyQueue(changed: [.concurrency])
    }

    private func copy(_ value: String, tag: String, silent: Bool = false) {
        copyText(value)
        copied = silent ? T("copy.token_done") : T("copy.tag", tag)
    }
}

struct AIOMMark: View {
    var size: CGFloat = 24
    var monochrome: Bool = false

    private var ink: Color { monochrome ? .black : Brand.blue }

    var body: some View {
        ZStack {
            if !monochrome {
                Circle()
                    .fill(Color(red: 0.03922, green: 0.08235, blue: 0.14118))
                    .frame(width: size * 810 / 1024, height: size * 810 / 1024)
            }
            Circle()
                .stroke(ink, lineWidth: size * 56 / 1024)
                .frame(width: size * 810 / 1024, height: size * 810 / 1024)
            AIOMarkI().fill(ink)
            AIOMarkA().fill(monochrome ? Color.black : Color(red: 0.949, green: 0.969, blue: 1.0),
                            style: FillStyle(eoFill: true))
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
            .applying(CGAffineTransform(translationX: 130.77, y: 221.38))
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
            .applying(CGAffineTransform(translationX: 130.77, y: 221.38))
            .applying(CGAffineTransform(scaleX: rect.width / 1024,
                                        y: rect.height / 1024))
            .applying(CGAffineTransform(translationX: rect.minX, y: rect.minY))
    }
}

private func markPoint(_ x: CGFloat, _ y: CGFloat, in rect: CGRect) -> CGPoint {
    CGPoint(x: x, y: y)
}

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
                    .accessibilityIdentifier("aio.addsheet.title")
                Spacer()
                Button { copyText(SetupGuide.markdown); copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { copied = false }
                } label: {
                    Label(copied ? T("copied") : T("copy.fulltext"),
                          systemImage: copied ? "checkmark" : "doc.on.doc")
                }
                .buttonStyle(.glassProminent)
                // 2026-12-13 审查 C6：白字按钮改用深蓝，保证可读。
                .tint(Brand.blue)
                .accessibilityIdentifier("aio.addsheet.copy")
                .accessibilityLabel(Text(T("copy.fulltext")))
                Button { dismiss() } label: {
                    Image(systemName: "xmark").font(.system(size: 12, weight: .semibold))
                }
                .buttonStyle(.glass)
                .accessibilityIdentifier("aio.addsheet.close")
                .accessibilityLabel(Text(T("close")))
            }
            ScrollView {
                Text(SetupGuide.markdown)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(.primary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
            .scrollIndicators(.hidden)
            .background(Color.primary.opacity(0.06),
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .padding(20)
        .frame(width: 720, height: 560)
    }
}

private struct GlassNumberField: View {
    let label: String
    @Binding var text: String
    let minValue: Int
    let maxValue: Int
    var helpText: String? = nil
    var unit: String? = nil
    var enabled: Bool = true
    var onCommit: (() -> Void)? = nil
    var accessibilityID: String = ""
    var fixedWidth: CGFloat? = nil
    @State private var editing = false
    @State private var draft = ""
    @State private var selection: TextSelection? = nil
    @FocusState private var focused: Bool

    private var intValue: Int { Int(text) ?? minValue }
    /// 2026-12-13 审查 C9：显示值唯一来源（禁用态统一显示 1）。
    private var shownValue: String { enabled ? text : "1" }

    var body: some View {
        // 2026-12-13 复审 R6：间距 4→2，为标签腾出 8pt（英文「Timeout:」需要）。
        HStack(spacing: 2) {
            if !label.isEmpty {
                Text(label + T("label_colon"))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1).minimumScaleFactor(0.7)
            }
            // 2026-12-13 复审 R6：左弹性 4→2，固定开销 98→88。
            Spacer(minLength: 2)
            // 2026-12-13 审查 C8：值 + 单位合并在一个固定宽槽里右对齐，
            HStack(spacing: 2) {
            Group {
                if editing {
                    TextField("", text: $text, selection: $selection)
                        .textFieldStyle(.plain)
                        .font(.system(size: 14, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .multilineTextAlignment(.trailing)
                        .foregroundStyle(Color.primary)
                        .focused($focused)
                        .accessibilityLabel(Text(label))
                        .accessibilityIdentifier(accessibilityID + ".input")
                } else {
                    // 2026-12-13 审查 C9：显示值与 AX 值必须同一个 shown。
                    Text(shownValue)
                        .font(.system(size: 14, weight: .semibold, design: .rounded))
                        .foregroundStyle(Color.primary)
                        .monospacedDigit()
                        .contentTransition(.numericText())
                        .animation(Motion.smooth(0.22), value: text)
                        .accessibilityIdentifier(accessibilityID + ".value")
                        .accessibilityLabel(Text(label))
                        .accessibilityValue(Text(shownValue + (unit ?? "")))
                        .accessibilityAddTraits(.isButton)
                        .accessibilityAction { if enabled && !editing { beginEdit() } }
                }
            }
            Text(unit ?? "")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)
                .fixedSize()
            }
            .frame(width: 46, alignment: .trailing)
            .contentShape(Rectangle())
            .onTapGesture { if enabled && !editing { beginEdit() } }
            Spacer(minLength: 0)
            if enabled, editing {
                    Button { commit() } label: {
                        Image(systemName: "checkmark").font(.system(size: 11, weight: .bold))
                            .frame(width: 18, height: 30)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Brand.blue)
                    .accessibilityLabel(Text(T("detail.number_save")))
                    .accessibilityIdentifier(accessibilityID + ".save")
            } else {
                    VStack(spacing: 0) {
                        Button { step(1) } label: {
                            Image(systemName: "chevron.up").font(.system(size: 11, weight: .bold))
                                .frame(width: 16, height: 14)
                                .contentShape(Rectangle())
                        }
                        .accessibilityIdentifier(accessibilityID + ".inc")
                        .accessibilityLabel(Text(T("a11y.increase") + " " + label))
                        Button { step(-1) } label: {
                            Image(systemName: "chevron.down").font(.system(size: 11, weight: .bold))
                                .frame(width: 16, height: 14)
                                .contentShape(Rectangle())
                        }
                        .accessibilityIdentifier(accessibilityID + ".dec")
                        .accessibilityLabel(Text(T("a11y.decrease") + " " + label))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 8)
        // 2026-12-13 审查 C7：实际外框已是 46pt 高（标题行并入后的口径），
        .frame(width: fixedWidth, height: 46)
        .glassEffect(editing ? .regular.tint(Brand.blue).interactive()
                             : .regular.interactive(),
                     in: Capsule(style: .continuous))
        .overlay(Capsule().strokeBorder(editing ? Brand.blue.opacity(0.7)
                                                : Color.primary.opacity(0.26),
                                        lineWidth: 0.9))
        .help(helpText ?? "")
        .opacity(1)
        .allowsHitTesting(enabled)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(accessibilityID)
        .accessibilityLabel(Text(label))
        .onChange(of: focused) { _, f in
            if !f && editing { commit() }
        }
    }

    private func beginEdit() {
        draft = text
        editing = true
        let full = text
        DispatchQueue.main.async {
            focused = true
            selection = TextSelection(range: full.startIndex..<full.endIndex)
        }
    }

    private func step(_ delta: Int) {
        // 2026-12-13 审查 C9：allowsHitTesting 只挡鼠标，AXPress 仍能触发步进；
        guard enabled else { return }
        let v = max(minValue, min(maxValue, intValue + delta))
        guard v != intValue else { return }
        text = String(v)
        onCommit?()
    }

    private func commit() {
        guard editing, enabled else { return }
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

private struct TipArrow: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: rect.minX, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.midX, y: rect.maxY))
        p.closeSubpath()
        return p
    }
}

private struct ToolsCard: View, Equatable {
    let client: HubClient
    let upstreamName: String
    let upstreamMode: String
    let upstreamMaxConcurrency: Int
    let tools: [ToolItem]
    let globalMax: Int?
    let toolLimits: [String: Int]
    let windowActive: Bool
    let onChanged: () -> Void

    static func == (a: ToolsCard, b: ToolsCard) -> Bool {
        a.client === b.client && a.upstreamName == b.upstreamName
            && a.upstreamMode == b.upstreamMode
            && a.upstreamMaxConcurrency == b.upstreamMaxConcurrency
            && a.tools == b.tools && a.globalMax == b.globalMax
            && a.toolLimits == b.toolLimits && a.windowActive == b.windowActive
    }

    @Environment(\.controlActiveState) private var controlActiveState
    @State private var enabledOverrides: [String: Bool] = [:]
    @State private var limitOverrides: [String: Int] = [:]
    @State private var limitNote: [String: String] = [:]
    @State private var toolNote: [String: String] = [:]
    @State private var pickerTool: String?
    @State private var selectedToolName: String?
    @State private var expandedToolDescriptions: Set<String> = []
    @State private var toolVisibleCount = ToolListLimit.initialCount
    @State private var pageIdentity = PageIdentity()
    @State private var helpFrames = HelpFrameBox()
    @State private var hoverHelp: String?
    @State private var hoverPoint: CGPoint = .zero

    private var pickerAnchor: CGRect {
        helpFrames.frames[pickerTool ?? ""] ?? .zero
    }

    private func pickerValues(for t: ToolItem) -> (cap: Int, current: Int, effective: Int) {
        let cap = max(1, min(upstreamMode == "off" ? (globalMax ?? 8) : upstreamMaxConcurrency,
                             globalMax ?? 8))
        let configuredLimit = limitOverrides[t.name] ?? t.configuredLimit
        let effective: Int
        if let configuredLimit, configuredLimit > 0 {
            effective = min(configuredLimit, cap)
        } else {
            effective = t.effectiveLimit ?? toolLimits[t.name] ?? upstreamMaxConcurrency
        }
        return (cap, min(max(0, configuredLimit ?? 0), cap), effective)
    }

    var body: some View {
        toolsCard
            .onAppear { pageIdentity.begin(upstreamName) }
            .onChange(of: upstreamName) { _, new in
                pageIdentity.begin(new)
                enabledOverrides.removeAll()
                limitOverrides.removeAll()
                limitNote.removeAll()
                toolNote.removeAll()
                pickerTool = nil
                selectedToolName = nil
                expandedToolDescriptions.removeAll()
                toolVisibleCount = ToolListLimit.initialCount
            }
            .onChange(of: upstreamMode) { _, _ in limitOverrides.removeAll() }
            .onChange(of: upstreamMaxConcurrency) { _, _ in limitOverrides.removeAll() }
            .onChange(of: globalMax) { _, _ in limitOverrides.removeAll() }
    }

    private var toolsCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(T("tools.title")).font(.system(size: 15, weight: .semibold))
                Spacer()
            }
            VStack(spacing: 10) {
                ForEach(ToolListLimit.visible(tools, count: toolVisibleCount)) { t in
                    toolRow(t)
                }
                if toolVisibleCount < tools.count {
                    Color.clear
                        .frame(height: 1)
                        .onAppear {
                            toolVisibleCount = ToolListLimit.nextCount(current: toolVisibleCount,
                                                                       total: tools.count)
                        }
                }
            }
            .coordinateSpace(.named("tools-list"))
            .onContinuousHover(coordinateSpace: .named("tools-list")) { phase in
                switch phase {
                case .active(let location):
                    hoverPoint = location
                    // 2026-12-13 审查 C4：原实现只写 hoverPoint，全文件没有给
                    let hit = helpFrames.text(at: location)
                    hoverHelp = (hit?.isEmpty == false) ? hit : nil
                default:
                    hoverHelp = nil
                }
            }
            .popover(isPresented: Binding(get: { pickerTool != nil },
                                         set: { if !$0 { pickerTool = nil } }),
                     attachmentAnchor: .rect(.rect(pickerAnchor)), arrowEdge: .bottom) {
                if let tool = pickerTool, let t = tools.first(where: { $0.name == tool }) {
                    let v = pickerValues(for: t)
                    ToolLimitPicker(cap: v.cap, current: v.current, effective: v.effective,
                                   accessibilityID: "aio.detail.\(upstreamName).tool.\(tool).limit") { n in
                        setToolLimit(tool, n)
                        pickerTool = nil
                    }
                }
            }
            .overlay(alignment: .topLeading) {
                if let text = hoverHelp {
                    HelpBubble(text: text)
                        .allowsHitTesting(false)
                        .alignmentGuide(.leading) { d in
                            min(max(0, hoverPoint.x - d.width / 2), max(0, 1100 - d.width))
                        }
                        .alignmentGuide(.top) { _ in hoverPoint.y - 42 }
                }
            }
            .task(id: "\(upstreamName)|\(tools.count)") {
                while toolVisibleCount < tools.count {
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    toolVisibleCount = min(tools.count, toolVisibleCount + 4)
                }
            }
        }
        .padding(.vertical, 20)
        .padding(.horizontal, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassCard(Radii.card)
    }

    private func toolRow(_ t: ToolItem) -> some View {
        let enabled = enabledOverrides[t.name] ?? t.isEnabled
        let cap = max(1, min(upstreamMode == "off" ? (globalMax ?? 8) : upstreamMaxConcurrency,
                             globalMax ?? 8))
        let configuredLimit = limitOverrides[t.name] ?? t.configuredLimit
        let limit: Int
        if let configuredLimit, configuredLimit > 0 {
            limit = min(configuredLimit, cap)
        } else {
            limit = t.effectiveLimit ?? toolLimits[t.name] ?? upstreamMaxConcurrency
        }
        let isSelected = selectedToolName == t.name
        let selectedActive = isSelected && windowActive
        let rowFill: Color = selectedActive ? Color.accentColor.opacity(0.12) : Color.clear
        let rowStroke: Color = selectedActive ? Color.accentColor.opacity(0.28) : Color.clear
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 12) {
                // 2026-12-04 审查 P3-2：所属上游掉线时给该行加一枚灰色「上游未就绪」小标，
                if !t.isUpstreamReady {
                    Text(T("tools.upstream_off"))
                        // 2026-12-13 复审 R4：裁决点名的「上游未就绪」小标 9→11pt。
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Color.primary.opacity(0.07), in: Capsule())
                        .help(T("tools.upstream_off_help"))
                        .accessibilityIdentifier("aio.detail.\(upstreamName).tool.\(t.name).upstream_off")
                        .accessibilityLabel(Text(T("tools.upstream_off")))
                }
                Text(t.displayName).font(.system(size: 13, weight: .bold, design: .monospaced))
                    .lineLimit(1).truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.leading, 12)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        withAnimation(Motion.smooth(0.18)) {
                            selectedToolName = selectedToolName == t.name ? nil : t.name
                        }
                    }
                    .accessibilityIdentifier("aio.detail.\(upstreamName).tool.\(t.name).name")
                HStack(spacing: 8) {
                    Text(T("tools.limit_label"))
                        // 2026-12-13 审查 C16：元数据字号从 10pt 提到 11pt，
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                    Button { pickerTool = t.name } label: {
                        HStack(spacing: 3) {
                            if configuredLimit == 0 {
                                Text(T("tools.inherit_short"))
                                    .font(.system(size: 12, weight: .medium))
                                Text("\(limit)")
                                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                                    .monospacedDigit()
                            } else {
                                Text("\(limit)")
                                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                                    .monospacedDigit()
                            }
                            Image(systemName: "chevron.down")
                                .font(.system(size: 7, weight: .bold))
                        }
                        .foregroundStyle(pickerTool == t.name ? Color.white : Color.primary)
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(pickerTool == t.name
                                    ? (controlActiveState == .key ? Brand.blue : Color.gray.opacity(0.55))
                                    : Color.primary.opacity(0.08), in: Capsule())
                        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.08),
                                                        lineWidth: 0.5))
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("aio.detail.\(upstreamName).tool.\(t.name).limit")
                    .accessibilityLabel(Text(T("tools.limit_label") + " " + (configuredLimit == 0
                        ? T("tools.inherit_value", limit) : "\(limit)")))
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("tools-list")) } action: { f in
                        helpFrames.frames[t.name] = f
                        helpFrames.texts[t.name] = configuredLimit == 0
                            ? T("tools.inherit_help", limit)
                            : (configuredLimit ?? limit) > limit
                                ? T("tools.clamped_help", configuredLimit ?? limit, limit) : ""
                    }
                }
                .fixedSize(horizontal: true, vertical: false)

                Toggle("", isOn: Binding(
                    get: { enabled },
                    set: { v in
                        withAnimation(Motion.smooth(0.2)) { enabledOverrides[t.name] = v }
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
                .accessibilityIdentifier("aio.detail.\(upstreamName).tool.\(t.name).toggle")
                .accessibilityLabel(Text(T("enable") + " " + t.displayName))
                .padding(.trailing, 8)
            }
            if !t.flatDescription.isEmpty {
                Button {
                    withAnimation(Motion.smooth(0.22)) {
                        if expandedToolDescriptions.contains(t.name) {
                            expandedToolDescriptions.remove(t.name)
                        } else {
                            expandedToolDescriptions.insert(t.name)
                        }
                    }
                } label: {
                    Text(t.flatDescription)
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                        .lineLimit(expandedToolDescriptions.contains(t.name) ? nil : 2)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.leading, 12)
                .accessibilityIdentifier("aio.detail.\(upstreamName).tool.\(t.name).description")
                .accessibilityLabel(Text(t.flatDescription))
                .accessibilityValue(Text(expandedToolDescriptions.contains(t.name)
                                         ? T("tools.description_expanded")
                                         : T("tools.description_collapsed")))
                .accessibilityHint(Text(expandedToolDescriptions.contains(t.name)
                                        ? T("tools.description_collapse_help")
                                        : T("tools.description_expand_help")))
            }
            if let note = limitNote[t.name] {
                Text(note)
                    .font(.system(size: 11))
                    .foregroundStyle(.orange)
                    .padding(.leading, 12)
            }
            if let note = toolNote[t.name] {
                Text(note)
                    .font(.system(size: 11))
                    .foregroundStyle(.red)
                    .padding(.leading, 12)
            }
        }
        .padding(.vertical, 12)
        .background(rowFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(rowStroke, lineWidth: 0.5)
                .allowsHitTesting(false)
        )
        .id(t.name)
        .accessibilityIdentifier("aio.detail.\(upstreamName).tool.\(t.name)")
        .accessibilityLabel(Text(t.displayName))
        .accessibilityValue(Text([T("tools.limit_label") + " \(limit)",
                                  enabled ? T("a11y.on") : T("a11y.off"),
                                  t.isUpstreamReady ? "" : T("tools.upstream_off")]
                                 .filter { !$0.isEmpty }.joined(separator: " · ")))
        .accessibilityAddTraits(.isButton)
        .accessibilityAction {
            withAnimation(Motion.smooth(0.18)) {
                selectedToolName = selectedToolName == t.name ? nil : t.name
            }
        }
    }

    private func setToolLimit(_ tool: String, _ wanted: Int) {
        let cap = max(1, min(upstreamMode == "off" ? (globalMax ?? 8) : upstreamMaxConcurrency,
                             globalMax ?? 8))
        let value = wanted == 0 ? 0 : min(max(1, wanted), cap)
        limitOverrides[tool] = value
        limitNote[tool] = wanted > cap ? T("tools.clamped", max(1, value), cap) : nil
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
                            limitOverrides[tool] = nil
                            let message = (info["message"] as? String) ?? ""
                            limitNote[tool] = message.isEmpty ? nil : message
                            toolNote[tool] = nil
                            onChanged()
                        }
                    }
    }

}

private final class HelpFrameBox {
    var frames: [String: CGRect] = [:]
    var texts: [String: String] = [:]
    func text(at point: CGPoint) -> String? {
        for (name, frame) in frames where frame.contains(point) {
            return texts[name]
        }
        return nil
    }
}

private struct HelpBubble: View {
    let text: String
    var body: some View {
        VStack(spacing: 0) {
            Text(text)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, 8).padding(.vertical, 5)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color(nsColor: .controlBackgroundColor)))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5))
            TipArrow()
                .fill(Color(nsColor: .controlBackgroundColor))
                .frame(width: 10, height: 5)
        }
        .fixedSize()
    }
}

private struct ToolLimitPicker: View {
    @Environment(\.controlActiveState) private var controlActiveState
    let cap: Int
    let current: Int
    let effective: Int
    var accessibilityID: String = "tool.limit"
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
                                    .font(.system(size: 12, weight: .medium, design: .monospaced))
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
                                    in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("\(accessibilityID).option.\(n)")
                    .accessibilityLabel(Text(n == 0 ? T("tools.inherit") : "\(n)"))
                    .accessibilityAddTraits(n == current ? AccessibilityTraits.isSelected : AccessibilityTraits())
                }
            }
            .padding(6)
        }
        .frame(width: 92)
        .frame(maxHeight: 260)
        .scrollIndicators(.hidden)
        .accessibilityIdentifier(accessibilityID)
        .accessibilityLabel(Text(T("tools.limit_label")))
    }
}

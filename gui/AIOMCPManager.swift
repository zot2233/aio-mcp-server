import SwiftUI
import AppKit
import QuartzCore
import Darwin

/// 窗口移动、缩放、系统平铺动画期间暂停后台刷新，避免和窗口动画抢主线程。
enum RefreshGate {
    private static var pausedUntil = Date.distantPast
    /// 2026-12-07：滚动进行中（手指/滚轮/键盘动画）也不让轮询结果落地。
    /// 实测每秒一次的 ideNow/clientCalls 赋值会让整棵 ContentView 重算 40–50ms，
    /// 144Hz 下连续掉 7 帧；滚动期间先攒着，停下来的下一个 tick 再刷新。
    private static var scrolling = false

    static func pause(_ seconds: TimeInterval = 0.5) {
        pausedUntil = max(pausedUntil, Date().addingTimeInterval(seconds))
    }

    /// 相位信号不能直接关闸：键盘滚动每一步动画结束都会报 .idle，若此时立刻放行，
    /// 定时器正好落地一次整树重算（实测滚动中每几步一次 6–7ms 满帧）。
    /// 统一改为「有活动就置滚动中，静止 0.3 秒后才解除」。
    static func setScrolling(_ value: Bool) {
        if value { noteScrollActivity() } else { scheduleScrollReset() }
    }

    /// 键盘翻页/滚轮惯性滚动不一定产生相位变化，按内容偏移变化判定：
    /// 偏移一变就置为滚动中，静止 0.3 秒后解除。只在主线程调用。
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
    // 「曾 ready 现掉线」的上游工具在详情页与正常工具长得一模一样，点了必返
    // UPSTREAM_NOT_READY。服务端已补 upstream_ready（本次同批改动），这里接上。
    let upstreamReady: Bool?
    /// 解码时一次性平铺，避免每次 SwiftUI body 重建都重复拆分长描述。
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
        // 2026-12-25 性能：单行描述走快路径（不再逐 Character split）；
        // 多行用 Foundation 换行拆分，输出与旧实现逐字一致（去空白行、去 "- " 前缀、空格连接）。
        guard description.rangeOfCharacter(from: .newlines) != nil else {
            let trimmed = description.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { return "" }
            return trimmed.hasPrefix("- ") ? String(trimmed.dropFirst(2)) : trimmed
        }
        let lines = description.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .map { $0.hasPrefix("- ") ? String($0.dropFirst(2)) : $0 }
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
    // 2026-12-04 审查 Q2：id / epoch / durationMs 改为 var。按 ticket 合并同一次调用的
    // queue_enqueue / queue_start / queue_done / tool_call 时，合并行以「阶段最新的代表事件」
    // 为基底（其余字段原样保留），只需覆写行身份、入队时间与耗时可见性这三项；
    // 其他字段仍是 let，保持事件本身不可变的既有语义。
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
    /// 日志读取时附加的服务启动边界；不写入 JSONL，只用于区分重启后复用的 ticket。
    var bootID: String?

    /// ordinal：本次读取窗口内的行序号（1 基），只在行缺 ref 时参与兜底 id。
    /// 2026-12-04 审查 P3-7：旧回退键「ts-event-seq」在 seq 字段缺失时对所有同类行都返回 0，
    /// 同毫秒同类行会算出同一个 id；ForEach identity 重复会让选中高亮与 scrollTo 定位漂到
    /// 别的行（调用列表按 id 匹配 selectedCallId）。现一律叠加窗口内行号，保证单次读取内唯一。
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
        let tool: String
        let epoch: Double
    }

    // 增量缓存：下游 IDE 面板每秒刷新，只为新增日志做解析，不再整份重扫（大日志下仍轻量）。
    private static let callLock = NSLock()
    private static var callCachePath = ""
    private static var callCacheOffset: UInt64 = 0
    private static var callCacheCalls: [ClientCall] = []
    private static var callCacheSkipLine = false
    /// 已并入缓存的「上一天文件」路径；非空表示跨零点尾段已合并，不再重复读。
    private static var callCachePrevPath = ""

    /// 把一段 JSONL 解析成下游调用记录（纯函数，不碰缓存/偏移）。
    private static func parseClientCalls(_ data: Data, skipFirstLine: Bool) -> [ClientCall] {
        var out: [ClientCall] = []
        var lines = String(decoding: data, as: UTF8.self).split(separator: "\n")
        if skipFirstLine, !lines.isEmpty {
            // 从文件中部起读时，第一行可能截半。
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
        // 跨零点后整段清空 32MB 缓存重建——00:0x 的「下游历史」只剩几分钟。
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
                // 日志轮转（没有可并的上一天文件）：旧缓存作废。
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
        // 再 readToEnd（这期间写入线程还能追加若干行），最后把偏移写成 size —— 少推进了这段
        // 字节，下一轮从 size 起重读，同几行被重复解析进 callCacheCalls（条数虚高，且 8000
        // 条上限被重复条目提前挤掉真实历史）。现在只在 Data 上找最后一个换行并消费到该处；
        // 整段没有完整行时偏移不动、下一轮整段重读，因此不再需要 remainder 字符串。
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

    /// 当天没有工具记录的在线客户端，最多回查最近 7 个日志文件。
    /// 只读每行末尾的轻量 JSON 字段；历史结果由调用方缓存，不进入可见客户端集合。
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
            // 从文件尾部按行扫描：最新一条命中即可停止该 key 的继续回查。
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
    /// 本地工作区副本的日志目录：部分实例/客户端写这里，不是配置里的那个。
    private static let localWorkspaceDir = "/Applications/aisandboxlocal/logs/aio-mcp"
    /// 2026-12-25 性能：目录探测（读 upstreams.json + 三处枚举/stat）结果短缓存。
    /// refreshLogs/refreshClientCalls 每 3 秒都会调用 directory()，旧实现每次重复探测；
    /// 5 秒 TTL 仍能及时跟随活跃日志目录切换，同时把探测开销压到低频。
    private static let dirLock = NSLock()
    private static var dirCache: (env: String, at: Date, path: String)?
    private static let dirCacheTTL: TimeInterval = 10

    static func directory() -> String {
        let env = ProcessInfo.processInfo.environment["AIO_MCP_LOG_DIR"] ?? ""
        if !env.isEmpty {
            return (env as NSString).expandingTildeInPath
        }
        dirLock.lock()
        defer { dirLock.unlock() }
        if let cached = dirCache, cached.env == env,
           Date().timeIntervalSince(cached.at) < dirCacheTTL {
            return cached.path
        }
        let candidates = [configuredLogDir(), localWorkspaceDir, fallbackDir]
            .compactMap { $0 }
            .filter { FileManager.default.fileExists(atPath: $0) }
        // 两个落点可能各有一半流量：固定读其中一个会让下游面板停在旧数据或全空。
        // 取「最新日志文件写入时间」最大的那个，始终读活的。
        let resolved = candidates.max(by: { newestLogDate($0) < newestLogDate($1) })
            ?? configuredLogDir() ?? fallbackDir
        dirCache = (env, Date(), resolved)
        return resolved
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
        // 2026-12-25 性能：日志按天命名（aio-mcp-YYYYMMDD.log），只需对文件名最大者 stat 一次；
        // 旧实现枚举目录后对每个文件逐个 attributesOfItem（每 5 秒 ~90 次 stat）。
        guard let items = try? FileManager.default.contentsOfDirectory(atPath: dir) else { return .distantPast }
        guard let name = items.filter({
            $0.hasPrefix("aio-mcp-") && $0.hasSuffix(".log") && !$0.contains("legacy")
        }).max() else { return .distantPast }
        let path = (dir as NSString).appendingPathComponent(name)
        if let attrs = try? FileManager.default.attributesOfItem(atPath: path),
           let date = attrs[.modificationDate] as? Date {
            return date
        }
        return .distantPast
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

    // 增量缓存：与 readClientCalls 同一套路——只解析新增字节，3 秒定时刷新不再整份重扫。
    // 窗口从 512KB 提到 16MB（实测日志增速 ~4.4MB/h，512KB 只盖 ~7 分钟，
    // 首页「近 1 小时」三卡与列表必须读满 1 小时）；缓存只保留近 2 小时事件
    // （页面最大窗 1 小时，留 1 小时余量给合并与长任务），并设总条数上限防内存无界。
    private static let readLock = NSLock()
    private static var readCachePath = ""
    private static var readCacheOffset: UInt64 = 0
    private static var readCacheEvents: [LogEvent] = []
    private static var readCacheSkipLine = false
    /// 已并入缓存的「上一天文件」路径；非空表示跨零点尾段已合并，不再重复读。
    private static var readCachePrevPath = ""
    // 兜底 id 用的行序号必须单调递增：缓存裁剪后 count 会回落，直接用 count+1 会复用旧序号。
    private static var readCacheOrdinal = 0
    private static var readCacheBootID: String?

    /// 最近的日志文件（文件名倒序，最新在前）。
    /// 日志按天切分：跨零点后「近 2 小时」必须能看到昨日尾段，只读最新一个文件会整段丢失。
    /// 2026-12-25 性能：目录枚举结果与 directory() 同样短缓存 5 秒，避免每 3 秒两路刷新重复列目录。
    private static let pathsLock = NSLock()
    private static var pathsCache: (dir: String, at: Date, paths: [String])?
    private static let pathsCacheTTL: TimeInterval = 10

    private static func recentLogPaths(in dir: String, limit: Int) -> [String] {
        pathsLock.lock()
        defer { pathsLock.unlock() }
        if let cached = pathsCache, cached.dir == dir,
           Date().timeIntervalSince(cached.at) < pathsCacheTTL {
            return Array(cached.paths.prefix(limit))
        }
        guard let items = try? FileManager.default.contentsOfDirectory(atPath: dir) else { return [] }
        let logs = items.filter {
            $0.hasPrefix("aio-mcp-") && $0.hasSuffix(".log") && !$0.contains("legacy")
        }.sorted(by: >)
        let paths = logs.map { (dir as NSString).appendingPathComponent($0) }
        pathsCache = (dir, Date(), paths)
        return Array(paths.prefix(limit))
    }

    /// 解析一段字节并追加到缓存，返回实际消费的完整行字节数（整段没有完整行时返回 nil）。
    /// `skipFirstLine` 用于从文件中部起读时丢掉被截半的首行。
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

    /// 只留近 2 小时、最多 6 万条：页面最大窗 2 小时，更早的行不会再被任何档位查到。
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
        // 取最新两个文件：最新的是今天，第二个是昨天。跨零点后「近 2 小时」要跨这两天取行。
        let paths = recentLogPaths(in: dir, limit: 2)
        guard let path = paths.first ?? latestPath(in: dir) else { return [] }
        readLock.lock()
        defer { readLock.unlock() }
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let sizeNum = attrs[.size] as? NSNumber else { return readCacheEvents }
        let size = sizeNum.uint64Value
        if path != readCachePath || size < readCacheOffset {
            // 首次或日志轮转：从尾部窗口重建缓存。
            readCachePath = path
            readCacheEvents = []
            readCacheBootID = nil
            readCachePrevPath = ""
            // 跨零点：先把上一天文件的尾部并进缓存，否则 00:0x 时「近 2 小时」只剩几分钟的行。
            // 只并一次（记进 readCachePrevPath）；之后只增量追加今天的新字节，不会重复解析。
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
        // 偏移按实际消费的完整行推进（同 readClientCalls 的 P3-5 口径），避免重复解析。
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

// MARK: - 时间与耗时格式化

func clockText(_ epoch: Double) -> String {
    guard epoch > 0 else { return "--:--:--" }
    return clockFormatter.string(from: Date(timeIntervalSince1970: epoch))
}

/// 2026-12-12 用户令：耗时统一用毫秒，避免 s/ms 混排导致右边缘参差。
func durationText(_ ms: Double?) -> String {
    guard let ms else { return "—" }
    return "\(Int(ms.rounded())) ms"
}

// MARK: - 统一卡片层级

/// 品牌蓝：取样自生效 app icon 包 AIOMCP.icon/Assets/bar.svg 的 stroke #5AC8FA
/// （与矢量标 AIOMMark.barColor 同源）。仅用于可交互控件；展示性蓝与功能绿/黄/红不动。
enum Brand {
    static let blue = Color(red: 0.353, green: 0.784, blue: 0.980)

    /// 卡片底色 = 侧栏玻璃同色（2026-12-12 用户令）。浅色取实测侧栏 #E4E3E2，
    /// 深色取对应的中性灰；这是固定色，不随桌面壁纸变化（玻璃侧栏会变）。
    static let cardFill: Color = {
        let light = NSColor(srgbRed: 0xE4 / 255.0, green: 0xE3 / 255.0, blue: 0xE2 / 255.0, alpha: 1)
        let dark = NSColor(srgbRed: 0.235, green: 0.235, blue: 0.243, alpha: 1)
        let dynamic = NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
        }
        return Color(nsColor: dynamic)
    }()

    /// 选中底色统一中性灰（2026-12-14 用户令「不要蓝色的选择框，保留原来的灰色」）：
    /// 调用表选中行、工具列表选中行共用一把尺子，深浅外观都读作灰，
    /// 不跟系统强调色（蓝）走。数值沿用 2026-12-12 之前侧栏的 0.09。
    static let selectionFill = Color.primary.opacity(0.09)
    /// 选中描边：只有工具列表用（侧栏改液态玻璃、调用表为纯填充无边框），同样中性灰。
    static let selectionStroke = Color.primary.opacity(0.12)

    /// F-06（2026-12-22）：品牌标圆底深色专属配色。浅色＝AIOMCP-AIO.icon 的藏青原值，
    /// 深色＝cardFill 深色同源中性灰（藏青底在深色玻璃上对比不足，仅剩蓝环勾边）。
    static let markBack: Color = {
        let light = NSColor(srgbRed: 0.03922, green: 0.08235, blue: 0.14118, alpha: 1)
        let dark = NSColor(srgbRed: 0.235, green: 0.235, blue: 0.243, alpha: 1)
        let dynamic = NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
        }
        return Color(nsColor: dynamic)
    }()

    /// F-06：品牌标 A 字色。浅色＝近白原值；深色改浅墨，避免纯白在深灰底上过曝。
    static let markInk: Color = {
        let light = NSColor(srgbRed: 0.949, green: 0.969, blue: 1.0, alpha: 1)
        let dark = NSColor(srgbRed: 0.88, green: 0.88, blue: 0.90, alpha: 1)
        let dynamic = NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
        }
        return Color(nsColor: dynamic)
    }()
}

/// 界面动画统一速度（2026-12-06 用户令）：全部内容动画按 0.9× 播放，
/// 时长 = 原时长 ÷ 0.9；曲线、关键帧、触发条件与相对时间节点保持原样。
/// 窗口全屏/最小化切换不走这里（另有 150–250ms 的位移自适应规则）。
/// 侧栏「删除 MCP 条目」离线兜底：只改在役 upstreams.json（不动上游进程），删前把原文件备份到 ~/.Trash。
/// 2026-12-25：主路径已改走中枢 admin/remove_upstream（停上游＋移出配置＋备份＋通知下游）；
/// 此实现保留作离线兜底，并按 raw_name 与对外名（连字符→下划线）双口径匹配。
enum UpstreamConfigStore {
    static var configURL: URL {
        URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent(".config/aisandbox/aio-mcp/upstreams.json")
    }

    /// admin/status 的 name 是连字符转下划线的对外名；upstreams.json 里是原始名。
    static func exposedName(_ raw: String) -> String {
        raw.replacingOccurrences(of: "-", with: "_")
    }

    /// 返回备份文件路径；失败抛出可读错误。
    static func deleteEntry(name: String) throws -> String {
        let url = configURL
        let data = try Data(contentsOf: url)
        guard var root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = root["upstreams"] as? [[String: Any]] else {
            throw NSError(domain: "aio.config", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: T("error.config_invalid")])
        }
        // 兼容传原始名（tencent-docs）或对外名（tencent_docs）：两种写法都命中同一条目。
        let wanted = exposedName(name)
        let kept = list.filter { entry in
            guard let raw = entry["name"] as? String else { return true }
            return raw != name && exposedName(raw) != wanted
        }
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
    /// 2026-12-25 用户令：动画提速（过渡/渐变/切换/删除更快更顺，不删任何渐变动效）。
    /// 原 0.9× 播放 → 1.8×：所有 Motion.scaled 时长减半（0.34s→0.189s），曲线与关键帧不变。
    /// 2026-12-26 19:00 用户反馈切换 MCP 动画太快：降为当前 1.8× 的 80%（1.8×0.8=1.44×，相对 0.9× 基线仍 1.6×）。
    /// 2026-12-26 20:23 用户追加：在 1.44 基础上再乘 0.8 → 1.152×（时长再 +25%，相对 0.9× 基线 1.28×；较 1.8× 为 64% 速度）。
    /// Motion.scaled 时长 = base/speed（0.34s→0.295s；1.44× 时 0.236s），曲线与关键帧不变。
    static let speed: Double = 1.152

    static func scaled(_ base: Double) -> Double { base / speed }

    static func easeOut(_ base: Double) -> Animation { .easeOut(duration: scaled(base)) }
    static func easeInOut(_ base: Double) -> Animation { .easeInOut(duration: scaled(base)) }
    static func smooth(_ base: Double) -> Animation { .smooth(duration: scaled(base)) }

    static func spring(duration base: Double, bounce: Double) -> Animation {
        .spring(duration: scaled(base), bounce: bounce)
    }
}

/// 同心圆角：以窗口半径为基准，逐层减去内边距；过小则退成直角。
enum Radii {
    static let window: CGFloat = 26
    static let gutter: CGFloat = 8
    /// 卡片圆角与窗口同心：外层 26 减去内容内距 12，得到 14；
    /// 之前差 4pt，窗口圆角与首张卡片圆角看起来不贴合。
    static let card: CGFloat = 8
    /// 统计小卡（首页三张与上游详情三张）统一圆角：两页同款，不再 18/16 各写各的。
    static let statTile: CGFloat = 8
}

/// 侧栏横向网格（x 相对侧栏列左边缘，单位 pt）。
/// 标题行与上游行共用同一文字左边缘；图标中心落在「侧栏左边缘 → 文字左边缘」的中点。
private enum SidebarGrid {
    static let rowInset: CGFloat = 8                    // 行内容相对内容区左边缘
    static let dotSlot: CGFloat = 16                    // 绿点槽（居中放 8pt 点）
    static let iconSlot: CGFloat = 40                   // 图标槽（放大一倍：32pt 图标）
    static let textGap: CGFloat = 8                     // 图标槽→文字固定间距
    // 2026-12-19：上游行固定 48pt 高、行距 6pt（AX 实测 48 / 步进 54），
    // 侧栏选中玻璃滑块按此算纵向位置，只平移不改尺寸。
    static let rowHeight: CGFloat = 48
    static let rowSpacing: CGFloat = 6

    /// 下游卡片几何（x 相对卡片左缘；卡片与上方 MCP 列表行同宽）。
    /// 2026-12-07 用户令「左下块对齐」：下游图标行第 1 格的中心与上方每行的图标槽中心同 x。
    /// 槽位数与槽间距见 `DownstreamDockLayout`（固定 5 格，不满时右侧留空槽）。
    static let dockColumnCenter: CGFloat = rowInset + dotSlot + iconSlot / 2
    /// 名称行、工具组件行的左缘：与第 1 格方形图标的左缘同 x。
    static let dockTextInset: CGFloat = dockColumnCenter - IDEIconStyle.squareDisplaySize / 2
}

/// 侧栏底色：macOS 27 SDK 的系统侧栏材质（NSVisualEffectView .sidebar + behindWindow）。
/// 与「备忘录」侧栏同源——同一材质、同一混合方式，颜色随桌面自动一致，不写死任何色值。
/// 选中态不在这里，见 sidebarUpstreamRow 的官方液态玻璃（liquidGlassCard(8)）。
private struct SidebarGlassBackground: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .sidebar
        view.blendingMode = .behindWindow
        // 与系统侧栏一致：跟随窗口是否 key，失焦时材质略微收敛。
        view.state = .followsWindowActiveState
        view.isEmphasized = false
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {
        view.material = .sidebar
        view.blendingMode = .behindWindow
    }
}

/// 把自身在窗口里的矩形回报给 SwiftUI（AppKit 口径：窗口坐标、y 向上），
/// 供「点别处取消改名」的本地鼠标监听判断这一下是不是落在按钮上。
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



/// 统一 Liquid Glass 表面（2026-12-13 用户令：侧栏、统计卡、筛选胶囊、调用列表、
/// 详情页统一到 macOS 液态玻璃语言）。
///
/// 三层结构，深浅两外观各取一套强度：
/// 1. 玻璃材质垫在内容**下层**——直接挂在外层容器上会把材质盖到内容之上（此前实测过）；
/// 2. 受光高光描边：只在上缘亮、下缘收，圆角与描边宽度全局面统一；
/// 3. 一档柔和投影给出层级：浮层（选中胶囊、菜单）比卡片更远更亮。
private struct LiquidGlassSurface: ViewModifier {
    var shape: AnyShape
    var tint: Color?
    /// 玻璃之上、内容之下的一层极淡底色：白底上给控件留出可辨的边界。
    var veil: Color?
    /// 1 = 卡片；2 = 浮层（28pt 胶囊、菜单）。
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
        // 浮层只用一条均匀发丝边；卡片用上亮下收的受光渐变描边。
        let border = floating
            ? AnyShapeStyle(Color.primary.opacity(dark ? 0.20 : 0.12))
            : AnyShapeStyle(rim)
        // 2026-12-13 方案 A：卡片叠一层与页面同色的薄纱，压平「高卡上下采样到不同壁纸色」的色差；
        // 页面本身仍与侧栏同一块 behindWindow 材质（左右透光一致），薄纱只作用在卡片内部。
        // 浮层（胶囊）不叠这层，避免把选中态洗淡。
        let effectiveVeil = veil ?? (floating ? nil
            : Color(nsColor: .windowBackgroundColor).opacity(dark ? 0.34 : 0.52))
        return content
            .clipShape(shape)
            .background {
                ZStack {
                    Color.clear.glassEffect(glassStyle, in: shape)
                    if let effectiveVeil { shape.fill(effectiveVeil) }
                }
            }
            // 2026-12-13 用户令：**整个面板不要投影**。玻璃本身带边缘折射与受光描边，
            // 再叠投影在白底上会多出一圈灰边（筛选胶囊「奇怪阴影」即此）。
            // 层级只靠材质亮度 + 描边表达：浮层 0.6pt 均匀发丝边，卡片 0.8pt 上亮下收渐变。
            .overlay(shape.stroke(border, lineWidth: floating ? 0.6 : 0.8))
    }

    private var glassStyle: Glass {
        if let tint { return .regular.tint(tint) }
        return .regular
    }
}

private extension View {
    /// 卡片级液态玻璃：圆角由调用方给（统计卡 8 / 内容卡 8），四角与描边全局面一致。
    func liquidGlassCard(_ radius: CGFloat, tint: Color? = nil) -> some View {
        modifier(LiquidGlassSurface(
            shape: AnyShape(RoundedRectangle(cornerRadius: radius, style: .continuous)),
            tint: tint, level: 1))
    }

    /// 浮层级液态玻璃：筛选胶囊等 28pt 控件。
    func liquidGlassCapsule(tint: Color? = nil, veil: Color? = nil) -> some View {
        modifier(LiquidGlassSurface(shape: AnyShape(Capsule(style: .continuous)),
                                    tint: tint, veil: veil, level: 2))
    }
}

/// 外层卡片：只有一个玻璃层，裁到圆角内，再统一加一档阴影。
private struct GlassCardModifier: ViewModifier {
    var radius: CGFloat
    func body(content: Content) -> some View {
        content.liquidGlassCard(radius)
    }
}

/// 外层卡片（同心版）：标题卡与其它卡片同一材质、同一 8pt 圆角。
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

/// 统计数值卡内容（首页四卡与上游详情四卡共用）：数值居中左半、图标+标签居中右半。
/// 背景由调用方提供：两页统一叠 glassCard(Radii.statTile)，不再一页玻璃一页轻填充。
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
                // 三张统计卡的数字变化走滚动过渡，和工具/队列数字同一节奏。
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

    static func isWarn(_ e: LogEvent) -> Bool {
        e.level == "warn"
    }

    private static var cache: (key: String, value: HubHealth)?

    /// 2026-12-25 性能：健康评估要全量扫 logs（数千条）三遍；按状态/日志指纹 + 5 秒桶
    /// 单槽缓存，避免每次 ContentView 重算都重复扫描。5 秒桶只影响 30 分钟窗边界的最多 5 秒延迟。
    private static func cacheKey(status: HubStatus, logs: [LogEvent], now: TimeInterval) -> String {
        let upstreams = status.upstreams.map {
            "\($0.name)|\($0.displayLabel)|\($0.enabled ? 1 : 0)|\($0.ready ? 1 : 0)|\($0.qlen)|\($0.active)"
        }.joined(separator: ";")
        let oauth = status.oauth.map { "\($0.key):\($0.value.state)" }.sorted().joined(separator: ",")
        let health = status.health?.reasons?
            .map { "\($0.code ?? ""):\($0.count ?? 0)" }.joined(separator: ",") ?? ""
        let bucket = Int(now / 5)
        return "\(L10n.current.rawValue)|\(bucket)|\(logs.count)|\(logs.first?.id ?? "")"
            + "|\(logs.last?.id ?? "")|\(status.process_qlen ?? -1)|\(status.process_active ?? -1)"
            + "|\(upstreams)|\(oauth)|\(status.health?.status ?? "")|\(health)"
    }

    static func evaluate(status: HubStatus?, logs: [LogEvent]) -> HubHealth {
        guard let status else {
            return HubHealth(level: .error, reasons: [T("health.no_status")])
        }
        let now = Date().timeIntervalSince1970
        let key = cacheKey(status: status, logs: logs, now: now)
        if let hit = cache, hit.key == key { return hit.value }
        let recent = logs.filter { $0.epoch > 0 && now - $0.epoch <= recentWindow }

        let errorLogs = recent.filter(isError)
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

        // 2026-12-07 用户拍板 B 案：健康点只看实时就绪与现有故障信号，
        // 不再用近 30 分钟掉线日志染色——上游被重启后已恢复就不该继续红。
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
            let value = HubHealth(level: .error, reasons: red + yellow)
            cache = (key, value)
            return value
        }
        // 2026-12-07：颜色只由真实故障决定；队列/运行中/近 30 分钟 warn 与
        // 工具级错误仍写入 reasons（悬停说明可见），但不再把点染黄。
        let value = HubHealth(level: .ok, reasons: yellow)
        cache = (key, value)
        return value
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

// 下游客户端目录、显示名与自动化身份过滤统一在 `ClientCatalog.swift`。
// 它是纯 Foundation 逻辑，可由 Swift 测试直接执行，不依赖 SwiftUI。
// 图标映射（key → 浅/深 PNG → SF Symbol 兜底 → 绘制比例）统一在 `IDEIconStyle.swift`，
// 本文件只负责按外观取资源并渲染。

/// IDE 在线时的品牌色（SF Symbol 填充色）；离线统一 .secondary 灰。
func ideTint(_ key: String) -> Color {
    switch key {
    case "trae": return .blue
    case "workbuddy": return .purple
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
    ClientCatalog.shortAppName(s)
}

/// 应用自身显示名（侧栏标题 / 窗口标题同源）。
let appDisplayName = shortAppName("AIO MCP Manager")

/// 按客户端自报名匹配显示目录；未收录的真实客户端返回稳定的 x- key。
func ideKey(_ clientName: String) -> String? {
    ClientCatalog.key(for: clientName)
}

/// 是否展示为下游客户端。品牌本身不是测试或自动化证据，不能按 Kimi/MiniMax 等名称误杀。
func isDownstreamClient(_ client: String) -> Bool {
    ClientCatalog.isVisibleDownstream(client)
}

/// 下游显示名：常见 AI 编程客户端用产品名，其余保留调用方自报名称。
func ideDisplayName(_ client: String) -> String {
    ClientCatalog.displayName(for: client, unknownLabel: T("client.unknown"))
}

func normUpstream(_ s: String) -> String {
    s.replacingOccurrences(of: "-", with: "_").lowercased()
}

/// 日志事件是否属于今天（本地日历日，按 ISO ts 前 10 位比较）。
/// 2026-12-04 审查 P2-5：旧实现每判一条就新建一个 DateFormatter——上游详情页每次渲染都要对
/// 整窗日志逐条调用，而 1 秒定时器每帧都触发渲染，等于每秒上千次 formatter 构造，是「滑动卡顿」
/// 的实际来源之一。改为 30 秒缓存的日历日前缀（跨零点自动过期）；只在主线程调用，无需加锁。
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

/// 读取 bundle / 开发目录中的 PNG 资源；IDE 与上游两处图标库共用。
/// 顺序：bundle 根目录 → bundle 的 Resources 子目录 → 源文件同级的 Resources（开发态产物）。
/// 2026-12-04 审查 P3-1：旧第三项写死 `~/...` 开发者绝对路径——分发的 .app
/// 永远命中不到（全靠 build_gui.sh 显式拷贝进 bundle），还把本机目录泄露进产物。
/// 现由 #filePath 推导源码目录，任何机器上开发态都能兜底；解码失败仍返回 nil 由调用方回退。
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

/// 下游 IDE 图标：本机真实 logo PNG（在线原色 / 离线灰度），无 PNG 的 IDE 回退 SF Symbol。
/// 悬停显示「名称 · online/offline」。size 可变：灵动岛首枚放大、列表行缩小。
private struct IDEIcon: View {
    /// 深色模式下把带白底的品牌 PNG 压暗，避免夜间刺眼；矢量符号本身已自适应。
    @Environment(\.colorScheme) private var scheme

    let key: String
    let label: String
    let online: Bool
    var size: CGFloat = 22
    /// 表格行内关闭 tooltip（每行一个跟踪区会拖慢整表重排）。
    var showsHelp: Bool = true
    /// 2026-12-12：表格里图标必须严格占满槽位（1:1），否则按品牌 scale 放大后会
    /// 对称溢出 16pt 槽，导致各行左缘/高度不一致（实测 514/515、20/18）。
    var fitSlot: Bool = false

    /// 全部品牌/兜底 PNG 只加载一次；资源名与映射来自 IDEIconStyle 描述表。
    private static let pngs: [String: NSImage?] = Dictionary(
        uniqueKeysWithValues: IDEIconStyle.allResourceNames.map { ($0, loadBundledPNG($0)) })

    var body: some View {
        let descriptor = IDEIconStyle.descriptor(for: key)
        let resource = scheme == .dark ? (descriptor.dark ?? descriptor.light) : descriptor.light
        let icon = Group {
            if let name = resource, let image = Self.pngs[name] ?? nil {
                Image(nsImage: image)
                    .resizable().aspectRatio(contentMode: .fit)
                    // 几何唯一入口：按目标边长直接渲染位图，不再画小图后 scaleEffect 放大。
                    .frame(width: fitSlot ? size : IDEIconStyle.visualSize(key: key, slot: size),
                           height: fitSlot ? size : IDEIconStyle.visualSize(key: key, slot: size))
                    // 布局仍占原 size 槽位，放大只向槽内两侧均分溢出，不撑高侧栏行。
                    .frame(width: size, height: size)
                    .grayscale(online ? 0 : 1)
                    .opacity(online ? 1 : 0.45)
            } else {
                // 无品牌 PNG 的已知客户端用明确 SF Symbol；未知进程在上面的描述里走 appintent。
                Image(systemName: descriptor.symbol)
                    .font(.system(size: size * 0.68, weight: .medium))
                    .foregroundStyle(online ? ideTint(key) : Color.secondary.opacity(0.45))
                    .frame(width: size, height: size)
            }
        }
        // 表格每行都有图标，逐行挂 .help 会给每行建一个 tooltip 跟踪区，
        // 分屏缩放时整表重排会明显变慢；列表场景显式关闭，侧栏仍保留。
        if showsHelp {
            icon.help("\(label) · \(online ? "online" : "offline")")
        } else {
            icon
        }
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
    case "appintent", "app_intent": return "sparkles.square.filled.on.square"
    case "secretcli": return "key.fill"
    // 会话标题用系统自带的文字光标图标，语义比 App Intents 菱形更准确。
    case "title-refresh", "title_refresh": return "character.cursor.ibeam"
    case "kimi_cu_browser": return "globe"
    // 2026-12-07：补两条专属符号，避免回退成与其它上游重复的 AIO 标（深色/浅色下都更好辨认）。
    case "pandoc": return "doc.on.doc.fill"
    case "apple_shortcuts", "apple-shortcuts": return "sparkles"
    default: return nil
    }
}

/// 无官方 PNG 的上游用彩色 SF Symbol（语义色），保证侧栏上游全部彩色。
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

/// 侧栏上游图标：全部彩色——有官方彩色 PNG 用原色 PNG
/// （KimiCU 蓝显示器 / GitHub 紫底白猫 / Motrix 紫渐变 / 桌面管家青底芯片），
/// 其余上游走彩色 SF Symbol；无匹配回退 AIOMMark。
private struct UpstreamIcon: View {
    /// 深色模式下压暗带白底的官方 PNG，矢量符号保持原色。
    @Environment(\.colorScheme) private var scheme

    let name: String
    /// 默认 28 = 侧栏行图标；表格等小尺寸场景传 14。
    var size: CGFloat = 28

    /// PNG 只加载一次，避免列表刷新时反复读盘；解码失败返回 nil 由调用方回退。
    private static let kimiIcon: NSImage? = loadBundledPNG("ide-kimi")
    /// GitHub 官方黑白猫标（透明底）：按模板图着色，浅色模式黑色、深色模式白色。
    private static let githubMark: NSImage? = loadBundledPNG("github-mark")
    private static let motrixIcon: NSImage? = loadBundledPNG("motrix-icon")
    private static let desktopCommanderIcon: NSImage? = loadBundledPNG("desktop-commander-color")
    private static let appIntentIcon: NSImage? = loadBundledPNG("appintent")
    // 夜间版：深底浅色图形，随系统外观切换。
    private static let kimiIconDark: NSImage? = loadBundledPNG("ide-kimi-dark")
    private static let motrixIconDark: NSImage? = loadBundledPNG("motrix-icon-dark")
    private static let desktopCommanderIconDark: NSImage? = loadBundledPNG("desktop-commander-color-dark")
    private static let appIntentIconDark: NSImage? = loadBundledPNG("appintent-dark")

    /// 官方彩色 PNG 资源；缺失则回退彩色 SF Symbol。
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
                // 会话中枢与顶部 AIO MCP 使用完全相同的品牌标、尺寸和中心，
                // 不再使用另一套带底板/内边距的图标。
                AIOMMark(size: size)
            } else if normUpstream(name) == "github", let mark = Self.githubMark {
                // 2026-12-07：GitHub 用官方黑白猫标，随外观自动反色（浅色黑 / 深色白）。
                Image(nsImage: mark)
                    .resizable()
                    .renderingMode(.template)
                    .foregroundStyle(.primary)
                    .aspectRatio(contentMode: .fit)
            } else if let image = Self.officialImage(for: name, dark: scheme == .dark) {
                // 官方标按当前外观取对应版本（日间原色 / 夜间深底），不做整体反相。
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
            } else if let symbol = upstreamSymbol(name) {
                Image(systemName: symbol)
                    .font(.system(size: size * 0.61, weight: .medium))
                    .foregroundStyle(upstreamSymbolTint(name))
            } else {
                // 默认 AIO 标与会话中枢同尺寸，避免落在 0.57 缩放时显得过小。
                AIOMMark(size: size)
            }
        }
        // 与应用标统一图形比例；PNG 自身留白由同一画布吸收。
        .frame(width: size, height: size)
    }
}

/// 全文件唯一的剪贴板写入口，避免重复的 clearContents / setString 样板。
/// F-05（2026-12-22）：sensitive=true 走 SensitivePasteGuard（Concealed/Transient 标记＋
/// 30 秒归属自清），令牌等密钥值不得裸写剪贴板（对齐 secretcli SecretManager 侧纪律）。
private func copyText(_ text: String, sensitive: Bool = false) {
    if sensitive {
        // copyText 本体非隔离；SensitivePasteGuard 是 @MainActor，经 Task 落主线程执行
        Task { @MainActor in
            SensitivePasteGuard.shared.write(text)
        }
        return
    }
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
}

/// F-05：敏感值剪贴板守护。写入口加 ConcealedType/TransientType 标记（剪贴板历史类工具
/// 不收录），30 秒后仅当 changeCount 未变（没人覆盖）时主动清掉；退出/手动 clearOwn
/// 只清「本 App 写入且仍在」的值，不误清用户后续复制的内容。
@MainActor
final class SensitivePasteGuard {
    static let shared = SensitivePasteGuard()
    private var baseline: Int?
    private var work: DispatchWorkItem?

    func write(_ text: String) {
        // F-01（2026-12-23）：新写入先取消旧定时器；闭包捕获本次写入的 changeCount，
        // 旧定时器到点时只认自己的基线，避免清掉后一次复制的令牌或清空新状态。
        work?.cancel()
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
        // nspasteboard.org 约定标记：声明即表示「内容敏感，历史工具勿收录」
        pb.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
        pb.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))
        let expected = pb.changeCount
        baseline = expected
        let w = DispatchWorkItem { [weak self] in
            // 仅当归属仍属本次写入且剪贴板未被后续复制/篡改时才清空。
            guard let self else { return }
            if self.baseline == expected, NSPasteboard.general.changeCount == expected {
                NSPasteboard.general.clearContents()
                self.baseline = nil
                self.work = nil
            }
        }
        work = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 30, execute: w)
    }

    /// 仅清「本 App 写入且仍留在剪贴板」的值（退出用）
    func clearOwn() {
        work?.cancel()
        work = nil
        if let b = baseline, NSPasteboard.general.changeCount == b {
            NSPasteboard.general.clearContents()
        }
        baseline = nil
    }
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

    /// 单次请求的等待预算。2026-12-04 审查 P3-6：原先所有调用共用 15 秒，
    /// 但 admin/set_enabled 在服务端是同步 start_once（start_timeout_sec=30）、
    /// admin/kill_switch 要串行起停全部上游、tools/call 补取结果对齐 wait_limit(60)，
    /// 15 秒到点会让界面报「请求超时」而后端其实改成功——状态显示与真实配置分叉。
    /// 慢档给足预算，其余仍按原 15 秒，不改任何调用语义。
    static func timeout(for method: String) -> TimeInterval {
        switch method {
        case "admin/set_enabled", "admin/kill_switch", "admin/remove_upstream",
             "admin/set_upstream_tools_enabled", "admin/set_tools_enabled",
             "admin/set_static_token":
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
    /// 上一轮序列化结果（sortedKeys 后同内容同字节）：直接比 Data（值语义），
    /// 不再每轮把整个响应 base64 编成一个长字符串。
    /// 2026-12-25 性能：admin/status 的 UI 相关字段指纹；只有它变化才写 @State。
    @State private var lastStatusFingerprint = ""
    /// 2026-12-25 性能：admin/tools 上一轮原始响应快照（CF 值比较判重，避免每 2 秒把
    /// 300KB 工具 JSON 重新序列化）；仅在内容变化时替换。
    @State private var lastToolsSnapshot: NSDictionary?
    // admin/status 或 admin/tools 取数失败的提示（不再静默吞掉，界面显示旧值时用户能分辨）。
    @State private var refreshError: String?
    // 刷新代次：旧请求的 15 秒超时回调不能把已经恢复的界面重新标成“请求超时”。
    @State private var refreshSeq = 0
    /// 窗口尺寸动画进行中：隐藏的首页面板钉在原尺寸，不参与每帧重排。
    @State private var frameAnimating = false
    /// 首次启动已完成：内容视图重挂后的再次 onAppear 不再重置页面；
    /// 定时器/滚动监听不受此标志影响，每次 onAppear 都无条件恢复。
    @State private var didBootstrap = false
    /// 详情列自身尺寸（不含侧栏）。首页面板在窗口尺寸动画期间钉这个宽度，
    /// 钉窗口内容宽度会把 1100 塞进 812 的列里，整页被撑出去再弹回。
    @State private var detailSizeBox = ContentSizeBox()
    @State private var resizeResetBox = ResizeResetBox()
    @State private var clientCallsScanSeq = 0
    /// 2026-12-07：下游调用记录每 3 个 1 秒 tick 才落地一次，避免整树每秒重算。
    @State private var logsScanSeq = 0
    @State private var selected: String? = HomeKey.id
    /// 2026-12-12 用户令：侧栏支持右滑置顶、左滑删除 MCP 条目（照备忘录）。
    @AppStorage("aio.pinnedUpstreams") private var pinnedRaw: String = ""
    @State private var swipedRow: String?
    @State private var pendingDelete: UpstreamInfo?
    @State private var deleteNotice: String = ""
    /// 2026-12-25：删除失败走醒目 alert（不再只留 4 秒灰字），原因保留到用户关闭。
    @State private var deleteError: String?
    /// 2026-12-25：删除动画用（Notes 同款过渡）——RPC 确认删除成功后，把下一次 admin/status
    /// 真值回填放进 spring 事务应用，让列表按服务端真值移除该行并触发过渡；不做本地隐藏。
    @State private var animateStatusOnce = false
    /// 2026-12-12 用户令：行偏移做成连续量，拖动过程中实时跟随，松手按速度吸附。
    @State private var rowOffsets: [String: CGFloat] = [:]
    /// 2026-12-12 用户令：妙控鼠标/触控板横向滑动适配。
    @State private var scrollMonitor: Any?
    @State private var rowFrames: [String: CGRect] = [:]
    /// 关闭态下右滑累计量（触控板/妙控鼠标置顶判据）。
    @State private var rightAccum: [String: CGFloat] = [:]
    /// 每行的滚动收尾任务：妙控鼠标事件常常没有 phase，只能靠"停手"结算。
    @State private var finalizeWork: [String: DispatchWorkItem] = [:]
    /// 2026-12-12：一次横向手势锁定一个行——否则纵向滚动时列表在动，
    /// 指针经过的每一行都会累计右滑量，收尾时被一起置顶。
    @State private var swipeRow: String?
    /// 收尾冷却：防止惯性事件在列表重排后又锁到另一行，造成一次手势连改多行。
    @State private var swipeCooldownUntil: Date = .distantPast
    /// 2026-12-12 实测：一次右滑之后鼠标还会继续送 0.4–0.5s 的尾巴事件。
    /// 记下上一个滚动事件的时刻，用来区分「同一手势的尾巴」和「新手势」。
    @State private var lastScrollAt: Date = .distantPast
    /// 当前这段滚动事件流是否已经结算过（置顶/展开/收回）。
    /// 结算后行锁**不清**，后续尾巴全部绑定在这一行上被忽略；只有静默 ≥120ms 才解锁。
    /// 这样既不会把尾巴算到相邻行（级联），也不会因为"判尾巴"丢掉真实新手势的起始帧。
    @State private var swipeSpent = false
    // 2026-12-19：侧栏选中高亮改由列表底层单块玻璃按行号平移定位，
    // 不再用 matchedGeometryEffect（玻璃逐帧重算几何会掉帧）。
    // 导航历史：返回键按用户实际访问来源回退（首页/上游详情/日志页），不做固定跳转。
    @State private var navHistory: [String] = []
    @State private var logs: [LogEvent] = []
    @State private var clientCalls: [LogTail.ClientCall] = []
    @State private var showAddMCP = false
    @State private var showAddAuth = false
    // Downstream 在线判定统一口径：最近一次 tool_call 日志时间戳 + 固定 5 分钟窗口。
    // 整组状态每 1 秒重算一次（活跃排序/亮暗随时更新）；窗口重新激活时立即重算。
    @State private var ideNow = Date()
    // 下游 IDE 胶囊 n 选 1：nil=默认跟随「正在亮的第一个」；用户点选后按所选显示。
    // 2026-12-07：信息区固定显示——再点当前图标不再收起，点其它图标只切换显示对象。
    @State private var expandedIDE: String?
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

/// 按下游 IDE 聚合其调用过的上游。IDE 身份来自 MCP initialize 自报的 clientInfo.name
/// （hub 已记为 client_name）；Trae 与 Trae CN 归一为同一 key 合并，未知客户端回退通用 key。
/// 2026-12-04 审查 P2-6：同一份聚合在一次渲染里被引用 5 处（空态判断、ForEach、每枚图标的
/// showing、displayedIDE 内部两处），每处都对最多 8000 条调用记录重建 Set 再排序；而 ideNow
/// 每秒推进会让整棵视图重算，等于每秒白做五遍全量聚合。改为按「秒级时间戳 + 记录集合首末
/// 指纹」的单槽缓存：同一秒内多次引用直接复用，跨秒或出现新记录才重算。
/// 缓存只在主线程渲染路径读写，无需加锁。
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

/// clientInfo 是 MCP 协议内的首选身份；App 进程名只在客户端未自报时兜底。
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

/// 侧栏图标最多显示 6 个：当前连接优先，其余按最近调用时间补齐；
/// 超过 30 分钟离线阈值的客户端不再纳入。
private var visibleDownstreamIDEs: [DownstreamIDE] {
    DownstreamVisibility.topVisible(history: downstreamIDEs,
                                  presence: activeDownstreamPresence,
                                  now: ideNow.timeIntervalSince1970,
                                  onlineWindow: ideOnlineWindow,
                                  hideWindow: ideHideWindow)
}

/// 纯聚合：不读视图状态，便于缓存键与结果一一对应。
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
    // 不在 presence 合并前按 hideWindow 删除：在线但超过 30 分钟未调用的客户端
    // 仍需保留 upstreams/latestTool；最终可见性由 DownstreamVisibility 统一决定。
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
            // 侧栏固定展开，不再提供收起入口。
            NavigationSplitView(columnVisibility: .constant(.all)) {
                sidebar
            } detail: {
                detail
            }
            // 保持系统 balanced 布局；可见性事务已禁用动画。
            .navigationSplitViewStyle(.balanced)
        }
        .id(i18n.lang)
        // 2026-12-12 用户令：根视图不再铺不透明底色，侧栏交给系统侧栏材质（27 SDK 液态玻璃），
        // 与「备忘录」同源；详情列自己铺不透明底，避免桌面从内容区透出。
        .containerBackground(.clear, for: .window)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("aio.window.root")
        .accessibilityLabel(Text(appDisplayName))
        // 侧栏固定展开。根视图不声明 1100 的 split minWidth，避免被当成
        // 详情列下限；整窗最小尺寸由 contentView 约束负责（见 WindowSizeNormalizer）。
        .frame(idealWidth: 1100, maxWidth: .infinity,
               idealHeight: 820, maxHeight: .infinity)
        // 分屏/全屏拉出后回落到最小尺寸，避免留着一个超大空窗。
        .background(WindowSizeNormalizer())
        // 去掉系统侧栏开关：侧栏固定展开，不再提供收起入口（纯 SwiftUI 修饰符）。
        .toolbar(removing: .sidebarToggle)
        .onAppear {
            // 快照动画、换语言（.id(i18n.lang)）或窗口重开都会让内容视图换下再装回，
            // onAppear 随之再触发一次。再次出现不得把详情页重置回首页，但定时器与
            // 滚动监听必须无条件恢复：onDisappear 已把它们停掉，这里若跟着早退，
            // 2s/3s/1s 轮询和侧滑手势就永久停摆。两者各自幂等
            // （startTimers 先 stopTimers；installScrollMonitor 先 guard nil）。
            RuntimeDiag.log("onAppear didBootstrap=\(didBootstrap) timers=\(statusTimer != nil)")
            if !didBootstrap {
                didBootstrap = true
                selected = HomeKey.id
                refresh()
                refreshLogs()
            }
            startTimers()
            installScrollMonitor()
        }
        .onDisappear {
            RuntimeDiag.log("onDisappear timers=\(statusTimer != nil) monitor=\(scrollMonitor != nil)")
            stopTimers()
            if let m = scrollMonitor { NSEvent.removeMonitor(m); scrollMonitor = nil }
        }
        // 窗口尺寸变化期间（双击最大化动画、拖拽缩放）隐藏首页不参与每帧重排；
        // 尺寸停止变化 0.15 秒后恢复跟随。
        // 只认主窗口自己的尺寸变化：菜单/气泡/截图等辅助窗口也会发 didResizeNotification，
        // 不过滤的话点一次筛选胶囊就会把 frameAnimating 点亮，首页被钉成窗口内容宽度后撑出容器。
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
        // 2026-12-28：首页「授权」卡「添加授权」表单（选上游 / 自定义名称 + 填凭据）。
        .sheet(isPresented: $showAddAuth) {
            AddAuthSheet(client: client,
                         upstreams: status?.upstreams ?? [],
                         oauth: status?.oauth ?? [:],
                         onSaved: { refresh() })
        }
        // 2026-12-12 用户令：删除必须弹确认，确认后真的移除该 MCP 条目。
        // 2026-12-25：用 presenting 把条目值直接交给按钮闭包——原先按钮里再读
        // pendingDelete，isPresented setter 先置 nil 时会静默 return；删除改走中枢
        // admin/remove_upstream（停上游＋移出配置＋通知下游），不再由 GUI 直写文件。
        .alert(T("delete.title"), isPresented: Binding(
            get: { pendingDelete != nil },
            set: { if !$0 { pendingDelete = nil } }
        ), presenting: pendingDelete) { up in
            Button(T("delete.confirm"), role: .destructive) { performDelete(up) }
            Button(T("cancel"), role: .cancel) { pendingDelete = nil }
        } message: { up in
            Text(T("delete.body", up.displayLabel))
        }
        // 删除失败必须让用户看到原因：独立 alert，保留到用户关闭。
        .alert(T("delete.failed_title"), isPresented: Binding(
            get: { deleteError != nil },
            set: { if !$0 { deleteError = nil } }
        )) {
            Button(T("close"), role: .cancel) { deleteError = nil }
        } message: {
            Text(deleteError ?? "")
        }
    }

    /// 侧栏底部「下游客户端」：标题行 + 一张底框卡片。卡片内一排 IDE 图标（6 等格，只占前几格），
    /// 下方固定显示所选 IDE 的名称与两个工具组件；默认选「正在亮的第一个」，点其它图标切换。
    /// 亮暗分级沿用灵动岛口径：5 分钟内在线亮色置前、5–30 分钟暗淡后退、超过 30 分钟消失。
    private var sidebarDownstreamDock: some View {
        VStack(alignment: .leading, spacing: 10) {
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
                    // 2026-12-25 用户令：空状态（空包）区域默认中心对齐，不再按文字网格左挂。
                    .frame(maxWidth: .infinity, alignment: .center)
            } else {
                // 底框卡片：一排图标 n 选 1；默认展示「正在亮的第一个」的名称与子项，
                // 用户点选其它图标即切换。信息区固定显示，再点当前图标不会收起。
                VStack(alignment: .leading, spacing: 6) {
                    // 2026-12-10 用户令（第二轮）：下游图标改成「固定槽位」——共 5 格，
                    // 客户端从最左格起依次占位，不足 5 个时右侧留空槽。
                    // 这样亮起第 4、5 个客户端时，前 3 个图标不会重排（旧版按人数均分 Spacer）。
                    // 几何：卡片内容宽 184 = 5×32 + 4×6；首格左缘即 dockTextInset(28)，
                    // 首格中心 x=56 与上方 MCP 图标中心同线；左右边距恒为 28/28。
                    // 行高锁 32pt，避免占位块把整张卡片拉高。
                    HStack(spacing: 0) {
                        ForEach(0..<DownstreamDockLayout.slotCount, id: \.self) { slot in
                            Group {
                                if slot < visibleDownstreamIDEs.count {
                                    downstreamDockButton(visibleDownstreamIDEs[slot])
                                } else {
                                    // 空槽只占位、不可点：后出现的客户端不会挪动已有图标。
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
                            // 名称行与工具组件行左缘统一对到第 1 格方形图标的左缘，不随所选图标移动。
                            Text(d.name)
                                .font(.system(size: 12, weight: .semibold))
                                .lineLimit(1)
                                .minimumScaleFactor(0.7)
                                .fixedSize()
                                .contentTransition(.opacity)
                                .foregroundStyle(ideIsOnline(d) ? Color.primary : Color.secondary.opacity(0.55))
                                .frame(height: 18)
                                .opacity(ideIsOnline(d) ? 1 : 0.65)
                            // 两个工具组件同一行：左右各占一半、各自靠左，
                            // 每个组件自带箭头；字号固定不随长度缩放，保证两栏高度一致。
                            HStack(spacing: 8) {
                                let tools = Array((d.recentTools.isEmpty ? [d.latestTool].compactMap { $0 } : d.recentTools).prefix(2))
                                ForEach(0..<2, id: \.self) { index in
                                    HStack(spacing: 2) {
                                        if index < tools.count {
                                            Image(systemName: "arrow.turn.down.right")
                                                .font(.system(size: 9, weight: .semibold))
                                                .foregroundStyle(.secondary)
                                                .transition(.opacity)
                                        }
                                        Text(index < tools.count ? tools[index] : "—")
                                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                                            .foregroundStyle(index < tools.count
                                                             ? HierarchicalShapeStyle.secondary
                                                             : HierarchicalShapeStyle.tertiary)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                            .contentTransition(.opacity)
                                            .help(index < tools.count ? tools[index] : "")
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                }
                            }
                        }
                        // 卡片内不再展示上游来源行。
                        .padding(.top, 2)
                        .padding(.leading, SidebarGrid.dockTextInset)
                        .padding(.trailing, 20)
                        .transition(.opacity)
                        // 2026-12-25 用户令：客户端切换时名称/工具行 cross-fade（与点击的 withAnimation 同步）。
                        .animation(Motion.smooth(0.24), value: displayedIDE?.key)
                    }
                }
                // 卡片左右边与上方 MCP 列表行同宽（同走侧栏 12pt 内距），圆角 14 与窗口同心。
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                // 2026-12-13 用户令：侧栏底部这张卡也要与其它卡同一套液态玻璃（原来是一块纯填充灰）。
                .liquidGlassCard(8)
            }
        }
        .padding(.vertical, 2)
        .onAppear(perform: loadDeviceModel)
    }

    /// 下游图标行的一个格子：图标 + 点击切换信息区 + 无障碍标签。
    /// 槽位宽度由调用方用 `.frame` 统一固定，这里只负责内容，避免各图标自带宽度差异。
    private func downstreamDockButton(_ d: DownstreamIDE) -> some View {
        let online = ideIsOnline(d)
        let showing = displayedIDE?.key == d.key
        return Button {
            // 不用位移动画：底部面板高度变化会推动上方 ScrollView，
            // 在分屏滚动时表现为侧栏整体拉伸/抖动。
            // 2026-12-25 用户令：切换下游客户端用柔和 cross-fade，不再瞬切；
            // 只渐隐/渐显文字与工具行（内容不位移），沿用面板统一 Motion 曲线。
            withAnimation(Motion.smooth(0.24)) {
                expandedIDE = d.key
            }
        } label: {
            // 图标已裁掉透明留白；方形图标画到 32pt（IDEIconStyle.visualSize），
            // 与上游 MCP 图标同列对比时不显小。图标本身不改颜色、不改材质。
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

    /// 单个下游 IDE 是否处于 5 分钟在线窗。
    private func ideIsOnline(_ d: DownstreamIDE) -> Bool {
        d.present || (d.lastCall > 0 && ideNow.timeIntervalSince1970 - d.lastCall <= ideOnlineWindow)
    }

    /// 当前应展示信息的下游 IDE：手动选中优先；默认跟随正在亮的第一个（无在线则取最靠前）。
    /// 2026-12-04 审查 P3-8：过去手选项一旦掉出 30 分钟隐藏窗就直接返回 nil——胶囊整块信息
    /// 消失，必须再点一次图标才恢复，而其他在线 IDE 明明还在列表里。现在手选项失效时
    /// 回落到默认口径（在线第一个 → 列表第一个）。
    /// 2026-12-07：信息区固定显示，不再有「收起」状态。
    private var displayedIDE: DownstreamIDE? {
        if let key = expandedIDE, let picked = visibleDownstreamIDEs.first(where: { $0.key == key }) {
            return picked
        }
        // 默认选「在线且有真实调用记录」的第一个；只有连接、没有任何工具或上游的
        // 空壳客户端不抢首位，否则卡片会只剩一个破折号、看不到工具与箭头。
        return visibleDownstreamIDEs.first(where: { ideIsOnline($0) && Self.hasDisplayData($0) })
            ?? visibleDownstreamIDEs.first(where: { ideIsOnline($0) })
            ?? visibleDownstreamIDEs.first
    }

    /// 卡片是否有可展示内容（工具名或上游链接）。
    private static func hasDisplayData(_ d: DownstreamIDE) -> Bool {
        !d.recentTools.isEmpty || d.latestTool != nil || !d.upstreams.isEmpty
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 8) {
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
                    // 2026-12-12 实测修正：标题按钮本身已由父级 VStack 的 padding(12) 对齐，
                    // 再加 rowInset 会把绿灯推右 8pt（截图实测标题点 35.8pt vs 各行 27.5pt）。
                    // 这里不再补内缩，两者同中心。
                }
                .buttonStyle(.plain)
                .help(health.helpText)
                .accessibilityIdentifier("aio.sidebar.home")
                .accessibilityLabel(Text(appDisplayName))
                .accessibilityValue(Text(health.title))
                .accessibilityHint(Text(health.helpText))
            }
            // 2026-12-12 用户令：侧栏标题行中心对齐右侧标题卡中心（77.75pt），实测差 5.5pt。
            .padding(.top, 9.5)
            .padding(.leading, 8)

            // 上游标题固定在滚动区外：下方的上游行滚动时，标题与「+」不跟着移动。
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
                        // 2026-12-07：macOS 27 SDK 的液态玻璃（带色），与返回钮同一材质、
                        // 同一 36pt 正圆；窗口不是最前面时蓝色褪成灰色。
                        .glassEffect(.regular.tint(controlActiveState == .key ? Brand.blue : Color.gray)
                                        .interactive(), in: .circle)
                }
                .buttonStyle(.plain)
                .help(T("add.help"))
                .accessibilityIdentifier("aio.sidebar.add")
                .accessibilityLabel(Text(T("add.help")))
            }
            // 三区块标题同网格：文字左缘 = 点槽 16 + 图标槽 40 + 间距 8（相对内容区）。
            .padding(.leading, SidebarGrid.rowInset + SidebarGrid.dotSlot
                     + SidebarGrid.iconSlot + SidebarGrid.textGap)
            // 2026-12-12 用户令：「+」与行尾 pin 图标同一条中心线（实测 pin 中心比「+」中心
            // 靠左 4pt，故右内距 -4 → 0）。
            .padding(.trailing, 0)
            // 2026-12-12 用户令：Upstreams 行顶边对齐右侧统计卡顶边（122.5pt），实测差 1.5pt。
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
                let rows = sortedUpstreams(status?.upstreams ?? [])
                VStack(alignment: .leading, spacing: SidebarGrid.rowSpacing) {
                    // 置顶项按置顶顺序在前，其余按显示名升序（中文按系统本地化顺序）。
                    ForEach(rows) { up in
                        sidebarUpstreamRow(up)
                            // 2026-12-25 用户令：MCP 删除用 Notes 同款过渡——行向左滑出并渐隐，
                            // 其余行按既有 spring 弹性收拢；不做瞬移。
                            .transition(.asymmetric(
                                insertion: .opacity,
                                removal: .move(edge: .leading).combined(with: .opacity)
                            ))
                    }
                }
                // 2026-12-19 用户反馈「MCP 间滑块很卡」：原来选中行各自挂
                // matchedGeometryEffect + 液态玻璃，切换时玻璃几何逐帧变化、每帧重采样，
                // 弹簧动画一路掉帧。改成列表底层只放**一块**定尺玻璃，按选中行号算纵向
                // 位置，切换时只平移 offset（尺寸不变，玻璃不用每帧重建）。
                .background(alignment: .topLeading) {
                    if let idx = rows.firstIndex(where: { $0.name == selected }) {
                        Color.clear
                            .liquidGlassCard(8)
                            .frame(height: SidebarGrid.rowHeight)
                            .offset(y: CGFloat(idx) * (SidebarGrid.rowHeight + SidebarGrid.rowSpacing))
                            .allowsHitTesting(false)
                    }
                }
                // 2026-12-12 用户令：置顶时列表换位要连续动画（跳上去），不能瞬移。
                .animation(Motion.spring(duration: 0.34, bounce: 0.16), value: pinnedRaw)
            }
            // 上游列表必须保留最小高度：下游 IDE 面板是同一 VStack 里固定在底部的兄弟节点，
            // 展开时它的增量高度会直接从 ScrollView 的份额里扣掉，尾部行（如第 8 项
            // 「会话中枢」）就被裁掉半行。给一个最小高度后，空间不够时由 ScrollView
            // 自身滚动承接，而不是把行裁掉。滚动条按用户要求一律隐藏。
            .frame(minHeight: 120)
            .scrollIndicators(.hidden)
            .onScrollPhaseChange { _, phase in
                RefreshGate.setScrolling(phase != .idle)
            }
            .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.y } action: { _, _ in
                RefreshGate.noteScrollActivity()
            }

            // 底部固定：下游 IDE 查看 tab（只显示连接成功/有调用的下游）+ 语言切换。
            // 2026-12-07：按用户要求去掉标题行与下游区块两侧的分隔直线。
            sidebarDownstreamDock

            HStack(spacing: 6) {
                langButton(.zh)
                langButton(.en)
            }
        }
        .padding(12)
        // 2026-12-12 用户令：侧栏底色改回系统侧栏材质（对齐「备忘录」），不再铺不透明白底。
        // 窗口已是非不透明 + 容器底色清空，behindWindow 的液态玻璃才能取到桌面颜色。
        .background {
            // 2026-12-12 用户令：玻璃必须盖到标题栏区域，否则顶上 42pt 露出桌面，
            // 整列看着是两截颜色（实测 y<84px 为桌面色、y>=84px 为材质色）。
            SidebarGlassBackground().ignoresSafeArea(edges: .top)
        }
        // 2026-12-07：只保留一颗返回钮，规格照系统「备忘录」的侧栏按钮实测值：
        // 直径 36pt、与红绿灯同一行（中心离窗口顶 25.75pt）、右缘距侧栏分隔线 8pt（与「+」对齐）。
        // 系统侧栏钮由 AppDelegate 从窗口 toolbar 摘除。
        .overlay(alignment: .topTrailing) {
            // 2026-12-13 审查：首页且无历史时这颗钮原来照常亮着、点下去什么也不发生
            // （goBack 直接落到「已在首页」分支返回）。按系统惯例置灰并禁用，AX 同步 disabled。
            toolbarCircleButton(symbol: "chevron.left", help: T("back"),
                                identifier: "aio.toolbar.back",
                                dimmed: !canGoBack) { goBack() }
                .disabled(!canGoBack)
                // 2026-12-12 用户令：返回键与行尾 pin 图标同一条中心线（pin 中心 583pt，
                // 按钮原中心 587pt，故右内距 8→12）。
                .padding(.trailing, 12)
                // 2026-12-12 用户反馈返回键看着不圆：盘面实测 36×36pt、箭头已居中，
                // 剩下的问题是圆边贴着标题栏顶（顶距只有 7.75pt），上弧读起来像被切。
                // 下移 3pt 留出呼吸量，配合下面的 Circle 裁剪保证外轮廓恒为正圆。
                .padding(.top, 10.75)
                .ignoresSafeArea(edges: .top)
        }
        // min=ideal=max=264 会把系统分隔条锁死，拖拽时与约束冲突，表现为抖动/回弹。
        // 给默认宽度和有效范围即可；不要把拖拽中的实时宽度写回 ideal，避免布局反馈。
        // F-01（2026-12-22 主审裁决）：恢复 W-504（2026-12-04 用户拍板）可调口径
        // min240/ideal264/max360——「2026-12-07 锁定 264」的用户令在变更台账/记忆总册/
        // 交接件四路检索零登记，不构成对 W-504 的覆盖；240pt 时下游 5 槽（160pt）＋内距恰不溢出。
        .navigationSplitViewColumnWidth(min: 240, ideal: 264, max: 360)
    }

    /// 侧栏导航圆钮：macOS 27 SDK 的液态玻璃（glassEffect），36pt 正圆，
    /// 与系统「备忘录」的工具栏按钮同规格（实测 36pt、与红绿灯同行）。
    private func toolbarCircleButton(symbol: String, help: String,
                                     identifier: String,
                                     dimmed: Bool = false,
                                     action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                // 2026-12-12 用户反馈返回键偏小：实测箭头墨迹 7.5×13pt，而加号 12.5×12pt，
                // 圆钮同为 36pt 但图标视觉重量差一档，字号 15 → 17 补齐。
                .font(.system(size: 17, weight: .semibold))
                // 2026-12-12 用户令：外轮廓必须是视觉正圆、箭头居中。
                // chevron.left 的墨迹中心比字形盒中心左 1.5pt（实测 57.0 vs 60.0），
                // 右移 1 点让墨迹落在圆心；再加 Circle 裁剪兜底，材质外扩也不会变成椭圆。
                .offset(x: 1)
                .frame(width: 36, height: 36)
                .clipShape(Circle())
                .contentShape(Circle())
                .glassEffect(.regular.interactive(), in: .circle)
        }
        .buttonStyle(.plain)
        // 2026-12-13 审查 C18：原实现只给箭头图标加 opacity，玻璃盘面在 opacity
        // 之后叠加，禁用态看起来仍然亮。改为整个按钮（含盘面）一起变淡。
        .opacity(dimmed ? 0.45 : 1)
        .help(help)
        // 三颗钮的 SF Symbol 默认辅助名都叫 Back，逐一改成语义名（返回/首页/日志）。
        .accessibilityLabel(Text(help))
        .accessibilityIdentifier(identifier)
    }

    /// 2026-12-04 审查 P2-7：三个定时器过去无条件跑——2 秒拉 status/tools、3 秒读整窗日志、
    /// 1 秒推进 ideNow 并读盘；app 退到后台时这些重算与磁盘读全部白做，还跟前台应用抢 CPU。
    /// 现统一「非活动即跳过」，回到前台由 body 里的 didBecomeActiveNotification 立刻补一次
    /// 全量刷新，观感不变。闭包按值捕获 self（struct 无法 weak 捕获），三个方法都只经
    /// @State / @StateObject 写入（setter nonmutating），因此不存在「读到安装时快照」的问题；
    /// 定时器在 stopTimers() 里 invalidate，闭包随之下沉，不会长期滞留。
    private func startTimers() {
        RuntimeDiag.log("startTimers")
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
        // Timer(timeInterval:) 尚未加入 RunLoop；只注册一次 common，避免 scheduledTimer 后重复 add。
        for timer in [statusTimer, logTimer, ideTimer].compactMap({ $0 }) {
            RunLoop.main.add(timer, forMode: .common)
        }
    }

    private static var windowIsResizing: Bool {
        // 只认拖拽缩放；.fullScreen 是整个全屏期间都存在的标志，
        // 混进来会让状态/日志/在线轮询在全屏下永久停止。
        NSApp.windows.contains { $0.inLiveResize }
    }

    private func stopTimers() {
        RuntimeDiag.log("stopTimers active=\(statusTimer != nil)")
        statusTimer?.invalidate(); statusTimer = nil
        logTimer?.invalidate(); logTimer = nil
        ideTimer?.invalidate(); ideTimer = nil
    }

    /// 2026-12-07：ideNow 不再每秒无条件推进。整棵 ContentView 都读它，每推一次
    /// 就是一次 40–50ms 的全树重算。在线/隐藏状态只在「某客户端刚跨过 5 分钟在线窗
    /// 或 30 分钟隐藏窗」那一秒才会变，其余秒数不动 ideNow，整树不重算。
    private func tickIDE() {
        let now = Date().timeIntervalSince1970
        let nextFlip = downstreamIDEs
            .flatMap { [$0.lastCall + ideOnlineWindow, $0.lastCall + ideHideWindow] }
            .filter { $0 > now }
            .min()
        // 2026-12-13 审查 C1：原条件 `nextFlip == nil` 在无下游时每 tick 都推进
        // ideNow，照样每秒整树重算，与注释承诺相反。只有确实存在未来翻面点、
        // 且已进入翻面前 1 秒窗口时才推进。
        if let flip = nextFlip, now >= flip - 1 {
            ideNow = Date()
        }
        // 2026-12-25 性能：下游调用记录已由 3 秒 logTimer 的 refreshLogs() 同步读取并写入
        // clientCalls；这里原先每 3 个 tick 再调一次 refreshClientCalls() 属重复读盘 +
        // 全量 sameClientCalls 比较（最多 8000 条），已移除，数据口径不变。
    }

    private func navigate(to target: String?) {
        guard let target, target != selected else { return }
        // 转场期间暂停后台轮询：1s/2s/3s 定时器若在 push/pop 中间写 @State，
        // 会让正在动画的视图整树重排，观感像「点完停一下再动」。
        // 只影响触发时机，不改任何动画时长、曲线或表现形式。
        RefreshGate.pause(0.6)
        if let cur = selected { navHistory.append(cur) }
        if navHistory.count > 50 { navHistory.removeFirst(navHistory.count - 50) }
        // 切换上游与「直通/串行/限流」分段按钮同节奏：高亮块平滑滑到新位置。
        withAnimation(Motion.spring(duration: 0.34, bounce: 0.24)) {
            selected = target
        }
    }

    /// 返回键是否有去处：还有历史，或当前不在首页。
    /// 首页首次进入时两者都不成立——此时返回键必须是禁用态，否则是个「看着能点、点了没反应」的死键。
    private var canGoBack: Bool {
        if !navHistory.isEmpty { return true }
        return (selected ?? HomeKey.id) != HomeKey.id
    }

    /// 返回上一来源页；无历史时回首页（启动直开详情等兜底）。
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
        // 2026-12-06 用户令：MCP → 首页必须与 MCP ↔ MCP 完全同款。
        // 上游之间切换本就不做页面转场（视图不重建、不闪），因此这里不再用
        // NavigationStack 的 pop 滑动；首页常驻内存，返回时瞬时复原，观感一致。
        GeometryReader { geo in
            let safeTop = geo.safeAreaInsets.top
            let safeBottom = geo.safeAreaInsets.bottom
            let isHome = (selected ?? HomeKey.id) == HomeKey.id
            ZStack(alignment: .topLeading) {
                HomeDashboard(client: client, status: status, logs: logs, clientCalls: clientCalls,
                              connected: client.connected, lastError: client.lastError,
                              refreshError: refreshError,
                              isActive: isHome, statusRevision: lastStatusFingerprint,
                              onRefresh: { done in refresh(completion: done) },
                              onRefreshLogs: { refreshLogs() },
                              onSelectUpstream: { navigate(to: $0) },
                              onAddAuth: { showAddAuth = true })
                    .equatable()
                    // 2026-12-07：首页以 opacity 0 常驻内存；窗口尺寸动画期间若跟着每帧
                    // 重排，会占掉动画期主线程的大头。动画中把它钉在动画开始时的尺寸。
                    // 钉的是「详情列」尺寸（扣掉左右各 12 的页面边距），不是窗口内容尺寸：
                    // 窗口内容宽含侧栏 263，直接钉上来会把首页撑得比列还宽。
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
                            // 详情内容宽度钉在外层（稳定的）详情区几何上，不允许内部再按别的宽度重测。
                            // 2026-12-11 用户报障修复：点标题改名、回车提交时，详情里的文本框一聚焦，
                            // ScrollView 会把内容按「整个窗口宽度」重测一次（812 → 1100），右侧状态胶囊
                            // 和启用开关被推到窗口外再弹回，整页看起来向右抽搐。钉死后实测不再出现 1100 那一帧。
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
            // 详情列自身尺寸：首页在窗口尺寸动画期间钉这个宽度（见 HomeDashboard 的 .frame）。
            .onGeometryChange(for: CGSize.self) { $0.size } action: { detailSizeBox.size = $0 }
        }
        .frame(minWidth: 800, maxWidth: .infinity)
        // 2026-12-12 用户令：只有卡片用侧栏色，页面保持原来的窗口底色。
        // 2026-12-13 用户反馈「上半下半材质不一样」：内容页原来是 behindWindow 材质，
        // 卡片玻璃直接采样桌面——卡片越高采到的壁纸色越多，同一张卡的上半与下半就分了家
        // （短卡几乎全白、高卡下沿泛蓝灰）。内容页改成不透明页底（与「备忘录」一致：
        // 侧栏透、内容实），卡片玻璃只采样这一层，高度不同也同色。
        // 2026-12-13 方案 A（用户拍板）：内容页恢复与侧栏**同一块**系统材质
        //（同 material / 同 blendingMode / 同 state），左右透光与失焦表现才真正一致；
        // 卡片随高度的色差改由 LiquidGlassSurface 的同色薄纱压平，不再靠「页面不透明」换。
        .background(SidebarGlassBackground().ignoresSafeArea(edges: .top))
        // 2026-12-12：显式声明容器圆角 = 实测窗口圆角 17pt，ConcentricRectangle 才能算出 5pt。
        .containerShape(RoundedRectangle(cornerRadius: 17, style: .continuous))
    }

    /// 结算一行：右滑累计够量 → 置顶；否则按当前偏移决定展开/收回。
    private func finalizeRow(_ name: String, base: CGFloat) {
        let rightAmount = rightAccum[name] ?? 0
        rightAccum[name] = 0
        let current = rowOffsets[name] ?? 0
        // 行锁保留到事件流静默（见监听器里的 120ms 边界），尾巴因此只能落在这一行。
        swipeSpent = true
        swipeCooldownUntil = Date().addingTimeInterval(0.35)
        // 阈值 8：妙控鼠标单次右滑每帧 8–14pt，累计远大于此；合成事件单帧也能过。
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

    /// 安装横向滚动监听：妙控鼠标/触控板双指左右滑 = 展开或收回该行。
    private func installScrollMonitor() {
        guard scrollMonitor == nil else {
            RuntimeDiag.log("installScrollMonitor skipped (already installed)")
            return
        }
        RuntimeDiag.log("installScrollMonitor installed")
        scrollMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { event in
            // 2026-12-12 实测（临时埋点，已删除）：妙控鼠标右滑给的是 dx>0 且 inv=Y，
            // 说明 scrollingDeltaX 本身就是手指方向，不能再按 inv 反转（反转会把右滑判成左滑）。
            let fingerDx = event.scrollingDeltaX
            // 2026-12-12：判据加严——纵向滚动时的微小 deltaX 噪声不能过闸；
            // 收尾冷却期内也一律忽略，避免惯性阶段连改多行。
            // 2026-12-12 实测（临时埋点，已删除）：右滑后鼠标继续送 0.4–0.5s 尾巴，
            // 而「停手 60ms 才结算」的计时器每来一个事件就被重新武装，置顶只能等尾巴走完，
            // 用户看到的就是「动画卡半秒才出来」。两道改法：
            // ① 新手势闸：上一次手势已结算后，间隔 <120ms 且不是 .began 的事件一律当作尾巴丢弃；
            // ② 位移累计够量就当场置顶，不再等事件流结束。
            let now = Date()
            let sinceLast = now.timeIntervalSince(lastScrollAt)
            lastScrollAt = now
            // 事件流边界（2026-12-12 实测修正）：
            // 之前按「相邻事件间隔 <120ms」判尾巴，实测会被主线程卡顿骗过——
            // 置顶/重排会让下一帧晚到 >120ms，闸门误判成新手势，于是同一条尾巴把
            // 三行一起改掉。改为「硬件 phase 权威」：
            //   ① phase == .began → 必定是新手势，解锁；
            //   ② 无 phase 的信号只能按静默判：静默 ≥250ms 且（上一段未结算 或 首帧 ≥6pt）
            //      才算新手势；静默后的小帧一律当作卡顿补投的尾巴。
            // 有 phase 的硬件：边界完全由 phase 决定（.began = 新手势），不看间隔，
            // 因此主线程卡顿补投的尾巴不会解锁、慢速新手势也不会被丢。
            // 只有完全没 phase 的信号才退回时间闸，且取 0.5s 抗卡顿。
            let noPhase = event.phase == []
            if event.phase == .began || (noPhase && sinceLast > 0.5) {
                swipeRow = nil
                swipeSpent = false
                rightAccum.removeAll()
            }
            // 已结算的同一段事件流：一律忽略（事件仍交回系统，不影响列表滚动），
            // 尾巴因此不可能落到相邻行上。
            if swipeSpent { return event }
            guard now > swipeCooldownUntil,
                  abs(fingerDx) > 1.0,
                  abs(fingerDx) > abs(event.scrollingDeltaY) * 1.2 else { return event }
            guard let win = NSApp.keyWindow else { return event }
            // NSEvent 是屏幕坐标（y 向上），SwiftUI .global 是窗口内左上原点（y 向下）。
            let p = win.convertPoint(fromScreen: NSEvent.mouseLocation)
            let pt = CGPoint(x: p.x, y: win.frame.height - p.y)
            // 手势锁定：一旦开始就只作用于起始那一行，直到收尾。
            let name: String
            if let locked = swipeRow {
                name = locked
            } else if let hit = rowFrames.first(where: { $0.value.contains(pt) })?.key {
                name = hit
                swipeRow = hit
            } else {
                return event
            }
            // 2026-12-12 用户反馈：左滑已露出动作钮的行再右滑，会被「顺便置顶」。
            // 口径与拖拽路径一致：已展开的行右滑只负责收回，不碰置顶。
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
            // 2026-12-12：右滑允许 +28pt 实时跟随位移，否则置顶要等手势结束才有反馈，
            // 看起来像"卡一下才动"。左滑仍限制在 -96。
            let next = min(28, max(-96, base + fingerDx))
            rowOffsets[name] = next
            // 关闭态下向右（手指方向）滚动累计量：用于触控板/妙控鼠标右滑置顶。
            if next >= -1, fingerDx > 0 {
                let acc = (rightAccum[name] ?? 0) + fingerDx
                rightAccum[name] = acc
                // 够量即置顶（阈值 30pt≈指尖滑过 2–3 帧）：当场结算并上动画，
                // 不再等「停手 60ms」，因此尾巴再长也不影响出动画的时刻。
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
            // 2026-12-12：惯性一开始就收尾——否则手指抬起后约 0.5s 的惯性事件
            // 会不断重置计时器，动画要等惯性走完才出来（用户观感"卡半秒"）。
            let ending = event.phase == .ended || event.phase == .cancelled
                || !event.momentumPhase.isEmpty
            if ending {
                finalizeWork[name]?.cancel()
                finalizeWork[name] = nil
                finalizeRow(name, base: base)
            } else {
                // 妙控鼠标常常没有 phase：停手 120ms 后按累计量结算。
                finalizeWork[name]?.cancel()
                let work = DispatchWorkItem { finalizeRow(name, base: base) }
                finalizeWork[name] = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.06, execute: work)
            }
            return nil
        }
    }

    /// 置顶名列表（逗号分隔，顺序即置顶顺序）。
    private var pinnedNames: [String] {
        pinnedRaw.split(separator: ",").map(String.init).filter { !$0.isEmpty }
    }

    /// 右滑置顶 / 再滑取消置顶。
    private func togglePin(_ name: String) {
        var list = pinnedNames
        if let i = list.firstIndex(of: name) { list.remove(at: i) } else { list.append(name) }
        // 2026-12-12 用户令：置顶/取消置顶要和滑出用同一套动画，不能"去"和"回"两种手感。
        withAnimation(Motion.spring(duration: 0.34, bounce: 0.16)) {
            // 先收起本行的滑出态，避免带着偏移飞上去。
            rowOffsets[name] = 0
            swipedRow = nil
            pinnedRaw = list.joined(separator: ",")
        }
    }

    /// 置顶项在前（按置顶顺序），其余按显示名升序。
    private func sortedUpstreams(_ all: [UpstreamInfo]) -> [UpstreamInfo] {
        let pins = pinnedNames
        let head = pins.compactMap { n in all.first { $0.name == n } }
        let rest = all.filter { !pins.contains($0.name) }
            .sorted { $0.displayLabel.localizedStandardCompare($1.displayLabel) == .orderedAscending }
        return head + rest
    }

    /// 左滑露出的圆形动作钮（备忘录样式）。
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

    /// 2026-12-25：删除走中枢 admin/remove_upstream（停上游、移出配置、备份并通知下游），
    /// 成功后 refresh() 由服务端真值驱动列表；失败弹醒目 alert，不再本地假装删掉。
    private func performDelete(_ up: UpstreamInfo) {
        pendingDelete = nil
        let target = up.raw_name ?? up.name
        client.call("admin/remove_upstream", ["upstream": target]) { resp in
            if resp["error"] != nil {
                deleteError = errorText(resp, fallback: T("delete.failed", ""))
                return
            }
            guard let result = resp["result"] as? [String: Any] else {
                deleteError = T("delete.failed", T("error.config_invalid"))
                return
            }
            if result["persisted"] as? Bool == false {
                let why = (result["persist_error"] as? String) ?? ""
                deleteError = T("delete.failed", why.isEmpty ? T("error.config_invalid") : why)
                refresh()
                return
            }
            let backup = (result["backup"] as? String) ?? ""
            deleteNotice = T("delete.done", up.displayLabel, backup)
            // 2026-12-25 用户令：删除动画采用 Notes 同款——先收起滑动位，再让行左滑淡出、
            // 其余行用与置顶相同的 spring 收拢（与面板既有侧栏动画同一 Motion 口径）。
            // RPC 已确认服务端移除成功；refresh 回填服务端真值时按 spring 事务应用
            //（列表仍完全由服务端真值驱动，不做本地隐藏）。
            rowOffsets[up.name] = 0
            swipedRow = nil
            animateStatusOnce = true
            refresh()
        }
    }

    private func sidebarUpstreamRow(_ up: UpstreamInfo) -> some View {
        let isSelected = selected == up.name
        // 2026-12-12 用户令：选中胶囊圆角按「备忘录」侧栏实测值 8pt（连续圆角），
        // 原来是 Radii.window - 8 = 18pt，在高 48pt 的行上退成了胶囊形。
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        let offset = rowOffsets[up.name] ?? (swipedRow == up.name ? -92 : 0)
        let revealed = offset < -8
        let pinned = pinnedNames.contains(up.name)
        return ZStack(alignment: .trailing) {
            // 背后动作区：置顶（蓝）+ 删除（红），左滑后露出。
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
            // 2026-12-12 用户令：动作钮要「从右边出来」，不要随位移渐进淡入。
            // 用宽度裁切代替透明度：宽度跟着露出量走，右对齐，读作从右缘滑出。
            .frame(width: max(0, -offset), alignment: .trailing)
            .clipped()
            .allowsHitTesting(revealed)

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
                        sideTag(T("upstream.tools", up.tools), width: 54, selected: isSelected)
                        sideTag(T("policy." + up.mode), width: 54, selected: isSelected)
                    }
                }
                Spacer(minLength: 0)
                if pinned {
                    Image(systemName: "pin.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(isSelected ? Color.primary.opacity(0.82) : Color.secondary)
                        .padding(.trailing, 4)
                }
                if up.qlen + up.active > 0 {
                    // 2026-12-13 用户令：pin 旁这个数字原来是胶囊底，看着像未读消息气泡；
                    // 去掉气泡，只留等宽数字。
                    // 2026-12-25 用户令：使用中数字与返回/加号同一列中心线（W−30pt）：
                    // 行内容右缘 W−20，用 20pt 居中槽把数字中心钉到 W−30。
                    Text("\(up.qlen + up.active)")
                        .font(.system(size: 11))
                        .monospacedDigit()
                        .foregroundStyle(isSelected ? Color.primary.opacity(0.82) : Color.secondary)
                        .frame(width: 20, alignment: .center)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            // 2026-12-19：选中态玻璃改由列表底层单块滑块绘制（见 ScrollView 的 background），
            // 行内不再各自挂玻璃与 matchedGeometryEffect。
            .contentShape(shape)
            .onTapGesture { navigate(to: up.name) }
        // 2026-12-12 用户令：去掉侧栏行的「查看 X 详情」提示气泡（悬停会挡行）。
        // 2026-12-12 实测：identifier 会同时落到行的图标与 4 个文字子节点上，
        // 自动化看到「多个同名 target」直接拒绝点击。先 children:.ignore 把子节点并入
        // 行容器，让这一行成为唯一拥有该 identifier 的可点元素，再挂按钮语义。
        // 2026-12-12 实测（ax_ids 按 kAXIdentifierAttribute 统计）：默认配置下
        // 该 identifier 落在 4 个 AXButton 子节点上（图标+三段文字），CUA 守卫因此
        // 判「非唯一 target」。三方案实测：默认 4 个 / .combine 1 个 / .ignore 1 个；
        // 取 .combine——子节点文字仍并入行，读屏信息比 .ignore 更全。
        .accessibilityElement(children: .combine)
        // 2026-12-12：合成单元素后 CUA 仍报「no enabled target」，补上交互声明——
        // 这是 SwiftUI 让自定义行被 AX 判定为可交互元素的开关。
        .accessibilityRespondsToUserInteraction(true)
        .accessibilityIdentifier("aio.sidebar.upstream.\(up.name)")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { navigate(to: up.name) }
        .accessibilityLabel(Text(up.displayLabel))
        .accessibilityValue(Text(sidebarStatus(up)))
        .accessibilityHint(Text(T("upstream.help", up.displayLabel)))
        // 左滑露出动作区；右滑直接置顶/取消置顶。
        .background(GeometryReader { p in
            Color.clear
                .onAppear { rowFrames[up.name] = p.frame(in: .global) }
                .onChange(of: p.frame(in: .global)) { _, new in
                    // 2026-12-12：横滑时行自己在位移，若持续写回帧表，命中测试会在
                    // 「移动中的本行」和相邻行之间来回命中，观感是抖动。手势期间冻结。
                    // 2026-12-12 用户反馈「同一处再滑还是置顶原来那个 tab」：结算后
                    // swipeRow 仍锁着旧行，若继续冻结，下一次滑动会拿旧帧命中旧行。
                    // 只在本段手势进行中（未结算）冻结，结算后立刻恢复更新。
                    if swipeRow == nil || swipeSpent { rowFrames[up.name] = new }
                }
        })
        .offset(x: offset)
        .highPriorityGesture(
            DragGesture(minimumDistance: 16)
                .onChanged { value in
                    // 连续跟随：从左滑到右都能拖，clamp 在 0…-96 之间。
                    let base: CGFloat = (swipedRow == up.name) ? -92 : 0
                    let next = min(0, max(-96, base + value.translation.width))
                    rowOffsets[up.name] = next
                }
                .onEnded { value in
                    let predicted = value.predictedEndTranslation.width
                    let wasOpen = (swipedRow == up.name)
                    if wasOpen {
                        // 已打开时向右滑 = 收回，不置顶（用户明确口径）。
                        withAnimation(Motion.spring(duration: 0.28, bounce: 0.12)) {
                            rowOffsets[up.name] = 0
                        }
                        swipedRow = nil
                        return
                    }
                    let base: CGFloat = 0
                    let end = base + value.translation.width
                    // 2026-12-12 用户令：右滑置顶要能稳定触发——原来只在"预测终点>70"
                    // 的快速甩动下才置顶，慢滑/触控板永远命中不了。改为位移>24 或预测>60。
                    if end > 24 || predicted > 60 {
                        withAnimation(Motion.spring(duration: 0.34, bounce: 0.16)) {
                            rowOffsets[up.name] = 0
                        }
                        togglePin(up.name)
                        return
                    }
                    let willOpen = predicted < -60 || end < -46
                    if willOpen {
                        // 2026-12-12 用户令：同一时刻只允许一行露出动作钮。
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

    /// 侧栏上游行的可读状态：工具数 · 模式 · 就绪/停用 · 排队与执行数。
    private func sidebarStatus(_ up: UpstreamInfo) -> String {
        var parts = [T("upstream.tools", up.tools), T("policy." + up.mode)]
        if !up.enabled { parts.append(T("state.off")) }
        else { parts.append(up.ready ? T("state.ready") : T("state.not_ready")) }
        if up.qlen + up.active > 0 {
            parts.append("\(T("upstream.queue", up.qlen)) · \(T("upstream.active", up.active))")
        }
        return parts.joined(separator: " · ")
    }

    private func sideTag(_ s: String, width: CGFloat, selected: Bool) -> some View {
        Text(s)
            // 2026-12-13 复审 R4：侧栏模式/工具数标签从 9pt 提到 11pt。
            .font(.system(size: 11))
            // 2026-12-19：选中行改玻璃表面后，标签用近主文字色保证玻璃上清晰可读。
            .foregroundStyle(selected ? Color.primary.opacity(0.82) : Color.secondary)
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .frame(width: width, height: 16)
            // 2026-12-12 用户令：胶囊不是矩形，保持 Capsule 原形。
            .background(Color.primary.opacity(selected ? 0.10 : 0.07), in: Capsule())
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
                // 2026-12-13 用户令：语言按钮与卡片同材质（原来是纯填充灰块）。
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

    /// 把服务端返回的 error 字段整理成可展示的一行文本。
    private func errorText(_ resp: [String: Any], fallback: String) -> String {
        if let err = resp["error"] as? [String: Any] {
            if let msg = err["message"] as? String, !msg.isEmpty { return msg }
            if let code = err["code"] as? Int { return "\(fallback)（code \(code)）" }
        }
        if let msg = resp["error"] as? String, !msg.isEmpty { return msg }
        return fallback
    }

    /// 2026-12-25 性能：admin/status 里只有 UI 真正会变的字段才触发 @State 写入。
    /// active_clients[].initialized_at 等连接瞬时字段每次连接都会变（MCP 客户端探测/重连），
    /// 旧实现因此每 2 秒整树重算一次；这里保留下游客户端集合/身份变化，忽略瞬时时间戳抖动。
    private static func statusUIFingerprint(_ s: HubStatus) -> String {
        let ups = s.upstreams.map {
            "\($0.name)|\($0.display_name ?? "")|\($0.raw_name ?? "")|\($0.enabled ? 1 : 0)|\($0.ready ? 1 : 0)|\($0.tools)|\($0.mode)|\($0.max_concurrency)|\($0.timeout_sec)|\($0.priority)|\($0.qlen)|\($0.active)"
        }.joined(separator: ";")
        let oauth = s.oauth.map {
            "\($0.key):\($0.value.provider)|\($0.value.state)|\($0.value.expires_at ?? 0)|\($0.value.has_refresh_token ? 1 : 0)|\($0.value.store_corrupt?.code ?? "")|\($0.value.store_corrupt?.error ?? "")|\($0.value.last_save_error ?? "")"
        }.sorted().joined(separator: ",")
        let clients = (s.active_clients ?? []).compactMap { c -> String? in
            guard let raw = ClientCatalog.preferredRawName(clientName: c.client_name, appName: c.app_name),
                  isDownstreamClient(raw) else { return nil }
            return "\(c.client_name)|\(c.client_version ?? "")|\(c.app_name ?? "")|\(c.identity_source ?? "")"
        }.sorted().joined(separator: ";")
        let health = s.health?.reasons?
            .map { "\($0.code ?? ""):\($0.count ?? 0)" }.joined(separator: ",") ?? ""
        return "\(s.pid)|\(s.http ?? "")|\(s.tools_total)|\(s.server_version ?? "")"
            + "|\(s.global_max_concurrency ?? -1)|\(s.process_qlen ?? -1)|\(s.process_active ?? -1)"
            + "|\(ups)|\(oauth)|\(clients)|\(s.health?.status ?? "")|\(health)"
    }

    /// 2026-12-25 性能：refreshError 与当前值相同就不写 @State——旧实现每 2 秒两个回调
    /// 都无条件赋一次 nil，触发整树 body 重算与主线程布局刷新（空转的主要剩余开销）。
    private func setRefreshError(_ value: String?) {
        if refreshError != value { refreshError = value }
    }

    private func refresh(completion: (() -> Void)? = nil) {
        refreshSeq += 1
        let seq = refreshSeq
        let group = DispatchGroup()
        // 同轮两个请求的错误分别保留；任何一路失败都不能被另一路成功清掉。
        var statusError: String?
        var toolsError: String?
        // 2026-12-25 性能：在发起请求时捕获上一轮已落地的数据快照。
        // 后台先序列化并与快照比对——内容未变就跳过解码/平铺（旧实现每 2 秒对全部
        // 393 个工具重新 decode + flatten，实测占前台空闲 CPU 的绝大部分）。
        let prevStatusFingerprint = lastStatusFingerprint
        let prevTools = lastToolsSnapshot
        group.enter()
        client.call("admin/status") { resp in
            guard let result = resp["result"] as? [String: Any] else {
                // 取数失败不能静默：否则界面继续显示上一次的 PID / 工具数，
                // 用户无法分辨「数据是旧的」还是「刚拉到的」。
                statusError = self.errorText(resp, fallback: T("hub.status_failed"))
                if seq == self.refreshSeq { self.setRefreshError(statusError ?? toolsError) }
                group.leave()
                return
            }
            // 序列化与解码离开主线程：轮询期间滚动不再被几 KB JSON 编码抢主线程。
            DispatchQueue.global(qos: .utility).async {
                defer { group.leave() }
                guard let data = try? JSONSerialization.data(withJSONObject: result,
                                                             options: [.sortedKeys]) else {
                    DispatchQueue.main.async {
                        if seq == self.refreshSeq {
                            self.setRefreshError(self.errorText(resp, fallback: T("hub.status_failed")))
                        }
                    }
                    return
                }
                guard let decoded = try? JSONDecoder().decode(HubStatus.self, from: data) else {
                    DispatchQueue.main.async {
                        if seq == self.refreshSeq {
                            self.setRefreshError(self.errorText(resp, fallback: T("hub.status_failed")))
                        }
                    }
                    return
                }
                // 只比较 UI 相关字段指纹：只有连接瞬时字段抖动时不写 @State、不重算整树。
                let fingerprint = Self.statusUIFingerprint(decoded)
                if fingerprint == prevStatusFingerprint {
                    DispatchQueue.main.async {
                        guard seq == self.refreshSeq else { return }
                        self.setRefreshError(toolsError)
                    }
                    return
                }
                DispatchQueue.main.async {
                    guard seq == self.refreshSeq else { return }
                    self.setRefreshError(toolsError)
                    guard fingerprint != self.lastStatusFingerprint else { return }
                    self.lastStatusFingerprint = fingerprint
                    if self.animateStatusOnce {
                        // 删除成功后首次真值回填：在 spring 事务里应用，触发行左滑淡出 + 余行收拢。
                        self.animateStatusOnce = false
                        withAnimation(Motion.spring(duration: 0.34, bounce: 0.16)) {
                            self.status = decoded
                        }
                    } else {
                        self.status = decoded
                    }
                }
            }
        }
        group.enter()
        client.call("admin/tools") { resp in
            guard let result = resp["result"] as? [String: Any],
                  let raw = result["groups"] as? [String: [[String: Any]]] else {
                toolsError = self.errorText(resp, fallback: T("hub.tools_failed"))
                if seq == self.refreshSeq { self.setRefreshError(statusError ?? toolsError) }
                group.leave()
                return
            }
            // 序列化与工具行构建全部在后台完成，主线程只做最小赋值。
            DispatchQueue.global(qos: .utility).async {
                defer { group.leave() }
                // 2026-12-25 性能：CF 值比较判定 tools 是否变化（旧实现每 2 秒把 311KB
                // 工具 JSON 重新序列化成 sortedKeys Data 再比对）；内容未变直接跳过
                // 全部 ToolItem 构建与描述平铺。
                let current = result as NSDictionary
                if let prevTools, current.isEqual(prevTools) {
                    DispatchQueue.main.async {
                        guard seq == self.refreshSeq else { return }
                        self.setRefreshError(statusError)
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
                    self.setRefreshError(statusError)
                    self.lastToolsSnapshot = current
                    self.groups = out
                }
            }
        }
        group.notify(queue: .main) { completion?() }
    }

    /// 低频轻量刷新：只读下游调用索引（增量），供 IDE 面板 1 秒级排序使用。
    /// 2026-12-04 审查 P2-8：更新判据过去是「条数不同 或 末条 epoch 不同」。两个漏点：
    /// ① 缓存被 8000 条上限截断后条数恒定，末条 epoch 一旦与旧值相同（服务端 epoch 精度 1ms，
    /// 同批写入会撞）就整帧跳过赋值，面板亮暗/排序晚一拍；② 只比末条，中间行变化看不见。
    /// 现改为「条数 + 首末 epoch + 末条 client/upstream」指纹比对：仍是 O(1)，
    /// 但覆盖首尾移动与末条身份变化；成本远低于每秒无脑写 @State 触发整树重算。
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
        // 2026-12-07：旧实现在弱指纹相等时为全部调用拼接「epoch|client|upstream|tool」
        // 身份字符串再比较，每秒最多 8000 条×4 段，全在主线程。逐字段比较首个差异即返回，
        // 语义完全一致（原本也只比较这四个字段）。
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
        // clientCalls 有两条读取路径（本函数与 refreshClientCalls），必须共用同一代次；
        // 否则旧一轮本函数的迟到回调会覆盖新一轮 refreshClientCalls 刚写入的结果。
        clientCallsScanSeq += 1
        let callsSeq = clientCallsScanSeq
        DispatchQueue.global(qos: .utility).async {
            let parsed = LogTail.read()
            let calls = LogTail.readClientCalls()
            DispatchQueue.main.async {
                // 同上：日志侧再加首条 id 比对，覆盖「整段前移一行」这种条数不变的变化。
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

/// 依附在视图里的窗口绑定探针：视图挂进窗口时立刻回调，
/// 保证 WindowSizeNormalizer 不再错过绑定时机。
private final class WindowBindingProxy: NSView {
    var onWindowChange: ((NSWindow) -> Void)?
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let window { onWindowChange?(window) }
    }
}

/// 退出全屏，或从半屏/平铺被拖回普通窗口后，回落到最小内容尺寸。
/// 启动、普通移动和普通手动缩放不重置。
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
        /// 在飞的动画目标：连续触发时以它作为「逻辑当前帧」，不用中间帧判断方向。
        private var frameAnimationTarget: CGRect?
        /// 动画代次：新动画启动后旧动画的完成回调直接丢弃，避免重复恢复约束。
        private var frameAnimationGeneration = 0
        private var minimumConstraints: [NSLayoutConstraint] = []
        private var minimumWidthConstraint: NSLayoutConstraint?
        private var minimumHeightConstraint: NSLayoutConstraint?
        private var doubleClickMonitor: Any?
        /// 快照动画期间脱离窗口的真实内容视图；无论动画如何被打断，结束都必须装回。
        private var detachedContent: NSView?

        deinit {
            if let doubleClickMonitor { NSEvent.removeMonitor(doubleClickMonitor) }
        }

        /// 绑定到具体窗口（幂等）。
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
            // 已平铺（分屏）时不装 1100 最小宽度约束，否则会和系统平铺动画互相拉扯。
            setMinimumConstraintsActive(!wasTiled, window: window)
            // 2026-12-11 用户令：窗口固定尺寸、不准缩放，双击标题栏的「铺满/收回」一并停用。
            // 保留 installDoubleClickMonitor / animateFrame 的几何与动画实现（纯几何用例仍在测），
            // 只是不再挂事件监听。
            // installDoubleClickMonitor()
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

        /// 关窗后主窗口会被复用；此刻不装回真实内容，重开时显示的是上一轮的快照图。
        @objc private func windowWillClose(_ note: Notification) {
            invalidateFrameAnimation()
        }

        /// 双击顶部：最小/半屏 → 当前桌面可见区域铺满；再双击 → 最小。
        /// 不进入独立 Space，避免系统全屏动画与 App 的尺寸动画叠加。
        private func installDoubleClickMonitor() {
            guard doubleClickMonitor == nil else { return }
            doubleClickMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
                guard let self, let window = self.window else { return event }
                // 快速连点时 clickCount 会累加到 4、6…；每个偶数计数都是一次新的双击，
                // 只看 == 2 会把后续双击全部丢掉。
                guard event.window === window,
                      event.clickCount >= 2,
                      event.clickCount % 2 == 0 else { return event }
                let top = window.contentView?.bounds.height ?? 0
                guard event.locationInWindow.y >= top - 32 else { return event }
                // 侧栏返回钮：SwiftUI 按钮的 hitTest 结果是 NSHostingView，既不是 NSControl，
                // 也拿不到 enclosingScrollView，只能按它的实际布局矩形放行。
                // 规格来自侧栏：宽 264（锁定）、按钮 36pt、右缘距侧栏 8pt、顶部 7.75pt。
                let backButton = CGRect(x: 264 - 8 - 36, y: top - 7.75 - 36,
                                        width: 36, height: 36).insetBy(dx: -4, dy: -4)
                if backButton.contains(event.locationInWindow) { return event }
                // 标题栏区域内的其他控件（AppKit 控件或滚动区）双击同样交给控件。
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
            // 保证最小约束 ≤ 开窗目标（原实现各算一套，小屏会被顶回贴边）。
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
                // 普通标题栏跨屏移动不会经过卸载/重装路径；常量必须随可见区域更新。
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
                // 分屏进入/退出动画期间不能强制 1100 宽；否则窗口动画与约束互相拉扯。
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
            // 系统退出全屏已经恢复了进入前的 frame。不在同一轮再追加一次回缩，
            // 否则用户会看到两段式动画；仅恢复普通窗口的最小尺寸约束。
            wasTiled = isTiled(window)
            restoreMinimumConstraintsIfNeeded(window)
        }

        @objc private func windowDidMove(_ note: Notification) {
            guard let window else { return }
            if window.styleMask.contains(.fullScreen) || isAnimatingFrame { return }
            RefreshGate.pause(0.25)
            let tiledNow = isTiled(window)
            // 菜单居中/快捷键移动可能不经过 live resize；在这里补一次状态转变检测。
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
            // 用户开始拖动缩放：作废在飞的 frame 动画。
            // 不这样做，动画事务会与系统手势并行，出现抢帧卡顿，且完成回调可能永不触发，
            // isAnimatingFrame 卡在 true，后续半屏回落被全部吞掉。
            invalidateFrameAnimation()
            pendingReset = false
        }

        @objc private func windowDidResize(_ note: Notification) {
            guard !isAnimatingFrame else { return }
            // 系统平铺/手动缩放期间抑制后台刷新，避免每帧抢主线程。
            RefreshGate.pause(0.25)
        }

        @objc private func windowDidEndLiveResize(_ note: Notification) {
            guard let window, !window.styleMask.contains(.fullScreen) else { return }
            invalidateFrameAnimation()
            RefreshGate.pause(WindowLayout.frameAnimationMaxDuration + 0.15)
            let tiledNow = isTiled(window)
            wasTiled = tiledNow
            setMinimumConstraintsActive(!tiledNow, window: window)
            // 只保留三档：最小 / 系统半屏 / 全屏。拖边结束若不是半屏，回最小。
            if !tiledNow {
                pendingReset = true
                resetRequiresUntiled = true
                scheduleFallback()
            }
        }

        private func scheduleFallback() {
            guard !fallbackScheduled else { return }
            fallbackScheduled = true
            // 系统平铺/吸附有约 0.25s 的收尾动画；等它落定再回落，
            // 否则两段动画叠在一起，出现抽搐且目标 frame 按中间帧计算会偏。
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) { [weak self] in
                guard let self else { return }
                self.fallbackScheduled = false
                self.runPendingReset()
            }
        }

        private func runPendingReset() {
            guard let window, pendingReset else { return }
            // 用户仍拖着窗口时等鼠标释放，避免拖动途中突然改尺寸。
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

        /// 作废当前 frame 动画状态：递增代次使旧完成回调失效，并清掉在飞目标。
        /// 此刻真实内容可能还脱离着窗口；就地装回，不等可能不再到来的完成回调。
        private func invalidateFrameAnimation() {
            frameAnimationGeneration += 1
            isAnimatingFrame = false
            frameAnimationTarget = nil
            if let window { restoreDetachedContent(in: window) }
        }

        /// 幂等装回真实内容：正常完成、取消、live resize、重入、关窗五条路径都走这里，
        /// 保证窗口里不会长期留着快照 image view。
        private func restoreDetachedContent(in window: NSWindow) {
            guard let pending = detachedContent else { return }
            window.contentView = pending
            detachedContent = nil
        }

        /// 单次、统一时长的 frame 动画：四边使用同一进度，同时起止。
        /// 时长按位移距离在 150–250ms 间自适应；连续触发时新动画直接接管，
        /// 旧动画的完成回调按代次丢弃，不会叠加或回拉。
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
            // 2026-12-07：照备忘录的做法——动画期间不逐帧重排 SwiftUI 页面，而是缩放一张快照。
            // 此前 animator().setFrame(display: true) 让整页每帧重排：窗口边框平滑、里面的内容
            // 却一格一格地跳，右侧贴边的开关列与窗口右缘节奏对不上，144Hz 下还大量掉帧。
            // 现在开始时把内容视图换成「快照图层」，真实内容脱离窗口（不重排），结束后再装回，
            // 只排版一次。
            // 上一轮若被回落/平铺逻辑打断，先把它的真实内容装回，再开始本轮。
            // 必须先装回再取快照：重入时 window.contentView 是上一轮的快照容器，
            // 先取快照会把那张图当成 realContent 存进 detachedContent，本轮结束时窗口
            // 装回的是一张静态图，真实界面永久消失（AX 树只剩 AXImage）。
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
                // 装回真实内容与代次无关：回落/平铺逻辑可能已推进代次，但快照图层不能留在窗口里。
                self.restoreDetachedContent(in: window)
                guard self.frameAnimationGeneration == generation else { return }
                self.isAnimatingFrame = false
                self.frameAnimationTarget = nil
                self.restoreMinimumConstraintsIfNeeded(window)
            }
        }

        /// 把当前内容视图画成位图：用 AppKit 的 cacheDisplay，方向由系统处理（实测对
        /// SwiftUI 托管视图正立、完整；手写 CGContext 翻转在真机上得到过镜像图）。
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

        /// 回落落定后装回最小尺寸约束。
        /// 判据是「窗口此刻是否该有约束」，而不是「动画前有没有」——
        /// 全屏进入时约束已被卸掉，若按后者判断，退出全屏后约束就永远装不回来，
        /// 窗口可以被拖到 1100×760 以下。
        /// 只有普通窗口才该有约束：平铺态与全屏态装上会与系统动画抢尺寸。
        private func restoreMinimumConstraintsIfNeeded(_ window: NSWindow) {
            guard !window.styleMask.contains(.fullScreen), !isTiled(window) else { return }
            setMinimumConstraintsActive(true, window: window)
        }

        /// 最小内容尺寸对应的窗口 frame，保持当前中心；四边同时向中心收拢。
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

/// 去掉系统侧栏开关：侧栏固定展开，不提供收起入口。SwiftUI 的
/// `.toolbar(removing: .sidebarToggle)` 在 hiddenTitleBar 下不生效，
/// 这里只在窗口层移除系统 item，不绘制、不接管坐标与全屏行为。
// MARK: - 全局路由键与输入框判定

enum HomeKey {
    static let id = "__home__"
}

/// 本应用自身的 MCP 客户端标识：不写进下游列表，也不参与下游统计。
// MARK: - Home dashboard

struct HomeDashboard: View, Equatable {
    @Environment(\.controlActiveState) private var controlActiveState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let client: HubClient
    let status: HubStatus?
    let logs: [LogEvent]
    let clientCalls: [LogTail.ClientCall]
    let connected: Bool
    let lastError: String?
    // 管理面取数失败的提示（ContentView 的 admin/status / admin/tools 失败时非空）。
    let refreshError: String?
    /// 2026-12-25 性能：当前是否在首页；隐藏期间跳过首页 body 重算，返回时翻转触发刷新。
    let isActive: Bool
    /// 管理面状态的 UI 字段指纹（与 ContentView.lastStatusFingerprint 同源），用于等值比较。
    let statusRevision: String
    let onRefresh: (@escaping () -> Void) -> Void
    // 点刷新时同步刷新日志表（否则要等 3 秒定时器）。
    let onRefreshLogs: () -> Void
    let onSelectUpstream: (String) -> Void
    let onAddAuth: () -> Void

    /// 2026-12-25 性能：Equatable 忽略闭包身份（父视图每次重算都会新建闭包），
    /// 只看真正驱动首页内容的数据指纹；隐藏期间一律视为相等，不再整页重算。
    static func == (a: HomeDashboard, b: HomeDashboard) -> Bool {
        if a.isActive != b.isActive { return false }
        if !a.isActive { return true }
        return a.client === b.client
            && a.connected == b.connected
            && a.lastError == b.lastError
            && a.refreshError == b.refreshError
            && a.statusRevision == b.statusRevision
            && a.logs.count == b.logs.count
            && a.logs.first?.id == b.logs.first?.id
            && a.logs.last?.id == b.logs.last?.id
            && a.clientCalls.count == b.clientCalls.count
            && a.clientCalls.first?.epoch == b.clientCalls.first?.epoch
            && a.clientCalls.last?.epoch == b.clientCalls.last?.epoch
            && a.clientCalls.last?.client == b.clientCalls.last?.client
            && a.clientCalls.last?.tool == b.clientCalls.last?.tool
    }

    @State private var issueLabelIsCopy = false   // 点异常卡：「异常」动画变「复制」
    @State private var entered = false
    // 日志浏览器筛选：结果 all/ok/failed（与行状态 callState 同值域）、上游 all/内部名/native、
    // 窗口秒数（默认近 1 小时，与首页三卡同窗；不再提供「全部」档——去行数上限后
    // 「无限时间 + 无上限」会把大日志全量灌进列表）。
    @State private var resultFilter = "all"
    @State private var upstreamFilter = "all"
    @State private var clientFilter = "all"
    @State private var logWindow: Int = 3600
    // 鼠标点选行只保留选中底色。
    @State private var selectedCallId: String?
    // 是否跟随最新端（列表顶部）。只有用户停在最新端时才随新调用滚动；
    // 用户一旦滚离顶部就停止自动跟随，等其自行回到顶部再恢复。
    @State private var followNewest = true
    // 用户滚离顶部期间冻结列表内容：否则新行从顶部插入会把视图顶走，
    // 看起来仍然像「自动跟随」，只是方向相反。回顶部时解除冻结并切回实时数据。
    @State private var frozenCalls: [LogEvent]?
    /// 列表当前纵向偏移：AX 翻页按它算「现在看到第几行」。
    @State private var callsOffset: CGFloat = 0
    @State private var taskNotice = ""
    // 刷新按钮：环状对称旋转，最多 0.9 秒即停，不等慢请求。
    @State private var refreshing = false
    // 刷新代次：旧一轮的兜底计时不会停掉新一轮动画。
    @State private var refreshGeneration = 0
    // 六列共用同一把尺子：窗口变宽变窄都按 29/22/9/10/18/12 分配，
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

        /// 六列 + 五道列距的净宽：表头与数据行都钉死在这一宽上。
        /// 2026-12-12 实测：只按比例 floor 分列会把六次取整的零头丢在行尾，
        /// 行比卡片窄 3pt（AX 行 777 / 卡片 780），选中底色与列右缘对不上。
        var track: CGFloat {
            tool + client + result + time + upstream + duration + spacing * 5
        }
    }

    private func callColumns(_ width: CGFloat) -> CallColumns {
        let ratios: [CGFloat] = [0.29, 0.22, 0.09, 0.10, 0.18, 0.12]
        let available = max(0, width - 5 * 8 - 2 * 4)
        // 前五列按比例取整，最后一列吃掉全部零头：六列之和恒等于可用宽度，
        // 任何窗口宽度下行、表头、选中底色三者右缘同一条线。
        var widths = ratios.dropLast().map { floor(available * $0) }
        widths.append(max(0, available - widths.reduce(0, +)))
        return CallColumns(tool: widths[0], client: widths[1], result: widths[2],
                           time: widths[3], upstream: widths[4], duration: widths[5])
    }

    private func clientLabel(_ raw: String?) -> String {
        guard let raw, !raw.isEmpty, raw != "unknown" else { return T("client.unknown") }
        return ideDisplayName(raw)
    }

    /// 来源（下游）列：只显示客户端名。
    /// 2026-12-06 用户令：所有列表移除客户端版本号（原「名称 · 版本」口径作废）。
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

    /// 在线下游 key 集合：旧实现对每行都重扫一遍 clientCalls（最多上万条），
    /// 分屏拖拽时「每帧 × 每行 × 记录数」直接拖垮主线程（sample 实测热点即 callRow）。
    /// 现按「记录首末 + 活跃客户端数 + 5 秒时间片」缓存成 Set，行内只做 O(1) 命中。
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

    /// 日志行图标：当前仍连接的 key 直接在线；否则看最近真实调用是否在 5 分钟内。
    private func clientOnline(_ call: LogEvent) -> Bool {
        guard let raw = call.clientName, let key = ideKey(raw) else { return false }
        return onlineClientKeys.contains(key)
    }

    private var selectedClientLabel: String {
        if clientFilter == "__unknown__" { return T("client.unknown") }
        if let hit = knownClients.first(where: { $0.key == clientFilter }) { return hit.label }
        return clientLabel(clientFilter)
    }

    /// 2026-12-25 性能：筛选菜单的客户端清单按调用记录指纹 + 语言单槽缓存，
    /// 旧实现每次首页 body 重算都全量扫最多 8000 条调用再排序。
    private static var knownClientsCache: (key: String, value: [(key: String, label: String)])?

    private var knownClients: [(key: String, label: String)] {
        let key = "\(L10n.current.rawValue)|\(clientCalls.count)|\(clientCalls.first?.epoch ?? 0)"
            + "|\(clientCalls.last?.epoch ?? 0)|\(clientCalls.last?.client ?? "")"
            + "|\(clientCalls.last?.tool ?? "")"
        if let cached = Self.knownClientsCache, cached.key == key { return cached.value }
        // 与侧栏共用 32MB 调用索引，避免旧客户端离开首页日志尾部后从筛选菜单消失。
        var byKey: [String: String] = [:]
        for call in clientCalls {
            guard isDownstreamClient(call.client) else { continue }
            let key = ideKey(call.client) ?? call.client
            guard key != "unknown" else { continue }
            byKey[key] = clientLabel(call.client)
        }
        let value: [(key: String, label: String)] = byKey
            .map { (key: $0.key, label: $0.value) }
            .sorted { $0.label < $1.label }
        Self.knownClientsCache = (key, value)
        return value
    }


    private var currentNames: Set<String> {
        Set((status?.upstreams ?? []).map { normUpstream($0.name) })
    }

    private func belongsHere(_ e: LogEvent) -> Bool {
        guard let upstream = e.upstream else { return true }
        if upstream == "native" || upstream == "process" { return true }
        return currentNames.contains(normUpstream(upstream))
    }

    /// 调用表面显示全部日志（不只 tool_call），可按失败/上游/时间窗筛选。
    /// 2026-12-04 审查 Q2：同一次调用（同 ticket）此前被拆成 queue_enqueue / queue_start /
    /// queue_done / tool_call 最多四行，列表读起来像四次调用。现按 ticket 合并成一行：
    /// 状态取已出现的最新阶段（排队 N / 执行 / 成功 / 失败 / 超时挂起），时间用入队时间，
    /// 耗时只在进入终态后显示。无 ticket 的行（旧日志、log / admin 事件）仍按单条显示；
    /// 筛选与倒序都以合并后的行为准（行数上限已按交接件十七移除）。
    /// 前提：服务端已把 ticket 补进终答 tool_call 行（本次同批改动 + 单测
    /// test_tool_call_log_line_carries_queue_ticket 实测通过）；改动前落盘的旧行没有
    /// ticket，会按单条显示，不会误并。
    /// 合并行单槽缓存（与 ContentView.downstreamCache 同一模式，仅主线程渲染路径读写）。
    /// 2026-12-07：body 会被 ideNow 每秒推进触发重算，旧实现每次都重新 filter+merge+sort，
    /// 最多数千条日志每秒全量排一遍，顶部统计卡与调用表同时被拖住。
    /// 现改为「5 秒桶 + logs 指纹 + 筛选条件」作缓存键，命中即复用上一批合并行；
    /// 5 秒桶让时间窗边界最多晚 5 秒扫过一次，与 3 秒日志刷新同量级，可接受。
    private static var callsCache: (key: String, value: [LogEvent])?

    private var calls: [LogEvent] {
        // logs 指纹与 refreshLogs 的更新判据同源（条数 + 首末 id）：该判据下 logs 未变，
        // 缓存键就不变，不会漏掉任何一次真正的日志更新。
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
            // 「最近工具调用」只收真实调用事件。event=log 是中枢自身的 admin 诊断行
            // （oauth_status / upstream_status 等轮询），没有下游身份，混进来会成排显示
            // 「log · 未知客户端 · 信息」，既误导身份判断，也把真实调用挤出视野。
            guard e.event != "log" else { return false }
            // tool_error 没有 ticket，无法与同一次调用的 tool_call 行合并，
            // 会让每次失败在表里出现两次、异常数虚高近一倍；错误详情已随
            // tool_call 行（ok=false 且带 error）落库，这里只保留调用行。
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
        // 同一次调用的判定键必须带服务启动世代：ticket 是进程内自增，重启后会复用。
        let groupKey = { (e: LogEvent) -> String? in
            guard let ticket = e.ticket else { return nil }
            return "\(e.bootID ?? "boot-unknown")#\(ticket)"
        }
        // 同组早期事件可能在时间窗外；只要任一阶段在窗内，就保留该次调用
        // 的完整阶段序列，确保入队时间、阶段和行身份不随窗口边界漂移。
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
        // 客户端筛选必须在合并之后：queue_enqueue / late_result 等阶段可能没有
        // client_name，提前筛选会把它们删掉；合并时已从同组 tool_call 继承身份。
        let clientMerged = clientFilter == "all"
            ? merged
            : merged.filter { matchesClientFilter($0, clientFilter: clientFilter) }
        let shown: [LogEvent]
        switch resultFilter {
        case "failed": shown = clientMerged.filter { callState($0) == .failed }
        case "ok": shown = clientMerged.filter { callState($0) == .ok }
        default: shown = clientMerged
        }
        // 行数不再截断（交接件十七：去 suffix/prefix(200)）；时间窗默认 1 小时且不可选「全部」，
        // 列表用 LazyVStack 按需渲染，上限由时间窗与读取缓存（近 2 小时 / 6 万条）兜底。
        return shown.sorted { a, b in
            a.epoch != b.epoch ? a.epoch > b.epoch : a.id < b.id
        }
    }

    /// 时间窗按「该行任一阶段落在窗内」判定：先放行成员事件，合并后再按入队时间展示，
    /// 避免长任务因入队时刻超出窗口而整行消失（终态就在眼前却看不见）。
    private var callCutoff: Double {
        Date().timeIntervalSince1970 - Double(logWindow)
    }

    /// 阶段先后：info < queued < running < ok < timeout < failed。
    /// 取 rank 最大的成员当代表（并列取更晚出现的），工具名/上游/耗时等字段随之保留。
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

    /// 已进入终态：此时才允许显示 duration_ms。
    private func isTerminalPhase(_ s: CallState) -> Bool {
        s == .ok || s == .failed || s == .timeout
    }

    /// 按「服务启动世代 + ticket」合并。日志顺序即时间顺序：同一组再次 queue_enqueue
    /// 视为新一次调用（ticket 是进程内自增，服务重启后会从 1 复用），此时结束上一组、
    /// 另起一行，避免把两次不同调用并成一行。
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
            // 超时后成功补取会写同 ticket 的 late_result/ok；它是这次调用的最终结果，
            // 应取代先前的“超时待取”。其他事件仍按原 rank，失败终态不被成功覆盖。
            if e.event == "late_result" && e.status == "ok"
                && callState(old) == .timeout && callState(e) == .ok {
                merged = e
            }
            // 行身份保持稳定：合并前后同一行不会因代表事件切换而丢选中/滚动定位。
            merged.id = old.id
            merged.epoch = min(old.epoch, e.epoch)
            // 迟到补取（late_result）等阶段事件不自报下游身份，代表行继承同组已有身份，
            // 否则成功补取会把「Trae CN」变成「未知客户端」。
            if merged.clientName == nil { merged.clientName = old.clientName }
            if merged.clientVersion == nil { merged.clientVersion = old.clientVersion }
            if !isTerminalPhase(callState(merged)) { merged.durationMs = nil }
            out[i] = merged
        }
        return out
    }


    /// 异常 = 与列表同一批合并行里 callState == .failed 的行（交接件十七口径：
    /// 同窗、同上游/下游/结果筛选；level=warn 但 ok=true 的行不再计入）。
    /// 计数与「复制」取同一集合，格式仍走 formattedIssue。
    private var issues: [LogEvent] {
        calls.filter { callState($0) == .failed }
    }

    var body: some View {
        // 合并行只算一次：统计卡、调用表共用同一批行，避免同一轮 body 里重复 merge+sort。
        // 2026-12-13 审查 C10：统计卡与调用表必须同一口径。列表在冻结期
        // 渲染 frozenCalls，统计若继续用实时 calls，冻结时两处数字对不上。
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
            // 上游列表只在左侧栏展示；中心「上游状态」卡片已删（重复且状态口径易不一致）。
            // 异常只在统计卡显示条数；明细统一在「最近工具调用」里筛选查看，不再单独占一块。
            callsCard(rows)
                .frame(maxHeight: .infinity, alignment: .top)
                .opacity(entered ? 1 : 0)
                .offset(y: entered ? 0 : 12)
                .animation(reduceMotion ? nil : Motion.easeOut(0.28).delay(Motion.scaled(0.10)), value: entered)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear {
            // 2026-12-06 用户授权：首页改为分元素错峰渐进入场（标题→统计卡→调用表）。
            // 先渲染首帧再切状态，避免 withAnimation 与首次布局同帧导致动画被吞。
            entered = false
            DispatchQueue.main.async { entered = true }
        }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 16) {
            // 左侧：AIO 标 + 标题（绿点已去掉，健康色由侧栏标题承载）。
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
                    Text(lastError).font(.system(size: 11)).foregroundStyle(.red)
                }
                if let refreshError {
                    Text(refreshError).font(.system(size: 11)).foregroundStyle(.orange)
                }
            }
            .font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
            // 刷新按钮：白色圆环匀速旋转（中心对称），0.9 秒封顶，慢请求也不长转。
            Button {
                guard !refreshing else { return }
                refreshGeneration += 1
                let gen = refreshGeneration
                refreshing = true
                // 点「刷新」必须同时刷新调用表：原实现只走 refresh()，
                // 「最近工具调用」要等 3 秒定时器才更新，用户点完看不到表格变化，
                // 容易误判刷新无效。
                // 2026-12-12 用户令：刷新动画按苹果口径——转圈跟随真实请求时长，
                // 只保留"最短可见 0.35s"防闪烁 + 3s 硬超时，不再用 0.9s 固定截断。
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
                    // 刷新期间用系统原生 ProgressView（官方无限旋转动画），
                    // 不再自绘圆环与角度计算。
                    // 2026-12-12 用户令：起止改成整块瞬切。原来两枚字形成员各自挂
                    // .transition(.opacity)，容器再挂 0.16s 隐式动画——起、止各有 0.16s
                    // 让"旋转圆环"和"静态箭头"同时半透明叠在一格 36pt 里，观感就是
                    // 重影与突变；瞬切后不存在任何中间帧。
                    if refreshing {
                        ProgressView()
                            .progressViewStyle(.circular)
                            .controlSize(.small)
                            // 2026-12-12 实测：容器挂 glassEffect 时材质盖在内容之上，
                            // 静止态白色箭头只有 max lum 153（返回/加号钮 255）。系统圆环
                            // 却按 100% 白渲染（245），起转/停转就成了"亮一下再暗回去"。
                            // 把圆环压到与箭头同一亮度，两态切换不再有亮度跳变。
                            .tint(Color.white.opacity(0.62))
                    } else {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(Color.white)
                    }
                }
                // 2026-12-07：macOS 27 SDK 的液态玻璃（带色），36pt 正圆，
                // 与侧栏返回钮、加号同一规格；窗口不是最前面时褪成灰色。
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
        // 与上游详情头部共用 64pt 高度；2026-12-12 钉死上限——筛选后列表变短时
        // 弹性高度会吸走空出来的空间，导致点 filter 整页跳动。
        .frame(maxWidth: .infinity, minHeight: 64, maxHeight: 64, alignment: .center)
        // 2026-12-12 用户令：顶部标题卡改用原生同心形状，圆角由容器自动算。
        .concentricCard()
    }

    /// 结束本轮刷新：移除圆环即停转（TimelineView 随视图移除而停，无残留重绘）。
    /// 角度由时间戳驱动，不再需要无动画事务归零。
    private func finishRefresh(gen: Int) {
        guard gen == refreshGeneration else { return }
        refreshing = false
    }

    private func metrics(_ rows: [LogEvent]) -> some View {
        // 三卡与「最近工具调用」列表同源（交接件十七判定 1）：同一批合并行、
        // 同一时间窗（默认近 1 小时）与同一组筛选，排队/执行/异常分别数
        // callState == .queued / .running / .failed 的行数。成功率卡已按裁定删除。
        let queuedCount = rows.filter { callState($0) == .queued }.count
        let runningCount = rows.filter { callState($0) == .running }.count
        let failedCount = rows.filter { callState($0) == .failed }.count
        // 2026-12-28：第四块「授权」卡——已就绪上游数/上游总数与待授权数，
        // 并带「添加授权」按钮。待授权口径＝未就绪，或 oauth 状态为未授权/需重授权。
        let upstreams = status?.upstreams ?? []
        let readyCount = upstreams.filter { $0.ready }.count
        let authPending = upstreams.filter { up in
            if !up.ready { return true }
            let st = status?.oauth[up.name]?.state
            return st == "unauthorized" || st == "needs_reauth"
        }.count
        return LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: 4),
                         spacing: 12) {
            metric(T("metric.queued"), "\(queuedCount)", "hourglass", .orange,
                   id: "aio.home.metric.queued")
            metric(T("metric.running"), "\(runningCount)", "bolt.fill", .green,
                   id: "aio.home.metric.running")
            // 异常条数：数值左、图标+标签右，与其它两卡同一网格；复制按钮固定 14pt 占位避免挤压标签。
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
            // AX 一次激活即复制全部异常摘要（不经过「先变复制再点」的两步视觉态）。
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
            authMetricTile(ready: readyCount, total: upstreams.count, pending: authPending)
        }
    }

    /// 第四块统计卡「授权」：左半显示（已就绪/上游总数 + 待授权数），右半显示
    /// 钥匙标签与「添加授权」按钮；沿用其它三卡的液态玻璃与中心对齐。
    private func authMetricTile(ready: Int, total: Int, pending: Int) -> some View {
        let tint: Color = pending > 0 ? .orange : .green
        let ratio = "\(ready)/\(total)"
        let pendingText = T("auth.pending_n", pending)
        return HStack(spacing: 0) {
            VStack(spacing: 2) {
                Text(ratio)
                    .font(.system(size: 24, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(tint)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .contentTransition(.numericText())
                    .animation(Motion.smooth(0.22), value: ratio)
                Text(pendingText)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(pending > 0 ? Color.orange : Color.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }
            .frame(maxWidth: .infinity, alignment: .center)
            .accessibilityElement(children: .ignore)
            .accessibilityIdentifier("aio.home.metric.auth")
            .accessibilityLabel(Text(T("oauth.title")))
            .accessibilityValue(Text(T("auth.card_a11y", ready, total, pending)))
            .accessibilityAddTraits(.isStaticText)
            VStack(spacing: 5) {
                HStack(spacing: 5) {
                    Image(systemName: "key.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(tint)
                    Text(T("oauth.title"))
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                }
                Button {
                    onAddAuth()
                } label: {
                    Text(T("auth.add"))
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Color.white)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .padding(.horizontal, 10)
                        .frame(height: 24)
                        .contentShape(Capsule())
                        .glassEffect(.regular.tint(controlActiveState == .key ? Brand.blue : Color.gray).interactive(),
                                     in: .capsule)
                }
                .buttonStyle(.plain)
                .help(T("auth.add_help"))
                .accessibilityIdentifier("aio.home.auth.add")
                .accessibilityLabel(Text(T("auth.add")))
            }
            .frame(maxWidth: .infinity, alignment: .center)
        }
        .padding(.horizontal, 8)
        .frame(maxWidth: .infinity, minHeight: 74)
        .glassCard(Radii.statTile)
    }

    private func metric(_ title: String, _ value: String,
                        _ icon: String, _ tint: Color, id: String) -> some View {
        // 数值居中于左半、图标+标签居中于右半（内容与详情页统计卡共用）。
        StatTileContent(value: value, label: title, icon: icon, tint: tint)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(title))
            .accessibilityValue(Text(value))
            .accessibilityAddTraits(.isStaticText)
            .accessibilityIdentifier(id)
            .glassCard(Radii.statTile)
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
                                          active: Bool, id: String,
                                          @ViewBuilder menu: () -> Content) -> some View {
        Menu {
            menu()
        } label: {
            HStack(spacing: 4) {
                // 每个筛选条件统一「标签：值」，与列头的冒号口径一致。
                Text(label + T("label_colon"))
                Text(value).lineLimit(1).truncationMode(.middle)
            }
            // 一个胶囊 = 一个 AX 节点。两个 Text 各自成节点时，一行筛选择出 8 个
            // AXMenuButton（每个胶囊两份），按名字语义点击会报「不能唯一命中」。
            .accessibilityElement(children: .combine)
            // 2026-12-12 用户令：筛选胶囊定宽，选中值长度变化时不再把整行推得左右跳。
            // 2026-12-25 用户令：胶囊内「标签+值」默认中心对齐（不再靠左留空）。
            .frame(width: 150, alignment: .center)
            .font(.system(size: 12, weight: active ? .semibold : .medium))
            .foregroundStyle(active ? Color.white : Color.primary)
            .lineLimit(1)
            .padding(.horizontal, 11)
            .frame(height: 28)
            // 2026-12-13：胶囊同为液态玻璃——未生效是中性玻璃，生效才带品牌蓝。
            .liquidGlassCapsule(
                tint: active ? (controlActiveState == .key ? Brand.blue : Color.gray) : nil,
                // 未生效胶囊在白卡片上必须仍看得出是一枚控件：给一层 4% 主色薄纱。
                veil: active ? nil : Color.primary.opacity(0.045))
        }
        .buttonStyle(.plain)
        // 不用 .borderlessButton：该样式把 label 渲染成无边框accent色文字并吞掉玻璃胶囊背景
        // （实测截图为蓝色文字列头式）。默认 menuStyle 才原样渲染 label 的 glassEffect 胶囊。
        .menuIndicator(.hidden)
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityIdentifier(id)
        .accessibilityLabel(Text(label + " " + value))
        .accessibilityAddTraits(active ? AccessibilityTraits.isSelected : AccessibilityTraits())
    }

    /// 时间窗文案：60 分钟以内按分钟，以上按小时（缓存上限 2 小时）。
    private var logWindowLabel: String {
        logWindow > 3600 ? T("filter.hours", logWindow / 3600)
                         : T("filter.minutes", logWindow / 60)
    }

    /// 筛选条件指纹：变化时解除冻结并从最新端重新展示。
    private var filterSignature: String {
        "\(resultFilter)|\(upstreamFilter)|\(clientFilter)|\(logWindow)"
    }

    private func callsCard(_ allRows: [LogEvent]) -> some View {
        // 冻结期间用快照渲染，保证用户查看旧记录时列表内容与位置都不动。
        let rows = frozenCalls ?? allRows
        // 收紧标题→表头、表头→首行的空隙；字体与滚动逻辑保持不变。
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(T("calls.title"))
                    .font(.system(size: 15, weight: .semibold))
                if !taskNotice.isEmpty {
                    Text(taskNotice)
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.tail)
                        // 2026-12-13 审查 C17：提示原先只写不清，会一直挂在标题行。
                        // 仿 deleteNotice：4 秒后自动清空；文案变化重新计时。
                        .task(id: taskNotice) {
                            try? await Task.sleep(nanoseconds: 4_000_000_000)
                            if !Task.isCancelled { taskNotice = "" }
                        }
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
                filterMenu(T("filter.time"), value: logWindowLabel,
                           active: logWindow != 3600, id: "aio.home.filter.time") {
                    // 「全部」档仍不提供：无限时间窗会把大日志全量灌进列表。
                    // 上限对齐读取缓存（近 2 小时）：2 小时是内存里真实可用的全部数据，
                    // 再长的档位只是空列表。2026-12-12 用户报“列多久滚不动”＝原来
                    // 最长只到 60 分钟，窗口内确实没有更早的行；补 2 小时档后可继续下滚。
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
                // 2026-12-12（右下拉伸排查的加固）：把列宽签死的卡片内容显式钉在几何宽度上，
                // 任何选择态/其他状态引起的重新测量都不会把这块撑到比卡片更宽；
                // 再配 .clipped()，即便某帧被提议了窗口宽度也画不出卡片边界。
                VStack(spacing: 6) {
                    // 表头与数据行共用同一组比例列。
                    HStack(spacing: cols.spacing) {
                        // 六个列头只用标题、不带冒号；文字列一律对到列的左缘（与数据行起点同 x）。
                        Text(T("col.tool"))
                            .frame(width: cols.tool, alignment: .leading)
                        // 2026-12-13 用户令（列头对齐）：下游/上游两列的列头都对到列的左缘，
                        // 即数据行的图标起点，不再用「图标槽+间距」把列头文字往右推 22/18pt。
                        // 两列图标槽统一 16pt、槽与文字间距统一 6pt，列头与数据的起点规则完全一致。
                        Text(T("col.client"))
                            .frame(width: cols.client, alignment: .leading)
                        Text(T("col.result"))
                            .frame(width: cols.result, alignment: .trailing)
                        Text(T("col.time"))
                            .frame(width: cols.time, alignment: .trailing)
                        Text(T("col.upstream"))
                            .frame(width: cols.upstream, alignment: .leading)
                        Text(T("col.duration"))
                            .frame(width: cols.duration, alignment: .trailing)
                    }
                    // 2026-12-12：表头必须撑满并左对齐——原来没撑满，在居中的 VStack 里
                    // 被整体右移，导致下游列比数据行偏 25.5pt（AX 实测）。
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
                            // 2026-12-12 用户令：列表吃掉卡片剩余高度，不再在卡片底部留大片空白。
                            .frame(maxHeight: .infinity)
                            .scrollIndicators(.hidden)
                            // 2026-12-13：AX 翻页滚动。此前辅助功能/AX 自动化对本列表
                            // 发 AXScrollDownByPage 完全不动（SwiftUI 只认指针滚轮），
                            // 读屏三指翻页与 CUA 都拿不到下一页。行高恒 26pt，按实时光偏移翻页。
                            .accessibilityScrollAction { edge in
                                guard !rows.isEmpty else { return }
                                let pageRows = max(1, Int(geo.size.height / 26) - 1)
                                let top = max(0, Int((callsOffset / 26).rounded()))
                                let target = edge == .bottom
                                    ? min(rows.count - 1, top + pageRows)
                                    : max(0, top - pageRows)
                                proxy.scrollTo(rows[target].id, anchor: .top)
                            }
                            // 滚动期间冻结轮询落地，停下的下一个 tick 再补。
                            .onScrollPhaseChange { _, phase in
                                RefreshGate.setScrolling(phase != .idle)
                            }
                            .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.y } action: { _, y in
                                callsOffset = y
                                RefreshGate.noteScrollActivity()
                            }
                            // calls 是「新→旧」倒序，最新一条在列表顶部。
                            // 记录用户是否停在最新端：只有停在顶部时才跟随新调用；
                            // 滚离顶部（去看旧记录）期间绝不抢滚动位置，回顶部自动恢复。
                            // 0=贴顶跟随、1=过渡带、2=已滚离顶部。
                            // 2026-12-12 实测：只判 minY<=8 时，启动瞬间的几何回调
                            // 会从 0 跳到 8.5 就触发冻结；那一刻 calls 还没落地，
                            // frozenCalls 被冻成空数组，之后筛选不变就永远解不开，
                            // 列表表现成“只有一段、不再加行、也滚不动”。
                            // 现在要滚过 24pt 才冻结，且只接受非空快照；回到顶部必解冻。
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
                            // 用户主动改筛选：解除冻结，回到最新端重新展示。
                            .onChange(of: filterSignature) { _, _ in
                                frozenCalls = nil
                                followNewest = true
                                if let top = calls.first {
                                    proxy.scrollTo(top.id, anchor: .top)
                                }
                            }
                            // 用首行 id 而不是 count：时间窗滑动导致「进一条、出一条」
                            // 时 count 不变，但首行已换，仍需跟随。
                            .onChange(of: calls.first?.id) { _, _ in
                                guard followNewest, let top = calls.first else { return }
                                // 2026-12-12：原来这里套了 0.18s 动画，每次自动刷新插入新行
                                // 都会把整列再滚一次——观感就是"抽搐"。停在最新端时 offset 本来
                                // 就在 0，新行自然出现在顶部，无需再滚；真离开顶部时也直接归位，
                                // 不要动画打断阅读。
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
                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                .lineLimit(1).truncationMode(.middle)
                .frame(width: columns.tool, alignment: .leading)
            HStack(alignment: .center, spacing: 6) {
                // 未自报/不识别身份的调用统一用 App Intents 图标。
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
                // 2026-12-12 用户令：结果列统一右对齐，超时行不能例外（原来 .leading）。
                .frame(width: columns.result, alignment: .trailing)
                .help(T("call.fetch_result_help", ticket))
                .accessibilityIdentifier("aio.home.call.fetch.\(ticket)")
                .accessibilityLabel(Text(T("call.fetch_result")))
                .accessibilityHint(Text(T("call.fetch_result_help", ticket)))
            } else {
                Text(callStateText(c))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(callStateColor(c))
                    // 2026-12-12 用户令：结果列不逐项缩放（同列字号必须一致），超宽一律截断。
                    .lineLimit(1).truncationMode(.tail)
                    // 结果列右对齐：OK/FAIL/TIMEOUT 宽度不同，右边缘对齐才齐整。
                    .frame(width: columns.result, alignment: .trailing)
            }
            Text(clockText(c.epoch))
                .font(.system(size: 11, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(Color.primary.opacity(0.72))
                .lineLimit(1)
                .frame(width: columns.time, alignment: .trailing)
            // 图标槽与下游列同规格（16pt + 6pt 间距）：两列的图标中心线、文字基线一致。
            HStack(spacing: 6) {
                UpstreamIcon(name: c.upstream ?? "native", size: 16)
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
                // 数值列统一右对齐：位数变化时个位仍对齐。
                .frame(width: columns.duration, alignment: .trailing)
        }
        // 行宽与表头共用同一把尺子：HStack 先钉到列净宽 track，再交给内距撑出整行宽。
        // 选中底色只染 track（见下方 .background），不跟内距一起铺满，避免外扩到卡片边。
        .frame(width: columns.track, alignment: .leading)
        // 2026-12-13 审查 C11：行高钉死 26pt。AX 三指翻页按 /26 估算页行数，
        // 原实现只有垂直 padding 5（实际约 27pt），估算与实际不一致。
        .frame(height: 26)
        // 2026-12-13 用户令（选中底色不越界）：底色只盖列宽 track，左右各留 4pt 内距，
        // 左缘与「工具」列头、右缘与「耗时」数字同一条线；不再连内距一起染、外扩到卡片边。
        .background(isSelected ? Brand.selectionFill : Color.clear,
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .padding(.horizontal, columns.horizontalPadding)
        // 行间发丝线：密集列表靠横向分隔才追得住行，透明度过低等于没有。
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Color.primary.opacity(0.07))
                .frame(height: 0.5)
                .padding(.horizontal, 2)
                .allowsHitTesting(false)
        }
        .contentShape(Rectangle())
        .onTapGesture { selectedCallId = c.id }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("aio.home.call.\(c.id)")
        .accessibilityLabel(Text(callRowLabel(c)))
        .accessibilityValue(Text(callStateText(c)))
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { selectedCallId = c.id }
    }

    /// 调用行的可读摘要（工具 · 下游 · 结果 · 时间 · 上游 · 耗时）。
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

// MARK: - Detail

/// 内容区最近一次尺寸的引用盒（写入不触发视图更新）。
private final class ContentSizeBox {
    var size: CGSize = CGSize(width: 1100, height: 820)
}

/// 窗口尺寸停止变化后的延迟恢复（去抖），避免每帧写 @State。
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

/// 详情页日志扫描缓存：同一秒内、日志指纹不变时复用结果。
/// 只为消除重复计算，不改变任何筛选口径、顺序或刷新节奏。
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
            // toolLimit 原口径是「最后一条带 limits.tool 的事件」，顺序覆盖即等价。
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
    /// limit 模式下的并发上限保留位（D16）：由 ContentView 持有，跨详情页存活。
    @Binding var limitConcurrency: Int?
    let onChanged: () -> Void

    @State private var mode: String = "fifo"
    @State private var concurrency: String = "1"
    @State private var timeout: String = "60"
    @State private var priority: String = "5"
    // 上一次已知的服务端真值（用于判断本地输入框有没有被用户手动改过）。
    // 服务端值变化时，只有「本地值仍等于上一次服务端真值」的字段才跟随刷新，
    // 用户正在编辑的字段不会被服务端推送冲掉。
    @State private var lastServerQueue: ServerQueue = ServerQueue.unknown
    @State private var copied = ""
    @State private var hoveredTool: String?
    @State private var hoveredOAuth = false
    // 引用盒保存当前上游名。Swift 闭包捕获的是旧 struct 值，不能用 self.up.name 防串页。
    @State private var pageIdentity = PageIdentity()
    // 工具行选中与描述展开分开记录：点行只选中，点描述/箭头才展开全文。
    // 窗口是否在前台：失焦时选中行不留蓝底。
    @State private var windowActive = NSApplication.shared.isActive
    // 标题改名：draftName 为编辑缓冲，显示统一走 displayName；up.name 始终只用于路由。
    @State private var editingName = false
    /// 改名期间的「点别处」监听：SwiftUI 点不可聚焦区域不会让输入框失焦，
    /// 所以用本地事件监听按命中测试判断这一下是不是落在输入框里。
    @State private var outsideClickMonitor: Any?
    /// 编辑/保存钮在窗口坐标里的矩形（AppKit 口径，y 向上），供「点别处」监听放行。
    @State private var toggleFrameInWindow: CGRect = .zero
    @State private var draftName = ""
    @State private var displayNameOverride: String?
    @State private var nameMessage = ""
    @FocusState private var nameFocused: Bool
    // 开关乐观更新：点击先改本地显示，不等 2 秒刷新；失败回滚。
    @State private var enabledOverride: Bool?
    // 服务端拒绝启用时的说明（kill switch / 需要 OAuth）。
    @State private var enabledMessage: String = ""
    @State private var awaitingOAuth = false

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
        var displayPriority: String { String(PriorityScale.normalized(priority)) }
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
        // 2026-12-12 用户令：用 GeometryReader 取可视高度，供内容 VStack 的 minHeight 使用。
        GeometryReader { geo in
            VStack(alignment: .leading, spacing: 10) {
                // 返回键/Home 键固定在 ContentView 侧栏顶部，此处不再自定义。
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
                                // 2026-12-12 用户令：工具卡不再撑满，按内容高度收回。

                        }
                        // 2026-12-12 用户令：内容按自然高度排版，工具卡收回到内容高度。
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                    }
                    .scrollIndicators(.hidden)
                    // 滚动期间冻结轮询落地（工具列表越长越明显），停下的下一个 tick 再补。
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
                // 授权回调完成后，服务端状态与 enabled 会刷新；结束等待并清理旧拒绝原因。
                if newState == "authorized" || newState == "expiring" {
                    if awaitingOAuth { enabledMessage = "" }
                    awaitingOAuth = false
                    onChanged()
                    // 回调会重启 stdio 上游；立即拉工具目录，避免开关已亮但工具仍是旧快照。
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { onChanged() }
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                // 从浏览器回到 app 就不再显示“等待”；即使取消授权，按钮也应恢复可点。
                // 后台 2 秒状态轮询仍会在回调成功后自动刷新授权徽章与启用开关。
                if awaitingOAuth {
                    awaitingOAuth = false
                    onChanged()
                }
            }
            // 服务端队列真值变化（任意一项）时跟随刷新本地输入框。
            // 用 onChange 传入的 new 快照驱动，不依赖闭包里读到的 up。
            .onChange(of: serverQueue) { _, newQueue in
                syncQueueFieldsFromServer(newQueue)
            }
        }
    }

    /// 2026-12-12 用户令：排队策略从独立卡并入上游标题行——28pt 高、只留数字，
    /// 功能与读写不变（仍然走 commitConcurrency / applyQueue，刷新后由 sync 回填）。
    /// 2026-12-12 用户令：三个数字控件必须同一套外框（同宽同高同内距同箭头槽）。
    /// 宽度取「60 s ＋ 上下箭头」能完整容纳的安全值：值槽 30 + 间距 4×2 + 单位 8
    /// + 箭头槽 18 + 左右内距 8×2 = 88。三个字段共用这一个常量，禁各自写死。
    /// 2026-12-12 用户令：三控件收窄（并发→超时→优先 顺序不变，标签用短名）。
    /// 2026-12-13 审查 C2 + 复审 R6：标签会缩字，按实测自然宽重新定宽。
    /// 复审实测（12pt medium）：中文「并发：「29.9pt；英文「Timeout: 」54.5pt。
    /// 控件内固定开销压到 88pt = 内距 16 + 4 个间距×2（原×4）+ 左弹性 2（原 4）
    /// + 值槽 46 + 箭头槽 16。
    /// 中文 126 → 标签可用 38 ≥ 29.9+1；英文 146 → 可用 58 ≥ 54.5+1。
    /// 两套界面都不再缩放（minimumScaleFactor 不再生效）。
    private var policyFieldWidth: CGFloat {
        // 语言变化时整树按 .id(i18n.lang) 重建，这里读全局当前语言即可。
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
            // 2026-12-12 用户令：直通／串行／限流由 agent 侧决定，界面不再给用户改，
            // 滑块整块移除（读取仍走 up.mode，写入仍走 applyQueue）。
        }
        .fixedSize()
    }

    /// 详情页标题的最大宽度：超出就单行截断。
    /// 长名字不能把状态胶囊、授权按钮和右侧开关挤出可视区。
    private let detailTitleMaxWidth: CGFloat = 320

    private var header: some View {
        // 2026-12-12 用户令：排队策略并入「上游标题行」，就是同一行。
        // 之前单行溢出的原因是左侧 22pt 占位 + 行距 16 + 控件全宽；这里一并收紧。
        HStack(alignment: .center, spacing: 10) {
            // 2026-12-12：删掉这 22pt 占位——并入四控件后单行没有余量（实测正是它把开关顶出卡片）。
            // 标题留在左侧；状态胶囊和授权按钮由弹性间隔推到右侧开关旁边。
            HStack(spacing: 10) {
                if editingName {
                    // 2026-12-13 用户令：标题编辑要有「编辑/保存」轮换的液态玻璃控件，
                    // 不要只把标题换成 SDK 输入框。右侧轮换钮见下面的 renameToggle。
                    TextField("", text: $draftName)
                        .font(.system(size: 26, weight: .semibold))
                        .textFieldStyle(.plain)
                        // 宽度随输入实时伸展，但封顶 detailTitleMaxWidth：
                        // 长名字不能把状态胶囊、授权按钮和右侧开关挤出可视区。
                        .fixedSize(horizontal: true, vertical: false)
                        .frame(minWidth: 80, maxWidth: detailTitleMaxWidth, alignment: .leading)
                        .clipped()
                        .focused($nameFocused)
                        .onSubmit { commitName() }
                        .onChange(of: draftName) { _, new in
                            displayNameOverride = new.isEmpty ? nil : new
                        }
                        // 2026-12-13 用户令：点别处＝取消修改，不再「失焦即提交」。
                        // 回车仍是提交（onSubmit 先置 editingName=false，这里的守卫避免再取消一次）。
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
                            // 单行 + 尾部截断 + 封顶宽度：长名字会把状态胶囊、
                            // 授权按钮和右侧开关挤出可视区；短名字仍按内容宽度排布。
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
                // 编辑/保存轮换：同一颗液态玻璃圆钮，空闲态铅笔（进入编辑）、编辑态对勾（保存）。
                Button {
                    withAnimation(Motion.easeOut(0.18)) {
                        if editingName { commitName() } else { beginNameEdit() }
                    }
                } label: {
                    // 2026-12-13 用户令：与侧栏「+」同尺 36pt；图标用符号替换动画，
                    // 不再瞬间跳字（原来 28pt 且无过渡，看着像闪一下）。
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
            // 最右侧：启用总开关（Copy summary 按钮已移除），严格贴右、右边距 14pt 不变。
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
                                // 启用被 OAuth 拦截时，服务端已生成授权 URL；
                                // 与详情页授权按钮走同一跳转，不必再点一次。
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
            // 与工具行开关同一内缩量：两者都往卡片内侧收 8pt，而不是贴边。
            .padding(.trailing, 8)
        }
        .padding(.horizontal, 14)
        // 2026-12-13 审查 C7：数字胶囊高 46，上下各 9 = 64，与 minHeight/maxHeight
        // 严丝合缝。原 padding 10 让内容 66pt 垂直溢出 1pt/侧（被裁切或顶开）。
        .padding(.vertical, 9)
        // 与首页 PID 头部一致：常规态最小高度 64，内容垂直居中。
        // 2026-12-12 用户令：两行结构后仍要钉住高度——上限只比第一行高一点点，
        // 否则工具少的页面上它会把剩余空间吸走（实测曾涨到 273.5pt）。
        .frame(maxWidth: .infinity, minHeight: 64, maxHeight: 64, alignment: .center)
        // 2026-12-12 用户令：顶部标题卡改用原生同心形状，圆角由容器自动算。
        .concentricCard()
    }

    /// 改名期间挂上本地鼠标监听：按下点不在输入框内 → 取消修改。
    /// 「在输入框内」用 AppKit hitTest 判定（沿父链找文本控件），不依赖坐标口径换算。
    private func installOutsideClickMonitor() {
        guard outsideClickMonitor == nil else { return }
        outsideClickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown]) { event in
            // 落在「编辑/保存」钮上的这一下不算「点别处」：否则会先被取消、
            // 按钮动作再重新进编辑态，表现成「点确认一直确认」。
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

    /// SwiftUI 的输入框在 AppKit 里可能是 NSTextField/NSTextView，也可能是私有视图类；
    /// 类名兜底，命中即视为「还在输入框里」，不取消。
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
        // 2026-12-13 用户令：点别处＝取消修改。
        // 注意：输入时 onChange(of: draftName) 会把每个字符实时写进 displayNameOverride，
        // 所以这里必须回到「服务端真值」而不是 displayName——否则刚输入的内容会被当成原名。
        displayNameOverride = nil
        draftName = up.displayLabel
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
            draftName = up.displayLabel
            displayNameOverride = nil
            nameMessage = T("detail.rename_empty")
            return
        }
        // 与服务端真值比较，不能和 displayName 比：输入时 displayNameOverride 已经
        // 跟着变成新值，拿它比较会永远相等，服务端调用被直接跳过（改名不落库）。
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
        // 服务端拒绝时把本地乐观覆盖撤回，否则界面会一直显示没写进服务端的名字。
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

    /// 与首页统计卡同一版式（共用 StatTileContent）：数值居中左半、图标+标签居中右半，无描述行。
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


    /// 2026-12-12 用户令：排队策略那一整块删掉后，这张卡只剩 HTTP 复制行；
    /// 没有 http 时返回空视图，不留空容器。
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
                            // 先核对页代次，再写剪贴板：否则切页后的迟到令牌会覆盖用户剪贴板。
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


    private var normName: String { normUpstream(up.name) }

    /// 三处全量日志扫描（今日异常 / 近 30 分钟异常 / 每工具上限）合并为一次遍历，
    /// 并按「上游 + 秒级时间 + 日志指纹」缓存。原实现每次 body 重建都对最多数万条
    /// 日志做两遍字符串 contains，切上游时这段正好跑在转场起点，表现成点击后固定停顿；
    /// 显示口径、排序、动画均不变。
    private var logScan: UpstreamLogScan.Result {
        UpstreamLogScan.value(name: up.name, rawName: up.raw_name,
                              logs: logs, norm: normName)
    }

    /// 今日异常（本地日历日），用于异常卡。
    private var upIssues: [LogEvent] { logScan.issues }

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
        // F-05（2026-12-22）：令牌属敏感值，走 Concealed 标记＋30 秒自清守护；普通复制不变
        copyText(value, sensitive: tag == "token")
        copied = silent ? T("copy.token_done") : T("copy.tag", tag)
    }
}

// MARK: - AIO MCP mark

/// Vector twin of artwork/app-icon/AIOMCP-AIO.icon:
/// 实心 A（三角孔与横杠）+ 右侧斜 I + 蓝色正圆 O。几何坐标与 SVG 同源。
struct AIOMMark: View {
    var size: CGFloat = 24
    /// 单色模板：去掉深色底与品牌蓝，A/I/O 全部画黑，供菜单栏按明暗自动反色。
    var monochrome: Bool = false

    private var ink: Color { monochrome ? .black : Brand.blue }

    var body: some View {
        ZStack {
            if !monochrome {
                // F-06：圆底走 Brand.markBack 动态对——浅色保持 AIOMCP-AIO.icon 藏青原值，
                // 深色换中性灰，深色玻璃上不再只靠蓝环勾边。
                Circle()
                    .fill(Brand.markBack)
                    .frame(width: size * 810 / 1024, height: size * 810 / 1024)
            }
            Circle()
                .stroke(ink, lineWidth: size * 56 / 1024)
                .frame(width: size * 810 / 1024, height: size * 810 / 1024)
            AIOMarkI().fill(ink)
            AIOMarkA().fill(monochrome ? Color.black : Brand.markInk,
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

// MARK: - Add MCP (copyable setup guide)

private enum SetupGuide {
    static let markdown = #"""
# aio-mcp 接入教程（WorkBuddy）

> 授权提示：本软件采用 MIT-NC 非商业许可并附 No Claude 限制，禁止将本软件用于 Anthropic Claude、Claude Code、Claude 模型及相关服务，也禁止用 Claude 运行、开发、修改或分发本软件。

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
- Cursor / VS Code / Windsurf — 各自 mcp.json
- Qoder / Qoder CN（阿里）— 各自 mcp.json
- KimiCU / Kimi — 各自 mcp.json

白名单 IDE 在「下游 IDE」栏显示真实 logo：在线彩色、离线灰。其它允许使用的兼容 MCP stdio 客户端也可接入，只是图标用通用符号；按许可条款，不得接入 Claude / Claude Code / Claude 模型或相关服务。

## 一、WorkBuddy 添加方式

`~/.workbuddy/mcp.json` 合并进 `mcpServers.aio-mcp`（不要覆盖其它条目）：

{
  "mcpServers": {
    "aio-mcp": {
      "command": "python3",
      "args": ["~/.config/aisandbox/aio-mcp/shim.py"]
    }
  }
}

验证：重启 WorkBuddy，调用 `tools/list` 应看到 `aio-mcp` 已连接、工具数约 127 个。

## 二、Skill 示例（存为 `~/.workbuddy/skills/aio-mcp-router/SKILL.md`）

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

## 三、导入后验证清单（agent 照此执行）
1. tools/list → 确认工具总数约 127，缺项说明 shim 路径错或 hub 未启动。
2. admin/status → 确认 connected=true、ready 的上游数 ≥ 5；若为 0 检查 hub 进程。
3. 冒烟调用：utilities_current_date({}) → 返回当前日期即链路通；若 isError=true 看 _meta.aio.error_code。
4. 上游联通：github_list_repos / desktop_commander_get_config(origin=llm) 各调一次，确认非鉴权错误。
5.  checks 全绿后把上面 skill 存到 skills 目录，下次会话自动生效。

## 四、常用工具速查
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

/// 首页「授权」卡片的「添加授权」表单：选上游（未就绪的排前面，也可自定义名称），
/// 填凭据后保存到 AIOMCP 现有凭据机制（钥匙串 aio-mcp/<名称>-access，与 tencent-docs 同一套）。
/// 保存成功后立即由中枢重查该上游状态，并触发首页刷新。
private struct AddAuthSheet: View {
    @Environment(\.dismiss) private var dismiss
    let client: HubClient
    let upstreams: [UpstreamInfo]
    let oauth: [String: OAuthState]
    let onSaved: () -> Void

    private static let customTag = "__custom__"

    @State private var selection = ""
    @State private var customName = ""
    @State private var token = ""
    @State private var message = ""
    @State private var isError = false
    @State private var saving = false
    @State private var didInit = false

    /// 未就绪的排前面，同组保持服务端顺序。
    private var sortedUpstreams: [UpstreamInfo] {
        upstreams.filter { !$0.ready } + upstreams.filter { $0.ready }
    }

    private var targetName: String {
        selection == Self.customTag
            ? customName.trimmingCharacters(in: .whitespacesAndNewlines)
            : selection
    }

    private var targetLabel: String {
        if selection == Self.customTag {
            return targetName.isEmpty ? T("auth.custom_option") : targetName
        }
        return upstreams.first(where: { $0.name == selection })?.displayLabel ?? selection
    }

    private var selectedUpstream: UpstreamInfo? {
        upstreams.first(where: { $0.name == selection })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Image(systemName: "key.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(Brand.blue)
                Text(T("auth.add_title"))
                    .font(.title3.weight(.semibold))
                    .accessibilityIdentifier("aio.authsheet.title")
                Spacer()
                Button { dismiss() } label: {
                    Image(systemName: "xmark").font(.system(size: 12, weight: .semibold))
                }
                .buttonStyle(.glass)
                .accessibilityIdentifier("aio.authsheet.close")
                .accessibilityLabel(Text(T("close")))
            }
            VStack(alignment: .leading, spacing: 6) {
                Text(T("auth.upstream_label"))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
                ScrollView {
                    VStack(spacing: 2) {
                        ForEach(sortedUpstreams, id: \.name) { up in
                            optionRow(name: up.name, label: up.displayLabel,
                                      ready: up.ready, selected: selection == up.name,
                                      idSuffix: up.name)
                        }
                        optionRow(name: Self.customTag, label: T("auth.custom_option"),
                                  ready: nil, selected: selection == Self.customTag,
                                  idSuffix: "custom")
                    }
                    .padding(4)
                }
                .scrollIndicators(.hidden)
                .frame(height: 172)
                .background(Color.primary.opacity(0.05),
                            in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.6))
                if selection == Self.customTag {
                    TextField(T("auth.custom_placeholder"), text: $customName)
                        .textFieldStyle(.plain)
                        .font(.system(size: 13))
                        .padding(.horizontal, 10)
                        .frame(height: 30)
                        .background(Color.primary.opacity(0.05),
                                    in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .accessibilityIdentifier("aio.authsheet.custom")
                        .accessibilityLabel(Text(T("auth.custom_placeholder")))
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                Text(T("auth.token_label"))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
                SecureField(T("auth.token_placeholder"), text: $token)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13))
                    .padding(.horizontal, 10)
                    .frame(height: 30)
                    .background(Color.primary.opacity(0.05),
                                in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.6))
                    .onSubmit { save() }
                    .accessibilityIdentifier("aio.authsheet.token")
                    .accessibilityLabel(Text(T("auth.token_label")))
                Text(T("auth.token_hint", targetName.isEmpty ? "…" : targetName))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !message.isEmpty {
                Text(message)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(isError ? Color.orange : Color.green)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("aio.authsheet.message")
            }
            HStack(spacing: 10) {
                Spacer()
                Button(T("cancel")) { dismiss() }
                    .buttonStyle(.glass)
                    .accessibilityIdentifier("aio.authsheet.cancel")
                Button {
                    save()
                } label: {
                    Text(T("auth.save"))
                }
                .buttonStyle(.glassProminent)
                .tint(Brand.blue)
                .disabled(saving)
                .accessibilityIdentifier("aio.authsheet.save")
                .accessibilityLabel(Text(T("auth.save")))
            }
        }
        .padding(20)
        .frame(width: 460)
        .onAppear {
            guard !didInit else { return }
            didInit = true
            selection = sortedUpstreams.first?.name ?? Self.customTag
        }
    }

    private func optionRow(name: String, label: String, ready: Bool?,
                           selected: Bool, idSuffix: String) -> some View {
        Button {
            selection = name
            message = ""
            isError = false
        } label: {
            HStack(spacing: 8) {
                Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                    .font(.system(size: 13))
                    .foregroundStyle(selected ? Brand.blue : Color.secondary)
                Text(label)
                    .font(.system(size: 13, weight: selected ? .semibold : .regular))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Spacer(minLength: 6)
                if let ready {
                    Text(ready ? T("state.ready") : T("state.not_ready"))
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(ready ? Color.green : Color.orange)
                }
            }
            .padding(.horizontal, 8)
            .frame(height: 26)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(selected ? Brand.selectionFill : Color.clear,
                        in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("aio.authsheet.upstream.\(idSuffix)")
        .accessibilityLabel(Text(label))
        .accessibilityAddTraits(selected ? AccessibilityTraits.isSelected : AccessibilityTraits())
    }

    private func save() {
        guard !saving else { return }
        let name = targetName
        let secret = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty {
            message = selection == Self.customTag ? T("auth.invalid_name") : T("auth.invalid_target")
            isError = true
            return
        }
        if selection == Self.customTag, !Self.validCustomName(name) {
            message = T("auth.invalid_name")
            isError = true
            return
        }
        if secret.isEmpty {
            message = T("auth.empty_token")
            isError = true
            return
        }
        saving = true
        isError = false
        message = T("auth.saving")
        let label = targetLabel
        client.call("admin/set_static_token", ["upstream": name, "token": secret]) { resp in
            saving = false
            if let err = resp["error"] {
                message = T("auth.save_failed", errorMessage(err))
                isError = true
                return
            }
            guard let result = resp["result"] as? [String: Any] else {
                message = T("auth.save_failed", T("no_data"))
                isError = true
                return
            }
            token = ""
            onSaved()
            let matched = result["matched"] as? Bool ?? false
            if matched {
                let ready = (result["status"] as? [String: Any])?["ready"] as? Bool ?? false
                message = T(ready ? "auth.saved_ready" : "auth.saved_not_ready", label)
                isError = !ready
            } else {
                message = T("auth.saved_custom", label)
                isError = false
            }
            // 上游重连/重启可能稍后才就绪：1 秒后再拉一次状态。
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { onSaved() }
        }
    }

    private func errorMessage(_ err: Any) -> String {
        if let d = err as? [String: Any], let m = d["message"] as? String { return m }
        if let s = err as? String { return s }
        return T("no_data")
    }

    private static func validCustomName(_ name: String) -> Bool {
        guard (1...64).contains(name.count) else { return false }
        let allowed = CharacterSet(charactersIn:
            "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
        return name.unicodeScalars.allSatisfy { allowed.contains($0) }
    }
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

// MARK: - Liquid Glass 分段滑块（模式选择）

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
    var accessibilityID: String = ""
    /// 2026-12-12 用户令：三个数字控件外框必须完全一致，宽度由调用方钉死。
    var fixedWidth: CGFloat? = nil
    @State private var editing = false
    @State private var draft = ""
    @State private var selection: TextSelection? = nil
    @FocusState private var focused: Bool

    private var intValue: Int { Int(text) ?? minValue }
    /// 2026-12-13 审查 C9：显示值唯一来源（禁用态统一显示 1）。
    private var shownValue: String { enabled ? text : "1" }

    var body: some View {
        // 2026-12-12：为把外框压到 88pt 而统一收紧内距（三个字段共用同一套，口径一致）。
        // 2026-12-13 复审 R6：间距 4→2，为标签腾出 8pt（英文「Timeout:」需要）。
        HStack(spacing: 2) {
            // 2026-12-12：标签为空时不要再画那个冒号——它白占 14pt，还会在标签行里
            // 露出一个孤零零的「：」。标题行并入后正是靠这里省出宽度。
            if !label.isEmpty {
                Text(label + T("label_colon"))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1).minimumScaleFactor(0.7)
            }
            // 2026-12-12 用户令：数字与 s 作为一组居中——左右各留一段弹性，
            // 组整体落在「标签」与「箭头」之间的中点。
            // 2026-12-13 复审 R6：左弹性 4→2，固定开销 98→88。
            Spacer(minLength: 2)
            // 2026-12-13 审查 C8：值 + 单位合并在一个固定宽槽里右对齐，
            // 数字右缘 = 槽宽 − 单位宽，跨字段恒定；箭头不再随数字位数漂移。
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
                    // 2026-12-12 用户令：禁用态只显示破折号，但不要整体变暗。
                    // 2026-12-12 用户令：改不了的字段不要显示破折号，统一显示 1，
                    // 并且照样保留步进箭头——否则三个胶囊里这一个会缺一块，看着歪。
                    // 2026-12-13 审查 C9：显示值与 AX 值必须同一个 shown。
                    // 原实现显示「1」但 AX 读 text，辅助技术读到的和看到的不一致。
                    Text(shownValue)
                        .font(.system(size: 14, weight: .semibold, design: .rounded))
                        .foregroundStyle(Color.primary)
                        .monospacedDigit()
                        // 与整体一致的 Liquid Glass 数值过渡：数字滚动而非硬切。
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
            // 2026-12-12：钉死宽度后留出弹性间隔，箭头永远贴右缘——
            // 否则宽出来的部分会被居中分配，三个控件的箭头位置会各不相同。
            Spacer(minLength: 0)
            // 2026-12-12 用户令：步进箭头恒常渲染，禁用只是点不动——否则三个胶囊里
            // 这一个会缺右侧一块，看着像歪的（截图即「并发：1」没有上下箭头）。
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
        // 2026-12-12 用户令：控件高度按 28pt 口径。两个步进箭头各 10pt、间距 0，
        // 叠高 20pt 仍在 28pt 内；14pt 数字行高约 17pt 也放得下。
        // 2026-12-13 审查 C7：实际外框已是 46pt 高（标题行并入后的口径），
        // 上面 28pt 是历史值，保留作沿革。
        .frame(width: fixedWidth, height: 46)
        // 2026-12-12 用户令：与右侧模式分段控件同款液态玻璃；编辑态带蓝色 tint 提示焦点。
        .glassEffect(editing ? .regular.tint(Brand.blue).interactive()
                             : .regular.interactive(),
                     in: Capsule(style: .continuous))
        // 2026-12-12 用户令：提高这排胶囊控件的边界可读性——原来 0.10/0.5pt 在深底上
        // 几乎看不出轮廓，只像一块略亮的色块。描边加粗到 0.9pt、透明度提到 0.26，
        // 再补一圈内侧高光，边界在深浅两种壁纸下都能读出来。
        .overlay(Capsule().strokeBorder(editing ? Brand.blue.opacity(0.7)
                                                : Color.primary.opacity(0.26),
                                        lineWidth: 0.9))
        .help(helpText ?? "")
        // 2026-12-12 用户令：不再整体降透明度——用破折号表达不可编辑即可。
        .opacity(1)
        .allowsHitTesting(enabled)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(accessibilityID)
        .accessibilityLabel(Text(label))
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
        // 2026-12-13 审查 C9：allowsHitTesting 只挡鼠标，AXPress 仍能触发步进；
        // 禁用态必须在动作入口再次拒绝。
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


// MARK: - 工具并发下拉（锚点=数字；选中项蓝底白字）

/// 自定义悬浮提示：圆角矩形气泡 + 指向控件的小三角。
/// 系统 help 的气泡是不规则异形，用户要求改成「圆角矩形 + 保留指向」。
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

// MARK: - 工具列表（独立 Equatable 子视图）

/// 2026-12-07：工具列表从 UpstreamDetail 抽成独立 Equatable 子视图。
/// 详情页每 2–3 秒因 status/logs/clientCalls 更新整页重算，46 行工具行跟着重建
/// （实测约 50ms，静止时周期性掉帧）。现在只有目录、队列上限、工具实际上限或
/// 窗口焦点变化时才重建；并发弹窗与悬停气泡也收成列表级单例。
private struct ToolsCard: View, Equatable {
    let client: HubClient
    let upstreamName: String
    let upstreamMode: String
    let upstreamMaxConcurrency: Int
    let tools: [ToolItem]
    let globalMax: Int?
    /// 每工具实际上限（日志扫描的派生值）；只有它变化才需要重建行。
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
    /// 帮助文案与几何帧放引用盒：行布局回调写入不触发视图重算。
    @State private var helpFrames = HelpFrameBox()
    /// 2026-12-14 AC-7：悬停状态走通道而不是整卡 @State。
    /// @State 只保存这一份引用，指针移动不给整卡发失效；唯一订阅者是下方气泡层。
    @State private var helpHover = HelpHoverRelay()
    /// F-03：切换上游后重置 helpFrames，下一轮渲染用新 epoch 重建行身份，强制重新登记几何与文案。
    @State private var helpRowEpoch = 0

    /// 2026-12-07：并发弹窗改为列表级单例——只挂一个 .popover 在列表容器上，用被点胶囊
    /// 的几何帧（tools-list 坐标系）做锚点，因此仍能贴着那一行弹出。此前「只给选中行挂
    /// popover」的写法在这个行结构里不会呈现。
    private var pickerAnchor: CGRect {
        helpFrames.frame(for: pickerTool ?? "")
    }

    /// 行内并发胶囊的悬停说明：继承上游 / 配置被钳制 / 无需说明（空串）。
    /// 抽成纯函数后「文案只跟 limit 与配置有关」这件事可以直接断言，不依赖几何回调时机。
    private func limitHelpText(configuredLimit: Int?, limit: Int) -> String {
        if configuredLimit == 0 { return T("tools.inherit_help", limit) }
        if (configuredLimit ?? limit) > limit {
            return T("tools.clamped_help", configuredLimit ?? limit, limit)
        }
        return ""
    }

    /// 弹窗需要的三元组：上限、服务端配置值、实际生效值（与行内显示一致）。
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
                // 2026-12-14 AC-6：帮助帧与文案按上游隔离。切换即作废上一代的帧并清掉气泡，
                // 否则两个上游的同名工具会互相命中，气泡贴出的是上一个上游的说明。
                helpFrames.reset()
                helpHover.clear()
                helpRowEpoch &+= 1
            }
            // 边界：工具列表增删/缩减时清理已消失工具的帧与文案，防止旧几何串到新列表。
            .onChange(of: tools.map(\.name)) { _, names in
                helpFrames.retain(Set(names))
            }
            .onChange(of: upstreamMode) { _, _ in limitOverrides.removeAll() }
            .onChange(of: upstreamMaxConcurrency) { _, _ in limitOverrides.removeAll() }
            .onChange(of: globalMax) { _, _ in limitOverrides.removeAll() }
    }

    @ViewBuilder
    private var toolsCard: some View {
        let _ = RuntimeDiag.count("card_body")
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(T("tools.title")).font(.system(size: 15, weight: .semibold))
                Spacer()
            }
            // 首屏只创建前 5 行，之后不依赖滚动自动分批追加（每 120ms 一页），
            // 直到全部工具都进入列表；滚到尾部触发的追加仍保留作为补充。
            // 2026-12-07 用户口径：工具可以慢慢加载，但不能只保留几行。
            // 2026-12-07：改回积极 VStack。LazyVStack 把每行 5–7ms 的实例化成本摊在滚动
            // 过程中，144Hz（6.9ms/帧）下每滚进一行就掉一帧；现在行只在下方 .task 分批
            // 加载时建一次（打开页面后约 0.6s 内建完），滚动本身零实例化。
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
            // 列表级唯一悬停跟踪：按指针位置命中某行的并发胶囊，再显示唯一一个气泡。
            .onContinuousHover(coordinateSpace: .named("tools-list")) { phase in
                switch phase {
                case .active(let location):
                    RuntimeDiag.count("hover_event")
                    // 2026-12-13 审查 C4 补全命中路径；2026-12-14 AC-7 改为写通道：
                    // 命中结果带帧盒代次，气泡层渲染前用 isValid() 复核，旧代次直接不显示。
                    if let hit = helpFrames.hit(at: location), !hit.isEmpty {
                        helpHover.show(hit)
                    } else {
                        helpHover.clear()
                    }
                default:
                    helpHover.clear()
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
                // 气泡是唯一订阅悬停通道的视图：指针移动只重算这一层，不带走整卡与 46 行。
                HelpBubbleLayer(relay: helpHover, box: helpFrames)
            }
            .task(id: "\(upstreamName)|\(tools.count)") {
                // 切换上游会把 toolVisibleCount 重置为 5，task 随 id 变化重新开始。
                // 每批只加 4 行（约 20ms）：一批 10 行要 50ms，在 144Hz 下是连续掉 7 帧。
                //
                // 2026-12-14 AC-6：旧写法 `try? await Task.sleep` 把 CancellationError 吞掉，
                // 取消后 sleep 立刻抛错返回、循环却继续跑，于是被取消的旧任务在几毫秒内
                // 把 toolVisibleCount 一次性灌到满值——新上游首屏直接全量铺开、掉帧，
                // 而且旧任务仍在写新页面的状态。现在取消即退出，代次由 task id 保证。
                while toolVisibleCount < tools.count {
                    do {
                        try await Task.sleep(nanoseconds: 100_000_000)
                    } catch {
                        RuntimeDiag.log("toolsBatch cancelled visible=\(toolVisibleCount) total=\(tools.count)")
                        return
                    }
                    if Task.isCancelled { return }
                    toolVisibleCount = min(tools.count, toolVisibleCount + 4)
                }
            }
        }
        // 水平内距 14 与头部卡一致：行右末开关与总开关同一 x（右缘 14pt）。
        .padding(.vertical, 20)
        .padding(.horizontal, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        // 2026-12-12 用户令：工具卡（含并发上限整条）必须与顶部卡、排队策略卡同一材质——
        // 原来走 softTile 的固定色，同屏实测整卡 #3B3D3E，而其它卡是侧栏玻璃 #2C2A29，
        // 所以「只有工具那张颜色不一样」。改回与它们同一个 SidebarGlassBackground。
        // 性能注记：列表很长时这层材质由窗口服务器合成，滚动期需复核是否掉帧（见交接记录）。
        .glassCard(Radii.card)
    }

    private func toolRow(_ t: ToolItem) -> some View {
        let enabled = enabledOverrides[t.name] ?? t.isEnabled
        let cap = max(1, min(upstreamMode == "off" ? (globalMax ?? 8) : upstreamMaxConcurrency,
                             globalMax ?? 8))
        let configuredLimit = limitOverrides[t.name] ?? t.configuredLimit
        // 按钮显示“实际生效值”，不是用户写入的配置值。配置为 0 时继承上游；
        // 配置为正数但高于 cap 时，服务端同样会钳到 cap。
        let limit: Int
        if let configuredLimit, configuredLimit > 0 {
            limit = min(configuredLimit, cap)
        } else {
            limit = t.effectiveLimit ?? toolLimits[t.name] ?? upstreamMaxConcurrency
        }
        let isSelected = selectedToolName == t.name
        // 窗口或列表不在焦点时不显示选中底色。
        let selectedActive = isSelected && windowActive
        // 2026-12-14 用户令：选中底色一律中性灰（不跟强调色走），不留常驻蓝底。
        let rowFill: Color = selectedActive ? Brand.selectionFill : Color.clear
        let rowStroke: Color = selectedActive ? Brand.selectionStroke : Color.clear
        // 2026-12-25 用户令：默认中心对齐——右侧并发控件与开关相对「工具名+描述」整行垂直居中；
        // 原先控件挂在第一行 HStack，只与工具名居中（实测比整行中心高 12.5pt）。
        return HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 8) {
                // 第一行：工具名；描述固定在第二行（控件列左侧）。
                HStack(alignment: .center, spacing: 12) {
                    // 2026-12-04 审查 P3-2：所属上游掉线时给该行加一枚灰色「上游未就绪」小标，
                    // 与「已关闭工具」区分开——工具仍在目录里，但调用必返 UPSTREAM_NOT_READY。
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
                }
                // 保持原第一行 24pt 行高（原先由开关/胶囊撑起），整行高度与描述/提示行位置不变。
                .frame(minHeight: 24, alignment: .center)
                // 描述固定在第二行（左列）；点击描述本身展开/收起，不再放右侧箭头占位。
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
            .frame(maxWidth: .infinity, alignment: .leading)

            // 并发控件：标签在外、数字胶囊为下拉锚点；与开关拉开 16pt。
            HStack(spacing: 8) {
                Text(T("tools.limit_label"))
                    // 2026-12-13 审查 C16：元数据字号从 10pt 提到 11pt，
                    // 系统大字号下仍可读（未做全量动态字体，此处只抬下限）。
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                Button { pickerTool = t.name } label: {
                    HStack(spacing: 3) {
                        // 中文「继承」不要走 monospaced：中文回退字体 + 等宽设计会触发
                        // 合成加粗，视觉上出现重影（用户反馈的「加粗 bug」）。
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
                .accessibilityIdentifier("aio.detail.\(upstreamName).tool.\(t.name).limit")
                .accessibilityLabel(Text(T("tools.limit_label") + " " + (configuredLimit == 0
                    ? T("tools.inherit_value", limit) : "\(limit)")))
                // 2026-12-07：每行一个悬停跟踪区会拖慢整表重排；改为登记文案与几何帧，
                // 由 LazyVStack 上唯一的 onContinuousHover 统一命中并显示一个气泡。
                // 2026-12-14 AC-6：几何帧只负责位置。
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("tools-list")) } action: { f in
                    helpFrames.setFrame(f, for: t.name)
                }
                // 文案随 limit/配置变化单独刷新。旧写法把文案写在几何回调里，
                // 胶囊宽度不变（例如 8→6 换一位数字）时几何不触发，气泡一直讲旧数字。
                .onChange(of: limitHelpText(configuredLimit: configuredLimit, limit: limit),
                          initial: true) { _, text in
                    helpFrames.setText(text, for: t.name)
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
                    // 2026-12-07：行上的隐式 .animation 修饰符每个都是一帧内的 AttributeGraph
                    // 节点，46 行滚入时逐行付费；改为在状态变更点显式动画。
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
            // 2026-12-14 AC-6：恢复 `tools.switch_help` 悬停说明（FR-9 要求保留产品文案；
            // 该键在 L10n 里一直有效，只是开关上没有挂 .help，提示曾整段消失）。
            .help(T("tools.switch_help"))
            .padding(.trailing, 8)
        }
        .padding(.vertical, 12)
        // 左右内距由 toolsCard 统一提供（14），行内不再叠加，保证开关与头部卡右缘同列。
        // 蓝底只在窗口聚焦且该行被鼠标选中时出现；失焦或仅悬停时是中性灰。
        // 2026-12-12 用户令：行内不再叠底色（会与卡片玻璃形成两层色）；
        // 常态透明，只有"窗口聚焦 + 选中"时才上淡蓝。
        .background(rowFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        // 2026-12-07：装饰性 Shape（描边/发丝线）默认参与命中测试，会盖住行内的按钮与开关，
        // 表现为点胶囊、开关、描述都没反应，只有整行点选有效。装饰层一律不接收事件。
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(rowStroke, lineWidth: 0.5)
                .allowsHitTesting(false)
        )
        // 2026-12-07：行级 .contentShape + .onTapGesture 会把行内按钮/开关的点击全部截走
        //（最小复现：有行手势时胶囊与开关点击都变成「行被点」）。点选改为只挂在工具名与
        // 描述区域，右侧并发胶囊和开关保留自己的事件。
        .id("\(upstreamName)|\(helpRowEpoch)|\(t.name)")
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
        // 0 是服务端的合法配置值：继承上游。只有正数才需要夹到 [1, cap]。
        let value = wanted == 0 ? 0 : min(max(1, wanted), cap)
        limitOverrides[tool] = value
        // 成功不显示任何提示（用户明确去掉「已生效」）；只有被上游上限钳制时才说明原因。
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
                            // 请求成功即结束乐观显示；后续以 admin/tools 快照为唯一真值。
                            // 不在这里保留 configured/effective，否则外部后续变更会被旧值挡住。
                            limitOverrides[tool] = nil
                            // 成功回执不再显示「已生效」；空文案即清掉提示行。
                            let message = (info["message"] as? String) ?? ""
                            limitNote[tool] = message.isEmpty ? nil : message
                            toolNote[tool] = nil
                            onChanged()
                        }
                    }
    }

}

/// 气泡层：整份 UI 里唯一订阅悬停通道的视图。
///
/// 隔离原理：通道是 Plain class + PassthroughSubject，持有者（工具整卡）不订阅，
/// 因此一次悬停不会让整卡 body 重算；本视图用 onReceive 更新自己的 @State，
/// 失效范围收敛到这一层。渲染前再用 box.isValid() 做一次失效探针复核：
/// 上游已切换（代次前进）时旧快照一律不显示，杜绝旧上游文案贴到新行上。
private struct HelpBubbleLayer: View {
    let relay: HelpHoverRelay
    let box: HelpFrameBox

    @State private var snapshot = HoverSnapshot.none

    var body: some View {
        let _ = RuntimeDiag.count("bubble_body")
        Group {
            if let text = snapshot.text, box.isValid(snapshot) {
                HelpBubble(text: text)
                    .allowsHitTesting(false)
                    .alignmentGuide(.leading) { d in
                        min(max(0, snapshot.point.x - d.width / 2), max(0, 1100 - d.width))
                    }
                    .alignmentGuide(.top) { _ in snapshot.point.y - 42 }
            }
        }
        .onReceive(relay.changes) { incoming in
            snapshot = incoming
        }
        .onReceive(box.updates) { _ in
            let next = box.refreshed(snapshot)
            if next != snapshot { snapshot = next }
        }
    }
}

/// 列表级悬停气泡：样式沿用原行内气泡（圆角底 + 下指小三角）。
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
    /// 服务端配置值：0＝继承上游；1...cap＝单独限制。
    let current: Int
    /// 实际上限，用于在“继承”项右侧显示当前生效数字。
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
